//! Local package assets. Script paths are never resolved against the process cwd.
const std = @import("std");
const fold = @import("../../filename.zig").fold;
const component = @import("../../nar/types.zig").component;
const Io = std.Io;
const Bytes = []const u8;
const Assets = @This();
const windows = @import("builtin").os.tag == .windows;

io: Io,
root: Io.Dir,
entries_left: usize = 65536,
bytes_left: usize = 16 << 20,

fn directory(io: Io, parent: Io.Dir, name: Bytes, iterate: bool) !Io.Dir {
    const dir = try parent.openDir(io, name, .{ .iterate = iterate, .follow_symlinks = false });
    errdefer dir.close(io);
    // On Windows the handle can refer to the reparse point itself.
    if (windows and (try dir.stat(io)).kind != .directory) return error.UnsafePath;
    return dir;
}

pub fn open(io: Io, master: Bytes) !Assets {
    // master is the absolute host-approved path, not a script argument. Walk
    // it too, so swapping an intermediate directory for a link cannot redirect it.
    var parts = std.fs.path.componentIterator(master);
    const root = parts.root() orelse return error.UnsafePath;
    if (windows and (root.len != 3 or !std.ascii.isAlphabetic(root[0]) or root[1] != ':')) return error.UnsafePath;
    if (parts.peekNext() == null) return error.UnsafePath;
    var dir = try directory(io, .cwd(), root, false);
    errdefer dir.close(io);
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part.name, "..") or std.mem.findScalar(u8, part.name, 0) != null) return error.UnsafePath;
        const next = try directory(io, dir, part.name, parts.peekNext() == null);
        dir.close(io);
        dir = next;
    }
    return .{ .io = io, .root = dir };
}

pub fn close(self: *Assets) void {
    self.root.close(self.io);
}

fn validate(path: Bytes, comptime allow_pnr: bool) !void {
    if (!std.ascii.endsWithIgnoreCase(path, ".png") and !(allow_pnr and std.ascii.endsWithIgnoreCase(path, ".pnr")))
        return error.UnsafePath;
    try validateRelative(path);
}

fn validateRelative(path: Bytes) !void {
    if (path.len == 0 or path.len > 4096 or path[0] == '/' or path[0] == '\\')
        return error.UnsafePath;
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    var depth: usize = 0;
    while (parts.next()) |part| {
        depth += 1;
        if (depth > 16) return error.UnsafePath;
        if (!std.mem.eql(u8, part, ".") and !component(part)) return error.UnsafePath;
    }
}

// Prefer an exact match, otherwise require a unique Windows ordinal match.
// The directory enumeration budget is shared by every picture in the balloon.
fn lookup(self: *Assets, dir: Io.Dir, name: Bytes, kind: Io.File.Kind, buf: *[255]u8) !Bytes {
    const flags: Io.Dir.StatFileOptions = .{ .follow_symlinks = false };
    var actual = name;
    const stat = dir.statFile(self.io, name, flags) catch |err| blk: {
        if (err != error.FileNotFound) return err;
        var needle: [255]u16 = undefined;
        const key = try fold(name, &needle);
        var found: ?Bytes = null;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (self.entries_left == 0) return error.TooManyFiles;
            self.entries_left -= 1;
            var scratch: [255]u16 = undefined;
            const candidate = fold(entry.name, &scratch) catch continue;
            if (!std.mem.eql(u16, key, candidate)) continue;
            if (found != null) return error.AmbiguousPath;
            @memcpy(buf[0..entry.name.len], entry.name);
            found = buf[0..entry.name.len];
        }
        actual = found orelse return error.FileNotFound;
        break :blk try dir.statFile(self.io, actual, flags);
    };
    if (stat.kind != kind) return error.UnsafePath;
    return actual;
}

pub fn fontFile(path: Bytes) bool {
    return std.ascii.endsWithIgnoreCase(path, ".ttf") or std.ascii.endsWithIgnoreCase(path, ".otf") or std.ascii.endsWithIgnoreCase(path, ".ttc");
}

pub fn readFont(self: *Assets, a: std.mem.Allocator, path: Bytes) !Bytes {
    if (!fontFile(path)) return error.UnsafePath;
    try validateRelative(path);
    return self.readValidated(a, path);
}

pub fn read(self: *Assets, a: std.mem.Allocator, path: Bytes) !Bytes {
    try validate(path, false);
    return self.readValidated(a, path);
}

/// SSP thumbnails can also be PNGs renamed to .pnr for color keying.
pub fn readThumbnail(self: *Assets, a: std.mem.Allocator, path: Bytes) !Bytes {
    try validate(path, true);
    return self.readValidated(a, path);
}

pub fn readIcon(self: *Assets, a: std.mem.Allocator, path: Bytes) !Bytes {
    if (!std.ascii.endsWithIgnoreCase(path, ".ico")) return error.UnsafePath;
    try validateRelative(path);
    return self.readValidated(a, path);
}

/// The decoder receives bytes, not a filename or URI.
pub fn readSound(self: *Assets, a: std.mem.Allocator, path: Bytes) !Bytes {
    try validateRelative(path);
    for ([_]Bytes{ ".wav", ".wave", ".mp3", ".wma", ".mp4", ".m4a" }) |ext| {
        if (std.ascii.endsWithIgnoreCase(path, ext)) return self.readValidated(a, path);
    }
    return error.UnsafePath;
}

fn readValidated(self: *Assets, a: std.mem.Allocator, path: Bytes) !Bytes {
    var dir = self.root;
    defer if (dir.handle != self.root.handle) dir.close(self.io);
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    var buf: [255]u8 = undefined;
    var name = parts.next().?;
    while (parts.next()) |next| : (name = next) {
        if (std.mem.eql(u8, name, ".")) continue;
        const child = try directory(self.io, dir, try self.lookup(dir, name, .directory, &buf), true);
        if (dir.handle != self.root.handle) dir.close(self.io);
        dir = child;
    }
    const actual = try self.lookup(dir, name, .file, &buf);
    const file = try dir.openFile(self.io, actual, .{ .follow_symlinks = false, .resolve_beneath = true });
    defer file.close(self.io);
    const stat = try file.stat(self.io);
    if (stat.kind != .file or stat.nlink > 1) return error.UnsafePath;
    if (stat.size > @min(self.bytes_left, 8 << 20)) return error.FileTooBig;
    const bytes = try a.alloc(u8, @intCast(stat.size));
    errdefer a.free(bytes);
    self.bytes_left -= bytes.len;
    if (try file.readPositionalAll(self.io, bytes, 0) != bytes.len) return error.UnexpectedEndOfFile;
    return bytes;
}

test "inline PNG path grammar excludes devices, streams, absolute and URL inputs" {
    for ([_]Bytes{ "", "art.pnr", "C:art.png", "C:\\art.png", "\\\\host\\art.png", "/art.png", "\\art.png", "a:b.png", "../art.png", "dir/.. /art.png", "NUL.png", "CON .png", "data:image/png;base64,abc.png", "https://host/a.png" }) |path| {
        try std.testing.expectError(error.UnsafePath, validate(path, false));
    }
}
