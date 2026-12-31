const std = @import("std");
const t = @import("../live_types.zig");
const platform = @import("../platform/system.zig");
const Monitor = @import("system_monitor.zig").Monitor;
const Player = @import("../player.zig").Player;
const metadata = @import("../library/metadata.zig");
const samePath = @import("../library.zig").samePath;
const wine_paths = @import("../wine/paths.zig");
const geometry = @import("../desktop/screen.zig");
const history = @import("../app/history.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = t.Bytes;
const testing = std.testing;
const windows = @import("builtin").os.tag == .windows;

fn is(x: Bytes, y: Bytes) bool {
    return std.mem.eql(u8, x, y);
}

fn after(text: Bytes, prefix: Bytes) ?Bytes {
    if (!std.mem.startsWith(u8, text, prefix)) return null;
    return text[prefix.len..];
}

fn decimal(buf: *[32]u8, value: anytype) Bytes {
    return std.fmt.bufPrint(buf, "{d}", .{value}) catch unreachable;
}

fn unsigned(comptime T: type, text: Bytes) ?T {
    if (text.len == 0 or std.mem.findNone(u8, text, "0123456789") != null) return null;
    return std.fmt.parseUnsigned(T, text, 10) catch null;
}

const Calendar = extern struct {
    year: u16,
    month: u16,
    weekday: u16,
    day: u16,
    hour: u16,
    minute: u16,
    second: u16,
    millisecond: u16,
};
extern "kernel32" fn FileTimeToSystemTime(*const i64, *Calendar) callconv(.winapi) i32;
extern "kernel32" fn SystemTimeToTzSpecificLocalTime(?*const anyopaque, *const Calendar, *Calendar) callconv(.winapi) i32;

pub fn localMinute(ms: i64) !u16 {
    return (try calendar(ms)).minute;
}

fn calendar(ms: i64) !Calendar {
    if (windows) {
        const ticks = std.math.cast(i64, (@as(i128, ms) - std.time.epoch.windows * std.time.ms_per_s) * 10_000) orelse return error.LocalTimeUnavailable;
        var utc: Calendar = undefined;
        var local: Calendar = undefined;
        if (FileTimeToSystemTime(&ticks, &utc) == 0 or SystemTimeToTzSpecificLocalTime(null, &utc, &local) == 0)
            return error.LocalTimeUnavailable;
        return local;
    }
    const tm = try platform.native.localTime(ms);
    return .{
        .year = std.math.cast(u16, tm.year + 1900) orelse return error.LocalTimeUnavailable,
        .month = @intCast(tm.mon + 1),
        .weekday = @intCast(tm.wday),
        .day = @intCast(tm.mday),
        .hour = @intCast(tm.hour),
        .minute = @intCast(tm.min),
        .second = @intCast(tm.sec),
        .millisecond = @intCast(@mod(ms, std.time.ms_per_s)),
    };
}

fn installTime(pack: t.Pack, buf: *[32]u8) Bytes {
    const unknown = "0,0,0,0,0,0";
    const data = pack.metadata orelse return unknown;
    const seconds = data.install_time orelse return unknown;
    const ms = std.math.cast(i64, @as(i128, seconds) * std.time.ms_per_s) orelse return unknown;
    const local = calendar(ms) catch return unknown;
    return std.fmt.bufPrint(buf, "{d},{d},{d},{d},{d},{d}", .{
        local.year, local.month, local.day, local.hour, local.minute, local.second,
    }) catch unreachable;
}

const Wine = struct {
    io: Io,
    arena: Allocator,
    prefix: ?Bytes,

    // Only use this spelling to compare package paths. Titles, folders,
    // plugin IDs and UUIDs must still match the original selector.
    fn path(self: Wine, name: Bytes) Bytes {
        const host = wine_paths.host(self.io, self.arena, self.prefix, name) catch return name;
        if (host.ptr == name.ptr or host.len <= 1) return host;
        return std.mem.trimEnd(u8, host, "/");
    }
};

const Selector = struct {
    field: Bytes,
    name: ?Bytes = null,
    path: Bytes = "",
    index: ?usize = null,

    fn parse(text: Bytes, comptime list: Bytes, wine: ?Wine) ?Selector {
        if (after(text, list ++ ".current.")) |field| return .{ .field = field };
        const by_index = after(text, list ++ ".index(");
        const rest = by_index orelse after(text, list ++ "(") orelse return null;
        const end = std.mem.find(u8, rest, ").") orelse return null;
        if (end == 0) return null;
        const field = rest[end + 2 ..];
        if (by_index != null) return .{ .field = field, .index = unsigned(usize, rest[0..end]) orelse return null };
        const name = rest[0..end];
        return .{ .field = field, .name = name, .path = if (wine) |w| w.path(name) else name };
    }

    fn matches(s: Selector, pack: t.Pack, ghost: bool) bool {
        if (samePath(s.path, pack.path)) return true;
        const name = s.name.?;
        if (pack.plugin_id.len != 0 and std.ascii.eqlIgnoreCase(name, pack.plugin_id)) return true;
        if (std.fs.path.isAbsolute(name)) return false;
        return is(name, pack.name) or is(name, pack.folder) or (ghost and is(name, pack.sakura));
    }

    fn balloonIndex(s: Selector, packs: []const t.Pack) ?usize {
        const name = s.name orelse return null;
        if (s.path.ptr != name.ptr) {
            for (packs, 0..) |pack, i| if (samePath(pack.path, s.path)) return i;
        }
        return @import("../library.zig").matchIndex(packs, name, .unique);
    }

    fn select(s: Selector, packs: []const t.Pack, current: ?t.Pack, ghost: bool) ?Target {
        if (s.index) |i| {
            if (i >= packs.len) return null;
            return .{ .field = s.field, .pack = packs[i], .index = i };
        }
        if (s.name != null) {
            // A canonical path is unambiguous even if another package uses
            // that path as its title. Never pick one of two identical titles.
            var found: ?Target = null;
            for (packs, 0..) |pack, i| {
                if (samePath(pack.path, s.path)) return .{ .field = s.field, .pack = pack, .index = i };
            }
            for (packs, 0..) |pack, i| {
                if (!s.matches(pack, ghost)) continue;
                if (found != null) return null;
                found = .{ .field = s.field, .pack = pack, .index = i };
            }
            if (found) |item| return item;
            if (current == null or !s.matches(current.?, ghost)) return null;
        }
        const pack = current orelse return null;
        return .{ .field = s.field, .pack = pack };
    }
};

fn keyFor(pack: t.Pack) Bytes {
    return if (pack.path.len != 0) pack.path else pack.name;
}

const DescriptorProperty = enum {
    craftmanw,
    craftmanurl,
    homeurl,
    thumbnail,
    icon,
    craftman,
    id,
    type,
    metainfo,
    githubrepo,
    uuid_base,
    uuid,
    @"recommended.ghost",
    @"recommended.ghost.name",
    @"recommended.ghost.path",

    fn parse(key: Bytes) ?DescriptorProperty {
        return std.meta.stringToEnum(DescriptorProperty, key);
    }

    fn read(field: DescriptorProperty, data: *const metadata.Metadata) ?Bytes {
        return switch (field) {
            .type => if (data.balloon) "balloon" else null,
            .uuid => if (data.balloon and data.package_uuid != null) &data.package_uuid.? else null,
            .@"recommended.ghost", .@"recommended.ghost.name" => data.recommended_ghost,
            .@"recommended.ghost.path" => data.recommended_ghost_path,
            inline else => |key| @field(data, @tagName(key)),
        };
    }
};

const Target = struct {
    field: Bytes,
    pack: t.Pack,
    index: ?usize = null,
    local: bool = false,

    fn read(target: Target, packs: []const t.Pack, balloon: bool, buf: *[32]u8) ?Bytes {
        const pack = target.pack;
        const field = target.field;
        if (is(field, "name")) return pack.name;
        if (pack.metadata) |data| {
            if (DescriptorProperty.parse(field)) |property| return property.read(data);
        }
        if (is(field, "path")) return if (pack.path.len != 0) pack.path else null;
        if (!balloon and is(field, "sakuraname")) return pack.sakura;
        if (!balloon and is(field, "keroname")) return pack.kero;
        if (is(field, "index")) {
            if (target.index) |i| return decimal(buf, i);
            for (packs, 0..) |p, i| if (pack.path.len != 0 and samePath(p.path, pack.path)) return decimal(buf, i);
        }
        return null;
    }
};

const MenuKey = struct { shell: Bytes, scope: ?u32 = null };
const Mode = enum {
    hidden,
    auto,
    none,
    shown,

    fn parse(text: Bytes, dress: bool) ?Mode {
        if (is(text, "hidden")) return .hidden;
        if (!dress) return if (text.len == 0) .shown else null;
        if (is(text, "auto")) return .auto;
        if (is(text, "none")) return .none;
        return null;
    }
};
const Menu = struct { key: MenuKey, mode: Mode };

pub const View = struct {
    player: *const Player,
    characters: *const metadata.Characters = &.{},
    selections: *const @import("../surface/selection.zig").Modes = &.{},
    status: Bytes = "",
    external: bool = false,
    wine_shiori: bool = false,
    wine_prefix: ?Bytes = null,
    extensions: ?t.Dispatcher = null,
    confidential: ?*bool = null,

    fn wine(self: View, io: Io, arena: Allocator) ?Wine {
        if (!self.wine_shiori or self.external) return null;
        return .{ .io = io, .arena = arena, .prefix = self.wine_prefix };
    }
};

fn atPath(packs: []const t.Pack, path: Bytes) ?t.Pack {
    if (path.len != 0) for (packs) |pack| {
        if (samePath(pack.path, path)) return pack;
    };
    return null;
}

/// A lookup context borrows a single event's identity. Resolve selectors on
/// demand instead of formatting keys for every installed package every tick.
const Snapshot = struct {
    owner: *Properties,
    io: Io,
    arena: Allocator,
    info: t.Identity,
    live: View,
    username: Bytes,
    unix: i64,
    millisecond: u16,
    weekday: u16,

    fn root(info: t.Identity) Bytes {
        if (info.root.len != 0) return info.root;
        var match: ?Bytes = null;
        for (info.installed) |pack| {
            if (!is(pack.name, info.name) or !is(pack.sakura, info.sakura)) continue;
            if (match != null) return ""; // Another installation is not this live Ghost.
            match = pack.path;
        }
        return match orelse "";
    }

    fn current(info: *const t.Identity) t.Pack {
        return .{ .name = info.name, .path = info.root, .ghost_dir = info.ghost_dir, .sakura = info.sakura, .kero = info.kero, .metadata = info.metadata };
    }

    fn installedGhost(info: t.Identity, path: Bytes, dir: Bytes) ?t.Pack {
        const pack = atPath(info.installed, path) orelse return null;
        return if (dir.len == 0 or samePath(pack.ghost_dir, dir)) pack else null;
    }

    fn resolver(s: *const Snapshot) ?Wine {
        return s.live.wine(s.io, s.arena);
    }

    fn ghost(info: *const t.Identity, key: Bytes, wine: ?Wine) ?Target {
        const pack = current(info);
        if (after(key, "currentghost.")) |field| return .{ .field = field, .pack = pack, .local = true };
        if (Selector.parse(key, "ghostlist", wine)) |sel| {
            var target = sel.select(info.installed, pack, true) orelse return null;
            if ((sel.name == null and sel.index == null) or (pack.path.len != 0 and samePath(pack.path, target.pack.path))) {
                target.local = true;
                target.pack = pack;
            }
            return target;
        }
        const sel = Selector.parse(key, "activeghostlist", wine) orelse return null;
        // Each resident receives the other active Ghosts in controller order.
        // Its own active list starts with itself.
        const local = if (sel.name) |name| sel.matches(pack, true) or is(name, info.id) else (sel.index orelse 0) == 0;
        var found: ?Target = if (local) .{ .field = sel.field, .pack = pack, .index = 0, .local = true } else null;
        if (sel.name == null and local) return found;
        for (info.active, 1..) |peer, index| {
            if (sel.index != null and sel.index.? != index) continue;
            var p = installedGhost(info.*, peer.path, peer.ghost_dir) orelse t.Pack{ .name = peer.name, .path = peer.path, .metadata = peer.metadata };
            p.name = peer.name;
            p.sakura = peer.sakura;
            p.kero = peer.kero;
            if (sel.name != null and !sel.matches(p, true)) continue;
            if (found != null) return null;
            found = .{ .field = sel.field, .pack = p, .index = index };
        }
        return found;
    }

    fn shell(s: *const Snapshot, field: Bytes) ?Target {
        const sel = Selector.parse(field, "shelllist", s.resolver()) orelse return null;
        return sel.select(s.info.shells, s.info.shell, false);
    }

    fn menu(s: *const Snapshot, field: Bytes) ?MenuKey {
        if (s.shell(field)) |target| {
            if (!is(target.field, "menu") or target.pack.path.len == 0) return null;
            return .{ .shell = target.pack.path };
        }
        const prefix = std.mem.cutSuffix(u8, field, ".bind.menu") orelse return null;
        if (s.info.shell.path.len == 0) return null;
        return .{ .shell = s.info.shell.path, .scope = metadata.scopeId(prefix) orelse return null };
    }

    // A Balloon can recommend several Ghost folders. Descriptor-relative
    // entries stay relative; only host absolute paths need a drive.
    fn recommendedPaths(a: Allocator, value: Bytes) !Bytes {
        if (std.mem.findScalar(u8, value, ',') == null) return wine_paths.forWine(a, value, .folder);
        var out: std.ArrayList(u8) = .empty;
        var copied: usize = 0;
        var parts = std.mem.splitScalar(u8, value, ',');
        while (parts.next()) |part| {
            const mapped = try wine_paths.forWine(a, part, .folder);
            if (mapped.ptr == part.ptr) continue;
            defer a.free(mapped);
            const start = @intFromPtr(part.ptr) - @intFromPtr(value.ptr);
            try out.appendSlice(a, value[copied..start]);
            try out.appendSlice(a, mapped);
            copied = start + part.len;
        }
        if (copied == 0) return value;
        try out.appendSlice(a, value[copied..]);
        return out.items;
    }

    fn readTarget(s: *const Snapshot, target: Target, packs: []const t.Pack, non_ghost: bool, buf: *[32]u8) ?Bytes {
        if (!non_ghost and is(target.field, "username") and !s.live.external) {
            if (s.live.confidential) |flag| flag.* = true;
            if (target.local) return s.username;
            for (s.info.active) |peer| if (samePath(peer.path, target.pack.path)) return peer.username;
        }
        if (is(target.field, "install_time")) {
            if (s.live.external) return null;
            if (s.live.confidential) |flag| flag.* = true;
            return installTime(target.pack, buf);
        }
        if (is(target.field, "update_time") or is(target.field, "update_result")) {
            if (target.pack.path.len == 0) return null;
            for (s.info.updates) |result| {
                if (!samePath(result.path, target.pack.path)) continue;
                if (is(target.field, "update_result")) return @tagName(result.status);
                return decimal(buf, result.time orelse return null);
            }
            return null;
        }
        const value = target.read(packs, non_ghost, buf) orelse return null;
        const directory = is(target.field, "path");
        const recommendations = is(target.field, "recommended.ghost.path");
        if (!directory and !recommendations and !is(target.field, "icon") and !is(target.field, "thumbnail")) return value;
        if (s.live.external) return null;
        if (!s.live.wine_shiori) return value;
        if (recommendations) return recommendedPaths(s.arena, value) catch null;
        return wine_paths.forWine(s.arena, value, if (directory) .folder else .file) catch null;
    }

    const ScopeField = struct {
        id: u32,
        tag: Bytes,

        fn parse(field: Bytes) ?ScopeField {
            const rest = after(field, "scope(") orelse return null;
            const raw, const tag = std.mem.cut(u8, rest, ").") orelse return null;
            return .{ .id = unsigned(u32, raw) orelse return null, .tag = tag };
        }

        fn position(key: ScopeField) bool {
            return is(key.tag, "x") or is(key.tag, "y") or is(key.tag, "rect");
        }
    };

    fn scope(s: *const Snapshot, field: Bytes, buf: *[32]u8) ?Bytes {
        const p = s.live.player;
        if (is(field, "scope.count")) {
            var maximum: u32 = 0;
            for (p.scopes[0..p.count]) |*actor| maximum = @max(actor.id, maximum);
            return decimal(buf, @as(u64, maximum) + 1);
        }
        const key = ScopeField.parse(field) orelse return null;
        const id = key.id;
        const tag = key.tag;
        if (is(tag, "surface.num")) return decimal(buf, p.surface(id) orelse return null);
        if (key.position()) {
            if (p.surface(id)) |pose| {
                if (pose < 0 and p.shell_lock == .unlocked and !s.live.selections.active.contains(id)) return null;
            }
            for (s.owner.windows) |win| {
                if (win.scope != id) continue;
                const rect = win.rect;
                if (!is(tag, "rect")) {
                    if (win.relative_to != null) return null;
                    const base = win.surface_base orelse t.Point{ .x = @divFloor(rect.w, 2), .y = rect.h };
                    if (is(tag, "x")) return decimal(buf, @as(i64, rect.x) + base.x);
                    return decimal(buf, @as(i64, rect.y) + base.y);
                }
                // Layer-shell can measure the window even when the compositor
                // doesn't say which edge a panel occupies. Keep its local rect.
                const origin = win.relative_to orelse t.Area{};
                const left = @as(i64, rect.x) - origin.x;
                const top = @as(i64, rect.y) - origin.y;
                const coords = .{ left, top, left + rect.w, top + rect.h };
                return std.fmt.bufPrint(buf, "{d},{d},{d},{d}", coords) catch
                    s.arena.print("{d},{d},{d},{d}", coords) catch null;
            }
            return null;
        }
        const character = s.live.characters.get(id);
        if (is(tag, "name")) return character.name orelse switch (id) {
            0 => s.info.sakura,
            1 => s.info.kero,
            else => null,
        };
        if (is(tag, "seriko.defaultsurface")) {
            if (character.surface) |value| return decimal(buf, value);
            if (p.surface(id) == null) return null;
            // Player.defaults belongs to the launch shell, not necessarily
            // the shell whose descriptors are active now.
            const fallback: i32 = switch (id) {
                0 => 0,
                1 => if ((character.name orelse s.info.kero).len != 0) 10 else -1,
                else => -1,
            };
            return decimal(buf, fallback);
        }
        return null;
    }

    fn recent(s: *const Snapshot, key: Bytes, buf: *[32]u8) ?Bytes {
        const data = s.owner.activity.view();
        inline for (comptime std.meta.fieldNames(history.Kind)) |kind| {
            const rows = @field(data, kind);
            if (is(key, kind ++ ".count")) return decimal(buf, rows.len);
            if (Selector.parse(key, kind, s.resolver())) |sel| {
                const i = sel.index orelse blk: {
                    const name = sel.name orelse return null;
                    var found: ?usize = null;
                    var ambiguous = false;
                    for (rows, 0..) |row, j| {
                        if (samePath(row.pack.path, sel.path)) break :blk j;
                        if (!sel.matches(row.pack, false) and !(is(kind, "plugin") and row.id.len != 0 and std.ascii.eqlIgnoreCase(row.id, name))) continue;
                        if (found != null) ambiguous = true;
                        found = j;
                    }
                    if (ambiguous) return null;
                    if (found) |j| break :blk j;
                    if (comptime is(kind, "balloon")) {
                        const index = sel.balloonIndex(s.info.balloons) orelse return null;
                        for (rows, 0..) |row, j| if (samePath(row.pack.path, s.info.balloons[index].path)) break :blk j;
                    }
                    return null;
                };
                if (i >= rows.len) return null;
                const pack = rows[i].pack;
                const ghost_kind = comptime is(kind, "ghost");
                const local = ghost_kind and samePath(pack.path, s.info.root);
                var target: Target = .{ .field = sel.field, .pack = pack, .index = i, .local = local };
                // History keeps identities only. Read metadata by path from the current
                // catalog, retaining the MRU position even when catalog order differs.
                if (comptime is(kind, "plugin")) {
                    if (is(sel.field, "id")) return rows[i].id;
                }
                const packs = if (ghost_kind) s.info.installed else @field(s.info, kind ++ "s");
                if (is(sel.field, "install_time") or DescriptorProperty.parse(sel.field) != null) {
                    target.pack = if (local)
                        current(&s.info)
                    else if (is(kind, "balloon") and samePath(pack.path, s.info.balloon.path))
                        s.info.balloon
                    else
                        atPath(packs, pack.path) orelse pack;
                    if (comptime is(kind, "plugin")) {
                        if (!is(target.pack.plugin_id, rows[i].id)) target.pack = pack;
                    }
                }
                return s.readTarget(target, packs, !ghost_kind, buf);
            }
        }
        return null;
    }

    fn usage(s: *const Snapshot, sel: Selector, buf: *[32]u8) ?Bytes {
        if (s.owner.ranking == null)
            s.owner.ranking = history.Ranking.init(s.owner.activity.view().ghost, @import("../relay.zig").time(s.io));
        const rank = &s.owner.ranking.?;
        const row = if (sel.index) |i| rank.at(i) orelse return null else blk: {
            const name = sel.name orelse return null;
            for (rank.order[0..rank.len]) |i| {
                if (is(rank.rows[i].pack.name, name)) break :blk rank.rows[i];
            }
            return null;
        };
        if (is(sel.field, "name")) return row.pack.name;
        if (is(sel.field, "sakuraname")) return row.pack.sakura;
        if (is(sel.field, "keroname")) return row.pack.kero;
        if (is(sel.field, "boottime")) return decimal(buf, row.boots);
        if (is(sel.field, "bootminute")) return decimal(buf, row.elapsed(rank.now) / std.time.ms_per_min);
        if (is(sel.field, "percent")) return rank.percent(row, buf);
        return null;
    }

    fn lookup(ptr: *const anyopaque, key: Bytes, buf: *[32]u8) ?Bytes {
        const s: *const Snapshot = @ptrCast(@alignCast(ptr));
        const info = s.info;
        if (is(key, "baseware.name")) return "YASSP";
        if (is(key, "baseware.version")) return @import("release").version;
        if (is(key, "system.cursor.pos")) {
            const cursor = s.owner.cursor orelse return null;
            return std.fmt.bufPrint(buf, "{d},{d}", .{ cursor.x, cursor.y }) catch unreachable;
        }
        if (is(key, "system.os.unixtime")) return decimal(buf, s.unix);
        if (is(key, "system.millisecond")) return decimal(buf, s.millisecond);
        if (is(key, "system.dayofweek")) return decimal(buf, s.weekday);
        if (after(key, "system.")) |field| return s.owner.system.?.lookup(field, buf);
        if (after(key, "history.")) |rest| return s.recent(rest, buf);
        if (Selector.parse(key, "rateofuselist", null)) |sel| return s.usage(sel, buf);
        if (is(key, "ghostlist.count")) return decimal(buf, info.installed.len);
        if (is(key, "activeghostlist.count")) return decimal(buf, info.others.len + 1);
        inline for (.{ "headline", "plugin" }) |kind| {
            const packs = @field(info, kind ++ "s");
            if (is(key, kind ++ "list.count")) return decimal(buf, packs.len);
            if (Selector.parse(key, kind ++ "list", s.resolver())) |sel| {
                const target = sel.select(packs, null, false) orelse return null;
                if (comptime is(kind, "plugin")) {
                    if (is(target.field, "id")) return target.pack.plugin_id;
                }
                return s.readTarget(target, packs, true, buf);
            }
        }
        if (is(key, "balloonlist.count")) return decimal(buf, info.balloons.len);
        if (Selector.parse(key, "balloonlist", s.resolver())) |sel| {
            const i = sel.index orelse sel.balloonIndex(info.balloons) orelse return null;
            if (i >= info.balloons.len) return null;
            return s.readTarget(.{ .field = sel.field, .pack = info.balloons[i], .index = i }, info.balloons, true, buf);
        }
        const target = ghost(&s.info, key, s.resolver()) orelse return null;
        if (s.readTarget(target, info.installed, false, buf)) |value| return value;
        const field = target.field;
        if (!target.local) return null;
        if (is(field, "status")) return s.live.status;
        if (std.mem.startsWith(u8, field, "scope")) return s.scope(field, buf);
        if (is(field, "seriko.surfacelist.all")) return info.surfaces.all;
        if (is(field, "seriko.surfacelist.defined")) return info.surfaces.defined;
        if (is(field, "shelllist.count")) return decimal(buf, info.shells.len);
        if (s.owner.pointer) |pointer| if (pointer.read(field, buf)) |value| return value;
        if (after(field, "balloon.")) |name| {
            if (s.owner.balloon_stage) |stage| {
                if (is(name, "count")) return decimal(buf, stage.player.count);
                if (after(name, "scope(")) |tail| {
                    const id, const metric = std.mem.cut(u8, tail, ").") orelse return null;
                    const actor_id = unsigned(u32, id) orelse return null;
                    const value = stage.balloon_metrics.read(stage, actor_id, metric) orelse return null;
                    // Balloon zoom is uniform; UKADOC reports both axes in percent.
                    if (is(metric, "scaling")) return std.fmt.bufPrint(buf, "{d},{d}", .{ value, value }) catch unreachable;
                    return decimal(buf, value);
                }
            }
            const balloon = Target{ .field = name, .pack = info.balloon };
            return s.readTarget(balloon, info.balloons, true, buf);
        }
        if (std.mem.endsWith(u8, field, ".bind.menu")) {
            const k = s.menu(field) orelse return null;
            return @tagName(s.owner.dressMode(info.shell, k.scope.?, s.live.characters));
        }
        const item = s.shell(field) orelse return null;
        if (is(item.field, "menu")) return if (s.owner.shellVisible(item.pack)) "" else "hidden";
        return s.readTarget(item, info.shells, true, buf);
    }

    fn from(vars: t.Variables) ?*const Snapshot {
        if (vars.lookup != lookup) return null;
        return @ptrCast(@alignCast(vars.context orelse return null));
    }

    fn localField(s: *const Snapshot, key: Bytes) ?Bytes {
        const target = ghost(&s.info, key, s.resolver()) orelse return null;
        return if (target.local) target.field else null;
    }
};

fn safe(text: Bytes) bool {
    return std.mem.findAny(u8, text, "\r\n\x00") == null;
}

fn readValue(a: Allocator, vars: t.Variables, key: Bytes, buf: *[32]u8) !?Bytes {
    for (vars.properties) |p| if (is(key, p.name)) return p.value;
    if (vars.lookup) |get| if (vars.context) |ctx| {
        if (get(ctx, key, buf)) |value| {
            if (vars.username_lookup != null and std.mem.endsWith(u8, key, ".username")) {
                if (Snapshot.from(vars)) |s| if (is(s.localField(key) orelse "", "username"))
                    return try vars.currentUsername(a);
            }
            return value;
        }
    };
    inline for (.{ "year", "month", "day", "hour", "minute", "second" }) |field| {
        if (is(key, "system." ++ field)) return decimal(buf, @field(vars, field));
    }
    if (is(key, "system.os.uptime")) return decimal(buf, vars.elapsed_ms / std.time.ms_per_s);
    if (is(key, "currentghost.username")) return try vars.currentUsername(a);
    if (is(key, "currentghost.scope(0).name")) return vars.selfname;
    if (is(key, "currentghost.scope(1).name")) return vars.keroname;
    return null;
}

fn extensionValue(d: t.Dispatcher, a: Allocator, name: Bytes, limit: usize) !?Bytes {
    const response = try d.send(a, .{ .id = "property.get", .sender_type = "internal,property", .refs = &.{name} });
    if (response.status != 200) return null;
    const value = response.value orelse return null;
    return if (value.len <= limit and safe(value)) value else null;
}

/// Text expansion is a read, not permission to turn arbitrary property
/// names into events. Only a trusted resident supplies the extension hook.
pub fn expandValue(a: Allocator, vars: t.Variables, key: Bytes, buf: *[32]u8) !?Bytes {
    if (try readValue(a, vars, key, buf)) |value| return value;
    const s = Snapshot.from(vars) orelse return null;
    if (s.live.external or key.len > 4096 or !safe(key)) return null;
    const d = s.live.extensions orelse return null;
    const name = after(s.localField(key) orelse return null, "ext.") orelse return null;
    if (name.len == 0) return null;
    if (s.live.confidential) |flag| flag.* = true;
    return extensionValue(d, a, name, 1024 * 1024);
}

pub const Properties = struct {
    system: ?Monitor = null,
    balloon_stage: ?*@import("../stage.zig").Stage = null,
    pointer: ?*@import("../surface/pointer.zig").State = null,
    cursor: ?t.Point = null,
    windows: []const geometry.Window = &.{},
    activity: history.Store = .{},
    ranking: ?history.Ranking = null,
    menus: std.ArrayList(Menu) = .empty,

    pub fn deinit(self: *Properties, gpa: Allocator) void {
        self.activity.deinit(gpa);
        for (self.menus.items) |item| gpa.free(item.key.shell);
        self.menus.deinit(gpa);
        self.* = .{};
    }

    fn mode(self: *const Properties, key: MenuKey) ?Mode {
        for (self.menus.items) |item| {
            if (item.key.scope == key.scope and is(item.key.shell, key.shell)) return item.mode;
        }
        return null;
    }

    pub fn shellVisible(self: *const Properties, pack: t.Pack) bool {
        if (self.mode(.{ .shell = keyFor(pack) })) |value| return value != .hidden;
        return if (pack.metadata) |data| !data.hidden else true;
    }

    pub fn dressMode(self: *const Properties, shell: t.Pack, scope_id: u32, characters: *const metadata.Characters) metadata.Dress {
        const value = self.mode(.{ .shell = keyFor(shell), .scope = scope_id }) orelse return characters.get(scope_id).dress;
        return switch (value) {
            .hidden => .hidden,
            .auto => .auto,
            .none => .none,
            .shown => unreachable,
        };
    }

    fn setMenu(self: *Properties, gpa: Allocator, key: MenuKey, value: Bytes) !void {
        const m = Mode.parse(value, key.scope != null) orelse return;
        for (self.menus.items) |*item| {
            if (item.key.scope == key.scope and is(item.key.shell, key.shell)) {
                item.mode = m;
                return;
            }
        }
        if (self.menus.items.len >= 256 or key.shell.len > 4096) return;
        const owned = try gpa.dupe(u8, key.shell);
        errdefer gpa.free(owned);
        try self.menus.append(gpa, .{ .key = .{ .shell = owned, .scope = key.scope }, .mode = m });
    }

    pub fn monitor(self: *Properties, io: Io) *Monitor {
        if (self.system == null) self.system = Monitor.init(io);
        return &self.system.?;
    }

    pub fn variables(self: *Properties, io: Io, a: Allocator, info: t.Identity, screen: t.Point, username: Bytes, live: View) !t.Variables {
        const ms = Io.Clock.real.now(io).toMilliseconds();
        const time = try calendar(ms);
        _ = self.monitor(io);
        const snap = try a.create(Snapshot);
        // Lazily rank once for the whole script or get-property request.
        self.ranking = null;
        snap.* = .{
            .owner = self,
            .arena = a,
            .io = io,
            .info = info,
            .live = live,
            .username = username,
            .unix = @divFloor(ms, std.time.ms_per_s),
            .millisecond = time.millisecond,
            .weekday = time.weekday,
        };
        snap.info.root = Snapshot.root(info);
        if (Snapshot.installedGhost(info, snap.info.root, info.ghost_dir)) |pack| snap.info.metadata = pack.metadata;
        if (atPath(info.shells, info.shell.path)) |pack| snap.info.shell = pack;
        if (atPath(info.balloons, info.balloon.path)) |pack| snap.info.balloon = pack;
        return .{
            .context = snap,
            .lookup = Snapshot.lookup,
            .username = if (live.external) "" else username,
            // Display names follow the outfit. Keep the selector identity in
            // snap.info identical to the supervisor's active Ghost roster.
            .selfname = live.characters.get(0).name orelse info.sakura,
            .selfname2 = live.characters.selfname2 orelse info.selfname2,
            .friendname = live.characters.friendname,
            .keroname = live.characters.get(1).name orelse info.kero,
            .screen_width = @intCast(@max(0, screen.x)),
            .screen_height = @intCast(@max(0, screen.y)),
            .year = time.year,
            .month = @intCast(time.month),
            .day = @intCast(time.day),
            .hour = @intCast(time.hour),
            .minute = @intCast(time.minute),
            .second = @intCast(time.second),
            .elapsed_ms = platform.uptimeMs(io),
        };
    }

    fn validCommand(c: t.Control) bool {
        const args = c.args;
        if (args.len < 4 or args.len > 3 + 256 or !is(args[1], "property") or args[2].len == 0) return false;
        const set = c.kind == .set_property;
        if (set) {
            if (!is(args[0], "set") or args.len != 4) return false;
        } else {
            if (c.kind != .get_property or !is(args[0], "get") or std.mem.trim(u8, args[2], " \t").len == 0) return false;
            for (args[2]) |byte| if (std.ascii.isControl(byte)) return false;
        }
        for (args[2..], 2..) |arg, i| {
            if (arg.len > @as(usize, if (set and i == 3) 64 * 1024 else 4096) or !safe(arg)) return false;
        }
        return true;
    }

    /// Preflight without reading extensions or usernames: the entire GET,
    /// including those potentially reentrant lookups, runs once after display.
    pub fn needsGeometry(c: t.Control, info: t.Identity, live: View, unmeasured: t.ScopeMask, io: Io, gpa: Allocator) bool {
        if (c.kind != .get_property or unmeasured == 0 or !validCommand(c)) return false;
        var local = info;
        local.root = Snapshot.root(info);
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const wine = live.wine(io, scratch.allocator());
        const player = live.player;
        for (c.args[3..]) |key| {
            const target = Snapshot.ghost(&local, key, wine) orelse continue;
            if (!target.local) continue;
            const field = Snapshot.ScopeField.parse(target.field) orelse continue;
            if (!field.position()) continue;
            for (player.scopes[0..player.count], 0..) |*actor, i| {
                if (actor.id != field.id) continue;
                if (actor.pose >= 0 and unmeasured & (@as(t.ScopeMask, 1) << @intCast(i)) != 0) return true;
                break;
            }
        }
        return false;
    }

    /// Only extension properties of this live Ghost cross into SHIORI. Never
    /// treat an unknown baseware key as an arbitrary SHIORI resource or event.
    pub fn command(self: *Properties, gpa: Allocator, a: Allocator, c: t.Control, vars: t.Variables, d: t.Dispatcher) !?t.Event {
        if (!validCommand(c)) return null;
        const args = c.args;
        const set = c.kind == .set_property;
        const snap = Snapshot.from(vars);
        if (snap) |s| if (s.live.external) return null;
        const encoding = if (snap) |s| s.info.charset else "UTF-8";
        if (set) {
            const s = snap orelse return null;
            const field = s.localField(args[2]) orelse return null;
            if (after(field, "ext.")) |name| {
                if (name.len != 0) _ = try d.send(a, .{
                    .id = "property.set",
                    .sender_type = "internal,property",
                    .refs = &.{ try a.dupe(u8, name), try a.dupe(u8, args[3]) },
                });
            } else if (s.menu(field)) |k| {
                try self.setMenu(gpa, k, args[3]);
            } else if (self.pointer) |pointer| try pointer.write(gpa, field, args[3]);
            return null;
        }
        // ValueNotify can replace the active program inside d.send. Finish
        // reading borrowed arguments and metadata before the first request.
        const callback = try a.dupe(u8, args[2]);
        const refs = try a.alloc(?Bytes, args.len - 3);
        @memset(refs, null);
        var pending: [256]u8 = undefined;
        var count: usize = 0;
        var remaining: usize = 1024 * 1024;
        var own_name = false;
        var confidential = false;
        for (args[3..], refs, 0..) |key, *out, i| {
            if (key.len == 0) continue;
            var buf: [32]u8 = undefined;
            if (try readValue(a, vars, key, &buf)) |value| {
                if (value.len > remaining or !safe(value)) continue;
                if (!std.ascii.eqlIgnoreCase(encoding, "UTF-8")) @import("../charset.zig").check(value, encoding) catch continue;
                if (std.mem.endsWith(u8, key, ".username")) {
                    // Returning the engine's own name must not downgrade its
                    // next local property command. Never relay the response.
                    if (snap != null and is(snap.?.localField(key) orelse "", "username")) {
                        own_name = true;
                    } else confidential = true;
                } else if (std.mem.endsWith(u8, key, ".install_time")) confidential = true;
                remaining -= value.len;
                out.* = try a.dupe(u8, value);
                continue;
            }
            const s = snap orelse continue;
            const field = s.localField(key) orelse continue;
            const name = after(field, "ext.") orelse continue;
            if (name.len == 0) continue;
            out.* = try a.dupe(u8, name);
            pending[count] = @intCast(i);
            count += 1;
        }
        for (pending[0..count]) |index| {
            const out = &refs[index];
            const name = out.*.?;
            out.* = null;
            // A response may carry unrelated scripts and a full wire frame.
            // Keep only Value; release the rest before the next property.
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            const value = try extensionValue(d, scratch.allocator(), name, remaining) orelse continue;
            if (!std.ascii.eqlIgnoreCase(encoding, "UTF-8")) @import("../charset.zig").check(value, encoding) catch continue;
            remaining -= value.len;
            out.* = try a.dupe(u8, value);
        }
        return .{
            .id = callback,
            .sender_type = "internal,property",
            .refs = refs,
            .confine_reply = own_name,
            .confidential = confidential or count != 0,
        };
    }
};

const sample: t.Identity = .{
    .id = "live-id",
    .name = "Pair",
    .sakura = "A",
    .kero = "B",
    .selfname2 = "Ace",
    .root = "/g",
    .shell = .{ .name = "昼", .path = "/g/shell/day" },
    .balloon = .{ .name = "Blue", .path = "/b" },
    .installed = &.{
        .{ .name = "Other", .sakura = "C", .path = "/h" },
        .{ .name = "Pair", .sakura = "A", .kero = "B", .path = "/g" },
    },
    .shells = &.{ .{ .name = "昼", .path = "/g/shell/day" }, .{ .name = "夜", .path = "/g/shell/night" } },
    .balloons = &.{.{ .name = "Blue", .path = "/b" }},
    .others = &.{"C\x015\x0110"},
    .active = &.{.{ .name = "Other", .sakura = "C", .path = "/h" }},
};

const Peer = struct {
    calls: usize = 0,

    fn dispatcher(self: *Peer) t.Dispatcher {
        return .{ .context = self, .call = call };
    }

    fn call(ptr: *anyopaque, a: Allocator, event: t.Event) !t.Answer {
        const self: *Peer = @ptrCast(@alignCast(ptr));
        self.calls += 1;
        try testing.expect(!event.notify);
        try testing.expectEqualStrings("internal,property", event.sender_type);
        if (std.mem.eql(u8, event.id, "property.set")) {
            try testing.expectEqual(2, event.refs.len);
            try testing.expectEqualStrings("profile.key", event.refs[0].?);
            try testing.expectEqualStrings("", event.refs[1].?);
            return .{};
        }
        try testing.expectEqualStrings("property.get", event.id);
        try testing.expectEqual(1, event.refs.len);
        const name = event.refs[0].?;
        if (std.mem.eql(u8, name, "missing")) return .{ .status = 404, .value = "not a value" };
        if (std.mem.eql(u8, name, "unsafe")) return .{ .status = 200, .value = "a\r\nID: second" };
        try testing.expectEqualStrings("profile.key", name);
        return .{ .status = 200, .value = try a.dupe(u8, "plain \\s[7]"), .script = "wrong" };
    }
};

test "runtime properties expand from the live local clock, scopes and package aliases" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Properties = .{};
    defer p.deinit(testing.allocator);
    var player = Player.init(testing.allocator, 7, 10);
    defer player.deinit();
    try player.setSurface(1, -1);
    const v = try p.variables(testing.io, a, sample, .{ .x = 1280, .y = 720 }, "U", .{ .player = &player });
    try testing.expect(v.year >= 1970 and v.month >= 1 and v.month <= 12 and v.day >= 1 and v.day <= 31);
    try testing.expect(v.hour < 24 and v.minute < 60 and v.second <= 60);
    try testing.expect(v.elapsed_ms > 0);
    const script = "%username:%selfname:%selfname2:%keroname %screenwidth×%screenheight " ++
        "%property[currentghost.name]/%property[ghostlist.current.index]/%property[ghostlist.index(0).name] " ++
        "%property[currentghost.shelllist.current.name]:%property[currentghost.shelllist(夜).index] " ++
        "%property[activeghostlist.current.balloon.name]:%property[balloonlist.index(0).path] " ++
        "%property[ghostlist(A).scope(0).surface.num],%property[currentghost.scope(1).surface.num]";
    try testing.expectEqualStrings("U:A:Ace:B 1280×720 Pair/1/Other 昼:1 Blue:/b 7,-1", try @import("../sakura/translate.zig").expand(a, script, v));
}

test "Wayland scope rectangles use the local work area on a secondary output without a known panel edge" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Properties = .{ .windows = &.{.{
        .scope = 0,
        .rect = .{ .x = -240, .y = -108, .w = 200, .h = 300 },
        .relative_to = .{ .x = -1920, .y = -120, .w = 1920, .h = 1080 },
    }} };
    defer p.deinit(testing.allocator);
    var player = Player.init(testing.allocator, 0, 10);
    defer player.deinit();
    const vars = try p.variables(testing.io, a, sample, .{ .x = 1280, .y = 720 }, "U", .{ .player = &player });
    const script = "%property[currentghost.scope(0).rect]";
    try testing.expectEqualStrings("1680,12,1880,312", try @import("../sakura/translate.zig").expand(a, script, vars));
}

test "Wine properties round-trip package selectors without rewriting names, metadata URLs or history identities" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Properties = .{};
    defer p.deinit(gpa);
    var player = Player.init(gpa, 7, null);
    defer player.deinit();
    var info = sample;
    info.installed = &.{ sample.installed[0], .{ .name = "Pair", .path = "/g", .metadata = &.{
        .icon = "/g/ghost/master/face.ico",
        .thumbnail = "/g/preview.png",
        .homeurl = "https://example.org/g/",
        .craftmanw = "/artist",
    } } };
    info.balloons = &.{.{ .name = "Blue", .path = "/b", .metadata = &.{
        .recommended_ghost_path = "relative/ghost,/g,/h/",
        .recommended_ghost = "/g,/h",
    } }};
    info.plugins = &.{.{ .name = "\\literal", .path = "/p", .plugin_id = "reader" }};
    info.headlines = &.{.{ .name = "News", .path = "/n" }};
    try p.activity.boot(gpa, info.installed[1], info.balloons[0], false, 1000);
    const live: View = .{ .player = &player, .wine_shiori = true };
    const v = try p.variables(testing.io, a, info, .{}, "User", live);
    var peer: Peer = .{};
    const got = (try p.command(gpa, a, .{ .kind = .get_property, .args = &.{
        "get",                                    "property",                                             "OnRead",                              "currentghost.path",                "ghostlist(Z:\\g\\).icon",
        "activeghostlist(\\h\\).path",            "ghostlist(z:/g/).shelllist(Z:\\g\\shell\\day\\).name", "currentghost.shelllist.current.path", "balloonlist(Z:\\b\\).name",        "currentghost.balloon.path",
        "history.ghost(Z:\\g\\).thumbnail",       "history.balloon(\\b).path",                            "currentghost.homeurl",                "history.ghost.index(0).craftmanw", "balloonlist(Blue).recommended.ghost.path",
        "currentghost.balloon.recommended.ghost", "pluginlist(\\literal).path",                           "pluginlist(Z:\\p).id",                "headlinelist(Z:\\n\\).path",
    } }, v, peer.dispatcher())).?;
    for (got.refs, [_]Bytes{
        "Z:\\g\\",             "Z:\\g\\ghost\\master\\face.ico", "Z:\\h\\",
        "昼",
        "Z:\\g\\shell\\day\\", "Blue",                           "Z:\\b\\",
        "Z:\\g\\preview.png",  "Z:\\b\\",                        "https://example.org/g/",
        "/artist",             "relative/ghost,Z:\\g\\,Z:\\h\\", "/g,/h",
        "Z:\\p\\",             "reader",                         "Z:\\n\\",
    }) |value, expected| try testing.expectEqualStrings(expected, value orelse return error.MissingValue);
    const geometry_key: t.Control = .{ .kind = .get_property, .args = &.{ "get", "property", "OnRect", "ghostlist(Z:\\g\\).scope(0).rect" } };
    try testing.expect(Properties.needsGeometry(geometry_key, info, live, 1, testing.io, gpa));
    const native = try p.variables(testing.io, a, info, .{}, "", .{ .player = &player });
    const external = try p.variables(testing.io, a, info, .{}, "", .{ .player = &player, .wine_shiori = true, .external = true });
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("/g/preview.png", (try expandValue(a, native, "history.ghost(/g).thumbnail", &buf)).?);
    try testing.expect(try expandValue(a, native, "ghostlist(Z:\\g\\).name", &buf) == null);
    for ([_]Bytes{ "currentghost.path", "history.ghost(/g).icon", "balloonlist(Blue).recommended.ghost.path", "ghostlist(Z:\\g\\).name" }) |key|
        try testing.expect(try expandValue(a, external, key, &buf) == null);
}

test "Wine package selectors use the configured drive mapping only for path matches" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "prefix/dosdevices");
    try tmp.dir.createDirPath(io, "drive/blue");
    try tmp.dir.symLink(io, "../../drive", "prefix/dosdevices/d:", .{ .is_directory = true });
    var info = sample;
    info.balloons = &.{.{ .name = "Cloud", .path = try tmp.dir.realPathFileAlloc(io, "drive/blue", a) }};
    var player = Player.init(testing.allocator, 7, null);
    defer player.deinit();
    var p: Properties = .{};
    defer p.deinit(testing.allocator);
    const v = try p.variables(io, a, info, .{}, "", .{ .player = &player, .wine_shiori = true, .wine_prefix = try tmp.dir.realPathFileAlloc(io, "prefix", a) });
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("Cloud", (try expandValue(a, v, "balloonlist(D:\\blue\\).name", &buf)).?);
    try testing.expect(try expandValue(a, v, "balloonlist(E:\\blue\\).name", &buf) == null);
}

test "system samples give script and callback the same averaged loads and physical MiB" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Properties = .{ .system = .{} };
    defer p.deinit(testing.allocator);
    var peer: Peer = .{};
    const monitor = &p.system.?;
    monitor.machine.cpu_name.set("Model A");
    monitor.machine.clock = 3100;
    monitor.sample(.{ .ticks = .{ .total = 900, .idle = 200 } });
    var player = Player.init(testing.allocator, 0, 10);
    defer player.deinit();
    const v = try p.variables(testing.io, a, sample, .{}, "", .{ .player = &player });
    const get: t.Control = .{ .kind = .get_property, .args = &.{
        "get", "property", "OnRead", "system.cpu.load", "system.memory.phyt", "system.memory.phya", "system.memory.load", "system.cpu.clock", "system.os.parenttype", "system.cpu.unknown",
    } };
    const first = (try p.command(testing.allocator, a, get, v, peer.dispatcher())).?;
    for (first.refs[0..4]) |value| try testing.expectEqualStrings("", value.?);
    try testing.expectEqual(null, first.refs[6]);
    monitor.sample(.{ .ticks = .{ .total = 1000, .idle = 210 }, .memory = .{ .total_kb = 8192, .available_kb = 2048 } });
    monitor.sample(.{ .ticks = .{ .total = 1100, .idle = 270 }, .memory = .{ .total_kb = 8192, .available_kb = 6144 } });
    const current = try p.variables(testing.io, a, sample, .{}, "", .{ .player = &player });
    const result = (try p.command(testing.allocator, a, get, current, peer.dispatcher())).?;
    for (result.refs[0..6], [_]Bytes{ "65", "8", "6", "50", "3100", "" }) |value, expected| try testing.expectEqualStrings(expected, value.?);
    try testing.expectEqualStrings("YASSP " ++ @import("release").version ++ " Model A 65/50", try @import("../sakura/translate.zig").expand(a, "%property[baseware.name] %property[baseware.version] %property[system.cpu.name] %property[system.cpu.load]/%property[system.memory.load]", current));
    try testing.expectEqual(0, peer.calls);
}

test "profile activity survives close, reload and overlapping Ghosts without mixing rank and recent order" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const alpha: t.Pack = .{ .name = "Alpha", .sakura = "A", .kero = "B", .path = try std.fs.path.join(a, &.{ base, "a" }) };
    const beta: t.Pack = .{ .name = "Beta", .sakura = "C", .path = try std.fs.path.join(a, &.{ base, "b" }) };
    const cloud: t.Pack = .{ .name = "Cloud", .path = try std.fs.path.join(a, &.{ base, "cloud" }) };
    const sky: t.Pack = .{ .name = "Sky", .path = try std.fs.path.join(a, &.{ base, "sky" }) };
    var p: Properties = .{};
    defer p.deinit(gpa);
    const expand = @import("../sakura/translate.zig").expand;
    var player = Player.init(gpa, 0, 10);
    defer player.deinit();
    const empty = try p.variables(io, a, sample, .{}, "", .{ .player = &player });
    try testing.expectEqualStrings("0,0,0,0", try expand(a, "%property[history.ghost.count],%property[history.balloon.count],%property[history.plugin.count],%property[history.headline.count]", empty));
    var peer: Peer = .{};
    const missing = (try p.command(gpa, a, .{ .kind = .get_property, .args = &.{ "get", "property", "OnResult", "rateofuselist.index(0).percent", "history.ghost(Pair).name" } }, empty, peer.dispatcher())).?;
    try testing.expect(missing.refs[0] == null and missing.refs[1] == null);

    var log: history.Store = .{};
    defer log.deinit(gpa);
    try log.boot(gpa, alpha, cloud, false, 1000);
    log.stop(alpha.path, 111_000);
    try log.boot(gpa, alpha, cloud, true, 121_000);
    try log.boot(gpa, beta, sky, false, 126_000);
    log.stop(beta.path, 186_000);
    log.stop(alpha.path, 191_000);
    log.stop(beta.path, 221_000);
    _ = try log.use(gpa, .plugin, .{ .pack = sky, .id = "cloud.reader" });
    _ = try log.use(gpa, .headline, .{ .pack = cloud });
    try log.move(gpa, beta.path, try std.fs.path.join(a, &.{ base, "moved" }));
    try log.save(io, a, base);
    try p.activity.load(io, gpa, a, base, &.{});
    const v = try p.variables(io, a, sample, .{}, "", .{ .player = &player });
    const query = try std.fmt.allocPrint(a, "%property[history.ghost.index(0).name],%property[history.ghost(Beta).index],%property[history.ghost.count]," ++
        "%property[history.balloon.index(0).name],%property[history.balloon({s}).index],%property[history.plugin(cloud.reader).name]," ++
        "%property[history.headline(Cloud).index],%property[rateofuselist.index(0).name],%property[rateofuselist(Alpha).sakuraname]," ++
        "%property[rateofuselist.index(0).keroname],%property[rateofuselist(Alpha).boottime],%property[rateofuselist.index(0).bootminute]," ++
        "%property[rateofuselist(Alpha).percent],%property[rateofuselist.index(1).percent]", .{sky.path});
    try testing.expectEqualStrings("Beta,0,2,Sky,0,Sky,0,Alpha,A,B,1,3,75.00,25.00", try expand(a, query, v));
    const got = (try p.command(gpa, a, .{ .kind = .get_property, .args = &.{ "get", "property", "OnResult", "history.ghost(Beta).path", "rateofuselist.index(2).name", "history.plugin.index(-1).name" } }, v, peer.dispatcher())).?;
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ base, "moved" }), got.refs[0].?);
    try testing.expect(got.refs[1] == null and got.refs[2] == null);

    var info = sample;
    var plugin = sky;
    plugin.plugin_id = "cloud.reader";
    plugin.metadata = &.{ .craftmanw = "Cloud Works" };
    info.plugins = &.{plugin};
    const original = try p.variables(io, a, info, .{}, "", .{ .player = &player });
    try testing.expectEqualStrings("Cloud Works", try expand(a, "%property[history.plugin(cloud.reader).craftmanw]", original));
    plugin.plugin_id = "different.reader";
    plugin.metadata = &.{ .craftmanw = "Another Author" };
    info.plugins = &.{plugin};
    const replaced = try p.variables(io, a, info, .{}, "", .{ .player = &player });
    const old = (try p.command(gpa, a, .{ .kind = .get_property, .args = &.{
        "get", "property", "OnResult", "history.plugin(cloud.reader).craftmanw", "history.plugin.index(0).id", "pluginlist(different.reader).craftmanw",
    } }, replaced, peer.dispatcher())).?;
    try testing.expect(old.refs[0] == null);
    try testing.expectEqualStrings("cloud.reader", old.refs[1].?);
    try testing.expectEqualStrings("Another Author", old.refs[2].?);
}

test "runtime Balloon properties follow the selected sidecar and live DPI without scaling counts or exposing peer metrics" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "name,Day\n" });
    try tmp.dir.createDirPath(io, "paper");
    try tmp.dir.writeFile(io, .{ .sub_path = "paper/descript.txt", .data =
        \\charset,UTF-8
        \\dpi,144
        \\validrect.left,8
        \\validrect.top,4
        \\validrect.right,-10
        \\validrect.bottom,-6
        \\origin.x,88
        \\origin.y,20
        \\font.height,14
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "paper/balloons1s.txt",
        .data = "charset,Shift_JIS\n// \x95\x5c\nvertical,1\ndpi,96\nfont.height,\\s[2]\nfont.name,missing.ttf\n",
    });
    for ([_]Bytes{ "paper/balloons0.png", "paper/balloons1.png" }, [_]u32{ 3072, 130 }) |path, width| {
        const bg = try @import("../surface/model.zig").Bitmap.init(a, width, 90);
        @memset(bg.pixels, .{ .r = 255, .g = 255, .b = 255, .a = 255 });
        try tmp.dir.writeFile(io, .{ .sub_path = path, .data = try @import("../surface/image.zig").encode(a, bg) });
    }
    var info = sample;
    info.shell.path = try tmp.dir.realPathFileAlloc(io, ".", a);
    info.balloon.path = try tmp.dir.realPathFileAlloc(io, "paper", a);
    const g: @import("../ghost.zig").Ghost = .{ .root = info.root, .name = info.name, .sakura = info.sakura, .kero = info.kero, .dll = "", .shell = info.shell.path, .default_surface = 0, .charset = "UTF-8", .alpha = null };
    var bridge: @import("../relay.zig").Bridge = .{
        .io = io,
        .gpa = gpa,
        .jobs = .empty,
        .config = .{ .base = info.shell.path, .identity = info, .headless = true, .trace = false },
    };
    defer bridge.deinit();
    var stage = try @import("../stage.zig").Stage.init(&bridge, &g);
    defer stage.deinit();
    stage.display.balloon_scale = 150;
    bridge.balloon_views[0].store(.{ .side = .right }, .monotonic);
    bridge.display_dpi.store(192, .monotonic);
    try stage.start("A", false, 0);
    _ = try stage.player.step(100);
    var p: Properties = .{ .balloon_stage = &stage };
    defer p.deinit(gpa);
    const v = try p.variables(io, a, stage.info, .{}, "", .{ .player = &stage.player });
    const prefix = "currentghost.balloon.scope(0).";
    var buf: [32]u8 = undefined;
    // 150% × 192/144 = 200%. Columns progress from x=88 towards x=8.
    inline for ([_]Bytes{
        "vertical",   "scaling",            "count",       "num",                 "lines",     "lines.initial", "char_width",
        "validwidth", "validwidth.initial", "validheight", "validheight.initial", "basepos.x", "basepos.y",
    }, [_]Bytes{
        "1",   "200,200", "2",   "1",   "7",   "5",  "14",
        "224", "160",     "160", "128", "176", "40",
    }) |metric, want| {
        try testing.expectEqualStrings(want, try expandValue(a, v, prefix ++ metric, &buf) orelse return error.MissingMetric);
    }
    try testing.expect(try expandValue(a, v, "activeghostlist(C).balloon.scope(0).scaling", &buf) == null);
    try testing.expect(try expandValue(a, v, "ghostlist(Other).balloon.scope(0).vertical", &buf) == null);
    bridge.display_dpi.store(0, .monotonic);
    try testing.expectEqualStrings("100,100", (try expandValue(a, v, prefix ++ "scaling", &buf)).?);
    try testing.expectEqualStrings("7", (try expandValue(a, v, prefix ++ "char_width", &buf)).?);
    bridge.balloon_views[0].store(.{ .side = .left }, .monotonic);
    bridge.display_dpi.store(144, .monotonic);
    // The other image's width limits the effective zoom to 4096/3072.
    try testing.expectEqualStrings("133,133", (try expandValue(a, v, prefix ++ "scaling", &buf)).?);
    try testing.expectEqualStrings("0", (try expandValue(a, v, prefix ++ "vertical", &buf)).?);
    try testing.expectEqualStrings("4", (try expandValue(a, v, prefix ++ "lines.initial", &buf)).?);
}

test "runtime properties preserve sparse get slots and delegate only local named extensions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Properties = .{};
    defer p.deinit(testing.allocator);
    var peer: Peer = .{};
    var player = Player.init(testing.allocator, 0, 10);
    defer player.deinit();
    const v = try p.variables(testing.io, a, sample, .{}, "", .{ .player = &player });
    const result = (try p.command(testing.allocator, a, .{ .kind = .get_property, .args = &.{
        "get",                                  "property",                           "OnResult",                "currentghost.keroname", "",                      "unknown",                 "activeghostlist(Pair).ext.profile.key",
        "activeghostlist.index(0).ext.missing", "activeghostlist(C).ext.profile.key", "currentghost.ext.unsafe", "system.year",           "activeghostlist.count", "ghostlist.index(8).name",
    } }, v, peer.dispatcher())).?;
    try testing.expectEqualStrings("OnResult", result.id);
    try testing.expectEqual(10, result.refs.len);
    try testing.expectEqualStrings("B", result.refs[0].?);
    for ([_]usize{ 1, 2, 4, 5, 6, 9 }) |i| try testing.expectEqual(null, result.refs[i]);
    try testing.expectEqualStrings("plain \\s[7]", result.refs[3].?);
    try testing.expectEqual(v.year, try std.fmt.parseInt(u16, result.refs[7].?, 10));
    try testing.expectEqualStrings("2", result.refs[8].?);
    try testing.expectEqual(null, try p.command(testing.allocator, a, .{ .kind = .set_property, .args = &.{ "set", "property", "activeghostlist(A).ext.profile.key", "" } }, v, peer.dispatcher()));
    try testing.expectEqual(4, peer.calls);
}

test "runtime properties survive program replacement during extension dispatch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Properties = .{};
    defer p.deinit(testing.allocator);

    // Reuse the program's buffers synchronously, as a ValueNotify raise can
    // do. Overwriting instead of freeing makes the regression deterministic.
    const Program = struct {
        callback: [6]u8 = "OnRead".*,
        key: [23]u8 = "currentghost.ext.second".*,
        user: [3]u8 = "Bob".*,
        args: [7]Bytes = undefined,

        fn dispatch(ptr: *anyopaque, scratch: Allocator, ev: t.Event) !t.Answer {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            const name = ev.refs[0].?;
            if (is(name, "first")) {
                @memset(&self.args, "replacement");
                @memset(&self.callback, 'x');
                @memset(&self.key, 'x');
                @memset(&self.user, 'x');
            }
            return .{ .status = 200, .value = try scratch.dupe(u8, name) };
        }
    };
    var program: Program = .{};
    program.args = .{ "get", "property", &program.callback, "currentghost.username", "currentghost.ext.first", &program.key, "currentghost.name" };
    var player = Player.init(testing.allocator, 0, 10);
    defer player.deinit();
    const v = try p.variables(testing.io, a, sample, .{}, &program.user, .{ .player = &player });
    const result = (try p.command(testing.allocator, a, .{ .kind = .get_property, .args = &program.args }, v, .{
        .context = &program,
        .call = Program.dispatch,
    })).?;
    try testing.expectEqualStrings("OnRead", result.id);
    for ([_]Bytes{ "Bob", "first", "second", "Pair" }, result.refs) |want, actual| {
        try testing.expectEqualStrings(want, actual orelse return error.MissingReference);
    }
}

test "runtime properties isolate mutable shell and dress menus and ignore read-only sets" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Properties = .{};
    defer p.deinit(testing.allocator);
    var peer: Peer = .{};
    var player = Player.init(testing.allocator, 0, 10);
    defer player.deinit();
    const v = try p.variables(testing.io, a, sample, .{}, "U", .{ .player = &player });
    for ([_][]const Bytes{
        &.{ "set", "property", "currentghost.shelllist(夜).menu", "hidden" },
        &.{ "set", "property", "currentghost.sakura.bind.menu", "hidden" },
        &.{ "set", "property", "currentghost.username", "wrong" },
        &.{ "set", "property", "currentghost.shelllist.index(1).menu", "invalid" },
    }) |args| _ = try p.command(testing.allocator, a, .{ .kind = .set_property, .args = args }, v, peer.dispatcher());
    try testing.expect(!p.shellVisible(sample.shells[1]) and p.shellVisible(sample.shell));
    try testing.expect(p.dressMode(sample.shell, 0, &.{}) == .hidden and p.dressMode(sample.shell, 1, &.{}) == .none);
    const v2 = try p.variables(testing.io, a, sample, .{}, "U", .{ .player = &player });
    const result = (try p.command(testing.allocator, a, .{ .kind = .get_property, .args = &.{ "get", "property", "OnRead", "currentghost.shelllist.index(1).menu", "currentghost.username" } }, v2, peer.dispatcher())).?;
    try testing.expectEqualStrings("hidden", result.refs[0].?);
    try testing.expectEqualStrings("U", result.refs[1].?);
    try testing.expect(result.confine_reply and !result.confidential);
    _ = try p.command(testing.allocator, a, .{ .kind = .set_property, .args = &.{ "set", "property", "currentghost.shelllist(夜).menu", "" } }, v2, peer.dispatcher());
    try testing.expect(p.shellVisible(sample.shells[1]));
    try testing.expectEqual(.none, p.dressMode(sample.shells[1], 0, &.{}));
    try testing.expectEqual(0, peer.calls);
}

test "runtime properties match a missing root only to a unique installed identity" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Properties = .{};
    defer p.deinit(testing.allocator);
    var peer: Peer = .{};
    var info = sample;
    info.root = "";
    const get: t.Control = .{ .kind = .get_property, .args = &.{
        "get", "property", "OnIdentity", "currentghost.path", "ghostlist.index(1).scope(0).surface.num",
    } };
    var player = Player.init(testing.allocator, 3, null);
    defer player.deinit();
    const v = try p.variables(testing.io, a, info, .{}, "", .{ .player = &player });
    const found = (try p.command(testing.allocator, a, get, v, peer.dispatcher())).?;
    try testing.expectEqualStrings("/g", found.refs[0] orelse return error.MissingPath);
    try testing.expectEqualStrings("3", found.refs[1] orelse return error.MissingSurface);
    info.installed = &.{ sample.installed[1], .{ .name = "Pair", .sakura = "A", .kero = "B", .path = "/copy" } };
    const ambiguous = try p.variables(testing.io, a, info, .{}, "", .{ .player = &player });
    const unresolved = (try p.command(testing.allocator, a, get, ambiguous, peer.dispatcher())).?;
    try testing.expectEqual(null, unresolved.refs[0]);
    try testing.expectEqual(null, unresolved.refs[1]);
}

test "pinned Ghost art survives a newly installed master at the same package path" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var p: Properties = .{};
    defer p.deinit(testing.allocator);
    var player = Player.init(testing.allocator, 0, null);
    defer player.deinit();
    var info = sample;
    info.root = "/one";
    info.ghost_dir = "ghost/old";
    info.metadata = &.{ .icon = "old.ico", .thumbnail = "old.png" };
    info.installed = &.{
        .{ .name = "New", .path = "/one", .ghost_dir = "ghost/master", .metadata = &.{ .icon = "new.ico", .thumbnail = "new.png" } },
        .{ .name = "Other", .path = "/two", .ghost_dir = "ghost/master", .metadata = &.{ .icon = "other.ico" } },
    };
    info.active = &.{.{ .name = "Peer", .sakura = "Peer", .path = "/two", .ghost_dir = "ghost/night", .metadata = &.{ .icon = "night.ico" } }};
    const vars = try p.variables(testing.io, a, info, .{}, "", .{ .player = &player });
    const result = try @import("../sakura/translate.zig").expand(a, "%property[currentghost.icon]/%property[ghostlist.current.thumbnail]/%property[activeghostlist.index(1).icon]", vars);
    try testing.expectEqualStrings("old.ico/old.png/night.ico", result);
}

test "runtime properties round trip actual package descriptors and keep identical names isolated" {
    const library = @import("../library.zig");
    const relay = @import("../relay.zig");
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    for ([_]struct { Bytes, Bytes }{
        .{ "ghost/a/ghost/master", "name,Pair\nsakura.name,A\ncraftman,First\nicon,../outside.ico\n" },
        .{ "ghost/b/ghost/master", "name,Pair\nsakura.name,A\ncraftman,Other\ncraftmanw,Second\ncraftmanurl,https://author/\nhomeurl,https://update/\nicon,face.ico\n" },
        .{ "ghost/b/shell/day", "name,Same\nmenu,hidden\ncraftman,Sun\n" },
        .{ "ghost/b/shell/night", "name,Same\ncraftmanw,Moon\n" },
        .{ "balloon/b", "name,Blue\ncraftmanw,Cloud\n" },
    }) |pair| {
        try tmp.dir.createDirPath(io, pair[0]);
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ pair[0], "descript.txt" }), .data = pair[1] });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/b/face.ico", .data = "wrong icon" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/b/thumbnail.png", .data = "wrong thumbnail" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/b/ghost/master/face.ico", .data = "icon" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/b/ghost/master/Thumbnail.PNG", .data = "thumbnail" });
    const ghosts = try library.list(io, a, root, .ghost);
    const shells = try library.list(io, a, ghosts[1].path, .shell);
    const balloons = try library.list(io, a, root, .balloon);
    var info = sample;
    info.installed = ghosts;
    info.root = ghosts[1].path;
    info.shells = shells;
    info.shell = shells[1];
    info.balloons = balloons;
    info.balloon = balloons[0];
    info.others = &.{"A\x015\x0110"};
    info.active = &.{.{ .path = ghosts[0].path, .name = "Pair", .sakura = "A", .username = "Peer" }};
    info.updates = &.{.{ .path = ghosts[1].path, .status = .updated, .time = 1700000001 }};
    var p: Properties = .{};
    defer p.deinit(testing.allocator);
    var player = Player.init(testing.allocator, 7, null);
    defer player.deinit();
    var peer: Peer = .{};
    const v = try p.variables(io, a, try relay.decode(t.Identity, a, try relay.encode(a, info)), .{}, "Local", .{ .player = &player, .extensions = peer.dispatcher() });
    try p.activity.boot(testing.allocator, ghosts[1], balloons[0], false, 1000);
    const expand = @import("../sakura/translate.zig").expand;
    const recent = "%property[history.ghost.index(0).craftmanw]/%property[history.ghost.index(0).update_result]/%property[history.balloon(Blue).craftmanw]";
    try testing.expectEqualStrings("Second/updated/Cloud", try expand(a, recent, v));
    const external = try p.variables(io, a, info, .{}, "Local", .{ .player = &player, .external = true });
    const hidden = "%property[history.ghost.index(0).path]/%property[history.balloon(Blue).path]/%property[history.ghost.index(0).icon]";
    try testing.expectEqualStrings("//", try expand(a, hidden, external));
    const key = try std.fmt.allocPrint(a, "ghostlist({s}).craftmanw", .{ghosts[1].path});
    const result = (try p.command(testing.allocator, a, .{ .kind = .get_property, .args = &.{
        "get",                                "property",                    "OnMeta",                  "currentghost.craftmanw", key,                            "ghostlist.index(1).craftmanw",             "ghostlist.current.craftmanurl",  "activeghostlist.current.homeurl",
        "activeghostlist.index(1).craftmanw", "ghostlist.index(0).username", "ghostlist.index(0).icon", "currentghost.icon",      "ghostlist.index(1).thumbnail", "currentghost.shelllist.current.craftmanw", "currentghost.balloon.craftmanw", "balloonlist(Blue).index",
        "currentghost.update_result",         "currentghost.update_time",
    } }, v, peer.dispatcher())).?;
    try testing.expect(result.confidential);
    for ([_]?Bytes{ "Second", "Second", "Second", "https://author/", "https://update/", "First", "Peer", null, try std.fs.path.join(a, &.{ ghosts[1].path, "ghost", "master", "face.ico" }), try std.fs.path.join(a, &.{ ghosts[1].path, "ghost", "master", "Thumbnail.PNG" }), "Moon", "Cloud", "0", "updated", "1700000001" }, result.refs) |expected, actual| {
        if (expected) |want| {
            const value = actual orelse return error.MissingValue;
            if (std.fs.path.isAbsolute(want)) {
                try testing.expect(library.samePath(want, value));
            } else try testing.expectEqualStrings(want, value);
        } else try testing.expectEqual(null, actual);
    }
    for ([_]Bytes{ "activeghostlist.index(1).ext.profile.key", "ghostlist.index(0).ext.profile.key", "ghostlist(Pair).ext.profile.key", "currentghost.shelllist(Same).menu", "currentghost.shelllist.current.menu" }) |field|
        _ = try p.command(testing.allocator, a, .{ .kind = .set_property, .args = &.{ "set", "property", field, "hidden" } }, v, peer.dispatcher());
    _ = try p.command(testing.allocator, a, .{ .kind = .set_property, .args = &.{ "set", "property", "currentghost.shelllist(day).menu", "" } }, v, peer.dispatcher());
    try testing.expect(p.shellVisible(shells[0]) and !p.shellVisible(shells[1]));
    try testing.expectEqual(0, peer.calls);
    try testing.expectEqualStrings("Cloud/plain \\\\s[7]", try @import("../sakura/translate.zig").expand(a, "%property[balloonlist.index(0).craftmanw]/%property[currentghost.ext.profile.key]", v));
    try testing.expectEqual(1, peer.calls);
}

test "Balloon identity selectors do not let an ID shadow a package folder or title" {
    const packs = [_]t.Pack{
        .{ .name = "Unrelated", .folder = "other", .path = "/other", .metadata = &.{ .balloon = true, .id = "Blue" } },
        .{ .name = "Blue Sky", .folder = "Blue", .path = "/Blue", .metadata = &.{ .balloon = true, .id = "Sky42" } },
        .{ .name = "Cloud", .folder = "clouds", .path = "/clouds", .metadata = &.{ .balloon = true, .id = "Spare" } },
        .{ .name = "Mist", .folder = "mist", .path = "/mist", .metadata = &.{ .balloon = true, .id = "Cloud" } },
        .{ .name = "Twin", .folder = "first", .path = "/first" },
        .{ .name = "Twin", .folder = "second", .path = "/second" },
    };
    var info = sample;
    info.balloons = &packs;
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Properties = .{};
    defer p.deinit(testing.allocator);
    var player = Player.init(testing.allocator, 0, null);
    defer player.deinit();
    const vars = try p.variables(testing.io, a, info, .{}, "", .{ .player = &player });
    var buf: [32]u8 = undefined;
    for ([_]struct { Bytes, Bytes }{
        .{ "Blue", "Blue Sky" }, .{ "blue", "Blue Sky" }, .{ "Cloud", "Cloud" }, .{ "Sky42", "Blue Sky" },
    }) |pair| {
        const pack = @import("../library.zig").match(&packs, pair[0]) orelse return error.MissingBalloon;
        try testing.expectEqualStrings(pair[1], pack.name);
        const key = try a.print("balloonlist({s}).name", .{pair[0]});
        try testing.expectEqualStrings(pair[1], try expandValue(a, vars, key, &buf) orelse return error.MissingValue);
    }
    try testing.expect(try expandValue(a, vars, "balloonlist(Twin).path", &buf) == null);
}

test "Balloon identity properties follow catalog metadata across installed, live and history selectors" {
    const library = @import("../library.zig");
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "balloon/a");
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/a/descript.txt", .data =
        \\name,Blue
        \\type,balloon
        \\id,Blue42
        \\craftman,Creator
        \\craftmanw,Blue Studio
        \\craftmanurl,https://studio.example/
        \\homeurl,https://update.example/
        \\metainfo,https://meta.example/blue/
        \\githubrepo,https://github.com/Taromati2/Taromati2
        \\uuid_base,alpha
        \\recommended.ghost,One
        \\recommended.ghost,Two,Three
        \\recommended.ghost.path,ghost/1
        \\recommended.ghost.path,ghost/2
    });
    try tmp.dir.createDirPath(io, "balloon/b");
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/b/descript.txt", .data = "name,Cloud\ngithubrepo,https://github.com/Taromati2/Taromati2\n" });
    // Same UUID as Blue, but a different name and a more recent use.
    try tmp.dir.createDirPath(io, "balloon/c");
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/c/descript.txt", .data = "name,Copy\nmetainfo,https://meta.example/blue/\nuuid_base,alpha\n" });
    var info = sample;
    info.balloons = try library.list(io, a, base, .balloon);
    info.balloon = info.balloons[0];
    var p: Properties = .{};
    defer p.deinit(gpa);
    _ = try p.activity.use(gpa, .balloon, .{ .pack = info.balloons[0] });
    _ = try p.activity.use(gpa, .balloon, .{ .pack = info.balloons[2] });
    _ = try p.activity.use(gpa, .balloon, .{ .pack = info.balloons[1] });
    var player = Player.init(gpa, 0, null);
    defer player.deinit();
    const v = try p.variables(io, a, info, .{}, "", .{ .player = &player });
    var peer: Peer = .{};
    const result = (try p.command(gpa, a, .{ .kind = .get_property, .args = &.{
        "get",                                             "property",                                    "OnBalloon",                                        "currentghost.balloon.uuid",                 "balloonlist(Blue42).name",
        "history.balloon(8mc3ONt0xLsHOW9H63VrAw==).index", "balloonlist(8mc3ONt0xLsHOW9H63VrAw==).index", "history.balloon.index(2).uuid_base",               "balloonlist.index(0).metainfo",             "currentghost.balloon.githubrepo",
        "history.balloon(Blue).recommended.ghost.name",    "balloonlist(Blue).recommended.ghost",         "ghostlist.current.balloon.recommended.ghost.path", "activeghostlist.current.balloon.craftmanw", "history.balloon(Blue).craftmanurl",
        "currentghost.balloon.homeurl",                    "history.balloon.index(0).uuid",               "balloonlist(Cloud).metainfo",                      "history.balloon(Cloud).recommended.ghost",
    } }, v, peer.dispatcher())).?;
    const expected = [_]Bytes{
        "8mc3ONt0xLsHOW9H63VrAw==",               "Blue",                     "2",             "0",               "alpha",       "https://meta.example/blue/",
        "https://github.com/Taromati2/Taromati2", "One,Two,Three",            "One,Two,Three", "ghost/1,ghost/2", "Blue Studio", "https://studio.example/",
        "https://update.example/",                "R5dVNluBvKjtQqjP0dAuoA==",
    };
    for (expected, result.refs[0..expected.len]) |want, got| try testing.expectEqualStrings(want, got orelse return error.MissingValue);
    for (result.refs[expected.len..]) |got| try testing.expect(got == null);
    const external = try p.variables(io, a, info, .{}, "", .{ .player = &player, .external = true });
    var buf: [32]u8 = undefined;
    for ([_]Bytes{ "currentghost.balloon.recommended.ghost.path", "history.balloon(Blue).recommended.ghost.path", "balloonlist(Blue42).path" }) |field|
        try testing.expect(try expandValue(a, external, field, &buf) == null);
}

test "install_time follows package identity, not history order or update times, and stays local" {
    const io = testing.io;
    const gpa = testing.allocator;
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const stamp = 1_709_164_807; // 2024-02-29 00:00:07 UTC
    const blue: t.Pack = .{ .name = "Blue", .path = try std.fs.path.join(a, &.{ root, "blue" }), .metadata = &.{ .balloon = true, .install_time = stamp } };
    const other: t.Pack = .{ .name = "Other", .path = try std.fs.path.join(a, &.{ root, "other" }) };
    var info = sample;
    info.balloon = .{ .name = blue.name, .path = blue.path };
    info.balloons = &.{ other, blue };
    info.updates = &.{.{ .path = blue.path, .status = .updated, .time = stamp + 500 }};
    var p: Properties = .{};
    defer p.deinit(gpa);
    _ = try p.activity.use(gpa, .balloon, .{ .pack = .{ .name = "Removed", .path = root } });
    _ = try p.activity.use(gpa, .balloon, .{ .pack = blue });
    var player = Player.init(gpa, 0, null);
    defer player.deinit();
    var private = false;
    const live = try p.variables(io, a, info, .{}, "", .{ .player = &player, .confidential = &private });
    const local = try calendar(stamp * std.time.ms_per_s);
    try testing.expectEqual(2024, local.year);
    try testing.expectEqual(7, local.second);
    const want = try a.print("2024,2,{d},{d},{d},7", .{ local.day, local.hour, local.minute });
    const keys = [_]Bytes{
        "currentghost.balloon.install_time",  "balloonlist(Blue).install_time",        "balloonlist.index(1).install_time",
        "history.balloon(Blue).install_time", "history.balloon.index(0).install_time",
    };
    var buf: [32]u8 = undefined;
    for (keys) |key| try testing.expectEqualStrings(want, try expandValue(a, live, key, &buf) orelse return error.MissingValue);
    try testing.expect(private);
    var peer: Peer = .{};
    const result = (try p.command(gpa, a, .{ .kind = .get_property, .args = &.{
        "get",                             "property",                         "OnInstallTime",                               "history.balloon.index(0).install_time", "history.balloon(Removed).install_time",
        "balloonlist(Other).install_time", "balloonlist(Absent).install_time", "currentghost.shelllist.current.install_time",
    } }, live, peer.dispatcher())).?;
    try testing.expect(result.confidential);
    try testing.expectEqualStrings(want, result.refs[0] orelse return error.MissingValue);
    for ([_]usize{ 1, 2, 4 }) |i| try testing.expectEqualStrings("0,0,0,0,0,0", result.refs[i] orelse return error.MissingValue);
    try testing.expectEqual(null, result.refs[3]);
    const external = try p.variables(io, a, info, .{}, "", .{ .player = &player, .external = true });
    for (keys) |key| try testing.expect(try expandValue(a, external, key, &buf) == null);
}

test "install_time comes from the Balloon directory, never a descriptor claim" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "balloon/a");
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/a/descript.txt", .data = "name,Blue\ninstall_time,1234\n" });
    const rows = try @import("../explorer/catalog.zig").list(io, a, base, .balloon, "");
    const inventory = try @import("../library.zig").inventory(io, a, base);
    const data = inventory.balloons[0].metadata.?;
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var stat: linux.Statx = undefined;
        if (linux.statx(tmp.dir.handle, "balloon/a", 0, .{ .BTIME = true }, &stat) != 0 or !stat.mask.BTIME) {
            try testing.expectEqual(null, data.install_time);
            return;
        }
    }
    try testing.expectEqual(rows[0].installed, data.install_time orelse return error.MissingTime);
}

test "runtime properties reject malformed controls and header injection before any dispatch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Properties = .{};
    defer p.deinit(testing.allocator);
    var peer: Peer = .{};
    var player = Player.init(testing.allocator, 0, 10);
    defer player.deinit();
    const v = try p.variables(testing.io, a, sample, .{}, "U\r\nID: bad", .{ .player = &player });
    for ([_][]const Bytes{
        &.{ "get", "property", "OnRead" },
        &.{ "get", "property", "", "currentghost.name" },
        &.{ "get", "property", "OnRead\nID: second", "currentghost.ext.profile.key" },
        &.{ "get", "other", "OnRead", "currentghost.ext.profile.key" },
        &.{ "get", "property", "OnRead", "currentghost.ext.profile.key", "bad\x00" },
        &.{ "set", "property", "currentghost.ext.profile.key", "bad\r" },
        &.{ "set", "property", "currentghost.ext.profile.key", "a", "b" },
    }) |args| {
        const c: t.Control = .{ .kind = if (args[0][0] == 's') .set_property else .get_property, .args = args };
        try testing.expectEqual(null, try p.command(testing.allocator, a, c, v, peer.dispatcher()));
    }
    const result = (try p.command(testing.allocator, a, .{ .kind = .get_property, .args = &.{ "get", "property", "OnRead", "currentghost.username" } }, v, peer.dispatcher())).?;
    try testing.expectEqual(null, result.refs[0]);
    try testing.expectEqual(0, peer.calls);
}
