//! Peer lifecycle messages travel on the private supervisor channel only.
const std = @import("std");
const charset = @import("../charset.zig");
const relay = @import("../relay.zig");
const t = @import("../live_types.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const Id = [32]u8;

pub fn requested(a: Allocator, d: t.Dispatcher, msg: relay.Notice) !t.Answer {
    const target = msg.destination orelse return error.InvalidWorkerCommand;
    const change = msg.kind == .switch_ghost;
    return d.send(a, .{
        .id = if (change) "OnGhostChanging" else "OnGhostCalling",
        .base = if (change) "OnClose" else null,
        .refs = &.{
            charset.metadata(target.sakura, d.charset),
            if (msg.trigger == .manual) "manual" else "automatic",
            charset.metadata(target.name, d.charset),
            charset.metadata(if (d.wine_shiori) try @import("../wine/paths.zig").forWine(a, target.path, .folder) else target.path, d.charset),
        },
    });
}

/// Omit unrepresentable scripts and leave unrepresentable metadata empty.
/// The original event may still be sent intact to a different Ghost.
pub fn forRecipient(a: Allocator, event: t.Event, encoding: Bytes) !t.Event {
    if (event.external or std.ascii.eqlIgnoreCase(encoding, "UTF-8")) return event;
    const eql = std.mem.eql;
    const change = eql(u8, event.id, "OnOtherGhostChanged");
    if (!change and !eql(u8, event.id, "OnGhostCalled") and !eql(u8, event.id, "OnGhostChanged") and
        !eql(u8, event.id, "OnGhostCallComplete") and !eql(u8, event.id, "OnOtherGhostBooted") and
        !eql(u8, event.id, "OnOtherGhostClosed")) return event;
    var adjusted: ?[]?Bytes = null;
    for (event.refs, 0..) |ref, i| {
        charset.check(ref orelse continue, encoding) catch |err| switch (err) {
            error.UnrepresentableCharacter => {
                if (adjusted == null) adjusted = try a.dupe(?Bytes, event.refs);
                const script = if (change) i == 2 or i == 3 else i == 1;
                adjusted.?[i] = if (script) null else "";
            },
            else => return err,
        };
    }
    var result = event;
    if (adjusted) |refs| result.refs = refs;
    return result;
}

fn summary(a: Allocator, id: Bytes, sakura: Bytes, script: Bytes, name: Bytes, shell: Bytes) !t.Event {
    return .{ .id = id, .refs = try a.dupe(?Bytes, &.{ sakura, script, name, null, null, null, null, shell }) };
}

pub fn called(a: Allocator, info: t.Identity, script: Bytes) !t.Event {
    return summary(a, "OnOtherGhostBooted", info.sakura, script, info.name, info.shell.name);
}

pub fn booted(a: Allocator, info: t.Identity, script: Bytes) !t.Event {
    const prev = info.origin.?;
    if (prev.kind == .call) return called(a, info, script);
    return .{ .id = "OnOtherGhostChanged", .refs = try a.dupe(?Bytes, &.{
        prev.sakura, info.sakura, prev.script, script,          prev.name, info.name,
        null,        null,        null,        null,            null,      null,
        null,        null,        prev.shell,  info.shell.name,
    }) };
}

pub fn closed(a: Allocator, sakura: Bytes, name: Bytes, final: relay.Notice) !t.Event {
    return summary(a, "OnOtherGhostClosed", sakura, final.script, name, final.shell);
}

/// Match an incarnation, not a display name or a recycled slot. A caller
/// which left while the boot script was waiting cannot receive completion.
pub fn announce(a: Allocator, residents: anytype, source: Id, caller: ?Id, event: t.Event) !void {
    var failure: ?anyerror = null;
    for (residents) |peer| {
        if (peer.closing or peer.disconnected or std.mem.eql(u8, &peer.id, &source)) continue;
        var current = event;
        if (caller) |id| {
            if (std.mem.eql(u8, &peer.id, &id)) current.id = "OnGhostCallComplete";
        }
        peer.send(a, .{ .kind = .event, .event = current }) catch |err| {
            failure = err;
        };
    }
    if (failure) |err| return err;
}
