const std = @import("std");
const builtin = @import("builtin");
const timeouts = @import("timeouts.zig");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const windows = std.os.windows;
const EnvOverride = if (builtin.os.tag == .linux) @import("shiori_transport").process.EnvOverride else void;

pub const max_payload: usize = 16 * 1024 * 1024;

pub const Kind = enum(u8) {
    ready = 1,
    request = 2,
    response = 3,
    failure = 4,
    shutdown = 5,
    render = 6,
    script = 7,
    configure = 8,
    poll = 9,
    signal = 10,
    request_untranslated = 11,
    script_untranslated = 12,
    value_notify = 13,
    module_unload = 14,
    module_load = 15,
    // Only the supervisor can attest a local SSTP transport. No wire
    // header can change the kind of a frame sent to a resident.
    local_request = 16,
    local_request_untranslated = 17,
    local_script = 18,
    local_script_untranslated = 19,
    local_value_notify = 20,
    saori_request = 21,
    saori_response = 22,

    fn requestsShiori(kind: Kind) bool {
        return switch (kind) {
            .request, .request_untranslated, .local_request, .local_request_untranslated => true,
            else => false,
        };
    }
};

pub const Frame = struct {
    kind: Kind,
    payload: Bytes,
};

/// One writer owns the stream until the entire frame has been sent.
pub fn send(io: Io, file: Io.File, kind: Kind, payload: Bytes) !void {
    if (payload.len > max_payload) return error.FrameTooLarge;
    var header: [9]u8 = undefined;
    header[0..4].* = "YSP1".*;
    header[4] = @backingInt(kind);
    std.mem.writeInt(u32, header[5..9], @intCast(payload.len), .little);
    var writer = file.writerStreaming(io, &.{});
    var parts = [_]Bytes{ &header, payload };
    writer.interface.writeVecAll(&parts) catch return writer.err.?;
}

/// Read just this record; buffering past its end would lose the next header.
fn readExact(io: Io, file: Io.File, dest: []u8) !bool {
    var n: usize = 0;
    while (n < dest.len) {
        n += file.readStreaming(io, &.{dest[n..]}) catch |err| switch (err) {
            error.EndOfStream => if (n == 0) return false else return error.TruncatedFrame,
            else => return err,
        };
    }
    return true;
}

const Header = struct { kind: Kind, len: u32 };

fn readHeader(io: Io, file: Io.File) !?Header {
    var header: [9]u8 = undefined;
    if (!try readExact(io, file, &header)) return null;
    if (!std.mem.eql(u8, header[0..4], "YSP1")) return error.InvalidFrame;
    const kind = std.enums.fromInt(Kind, header[4]) orelse return error.InvalidFrame;
    const len = std.mem.readInt(u32, header[5..9], .little);
    if (len > max_payload) return error.FrameTooLarge;
    return .{ .kind = kind, .len = len };
}

fn readBody(io: Io, allocator: Allocator, file: Io.File, header: Header) !Frame {
    const payload = try allocator.alloc(u8, header.len);
    errdefer allocator.free(payload);
    if (!try readExact(io, file, payload)) return error.TruncatedFrame;
    return .{ .kind = header.kind, .payload = payload };
}

/// Returns null only for EOF between frames. The caller owns `payload`.
pub fn receive(io: Io, allocator: Allocator, file: Io.File) !?Frame {
    return try readBody(io, allocator, file, try readHeader(io, file) orelse return null);
}

/// A synchronous callback on the wrapper's sole exchange task. Context
/// outlives shutdown; both the request and the reply can borrow the scratch.
pub const Reverse = struct {
    context: *anyopaque,
    dispatch: *const fn (*anyopaque, Io, Allocator, Bytes) anyerror!Bytes,
};

pub const Client = struct {
    child: std.process.Child,
    allocator: Allocator,
    /// Exact startup payload, valid until close.
    ready: Bytes,
    ghost: bool,
    reverse: ?Reverse = null,
    job: ?windows.HANDLE = null,

    mutex: Io.Mutex = .init,
    changed: Io.Condition = .init,
    pending: usize = 0,
    next_reply: u64 = 0,
    writing: bool = false,
    shiori_pending: bool = false,
    closing: bool = false,
    aborted: bool = false,
    exited_cleanly: bool = false,

    // The outer deadlines include the nested load + OnBoot, request, or
    // OnClose + unload respectively, plus time for worker-side processing.
    const unload_seconds = 3;

    pub fn spawn(io: Io, allocator: Allocator, argv: []const Bytes) !Client {
        return start(io, allocator, argv, false, null, null);
    }

    /// Start a Linux wrapper with one child-local environment assignment.
    pub fn spawnWithEnv(io: Io, allocator: Allocator, argv: []const Bytes, key: Bytes, value: Bytes) !Client {
        if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
        return start(io, allocator, argv, false, .{ .key = key, .value = value }, null);
    }

    pub fn spawnWithReverse(io: Io, allocator: Allocator, argv: []const Bytes, key: Bytes, value: Bytes, reverse: Reverse) !Client {
        if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
        return start(io, allocator, argv, false, .{ .key = key, .value = value }, reverse);
    }

    /// Start an isolated process tree with ordered, pipelined Ghost calls.
    pub fn spawnGhost(io: Io, allocator: Allocator, argv: []const Bytes) !Client {
        return start(io, allocator, argv, true, null, null);
    }

    fn start(io: Io, allocator: Allocator, argv: []const Bytes, ghost: bool, env_override: ?EnvOverride, reverse: ?Reverse) !Client {
        var client: Client = .{
            .child = try startChild(io, allocator, argv, ghost, env_override),
            .allocator = allocator,
            .ready = "",
            .ghost = ghost,
            .reverse = reverse,
        };
        if (builtin.os.tag == .windows and ghost) {
            client.job = Job.attach(client.child) catch |err| {
                client.child.kill(io);
                return err;
            };
        }
        const startup: Io.Duration = .fromSeconds(timeouts.wrapper_request_s + if (ghost) timeouts.ghost_request_s else 0);
        const hello = (try client.transact(io, allocator, null, startup)).?;
        client.ready = hello.payload;
        if (hello.kind == .failure) {
            const role: Bytes = if (ghost) "Ghost" else "wrapper";
            std.debug.print("yassp: {s} startup failed: {s}\n", .{ role, hello.payload[0..@min(hello.payload.len, 256)] });
            client.reverse = null; // Initialization failed before the shutdown loop.
            client.close(io);
            return error.ChildInitializationFailed;
        }
        return client;
    }

    /// A .failure is a normal peer reply, not a broken
    /// transport. Both it and .response are returned unchanged in `arena`.
    /// EOF, a truncated reply or a broken pipe disconnects this client.
    pub fn call(self: *Client, io: Io, arena: Allocator, kind: Kind, input: Bytes) !Frame {
        switch (kind) {
            .request, .render, .script => {},
            .module_unload, .module_load => if (self.ghost or input.len != 0) return error.InvalidFrame,
            .configure, .poll, .signal, .request_untranslated, .script_untranslated, .value_notify, .local_request, .local_request_untranslated, .local_script, .local_script_untranslated, .local_value_notify => if (!self.ghost) return error.InvalidFrame,
            else => return error.InvalidFrame,
        }
        if (input.len > max_payload) return error.FrameTooLarge;
        const limit: Io.Duration = .fromSeconds(if (self.ghost) timeouts.ghost_request_s else timeouts.wrapper_request_s);
        return (try self.transact(io, arena, .{ .kind = kind, .payload = input }, limit)).?;
    }

    pub fn close(self: *Client, io: Io) void {
        self.shutdown(io) catch {};
    }

    /// Like close, always release the startup payload. Removal also needs
    /// proof the child acknowledged shutdown by exiting successfully.
    pub fn shutdown(self: *Client, io: Io) !void {
        const limit: Io.Duration = .fromSeconds(unload_seconds + if (self.ghost) timeouts.ghost_request_s else 0);
        const stop: Frame = .{ .kind = .shutdown, .payload = "" };
        const result = self.transact(io, self.allocator, stop, limit);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.allocator.free(self.ready);
        self.ready = "";
        _ = try result;
        if (!self.exited_cleanly) return error.ChildExitFailed;
    }

    // Assign tickets in wire order. A wrapper admits just one operation.
    // A Ghost has four worker slots, but only one SHIORI thread; leave
    // room for local work instead of queueing more calls to the same DLL.
    fn reserve(self: *Client, io: Io, kind: Kind) !u64 {
        if (kind == .shutdown or kind == .ready)
            self.mutex.lockUncancelable(io)
        else
            try self.mutex.lock(io);
        defer self.mutex.unlock(io);
        if (kind == .shutdown) {
            if (self.closing) return error.ChildDisconnected;
            self.closing = true;
            self.changed.broadcast(io);
            while (self.pending != 0) self.changed.waitUncancelable(io, &self.mutex);
        } else {
            const capacity: usize = if (self.ghost) 4 else 1;
            while (!self.closing and !self.aborted and
                (self.writing or self.pending == capacity or (kind.requestsShiori() and self.shiori_pending)))
                try self.changed.wait(io, &self.mutex);
            if (kind != .ready) try io.checkCancel();
            if (self.closing) return error.ChildDisconnected;
        }
        if (self.aborted) return error.ChildDisconnected;
        const ticket = self.next_reply +% self.pending;
        self.pending += 1;
        self.writing = true;
        if (kind.requestsShiori()) self.shiori_pending = true;
        return ticket;
    }

    fn awaitReplyTurn(self: *Client, io: Io, ticket: u64) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.writing = false;
        self.changed.broadcast(io);
        while (!self.aborted and ticket != self.next_reply)
            try self.changed.wait(io, &self.mutex);
        if (self.aborted) return error.ChildDisconnected;
    }

    fn abort(self: *Client, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        if (self.aborted) return;
        self.aborted = true;
        self.terminate();
        self.changed.broadcast(io);
    }

    fn retire(self: *Client, io: Io, kind: Kind) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.pending -= 1;
        self.next_reply +%= 1;
        if (kind.requestsShiori()) self.shiori_pending = false;
        // Only the last operation can release handles or the process ID.
        if (self.pending == 0 and (self.aborted or kind == .shutdown)) self.reap(io);
        self.changed.broadcast(io);
    }

    // One deadline covers both pipe directions, including blocked writes to
    // a child that stopped consuming input. Only the caller ever reaps it.
    fn transact(self: *Client, io: Io, arena: Allocator, outgoing: ?Frame, limit: Io.Duration) !?Frame {
        const kind: Kind = if (outgoing) |frame| frame.kind else .ready;
        const ticket = try self.reserve(io, kind);
        // Only admitted Ghost calls own a position on the shared wire. A
        // listener can cancel a queued call, but not abandon half a frame.
        // The exchange task and its timeout remain independently cancelable.
        const old = if (self.ghost and kind != .ready and kind != .shutdown) io.swapCancelProtection(.blocked) else null;
        defer if (old) |state| {
            _ = io.swapCancelProtection(state);
        };
        defer self.retire(io, kind);
        var done: Io.Event = .unset;
        var work = io.concurrent(exchange, .{ self, io, arena, outgoing, ticket, &done }) catch |err| {
            self.abort(io);
            return err;
        };
        errdefer {
            // Wake a synchronous pipe write or process wait before joining.
            self.abort(io);
            if (work.cancel(io)) |late| {
                if (late) |frame| arena.free(frame.payload);
            } else |_| {}
        }
        try done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = limit } });
        return work.await(io) catch |err| switch (err) {
            error.BrokenPipe, error.TruncatedFrame => error.ChildDisconnected,
            else => err,
        };
    }

    fn exchange(self: *Client, io: Io, arena: Allocator, outgoing: ?Frame, ticket: u64, done: *Io.Event) !?Frame {
        defer done.set(io);
        if (outgoing) |frame| try send(io, self.child.stdin.?, frame.kind, frame.payload);
        const stopping = outgoing != null and outgoing.?.kind == .shutdown;
        if (!stopping or self.reverse != null) {
            try self.awaitReplyTurn(io, ticket);
            const input = self.child.stdout.?;
            while (true) {
                const header = try readHeader(io, input) orelse return error.ChildDisconnected;
                if (header.kind == .saori_request) {
                    const reverse = self.reverse orelse return error.InvalidFrame;
                    // Never take another ticket or extend this transaction's deadline.
                    // Neither caller allocator is necessarily shorter-lived than the Ghost.
                    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
                    defer scratch.deinit();
                    const request = try readBody(io, scratch.allocator(), input, header);
                    const response = try reverse.dispatch(reverse.context, io, scratch.allocator(), request.payload);
                    try send(io, self.child.stdin.?, .saori_response, response);
                    continue;
                }
                if (stopping) {
                    if (header.kind != .response or header.len != 0) return error.InvalidFrame;
                    break;
                }
                const expected: Kind = if (outgoing == null) .ready else .response;
                if (header.kind != expected and header.kind != .failure) return error.InvalidFrame;
                return try readBody(io, arena, input, header);
            }
        }
        self.child.stdin.?.close(io);
        self.child.stdin = null;
        try waitForExit(self.child.id.?);
        return null;
    }

    // Never consume the exit status here: a timeout racing a POSIX wait
    // must not signal a PID that has already been released for reuse.
    fn waitForExit(id: std.process.Child.Id) !void {
        switch (builtin.os.tag) {
            .windows => {
                if (windows.ntdll.NtWaitForSingleObject(id, .FALSE, null) != windows.NTSTATUS.WAIT_0)
                    return error.ChildWaitFailed;
            },
            .linux => {
                const linux = std.os.linux;
                var info: linux.siginfo_t = undefined;
                while (true) switch (linux.errno(linux.waitid(.PID, id, &info, linux.W.EXITED | linux.W.NOWAIT, null))) {
                    .SUCCESS => return,
                    .INTR => continue,
                    else => return error.ChildWaitFailed,
                };
            },
            else => return error.UnsupportedPlatform,
        }
    }

    fn terminate(self: *Client) void {
        const id = self.child.id.?;
        if (builtin.os.tag == .windows) {
            if (self.job) |job| {
                if (Job.TerminateJobObject(job, 1).toBool()) return;
            }
            _ = windows.ntdll.NtTerminateProcess(id, .UNSUCCESSFUL);
        } else {
            // The Ghost is its group's leader; wrappers inherit that group.
            // Child.kill uses catchable SIGTERM on POSIX.
            std.posix.kill(if (self.ghost) -id else id, .KILL) catch {};
        }
    }

    fn reap(self: *Client, io: Io) void {
        const old = io.swapCancelProtection(.blocked);
        defer _ = io.swapCancelProtection(old);
        // Even after graceful exit, don't leave background descendants.
        // Do this before wait releases the group leader's PID.
        if (builtin.os.tag == .linux and self.ghost and !self.aborted) self.terminate();
        if (builtin.os.tag == .windows) {
            if (self.job) |job| {
                windows.CloseHandle(job);
                self.job = null;
            }
        }
        const term = self.child.wait(io) catch {
            self.child.kill(io);
            return;
        };
        self.exited_cleanly = term.success();
    }
};

const Job = struct {
    // JOBOBJECT_EXTENDED_LIMIT_INFORMATION, using native pointer widths.
    const Limits = extern struct {
        basic: extern struct {
            process_time: i64,
            job_time: i64,
            flags: u32,
            min_working_set: usize,
            max_working_set: usize,
            active_process_limit: u32,
            affinity: usize,
            priority: u32,
            scheduling: u32,
        },
        io_counters: [6]u64,
        memory_limits_and_peaks: [4]usize,
    };

    extern "kernel32" fn CreateJobObjectW(attributes: ?*anyopaque, name: ?[*:0]const u16) callconv(.winapi) ?windows.HANDLE;
    extern "kernel32" fn SetInformationJobObject(job: windows.HANDLE, class: u32, data: *const Limits, len: u32) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn AssignProcessToJobObject(job: windows.HANDLE, process: windows.HANDLE) callconv(.winapi) windows.BOOL;
    extern "kernel32" fn TerminateJobObject(job: windows.HANDLE, code: u32) callconv(.winapi) windows.BOOL;

    // The Ghost starts suspended so it cannot spawn a wrapper outside the job.
    fn attach(child: std.process.Child) !windows.HANDLE {
        const job = CreateJobObjectW(null, null) orelse return error.JobCreationFailed;
        errdefer windows.CloseHandle(job);
        const extended_limit_information = 9;
        const kill_on_job_close = 0x2000;
        var limits = std.mem.zeroes(Limits);
        limits.basic.flags = kill_on_job_close;
        if (!SetInformationJobObject(job, extended_limit_information, &limits, @sizeOf(Limits)).toBool())
            return error.JobConfigurationFailed;
        if (!AssignProcessToJobObject(job, child.id.?).toBool()) return error.JobAssignmentFailed;
        if (windows.ntdll.NtResumeThread(child.thread_handle, null) != .SUCCESS) return error.GhostResumeFailed;
        return job;
    }
};

// Windows creates transient inheritable handles for the child. Avoid
// cross-inheriting them on simultaneous spawns, and don't pass a Ghost's
// supervisor pipes on to its wrapper (which would keep EOF from arriving).
var spawn_mutex: Io.Mutex = .init;

extern "kernel32" fn GetFileType(handle: windows.HANDLE) callconv(.winapi) u32;
extern "kernel32" fn SetHandleInformation(handle: windows.HANDLE, mask: u32, flags: u32) callconv(.winapi) windows.BOOL;

/// Keep the supervisor's protocol pipes out of nested clients. POSIX spawn
/// replaces descriptors 0 and 1; Windows inherits handles independently.
pub fn protectPipes() !void {
    if (builtin.os.tag != .windows) return;
    const file_type_pipe = 3;
    const handle_flag_inherit = 1;
    for ([_]Io.File{ .stdin(), .stdout() }) |file| {
        if (GetFileType(file.handle) == file_type_pipe and
            !SetHandleInformation(file.handle, handle_flag_inherit, 0).toBool())
            return error.PipeInheritanceFailed;
    }
}

/// Streaming HTTP has an idle deadline rather than a per-RPC timeout.
pub fn spawnWeb(io: Io, allocator: Allocator, exe: Bytes) !std.process.Child {
    return startChild(io, allocator, &.{ exe, "__web" }, false, null);
}

fn startChild(io: Io, allocator: Allocator, argv: []const Bytes, ghost: bool, env_override: ?EnvOverride) !std.process.Child {
    if (builtin.os.tag == .linux) {
        // Self and sibling executable paths are exact. A bare launcher such
        // as wine is resolved in PATH, without a shell or argument parsing.
        return @import("shiori_transport").process.spawn(allocator, argv, .{
            .search_path = !ghost and argv.len > 0 and std.mem.findScalar(u8, argv[0], '/') == null,
            .env_override = env_override,
            .new_process_group = ghost,
            .inherit_stderr = ghost,
        });
    }
    if (builtin.os.tag == .windows) try spawn_mutex.lock(io);
    defer if (builtin.os.tag == .windows) spawn_mutex.unlock(io);
    try protectPipes();
    return std.process.spawn(io, .{
        .argv = argv,
        .stdin = .pipe,
        .stdout = .pipe,
        .stderr = if (ghost) .inherit else .ignore,
        .create_no_window = true,
        .start_suspended = builtin.os.tag == .windows and ghost,
    });
}

test "send writes exact little-endian binary frames and rejects oversized data before writing" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const file = try tmp.dir.createFile(io, "frames", .{});
        defer file.close(io);
        const too_big = try std.heap.page_allocator.alloc(u8, 16 * 1024 * 1024 + 1);
        defer std.heap.page_allocator.free(too_big);
        try testing.expectError(error.FrameTooLarge, send(io, file, .request, too_big));
        try send(io, file, .script, "a\x00\xff\r\n");
        try send(io, file, .shutdown, "");
    }
    var bytes: [32]u8 = undefined;
    try testing.expectEqualSlices(u8, "YSP1\x07\x05\x00\x00\x00a\x00\xff\r\nYSP1\x05\x00\x00\x00\x00", try tmp.dir.readFile(io, "frames", &bytes));
}

test "receive consumes only one frame at a time and distinguishes empty payload from EOF" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "frames",
        .data = "YSP1\x01\x00\x00\x00\x00YSP1\x03\x04\x00\x00\x00\xff\x00\r\n",
    });
    const file = try tmp.dir.openFile(io, "frames", .{});
    defer file.close(io);
    const ready = (try receive(io, testing.allocator, file)).?;
    defer testing.allocator.free(ready.payload);
    try testing.expectEqual(Kind.ready, ready.kind);
    try testing.expectEqualStrings("", ready.payload);
    const response = (try receive(io, testing.allocator, file)).?;
    defer testing.allocator.free(response.payload);
    try testing.expectEqual(Kind.response, response.kind);
    try testing.expectEqualSlices(u8, "\xff\x00\r\n", response.payload);
    try testing.expect(try receive(io, testing.allocator, file) == null);
}

test "receive rejects invalid headers and truncated frames without retaining partial data" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]struct { []const u8, anyerror }{
        .{ "YSP2\x02\x00\x00\x00\x00", error.InvalidFrame },
        .{ "YSP1\xff\x00\x00\x00\x00", error.InvalidFrame },
        .{ "YSP1\x02\x01\x00\x00\x01", error.FrameTooLarge },
        .{ "Y", error.TruncatedFrame },
        .{ "YSP1\x02\x01\x00\x00", error.TruncatedFrame },
        .{ "YSP1\x02\x01\x00\x00\x00", error.TruncatedFrame },
        .{ "YSP1\x02\x04\x00\x00\x00a\x00", error.TruncatedFrame },
    }) |case| {
        try tmp.dir.writeFile(io, .{ .sub_path = "in", .data = case[0] });
        const file = try tmp.dir.openFile(io, "in", .{});
        defer file.close(io);
        try testing.expectError(case[1], receive(io, testing.allocator, file));
    }
}

test "missing child executable is a spawn error, not a protocol failure" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    const path = try std.fs.path.join(testing.allocator, &.{ dir, "missing.exe" });
    defer testing.allocator.free(path);
    try testing.expectError(error.FileNotFound, Client.spawn(io, testing.allocator, &.{path}));
    try testing.expectError(error.FileNotFound, Client.spawnGhost(io, testing.allocator, &.{path}));
}

test "failed Linux Ghost and wrapper launches release both pipes and reap the failed child" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{
        .sub_path = "bad-image",
        .data = "exit 0\n",
        .flags = .{ .permissions = .executable_file },
    });
    const image = try tmp.dir.realPathFileAlloc(io, "bad-image", testing.allocator);
    defer testing.allocator.free(image);
    const absent = try std.fmt.allocPrint(testing.allocator, "missing-yassp-{s}", .{tmp.sub_path});
    defer testing.allocator.free(absent);
    const fd_dir = try Io.Dir.openDirAbsolute(io, "/proc/self/fd", .{ .iterate = true });
    defer fd_dir.close(io);
    var fds = fd_dir.iterate();
    var initial: usize = 0;
    while (try fds.next(io)) |_| initial += 1;
    const children = "/proc/thread-self/children";
    var before: [4096]u8 = undefined;
    var after: [4096]u8 = undefined;
    const pids = try Io.Dir.cwd().readFile(io, children, &before);
    try testing.expectError(error.InvalidExe, Client.spawnGhost(io, testing.allocator, &.{image}));
    try testing.expectError(error.FileNotFound, Client.spawn(io, testing.allocator, &.{absent}));
    fds = fd_dir.iterate();
    var final: usize = 0;
    while (try fds.next(io)) |_| final += 1;
    try testing.expectEqual(initial, final);
    try testing.expectEqualStrings(pids, try Io.Dir.cwd().readFile(io, children, &after));
}

test "bare launcher name searches PATH and the new process retains the parent environment" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const path = std.mem.span(std.c.getenv("PATH") orelse return error.SkipZigTest);
    var client = try Client.spawn(testing.io, testing.allocator, &.{
        "sh",  "-c",
        \\test "$PATH" = "$1" || exit 1
        \\printf 'YSP1\001\004\000\000\000path'
        \\IFS= read -r stop
        ,
        "ipc", path,
    });
    defer client.close(testing.io);
    try testing.expectEqualStrings("path", client.ready);
}

test "wrapper environment replaces one inherited key without duplicates or parent changes" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const path = std.mem.span(std.c.getenv("PATH") orelse return error.SkipZigTest);
    const home = std.mem.span(std.c.getenv("HOME") orelse return error.SkipZigTest);
    const original = try testing.allocator.dupe(u8, home);
    defer testing.allocator.free(original);
    var client = try Client.spawnWithEnv(testing.io, testing.allocator, &.{
        "sh",  "-c",
        \\test "$PATH" = "$1" || exit 1
        \\test "$(grep -zc '^HOME=' /proc/$$/environ)" = 1 || exit 2
        \\printf 'YSP1\001\004\000\000\000%s' "$HOME"
        \\IFS= read -r stop
        ,
        "ipc", path,
    }, "HOME", "a =b");
    defer client.close(testing.io);
    try testing.expectEqualStrings("a =b", client.ready);
    try testing.expectEqualStrings(original, std.mem.span(std.c.getenv("HOME").?));
}

test "wrapper environment adds an empty value without hiding longer keys" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const path = std.mem.span(std.c.getenv("PATH") orelse return error.SkipZigTest);
    var client = try Client.spawnWithEnv(testing.io, testing.allocator, &.{
        "/bin/sh", "-c",
        \\test "$PATH" = "$1" || exit 1
        \\test "${PAT-unset}" = "" || exit 2
        \\printf 'YSP1\001\003\000\000\000set'
        \\IFS= read -r stop
        ,
        "ipc",     path,
    }, "PAT", "");
    defer client.close(testing.io);
    try testing.expectEqualStrings("set", client.ready);
}

test "wrapper environment rejects malformed assignments before executing the launcher" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]struct { Bytes, Bytes }{
        .{ "", "value" },
        .{ "NAME=OTHER", "value" },
        .{ "NAME\x00OTHER", "value" },
        .{ "NAME", "v\x00alue" },
    }) |pair| {
        try testing.expectError(error.InvalidArgument, Client.spawnWithEnv(testing.io, testing.allocator, &.{ "/bin/sh", "-c", "exit 1" }, pair[0], pair[1]));
    }
}

test "client preserves ready and per-request failure, then sends shutdown before reaping" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var buf: [std.fs.max_path_bytes]u8 = undefined;
    const dir = buf[0..try tmp.dir.realPath(io, &buf)];
    var client = try Client.spawn(io, testing.allocator, &.{
        "/bin/sh", "-c",
        \\printf 'YSP1\001\004\000\000\000boot'
        \\IFS= read -r line || exit 1
        \\printf 'YSP1\004\003\000\000\000bad'
        \\IFS= read -r line || exit 1
        \\printf 'YSP1\003\003\000\000\000a\000b'
        \\exec dd bs=1 count=9 of="$1/stop"
        ,
        "ipc",     dir,
    });
    defer client.close(io);
    const failure = try client.call(io, testing.allocator, .request, "one\n");
    defer testing.allocator.free(failure.payload);
    try testing.expectEqual(Kind.failure, failure.kind);
    try testing.expectEqualStrings("bad", failure.payload);
    const response = try client.call(io, testing.allocator, .render, "2\n");
    defer testing.allocator.free(response.payload);
    try testing.expectEqual(Kind.response, response.kind);
    try testing.expectEqualSlices(u8, "a\x00b", response.payload);
    try testing.expectEqualStrings("boot", client.ready);
    client.close(io);
    try testing.expectEqualSlices(u8, "YSP1\x05\x00\x00\x00\x00", try tmp.dir.readFile(io, "stop", &buf));
}

const ReversePeer = struct {
    count: usize = 0,

    fn spawn(self: *ReversePeer, script: Bytes) !Client {
        return Client.spawnWithReverse(testing.io, testing.allocator, &.{ "/bin/sh", "-c", script }, "ROLE", "wrapper", .{
            .context = self,
            .dispatch = dispatch,
        });
    }

    fn dispatch(ctx: *anyopaque, _: Io, arena: Allocator, bytes: Bytes) !Bytes {
        const self: *ReversePeer = @ptrCast(@alignCast(ctx));
        self.count += 1;
        if (std.mem.eql(u8, bytes, "bad")) return "SAORI/1.0 400 Bad Request\r\n\r\n";
        try testing.expectEqualStrings("a\x00\xff\r\n\r\n", bytes);
        return arena.dupe(u8, "b\xff\x00\r\n\r\n");
    }

    const ready = "printf 'YSP1\\001\\000\\000\\000\\000'; ";
    const query = "printf 'YSP1\\025\\007\\000\\000\\000a\\000\\377\\r\\n\\r\\n'; ";
    const read_stop = "dd bs=1 count=9 >/dev/null; ";
};

test "reverse calls preserve opaque bytes through startup, multiple requests and unload" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var peer: ReversePeer = .{};
    var client = try peer.spawn(
        \\set -e
        \\test "$ROLE" = wrapper
        \\query() {
        \\  printf 'YSP1\025\007\000\000\000a\000\377\r\n\r\n'
        \\  test "$(dd bs=1 count=16 | od -An -tx1 | tr -d ' \n')" = 59535031160700000062ff000d0a0d0a
        \\}
        \\query
        \\printf 'YSP1\001\004\000\000\000boot'
        \\dd bs=1 count=10 >/dev/null
        \\printf 'YSP1\025\003\000\000\000bad'
        \\test "$(dd bs=1 count=38 | tail -c 29 | tr -d '\r\n')" = 'SAORI/1.0 400 Bad Request'
        \\query
        \\printf 'YSP1\004\003\000\000\000bad'
        \\dd bs=1 count=10 >/dev/null
        \\query
        \\printf 'YSP1\003\002\000\000\000ok'
        \\dd bs=1 count=9 >/dev/null
        \\query
        \\printf 'YSP1\003\000\000\000\000'
    );
    errdefer client.close(io);
    try testing.expectEqualStrings("boot", client.ready);
    try testing.expectEqual(1, peer.count);
    for ([_]Kind{ .saori_request, .saori_response }) |kind|
        try testing.expectError(error.InvalidFrame, client.call(io, testing.allocator, kind, ""));
    const failure = try client.call(io, testing.allocator, .request, "1");
    defer testing.allocator.free(failure.payload);
    try testing.expectEqual(Kind.failure, failure.kind);
    try testing.expectEqualStrings("bad", failure.payload);
    const reply = try client.call(io, testing.allocator, .request, "2");
    defer testing.allocator.free(reply.payload);
    try testing.expectEqualStrings("ok", reply.payload);
    try testing.expectEqual(4, peer.count);
    try client.shutdown(io);
    try testing.expectEqual(5, peer.count);
    try testing.expect(client.child.id == null);
}

test "reverse frames require a bound wrapper, the correct direction and an empty shutdown acknowledgement" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    const argv = &[_]Bytes{ "/bin/sh", "-c", ReversePeer.query };
    try testing.expectError(error.InvalidFrame, Client.spawn(io, testing.allocator, argv));
    try testing.expectError(error.InvalidFrame, Client.spawnGhost(io, testing.allocator, argv));
    var peer: ReversePeer = .{};
    try testing.expectError(error.InvalidFrame, peer.spawn("printf 'YSP1\\026\\000\\000\\000\\000'"));
    try testing.expectError(error.ChildInitializationFailed, peer.spawn("printf 'YSP1\\004\\003\\000\\000\\000bad'; cat >/dev/null"));
    const stop = ReversePeer.ready ++ ReversePeer.read_stop;
    for ([_]struct { Bytes, anyerror }{
        .{ stop ++ "exit 0", error.ChildDisconnected },
        .{ stop ++ "printf 'YSP1\\004\\000\\000\\000\\000'", error.InvalidFrame },
        .{ stop ++ "printf 'YSP1\\003\\001\\000\\000\\000x'", error.InvalidFrame },
        .{ stop ++ "printf 'YSP1\\003\\000\\000\\000\\000'; exit 1", error.ChildExitFailed },
    }) |case| {
        var client = try peer.spawn(case[0]);
        try testing.expectError(case[1], client.shutdown(io));
        try testing.expect(client.child.id == null);
    }
}

test "reverse exchange shares the outer deadline and reaps a disconnected or stalled wrapper" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    const start = ReversePeer.ready ++ "IFS= read -r line; ";
    const after = start ++ ReversePeer.query ++ "dd bs=1 count=16 >/dev/null; ";
    for ([_]struct { Bytes, anyerror }{
        .{ start ++ "printf 'YSP1\\025\\001\\000\\000\\000'", error.ChildDisconnected },
        .{ start ++ "printf 'YSP1\\025\\001\\000\\000\\001'", error.FrameTooLarge },
        .{ after ++ "exit 0", error.ChildDisconnected },
        .{ after ++ ReversePeer.ready, error.InvalidFrame },
        .{ after ++ "exec /bin/sleep 5", error.Timeout },
    }) |case| {
        var peer: ReversePeer = .{};
        var client = try peer.spawn(case[0]);
        defer client.close(io);
        const request: Frame = .{ .kind = .request, .payload = "event\n" };
        try testing.expectError(case[1], client.transact(io, testing.allocator, request, .fromMilliseconds(250)));
        if (case[1] == error.Timeout) try testing.expectEqual(1, peer.count);
        try testing.expect(client.child.id == null);
        try testing.expectError(error.ChildDisconnected, client.call(io, testing.allocator, .request, "next"));
    }
}

test "vanish checked IPC shutdown distinguishes clean exit from a failed wrapper or resident" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]bool{ false, true }) |ghost| {
        for ([_]Bytes{ "0", "8" }) |code| {
            const argv = &[_]Bytes{
                "/bin/sh", "-c",
                \\printf 'YSP1\001\000\000\000\000'
                \\IFS= read -r stop
                \\exit "$1"
                ,
                "fixture", code,
            };
            var client = if (ghost) try Client.spawnGhost(testing.io, testing.allocator, argv) else try Client.spawn(testing.io, testing.allocator, argv);
            if (code[0] == '0') {
                try client.shutdown(testing.io);
            } else try testing.expectError(error.ChildExitFailed, client.shutdown(testing.io));
            try testing.expect(client.child.id == null);
        }
    }
}

test "client distinguishes startup failure, unexpected handshake and child exit" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    for ([_]struct { []const u8, anyerror }{
        .{ "printf 'YSP1\\004\\003\\000\\000\\000bad'", error.ChildInitializationFailed },
        .{ "printf 'YSP1\\003\\001\\000\\000\\000x'", error.InvalidFrame },
        .{ "exit 7", error.ChildDisconnected },
    }) |case| {
        try testing.expectError(case[1], Client.spawn(testing.io, testing.allocator, &.{ "/bin/sh", "-c", case[0] }));
    }
}

test "closed request pipe, EOF and truncated responses each disconnect only that client" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    const ready = "printf 'YSP1\\001\\000\\000\\000\\000'";
    for ([_]Bytes{
        "exec 0<&-; " ++ ready,
        ready ++ "; IFS= read -r line; exit 7",
        ready ++ "; IFS= read -r line; printf 'YSP1\\003\\002\\000\\000\\000x'",
    }) |script| {
        var client = try Client.spawn(io, testing.allocator, &.{ "/bin/sh", "-c", script });
        defer client.close(io);
        try testing.expectError(error.ChildDisconnected, client.call(io, testing.allocator, .request, "event\n"));
        try testing.expectError(error.ChildDisconnected, client.call(io, testing.allocator, .request, "next\n"));
    }
}

test "listener cancellation drops queued Ghost work but admitted frames keep their deadline" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var client = try Client.spawnGhost(io, testing.allocator, &.{
        "/bin/sh", "-c",
        \\printf 'YSP1\001\000\000\000\000'
        \\IFS= read -r request || exit 1
        \\exec /bin/sleep 5
    });
    defer client.close(io);
    const frame: Frame = .{ .kind = .request, .payload = "stall\n" };
    var first = try io.concurrent(Client.transact, .{ &client, io, testing.allocator, frame, .fromMilliseconds(250) });
    defer _ = first.cancel(io) catch {};
    {
        client.mutex.lockUncancelable(io);
        defer client.mutex.unlock(io);
        while (!client.aborted and (!client.shiori_pending or client.writing))
            try client.changed.wait(io, &client.mutex);
    }
    var queued = try io.concurrent(Client.call, .{ &client, io, testing.allocator, .request, "queued\n" });
    try testing.expectError(error.Canceled, queued.cancel(io));
    try testing.expectError(error.Timeout, first.cancel(io));
    try testing.expectError(error.ChildDisconnected, client.call(io, testing.allocator, .request, "after timeout"));
}

test "deadline interrupts a blocked pipe write even if the child ignores SIGTERM" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var client = try Client.spawn(io, testing.allocator, &.{
        "/bin/sh", "-c",
        \\trap '' TERM
        \\printf 'YSP1\001\000\000\000\000'
        \\exec /bin/sleep 20
    });
    defer client.close(io);
    const large = try testing.allocator.alloc(u8, 2 * 1024 * 1024);
    defer testing.allocator.free(large);
    @memset(large, 'x');
    try testing.expectError(error.Timeout, client.transact(io, testing.allocator, .{ .kind = .request, .payload = large }, .fromMilliseconds(50)));
    try testing.expectError(error.ChildDisconnected, client.call(io, testing.allocator, .request, "after timeout"));
}

test "a child that closes its pipes but stalls during unload cannot hold shutdown open" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var client = try Client.spawn(io, testing.allocator, &.{
        "/bin/sh", "-c",
        \\trap '' TERM
        \\printf 'YSP1\001\000\000\000\000'
        \\exec 1>&-
        \\exec /bin/sleep 20
    });
    defer client.close(io);
    const stop: Frame = .{ .kind = .shutdown, .payload = "" };
    try testing.expectError(error.Timeout, client.transact(io, testing.allocator, stop, .fromMilliseconds(50)));
    try testing.expectError(error.ChildDisconnected, client.call(io, testing.allocator, .request, "after shutdown"));
}

test "a Ghost can receive a render before answering SHIORI and keeps replies paired" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    // No response is possible until both requests have reached the worker.
    var client = try Client.spawnGhost(io, testing.allocator, &.{
        "/bin/sh", "-c",
        \\printf 'YSP1\001\000\000\000\000'
        \\IFS= read -r first || exit 1
        \\IFS= read -r second || exit 2
        \\for line in "$first" "$second"; do
        \\  case "$line" in
        \\    *q) printf 'YSP1\004\003\000\000\000bad' ;;
        \\    *r) printf 'YSP1\003\003\000\000\000png' ;;
        \\    *) exit 3 ;;
        \\  esac
        \\done
        \\IFS= read -r stop || exit 0
    });
    defer client.close(io);
    var pending = try io.concurrent(Client.call, .{ &client, io, testing.allocator, .request, "q\n" });
    defer if (pending.await(io)) |frame| testing.allocator.free(frame.payload) else |_| {};
    const image = try client.call(io, testing.allocator, .render, "r\n");
    defer testing.allocator.free(image.payload);
    const shiori = try pending.await(io);
    try testing.expectEqual(Kind.failure, shiori.kind);
    try testing.expectEqualStrings("bad", shiori.payload);
    try testing.expectEqual(Kind.response, image.kind);
    try testing.expectEqualStrings("png", image.payload);
}

test "Ghost timeout also closes pipes held by a stalled grandchild" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    const linux = std.os.linux;
    var client = try Client.spawnGhost(io, testing.allocator, &.{
        "/bin/sh", "-c",
        \\trap '' TERM
        \\/bin/sleep 5 &
        \\printf 'YSP1\001\000\000\000\000'
        \\wait
    });
    defer client.close(io);
    // A separate read handle observes HUP only once *all* writers have died.
    const copy = linux.dup(client.child.stdout.?.handle);
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(copy));
    defer _ = linux.close(@intCast(copy));
    const request: Frame = .{ .kind = .request, .payload = "stall" };
    try testing.expectError(error.Timeout, client.transact(io, testing.allocator, request, .fromMilliseconds(50)));
    var polls = [_]std.posix.pollfd{.{ .fd = @intCast(copy), .events = std.posix.POLL.IN, .revents = 0 }};
    _ = try std.posix.poll(&polls, 1000);
    try testing.expect(polls[0].revents & std.posix.POLL.HUP != 0);
}
