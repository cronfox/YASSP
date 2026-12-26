const std = @import("std");
const model = @import("surface/model.zig");
const Bitmap = model.Bitmap;

// SDL3 ABI from SDL_events.h, SDL_video.h and SDL_surface.h. Only the
// prefixes we consume are named; the event union has SDL's full size.
const Window = opaque {};
const Surface = opaque {};
const rgba32 = if (@import("builtin").cpu.arch.endian() == .little) 0x16762004 else 0x16462004;
const Point = extern struct { x: c_int, y: c_int };
const Rect = extern struct {
    x: c_int,
    y: c_int,
    w: c_int,
    h: c_int,

    fn center(self: Rect) Point {
        return .{ .x = self.x + @divFloor(self.w, 2), .y = self.y + @divFloor(self.h, 2) };
    }

    fn onScreen(self: Rect, width: c_int, height: c_int) Rect {
        // RandR can advertise a larger mode than the actual X root.
        const x = @max(0, self.x);
        const y = @max(0, self.y);
        const right = @min(width, self.x + self.w);
        const bottom = @min(height, self.y + self.h);
        if (right <= x or bottom <= y) return .{ .x = 0, .y = 0, .w = width, .h = height };
        return .{ .x = x, .y = y, .w = right - x, .h = bottom - y };
    }

    fn place(self: Rect, anchor: Point, size: Size) Point {
        const w: c_int = @intCast(size.w);
        const h: c_int = @intCast(size.h);
        // Keep the window inside the work area, or the work area inside
        // the window on any axis too large to fit.
        const right = self.x + self.w - w;
        const bottom = self.y + self.h - h;
        return .{
            .x = std.math.clamp(anchor.x - @divFloor(w, 2), @min(self.x, right), @max(self.x, right)),
            .y = std.math.clamp(anchor.y - @divFloor(h, 2), @min(self.y, bottom), @max(self.y, bottom)),
        };
    }
};
const Event = extern union {
    kind: u32,
    key: extern struct { header: [24]u8, scancode: u32, key: u32, modifiers: u16 },
    button: extern struct { header: [24]u8, button: u8, down: bool, clicks: u8, padding: u8, x: f32, y: f32 },
    wheel: extern struct { header: [24]u8, x: f32, y: f32, direction: u32 },
    padding: [16]u64,
};

const SDL = struct {
    Init: *const fn (u32) callconv(.c) bool,
    Quit: *const fn () callconv(.c) void,
    GetError: *const fn () callconv(.c) [*:0]const u8,
    GetCurrentVideoDriver: *const fn () callconv(.c) ?[*:0]const u8,
    SetHintWithPriority: *const fn ([*:0]const u8, [*:0]const u8, c_uint) callconv(.c) bool,
    CreateWindow: *const fn ([*:0]const u8, c_int, c_int, u64) callconv(.c) ?*Window,
    DestroyWindow: *const fn (*Window) callconv(.c) void,
    GetWindowSize: *const fn (*Window, *c_int, *c_int) callconv(.c) bool,
    SetWindowSize: *const fn (*Window, c_int, c_int) callconv(.c) bool,
    GetWindowPosition: *const fn (*Window, *c_int, *c_int) callconv(.c) bool,
    GetDisplayForWindow: *const fn (*Window) callconv(.c) u32,
    GetDisplayUsableBounds: *const fn (u32, *Rect) callconv(.c) bool,
    SetWindowPosition: *const fn (*Window, c_int, c_int) callconv(.c) bool,
    GetGlobalMouseState: *const fn (*f32, *f32) callconv(.c) u32,
    SetWindowHitTest: *const fn (*Window, *const fn (*Window, *const Point, *anyopaque) callconv(.c) c_int, *anyopaque) callconv(.c) bool,
    GetWindowProperties: *const fn (*Window) callconv(.c) u32,
    GetPointerProperty: *const fn (u32, [*:0]const u8, ?*anyopaque) callconv(.c) ?*anyopaque,
    GetNumberProperty: *const fn (u32, [*:0]const u8, i64) callconv(.c) i64,
    CreateSurfaceFrom: *const fn (c_int, c_int, c_uint, *anyopaque, c_int) callconv(.c) ?*Surface,
    DestroySurface: *const fn (*Surface) callconv(.c) void,
    GetWindowSurface: *const fn (*Window) callconv(.c) ?*Surface,
    FillSurfaceRect: *const fn (*Surface, ?*const anyopaque, u32) callconv(.c) bool,
    BlitSurfaceScaled: *const fn (*Surface, ?*const anyopaque, *Surface, ?*const anyopaque, c_int) callconv(.c) bool,
    UpdateWindowSurface: *const fn (*Window) callconv(.c) bool,
    WaitEvent: *const fn (*Event) callconv(.c) bool,
    GetKeyFromScancode: *const fn (u32, u16, bool) callconv(.c) u32,

    fn useLogicalCoordinates(self: *const SDL) !void {
        // wl_surface input regions always use logical coordinates. Override
        // the pixel-coordinate compatibility mode even if set in the environment.
        const hint_override = 2;
        if (!self.SetHintWithPriority("SDL_VIDEO_WAYLAND_SCALE_TO_DISPLAY", "0", hint_override)) return self.failed();
    }

    fn keySymbol(self: *const SDL, scancode: u32, key: u32, modifiers: u16) u32 {
        if (modifiers == 0 or scancode == 0) return key;
        const symbol = self.GetKeyFromScancode(scancode, modifiers, false);
        return if (symbol == 0) key else symbol;
    }

    fn failed(self: *const SDL) error{SDLFailure} {
        std.debug.print("SDL: {s}\n", .{self.GetError()});
        return error.SDLFailure;
    }

    fn blit(self: *const SDL, image: *Surface, dst: *Surface) !void {
        // Source-over onto transparent black produces compositor-ready
        // premultiplied RGBA, without writing to the caller's straight RGBA.
        if (!self.FillSurfaceRect(dst, null, 0) or
            !self.BlitSurfaceScaled(image, null, dst, null, 0)) return self.failed();
    }
};

fn load(comptime T: type, lib: *std.DynLib, comptime prefix: []const u8) !T {
    var api: T = undefined;
    inline for (comptime std.meta.fieldNames(T)) |name| {
        @field(api, name) = lib.lookup(@FieldType(T, name), prefix ++ name) orelse {
            std.debug.print("Missing symbol: {s}\n", .{prefix ++ name});
            return error.MissingLibrarySymbol;
        };
    }
    return api;
}

const Size = struct {
    w: u32,
    h: u32,

    fn zoom(self: Size, quarters: u32) ?Size {
        const w = @max(1, (self.w * quarters + 2) / 4);
        const h = @max(1, (self.h * quarters + 2) / 4);
        if (w > 32768 or h > 32768 or @as(u64, w) * h > 64 * 1024 * 1024) return null;
        return .{ .w = w, .h = h };
    }
};

const Zoom = struct {
    quarters: u32 = 4,
    remainder: f32 = 0,

    fn key(self: *Zoom, code: u32) u32 {
        self.quarters = switch (code) {
            '+', '=', 0x40000057 => @min(16, self.quarters + 1),
            '-', 0x40000056 => @max(1, self.quarters - 1),
            '0', 0x40000062 => 4,
            else => self.quarters,
        };
        return self.quarters;
    }

    fn resize(self: *Zoom, native: Size, previous: u32) ?Size {
        // A burst may cross the allocation limit. Keep every step that
        // fits, and don't issue a resize when already at the limit.
        while (self.quarters != previous) : (self.quarters -= 1) {
            if (native.zoom(self.quarters)) |size| return size;
        }
        return null;
    }

    fn wheel(self: *Zoom, y: f32, direction: u32) u32 {
        self.remainder += if (direction == 1) -y else y;
        const ticks = @trunc(self.remainder);
        self.remainder -= ticks;
        const current: f32 = @floatFromInt(self.quarters);
        self.quarters = @intFromFloat(std.math.clamp(current + ticks, 1, 16));
        return self.quarters;
    }
};

// SDL's nearest blitter truncates the step to 16.16 before centering.
fn sample(step: u32, coordinate: u32) u32 {
    return (step / 2 + coordinate * step) >> 16;
}

const Run = struct { start: u32, end: u32 };
const Row = struct {
    pixels: []const model.Pixel,
    width: u32,
    step: u32,
    x: u32 = 0,

    fn opaqueAt(self: Row, x: u32) bool {
        return self.pixels[sample(self.step, x)].a != 0;
    }

    fn next(self: *Row) ?Run {
        while (self.x < self.width and !self.opaqueAt(self.x)) self.x += 1;
        if (self.x == self.width) return null;
        const start = self.x;
        self.x += 1;
        while (self.x < self.width and self.opaqueAt(self.x)) self.x += 1;
        return .{ .start = start, .end = self.x };
    }
};

const View = struct {
    image: Bitmap,
    size: Size,

    fn row(self: View, y: u32) Row {
        const source_y = sample((self.image.height << 16) / self.size.h, y);
        const start = source_y * self.image.width;
        return .{
            .pixels = self.image.pixels[start..][0..self.image.width],
            .width = self.size.w,
            .step = (self.image.width << 16) / self.size.w,
        };
    }

    fn hit(self: View, x: c_int, y: c_int) bool {
        if (x < 0 or y < 0 or x >= self.size.w or y >= self.size.h) return false;
        return self.row(@intCast(y)).opaqueAt(@intCast(x));
    }

    fn drag(_: *Window, point: *const Point, data: *anyopaque) callconv(.c) c_int {
        const self: *const View = @ptrCast(@alignCast(data));
        return @intFromBool(self.hit(point.x, point.y)); // SDL_HITTEST_DRAGGABLE
    }
};

// SDL_SetWindowShape only sets ShapeInput on X11 (not ShapeBounding on
// uncomposited displays) and doesn't set a Wayland input region. Use the
// native window properties to mask both backends, only on size changes.
const X11 = struct {
    XDisplayWidth: *const fn (*anyopaque, c_int) callconv(.c) c_int,
    XDisplayHeight: *const fn (*anyopaque, c_int) callconv(.c) c_int,
    XCreateBitmapFromData: *const fn (*anyopaque, c_ulong, [*]const u8, c_uint, c_uint) callconv(.c) c_ulong,
    XShapeCombineMask: *const fn (*anyopaque, c_ulong, c_int, c_int, c_int, c_ulong, c_int) callconv(.c) void,
    XFreePixmap: *const fn (*anyopaque, c_ulong) callconv(.c) c_int,

    fn bounds(self: X11, sdl: *const SDL, window: *Window, props: u32) !Rect {
        const display = sdl.GetPointerProperty(props, "SDL.window.x11.display", null) orelse return sdl.failed();
        const screen: c_int = @intCast(sdl.GetNumberProperty(props, "SDL.window.x11.screen", 0));
        const w = self.XDisplayWidth(display, screen);
        const h = self.XDisplayHeight(display, screen);
        var area: Rect = undefined;
        if (!sdl.GetDisplayUsableBounds(sdl.GetDisplayForWindow(window), &area)) return .{ .x = 0, .y = 0, .w = w, .h = h };
        return area.onScreen(w, h);
    }

    fn zoomPosition(self: X11, sdl: *const SDL, window: *Window, props: u32, size: Size) !Point {
        var old: Rect = undefined;
        if (!sdl.GetWindowPosition(window, &old.x, &old.y) or !sdl.GetWindowSize(window, &old.w, &old.h)) return sdl.failed();
        const area = try self.bounds(sdl, window, props);
        return area.place(old.center(), size);
    }

    fn shape(self: X11, allocator: std.mem.Allocator, sdl: *const SDL, props: u32, view: View) !void {
        const display = sdl.GetPointerProperty(props, "SDL.window.x11.display", null) orelse return sdl.failed();
        const window: c_ulong = @intCast(sdl.GetNumberProperty(props, "SDL.window.x11.window", 0));
        const stride = (view.size.w + 7) / 8;
        const bits = try allocator.alloc(u8, stride * view.size.h);
        defer allocator.free(bits);
        @memset(bits, 0);
        for (0..view.size.h) |y| {
            var row = view.row(@intCast(y));
            while (row.next()) |run| {
                for (run.start..run.end) |x| bits[y * stride + x / 8] |= @as(u8, 1) << @truncate(x);
            }
        }
        const mask = self.XCreateBitmapFromData(display, window, bits.ptr, view.size.w, view.size.h);
        if (mask == 0) return error.X11MaskFailed;
        defer _ = self.XFreePixmap(display, mask);
        // ShapeBounding clips input as well as output.
        self.XShapeCombineMask(display, window, 0, 0, 0, mask, 0);
    }
};

const Wayland = struct {
    const Proxy = *opaque {};
    const Interface = *const opaque {};
    const Listener = extern struct {
        global: *const fn (*Globals, Proxy, u32, [*:0]const u8, u32) callconv(.c) void,
        remove: *const fn (*Globals, Proxy, u32) callconv(.c) void,
    };
    const Globals = struct {
        name: ?u32 = null,

        fn global(self: *Globals, _: Proxy, name: u32, interface: [*:0]const u8, _: u32) callconv(.c) void {
            if (std.mem.eql(u8, std.mem.span(interface), "wl_compositor")) self.name = name;
        }

        fn remove(self: *Globals, _: Proxy, name: u32) callconv(.c) void {
            if (self.name == name) self.name = null;
        }
    };

    registry_interface: Interface,
    compositor_interface: Interface,
    region_interface: Interface,
    proxy_add_listener: *const fn (Proxy, *const Listener, *Globals) callconv(.c) c_int,
    proxy_destroy: *const fn (Proxy) callconv(.c) void,
    proxy_get_version: *const fn (Proxy) callconv(.c) u32,
    display_roundtrip: *const fn (Proxy) callconv(.c) c_int,
    proxy_marshal_flags: *const fn (Proxy, u32, ?Interface, u32, u32, ...) callconv(.c) ?Proxy,

    // Bind just wl_compositor v1 on SDL's display. Opcodes and argument
    // order follow the inline requests in wayland-client-protocol.h.
    fn bind(self: *const Wayland, sdl: *const SDL, props: u32) !Proxy {
        const display: Proxy = @ptrCast(sdl.GetPointerProperty(props, "SDL.window.wayland.display", null) orelse return sdl.failed());
        const registry = self.proxy_marshal_flags(display, 1, self.registry_interface, self.proxy_get_version(display), 0, @as(?Proxy, null)) orelse return error.WaylandRegistry;
        defer self.proxy_destroy(registry);
        var globals: Globals = .{};
        const listener: Listener = .{ .global = Globals.global, .remove = Globals.remove };
        if (self.proxy_add_listener(registry, &listener, &globals) != 0 or self.display_roundtrip(display) < 0) return error.WaylandRegistry;
        const name = globals.name orelse return error.WaylandCompositor;
        return self.proxy_marshal_flags(registry, 0, self.compositor_interface, 1, 0, name, "wl_compositor".ptr, @as(u32, 1), @as(?Proxy, null)) orelse error.WaylandCompositor;
    }

    fn shape(self: *const Wayland, compositor: Proxy, sdl: *const SDL, props: u32, view: View) !void {
        const surface: Proxy = @ptrCast(sdl.GetPointerProperty(props, "SDL.window.wayland.surface", null) orelse return sdl.failed());
        const region = self.proxy_marshal_flags(compositor, 1, self.region_interface, 1, 0, @as(?Proxy, null)) orelse return error.WaylandRegion;
        defer _ = self.proxy_marshal_flags(region, 0, null, 1, 1);
        for (0..view.size.h) |y| {
            var row = view.row(@intCast(y));
            while (row.next()) |run| {
                _ = self.proxy_marshal_flags(region, 1, null, 1, 0, run.start, @as(u32, @intCast(y)), run.end - run.start, @as(u32, 1));
            }
        }
        // The next SDL presentation commits the double-buffered region.
        _ = self.proxy_marshal_flags(surface, 5, null, self.proxy_get_version(surface), 0, region);
    }
};

pub fn show(io: std.Io, allocator: std.mem.Allocator, image: Bitmap) !void {
    var lib = try std.DynLib.open("libSDL3.so.0");
    defer lib.close();
    const sdl = try load(SDL, &lib, "SDL_");
    defer sdl.Quit();
    try sdl.useLogicalCoordinates();
    if (!sdl.Init(0x20)) return sdl.failed(); // SDL_INIT_VIDEO
    const driver = std.mem.span(sdl.GetCurrentVideoDriver() orelse return sdl.failed());
    const x11 = std.mem.eql(u8, driver, "x11");
    if (!x11 and !std.mem.eql(u8, driver, "wayland")) return error.UnsupportedVideoDriver;

    const w: c_int = @intCast(image.width);
    const h: c_int = @intCast(image.height);
    const source = sdl.CreateSurfaceFrom(w, h, rgba32, image.pixels.ptr, w * 4) orelse return sdl.failed();
    defer sdl.DestroySurface(source);

    const title = "YASSP · Surface";
    const flags = 0x40000000 | 0x10; // SDL_WINDOW_TRANSPARENT | SDL_WINDOW_BORDERLESS
    // Request an ARGB visual on X11, but paint through the CPU framebuffer.
    // Servers without GLX can still display the binary shape.
    if (x11) _ = sdl.SetHintWithPriority("SDL_FRAMEBUFFER_ACCELERATION", "0", 1);
    const argb = if (x11) sdl.CreateWindow(title, w, h, flags | 0x2) else null;
    const window = argb orelse sdl.CreateWindow(title, w, h, flags) orelse return sdl.failed();
    defer sdl.DestroyWindow(window);

    var native_lib = try std.DynLib.open(if (x11) "libXext.so.6" else "libwayland-client.so.0");
    defer native_lib.close();
    const x = if (x11) try load(X11, &native_lib, "") else null;
    const wl = if (!x11) try load(Wayland, &native_lib, "wl_") else null;
    const props = sdl.GetWindowProperties(window);
    const compositor = if (wl) |*api| try api.bind(&sdl, props) else null;
    defer if (wl) |*api| api.proxy_destroy(compositor.?);
    const native: Size = .{ .w = image.width, .h = image.height };
    if (x) |api| {
        const area = try api.bounds(&sdl, window, props);
        const origin = area.place(area.center(), native);
        if (!sdl.SetWindowPosition(window, origin.x, origin.y)) return sdl.failed();
    }
    var view: View = .{ .image = image, .size = .{ .w = 0, .h = 0 } };

    var anchor: ?Point = null;
    var zoom: Zoom = .{};
    var redraw = true;
    while (true) {
        if (redraw) {
            var width: c_int = undefined;
            var height: c_int = undefined;
            // GetWindowSurface may recreate the native window on first use.
            const dst = sdl.GetWindowSurface(window) orelse return sdl.failed();
            if (!sdl.GetWindowSize(window, &width, &height)) return sdl.failed();
            const first = view.size.w == 0;
            if (first and !x11 and !sdl.SetWindowHitTest(window, View.drag, &view)) return sdl.failed();
            if (width != view.size.w or height != view.size.h) {
                view.size = .{ .w = @intCast(width), .h = @intCast(height) };
                if (x) |api| try api.shape(allocator, &sdl, props, view);
                if (wl) |*api| try api.shape(compositor.?, &sdl, props, view);
            }
            try sdl.blit(source, dst);
            if (!sdl.UpdateWindowSurface(window)) return sdl.failed();
            if (first) {
                var buf: [96]u8 = undefined;
                const status = try std.fmt.bufPrint(&buf, "preview: {s} {d}x{d}\n", .{ driver, w, h });
                try std.Io.File.stderr().writeStreamingAll(io, status);
            }
            redraw = false;
        }

        var event: Event = undefined;
        if (!sdl.WaitEvent(&event)) return sdl.failed();
        const previous = zoom.quarters;
        switch (event.kind) {
            0x100, 0x210 => return, // quit, close requested
            0x204, 0x206, 0x207 => redraw = true, // exposed, resized, pixel size changed
            0x20f => anchor = null, // focus lost
            0x300 => {
                if (event.key.key == 0x1b) return;
                _ = zoom.key(sdl.keySymbol(event.key.scancode, event.key.key, event.key.modifiers));
            },
            0x403 => _ = zoom.wheel(event.wheel.y, event.wheel.direction),
            // X11 also needs to work without a window manager (e.g. Xvfb).
            0x401 => if (x11 and event.button.button == 1) {
                const p: Point = .{ .x = @intFromFloat(event.button.x), .y = @intFromFloat(event.button.y) };
                if (view.hit(p.x, p.y)) anchor = p;
            },
            0x402 => if (event.button.button == 1) {
                anchor = null;
            },
            0x400 => if (anchor) |p| {
                var mx: f32 = undefined;
                var my: f32 = undefined;
                _ = sdl.GetGlobalMouseState(&mx, &my);
                if (!sdl.SetWindowPosition(window, @as(c_int, @intFromFloat(mx)) - p.x, @as(c_int, @intFromFloat(my)) - p.y)) return sdl.failed();
            },
            else => {},
        }
        if (zoom.resize(native, previous)) |size| {
            const origin = if (x) |api| try api.zoomPosition(&sdl, window, props, size) else null;
            if (!sdl.SetWindowSize(window, @intCast(size.w), @intCast(size.h))) return sdl.failed();
            if (origin) |p| {
                if (!sdl.SetWindowPosition(window, p.x, p.y)) return sdl.failed();
            }
        }
    }
}

fn testSDL() !std.DynLib {
    // No SDL_Init or window: this also runs without a display server.
    if (@import("builtin").os.tag != .linux or !@import("builtin").link_libc) return error.SkipZigTest;
    return std.DynLib.open("libSDL3.so.0") catch |err| switch (err) {
        error.FileNotFound => error.SkipZigTest,
        else => err,
    };
}

test "Wayland input uses surface-local units even with a pixel-sized SDL override" {
    var lib = try testSDL();
    defer lib.close();
    const sdl = try load(SDL, &lib, "SDL_");
    const get = lib.lookup(*const fn ([*:0]const u8, bool) callconv(.c) bool, "SDL_GetHintBoolean") orelse return error.MissingLibrarySymbol;
    const reset = lib.lookup(*const fn ([*:0]const u8) callconv(.c) bool, "SDL_ResetHint") orelse return error.MissingLibrarySymbol;
    const name = "SDL_VIDEO_WAYLAND_SCALE_TO_DISPLAY";
    try std.testing.expect(sdl.SetHintWithPriority(name, "1", 2));
    defer _ = reset(name);
    try std.testing.expect(get(name, false));
    try sdl.useLogicalCoordinates();
    try std.testing.expect(!get(name, true));
}

test "modified punctuation follows the layout rather than the unshifted zoom key" {
    var lib = try testSDL();
    defer lib.close();
    const sdl = try load(SDL, &lib, "SDL_");
    var zoom: Zoom = .{};
    // SDL's default layout without a video device is US: Shift-minus
    // means underscore, and Shift-equals means plus.
    try std.testing.expectEqual(4, zoom.key(sdl.keySymbol(45, '-', 1)));
    try std.testing.expectEqual(@as(u32, '+'), sdl.keySymbol(46, '=', 1));
    try std.testing.expectEqual(3, zoom.key(sdl.keySymbol(45, '-', 0)));
}

test "SDL software blit premultiplies real RGBA without changing the source" {
    var lib = try testSDL();
    defer lib.close();
    const sdl = try load(SDL, &lib, "SDL_");
    var src = [_]u8{ 255, 0, 0, 128, 255, 255, 255, 0, 0, 0, 255, 255 };
    var dst: [24]u8 = @splat(255);
    const source = sdl.CreateSurfaceFrom(3, 1, rgba32, &src, 12) orelse return sdl.failed();
    defer sdl.DestroySurface(source);
    const target = sdl.CreateSurfaceFrom(6, 1, rgba32, &dst, 24) orelse return sdl.failed();
    defer sdl.DestroySurface(target);
    try sdl.blit(source, target);
    try std.testing.expectEqualSlices(u8, &.{ 255, 0, 0, 128, 255, 255, 255, 0, 0, 0, 255, 255 }, &src);
    try std.testing.expectEqualSlices(u8, &.{ 128, 0, 0, 128, 128, 0, 0, 128 }, dst[0..8]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 0, 0, 0, 0, 0, 0 }, dst[8..16]);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 255, 255, 0, 0, 255, 255 }, dst[16..24]);

    // At 150% a truncated 16.16 sample lands just before the halfway
    // boundary on each axis, not exactly on the next source pixel.
    var pixels: [4]model.Pixel = @splat(.{ .r = 255, .g = 0, .b = 0, .a = 0 });
    pixels[0].a = 255;
    const view: View = .{ .image = .{ .width = 2, .height = 2, .pixels = &pixels }, .size = .{ .w = 3, .h = 3 } };
    var scaled: [9]model.Pixel = undefined;
    const square = sdl.CreateSurfaceFrom(2, 2, rgba32, &pixels, 8) orelse return sdl.failed();
    defer sdl.DestroySurface(square);
    const result = sdl.CreateSurfaceFrom(3, 3, rgba32, &scaled, 12) orelse return sdl.failed();
    defer sdl.DestroySurface(result);
    try sdl.blit(square, result);
    for (scaled, 0..) |pixel, i| {
        try std.testing.expectEqual(pixel.a != 0, view.hit(@intCast(i % 3), @intCast(i / 3)));
    }
}

test "X11 placement clips stale RandR bounds to the root and honors the work area" {
    const stale: Rect = .{ .x = 0, .y = 0, .w = 1280, .h = 1024 };
    const usable = stale.onScreen(1280, 800);
    try std.testing.expectEqual(Point{ .x = 547, .y = 176 }, usable.place(usable.center(), .{ .w = 187, .h = 448 }));
    try std.testing.expectEqual(Point{ .x = 500, .y = 64 }, usable.place(usable.center(), .{ .w = 281, .h = 672 }));
    const panel: Rect = .{ .x = 1280, .y = 30, .w = 1440, .h = 870 };
    const second = panel.onScreen(2720, 900);
    try std.testing.expectEqual(Point{ .x = 2439, .y = 30 }, second.place(.{ .x = 2700, .y = 150 }, .{ .w = 281, .h = 672 }));
}

test "X11 zoom retains a dragged center across odd and even sizes" {
    const area: Rect = .{ .x = 0, .y = 0, .w = 1280, .h = 800 };
    const original: Rect = .{ .x = 311, .y = 149, .w = 187, .h = 448 };
    const zoomed = area.place(original.center(), .{ .w = 234, .h = 560 });
    try std.testing.expectEqual(Point{ .x = 287, .y = 93 }, zoomed);
    const enlarged: Rect = .{ .x = zoomed.x, .y = zoomed.y, .w = 234, .h = 560 };
    try std.testing.expectEqual(Point{ .x = 311, .y = 149 }, area.place(enlarged.center(), .{ .w = 187, .h = 448 }));
    try std.testing.expectEqual(Point{ .x = 311, .y = 352 }, area.place(.{ .x = 404, .y = 800 }, .{ .w = 187, .h = 448 }));
}

test "zoom preserves tiny surfaces and refuses impractically large buffers" {
    const native: Size = .{ .w = 1, .h = 7 };
    try std.testing.expectEqual(Size{ .w = 1, .h = 2 }, native.zoom(1).?);
    try std.testing.expectEqual(Size{ .w = 1, .h = 9 }, native.zoom(5).?);
    const wide: Size = .{ .w = 32000, .h = 64 };
    const large: Size = .{ .w = 8192, .h = 8192 };
    try std.testing.expect(wide.zoom(5) == null);
    try std.testing.expect(large.zoom(5) == null);
    try std.testing.expectEqual(large, large.zoom(4).?);
}

test "zoom keys and natural scrolling agree and reset uses native size" {
    var zoom: Zoom = .{};
    try std.testing.expectEqual(5, zoom.key('='));
    try std.testing.expectEqual(4, zoom.wheel(1, 1));
    try std.testing.expectEqual(3, zoom.key('-'));
    try std.testing.expectEqual(4, zoom.key('0'));
    for (0..50) |_| _ = zoom.key('+');
    try std.testing.expectEqual(16, zoom.key('+'));
    for (0..50) |_| _ = zoom.wheel(-1, 0);
    try std.testing.expectEqual(1, zoom.key('-'));
}

test "wheel burst takes all valid steps before hitting the bitmap budget" {
    const native: Size = .{ .w = 4096, .h = 4096 };
    var zoom: Zoom = .{};
    _ = zoom.wheel(10.5, 0);
    try std.testing.expectEqual(Size{ .w = 8192, .h = 8192 }, zoom.resize(native, 4).?);
    try std.testing.expectEqual(8, zoom.quarters);
    _ = zoom.wheel(2, 0);
    try std.testing.expect(zoom.resize(native, 8) == null);
    try std.testing.expectEqual(8, zoom.quarters);
    _ = zoom.wheel(-1.5, 0);
    try std.testing.expectEqual(Size{ .w = 7168, .h = 7168 }, zoom.resize(native, 8).?);
}

test "wheel accumulates touchpad fractions and consumes all whole ticks" {
    var zoom: Zoom = .{};
    try std.testing.expectEqual(4, zoom.wheel(0.25, 0));
    try std.testing.expectEqual(4, zoom.wheel(0.5, 0));
    try std.testing.expectEqual(5, zoom.wheel(0.5, 0));
    try std.testing.expectEqual(7, zoom.wheel(1.75, 0));
    try std.testing.expectEqual(5, zoom.wheel(2.5, 1));
    try std.testing.expectEqual(4, zoom.wheel(-0.5, 0));
}

test "zoomed input excludes transparent holes and includes faint pixels at both edges" {
    var pixels: [6]model.Pixel = @splat(.{ .r = 255, .g = 0, .b = 0, .a = 0 });
    pixels[0].a = 1;
    pixels[2].a = 255;
    pixels[4].a = 128;
    const view: View = .{ .image = .{ .width = 3, .height = 2, .pixels = &pixels }, .size = .{ .w = 6, .h = 4 } };
    try std.testing.expect(!view.hit(-1, 0));
    try std.testing.expect(!view.hit(6, 0));
    try std.testing.expect(!view.hit(0, 4));
    var row = view.row(1);
    try std.testing.expectEqual(Run{ .start = 0, .end = 2 }, row.next().?);
    try std.testing.expectEqual(Run{ .start = 4, .end = 6 }, row.next().?);
    try std.testing.expect(row.next() == null);
    var bottom = view.row(3);
    try std.testing.expectEqual(Run{ .start = 2, .end = 4 }, bottom.next().?);
    try std.testing.expect(bottom.next() == null);
}
