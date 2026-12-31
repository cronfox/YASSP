//! Per-resident pointer history. The native pump decides the first double
//! click and owns capture; the interpreter never needs a list of old samples.
const std = @import("std");
const t = @import("../live_types.zig");

fn distance(p: t.Point, q: t.Point) u64 {
    return @max(@abs(@as(i64, p.x) - q.x), @abs(@as(i64, p.y) - q.y));
}

pub const Clicks = struct {
    count: u32 = 0,
    at: u64 = 0,
    scope: u32 = 0,
    button: u8 = 0,
    touch: bool = false,
    point: t.Point = .{},

    pub fn record(self: *Clicks, input: t.Input, hit: t.Hit, now: u64) u32 {
        // GTK and Win32 may classify subsequent presses as another pair,
        // or as singles. Count each exactly once (double presses have no up).
        const continuing = self.count >= 2 and self.button == input.button and self.scope == hit.scope and
            self.touch == input.touch and now -| self.at <= 500 and distance(input.point, self.point) < 4;
        self.* = .{
            .count = if (continuing) self.count +| 1 else if (input.kind == .double_click) 2 else 1,
            .at = now,
            .point = input.point,
            .scope = hit.scope,
            .button = input.button,
            .touch = input.touch,
        };
        return self.count;
    }
};

pub fn captures(input: t.Input, hit: t.Hit) bool {
    return hit.part == .shell and (input.button == 1 or input.button == 2 or (input.touch and input.button == 0));
}

pub const Stroke = struct {
    origin: t.Hit = .{},
    name: std.ArrayList(u8) = .empty,
    button: u8 = 0,
    touch: bool = false,
    last: t.Point = .{},
    client: t.Point = .{},
    angle: ?i32 = null,
    turn: i32 = 0,
    reach: u64 = 0,

    pub fn begin(self: *Stroke, gpa: std.mem.Allocator, input: t.Input, hit: t.Hit) !void {
        self.cancel();
        if (!captures(input, hit)) return;
        try self.name.appendSlice(gpa, hit.region.name);
        self.origin = hit;
        self.origin.region.name = self.name.items;
        self.button = input.button;
        self.touch = input.touch;
        self.last = hit.point;
        self.client = input.point;
    }

    pub fn cancel(self: *Stroke) void {
        self.name.clearRetainingCapacity();
        self.* = .{ .name = self.name };
    }

    const Step = struct { direction: t.Bytes, wheel: i32 = 0 };

    fn directionIndex(angle: i32) usize {
        return @intCast(@mod(@divTrunc(angle + 22, 45), 8));
    }

    pub fn sample(self: *Stroke, client: t.Point, point: t.Point) ?Step {
        // Apply the native drag threshold before converting motion to an
        // angle. A scaled window can have more pixels than logical units.
        if (distance(client, self.client) < 4 or std.meta.eql(point, self.last)) return null;
        const dx: f64 = @floatFromInt(@as(i64, point.x) - self.last.x);
        const dy: f64 = @floatFromInt(@as(i64, self.last.y) - point.y);
        const angle = @mod(@as(i32, @intFromFloat(@round(std.math.atan2(dy, dx) * (180.0 / std.math.pi)))), 360);
        const vertical = self.last.y -| point.y;
        self.last = point;
        self.client = client;
        const previous = self.angle;
        if (previous) |prev| {
            const turn = @mod(angle - prev + 180, 360) - 180;
            // Reversing along a straight line is not half a circle.
            if (turn == -180) self.turn = 0 else self.turn +|= turn;
        }
        self.angle = angle;
        const gap = distance(point, self.origin.point);
        self.reach = @max(self.reach, gap);
        if (@abs(self.turn) >= 270 and gap <= self.reach / 3) {
            const clockwise = self.turn < 0;
            self.turn = 0;
            return .{ .direction = if (clockwise) "circle.cw" else "circle.ccw" };
        }
        const directions = [_]t.Bytes{ "right", "right_up", "up", "left_up", "left", "left_down", "down", "right_down" };
        // Report one direction per stroke segment, not per native sample.
        // Touch samples also carry the incremental wheel fallback distance.
        const octant = directionIndex(angle);
        if (!self.touch and previous != null and directionIndex(previous.?) == octant) return null;
        return .{
            .direction = directions[octant],
            .wheel = if (self.touch and (octant == 2 or octant == 6)) vertical else 0,
        };
    }
};
