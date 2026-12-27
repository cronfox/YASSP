//! Script color names that refer to a Balloon palette stay symbolic until paint.
const std = @import("std");
const m = @import("../balloon/model.zig");
const named = @import("../css_colors.zig").named;

pub const Color = union(enum) {
    rgb: u32,
    default,
    disable,
    @"default.anchor",
    @"default.anchornotselect",
    @"default.anchorvisited",
    @"default.cursor",
    @"default.cursornotselect",
    @"default.plain",

    pub fn resolve(self: Color, theme: *const m.Styles) m.Color {
        return switch (self) {
            .rgb => |value| .{ .r = @truncate(value >> 16), .g = @truncate(value >> 8), .b = @truncate(value) },
            .default, .@"default.plain" => theme.body.color,
            .disable => theme.disabled.color,
            .@"default.anchor" => theme.hovered.font.color,
            .@"default.anchornotselect" => theme.anchor.font.color,
            .@"default.anchorvisited" => theme.visited.font.color,
            .@"default.cursor" => theme.selected.font.color,
            .@"default.cursornotselect" => theme.choice.font.color,
        };
    }
};

pub fn parse(args: []const []const u8) ?Color {
    if (args.len == 3) {
        var rgb: u32 = 0;
        for (args) |v| {
            const channel = if (std.mem.cutSuffix(u8, v, "%")) |raw| blk: {
                const n = std.fmt.parseFloat(f64, raw) catch return null;
                if (!(n >= 0 and n <= 100)) return null;
                break :blk @as(u8, @intFromFloat(@round(n * 255 / 100)));
            } else std.fmt.parseUnsigned(u8, v, 10) catch return null;
            rgb = (rgb << 8) | channel;
        }
        return .{ .rgb = rgb };
    }
    if (args.len != 1) return null;
    const value = args[0];
    if (std.mem.cutPrefix(u8, value, "#")) |hex| {
        if (hex.len != 3 and hex.len != 6) return null;
        var rgb: u32 = 0;
        for (hex) |c| {
            const digit: u32 = std.fmt.charToDigit(c, 16) catch return null;
            rgb = if (hex.len == 3) (rgb << 8) | (digit * 17) else (rgb << 4) | digit;
        }
        return .{ .rgb = rgb };
    }
    if (named.get(value)) |rgb| return .{ .rgb = @intCast(rgb) };
    inline for (@typeInfo(Color).@"union".field_names) |name| {
        if (@FieldType(Color, name) == void and std.mem.eql(u8, value, name)) return @unionInit(Color, name, {});
    }
    return null;
}
