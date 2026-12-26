const std = @import("std");
const lang = @import("i18n.zig");
const model = @import("surface/model.zig");
const t = @import("live_types.zig");
const Bitmap = model.Bitmap;

const gtk = @import("gtk.zig");
const W = gtk.Widget;
const Handle = *anyopaque;
const Popup = @import("menu_linux.zig").Popup;
const Point = extern struct { x: c_int, y: c_int };
const Rect = extern struct {
    x: c_int,
    y: c_int,
    w: c_int,
    h: c_int,

    fn center(self: Rect) Point {
        return .{ .x = self.x + @divFloor(self.w, 2), .y = self.y + @divFloor(self.h, 2) };
    }

    fn onScreen(self: Rect, width: c_int, height: c_int) Rect {
        // RandR can advertise a larger mode than the actual X root.
        const x = @max(0, self.x);
        const y = @max(0, self.y);
        const right = @min(width, self.x + self.w);
        const bottom = @min(height, self.y + self.h);
        if (right <= x or bottom <= y) return .{ .x = 0, .y = 0, .w = width, .h = height };
        return .{ .x = x, .y = y, .w = right - x, .h = bottom - y };
    }

    fn place(self: Rect, anchor: Point, size: Size) Point {
        return self.fit(.{
            .x = anchor.x - @as(i32, @intCast(size.w / 2)),
            .y = anchor.y - @as(i32, @intCast(size.h / 2)),
        }, size);
    }

    fn fit(self: Rect, pos: Point, size: Size) Point {
        const w: c_int = @intCast(size.w);
        const h: c_int = @intCast(size.h);
        // Keep the window inside the work area, or the work area inside
        // the window on any axis too large to fit.
        const right = self.x + self.w - w;
        const bottom = self.y + self.h - h;
        return .{
            .x = std.math.clamp(pos.x, @min(self.x, right), @max(self.x, right)),
            .y = std.math.clamp(pos.y, @min(self.y, bottom), @max(self.y, bottom)),
        };
    }
};

// Keep the logical shell position independent of the native window: the
// latter may be clamped temporarily while a balloon is visible.
const FrameAnchor = struct {
    point: Point,

    fn from(pos: Point, origin: t.Point) FrameAnchor {
        return .{ .point = .{ .x = pos.x -| origin.x, .y = pos.y -| origin.y } };
    }

    fn place(self: FrameAnchor, area: Rect, origin: t.Point, size: Size) Point {
        return area.fit(.{ .x = self.point.x +| origin.x, .y = self.point.y +| origin.y }, size);
    }
};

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
    state: extern struct { kind: c_int, window: Handle, sent: i8, changed: u32, current: u32 },
};

const Strings = [*:null]?[*:0]u8;
const Api = struct {
    gtk_window_new: *const fn (c_int) callconv(.c) *W,
    gtk_window_set_decorated: *const fn (*W, c_int) callconv(.c) void,
    gtk_window_set_titlebar: *const fn (*W, *W) callconv(.c) void,
    gtk_header_bar_new: *const fn () callconv(.c) *W,
    gtk_window_set_resizable: *const fn (*W, c_int) callconv(.c) void,
    gtk_window_set_keep_above: *const fn (*W, c_int) callconv(.c) void,
    gtk_window_deiconify: *const fn (*W) callconv(.c) void,
    gtk_window_resize: *const fn (*W, c_int, c_int) callconv(.c) void,
    gtk_window_move: *const fn (*W, c_int, c_int) callconv(.c) void,
    gtk_window_get_position: *const fn (*W, *c_int, *c_int) callconv(.c) void,
    gtk_window_begin_move_drag: *const fn (*W, c_int, c_int, c_int, u32) callconv(.c) void,
    gtk_widget_set_app_paintable: *const fn (*W, c_int) callconv(.c) void,
    gtk_widget_set_size_request: *const fn (*W, c_int, c_int) callconv(.c) void,
    gtk_widget_set_visual: *const fn (*W, Handle) callconv(.c) void,
    gtk_widget_get_screen: *const fn (*W) callconv(.c) Handle,
    gtk_widget_get_display: *const fn (*W) callconv(.c) Handle,
    gtk_widget_add_events: *const fn (*W, c_int) callconv(.c) void,
    gtk_widget_queue_draw: *const fn (*W) callconv(.c) void,
    g_type_name_from_instance: *const fn (Handle) callconv(.c) [*:0]const u8,
    gdk_screen_get_rgba_visual: *const fn (Handle) callconv(.c) ?Handle,
    gdk_screen_get_width: *const fn (Handle) callconv(.c) c_int,
    gdk_screen_get_height: *const fn (Handle) callconv(.c) c_int,
    gdk_display_get_primary_monitor: *const fn (Handle) callconv(.c) ?Handle,
    gdk_display_get_monitor: *const fn (Handle, c_int) callconv(.c) ?Handle,
    gdk_display_get_monitor_at_window: *const fn (Handle, Handle) callconv(.c) ?Handle,
    gdk_display_get_monitor_at_point: *const fn (Handle, c_int, c_int) callconv(.c) ?Handle,
    gdk_monitor_get_workarea: *const fn (Handle, *Rect) callconv(.c) void,
    gdk_monitor_get_geometry: *const fn (Handle, *Rect) callconv(.c) void,
    gdk_event_get_root_coords: *const fn (*const Event, *f64, *f64) callconv(.c) c_int,
    gdk_event_peek: *const fn () callconv(.c) ?*Event,
    gdk_event_free: *const fn (*Event) callconv(.c) void,
    gdk_cursor_new_from_name: *const fn (Handle, [*:0]const u8) callconv(.c) ?Handle,
    gdk_window_set_cursor: *const fn (Handle, ?Handle) callconv(.c) void,
    gdk_window_input_shape_combine_region: *const fn (Handle, Handle, c_int, c_int) callconv(.c) void,
    gdk_window_shape_combine_region: *const fn (Handle, Handle, c_int, c_int) callconv(.c) void,
    gdk_window_set_opaque_region: *const fn (Handle, ?Handle) callconv(.c) void,
    cairo_image_surface_create: *const fn (c_int, c_int, c_int) callconv(.c) Handle,
    cairo_image_surface_get_data: *const fn (Handle) callconv(.c) [*]u8,
    cairo_surface_status: *const fn (Handle) callconv(.c) c_int,
    cairo_surface_flush: *const fn (Handle) callconv(.c) void,
    cairo_surface_mark_dirty: *const fn (Handle) callconv(.c) void,
    cairo_surface_destroy: *const fn (Handle) callconv(.c) void,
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
    gtk_key_snooper_install: *const fn (*const fn (?*W, *const Key, *Window) callconv(.c) c_int, *Window) callconv(.c) u32,
    gtk_key_snooper_remove: *const fn (u32) callconv(.c) void,
    gtk_drag_dest_set: *const fn (*W, c_int, ?Handle, c_int, c_int) callconv(.c) void,
    gtk_drag_dest_add_uri_targets: *const fn (*W) callconv(.c) void,
    gtk_selection_data_get_uris: *const fn (Handle) callconv(.c) ?Strings,
    g_filename_from_uri: *const fn ([*:0]const u8, *?[*:0]u8, ?Handle) callconv(.c) ?[*:0]u8,
    g_strfreev: *const fn (Strings) callconv(.c) void,
    g_timeout_add: *const fn (u32, *const fn (*Window) callconv(.c) c_int, *Window) callconv(.c) u32,
    g_source_remove: *const fn (u32) callconv(.c) c_int,
};

const Size = struct {
    w: u32,
    h: u32,

    fn zoom(self: Size, quarters: u32) ?Size {
        const w = @max(1, (self.w * quarters + 2) / 4);
        const h = @max(1, (self.h * quarters + 2) / 4);
        if (w > 32768 or h > 32768 or @as(u64, w) * h > 64 * 1024 * 1024) return null;
        return .{ .w = w, .h = h };
    }
};

const Zoom = struct {
    quarters: u32 = 4,
    remainder: f32 = 0,

    fn key(self: *Zoom, code: u32) u32 {
        self.quarters = switch (code) {
            '+', '=', 0xffab, 0xffbd => @min(16, self.quarters + 1),
            '-', 0xffad => @max(1, self.quarters - 1),
            '0', 0xffb0 => 4,
            else => self.quarters,
        };
        return self.quarters;
    }

    fn resize(self: *Zoom, native: Size, previous: u32) ?Size {
        // A burst may cross the allocation limit. Keep every step that
        // fits, and don't issue a resize when already at the limit.
        while (self.quarters != previous) : (self.quarters -= 1) {
            if (native.zoom(self.quarters)) |size| return size;
        }
        return null;
    }

    fn wheel(self: *Zoom, y: f32, direction: u32) u32 {
        const ticks = detents(&self.remainder, y, direction);
        const current: f32 = @floatFromInt(self.quarters);
        self.quarters = @intFromFloat(std.math.clamp(current + ticks, 1, 16));
        return self.quarters;
    }
};

fn detents(remainder: *f32, y: f32, direction: u32) f32 {
    remainder.* += if (direction == 1) -y else y;
    const ticks = @trunc(remainder.*);
    remainder.* -= ticks;
    return ticks;
}

// Use the same centered 16.16 nearest sample for pixels and hit regions.
fn sample(step: u32, coordinate: u32) u32 {
    return (step / 2 + coordinate * step) >> 16;
}

const Run = struct { start: u32, end: u32 };
const Row = struct {
    pixels: []const model.Pixel,
    width: u32,
    step: u32,
    x: u32 = 0,

    fn opaqueAt(self: Row, x: u32) bool {
        return self.pixels[sample(self.step, x)].a != 0;
    }

    fn next(self: *Row) ?Run {
        while (self.x < self.width and !self.opaqueAt(self.x)) self.x += 1;
        if (self.x == self.width) return null;
        const start = self.x;
        self.x += 1;
        while (self.x < self.width and self.opaqueAt(self.x)) self.x += 1;
        return .{ .start = start, .end = self.x };
    }
};

const View = struct {
    image: Bitmap,
    size: Size,

    fn row(self: View, y: u32) Row {
        const source_y = sample((self.image.height << 16) / self.size.h, y);
        const start = source_y * self.image.width;
        return .{
            .pixels = self.image.pixels[start..][0..self.image.width],
            .width = self.size.w,
            .step = (self.image.width << 16) / self.size.w,
        };
    }

    fn coordinate(value: f64, extent: u32, source: u32) i32 {
        const x: i32 = @intFromFloat(@floor(value));
        if (x < 0 or source == extent) return x;
        if (x >= extent) return @intCast(source);
        return @intCast(sample((source << 16) / extent, @intCast(x)));
    }

    fn pixel(self: View, x: f64, y: f64) t.Point {
        return .{
            .x = coordinate(x, self.size.w, self.image.width),
            .y = coordinate(y, self.size.h, self.image.height),
        };
    }

    fn hit(self: View, x: f64, y: f64) bool {
        const p = self.pixel(x, y);
        if (p.x < 0 or p.y < 0 or p.x >= self.image.width or p.y >= self.image.height) return false;
        return self.image.at(@intCast(p.x), @intCast(p.y)).a != 0;
    }

    fn argb(p: model.Pixel) u32 {
        const a: u32 = p.a;
        const r = (p.r * a + 127) / 255;
        const g = (p.g * a + 127) / 255;
        const b = (p.b * a + 127) / 255;
        return (a << 24) | (r << 16) | (g << 8) | b;
    }

    fn render(self: View, gpa: std.mem.Allocator, pixels: []u32, rects: *std.ArrayList(Rect)) !void {
        rects.clearRetainingCapacity();
        for (0..self.size.h) |y| {
            var src = self.row(@intCast(y));
            const dst = pixels[y * self.size.w ..][0..self.size.w];
            var x: usize = 0;
            while (src.next()) |run| {
                @memset(dst[x..run.start], 0);
                for (run.start..run.end) |i| dst[i] = argb(src.pixels[sample(src.step, @intCast(i))]);
                x = run.end;
                try rects.append(gpa, .{ .x = @intCast(run.start), .y = @intCast(y), .w = @intCast(run.end - run.start), .h = 1 });
            }
            @memset(dst[x..], 0);
        }
    }
};

fn diagnosticStream() ?std.Io.File {
    // Probe before GTK can reuse a closed fd 2 for its display connection.
    const stderr = std.Io.File.stderr();
    return if (std.c.fcntl(stderr.handle, std.c.F.GETFD) < 0) null else stderr;
}

fn announce(io: std.Io, stream: ?std.Io.File, mode: []const u8, backend: []const u8, w: i32, h: i32) void {
    const file = stream orelse return;
    var buf: [96]u8 = undefined;
    const status = std.fmt.bufPrint(&buf, "{s}: {s} {d}x{d}\n", .{ mode, backend, w, h }) catch return;
    file.writeStreamingAll(io, status) catch {};
}

const Buttons = struct {
    pending: [5]bool = @splat(false),
    anchor: ?t.Point = null,
    dragging: bool = false,

    fn press(self: *Buttons, button: u8, point: t.Point, draggable: bool, double: bool) void {
        self.pending[button] = !double;
        if (button == 0) {
            self.anchor = if (draggable and !double) point else null;
            self.dragging = false;
        }
    }

    fn move(self: *Buttons, point: t.Point) bool {
        const p = self.anchor orelse return false;
        if (self.dragging or (@abs(point.x - p.x) < 4 and @abs(point.y - p.y) < 4)) return false;
        self.dragging = true;
        return true;
    }

    fn release(self: *Buttons, button: u8, point: t.Point) ?t.Input {
        if (!self.pending[button]) return null;
        self.pending[button] = false;
        if (button == 0) {
            self.anchor = null;
            if (self.dragging) {
                self.dragging = false;
                return .{ .kind = .drag_end, .point = point };
            }
        }
        return .{ .kind = .up, .button = button, .point = point };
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

const Mode = union(enum) { preview: Bitmap, desktop: t.Driver };

const Window = struct {
    gpa: std.mem.Allocator,
    mode: Mode,
    api: *const Api,
    widget: *W,
    display: Handle,
    screen: Handle,
    x11: bool,
    size: Size = .{ .w = 0, .h = 0 },
    surface: ?Handle = null,
    region: ?Handle = null,
    rects: std.ArrayList(Rect) = .empty,
    zoom: Zoom = .{},
    origin: t.Point = .{},
    anchor: ?FrameAnchor = null,
    buttons: Buttons = .{},
    hand: ?Handle = null,
    pointer: bool = false,
    im: ?Handle = null,
    focused: bool = false,
    text_input: bool = false,
    popup: Popup = .{},
    chooser: gtk.Chooser = .{},
    repeats: [256]u32 = @splat(0),
    suppressed: [256]bool = @splat(false),
    done: bool = false,
    failure: ?anyerror = null,

    fn init(gpa: std.mem.Allocator, mode: Mode, title: [*:0]const u8) !Window {
        const api = try gtk.load(Api);
        const widget = api.gtk_window_new(0);
        errdefer gtk.api.gtk_widget_destroy(widget);
        const display = api.gtk_widget_get_display(widget);
        const screen = api.gtk_widget_get_screen(widget);
        const backend = std.mem.span(api.g_type_name_from_instance(display));
        const x11 = std.mem.eql(u8, backend, "GdkX11Display");
        if (!x11 and !std.mem.eql(u8, backend, "GdkWaylandDisplay")) return error.UnsupportedVideoDriver;
        if (api.gdk_screen_get_rgba_visual(screen)) |visual| api.gtk_widget_set_visual(widget, visual);
        gtk.api.gtk_window_set_title(widget, title);
        // GTK 3 otherwise negotiates server decoration on Wayland even for
        // an undecorated role. Request client ownership, then hide it.
        if (!x11) api.gtk_window_set_titlebar(widget, api.gtk_header_bar_new());
        api.gtk_window_set_decorated(widget, 0);
        api.gtk_window_set_resizable(widget, 0);
        api.gtk_widget_set_app_paintable(widget, 1);
        // Motion, button and key transitions, leave/focus and both scroll modes.
        api.gtk_widget_add_events(widget, 0x004 | 0xf00 | 0x6000 | (1 << 21) | (1 << 23));
        return .{ .gpa = gpa, .mode = mode, .api = api, .widget = widget, .display = display, .screen = screen, .x11 = x11 };
    }

    fn deinit(self: *Window) void {
        self.done = true;
        self.chooser.deinit();
        self.popup.deinit();
        if (self.im) |im| {
            self.api.gtk_im_context_set_client_window(im, null);
            gtk.api.g_object_unref(im);
        }
        gtk.api.gtk_widget_destroy(self.widget);
        if (self.hand) |hand| gtk.api.g_object_unref(hand);
        if (self.region) |region| self.api.cairo_region_destroy(region);
        if (self.surface) |surface| self.api.cairo_surface_destroy(surface);
        self.rects.deinit(self.gpa);
    }

    fn fail(self: *Window, err: anyerror) void {
        self.failure = err;
        self.done = true;
    }

    fn monitor(self: *const Window, point: ?Point) !Handle {
        if (point) |p| {
            if (self.api.gdk_display_get_monitor_at_point(self.display, p.x, p.y)) |m| return m;
        } else if (gtk.api.gtk_widget_get_window(self.widget)) |window| {
            if (self.api.gdk_display_get_monitor_at_window(self.display, window)) |m| return m;
        }
        return self.api.gdk_display_get_primary_monitor(self.display) orelse
            self.api.gdk_display_get_monitor(self.display, 0) orelse error.NoMonitor;
    }

    fn bounds(self: *const Window, point: ?Point) !Rect {
        var area: Rect = undefined;
        self.api.gdk_monitor_get_workarea(try self.monitor(point), &area);
        return area.onScreen(self.api.gdk_screen_get_width(self.screen), self.api.gdk_screen_get_height(self.screen));
    }

    fn position(self: *const Window) Point {
        var p: Point = undefined;
        self.api.gtk_window_get_position(self.widget, &p.x, &p.y);
        return p;
    }

    fn move(self: *Window, pos: Point) void {
        self.api.gtk_window_move(self.widget, pos.x, pos.y);
    }

    // The next driver callback can invalidate the entire input frame. Keep
    // only the converted Cairo buffer and the exact nonzero-alpha region.
    fn present(self: *Window, view: View) !void {
        const api = self.api;
        const size = view.size;
        if (!std.meta.eql(size, self.size)) {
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
        try view.render(self.gpa, pixels[0 .. size.w * size.h], &self.rects);
        api.cairo_surface_mark_dirty(surface);
        if (self.region) |old| api.cairo_region_destroy(old);
        self.region = api.cairo_region_create_rectangles(self.rects.items.ptr, @intCast(self.rects.items.len));
        if (api.cairo_region_status(self.region.?) != 0) return error.ImageRegionFailed;
        // Do not wait for draw: an empty X11 bounding region can prevent
        // the next expose entirely, even if the next frame is opaque.
        self.applyShape();
        api.gtk_widget_queue_draw(self.widget);
    }

    fn applyShape(self: *Window) void {
        const native = gtk.api.gtk_widget_get_window(self.widget) orelse return;
        const region = self.region orelse return;
        self.api.gdk_window_set_opaque_region(native, null);
        self.api.gdk_window_input_shape_combine_region(native, region, 0, 0);
        // X11 without a compositor also needs the bounding shape.
        if (self.x11) self.api.gdk_window_shape_combine_region(native, region, 0, 0);
    }

    fn allocated(_: *W, _: *const Rect, self: *Window) callconv(.c) void {
        // GtkWindow can reset its input region on a new size allocation.
        if (!self.done) self.applyShape();
    }

    fn draw(_: *W, cr: Handle, self: *Window) callconv(.c) c_int {
        if (self.done) return 1;
        const api = self.api;
        api.cairo_set_operator(cr, 1); // SOURCE replaces old alpha, including holes.
        api.cairo_set_source_surface(cr, self.surface.?, 0, 0);
        api.cairo_pattern_set_filter(api.cairo_get_source(cr), 3); // NEAREST
        api.cairo_paint(cr);
        return 1;
    }

    fn resizePreview(self: *Window, previous: u32) !void {
        const image = self.mode.preview;
        const native: Size = .{ .w = image.width, .h = image.height };
        const size = self.zoom.resize(native, previous) orelse return;
        if (self.x11) {
            const p = self.position();
            const old: Rect = .{ .x = p.x, .y = p.y, .w = @intCast(self.size.w), .h = @intCast(self.size.h) };
            self.move((try self.bounds(null)).place(old.center(), size));
        }
        try self.present(.{ .image = image, .size = size });
    }

    fn placeFrame(self: *Window, size: Size, origin: t.Point, reset: bool) !void {
        defer self.origin = origin;
        if (!self.x11) return;
        if (reset) self.anchor = null;
        if (self.anchor != null and std.meta.eql(self.size, size) and std.meta.eql(self.origin, origin)) return;
        const area = try self.bounds(null);
        if (self.anchor == null) self.anchor = FrameAnchor.from(area.place(area.center(), size), origin);
        const pos = self.anchor.?.place(area, origin, size);
        if (self.buttons.anchor) |*a| {
            const old = self.position();
            a.x += old.x - pos.x;
            a.y += old.y - pos.y;
        }
        self.move(pos);
    }

    fn send(self: *Window, input: t.Input) !void {
        if (self.done or self.mode != .desktop) return;
        const update = try self.mode.desktop.send(input);
        self.done = update.done;
        if (self.done) return;
        if (input.kind == .down or input.kind == .double_click)
            self.buttons.press(input.button, input.point, update.draggable, input.kind == .double_click);
        if (update.frame) |frame| {
            const size: Size = .{ .w = frame.bitmap.width, .h = frame.bitmap.height };
            try self.placeFrame(size, frame.origin, update.reset_position);
            try self.present(.{ .image = frame.bitmap, .size = size });
        } else if (update.reset_position) try self.placeFrame(self.size, self.origin, true);
        if (update.topmost) |top| self.api.gtk_window_set_keep_above(self.widget, @intFromBool(top));
        if (update.activate) {
            self.api.gtk_window_deiconify(self.widget);
            gtk.api.gtk_window_present(self.widget);
        }
        if (update.text_input != self.text_input) {
            self.text_input = update.text_input;
            if (self.im) |im| {
                if (!self.text_input) self.api.gtk_im_context_reset(im);
                if (self.focused) self.imFocus(self.text_input);
            }
        }
        const hover = input.kind == .move or input.kind == .leave or input.kind == .focus_lost;
        if ((hover or update.pointer) and update.pointer != self.pointer) {
            if (self.hand == null) self.hand = self.api.gdk_cursor_new_from_name(self.display, "pointer");
            self.api.gdk_window_set_cursor(gtk.api.gtk_widget_get_window(self.widget).?, if (update.pointer) self.hand else null);
            self.pointer = update.pointer;
        }
        if (update.popup) |model_popup| {
            self.buttons = .{};
            // A script can request a popup in the very first snapshot.
            if (gtk.api.gtk_widget_get_window(self.widget) == null) gtk.api.gtk_widget_show(self.widget);
            try self.popup.show(self.gpa, self.widget, model_popup);
        }
    }

    fn selected(self: *Window) !void {
        const cmd = self.popup.take() orelse return;
        if (self.mode.desktop.stopping()) return;
        if (cmd.kind == .install) {
            self.chooser.show(self.widget, .archive) catch std.debug.print("{s}\n", .{lang.text(.archive_help)});
        } else try self.mode.desktop.choose(cmd);
    }

    fn tick(self: *Window) !void {
        // A menu activation and the timeout may run in one GLib iteration.
        // Dispatch the retained control before refreshing the scene.
        try self.selected();
        if (self.chooser.take(self.gpa) catch blk: {
            std.debug.print("{s}\n", .{lang.text(.archive_help)});
            break :blk null;
        }) |paths| {
            defer self.gpa.free(paths);
            try self.send(.{ .kind = .drop, .text = paths });
            if (self.done) return;
        }
        var area: Rect = undefined;
        self.api.gdk_monitor_get_geometry(try self.monitor(null), &area);
        var input: t.Input = .{ .kind = .tick, .screen = .{ .x = area.w, .y = area.h } };
        if (self.x11 and self.surface != null) {
            const p = self.position();
            input.offscreen = p.x + @as(i32, @intCast(self.size.w)) <= area.x or
                p.y + @as(i32, @intCast(self.size.h)) <= area.y or
                p.x >= area.x + area.w or p.y >= area.y + area.h;
        }
        try self.send(input);
    }

    fn timeout(self: *Window) callconv(.c) c_int {
        if (!self.done) self.tick() catch |err| self.fail(err);
        return 1; // removed by run(), including error exits
    }

    fn imFocus(self: *Window, active: bool) void {
        const im = self.im orelse return;
        if (active) self.api.gtk_im_context_focus_in(im) else self.api.gtk_im_context_focus_out(im);
    }

    fn commitText(_: Handle, text: [*:0]const u8, self: *Window) callconv(.c) void {
        if (self.done or !self.text_input or self.popup.visible()) return;
        self.send(.{ .kind = .text, .text = std.mem.span(text) }) catch |err| self.fail(err);
    }

    // A popup owns a key *through release*, even when activation or Escape
    // destroys its grab before the key stops repeating. Observe GTK's grab
    // target before dispatch, without consuming any of the widget's events.
    fn observeKey(target: ?*W, key: *const Key, self: *Window) callconv(.c) c_int {
        const vk = virtualKey(key.value, key.code);
        if (key.header.kind == .key_release) {
            self.suppressed[vk] = false;
            self.repeats[vk] = 0;
        } else if (self.popup.visible() or (target != null and target != self.widget)) {
            self.suppressed[vk] = true;
        }
        return 0;
    }

    fn keyboard(self: *Window, key: *const Key) !void {
        const pressed = key.header.kind == .key_press;
        if (self.mode == .preview) {
            if (!pressed) return;
            if (key.value == 0xff1b) {
                self.done = true;
                return;
            }
            const previous = self.zoom.quarters;
            _ = self.zoom.key(key.value);
            return self.resizePreview(previous);
        }
        const vk = virtualKey(key.value, key.code);
        if (self.suppressed[vk]) return;
        const ctrl = key.state & 4 != 0;
        if (self.text_input and !(ctrl and vk == 188)) {
            if (self.api.gtk_im_context_filter_keypress(self.im.?, key) != 0) return;
        }
        if (!pressed or vk == 0) return;
        self.repeats[vk] +|= 1;
        try self.send(.{
            .kind = .key,
            .vk = vk,
            .key = @import("interaction.zig").keyName(vk),
            .repeat = self.repeats[vk],
            .ctrl = ctrl,
            .shift = key.state & 1 != 0,
            .alt = key.state & 8 != 0,
        });
    }

    fn scroll(self: *Window, e: *const Scroll) !void {
        const y: f32 = switch (e.direction) {
            0, 1 => 1, // up, down
            4 => @floatCast(-e.dy), // smooth scrolling is positive down
            else => return,
        };
        const down = @intFromBool(e.direction == 1);
        if (self.mode == .preview) {
            const previous = self.zoom.quarters;
            _ = self.zoom.wheel(y, down);
            return self.resizePreview(previous);
        }
        const steps = detents(&self.zoom.remainder, y, down);
        if (steps != 0) try self.send(.{ .kind = .wheel, .point = local(e.x, e.y), .wheel = @intFromFloat(steps) });
    }

    fn local(x: f64, y: f64) t.Point {
        return .{ .x = @intFromFloat(@floor(x)), .y = @intFromFloat(@floor(y)) };
    }

    fn motion(self: *Window, e: *const Event) !void {
        const point = local(e.mouse.x, e.mouse.y);
        const start = self.buttons.move(point);
        if (!self.buttons.dragging) return self.send(.{ .kind = .move, .point = point });
        if (start) {
            try self.send(.{ .kind = .drag_start, .point = self.buttons.anchor.? });
            if (self.done) return;
        }
        var x: f64 = undefined;
        var y: f64 = undefined;
        if (self.api.gdk_event_get_root_coords(e, &x, &y) == 0) return;
        const root: Point = .{ .x = @intFromFloat(@floor(x)), .y = @intFromFloat(@floor(y)) };
        if (!self.x11) {
            // On Wayland only the compositor can move a toplevel. GDK owns
            // the implicit grab serial from the original button press.
            if (start) self.api.gtk_window_begin_move_drag(self.widget, 1, root.x, root.y, e.mouse.header.time);
            return;
        }
        // X11 also works without a window manager (e.g. on Xvfb).
        const area = try self.bounds(root);
        const a = self.buttons.anchor.?;
        const pos = area.fit(.{ .x = root.x - a.x, .y = root.y - a.y }, self.size);
        self.move(pos);
        self.anchor = FrameAnchor.from(pos, self.origin);
    }

    fn button(self: *Window, e: *const Mouse) !void {
        const b: u8 = switch (e.button) {
            1 => 0,
            3 => 1,
            2 => 2,
            8, 9 => @intCast(e.button - 5),
            else => return,
        };
        const point = local(e.x, e.y);
        if (e.header.kind == .button_release) {
            if (self.buttons.release(b, point)) |input| try self.send(input);
            return;
        }
        if (self.mode == .preview) {
            const view: View = .{ .image = self.mode.preview, .size = self.size };
            if (b == 0 and view.hit(e.x, e.y)) self.buttons.press(b, point, true, false);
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
        try self.send(.{ .kind = if (e.header.kind == .double_press) .double_click else .down, .button = b, .point = point });
    }

    fn cancelDrag(self: *Window) !void {
        const dragging = self.buttons.dragging;
        const anchor = self.buttons.anchor;
        self.buttons = .{};
        if (dragging) try self.send(.{ .kind = .drag_end, .point = anchor.? });
    }

    fn event(self: *Window, e: *const Event) !bool {
        switch (e.kind) {
            .delete => { // the resident decides when to exit
                if (self.mode == .preview) self.done = true else try self.send(.{ .kind = .close });
                return true;
            },
            .focus => {
                self.focused = e.focus.gained != 0;
                if (self.text_input) self.imFocus(self.focused);
                if (!self.focused) {
                    self.repeats = @splat(0);
                    try self.cancelDrag();
                    try self.send(.{ .kind = .focus_lost });
                }
                return false;
            },
            .window_state => { // GDK_WINDOW_STATE_ICONIFIED
                if (e.state.changed & 2 != 0)
                    try self.send(.{ .kind = if (e.state.current & 2 != 0) .minimize else .restore });
                return false;
            },
            .grab_broken => {
                try self.cancelDrag();
                return false;
            },
            else => {},
        }
        if (self.popup.visible()) return false;
        switch (e.kind) {
            .motion => try self.motion(e),
            .button_press, .double_press, .button_release => try self.button(&e.mouse),
            .key_press, .key_release => try self.keyboard(&e.key),
            .leave => {
                if (!self.x11 and self.buttons.dragging) try self.cancelDrag();
                try self.send(.{ .kind = .leave });
            },
            .scroll => try self.scroll(&e.scroll),
            else => return false,
        }
        return true;
    }

    fn onEvent(_: *W, e: *const Event, self: *Window) callconv(.c) c_int {
        if (self.done) return @intFromBool(e.kind == .delete);
        const handled = self.event(e) catch |err| {
            self.fail(err);
            return 1;
        };
        return @intFromBool(handled);
    }

    fn drop(self: *Window, selection: Handle, point: t.Point) !void {
        const uris = self.api.gtk_selection_data_get_uris(selection) orelse return;
        defer self.api.g_strfreev(uris);
        var paths: std.ArrayList(u8) = .empty;
        defer paths.deinit(self.gpa);
        var i: usize = 0;
        while (uris[i]) |uri| : (i += 1) {
            var host: ?[*:0]u8 = null;
            defer if (host) |h| gtk.api.g_free(h);
            const path = self.api.g_filename_from_uri(uri, &host, null) orelse continue;
            defer gtk.api.g_free(path);
            if (host) |h| if (h[0] != 0 and !std.ascii.eqlIgnoreCase(std.mem.span(h), "localhost")) continue;
            try appendDrop(self.gpa, &paths, std.mem.span(path));
        }
        if (paths.items.len != 0) try self.send(.{ .kind = .drop, .point = point, .text = paths.items });
    }

    fn received(_: *W, _: Handle, x: c_int, y: c_int, selection: Handle, _: u32, _: u32, self: *Window) callconv(.c) void {
        if (self.done or self.popup.visible()) return;
        self.drop(selection, .{ .x = x, .y = y }) catch |err| self.fail(err);
    }

    fn run(self: *Window, io: std.Io, diagnostics: ?std.Io.File) !void {
        switch (self.mode) {
            .preview => |image| {
                const size: Size = .{ .w = image.width, .h = image.height };
                try self.placeFrame(size, .{}, false);
                try self.present(.{ .image = image, .size = size });
            },
            .desktop => {
                try self.tick();
                if (self.done) return;
                if (self.surface == null) return error.MissingInitialFrame;
                self.im = self.api.gtk_im_multicontext_new();
                self.api.gtk_im_context_set_use_preedit(self.im.?, 0);
                gtk.connect(self.im.?, "commit", commitText, self);
                self.api.gtk_drag_dest_set(self.widget, 1 | 4, null, 0, 2); // motion + drop, copy only
                self.api.gtk_drag_dest_add_uri_targets(self.widget);
                gtk.connect(self.widget, "drag-data-received", received, self);
            },
        }
        gtk.connect(self.widget, "draw", draw, self);
        gtk.connect(self.widget, "size-allocate", allocated, self);
        gtk.connect(self.widget, "event", onEvent, self);
        gtk.api.gtk_widget_show(self.widget);
        self.applyShape();
        if (self.im) |im| self.api.gtk_im_context_set_client_window(im, gtk.api.gtk_widget_get_window(self.widget));
        const desktop = self.mode == .desktop;
        const observer = if (desktop) self.api.gtk_key_snooper_install(observeKey, self) else 0;
        defer if (desktop) self.api.gtk_key_snooper_remove(observer);
        const timer = if (desktop) self.api.g_timeout_add(20, timeout, self) else 0;
        defer if (desktop) {
            _ = self.api.g_source_remove(timer);
        };
        announce(io, diagnostics, @tagName(self.mode), if (self.x11) "x11" else "wayland", @intCast(self.size.w), @intCast(self.size.h));
        if (desktop) self.mode.desktop.presented.set(io);
        while (!self.done) {
            _ = gtk.api.g_main_context_iteration(null, 1);
            if (desktop and !self.done) try self.selected();
        }
        if (self.failure) |err| return err;
    }
};

pub fn show(io: std.Io, allocator: std.mem.Allocator, image: Bitmap) !void {
    const diagnostics = diagnosticStream();
    var window = try Window.init(allocator, .{ .preview = image }, lang.text(.surface_title));
    defer window.deinit();
    try window.run(io, diagnostics);
}

pub fn live(io: std.Io, gpa: std.mem.Allocator, driver: t.Driver) !void {
    const diagnostics = diagnosticStream();
    const title = try gpa.dupeSentinel(u8, driver.title, 0);
    defer gpa.free(title);
    var window = try Window.init(gpa, .{ .desktop = driver }, title);
    defer window.deinit();
    try window.run(io, diagnostics);
}

extern "c" fn getenv(name: [*:0]const u8) ?[*:0]const u8;

pub fn alert(message: []const u8) void {
    if (@import("builtin").is_test) return;
    const display = getenv("DISPLAY") orelse "";
    const wayland = getenv("WAYLAND_DISPLAY") orelse "";
    if (display[0] == 0 and wayland[0] == 0) return;
    const api = gtk.load(struct {
        gtk_message_dialog_new: *const fn (?*W, c_int, c_int, c_int, [*:0]const u8, ...) callconv(.c) *W,
        gtk_dialog_run: *const fn (*W) callconv(.c) c_int,
    }) catch return;
    const text = std.heap.c_allocator.dupeSentinel(u8, message, 0) catch return;
    defer std.heap.c_allocator.free(text);
    const dialog = api.gtk_message_dialog_new(gtk.parent, 1, 3, 2, "%s", text.ptr); // modal, error, Close
    defer gtk.closeWindow(dialog);
    gtk.api.gtk_window_set_title(dialog, "YASSP");
    _ = api.gtk_dialog_run(dialog);
}

test "live bitmap coordinates follow the blitter and preserve captured motion outside the window" {
    var pixels: [4]model.Pixel = @splat(.{ .r = 0, .g = 0, .b = 0, .a = 0 });
    const view: View = .{ .image = .{ .width = 2, .height = 2, .pixels = &pixels }, .size = .{ .w = 3, .h = 3 } };
    try std.testing.expectEqual(t.Point{ .x = 0, .y = 1 }, view.pixel(1.9, 2.0));
    try std.testing.expectEqual(t.Point{ .x = -1, .y = 2 }, view.pixel(-0.1, 3.0));
    pixels[0].a = 1;
    try std.testing.expect(view.hit(1, 1));
    pixels[0].a = 0;
    try std.testing.expect(!view.hit(1, 1));
}

test "live shell recovers its original position when a clamped balloon closes" {
    const area: Rect = .{ .x = 0, .y = 30, .w = 1024, .h = 738 };
    const balloon = t.Point{ .x = -130, .y = -50 };
    const open: Size = .{ .w = 330, .h = 350 };
    const closed: Size = .{ .w = 200, .h = 300 };
    var anchor = FrameAnchor.from(.{ .x = 100, .y = 50 }, .{});
    try std.testing.expectEqual(Point{ .x = 0, .y = 30 }, anchor.place(area, balloon, open));
    try std.testing.expectEqual(Point{ .x = 100, .y = 50 }, anchor.place(area, .{}, closed));
    // Only a real drag with the balloon still visible changes the shell anchor.
    anchor = FrameAnchor.from(.{ .x = 170, .y = 150 }, balloon);
    try std.testing.expectEqual(Point{ .x = 300, .y = 200 }, anchor.place(area, .{}, closed));
    try std.testing.expectEqual(Point{ .x = 170, .y = 150 }, anchor.place(area, balloon, open));
}

test "live input preserves clicks but suppresses the up after a double click or a real drag" {
    var buttons: Buttons = .{};
    const p = t.Point{ .x = 20, .y = 30 };
    buttons.press(0, p, true, false);
    try std.testing.expect(!buttons.move(.{ .x = 22, .y = 29 }));
    const click = buttons.release(0, p) orelse return error.MissingClick;
    try std.testing.expectEqual(.up, click.kind);
    buttons.press(0, p, false, true);
    try std.testing.expect(buttons.release(0, p) == null);
    buttons.press(0, p, false, false);
    try std.testing.expect(!buttons.move(.{ .x = 30, .y = 30 }));
    const non_draggable = buttons.release(0, p) orelse return error.MissingClick;
    try std.testing.expectEqual(.up, non_draggable.kind);
    buttons.press(0, p, true, false);
    try std.testing.expect(buttons.move(.{ .x = 20, .y = 25 }));
    try std.testing.expect(!buttons.move(.{ .x = 10, .y = 25 }));
    buttons.press(1, p, false, false);
    const right = buttons.release(1, p) orelse return error.MissingClick;
    try std.testing.expectEqual(.up, right.kind);
    const end = buttons.release(0, p) orelse return error.MissingDragEnd;
    try std.testing.expectEqual(.drag_end, end.kind);
    try std.testing.expect(buttons.release(0, p) == null);
}

test "live drop keeps one file list and rejects paths that could inject another reference" {
    var paths: std.ArrayList(u8) = .empty;
    defer paths.deinit(std.testing.allocator);
    for ([_][]const u8{ "/tmp/あ", "/tmp/x\r\nID: OnClose", "x\x01other", "a\x00b", "/tmp/b" }) |path| {
        try appendDrop(std.testing.allocator, &paths, path);
    }
    try std.testing.expectEqualStrings("/tmp/あ\x01/tmp/b", paths.items);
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
    try std.testing.expectEqual(4, zoom.key('_'));
    try std.testing.expectEqual(5, zoom.key('+'));
    try std.testing.expectEqual(4, zoom.key('-'));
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
    try scaled.render(std.testing.allocator, &dst, &rects);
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
    try view.render(std.testing.allocator, &square, &rects);
    try std.testing.expectEqualSlices(u32, &.{ 0x01010000, 0x01010000, 0, 0x01010000, 0x01010000, 0, 0, 0, 0 }, &square);
    try std.testing.expectEqualSlices(Rect, &.{
        .{ .x = 0, .y = 0, .w = 2, .h = 1 },
        .{ .x = 0, .y = 1, .w = 2, .h = 1 },
    }, rects.items);
}

test "X11 placement clips stale RandR bounds to the root and honors the work area" {
    const stale: Rect = .{ .x = 0, .y = 0, .w = 1280, .h = 1024 };
    const usable = stale.onScreen(1280, 800);
    try std.testing.expectEqual(Point{ .x = 547, .y = 176 }, usable.place(usable.center(), .{ .w = 187, .h = 448 }));
    try std.testing.expectEqual(Point{ .x = 500, .y = 64 }, usable.place(usable.center(), .{ .w = 281, .h = 672 }));
    const panel: Rect = .{ .x = 1280, .y = 30, .w = 1440, .h = 870 };
    const second = panel.onScreen(2720, 900);
    try std.testing.expectEqual(Point{ .x = 2439, .y = 30 }, second.place(.{ .x = 2700, .y = 150 }, .{ .w = 281, .h = 672 }));
}

test "X11 zoom retains a dragged center across odd and even sizes" {
    const area: Rect = .{ .x = 0, .y = 0, .w = 1280, .h = 800 };
    const original: Rect = .{ .x = 311, .y = 149, .w = 187, .h = 448 };
    const zoomed = area.place(original.center(), .{ .w = 234, .h = 560 });
    try std.testing.expectEqual(Point{ .x = 287, .y = 93 }, zoomed);
    const enlarged: Rect = .{ .x = zoomed.x, .y = zoomed.y, .w = 234, .h = 560 };
    try std.testing.expectEqual(Point{ .x = 311, .y = 149 }, area.place(enlarged.center(), .{ .w = 187, .h = 448 }));
    try std.testing.expectEqual(Point{ .x = 311, .y = 352 }, area.place(.{ .x = 404, .y = 800 }, .{ .w = 187, .h = 448 }));
}

test "zoom preserves tiny surfaces and refuses impractically large buffers" {
    const native: Size = .{ .w = 1, .h = 7 };
    try std.testing.expectEqual(Size{ .w = 1, .h = 2 }, native.zoom(1).?);
    try std.testing.expectEqual(Size{ .w = 1, .h = 9 }, native.zoom(5).?);
    const wide: Size = .{ .w = 32000, .h = 64 };
    const large: Size = .{ .w = 8192, .h = 8192 };
    try std.testing.expect(wide.zoom(5) == null);
    try std.testing.expect(large.zoom(5) == null);
    try std.testing.expectEqual(large, large.zoom(4).?);
}

test "zoom keys and natural scrolling agree and reset uses native size" {
    var zoom: Zoom = .{};
    try std.testing.expectEqual(5, zoom.key('='));
    try std.testing.expectEqual(4, zoom.wheel(1, 1));
    try std.testing.expectEqual(3, zoom.key('-'));
    try std.testing.expectEqual(4, zoom.key('0'));
    for (0..50) |_| _ = zoom.key('+');
    try std.testing.expectEqual(16, zoom.key('+'));
    for (0..50) |_| _ = zoom.wheel(-1, 0);
    try std.testing.expectEqual(1, zoom.key('-'));
}

test "wheel burst takes all valid steps before hitting the bitmap budget" {
    const native: Size = .{ .w = 4096, .h = 4096 };
    var zoom: Zoom = .{};
    _ = zoom.wheel(10.5, 0);
    try std.testing.expectEqual(Size{ .w = 8192, .h = 8192 }, zoom.resize(native, 4).?);
    try std.testing.expectEqual(8, zoom.quarters);
    _ = zoom.wheel(2, 0);
    try std.testing.expect(zoom.resize(native, 8) == null);
    try std.testing.expectEqual(8, zoom.quarters);
    _ = zoom.wheel(-1.5, 0);
    try std.testing.expectEqual(Size{ .w = 7168, .h = 7168 }, zoom.resize(native, 8).?);
}

test "wheel accumulates touchpad fractions and consumes all whole ticks" {
    var zoom: Zoom = .{};
    try std.testing.expectEqual(4, zoom.wheel(0.25, 0));
    try std.testing.expectEqual(4, zoom.wheel(0.5, 0));
    try std.testing.expectEqual(5, zoom.wheel(0.5, 0));
    try std.testing.expectEqual(7, zoom.wheel(1.75, 0));
    try std.testing.expectEqual(5, zoom.wheel(2.5, 1));
    try std.testing.expectEqual(4, zoom.wheel(-0.5, 0));
}

test "zoomed input excludes transparent holes and includes faint pixels at both edges" {
    var pixels: [6]model.Pixel = @splat(.{ .r = 255, .g = 0, .b = 0, .a = 0 });
    pixels[0].a = 1;
    pixels[2].a = 255;
    pixels[4].a = 128;
    const view: View = .{ .image = .{ .width = 3, .height = 2, .pixels = &pixels }, .size = .{ .w = 6, .h = 4 } };
    try std.testing.expect(!view.hit(-1, 0));
    try std.testing.expect(!view.hit(6, 0));
    try std.testing.expect(!view.hit(0, 4));
    var row = view.row(1);
    try std.testing.expectEqual(Run{ .start = 0, .end = 2 }, row.next().?);
    try std.testing.expectEqual(Run{ .start = 4, .end = 6 }, row.next().?);
    try std.testing.expect(row.next() == null);
    var bottom = view.row(3);
    try std.testing.expectEqual(Run{ .start = 2, .end = 4 }, bottom.next().?);
    try std.testing.expect(bottom.next() == null);
}
