//! SakuraScript balloon layout parameters. Slices borrow the token arena;
//! the player owns any values retained across script or embed boundaries.
const std = @import("std");
const t = @import("../live_types.zig");
const Token = @import("../sakura.zig").Token;
const Bytes = t.Bytes;

fn is(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn axis(field: Bytes, center: Bytes) error{InvalidAxis}!?t.Axis {
    var value = std.mem.trim(u8, field, " \t");
    if (value.len == 0 or is(value, "-")) return null;
    if (is(value, center)) return .{ .unit = .center };
    var result: t.Axis = .{};
    if (std.mem.cutPrefix(u8, value, "@")) |relative| {
        result.relative = true;
        value = relative;
    }
    if (std.mem.cutSuffix(u8, value, "em")) |n| {
        result.unit = .em;
        value = n;
    } else if (std.mem.cutSuffix(u8, value, "lh")) |n| {
        result.unit = .lh;
        value = n;
    } else if (std.mem.cutSuffix(u8, value, "%")) |n| {
        result.unit = .percent;
        value = n;
    } else if (std.mem.cutSuffix(u8, value, "px")) |n| {
        value = n;
    }
    result.value = std.fmt.parseFloat(f64, value) catch return error.InvalidAxis;
    if (!(@abs(result.value) <= 1 << 20)) return error.InvalidAxis;
    return result;
}

pub fn position(args: []const Bytes) ?t.Cursor {
    return .{
        .x = if (args.len > 0) axis(args[0], "centerx") catch return null else null,
        .y = if (args.len > 1) axis(args[1], "centery") catch return null else null,
    };
}

pub fn newline(field: Bytes) ?t.Inline {
    if (is(field, "half")) return .{ .newline = 50 };
    if (field.len == 0) return null;
    const value = std.mem.cutSuffix(u8, field, "%") orelse field;
    return .{ .newline = std.fmt.parseInt(i32, value, 10) catch return null };
}

fn clipping(value: Bytes) ?[4]i32 {
    var numbers = std.mem.tokenizeAny(u8, value, " \t");
    var rect: [4]i32 = undefined;
    for (&rect) |*n| n.* = std.fmt.parseInt(i32, numbers.next() orelse return null, 10) catch return null;
    if (numbers.next() != null or rect[2] <= rect[0] or rect[3] <= rect[1]) return null;
    return rect;
}

pub fn picture(token: *const Token) ?t.Picture {
    const args = token.args;
    if (args[0].len == 0) return null;
    var img: t.Picture = .{ .path = args[0] };
    if (args.len < 2 or !is(args[1], "inline")) img.at = position(args[1..]) orelse return null;
    var options = token.options();
    if (options.remaining.len > 0 and is(options.remaining[0], "opaque")) img.alpha = .@"opaque";
    while (options.next()) |opt| {
        const value = opt.value orelse continue;
        if (is(opt.name, "option")) {
            if (is(value, "opaque")) img.alpha = .@"opaque";
            if (is(value, "use_self_alpha")) img.alpha = .self;
            if (is(value, "foreground")) img.foreground = true;
            if (is(value, "background")) img.foreground = false;
            if (is(value, "fixed")) img.fixed = img.at != null;
        } else if (is(opt.name, "clipping")) {
            img.clip = clipping(value) orelse return null;
        } else if (is(opt.name, "scaling")) {
            img.scaling = value;
        }
    }
    return img;
}
