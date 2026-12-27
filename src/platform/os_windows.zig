//! One subscription on the primary Shell, not one per Balloon or character.
const std = @import("std");
const t = @import("../live_types.zig");
const events = @import("os_events.zig");
const Library = @import("library.zig");
const win = @import("win32.zig");
const Guid = std.os.windows.GUID;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Wide = [*:0]const u16;

pub fn system(comptime name: []const u8) ?Library {
    return .{ .handle = LoadLibraryExW(wide(name), null, 0x800) orelse return null };
}

fn message(msg: u32, code: usize) ?events.Change {
    return switch (msg) {
        0x0218 => switch (code) { // WM_POWERBROADCAST
            4 => .system_suspend,
            6 => .{ .resume_from_sleep = .critical },
            7 => .{ .resume_from_sleep = .normal },
            18 => .{ .resume_from_sleep = .auto },
            else => null,
        },
        0x02b1 => switch (code) { // WM_WTSSESSION_CHANGE
            1, 3 => .{ .disconnected = false },
            2, 4 => .{ .disconnected = true },
            7 => .{ .locked = true },
            8 => .{ .locked = false },
            else => null,
        },
        else => null,
    };
}

const Unregister = *const fn (usize) callconv(.winapi) i32;
const DesktopManager = extern struct {
    v: *const extern struct {
        query: usize,
        retain: usize,
        release: *const fn (*DesktopManager) callconv(.winapi) u32,
        current: *const fn (*DesktopManager, usize, *i32) callconv(.winapi) i32,
        desktop: *const fn (*DesktopManager, usize, *Guid) callconv(.winapi) i32,
    },
};

pub const Source = struct {
    queue: events.Queue = .{},
    hwnd: usize = 0,
    wts: ?Library = null,
    unsubscribe: ?Unregister = null,
    com: bool = false,
    manager: ?*DesktopManager = null,
    next_sample: u64 = 0,
    resume_deadline: ?u64 = null,
    saver: ?bool = null,
    path: [3072]u8 = undefined,
    path_len: usize = 0,
    timeout: ?u32 = null,

    pub fn start(self: *Source, hwnd: usize) void {
        self.hwnd = hwnd;
        self.queue.start();
        self.com = CoInitializeEx(null, 2) >= 0;
        const cls = Guid.parse("{aa509086-5ca9-4c25-8f95-589d3c07b48a}");
        const iid = Guid.parse("{a5cd92ff-29be-454c-8d04-d82879fb3f1b}");
        _ = CoCreateInstance(&cls, null, 1, &iid, &self.manager);
        const dll = system("wtsapi32.dll") orelse return;
        self.wts = dll;
        const register = dll.lookup(*const fn (usize, u32) callconv(.winapi) i32, "WTSRegisterSessionNotification") orelse return;
        const unregister = dll.lookup(Unregister, "WTSUnRegisterSessionNotification") orelse return;
        if (register(hwnd, 0) != 0) self.unsubscribe = unregister;
    }

    pub fn deinit(self: *Source) void {
        self.queue.stop();
        if (self.unsubscribe) |unregister| _ = unregister(self.hwnd);
        if (self.wts) |dll| dll.close();
        if (self.manager) |manager| _ = manager.v.release(manager);
        if (self.com) CoUninitialize();
    }

    fn flushWake(self: *Source) void {
        self.resume_deadline = null;
        self.queue.push(.{ .resume_from_sleep = .auto });
    }

    // Windows sends RESUMEAUTOMATIC before RESUMESUSPEND even on
    // interactive wakes. Keep the first edge briefly, never across another.
    pub fn receive(self: *Source, msg: u32, code: usize, now: u64) void {
        const change = message(msg, code) orelse return;
        if (change == .resume_from_sleep) {
            if (change.resume_from_sleep == .auto) {
                self.resume_deadline = now + 500;
                return;
            }
            self.resume_deadline = null;
        } else if (self.resume_deadline != null) self.flushWake();
        self.queue.push(change);
    }

    pub fn poll(self: *Source, driver: t.Driver, now: u64) !void {
        if (!self.queue.active) return;
        if (self.resume_deadline) |end| if (now >= end) self.flushWake();
        try self.queue.drain(driver);
        if (now < self.next_sample) return;
        self.next_sample = now + 250;
        try self.screenSaver(driver);
        if (self.saver != true) try driver.os_change(driver.context, .{ .fullscreen = fullscreen(self.hwnd) });
        const manager = self.manager orelse return;
        var current: i32 = 0;
        if (manager.v.current(manager, self.hwnd, &current) < 0) return;
        var id: Guid = undefined;
        if (!currentId(&id)) {
            // A foreground window may belong to another desktop during a
            // switch. Only take its identifier after checking membership.
            const active = GetForegroundWindow();
            var present: i32 = 0;
            if (active == 0 or manager.v.current(manager, active, &present) < 0 or present == 0 or
                manager.v.desktop(manager, active, &id) < 0) return;
        }
        try driver.os_change(driver.context, .{ .workspace = .{ .guid = id, .current = current != 0 } });
    }

    fn screenSaver(self: *Source, driver: t.Driver) !void {
        var running: u32 = 0;
        if (SystemParametersInfoW(0x72, 0, &running, 0) == 0) return;
        const active = running != 0;
        if (self.saver == active) return;
        const baseline = self.saver == null;
        self.saver = active;
        if (active) {
            var seconds: u32 = 0;
            self.timeout = if (SystemParametersInfoW(14, 0, &seconds, 0) != 0) seconds else null;
            self.path_len = saverPath(&self.path);
        }
        const path = self.path[0..self.path_len];
        try driver.os_change(driver.context, .{ .saver = .{
            .active = active,
            .baseline = baseline,
            .name = std.fs.path.stem(std.fs.path.basenameWindows(path)),
            .path = path,
            .seconds = self.timeout,
        } });
    }
};

const current_user: usize = @bitCast(@as(isize, -2147483647)); // HKEY_CURRENT_USER

fn currentId(out: *Guid) bool {
    var size: u32 = @sizeOf(Guid);
    return RegGetValueW(current_user, wide("Software\\Microsoft\\Windows\\CurrentVersion\\Explorer\\VirtualDesktops"), wide("CurrentVirtualDesktop"), 8, null, out, &size) == 0 and size == @sizeOf(Guid);
}

fn saverPath(buffer: []u8) usize {
    var utf16: [1024]u16 = undefined;
    var size: u32 = @sizeOf(@TypeOf(utf16));
    if (RegGetValueW(current_user, wide("Control Panel\\Desktop"), wide("SCRNSAVE.EXE"), 2, null, &utf16, &size) != 0) return 0;
    const len = std.unicode.utf16LeToUtf8(buffer, std.mem.sliceTo(utf16[0 .. size / 2], 0)) catch return 0;
    return if (std.mem.findAny(u8, buffer[0..len], "\r\n") == null) len else 0;
}

const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
const Info = extern struct { size: u32 = @sizeOf(Info), monitor: Rect = undefined, work: Rect = undefined, flags: u32 = undefined };

fn fullscreen(shell: usize) bool {
    const hwnd = GetForegroundWindow();
    if (hwnd == 0 or hwnd == shell or hwnd == GetDesktopWindow() or hwnd == GetShellWindow() or IsIconic(hwnd) != 0) return false;
    const monitor = MonitorFromWindow(hwnd, 0) orelse return false;
    if (monitor != MonitorFromWindow(shell, 2) or win.getWindowLong(hwnd, -16) & 0x00c00000 != 0) return false;
    var info = Info{};
    var rect: Rect = undefined;
    return GetMonitorInfoW(monitor, &info) != 0 and GetWindowRect(hwnd, &rect) != 0 and std.meta.eql(rect, info.monitor);
}

extern "kernel32" fn LoadLibraryExW(Wide, ?*anyopaque, u32) callconv(.winapi) ?*anyopaque;
extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) i32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ole32" fn CoCreateInstance(*const Guid, ?*anyopaque, u32, *const Guid, *?*DesktopManager) callconv(.winapi) i32;
extern "advapi32" fn RegGetValueW(usize, Wide, Wide, u32, ?*u32, *anyopaque, *u32) callconv(.winapi) i32;
extern "user32" fn SystemParametersInfoW(u32, u32, *u32, u32) callconv(.winapi) i32;
extern "user32" fn GetForegroundWindow() callconv(.winapi) usize;
extern "user32" fn GetDesktopWindow() callconv(.winapi) usize;
extern "user32" fn GetShellWindow() callconv(.winapi) usize;
extern "user32" fn IsIconic(usize) callconv(.winapi) i32;
extern "user32" fn GetWindowRect(usize, *Rect) callconv(.winapi) i32;
extern "user32" fn MonitorFromWindow(usize, u32) callconv(.winapi) ?std.os.windows.HANDLE;
extern "user32" fn GetMonitorInfoW(std.os.windows.HANDLE, *Info) callconv(.winapi) i32;

test "desktop wake joins the automatic prelude with a user resume but not a later suspend" {
    var source: Source = .{};
    source.queue.start();
    source.receive(0x0218, 18, 1);
    source.receive(0x0218, 7, 10);
    source.receive(0x0218, 18, 50);
    source.receive(0x0218, 4, 70);
    try std.testing.expectEqual(.normal, source.queue.entries[0].resume_from_sleep);
    try std.testing.expectEqual(.auto, source.queue.entries[1].resume_from_sleep);
    try std.testing.expect(source.queue.entries[2] == .system_suspend);
}

test "desktop native message classification does not treat loss of focus, session logoff or battery changes as lock or sleep" {
    try std.testing.expect(message(0x0008, 0) == null);
    try std.testing.expect(message(0x02b1, 6) == null);
    try std.testing.expect(message(0x0218, 10) == null);
    try std.testing.expect(message(0x02b1, 7).?.locked);
    try std.testing.expect(message(0x02b1, 2).?.disconnected);
    try std.testing.expect(!message(0x02b1, 1).?.disconnected);
    try std.testing.expect(!message(0x02b1, 8).?.locked);
    try std.testing.expect(message(0x0218, 4).? == .system_suspend);
    try std.testing.expectEqual(.critical, message(0x0218, 6).?.resume_from_sleep);
    try std.testing.expectEqual(.normal, message(0x0218, 7).?.resume_from_sleep);
    try std.testing.expectEqual(.auto, message(0x0218, 18).?.resume_from_sleep);
}
