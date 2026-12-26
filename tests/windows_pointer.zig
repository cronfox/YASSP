//! Run on an isolated desktop after the pointer fixture's preview reports ready.
const std = @import("std");
const Wide = [*:0]const u16;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

pub fn main() u8 {
    run() catch |err| {
        std.debug.print("Windows pointer: {s}\n", .{@errorName(err)});
        return 1;
    };
    return 0;
}

fn run() !void {
    var guard: [2]u16 = undefined;
    if (GetEnvironmentVariableW(wide("YASSP_TEST_DISPLAY"), &guard, guard.len) != 1 or guard[0] != '1')
        return error.RequiresIsolatedTestDisplay;
    if (SetThreadDpiAwarenessContext(-3) == 0) return error.DpiAwarenessFailed;
    // This private desktop contains one preview. Its caption is localizable.
    const preview = FindWindowW(wide("YASSP.Surface"), null);
    if (preview == 0) return error.MissingPreview;

    // A BUTTON can focus itself and capture on mouse-down. The witness
    // must neither rise above the preview nor capture the matching up.
    const witness = WindowClass{ .instance = GetModuleHandleW(null) orelse return error.MissingModule };
    if (RegisterClassW(&witness) == 0) return error.RegistrationFailed;
    defer _ = UnregisterClassW(witness.name, witness.instance);
    const no_activate = 0x08000000;
    const popup = 0x80000000;
    const underlay = CreateWindowExW(no_activate, witness.name, null, popup, 0, 0, 0, 0, 0, null, witness.instance, null);
    if (underlay == 0) return error.MissingUnderlay;
    defer _ = DestroyWindow(underlay);

    // Order synchronously: the preview pumps messages on a different thread.
    // An asynchronous raise could run after positioning the witness.
    const topmost = std.math.maxInt(usize);
    const reorder = 0x0013; // SWP_NOACTIVATE | SWP_NOMOVE | SWP_NOSIZE
    if (SetWindowPos(preview, topmost, 0, 0, 0, 0, reorder) == 0) return error.PositionFailed;
    defer _ = SetWindowPos(preview, topmost - 1, 0, 0, 0, 0, reorder); // HWND_NOTOPMOST
    try exercise(preview, underlay, 240, 160, 70, 120, 80);
    if (PostMessageW(preview, 0x0102, '+', 0) == 0) return error.ZoomFailed; // WM_CHAR
    // Both points switch sides of the hole relative to an unscaled input map.
    try exercise(preview, underlay, 300, 200, 87, 180, 93);
}

fn exercise(preview: usize, underlay: usize, width: i32, height: i32, solid: i32, hole: i32, y: i32) !void {
    const deadline = GetTickCount64() + 2000;
    var rect: Rect = undefined;
    while (true) {
        if (GetWindowRect(preview, &rect) == 0) return error.PreviewExited;
        if (rect.right - rect.left == width and rect.bottom - rect.top == height) break;
        if (GetTickCount64() >= deadline) return error.WrongPreviewSize;
        Sleep(10);
    }
    // Keep the witness at the top of the normal band, not in the preview's
    // topmost band. HWND_TOP does not promote a regular window to topmost.
    if (SetWindowPos(underlay, 0, rect.left, rect.top, width, height, 0x0050) == 0) // SWP_NOACTIVATE | SWP_SHOWWINDOW
        return error.PositionFailed;
    // Hidden or non-overlapping windows can sit between the two HWNDs in
    // global Z order. Only the actual targets at these two points matter.
    const body = Point{ .x = rect.left + solid, .y = rect.top + y };
    const gap = Point{ .x = rect.left + hole, .y = rect.top + y };
    while (WindowFromPoint(body) != preview or WindowFromPoint(gap) != underlay) {
        if (GetTickCount64() >= deadline) {
            std.debug.print("Windows pointer: {d}x{d} body={x} expected={x}, hole={x} expected={x}\n", .{
                width, height, WindowFromPoint(body), preview, WindowFromPoint(gap), underlay,
            });
            return error.StackNotReady;
        }
        Sleep(10);
    }
    std.debug.print("Windows pointer: {d}x{d}\n", .{ width, height });
    try click(preview, underlay, rect, body, gap, false);
    try click(preview, underlay, rect, body, gap, true);
}

fn click(preview: usize, underlay: usize, rect: Rect, body: Point, gap: Point, through: bool) !void {
    const point = if (through) gap else body;
    errdefer std.debug.print("  expected ({d},{d}) -> {s}\n", .{ point.x, point.y, if (through) "underlay" else "preview" });
    const thread = GetWindowThreadProcessId(preview, null);
    if (thread == 0) return error.PreviewExited;
    var cursor: Point = undefined;
    if (SetCursorPos(point.x, point.y) == 0 or GetCursorPos(&cursor) == 0 or
        !std.meta.eql(point, cursor)) return error.WrongCursorPosition;

    const down = 0x0002;
    const up = 0x0004;
    mouse_event(down, 0, 0, 0, 0);
    var held = true;
    defer if (held) mouse_event(up, 0, 0, 0, 0);
    const deadline = GetTickCount64() + 2000;
    while (GetTickCount64() < deadline) {
        var current: Rect = undefined;
        if (IsWindowVisible(preview) == 0 or IsWindowVisible(underlay) == 0) return error.HiddenWindow;
        if (GetWindowRect(preview, &current) == 0 or !std.meta.eql(current, rect)) return error.PreviewMoved;
        if (WindowFromPoint(body) != preview or WindowFromPoint(gap) != underlay) {
            std.debug.print("  body={x} expected={x}, hole={x} expected={x}, held={}\n", .{
                WindowFromPoint(body), preview, WindowFromPoint(gap), underlay, held,
            });
            return error.LostWindowStack;
        }
        var msg: Message = undefined;
        if (PeekMessageW(&msg, 0, 0, 0, 1) != 0) { // PM_REMOVE
            _ = DispatchMessageW(&msg);
            if (msg.message == 0x0201 or msg.message == 0x0202) { // WM_LBUTTONDOWN / WM_LBUTTONUP
                if (!through) return error.OpaqueClickLeaked;
                if (msg.hwnd != underlay or msg.pt.x != cursor.x or msg.pt.y != cursor.y or
                    held != (msg.message == 0x0201)) return error.WrongUnderlayClick;
                if (!held) return;
                mouse_event(up, 0, 0, 0, 0);
                held = false;
            }
            continue;
        }
        // A press on the opaque caption starts native drag capture. Require
        // positive evidence of the press, not just silence from the underlay.
        var info: GuiThreadInfo = undefined;
        info.size = @sizeOf(GuiThreadInfo);
        if (GetGUIThreadInfo(thread, &info) == 0) return error.PreviewThreadLost;
        if (info.hwndCapture == preview) {
            if (through) return error.HoleCapturedByPreview;
            if (held) {
                mouse_event(up, 0, 0, 0, 0);
                held = false;
            }
        } else if (!held and !through) return;
        Sleep(10);
    }
    return if (through) error.UnderlayClickTimeout else error.PreviewCaptureTimeout;
}

fn witnessProc(hwnd: usize, msg: u32, wp: usize, lp: isize) callconv(.winapi) isize {
    if (msg == 0x0021) return 3; // WM_MOUSEACTIVATE: MA_NOACTIVATE, keep the click
    return DefWindowProcW(hwnd, msg, wp, lp);
}

const WindowClass = extern struct {
    style: u32 = 0,
    proc: *const @TypeOf(witnessProc) = witnessProc,
    class_extra: i32 = 0,
    window_extra: i32 = 0,
    instance: *anyopaque,
    icon: ?*anyopaque = null,
    cursor: ?*anyopaque = null,
    brush: ?*anyopaque = null,
    menu: ?Wide = null,
    name: Wide = wide("YASSP.PointerWitness"),
};

const Point = extern struct { x: i32, y: i32 };
const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
const Message = extern struct {
    hwnd: usize,
    message: u32,
    wparam: usize,
    lparam: isize,
    time: u32,
    pt: Point,
    reserved: u32,
};
const GuiThreadInfo = extern struct {
    size: u32,
    flags: u32,
    active: usize,
    focus: usize,
    hwndCapture: usize,
    menu_owner: usize,
    move_size: usize,
    caret: usize,
    caret_rect: Rect,
};

extern "kernel32" fn GetModuleHandleW(?Wide) callconv(.winapi) ?*anyopaque;
extern "user32" fn RegisterClassW(*const WindowClass) callconv(.winapi) u16;
extern "user32" fn UnregisterClassW(Wide, *anyopaque) callconv(.winapi) i32;
extern "user32" fn DefWindowProcW(usize, u32, usize, isize) callconv(.winapi) isize;
extern "kernel32" fn GetEnvironmentVariableW(Wide, [*]u16, u32) callconv(.winapi) u32;
extern "kernel32" fn GetTickCount64() callconv(.winapi) u64;
extern "kernel32" fn Sleep(u32) callconv(.winapi) void;
extern "user32" fn SetThreadDpiAwarenessContext(isize) callconv(.winapi) isize;
extern "user32" fn FindWindowW(Wide, ?Wide) callconv(.winapi) usize;
extern "user32" fn CreateWindowExW(u32, Wide, ?Wide, u32, i32, i32, i32, i32, usize, ?*anyopaque, ?*anyopaque, ?*anyopaque) callconv(.winapi) usize;
extern "user32" fn DestroyWindow(usize) callconv(.winapi) i32;
extern "user32" fn GetWindowRect(usize, *Rect) callconv(.winapi) i32;
extern "user32" fn SetWindowPos(usize, usize, i32, i32, i32, i32, u32) callconv(.winapi) i32;
extern "user32" fn IsWindowVisible(usize) callconv(.winapi) i32;
extern "user32" fn WindowFromPoint(Point) callconv(.winapi) usize;
extern "user32" fn GetWindowThreadProcessId(usize, ?*u32) callconv(.winapi) u32;
extern "user32" fn GetGUIThreadInfo(u32, *GuiThreadInfo) callconv(.winapi) i32;
extern "user32" fn SetCursorPos(i32, i32) callconv(.winapi) i32;
extern "user32" fn GetCursorPos(*Point) callconv(.winapi) i32;
extern "user32" fn mouse_event(u32, u32, u32, u32, usize) callconv(.winapi) void;
extern "user32" fn PostMessageW(usize, u32, usize, isize) callconv(.winapi) i32;
extern "user32" fn PeekMessageW(*Message, usize, u32, u32, u32) callconv(.winapi) i32;
extern "user32" fn DispatchMessageW(*const Message) callconv(.winapi) isize;
