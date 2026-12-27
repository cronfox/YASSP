//! Explicit hardware checks, not part of the headless unit test target.
const std = @import("std");
const gpu = @import("gpu.zig");
const sm = @import("surface/model.zig");
const image = @import("surface/image.zig");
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

test "GPU scaling a transparent Balloon leaves the independently displayed Shell intact" {
    var engine = gpu.Engine{ .mode = .gpu };
    defer engine.deinit(testing.allocator);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const shell = try pixels(a, 120, 80, 100);
    const balloon = try pixels(a, 90, 60, 2026);
    @memset(balloon.pixels, .{ .r = 210, .g = 55, .b = 150, .a = 0 });
    const body = try sm.Bitmap.init(a, 180, 120);
    const speech = try sm.Bitmap.init(a, 180, 120);
    try testing.expect(engine.scale(testing.allocator, shell, body, 255));
    try testing.expect(engine.scale(testing.allocator, balloon, speech, 255));
    const expected = try image.transform(a, shell, .{ .id = 0, .method = "overlay", .file = "", .scale = .{ .x = "150%", .y = "150%" } });
    try testing.expectEqualSlices(sm.Pixel, expected.pixels, body.pixels);
    for (speech.pixels) |pixel| try testing.expectEqual(0, pixel.a);
}
