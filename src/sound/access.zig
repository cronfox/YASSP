//! Interpreter-owned selections, not a general filesystem permission. Match
//! the name that will be opened; a native selection is never a Wine alias.
const std = @import("std");
const os = @import("builtin").os.tag;
const Bytes = []const u8;
const Access = @This();
const Allocator = std.mem.Allocator;
pub const Kind = enum { file, folder };
const Grant = struct { path: Bytes, kind: Kind };
const capacity = 256;

entries: std.ArrayList(Grant) = .empty,
oldest: usize = 0,
epoch: u64 = 0,

pub fn revoke(self: *Access, a: Allocator) void {
    for (self.entries.items) |entry| a.free(entry.path);
    self.entries.deinit(a);
    self.* = .{ .epoch = self.epoch +% 1 };
}

/// Wine launches the DLL under Z:\. Some dictionaries replace every slash
/// with a backslash without adding a drive. Leave relative package paths,
/// UNC and unrecognized drive names for the ordinary path policy to reject.
pub fn nativePath(name: Bytes, scratch: *[4096]u8) Bytes {
    if (os != .linux or name.len == 0 or name.len > scratch.len) return name;
    const drive = std.ascii.startsWithIgnoreCase(name, "z:");
    const path = if (drive) name[2..] else name;
    if (path.len == 0 or (path[0] != '\\' and !(drive and path[0] == '/'))) return name;
    if (path.len > 1 and (path[1] == '\\' or path[1] == '/')) return name;
    if (std.mem.findScalar(u8, path, '\\') == null) return path;
    const result = scratch[0..path.len];
    @memcpy(result, path);
    std.mem.replaceScalar(u8, result, '\\', '/');
    return result;
}

/// Convert only the SHIORI copy. The picker history, installer, wallpaper
/// handler and grant table all keep the original native filename.
pub fn winePath(a: Allocator, path: Bytes, kind: Kind) !Bytes {
    if (os != .linux or !std.fs.path.isAbsolutePosix(path) or std.mem.startsWith(u8, path, "//") or
        std.mem.findScalar(u8, path, '\\') != null) return path;
    const append = kind == .folder and path[path.len - 1] != '/';
    const result = try a.alloc(u8, path.len + 2 + @as(usize, @intFromBool(append)));
    @memcpy(result[0..2], "Z:");
    for (result[2..][0..path.len], path) |*out, byte| out.* = if (byte == '/') '\\' else byte;
    if (append) result[result.len - 1] = '\\';
    return result;
}

fn canonical(path: Bytes, scratch: *[4096]u8) ?Bytes {
    if (path.len > scratch.len or path.len <= (if (os == .windows) @as(usize, 3) else 1)) return null;
    if (os == .windows) {
        if (std.fs.path.parsePathWindows(u8, path).kind != .drive_absolute) return null;
        var parts = std.mem.splitAny(u8, path[3..], "/\\");
        while (parts.next()) |part| if (!@import("../nar/types.zig").component(part)) return null;
        if (std.mem.findScalar(u8, path, '/') == null) return path;
        const result = scratch[0..path.len];
        @memcpy(result, path);
        std.mem.replaceScalar(u8, result, '/', '\\');
        return result;
    }
    if (path[0] != '/' or std.mem.findAny(u8, path, "\\\x00\x01\r\n") != null) return null;
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return null;
    }
    return path;
}

fn matches(self: *const Access, path: Bytes, kind: Kind) bool {
    for (self.entries.items) |entry| {
        const n = entry.path.len;
        if (path.len == n) {
            if (kind != entry.kind) continue;
        } else if (entry.kind != .folder or path.len < n or path[n] != std.fs.path.sep) continue;
        if (if (os == .windows) std.os.windows.eqlIgnoreCaseWtf8(entry.path, path[0..n]) else std.mem.eql(u8, entry.path, path[0..n])) return true;
    }
    return false;
}

pub fn grant(self: *Access, a: Allocator, native: Bytes, kind: Kind) !bool {
    const input = if (kind == .folder) std.mem.trimEnd(u8, native, if (os == .windows) "/\\" else "/") else native;
    var scratch: [4096]u8 = undefined;
    const path = canonical(input, &scratch) orelse return false;
    if (self.matches(path, kind)) return true;
    const entry: Grant = .{ .path = try a.dupe(u8, path), .kind = kind };
    errdefer a.free(entry.path);
    if (self.entries.items.len == capacity) {
        const slot = &self.entries.items[self.oldest];
        a.free(slot.path);
        slot.* = entry;
        self.oldest = (self.oldest + 1) % capacity;
    } else try self.entries.append(a, entry);
    return true;
}

pub fn allows(self: *const Access, name: Bytes) bool {
    if (self.entries.items.len == 0) return false;
    var scratch: [4096]u8 = undefined;
    const path = canonical(nativePath(name, &scratch), &scratch) orelse return false;
    return self.matches(path, .file);
}

/// A later, ordinary menu may echo an enrolled path in a command argument.
/// Suppress publication, never infer a grant or execution origin from text.
pub fn mentions(self: *const Access, text: Bytes) bool {
    if (self.entries.items.len == 0) return false;
    var quotes = std.mem.splitScalar(u8, text, '"');
    while (quotes.next()) |plain| {
        var fields = std.mem.tokenizeAny(u8, plain, "[],\x01");
        while (fields.next()) |field| if (self.allows(field)) return true;
        if (quotes.next()) |quoted| if (self.allows(quoted)) return true;
    }
    return false;
}

test "local audio grants match exact native selections, never a sibling, prefix or traversal" {
    if (os != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var access: Access = .{};
    defer access.revoke(a);
    var picked = "/tmp/Music/a 1.mp3".*;
    try std.testing.expect(try access.grant(a, &picked, .file));
    @memset(&picked, 'x');
    var buf: [4096]u8 = undefined;
    for ([_]Bytes{ "/tmp/Music/a 1.mp3", "Z:\\tmp\\Music\\a 1.mp3", "z:/tmp/Music/a 1.mp3", "\\tmp\\Music\\a 1.mp3" }) |name| {
        try std.testing.expectEqualStrings("/tmp/Music/a 1.mp3", nativePath(name, &buf));
        try std.testing.expect(access.allows(name));
    }
    try std.testing.expectEqualStrings("effect\\a.wav", nativePath("effect\\a.wav", &buf));
    try std.testing.expect(!access.allows("/tmp/Music/a 1.mp3/child"));
    try std.testing.expect(!access.allows("/tmp/music/a 1.mp3"));
    try std.testing.expect(!access.allows("/tmp/Music/b.mp3"));
    try std.testing.expect(try access.grant(a, "/tmp/曲/", .folder));
    try std.testing.expect(access.allows("Z:\\tmp\\曲\\disc 1\\a.flac"));
    for ([_]Bytes{ "/tmp/曲", "/tmp/曲2/b", "/tmp/曲/./b", "/tmp/曲/../b", "Z:\\tmp\\曲\\..\\b", "/tmp/曲/..\\b", "/tmp/曲//b", "/tmp/曲/b\x00x", "//tmp/曲/b", "\\\\tmp\\曲\\b", "Z://tmp/曲/b", "D:/tmp/曲/b", "file:///tmp/曲/b", "https://tmp/曲/b", "tmp/曲/b" }) |name|
        try std.testing.expect(!access.allows(name));
    for ([_]Bytes{ "/", "//tmp/a", "/tmp/../a", "Z:/tmp/a", "\\tmp\\a", "/tmp/path\\a", "file:///tmp/a" }) |name|
        try std.testing.expect(!try access.grant(a, name, .folder));
    access.revoke(a);
    try std.testing.expect(!access.allows("/tmp/Music/a 1.mp3"));
    try std.testing.expect(!access.allows("/tmp/曲/b"));
}

test "Wine folder names round trip, and expired selections cannot match a newly issued grant" {
    if (os != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var access: Access = .{};
    defer access.revoke(a);
    const folder = try winePath(a, "/tmp/music", .folder);
    defer a.free(folder);
    try std.testing.expectEqualStrings("Z:\\tmp\\music\\", folder);
    try std.testing.expect(try access.grant(a, "/tmp/music", .folder));
    try std.testing.expect(access.mentions("\\![raise,OnPlayCmd,play,\"Z:\\tmp\\music\\a,b.wav\"]"));
    try std.testing.expect(!access.mentions("\\![sound,play,/tmp/music2/track.wav]"));
    try std.testing.expect(try access.grant(a, "/tmp/other.flac", .file));
    var buf: [48]u8 = undefined;
    for (0..capacity - 1) |i| {
        const name = try std.fmt.bufPrint(&buf, "/tmp/track{d}.wav", .{i});
        try std.testing.expect(try access.grant(a, name, .file));
    }
    try std.testing.expect(!access.allows("Z:\\tmp\\music\\song.wav"));
    try std.testing.expect(access.allows("/tmp/other.flac"));
    try std.testing.expect(access.allows("/tmp/track0.wav"));
}

test "selected Windows tracks keep drive semantics and reject network, streams and device names" {
    if (os != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var access: Access = .{};
    defer access.revoke(a);
    try std.testing.expect(try access.grant(a, "D:\\Audio", .folder));
    try std.testing.expect(access.allows("d:/Audio/album/first.mp3"));
    for ([_]Bytes{ "C:\\Audio\\first.mp3", "D:\\Audio2\\b", "D:\\Audio\\.. \\b", "D:/Audio/../b", "D:\\Audio\\b:ads", "D:\\Audio\\NUL.wav", "\\\\server\\Audio\\b" }) |name|
        try std.testing.expect(!access.allows(name));
}
