//! Runtime ZIP operations are capabilities relative to this Ghost's data
//! directory, not installation requests. Never merge or replace an output.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const Io = std.Io;
const Dir = Io.Dir;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const component = @import("types.zig").component;
const reader = @import("archive.zig");
const Writer = @import("../explorer/publish/archive.zig");
const fold = @import("../filename.zig").fold;
const Limits = reader.Runtime;
const Stats = reader.Stats;
const private_dir: Dir.Permissions = if (windows) .default_dir else .fromMode(0o700);

fn relative(a: Allocator, master: Bytes, path: Bytes, directory: bool) !Bytes {
    if (path.len == 0 or path.len > 4096) return error.UnsafePath;
    const normalized = try a.dupe(u8, path);
    std.mem.replaceScalar(u8, normalized, '\\', '/');
    var name: Bytes = normalized;
    if (std.fs.path.isAbsolute(name)) {
        const base = try a.dupe(u8, master);
        std.mem.replaceScalar(u8, base, '\\', '/');
        if (name.len <= base.len or name[base.len] != '/' or !std.mem.startsWith(u8, name, base)) return error.UnsafePath;
        name = name[base.len + 1 ..];
    }
    name = std.mem.cutPrefix(u8, name, "./") orelse name;
    name = std.mem.cutPrefix(u8, name, "data/") orelse return error.UnsafePath;
    if (directory) name = std.mem.trimEnd(u8, name, "/");
    var parts = std.mem.splitScalar(u8, name, '/');
    var depth: usize = 0;
    while (parts.next()) |part| {
        depth += 1;
        if (depth > 64 or !component(part) or std.ascii.startsWithIgnoreCase(part, ".yassp-")) return error.UnsafePath;
    }
    return name;
}

const child = reader.openChild;

fn input(io: Io, parent: Dir, name: Bytes) !Io.File {
    const stat = try parent.statFile(io, name, .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.nlink != 1 or (windows and @backingInt(stat.permissions) & 0x400 != 0)) return error.UnsafePath;
    const file = try parent.openFile(io, name, .{ .follow_symlinks = false });
    errdefer file.close(io);
    const after = try file.stat(io);
    if (after.kind != .file or after.nlink != 1 or after.inode != stat.inode) return error.UnsafePath;
    return file;
}

fn dataDir(io: Io, root: Bytes, master: Bytes) !Dir {
    if (!std.fs.path.isAbsolute(root) or !std.fs.path.isAbsolute(master)) return error.UnsafePath;
    const ghost = std.fs.path.dirname(master) orelse return error.UnsafePath;
    if (!std.mem.eql(u8, root, std.fs.path.dirname(ghost) orelse return error.UnsafePath) or
        !std.ascii.eqlIgnoreCase(std.fs.path.basename(ghost), "ghost") or
        !std.ascii.eqlIgnoreCase(std.fs.path.basename(master), "master")) return error.UnsafePath;
    const base = try Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
    defer base.close(io);
    const g = try child(io, base, std.fs.path.basename(ghost), false);
    defer g.close(io);
    const m = try child(io, g, std.fs.path.basename(master), false);
    defer m.close(io);
    return child(io, m, "data", false);
}

const Target = struct {
    dir: Dir,
    name: Bytes,
    remaining: Bytes,

    fn staged(io: Io, work: Dir, remaining: Bytes) !Target {
        var dir = try work.openDir(io, ".", .{});
        errdefer dir.close(io);
        var name: Bytes = "result";
        var parts = std.mem.tokenizeScalar(u8, remaining, '/');
        while (parts.next()) |part| {
            try dir.createDir(io, name, private_dir);
            const next = try child(io, dir, name, false);
            dir.close(io);
            dir = next;
            name = part;
        }
        return .{ .dir = dir, .name = name, .remaining = "" };
    }

    // Stop at the first missing component for outputs, so newly created
    // ancestors are also part of the single no-replace publish operation.
    fn resolve(io: Io, data: Dir, path: Bytes, output: bool) !Target {
        var dir = try data.openDir(io, ".", .{});
        errdefer dir.close(io);
        var parts = std.mem.splitScalar(u8, path, '/');
        while (parts.next()) |part| {
            const rest = parts.rest();
            if (rest.len == 0) return .{ .dir = dir, .name = part, .remaining = "" };
            const next = child(io, dir, part, false) catch |err| {
                if (output and err == error.FileNotFound) return .{ .dir = dir, .name = part, .remaining = rest };
                return err;
            };
            dir.close(io);
            dir = next;
        }
        unreachable;
    }
};

const Pack = struct {
    io: Io,
    gpa: Allocator,
    zip: Writer,
    password: Bytes,
    cancel: *const Io.Event,
    nodes: usize = 0,
    stats: Stats = .{},
    scratch: [32 * 1024]u8 = undefined,

    fn scan(self: *Pack, dir: Dir, prefix: Bytes, depth: usize) !void {
        if (depth > 64) return error.ZipTooLarge;
        const a = self.zip.a;
        var names: std.StringHashMapUnmanaged(void) = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (self.cancel.isSet()) return error.Canceled;
            self.nodes += 1;
            if (self.nodes > Limits.entry_limit) return error.ZipTooLarge;
            const name = entry.name;
            if (!component(name) or std.ascii.startsWithIgnoreCase(name, ".yassp-")) return error.UnsafePath;
            var buf: [255]u16 = undefined;
            const folded = std.mem.sliceAsBytes(try fold(name, &buf));
            const slot = try names.getOrPut(a, folded);
            if (slot.found_existing) return error.ZipPathCollision;
            slot.key_ptr.* = try a.dupe(u8, folded);
            const path = if (prefix.len == 0) try a.dupe(u8, name) else try std.fmt.allocPrint(a, "{s}/{s}", .{ prefix, name });
            if (path.len > 4096) return error.ZipTooLarge;
            if (entry.kind == .directory) {
                const sub = try child(self.io, dir, name, true);
                defer sub.close(self.io);
                try self.scan(sub, path, depth + 1);
            } else {
                try self.add(dir, name, path);
            }
        }
    }

    fn add(self: *Pack, dir: Dir, name: Bytes, path: Bytes) !void {
        const file = try input(self.io, dir, name);
        defer file.close(self.io);
        const stat = try file.stat(self.io);
        if (stat.size > Limits.file_limit or stat.size > Limits.total_limit - self.stats.bytes) return error.ZipTooLarge;
        if (self.password.len != 0) {
            const data = try self.gpa.alloc(u8, @intCast(stat.size));
            defer self.gpa.free(data);
            defer std.crypto.secureZero(u8, data);
            if (try file.readPositionalAll(self.io, data, 0) != data.len) return error.SourceChanged;
            try self.zip.addEncrypted(self.io, path, data, self.password);
        } else {
            try self.zip.begin(path, stat.size, false);
            var pos: u64 = 0;
            while (pos < stat.size) {
                if (self.cancel.isSet()) return error.Canceled;
                const chunk = self.scratch[0..@min(self.scratch.len, stat.size - pos)];
                if (try file.readPositionalAll(self.io, chunk, pos) != chunk.len) return error.SourceChanged;
                try self.zip.write(chunk);
                pos += chunk.len;
            }
            try self.zip.end();
        }
        const after = try file.stat(self.io);
        if (after.size != stat.size or after.mtime.nanoseconds != stat.mtime.nanoseconds or after.nlink != 1) return error.SourceChanged;
        if (self.zip.size > Limits.archive_limit) return error.ZipTooLarge;
        self.stats.bytes += stat.size;
        self.stats.files += 1;
    }
};

fn cleanup(io: Io, parent: Dir, stage: Bytes, work: Dir) !void {
    const stat = try parent.statFile(io, stage, .{ .follow_symlinks = false });
    if (stat.kind != .directory or stat.inode != (try work.stat(io)).inode) return error.SourceChanged;
    try parent.deleteTree(io, stage);
}

pub fn execute(io: Io, gpa: Allocator, root: Bytes, master: Bytes, r: @import("../session/script_archive.zig").Request, cancel: *const Io.Event) !Stats {
    if (cancel.isSet()) return error.Canceled;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const zip = try relative(a, master, r.zip, false);
    const dir = try relative(a, master, r.dir, true);
    if (std.ascii.eqlIgnoreCase(zip, dir) or (zip.len > dir.len and zip[dir.len] == '/' and std.ascii.startsWithIgnoreCase(zip, dir))) return error.UnsafePath;
    const packing = r.kind == .compress;
    const missing = if (packing) error.DirectoryNotFound else error.FileNotFound;
    const data = dataDir(io, root, master) catch |err| return if (err == error.FileNotFound) missing else err;
    defer data.close(io);
    const source = Target.resolve(io, data, if (packing) dir else zip, false) catch |err| return if (err == error.FileNotFound) missing else err;
    defer source.dir.close(io);
    const dest = try Target.resolve(io, data, if (packing) zip else dir, true);
    defer dest.dir.close(io);
    var random: [16]u8 = undefined;
    io.random(&random);
    const stage = ".yassp-archive-".* ++ std.fmt.bytesToHex(random, .lower);
    try dest.dir.createDir(io, &stage, private_dir);
    const work = child(io, dest.dir, &stage, false) catch |err| {
        dest.dir.deleteDir(io, &stage) catch {};
        return err;
    };
    defer work.close(io);
    defer cleanup(io, dest.dir, &stage, work) catch |err| std.log.warn("archive cleanup: {t}", .{err});
    const output = try Target.staged(io, work, dest.remaining);
    defer output.dir.close(io);
    const stats = if (packing) blk: {
        const folder = child(io, source.dir, source.name, true) catch |err| return if (err == error.FileNotFound) error.DirectoryNotFound else err;
        defer folder.close(io);
        const file = try output.dir.createFile(io, output.name, .{ .exclusive = true, .permissions = if (windows) .default_file else .fromMode(0o600) });
        defer file.close(io);
        var buf: [16384]u8 = undefined;
        var pack: Pack = .{ .io = io, .gpa = gpa, .zip = .{ .writer = file.writer(io, &buf), .a = a }, .password = r.password, .cancel = cancel };
        try pack.scan(folder, "", 1);
        try pack.zip.finish();
        pack.stats.archive = pack.zip.size;
        break :blk pack.stats;
    } else blk: {
        const file = try input(io, source.dir, source.name);
        defer file.close(io);
        try output.dir.createDir(io, output.name, private_dir);
        const folder = try child(io, output.dir, output.name, false);
        defer folder.close(io);
        break :blk try reader.extractOpened(io, gpa, file, folder, .{ .password = r.password, .cancel = cancel });
    };
    if (cancel.isSet()) return error.Canceled;
    try work.renamePreserve("result", dest.dir, dest.name, io);
    return stats;
}
