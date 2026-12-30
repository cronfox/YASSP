//! GTK 3 integration for the transparent surface, shared main context and
//! wxGTK input handoff. Ordinary controls are owned by wxWidgets.
const std = @import("std");
const lang = @import("../i18n.zig");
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
    if (owner == .preview) installIcons();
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

const IconFrame = struct { png: []const u8, size: usize };

// The ICO loader need not support PNG entries or expose every size. Index
// our two embedded directories at compile time and decode the PNGs directly.
fn iconFrames(comptime ico: []const u8) [std.mem.readInt(u16, ico[4..6], .little)]IconFrame {
    @setEvalBranchQuota(5000);
    var frames: [std.mem.readInt(u16, ico[4..6], .little)]IconFrame = undefined;
    if (!std.mem.eql(u8, ico[0..4], "\x00\x00\x01\x00") or frames.len == 0)
        @compileError("expected an application ICO");
    for (&frames, 0..) |*frame, i| {
        const entry = ico[6 + 16 * i ..][0..16];
        const size: usize = if (entry[0] == 0) 256 else entry[0];
        const len = std.mem.readInt(u32, entry[8..12], .little);
        const offset = std.mem.readInt(u32, entry[12..16], .little);
        const png = ico[offset..][0..len];
        if (entry[0] != entry[1] or !std.mem.startsWith(u8, png, "\x89PNG\r\n\x1a\n") or
            std.mem.readInt(u32, png[16..20], .big) != size or std.mem.readInt(u32, png[20..24], .big) != size or
            png[24] != 8 or png[25] != 6)
            @compileError("expected square RGBA8 PNGs in the application ICO");
        frame.* = .{ .png = png, .size = size };
    }
    return frames;
}

const IconApi = struct {
    const Handle = *anyopaque;
    const Color = extern struct { red: f64, green: f64, blue: f64, alpha: f64 };
    const normal = iconFrames(@embedFile("app.ico"));
    const japanese = iconFrames(@embedFile("app_ja_JP.ico"));

    gtk_settings_get_default: *const fn () callconv(.c) Handle,
    gtk_label_new: *const fn (?String) callconv(.c) *W,
    gtk_widget_get_style_context: *const fn (*W) callconv(.c) Handle,
    gtk_style_context_add_class: *const fn (Handle, String) callconv(.c) void,
    gtk_style_context_get_color: *const fn (Handle, c_uint, *Color) callconv(.c) void,
    g_object_ref_sink: *const fn (Handle) callconv(.c) Handle,
    g_memory_input_stream_new_from_data: *const fn ([*]const u8, isize, ?Handle) callconv(.c) Handle,
    gdk_pixbuf_new_from_stream: *const fn (Handle, ?Handle, ?Handle) callconv(.c) ?Handle,
    gdk_pixbuf_get_pixels: *const fn (Handle) callconv(.c) [*]u8,
    gdk_pixbuf_get_rowstride: *const fn (Handle) callconv(.c) c_int,
    g_list_append: *const fn (?Handle, Handle) callconv(.c) Handle,
    g_list_free_full: *const fn (?Handle, *const fn (Handle) callconv(.c) void) callconv(.c) void,
    gtk_window_set_default_icon_list: *const fn (Handle) callconv(.c) void,

    // Use GTK's actual foreground, including dark themes with no "dark"
    // in their name and GTK_THEME overrides. No toplevel is needed.
    fn lightInk(self: *const IconApi) bool {
        const label = self.gtk_label_new(null);
        _ = self.g_object_ref_sink(label);
        defer api.g_object_unref(label);
        const style = self.gtk_widget_get_style_context(label);
        self.gtk_style_context_add_class(style, "background");
        var color: Color = undefined;
        self.gtk_style_context_get_color(style, 0, &color);
        return 0.299 * color.red + 0.587 * color.green + 0.114 * color.blue > 0.5;
    }

    fn apply(self: *const IconApi, light: bool) void {
        const ja = lang.japanese();
        if (icon_japanese == ja and light_ink == light) return;
        // Remember even failed attempts: a missing PNG loader must not be
        // retried on every desktop tick.
        icon_japanese = ja;
        light_ink = light;
        const frames: []const IconFrame = if (ja) &japanese else &normal;
        var list: ?Handle = null;
        defer self.g_list_free_full(list, api.g_object_unref);
        for (frames) |frame| {
            const stream = self.g_memory_input_stream_new_from_data(frame.png.ptr, @intCast(frame.png.len), null);
            defer api.g_object_unref(stream);
            const pixbuf = self.gdk_pixbuf_new_from_stream(stream, null, null) orelse return;
            if (light) {
                const pixels = self.gdk_pixbuf_get_pixels(pixbuf);
                const stride: usize = @intCast(self.gdk_pixbuf_get_rowstride(pixbuf));
                for (0..frame.size) |y| {
                    const row = pixels[y * stride ..];
                    for (0..frame.size) |x| @memset(row[x * 4 ..][0..3], 255);
                }
            }
            list = self.g_list_append(list, pixbuf);
        }
        // GTK 3 copies the list, refs the pixbufs and updates realized
        // windows using the default, leaving explicit window icons alone.
        self.gtk_window_set_default_icon_list(list.?);
    }

    fn themeChanged(_: Handle, _: Handle, _: ?Handle) callconv(.c) void {
        const icons = icon_api.?;
        icons.apply(icons.lightInk());
    }
};

var icon_api: ?*const IconApi = null;
var icon_japanese: ?bool = null;
var light_ink = false;

/// Call on the GTK thread after wxEntryStart or standalone gtk_init_check.
pub fn installIcons() void {
    if (icon_api != null) return;
    const icons = load(IconApi) catch return;
    icon_api = icons;
    const settings = icons.gtk_settings_get_default();
    connect(settings, "notify::gtk-theme-name", IconApi.themeChanged, null);
    connect(settings, "notify::gtk-application-prefer-dark-theme", IconApi.themeChanged, null);
    icons.apply(icons.lightInk());
}

/// Also safe before toolkit startup; never load GTK just for a language change.
pub fn refreshIcons() void {
    if (icon_api) |icons| icons.apply(light_ink);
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
