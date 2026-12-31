//! Translate only typed filesystem values at the Wine boundary. Keep package
//! identities, capability checks and file handles in the host namespace.
const std = @import("std");
const linux = @import("builtin").os.tag == .linux;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
pub const Kind = enum { file, folder };

fn sep(c: u8) bool {
    return c == '/' or c == '\\';
}

/// Z: is the host root in every prefix accepted by wine/prefix.zig. A
/// folder result is often concatenated directly with a child by SHIORI.
pub fn forWine(a: Allocator, path: Bytes, kind: Kind) !Bytes {
    if (!linux or !std.fs.path.isAbsolutePosix(path) or std.mem.startsWith(u8, path, "//") or
        std.mem.findScalar(u8, path, '\\') != null) return path;
    const append = kind == .folder and path[path.len - 1] != '/';
    const result = try a.alloc(u8, path.len + 2 + @as(usize, @intFromBool(append)));
    @memcpy(result[0..2], "Z:");
    for (result[2..][0..path.len], path) |*dest, c| dest.* = if (c == '/') '\\' else c;
    if (append) result[result.len - 1] = '\\';
    return result;
}

/// Allocation-free aliases for comparisons and the common sound path. A
/// single rooted backslash is relative to the wrapper's current drive (Z:).
/// Other DOS drives require a prefix and must go through host first.
pub fn nativePath(name: Bytes, scratch: *[4096]u8) Bytes {
    if (!linux or name.len == 0 or name.len > scratch.len) return name;
    const drive = std.ascii.startsWithIgnoreCase(name, "z:");
    const path = if (drive) name[2..] else name;
    if (path.len == 0 or (path[0] != '\\' and !(drive and path[0] == '/'))) return name;
    if (path.len > 1 and sep(path[1])) return name;
    if (std.mem.findScalar(u8, path, '\\') == null) return path;
    const result = scratch[0..path.len];
    @memcpy(result, path);
    std.mem.replaceScalar(u8, result, '\\', '/');
    return result;
}

/// Convert script paths without requiring the destination to exist. Only
/// resolve the drive mapping, never the target or its parents. The consumer
/// still enforces its normal file-type, root and symlink policy.
pub fn host(io: std.Io, a: Allocator, prefix: ?Bytes, name: Bytes) !Bytes {
    if (!linux or name.len == 0) return name;
    if (std.mem.findAny(u8, name, "\x00\r\n") != null) return error.UnsafePath;
    const drive = name.len >= 2 and name[1] == ':' and std.ascii.isAlphabetic(name[0]);
    if (!drive and !sep(name[0])) return name;
    const path = if (drive) name[2..] else name;
    if (path.len == 0 or !sep(path[0]) or (path.len > 1 and sep(path[1]))) return error.UnsafePath;
    if (!drive and path[0] == '/') return path;
    const letter = if (drive) std.ascii.toLower(name[0]) else 'z';
    if (letter == 'z') {
        if (std.mem.findScalar(u8, path, '\\') == null) return path;
        const result = try a.dupe(u8, path);
        std.mem.replaceScalar(u8, result, '\\', '/');
        return result;
    }
    const base = prefix orelse return error.UnsafePath;
    if (!std.fs.path.isAbsolutePosix(base)) return error.UnsafePath;
    var parts = std.mem.tokenizeAny(u8, path, "/\\");
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return error.UnsafePath;
    const mapping = try std.fs.path.join(a, &.{ base, "dosdevices", &.{ letter, ':' } });
    defer a.free(mapping);
    const dir = std.Io.Dir.openDirAbsolute(io, mapping, .{}) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return error.UnsafePath,
        else => return err,
    };
    defer dir.close(io);
    var buffer: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const root = buffer[0..try dir.realPath(io, &buffer)];
    const result = try std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, root, "/"), path });
    std.mem.replaceScalar(u8, result[result.len - path.len ..], '\\', '/');
    return result;
}

test "Wine file and folder paths round trip without changing native or opaque names" {
    if (!linux) return error.SkipZigTest;
    const io = std.testing.io;
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const path = "/home/test/音乐/[2011] Disc 1/track, 2.flac";
    const dos = "Z:\\home\\test\\音乐\\[2011] Disc 1\\track, 2.flac";
    try std.testing.expectEqualStrings(dos, try forWine(a, path, .file));
    try std.testing.expectEqualStrings("Z:\\home\\test\\音乐\\", try forWine(a, "/home/test/音乐", .folder));
    for ([_]Bytes{ path, dos, dos[2..], "z:" ++ path }) |name| {
        try std.testing.expectEqualStrings(path, try host(io, a, null, name));
        var scratch: [4096]u8 = undefined;
        try std.testing.expectEqualStrings(path, nativePath(name, &scratch));
    }
    for ([_]Bytes{ "voice\\ka1.mp3", "https://example.org/", "__system_mymusic__" }) |name|
        try std.testing.expectEqualStrings(name, try host(io, a, null, name));
    for ([_]Bytes{ "C:track.mp3", "C:\\track.mp3", "\\\\server\\file", "Z://server/file", "//server/file" }) |name|
        try std.testing.expectError(error.UnsafePath, host(io, a, null, name));
}

test "Wine resolves only the chosen drive root, including for a not-yet-created save file" {
    if (!linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "prefix/dosdevices");
    try tmp.dir.createDirPath(io, "album");
    try tmp.dir.symLink(io, "../../album", "prefix/dosdevices/d:", .{ .is_directory = true });
    const prefix = try tmp.dir.realPathFileAlloc(io, "prefix", a);
    const album = try tmp.dir.realPathFileAlloc(io, "album", a);
    try std.testing.expectEqualStrings(try std.fs.path.join(a, &.{ album, "new list.m3u8" }), try host(io, a, prefix, "D:\\new list.m3u8"));
    try std.testing.expectError(error.UnsafePath, host(io, a, prefix, "d:\\..\\other.txt"));
    try std.testing.expectError(error.UnsafePath, host(io, a, prefix, "E:/elsewhere.txt"));
}
