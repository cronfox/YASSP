//! Supervisor side of raiseother and notifyother. One request per live peer,
//! one ordered failure callback to the sender, no script data in the reply.
const std = @import("std");
const t = @import("../live_types.zig");
const relay = @import("../relay.zig");
const directives = @import("../sakura/directives.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;

pub const max_peers = 32;
pub const Peer = struct {
    name: Bytes,
    sakura: Bytes,
    id: Bytes,
    context: *anyopaque,
    submit: *const fn (*anyopaque, Allocator, Bytes) anyerror!Bytes,

    fn matches(self: Peer, target: Bytes) bool {
        return std.mem.eql(u8, self.name, target) or std.mem.eql(u8, self.sakura, target) or std.mem.eql(u8, self.id, target);
    }
};

const Failures = struct {
    reasons: std.ArrayList(u8) = .empty,
    names: std.ArrayList(u8) = .empty,

    fn add(self: *Failures, a: Allocator, reason: Bytes, name: Bytes) !void {
        if (self.reasons.items.len != 0) {
            try self.reasons.append(a, 1);
            try self.names.append(a, 1);
        }
        try self.reasons.appendSlice(a, reason);
        try self.names.appendSlice(a, name);
    }
};

/// The caller excludes the sender, stopped and disconnecting workers. Keep
/// explicit aliases for named recipients; expand broadcasts to Ghost names.
pub fn route(a: Allocator, peers: []const Peer, msg: relay.Notice) !?relay.Notice {
    const event = msg.event orelse return null;
    if (event.confidential) return null;
    const raw = try relay.encode(a, msg);
    var sent: std.StaticBitSet(max_peers) = .empty;
    var failed: Failures = .{};
    var targets = std.mem.splitScalar(u8, msg.target, 1);
    while (targets.next()) |target| {
        const all = std.mem.eql(u8, target, "__SYSTEM_ALL_GHOST__");
        var found = false;
        for (peers, 0..) |peer, i| {
            if (!all and !peer.matches(target)) continue;
            found = true;
            if (sent.isSet(i)) continue;
            sent.set(i);
            const status = peer.submit(peer.context, a, raw) catch |err| switch (err) {
                error.OutOfMemory => return err,
                error.Timeout, error.TimedOut => "408",
                error.GhostStopped => "notfound",
                else => "500",
            };
            if (!std.mem.eql(u8, status, "200")) try failed.add(a, status, if (all or std.mem.eql(u8, target, peer.id)) peer.name else target);
        }
        if (!found) try failed.add(a, "notfound", target);
    }
    if (failed.reasons.items.len == 0) return null;
    return .{
        .kind = .event,
        .depth = msg.depth,
        .event = try directives.failure(a, .ghost, event, failed.reasons.items, failed.names.items),
    };
}
