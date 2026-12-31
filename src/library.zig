//! Profile selection, descriptor-only discovery and per-profile launch history.
const std = @import("std");
const builtin = @import("builtin");
const charset = @import("charset.zig");
const personal = @import("settings/personal.zig");
const fold = @import("filename.zig").fold;
const t = @import("live_types.zig");
const n = @import("nar/types.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const Env = std.process.Environ.Map;
const path = std.fs.path;
const testing = std.testing;

fn absolute(value: Bytes, comptime os: std.Target.Os.Tag) bool {
    if (os != .windows) return path.isAbsolutePosix(value);
    return switch (path.getWin32PathType(u8, value)) {
        .drive_absolute, .unc_absolute, .local_device => true,
        else => false,
    };
}

fn installed(a: Allocator, env: *const Env, comptime os: std.Target.Os.Tag) !Bytes {
    if (os == .windows) {
        const roaming = env.get("APPDATA") orelse return error.InvalidDataRoot;
        if (!absolute(roaming, os)) return error.InvalidDataRoot;
        return std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, roaming, "\\/"), "\\YASSP" });
    }
    if (os != .macos) {
        if (env.get("XDG_DATA_HOME")) |xdg| {
            if (absolute(xdg, os)) return std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, xdg, "/"), "/YASSP" });
        }
    }
    const home = env.get("HOME") orelse return error.InvalidDataRoot;
    if (!absolute(home, os)) return error.InvalidDataRoot;
    const suffix = if (os == .macos) "/Library/Application Support/YASSP" else "/.local/share/YASSP";
    return std.mem.concat(a, u8, &.{ std.mem.trimEnd(u8, home, "/"), suffix });
}

fn portable(io: Io, a: Allocator, dir: Bytes) !bool {
    const marker = try path.join(a, &.{ dir, ".portable" });
    defer a.free(marker);
    const stat = Io.Dir.cwd().statFile(io, marker, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return false,
        else => return err,
    };
    return stat.kind == .file;
}

/// Resolve the profile location without creating it, e.g. for read-only
/// discovery. Use the executable's actual path, never argv[0] or the CWD.
pub fn dataLocation(io: Io, a: Allocator, exe: Bytes, env: *const Env) !Bytes {
    const custom = env.get("YASSP_HOME") orelse "";
    if (custom.len != 0) {
        if (!absolute(custom, builtin.os.tag)) return error.InvalidDataRoot;
        return a.dupe(u8, custom);
    }
    if (absolute(exe, builtin.os.tag)) {
        const dir = path.dirname(exe) orelse return error.InvalidDataRoot;
        if (try portable(io, a, dir)) return a.dupe(u8, dir);
    }
    return installed(a, env, builtin.os.tag);
}

pub fn dataRoot(io: Io, a: Allocator, exe: Bytes, env: *const Env) !Bytes {
    const root = try dataLocation(io, a, exe, env);
    defer a.free(root);
    return openProfile(io, a, root);
}

pub fn openProfile(io: Io, a: Allocator, root: Bytes) !Bytes {
    if (!absolute(root, builtin.os.tag)) return error.InvalidDataRoot;
    // createDirPath alone rejects an existing symlink at the final component.
    const dir = try Io.Dir.cwd().createDirPathOpen(io, root, .{});
    defer dir.close(io);
    return dir.realPathFileAlloc(io, ".", a);
}

const Kind = enum { ghost, balloon, shell };
const file_limit = 4 * 1024 * 1024;
const dir_options: Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };

/// Resolve a single component in an iterable directory. The returned spelling
/// is the only allocation. Even an exact match must be unique under Windows
/// ordinal folding, so discovery and installation cannot pick different paths.
pub fn childName(io: Io, a: Allocator, dir: Io.Dir, name: Bytes) !Bytes {
    var key_buf: [Io.Dir.max_name_bytes]u16 = undefined;
    const key = try fold(name, &key_buf);
    var found: ?Bytes = null;
    errdefer if (found) |actual| a.free(actual);
    var kind: Io.File.Kind = .unknown;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        var buf: [Io.Dir.max_name_bytes]u16 = undefined;
        const candidate = fold(entry.name, &buf) catch continue;
        if (!std.mem.eql(u16, key, candidate)) continue;
        if (found != null) return error.AmbiguousPath;
        found = try a.dupe(u8, entry.name);
        kind = entry.kind;
    }
    const actual = found orelse return error.FileNotFound;
    if (kind == .unknown) kind = (try dir.statFile(io, actual, .{ .follow_symlinks = false })).kind;
    if (kind == .sym_link) return error.UnsafePath;
    return actual;
}

pub fn readRegular(io: Io, a: Allocator, dir: Io.Dir, name: Bytes) !Bytes {
    const stat = try dir.statFile(io, name, .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.nlink > 1) return error.InvalidFileType;
    if (stat.size > file_limit) return error.FileTooBig;
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false });
    defer file.close(io);
    const bytes = try a.alloc(u8, @intCast(stat.size));
    errdefer a.free(bytes);
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.EndOfStream;
    return bytes;
}

pub fn descriptor(io: Io, scratch: Allocator, dir: Io.Dir) !Bytes {
    return readRegular(io, scratch, dir, try childName(io, scratch, dir, "descript.txt"));
}

// Never look for individual files in sibling Ghosts. An existing master
// directory is authoritative, including when its descriptor is broken.
fn namedFolder(io: Io, a: Allocator, root: Io.Dir, ghost: Io.Dir) !Bytes {
    // A direct module or other package's own descriptor takes precedence
    // over any nested example Ghost. The caller can still open it directly.
    if (childName(io, a, root, "descript.txt")) |_| return error.FileNotFound else |err| {
        if (err != error.FileNotFound) return err;
    }
    var found: ?Bytes = null;
    var buf: [255]u8 = undefined;
    var it = ghost.iterate();
    while (try it.next(io)) |entry| {
        if ((entry.kind != .directory and entry.kind != .unknown) or !n.component(entry.name)) continue;
        const sub = try openChild(io, ghost, entry.name) orelse continue;
        defer sub.close(io);
        _ = childName(io, a, sub, "descript.txt") catch |err| switch (err) {
            error.FileNotFound => continue,
            else => return err,
        };
        if (found != null) return error.AmbiguousPath;
        @memcpy(buf[0..entry.name.len], entry.name);
        found = buf[0..entry.name.len];
    }
    // Reject collisions with files, links and folders without a descriptor.
    return childName(io, a, ghost, found orelse return error.FileNotFound);
}

pub const GhostFolder = struct {
    relative: Bytes,
    dir: Io.Dir,

    pub fn checkType(folder: Bytes, declared: ?Bytes) !void {
        if (!std.ascii.eqlIgnoreCase(path.basename(folder), "master") and !std.ascii.eqlIgnoreCase(declared orelse "", "ghost"))
            return error.InvalidDescriptor;
    }

    pub fn open(io: Io, scratch: Allocator, dir: Io.Dir) !GhostFolder {
        const parent = try childName(io, scratch, dir, "ghost");
        const ghost = try dir.openDir(io, parent, dir_options);
        defer ghost.close(io);
        const folder = childName(io, scratch, ghost, "master") catch |err| switch (err) {
            error.FileNotFound => try namedFolder(io, scratch, dir, ghost),
            else => return err,
        };
        return .{
            .relative = try path.join(scratch, &.{ parent, folder }),
            .dir = try ghost.openDir(io, folder, dir_options),
        };
    }
};

pub fn ghostDescriptor(io: Io, scratch: Allocator, dir: Io.Dir) !Bytes {
    const source = try GhostFolder.open(io, scratch, dir);
    defer source.dir.close(io);
    return descriptor(io, scratch, source.dir);
}

// Preserve literal name escapes just as the full Ghost loader does.
fn display(a: Allocator, value: Bytes) !Bytes {
    const text = try a.dupe(u8, value);
    var i = std.mem.findScalar(u8, value, '\\') orelse return text;
    var len = i;
    while (i < text.len) : (i += 1) {
        if (text[i] == '\\' and i + 1 < text.len and (text[i + 1] == '\\' or text[i + 1] == '%')) i += 1;
        text[len] = text[i];
        len += 1;
    }
    return text[0..len];
}

const Description = struct { pack: t.Pack, text: Bytes };

fn describe(io: Io, a: Allocator, scratch: Allocator, dir: Io.Dir, kind: ?n.Kind, root: Bytes, encoding: charset.Fallback, comptime properties: bool) !Description {
    const source: ?GhostFolder = if (kind == .ghost or kind == null) GhostFolder.open(io, scratch, dir) catch |err| blk: {
        if (kind != null or err != error.FileNotFound) return err;
        break :blk null;
    } else null;
    defer if (source) |s| s.dir.close(io);
    const is_ghost = source != null;
    const bytes = try descriptor(io, scratch, if (source) |s| s.dir else dir);
    const is_balloon = kind == .balloon;
    const balloon = @import("balloon/descriptor.zig");
    const fallback = if (is_ghost) encoding else charset.Fallback.automatic;
    const decoded = (if (is_balloon) balloon.decode(scratch, bytes) else fallback.file(scratch, bytes)) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return error.InvalidDescriptor,
    };
    const text = if (is_balloon) try balloon.cleanText(scratch, decoded) else decoded;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    var name: ?Bytes = null;
    var sakura: ?Bytes = null;
    var kero: ?Bytes = null;
    var plugin_id: Bytes = "";
    var declared_type: Bytes = "";
    const uuid = @import("ghost/uuid.zig");
    var identity = uuid.Metadata{ .name = "" };
    var metadata: @import("library/metadata.zig").Descriptor = .{ .data = .{ .balloon = is_balloon } };
    while (lines.next()) |line| {
        const key, const raw = std.mem.cutScalar(u8, line, ',') orelse continue;
        const field = std.mem.trim(u8, key, " \t");
        const value = std.mem.trim(u8, raw, " \t");
        if (value.len == 0) continue;
        if (std.mem.findScalar(u8, value, 0) != null) return error.InvalidDescriptor;
        if (std.ascii.eqlIgnoreCase(field, "name")) name = value;
        metadata.field(field, value);
        if (is_balloon) try metadata.balloonField(scratch, field, value);
        if (is_ghost or is_balloon) {
            inline for (.{ "metainfo", "githubrepo", "homeurl", "uuid_base" }) |key_name| {
                if (std.ascii.eqlIgnoreCase(field, key_name)) @field(identity, key_name) = value;
            }
        }
        if (std.ascii.eqlIgnoreCase(field, "type")) {
            if (kind == .plugin and !std.ascii.eqlIgnoreCase(value, "plugin")) return error.InvalidDescriptor;
            if (is_balloon and !std.ascii.eqlIgnoreCase(value, "balloon")) return error.InvalidDescriptor;
            declared_type = value;
        }
        if (kind == .plugin and std.ascii.eqlIgnoreCase(field, "id")) plugin_id = value;
        if (is_ghost and std.ascii.eqlIgnoreCase(field, "sakura.name")) sakura = value;
        if (is_ghost and std.ascii.eqlIgnoreCase(field, "kero.name")) kero = value;
    }
    // Discovery retains only selector-sized labels. An overlong optional
    // plugin ID is not a usable ID (descript.txt limits it to 63 bytes);
    // keep the package addressable by name and path rather than truncating.
    for ([_]?Bytes{ name, sakura, kero }) |label| {
        if (label != null and label.?.len > 4096) return error.InvalidDescriptor;
    }
    // These two fields share a single SOH-delimited installedplugin reference.
    if (kind == .plugin and (std.mem.findScalar(u8, name orelse "", 1) != null or std.mem.findScalar(u8, plugin_id, 1) != null))
        return error.InvalidDescriptor;
    if (plugin_id.len > 63) plugin_id = "";
    if (source) |s| try GhostFolder.checkType(s.relative, declared_type);
    const title: Bytes = if (name) |value|
        if (is_balloon) try a.dupe(u8, value) else try display(a, value)
    else if (kind == .plugin) path.basename(root) else return error.InvalidDescriptor;
    if (is_ghost or is_balloon) {
        identity.name = title;
        // The Ghost guard deliberately skips name-only IDs. SSP Balloon
        // selectors require one: appending an empty base hashes just the name.
        if (is_balloon and identity.uuid_base == null) identity.uuid_base = "";
        metadata.data.package_uuid = uuid.compute(identity);
    }
    // Detailed Explorer rows perform their own combined timestamp/inode probe.
    if (properties) metadata.data.install_time = @import("library/package_time.zig").created(dir);
    return .{
        .text = text,
        .pack = .{
            .name = title,
            .path = root,
            .folder = path.basename(root),
            .sakura = if (sakura) |s| try display(a, s) else if (is_ghost) title else "",
            .kero = if (kero) |s| try display(a, s) else "",
            .plugin_id = if (plugin_id.len == 0) "" else try a.dupe(u8, plugin_id),
            .ghost_dir = if (source) |s| try a.dupe(u8, s.relative) else "",
            .metadata = try metadata.finish(io, a, scratch, root, if (source) |s| s.relative else ""),
        },
    };
}

/// A network update must leave a discoverable package in the private merged
/// tree. Use exactly the same descriptor and charset rules as enumeration.
pub fn validatePackage(io: Io, a: Allocator, dir: Io.Dir, kind: n.Kind, encoding: charset.Fallback) !void {
    const description = try describe(io, a, a, dir, kind, "", encoding, false);
    if (std.mem.trim(u8, description.text, " \t\r\n").len == 0) return error.InvalidDescriptor;
}

fn less(_: void, lhs: Bytes, rhs: Bytes) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

// Enumerating each folder with childName would rescan the parent N times.
// Keep the same ordinal uniqueness rule, counting file/link collisions too.
fn directories(io: Io, temp: Allocator, dir: Io.Dir) ![]const Bytes {
    var by_key: std.StringHashMapUnmanaged(?Bytes) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!n.component(entry.name)) continue;
        var buf: [255]u16 = undefined;
        const key = std.mem.sliceAsBytes(try fold(entry.name, &buf));
        const slot = try by_key.getOrPut(temp, key);
        if (slot.found_existing) {
            slot.value_ptr.* = null;
            continue;
        }
        slot.key_ptr.* = try temp.dupe(u8, key);
        slot.value_ptr.* = null;
        const kind = if (entry.kind != .unknown) entry.kind else (dir.statFile(io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.PermissionDenied, error.AccessDenied => continue,
            else => return err,
        }).kind;
        if (kind == .directory) slot.value_ptr.* = try temp.dupe(u8, entry.name);
    }
    var names: std.ArrayList(Bytes) = .empty;
    var values = by_key.valueIterator();
    while (values.next()) |value| if (value.*) |name| {
        try names.append(temp, name);
    };
    std.mem.sort(Bytes, names.items, {}, less);
    return names.items;
}

fn openChild(io: Io, dir: Io.Dir, name: Bytes) !?Io.Dir {
    return dir.openDir(io, name, dir_options) catch |err| switch (err) {
        error.NotDir, error.FileNotFound, error.SymLinkLoop, error.AccessDenied, error.PermissionDenied => null,
        else => return err,
    };
}

const Scope = struct {
    dir: Io.Dir,
    root: Bytes,
    encodings: personal.Encodings = .empty,

    fn child(self: Scope, io: Io, temp: Allocator, name: Bytes) !?Scope {
        const actual = childName(io, temp, self.dir, name) catch |err| switch (err) {
            error.FileNotFound, error.AmbiguousPath, error.UnsafePath => return null,
            else => return err,
        };
        const root = try path.join(temp, &.{ self.root, actual });
        return .{ .dir = try openChild(io, self.dir, actual) orelse return null, .root = root, .encodings = self.encodings };
    }
};

fn profileRoot(io: Io, base: Bytes) !?Scope {
    const dir = Io.Dir.openDirAbsolute(io, base, dir_options) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return null,
        else => return err,
    };
    return .{ .dir = dir, .root = base };
}

pub fn groups(io: Io, a: Allocator, base: Bytes) ![]const Bytes {
    const profile = try profileRoot(io, base) orelse return &.{""};
    defer profile.dir.close(io);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const temp = scratch.allocator();
    const parent = try profile.child(io, temp, "groups") orelse return &.{""};
    defer parent.dir.close(io);
    const names = try directories(io, temp, parent.dir);
    const result = try a.alloc(Bytes, names.len + 1);
    result[0] = "";
    for (names, result[1..]) |name, *group| group.* = try a.dupe(u8, name);
    return result;
}

// A supplied Explorer owner is a selector, not a directory to open. Rebuild
// the two permitted layouts relative to the profile, rejecting links even in
// intermediate components and any name with multiple ordinal spellings.
fn shellOwner(io: Io, temp: Allocator, profile: Scope, owner: Bytes) !?Scope {
    const ghosts = path.dirname(owner) orelse return null;
    if (!std.ascii.eqlIgnoreCase(path.basename(ghosts), "ghost")) return null;
    const root = path.dirname(ghosts) orelse return null;
    const grouped = !samePath(root, profile.root);
    const scope = if (!grouped) profile else blk: {
        const parent = path.dirname(root) orelse return null;
        if (!std.ascii.eqlIgnoreCase(path.basename(parent), "groups") or
            !samePath(path.dirname(parent) orelse return null, profile.root)) return null;
        const group = path.basename(root);
        if (!n.component(group)) return null;
        const container = try profile.child(io, temp, "groups") orelse return null;
        defer container.dir.close(io);
        break :blk try container.child(io, temp, group) orelse return null;
    };
    defer if (grouped) scope.dir.close(io);
    const folder = path.basename(owner);
    if (!n.component(folder)) return null;
    const parent = try scope.child(io, temp, "ghost") orelse return null;
    defer parent.dir.close(io);
    const selected = try parent.child(io, temp, folder) orelse return null;
    if (!samePath(selected.root, owner)) {
        selected.dir.close(io);
        return null;
    }
    return selected;
}

fn scan(comptime Record: type, io: Io, a: Allocator, scope: Scope, group: Bytes, kind: n.Kind, rows: *std.ArrayList(Record)) !void {
    var names = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer names.deinit();
    const temp = names.allocator();
    const parent = try scope.child(io, temp, switch (kind) {
        .calendar_skin => "skin",
        .calendar_plugin => "plugin",
        else => @tagName(kind),
    }) orelse return;
    defer parent.dir.close(io);
    try scanPackages(Record, io, a, temp, parent, group, kind, rows);
}

fn scanPackages(comptime Record: type, io: Io, a: Allocator, temp: Allocator, parent: Scope, group: Bytes, kind: n.Kind, rows: *std.ArrayList(Record)) !void {
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    for (try directories(io, temp, parent.dir)) |name| {
        const child = try openChild(io, parent.dir, name) orelse continue;
        defer child.close(io);
        defer _ = scratch.reset(.retain_capacity);
        const root = try path.join(a, &.{ parent.root, name });
        const encoding = if (kind == .ghost) parent.encodings.get(root) orelse .automatic else .automatic;
        const data = describe(io, a, scratch.allocator(), child, kind, root, encoding, Record == t.Pack) catch |err| switch (err) {
            error.FileNotFound,
            error.AmbiguousPath,
            error.UnsafePath,
            error.NotDir,
            error.IsDir,
            error.SymLinkLoop,
            error.AccessDenied,
            error.PermissionDenied,
            error.InvalidDescriptor,
            error.InvalidFileType,
            error.FileTooBig,
            error.EndOfStream,
            error.NameTooLong,
            error.BadPathName,
            => {
                a.free(root);
                continue;
            },
            else => return err,
        };
        const record = if (Record == t.Pack) data.pack else try Record.fromDescriptor(io, a, scratch.allocator(), child, kind, data.pack, group, data.text);
        try rows.append(a, record);
    }
}

pub fn copyPack(a: Allocator, pack: t.Pack) !t.Pack {
    var result: t.Pack = undefined;
    inline for (comptime std.meta.fieldNames(t.Pack)) |key| {
        if (comptime std.mem.eql(u8, key, "metadata")) {
            result.metadata = if (pack.metadata) |data| try data.copy(a) else null;
        } else @field(result, key) = try a.dupe(u8, @field(pack, key));
    }
    return result;
}

pub fn copyList(a: Allocator, items: []const t.Pack) ![]t.Pack {
    const out = try a.alloc(t.Pack, items.len);
    for (items, out) |pack, *item| item.* = try copyPack(a, pack);
    return out;
}

/// A matching master borrows the catalog's metadata. Pin named descriptors
/// separately: a later scan can select a new master at the same package root.
pub fn ghostMetadata(io: Io, owner: Allocator, scratch: Allocator, catalog: []const t.Pack, launch: ?t.Pack, g: *const @import("ghost.zig").Ghost) !?*const @import("library/metadata.zig").Metadata {
    const ghost_dir = g.descriptorDir();
    const catalog_entry = match(catalog, g.root);
    if (catalog_entry) |entry| {
        if (std.ascii.eqlIgnoreCase(path.basename(entry.ghost_dir), "master") and samePath(entry.ghost_dir, ghost_dir)) return null;
    }
    if (launch) |pack| {
        if (samePath(pack.ghost_dir, ghost_dir)) {
            if (pack.metadata) |data| return try data.copy(owner);
            if (pack.name.len != 0) return null; // Fully discovered, with no metadata.
        }
    }

    var meta: @import("library/metadata.zig").Descriptor = .{};
    var lines = std.mem.tokenizeAny(u8, g.balloon_descriptor, "\r\n");
    while (lines.next()) |line| {
        const key, const value = std.mem.cutScalar(u8, line, ',') orelse continue;
        meta.field(std.mem.trim(u8, key, " \t"), std.mem.trim(u8, value, " \t"));
    }
    meta.data.package_uuid = g.package_uuid;
    // Creation time belongs to the package, not its selected descriptor.
    // Only an uncatalogued, path-only load needs a fresh directory handle.
    if (catalog_entry) |entry| {
        if (entry.metadata) |data| meta.data.install_time = data.install_time;
    } else if (try openChild(io, Io.Dir.cwd(), g.root)) |dir| {
        defer dir.close(io);
        meta.data.install_time = @import("library/package_time.zig").created(dir);
    }
    return meta.finish(io, owner, scratch, g.root, ghost_dir);
}

const InventoryBuilder = struct {
    const Section = struct {
        packs: std.ArrayList(t.Pack) = .empty,
        paths: std.ArrayList(Bytes) = .empty,
    };

    ghost: Section = .{},
    balloon: Section = .{},
    headline: Section = .{},
    plugin: Section = .{},

    // A storage directory is part of the path list even without any valid
    // descriptors. Keep actual spelling and the same ordering as discovery.
    fn collect(self: *InventoryBuilder, io: Io, a: Allocator, scope: Scope, reload: ?Selection) !void {
        var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        defer scratch.deinit();
        const temp = scratch.allocator();
        roots: for (try directories(io, temp, scope.dir)) |name| {
            inline for (comptime std.meta.fieldNames(InventoryBuilder)) |field| {
                if ((reload == null or @field(reload.?, field)) and std.ascii.eqlIgnoreCase(field, name)) {
                    const dir = try openChild(io, scope.dir, name) orelse continue :roots;
                    defer dir.close(io);
                    const root = try path.join(a, &.{ scope.root, name });
                    const section = &@field(self, field);
                    try section.paths.append(a, root);
                    try scanPackages(t.Pack, io, a, temp, .{ .dir = dir, .root = root, .encodings = scope.encodings }, "", @field(n.Kind, field), &section.packs);
                }
            }
        }
    }
};

/// One descriptor walk per profile snapshot, shared by resident Ghosts.
pub fn inventory(io: Io, a: Allocator, base: Bytes) !t.Inventory {
    return scanInventory(io, a, base, null);
}

const Selection = @import("stage/reload.zig").Selection;

/// A partial descriptor reload retires the previous arena too. Copy unselected
/// packages (including metadata) and their storage roots without reopening them.
pub fn reloadInventory(io: Io, a: Allocator, base: Bytes, selection: Selection, previous: t.Inventory) !t.Inventory {
    var result = if (selection.ghost or selection.balloon or selection.headline or selection.plugin) try scanInventory(io, a, base, selection) else t.Inventory{};
    inline for (comptime std.meta.fieldNames(InventoryBuilder)) |field| {
        if (!@field(selection, field)) @field(result, field ++ "s") = try copyList(a, @field(previous, field ++ "s"));
    }
    inline for (comptime std.meta.fieldNames(t.PackagePaths)) |field| {
        if (!@hasField(Selection, field) or !@field(selection, field)) {
            const values = try a.dupe(Bytes, @field(previous.paths, field));
            for (values) |*value| value.* = try a.dupe(u8, value.*);
            @field(result.paths, field) = values;
        }
    }
    return result;
}

fn scanInventory(io: Io, a: Allocator, base: Bytes, reload: ?Selection) !t.Inventory {
    var profile = try profileRoot(io, base) orelse return .{};
    defer profile.dir.close(io);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const temp = scratch.allocator();
    if (reload == null or reload.?.ghost) profile.encodings = try personal.encodings(io, temp, base);
    var builder: InventoryBuilder = .{};
    try builder.collect(io, a, profile, reload);
    if (try profile.child(io, temp, "groups")) |parent| {
        defer parent.dir.close(io);
        for (try directories(io, temp, parent.dir)) |name| {
            const dir = try openChild(io, parent.dir, name) orelse continue;
            defer dir.close(io);
            try builder.collect(io, a, .{ .dir = dir, .root = try path.join(temp, &.{ parent.root, name }), .encodings = profile.encodings }, reload);
        }
    }
    var result: t.Inventory = .{};
    inline for (comptime std.meta.fieldNames(InventoryBuilder)) |field| {
        @field(result, field ++ "s") = @field(builder, field).packs.items;
        @field(result.paths, field) = @field(builder, field).paths.items;
    }
    if (reload != null) return result;
    if (try profile.child(io, temp, "calendar")) |calendar| {
        defer calendar.dir.close(io);
        inline for (.{ "skin", "plugin" }) |field| {
            if (try calendar.child(io, temp, field)) |child| {
                defer child.dir.close(io);
                @field(result.paths, "calendar" ++ field) = try a.dupe(Bytes, &.{try a.dupe(u8, child.root)});
            }
        }
    }
    return result;
}

/// Shared walk for launch selectors and detailed Explorer rows. The launch
/// path skips Explorer's extra fields and README files. A null shell owner
/// means the caller already supplied a canonical Ghost root as `base`.
pub fn discover(comptime Record: type, io: Io, a: Allocator, base: Bytes, kind: n.Kind, owner: ?Bytes) ![]const Record {
    var profile = try profileRoot(io, base) orelse return &.{};
    defer profile.dir.close(io);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const temp = scratch.allocator();
    var rows: std.ArrayList(Record) = .empty;
    switch (kind) {
        .supplement => return &.{},
        .language, .calendar_skin, .calendar_plugin => {
            const scope = try profile.child(io, temp, if (kind == .language) "data" else "calendar") orelse return &.{};
            defer scope.dir.close(io);
            try scan(Record, io, a, scope, "", kind, &rows);
        },
        .shell => if (owner) |selected| {
            const ghost = try shellOwner(io, temp, profile, selected) orelse return &.{};
            defer ghost.dir.close(io);
            const root = path.dirname(path.dirname(ghost.root).?).?;
            const group = if (samePath(root, base)) "" else try a.dupe(u8, path.basename(root));
            try scan(Record, io, a, ghost, group, kind, &rows);
        } else {
            if (!samePath(base, try profile.dir.realPathFileAlloc(io, ".", temp))) return &.{};
            try scan(Record, io, a, profile, "", kind, &rows);
        },
        .ghost, .balloon, .headline, .plugin => {
            if (kind == .ghost) profile.encodings = try personal.encodings(io, temp, base);
            try scan(Record, io, a, profile, "", kind, &rows);
            const parent = try profile.child(io, temp, "groups") orelse return rows.items;
            defer parent.dir.close(io);
            for (try directories(io, temp, parent.dir)) |name| {
                const dir = try openChild(io, parent.dir, name) orelse continue;
                defer dir.close(io);
                const scope = Scope{ .dir = dir, .root = try path.join(temp, &.{ parent.root, name }), .encodings = profile.encodings };
                const group = if (Record == t.Pack) "" else try a.dupe(u8, name);
                try scan(Record, io, a, scope, group, kind, &rows);
            }
        },
    }
    return rows.items;
}

/// `base` is the canonical profile, or a Ghost root for shells.
pub fn list(io: Io, a: Allocator, base: Bytes, kind: Kind) ![]const t.Pack {
    return discover(t.Pack, io, a, base, switch (kind) {
        .ghost => .ghost,
        .balloon => .balloon,
        .shell => .shell,
    }, null);
}

/// Add only this Ghost's direct balloon/* packages to a resident's copy of
/// the profile Inventory or Identity. The shared catalog remains untouched.
pub fn scopeBalloons(io: Io, a: Allocator, base: Bytes, root: Bytes, target: anytype) !void {
    if (samePath(root, base)) return;
    const ghost = try profileRoot(io, root) orelse return;
    defer ghost.dir.close(io);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const temp = scratch.allocator();
    const storage = try ghost.child(io, temp, "balloon") orelse return;
    defer storage.dir.close(io);
    // A retained Ghost path can acquire a linked ancestor between scans.
    if (!samePath(storage.root, try storage.dir.realPathFileAlloc(io, ".", temp))) return;
    var packs: std.ArrayList(t.Pack) = .empty;
    try scanPackages(t.Pack, io, a, temp, storage, "", .balloon, &packs);
    if (packs.items.len == 0) return;
    const parent = path.dirname(packs.items[0].path).?;
    try packs.appendSlice(a, target.balloons);
    target.balloons = packs.items;
    target.paths.balloon = try std.mem.concat(a, Bytes, &.{ &.{parent}, target.paths.balloon });
}

pub fn balloonRoot(package: Bytes) ?Bytes {
    const parent = path.dirname(package) orelse return null;
    if (!std.ascii.eqlIgnoreCase(path.basename(parent), "balloon")) return null;
    return path.dirname(parent);
}

pub fn isGhostBalloon(root: Bytes, package: Bytes) bool {
    return samePath(balloonRoot(package) orelse return false, root);
}

/// A missing private package may have failed the no-follow or uniqueness
/// checks above. Only loose user selections may be opened outside discovery.
pub fn reloadBalloon(io: Io, a: Allocator, root: Bytes, packs: []const t.Pack, selected: Bytes) !t.Pack {
    if (isGhostBalloon(root, selected)) return match(packs, selected) orelse error.FileNotFound;
    return resolve(io, a, null, packs, selected);
}

/// Both operands must already use native separators and actual directory spelling.
pub fn samePath(left: Bytes, right: Bytes) bool {
    if (@import("builtin").os.tag == .windows) return std.os.windows.eqlIgnoreCaseWtf8(left, right);
    return std.mem.eql(u8, left, right);
}

/// IDs are independent of the offline UUID. UUIDs are a last resort and
/// may begin with '/', so compare them even when a path lookup missed.
pub fn balloonUuidIndex(packs: []const t.Pack, selector: Bytes) ?usize {
    if (selector.len != 24 or !std.mem.endsWith(u8, selector, "==")) return null;
    for (packs, 0..) |pack, i| {
        const data = pack.metadata orelse continue;
        if (!data.balloon) continue;
        const id = data.package_uuid orelse continue;
        if (std.mem.eql(u8, &id, selector)) return i;
    }
    return null;
}

/// Resolve paths, then ordinary folders and titles (exact before folded),
/// then Balloon IDs and finally UUIDs. Properties reject ambiguous labels;
/// launch selectors keep their established folder-first catalog order.
pub fn matchIndex(packs: []const t.Pack, selector: Bytes, comptime policy: enum { first, unique }) ?usize {
    if (selector.len == 0) return null;
    for (packs, 0..) |pack, i| if (samePath(pack.path, selector)) return i;
    if (!path.isAbsolute(selector)) {
        var found: ?usize = null;
        inline for (.{ false, true }) |folded| {
            inline for (.{ "folder", "name" }) |field| {
                for (packs, 0..) |pack, i| {
                    const label = @field(pack, field);
                    const equal = if (folded) std.ascii.eqlIgnoreCase(label, selector) else std.mem.eql(u8, label, selector);
                    if (!equal) continue;
                    if (policy == .first) return i;
                    if (found != null and found.? != i) return null;
                    found = i;
                }
            }
            if (found) |i| return i;
        }
        for (packs, 0..) |pack, i| {
            const data = pack.metadata orelse continue;
            if (!data.balloon or !std.ascii.eqlIgnoreCase(data.id orelse continue, selector)) continue;
            if (policy == .first) return i;
            if (found != null) return null;
            found = i;
        }
        if (found) |i| return i;
    }
    return balloonUuidIndex(packs, selector);
}

/// Installed-only lookup; unlike resolve, never opens a path from a selector.
pub fn match(packs: []const t.Pack, selector: Bytes) ?t.Pack {
    return packs[matchIndex(packs, selector, .first) orelse return null];
}

/// Only user-supplied selectors may name a directory outside the catalog.
pub fn resolve(io: Io, a: Allocator, base: ?Bytes, packs: []const t.Pack, selector: Bytes) !t.Pack {
    if (match(packs, selector)) |pack| return pack;
    if (selector.len == 0 or std.mem.findScalar(u8, selector, 0) != null) return error.InvalidPath;
    const dir = try Io.Dir.cwd().openDir(io, selector, dir_options);
    defer dir.close(io);
    const root = try dir.realPathFileAlloc(io, ".", a);
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const encoding = if (base) |profile| (try personal.encodings(io, scratch.allocator(), profile)).get(root) orelse .automatic else .automatic;
    // Explicit --balloon directories have no profile and must not be
    // reclassified as Ghosts by a nested example package.
    return (try describe(io, a, scratch.allocator(), dir, if (base == null) .balloon else null, root, encoding, true)).pack;
}

test {
    _ = @import("explorer/catalog.zig");
}

// Most-recent first, one NUL-terminated canonical path per launched Ghost.
// NUL cannot be a path byte, even for folders containing line breaks.
const state_file = ".yassp-state";

test "Ghost lifecycle halt metadata survives a resident crash only until a successful restart" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try testing.expect(try lastHalt(io, a, root) == null);
    try recordHalt(io, root, "Last");
    try testing.expectEqualStrings("Last", (try lastHalt(io, a, root)).?);
    try recordHalt(io, root, null);
    try testing.expect(try lastHalt(io, a, root) == null);
}

const halt_file = ".yassp-halt";

pub fn lastHalt(io: Io, a: Allocator, base: Bytes) !?Bytes {
    const dir = try Io.Dir.openDirAbsolute(io, base, .{});
    defer dir.close(io);
    const name = readRegular(io, a, dir, halt_file) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (name.len != 0 and std.unicode.utf8ValidateSlice(name) and std.mem.findAny(u8, name, "\x00\r\n") == null) return name;
    a.free(name);
    return null;
}

pub fn recordHalt(io: Io, base: Bytes, name: ?Bytes) !void {
    const dir = try Io.Dir.openDirAbsolute(io, base, .{});
    defer dir.close(io);
    var file = try dir.createFileAtomic(io, halt_file, .{ .replace = true });
    defer file.deinit(io);
    if (name) |value| try file.file.writeStreamingAll(io, value);
    try file.replace(io);
}

pub fn history(io: Io, a: Allocator, dir: Io.Dir) !Bytes {
    const bytes = readRegular(io, a, dir, state_file) catch |err| switch (err) {
        error.FileNotFound, error.InvalidFileType, error.FileTooBig, error.EndOfStream => return "",
        else => return err,
    };
    var paths = std.mem.splitScalar(u8, bytes, 0);
    while (paths.next()) |entry| {
        if (entry.len == 0 and paths.peek() == null) return bytes;
        if (!absolute(entry, builtin.os.tag)) break;
    }
    a.free(bytes);
    return "";
}

/// A hint only: auto-launch must match this path against the current catalog.
pub fn last(io: Io, a: Allocator, base: Bytes) !?Bytes {
    const dir = try Io.Dir.openDirAbsolute(io, base, .{});
    defer dir.close(io);
    const bytes = try history(io, a, dir);
    if (bytes.len == 0) return null;
    return std.mem.sliceTo(bytes, 0);
}

fn indexOf(bytes: Bytes, root: Bytes) ?usize {
    var start: usize = 0;
    var paths = std.mem.tokenizeScalar(u8, bytes, 0);
    while (paths.next()) |entry| {
        if (std.mem.eql(u8, entry, root)) return start;
        start += entry.len + 1;
    }
    return null;
}

pub fn first(io: Io, a: Allocator, base: Bytes, root: Bytes) !bool {
    const dir = try Io.Dir.openDirAbsolute(io, base, .{});
    defer dir.close(io);
    const bytes = try history(io, a, dir);
    defer a.free(bytes);
    return indexOf(bytes, root) == null;
}

pub fn remember(io: Io, a: Allocator, base: Bytes, root: Bytes) !void {
    return recordLaunch(io, a, base, root, false);
}

/// A temporary call consumes first boot but must not displace the user's
/// restart choice. Never seed an empty or damaged history with that call.
pub fn recordLaunch(io: Io, a: Allocator, base: Bytes, root: Bytes, temporary: bool) !void {
    if (!absolute(root, builtin.os.tag) or std.mem.findScalar(u8, root, 0) != null) return error.InvalidPath;
    const dir = try Io.Dir.openDirAbsolute(io, base, .{});
    defer dir.close(io);
    const bytes = try history(io, a, dir);
    defer a.free(bytes);
    const prev = indexOf(bytes, root);
    if (prev == 0 or (temporary and (prev != null or bytes.len == 0))) return;
    if (prev == null and bytes.len + root.len + 1 > file_limit) return error.FileTooBig;
    var file = try dir.createFileAtomic(io, state_file, .{ .replace = true });
    defer file.deinit(io);
    if (temporary) try file.file.writeStreamingAll(io, bytes);
    try file.file.writeStreamingAll(io, root);
    try file.file.writeStreamingAll(io, "\x00");
    if (!temporary) try file.file.writeStreamingAll(io, bytes[0 .. prev orelse bytes.len]);
    if (prev) |start| try file.file.writeStreamingAll(io, bytes[start + root.len + 1 ..]);
    try file.replace(io);
}

/// Relocate a launch record without promoting it or marking a never-launched
/// Ghost as started. If both roots are recorded, keep the source's position.
pub fn moved(io: Io, a: Allocator, base: Bytes, source: Bytes, destination: Bytes) !void {
    for ([_]Bytes{ source, destination }) |root| {
        if (!absolute(root, builtin.os.tag) or std.mem.findScalar(u8, root, 0) != null) return error.InvalidPath;
    }
    if (std.mem.eql(u8, source, destination)) return;
    try rewriteHistory(io, a, base, source, destination);
}

fn rewriteHistory(io: Io, a: Allocator, base: Bytes, source: Bytes, destination: Bytes) !void {
    const dir = try Io.Dir.openDirAbsolute(io, base, .{});
    defer dir.close(io);
    const bytes = try history(io, a, dir);
    defer a.free(bytes);
    const previous = indexOf(bytes, source);
    // A removed installation may have left a record at the destination.
    if (previous == null and indexOf(bytes, destination) == null) return;
    var file = try dir.createFileAtomic(io, state_file, .{ .replace = true });
    defer file.deinit(io);
    var paths = std.mem.tokenizeScalar(u8, bytes, 0);
    var start: usize = 0;
    var offset: usize = 0;
    var retained: usize = if (previous != null and destination.len != 0) destination.len + 1 else 0;
    while (paths.next()) |entry| {
        defer offset += entry.len + 1;
        if (!std.mem.eql(u8, entry, source) and !std.mem.eql(u8, entry, destination)) continue;
        // Copy runs of unrelated records in bulk, preserving their order.
        try file.file.writeStreamingAll(io, bytes[start..offset]);
        retained += offset - start;
        if (offset == previous and destination.len != 0) {
            try file.file.writeStreamingAll(io, destination);
            try file.file.writeStreamingAll(io, "\x00");
        }
        start = offset + entry.len + 1;
    }
    if (retained + (bytes.len - start) > file_limit) return error.FileTooBig;
    try file.file.writeStreamingAll(io, bytes[start..]);
    try file.replace(io);
}

// Count by Ghost name rather than directory: reinstalling into a different
// group must not reset OnFirstBoot's Reference0.
fn vanishFile(a: Allocator, name: Bytes) !Bytes {
    const Hash = std.crypto.hash.sha2.Sha256;
    var digest: [Hash.digest_length]u8 = undefined;
    Hash.hash(name, &digest, .{});
    return a.print(".yassp-vanish-{x}", .{&digest});
}

pub fn vanishCount(io: Io, a: Allocator, base: Bytes, name: Bytes) !u32 {
    const dir = try Io.Dir.openDirAbsolute(io, base, .{});
    defer dir.close(io);
    const key = try vanishFile(a, name);
    defer a.free(key);
    const data = readRegular(io, a, dir, key) catch |err| switch (err) {
        error.FileNotFound => return 0,
        else => return err,
    };
    defer a.free(data);
    return std.fmt.parseUnsigned(u32, data, 10);
}

pub fn recordVanish(io: Io, a: Allocator, base: Bytes, root: Bytes, name: Bytes) !void {
    try rewriteHistory(io, a, base, root, "");
    const n_vanished = try vanishCount(io, a, base, name);
    const key = try vanishFile(a, name);
    defer a.free(key);
    const dir = try Io.Dir.openDirAbsolute(io, base, .{});
    defer dir.close(io);
    var file = try dir.createFileAtomic(io, key, .{ .replace = true });
    defer file.deinit(io);
    var buf: [10]u8 = undefined;
    try file.file.writeStreamingAll(io, try std.fmt.bufPrint(&buf, "{d}", .{n_vanished +| 1}));
    try file.replace(io);
}

test "installed profile uses absolute XDG or the platform's own user directory" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var env = Env.init(a);
    try env.put("HOME", "/people/user/");
    try env.put("XDG_DATA_HOME", "/files/");
    try env.put("APPDATA", "C:\\Profiles\\User\\Roaming");
    try testing.expectEqualStrings("/files/YASSP", try installed(a, &env, .linux));
    try testing.expectEqualStrings("/people/user/Library/Application Support/YASSP", try installed(a, &env, .macos));
    try testing.expectEqualStrings("C:\\Profiles\\User\\Roaming\\YASSP", try installed(a, &env, .windows));
    try env.put("XDG_DATA_HOME", "rel/path");
    try testing.expectEqualStrings("/people/user/.local/share/YASSP", try installed(a, &env, .linux));
    try env.put("HOME", "");
    try testing.expectError(error.InvalidDataRoot, installed(a, &env, .linux));
    try env.put("APPDATA", "C:drive-relative");
    try testing.expectError(error.InvalidDataRoot, installed(a, &env, .windows));
}

test "only a regular executable-side marker activates portable mode; YASSP_HOME takes precedence" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var env = Env.init(a);
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const exe = try path.join(a, &.{ root, "bin", "yassp" });
    try env.put("HOME", root);
    try env.put("APPDATA", root);
    try env.put("XDG_DATA_HOME", root);
    try env.put("YASSP_HOME", "");
    try tmp.dir.writeFile(io, .{ .sub_path = ".portable", .data = "" });
    try tmp.dir.createDirPath(io, "bin/.portable");
    const user_root = try installed(a, &env, builtin.os.tag);
    try testing.expectEqualStrings(user_root, try dataRoot(io, a, exe, &env));
    try tmp.dir.access(io, user_root, .{});
    try tmp.dir.deleteDir(io, "bin/.portable");
    if (builtin.os.tag != .windows) {
        try tmp.dir.symLink(io, "../.portable", "bin/.portable", .{});
        try testing.expectEqualStrings(user_root, try dataRoot(io, a, exe, &env));
        try tmp.dir.deleteFile(io, "bin/.portable");
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "bin/.portable", .data = "" });
    try testing.expectEqualStrings(try path.join(a, &.{ root, "bin" }), try dataRoot(io, a, exe, &env));
    try env.put("YASSP_HOME", "relative/home");
    try testing.expectError(error.InvalidDataRoot, dataRoot(io, a, exe, &env));
    const custom = try path.join(a, &.{ root, "my profile" });
    try env.put("YASSP_HOME", custom);
    try testing.expectEqualStrings(custom, try dataRoot(io, a, exe, &env));
    if (builtin.os.tag != .windows) {
        try tmp.dir.symLink(io, "my profile", "alias", .{ .is_directory = true });
        try env.put("YASSP_HOME", try path.join(a, &.{ root, "alias" }));
        try testing.expectEqualStrings(custom, try dataRoot(io, a, exe, &env));
    }
}

fn fixture(dir: Io.Dir, comptime folder: Bytes, text: Bytes) !void {
    try dir.createDirPath(testing.io, folder);
    try dir.writeFile(testing.io, .{ .sub_path = folder ++ "/descript.txt", .data = text });
}

test "Balloon identity uses the cleaned descriptor for discovery, loose paths and copied inventories" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "balloon/legacy",
        \\name,\\%Token
        \\id,Old42
        \\craftman,Maker
        \\craftmanw,\![raise,OnBad]
        \\recommended.ghost,First
        \\recommended.ghost,%username
        \\recommended.ghost,\%Second
        \\recommended.ghost.path,ghost/one
        \\recommended.ghost.path,ghost/two
    );
    try fixture(tmp.dir, "balloon/wrong", "name,Not a Balloon\ntype,shell\ntype,balloon\n");
    try fixture(tmp.dir, "balloon/unnamed", "type,balloon\nname,\\s[1]\n");
    const wrong = try tmp.dir.realPathFileAlloc(io, "balloon/wrong", a);
    try testing.expectError(error.InvalidDescriptor, resolve(io, a, null, &.{}, wrong));
    const dir = try tmp.dir.openDir(io, "balloon/wrong", .{ .iterate = true });
    defer dir.close(io);
    try testing.expectError(error.InvalidDescriptor, validatePackage(io, a, dir, .balloon, .automatic));

    const copied = blk: {
        var original = std.heap.ArenaAllocator.init(testing.allocator);
        defer original.deinit();
        const packs = try list(io, original.allocator(), base, .balloon);
        try testing.expectEqual(1, packs.len);
        break :blk try copyPack(a, packs[0]);
    };
    const loose = try resolve(io, a, null, &.{}, copied.path);
    try testing.expectEqualStrings("\\%Token", copied.name);
    try testing.expectEqualStrings(copied.name, loose.name);
    const data = copied.metadata.?;
    try testing.expect(data.same(loose.metadata.?.*));
    try testing.expectEqualStrings("Old42", data.id.?);
    try testing.expectEqualStrings("Maker", data.craftmanw.?);
    try testing.expectEqualStrings("First,%Second", data.recommended_ghost.?);
    try testing.expectEqualStrings("ghost/one,ghost/two", data.recommended_ghost_path.?);
    try testing.expectEqualStrings("eQBjLAo71CCmLfdb8LlnKQ==", &data.package_uuid.?);
    var changed = data.*;
    changed.recommended_ghost_path = "ghost/three";
    try testing.expect(!data.same(changed));
}

test "Balloon identity keeps credentials private and resolves UUIDs only after ordinary selectors" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "balloon/a",
        \\name,Blue
        \\type,BALLOON
        \\id,Invalid-ID
        \\craftman,Invalid Author
        \\craftmanurl,https://a:b@server/hidden/
        \\metainfo,https://a:b@server/hidden/
        \\githubrepo,https://a:b@github.com/a/b
        \\homeurl,https://a:b@server/home/
    );
    try fixture(tmp.dir, "balloon/b", "name,Any24\n");
    try fixture(tmp.dir, "balloon/c", "name,jLH9ewSA06pHIOzGU+TpOw==\n");
    const packs = try list(io, a, base, .balloon);
    const data = packs[0].metadata.?;
    try testing.expect(data.id == null and data.craftmanw == null);
    try testing.expect(data.craftmanurl == null and data.homeurl == null and data.metainfo == null and data.githubrepo == null);
    try testing.expectEqualStrings("jLH9ewSA06pHIOzGU+TpOw==", &data.package_uuid.?);
    try testing.expectEqualStrings("c", match(packs, "jLH9ewSA06pHIOzGU+TpOw==").?.folder);
    try testing.expectEqualStrings("b", match(packs, "/AQx5zEOgoYKKIhF39+PEg==").?.folder);
}

test "Balloon thumbnails prefer PNG then PNR then JPEG, never bypass a blocked candidate" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "balloon/art", "name,Preview\n");
    inline for (.{ "thumbnail.JPEG", "Thumbnail.jpg", "thumbnail.pnr", "thumbnail.png" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = "balloon/art/" ++ name, .data = "not decoded during discovery" });
        const packs = try list(io, a, base, .balloon);
        const expected = try tmp.dir.realPathFileAlloc(io, "balloon/art/" ++ name, a);
        const actual = packs[0].metadata.?.thumbnail.?;
        try testing.expect(samePath(expected, actual));
        const dir = Io.Dir.cwd();
        const stat = try dir.statFile(io, expected, .{ .follow_symlinks = false });
        try testing.expectEqual(stat.inode, (try dir.statFile(io, actual, .{ .follow_symlinks = false })).inode);
    }
    if (builtin.os.tag != .windows) {
        try tmp.dir.deleteFile(io, "balloon/art/thumbnail.png");
        try tmp.dir.symLink(io, "thumbnail.pnr", "balloon/art/thumbnail.png", .{});
        const packs = try list(io, a, base, .balloon);
        try testing.expect(packs[0].metadata.?.thumbnail == null);
    }
}

test "locale menu discovery uses the exact profile and Ghost root for inventory, Explorer and explicit launches" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "another");
    const other = try tmp.dir.realPathFileAlloc(io, "another", a);
    const legacy = "name,\x90\x30\x81\x30\n";
    try fixture(tmp.dir, "groups/Old/ghost/Twin/ghost/master", legacy);
    try fixture(tmp.dir, "ghost/Twin/ghost/master", legacy);
    try fixture(tmp.dir, "ghost/Normal/ghost/master", "name,Ordinary\n");
    try tmp.dir.createDirPath(io, "groups/Old/ghost/Twin/shell/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "groups/Old/ghost/Twin/ghost/master/shiori.dll", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, "groups/Old/ghost/Twin", a);
    try personal.remember(io, a, base, root, .{ .encoding = .gb18030 }, .{});
    const catalog = try inventory(io, a, base);
    try testing.expectEqual(2, catalog.ghosts.len);
    const pack = match(catalog.ghosts, root) orelse return error.MissingGhost;
    try testing.expectEqualStrings("\u{10000}", pack.name);
    const rows = try @import("explorer/catalog.zig").list(io, a, base, .ghost, "");
    try testing.expectEqual(2, rows.len);
    try testing.expectEqualStrings("\u{10000}", rows[1].pack.name);
    const explicit = try resolve(io, a, base, &.{}, try path.join(a, &.{ root, "." }));
    const settings = try personal.load(io, a, base, explicit.path, .{});
    const loaded = try @import("ghost.zig").loadConfigured(io, a, explicit.path, settings.encoding);
    try testing.expectEqualStrings("\u{10000}", loaded.name);
    try testing.expectEqualStrings(loaded.name, explicit.name);
    try testing.expectError(error.InvalidDescriptor, resolve(io, a, other, &.{}, root));
    try fixture(tmp.dir, "groups/Old/ghost/Twin/ghost/master", "\u{feff}name,表\n");
    try testing.expectEqualStrings("表", (try resolve(io, a, base, &.{}, root)).name);
    try fixture(tmp.dir, "groups/Old/ghost/Twin/ghost/master", "charset,UTF-8\n" ++ legacy);
    const recovered = try resolve(io, a, base, &.{}, root);
    try testing.expectEqualStrings("\u{10000}", recovered.name);
    try testing.expectEqualStrings(recovered.name, (try @import("ghost.zig").loadConfigured(io, a, root, settings.encoding)).name);
}

test "locale menu fallback is scoped to Ghost definitions including unreadable declarations" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const legacy = "name,\x90\x30\x81\x30\n";
    try fixture(tmp.dir, "ghost/master", legacy);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = legacy });
    const dir = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer dir.close(io);
    try testing.expectError(error.InvalidDescriptor, validatePackage(io, a, dir, .ghost, .automatic));
    try validatePackage(io, a, dir, .ghost, .gb18030);
    try testing.expectError(error.InvalidDescriptor, validatePackage(io, a, dir, .shell, .gb18030));
    try fixture(tmp.dir, "ghost/master", "charset,UTF-8\n" ++ legacy);
    try validatePackage(io, a, dir, .ghost, .gb18030);
}

test "portable catalog is flat, ordered by folder, and excludes missing, invalid and linked descriptors" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var env = Env.init(a);
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = ".portable", .data = "" });
    const root = try dataRoot(io, a, try path.join(a, &.{ base, "yassp" }), &env);
    try testing.expectEqual(0, (try list(io, a, root, .ghost)).len);
    try fixture(tmp.dir, "ghost/z/ghost/master", "name,Alpha\n");
    try fixture(tmp.dir, "ghost/a/ghost/master", "charset,Shift_JIS\r\nName, \x82\xa0\r\nsakura.name,\x82\xa2\r\nkero.name,\x82\xa4\r\n");
    try fixture(tmp.dir, "ghost/sub/nested/ghost/master", "name,nested");
    try fixture(tmp.dir, "ghost/invalid/ghost/master", "charset,UTF-8\nname,\xff");
    try fixture(tmp.dir, "ghost/empty/ghost/master", "name, \n");
    if (builtin.os.tag != .windows) {
        try tmp.dir.symLink(io, "z", "ghost/linked", .{ .is_directory = true });
        try tmp.dir.createDirPath(io, "ghost/inner/ghost");
        try tmp.dir.symLink(io, "../../z/ghost/master", "ghost/inner/ghost/master", .{ .is_directory = true });
        try tmp.dir.createDirPath(io, "ghost/file/ghost/master");
        try tmp.dir.symLink(io, "../../../z/ghost/master/descript.txt", "ghost/file/ghost/master/descript.txt", .{});
    }
    const packs = try list(io, a, root, .ghost);
    try testing.expectEqual(2, packs.len);
    try testing.expectEqualStrings("a", packs[0].folder);
    try testing.expectEqualStrings("あ", packs[0].name);
    try testing.expectEqualStrings("い", packs[0].sakura);
    try testing.expectEqualStrings("う", packs[0].kero);
    try testing.expectEqualStrings("Alpha", packs[1].sakura);
    try testing.expectEqualStrings(packs[1].path, (try resolve(io, a, root, packs, "z")).path);
    try testing.expectEqualStrings(packs[0].path, (try resolve(io, a, root, packs, "あ")).path);
    const explicit = try resolve(io, a, root, &.{}, try path.join(a, &.{ root, "ghost", "a", "." }));
    try testing.expectEqualStrings(packs[0].path, explicit.path);
    try testing.expectEqualStrings("a", explicit.folder);
    try testing.expectEqualStrings("い", explicit.sakura);
    try testing.expectEqualStrings("う", explicit.kero);
}

test "mixed-case NAR directories and descriptors preserve installed spelling and identities" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    inline for (.{
        .{ "GHOST/Sample/Ghost/Master", "name,Sample\nsakura.name,A\nkero.name,B\n" },
        .{ "GHOST/Sample/SHELL/Black", "name,Black Skin\n" },
        .{ "BALLOON/Blue", "name,Blue Sky\n" },
    }) |entry| {
        try tmp.dir.createDirPath(io, entry[0]);
        try tmp.dir.writeFile(io, .{ .sub_path = entry[0] ++ "/DESCRIPT.TXT", .data = entry[1] });
    }
    const ghosts = try list(io, a, base, .ghost);
    try testing.expectEqual(1, ghosts.len);
    const root = try path.join(a, &.{ base, "GHOST", "Sample" });
    try testing.expectEqualStrings(root, ghosts[0].path);
    try testing.expectEqualStrings("A", ghosts[0].sakura);
    try testing.expectEqualStrings("B", (try resolve(io, a, base, &.{}, root)).kero);
    const shells = try list(io, a, root, .shell);
    try testing.expectEqual(1, shells.len);
    try testing.expectEqualStrings(try path.join(a, &.{ root, "SHELL", "Black" }), shells[0].path);
    const balloons = try list(io, a, base, .balloon);
    try testing.expectEqual(1, balloons.len);
    try testing.expectEqualStrings(try path.join(a, &.{ base, "BALLOON", "Blue" }), balloons[0].path);
    try testing.expectEqualStrings("Blue Sky", (try resolve(io, a, null, &.{}, balloons[0].path)).name);
}

test "Ghost art follows the selected descriptor, not a package namesake or another Ghost folder" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const package = "ghost/Pair";
    const alternate = package ++ "/Ghost/夜";
    try fixture(tmp.dir, alternate, "type,ghost\nname,Night\nicon,./img\\Face.ico\n");
    try tmp.dir.createDirPath(io, alternate ++ "/img");
    try tmp.dir.createDirPath(io, package ++ "/img");
    try tmp.dir.createDirPath(io, package ++ "/shell/master");
    for ([_]Bytes{
        alternate ++ "/img/Face.ico", alternate ++ "/Thumbnail.PNR", alternate ++ "/shiori.dll",
        package ++ "/img/Face.ico",   package ++ "/thumbnail.png",
    }) |name| try tmp.dir.writeFile(io, .{ .sub_path = name, .data = name });

    const nights = try list(io, a, base, .ghost);
    try testing.expectEqual(1, nights.len);
    const night = nights[0];
    const recent = t.RecentKey.capture(io, night) orelse return error.MissingGhost;
    const loader = @import("ghost.zig");
    const g = try loader.load(io, a, night.path);
    try testing.expectEqualStrings(g.dll, try loader.findModule(io, a, "shiori", night.path));
    try testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(io, alternate, a), g.master);
    try testing.expectEqualStrings(g.master, try path.join(a, &.{ night.path, night.ghost_dir }));
    try testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(io, alternate ++ "/img/Face.ico", a), night.metadata.?.icon.?);
    try testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(io, alternate ++ "/Thumbnail.PNR", a), night.metadata.?.thumbnail.?);
    const live = (try ghostMetadata(io, a, a, &.{}, null, &g)).?;
    try testing.expect(live.same(night.metadata.?.*));

    // The catalog owns the package time, even when the filesystem supplied none.
    // A named Ghost still rebuilds its own art from the active descriptor.
    for ([_]?i64{ 1_709_164_807, null }) |created| {
        var scanned = night;
        scanned.metadata = &.{ .install_time = created, .icon = "stale.ico" };
        const refreshed = (try ghostMetadata(io, a, a, &.{scanned}, null, &g)).?;
        try testing.expectEqual(created, refreshed.install_time);
        try testing.expectEqualStrings(night.metadata.?.icon.?, refreshed.icon.?);
    }

    // Don't guess a backend from directory enumeration order.
    try fixture(tmp.dir, package ++ "/Ghost/Other", "type,ghost\nname,Other\n");
    try testing.expectEqual(0, (try list(io, a, base, .ghost)).len);
    try testing.expectError(error.AmbiguousPath, loader.load(io, a, night.path));
    try fixture(tmp.dir, package ++ "/Ghost/Master", "name,Day\nicon,img/Face.ico\n");
    const days = try list(io, a, base, .ghost);
    try testing.expectEqual(1, days.len);
    const day = days[0];
    try testing.expectEqualStrings("Day", day.name);
    try testing.expect(day.metadata.?.icon == null);
    const pinned = (try ghostMetadata(io, a, a, days, null, &g)).?;
    try testing.expect(live.same(pinned.*));
    var renamed = day;
    renamed.name = night.name;
    try testing.expect(!recent.matches(io, renamed));
    try testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(io, package ++ "/thumbnail.png", a), day.metadata.?.thumbnail.?);
    if (builtin.os.tag != .windows) {
        try tmp.dir.symLink(io, "../../thumbnail.png", package ++ "/Ghost/Master/thumbnail.png", .{});
        const blocked = try resolve(io, a, base, &.{}, day.path);
        try testing.expect(blocked.metadata == null or blocked.metadata.?.thumbnail == null);
    }
}

test "ambiguous named Ghost folders cannot promote an unrelated sibling" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "ghost/Pair/ghost/Day", "type,ghost\nname,Day\n");
    try tmp.dir.createDirPath(io, "ghost/Pair/ghost/day");
    try testing.expectEqual(0, (try list(io, a, base, .ghost)).len);
    try fixture(tmp.dir, "ghost/Pair/ghost/Night", "type,ghost\nname,Night\n");
    try testing.expectEqual(0, (try list(io, a, base, .ghost)).len);
}

test "retained descriptor paths cannot follow a replaced Ghost directory" {
    if (builtin.os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "ghost");
    try tmp.dir.createDirPath(io, "other");
    try tmp.dir.writeFile(io, .{ .sub_path = "other/face.ico", .data = "outside" });
    try tmp.dir.writeFile(io, .{ .sub_path = "other/thumbnail.png", .data = "outside" });
    try tmp.dir.writeFile(io, .{ .sub_path = "thumbnail.png", .data = "package" });
    try tmp.dir.symLink(io, "../other", "ghost/master", .{ .is_directory = true });
    const g: @import("ghost.zig").Ghost = .{
        .root = root,
        .master = try path.join(a, &.{ root, "ghost", "master" }),
        .balloon_descriptor = "craftman,A\nicon,face.ico",
        .name = "Test",
        .sakura = "A",
        .kero = "",
        .dll = "",
        .shell = "",
        .default_surface = 0,
        .charset = "UTF-8",
        .alpha = null,
    };
    const data = (try ghostMetadata(io, a, a, &.{}, null, &g)).?;
    try testing.expect(data.icon == null and data.thumbnail == null);
}

test "a non-master descriptor must identify itself as a Ghost" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "ghost/one/ghost/assets", "name,Not a Ghost\n");
    try fixture(tmp.dir, "ghost/two/ghost/assets", "type,shell\nname,Not a Ghost\n");
    try testing.expectEqual(0, (try list(io, a, base, .ghost)).len);
}

test "ordinal lookup rejects links and ambiguous case even with an exact match" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "GHOST/One/ghost/master", "name,Exact");
    try fixture(tmp.dir, "GHOST/One/Ghost/master", "name,Other");
    try testing.expectEqual(0, (try list(io, a, base, .ghost)).len);
    try tmp.dir.symLink(io, "GHOST", "Balloon", .{ .is_directory = true });
    try tmp.dir.createDirPath(io, "Δ");
    try tmp.dir.createDirPath(io, "ghost");
    const dir = try Io.Dir.openDirAbsolute(io, base, dir_options);
    defer dir.close(io);
    try testing.expectError(error.UnsafePath, childName(io, a, dir, "balloon"));
    try testing.expectEqualStrings("Δ", try childName(io, a, dir, "δ"));
    try testing.expectError(error.AmbiguousPath, childName(io, a, dir, "ghost"));
    try testing.expectError(error.FileNotFound, childName(io, a, dir, "shell"));
}

test "installed catalog stays inside the profile and selects shells relative to their Ghost" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var env = Env.init(a);
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try env.put("XDG_DATA_HOME", base);
    try env.put("APPDATA", base);
    try env.put("HOME", base);
    try tmp.dir.createDirPath(io, "bin");
    try fixture(tmp.dir, "bin/ghost/excluded/ghost/master", "name,Excluded");
    const root = try dataRoot(io, a, try path.join(a, &.{ base, "bin", "yassp" }), &env);
    const user = try Io.Dir.openDirAbsolute(io, root, .{});
    defer user.close(io);
    try fixture(user, "ghost/only/ghost/master", "name,Only");
    try fixture(user, "ghost/only/shell/master", "name,Default");
    try fixture(user, "balloon/blue", "name,Blue Sky");
    const ghosts = try list(io, a, root, .ghost);
    try testing.expectEqual(1, ghosts.len);
    const shells = try list(io, a, ghosts[0].path, .shell);
    try testing.expectEqualStrings("Default", (try resolve(io, a, null, shells, "MASTER")).name);
    const balloons = try list(io, a, root, .balloon);
    try testing.expectEqual(1, balloons.len);
    try testing.expectEqualStrings("blue", (try resolve(io, a, null, balloons, "Blue Sky")).folder);
    try testing.expectEqualStrings("Blue Sky", (try resolve(io, a, null, &.{}, balloons[0].path)).name);
    try testing.expect(match(ghosts, balloons[0].path) == null);
}

test "private Balloon discovery isolates grouped namesakes and keeps shared selectors addressable" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "ghost/twin/ghost/master", "name,Twin");
    try fixture(tmp.dir, "groups/G/ghost/twin/ghost/master", "name,Twin");
    try fixture(tmp.dir, "groups/G/ghost/twin/Balloon/blue", "name,Blue\nid,Private");
    try fixture(tmp.dir, "groups/G/ghost/twin/groups/other/balloon/wrong", "name,Wrong");
    try fixture(tmp.dir, "balloon/blue", "name,Blue\nid,Shared");
    const shared = try inventory(io, a, base);
    const root = try tmp.dir.realPathFileAlloc(io, "groups/G/ghost/twin", a);
    const local = try tmp.dir.realPathFileAlloc(io, "groups/G/ghost/twin/Balloon/blue", a);
    var owner = shared;
    try scopeBalloons(io, a, base, root, &owner);
    try testing.expectEqual(2, owner.balloons.len);
    try testing.expectEqualStrings(local, match(owner.balloons, "Blue").?.path);
    try testing.expectEqualStrings(local, match(owner.balloons, "Private").?.path);
    try testing.expectEqualStrings(shared.balloons[0].path, match(owner.balloons, "Shared").?.path);
    try testing.expectEqual(null, matchIndex(owner.balloons, "Blue", .unique));
    try testing.expectEqualStrings(path.dirname(local).?, owner.paths.balloon[0]);
    try testing.expectEqual(1, shared.paths.balloon.len);
    try testing.expectEqual(1, shared.balloons.len);
    var peer = shared;
    try scopeBalloons(io, a, base, try tmp.dir.realPathFileAlloc(io, "ghost/twin", a), &peer);
    try testing.expect(match(peer.balloons, local) == null);
    try testing.expectEqualStrings(shared.balloons[0].path, match(peer.balloons, "Blue").?.path);
}

test "private Balloon discovery never bypasses folded collisions or a replaced storage directory" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "ghost/one/balloon/Sky", "name,Sky");
    try fixture(tmp.dir, "ghost/one/balloon/sky", "name,Duplicate");
    try fixture(tmp.dir, "ghost/one/balloon/safe", "name,Safe");
    try fixture(tmp.dir, "other/safe", "name,Outside");
    try tmp.dir.symLink(io, "../../../other/safe", "ghost/one/balloon/link", .{ .is_directory = true });
    const root = try tmp.dir.realPathFileAlloc(io, "ghost/one", a);
    var before: t.Inventory = .{};
    try scopeBalloons(io, a, base, root, &before);
    try testing.expectEqual(1, before.balloons.len);
    try testing.expectEqualStrings("Safe", before.balloons[0].name);
    try tmp.dir.rename("ghost/one/balloon", tmp.dir, "old", io);
    try tmp.dir.symLink(io, "../../other", "ghost/one/balloon", .{ .is_directory = true });
    var after: t.Inventory = .{};
    try scopeBalloons(io, a, base, root, &after);
    try testing.expectEqual(0, after.balloons.len);
    try testing.expectError(error.FileNotFound, reloadBalloon(io, a, root, after.balloons, before.balloons[0].path));
}

test "grouped launches and add-ons use the selected Ghost even when folders match" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "ghost/Twin/ghost/master", "name,Original\nsakura.name,One");
    try fixture(tmp.dir, "GroUps/Books/Ghost/Twin/ghost/master", "name,Other\nsakura.name,Two");
    try fixture(tmp.dir, "GroUps/Books/Ghost/Twin/Shell/Summer", "name,Summer");
    try fixture(tmp.dir, "GroUps/Books/Ghost/Twin/groups/More/shell/wrong", "name,Unrelated");
    try fixture(tmp.dir, "GroUps/Books/Balloon/Blue", "name,Sky");
    const owner = try path.join(a, &.{ base, "GroUps", "Books", "Ghost", "Twin" });
    const ghosts = try list(io, a, base, .ghost);
    try testing.expectEqual(2, ghosts.len);
    try testing.expectEqualStrings("Original", (try resolve(io, a, base, ghosts, "Twin")).name);
    try remember(io, a, base, owner);
    const selected = match(ghosts, (try last(io, a, base)).?) orelse return error.GhostNotFound;
    try testing.expectEqualStrings("Two", selected.sakura);
    const shells = try list(io, a, selected.path, .shell);
    try testing.expectEqual(1, shells.len);
    try testing.expectEqualStrings("Summer", shells[0].name);
    const balloons = try list(io, a, base, .balloon);
    try testing.expectEqualStrings("Sky", (try resolve(io, a, null, balloons, "blue")).name);

    const target = @import("nar/target.zig");
    const result = try target.resolve(io, testing.allocator, a, base, .{ .items = &.{
        .{ .kind = .shell, .source = base, .name = "Summer", .directory = "summer", .accept = "Two" },
        .{ .kind = .supplement, .source = base, .name = "Patch" },
    } }, owner);
    try testing.expectEqualStrings("GroUps/Books/Ghost/Twin/Shell/Summer", result[0].dest);
    try testing.expectEqualStrings("GroUps/Books/Ghost/Twin", result[1].dest);
    try testing.expect(result[0].exists and result[1].exists);
}

test "grouped discovery rejects linked ancestors, unsafe components and folded siblings" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "outside/balloon/Bad", "name,Outside");
    try tmp.dir.symLink(io, "outside", "groups", .{ .is_directory = true });
    try testing.expectEqual(0, (try list(io, a, base, .balloon)).len);
    try tmp.dir.deleteFile(io, "groups");
    try fixture(tmp.dir, "groups/Books/balloon/Case", "name,One");
    try fixture(tmp.dir, "groups/Books/balloon/case", "name,Two");
    try fixture(tmp.dir, "groups/Books/balloon/Good", "name,Good");
    try fixture(tmp.dir, "groups/AUX/balloon/Bad", "name,Unsafe");
    try fixture(tmp.dir, "groups/É/balloon/Bad", "name,Alias");
    try tmp.dir.createDirPath(io, "groups/é");
    try tmp.dir.symLink(io, "../outside", "groups/linked", .{ .is_directory = true });
    try tmp.dir.createDirPath(io, "groups/other");
    try tmp.dir.symLink(io, "../../outside/balloon", "groups/other/balloon", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../../../outside/balloon/Bad", "groups/Books/balloon/link", .{ .is_directory = true });
    try tmp.dir.createDirPath(io, "groups/Books/balloon/hard");
    try tmp.dir.hardLink("outside/balloon/Bad/descript.txt", tmp.dir, "groups/Books/balloon/hard/descript.txt", io, .{});
    const balloons = try list(io, a, base, .balloon);
    try testing.expectEqual(1, balloons.len);
    try testing.expectEqualStrings("Good", balloons[0].name);
}

test "moving a Ghost preserves launch order and first-boot flags without duplicate roots" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const source = try path.join(a, &.{ base, "ghost", "A" });
    const destination = try path.join(a, &.{ base, "groups", "Books", "ghost", "A" });
    const other = try path.join(a, &.{ base, "ghost", "AA" });
    try moved(io, a, base, source, destination);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, state_file, .{}));
    try remember(io, a, base, destination);
    try remember(io, a, base, source);
    try remember(io, a, base, other);
    try moved(io, a, base, source, destination);
    try testing.expectEqualStrings(other, (try last(io, a, base)).?);
    try testing.expect(try first(io, a, base, source));
    try testing.expect(!try first(io, a, base, destination));
    try testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ other, "\x00", destination, "\x00" }), try history(io, a, tmp.dir));
    try moved(io, a, base, other, source);
    try testing.expectEqualStrings(source, (try last(io, a, base)).?);
    try testing.expect(!try first(io, a, base, destination));
}

test "moving an unlaunched Ghost clears a former occupant's launch record" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const source = try path.join(a, &.{ base, "groups", "Books", "ghost", "A" });
    const destination = try path.join(a, &.{ base, "ghost", "A" });
    const other = try path.join(a, &.{ base, "ghost", "AA" });
    try remember(io, a, base, other);
    try remember(io, a, base, destination);
    try moved(io, a, base, source, destination);
    try testing.expect(try first(io, a, base, destination));
    try testing.expectEqualStrings(other, (try last(io, a, base)).?);
}

test "remembering a different Ghost preserves previous first-boot flags and recovers after corrupt state" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const one = try path.join(a, &.{ base, "one" });
    const two = try path.join(a, &.{ base, "two" });
    try testing.expect(try last(io, a, base) == null);
    try testing.expect(try first(io, a, base, one));
    try remember(io, a, base, one);
    try testing.expect(try first(io, a, base, two));
    try remember(io, a, base, two);
    try testing.expectEqualStrings(two, (try last(io, a, base)) orelse return error.TestUnexpectedResult);
    try testing.expect(!try first(io, a, base, one));
    try testing.expect(!try first(io, a, base, two));
    try remember(io, a, base, one);
    try testing.expectEqualStrings(one, (try last(io, a, base)) orelse return error.TestUnexpectedResult);
    try testing.expect(!try first(io, a, base, two));
    try tmp.dir.writeFile(io, .{ .sub_path = state_file, .data = "truncated" });
    try testing.expect(try last(io, a, base) == null);
    try testing.expect(try first(io, a, base, one));
    try remember(io, a, base, two);
    try testing.expectEqualStrings(two, (try last(io, a, base)) orelse return error.TestUnexpectedResult);
}
