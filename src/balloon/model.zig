//! Declared Balloon state only. All text is literal UTF-8, never SakuraScript.
const std = @import("std");
const t = @import("../live_types.zig");
pub const Bytes = []const u8;

pub const Fields = struct {
    base: std.StringHashMapUnmanaged(Bytes) = .empty,
    local: std.StringHashMapUnmanaged(Bytes) = .empty,

    pub fn get(self: *const Fields, key: Bytes) ?Bytes {
        return self.local.get(key) orelse self.base.get(key);
    }
};

pub const Point = struct { x: i32, y: i32 };
pub const Rect = struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,

    pub fn width(self: Rect) i32 {
        return @max(0, self.right - self.left);
    }

    pub fn height(self: Rect) i32 {
        return @max(0, self.bottom - self.top);
    }
};

pub const Position = enum { side, top, bottom };
pub const Geometry = struct {
    valid: Rect,
    origin: Point,
    wrap: i32,
    vertical: bool,
    arrow: [2]Point,
    wait: Point,
    online: Point,
    sstp: Point,
    sender: Point,
    sender_end: i32,
    number: Point,
    box: Rect,
    offset: Point,
    position: Position,
    /// Undecorated heights of this speaker's default left/right dialogue pair.
    side_heights: [2]?u32 = .{ null, null },
    limit: bool = true,
    dpi: u32 = 96,
};

pub const Color = struct { r: u8 = 0, g: u8 = 0, b: u8 = 0 };
pub const Font = struct {
    vertical: bool = false,
    files: ?*const @import("font_files.zig") = null,
    fallback: ?Bytes = null,
    name: Bytes = "ＭＳ ゴシック",
    height: u16 = 12,
    bold: bool = false,
    italic: bool = false,
    underline: bool = false,
    strike: bool = false,
    outline: bool = false,
    color: Color = .{},
    shadow: ?Color = null,
    shadow_style: enum { offset, outline } = .offset,
};

pub const Decoration = struct {
    font: Font = .{},
    /// Optional contrasting ink for a selection whose square is suppressed.
    unboxed_ink: ?Color = null,
    pen: Color = .{},
    brush: Color = .{},
    square: bool = false,
    underline: bool = false,
    blend: Bytes = "none",
};

pub const Styles = struct {
    body: Font = .{},
    disabled: Font = .{},
    sender: Font = .{},
    number: Font = .{},
    box: Font = .{},
    box_background: Color = .{ .r = 255, .g = 255, .b = 255 },
    placeholder: Color = .{},
    choice: Decoration = .{},
    selected: Decoration = .{},
    anchor: Decoration = .{},
    hovered: Decoration = .{},
    visited: Decoration = .{},
};

/// Coverage bytes in top-to-bottom row order. The pen is the logical top-left.
pub const Mask = struct {
    pixels: []const u8,
    width: u32,
    height: u32,
    stride: usize,
    x: i32 = 0,
    y: i32 = 0,
};

pub const Part = enum { arrow_up, arrow_down, marker, online, sstp, wait, ok_up, ok_down, cancel_up, cancel_down, mode_up, mode_down };
pub const Label = struct {
    text: Bytes,
    kind: enum { choice, anchor, visited } = .choice,
};
pub const Pressed = enum { ok, cancel, mode };
pub const Options = struct {
    scope: u32 = 0,
    input: bool = false,
    text: Bytes = "",
    /// Ordered half-open byte ranges. With spans, labels supply link metadata
    /// only; without spans, labels follow the body on separate lines.
    spans: []const t.Span = &.{},
    pictures: []const ?@import("../surface/model.zig").Bitmap = &.{},
    canvas: t.Point = .{},
    labels: []const Label = &.{},
    selected: ?u32 = null,
    disabled: bool = false,
    placeholder: bool = false,
    marker: bool = false,
    wait: bool = false,
    optional_wait: bool = false,
    online: ?u32 = null,
    optional_online: bool = false,
    online_elapsed_ms: ?u64 = null,
    inline_markers: bool = false,
    inline_marker: ?@import("../surface/model.zig").Bitmap = null,
    marker_outside: bool = false,
    sender: ?Bytes = null,
    number: ?Bytes = null,
    scroll: u32 = 0,
    up: bool = false,
    down: bool = false,
    font: ?Bytes = null,
    font_height: ?u16 = null,
    disabled_height: u16 = 12,
    font_files: ?*const @import("font_files.zig") = null,
    pressed: ?Pressed = null,
};

pub const Run = struct {
    text: Bytes,
    bounds: Rect,
    label: ?u32 = null,
    span: ?u32 = null,
    picture: ?u32 = null,
    /// A positioned strip of full block cells; bounds exclude row leading.
    block_color: ?Color = null,
};
pub const Page = struct {
    runs: []Run = &.{},
    lines: u32 = 0,
    first: u32 = 0,
    visible: u32 = 0,
    choice_clip: ?Rect = null,

    pub fn runClip(self: *const Page, run: Run, spans: []const t.Span, body: Rect) Rect {
        const choice = self.choice_clip orelse return body;
        const span = run.span orelse return body;
        return if (spans[span].compact_choice) choice else body;
    }
};
