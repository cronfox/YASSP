//! Each UI process loads its installed wxWidgets bridge on the main thread.
//! Headless tools and wrappers never initialize a graphical toolkit.
const std = @import("std");
const builtin = @import("builtin");
const Library = @import("../platform/library.zig");
const gtk = @import("../platform/gtk.zig");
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
    return api;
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
    const bind = library.lookup(*const fn () callconv(.c) ?Api, "yassp_wx_api_v5") orelse {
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
    return api;
}

/// Clipboard owners and OLE helpers outlive the last visible window.
pub fn idle() void {
    if (loaded == null) return;
    if (builtin.os.tag == .linux) return gtk.idle();
    const user = @import("../platform/win32.zig");
    var msg: user.Message = undefined;
    for (0..8) |_| {
        if (user.PeekMessageW(&msg, 0, 0, 0, user.pm_remove) == 0) return;
        if (msg.message == user.wm_quit) {
            user.PostQuitMessage(@bitCast(@as(u32, @truncate(msg.wparam))));
            return;
        }
        _ = user.DispatchMessageW(&msg);
    }
}
