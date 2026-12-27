//! Offscreen Windows GDI text for Balloon runs.
const std = @import("std");
const m = @import("model.zig");
const Allocator = std.mem.Allocator;
const Bytes = m.Bytes;
const win = std.os.windows;

pub const Face = struct {
    line_height: u32,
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
            .underline = @intFromBool(spec.underline),
            .strike = @intFromBool(spec.strike),
        };
        try desc.chooseFamily(dc, spec);
        const font = CreateFontIndirectW(&desc) orelse return error.FontCreationFailed;
        errdefer _ = DeleteObject(font);
        const old = SelectObject(dc, font) orelse return error.FontSelectionFailed;
        errdefer _ = SelectObject(dc, old);
        if (SetTextColor(dc, 0x00ffffff) == 0xffffffff or SetBkMode(dc, 1) == 0)
            return error.FontSelectionFailed; // white ink, TRANSPARENT background
        const size = try extent(dc, &.{'M'});
        if (size.height <= 0 or size.height > 32768) return error.FontMeasurementFailed;
        return .{ .dc = dc, .font = font, .line_height = @intCast(size.height), .arena = arena };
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

    pub fn measure(self: *Face, utf8: Bytes) !u32 {
        return self.advance(try self.encode(utf8));
    }

    pub fn paint(self: *Face, arena: Allocator, utf8: Bytes) !m.Mask {
        if (utf8.len == 0) return .{ .pixels = &.{}, .width = 0, .height = 0, .stride = 0 };
        const text = try self.encode(utf8);
        const advance_px = try self.advance(text);
        // Advances exclude ink overhangs, notably italic endpoints and marks.
        const pad_x = (self.line_height + 2) / 3;
        const pad_y = (self.line_height + 7) / 8;
        const height = self.line_height + 2 * pad_y;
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
        const pixels = try arena.alloc(u8, width * height);
        for (0..height) |y| {
            const row = self.bits[y * self.stride ..][0..width];
            for (row, pixels[y * width ..][0..width]) |pixel, *alpha| alpha.* = @truncate(pixel);
        }
        return .{
            .pixels = pixels,
            .width = width,
            .height = height,
            .stride = width,
            .x = -@as(i32, @intCast(pad_x)),
            .y = -@as(i32, @intCast(pad_y)),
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

    fn chooseFamily(self: *LogFont, dc: win.HDC, spec: m.Font) !void {
        if (try self.firstFamily(dc, spec.name, spec.files)) return;
        if (spec.fallback) |fallback| if (try self.firstFamily(dc, fallback, null)) return;
        // With no installed match, use the system dialog face and smoothing
        // policy rather than the font mapper's arbitrary substitute.
        const dialog = std.unicode.utf8ToUtf16LeStringLiteral("MS Shell Dlg 2");
        @memcpy(self.name[0..dialog.len], dialog);
        self.name[dialog.len] = 0;
        self.quality = 0; // DEFAULT_QUALITY
    }

    fn firstFamily(self: *LogFont, dc: win.HDC, names: Bytes, local: ?*const @import("font_files.zig")) !bool {
        var candidates = std.mem.splitScalar(u8, names, ',');
        while (candidates.next()) |raw| {
            const family = std.mem.trim(u8, raw, " \t");
            if (family.len == 0 or try std.unicode.calcUtf16LeLen(family) >= self.name.len) continue;
            self.name[try std.unicode.utf8ToUtf16Le(&self.name, family)] = 0;
            // AddFontMemResourceEx faces are private and non-enumerable.
            if (local) |files| for (files.entries[0..files.len]) |entry| {
                if (std.mem.eql(u8, entry.family, family)) return true;
            };
            // CreateFontIndirectW silently substitutes unavailable families.
            var found = false;
            _ = EnumFontFamiliesExW(dc, self, familyFound, &found, 0);
            if (found) return true;
        }
        return false;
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
