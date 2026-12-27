//! Inventory both trees under Windows ordinal filename rules. Keep the exact
//! spelling, including every ancestor, for all open and publication operations.
const std = @import("std");
const nar = @import("../../nar/types.zig");
const policy = @import("../policy.zig");
const library = @import("../../library.zig");
const fold = @import("../../filename.zig").fold;
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Bytes = nar.Bytes;
const eql = std.ascii.eqlIgnoreCase;
const listing: Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
const max_path = 4096;

pub fn destination(a: Allocator, base: Bytes, root: Bytes, kind: nar.Kind) !Bytes {
    if (!std.fs.path.isAbsolute(base) or !std.mem.startsWith(u8, root, base)) return error.UnsafePath;
    const suffix = root[base.len..];
    const sep = std.fs.path.sep_str;
    const relative = if (std.mem.endsWith(u8, base, sep)) suffix else std.mem.cutPrefix(u8, suffix, sep) orelse return error.UnsafePath;
    var names: [6]Bytes = undefined;
    var count: usize = 0;
    var it = std.mem.splitScalar(u8, relative, std.fs.path.sep);
    while (it.next()) |part| {
        if (!nar.component(part) or part[0] == '.' or count == names.len) return error.UnsafePath;
        names[count] = part;
        count += 1;
    }
    const grouped = count >= 4 and eql(names[0], "groups");
    const parts = names[@as(usize, if (grouped) 2 else 0)..count];
    const valid = switch (kind) {
        .ghost, .balloon, .plugin, .headline => parts.len == 2 and eql(parts[0], @tagName(kind)),
        .shell => parts.len == 4 and eql(parts[0], "ghost") and eql(parts[2], "shell"),
        .language => !grouped and parts.len == 3 and eql(parts[0], "data") and eql(parts[1], "language"),
        .calendar_skin, .calendar_plugin => !grouped and parts.len == 3 and eql(parts[0], "calendar") and
            eql(parts[1], if (kind == .calendar_skin) "skin" else "plugin"),
        .supplement => false,
    };
    if (!valid) return error.UnsafePath;
    return std.mem.join(a, "/", names[0..count]);
}

pub fn openRoot(io: Io, a: Allocator, base: Bytes, dest: Bytes, inode: Io.File.INode) !Dir {
    var dir = try Dir.openDirAbsolute(io, base, listing);
    errdefer dir.close(io);
    var parts = std.mem.splitScalar(u8, dest, '/');
    while (parts.next()) |part| {
        const name = try library.childName(io, a, dir, part);
        if (!std.mem.eql(u8, part, name)) return error.UnsafePath;
        const child = try dir.openDir(io, name, listing);
        dir.close(io);
        dir = child;
    }
    if ((try dir.stat(io)).inode != inode) return error.InstallConflict;
    return dir;
}

pub fn openRegular(io: Io, root: Dir, path: Bytes) !Io.File {
    var parent: ?Dir = null;
    defer if (parent) |d| d.close(io);
    var parts = std.mem.splitScalar(u8, path, '/');
    var name = parts.first();
    while (parts.next()) |next| {
        const child = try (parent orelse root).openDir(io, name, .{ .follow_symlinks = false });
        if (parent) |d| d.close(io);
        parent = child;
        name = next;
    }
    const dir = parent orelse root;
    const before = try dir.statFile(io, name, .{ .follow_symlinks = false });
    if (before.kind != .file or before.nlink != 1) return error.UnsafePath;
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false });
    errdefer file.close(io);
    const st = try file.stat(io);
    if (st.kind != .file or st.nlink != 1 or st.inode != before.inode) return error.InstallConflict;
    return file;
}

/// Invalid paths are errors even in deletion lists; private paths are never
/// touched, even when a previously installed manifest advertises them.
pub fn protected(path: Bytes) !bool {
    if (path.len > max_path) return error.NameTooLong;
    var denied = false;
    var parts = std.mem.splitScalar(u8, path, '/');
    var depth: usize = 0;
    while (parts.next()) |part| {
        depth += 1;
        if (!nar.component(part) or depth > 64) return error.UnsafePath;
        if (@import("builtin").os.tag == .windows) {
            if (std.mem.findScalarLast(u8, part, '~')) |i| {
                if (i + 1 < part.len and std.ascii.isDigit(part[i + 1])) return error.UnsafePath;
            }
        }
        denied = denied or policy.private(part) or eql(part, "updates.txt") or eql(part, "updates2.dau");
    }
    return denied;
}

const Node = struct {
    path: Bytes,
    directory: bool,
    present: bool = false,
    remote: bool = false,
    removed: bool = false,
    listed: bool = false,
};

pub const Inventory = struct {
    a: Allocator,
    nodes: std.StringHashMapUnmanaged(Node) = .empty,
    name_budget: usize = 16 << 20,
    size_budget: u64 = 2 << 30,

    fn register(self: *Inventory, path: Bytes, directory: bool) !*Node {
        var buf: [max_path]u16 = undefined;
        const key = std.mem.sliceAsBytes(try fold(path, &buf));
        const entry = try self.nodes.getOrPut(self.a, key);
        if (!entry.found_existing) {
            if (self.nodes.count() > 131072 or path.len > self.name_budget) return error.TooManyFiles;
            self.name_budget -= path.len;
            entry.key_ptr.* = try self.a.dupe(u8, key);
            entry.value_ptr.* = .{ .path = path, .directory = directory };
        } else if (entry.value_ptr.directory != directory or !std.mem.eql(u8, entry.value_ptr.path, path)) return error.UnsafePath;
        return entry.value_ptr;
    }

    pub fn find(self: *const Inventory, path: Bytes) !?*Node {
        var buf: [max_path]u16 = undefined;
        const key = std.mem.sliceAsBytes(try fold(path, &buf));
        const node = self.nodes.getPtr(key) orelse return null;
        if (!std.mem.eql(u8, node.path, path)) return error.UnsafePath;
        return node;
    }

    pub fn scan(self: *Inventory, io: Io, dir: Dir, prefix: Bytes, depth: usize) !void {
        var it = dir.iterate();
        while (try it.next(io)) |entry| {
            if (!nar.component(entry.name) or depth >= 64) return error.UnsafePath;
            const st = try dir.statFile(io, entry.name, .{ .follow_symlinks = false });
            if (st.kind != .directory and (st.kind != .file or st.nlink != 1)) return error.UnsafePath;
            const path = if (prefix.len == 0) try self.a.dupe(u8, entry.name) else try std.mem.join(self.a, "/", &.{ prefix, entry.name });
            const node = try self.register(path, st.kind == .directory);
            if (node.present) return error.UnsafePath;
            node.present = true;
            if (st.kind == .directory) {
                const child = try dir.openDir(io, entry.name, listing);
                defer child.close(io);
                try self.scan(io, child, path, depth + 1);
            } else {
                if (st.size > self.size_budget) return error.FileTooBig;
                self.size_budget -= st.size;
            }
        }
    }

    pub fn incoming(self: *Inventory, path: Bytes) !bool {
        if (try protected(path)) return error.UnsafePath;
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |_| {
            const end = parts.index orelse break;
            _ = try self.register(path[0 .. end - 1], true);
        }
        const node = try self.register(path, false);
        if (node.remote) return error.UnsafePath;
        node.remote = true;
        return node.present;
    }

    pub fn mark(self: *Inventory, path: Bytes, directory: bool) !void {
        if (try protected(path)) return;
        const node = try self.find(path) orelse return;
        if (node.directory != directory) return error.UnsafePath;
        node.removed = true;
    }

    pub fn obsolete(self: *const Inventory, path: Bytes) !bool {
        if (try protected(path)) return false;
        const name = std.fs.path.basenamePosix(path);
        if (eql(name, "descript.txt") or eql(name, "install.txt")) return false;
        const node = try self.find(path) orelse return false;
        if (!node.present or node.directory or node.remote) return false;
        if (node.listed) return error.UnsafePath;
        node.listed = true;
        var part = node;
        while (!part.removed) {
            const parent = std.fs.path.dirnamePosix(part.path) orelse return false;
            part = (try self.find(parent)).?;
        }
        return true;
    }
};
