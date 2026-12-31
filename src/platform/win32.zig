//! Shared Windows runtime detection, USER32 types and DirectSSTP message-window ABI.
const std = @import("std");
const win = std.os.windows;
const Handle = win.HANDLE;
const Wide = [*:0]const u16;
const Proc = *const fn (usize, u32, usize, isize) callconv(.winapi) isize;

pub fn wineNtdll() ?Handle {
    const module = GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("ntdll.dll")) orelse return null;
    return if (GetProcAddress(module, "wine_get_version") != null) module else null;
}

const WindowClass = extern struct {
    style: u32 = 0,
    procedure: Proc,
    class_extra: i32 = 0,
    window_extra: i32 = @sizeOf(usize),
    instance: Handle,
    icon: ?Handle = null,
    cursor: ?Handle = null,
    brush: ?Handle = null,
    menu: ?Wide = null,
    name: Wide,
};

pub const Message = extern struct {
    hwnd: usize,
    message: u32,
    wparam: usize,
    lparam: isize,
    time: u32,
    x: i32,
    y: i32,
    reserved: u32,
};

const LastInput = extern struct { size: u32 = @sizeOf(LastInput), tick: u32 = 0 };
extern "user32" fn GetLastInputInfo(*LastInput) callconv(.winapi) i32;

pub fn idleSeconds() ?u64 {
    var input: LastInput = .{};
    if (GetLastInputInfo(&input) == 0) return null;
    const tick: u32 = @truncate(GetTickCount64());
    return (tick -% input.tick) / 1000;
}

pub const wm_copydata = 0x004a;
pub const wm_close = 0x0010;
pub const wm_quit = 0x0012;
pub const pm_remove = 0x0001;
pub const qs_allinput = 0x04ff;
pub const qs_sendmessage = 0x0040;
pub const mwmo_inputavailable = 0x0004;
pub const smto_block = 0x0001;
pub const smto_abortifhung = 0x0002;
pub const wait_timeout = 258;
pub const wait_abandoned = 128;
pub const file_map_write = 2;
pub const file_map_read = 4;
pub const page_readwrite = 4;
pub const synchronize = 0x00100000;
pub const mutex_modify_state = 1;
pub const semaphore_modify_state = 2;

pub fn createWindow(procedure: Proc, state: *anyopaque) !usize {
    const class = WindowClass{
        .instance = GetModuleHandleW(null) orelse return error.ModuleHandleUnavailable,
        .name = std.unicode.utf8ToUtf16LeStringLiteral("YASSP.DirectSSTP"),
        .procedure = procedure,
    };
    if (RegisterClassW(&class) == 0 and win.GetLastError() != .CLASS_ALREADY_EXISTS)
        return error.WindowClassRegistrationFailed;
    const hwnd_message = @as(usize, @bitCast(@as(isize, -3)));
    const hwnd = CreateWindowExW(0, class.name, null, 0, 0, 0, 0, 0, hwnd_message, null, class.instance, null);
    if (hwnd == 0) return error.WindowCreationFailed;
    errdefer _ = DestroyWindow(hwnd);
    _ = setWindowLong(hwnd, 0, @intFromPtr(state));
    if (getWindowLong(hwnd, 0) != @intFromPtr(state)) return error.WindowCreationFailed;
    return hwnd;
}

const setWindowLong = if (@sizeOf(usize) == 4) SetWindowLongW else SetWindowLongPtrW;
pub const getWindowLong = if (@sizeOf(usize) == 4) GetWindowLongW else GetWindowLongPtrW;
extern "user32" fn SetWindowLongW(usize, i32, usize) callconv(.winapi) usize;
extern "user32" fn SetWindowLongPtrW(usize, i32, usize) callconv(.winapi) usize;
extern "user32" fn GetWindowLongW(usize, i32) callconv(.winapi) usize;
extern "user32" fn GetWindowLongPtrW(usize, i32) callconv(.winapi) usize;
extern "user32" fn RegisterClassW(*const WindowClass) callconv(.winapi) u16;
extern "user32" fn CreateWindowExW(u32, Wide, ?Wide, u32, i32, i32, i32, i32, usize, ?Handle, Handle, ?*anyopaque) callconv(.winapi) usize;
pub extern "user32" fn DestroyWindow(usize) callconv(.winapi) i32;
pub extern "user32" fn IsWindow(usize) callconv(.winapi) i32;
pub extern "user32" fn DefWindowProcW(usize, u32, usize, isize) callconv(.winapi) isize;
pub extern "user32" fn GetMessageW(*Message, usize, u32, u32) callconv(.winapi) i32;
pub extern "user32" fn DispatchMessageW(*const Message) callconv(.winapi) isize;
pub extern "user32" fn PeekMessageW(*Message, usize, u32, u32, u32) callconv(.winapi) i32;
pub extern "user32" fn PostQuitMessage(i32) callconv(.winapi) void;
pub extern "user32" fn SendMessageTimeoutW(usize, u32, usize, isize, u32, u32, ?*usize) callconv(.winapi) isize;
pub extern "user32" fn MsgWaitForMultipleObjectsEx(u32, ?[*]const Handle, u32, u32, u32) callconv(.winapi) u32;
extern "kernel32" fn GetModuleHandleW(?Wide) callconv(.winapi) ?Handle;
extern "kernel32" fn GetProcAddress(Handle, [*:0]const u8) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
pub extern "kernel32" fn CreateEventW(?*anyopaque, i32, i32, ?Wide) callconv(.winapi) ?Handle;
pub extern "kernel32" fn OpenEventW(u32, i32, Wide) callconv(.winapi) ?Handle;
pub extern "kernel32" fn SetEvent(Handle) callconv(.winapi) i32;
pub extern "kernel32" fn CreateMutexW(?*anyopaque, i32, Wide) callconv(.winapi) ?Handle;
pub extern "kernel32" fn OpenMutexW(u32, i32, Wide) callconv(.winapi) ?Handle;
pub extern "kernel32" fn ReleaseMutex(Handle) callconv(.winapi) i32;
pub extern "kernel32" fn CreateSemaphoreW(?*anyopaque, i32, i32, ?Wide) callconv(.winapi) ?Handle;
pub extern "kernel32" fn OpenSemaphoreW(u32, i32, Wide) callconv(.winapi) ?Handle;
pub extern "kernel32" fn ReleaseSemaphore(Handle, i32, ?*i32) callconv(.winapi) i32;
pub extern "kernel32" fn WaitForSingleObject(Handle, u32) callconv(.winapi) u32;
pub extern "kernel32" fn WaitForMultipleObjects(u32, [*]const Handle, i32, u32) callconv(.winapi) u32;
pub extern "kernel32" fn CreateFileMappingW(Handle, ?*anyopaque, u32, u32, u32, Wide) callconv(.winapi) ?Handle;
pub extern "kernel32" fn OpenFileMappingW(u32, i32, Wide) callconv(.winapi) ?Handle;
pub extern "kernel32" fn MapViewOfFile(Handle, u32, u32, u32, usize) callconv(.winapi) ?*anyopaque;
pub extern "kernel32" fn UnmapViewOfFile(*const anyopaque) callconv(.winapi) i32;
pub extern "kernel32" fn AcquireSRWLockExclusive(*usize) callconv(.winapi) void;
pub extern "kernel32" fn ReleaseSRWLockExclusive(*usize) callconv(.winapi) void;
pub extern "kernel32" fn GetACP() callconv(.winapi) u32;
pub extern "kernel32" fn WideCharToMultiByte(u32, u32, [*]const u16, i32, ?[*]u8, i32, ?[*]const u8, ?*i32) callconv(.winapi) i32;
