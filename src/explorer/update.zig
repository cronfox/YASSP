//! Explicit, offline-package-only updates. Network input never supplies a
//! destination root. Check and apply use the same comparison and delete plan.
const std = @import("std");
const nar = @import("../nar/types.zig");
const commit = @import("../nar/commit.zig");
const updates = @import("../library/updates.zig");
const charset = @import("../charset.zig");
const library = @import("../library.zig");
const policy = @import("policy.zig");
const http = @import("http.zig");
const tree = @import("update/tree.zig");
const Progress = @import("update/events.zig").Progress;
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

    fn get(io: Io, a: Allocator, prefix: Bytes, progress: *Progress, proxy: ?http.Proxy) !Manifest {
        progress.file = "updates2.dau";
        const dau = try std.mem.concat(a, u8, &.{ prefix, progress.file });
        const data = http.getWithStatus(io, a, dau, max_manifest, &progress.status, proxy) catch |err| switch (err) {
            error.NotFound => {
                progress.file = "updates.txt";
                const txt = try std.mem.concat(a, u8, &.{ prefix, progress.file });
                return .{ .format = .txt, .data = try http.getWithStatus(io, a, txt, max_manifest, &progress.status, proxy) };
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
    progress: *Progress,
    encoding: charset.Fallback = .automatic,
    proxy: ?http.Proxy,
    superseded: ?Format = null,
    downloads: std.ArrayList(Download) = .empty,
    removals: std.ArrayList(*const Record) = .empty,
    remaining: usize = max_download,

    fn fetch(changes: *Changes, io: Io, a: Allocator, prefix: Bytes, index: usize, limit: usize) !Bytes {
        const record = changes.downloads.items[index].record;
        const url = try a.print("{s}{f}", .{ prefix, std.fmt.alt(record.url_path, .formatPath) });
        const progress = changes.progress;
        // Controls can authorize removals after transfers have started.
        // Only the fixed download list participates in transfer numbering.
        progress.download(io, index, changes.downloads.items.len);
        try progress.checkpoint(io);
        const body = try http.getWithStatus(io, a, url, @min(limit, changes.remaining), &progress.status, changes.proxy);
        if (record.size) |size| if (body.len != size) return error.SizeMismatch;
        const actual = std.fmt.bytesToHex(Md5.hashResult(body), .lower);
        if (!progress.compare(io, record.md5, &actual)) return error.HashMismatch;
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
        const progress = changes.progress;
        var list_budget: usize = policy.max_delete_bytes;
        var controls: usize = 0;
        var declared: u64 = 0;
        for (records) |*record| {
            try progress.checkpoint(io);
            progress.file = manifest.format.name();
            const present = try files.incoming(record.path);
            progress.file = record.path;
            if ((record.size orelse 0) > max_payload) return error.FileTooBig;
            const control = policy.isDeletionList(record.path);
            if (control and (record.size orelse 0) > list_budget) return error.FileTooBig;
            if (present and try matches(io, root, record)) {
                if (control) {
                    const data = try readLocal(io, a, root, record.path, list_budget);
                    if (!hashMatches(record, Md5.hashResult(data))) return error.InstallConflict;
                    list_budget -= data.len;
                    try markDeleted(a, files, data);
                }
                continue;
            }
            declared += record.size orelse 0;
            if (declared > max_download) return error.FileTooBig;
            try changes.downloads.append(a, .{ .record = record });
            // Control files are needed to finish the plan. Number them in
            // actual transfer order and reuse the verified bytes at staging.
            if (control) {
                const jobs = changes.downloads.items;
                std.mem.swap(Download, &jobs[controls], &jobs[jobs.len - 1]);
                controls += 1;
            }
        }
        progress.file = "";
        const jobs = changes.downloads.items;
        // Script checks never fetch changed controls. Locally verified lists
        // still participate in the removal plan, even alongside new files.
        if (progress.occupied or (progress.check and progress.options.source != .explorer)) controls = 0;
        // Checks only fetch manifest-listed, hashed control files. Never
        // report payload or local inventory comparisons as downloads.
        for (jobs[0..controls], 0..) |*job, index| {
            progress.file = job.record.path;
            if ((job.record.size orelse 0) > list_budget) return error.FileTooBig;
            const data = try changes.fetch(io, a, prefix, index, list_budget);
            list_budget -= data.len;
            try markDeleted(a, files, data);
            job.data = data;
        }
        progress.file = "";
        // Recovery disregards *all* old definitions, so there is no trusted
        // local inventory authorizing a removal.
        if (progress.options.recovery or list_budget == policy.max_delete_bytes) return;
        // A delete directive is not evidence of ownership. Only a prior local
        // inventory AND an unchanged digest authorize removing an old file.
        for ([_]Format{ .dau, .txt }) |format| {
            const old = try files.find(format.name()) orelse continue;
            progress.file = old.path;
            const bytes = try readLocal(io, a, root, old.path, max_manifest);
            for (try format.parse(a, bytes)) |*record| {
                if (try files.obsolete(record.path) and try matches(io, root, record))
                    try changes.removals.append(a, record);
            }
            break;
        }
        progress.file = "";
    }

    /// Called by the NAR transaction after copying retained files. Reconfirm
    /// ownership on that private copy, not a potentially stale live pathname.
    pub fn finish(changes: *const Changes, io: Io, merged: Dir) !void {
        for (changes.removals.items) |record| {
            changes.progress.file = record.path;
            if (!try matches(io, merged, record)) return error.InstallConflict;
            try merged.deleteFile(io, record.path);
        }
        changes.progress.file = "";
        // Keep exactly one ownership inventory across format switches. Neither
        // descriptor validation failure nor a failed swap changes the live one.
        if (changes.superseded) |format| try merged.deleteFile(io, format.name());
        const kind = changes.progress.kind;
        library.validatePackage(io, changes.allocator, merged, kind, changes.encoding) catch |err| {
            const descriptor = if (kind == .ghost) "ghost/master/descript.txt" else "descript.txt";
            changes.progress.file = for (changes.downloads.items) |job| {
                if (std.ascii.eqlIgnoreCase(job.record.path, descriptor)) break job.record.path;
            } else descriptor;
            return err;
        };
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
        for (changes.downloads.items, 0..) |job, index| {
            defer _ = scratch.reset(.free_all);
            changes.progress.file = job.record.path;
            const bytes = job.data orelse try changes.fetch(io, scratch.allocator(), prefix, index, max_payload);
            try stage(io, dir, job.record.path, bytes);
        }
        changes.progress.file = manifest.format.name();
        try stage(io, dir, manifest.format.name(), manifest.data);
        changes.progress.file = "";
    }
    // Network operations may have yielded for a long time. Revalidate all
    // spelling and identity constraints before handing off to the swap.
    try changes.progress.checkpoint(io);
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

pub fn run(io: Io, a: Allocator, base: Bytes, root: Bytes, inode: Io.File.INode, url: Bytes, progress: *Progress, proxy: ?http.Proxy) !usize {
    const kind = progress.kind;
    const dest = try tree.destination(a, base, root, kind);
    if (std.mem.findAny(u8, url, "?#") != null) return error.InvalidUrl;
    const prefix = if (std.mem.endsWith(u8, url, "/")) url else try std.mem.concat(a, u8, &.{ url, "/" });
    var changes: Changes = .{ .allocator = a, .progress = progress, .proxy = proxy };
    const manifest = blk: {
        const dir = try tree.openRoot(io, a, base, dest, inode);
        defer dir.close(io);
        var files: tree.Inventory = .{ .a = a };
        try files.scan(io, dir, "", 0);
        try progress.checkpoint(io);
        const remote = try Manifest.get(io, a, prefix, progress, proxy);
        try changes.plan(io, a, dir, prefix, remote, &files);
        break :blk remote;
    };
    const count = changes.downloads.items.len + changes.removals.items.len;
    // Ready and Complete describe the same plan, including only removals
    // verified against the previous inventory and unchanged local digest.
    if (progress.channel != null and count != 0) {
        const names = try a.alloc(Bytes, count);
        const split = changes.downloads.items.len;
        for (names[0..split], changes.downloads.items) |*name, job| name.* = job.record.path;
        for (names[split..], changes.removals.items) |*name, record| name.* = record.path;
        progress.files = try std.mem.join(a, ",", names);
        progress.ready(io, count);
    }
    if (progress.occupied and count != 0) return error.PackageInUse;
    if (progress.options.test_only and !progress.check) {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        for (changes.downloads.items, 0..) |job, index| {
            if (job.data != null) continue;
            defer _ = scratch.reset(.free_all);
            progress.file = job.record.path;
            _ = try changes.fetch(io, scratch.allocator(), prefix, index, max_payload);
        }
        progress.file = "";
    }
    if (progress.check or progress.options.test_only or progress.occupied or count == 0) {
        const current = try tree.openRoot(io, a, base, dest, inode);
        current.close(io);
    } else {
        // The private staged directory is not the profile key. Only the
        // already authorized destination can supply a Ghost's saved page.
        if (kind == .ghost) {
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            const pages = try @import("../settings/personal.zig").encodings(io, scratch.allocator(), base);
            changes.encoding = pages.get(root) orelse .automatic;
        }
        try publish(io, a, base, dest, inode, kind, prefix, manifest, &changes);
    }
    return count;
}

test {
    _ = @import("update/test.zig");
}
