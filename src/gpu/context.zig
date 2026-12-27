//! Offscreen desktop OpenGL on the UI thread. Never replace a toolkit's
//! current context; the caller can use the CPU when enter() is refused.
const std = @import("std");
const builtin = @import("builtin");

pub const Context = switch (builtin.os.tag) {
    .linux => Egl,
    .windows => Wgl,
    else => @compileError("unsupported OpenGL platform"),
};

fn checkVersion(ctx: *Context) !void {
    try ctx.enter();
    defer ctx.leave();
    const GetInteger = *const fn (u32, *i32) callconv(if (builtin.os.tag == .windows) .winapi else .c) void;
    const get = try ctx.lookup(GetInteger, "glGetIntegerv");
    var major: i32 = 0;
    var minor: i32 = 0;
    get(0x821b, &major); // GL_MAJOR_VERSION
    get(0x821c, &minor); // GL_MINOR_VERSION
    if (major < 4 or (major == 4 and minor < 3)) return error.OpenGL43Unavailable;
}

const Egl = struct {
    const Display = *opaque {};
    const Config = *opaque {};
    const Handle = *opaque {};
    const gl_api = 0x30a2; // EGL_OPENGL_API
    const none = 0x3038;
    const Api = struct {
        eglGetPlatformDisplay: *const fn (u32, ?*anyopaque, ?[*]const isize) callconv(.c) ?Display,
        eglInitialize: *const fn (Display, ?*i32, ?*i32) callconv(.c) u32,
        eglTerminate: *const fn (Display) callconv(.c) u32,
        eglChooseConfig: *const fn (Display, [*]const i32, *Config, i32, *i32) callconv(.c) u32,
        eglQueryAPI: *const fn () callconv(.c) u32,
        eglBindAPI: *const fn (u32) callconv(.c) u32,
        eglGetCurrentContext: *const fn () callconv(.c) ?Handle,
        eglCreateContext: *const fn (Display, Config, ?Handle, [*]const i32) callconv(.c) ?Handle,
        eglDestroyContext: *const fn (Display, Handle) callconv(.c) u32,
        eglMakeCurrent: *const fn (Display, ?*anyopaque, ?*anyopaque, ?Handle) callconv(.c) u32,
        eglGetProcAddress: *const fn ([*:0]const u8) callconv(.c) ?*anyopaque,
    };
    const GlxCurrent = *const fn () callconv(.c) ?*anyopaque;

    // Keep the dispatch libraries resident: drivers can retain thread-local
    // callbacks. The surfaceless display is shared, not owned by each handle.
    var egl_lib: ?std.DynLib = null;
    var gl_lib: ?std.DynLib = null;
    var glx_current: ?GlxCurrent = null;
    var api: Api = undefined;
    var display: Display = undefined;
    var users: usize = 0;

    handle: Handle,
    previous_api: u32 = gl_api,

    fn load() !void {
        if (egl_lib != null) return;
        var lib = std.DynLib.open("libEGL.so.1") catch return error.EGLUnavailable;
        errdefer lib.close();
        inline for (comptime std.meta.fieldNames(Api)) |name| {
            @field(api, name) = lib.lookup(@FieldType(Api, name), name) orelse return error.MissingEGLSymbol;
        }
        egl_lib = lib;
        // A current GLX context (e.g. GTK on X11) is invisible to EGL.
        gl_lib = std.DynLib.open("libGL.so.1") catch std.DynLib.open("libGLX.so.0") catch null;
        if (gl_lib) |*gl| glx_current = gl.lookup(GlxCurrent, "glXGetCurrentContext");
    }

    fn bindApi() !u32 {
        if (glx_current) |current| {
            if (current() != null) return error.OpenGLContextBusy;
        }
        if (api.eglGetCurrentContext() != null) return error.OpenGLContextBusy;
        const previous = api.eglQueryAPI();
        if (previous != gl_api) {
            if (previous == none or api.eglBindAPI(gl_api) == 0) return error.OpenGLUnavailable;
            errdefer restoreApi(previous);
            // eglGetCurrentContext queries the currently bound client API.
            if (api.eglGetCurrentContext() != null) return error.OpenGLContextBusy;
        }
        return previous;
    }

    fn restoreApi(previous: u32) void {
        if (previous != gl_api) _ = api.eglBindAPI(previous);
    }

    pub fn init() !Egl {
        try load();
        const previous = try bindApi();
        defer restoreApi(previous);
        if (users == 0) {
            // EGL_PLATFORM_SURFACELESS_MESA, independent of the GUI display.
            display = api.eglGetPlatformDisplay(0x31dd, null, null) orelse return error.SurfacelessEGLUnavailable;
            if (api.eglInitialize(display, null, null) == 0) return error.EGLInitializationFailed;
        }
        users += 1;
        errdefer releaseDisplay();

        var config: Config = undefined;
        var count: i32 = 0;
        // EGL_SURFACE_TYPE: no window required; EGL_RENDERABLE_TYPE: OpenGL.
        const attrs = [_]i32{ 0x3033, 0, 0x3040, 8, none };
        if (api.eglChooseConfig(display, &attrs, &config, 1, &count) == 0 or count == 0)
            return error.OpenGLConfigUnavailable;
        const core = [_]i32{ 0x3098, 4, 0x30fb, 3, 0x30fd, 1, none }; // OpenGL 4.3 core
        const handle = api.eglCreateContext(display, config, null, &core) orelse return error.OpenGL43Unavailable;
        errdefer _ = api.eglDestroyContext(display, handle);
        var ctx = Egl{ .handle = handle };
        try checkVersion(&ctx);
        return ctx;
    }

    fn releaseDisplay() void {
        users -= 1;
        if (users == 0) _ = api.eglTerminate(display);
    }

    pub fn deinit(self: *Egl) void {
        self.leave();
        _ = api.eglDestroyContext(display, self.handle);
        releaseDisplay();
    }

    pub fn enter(self: *Egl) !void {
        self.previous_api = try bindApi();
        errdefer restoreApi(self.previous_api);
        if (api.eglMakeCurrent(display, null, null, self.handle) == 0) return error.EGLMakeCurrentFailed;
    }

    pub fn leave(self: *Egl) void {
        if (api.eglGetCurrentContext() != self.handle) return;
        _ = api.eglMakeCurrent(display, null, null, null);
        restoreApi(self.previous_api);
    }

    pub fn lookup(_: *Egl, comptime T: type, comptime name: [:0]const u8) !T {
        if (api.eglGetProcAddress(name.ptr)) |proc| return @ptrCast(@alignCast(proc));
        if (gl_lib) |*gl| {
            if (gl.lookup(T, name)) |proc| return proc;
        }
        return error.MissingOpenGLSymbol;
    }
};

const Wgl = struct {
    const win = std.os.windows;
    const user = @import("../platform/win32.zig");
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const Api = struct {
        wglGetCurrentContext: *const fn () callconv(.winapi) ?win.HGLRC,
        wglCreateContext: *const fn (win.HDC) callconv(.winapi) ?win.HGLRC,
        wglDeleteContext: *const fn (win.HGLRC) callconv(.winapi) i32,
        wglMakeCurrent: *const fn (?win.HDC, ?win.HGLRC) callconv(.winapi) i32,
        wglGetProcAddress: *const fn ([*:0]const u8) callconv(.winapi) ?win.PROC,
    };
    const WindowClass = extern struct {
        style: u32 = 0x20, // CS_OWNDC
        procedure: *const @TypeOf(user.DefWindowProcW) = user.DefWindowProcW,
        class_extra: i32 = 0,
        window_extra: i32 = 0,
        instance: win.HANDLE,
        icon: ?win.HICON = null,
        cursor: ?win.HCURSOR = null,
        brush: ?win.HBRUSH = null,
        menu: ?win.LPCWSTR = null,
        name: win.LPCWSTR = wide("YASSP.Compute"),
    };
    const PixelFormat = extern struct {
        size: u16 = @sizeOf(PixelFormat),
        version: u16 = 1,
        flags: u32 = 0x25, // DRAW_TO_WINDOW | SUPPORT_OPENGL | DOUBLEBUFFER
        pixel_type: u8 = 0, // PFD_TYPE_RGBA
        color_bits: u8 = 24,
        channels_and_layer: [18]u8 = @splat(0),
        masks: [3]u32 = @splat(0),
    };

    dll: win.HMODULE,
    api: Api,
    instance: win.HANDLE,
    hwnd: usize,
    dc: win.HDC,
    handle: win.HGLRC,

    pub fn init() !Wgl {
        const dll = LoadLibraryExW(wide("opengl32.dll"), null, 0x800) orelse return error.OpenGLUnavailable; // SYSTEM32
        errdefer _ = FreeLibrary(dll);
        var api: Api = undefined;
        inline for (comptime std.meta.fieldNames(Api)) |name| {
            const proc = GetProcAddress(dll, name) orelse return error.MissingWGLSymbol;
            @field(api, name) = @ptrCast(@alignCast(proc));
        }
        if (api.wglGetCurrentContext() != null) return error.OpenGLContextBusy;

        const class = WindowClass{ .instance = GetModuleHandleW(null) orelse return error.ModuleHandleUnavailable };
        if (RegisterClassW(&class) == 0 and win.GetLastError() != .CLASS_ALREADY_EXISTS)
            return error.WindowClassRegistrationFailed;
        errdefer _ = UnregisterClassW(class.name, class.instance);
        // Hidden WS_POPUP, never shown or activated. Only its private DC is used.
        const hwnd = CreateWindowExW(0, class.name, null, 0x80000000, 0, 0, 1, 1, 0, null, class.instance, null);
        if (hwnd == 0) return error.WindowCreationFailed;
        errdefer _ = user.DestroyWindow(hwnd);
        const dc = GetDC(hwnd) orelse return error.DeviceContextFailed;
        errdefer _ = ReleaseDC(hwnd, dc);
        const format = PixelFormat{};
        const index = ChoosePixelFormat(dc, &format);
        if (index == 0 or SetPixelFormat(dc, index, &format) == 0) return error.OpenGLConfigUnavailable;

        const bootstrap = api.wglCreateContext(dc) orelse return error.OpenGLUnavailable;
        defer _ = api.wglDeleteContext(bootstrap);
        var ctx = Wgl{ .dll = dll, .api = api, .instance = class.instance, .hwnd = hwnd, .dc = dc, .handle = bootstrap };
        ctx.handle = try ctx.createCore();
        errdefer _ = api.wglDeleteContext(ctx.handle);
        try checkVersion(&ctx);
        return ctx;
    }

    fn createCore(self: *Wgl) !win.HGLRC {
        try self.enter();
        defer self.leave();
        const Create = *const fn (win.HDC, ?win.HGLRC, [*]const i32) callconv(.winapi) ?win.HGLRC;
        const create = self.lookup(Create, "wglCreateContextAttribsARB") catch return error.OpenGL43Unavailable;
        const core = [_]i32{ 0x2091, 4, 0x2092, 3, 0x9126, 1, 0 }; // OpenGL 4.3 core
        return create(self.dc, null, &core) orelse error.OpenGL43Unavailable;
    }

    pub fn deinit(self: *Wgl) void {
        self.leave();
        _ = self.api.wglDeleteContext(self.handle);
        _ = ReleaseDC(self.hwnd, self.dc);
        _ = user.DestroyWindow(self.hwnd);
        _ = UnregisterClassW(wide("YASSP.Compute"), self.instance);
        _ = FreeLibrary(self.dll);
    }

    pub fn enter(self: *Wgl) !void {
        if (self.api.wglGetCurrentContext() != null) return error.OpenGLContextBusy;
        if (self.api.wglMakeCurrent(self.dc, self.handle) == 0) return error.WGLMakeCurrentFailed;
    }

    pub fn leave(self: *Wgl) void {
        if (self.api.wglGetCurrentContext() == self.handle) _ = self.api.wglMakeCurrent(null, null);
    }

    pub fn lookup(self: *Wgl, comptime T: type, comptime name: [:0]const u8) !T {
        if (self.api.wglGetProcAddress(name.ptr)) |proc| {
            // Some ICDs use 1, 2, 3 or -1 as failure sentinels.
            const addr = @intFromPtr(proc);
            if (addr > 3 and addr != std.math.maxInt(usize)) return @ptrCast(@alignCast(proc));
        }
        // OpenGL 1.1 entry points are exported by opengl32, not the ICD.
        const proc = GetProcAddress(self.dll, name.ptr) orelse return error.MissingOpenGLSymbol;
        return @ptrCast(@alignCast(proc));
    }

    extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?win.HANDLE, u32) callconv(.winapi) ?win.HMODULE;
    extern "kernel32" fn GetProcAddress(win.HMODULE, [*:0]const u8) callconv(.winapi) ?win.FARPROC;
    extern "kernel32" fn FreeLibrary(win.HMODULE) callconv(.winapi) i32;
    extern "kernel32" fn GetModuleHandleW(?win.LPCWSTR) callconv(.winapi) ?win.HANDLE;
    extern "user32" fn RegisterClassW(*const WindowClass) callconv(.winapi) u16;
    extern "user32" fn UnregisterClassW(win.LPCWSTR, win.HANDLE) callconv(.winapi) i32;
    extern "user32" fn CreateWindowExW(u32, win.LPCWSTR, ?win.LPCWSTR, u32, i32, i32, i32, i32, usize, ?win.HANDLE, win.HANDLE, ?*anyopaque) callconv(.winapi) usize;
    extern "user32" fn GetDC(usize) callconv(.winapi) ?win.HDC;
    extern "user32" fn ReleaseDC(usize, win.HDC) callconv(.winapi) i32;
    extern "gdi32" fn ChoosePixelFormat(win.HDC, *const PixelFormat) callconv(.winapi) i32;
    extern "gdi32" fn SetPixelFormat(win.HDC, i32, *const PixelFormat) callconv(.winapi) i32;
};
