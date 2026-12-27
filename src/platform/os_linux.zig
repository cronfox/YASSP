//! Optional passive logind and screensaver subscriptions. Both connections
//! are private; sd_bus_process never waits and is budgeted per UI pulse.
const std = @import("std");
const t = @import("../live_types.zig");
const gtk = @import("gtk.zig");
const events = @import("os_events.zig");
const Bus = opaque {};
const Message = opaque {};
const Z = [*:0]const u8;
const Signal = *const fn (*Message, *Source, ?*anyopaque) callconv(.c) c_int;
const Handle = *anyopaque;
const login = "org.freedesktop.login1";

const Api = struct {
    sd_bus_open_system: *const fn (**Bus) callconv(.c) c_int,
    sd_bus_open_user: *const fn (**Bus) callconv(.c) c_int,
    sd_bus_close: *const fn (*Bus) callconv(.c) void,
    sd_bus_unref: *const fn (*Bus) callconv(.c) ?*Bus,
    sd_bus_process: *const fn (*Bus, ?*?*Message) callconv(.c) c_int,
    sd_bus_match_signal_async: *const fn (*Bus, ?*Handle, Z, ?Z, Z, Z, Signal, ?Signal, *Source) callconv(.c) c_int,
    sd_bus_message_read_basic: *const fn (*Message, u8, *anyopaque) callconv(.c) c_int,
    sd_bus_message_enter_container: *const fn (*Message, u8, Z) callconv(.c) c_int,
    sd_bus_message_exit_container: *const fn (*Message) callconv(.c) c_int,
    sd_bus_message_skip: *const fn (*Message, Z) callconv(.c) c_int,
    sd_pid_get_session: *const fn (c_int, *Z) callconv(.c) c_int,
    sd_bus_path_encode: *const fn (Z, Z, *Z) callconv(.c) c_int,
};

fn localBus(address: t.Bytes) bool {
    var transports = std.mem.splitScalar(u8, address, ';');
    while (transports.next()) |item| {
        if (!std.mem.startsWith(u8, item, "unix:path=") and !std.mem.startsWith(u8, item, "unix:abstract=")) return false;
    }
    return true;
}

fn allowed(name: Z) bool {
    return if (std.c.getenv(name)) |value| localBus(std.mem.span(value)) else true;
}

fn sessionChange(name: t.Bytes, value: bool) ?events.Change {
    if (std.mem.eql(u8, name, "Active")) return .{ .disconnected = !value };
    if (std.mem.eql(u8, name, "LockedHint")) return .{ .locked = value };
    return null;
}

pub const Source = struct {
    queue: events.Queue = .{},
    next_sample: i64 = 0,
    system: ?*Bus = null,
    user: ?*Bus = null,
    lib: ?std.DynLib = null,
    api: Api = undefined,
    x: ?*const X11 = null,

    // Install after the pump has reached its final address.
    pub fn start(self: *Source, x11: bool) void {
        self.queue.start();
        if (x11) self.x = gtk.load(X11) catch null;
        var lib = std.DynLib.open("libsystemd.so.0") catch return;
        inline for (comptime std.meta.fieldNames(Api)) |name| {
            @field(self.api, name) = lib.lookup(@FieldType(Api, name), name) orelse {
                lib.close();
                return;
            };
        }
        self.lib = lib;
        var bus: *Bus = undefined;
        if (allowed("DBUS_SYSTEM_BUS_ADDRESS") and self.api.sd_bus_open_system(&bus) >= 0) {
            self.system = bus;
            self.subscribe(bus, login, "/org/freedesktop/login1", login ++ ".Manager", "PrepareForSleep", sleep);
            self.subscribeSession(bus);
        }
        if (allowed("DBUS_SESSION_BUS_ADDRESS") and self.api.sd_bus_open_user(&bus) >= 0) {
            self.user = bus;
            self.subscribe(bus, "org.freedesktop.ScreenSaver", null, "org.freedesktop.ScreenSaver", "ActiveChanged", screensaver);
            self.subscribe(bus, "org.gnome.ScreenSaver", null, "org.gnome.ScreenSaver", "ActiveChanged", gnome);
        }
    }

    fn subscribe(self: *Source, bus: *Bus, sender: Z, path: ?Z, interface: Z, member: Z, callback: Signal) void {
        _ = self.api.sd_bus_match_signal_async(bus, null, sender, path, interface, member, callback, null, self);
    }

    fn subscribeSession(self: *Source, bus: *Bus) void {
        var id: Z = undefined;
        const owned = self.api.sd_pid_get_session(0, &id) >= 0;
        if (!owned) id = std.c.getenv("XDG_SESSION_ID") orelse return;
        defer if (owned) std.c.free(@ptrCast(@constCast(id)));
        var path: Z = undefined;
        if (self.api.sd_bus_path_encode("/org/freedesktop/login1/session", id, &path) < 0) return;
        defer std.c.free(@ptrCast(@constCast(path)));
        self.subscribe(bus, login, path, "org.freedesktop.DBus.Properties", "PropertiesChanged", properties);
    }

    fn close(self: *Source, conn: *?*Bus) void {
        const bus = conn.* orelse return;
        self.api.sd_bus_close(bus);
        _ = self.api.sd_bus_unref(bus);
        conn.* = null;
    }

    pub fn deinit(self: *Source) void {
        self.queue.stop();
        self.close(&self.system);
        self.close(&self.user);
        if (self.lib) |*lib| lib.close();
        self.lib = null;
    }

    fn boolean(self: *Source, msg: *Message) ?bool {
        var value: c_int = 0;
        if (self.api.sd_bus_message_read_basic(msg, 'b', &value) <= 0) return null;
        return value != 0;
    }

    fn sleep(msg: *Message, self: *Source, _: ?Handle) callconv(.c) c_int {
        const active = self.boolean(msg) orelse return 0;
        self.queue.push(if (active) .system_suspend else .{ .resume_from_sleep = .normal });
        return 0;
    }

    fn screensaver(msg: *Message, self: *Source, _: ?Handle) callconv(.c) c_int {
        self.queue.push(.{ .saver = .{ .active = self.boolean(msg) orelse return 0, .name = "org.freedesktop.ScreenSaver" } });
        return 0;
    }

    fn gnome(msg: *Message, self: *Source, _: ?Handle) callconv(.c) c_int {
        self.queue.push(.{ .saver = .{ .active = self.boolean(msg) orelse return 0, .name = "org.gnome.ScreenSaver" } });
        return 0;
    }

    fn properties(msg: *Message, self: *Source, _: ?Handle) callconv(.c) c_int {
        const api = &self.api;
        var name: Z = undefined;
        if (api.sd_bus_message_read_basic(msg, 's', @ptrCast(&name)) <= 0 or !std.mem.eql(u8, std.mem.span(name), login ++ ".Session")) return 0;
        if (api.sd_bus_message_enter_container(msg, 'a', "{sv}") <= 0) return 0;
        while (api.sd_bus_message_enter_container(msg, 'e', "sv") > 0) {
            if (api.sd_bus_message_read_basic(msg, 's', @ptrCast(&name)) <= 0) break;
            if (sessionChange(std.mem.span(name), false) != null) {
                if (api.sd_bus_message_enter_container(msg, 'v', "b") <= 0) break;
                const value = self.boolean(msg) orelse break;
                self.queue.push(sessionChange(std.mem.span(name), value).?);
                if (api.sd_bus_message_exit_container(msg) < 0) break;
            } else if (api.sd_bus_message_skip(msg, "v") < 0) break;
            if (api.sd_bus_message_exit_container(msg) < 0) break;
        }
        return 0;
    }

    fn process(self: *Source, conn: *?*Bus) void {
        const bus = conn.* orelse return;
        for (0..12) |_| {
            const rc = self.api.sd_bus_process(bus, null);
            if (rc < 0) return self.close(conn);
            if (rc == 0) return;
        }
    }

    pub fn poll(self: *Source, driver: t.Driver, screen: Handle, shell: ?Handle, now: i64) !void {
        if (!self.queue.active or now < self.next_sample) return;
        self.next_sample = now + 200_000;
        self.process(&self.system);
        self.process(&self.user);
        try self.queue.drain(driver);
        if (self.x) |x| {
            if (shell) |window| {
                if (x.supports(screen, "_NET_CURRENT_DESKTOP") and x.supports(screen, "_NET_WM_DESKTOP")) {
                    const current = x.gdk_x11_screen_get_current_desktop(screen);
                    const home = x.gdk_x11_window_get_desktop(window);
                    try driver.os_change(driver.context, .{ .workspace = .{ .number = current, .current = current == home or home == 0xffffffff } });
                }
                if (x.supports(screen, "_NET_WM_STATE_FULLSCREEN"))
                    try driver.os_change(driver.context, .{ .fullscreen = x.fullscreen(screen, window) });
            }
        }
    }
};

// Do not guess an active app or workspace under Wayland. EWMH exposes
// fullscreen separately from maximization; a monitor-sized window is not enough.
const X11 = struct {
    gdk_x11_screen_get_current_desktop: *const fn (Handle) callconv(.c) u32,
    gdk_x11_window_get_desktop: *const fn (Handle) callconv(.c) u32,
    gdk_x11_screen_supports_net_wm_hint: *const fn (Handle, usize) callconv(.c) c_int,
    gdk_screen_get_active_window: *const fn (Handle) callconv(.c) ?Handle,
    gdk_atom_intern_static_string: *const fn (Z) callconv(.c) usize,
    gdk_property_get: *const fn (Handle, usize, usize, c_ulong, c_ulong, c_int, *usize, *c_int, *c_int, *?Handle) callconv(.c) c_int,

    fn supports(self: *const X11, screen: Handle, comptime name: [:0]const u8) bool {
        return self.gdk_x11_screen_supports_net_wm_hint(screen, self.gdk_atom_intern_static_string(name)) != 0;
    }

    fn fullscreen(self: *const X11, screen: Handle, shell: Handle) bool {
        const active = self.gdk_screen_get_active_window(screen) orelse return false;
        defer gtk.api.g_object_unref(active);
        if (active == shell) return false;
        var actual: usize = 0;
        var format: c_int = 0;
        var len: c_int = 0;
        var data: ?Handle = null;
        const atom = self.gdk_atom_intern_static_string("ATOM");
        if (self.gdk_property_get(active, self.gdk_atom_intern_static_string("_NET_WM_STATE"), atom, 0, 256, 0, &actual, &format, &len, &data) == 0) return false;
        defer gtk.api.g_free(data);
        if (actual != atom or format != 32 or len <= 0) return false;
        const atoms: [*]const usize = @ptrCast(@alignCast(data orelse return false));
        return std.mem.findScalar(usize, atoms[0 .. @as(usize, @intCast(len)) / @sizeOf(usize)], self.gdk_atom_intern_static_string("_NET_WM_STATE_FULLSCREEN")) != null;
    }
};

test "desktop lifecycle stops a Linux pulse with callbacks awaiting dispatch" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const Receiver = struct {
        fn event(ctx: *anyopaque, change: events.Change) !void {
            const sleeping: *bool = @ptrCast(ctx);
            sleeping.* = change == .system_suspend;
        }
    };
    var sleeping = false;
    var source: Source = .{};
    var driver: t.Driver = undefined;
    driver.context = &sleeping;
    driver.os_change = Receiver.event;
    source.queue.start();
    source.queue.push(.system_suspend);
    try source.poll(driver, &sleeping, null, 1);
    try std.testing.expect(sleeping);
    source.queue.push(.{ .resume_from_sleep = .normal });
    source.deinit();
    try source.poll(driver, &sleeping, null, 300_000);
    try std.testing.expect(sleeping);
}

test "lifecycle subscriptions never open remote, command or fallback bus transports" {
    try std.testing.expect(localBus("unix:path=/run/user/1000/bus"));
    try std.testing.expect(localBus("unix:abstract=/tmp/dbus-test"));
    try std.testing.expect(!localBus("unix:path=/run/user/1/bus;tcp:host=localhost"));
    try std.testing.expect(!localBus("unixexec:path=/bin/test"));
    try std.testing.expect(!localBus("autolaunch:"));
}

test "logind property changes only track actual lock and active session state" {
    try std.testing.expect(sessionChange("IdleHint", true) == null);
    try std.testing.expect(sessionChange("LockedHint", true).?.locked);
    try std.testing.expect(!sessionChange("LockedHint", false).?.locked);
    try std.testing.expect(sessionChange("Active", false).?.disconnected);
    try std.testing.expect(!sessionChange("Active", true).?.disconnected);
}
