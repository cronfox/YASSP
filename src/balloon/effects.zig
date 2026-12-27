//! Paint-only overrides. They do not change the shaped face or the advance.
const std = @import("std");
const m = @import("model.zig");
const color = @import("../sakura/font_color.zig");
const Effects = @This();
const is = std.mem.eql;

pub const disabled: Effects = .{ .shadow = .disable, .style = .disable, .outline = .disable };

// `none` must suppress even a shadow inherited from the selected label.
shadow: ?color.Color = .default,
style: enum { default, disable, offset, outline } = .default,
outline: enum { default, disable, on, off } = .default,

pub fn set(self: *Effects, key: m.Bytes, args: []const m.Bytes) void {
    if (is(u8, key, "shadowcolor")) {
        self.shadow = if (args.len == 1 and is(u8, args[0], "none")) null else color.parse(args) orelse return;
        return;
    }
    if (args.len != 1) return;
    const value = args[0];
    if (is(u8, key, "shadowstyle")) {
        self.style = std.meta.stringToEnum(@TypeOf(self.style), value) orelse return;
    } else if (is(u8, key, "outline")) {
        if (is(u8, value, "default")) self.outline = .default;
        if (is(u8, value, "disable")) self.outline = .disable;
        if (is(u8, value, "true") or is(u8, value, "1")) self.outline = .on;
        if (is(u8, value, "false") or is(u8, value, "0")) self.outline = .off;
    }
}

pub fn apply(self: *const Effects, font: *m.Font, theme: *const m.Styles, label: bool) void {
    font.shadow = if (self.shadow) |shade| switch (shade) {
        .default => font.shadow,
        .disable => theme.disabled.shadow,
        .@"default.cursor", .@"default.cursornotselect", .@"default.plain" => if (label) shade.resolve(theme) else font.shadow,
        else => shade.resolve(theme),
    } else null;
    font.shadow_style = switch (self.style) {
        .default => font.shadow_style,
        .disable => theme.disabled.shadow_style,
        .offset => .offset,
        .outline => .outline,
    };
    font.outline = switch (self.outline) {
        .default => font.outline,
        .disable => theme.disabled.outline,
        .on => true,
        .off => false,
    };
}

test "font effects preserve label defaults and take explicit overrides after hover selection" {
    const t = std.testing;
    const theme: m.Styles = .{
        .disabled = .{ .shadow = .{ .r = 1 }, .outline = true },
        .hovered = .{ .font = .{ .shadow = .{ .b = 2 }, .shadow_style = .outline } },
    };
    var effects: Effects = .{};
    effects.set("shadowcolor", &.{"none"});
    effects.set("outline", &.{"true"});
    var hovered = theme.hovered.font;
    effects.apply(&hovered, &theme, true);
    try t.expect(hovered.shadow == null and hovered.outline);
    effects.set("shadowcolor", &.{"default"});
    effects.set("outline", &.{"default"});
    hovered = theme.hovered.font;
    effects.apply(&hovered, &theme, true);
    try t.expectEqual(theme.hovered.font.shadow, hovered.shadow);
    try t.expect(!hovered.outline);
    effects.set("shadowcolor", &.{"disable"});
    effects.set("outline", &.{"disable"});
    effects.apply(&hovered, &theme, true);
    try t.expectEqual(theme.disabled.shadow, hovered.shadow);
    try t.expect(hovered.outline and hovered.shadow_style == .outline);
}
