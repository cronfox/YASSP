const std = @import("std");
const p = @import("power.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;

pub const Source = struct {
    desktop: ?Desktop,
    dark: ?bool = null,
    tablet: ?bool = null,

    pub fn init() Source {
        return .{ .desktop = Desktop.init() catch null };
    }

    pub fn deinit(self: *Source) void {
        if (self.desktop) |*desktop| desktop.deinit();
    }

    pub fn snapshot(self: *Source, io: Io, a: Allocator) p.Snapshot {
        const root = Io.Dir.cwd();
        var battery = supplies(io, root, "/sys/class/power_supply") catch null;
        if (battery) |*b| {
            var buf: [64]u8 = undefined;
            b.saving = same(read(io, root, "/sys/firmware/acpi/platform_profile", &buf), "low-power");
        }
        if (self.desktop) |*desktop| desktop.sample(io, &self.dark, &self.tablet);
        const dark = self.dark orelse false;
        return .{
            .battery = battery,
            .display = display(io, root, "/proc/acpi/button/lid", "/sys/class/drm"),
            .tablet = self.tablet orelse false,
            .theme = .{ .app = if (std.c.getenv("GTK_THEME")) |name| std.ascii.findIgnoreCase(std.mem.span(name), "dark") != null else dark, .system = dark },
            .devices = inventory(io, a, root) catch null,
        };
    }
};

/// Read the desktop portal's color preference and KWin's tablet-mode
/// property. Never activate a service, launch a helper or open input devices.
const Desktop = struct {
    const Bus = opaque {};
    const Message = opaque {};
    const Z = [*:0]const u8;
    const Api = struct {
        open_user: *const fn (**Bus) callconv(.c) c_int,
        close: *const fn (*Bus) callconv(.c) void,
        unref: *const fn (*Bus) callconv(.c) ?*Bus,
        process: *const fn (*Bus, *?*Message) callconv(.c) c_int,
        wait: *const fn (*Bus, u64) callconv(.c) c_int,
        send: *const fn (*Bus, *Message, *u64) callconv(.c) c_int,
        message_new_method_call: *const fn (*Bus, **Message, Z, Z, Z, Z) callconv(.c) c_int,
        message_set_auto_start: *const fn (*Message, c_int) callconv(.c) c_int,
        message_append_basic: *const fn (*Message, u8, *const anyopaque) callconv(.c) c_int,
        message_unref: *const fn (*Message) callconv(.c) ?*Message,
        message_get_reply_cookie: *const fn (*Message, *u64) callconv(.c) c_int,
        message_enter_container: *const fn (*Message, u8, ?Z) callconv(.c) c_int,
        message_read_basic: *const fn (*Message, u8, *anyopaque) callconv(.c) c_int,
    };

    lib: std.DynLib,
    api: Api,
    bus: ?*Bus = null,

    fn init() !Desktop {
        if (std.c.getenv("DBUS_SESSION_BUS_ADDRESS")) |address| {
            var transports = std.mem.tokenizeScalar(u8, std.mem.span(address), ';');
            while (transports.next()) |transport| {
                if (!std.mem.startsWith(u8, transport, "unix:")) return error.NoSessionBus;
            }
        } else if (std.c.getenv("XDG_RUNTIME_DIR") == null) return error.NoSessionBus;
        var lib = try std.DynLib.open("libsystemd.so.0");
        errdefer lib.close();
        var api: Api = undefined;
        inline for (comptime std.meta.fieldNames(Api)) |name| {
            @field(api, name) = lib.lookup(@FieldType(Api, name), "sd_bus_" ++ name) orelse return error.NoSessionBus;
        }
        return .{ .lib = lib, .api = api };
    }

    fn disconnect(self: *Desktop) void {
        if (self.bus) |bus| {
            self.api.close(bus);
            _ = self.api.unref(bus);
            self.bus = null;
        }
    }

    fn deinit(self: *Desktop) void {
        self.disconnect();
        self.lib.close();
    }

    fn query(self: *Desktop, dest: Z, path: Z, iface: Z, method: Z, namespace: Z, key: Z) !u64 {
        var msg: *Message = undefined;
        if (self.api.message_new_method_call(self.bus.?, &msg, dest, path, iface, method) < 0) return error.BusFailure;
        defer _ = self.api.message_unref(msg);
        if (self.api.message_set_auto_start(msg, 0) < 0 or
            self.api.message_append_basic(msg, 's', namespace) < 0 or
            self.api.message_append_basic(msg, 's', key) < 0) return error.BusFailure;
        var cookie: u64 = undefined;
        if (self.api.send(self.bus.?, msg, &cookie) < 0) return error.BusFailure;
        return cookie;
    }

    fn sample(self: *Desktop, io: Io, dark: *?bool, tablet: *?bool) void {
        self.collect(io, dark, tablet) catch self.disconnect();
    }

    fn collect(self: *Desktop, io: Io, dark: *?bool, tablet: *?bool) !void {
        const deadline = Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromMilliseconds(100) });
        if (self.bus == null) {
            var bus: *Bus = undefined;
            if (self.api.open_user(&bus) < 0) return error.NoSessionBus;
            self.bus = bus;
        }
        const color = try self.query("org.freedesktop.portal.Desktop", "/org/freedesktop/portal/desktop", "org.freedesktop.portal.Settings", "Read", "org.freedesktop.appearance", "color-scheme");
        const mode = try self.query("org.kde.KWin", "/org/kde/KWin/TabletModeManager", "org.freedesktop.DBus.Properties", "Get", "org.kde.KWin.TabletModeManager", "tabletMode");
        var pending: usize = 2;
        while (pending > 0) {
            const left = deadline.durationFromNow(io).raw.toMicroseconds();
            if (left <= 0) return error.Timeout;
            var message: ?*Message = null;
            const rc = self.api.process(self.bus.?, &message);
            if (rc < 0) return error.BusFailure;
            if (rc == 0) {
                if (self.api.wait(self.bus.?, @intCast(left)) < 0) return error.BusFailure;
                continue;
            }
            const msg = message orelse continue;
            defer _ = self.api.message_unref(msg);
            var cookie: u64 = undefined;
            if (self.api.message_get_reply_cookie(msg, &cookie) < 0 or (cookie != color and cookie != mode)) continue;
            pending -= 1;
            if (self.api.message_enter_container(msg, 'v', null) <= 0) continue;
            if (cookie == color) {
                // Settings.Read wraps its value in an extra variant on v1.
                _ = self.api.message_enter_container(msg, 'v', "u");
                var value: u32 = undefined;
                if (self.api.message_read_basic(msg, 'u', &value) > 0) dark.* = value == 1;
            } else {
                var value: c_int = undefined;
                if (self.api.message_read_basic(msg, 'b', &value) > 0) tablet.* = value != 0;
            }
        }
    }
};

fn read(io: Io, dir: Io.Dir, path: Bytes, buf: []u8) Bytes {
    const bytes = dir.readFile(io, path, buf) catch return "";
    if (bytes.len == buf.len) return "";
    return std.mem.trim(u8, bytes, " \r\n\t");
}

fn same(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn field(data: Bytes, comptime key: Bytes) Bytes {
    var lines = std.mem.splitScalar(u8, data, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, key ++ "=")) return line[key.len + 1 ..];
    }
    return "";
}

fn property(data: Bytes, comptime key: Bytes) Bytes {
    return field(data, "POWER_SUPPLY_" ++ key);
}

fn number(data: Bytes, comptime key: Bytes) ?u32 {
    return std.fmt.parseUnsigned(u32, property(data, key), 10) catch null;
}

const Packs = struct {
    count: u32 = 0,
    external: bool = false,
    charging: bool = false,
    discharging: bool = false,
    backup: bool = false,
    known: u32 = 0,
    total: u64 = 0,
    energy: u64 = 0,
    full: u64 = 0,
    power: u64 = 0,
    weighted: bool = true,
    seconds: ?u32 = null,

    fn add(self: *Packs, data: Bytes) !void {
        const kind = property(data, "TYPE");
        if (kind.len == 0) return error.MissingType;
        if (same(property(data, "SCOPE"), "Device") or same(property(data, "PRESENT"), "0")) return;
        if (!same(kind, "Battery") and !same(kind, "UPS")) {
            self.external = self.external or (number(data, "ONLINE") orelse 0) != 0;
            return;
        }
        const status = property(data, "STATUS");
        self.count += 1;
        self.charging = self.charging or same(status, "Charging");
        self.discharging = self.discharging or same(status, "Discharging");
        self.backup = self.backup or (same(kind, "UPS") and same(status, "Discharging"));
        self.seconds = number(data, "TIME_TO_EMPTY_NOW") orelse number(data, "TIME_TO_EMPTY_AVG");
        const now = number(data, "ENERGY_NOW");
        const full = number(data, "ENERGY_FULL") orelse 0;
        if (now != null and full > 0) {
            self.energy += now.?;
            self.full += full;
            self.power += number(data, "POWER_NOW") orelse 0;
        } else {
            self.weighted = false;
            // Charge/current have the same ratio as energy/power for one
            // pack, but cannot be added across packs of different voltages.
            const charge = number(data, "CHARGE_NOW");
            const rate = number(data, "CURRENT_NOW") orelse 0;
            if (self.seconds == null and charge != null and rate > 0)
                self.seconds = remaining(charge.?, rate);
        }
        // Keep the unweighted percentage for every pack. A later pack may
        // lack energy units, making the weighted aggregate unusable.
        const ratio = number(data, "CAPACITY") orelse blk: {
            if (now != null and full > 0) break :blk @min(100, @as(u64, now.?) * 100 / full);
            const charge = number(data, "CHARGE_NOW") orelse return;
            const max = number(data, "CHARGE_FULL") orelse return;
            if (max == 0) return;
            break :blk @as(u64, charge) * 100 / max;
        };
        if (ratio <= 100) {
            self.total += ratio;
            self.known += 1;
        }
    }

    fn remaining(energy: u64, rate: u64) ?u32 {
        return std.math.cast(u32, energy * 3600 / rate);
    }

    fn finish(self: Packs) p.Battery {
        const offline = !self.external and !self.charging and self.discharging;
        const weighted = self.weighted and self.full > 0;
        return .{
            .source = if (!offline) .online else if (self.backup) .backup else .offline,
            .present = self.count != 0,
            .charging = self.charging,
            .percent = if (weighted) @intCast(@min(100, self.energy * 100 / self.full)) else if (self.known > 0) @intCast(self.total / self.known) else null,
            .seconds = if (!offline) null else if (self.count == 1 and self.seconds != null) self.seconds else if (weighted and self.power > 0) remaining(self.energy, self.power) else null,
        };
    }
};

fn supplies(io: Io, root: Io.Dir, path: Bytes) !p.Battery {
    const dir = try root.openDir(io, path, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var packs: Packs = .{};
    while (try it.next(io)) |entry| {
        const supply = try dir.openDir(io, entry.name, .{});
        defer supply.close(io);
        var buf: [8192]u8 = undefined;
        try packs.add(try supply.readFile(io, "uevent", &buf));
    }
    return packs.finish();
}

fn lidOpen(io: Io, root: Io.Dir, path: Bytes) ?bool {
    const dir = root.openDir(io, path, .{ .iterate = true }) catch return null;
    defer dir.close(io);
    var it = dir.iterate();
    while (it.next(io) catch null) |entry| {
        const lid = dir.openDir(io, entry.name, .{}) catch continue;
        defer lid.close(io);
        var buf: [128]u8 = undefined;
        const state = read(io, lid, "state", &buf);
        if (std.mem.endsWith(u8, state, "closed")) return false;
        if (std.mem.endsWith(u8, state, "open")) return true;
    }
    return null;
}

fn display(io: Io, root: Io.Dir, lid: Bytes, drm: Bytes) ?bool {
    const opened = lidOpen(io, root, lid);
    if (opened == false) return false;
    const dir = root.openDir(io, drm, .{ .iterate = true }) catch return opened;
    defer dir.close(io);
    var it = dir.iterate();
    var active: ?bool = null;
    while (it.next(io) catch return null) |entry| {
        if (std.mem.findScalar(u8, entry.name, '-') == null) continue;
        const connector = dir.openDir(io, entry.name, .{}) catch continue;
        defer connector.close(io);
        var buf: [64]u8 = undefined;
        if (!same(read(io, connector, "status", &buf), "connected")) continue;
        const dpms = read(io, connector, "dpms", &buf);
        if (same(dpms, "On")) return true;
        if (same(dpms, "Off") or same(dpms, "Standby") or same(dpms, "Suspend")) active = false;
    }
    return active orelse opened;
}

fn inventory(io: Io, a: Allocator, root: Io.Dir) ![]const p.Device {
    var devices: std.ArrayList(p.Device) = .empty;
    try usb(io, a, root, "/sys/bus/usb/devices", &devices);
    try removable(io, a, root, "/sys/class/block", &devices);
    return devices.items;
}

fn removable(io: Io, a: Allocator, root: Io.Dir, path: Bytes, devices: *std.ArrayList(p.Device)) !void {
    const dir = root.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        if (!std.mem.startsWith(u8, entry.name, "sd") and !std.mem.startsWith(u8, entry.name, "mmcblk") and !std.mem.startsWith(u8, entry.name, "sr")) continue;
        const disk = try dir.openDir(io, entry.name, .{});
        defer disk.close(io);
        var buf: [512]u8 = undefined;
        if (!same(read(io, disk, "removable", &buf), "1") or read(io, disk, "partition", &buf).len != 0) continue;
        if (devices.items.len == p.max_devices) return error.TooManyDevices;
        const model = read(io, disk, "device/model", &buf);
        const name = try a.dupe(u8, if (model.len > 0) model else read(io, disk, "device/name", &buf));
        try devices.append(a, .{
            .kind = "Disk",
            .file = try std.mem.concat(a, u8, &.{ "/dev/", entry.name }),
            .name = name,
            .maker = try a.dupe(u8, read(io, disk, "device/vendor", &buf)),
        });
    }
}

fn usb(io: Io, a: Allocator, root: Io.Dir, path: Bytes, devices: *std.ArrayList(p.Device)) !void {
    const dir = root.openDir(io, path, .{ .iterate = true }) catch |err| switch (err) {
        error.FileNotFound => return,
        else => return err,
    };
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        // Only physical devices, not host controllers, interface nodes or
        // their per-interface children. Never read serial numbers.
        if (std.mem.findScalar(u8, entry.name, '-') == null or std.mem.findScalar(u8, entry.name, ':') != null) continue;
        const node = try dir.openDir(io, entry.name, .{});
        defer node.close(io);
        var buf: [4096]u8 = undefined;
        const data = try node.readFile(io, "uevent", &buf);
        const name = field(data, "DEVNAME");
        if (!same(field(data, "DEVTYPE"), "usb_device") or !std.mem.startsWith(u8, name, "bus/usb/")) continue;
        if (devices.items.len == p.max_devices) return error.TooManyDevices;
        const file = try std.mem.concat(a, u8, &.{ "/dev/", name });
        const product = try a.dupe(u8, read(io, node, "product", &buf));
        const maker = try a.dupe(u8, read(io, node, "manufacturer", &buf));
        try devices.append(a, .{ .kind = "USB", .name = product, .maker = maker, .file = file });
    }
}

test "Linux power supply excludes peripheral batteries, weights packs and does not mistake an absent pack for zero" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    for ([_]Bytes{ "BAT0", "BAT1", "AC", "mouse" }) |dir| try tmp.dir.createDirPath(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "BAT0/uevent", .data = "POWER_SUPPLY_TYPE=Battery\nPOWER_SUPPLY_PRESENT=0\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "BAT1/uevent", .data = "POWER_SUPPLY_TYPE=Battery\nPOWER_SUPPLY_PRESENT=0\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "AC/uevent", .data = "POWER_SUPPLY_TYPE=Mains\nPOWER_SUPPLY_ONLINE=1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "mouse/uevent", .data = "POWER_SUPPLY_TYPE=Battery\nPOWER_SUPPLY_SCOPE=Device\nPOWER_SUPPLY_CAPACITY=3\n" });
    const empty = try supplies(io, tmp.dir, ".");
    try testing.expect(!empty.present and empty.source == .online);
    try tmp.dir.writeFile(io, .{ .sub_path = "AC/uevent", .data = "POWER_SUPPLY_TYPE=Mains\nPOWER_SUPPLY_ONLINE=0\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "BAT0/uevent", .data = "POWER_SUPPLY_TYPE=Battery\nPOWER_SUPPLY_STATUS=Discharging\nPOWER_SUPPLY_CAPACITY=25\nPOWER_SUPPLY_ENERGY_FULL=40000000\nPOWER_SUPPLY_ENERGY_NOW=10000000\nPOWER_SUPPLY_POWER_NOW=5000000\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "BAT1/uevent", .data = "POWER_SUPPLY_TYPE=Battery\nPOWER_SUPPLY_STATUS=Discharging\nPOWER_SUPPLY_CAPACITY=100\nPOWER_SUPPLY_ENERGY_FULL=20000000\nPOWER_SUPPLY_ENERGY_NOW=20000000\nPOWER_SUPPLY_POWER_NOW=5000000\n" });
    const battery = try supplies(io, tmp.dir, ".");
    try testing.expect(battery.present and !battery.charging and battery.source == .offline);
    try testing.expectEqual(50, battery.percent);
    try testing.expectEqual(10800, battery.seconds);
}

test "Linux mixed energy-only and capacity-only packs do not misreport a critical percentage" {
    const energy = "POWER_SUPPLY_TYPE=Battery\nPOWER_SUPPLY_ENERGY_NOW=45000000\nPOWER_SUPPLY_ENERGY_FULL=50000000\n";
    const capacity = "POWER_SUPPLY_TYPE=Battery\nPOWER_SUPPLY_CAPACITY=4\n";
    for ([_]bool{ true, false }) |reverse| {
        var packs: Packs = .{};
        try packs.add(if (reverse) capacity else energy);
        try packs.add(if (reverse) energy else capacity);
        try testing.expectEqual(47, packs.finish().percent);
    }
}

test "Linux UPS and charging derive status and time without guessing at missing capacity" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "UPS");
    try tmp.dir.writeFile(io, .{ .sub_path = "UPS/uevent", .data = "POWER_SUPPLY_TYPE=UPS\nPOWER_SUPPLY_STATUS=Discharging\nPOWER_SUPPLY_TIME_TO_EMPTY_NOW=300\nPOWER_SUPPLY_CAPACITY=5\n" });
    const ups = try supplies(io, tmp.dir, ".");
    try testing.expect(ups.source == .backup and ups.percent == 5 and ups.seconds == 300);
    try tmp.dir.writeFile(io, .{ .sub_path = "UPS/uevent", .data = "POWER_SUPPLY_TYPE=UPS\nPOWER_SUPPLY_STATUS=Charging\nPOWER_SUPPLY_CAPACITY=101\n" });
    const charging = try supplies(io, tmp.dir, ".");
    try testing.expect(charging.source == .online and charging.charging and charging.percent == null and charging.seconds == null);
}

test "Linux removable media use the disk, never its partitions, fixed disks or volume labels" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    for ([_]Bytes{ "sda", "sda1", "mmcblk0" }) |name| {
        var buf: [128]u8 = undefined;
        try tmp.dir.createDirPath(io, try std.fmt.bufPrint(&buf, "{s}/device", .{name}));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "sda/removable", .data = "0\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "sda1/partition", .data = "1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "mmcblk0/removable", .data = "1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "mmcblk0/device/name", .data = "SD card\n" });
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var list: std.ArrayList(p.Device) = .empty;
    try removable(io, a, tmp.dir, ".", &list);
    try testing.expectEqual(1, list.items.len);
    try testing.expectEqualStrings("/dev/mmcblk0", list.items[0].file);
    try testing.expectEqualStrings("SD card", list.items[0].name);
}

test "Linux closed lid overrides a powered display and USB enumeration skips interfaces and serials" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    for ([_]Bytes{ "lid/LID", "drm/card0-eDP", "usb/1-1", "usb/1-1:1.0" }) |dir| try tmp.dir.createDirPath(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "lid/LID/state", .data = "state:    closed\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "drm/card0-eDP/dpms", .data = "On\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "drm/card0-eDP/status", .data = "connected\n" });
    try testing.expectEqual(false, display(io, tmp.dir, "lid", "drm"));
    try tmp.dir.writeFile(io, .{ .sub_path = "lid/LID/state", .data = "state:    open\n" });
    try testing.expectEqual(true, display(io, tmp.dir, "lid", "drm"));
    try tmp.dir.writeFile(io, .{ .sub_path = "drm/card0-eDP/dpms", .data = "Off\n" });
    try testing.expectEqual(false, display(io, tmp.dir, "lid", "drm"));
    try tmp.dir.writeFile(io, .{ .sub_path = "usb/1-1/uevent", .data = "DEVNAME=bus/usb/001/002\nDEVTYPE=usb_device\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "usb/1-1/product", .data = "Camera\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "usb/1-1/manufacturer", .data = "Company\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "usb/1-1/serial", .data = "never send" });
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    var list: std.ArrayList(p.Device) = .empty;
    try usb(io, pool.allocator(), tmp.dir, "usb", &list);
    const devices = list.items;
    try testing.expectEqual(1, devices.len);
    try testing.expectEqualStrings("Camera", devices[0].name);
    try testing.expectEqualStrings("Company", devices[0].maker);
    try testing.expectEqualStrings("/dev/bus/usb/001/002", devices[0].file);
}
