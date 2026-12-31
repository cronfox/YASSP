const std = @import("std");
const builtin = @import("builtin");
const nar = @import("../nar/types.zig");
const library = @import("../library.zig");
const charset = @import("../charset.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const fs = std.fs.path;
const testing = std.testing;

fn below(base: Bytes, path: Bytes) !Bytes {
    if (base.len == 0 or path.len <= base.len or !std.mem.startsWith(u8, path, base))
        return error.UnsafePath;
    if (base[base.len - 1] == fs.sep) return path[base.len..];
    if (path[base.len] != fs.sep) return error.UnsafePath;
    return path[base.len + 1 ..];
}

fn groupable(kind: nar.Kind) bool {
    return switch (kind) {
        .ghost, .balloon, .headline, .plugin => true,
        else => false,
    };
}

// Match the install layout, not just a prefix. A shell's owner can itself
// live in a group, but language and calendar resources cannot.
fn checkLayout(kind: nar.Kind, relative: Bytes) !void {
    const eq = std.ascii.eqlIgnoreCase;
    var parts: [6]Bytes = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, relative, fs.sep);
    while (it.next()) |name| {
        if (count == parts.len or !nar.component(name)) return error.UnsafePath;
        parts[count] = name;
        count += 1;
    }
    var p = parts[0..count];
    if (p.len >= 2 and eq(p[0], "groups")) {
        if (!groupable(kind) and kind != .shell) return error.UnsafePath;
        p = p[2..];
    }
    const valid = switch (kind) {
        .ghost, .balloon, .headline, .plugin => p.len == 2 and eq(p[0], @tagName(kind)),
        .shell => p.len == 4 and eq(p[0], "ghost") and eq(p[2], "shell"),
        .language => p.len == 3 and eq(p[0], "data") and eq(p[1], "language"),
        .calendar_skin, .calendar_plugin => p.len == 3 and eq(p[0], "calendar") and
            eq(p[1], if (kind == .calendar_skin) "skin" else "plugin"),
        .supplement => false,
    };
    if (!valid) return error.UnsafePath;
}

const openComponent = @import("../platform/directory.zig").open;

pub fn openAbsolute(io: Io, path: Bytes, iterate: bool) !Dir {
    if (!fs.isAbsolute(path) or std.mem.findScalar(u8, path, 0) != null) return error.UnsafePath;
    var parts = fs.componentIterator(path);
    const root = parts.root() orelse return error.UnsafePath;
    if (path.len > root.len and fs.isSep(path[path.len - 1])) return error.UnsafePath;
    var dir = try openComponent(io, .cwd(), root, .{ .absolute_walk = true, .iterate = iterate and root.len == path.len });
    errdefer dir.close(io);
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part.name, ".") or std.mem.eql(u8, part.name, "..")) return error.UnsafePath;
        const next = try openComponent(io, dir, part.name, .{ .absolute_walk = true, .iterate = iterate and part.path.len == path.len });
        dir.close(io);
        dir = next;
    }
    return dir;
}

// Windows exposes the same 64 bits as a signed FileIndex.
fn inodeOf(st: Io.File.Stat) u64 {
    return @bitCast(st.inode);
}

const Entry = struct {
    parent: Dir,
    name: Bytes,

    fn resolve(io: Io, a: Allocator, base: Bytes, relative: Bytes) !Entry {
        var parent = try openAbsolute(io, base, true);
        errdefer parent.close(io);
        var it = std.mem.splitScalar(u8, relative, fs.sep);
        while (it.next()) |name| {
            if (!nar.component(name)) return error.UnsafePath;
            // Require the listing's exact spelling as well as a unique fold.
            const actual = try library.childName(io, a, parent, name);
            if (!std.mem.eql(u8, actual, name)) return error.UnsafePath;
            if (it.index == null) return .{ .parent = parent, .name = name };
            const next = try openComponent(io, parent, name, .{ .iterate = true });
            parent.close(io);
            parent = next;
        }
        return error.UnsafePath;
    }

    fn check(self: Entry, io: Io, inode: u64) !void {
        const st = try self.parent.statFile(io, self.name, .{ .follow_symlinks = false });
        if (st.kind != .directory or inodeOf(st) != inode) return error.StaleEntry;
    }

    fn source(io: Io, a: Allocator, base: Bytes, kind: nar.Kind, path: Bytes, inode: u64) !Entry {
        const relative = try below(base, path);
        try checkLayout(kind, relative);
        const entry = try resolve(io, a, base, relative);
        errdefer entry.parent.close(io);
        try entry.check(io, inode);
        try entry.checkContents(io, a);
        return entry;
    }

    // A directory rename would carry links along, changing the meaning of
    // relative targets. Inspect first, including before creating any groups.
    fn checkContents(self: Entry, io: Io, a: Allocator) !void {
        var stack: std.ArrayList(Dir.Iterator) = .empty;
        defer {
            for (stack.items) |*it| it.reader.dir.close(io);
            stack.deinit(a);
        }
        try stack.ensureUnusedCapacity(a, 1);
        stack.appendAssumeCapacity((try openComponent(io, self.parent, self.name, .{ .iterate = true })).iterateAssumeFirstIteration());
        while (stack.items.len != 0) {
            const it = &stack.items[stack.items.len - 1];
            const dir = it.reader.dir;
            const entry = try it.next(io) orelse {
                dir.close(io);
                _ = stack.pop();
                continue;
            };
            if (!nar.component(entry.name)) return error.UnsafePath;
            const st = try dir.statFile(io, entry.name, .{ .follow_symlinks = false });
            switch (st.kind) {
                .file => if (st.nlink != 1) return error.UnsafePath,
                .directory => {
                    const child = try openComponent(io, dir, entry.name, .{ .iterate = true });
                    errdefer child.close(io);
                    try stack.append(a, child.iterateAssumeFirstIteration());
                },
                else => return error.UnsafePath,
            }
        }
    }
};

fn destination(io: Io, a: Allocator, base: Bytes, kind: nar.Kind, group: Bytes) !struct { dir: Dir, path: Bytes } {
    var parts = [_]Bytes{ base, "groups", group, @tagName(kind) };
    const start: usize = if (group.len == 0) 2 else 0;
    parts[start] = base;
    var dir = try openAbsolute(io, base, true);
    errdefer dir.close(io);
    for (parts[start + 1 ..]) |*name| {
        name.* = library.childName(io, a, dir, name.*) catch |err| switch (err) {
            error.FileNotFound => blk: {
                // Exclusive creation also rejects a DOS short-name alias
                // that wasn't visible under this spelling in the listing.
                try dir.createDir(io, name.*, .default_dir);
                break :blk name.*;
            },
            else => return err,
        };
        const next = try openComponent(io, dir, name.*, .{ .iterate = true });
        dir.close(io);
        dir = next;
    }
    return .{ .dir = dir, .path = try fs.join(a, parts[start..]) };
}

fn numbered(buf: *[255]u8, name: Bytes, number: usize) !Bytes {
    if (number == 1) return name;
    var suffix_buf: [24]u8 = undefined;
    const suffix = try std.fmt.bufPrint(&suffix_buf, " ({d})", .{number});
    var end = @min(name.len, buf.len - suffix.len);
    while (end < name.len and name[end] & 0xc0 == 0x80) end -= 1;
    return std.fmt.bufPrint(buf, "{s}{s}", .{ name[0..end], suffix });
}

const Operation = union(enum) {
    move: Entry,
    recycle: struct { path: Bytes, home: Bytes },
};

fn publish(io: Io, a: Allocator, held: Entry, inode: u64, op: Operation) !void {
    // This check is after capture: a replacement that won the race for the
    // original path is restored, never delivered to a trash service.
    try held.check(io, inode);
    switch (op) {
        .move => |dst| try held.parent.renamePreserve(held.name, dst.parent, dst.name, io),
        .recycle => |target| switch (builtin.os.tag) {
            .linux => try @import("trash_linux.zig").recycle(io, a, target.home, target.path, held.parent, held.name, inode),
            .windows => {
                const staged = try fs.join(a, &.{ fs.dirname(target.path).?, held.name });
                try @import("trash_windows.zig").recycle(io, a, staged, inode);
            },
            else => return error.TrashUnavailable,
        },
    }
}

extern "bcrypt" fn BCryptGenRandom(?*anyopaque, [*]u8, u32, u32) callconv(.winapi) i32;

fn transfer(io: Io, a: Allocator, src: Entry, inode: u64, op: Operation) !void {
    var nonce: [16]u8 = undefined;
    if (builtin.os.tag == .windows) {
        // Wine supports BCrypt even when Zig cannot open \Device\CNG.
        try io.checkCancel();
        const BCRYPT_USE_SYSTEM_PREFERRED_RNG = 0x00000002;
        if (BCryptGenRandom(null, &nonce, nonce.len, BCRYPT_USE_SYSTEM_PREFERRED_RNG) != 0)
            return error.EntropyUnavailable;
    } else {
        try io.randomSecure(&nonce);
    }
    const id = std.fmt.bytesToHex(nonce, .lower);
    const slot = ".yassp-hold-" ++ id;
    const windows_bin = builtin.os.tag == .windows and op == .recycle;
    const held: Entry = if (windows_bin) blk: {
        // Shell Restore always returns an item to its *captured* path.
        // Use a unique sibling so the result is still an installed package,
        // not a package nested under a now-absent temporary directory.
        const suffix = " (YASSP-" ++ id ++ ")";
        var end = @min(src.name.len, 255 - suffix.len);
        while (end < src.name.len and src.name[end] & 0xc0 == 0x80) end -= 1;
        break :blk .{ .parent = src.parent, .name = try a.print("{s}{s}", .{ src.name[0..end], suffix }) };
    } else blk: {
        const perms: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o700) else .default_dir;
        try src.parent.createDir(io, slot, perms);
        errdefer src.parent.deleteDir(io, slot) catch {};
        break :blk .{ .parent = try openComponent(io, src.parent, slot, .{}), .name = src.name };
    };
    defer if (!windows_bin) {
        held.parent.close(io);
        src.parent.deleteDir(io, slot) catch {}; // Empty staging directory only.
    };

    const previous = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(previous);
    try src.parent.renamePreserve(src.name, held.parent, held.name, io);
    publish(io, a, held, inode, op) catch |err| {
        // If another installation took the original name, keep both. The
        // captured tree remains intact in its slot for manual recovery.
        held.parent.renamePreserve(held.name, src.parent, src.name, io) catch return error.RollbackFailed;
        return err;
    };
}

/// Returns the new absolute path, including any collision suffix.
pub fn move(io: Io, a: Allocator, base: Bytes, kind: nar.Kind, path: Bytes, inode: u64, group: Bytes) !Bytes {
    if (!groupable(kind) or (group.len != 0 and !nar.component(group))) return error.UnsafePath;
    const src = try Entry.source(io, a, base, kind, path, inode);
    defer src.parent.close(io);
    const dst = try destination(io, a, base, kind, group);
    defer dst.dir.close(io);
    if (library.samePath(fs.dirname(path).?, dst.path)) return error.SameGroup;

    var buf: [255]u8 = undefined;
    var number: usize = 1;
    while (true) : (number += 1) {
        const name = try numbered(&buf, src.name, number);
        if (library.childName(io, a, dst.dir, name)) |_| {
            continue;
        } else |err| if (err != error.FileNotFound) return err;
        const result = try fs.join(a, &.{ dst.path, name });
        transfer(io, a, src, inode, .{ .move = .{ .parent = dst.dir, .name = name } }) catch |err| switch (err) {
            error.PathAlreadyExists => continue,
            else => return err,
        };
        return result;
    }
}

pub const Trash = struct {
    home: ?Bytes = null,

    pub fn put(self: Trash, io: Io, a: Allocator, base: Bytes, kind: nar.Kind, path: Bytes, inode: u64) !void {
        const src = try Entry.source(io, a, base, kind, path, inode);
        defer src.parent.close(io);
        const home = if (builtin.os.tag == .linux) self.home orelse try @import("trash_linux.zig").dataHome(a) else "";
        if (std.mem.eql(u8, home, path) or std.mem.startsWith(u8, home, path) and home[path.len] == fs.sep)
            return error.UnsafePath;
        try transfer(io, a, src, inode, .{ .recycle = .{ .path = path, .home = home } });
    }
};

pub fn readme(io: Io, a: Allocator, path: Bytes, filename: Bytes, encoding: Bytes) !Bytes {
    return readmeWithFallback(io, a, path, filename, encoding, .automatic);
}

pub fn readmeWithFallback(io: Io, a: Allocator, path: Bytes, filename: Bytes, encoding: Bytes, fallback: charset.Fallback) !Bytes {
    const entry = try Entry.resolve(io, a, path, try below(path, filename));
    defer entry.parent.close(io);
    const st = try entry.parent.statFile(io, entry.name, .{ .follow_symlinks = false });
    if (st.kind != .file or st.nlink != 1) return error.UnsafePath;
    const file = try entry.parent.openFile(io, entry.name, .{ .follow_symlinks = false });
    defer file.close(io);
    const opened = try file.stat(io);
    if (opened.kind != .file or opened.nlink != 1 or opened.inode != st.inode) return error.StaleEntry;
    if (opened.size > 4 * 1024 * 1024) return error.FileTooBig;
    const bytes = try a.alloc(u8, @intCast(opened.size));
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.EndOfStream;
    // RTF controls, hex escapes and binary lengths refer to the original
    // bytes. Only the text runs may be transcoded, not the container.
    const unmarked = std.mem.cutPrefix(u8, bytes, "\u{feff}") orelse bytes;
    const body = std.mem.trim(u8, unmarked, " \t\r\n");
    const text = if (std.ascii.endsWithIgnoreCase(filename, ".rtf") or std.ascii.startsWithIgnoreCase(body, "{\\rtf")) blk: {
        const label = if (encoding.len != 0) encoding else if (unmarked.len != bytes.len) "UTF-8" else fallback.label();
        break :blk try @import("rtf.zig").decode(a, body, label);
    } else if (encoding.len != 0)
        try fallback.labeled(a, unmarked, encoding)
    else
        try fallback.file(a, bytes);
    const plain = std.mem.cutPrefix(u8, text, "\u{feff}") orelse text;
    for (plain) |b| if (std.ascii.isControl(b) and b != '\n' and b != '\r' and b != '\t') return error.InvalidText;
    return plain;
}

test "Explorer restores an entry swapped between selection and atomic capture, without publishing it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "ghost/book");
    const root = try fs.join(a, &.{ base, "ghost", "book" });
    const inode = inodeOf(try tmp.dir.statFile(io, root, .{}));
    const src = try Entry.source(io, a, base, .ghost, root, inode);
    defer src.parent.close(io);
    try tmp.dir.renamePreserve("ghost/book", tmp.dir, "old", io);
    try tmp.dir.createDir(io, "ghost/book", .default_dir);
    const replacement = inodeOf(try tmp.dir.statFile(io, root, .{}));
    try testing.expectError(error.StaleEntry, transfer(io, a, src, inode, .{ .move = .{ .parent = tmp.dir, .name = "moved" } }));
    try testing.expectEqual(replacement, inodeOf(try tmp.dir.statFile(io, root, .{})));
    try testing.expectEqual(inode, inodeOf(try tmp.dir.statFile(io, "old", .{})));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "moved", .{}));
}

test "Explorer publishes original-path freedesktop metadata only to a safe temporary trash" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const home = try fs.join(a, &.{ base, "xdg" });
    try tmp.dir.createDirPath(io, "ghost/My #1%");
    const path = try fs.join(a, &.{ base, "ghost", "My #1%" });
    const inode = inodeOf(try tmp.dir.statFile(io, path, .{}));
    const src = try Entry.source(io, a, base, .ghost, path, inode);
    defer src.parent.close(io);
    try tmp.dir.createDirPath(io, "xdg");
    try tmp.dir.symLink(io, "..", "xdg/Trash", .{ .is_directory = true });
    const op: Operation = .{ .recycle = .{ .path = path, .home = home } };
    try testing.expectError(error.UnsafePath, transfer(io, a, src, inode, op));
    try testing.expectEqual(inode, inodeOf(try tmp.dir.statFile(io, path, .{})));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "files", .{}));
    try tmp.dir.deleteFile(io, "xdg/Trash");
    try transfer(io, a, src, inode, op);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, path, .{}));
    const files = try tmp.dir.openDir(io, "xdg/Trash/files", .{ .iterate = true });
    defer files.close(io);
    var it = files.iterate();
    const entry = (try it.next(io)).?;
    try testing.expectEqual(inode, inodeOf(try files.statFile(io, entry.name, .{})));
    const info = try a.print("xdg/Trash/info/{s}.trashinfo", .{entry.name});
    const text = try tmp.dir.readFileAlloc(io, info, a, .limited(8192));
    try testing.expect(std.mem.startsWith(u8, text, "[Trash Info]\nPath=/"));
    try testing.expect(std.mem.find(u8, text, "/ghost/My%20%231%25\nDeletionDate=") != null);
}

test "Explorer move rejects stale identities, wrong kinds and non-package descendants" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "ghost/sample/ghost/master");
    const root = try fs.join(a, &.{ base, "ghost", "sample" });
    const nested = try fs.join(a, &.{ root, "ghost", "master" });
    const inode = inodeOf(try tmp.dir.statFile(io, "ghost/sample", .{}));
    try testing.expectError(error.StaleEntry, move(io, a, base, .ghost, root, inode ^ 1, "new"));
    try testing.expectError(error.UnsafePath, move(io, a, base, .balloon, root, inode, "new"));
    try testing.expectError(error.UnsafePath, move(io, a, base, .ghost, nested, inodeOf(try tmp.dir.statFile(io, nested, .{})), "new"));
    for ([_]Bytes{ "..", "a/b", "C:alt", "a\\b", "NUL.txt", "dir.", "dir " }) |group|
        try testing.expectError(error.UnsafePath, move(io, a, base, .ghost, root, inode, group));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "groups", .{}));
    try testing.expectEqual(inode, inodeOf(try tmp.dir.statFile(io, "ghost/sample", .{})));
}

test "Explorer creates a new group and rejects a replaced shell before recycling" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "ghost/book/shell/extra");
    const root = try fs.join(a, &.{ base, "ghost", "book" });
    const inode = inodeOf(try tmp.dir.statFile(io, root, .{}));
    const moved = try move(io, a, base, .ghost, root, inode, "Shelf");
    try testing.expectEqualStrings(try fs.join(a, &.{ base, "groups", "Shelf", "ghost", "book" }), moved);
    const shell = try fs.join(a, &.{ moved, "shell", "extra" });
    const original = inodeOf(try tmp.dir.statFile(io, shell, .{}));
    const dir = "groups/Shelf/ghost/book/shell/";
    try tmp.dir.renamePreserve(dir ++ "extra", tmp.dir, dir ++ "old", io);
    try tmp.dir.createDir(io, dir ++ "extra", .default_dir);
    try testing.expectError(error.StaleEntry, (Trash{}).put(io, a, base, .shell, shell, original));
    try testing.expect(inodeOf(try tmp.dir.statFile(io, shell, .{})) != original);
}

test "Explorer move keeps a folded collision intact, preserves disk spelling and returns to default" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "Balloon/風");
    try tmp.dir.createDirPath(io, "Groups/Summer/BALLOON/風");
    const root = try fs.join(a, &.{ base, "Balloon", "風" });
    const old = (try tmp.dir.statFile(io, "Groups/Summer/BALLOON/風", .{})).inode;
    const inode = inodeOf(try tmp.dir.statFile(io, root, .{}));
    const moved = try move(io, a, base, .balloon, root, inode, "Summer");
    try testing.expectEqualStrings(try fs.join(a, &.{ base, "Groups", "Summer", "BALLOON" }), fs.dirname(moved).?);
    try testing.expectEqual(old, (try tmp.dir.statFile(io, "Groups/Summer/BALLOON/風", .{})).inode);
    try testing.expectEqual(inode, inodeOf(try tmp.dir.statFile(io, moved, .{})));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, root, .{}));
    const restored = try move(io, a, base, .balloon, moved, inode, "");
    try testing.expectEqualStrings(try fs.join(a, &.{ base, "Balloon", fs.basename(moved) }), restored);
    try testing.expectEqual(inode, inodeOf(try tmp.dir.statFile(io, restored, .{})));
}

test "Explorer move refuses ambiguous source names and avoids case-only destination collisions" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "plugin/Δ");
    try tmp.dir.createDirPath(io, "plugin/δ");
    const root = try fs.join(a, &.{ base, "plugin", "Δ" });
    const inode = inodeOf(try tmp.dir.statFile(io, root, .{}));
    try testing.expectError(error.AmbiguousPath, move(io, a, base, .plugin, root, inode, "New"));
    try tmp.dir.renamePreserve("plugin/δ", tmp.dir, "plugin/Extra", io);
    try tmp.dir.createDirPath(io, "groups/New/plugin/δ");
    const moved = try move(io, a, base, .plugin, root, inode, "New");
    try testing.expect(!std.mem.eql(u8, "Δ", fs.basename(moved)));
    try testing.expectEqual(inode, inodeOf(try tmp.dir.statFile(io, moved, .{})));
}

test "Explorer rejects linked groups, linked package contents and linked README parents" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "headline/feed/docs");
    try tmp.dir.createDirPath(io, "elsewhere");
    try tmp.dir.writeFile(io, .{ .sub_path = "elsewhere/readme.txt", .data = "private" });
    try tmp.dir.symLink(io, "elsewhere", "groups", .{ .is_directory = true });
    const root = try fs.join(a, &.{ base, "headline", "feed" });
    const inode = inodeOf(try tmp.dir.statFile(io, root, .{}));
    try testing.expectError(error.UnsafePath, move(io, a, base, .headline, root, inode, "New"));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "elsewhere/New", .{}));
    try tmp.dir.symLink(io, "../../../elsewhere", "headline/feed/docs/link", .{ .is_directory = true });
    const linked = try fs.join(a, &.{ root, "docs", "link", "readme.txt" });
    try testing.expectError(error.UnsafePath, readme(io, a, root, linked, ""));
    try tmp.dir.deleteFile(io, "groups");
    try testing.expectError(error.UnsafePath, move(io, a, base, .headline, root, inode, "New"));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "groups", .{}));
}

test "Balloon README fallback respects valid declarations and recovers from mismatches" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const file = try fs.join(a, &.{ root, "README.txt" });
    try tmp.dir.writeFile(io, .{ .sub_path = "README.txt", .data = "\xd6\xd0" });
    try testing.expectEqualStrings("中", try readmeWithFallback(io, a, root, file, "", .gbk));
    try testing.expectEqualStrings("ﾖﾐ", try readmeWithFallback(io, a, root, file, "CP932", .gbk));
    try tmp.dir.writeFile(io, .{ .sub_path = "README.txt", .data = "charset,GBK\n\xd6\xd0" });
    try testing.expectEqualStrings("charset,GBK\n中", try readmeWithFallback(io, a, root, file, "", .shift_jis));
    try tmp.dir.writeFile(io, .{ .sub_path = "README.txt", .data = "\u{feff}±" });
    try testing.expectEqualStrings("±", try readmeWithFallback(io, a, root, file, "", .shift_jis));
    try tmp.dir.writeFile(io, .{ .sub_path = "README.txt", .data = "微笑" });
    try testing.expectEqualStrings("微笑", try readmeWithFallback(io, a, root, file, "Shift_JIS", .gbk));
}

test "Explorer README decodes declared and legacy text but rejects binary and traversal" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "pack/docs");
    const root = try fs.join(a, &.{ base, "pack" });
    const file = try fs.join(a, &.{ root, "docs", "readme.txt" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/docs/readme.txt", .data = "\x82\xa0" });
    try testing.expectEqualStrings("あ", try readme(io, a, root, file, ""));
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/docs/readme.txt", .data = "\xd6\xd0" });
    try testing.expectEqualStrings("中", try readme(io, a, root, file, "GBK"));
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/docs/readme.txt", .data = "first\x00second" });
    try testing.expectError(error.InvalidText, readme(io, a, root, file, "UTF-8"));
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/docs/readme.txt", .data = "\u{feff}{\\rtf1\\ansi text}" });
    try testing.expectEqualStrings("text", try readme(io, a, root, file, "UTF-8"));
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/docs/readme.txt", .data = "{\\rtf1 before\\u0?after}" });
    try testing.expectError(error.InvalidText, readme(io, a, root, file, ""));
    const rich = try fs.join(a, &.{ root, "docs", "readme.rtf" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/docs/readme.rtf", .data = "not rich text" });
    try testing.expectError(error.UnsupportedFormat, readme(io, a, root, rich, ""));
    try testing.expectError(error.UnsafePath, readme(io, a, root, try fs.join(a, &.{ root, "..", "secret" }), ""));
    try testing.expectError(error.UnsafePath, readme(io, a, root, try fs.join(a, &.{ base, "pack2", "secret" }), ""));
}
