//! Native per-pixel-alpha Surface preview and resident Shell/Balloon windows.
const std = @import("std");
const t = @import("../live_types.zig");
const geometry = @import("../desktop/screen.zig");
const lang = @import("../i18n.zig");
const interaction = @import("../input/interaction.zig");
const model = @import("../surface/model.zig");
const win = std.os.windows;
const user = @import("../platform/win32.zig");
const OsSource = @import("../platform/os_windows.zig").Source;
const power = @import("../platform/power_windows.zig");
const ole = @import("win32_drop.zig");
const menu = @import("../menu/wx.zig");
const wx = @import("../ui/wx.zig");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

const common = @import("common.zig");
const feedback = @import("feedback.zig");
const groups = @import("../desktop/window_groups.zig");
const Size = common.Size;
const Point = common.Point;
const Zoom = common.Zoom;
const View = common.View(.exact);

const NativeSize = extern struct { width: i32, height: i32 };
const Rect = extern struct {
    left: i32,
    top: i32,
    right: i32,
    bottom: i32,

    fn area(self: Rect) common.Rect {
        return .{ .x = self.left, .y = self.top, .w = self.right - self.left, .h = self.bottom - self.top };
    }

    fn desktop(self: Rect) t.Area {
        return .{ .x = self.left, .y = self.top, .w = self.right - self.left, .h = self.bottom - self.top };
    }

    fn from(r: common.Rect) Rect {
        return .{ .left = r.x, .top = r.y, .right = r.x +| r.w, .bottom = r.y +| r.h };
    }

    fn clips(work: Rect, bounds: Rect) bool {
        return bounds.left < work.left or bounds.top < work.top or
            bounds.right > work.right or bounds.bottom > work.bottom;
    }
};
const MonitorInfo = extern struct {
    size: u32 = @sizeOf(MonitorInfo),
    monitor: Rect = undefined,
    work: Rect = undefined,
    flags: u32 = undefined,

    fn query(monitor: ?win.HANDLE) !MonitorInfo {
        var info = MonitorInfo{};
        if (GetMonitorInfoW(monitor orelse return error.WindowPositionFailed, &info) == 0) return error.WindowPositionFailed;
        return info;
    }

    fn contains(self: *const MonitorInfo, p: Point) bool {
        return p.x >= self.monitor.left and p.x < self.monitor.right and
            p.y >= self.monitor.top and p.y < self.monitor.bottom;
    }
};

fn diagnosticHandle(handle: ?win.HANDLE) ?win.HANDLE {
    return if (handle == win.INVALID_HANDLE_VALUE) null else handle;
}

fn reportWindow(io: std.Io, comptime mode: []const u8, image: model.Bitmap) void {
    // A GUI launch may not have standard handles. Never let a missing or
    // closed diagnostic stream tear down an already visible window.
    const handle = diagnosticHandle(GetStdHandle(0xfffffff4)) orelse return; // STD_ERROR_HANDLE
    const stderr: std.Io.File = .{ .handle = handle, .flags = .{ .nonblocking = false } };
    common.announce(io, stderr, mode, "windows", Size.from(image));
}

// One pair per class, shared by its windows. Load distinct sizes from the
// executable: LR_SHARED can return the first cached size for both requests.
const WindowIcons = struct {
    instance: win.HANDLE,
    japanese: bool,
    dark: bool,
    big: ?win.HICON,
    small: ?win.HICON,
    theme_changed: bool = false,

    fn init(instance: win.HANDLE, japanese: bool, dark: bool) WindowIcons {
        // Resource IDs 1/2 are black; 3/4 are white for a dark taskbar.
        const normal: usize = if (dark) 3 else 1;
        const id = normal + @intFromBool(japanese);
        return .{
            .instance = instance,
            .japanese = japanese,
            .dark = dark,
            .big = LoadImageW(instance, @ptrFromInt(id), 1, GetSystemMetrics(11), GetSystemMetrics(12), 0),
            .small = LoadImageW(instance, @ptrFromInt(id), 1, GetSystemMetrics(49), GetSystemMetrics(50), 0),
        };
    }

    fn deinit(self: WindowIcons) void {
        if (self.big) |icon| _ = DestroyIcon(icon);
        if (self.small) |icon| _ = DestroyIcon(icon);
    }

    fn apply(self: *const WindowIcons, hwnd: usize) void {
        _ = SendMessageW(hwnd, 0x0080, 1, @bitCast(@intFromPtr(self.big))); // WM_SETICON, ICON_BIG
        _ = SendMessageW(hwnd, 0x0080, 0, @bitCast(@intFromPtr(self.small))); // ICON_SMALL
    }

    fn refresh(self: *WindowIcons, hwnd: usize, others: []const *Part) void {
        const japanese = lang.japanese();
        const dark = if (self.theme_changed) power.theme().system else self.dark;
        self.theme_changed = false;
        if (japanese == self.japanese and dark == self.dark) return;
        // The resident owns a separate wx bridge for popups and scale dialogs.
        if (japanese != self.japanese) wx.refreshIcons();

        const old = self.*;
        defer old.deinit();
        self.* = init(self.instance, japanese, dark);
        _ = setClassLong(hwnd, -14, @intFromPtr(self.big)); // GCLP_HICON
        _ = setClassLong(hwnd, -34, @intFromPtr(self.small)); // GCLP_HICONSM
        self.apply(hwnd);
        for (others) |part| self.apply(part.hwnd);
    }
};

const Preview = struct {
    image: *const model.Bitmap,
    icons: *WindowIcons,
};

pub fn show(io: std.Io, gpa: std.mem.Allocator, image: model.Bitmap) !void {
    // One source pixel is one physical pixel, even after moving between monitors.
    const previous = SetThreadDpiAwarenessContext(-3); // PER_MONITOR_AWARE
    if (previous == 0) return error.DpiAwarenessFailed;
    defer _ = SetThreadDpiAwarenessContext(previous);

    const instance = GetModuleHandleW(null) orelse return error.ModuleHandleUnavailable;
    var icons = WindowIcons.init(instance, lang.japanese(), power.theme().system);
    defer icons.deinit();
    const class = WindowClass{
        .instance = instance,
        .icon = icons.big,
        .small_icon = icons.small,
        .cursor = LoadCursorW(null, @ptrFromInt(32512)), // IDC_ARROW
    };
    if (RegisterClassExW(&class) == 0) return error.WindowClassRegistrationFailed;
    defer _ = UnregisterClassW(class.name, class.instance);

    const size = Size.from(image);
    const width: i32 = @intCast(size.w);
    const height: i32 = @intCast(size.h);
    const x = @divFloor(GetSystemMetrics(0) - width, 2);
    const y = @divFloor(GetSystemMetrics(1) - height, 2);
    const layered = 0x00080000;
    const popup = 0x80000000;
    const title = try std.unicode.utf8ToUtf16LeAllocZ(gpa, lang.text(.surface_title));
    defer gpa.free(title);
    const hwnd = CreateWindowExW(layered, class.name, title.ptr, popup, x, y, width, height, 0, null, class.instance, null);
    if (hwnd == 0) return error.WindowCreationFailed;
    defer _ = user.DestroyWindow(hwnd);
    const preview = Preview{ .image = &image, .icons = &icons };
    _ = setWindowLong(hwnd, 0, @intFromPtr(&preview));
    if (user.getWindowLong(hwnd, 0) != @intFromPtr(&preview)) return error.WindowCreationFailed;
    icons.apply(hwnd);

    try present(hwnd, image, size);
    _ = ShowWindow(hwnd, 5); // SW_SHOW
    reportWindow(io, "preview", image);

    var zoom: Zoom = .{};
    var wheel: i32 = 0;
    var msg: user.Message = undefined;
    while (true) {
        switch (user.GetMessageW(&msg, 0, 0, 0)) {
            -1 => return error.GetMessageFailed,
            0 => return,
            else => {},
        }
        const action: ?Zoom.Action = switch (msg.message) {
            0x0100 => if (msg.wparam == 0x1b) return else null, // WM_KEYDOWN, Escape
            0x0102 => Zoom.key(msg.wparam), // WM_CHAR, including translated keypad keys
            0x020a => wheelZoom(&wheel, signedWord(msg.wparam >> 16)), // WM_MOUSEWHEEL
            else => null,
        };
        if (action) |change| {
            const next = zoom.resize(size, change) orelse continue;
            try present(hwnd, image, next);
        } else {
            _ = TranslateMessage(&msg);
            _ = user.DispatchMessageW(&msg);
        }
    }
}

fn wheelSteps(remainder: *i32, delta: i16) i32 {
    remainder.* += delta;
    const steps = @divTrunc(remainder.*, 120);
    remainder.* = @rem(remainder.*, 120);
    return steps;
}

fn wheelZoom(remainder: *i32, delta: i16) ?Zoom.Action {
    const steps = wheelSteps(remainder, delta);
    return if (steps == 0) null else .{ .steps = steps };
}

fn procedure(hwnd: usize, msg: u32, wp: usize, lp: isize) callconv(.winapi) isize {
    switch (msg) {
        user.wm_close => {
            user.PostQuitMessage(0);
            return 0;
        },
        0x0006, 0x001a, 0x031a => { // WM_ACTIVATE / WM_SETTINGCHANGE / WM_THEMECHANGED
            const data = user.getWindowLong(hwnd, 0);
            if (data != 0 and (msg != 0x0006 or wp & 0xffff != 0)) {
                const preview: *const Preview = @ptrFromInt(data);
                preview.icons.theme_changed = true;
                preview.icons.refresh(hwnd, &.{});
            }
        },
        0x0084 => { // WM_NCHITTEST: native caption drag, never grab a transparent hole.
            const data = user.getWindowLong(hwnd, 0);
            var rect: Rect = undefined;
            if (data != 0 and GetWindowRect(hwnd, &rect) != 0) {
                const preview: *const Preview = @ptrFromInt(data);
                return if (hit(preview.image.*, rect, @bitCast(lp))) 2 else -1; // HTCAPTION / HTTRANSPARENT
            }
        },
        else => {},
    }
    return user.DefWindowProcW(hwnd, msg, wp, lp);
}

fn signedWord(word: usize) i16 {
    return @bitCast(@as(u16, @truncate(word)));
}

fn hit(image: model.Bitmap, rect: Rect, packed_point: usize) bool {
    const x = signedWord(packed_point) - rect.left;
    const y = signedWord(packed_point >> 16) - rect.top;
    const w = rect.right - rect.left;
    const h = rect.bottom - rect.top;
    if (x < 0 or y < 0 or x >= w or y >= h) return false;
    const view: View = .{ .image = image, .size = .{ .w = @intCast(w), .h = @intCast(h) } };
    return view.hit(.{ .x = x, .y = y });
}

// Use a coarse system region for inter-process dispatch; layered alpha and
// WM_NCHITTEST retain the exact silhouette. Wine's 1-bpp surface clip loses
// runs contained within one byte, even when their source is fully opaque.
fn clipRun(run: Rect) Rect {
    if (run.left >> 3 != (run.right - 1) >> 3) return run;
    var clip = run;
    const byte = run.left & ~@as(i32, 7);
    if (byte != 0 and run.left - byte <= byte + 8 - run.right) {
        clip.left = byte - 1;
    } else clip.right = byte + 9;
    return clip;
}
const RegionData = extern struct {
    size: u32 = @offsetOf(RegionData, "rects"),
    kind: u32 = 1, // RDH_RECTANGLES
    count: u32 = 0,
    bytes: u32 = 0,
    bounds: Rect = undefined,
    rects: [1024]Rect = undefined,

    fn appendRun(self: *RegionData, run: common.Rect) void {
        self.append(clipRun(Rect.from(run)));
    }

    fn append(self: *RegionData, r: Rect) void {
        if (self.count == 0) self.bounds = r;
        self.bounds.left = @min(self.bounds.left, r.left);
        self.bounds.right = @max(self.bounds.right, r.right);
        self.bounds.bottom = r.bottom;
        if (self.count != 0) {
            const last = &self.rects[self.count - 1];
            if (last.top == r.top and r.left <= last.right) {
                last.left = @min(last.left, r.left);
                last.right = @max(last.right, r.right);
                return;
            }
        }
        self.rects[self.count] = r;
        self.count += 1;
    }

    fn flush(self: *RegionData, dest: *anyopaque) !void {
        if (self.count == 0) return;
        self.bytes = self.count * @sizeOf(Rect);
        const batch = ExtCreateRegion(null, self.size + self.bytes, self) orelse return error.RegionCreationFailed;
        defer _ = DeleteObject(batch);
        if (CombineRgn(dest, dest, batch, 2) == 0) return error.RegionCreationFailed; // RGN_OR
        self.count = 0;
    }
};

fn shape(hwnd: usize, runs: *common.Runs) !void {
    const region = CreateRectRgn(0, 0, 0, 0) orelse return error.RegionCreationFailed;
    errdefer _ = DeleteObject(region);
    var data: RegionData = .{};
    while (runs.next()) |r| {
        data.appendRun(r);
        if (data.count == data.rects.len) try data.flush(region);
    }
    try data.flush(region);
    // Windows owns the region only after a successful SetWindowRgn.
    if (SetWindowRgn(hwnd, region, 0) == 0) return error.WindowRegionFailed;
}

fn present(hwnd: usize, image: model.Bitmap, size: Size) !void {
    var rect: Rect = undefined;
    if (GetWindowRect(hwnd, &rect) == 0) return error.WindowPositionFailed;
    const info = try MonitorInfo.query(MonitorFromWindow(hwnd, 2)); // MONITOR_DEFAULTTONEAREST
    var layer = try Layer.init();
    defer layer.deinit();
    const view = View{ .image = image, .size = size };
    _ = view.paint(try layer.buffer(size));
    try layer.upload(hwnd, info.work.area().place(rect.area().center(), size), false);
}

// Keep one selected DIB across typewriter and animation frames. The old
// pixels remain available for an exact region comparison until paint.
const Layer = struct {
    dc: win.HDC,
    stock: ?win.HANDLE = null,
    dib: ?win.HANDLE = null,
    size: Size = .{ .w = 0, .h = 0 },
    pixels: [*]u32 = undefined,

    fn init() !Layer {
        return .{ .dc = CreateCompatibleDC(null) orelse return error.DeviceContextFailed };
    }

    fn deinit(self: *Layer) void {
        if (self.stock) |stock| _ = SelectObject(self.dc, stock);
        if (self.dib) |dib| _ = DeleteObject(dib);
        _ = DeleteDC(self.dc);
    }

    fn resize(self: *Layer, size: Size) !void {
        const header = BitmapInfoHeader{ .width = @intCast(size.w), .height = -@as(i32, @intCast(size.h)) };
        var pixels: [*]u32 = undefined;
        const dib = CreateDIBSection(self.dc, &header, 0, &pixels, null, 0) orelse return error.BitmapCreationFailed;
        errdefer _ = DeleteObject(dib);
        const old = SelectObject(self.dc, dib) orelse return error.BitmapSelectionFailed;
        if (self.dib != null) {
            _ = DeleteObject(old);
        } else self.stock = old;
        self.dib = dib;
        self.pixels = pixels;
        self.size = size;
    }

    fn buffer(self: *Layer, size: Size) ![]u32 {
        if (!std.meta.eql(self.size, size)) try self.resize(size);
        return self.pixels[0 .. size.w * size.h];
    }

    fn upload(self: *Layer, hwnd: usize, position: ?Point, same_shape: bool) !void {
        const size = self.size;
        if (!same_shape) {
            var runs: common.Runs = .{ .pixels = self.pixels[0 .. size.w * size.h], .width = size.w };
            try shape(hwnd, &runs);
        }
        const native = NativeSize{ .width = @intCast(size.w), .height = @intCast(size.h) };
        const origin = Point{ .x = 0, .y = 0 };
        const blend = [4]u8{ 0, 0, 255, 1 }; // AC_SRC_OVER, full opacity, AC_SRC_ALPHA
        const target = if (position) |*point| point else null;
        if (UpdateLayeredWindow(hwnd, null, target, &native, self.dc, &origin, 0, &blend, 2) == 0)
            return error.LayeredWindowUpdateFailed;
    }
};

// HTTRANSPARENT only searches windows on this thread. Extra ink outside
// the Shell must therefore live on a separate mouse-transparent layered
// popup. Partition, rather than blend twice over a semitransparent edge.
fn firstSpill(pixels: []const u32, input: ?model.Bitmap) ?usize {
    const source = input orelse return null;
    for (pixels, source.pixels, 0..) |pixel, original, i| {
        if (original.a == 0 and pixel >> 24 != 0) return i;
    }
    return null;
}

fn splitSpill(pixels: []u32, input: model.Bitmap, ink: []u32, start: usize) void {
    @memset(ink[0..start], 0);
    for (pixels[start..], input.pixels[start..], ink[start..]) |*pixel, original, *extra| {
        extra.* = if (original.a == 0) pixel.* else 0;
        if (original.a == 0) pixel.* = 0;
    }
}

const CollisionInk = struct {
    hwnd: usize,
    layer: Layer,
    position: t.Point = .{},

    fn init(owner: *Part) !CollisionInk {
        const class = owner.app.class;
        // LAYERED | TRANSPARENT | NOACTIVATE | TOOLWINDOW. An owned popup
        // follows its Shell's minimize/topmost state and has no driver ID.
        const style = 0x00080000 | 0x00000020 | 0x08000000 | 0x00000080;
        const hwnd = CreateWindowExW(style, class.name, null, 0x80000000, 0, 0, 1, 1, owner.hwnd, null, class.instance, null);
        if (hwnd == 0) return error.WindowCreationFailed;
        errdefer _ = user.DestroyWindow(hwnd);
        return .{ .hwnd = hwnd, .layer = try Layer.init() };
    }

    fn deinit(self: *CollisionInk) void {
        _ = user.DestroyWindow(self.hwnd);
        self.layer.deinit();
    }
};

fn clientPoint(lp: usize) t.Point {
    return .{ .x = signedWord(lp), .y = signedWord(lp >> 16) };
}

// WM_XBUTTON* carries XBUTTON1/2 above the modifier and button state.
const Button = struct {
    button: u8,
    kind: @FieldType(t.Input, "kind"),

    fn decode(msg: u32, wp: usize) ?Button {
        const extra = msg >= 0x020b;
        const button: u8 = if (extra) switch (@as(u16, @truncate(wp >> 16))) {
            1 => 3,
            2 => 4,
            else => return null,
        } else @intCast((msg - 0x0201) / 3);
        const operation = if (extra) msg - 0x020b else (msg - 0x0201) % 3;
        return .{ .button = button, .kind = switch (operation) {
            0 => .down,
            1 => .up,
            2 => .double_click,
            else => unreachable,
        } };
    }
};

fn isTouch(extra: usize) bool {
    // MI_WP_SIGNATURE with the touch flag; pen and touchpad stay mouse.
    return extra & 0xffffff80 == 0xff515780;
}

const Mouse = struct {
    buttons: common.Buttons = .{},
    pending: ?Point = null,
    last: ?Point = null,
    drag_point: t.Point = undefined,

    fn press(self: *Mouse, button: u8, action: common.Press, screen: Point, point: t.Point) void {
        self.buttons.press(button, .{ .x = screen.x, .y = screen.y }, action);
        if (button == 0 and self.buttons.anchor != null) {
            self.drag_point = point;
            self.last = null;
        }
    }

    // Observe every threshold crossing, but only lay out the newest position.
    fn sample(self: *Mouse, screen: Point) bool {
        const started = self.buttons.move(.{ .x = screen.x, .y = screen.y });
        if (self.buttons.dragging) self.pending = screen;
        return started;
    }

    fn takeMotion(self: *Mouse) ?Point {
        const screen = self.pending orelse return null;
        self.pending = null;
        if (self.last) |last| if (std.meta.eql(last, screen)) return null;
        self.last = screen;
        return screen;
    }

    fn request(self: *const Mouse, screen: Point) t.Point {
        return .{ .x = screen.x -| self.drag_point.x, .y = screen.y -| self.drag_point.y };
    }
};

const Keys = struct {
    counts: [256]u32 = @splat(0),

    fn physical(vk: u8, lp: usize) u8 {
        // Both Shift keys have ordinary scan codes. Right Ctrl and Alt
        // share their left counterpart's code with the extended bit set.
        const extended = lp & (1 << 24) != 0;
        return switch (vk) {
            16 => if ((lp >> 16) & 0xff == 0x36) 161 else 160,
            17 => if (extended) 163 else 162,
            18 => if (extended) 165 else 164,
            else => vk,
        };
    }

    fn cancel(self: *Keys) bool {
        for (&self.counts) |count| {
            if (count == 0) continue;
            self.* = .{};
            return true;
        }
        return false;
    }

    fn down(self: *Keys, vk: u8, lp: usize) t.Input {
        // The low word is a batch count, not the total since key down.
        const side = physical(vk, lp);
        const count = &self.counts[side];
        // A held key may repeat here after focus moved from another app.
        // Its previous-state bit must not look like a fresh press.
        count.* = if (lp & (1 << 30) == 0) 1 else @max(1, count.*) +| @max(1, @as(u16, @truncate(lp)));
        return .{ .kind = .key, .key = interaction.keyName(vk), .vk = vk, .physical_vk = if (side != vk) side else 0, .repeat = count.* };
    }

    fn up(self: *Keys, vk: u8, lp: usize) ?t.Input {
        const side = physical(vk, lp);
        if (self.counts[side] == 0) return null;
        self.counts[side] = 0;
        return .{ .kind = .key, .key = interaction.keyName(vk), .vk = vk, .physical_vk = if (side != vk) side else 0, .key_up = true };
    }
};

const Text = struct {
    high: ?u16 = null,

    fn character(self: *Text, unit: u16, buf: *[4]u8) ?[]const u8 {
        const high = self.high;
        self.high = null;
        if (std.unicode.utf16IsHighSurrogate(unit)) {
            self.high = unit;
            return null;
        }
        if (unit < 32 or unit == 127) return null;
        const cp = if (std.unicode.utf16IsLowSurrogate(unit))
            std.unicode.utf16DecodeSurrogatePair(&.{ high orelse return null, unit }) catch return null
        else
            @as(u21, unit);
        return buf[0 .. std.unicode.utf8Encode(cp, buf) catch return null];
    }
};

// Sent notifications (including WM_CHAR generated synchronously by an IME)
// can arrive inside another Win32 call. Only the outer pump enters the driver.
// The procedure reads only the window's retained DIB, never a borrowed frame.
const deferred_char = 0x8000 + 0x0102; // WM_APP + WM_CHAR
const Signals = struct {
    cursor: win.HCURSOR,
    lifecycle: ?*OsSource = null,
    icons: *WindowIcons = undefined,
    layer: *const Layer = undefined,
    primary: bool = false,
    visible: bool = false,
    minimized: bool = false,
    observed: ?struct { rect: t.Area, clipped: bool, monitor: usize } = null,
    size_changes: usize = 0,
    focus_lost: ?usize = null,
    focused: bool = false,
    applying: bool = false,
    position: t.Point = .{},
    pending_move: ?t.Point = null,
    capture_changed: bool = false,
    work_changed: bool = false,
    display_changed: bool = false,
    dpi: ?struct { monitor: ?win.HANDLE, value: u32 } = null,
    close_requested: bool = false,
    modal: bool = false,
    failed: bool = false,

    fn cachedDpi(self: *const Signals, monitor: ?win.HANDLE) ?u32 {
        const dpi = self.dpi orelse return null;
        return if (dpi.monitor == monitor) dpi.value else null;
    }

    fn displayChange(self: *Signals, repaint: bool) void {
        self.observed = null;
        self.work_changed = true;
        self.dpi = null;
        // WM_DPICHANGED alone does not invalidate a physical-pixel DIB.
        // The driver decides which Balloons to repaint on the next tick.
        if (repaint) self.display_changed = true;
    }

    fn moved(self: *Signals, point: t.Point) void {
        if (self.applying or self.minimized or std.meta.eql(point, self.position)) return;
        self.position = point;
        self.pending_move = point;
    }

    fn resize(self: *Signals, minimized: bool) void {
        // Ignore WM_SIZE from our own repaints or switcher-style changes.
        // The remaining states alternate, so a count retains every transition.
        self.observed = null;
        if (self.applying or minimized == self.minimized) return;
        self.minimized = minimized;
        if (!minimized) self.display_changed = true;
        if (self.primary) self.size_changes += 1;
    }

    fn takeSize(self: *Signals) ?t.Input {
        if (self.size_changes == 0) return null;
        const minimized = if (self.size_changes % 2 == 1) self.minimized else !self.minimized;
        self.size_changes -= 1;
        return .{ .kind = if (minimized) .minimize else .restore };
    }
};

fn liveProcedure(hwnd: usize, msg: u32, wp: usize, lp: isize) callconv(.winapi) isize {
    const data = user.getWindowLong(hwnd, 0);
    if (data != 0) {
        const signals: *Signals = @ptrFromInt(data);
        switch (msg) {
            0x0084 => { // WM_NCHITTEST, including holes inside a clip byte.
                const layer = signals.layer;
                const xy: usize = @bitCast(lp);
                var p = Point{ .x = signedWord(xy), .y = signedWord(xy >> 16) };
                if (ScreenToClient(hwnd, &p) == 0 or p.x < 0 or p.y < 0 or
                    p.x >= layer.size.w or p.y >= layer.size.h) return -1;
                const i = @as(usize, @intCast(p.y)) * layer.size.w + @as(usize, @intCast(p.x));
                return if (layer.pixels[i] >> 24 == 0) -1 else 1;
            },
            0x0020 => { // WM_SETCURSOR: keep default behavior outside HTCLIENT.
                if (@as(u16, @truncate(@as(usize, @bitCast(lp)))) != 1)
                    return user.DefWindowProcW(hwnd, msg, wp, lp);
                _ = SetCursor(signals.cursor);
                return 1;
            },
            user.wm_close => {
                // A nested menu/file loop could swallow a reposted WM_CLOSE.
                // Wake its stop pulse and let the outer pump notify the Ghost.
                signals.close_requested = true;
                return 0;
            },
            0x0233 => { // WM_DROPFILES delivered inside a modal loop
                DragFinish(wp);
                return 0;
            },
            // Private posted messages can be swallowed by either modal loop.
            // Retain state here and consume it only from the desktop pump.
            // DefWindowProc turns WM_WINDOWPOSCHANGED into WM_MOVE and WM_SIZE.
            // Read the full desktop coordinates, not the truncated WM_MOVE words.
            0x0003 => {
                signals.observed = null;
                var rect: Rect = undefined;
                if (signals.visible and !signals.applying and IsIconic(hwnd) == 0 and GetWindowRect(hwnd, &rect) != 0)
                    signals.moved(.{ .x = rect.left, .y = rect.top });
            },
            0x0005 => signals.resize(wp == 1), // WM_SIZE
            0x0007 => signals.focused = true, // WM_SETFOCUS
            0x0218, 0x02b1 => {
                if (signals.lifecycle) |source| source.receive(msg, wp, user.GetTickCount64());
                return user.DefWindowProcW(hwnd, msg, wp, lp);
            },
            0x0008 => signals.focus_lost = wp, // WM_KILLFOCUS
            0x0215 => signals.capture_changed = true, // WM_CAPTURECHANGED
            0x031a => { // WM_THEMECHANGED
                signals.icons.theme_changed = true;
                return user.DefWindowProcW(hwnd, msg, wp, lp);
            },
            0x0018, 0x001a => { // WM_SHOWWINDOW / WM_SETTINGCHANGE (including work area)
                signals.observed = null;
                if (msg == 0x001a) {
                    signals.work_changed = true;
                    signals.icons.theme_changed = true;
                }
                // An owner opening/restoring must not undo an explicit script hide.
                if (msg == 0x0018 and wp != 0 and lp != 0 and !signals.visible) return 0;
                return user.DefWindowProcW(hwnd, msg, wp, lp);
            },
            0x007e, 0x02e0 => signals.displayChange(msg == 0x007e), // WM_DISPLAYCHANGE / WM_DPICHANGED
            0x0102 => { // WM_CHAR sent synchronously by an IME
                if (!signals.modal and PostMessageW(hwnd, deferred_char, wp, lp) == 0) signals.failed = true;
            },
            else => return user.DefWindowProcW(hwnd, msg, wp, lp),
        }
        return 0;
    }
    return user.DefWindowProcW(hwnd, msg, wp, lp);
}

// Layout asks about the requested Shell rectangle before its HWND has moved.
// MonitorFromWindow here would leave scripted moves one monitor behind.
fn monitorAt(context: *anyopaque, shell: t.Area) ?t.Area {
    const app: *Live = @ptrCast(@alignCast(context));
    const rect = Rect.from(.{ .x = shell.x, .y = shell.y, .w = shell.w, .h = shell.h });
    return (app.workForRect(rect) catch return null).desktop();
}

// Each HWND points into its Part. Move only handles and pointers, keeping
// active pairs in frame order and reusable storage in the unused tail.
fn PairTable(comptime Record: type) type {
    return struct {
        const Self = @This();

        items: [t.max_scopes]t.WindowHandles = undefined,
        parts: [2 * t.max_scopes]*Record,
        len: usize = 0,

        fn init(storage: *[2 * t.max_scopes]Record) Self {
            var result = Self{ .parts = undefined };
            for (&result.parts, storage) |*ptr, *part| ptr.* = part;
            return result;
        }

        fn next(self: *const Self) ![2]*Record {
            if (self.len == t.max_scopes) return error.TooManyScopes;
            return self.parts[2 * self.len ..][0..2].*;
        }

        fn insert(self: *Self, pair: t.WindowHandles) void {
            var i = self.len;
            const parts = self.parts[2 * i ..][0..2].*;
            while (i > 0 and self.items[i - 1].scope > pair.scope) : (i -= 1) {
                self.items[i] = self.items[i - 1];
                self.parts[2 * i ..][0..2].* = self.parts[2 * (i - 1) ..][0..2].*;
            }
            self.items[i] = pair;
            self.parts[2 * i ..][0..2].* = parts;
            self.len += 1;
        }

        // Both lists are sorted. A hidden pair still has frames, even if
        // neither has a bitmap. Return absent pairs for teardown before reuse.
        fn retain(self: *Self, frames: []const t.Frame) []const *Record {
            var index: usize = 0;
            var kept: usize = 0;
            for (self.slice(), 0..) |*pair, i| {
                while (index < frames.len and frames[index].id.scope < pair.scope) index += 2;
                if (index == frames.len or frames[index].id.scope != pair.scope) continue;
                if (kept != i) {
                    self.items[kept] = pair.*;
                    std.mem.swap([2]*Record, self.parts[2 * kept ..][0..2], self.parts[2 * i ..][0..2]);
                }
                kept += 1;
            }
            const retired = self.parts[2 * kept .. 2 * self.len];
            self.len = kept;
            return retired;
        }

        fn slice(self: *const Self) []const t.WindowHandles {
            return self.items[0..self.len];
        }
    };
}

// Neither mode uses NOACTIVATE: every visible part can still take focus.
fn taskbarStyle(style: usize, primary: bool, enabled: bool) usize {
    const app_window: usize = 0x00040000;
    const tool_window: usize = 0x80;
    return (style & ~(app_window | tool_window)) | (if (primary and enabled) app_window else tool_window);
}

// Track explicitly: the layered-window loop consumes WM_MOUSEMOVE rather
// than dispatching it to a tooltip subclass.
const ToolInfo = extern struct {
    size: u32 = @sizeOf(ToolInfo),
    flags: u32 = 0x01 | 0x20 | 0x80 | 0x100, // IDISHWND | TRACK | ABSOLUTE | TRANSPARENT
    owner: usize,
    id: usize,
    rect: Rect = .{ .left = 0, .right = 0, .top = 0, .bottom = 0 },
    instance: usize = 0,
    text: [*:0]const u16,
    param: isize = 0,
    reserved: usize = 0,
};

fn customCursor(gpa: std.mem.Allocator, data: []const u8) ?win.HCURSOR {
    if (std.mem.startsWith(u8, data, "RIFF"))
        return CreateIconFromResourceEx(data.ptr, @intCast(data.len), 0, 0x30000, 0, 0, 0);
    // A CUR directory entry stores the hotspot separately from its DIB.
    // A Win32 RT_CURSOR resource instead prefixes the DIB with those words.
    if (data.len < 22 or std.mem.readInt(u16, data[4..6], .little) == 0) return null;
    const len = std.mem.readInt(u32, data[14..18], .little);
    const offset = std.mem.readInt(u32, data[18..22], .little);
    if (offset > data.len or len == 0 or len > data.len - offset) return null;
    const resource = gpa.alloc(u8, len + 4) catch return null;
    defer gpa.free(resource);
    @memcpy(resource[0..4], data[10..14]);
    @memcpy(resource[4..], data[offset..][0..len]);
    return CreateIconFromResourceEx(resource.ptr, @intCast(resource.len), 0, 0x30000, 0, 0, 0);
}

const Part = struct {
    app: *Live,
    hwnd: usize,
    layer: Layer,
    collision_ink: ?CollisionInk = null,
    signals: Signals,
    text: Text = .{},
    mouse: Mouse = .{},
    tracking: bool = false,
    wheel: i32 = 0,
    frame: t.Frame,
    uploaded: u64 = 0,
    custom: ?win.HCURSOR = null,
    tooltip: usize = 0,
    tip_text: ?[:0]u16 = null,
    drop_target: ?*ole.Target = null,

    fn init(self: *Part, app: *Live, id: t.WindowId, owner: usize) !void {
        const primary = id.scope == 0 and id.part == .shell;
        const helper = if (primary) null else try t.windowTitle(app.gpa, app.driver.title, id);
        defer if (helper) |name| app.gpa.free(name);
        const title = try std.unicode.utf8ToUtf16LeAllocZ(app.gpa, if (helper) |name| name else app.driver.title);
        defer app.gpa.free(title);
        // Only the primary Shell can opt in to the taskbar and Alt+Tab.
        var ex_style: u32 = @intCast(taskbarStyle(0x00080000 | 0x10, primary, app.show_taskbar)); // LAYERED | ACCEPTFILES
        if (app.topmost) ex_style |= 8; // TOPMOST
        var style: u32 = 0x80000000 | 0x00080000; // POPUP | SYSMENU
        if (primary) style |= 0x00020000; // MINIMIZEBOX
        const hwnd = CreateWindowExW(ex_style, app.class.name, title.ptr, style, 0, 0, 1, 1, owner, null, app.class.instance, null);
        if (hwnd == 0) return error.WindowCreationFailed;
        errdefer _ = user.DestroyWindow(hwnd);
        self.* = .{
            .app = app,
            .hwnd = hwnd,
            .layer = try Layer.init(),
            .signals = .{ .cursor = app.arrow, .primary = primary, .icons = app.icons },
            .frame = .{ .id = id },
        };
        errdefer self.layer.deinit();
        self.signals.layer = &self.layer;
        _ = setWindowLong(hwnd, 0, @intFromPtr(&self.signals));
        if (user.getWindowLong(hwnd, 0) != @intFromPtr(&self.signals)) return error.WindowCreationFailed;
        if (id.part == .shell and app.handles.len == 0 and app.icons.theme_changed) app.icons.refresh(hwnd, &.{});
        app.icons.apply(hwnd);
        // Keep WM_DROPFILES as a fallback for non-OLE sources.
        if (app.ole_ready) self.drop_target = try ole.Target.register(app.gpa, hwnd);
    }

    fn clearInk(self: *Part) void {
        if (self.collision_ink) |*ink| ink.deinit();
        self.collision_ink = null;
    }

    fn deinit(self: *Part) void {
        if (self.drop_target) |target| target.unregister();
        self.clearTip();
        if (self.custom) |cursor| {
            if (self.tracking) _ = SetCursor(self.app.arrow);
            _ = DestroyCursor(cursor);
        }
        self.clearInk();
        _ = setWindowLong(self.hwnd, 0, 0);
        _ = user.DestroyWindow(self.hwnd);
        self.layer.deinit();
    }

    fn clearTip(self: *Part) void {
        if (self.tooltip != 0) _ = user.DestroyWindow(self.tooltip);
        if (self.tip_text) |text| self.app.gpa.free(text);
        self.tooltip = 0;
        self.tip_text = null;
    }

    fn setPointer(self: *Part, display: feedback.Display) void {
        const old = self.custom;
        self.custom = null;
        for (display.cursor.files()) |data| {
            if (data.len == 0) break;
            self.custom = customCursor(self.app.gpa, data);
            if (self.custom != null) break;
        }
        const stock: usize = switch (display.cursor.shape) {
            .arrow => 32512,
            .text => 32513,
            .wait => 32514,
            .cross => 32515,
            .grip, .move => 32646,
            .no => 32648,
            .hand, .finger => 32649,
            .help => 32651,
        };
        self.signals.cursor = self.custom orelse switch (stock) {
            32512 => self.app.arrow,
            32649 => self.app.hand,
            else => LoadCursorW(null, @ptrFromInt(stock)) orelse self.app.arrow,
        };
        if (self.tracking) _ = SetCursor(self.signals.cursor);
        if (old) |cursor| _ = DestroyCursor(cursor);

        if (!display.stationary or display.tip.len == 0 or !self.tracking) return self.clearTip();
        self.clearTip();
        var p: Point = undefined;
        if (GetCursorPos(&p) == 0 or WindowFromPoint(p) != self.hwnd) return;
        const text = std.unicode.utf8ToUtf16LeAllocZ(self.app.gpa, display.tip) catch return;
        self.tip_text = text;
        self.tooltip = CreateWindowExW(0x08000008, wide("tooltips_class32"), null, 0x80000003, 0, 0, 0, 0, self.hwnd, null, self.app.class.instance, null);
        if (self.tooltip == 0) return self.clearTip();
        const info: ToolInfo = .{ .owner = self.hwnd, .id = self.hwnd, .text = text.ptr };
        const ptr: isize = @bitCast(@intFromPtr(&info));
        if (SendMessageW(self.tooltip, 0x432, 0, ptr) == 0) return self.clearTip(); // TTM_ADDTOOLW
        _ = SendMessageW(self.tooltip, 0x418, 0, 480); // TTM_SETMAXTIPWIDTH
        const xy = @as(u32, @as(u16, @truncate(@as(u32, @bitCast(p.x +| 12))))) |
            (@as(u32, @bitCast(p.y +| 20)) << 16);
        _ = SendMessageW(self.tooltip, 0x412, 0, @as(i32, @bitCast(xy))); // TTM_TRACKPOSITION
        _ = SendMessageW(self.tooltip, 0x411, 1, ptr); // TTM_TRACKACTIVATE
    }

    fn syncTopmost(self: *Part) !void {
        // Ownership may already have changed the extended style on a helper.
        if ((user.getWindowLong(self.hwnd, -20) & 8 != 0) == self.app.topmost) return;
        const z: isize = if (self.app.topmost) -1 else -2; // HWND_TOPMOST / HWND_NOTOPMOST
        if (SetWindowPos(self.hwnd, @bitCast(z), 0, 0, 0, 0, 0x13) == 0) return error.WindowPositionFailed;
    }

    fn presentFrame(self: *Part) !void {
        // Iconic popups have synthetic coordinates. Restore from the newest
        // frame, not the one that happened to be visible at minimize time.
        if (self.signals.minimized or self.app.minimized()) return;
        const frame = &self.frame;
        const image = frame.bitmap orelse {
            self.clearInk();
            // A hidden frame has no native position. In particular, moving a
            // layered HWND after SW_HIDE can remap the old pixels under Wine.
            if (!self.signals.visible) return;
            self.signals.visible = false;
            self.clearTip();
            self.signals.pending_move = null;
            if (GetCapture() == self.hwnd) _ = ReleaseCapture();
            _ = ShowWindow(self.hwnd, 0); // SW_HIDE
            return;
        };
        // A native move of another part may still await its notification.
        const target = self.signals.pending_move orelse frame.position;
        const showing = !self.signals.visible;
        if (!showing and !self.signals.display_changed and frame.bitmap_id != 0 and self.uploaded == frame.bitmap_id) {
            if (self.needsMove()) try moveWindows(&.{self});
            return;
        }
        const size = Size.from(image);
        const moved = showing or self.signals.display_changed or !std.meta.eql(target, self.signals.position);
        if (moved or !std.meta.eql(self.layer.size, size)) self.signals.observed = null;
        self.signals.applying = true;
        defer self.signals.applying = false;
        self.signals.display_changed = false;
        const previous = self.layer.size;
        const pixels = try self.layer.buffer(size);
        const view = View{ .image = image, .size = size };
        // A diagnostic spill is split after painting and needs two regions.
        const same_shape = frame.input_bitmap == null and self.collision_ink == null and view.sameShape(previous, pixels);
        _ = view.paint(pixels);
        if (firstSpill(pixels, frame.input_bitmap)) |start| {
            if (self.collision_ink == null) self.collision_ink = try CollisionInk.init(self);
            const ink = &self.collision_ink.?;
            splitSpill(pixels, frame.input_bitmap.?, try ink.layer.buffer(size), start);
        } else self.clearInk();

        const position: Point = .{ .x = target.x, .y = target.y };
        try self.layer.upload(self.hwnd, if (moved) position else null, same_shape);
        self.uploaded = frame.bitmap_id;
        self.signals.position = target;
        if (showing) {
            self.signals.visible = true;
            // Mapping artwork is not an activation request. Keep the HWND
            // focusable for normal clicks and the explicit activation path.
            _ = ShowWindow(self.hwnd, 4); // SW_SHOWNOACTIVATE
            try self.syncTopmost();
        }
        if (self.collision_ink) |*ink| {
            try ink.layer.upload(ink.hwnd, position, false);
            ink.position = target;
            if (IsWindowVisible(ink.hwnd) == 0) _ = ShowWindow(ink.hwnd, 8); // SW_SHOWNA
        }
    }

    fn needsMove(self: *const Part) bool {
        if (!self.signals.visible or self.signals.minimized or self.signals.pending_move != null) return false;
        if (!std.meta.eql(self.frame.position, self.signals.position)) return true;
        return if (self.collision_ink) |ink| !std.meta.eql(self.frame.position, ink.position) else false;
    }

    fn observe(self: *Part, snapshot: *geometry.Storage) !bool {
        if (self.frame.id.part != .shell or !self.signals.visible or self.signals.minimized) return false;
        if (self.signals.observed == null) {
            if (IsWindowVisible(self.hwnd) == 0) return false;
            var bounds: Rect = undefined;
            if (GetWindowRect(self.hwnd, &bounds) == 0) return error.WindowPositionFailed;
            const target = MonitorFromRect(&bounds, 2) orelse return error.WindowPositionFailed;
            const info = try MonitorInfo.query(target);
            self.signals.observed = .{ .rect = bounds.desktop(), .clipped = info.work.clips(bounds), .monitor = @intFromPtr(target) };
        }
        const observed = self.signals.observed.?;
        snapshot.addWindow(.{ .scope = self.frame.id.scope, .rect = observed.rect, .clipped = observed.clipped, .surface_base = self.frame.surface_base }, observed.monitor);
        return observed.clipped;
    }

    fn send(self: *Part, event: t.Input) !common.Press {
        var input = event;
        input.window = self.frame.id;
        if (input.kind == .up and input.button == 0 and input.window.part == .balloon)
            input.double_click_ms = GetDoubleClickTime();
        return self.app.send(input, self);
    }

    fn localPoint(self: *Part, p: Point) !t.Point {
        var pos = p;
        if (ScreenToClient(self.hwnd, &pos) == 0) return error.WindowPositionFailed;
        return .{ .x = pos.x, .y = pos.y };
    }

    fn reposition(self: *Part, pos: t.Point, screen: Point) !void {
        const work = try self.app.workAt(screen);
        _ = try self.send(.{ .kind = .reposition, .point = pos, .area = work.desktop() });
    }

    fn drag(self: *Part, screen: Point) !void {
        if (self.mouse.sample(screen)) {
            _ = try self.send(.{ .kind = .drag_start, .point = self.mouse.drag_point });
            if (self.app.done) return;
        }
        if (self.mouse.buttons.dragging) self.app.pending_drag = self;
    }

    fn buttonEvent(self: *Part, event: Button, point: t.Point, screen: Point, touch: bool) !void {
        const button = event.button;
        if (event.kind != .up) {
            if (self.mouse.buttons.down == 0) {
                _ = SetCapture(self.hwnd);
                if (GetCapture() != self.hwnd) return error.MouseCaptureFailed;
            }
            const double = self.frame.select_epoch == null and event.kind == .double_click and self.mouse.buttons.acceptsDouble(button);
            const action = try self.send(.{ .kind = if (double) .double_click else .down, .button = button, .point = point, .touch = touch });
            self.mouse.press(button, action, screen, point);
            return;
        }
        var end = point;
        if (button == 0 and self.mouse.buttons.anchor != null) {
            try self.drag(screen);
            if (self.app.done) return;
            try self.app.flushDrag();
            if (self.app.done) return;
            if (self.mouse.buttons.dragging) end = try self.localPoint(screen);
        }
        const release = self.mouse.buttons.release(button, end);
        if (self.mouse.buttons.down == 0 and GetCapture() == self.hwnd) _ = ReleaseCapture();
        if (release) |value| {
            var input = value;
            input.touch = touch;
            _ = try self.send(input);
        }
    }

    fn cancelMouse(self: *Part, notify_loss: bool) !void {
        if (self.app.pending_drag == self) self.app.pending_drag = null;
        const mouse = self.mouse;
        self.mouse = .{};
        if (GetCapture() == self.hwnd) _ = ReleaseCapture();
        if (mouse.buttons.dragging) _ = try self.send(.{ .kind = .drag_end, .point = mouse.drag_point });
        if (!self.app.done and (notify_loss or mouse.buttons.down != 0)) {
            self.app.keys = .{};
            _ = try self.send(.{ .kind = .focus_lost });
        }
    }

    fn drop(self: *Part, hdrop: usize) !void {
        defer DragFinish(hdrop);
        var point: Point = undefined;
        _ = DragQueryPoint(hdrop, &point);
        const paths = try ole.files(self.app.gpa, hdrop) orelse return;
        defer self.app.gpa.free(paths);
        _ = try self.send(.{ .kind = .drop, .point = .{ .x = point.x, .y = point.y }, .text = paths });
    }

    fn notifications(self: *Part) !void {
        if (self.signals.focused) {
            self.signals.focused = false;
            self.app.stack.refresh = true;
        }
        if (self.drop_target) |target| {
            while (target.next()) |input| {
                defer target.free(input);
                _ = try self.send(input);
                if (self.app.done) return;
            }
        }
        if (self.signals.work_changed) {
            self.signals.work_changed = false;
            self.app.monitor = null;
            self.app.observations.display_count = 0;
        }
        if (self.signals.focus_lost) |next| {
            self.signals.focus_lost = null;
            self.text = .{};
            try self.cancelMouse(self.frame.select_epoch != null or self.app.byHandle(next) == null);
            if (self.app.done) return;
        }
        if (self.signals.capture_changed) {
            self.signals.capture_changed = false;
            // ReleaseCapture sends this notification for our own completed
            // gestures too. Only cancel a grab that was actually interrupted.
            if (self.mouse.buttons.down != 0 and GetCapture() != self.hwnd) {
                try self.cancelMouse(false);
            }
            if (self.app.done) return;
        }
        while (self.signals.takeSize()) |input| {
            _ = try self.send(input);
            if (self.app.done) return;
            if (input.kind == .restore) {
                self.app.icons.theme_changed = true;
                for (self.app.windows()) |part| part.signals.display_changed = true;
                self.app.stack.refresh = true;
            } else {
                // Shells are independent popups so either one can be in
                // front. Mirror the primary's minimize on all its helpers.
                for (self.app.windows()) |part| {
                    if (part.frame.id.scope == 0 or !part.signals.visible) continue;
                    part.signals.visible = false;
                    part.signals.pending_move = null;
                    _ = ShowWindow(part.hwnd, 0);
                }
            }
        }
        if (self.signals.pending_move) |pos| {
            self.signals.pending_move = null;
            try self.reposition(pos, .{ .x = pos.x, .y = pos.y });
            if (self.app.done) return;
            // A lock or work-area clamp may reject the external move entirely.
            if (!self.app.minimized() and self.needsMove()) try moveWindows(&.{self});
        }
        if (self.signals.display_changed) {
            self.signals.display_changed = false;
            self.uploaded = 0;
            try self.presentFrame();
        }
    }

    fn handle(self: *Part, msg: *const user.Message) !void {
        const lp: usize = @bitCast(msg.lparam);
        const wp = msg.wparam;
        switch (msg.message) {
            0x0100, 0x0101, 0x0104, 0x0105 => { // WM_[SYS]KEYDOWN / WM_[SYS]KEYUP
                const pressed = msg.message == 0x0100 or msg.message == 0x0104;
                // Translate only keys typed into an already open input box;
                // a shortcut that opens one must not insert itself.
                const translate = pressed and self.app.text_input;
                if (wp <= 255) {
                    const vk: u8 = @intCast(wp);
                    const menu_key = &self.app.menu_keys[Keys.physical(vk, lp)];
                    // A held Enter or Escape belongs to the just-closed menu.
                    if (menu_key.* and pressed and lp & (1 << 30) != 0) return;
                    menu_key.* = false;
                    const input = if (pressed) self.app.keys.down(vk, lp) else self.app.keys.up(vk, lp);
                    if (input) |value| {
                        var key = value;
                        key.ctrl = GetKeyState(0x11) < 0;
                        key.shift = GetKeyState(0x10) < 0;
                        key.alt = GetKeyState(0x12) < 0 or lp & (1 << 29) != 0;
                        _ = try self.send(key);
                    }
                }
                if (self.app.done) return;
                if (translate and self.app.text_input) _ = TranslateMessage(msg);
                if (!pressed or msg.message == 0x0104) _ = user.DispatchMessageW(msg); // Alt+F4, system menu
            },
            0x0102, deferred_char => if (self.app.text_input) { // WM_CHAR
                var buf: [4]u8 = undefined;
                const text = self.text.character(@truncate(wp), &buf) orelse return;
                for (0..@max(1, @as(u16, @truncate(lp)))) |_| {
                    _ = try self.send(.{ .kind = .text, .text = text });
                    if (!self.app.text_input or self.app.done) break;
                }
            },
            0x0200 => { // WM_MOUSEMOVE
                const touch = isTouch(GetMessageExtraInfo());
                if (!self.tracking) {
                    var track = TrackMouse{ .hwnd = self.hwnd };
                    if (TrackMouseEvent(&track) == 0) return error.MouseTrackingFailed;
                    self.tracking = true;
                }
                const point = clientPoint(lp);
                // MSG.pt is the screen position at input time. Reprojecting
                // lParam through a since-moved HWND can feed motion back in.
                if (self.mouse.buttons.anchor != null) try self.drag(.{ .x = msg.x, .y = msg.y });
                if (!self.mouse.buttons.dragging and !self.app.done) _ = try self.send(.{ .kind = .move, .point = point, .touch = touch });
            },
            0x0201...0x0209, 0x020b...0x020d => {
                const event = Button.decode(msg.message, wp) orelse return;
                try self.buttonEvent(event, clientPoint(lp), .{ .x = msg.x, .y = msg.y }, isTouch(GetMessageExtraInfo()));
            },
            0x020a => { // WM_MOUSEWHEEL positions are in screen coordinates.
                const steps = wheelSteps(&self.wheel, signedWord(wp >> 16));
                if (steps == 0) return;
                const screen = clientPoint(lp);
                const point = try self.localPoint(.{ .x = screen.x, .y = screen.y });
                _ = try self.send(.{ .kind = .wheel, .point = point, .wheel = steps, .touch = isTouch(GetMessageExtraInfo()) });
            },
            0x02a3 => { // WM_MOUSELEAVE
                self.tracking = false;
                _ = try self.send(.{ .kind = .leave });
            },
            0x0233 => try self.drop(wp), // WM_DROPFILES
            else => {
                _ = TranslateMessage(msg);
                _ = user.DispatchMessageW(msg);
            },
        }
    }
};

// A Shell and its Balloon move in one native commit, before didPresent.
// Keep feedback suppression active on every member while Windows delivers
// the synchronous position notifications. Never resubmit DIBs or regions.
fn moveWindows(parts: []const *Part) !void {
    if (parts.len == 0) return;
    for (parts) |part| part.signals.applying = true;
    defer {
        for (parts) |part| part.signals.applying = false;
    }
    const flags = 0x0215; // NOSIZE | NOZORDER | NOACTIVATE | NOOWNERZORDER
    if (parts.len == 1 and parts[0].collision_ink == null) {
        const pos = parts[0].frame.position;
        if (SetWindowPos(parts[0].hwnd, 0, pos.x, pos.y, 0, 0, flags) == 0) return error.WindowPositionFailed;
    } else {
        var count = parts.len;
        for (parts) |part| count += @intFromBool(part.collision_ink != null);
        var batch = BeginDeferWindowPos(@intCast(count)) orelse return error.WindowPositionFailed;
        for (parts) |part| {
            const pos = part.frame.position;
            // On failure DeferWindowPos destroys the entire batch.
            batch = DeferWindowPos(batch, part.hwnd, 0, pos.x, pos.y, 0, 0, flags) orelse return error.WindowPositionFailed;
            if (part.collision_ink) |ink|
                batch = DeferWindowPos(batch, ink.hwnd, 0, pos.x, pos.y, 0, 0, flags) orelse return error.WindowPositionFailed;
        }
        if (EndDeferWindowPos(batch) == 0) return error.WindowPositionFailed;
    }
    for (parts) |part| {
        part.signals.position = part.frame.position;
        if (part.collision_ink) |*ink| ink.position = part.frame.position;
        part.signals.observed = null;
    }
}

const Live = struct {
    gpa: std.mem.Allocator,
    driver: t.Driver,
    class: *const WindowClass,
    icons: *WindowIcons,
    arrow: win.HCURSOR,
    hand: win.HCURSOR,
    pending_drag: ?*Part = null,
    ole_ready: bool,
    monitor: ?MonitorInfo = null,
    observations: geometry.Storage = .{},
    handles: PairTable(Part),
    stack: groups.Stack = .{},
    primary: ?*Part = null,
    lifecycle: OsSource = .{},
    started: bool = false,
    topmost: bool = false,
    show_taskbar: bool = false,
    taskbar_pending: bool = false,
    text_input: bool = false,
    pending_popup: ?@import("../menu.zig").Popup = null,
    // Focus may move from a Shell to a Balloon between the two edges.
    keys: Keys = .{},
    pending_key_loss: ?t.WindowId = null,
    menu_keys: [256]bool = @splat(false),
    done: bool = false,

    fn windows(self: *Live) []const *Part {
        return self.handles.parts[0 .. self.handles.len * 2];
    }

    fn retireAbsent(self: *Live, frames: []const t.Frame) void {
        const retired = self.handles.retain(frames);
        // No HWND can receive theme broadcasts between scenes.
        if (retired.len != 0 and self.handles.len == 0) self.icons.theme_changed = true;
        // Destroy each owned Balloon before its Shell.
        var i = retired.len;
        while (i > 0) {
            i -= 1;
            const part = retired[i];
            if (self.pending_drag == part) self.pending_drag = null;
            // DestroyWindow runs after the callback data is detached, so
            // this HWND cannot publish WM_KILLFOCUS through its Signals.
            if ((part.signals.focus_lost != null or GetFocus() == part.hwnd) and self.keys.cancel())
                self.pending_key_loss = part.frame.id;
            if (part.mouse.buttons.down != 0 and GetCapture() == part.hwnd) _ = ReleaseCapture();
            if (self.primary == part) {
                self.lifecycle.deinit();
                self.lifecycle = .{};
                self.primary = null;
                self.taskbar_pending = false;
            }
            part.deinit();
        }
    }

    fn byHandle(self: *Live, hwnd: usize) ?*Part {
        for (self.windows()) |part| if (part.hwnd == hwnd) return part;
        return null;
    }

    fn byId(self: *Live, id: t.WindowId) ?*Part {
        for (self.windows()) |part| if (std.meta.eql(id, part.frame.id)) return part;
        return null;
    }

    fn minimized(self: *const Live) bool {
        return if (self.primary) |part| part.signals.minimized else false;
    }

    fn add(self: *Live, scope: u32) !void {
        const shell, const balloon = try self.handles.next();
        // An owned popup can never be placed behind its owner. Only a
        // Balloon is owned; Shell z-order is independent of scope number.
        try shell.init(self, .{ .scope = scope }, 0);
        errdefer shell.deinit();
        try balloon.init(self, .{ .scope = scope, .part = .balloon }, shell.hwnd);
        if (scope == 0) {
            self.primary = shell;
            shell.signals.lifecycle = &self.lifecycle;
            self.lifecycle.start(shell.hwnd);
        }
        self.handles.insert(.{ .scope = scope, .shell = shell.hwnd, .balloon = balloon.hwnd });
    }

    fn apply(self: *Live, frames: []const t.Frame, update: *const t.Update) !void {
        if (!update.repaint) {
            // Position-only updates refer to the current scene. Resolve the
            // sorted frame order once per repaint, not once per pointer sample.
            var moving: [2 * t.max_scopes]*Part = undefined;
            var count: usize = 0;
            for (frames, self.windows()) |*frame, part| {
                std.debug.assert(std.meta.eql(part.frame.id, frame.id));
                part.frame.position = frame.position;
                if (!part.needsMove()) continue;
                moving[count] = part;
                count += 1;
            }
            if (!self.minimized()) try moveWindows(moving[0..count]);
            return;
        }
        self.retireAbsent(frames);
        for (0..frames.len / 2) |i| {
            const scope = frames[2 * i].id.scope;
            if (i == self.handles.len or self.handles.items[i].scope != scope) try self.add(scope);
        }
        for (frames, self.windows()) |*frame, part| part.frame = frame.*;
        for (self.windows()) |part| try part.presentFrame();
    }

    fn restack(self: *Live, plan: *const groups.Plan) !void {
        if (self.minimized()) return;
        const order = &plan.order;
        const flags = 0x0213; // NOSIZE | NOMOVE | NOACTIVATE | NOOWNERZORDER
        for (0..order.count) |g| {
            var previous: ?usize = null;
            for (order.group(g)) |scope| {
                const part = self.byId(.{ .scope = scope }) orelse continue;
                if (!part.signals.visible) continue;
                if (previous) |above| {
                    if (SetWindowPos(part.hwnd, above, 0, 0, 0, 0, flags) == 0) return error.WindowPositionFailed;
                }
                previous = part.hwnd;
            }
        }
        if (plan.raise) |scope| {
            const part = self.byId(.{ .scope = scope }) orelse return;
            // HWND_TOP changes relative order, not the user's topmost policy.
            if (part.signals.visible and SetWindowPos(part.hwnd, 0, 0, 0, 0, 0, flags) == 0) return error.WindowPositionFailed;
        }
    }

    fn flushDrag(self: *Live) !void {
        const part = self.pending_drag orelse return;
        self.pending_drag = null;
        const screen = part.mouse.takeMotion() orelse return;
        try part.reposition(part.mouse.request(screen), screen);
    }

    fn workAt(self: *Live, screen: Point) !Rect {
        if (self.monitor) |*info| if (info.contains(screen)) return info.work;
        const info = try MonitorInfo.query(MonitorFromPoint(screen, 2));
        self.monitor = info;
        return info.work;
    }

    fn workForRect(self: *const Live, bounds: Rect) !Rect {
        // Only a fully contained rectangle can bypass the native largest-
        // intersection / nearest-monitor decision.
        if (self.monitor) |*info| if (!info.monitor.clips(bounds)) return info.work;
        return (try MonitorInfo.query(MonitorFromRect(&bounds, 2))).work;
    }

    fn foreground(self: *Live) ?*Part {
        if (self.primary) |part| if (part.signals.visible or part.signals.minimized) return part;
        for (self.windows()) |part| if (part.signals.visible) return part;
        return null;
    }

    fn syncTaskbar(self: *Live) !void {
        // Hiding the owner mid-grab can lose capture or truncate the final
        // position sample. Leave the change pending until a subsequent tick.
        if (GetCapture() != 0) return;
        const shell = self.primary.?;
        const hwnd = shell.hwnd;
        const old = user.getWindowLong(hwnd, -20); // GWL_EXSTYLE
        const style = taskbarStyle(old, true, self.show_taskbar);
        self.taskbar_pending = false;
        if (old == style) return;

        // Explorer learns about taskbar eligibility on hide/show. Preserve
        // script hides, iconic state and focus, including on an owned Balloon.
        const visible = IsWindowVisible(hwnd) != 0;
        const active = if (visible) self.byHandle(GetForegroundWindow()) else null;
        const previous_loss = if (active) |part| part.signals.focus_lost else null;
        shell.signals.applying = true;
        defer shell.signals.applying = false;
        if (visible) _ = ShowWindow(hwnd, 0); // SW_HIDE
        defer {
            if (visible) {
                _ = ShowWindow(hwnd, if (shell.signals.minimized) 7 else 8); // SW_SHOWMINNOACTIVE / SW_SHOWNA
                if (active) |part| {
                    if (GetForegroundWindow() != part.hwnd) _ = SetForegroundWindow(part.hwnd);
                    if (GetForegroundWindow() == part.hwnd) part.signals.focus_lost = previous_loss;
                }
            }
        }
        // The previous style always includes WS_EX_LAYERED, so zero is failure.
        if (setWindowLong(hwnd, -20, style) == 0) return error.WindowStyleFailed;
        // FRAMECHANGED | NOOWNERZORDER | NOACTIVATE | NOZORDER | NOMOVE | NOSIZE
        if (SetWindowPos(hwnd, 0, 0, 0, 0, 0, 0x0237) == 0) return error.WindowPositionFailed;
    }

    fn send(self: *Live, input: t.Input, source: ?*Part) !common.Press {
        if (input.kind == .focus_lost) self.pending_key_loss = null;
        const update = try self.driver.send(input);
        self.done = update.done;
        if (self.done) return .click;
        if (update.topmost) |top| {
            self.topmost = top;
            for (self.windows()) |part| {
                if (part.signals.visible) try part.syncTopmost();
            }
        }
        if (update.show_taskbar) |enabled| {
            self.show_taskbar = enabled;
            // Before the first frame, Part.init will use the requested style.
            self.taskbar_pending = self.primary != null;
        }
        // Coalesce broadcasts from every Shell and Balloon. A normal tick
        // only checks the active UI language, never the registry.
        if (input.kind == .tick and self.handles.len != 0) {
            const parts = self.windows();
            self.icons.refresh(parts[0].hwnd, parts[1..]);
        }
        if (self.taskbar_pending and input.kind == .tick) try self.syncTaskbar();
        if (update.frames) |frames| try self.apply(frames, &update);
        if (update.minimize and !self.minimized()) {
            // WM_SIZE drives both the SHIORI transition and hiding independent Shells.
            if (self.primary) |owner| {
                _ = ShowWindow(owner.hwnd, 7); // SW_SHOWMINNOACTIVE
                owner.signals.visible = true;
            }
        }
        if (update.restore_minimized and self.minimized()) {
            _ = ShowWindow(self.primary.?.hwnd, 4); // SW_SHOWNOACTIVATE
        }
        if (update.activate) {
            if (self.foreground()) |part| {
                if (part.signals.minimized) _ = ShowWindow(part.hwnd, 9); // SW_RESTORE
                // Windows may decline focus stealing by a background process.
                _ = SetForegroundWindow(part.hwnd);
            }
        }
        if (self.stack.sync(input, &update)) |*plan| try self.restack(plan);
        if (update.speech_order) |direction| {
            const frames = update.frames.?;
            if (!self.minimized()) for (0..frames.len) |i| {
                const part = self.windows()[self.stack.visible.speechIndex(frames, direction, i)];
                if (!part.signals.visible) continue;
                // HWND_TOP / HWND_BOTTOM; preserve size, position, focus and
                // owner order. A declined reorder must not stop playback.
                _ = SetWindowPos(part.hwnd, if (direction == .front) 0 else 1, 0, 0, 0, 0, 0x0213);
            };
        }
        self.driver.didPresent();
        if (update.popup) |popup| self.pending_popup = popup;
        if (self.text_input and !update.text_input) {
            for (self.windows()) |part| part.text.high = null;
        }
        self.text_input = update.text_input;
        if (update.clear_pointer) |id| if (self.byId(id)) |part| part.setPointer(.{ .window = id });
        if (update.feedback) |display| {
            const target = if (source != null and std.meta.eql(source.?.frame.id, display.window)) source else self.byId(display.window);
            if (target) |part| part.setPointer(display);
        }
        return .from(input.kind, &update);
    }

    fn enumerate(handle: win.HANDLE, dc: win.HDC, _: *const Rect, data: *geometry.Storage) callconv(.winapi) i32 {
        if (data.display_count == geometry.max_displays) return 0;
        const info = MonitorInfo.query(handle) catch return 1;
        const depth = GetDeviceCaps(dc, 12) * GetDeviceCaps(dc, 14); // BITSPIXEL * PLANES
        if (depth <= 0) return 1;
        data.displays[data.display_count] = .{
            .id = @intFromPtr(handle),
            .bounds = info.monitor.desktop(),
            .work = info.work.desktop(),
            .depth = depth,
            .primary = info.flags & 1 != 0,
        };
        data.display_count += 1;
        return 1;
    }

    fn displayDpi(self: *Live, monitor: ?win.HANDLE) u32 {
        // The initial tick must size the Balloon before any HWND exists.
        // Once running, retain the last DPI while scope zero is absent.
        const primary = self.primary orelse return if (self.started) 0 else GetDpiForSystem();
        if (primary.signals.cachedDpi(monitor)) |dpi| return dpi;
        const dpi = GetDpiForWindow(primary.hwnd);
        const value = if (dpi == 0) 96 else dpi;
        primary.signals.dpi = .{ .monitor = monitor, .value = value };
        return value;
    }

    fn tick(self: *Live) !void {
        try self.lifecycle.poll(self.driver, user.GetTickCount64());
        // The first layout precedes HWND creation. The primary work area is
        // also needed later when recovering windows from a removed monitor.
        const home = MonitorFromPoint(.{ .x = 0, .y = 0 }, 1);
        const current = if (self.primary) |part| MonitorFromWindow(part.hwnd, 2) else home;
        const info = try MonitorInfo.query(current);
        self.monitor = info;
        const primary = if (current == home) info.work else (try MonitorInfo.query(home)).work;
        if (self.observations.display_count == 0) {
            if (GetDC(0)) |dc| {
                defer _ = ReleaseDC(0, dc);
                _ = EnumDisplayMonitors(dc, null, enumerate, &self.observations);
            }
        }
        self.observations.window_count = 0;
        var offscreen = false;
        if (!self.minimized()) {
            for (self.windows()) |part| {
                if (try part.observe(&self.observations)) offscreen = true;
            }
        }
        var cursor: Point = undefined;
        _ = try self.send(.{
            .kind = .tick,
            .display_dpi = self.displayDpi(current),
            .screen = primarySize(),
            .area = info.work.desktop(),
            .primary = primary.desktop(),
            .monitors = .{ .context = self, .at = monitorAt },
            .handles = self.handles.slice(),
            .offscreen = offscreen,
            .shell_visible = self.observations.window_count != 0,
            .geometry = self.observations.view(),
            .cursor = if (GetCursorPos(&cursor) != 0) .{ .x = cursor.x, .y = cursor.y } else null,
        }, null);
    }

    fn stop(context: ?*anyopaque) callconv(.c) c_int {
        const self: *Live = @ptrCast(@alignCast(context.?));
        for (self.windows()) |part| {
            if (part.signals.close_requested or part.signals.failed) return 1;
        }
        return @intFromBool(self.driver.stopping());
    }

    fn showPopup(self: *Live, model_popup: @import("../menu.zig").Popup) !void {
        var popup: menu.Popup = .{};
        defer popup.deinit();
        const pulse: wx.Pulse = .{ .context = self, .stop = stop };
        const owner = self.byId(.{ .scope = model_popup.options.scope }) orelse self.foreground() orelse return;
        // TrackPopupMenuEx runs synchronously inside show and can consume
        // key-up messages. Stop held movement before entering its loop.
        if (self.keys.cancel()) {
            _ = try owner.send(.{ .kind = .focus_lost });
            if (self.done) return;
        }
        for (self.windows()) |part| {
            part.signals.modal = true;
            if (part.drop_target) |target| target.enable(false);
        }
        defer for (self.windows()) |part| {
            part.signals.modal = false;
            if (part.drop_target) |target| target.enable(true);
        };
        self.driver.menuActive(model_popup.options.popup_serial);
        defer self.driver.menuActive(0);
        try popup.show(self.gpa, owner.hwnd, model_popup, pulse);
        if (popup.handle == null) return;
        // Quarantine keys held across either modal loop until a fresh press.
        defer {
            for (&self.menu_keys, 0..) |*key, vk| key.* = GetKeyState(@intCast(vk)) < 0;
        }
        if (stop(self) != 0) return;
        for (self.windows()) |part| {
            if (part.mouse.buttons.down != 0) try part.cancelMouse(true);
            if (self.done) return;
        }
        const dialog = try popup.dispatch(self.driver) orelse return;
        const paths = try dialog.run(self.gpa, owner.hwnd, pulse, self.driver) orelse return;
        defer self.gpa.free(paths);
        _ = try owner.send(.{ .kind = .drop, .drop_kind = .archives, .text = paths });
    }

    fn pump(self: *Live) !void {
        // Check the clock even under continuous input, unlike a low-priority
        // WM_TIMER. Sleep until the deadline or the next message when idle.
        var deadline = user.GetTickCount64() + 16;
        while (!self.done) {
            var closing: ?*Part = null;
            for (self.windows()) |part| {
                if (part.signals.failed) return error.PostMessageFailed;
                if (part.signals.close_requested) {
                    part.signals.close_requested = false;
                    closing = part;
                }
            }
            if (closing) |part| {
                self.pending_popup = null;
                _ = try part.send(.{ .kind = .close });
                continue;
            }
            if (self.pending_key_loss) |id| {
                _ = try self.send(.{ .kind = .focus_lost, .window = id }, null);
                continue;
            }
            if (self.pending_popup) |popup| {
                // A startup menu must not delay the first show or configure
                // acknowledgement. No new scene tick may retire its snapshot.
                self.pending_popup = null;
                try self.showPopup(popup);
                continue;
            }
            for (self.windows()) |part| {
                try part.notifications();
                if (self.done) return;
            }
            const now = user.GetTickCount64();
            if (now >= deadline) {
                try self.flushDrag();
                if (self.done) return;
                try self.tick();
                if (self.done) break;
                deadline = user.GetTickCount64() + 16;
                if (self.pending_popup != null) continue;
            }
            var msg: user.Message = undefined;
            if (user.PeekMessageW(&msg, 0, 0, 0, 1) == 0) { // PM_REMOVE
                if (self.pending_drag != null) {
                    try self.flushDrag();
                    continue;
                }
                const timeout: u32 = @intCast(deadline -| user.GetTickCount64());
                if (user.MsgWaitForMultipleObjectsEx(0, null, timeout, 0x04ff, user.mwmo_inputavailable) == 0xffffffff)
                    return error.GetMessageFailed;
                continue;
            }
            if (msg.message == 0x0012) return; // WM_QUIT
            // Only consecutive captured moves and the final left-up can
            // supersede this sample. Never peek past a key or another HWND.
            if (self.pending_drag) |part| {
                if (msg.hwnd != part.hwnd or (msg.message != 0x0200 and msg.message != 0x0202)) {
                    try self.flushDrag();
                    if (self.done) return;
                }
            }
            if (self.byHandle(msg.hwnd)) |part| {
                // Older Windows sends WM_MOUSEWHEEL to the focus window,
                // even when the pointer is over a different Balloon.
                if (msg.message == 0x020a) {
                    const p = clientPoint(@bitCast(msg.lparam));
                    const target = self.byHandle(WindowFromPoint(.{ .x = p.x, .y = p.y })) orelse part;
                    try target.handle(&msg);
                } else try part.handle(&msg);
            } else {
                _ = TranslateMessage(&msg);
                _ = user.DispatchMessageW(&msg);
            }
        }
    }
};

fn primarySize() t.Point {
    return .{ .x = GetSystemMetrics(0), .y = GetSystemMetrics(1) };
}

pub fn initialScreen() !t.Point {
    const previous = SetThreadDpiAwarenessContext(-3);
    if (previous == 0) return error.DpiAwarenessFailed;
    defer _ = SetThreadDpiAwarenessContext(previous);
    return primarySize();
}

pub fn live(io: std.Io, gpa: std.mem.Allocator, driver: t.Driver) !void {
    const previous = SetThreadDpiAwarenessContext(-3);
    if (previous == 0) return error.DpiAwarenessFailed;
    defer _ = SetThreadDpiAwarenessContext(previous);
    const arrow = LoadCursorW(null, @ptrFromInt(32512)) orelse return error.CursorUnavailable;
    const hand = LoadCursorW(null, @ptrFromInt(32649)) orelse return error.CursorUnavailable;
    const instance = GetModuleHandleW(null) orelse return error.ModuleHandleUnavailable;
    var icons = WindowIcons.init(instance, lang.japanese(), power.theme().system);
    defer icons.deinit();
    const class = WindowClass{
        .name = wide("YASSP.Desktop"),
        .style = 8, // CS_DBLCLKS
        .proc = liveProcedure,
        .instance = instance,
        .icon = icons.big,
        .small_icon = icons.small,
        .cursor = arrow,
    };
    if (RegisterClassExW(&class) == 0) return error.WindowClassRegistrationFailed;
    defer _ = UnregisterClassW(class.name, class.instance);
    const ole_ready = ole.OleInitialize(null) >= 0;
    defer if (ole_ready) ole.OleUninitialize();
    const parts = try gpa.create([2 * t.max_scopes]Part);
    defer gpa.destroy(parts);
    var state = Live{
        .handles = .init(parts),
        .ole_ready = ole_ready,
        .gpa = gpa,
        .driver = driver,
        .class = &class,
        .icons = &icons,
        .arrow = arrow,
        .hand = hand,
    };
    defer state.retireAbsent(&.{});
    try state.tick();
    if (state.done) return;
    if (state.handles.len == 0) return error.MissingDesktopFrame;
    state.started = true;
    // Publish complete HWND pairs before acknowledgement, unless the first
    // snapshot owns a menu that must be consumed before another tick.
    if (state.pending_popup == null) try state.tick();
    if (state.done) return;
    for (state.windows()) |part| {
        if (part.frame.bitmap) |image| {
            reportWindow(io, "desktop", image);
            break;
        }
    }
    driver.presented.set(io);
    try state.pump();
}

const TrackMouse = extern struct {
    size: u32 = @sizeOf(TrackMouse),
    flags: u32 = 2, // TME_LEAVE
    hwnd: usize,
    hover_time: u32 = 0,
};

extern "user32" fn PostMessageW(usize, u32, usize, isize) callconv(.winapi) i32;
extern "user32" fn GetKeyState(i32) callconv(.winapi) i16;
extern "user32" fn GetMessageExtraInfo() callconv(.winapi) usize;
extern "user32" fn GetDoubleClickTime() callconv(.winapi) u32;
extern "user32" fn GetFocus() callconv(.winapi) usize;
extern "user32" fn GetForegroundWindow() callconv(.winapi) usize;
extern "user32" fn SetForegroundWindow(usize) callconv(.winapi) i32;
extern "user32" fn SetWindowPos(usize, usize, i32, i32, i32, i32, u32) callconv(.winapi) i32;
extern "user32" fn BeginDeferWindowPos(i32) callconv(.winapi) ?*anyopaque;
extern "user32" fn DeferWindowPos(*anyopaque, usize, usize, i32, i32, i32, i32, u32) callconv(.winapi) ?*anyopaque;
extern "user32" fn EndDeferWindowPos(*anyopaque) callconv(.winapi) i32;
extern "user32" fn GetCursorPos(*Point) callconv(.winapi) i32;
extern "user32" fn GetDC(usize) callconv(.winapi) ?win.HDC;
extern "user32" fn ReleaseDC(usize, win.HDC) callconv(.winapi) i32;
extern "user32" fn EnumDisplayMonitors(win.HDC, ?*const Rect, *const fn (win.HANDLE, win.HDC, *const Rect, *geometry.Storage) callconv(.winapi) i32, *geometry.Storage) callconv(.winapi) i32;
extern "gdi32" fn GetDeviceCaps(win.HDC, i32) callconv(.winapi) i32;
extern "user32" fn MonitorFromPoint(Point, u32) callconv(.winapi) ?win.HANDLE;
extern "user32" fn MonitorFromRect(*const Rect, u32) callconv(.winapi) ?win.HANDLE;
extern "user32" fn WindowFromPoint(Point) callconv(.winapi) usize;
extern "user32" fn SetCursor(win.HCURSOR) callconv(.winapi) ?win.HCURSOR;
extern "user32" fn DestroyCursor(win.HCURSOR) callconv(.winapi) i32;
extern "user32" fn CreateIconFromResourceEx([*]const u8, u32, i32, u32, i32, i32, u32) callconv(.winapi) ?win.HCURSOR;
extern "user32" fn SendMessageW(usize, u32, usize, isize) callconv(.winapi) isize;
extern "user32" fn TrackMouseEvent(*TrackMouse) callconv(.winapi) i32;
extern "user32" fn ScreenToClient(usize, *Point) callconv(.winapi) i32;
extern "user32" fn SetCapture(usize) callconv(.winapi) usize;
extern "user32" fn GetCapture() callconv(.winapi) usize;
extern "user32" fn ReleaseCapture() callconv(.winapi) i32;
extern "shell32" fn DragFinish(usize) callconv(.winapi) void;
extern "shell32" fn DragQueryPoint(usize, *Point) callconv(.winapi) i32;

const WindowClass = extern struct {
    size: u32 = @sizeOf(WindowClass),
    style: u32 = 0,
    proc: *const @TypeOf(procedure) = procedure,
    class_extra: i32 = 0,
    window_extra: i32 = @sizeOf(usize),
    instance: win.HANDLE,
    icon: ?win.HICON,
    cursor: ?win.HCURSOR,
    brush: ?win.HBRUSH = null,
    menu: ?win.LPCWSTR = null,
    name: win.LPCWSTR = wide("YASSP.Surface"),
    small_icon: ?win.HICON,
};

const BitmapInfoHeader = extern struct {
    size: u32 = @sizeOf(BitmapInfoHeader),
    width: i32,
    height: i32, // negative for a top-down DIB
    planes: u16 = 1,
    bits: u16 = 32,
    compression: u32 = 0, // BI_RGB, no palette or bit masks
    image_size: u32 = 0,
    x_resolution: i32 = 0,
    y_resolution: i32 = 0,
    used_colors: u32 = 0,
    important_colors: u32 = 0,
};

const setWindowLong = if (@sizeOf(usize) == 4) SetWindowLongW else SetWindowLongPtrW;
const setClassLong = if (@sizeOf(usize) == 4) SetClassLongW else SetClassLongPtrW;
extern "kernel32" fn GetModuleHandleW(?win.LPCWSTR) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn GetStdHandle(u32) callconv(.winapi) ?win.HANDLE;
extern "user32" fn SetThreadDpiAwarenessContext(isize) callconv(.winapi) isize;
extern "user32" fn GetDpiForSystem() callconv(.winapi) u32;
extern "user32" fn GetDpiForWindow(usize) callconv(.winapi) u32;
extern "user32" fn RegisterClassExW(*const WindowClass) callconv(.winapi) u16;
extern "user32" fn SetClassLongW(usize, i32, usize) callconv(.winapi) usize;
extern "user32" fn SetClassLongPtrW(usize, i32, usize) callconv(.winapi) usize;
extern "user32" fn LoadImageW(win.HANDLE, *const anyopaque, u32, i32, i32, u32) callconv(.winapi) ?win.HICON;
extern "user32" fn DestroyIcon(win.HICON) callconv(.winapi) i32;
extern "user32" fn UnregisterClassW(win.LPCWSTR, win.HANDLE) callconv(.winapi) i32;
// MAKEINTRESOURCEW encodes an integer (possibly odd) rather than a string.
extern "user32" fn LoadCursorW(?win.HANDLE, *const anyopaque) callconv(.winapi) ?win.HCURSOR;
extern "user32" fn GetSystemMetrics(i32) callconv(.winapi) i32;
extern "user32" fn CreateWindowExW(u32, win.LPCWSTR, ?win.LPCWSTR, u32, i32, i32, i32, i32, usize, ?win.HANDLE, win.HANDLE, ?*anyopaque) callconv(.winapi) usize;
extern "user32" fn SetWindowLongW(usize, i32, usize) callconv(.winapi) usize;
extern "user32" fn SetWindowLongPtrW(usize, i32, usize) callconv(.winapi) usize;
extern "user32" fn ShowWindow(usize, i32) callconv(.winapi) i32;
extern "user32" fn IsIconic(usize) callconv(.winapi) i32;
extern "user32" fn IsWindowVisible(usize) callconv(.winapi) i32;
extern "user32" fn GetWindowRect(usize, *Rect) callconv(.winapi) i32;
extern "user32" fn SetWindowRgn(usize, *anyopaque, i32) callconv(.winapi) i32;
extern "gdi32" fn CreateRectRgn(i32, i32, i32, i32) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn ExtCreateRegion(?*anyopaque, u32, *const RegionData) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn CombineRgn(*anyopaque, *anyopaque, *anyopaque, i32) callconv(.winapi) i32;
extern "user32" fn MonitorFromWindow(usize, u32) callconv(.winapi) ?win.HANDLE;
extern "user32" fn GetMonitorInfoW(win.HANDLE, *MonitorInfo) callconv(.winapi) i32;
extern "user32" fn TranslateMessage(*const user.Message) callconv(.winapi) i32;
extern "user32" fn UpdateLayeredWindow(usize, ?win.HDC, ?*const Point, *const NativeSize, win.HDC, *const Point, u32, *const [4]u8, u32) callconv(.winapi) i32;
extern "gdi32" fn CreateCompatibleDC(?win.HDC) callconv(.winapi) ?win.HDC;
extern "gdi32" fn DeleteDC(win.HDC) callconv(.winapi) i32;
extern "gdi32" fn CreateDIBSection(win.HDC, *const BitmapInfoHeader, u32, *[*]u32, ?win.HANDLE, u32) callconv(.winapi) ?win.HANDLE;
extern "gdi32" fn SelectObject(win.HDC, win.HANDLE) callconv(.winapi) ?win.HANDLE;
extern "gdi32" fn DeleteObject(win.HANDLE) callconv(.winapi) i32;

test {
    _ = common;
}

test "GUI launch skips absent and invalid standard handles but keeps redirected stderr" {
    try std.testing.expect(diagnosticHandle(null) == null);
    try std.testing.expect(diagnosticHandle(win.INVALID_HANDLE_VALUE) == null);
    const redirected: win.HANDLE = @ptrFromInt(0x100);
    try std.testing.expectEqual(redirected, diagnosticHandle(redirected) orelse return error.RedirectionLost);
}

test "collisionmode Windows preserves narrow Wine strokes and keeps diagnostic holes transparent to native hits" {
    var original: [18]model.Pixel = @splat(.{ .r = 0, .g = 0, .b = 0, .a = 0 });
    original[1].a = 255;
    original[10].a = 255;
    original[17].a = 1;
    const source = model.Bitmap{ .width = 9, .height = 2, .pixels = &original };
    var dib = [_]u32{
        0, 0xffffffff, 0xff0000ff, 0x80000040, 0, 0, 0, 0xffffffff, 0,
        0, 0xffffffff, 0xff0000ff, 0,          0, 0, 0, 0,          0x01000000,
    };
    const annotated = dib;
    var ink: [18]u32 = @splat(0xffffffff);
    const start = firstSpill(&dib, source) orelse return error.MissingInk;
    splitSpill(&dib, source, &ink, start);
    original[17].a = 0; // neither retained DIB borrows the retired frame
    try std.testing.expectEqualSlices(u32, &.{
        0, 0xffffffff, 0, 0, 0, 0, 0, 0, 0,
        0, 0xffffffff, 0, 0, 0, 0, 0, 0, 0x01000000,
    }, &dib);
    for (dib, ink, annotated) |shell_pixel, extra, visible| {
        try std.testing.expect(shell_pixel == 0 or extra == 0);
        try std.testing.expectEqual(visible, shell_pixel | extra);
    }

    var runs = common.Runs{ .pixels = &dib, .width = source.width };
    var data: RegionData = .{};
    while (runs.next()) |r| data.appendRun(r);
    try std.testing.expectEqual(2, data.count);
    for (data.rects[0..data.count]) |rect| {
        // Wine needs the x=1 stroke to cross a byte boundary in its clip.
        // The expanded region covers x=2 but the interactive alpha must not.
        try std.testing.expect(rect.left <= 1 and rect.right > 8);
        const hole: usize = @intCast(rect.top * 9 + 2);
        try std.testing.expectEqual(0, dib[hole]);
        try std.testing.expectEqual(0xff0000ff, ink[hole]);
    }
    try std.testing.expectEqual(null, firstSpill(&annotated, null)); // selection accepts the entire visible canvas
}

test "captured motion left of the client crosses the drag threshold only once and consumes release" {
    const start = Point{ .x = -210, .y = -45 };
    var mouse: Mouse = .{};
    mouse.press(0, .draggable, start, .{ .x = 25, .y = 55 });
    try std.testing.expect(!mouse.buttons.move(.{ .x = -213, .y = -46 }));
    try std.testing.expect(mouse.buttons.move(.{ .x = -214, .y = -46 }));
    try std.testing.expect(!mouse.buttons.move(.{ .x = -241, .y = -46 }));
    try std.testing.expectEqual(t.Point{ .x = -266, .y = -101 }, mouse.request(.{ .x = -241, .y = -46 }));
    try std.testing.expectEqual(.drag_end, mouse.buttons.release(0, .{}).?.kind);
    try std.testing.expect(mouse.buttons.release(0, .{}) == null);
    try std.testing.expectEqual(t.Point{ .x = -6, .y = -1 }, clientPoint(0xffff_fffa));
}

test "captured drag keeps the threshold crossing and the newest point, including a fast release" {
    var mouse: Mouse = .{};
    mouse.press(0, .draggable, .{ .x = 20, .y = 30 }, .{ .x = 8, .y = 9 });
    try std.testing.expect(!mouse.sample(.{ .x = 22, .y = 30 }));
    try std.testing.expect(mouse.takeMotion() == null);
    try std.testing.expect(mouse.sample(.{ .x = 28, .y = 45 }));
    try std.testing.expect(!mouse.sample(.{ .x = 77, .y = 34 }));
    try std.testing.expect(!mouse.sample(.{ .x = 21, .y = 30 }));
    try std.testing.expectEqual(t.Point{ .x = 13, .y = 21 }, mouse.request(mouse.takeMotion().?));
    // Window movement itself can generate another WM_MOUSEMOVE at the same
    // screen point. Do not repeat a clamped/snap-adjusted layout request.
    try std.testing.expect(!mouse.sample(.{ .x = 21, .y = 30 }));
    try std.testing.expect(mouse.takeMotion() == null);
    try std.testing.expect(!mouse.sample(.{ .x = -72, .y = 104 }));
    try std.testing.expectEqual(t.Point{ .x = -80, .y = 95 }, mouse.request(mouse.takeMotion().?));
    try std.testing.expectEqual(.drag_end, mouse.buttons.release(0, .{}).?.kind);

    // No intervening move: the up itself can start and finish a new drag.
    try std.testing.expect(!mouse.buttons.acceptsDouble(0));
    const next: @FieldType(t.Input, "kind") = if (mouse.buttons.acceptsDouble(0)) .double_click else .down;
    mouse.press(0, .from(next, &.{ .draggable = true }), .{ .x = -53, .y = 91 }, .{ .x = 1, .y = 3 });
    try std.testing.expect(mouse.sample(.{ .x = -72, .y = 104 }));
    try std.testing.expectEqual(t.Point{ .x = -73, .y = 101 }, mouse.request(mouse.takeMotion().?));
    try std.testing.expectEqual(.drag_end, mouse.buttons.release(0, .{}).?.kind);
}

test "cached drag monitor covers the panel but not the next display or a straddling Shell" {
    const info = MonitorInfo{
        .monitor = .{ .left = -1280, .top = 0, .right = 0, .bottom = 800 },
        .work = .{ .left = -1280, .top = 0, .right = 0, .bottom = 750 },
    };
    try std.testing.expect(info.contains(.{ .x = -1280, .y = 799 }));
    try std.testing.expect(!info.contains(.{ .x = 0, .y = 740 }));
    try std.testing.expect(!info.contains(.{ .x = -1, .y = 800 }));
    try std.testing.expect(!info.monitor.clips(.{ .left = -40, .top = 710, .right = 0, .bottom = 800 }));
    try std.testing.expect(info.monitor.clips(.{ .left = -40, .top = 710, .right = 1, .bottom = 800 }));
}

test "monitor lookup does not wrap a Shell requested at the signed desktop limit" {
    const rect = Rect.from(.{ .x = 2147483642, .y = -2147483648, .w = 90, .h = 200 });
    try std.testing.expectEqual(Rect{ .left = 2147483642, .top = -2147483648, .right = 2147483647, .bottom = -2147483448 }, rect);
}

test "offscreen reporting includes partially or completely displaced Shells on a negative monitor" {
    const work = Rect.from(.{ .x = -1280, .y = 30, .w = 1280, .h = 720 });
    try std.testing.expect(!work.clips(Rect.from(.{ .x = -100, .y = 650, .w = 100, .h = 100 })));
    try std.testing.expect(work.clips(Rect.from(.{ .x = -99, .y = 650, .w = 100, .h = 100 })));
    try std.testing.expect(work.clips(Rect.from(.{ .x = -2100, .y = 60, .w = 100, .h = 100 })));
    try std.testing.expect(work.clips(Rect.from(.{ .x = -710, .y = 29, .w = 100, .h = 100 })));
    try std.testing.expect(work.clips(Rect.from(.{ .x = -100, .y = 651, .w = 100, .h = 100 })));
}

test "Windows monitor changes and in-place DPI changes invalidate the primary scale during scripted moves" {
    const left: win.HANDLE = @ptrFromInt(1);
    const right: win.HANDLE = @ptrFromInt(2);
    var shell: Signals = .{ .cursor = undefined, .primary = true, .applying = true };
    shell.dpi = .{ .monitor = left, .value = 120 };
    try std.testing.expectEqual(120, shell.cachedDpi(left).?);
    try std.testing.expect(shell.cachedDpi(right) == null);
    shell.displayChange(false);
    try std.testing.expect(shell.cachedDpi(left) == null);
    try std.testing.expect(!shell.display_changed);
    shell.dpi = .{ .monitor = left, .value = 144 };
    shell.displayChange(true);
    try std.testing.expect(shell.cachedDpi(left) == null);
    try std.testing.expect(shell.display_changed);
}

test "restoring a helper schedules a local repaint without changing the minimized Ghost" {
    var primary: Signals = .{ .cursor = undefined, .primary = true };
    var helper: Signals = .{ .cursor = undefined };
    primary.resize(true);
    helper.resize(true);
    helper.resize(false);
    try std.testing.expect(helper.takeSize() == null);
    try std.testing.expect(helper.display_changed);
    try std.testing.expectEqual(.minimize, primary.takeSize().?.kind);
    try std.testing.expect(primary.takeSize() == null);
}

test "native movement ignores applied and minimized positions but coalesces external moves independently" {
    var shell: Signals = .{ .cursor = undefined };
    var balloon: Signals = .{ .cursor = undefined };
    shell.applying = true;
    shell.moved(.{ .x = 11, .y = 23 });
    shell.applying = false;
    shell.position = .{ .x = 11, .y = 23 };
    shell.moved(.{ .x = 11, .y = 23 });
    try std.testing.expect(shell.pending_move == null);
    shell.resize(true);
    shell.moved(.{ .x = -32000, .y = -32000 });
    shell.resize(false);
    try std.testing.expect(shell.pending_move == null);
    shell.moved(.{ .x = -56, .y = 17 });
    balloon.moved(.{ .x = -112, .y = -3 });
    shell.moved(.{ .x = -68, .y = 79 });
    try std.testing.expectEqual(t.Point{ .x = -68, .y = 79 }, shell.pending_move.?);
    try std.testing.expectEqual(t.Point{ .x = -112, .y = -3 }, balloon.pending_move.?);
}

test "switcher opt-in lists only the primary Shell and preserves the other window styles" {
    const normal = 0x00080018; // LAYERED | ACCEPTFILES | TOPMOST
    const hidden = 0x00080098;
    const listed = 0x000c0018;
    try std.testing.expectEqual(hidden, taskbarStyle(normal, true, false));
    try std.testing.expectEqual(listed, taskbarStyle(hidden, true, true));
    try std.testing.expectEqual(hidden, taskbarStyle(listed, true, false));
    try std.testing.expectEqual(hidden, taskbarStyle(normal, false, true));
}

test "late lower scopes publish ordered pairs without mixing up previous balloon HWNDs" {
    var parts: [2 * t.max_scopes]u8 = undefined;
    var handles = PairTable(u8).init(&parts);
    const first = try handles.next();
    handles.insert(.{ .scope = 0xffffffff, .shell = 12, .balloon = 13 });
    handles.insert(.{ .scope = 0, .shell = 22, .balloon = 23 });
    handles.insert(.{ .scope = 71, .shell = 32, .balloon = 33 });
    try std.testing.expectEqual(first, handles.parts[4..6].*);
    try std.testing.expectEqualSlices(t.WindowHandles, &.{
        .{ .scope = 0, .shell = 22, .balloon = 23 },
        .{ .scope = 71, .shell = 32, .balloon = 33 },
        .{ .scope = 0xffffffff, .shell = 12, .balloon = 13 },
    }, handles.slice());
}

test "Win32 reload recycles retired pairs without moving hidden or surviving HWND records" {
    var parts: [2 * t.max_scopes]u8 = undefined;
    var handles = PairTable(u8).init(&parts);
    var frames: [2 * t.max_scopes]t.Frame = undefined;
    for (0..t.max_scopes) |i| {
        const scope: u32 = @intCast(i);
        handles.insert(.{ .scope = scope, .shell = 2 * i + 1, .balloon = 2 * i + 2 });
        frames[2 * i] = .{ .id = .{ .scope = scope } };
        frames[2 * i + 1] = .{ .id = .{ .scope = scope, .part = .balloon } };
    }
    try std.testing.expectError(error.TooManyScopes, handles.next());
    const tail = frames.len - 2;
    const last = handles.parts[tail..].*;
    const retired = handles.parts[4..6].*;
    // Replace a middle scope at capacity. Every retained frame is hidden.
    @memmove(frames[4..tail], frames[6..]);
    frames[tail].id.scope = 999;
    frames[tail + 1].id.scope = 999;
    try std.testing.expectEqualSlices(*u8, &retired, handles.retain(&frames));
    try std.testing.expectEqual(retired, try handles.next());
    handles.insert(.{ .scope = 999, .shell = 199, .balloon = 200 });
    try std.testing.expectEqual(last, handles.parts[tail - 2 .. tail].*);
    try std.testing.expectEqual(t.WindowHandles{ .scope = t.max_scopes - 1, .shell = tail + 1, .balloon = tail + 2 }, handles.slice()[t.max_scopes - 2]);

    // Reload with the default pair, then switch the third scope repeatedly.
    const defaults = handles.parts[0..4].*;
    for (t.max_scopes..t.max_scopes + 48) |i| {
        const scope: u32 = @intCast(i);
        frames[4].id.scope = scope;
        frames[5].id.scope = scope;
        _ = handles.retain(frames[0..6]);
        const next = try handles.next();
        for (next) |ptr| try std.testing.expect(std.mem.findScalar(*u8, &defaults, ptr) == null);
        handles.insert(.{ .scope = scope, .shell = 2 * i + 1, .balloon = 2 * i + 2 });
        try std.testing.expectEqual(defaults, handles.parts[0..4].*);
        try std.testing.expectEqualSlices(t.WindowHandles, &.{
            .{ .scope = 0, .shell = 1, .balloon = 2 },
            .{ .scope = 1, .shell = 3, .balloon = 4 },
            .{ .scope = scope, .shell = 2 * i + 1, .balloon = 2 * i + 2 },
        }, handles.slice());
    }
}

test "native X buttons use the high word for down, double and release, ignoring modifier bits" {
    for ([_]u8{ 3, 4 }) |button| {
        const wp: usize = (@as(usize, button - 2) << 16) | 0x0c;
        const press = Button.decode(0x020b, wp).?;
        const release = Button.decode(0x020c, wp).?;
        const double = Button.decode(0x020d, wp).?;
        try std.testing.expectEqual(button, press.button);
        try std.testing.expectEqual(.down, press.kind);
        try std.testing.expectEqual(button, release.button);
        try std.testing.expectEqual(.up, release.kind);
        try std.testing.expectEqual(button, double.button);
        try std.testing.expectEqual(.double_click, double.kind);
    }
    try std.testing.expect(Button.decode(0x020b, 0x20) == null);
    try std.testing.expect(isTouch(0xff515781));
    try std.testing.expect(!isTouch(0xff515701)); // pen
}
test "double-click up is suppressed without losing an independent button or the next click" {
    var buttons: common.Buttons = .{};
    buttons.press(1, .{}, .from(.double_click, &.{}));
    buttons.press(2, .{}, .click);
    try std.testing.expect(buttons.release(1, .{}) == null);
    try std.testing.expectEqual(.up, buttons.release(2, .{}).?.kind);
    buttons.press(0, .{}, .click);
    try std.testing.expect(!buttons.move(.{ .x = 200, .y = 100 }));
    try std.testing.expectEqual(.up, buttons.release(0, .{}).?.kind);
}

test "nested menu loops preserve minimize and restore transitions without replaying plain resizes" {
    var signals: Signals = .{ .cursor = undefined, .primary = true };
    signals.resize(false);
    signals.resize(true);
    signals.resize(true);
    signals.resize(false);
    signals.resize(true);
    try std.testing.expectEqual(.minimize, signals.takeSize().?.kind);
    try std.testing.expectEqual(.restore, signals.takeSize().?.kind);
    signals.resize(false);
    try std.testing.expectEqual(.minimize, signals.takeSize().?.kind);
    try std.testing.expectEqual(.restore, signals.takeSize().?.kind);
    try std.testing.expect(signals.takeSize() == null);
}

test "Windows key events preserve VK, count held keys independently and reset at a fresh press" {
    var keys: Keys = .{};
    const first = keys.down('W', 1);
    try std.testing.expectEqualStrings("w", first.key);
    try std.testing.expectEqual(@as(u32, 'W'), first.vk);
    try std.testing.expectEqual(1, first.repeat);
    try std.testing.expectEqualStrings("return", keys.down(13, 1).key);
    try std.testing.expectEqual(3, keys.down('W', 0x4000_0002).repeat);
    try std.testing.expectEqual(1, keys.down('W', 1).repeat);
}

test "Windows key releases match each modifier side and consume each press only once" {
    var keys: Keys = .{};
    const shift = keys.down(16, 0x002a_0001);
    try std.testing.expectEqual(16, shift.vk);
    try std.testing.expectEqual(160, shift.physical_vk);
    try std.testing.expectEqual(161, keys.down(16, 0x0036_0001).physical_vk);
    const left = keys.up(16, 0xc02a_0001).?;
    try std.testing.expect(left.key_up);
    try std.testing.expectEqual(160, left.physical_vk);
    try std.testing.expect(keys.up(16, 0xc02a_0001) == null);
    try std.testing.expectEqual(2, keys.down(16, 0x4036_0001).repeat);
    try std.testing.expectEqual(161, keys.up(16, 0xc036_0001).?.physical_vk);
    try std.testing.expectEqual(162, keys.down(17, 0x001d_0001).physical_vk);
    try std.testing.expectEqual(163, keys.down(17, 0x011d_0001).physical_vk);
    try std.testing.expectEqual(163, keys.up(17, 0xc11d_0001).?.physical_vk);
    try std.testing.expectEqual(165, keys.down(18, 0x2138_0001).physical_vk);
    try std.testing.expectEqual(165, keys.up(18, 0xc138_0001).?.physical_vk);
    _ = keys.down('W', 1);
    const letter = keys.up('W', 0xc000_0001).?;
    try std.testing.expect(letter.key_up);
    try std.testing.expectEqual('W', letter.vk);
    try std.testing.expectEqualStrings("w", letter.key);
    keys = .{};
    try std.testing.expect(keys.down('W', 0x4000_0001).repeat > 1);
    try std.testing.expectEqual(1, keys.down('W', 1).repeat);
}

test "Windows modal entry cancels all held keys once even when the menu consumes releases" {
    var keys: Keys = .{};
    try std.testing.expect(!keys.cancel());
    _ = keys.down('W', 1);
    _ = keys.down(17, 0x011d_0001);
    try std.testing.expect(keys.cancel());
    try std.testing.expect(!keys.cancel());
    try std.testing.expect(keys.up('W', 0xc000_0001) == null);
    try std.testing.expect(keys.up(17, 0xc11d_0001) == null);
    try std.testing.expectEqual(1, keys.down('W', 1).repeat);
}

test "translated text joins split UTF-16 pairs, never inserts control keys or stale surrogates" {
    var keys: Text = .{};
    var buf: [4]u8 = undefined;
    try std.testing.expect(keys.character(13, &buf) == null);
    try std.testing.expect(keys.character(10, &buf) == null); // Ctrl+Enter must not insert a second newline.
    try std.testing.expect(keys.character(0xd842, &buf) == null);
    try std.testing.expectEqualStrings("𠮷", keys.character(0xdfb7, &buf) orelse return error.MissingCharacter);
    try std.testing.expect(keys.character(0xd842, &buf) == null);
    try std.testing.expectEqualStrings("か", keys.character('か', &buf) orelse return error.MissingCharacter);
    try std.testing.expect(keys.character(0xdfb7, &buf) == null);
}

test "native drop decodes only terminated Windows Unicode text without trailing allocation slack" {
    const a = std.testing.allocator;
    const text = try ole.textFromBlock(a, &.{ '桜', '\r', '\n', 0xd83d, 0xde00, 0, 'x' }) orelse return error.InvalidText;
    defer a.free(text);
    try std.testing.expectEqualStrings("桜\r\n\u{1f600}", text);
    try std.testing.expect(try ole.textFromBlock(a, &.{0}) == null);
    try std.testing.expect(try ole.textFromBlock(a, &.{'x'}) == null);
    try std.testing.expect(try ole.textFromBlock(a, &.{ 0xd800, 0 }) == null);
}

test "file drop joins Windows paths with SOH and rejects SHIORI delimiters" {
    var paths: std.ArrayList(u8) = .empty;
    defer paths.deinit(std.testing.allocator);
    try std.testing.expect(try ole.appendPath(std.testing.allocator, &paths, wide("C:\\桜.txt")));
    try std.testing.expect(try ole.appendPath(std.testing.allocator, &paths, wide("D:\\two")));
    try std.testing.expect(!try ole.appendPath(std.testing.allocator, &paths, wide("bad\r\nID: Other")));
    try std.testing.expect(!try ole.appendPath(std.testing.allocator, &paths, wide("bad\x01next")));
    try std.testing.expectEqualStrings("C:\\桜.txt\x01D:\\two", paths.items);
}

test "zoomed hit test follows the displayed alpha on a monitor left of the primary" {
    var pixels = [_]model.Pixel{
        .{ .r = 255, .g = 255, .b = 255, .a = 0 },
        .{ .r = 255, .g = 255, .b = 255, .a = 1 },
    };
    const image = model.Bitmap{ .width = 2, .height = 1, .pixels = &pixels };
    var dib: [3]u32 = undefined;
    const view: View = .{ .image = image, .size = .{ .w = 3, .h = 1 } };
    _ = view.paint(&dib);
    try std.testing.expectEqualSlices(u32, &.{ 0, 0x01010101, 0x01010101 }, &dib);
    const rect = Rect{ .left = -4, .top = -2, .right = -1, .bottom = -1 };
    try std.testing.expect(!hit(image, rect, 0xfffe_fffc));
    try std.testing.expect(hit(image, rect, 0xfffe_fffd));
    try std.testing.expect(!hit(image, rect, 0xfffe_ffff));
    try std.testing.expect(!hit(image, rect, 0xfffd_fffd));
}

test "window input region excludes clear holes but includes low-alpha edge pixels" {
    const row = [_]u32{ 0, 0x01000000, 0xff000000, 0, 0, 0x02000000 };
    var runs = common.Runs{ .pixels = &row, .width = row.len, .y = 5 };
    var data: RegionData = .{};
    while (runs.next()) |r| data.append(Rect.from(r));
    try std.testing.expectEqualSlices(Rect, &.{
        .{ .left = 1, .top = 5, .right = 3, .bottom = 6 },
        .{ .left = 5, .top = 5, .right = 6, .bottom = 6 },
    }, data.rects[0..data.count]);
    try std.testing.expectEqual(Rect{ .left = 1, .top = 5, .right = 6, .bottom = 6 }, data.bounds);
}

test "thin balloon strokes survive byte-based system clipping without merging distant holes" {
    var data: RegionData = .{};
    for ([_]i32{ 1, 3, 53, 57 }) |x|
        data.append(clipRun(.{ .left = x, .right = x + 1, .top = 2, .bottom = 3 }));
    try std.testing.expectEqual(2, data.count);
    for (data.rects[0..data.count]) |rect| try std.testing.expect(rect.left >> 3 != (rect.right - 1) >> 3);
    try std.testing.expect(data.rects[0].left <= 1 and data.rects[0].right > 3 and data.rects[0].right <= 32);
    try std.testing.expect(data.rects[1].left > 32 and data.rects[1].left <= 53 and data.rects[1].right > 57);
}

test "reset from a mostly offscreen preview keeps it visible without moving the other axis" {
    const work = Rect{ .left = 0, .top = 0, .right = 1280, .bottom = 720 };
    const old = Rect{ .left = -650, .top = 100, .right = 150, .bottom = 500 };
    const pos = work.area().place(old.area().center(), .{ .w = 400, .h = 200 });
    try std.testing.expectEqual(Point{ .x = 0, .y = 200 }, pos);
}

test "zoom respects negative monitor work coordinates and maximizes oversized visibility" {
    const work = Rect{ .left = -1280, .top = -720, .right = -40, .bottom = -20 };
    const old = Rect{ .left = -200, .top = -140, .right = -40, .bottom = -20 };
    const pos = work.area().place(old.area().center(), .{ .w = 320, .h = 240 });
    try std.testing.expectEqual(Point{ .x = -360, .y = -260 }, pos);
    const oversized = work.area().place(old.area().center(), .{ .w = 1600, .h = 1200 });
    try std.testing.expectEqual(Point{ .x = -1280, .y = -720 }, oversized);
    const centered = work.area().place(work.area().center(), .{ .w = 1600, .h = 1200 });
    try std.testing.expectEqual(Point{ .x = -1460, .y = -970 }, centered);
}

test "wheel consumes all ticks, carrying signed fractions through direction changes" {
    const size = Size{ .w = 8, .h = 12 };
    var zoom: Zoom = .{};
    var wheel: i32 = 0;
    _ = zoom.resize(size, wheelZoom(&wheel, 270).?);
    try std.testing.expectEqual(6, zoom.quarters);
    try std.testing.expect(wheelZoom(&wheel, -90) == null);
    try std.testing.expect(wheelZoom(&wheel, -30) == null);
    _ = zoom.resize(size, wheelZoom(&wheel, -150).?);
    try std.testing.expectEqual(4, zoom.quarters);
    for (0..3) |_| try std.testing.expect(wheelZoom(&wheel, 30) == null);
    _ = zoom.resize(size, wheelZoom(&wheel, 30).?);
    try std.testing.expectEqual(5, zoom.quarters);
}

test "wheel bursts stop at the last allowed zoom instead of skipping valid steps" {
    const small = Size{ .w = 10, .h = 10 };
    const large = Size{ .w = 4096, .h = 4096 };
    var wheel: i32 = 0;
    var zoom: Zoom = .{};
    _ = zoom.resize(large, wheelZoom(&wheel, 1200).?);
    try std.testing.expectEqual(8, zoom.quarters);
    zoom = .{};
    _ = zoom.resize(small, wheelZoom(&wheel, 32767).?);
    try std.testing.expectEqual(16, zoom.quarters);
    _ = zoom.resize(small, wheelZoom(&wheel, -32768).?);
    try std.testing.expectEqual(1, zoom.quarters);
}
