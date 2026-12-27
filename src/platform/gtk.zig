//! GTK 3 integration for the transparent surface, shared main context and
//! wxGTK input handoff. Ordinary controls are owned by wxWidgets.
const std = @import("std");
const String = [*:0]const u8;
pub const Widget = opaque {};
const W = Widget;

// GObject retains registered types for the life of the process. Never unload
// the toolkit when a user closes the last settings or installation window.
var library: ?std.DynLib = null;
var attempted = false;
pub var api: Common = undefined;

const Common = struct {
    gtk_disable_setlocale: *const fn () callconv(.c) void,
    gtk_init_check: *const fn (?*c_int, ?*anyopaque) callconv(.c) c_int,
    gtk_check_version: *const fn (c_uint, c_uint, c_uint) callconv(.c) ?String,
    g_signal_connect_data: *const fn (*anyopaque, String, *const anyopaque, ?*anyopaque, ?*anyopaque, c_uint) callconv(.c) c_ulong,
    g_object_unref: *const fn (*anyopaque) callconv(.c) void,
    g_free: *const fn (?*anyopaque) callconv(.c) void,
    g_main_context_iteration: *const fn (?*anyopaque, c_int) callconv(.c) c_int,
    gdk_display_get_default: *const fn () callconv(.c) *anyopaque,
    gtk_widget_destroy: *const fn (*W) callconv(.c) void,
    gtk_widget_show: *const fn (*W) callconv(.c) void,
    gtk_widget_get_window: *const fn (*W) callconv(.c) ?*anyopaque,
    gtk_window_present: *const fn (*W) callconv(.c) void,
    gtk_window_set_title: *const fn (*W, String) callconv(.c) void,
};

fn resolve(lib: *std.DynLib, comptime T: type) !T {
    var result: T = undefined;
    inline for (comptime std.meta.fieldNames(T)) |name| {
        @field(result, name) = lib.lookup(@FieldType(T, name), name) orelse return error.DialogUnavailable;
    }
    return result;
}

pub fn init(owner: enum { wx, preview }) !void {
    if (library != null) return;
    // A failed gtk_init_check still performs global GDK initialization.
    if (attempted) return error.DialogUnavailable;
    attempted = true;
    var lib = std.DynLib.open("libgtk-3.so.0") catch return error.DialogUnavailable;
    api = try resolve(&lib, Common);
    if (api.gtk_check_version(3, 24, 0) != null) return error.DialogUnavailable;
    // wxEntryStart owns GTK startup on the desktop. Only the standalone
    // bitmap preview needs to initialize GTK without loading wxWidgets.
    if (owner == .preview) {
        api.gtk_disable_setlocale();
        if (api.gtk_init_check(null, null) == 0) return error.DialogUnavailable;
    }
    library = lib;
}

pub fn load(comptime T: type) !*const T {
    const Cache = struct {
        var table: ?T = null;
    };
    if (Cache.table == null) {
        Cache.table = try resolve(&library.?, T);
    }
    return &Cache.table.?;
}

pub fn connect(obj: *anyopaque, signal: String, callback: anytype, data: ?*anyopaque) void {
    _ = api.g_signal_connect_data(obj, signal, @ptrCast(&callback), data, null, 0);
}

/// GTK owns clipboard selections after the settings window closes. Keep
/// servicing paste requests, without initializing GTK on headless launches.
pub fn idle() void {
    if (library == null) return;
    for (0..8) |_| {
        if (api.g_main_context_iteration(null, 0) == 0) break;
    }
}

// Called only on the GTK thread with an X11 display. libXss installs Xlib
// hooks, so retain it alongside GTK rather than unloading between queries.
pub fn x11IdleMs(display: *anyopaque) ?u64 {
    const X11 = struct {
        gdk_x11_display_get_xdisplay: *const fn (*anyopaque) callconv(.c) *anyopaque,
        XDefaultRootWindow: *const fn (*anyopaque) callconv(.c) c_ulong,
        g_get_monotonic_time: *const fn () callconv(.c) i64,
    };
    const Info = extern struct { window: c_ulong, state: c_int, kind: c_int, until: c_ulong, idle: c_ulong, mask: c_ulong };
    const Query = *const fn (*anyopaque, c_ulong, *Info) callconv(.c) c_int;
    const Cache = struct {
        var next: i64 = 0;
        var xss: ?std.DynLib = null;
        var query: ?Query = null;
    };
    const x = load(X11) catch return null;
    const now = x.g_get_monotonic_time();
    if (now < Cache.next) return null;
    if (Cache.query == null) {
        Cache.next = std.math.maxInt(i64);
        Cache.xss = std.DynLib.open("libXss.so.1") catch return null;
        Cache.query = Cache.xss.?.lookup(Query, "XScreenSaverQueryInfo") orelse return null;
    }
    Cache.next = now + std.time.us_per_s;
    const native = x.gdk_x11_display_get_xdisplay(display);
    var info: Info = undefined;
    if (Cache.query.?(native, x.XDefaultRootWindow(native), &info) == 0) return null;
    return info.idle;
}

/// An external XDG portal owns the initial key press in a different process.
/// X11 can deliver its repeats to the parent as soon as the chooser closes.
/// Sample only at that handoff; in-process grabs are covered by GTK signals.
pub fn heldActivation() ?struct { symbol: c_uint, code: u8 } {
    if (library == null) return null;
    const X11 = struct {
        g_type_name_from_instance: *const fn (*anyopaque) callconv(.c) String,
        gdk_x11_display_get_xdisplay: *const fn (*anyopaque) callconv(.c) *anyopaque,
        XKeysymToKeycode: *const fn (*anyopaque, c_ulong) callconv(.c) u8,
        XQueryKeymap: *const fn (*anyopaque, *[32]u8) callconv(.c) c_int,
    };
    const x = load(X11) catch return null;
    const display = api.gdk_display_get_default();
    if (!std.mem.eql(u8, std.mem.span(x.g_type_name_from_instance(display)), "GdkX11Display")) return null;
    const connection = x.gdk_x11_display_get_xdisplay(display);
    var keys: [32]u8 = undefined;
    if (x.XQueryKeymap(connection, &keys) == 0) return null;
    for ([_]c_uint{ 0xff0d, 0xff8d, 0xff1b, ' ' }) |symbol| {
        const code = x.XKeysymToKeycode(connection, symbol);
        if (code != 0 and keys[code / 8] & (@as(u8, 1) << @truncate(code)) != 0)
            return .{ .symbol = symbol, .code = code };
    }
    return null;
}
