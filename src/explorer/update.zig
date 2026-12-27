//! Explicit, offline-package-only updates. Network input never supplies a
//! destination root. Check and apply use the same comparison and delete plan.
const std = @import("std");
const nar = @import("../nar/types.zig");
const commit = @import("../nar/commit.zig");
const updates = @import("../updates.zig");
const charset = @import("../charset.zig");
const library = @import("../library.zig");
const policy = @import("policy.zig");
const http = @import("http.zig");
const tree = @import("update/tree.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Bytes = nar.Bytes;
const Record = updates.Record;
const Md5 = std.crypto.hash.Md5;
const gpa = if (@import("builtin").is_test) std.testing.allocator else std.heap.smp_allocator;
const max_manifest = 8 << 20;
const max_payload = 64 << 20;
const max_download = 256 << 20;
const max_records = 65536;

const Format = enum {
    dau,
    txt,

    fn name(format: Format) Bytes {
        return if (format == .dau) "updates2.dau" else "updates.txt";
    }

    fn parse(format: Format, a: Allocator, data: Bytes) ![]const Record {
        if (std.mem.countScalar(u8, data, '\n') > max_records) return error.TooManyFiles;
        const records = switch (format) {
            .dau => try updates.parseDau(a, data),
            .txt => try updates.parseTxt(a, data),
        };
        if (records.len > max_records) return error.TooManyFiles;
        return records;
    }
};

const Manifest = struct {
    format: Format,
    data: Bytes,

    fn get(io: Io, a: Allocator, prefix: Bytes) !Manifest {
        const dau = try std.mem.concat(a, u8, &.{ prefix, "updates2.dau" });
        const data = http.get(io, a, dau, max_manifest) catch |err| switch (err) {
            error.NotFound => {
                const txt = try std.mem.concat(a, u8, &.{ prefix, "updates.txt" });
                return .{ .format = .txt, .data = try http.get(io, a, txt, max_manifest) };
            },
            else => return err,
        };
        return .{ .format = .dau, .data = data };
    }
};

fn hashMatches(record: *const Record, digest: [16]u8) bool {
    return std.ascii.eqlIgnoreCase(record.md5, &std.fmt.bytesToHex(digest, .lower));
}

fn matches(io: Io, dir: Dir, record: *const Record) !bool {
    const file = try tree.openRegular(io, dir, record.path);
    defer file.close(io);
    const size = (try file.stat(io)).size;
    if (size > max_payload or (record.size != null and record.size.? != size)) return false;
    var hash = Md5.init(.{});
    var buf: [32 * 1024]u8 = undefined;
    var offset: u64 = 0;
    while (offset < size) {
        const chunk = buf[0..@min(buf.len, size - offset)];
        if (try file.readPositionalAll(io, chunk, offset) != chunk.len) return error.InstallConflict;
        hash.update(chunk);
        offset += chunk.len;
    }
    return hashMatches(record, hash.finalResult());
}

fn readLocal(io: Io, a: Allocator, dir: Dir, path: Bytes, limit: usize) !Bytes {
    const file = try tree.openRegular(io, dir, path);
    defer file.close(io);
    const size = (try file.stat(io)).size;
    if (size > limit) return error.FileTooBig;
    const bytes = try a.alloc(u8, @intCast(size));
    if (try file.readPositionalAll(io, bytes, 0) != size) return error.InstallConflict;
    return bytes;
}

fn markDeleted(a: Allocator, files: *tree.Inventory, data: Bytes) !void {
    var lines = std.mem.tokenizeAny(u8, try charset.text(a, data), "\r\n");
    while (lines.next()) |line| {
        if (std.ascii.startsWithIgnoreCase(line, "charset,")) continue;
        const path = try a.dupe(u8, line);
        std.mem.replaceScalar(u8, path, '\\', '/');
        const folder = path[path.len - 1] == '/';
        try files.mark(if (folder) path[0 .. path.len - 1] else path, folder);
    }
}

const Download = struct { record: *const Record, data: ?Bytes = null };

const Changes = struct {
    allocator: Allocator,
    kind: nar.Kind,
    superseded: ?Format = null,
    downloads: std.ArrayList(Download) = .empty,
    removals: std.ArrayList(*const Record) = .empty,
    remaining: usize = max_download,

    fn fetch(changes: *Changes, io: Io, a: Allocator, prefix: Bytes, record: *const Record, limit: usize) !Bytes {
        const url = try a.print("{s}{f}", .{ prefix, std.fmt.alt(record.url_path, .formatPath) });
        const body = try http.get(io, a, url, @min(limit, changes.remaining));
        if (record.size) |size| if (body.len != size) return error.SizeMismatch;
        if (!hashMatches(record, Md5.hashResult(body))) return error.HashMismatch;
        changes.remaining -= body.len;
        return body;
    }

    fn plan(changes: *Changes, io: Io, a: Allocator, root: Dir, prefix: Bytes, manifest: Manifest, files: *tree.Inventory) !void {
        const records = try manifest.format.parse(a, manifest.data);
        if (records.len == 0) return error.InvalidManifest;
        for ([_]Format{ .dau, .txt }) |format| {
            const node = try files.find(format.name()) orelse continue;
            if (node.directory) return error.UnsafePath;
            if (format != manifest.format) changes.superseded = format;
        }
        var list_budget: usize = policy.max_delete_bytes;
        var declared: u64 = 0;
        for (records) |*record| {
            if ((record.size orelse 0) > max_payload) return error.FileTooBig;
            const present = try files.incoming(record.path);
            const changed = !present or !try matches(io, root, record);
            var list: ?Bytes = null;
            if (policy.isDeletionList(record.path)) {
                if ((record.size orelse 0) > list_budget) return error.FileTooBig;
                // Only hashed, manifest-listed control files are authoritative.
                // A check may need their contents, but never fetches payloads.
                const data = if (changed)
                    try changes.fetch(io, a, prefix, record, list_budget)
                else
                    try readLocal(io, a, root, record.path, list_budget);
                if (!changed and !hashMatches(record, Md5.hashResult(data))) return error.InstallConflict;
                list_budget -= data.len;
                try markDeleted(a, files, data);
                list = data;
            }
            if (!changed) continue;
            declared += record.size orelse 0;
            if (declared > max_download) return error.FileTooBig;
            try changes.downloads.append(a, .{ .record = record, .data = list });
        }
        if (list_budget == policy.max_delete_bytes) return;
        // A delete directive is not evidence of ownership. Only a prior local
        // inventory AND an unchanged digest authorize removing an old file.
        for ([_]Format{ .dau, .txt }) |format| {
            const old = try files.find(format.name()) orelse continue;
            const bytes = try readLocal(io, a, root, old.path, max_manifest);
            for (try format.parse(a, bytes)) |*record| {
                if (try files.obsolete(record.path) and try matches(io, root, record))
                    try changes.removals.append(a, record);
            }
            break;
        }
    }

    /// Called by the NAR transaction after copying retained files. Reconfirm
    /// ownership on that private copy, not a potentially stale live pathname.
    pub fn finish(changes: *const Changes, io: Io, merged: Dir) !void {
        for (changes.removals.items) |record| {
            if (!try matches(io, merged, record)) return error.InstallConflict;
            try merged.deleteFile(io, record.path);
        }
        // Keep exactly one ownership inventory across format switches. Neither
        // descriptor validation failure nor a failed swap changes the live one.
        if (changes.superseded) |format| try merged.deleteFile(io, format.name());
        try library.validatePackage(io, changes.allocator, merged, changes.kind);
    }
};

fn stage(io: Io, dir: Dir, path: Bytes, data: Bytes) !void {
    if (std.fs.path.dirnamePosix(path)) |parent| try dir.createDirPath(io, parent);
    try dir.writeFile(io, .{ .sub_path = path, .data = data, .flags = .{ .exclusive = true } });
}

fn publish(io: Io, a: Allocator, base: Bytes, dest: Bytes, inode: Io.File.INode, kind: nar.Kind, prefix: Bytes, manifest: Manifest, changes: *Changes) !void {
    const home = try Dir.openDirAbsolute(io, base, .{ .follow_symlinks = false });
    defer home.close(io);
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const name = ".yassp-stage-".* ++ std.fmt.bytesToHex(nonce, .lower);
    const private: Dir.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o700) else .default_dir;
    try home.createDir(io, &name, private);
    var recover = false;
    defer if (!recover) home.deleteTree(io, &name) catch |err| std.log.warn("cleaning {s}: {t}", .{ name, err });
    const work = try std.fs.path.join(a, &.{ base, &name, "work" });
    const payload = try std.fs.path.join(a, &.{ base, &name, "payload" });
    try Dir.createDirAbsolute(io, work, private);
    try Dir.createDirAbsolute(io, payload, private);
    {
        const dir = try Dir.openDirAbsolute(io, payload, .{ .follow_symlinks = false });
        defer dir.close(io);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        for (changes.downloads.items) |job| {
            defer _ = scratch.reset(.free_all);
            const bytes = job.data orelse try changes.fetch(io, scratch.allocator(), prefix, job.record, max_payload);
            try stage(io, dir, job.record.path, bytes);
        }
        try stage(io, dir, manifest.format.name(), manifest.data);
    }
    // Network operations may have yielded for a long time. Revalidate all
    // spelling and identity constraints before handing off to the swap.
    const current = try tree.openRoot(io, a, base, dest, inode);
    current.close(io);
    const target: nar.Target = .{
        .dest = dest,
        .exists = true,
        .item = .{ .kind = kind, .name = std.fs.path.basenamePosix(dest), .source = payload },
    };
    commit.applyUpdate(io, gpa, base, work, target, inode, changes) catch |err| {
        if (err == error.RollbackFailed) {
            recover = true;
            std.log.err("retaining update recovery files at {s}", .{work});
        }
        return err;
    };
}

pub fn run(io: Io, a: Allocator, base: Bytes, root: Bytes, inode: Io.File.INode, kind: @import("../nar/types.zig").Kind, url: Bytes, check_only: bool) !usize {
    const dest = try tree.destination(a, base, root, kind);
    if (std.mem.findAny(u8, url, "?#") != null) return error.InvalidUrl;
    const prefix = if (std.mem.endsWith(u8, url, "/")) url else try std.mem.concat(a, u8, &.{ url, "/" });
    var changes: Changes = .{ .allocator = a, .kind = kind };
    const manifest = blk: {
        const dir = try tree.openRoot(io, a, base, dest, inode);
        defer dir.close(io);
        var files: tree.Inventory = .{ .a = a };
        try files.scan(io, dir, "", 0);
        const remote = try Manifest.get(io, a, prefix);
        try changes.plan(io, a, dir, prefix, remote, &files);
        break :blk remote;
    };
    const count = changes.downloads.items.len + changes.removals.items.len;
    if (check_only or count == 0) {
        const current = try tree.openRoot(io, a, base, dest, inode);
        current.close(io);
    } else try publish(io, a, base, dest, inode, kind, prefix, manifest, &changes);
    return count;
}

test {
    _ = @import("update/test.zig");
}
