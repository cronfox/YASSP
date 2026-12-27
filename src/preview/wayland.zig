//! Optional GTK 3 layer-shell ABI. A compositor without on-demand keyboard
//! focus uses ordinary xdg toplevels and GDK subsurfaces instead.
const std = @import("std");
const W = @import("../platform/gtk.zig").Widget;
const Point = @import("../live_types.zig").Point;
const Layer = @This();
const Edge = enum(c_int) { left = 0, top = 2, bottom = 3 };

// GTK keeps the library's registered types and callbacks for process life.
var library: ?std.DynLib = null;
var table: ?Layer = null;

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
        table = api;
    }
    return if (table) |*api| api else null;
}

pub fn configure(self: *const Layer, widget: *W, title: [*:0]const u8) void {
    self.gtk_layer_init_for_window(widget);
    self.gtk_layer_set_namespace(widget, title);
    self.gtk_layer_set_keyboard_mode(widget, 2); // ON_DEMAND
    self.gtk_layer_set_anchor(widget, .left, 1);
    self.gtk_layer_set_anchor(widget, .bottom, 1);
    // GDK Wayland normally only knows the whole output. Let the compositor
    // subtract exclusive panels from the anchor instead of covering them.
    self.gtk_layer_set_exclusive_zone(widget, 0);
}

pub fn topmost(self: *const Layer, widget: *W, enabled: bool) void {
    self.gtk_layer_set_layer(widget, if (enabled) 2 else 1); // TOP / BOTTOM
}

pub fn place(self: *const Layer, widget: *W, monitor: *anyopaque, margin: Point, top: bool) void {
    self.gtk_layer_set_monitor(widget, monitor);
    self.gtk_layer_set_anchor(widget, .bottom, @intFromBool(!top));
    self.gtk_layer_set_anchor(widget, .top, @intFromBool(top));
    self.gtk_layer_set_margin(widget, .left, margin.x);
    self.gtk_layer_set_margin(widget, if (top) .top else .bottom, margin.y);
}
