const std = @import("std");
const builtin = @import("builtin");
const t = @import("../live_types.zig");
const relay = @import("../relay.zig");
const permissions = @import("../permissions.zig");
const Io = std.Io;
const Address = Io.net.IpAddress;
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const testing = std.testing;

const query_ms = 4000;
const sync_ms = 8000;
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

    // No implicit DNS, public pool, or server or command from a Ghost.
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
        if (!std.fs.path.isAbsolute(cfg.ghost) or !@import("../library.zig").samePath(cfg.ghost, host.ghost) or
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

fn query(io: Io, dest: Address) !Sample {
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
        const tm = try @import("../platform/system.zig").native.localTime(ms);
        break :blk .{ tm.year + 1900, tm.mon + 1, tm.mday, tm.hour, tm.min, tm.sec };
    };
    const args = .{ parts[0], parts[1], parts[2], parts[3], parts[4], parts[5] };
    const fmt = "{d},{d},{d},{d},{d},{d}";
    if (!ex) return a.print(fmt, args);
    return a.print(fmt ++ ",{d}", args ++ .{@mod(ms, 1000)});
}

// The fallback never requests extra privileges.
fn setClock(ms: i64) bool {
    if (builtin.is_test) return false;
    return switch (builtin.os.tag) {
        .linux => std.os.linux.clock_settime(.REALTIME, &.{ .sec = @intCast(@divFloor(ms, 1000)), .nsec = @intCast(@mod(ms, 1000) * 1_000_000) }) == 0,
        .windows => NtSetSystemTime(&windowsTime(ms), null) == 0,
        else => false,
    };
}

const Outcome = enum { compare, system, direct };

const Sample = struct {
    local: i64,
    delta: i64,
    at: u64,

    fn fresh(self: Sample, now: u64, wall: i64) bool {
        if (now < self.at or now - self.at >= freshness_ms) return false;
        return @abs(wall - self.local - @as(i64, @intCast(now - self.at))) <= 50;
    }

    fn fields(self: Sample, a: Allocator, server: Bytes, ex: bool, outcome: Outcome) ![6]?Bytes {
        const magnitude = @abs(self.delta);
        const delta = if (ex or outcome != .compare) self.delta else @as(i64, @intCast(magnitude));
        const local = try calendar(a, self.local, ex);
        const remote = if (!ex and magnitude < 1000) local else try calendar(a, self.local + self.delta, ex);
        const seconds = if (ex)
            try a.print("{s}{d}.{d:0>3}", .{ if (delta < 0) @as(Bytes, "-") else "", magnitude / 1000, magnitude % 1000 })
        else
            try a.print("{d}", .{@divTrunc(delta, 1000)});
        // Reference5 records a direct clock write, not a request to the OS.
        const changed: ?Bytes = switch (outcome) {
            .compare => null,
            .system => "0",
            .direct => "1",
        };
        return .{ server, remote, local, seconds, try a.print("{d}", .{delta}), changed };
    }

    fn report(self: Sample, a: Allocator, d: t.Dispatcher, server: Bytes, outcome: Outcome) !bool {
        const corrected = outcome != .compare;
        var external = corrected;
        for ([_]bool{ true, false }) |ex| {
            const id: Bytes = if (corrected)
                (if (ex) "OnSNTPCorrectEx" else "OnSNTPCorrect")
            else
                (if (ex) "OnSNTPCompareEx" else "OnSNTPCompare");
            const fields_ = self.fields(a, server, ex, outcome) catch |err| switch (err) {
                error.LocalTimeUnavailable => {
                    try failure(a, d, server);
                    return false;
                },
                else => return err,
            };
            const answer = try send(a, d, id, if (corrected) &fields_ else fields_[0..5], external);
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

const ntp = @import("../platform/ntp.zig");
const RequestSync = *const @TypeOf(ntp.request);

pub const Host = struct {
    bridge: *relay.Bridge,
    ghost: Bytes,
    generation: *const u64,
    dispatcher: t.Dispatcher,
    request_sync: RequestSync = ntp.request,
    set_clock: *const fn (i64) bool = setClock,
};

const Work = union(enum) {
    query_server: Address,
    resync: RequestSync,

    const Result = union(enum) { sample: Sample, accepted: bool };

    fn run(bridge: *relay.Bridge, done: *Io.Event, work: Work, expires: u64) anyerror!Result {
        const io = bridge.io;
        defer {
            done.set(io);
            bridge.wake.set(io);
        }
        try io.checkCancel();
        if (bridge.stop.isSet()) return error.Canceled;
        return switch (work) {
            .query_server => |address| .{ .sample = try query(io, address) },
            .resync => |request| .{ .accepted = try request(io, expires) },
        };
    }
};

const Ticket = struct {
    provider: Provider,
    generation: u64,
    expires: u64,
    phase: enum { connecting, querying, compared, correcting, syncing },
    sample: Sample = undefined,

    fn correctionTime(self: *const Ticket, now: u64, wall: i64) ?i64 {
        if (!self.provider.correction or @abs(self.sample.delta) > std.time.ms_per_day or
            !self.sample.fresh(now, wall)) return null;
        return wall + self.sample.delta;
    }
};

/// One operation per resident. Only the interpreter can spend consent,
/// dispatch SHIORI events or apply a measured offset.
pub const Manager = struct {
    active: ?Ticket = null,
    // A late \6 still needs E144 Reference0, never a sample or permission.
    expired: ?struct { generation: u64, name: [45]u8, len: u8 } = null,
    serial: u32 = 0,
    future: ?Io.Future(anyerror!Work.Result) = null,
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
        try self.authorize(a, host, .{
            .provider = provider,
            .generation = host.generation.*,
            .expires = relay.time(host.bridge.io) +| 120_000,
            .phase = .connecting,
        }, host.bridge.config.permissions().decide(.sntp_query, .ghost));
    }

    pub fn correct(self: *Manager, a: Allocator, host: Host) !void {
        var ticket = self.active orelse {
            const record = self.expired orelse return failure(a, host.dispatcher, "");
            self.expired = null;
            return failure(a, host.dispatcher, if (record.generation == host.generation.*) record.name[0..record.len] else "");
        };
        if (ticket.phase != .compared or ticket.generation != host.generation.*) return failure(a, host.dispatcher, "");
        self.active = null;
        ticket.phase = .correcting;
        try self.authorize(a, host, ticket, host.bridge.config.permissions().decide(.sntp_correct, .ghost));
    }

    pub fn decide(self: *Manager, a: Allocator, host: Host, serial: u32, allowed: bool) !void {
        const ticket = self.active orelse return;
        if (serial != self.serial or (ticket.phase != .connecting and ticket.phase != .correcting)) return;
        self.active = null;
        try self.authorize(a, host, ticket, if (allowed and !host.bridge.config.headless) .allow else .deny);
    }

    fn authorize(self: *Manager, a: Allocator, host: Host, pending: Ticket, decision: permissions.Decision) !void {
        if (pending.generation != host.generation.* or host.bridge.stop.isSet()) return;
        const io = host.bridge.io;
        const server = pending.provider.server();
        if (decision == .deny or (decision == .confirm and host.bridge.config.headless))
            return failure(a, host.dispatcher, server);
        if (decision == .confirm and pending.phase == .connecting) return self.ask(a, host, pending);

        // Both automatic and interactive grants must still match the provider
        // after OnSNTPBegin or a dialog, and before changing the clock.
        if (!pending.provider.current(a, host)) return failure(a, host.dispatcher, server);
        const now = relay.time(io);
        if (now >= pending.expires) return failure(a, host.dispatcher, server);
        var ticket = pending;
        const work: Work = if (ticket.phase == .correcting) blk: {
            _ = ticket.correctionTime(now, Io.Clock.real.now(io).toMilliseconds()) orelse return failure(a, host.dispatcher, server);
            if (decision == .confirm) return self.ask(a, host, ticket);
            ticket.phase = .syncing;
            ticket.expires = @min(ticket.expires, now +| sync_ms);
            break :blk .{ .resync = host.request_sync };
        } else blk: {
            ticket.phase = .querying;
            ticket.expires = now +| query_ms;
            break :blk .{ .query_server = ticket.provider.address };
        };
        self.done.reset();
        self.future = io.concurrent(Work.run, .{ host.bridge, &self.done, work, ticket.expires }) catch {
            if (work == .resync) return finishCorrection(a, host, ticket, false);
            return failure(a, host.dispatcher, server);
        };
        self.active = ticket;
    }

    fn finishCorrection(a: Allocator, host: Host, ticket: Ticket, accepted: bool) !void {
        const io = host.bridge.io;
        const server = ticket.provider.server();
        if (!accepted and !ticket.provider.current(a, host)) return failure(a, host.dispatcher, server);
        if (host.bridge.stop.isSet() or ticket.generation != host.generation.*) return;
        var sample = ticket.sample;
        if (!accepted) {
            // Time may have advanced or jumped while waiting for the service.
            // Recalculate from the current wall clock; never replay an old target.
            const wall = Io.Clock.real.now(io).toMilliseconds();
            const target = ticket.correctionTime(relay.time(io), wall) orelse return failure(a, host.dispatcher, server);
            if (!host.set_clock(target)) return failure(a, host.dispatcher, server);
            sample.local = wall;
        }
        _ = try sample.report(a, host.dispatcher, server, if (accepted) .system else .direct);
    }

    pub fn poll(self: *Manager, a: Allocator, host: Host, now: u64) !void {
        var ticket = self.active orelse return;
        const io = host.bridge.io;
        if (ticket.generation != host.generation.* or host.bridge.stop.isSet()) return self.cancel(io);
        const server = ticket.provider.server();
        if (now >= ticket.expires and ticket.phase != .syncing) {
            self.cancel(io);
            if (ticket.phase == .compared) {
                self.expired = .{ .generation = ticket.generation, .name = ticket.provider.name, .len = ticket.provider.len };
            } else try failure(a, host.dispatcher, server);
            return;
        }
        // A synchronous SHIORI call can delay polling beyond the service
        // deadline. The worker enforces it; preserve a result already obtained.
        const task = if (self.future) |*future| future else return;
        const result = if (self.done.isSet()) task.await(io) else if (now >= ticket.expires) task.cancel(io) else return;
        self.future = null;
        self.active = null;
        switch (result catch return failure(a, host.dispatcher, server)) {
            .accepted => |ok| return finishCorrection(a, host, ticket, ok),
            .sample => |sample| ticket.sample = sample,
        }
        if (!ticket.provider.current(a, host) or !ticket.sample.fresh(relay.time(io), Io.Clock.real.now(io).toMilliseconds()))
            return failure(a, host.dispatcher, server);
        if (try ticket.sample.report(a, host.dispatcher, server, .compare)) {
            ticket.phase = .compared;
            ticket.generation = host.generation.*;
            ticket.expires = ticket.sample.at +| freshness_ms;
            self.active = ticket;
        }
    }
};

test "SSP SNTP compares and handles opted-in correction without dialogs even when headless" {
    try exerciseQuery(.ssp, false);
    try exerciseQuery(.ssp, true);
}

test "restricted SNTP requires separate query and correction consent and fails closed when headless" {
    try exerciseQuery(.restricted, false);
    try exerciseQuery(.restricted, true);
}

fn exerciseQuery(mode: permissions.Mode, headless: bool) !void {
    const Probe = struct {
        calls: usize = 0,

        fn receive(ctx: *anyopaque, _: Allocator, ev: t.Event) !t.Answer {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try testing.expect(ev.external and ev.confine_reply);
            try testing.expectEqualStrings(if (self.calls == 0) "OnSNTPBegin" else "OnSNTPFailure", ev.id);
            try testing.expectEqualStrings("::1", ev.refs[0].?);
            self.calls += 1;
            return .{};
        }

        // Exercise worker startup without opening a socket or sending a packet.
        fn offline(_: ?*anyopaque, _: *const Address, _: Address.BindOptions) Address.BindError!Io.net.Socket {
            return error.NetworkDown;
        }
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var io = testing.io;
    var vtable = io.vtable.*;
    vtable.netBindIp = Probe.offline;
    io.vtable = &vtable;
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    const config = try std.json.Stringify.valueAlloc(a, .{ .ghost = path, .server = "::1", .allow_correction = true }, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = ".yassp-sntp.json", .data = config });
    var bridge: relay.Bridge = .{
        .io = io,
        .gpa = testing.allocator,
        .jobs = .empty,
        .config = .{
            .base = path,
            .settings = .{ .permission_mode = mode },
            .identity = .{ .name = "Test", .sakura = "A", .id = "test", .shell = .{ .name = "Day", .path = path }, .balloon = .{ .name = "", .path = "" } },
            .headless = headless,
            .trace = false,
        },
    };
    defer bridge.deinit();
    var probe: Probe = .{};
    const generation: u64 = 1;
    const host: Host = .{ .bridge = &bridge, .ghost = path, .generation = &generation, .dispatcher = .{ .context = &probe, .call = Probe.receive } };
    var manager: Manager = .{};
    defer manager.cancel(io);
    try manager.begin(a, host);
    if (mode == .ssp) {
        try testing.expectEqual(1, probe.calls);
        try testing.expect(manager.future != null);
        try manager.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
        try manager.poll(a, host, relay.time(io));
    } else if (!headless) {
        try testing.expectEqual(1, probe.calls);
        try testing.expect(manager.future == null);
        const prompt = try relay.decode(relay.Notice, a, try bridge.poll(a));
        try testing.expectEqual(.sntp_query, prompt.kind);
        try manager.decide(a, host, prompt.scope, false);
    }
    try testing.expectEqual(2, probe.calls);
    try testing.expectEqualStrings("", try bridge.poll(a));

    // Neither the native service nor the clock is accessible to unit tests.
    const provider = try Provider.load(a, host);
    const now = relay.time(io);
    manager.active = .{
        .provider = provider,
        .generation = generation,
        .phase = .compared,
        .expires = now + freshness_ms,
        .sample = .{ .at = now, .local = Io.Clock.real.now(io).toMilliseconds(), .delta = 125 },
    };
    try manager.correct(a, host);
    if (mode == .restricted and !headless) {
        try testing.expectEqual(2, probe.calls);
        const prompt = try relay.decode(relay.Notice, a, try bridge.poll(a));
        try testing.expectEqual(.sntp_correct, prompt.kind);
        try tmp.dir.deleteFile(io, ".yassp-sntp.json");
        try manager.decide(a, host, prompt.scope, true);
    } else if (mode == .ssp) {
        try manager.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
        try manager.poll(a, host, relay.time(io));
    }
    try testing.expectEqual(3, probe.calls);
    try testing.expectEqualStrings("", try bridge.poll(a));
}

test "SNTP hands off once, falls back only on failure, and rechecks consent and clock stability" {
    const Probe = struct {
        const wall = 1_700_000_000_000;
        const Result = enum { none, system, direct, failure };
        result: Result = .none,

        fn receive(ctx: *anyopaque, _: Allocator, event: t.Event) !t.Answer {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try testing.expect(event.external and event.confine_reply);
            try testing.expectEqual(.none, self.result);
            try testing.expectEqualStrings("::1", event.refs[0].?);
            if (std.mem.eql(u8, event.id, "OnSNTPFailure")) {
                self.result = .failure;
            } else {
                try testing.expectEqualStrings("OnSNTPCorrectEx", event.id);
                try testing.expectEqualStrings("-125", event.refs[4].?);
                self.result = if (std.mem.eql(u8, event.refs[5].?, "0")) .system else .direct;
            }
            return .{ .script = "\\e" };
        }

        fn now(_: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
            return .fromNanoseconds(@as(i96, if (clock == .real) wall else 10_000) * std.time.ns_per_ms);
        }

        fn jumped(_: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
            return if (clock == .real) .fromNanoseconds((wall + 2000) * std.time.ns_per_ms) else now(null, clock);
        }

        fn later(ctx: ?*anyopaque, clock: Io.Clock) Io.Timestamp {
            return now(ctx, clock).addDuration(.fromSeconds(10));
        }

        fn accepted(_: Io, _: u64) Io.Cancelable!bool {
            return true;
        }

        fn rejected(_: Io, _: u64) Io.Cancelable!bool {
            return false;
        }

        fn uncertain(_: Io, _: u64) error{UnknownStatus}!bool {
            return error.UnknownStatus;
        }

        fn stalled(io: Io, _: u64) Io.Cancelable!bool {
            var gate: Io.Event = .unset;
            try gate.wait(io);
            unreachable;
        }

        fn apply(target: i64) bool {
            return target == wall - 125;
        }

        fn applyLater(target: i64) bool {
            return target == wall + 10_000 - 125;
        }
    };

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var io = testing.io;
    var vtable = io.vtable.*;
    io.vtable = &vtable;
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    const config = try std.json.Stringify.valueAlloc(a, .{ .ghost = path, .server = "::1", .allow_correction = true }, .{});
    var bridge: relay.Bridge = .{
        .io = io,
        .gpa = testing.allocator,
        .jobs = .empty,
        .config = .{
            .base = path,
            .settings = .{ .permission_mode = .restricted },
            .identity = .{ .name = "Test", .sakura = "A", .id = "test", .shell = .{ .name = "Day", .path = path }, .balloon = .{ .name = "", .path = "" } },
            .headless = false,
            .trace = false,
        },
    };
    defer bridge.deinit();
    const Case = enum { accepted, fallback, delayed_success, delayed_failure, denied, revoked, jumped, uncertain, timeout, interrupted };
    for (std.enums.values(Case)) |case| {
        vtable.now = Probe.now;
        try tmp.dir.writeFile(io, .{ .sub_path = ".yassp-sntp.json", .data = config });
        var probe: Probe = .{};
        var generation: u64 = 1;
        const host: Host = .{
            .bridge = &bridge,
            .ghost = path,
            .generation = &generation,
            .dispatcher = .{ .context = &probe, .call = Probe.receive },
            .request_sync = switch (case) {
                .accepted, .delayed_success => Probe.accepted,
                .uncertain => Probe.uncertain,
                .timeout, .interrupted => Probe.stalled,
                else => Probe.rejected,
            },
            .set_clock = if (case == .delayed_failure) Probe.applyLater else Probe.apply,
        };
        var manager: Manager = .{ .active = .{
            .provider = try Provider.load(a, host),
            .generation = generation,
            .phase = .compared,
            .expires = 39_000,
            .sample = .{ .at = 9000, .local = Probe.wall - 1000, .delta = -125 },
        } };
        defer manager.cancel(io);
        try manager.correct(a, host);
        const consent = try relay.decode(relay.Notice, a, try bridge.poll(a));
        try testing.expectEqual(.sntp_correct, consent.kind);
        try manager.decide(a, host, consent.scope, case != .denied);
        if (case != .denied) {
            // A delayed duplicate answer cannot launch another clock operation.
            try manager.decide(a, host, consent.scope, false);
            try testing.expectEqual(.none, probe.result);
            switch (case) {
                .interrupted => generation += 1,
                .timeout => {},
                else => {
                    try manager.done.waitTimeout(testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
                    if (case == .revoked or case == .delayed_success) try tmp.dir.deleteFile(io, ".yassp-sntp.json");
                    if (case == .delayed_success or case == .delayed_failure) vtable.now = Probe.later;
                    if (case == .jumped) vtable.now = Probe.jumped;
                },
            }
            try manager.poll(a, host, if (case == .timeout) manager.active.?.expires else relay.time(io));
        }
        const expected: Probe.Result = switch (case) {
            .accepted, .delayed_success => .system,
            .fallback, .delayed_failure => .direct,
            .interrupted => .none,
            else => .failure,
        };
        try testing.expectEqual(expected, probe.result);
        try testing.expect(manager.active == null);
    }
}

test "SNTP correction requires opt-in, a fresh stable clock and a bounded offset" {
    var ticket: Ticket = .{
        .provider = .{ .address = .{ .ip4 = .loopback(123) }, .correction = false, .len = 0 },
        .generation = 1,
        .expires = 30_010,
        .phase = .correcting,
        .sample = .{ .at = 10, .local = 1000, .delta = -125 },
    };
    try testing.expect(ticket.correctionTime(110, 1100) == null);
    ticket.provider.correction = true;
    try testing.expectEqual(975, ticket.correctionTime(110, 1100).?);
    try testing.expect(ticket.correctionTime(30_010, 31_000) == null);
    try testing.expect(ticket.correctionTime(110, 1200) == null);
    ticket.sample.delta = -86_400_001;
    try testing.expect(ticket.correctionTime(110, 1100) == null);
}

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
            if (self.corrected) {
                try testing.expectEqualStrings("1", ev.refs[5].?);
            } else try testing.expectEqual(5, ev.refs.len);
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
            try testing.expect(!try sample.report(pool.allocator(), .{ .context = &log, .call = Capture.receive }, "::1", if (corrected) .direct else .compare));
            try testing.expectEqual(if (speak) @as(usize, 1) else 2, log.calls);
        }
    }
}

test "SNTP legacy comparison is absolute, correction stays signed and only subsecond legacy times collapse" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const sample: Sample = .{ .local = 1_700_000_000_100, .delta = -1250, .at = 10 };
    const ex = try sample.fields(a, "::1", true, .compare);
    try testing.expectEqualStrings("-1.250", ex[3].?);
    try testing.expectEqualStrings("-1250", ex[4].?);
    try testing.expect(std.mem.endsWith(u8, ex[1].?, ",850"));
    try testing.expect(std.mem.endsWith(u8, ex[2].?, ",100"));
    const compare = try sample.fields(a, "::1", false, .compare);
    try testing.expectEqualStrings("1", compare[3].?);
    try testing.expectEqualStrings("1250", compare[4].?);
    try testing.expect(!std.mem.eql(u8, compare[1].?, compare[2].?));
    const correct = try sample.fields(a, "::1", false, .direct);
    try testing.expectEqualStrings("-1", correct[3].?);
    try testing.expectEqualStrings("-1250", correct[4].?);
    var short = sample;
    short.delta = -250;
    const legacy = try short.fields(a, "::1", false, .compare);
    try testing.expectEqualStrings(legacy[1].?, legacy[2].?);
    try testing.expectEqualStrings("0", legacy[3].?);
    try testing.expectEqualStrings("250", legacy[4].?);
    const precise = try short.fields(a, "::1", true, .direct);
    try testing.expectEqualStrings("-0.250", precise[3].?);
    short.delta = 1500;
    try testing.expectEqualStrings("1.500", (try short.fields(a, "::1", true, .direct))[3].?);
    try testing.expect(!sample.fresh(31_010, sample.local + 31_000));
    try testing.expect(!sample.fresh(1010, sample.local + 10_000));
}
