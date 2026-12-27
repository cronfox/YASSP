const std = @import("std");
const t = @import("live_types.zig");
const platform = @import("platform/system.zig");
const Monitor = @import("system_monitor.zig").Monitor;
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
extern "kernel32" fn GetLocalTime(*Calendar) callconv(.winapi) void;

fn calendar(ms: i64) !Calendar {
    if (windows) {
        var time: Calendar = undefined;
        GetLocalTime(&time);
        return time;
    }
    const tm = try platform.native.localTime(ms);
    return .{
        .year = @intCast(tm.year + 1900),
        .month = @intCast(tm.mon + 1),
        .weekday = @intCast(tm.wday),
        .day = @intCast(tm.mday),
        .hour = @intCast(tm.hour),
        .minute = @intCast(tm.min),
        .second = @intCast(tm.sec),
        .millisecond = @intCast(@mod(ms, std.time.ms_per_s)),
    };
}

const Selector = struct {
    field: Bytes,
    name: ?Bytes = null,
    index: ?usize = null,

    fn parse(text: Bytes, comptime list: Bytes) ?Selector {
        if (after(text, list ++ ".current.")) |field| return .{ .field = field };
        const by_index = after(text, list ++ ".index(");
        const rest = by_index orelse after(text, list ++ "(") orelse return null;
        const end = std.mem.find(u8, rest, ").") orelse return null;
        if (end == 0) return null;
        const field = rest[end + 2 ..];
        if (by_index != null) return .{ .field = field, .index = unsigned(usize, rest[0..end]) orelse return null };
        return .{ .field = field, .name = rest[0..end] };
    }

    fn select(s: Selector, packs: []const t.Pack, current: ?t.Pack, ghost: bool) ?Target {
        if (s.index) |i| {
            if (i >= packs.len) return null;
            return .{ .field = s.field, .pack = packs[i], .index = i };
        }
        if (s.name) |name| {
            for (packs, 0..) |pack, i| {
                if (matches(pack, name, ghost)) return .{ .field = s.field, .pack = pack, .index = i };
            }
            if (current == null or !matches(current.?, name, ghost)) return null;
        }
        const pack = current orelse return null;
        return .{ .field = s.field, .pack = pack };
    }
};

fn keyFor(pack: t.Pack) Bytes {
    return if (pack.path.len != 0) pack.path else pack.name;
}

fn matches(pack: t.Pack, name: Bytes, ghost: bool) bool {
    return is(name, pack.name) or is(name, pack.path) or (ghost and is(name, pack.sakura)) or
        (pack.plugin_id.len != 0 and std.ascii.eqlIgnoreCase(name, pack.plugin_id));
}

const Target = struct {
    field: Bytes,
    pack: t.Pack,
    index: ?usize = null,
    local: bool = false,

    fn read(target: Target, packs: []const t.Pack, balloon: bool, buf: *[32]u8) ?Bytes {
        const pack = target.pack;
        const field = target.field;
        if (is(field, "name")) return pack.name;
        if (is(field, "path")) return if (pack.path.len != 0) pack.path else null;
        if (!balloon and is(field, "sakuraname")) return pack.sakura;
        if (!balloon and is(field, "keroname")) return pack.kero;
        if (is(field, "index")) {
            if (target.index) |i| return decimal(buf, i);
            for (packs, 0..) |p, i| if (is(keyFor(p), keyFor(pack))) return decimal(buf, i);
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

/// A lookup context borrows a single event's identity. Resolve selectors on
/// demand instead of formatting keys for every installed package every tick.
const Snapshot = struct {
    owner: *const Properties,
    info: t.Identity,
    ids: [2]i32,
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

    fn current(s: *const Snapshot) t.Pack {
        return .{ .name = s.info.name, .path = s.info.root, .sakura = s.info.sakura, .kero = s.info.kero };
    }

    fn ghost(s: *const Snapshot, key: Bytes) ?Target {
        const pack = s.current();
        if (after(key, "currentghost.")) |field| return .{ .field = field, .pack = pack, .local = true };
        if (Selector.parse(key, "ghostlist")) |sel| {
            var target = sel.select(s.info.installed, pack, true) orelse return null;
            if (is(keyFor(pack), keyFor(target.pack))) {
                target.local = true;
                target.pack = pack;
            }
            return target;
        }
        const sel = Selector.parse(key, "activeghostlist") orelse return null;
        // Each resident receives the other active Ghosts in controller order.
        // Its own active list starts with itself.
        const local = if (sel.name) |name| matches(pack, name, true) or is(name, s.info.id) else (sel.index orelse 0) == 0;
        if (local) return .{ .field = sel.field, .pack = pack, .index = 0, .local = true };
        for (s.info.others, 1..) |peer, index| {
            if (sel.index != null and sel.index.? != index) continue;
            const sakura = std.mem.sliceTo(peer, '\x01');
            for (s.info.installed) |p| {
                if (!is(p.sakura, sakura)) continue;
                if (sel.name) |name| if (!matches(p, name, true)) continue;
                return .{ .field = sel.field, .pack = p, .index = index };
            }
        }
        return null;
    }

    fn shell(s: *const Snapshot, field: Bytes) ?Target {
        const sel = Selector.parse(field, "shelllist") orelse return null;
        return sel.select(s.info.shells, s.info.shell, false);
    }

    fn menu(s: *const Snapshot, field: Bytes) ?MenuKey {
        if (s.shell(field)) |target| {
            if (!is(target.field, "menu")) return null;
            return .{ .shell = keyFor(target.pack) };
        }
        const scope: u32 = if (is(field, "sakura.bind.menu")) 0 else if (is(field, "kero.bind.menu")) 1 else blk: {
            const tail = after(field, "char") orelse return null;
            const suffix = ".bind.menu";
            if (!std.mem.endsWith(u8, tail, suffix)) return null;
            const n = unsigned(u32, tail[0 .. tail.len - suffix.len]) orelse return null;
            if (n < 2) return null;
            break :blk n;
        };
        return .{ .shell = keyFor(s.info.shell), .scope = scope };
    }

    fn lookup(ptr: *const anyopaque, key: Bytes, buf: *[32]u8) ?Bytes {
        const s: *const Snapshot = @ptrCast(@alignCast(ptr));
        const info = s.info;
        if (is(key, "baseware.name")) return "YASSP";
        if (is(key, "baseware.version")) return @import("release").version;
        if (is(key, "system.os.unixtime")) return decimal(buf, s.unix);
        if (is(key, "system.millisecond")) return decimal(buf, s.millisecond);
        if (is(key, "system.dayofweek")) return decimal(buf, s.weekday);
        if (after(key, "system.")) |field| return s.owner.system.?.lookup(field, buf);
        if (is(key, "ghostlist.count")) return decimal(buf, info.installed.len);
        if (is(key, "activeghostlist.count")) return decimal(buf, info.others.len + 1);
        inline for (.{ "headline", "plugin" }) |kind| {
            const packs = @field(info, kind ++ "s");
            if (is(key, kind ++ "list.count")) return decimal(buf, packs.len);
            if (Selector.parse(key, kind ++ "list")) |sel| {
                const target = sel.select(packs, null, false) orelse return null;
                if (comptime is(kind, "plugin")) {
                    if (is(target.field, "id")) return target.pack.plugin_id;
                }
                return target.read(packs, true, buf);
            }
        }
        if (is(key, "balloonlist.count")) return decimal(buf, info.balloons.len);
        if (Selector.parse(key, "balloonlist")) |sel| {
            const target = sel.select(info.balloons, null, false) orelse return null;
            return target.read(info.balloons, true, buf);
        }
        const target = s.ghost(key) orelse return null;
        if (target.read(info.installed, false, buf)) |value| return value;
        if (!target.local) return null;
        const field = target.field;
        if (is(field, "username")) return s.username;
        if (is(field, "scope(0).name")) return info.sakura;
        if (is(field, "scope(1).name")) return info.kero;
        if (is(field, "scope(0).surface.num")) return decimal(buf, s.ids[0]);
        if (is(field, "scope(1).surface.num")) return decimal(buf, s.ids[1]);
        if (is(field, "seriko.surfacelist.all")) return info.surfaces.all;
        if (is(field, "seriko.surfacelist.defined")) return info.surfaces.defined;
        if (is(field, "shelllist.count")) return decimal(buf, info.shells.len);
        if (after(field, "balloon.")) |name| {
            const balloon = Target{ .field = name, .pack = info.balloon };
            return balloon.read(info.balloons, true, buf);
        }
        if (std.mem.endsWith(u8, field, ".menu")) {
            const k = s.menu(field) orelse return null;
            const mode = s.owner.mode(k) orelse return null;
            return if (mode == .shown) "" else @tagName(mode);
        }
        const item = s.shell(field) orelse return null;
        return item.read(info.shells, false, buf);
    }

    fn from(vars: t.Variables) ?*const Snapshot {
        if (vars.lookup != lookup) return null;
        return @ptrCast(@alignCast(vars.context orelse return null));
    }

    fn localField(s: *const Snapshot, key: Bytes) ?Bytes {
        const target = s.ghost(key) orelse return null;
        return if (target.local) target.field else null;
    }
};

fn safe(text: Bytes) bool {
    return std.mem.findAny(u8, text, "\r\n\x00") == null;
}

fn readValue(vars: t.Variables, key: Bytes, buf: *[32]u8) ?Bytes {
    for (vars.properties) |p| if (is(key, p.name)) return p.value;
    if (vars.lookup) |get| if (vars.context) |ctx| {
        if (get(ctx, key, buf)) |value| return value;
    };
    inline for (.{ "year", "month", "day", "hour", "minute", "second" }) |field| {
        if (is(key, "system." ++ field)) return decimal(buf, @field(vars, field));
    }
    if (is(key, "system.os.uptime")) return decimal(buf, vars.elapsed_ms / std.time.ms_per_s);
    if (is(key, "currentghost.username")) return vars.username;
    if (is(key, "currentghost.scope(0).name")) return vars.selfname;
    if (is(key, "currentghost.scope(1).name")) return vars.keroname;
    return null;
}

pub const Properties = struct {
    system: ?Monitor = null,
    menus: std.ArrayList(Menu) = .empty,
    active_shell: ?Bytes = null,

    pub fn deinit(self: *Properties, gpa: Allocator) void {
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
        return self.mode(.{ .shell = keyFor(pack) }) != .hidden;
    }

    pub fn dressVisible(self: *const Properties, scope: u32, id: u32) bool {
        _ = id; // bind.menu covers the entire scope, not one item.
        return self.mode(.{ .shell = self.active_shell orelse return true, .scope = scope }) != .hidden;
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
        if (key.scope != null) self.active_shell = owned;
    }

    pub fn monitor(self: *Properties, io: Io) *Monitor {
        if (self.system == null) self.system = Monitor.init(io);
        return &self.system.?;
    }

    pub fn variables(self: *Properties, io: Io, a: Allocator, info: t.Identity, screen: t.Point, username: Bytes, ids: [2]i32) !t.Variables {
        const ms = Io.Clock.real.now(io).toMilliseconds();
        const time = try calendar(ms);
        _ = self.monitor(io);
        const snap = try a.create(Snapshot);
        snap.* = .{
            .owner = self,
            .info = info,
            .ids = ids,
            .username = username,
            .unix = @divFloor(ms, std.time.ms_per_s),
            .millisecond = time.millisecond,
            .weekday = time.weekday,
        };
        snap.info.root = Snapshot.root(info);
        self.active_shell = for (self.menus.items) |item| {
            if (is(item.key.shell, keyFor(info.shell))) break item.key.shell;
        } else null;
        return .{
            .context = snap,
            .lookup = Snapshot.lookup,
            .username = username,
            .selfname = info.sakura,
            .selfname2 = info.selfname2,
            .keroname = info.kero,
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

    /// Only extension properties of this live Ghost cross into SHIORI. Never
    /// treat an unknown baseware key as an arbitrary SHIORI resource or event.
    pub fn command(self: *Properties, gpa: Allocator, a: Allocator, c: t.Control, vars: t.Variables, d: t.Dispatcher) !?t.Event {
        const args = c.args;
        if (args.len < 4 or args.len > 3 + 256 or !is(args[1], "property") or args[2].len == 0) return null;
        const set = c.kind == .set_property;
        if (set) {
            if (!is(args[0], "set") or args.len != 4) return null;
        } else if (c.kind != .get_property or !is(args[0], "get")) return null;
        for (args[2..], 2..) |arg, i| {
            if (arg.len > @as(usize, if (set and i == 3) 64 * 1024 else 4096) or !safe(arg)) return null;
        }
        const snap = Snapshot.from(vars);
        const encoding = if (snap) |s| s.info.charset else "UTF-8";
        if (set) {
            const s = snap orelse return null;
            const field = s.localField(args[2]) orelse return null;
            if (after(field, "ext.")) |name| {
                if (name.len != 0) _ = try d.send(a, .{
                    .id = "property.set",
                    .refs = &.{ try a.dupe(u8, name), try a.dupe(u8, args[3]) },
                });
            } else if (s.menu(field)) |k| try self.setMenu(gpa, k, args[3]);
            return null;
        }
        if (std.mem.trim(u8, args[2], " \t").len == 0) return null;
        for (args[2]) |byte| if (std.ascii.isControl(byte)) return null;
        // ValueNotify can replace the active program inside d.send. Finish
        // reading borrowed arguments and metadata before the first request.
        const callback = try a.dupe(u8, args[2]);
        const refs = try a.alloc(?Bytes, args.len - 3);
        @memset(refs, null);
        var pending: [256]u8 = undefined;
        var count: usize = 0;
        var remaining: usize = 1024 * 1024;
        for (args[3..], refs, 0..) |key, *out, i| {
            if (key.len == 0) continue;
            var buf: [32]u8 = undefined;
            if (readValue(vars, key, &buf)) |value| {
                if (value.len > remaining or !safe(value)) continue;
                if (!std.ascii.eqlIgnoreCase(encoding, "UTF-8")) @import("charset.zig").check(value, encoding) catch continue;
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
            const response = try d.send(scratch.allocator(), .{ .id = "property.get", .refs = &.{name} });
            if (response.status != 200) continue;
            const value = response.value orelse continue;
            if (value.len > remaining or !safe(value)) continue;
            if (!std.ascii.eqlIgnoreCase(encoding, "UTF-8")) @import("charset.zig").check(value, encoding) catch continue;
            remaining -= value.len;
            out.* = try a.dupe(u8, value);
        }
        return .{ .id = callback, .refs = refs };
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
    const v = try p.variables(testing.io, a, sample, .{ .x = 1280, .y = 720 }, "U", .{ 7, -1 });
    try testing.expect(v.year >= 1970 and v.month >= 1 and v.month <= 12 and v.day >= 1 and v.day <= 31);
    try testing.expect(v.hour < 24 and v.minute < 60 and v.second <= 60);
    try testing.expect(v.elapsed_ms > 0);
    const script = "%username:%selfname:%selfname2:%keroname %screenwidth×%screenheight " ++
        "%property[currentghost.name]/%property[ghostlist.current.index]/%property[ghostlist.index(0).name] " ++
        "%property[currentghost.shelllist.current.name]:%property[currentghost.shelllist(夜).index] " ++
        "%property[activeghostlist.current.balloon.name]:%property[balloonlist.index(0).path] " ++
        "%property[ghostlist(A).scope(0).surface.num],%property[currentghost.scope(1).surface.num]";
    try testing.expectEqualStrings("U:A:Ace:B 1280×720 Pair/1/Other 昼:1 Blue:/b 7,-1", try @import("translate.zig").expand(a, script, v));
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
    const v = try p.variables(testing.io, a, sample, .{}, "", .{ 0, 10 });
    const get: t.Control = .{ .kind = .get_property, .args = &.{
        "get", "property", "OnRead", "system.cpu.load", "system.memory.phyt", "system.memory.phya", "system.memory.load", "system.cpu.clock", "system.os.parenttype", "system.cpu.unknown",
    } };
    const first = (try p.command(testing.allocator, a, get, v, peer.dispatcher())).?;
    for (first.refs[0..4]) |value| try testing.expectEqualStrings("", value.?);
    try testing.expectEqual(null, first.refs[6]);
    monitor.sample(.{ .ticks = .{ .total = 1000, .idle = 210 }, .memory = .{ .total_kb = 8192, .available_kb = 2048 } });
    monitor.sample(.{ .ticks = .{ .total = 1100, .idle = 270 }, .memory = .{ .total_kb = 8192, .available_kb = 6144 } });
    const current = try p.variables(testing.io, a, sample, .{}, "", .{ 0, 10 });
    const result = (try p.command(testing.allocator, a, get, current, peer.dispatcher())).?;
    for (result.refs[0..6], [_]Bytes{ "65", "8", "6", "50", "3100", "" }) |value, expected| try testing.expectEqualStrings(expected, value.?);
    try testing.expectEqualStrings("YASSP " ++ @import("release").version ++ " Model A 65/50", try @import("translate.zig").expand(a, "%property[baseware.name] %property[baseware.version] %property[system.cpu.name] %property[system.cpu.load]/%property[system.memory.load]", current));
    try testing.expectEqual(0, peer.calls);
}

test "runtime properties preserve sparse get slots and delegate only local named extensions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Properties = .{};
    defer p.deinit(testing.allocator);
    var peer: Peer = .{};
    const v = try p.variables(testing.io, a, sample, .{}, "", .{ 0, 10 });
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
    const v = try p.variables(testing.io, a, sample, .{}, &program.user, .{ 0, 10 });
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
    const v = try p.variables(testing.io, a, sample, .{}, "U", .{ 0, 10 });
    for ([_][]const Bytes{
        &.{ "set", "property", "currentghost.shelllist(夜).menu", "hidden" },
        &.{ "set", "property", "currentghost.sakura.bind.menu", "hidden" },
        &.{ "set", "property", "currentghost.username", "wrong" },
        &.{ "set", "property", "currentghost.shelllist.index(1).menu", "invalid" },
    }) |args| _ = try p.command(testing.allocator, a, .{ .kind = .set_property, .args = args }, v, peer.dispatcher());
    try testing.expect(!p.shellVisible(sample.shells[1]) and p.shellVisible(sample.shell));
    try testing.expect(!p.dressVisible(0, 5) and p.dressVisible(1, 5));
    const v2 = try p.variables(testing.io, a, sample, .{}, "U", .{ 0, 10 });
    const result = (try p.command(testing.allocator, a, .{ .kind = .get_property, .args = &.{ "get", "property", "OnRead", "currentghost.shelllist.index(1).menu", "currentghost.username" } }, v2, peer.dispatcher())).?;
    try testing.expectEqualStrings("hidden", result.refs[0].?);
    try testing.expectEqualStrings("U", result.refs[1].?);
    _ = try p.command(testing.allocator, a, .{ .kind = .set_property, .args = &.{ "set", "property", "currentghost.shelllist(夜).menu", "" } }, v2, peer.dispatcher());
    try testing.expect(p.shellVisible(sample.shells[1]));
    var night = sample;
    night.shell = sample.shells[1];
    _ = try p.variables(testing.io, a, night, .{}, "U", .{ 0, 10 });
    try testing.expect(p.dressVisible(0, 5));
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
    const v = try p.variables(testing.io, a, info, .{}, "", .{ 3, -1 });
    const found = (try p.command(testing.allocator, a, get, v, peer.dispatcher())).?;
    try testing.expectEqualStrings("/g", found.refs[0] orelse return error.MissingPath);
    try testing.expectEqualStrings("3", found.refs[1] orelse return error.MissingSurface);
    info.installed = &.{ sample.installed[1], .{ .name = "Pair", .sakura = "A", .kero = "B", .path = "/copy" } };
    const ambiguous = try p.variables(testing.io, a, info, .{}, "", .{ 3, -1 });
    const unresolved = (try p.command(testing.allocator, a, get, ambiguous, peer.dispatcher())).?;
    try testing.expectEqual(null, unresolved.refs[0]);
    try testing.expectEqual(null, unresolved.refs[1]);
}

test "runtime properties reject malformed controls and header injection before any dispatch" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Properties = .{};
    defer p.deinit(testing.allocator);
    var peer: Peer = .{};
    const v = try p.variables(testing.io, a, sample, .{}, "U\r\nID: bad", .{ 0, 10 });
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
