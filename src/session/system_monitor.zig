//! One monitor per interpreter. Script expansion reads the cache; only the
//! existing session clock polls the OS after startup.
const std = @import("std");
const t = @import("../live_types.zig");
const platform = @import("../platform/system.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const Io = std.Io;
const eql = std.mem.eql;
const period_ms = 5000;

fn percent(total: u64, idle: u64) ?u8 {
    if (total == 0 or idle > total) return null;
    return @intCast(@as(u128, total - idle) * 100 / total);
}

fn utilization(previous: ?platform.Ticks, ticks: ?platform.Ticks) ?u8 {
    const before = previous orelse return null;
    const after = ticks orelse return null;
    if (after.idle < before.idle or after.total <= before.total) return null;
    return percent(after.total - before.total, after.idle - before.idle);
}

const Load = struct {
    // Properties average about one minute. Events use the current percentage,
    // after two consecutive high readings, with a separate recovery threshold.
    const window: u8 = std.time.ms_per_min / period_ms;
    samples: [window]u8 = @splat(0),
    sum: u16 = 0,
    count: u8 = 0,
    index: u8 = 0,
    current: ?u8 = null,
    high: bool = false,
    reported: bool = false,

    fn record(self: *Load, value: ?u8) void {
        const previous = self.current;
        self.current = value;
        const n = value orelse return;
        self.sum = self.sum - self.samples[self.index] + n;
        self.samples[self.index] = n;
        self.index = (self.index + 1) % window;
        self.count = @min(self.count + 1, window);
        // Hysteresis starts from what the Ghost actually heard. A pending
        // transition must still qualify when the session becomes talkable.
        self.high = if (self.reported) n >= 60 else n >= 80 and (previous orelse 0) >= 80;
    }

    fn average(self: *const Load) ?u16 {
        if (self.current == null) return null;
        return self.sum / self.count;
    }

    fn next(self: *Load, a: Allocator, comptime kind: Bytes) !?t.Event {
        if (self.reported == self.high) return null;
        const value = self.current orelse return null;
        const refs = try a.dupe(?Bytes, &.{try std.fmt.allocPrint(a, "{d}", .{value})});
        self.reported = self.high;
        return .{ .id = if (self.high) "On" ++ kind ++ "LoadHigh" else "On" ++ kind ++ "LoadLow", .refs = refs };
    }
};

fn number(buf: *[32]u8, value: anytype) Bytes {
    return std.fmt.bufPrint(buf, "{d}", .{value orelse return ""}) catch unreachable;
}

fn mb(buf: *[32]u8, kb: ?u64) Bytes {
    return std.fmt.bufPrint(buf, "{d}", .{(kb orelse return "") / 1024}) catch unreachable;
}

// The comma-separated fields cannot contain their own delimiters. A localized
// product name unrepresentable in this Ghost's charset must not abort boot.
fn field(a: Allocator, value: Bytes, encoding: Bytes) !Bytes {
    @import("../charset.zig").check(value, encoding) catch return "";
    if (std.mem.findScalar(u8, value, ',') == null) return value;
    const copy = try a.dupe(u8, value);
    for (copy) |*c| if (c.* == ',') {
        c.* = ' ';
    };
    return copy;
}

fn code(text: Bytes) bool {
    return text.len == 2 and std.ascii.isAlphabetic(text[0]) and std.ascii.isAlphabetic(text[1]);
}

pub const Monitor = struct {
    machine: platform.Machine = .{},
    next_ms: u64 = 0,
    reading: platform.Reading = .{},
    cpu: Load = .{},
    memory: Load = .{},

    pub fn init(io: Io) Monitor {
        var m: Monitor = .{};
        platform.native.identify(io, &m.machine);
        m.poll(io);
        return m;
    }

    pub fn poll(self: *Monitor, io: Io) void {
        const ms = platform.uptimeMs(io);
        if (ms < self.next_ms) return;
        self.next_ms = ms +| period_ms;
        self.sample(platform.native.read(io));
    }

    pub fn sample(self: *Monitor, reading: platform.Reading) void {
        self.cpu.record(utilization(self.reading.ticks, reading.ticks));
        const mem = reading.memory;
        self.memory.record(if (mem.total_kb != null and mem.available_kb != null) percent(mem.total_kb.?, mem.available_kb.?) else null);
        self.reading = reading;
    }

    // Defer a speaking edge while busy, coalescing it away if it reverses.
    pub fn next(self: *Monitor, a: Allocator) !?t.Event {
        if (try self.cpu.next(a, "CPU")) |ev| return ev;
        return self.memory.next(a, "Memory");
    }

    pub fn lookup(self: *const Monitor, key: Bytes, buf: *[32]u8) ?Bytes {
        const m = &self.machine;
        if (eql(u8, key, "os.type")) return platform.os_type;
        if (eql(u8, key, "os.name")) return m.name.slice();
        if (eql(u8, key, "os.version")) return m.version.slice();
        if (eql(u8, key, "os.build")) return m.build.slice();
        if (eql(u8, key, "os.parenttype")) return m.parent_type;
        if (eql(u8, key, "os.parentname")) return m.parent_name.slice();
        if (eql(u8, key, "cpu.load")) return number(buf, self.cpu.average());
        if (eql(u8, key, "cpu.num")) return number(buf, m.count);
        if (eql(u8, key, "cpu.vendor")) return m.vendor.slice();
        if (eql(u8, key, "cpu.name")) return m.cpu_name.slice();
        if (eql(u8, key, "cpu.clock")) return number(buf, m.clock);
        if (eql(u8, key, "cpu.features")) return m.features.slice();
        if (eql(u8, key, "memory.load")) return number(buf, self.memory.average());
        if (eql(u8, key, "memory.phyt")) return mb(buf, self.reading.memory.total_kb);
        if (eql(u8, key, "memory.phya")) return mb(buf, self.reading.memory.available_kb);
        return null;
    }

    pub fn notify(self: *const Monitor, io: Io, a: Allocator, d: t.Dispatcher, encoding: Bytes) !void {
        var locale: [85]u8 = undefined;
        try self.sendInfo(a, d, encoding, platform.uptimeMs(io), platform.native.zone(io), @import("../i18n.zig").systemLocale(&locale));
    }

    fn sendInfo(self: *const Monitor, a: Allocator, d: t.Dispatcher, encoding: Bytes, uptime: u64, zone: platform.Zone, locale: Bytes) !void {
        var left: [32]u8 = undefined;
        var right: [32]u8 = undefined;
        const m = &self.machine;
        const mem = self.reading.memory;
        _ = try d.send(a, .{ .id = "OnNotifyOSInfo", .notify = true, .refs = &.{
            try std.fmt.allocPrint(a, "{s},{s},{s}", .{ platform.os_type, try field(a, m.version.slice(), encoding), try field(a, m.name.slice(), encoding) }),
            try std.fmt.allocPrint(a, "{s},{s},{s}", .{ try field(a, m.cpu_name.slice(), encoding), number(&left, m.clock), m.features.slice() }),
            try std.fmt.allocPrint(a, "{s},{s}", .{ number(&left, mem.total_kb), number(&right, mem.virtual_kb) }),
            try std.fmt.bufPrint(&left, "{d}", .{uptime / std.time.ms_per_min}),
        } });

        const tag = locale[0 .. std.mem.findAny(u8, locale, ".@") orelse locale.len];
        var parts = std.mem.tokenizeAny(u8, tag, "_-");
        const lang = parts.next() orelse "";
        var country = parts.next() orelse "";
        if (country.len == 4) country = parts.next() orelse ""; // e.g. zh-Hant-TW
        var lang_buf: [2]u8 = undefined;
        var country_buf: [2]u8 = undefined;
        _ = try d.send(a, .{ .id = "OnNotifyInternationalInfo", .notify = true, .refs = &.{
            if (zone.east_minutes) |offset| try std.fmt.bufPrint(&left, "{d}", .{-offset}) else "",
            if (zone.dst) |summer| if (summer) "1" else "0" else "",
            if (code(country)) std.ascii.upperString(&country_buf, country) else "",
            if (code(lang)) std.ascii.lowerString(&lang_buf, lang) else "",
        } });
    }
};

test "system samples preserve empty fields, uptime minutes, KB and UTC bias in SHIORI notifications" {
    const Peer = struct {
        index: usize = 0,
        fn call(ctx: *anyopaque, _: Allocator, ev: t.Event) !t.Answer {
            const peer: *@This() = @ptrCast(@alignCast(ctx));
            const expected = [_]t.Event{
                .{ .id = "OnNotifyOSInfo", .notify = true, .refs = &.{ platform.os_type ++ ",10.0,Test OS", "ARM,2300,NEON", "2048,6144", "123" } },
                .{ .id = "OnNotifyInternationalInfo", .notify = true, .refs = &.{ "-540", "0", "JP", "ja" } },
                .{ .id = "OnNotifyOSInfo", .notify = true, .refs = &.{ platform.os_type ++ ",,", ",,", ",", "0" } },
                .{ .id = "OnNotifyInternationalInfo", .notify = true, .refs = &.{ "210", "1", "", "" } },
            };
            try std.testing.expectEqualDeep(expected[peer.index], ev);
            peer.index += 1;
            return .{};
        }
    };
    var peer: Peer = .{};
    const d: t.Dispatcher = .{ .context = &peer, .call = Peer.call };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var m: Monitor = .{};
    m.machine.version.set("10.0");
    m.machine.name.set("Test OS");
    m.machine.cpu_name.set("ARM");
    m.machine.clock = 2300;
    m.machine.features.set("NEON");
    m.sample(.{ .memory = .{ .total_kb = 2048, .virtual_kb = 6144 } });
    try m.sendInfo(arena.allocator(), d, "UTF-8", 7439999, .{ .east_minutes = 540, .dst = false }, "ja_JP.UTF-8");
    m = .{};
    try m.sendInfo(arena.allocator(), d, "UTF-8", 59999, .{ .east_minutes = -210, .dst = true }, "C.UTF-8");
    try std.testing.expectEqual(4, peer.index);
}

test "system samples do not mistake a missing counter or a reset for recovery" {
    var m: Monitor = .{};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for (0..3) |i| m.sample(.{ .ticks = .{ .total = i * 100, .idle = 0 } });
    try std.testing.expectEqualStrings("OnCPULoadHigh", (try m.next(a)).?.id);
    m.sample(.{});
    m.sample(.{ .ticks = .{ .total = 10, .idle = 10 } });
    try std.testing.expectEqual(null, try m.next(a));
    m.sample(.{ .ticks = .{ .total = 110, .idle = 110 } });
    try std.testing.expectEqualStrings("OnCPULoadLow", (try m.next(a)).?.id);
}
