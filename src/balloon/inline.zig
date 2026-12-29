const std = @import("std");
const t = @import("../live_types.zig");
const sm = @import("../surface/model.zig");
const image = @import("../surface/image.zig");
const m = @import("model.zig");
const png = @import("../surface/png.zig");
const layers = @import("paint.zig");
const Assets = @import("inline/assets.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// One embedded-image budget per draw, including synchronized scopes. Local
/// files retain their separate, per-balloon limits and filesystem policy.
pub const Budget = struct {
    encoded_left: usize = 1 << 20,
    pixels_left: usize = 8 << 20,
    work_left: usize = 8 << 20,

    fn decode(self: *Budget, a: Allocator, payload: Bytes) !Bytes {
        if (payload.len > self.encoded_left) return error.ImageBudgetExceeded;
        self.encoded_left -= payload.len;
        const decoder = &std.base64.standard.Decoder;
        const size = try decoder.calcSizeForSlice(payload);
        if (size < @sizeOf(png.Header)) return error.InvalidPng;
        const data = try a.alloc(u8, size);
        errdefer a.free(data);
        try decoder.decode(data, payload);
        return data;
    }
};

const Loader = struct {
    arena: Allocator,
    io: Io,
    master: Bytes,
    files: ?Assets = null,
    local: Budget = .{},
    embedded: *Budget,
    // A sprite sheet may supply many differently clipped runs. Alpha is
    // resolved before clipping, so different alpha options cannot share it.
    sources: std.StringHashMapUnmanaged([3]?sm.Bitmap) = .empty,

    fn readFile(self: *Loader, path: Bytes) !Bytes {
        if (self.files == null) {
            if (self.master.len == 0) return error.UnsafePath;
            self.files = Assets.open(self.io, self.master) catch |err| {
                self.master = "";
                return err;
            };
        }
        return self.files.?.read(self.arena, path);
    }

    fn source(self: *Loader, spec: t.Picture, payload: ?Bytes, budget: *Budget) !sm.Bitmap {
        // Bound the cache key before hashing. Only the documented data URI
        // bypasses the file path length check, never another URI or a drive.
        if (payload) |bytes| {
            if (bytes.len > 256 * 1024) return error.ImageBudgetExceeded;
        } else if (spec.path.len > 4096 or std.mem.findScalar(u8, spec.path, ':') != null) return error.UnsafePath;
        const entry = try self.sources.getOrPut(self.arena, spec.path);
        if (!entry.found_existing) entry.value_ptr.* = @splat(null);
        const slot = &entry.value_ptr[@backingInt(spec.alpha)];
        if (slot.*) |bitmap| return bitmap;

        const data = if (payload) |bytes| try budget.decode(self.arena, bytes) else try self.readFile(spec.path);
        defer self.arena.free(data);
        if (data.len < @sizeOf(png.Header)) return error.InvalidPng;
        const header = try png.headerSize(data[0..@sizeOf(png.Header)]);
        const count = header.width * header.height;
        if (count > budget.pixels_left or (payload != null and count > 2 << 20)) return error.ImageBudgetExceeded;
        budget.pixels_left -= count;
        const bitmap = try image.prepare(self.arena, data, null, if (spec.alpha == .self) .self else .key, spec.alpha == .@"opaque");
        slot.* = bitmap;
        return bitmap;
    }

    fn render(self: *Loader, spec: t.Picture) !sm.Bitmap {
        if (spec.scaling.len > 128) return error.InvalidScale;
        var element: sm.Element = .{ .id = 0, .method = "overlay", .file = spec.path };
        if (spec.clip) |c| element.clip = .{ .left = c[0], .top = c[1], .right = c[2], .bottom = c[3] };
        const payload = std.mem.cutPrefix(u8, spec.path, "data:image/png;base64,");
        const budget = if (payload != null) self.embedded else &self.local;
        const bitmap = try self.source(spec, payload, budget);
        const crop = try image.dimensions(bitmap, element);
        var cost = crop.width * crop.height;
        if (spec.scaling.len != 0) {
            var args = std.mem.tokenizeAny(u8, spec.scaling, " \t");
            const x = args.next() orelse return error.InvalidScale;
            const y = args.next() orelse return error.InvalidScale;
            if (args.next() != null) return error.InvalidScale;
            element.scale = .{ .x = x, .y = y };
            // Count both sides of resampling: repeated reductions of a large
            // cached image can be expensive even if the result is tiny.
            const size = try image.dimensions(bitmap, element);
            cost += size.width * size.height;
        }
        if (cost > budget.work_left) return error.ImageBudgetExceeded;
        budget.work_left -= cost;
        return image.transform(self.arena, bitmap, element);
    }
};

/// Results live in the frame arena and may share pixels. A failed optional
/// picture leaves a hole at its span index, never shifting the following links.
pub fn load(io: Io, a: Allocator, master: Bytes, spans: []const t.Span, embedded: *Budget) ![]const ?sm.Bitmap {
    if (spans.len > @import("../balloon.zig").max_spans) return &.{};
    const first = for (spans, 0..) |*span, i| {
        const layout = if (span.layout) |*control| control else continue;
        if (layout.* == .picture and !layout.picture.balloon_marker) break i;
    } else return &.{};
    const pictures = try a.alloc(?sm.Bitmap, spans.len);
    @memset(pictures, null);
    var loader: Loader = .{ .arena = a, .io = io, .master = master, .embedded = embedded };
    defer if (loader.files) |*files| files.close();
    defer loader.sources.deinit(a);
    var attempts: usize = 0;
    for (spans[first..], pictures[first..]) |*span, *slot| {
        const layout = if (span.layout) |*control| control else continue;
        if (layout.* != .picture or layout.picture.balloon_marker) continue;
        if (attempts == 256) break;
        attempts += 1;
        slot.* = loader.render(layout.picture) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => continue,
        };
    }
    return pictures;
}

/// Bounds retain the full image origin, even when scrolled off the viewport.
/// Row views let the balloon compositor apply source-over or source-atop
/// without copying the visible crop or painting outside the text clip.
pub fn paint(dst: sm.Bitmap, src: sm.Bitmap, bounds: m.Rect, clip: m.Rect, foreground: bool) void {
    const left = @max(0, clip.left, bounds.left);
    const top = @max(0, clip.top, bounds.top);
    const right = @min(clip.right, bounds.right, @as(i32, @intCast(dst.width)), bounds.left +| @as(i32, @intCast(src.width)));
    const bottom = @min(clip.bottom, bounds.bottom, @as(i32, @intCast(dst.height)), bounds.top +| @as(i32, @intCast(src.height)));
    if (left >= right or top >= bottom) return;
    const width: u32 = @intCast(right - left);
    var offset = @as(usize, @intCast(top - bounds.top)) * src.width + @as(usize, @intCast(left - bounds.left));
    var y = top;
    while (y < bottom) : (y += 1) {
        const row: sm.Bitmap = .{ .width = width, .height = 1, .pixels = src.pixels[offset..][0..width] };
        layers.image(dst, row, .{ .x = left, .y = y }, foreground);
        offset += src.width;
    }
}

const testing = std.testing;

fn sprite(a: Allocator) !Bytes {
    const key: sm.Pixel = .{ .r = 9, .g = 8, .b = 7, .a = 0 };
    const red: sm.Pixel = .{ .r = 255, .g = 0, .b = 0, .a = 127 };
    var pixels = [_]sm.Pixel{ key, key, red, key, red, key };
    return image.encode(a, .{ .width = 3, .height = 2, .pixels = &pixels });
}

fn picture(spec: t.Picture) t.Span {
    return .{ .start = 0, .end = 3, .layout = .{ .picture = spec } };
}

test "inline PNG accepts data payloads beyond the file path limit and keeps alpha modes separate" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const bitmap = try sm.Bitmap.init(a, 48, 32);
    var random = std.Random.DefaultPrng.init(42);
    random.random().bytes(std.mem.sliceAsBytes(bitmap.pixels));
    bitmap.at(0, 0).* = .{ .r = 9, .g = 8, .b = 7, .a = 0 };
    bitmap.at(1, 0).* = .{ .r = 255, .g = 0, .b = 0, .a = 127 };
    const bytes = try image.encode(a, bitmap);
    const encoder = std.base64.standard.Encoder;
    const payload = encoder.encode(try a.alloc(u8, encoder.calcSize(bytes.len)), bytes);
    const uri = try std.mem.concat(a, u8, &.{ "data:image/png;base64,", payload });
    const crop = [4]i32{ 0, 0, 2, 1 };
    var budget: Budget = .{};
    const loaded = try load(testing.io, a, "", &.{
        picture(.{ .path = "unavailable.png" }),
        picture(.{ .path = uri, .clip = crop }),
        picture(.{ .path = uri, .clip = crop, .alpha = .self }),
        picture(.{ .path = uri, .clip = crop, .alpha = .@"opaque" }),
    }, &budget);
    try testing.expect(loaded[0] == null);
    const keyed = loaded[1] orelse return error.MissingInlinePng;
    try testing.expectEqual(0, keyed.at(0, 0).a);
    try testing.expectEqual(255, keyed.at(1, 0).a);
    try testing.expectEqual(127, loaded[2].?.at(1, 0).a);
    try testing.expectEqual(255, loaded[3].?.at(0, 0).a);
    try testing.expectEqual(9, loaded[3].?.at(0, 0).r);
}

test "inline PNG rejects invalid data URIs and prohibited sources without displacing later art" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const encoded = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAEUlEQVR4nGPg5GBn+M/AUA8ABS4BlzMl2n4AAAAASUVORK5CYII=";
    const prefix = "data:image/png;base64,";
    var budget: Budget = .{};
    const loaded = try load(testing.io, a, "", &.{
        picture(.{ .path = "https://example.invalid/art.png" }),
        picture(.{ .path = "\\\\host\\art.png" }),
        picture(.{ .path = "C:\\private.png" }),
        picture(.{ .path = "file:///art.png" }),
        picture(.{ .path = "res://module.dll/1" }),
        picture(.{ .path = "module.exe" }),
        picture(.{ .path = "data:image/jpeg;base64," ++ encoded }),
        picture(.{ .path = "data:image/png," ++ encoded }),
        picture(.{ .path = prefix }),
        picture(.{ .path = prefix ++ "QUJD" }),
        picture(.{ .path = prefix ++ "!!!!" }),
        picture(.{ .path = prefix ++ encoded[0 .. encoded.len - 1] }),
        picture(.{ .path = prefix ++ encoded[0..64] }),
        picture(.{ .path = prefix ++ encoded ++ "AAAA" }),
        picture(.{ .path = prefix ++ encoded, .clip = .{ 1, 0, 2, 1 } }),
    }, &budget);
    for (loaded[0 .. loaded.len - 1]) |slot| try testing.expect(slot == null);
    const last = loaded[loaded.len - 1] orelse return error.MissingInlinePng;
    try testing.expectEqual(1, last.width);
    try testing.expectEqual(sm.Pixel{ .r = 255, .g = 0, .b = 0, .a = 255 }, last.at(0, 0).*);
}

test "inline PNG uses original color key before clipping, and scales only the crop" {
    const io = testing.io;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "Art");
    try tmp.dir.writeFile(io, .{ .sub_path = "Art/Été.PNG", .data = try sprite(a) });
    const path = ".\\art\\été.png";
    const crop = [4]i32{ 1, 1, 3, 2 };
    var budget: Budget = .{};
    const loaded = try load(io, a, try tmp.dir.realPathFileAlloc(io, ".", a), &.{
        .{ .start = 0, .end = 3 },
        picture(.{ .path = path, .clip = crop }),
        picture(.{ .path = path, .clip = crop, .alpha = .self }),
        picture(.{ .path = path, .clip = crop, .alpha = .@"opaque" }),
        picture(.{ .path = path, .clip = crop, .scaling = "-200% 0" }),
    }, &budget);
    try testing.expect(loaded[0] == null);
    try testing.expectEqual(255, loaded[1].?.at(0, 0).a);
    try testing.expectEqual(0, loaded[1].?.at(1, 0).a);
    try testing.expectEqual(127, loaded[2].?.at(0, 0).a);
    try testing.expectEqual(0, loaded[2].?.at(1, 0).a);
    try testing.expectEqual(255, loaded[3].?.at(1, 0).a);
    try testing.expectEqual(9, loaded[3].?.at(1, 0).r);
    const scaled = loaded[4].?;
    try testing.expectEqual(4, scaled.width);
    try testing.expectEqual(2, scaled.height);
    try testing.expectEqual(0, scaled.at(0, 0).a);
    try testing.expectEqual(255, scaled.at(3, 1).a);
}

test "inline PNG rejects escaping paths, non-images and excessive work without losing later spans" {
    const io = testing.io;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try sprite(a);
    try tmp.dir.createDirPath(io, "master/parts");
    for ([_]Bytes{ "outside.png", "master/ok.png", "master/code.dll" }) |name|
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = data });
    try tmp.dir.writeFile(io, .{ .sub_path = "master/bad.png", .data = "not a png" });
    const master = try tmp.dir.realPathFileAlloc(io, "master", a);
    var budget: Budget = .{};
    const loaded = try load(io, a, master, &.{
        picture(.{ .path = "..\\outside.png" }),
        picture(.{ .path = try tmp.dir.realPathFileAlloc(io, "outside.png", a) }),
        picture(.{ .path = "parts/../ok.png" }),
        picture(.{ .path = "code.dll" }),
        picture(.{ .path = "ok.png\x00.png" }),
        picture(.{ .path = "././././././././././././././././././././ok.png" }),
        picture(.{ .path = "bad.png" }),
        picture(.{ .path = "missing.png" }),
        picture(.{ .path = "ok.png", .clip = .{ 3, 0, 3, 2 } }),
        picture(.{ .path = "ok.png", .scaling = "4096 4096" }),
        picture(.{ .path = "ok.png", .scaling = "1 1 2" }),
        picture(.{ .path = "ok.png" }),
    }, &budget);
    for (loaded[0..11]) |slot| try testing.expect(slot == null);
    try testing.expectEqual(255, loaded[11].?.at(1, 1).a);
}

test "inline PNG data budgets bound encoded input, uncropped pixels and repeated transforms across scopes" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const prefix = "data:image/png;base64,";
    const encoded = "iVBORw0KGgoAAAANSUhEUgAAAAIAAAABCAYAAAD0In+KAAAAEUlEQVR4nGPg5GBn+M/AUA8ABS4BlzMl2n4AAAAASUVORK5CYII=";
    const clip = picture(.{ .path = prefix ++ encoded, .clip = .{ 1, 0, 2, 1 } });
    var budget = Budget{ .encoded_left = encoded.len - 1 };
    try testing.expect((try load(testing.io, a, "", &.{clip}, &budget))[0] == null);
    budget = .{ .pixels_left = 1 };
    try testing.expect((try load(testing.io, a, "", &.{clip}, &budget))[0] == null);
    budget = .{ .encoded_left = encoded.len, .pixels_left = 2, .work_left = 2 };
    const runs = try load(testing.io, a, "", &.{ clip, clip, clip }, &budget);
    try testing.expect(runs[0] != null and runs[1] != null and runs[2] == null);
    budget = .{ .pixels_left = 3 };
    try testing.expect((try load(testing.io, a, "", &.{clip}, &budget))[0] != null);
    try testing.expect((try load(testing.io, a, "", &.{clip}, &budget))[0] == null);
    // A valid IHDR for 2048x1025, deliberately missing the image stream.
    // Enforce the single-image ceiling before inflating or consuming quota.
    budget = .{ .pixels_left = 2048 * 1025 };
    const huge = picture(.{ .path = prefix ++ "iVBORw0KGgoAAAANSUhEUgAACAAAAAQBCAYAAAC+W2rh" });
    const limited = try load(testing.io, a, "", &.{ huge, clip }, &budget);
    try testing.expect(limited[0] == null and limited[1] != null);
    const payload_len = 256 * 1024 + 4;
    budget = .{ .encoded_left = payload_len };
    const uri = try a.alloc(u8, prefix.len + payload_len);
    @memcpy(uri[0..prefix.len], prefix);
    @memset(uri[prefix.len..], 'A');
    const valid = try load(testing.io, a, "", &.{ picture(.{ .path = uri }), clip }, &budget);
    try testing.expect(valid[0] == null and valid[1] != null);
}

test "inline PNG budgets cover compressed data, full decoded sheets and repeated drawing" {
    const io = testing.io;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try sprite(a);
    try tmp.dir.writeFile(io, .{ .sub_path = "sheet.png", .data = data });
    const master = try tmp.dir.realPathFileAlloc(io, ".", a);
    var budget: Budget = .{};
    var loader: Loader = .{
        .arena = a,
        .io = io,
        .master = master,
        .files = try Assets.open(io, master),
        .local = .{ .pixels_left = 5, .work_left = 2 },
        .embedded = &budget,
    };
    defer loader.files.?.close();
    defer loader.sources.deinit(a);
    const clip: t.Picture = .{ .path = "sheet.png", .clip = .{ 1, 1, 2, 2 } };
    loader.files.?.bytes_left = data.len - 1;
    try testing.expectError(error.FileTooBig, loader.render(clip));
    loader.files.?.bytes_left = data.len * 2;
    try testing.expectError(error.ImageBudgetExceeded, loader.render(clip));
    loader.local.pixels_left = 6;
    try testing.expectEqual(255, (try loader.render(clip)).pixels[0].a);
    try testing.expectEqual(255, (try loader.render(clip)).pixels[0].a);
    try testing.expectError(error.ImageBudgetExceeded, loader.render(clip));
}

test "inline PNG cannot follow links in or leading to master" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/ok.png", .data = try sprite(a) });
    try tmp.dir.symLink(io, "ghost", "alias", .{ .is_directory = true });
    try tmp.dir.symLink(io, ".", "ghost/master/dir", .{ .is_directory = true });
    try tmp.dir.symLink(io, "ok.png", "ghost/master/link.png", .{});
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const real = try std.fs.path.join(a, &.{ base, "ghost/master" });
    const alias = try std.fs.path.join(a, &.{ base, "alias/master" });
    var budget: Budget = .{};
    const blocked = try load(io, a, real, &.{ picture(.{ .path = "dir/ok.png" }), picture(.{ .path = "LINK.PNG" }) }, &budget);
    try testing.expect(blocked[0] == null and blocked[1] == null);
    const redirected = try load(io, a, alias, &.{picture(.{ .path = "ok.png" })}, &budget);
    try testing.expect(redirected[0] == null);
}

test "inline PNG paint retains clipping offsets and respects the balloon silhouette only in background" {
    const clear: sm.Pixel = .{ .r = 0, .g = 0, .b = 0, .a = 0 };
    const blue: sm.Pixel = .{ .r = 0, .g = 0, .b = 255, .a = 63 };
    const red: sm.Pixel = .{ .r = 255, .g = 0, .b = 0, .a = 127 };
    var pixels = [_]sm.Pixel{ clear, blue, clear, blue, blue, blue };
    var artwork = [_]sm.Pixel{ clear, clear, clear, clear, clear, red, red, red };
    const dst: sm.Bitmap = .{ .width = 3, .height = 2, .pixels = &pixels };
    const src: sm.Bitmap = .{ .width = 4, .height = 2, .pixels = &artwork };
    const bounds: m.Rect = .{ .left = -1, .top = -1, .right = 3, .bottom = 1 };
    const clip: m.Rect = .{ .left = 0, .top = 0, .right = 2, .bottom = 2 };
    paint(dst, src, bounds, clip, false);
    try testing.expectEqual(clear, pixels[0]);
    try testing.expectEqual(sm.Pixel{ .r = 127, .g = 0, .b = 128, .a = 63 }, pixels[1]);
    paint(dst, src, bounds, clip, true);
    try testing.expectEqual(red, pixels[0]);
    try testing.expectEqual(clear, pixels[2]);
    try testing.expectEqual(blue, pixels[3]);
}
