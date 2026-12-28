const std = @import("std");
const model = @import("model.zig");
const testing = std.testing;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const flate = std.compress.flate;
const signature = "\x89PNG\r\n\x1a\n";

pub const Decoded = struct {
    bitmap: model.Bitmap,
    has_alpha: bool,
};

pub const Key = enum {
    none,
    clear,
    clear_black,
    black,

    fn apply(action: Key, pixel: *model.Pixel, matches: bool) void {
        if (action == .clear or action == .clear_black) pixel.a = if (matches) 0 else 255;
        if (matches and (action == .black or action == .clear_black))
            pixel.* = .{ .r = 0, .g = 0, .b = 0, .a = pixel.a };
    }
};

const KeyPolicy = struct {
    with_alpha: Key = .none,
    without_alpha: Key = .none,
};

fn word(bytes: *const [4]u8) u32 {
    return std.mem.readInt(u32, bytes, .big);
}

const Chunk = struct {
    kind: u32,
    payload: Bytes,

    fn next(bytes: Bytes, pos: *usize) !Chunk {
        const rest = bytes[pos.*..];
        if (rest.len < 12) return error.InvalidPng;
        const length: usize = word(rest[0..4]);
        if (length > 0x7fffffff or length > rest.len - 12) return error.InvalidPng;
        const name = rest[4..8];
        for (name) |c| if (!std.ascii.isAlphabetic(c)) return error.InvalidPng;
        const crc = word(rest[8 + length ..][0..4]);
        if (crc != std.hash.Crc32.hash(rest[4 .. 8 + length])) return error.InvalidPng;
        pos.* += 12 + length;
        return .{ .kind = word(name), .payload = rest[8 .. 8 + length] };
    }
};

const Format = struct {
    width: u32,
    height: u32,
    depth: u8,
    color: enum { gray, rgb, indexed, gray_alpha, rgba },
    interlaced: bool,
    palette: Bytes = &.{},
    transparency: Bytes = &.{},
    key: [3]u16 = @splat(0),
    palette_key: Key = .none,

    fn header(data: Bytes) !Format {
        if (data.len != 13 or data[10] != 0 or data[11] != 0 or data[12] > 1) return error.InvalidPng;
        const depth = data[8];
        switch (depth) {
            1, 2, 4 => if (data[9] != 0 and data[9] != 3) return error.InvalidPng,
            8 => {},
            16 => if (data[9] == 3) return error.InvalidPng,
            else => return error.InvalidPng,
        }
        return .{
            .width = word(data[0..4]),
            .height = word(data[4..8]),
            .depth = depth,
            .color = switch (data[9]) {
                0 => .gray,
                2 => .rgb,
                3 => .indexed,
                4 => .gray_alpha,
                6 => .rgba,
                else => return error.InvalidPng,
            },
            .interlaced = data[12] == 1,
        };
    }

    fn bitsPerPixel(f: Format) usize {
        const channels: usize = switch (f.color) {
            .gray, .indexed => 1,
            .gray_alpha => 2,
            .rgb => 3,
            .rgba => 4,
        };
        return channels * f.depth;
    }

    fn setPalette(f: *Format, data: Bytes) !void {
        if (f.palette.len != 0 or f.transparency.len != 0 or f.color == .gray or f.color == .gray_alpha)
            return error.InvalidPng;
        if (data.len == 0 or data.len % 3 != 0 or data.len > 768) return error.InvalidPng;
        if (f.color == .indexed and data.len / 3 > @as(usize, 1) << @intCast(f.depth)) return error.InvalidPng;
        f.palette = data;
    }

    fn setTransparency(f: *Format, data: Bytes) !void {
        if (f.transparency.len != 0) return error.InvalidPng;
        switch (f.color) {
            .indexed => if (data.len == 0 or data.len > f.palette.len / 3) return error.InvalidPng,
            .gray, .rgb => {
                if (data.len != @as(usize, if (f.color == .gray) 2 else 6)) return error.InvalidPng;
                const mask = @as(u16, 0xffff) >> @intCast(16 - f.depth);
                for (0..data.len / 2) |i| {
                    f.key[i] = std.mem.readInt(u16, data[i * 2 ..][0..2], .big) & mask;
                }
            },
            .gray_alpha, .rgba => return error.InvalidPng,
        }
        f.transparency = data;
    }

    fn sample(f: *const Format, row: Bytes, i: usize) u16 {
        return switch (f.depth) {
            16 => std.mem.readInt(u16, row[i * 2 ..][0..2], .big),
            8 => row[i],
            else => blk: {
                const bit = i * f.depth;
                const shift: u3 = @intCast(8 - f.depth - bit % 8);
                const mask = (@as(u8, 1) << @intCast(f.depth)) - 1;
                break :blk (row[bit / 8] >> shift) & mask;
            },
        };
    }

    fn scale(f: *const Format, value: u16) u8 {
        return @intCast(switch (f.depth) {
            1 => value * 255,
            2 => value * 85,
            4 => value * 17,
            8 => value,
            16 => (@as(u32, value) + 128) / 257,
            else => unreachable,
        });
    }

    fn pixel(f: *const Format, row: Bytes, x: usize) !model.Pixel {
        switch (f.color) {
            .indexed => {
                const index: usize = f.sample(row, x);
                if (index >= f.palette.len / 3) return error.InvalidPng;
                const rgb = f.palette[index * 3 ..][0..3];
                var result = model.Pixel{
                    .r = rgb[0],
                    .g = rgb[1],
                    .b = rgb[2],
                    .a = if (index < f.transparency.len) f.transparency[index] else 255,
                };
                if (f.palette_key != .none) f.palette_key.apply(&result, index == f.key[0]);
                return result;
            },
            .gray, .gray_alpha => {
                const alpha = f.color == .gray_alpha;
                const i = if (alpha) 2 * x else x;
                const gray = f.sample(row, i);
                const v = f.scale(gray);
                const clear = f.transparency.len != 0 and gray == f.key[0];
                return .{
                    .r = v,
                    .g = v,
                    .b = v,
                    .a = if (alpha) f.scale(f.sample(row, i + 1)) else if (clear) 0 else 255,
                };
            },
            .rgb, .rgba => {
                const alpha = f.color == .rgba;
                const i = if (alpha) 4 * x else 3 * x;
                const r = f.sample(row, i);
                const g = f.sample(row, i + 1);
                const b = f.sample(row, i + 2);
                const clear = f.transparency.len != 0 and r == f.key[0] and g == f.key[1] and b == f.key[2];
                return .{
                    .r = f.scale(r),
                    .g = f.scale(g),
                    .b = f.scale(b),
                    .a = if (alpha) f.scale(f.sample(row, i + 3)) else if (clear) 0 else 255,
                };
            },
        }
    }
};

// Present consecutive, already validated IDATs as one zlib stream without
// allocating another copy of the compressed file or an array of chunk offsets.
const Idat = struct {
    reader: Reader,
    chunks: Bytes = &.{},
    payload: Bytes = &.{},
    supplied_in_chunk: usize = 0,

    fn init(chunks: Bytes, buffer: []u8) Idat {
        if (word(chunks[0..4]) == chunks.len - 12) {
            const data = chunks[8 .. chunks.len - 4];
            return .{ .reader = .fixed(data), .supplied_in_chunk = data.len };
        }
        return .{
            .reader = .{ .vtable = &.{ .stream = stream }, .buffer = buffer, .seek = 0, .end = 0 },
            .chunks = chunks,
        };
    }

    fn stream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const self: *Idat = @alignCast(@fieldParentPtr("reader", r));
        while (self.payload.len == 0) {
            if (self.chunks.len == 0) return error.EndOfStream;
            const len: usize = word(self.chunks[0..4]);
            self.payload = self.chunks[8..][0..len];
            self.chunks = self.chunks[len + 12 ..];
            self.supplied_in_chunk = 0;
        }
        const n = try w.write(limit.sliceConst(self.payload));
        self.payload = self.payload[n..];
        self.supplied_in_chunk += n;
        return n;
    }

    // PNG §11.2.3 permits padding after the zlib trailer in its final IDAT.
    // Account for read-ahead and allow subsequent zero-length IDATs.
    fn onlyFinalPadding(self: *Idat) bool {
        if (self.reader.buffered().len >= self.supplied_in_chunk) return false;
        var remaining = self.chunks;
        while (remaining.len != 0) : (remaining = remaining[12..]) {
            if (word(remaining[0..4]) != 0) return false;
        }
        return true;
    }
};

fn paeth(a: u8, b: u8, c: u8) u8 {
    const da = @as(i16, b) - c;
    const db = @as(i16, a) - c;
    const dc = @abs(da + db);
    if (@abs(da) <= @abs(db) and @abs(da) <= dc) return a;
    return if (@abs(db) <= dc) b else c;
}

fn unfilter(filter: u8, row: []u8, above: Bytes, step: usize) !void {
    switch (filter) {
        0 => {},
        1 => for (row[step..], 0..) |*b, i| {
            b.* +%= row[i];
        },
        2 => for (row, above) |*b, up| {
            b.* +%= up;
        },
        3, 4 => for (row, above, 0..) |*b, up, i| {
            const left = if (i >= step) row[i - step] else 0;
            b.* +%= if (filter == 3)
                @intCast((@as(u16, left) + up) / 2)
            else
                paeth(left, up, if (i >= step) above[i - step] else 0);
        },
        else => return error.InvalidPng,
    }
}

const Pass = struct { x: usize, y: usize, dx: usize, dy: usize };
const normal = [_]Pass{.{ .x = 0, .y = 0, .dx = 1, .dy = 1 }};
const adam7 = [_]Pass{
    .{ .x = 0, .y = 0, .dx = 8, .dy = 8 },
    .{ .x = 4, .y = 0, .dx = 8, .dy = 8 },
    .{ .x = 0, .y = 4, .dx = 4, .dy = 8 },
    .{ .x = 2, .y = 0, .dx = 4, .dy = 4 },
    .{ .x = 0, .y = 2, .dx = 2, .dy = 4 },
    .{ .x = 1, .y = 0, .dx = 2, .dy = 2 },
    .{ .x = 0, .y = 1, .dx = 1, .dy = 2 },
};

fn expectEnd(reader: *Reader) !void {
    var byte: [1]u8 = undefined;
    if ((reader.readSliceShort(&byte) catch return error.InvalidPng) != 0) return error.InvalidPng;
}

fn inflate(arena: Allocator, chunks: Bytes, f: *Format, bitmap: model.Bitmap) !void {
    var scratch: [4096]u8 = undefined;
    var input = Idat.init(chunks, &scratch);
    const header = input.reader.peek(2) catch return error.InvalidPng;
    // flate checks CM and CINFO, but PNG also forbids a preset dictionary.
    if (header[1] & 0x20 != 0 or std.mem.readInt(u16, header[0..2], .big) % 31 != 0)
        return error.InvalidPng;

    var window: [flate.max_window_len]u8 = undefined;
    var z = flate.Decompress.init(&input.reader, .zlib, &window);
    var adler: std.hash.Adler32 = .{};
    const bits = f.bitsPerPixel();
    const stride = 1 + (f.width * bits + 7) / 8;
    const rows = try arena.alloc(u8, 2 * stride);
    defer arena.free(rows);
    const passes: []const Pass = if (f.interlaced) &adam7 else &normal;
    for (passes) |pass| {
        if (pass.x >= f.width or pass.y >= f.height) continue;
        const width = (f.width - pass.x + pass.dx - 1) / pass.dx;
        const size = 1 + (width * bits + 7) / 8;
        var previous = rows[0..size];
        var current = rows[stride..][0..size];
        @memset(previous[1..], 0);
        var y = pass.y;
        while (y < f.height) : (y += pass.dy) {
            z.reader.readSliceAll(current) catch return error.InvalidPng;
            adler.update(current);
            const row = current[1..];
            try unfilter(current[0], row, previous[1..], (bits + 7) / 8);
            // Pass zero includes (0,0) even with Adam7. Distinct palette
            // entries may have identical RGB, so key before expanding them.
            if (f.palette_key != .none and y == 0 and pass.x == 0) f.key[0] = f.sample(row, 0);
            const dest = bitmap.pixels[y * f.width + pass.x ..];
            if (pass.dx == 1 and f.color == .rgba and f.depth == 8) {
                @memcpy(std.mem.sliceAsBytes(dest[0..width]), row);
            } else {
                for (0..width) |x| dest[x * pass.dx] = try f.pixel(row, x);
            }
            std.mem.swap([]u8, &previous, &current);
        }
    }
    // A final read forces flate to consume the trailer even at a block boundary.
    try expectEnd(&z.reader);
    if (adler.adler != z.container_metadata.zlib.adler or !input.onlyFinalPadding()) return error.InvalidPng;
}

fn readHeader(bytes: Bytes, pos: *usize) !Format {
    if (!std.mem.startsWith(u8, bytes, signature)) return error.InvalidPng;
    pos.* = signature.len;
    const first = try Chunk.next(bytes, pos);
    if (first.kind != word("IHDR")) return error.InvalidPng;
    return Format.header(first.payload);
}

fn checkSize(width: u32, height: u32) !void {
    if (width == 0 or height == 0 or width > 32768 or height > 32768 or
        @as(u64, width) * height > 64 * 1024 * 1024) return error.InvalidImageSize;
}

pub const Header = [signature.len + 12 + 13]u8;
pub const Size = struct { width: u32, height: u32 };

/// Verify just the signature and IHDR (including its CRC), without inflating IDAT.
pub fn headerSize(bytes: *const Header) !Size {
    var pos: usize = undefined;
    const format = try readHeader(bytes, &pos);
    try checkSize(format.width, format.height);
    return .{ .width = format.width, .height = format.height };
}

pub fn decode(arena: Allocator, bytes: Bytes) !Decoded {
    return decodeWithPaletteKey(arena, bytes, .{});
}

fn keyRgb(bitmap: model.Bitmap, action: Key) void {
    const key = bitmap.pixels[0];
    for (bitmap.pixels) |*p| action.apply(p, p.r == key.r and p.g == key.g and p.b == key.b);
}

/// Balloon thumbnails make every pixel matching the top-left RGB transparent.
pub fn decodePnr(arena: Allocator, bytes: Bytes) !model.Bitmap {
    const bitmap = (try decode(arena, bytes)).bitmap;
    keyRgb(bitmap, .clear_black);
    return bitmap;
}

/// Key by the original palette index for indexed PNGs and by RGB otherwise.
pub fn decodeWithPaletteKey(arena: Allocator, bytes: Bytes, policy: KeyPolicy) !Decoded {
    var pos: usize = undefined;
    var format = try readHeader(bytes, &pos);
    var start: usize = 0;
    var end: usize = 0;
    while (true) {
        const offset = pos;
        const chunk = try Chunk.next(bytes, &pos);
        switch (chunk.kind) {
            word("PLTE") => {
                if (start != 0) return error.InvalidPng;
                try format.setPalette(chunk.payload);
            },
            word("tRNS") => {
                if (start != 0) return error.InvalidPng;
                try format.setTransparency(chunk.payload);
            },
            word("IDAT") => {
                if (start == 0) start = offset else if (end != offset) return error.InvalidPng;
                if (format.color == .indexed and format.palette.len == 0) return error.InvalidPng;
                end = pos;
            },
            word("IEND") => {
                if (chunk.payload.len != 0 or start == 0 or pos != bytes.len) return error.InvalidPng;
                break;
            },
            word("acTL"), word("fcTL"), word("fdAT") => return error.UnsupportedAnimatedPng,
            else => if (chunk.kind & 0x20000000 == 0) return error.InvalidPng,
        }
    }
    const has_alpha = format.color == .gray_alpha or format.color == .rgba or format.transparency.len != 0;
    const action = if (has_alpha) policy.with_alpha else policy.without_alpha;
    if (format.color == .indexed) format.palette_key = action;
    const bitmap = try model.Bitmap.init(arena, format.width, format.height);
    errdefer arena.free(bitmap.pixels);
    try inflate(arena, bytes[start..end], &format, bitmap);
    if (format.color != .indexed and action != .none) keyRgb(bitmap, action);
    return .{ .bitmap = bitmap, .has_alpha = has_alpha };
}

fn beginChunk(w: *Writer, kind: *const [4]u8) !usize {
    const mark = w.end;
    try w.writeInt(u32, 0, .big);
    try w.writeAll(kind);
    return mark;
}

fn endChunk(w: *Writer, mark: usize) !void {
    // The allocating writer may have moved since beginChunk.
    const bytes = w.buffered()[mark..];
    std.mem.writeInt(u32, bytes[0..4], @intCast(bytes.len - 8), .big);
    try w.writeInt(u32, std.hash.Crc32.hash(bytes[4..]), .big);
}

pub fn encode(arena: Allocator, bitmap: model.Bitmap) !Bytes {
    const width = bitmap.width;
    const height = bitmap.height;
    try checkSize(width, height);
    if (bitmap.pixels.len != width * height) return error.InvalidImageSize;

    var output = try Writer.Allocating.initCapacity(arena, 256);
    defer output.deinit();
    const w = &output.writer;
    try w.writeAll(signature);
    const ihdr = try beginChunk(w, "IHDR");
    try w.writeInt(u32, width, .big);
    try w.writeInt(u32, height, .big);
    try w.writeAll(&.{ 8, 6, 0, 0, 0 });
    try endChunk(w, ihdr);

    const idat = try beginChunk(w, "IDAT");
    var window: [flate.max_window_len]u8 = undefined;
    var z = try flate.Compress.init(w, &window, .zlib, .default);
    for (0..height) |y| {
        try z.writer.writeByte(0);
        try z.writer.writeAll(std.mem.sliceAsBytes(bitmap.pixels[y * width ..][0..width]));
    }
    try z.finish();
    try endChunk(w, idat);
    try endChunk(w, try beginChunk(w, "IEND"));
    return output.toOwnedSlice();
}

// Independent, zlib-compressed PNG vectors. Only signature and IEND are shared.
fn fixture(comptime chunks: Bytes) [chunks.len / 2 + 20]u8 {
    var bytes: [chunks.len / 2 + 20]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, "89504e470d0a1a0a" ++ chunks ++ "0000000049454e44ae426082") catch unreachable;
    return bytes;
}

test "packed palette indices use partial tRNS across split and empty IDATs" {
    const png = fixture("0000000d49484452000000040000000102030000008452e75e" ++
        "00000009504c5445ff000000ff000000ff2d4acd8a0000000274524e53007bb144658c" ++
        "00000001494441547876e684e6000000004944415435af061e00000008494441549c63500100002600de090822000000014944415425633ca9af");
    const image = try decode(testing.allocator, &png);
    defer testing.allocator.free(image.bitmap.pixels);
    try testing.expect(image.has_alpha);
    try testing.expectEqualSlices(u8, &.{ 255, 0, 0, 0, 0, 0, 255, 255, 0, 255, 0, 123, 255, 0, 0, 0 }, std.mem.sliceAsBytes(image.bitmap.pixels));
}

test "keyed indexed art keeps an opaque duplicate of the top-left palette color" {
    // Indices 3, 1, 0, 2, 3. Both 3 and 1 encode #abcd00. The optional
    // tRNS makes a different color transparent and the key partly opaque.
    const header = "0000000d4948445200000005000000010803000000212094c1" ++
        "0000000c504c5445342303abcd00000000abcd00faa43d6d";
    const pixels = "0000000e49444154789c63606664606206000020000ac8a4a94f";
    const indexed = fixture(header ++ pixels);
    const transparent = fixture(header ++ "0000000474524e539bff00046027f0cb" ++ pixels);
    const image = @import("image.zig");
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Bytes{ &indexed, &transparent }) |bytes| {
        const keyed = try image.prepare(a, bytes, null, .key, false);
        for (keyed.pixels, [_]u8{ 0, 255, 255, 255, 0 }) |p, alpha| try testing.expectEqual(alpha, p.a);
        try testing.expectEqual(0, keyed.pixels[0].r);
        try testing.expectEqual(0xab, keyed.pixels[1].r);
        // Balloon PNR explicitly keys by color, not palette identity.
        const thumbnail = try decodePnr(a, bytes);
        for (thumbnail.pixels, [_]u8{ 0, 0, 255, 255, 0 }) |p, alpha| try testing.expectEqual(alpha, p.a);
    }
    const fallback = try image.prepareWithOptions(a, &indexed, null, .self, false, false);
    try testing.expectEqual(0, fallback.pixels[0].a);
    try testing.expectEqual(0xab, fallback.pixels[0].r);
    try testing.expectEqual(255, fallback.pixels[1].a);
    const embedded = try image.prepare(a, &transparent, null, .self, false);
    for (embedded.pixels, [_]u8{ 4, 255, 155, 0, 4 }) |p, alpha| try testing.expectEqual(alpha, p.a);
    const opaque_art = try image.prepare(a, &transparent, null, .key, true);
    for (opaque_art.pixels) |p| try testing.expectEqual(255, p.a);
    const masked = try image.prepare(a, &transparent, &indexed, .key, false);
    try testing.expectEqual(0xab, masked.pixels[0].a);
    try testing.expectEqual(0, masked.pixels[0].r);
    try testing.expectEqual(0xab, masked.pixels[1].r);

    // Painting the key black must neither discard tRNS nor darken a
    // duplicate RGB entry. A PNA must reveal only the same keyed index.
    for ([_]model.Alpha{ .self, .full }) |mode| {
        const painted = try image.prepareWithOptions(a, &transparent, null, mode, false, true);
        try testing.expectEqual(model.Pixel{ .r = 0, .g = 0, .b = 0, .a = 4 }, painted.pixels[0]);
        try testing.expectEqual(model.Pixel{ .r = 0xab, .g = 0xcd, .b = 0, .a = 255 }, painted.pixels[1]);
        try testing.expectEqual(155, painted.pixels[2].a);
        const revealed = try image.prepareWithOptions(a, &indexed, &indexed, mode, false, true);
        try testing.expectEqual(model.Pixel{ .r = 0, .g = 0, .b = 0, .a = 0xab }, revealed.pixels[0]);
        try testing.expectEqual(0xab, revealed.pixels[1].r);
    }
}

test "Adam7 resets packed grayscale scanline boundaries and skips empty passes" {
    const png = fixture("0000000d49484452000000050000000504000000011af3a4ae" ++
        "0000002349444154789c6360607060e861506058c0e0d6c020cc10ce309b41d9358121bd7301003d4405b0c9855183");
    const image = try decode(testing.allocator, &png);
    defer testing.allocator.free(image.bitmap.pixels);
    try testing.expect(!image.has_alpha);
    try testing.expectEqual(5, image.bitmap.width);
    try testing.expectEqual(5, image.bitmap.height);
    for (image.bitmap.pixels, 0..) |pixel, i| {
        const gray: u8 = @intCast(17 * (i % 5 + 2 * (i / 5)));
        try testing.expectEqual(model.Pixel{ .r = gray, .g = gray, .b = gray, .a = 255 }, pixel);
    }
    const tiny = fixture("0000000d4948445200000001000000011004000001928be0d70000000d49444154789c6368683031010004210169fc75c48c");
    const ga = try decode(testing.allocator, &tiny);
    defer testing.allocator.free(ga.bitmap.pixels);
    try testing.expect(ga.has_alpha);
    try testing.expectEqual(model.Pixel{ .r = 128, .g = 128, .b = 128, .a = 52 }, ga.bitmap.pixels[0]);
}

test "Adam7 row positions cross the 8-bit boundary on a 1x257 image" {
    const png = fixture("0000000d4948445200000001000001010800000001eb0ea077" ++
        "0000000e49444154789c63601805231b0000020200016595b9e5");
    const image = try decode(testing.allocator, &png);
    defer testing.allocator.free(image.bitmap.pixels);
    try testing.expectEqual(1, image.bitmap.width);
    try testing.expectEqual(257, image.bitmap.height);
    for (image.bitmap.pixels) |pixel| {
        try testing.expectEqual(model.Pixel{ .r = 0, .g = 0, .b = 0, .a = 255 }, pixel);
    }
}

test "transparency keys compare samples before 1-bit expansion or 16-bit reduction" {
    const bits = fixture("0000000d4948445200000003000000010100000000339b29190000000274524e5300010194fdae0000000a49444154789c6358000000a200a1dc8db1cc");
    const gray = try decode(testing.allocator, &bits);
    defer testing.allocator.free(gray.bitmap.pixels);
    try testing.expect(gray.has_alpha);
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 0, 0, 0, 0, 255, 255, 255, 255, 0 }, std.mem.sliceAsBytes(gray.bitmap.pixels));
    const rgb = fixture("0000000d49484452000000020000000110020000002bd0349e0000000674524e53123456789abc89e44ee6" ++
        "0000001349444154789c63103209ab98b547c8144402001ace04d60e49937f");
    const image = try decode(testing.allocator, &rgb);
    defer testing.allocator.free(image.bitmap.pixels);
    try testing.expectEqualSlices(u8, &.{ 18, 86, 154, 0, 18, 86, 154, 255 }, std.mem.sliceAsBytes(image.bitmap.pixels));
}

test "only low sample bits of grayscale and RGB transparency keys are significant" {
    const gray = fixture("0000000d4948445200000003000000010100000000339b2919" ++
        "0000000274524e53ffffc8b5dfc70000000a49444154789c6358000000a200a1dc8db1cc");
    const bits = try decode(testing.allocator, &gray);
    defer testing.allocator.free(bits.bitmap.pixels);
    try testing.expectEqualSlices(u8, &.{ 255, 255, 255, 0, 0, 0, 0, 255, 255, 255, 255, 0 }, std.mem.sliceAsBytes(bits.bitmap.pixels));

    const rgb = fixture("0000000d49484452000000020000000108020000007b40e8dd" ++
        "0000000674524e53aa12bb34cc56c05719af0000000f49444154789c63103209133209050003c201382d4a7990");
    const image = try decode(testing.allocator, &rgb);
    defer testing.allocator.free(image.bitmap.pixels);
    try testing.expectEqualSlices(u8, &.{ 0x12, 0x34, 0x56, 0, 0x12, 0x34, 0x55, 255 }, std.mem.sliceAsBytes(image.bitmap.pixels));
}

test "ignore padding in the final IDAT but still validate its CRC and zlib trailer" {
    const head = "0000000d49484452000000010000000108000000003a7e9b55";
    const padded = "0000000d49444154789c6350070000290028009100f2e95d42";
    const split = "0000000949444154789c63500700002900d2d26c54000000044944415428009100e7ffdb8d";
    inline for (.{ padded, split, split ++ "000000004944415435af061e" }) |data| {
        const image = try decode(testing.allocator, &fixture(head ++ data));
        defer testing.allocator.free(image.bitmap.pixels);
        try testing.expectEqual(model.Pixel{ .r = 39, .g = 39, .b = 39, .a = 255 }, image.bitmap.pixels[0]);
    }
    var bad_crc = fixture(head ++ padded);
    bad_crc[bad_crc.len - 17] ^= 1;
    try testing.expectError(error.InvalidPng, decode(testing.allocator, &bad_crc));
    try testing.expectError(error.InvalidPng, decode(testing.allocator, &fixture(head ++ "0000000d49444154789c6350070000290000009100976fda93")));
    try testing.expectError(error.InvalidPng, decode(testing.allocator, &fixture(head ++ padded ++ "0000000149444154015f3f4d7e")));
}

test "reserved chunk bit permits an unknown ancillary but not a critical chunk" {
    const head = "0000000d49484452000000010000000108000000003a7e9b55";
    const data = "0000000a49444154789c63500700002900288b6300f6";
    const image = try decode(testing.allocator, &fixture(head ++ "00000001616263615a4e96011d" ++ data));
    defer testing.allocator.free(image.bitmap.pixels);
    try testing.expectEqual(model.Pixel{ .r = 39, .g = 39, .b = 39, .a = 255 }, image.bitmap.pixels[0]);
    try testing.expectError(error.InvalidPng, decode(testing.allocator, &fixture(head ++ "00000001416263615a8f572e19" ++ data)));
}

test "all five filters reconstruct previous bytes with wrapping arithmetic" {
    const png = fixture("0000000d4948445200000003000000050800000000a51a097e" ++
        "0000001c49444154789c63e0123162fcc55dccc4cfc4c4fc9ff5120bd33f260028f304be74283af9");
    const image = try decode(testing.allocator, &png);
    defer testing.allocator.free(image.bitmap.pixels);
    const expected = [_]u8{ 10, 20, 50, 250, 5, 120, 9, 7, 122, 3, 10, 20, 5, 8, 22 };
    for (image.bitmap.pixels, expected) |pixel, gray| try testing.expectEqual(gray, pixel.r);
}

test "damaged chunks, bad checksums, incorrect scanline sizes, animation and oversized dimensions are rejected" {
    const head = "0000000d49484452000000010000000108000000003a7e9b55";
    const data = "0000000a49444154789c63500700002900288b6300f6";
    var png = fixture(head ++ data);
    try testing.expectError(error.InvalidPng, decode(testing.allocator, png[0 .. png.len - 1]));
    png[30] ^= 1;
    try testing.expectError(error.InvalidPng, decode(testing.allocator, &png));
    inline for (.{
        "0000000b49444154789c63505703000077004e63ab1ce1", // extra pixel
        "0000000949444154789c630000000100015eff7df9", // short row
        "0000000a49444154789c635507000033002db880fd78", // filter 5
        "0000000a49444154789c6350070000290000bed6a80c", // Adler-32, valid chunk CRC
    }) |bad| try testing.expectError(error.InvalidPng, decode(testing.allocator, &fixture(head ++ bad)));
    try testing.expectError(error.UnsupportedAnimatedPng, decode(testing.allocator, &fixture(head ++ "000000086163544c0000000100000000b42de9a0" ++ data)));
    try testing.expectError(error.InvalidImageSize, decode(testing.allocator, &fixture("0000000d4948445200008000000080000800000000e117fca3" ++ data)));
}

test "RGBA round trip preserves hidden color and alpha beyond a deflate window" {
    const bitmap = try model.Bitmap.init(testing.allocator, 257, 89);
    defer testing.allocator.free(bitmap.pixels);
    for (bitmap.pixels, 0..) |*p, i| p.* = .{ .r = 197, .g = @truncate(i), .b = @truncate(i / 256), .a = @truncate(i * 17) };
    const encoded = try encode(testing.allocator, bitmap);
    defer testing.allocator.free(encoded);
    const result = try decode(testing.allocator, encoded);
    defer testing.allocator.free(result.bitmap.pixels);
    try testing.expect(result.has_alpha);
    try testing.expectEqual(bitmap.width, result.bitmap.width);
    try testing.expectEqual(bitmap.height, result.bitmap.height);
    try testing.expectEqualSlices(model.Pixel, bitmap.pixels, result.bitmap.pixels);
}
