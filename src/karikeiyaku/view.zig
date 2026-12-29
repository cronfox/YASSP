//! Mirror only the directories leading to matched dictionaries. Every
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

pub const File = struct { path: Bytes, content: Bytes };

/// Files are distinct, sorted by slash-separated package-relative path, and
/// borrowed only until this call returns.
pub fn create(io: Io, arena: std.mem.Allocator, root: Bytes, dll: Bytes, files: []const File) !View {
    const base = std.fs.path.dirname(root) orelse return error.InvalidGhostPath;
    const parent = try Dir.openDirAbsolute(io, base, .{ .follow_symlinks = false });
    errdefer parent.close(io);
    const source = try parent.openDir(io, std.fs.path.basename(root), .{ .iterate = true, .follow_symlinks = false });
    defer source.close(io);
    var nonce: [12]u8 = undefined;
    try io.randomSecure(&nonce);
    const name = ".yassp-wine-".* ++ std.fmt.bytesToHex(nonce, .lower);
    const path = try std.fs.path.join(arena, &.{ base, &name });
    const module = try std.mem.concat(arena, u8, &.{ path, dll[root.len..] });
    const staging = try arena.print("{s}.load", .{&name});
    try parent.createDir(io, staging, .fromMode(0o700));
    const dir = parent.openDir(io, staging, .{ .follow_symlinks = false }) catch |err| {
        parent.deleteDir(io, staging) catch {};
        return err;
    };
    var view: View = .{ .path = path, .dll = module, .parent = parent, .original = root, .staging = staging, .directory = dir };
    errdefer view.discardStaging(io);
    var mirror: Mirror = .{ .io = io, .start = root.len + 1 };
    if (mirror.start > mirror.path.len) return error.NameTooLong;
    @memcpy(mirror.path[0..root.len], root);
    mirror.path[root.len] = '/';
    try mirror.populate(source, dir, mirror.start, files);
    try parent.symLink(io, staging, &name, .{ .is_directory = true });
    return view;
}

const Mirror = struct {
    io: Io,
    start: usize,
    path: [Dir.max_path_bytes]u8 = undefined,

    // A directory key includes its slash: "a.dic" sorts before "a/b.dic".
    // Only descendants compare equal to "a/"; file keys require an exact match.
    fn order(key: Bytes, file: File) std.math.Order {
        const len = if (key[key.len - 1] == '/') @min(key.len, file.path.len) else file.path.len;
        return std.mem.order(u8, key, file.path[0..len]);
    }

    fn populate(self: *Mirror, source: Dir, dest: Dir, pos: usize, files: []const File) !void {
        const io = self.io;
        var it = source.iterate();
        var found: usize = 0;
        while (try it.next(io)) |entry| {
            const end = pos + entry.name.len;
            if (end >= self.path.len) return error.NameTooLong;
            @memcpy(self.path[pos..end], entry.name);
            const directory = entry.kind == .directory;
            if (directory) self.path[end] = '/';
            const key: Bytes = self.path[self.start..if (directory) end + 1 else end];
            const first, const last = std.sort.equalRange(File, files, key, order);
            if (first == last) {
                try dest.symLink(io, self.path[0..end], entry.name, .{ .is_directory = directory });
                continue;
            }
            if (directory) {
                const child = try source.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
                defer child.close(io);
                try dest.createDir(io, entry.name, .fromMode(0o700));
                const next = try dest.openDir(io, entry.name, .{ .follow_symlinks = false });
                defer next.close(io);
                try self.populate(child, next, end + 1, files[first..last]);
            } else {
                const stat = try source.statFile(io, entry.name, .{ .follow_symlinks = false });
                if (stat.kind != .file) return error.FileNotFound;
                try dest.writeFile(io, .{
                    .sub_path = entry.name,
                    .data = files[first].content,
                    .flags = .{ .exclusive = true, .permissions = .fromMode(0o600) },
                });
            }
            found += last - first;
        }
        if (found != files.len) return error.FileNotFound;
    }
};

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
    self.parent.deleteTree(io, self.staging) catch |err| std.log.warn("Karikeiyaku staging cleanup: {t}", .{err});
}

pub fn close(self: *View, io: Io) void {
    defer self.parent.close(io);
    defer self.discardStaging(io);
    if (self.ownsAlias(io)) self.parent.deleteFile(io, std.fs.path.basename(self.path)) catch |err|
        std.log.warn("Karikeiyaku alias cleanup: {t}", .{err});
}

test "Wine view rolls back all targets if a sibling disappears or becomes a symlink" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "package/dic");
    try tmp.dir.writeFile(io, .{ .sub_path = "package/engine.dll", .data = "module" });
    try tmp.dir.writeFile(io, .{ .sub_path = "package/dic/a.dic", .data = "original" });
    const root = try tmp.dir.realPathFileAlloc(io, "package", a);
    const dll = try tmp.dir.realPathFileAlloc(io, "package/engine.dll", a);
    const files = [_]File{
        .{ .path = "dic/a.dic", .content = "first" },
        .{ .path = "dic/b.dic", .content = "second" },
    };
    try testing.expectError(error.FileNotFound, create(io, a, root, dll, &files));
    try tmp.dir.symLink(io, "a.dic", "package/dic/b.dic", .{});
    try testing.expectError(error.FileNotFound, create(io, a, root, dll, &files));
    try testing.expectEqualStrings("original", try tmp.dir.readFileAlloc(io, "package/dic/a.dic", a, .limited(100)));
    var it = tmp.dir.iterate();
    while (try it.next(io)) |entry| try testing.expectEqualStrings("package", entry.name);
}
