//! Direct SHIORI/2.x and SHIORI/3.0 child-process transports. No shell, wrapper or text conversion.
const std = @import("std");
const builtin = @import("builtin");
const common = @import("common.zig");
const Shiolink = @import("shiolink.zig").State;
const ShioriExe = @import("shiori_exe.zig").State;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Child = std.process.Child;
const path = Io.Dir.path;

pub const process = @import("child.zig");
pub const Mode = enum { shiolink, shiori_exe };

const Codec = union(Mode) {
    shiolink: Shiolink,
    shiori_exe: ShioriExe,
};

const Operation = union(enum) {
    load: Bytes,
    request: struct { arena: Allocator, input: Bytes },
    unload,
    pause,
    resume_exe: Bytes,
    finish,
};

/// Owns one engine, one codec session and the child's buffered stdout.
/// Do not copy a live Client. Calls are serialized; a failed exchange
/// disconnects the client rather than continuing on a desynchronized pipe.
pub const Client = struct {
    child: Child,
    codec: Codec,
    allocator: Allocator,
    reader: Io.File.Reader,
    mutex: Io.Mutex = .init,
    paused: bool = false,

    /// argv[0] is an executable path, absolute or relative to cwd, never a
    /// PATH lookup. cwd is an absolute native path. The allocator must remain
    /// valid through close; path and argument slices are borrowed only here.
    pub fn spawn(io: Io, allocator: Allocator, mode: Mode, argv: []const Bytes, cwd: Bytes) !Client {
        return spawnWithLoadDir(io, allocator, mode, null, argv, cwd, loadPath(cwd));
    }

    /// Like spawn, but load_dir is already encoded for the engine. Remove
    /// trailing directory separators BEFORE encoding, for both protocols:
    /// a final 0x5c can be part of a multibyte character. The SHIORI-EXE
    /// codec adds its required separator.
    /// A pinned executable is independent of argv[0], which may be an applet alias.
    pub fn spawnWithLoadDir(io: Io, allocator: Allocator, mode: Mode, executable: ?Bytes, argv: []const Bytes, cwd: Bytes, load_dir: Bytes) !Client {
        if (argv.len == 0 or argv[0].len == 0) return error.InvalidArgument;
        if (executable) |image| {
            if (!path.isAbsolute(image) or std.mem.findScalar(u8, image, 0) != null) return error.InvalidArgument;
            if (image.len > Io.Dir.max_path_bytes) return error.NameTooLong;
        }
        var remaining = common.max_payload;
        for (argv) |arg| {
            if (arg.len >= remaining) return error.ArgumentListTooLong;
            remaining -= arg.len + 1;
            if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidArgument;
        }
        if (load_dir.len > common.max_payload) return error.FrameTooLarge;
        if (cwd.len > Io.Dir.max_path_bytes or argv[0].len > Io.Dir.max_path_bytes) return error.NameTooLong;
        if (!path.isAbsolute(cwd) or std.mem.findScalar(u8, cwd, 0) != null or
            load_dir.len == 0 or std.mem.findAny(u8, load_dir, "\r\n\x00") != null)
            return error.InvalidDirectory;

        const buffer = try allocator.alloc(u8, 4096);
        const child = startChild(allocator, executable, argv, cwd) catch |err| {
            allocator.free(buffer);
            return err;
        };
        var client: Client = .{
            .child = child,
            .codec = switch (mode) {
                .shiolink => .{ .shiolink = .{ .random = io } },
                .shiori_exe => .{ .shiori_exe = .{} },
            },
            .allocator = allocator,
            .reader = child.stdout.?.readerStreaming(io, buffer),
        };
        _ = try client.transact(io, .{ .load = load_dir });
        return client;
    }

    /// Send a single CRLF-terminated SHIORI record. The returned response
    /// belongs to arena. Invalid local input is never sent and leaves the
    /// session usable.
    pub fn request(self: *Client, io: Io, arena: Allocator, input: Bytes) !Bytes {
        try common.validateRequest(input);
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        if (self.child.id == null) return error.ChildDisconnected;
        if (self.paused) return error.ShioriUnloaded;
        return (try self.transact(io, .{ .request = .{ .arena = arena, .input = input } })).?;
    }

    // SHIORI-EXE acknowledges unload. A persistent server can then accept
    // another load on the same pipe. SHIOLINK's *U: instead ends the stream.
    pub fn pauseExe(self: *Client, io: Io) !void {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        if (self.child.id == null) return error.ChildDisconnected;
        if (self.codec != .shiori_exe) return error.InvalidArgument;
        if (self.paused) return;
        _ = try self.transact(io, .pause);
        self.paused = true;
    }

    pub fn resumeExe(self: *Client, io: Io, dir: Bytes) !void {
        try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        if (self.child.id == null) return error.ChildDisconnected;
        if (!self.paused) return;
        if (try self.transact(io, .{ .resume_exe = loadPath(dir) }) != null) return error.LoadFailed;
        self.paused = false;
    }

    /// Use shutdown when an unload failure must be reported to the caller.
    pub fn close(self: *Client, io: Io) void {
        self.shutdown(io) catch |err| std.log.warn("SHIORI shutdown: {t}", .{err});
    }

    /// Idempotent. Even on error, the child is reaped and all pipes closed.
    pub fn shutdown(self: *Client, io: Io) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.child.id == null) return;
        _ = try self.transact(io, if (self.paused) .finish else .unload);
        const term = try self.reap(io);
        if (!term.success()) return error.ChildExitFailed;
    }

    // One deadline covers writing, reading and (on unload) graceful exit.
    // Never join a blocked write or process wait before signaling the child.
    fn transact(self: *Client, io: Io, op: Operation) !?Bytes {
        var done: Io.Event = .unset;
        errdefer _ = self.reap(io) catch {};
        var work = io.concurrent(exchange, .{ self, io, op, &done }) catch |err| {
            terminate(self.child.id.?);
            return err;
        };
        errdefer {
            terminate(self.child.id.?);
            if (work.cancel(io)) |late| {
                if (op == .request) if (late) |bytes| op.request.arena.free(bytes);
            } else |_| {}
        }
        const timeout: Io.Duration = if (op == .unload or op == .pause or op == .finish) .fromSeconds(2) else .fromSeconds(5);
        try done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = timeout } });
        return work.await(io) catch |err| switch (err) {
            error.EndOfStream, error.BrokenPipe => error.ChildDisconnected,
            else => err,
        };
    }

    fn exchange(self: *Client, io: Io, op: Operation, done: *Io.Event) anyerror!?Bytes {
        defer done.set(io);
        self.reader.io = io;
        var buf: [4096]u8 = undefined;
        var writer = self.child.stdin.?.writerStreaming(io, &buf);
        const r = &self.reader.interface;
        const w = &writer.interface;
        switch (self.codec) {
            inline else => |*codec| {
                const result = switch (op) {
                    .load => |dir| codec.load(r, w, dir),
                    .request => |req| {
                        return codec.request(r, w, req.arena, req.input) catch |err|
                            return self.pipeError(&writer, err);
                    },
                    .unload, .pause => codec.unload(r, w),
                    .finish => {},
                    .resume_exe => |dir| codec.load(r, w, dir) catch |err| {
                        // A complete negative acknowledgement leaves framing
                        // intact. All I/O failures must still reap the child.
                        if (err == error.LoadFailed) return "";
                        return self.pipeError(&writer, err);
                    },
                };
                result catch |err| return self.pipeError(&writer, err);
            },
        }
        if (op == .unload or op == .finish) {
            self.child.stdin.?.close(io);
            self.child.stdin = null;
            try waitForExit(self.child.id.?);
        }
        return null;
    }

    fn pipeError(self: *Client, writer: *Io.File.Writer, err: anyerror) anyerror {
        if (self.reader.err) |e| return e;
        if (writer.err) |e| return e;
        return err;
    }

    fn reap(self: *Client, io: Io) !Child.Term {
        defer self.allocator.free(self.reader.interface.buffer);
        const old = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(old);
        errdefer self.child.kill(io);
        return self.child.wait(io);
    }
};

fn loadPath(cwd: Bytes) Bytes {
    var end = cwd.len;
    while (end > 1 and path.isSep(cwd[end - 1])) end -= 1;
    return cwd[0..end];
}

fn startChild(allocator: Allocator, executable: ?Bytes, argv: []const Bytes, cwd: Bytes) !Child {
    if (builtin.os.tag == .linux) return process.spawn(allocator, argv, .{ .cwd = cwd, .executable = executable });
    if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    return Windows.spawn(scratch.allocator(), executable orelse argv[0], argv, cwd);
}

// Zig's Windows spawn scans PATHEXT even with .exe.explicit, and may
// substitute cmd.exe for a failed image. Pass CreateProcessW the exact PE.
const Windows = struct {
    const win = std.os.windows;
    const Startup = extern struct { info: win.STARTUPINFOW, attributes: *anyopaque };
    extern "kernel32" fn GetBinaryTypeW([*:0]const u16, *u32) callconv(.winapi) win.BOOL;
    extern "kernel32" fn InitializeProcThreadAttributeList(?*anyopaque, u32, u32, *usize) callconv(.winapi) win.BOOL;
    extern "kernel32" fn DeleteProcThreadAttributeList(*anyopaque) callconv(.winapi) void;
    extern "kernel32" fn UpdateProcThreadAttribute(*anyopaque, u32, usize, *const anyopaque, usize, ?*anyopaque, ?*usize) callconv(.winapi) win.BOOL;
    extern "kernel32" fn CreateFileW([*:0]const u16, u32, u32, *win.SECURITY_ATTRIBUTES, u32, u32, ?win.HANDLE) callconv(.winapi) win.HANDLE;

    fn lastError() anyerror {
        return switch (win.GetLastError()) {
            .FILE_NOT_FOUND, .PATH_NOT_FOUND, .DIRECTORY => error.FileNotFound,
            .ACCESS_DENIED => error.AccessDenied,
            .SHARING_VIOLATION => error.FileBusy,
            .FILENAME_EXCED_RANGE => error.NameTooLong,
            .BAD_EXE_FORMAT, .BAD_FORMAT, .EXE_MACHINE_TYPE_MISMATCH, .INVALID_EXE_SIGNATURE => error.InvalidExe,
            else => |e| win.unexpectedError(e),
        };
    }

    // CRT quoting: double each run of backslashes immediately preceding
    // a quote, including the closing quote. argv[0] is a literal path.
    fn commandLine(a: Allocator, argv: []const Bytes) ![:0]u16 {
        if (std.mem.findScalar(u8, argv[0], '"') != null) return error.InvalidArgument;
        var buf: std.ArrayList(u8) = .empty;
        defer buf.deinit(a);
        try buf.append(a, '"');
        try buf.appendSlice(a, argv[0]);
        try buf.append(a, '"');
        for (argv[1..]) |arg| {
            try buf.appendSlice(a, " \"");
            var slashes: usize = 0;
            for (arg) |c| {
                if (c == '"') for (0..slashes + 1) |_| try buf.append(a, '\\');
                try buf.append(a, c);
                slashes = if (c == '\\') slashes + 1 else 0;
            }
            for (0..slashes) |_| try buf.append(a, '\\');
            try buf.append(a, '"');
        }
        return std.unicode.wtf8ToWtf16LeAllocZ(a, buf.items);
    }

    fn spawn(a: Allocator, executable: Bytes, argv: []const Bytes, cwd: Bytes) !Child {
        const ext = path.extension(executable);
        if (!std.ascii.eqlIgnoreCase(ext, ".exe") and !std.ascii.eqlIgnoreCase(ext, ".com"))
            return error.InvalidExe;
        const exe = if (path.isAbsolute(executable)) executable else try path.join(a, &.{ cwd, executable });
        const app = try std.unicode.wtf8ToWtf16LeAllocZ(a, exe);
        var kind: u32 = undefined;
        if (!GetBinaryTypeW(app.ptr, &kind).toBool()) return lastError();
        if (kind != 0 and kind != 6) return error.InvalidExe; // SCS_32BIT_BINARY / SCS_64BIT_BINARY
        const cmd = try commandLine(a, argv);
        if (cmd.len >= 32767) return error.ArgumentListTooLong;
        const dir = try std.unicode.wtf8ToWtf16LeAllocZ(a, cwd);

        var pipes: Io.Threaded = .init_single_threaded;
        defer pipes.deinit();
        const child_end: Io.Threaded.CreatePipeOptions.End = .{
            .attributes = .{ .INHERIT = true },
            .mode = .{ .IO = .SYNCHRONOUS_NONALERT },
        };
        const input = try pipes.windowsCreatePipe(.{
            .server = .{ .mode = .{ .IO = .SYNCHRONOUS_NONALERT } },
            .client = child_end,
            .outbound = true,
        });
        defer win.CloseHandle(input[1]);
        errdefer win.CloseHandle(input[0]);
        const output = try pipes.windowsCreatePipe(.{
            .server = .{ .mode = .{ .IO = .ASYNCHRONOUS } },
            .client = child_end,
            .inbound = true,
        });
        defer win.CloseHandle(output[1]);
        errdefer win.CloseHandle(output[0]);
        var sa: win.SECURITY_ATTRIBUTES = .{ .nLength = @sizeOf(win.SECURITY_ATTRIBUTES), .bInheritHandle = .TRUE, .lpSecurityDescriptor = null };
        const nul = CreateFileW(std.unicode.utf8ToUtf16LeStringLiteral("NUL"), 0x40000000, 3, &sa, 3, 0, null);
        if (nul == win.INVALID_HANDLE_VALUE) return lastError();
        defer win.CloseHandle(nul);

        // Limit inheritance to this child's streams, including on concurrent launches.
        var size: usize = 0;
        _ = InitializeProcThreadAttributeList(null, 1, 0, &size);
        const attrs = try a.alignedAlloc(u8, .of(usize), size);
        if (!InitializeProcThreadAttributeList(attrs.ptr, 1, 0, &size).toBool()) return lastError();
        defer DeleteProcThreadAttributeList(attrs.ptr);
        const handles = [_]win.HANDLE{ input[1], output[1], nul };
        const handle_list = 0x00020002;
        if (!UpdateProcThreadAttribute(attrs.ptr, 0, handle_list, &handles, @sizeOf(@TypeOf(handles)), null, null).toBool()) return lastError();
        var startup: Startup = .{ .info = std.mem.zeroes(win.STARTUPINFOW), .attributes = attrs.ptr };
        startup.info.cb = @sizeOf(Startup);
        startup.info.dwFlags = win.STARTF_USESTDHANDLES;
        startup.info.hStdInput = input[1];
        startup.info.hStdOutput = output[1];
        startup.info.hStdError = nul;
        var proc: win.PROCESS.INFORMATION = undefined;
        if (!win.kernel32.CreateProcessW(app.ptr, cmd.ptr, null, null, .TRUE, .{
            .create_no_window = true,
            .extended_startupinfo_present = true,
        }, null, dir.ptr, &startup.info, &proc).toBool()) return lastError();
        return .{
            .id = proc.hProcess,
            .thread_handle = proc.hThread,
            .stdin = .{ .handle = input[0], .flags = .{ .nonblocking = false } },
            .stdout = .{ .handle = output[0], .flags = .{ .nonblocking = true } },
            .stderr = null,
            .request_resource_usage_statistics = false,
        };
    }
};

// Observe termination without consuming the status. Only the caller reaps:
// a timeout racing unload must never signal a PID already released for reuse.
fn waitForExit(id: Child.Id) !void {
    switch (builtin.os.tag) {
        .linux => {
            const linux = std.os.linux;
            var info: linux.siginfo_t = undefined;
            while (true) switch (linux.errno(linux.waitid(.PID, id, &info, linux.W.EXITED | linux.W.NOWAIT, null))) {
                .SUCCESS => return,
                .INTR => continue,
                else => return error.ChildWaitFailed,
            };
        },
        .windows => {
            const windows = std.os.windows;
            if (windows.ntdll.NtWaitForSingleObject(id, .FALSE, null) != windows.NTSTATUS.WAIT_0)
                return error.ChildWaitFailed;
        },
        else => return error.UnsupportedPlatform,
    }
}

fn terminate(id: Child.Id) void {
    if (builtin.os.tag == .windows) {
        _ = std.os.windows.ntdll.NtTerminateProcess(id, .UNSUCCESSFUL);
    } else {
        // Child.kill uses catchable SIGTERM on POSIX.
        std.posix.kill(id, .KILL) catch {};
    }
}

test "reject unsafe paths and argv before starting the engine" {
    const t = std.testing;
    const cwd = if (builtin.os.tag == .windows) "D:\\ghost\\master" else "/ghost/master";
    const argv = &.{"engine.exe"};
    try t.expectError(error.InvalidDirectory, Client.spawn(t.io, t.allocator, .shiolink, argv, "relative"));
    try t.expectError(error.InvalidDirectory, Client.spawnWithLoadDir(t.io, t.allocator, .shiolink, null, argv, cwd, "dir\n*S:fake"));
    try t.expectError(error.InvalidArgument, Client.spawnWithLoadDir(t.io, t.allocator, .shiolink, "relative", argv, cwd, cwd));
    try t.expectError(error.InvalidArgument, Client.spawnWithLoadDir(t.io, t.allocator, .shiolink, "/bad\x00path", argv, cwd, cwd));
    try t.expectError(error.InvalidArgument, Client.spawn(t.io, t.allocator, .shiori_exe, &.{}, cwd));
    try t.expectError(error.InvalidArgument, Client.spawn(t.io, t.allocator, .shiori_exe, &.{ "engine.exe", "bad\x00arg" }, cwd));
    if (builtin.os.tag == .windows)
        try t.expectError(error.InvalidExe, Client.spawn(t.io, t.allocator, .shiori_exe, &.{"engine.cmd"}, cwd));
}

test "executable name resolves in the ghost directory, not on PATH" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    const exe = if (builtin.os.tag == .windows) "where.exe" else "true";
    try t.expectError(error.FileNotFound, Client.spawn(t.io, t.allocator, .shiori_exe, &.{exe}, dir));
}

test "malformed executable does not start its sibling batch script" {
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    try tmp.dir.writeFile(t.io, .{ .sub_path = "engine.com", .data = "not a program", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "engine.com.cmd", .data = "@exit /b 0\r\n" });
    try t.expectError(error.InvalidExe, Client.spawn(t.io, t.allocator, .shiori_exe, &.{"engine.com"}, dir));
}

fn fdCount(io: Io) !usize {
    const dir = try Io.Dir.openDirAbsolute(io, "/proc/self/fd", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var n: usize = 0;
    while (try it.next(io)) |_| n += 1;
    return n;
}

test "failed exec leaves neither parent pipe ends nor an unreaped child" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const t = std.testing;
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(t.io, ".", t.allocator);
    defer t.allocator.free(dir);
    try tmp.dir.writeFile(t.io, .{
        .sub_path = "engine",
        .data = "#!/nonexistent/engine-runtime\n",
        .flags = .{ .permissions = .executable_file },
    });
    const children = "/proc/thread-self/children";
    var before: [4096]u8 = undefined;
    var after: [4096]u8 = undefined;
    const fds = try fdCount(t.io);
    const pids = try Io.Dir.cwd().readFile(t.io, children, &before);
    for (0..3) |_| try t.expectError(error.FileNotFound, Client.spawn(t.io, t.allocator, .shiori_exe, &.{"engine"}, dir));
    try t.expectEqual(fds, try fdCount(t.io));
    try t.expectEqualStrings(pids, try Io.Dir.cwd().readFile(t.io, children, &after));
}

test "normalize native path separators before encoding either load directory" {
    const dir = if (builtin.os.tag == .windows) "D:\\ghost\\master" else "/ghost/master";
    try std.testing.expectEqualStrings(dir, loadPath(dir ++ path.sep_str ++ path.sep_str));
    try std.testing.expectEqualStrings(dir, loadPath(dir));
    if (builtin.os.tag == .linux) try std.testing.expectEqualStrings("/", loadPath("/"));
    try std.testing.expectEqualStrings(dir, loadPath(dir ++ path.sep_str));
}

test "CreateProcessW command preserves empty arguments, quotes and trailing backslashes" {
    const a = std.testing.allocator;
    const argv = [_]Bytes{ "C:\\Path Here\\engine.exe", "", "a b\\", "a\\\"b", "a\\\\", "x & y", "日本語" };
    const line = try Windows.commandLine(a, &argv);
    defer a.free(line);
    var args = try std.process.Args.Iterator.Windows.init(a, line);
    defer args.deinit();
    for (argv) |arg| try std.testing.expectEqualStrings(arg, args.next().?);
    try std.testing.expect(args.next() == null);
}

test {
    _ = common;
    _ = Shiolink;
    _ = ShioriExe;
}
