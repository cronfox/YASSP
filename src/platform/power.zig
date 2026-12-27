const std = @import("std");
const t = @import("../live_types.zig");
const charset = @import("../charset.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = t.Bytes;
const testing = std.testing;

const Source = switch (@import("builtin").os.tag) {
    .linux => @import("power_linux.zig").Source,
    .windows => @import("power_windows.zig").Source,
    else => void,
};

test {
    testing.refAllDecls(Monitor);
    _ = @import("power_linux.zig");
    _ = @import("power_windows.zig");
}

pub const Battery = struct {
    source: enum { online, offline, backup },
    source_known: bool = true,
    present: bool = true,
    percent: ?u8 = null,
    seconds: ?u32 = null,
    charging: bool = false,
    charging_known: bool = true,
    saving: bool = false,

    fn level(self: Battery) u8 {
        // SYSTEM_POWER_STATUS uses 255 for an unknown percentage. Never
        // interpret an absent/unknown battery as a critically low one.
        return if (self.present) self.percent orelse 255 else 255;
    }

    fn flags(self: Battery, buf: *[48]u8) Bytes {
        const value = self.level();
        const range: Bytes = if (!self.present) "no_battery" else if (value <= 5) "critical" else if (value <= 33) "low" else if (value >= 67 and value <= 100) "high" else "";
        var used: usize = 0;
        for ([_]Bytes{ range, if (self.charging) "charging" else "", if (self.saving) "power_saving" else "" }) |part| {
            if (part.len == 0) continue;
            if (used != 0) {
                buf[used] = ',';
                used += 1;
            }
            @memcpy(buf[used..][0..part.len], part);
            used += part.len;
        }
        return buf[0..used];
    }

    fn report(self: Battery, a: Allocator, d: t.Dispatcher, before: ?Battery, last_percent: ?u8, initial: bool) !void {
        // A newly resolved flag is not by itself a change to the wire data.
        if (before) |old| {
            if (old.present == self.present and old.percent == self.percent and old.seconds == self.seconds and
                old.source == self.source and old.charging == self.charging and old.saving == self.saving) return;
        }
        var percent: [3]u8 = undefined;
        var seconds: [10]u8 = undefined;
        var flags_buf: [48]u8 = undefined;
        const refs = [_]?Bytes{
            try std.fmt.bufPrint(&percent, "{d}", .{self.level()}),
            if (self.seconds) |s| try std.fmt.bufPrint(&seconds, "{d}", .{s}) else "-1",
            @tagName(self.source),
            self.flags(&flags_buf),
        };
        _ = try d.send(a, .{ .id = "OnBatteryNotify", .notify = initial, .refs = &refs });
        const old = before orelse return;
        if (self.present and last_percent != null and self.percent != null) {
            if (last_percent.? > 33 and self.percent.? <= 33)
                _ = try d.send(a, .{ .id = "OnBatteryLow", .refs = &refs });
            if (last_percent.? > 5 and self.percent.? <= 5)
                _ = try d.send(a, .{ .id = "OnBatteryCritical", .refs = &refs });
        }
        if (old.charging_known and self.charging_known and old.charging != self.charging)
            _ = try d.send(a, .{ .id = if (self.charging) "OnBatteryChargingStart" else "OnBatteryChargingStop", .refs = &refs });
    }
};

pub const max_devices = 128;
pub const Device = struct {
    kind: Bytes,
    name: Bytes,
    maker: Bytes,
    file: Bytes,

    fn reference(self: Device, a: Allocator, encoding: Bytes) !Bytes {
        var fields = [_]Bytes{ self.kind, self.name, self.maker, self.file };
        for (&fields) |*field| charset.check(field.*, encoding) catch {
            field.* = "";
        };
        const bytes = try std.mem.join(a, "\x01", &fields);
        var pos: usize = 0;
        for (fields) |value| {
            for (bytes[pos..][0..value.len]) |*byte| {
                if (std.ascii.isControl(byte.*)) byte.* = ' ';
            }
            pos += value.len + 1;
        }
        return bytes;
    }

    fn contains(devices: []const Device, file: Bytes) bool {
        for (devices) |device| if (std.mem.eql(u8, file, device.file)) return true;
        return false;
    }

    fn difference(a: Allocator, d: t.Dispatcher, id: Bytes, devices: []const Device, other: []const Device, encoding: Bytes) !void {
        // SHIORI 2.x only transports eight references. Keep hot-plug batches
        // bounded on both protocols, including when a hub is disconnected.
        var refs: [8]?Bytes = undefined;
        var n: usize = 0;
        for (devices, 0..) |device, i| {
            if (contains(other, device.file) or contains(devices[0..i], device.file)) continue;
            refs[n] = try device.reference(a, encoding);
            n += 1;
            if (n == refs.len) {
                _ = try d.send(a, .{ .id = id, .refs = &refs, .external = true, .confidential = true });
                n = 0;
            }
        }
        if (n > 0) _ = try d.send(a, .{ .id = id, .refs = refs[0..n], .external = true, .confidential = true });
    }
};

pub const Theme = struct { app: bool, system: bool };

/// A failed probe is not a transition. An empty device list, on the other
/// hand, means the last device really did disappear.
pub const Snapshot = struct {
    battery: ?Battery = null,
    display: ?bool = null,
    tablet: ?bool = null,
    theme: ?Theme = null,
    devices: ?[]const Device = null,
};

fn bit(enabled: bool) Bytes {
    return if (enabled) "1" else "0";
}

const History = struct {
    initial: bool = true,
    last: Snapshot = .{},
    // Unknown percentages are still reported on the wire, but only removal
    // invalidates the baseline for the next known percentage.
    known_percent: ?u8 = null,

    fn update(self: *History, a: Allocator, d: t.Dispatcher, sample: Snapshot, encoding: Bytes) !void {
        const last = &self.last;
        defer self.initial = false;
        if (sample.display) |on| {
            const before = last.display;
            last.display = on;
            if (before != null and before != on)
                _ = try d.send(a, .{ .id = "OnDisplayPowerStatus", .refs = &.{bit(on)} });
        }
        if (sample.battery) |reading| {
            const before = last.battery;
            var battery = reading;
            if (before) |old| {
                if (old.present and !battery.charging_known) {
                    battery.charging = old.charging;
                    battery.charging_known = old.charging_known;
                }
                // ACLineStatus and BatteryFlag can be unavailable independently.
                // Use the last supply rather than reporting the adapter's
                // startup guess as a transition, including on UPS power.
                if (!battery.source_known) {
                    battery.source = old.source;
                    if (battery.source == .offline and (!battery.present or battery.charging))
                        battery.source = .online;
                }
            }
            const last_percent = self.known_percent;
            last.battery = battery;
            self.known_percent = if (battery.present) battery.percent orelse last_percent else null;
            try battery.report(a, d, before, last_percent, self.initial);
        }
        if (sample.tablet) |tablet| {
            const before = last.tablet;
            last.tablet = tablet;
            if (before != tablet)
                _ = try d.send(a, .{ .id = "OnTabletMode", .notify = self.initial, .refs = &.{bit(tablet)} });
        }
        if (sample.theme) |theme| {
            const before = last.theme;
            last.theme = theme;
            if (before == null or !std.meta.eql(before.?, theme))
                _ = try d.send(a, .{ .id = "OnDarkTheme", .notify = self.initial, .refs = &.{ bit(theme.app), bit(theme.system) } });
        }
        if (sample.devices) |current| {
            if (last.devices) |previous| {
                try Device.difference(a, d, "OnDeviceRemove", previous, current, encoding);
                try Device.difference(a, d, "OnDeviceArrival", current, previous, encoding);
            }
            last.devices = current;
        }
    }
};

/// Native queries never run on the interpreter or UI thread. At most one
/// snapshot awaits dispatch; no worker can call SHIORI or retain session data.
pub const Monitor = struct {
    const Sample = struct { memory: std.heap.ArenaAllocator, value: Snapshot };

    stop: Io.Event = .unset,
    ready: Io.Event = .unset,
    mutex: Io.Mutex = .init,
    thread: ?std.Thread = null,
    pending: ?Sample = null,
    devices: ?std.heap.ArenaAllocator = null,
    history: History = .{},

    pub fn start(self: *Monitor, io: Io, gpa: Allocator) !void {
        if (Source != void) self.thread = try std.Thread.spawn(.{}, run, .{ self, io, gpa });
    }

    pub fn deinit(self: *Monitor, io: Io) void {
        if (self.thread) |thread| {
            self.stop.set(io);
            thread.join();
        }
        if (self.pending) |*sample| sample.memory.deinit();
        if (self.devices) |*memory| memory.deinit();
    }

    fn run(self: *Monitor, io: Io, gpa: Allocator) void {
        var source = Source.init();
        defer source.deinit();
        while (!self.stop.isSet()) {
            var memory = std.heap.ArenaAllocator.init(gpa);
            const value = source.snapshot(io, memory.allocator());
            self.publish(io, .{ .value = value, .memory = memory });
            self.stop.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(1) } }) catch {};
        }
    }

    fn publish(self: *Monitor, io: Io, sample: Sample) void {
        self.mutex.lockUncancelable(io);
        var previous = self.pending;
        self.pending = sample;
        self.ready.set(io);
        self.mutex.unlock(io);
        if (previous) |*old| old.memory.deinit();
    }

    pub fn poll(self: *Monitor, io: Io, a: Allocator, d: t.Dispatcher, encoding: Bytes, initial: bool) !void {
        if (initial and self.thread != null) self.ready.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(250) } }) catch {};
        if (!self.ready.isSet()) return;
        self.mutex.lockUncancelable(io);
        var sample = self.pending.?;
        self.pending = null;
        self.ready.reset();
        self.mutex.unlock(io);
        errdefer sample.memory.deinit();
        try self.history.update(a, d, sample.value, encoding);
        if (sample.value.devices != null) {
            if (self.devices) |*old| old.deinit();
            self.devices = sample.memory;
        } else sample.memory.deinit();
    }
};

const Record = struct {
    events: std.ArrayList(t.Event) = .empty,

    fn receive(ctx: *anyopaque, a: Allocator, event: t.Event) !t.Answer {
        const self: *Record = @ptrCast(@alignCast(ctx));
        var saved = event;
        const refs = try a.dupe(?Bytes, event.refs);
        for (refs) |*value| value.* = try a.dupe(u8, value.*.?);
        saved.refs = refs;
        try self.events.append(a, saved);
        return .{};
    }

    fn dispatcher(self: *Record) t.Dispatcher {
        return .{ .context = self, .call = receive };
    }

    fn expect(self: Record, index: usize, id: Bytes, notify: bool, refs: []const Bytes) !void {
        const ev = self.events.items[index];
        try testing.expectEqualStrings(id, ev.id);
        try testing.expectEqual(notify, ev.notify);
        try testing.expectEqual(refs.len, ev.refs.len);
        for (refs, ev.refs) |want, got| try testing.expectEqualStrings(want, got.?);
    }
};

test "a late first power snapshot stays silent until an actual change" {
    const io = testing.io;
    var monitor: Monitor = .{};
    defer monitor.deinit(io);
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var record: Record = .{};
    const d = record.dispatcher();
    // Reach the same empty mailbox as a timed-out startup poll without
    // sleeping or querying the running desktop.
    try monitor.poll(io, a, d, "UTF-8", true);
    try monitor.poll(io, a, d, "UTF-8", false);
    monitor.publish(io, .{ .memory = .init(testing.allocator), .value = .{
        .battery = .{ .percent = 20, .source = .offline },
        .tablet = true,
        .theme = .{ .app = false, .system = true },
    } });
    try monitor.poll(io, a, d, "UTF-8", false);
    monitor.publish(io, .{ .memory = .init(testing.allocator), .value = .{ .tablet = false } });
    try monitor.poll(io, a, d, "UTF-8", false);
    try testing.expectEqual(4, record.events.items.len);
    try record.expect(0, "OnBatteryNotify", true, &.{ "20", "-1", "offline", "low" });
    try record.expect(1, "OnTabletMode", true, &.{"1"});
    try record.expect(2, "OnDarkTheme", true, &.{ "0", "1" });
    try record.expect(3, "OnTabletMode", false, &.{"0"});
}

test "Windows missing AC and charging readings retain the source without duplicate notifications" {
    const windows = @import("power_windows.zig");
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var h: History = .{};
    var record: Record = .{};
    for ([_]u8{ 1, 255, 1, 255, 1, 2, 255, 2 }, [_]u8{ 8, 255, 8, 255, 8, 0, 0, 0 }, [_]u8{ 40, 40, 40, 41, 41, 41, 41, 41 }) |line, flags, percent| {
        const sample = windows.power(.{ .line = line, .flags = flags, .percent = percent, .saving = 0, .seconds = 0xffffffff, .full = 0xffffffff });
        try h.update(a, record.dispatcher(), .{ .battery = sample }, "UTF-8");
    }
    try testing.expectEqual(4, record.events.items.len);
    try record.expect(0, "OnBatteryNotify", true, &.{ "40", "-1", "online", "charging" });
    try record.expect(1, "OnBatteryNotify", false, &.{ "41", "-1", "online", "charging" });
    try record.expect(2, "OnBatteryNotify", false, &.{ "41", "-1", "backup", "" });
    try record.expect(3, "OnBatteryChargingStop", false, &.{ "41", "-1", "backup", "" });
}

test "Windows unknown flags retain independent percentage warnings without charging edges" {
    const windows = @import("power_windows.zig");
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var h: History = .{};
    var record: Record = .{};
    for ([_]u8{ 255, 255, 8, 255, 8, 0 }, [_]u8{ 40, 4, 4, 4, 4, 4 }) |flags, percent| {
        const sample = windows.power(.{ .line = 1, .flags = flags, .percent = percent, .saving = 0, .seconds = 0xffffffff, .full = 0xffffffff });
        try h.update(a, record.dispatcher(), .{ .battery = sample }, "UTF-8");
    }
    try testing.expectEqual(7, record.events.items.len);
    try record.expect(0, "OnBatteryNotify", true, &.{ "40", "-1", "online", "" });
    const at_four = &[_]Bytes{ "4", "-1", "online", "critical" };
    try record.expect(1, "OnBatteryNotify", false, at_four);
    try record.expect(2, "OnBatteryLow", false, at_four);
    try record.expect(3, "OnBatteryCritical", false, at_four);
    try record.expect(4, "OnBatteryNotify", false, &.{ "4", "-1", "online", "critical,charging" });
    try record.expect(5, "OnBatteryNotify", false, at_four);
    try record.expect(6, "OnBatteryChargingStop", false, at_four);
}

test "unknown percentage does not rearm warnings or hide a downward crossing across a gap" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var h: History = .{};
    var record: Record = .{};
    for ([_]?u8{ 40, 4, null, 4, 20, null, 3 }) |level| {
        try h.update(a, record.dispatcher(), .{ .battery = .{ .percent = level, .source = .offline } }, "UTF-8");
    }
    try testing.expectEqual(10, record.events.items.len);
    try record.expect(2, "OnBatteryLow", false, &.{ "4", "-1", "offline", "critical" });
    try record.expect(3, "OnBatteryCritical", false, &.{ "4", "-1", "offline", "critical" });
    try record.expect(4, "OnBatteryNotify", false, &.{ "255", "-1", "offline", "" });
    try record.expect(5, "OnBatteryNotify", false, &.{ "4", "-1", "offline", "critical" });
    try record.expect(9, "OnBatteryCritical", false, &.{ "3", "-1", "offline", "critical" });
}

test "hotplug batches survive handoff, a missing snapshot and SHIORI 2.x's eight-reference limit" {
    const io = testing.io;
    var monitor: Monitor = .{};
    defer monitor.deinit(io);
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var record: Record = .{};
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    const devices = try memory.allocator().alloc(Device, 9);
    for (devices, 0..) |*device, i| {
        device.* = .{ .kind = "USB", .name = "Hub", .maker = "", .file = try memory.allocator().print("/dev/{d}", .{i}) };
    }
    monitor.publish(io, .{ .memory = memory, .value = .{ .devices = devices } });
    try monitor.poll(io, a, record.dispatcher(), "UTF-8", true);
    monitor.publish(io, .{ .memory = .init(testing.allocator), .value = .{} });
    try monitor.poll(io, a, record.dispatcher(), "UTF-8", false);
    monitor.publish(io, .{ .memory = .init(testing.allocator), .value = .{ .devices = &.{} } });
    try monitor.poll(io, a, record.dispatcher(), "UTF-8", false);
    try testing.expectEqual(2, record.events.items.len);
    try testing.expectEqual(8, record.events.items[0].refs.len);
    try testing.expectEqualStrings("USB\x01Hub\x01\x01/dev/7", record.events.items[0].refs[7].?);
    try record.expect(1, "OnDeviceRemove", false, &.{"USB\x01Hub\x01\x01/dev/8"});
}

test "battery removal is not critical, charging edges are independent of full charge and repeated samples are silent" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var h: History = .{};
    var r: Record = .{};
    const d = r.dispatcher();
    const absent: Battery = .{ .present = false, .source = .online };
    try h.update(a, d, .{ .battery = absent }, "UTF-8");
    try r.expect(0, "OnBatteryNotify", true, &.{ "255", "-1", "online", "no_battery" });
    const plugged: Battery = .{ .percent = 67, .charging = true, .source = .online };
    for (0..4096) |_| try h.update(a, d, .{ .battery = plugged }, "UTF-8");
    try h.update(a, d, .{}, "UTF-8");
    try h.update(a, d, .{ .battery = .{ .percent = 66, .seconds = 3200, .source = .offline } }, "UTF-8");
    try h.update(a, d, .{ .battery = absent }, "UTF-8");
    try testing.expectEqual(6, r.events.items.len);
    try r.expect(1, "OnBatteryNotify", false, &.{ "67", "-1", "online", "high,charging" });
    try r.expect(2, "OnBatteryChargingStart", false, &.{ "67", "-1", "online", "high,charging" });
    try r.expect(3, "OnBatteryNotify", false, &.{ "66", "3200", "offline", "" });
    try r.expect(4, "OnBatteryChargingStop", false, &.{ "66", "3200", "offline", "" });
    try r.expect(5, "OnBatteryNotify", false, &.{ "255", "-1", "online", "no_battery" });
}

test "battery warnings follow notify only at downward crossings even through a gap or a direct drop" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var h: History = .{};
    var r: Record = .{};
    for ([_]u8{ 34, 33, 6, 5, 4, 6, 70, 0 }) |level| {
        try h.update(a, r.dispatcher(), .{}, "UTF-8");
        try h.update(a, r.dispatcher(), .{ .battery = .{ .percent = level, .source = .backup, .saving = true } }, "UTF-8");
    }
    try testing.expectEqual(12, r.events.items.len);
    try r.expect(1, "OnBatteryNotify", false, &.{ "33", "-1", "backup", "low,power_saving" });
    try r.expect(2, "OnBatteryLow", false, &.{ "33", "-1", "backup", "low,power_saving" });
    try r.expect(4, "OnBatteryNotify", false, &.{ "5", "-1", "backup", "critical,power_saving" });
    try r.expect(5, "OnBatteryCritical", false, &.{ "5", "-1", "backup", "critical,power_saving" });
    try r.expect(10, "OnBatteryLow", false, &.{ "0", "-1", "backup", "critical,power_saving" });
    try r.expect(11, "OnBatteryCritical", false, &.{ "0", "-1", "backup", "critical,power_saving" });
}

test "battery first seen after startup is a GET without invented threshold crossings" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var h: History = .{};
    var r: Record = .{};
    try h.update(a, r.dispatcher(), .{ .tablet = false }, "UTF-8");
    try h.update(a, r.dispatcher(), .{ .battery = .{ .source = .online, .percent = 4, .charging = true } }, "UTF-8");
    try testing.expectEqual(2, r.events.items.len);
    try r.expect(1, "OnBatteryNotify", false, &.{ "4", "-1", "online", "critical,charging" });
}

test "startup notifies both theme settings and tablet mode but display power only reports edges" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var h: History = .{};
    var r: Record = .{};
    var sample: Snapshot = .{ .display = true, .tablet = false, .theme = .{ .app = true, .system = false } };
    try h.update(a, r.dispatcher(), sample, "UTF-8");
    try h.update(a, r.dispatcher(), .{}, "UTF-8");
    try h.update(a, r.dispatcher(), sample, "UTF-8");
    sample.tablet = true;
    sample.theme.?.system = true;
    sample.display = false;
    try h.update(a, r.dispatcher(), sample, "UTF-8");
    try h.update(a, r.dispatcher(), .{ .display = true }, "UTF-8");
    try testing.expectEqual(6, r.events.items.len);
    try r.expect(0, "OnTabletMode", true, &.{"0"});
    try r.expect(1, "OnDarkTheme", true, &.{ "1", "0" });
    try r.expect(2, "OnDisplayPowerStatus", false, &.{"0"});
    try r.expect(3, "OnTabletMode", false, &.{"1"});
    try r.expect(4, "OnDarkTheme", false, &.{ "1", "1" });
    try r.expect(5, "OnDisplayPowerStatus", false, &.{"1"});
}

test "device snapshots coalesce duplicates, retain removed metadata and never expose control bytes or local authority" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var h: History = .{};
    var r: Record = .{};
    const mouse: Device = .{ .kind = "USB", .name = "M\x01ouse\r\nX", .maker = "𠀀", .file = "/dev/a" };
    const disk: Device = .{ .kind = "Disk", .name = "Drive", .maker = "Co", .file = "/dev/b" };
    try h.update(a, r.dispatcher(), .{ .devices = &.{disk} }, "Shift_JIS");
    try h.update(a, r.dispatcher(), .{ .devices = &.{ disk, mouse, mouse } }, "Shift_JIS");
    try h.update(a, r.dispatcher(), .{}, "Shift_JIS");
    try h.update(a, r.dispatcher(), .{ .devices = &.{ mouse, disk } }, "Shift_JIS");
    try h.update(a, r.dispatcher(), .{ .devices = &.{} }, "Shift_JIS");
    try h.update(a, r.dispatcher(), .{ .devices = &.{} }, "Shift_JIS");
    try testing.expectEqual(2, r.events.items.len);
    const packed_mouse = "USB\x01M ouse  X\x01\x01/dev/a";
    try r.expect(0, "OnDeviceArrival", false, &.{packed_mouse});
    try r.expect(1, "OnDeviceRemove", false, &.{ packed_mouse, "Disk\x01Drive\x01Co\x01/dev/b" });
    for (r.events.items) |ev| try testing.expect(ev.external and ev.confidential);
}
