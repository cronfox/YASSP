const std = @import("std");
const p = @import("power.zig");
const testing = std.testing;
const win = std.os.windows;
const Guid = win.GUID;
const Module = win.HMODULE;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const SystemPower = extern struct {
    line: u8,
    flags: u8,
    percent: u8,
    saving: u8,
    seconds: u32,
    full: u32,
};

pub fn power(state: SystemPower) ?p.Battery {
    // BatteryLifePercent is independent of BatteryFlag. A valid percentage
    // identifies a present pack even when charging status is unavailable.
    const known = state.flags != 255;
    if (!known and state.percent > 100) return null;
    const flags = if (known) state.flags else 0;
    const present = flags & 128 == 0;
    const charging = present and flags & 8 != 0;
    return .{
        .source = switch (state.line) {
            0 => .offline,
            2 => .backup,
            else => if (state.line == 1 or !present or charging) .online else .offline,
        },
        .source_known = state.line <= 2,
        .present = present,
        .charging = charging,
        .charging_known = known,
        .percent = if (present and state.percent <= 100) state.percent else null,
        .seconds = if (present and state.seconds != 0xffffffff) state.seconds else null,
        .saving = state.saving == 1,
    };
}

fn setting(comptime path: Bytes, comptime key: Bytes) ?u32 {
    // HKEY_CURRENT_USER, RRF_RT_REG_DWORD. Read only the named flags,
    // never write to the registry or depend on a desktop window existing.
    const user: usize = @bitCast(@as(isize, -2147483647));
    var value: u32 = undefined;
    var size: u32 = @sizeOf(u32);
    if (RegGetValueW(user, wide(path), wide(key), 0x10, null, &value, &size) != 0) return null;
    return value;
}

pub fn theme() p.Theme {
    const personalize = "Software\\Microsoft\\Windows\\CurrentVersion\\Themes\\Personalize";
    const app = setting(personalize, "AppsUseLightTheme") == 0;
    const system = if (setting(personalize, "SystemUsesLightTheme")) |value| value == 0 else app;
    return .{ .app = app, .system = system };
}

fn module(comptime file: Bytes, comptime Api: type) !Api {
    const dll = LoadLibraryExW(wide(file), null, 0x800) orelse return error.Unavailable;
    errdefer _ = FreeLibrary(dll);
    var api: Api = undefined;
    api.dll = dll;
    inline for (comptime std.meta.fieldNames(Api)) |name| {
        if (comptime !std.mem.eql(u8, name, "dll")) {
            const symbol = GetProcAddress(dll, name) orelse return error.Unavailable;
            @field(api, name) = @ptrCast(@alignCast(symbol));
        }
    }
    return api;
}

pub const Source = struct {
    setup: ?Setup,
    screen: ?Screen,

    pub fn init() Source {
        return .{
            .setup = module("setupapi.dll", Setup) catch null,
            .screen = Screen.init() catch null,
        };
    }

    pub fn deinit(self: *Source) void {
        if (self.setup) |setup| _ = FreeLibrary(setup.dll);
        if (self.screen) |*screen| screen.deinit();
    }

    pub fn snapshot(self: *Source, _: std.Io, a: Allocator) p.Snapshot {
        var state: SystemPower = undefined;
        return .{
            .battery = if (GetSystemPowerStatus(&state) != 0) power(state) else null,
            .display = if (self.screen != null) Screen.active() else null,
            .theme = theme(),
            .tablet = setting("Software\\Microsoft\\Windows\\CurrentVersion\\ImmersiveShell", "TabletMode") == 1,
            .devices = if (self.setup) |*setup| setup.devices(a) catch null else null,
        };
    }
};

const Screen = struct {
    const Api = struct {
        dll: Module,
        PowerSettingRegisterNotification: *const fn (*const Guid, u32, *const Subscription, *?win.HANDLE) callconv(.winapi) u32,
        PowerSettingUnregisterNotification: *const fn (win.HANDLE) callconv(.winapi) u32,
    };
    const Change = extern struct { guid: Guid, length: u32, value: u32 };
    const Subscription = extern struct {
        callback: *const fn (*Flag, u32, ?*const Change) callconv(.winapi) u32 = changed,
        context: *Flag,
    };
    const Flag = std.atomic.Value(u8);

    // A resident process has one Ghost. Callbacks see only static atomics,
    // never the worker, its stack, a window handle or any session pointers.
    var display: Flag = .init(2);
    var lid: Flag = .init(2);
    const subscriptions = [_]Subscription{ .{ .context = &display }, .{ .context = &lid } };
    const settings = [_]Guid{
        Guid.parse("{6fe69556-704a-47a0-8f24-c28d936fda47}"), // GUID_CONSOLE_DISPLAY_STATE
        Guid.parse("{ba3e0f4d-b817-4094-a2d1-d56379e6a0f3}"), // GUID_LIDSWITCH_STATE_CHANGE
    };
    api: Api,
    handles: [2]?win.HANDLE = @splat(null),

    fn changed(flag: *Flag, kind: u32, event: ?*const Change) callconv(.winapi) u32 {
        const change = event orelse return 0;
        if (kind == 0x8013 and change.length == 4)
            flag.store(@intFromBool(change.value != 0), .monotonic);
        return 0;
    }

    fn active() ?bool {
        const panel = display.load(.monotonic);
        const opened = lid.load(.monotonic);
        if (panel == 2 and opened == 2) return null;
        return panel != 0 and opened != 0;
    }

    fn init() !Screen {
        var result: Screen = .{ .api = try module("powrprof.dll", Api) };
        for (&settings, &subscriptions, &result.handles) |*guid, *subscription, *handle| {
            if (result.api.PowerSettingRegisterNotification(guid, 2, subscription, handle) != 0) handle.* = null;
        }
        return result;
    }

    fn deinit(self: *Screen) void {
        for (self.handles) |handle| if (handle) |h| {
            _ = self.api.PowerSettingUnregisterNotification(h);
        };
        _ = FreeLibrary(self.api.dll);
    }
};

const Setup = struct {
    const Info = extern struct {
        size: u32 = @sizeOf(Info),
        class: Guid = undefined,
        instance: u32 = undefined,
        reserved: usize = undefined,
    };

    dll: Module,
    SetupDiGetClassDevsW: *const fn (?*const Guid, ?[*:0]const u16, ?win.HANDLE, u32) callconv(.winapi) win.HANDLE,
    SetupDiEnumDeviceInfo: *const fn (win.HANDLE, u32, *Info) callconv(.winapi) i32,
    SetupDiGetDeviceRegistryPropertyW: *const fn (win.HANDLE, *Info, u32, ?*u32, *anyopaque, u32, ?*u32) callconv(.winapi) i32,
    SetupDiDestroyDeviceInfoList: *const fn (win.HANDLE) callconv(.winapi) i32,

    fn text(self: *Setup, a: Allocator, list: win.HANDLE, info: *Info, key: u32) !Bytes {
        var buf: [512]u16 = undefined;
        var size: u32 = undefined;
        var kind: u32 = undefined;
        if (self.SetupDiGetDeviceRegistryPropertyW(list, info, key, &kind, &buf, @sizeOf(@TypeOf(buf)), &size) == 0 or kind != 1) return "";
        const value = std.mem.sliceTo(buf[0 .. size / 2], 0);
        return std.unicode.utf16LeToUtf8Alloc(a, value) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => "",
        };
    }

    fn devices(self: *Setup, a: Allocator) ![]const p.Device {
        // DIGCF_PRESENT | DIGCF_ALLCLASSES; use the physical device object
        // path rather than a hardware instance ID (which can contain serials).
        const list = self.SetupDiGetClassDevsW(null, null, null, 6);
        if (list == win.INVALID_HANDLE_VALUE) return error.EnumerationFailed;
        defer _ = self.SetupDiDestroyDeviceInfoList(list);
        var items: std.ArrayList(p.Device) = .empty;
        var index: u32 = 0;
        var info: Info = .{};
        while (self.SetupDiEnumDeviceInfo(list, index, &info) != 0) : (index += 1) {
            var caps: u32 = 0;
            if (self.SetupDiGetDeviceRegistryPropertyW(list, &info, 0xf, null, &caps, 4, null) == 0 or caps & 4 == 0) continue; // CM_DEVCAP_REMOVABLE
            const file = try self.text(a, list, &info, 0xe);
            if (file.len == 0) continue;
            if (items.items.len == p.max_devices) return error.TooManyDevices;
            const name = try self.text(a, list, &info, 0xc);
            try items.append(a, .{
                .file = file,
                .name = if (name.len > 0) name else try self.text(a, list, &info, 0),
                .maker = try self.text(a, list, &info, 0xb),
                .kind = try self.text(a, list, &info, 7),
            });
        }
        if (win.GetLastError() != .NO_MORE_ITEMS) return error.EnumerationFailed;
        return items.items;
    }
};

extern "kernel32" fn GetSystemPowerStatus(*SystemPower) callconv(.winapi) i32;
extern "advapi32" fn RegGetValueW(usize, [*:0]const u16, [*:0]const u16, u32, ?*u32, *u32, *u32) callconv(.winapi) i32;
extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?win.HANDLE, u32) callconv(.winapi) ?Module;
extern "kernel32" fn GetProcAddress(Module, [*:0]const u8) callconv(.winapi) ?win.FARPROC;
extern "kernel32" fn FreeLibrary(Module) callconv(.winapi) i32;

test "Windows unknown flags are not charging or removed and battery time uses the documented sentinel" {
    const unknown = power(.{ .line = 255, .flags = 255, .percent = 255, .saving = 0, .seconds = 0xffffffff, .full = 0xffffffff });
    try testing.expect(unknown == null);
    // AC and percentage may still be available when Windows cannot decide
    // whether charging has stopped or a battery was removed.
    const partial = power(.{ .line = 1, .flags = 255, .percent = 30, .saving = 0, .seconds = 0xffffffff, .full = 0xffffffff }).?;
    try testing.expect(partial.percent == 30 and partial.present and !partial.charging_known);
    const backup = power(.{ .line = 2, .flags = 1, .percent = 80, .saving = 1, .seconds = 60, .full = 100 }).?;
    try testing.expect(backup.source == .backup and backup.saving and !backup.charging and backup.seconds == 60);
    const charging = power(.{ .line = 1, .flags = 10, .percent = 30, .saving = 0, .seconds = 0xffffffff, .full = 0xffffffff }).?;
    try testing.expect(charging.present and charging.charging and charging.seconds == null);
    const removed = power(.{ .line = 1, .flags = 128, .percent = 0, .saving = 0, .seconds = 0, .full = 0 }).?;
    try testing.expect(!removed.present and removed.percent == null and removed.seconds == null);
}
