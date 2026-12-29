//! The same freedesktop home trash as Explorer. Never search for other
//! mounts, read payloads or parse original paths from .trashinfo files.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Dir = Io.Dir;
const Snapshot = @import("../desktop/recycle_bin.zig").Snapshot;

fn metadata(dir: Dir, name: [*:0]const u8) !linux.Statx {
    var st: linux.Statx = undefined;
    const flags = linux.AT.EMPTY_PATH | linux.AT.SYMLINK_NOFOLLOW | linux.AT.NO_AUTOMOUNT;
    if (linux.statx(dir.handle, name, flags, .{ .TYPE = true, .MODE = true, .UID = true, .SIZE = true, .MNT_ID = true, .INO = true, .MTIME = true }, &st) != 0 or
        !st.mask.TYPE or !st.mask.MODE or !st.mask.UID or !st.mask.SIZE or !st.mask.MNT_ID or !st.mask.INO or !st.mask.MTIME or st.attributes.AUTOMOUNT)
        return error.TrashUnavailable;
    return st;
}

fn private(dir: Dir, mount: u64) !void {
    const st = try metadata(dir, "");
    if (st.uid != linux.geteuid() or st.mode & 0o022 != 0 or st.mnt_id != mount) return error.UnsafePath;
}

const Scan = struct {
    result: Snapshot = .{ .count = 0, .bytes = 0 },
    remaining: usize = 32_768,
    deadline: Io.Clock.Timestamp,

    fn walk(self: *Scan, io: Io, dir: Dir, depth: u8, start: linux.Statx) !void {
        if (depth >= 32) return error.TrashTooLarge;
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (self.remaining == 0 or self.deadline.durationFromNow(io).raw.toNanoseconds() <= 0) return error.TrashTooLarge;
            self.remaining -= 1;
            if (depth == 0) self.result.count += 1;
            var buf: [256]u8 = undefined;
            const name = try std.fmt.bufPrintSentinel(&buf, "{s}", .{entry.name}, 0);
            const st = try metadata(dir, name);
            if (st.mnt_id != start.mnt_id) return error.UnsafePath;
            if (st.mode & linux.S.IFMT == linux.S.IFDIR) {
                const child = try dir.openDir(io, entry.name, .{ .iterate = true, .follow_symlinks = false });
                defer child.close(io);
                const opened = try metadata(child, "");
                if (opened.mnt_id != st.mnt_id or opened.ino != st.ino) return error.UnsafePath;
                try self.walk(io, child, depth + 1, opened);
            } else {
                self.result.bytes = try std.math.add(u64, self.result.bytes, st.size);
            }
        }
        if (!std.meta.eql(start.mtime, (try metadata(dir, "")).mtime)) return error.TrashChanged;
    }
};

pub fn snapshot(io: Io, root: []const u8) !Snapshot {
    if (!std.fs.path.isAbsolute(root)) return error.UnsafePath;
    var home = try Dir.openDirAbsolute(io, "/", .{});
    defer home.close(io);
    var parts = std.mem.tokenizeScalar(u8, root, '/');
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..") or std.mem.eql(u8, part, ".")) return error.UnsafePath;
        const next = try home.openDir(io, part, .{ .follow_symlinks = false });
        home.close(io);
        home = next;
    }
    const mount = (try metadata(home, "")).mnt_id;
    const bin = try home.openDir(io, "Trash", .{ .follow_symlinks = false });
    defer bin.close(io);
    try private(bin, mount);
    const files = try bin.openDir(io, "files", .{ .iterate = true, .follow_symlinks = false });
    defer files.close(io);
    try private(files, mount);
    var scan = Scan{ .deadline = Io.Clock.Timestamp.now(io, .awake).addDuration(.{ .clock = .awake, .raw = .fromMilliseconds(200) }) };
    try scan.walk(io, files, 0, try metadata(files, ""));
    return scan.result;
}

test "recycle bin reads only private freedesktop payload metadata and never follows links" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", std.testing.allocator);
    defer std.testing.allocator.free(root);
    try std.testing.expectError(error.FileNotFound, snapshot(io, root));
    try tmp.dir.createDirPath(io, "Trash/files/group");
    try tmp.dir.writeFile(io, .{ .sub_path = "Trash/files/group/item", .data = "abc" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Trash/files/another", .data = "abcde" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Trash/private", .data = "not a payload" });
    try tmp.dir.symLink(io, "..", "Trash/files/parent", .{ .is_directory = true });
    const reading = try snapshot(io, root);
    try std.testing.expectEqual(3, reading.count);
    try std.testing.expectEqual(10, reading.bytes);
    try tmp.dir.rename("Trash", tmp.dir, "moved", io);
    try tmp.dir.symLink(io, "moved", "Trash", .{ .is_directory = true });
    try std.testing.expect(std.meta.isError(snapshot(io, root)));
}
