//! Home trash only. A cross-filesystem rename must fail, never degrade to
//! copy-and-delete. The original location, not the private staging name, is
//! what desktop file managers use for Restore.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub fn dataHome(a: Allocator) !Bytes {
    if (std.c.getenv("XDG_DATA_HOME")) |value| {
        const xdg = std.mem.span(value);
        if (std.fs.path.isAbsolute(xdg)) return xdg;
    }
    const home = std.mem.span(std.c.getenv("HOME") orelse return error.TrashUnavailable);
    if (!std.fs.path.isAbsolute(home)) return error.TrashUnavailable;
    return std.fs.path.join(a, &.{ home, ".local", "share" });
}

fn child(io: Io, parent: Dir, name: Bytes) !Dir {
    if (std.mem.eql(u8, name, "..") or std.mem.eql(u8, name, ".")) return error.UnsafePath;
    const options: Dir.OpenOptions = .{ .follow_symlinks = false };
    return parent.openDir(io, name, options) catch |err| switch (err) {
        error.FileNotFound => blk: {
            try parent.createDir(io, name, .fromMode(0o700));
            break :blk parent.openDir(io, name, options);
        },
        error.NotDir, error.SymLinkLoop => error.UnsafePath,
        else => err,
    };
}

fn privateDir(io: Io, parent: Dir, name: Bytes) !Dir {
    const dir = try child(io, parent, name);
    errdefer dir.close(io);
    var st: linux.Statx = undefined;
    if (linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &st) != 0 or
        !st.mask.UID or !st.mask.MODE or st.uid != linux.geteuid() or st.mode & 0o022 != 0)
        return error.UnsafePath;
    return dir;
}

fn openTrash(io: Io, home: Bytes) !Dir {
    if (!std.fs.path.isAbsolute(home)) return error.TrashUnavailable;
    var dir = try Dir.openDirAbsolute(io, "/", .{});
    defer dir.close(io);
    var parts = std.mem.tokenizeScalar(u8, home, '/');
    while (parts.next()) |part| {
        const next = try child(io, dir, part);
        dir.close(io);
        dir = next;
    }
    return privateDir(io, dir, "Trash");
}

// POSIX struct tm on Linux, including glibc and musl's offset and zone.
const Tm = extern struct { fields: [9]c_int, offset: c_long, zone: ?[*:0]const u8 };
extern "c" fn localtime_r(*const std.c.time_t, *Tm) ?*Tm;
extern "c" fn strftime([*]u8, usize, [*:0]const u8, *const Tm) usize;

fn metadata(io: Io, a: Allocator, path: Bytes) !Bytes {
    const now = std.math.cast(std.c.time_t, Io.Timestamp.now(io, .real).toSeconds()) orelse return error.TrashUnavailable;
    var tm: Tm = undefined;
    var date: [20]u8 = undefined;
    if (localtime_r(&now, &tm) == null or strftime(&date, date.len, "%Y-%m-%dT%H:%M:%S", &tm) != 19)
        return error.TrashUnavailable;
    const original: std.Uri.Component = .{ .raw = path };
    return a.print("[Trash Info]\nPath={f}\nDeletionDate={s}\n", .{ std.fmt.alt(original, .formatPath), date[0..19] });
}

pub fn recycle(io: Io, a: Allocator, home: Bytes, path: Bytes, stage: Dir, name: Bytes, inode: u64) !void {
    const trash = try openTrash(io, home);
    defer trash.close(io);
    const files = try privateDir(io, trash, "files");
    defer files.close(io);
    const info = try privateDir(io, trash, "info");
    defer info.close(io);

    // The .trashinfo file is the exclusive reservation required by the spec.
    const extension = ".trashinfo";
    var random: [16]u8 = undefined;
    io.random(&random);
    const id = std.fmt.bytesToHex(random, .lower);
    var end = @min(name.len, 255 - extension.len - id.len - 1);
    while (end < name.len and name[end] & 0xc0 == 0x80) end -= 1;
    const info_name = try a.print("{s}-{s}" ++ extension, .{ name[0..end], id });
    const content = try metadata(io, a, path);
    const file = try info.createFile(io, info_name, .{ .exclusive = true, .permissions = .fromMode(0o600) });
    errdefer info.deleteFile(io, info_name) catch {}; // Only our unused reservation.
    defer file.close(io);
    try file.writeStreamingAll(io, content);
    try file.sync(io);
    const held = try stage.statFile(io, name, .{ .follow_symlinks = false });
    if (held.kind != .directory or held.inode != inode) return error.StaleEntry;
    try stage.renamePreserve(name, files, info_name[0 .. info_name.len - extension.len], io);
}
