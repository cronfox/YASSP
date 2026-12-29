const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const n = @import("../nar/types.zig");
const path = std.fs.path;
const mem = std.mem;
const testing = std.testing;
const updates = @import("../library/updates.zig");
const policy = @import("policy.zig");
const filters = @import("publish/rules.zig");
const Archive = @import("publish/archive.zig");
const Outputs = @import("publish/outputs.zig");
const fold = @import("../filename.zig").fold;
const eql = std.ascii.eqlIgnoreCase;
const windows = @import("builtin").os.tag == .windows;
const directory_options: Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };
const manifest_names = [_]Bytes{ "updates2.dau", "updates.txt" };

pub const Mode = enum { manifests, nar, both, zip };

/// ZIP updates ship as the selected ZIP plus a new updates.txt beside it.
/// Only manifests and both may alter the source, and only the manifest pair.
pub fn create(io: Io, a: Allocator, root: Bytes, kind: n.Kind, mode: Mode, output: Bytes) !void {
    if (!path.isAbsolute(root) or (mode == .manifests) != (output.len == 0)) return error.UnsafePath;
    const source = try Io.Dir.openDirAbsolute(io, root, directory_options);
    defer source.close(io);
    const selected: filters.Selection = .{ .nar = mode == .nar or mode == .both, .update = mode != .nar };
    var pack: Package = .{
        .io = io,
        .a = a,
        .kind = kind,
        .rules = .{ .io = io, .a = a, .root = source },
        .dau = .init(a),
        .txt = .init(a),
        .mode = mode,
    };
    defer if (pack.master) |master| master.dir.close(io);
    try pack.rules.load(selected);
    const dest = if (output.len != 0) try outputDir(io, a, source, output, mode) else null;
    defer if (dest) |dir| dir.close(io);
    var outputs: Outputs = .{ .io = io, .a = a };
    defer outputs.deinit();
    var buffer: [32768]u8 = undefined;
    if (dest) |dir| {
        const file = try outputs.stage(dir, path.basename(output), false);
        pack.archive = .{ .writer = file.writer(io, &buffer), .a = a };
    }
    const sidecar = if (mode == .zip) try outputs.stage(dest.?, "updates.txt", false) else null;

    // Check exactly the *selected* descriptors with the installer, not the
    // unfiltered installed tree. In particular a companion may be filtered
    // out or may already have moved to its own installation directory.
    const temp = if (selected.nar) blk: {
        var nonce: [16]u8 = undefined;
        io.random(&nonce);
        const name = try a.print(".yassp-{x}", .{nonce});
        try dest.?.createDir(io, name, if (Io.File.Permissions.has_executable_bit) .fromMode(0o700) else .default_dir);
        break :blk name;
    } else "";
    defer if (selected.nar) dest.?.deleteTree(io, temp) catch {};
    if (selected.nar) pack.metadata = try dest.?.openDir(io, temp, directory_options);
    defer if (pack.metadata) |dir| dir.close(io);

    if (selected.update) try pack.txt.writer.writeAll("charset,UTF-8\r\n");
    try pack.scan(source, "", selected, 0);
    if (selected.nar) try pack.validate(root, selected);
    if (selected.update) {
        if (pack.records == 0) return error.EmptyPackage;
        if (sidecar) |file| {
            try file.writeStreamingAll(io, pack.txt.written());
        } else {
            try pack.stagePair(&outputs, source, "", selected);
            if (kind == .ghost) {
                const master = pack.master orelse return error.InvalidPackage;
                try pack.stagePair(&outputs, master.dir, master.relative, master.selection);
            }
        }
    }
    if (pack.archive) |*archive| try archive.finish();
    try outputs.publish();
}

fn outputDir(io: Io, a: Allocator, source: Io.Dir, output: Bytes, mode: Mode) !Io.Dir {
    const name = path.basename(output);
    if (!path.isAbsolute(output) or !n.component(name) or !mem.endsWith(u8, output, name) or
        !eql(path.extension(name), if (mode == .zip) ".zip" else ".nar")) return error.UnsafePath;
    const dest = try Io.Dir.openDirAbsolute(io, path.dirname(output) orelse return error.UnsafePath, .{ .follow_symlinks = false });
    errdefer dest.close(io);
    const root = try source.realPathFileAlloc(io, ".", a);
    const parent = try dest.realPathFileAlloc(io, ".", a);
    var current: ?Bytes = parent;
    while (current) |dir| : (current = path.dirname(dir)) {
        if (if (windows) eql(root, dir) else mem.eql(u8, root, dir)) return error.UnsafePath;
    }
    return dest;
}

const Package = struct {
    io: Io,
    a: Allocator,
    kind: n.Kind,
    mode: Mode,
    rules: filters.Rules,
    dau: Io.Writer.Allocating,
    txt: Io.Writer.Allocating,
    archive: ?Archive = null,
    metadata: ?Io.Dir = null,
    master: ?struct { dir: Io.Dir, relative: Bytes, selection: filters.Selection } = null,
    descriptor: ?Bytes = null,
    has_install: bool = false,
    records: usize = 0,
    nodes: usize = 0,
    total: u64 = 0,
    update_bytes: u64 = 0,
    delete_bytes: u64 = 0,
    scratch: [32768]u8 = undefined,

    fn scan(self: *Package, dir: Io.Dir, prefix: Bytes, parent: filters.Selection, depth: usize) anyerror!void {
        if (depth >= 64) return error.PackageTooLarge;
        var names: std.StringHashMapUnmanaged(void) = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            self.nodes += 1;
            if (self.nodes > 131072) return error.PackageTooLarge;
            const name = entry.name;
            if (!n.component(name)) return error.UnsafePath;
            if (mem.findScalarLast(u8, name, '~')) |i| {
                if (i + 1 < name.len and std.ascii.isDigit(name[i + 1])) return error.UnsafePath;
            }
            var buf: [255]u16 = undefined;
            const key = mem.sliceAsBytes(try fold(name, &buf));
            const slot = try names.getOrPut(self.a, key);
            if (slot.found_existing) return error.UnsafePath;
            slot.key_ptr.* = try self.a.dupe(u8, key);
            if (!windows and (self.mode == .manifests or self.mode == .both) and
                (prefix.len == 0 or (self.kind == .ghost and eql(prefix, "ghost/master"))))
            {
                for (manifest_names) |manifest| {
                    if (eql(name, manifest) and !mem.eql(u8, name, manifest)) return error.UnsafePath;
                }
            }
            if (filters.protected(name)) continue;
            const stat = try dir.statFile(self.io, name, .{ .follow_symlinks = false });
            if (windows and @backingInt(stat.permissions) & 0x400 != 0) return error.UnsafePath;
            if (windows and @backingInt(stat.permissions) & 2 != 0) continue;
            const relative = if (prefix.len == 0) try self.a.dupe(u8, name) else try self.a.print("{s}/{s}", .{ prefix, name });
            if (relative.len > 4096) return error.PackageTooLarge;
            const s = self.rules.select(parent, relative, name, stat.kind == .directory);
            if (eql(relative, "install.txt")) {
                if (parent.nar and (!s.nar or stat.kind != .file)) return error.InvalidInstallTxt;
                self.has_install = true;
            }
            const master_path = self.kind == .ghost and eql(relative, "ghost/master");
            const need_master = self.kind == .ghost and (master_path or eql(relative, "ghost"));
            if (!s.nar and !s.update and !need_master) continue;
            switch (stat.kind) {
                .directory => {
                    const child = try dir.openDir(self.io, name, directory_options);
                    defer child.close(self.io);
                    if (master_path) self.master = .{
                        .dir = try child.openDir(self.io, ".", directory_options),
                        .relative = relative,
                        .selection = s,
                    };
                    try self.scan(child, relative, s, depth + 1);
                },
                .file => try self.process(dir, relative, name, stat, s),
                else => return error.UnsafePath,
            }
        }
    }

    fn process(self: *Package, dir: Io.Dir, relative: Bytes, name: Bytes, stat: Io.File.Stat, s: filters.Selection) !void {
        if (stat.nlink > 1) return error.UnsafePath;
        const input = try dir.openFile(self.io, name, .{ .follow_symlinks = false });
        defer input.close(self.io);
        const current = try input.stat(self.io);
        if (current.kind != .file or current.nlink > 1 or current.inode != stat.inode) return error.UnsafePath;
        if (current.size > 256 << 20 or self.total + current.size > 1 << 30) return error.PackageTooLarge;
        self.total += current.size;
        if (s.update) {
            self.update_bytes += current.size;
            if (current.size > 64 << 20 or self.update_bytes > 256 << 20) return error.PackageTooLarge;
            if (policy.isDeletionList(relative)) {
                self.delete_bytes += current.size;
                if (self.delete_bytes > policy.max_delete_bytes) return error.PackageTooLarge;
            }
        }
        const archive = s.nar or (self.mode == .zip and s.update);
        if (archive) try self.archive.?.begin(relative, current.size, Io.File.Permissions.has_executable_bit and current.permissions.toMode() & 0o100 != 0);

        var check: ?Io.File = null;
        defer if (check) |f| f.close(self.io);
        if (s.nar and (eql(relative, "install.txt") or eql(name, "descript.txt") or eql(name, "terms.txt") or eql(name, "terms.md"))) {
            const meta = self.metadata.?;
            if (path.dirname(relative)) |sub| try meta.createDirPath(self.io, sub);
            check = try meta.createFile(self.io, relative, .{ .exclusive = true });
            if (eql(relative, if (self.kind == .ghost) "ghost/master/descript.txt" else "descript.txt")) self.descriptor = relative;
        }
        var md5 = std.crypto.hash.Md5.init(.{});
        var pos: u64 = 0;
        while (pos < current.size) {
            const chunk = self.scratch[0..@min(self.scratch.len, current.size - pos)];
            if (try input.readPositionalAll(self.io, chunk, pos) != chunk.len) return error.SourceChanged;
            if (archive) try self.archive.?.write(chunk);
            if (check) |f| try f.writeStreamingAll(self.io, chunk);
            if (s.update) md5.update(chunk);
            pos += chunk.len;
        }
        const after = try input.stat(self.io);
        if (after.size != current.size or after.mtime.nanoseconds != current.mtime.nanoseconds or after.nlink > 1) return error.SourceChanged;
        if (archive) try self.archive.?.end();
        if (s.update) {
            const url: std.Uri.Component = .{ .raw = relative };
            const start = self.txt.written().len;
            try self.txt.writer.writeAll("file,");
            try url.formatPath(&self.txt.writer);
            try self.txt.writer.print("\x01{x}\x01size={d}\x01", .{ md5.finalResult(), current.size });
            if (self.mode != .zip) {
                try self.dau.writer.writeAll(self.txt.written()[start + "file,".len ..]);
                if (self.records == 0) try self.dau.writer.writeAll("charset=UTF-8\x01");
                try self.dau.writer.writeAll("\r\n");
            }
            try self.txt.writer.writeAll("\r\n");
            self.records += 1;
            if (self.records >= 65536 or self.txt.written().len > 8 << 20) return error.PackageTooLarge;
        }
    }

    fn validate(self: *Package, root: Bytes, selected: filters.Selection) !void {
        const meta = self.metadata.?;
        if (!self.has_install) {
            if (!self.rules.select(selected, "install.txt", "install.txt", false).nar) return error.MissingInstallTxt;
            const desc = self.descriptor orelse return error.InvalidPackage;
            const raw = try meta.readFileAlloc(self.io, desc, self.a, .limited(4 << 20));
            const text = try @import("../charset.zig").text(self.a, raw);
            var name: Bytes = "";
            var lines = mem.tokenizeAny(u8, text, "\r\n");
            while (lines.next()) |line| {
                const key, const value = mem.cutScalar(u8, line, ',') orelse continue;
                if (eql(mem.trim(u8, key, " \t"), "name")) name = mem.trim(u8, value, " \t");
            }
            const folder = path.basename(root);
            if (!n.component(folder) or folder[0] == ' ') return error.UnsafePath;
            const install = try self.a.print("charset,UTF-8\r\ntype,{s}\r\nname,{s}\r\ndirectory,{s}\r\n", .{ self.kind.name(), name, folder });
            try meta.writeFile(self.io, .{ .sub_path = "install.txt", .data = install });
            try self.archive.?.add("install.txt", install);
        }
        const plan = try @import("../nar/manifest.zig").plan(self.io, self.a, self.a, try meta.realPathFileAlloc(self.io, ".", self.a));
        if (plan.items.len == 0 or plan.items[0].kind != self.kind or plan.items[0].companion) return error.InvalidPackage;
    }

    fn stagePair(self: *Package, outputs: *Outputs, dir: Io.Dir, prefix: Bytes, parent: filters.Selection) !void {
        for (manifest_names, [_]Bytes{ self.dau.written(), self.txt.written() }) |name, data| {
            const file = try outputs.stage(dir, name, true);
            try file.writeStreamingAll(self.io, data);
            if (self.mode == .both) {
                const relative = if (prefix.len == 0) name else try self.a.print("{s}/{s}", .{ prefix, name });
                if (self.rules.select(parent, relative, name, false).nar) try self.archive.?.add(relative, data);
            }
        }
    }
};

fn put(dir: Io.Dir, file: Bytes, data: Bytes) !void {
    if (path.dirname(file)) |parent| try dir.createDirPath(testing.io, parent);
    try dir.writeFile(testing.io, .{ .sub_path = file, .data = data });
}

fn contents(dir: Io.Dir, a: Allocator, name: Bytes) !Bytes {
    return dir.readFileAlloc(testing.io, name, a, .limited(16384));
}

fn missing(dir: Io.Dir, name: Bytes) !void {
    try testing.expectError(error.FileNotFound, dir.access(testing.io, name, .{}));
}

test "publish both: reinstall UTF-8 NAR and parse both update formats without private or ignored data" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(tmp.dir, "桜/ghost/master/descript.txt", "charset,UTF-8\ntype,ghost\nname,花");
    try put(tmp.dir, "桜/ghost/master/表 %20.txt", "abc");
    try put(tmp.dir, "桜/.updateinclude", "ghost/master/\n");
    try put(tmp.dir, "桜/.narignore", "include:rules/extras\n");
    try put(tmp.dir, "桜/rules/extras", "include:more\n");
    try put(tmp.dir, "桜/rules/more", "**/secret*\n!**/secret-public\n");
    try put(tmp.dir, "桜/.updateignore", "include:.narignore\n");
    try put(tmp.dir, "桜/developer_options.txt", "ghost/master/only?.txt,nonar\nghost/master/secret-public,noupdate\n");
    try put(tmp.dir, "桜/ghost/master/secret-public", "allowed");
    try put(tmp.dir, "桜/ghost/master/only1.txt", "update");
    const private = [_]Bytes{ "ghost/master/Profile/notes", "shell/base/var/history", "ghost/master/secret.txt", "ghost/master/yaya_variable.cfg", ".git/config", "old.nar", "old.zip", "readme.bak" };
    for (private) |file| try put(tmp.dir, try path.join(a, &.{ "桜", file }), "private");
    const root = try tmp.dir.realPathFileAlloc(io, "桜", a);
    const out = try path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "花.nar" });
    try create(io, a, root, .ghost, .both, out);
    try missing(tmp.dir, "桜/install.txt");
    const extracted = try tmp.dir.createDirPathOpen(io, "result", .{});
    defer extracted.close(io);
    try @import("../nar/archive.zig").extract(io, testing.allocator, out, extracted);
    const plan = try @import("../nar/manifest.zig").plan(io, testing.allocator, a, try tmp.dir.realPathFileAlloc(io, "result", a));
    try testing.expectEqual(n.Kind.ghost, plan.items[0].kind);
    try testing.expectEqualStrings("桜", plan.items[0].directory);
    try testing.expectEqualStrings("花", plan.items[0].name);
    try testing.expectEqualStrings("abc", try contents(extracted, a, "ghost/master/表 %20.txt"));
    try testing.expectEqualStrings("allowed", try contents(extracted, a, "ghost/master/secret-public"));
    for (private) |file| try missing(extracted, file);
    for ([_]Bytes{ "ghost/master/only1.txt", "developer_options.txt", "rules/more", "rules/extras" }) |file| try missing(extracted, file);
    inline for (.{ "updates2.dau", "updates.txt" }, .{ updates.parseDau, updates.parseTxt }) |file, parse| {
        const data = try contents(tmp.dir, a, "桜/" ++ file);
        try testing.expectEqualStrings(data, try contents(tmp.dir, a, "桜/ghost/master/" ++ file));
        try testing.expectEqualStrings(data, try contents(extracted, a, file));
        const rows = try parse(a, data);
        try testing.expectEqual(3, rows.len);
        for (rows) |row| try testing.expectEqualStrings("UTF-8", row.charset.?);
        for (rows) |row| {
            if (!mem.eql(u8, row.path, "ghost/master/表 %20.txt")) continue;
            try testing.expectEqualStrings("900150983cd24fb0d6963f7d28e17f72", row.md5);
            try testing.expectEqual(3, row.size.?);
            break;
        } else return error.MissingUnicodeRecord;
    }
}

test "publish ZIP has only update payload and never overwrites an existing sidecar or output" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(tmp.dir, "pack/descript.txt", "name,A\ntype,balloon");
    try put(tmp.dir, "pack/.updateinclude", "/descript.txt\n");
    try put(tmp.dir, "pack/other.txt", "private");
    const root = try tmp.dir.realPathFileAlloc(io, "pack", a);
    const out = try path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "files.zip" });
    try put(tmp.dir, "updates.txt", "mine");
    try testing.expectError(error.PathAlreadyExists, create(io, a, root, .balloon, .zip, out));
    try missing(tmp.dir, "files.zip");
    try testing.expectEqualStrings("mine", try contents(tmp.dir, a, "updates.txt"));
    try tmp.dir.deleteFile(io, "updates.txt");
    try create(io, a, root, .balloon, .zip, out);
    const extracted = try tmp.dir.createDirPathOpen(io, "result", .{});
    defer extracted.close(io);
    try @import("../nar/archive.zig").extract(io, testing.allocator, out, extracted);
    const rows = try updates.parseTxt(a, try contents(tmp.dir, a, "updates.txt"));
    try testing.expectEqual(1, rows.len);
    try testing.expectEqualStrings("name,A\ntype,balloon", try contents(extracted, a, rows[0].path));
    try missing(extracted, "other.txt");
    try missing(tmp.dir, "pack/updates.txt");
    try testing.expectError(error.PathAlreadyExists, create(io, a, root, .balloon, .zip, out));
}

test "publish rejects unsafe filters, colliding outputs and partial manifest replacements" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(tmp.dir, "pack/descript.txt", "type,shell\nname,Day");
    try put(tmp.dir, "pack/install.txt", "type,shell\nname,Daylight\ndirectory,sun");
    try put(tmp.dir, "pack/updates2.dau", "previous");
    const root = try tmp.dir.realPathFileAlloc(io, "pack", a);
    const out = try path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "test.nar" });
    try testing.expectError(error.UnsafePath, create(io, a, root, .shell, .nar, try path.join(a, &.{ root, "self.nar" })));
    try put(tmp.dir, "pack/.narignore", "include:../private");
    try testing.expectError(error.UnsafePath, create(io, a, root, .shell, .nar, out));
    try tmp.dir.deleteFile(io, "pack/.narignore");
    try tmp.dir.createDir(io, "pack/updates.txt", .default_dir);
    try testing.expectError(error.UnsafePath, create(io, a, root, .shell, .both, out));
    try missing(tmp.dir, "test.nar");
    try testing.expectEqualStrings("previous", try contents(tmp.dir, a, "pack/updates2.dau"));
    try tmp.dir.deleteDir(io, "pack/updates.txt");
    try create(io, a, root, .shell, .nar, out);
    const extracted = try tmp.dir.createDirPathOpen(io, "result", .{});
    defer extracted.close(io);
    try @import("../nar/archive.zig").extract(io, testing.allocator, out, extracted);
    const plan = try @import("../nar/manifest.zig").plan(io, testing.allocator, a, try tmp.dir.realPathFileAlloc(io, "result", a));
    try testing.expectEqualStrings("sun", plan.items[0].directory);
    try testing.expectEqualStrings("previous", try contents(tmp.dir, a, "pack/updates2.dau"));
}

test "publish cannot read a foreign hardlink or replace a symlinked manifest" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(tmp.dir, "pack/descript.txt", "type,balloon\nname,Day");
    try put(tmp.dir, "private", "mine");
    const root = try tmp.dir.realPathFileAlloc(io, "pack", a);
    try tmp.dir.hardLink("private", tmp.dir, "pack/public", io, .{});
    try testing.expectError(error.UnsafePath, create(io, a, root, .balloon, .manifests, ""));
    try tmp.dir.deleteFile(io, "pack/public");
    try tmp.dir.symLink(io, "../private", "pack/updates.txt", .{});
    try testing.expectError(error.UnsafePath, create(io, a, root, .balloon, .manifests, ""));
    try testing.expectEqualStrings("mine", try contents(tmp.dir, a, "private"));
    try missing(tmp.dir, "pack/updates2.dau");
}

test "publish only lists updateable payloads even with wildcard include and preserves old files on filter error" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try put(tmp.dir, "descript.txt", "name,Home\ntype,plugin");
    try put(tmp.dir, "updates.txt", "old");
    try put(tmp.dir, "updates2.dau", "prior");
    try put(tmp.dir, ".updateinclude", "**\n");
    try put(tmp.dir, ".updateignore", "data/[abc]*.txt");
    try testing.expectError(error.InvalidFilter, create(io, a, root, .plugin, .manifests, ""));
    try testing.expectEqualStrings("old", try contents(tmp.dir, a, "updates.txt"));
    try put(tmp.dir, ".updateignore", "data/secret*/\n");
    try put(tmp.dir, "developer_options.txt", "data/?.cfg,noupdate\ndescript.txt,noupdate\ndescript.txt,nonar\n");
    try put(tmp.dir, "updates_def.txt", "data/previous,ignore");
    for ([_]Bytes{ "data/日.cfg", "data/secrets/x", "data/previous", "data/save.txt", "savedata_old", "SATORI_SAVEDATA.bak1", "kawarivariable.txt", "save/user" }) |file| try put(tmp.dir, file, "private");
    try create(io, a, root, .plugin, .manifests, "");
    const rows = try updates.parseTxt(a, try contents(tmp.dir, a, "updates.txt"));
    try testing.expectEqual(1, rows.len);
    try testing.expectEqualStrings("descript.txt", rows[0].path);
}

test "publish budgets numbered deletion lists together but ignores nested and nonnumeric names" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    {
        const list = try tmp.dir.createFile(io, "delete.txt", .{});
        defer list.close(io);
        try list.setLength(io, 8 * 1024 * 1024);
    }
    try put(tmp.dir, "sub/delete.txt", "nested");
    try put(tmp.dir, "deleteA.txt", "ordinary");
    try create(io, a, root, .plugin, .manifests, "");
    const original = try contents(tmp.dir, a, "updates.txt");
    try testing.expectEqual(3, (try updates.parseTxt(a, original)).len);
    try put(tmp.dir, "DeLeTe002.TxT", "x");
    try testing.expectError(error.PackageTooLarge, create(io, a, root, .plugin, .manifests, ""));
    try testing.expectEqualStrings(original, try contents(tmp.dir, a, "updates.txt"));
}

test "publish rollback restores prior manifest and withdraws the archive after a late sidecar conflict" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try put(tmp.dir, "updates2.dau", "original");
    var outputs: Outputs = .{ .io = io, .a = a };
    defer outputs.deinit();
    try (try outputs.stage(tmp.dir, "release.nar", false)).writeStreamingAll(io, "archive");
    try (try outputs.stage(tmp.dir, "updates2.dau", true)).writeStreamingAll(io, "changed");
    try (try outputs.stage(tmp.dir, "updates.txt", true)).writeStreamingAll(io, "new");
    try put(tmp.dir, "updates.txt", "other writer");
    try testing.expectError(error.PathAlreadyExists, outputs.publish());
    try missing(tmp.dir, "release.nar");
    try testing.expectEqualStrings("original", try contents(tmp.dir, a, "updates2.dau"));
    try testing.expectEqualStrings("other writer", try contents(tmp.dir, a, "updates.txt"));
}

test "publish never moves a directory substituted for a manifest during generation" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var outputs: Outputs = .{ .io = io, .a = arena.allocator() };
    defer outputs.deinit();
    try put(tmp.dir, "updates.txt", "original");
    try (try outputs.stage(tmp.dir, "updates.txt", true)).writeStreamingAll(io, "new");
    try tmp.dir.deleteFile(io, "updates.txt");
    try put(tmp.dir, "updates.txt/notes", "private");
    try testing.expectError(error.SourceChanged, outputs.publish());
    try testing.expectEqualStrings("private", try contents(tmp.dir, arena.allocator(), "updates.txt/notes"));
}
