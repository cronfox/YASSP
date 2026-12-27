//! Optional acceleration for resident bitmap layers. Hit tests and native
//! input regions always consume the same returned RGBA bytes as presentation.
const std = @import("std");
const sm = @import("surface/model.zig");
const image = @import("surface/image.zig");
const compute = @import("gpu/compute.zig");
const Allocator = std.mem.Allocator;
const Size = compute.Size;
const Bitmap = sm.Bitmap;

pub const Engine = struct {
    mode: enum { cpu, auto, gpu } = .cpu,
    device: ?compute.Device = null,
    parameters: std.ArrayList(u32) = .empty,

    pub fn desktop() Engine {
        const choice = std.mem.span(std.c.getenv("YASSP_RENDERER") orelse return .{ .mode = .auto });
        if (std.ascii.eqlIgnoreCase(choice, "gpu")) return .{ .mode = .gpu };
        if (std.ascii.eqlIgnoreCase(choice, "auto")) return .{ .mode = .auto };
        return .{};
    }

    pub fn deinit(self: *Engine, a: Allocator) void {
        if (self.device) |*d| d.deinit();
        self.parameters.deinit(a);
        self.* = .{};
    }

    fn disable(self: *Engine, err: anyerror) bool {
        if (self.mode == .gpu) std.log.warn("renderer: CPU fallback ({t})", .{err});
        if (self.device) |*d| d.deinit();
        self.device = null;
        self.mode = .cpu;
        return false;
    }

    fn run(self: *Engine, sources: []const []const u8, params: []const u32, dst: Bitmap, middle: ?Size) bool {
        if (self.device == null) {
            self.device = compute.Device.init(@embedFile("gpu/bitmap.comp")) catch |err| return self.disable(err);
            const name = self.device.?.name();
            if (self.mode == .auto and (std.ascii.findIgnoreCase(name, "llvmpipe") != null or
                std.ascii.findIgnoreCase(name, "softpipe") != null)) return self.disable(error.SoftwareRenderer);
            std.log.info("renderer: OpenGL compute ({s})", .{name});
        }
        self.device.?.run(sources, params, dst, middle) catch |err| switch (err) {
            // A later, smaller frame can reuse the existing context.
            error.GpuBufferTooLarge, error.OpenGLContextBusy => return false,
            else => return self.disable(err),
        };
        return true;
    }

    pub fn wantsScale(self: *const Engine, src: Bitmap, size: image.Size) bool {
        if (size.width == src.width and size.height == src.height) return false;
        return switch (self.mode) {
            .cpu => false,
            .gpu => true,
            // Transfers dominate on small images; don't even initialize GL.
            .auto => @max(src.pixels.len, size.width * size.height) >= 512 * 512,
        };
    }

    // Per pass: input stride, output extent, axis, record size, then one
    // [first, count, denominator, weights...] record per output coordinate.
    fn pass(self: *Engine, a: Allocator, index: usize, src: Size, dst: Size) !void {
        const vertical = src.height != dst.height;
        const input = if (vertical) src.height else src.width;
        const output = if (vertical) dst.height else dst.width;
        const record = 3 + @max(2, (input * 2 + output - 1) / output);
        const offset = self.parameters.items.len;
        self.parameters.items[3 + index] = @intCast(offset);
        try self.parameters.appendSlice(a, &.{ src.width, dst.width, dst.height, @intFromBool(vertical), record });
        const table = try self.parameters.addManyAsSlice(a, output * record);
        for (0..output) |i| {
            const row = table[i * record ..][0..record];
            const f = image.Filter.init(input, output, @intCast(i), row[3..]);
            row[0] = @intCast(f.first);
            row[1] = @intCast(f.weights.len);
            row[2] = f.total;
            // At the far edge Filter may return a shared constant instead.
            if (f.weights.len == 1) row[3] = f.weights[0];
            @memset(row[3 + f.weights.len ..], 0);
        }
    }

    pub fn scale(self: *Engine, a: Allocator, src: Bitmap, dst: Bitmap, alpha: u8) bool {
        if (self.mode == .cpu) return false;
        const from: Size = .{ .width = src.width, .height = src.height };
        const to: Size = .{ .width = dst.width, .height = dst.height };
        const both = src.width != dst.width and src.height != dst.height;
        const horizontal = dst.width * src.height <= src.width * dst.height;
        const middle: ?Size = if (both) .{
            .width = if (horizontal) dst.width else src.width,
            .height = if (horizontal) src.height else dst.height,
        } else null;
        self.parameters.clearRetainingCapacity();
        self.parameters.appendSlice(a, &.{ 1, alpha, if (both) 2 else 1, 0, 0 }) catch return false;
        self.pass(a, 0, from, middle orelse to) catch return false;
        if (middle) |mid| self.pass(a, 1, mid, to) catch return false;
        return self.run(&.{std.mem.sliceAsBytes(src.pixels)}, self.parameters.items, dst, middle);
    }

    pub fn compose(self: *Engine, dst: Bitmap, layers: anytype) bool {
        if (self.mode == .cpu or layers.len == 0) return false;
        // One Shell and one Balloon per live scope. The CPU path has no
        // additional count limit if a future host supplies more layers.
        var sources: [32][]const u8 = undefined;
        if (layers.len > sources.len) return false;
        if (self.mode == .auto and (layers.len < 2 or dst.pixels.len < 512 * 512)) return false;
        var params: [4 + sources.len * 5]u32 = undefined;
        params[0..4].* = .{ 0, dst.width, dst.height, @intCast(layers.len) };
        var offset: u32 = 0;
        for (layers, 0..) |layer, i| {
            const bitmap = layer.bitmap;
            sources[i] = std.mem.sliceAsBytes(bitmap.pixels);
            params[4 + i * 5 ..][0..5].* = .{ @intCast(layer.x), @intCast(layer.y), bitmap.width, bitmap.height, offset };
            offset += @intCast(bitmap.pixels.len);
        }
        return self.run(sources[0..layers.len], params[0 .. 4 + 5 * layers.len], dst, null);
    }
};
