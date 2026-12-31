const std = @import("std");
const lang = @import("../i18n.zig");
const model = @import("../surface/model.zig");
const t = @import("../live_types.zig");
const geometry = @import("../desktop/screen.zig");
const drops = @import("../input/drop.zig");
const Bitmap = model.Bitmap;

const gtk = @import("../platform/gtk.zig");
const W = gtk.Widget;
const Handle = *anyopaque;
const menu = @import("../menu/wx.zig");
const wx = @import("../ui/wx.zig");
const common = @import("common.zig");
const feedback = @import("feedback.zig");
const groups = @import("../desktop/window_groups.zig");
const Point = common.Point;
const Rect = common.Rect;
const Size = common.Size;
const Layer = @import("wayland.zig");
const Zoom = common.Zoom;
const Buttons = common.Buttons;
const View = common.View(.fixed16);

fn onScreen(area: Rect, width: c_int, height: c_int) Rect {
    // RandR can advertise a larger mode than the actual X root.
    const x = @max(0, area.x);
    const y = @max(0, area.y);
    const right = @min(width, area.x +| area.w);
    const bottom = @min(height, area.y +| area.h);
    if (right <= x or bottom <= y) return .{ .x = 0, .y = 0, .w = width, .h = height };
    return .{ .x = x, .y = y, .w = right - x, .h = bottom - y };
}

// Common prefixes of GTK 3's GdkEvent union. Coordinates, monitor bounds,
// Cairo regions and window sizes all use the same logical units, even on HiDPI.
const EventKind = enum(c_int) {
    delete = 0,
    motion = 3,
    button_press = 4,
    double_press = 5,
    button_release = 7,
    key_press = 8,
    key_release = 9,
    leave = 11,
    focus = 12,
    configure = 13,
    scroll = 31,
    window_state = 32,
    grab_broken = 35,
    _,
};
const Header = extern struct { kind: EventKind, window: Handle, sent: i8, time: u32 };
const Key = extern struct { header: Header, state: u32, value: u32, len: c_int, text: ?[*]u8, code: u16, group: u8 };
const Mouse = extern struct { header: Header, x: f64, y: f64, axes: ?Handle, state: u32, button: u32 };
const Scroll = extern struct { header: Header, x: f64, y: f64, state: u32, direction: c_int, device: Handle, root_x: f64, root_y: f64, dx: f64, dy: f64 };
const Event = extern union {
    kind: EventKind,
    key: Key,
    mouse: Mouse,
    scroll: Scroll,
    focus: extern struct { kind: c_int, window: Handle, sent: i8, gained: i16 },
    configure: extern struct { kind: c_int, window: Handle, sent: i8, x: c_int, y: c_int },
    state: extern struct { kind: c_int, window: Handle, sent: i8, changed: u32, current: u32 },
};

const Strings = [*:null]?[*:0]u8;
const Api = struct {
    gtk_window_new: *const fn (c_int) callconv(.c) *W,
    gtk_window_group_new: *const fn () callconv(.c) Handle,
    gtk_window_group_add_window: *const fn (Handle, *W) callconv(.c) void,
    gtk_window_group_remove_window: *const fn (Handle, *W) callconv(.c) void,
    gtk_window_set_decorated: *const fn (*W, c_int) callconv(.c) void,
    gtk_window_set_transient_for: *const fn (*W, *W) callconv(.c) void,
    gtk_window_set_focus_on_map: *const fn (*W, c_int) callconv(.c) void,
    gtk_window_set_accept_focus: *const fn (*W, c_int) callconv(.c) void,
    gtk_window_set_skip_taskbar_hint: *const fn (*W, c_int) callconv(.c) void,
    gtk_window_set_skip_pager_hint: *const fn (*W, c_int) callconv(.c) void,
    gtk_widget_hide: *const fn (*W) callconv(.c) void,
    gtk_window_set_titlebar: *const fn (*W, *W) callconv(.c) void,
    gtk_header_bar_new: *const fn () callconv(.c) *W,
    gtk_window_set_resizable: *const fn (*W, c_int) callconv(.c) void,
    gtk_window_set_keep_above: *const fn (*W, c_int) callconv(.c) void,
    gtk_window_iconify: *const fn (*W) callconv(.c) void,
    gtk_window_deiconify: *const fn (*W) callconv(.c) void,
    gtk_window_resize: *const fn (*W, c_int, c_int) callconv(.c) void,
    gtk_window_move: *const fn (*W, c_int, c_int) callconv(.c) void,
    gtk_window_get_position: *const fn (*W, *c_int, *c_int) callconv(.c) void,
    gtk_window_begin_move_drag: *const fn (*W, c_int, c_int, c_int, u32) callconv(.c) void,
    gtk_widget_set_app_paintable: *const fn (*W, c_int) callconv(.c) void,
    gtk_widget_set_size_request: *const fn (*W, c_int, c_int) callconv(.c) void,
    gtk_widget_get_allocated_width: *const fn (*W) callconv(.c) c_int,
    gtk_widget_get_allocated_height: *const fn (*W) callconv(.c) c_int,
    gtk_widget_get_scale_factor: *const fn (*W) callconv(.c) c_int,
    gtk_widget_get_settings: *const fn (*W) callconv(.c) Handle,
    g_object_get: *const fn (Handle, [*:0]const u8, ...) callconv(.c) void,
    gtk_widget_set_opacity: *const fn (*W, f64) callconv(.c) void,
    gtk_widget_input_shape_combine_region: *const fn (*W, Handle) callconv(.c) void,
    gtk_widget_set_visual: *const fn (*W, Handle) callconv(.c) void,
    gdk_display_get_default_screen: *const fn (Handle) callconv(.c) Handle,
    gdk_screen_get_system_visual: *const fn (Handle) callconv(.c) Handle,
    gdk_visual_get_depth: *const fn (Handle) callconv(.c) c_int,
    gdk_display_get_default_seat: *const fn (Handle) callconv(.c) ?Handle,
    gdk_seat_get_pointer: *const fn (Handle) callconv(.c) ?Handle,
    gdk_device_get_position: *const fn (Handle, ?*Handle, *c_int, *c_int) callconv(.c) void,
    gdk_window_get_origin: *const fn (Handle, *c_int, *c_int) callconv(.c) c_int,
    gdk_window_restack: *const fn (Handle, Handle, c_int) callconv(.c) void,
    gdk_window_raise: *const fn (Handle) callconv(.c) void,
    gdk_window_lower: *const fn (Handle) callconv(.c) void,
    gtk_widget_add_events: *const fn (*W, c_int) callconv(.c) void,
    gtk_widget_queue_draw: *const fn (*W) callconv(.c) void,
    gtk_widget_add_tick_callback: *const fn (*W, *const fn (*W, Handle, *Window) callconv(.c) c_int, *Window, ?Handle) callconv(.c) c_uint,
    gtk_widget_remove_tick_callback: *const fn (*W, c_uint) callconv(.c) void,
    g_type_name_from_instance: *const fn (Handle) callconv(.c) [*:0]const u8,
    gdk_screen_get_rgba_visual: *const fn (Handle) callconv(.c) ?Handle,
    gdk_screen_get_root_window: *const fn (Handle) callconv(.c) Handle,
    gdk_window_get_width: *const fn (Handle) callconv(.c) c_int,
    gdk_window_get_height: *const fn (Handle) callconv(.c) c_int,
    gdk_display_get_primary_monitor: *const fn (Handle) callconv(.c) ?Handle,
    gdk_display_get_monitor: *const fn (Handle, c_int) callconv(.c) ?Handle,
    gdk_display_get_n_monitors: *const fn (Handle) callconv(.c) c_int,
    gdk_display_get_monitor_at_window: *const fn (Handle, Handle) callconv(.c) ?Handle,
    gdk_display_get_monitor_at_point: *const fn (Handle, c_int, c_int) callconv(.c) ?Handle,
    gdk_monitor_get_workarea: *const fn (Handle, *Rect) callconv(.c) void,
    gdk_monitor_get_geometry: *const fn (Handle, *Rect) callconv(.c) void,
    gdk_monitor_get_scale_factor: *const fn (Handle) callconv(.c) c_int,
    gdk_event_get_root_coords: *const fn (*const Event, *f64, *f64) callconv(.c) c_int,
    gdk_event_get_source_device: *const fn (*const Event) callconv(.c) ?Handle,
    gdk_device_get_source: *const fn (Handle) callconv(.c) c_int,
    gdk_event_peek: *const fn () callconv(.c) ?*Event,
    gdk_event_free: *const fn (*Event) callconv(.c) void,
    gdk_cursor_new_from_name: *const fn (Handle, [*:0]const u8) callconv(.c) ?Handle,
    gdk_cursor_new_from_pixbuf: *const fn (Handle, Handle, c_int, c_int) callconv(.c) ?Handle,
    gdk_pixbuf_get_width: *const fn (Handle) callconv(.c) c_int,
    gdk_pixbuf_get_height: *const fn (Handle) callconv(.c) c_int,
    gdk_pixbuf_get_option: *const fn (Handle, [*:0]const u8) callconv(.c) ?[*:0]const u8,
    gdk_pixbuf_loader_new_with_type: *const fn ([*:0]const u8, ?Handle) callconv(.c) ?Handle,
    gdk_pixbuf_loader_write: *const fn (Handle, [*]const u8, usize, ?Handle) callconv(.c) c_int,
    gdk_pixbuf_loader_close: *const fn (Handle, ?Handle) callconv(.c) c_int,
    gdk_pixbuf_loader_get_pixbuf: *const fn (Handle) callconv(.c) ?Handle,
    gdk_pixbuf_loader_get_animation: *const fn (Handle) callconv(.c) ?Handle,
    gdk_pixbuf_animation_get_iter: *const fn (Handle, ?Handle) callconv(.c) ?Handle,
    gdk_pixbuf_animation_iter_advance: *const fn (Handle, ?Handle) callconv(.c) c_int,
    gdk_pixbuf_animation_iter_get_pixbuf: *const fn (Handle) callconv(.c) ?Handle,
    gtk_widget_trigger_tooltip_query: *const fn (*W) callconv(.c) void,
    gtk_widget_set_tooltip_text: *const fn (*W, ?[*:0]const u8) callconv(.c) void,
    gdk_window_set_cursor: *const fn (Handle, ?Handle) callconv(.c) void,
    gdk_window_set_event_compression: *const fn (Handle, c_int) callconv(.c) void,
    gdk_window_input_shape_combine_region: *const fn (Handle, Handle, c_int, c_int) callconv(.c) void,
    gdk_window_shape_combine_region: *const fn (Handle, Handle, c_int, c_int) callconv(.c) void,
    gdk_window_set_opaque_region: *const fn (Handle, ?Handle) callconv(.c) void,
    cairo_image_surface_create: *const fn (c_int, c_int, c_int) callconv(.c) Handle,
    cairo_image_surface_get_data: *const fn (Handle) callconv(.c) [*]u8,
    cairo_surface_status: *const fn (Handle) callconv(.c) c_int,
    cairo_surface_flush: *const fn (Handle) callconv(.c) void,
    cairo_surface_mark_dirty: *const fn (Handle) callconv(.c) void,
    cairo_surface_destroy: *const fn (Handle) callconv(.c) void,
    cairo_region_create: *const fn () callconv(.c) Handle,
    cairo_region_create_rectangles: *const fn ([*]const Rect, c_int) callconv(.c) Handle,
    cairo_region_status: *const fn (Handle) callconv(.c) c_int,
    cairo_region_destroy: *const fn (Handle) callconv(.c) void,
    cairo_set_source_surface: *const fn (Handle, Handle, f64, f64) callconv(.c) void,
    cairo_set_operator: *const fn (Handle, c_int) callconv(.c) void,
    cairo_get_source: *const fn (Handle) callconv(.c) Handle,
    cairo_pattern_set_filter: *const fn (Handle, c_int) callconv(.c) void,
    cairo_paint: *const fn (Handle) callconv(.c) void,
    gtk_im_multicontext_new: *const fn () callconv(.c) Handle,
    gtk_im_context_set_client_window: *const fn (Handle, ?Handle) callconv(.c) void,
    gtk_im_context_set_use_preedit: *const fn (Handle, c_int) callconv(.c) void,
    gtk_im_context_focus_in: *const fn (Handle) callconv(.c) void,
    gtk_im_context_focus_out: *const fn (Handle) callconv(.c) void,
    gtk_im_context_reset: *const fn (Handle) callconv(.c) void,
    gtk_im_context_filter_keypress: *const fn (Handle, *const Key) callconv(.c) c_int,
    gtk_key_snooper_install: *const fn (*const fn (?*W, *const Key, *Pump) callconv(.c) c_int, *Pump) callconv(.c) u32,
    gtk_key_snooper_remove: *const fn (u32) callconv(.c) void,
    gtk_drag_dest_set: *const fn (*W, c_int, ?Handle, c_int, c_int) callconv(.c) void,
    gtk_drag_dest_add_uri_targets: *const fn (*W) callconv(.c) void,
    gtk_drag_dest_add_text_targets: *const fn (*W) callconv(.c) void,
    gtk_drag_dest_find_target: *const fn (*W, Handle, ?Handle) callconv(.c) ?Handle,
    gtk_drag_get_data: *const fn (*W, Handle, Handle, u32) callconv(.c) void,
    gtk_drag_finish: *const fn (Handle, c_int, c_int, u32) callconv(.c) void,
    gdk_drag_context_get_actions: *const fn (Handle) callconv(.c) c_int,
    gtk_selection_data_get_length: *const fn (Handle) callconv(.c) c_int,
    gtk_selection_data_get_text: *const fn (Handle) callconv(.c) ?[*:0]u8,
    gtk_selection_data_get_uris: *const fn (Handle) callconv(.c) ?Strings,
    g_filename_from_uri: *const fn ([*:0]const u8, *?[*:0]u8, ?Handle) callconv(.c) ?[*:0]u8,
    g_strfreev: *const fn (Strings) callconv(.c) void,
    g_idle_add: *const fn (*const fn (*Window) callconv(.c) c_int, *Window) callconv(.c) c_uint,
    g_timeout_add: *const fn (u32, *const fn (*Pump) callconv(.c) c_int, *Pump) callconv(.c) u32,
    g_source_remove: *const fn (u32) callconv(.c) c_int,
    g_get_monotonic_time: *const fn () callconv(.c) i64,

    fn primaryMonitor(self: *const Api, display: Handle) !Handle {
        if (self.gdk_display_get_n_monitors(display) <= 0) return error.NoMonitor;
        return self.gdk_display_get_primary_monitor(display) orelse
            self.gdk_display_get_monitor(display, 0) orelse error.NoMonitor;
    }

    fn includesMonitor(self: *const Api, display: Handle, target: Handle) bool {
        const count = self.gdk_display_get_n_monitors(display);
        if (count <= 0) return false;
        var found = false;
        for (0..@as(usize, @intCast(count))) |i| {
            const m = self.gdk_display_get_monitor(display, @intCast(i)) orelse return false;
            if (m == target) found = true;
        }
        return found;
    }

    fn initialSize(self: *const Api, display: Handle) t.Point {
        // As for headless startup, an unknown size is not a display sample.
        // Don't block OnBoot or the resident's control pipe on an output.
        const primary = self.primaryMonitor(display) catch return .{};
        if (!self.includesMonitor(display, primary)) return .{};
        var area: Rect = undefined;
        self.gdk_monitor_get_geometry(primary, &area);
        if (area.w <= 0 or area.h <= 0) return .{};
        return .{ .x = area.w, .y = area.h };
    }
};

pub fn initialScreen() !t.Point {
    _ = try wx.get();
    const api = try gtk.load(Api);
    return api.initialSize(gtk.api.gdk_display_get_default());
}

test "GTK uses the decoded CUR size when the loader omits the hotspot" {
    // Two CUR directory entries, one for each size. An absent hotspot
    // cannot be forwarded as -1 to XRenderCreateCursor.
    const size_and_offset = "\x00\x00\x00\x00\x00\x00\x00\x00";
    const dir = "\x00\x00\x02\x00\x02\x00" ++
        "\x10\x10\x00\x00\x05\x00\x07\x00" ++ size_and_offset ++
        "\x20\x20\x00\x00\x0a\x00\x0b\x00" ++ size_and_offset;
    try std.testing.expectEqual(t.Point{ .x = 10, .y = 11 }, cursorHotspot(dir, 32, 32, null, null));
    try std.testing.expectEqual(t.Point{ .x = 5, .y = 7 }, cursorHotspot(dir, 16, 16, null, null));
    try std.testing.expectEqual(t.Point{}, cursorHotspot(dir, 48, 48, null, null));
    try std.testing.expectEqual(t.Point{ .x = 2, .y = 4 }, cursorHotspot("", 16, 16, "2", "4"));
    try std.testing.expectEqual(t.Point{}, cursorHotspot("", 16, 16, "16", "4"));
    try std.testing.expectEqual(t.Point{}, cursorHotspot("", 16, 16, null, null));
}

fn cursorHotspot(data: []const u8, width: i32, height: i32, hot_x: ?[*:0]const u8, hot_y: ?[*:0]const u8) t.Point {
    if (hot_x != null and hot_y != null) {
        const x = std.fmt.parseUnsigned(u16, std.mem.span(hot_x.?), 10) catch return .{};
        const y = std.fmt.parseUnsigned(u16, std.mem.span(hot_y.?), 10) catch return .{};
        if (x < width and y < height) return .{ .x = x, .y = y };
    }
    // Some GdkPixbuf ICO loaders omit x_hot/y_hot even for valid CURs.
    // Use the matching directory entry, not the first size in the file.
    if (data.len < 6 or !std.mem.startsWith(u8, data, "\x00\x00\x02\x00")) return .{};
    const count = std.mem.readInt(u16, data[4..6], .little);
    if (count > (data.len - 6) / 16) return .{};
    for (0..count) |i| {
        const entry = data[6 + i * 16 ..][0..16];
        const w: i32 = if (entry[0] == 0) 256 else entry[0];
        const h: i32 = if (entry[1] == 0) 256 else entry[1];
        if (w != width or h != height) continue;
        const x = std.mem.readInt(u16, entry[4..6], .little);
        const y = std.mem.readInt(u16, entry[6..8], .little);
        if (x < width and y < height) return .{ .x = x, .y = y };
    }
    return .{};
}

fn zoomKey(key: u32) ?Zoom.Action {
    return Zoom.key(switch (key) {
        0xffab => '+',
        0xffbd => '=',
        0xffad => '-',
        0xffb0 => '0',
        else => key,
    });
}

test "a smooth scroll burst larger than i32 still zooms to the limit and reverses normally" {
    const size: Size = .{ .w = 8, .h = 8 };
    var zoom: Zoom = .{};
    var wheel: f32 = 0;
    try std.testing.expectEqual(32, zoom.resize(size, .{ .steps = detents(&wheel, 0x1p31, 0) }).?.w);
    try std.testing.expectEqual(2, zoom.resize(size, .{ .steps = detents(&wheel, -0x1p32, 0) }).?.w);
    try std.testing.expectEqual(0, detents(&wheel, 0.5, 0));
    try std.testing.expectEqual(4, zoom.resize(size, .{ .steps = detents(&wheel, 0.5, 0) }).?.w);
}

fn detents(remainder: *f32, y: f32, direction: u32) i32 {
    if (!std.math.isFinite(y)) return 0;
    remainder.* += if (direction == 1) -y else y;
    const ticks = @trunc(remainder.*);
    remainder.* -= ticks;
    return std.math.lossyCast(i32, ticks);
}

fn render(view: View, gpa: std.mem.Allocator, pixels: []u32, rects: *std.ArrayList(Rect)) !void {
    rects.clearRetainingCapacity();
    var runs = view.paint(pixels);
    while (runs.next()) |rect| try rects.append(gpa, rect);
}

fn inputRects(bitmap: model.Bitmap, gpa: std.mem.Allocator, rects: *std.ArrayList(Rect)) !void {
    rects.clearRetainingCapacity();
    var runs: common.InputRuns = .{ .pixels = bitmap.pixels, .width = bitmap.width };
    while (runs.next()) |rect| try rects.append(gpa, rect);
}

fn diagnosticStream() ?std.Io.File {
    // Probe before GTK can reuse a closed fd 2 for its display connection.
    const stderr = std.Io.File.stderr();
    return if (std.c.fcntl(stderr.handle, std.c.F.GETFD) < 0) null else stderr;
}

// GTK sends drag-leave before drag-drop. A selection requested on entry
// may still be in flight then; it must never install anything on its own.
const DragSelection = struct {
    id: u64 = 0,
    entry_context: ?Handle = null,
    hovering: ?Handle = null,
    pending: ?Handle = null,
    committed: bool = false,
    pending_entry: bool = false,

    fn motion(self: *DragSelection, context: Handle) bool {
        if (self.committed or self.hovering == context) return false;
        self.id = drops.newGesture();
        self.entry_context = context;
        self.hovering = context;
        if (self.pending == context) return false;
        self.pending = context;
        return true;
    }

    fn leave(self: *DragSelection, context: Handle) void {
        if (self.hovering == context) self.hovering = null;
    }

    fn commit(self: *DragSelection, context: Handle) bool {
        const request = self.pending != context;
        const id = if (self.entry_context == context) self.id else drops.newGesture();
        self.* = .{ .id = id, .pending = context, .committed = true, .pending_entry = !request };
        return request;
    }

    // Each element is a drop_enter flag. A quick release reuses the data
    // requested on entry, not the event: deliver both phases in order.
    fn receive(self: *DragSelection, context: Handle) ?[]const bool {
        if (self.pending != context) return null;
        self.pending = null;
        if (self.committed) {
            const both = self.pending_entry;
            self.* = .{};
            return if (both) &.{ true, false } else &.{false};
        }
        return if (self.hovering == context) &.{true} else null;
    }
};

fn appendDrop(gpa: std.mem.Allocator, paths: *std.ArrayList(u8), path: []const u8) !void {
    if (path.len == 0 or std.mem.findAny(u8, path, "\r\n\x00\x01") != null) return;
    if (paths.items.len != 0) try paths.append(gpa, 1);
    try paths.appendSlice(gpa, path);
}

// Prefer the active layout's GDK keysym. XKB keycodes on both Linux
// backends are evdev codes plus 8; fall back to physical shortcuts for
// non-Latin layouts and shifted number rows.
fn virtualKey(key: u32, code: u16) u32 {
    return switch (key) {
        'a'...'z' => key - 'a' + 'A',
        'A'...'Z', '0'...'9', ' ' => key,
        0xff08 => 8,
        0xff09, 0xff89, 0xfe20 => 9,
        0xff0b, 0xff9d => 12,
        0xff0d, 0xff8d => 13,
        0xffe1, 0xffe2 => 16,
        0xffe3, 0xffe4 => 17,
        0xffe9, 0xffea, 0xfe03 => 18,
        0xff13 => 19,
        0xffe5 => 20,
        0xff25...0xff27, 0xff2d, 0xff2e => 21,
        0xff21 => 25,
        0xff1b => 27,
        0xff23 => 28,
        0xff22 => 29,
        0xff80 => 32,
        0xff55, 0xff9a => 33,
        0xff56, 0xff9b => 34,
        0xff57, 0xff9c => 35,
        0xff50, 0xff95 => 36,
        0xff51...0xff54 => key - 0xff51 + 37,
        0xff96...0xff99 => key - 0xff96 + 37,
        0xff61, 0xff15 => 44,
        0xff63, 0xff9e => 45,
        0xffff, 0xff9f => 46,
        0xff6a => 47,
        0xffeb, 0xffec => key - 0xffeb + 91,
        0xff67 => 93,
        0xffb0...0xffb9 => key - 0xffb0 + 96,
        0xffaa...0xffaf => key - 0xffaa + 106,
        0xffbe...0xffd5 => key - 0xffbe + 112,
        0xff91...0xff94 => key - 0xff91 + 112,
        0xff7f => 144,
        0xff14 => 145,
        0xffbd => 146,
        ':' => 186,
        ';', '=', '+' => 187,
        ',', '<' => 188,
        '-', '_' => 189,
        '.', '>' => 190,
        '/', '?' => 191,
        '@', '`', '~' => 192,
        '[', '{' => 219,
        '\\', '|' => 220,
        ']', '}' => 221,
        '^', '\'', '"' => 222,
        else => switch (code) {
            10...18 => '1' + @as(u32, code) - 10,
            19 => '0',
            24...33 => "QWERTYUIOP"[code - 24],
            38...46 => "ASDFGHJKL"[code - 38],
            52...58 => "ZXCVBNM"[code - 52],
            59 => 188,
            94, 97 => 226,
            132 => 220,
            else => 0,
        },
    };
}

fn keyInput(symbol: u32, code: u16, state: u32) t.Input {
    return .{
        .kind = .key,
        .vk = virtualKey(symbol, code),
        .physical_vk = switch (symbol) {
            0xffe1...0xffe4 => 160 + symbol - 0xffe1, // Shift_L/R, Control_L/R
            0xffe9 => 164,
            0xffea, 0xfe03 => 165, // Alt_R, ISO_Level3_Shift
            else => 0,
        },
        .ctrl = state & 4 != 0,
        .shift = state & 1 != 0,
        .alt = state & 8 != 0,
    };
}

const KeyState = struct {
    repeat: u32 = 0,
    vk: u8 = 0,
    physical_vk: u8 = 0,
    owner: enum { window, ime, menu } = .window,

    fn imePress(self: *KeyState) void {
        // Only the original press can establish ownership. A repeat
        // consumed by a newly opened editor still owes the driver an up.
        if (self.repeat == 0) self.owner = .ime;
    }

    fn transition(self: *KeyState, event: t.Input, pressed: bool) ?t.Input {
        if (self.owner != .window) return null;
        // Releasing Shift or switching layout can change the keysym while
        // a key is held. Finish the same key that the driver saw go down.
        if (self.repeat == 0) {
            if (!pressed or event.vk == 0) return null;
            self.vk = @intCast(event.vk);
            self.physical_vk = @intCast(event.physical_vk);
        }
        var input = event;
        input.vk = self.vk;
        input.physical_vk = self.physical_vk;
        input.key = @import("../input/interaction.zig").keyName(self.vk);
        input.key_up = !pressed;
        if (pressed) {
            self.repeat +|= 1;
            input.repeat = self.repeat;
        } else self.repeat = 0;
        return input;
    }
};

// X11 without detectable autorepeat reports a synthetic release/press
// pair. The second event still counts as another normal key press.
fn repeatPair(release: *const Key, next: *const Event) bool {
    return next.kind == .key_press and next.key.header.window == release.header.window and
        next.key.header.time == release.header.time and next.key.code == release.code and
        (release.code != 0 or next.key.value == release.value);
}

fn offerToIme(input: *const t.Input) bool {
    // Plain Return can confirm an in-progress composition. Ctrl+Return
    // is an editor command, not text for the IM to commit.
    if (input.ctrl and input.vk == 13) return false;
    return @import("../input/interaction.zig").shortcut(input) == null;
}

// GDK scales the window's logical coordinates when it paints our Cairo
// surface. Only a difference between output and backing scales remains.
// GdkScreen resolution and gtk-xft-dpi are font settings, not UI zoom.
fn logicalDpi(monitor_scale: c_int, backing_scale: c_int) u32 {
    if (monitor_scale <= 0 or backing_scale <= 0) return 96;
    const physical = @as(i64, monitor_scale) * 96;
    return std.math.lossyCast(u32, @divTrunc(physical + @divTrunc(backing_scale, 2), backing_scale));
}

const Mode = union(enum) { preview: Bitmap, desktop: t.Driver };

fn relativePosition(at: t.Point, origin: t.Point) t.Point {
    return .{ .x = at.x -| origin.x, .y = at.y -| origin.y };
}

fn dragPosition(at: t.Point, anchor: t.Point, local: t.Point) t.Point {
    const delta = relativePosition(local, anchor);
    return .{ .x = at.x +| delta.x, .y = at.y +| delta.y };
}

fn workArea(rect: Rect) t.Area {
    return .{ .x = rect.x, .y = rect.y, .w = rect.w, .h = rect.h };
}

fn layerMargins(work: Rect, rect: t.Area, top: bool) t.Point {
    // Both parts of a pair use the same reference edge, even when the
    // Balloon is on the opposite half of the output.
    return .{
        .x = rect.x -| work.x,
        .y = if (top) rect.y -| work.y else work.y +| work.h -| rect.y -| rect.h,
    };
}

fn monitorPoint(bounds: t.Area) Point {
    return .{ .x = bounds.x +| @divFloor(bounds.w, 2), .y = bounds.y +| @divFloor(bounds.h, 2) };
}

fn primaryRelative(rect: t.Area, origin: t.Point) t.Area {
    return .{ .x = rect.x -| origin.x, .y = rect.y -| origin.y, .w = rect.w, .h = rect.h };
}

fn clipsShell(area: t.Area, shell: t.Area) bool {
    return shell.x < area.x or shell.y < area.y or
        @as(i64, shell.x) + shell.w > @as(i64, area.x) + area.w or
        @as(i64, shell.y) + shell.h > @as(i64, area.y) + area.h;
}

const Sample = struct {
    client: t.Point = .{},
    root: ?t.Point = null,

    // X11 reports physical pointer displacement even if a script moves the
    // bitmap underneath the mouse. Keep client coordinates for SHIORI.
    fn pointer(self: Sample) t.Point {
        return self.root orelse self.client;
    }
};

// Keep the newest sample for one display frame. Wayland motion is local
// to the last surface commit; X11 reports absolute root coordinates.
const PendingDrag = struct {
    point: ?t.Point = null,
    widget: *W = undefined,
    tag: c_uint = undefined,

    fn stage(self: *PendingDrag, point: t.Point) bool {
        const first = self.point == null;
        self.point = point;
        return first;
    }

    fn take(self: *PendingDrag, at: t.Point, anchor: t.Point) ?t.Point {
        const point = self.point orelse return null;
        self.point = null;
        return dragPosition(at, anchor, point);
    }

    fn cancel(self: *PendingDrag, api: *const Api) void {
        if (self.point == null) return;
        api.gtk_widget_remove_tick_callback(self.widget, self.tag);
        self.point = null;
    }
};

const Pump = struct {
    gpa: std.mem.Allocator,
    mode: Mode,
    api: *const Api,
    display: Handle,
    screen: Handle,
    x11: bool,
    layer: ?*const Layer,
    outputs: std.ArrayList(Layer.WorkArea) = .empty,
    suspended: bool = false,
    defer_maps: bool = false,
    // Keep only values for offline layout. Geometry slices are borrowed for
    // one send; GdkMonitor pointers may already be invalid on the next tick.
    last_tick: ?t.Input = null,
    areas: [geometry.max_displays]struct { bounds: t.Area, work: t.Area } = undefined,
    area_count: usize = 0,
    lifecycle: @import("../platform/os_linux.zig").Source = .{},
    // Only this pointer array changes order. Signal data stays at a fixed
    // address until the corresponding GtkWindow is destroyed.
    slots: []?Window = &.{},
    order: [2 * t.max_scopes]*Window = undefined,
    stack: groups.Stack = .{},
    // Stable pair indices, not borrowed frames, survive idle display ticks.
    map_order: [t.max_scopes]u8 = undefined,
    count: usize = 0,
    cursors: std.EnumArray(@import("../surface/pointer.zig").Shape, ?Handle) = .initFill(null),
    im: ?Handle = null,
    focused: ?*Window = null,
    text_input: bool = false,
    topmost: bool = false,
    show_taskbar: bool = false,
    task: ?Window = null,
    minimized: bool = false,
    raised: bool = false,
    popup: menu.Popup = .{},
    popup_owner: ?*Window = null,
    choosing: bool = false,
    keys: [512]KeyState = @splat(.{}),
    focus_transfer: ?struct { from: *Window, idle: c_uint } = null,
    pending_key_loss: ?t.WindowId = null,
    lost_captures: [2 * t.max_scopes]t.WindowId = undefined,
    lost_count: usize = 0,
    updating: bool = false,
    done: bool = false,
    failure: ?anyerror = null,

    fn init(gpa: std.mem.Allocator, mode: Mode) !Pump {
        switch (mode) {
            .preview => try gtk.init(.preview),
            .desktop => _ = try wx.get(),
        }
        const api = try gtk.load(Api);
        const display = gtk.api.gdk_display_get_default();
        const backend = std.mem.span(api.g_type_name_from_instance(display));
        const x11 = std.mem.eql(u8, backend, "GdkX11Display");
        if (!x11 and !std.mem.eql(u8, backend, "GdkWaylandDisplay")) return error.UnsupportedVideoDriver;
        const slots = try gpa.alloc(?Window, if (mode == .desktop) 2 * t.max_scopes else 1);
        @memset(slots, null);
        return .{
            .gpa = gpa,
            .slots = slots,
            .mode = mode,
            .api = api,
            .display = display,
            .screen = api.gdk_display_get_default_screen(display),
            .x11 = x11,
            .layer = if (!x11 and mode == .desktop) Layer.load() else null,
        };
    }

    fn deinit(self: *Pump) void {
        self.done = true;
        self.popup.deinit();
        if (self.task) |*task| task.deinit();
        if (self.im) |im| {
            self.api.gtk_im_context_set_client_window(im, null);
            gtk.api.g_object_unref(im);
            self.im = null;
        }
        // Children are created after their Shell; tear them down first,
        // including partially constructed snapshots on error.
        var i = self.slots.len;
        while (i != 0) {
            i -= 1;
            if (self.slots[i]) |*w| w.deinit();
        }
        self.gpa.free(self.slots);
        for (self.outputs.items) |output| output.deinit();
        self.outputs.deinit(self.gpa);
        for (self.cursors.values) |cursor| if (cursor) |handle| gtk.api.g_object_unref(handle);
    }

    fn fail(self: *Pump, err: anyerror) void {
        self.failure = err;
        self.done = true;
    }

    fn monitor(self: *const Pump, point: Point) !Handle {
        if (self.api.gdk_display_get_n_monitors(self.display) <= 0) return error.NoMonitor;
        return self.api.gdk_display_get_monitor_at_point(self.display, point.x, point.y) orelse self.api.primaryMonitor(self.display);
    }

    fn widgetMonitor(self: *const Pump, widget: *W) !Handle {
        if (gtk.api.gtk_widget_get_window(widget)) |window| {
            if (self.api.gdk_display_get_monitor_at_window(self.display, window)) |m| return m;
        }
        return self.api.primaryMonitor(self.display);
    }

    fn refreshOutputs(self: *Pump, layer: *const Layer, displays: []geometry.Display) !bool {
        var changed = false;
        try self.outputs.ensureTotalCapacity(self.gpa, displays.len);
        for (displays, 0..) |*display, i| {
            const handle: Handle = @ptrFromInt(display.id);
            if (i == self.outputs.items.len) {
                self.outputs.appendAssumeCapacity(.init(layer, self.api, self.screen, handle));
            } else if (self.outputs.items[i].monitor != handle) {
                self.outputs.items[i].deinit();
                self.outputs.items[i] = .init(layer, self.api, self.screen, handle);
            }
            const output = &self.outputs.items[i];
            const work = display.work;
            if (output.refresh(self.api, .{ .x = work.x, .y = work.y, .w = work.w, .h = work.h })) changed = true;
            display.work = workArea(output.bounds);
            display.work_origin_known = output.origin_known;
        }
        while (self.outputs.items.len > displays.len) {
            self.outputs.pop().?.deinit();
            changed = true;
        }
        return changed;
    }

    fn bounds(self: *Pump, monitor_handle: Handle) !Rect {
        if (self.layer != null) {
            for (self.outputs.items) |output| if (output.monitor == monitor_handle) return output.bounds;
            return error.NoMonitor;
        }
        return self.reportedBounds(monitor_handle);
    }

    fn reportedBounds(self: *Pump, monitor_handle: Handle) !Rect {
        var area: Rect = undefined;
        self.api.gdk_monitor_get_workarea(monitor_handle, &area);
        if (area.w <= 0 or area.h <= 0) return error.NoMonitor;
        if (!self.x11) return area;
        const root = self.api.gdk_screen_get_root_window(self.screen);
        const clipped = onScreen(area, self.api.gdk_window_get_width(root), self.api.gdk_window_get_height(root));
        if (clipped.w <= 0 or clipped.h <= 0) return error.NoMonitor;
        return clipped;
    }

    fn monitorArea(context: *anyopaque, rect: t.Area) ?t.Area {
        const self: *Pump = @ptrCast(@alignCast(context));
        // Layout retains this callback between ticks. Resolve the usual
        // in-bounds case even when the native list has disappeared, without
        // extra X11 work-area round trips for each frame and drag.
        const point = monitorPoint(rect);
        for (self.areas[0..self.area_count]) |area| {
            const b = area.bounds;
            if (point.x >= b.x and point.x < geometry.right(b) and point.y >= b.y and point.y < geometry.bottom(b))
                return area.work;
        }
        if (self.suspended) return null;
        const target = self.monitor(point) catch return null;
        return workArea(self.bounds(target) catch return null);
    }

    fn front(self: *const Pump) ?*Window {
        for (self.order[0..self.count]) |w| if (w.visible) return w;
        return null;
    }

    fn restoreForActivation(self: *Pump) ?*Window {
        for (self.order[0..self.count]) |w| {
            // A hidden primary can still own an iconified transparent
            // anchor. Restore that native window without changing which
            // artwork is visible or making the anchor the focus target.
            if (!w.subsurface() and (w.visible or (w.mapped and w.iconOwner())))
                self.api.gtk_window_deiconify(w.widget);
        }
        return if (self.task) |*task| task else self.front();
    }

    fn find(self: *Pump, id: t.WindowId) ?*Window {
        for (self.slots) |*slot| {
            if (slot.*) |*w| if (std.meta.eql(w.id, id)) return w;
        }
        return null;
    }

    fn create(self: *Pump, id: t.WindowId, title: [*:0]const u8, parent: ?*Window) !*Window {
        for (self.slots) |*slot| {
            if (slot.* != null) continue;
            const popup = parent != null and !self.x11 and self.layer == null;
            slot.* = .{
                .pump = self,
                .id = id,
                .api = self.api,
                .widget = self.api.gtk_window_new(@intFromBool(popup)),
            };
            const w = &slot.*.?;
            w.configure(title, parent);
            return w;
        }
        return error.TooManyWindows;
    }

    fn switcher(self: *Pump, enabled: bool) !void {
        self.show_taskbar = enabled;
        if (self.layer == null) {
            if (self.find(.{})) |w| w.setListed(enabled);
            return;
        }
        // A layer surface cannot also be an xdg_toplevel. In opt-in mode
        // give this Ghost one keyboard/activation target, with an empty
        // pointer region. Its events go to the primary Shell's scope.
        if (enabled) {
            const title = try self.gpa.dupeSentinel(u8, self.mode.desktop.title, 0);
            defer self.gpa.free(title);
            self.task = .{ .pump = self, .id = .{}, .api = self.api, .widget = self.api.gtk_window_new(0), .is_task = true };
            const task = &self.task.?;
            task.configure(title, null);
            try task.showAnchor();
            // GTK's Wayland focus-on-map hint is a no-op. Only after show
            // does the proxy have an xdg_toplevel to minimize, and its first
            // buffer hasn't been committed yet. Leave the artwork visible.
            self.api.gtk_window_iconify(task.widget);
        } else if (self.task) |*task| {
            task.deinit();
            self.task = null;
            self.raiseLayers(false);
        }
    }

    fn raiseLayers(self: *Pump, active: bool) void {
        if (self.raised == active) return;
        self.raised = active;
        if (!self.topmost) for (self.order[0..self.count]) |w| w.setTopmost();
    }

    fn sameWindows(self: *const Pump, frames: []const t.Frame) bool {
        if (frames.len != self.count) return false;
        for (frames, self.order[0..self.count]) |frame, w| {
            if (!std.meta.eql(w.id, frame.id)) return false;
        }
        return true;
    }

    fn reconcile(self: *Pump, frames: []const t.Frame) !void {
        // A scope owns two consecutive slots, even while one or both parts
        // are hidden. No array is indexed by a potentially sparse scope ID.
        var i = self.slots.len;
        while (i != 0) {
            i -= 1;
            const w = if (self.slots[i]) |*w| w else continue;
            for (frames) |frame| {
                if (std.meta.eql(frame.id, w.id)) break;
            } else {
                if (self.popup_owner == w) {
                    self.popup.deinit();
                    self.popup_owner = null;
                    self.mode.desktop.menuActive(0);
                }
                w.deinit();
                self.slots[i] = null;
            }
        }
        self.count = 0;
        for (frames, 0..) |frame, index| {
            const parent = if (frame.id.part == .balloon) self.order[index - 1] else null;
            const w = self.find(frame.id) orelse blk: {
                const title = try t.windowTitle(self.gpa, self.mode.desktop.title, frame.id);
                defer self.gpa.free(title);
                break :blk try self.create(frame.id, title, parent);
            };
            self.order[index] = w;
            self.count += 1;
        }
    }

    fn mapIndex(self: *const Pump, i: usize) usize {
        if (self.x11 or self.stack.visible.count == 0) return i;
        return self.map_order[i / 2] + i % 2;
    }

    fn sync(self: *Pump, frames: []const t.Frame, update: *const t.Update, restacking: bool) !void {
        const repaint = update.repaint;
        if (!repaint) {
            // No bitmap or membership changed. A Wayland subsurface still
            // needs a new *relative* offset if its parent moved underneath it.
            for (frames, self.order[0..frames.len], 0..) |*frame, w, i| {
                std.debug.assert(std.meta.eql(w.id, frame.id));
                if (!w.visible) continue;
                if (!w.subsurface() and std.meta.eql(w.at, frame.position) and
                    (self.layer == null or w.reference == frame.reference)) continue;
                try w.apply(frame, if (w.id.part == .balloon) self.order[i - 1] else null, false, false);
            }
            return;
        }
        const changed = !self.sameWindows(frames);
        if (changed) try self.reconcile(frames);
        const reorder = !self.x11 and self.stack.visible.count != 0 and (changed or restacking);
        var pair: usize = 0;
        while (pair < frames.len) : (pair += 2) {
            // Wayland has no sibling-restack protocol for layer surfaces.
            // Submit new maps back-to-front, without changing layer or focus.
            if (reorder) self.map_order[pair / 2] = @intCast(self.stack.visible.mappingIndex(frames, pair));
            const index = self.mapIndex(pair);
            const shell = self.order[index];
            const balloon = self.order[index + 1];
            const body = &frames[index];
            const speech = &frames[index + 1];
            // Unmap children first, but never show a subsurface before its
            // parent is mapped. A focused layer disappearing after a choice
            // would also lose the Ghost's keyboard: keep its existing focus
            // on an input-empty surface until the user focuses elsewhere.
            if (speech.bitmap == null) {
                try balloon.hide(body.bitmap != null and self.layer != null and self.focused == balloon);
                try shell.apply(body, null, false, repaint);
            } else {
                const keep_parent = shell.compositorMoved() or (self.layer != null and self.focused == shell);
                try shell.apply(body, null, keep_parent, repaint);
                try balloon.apply(speech, shell, false, repaint);
            }
        }
    }

    fn setMinimized(self: *Pump, minimized: bool) !void {
        if (self.minimized == minimized or self.mode != .desktop) return;
        self.minimized = minimized;
        if (!minimized) self.stack.refresh = true;
        // Only the primary toplevel (or Wayland task anchor) has a taskbar
        // entry. Unmap its independent companions and layer surfaces too,
        // retaining the current backing stores for the eventual restore.
        for (0..self.count) |i| {
            const w = self.order[if (minimized) i else self.mapIndex(i)];
            if (w.iconOwner() or !w.mapped) continue;
            if (minimized) {
                w.clearButtons();
                self.api.gtk_widget_hide(w.widget);
            } else {
                w.mapped = false;
                w.show();
            }
        }
        // Layer surfaces have no native iconified state. Report the actual
        // group transition once, even when a WM also confirms it later.
        const result = try self.mode.desktop.send(.{ .kind = if (minimized) .minimize else .restore });
        self.done = result.done;
    }

    fn restack(self: *Pump, plan: *const groups.Plan) void {
        if (!self.x11) return;
        const order = &plan.order;
        for (0..order.count) |g| {
            var previous: ?Handle = null;
            for (order.group(g)) |scope| {
                const shell = self.find(.{ .scope = scope }) orelse continue;
                if (!shell.visible) continue;
                const native = gtk.api.gtk_widget_get_window(shell.widget) orelse continue;
                if (previous) |above| self.api.gdk_window_restack(native, above, 0);
                previous = native;
            }
        }
        if (plan.raise) |scope| {
            const shell = self.find(.{ .scope = scope }) orelse return;
            if (shell.visible) self.api.gdk_window_raise(gtk.api.gtk_widget_get_window(shell.widget) orelse return);
        }
    }

    fn send(self: *Pump, input: t.Input) !void {
        if (self.done or self.updating or self.mode != .desktop) return;
        if (input.kind == .focus_lost and !input.pointer_only) self.pending_key_loss = null;
        // Mapping/hiding a widget can synchronously emit GTK signals. Never
        // re-enter the driver while converting its borrowed frame buffers.
        self.updating = true;
        defer self.updating = false;
        const update = try self.mode.desktop.send(input);
        self.done = update.done;
        if (self.done) return;
        if (update.topmost) |top| {
            self.topmost = top;
            for (self.order[0..self.count]) |w| w.setTopmost();
        }
        if (update.show_taskbar) |enabled| try self.switcher(enabled);
        // Placement during sync can itself discover a lost monitor. Include
        // this press in the capture cancellation if that happens.
        if (input.kind == .down or input.kind == .double_click) {
            if (self.find(input.window)) |w| w.buttons.press(input.button, w.press.pointer(), .from(input.kind, &update));
        }
        const plan = self.stack.sync(input, &update);
        if (update.frames) |frames| try self.sync(frames, &update, plan != null);
        if (update.clear_pointer) |id| if (self.find(id)) |w| w.setPointer(.{ .window = id });
        if (update.feedback) |display| if (self.find(display.window)) |w| w.setPointer(display);
        if (input.kind == .tick) for (self.order[0..self.count]) |w| w.animateCursor();
        if (update.minimize) {
            if (self.task) |*task| {
                self.api.gtk_window_iconify(task.widget);
            } else if (self.find(.{})) |w| {
                if (w.iconOwner()) {
                    if (self.show_taskbar and !w.mapped and !w.visible) try w.showAnchor();
                    if (w.mapped) self.api.gtk_window_iconify(w.widget);
                }
            }
            try self.setMinimized(true);
        }
        if (update.activate or update.restore_minimized) {
            try self.setMinimized(false);
            if (self.task) |*task| self.api.gtk_window_deiconify(task.widget);
            // Rejecting a minimize is not permission to steal focus.
            if (self.restoreForActivation()) |w| {
                if (update.activate) w.activate();
            }
        }
        if (plan) |*changes| self.restack(changes);
        if (update.speech_order) |direction| {
            const frames = update.frames.?;
            for (0..frames.len) |i| {
                const w = self.order[self.stack.visible.speechIndex(frames, direction, i)];
                if (!w.visible or !w.mapped) continue;
                const native = gtk.api.gtk_widget_get_window(w.widget) orelse continue;
                if (direction == .front) self.api.gdk_window_raise(native) else self.api.gdk_window_lower(native);
            }
        }
        self.mode.desktop.didPresent();
        if (update.text_input != self.text_input) {
            self.text_input = update.text_input;
            if (self.focus_transfer) |transfer| self.cancelKeys(transfer.from.id);
            if (!self.text_input) self.api.gtk_im_context_reset(self.im.?);
            if (self.focused != null) self.imFocus(self.text_input);
        }
        if (update.popup) |model_popup| {
            // A menu belongs to this snapshot. Dismiss it rather than retain
            // borrowed rows or replace pending artwork with a 1px anchor.
            if (self.suspended) return self.mode.desktop.menuActive(0);
            const source = if (input.kind != .tick) self.find(input.window) else null;
            const id: t.WindowId = .{ .scope = model_popup.options.scope };
            const shell = self.find(id);
            const balloon = self.find(.{ .scope = id.scope, .part = .balloon });
            const owner = if (source != null and source.?.visible and source.?.id.scope == id.scope)
                source.?
            else if (shell != null and shell.?.visible)
                shell.?
            else if (balloon != null and balloon.?.visible)
                balloon.?
            else
                self.front() orelse shell orelse return;
            if (!owner.mapped and (owner.visible or self.defer_maps)) return self.mode.desktop.menuActive(0);
            owner.clearButtons();
            self.cancelKeys(owner.id);
            // A script may request a popup before any bitmap is visible.
            if (!owner.mapped) try owner.showAnchor();
            self.popup_owner = owner;
            self.mode.desktop.menuActive(model_popup.options.popup_serial);
            try self.popup.show(self.gpa, @intFromPtr(owner.widget), model_popup, self.pulse());
        }
    }

    fn stop(context: ?*anyopaque) callconv(.c) c_int {
        const self: *Pump = @ptrCast(@alignCast(context.?));
        return @intFromBool(self.done or self.mode.desktop.stopping());
    }

    fn pulse(self: *Pump) wx.Pulse {
        return .{ .context = self, .stop = stop };
    }

    fn releasePopupOwner(self: *Pump, owner: *Window) !void {
        self.popup_owner = null;
        if (!owner.visible and owner.mapped and !(self.layer != null and self.focused == owner)) {
            const child = self.find(.{ .scope = owner.id.scope, .part = .balloon });
            if (!owner.compositorMoved() or child == null or !child.?.visible) try owner.hide(false);
        }
    }

    fn selected(self: *Pump) !void {
        const owner = self.popup_owner orelse return;
        const pending = try self.popup.dispatch(self.mode.desktop);
        if (self.popup.handle != null) return;
        defer self.mode.desktop.menuActive(0);
        try self.releasePopupOwner(owner);
        const dialog = pending orelse return;
        // ShowModal pumps GLib too. Suppress recursive ticks, menu requests
        // and canvas input while the chooser owns the gesture.
        const paths = blk: {
            self.choosing = true;
            defer self.choosing = false;
            const group = self.api.gtk_window_group_new();
            defer gtk.api.g_object_unref(group);
            for (self.order[0..self.count]) |w| self.api.gtk_window_group_add_window(group, w.widget);
            defer for (self.order[0..self.count]) |w| self.api.gtk_window_group_remove_window(group, w.widget);
            const selection = try dialog.run(self.gpa, 0, self.pulse(), self.mode.desktop);
            if (gtk.heldActivation()) |key| self.keyState(key.symbol, key.code).owner = .menu;
            break :blk selection orelse return;
        };
        defer self.gpa.free(paths);
        try owner.send(.{ .kind = .drop, .drop_kind = .archives, .text = paths });
    }

    fn cursorPosition(self: *const Pump, origin: t.Point) ?t.Point {
        // Wayland does not expose the global pointer, even with layer-shell.
        if (!self.x11) return null;
        const seat = self.api.gdk_display_get_default_seat(self.display) orelse return null;
        const pointer = self.api.gdk_seat_get_pointer(seat) orelse return null;
        var p: t.Point = undefined;
        self.api.gdk_device_get_position(pointer, null, &p.x, &p.y);
        return relativePosition(p, origin);
    }

    fn observeShells(self: *Pump, input: *t.Input, observed: *geometry.Storage, origin: t.Point) !void {
        if (input.can_position) input.monitors = .{ .context = self, .at = monitorArea };
        if (self.minimized) return;
        for (self.order[0..self.count]) |w| {
            if (!w.visible or w.iconified or w.id.part != .shell) continue;
            input.shell_visible = true;
            // An xdg-toplevel has no usable desktop coordinates.
            if (!input.can_position) return;
            const shell = w.rectangle(w.at);
            const m = try self.monitor(monitorPoint(shell));
            const display = for (observed.view().displays) |output| {
                if (output.id == @intFromPtr(m)) break output;
            } else {
                if (observed.display_count == geometry.max_displays) continue;
                return error.NoMonitor;
            };
            const rect = primaryRelative(shell, origin);
            const relative = self.layer != null and w.reference != .output;
            // Work-relative windows and the measured work extent share
            // a local origin. Absolute moves can only use known edges.
            const clipped = clipsShell(if (relative or display.work_origin_known) display.work else display.bounds, shell);
            observed.addWindow(.{
                .scope = w.id.scope,
                .rect = rect,
                .surface_base = w.surface_base,
                .relative_to = if (relative and !display.work_origin_known) primaryRelative(display.bounds, origin) else null,
                .clipped = clipped,
            }, @intFromPtr(m));
            input.offscreen = input.offscreen or clipped;
        }
    }

    fn correctPositions(self: *Pump) !void {
        for (self.order[0..self.count], 0..) |w, i| {
            if (self.minimized or !w.configured or !w.visible) continue;
            // A queued ConfigureNotify may describe an earlier move. Don't
            // feed it back into an active grab or query idle windows.
            if (w.buttons.dragging or (w.id.part == .balloon and self.order[i - 1].buttons.dragging)) continue;
            w.configured = false;
            var pos: t.Point = undefined;
            const native = gtk.api.gtk_widget_get_window(w.widget) orelse continue;
            if (self.api.gdk_window_get_origin(native, &pos.x, &pos.y) == 0 or std.meta.eql(pos, w.at)) continue;
            try w.reposition(pos, .{ .x = pos.x, .y = pos.y }, true);
            if (self.done or self.suspended) return;
        }
    }

    fn sampleOutputs(self: *Pump, input: *t.Input, observed: *geometry.Storage) !bool {
        const n = self.api.gdk_display_get_n_monitors(self.display);
        if (n <= 0) return error.NoMonitor;
        const count: usize = @intCast(n);
        const primary = try self.api.primaryMonitor(self.display);
        // Validate the whole list before creating any work-area probes.
        // The desktop snapshot is capped, but placement can use any output.
        const displays = if (count <= geometry.max_displays) observed.displays[0..count] else try self.gpa.alloc(geometry.Display, count);
        defer if (count > geometry.max_displays) self.gpa.free(displays);
        const depth = self.api.gdk_visual_get_depth(self.api.gdk_screen_get_system_visual(self.screen));
        var primary_index: ?usize = null;
        for (displays, 0..) |*display, i| {
            const m = self.api.gdk_display_get_monitor(self.display, @intCast(i)) orelse return error.NoMonitor;
            var rect: Rect = undefined;
            self.api.gdk_monitor_get_geometry(m, &rect);
            if (rect.w <= 0 or rect.h <= 0) return error.NoMonitor;
            if (m == primary) primary_index = i;
            display.* = .{
                .id = @intFromPtr(m),
                .bounds = workArea(rect),
                .work = workArea(try self.reportedBounds(m)),
                .depth = depth,
                .primary = m == primary,
            };
        }
        if (primary_index == null or self.api.gdk_display_get_n_monitors(self.display) != n) return error.NoMonitor;

        // WM acknowledgements can change both the front monitor and the
        // rectangles that drive offscreen and overlap notifications.
        if (self.x11 and !self.suspended) {
            try self.correctPositions();
            if (self.done) return false;
            if (self.suspended) return error.NoMonitor;
        }
        const front_window = self.front();
        const current = if (front_window) |w|
            if (self.x11 or self.layer != null) try self.monitor(monitorPoint(w.rectangle(w.at))) else try self.widgetMonitor(w.widget)
        else
            primary;
        const current_index = for (displays, 0..) |*display, i| {
            if (display.id == @intFromPtr(current)) break i;
        } else return error.NoMonitor;
        const resized = if (self.layer) |layer| try self.refreshOutputs(layer, displays) else false;
        const main = &displays[primary_index.?];
        const origin = t.Point{ .x = main.bounds.x, .y = main.bounds.y };
        input.screen = .{ .x = main.bounds.w, .y = main.bounds.h };
        input.primary = main.work;
        input.area = displays[current_index].work;
        observed.display_count = @min(count, geometry.max_displays);
        if (count > geometry.max_displays) @memcpy(&observed.displays, displays[0..geometry.max_displays]);
        input.can_position = self.x11 or self.layer != null;
        input.can_restack = self.x11;
        try self.observeShells(input, observed, origin);
        input.display_dpi = if (front_window) |w| w.displayDpi(current) else 96;
        input.cursor = self.cursorPosition(origin);
        for (observed.displays[0..observed.display_count], 0..) |*output, i| {
            self.areas[i] = .{ .bounds = output.bounds, .work = output.work };
            output.bounds = primaryRelative(output.bounds, origin);
            output.work = primaryRelative(output.work, origin);
        }
        self.area_count = observed.display_count;
        return resized;
    }

    fn suspendDisplay(self: *Pump) void {
        const updating = self.updating;
        self.updating = true;
        defer self.updating = updating;
        while (self.outputs.pop()) |output| output.deinit();
        if (self.suspended) return;
        self.suspended = true;
        self.mode.desktop.trace.log(.warning, .render, "display.suspended", "reason=NoMonitor", .{});
        for (self.order[0..self.count]) |w| {
            if (w.buttons.down != 0) {
                self.lost_captures[self.lost_count] = w.id;
                self.lost_count += 1;
            }
            w.clearButtons();
        }
        if (self.popup_owner) |owner| {
            self.popup.deinit();
            self.mode.desktop.menuActive(0);
            self.releasePopupOwner(owner) catch |err| self.fail(err);
        }
        for (self.order[0..self.count]) |w| {
            w.dpi = null;
            w.configured = false;
            if (self.layer) |layer| {
                if (w.mapped) {
                    self.api.gtk_widget_hide(w.widget);
                    w.mapped = false;
                    w.show_pending = true;
                }
                if (w.placement != null) layer.gtk_layer_set_monitor(w.widget, null);
                w.placement = null;
            }
        }
    }

    fn flushPointerLoss(self: *Pump) !void {
        // focus_lost cancels the driver's press, slider and layout drag.
        // A drag_end would commit a partial placement to personal settings.
        while (self.lost_count != 0) {
            self.lost_count -= 1;
            try self.send(.{ .kind = .focus_lost, .pointer_only = true, .window = self.lost_captures[self.lost_count] });
        }
    }

    fn mapDeferred(self: *Pump) void {
        for (0..self.count) |i| {
            const w = self.order[self.mapIndex(i)];
            if (w.show_pending) w.show();
            if (w.activation_pending and w.visible) w.activate();
        }
        if (self.task) |*task| {
            if (task.show_pending) task.show();
            if (task.activation_pending) task.activate();
        }
    }

    fn tick(self: *Pump) !void {
        if (self.mode.desktop.stopping()) {
            self.done = true;
            return;
        }
        const native_shell = if (self.find(.{})) |w| gtk.api.gtk_widget_get_window(w.widget) else null;
        try self.lifecycle.poll(self.mode.desktop, self.screen, native_shell, self.api.g_get_monotonic_time());
        if (self.raised and self.focused == null) self.raiseLayers(false);
        var input = t.Input{ .kind = .tick };
        var observed: geometry.Storage = .{};
        const resized = self.sampleOutputs(&input, &observed) catch |err| switch (err) {
            error.NoMonitor => {
                self.suspendDisplay();
                try self.flushPointerLoss();
                // Keep consuming queued frames against the last usable layout.
                // Before the first sample, leave the snapshot in the mailbox.
                if (self.last_tick) |*last| {
                    last.shell_visible = false;
                    try self.send(last.*);
                }
                return;
            },
            else => return err,
        };
        if (self.done) return;
        const resuming = self.suspended;
        self.suspended = false;
        if (resuming) self.stack.refresh = true;
        self.last_tick = input;
        input.geometry = observed.view();
        if (self.x11) input.idle_ms = gtk.x11IdleMs(self.display);
        // A position-only update can skip the Shell but touch its Balloon.
        // Finish applying the snapshot before mapping either window.
        self.defer_maps = resuming;
        try self.send(input);
        self.defer_maps = false;
        if (self.done or self.suspended) return;
        gtk.refreshIcons();
        // A new output origin can change native margins without changing
        // logical positions, including when only a secondary output moved.
        if (resized or resuming) for (self.order[0..self.count]) |w| {
            if (resuming) w.configured = false;
            if (w.visible) {
                if (self.layer != null) w.placeLayer();
                if (self.x11) w.move(.{ .x = w.at.x, .y = w.at.y });
            }
            if (self.suspended) return;
        };
        if (resuming) {
            self.mapDeferred();
            self.mode.desktop.trace.log(.info, .render, "display.resumed", "monitors={d} screen={d}x{d}", .{ observed.display_count, input.screen.x, input.screen.y });
        }
    }

    fn timeout(self: *Pump) callconv(.c) c_int {
        if (!self.done and !self.choosing and !self.updating and !self.popup.finished())
            self.tick() catch |err| self.fail(err);
        return 1;
    }

    fn imFocus(self: *Pump, active: bool) void {
        const im = self.im orelse return;
        if (active) self.api.gtk_im_context_focus_in(im) else self.api.gtk_im_context_focus_out(im);
    }

    fn commitText(_: Handle, text: [*:0]const u8, self: *Pump) callconv(.c) void {
        if (self.done or !self.text_input or self.choosing or self.popup.handle != null) return;
        const w = self.focused orelse return;
        w.send(.{ .kind = .text, .text = std.mem.span(text) }) catch |err| self.fail(err);
    }

    fn keyState(self: *Pump, symbol: u32, code: u16) *KeyState {
        // XKB keycodes are 8-bit. Keep a separate range for synthetic
        // events without a hardware code and extended Wayland keycodes.
        if (code != 0 and code < 256) return &self.keys[code];
        const input = keyInput(symbol, code, 0);
        return &self.keys[256 + if (input.physical_vk != 0) input.physical_vk else input.vk];
    }

    // GDK delivers focus-out and focus-in in separate main-loop iterations.
    // Let queued events run before deciding that the whole Ghost lost focus.
    fn focusExpired(from: *Window) callconv(.c) c_int {
        from.pump.focus_transfer = null;
        from.pump.cancelKeys(from.id);
        return 0;
    }

    fn stopTransfer(self: *Pump) void {
        const transfer = self.focus_transfer orelse return;
        self.focus_transfer = null;
        _ = self.api.g_source_remove(transfer.idle);
    }

    fn cancelKeys(self: *Pump, id: t.WindowId) void {
        self.stopTransfer();
        // Destruction and modal entry can be synchronous during a driver
        // update. Only the outer pump may deliver the resulting release.
        for (&self.keys) |*state| {
            if (state.repeat == 0) continue;
            state.repeat = 0;
            self.pending_key_loss = id;
        }
    }

    fn flushKeyLoss(self: *Pump) !void {
        if (self.pending_key_loss) |id| try self.send(.{ .kind = .focus_lost, .window = id });
    }

    // A menu or IM owns a press until physical release, even if the
    // editor closes or a menu grab moves focus to a different part.
    fn observeKey(target: ?*W, key: *const Key, self: *Pump) callconv(.c) c_int {
        const state = self.keyState(key.value, key.code);
        if (key.header.kind == .key_release) {
            if (self.x11 and (state.repeat != 0 or state.owner != .window)) {
                if (self.api.gdk_event_peek()) |next| {
                    defer self.api.gdk_event_free(next);
                    if (repeatPair(key, next)) return 1;
                }
            }
            state.owner = .window;
        } else if (self.choosing or self.popup.handle != null) {
            state.owner = .menu;
        } else if (target) |widget| {
            if (self.task) |*task| if (widget == task.widget) return 0;
            for (self.order[0..self.count]) |w| if (widget == w.widget) return 0;
            state.owner = .menu;
        }
        return 0;
    }

    fn run(self: *Pump, io: std.Io, diagnostics: ?std.Io.File) !void {
        switch (self.mode) {
            .preview => |image| {
                const w = try self.create(.{}, lang.text(.surface_title), null);
                self.order[0] = w;
                self.count = 1;
                const size = Size.from(image);
                if (self.x11) {
                    const area = try self.bounds(try self.api.primaryMonitor(self.display));
                    w.move(area.place(area.center(), size));
                }
                try w.present(.{ .image = image, .size = size }, null);
                w.show();
                w.visible = true;
            },
            .desktop => {
                self.im = self.api.gtk_im_multicontext_new();
                self.api.gtk_im_context_set_use_preedit(self.im.?, 0);
                gtk.connect(self.im.?, "commit", commitText, self);
                try self.tick();
                if (self.done) return;
            },
        }
        const desktop = self.mode == .desktop;
        const observer = if (desktop) self.api.gtk_key_snooper_install(observeKey, self) else 0;
        defer if (desktop) self.api.gtk_key_snooper_remove(observer);
        const timer = if (desktop) self.api.g_timeout_add(20, timeout, self) else 0;
        defer if (desktop) {
            _ = self.api.g_source_remove(timer);
        };
        const size: Size = if (self.front()) |w| w.size else .{ .w = 0, .h = 0 };
        if (!self.suspended) common.announce(io, diagnostics, @tagName(self.mode), if (self.x11) "x11" else "wayland", size);
        if (desktop) self.mode.desktop.presented.set(io);
        while (!self.done) {
            _ = gtk.api.g_main_context_iteration(null, 1);
            try self.flushPointerLoss();
            if (desktop and !self.done) try self.selected();
            try self.flushKeyLoss();
        }
        if (self.failure) |err| return err;
    }
};

const Window = struct {
    pump: *Pump,
    id: t.WindowId,
    api: *const Api,
    widget: *W,
    dpi: ?struct { monitor: Handle, value: u32 } = null,
    size: Size = .{ .w = 0, .h = 0 },
    surface: ?Handle = null,
    uploaded: u64 = 0,
    region: ?Handle = null,
    input_region: ?Handle = null,
    rects: std.ArrayList(Rect) = .empty,
    zoom: Zoom = .{},
    wheel: f32 = 0,
    at: t.Point = .{},
    placement: ?Layer.Placement = null,
    reference: @FieldType(t.Frame, "reference") = .top,
    surface_base: ?t.Point = null,
    relative: t.Point = .{},
    buttons: Buttons = .{},
    touch: bool = false,
    press: Sample = .{},
    selecting: bool = false,
    pending: PendingDrag = .{},
    has_pointer: bool = false,
    animation: ?Handle = null,
    selection: DragSelection = .{},
    visible: bool = false,
    mapped: bool = false,
    show_pending: bool = false,
    configured: bool = false,
    iconified: bool = false,
    is_task: bool = false,
    layer_phase: enum { passive, arming, ready } = .ready,
    layer_idle: c_uint = 0,
    activation_pending: bool = false,

    fn subsurface(self: *const Window) bool {
        return self.id.part == .balloon and !self.pump.x11 and self.pump.layer == null;
    }

    fn compositorMoved(self: *const Window) bool {
        return self.id.part == .shell and !self.pump.x11 and self.pump.layer == null;
    }

    fn setListed(self: *Window, listed: bool) void {
        self.api.gtk_window_set_skip_taskbar_hint(self.widget, @intFromBool(!listed));
        self.api.gtk_window_set_skip_pager_hint(self.widget, @intFromBool(!listed));
    }

    fn scaleChanged(_: *W, _: Handle, self: *Window) callconv(.c) void {
        self.dpi = null;
    }

    fn displayDpi(self: *Window, monitor: Handle) u32 {
        if (self.dpi) |dpi| if (dpi.monitor == monitor) return dpi.value;
        const value = logicalDpi(self.api.gdk_monitor_get_scale_factor(monitor), self.api.gtk_widget_get_scale_factor(self.widget));
        self.dpi = .{ .monitor = monitor, .value = value };
        return value;
    }

    fn configure(self: *Window, title: [*:0]const u8, parent: ?*Window) void {
        const api = self.api;
        const widget = self.widget;
        if (api.gdk_screen_get_rgba_visual(self.pump.screen)) |visual| api.gtk_widget_set_visual(widget, visual);
        if (self.is_task or self.compositorMoved()) {
            // A custom header suppresses server decoration, but GTK also
            // copies its empty title into the window when installing it.
            api.gtk_window_set_titlebar(widget, api.gtk_header_bar_new());
        } else if (self.pump.layer) |layer| {
            layer.configure(widget, title);
            self.layer_phase = .passive;
            gtk.connect(widget, "unmap", layerUnmapped, self);
        }
        gtk.api.gtk_window_set_title(widget, title);
        if (parent) |shell| {
            if (self.pump.layer == null) api.gtk_window_set_transient_for(widget, shell.widget);
        }
        if (self.pump.mode == .desktop) api.gtk_window_set_focus_on_map(widget, 0);
        api.gtk_window_set_decorated(widget, 0);
        api.gtk_window_set_resizable(widget, 0);
        api.gtk_widget_set_app_paintable(widget, 1);
        api.gtk_widget_add_events(widget, 0x004 | 0xf00 | 0x6000 | (1 << 21) | (1 << 23));
        if (self.pump.mode == .desktop and !self.is_task) {
            self.setListed(self.pump.show_taskbar and self.pump.layer == null and self.id.scope == 0 and parent == null);
            self.setTopmost();
            self.api.gtk_drag_dest_set(widget, 1, null, 0, 2); // default motion, copy only
            self.api.gtk_drag_dest_add_uri_targets(widget);
            self.api.gtk_drag_dest_add_text_targets(widget);
            gtk.connect(widget, "notify::scale-factor", scaleChanged, self);
            gtk.connect(widget, "drag-motion", dragMotion, self);
            gtk.connect(widget, "drag-leave", dragLeave, self);
            gtk.connect(widget, "drag-drop", dragDrop, self);
            gtk.connect(widget, "drag-data-received", received, self);
        }
        gtk.connect(widget, "draw", draw, self);
        gtk.connect(widget, "size-allocate", allocated, self);
        gtk.connect(widget, "event", onEvent, self);
    }

    fn deinit(self: *Window) void {
        if (self.animation) |iter| gtk.api.g_object_unref(iter);
        self.clearButtons();
        self.focus(.retired);
        gtk.api.gtk_widget_destroy(self.widget);
        if (self.region) |region| self.api.cairo_region_destroy(region);
        if (self.input_region) |region| self.api.cairo_region_destroy(region);
        if (self.surface) |surface| self.api.cairo_surface_destroy(surface);
        self.rects.deinit(self.pump.gpa);
    }

    fn activate(self: *Window) void {
        self.activation_pending = self.pump.suspended or self.pump.defer_maps or self.layer_phase != .ready;
        if (!self.activation_pending) gtk.api.gtk_window_present(self.widget);
    }

    fn layerUnmapped(widget: *W, self: *Window) callconv(.c) void {
        // gtk-layer-shell also remaps internally on monitor changes.
        if (self.layer_idle != 0) _ = self.api.g_source_remove(self.layer_idle);
        self.layer_idle = 0;
        self.activation_pending = false;
        self.layer_phase = .passive;
        self.pump.layer.?.passive(widget);
    }

    fn afterLayerPaint(self: *Window) callconv(.c) c_int {
        self.layer_idle = 0;
        if (self.layer_phase == .passive) {
            self.layer_phase = .arming;
            if (!self.pump.layer.?.enableClicks(self.widget)) return 0;
        }
        self.layer_phase = .ready;
        self.setTopmost();
        if (self.activation_pending) self.activate();
        return 0;
    }

    fn setTopmost(self: *Window) void {
        if (self.pump.layer) |layer| {
            if (self.layer_phase == .ready) layer.topmost(self.widget, self.pump.topmost or self.pump.raised);
        } else if (!self.subsurface()) {
            self.api.gtk_window_set_keep_above(self.widget, @intFromBool(self.pump.topmost));
        }
    }

    fn pixelCursor(self: *Window, pixels: Handle, data: []const u8) ?Handle {
        const api = self.api;
        const hot = cursorHotspot(data, api.gdk_pixbuf_get_width(pixels), api.gdk_pixbuf_get_height(pixels), api.gdk_pixbuf_get_option(pixels, "x_hot"), api.gdk_pixbuf_get_option(pixels, "y_hot"));
        return api.gdk_cursor_new_from_pixbuf(self.pump.display, pixels, hot.x, hot.y);
    }

    fn customCursor(self: *Window, data: []const u8) ?Handle {
        const api = self.api;
        const kind: [*:0]const u8 = if (std.mem.startsWith(u8, data, "RIFF")) "ani" else "ico";
        const loader = api.gdk_pixbuf_loader_new_with_type(kind, null) orelse return null;
        defer gtk.api.g_object_unref(loader);
        const ok = api.gdk_pixbuf_loader_write(loader, data.ptr, data.len, null);
        if (api.gdk_pixbuf_loader_close(loader, null) == 0 or ok == 0) return null;
        const pixels = api.gdk_pixbuf_loader_get_pixbuf(loader) orelse return null;
        const cursor = self.pixelCursor(pixels, data) orelse return null;
        if (kind[0] == 'a') {
            if (api.gdk_pixbuf_loader_get_animation(loader)) |animation| {
                self.animation = api.gdk_pixbuf_animation_get_iter(animation, null);
            }
        }
        return cursor;
    }

    fn animateCursor(self: *Window) void {
        const iter = self.animation orelse return;
        if (self.api.gdk_pixbuf_animation_iter_advance(iter, null) == 0) return;
        const native = gtk.api.gtk_widget_get_window(self.widget) orelse return;
        const pixels = self.api.gdk_pixbuf_animation_iter_get_pixbuf(iter) orelse return;
        const cursor = self.pixelCursor(pixels, "") orelse return;
        defer gtk.api.g_object_unref(cursor);
        self.api.gdk_window_set_cursor(native, cursor);
    }

    fn setPointer(self: *Window, display: feedback.Display) void {
        if (self.animation) |iter| gtk.api.g_object_unref(iter);
        self.animation = null;
        if (display.tip_changed)
            self.api.gtk_widget_set_tooltip_text(self.widget, if (display.tip.len == 0) null else display.tip.ptr);
        if (display.stationary and display.tip.len != 0) self.api.gtk_widget_trigger_tooltip_query(self.widget);
        const native = gtk.api.gtk_widget_get_window(self.widget) orelse return;
        const files = display.cursor.files();
        self.has_pointer = display.tip.len != 0 or files[0].len != 0 or display.cursor.shape != .arrow;
        for (files) |data| {
            if (data.len == 0) break;
            if (self.customCursor(data)) |cursor| {
                defer gtk.api.g_object_unref(cursor);
                self.api.gdk_window_set_cursor(native, cursor);
                return;
            }
        }
        const name: ?[*:0]const u8 = switch (display.cursor.shape) {
            .arrow => null,
            .cross => "crosshair",
            .no => "not-allowed",
            .hand => "grab",
            .grip => "grabbing",
            .finger => "pointer",
            .wait => "wait",
            .text => "text",
            .move => "move",
            .help => "help",
        };
        const cursor = self.pump.cursors.getPtr(display.cursor.shape);
        if (name) |key| {
            if (cursor.* == null) cursor.* = self.api.gdk_cursor_new_from_name(self.pump.display, key);
        }
        self.api.gdk_window_set_cursor(native, cursor.*);
    }

    fn focus(self: *Window, change: enum { gained, lost, retired }) void {
        const pump = self.pump;
        if (change == .gained) {
            if (pump.focus_transfer) |transfer| {
                // Regaining the same window is not a sibling handoff.
                if (transfer.from == self) pump.cancelKeys(self.id) else pump.stopTransfer();
            }
            pump.focused = self;
            // Wayland can reactivate an xdg toplevel (including our task
            // anchor) by focus alone, without clearing an iconified bit.
            if (!pump.x11 and self.iconOwner() and pump.minimized)
                pump.setMinimized(false) catch |err| return pump.fail(err);
            pump.stack.refresh = true;
            if (self.is_task) pump.raiseLayers(true);
            if (pump.im) |im| pump.api.gtk_im_context_set_client_window(im, gtk.api.gtk_widget_get_window(self.widget));
            if (pump.text_input) pump.imFocus(true);
        } else if (pump.focused == self) {
            if (pump.text_input) pump.imFocus(false);
            if (pump.im) |im| pump.api.gtk_im_context_set_client_window(im, null);
            pump.focused = null;
            if (change == .retired or pump.text_input or pump.choosing or pump.popup_owner != null or pump.minimized)
                return pump.cancelKeys(self.id);
            for (&pump.keys) |*state| {
                if (state.repeat == 0) continue;
                pump.focus_transfer = .{ .from = self, .idle = self.api.g_idle_add(Pump.focusExpired, self) };
                break;
            }
        } else if (change == .retired) {
            if (pump.focus_transfer) |transfer| if (transfer.from == self) pump.cancelKeys(self.id);
        }
    }

    fn position(self: *const Window) Point {
        var p: Point = undefined;
        self.api.gtk_window_get_position(self.widget, &p.x, &p.y);
        return p;
    }

    fn move(self: *Window, pos: Point) void {
        self.api.gtk_window_move(self.widget, pos.x, pos.y);
    }

    fn iconOwner(self: *const Window) bool {
        return self.is_task or (self.pump.layer == null and self.id.scope == 0 and self.id.part == .shell);
    }

    fn show(self: *Window) void {
        if (self.mapped) return;
        self.show_pending = self.pump.suspended or self.pump.defer_maps;
        if (self.show_pending) return;
        // Track requested visibility even while the group is minimized:
        // hidden parents may still be needed for a Balloon subsurface.
        self.mapped = true;
        if (self.pump.minimized) {
            if (!self.iconOwner()) return;
            self.api.gtk_window_iconify(self.widget);
        }
        // GDK refuses to map a TEMP window with two negative coordinates.
        // Map at the parent origin and set the real offset before painting.
        if (self.subsurface()) self.move(.{ .x = 0, .y = 0 });
        gtk.api.gtk_widget_show(self.widget);
        if (self.subsurface()) self.move(.{ .x = self.relative.x, .y = self.relative.y });
        // GDK can hold the first motion queued with a press until another
        // event arrives. PendingDrag already coalesces moves per commit.
        if (!self.pump.x11 and self.pump.mode == .desktop) {
            if (gtk.api.gtk_widget_get_window(self.widget)) |native|
                self.api.gdk_window_set_event_compression(native, 0);
        }
        self.applyShape();
    }

    fn showAnchor(self: *Window) !void {
        if (self.visible or !self.mapped) {
            var pixel = [_]model.Pixel{.{ .r = 0, .g = 0, .b = 0, .a = 0 }};
            try self.present(.{ .image = .{ .width = 1, .height = 1, .pixels = &pixel }, .size = .{ .w = 1, .h = 1 } }, null);
            self.show();
        }
    }

    fn rectangle(self: *const Window, pos: t.Point) t.Area {
        return .{ .x = pos.x, .y = pos.y, .w = @intCast(self.size.w), .h = @intCast(self.size.h) };
    }

    fn hide(self: *Window, keep_mapped: bool) !void {
        self.clearButtons();
        self.show_pending = false;
        if (self.has_pointer) self.setPointer(.{ .window = self.id });
        // A script can hide the primary Shell while its partners are
        // minimized. Keep its taskbar entry available until restore.
        if (keep_mapped or self.pump.popup_owner == self or (self.pump.minimized and self.pump.show_taskbar and self.iconOwner())) {
            try self.showAnchor();
        } else if (self.mapped) {
            self.api.gtk_widget_hide(self.widget);
            self.mapped = false;
        }
        self.visible = false;
    }

    fn placeLayer(self: *Window) void {
        const pump = self.pump;
        if (pump.suspended) return;
        const rect = self.rectangle(self.at);
        const monitor = pump.monitor(monitorPoint(rect)) catch return pump.suspendDisplay();
        // An event can arrive between removal and the next timeout. Only
        // bind a monitor that still has a reconciled work-area probe.
        var area = pump.bounds(monitor) catch return pump.suspendDisplay();
        if (self.reference == .output) {
            self.api.gdk_monitor_get_geometry(monitor, &area);
            if (area.w <= 0 or area.h <= 0) return pump.suspendDisplay();
        }
        const pos = Layer.Placement{
            .monitor = monitor,
            .margin = layerMargins(area, rect, self.reference != .bottom),
            .reference = self.reference,
        };
        if (self.placement) |old| if (std.meta.eql(old, pos)) return;
        self.pump.layer.?.place(self.widget, pos);
        self.placement = pos;
    }

    fn apply(self: *Window, frame: *const t.Frame, parent: ?*Window, keep_mapped: bool, repaint: bool) !void {
        self.selecting = frame.select_epoch != null;
        const moved = !self.visible or !std.meta.eql(self.at, frame.position);
        self.at = frame.position;
        self.surface_base = frame.surface_base;
        const image = frame.bitmap orelse return self.hide(keep_mapped);
        const size = Size.from(image);
        const resized = !std.meta.eql(self.size, size);
        if (!self.visible or (repaint and (frame.bitmap_id == 0 or self.uploaded != frame.bitmap_id))) {
            try self.present(.{ .image = image, .size = size }, frame.input_bitmap);
            self.uploaded = frame.bitmap_id;
        }
        if (self.subsurface()) {
            const offset = relativePosition(self.at, parent.?.at);
            if (self.mapped and !std.meta.eql(offset, self.relative)) self.move(.{ .x = offset.x, .y = offset.y });
            self.relative = offset;
        } else if (self.pump.layer != null) {
            self.reference = frame.reference;
            if (moved or resized or self.placement == null or self.placement.?.reference != frame.reference)
                self.placeLayer();
        } else if (moved and self.pump.x11 and !self.pump.suspended) {
            self.move(.{ .x = self.at.x, .y = self.at.y });
        }
        self.show();
        self.visible = true;
    }

    // The next driver callback can invalidate the entire input frame. Keep
    // only the converted Cairo buffer and the exact nonzero-alpha region.
    fn present(self: *Window, view: View, input: ?model.Bitmap) !void {
        const api = self.api;
        const size = view.size;
        const previous = self.size;
        if (!std.meta.eql(size, previous)) {
            const w: c_int = @intCast(size.w);
            const h: c_int = @intCast(size.h);
            if (self.surface) |old| api.cairo_surface_destroy(old);
            self.surface = api.cairo_image_surface_create(0, w, h); // CAIRO_FORMAT_ARGB32
            if (api.cairo_surface_status(self.surface.?) != 0) return error.ImageSurfaceFailed;
            self.size = size;
            api.gtk_widget_set_size_request(self.widget, w, h);
            api.gtk_window_resize(self.widget, w, h);
        }
        const surface = self.surface.?;
        api.cairo_surface_flush(surface);
        // ARGB32 rows have no padding beyond their four-byte pixels.
        const pixels: [*]u32 = @ptrCast(@alignCast(api.cairo_image_surface_get_data(surface)));
        const buffer = pixels[0 .. size.w * size.h];
        const same_shape = self.region != null and self.input_region == null and input == null and view.sameShape(previous, buffer);
        if (same_shape) {
            _ = view.paint(buffer);
        } else try render(view, self.pump.gpa, buffer, &self.rects);
        api.cairo_surface_mark_dirty(surface);
        if (!same_shape) try self.updateShape(input);
        api.gtk_widget_queue_draw(self.widget);
    }

    fn updateShape(self: *Window, input: ?model.Bitmap) !void {
        const api = self.api;
        if (self.region) |old| api.cairo_region_destroy(old);
        self.region = api.cairo_region_create_rectangles(self.rects.items.ptr, @intCast(self.rects.items.len));
        if (api.cairo_region_status(self.region.?) != 0) return error.ImageRegionFailed;
        if (self.input_region) |old| api.cairo_region_destroy(old);
        self.input_region = null;
        if (input) |bitmap| {
            try inputRects(bitmap, self.pump.gpa, &self.rects);
            self.input_region = api.cairo_region_create_rectangles(self.rects.items.ptr, @intCast(self.rects.items.len));
            if (api.cairo_region_status(self.input_region.?) != 0) return error.ImageRegionFailed;
        }
        // Do not wait for draw: an empty X11 bounding region can prevent
        // the next expose entirely, even if the next frame is opaque.
        self.applyShape();
    }

    fn applyShape(self: *Window) void {
        const native = gtk.api.gtk_widget_get_window(self.widget) orelse return;
        const region = self.region orelse return;
        self.api.gdk_window_set_opaque_region(native, null);
        self.api.gdk_window_input_shape_combine_region(native, self.input_region orelse region, 0, 0);
        // X11 without a compositor also needs the bounding shape.
        if (self.pump.x11) self.api.gdk_window_shape_combine_region(native, region, 0, 0);
    }

    fn allocated(_: *W, _: *const Rect, self: *Window) callconv(.c) void {
        // GtkWindow can reset its input region on a new size allocation.
        if (!self.pump.done) self.applyShape();
    }

    fn draw(_: *W, cr: Handle, self: *Window) callconv(.c) c_int {
        if (self.pump.done or self.surface == null) return 1;
        const api = self.api;
        api.cairo_set_operator(cr, 1); // SOURCE replaces old alpha, including holes.
        api.cairo_set_source_surface(cr, self.surface.?, 0, 0);
        api.cairo_pattern_set_filter(api.cairo_get_source(cr), 3); // NEAREST
        api.cairo_paint(cr);
        // GDK submits the first buffer after draw returns. Arm keyboard
        // input afterwards, never in the commit that first maps the layer.
        if (self.layer_phase != .ready and self.layer_idle == 0)
            self.layer_idle = api.g_idle_add(afterLayerPaint, self);
        return 1;
    }

    fn resizePreview(self: *Window, action: Zoom.Action) !void {
        const image = self.pump.mode.preview;
        const size = self.zoom.resize(Size.from(image), action) orelse return;
        if (self.pump.x11) {
            const p = self.position();
            const old: Rect = .{ .x = p.x, .y = p.y, .w = @intCast(self.size.w), .h = @intCast(self.size.h) };
            const area = try self.pump.bounds(try self.pump.widgetMonitor(self.widget));
            self.move(area.place(old.center(), size));
        }
        try self.present(.{ .image = image, .size = size }, null);
    }

    fn send(self: *Window, input: t.Input) !void {
        var event_input = input;
        event_input.window = self.id;
        switch (input.kind) {
            .move, .down, .up, .double_click, .wheel, .drag_start, .drag_end => event_input.touch = self.touch,
            else => {},
        }
        if (input.kind == .up and input.button == 0 and self.id.part == .balloon) {
            var ms: c_int = 0;
            self.api.g_object_get(self.api.gtk_widget_get_settings(self.widget), "gtk-double-click-time", &ms, @as(?[*:0]const u8, null));
            event_input.double_click_ms = @intCast(ms);
        }
        event_input.can_position = !self.compositorMoved();
        try self.pump.send(event_input);
    }

    fn keyboard(self: *Window, key: *const Key) !void {
        const pump = self.pump;
        const pressed = key.header.kind == .key_press;
        if (pump.mode == .preview) {
            if (!pressed) return;
            if (key.value == 0xff1b) {
                pump.done = true;
                return;
            }
            return self.resizePreview(zoomKey(key.value) orelse return);
        }
        if (pump.focused != self) return;
        const state = pump.keyState(key.value, key.code);
        if (state.owner == .menu) return;
        const input = keyInput(key.value, key.code, key.state);
        if (pump.text_input and offerToIme(&input)) {
            // Keep offering repeats to the IM while the editor is active.
            // A consumed release still finishes any driver-owned press.
            if (self.api.gtk_im_context_filter_keypress(pump.im.?, key) != 0 and pressed)
                return state.imePress();
        }
        if (state.transition(input, pressed)) |value| try self.send(value);
    }

    fn scroll(self: *Window, e: *const Scroll) !void {
        const y: f32 = switch (e.direction) {
            0, 1 => 1, // up, down
            4 => @floatCast(-e.dy), // smooth scrolling is positive down
            else => return,
        };
        const steps = detents(&self.wheel, y, @intFromBool(e.direction == 1));
        if (steps == 0) return;
        if (self.pump.mode == .preview) return self.resizePreview(.{ .steps = steps });
        try self.send(.{ .kind = .wheel, .point = local(e.x, e.y), .wheel = steps });
    }

    fn local(x: f64, y: f64) t.Point {
        return .{ .x = std.math.lossyCast(i32, @floor(x)), .y = std.math.lossyCast(i32, @floor(y)) };
    }

    fn sample(self: *const Window, e: *const Event) Sample {
        var result = Sample{ .client = local(e.mouse.x, e.mouse.y) };
        if (self.pump.x11) {
            var x: f64 = undefined;
            var y: f64 = undefined;
            if (self.api.gdk_event_get_root_coords(e, &x, &y) != 0) result.root = local(x, y);
        }
        return result;
    }

    fn reposition(self: *Window, pos: t.Point, pointer: Point, from_wm: bool) !void {
        const pump = self.pump;
        if (pump.suspended) return;
        const monitor = pump.monitor(pointer) catch return pump.suspendDisplay();
        if (!pump.api.includesMonitor(pump.display, monitor)) return pump.suspendDisplay();
        const area = pump.bounds(monitor) catch return pump.suspendDisplay();
        if (from_wm) self.at = pos;
        try self.send(.{ .kind = .reposition, .point = pos, .area = workArea(area) });
    }

    fn flushDrag(self: *Window) !void {
        const sample_point = self.pending.point orelse return;
        const pos = self.pending.take(if (self.pump.x11) .{} else self.at, self.press.client).?;
        if (std.meta.eql(pos, self.at)) return;
        const pointer = if (self.pump.x11) Point{ .x = sample_point.x, .y = sample_point.y } else monitorPoint(self.rectangle(pos));
        try self.reposition(pos, pointer, false);
    }

    fn dragTick(_: *W, _: Handle, self: *Window) callconv(.c) c_int {
        const pump = self.pump;
        self.flushDrag() catch |err| pump.fail(err);
        return 0; // one update, immediately before this frame's paint
    }

    fn motion(self: *Window, e: *const Event) !void {
        const pump = self.pump;
        if (self.buttons.anchor == null)
            return self.send(.{ .kind = .move, .point = local(e.mouse.x, e.mouse.y) });
        const current = self.sample(e);
        const point = current.client;
        const start = self.buttons.move(current.pointer());
        if (!self.buttons.dragging) {
            if (e.kind == .motion) try self.send(.{ .kind = .move, .point = point });
            return;
        }
        const anchor = self.press.client;
        if (start) {
            const id = self.id;
            try self.send(.{ .kind = .drag_start, .point = anchor });
            if (pump.done or pump.find(id) != self or !self.buttons.dragging) return;
        }
        if (self.compositorMoved()) {
            // GDK has the button serial for the compositor's native move.
            if (start) self.api.gtk_window_begin_move_drag(self.widget, 1, point.x, point.y, e.mouse.header.time);
            return;
        }
        if (pump.mode == .preview) {
            const root = current.root orelse return;
            const pos = relativePosition(root, anchor);
            const pointer: Point = .{ .x = root.x, .y = root.y };
            const area = try pump.bounds(try pump.monitor(pointer));
            self.move(area.fit(.{ .x = pos.x, .y = pos.y }, self.size));
            return;
        }
        if (pump.suspended) return;
        if (self.pending.stage(if (pump.x11) current.root orelse return else point)) {
            // wl_subsurface.set_position is applied on the parent's commit.
            const target = if (self.subsurface()) pump.find(.{ .scope = self.id.scope }).? else self;
            self.pending.widget = target.widget;
            self.pending.tag = self.api.gtk_widget_add_tick_callback(target.widget, dragTick, self, null);
        }
    }

    fn button(self: *Window, raw: *const Event) !void {
        const e = &raw.mouse;
        const b: u8 = switch (e.button) {
            1 => 0,
            3 => 1,
            2 => 2,
            8, 9 => @intCast(e.button - 5),
            else => return,
        };
        if (e.header.kind == .button_release) {
            // X11 can compress the final motion into the release. Its root
            // coordinates remain valid even if the window has already moved.
            if (b == 0 and self.pump.x11 and self.buttons.anchor != null and self.pump.mode == .desktop)
                try self.motion(raw);
            // A fast drag may finish entirely between two frame callbacks.
            if (b == 0 and self.pending.point != null) {
                const pump = self.pump;
                const id = self.id;
                self.api.gtk_widget_remove_tick_callback(self.pending.widget, self.pending.tag);
                try self.flushDrag();
                if (pump.done or pump.find(id) != self) return;
            }
            const end = if (b == 0 and self.buttons.dragging and self.pump.x11)
                relativePosition(self.sample(raw).pointer(), self.at)
            else
                local(e.x, e.y);
            if (self.buttons.release(b, end)) |input| try self.send(input);
            return;
        }
        const down = self.sample(raw);
        if (b == 0) self.press = down;
        const point = down.client;
        if (self.pump.mode == .preview) {
            const view: View = .{ .image = self.pump.mode.preview, .size = self.size };
            if (b == 0 and view.hit(point)) self.buttons.press(b, down.pointer(), .draggable);
            return;
        }
        // GDK queues a regular press immediately before its double press.
        // Only the latter represents the second down in the driver protocol.
        if (e.header.kind == .button_press) {
            if (self.api.gdk_event_peek()) |next| {
                defer self.api.gdk_event_free(next);
                if (next.kind == .double_press and next.mouse.header.window == e.header.window and
                    next.mouse.header.time == e.header.time and next.mouse.button == e.button) return;
            }
        }
        const double = !self.selecting and e.header.kind == .double_press and self.buttons.acceptsDouble(b);
        try self.send(.{ .kind = if (double) .double_click else .down, .button = b, .point = point });
    }

    fn clearButtons(self: *Window) void {
        self.pending.cancel(self.api);
        self.buttons = .{};
    }

    fn cancelDrag(self: *Window) !void {
        const dragging = self.buttons.dragging;
        self.clearButtons();
        if (dragging) try self.send(.{ .kind = .drag_end, .point = self.press.client });
    }

    fn event(self: *Window, e: *const Event) !bool {
        const pump = self.pump;
        switch (e.kind) {
            .delete => { // the resident decides when to exit
                // A compositor also closes its layers when an output goes
                // away. That isn't a user request to close the Ghost.
                if (pump.layer != null and !self.is_task) {
                    if (pump.suspended or self.api.gdk_display_get_n_monitors(pump.display) <= 0) return true;
                    if (self.placement) |placement| if (!self.api.includesMonitor(pump.display, placement.monitor)) return true;
                }
                if (pump.mode == .preview) pump.done = true else try self.send(.{ .kind = .close });
                return true;
            },
            .configure => {
                self.configured = e.configure.x != self.at.x or e.configure.y != self.at.y;
                return false;
            },
            .focus => {
                self.focus(if (e.focus.gained != 0) .gained else .lost);
                if (e.focus.gained == 0) {
                    // With X11 pointer focus, crossing a transparent edge or
                    // sibling can cause FocusOut during an implicit grab.
                    // The release or grab-broken event still owns the stroke.
                    if (pump.x11) for (pump.order[0..pump.count]) |w| {
                        if (w.buttons.down != 0) return false;
                    };
                    const id = self.id;
                    const task = self.is_task;
                    try self.cancelDrag();
                    if (task or pump.find(id) == self) try self.send(.{ .kind = .focus_lost, .pointer_only = true });
                }
                return false;
            },
            .window_state => { // GDK_WINDOW_STATE_ICONIFIED
                self.iconified = e.state.current & 2 != 0;
                if (self.iconOwner() and e.state.changed & 2 != 0 and !pump.updating)
                    try pump.setMinimized(e.state.current & 2 != 0);
                return false;
            },
            .grab_broken => {
                const captured = self.buttons.down != 0;
                const id = self.id;
                try self.cancelDrag();
                if ((captured or self.selecting) and pump.find(id) == self) try self.send(.{ .kind = .focus_lost, .pointer_only = true });
                return false;
            },
            else => {},
        }
        if (pump.choosing or pump.popup.handle != null or pump.updating) return false;
        // Without GDK_TOUCH_MASK, GTK promotes the primary contact to a
        // pointer stream. Check the physical source, not the virtual master.
        switch (e.kind) {
            .motion, .button_press, .double_press, .button_release, .scroll => {
                if (pump.suspended) return false;
                self.touch = if (self.api.gdk_event_get_source_device(e)) |device|
                    self.api.gdk_device_get_source(device) == 5 // GDK_SOURCE_TOUCHSCREEN
                else
                    false;
            },
            else => {},
        }
        switch (e.kind) {
            .motion => try self.motion(e),
            .button_press, .double_press, .button_release => try self.button(e),
            .key_press, .key_release => try self.keyboard(&e.key),
            .leave => {
                const id = self.id;
                if (self.compositorMoved() and self.buttons.dragging) try self.cancelDrag();
                if (pump.find(id) == self) try self.send(.{ .kind = .leave });
            },
            .scroll => try self.scroll(&e.scroll),
            else => return false,
        }
        return true;
    }

    fn onEvent(_: *W, e: *const Event, self: *Window) callconv(.c) c_int {
        const pump = self.pump;
        if (pump.done) return @intFromBool(e.kind == .delete);
        const handled = self.event(e) catch |err| {
            pump.fail(err);
            return 1;
        };
        return @intFromBool(handled);
    }

    fn dropTarget(self: *Window, context: Handle) ?Handle {
        const pump = self.pump;
        if (pump.done or pump.choosing or pump.updating or pump.popup.handle != null) return null;
        if (self.api.gdk_drag_context_get_actions(context) & 2 == 0) return null;
        return self.api.gtk_drag_dest_find_target(self.widget, context, null);
    }

    fn dragMotion(widget: *W, context: Handle, _: c_int, _: c_int, time: u32, self: *Window) callconv(.c) c_int {
        const target = self.dropTarget(context) orelse return 0;
        if (self.selection.motion(context)) self.api.gtk_drag_get_data(widget, context, target, time);
        return 1;
    }

    fn dragLeave(_: *W, context: Handle, _: u32, self: *Window) callconv(.c) void {
        self.selection.leave(context);
    }

    fn dragDrop(widget: *W, context: Handle, _: c_int, _: c_int, time: u32, self: *Window) callconv(.c) c_int {
        const target = self.dropTarget(context) orelse return 0;
        if (self.selection.commit(context)) self.api.gtk_drag_get_data(widget, context, target, time);
        return 1;
    }

    fn drop(self: *Window, selection: Handle, point: t.Point, phases: []const bool, id: u64) !bool {
        const pump = self.pump;
        const length = self.api.gtk_selection_data_get_length(selection);
        if (length <= 0 or length > drops.max_bytes) return false;
        const uris = self.api.gtk_selection_data_get_uris(selection) orelse {
            const utf8 = self.api.gtk_selection_data_get_text(selection) orelse return false;
            defer gtk.api.g_free(utf8);
            const text = std.mem.span(utf8);
            if (text.len == 0 or text.len > drops.max_bytes) return false;
            for (phases) |entering| try self.send(.{ .kind = .drop, .drop_id = id, .drop_kind = .text, .drop_enter = entering, .point = point, .text = text });
            return true;
        };
        defer pump.api.g_strfreev(uris);
        var paths: std.ArrayList(u8) = .empty;
        defer paths.deinit(pump.gpa);
        var i: usize = 0;
        while (uris[i]) |uri| : (i += 1) {
            if (i == drops.max_items) return false;
            const value = std.mem.span(uri);
            if (std.ascii.startsWithIgnoreCase(value, "https://") or std.ascii.startsWithIgnoreCase(value, "http://") or @import("../nar/requests.zig").association(value)) {
                try appendDrop(pump.gpa, &paths, value);
                continue;
            }
            var host: ?[*:0]u8 = null;
            defer if (host) |h| gtk.api.g_free(h);
            const path = self.api.g_filename_from_uri(uri, &host, null) orelse continue;
            defer gtk.api.g_free(path);
            if (host) |h| if (h[0] != 0 and !std.ascii.eqlIgnoreCase(std.mem.span(h), "localhost")) continue;
            try appendDrop(self.pump.gpa, &paths, std.mem.span(path));
        }
        if (paths.items.len == 0 or paths.items.len > drops.max_bytes) return false;
        for (phases) |entering| try self.send(.{ .kind = .drop, .drop_id = id, .drop_enter = entering, .point = point, .text = paths.items });
        return true;
    }

    fn received(_: *W, context: Handle, x: c_int, y: c_int, selection: Handle, _: u32, time: u32, self: *Window) callconv(.c) void {
        const id = self.selection.id;
        const phases = self.selection.receive(context) orelse return;
        const pump = self.pump;
        var accepted = false;
        defer if (!phases[phases.len - 1]) pump.api.gtk_drag_finish(context, @intFromBool(accepted), 0, time);
        if (pump.done or pump.choosing or pump.updating or pump.popup.handle != null) return;
        accepted = self.drop(selection, .{ .x = x, .y = y }, phases, id) catch |err| {
            pump.fail(err);
            return;
        };
    }
};

pub fn show(io: std.Io, allocator: std.mem.Allocator, image: Bitmap) !void {
    const diagnostics = diagnosticStream();
    var pump = try Pump.init(allocator, .{ .preview = image });
    defer pump.deinit();
    try pump.run(io, diagnostics);
}

pub fn live(io: std.Io, gpa: std.mem.Allocator, driver: t.Driver) !void {
    const diagnostics = diagnosticStream();
    var pump = try Pump.init(gpa, .{ .desktop = driver });
    defer pump.deinit();
    pump.lifecycle.start(pump.x11);
    defer pump.lifecycle.deinit();
    try pump.run(io, diagnostics);
}

test {
    _ = common;
}

// Drive the real pump without a display server. A missing slot models GDK
// updating its monitor list in stages as the compositor wakes up.
const DisplayFixture = struct {
    count: c_int = 1,
    missing: ?c_int = null,
    areas: [2]Rect = .{
        .{ .x = 0, .y = 0, .w = 1280, .h = 720 },
        .{ .x = -800, .y = 0, .w = 800, .h = 600 },
    },
    ticks: usize = 0,
    screen: t.Point = .{},
    primary: t.Area = .{},
    samples: usize = 0,
    displays: usize = 0,
    visible: bool = false,
    lost: ?t.WindowId = null,
    reply: t.Update = .{},
    maps: [4]t.WindowId = undefined,
    mapped: usize = 0,
    moved: t.Point = .{},
    fail_update: bool = false,
    ended: std.Io.Event = .unset,

    fn instance(ctx: Handle) *DisplayFixture {
        return @ptrCast(@alignCast(ctx));
    }

    fn countMonitors(ctx: Handle) callconv(.c) c_int {
        return instance(ctx).count;
    }

    fn monitor(ctx: Handle, i: c_int) callconv(.c) ?Handle {
        const self = instance(ctx);
        std.debug.assert(i >= 0 and i < self.count);
        return if (self.missing == i) null else &self.areas[@intCast(i)];
    }

    fn primaryMonitor(ctx: Handle) callconv(.c) ?Handle {
        return monitor(ctx, 0);
    }

    fn readArea(handle: Handle, rect: *Rect) callconv(.c) void {
        const area: *Rect = @ptrCast(@alignCast(handle));
        rect.* = area.*;
    }

    fn visual(ctx: Handle) callconv(.c) Handle {
        return ctx;
    }

    fn depth(_: Handle) callconv(.c) c_int {
        return 24;
    }

    fn clock() callconv(.c) i64 {
        return 0;
    }

    fn scale(_: Handle) callconv(.c) c_int {
        return 1;
    }

    fn backing(_: *W) callconv(.c) c_int {
        return 1;
    }

    fn native(widget: *W) callconv(.c) ?Handle {
        const w: *Window = @ptrCast(@alignCast(widget));
        return if (w.pump.x11) widget else null;
    }

    fn show(widget: *W) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(widget));
        const self = instance(w.pump.display);
        self.maps[self.mapped] = w.id;
        self.mapped += 1;
    }

    fn move(widget: *W, x: c_int, y: c_int) callconv(.c) void {
        const w: *Window = @ptrCast(@alignCast(widget));
        instance(w.pump.display).moved = .{ .x = x, .y = y };
    }

    fn pending(p: *Pump, windows: []Window, frames: []const t.Frame) void {
        for (windows, frames, 0..) |*w, frame, i| {
            w.* = .{
                .pump = p,
                .api = p.api,
                .widget = @ptrCast(w),
                .id = frame.id,
                .at = frame.position,
                .size = Size.from(frame.bitmap.?),
                .uploaded = frame.bitmap_id,
                .visible = true,
                .show_pending = true,
            };
            p.order[i] = w;
        }
        p.count = windows.len;
    }

    fn update(ctx: Handle, input: t.Input) !t.Update {
        const self = instance(ctx);
        if (self.fail_update) return error.ImageSurfaceFailed;
        if (input.kind == .focus_lost) {
            if (!input.pointer_only or self.lost != null) return error.UnexpectedFocusLoss;
            self.lost = input.window;
            return .{};
        }
        if (input.kind == .reposition) return .{};
        if (input.kind != .tick) return error.UnexpectedInput;
        self.ticks += 1;
        self.visible = input.shell_visible;
        self.screen = input.screen;
        self.primary = input.primary;
        if (input.geometry) |sample| {
            self.samples += 1;
            self.displays = sample.displays.len;
        }
        defer self.reply = .{};
        return self.reply;
    }

    fn acknowledge(_: Handle) void {}

    fn pump(self: *DisplayFixture, api: *Api) Pump {
        api.gdk_display_get_n_monitors = countMonitors;
        api.gdk_display_get_monitor = monitor;
        api.gdk_display_get_primary_monitor = primaryMonitor;
        api.gdk_monitor_get_geometry = readArea;
        api.gdk_monitor_get_workarea = readArea;
        api.gdk_monitor_get_scale_factor = scale;
        api.gtk_widget_get_scale_factor = backing;
        api.gtk_window_move = move;
        api.gdk_screen_get_system_visual = visual;
        api.gdk_visual_get_depth = depth;
        api.g_get_monotonic_time = clock;
        return .{
            .gpa = std.testing.allocator,
            .api = api,
            .display = self,
            .screen = self,
            .x11 = false,
            .layer = null,
            .mode = .{ .desktop = .{
                .title = "",
                .context = self,
                .update = update,
                .acknowledge = acknowledge,
                .command = undefined,
                .os_change = undefined,
                .presented = undefined,
                .ended = &self.ended,
            } },
        };
    }
};

test "GTK keeps ticking on the last complete desktop until every monitor returns" {
    const testing = std.testing;
    var journal = @import("../runtime_log.zig").Journal.init(testing.io, testing.allocator, .{ .enabled = true });
    defer journal.deinit();
    var fixture = DisplayFixture{ .count = 2 };
    var api: Api = undefined;
    var pump = fixture.pump(&api);
    pump.mode.desktop.trace = journal.trace();
    try pump.tick();
    try testing.expectEqual(2, fixture.displays);
    fixture.count = 0;
    try pump.tick();
    fixture.count = 2;
    fixture.missing = 1;
    fixture.areas[0].w = 1920;
    try testing.expectEqual(t.Point{}, api.initialSize(&fixture));
    try pump.tick();
    fixture.missing = null;
    fixture.areas[1].h = 0;
    try pump.tick();
    try testing.expectEqual(4, fixture.ticks);
    try testing.expectEqual(1, fixture.samples);
    try testing.expectEqual(800, Pump.monitorArea(&pump, .{ .x = -390, .y = 30 }).?.w);
    try testing.expectEqual(1280, Pump.monitorArea(&pump, .{ .x = 30, .y = 30 }).?.w);
    try testing.expectEqual(1280, fixture.primary.w);
    try testing.expectEqual(720, fixture.screen.y);
    fixture.areas[1].h = 600;
    try pump.tick();
    try pump.tick();
    try testing.expectEqual(3, fixture.samples);
    try testing.expectEqual(1920, fixture.screen.x);
    try testing.expectEqual(2, fixture.displays);
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const log = journal.report(pool.allocator(), "");
    try testing.expectEqual(2, std.mem.countScalar(u8, log, '\n'));
    try testing.expect(std.mem.find(u8, log, "display.suspended") != null);
    try testing.expect(std.mem.find(u8, log, "display.resumed") != null);
    fixture.count = 0;
    fixture.fail_update = true;
    try testing.expectError(error.ImageSurfaceFailed, pump.tick());
}

test "GTK offline ticks retire visibility and dismiss popups without replacing pending artwork" {
    const testing = std.testing;
    var fixture = DisplayFixture{};
    var api: Api = undefined;
    var pump = fixture.pump(&api);
    const saved = gtk.api;
    defer gtk.api = saved;
    gtk.api.gtk_widget_get_window = DisplayFixture.native;
    var shell = Window{ .pump = &pump, .api = &api, .widget = undefined, .id = .{}, .visible = true, .mapped = true, .size = .{ .w = 87, .h = 140 } };
    shell.widget = @ptrCast(&shell);
    pump.order[0] = &shell;
    pump.count = 1;
    try pump.tick();
    try testing.expect(fixture.visible);

    fixture.count = 0;
    shell.mapped = false;
    shell.show_pending = true;
    var active = std.atomic.Value(u64).init(0);
    pump.mode.desktop.active_menu = &active;
    const pack: t.Pack = .{ .name = "", .path = "", .folder = "" };
    fixture.reply.popup = .{ .point = .{}, .options = .{
        .scope = 0,
        .popup_serial = 17,
        .io = testing.io,
        .ghost = pack,
        .shell = pack,
        .balloon = pack,
        .ghosts = &.{},
        .shells = &.{},
        .balloons = &.{},
        .dress = &.{},
        .resources = &.{},
        .shell_scale = 100,
        .balloon_scale = 100,
        .topmost = false,
    } };
    const popup = fixture.reply.popup;
    try pump.tick();
    try testing.expect(!fixture.visible);
    try testing.expectEqual(1280, fixture.primary.w);
    try testing.expectEqual(1, fixture.samples);
    try testing.expectEqual(0, active.load(.acquire));
    try testing.expectEqual(Size{ .w = 87, .h = 140 }, shell.size);
    gtk.api.gtk_widget_show = DisplayFixture.show;
    fixture.count = 1;
    fixture.reply.popup = popup;
    try pump.tick();
    try testing.expect(fixture.visible);
    try testing.expectEqual(0, active.load(.acquire));
    try testing.expectEqual(Size{ .w = 87, .h = 140 }, shell.size);
    try testing.expectEqualSlices(t.WindowId, &.{.{}}, fixture.maps[0..fixture.mapped]);
}

test "Wayland resume maps a pending parent before a position-only Balloon update" {
    const saved = gtk.api;
    defer gtk.api = saved;
    gtk.api.gtk_widget_get_window = DisplayFixture.native;
    gtk.api.gtk_widget_show = DisplayFixture.show;
    var fixture = DisplayFixture{};
    var api: Api = undefined;
    var pump = fixture.pump(&api);
    pump.suspended = true;
    var pixels: [1]model.Pixel = undefined;
    const image: Bitmap = .{ .width = 1, .height = 1, .pixels = &pixels };
    var frames = [_]t.Frame{
        .{ .id = .{}, .bitmap = image, .position = .{ .x = 100, .y = 200 } },
        .{ .id = .{ .part = .balloon }, .bitmap = image },
    };
    var windows: [2]Window = undefined;
    DisplayFixture.pending(&pump, &windows, &frames);
    frames[1].position = .{ .x = 50, .y = 60 };
    fixture.reply.frames = &frames;
    try pump.tick();
    try std.testing.expectEqualSlices(t.WindowId, &.{ .{}, .{ .part = .balloon } }, fixture.maps[0..fixture.mapped]);
    try std.testing.expectEqual(t.Point{ .x = -50, .y = -140 }, fixture.moved);
}

test "idle Wayland remap retains back-to-front scope order and Shell before Balloon" {
    const saved = gtk.api;
    defer gtk.api = saved;
    gtk.api.gtk_widget_get_window = DisplayFixture.native;
    gtk.api.gtk_widget_show = DisplayFixture.show;
    var fixture = DisplayFixture{};
    var api: Api = undefined;
    var pump = fixture.pump(&api);
    var layer: Layer = undefined;
    pump.layer = &layer;
    pump.suspended = true;
    var pixels: [1]model.Pixel = undefined;
    const image: Bitmap = .{ .width = 1, .height = 1, .pixels = &pixels };
    const frames = [_]t.Frame{
        .{ .id = .{}, .bitmap = image, .bitmap_id = 1 },
        .{ .id = .{ .part = .balloon }, .bitmap = image, .bitmap_id = 2 },
        .{ .id = .{ .scope = 42 }, .bitmap = image, .bitmap_id = 3 },
        .{ .id = .{ .scope = 42, .part = .balloon }, .bitmap = image, .bitmap_id = 4 },
    };
    var windows: [4]Window = undefined;
    DisplayFixture.pending(&pump, &windows, &frames);
    const configured = groups.Groups.descriptor("seriko.zorder,0,42\n");
    fixture.reply = .{ .frames = &frames, .repaint = true, .zorder = &configured.zorder };
    try pump.send(.{ .kind = .tick });
    try pump.send(.{ .kind = .tick });
    try std.testing.expectEqual(0, fixture.mapped);
    pump.suspended = false;
    pump.mapDeferred();
    try std.testing.expectEqualSlices(t.WindowId, &.{ frames[2].id, frames[3].id, frames[0].id, frames[1].id }, fixture.maps[0..fixture.mapped]);
}

test "Wayland incomplete output lists do not change earlier work-area probes" {
    const Native = struct {
        fn valid(_: Handle, rect: *Rect) callconv(.c) void {
            rect.* = .{ .x = 0, .y = 0, .w = 1280, .h = 720 };
        }
    };
    var fixture = DisplayFixture{ .count = 2 };
    var api: Api = undefined;
    var pump = fixture.pump(&api);
    var layer: Layer = undefined;
    pump.layer = &layer;
    const original: Rect = .{ .x = 0, .y = 0, .w = 1200, .h = 690 };
    defer pump.outputs.deinit(pump.gpa);
    try pump.outputs.append(pump.gpa, .{ .monitor = &fixture.areas[0], .horizontal = @ptrCast(&fixture), .vertical = @ptrCast(&fixture), .bounds = original });
    api.gtk_widget_get_allocated_width = DisplayFixture.backing;
    api.gtk_widget_get_allocated_height = DisplayFixture.backing;
    fixture.areas[1].h = 0;
    for (0..2) |i| {
        api.gdk_monitor_get_geometry = if (i == 0) DisplayFixture.readArea else Native.valid;
        api.gdk_monitor_get_workarea = if (i == 0) Native.valid else DisplayFixture.readArea;
        var input: t.Input = .{ .kind = .tick };
        var observed: geometry.Storage = .{};
        try std.testing.expectError(error.NoMonitor, pump.sampleOutputs(&input, &observed));
        try std.testing.expectEqual(original, try pump.bounds(&fixture.areas[0]));
    }
}

test "X11 tick observes the corrected Shell rectangle before publishing offscreen state" {
    const Native = struct {
        fn at(ctx: Handle, _: c_int, _: c_int) callconv(.c) ?Handle {
            return DisplayFixture.primaryMonitor(ctx);
        }

        fn dimension(_: Handle) callconv(.c) c_int {
            return 1280;
        }

        fn origin(_: Handle, x: *c_int, y: *c_int) callconv(.c) c_int {
            x.* = 120;
            y.* = 60;
            return 1;
        }

        fn noSeat(_: Handle) callconv(.c) ?Handle {
            return null;
        }
    };
    const saved = gtk.api;
    defer gtk.api = saved;
    gtk.api.gtk_widget_get_window = DisplayFixture.native;
    var fixture = DisplayFixture{};
    var api: Api = undefined;
    var pump = fixture.pump(&api);
    pump.x11 = true;
    api.gdk_display_get_monitor_at_point = Native.at;
    api.gdk_screen_get_root_window = DisplayFixture.visual;
    api.gdk_window_get_width = Native.dimension;
    api.gdk_window_get_height = Native.dimension;
    api.gdk_window_get_origin = Native.origin;
    api.gdk_display_get_default_seat = Native.noSeat;
    var shell = Window{ .pump = &pump, .api = &api, .widget = undefined, .id = .{}, .visible = true, .mapped = true, .configured = true, .at = .{ .x = -60 }, .size = .{ .w = 80, .h = 100 } };
    shell.widget = @ptrCast(&shell);
    pump.order[0] = &shell;
    pump.count = 1;
    var input: t.Input = .{ .kind = .tick };
    var observed: geometry.Storage = .{};
    _ = try pump.sampleOutputs(&input, &observed);
    try std.testing.expect(!input.offscreen);
    try std.testing.expectEqual(t.Area{ .x = 120, .y = 60, .w = 80, .h = 100 }, observed.view().windows[0].rect);
}

test "GTK monitor loss between a drag and its release preserves the last window position" {
    const testing = std.testing;
    var fixture = DisplayFixture{};
    var api: Api = undefined;
    var pump = fixture.pump(&api);
    try pump.tick();
    const before = t.Point{ .x = 360, .y = 110 };
    var shell = Window{ .pump = &pump, .api = &api, .widget = undefined, .id = .{}, .at = before };
    pump.order[0] = &shell;
    pump.count = 1;
    fixture.count = 0;
    shell.buttons.press(0, .{}, .draggable);
    _ = shell.buttons.move(.{ .x = 50 });
    _ = shell.pending.stage(.{ .x = 410, .y = 130 });
    pump.updating = true;
    try shell.flushDrag();
    try testing.expect(fixture.lost == null);
    pump.updating = false;
    try pump.flushPointerLoss();
    try testing.expectEqual(shell.id, fixture.lost.?);
    try testing.expect(shell.buttons.release(0, .{}) == null);
    try shell.reposition(.{}, .{ .x = 0, .y = 0 }, true);
    try testing.expectEqual(before, shell.at);
    try testing.expectEqual(1, fixture.ticks);
    fixture.count = 1;
    try pump.tick();
    try testing.expectEqual(2, fixture.samples);
    try testing.expectEqual(before, shell.at);
}

test "GTK waits for the first desktop without inventing geometry and can stop while waiting" {
    const testing = std.testing;
    var fixture = DisplayFixture{ .count = 0 };
    var api: Api = undefined;
    var pump = fixture.pump(&api);
    try testing.expectError(error.NoMonitor, api.primaryMonitor(&fixture));
    try testing.expectEqual(t.Point{}, api.initialSize(&fixture));
    try pump.tick();
    try testing.expect(!pump.done);
    try testing.expectEqual(0, fixture.ticks);
    fixture.count = 1;
    try pump.tick();
    try testing.expectEqual(1, fixture.samples);
    try testing.expectEqual(1280, fixture.screen.x);

    fixture.count = 0;
    pump = fixture.pump(&api);
    try pump.tick();
    fixture.ended.set(testing.io);
    try pump.tick();
    try testing.expect(pump.done);
    try testing.expectEqual(1, fixture.ticks);
}

test "GTK programmatic activation restores a transparent icon owner but only presents visible artwork" {
    const Native = struct {
        iconic: bool = true,

        fn deiconify(widget: *W) callconv(.c) void {
            const window: *@This() = @ptrCast(@alignCast(widget));
            window.iconic = false;
        }
    };
    var api: Api = undefined;
    api.gtk_window_deiconify = Native.deiconify;
    var pump: Pump = .{
        .gpa = std.testing.allocator,
        .mode = .{ .desktop = undefined },
        .api = &api,
        .display = undefined,
        .screen = undefined,
        .x11 = true,
        .layer = null,
    };
    var native: [3]Native = @splat(.{});
    var primary = Window{ .pump = &pump, .api = &api, .id = .{}, .widget = @ptrCast(&native[0]), .mapped = true };
    var partner = Window{ .pump = &pump, .api = &api, .id = .{ .scope = 1 }, .widget = @ptrCast(&native[1]), .mapped = true, .visible = true };
    var hidden = Window{ .pump = &pump, .api = &api, .id = .{ .scope = 2 }, .widget = @ptrCast(&native[2]), .mapped = true };
    pump.count = 3;
    pump.order[0..3].* = .{ &primary, &partner, &hidden };

    // After group restoration the primary still holds the transparent
    // anchor. The partner, not the anchor, should receive activation.
    try std.testing.expect(pump.restoreForActivation() == &partner);
    try std.testing.expect(!native[0].iconic and !native[1].iconic and native[2].iconic);
    try std.testing.expect(primary.mapped and !primary.visible and !hidden.visible);
    // Ordinary activation must not revive an unmapped primary, nor try
    // to deiconify a Wayland Balloon subsurface as a toplevel.
    primary.mapped = false;
    native[0].iconic = true;
    pump.x11 = false;
    hidden.id.part = .balloon;
    hidden.visible = true;
    try std.testing.expect(pump.restoreForActivation() == &partner);
    try std.testing.expect(native[0].iconic and native[2].iconic);
}

test "Wayland xdg reports a visible Shell without manufacturing global geometry" {
    var pump = Pump{ .gpa = std.testing.allocator, .mode = undefined, .api = undefined, .display = undefined, .screen = undefined, .x11 = false, .layer = null };
    var shell = Window{ .pump = &pump, .id = .{ .scope = 3 }, .api = undefined, .widget = undefined, .visible = true, .mapped = true };
    var balloon = Window{ .pump = &pump, .id = .{ .part = .balloon }, .api = undefined, .widget = undefined, .visible = true, .mapped = true };
    pump.order[0] = &balloon;
    pump.order[1] = &shell;
    pump.count = 2;
    for (0..4) |i| {
        shell.iconified = i == 1;
        pump.minimized = i == 2;
        shell.visible = i != 3;
        var input: t.Input = .{ .kind = .tick, .can_position = false };
        var observed: geometry.Storage = .{};
        try pump.observeShells(&input, &observed, .{});
        try std.testing.expectEqual(i == 0, input.shell_visible);
        try std.testing.expectEqual(0, observed.window_count);
        try std.testing.expect(input.monitors == null);
    }
}

test "Wayland task activation restores the minimized group without an iconified-state event" {
    const Transitions = struct {
        minimized: bool = false,
        count: usize = 0,
        fn update(ctx: *anyopaque, input: t.Input) !t.Update {
            const states: *@This() = @ptrCast(@alignCast(ctx));
            states.minimized = input.kind == .minimize;
            states.count += 1;
            return .{};
        }
    };
    var states: Transitions = .{};
    var pump: Pump = .{
        .gpa = std.testing.allocator,
        .mode = .{ .desktop = .{
            .context = &states,
            .title = "",
            .update = Transitions.update,
            .os_change = undefined,
            .command = undefined,
            .acknowledge = undefined,
            .ended = undefined,
            .presented = undefined,
        } },
        .api = undefined,
        .display = undefined,
        .screen = undefined,
        .x11 = false,
        .layer = undefined,
    };
    pump.task = .{ .pump = &pump, .id = .{}, .api = undefined, .widget = undefined, .is_task = true };
    try pump.setMinimized(true);
    try std.testing.expect(states.minimized);
    pump.task.?.focus(.gained);
    pump.task.?.focus(.gained);
    try std.testing.expect(!pump.minimized and !states.minimized);
    try std.testing.expectEqual(2, states.count);
}

test "layer shell measured extents allow relative overlaps but not an inferred panel edge or absolute window" {
    const output = t.Area{ .x = -1920, .w = 1920, .h = 1080 };
    const work = Rect{ .x = -1920, .y = 0, .w = 1920, .h = 1080 };
    var probe: Layer.WorkArea = .{ .monitor = undefined, .horizontal = undefined, .vertical = undefined };
    _ = probe.measure(work, 1, 1);
    try std.testing.expect(!probe.origin_known);
    _ = probe.measure(work, 1920, 1040);
    try std.testing.expect(!probe.origin_known);
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const shell = geometry.Window{ .scope = 0, .rect = .{ .x = -300, .y = 500, .w = 150, .h = 400 }, .relative_to = output };
    var other = shell;
    other.scope = 1;
    const same = try geometry.collect(pool.allocator(), &.{.{ .windows = &.{ shell, other } }});
    try std.testing.expectEqualStrings("0-1", same.overlap);
    other.relative_to = null;
    const different = try geometry.collect(pool.allocator(), &.{.{ .windows = &.{ shell, other } }});
    try std.testing.expectEqualStrings("", different.overlap);
    _ = probe.measure(work, 1920, 1080);
    try std.testing.expect(probe.origin_known);
}

test "panel-relative layer margins keep a pair together on a secondary output" {
    const area: Rect = .{ .x = -1920, .y = 28, .w = 1920, .h = 1004 };
    const body: t.Area = .{ .x = -410, .y = 532, .w = 300, .h = 500 };
    const speech: t.Area = .{ .x = -735, .y = 540, .w = 320, .h = 160 };
    try std.testing.expectEqual(t.Point{ .x = 1510, .y = 0 }, layerMargins(area, body, false));
    try std.testing.expectEqual(t.Point{ .x = 1185, .y = 332 }, layerMargins(area, speech, false));
    try std.testing.expectEqual(t.Point{ .x = 1510, .y = 504 }, layerMargins(area, body, true));
}

test "X11 drag threshold ignores script motion under a held pointer" {
    var buttons: Buttons = .{};
    const press = Sample{ .client = .{ .x = 15, .y = 30 }, .root = .{ .x = 315, .y = 430 } };
    buttons.press(0, press.pointer(), .draggable);
    const slight = Sample{ .client = .{ .x = -50, .y = 30 }, .root = .{ .x = 316, .y = 430 } };
    try std.testing.expect(!buttons.move(slight.pointer()));
    const dragged = Sample{ .client = .{ .x = -55, .y = 30 }, .root = .{ .x = 320, .y = 430 } };
    try std.testing.expect(buttons.move(dragged.pointer()));
    try std.testing.expectEqual(t.Point{ .x = 305, .y = 400 }, relativePosition(dragged.root.?, press.client));
}

test "Wayland drag takes only the final sample before the owning surface commits" {
    var drag: PendingDrag = .{};
    const press: t.Point = .{ .x = 8, .y = 4 };
    const origin: t.Point = .{ .x = 90, .y = 100 };
    try std.testing.expect(drag.stage(.{ .x = 13, .y = 4 }));
    try std.testing.expect(!drag.stage(.{ .x = 18, .y = 3 }));
    const applied = drag.take(origin, press).?;
    try std.testing.expectEqual(t.Point{ .x = 100, .y = 99 }, applied);
    try std.testing.expect(drag.take(applied, press) == null);
    try std.testing.expect(drag.stage(.{ .x = 9, .y = 4 }));
    try std.testing.expectEqual(t.Point{ .x = 101, .y = 99 }, drag.take(applied, press).?);
}

test "monitor choice uses the Shell center and detects even partial clipping at signed desktop limits" {
    const area: t.Area = .{ .x = -1920, .y = 22, .w = 1920, .h = 1058 };
    const inside: t.Area = .{ .x = -201, .y = 22, .w = 201, .h = 1058 };
    try std.testing.expectEqual(Point{ .x = -101, .y = 551 }, monitorPoint(inside));
    try std.testing.expect(!clipsShell(area, inside));
    var shell = inside;
    shell.x += 1;
    try std.testing.expect(clipsShell(area, shell));
    shell.x = std.math.maxInt(i32) - 1;
    shell.y = std.math.minInt(i32);
    try std.testing.expectEqual(Point{ .x = std.math.maxInt(i32), .y = -2147483119 }, monitorPoint(shell));
    try std.testing.expect(clipsShell(area, shell));
}

test "a Wayland Balloon drag uses local motion, including outside its Shell, without counting follow twice" {
    const press: t.Point = .{ .x = 20, .y = 40 };
    const start: t.Point = .{ .x = 240, .y = 90 };
    const dragged = dragPosition(start, press, .{ .x = -30, .y = 15 });
    try std.testing.expectEqual(t.Point{ .x = 190, .y = 65 }, dragged);
    // Once the surface has moved the pointer is back at the anchor.
    try std.testing.expectEqual(dragged, dragPosition(dragged, press, press));
    const relative = relativePosition(dragged, .{ .x = 500, .y = 100 });
    try std.testing.expectEqual(t.Point{ .x = -310, .y = -35 }, relative);
    try std.testing.expectEqual(relative, relativePosition(.{ .x = 90, .y = 75 }, .{ .x = 400, .y = 110 }));
}

test "dragging a partly off-screen surface recovers from a saturated desktop coordinate" {
    const start: t.Point = .{ .x = std.math.minInt(i32), .y = std.math.maxInt(i32) };
    const press: t.Point = .{ .x = 30, .y = 30 };
    try std.testing.expectEqual(start, dragPosition(start, press, .{ .x = 5, .y = 64 }));
    try std.testing.expectEqual(t.Point{ .x = -2147483640, .y = 2147483637 }, dragPosition(start, press, .{ .x = 38, .y = 20 }));
}

test "live bitmap coordinates follow the blitter and preserve captured motion outside the window" {
    var pixels: [4]model.Pixel = @splat(.{ .r = 0, .g = 0, .b = 0, .a = 0 });
    const view: View = .{ .image = .{ .width = 2, .height = 2, .pixels = &pixels }, .size = .{ .w = 3, .h = 3 } };
    try std.testing.expectEqual(t.Point{ .x = 0, .y = 1 }, view.pixel(Window.local(1.9, 2.0)));
    try std.testing.expectEqual(t.Point{ .x = -1, .y = 2 }, view.pixel(Window.local(-0.1, 3.0)));
    pixels[0].a = 1;
    try std.testing.expect(view.hit(.{ .x = 1, .y = 1 }));
    pixels[0].a = 0;
    try std.testing.expect(!view.hit(.{ .x = 1, .y = 1 }));
}

test "live input preserves clicks but suppresses the up after a double click or a real drag" {
    var buttons: Buttons = .{};
    const p = t.Point{ .x = 20, .y = 30 };
    buttons.press(0, p, .draggable);
    try std.testing.expect(!buttons.move(.{ .x = 22, .y = 29 }));
    const click = buttons.release(0, p) orelse return error.MissingClick;
    try std.testing.expectEqual(.up, click.kind);
    buttons.press(0, p, .from(.double_click, &.{}));
    try std.testing.expect(buttons.release(0, p) == null);
    buttons.press(0, p, .click);
    try std.testing.expect(!buttons.move(.{ .x = 30, .y = 30 }));
    const non_draggable = buttons.release(0, p) orelse return error.MissingClick;
    try std.testing.expectEqual(.up, non_draggable.kind);
    buttons.press(0, p, .draggable);
    try std.testing.expect(buttons.move(.{ .x = 20, .y = 25 }));
    try std.testing.expect(!buttons.move(.{ .x = 10, .y = 25 }));
    buttons.press(1, p, .click);
    const right = buttons.release(1, p) orelse return error.MissingClick;
    try std.testing.expectEqual(.up, right.kind);
    const end = buttons.release(0, p) orelse return error.MissingDragEnd;
    try std.testing.expectEqual(.drag_end, end.kind);
    try std.testing.expect(buttons.release(0, p) == null);
}

test "native drop requires a matching GTK drop before selection data can commit" {
    var drag: DragSelection = .{};
    var first: u8 = 0;
    var next: u8 = 0;
    try std.testing.expect(drag.motion(&first));
    try std.testing.expect(!drag.motion(&first));
    drag.leave(&first);
    try std.testing.expect(drag.motion(&next));
    try std.testing.expect(drag.receive(&first) == null);
    try std.testing.expectEqualSlices(bool, &.{true}, drag.receive(&next).?);
    const first_id = drag.id;
    drag.leave(&next);
    try std.testing.expect(drag.commit(&next));
    try std.testing.expectEqual(first_id, drag.id);
    try std.testing.expectEqualSlices(bool, &.{false}, drag.receive(&next).?);
    try std.testing.expect(drag.receive(&next) == null);
    try std.testing.expect(drag.motion(&first));
    drag.leave(&first);
    try std.testing.expect(!drag.commit(&first));
    try std.testing.expect(drag.id != first_id);
    try std.testing.expectEqualSlices(bool, &.{ true, false }, drag.receive(&first).?);
    try std.testing.expect(drag.motion(&first));
    const canceled_id = drag.id;
    drag.leave(&first);
    try std.testing.expect(drag.receive(&first) == null);
    try std.testing.expect(drag.motion(&first));
    try std.testing.expect(canceled_id != drag.id);
    drag.leave(&first);
    try std.testing.expect(drag.receive(&first) == null);
}

test "live drop keeps one file list and rejects paths that could inject another reference" {
    var paths: std.ArrayList(u8) = .empty;
    defer paths.deinit(std.testing.allocator);
    for ([_][]const u8{ "/tmp/あ", "/tmp/x\r\nID: OnClose", "x\x01other", "a\x00b", "/tmp/b" }) |path| {
        try appendDrop(std.testing.allocator, &paths, path);
    }
    try std.testing.expectEqualStrings("/tmp/あ\x01/tmp/b", paths.items);
}

test "GTK logical DPI removes the backing scale once, including across mixed-scale outputs" {
    try std.testing.expectEqual(96, logicalDpi(2, 2));
    try std.testing.expectEqual(192, logicalDpi(2, 1));
    try std.testing.expectEqual(144, logicalDpi(3, 2));
    try std.testing.expectEqual(96, logicalDpi(0, 2));
    try std.testing.expectEqual(96, logicalDpi(2, 0));
}

test "GTK Ctrl+Return and keypad Ctrl+Enter reach the editor before the input method" {
    for ([_]u32{ 0xff0d, 0xff8d }) |symbol| {
        const submit = keyInput(symbol, 0, 4);
        try std.testing.expectEqual(13, submit.vk);
        try std.testing.expect(submit.ctrl);
        try std.testing.expect(!offerToIme(&submit));
        const plain = keyInput(symbol, 0, 0);
        try std.testing.expect(!plain.ctrl);
        try std.testing.expect(offerToIme(&plain));
    }
}

test "GTK tracks modifier sides independently and releases the original key after a layout change" {
    var left: KeyState = .{};
    var right: KeyState = .{};
    const control = left.transition(keyInput(0xffe3, 37, 0), true).?;
    try std.testing.expectEqual(17, control.vk);
    try std.testing.expectEqual(162, control.physical_vk);
    try std.testing.expect(!control.key_up);
    const second = right.transition(keyInput(0xffe4, 105, 4), true).?;
    try std.testing.expectEqual(163, second.physical_vk);
    try std.testing.expectEqual(1, second.repeat);
    const release = left.transition(keyInput(0xffe3, 37, 4), false).?;
    try std.testing.expect(release.key_up);
    try std.testing.expectEqual(162, release.physical_vk);
    try std.testing.expectEqual(2, right.transition(keyInput(0xffe4, 105, 4), true).?.repeat);
    try std.testing.expect(left.transition(keyInput(0xffe3, 37, 0), false) == null);

    const shifted = left.transition(keyInput('@', 11, 1), true).?;
    const unshifted = left.transition(keyInput('2', 11, 0), false).?;
    try std.testing.expectEqual(shifted.vk, unshifted.vk);
    try std.testing.expect(unshifted.key_up);
    try std.testing.expectEqual(160, keyInput(0xffe1, 50, 0).physical_vk);
    try std.testing.expectEqual(161, keyInput(0xffe2, 62, 1).physical_vk);
    try std.testing.expectEqual(165, keyInput(0xfe03, 108, 0).physical_vk);
}

test "GTK IM-owned repeats stay out of the driver after an editor closes until physical release" {
    var pump = Pump{ .gpa = std.testing.allocator, .mode = undefined, .api = undefined, .display = undefined, .screen = undefined, .x11 = false, .layer = null };
    const state = pump.keyState('w', 25);
    const input = keyInput('w', 25, 0);
    state.imePress();
    try std.testing.expect(state.transition(input, true) == null);
    try std.testing.expect(state.transition(input, true) == null);

    var native: u8 = 0;
    const release: Key = .{
        .header = .{ .kind = .key_release, .window = &native, .sent = 0, .time = 123 },
        .state = 0,
        .value = 'w',
        .len = 0,
        .text = null,
        .code = 25,
        .group = 0,
    };
    _ = Pump.observeKey(null, &release, &pump);
    try std.testing.expect(state.transition(input, false) == null);
    try std.testing.expectEqual(1, state.transition(input, true).?.repeat);
    // An editor which opened after the first press cannot take its release.
    state.imePress();
    try std.testing.expect(state.transition(input, false).?.key_up);
}

test "GTK sibling focus ends a drag without releasing a held key until its up or external focus loss" {
    const Trace = struct {
        inputs: [10]t.Input = undefined,
        count: usize = 0,
        idle: *const fn (*Window) callconv(.c) c_int = undefined,

        fn update(ctx: *anyopaque, input: t.Input) !t.Update {
            const trace: *@This() = @ptrCast(@alignCast(ctx));
            trace.inputs[trace.count] = input;
            trace.count += 1;
            return .{};
        }

        fn acknowledge(_: *anyopaque) void {}

        fn addIdle(callback: *const fn (*Window) callconv(.c) c_int, w: *Window) callconv(.c) c_uint {
            const trace: *@This() = @ptrCast(@alignCast(w.pump.mode.desktop.context));
            trace.idle = callback;
            return 1;
        }

        fn remove(_: c_uint) callconv(.c) c_int {
            return 1;
        }
    };
    var trace: Trace = .{};
    var api: Api = undefined;
    api.g_idle_add = Trace.addIdle;
    api.g_source_remove = Trace.remove;
    var slots: [2]?Window = undefined;
    var pump: Pump = .{
        .gpa = std.testing.allocator,
        .mode = .{ .desktop = .{
            .context = &trace,
            .title = "",
            .update = Trace.update,
            .acknowledge = Trace.acknowledge,
            .os_change = undefined,
            .command = undefined,
            .ended = undefined,
            .presented = undefined,
        } },
        .api = &api,
        .display = undefined,
        .screen = undefined,
        .x11 = false,
        .layer = null,
        .slots = &slots,
    };
    slots[0] = .{ .pump = &pump, .id = .{}, .api = &api, .widget = undefined, .selecting = true };
    slots[1] = .{ .pump = &pump, .id = .{ .part = .balloon }, .api = &api, .widget = undefined };
    const shell = &slots[0].?;
    const balloon = &slots[1].?;
    const enter: Event = .{ .focus = .{ .kind = 12, .window = &trace, .sent = 0, .gained = 1 } };
    var leave = enter;
    leave.focus.gained = 0;
    var key: Event = .{ .key = .{
        .header = .{ .kind = .key_press, .window = &trace, .sent = 0, .time = 123 },
        .state = 0,
        .value = 0xffe2,
        .len = 0,
        .text = null,
        .code = 62,
        .group = 0,
    } };

    _ = try shell.event(&enter);
    _ = try shell.event(&key);
    shell.buttons.press(0, .{}, .draggable);
    _ = shell.buttons.move(.{ .x = 10 });
    _ = try shell.event(&leave);
    try pump.flushKeyLoss();
    // No new press can be attributed to the part that just lost focus.
    _ = try shell.event(&key);
    try std.testing.expectEqual(3, trace.count);
    try std.testing.expectEqual(.drag_end, trace.inputs[1].kind);
    try std.testing.expectEqual(.focus_lost, trace.inputs[2].kind);
    try std.testing.expect(trace.inputs[2].pointer_only);
    _ = try balloon.event(&enter);
    _ = try balloon.event(&key);
    key.key.header.kind = .key_release;
    _ = try balloon.event(&key);
    try std.testing.expectEqual(5, trace.count);
    try std.testing.expectEqual(2, trace.inputs[3].repeat);
    try std.testing.expect(trace.inputs[4].key_up);
    try std.testing.expectEqual(161, trace.inputs[4].physical_vk);
    try std.testing.expectEqual(balloon.id, trace.inputs[4].window);

    key.key.header.kind = .key_press;
    _ = try balloon.event(&key);
    _ = try balloon.event(&leave);
    _ = trace.idle(balloon);
    try pump.flushKeyLoss();
    try std.testing.expectEqual(8, trace.count);
    try std.testing.expectEqual(.focus_lost, trace.inputs[7].kind);
    try std.testing.expect(!trace.inputs[7].pointer_only);
    _ = try shell.event(&enter);
    key.key.header.kind = .key_release;
    _ = try shell.event(&key);
    try std.testing.expectEqual(8, trace.count);

    // GTK can retire the old widget during a repaint, before the idle
    // decision. Even an immediate sibling gain cannot inherit that press.
    trace.count = 0;
    key.key.header.kind = .key_press;
    _ = try shell.event(&key);
    pump.updating = true;
    _ = try shell.event(&leave);
    shell.focus(.retired);
    pump.updating = false;
    _ = try balloon.event(&enter);
    try pump.flushKeyLoss();
    try std.testing.expectEqual(2, trace.count);
    try std.testing.expectEqual(.focus_lost, trace.inputs[1].kind);
    try std.testing.expect(!trace.inputs[1].pointer_only);
    try std.testing.expectEqual(shell.id, trace.inputs[1].window);
}

test "GTK focus loss during a repaint cancels held keys even if the window is retired" {
    var pump = Pump{ .gpa = std.testing.allocator, .mode = undefined, .api = undefined, .display = undefined, .screen = undefined, .x11 = true, .layer = null };
    var window = Window{ .pump = &pump, .id = .{ .scope = 3 }, .api = undefined, .widget = undefined };
    pump.focused = &window;
    const held = pump.keyState('w', 25);
    const press = keyInput('w', 25, 0);
    _ = held.transition(press, true);
    _ = held.transition(press, true);
    pump.updating = true;
    window.focus(.retired);
    try std.testing.expectEqual(window.id, pump.pending_key_loss.?);
    try std.testing.expect(held.transition(press, false) == null);
    try std.testing.expectEqual(1, held.transition(press, true).?.repeat);
}

test "GTK X11 repeat release must precede a press of the same hardware key at the same time" {
    var native: u8 = 0;
    const release: Key = .{
        .header = .{ .kind = .key_release, .window = &native, .sent = 0, .time = 123 },
        .state = 0,
        .value = 'a',
        .len = 0,
        .text = null,
        .code = 38,
        .group = 0,
    };
    var next: Event = .{ .key = release };
    next.key.header.kind = .key_press;
    try std.testing.expect(repeatPair(&release, &next));
    next.key.code = 39;
    try std.testing.expect(!repeatPair(&release, &next));
    next.key.code = 38;
    next.key.header.time += 1;
    try std.testing.expect(!repeatPair(&release, &next));
}

test "live keyboard maps GDK navigation, keypad and shortcuts to Windows virtual keys" {
    try std.testing.expectEqual(0x51, virtualKey('q', 24));
    try std.testing.expectEqual(0x26, virtualKey(0xff52, 111));
    try std.testing.expectEqual(0x0d, virtualKey(0xff8d, 104));
    try std.testing.expectEqual(0x70, virtualKey(0xffbe, 67));
    try std.testing.expectEqual(0x31, virtualKey('&', 10));
    try std.testing.expectEqual(0x41, virtualKey('ф', 38));
    try std.testing.expectEqual(188, virtualKey(',', 59));
    try std.testing.expectEqual(188, virtualKey('<', 59));
    try std.testing.expectEqual(96, virtualKey(0xffb0, 90));
}

test "modified punctuation follows the layout rather than the unshifted zoom key" {
    var zoom: Zoom = .{};
    const size: Size = .{ .w = 4, .h = 4 };
    try std.testing.expect(zoomKey('_') == null);
    try std.testing.expectEqual(4, zoom.quarters);
    try std.testing.expectEqual(5, zoom.resize(size, zoomKey('+').?).?.w);
    try std.testing.expectEqual(4, zoom.resize(size, zoomKey('-').?).?.w);
}

test "collisionmode GTK input runs omit painted holes but include faint source pixels" {
    var src: [6]model.Pixel = @splat(.{ .r = 255, .g = 0, .b = 0, .a = 0 });
    src[2].a = 1;
    src[3].a = 255;
    src[4].a = 16;
    var rects: std.ArrayList(Rect) = .empty;
    defer rects.deinit(std.testing.allocator);
    try inputRects(.{ .width = 3, .height = 2, .pixels = &src }, std.testing.allocator, &rects);
    try std.testing.expectEqualSlices(Rect, &.{
        .{ .x = 2, .y = 0, .w = 1, .h = 1 },
        .{ .x = 0, .y = 1, .w = 2, .h = 1 },
    }, rects.items);
}

test "Cairo output premultiplies straight RGBA and shapes in logical pixels without changing the source" {
    var src = [_]model.Pixel{
        .{ .r = 255, .g = 0, .b = 0, .a = 128 },
        .{ .r = 255, .g = 255, .b = 255, .a = 0 },
        .{ .r = 0, .g = 0, .b = 255, .a = 255 },
    };
    const original = src;
    const scaled: View = .{ .image = .{ .width = 3, .height = 1, .pixels = &src }, .size = .{ .w = 6, .h = 1 } };
    var dst: [6]u32 = undefined;
    var rects: std.ArrayList(Rect) = .empty;
    defer rects.deinit(std.testing.allocator);
    try render(scaled, std.testing.allocator, &dst, &rects);
    try std.testing.expectEqualSlices(model.Pixel, &original, &src);
    try std.testing.expectEqualSlices(u32, &.{ 0x80800000, 0x80800000, 0, 0, 0xff0000ff, 0xff0000ff }, &dst);
    try std.testing.expectEqualSlices(Rect, &.{
        .{ .x = 0, .y = 0, .w = 2, .h = 1 },
        .{ .x = 4, .y = 0, .w = 2, .h = 1 },
    }, rects.items);

    // A resize must replace the previous input mask as well as the image.
    var pixels: [4]model.Pixel = @splat(.{ .r = 255, .g = 0, .b = 0, .a = 0 });
    pixels[0].a = 1;
    const view: View = .{ .image = .{ .width = 2, .height = 2, .pixels = &pixels }, .size = .{ .w = 3, .h = 3 } };
    var square: [9]u32 = undefined;
    try render(view, std.testing.allocator, &square, &rects);
    try std.testing.expectEqualSlices(u32, &.{ 0x01010000, 0x01010000, 0, 0x01010000, 0x01010000, 0, 0, 0, 0 }, &square);
    try std.testing.expectEqualSlices(Rect, &.{
        .{ .x = 0, .y = 0, .w = 2, .h = 1 },
        .{ .x = 0, .y = 1, .w = 2, .h = 1 },
    }, rects.items);
}

test "X11 placement clips stale RandR bounds to the root and honors the work area" {
    const stale: Rect = .{ .x = 0, .y = 0, .w = 1280, .h = 1024 };
    const usable = onScreen(stale, 1280, 800);
    try std.testing.expectEqual(Point{ .x = 547, .y = 176 }, usable.place(usable.center(), .{ .w = 187, .h = 448 }));
    try std.testing.expectEqual(Point{ .x = 500, .y = 64 }, usable.place(usable.center(), .{ .w = 281, .h = 672 }));
    const panel: Rect = .{ .x = 1280, .y = 30, .w = 1440, .h = 870 };
    const second = onScreen(panel, 2720, 900);
    try std.testing.expectEqual(Point{ .x = 2439, .y = 30 }, second.place(.{ .x = 2700, .y = 150 }, .{ .w = 281, .h = 672 }));
}

test "zoom keys and natural scrolling agree and reset uses native size" {
    const size: Size = .{ .w = 4, .h = 4 };
    var zoom: Zoom = .{};
    var wheel: f32 = 0;
    try std.testing.expectEqual(5, zoom.resize(size, zoomKey('=').?).?.w);
    try std.testing.expectEqual(4, zoom.resize(size, .{ .steps = detents(&wheel, 1, 1) }).?.w);
    try std.testing.expectEqual(3, zoom.resize(size, zoomKey('-').?).?.w);
    try std.testing.expectEqual(4, zoom.resize(size, zoomKey('0').?).?.w);
    for (0..50) |_| _ = zoom.resize(size, zoomKey('+').?);
    try std.testing.expect(zoom.resize(size, zoomKey('+').?) == null);
    try std.testing.expectEqual(16, zoom.quarters);
    for (0..50) |_| _ = zoom.resize(size, .{ .steps = detents(&wheel, -1, 0) });
    try std.testing.expect(zoom.resize(size, zoomKey('-').?) == null);
    try std.testing.expectEqual(1, zoom.quarters);
}

test "wheel burst takes all valid steps before hitting the bitmap budget" {
    const native: Size = .{ .w = 4096, .h = 4096 };
    var zoom: Zoom = .{};
    var wheel: f32 = 0;
    try std.testing.expectEqual(Size{ .w = 8192, .h = 8192 }, zoom.resize(native, .{ .steps = detents(&wheel, 10.5, 0) }).?);
    try std.testing.expectEqual(8, zoom.quarters);
    try std.testing.expect(zoom.resize(native, .{ .steps = detents(&wheel, 2, 0) }) == null);
    try std.testing.expectEqual(8, zoom.quarters);
    try std.testing.expectEqual(Size{ .w = 7168, .h = 7168 }, zoom.resize(native, .{ .steps = detents(&wheel, -1.5, 0) }).?);
}

test "wheel accumulates touchpad fractions and consumes all whole ticks" {
    const size: Size = .{ .w = 4, .h = 4 };
    var zoom: Zoom = .{};
    var wheel: f32 = 0;
    for ([_]f32{ 0.25, 0.5, 0.5, 1.75, 2.5, -0.5 }, [_]u32{ 0, 0, 0, 0, 1, 0 }, [_]i32{ 4, 4, 5, 7, 5, 4 }) |y, down, expected| {
        _ = zoom.resize(size, .{ .steps = detents(&wheel, y, down) });
        try std.testing.expectEqual(expected, zoom.quarters);
    }
}
