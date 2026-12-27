const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const max_payload = 16 * 1024 * 1024;

pub const ResponseAbi = enum { disabled, pointer, value };
pub const Operation = enum { random, target, dms, word, match, state, response };

const Library = *anyopaque;
const Global = [*]u8;

extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?Library, u32) callconv(.winapi) ?Library;
extern "kernel32" fn FreeLibrary(Library) callconv(.winapi) c_int;
extern "kernel32" fn GetProcAddress(Library, [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GlobalAlloc(u32, usize) callconv(.winapi) ?Global;
extern "kernel32" fn GlobalFree(Global) callconv(.winapi) ?Global;
extern "kernel32" fn GlobalSize(Global) callconv(.winapi) usize;
extern "kernel32" fn WideCharToMultiByte(u32, u32, [*]const u16, c_int, ?[*]u8, c_int, ?[*]const u8, ?*c_int) callconv(.winapi) c_int;

const Getter = *const fn (*c_long) callconv(.c) ?Global;
const Query = *const fn (Global, *c_long) callconv(.c) ?Global;
const Load = *const fn (Global, c_long) callconv(.c) c_int;
const Unload = *const fn () callconv(.c) c_int;

// The historical Pascal and C declarations for getresponse disagree.
// An unconfigured or missing export is never called, even to probe its ABI.
const Response = union(ResponseAbi) {
    disabled,
    pointer: Query,
    value: *const fn (Global, c_long) callconv(.c) ?Global,

    fn resolve(lib: Library, abi: ResponseAbi) Response {
        if (abi == .disabled) return .disabled;
        const symbol = GetProcAddress(lib, "getresponse") orelse return .disabled;
        return switch (abi) {
            .disabled => unreachable,
            .pointer => .{ .pointer = @ptrCast(@alignCast(symbol)) },
            .value => .{ .value = @ptrCast(@alignCast(symbol)) },
        };
    }
};

fn required(lib: Library, comptime T: type, name: [*:0]const u8) !T {
    const symbol = GetProcAddress(lib, name) orelse return error.MissingShioriExport;
    return @ptrCast(@alignCast(symbol));
}

fn inputLength(bytes: Bytes) !c_long {
    if (bytes.len > max_payload or std.mem.findScalar(u8, bytes, 0) != null) return error.InvalidInput;
    return @intCast(bytes.len);
}

// GMEM_FIXED: the recipient frees the block, including when load fails.
// Keep a trailing NUL for older readers, outside the counted payload.
fn transfer(bytes: Bytes) !Global {
    const ptr = GlobalAlloc(0, bytes.len + 1) orelse return error.OutOfMemory;
    @memcpy(ptr[0..bytes.len], bytes);
    ptr[bytes.len] = 0;
    return ptr;
}

// Encode directly into the load argument. CP932 needs at most two bytes
// per non-ASCII character, so the UTF-8 byte count is an upper bound.
fn directoryBlock(a: Allocator, directory: Bytes) ![]u8 {
    const capacity = try inputLength(directory);
    const wide = try std.unicode.utf8ToUtf16LeAlloc(a, directory);
    defer a.free(wide);
    const ptr = GlobalAlloc(0, directory.len + 1) orelse return error.OutOfMemory;
    errdefer _ = GlobalFree(ptr);
    const no_best_fit_chars = 0x400;
    var substituted: c_int = 0;
    const count = WideCharToMultiByte(932, no_best_fit_chars, wide.ptr, @intCast(wide.len), ptr, capacity, null, &substituted);
    if (count <= 0 or substituted != 0) return error.UnrepresentableModulePath;
    const size: usize = @intCast(count);
    ptr[size] = 0;
    return ptr[0..size];
}

fn replyBytes(ptr: [*]const u8, capacity: usize, len: ?c_long) !Bytes {
    if (capacity == 0) return error.InvalidResponseLength;
    if (len) |count| {
        if (count < 0 or count > max_payload or count > capacity) return error.InvalidResponseLength;
        return ptr[0..@intCast(count)];
    }
    // By-value getresponse has no output length. GlobalSize may include padding.
    const bounded = ptr[0..@min(capacity, max_payload + 1)];
    const end = std.mem.findScalar(u8, bounded, 0) orelse return error.InvalidResponseLength;
    return bounded[0..end];
}

fn parseVersion(bytes: Bytes) !Bytes {
    for ([_]Bytes{ "SHIORI/1.0", "SHIORI/1.1" }) |marker| {
        if (std.mem.eql(u8, bytes, marker)) return marker;
    }
    return error.IncompatibleShiori;
}

fn probe(lib: Library) !Bytes {
    const getversion = try required(lib, Getter, "getversion");
    var len: c_long = 0;
    const ptr = getversion(&len) orelse return error.NullModuleResponse;
    defer _ = GlobalFree(ptr);
    return parseVersion(try replyBytes(ptr, GlobalSize(ptr), len));
}

pub const Engine = struct {
    lib: Library,
    marker: Bytes,
    unload: Unload,
    random: Getter,
    target: Query,
    dms: Getter,
    word: Query,
    match: Query,
    state: Getter,
    response: Response,

    pub fn open(a: Allocator, dll_path: Bytes, directory: Bytes, abi: ResponseAbi) !Engine {
        if (builtin.os.tag != .windows or builtin.cpu.arch != .x86)
            @compileError("SHIORI/1.x DLLs require i386 Windows");

        if (!std.Io.Dir.path.isAbsolute(dll_path) or !std.Io.Dir.path.isAbsolute(directory) or
            !std.Io.Dir.path.isSep(directory[directory.len - 1]) or std.mem.findScalar(u8, dll_path, 0) != null)
            return error.InvalidModulePath;
        const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, dll_path);
        defer a.free(wide);

        const search_dll_load_dir = 0x100;
        const search_default_dirs = 0x1000;
        const lib = LoadLibraryExW(wide.ptr, null, search_dll_load_dir | search_default_dirs) orelse
            return error.ModuleOpenFailed;
        errdefer _ = FreeLibrary(lib);

        // Validate getversion before looking up any other export. Only the
        // documented load(h, len) + unload() generation is supported.
        const marker = try probe(lib);
        const load = try required(lib, Load, "load");
        const engine: Engine = .{
            .lib = lib,
            .marker = marker,
            .unload = try required(lib, Unload, "unload"),
            .random = try required(lib, Getter, "getaistringrandom"),
            .target = try required(lib, Query, "getaistringfromtargetword"),
            .dms = try required(lib, Getter, "getdms"),
            .word = try required(lib, Query, "getword"),
            .match = try required(lib, Query, "getmatchword"),
            .state = try required(lib, Getter, "getaistate"),
            .response = Response.resolve(lib, abi),
        };
        const encoded = try directoryBlock(a, directory);
        if (load(encoded.ptr, @intCast(encoded.len)) == 0) return error.ModuleLoadFailed;
        return engine;
    }

    pub fn close(self: *Engine) bool {
        const unloaded = self.unload() != 0;
        const released = FreeLibrary(self.lib) != 0;
        self.* = undefined;
        return unloaded and released;
    }

    pub fn version(self: *const Engine) Bytes {
        return self.marker;
    }

    /// Raw CP932 in, caller-owned CP932 out.
    pub fn call(self: *Engine, a: Allocator, op: Operation, input: Bytes) !Bytes {
        var len = try inputLength(input);
        const ptr = (switch (op) {
            .random => self.random(&len),
            .dms => self.dms(&len),
            .state => self.state(&len),
            .target => self.target(try transfer(input), &len),
            .word => self.word(try transfer(input), &len),
            .match => self.match(try transfer(input), &len),
            .response => switch (self.response) {
                .disabled => return error.UnsupportedResponse,
                .pointer => |query| query(try transfer(input), &len),
                .value => |query| query(try transfer(input), len),
            },
        }) orelse return error.NullModuleResponse;
        defer _ = GlobalFree(ptr);
        const reported = if (op == .response and self.response == .value) null else len;
        return a.dupe(u8, try replyBytes(ptr, GlobalSize(ptr), reported));
    }
};

test "SHIORI 1 only accepts the exact ten-byte getversion markers" {
    try testing.expectEqualStrings("SHIORI/1.0", try parseVersion("SHIORI/1.0"));
    try testing.expectEqualStrings("SHIORI/1.1", try parseVersion("SHIORI/1.1"));
    for ([_][]const u8{ "SHIORI/1", "SHIORI/1.1\x00", "SHIORI/1.10", "SHIORI/2.0" }) |bad|
        try testing.expectError(error.IncompatibleShiori, parseVersion(bad));
}

test "SHIORI 1 counted outputs honor both C long and GlobalSize, not a sentinel" {
    const bytes = "\x82\xa0\x01\\ms\r\n";
    try testing.expectEqualStrings(bytes, try replyBytes(bytes.ptr, bytes.len, bytes.len));
    try testing.expectEqualStrings("\x82\xa0", try replyBytes(bytes.ptr, bytes.len, 2));
    try testing.expectError(error.InvalidResponseLength, replyBytes(bytes.ptr, bytes.len, -1));
    try testing.expectError(error.InvalidResponseLength, replyBytes(bytes.ptr, bytes.len, bytes.len + 1));
    try testing.expectError(error.InvalidResponseLength, replyBytes(bytes.ptr, 16 * 1024 * 1024 + 1, 16 * 1024 * 1024 + 1));
}

test "SHIORI 1 value getresponse needs a terminator within the returned global" {
    const bytes = "hi\x00garbage";
    try testing.expectEqualStrings("hi", try replyBytes(bytes.ptr, bytes.len, null));
    try testing.expectError(error.InvalidResponseLength, replyBytes(bytes.ptr, 2, null));
}

test "SHIORI 1 rejects embedded NUL before passing a truncated input to the DLL" {
    try testing.expectError(error.InvalidInput, inputLength("a\x00b"));
    try testing.expectEqual(3, try inputLength("\x82\xa0\x01"));
}

test "SHIORI 1 load gets CP932 bytes including the trailing slash and refuses lossy paths" {
    if (builtin.os.tag != .windows or builtin.cpu.arch != .x86) return error.SkipZigTest;
    const dir = try directoryBlock(testing.allocator, "C:\\あ\\");
    defer _ = GlobalFree(dir.ptr);
    try testing.expectEqualStrings("C:\\\x82\xa0\\", dir);
    try testing.expectError(error.UnrepresentableModulePath, directoryBlock(testing.allocator, "C:\\\u{10000}\\"));
    try testing.expectError(error.InvalidModulePath, Engine.open(testing.allocator, "shiori.dll", "C:\\", .disabled));
}
