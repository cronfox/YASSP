const std = @import("std");
const builtin = @import("builtin");
const t = @import("live_types.zig");
const relay = @import("relay.zig");
const Io = std.Io;
const Address = Io.net.IpAddress;
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const testing = std.testing;

const query_ms = 4000;
const freshness_ms = 30_000;
const ntp_epoch = 2_208_988_800;

const Provider = struct {
    address: Address,
    correction: bool,
    name: [45]u8 = undefined,
    len: u8,

    fn server(self: *const Provider) Bytes {
        return self.name[0..self.len];
    }

    // Configuration is outside the Ghost. No implicit DNS, public pool,
    // command-line helper or server name from a SHIORI response.
    fn load(a: Allocator, host: Host) !Provider {
        const io = host.bridge.io;
        const dir = try Io.Dir.openDirAbsolute(io, host.bridge.config.base, .{ .follow_symlinks = false });
        defer dir.close(io);
        const path = ".yassp-sntp.json";
        const stat = try dir.statFile(io, path, .{ .follow_symlinks = false });
        if (stat.kind != .file or stat.nlink != 1 or stat.size > 8192) return error.InvalidProvider;
        const file = try dir.openFile(io, path, .{ .follow_symlinks = false });
        defer file.close(io);
        const opened = try file.stat(io);
        if (opened.kind != .file or opened.inode != stat.inode or opened.nlink != 1 or opened.size != stat.size) return error.InvalidProvider;
        var buf: [8193]u8 = undefined;
        const n = try file.readPositionalAll(io, &buf, 0);
        if (n != stat.size) return error.InvalidProvider;
        const Config = struct { ghost: Bytes, server: Bytes, port: u16 = 123, allow_correction: bool = false };
        const cfg = try std.json.parseFromSliceLeaky(Config, a, buf[0..n], .{});
        if (!std.fs.path.isAbsolute(cfg.ghost) or !@import("library.zig").samePath(cfg.ghost, host.ghost) or
            cfg.port == 0 or cfg.server.len > 45 or std.mem.findNone(u8, cfg.server, "0123456789abcdefABCDEF:.") != null)
            return error.InvalidProvider;
        const address = try Address.parse(cfg.server, cfg.port);
        switch (address) {
            .ip4 => |ip| if (ip.bytes[0] == 0 or ip.bytes[0] >= 224) return error.InvalidProvider,
            .ip6 => |ip| if (ip.isMultiCast() or std.mem.allEqual(u8, &ip.bytes, 0) or
                (std.mem.allEqual(u8, ip.bytes[0..10], 0) and std.mem.eql(u8, ip.bytes[10..12], "\xff\xff"))) return error.InvalidProvider,
        }
        var provider = Provider{ .address = address, .correction = cfg.allow_correction, .len = @intCast(cfg.server.len) };
        @memcpy(provider.name[0..provider.len], cfg.server);
        return provider;
    }

    fn current(self: *const Provider, a: Allocator, host: Host) bool {
        const other = Provider.load(a, host) catch return false;
        return self.address.eql(&other.address) and self.correction == other.correction and std.mem.eql(u8, self.server(), other.server());
    }
};

// Select the NTP era nearest the local clock using a signed modular
// difference. Keep the fractions until the final millisecond rounding.
fn timestamp(bytes: *const [8]u8, near: i64) !i64 {
    const stamp = std.mem.readInt(u64, bytes, .big);
    if (stamp == 0) return error.BadReply;
    const seconds = @divFloor(near, 1000);
    const pivot: u32 = @truncate(@as(u64, @bitCast(seconds + ntp_epoch)));
    const delta: i32 = @bitCast(@as(u32, @truncate(stamp >> 32)) -% pivot);
    const fraction: u32 = @truncate(stamp);
    return (seconds + delta) * 1_000_000 + @as(i64, @intCast((@as(u64, fraction) * 1_000_000) >> 32));
}

fn offset(packet: Bytes, nonce: *const [8]u8, sent: i64, received: i64) !i64 {
    if (packet.len != 48 or packet[0] >> 6 == 3 or packet[0] & 7 != 4 or
        (packet[0] & 0x38 != 0x20 and packet[0] & 0x38 != 0x18) or packet[1] == 0 or packet[1] > 15 or
        !std.mem.eql(u8, nonce, packet[24..32]) or received < sent or received - sent > query_ms) return error.BadReply;
    const t2 = try timestamp(packet[32..40], sent);
    const t3 = try timestamp(packet[40..48], received);
    if (t3 < t2 or t3 - t2 > (received - sent + 1) * 1000) return error.BadReply;
    const twice = (t2 - sent * 1000) + (t3 - received * 1000);
    return @divTrunc(twice + @as(i64, if (twice < 0) -1000 else 1000), 2000);
}

fn query(bridge: *relay.Bridge, done: *Io.Event, dest: Address) anyerror!Sample {
    const io = bridge.io;
    defer {
        done.set(io);
        bridge.wake.set(io);
    }
    const local: Address = switch (dest) {
        .ip4 => .{ .ip4 = .unspecified(0) },
        .ip6 => .{ .ip6 = .unspecified(0) },
    };
    const socket = try local.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer socket.close(io);
    var request: [48]u8 = @splat(0);
    request[0] = 0x23;
    // The server echoes the transmit field; keep actual T1 locally.
    try io.randomSecure(request[40..48]);
    const started = relay.time(io);
    const sent = Io.Clock.real.now(io).toMilliseconds();
    try socket.send(io, &dest, &request);
    var buf: [49]u8 = undefined;
    const response = try socket.receive(io, &buf);
    const received = Io.Clock.real.now(io).toMilliseconds();
    const now = relay.time(io);
    if (response.flags.trunc or !dest.eql(&response.from) or now -| started > query_ms or
        @abs(received - sent - @as(i64, @intCast(now -| started))) > 25) return error.BadReply;
    return .{ .local = received, .delta = try offset(response.data, request[40..48], sent, received), .at = now };
}

const WinTime = extern struct { year: u16, month: u16, weekday: u16, day: u16, hour: u16, minute: u16, second: u16, ms: u16 };
extern "kernel32" fn FileTimeToSystemTime(*const i64, *WinTime) callconv(.winapi) i32;
extern "kernel32" fn SystemTimeToTzSpecificLocalTime(?*const anyopaque, *const WinTime, *WinTime) callconv(.winapi) i32;
extern "ntdll" fn NtSetSystemTime(*const i64, ?*i64) callconv(.winapi) i32;

fn windowsTime(ms: i64) i64 {
    return (ms + 11_644_473_600_000) * 10_000;
}

fn calendar(a: Allocator, ms: i64, ex: bool) !Bytes {
    const parts: [6]i32 = if (builtin.os.tag == .windows) blk: {
        var utc: WinTime = undefined;
        var local: WinTime = undefined;
        if (FileTimeToSystemTime(&windowsTime(ms), &utc) == 0 or SystemTimeToTzSpecificLocalTime(null, &utc, &local) == 0)
            return error.LocalTimeUnavailable;
        break :blk .{ local.year, local.month, local.day, local.hour, local.minute, local.second };
    } else blk: {
        const tm = try @import("platform/system.zig").native.localTime(ms);
        break :blk .{ tm.year + 1900, tm.mon + 1, tm.mday, tm.hour, tm.min, tm.sec };
    };
    const args = .{ parts[0], parts[1], parts[2], parts[3], parts[4], parts[5] };
    const fmt = "{d},{d},{d},{d},{d},{d}";
    if (!ex) return a.print(fmt, args);
    return a.print(fmt ++ ",{d}", args ++ .{@mod(ms, 1000)});
}

// Use only rights already enabled on this process. In particular do not
// call a privilege-adjusting wrapper, polkit, a shell or a service manager.
fn setClock(ms: i64) bool {
    if (builtin.is_test) return false;
    return switch (builtin.os.tag) {
        .linux => std.os.linux.clock_settime(.REALTIME, &.{ .sec = @intCast(@divFloor(ms, 1000)), .nsec = @intCast(@mod(ms, 1000) * 1_000_000) }) == 0,
        .windows => NtSetSystemTime(&windowsTime(ms), null) == 0,
        else => false,
    };
}

const Sample = struct {
    local: i64,
    delta: i64,
    at: u64,

    fn fresh(self: Sample, now: u64, wall: i64) bool {
        if (now < self.at or now - self.at >= freshness_ms) return false;
        return @abs(wall - self.local - @as(i64, @intCast(now - self.at))) <= 50;
    }

    fn fields(self: Sample, a: Allocator, server: Bytes, ex: bool, corrected: bool) ![5]?Bytes {
        const magnitude = @abs(self.delta);
        const delta = if (ex or corrected) self.delta else @as(i64, @intCast(magnitude));
        const local = try calendar(a, self.local, ex);
        const remote = if (!ex and magnitude < 1000) local else try calendar(a, self.local + self.delta, ex);
        const seconds = if (ex)
            try a.print("{s}{d}.{d:0>3}", .{ if (delta < 0) @as(Bytes, "-") else "", magnitude / 1000, magnitude % 1000 })
        else
            try a.print("{d}", .{@divTrunc(delta, 1000)});
        return .{ server, remote, local, seconds, try a.print("{d}", .{delta}) };
    }

    fn report(self: Sample, a: Allocator, d: t.Dispatcher, server: Bytes, corrected: bool) !bool {
        var external = corrected;
        for ([_]bool{ true, false }) |ex| {
            const id: Bytes = if (corrected)
                (if (ex) "OnSNTPCorrectEx" else "OnSNTPCorrect")
            else
                (if (ex) "OnSNTPCompareEx" else "OnSNTPCompare");
            const fields_ = self.fields(a, server, ex, corrected) catch |err| switch (err) {
                error.LocalTimeUnavailable => {
                    try failure(a, d, server);
                    return false;
                },
                else => return err,
            };
            const answer = try send(a, d, id, &fields_, external);
            external = external or answer.external;
            if (answer.script) |text| if (text.len != 0) return !external;
        }
        return false;
    }
};

fn send(a: Allocator, d: t.Dispatcher, id: Bytes, refs: []const ?Bytes, external: bool) !t.Answer {
    return d.send(a, .{ .id = id, .refs = refs, .external = external, .confine_reply = true, .notranslate = true, .sender_type = "internal,sntp" });
}

fn failure(a: Allocator, d: t.Dispatcher, server: Bytes) !void {
    _ = try send(a, d, "OnSNTPFailure", &.{server}, true);
}

pub const Host = struct {
    bridge: *relay.Bridge,
    ghost: Bytes,
    generation: *const u64,
    dispatcher: t.Dispatcher,
};

const Ticket = struct {
    provider: Provider,
    generation: u64,
    expires: u64,
    phase: enum { connecting, querying, compared, correcting },
    sample: Sample = undefined,
};

/// One active operation per resident. The worker owns only a numeric address;
/// grants, SHIORI and clock changes stay on the interpreter thread.
pub const Manager = struct {
    active: ?Ticket = null,
    // A late \6 still needs E144 Reference0, never a sample or permission.
    expired: ?struct { generation: u64, name: [45]u8, len: u8 } = null,
    serial: u32 = 0,
    future: ?Io.Future(anyerror!Sample) = null,
    done: Io.Event = .unset,

    pub fn cancel(self: *Manager, io: Io) void {
        if (self.future) |*future| _ = future.cancel(io) catch {};
        self.future = null;
        self.active = null;
        self.expired = null;
    }

    pub fn turnPage(self: *Manager, previous: u64, current: u64) void {
        if (self.active) |*ticket| {
            if (ticket.generation == previous) ticket.generation = current;
        }
        if (self.expired) |*record| {
            if (record.generation == previous) record.generation = current;
        }
    }

    pub fn finishComparison(self: *Manager) void {
        self.expired = null;
        const ticket = self.active orelse return;
        if (ticket.phase == .compared) self.active = null;
    }

    fn ask(self: *Manager, a: Allocator, host: Host, ticket: Ticket) !void {
        const correction = ticket.phase == .correcting;
        const detail = if (correction) try a.print("\nΔ {d} ms", .{ticket.sample.delta}) else "";
        const target = try a.print("SNTP / UDP {f}{s}\nGhost: {f}", .{ ticket.provider.address, detail, std.zig.fmtString(host.ghost) });
        self.serial +%= 1;
        host.bridge.signal(a, .{ .kind = if (correction) .sntp_correct else .sntp_query, .scope = self.serial, .target = target }) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => return failure(a, host.dispatcher, ticket.provider.server()),
        };
        self.active = ticket;
    }

    pub fn begin(self: *Manager, a: Allocator, host: Host) !void {
        if (self.active != null) return;
        const provider = Provider.load(a, host) catch {
            _ = try send(a, host.dispatcher, "OnSNTPBegin", &.{""}, true);
            return failure(a, host.dispatcher, "");
        };
        _ = try send(a, host.dispatcher, "OnSNTPBegin", &.{provider.server()}, true);
        if (host.bridge.config.headless) return failure(a, host.dispatcher, provider.server());
        try self.ask(a, host, .{
            .provider = provider,
            .generation = host.generation.*,
            .expires = relay.time(host.bridge.io) +| 120_000,
            .phase = .connecting,
        });
    }

    pub fn correct(self: *Manager, a: Allocator, host: Host) !void {
        var ticket = self.active orelse {
            const record = self.expired orelse return failure(a, host.dispatcher, "");
            self.expired = null;
            return failure(a, host.dispatcher, if (record.generation == host.generation.*) record.name[0..record.len] else "");
        };
        if (ticket.phase != .compared or ticket.generation != host.generation.*) return failure(a, host.dispatcher, "");
        self.active = null;
        const io = host.bridge.io;
        if (!ticket.provider.correction or host.bridge.config.headless or !ticket.provider.current(a, host) or
            @abs(ticket.sample.delta) > std.time.ms_per_day or !ticket.sample.fresh(relay.time(io), Io.Clock.real.now(io).toMilliseconds()))
            return failure(a, host.dispatcher, ticket.provider.server());
        ticket.phase = .correcting;
        try self.ask(a, host, ticket);
    }

    pub fn decide(self: *Manager, a: Allocator, host: Host, serial: u32, allowed: bool) !void {
        var ticket = self.active orelse return;
        if (serial != self.serial or (ticket.phase != .connecting and ticket.phase != .correcting)) return;
        self.active = null;
        if (ticket.generation != host.generation.* or host.bridge.stop.isSet()) return;
        const io = host.bridge.io;
        const server = ticket.provider.server();
        if (!allowed or host.bridge.config.headless or !ticket.provider.current(a, host) or relay.time(io) >= ticket.expires)
            return failure(a, host.dispatcher, server);
        if (ticket.phase == .correcting) {
            const wall = Io.Clock.real.now(io).toMilliseconds();
            if (!ticket.sample.fresh(relay.time(io), wall) or !setClock(wall + ticket.sample.delta)) return failure(a, host.dispatcher, server);
            ticket.sample.local = wall;
            _ = try ticket.sample.report(a, host.dispatcher, server, true);
            return;
        }
        ticket.phase = .querying;
        ticket.expires = relay.time(io) +| query_ms;
        self.done.reset();
        self.future = io.concurrent(query, .{ host.bridge, &self.done, ticket.provider.address }) catch return failure(a, host.dispatcher, server);
        self.active = ticket;
    }

    pub fn poll(self: *Manager, a: Allocator, host: Host, now: u64) !void {
        var ticket = self.active orelse return;
        const io = host.bridge.io;
        if (ticket.generation != host.generation.* or host.bridge.stop.isSet()) return self.cancel(io);
        const server = ticket.provider.server();
        if (now >= ticket.expires) {
            self.cancel(io);
            if (ticket.phase == .compared) {
                self.expired = .{ .generation = ticket.generation, .name = ticket.provider.name, .len = ticket.provider.len };
            } else try failure(a, host.dispatcher, server);
            return;
        }
        if (ticket.phase != .querying or !self.done.isSet()) return;
        const result = self.future.?.await(io);
        self.future = null;
        self.active = null;
        ticket.sample = result catch return failure(a, host.dispatcher, server);
        if (!ticket.provider.current(a, host) or !ticket.sample.fresh(relay.time(io), Io.Clock.real.now(io).toMilliseconds()))
            return failure(a, host.dispatcher, server);
        if (try ticket.sample.report(a, host.dispatcher, server, false)) {
            ticket.phase = .compared;
            ticket.generation = host.generation.*;
            ticket.expires = ticket.sample.at +| freshness_ms;
            self.active = ticket;
        }
    }
};

test "SNTP measures four timestamps across the 2036 wrap and rejects mismatches, KoD and unsynchronized clocks" {
    var response: [48]u8 = @splat(0);
    response[0] = 0x24;
    response[1] = 2;
    const nonce = "12345678";
    @memcpy(response[24..32], nonce);
    // The server received at era rollover minus 125 ms, sent at +125 ms.
    std.mem.writeInt(u64, response[32..40], 0xffffffff_e0000000, .big);
    std.mem.writeInt(u64, response[40..48], 0x00000000_20000000, .big);
    const rollover: i64 = 2_085_978_496_000;
    try testing.expectEqual(250, try offset(&response, nonce, rollover - 500, rollover));
    try testing.expectEqual(-250, try offset(&response, nonce, rollover, rollover + 500));
    try testing.expectError(error.BadReply, offset(&response, "12345679", rollover, rollover + 500));
    try testing.expectError(error.BadReply, offset(response[0..47], nonce, rollover, rollover + 500));
    try testing.expectError(error.BadReply, offset(&response, nonce, rollover, rollover + 50));
    for ([_]usize{ 0, 0, 0, 1, 1, 40 }, [_]u8{ 0x23, 0xe4, 0x14, 0, 16, 1 }) |index, bad| {
        var copy = response;
        copy[index] = bad;
        try testing.expectError(error.BadReply, offset(&copy, nonce, rollover, rollover + 500));
    }
    @memset(response[40..48], 0);
    try testing.expectError(error.BadReply, offset(&response, nonce, rollover, rollover + 500));
}

test "SNTP corrected events use legacy only when Ex has no script; external responses cannot grant correction" {
    const Capture = struct {
        corrected: bool,
        speak: bool,
        calls: usize = 0,

        fn receive(ctx: *anyopaque, _: Allocator, ev: t.Event) !t.Answer {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const ids = if (self.corrected) [_]Bytes{ "OnSNTPCorrectEx", "OnSNTPCorrect" } else [_]Bytes{ "OnSNTPCompareEx", "OnSNTPCompare" };
            try testing.expectEqualStrings(ids[self.calls], ev.id);
            try testing.expectEqualStrings(if (self.calls == 0 or self.corrected) "-1250" else "1250", ev.refs[4].?);
            if (self.calls == 1) try testing.expect(ev.external);
            self.calls += 1;
            return .{ .external = true, .script = if (self.speak or self.calls == 2) "\\6" else null };
        }
    };
    const sample: Sample = .{ .local = 1_700_000_000_100, .delta = -1250, .at = 10 };
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    for ([_]bool{ true, false }) |corrected| {
        for ([_]bool{ true, false }) |speak| {
            var log: Capture = .{ .corrected = corrected, .speak = speak };
            try testing.expect(!try sample.report(pool.allocator(), .{ .context = &log, .call = Capture.receive }, "::1", corrected));
            try testing.expectEqual(if (speak) @as(usize, 1) else 2, log.calls);
        }
    }
}

test "SNTP legacy comparison is absolute, correction stays signed and only subsecond legacy times collapse" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const sample: Sample = .{ .local = 1_700_000_000_100, .delta = -1250, .at = 10 };
    const ex = try sample.fields(a, "::1", true, false);
    try testing.expectEqualStrings("-1.250", ex[3].?);
    try testing.expectEqualStrings("-1250", ex[4].?);
    try testing.expect(std.mem.endsWith(u8, ex[1].?, ",850"));
    try testing.expect(std.mem.endsWith(u8, ex[2].?, ",100"));
    const compare = try sample.fields(a, "::1", false, false);
    try testing.expectEqualStrings("1", compare[3].?);
    try testing.expectEqualStrings("1250", compare[4].?);
    try testing.expect(!std.mem.eql(u8, compare[1].?, compare[2].?));
    const correct = try sample.fields(a, "::1", false, true);
    try testing.expectEqualStrings("-1", correct[3].?);
    try testing.expectEqualStrings("-1250", correct[4].?);
    var short = sample;
    short.delta = -250;
    const legacy = try short.fields(a, "::1", false, false);
    try testing.expectEqualStrings(legacy[1].?, legacy[2].?);
    try testing.expectEqualStrings("0", legacy[3].?);
    try testing.expectEqualStrings("250", legacy[4].?);
    const precise = try short.fields(a, "::1", true, true);
    try testing.expectEqualStrings("-0.250", precise[3].?);
    short.delta = 1500;
    try testing.expectEqualStrings("1.500", (try short.fields(a, "::1", true, true))[3].?);
    try testing.expect(!sample.fresh(31_010, sample.local + 31_000));
    try testing.expect(!sample.fresh(1010, sample.local + 10_000));
}
