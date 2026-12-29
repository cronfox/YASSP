//! The exact same SHIORI and relative SAORI path are used on both sides of A/B.
const std = @import("std");
const Library = @import("proof_library");
const protocol = @import("proof_protocol");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const gpa = std.heap.c_allocator;
const common = "Sender: YASSPProbe\r\nSecurityLevel: Local\r\nCharset: UTF-8\r\n";
const ok = "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\n";
const empty = "SHIORI/3.0 204 No Content\r\n\r\n";

extern "kernel32" fn GlobalAlloc(u32, usize) callconv(.winapi) ?[*]u8;
extern "kernel32" fn GlobalFree([*]u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalSize([*]u8) callconv(.winapi) usize;
extern "kernel32" fn GetFileAttributesW([*:0]const u16) callconv(.winapi) u32;

fn transfer(bytes: Bytes) ![*]u8 {
    const ptr = GlobalAlloc(0, bytes.len + 1) orelse return error.OutOfMemory;
    @memcpy(ptr[0..bytes.len], bytes);
    ptr[bytes.len] = 0;
    return ptr;
}

fn block(ptr: [*]u8, len: c_long) !Bytes {
    if (len <= 0 or len > 16 * 1024 * 1024 or len > GlobalSize(ptr)) return error.InvalidLength;
    return ptr[0..@intCast(len)];
}

const Phase = enum { version, startup, event, unload };

// Wrapper stderr is normally discarded. Preserve the first failing exchange
// in the disposable package's profile, which also survives view teardown.
fn evidence(a: Allocator, phase: Phase, key: Bytes, raw: Bytes) !void {
    var threaded: std.Io.Threaded = .init_single_threaded;
    defer threaded.deinit();
    const io = threaded.io();
    const path = try std.fs.path.join(a, &.{ directory.?, "profile", "probe-error.bin" });
    const file = try std.Io.Dir.cwd().createFile(io, path, .{ .exclusive = true });
    defer file.close(io);
    try file.writeStreamingAll(io, try a.print("{t} {s}\r\n", .{ phase, key }));
    try file.writeStreamingAll(io, raw);
}

const Reply = struct {
    ptr: [*]u8,
    message: protocol.Message,

    fn release(self: Reply) void {
        _ = GlobalFree(self.ptr);
    }
};

const Module = struct {
    const Load = *const fn ([*]u8, c_long) callconv(.c) c_int;
    const Unload = *const fn () callconv(.c) c_int;
    const Request = *const fn ([*]u8, *c_long) callconv(.c) ?[*]u8;

    library: Library,
    finish: ?Unload,
    execute: Request,

    fn open(a: Allocator, dir: Bytes) !Module {
        const path = try std.fs.path.joinZ(a, &.{ dir, "modules", "saori_cpuid.dll" });
        const lib = try Library.open(a, path);
        errdefer lib.close();
        const execute = lib.lookup(Request, "request") orelse return error.MissingRequest;
        const load = lib.lookup(Load, "loadu") orelse lib.lookup(Load, "load");
        const finish = lib.lookup(Unload, "unload");
        if ((load == null) != (finish == null)) return error.UnpairedLifecycle;
        if (load) |init| {
            // The test package root is ASCII even for the legacy load() ABI.
            const folder = path[0 .. path.len - "saori_cpuid.dll".len];
            if (init(try transfer(folder), @intCast(folder.len)) == 0) return error.LoadFailed;
        }
        errdefer if (finish) |deinit| {
            _ = deinit();
        };
        const module: Module = .{ .library = lib, .finish = finish, .execute = execute };
        (try module.query(a, .version, "GET Version")).release();
        return module;
    }

    fn query(self: Module, a: Allocator, comptime phase: Phase, comptime key: Bytes) !Reply {
        const input = if (phase == .version)
            "GET Version SAORI/1.0\r\n" ++ common ++ "\r\n"
        else
            "EXECUTE SAORI/1.0\r\n" ++ common ++ "Argument0: " ++ key ++ "\r\n\r\n";
        var len: c_long = input.len;
        const result = self.execute(try transfer(input), &len);
        errdefer if (result) |ptr| {
            _ = GlobalFree(ptr);
        };
        var raw: Bytes = "";
        errdefer evidence(a, phase, key, raw) catch |failure|
            std.debug.print("CPUID probe diagnostics: {t}\n", .{failure});
        const ptr = result orelse return error.NullReply;
        raw = try block(ptr, len);
        const message = try protocol.parse(a, raw);
        if (message.protocol != .saori or message.status == null) return error.InvalidReply;
        const value = message.get("Result") orelse "";
        switch (phase) {
            .version => if (message.status != 200 and message.status != 204) return error.IncompatibleSaori,
            .startup => {
                if (message.status != 200 or (std.fmt.parseUnsigned(u32, value, 10) catch 0) == 0)
                    return error.InvalidCpuCount;
            },
            .event, .unload => if (comptime std.mem.eql(u8, key, "platform")) {
                if (message.status != 200 or value.len == 0) return error.MissingPlatform;
                if (platform) |previous| {
                    if (!std.mem.eql(u8, previous, value)) return error.PlatformChanged;
                } else if (phase == .event) {
                    platform = try gpa.dupe(u8, value);
                }
            },
        }
        return .{ .ptr = ptr, .message = message };
    }

    fn close(self: Module) !void {
        const success = if (self.finish) |finish| finish() != 0 else true;
        try self.library.unload();
        if (!success) return error.UnloadFailed;
    }
};

var directory: ?Bytes = null;
var saori: ?Module = null;
var platform: ?Bytes = null;

fn initialize(a: Allocator, dir: Bytes) !void {
    if (directory != null or !std.fs.path.isAbsolute(dir) or dir[dir.len - 1] != '\\') return error.InvalidDirectory;
    const path = try std.fs.path.join(a, &.{ dir, "late.flag" });
    const flag = try std.unicode.utf8ToUtf16LeAllocZ(a, path);
    directory = try gpa.dupe(u8, dir);
    errdefer {
        gpa.free(directory.?);
        directory = null;
    }
    if (GetFileAttributesW(flag.ptr) == 0xffffffff) {
        if (std.os.windows.GetLastError() != .FILE_NOT_FOUND) return error.FlagLookupFailed;
        const module = try Module.open(a, dir);
        errdefer module.close() catch {};
        (try module.query(a, .startup, "cpu.num")).release();
        saori = module;
    }
}

export fn loadu(ptr: [*]u8, len: c_long) callconv(.c) c_int {
    defer _ = GlobalFree(ptr);
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    initialize(pool.allocator(), block(ptr, len) catch return 0) catch |err| {
        std.debug.print("CPUID probe load: {t}\n", .{err});
        return 0;
    };
    return 1;
}

fn answer(a: Allocator, dir: Bytes, input: Bytes) !Bytes {
    const event = try protocol.parse(a, input);
    if (event.protocol != .shiori or !std.mem.eql(u8, event.method orelse "", "GET")) return empty;
    const id = event.get("ID") orelse return empty;
    if (std.mem.eql(u8, id, "OnBoot")) {
        if (saori == null) return ok ++ "Value: deferred\r\n\r\n";
    } else if (!std.mem.eql(u8, id, "OnProbe")) return empty;
    if (saori == null) saori = try Module.open(a, dir);
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, ok ++ "Value: probe\r\n");
    inline for (.{ "cpu.num", "cpu.vender", "cpu.name", "os.name", "platform" }) |key| {
        const reply = try saori.?.query(a, .event, key);
        defer reply.release();
        const m = reply.message;
        const prefix = "X-Probe-" ++ key;
        try out.print(a, prefix ++ "-Status: {d}\r\n" ++ prefix ++ "-Charset: {s}\r\n" ++ prefix ++ "-Hex: {x}\r\n", .{
            m.status.?, m.get("Charset") orelse "", m.get("Result") orelse "",
        });
    }
    try out.appendSlice(a, "\r\n");
    return out.items;
}

export fn request(ptr: [*]u8, len: *c_long) callconv(.c) ?[*]u8 {
    defer _ = GlobalFree(ptr);
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const result = answer(pool.allocator(), directory orelse return null, block(ptr, len.*) catch return null) catch |err| {
        std.debug.print("CPUID probe request: {t}\n", .{err});
        return null;
    };
    len.* = @intCast(result.len);
    return transfer(result) catch null;
}

export fn unload() callconv(.c) c_int {
    const dir = directory orelse return 0;
    defer {
        gpa.free(dir);
        directory = null;
        if (platform) |previous| gpa.free(previous);
        platform = null;
    }
    const module = saori orelse return 1;
    saori = null;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const reply = module.query(pool.allocator(), .unload, "platform") catch {
        module.close() catch {};
        return 0;
    };
    reply.release();
    module.close() catch return 0;
    return 1;
}
