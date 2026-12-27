//! Prepare and sync everything before changing a destination. Only manifest
//! files may be replaced. Keep their old inodes until all outputs are linked.
const std = @import("std");
const Io = std.Io;
const Outputs = @This();
const Bytes = []const u8;
const Entry = struct {
    pending: Io.File.Atomic,
    backup: ?struct { name: Bytes, old: Io.File.Stat },
    moved: bool = false,
    linked: ?Io.File.INode = null,
};

io: Io,
a: std.mem.Allocator,
entries: [5]Entry = undefined,
count: usize = 0,

pub fn deinit(self: *Outputs) void {
    for (self.entries[0..self.count]) |*e| e.pending.deinit(self.io);
}

pub fn stage(self: *Outputs, dir: Io.Dir, name: Bytes, replace_manifest: bool) !Io.File {
    const old = dir.statFile(self.io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
    var backup: @FieldType(Entry, "backup") = null;
    if (old) |stat| {
        if (!replace_manifest) return error.PathAlreadyExists;
        if (stat.kind != .file or stat.nlink > 1) return error.UnsafePath;
        var nonce: [16]u8 = undefined;
        self.io.random(&nonce);
        backup = .{ .name = try self.a.print(".yassp-{x}.bak", .{nonce}), .old = stat };
    }
    const e = &self.entries[self.count];
    e.* = .{ .pending = try dir.createFileAtomic(self.io, name, .{}), .backup = backup };
    self.count += 1;
    return e.pending.file;
}

pub fn publish(self: *Outputs) !void {
    const entries = self.entries[0..self.count];
    for (entries) |e| try e.pending.file.sync(self.io);
    for (entries) |*e| {
        const dir = e.pending.dir;
        const written = e.pending.file.stat(self.io) catch |err| return self.rollback(err);
        if (e.backup) |backup| {
            if (!unchanged(self.io, dir, e.pending.dest_sub_path, backup.old)) return self.rollback(error.SourceChanged);
            dir.renamePreserve(e.pending.dest_sub_path, dir, backup.name, self.io) catch |err| return self.rollback(err);
            e.moved = true;
            if (!unchanged(self.io, dir, backup.name, backup.old)) return self.rollback(error.SourceChanged);
        }
        e.pending.link(self.io) catch |err| return self.rollback(err);
        e.linked = written.inode;
    }
    for (entries) |e| if (e.backup) |backup| {
        if (!unchanged(self.io, e.pending.dir, backup.name, backup.old)) return error.SourceChanged;
        try e.pending.dir.deleteFile(self.io, backup.name);
    };
}

fn unchanged(io: Io, dir: Io.Dir, name: Bytes, old: Io.File.Stat) bool {
    const current = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return false;
    return current.kind == .file and current.nlink == 1 and current.inode == old.inode and
        current.size == old.size and current.mtime.nanoseconds == old.mtime.nanoseconds;
}

fn rollback(self: *Outputs, cause: anyerror) anyerror {
    var result = cause;
    var i = self.count;
    while (i > 0) {
        i -= 1;
        const e = &self.entries[i];
        const dir = e.pending.dir;
        const dest = e.pending.dest_sub_path;
        if (e.linked) |inode| {
            const current = dir.statFile(self.io, dest, .{ .follow_symlinks = false }) catch null;
            if (current != null and current.?.kind == .file and current.?.inode == inode) {
                dir.deleteFile(self.io, dest) catch {
                    result = error.RollbackFailed;
                };
            } else result = error.RollbackFailed;
        }
        if (e.moved) dir.renamePreserve(e.backup.?.name, dir, dest, self.io) catch {
            result = error.RollbackFailed;
        };
    }
    return result;
}
