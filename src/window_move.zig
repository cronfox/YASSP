//! Window motion is requested by the VM but measured on the display thread.
//! Only numeric requests and results cross that boundary.
const std = @import("std");
const t = @import("live_types.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const is = std.ascii.eqlIgnoreCase;

const Anchor = struct {
    x: enum { left, center, right, base } = .left,
    y: enum { top, center, bottom, base } = .top,

    fn from(value: Bytes) Anchor {
        const pair = std.mem.cutScalar(u8, value, '.') orelse return .{};
        var anchor: Anchor = .{};
        inline for (comptime std.meta.fieldNames(@TypeOf(anchor.x))) |key| {
            if (is(pair[0], key)) anchor.x = @field(@TypeOf(anchor.x), key);
        }
        inline for (comptime std.meta.fieldNames(@TypeOf(anchor.y))) |key| {
            if (is(pair[1], key)) anchor.y = @field(@TypeOf(anchor.y), key);
        }
        return anchor;
    }

    fn offset(self: Anchor, area: t.Area, display: bool) t.Point {
        // The surface base defaults to center.bottom; a screen's base is its center.
        return .{
            .x = switch (self.x) {
                .left => 0,
                .center, .base => @divTrunc(area.w, 2),
                .right => area.w,
            },
            .y = switch (self.y) {
                .top => 0,
                .center => @divTrunc(area.h, 2),
                .bottom => area.h,
                .base => if (display) @divTrunc(area.h, 2) else area.h,
            },
        };
    }
};

const Base = union(enum) {
    screen,
    primaryscreen,
    me,
    global,
    peer: u32,
    unsupported,

    fn from(value: Bytes) Base {
        if (value.len == 0 or is(value, "screen")) return .screen;
        if (is(value, "primaryscreen")) return .primaryscreen;
        if (is(value, "me")) return .me;
        if (is(value, "global")) return .global;
        return .{ .peer = std.fmt.parseUnsigned(u32, value, 10) catch return .unsupported };
    }
};

pub const Request = struct {
    serial: u64,
    scope: u32,
    cancel: bool = false,
    duration: u64 = 0,
    ease: enum { linear, in, out, inout } = .linear,
    base: Base = .screen,
    x: ?i32 = null,
    y: ?i32 = null,
    base_offset: Anchor = .{},
    move_offset: Anchor = .{},

    pub fn peerScope(self: Request) ?u32 {
        return switch (self.base) {
            .peer => |id| if (id == self.scope) null else id,
            else => null,
        };
    }

    pub fn target(self: Request, own: t.Area, screen: t.Area, primary: t.Area, peer: ?t.Area) ?t.Point {
        const reference: t.Area = switch (self.base) {
            .screen => screen,
            .primaryscreen => primary,
            .me => own,
            .global => .{},
            .peer => |id| if (id == self.scope) own else peer orelse return null,
            .unsupported => return null,
        };
        const display = self.base == .screen or self.base == .primaryscreen;
        if (display and (reference.w <= 0 or reference.h <= 0)) return null;
        const origin = self.base_offset.offset(reference, display);
        const point = self.move_offset.offset(own, false);
        return .{
            .x = if (self.x) |x| std.math.cast(i32, @as(i64, reference.x) + origin.x + x - point.x) orelse return null else own.x,
            .y = if (self.y) |y| std.math.cast(i32, @as(i64, reference.y) + origin.y + y - point.y) orelse return null else own.y,
        };
    }

    pub fn interpolate(self: Request, from: t.Point, to: t.Point, elapsed: u64) t.Point {
        if (elapsed >= self.duration) return to;
        const f = @as(f64, @floatFromInt(elapsed)) / @as(f64, @floatFromInt(self.duration));
        const fraction = switch (self.ease) {
            .linear => f,
            .in => f * f,
            .out => f * (2 - f),
            .inout => if (f < 0.5) 2 * f * f else 1 - 2 * (1 - f) * (1 - f),
        };
        return .{ .x = between(from.x, to.x, fraction), .y = between(from.y, to.y, fraction) };
    }

    fn between(start: i32, end: i32, fraction: f64) i32 {
        const x: f64 = @floatFromInt(start);
        const y: f64 = @floatFromInt(end);
        return @intFromFloat(@round(x + (y - x) * fraction));
    }
};

pub const Result = struct {
    scope: u32,
    serial: u64,
    canceled: bool,
    position: ?t.Point = null,
    remaining: t.Point = .{},
    elapsed: u64 = 0,
};

pub const Entry = struct {
    request: Request,
    synchronous: bool,
    id: Bytes = "",
    depth: u8 = 0,

    /// References borrow the entry's owned ID until dispatch returns.
    pub fn event(self: Entry, a: Allocator, result: Result) !t.Event {
        const refs = try a.alloc(?Bytes, 8);
        refs[0] = self.id;
        refs[1] = try a.print("{d}", .{result.scope});
        refs[2] = if (result.canceled) "canceled" else "complete";
        if (result.position) |point| {
            refs[3] = try a.print("{d}", .{point.x});
            refs[4] = try a.print("{d}", .{point.y});
            refs[5] = try a.print("{d}", .{result.remaining.x});
            refs[6] = try a.print("{d}", .{result.remaining.y});
        } else @memset(refs[3..7], "");
        refs[7] = try a.print("{d}", .{result.elapsed});
        return .{
            .id = if (std.mem.startsWith(u8, self.id, "On")) self.id else "OnMoveComplete",
            .notify = self.synchronous,
            .refs = refs,
        };
    }
};

fn parse(scope: u32, serial: u64, args: []const Bytes) Entry {
    var entry: Entry = .{ .request = .{ .scope = scope, .serial = serial }, .synchronous = is(args[0], "move") };
    const req = &entry.request;
    var named = false;
    for (args[1..]) |arg| {
        const option = std.mem.cutPrefix(u8, arg, "--") orelse continue;
        named = true;
        const pair = std.mem.cutScalar(u8, option, '=') orelse continue;
        const key = pair[0];
        const value = pair[1];
        if (is(key, "x")) {
            req.x = std.fmt.parseInt(i32, value, 10) catch null;
        } else if (is(key, "y")) {
            req.y = std.fmt.parseInt(i32, value, 10) catch null;
        } else if (is(key, "time")) {
            req.duration = std.fmt.parseUnsigned(u64, value, 10) catch 0;
        } else if (is(key, "base")) {
            req.base = Base.from(value);
        } else if (is(key, "base-offset")) {
            req.base_offset = .from(value);
        } else if (is(key, "move-offset")) {
            req.move_offset = .from(value);
        } else if (is(key, "event") or is(key, "async")) {
            entry.id = value;
        } else if (is(key, "ease")) {
            inline for (comptime std.meta.fieldNames(@TypeOf(req.ease))) |name| {
                if (is(value, name)) req.ease = @field(@TypeOf(req.ease), name);
            }
        }
    }
    if (!named) {
        if (args.len > 1) req.x = std.fmt.parseInt(i32, args[1], 10) catch null;
        if (args.len > 2) req.y = std.fmt.parseInt(i32, args[2], 10) catch null;
        if (args.len > 3) req.duration = std.fmt.parseUnsigned(u64, args[3], 10) catch 0;
        if (args.len > 4) req.base = Base.from(args[4]);
        if (args.len > 5) req.base_offset = .from(args[5]);
        if (args.len > 6) req.move_offset = .from(args[6]);
    }
    return entry;
}

/// Session-owned, sorted by scope. A stop is a request for a terminal
/// result, not a prediction about whether the old move already arrived.
pub const Moves = struct {
    entries: [t.max_scopes]Entry = undefined,
    count: usize = 0,
    serial: u64 = 0,

    // The player yields while stops are outstanding, so it can park only
    // one successor. A native reset can still stop every scope in flight.
    replacement: ?Entry = null,
    pending_stops: usize = 0,

    pub fn stopping(self: *const Moves) bool {
        return self.pending_stops != 0;
    }

    pub fn cancelAll(self: *Moves) void {
        for (self.entries[0..self.count]) |*entry| entry.request.cancel = true;
        if (self.replacement) |*next| next.request.cancel = true;
        self.pending_stops = self.count;
    }

    pub fn discard(self: *Moves, gpa: Allocator) void {
        for (self.entries[0..self.count]) |entry| gpa.free(entry.id);
        if (self.replacement) |next| gpa.free(next.id);
        // Keep serial monotonic across shell switches; queued results may lag.
        self.* = .{ .serial = self.serial };
    }

    pub fn snapshot(self: *const Moves, a: Allocator) ![]const Request {
        if (self.count == 0) return &.{};
        const requests = try a.alloc(Request, self.count);
        for (self.entries[0..self.count], requests) |entry, *req| req.* = entry.request;
        return requests;
    }

    pub fn running(self: *const Moves, serial: u64) bool {
        for (self.entries[0..self.count]) |entry| if (entry.request.serial == serial) return true;
        return false;
    }

    fn remove(self: *Moves, index: usize) Entry {
        const old = self.entries[index];
        self.count -= 1;
        @memmove(self.entries[index..self.count], self.entries[index + 1 .. self.count + 1]);
        return old;
    }

    pub fn finish(self: *Moves, result: Result) ?Entry {
        for (self.entries[0..self.count], 0..) |entry, i| {
            if (entry.request.serial != result.serial or entry.request.scope != result.scope) continue;
            if (entry.request.cancel) self.pending_stops -= 1;
            if (self.replacement) |next| if (next.request.scope == result.scope) {
                self.entries[i] = next;
                self.replacement = null;
                if (next.request.cancel) self.pending_stops += 1;
                return entry;
            };
            return self.remove(i);
        }
        return null;
    }

    const Started = struct { serial: u64, synchronous: bool };

    pub fn submit(self: *Moves, gpa: Allocator, c: t.Control, depth: u8) !?Started {
        std.debug.assert(!self.stopping());
        var i: usize = 0;
        while (i < self.count and self.entries[i].request.scope < c.scope) i += 1;
        const replace = i < self.count and self.entries[i].request.scope == c.scope;
        if (c.args.len == 2 and is(c.args[0], "moveasync") and is(c.args[1], "cancel")) {
            if (replace) {
                self.entries[i].request.cancel = true;
                self.pending_stops = 1;
            }
            return null;
        }

        if (!replace and self.count == self.entries.len) return error.ScriptLimit;
        self.serial = @max(1, self.serial +% 1);
        var next = parse(c.scope, self.serial, c.args);
        next.depth = depth;
        if (next.id.len != 0) next.id = try gpa.dupe(u8, next.id);
        if (replace) {
            self.entries[i].request.cancel = true;
            self.pending_stops = 1;
            self.replacement = next;
        } else {
            @memmove(self.entries[i + 1 .. self.count + 1], self.entries[i..self.count]);
            self.entries[i] = next;
            self.count += 1;
        }
        return .{ .serial = self.serial, .synchronous = next.synchronous };
    }
};

test "shell reset also stops queued replacements and shell change discards both generations" {
    const gpa = std.testing.allocator;
    var moves: Moves = .{};
    defer moves.discard(gpa);
    const command: t.Control = .{ .kind = .move, .args = &.{ "moveasync", "--X=10", "--event=Walk" } };
    const first = (try moves.submit(gpa, command, 1)).?;
    const second = (try moves.submit(gpa, command, 1)).?;
    moves.cancelAll();
    const stopped = moves.finish(.{ .scope = 0, .serial = first.serial, .canceled = true }).?;
    defer gpa.free(stopped.id);
    const pending = try moves.snapshot(gpa);
    defer gpa.free(pending);
    try std.testing.expect(moves.stopping() and pending[0].serial == second.serial and pending[0].cancel);
    const reset = moves.finish(.{ .scope = 0, .serial = second.serial, .canceled = true }).?;
    defer gpa.free(reset.id);
    try std.testing.expect(!moves.stopping());

    const third = (try moves.submit(gpa, command, 1)).?;
    _ = try moves.submit(gpa, command, 1);
    moves.discard(gpa);
    const next = (try moves.submit(gpa, command, 1)).?;
    try std.testing.expect(moves.finish(.{ .scope = 0, .serial = third.serial, .canceled = true }) == null);
    try std.testing.expect(!moves.stopping() and moves.running(next.serial));
}

test "positional and mixed move arguments keep fixed axes and align reference corners" {
    const own: t.Area = .{ .x = 30, .y = 90, .w = 50, .h = 60 };
    const screen: t.Area = .{ .x = -1400, .y = 22, .w = 1400, .h = 800 };
    const legacy = parse(5, 1, &.{ "move", "80", "-400", "2500", "screen", "left.bottom", "left.top" });
    try std.testing.expectEqual(t.Point{ .x = -1320, .y = 422 }, legacy.request.target(own, screen, .{}, null).?);
    try std.testing.expectEqual(2500, legacy.request.duration);
    const named = parse(5, 2, &.{ "moveasync", "99", "-100", "--BASE-OFFSET=right.bottom", "--x=0", "--Move-Offset=right.center" });
    try std.testing.expectEqual(t.Point{ .x = -50, .y = 90 }, named.request.target(own, screen, .{}, null).?);
    const fixed = parse(5, 3, &.{ "move", "--X=fix", "--base=global", "--base-offset=right.bottom", "--Y=-4" });
    try std.testing.expectEqual(t.Point{ .x = 30, .y = -4 }, fixed.request.target(own, screen, .{}, null).?);
    const relative = parse(5, 4, &.{ "move", "--base=me", "--Y=30" });
    try std.testing.expectEqual(t.Point{ .x = 30, .y = 120 }, relative.request.target(own, screen, .{}, null).?);
    const primary = parse(5, 5, &.{ "move", "--base=primaryscreen", "--Y=0", "--base-offset=base.base", "--move-offset=base.base" });
    try std.testing.expectEqual(t.Point{ .x = 30, .y = 240 }, primary.request.target(own, screen, .{ .w = 800, .h = 600 }, null).?);
}

test "peer moves do not substitute arbitrary coordinates for an absent or unsupported reference" {
    const own: t.Area = .{ .w = 42, .h = 30 };
    const req = parse(1, 1, &.{ "move", "--base=4294967295", "--X=0", "--move-offset=right.top" }).request;
    try std.testing.expectEqual(4294967295, req.peerScope().?);
    try std.testing.expectEqual(null, req.target(own, .{}, .{}, null));
    try std.testing.expectEqual(@as(i32, 158), req.target(own, .{}, .{}, .{ .x = 200, .w = 60, .h = 50 }).?.x);
    const other = parse(1, 2, &.{ "move", "--base=Another/0", "--Y=42" }).request;
    try std.testing.expectEqual(null, other.target(own, own, own, own));
}

test "move easing has exact endpoints including instantaneous and overdue moves" {
    const from: t.Point = .{ .x = -40, .y = 120 };
    const to: t.Point = .{ .x = 120, .y = -40 };
    var req = parse(0, 1, &.{ "move", "--Y=0", "--ease=inout", "--time=400" }).request;
    try std.testing.expectEqual(from, req.interpolate(from, to, 0));
    try std.testing.expectEqual(t.Point{ .x = -20, .y = 100 }, req.interpolate(from, to, 100));
    try std.testing.expectEqual(t.Point{ .x = 100, .y = -20 }, req.interpolate(from, to, 300));
    req.ease = .in;
    try std.testing.expectEqual(0, req.interpolate(from, to, 200).x);
    req.ease = .out;
    try std.testing.expectEqual(80, req.interpolate(from, to, 200).x);
    req.ease = .linear;
    try std.testing.expectEqual(0, req.interpolate(from, to, 100).x);
    try std.testing.expectEqual(to, req.interpolate(from, to, 401));
    req.duration = 0;
    try std.testing.expectEqual(to, req.interpolate(from, to, 0));
}
