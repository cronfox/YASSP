//! Offscreen Windows GDI text for Balloon runs.
const std = @import("std");
const m = @import("model.zig");
const Allocator = std.mem.Allocator;
const Bytes = m.Bytes;
const win = std.os.windows;

const Writing = enum { horizontal, vertical, no_vertical_face };
const Presentation = enum { upright, clockwise, upper_right };

pub const Face = struct {
    line_height: u32,
    writing: Writing,
    raster_height: u32,
    dc: win.HDC,
    font: win.HANDLE,
    arena: Allocator,
    scratch: std.ArrayList(u16) = .empty,
    dib: ?win.HANDLE = null,
    bits: [*]u32 = undefined,
    stride: u32 = 0,

    pub fn init(arena: Allocator, spec: m.Font) !Face {
        const dc = CreateCompatibleDC(null) orelse return error.DeviceContextFailed;
        errdefer _ = DeleteDC(dc);
        var desc = LogFont{
            .height = -@as(i32, spec.height), // em height in pixels, not points
            .weight = if (spec.bold) 700 else 400,
            .italic = @intFromBool(spec.italic),
            .underline = @intFromBool(spec.underline and !spec.vertical),
            .strike = @intFromBool(spec.strike),
        };
        const writing = try desc.chooseFamily(dc, spec);
        const font = CreateFontIndirectW(&desc) orelse return error.FontCreationFailed;
        errdefer _ = DeleteObject(font);
        const old = SelectObject(dc, font) orelse return error.FontSelectionFailed;
        errdefer _ = SelectObject(dc, old);
        if (SetTextColor(dc, 0x00ffffff) == 0xffffffff or SetBkMode(dc, 1) == 0)
            return error.FontSelectionFailed; // white ink, TRANSPARENT background
        const size = try extent(dc, &.{'M'});
        if (size.height <= 0 or size.height > 32768) return error.FontMeasurementFailed;
        return .{
            .dc = dc,
            .font = font,
            .line_height = if (spec.vertical) spec.height else @intCast(size.height),
            .raster_height = @intCast(size.height),
            .arena = arena,
            .writing = writing,
        };
    }

    pub fn deinit(self: *Face) void {
        // Destroy the private DC first to deselect both of our objects.
        _ = DeleteDC(self.dc);
        if (self.dib) |bitmap| _ = DeleteObject(bitmap);
        _ = DeleteObject(self.font);
        self.scratch.deinit(self.arena);
    }

    fn encode(self: *Face, utf8: Bytes) ![]const u16 {
        // One UTF-16 unit per input byte is an upper bound, not the GDI count.
        try self.scratch.ensureTotalCapacity(self.arena, utf8.len);
        const buffer = self.scratch.unusedCapacitySlice();
        return buffer[0..try std.unicode.utf8ToUtf16Le(buffer, utf8)];
    }

    fn advance(self: *Face, text: []const u16) !u32 {
        var width: u32 = 0;
        var rest = text;
        while (nextSpan(&rest)) |span| {
            const size = try extent(self.dc, span);
            width = try std.math.add(u32, width, @intCast(size.width));
        }
        return width;
    }

    fn presentation(self: *const Face, text: []const u16) Presentation {
        switch (self.writing) {
            .horizontal => return .upright,
            // At zero escapement GDI's @ face lays the column on its side:
            // CJK glyphs are turned left, Latin is not, and punctuation has
            // already been replaced with the font's vertical alternates.
            .vertical => return .clockwise,
            .no_vertical_face => {},
        }
        // Windows installations without East Asian fonts can still supply
        // horizontal glyphs through font linking. Keep wide characters upright.
        const ch = text[0];
        switch (ch) {
            '、', '。', '，', '．' => return .upper_right,
            'ー', '～', '…', '‥', '（', '）', '［', '］', '｛', '｝', '〈'...'】', '〔'...'〟' => return .clockwise,
            else => {},
        }
        return switch (ch) {
            0x2e80...0xa4cf, 0xac00...0xdbff, 0xf900...0xfaff, 0xff01...0xffef => .upright,
            else => .clockwise,
        };
    }

    pub fn measure(self: *Face, utf8: Bytes) !u32 {
        // Flow supplies a single cluster per vertical cell. Native leading
        // and sideways advances affect ink placement, not the column width.
        if (self.writing != .horizontal) {
            if (!std.unicode.utf8ValidateSlice(utf8)) return error.InvalidUtf8;
            return if (utf8.len == 0) 0 else self.line_height;
        }
        return self.advance(try self.encode(utf8));
    }

    pub fn paint(self: *Face, arena: Allocator, utf8: Bytes) !m.Mask {
        if (utf8.len == 0) return .{ .pixels = &.{}, .width = 0, .height = 0, .stride = 0 };
        const text = try self.encode(utf8);
        const advance_px = try self.advance(text);
        // Advances exclude ink overhangs, notably italic endpoints and marks.
        const pad_x = (self.raster_height + 2) / 3;
        const pad_y = (self.raster_height + 7) / 8;
        const height = self.raster_height + 2 * pad_y;
        if (advance_px > 32768 or height > 32768) return error.TextMaskTooLarge;
        const width = advance_px + 2 * pad_x;
        if (width > 32768 or width * height > 64 * 1024 * 1024) return error.TextMaskTooLarge;
        try self.prepare(width, height);
        for (0..height) |y| @memset(self.bits[y * self.stride ..][0..width], 0);

        var rest = text;
        var x: i32 = @intCast(pad_x);
        while (nextSpan(&rest)) |span| {
            if (TextOutW(self.dc, x, @intCast(pad_y), span.ptr, @intCast(span.len)) == 0)
                return error.FontRenderingFailed;
            if (rest.len != 0) x += (try extent(self.dc, span)).width;
        }
        if (GdiFlush() == 0) return error.FontRenderingFailed;

        // GDI does not populate alpha. Grayscale white on black makes the blue
        // byte of each BGRX pixel the coverage, independent of the text color.
        const form = self.presentation(text);
        const cell: i32 = @intCast(self.line_height);
        const centered_x = @divFloor(cell - @as(i32, @intCast(width)), 2);
        const centered_y = @divFloor(cell - @as(i32, @intCast(height)), 2);
        if (form == .clockwise) {
            // A substitute face can have asymmetric leading and Latin ink
            // taller than its em. Fit overhanging sideways ink across the
            // cell; never recenter Japanese punctuation or its bearings.
            var top: u32 = 0;
            var bottom = height;
            if (text[0] < 0x2000) {
                while (top < bottom and std.mem.allEqual(u32, self.bits[top * self.stride ..][0..width], 0)) top += 1;
                while (bottom > top and std.mem.allEqual(u32, self.bits[(bottom - 1) * self.stride ..][0..width], 0)) bottom -= 1;
                if (top == bottom) return .{ .pixels = &.{}, .width = 0, .height = 0, .stride = 0 };
                const left = centered_y + @as(i32, @intCast(height - bottom));
                const right = centered_y + @as(i32, @intCast(height - top));
                if (left < 0 or right > cell) {
                    const fitted = @min(bottom - top, self.line_height);
                    return self.turn(arena, width, top, bottom, fitted, centered_x);
                }
            }
            return self.turn(arena, width, 0, height, height, centered_x);
        }
        const pixels = try arena.alloc(u8, width * height);
        for (0..height) |y| {
            const row = self.bits[y * self.stride ..][0..width];
            for (row, pixels[y * width ..][0..width]) |pixel, *alpha| alpha.* = @truncate(pixel);
        }
        const corner = if (form == .upper_right) @divTrunc(cell, 2) else 0;
        return .{
            .pixels = pixels,
            .width = width,
            .height = height,
            .stride = width,
            .x = if (self.writing == .horizontal) -@as(i32, @intCast(pad_x)) else centered_x + corner,
            .y = centered_y - corner,
        };
    }

    // Rotate directly from the DIB. Only oversized ink needs area averaging;
    // each source row contributes to at most two adjacent output columns.
    fn turn(self: *const Face, arena: Allocator, height: u32, top: u32, bottom: u32, width: u32, y: i32) !m.Mask {
        const pixels = try arena.alloc(u8, width * height);
        const span = bottom - top;
        for (0..height) |column| {
            const row = pixels[column * width ..][0..width];
            if (span == width) {
                for (row, 0..) |*alpha, i| alpha.* = @truncate(self.bits[(bottom - 1 - i) * self.stride + column]);
                continue;
            }
            var dst: usize = 0;
            var weight: u32 = 0;
            var sum: u32 = 0;
            for (0..span) |i| {
                const alpha = self.bits[(bottom - 1 - i) * self.stride + column] & 0xff;
                const take = @min(width, span - weight);
                sum += alpha * take;
                weight += take;
                if (weight == span) {
                    row[dst] = @intCast((sum + span / 2) / span);
                    dst += 1;
                    weight = width - take;
                    sum = alpha * weight;
                }
            }
        }
        return .{
            .pixels = pixels,
            .width = width,
            .height = height,
            .stride = width,
            .x = @divFloor(@as(i32, @intCast(self.line_height)) - @as(i32, @intCast(width)), 2),
            .y = y,
        };
    }

    // Height is fixed for this face. Reuse the top-down DIB across short runs,
    // especially vertical columns where each character is a separate paint.
    fn prepare(self: *Face, width: u32, height: u32) !void {
        if (width <= self.stride) return;
        const header = BitmapInfoHeader{ .width = @intCast(width), .height = -@as(i32, @intCast(height)) };
        var bits: [*]u32 = undefined;
        const bitmap = CreateDIBSection(self.dc, &header, 0, &bits, null, 0) orelse return error.BitmapCreationFailed;
        errdefer _ = DeleteObject(bitmap);
        _ = SelectObject(self.dc, bitmap) orelse return error.BitmapSelectionFailed;
        if (self.dib) |old| _ = DeleteObject(old);
        self.dib = bitmap;
        self.bits = bits;
        self.stride = width;
    }
};

// Keep both measurement and output within GDI's 8192-unit text operation
// limit without splitting a UTF-16 surrogate pair.
fn nextSpan(rest: *[]const u16) ?[]const u16 {
    if (rest.len == 0) return null;
    var n = @min(rest.len, 8192);
    if (rest.*[n - 1] & 0xfc00 == 0xd800) n -= 1;
    const span = rest.*[0..n];
    rest.* = rest.*[n..];
    return span;
}

fn extent(dc: win.HDC, text: []const u16) !Size {
    var size: Size = undefined;
    if (GetTextExtentPoint32W(dc, text.ptr, @intCast(text.len), &size) == 0 or size.width < 0)
        return error.FontMeasurementFailed;
    return size;
}

const LogFont = extern struct {
    height: i32,
    width: i32 = 0,
    escapement: i32 = 0,
    orientation: i32 = 0,
    weight: i32,
    italic: u8,
    underline: u8,
    strike: u8,
    charset: u8 = 1, // DEFAULT_CHARSET
    output_precision: u8 = 0,
    clip_precision: u8 = 0,
    quality: u8 = 4, // ANTIALIASED_QUALITY, not subpixel ClearType
    pitch_and_family: u8 = 0,
    name: [32]u16 = @splat(0),

    fn chooseFamily(self: *LogFont, dc: win.HDC, spec: m.Font) !Writing {
        // Resolve the list before asking for its variant: if the first
        // installed family is Western, use Gothic, not a later list entry.
        const selected = try self.firstFamily(dc, spec.name, spec.files, false) or
            (if (spec.fallback) |name| try self.firstFamily(dc, name, null, false) else false);
        if (spec.vertical) {
            // A private horizontal face is not evidence of a usable @ face.
            const gothic = "MS Gothic,ＭＳ ゴシック,Yu Gothic,Meiryo,MS PGothic,Noto Sans CJK JP,Noto Sans JP," ++
                "Microsoft YaHei,Microsoft JhengHei,Malgun Gothic";
            if (selected and self.installed(dc, true)) return .vertical;
            if (try self.firstFamily(dc, gothic, null, true)) return .vertical;
            if (try self.firstFamily(dc, gothic, null, false)) return .no_vertical_face;
        } else if (selected) return .horizontal;
        // With no installed match, use the system dialog face and smoothing
        // policy rather than the font mapper's arbitrary substitute.
        const dialog = std.unicode.utf8ToUtf16LeStringLiteral("MS Shell Dlg 2");
        @memcpy(self.name[0..dialog.len], dialog);
        self.name[dialog.len] = 0;
        self.quality = 0; // DEFAULT_QUALITY
        return if (spec.vertical) .no_vertical_face else .horizontal;
    }

    fn firstFamily(self: *LogFont, dc: win.HDC, names: Bytes, local: ?*const @import("font_files.zig"), vertical: bool) !bool {
        var candidates = std.mem.splitScalar(u8, names, ',');
        while (candidates.next()) |raw| {
            const family = std.mem.trim(u8, raw, " \t");
            if (family.len == 0 or try std.unicode.calcUtf16LeLen(family) >= self.name.len) continue;
            self.name[try std.unicode.utf8ToUtf16Le(&self.name, family)] = 0;
            // AddFontMemResourceEx faces are private and non-enumerable.
            if (local) |files| for (files.entries[0..files.len]) |entry| {
                if (std.mem.eql(u8, entry.family, family)) return true;
            };
            if (self.installed(dc, vertical)) return true;
        }
        return false;
    }

    // CreateFontIndirectW silently substitutes unavailable families.
    fn installed(self: *LogFont, dc: win.HDC, vertical: bool) bool {
        if (vertical and self.name[0] != '@') {
            const n = std.mem.sliceTo(&self.name, 0).len + 1;
            if (n == self.name.len) return false;
            @memmove(self.name[1..][0..n], self.name[0..n]);
            self.name[0] = '@';
        }
        var found = false;
        _ = EnumFontFamiliesExW(dc, self, if (vertical) verticalFound else familyFound, &found, 0);
        return found;
    }

    fn verticalFound(font: *const LogFont, metrics: *const anyopaque, kind: u32, ctx: *anyopaque) callconv(.winapi) i32 {
        if (font.name[0] != '@') return 1;
        return familyFound(font, metrics, kind, ctx);
    }

    fn familyFound(_: *const LogFont, _: *const anyopaque, _: u32, ctx: *anyopaque) callconv(.winapi) i32 {
        const found: *bool = @ptrCast(ctx);
        found.* = true;
        return 0;
    }
};

pub fn families(catalog: *@import("font_info.zig")) !void {
    const dc = CreateCompatibleDC(null) orelse return;
    defer _ = DeleteDC(dc);
    const Enumeration = struct {
        names: *@import("font_info.zig"),
        failed: bool = false,

        fn collect(font: *const LogFont, _: *const anyopaque, _: u32, ctx: *anyopaque) callconv(.winapi) i32 {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            var buf: [32 * 3]u8 = undefined;
            const len = std.unicode.utf16LeToUtf8(&buf, std.mem.sliceTo(&font.name, 0)) catch return 1;
            self.names.add(buf[0..len]) catch {
                self.failed = true;
                return 0;
            };
            return 1;
        }
    };
    var state = Enumeration{ .names = catalog };
    var query = std.mem.zeroes(LogFont);
    query.charset = 1; // DEFAULT_CHARSET with an empty family lists every family.
    _ = EnumFontFamiliesExW(dc, &query, Enumeration.collect, &state, 0);
    if (state.failed) return error.OutOfMemory;
}

const Size = extern struct { width: i32, height: i32 };
const BitmapInfoHeader = extern struct {
    size: u32 = @sizeOf(BitmapInfoHeader),
    width: i32,
    height: i32,
    planes: u16 = 1,
    bits: u16 = 32,
    compression: u32 = 0, // BI_RGB
    image_size: u32 = 0,
    x_resolution: i32 = 0,
    y_resolution: i32 = 0,
    used_colors: u32 = 0,
    important_colors: u32 = 0,
};

extern "gdi32" fn CreateCompatibleDC(?win.HDC) callconv(.winapi) ?win.HDC;
extern "gdi32" fn DeleteDC(win.HDC) callconv(.winapi) i32;
extern "gdi32" fn CreateDIBSection(win.HDC, *const BitmapInfoHeader, u32, *[*]u32, ?win.HANDLE, u32) callconv(.winapi) ?win.HANDLE;
extern "gdi32" fn SelectObject(win.HDC, win.HANDLE) callconv(.winapi) ?win.HANDLE;
extern "gdi32" fn DeleteObject(win.HANDLE) callconv(.winapi) i32;
extern "gdi32" fn CreateFontIndirectW(*const LogFont) callconv(.winapi) ?win.HANDLE;
extern "gdi32" fn EnumFontFamiliesExW(win.HDC, *LogFont, *const @TypeOf(LogFont.familyFound), *anyopaque, u32) callconv(.winapi) i32;
extern "gdi32" fn GetTextFaceW(win.HDC, i32, [*]u16) callconv(.winapi) i32;
extern "gdi32" fn SetTextColor(win.HDC, u32) callconv(.winapi) u32;
extern "gdi32" fn SetBkMode(win.HDC, i32) callconv(.winapi) i32;
extern "gdi32" fn GetTextExtentPoint32W(win.HDC, [*]const u16, i32, *Size) callconv(.winapi) i32;
extern "gdi32" fn TextOutW(win.HDC, i32, i32, [*]const u16, i32) callconv(.winapi) i32;
extern "gdi32" fn GdiFlush() callconv(.winapi) i32;

test "GDI keeps the last glyph after a supplementary character in both advance and mask" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var face = try Face.init(allocator, .{ .name = "Arial", .height = 32 });
    defer face.deinit();
    const prefix = "日\u{20000}     ";
    const start = try face.measure(prefix);
    try std.testing.expect(try face.measure(prefix ++ "W") > start);
    const mask = try face.paint(allocator, prefix ++ "W");
    defer allocator.free(mask.pixels);
    var last_glyph = false;
    for (mask.pixels, 0..) |coverage, i| {
        const x = mask.x + @as(i32, @intCast(i % mask.stride));
        if (coverage > 0 and x >= start) last_glyph = true;
    }
    try std.testing.expect(last_glyph);
    try std.testing.expectEqual(0, try face.measure(""));
    try std.testing.expectError(error.InvalidUtf8, face.measure("\xf0\x90"));
}

test "GDI respects pixel size and draws decorations but not an opaque space background" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const allocator = std.testing.allocator;
    var plain = try Face.init(allocator, .{ .name = "Arial", .height = 16 });
    defer plain.deinit();
    var styled = try Face.init(allocator, .{ .name = "Missing Family, Arial", .height = 48, .bold = true, .italic = true, .underline = true, .strike = true });
    defer styled.deinit();
    try std.testing.expect(styled.line_height > plain.line_height);
    try std.testing.expect(try styled.measure("WWW") > try plain.measure("WWW"));
    const ink = try plain.paint(allocator, "W");
    defer allocator.free(ink.pixels);
    try std.testing.expect(std.mem.max(u8, ink.pixels) > 0);
    const blank = try plain.paint(allocator, " ");
    defer allocator.free(blank.pixels);
    try std.testing.expect(std.mem.allEqual(u8, blank.pixels, 0));
    const decorated = try styled.paint(allocator, "   ");
    defer allocator.free(decorated.pixels);
    try std.testing.expect(std.mem.max(u8, decorated.pixels) > 0);
    try std.testing.expect(std.mem.min(u8, decorated.pixels) == 0);
    const too_wide: [4096]u8 = @splat('W');
    try std.testing.expectError(error.TextMaskTooLarge, styled.paint(allocator, &too_wide));
}

fn inkBounds(face: *Face, glyph: Bytes) !m.Rect {
    const mask = try face.paint(std.testing.allocator, glyph);
    defer std.testing.allocator.free(mask.pixels);
    var bounds = m.Rect{ .left = 32768, .top = 32768, .right = -32768, .bottom = -32768 };
    for (mask.pixels, 0..) |alpha, i| {
        if (alpha < 64) continue;
        const x = mask.x + @as(i32, @intCast(i % mask.stride));
        const y = mask.y + @as(i32, @intCast(i / mask.stride));
        bounds.left = @min(bounds.left, x);
        bounds.top = @min(bounds.top, y);
        bounds.right = @max(bounds.right, x + 1);
        bounds.bottom = @max(bounds.bottom, y + 1);
    }
    try std.testing.expect(bounds.width() > 0 and bounds.height() > 0);
    return bounds;
}

test "GDI vertical western fallback turns narrow Latin ink and centers it in the measured cell" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    var face = try Face.init(std.testing.allocator, .{ .name = "Arial", .height = 48, .vertical = true });
    defer face.deinit();
    const width: i32 = @intCast(try face.measure("|"));
    const height: i32 = @intCast(face.line_height);
    try std.testing.expectEqual(48, width);
    try std.testing.expectEqual(48, height);
    const bar = try inkBounds(&face, "|");
    try std.testing.expect(bar.width() > 3 * bar.height());
    try std.testing.expect(@abs(bar.left + bar.right - width) < 16);
    try std.testing.expect(@abs(bar.top + bar.bottom - height) < 8);
    try std.testing.expect(bar.left >= 0 and bar.right <= width);
    try std.testing.expectEqual(0, try face.measure(""));
    try std.testing.expectError(error.InvalidUtf8, face.measure("\xf0\x90"));
}

test "GDI vertical Gothic keeps kanji upright and uses Japanese punctuation forms" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    // The Japanese supplemental fonts are optional on non-Japanese Windows.
    const dc = CreateCompatibleDC(null) orelse return error.DeviceContextFailed;
    defer _ = DeleteDC(dc);
    var query = std.mem.zeroes(LogFont);
    query.charset = 1;
    var available = false;
    for ([_]Bytes{ "@MS Gothic", "@ＭＳ ゴシック", "@Yu Gothic", "@Meiryo" }) |name| {
        query.name[try std.unicode.utf8ToUtf16Le(&query.name, name)] = 0;
        _ = EnumFontFamiliesExW(dc, &query, LogFont.familyFound, &available, 0);
        if (available) break;
    }
    if (!available) return error.SkipZigTest;

    for ([_]Bytes{ "Missing Face, MS Gothic", "Arial", "@MS Gothic" }) |family| {
        var face = try Face.init(std.testing.allocator, .{ .name = family, .height = 48, .vertical = true });
        defer face.deinit();
        var actual: [32]u16 = undefined;
        try std.testing.expect(GetTextFaceW(face.dc, actual.len, &actual) > 0 and actual[0] == '@');
        const one = try inkBounds(&face, "一");
        const prolong = try inkBounds(&face, "ー");
        const stop = try inkBounds(&face, "。");
        try std.testing.expect(one.width() > 3 * one.height());
        try std.testing.expect(prolong.height() > 3 * prolong.width());
        try std.testing.expect(stop.left + stop.right > try face.measure("。"));
        try std.testing.expect(stop.top + stop.bottom < face.line_height);
    }
}
