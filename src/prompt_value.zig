//! Numeric InputBoxes share the single-line editor, but submit typed values.
const std = @import("std");
const t = @import("live_types.zig");
const Bytes = t.Bytes;

pub const Kind = enum {
    inputbox,
    passwordinput,
    dateinput,
    timeinput,
    ipinput,
    sliderinput,
    communicatebox,
    teachbox,

    pub fn of(c: t.Control) Kind {
        return switch (c.kind) {
            .teach => .teachbox,
            .communicate => .communicatebox,
            .input => if (c.args.len > 1) std.meta.stringToEnum(Kind, c.args[1]) orelse .inputbox else .inputbox,
            else => unreachable,
        };
    }

    pub fn structured(kind: Kind) bool {
        return switch (kind) {
            .dateinput, .timeinput, .ipinput, .sliderinput => true,
            else => false,
        };
    }

    pub fn completes(kind: Kind) bool {
        return switch (kind) {
            .inputbox, .communicatebox, .teachbox => true,
            else => false,
        };
    }
};

fn decimal(value: Bytes) ?i32 {
    const digits = std.mem.cutPrefix(u8, value, "-") orelse value;
    if (digits.len == 0 or std.mem.findNone(u8, digits, "0123456789") != null) return null;
    return std.fmt.parseInt(i32, value, 10) catch null;
}

pub const Slider = struct {
    min: i32 = 0,
    max: i32 = 100,

    fn clamp(self: Slider, n: i32) i32 {
        return std.math.clamp(n, self.min, self.max);
    }

    pub fn adjust(self: Slider, draft: Bytes, vk: u32) ?i32 {
        const n = self.clamp(decimal(draft) orelse 0);
        return switch (vk) {
            35 => self.max,
            36 => self.min,
            37, 40 => self.clamp(n -| 1),
            38, 39 => self.clamp(n +| 1),
            else => null,
        };
    }

    pub fn track(self: Slider, buf: *[64]u8, draft: Bytes) Bytes {
        const value = self.clamp(decimal(draft) orelse 0);
        const span = @as(i64, self.max) - self.min;
        const step: usize = if (span == 0) 0 else @intCast(@divTrunc(10 * (@as(i64, value) - self.min), span));
        var bar = "-----------".*;
        bar[step] = '#';
        return std.fmt.bufPrint(buf, "{d} <{s}> {d}  ", .{ self.min, bar, self.max }) catch unreachable;
    }
};

fn format(kind: Kind, buf: *[64]u8, n: [4]i32) Bytes {
    return switch (kind) {
        .sliderinput => std.fmt.bufPrint(buf, "{d}", .{n[0]}) catch unreachable,
        .ipinput => std.fmt.bufPrint(buf, "{d}.{d}.{d}.{d}", .{ n[0], n[1], n[2], n[3] }) catch unreachable,
        .dateinput, .timeinput => std.fmt.bufPrint(buf, "{d},{d},{d}", .{ n[0], n[1], n[2] }) catch unreachable,
        else => unreachable,
    };
}

/// Named --text replaces all positional components. Missing fields keep their
/// type's defaults; an impossible calendar date remains editable, not submitted.
pub fn initial(kind: Kind, slider: *Slider, positional: []const Bytes, named: ?Bytes, clock: t.Variables, buf: *[64]u8) ?Bytes {
    var n: [4]i32 = switch (kind) {
        .sliderinput => .{ 0, 0, 100, 0 },
        .ipinput => @splat(0),
        .dateinput => .{ clock.year, clock.month, clock.day, 0 },
        .timeinput => .{ clock.hour, clock.minute, clock.second, 0 },
        else => unreachable,
    };
    var fields = std.mem.splitAny(u8, named orelse "", if (kind == .ipinput) ",." else ",");
    const count: usize = if (kind == .ipinput) 4 else 3;
    for (n[0..count], 0..) |*v, i| {
        const field = if (named != null) fields.next() orelse break else if (i < positional.len) positional[i] else break;
        if (std.mem.startsWith(u8, field, "--")) break;
        if (field.len != 0) v.* = decimal(field) orelse return null;
    }
    if (named != null and fields.next() != null) return null;
    if (kind == .sliderinput) {
        if (n[1] > n[2]) return null;
        slider.* = .{ .min = n[1], .max = n[2] };
        n[0] = slider.clamp(n[0]);
    }
    return format(kind, buf, n);
}

pub fn submitted(kind: Kind, slider: Slider, draft: Bytes, buf: *[64]u8) ?Bytes {
    if (!kind.structured()) return draft;
    var n: [4]i32 = @splat(0);
    if (kind == .sliderinput) {
        n[0] = slider.clamp(decimal(draft) orelse return null);
    } else {
        const separators: Bytes = switch (kind) {
            .dateinput => ",-/",
            .timeinput => ",:",
            .ipinput => ",.",
            else => unreachable,
        };
        var parts = std.mem.splitAny(u8, draft, separators);
        const count: usize = if (kind == .ipinput) 4 else 3;
        for (n[0..count]) |*v| {
            const field = parts.next() orelse return null;
            if (std.mem.startsWith(u8, field, "-")) return null;
            v.* = decimal(field) orelse return null;
        }
        if (parts.next() != null) return null;
        switch (kind) {
            .dateinput => {
                if (n[0] < 1 or n[0] > 9999 or n[1] < 1 or n[1] > 12 or n[2] < 1) return null;
                if (n[2] > std.time.epoch.getDaysInMonth(@intCast(n[0]), @fromBackingInt(@intCast(n[1])))) return null;
            },
            .timeinput => if (n[0] > 23 or n[1] > 59 or n[2] > 59) return null,
            .ipinput => for (n) |v| {
                if (v > 255) return null;
            },
            else => unreachable,
        }
    }
    return format(kind, buf, n);
}
