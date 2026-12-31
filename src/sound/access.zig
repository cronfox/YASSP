//! Interpreter-owned selections, not a general filesystem permission. Match
//! the name that will be opened; a native selection is never a Wine alias.
const std = @import("std");
const os = @import("builtin").os.tag;
const Bytes = []const u8;
const Access = @This();
const Allocator = std.mem.Allocator;
pub const Kind = enum { file, folder };
pub const Route = enum { package, selected, local };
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

// A bare backslash may be a SakuraScript tag. Only an explicit drive or
// POSIX root can name a new local file; existing selections keep Wine aliases.
pub fn absolute(name: Bytes) bool {
    return (name.len > 1 and name[0] == '/') or
        (name.len > 3 and std.ascii.isAlphabetic(name[0]) and name[1] == ':' and (name[2] == '\\' or name[2] == '/'));
}

/// A non-null root authorizes SSP local playback for this command only.
/// Keep package lookup (including its case folding and parent handling)
/// distinct from an exact native open. This never creates a picker grant.
pub fn route(self: *const Access, name: Bytes, local_root: ?Bytes) Route {
    const direct = local_root != null and absolute(name);
    if (!direct and self.entries.items.len == 0) return .package;
    var scratch: [4096]u8 = undefined;
    const path = canonical(nativePath(name, &scratch), &scratch) orelse return .package;
    if (self.matches(path, .file)) return .selected;
    if (direct) {
        const root = local_root.?;
        if (path.len < root.len or (path.len > root.len and path[root.len] != std.fs.path.sep) or
            !@import("../library.zig").samePath(root, path[0..root.len])) return .local;
    }
    return .package;
}

pub fn sameFile(left: Bytes, right: Bytes) bool {
    var l: [4096]u8 = undefined;
    var r: [4096]u8 = undefined;
    const a = canonical(nativePath(left, &l), &l) orelse return false;
    const b = canonical(nativePath(right, &r), &r) orelse return false;
    return @import("../library.zig").samePath(a, b);
}

pub fn allows(self: *const Access, name: Bytes) bool {
    return self.route(name, null) == .selected;
}

/// A menu can quote a saved path long after its selection expires. Privacy
/// is independent of whether the caller is allowed to open the file.
pub fn mentions(self: *const Access, text: Bytes) bool {
    if (self.entries.items.len == 0 and std.mem.findAny(u8, text, "/:") == null) return false;
    // Scan argument starts, including nested script: choices. A closing
    // bracket is not a start: the slash in \q[A,1]/\q[B,2] is plain text.
    var rest = text;
    while (std.mem.findAny(u8, rest, "[,\"\x01")) |i| {
        const quoted = rest[i] == '"';
        rest = rest[i + 1 ..];
        if (absolute(rest)) return true;
        if (self.entries.items.len == 0 or rest.len == 0 or rest[0] != '\\') continue;
        const end = std.mem.findAny(u8, rest, if (quoted) "\"" else ",]\x01") orelse rest.len;
        if (self.allows(rest[0..end])) return true;
    }
    return false;
}

/// A plain package directory occurs in many lifecycle notifications. It
/// isn't a saved filename. Actual sound arguments above need no extension.
pub fn privateValue(self: *const Access, value: Bytes) bool {
    return (absolute(value) and std.fs.path.extension(value).len > 1) or self.allows(value) or self.mentions(value);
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
    for ([_]Bytes{ "Z:\\tmp\\Music\\a 1.mp3", "\\tmp\\Music\\a 1.mp3" }) |name| {
        try std.testing.expectEqual(.selected, access.route(name, "/ghost"));
        try std.testing.expect(sameFile("/tmp/Music/a 1.mp3", name));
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
    try std.testing.expect(!access.allows("/tmp/music2/track.wav"));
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

test "local playback requires a fully qualified native name and preserves package lookup" {
    if (os != .linux) return error.SkipZigTest;
    const access: Access = .{};
    const root = "/case/ghost";
    for ([_]Bytes{ "/case/ghost2/音乐/a 1.mp3", "z:\\case\\音乐\\a 1.mp3", "Z:/case/音乐/b.ogg" }) |name| {
        try std.testing.expectEqual(.local, access.route(name, root));
        try std.testing.expectEqual(.package, access.route(name, null));
    }
    for ([_]Bytes{ "voice/ka4.mp3", "/case/ghost/master/Foo.WAV", "Z:\\case\\ghost\\master\\Foo.WAV", "../song.wav", "Z:\\foo\\..\\bar.wav", "Z:track.wav", "\\\\host\\a.mp3", "//host/a.mp3", "file:///x.mp3", "https://host/song.mp3", "Z://host/song.mp3", "D:\\music\\a.mp3", "/a\x00b.mp3", "/x//audio" }) |name|
        try std.testing.expectEqual(.package, access.route(name, root));
    try std.testing.expect(access.mentions("\\__q[OnPick,1,\"Z:\\music\\one, two.mp3\"]play\\__q"));
    try std.testing.expect(access.mentions("\\q[Play,\"script:\\![sound,play,Z:\\music\\a.mp3]\"]"));
    try std.testing.expect(!access.mentions("\\q[One,OnFirst]/\\q[Two,OnSecond]"));
    try std.testing.expect(!access.mentions("\\0\\f[name,PMingLiu]\\1\\s[15]\\![sound,play,voice/ka1.mp3]鹿\\e"));
}

test "selected Windows tracks keep drive semantics and reject network, streams and device names" {
    if (os != .windows) return error.SkipZigTest;
    const a = std.testing.allocator;
    var access: Access = .{};
    defer access.revoke(a);
    try std.testing.expect(try access.grant(a, "D:\\Audio", .folder));
    try std.testing.expect(access.allows("d:/Audio/album/first.mp3"));
    try std.testing.expect(sameFile("D:\\Audio\\album\\first.mp3", "d:/Audio/album/first.mp3"));
    try std.testing.expectEqual(.local, access.route("D:/Other/曲.mp3", "C:\\Ghost"));
    try std.testing.expectEqual(.package, access.route("c:/ghost/se/a.wav", "C:\\Ghost"));
    for ([_]Bytes{ "C:\\Audio\\first.mp3", "D:\\Audio2\\b", "D:\\Audio\\.. \\b", "D:/Audio/../b", "D:\\Audio\\b:ads", "D:\\Audio\\NUL.wav", "\\\\server\\Audio\\b" }) |name|
        try std.testing.expect(!access.allows(name));
}
