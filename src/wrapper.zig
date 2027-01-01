const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;
const ipc = @import("ipc.zig");
const protocol = @import("protocol.zig");
const version = @import("wrapper/pe_version.zig");
const first = @import("wrapper/first.zig");
const windows = builtin.os.tag == .windows;
const Machine = std.coff.IMAGE.FILE.MACHINE;

/// A PE machine code, or null for a native Linux shared object.
fn moduleMachine(io: Io, file: Io.File) !?Machine {
    var header: [64]u8 = undefined;
    const n = try file.readPositionalAll(io, &header, 0);
    if (n < 20) return error.InvalidModule;
    if (builtin.os.tag == .linux and std.mem.eql(u8, header[0..4], "\x7fELF")) {
        const endian = builtin.cpu.arch.endian();
        if (header[4] != (if (@sizeOf(usize) == 8) @as(u8, 2) else 1) or
            header[5] != (if (endian == .little) @as(u8, 1) else 2) or
            std.mem.readInt(u16, header[18..20], endian) != @backingInt(builtin.target.toElfMachine()))
            return error.IncompatibleArchitecture;
        if (std.mem.readInt(u16, header[16..18], endian) != @backingInt(std.elf.ET.DYN)) return error.InvalidModule;
        return null;
    }
    if (n < header.len or !std.mem.eql(u8, header[0..2], "MZ")) return error.InvalidModule;
    const offset = std.mem.readInt(u32, header[60..64], .little);
    var pe: [6]u8 = undefined;
    if (offset < header.len or try file.readPositionalAll(io, &pe, offset) != pe.len or
        !std.mem.eql(u8, pe[0..4], "PE\x00\x00")) return error.InvalidModule;
    return @as(Machine, @fromBackingInt(@intCast(std.mem.readInt(u16, pe[4..6], .little))));
}

/// Only for package resolution, never an explicit `module TYPE FILE` call.
pub fn preferNative(io: Io, arena: Allocator, selected: Bytes) !Bytes {
    if (builtin.os.tag != .linux) return selected;
    const original = try Io.Dir.openFileAbsolute(io, selected, .{ .follow_symlinks = false });
    defer original.close(io);
    const engine = try version.identify(io, original) orelse return selected;
    return try nativePeer(io, arena, selected, engine) orelse selected;
}

fn nativePeer(io: Io, arena: Allocator, selected: Bytes, engine: version.Engine) !?Bytes {
    const filename: Bytes = switch (engine) {
        .yaya => "libaya5.so",
        .satori => "libsatori.so",
        .kawari => "libshiori.so",
    };
    const folder = Io.Dir.path.dirname(selected) orelse return null;
    const candidate = try Io.Dir.path.join(arena, &.{ folder, filename });
    const stat = Io.Dir.cwd().statFile(io, candidate, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied, error.PermissionDenied => return null,
        else => return err,
    };
    if (stat.kind != .file) return null;
    const file = Io.Dir.openFileAbsolute(io, candidate, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied, error.PermissionDenied, error.SymLinkLoop => return null,
        else => return err,
    };
    defer file.close(io);
    const pe = moduleMachine(io, file) catch |err| switch (err) {
        error.InvalidModule, error.IncompatibleArchitecture => return null,
        else => return err,
    };
    return if (pe == null) candidate else null;
}

fn windowsExecutable(arena: Allocator, self_exe: Bytes, host: Machine, module: Machine) !Bytes {
    if (host == module) return self_exe;
    if (module != .I386 or (host != .AMD64 and host != .ARM64)) return error.IncompatibleArchitecture;
    return i386Wrapper(arena, self_exe);
}

fn i386Wrapper(arena: Allocator, self_exe: Bytes) !Bytes {
    const dir = Io.Dir.path.dirname(self_exe) orelse return error.InvalidExecutablePath;
    return Io.Dir.path.join(arena, &.{ dir, "yassp-wrapper-i386.exe" });
}

/// Check the resolved module, not its extension. Desktop selection happens
/// before creating the child, outside the IPC startup deadline.
pub fn needsWine(io: Io, dll_path: Bytes) !bool {
    if (builtin.os.tag != .linux) return false;
    const file = try Io.Dir.openFileAbsolute(io, dll_path, .{});
    defer file.close(io);
    return try moduleMachine(io, file) == .I386;
}

/// Build argv without running Wine or consulting the user's prefixes.
pub fn command(io: Io, arena: Allocator, self_exe: Bytes, kind: Bytes, dll_path: Bytes) ![]const Bytes {
    const path = if (Io.Dir.path.isAbsolute(dll_path)) dll_path else try Io.Dir.cwd().realPathFileAlloc(io, dll_path, arena);
    const file = try Io.Dir.openFileAbsolute(io, path, .{});
    defer file.close(io);
    const machine = try moduleMachine(io, file);
    const exe = switch (builtin.os.tag) {
        .windows => try windowsExecutable(arena, self_exe, builtin.target.toCoffMachine(), machine.?),
        .linux => if (machine) |pe| {
            if (pe != .I386) return error.IncompatibleArchitecture;
            const wrapper = try i386Wrapper(arena, self_exe);
            const dos = try @import("wine/paths.zig").forWine(arena, path, .file);
            return arena.dupe(Bytes, &.{ "wine", wrapper, "__wrapper", kind, dos });
        } else self_exe,
        else => return error.UnsupportedPlatform,
    };
    return arena.dupe(Bytes, &.{ exe, "__wrapper", kind, path });
}

pub const proof_kind = "shiori-cpuid-proof";
pub const Wine = struct { prefix: ?Bytes = null, profile: ?Bytes = null, reverse: ?ipc.Reverse = null };

/// DLL dispatch is shared by desktop Ghosts, diagnostic probes and plugins.
/// A desktop caller may already have resolved the session's Wine prefix.
pub fn spawn(io: Io, gpa: Allocator, arena: Allocator, exe: Bytes, kind: Bytes, dll: Bytes, selection: Wine) !ipc.Client {
    const argv = try command(io, arena, exe, kind, dll);
    if (builtin.os.tag != .linux or !std.mem.eql(u8, argv[0], "wine"))
        return ipc.Client.spawn(io, gpa, argv);
    Io.Dir.accessAbsolute(io, argv[1], .{}) catch |err| switch (err) {
        error.FileNotFound => return error.MissingWineWrapper,
        else => return err,
    };
    const prefix = if (selection.profile == null and selection.prefix != null) selection.prefix.? else blk: {
        const wine = @import("wine.zig");
        const env = try wine.environment(arena);
        if (selection.profile) |base| break :blk try wine.forModule(io, arena, base, selection.prefix, &env);
        break :blk try wine.select(io, arena, .{ .executable = exe }, &env, false);
    };
    const client = if (selection.reverse != null and std.mem.eql(u8, kind, proof_kind))
        ipc.Client.spawnWithReverse(io, gpa, argv, "WINEPREFIX", prefix, selection.reverse.?)
    else
        ipc.Client.spawnWithEnv(io, gpa, argv, "WINEPREFIX", prefix);
    return client catch |err| switch (err) {
        error.FileNotFound => return error.WineNotFound,
        else => return err,
    };
}

const Win = struct {
    const Handle = *anyopaque;
    extern "kernel32" fn GlobalAlloc(u32, usize) callconv(.winapi) ?[*]u8;
    extern "kernel32" fn GlobalFree([*]u8) callconv(.winapi) ?Handle;
    extern "kernel32" fn GlobalSize([*]u8) callconv(.winapi) usize;
    extern "kernel32" fn GetOEMCP() callconv(.winapi) u32;
    extern "kernel32" fn WideCharToMultiByte(u32, u32, [*]const u16, c_int, ?[*]u8, c_int, ?[*]const u8, ?*c_int) callconv(.winapi) c_int;
    extern "kernel32" fn GetCurrentProcess() callconv(.winapi) Handle;
    extern "kernel32" fn DuplicateHandle(Handle, Handle, Handle, *Handle, u32, c_int, u32) callconv(.winapi) c_int;
    extern "kernel32" fn SetStdHandle(u32, Handle) callconv(.winapi) c_int;
    extern "c" fn _dup2(c_int, c_int) c_int;
};

// UKADOC DLL ABI: the recipient owns each fixed memory block. The sentinel
// accommodates older modules, but the explicit C long never includes it.
pub fn transfer(bytes: Bytes) ![*]u8 {
    const ptr: [*]u8 = if (windows)
        Win.GlobalAlloc(0, bytes.len + 1) orelse return error.OutOfMemory
    else
        @ptrCast(std.c.malloc(bytes.len + 1) orelse return error.OutOfMemory);
    @memcpy(ptr[0..bytes.len], bytes);
    ptr[bytes.len] = 0;
    return ptr;
}

// F.I.R.S.T. only understands GET. Keep the original request and its
// notification semantics in the session; change just the DLL's owned copy.
fn requestInput(payload: Bytes, materia_first: bool) ![]u8 {
    const notify = materia_first and std.mem.startsWith(u8, payload, "NOTIFY SHIORI/3.0\r\n");
    const bytes = if (notify) payload["NOTIFY".len - "GET".len ..] else payload;
    const input = try transfer(bytes);
    if (notify) input[0..3].* = "GET".*;
    return input[0..bytes.len];
}

fn release(ptr: [*]const u8) void {
    if (windows) {
        _ = Win.GlobalFree(@constCast(ptr));
    } else {
        std.c.free(@ptrCast(@constCast(ptr)));
    }
}

fn responseBytes(ptr: [*]u8, len: c_long) !Bytes {
    if (len < 0 or len > ipc.max_payload) return error.InvalidResponseLength;
    const size: usize = @intCast(len);
    if (windows and size > Win.GlobalSize(ptr)) return error.InvalidResponseLength;
    return ptr[0..size];
}

fn legacyDirectory(arena: Allocator, dir: Bytes) !Bytes {
    if (!windows) return dir;
    const cp = Win.GetOEMCP();
    if (cp == 65001) return dir;
    const wide = try std.unicode.utf8ToUtf16LeAlloc(arena, dir);
    const no_best_fit_chars = 0x400;
    const count = Win.WideCharToMultiByte(cp, no_best_fit_chars, wide.ptr, @intCast(wide.len), null, 0, null, null);
    if (count <= 0) return error.UnrepresentableModulePath;
    const result = try arena.alloc(u8, @intCast(count));
    var substituted: c_int = 0;
    if (Win.WideCharToMultiByte(cp, no_best_fit_chars, wide.ptr, @intCast(wide.len), result.ptr, count, null, &substituted) != count or
        substituted != 0) return error.UnrepresentableModulePath;
    return result;
}

const Library = @import("platform/library.zig");

fn validateSaoriVersion(arena: Allocator, reply: Bytes) !void {
    const message = try protocol.parse(arena, reply);
    if (message.protocol != .saori or !std.mem.eql(u8, message.version, "1.0") or
        (message.status != 200 and message.status != 204)) return error.IncompatibleSaori;
}

const Module = struct {
    const Load = *const fn ([*]u8, c_long) callconv(.c) c_int;
    const Unload = *const fn () callconv(.c) c_int;
    const Request = *const fn ([*]u8, *c_long) callconv(.c) ?[*]u8;

    library: Library,
    request: Request,
    unload: ?Unload,
    retains_request: bool,
    materia_first: bool,

    fn open(io: Io, allocator: Allocator, kind: Bytes, dll_path: Bytes) !Module {
        const headline = std.mem.eql(u8, kind, "headline");
        const saori = std.mem.eql(u8, kind, "saori");
        if (!headline and !saori and !std.mem.eql(u8, kind, "plugin") and !std.mem.eql(u8, kind, "shiori") and !std.mem.eql(u8, kind, "makoto"))
            return error.UnsupportedModuleKind;

        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const path = try Io.Dir.cwd().realPathFileAlloc(io, dll_path, arena);
        const lib = try Library.open(arena, path);
        errdefer lib.close();

        const execute = if (headline) lib.lookup(Request, "execute") else null;
        const request = execute orelse lib.lookup(Request, "request") orelse return error.MissingRequest;
        const loadu = lib.lookup(Load, "loadu");
        const load = loadu orelse lib.lookup(Load, "load");
        const unload = lib.lookup(Unload, "unload");
        const materia_first = windows and builtin.cpu.arch == .x86 and std.mem.eql(u8, kind, "shiori") and try first.matches(io, path);
        // Stateless SAORIs and execute-only HEADLINE modules have no lifecycle.
        if (load) |init| {
            if (unload == null) return error.MissingUnload;
            const dir = path[0 .. path.len - Io.Dir.path.basename(path).len];
            const encoded = if (loadu != null) dir else try legacyDirectory(arena, dir);
            const hook = if (materia_first) try first.LoadHook.install(lib.handle, init) else null;
            defer if (hook) |active| active.restore();
            if (init(try transfer(encoded), @intCast(encoded.len)) == 0) return error.ModuleLoadFailed;
        } else if (unload != null or (!saori and !headline)) return error.MissingLoad;

        // YAYA's POSIX ExecuteRequest copies, but does not consume, the
        // input on success (Tc608-12, basis.cpp). On NULL it may free it.
        // Identify this ABI by the YAYA-only exports, never the file name.
        const module: Module = .{
            .library = lib,
            .request = request,
            .unload = unload,
            .materia_first = materia_first,
            .retains_request = !windows and lib.lookup(*anyopaque, "CI_check_failed") != null and
                lib.lookup(*anyopaque, "multi_CI_check_failed") != null,
        };
        if (saori) {
            errdefer if (unload) |finish| {
                _ = finish();
            };
            const reply = try module.call("GET Version SAORI/1.0\r\nSender: YASSP\r\nCharset: UTF-8\r\nSecurityLevel: Local\r\n\r\n");
            defer release(reply.ptr);
            try validateSaoriVersion(arena, reply);
        }
        return module;
    }

    fn close(self: Module) !void {
        const ok = if (self.unload) |unload| unload() != 0 else true;
        try self.library.unload();
        // This Delphi build never initializes unload's Boolean result.
        // Always run cleanup and check FreeLibrary, not that undefined byte.
        if (!ok and !self.materia_first) return error.UnloadFailed;
    }

    fn call(self: Module, payload: Bytes) !Bytes {
        const input = try requestInput(payload, self.materia_first);
        var len: c_long = @intCast(input.len);
        const result = self.request(input.ptr, &len) orelse return error.NullModuleResponse;
        if (self.retains_request and result != input.ptr) release(input.ptr);
        errdefer release(result);
        return try responseBytes(result, len);
    }
};

/// Keep a non-inheritable private pipe so module diagnostics cannot become
/// protocol bytes. The redirected stdout lives for the rest of this child.
fn privateOutput() !Io.File {
    var file = Io.File.stdout();
    if (windows) {
        const process = Win.GetCurrentProcess();
        const duplicate_same_access = 2;
        if (Win.DuplicateHandle(process, file.handle, process, &file.handle, 0, 0, duplicate_same_access) == 0)
            return error.OutputDuplicationFailed;
    } else {
        file.handle = std.c.fcntl(file.handle, std.c.F.DUPFD_CLOEXEC, @as(c_int, 3));
        if (file.handle < 0) return error.OutputDuplicationFailed;
    }
    return file;
}

fn redirectOutput() !void {
    const stderr = Io.File.stderr();
    if (windows) {
        // Both already-initialized CRT streams and later GetStdHandle users.
        if (Win._dup2(2, 1) != 0 or Win.SetStdHandle(@bitCast(@as(i32, -11)), stderr.handle) == 0)
            return error.OutputRedirectionFailed;
    } else if (std.c.dup2(stderr.handle, std.posix.STDOUT_FILENO) < 0) return error.OutputRedirectionFailed;
}

pub fn protocolOutput(io: Io) !Io.File {
    const output = try privateOutput();
    errdefer output.close(io);
    try redirectOutput();
    return output;
}

pub fn run(io: Io, allocator: Allocator, kind: Bytes, dll_path: Bytes) !void {
    const output = protocolOutput(io) catch |err| return ipc.send(io, .stdout(), .failure, @errorName(err));
    defer output.close(io);
    _ = try serve(io, allocator, kind, dll_path, .stdin(), output);
}

pub const ServeExit = enum { shutdown, init_failed, eof };

pub fn serve(io: Io, allocator: Allocator, kind: Bytes, dll_path: Bytes, input: Io.File, output: Io.File) !ServeExit {
    var module: ?Module = Module.open(io, allocator, kind, dll_path) catch |err| {
        try ipc.send(io, output, .failure, @errorName(err));
        return .init_failed;
    };
    const result = requests(io, allocator, &module, kind, dll_path, input, output);
    if (module) |active| try active.close();
    return result;
}

fn requests(io: Io, allocator: Allocator, module: *?Module, kind: Bytes, dll_path: Bytes, input: Io.File, output: Io.File) !ServeExit {
    const capture = @import("wrapper/screencatch.zig");
    const wine_keys = windows and builtin.cpu.arch == .x86 and std.mem.eql(u8, kind, "shiori") and @import("platform/win32.zig").wineNtdll() != null;
    try ipc.send(io, output, .ready, "");
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    while (try ipc.receive(io, scratch.allocator(), input)) |frame| {
        defer _ = scratch.reset(.retain_capacity);
        switch (frame.kind) {
            .shutdown => return .shutdown,
            .module_unload, .module_load => {
                // The parent cannot supply a different library on this pipe.
                if (frame.payload.len != 0 or !(std.mem.eql(u8, kind, "shiori") or std.mem.eql(u8, kind, "makoto"))) {
                    try ipc.send(io, output, .failure, "UnsupportedFrame");
                    continue;
                }
                if (frame.kind == .module_unload) {
                    if (module.*) |active| {
                        module.* = null;
                        active.close() catch |err| {
                            try ipc.send(io, output, .failure, @errorName(err));
                            continue;
                        };
                    }
                } else if (module.* == null) {
                    module.* = Module.open(io, allocator, kind, dll_path) catch |err| {
                        try ipc.send(io, output, .failure, @errorName(err));
                        continue;
                    };
                }
                try ipc.send(io, output, .response, "");
            },
            .request => {
                const active = module.* orelse {
                    try ipc.send(io, output, .failure, "ModuleUnloaded");
                    continue;
                };
                const sequence = if (wine_keys and capture.keyEvent(frame.payload)) capture.GetClipboardSequenceNumber() else null;
                const response = active.call(frame.payload) catch |err| {
                    try ipc.send(io, output, .failure, @errorName(err));
                    continue;
                };
                defer release(response.ptr);
                if (sequence) |before| capture.finish(io, scratch.allocator(), before);
                try ipc.send(io, output, .response, response);
            },
            else => try ipc.send(io, output, .failure, "UnsupportedFrame"),
        }
    }
    return .eof;
}

test "Wine bitmap conversion excludes forwarded key events and scripted raises" {
    const key = @import("wrapper/screencatch.zig").keyEvent;
    const head = "GET SHIORI/3.0\r\nSecurityLevel: local\r\n";
    const tail = "\r\nID: OnKeyPress\r\nReference0: f12\r\n\r\n";
    try testing.expect(key(head ++ "SenderType: internal" ++ tail));
    try testing.expect(!key(head ++ "SenderType: internal,raise" ++ tail));
    try testing.expect(!key(head ++ "SenderType: external,sstp" ++ tail));
    try testing.expect(!key("GET SHIORI/3.0\r\nSecurityLevel: external\r\nSenderType: internal" ++ tail));
    try testing.expect(!key(head ++ "SenderType: internal\r\nID: OnTranslate\r\nReference0: ID: OnKeyPress\r\n\r\n"));
}

test "PE dispatch uses the DOS offset and selects the adjacent i386 child only on compatible hosts" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var image: [176]u8 = @splat(0);
    @memcpy(image[0..2], "MZ");
    image[60] = 144;
    @memcpy(image[144..150], "PE\x00\x00\x4c\x01");
    try tmp.dir.writeFile(io, .{ .sub_path = "x86.dll", .data = &image });
    const file = try tmp.dir.openFile(io, "x86.dll", .{});
    defer file.close(io);
    const machine = (try moduleMachine(io, file)).?;
    const self = "bin" ++ Io.Dir.path.sep_str ++ "yassp.exe";
    const gpa = testing.allocator;
    for ([_]Machine{ .AMD64, .ARM64 }) |host| {
        const child = try windowsExecutable(gpa, self, host, machine);
        defer gpa.free(child);
        try testing.expectEqualStrings("bin" ++ Io.Dir.path.sep_str ++ "yassp-wrapper-i386.exe", child);
    }
    try testing.expectEqualStrings(self, try windowsExecutable(gpa, self, .I386, machine));
    try testing.expectError(error.IncompatibleArchitecture, windowsExecutable(gpa, self, .ARM64, .AMD64));
    try testing.expectError(error.IncompatibleArchitecture, windowsExecutable(gpa, self, .I386, .ARM64));
}

test "truncated PE header cannot be mistaken for a native module" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var image: [69]u8 = @splat(0);
    @memcpy(image[0..2], "MZ");
    image[60] = 64;
    @memcpy(image[64..], "PE\x00\x00\x4c");
    try tmp.dir.writeFile(io, .{ .sub_path = "broken.dll", .data = &image });
    const file = try tmp.dir.openFile(io, "broken.dll", .{});
    defer file.close(io);
    try testing.expectError(error.InvalidModule, moduleMachine(io, file));
}

test "Linux selects Wine only for i386 PE files and preserves paths as single arguments" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();

    var image: [96]u8 = @splat(0);
    @memcpy(image[0..2], "MZ");
    image[60] = 64;
    @memcpy(image[64..70], "PE\x00\x00\x4c\x01");
    const filename = "Test & 日本語.dll";
    try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = &image });
    const path = try tmp.dir.realPathFileAlloc(io, filename, arena);
    try testing.expect(try needsWine(io, path));
    const argv = try command(io, arena, "/my app/yassp", "plugin", path);
    try testing.expectEqual(@as(usize, 5), argv.len);
    try testing.expectEqualStrings("wine", argv[0]);
    try testing.expectEqualStrings("/my app/yassp-wrapper-i386.exe", argv[1]);
    try testing.expectEqualStrings("__wrapper", argv[2]);
    try testing.expectEqualStrings("plugin", argv[3]);
    try testing.expect(std.mem.startsWith(u8, argv[4], "Z:\\"));
    try testing.expect(std.mem.endsWith(u8, argv[4], "\\" ++ filename));
    try testing.expect(std.mem.findScalar(u8, argv[4], '/') == null);

    @memcpy(image[68..70], "\x64\x86");
    try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = &image });
    try testing.expectError(error.IncompatibleArchitecture, command(io, arena, "/my app/yassp", "plugin", path));
}

test "native ELF stays in a native child even with a DLL suffix" {
    if (builtin.os.tag != .linux or builtin.cpu.arch != .x86_64) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    var image: [64]u8 = @splat(0);
    @memcpy(image[0..7], "\x7fELF\x02\x01\x01");
    @memcpy(image[16..20], "\x03\x00\x3e\x00");
    try tmp.dir.writeFile(io, .{ .sub_path = "native.dll", .data = &image });
    const path = try tmp.dir.realPathFileAlloc(io, "native.dll", arena);
    try testing.expect(!try needsWine(io, path));
    const argv = try command(io, arena, "/bin/yassp", "shiori", path);
    try testing.expectEqual(@as(usize, 4), argv.len);
    try testing.expectEqualStrings("/bin/yassp", argv[0]);
    try testing.expectEqualStrings("__wrapper", argv[1]);
    try testing.expectEqualStrings("shiori", argv[2]);
    try testing.expectEqualStrings(path, argv[3]);
}

test "native peer must be a regular same-architecture ELF beside the selected module" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const arena = pool.allocator();
    var elf: [64]u8 = @splat(0);
    @memcpy(elf[0..7], "\x7fELF\x02\x01\x01");
    std.mem.writeInt(u16, elf[16..18], @backingInt(std.elf.ET.DYN), .little);
    std.mem.writeInt(u16, elf[18..20], @backingInt(builtin.target.toElfMachine()), .little);
    try tmp.dir.createDirPath(io, "engines");
    try tmp.dir.writeFile(io, .{ .sub_path = "engines/yaya.dll", .data = "not a PE image" });
    const selected = try tmp.dir.realPathFileAlloc(io, "engines/yaya.dll", arena);
    try tmp.dir.writeFile(io, .{ .sub_path = "libaya5.so", .data = &elf });
    try testing.expectEqual(null, try nativePeer(io, arena, selected, .yaya));
    try tmp.dir.symLink(io, "../libaya5.so", "engines/libsatori.so", .{});
    try testing.expectEqual(null, try nativePeer(io, arena, selected, .satori));
    try tmp.dir.writeFile(io, .{ .sub_path = "engines/libaya5.so", .data = &elf });
    try testing.expectEqualStrings(selected, try preferNative(io, arena, selected));
    try testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(io, "engines/libaya5.so", arena), (try nativePeer(io, arena, selected, .yaya)).?);
    elf[18] ^= 1;
    try tmp.dir.writeFile(io, .{ .sub_path = "engines/libshiori.so", .data = &elf });
    try testing.expectEqual(null, try nativePeer(io, arena, selected, .kawari));
}

test "F.I.R.S.T. receives GET for 3.0 notifications without losing security, references or the ABI terminator" {
    const headers = " SHIORI/3.0\r\nSecurityLevel: external\r\nID: OnSecondChange\r\nReference0: \x95\x5c\r\n\r\n";
    const notify = "NOTIFY" ++ headers;
    for ([_]struct { bool, Bytes, Bytes }{
        .{ true, notify, "GET" ++ headers },
        .{ false, notify, notify },
        .{ true, "GET" ++ headers, "GET" ++ headers },
        .{ true, "NOTIFY OtherGhostName SHIORI/2.3\r\n\r\n", "NOTIFY OtherGhostName SHIORI/2.3\r\n\r\n" },
    }) |case| {
        const input = try requestInput(case[1], case[0]);
        defer release(input.ptr);
        try testing.expectEqualStrings(case[2], input);
        try testing.expectEqual(0, input.ptr[input.len]);
    }
}

test "ABI lengths preserve embedded zeros and reject negative or oversized replies" {
    const reply = try transfer("a\x00bc");
    defer release(reply);
    try testing.expectEqualStrings("a\x00b", try responseBytes(reply, 3));
    try testing.expectError(error.InvalidResponseLength, responseBytes(reply, -1));
    try testing.expectError(error.InvalidResponseLength, responseBytes(reply, 16 * 1024 * 1024 + 1));
    if (windows) try testing.expectError(error.InvalidResponseLength, responseBytes(reply, 4096));
}

test "wrapper reports initialization failure before reading requests or sending ready" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    const file = try tmp.dir.createFile(io, "frames", .{});
    defer file.close(io);
    try testing.expectEqual(.init_failed, try serve(io, testing.allocator, "sstp", "not-a-module", file, file));
    const output = try tmp.dir.openFile(io, "frames", .{});
    defer output.close(io);
    const frame = (try ipc.receive(io, testing.allocator, output)) orelse return error.NoFrame;
    defer testing.allocator.free(frame.payload);
    try testing.expectEqual(ipc.Kind.failure, frame.kind);
    try testing.expectEqualStrings("UnsupportedModuleKind", frame.payload);
    try testing.expect(try ipc.receive(io, testing.allocator, output) == null);
}

test "SAORI startup requires a successful version response, not an echoed request or another protocol" {
    var scratch = std.heap.ArenaAllocator.init(testing.allocator);
    defer scratch.deinit();
    const arena = scratch.allocator();
    try validateSaoriVersion(arena, "SAORI/1.0 200 OK\r\nCharset: Shift_JIS\r\n\r\n");
    try validateSaoriVersion(arena, "SAORI/1.0 204 No Content\r\n\r\n");
    for ([_]Bytes{
        "GET Version SAORI/1.0\r\n\r\n",
        "SHIORI/3.0 200 OK\r\nValue: SAORI/1.0\r\n\r\n",
        "SAORI/1.0 400 Bad Request\r\n\r\n",
        "SAORI/1.0 500 Internal Server Error\r\n\r\n",
    }) |invalid| try testing.expectError(error.IncompatibleSaori, validateSaoriVersion(arena, invalid));
    try testing.expectError(error.UnsupportedVersion, validateSaoriVersion(arena, "SAORI/1.1 200 OK\r\n\r\n"));
    try testing.expectError(error.IncompleteMessage, validateSaoriVersion(arena, "SAORI/1.0 200 OK\r\n"));
}
