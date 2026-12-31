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

const openComponent = @import("../../platform/directory.zig").open;

pub fn open(io: Io, master: Bytes) !Assets {
    return .{ .io = io, .root = try openDirectory(io, master, true) };
}

// Walk the approved absolute path too: swapping an intermediate directory
// for a link must not redirect either package data or a user selection.
fn openDirectory(io: Io, master: Bytes, iterate: bool) !Io.Dir {
    var parts = std.fs.path.componentIterator(master);
    const root = parts.root() orelse return error.UnsafePath;
    if (windows and (root.len != 3 or !std.ascii.isAlphabetic(root[0]) or root[1] != ':')) return error.UnsafePath;
    if (iterate and parts.peekNext() == null) return error.UnsafePath;
    var dir = try openComponent(io, .cwd(), root, .{ .absolute_walk = true });
    errdefer dir.close(io);
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part.name, "..") or std.mem.findScalar(u8, part.name, 0) != null) return error.UnsafePath;
        const next = try openComponent(io, dir, part.name, .{ .absolute_walk = true, .iterate = iterate and parts.peekNext() == null });
        dir.close(io);
        dir = next;
    }
    return dir;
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

pub const Thumbnail = struct {
    bytes: Bytes,
    format: enum { png, pnr, jpeg },
};

fn readThumbnailFile(self: *Assets, a: std.mem.Allocator, folder: Bytes, name: Bytes) !Bytes {
    if (folder.len == 0) return self.readValidated(a, name);
    var buf: [4096]u8 = undefined;
    const path = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ folder, name });
    try validateRelative(path);
    return self.readValidated(a, path);
}

/// Only the standard Balloon preview can use JPEG. Ghosts and Shells,
/// like named dress images and banners, use PNG and keyed PNR only.
pub fn readThumbnail(self: *Assets, a: std.mem.Allocator, folder: Bytes, filename: ?Bytes, balloon: bool) !Thumbnail {
    if (!balloon or filename != null) {
        const name = filename orelse "thumbnail.png";
        try validate(name, true);
        const keyed = std.ascii.endsWithIgnoreCase(name, ".pnr");
        const bytes = self.readThumbnailFile(a, folder, name) catch |err| {
            if (err != error.FileNotFound or keyed) return err;
            var buf: [4096]u8 = undefined;
            const pnr = try std.fmt.bufPrint(&buf, "{s}.pnr", .{name[0 .. name.len - 4]});
            return .{ .bytes = try self.readThumbnailFile(a, folder, pnr), .format = .pnr };
        };
        return .{ .bytes = bytes, .format = if (keyed) .pnr else .png };
    }

    for ([_]Bytes{ "thumbnail.png", "thumbnail.pnr", "thumbnail.jpg", "thumbnail.jpeg" }) |name| {
        const bytes = self.readThumbnailFile(a, folder, name) catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (std.mem.eql(u8, name, "thumbnail.pnr")) return .{ .bytes = bytes, .format = .pnr };
        // UKADOC allows JPEG data under the standard thumbnail.png name.
        const jpeg = !std.mem.eql(u8, name, "thumbnail.png") or std.mem.startsWith(u8, bytes, "\xff\xd8");
        return .{ .bytes = bytes, .format = if (jpeg) .jpeg else .png };
    }
    return error.FileNotFound;
}

pub fn readIcon(self: *Assets, a: std.mem.Allocator, path: Bytes) !Bytes {
    if (!std.ascii.endsWithIgnoreCase(path, ".ico")) return error.UnsafePath;
    try validateRelative(path);
    return self.readValidated(a, path);
}

pub const LocalFile = struct { file: Io.File, size: u64 };

/// Return an owned handle, not a URI or a copy of the whole track.
pub fn openSound(self: *Assets, path: Bytes) !LocalFile {
    try validateRelative(path);
    return self.openValidated(path);
}

/// A picker grant names one native path. Never search for a case-folded
/// sibling if the selected file has since been renamed or removed.
pub fn openSelected(io: Io, path: Bytes) !LocalFile {
    const parent = std.fs.path.dirname(path) orelse return error.UnsafePath;
    const dir = try openDirectory(io, parent, false);
    defer dir.close(io);
    const name = std.fs.path.basename(path);
    if ((try dir.statFile(io, name, .{ .follow_symlinks = false })).kind != .file) return error.UnsafePath;
    return regularFile(io, dir, name);
}

fn openValidated(self: *Assets, path: Bytes) !LocalFile {
    var dir = self.root;
    defer if (dir.handle != self.root.handle) dir.close(self.io);
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    var buf: [255]u8 = undefined;
    var name = parts.next().?;
    while (parts.next()) |next| : (name = next) {
        if (std.mem.eql(u8, name, ".")) continue;
        const child = try openComponent(self.io, dir, try self.lookup(dir, name, .directory, &buf), .{ .iterate = true });
        if (dir.handle != self.root.handle) dir.close(self.io);
        dir = child;
    }
    const actual = try self.lookup(dir, name, .file, &buf);
    return regularFile(self.io, dir, actual);
}

fn regularFile(io: Io, dir: Io.Dir, name: Bytes) !LocalFile {
    const file: Io.File = if (@import("builtin").os.tag == .linux) .{
        .handle = try std.posix.openat(dir.handle, name, .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true }, 0),
        .flags = .{ .nonblocking = true },
    } else try dir.openFile(io, name, .{ .follow_symlinks = false, .resolve_beneath = true });
    errdefer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.nlink > 1) return error.UnsafePath;
    return .{ .file = file, .size = stat.size };
}

fn readValidated(self: *Assets, a: std.mem.Allocator, path: Bytes) !Bytes {
    const local = try self.openValidated(path);
    const file = local.file;
    defer file.close(self.io);
    if (local.size > @min(self.bytes_left, 8 << 20)) return error.FileTooBig;
    const bytes = try a.alloc(u8, @intCast(local.size));
    errdefer a.free(bytes);
    self.bytes_left -= bytes.len;
    if (try file.readPositionalAll(self.io, bytes, 0) != bytes.len) return error.UnexpectedEndOfFile;
    return bytes;
}

test "a selected file is readable through its volume root but traversal and directories are not selections" {
    const testing = std.testing;
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "album", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "album/声 1.wav", .data = "sample" });
    const name = try tmp.dir.realPathFileAlloc(io, "album/声 1.wav", a);
    defer a.free(name);
    const track = try openSelected(io, name);
    defer track.file.close(io);
    var bytes: [6]u8 = undefined;
    try testing.expectEqualStrings("sample", bytes[0..try track.file.readPositionalAll(io, &bytes, 0)]);
    const folder = std.fs.path.dirname(name).?;
    try testing.expectError(error.UnsafePath, openSelected(io, folder));
    const indirect = try std.fs.path.join(a, &.{ folder, "..", "album", "声 1.wav" });
    defer a.free(indirect);
    try testing.expectError(error.UnsafePath, openSelected(io, indirect));
}

test "inline PNG path grammar excludes devices, streams, absolute and URL inputs" {
    for ([_]Bytes{ "", "art.pnr", "C:art.png", "C:\\art.png", "\\\\host\\art.png", "/art.png", "\\art.png", "a:b.png", "../art.png", "dir/.. /art.png", "NUL.png", "CON .png", "data:image/png;base64,abc.png", "https://host/a.png" }) |path| {
        try std.testing.expectError(error.UnsafePath, validate(path, false));
    }
}
