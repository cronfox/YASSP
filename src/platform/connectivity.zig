//! Interface metadata only. Never resolve a host, initiate a connection or
//! infer Internet reachability. Keep the addresses private to this resident.
const std = @import("std");
const t = @import("../live_types.zig");
const Allocator = std.mem.Allocator;
const Ip6 = std.Io.net.Ip6Address;
const Ip4 = std.Io.net.Ip4Address;
const Link = enum { none, unknown, other, wimax, cellular, wifi, ethernet };

fn v4(addr: [4]u8) [16]u8 {
    return Ip6.fromIp4(.{ .bytes = addr, .port = 0 }).bytes;
}

const Snapshot = struct {
    link: Link = .none,
    bps: u64 = 0,
    cost: enum { unknown, unrestricted, fixed, variable } = .unknown,
    addresses: [64][16]u8 = undefined,
    count: usize = 0,

    fn add(self: *Snapshot, ip: [16]u8) void {
        var i: usize = 0;
        while (i < self.count) : (i += 1) switch (std.mem.order(u8, &ip, &self.addresses[i])) {
            .eq => return,
            .lt => break,
            .gt => {},
        };
        if (i == self.addresses.len) return;
        self.count = @min(self.count + 1, self.addresses.len);
        @memmove(self.addresses[i + 1 .. self.count], self.addresses[i .. self.count - 1]);
        self.addresses[i] = ip;
    }

    fn prefer(self: *Snapshot, link: Link, speed: u64) void {
        if (@backingInt(link) > @backingInt(self.link) or (link == self.link and speed > self.bps)) {
            self.link = link;
            self.bps = speed;
        }
    }

    fn same(self: *const Snapshot, other: *const Snapshot) bool {
        return self.link == other.link and self.cost == other.cost and self.bps == other.bps and
            self.count == other.count and std.mem.eql(u8, std.mem.sliceAsBytes(self.addresses[0..self.count]), std.mem.sliceAsBytes(other.addresses[0..other.count]));
    }

    fn list(self: *const Snapshot, a: Allocator) !t.Bytes {
        var out: std.ArrayList(u8) = .empty;
        for (self.addresses[0..self.count], 0..) |ip, i| {
            if (i != 0) try out.append(a, 1);
            if (Ip4.fromIp6(.{ .bytes = ip, .port = 0 })) |addr| {
                try out.print(a, "{d}.{d}.{d}.{d}", .{ addr.bytes[0], addr.bytes[1], addr.bytes[2], addr.bytes[3] });
            } else try out.print(a, "{f}", .{Ip6.Unresolved{ .bytes = ip, .interface_name = null }});
        }
        return out.items;
    }
};

pub const History = struct {
    previous: ?Snapshot = null,

    fn update(self: *History, a: Allocator, value: ?Snapshot, initial: bool) !?t.Event {
        const sample = value orelse if (initial) Snapshot{ .link = .unknown } else return null;
        if (self.previous) |*old| if (old.same(&sample)) return null;
        const speed = try std.fmt.allocPrint(a, "{d}", .{@as(f64, @floatFromInt(sample.bps)) / 8_000_000.0});
        const args = try a.dupe(?t.Bytes, &.{
            if (sample.count > 0) "online" else "offline",
            try sample.list(a),
            @tagName(sample.link),
            speed,
            speed,
            @tagName(sample.cost),
        });
        self.previous = sample;
        return .{ .id = "OnNetworkStatusChange", .notify = initial, .refs = args, .confidential = true };
    }

    pub fn poll(self: *History, io: std.Io, a: Allocator, d: t.Dispatcher, initial: bool) !void {
        const sample = switch (@import("builtin").os.tag) {
            .linux => linuxSnapshot(io),
            .windows => try windowsSnapshot(a),
            else => null,
        };
        const event = try self.update(a, sample, initial) orelse return;
        _ = try d.send(a, event);
    }
};

const SockAddr = extern struct {
    family: u16,
    port: u16,
    v4_or_flow: [4]u8,
    ip6: [16]u8,

    fn ip(self: *const SockAddr, family6: u16) ?[16]u8 {
        if (self.family == 2) return v4(self.v4_or_flow);
        return if (self.family == family6) self.ip6 else null;
    }
};

const IfAddr = extern struct {
    next: ?*IfAddr,
    name: [*:0]const u8,
    flags: c_uint,
    address: ?*SockAddr,
};
extern "c" fn getifaddrs(*?*IfAddr) c_int;
extern "c" fn freeifaddrs(*IfAddr) void;

fn linuxSnapshot(io: std.Io) ?Snapshot {
    var first: ?*IfAddr = null;
    if (getifaddrs(&first) != 0) return null;
    defer if (first) |head| freeifaddrs(head);
    var result: Snapshot = .{};
    var next = first;
    while (next) |iface| : (next = iface.next) {
        // IFF_UP | IFF_RUNNING; exclude loopback, not just 127.0.0.1.
        if (iface.flags & 0x49 != 0x41) continue;
        const ip = (iface.address orelse continue).ip(10) orelse continue;
        const name = std.mem.span(iface.name);
        if (std.mem.findScalar(u8, name, '/') != null) continue;
        var buf: [96]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "/sys/class/net/{s}", .{name}) catch continue;
        var sys = std.Io.Dir.cwd().openDir(io, path, .{}) catch null;
        defer if (sys) |*dir| dir.close(io);
        linuxInterface(io, sys, name, ip, &result);
    }
    return result;
}

fn linuxInterface(io: std.Io, sys: ?std.Io.Dir, name: t.Bytes, ip: [16]u8, result: *Snapshot) void {
    // Host addresses may be assigned to a bridge instead of a physical
    // member. Link classification must not remove those addresses.
    result.add(ip);
    const starts = std.mem.startsWith;
    const link: Link = if (starts(u8, name, "ww") or starts(u8, name, "ppp"))
        .cellular
    else if (starts(u8, name, "wmx"))
        .wimax
    else if (starts(u8, name, "wl") or (sys != null and exists(io, sys.?, "wireless")))
        .wifi
    else if (starts(u8, name, "eth") or starts(u8, name, "en") or (sys != null and (exists(io, sys.?, "device") or exists(io, sys.?, "bridge"))))
        .ethernet
    else
        .other;
    result.prefer(link, if (sys) |dir| linkSpeed(io, dir) else 0);
}

fn linkSpeed(io: std.Io, dir: std.Io.Dir) u64 {
    const file = dir.openFile(io, "speed", .{}) catch return 0;
    defer file.close(io);
    var data: [32]u8 = undefined;
    // sysfs can return EINVAL for an interface without ethtool support.
    // Zig's generic file readers treat that errno as a programming error.
    const linux = std.os.linux;
    const len = switch (@import("builtin").os.tag) {
        .linux => while (true) {
            const n = linux.read(file.handle, &data, data.len);
            switch (linux.errno(n)) {
                .SUCCESS => break n,
                .INTR => continue,
                else => return 0,
            }
        },
        else => file.readStreaming(io, &.{&data}) catch return 0,
    };
    const mbps = std.fmt.parseUnsigned(u32, std.mem.trim(u8, data[0..len], " \n"), 10) catch return 0;
    return if (mbps == std.math.maxInt(u32)) 0 else @as(u64, mbps) * 1_000_000;
}

fn exists(io: std.Io, dir: std.Io.Dir, name: t.Bytes) bool {
    dir.access(io, name, .{}) catch return false;
    return true;
}

// Public prefixes through SOCKADDR and ReceiveLinkSpeed (Vista and later).
const Unicast = extern struct {
    header: u64,
    next: ?*Unicast,
    address: ?*SockAddr,
    size: i32,
};
const Adapter = extern struct {
    header: u64,
    next: ?*Adapter,
    name: usize,
    addresses: ?*Unicast,
    skipped: [6]usize,
    physical: [8]u8,
    physical_length: u32,
    flags: u32,
    mtu: u32,
    kind: u32,
    state: u32,
    index6: u32,
    zone: [16]u32,
    prefix: usize,
    tx: u64,
    rx: u64,
};

fn windowsSnapshot(a: Allocator) !?Snapshot {
    const win = @import("os_windows.zig");
    const dll = win.system("iphlpapi.dll") orelse return null;
    defer dll.close();
    const adapters = dll.lookup(*const fn (u32, u32, ?*anyopaque, *Adapter, *u32) callconv(.winapi) u32, "GetAdaptersAddresses") orelse return null;
    var storage: [16 * 1024]u8 align(@alignOf(Adapter)) = undefined;
    var size: u32 = storage.len;
    var first: *Adapter = @ptrCast(&storage);
    var rc = adapters(0, 0x1e, null, first, &size);
    if (rc == 111 and size <= 1024 * 1024) {
        const larger = try a.alignedAlloc(u8, .of(Adapter), size);
        first = @ptrCast(larger.ptr);
        rc = adapters(0, 0x1e, null, first, &size);
    }
    if (rc == 232) return .{}; // ERROR_NO_DATA
    if (rc != 0) return null;
    var result: Snapshot = .{};
    var next: ?*Adapter = first;
    while (next) |entry| : (next = entry.next) {
        if (entry.state != 1 or entry.kind == 24 or entry.kind == 131) continue;
        const link: Link = switch (entry.kind) {
            6 => .ethernet,
            71 => .wifi,
            23, 243, 244 => .cellular,
            237 => .wimax,
            else => .other,
        };
        var unicast = entry.addresses;
        while (unicast) |u| : (unicast = u.next) {
            const ip = (u.address orelse continue).ip(23) orelse continue;
            result.add(ip);
            result.prefer(link, if (entry.rx == std.math.maxInt(u64)) 0 else entry.rx);
        }
    }
    const Hint = extern struct { level: u32, cost: u32, flags: [4]u8 };
    if (dll.lookup(*const fn (*Hint) callconv(.winapi) u32, "GetNetworkConnectivityHint")) |get| {
        var hint: Hint = undefined;
        if (get(&hint) == 0) result.cost = switch (hint.cost) {
            1 => .unrestricted,
            2 => .fixed,
            3 => .variable,
            else => .unknown,
        };
    }
    return result;
}

test "connectivity keeps addresses assigned to a Linux bridge without a sysfs device" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    try tmp.dir.createDir(io, "bridge", .default_dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "speed", .data = "1000\n" });
    var sample: Snapshot = .{};
    linuxInterface(io, tmp.dir, "br0", v4(.{ 192, 0, 2, 30 }), &sample);
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    var history: History = .{};
    const event = (try history.update(pool.allocator(), sample, true)).?;
    try std.testing.expectEqualStrings("online", event.refs[0].?);
    try std.testing.expectEqualStrings("192.0.2.30", event.refs[1].?);
    try std.testing.expectEqualStrings("ethernet", event.refs[2].?);
    try std.testing.expectEqualStrings("125", event.refs[3].?);
}

test "connectivity keeps an online interface when sysfs rejects the speed read with EINVAL" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    // The kernel exposes a speed file even for loopback, which has no link
    // speed. Use only that attribute, not any of the host's IP addresses.
    const dir = std.Io.Dir.openDirAbsolute(io, "/sys/class/net/lo", .{}) catch return error.SkipZigTest;
    defer dir.close(io);
    const file = dir.openFile(io, "speed", .{}) catch return error.SkipZigTest;
    defer file.close(io);
    const linux = std.os.linux;
    var buf: [32]u8 = undefined;
    if (linux.errno(linux.read(file.handle, &buf, buf.len)) != .INVAL) return error.SkipZigTest;

    var sample: Snapshot = .{};
    linuxInterface(io, dir, "eth0", v4(.{ 192, 0, 2, 17 }), &sample);
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    var history: History = .{};
    const event = (try history.update(pool.allocator(), sample, true)).?;
    try std.testing.expectEqualStrings("online", event.refs[0].?);
    try std.testing.expectEqualStrings("192.0.2.17", event.refs[1].?);
    try std.testing.expectEqualStrings("ethernet", event.refs[2].?);
    try std.testing.expectEqualStrings("0", event.refs[3].?);
    try std.testing.expectEqualStrings("0", event.refs[4].?);
}

test "connectivity issues exactly one initial NOTIFY, then private GET on address, link and cost changes" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var history: History = .{};
    var initial: Snapshot = .{};
    initial.add(v4(.{ 192, 0, 2, 20 }));
    initial.add(v4(.{ 192, 0, 2, 1 }));
    initial.add(v4(.{ 192, 0, 2, 20 }));
    initial.link = .wifi;
    initial.bps = 100_000_000;
    const boot = (try history.update(a, initial, true)).?;
    try std.testing.expect(boot.notify and boot.confidential);
    try std.testing.expectEqualStrings("OnNetworkStatusChange", boot.id);
    for (boot.refs, [_][]const u8{ "online", "192.0.2.1\x01192.0.2.20", "wifi", "12.5", "12.5", "unknown" }) |got, want| try std.testing.expectEqualStrings(want, got.?);
    try std.testing.expect(try history.update(a, null, false) == null);
    try std.testing.expect(try history.update(a, initial, false) == null);
    initial.cost = .fixed;
    const cost = (try history.update(a, initial, false)).?;
    try std.testing.expect(!cost.notify and cost.confidential);
    try std.testing.expectEqualStrings("fixed", cost.refs[5].?);
    initial.add((try std.Io.net.Ip6Address.parse("2001:db8::1", 0)).bytes);
    const changed = (try history.update(a, initial, false)).?;
    try std.testing.expectEqualStrings("192.0.2.1\x01192.0.2.20\x012001:db8::1", changed.refs[1].?);
    const offline = (try history.update(a, .{}, false)).?;
    try std.testing.expect(!offline.notify);
    try std.testing.expectEqualStrings("offline", offline.refs[0].?);
    try std.testing.expectEqualStrings("none", offline.refs[2].?);
}

test "connectivity startup without native data reports unknown once and never turns transient failures into disconnects" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var history: History = .{};
    const start = (try history.update(a, null, true)).?;
    try std.testing.expect(start.notify);
    try std.testing.expectEqualStrings("unknown", start.refs[2].?);
    try std.testing.expect(!(try history.update(a, .{}, false)).?.notify);
    try std.testing.expect(try history.update(a, null, false) == null);
}
