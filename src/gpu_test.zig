//! Explicit hardware checks, not part of the headless unit test target.
const std = @import("std");
const gpu = @import("gpu.zig");
const sm = @import("surface/model.zig");
const image = @import("surface/image.zig");
const paint = @import("balloon/paint.zig");
const testing = std.testing;

fn pixels(a: std.mem.Allocator, width: u32, height: u32, seed: u64) !sm.Bitmap {
    const bitmap = try sm.Bitmap.init(a, width, height);
    var r = std.Random.DefaultPrng.init(seed);
    r.random().bytes(std.mem.sliceAsBytes(bitmap.pixels));
    for (bitmap.pixels, 0..) |*p, i| {
        if (i % 11 == 0) p.a = 0;
        if (i % 13 == 0) p.a = 1;
        if (i % 17 == 0) p.a = 255;
    }
    return bitmap;
}

test "GPU preserves transparent edges, pass order, tiny axes and opacity at desktop scales" {
    var gpu_engine = gpu.Engine{ .mode = .gpu };
    defer gpu_engine.deinit(testing.allocator);
    for ([_][2]u32{ .{ 67, 39 }, .{ 39, 67 }, .{ 1, 79 }, .{ 53, 1 }, .{ 3, 5 } }) |size| {
        var arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const a = arena.allocator();
        const source = try pixels(a, size[0], size[1], 0xada);
        for ([_][]const u8{ "25%", "50%", "66%", "125%", "166%", "300%" }, 0..) |percent, i| {
            const element = sm.Element{ .id = 0, .method = "overlay", .file = "", .scale = .{ .x = percent, .y = percent }, .alpha = if (i % 2 == 0) 127 else 255 };
            const want = try image.transform(a, source, element);
            if (source.width == want.width and source.height == want.height) continue;
            const got = try sm.Bitmap.init(a, want.width, want.height);
            try testing.expect(gpu_engine.scale(testing.allocator, source, got, element.alpha));
            try testing.expectEqualSlices(sm.Pixel, want.pixels, got.pixels);
        }
    }
}

test "GPU stacks Shell and Balloon layers in order without filling transparent holes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const layer = struct { bitmap: sm.Bitmap, x: i64, y: i64 };
    const layers = [_]layer{
        .{ .bitmap = try pixels(a, 120, 77, 100), .x = 0, .y = 12 },
        .{ .bitmap = try pixels(a, 98, 54, 2026), .x = 24, .y = 0 },
        .{ .bitmap = try pixels(a, 44, 55, 19), .x = 11, .y = 24 },
    };
    var engine: gpu.Engine = .{ .mode = .gpu };
    defer engine.deinit(a);
    const actual = try sm.Bitmap.init(a, 131, 95);
    const expected = try sm.Bitmap.init(a, actual.width, actual.height);
    for ([_]usize{ 3, 1, 2 }) |count| {
        @memset(std.mem.sliceAsBytes(expected.pixels), 0);
        for (layers[0..count]) |l| paint.image(expected, l.bitmap, .{ .x = @intCast(l.x), .y = @intCast(l.y) }, true);
        try testing.expect(engine.compose(actual, layers[0..count]));
        try testing.expectEqualSlices(sm.Pixel, expected.pixels, actual.pixels);
    }
}
