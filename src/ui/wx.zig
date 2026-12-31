//! Each UI process loads its installed wxWidgets bridge on the main thread.
//! Headless tools and wrappers never initialize a graphical toolkit.
const std = @import("std");
const builtin = @import("builtin");
const Library = @import("../platform/library.zig");
const gtk = @import("../platform/gtk.zig");
const lang = @import("../i18n.zig");
const filename = @import("release").wx_name;

pub const c = @import("wx_bridge");
pub const Api = *const c.YasspWxApi;
pub const Pulse = c.YasspWxPulse;

var directory: ?[]const u8 = null;
var loaded: ?Api = null;
const SystemDialog = *const c.YasspWxSystemDialog;
var system_dialog: ?SystemDialog = null;
var attempted = false;

pub const SoundWindow = *const fn (*?*anyopaque, ?[*]const u8, usize, c_int) callconv(.c) c_int;
var sound_window: ?SoundWindow = null;
const Diagnostics = *const c.YasspWxDiagnostics;
var diagnostics_dialog: ?Diagnostics = null;
var script_inspector: ?*const c.YasspInspectorApi = null;
var log_api: ?*const c.YasspLogApi = null;
pub const Choice = *const c.YasspWxChoice;
var choice_api: ?Choice = null;

pub fn choice() ?Choice {
    _ = get() catch return null;
    return choice_api;
}

pub fn diagnostics() ?Diagnostics {
    _ = get() catch return null;
    return diagnostics_dialog;
}

pub fn runtimeLog() ?*const c.YasspLogApi {
    _ = get() catch return null;
    return log_api;
}

pub fn scriptInspector() ?*const c.YasspInspectorApi {
    _ = get() catch return null;
    return script_inspector;
}

pub const Wallpaper = extern struct {
    available: *const fn () callconv(.c) c_int,
    jpeg: *const fn ([*]const u8, usize, u32, u32, [*]u8) callconv(.c) c_int,
    apply: *const fn (?[*:0]const u8, [*:0]const u8, u32, u32) callconv(.c) c_int,
};
var wallpaper_api: ?*const Wallpaper = null;

pub fn wallpaper() ?*const Wallpaper {
    if (builtin.is_test) return null;
    _ = get() catch return null;
    return wallpaper_api;
}

pub fn soundWindow() ?SoundWindow {
    _ = get() catch return null;
    return sound_window;
}

/// `exe` is the process-lifetime executable path, never a Ghost or profile path.
pub fn configure(exe: []const u8) void {
    std.debug.assert(std.fs.path.isAbsolute(exe));
    directory = std.fs.path.dirname(exe);
}

pub fn get() error{DialogUnavailable}!Api {
    if (loaded) |api| return api;
    const dir = directory orelse return error.DialogUnavailable;
    // A failed toolkit initialization may already have registered classes.
    if (attempted) return error.DialogUnavailable;
    attempted = true;
    const api = load(dir) catch |err| {
        std.log.warn("cannot initialize wxWidgets ({s}): {t}", .{ filename, err });
        return error.DialogUnavailable;
    };
    loaded = api;
    if (builtin.os.tag == .linux) gtk.installIcons();
    refreshIcons();
    return api;
}

fn asset(comptime file: []const u8) c.YasspWxIcon {
    const data = @embedFile(file);
    return .{ .data = data.ptr, .length = data.len };
}

/// Only the UI thread updates the bridge. A headless language change must
/// not initialize a graphical toolkit.
pub fn refreshIcons() void {
    const api = loaded orelse return;
    if (builtin.os.tag == .linux) gtk.refreshIcons();
    api.artwork.?(if (lang.japanese()) artwork("_ja_JP") else artwork(""));
}

fn artwork(comptime locale: []const u8) c.YasspWxArtwork {
    return .{
        .pixels = asset("app_16" ++ locale ++ ".png"),
        .svg = asset("app" ++ locale ++ ".svg"),
        .symbolic_pixels = if (builtin.os.tag == .linux) asset("app_16" ++ locale ++ "-symbolic.svg") else .{},
        .symbolic_svg = if (builtin.os.tag == .linux) asset("app" ++ locale ++ "-symbolic.svg") else .{},
        .japanese = @intFromBool(locale.len != 0),
    };
}

pub fn systemDialog() error{DialogUnavailable}!SystemDialog {
    _ = try get();
    return system_dialog.?;
}

fn load(dir: []const u8) !Api {
    if (builtin.os.tag == .linux) try gtk.init(.wx);
    const a = std.heap.c_allocator;
    const path = try std.fs.path.joinZ(a, &.{ dir, filename });
    defer a.free(path);
    const library = try Library.open(a, path);
    const bind = library.lookup(*const fn () callconv(.c) ?Api, "yassp_wx_api_v8") orelse {
        library.close();
        return error.IncompatibleWxBridge;
    };
    system_dialog = library.lookup(SystemDialog, "yassp_wx_system_dialog_v1") orelse {
        library.close();
        return error.IncompatibleWxBridge;
    };
    // Native classes and callbacks live until process exit, even if the first
    // window failed to open. Never unload a partially initialized wxApp.
    const api = bind() orelse return error.ToolkitInitializationFailed;
    sound_window = library.lookup(SoundWindow, "yassp_wx_sound_v1");
    diagnostics_dialog = library.lookup(Diagnostics, "yassp_wx_diagnostics_v1");
    choice_api = library.lookup(Choice, "yassp_wx_choice_v1");
    if (library.lookup(*const fn () callconv(.c) ?*const c.YasspInspectorApi, "yassp_wx_inspector_v2")) |inspector|
        script_inspector = inspector();
    if (library.lookup(*const fn () callconv(.c) ?*const c.YasspLogApi, "yassp_wx_log_v1")) |api_fn|
        log_api = api_fn();
    wallpaper_api = library.lookup(*const Wallpaper, "yassp_wx_wallpaper_v1");
    return api;
}

/// Clipboard owners and OLE helpers outlive the last visible window.
pub fn idle() void {
    if (loaded == null) return;
    // A standalone reader still needs wxMSW's dialog preprocessing for
    // traversal, accelerators and Escape. A null Explorer pumps only wx.
    const bridge: *const c.YasspExplorerApi = loaded.?.explorer;
    _ = bridge.poll.?(null, null);
}
