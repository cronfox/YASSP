const std = @import("std");
const n = @import("types.zig");
const charset = @import("../charset.zig");
const library = @import("../library.zig");
const fold = @import("../filename.zig").fold;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = n.Bytes;
const testing = std.testing;

const Name = [Io.Dir.max_name_bytes]u8;
// groups/<group>/ghost/<owner>/shell/<shell>
const max_parts = 6;
const FoldedPath = [max_parts * 255 + max_parts - 1]u16;

// Resolve components individually. Even an exact match is ambiguous if there
// is another spelling that would address the same directory on Windows.
fn child(io: Io, dir: Io.Dir, name: Bytes, kind: Io.File.Kind, buffer: *Name) !?Bytes {
    var storage = std.heap.FixedBufferAllocator.init(buffer);
    const actual = library.childName(io, storage.allocator(), dir, name) catch |err| switch (err) {
        error.AmbiguousPath => return error.AmbiguousTarget,
        error.FileNotFound => {
            if (@import("builtin").os.tag != .windows) return null;
            // A DOS short name can address a file absent from the long-name listing.
            _ = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |stat_err| switch (stat_err) {
                error.FileNotFound => return null,
                else => return stat_err,
            };
            return error.UnsafePath;
        },
        else => return err,
    };
    if (!n.component(actual)) return error.UnsafePath;
    const stat = try dir.statFile(io, actual, .{ .follow_symlinks = false });
    if (stat.kind != kind) return error.UnsafePath;
    return actual;
}

const open_options: Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };

fn destination(io: Io, a: Allocator, profile: Io.Dir, item: n.Item, parts: []const Bytes) !n.Target {
    var names: [max_parts]Name = undefined;
    var actual: [max_parts]Bytes = undefined;
    var nested: ?Io.Dir = null;
    defer if (nested) |d| d.close(io);
    var exists = true;
    for (parts, 0..) |part, i| {
        if (!n.component(part)) return error.UnsafePath;
        actual[i] = part;
        if (!exists) continue;
        const parent = nested orelse profile;
        actual[i] = try child(io, parent, part, .directory, &names[i]) orelse {
            exists = false;
            continue;
        };
        if (i + 1 < parts.len) {
            const next = try parent.openDir(io, actual[i], open_options);
            if (nested) |d| d.close(io);
            nested = next;
        }
    }
    return .{ .item = item, .dest = try std.mem.join(a, "/", actual[0..parts.len]), .exists = exists };
}

const Identity = struct {
    sakura: Bytes = "",
    aliases: Bytes = "",

    // Match the literal display escapes used by the Ghost catalog, but do
    // not use its package-title fallback for a missing sakura.name.
    fn named(self: Identity, wanted: Bytes) bool {
        var name = self.sakura;
        for (wanted) |byte| {
            if (name.len == 0) return false;
            if (name.len > 1 and name[0] == '\\' and (name[1] == '\\' or name[1] == '%')) name = name[1..];
            if (name[0] != byte) return false;
            name = name[1..];
        }
        return name.len == 0;
    }

    fn accepts(self: Identity, wanted: Bytes) bool {
        if (wanted.len == 0) return false;
        if (self.named(wanted)) return true;
        var aliases = std.mem.splitScalar(u8, self.aliases, ',');
        while (aliases.next()) |alias| {
            if (std.mem.eql(u8, std.mem.trim(u8, alias, " \t"), wanted)) return true;
        }
        return false;
    }
};

fn subdir(io: Io, root: Io.Dir, name: Bytes) !Io.Dir {
    var buf: Name = undefined;
    const actual = try child(io, root, name, .directory, &buf) orelse return error.FileNotFound;
    return root.openDir(io, actual, open_options);
}

// Read the descriptor, not the Ghost loader: installation must not resolve a
// SHIORI, interpret command lines or depend on a particular installed shell.
fn descriptor(io: Io, scratch: Allocator, root: Io.Dir, folder: Bytes) !Identity {
    const ghost = try subdir(io, root, "ghost");
    defer ghost.close(io);
    const master = try subdir(io, ghost, folder);
    defer master.close(io);
    var buf: Name = undefined;
    const file_name = try child(io, master, "descript.txt", .file, &buf) orelse return error.FileNotFound;
    const file = try master.openFile(io, file_name, .{ .follow_symlinks = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.size > 4 * 1024 * 1024) return error.FileTooBig;
    const bytes = try scratch.alloc(u8, @intCast(stat.size));
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.EndOfStream;
    var lines = std.mem.tokenizeAny(u8, try charset.text(scratch, bytes), "\r\n");
    var identity: Identity = .{};
    var declared_type: ?Bytes = null;
    while (lines.next()) |line| {
        const field, const raw = std.mem.cutScalar(u8, line, ',') orelse continue;
        const key = std.mem.trim(u8, field, " \t");
        const value = std.mem.trim(u8, raw, " \t");
        if (value.len == 0) continue;
        if (std.ascii.eqlIgnoreCase(key, "sakura.name")) identity.sakura = value;
        if (std.ascii.eqlIgnoreCase(key, "install.accept")) identity.aliases = value;
        if (std.ascii.eqlIgnoreCase(key, "type")) declared_type = value;
    }
    try library.GhostFolder.checkType(folder, declared_type);
    return identity;
}

const Owner = struct {
    folder: Bytes,
    descriptor_folder: Bytes = "master",
    group: Bytes = "",
    installed: bool,
    staged: ?n.Item = null,

    fn identity(self: Owner, io: Io, scratch: Allocator, profile: Io.Dir) !?Identity {
        if (self.staged) |item| {
            const dir = try Io.Dir.openDirAbsolute(io, item.source, open_options);
            defer dir.close(io);
            if (descriptor(io, scratch, dir, "master")) |data| return data else |err| {
                if (err != error.FileNotFound) return err;
                // A merge with no new descriptor keeps the existing identity.
                if (item.refresh) return null;
            }
        }
        if (!self.installed) return null;
        const scope = if (self.group.len == 0) profile else blk: {
            const groups = try subdir(io, profile, "groups");
            defer groups.close(io);
            break :blk try groups.openDir(io, self.group, open_options);
        };
        defer if (self.group.len != 0) scope.close(io);
        const ghosts = try subdir(io, scope, "ghost");
        defer ghosts.close(io);
        const root = try ghosts.openDir(io, self.folder, open_options);
        defer root.close(io);
        return try descriptor(io, scratch, root, self.descriptor_folder);
    }
};

fn pair(io: Io, gpa: Allocator, a: Allocator, profile: Io.Dir, base: Bytes, targets: []n.Target, preferred: ?Bytes) !void {
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const temp = pool.allocator();
    var owners: std.ArrayList(Owner) = .empty;
    for (try library.list(io, temp, base, .ghost)) |pack| {
        if (preferred) |path| if (!library.samePath(path, pack.path)) continue;
        const scope = std.fs.path.dirname(std.fs.path.dirname(pack.path).?).?;
        const group = if (library.samePath(scope, base)) "" else std.fs.path.basename(scope);
        try owners.append(temp, .{ .folder = pack.folder, .descriptor_folder = std.fs.path.basename(pack.ghost_dir), .group = group, .installed = true });
    }
    // A preferred path is an installed-only selector, never a path to open.
    // A different running Ghost must be rerouted explicitly by the caller.
    if (preferred != null and owners.items.len == 0) return error.GhostNotFound;
    for (targets) |target| {
        if (target.item.kind != .ghost) continue;
        const folder = std.fs.path.basename(target.dest);
        for (owners.items) |*owner| {
            // Staged Ghosts are always installed in the base profile.
            if (owner.group.len != 0 or !std.mem.eql(u8, owner.folder, folder)) continue;
            owner.staged = target.item;
            break;
        } else if (preferred == null) {
            try owners.append(temp, .{ .folder = folder, .installed = false, .staged = target.item });
        }
    }

    const choices = try temp.alloc(?*const Owner, targets.len);
    @memset(choices, null);
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var available = false;
    for (owners.items) |*owner| {
        defer _ = scratch.reset(.retain_capacity);
        const identity = try owner.identity(io, scratch.allocator(), profile) orelse continue;
        available = true;
        for (targets, choices) |target, *choice| {
            const item = target.item;
            if (item.kind != .shell and item.kind != .supplement) continue;
            if (item.accept) |wanted| {
                if (!identity.accepts(wanted)) continue;
            } else if (item.kind == .supplement and preferred == null) return error.AmbiguousTarget;
            if (choice.* != null) return error.AmbiguousTarget;
            choice.* = owner;
        }
    }
    if (!available) return error.GhostNotFound;
    for (targets, choices) |*target, choice| {
        const item = target.item;
        if (item.kind != .shell and item.kind != .supplement) continue;
        const owner = choice orelse return error.InstallRefused;
        const parts = [_]Bytes{ "groups", owner.group, "ghost", owner.folder, "shell", item.directory };
        const start: usize = if (owner.group.len == 0) 2 else 0;
        const end: usize = if (item.kind == .shell) parts.len else parts.len - 2;
        target.* = try destination(io, a, profile, item, parts[start..end]);
    }
}

// The only possible cross-kind overlaps by construction are an additive
// supplement at a Ghost root and distinct shells beneath that root.
fn rejectDuplicate(previous: []const n.Target, target: n.Target) !void {
    var key_buf: FoldedPath = undefined;
    const key = try fold(target.dest, &key_buf);
    for (previous) |other| {
        if (other.item.kind != target.item.kind) continue;
        var buf: FoldedPath = undefined;
        if (std.mem.eql(u16, key, try fold(other.dest, &buf))) return error.AmbiguousTarget;
    }
}

/// Select profile-relative destinations without creating anything. Preserve
/// manifest order even when a shell precedes its Ghost in a package.
pub fn resolve(io: Io, gpa: Allocator, a: Allocator, base: Bytes, plan: n.Plan, preferred: ?Bytes) ![]const n.Target {
    const profile = try Io.Dir.openDirAbsolute(io, base, open_options);
    defer profile.close(io);
    const targets = try a.alloc(n.Target, plan.items.len);
    var addons = false;
    for (plan.items, targets, 0..) |item, *target, i| {
        const parts: []const Bytes = switch (item.kind) {
            .ghost, .balloon, .headline, .plugin => &.{ @tagName(item.kind), item.directory },
            .language => &.{ "data", "language", item.directory },
            .calendar_skin => &.{ "calendar", "skin", item.directory },
            .calendar_plugin => &.{ "calendar", "plugin", item.directory },
            .shell, .supplement => {
                addons = true;
                target.* = .{ .item = item, .dest = "" };
                continue;
            },
        };
        target.* = try destination(io, a, profile, item, parts);
        try rejectDuplicate(targets[0..i], target.*);
    }
    if (addons) {
        try pair(io, gpa, a, profile, base, targets, preferred);
        for (targets, 0..) |target, i| {
            if (target.item.kind == .shell or target.item.kind == .supplement)
                try rejectDuplicate(targets[0..i], target);
        }
    }
    return targets;
}

fn fixture(dir: Io.Dir, comptime folder: Bytes, text: Bytes) !void {
    try dir.createDirPath(testing.io, folder ++ "/ghost/master");
    try dir.writeFile(testing.io, .{ .sub_path = folder ++ "/ghost/master/descript.txt", .data = text });
}

test "NAR targets preserve directory spelling and distinguish calendar and language roots" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "Balloon/Étoile");
    try tmp.dir.createDirPath(io, "Calendar/Skin");
    const result = try resolve(io, testing.allocator, a, base, .{ .items = &.{
        .{ .kind = .balloon, .directory = "étoile", .name = "Star", .source = base },
        .{ .kind = .calendar_skin, .directory = "desk", .name = "Desk", .source = base },
        .{ .kind = .calendar_plugin, .directory = "desk", .name = "Desk", .source = base },
        .{ .kind = .language, .directory = "English", .name = "English", .source = base },
        .{ .kind = .headline, .directory = "news", .name = "News", .source = base },
        .{ .kind = .plugin, .directory = "news", .name = "News", .source = base },
    } }, null);
    try testing.expect(result[0].exists);
    try testing.expectEqualStrings("Balloon/Étoile", result[0].dest);
    try testing.expect(!result[1].exists);
    try testing.expectEqualStrings("Calendar/Skin/desk", result[1].dest);
    try testing.expectEqualStrings("Calendar/plugin/desk", result[2].dest);
    try testing.expectEqualStrings("data/language/English", result[3].dest);
    try testing.expectEqualStrings("headline/news", result[4].dest);
    try testing.expectEqualStrings("plugin/news", result[5].dest);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "Calendar/plugin", .{}));
}

test "NAR targets accept sakura and aliases but never titles or a different preferred Ghost" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const first = try std.fs.path.join(a, &.{ base, "ghost", "First" });
    var shell = n.Item{ .kind = .shell, .name = "Blue", .directory = "blue", .accept = "い", .source = base };
    const plan = n.Plan{ .items = &.{shell} };
    try testing.expectError(error.GhostNotFound, resolve(io, testing.allocator, a, base, plan, null));
    try fixture(tmp.dir, "ghost/First", "charset,Shift_JIS\nname,Title\nsakura.name,One\nINSTALL.accept,Old, \x82\xa2 , Shared\n");
    try fixture(tmp.dir, "ghost/Second", "name,Other\nsakura.name,Two\ninstall.accept,Shared\n");
    try fixture(tmp.dir, "ghost/Third", "name,Third\nsakura.name,Ten\\%\n");
    try tmp.dir.createDirPath(io, "ghost/Named/ghost/Other");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/Named/ghost/Other/descript.txt", .data = "type,ghost\nname,Variant\nsakura.name,Night\n" });
    try tmp.dir.createDirPath(io, "ghost/First/ShEll/BLUE");
    const result = try resolve(io, testing.allocator, a, base, plan, null);
    try testing.expectEqualStrings("ghost/First/ShEll/BLUE", result[0].dest);
    try testing.expect(result[0].exists);
    shell.accept = "Two";
    try testing.expectError(error.InstallRefused, resolve(io, testing.allocator, a, base, .{ .items = &.{shell} }, first));
    try testing.expectError(error.GhostNotFound, resolve(io, testing.allocator, a, base, .{ .items = &.{shell} }, base));
    shell.accept = "Ten%";
    const escaped = try resolve(io, testing.allocator, a, base, .{ .items = &.{shell} }, null);
    try testing.expectEqualStrings("ghost/Third/shell/blue", escaped[0].dest);
    shell.accept = "Night";
    const named = try resolve(io, testing.allocator, a, base, .{ .items = &.{shell} }, null);
    try testing.expectEqualStrings("ghost/Named/shell/blue", named[0].dest);
    shell.accept = "Title";
    try testing.expectError(error.InstallRefused, resolve(io, testing.allocator, a, base, .{ .items = &.{shell} }, null));
    shell.accept = "Shared";
    try testing.expectError(error.AmbiguousTarget, resolve(io, testing.allocator, a, base, .{ .items = &.{shell} }, null));
    const preferred = try resolve(io, testing.allocator, a, base, .{ .items = &.{shell} }, first);
    try testing.expectEqualStrings("ghost/First/ShEll/BLUE", preferred[0].dest);
}

test "NAR targets preserve mixed-case installed Ghost and shell paths when matching aliases" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "GHOST/Fox/Ghost/Master");
    try tmp.dir.writeFile(io, .{
        .sub_path = "GHOST/Fox/Ghost/Master/DESCRIPT.TXT",
        .data = "name,Fox Family\nsakura.name,Alice\ninstall.accept,Kit\n",
    });
    try tmp.dir.createDirPath(io, "GHOST/Fox/ShEll/Red");
    const owner = try std.fs.path.join(a, &.{ base, "GHOST", "Fox" });
    const targets = try resolve(io, testing.allocator, a, base, .{ .items = &.{
        .{ .kind = .shell, .source = base, .name = "Red", .directory = "red", .accept = "Kit" },
        .{ .kind = .supplement, .source = base, .name = "Patch", .accept = "Alice" },
    } }, owner);
    try testing.expectEqualStrings("GHOST/Fox/ShEll/Red", targets[0].dest);
    try testing.expectEqualStrings("GHOST/Fox", targets[1].dest);
    try testing.expect(targets[0].exists and targets[1].exists);
}

test "NAR targets keep a grouped owner distinct from a same-folder staged Ghost" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "groups/Shelf/ghost/Book", "name,Stored\nsakura.name,Original\ninstall.accept,Both");
    try fixture(tmp.dir, "incoming", "name,Updated\nsakura.name,New\ninstall.accept,Both");
    const source = try std.fs.path.join(a, &.{ base, "incoming" });
    const ghost = n.Item{ .kind = .ghost, .source = source, .name = "Updated", .directory = "Book" };
    const shell = n.Item{ .kind = .shell, .source = base, .name = "Cover", .directory = "cover", .accept = "Original" };
    const patch = n.Item{ .kind = .supplement, .source = base, .name = "Patch", .accept = "Both" };
    const targets = try resolve(io, testing.allocator, a, base, .{ .items = &.{ shell, ghost } }, null);
    try testing.expectEqualStrings("groups/Shelf/ghost/Book/shell/cover", targets[0].dest);
    try testing.expectEqualStrings("ghost/Book", targets[1].dest);
    try testing.expectError(error.AmbiguousTarget, resolve(io, testing.allocator, a, base, .{ .items = &.{ ghost, patch } }, null));
}

test "NAR targets require an installed explicit owner for unnamed supplements" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "ghost/owner", "name,Package\nsakura.name,One");
    const owner = try std.fs.path.join(a, &.{ base, "ghost", "owner" });
    const plan = n.Plan{ .items = &.{.{ .kind = .supplement, .source = base, .name = "Patch" }} };
    try testing.expectError(error.AmbiguousTarget, resolve(io, testing.allocator, a, base, plan, null));
    const chosen = try resolve(io, testing.allocator, a, base, plan, owner);
    try testing.expectEqualStrings("ghost/owner", chosen[0].dest);
    try testing.expect(chosen[0].exists);
}

test "NAR targets pair add-ons before their bundled Ghost and replace stale aliases on update" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "ghost/Receiver", "name,Running\nsakura.name,Unrelated\n");
    try fixture(tmp.dir, "staged", "name,Package\nsakura.name,Alice\ninstall.accept,Older\n");
    const source = try std.fs.path.join(a, &.{ base, "staged" });
    const ghost = n.Item{ .kind = .ghost, .directory = "Owner", .name = "Package", .source = source };
    const shell = n.Item{ .kind = .shell, .directory = "summer", .name = "Summer", .accept = "Alice", .source = base };
    var patch = n.Item{ .kind = .supplement, .name = "Patch", .accept = "Older", .source = base };
    const plan = n.Plan{ .items = &.{ shell, patch, ghost } };
    const fresh = try resolve(io, testing.allocator, a, base, plan, null);
    try testing.expectEqualStrings("ghost/Owner/shell/summer", fresh[0].dest);
    try testing.expectEqualStrings("ghost/Owner", fresh[1].dest);
    try testing.expectEqualStrings("ghost/Owner", fresh[2].dest);
    try testing.expect(!fresh[1].exists);
    try fixture(tmp.dir, "ghost/OWNER", "name,Old\nsakura.name,Alice\ninstall.accept,Stale\n");
    const updated = try resolve(io, testing.allocator, a, base, plan, null);
    try testing.expectEqualStrings("ghost/OWNER/shell/summer", updated[0].dest);
    try testing.expect(updated[1].exists and updated[2].exists);
    patch.accept = "Stale";
    try testing.expectError(error.InstallRefused, resolve(io, testing.allocator, a, base, .{ .items = &.{ ghost, patch } }, null));
    try testing.expectError(error.AmbiguousTarget, resolve(io, testing.allocator, a, base, .{ .items = &.{ shell, ghost, shell } }, null));
}

test "NAR targets reject unsafe components, folded duplicates, files and linked ancestors" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var plugin = n.Item{ .kind = .plugin, .directory = "../bad", .name = "Plugin", .source = base };
    try testing.expectError(error.UnsafePath, resolve(io, testing.allocator, a, base, .{ .items = &.{plugin} }, null));
    plugin.directory = "Étoile";
    var other = plugin;
    other.directory = "étoile";
    try testing.expectError(error.AmbiguousTarget, resolve(io, testing.allocator, a, base, .{ .items = &.{ plugin, other } }, null));
    try tmp.dir.createDirPath(io, "plugin");
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/Étoile", .data = "keep" });
    try testing.expectError(error.UnsafePath, resolve(io, testing.allocator, a, base, .{ .items = &.{other} }, null));
    if (@import("builtin").os.tag == .linux) {
        try tmp.dir.symLink(io, "../", "plugin/link", .{ .is_directory = true });
        plugin.directory = "LINK";
        try testing.expectError(error.UnsafePath, resolve(io, testing.allocator, a, base, .{ .items = &.{plugin} }, null));
        try fixture(tmp.dir, "ghost/G", "name,G\nsakura.name,Owner");
        try tmp.dir.symLink(io, "../..", "ghost/G/Shell", .{ .is_directory = true });
        const shell = n.Item{ .kind = .shell, .directory = "red", .name = "Red", .source = base };
        try testing.expectError(error.UnsafePath, resolve(io, testing.allocator, a, base, .{ .items = &.{shell} }, null));
        try tmp.dir.createDirPath(io, "plugin/A");
        try tmp.dir.createDirPath(io, "plugin/a");
        plugin.directory = "A";
        try testing.expectError(error.AmbiguousTarget, resolve(io, testing.allocator, a, base, .{ .items = &.{plugin} }, null));
    }
}
