//! Mirror only the directories on the way to the matched dictionary. Every
//! other entry (notably the whole shiori and profile directories) is a link
//! to the real package. A sibling preserves the original parent hierarchy.
const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Bytes = []const u8;
const View = @This();

path: Bytes,
dll: Bytes,
parent: Dir,
original: Bytes,
staging: Bytes,
directory: ?Dir,

pub fn create(io: Io, arena: std.mem.Allocator, root: Bytes, dll: Bytes, target: Bytes, content: Bytes) !View {
    const base = std.fs.path.dirname(root) orelse return error.InvalidGhostPath;
    const parent = try Dir.openDirAbsolute(io, base, .{ .follow_symlinks = false });
    errdefer parent.close(io);
    var nonce: [12]u8 = undefined;
    try io.randomSecure(&nonce);
    const name = ".yassp-wine-".* ++ std.fmt.bytesToHex(nonce, .lower);
    const path = try std.fs.path.join(arena, &.{ base, &name });
    const module = try std.mem.concat(arena, u8, &.{ path, dll[root.len..] });
    const staging = try arena.print("{s}.load", .{&name});
    try parent.createDir(io, staging, .fromMode(0o700));
    errdefer parent.deleteTree(io, staging) catch {};
    const dir = try parent.openDir(io, staging, .{ .follow_symlinks = false });
    errdefer dir.close(io);
    try mirror(io, root, dir, target, content);
    try parent.symLink(io, staging, &name, .{ .is_directory = true });
    return .{ .path = path, .dll = module, .parent = parent, .original = root, .staging = staging, .directory = dir };
}

fn mirror(io: Io, source: Bytes, dest: Dir, target: Bytes, content: Bytes) !void {
    const dir = try Dir.openDirAbsolute(io, source, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    const part = std.mem.sliceTo(target, '/');
    var it = dir.iterate();
    var found = false;
    while (try it.next(io)) |entry| {
        var buffer: [Dir.max_path_bytes]u8 = undefined;
        const original = std.fmt.bufPrint(&buffer, "{s}/{s}", .{ source, entry.name }) catch return error.NameTooLong;
        if (!std.mem.eql(u8, entry.name, part)) {
            try dest.symLink(io, original, entry.name, .{ .is_directory = entry.kind == .directory });
            continue;
        }
        found = true;
        if (part.len == target.len) {
            try dest.writeFile(io, .{ .sub_path = part, .data = content, .flags = .{ .exclusive = true, .permissions = .fromMode(0o600) } });
        } else {
            try dest.createDir(io, part, .fromMode(0o700));
            const next = try dest.openDir(io, part, .{ .follow_symlinks = false });
            defer next.close(io);
            try mirror(io, original, next, target[part.len + 1 ..], content);
        }
    }
    if (!found) return error.FileNotFound;
}

fn ownsAlias(self: *const View, io: Io) bool {
    var buf: [Dir.max_path_bytes]u8 = undefined;
    const n = self.parent.readLink(io, std.fs.path.basename(self.path), &buf) catch return false;
    return std.mem.eql(u8, buf[0..n], if (self.directory != null) self.staging else self.original);
}

/// The wrapper reports ready after load/loadu returns. YAYA now owns the
/// compiled function. Redirect the alias before the very first event so
/// newly created files and atomic save replacements reach the real package.
pub fn loaded(self: *View, io: Io) !void {
    if (!self.ownsAlias(io)) return error.ViewReplaced;
    try self.parent.symLinkAtomic(io, self.original, std.fs.path.basename(self.path), .{ .is_directory = true });
    self.discardStaging(io);
}

fn discardStaging(self: *View, io: Io) void {
    const dir = self.directory orelse return;
    self.directory = null;
    defer dir.close(io);
    const here = self.parent.statFile(io, self.staging, .{ .follow_symlinks = false }) catch return;
    const original = dir.stat(io) catch return;
    if (here.kind != .directory or here.inode != original.inode) return;
    self.parent.deleteTree(io, self.staging) catch |err| std.log.warn("Wine Ghost patch cleanup: {t}", .{err});
}

pub fn close(self: *View, io: Io) void {
    defer self.parent.close(io);
    defer self.discardStaging(io);
    if (self.ownsAlias(io)) self.parent.deleteFile(io, std.fs.path.basename(self.path)) catch |err|
        std.log.warn("Wine Ghost alias cleanup: {t}", .{err});
}
