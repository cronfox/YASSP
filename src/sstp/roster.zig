const std = @import("std");
const builtin = @import("builtin");
const router = @import("router.zig");
const socket = @import("socket.zig");
const direct = @import("direct.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;
const Arena = std.heap.ArenaAllocator;
const Stop = std.atomic.Value(bool);

const Roster = struct {
    targets: [32]router.Target = undefined,
    count: usize = 0,
    readers: usize = 0,

    fn copy(self: *Roster, arena: Allocator, targets: []const router.Target) !void {
        if (targets.len > self.targets.len) return error.TooManyGhosts;
        for (targets, self.targets[0..targets.len]) |src, *dst| {
            dst.* = src;
            dst.name = try arena.dupe(u8, src.name);
            dst.sakura = try arena.dupe(u8, src.sakura);
            if (src.kero) |kero| dst.kero = try arena.dupe(u8, kero);
            if (src.root) |root| dst.root = try arena.dupe(u8, root);
            dst.charset = try arena.dupe(u8, src.charset);
        }
        self.count = targets.len;
    }
};

/// The supervisor serializes publish and shutdown and keeps Network pinned
/// after first publication. Only the callbacks run concurrently with it.
pub const Network = struct {
    pub const Direct = enum { off, win32, kagari, ninixw };

    io: Io,
    gpa: Allocator,
    port: ?u16,
    headless: bool,
    mode: Direct,
    limit: ?usize,
    profile: ?Bytes = null,

    mutex: Io.Mutex = .init,
    drained: Io.Condition = .init,
    rosters: [2]Roster = .{ .{}, .{} },
    current: u1 = 0,
    metadata: Arena,

    done: Io.Event = .unset,
    stop: Stop = .init(false),
    tcp: ?std.Thread = null,
    tcp_error: ?anyerror = null,
    local_stop: Stop = .init(false),
    local: ?std.Thread = null,
    local_error: ?anyerror = null,
    local_remaining: ?usize,
    ninix: if (builtin.os.tag == .linux) @import("../transport/ninix.zig").Publisher else void = if (builtin.os.tag == .linux) .{} else {},
    pump_id: std.Thread.Id = undefined,

    pub fn init(io: Io, gpa: Allocator, port: ?u16, headless: bool, mode: Direct, limit: ?usize) Network {
        return .{
            .io = io,
            .gpa = gpa,
            .port = port,
            .headless = headless,
            .mode = mode,
            .limit = limit,
            .local_remaining = limit,
            .metadata = .init(gpa),
        };
    }

    /// Own the descriptors; borrow each context until a publication removing
    /// it returns. On failure join all listeners before handing control back.
    pub fn publish(self: *Network, targets: []const router.Target) !void {
        if (self.stop.load(.acquire)) return error.NetworkClosed;
        errdefer self.shutdown();
        var metadata = Arena.init(self.gpa);
        defer metadata.deinit();
        const previous = &self.rosters[self.current];
        try self.rosters[self.current ^ 1].copy(metadata.allocator(), targets);

        // Each local address indexes one specific roster. Drain its clients
        // before switching TCP or releasing the corresponding Ghost contexts.
        self.stopDirect();
        self.mutex.lockUncancelable(self.io);
        self.current ^= 1;
        while (previous.readers != 0) self.drained.waitUncancelable(self.io, &self.mutex);
        self.mutex.unlock(self.io);
        std.mem.swap(Arena, &metadata, &self.metadata);

        if (self.port) |port| {
            if (self.tcp == null) self.tcp = try std.Thread.spawn(.{}, serve, .{ self, port });
        }
        if (self.mode != .off and targets.len != 0 and !self.done.isSet()) {
            self.local_stop.store(false, .release);
            self.local_error = null;
            self.local = try std.Thread.spawn(.{}, serveDirect, .{self});
        }
    }

    /// A refresh is not a roster change. Keep the current Direct endpoints,
    /// their IDs and quotas, and the TCP listener pinned throughout.
    pub fn republish(self: *Network, owner: [32]u8) !void {
        if (self.stop.load(.acquire) or self.done.isSet()) return error.NetworkClosed;
        if (self.mode == .off) return error.DirectDisabled;
        const roster = &self.rosters[self.current];
        for (roster.targets[0..roster.count]) |*target| {
            if (target.id) |id| if (std.mem.eql(u8, &id, &owner)) break;
        } else return error.GhostStopped;
        if (builtin.os.tag == .linux) return self.ninix.republish(self.io);
        return direct.republish(self.gpa, self);
    }

    fn route(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
        const self: *Network = @ptrCast(@alignCast(ctx));
        self.mutex.lockUncancelable(self.io);
        const roster = &self.rosters[self.current];
        roster.readers += 1;
        self.mutex.unlock(self.io);
        defer {
            self.mutex.lockUncancelable(self.io);
            roster.readers -= 1;
            if (roster.readers == 0) self.drained.signal(self.io);
            self.mutex.unlock(self.io);
        }
        return router.routeLoopback(a, roster.targets[0..roster.count], raw);
    }

    fn serve(self: *Network, port: u16) void {
        socket.serveUntil(self.io, self.gpa, port, self.limit, .{ .context = self, .handle = route }, &self.stop) catch |err| {
            self.tcp_error = err;
            std.log.warn("SSTP 127.0.0.1:{d}: {t}", .{ port, err });
        };
        if (self.headless) self.done.set(self.io);
    }

    fn addressed(ctx: *anyopaque, a: Allocator, index: usize, raw: Bytes) !Bytes {
        const self: *Network = @ptrCast(@alignCast(ctx));
        const roster = &self.rosters[self.current];
        if (builtin.os.tag == .linux) return router.routeDirectStream(a, roster.targets[0..roster.count], index, raw);
        // Direct serializes outer dispatches on workers; nested SAORI probes
        // run on the pump itself and do not consume another request slot.
        if (std.Thread.getCurrentId() != self.pump_id) {
            if (self.local_remaining) |*n| n.* -= 1;
        }
        return router.route(a, roster.targets[0..roster.count], index, raw);
    }

    fn listenDirect(self: *Network) !void {
        const roster = &self.rosters[self.current];
        if (builtin.os.tag == .linux) {
            const ninix = @import("../transport/ninix.zig");
            const fmo = @import("../transport/ninix_fmo.zig");
            var ghosts: [32]ninix.Ghost = undefined;
            for (roster.targets[0..roster.count], 0..) |*target, i| {
                ghosts[i] = .{
                    .id = fmo.uuid(target.id orelse direct.instanceId(self.io)),
                    .name = target.sakura,
                    .fullname = target.name,
                    .keroname = target.kero,
                    .path = self.profile,
                    .ghostpath = target.root,
                };
            }
            const layout: ninix.Layout = if (self.mode == .ninixw) .ninixw else .kagari;
            return ninix.serveUntil(self.io, self.gpa, layout, ghosts[0..roster.count], &self.local_remaining, self, addressed, &self.local_stop, &self.ninix);
        }
        self.pump_id = std.Thread.getCurrentId();
        var names: [32]Bytes = undefined;
        for (roster.targets[0..roster.count], 0..) |target, i| names[i] = target.sakura;
        return direct.serveUntil(self.io, self.gpa, names[0..roster.count], self.local_remaining, self, addressed, &self.local_stop);
    }

    fn serveDirect(self: *Network) void {
        self.listenDirect() catch |err| {
            self.local_error = err;
            std.log.warn("DirectSSTP: {t}", .{err});
        };
        const replacing = self.local_stop.load(.acquire) and !self.stop.load(.acquire);
        if (self.headless and (!replacing or self.local_remaining == 0 or self.local_error != null))
            self.done.set(self.io);
    }

    fn stopDirect(self: *Network) void {
        if (self.local) |thread| {
            self.local_stop.store(true, .release);
            thread.join();
            self.local = null;
        }
    }

    pub fn shutdown(self: *Network) void {
        if (self.stop.swap(true, .acq_rel)) return;
        self.stopDirect();
        if (self.tcp) |thread| thread.join();
        self.metadata.deinit();
    }

    /// Read only after shutdown has joined both listener threads.
    pub fn failure(self: *const Network) ?anyerror {
        return self.tcp_error orelse self.local_error;
    }
};

const get_name = "EXECUTE SSTP/1.4\r\nCharset: UTF-8\r\nCommand: GetGhostName\r\n\r\n";
const test_timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } };

const TestGhost = struct {
    entered: Io.Event = .unset,
    release: Io.Event = .unset,

    fn target(self: *TestGhost, name: Bytes) router.Target {
        return .{ .name = name, .sakura = name, .context = self, .request = request };
    }

    fn request(ctx: *anyopaque, _: Allocator, _: Bytes) !Bytes {
        const self: *TestGhost = @ptrCast(@alignCast(ctx));
        self.entered.set(testing.io);
        try self.release.waitTimeout(testing.io, test_timeout);
        return "SHIORI/3.0 204 No Content\r\nCharset: UTF-8\r\n\r\n";
    }
};

test "roster replacement serves new clients while draining the old callback" {
    const io = testing.io;
    var net = Network.init(io, testing.allocator, null, true, .off, null);
    defer net.shutdown();
    var old: TestGhost = .{};
    var next: TestGhost = .{};
    var name = "Old".*;
    var targets = [_]router.Target{old.target(&name)};
    try net.publish(&targets);
    targets[0] = next.target("New");
    name = "Bad".*;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try testing.expect(std.mem.endsWith(u8, try Network.route(&net, a, get_name), "\r\nOld\r\n\r\n"));

    const Transition = struct {
        fn replace(network: *Network, roster: []const router.Target, returned: *Io.Event) !void {
            defer returned.set(testing.io);
            try network.publish(roster);
        }
    };
    var client = std.heap.ArenaAllocator.init(testing.allocator);
    defer client.deinit();
    var request = try io.concurrent(Network.route, .{ &net, client.allocator(), "SEND SSTP/1.4\r\nSender: Test\r\nEvent: OnProbe\r\n\r\n" });
    defer _ = request.cancel(io) catch {};
    try old.entered.waitTimeout(io, test_timeout);
    var returned: Io.Event = .unset;
    var publishing = try io.concurrent(Transition.replace, .{ &net, &targets, &returned });
    defer publishing.await(io) catch {};
    defer old.release.set(io);
    while (!std.mem.endsWith(u8, try Network.route(&net, a, get_name), "\r\nNew\r\n\r\n")) {
        if (returned.isSet()) return error.NewRosterNotPublished;
        _ = pool.reset(.retain_capacity);
        try io.sleep(.fromMilliseconds(1), .awake);
    }
    try testing.expect(!returned.isSet());
    old.release.set(io);
    try publishing.await(io);
    try testing.expect(std.mem.startsWith(u8, try request.await(io), "SSTP/1.4 204 "));
    try net.publish(&.{});
    try testing.expect(std.mem.startsWith(u8, try Network.route(&net, a, get_name), "SSTP/1.4 404 "));
    try testing.expect(!net.done.isSet());
}

test "roster changes retain the TCP endpoint and cumulative connection limit" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var reserved = try address.listen(io, .{});
    const port = reserved.socket.address.getPort();
    reserved.deinit(io);
    var net = Network.init(io, testing.allocator, port, true, .off, 4);
    defer net.shutdown();
    var ghost: TestGhost = .{};
    const Probe = struct {
        fn request(_: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const event = try @import("../protocol.zig").parse(a, raw);
            return std.fmt.allocPrint(a, "SHIORI/3.0 204 No Content\r\nX-SSTP-PassThru-Level: {s}\r\n\r\n", .{event.get("SecurityLevel").?});
        }
    };
    var first = ghost.target("First");
    first.request = Probe.request;
    try net.publish(&.{first});
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const initial = for (0..200) |_| {
        break socket.exchange(io, a, port, get_name) catch |err| switch (err) {
            error.ConnectionRefused => {
                if (net.done.isSet()) return err;
                try io.sleep(.fromMilliseconds(5), .awake);
                continue;
            },
            else => return err,
        };
    } else return error.ListenerNotReady;
    try testing.expect(std.mem.endsWith(u8, initial, "\r\nFirst\r\n\r\n"));
    const event = "SEND SSTP/1.4\r\nSender: Test\r\nEvent: OnProbe\r\nSecurityLevel: local\r\n\r\n";
    const probe = try socket.exchange(io, a, port, event);
    try testing.expect(std.mem.find(u8, probe, "\r\nX-SSTP-PassThru-Level: local\r\n") != null);
    try testing.expectError(error.DirectDisabled, net.republish(@splat('a')));
    try net.publish(&.{});
    try testing.expect(std.mem.startsWith(u8, try socket.exchange(io, a, port, get_name), "SSTP/1.4 404 "));
    try net.publish(&.{ghost.target("Last")});
    try testing.expect(std.mem.endsWith(u8, try socket.exchange(io, a, port, get_name), "\r\nLast\r\n\r\n"));
    try net.done.waitTimeout(io, test_timeout);
    net.shutdown();
    try testing.expect(net.failure() == null);
}

test "headless TCP bind failure terminates and survives shutdown" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var reserved = try address.listen(io, .{});
    defer reserved.deinit(io);
    var net = Network.init(io, testing.allocator, reserved.socket.address.getPort(), true, .off, null);
    defer net.shutdown();
    try net.publish(&.{});
    try net.done.waitTimeout(io, test_timeout);
    net.shutdown();
    try testing.expectEqual(error.AddressInUse, net.failure().?);
}
