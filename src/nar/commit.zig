//! Stage each replacement independently; publish only fully prepared branches.
const std = @import("std");
const n = @import("types.zig");
const filename = @import("../filename.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Bytes = n.Bytes;
const testing = std.testing;

const no_links: Dir.OpenOptions = .{ .follow_symlinks = false };
const listing: Dir.OpenOptions = .{ .follow_symlinks = false, .iterate = true };

fn checkPath(path: Bytes) !void {
    var it = std.mem.splitScalar(u8, path, '/');
    while (it.next()) |part| if (!n.component(part)) return error.InvalidPath;
}

fn below(child: Bytes, parent: Bytes) ?Bytes {
    if (child.len <= parent.len or !std.mem.startsWith(u8, child, parent)) return null;
    if (!std.fs.path.isSep(child[parent.len])) return null;
    return child[parent.len + 1 ..];
}

fn excluded(item: n.Item, relative: Bytes) bool {
    for (item.exclude) |entry| {
        if (relative.len < entry.len) continue;
        if (relative.len > entry.len and !std.fs.path.isSep(relative[entry.len])) continue;
        for (relative[0..entry.len], entry) |c, e| {
            if (c != e and !(std.fs.path.isSep(c) and e == '/')) break;
        } else return true;
    }
    return false;
}

fn validate(targets: []const n.Target) !void {
    for (targets, 0..) |target, i| {
        try checkPath(target.dest);
        if (std.mem.findScalar(u8, target.dest, '/') == null or target.dest[0] == '.') return error.InvalidPath;
        if (!std.fs.path.isAbsolute(target.item.source)) return error.InvalidPath;
        if (target.item.kind == .supplement and target.item.directory.len != 0) try checkPath(target.item.directory);
        for (target.item.exclude) |path| try checkPath(path);
        for (target.item.masks) |mask| if (!n.component(mask)) return error.InvalidPath;
        for (targets[0..i]) |other| {
            if (std.mem.eql(u8, target.item.source, other.item.source)) return error.OverlappingSource;
            if (below(target.item.source, other.item.source)) |relative| {
                if (!excluded(other.item, relative)) return error.OverlappingSource;
            } else if (below(other.item.source, target.item.source)) |relative| {
                if (!excluded(target.item, relative)) return error.OverlappingSource;
            }
        }
    }
}

// A swap starts at the first absent ancestor, so installing several new
// Ghosts can publish one complete ghost/ and never leave empty parents.
const Swap = struct {
    parent: Dir,
    path: Bytes,
    old: ?Io.File.INode,
    staged: Io.File.INode = undefined,
    state: enum { ready, backed_up, published } = .ready,

    fn name(s: Swap) Bytes {
        return std.fs.path.basenamePosix(s.path);
    }
};

fn locate(io: Io, home: Dir, dest: Bytes) !Swap {
    var parent = try home.openDir(io, ".", no_links);
    errdefer parent.close(io);
    var parts = std.fs.path.componentIterator(dest);
    while (parts.next()) |part| {
        const st = parent.statFile(io, part.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return .{ .parent = parent, .path = part.path, .old = null },
            else => return err,
        };
        if (st.kind != .directory) return error.InvalidFileType;
        if (part.path.len == dest.len) return .{ .parent = parent, .path = dest, .old = st.inode };
        const child = try parent.openDir(io, part.name, no_links);
        parent.close(io);
        parent = child;
    }
    unreachable;
}

fn backupDir(io: Io, home: Dir) !Dir {
    const root = ".yassp-backups";
    const private: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o700) else .default_dir;
    home.createDir(io, root, private) catch |err| switch (err) {
        error.PathAlreadyExists => {},
        else => return err,
    };
    const backups = try home.openDir(io, root, no_links);
    defer backups.close(io);
    var random: [16]u8 = undefined;
    io.random(&random);
    const id = std.fmt.bytesToHex(random, .lower);
    try backups.createDir(io, &id, private);
    return backups.openDir(io, &id, no_links);
}

fn checkIdentity(io: Io, parent: Dir, name: Bytes, inode: Io.File.INode) !void {
    const st = try parent.statFile(io, name, .{ .follow_symlinks = false });
    if (st.kind != .directory or st.inode != inode) return error.InstallConflict;
}

fn swapAll(io: Io, work: Dir, backup: ?Dir, swaps: []Swap) !void {
    for (swaps) |*s| {
        if (s.old) |inode| {
            try checkIdentity(io, s.parent, s.name(), inode);
            try s.parent.renamePreserve(s.name(), backup.?, s.path, io);
            s.state = .backed_up;
        }
        s.staged = (try work.statFile(io, s.path, .{ .follow_symlinks = false })).inode;
        try work.renamePreserve(s.path, s.parent, s.name(), io);
        s.state = .published;
    }
}

fn undo(io: Io, work: Dir, backup: ?Dir, s: Swap) !void {
    if (s.state == .ready) return;
    if (s.state == .published) {
        try checkIdentity(io, s.parent, s.name(), s.staged);
        try s.parent.renamePreserve(s.name(), work, s.path, io);
    }
    if (s.old != null) try backup.?.renamePreserve(s.path, s.parent, s.name(), io);
}

fn publish(io: Io, home: Dir, work: Dir, swaps: []Swap) !void {
    var backup: ?Dir = null;
    defer if (backup) |dir| dir.close(io);
    for (swaps) |s| {
        if (s.old == null) continue;
        if (backup == null) backup = try backupDir(io, home);
        try backup.?.createDirPath(io, std.fs.path.dirnamePosix(s.path).?);
    }
    const previous = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(previous);
    swapAll(io, work, backup, swaps) catch |err| {
        var failed = false;
        var i = swaps.len;
        while (i != 0) {
            i -= 1;
            undo(io, work, backup, swaps[i]) catch {
                failed = true;
            };
        }
        return if (failed) error.RollbackFailed else err;
    };
}

const windows = std.os.windows;
extern "kernel32" fn SetFileTime(windows.HANDLE, ?*const windows.FILETIME, ?*const windows.FILETIME, *const windows.FILETIME) callconv(.winapi) i32;

fn setMtime(io: Io, file: Io.File, time: Io.Timestamp) !void {
    if (@import("builtin").os.tag == .windows) {
        // Use the existing write handle. SetFileTime reports a normal error
        // instead of treating unexpected NT statuses as unreachable on Wine.
        const ticks: u64 = @bitCast(windows.toSysTime(time));
        const stamp: windows.FILETIME = .{
            .dwLowDateTime = @truncate(ticks),
            .dwHighDateTime = @intCast(ticks >> 32),
        };
        if (SetFileTime(file.handle, null, null, &stamp) == 0) return error.SetFileTimeFailed;
    } else {
        try file.setTimestamps(io, .{ .modify_timestamp = .{ .new = time } });
    }
}

// The only copies are retained live files. Hard links would let writes
// through either version alter the backup. Incoming files move from staging.
fn retain(io: Io, src: Dir, name: Bytes, dst: Dir, out: Bytes) !void {
    const input = try src.openFile(io, name, .{ .follow_symlinks = false });
    defer input.close(io);
    const stat = try input.stat(io);
    if (stat.kind != .file) return error.InvalidFileType;
    const perms = if (Io.File.Permissions.has_executable_bit)
        Io.File.Permissions.fromMode(stat.permissions.toMode() & 0o777)
    else
        stat.permissions;
    const output = try dst.createFile(io, out, .{ .exclusive = true, .permissions = perms });
    defer output.close(io);
    var reader = input.reader(io, &.{});
    reader.size = stat.size;
    var buf: [8192]u8 = undefined;
    var writer = output.writer(io, &buf);
    const copied = writer.interface.sendFileAll(&reader, .unlimited) catch |err| switch (err) {
        error.ReadFailed => return reader.err.?,
        error.WriteFailed => return writer.err.?,
    };
    try writer.flush();
    if (copied != stat.size) return error.InstallConflict;
    // Ghost discovery picks the newest known engine when no DLL is named.
    try setMtime(io, output, stat.mtime);
}

// Order is independent of package order: live, primary, supplement, child shell.
const Layer = struct {
    dir: ?Dir = null,
    item: ?*const n.Item = null,
    prefix: Bytes = "",
    mount: Bytes = "",
    source_root: bool = false,

    // A supplement's directory is relative to the Ghost. Until its last
    // segment is reached, expose only that virtual path, not the payload.
    fn source(io: Io, item: *const n.Item, mount: Bytes) !Layer {
        if (mount.len != 0) return .{ .item = item, .mount = mount };
        var parts = std.fs.path.componentIterator(item.source);
        var parent = try Dir.openDirAbsolute(io, parts.root() orelse return error.InvalidPath, no_links);
        errdefer parent.close(io);
        while (parts.next()) |part| {
            if (std.mem.eql(u8, part.name, ".") or std.mem.eql(u8, part.name, "..")) return error.InvalidPath;
            const last = part.path.len == item.source.len;
            const child = try parent.openDir(io, part.name, if (last) listing else no_links);
            parent.close(io);
            parent = child;
            if (last) return .{ .dir = parent, .item = item, .source_root = true };
        }
        return error.InvalidPath;
    }

    fn descend(layer: Layer, io: Io, a: Allocator, name: Bytes) !Layer {
        if (layer.mount.len != 0) {
            const rest = if (name.len == layer.mount.len) "" else layer.mount[name.len + 1 ..];
            return source(io, layer.item.?, rest);
        }
        const prefix = if (layer.item != null and layer.item.?.exclude.len != 0)
            try std.mem.concat(a, u8, &.{ layer.prefix, name, "/" })
        else
            "";
        return .{ .dir = try layer.dir.?.openDir(io, name, listing), .item = layer.item, .prefix = prefix };
    }

    fn skip(layer: Layer, name: Bytes) bool {
        const item = layer.item orelse return false;
        if (item.kind == .supplement and layer.source_root and std.ascii.eqlIgnoreCase(name, "install.txt")) return true;
        for (item.exclude) |path| {
            if (std.mem.startsWith(u8, path, layer.prefix) and std.mem.eql(u8, path[layer.prefix.len..], name)) return true;
        }
        return false;
    }
};

const Layers = [4]Layer;

fn closeLayers(io: Io, layers: *const Layers) void {
    for (layers) |layer| if (layer.dir) |dir| dir.close(io);
}

// Compile masks once per destination. Directory entries already have folded
// keys, so matching a basename does not rescan or re-encode every mask.
const Policy = struct {
    parent: ?*const Policy,
    refresh: bool,
    masks: std.StringHashMapUnmanaged(void) = .empty,

    fn init(a: Allocator, item: *const n.Item, parent: ?*const Policy) !Policy {
        var policy: Policy = .{ .parent = parent, .refresh = item.kind != .supplement and item.refresh };
        if (policy.refresh) {
            var buf: [255]u16 = undefined;
            for (item.masks) |mask| {
                const key = std.mem.sliceAsBytes(try filename.fold(mask, &buf));
                try policy.masks.put(a, try a.dupe(u8, key), {});
            }
        }
        return policy;
    }
};

const Node = struct {
    name: Bytes,
    directory: bool,
    names: [4]?Bytes = @splat(null),
    live_mode: ?Io.File.Permissions = null,
    shell_parent: bool = false,
    shell: ?*const n.Item = null,

    fn fileLayer(node: *const Node, policy: *const Policy, key: Bytes, profile: bool) ?usize {
        // A child Shell can add masks, but cannot unprotect a Ghost save.
        const saved = profile or policy.masks.contains(key) or
            (policy.parent != null and policy.parent.?.masks.contains(key));
        if (node.names[0] != null and saved) return 0;
        if (node.names[3] != null) return 3;
        if (policy.parent != null and policy.refresh and !saved) return null;
        if (node.names[2] != null) return 2;
        if (node.names[1] != null) return 1;
        return if (policy.refresh) null else 0;
    }
};

const Nodes = std.StringHashMapUnmanaged(Node);

fn nodeFor(a: Allocator, nodes: *Nodes, name: Bytes, directory: bool) !*Node {
    var buf: [255]u16 = undefined;
    const key = std.mem.sliceAsBytes(try filename.fold(name, &buf));
    const entry = try nodes.getOrPut(a, key);
    if (!entry.found_existing) {
        entry.key_ptr.* = try a.dupe(u8, key);
        entry.value_ptr.* = .{ .name = name, .directory = directory };
    } else if (entry.value_ptr.directory != directory) return error.InstallConflict;
    return entry.value_ptr;
}

fn inventory(name: Bytes) bool {
    return std.ascii.eqlIgnoreCase(name, "updates2.dau") or std.ascii.eqlIgnoreCase(name, "updates.txt");
}

fn nativeProgram(bytes: Bytes) bool {
    if (std.mem.startsWith(u8, bytes, "#!")) {
        const end = std.mem.findScalar(u8, bytes, '\n') orelse return false;
        const interpreter = std.mem.trim(u8, bytes[2..end], " \t");
        return interpreter.len > 1 and interpreter[0] == '/' and std.mem.findAny(u8, interpreter, "\x00\r") == null;
    }
    if (bytes.len < 64 or !std.mem.startsWith(u8, bytes, "\x7fELF")) return false;
    const builtin = @import("builtin");
    const endian = builtin.cpu.arch.endian();
    const kind = std.mem.readInt(u16, bytes[16..18], endian);
    return (kind == @backingInt(std.elf.ET.EXEC) or kind == @backingInt(std.elf.ET.DYN)) and
        bytes[4] == (if (@sizeOf(usize) == 8) @as(u8, 2) else 1) and
        bytes[5] == (if (endian == .little) @as(u8, 1) else 2) and bytes[6] == 1 and
        std.mem.readInt(u16, bytes[18..20], endian) == @backingInt(builtin.target.toElfMachine());
}

// Only the verified private payload is eligible. When an old file exists,
// merge restores its permissions (including deliberately cleared bits).
fn prepareProgram(io: Io, a: Allocator, item: n.Item) !void {
    if (!Io.File.Permissions.has_executable_bit or item.kind != .ghost) return;
    const path = try @import("../ghost.zig").stagedProgram(io, a, item.source) orelse return;
    if (excluded(item, below(path, item.source) orelse return error.InvalidPath)) return error.InvalidPath;
    const file = try Dir.openFileAbsolute(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.nlink != 1) return error.InvalidFileType;
    var header: [256]u8 = undefined;
    const len = try file.readPositionalAll(io, &header, 0);
    if (nativeProgram(header[0..len])) try file.setPermissions(io, .fromMode(0o700));
}

const Stage = struct {
    io: Io,
    gpa: Allocator,
    targets: []const n.Target,
    root: *const n.Target,
    remaining: usize = 262144,
    mode: enum { archive, homeurl, update } = .archive,
    incoming_inventory: bool = false,

    fn gather(self: *Stage, a: Allocator, nodes: *Nodes, layer: Layer, index: usize) !void {
        if (layer.mount.len != 0) {
            const name = std.mem.sliceTo(layer.mount, '/');
            const node = try nodeFor(a, nodes, name, true);
            node.names[index] = name;
            return;
        }
        const dir = layer.dir orelse return;
        var it = dir.iterate();
        while (try it.next(self.io)) |entry| {
            if (self.remaining == 0) return error.TooManyFiles;
            self.remaining -= 1;
            if (!n.component(entry.name)) return error.InvalidPath;
            const stat = try dir.statFile(self.io, entry.name, .{ .follow_symlinks = false });
            const kind = stat.kind;
            if (kind != .directory and kind != .file) return error.InvalidFileType;
            if (self.mode != .archive and kind == .file and stat.nlink != 1) return error.InvalidFileType;
            if (layer.skip(entry.name)) continue;
            if (self.mode == .homeurl and layer.source_root and inventory(entry.name)) {
                // An overlay is not its host Ghost's ownership inventory.
                if (index == 2) continue;
                if (index == 1) self.incoming_inventory = true;
            }
            const name = try a.dupe(u8, entry.name);
            const node = try nodeFor(a, nodes, name, kind == .directory);
            if (node.names[index] != null) return error.InstallConflict;
            node.names[index] = name;
            if (self.mode != .archive and Io.File.Permissions.has_executable_bit and index == 0 and kind == .file)
                node.live_mode = .fromMode(stat.permissions.toMode() & 0o777);
        }
    }

    fn addShells(self: *Stage, a: Allocator, nodes: *Nodes, parent: bool) !void {
        for (self.targets) |*target| {
            const sub = below(target.dest, self.root.dest) orelse continue;
            const dir, const folder = std.mem.cutScalar(u8, sub, '/') orelse return error.InvalidPath;
            if (target.item.kind != .shell or !std.ascii.eqlIgnoreCase(dir, "shell") or !n.component(folder)) return error.InvalidPath;
            const name = if (parent) folder else dir;
            const node = try nodeFor(a, nodes, name, true);
            node.name = name;
            if (!parent) {
                node.shell_parent = true;
            } else {
                if (node.shell != null) return error.InstallConflict;
                node.shell = &target.item;
            }
        }
    }

    fn merge(self: *Stage, layers: *const Layers, out: Dir, policy: *const Policy, profile: bool, depth: usize, shell_parent: bool) anyerror!bool {
        if (depth > 64) return error.NameTooLong;
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        var nodes: Nodes = .empty;
        for (layers, 0..) |layer, i| try self.gather(a, &nodes, layer, i);
        if (depth == 0 or shell_parent) try self.addShells(a, &nodes, shell_parent);

        var populated = false;
        var it = nodes.iterator();
        while (it.next()) |entry| {
            const node = entry.value_ptr;
            if (!node.directory) {
                // Keep exactly one authoritative inventory across format
                // changes. Only the staged replacement omits the stale file.
                const i: usize = if (depth == 0 and self.incoming_inventory and inventory(node.name)) blk: {
                    // The updater requires the canonical incoming spelling,
                    // not the live tree's case-folded alias.
                    node.name = node.names[1] orelse continue;
                    break :blk 1;
                } else node.fileLayer(policy, entry.key_ptr.*, profile) orelse continue;
                const src = layers[i].dir.?;
                const name = node.names[i].?;
                if (i == 0) {
                    try retain(self.io, src, name, out, node.name);
                } else {
                    try src.renamePreserve(name, out, node.name, self.io);
                    // An update manifest, unlike a NAR, carries no file modes.
                    if (node.live_mode) |mode| try out.setFilePermissions(self.io, node.name, mode, .{});
                }
                populated = true;
                continue;
            }
            var children: Layers = @splat(.{});
            defer closeLayers(self.io, &children);
            for (node.names, 0..) |maybe_name, i| {
                const name = maybe_name orelse continue;
                children[i] = try layers[i].descend(self.io, a, name);
            }
            if (node.shell) |item| children[3] = try Layer.source(self.io, item, "");
            const protected = profile or std.ascii.eqlIgnoreCase(node.name, "profile");
            try out.createDir(self.io, node.name, .default_dir);
            const nonempty = blk: {
                const child = try out.openDir(self.io, node.name, listing);
                defer child.close(self.io);
                // Carry the shell's refresh boundary even below directories
                // present only in its parent Ghost or supplement.
                const shell_policy = if (node.shell) |item| try Policy.init(a, item, policy) else null;
                break :blk try self.merge(&children, child, if (shell_policy) |*p| p else policy, protected, depth + 1, node.shell_parent);
            };
            const incoming = node.shell != null or node.names[3] != null or
                (policy.parent == null and (node.names[1] != null or node.names[2] != null));
            if (!nonempty and !incoming and !protected and policy.refresh) {
                // Only an empty directory just made in private scratch.
                try out.deleteDir(self.io, node.name);
            } else populated = true;
        }
        // Build writable scratch first. Restore each live directory's mode
        // only after all its children are in place, including the swap root.
        if (Io.File.Permissions.has_executable_bit) {
            if (layers[0].dir) |live| {
                const mode = (try live.stat(self.io)).permissions.toMode();
                try out.setPermissions(self.io, .fromMode(mode & 0o7777));
            }
        }
        return populated;
    }

    fn prepare(self: *Stage, work: Dir, swap: Swap) !void {
        var layers: Layers = @splat(.{});
        defer closeLayers(self.io, &layers);
        if (swap.old != null) layers[0].dir = try swap.parent.openDir(self.io, swap.name(), listing);
        for (self.targets) |*target| {
            if (!std.mem.eql(u8, target.dest, self.root.dest)) continue;
            const i: usize = if (target.item.kind == .supplement) 2 else 1;
            if (layers[i].item != null) return error.InstallConflict;
            const mount = if (target.item.kind == .supplement) target.item.directory else "";
            layers[i] = try Layer.source(self.io, &target.item, mount);
        }
        const out = try work.createDirPathOpen(self.io, self.root.dest, .{ .open_options = listing });
        defer out.close(self.io);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        if (self.mode == .homeurl) try prepareProgram(self.io, arena.allocator(), self.root.item);
        const policy = try Policy.init(arena.allocator(), &self.root.item, null);
        _ = try self.merge(&layers, out, &policy, false, 0, false);
    }
};

fn isRoot(target: *const n.Target, targets: []const n.Target) bool {
    for (targets) |other| {
        if (below(target.dest, other.dest) != null) return false;
        if (target.item.kind == .supplement and other.item.kind == .ghost and std.mem.eql(u8, target.dest, other.dest)) return false;
    }
    return true;
}

/// `base` is canonical; `work` and each item source are private, same-device
/// staging. Consumes incoming files. Old trees stay in .yassp-backups.
pub fn apply(io: Io, gpa: Allocator, base: Bytes, work: Bytes, targets: []const n.Target, homeurl: bool) !void {
    try validate(targets);
    const home = try Dir.openDirAbsolute(io, base, no_links);
    defer home.close(io);
    const scratch = try Dir.openDirAbsolute(io, work, no_links);
    defer scratch.close(io);
    const swaps = try gpa.alloc(Swap, targets.len);
    defer gpa.free(swaps);
    var count: usize = 0;
    defer for (swaps[0..count]) |swap| swap.parent.close(io);
    for (targets) |*target| {
        if (!isRoot(target, targets)) continue;
        const swap = try locate(io, home, target.dest);
        const shared = for (swaps[0..count]) |s| {
            if (std.mem.eql(u8, s.path, swap.path)) break true;
        } else false;
        defer if (shared) swap.parent.close(io);
        if (!shared) {
            swaps[count] = swap;
            count += 1;
        }
        if ((swap.old != null) != target.exists or (shared and swap.old != null)) return error.InstallConflict;
        var stage: Stage = .{ .io = io, .gpa = gpa, .targets = targets, .root = target, .mode = if (homeurl) .homeurl else .archive };
        try stage.prepare(scratch, swap);
    }
    try publish(io, home, scratch, swaps[0..count]);
}

/// An update is an overlay on one existing package, never a new install.
/// Give the updater only the private merged tree for its checked deletions.
pub fn applyUpdate(io: Io, gpa: Allocator, base: Bytes, work: Bytes, target: n.Target, inode: Io.File.INode, changes: anytype) !void {
    const targets = [_]n.Target{target};
    try validate(&targets);
    const home = try Dir.openDirAbsolute(io, base, no_links);
    defer home.close(io);
    const scratch = try Dir.openDirAbsolute(io, work, no_links);
    defer scratch.close(io);
    var swaps = [_]Swap{try locate(io, home, target.dest)};
    const swap = &swaps[0];
    defer swap.parent.close(io);
    if (swap.old != inode) return error.InstallConflict;
    var stage: Stage = .{ .io = io, .gpa = gpa, .targets = &targets, .root = &targets[0], .mode = .update };
    try stage.prepare(scratch, swap.*);
    {
        const merged = try scratch.openDir(io, target.dest, listing);
        defer merged.close(io);
        try changes.finish(io, merged);
    }

    // A held parent can outlive its original path. Re-walk from the profile
    // before publication, in addition to swapAll's last-moment inode check.
    const current = try Dir.openDirAbsolute(io, base, no_links);
    defer current.close(io);
    const latest = try locate(io, current, target.dest);
    defer latest.parent.close(io);
    if (latest.old != inode or (try current.stat(io)).inode != (try home.stat(io)).inode or
        (try latest.parent.stat(io)).inode != (try swap.parent.stat(io)).inode) return error.InstallConflict;
    try publish(io, home, scratch, &swaps);
}

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,

    fn init() !Fixture {
        var tmp = testing.tmpDir(.{});
        errdefer tmp.cleanup();
        try tmp.dir.createDir(testing.io, "home", .default_dir);
        try tmp.dir.createDir(testing.io, "work", .default_dir);
        return .{ .tmp = tmp, .arena = .init(testing.allocator) };
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn path(f: *Fixture, name: Bytes) !Bytes {
        return f.tmp.dir.realPathFileAlloc(testing.io, name, f.arena.allocator());
    }

    fn put(f: *Fixture, name: Bytes, data: Bytes) !void {
        try f.tmp.dir.createDirPath(testing.io, std.fs.path.dirname(name).?);
        try f.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = data });
    }

    fn expect(f: *Fixture, name: Bytes, data: Bytes) !void {
        var buf: [64]u8 = undefined;
        try testing.expectEqualStrings(data, try f.tmp.dir.readFile(testing.io, name, &buf));
    }

    fn missing(f: *Fixture, name: Bytes) !void {
        try testing.expectError(error.FileNotFound, f.tmp.dir.access(testing.io, name, .{}));
    }

    fn install(f: *Fixture, targets: []const n.Target) !void {
        try apply(testing.io, testing.allocator, try f.path("home"), try f.path("work"), targets, false);
    }
};

test "manual update rejects a parent detached during private preparation" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const ReplaceParent = struct {
        tmp: Dir,

        pub fn finish(self: @This(), io: Io, _: Dir) !void {
            try self.tmp.renamePreserve("home/ghost", self.tmp, "detached", io);
            try self.tmp.createDirPath(io, "home/ghost");
        }
    };
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("home/ghost/g/file", "before");
    try f.put("source/file", "updated");
    const inode = (try f.tmp.dir.statFile(testing.io, "home/ghost/g", .{})).inode;
    const target: n.Target = .{
        .dest = "ghost/g",
        .exists = true,
        .item = .{ .kind = .ghost, .name = "g", .source = try f.path("source") },
    };
    try testing.expectError(error.InstallConflict, applyUpdate(testing.io, testing.allocator, try f.path("home"), try f.path("work"), target, inode, ReplaceParent{ .tmp = f.tmp.dir }));
    try f.expect("detached/g/file", "before");
    try f.missing("home/ghost/g");
    try f.missing("home/.yassp-backups");
}

test "merge keeps saves and executable mode; recovered old version is independent of live data" {
    var f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    try f.put("home/ghost/g/master/a", "before");
    try f.put("home/ghost/g/master/save.dat", "mine");
    try f.put("bundle/MASTER/a", "updated");
    if (Io.File.Permissions.has_executable_bit)
        try f.tmp.dir.setFilePermissions(io, "bundle/MASTER/a", .executable_file, .{});
    try f.install(&.{.{ .dest = "ghost/g", .exists = true, .item = .{
        .kind = .ghost,
        .name = "G",
        .source = try f.path("bundle"),
    } }});
    try f.expect("home/ghost/g/master/a", "updated");
    try f.expect("home/ghost/g/master/save.dat", "mine");
    if (Io.File.Permissions.has_executable_bit) {
        const stat = try f.tmp.dir.statFile(io, "home/ghost/g/master/a", .{});
        try testing.expect(stat.permissions.toMode() & 0o100 != 0);
    }
    try f.put("home/ghost/g/master/save.dat", "later");
    const backups = try f.tmp.dir.openDir(io, "home/.yassp-backups", .{ .iterate = true });
    defer backups.close(io);
    var it = backups.iterate();
    const id = (try it.next(io)).?.name;
    const prefix = try std.mem.concat(f.arena.allocator(), u8, &.{ "home/.yassp-backups/", id, "/ghost/g/master/" });
    try f.expect(try std.mem.concat(f.arena.allocator(), u8, &.{ prefix, "a" }), "before");
    try f.expect(try std.mem.concat(f.arena.allocator(), u8, &.{ prefix, "save.dat" }), "mine");
}

test "retained legacy engine stays older than an incoming engine after merge" {
    var f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const old = "home/ghost/g/ghost/master/shiori.dll";
    const incoming = "bundle/ghost/master/yaya.dll";
    try f.put(old, "old");
    try f.put(incoming, "new");
    const times = [_]i96{ 946684800_123456700, 978307200_000000000 };
    for ([_]Bytes{ old, incoming }, times) |path, time| {
        const file = try f.tmp.dir.openFile(io, path, .{ .mode = .write_only });
        defer file.close(io);
        try setMtime(io, file, .fromNanoseconds(time));
    }
    const before = try f.tmp.dir.statFile(io, old, .{});
    try f.install(&.{.{ .dest = "ghost/g", .exists = true, .item = .{
        .kind = .ghost,
        .name = "G",
        .source = try f.path("bundle"),
    } }});
    const retained = try f.tmp.dir.statFile(io, old, .{});
    const installed = try f.tmp.dir.statFile(io, "home/ghost/g/ghost/master/yaya.dll", .{});
    try testing.expect(retained.mtime.nanoseconds < installed.mtime.nanoseconds);
    try testing.expectEqual(before.mtime.nanoseconds, retained.mtime.nanoseconds);
}

test "Ghost refresh mask protects saved content below bundled Shells with independent refresh policies" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("home/ghost/g/shell/alt/save.dat", "my save");
    try f.put("home/ghost/g/shell/other/sub/save.dat", "other save");
    try f.put("home/ghost/g/shell/other/sub/pose", "chosen pose");
    try f.put("bundle/shell/alt/save.dat", "packaged default");
    try f.put("bundle/shell/other/sub/save.dat", "packaged default");
    try f.put("alt/art", "new art");
    try f.put("other/art", "replacement art");
    try f.install(&.{
        .{ .dest = "ghost/g", .exists = true, .item = .{ .kind = .ghost, .name = "G", .refresh = true, .masks = &.{"SAVE.DAT"}, .source = try f.path("bundle") } },
        .{ .dest = "ghost/g/shell/alt", .exists = true, .item = .{ .kind = .shell, .name = "A", .source = try f.path("alt") } },
        .{ .dest = "ghost/g/shell/other", .exists = true, .item = .{ .kind = .shell, .name = "B", .refresh = true, .masks = &.{"pose"}, .source = try f.path("other") } },
    });
    try f.expect("home/ghost/g/shell/alt/art", "new art");
    try f.expect("home/ghost/g/shell/alt/save.dat", "my save");
    try f.expect("home/ghost/g/shell/other/sub/save.dat", "other save");
    try f.expect("home/ghost/g/shell/other/sub/pose", "chosen pose");
}

test "replacement keeps private root and profile modes after populating a read-only subtree" {
    if (!Io.File.Permissions.has_executable_bit) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const root = "home/ghost/g";
    const profile = root ++ "/ghost/master/profile";
    try f.put(profile ++ "/save", "mine");
    try f.put("bundle/ghost/master/profile/new", "added");
    try f.tmp.dir.setFilePermissions(io, root, .fromMode(0o700), .{});
    try f.tmp.dir.setFilePermissions(io, profile, .fromMode(0o700), .{});
    const old = try f.tmp.dir.openDir(io, root ++ "/ghost", listing);
    defer old.close(io);
    try old.setPermissions(io, .fromMode(0o500));
    defer old.setPermissions(io, .fromMode(0o700)) catch unreachable;
    try f.install(&.{.{ .dest = "ghost/g", .exists = true, .item = .{
        .kind = .ghost,
        .name = "G",
        .source = try f.path("bundle"),
        .refresh = true,
    } }});
    defer f.tmp.dir.setFilePermissions(io, root ++ "/ghost", .fromMode(0o700), .{}) catch unreachable;
    try f.expect(profile ++ "/save", "mine");
    try f.expect(profile ++ "/new", "added");
    for ([_]Bytes{ root, root ++ "/ghost", profile }, [_]u16{ 0o700, 0o500, 0o700 }) |name, expected| {
        const stat = try f.tmp.dir.statFile(io, name, .{});
        try testing.expectEqual(expected, stat.permissions.toMode() & 0o777);
    }
}

test "refresh preserves nested masks and profiles while pruning stale files only inside target" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("home/ghost/g/ghost/master/keep.txt", "dictionary");
    try f.put("home/ghost/g/keep.TXT", "memory");
    try f.put("home/ghost/g/shell/x/profile/wardrobe", "selection");
    try f.put("home/ghost/g/old/unused", "stale");
    try f.put("home/ghost/other/old", "untouched");
    try f.put("bundle/shell/x/profile/wardrobe", "defaults");
    try f.put("bundle/KEEP.txt", "reset");
    try f.put("bundle/install.txt", "current");
    try f.install(&.{.{ .dest = "ghost/g", .exists = true, .item = .{
        .kind = .ghost,
        .name = "G",
        .source = try f.path("bundle"),
        .refresh = true,
        .masks = &.{"KEEP.txt"},
    } }});
    try f.expect("home/ghost/g/ghost/master/keep.txt", "dictionary");
    try f.expect("home/ghost/g/keep.TXT", "memory");
    try f.expect("home/ghost/g/shell/x/profile/wardrobe", "selection");
    try f.expect("home/ghost/g/install.txt", "current");
    try f.missing("home/ghost/g/old");
    try f.expect("home/ghost/other/old", "untouched");
}

test "out of order shell and supplement layer on Ghost, without importing bundled sources or supplement metadata" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("g/install.txt", "parent");
    try f.put("g/ghost/master/dic", "primary");
    try f.put("g/extra/balloon/skin", "balloon");
    try f.put("g/shell/alt/image", "primary");
    try f.put("s/INSTALL.TXT", "supplement");
    try f.put("s/ghost/master/dic", "supplement");
    try f.put("s/shell/alt/image", "supplement");
    try f.put("alt/image", "final");
    try f.put("other/item", "second Ghost");
    try f.install(&.{
        .{ .dest = "ghost/g/shell/alt", .item = .{ .kind = .shell, .name = "A", .source = try f.path("alt") } },
        .{ .dest = "ghost/g", .item = .{ .kind = .supplement, .name = "S", .source = try f.path("s"), .refresh = true } },
        .{ .dest = "ghost/g", .item = .{ .kind = .ghost, .name = "G", .source = try f.path("g"), .exclude = &.{"extra/balloon"} } },
        .{ .dest = "balloon/skin", .item = .{ .kind = .balloon, .name = "B", .source = try f.path("g/extra/balloon") } },
        .{ .dest = "ghost/other", .item = .{ .kind = .ghost, .name = "O", .source = try f.path("other") } },
    });
    try f.expect("home/ghost/g/install.txt", "parent");
    try f.expect("home/ghost/g/ghost/master/dic", "supplement");
    try f.expect("home/ghost/g/shell/alt/image", "final");
    try f.expect("home/ghost/other/item", "second Ghost");
    try f.expect("home/balloon/skin/skin", "balloon");
    try f.missing("home/ghost/g/extra/balloon");
}

test "supplement mounts at a case-folded Ghost subdirectory without replacing manifests or saved profiles" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("home/ghost/g/install.txt", "original");
    try f.put("home/ghost/g/Ghost/Master/install.txt", "engine");
    try f.put("home/ghost/g/Ghost/Master/Save.dat", "saved");
    try f.put("home/ghost/g/Ghost/Master/Profile/data", "mine");
    try f.put("home/ghost/g/Ghost/Master/Data/dic", "old");
    try f.put("pack/INSTALL.TXT", "supplement");
    try f.put("pack/data/dic", "installed");
    try f.put("pack/data/install.txt", "nested");
    try f.put("pack/profile/data", "default");
    try f.put("pack/img/icon", "image");
    try f.put("pack/extra/balloon/skin", "skin");
    try f.install(&.{.{ .dest = "ghost/g", .exists = true, .item = .{
        .kind = .supplement,
        .name = "pack",
        .directory = "ghost/master",
        .source = try f.path("pack"),
        .refresh = true,
        .exclude = &.{"extra/balloon"},
    } }});
    try f.expect("home/ghost/g/install.txt", "original");
    try f.expect("home/ghost/g/Ghost/Master/install.txt", "engine");
    try f.expect("home/ghost/g/Ghost/Master/Data/dic", "installed");
    try f.expect("home/ghost/g/Ghost/Master/Data/install.txt", "nested");
    try f.expect("home/ghost/g/Ghost/Master/img/icon", "image");
    try f.expect("home/ghost/g/Ghost/Master/Profile/data", "mine");
    try f.expect("home/ghost/g/Ghost/Master/Save.dat", "saved");
    try f.missing("home/ghost/g/Ghost/Master/extra/balloon");
    try f.missing("home/ghost/g/data");
    try f.missing("home/ghost/g/img");
}

test "mounted supplement creates missing subdirectories alongside a bundled Ghost and shell" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("base/ghost/master/descript.txt", "Ghost");
    try f.put("addon/install.txt", "supplement");
    try f.put("addon/item", "bonus");
    try f.put("shell/image", "shell");
    try f.install(&.{
        .{ .dest = "ghost/g", .item = .{ .kind = .supplement, .name = "S", .directory = "Ghost/Master/new/dir", .source = try f.path("addon") } },
        .{ .dest = "ghost/g/shell/extra", .item = .{ .kind = .shell, .name = "alt", .source = try f.path("shell") } },
        .{ .dest = "ghost/g", .item = .{ .kind = .ghost, .name = "G", .source = try f.path("base") } },
    });
    try f.expect("home/ghost/g/ghost/master/descript.txt", "Ghost");
    try f.expect("home/ghost/g/ghost/master/new/dir/item", "bonus");
    try f.expect("home/ghost/g/shell/extra/image", "shell");
    try f.missing("home/ghost/g/ghost/master/new/dir/install.txt");
}

test "supplement directory cannot escape the selected Ghost" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("home/ghost/g/install.txt", "original");
    try f.put("pack/item", "payload");
    const src = try f.path("pack");
    for ([_]Bytes{ "../other", "ghost/../../other", src, "C:/other", "ghost\\master", "ghost//master" }) |mount| {
        try testing.expectError(error.InvalidPath, f.install(&.{.{ .dest = "ghost/g", .exists = true, .item = .{
            .kind = .supplement,
            .name = "pack",
            .directory = mount,
            .source = src,
        } }}));
    }
    try f.expect("pack/item", "payload");
    try f.expect("home/ghost/g/install.txt", "original");
    try f.missing("home/.yassp-backups");
}

test "supplement cannot reset Ghost; only the explicitly refreshed child shell is pruned" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("home/ghost/g/install.txt", "original");
    try f.put("home/ghost/g/shell/alt/old", "obsolete");
    try f.put("home/ghost/g/shell/alt/keep", "saved");
    try f.put("home/ghost/g/shell/other/image", "unrelated");
    try f.put("extra/Shell/Alt/nested/stale", "transient");
    try f.put("extra/install.txt", "supplement");
    try f.put("new/image", "new");
    try f.put("more/image", "added");
    try f.install(&.{
        .{ .dest = "ghost/g/shell/alt", .exists = true, .item = .{ .kind = .shell, .name = "alt", .source = try f.path("new"), .refresh = true, .masks = &.{"keep"} } },
        .{ .dest = "ghost/g", .exists = true, .item = .{ .kind = .supplement, .name = "extra", .source = try f.path("extra"), .refresh = true } },
        .{ .dest = "ghost/g/shell/more", .item = .{ .kind = .shell, .name = "more", .source = try f.path("more") } },
    });
    try f.expect("home/ghost/g/install.txt", "original");
    try f.expect("home/ghost/g/shell/alt/keep", "saved");
    try f.expect("home/ghost/g/shell/alt/image", "new");
    try f.expect("home/ghost/g/shell/other/image", "unrelated");
    try f.expect("home/ghost/g/shell/more/image", "added");
    try f.missing("home/ghost/g/shell/alt/old");
    try f.missing("home/ghost/g/shell/alt/nested");
}

test "invalid destinations and shared payloads fail before consuming the first source" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("bundle/file", "payload");
    const item: n.Item = .{ .kind = .ghost, .name = "G", .source = try f.path("bundle") };
    try testing.expectError(error.InvalidPath, f.install(&.{.{ .dest = "ghost/../other", .item = item }}));
    try testing.expectError(error.OverlappingSource, f.install(&.{
        .{ .dest = "ghost/first", .item = item },
        .{ .dest = "ghost/second", .item = item },
    }));
    try f.expect("bundle/file", "payload");
    try f.missing("home/ghost");
}

test "symlink in second destination aborts entire batch before publishing or backing up" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("home/ghost/g/item", "live");
    try f.put("home/balloon/b/item", "other");
    try f.tmp.dir.symLink(testing.io, "../../../ghost/g", "home/balloon/b/link", .{ .is_directory = true });
    try f.put("one/item", "new");
    try f.put("two/item", "new");
    try testing.expectError(error.InvalidFileType, f.install(&.{
        .{ .dest = "ghost/g", .exists = true, .item = .{ .kind = .ghost, .name = "G", .source = try f.path("one") } },
        .{ .dest = "balloon/b", .exists = true, .item = .{ .kind = .balloon, .name = "B", .source = try f.path("two"), .refresh = true } },
    }));
    try f.expect("home/ghost/g/item", "live");
    try f.expect("home/balloon/b/item", "other");
    try f.missing("home/.yassp-backups");
}

test "failed final publication restores both original branches and withdraws a new branch" {
    var f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    try f.put("home/ghost/g/item", "before");
    try f.put("home/balloon/b/item", "untouched");
    try f.put("work/ghost/g/item", "after");
    try f.put("work/plugin/new/item", "new");
    // The last prepared branch has disappeared, so its publish fails after backup.
    const home = try f.tmp.dir.openDir(io, "home", .{});
    defer home.close(io);
    const work = try f.tmp.dir.openDir(io, "work", .{});
    defer work.close(io);
    var swaps: [3]Swap = undefined;
    var count: usize = 0;
    defer for (swaps[0..count]) |swap| swap.parent.close(io);
    for ([_]Bytes{ "ghost/g", "plugin/new", "balloon/b" }) |dest| {
        swaps[count] = try locate(io, home, dest);
        count += 1;
    }
    try testing.expectError(error.FileNotFound, publish(io, home, work, &swaps));
    try f.expect("home/ghost/g/item", "before");
    try f.expect("home/balloon/b/item", "untouched");
    try f.missing("home/plugin");
}
