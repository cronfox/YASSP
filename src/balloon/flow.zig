//! Layout of literal text and labels in Balloon bitmap coordinates.
const std = @import("std");
const m = @import("model.zig");
const t = @import("../live_types.zig");
const Allocator = std.mem.Allocator;
const Bytes = m.Bytes;

/// The caller owns all text and clips painting to the valid rectangle (or
/// communicate box). Bounds retain the pen position, even for partial glyphs.
/// `indent` reserves inline marker pixels on logical line zero only.
pub fn layout(arena: Allocator, geo: m.Geometry, opt: m.Options, face: anytype, indent: u32) !m.Page {
    if (face.line_height == 0 or face.line_height > 1 << 20) return error.InvalidFontMetrics;
    var min_step = face.line_height;
    var previous: usize = 0;
    for (opt.spans) |span| {
        if (span.start < previous or span.start >= span.end or span.end > opt.text.len or
            opt.text[span.start] & 0xc0 == 0x80 or (span.end < opt.text.len and opt.text[span.end] & 0xc0 == 0x80) or
            (span.label != null and span.label.? >= opt.labels.len)) return error.InvalidSpan;
        if (span.style.height) |height| {
            if (height == 0 or height > 512) return error.InvalidFontHeight;
            min_step = @min(min_step, @as(u32, height) + 2);
        }
        previous = span.end;
    }
    const vertical = geo.vertical and !opt.input;
    const clip = if (opt.input) geo.box else geo.valid;
    const origin: m.Point = if (opt.input) .{ .x = clip.left, .y = clip.top } else geo.origin;
    const wrap = if (opt.input) clip.right else geo.wrap;
    const available = if (vertical) origin.x - clip.left else clip.bottom - origin.y;
    const start = if (vertical) origin.y else origin.x;
    const limit = wrap - start;
    const edge = if (vertical) clip.bottom else clip.right;
    const remaining = @as(u32, @intCast(@max(0, @min(wrap, edge) - start))) -| indent;
    var window: Window = .{
        .arena = arena,
        .scroll = opt.scroll,
        // Use complete lines when possible, but allow clipping a single
        // oversized line in a small nonempty viewport.
        .capacity = if (clip.width() == 0 or clip.height() == 0 or available <= 0) 0 else @max(1, @as(u32, @intCast(available)) / min_step),
        .vertical = vertical,
        .extent = @intCast(@max(0, limit)),
        .first_extent = if (indent == 0) null else remaining,
        .spans = opt.spans,
    };
    if (opt.text.len > 0) try window.add(face, opt.text, null);
    if (opt.spans.len == 0) {
        for (opt.labels, 0..) |label, i| try window.add(face, label.text, @intCast(i));
    }

    if (window.lines.items.len == 0) return .{ .lines = window.total };
    // Capacity is an upper bound when heights vary. Fill forward from the
    // requested row, then backfill only when we reached the end of the text.
    var first = @min(opt.scroll, window.total - 1);
    var visible: u32 = 1;
    var room = @as(u32, @intCast(available)) -| window.lineAt(first).step;
    while (first + visible < window.total and visible < window.capacity) : (visible += 1) {
        const step = window.lineAt(first + visible).step;
        if (step > room) break;
        room -= step;
    }
    while (first + visible == window.total and first > 0 and visible < window.capacity) {
        const step = window.lineAt(first - 1).step;
        if (step > room) break;
        room -= step;
        first -= 1;
        visible += 1;
    }
    var runs: std.ArrayList(m.Run) = .empty;
    var offset: i32 = 0;
    for (0..visible) |i| {
        const line = window.lineAt(first + i);
        const size: i32 = @intCast(line.step);
        defer offset += size;
        const inset: i32 = if (first + i == 0) @intCast(indent) else 0;
        var pen = start + inset;
        var cursor = line.start;
        const end = cursor.offset + line.text.len;
        while (cursor.offset < end) {
            const part = cursor.next(opt.spans, end, face.line_height);
            const text = line.text[cursor.offset - line.start.offset .. part.end - line.start.offset];
            cursor.offset = part.end;
            const style = try selectFace(face, part.span);
            const step: i32 = @intCast(part.step);
            const label = if (part.span) |id| opt.spans[id].label else line.label;
            if (!vertical) {
                const width = line.width orelse try style.measure(text);
                try appendRun(arena, &runs, clip, text, label, part.span, pen, origin.y + offset + size - step, step, width, false);
                pen += @intCast(width);
            } else {
                const left = origin.x - offset - @divTrunc(size + step, 2);
                var it = std.unicode.Utf8View.initUnchecked(text).iterator();
                while (it.nextCodepointSlice()) |glyph| : (pen += step) {
                    if (pen >= clip.bottom) break;
                    if (pen + step <= clip.top) continue;
                    try appendRun(arena, &runs, clip, glyph, label, part.span, left, pen, step, try style.measure(glyph), true);
                }
            }
            if (pen >= edge) break;
        }
    }
    return .{ .runs = runs.items, .first = first, .lines = window.total, .visible = visible };
}

// Absolute byte offsets survive soft breaks, CRLF, skipped spaces, and the
// rolling page. Unmarked gaps inherit the body font and are not clickable.
const Cursor = struct {
    offset: usize = 0,
    index: usize = 0,

    const Part = struct { end: usize, step: u32, span: ?u32 = null };

    fn next(self: *Cursor, spans: []const t.Span, end: usize, step: u32) Part {
        while (self.index < spans.len) : (self.index += 1) {
            const span = spans[self.index];
            if (self.offset >= span.end) continue;
            if (self.offset < span.start) return .{ .end = @min(end, span.start), .step = step };
            return .{
                .end = @min(end, span.end),
                .step = if (span.style.height) |height| @as(u32, height) + 2 else step,
                .span = @intCast(self.index),
            };
        }
        return .{ .end = end, .step = step };
    }
};

// A single-face caller can still lay out labeled text. Native body metrics
// select the same shaped face here as the painter will use for this run.
fn selectFace(face: anytype, span: ?u32) !@TypeOf(face) {
    const T = switch (@typeInfo(@TypeOf(face))) {
        .pointer => |p| p.child,
        else => @TypeOf(face),
    };
    if (@hasDecl(T, "forSpan")) return face.forSpan(span);
    return face;
}

const Line = struct {
    text: Bytes,
    label: ?u32,
    start: Cursor = .{},
    step: u32,
    width: ?u32 = null,
};

fn appendRun(arena: Allocator, runs: *std.ArrayList(m.Run), clip: m.Rect, text: Bytes, label: ?u32, span: ?u32, x: i32, y: i32, step: i32, width: u32, vertical: bool) !void {
    if (width > 1 << 20) return error.InvalidFontMetrics;
    const w: i32 = @intCast(width);
    const left = if (vertical) x + @divFloor(step - w, 2) else x;
    if (w == 0 or left >= clip.right or left + w <= clip.left or y >= clip.bottom or y + step <= clip.top) return;
    try runs.append(arena, .{
        .text = text,
        .label = label,
        .span = span,
        .bounds = .{ .left = left, .right = left + w, .top = y, .bottom = y + step },
    });
}

// Keep a rolling page until the requested scroll position. This also gives
// us the last page when the request is past EOF, without a second layout.
const Window = struct {
    arena: Allocator,
    scroll: u32,
    capacity: u32,
    vertical: bool,
    extent: u32,
    first_extent: ?u32,
    spans: []const t.Span,
    lines: std.ArrayList(Line) = .empty,
    total: u32 = 0,

    fn lineAt(self: *const Window, index: usize) Line {
        return self.lines.items[index % self.lines.items.len];
    }

    fn push(self: *Window, line: Line) !void {
        if (self.total < self.capacity) {
            try self.lines.append(self.arena, line);
        } else if (self.capacity > 0 and self.total - self.capacity < self.scroll) {
            self.lines.items[self.total % self.capacity] = line;
        }
        self.total += 1;
    }

    // Shape complete pieces until the first overflow. Break words across
    // style boundaries only after fitting, just as for unmarked paragraphs.
    fn fitLine(self: *const Window, face: anytype, text: Bytes, start: Cursor, end: usize, limit: u32, marked: bool) !Fit {
        var cursor = start;
        var remaining = limit;
        var width: ?u32 = null;
        while (cursor.offset < end) {
            const part = cursor.next(self.spans, end, face.line_height);
            const piece = text[cursor.offset..part.end];
            const fit = if (self.vertical)
                columnFit(piece, part.step, remaining)
            else
                try (Span{ .text = piece }).fitWidth(try selectFace(face, part.span), remaining, .wrap);
            const advance = fit.width.?;
            // Oversized first glyphs advance only on a fresh, unmarked line.
            if (advance > remaining and (marked or cursor.offset != start.offset)) break;
            width = if (cursor.offset == start.offset) advance else null;
            cursor.offset += fit.end;
            if (cursor.offset != part.end or advance >= remaining) break;
            remaining -= advance;
        }
        return .{ .end = cursor.offset - start.offset, .width = width };
    }

    fn add(self: *Window, face: anytype, text: Bytes, label: ?u32) !void {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        var cursor: Cursor = .{};
        const blank = Line{ .text = "", .label = label, .step = face.line_height };
        while (true) {
            const end = std.mem.findAnyPos(u8, text, cursor.offset, "\r\n") orelse text.len;
            if (cursor.offset == end) try self.push(blank);
            while (cursor.offset < end) {
                const marked = self.total == 0 and self.first_extent != null;
                const limit = if (marked) self.first_extent.? else self.extent;
                const fit = try self.fitLine(face, text, cursor, end, limit, marked);
                if (fit.end == 0) {
                    try self.push(blank);
                    continue;
                }
                const start = cursor;
                const br = wordBreak(text[start.offset..end], fit.end);
                const last = start.offset + br.end;
                var step: u32 = 0;
                while (cursor.offset < last) {
                    const part = cursor.next(self.spans, last, face.line_height);
                    step = @max(step, part.step);
                    cursor.offset = part.end;
                }
                try self.push(.{
                    .text = text[start.offset..last],
                    .start = start,
                    .label = label,
                    .step = step,
                    .width = if (br.end == fit.end) fit.width else null,
                });
                cursor.offset = start.offset + br.next;
            }
            if (end == text.len) break;
            const crlf = text[end] == '\r' and end + 1 < text.len and text[end + 1] == '\n';
            cursor.offset = end + 1 + @as(usize, @intFromBool(crlf));
        }
    }
};

const Fit = struct { end: usize, width: ?u32 = null };

fn columnFit(text: Bytes, step: u32, limit: u32) Fit {
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    var advance: u32 = 0;
    for (0..@max(1, limit / step)) |_| {
        _ = it.nextCodepointSlice() orelse break;
        advance += step;
    }
    return .{ .end = it.i, .width = advance };
}

/// Keep the visible part of a left- or right-aligned caption, including a
/// partially clipped scalar at the far edge. Never reverse a shaped suffix.
pub fn fitSpan(face: anytype, text: Bytes, limit: u32, from_end: bool) !Bytes {
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    if (limit == 0 or text.len == 0) return text[0..0];
    const span: Span = .{ .text = text, .from_end = from_end };
    const fit = try span.fitWidth(face, limit, .cover);
    return span.slice(fit.end);
}

const Span = struct {
    text: Bytes,
    from_end: bool = false,

    fn slice(self: Span, count: usize) Bytes {
        return if (self.from_end) self.text[self.text.len - count ..] else self.text[0..count];
    }

    fn boundary(self: Span, count: usize) usize {
        var n = count;
        while (n < self.text.len) : (n += 1) {
            const index = if (self.from_end) self.text.len - n else n;
            if (self.text[index] & 0xc0 != 0x80) break;
        }
        return n;
    }

    // A native shaping limit is an upper bound, not a failure of the
    // shorter candidate. A single scalar cannot be shortened any further.
    fn probe(self: Span, face: anytype, count: usize, first: usize) !?u32 {
        return face.measure(self.slice(count)) catch |err| {
            if (count > first and @as(anyerror, err) == error.MaskTooLarge) return null;
            return err;
        };
    }

    // Probe shaped spans, not individual advances (kerning matters). Grow
    // exponentially before bisecting so a narrow view of a long paragraph never
    // measures every remaining suffix. An oversized first scalar still advances.
    fn fitWidth(self: Span, face: anytype, limit: u32, mode: enum { wrap, cover }) !Fit {
        var fit: Fit = .{ .end = 0 };
        const first = self.boundary(1);
        var end = self.boundary(@min(8, self.text.len));
        var upper: ?u32 = null;
        while (try self.probe(face, end, first)) |width| {
            if (width > limit) {
                if (end == first) return .{ .end = end, .width = width };
                upper = width;
                break;
            }
            fit = .{ .end = end, .width = width };
            if (end == self.text.len) return fit;
            end = self.boundary(@min(end * 2, self.text.len));
        }
        while (self.boundary(fit.end + 1) < end) {
            var mid = self.boundary(fit.end + (end - fit.end) / 2);
            if (mid == end) mid = self.boundary(fit.end + 1);
            const width = try self.probe(face, mid, first);
            if (width != null and (width.? <= limit or mid == first)) {
                fit = .{ .end = mid, .width = width };
            } else {
                end = mid;
                upper = width;
            }
        }
        // Only include a caption's partial edge glyph if the backend can
        // actually shape the span that contains it.
        if (mode == .cover and upper != null and fit.width.? < limit)
            return .{ .end = end, .width = upper };
        return fit;
    }
};

const Break = struct { end: usize, next: usize };

fn wordBreak(text: Bytes, fit: usize) Break {
    const hard: Break = .{ .end = fit, .next = fit };
    if (fit == text.len) return hard;
    var at = fit;
    while (at > 0) {
        if (text[at] == ' ' or text[at] == '\t') {
            const end = std.mem.trimEnd(u8, text[0..at], " \t").len;
            if (end == 0) return hard;
            const next = text.len - std.mem.trimStart(u8, text[at..], " \t").len;
            return .{ .end = end, .next = next };
        }
        var prev = at - 1;
        while (text[prev] & 0xc0 == 0x80) prev -= 1;
        if (text[prev] == '-' or isCjk(text[prev..at]) or
            (at == fit and text[prev] != ' ' and text[prev] != '\t' and isCjk(text[at..])))
            return .{ .end = at, .next = at };
        at = prev;
    }
    return hard;
}

// Let kana, Han and Hangul share a line with space-separated words without
// forcing a break all the way back at the last space.
fn isCjk(text: Bytes) bool {
    if (text[0] < 0xe0) return false;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    return switch (it.nextCodepoint().?) {
        0x3040...0x30ff, 0x3400...0x9fff, 0xac00...0xd7af, 0xf900...0xfaff, 0xff66...0xff9f, 0x20000...0x323af => true,
        else => false,
    };
}

const TestFace = struct {
    line_height: u32 = 10,
    measured_bytes: usize = 0,

    fn measure(self: *TestFace, text: Bytes) !u32 {
        self.measured_bytes += text.len;
        var it = (try std.unicode.Utf8View.init(text)).iterator();
        var width: u32 = 0;
        var previous: u21 = 0;
        while (it.nextCodepoint()) |c| {
            width += switch (c) {
                '\r', '\n' => return error.UnexpectedLineBreak,
                ' ', '\t' => @as(u32, 2),
                'V' => if (previous == 'A') @as(u32, 3) else 4,
                128...0x10ffff => 10,
                else => 4,
            };
            previous = c;
        }
        return width;
    }
};

fn testGeometry() m.Geometry {
    var geo = std.mem.zeroes(m.Geometry);
    geo.origin = .{ .x = 3, .y = 5 };
    geo.valid = .{ .left = 3, .top = 5, .right = 43, .bottom = 65 };
    geo.wrap = 21;
    return geo;
}

test "shaped line widths, soft word breaks and multiline label identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    const page = try layout(arena.allocator(), testGeometry(), .{
        .text = "AV  blue",
        .labels = &.{ .{ .text = "あいう" }, .{ .text = "OK", .kind = .anchor } },
    }, &face, 0);
    try std.testing.expectEqual(6, page.lines);
    try std.testing.expectEqual(6, page.runs.len);
    try std.testing.expectEqualStrings("AV", page.runs[0].text);
    try std.testing.expectEqual(m.Rect{ .left = 3, .top = 5, .right = 10, .bottom = 15 }, page.runs[0].bounds);
    try std.testing.expectEqualStrings("blue", page.runs[1].text);
    try std.testing.expectEqual(null, page.runs[1].label);
    try std.testing.expectEqualStrings("う", page.runs[4].text);
    try std.testing.expectEqual(@as(?u32, 0), page.runs[4].label);
    try std.testing.expectEqual(@as(?u32, 1), page.runs[5].label);
}

test "inline links occupy their UTF-8 substring, not another line after the body" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    const page = try layout(arena.allocator(), testGeometry(), .{
        .text = "A𠮷BあいZ",
        .spans = &.{ .{ .start = 1, .end = 5, .label = 1 }, .{ .start = 6, .end = 12, .label = 0 } },
        .labels = &.{ .{ .text = "あい" }, .{ .text = "𠮷", .kind = .anchor } },
    }, &face, 0);
    try std.testing.expectEqual(3, page.lines);
    try std.testing.expectEqual(6, page.runs.len);
    for (page.runs, [_]?u32{ null, 1, null, 0, 0, null }, [_]Bytes{ "A", "𠮷", "B", "あ", "い", "Z" }) |run, label, text| {
        try std.testing.expectEqualStrings(text, run.text);
        try std.testing.expectEqual(label, run.label);
    }
    try std.testing.expectEqual(m.Rect{ .left = 7, .top = 5, .right = 17, .bottom = 15 }, page.runs[1].bounds);
    try std.testing.expectEqual(m.Rect{ .left = 3, .top = 25, .right = 13, .bottom = 35 }, page.runs[4].bounds);
    try std.testing.expectEqual(13, page.runs[5].bounds.left);
}

test "inline style changes preserve link identity and scroll by actual line heights" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.valid.bottom = 35;
    const opt: m.Options = .{
        .text = "A\r\nB字\nC",
        .spans = &.{
            .{ .start = 0, .end = 4, .label = 0 },
            .{ .start = 4, .end = 7, .label = 0, .style = .{ .height = 18 } },
        },
        .labels = &.{.{ .text = "A\r\nB字" }},
        .scroll = std.math.maxInt(u32),
    };
    const page = try layout(arena.allocator(), geo, opt, &face, 0);
    try std.testing.expectEqual(3, page.lines);
    try std.testing.expectEqual(1, page.first);
    try std.testing.expectEqual(2, page.visible);
    try std.testing.expectEqual(3, page.runs.len);
    try std.testing.expectEqual(@as(?u32, 0), page.runs[0].label);
    try std.testing.expectEqual(@as(?u32, 0), page.runs[1].label);
    try std.testing.expectEqual(m.Rect{ .left = 7, .top = 5, .right = 17, .bottom = 25 }, page.runs[1].bounds);
    try std.testing.expectEqual(null, page.runs[2].label);
    try std.testing.expectEqual(25, page.runs[2].bounds.top);
}

test "inline vertical links keep their indices through marker, wrap, and scroll" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.vertical = true;
    geo.origin.x = 23;
    geo.wrap = 25;
    const page = try layout(arena.allocator(), geo, .{
        .text = "A甲乙丙Z",
        .spans = &.{.{ .start = 1, .end = 10, .label = 0 }},
        .labels = &.{.{ .text = "甲乙丙" }},
        .scroll = 1,
    }, &face, 6);
    try std.testing.expectEqual(3, page.lines);
    try std.testing.expectEqual(4, page.runs.len);
    for (page.runs, [_]?u32{ 0, 0, 0, null }, [_]Bytes{ "甲", "乙", "丙", "Z" }) |run, label, text| {
        try std.testing.expectEqualStrings(text, run.text);
        try std.testing.expectEqual(label, run.label);
    }
    try std.testing.expectEqual(m.Rect{ .left = 13, .top = 5, .right = 23, .bottom = 15 }, page.runs[0].bounds);
    try std.testing.expectEqual(3, page.runs[2].bounds.left);
}

test "inline spans cannot split a scalar, overlap, or index a missing label" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    for ([_]m.Options{
        .{ .text = "あ", .spans = &.{.{ .start = 1, .end = 3 }} },
        .{ .text = "abc", .spans = &.{ .{ .start = 0, .end = 2 }, .{ .start = 1, .end = 3 } } },
        .{ .text = "abc", .spans = &.{.{ .start = 0, .end = 4 }} },
        .{ .text = "abc", .spans = &.{.{ .start = 0, .end = 1, .label = 0 }} },
    }) |opt| try std.testing.expectError(error.InvalidSpan, layout(arena.allocator(), testGeometry(), opt, &face, 0));
}

test "mixed hard line breaks preserve blank lines and clamp scrolling to the last page" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.valid.bottom = 25;
    const text = "A\r\n\rB\nC\n";
    const mid = try layout(arena.allocator(), geo, .{ .text = text, .scroll = 1 }, &face, 0);
    try std.testing.expectEqual(5, mid.lines);
    try std.testing.expectEqual(1, mid.first);
    try std.testing.expectEqual(2, mid.visible);
    try std.testing.expectEqual(1, mid.runs.len);
    try std.testing.expectEqualStrings("B", mid.runs[0].text);
    try std.testing.expectEqual(15, mid.runs[0].bounds.top);
    const end = try layout(arena.allocator(), geo, .{ .text = text, .scroll = std.math.maxInt(u32) }, &face, 0);
    try std.testing.expectEqual(3, end.first);
    try std.testing.expectEqual(1, end.runs.len);
    try std.testing.expectEqualStrings("C", end.runs[0].text);
    try std.testing.expectEqual(5, end.runs[0].bounds.top);
}

test "vertical text scrolls by right-to-left column and centers each upright glyph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.vertical = true;
    geo.origin.x = 23;
    geo.wrap = 25;
    const page = try layout(arena.allocator(), geo, .{ .text = "あい字A\n𠮷", .scroll = 1 }, &face, 0);
    try std.testing.expectEqual(3, page.lines);
    try std.testing.expectEqual(2, page.visible);
    try std.testing.expectEqual(3, page.runs.len);
    try std.testing.expectEqualStrings("字", page.runs[0].text);
    try std.testing.expectEqual(m.Rect{ .left = 13, .top = 5, .right = 23, .bottom = 15 }, page.runs[0].bounds);
    try std.testing.expectEqual(m.Rect{ .left = 16, .top = 15, .right = 20, .bottom = 25 }, page.runs[1].bounds);
    try std.testing.expectEqualStrings("𠮷", page.runs[2].text);
    try std.testing.expectEqual(3, page.runs[2].bounds.left);
}

test "input uses the horizontal box; partial runs keep the original paint origin" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.vertical = true;
    geo.box = .{ .left = -2, .top = 1, .right = 5, .bottom = 9 };
    const page = try layout(arena.allocator(), geo, .{ .input = true, .text = "AV字" }, &face, 0);
    try std.testing.expectEqual(2, page.lines);
    try std.testing.expectEqual(1, page.runs.len);
    try std.testing.expectEqualStrings("AV", page.runs[0].text);
    try std.testing.expectEqual(m.Rect{ .left = -2, .top = 1, .right = 5, .bottom = 11 }, page.runs[0].bounds);
    geo.vertical = false;
    geo.origin.x = -2;
    geo.wrap = -3;
    const clipped = try layout(arena.allocator(), geo, .{ .text = "A字" }, &face, 0);
    try std.testing.expectEqual(2, clipped.lines);
    try std.testing.expectEqual(1, clipped.runs.len);
    try std.testing.expectEqual(m.Rect{ .left = -2, .top = 15, .right = 8, .bottom = 25 }, clipped.runs[0].bounds);
}

test "empty body, empty view and malformed text do not produce bogus runs" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    const empty = try layout(arena.allocator(), geo, .{}, &face, 0);
    try std.testing.expectEqual(0, empty.lines);
    const label = try layout(arena.allocator(), geo, .{ .labels = &.{.{ .text = "go" }} }, &face, 0);
    try std.testing.expectEqual(5, label.runs[0].bounds.top);
    try std.testing.expectError(error.InvalidUtf8, layout(arena.allocator(), geo, .{ .labels = &.{.{ .text = "\xc0" }} }, &face, 0));
    geo.valid.bottom = geo.valid.top;
    const hidden = try layout(arena.allocator(), geo, .{ .text = "word\ntext" }, &face, 0);
    try std.testing.expectEqual(2, hidden.lines);
    try std.testing.expectEqual(0, hidden.visible);
    try std.testing.expectEqual(0, hidden.runs.len);
    face.line_height = 0;
    try std.testing.expectError(error.InvalidFontMetrics, layout(arena.allocator(), geo, .{ .text = "A" }, &face, 0));
}

test "Japanese after a space fills the available line without breaking the following Latin word" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.wrap = 29;
    const page = try layout(arena.allocator(), geo, .{ .text = "OK あいabcd" }, &face, 0);
    try std.testing.expectEqual(2, page.lines);
    try std.testing.expectEqualStrings("OK あ", page.runs[0].text);
    try std.testing.expectEqualStrings("いabcd", page.runs[1].text);
}

test "invalid native widths cannot overflow run coordinates" {
    var face = struct {
        line_height: u32 = 10,

        fn measure(_: *@This(), _: Bytes) !u32 {
            return std.math.maxInt(u32);
        }
    }{};
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectError(error.InvalidFontMetrics, layout(arena.allocator(), testGeometry(), .{ .text = "A" }, &face, 0));
}

test "inline marker shortens only logical line zero, never the next page" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.valid.bottom = 25;
    const text = "abcdefghi";
    const top = try layout(arena.allocator(), geo, .{ .text = text }, &face, 8);
    try std.testing.expectEqual(3, top.lines);
    try std.testing.expectEqualStrings("ab", top.runs[0].text);
    try std.testing.expectEqual(11, top.runs[0].bounds.left);
    try std.testing.expectEqualStrings("cdef", top.runs[1].text);
    try std.testing.expectEqual(3, top.runs[1].bounds.left);

    const next = try layout(arena.allocator(), geo, .{ .text = text, .scroll = 1 }, &face, 8);
    try std.testing.expectEqual(1, next.first);
    try std.testing.expectEqualStrings("cdef", next.runs[0].text);
    try std.testing.expectEqual(3, next.runs[0].bounds.left);
    try std.testing.expectEqualStrings("ghi", next.runs[1].text);
}

test "marker alone uses one row without losing the first glyph or doubling a leading newline" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    const blank = try layout(arena.allocator(), geo, .{ .text = "\r\nAB" }, &face, 100);
    try std.testing.expectEqual(2, blank.lines);
    try std.testing.expectEqual(15, blank.runs[0].bounds.top);
    try std.testing.expectEqual(3, blank.runs[0].bounds.left);

    geo.valid.bottom = 15;
    const narrow = try layout(arena.allocator(), geo, .{ .text = "字ab" }, &face, 10);
    try std.testing.expectEqual(2, narrow.lines);
    try std.testing.expectEqual(0, narrow.runs.len);
    const next = try layout(arena.allocator(), geo, .{ .text = "字ab", .scroll = 1 }, &face, 100);
    try std.testing.expectEqual(1, next.first);
    try std.testing.expectEqualStrings("字ab", next.runs[0].text);
    try std.testing.expectEqual(3, next.runs[0].bounds.left);
}

test "vertical marker offsets only the first column and does not eat labels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.vertical = true;
    geo.origin.x = 23;
    geo.wrap = 25;
    const options: m.Options = .{ .labels = &.{.{ .text = "甲乙丙" }} };
    const page = try layout(arena.allocator(), geo, options, &face, 6);
    try std.testing.expectEqual(2, page.lines);
    try std.testing.expectEqual(11, page.runs[0].bounds.top);
    try std.testing.expectEqual(3, page.runs[1].bounds.left);
    try std.testing.expectEqual(5, page.runs[1].bounds.top);
    try std.testing.expectEqual(15, page.runs[2].bounds.top);

    const full = try layout(arena.allocator(), geo, options, &face, 11);
    try std.testing.expectEqual(3, full.lines);
    try std.testing.expectEqual(2, full.runs.len);
    try std.testing.expectEqualStrings("甲", full.runs[0].text);
    try std.testing.expectEqual(@as(?u32, 0), full.runs[0].label);
    try std.testing.expectEqual(3, full.runs[0].bounds.left);
}

test "bounded caption spans include partial edge glyphs without splitting UTF-8" {
    var face: TestFace = .{};
    const text = "𠮷aAVあ";
    try std.testing.expectEqualStrings("𠮷a", try fitSpan(&face, text, 11, false));
    try std.testing.expectEqualStrings("Vあ", try fitSpan(&face, text, 11, true));
    try std.testing.expectEqualStrings("AVあ", try fitSpan(&face, text, 17, true));
    try std.testing.expectEqualStrings("あ", try fitSpan(&face, text, 1, true));
    try std.testing.expectEqualStrings("", try fitSpan(&face, text, 0, false));
    try std.testing.expectEqualStrings(text, try fitSpan(&face, text, 100, true));
    try std.testing.expectError(error.InvalidUtf8, fitSpan(&face, "\x80", 8, true));

    const long: [4096]u8 = @splat('W');
    try std.testing.expectEqualStrings("WWW", try fitSpan(&face, &long, 11, true));
    try std.testing.expect(face.measured_bytes < long.len);
}

test "oversized measurement probes narrow the search without hiding other font errors" {
    var face = struct {
        line_height: u32 = 10,
        cap: u32 = 24,

        fn measure(self: *@This(), text: Bytes) !u32 {
            var it = (try std.unicode.Utf8View.init(text)).iterator();
            var width: u32 = 0;
            while (it.nextCodepoint()) |c| {
                if (c == '!') return error.InvalidText;
                if (c != 0x200b) width += 8;
                if (width > self.cap) return error.MaskTooLarge;
            }
            return width;
        }
    }{};
    // First probe fits; both the next doubled probe and its midpoint overflow.
    const zeros = "\u{200b}\u{200b}\u{200b}";
    const text = zeros ++ "WWWWWWWW";
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var geo = testGeometry();
    geo.wrap = 13;
    const page = try layout(arena.allocator(), geo, .{ .text = text }, &face, 0);
    try std.testing.expectEqual(8, page.lines);
    try std.testing.expectEqualStrings(zeros ++ "W", page.runs[0].text);
    try std.testing.expectEqualStrings(zeros ++ "WW", try fitSpan(&face, text, 10, false));
    try std.testing.expectEqualStrings("WW" ++ zeros, try fitSpan(&face, "WWWWWWWW" ++ zeros, 10, true));
    try std.testing.expectEqualStrings("WWW", try fitSpan(&face, "WWWW", 25, false));
    try std.testing.expectError(error.InvalidText, fitSpan(&face, "!WWW", 10, false));
    face.cap = 4;
    try std.testing.expectError(error.MaskTooLarge, fitSpan(&face, "W", 10, false));
}

test "long paragraphs never measure every remaining suffix" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.valid.bottom = 15;
    var text: [4097]u8 = @splat('a');
    text[4096] = 'Z';
    const page = try layout(arena.allocator(), geo, .{ .text = &text, .scroll = 10000 }, &face, 0);
    try std.testing.expectEqual(1025, page.lines);
    try std.testing.expectEqualStrings("Z", page.runs[0].text);
    try std.testing.expect(face.measured_bytes < text.len * 32);
}
