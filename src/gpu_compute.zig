const std = @import("std");
const Context = @import("gpu_context.zig").Context;
const Bitmap = @import("surface/model.zig").Bitmap;

const storage_buffer = 0x90D2;
const dynamic_draw = 0x88E8;
const dynamic_read = 0x88E9;
const shader_storage_barrier = 0x2000;
const buffer_update_barrier = 0x0200;

pub const Size = struct {
    width: u32,
    height: u32,

    fn byteCount(self: Size, limit: usize) !usize {
        // GL 4.3 guarantees at least 65535 work groups per axis. This also
        // bounds the arithmetic below, even for a non-Bitmap intermediate.
        const max_side = 65535 * 16;
        if (self.width == 0 or self.height == 0 or self.width > max_side or self.height > max_side)
            return error.InvalidImageSize;
        const bytes = @as(usize, self.width) * self.height * 4;
        if (bytes > limit) return error.GpuBufferTooLarge;
        return bytes;
    }
};

const Api = struct {
    glGetError: *const fn () callconv(.c) u32,
    glGetString: *const fn (u32) callconv(.c) ?[*:0]const u8,
    glGetInteger64v: *const fn (u32, *i64) callconv(.c) void,
    glCreateShader: *const fn (u32) callconv(.c) u32,
    glShaderSource: *const fn (u32, i32, *const [*:0]const u8, ?[*]const i32) callconv(.c) void,
    glCompileShader: *const fn (u32) callconv(.c) void,
    glGetShaderiv: *const fn (u32, u32, *i32) callconv(.c) void,
    glDeleteShader: *const fn (u32) callconv(.c) void,
    glCreateProgram: *const fn () callconv(.c) u32,
    glAttachShader: *const fn (u32, u32) callconv(.c) void,
    glLinkProgram: *const fn (u32) callconv(.c) void,
    glDetachShader: *const fn (u32, u32) callconv(.c) void,
    glGetProgramiv: *const fn (u32, u32, *i32) callconv(.c) void,
    glUseProgram: *const fn (u32) callconv(.c) void,
    glGenBuffers: *const fn (i32, [*]u32) callconv(.c) void,
    glBindBuffer: *const fn (u32, u32) callconv(.c) void,
    glBindBufferRange: *const fn (u32, u32, u32, isize, isize) callconv(.c) void,
    glBufferData: *const fn (u32, isize, ?*const anyopaque, u32) callconv(.c) void,
    glBufferSubData: *const fn (u32, isize, isize, [*]const u8) callconv(.c) void,
    glGetBufferSubData: *const fn (u32, isize, isize, [*]u8) callconv(.c) void,
    glUniform1ui: *const fn (i32, u32) callconv(.c) void,
    glDispatchCompute: *const fn (u32, u32, u32) callconv(.c) void,
    glMemoryBarrier: *const fn (u32) callconv(.c) void,

    fn load(context: *Context) !Api {
        var api: Api = undefined;
        inline for (comptime std.meta.fieldNames(Api)) |symbol| {
            @field(api, symbol) = try context.lookup(@FieldType(Api, symbol), symbol);
        }
        return api;
    }

    fn check(gl: *const Api) !void {
        switch (gl.glGetError()) {
            0 => {},
            0x0505 => return error.GpuOutOfMemory,
            0x0507 => return error.GpuContextLost,
            else => return error.GpuOperationFailed,
        }
    }

    fn install(gl: *const Api, source: [:0]const u8) !void {
        const shader = gl.glCreateShader(0x91B9); // GL_COMPUTE_SHADER
        if (shader == 0) return error.GpuShaderCreationFailed;
        defer gl.glDeleteShader(shader);
        gl.glShaderSource(shader, 1, &source.ptr, null);
        gl.glCompileShader(shader);
        var compiled: i32 = 0;
        gl.glGetShaderiv(shader, 0x8B81, &compiled); // GL_COMPILE_STATUS
        try gl.check();
        if (compiled == 0) return error.GpuShaderCompilationFailed;

        const program = gl.glCreateProgram();
        if (program == 0) return error.GpuProgramCreationFailed;
        gl.glAttachShader(program, shader);
        gl.glLinkProgram(program);
        gl.glDetachShader(program, shader);
        var linked: i32 = 0;
        gl.glGetProgramiv(program, 0x8B82, &linked); // GL_LINK_STATUS
        try gl.check();
        if (linked == 0) return error.GpuProgramLinkFailed;
        gl.glUseProgram(program);
    }

    fn dispatch(gl: *const Api, pass: u32, size: Size) void {
        gl.glUniform1ui(0, pass);
        gl.glDispatchCompute((size.width + 15) / 16, (size.height + 15) / 16, 1);
    }
};

pub const Device = struct {
    context: Context,
    gl: Api,
    renderer: []const u8,
    max_bytes: usize,
    buffers: [3]u32,
    capacity: [3]usize,

    pub fn init(source: [:0]const u8) !Device {
        var device: Device = undefined;
        device.context = try Context.init();
        errdefer device.context.deinit();
        {
            try device.context.enter();
            defer device.context.leave();
            device.gl = try Api.load(&device.context);
            const gl = &device.gl;
            const renderer = gl.glGetString(0x1F01) orelse return error.GpuRendererUnavailable; // GL_RENDERER
            device.renderer = std.mem.span(renderer);
            var limit: i64 = 0;
            gl.glGetInteger64v(0x90DE, &limit); // GL_MAX_SHADER_STORAGE_BLOCK_SIZE
            try gl.check();
            if (limit <= 0) return error.GpuStorageUnavailable;
            device.max_bytes = @intCast(limit);
            try gl.install(source);
            gl.glGenBuffers(device.buffers.len, &device.buffers);
            try gl.check();
            device.capacity = @splat(0);
        }
        return device;
    }

    pub fn deinit(self: *Device) void {
        // The context is private and unshared. Destroying it releases the
        // program and buffers even if the context can no longer be entered.
        self.context.deinit();
    }

    pub fn name(self: *const Device) []const u8 {
        return self.renderer; // glGetString storage lives with the context.
    }

    fn reserve(self: *Device, index: u32, bytes: usize, usage: u32) !void {
        if (bytes <= self.capacity[index]) return;
        self.gl.glBindBuffer(storage_buffer, self.buffers[index]);
        self.gl.glBufferData(storage_buffer, @intCast(bytes), null, usage);
        try self.gl.check();
        self.capacity[index] = bytes;
    }

    // Expose only this frame's range to the shader. This also sets the
    // generic binding used by the following upload or readback.
    fn bind(self: *const Device, slot: u32, index: u32, bytes: usize) void {
        self.gl.glBindBufferRange(storage_buffer, slot, self.buffers[index], 0, @intCast(bytes));
    }

    pub fn run(self: *Device, sources: []const []const u8, params: []const u32, dst: Bitmap, middle: ?Size) !void {
        const output: Size = .{ .width = dst.width, .height = dst.height };
        const pixels = std.mem.sliceAsBytes(dst.pixels);
        const args = std.mem.sliceAsBytes(params);
        if (pixels.len != try output.byteCount(self.max_bytes)) return error.InvalidImageSize;
        const first = middle orelse output;
        const first_bytes = if (middle != null) try first.byteCount(self.max_bytes) else pixels.len;
        if (args.len > self.max_bytes) return error.GpuBufferTooLarge;
        var input_bytes: usize = 0;
        for (sources) |src| {
            if (src.len > self.max_bytes - input_bytes) return error.GpuBufferTooLarge;
            input_bytes += src.len;
        }
        if (input_bytes == 0 or args.len == 0) return error.EmptyGpuBuffer;

        try self.context.enter();
        defer self.context.leave();
        const gl = &self.gl;
        // With two passes the original inputs are dead after the first, so
        // reuse their storage for the final output instead of a fourth SSBO.
        try self.reserve(0, if (middle != null) @max(input_bytes, pixels.len) else input_bytes, dynamic_draw);
        try self.reserve(1, first_bytes, dynamic_read);
        try self.reserve(2, args.len, dynamic_draw);
        self.bind(2, 2, args.len);
        gl.glBufferSubData(storage_buffer, 0, @intCast(args.len), args.ptr);
        self.bind(0, 0, input_bytes);
        var offset: usize = 0;
        for (sources) |src| {
            gl.glBufferSubData(storage_buffer, @intCast(offset), @intCast(src.len), src.ptr);
            offset += src.len;
        }
        self.bind(1, 1, first_bytes);
        try gl.check();
        gl.dispatch(0, first);
        if (middle != null) {
            gl.glMemoryBarrier(shader_storage_barrier);
            self.bind(0, 1, first_bytes);
            self.bind(1, 0, pixels.len);
            gl.dispatch(1, output);
        }
        gl.glMemoryBarrier(buffer_update_barrier);
        gl.glGetBufferSubData(storage_buffer, 0, @intCast(pixels.len), pixels.ptr);
        try gl.check();
    }
};
