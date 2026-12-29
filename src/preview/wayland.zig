//! Optional GTK 3 layer-shell ABI. A compositor without on-demand keyboard
//! focus uses ordinary xdg toplevels and GDK subsurfaces instead.
const std = @import("std");
const gtk = @import("../platform/gtk.zig");
const W = gtk.Widget;
const t = @import("../live_types.zig");
const Rect = @import("common.zig").Rect;
const Layer = @This();
const Edge = enum(c_int) { left = 0, right = 1, top = 2, bottom = 3 };

// GTK keeps the library's registered types and callbacks for process life.
var library: ?std.DynLib = null;
var table: ?Layer = null;
const Commit = *const fn (*W) callconv(.c) void;
var tryCommit: ?Commit = null;

gtk_layer_get_protocol_version: *const fn () callconv(.c) c_uint,
gtk_layer_init_for_window: *const fn (*W) callconv(.c) void,
gtk_layer_set_namespace: *const fn (*W, [*:0]const u8) callconv(.c) void,
gtk_layer_set_keyboard_mode: *const fn (*W, c_int) callconv(.c) void,
gtk_layer_set_layer: *const fn (*W, c_int) callconv(.c) void,
gtk_layer_set_exclusive_zone: *const fn (*W, c_int) callconv(.c) void,
gtk_layer_set_anchor: *const fn (*W, Edge, c_int) callconv(.c) void,
gtk_layer_set_monitor: *const fn (*W, *anyopaque) callconv(.c) void,
gtk_layer_set_margin: *const fn (*W, Edge, c_int) callconv(.c) void,

pub fn load() ?*const Layer {
    if (library == null) {
        library = std.DynLib.open("libgtk-layer-shell.so.0") catch return null;
        var api: Layer = undefined;
        inline for (comptime std.meta.fieldNames(Layer)) |name| {
            @field(api, name) = library.?.lookup(@FieldType(Layer, name), name) orelse return null;
        }
        // Version zero means unsupported; versions before four only offer
        // exclusive keyboard capture, which would steal input from other apps.
        if (api.gtk_layer_get_protocol_version() < 4) return null;
        tryCommit = library.?.lookup(Commit, "gtk_layer_try_force_commit");
        table = api;
    }
    return if (table) |*api| api else null;
}

pub fn configure(self: *const Layer, widget: *W, title: [*:0]const u8) void {
    self.gtk_layer_init_for_window(widget);
    self.gtk_layer_set_namespace(widget, title);
    self.passive(widget);
    self.gtk_layer_set_anchor(widget, .left, 1);
    self.gtk_layer_set_anchor(widget, .bottom, 1);
    // GDK Wayland normally only knows the whole output. Let the compositor
    // subtract exclusive panels from the anchor instead of covering them.
    self.gtk_layer_set_exclusive_zone(widget, 0);
}

// KWin can activate an interactive layer on map, or when keyboard input
// becomes available on a TOP surface. Separate both from click eligibility.
pub fn passive(self: *const Layer, widget: *W) void {
    self.gtk_layer_set_keyboard_mode(widget, 0); // NONE; pointer input still works
    self.topmost(widget, false);
}

pub fn enableClicks(self: *const Layer, widget: *W) bool {
    self.gtk_layer_set_keyboard_mode(widget, 2); // ON_DEMAND
    // Since 0.9 this also works when an occluded surface gets no frame
    // callbacks. Older versions commit the invalidation on the next paint.
    const commit = tryCommit orelse return false;
    commit(widget);
    return true;
}

pub fn topmost(self: *const Layer, widget: *W, enabled: bool) void {
    self.gtk_layer_set_layer(widget, if (enabled) 2 else 1); // TOP / BOTTOM
}

pub const Placement = struct {
    monitor: *anyopaque,
    margin: t.Point,
    reference: @FieldType(t.Frame, "reference"),
};

pub fn place(self: *const Layer, widget: *W, pos: Placement) void {
    const bottom = pos.reference == .bottom;
    self.gtk_layer_set_monitor(widget, pos.monitor);
    self.gtk_layer_set_exclusive_zone(widget, if (pos.reference == .output) -1 else 0);
    self.gtk_layer_set_anchor(widget, .bottom, @intFromBool(bottom));
    self.gtk_layer_set_anchor(widget, .top, @intFromBool(!bottom));
    self.gtk_layer_set_margin(widget, .left, pos.margin.x);
    self.gtk_layer_set_margin(widget, if (bottom) .bottom else .top, pos.margin.y);
}

// GDK 3 on Wayland exposes output dimensions, not the compositor's usable
// rectangle. A layer stretched between opposite edges is configured to the
// usable extent. Measure each axis with a transparent, input-empty 1px strip
// instead of allocating an output-sized buffer or guessing panel heights.
pub const WorkArea = struct {
    monitor: *anyopaque,
    horizontal: *W,
    vertical: *W,
    bounds: Rect = .{ .x = 0, .y = 0, .w = 0, .h = 0 },
    origin_known: bool = false,

    fn keepUntilRemoval(_: *W, _: *anyopaque, _: ?*anyopaque) callconv(.c) c_int {
        // The display may close a layer while announcing monitor removal.
        // The next monitor reconciliation owns both strips' destruction.
        return 1;
    }

    fn strip(layer: *const Layer, api: anytype, screen: *anyopaque, monitor: *anyopaque, edge: Edge) *W {
        const widget = api.gtk_window_new(0);
        if (api.gdk_screen_get_rgba_visual(screen)) |visual| api.gtk_widget_set_visual(widget, visual);
        api.gtk_widget_set_opacity(widget, 0);
        api.gtk_window_set_focus_on_map(widget, 0);
        api.gtk_window_set_accept_focus(widget, 0);
        api.gtk_widget_set_size_request(widget, 1, 1);
        api.gtk_window_resize(widget, 1, 1);
        const empty = api.cairo_region_create();
        defer api.cairo_region_destroy(empty);
        api.gtk_widget_input_shape_combine_region(widget, empty);
        layer.gtk_layer_init_for_window(widget);
        layer.gtk_layer_set_namespace(widget, "yassp-workarea");
        layer.gtk_layer_set_monitor(widget, monitor);
        layer.gtk_layer_set_layer(widget, 1);
        layer.gtk_layer_set_anchor(widget, .left, 1);
        layer.gtk_layer_set_anchor(widget, .top, 1);
        layer.gtk_layer_set_anchor(widget, edge, 1);
        gtk.connect(widget, "delete-event", keepUntilRemoval, null);
        gtk.api.gtk_widget_show(widget);
        return widget;
    }

    pub fn init(layer: *const Layer, api: anytype, screen: *anyopaque, monitor: *anyopaque) WorkArea {
        return .{
            .monitor = monitor,
            .horizontal = strip(layer, api, screen, monitor, .right),
            .vertical = strip(layer, api, screen, monitor, .bottom),
        };
    }

    pub fn refresh(self: *WorkArea, api: anytype) bool {
        var area: Rect = undefined;
        api.gdk_monitor_get_workarea(self.monitor, &area);
        const width = api.gtk_widget_get_allocated_width(self.horizontal);
        const height = api.gtk_widget_get_allocated_height(self.vertical);
        return self.measure(area, width, height);
    }

    pub fn measure(self: *WorkArea, reported: Rect, width: c_int, height: c_int) bool {
        var area = reported;
        // Before the first configure, GTK reports the 1px size request.
        // A reduced extent doesn't say which edge owns an exclusive panel.
        self.origin_known = width == area.w and height == area.h and width > 1 and height > 1;
        if (width > 1) area.w = @min(area.w, width);
        if (height > 1) area.h = @min(area.h, height);
        if (std.meta.eql(self.bounds, area)) return false;
        self.bounds = area;
        return true;
    }

    pub fn deinit(self: WorkArea) void {
        gtk.api.gtk_widget_destroy(self.horizontal);
        gtk.api.gtk_widget_destroy(self.vertical);
    }
};
