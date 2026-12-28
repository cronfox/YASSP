//! Only descriptor data needed by properties survives catalog discovery.
//! Character defaults borrow the active outfit and are rebuilt on shell change.
const std = @import("std");
const ghost = @import("ghost.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const eq = std.ascii.eqlIgnoreCase;

pub const Metadata = struct {
    package_uuid: ?[24]u8 = null,
    craftmanw: ?Bytes = null,
    craftmanurl: ?Bytes = null,
    homeurl: ?Bytes = null,
    thumbnail: ?Bytes = null,
    icon: ?Bytes = null,
    hidden: bool = false,

    pub fn same(self: Metadata, other: Metadata) bool {
        if (self.hidden != other.hidden or !std.meta.eql(self.package_uuid, other.package_uuid)) return false;
        inline for (.{ "craftmanw", "craftmanurl", "homeurl", "thumbnail", "icon" }) |key| {
            if (!std.mem.eql(u8, @field(self, key) orelse "", @field(other, key) orelse "")) return false;
        }
        return true;
    }

    pub fn copy(self: Metadata, a: Allocator) !*const Metadata {
        const result = try a.create(Metadata);
        result.* = .{ .hidden = self.hidden, .package_uuid = self.package_uuid };
        inline for (.{ "craftmanw", "craftmanurl", "homeurl", "thumbnail", "icon" }) |field| {
            if (@field(self, field)) |value| @field(result, field) = try a.dupe(u8, value);
        }
        return result;
    }
};

pub const Descriptor = struct {
    data: Metadata = .{},
    author: ?Bytes = null,
    icon: ?Bytes = null,

    fn publicUrl(value: Bytes) ?Bytes {
        // Descriptor URLs are public metadata, but embedded authentication
        // must not leave the package even on the supervisor channel.
        const uri = std.Uri.parse(value) catch return null;
        return if (uri.user == null and uri.password == null) value else null;
    }

    pub fn field(self: *Descriptor, key: Bytes, value: Bytes) void {
        if (value.len == 0 or value.len > 4096) return;
        if (eq(key, "craftman")) self.author = value;
        if (eq(key, "craftmanw")) self.data.craftmanw = value;
        if (eq(key, "craftmanurl")) self.data.craftmanurl = publicUrl(value);
        if (eq(key, "homeurl")) self.data.homeurl = publicUrl(value);
        if (eq(key, "menu")) self.data.hidden = eq(value, "hidden");
        if (eq(key, "icon")) self.icon = value;
    }

    // Keep the directory precedence of the native preview. Only a missing
    // candidate permits a fallback; a link or an ambiguous name is a miss.
    fn asset(io: Io, temp: Allocator, root: Bytes, dirs: []const Bytes, names: []const Bytes) !?Bytes {
        for (dirs) |dir| {
            for (names) |name| {
                if (name.len == 0 or name[0] == '/' or name[0] == '\\') return null;
                // Recheck the descriptor directory itself after a live reload.
                var buf: [Io.Dir.max_path_bytes]u8 = undefined;
                const relative = if (dir.len == 0) name else std.fmt.bufPrint(&buf, "{s}/{s}", .{ dir, name }) catch return null;
                return ghost.child(io, temp, root, relative, .file) catch |err| switch (err) {
                    error.FileNotFound => continue,
                    error.OutOfMemory, error.Canceled => return err,
                    else => null,
                };
            }
        }
        return null;
    }

    pub fn finish(self: Descriptor, io: Io, a: Allocator, temp: Allocator, root: Bytes, ghost_dir: Bytes) !?*const Metadata {
        if (root.len == 0) return null; // Validation of an unpublished update tree.
        var data = self.data;
        data.craftmanw = data.craftmanw orelse self.author;
        const dirs: []const Bytes = if (ghost_dir.len == 0) &.{""} else &.{ ghost_dir, "" };
        data.thumbnail = try asset(io, temp, root, dirs, &.{ "thumbnail.png", "thumbnail.pnr" });
        if (ghost_dir.len != 0) {
            if (self.icon) |name| data.icon = try asset(io, temp, root, &.{ghost_dir}, &.{name});
        }
        if (data.package_uuid == null and data.craftmanw == null and data.craftmanurl == null and data.homeurl == null and data.thumbnail == null and data.icon == null and !data.hidden) return null;
        return try data.copy(a);
    }
};

pub const Dress = enum { none, auto, hidden };
const Character = struct {
    name: ?Bytes = null,
    surface: ?i32 = null,
    dress: Dress = .none,
};

pub fn scopeId(prefix: Bytes) ?u32 {
    if (eq(prefix, "sakura")) return 0;
    if (eq(prefix, "kero")) return 1;
    if (!std.ascii.startsWithIgnoreCase(prefix, "char") or std.mem.findNone(u8, prefix[4..], "0123456789") != null) return null;
    const id = std.fmt.parseUnsigned(u32, prefix[4..], 10) catch return null;
    return if (id >= 2) id else null;
}

pub const Characters = struct {
    items: std.AutoHashMapUnmanaged(u32, Character) = .empty,
    allow_override: bool = true,
    // null only for a view without an outfit. An unnamed outfit must clear
    // any alias that came from the launch Shell.
    selfname2: ?Bytes = null,

    pub fn init(a: Allocator, owner: Bytes, shell: Bytes) !Characters {
        var result: Characters = .{};
        try result.read(a, owner, false);
        try result.read(a, shell, true);
        result.selfname2 = try ghost.displayName(a, result.selfname2 orelse "");
        return result;
    }

    pub fn get(self: *const Characters, id: u32) Character {
        return self.items.get(id) orelse .{};
    }

    fn read(self: *Characters, a: Allocator, text: Bytes, shell: bool) !void {
        var title: ?Bytes = null;
        var lines = std.mem.tokenizeAny(u8, std.mem.cutPrefix(u8, text, "\xef\xbb\xbf") orelse text, "\r\n");
        while (lines.next()) |line| {
            const raw_key, const raw = std.mem.cutScalar(u8, line, ',') orelse continue;
            const key = std.mem.trim(u8, raw_key, " \t");
            const value = std.mem.trim(u8, raw, " \t");
            if (value.len == 0) continue;
            if (!shell and eq(key, "name")) title = value;
            if (!shell and eq(key, "name.allowoverride")) self.allow_override = !eq(value, "0");
            const prefix, const tag = std.mem.cutScalar(u8, key, '.') orelse continue;
            const id = scopeId(prefix) orelse continue;
            if (id == 0 and eq(tag, "name2")) {
                if (!shell or self.allow_override) self.selfname2 = value;
                continue;
            }
            if (!eq(tag, "name") and !eq(tag, "seriko.defaultsurface") and !(shell and eq(tag, "menu"))) continue;
            const item = (try self.items.getOrPutValue(a, id, .{})).value_ptr;
            if (eq(tag, "name")) {
                if (!shell or self.allow_override) item.name = try ghost.displayName(a, value);
            } else if (eq(tag, "seriko.defaultsurface")) {
                item.surface = std.fmt.parseInt(i32, value, 10) catch continue;
            } else {
                item.dress = if (eq(value, "hidden")) .hidden else if (eq(value, "auto")) .auto else .none;
            }
        }
        // A shell may be the sole source of either name at launch. Once
        // removed it must not remain the fallback for subsequent shells.
        if (title) |name| {
            const primary = (try self.items.getOrPutValue(a, 0, .{})).value_ptr;
            if (primary.name == null) primary.name = try ghost.displayName(a, name);
            const partner = (try self.items.getOrPutValue(a, 1, .{})).value_ptr;
            if (partner.name == null) partner.name = "";
        }
    }
};
