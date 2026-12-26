//! Native per-pixel-alpha Surface preview and resident desktop window.
const std = @import("std");
const t = @import("live_types.zig");
const lang = @import("i18n.zig");
const interaction = @import("interaction.zig");
const model = @import("surface/model.zig");
const win = std.os.windows;
const user = @import("direct_win32.zig");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

const Size = extern struct { width: i32, height: i32 };
const Point = extern struct { x: i32, y: i32 };
const Rect = extern struct { left: i32, top: i32, right: i32, bottom: i32 };
const MonitorInfo = extern struct {
    size: u32 = @sizeOf(MonitorInfo),
    monitor: Rect = undefined,
    work: Rect = undefined,
    flags: u32 = undefined,
};
const Zoom = union(enum) { steps: i32, reset };
const native = 4; // quarter-size increments

fn diagnosticHandle(handle: ?win.HANDLE) ?win.HANDLE {
    return if (handle == win.INVALID_HANDLE_VALUE) null else handle;
}

fn reportWindow(io: std.Io, comptime mode: []const u8, image: model.Bitmap) void {
    // A GUI launch may not have standard handles. Never let a missing or
    // closed diagnostic stream tear down an already visible window.
    const handle = diagnosticHandle(GetStdHandle(0xfffffff4)) orelse return; // STD_ERROR_HANDLE
    const stderr: std.Io.File = .{ .handle = handle, .flags = .{ .nonblocking = false } };
    var buf: [64]u8 = undefined;
    const line = std.fmt.bufPrint(&buf, mode ++ ": windows {d}x{d}\n", .{ image.width, image.height }) catch return;
    stderr.writeStreamingAll(io, line) catch {};
}

pub fn show(io: std.Io, gpa: std.mem.Allocator, image: model.Bitmap) !void {
    // One source pixel is one physical pixel, even after moving between monitors.
    const previous = SetThreadDpiAwarenessContext(-3); // PER_MONITOR_AWARE
    if (previous == 0) return error.DpiAwarenessFailed;
    defer _ = SetThreadDpiAwarenessContext(previous);

    const class = WindowClass{
        .instance = GetModuleHandleW(null) orelse return error.ModuleHandleUnavailable,
        .cursor = LoadCursorW(null, @ptrFromInt(32512)), // IDC_ARROW
    };
    if (RegisterClassW(&class) == 0) return error.WindowClassRegistrationFailed;
    defer _ = UnregisterClassW(class.name, class.instance);

    const size = Size{ .width = @intCast(image.width), .height = @intCast(image.height) };
    const x = @divFloor(GetSystemMetrics(0) - size.width, 2);
    const y = @divFloor(GetSystemMetrics(1) - size.height, 2);
    const layered = 0x00080000;
    const popup = 0x80000000;
    const title = try std.unicode.utf8ToUtf16LeAllocZ(gpa, lang.text(.surface_title));
    defer gpa.free(title);
    const hwnd = CreateWindowExW(layered, class.name, title.ptr, popup, x, y, size.width, size.height, 0, null, class.instance, null);
    if (hwnd == 0) return error.WindowCreationFailed;
    defer _ = user.DestroyWindow(hwnd);
    _ = setWindowLong(hwnd, 0, @intFromPtr(&image));
    if (user.getWindowLong(hwnd, 0) != @intFromPtr(&image)) return error.WindowCreationFailed;

    try present(hwnd, image, size);
    _ = ShowWindow(hwnd, 5); // SW_SHOW
    reportWindow(io, "preview", image);

    var zoom: i32 = native;
    var wheel: i32 = 0;
    var msg: user.Message = undefined;
    while (true) {
        switch (user.GetMessageW(&msg, 0, 0, 0)) {
            -1 => return error.GetMessageFailed,
            0 => return,
            else => {},
        }
        const action: ?Zoom = switch (msg.message) {
            0x0100 => if (msg.wparam == 0x1b) return else null, // WM_KEYDOWN, Escape
            0x0102 => switch (msg.wparam) { // WM_CHAR, including translated keypad keys
                '+', '=' => .{ .steps = 1 },
                '-' => .{ .steps = -1 },
                '0' => .reset,
                else => null,
            },
            0x020a => wheelZoom(&wheel, signedWord(msg.wparam >> 16)), // WM_MOUSEWHEEL
            else => null,
        };
        if (action) |change| {
            const next = nextZoom(size, zoom, change);
            if (next == zoom) continue;
            try present(hwnd, image, scaled(size, next));
            zoom = next;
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

fn wheelZoom(remainder: *i32, delta: i16) ?Zoom {
    const steps = wheelSteps(remainder, delta);
    return if (steps == 0) null else .{ .steps = steps };
}

fn scaled(size: Size, zoom: i32) Size {
    return .{
        .width = @max(1, @divTrunc(size.width * zoom + 2, native)),
        .height = @max(1, @divTrunc(size.height * zoom + 2, native)),
    };
}

fn nextZoom(size: Size, zoom: i32, action: Zoom) i32 {
    var next = switch (action) {
        .steps => |steps| std.math.clamp(zoom + steps, 1, 16),
        .reset => return native,
    };
    // Cap a wheel burst at the largest legal DIB and present just once.
    while (next > zoom) : (next -= 1) {
        const out = scaled(size, next);
        if (out.width <= 32768 and out.height <= 32768 and out.width * out.height <= 64 * 1024 * 1024) break;
    }
    return next;
}

fn procedure(hwnd: usize, msg: u32, wp: usize, lp: isize) callconv(.winapi) isize {
    switch (msg) {
        user.wm_close => {
            user.PostQuitMessage(0);
            return 0;
        },
        0x0084 => { // WM_NCHITTEST: native caption drag, never grab a transparent hole.
            const data = user.getWindowLong(hwnd, 0);
            var rect: Rect = undefined;
            if (data != 0 and GetWindowRect(hwnd, &rect) != 0) {
                const image: *const model.Bitmap = @ptrFromInt(data);
                return if (hit(image.*, rect, @bitCast(lp))) 2 else -1; // HTCAPTION / HTTRANSPARENT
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
    const sx = sample(@intCast(x), image.width, @intCast(w));
    const sy = sample(@intCast(y), image.height, @intCast(h));
    return image.pixels[sy * image.width + sx].a != 0;
}

fn sample(pos: usize, source: u32, destination: usize) usize {
    return (2 * pos + 1) * source / (2 * destination);
}

fn premultiply(value: u8, alpha: u8) u32 {
    return (@as(u32, value) * alpha + 127) / 255;
}

fn bgra(pixel: model.Pixel) u32 {
    return @as(u32, pixel.a) << 24 | premultiply(pixel.r, pixel.a) << 16 |
        premultiply(pixel.g, pixel.a) << 8 | premultiply(pixel.b, pixel.a);
}

fn paint(dib: [*]u32, image: model.Bitmap, size: Size) void {
    const w: usize = @intCast(size.width);
    const h: usize = @intCast(size.height);
    if (w == image.width and h == image.height) {
        for (image.pixels, 0..) |pixel, i| dib[i] = bgra(pixel);
        return;
    }
    for (0..h) |y| {
        const row = sample(y, image.height, h) * image.width;
        for (0..w) |x| dib[y * w + x] = bgra(image.pixels[row + sample(x, image.width, w)]);
    }
}

fn centeredPosition(rect: Rect, size: Size, work: Rect) Point {
    const x = rect.left + @divFloor(rect.right - rect.left, 2) - @divFloor(size.width, 2);
    const y = rect.top + @divFloor(rect.bottom - rect.top, 2) - @divFloor(size.height, 2);
    return clampPosition(.{ .x = x, .y = y }, size, work);
}

fn framePosition(anchor: Point, origin: t.Point, size: Size, work: Rect) Point {
    // Clamping a temporary balloon must not permanently move the actor.
    return clampPosition(.{ .x = anchor.x +| origin.x, .y = anchor.y +| origin.y }, size, work);
}

fn clampPosition(pos: Point, size: Size, work: Rect) Point {
    // When oversized, reverse the limits to keep the entire work area covered.
    const right = work.right - size.width;
    const bottom = work.bottom - size.height;
    return .{
        .x = std.math.clamp(pos.x, @min(work.left, right), @max(work.left, right)),
        .y = std.math.clamp(pos.y, @min(work.top, bottom), @max(work.top, bottom)),
    };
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

fn nextRun(row: []const u32, cursor: *usize, y: i32) ?Rect {
    var x = cursor.*;
    while (x < row.len and row[x] >> 24 == 0) x += 1;
    if (x == row.len) return null;
    const start = x;
    while (x < row.len and row[x] >> 24 != 0) x += 1;
    cursor.* = x;
    return .{ .left = @intCast(start), .top = y, .right = @intCast(x), .bottom = y + 1 };
}

fn shape(hwnd: usize, pixels: [*]const u32, size: Size) !void {
    const region = CreateRectRgn(0, 0, 0, 0) orelse return error.RegionCreationFailed;
    errdefer _ = DeleteObject(region);
    var data: RegionData = .{};
    const w: usize = @intCast(size.width);
    for (0..@intCast(size.height)) |y| {
        var cursor: usize = 0;
        while (nextRun(pixels[y * w ..][0..w], &cursor, @intCast(y))) |r| {
            data.append(clipRun(r));
            if (data.count == data.rects.len) try data.flush(region);
        }
    }
    try data.flush(region);
    // Windows owns the region only after a successful SetWindowRgn.
    if (SetWindowRgn(hwnd, region, 0) == 0) return error.WindowRegionFailed;
}

fn present(hwnd: usize, image: model.Bitmap, size: Size) !void {
    var rect: Rect = undefined;
    if (GetWindowRect(hwnd, &rect) == 0) return error.WindowPositionFailed;
    const work = try workArea(MonitorFromWindow(hwnd, 2)); // MONITOR_DEFAULTTONEAREST
    var layer = try Layer.init();
    defer layer.deinit();
    try layer.draw(hwnd, image, size, centeredPosition(rect, size, work));
}

fn workArea(monitor: ?win.HANDLE) !Rect {
    var info = MonitorInfo{};
    if (GetMonitorInfoW(monitor orelse return error.WindowPositionFailed, &info) == 0) return error.WindowPositionFailed;
    return info.work;
}

// Keep one selected DIB across typewriter and animation frames. Only the
// backing allocation is reusable: the alpha region can change on every draw.
const Layer = struct {
    dc: win.HDC,
    stock: ?win.HANDLE = null,
    dib: ?win.HANDLE = null,
    size: Size = .{ .width = 0, .height = 0 },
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
        const header = BitmapInfoHeader{ .width = size.width, .height = -size.height };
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

    fn draw(self: *Layer, hwnd: usize, image: model.Bitmap, size: Size, position: Point) !void {
        if (self.size.width != size.width or self.size.height != size.height) try self.resize(size);
        paint(self.pixels, image, size);
        try shape(hwnd, self.pixels, size);
        const origin = Point{ .x = 0, .y = 0 };
        const blend = [4]u8{ 0, 0, 255, 1 }; // AC_SRC_OVER, full opacity, AC_SRC_ALPHA
        if (UpdateLayeredWindow(hwnd, null, &position, &size, self.dc, &origin, 0, &blend, 2) == 0)
            return error.LayeredWindowUpdateFailed;
    }
};

fn clientPoint(lp: usize) t.Point {
    return .{ .x = signedWord(lp), .y = signedWord(lp >> 16) };
}

const Mouse = struct {
    const Drag = struct { start: Point, anchor: Point, point: t.Point };
    const Release = enum { ignore, up, drag_end };
    buttons: u8 = 0,
    doubles: u8 = 0,
    drag: ?Drag = null,
    dragging: bool = false,

    fn mask(button: u8) u8 {
        return @as(u8, 1) << @intCast(button);
    }

    fn press(self: *Mouse, button: u8, double: bool) void {
        const bit = mask(button);
        self.buttons |= bit;
        if (double) self.doubles |= bit;
    }

    fn arm(self: *Mouse, screen: Point, anchor: Point, point: t.Point) void {
        self.drag = .{ .start = screen, .anchor = anchor, .point = point };
    }

    fn begin(self: *Mouse, screen: Point) bool {
        const drag = self.drag orelse return false;
        if (self.dragging or (@abs(screen.x - drag.start.x) < 4 and @abs(screen.y - drag.start.y) < 4)) return false;
        self.dragging = true;
        return true;
    }

    fn movedAnchor(self: Mouse, screen: Point) Point {
        const drag = self.drag.?;
        return .{ .x = drag.anchor.x +| (screen.x - drag.start.x), .y = drag.anchor.y +| (screen.y - drag.start.y) };
    }

    fn release(self: *Mouse, button: u8) Release {
        const bit = mask(button);
        if (self.buttons & bit == 0) return .ignore;
        self.buttons &= ~bit;
        if (button == 0) {
            self.drag = null;
            if (self.dragging) {
                self.dragging = false;
                return .drag_end;
            }
        }
        if (self.doubles & bit == 0) return .up;
        self.doubles &= ~bit;
        return .ignore;
    }
};

const Keys = struct {
    counts: [256]u32 = @splat(0),
    high: ?u16 = null,

    fn down(self: *Keys, vk: u8, lp: usize) t.Input {
        // The low word is a batch count, not the total since key down.
        const count = &self.counts[vk];
        count.* = if (lp & (1 << 30) == 0) 1 else count.* +| @max(1, @as(u16, @truncate(lp)));
        return .{ .kind = .key, .key = interaction.keyName(vk), .vk = vk, .repeat = count.* };
    }

    fn character(self: *Keys, unit: u16, buf: *[4]u8) ?[]const u8 {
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

fn appendPath(gpa: std.mem.Allocator, paths: *std.ArrayList(u8), path: []const u16) !bool {
    for (path) |unit| if (unit == 0 or unit == 1 or unit == '\r' or unit == '\n') return false;
    const sep: usize = @intFromBool(paths.items.len != 0);
    try paths.ensureUnusedCapacity(gpa, sep + path.len * 3);
    const dest = paths.unusedCapacitySlice();
    const written = std.unicode.utf16LeToUtf8(dest[sep..], path) catch return false;
    if (sep != 0) dest[0] = 1;
    paths.items.len += sep + written;
    return true;
}

fn archiveInput(gpa: std.mem.Allocator, storage: *std.ArrayList(u8), selection: ?[]const u16) !?t.Input {
    if (!try appendPath(gpa, storage, selection orelse return null)) return null;
    // The name field can override the dialog's filter.
    const path = storage.items;
    if (!std.ascii.endsWithIgnoreCase(path, ".nar") and !std.ascii.endsWithIgnoreCase(path, ".zip")) return null;
    return .{ .kind = .drop, .text = path };
}

pub fn alert(message: []const u8) void {
    if (@import("builtin").is_test) return;
    const gpa = std.heap.page_allocator;
    const text = std.unicode.utf8ToUtf16LeAllocZ(gpa, message) catch return;
    defer gpa.free(text);
    _ = MessageBoxW(0, text.ptr, wide("YASSP"), 0x10); // MB_ICONERROR
}

// Sent notifications (including WM_CHAR generated synchronously by an IME)
// can arrive inside another Win32 call. Only the outer pump enters the driver.
// The procedure reads only the window's retained DIB, never a borrowed frame.
const deferred = 0x8000; // WM_APP
const Signals = struct {
    cursor: win.HCURSOR,
    layer: *const Layer = undefined,
    minimized: bool = false,
    failed: bool = false,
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
                    p.x >= layer.size.width or p.y >= layer.size.height) return -1;
                const i: usize = @intCast(p.y * layer.size.width + p.x);
                return if (layer.pixels[i] >> 24 == 0) -1 else 1;
            },
            0x0020 => if (@as(u16, @truncate(@as(usize, @bitCast(lp)))) == 1) { // WM_SETCURSOR, HTCLIENT
                _ = SetCursor(signals.cursor);
                return 1;
            },
            user.wm_close, 0x0008, 0x0005, 0x0102, 0x0215, 0x007e => {
                if (msg == 0x0005) { // WM_SIZE: skip resize notifications caused by our own frames.
                    if (signals.minimized == (wp == 1)) return 0;
                    signals.minimized = wp == 1;
                }
                if (PostMessageW(hwnd, deferred + msg, wp, lp) == 0) signals.failed = true;
                return 0;
            },
            else => {},
        }
    }
    return user.DefWindowProcW(hwnd, msg, wp, lp);
}

const Live = struct {
    gpa: std.mem.Allocator,
    driver: t.Driver,
    hwnd: usize,
    layer: Layer,
    arrow: win.HCURSOR,
    hand: win.HCURSOR,
    signals: Signals,
    keys: Keys = .{},
    mouse: Mouse = .{},
    tracking: bool = false,
    wheel: i32 = 0,
    text_input: bool = false,
    chooser: @import("file_windows.zig").Chooser = .{},
    pending_popup: ?@import("menu.zig").Popup = null,
    menu_keys: [256]bool = @splat(false),
    done: bool = false,
    frame: ?t.Frame = null,
    anchor: ?Point = null,
    offscreen: bool = false,

    fn redraw(self: *Live) !void {
        const frame = self.frame orelse return error.MissingDesktopFrame;
        // A minimized popup has a synthetic offscreen position. Retain the
        // latest borrowed frame and apply it on restore instead of moving it.
        if (self.signals.minimized) return;
        const work = try workArea(MonitorFromWindow(self.hwnd, 2));
        const size = Size{ .width = @intCast(frame.bitmap.width), .height = @intCast(frame.bitmap.height) };
        if (self.anchor == null) {
            const center = centeredPosition(work, size, work);
            self.anchor = .{ .x = center.x -| frame.origin.x, .y = center.y -| frame.origin.y };
        }
        const pos = framePosition(self.anchor.?, frame.origin, size, work);
        self.offscreen = size.width > work.right - work.left or size.height > work.bottom - work.top;
        try self.layer.draw(self.hwnd, frame.bitmap, size, pos);
    }

    fn send(self: *Live, input: t.Input) !bool {
        const update = try self.driver.send(input);
        self.done = update.done;
        if (self.done) return false;
        if (update.frame) |frame| self.frame = frame;
        if (update.reset_position) self.anchor = null;
        if (update.frame != null or update.reset_position or input.kind == .restore) try self.redraw();
        if (update.topmost) |top| {
            const z: isize = if (top) -1 else -2; // HWND_TOPMOST / HWND_NOTOPMOST
            if (SetWindowPos(self.hwnd, @bitCast(z), 0, 0, 0, 0, 0x13) == 0) return error.WindowPositionFailed;
        }
        if (update.activate) {
            if (self.signals.minimized) _ = ShowWindow(self.hwnd, 9); // SW_RESTORE
            // Windows may decline focus stealing by a background process.
            _ = SetForegroundWindow(self.hwnd);
        }
        if (update.popup) |popup| self.pending_popup = popup;
        self.text_input = update.text_input;
        if (!self.text_input) self.keys.high = null;
        switch (input.kind) {
            .move, .down, .up, .double_click, .leave, .drag_end => {
                self.signals.cursor = if (update.pointer) self.hand else self.arrow;
                if (self.tracking) _ = SetCursor(self.signals.cursor);
            },
            else => {},
        }
        return update.draggable;
    }

    fn tick(self: *Live) !void {
        _ = try self.send(.{
            .kind = .tick,
            .screen = .{ .x = GetSystemMetrics(0), .y = GetSystemMetrics(1) },
            .hwnd = self.hwnd,
            .offscreen = self.offscreen,
        });
    }

    fn screenPoint(self: *Live, p: t.Point) !Point {
        var pos = Point{ .x = p.x, .y = p.y };
        if (ClientToScreen(self.hwnd, &pos) == 0) return error.WindowPositionFailed;
        return pos;
    }

    fn localPoint(self: *Live, p: Point) !t.Point {
        var pos = p;
        if (ScreenToClient(self.hwnd, &pos) == 0) return error.WindowPositionFailed;
        return .{ .x = pos.x, .y = pos.y };
    }

    fn drag(self: *Live, screen: Point) !void {
        if (self.mouse.begin(screen)) {
            _ = try self.send(.{ .kind = .drag_start, .point = self.mouse.drag.?.point });
            if (self.done) return;
        }
        if (!self.mouse.dragging) return;
        const work = try workArea(MonitorFromPoint(screen, 2));
        const origin = self.frame.?.origin;
        const pos = framePosition(self.mouse.movedAnchor(screen), origin, self.layer.size, work);
        self.anchor = .{ .x = pos.x -| origin.x, .y = pos.y -| origin.y };
        if (SetWindowPos(self.hwnd, 0, pos.x, pos.y, 0, 0, 0x15) == 0) return error.WindowPositionFailed;
    }

    fn buttonEvent(self: *Live, msg: u32, point: t.Point) !void {
        const button: u8 = @intCast((msg - 0x0201) / 3); // left, right, middle
        const operation = (msg - 0x0201) % 3; // down, up, double
        if (operation != 1) {
            const screen = try self.screenPoint(point);
            if (self.mouse.buttons == 0) {
                _ = SetCapture(self.hwnd);
                if (GetCapture() != self.hwnd) return error.MouseCaptureFailed;
            }
            self.mouse.press(button, operation == 2);
            const draggable = try self.send(.{ .kind = if (operation == 2) .double_click else .down, .button = button, .point = point });
            if (button == 0 and operation == 0 and draggable) self.mouse.arm(screen, self.anchor.?, point);
            return;
        }
        var end = point;
        if (button == 0 and self.mouse.drag != null) {
            const screen = try self.screenPoint(point);
            try self.drag(screen);
            if (self.done) return;
            if (self.mouse.dragging) end = try self.localPoint(screen);
        }
        const release = self.mouse.release(button);
        if (self.mouse.buttons == 0 and GetCapture() == self.hwnd) _ = ReleaseCapture();
        switch (release) {
            .up => _ = try self.send(.{ .kind = .up, .button = button, .point = end }),
            .drag_end => _ = try self.send(.{ .kind = .drag_end, .point = end }),
            .ignore => {},
        }
    }

    fn cancelMouse(self: *Live) !void {
        const mouse = self.mouse;
        self.mouse = .{};
        if (GetCapture() == self.hwnd) _ = ReleaseCapture();
        if (mouse.dragging) _ = try self.send(.{ .kind = .drag_end, .point = mouse.drag.?.point });
    }

    fn drop(self: *Live, hdrop: usize) !void {
        defer DragFinish(hdrop);
        var point: Point = undefined;
        _ = DragQueryPoint(hdrop, &point);
        const count = DragQueryFileW(hdrop, 0xffffffff, null, 0);
        var paths: std.ArrayList(u8) = .empty;
        defer paths.deinit(self.gpa);
        var path: std.ArrayList(u16) = .empty;
        defer path.deinit(self.gpa);
        for (0..count) |i| {
            const n = DragQueryFileW(hdrop, @intCast(i), null, 0);
            if (n == 0 or n == std.math.maxInt(u32)) return;
            try path.resize(self.gpa, n + 1);
            if (DragQueryFileW(hdrop, @intCast(i), path.items.ptr, n + 1) != n) return;
            if (!try appendPath(self.gpa, &paths, path.items[0..n])) return;
        }
        if (paths.items.len != 0) _ = try self.send(.{ .kind = .drop, .point = .{ .x = point.x, .y = point.y }, .text = paths.items });
    }

    fn handle(self: *Live, msg: *const user.Message) !void {
        const lp: usize = @bitCast(msg.lparam);
        const wp = msg.wparam;
        switch (msg.message) {
            deferred + user.wm_close => _ = try self.send(.{ .kind = .close }),
            deferred + 0x0005 => _ = try self.send(.{ .kind = if (wp == 1) .minimize else .restore }),
            deferred + 0x007e => try self.redraw(), // WM_DISPLAYCHANGE
            deferred + 0x0008 => { // WM_KILLFOCUS
                self.keys = .{};
                try self.cancelMouse();
                if (!self.done) _ = try self.send(.{ .kind = .focus_lost });
            },
            deferred + 0x0215 => if (GetCapture() != self.hwnd) try self.cancelMouse(), // WM_CAPTURECHANGED
            0x0100, 0x0104 => { // WM_KEYDOWN / WM_SYSKEYDOWN
                if (wp < self.menu_keys.len and self.menu_keys[wp]) {
                    // A held Enter or Escape belongs to the just-closed menu.
                    if (lp & (1 << 30) != 0) return;
                    self.menu_keys[wp] = false;
                }
                // Translate only keys typed into an already open input box;
                // a shortcut that opens one must not insert itself.
                const translate = self.text_input;
                if (wp <= 255) {
                    var key = self.keys.down(@intCast(wp), lp);
                    key.ctrl = GetKeyState(0x11) < 0;
                    key.shift = GetKeyState(0x10) < 0;
                    key.alt = GetKeyState(0x12) < 0 or lp & (1 << 29) != 0;
                    _ = try self.send(key);
                }
                if (self.done) return;
                if (translate and self.text_input) _ = TranslateMessage(msg);
                if (msg.message == 0x0104) _ = user.DispatchMessageW(msg); // Alt+F4, system menu
            },
            0x0102, deferred + 0x0102 => if (self.text_input) { // WM_CHAR
                var buf: [4]u8 = undefined;
                const text = self.keys.character(@truncate(wp), &buf) orelse return;
                for (0..@max(1, @as(u16, @truncate(lp)))) |_| {
                    _ = try self.send(.{ .kind = .text, .text = text });
                    if (!self.text_input or self.done) break;
                }
            },
            0x0200 => { // WM_MOUSEMOVE
                if (!self.tracking) {
                    var track = TrackMouse{ .hwnd = self.hwnd };
                    if (TrackMouseEvent(&track) == 0) return error.MouseTrackingFailed;
                    self.tracking = true;
                }
                const point = clientPoint(lp);
                if (self.mouse.drag != null) try self.drag(try self.screenPoint(point));
                if (!self.mouse.dragging and !self.done) _ = try self.send(.{ .kind = .move, .point = point });
            },
            0x0201...0x0209 => try self.buttonEvent(msg.message, clientPoint(lp)),
            0x020a => { // WM_MOUSEWHEEL positions are in screen coordinates.
                const steps = wheelSteps(&self.wheel, signedWord(wp >> 16));
                if (steps == 0) return;
                const screen = clientPoint(lp);
                const point = try self.localPoint(.{ .x = screen.x, .y = screen.y });
                _ = try self.send(.{ .kind = .wheel, .point = point, .wheel = steps });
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

    fn showPopup(self: *Live, popup: @import("menu.zig").Popup) !void {
        const selected = try @import("menu_windows.zig").choose(self.gpa, self.hwnd, popup, self.driver);
        for (&self.menu_keys, 0..) |*key, vk| key.* = GetKeyState(@intCast(vk)) < 0;
        if (selected) |cmd| {
            if (cmd.kind == .install) {
                self.chooser.show(self.hwnd, .archive) catch |err| std.log.warn("{s} ({t})", .{ lang.text(.archive_help), err });
            } else try self.driver.choose(cmd);
        }
    }

    fn collectArchive(self: *Live) !void {
        const selection = self.chooser.take(self.gpa) catch |err| {
            std.log.warn("{s} ({t})", .{ lang.text(.archive_help), err });
            return;
        } orelse return;
        defer self.gpa.free(selection);
        var storage: std.ArrayList(u8) = .empty;
        defer storage.deinit(self.gpa);
        if (try archiveInput(self.gpa, &storage, selection)) |input| _ = try self.send(input);
    }

    fn pump(self: *Live) !void {
        // Check the clock even under continuous input, unlike a low-priority
        // WM_TIMER. Sleep until the deadline or the next message when idle.
        var deadline = user.GetTickCount64() + 16;
        while (!self.done) {
            if (self.signals.failed) return error.PostMessageFailed;
            if (self.pending_popup) |popup| {
                // A startup menu must not delay the first show or configure
                // acknowledgement. No new scene tick may retire its snapshot.
                self.pending_popup = null;
                try self.showPopup(popup);
                continue;
            }
            const now = user.GetTickCount64();
            if (now >= deadline) {
                try self.collectArchive();
                if (self.done) break;
                try self.tick();
                if (self.done) break;
                deadline = user.GetTickCount64() + 16;
                if (self.pending_popup != null) continue;
            }
            var msg: user.Message = undefined;
            if (user.PeekMessageW(&msg, 0, 0, 0, 1) == 0) { // PM_REMOVE
                const timeout: u32 = @intCast(deadline -| user.GetTickCount64());
                if (user.MsgWaitForMultipleObjectsEx(0, null, timeout, 0x04ff, user.mwmo_inputavailable) == 0xffffffff)
                    return error.GetMessageFailed;
            } else if (msg.message == 0x0012) { // WM_QUIT
                return;
            } else if (msg.hwnd == self.hwnd) {
                try self.handle(&msg);
            } else {
                _ = TranslateMessage(&msg);
                _ = user.DispatchMessageW(&msg);
            }
        }
    }
};

pub fn live(io: std.Io, gpa: std.mem.Allocator, driver: t.Driver) !void {
    const previous = SetThreadDpiAwarenessContext(-3);
    if (previous == 0) return error.DpiAwarenessFailed;
    defer _ = SetThreadDpiAwarenessContext(previous);
    const arrow = LoadCursorW(null, @ptrFromInt(32512)) orelse return error.CursorUnavailable;
    const hand = LoadCursorW(null, @ptrFromInt(32649)) orelse return error.CursorUnavailable;
    const class = WindowClass{
        .name = wide("YASSP.Desktop"),
        .style = 8, // CS_DBLCLKS
        .proc = liveProcedure,
        .instance = GetModuleHandleW(null) orelse return error.ModuleHandleUnavailable,
        .cursor = arrow,
    };
    if (RegisterClassW(&class) == 0) return error.WindowClassRegistrationFailed;
    defer _ = UnregisterClassW(class.name, class.instance);
    const title = try std.unicode.utf8ToUtf16LeAllocZ(gpa, driver.title);
    defer gpa.free(title);
    const ex_style = 0x00080000 | 0x00040000 | 0x10; // LAYERED | APPWINDOW | ACCEPTFILES
    const style = 0x80000000 | 0x00080000 | 0x00020000; // POPUP | SYSMENU | MINIMIZEBOX
    const hwnd = CreateWindowExW(ex_style, class.name, title.ptr, style, 0, 0, 1, 1, 0, null, class.instance, null);
    if (hwnd == 0) return error.WindowCreationFailed;
    defer _ = user.DestroyWindow(hwnd);
    var state = Live{
        .gpa = gpa,
        .driver = driver,
        .hwnd = hwnd,
        .layer = try Layer.init(),
        .arrow = arrow,
        .hand = hand,
        .signals = .{ .cursor = arrow },
    };
    defer state.layer.deinit();
    defer state.chooser.deinit();
    state.signals.layer = &state.layer;
    _ = setWindowLong(hwnd, 0, @intFromPtr(&state.signals));
    if (user.getWindowLong(hwnd, 0) != @intFromPtr(&state.signals)) return error.WindowCreationFailed;
    defer _ = setWindowLong(hwnd, 0, 0);
    try state.tick();
    if (state.done) return;
    const first = state.frame orelse return error.MissingDesktopFrame;
    _ = ShowWindow(hwnd, 5);
    reportWindow(io, "desktop", first.bitmap);
    driver.presented.set(io);
    try state.pump();
}

const TrackMouse = extern struct {
    size: u32 = @sizeOf(TrackMouse),
    flags: u32 = 2, // TME_LEAVE
    hwnd: usize,
    hover_time: u32 = 0,
};

extern "user32" fn MessageBoxW(usize, win.LPCWSTR, win.LPCWSTR, u32) callconv(.winapi) i32;
extern "user32" fn PostMessageW(usize, u32, usize, isize) callconv(.winapi) i32;
extern "user32" fn GetKeyState(i32) callconv(.winapi) i16;
extern "user32" fn SetForegroundWindow(usize) callconv(.winapi) i32;
extern "user32" fn SetWindowPos(usize, usize, i32, i32, i32, i32, u32) callconv(.winapi) i32;
extern "user32" fn MonitorFromPoint(Point, u32) callconv(.winapi) ?win.HANDLE;
extern "user32" fn SetCursor(win.HCURSOR) callconv(.winapi) ?win.HCURSOR;
extern "user32" fn TrackMouseEvent(*TrackMouse) callconv(.winapi) i32;
extern "user32" fn ClientToScreen(usize, *Point) callconv(.winapi) i32;
extern "user32" fn ScreenToClient(usize, *Point) callconv(.winapi) i32;
extern "user32" fn SetCapture(usize) callconv(.winapi) usize;
extern "user32" fn GetCapture() callconv(.winapi) usize;
extern "user32" fn ReleaseCapture() callconv(.winapi) i32;
extern "shell32" fn DragFinish(usize) callconv(.winapi) void;
extern "shell32" fn DragQueryPoint(usize, *Point) callconv(.winapi) i32;
extern "shell32" fn DragQueryFileW(usize, u32, ?[*]u16, u32) callconv(.winapi) u32;

const WindowClass = extern struct {
    style: u32 = 0,
    proc: *const @TypeOf(procedure) = procedure,
    class_extra: i32 = 0,
    window_extra: i32 = @sizeOf(usize),
    instance: win.HANDLE,
    icon: ?win.HICON = null,
    cursor: ?win.HCURSOR,
    brush: ?win.HBRUSH = null,
    menu: ?win.LPCWSTR = null,
    name: win.LPCWSTR = wide("YASSP.Surface"),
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
extern "kernel32" fn GetModuleHandleW(?win.LPCWSTR) callconv(.winapi) ?win.HANDLE;
extern "kernel32" fn GetStdHandle(u32) callconv(.winapi) ?win.HANDLE;
extern "user32" fn SetThreadDpiAwarenessContext(isize) callconv(.winapi) isize;
extern "user32" fn RegisterClassW(*const WindowClass) callconv(.winapi) u16;
extern "user32" fn UnregisterClassW(win.LPCWSTR, win.HANDLE) callconv(.winapi) i32;
// MAKEINTRESOURCEW encodes an integer (possibly odd) rather than a string.
extern "user32" fn LoadCursorW(?win.HANDLE, *const anyopaque) callconv(.winapi) ?win.HCURSOR;
extern "user32" fn GetSystemMetrics(i32) callconv(.winapi) i32;
extern "user32" fn CreateWindowExW(u32, win.LPCWSTR, ?win.LPCWSTR, u32, i32, i32, i32, i32, usize, ?win.HANDLE, win.HANDLE, ?*anyopaque) callconv(.winapi) usize;
extern "user32" fn SetWindowLongW(usize, i32, usize) callconv(.winapi) usize;
extern "user32" fn SetWindowLongPtrW(usize, i32, usize) callconv(.winapi) usize;
extern "user32" fn ShowWindow(usize, i32) callconv(.winapi) i32;
extern "user32" fn GetWindowRect(usize, *Rect) callconv(.winapi) i32;
extern "user32" fn SetWindowRgn(usize, *anyopaque, i32) callconv(.winapi) i32;
extern "gdi32" fn CreateRectRgn(i32, i32, i32, i32) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn ExtCreateRegion(?*anyopaque, u32, *const RegionData) callconv(.winapi) ?*anyopaque;
extern "gdi32" fn CombineRgn(*anyopaque, *anyopaque, *anyopaque, i32) callconv(.winapi) i32;
extern "user32" fn MonitorFromWindow(usize, u32) callconv(.winapi) ?win.HANDLE;
extern "user32" fn GetMonitorInfoW(win.HANDLE, *MonitorInfo) callconv(.winapi) i32;
extern "user32" fn TranslateMessage(*const user.Message) callconv(.winapi) i32;
extern "user32" fn UpdateLayeredWindow(usize, ?win.HDC, *const Point, *const Size, win.HDC, *const Point, u32, *const [4]u8, u32) callconv(.winapi) i32;
extern "gdi32" fn CreateCompatibleDC(?win.HDC) callconv(.winapi) ?win.HDC;
extern "gdi32" fn DeleteDC(win.HDC) callconv(.winapi) i32;
extern "gdi32" fn CreateDIBSection(win.HDC, *const BitmapInfoHeader, u32, *[*]u32, ?win.HANDLE, u32) callconv(.winapi) ?win.HANDLE;
extern "gdi32" fn SelectObject(win.HDC, win.HANDLE) callconv(.winapi) ?win.HANDLE;
extern "gdi32" fn DeleteObject(win.HANDLE) callconv(.winapi) i32;

test "GUI launch skips absent and invalid standard handles but keeps redirected stderr" {
    try std.testing.expect(diagnosticHandle(null) == null);
    try std.testing.expect(diagnosticHandle(win.INVALID_HANDLE_VALUE) == null);
    const redirected: win.HANDLE = @ptrFromInt(0x100);
    try std.testing.expectEqual(redirected, diagnosticHandle(redirected) orelse return error.RedirectionLost);
}

test "opening and closing a balloon against a monitor edge does not walk the shell" {
    const work = Rect{ .left = -1280, .top = -60, .right = 0, .bottom = 900 };
    const shell = Size{ .width = 200, .height = 400 };
    const anchor = Point{ .x = -1130, .y = 200 };
    try std.testing.expectEqual(Point{ .x = -1280, .y = 160 }, framePosition(anchor, .{ .x = -280, .y = -40 }, .{ .width = 480, .height = 440 }, work));
    try std.testing.expectEqual(Point{ .x = -1130, .y = 200 }, framePosition(anchor, .{}, shell, work));
    try std.testing.expectEqual(Point{ .x = -1165, .y = 205 }, framePosition(anchor, .{ .x = -35, .y = 5 }, shell, work));
}

test "captured motion left of the client crosses the drag threshold only once and consumes release" {
    const start = Point{ .x = -210, .y = -45 };
    const anchor = Point{ .x = -235, .y = -100 };
    var mouse: Mouse = .{};
    mouse.press(0, false);
    mouse.arm(start, anchor, .{ .x = 25, .y = 55 });
    try std.testing.expect(!mouse.begin(.{ .x = -213, .y = -46 }));
    try std.testing.expect(mouse.begin(.{ .x = -214, .y = -46 }));
    try std.testing.expect(!mouse.begin(.{ .x = -241, .y = -46 }));
    try std.testing.expectEqual(Point{ .x = -266, .y = -101 }, mouse.movedAnchor(.{ .x = -241, .y = -46 }));
    try std.testing.expectEqual(.drag_end, mouse.release(0));
    try std.testing.expectEqual(.ignore, mouse.release(0));
    try std.testing.expectEqual(t.Point{ .x = -6, .y = -1 }, clientPoint(0xffff_fffa));
}

test "double-click up is suppressed without losing an independent button or the next click" {
    var mouse: Mouse = .{};
    mouse.press(1, true);
    mouse.press(2, false);
    try std.testing.expectEqual(.ignore, mouse.release(1));
    try std.testing.expectEqual(.up, mouse.release(2));
    mouse.press(0, false);
    try std.testing.expect(!mouse.begin(.{ .x = 200, .y = 100 }));
    try std.testing.expectEqual(.up, mouse.release(0));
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

test "translated text joins split UTF-16 pairs, never inserts control keys or stale surrogates" {
    var keys: Keys = .{};
    var buf: [4]u8 = undefined;
    try std.testing.expect(keys.character(13, &buf) == null);
    try std.testing.expect(keys.character(0xd842, &buf) == null);
    try std.testing.expectEqualStrings("𠮷", keys.character(0xdfb7, &buf) orelse return error.MissingCharacter);
    try std.testing.expect(keys.character(0xd842, &buf) == null);
    try std.testing.expectEqualStrings("か", keys.character('か', &buf) orelse return error.MissingCharacter);
    try std.testing.expect(keys.character(0xdfb7, &buf) == null);
}

test "installer dialog cancellation and typed non-archives do not become file drops" {
    const gpa = std.testing.allocator;
    var storage: std.ArrayList(u8) = .empty;
    defer storage.deinit(gpa);
    try std.testing.expect(try archiveInput(gpa, &storage, null) == null);
    try std.testing.expect(try archiveInput(gpa, &storage, wide("C:\\pack.nar.txt")) == null);
}

test "installer accepts mixed case archives, preserving full UTF-16 and UNC paths" {
    const gpa = std.testing.allocator;
    inline for (.{ "C:\\私のフォルダ\\さくら.NaR", "\\\\server\\share\\My Ghost.ZIP" }) |path| {
        var storage: std.ArrayList(u8) = .empty;
        defer storage.deinit(gpa);
        const input = try archiveInput(gpa, &storage, wide(path)) orelse return error.ExpectedArchive;
        try std.testing.expectEqual(.drop, input.kind);
        try std.testing.expectEqualStrings(path, input.text);
    }
}

test "file drop joins Windows paths with SOH and rejects SHIORI delimiters" {
    var paths: std.ArrayList(u8) = .empty;
    defer paths.deinit(std.testing.allocator);
    try std.testing.expect(try appendPath(std.testing.allocator, &paths, wide("C:\\桜.txt")));
    try std.testing.expect(try appendPath(std.testing.allocator, &paths, wide("D:\\two")));
    try std.testing.expect(!try appendPath(std.testing.allocator, &paths, wide("bad\r\nID: Other")));
    try std.testing.expect(!try appendPath(std.testing.allocator, &paths, wide("bad\x01next")));
    try std.testing.expectEqualStrings("C:\\桜.txt\x01D:\\two", paths.items);
}

test "layered DIB is top-down premultiplied BGRA with zero RGB in transparent holes" {
    var pixels = [_]model.Pixel{
        .{ .r = 255, .g = 127, .b = 31, .a = 128 },
        .{ .r = 255, .g = 255, .b = 255, .a = 0 },
        .{ .r = 0, .g = 1, .b = 2, .a = 255 },
        .{ .r = 255, .g = 0, .b = 0, .a = 255 },
    };
    const image = model.Bitmap{ .width = 2, .height = 2, .pixels = &pixels };
    var dib: [4]u32 = undefined;
    paint(&dib, image, .{ .width = 2, .height = 2 });
    try std.testing.expectEqualSlices(u32, &.{ 0x80804010, 0, 0xff000102, 0xffff0000 }, &dib);
    try std.testing.expectEqual(255, pixels[0].r);
}

test "zoomed hit test follows the displayed alpha on a monitor left of the primary" {
    var pixels = [_]model.Pixel{
        .{ .r = 255, .g = 255, .b = 255, .a = 0 },
        .{ .r = 255, .g = 255, .b = 255, .a = 1 },
    };
    const image = model.Bitmap{ .width = 2, .height = 1, .pixels = &pixels };
    var dib: [3]u32 = undefined;
    paint(&dib, image, .{ .width = 3, .height = 1 });
    try std.testing.expectEqualSlices(u32, &.{ 0, 0x01010101, 0x01010101 }, &dib);
    const rect = Rect{ .left = -4, .top = -2, .right = -1, .bottom = -1 };
    try std.testing.expect(!hit(image, rect, 0xfffe_fffc));
    try std.testing.expect(hit(image, rect, 0xfffe_fffd));
    try std.testing.expect(!hit(image, rect, 0xfffe_ffff));
    try std.testing.expect(!hit(image, rect, 0xfffd_fffd));
}

test "window input region excludes clear holes but includes low-alpha edge pixels" {
    const row = [_]u32{ 0, 0x01000000, 0xff000000, 0, 0, 0x02000000 };
    var cursor: usize = 0;
    var data: RegionData = .{};
    while (nextRun(&row, &cursor, 5)) |r| data.append(r);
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
    const pos = centeredPosition(old, .{ .width = 400, .height = 200 }, work);
    try std.testing.expectEqual(Point{ .x = 0, .y = 200 }, pos);
}

test "zoom respects negative monitor work coordinates and maximizes oversized visibility" {
    const work = Rect{ .left = -1280, .top = -720, .right = -40, .bottom = -20 };
    const old = Rect{ .left = -200, .top = -140, .right = -40, .bottom = -20 };
    const pos = centeredPosition(old, .{ .width = 320, .height = 240 }, work);
    try std.testing.expectEqual(Point{ .x = -360, .y = -260 }, pos);
    const oversized = centeredPosition(old, .{ .width = 1600, .height = 1200 }, work);
    try std.testing.expectEqual(Point{ .x = -1280, .y = -720 }, oversized);
    const centered = centeredPosition(work, .{ .width = 1600, .height = 1200 }, work);
    try std.testing.expectEqual(Point{ .x = -1460, .y = -970 }, centered);
}

test "wheel consumes all ticks, carrying signed fractions through direction changes" {
    const size = Size{ .width = 8, .height = 12 };
    var wheel: i32 = 0;
    const enlarged = nextZoom(size, 4, wheelZoom(&wheel, 270).?);
    try std.testing.expectEqual(6, enlarged);
    try std.testing.expect(wheelZoom(&wheel, -90) == null);
    try std.testing.expect(wheelZoom(&wheel, -30) == null);
    try std.testing.expectEqual(4, nextZoom(size, enlarged, wheelZoom(&wheel, -150).?));
    for (0..3) |_| try std.testing.expect(wheelZoom(&wheel, 30) == null);
    try std.testing.expectEqual(5, nextZoom(size, 4, wheelZoom(&wheel, 30).?));
}

test "wheel bursts stop at the last allowed zoom instead of skipping valid steps" {
    const small = Size{ .width = 10, .height = 10 };
    const large = Size{ .width = 4096, .height = 4096 };
    var wheel: i32 = 0;
    try std.testing.expectEqual(8, nextZoom(large, 4, wheelZoom(&wheel, 1200).?));
    try std.testing.expectEqual(16, nextZoom(small, 4, wheelZoom(&wheel, 32767).?));
    try std.testing.expectEqual(1, nextZoom(small, 16, wheelZoom(&wheel, -32768).?));
}

test "zoom preserves thin surfaces and refuses a DIB above the surface pixel budget" {
    const thin = Size{ .width = 1, .height = 40 };
    try std.testing.expectEqual(Size{ .width = 1, .height = 10 }, scaled(thin, 1));
    try std.testing.expectEqual(Size{ .width = 10, .height = 15 }, scaled(.{ .width = 8, .height = 12 }, 5));
    const large = Size{ .width = 8192, .height = 8192 };
    try std.testing.expectEqual(4, nextZoom(large, 4, .{ .steps = 1 }));
    try std.testing.expectEqual(4, nextZoom(thin, 1, .reset));
}
