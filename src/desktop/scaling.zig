//! Script scales are relative to the user's display setting. Keep both axes
//! signed, in hundredths of a percent, until the final image resampling.
const std = @import("std");
const Bytes = []const u8;

pub const Axes = struct {
    x: i32 = 10000,
    y: i32 = 10000,

    pub fn effective(self: Axes, user_percent: u32) Axes {
        const user: i32 = @intCast(user_percent);
        return .{ .x = @divTrunc(self.x * user, 100), .y = @divTrunc(self.y * user, 100) };
    }

    pub fn uniform(percent: u32) Axes {
        const axis = std.math.lossyCast(i32, @as(u64, percent) * 100);
        return .{ .x = axis, .y = axis };
    }

    pub fn text(buf: *[16]u8, value: i32, comptime suffix: Bytes) Bytes {
        const n = @abs(value);
        const sign = if (value < 0) @as(Bytes, "-") else "";
        if (n % 100 == 0) return std.fmt.bufPrint(buf, "{s}{d}" ++ suffix, .{ sign, n / 100 }) catch unreachable;
        if (n % 10 == 0) return std.fmt.bufPrint(buf, "{s}{d}.{d}" ++ suffix, .{ sign, n / 100, n % 100 / 10 }) catch unreachable;
        return std.fmt.bufPrint(buf, "{s}{d}.{d:0>2}" ++ suffix, .{ sign, n / 100, n % 100 }) catch unreachable;
    }
};

/// SERIKO scales the entire window, not one image layer. Keep concurrent
/// factors separate from the user's zoom and script tween until display.
pub const Animation = struct {
    x: f64 = 1,
    y: f64 = 1,

    pub fn include(self: *Animation, x: Bytes, y: Bytes) !void {
        self.x *= (std.fmt.parseFloat(f64, x) catch return error.InvalidScale) / 100;
        self.y *= (std.fmt.parseFloat(f64, y) catch return error.InvalidScale) / 100;
        if (!std.math.isFinite(self.x) or !std.math.isFinite(self.y)) return error.InvalidScale;
    }

    pub fn apply(self: Animation, axes: Axes) Axes {
        return .{ .x = axis(axes.x, self.x), .y = axis(axes.y, self.y) };
    }

    fn axis(value: i32, factor: f64) i32 {
        if (factor == 1 or value == 0) return value;
        // A zero animation axis leaves a one-pixel strip. A script-hidden
        // character (value == 0) must instead stay hidden.
        const scaled = @round(@as(f64, @floatFromInt(value)) * factor);
        if (scaled == 0) return if ((value < 0) != (factor < 0)) -1 else 1;
        const limit = std.math.maxInt(i32);
        return @intFromFloat(std.math.clamp(scaled, -limit, limit));
    }
};

pub const Request = struct {
    scale: Axes,
    ms: u32 = 0,
    wait: bool = false,

    fn axis(value: Bytes) ?i32 {
        const n = std.fmt.parseFloat(f64, value) catch return null;
        if (!std.math.isFinite(n)) return null;
        return @intFromFloat(@round(std.math.clamp(n, -1000, 1000) * 100));
    }

    pub fn parse(args: []const Bytes) ?Request {
        if (args.len == 0) return null;
        const x = axis(args[0]) orelse return null;
        var request: Request = .{ .scale = .{ .x = x, .y = x } };
        for (args[1..], 1..) |arg, i| {
            if (std.mem.eql(u8, arg, "--wait")) {
                request.wait = true;
            } else if (std.mem.cutPrefix(u8, arg, "--time=")) |ms| {
                request.ms = duration(ms) orelse return null;
            } else if (i == 1) {
                if (arg.len != 0) request.scale.y = axis(arg) orelse return null;
            } else if (i == 2) {
                request.ms = duration(arg) orelse return null;
            } else return null;
        }
        return request;
    }

    fn duration(value: Bytes) ?u32 {
        const ms = std.fmt.parseInt(i32, value, 10) catch return null;
        return @intCast(@max(0, ms));
    }
};

pub const Transition = struct {
    current: Axes = .{},
    goal: Axes = .{},
    from: Axes = .{},
    start: u64 = 0,
    end: u64 = 0,

    pub fn set(self: *Transition, request: Request, now: u64) void {
        self.from = self.current;
        self.goal = request.scale;
        self.start = now;
        self.end = now +| request.ms;
        if (request.ms == 0) self.current = request.scale;
    }

    pub fn tick(self: *Transition, now: u64) void {
        if (now >= self.end) {
            self.current = self.goal;
            return;
        }
        const elapsed: i64 = @intCast(now -| self.start);
        const duration: i64 = @intCast(self.end - self.start);
        inline for (.{ "x", "y" }) |axis| {
            const origin = @field(self.from, axis);
            const delta = @field(self.goal, axis) - origin;
            @field(self.current, axis) = @intCast(origin + @divTrunc(delta * elapsed, duration));
        }
    }
};
