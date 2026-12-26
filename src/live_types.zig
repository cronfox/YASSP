//! Borrowed values at the boundaries of a resident Ghost. Strings are UTF-8
//! except for wire/raw. Receivers retaining a view must own its backing data.
const std = @import("std");
const sm = @import("surface/model.zig");
pub const Bytes = []const u8;
const Allocator = std.mem.Allocator;

pub const Pack = struct { name: Bytes, path: Bytes, folder: Bytes = "", sakura: Bytes = "", kero: Bytes = "" };
pub const Event = struct {
    id: Bytes,
    refs: []const ?Bytes = &.{},
    notify: bool = false,
    base: ?Bytes = null,
    sender: Bytes = "YASSP",
    sender_type: Bytes = "internal",
    external: bool = false,
    security_origin: ?Bytes = null,
    status: Bytes = "",
    age: ?u32 = null,
    surface: ?Bytes = null,
    wire: ?Bytes = null,
    notranslate: bool = false,
    // Local policy, never a SHIORI header. Do not relay private replies or
    // their context through OnOtherGhostTalk, including deferred completion.
    confidential: bool = false,
};
pub const Answer = struct {
    status: u16 = 204,
    raw: Bytes = "",
    value: ?Bytes = null,
    script: ?Bytes = null,
    notifies: []const Bytes = &.{},
    target: ?Bytes = null,
    extras: []const ?Bytes = &.{},
    age: ?u32 = null,
    external: bool = false,
};
pub const Dispatcher = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, Allocator, Event) anyerror!Answer,
    pub fn send(self: Dispatcher, arena: Allocator, event: Event) !Answer {
        return self.call(self.context, arena, event);
    }
};
pub const Directive = struct {
    kind: enum { raise, notify, embed, embedrestart },
    id: Bytes,
    refs: []const Bytes = &.{},
    target: ?Bytes = null,
    plugin: bool = false,
    external: bool = false,
    delay: ?u64 = null,
    repeat: bool = false,
};
pub const Variables = struct {
    username: Bytes = "",
    selfname: Bytes = "",
    selfname2: Bytes = "",
    keroname: Bytes = "",
    lastghostname: Bytes = "",
    lastobjectname: Bytes = "",
    year: u16 = 0,
    month: u8 = 0,
    day: u8 = 0,
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,
    screen_width: u32 = 0,
    screen_height: u32 = 0,
    elapsed_ms: u64 = 0,
    properties: []const Property = &.{},
    context: ?*const anyopaque = null,
    lookup: ?*const fn (*const anyopaque, Bytes, *[32]u8) ?Bytes = null,
    pub const Property = struct { name: Bytes, value: Bytes };
};
pub const Style = struct {
    name: ?Bytes = null,
    height: ?u16 = null,
    color: ?u32 = null,
    bold: ?bool = null,
    italic: ?bool = null,
    underline: ?bool = null,
    strike: ?bool = null,
};
pub const Span = struct { start: usize, end: usize, label: ?u32 = null, style: Style = .{} };
pub const Link = struct {
    label: Bytes,
    id: Bytes,
    refs: []const Bytes = &.{},
    anchor: bool = false,
    legacy: bool = false,
    external: bool = false,
};
pub const Actor = struct {
    scope: u32 = 0,
    surface: i32 = 0,
    balloon: i32 = 0,
    text: Bytes = "",
    spans: []const Span = &.{},
    links: []const Link = &.{},
    wait: bool = false,
    marker: bool = false,
    scroll: u32 = std.math.maxInt(u32),
    selected: ?u32 = null,
    binds: []const u32 = &.{},
    unbinds: []const u32 = &.{},
    frames: []const sm.Frame = &.{},
    offset: Point = .{},
    balloon_offset: Point = .{},
    alpha: u8 = 255,
};
pub const Scene = struct {
    actors: []const Actor,
    shell: Bytes,
    balloon: Bytes,
    shell_revision: u64 = 0,
    alpha: ?Bytes = null,
    paint_black: ?bool = null,
    no_move: bool = false,
    shell_scale: u32 = 100,
    balloon_scale: u32 = 100,
};
pub const Region = struct { name: Bytes = "", nodrag: bool = false, nocontextmenu: bool = false, no_move: bool = false };
pub const Point = struct { x: i32 = 0, y: i32 = 0 };
pub const Hit = struct {
    part: enum { empty, shell, balloon } = .empty,
    scope: u32 = 0,
    point: Point = .{},
    region: Region = .{},
    label: ?u32 = null,
};
pub const Frame = struct { bitmap: sm.Bitmap, origin: Point = .{} };
pub const Input = struct {
    kind: enum { tick, close, focus_lost, leave, move, down, up, double_click, wheel, drag_start, drag_end, key, text, drop, minimize, restore },
    point: Point = .{},
    button: u8 = 0,
    wheel: i32 = 0,
    key: Bytes = "",
    vk: u32 = 0,
    repeat: u32 = 1,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    text: Bytes = "",
    screen: Point = .{},
    hwnd: usize = 0,
    offscreen: bool = false,
};
pub const Update = struct {
    frame: ?Frame = null,
    done: bool = false,
    activate: bool = false,
    reset_position: bool = false,
    draggable: bool = false,
    pointer: bool = false,
    text_input: bool = false,
    popup: ?@import("menu.zig").Popup = null,
    topmost: ?bool = null,
};
pub const Driver = struct {
    context: *anyopaque,
    title: Bytes,
    update: *const fn (*anyopaque, Input) anyerror!Update,
    command: *const fn (*anyopaque, Control) anyerror!void,
    ended: *const std.Io.Event,
    presented: *std.Io.Event,

    pub fn send(self: Driver, input: Input) !Update {
        return self.update(self.context, input);
    }

    pub fn choose(self: Driver, cmd: Control) !void {
        return self.command(self.context, cmd);
    }

    pub fn stopping(self: Driver) bool {
        return self.ended.isSet();
    }
};
pub const Control = struct {
    kind: enum { none, close, quit, hide_balloon, reset, topmost, shell_scale, balloon_scale, switch_ghost, call_ghost, shell, balloon, dress, reload, communicate, input, close_input, teach, script, menu, bind, animation, property, get_property, set_property, surface, passive, other_talk, other_surface, install, settings },
    scope: u32 = 0,
    number: u32 = 0,
    value: Bytes = "",
    args: []const Bytes = &.{},
};
pub const Effect = union(enum) { directive: Directive, control: Control, finished, close };
pub const Resource = struct { id: Bytes, value: Bytes };
pub const Identity = struct {
    root: Bytes = "",
    selfname2: Bytes = "",
    name: Bytes,
    sakura: Bytes,
    kero: Bytes = "",
    shell: Pack,
    balloon: Pack,
    id: Bytes,
    hwnd: usize = 0,
    installed: []const Pack = &.{},
    shells: []const Pack = &.{},
    balloons: []const Pack = &.{},
    others: []const Bytes = &.{},
    first: bool = false,
    legacy: bool = false,
    reload: bool = false,
    previous: ?Bytes = null,
    caller: ?Bytes = null,
};
pub const Clock = struct {
    uptime_hours: u64 = 0,
    idle_seconds: u64 = 0,
    can_talk: bool = true,
    offscreen: bool = false,
    overlapping: bool = false,
};
