//! Native per-pixel-alpha Surface preview.
const std = @import("std");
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

pub fn show(io: std.Io, _: std.mem.Allocator, image: model.Bitmap) !void {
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
    const hwnd = CreateWindowExW(layered, class.name, wide("YASSP · Surface"), popup, x, y, size.width, size.height, 0, null, class.instance, null);
    if (hwnd == 0) return error.WindowCreationFailed;
    defer _ = user.DestroyWindow(hwnd);
    _ = setWindowLong(hwnd, 0, @intFromPtr(&image));
    if (user.getWindowLong(hwnd, 0) != @intFromPtr(&image)) return error.WindowCreationFailed;

    try present(hwnd, image, size);
    _ = ShowWindow(hwnd, 5); // SW_SHOW
    var buf: [64]u8 = undefined;
    try std.Io.File.stderr().writeStreamingAll(io, try std.fmt.bufPrint(&buf, "preview: windows {d}x{d}\n", .{ image.width, image.height }));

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

fn wheelZoom(remainder: *i32, delta: i16) ?Zoom {
    remainder.* += delta;
    const steps = @divTrunc(remainder.*, 120);
    remainder.* = @rem(remainder.*, 120);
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
    // When oversized, reverse the limits to keep the entire work area covered.
    const right = work.right - size.width;
    const bottom = work.bottom - size.height;
    return .{
        .x = std.math.clamp(x, @min(work.left, right), @max(work.left, right)),
        .y = std.math.clamp(y, @min(work.top, bottom), @max(work.top, bottom)),
    };
}

// HTTRANSPARENT only searches the calling thread's windows. Give the window
// manager the actual shape too, so unrelated processes receive hole clicks.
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
            data.append(r);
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
    const monitor = MonitorFromWindow(hwnd, 2) orelse return error.WindowPositionFailed; // MONITOR_DEFAULTTONEAREST
    var info = MonitorInfo{};
    if (GetMonitorInfoW(monitor, &info) == 0) return error.WindowPositionFailed;
    const position = centeredPosition(rect, size, info.work);
    // UpdateLayeredWindow retains the result, not the source DC or DIB.
    const dc = CreateCompatibleDC(null) orelse return error.DeviceContextFailed;
    defer _ = DeleteDC(dc);
    const header = BitmapInfoHeader{ .width = size.width, .height = -size.height };
    var pixels: [*]u32 = undefined;
    const dib = CreateDIBSection(dc, &header, 0, &pixels, null, 0) orelse return error.BitmapCreationFailed;
    defer _ = DeleteObject(dib);
    paint(pixels, image, size);
    try shape(hwnd, pixels, size);
    const old = SelectObject(dc, dib) orelse return error.BitmapSelectionFailed;
    defer _ = SelectObject(dc, old);
    const origin = Point{ .x = 0, .y = 0 };
    const blend = [4]u8{ 0, 0, 255, 1 }; // AC_SRC_OVER, full opacity, AC_SRC_ALPHA
    if (UpdateLayeredWindow(hwnd, null, &position, &size, dc, &origin, 0, &blend, 2) == 0)
        return error.LayeredWindowUpdateFailed;
}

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
extern "user32" fn SetThreadDpiAwarenessContext(isize) callconv(.winapi) isize;
extern "user32" fn RegisterClassW(*const WindowClass) callconv(.winapi) u16;
extern "user32" fn UnregisterClassW(win.LPCWSTR, win.HANDLE) callconv(.winapi) i32;
extern "user32" fn LoadCursorW(?win.HANDLE, win.LPCWSTR) callconv(.winapi) ?win.HCURSOR;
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
