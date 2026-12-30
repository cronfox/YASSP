//! Layout of literal text and labels in Balloon bitmap coordinates.
const std = @import("std");
const clusters = @import("clusters.zig");
const m = @import("model.zig");
const t = @import("../live_types.zig");
const Allocator = std.mem.Allocator;
const Bytes = m.Bytes;

// Leading separates rows or columns; it is not part of the inline advance.
const leading = 2;

fn emSize(step: anytype) @TypeOf(step) {
    return @max(1, step -| leading);
}

/// Paint and hit testing share the complete vertical cell, including the
/// right-hand underline outside a narrow, centered glyph's ink bounds.
pub fn labelCell(run: m.Run, vertical: bool) m.Rect {
    var cell = run.bounds;
    if (vertical and run.picture == null) {
        const step = cell.height() + leading;
        if (cell.width() < step) {
            cell.left -= @divFloor(step - cell.width(), 2);
            cell.right = cell.left + step;
        }
    }
    return cell;
}

pub fn lineStep(height: u16) u32 {
    return @as(u32, height) + leading;
}

/// The first page starts at origin. A scrolled page fills the entire
/// cross-axis of the valid rectangle, including the original leading inset.
pub const Viewport = struct {
    full: u32,
    initial: u32,

    pub fn init(clip: m.Rect, origin: m.Point, vertical: bool) Viewport {
        if (clip.width() == 0 or clip.height() == 0) return .{ .full = 0, .initial = 0 };
        const initial = if (vertical) origin.x - clip.left else clip.bottom - origin.y;
        return .{
            .full = @intCast(if (vertical) clip.width() else clip.height()),
            .initial = @intCast(@max(0, initial)),
        };
    }

    pub fn capacity(self: Viewport, step: u32, initial: bool) u32 {
        const room = if (initial) self.initial else self.full;
        // Show a clipped oversized line in a nonempty viewport.
        return if (room == 0) 0 else @max(1, room / step);
    }
};

/// The caller owns all text and clips painting to the valid rectangle (or
/// communicate box). Bounds retain the pen position, even for partial glyphs.
/// `indent` reserves inline marker pixels on logical line zero only.
pub fn layout(arena: Allocator, geo: m.Geometry, opt: m.Options, face: anytype, indent: u32) !m.Page {
    if (face.line_height == 0 or face.line_height > 1 << 20) return error.InvalidFontMetrics;
    var min_step = face.line_height;
    var previous: usize = 0;
    var pieces: usize = 0;
    var rich = false;
    for (opt.spans) |*span| {
        const alignment = span.layout != null and span.layout.? == .alignment;
        if (span.start < previous or span.start > span.end or span.end > opt.text.len or
            (span.start == span.end) != alignment or
            (span.start < opt.text.len and opt.text[span.start] & 0xc0 == 0x80) or (span.end < opt.text.len and opt.text[span.end] & 0xc0 == 0x80) or
            (span.label != null and span.label.? >= opt.labels.len)) return error.InvalidSpan;
        if (span.style.height) |height| {
            if (height == 0 or height > 512) return error.InvalidFontHeight;
        }
        min_step = @min(min_step, span.style.lineStep(face.line_height, opt.disabled_height));
        if (span.compact_choice or span.style.no_wrap or span.style.baseline != .normal) rich = true;
        if (span.layout) |*control| {
            const marker: Bytes = switch (control.*) {
                .alignment => "",
                .newline => "\n",
                .position, .picture => "\u{fffc}",
            };
            if (!std.mem.eql(u8, opt.text[span.start..span.end], marker)) return error.InvalidSpan;
            rich = true;
        }
        if (previous < span.start) pieces += 1;
        if (span.layout == null) pieces += 1;
        previous = span.end;
    }
    if (previous < opt.text.len) pieces += 1;
    const vertical = geo.vertical and !opt.input;
    const clip = if (opt.input) geo.box else geo.valid;
    const origin: m.Point = if (opt.input) .{ .x = clip.left, .y = clip.top } else geo.origin;
    const wrap = if (opt.input) clip.right else geo.wrap;
    const viewport = Viewport.init(clip, origin, vertical);
    const start = if (vertical) origin.y else origin.x;
    const limit = wrap - start;
    const edge = if (vertical) clip.bottom else clip.right;
    const remaining = @min(wrap, edge) - start - @as(i32, @intCast(@min(indent, 1 << 20)));
    var window: Window = .{
        .arena = arena,
        .scroll = opt.scroll,
        .capacity = viewport.capacity(min_step, opt.scroll == 0),
        .vertical = vertical,
        .extent = limit,
        .first_extent = if (indent == 0) null else remaining,
        .margin = @intCast(@max(0, edge - wrap)),
        .spans = opt.spans,
        .disabled_height = opt.disabled_height,
    };
    if (rich) return Rich.layoutPage(&window, &opt, face, origin, clip, wrap, indent, pieces);
    if (opt.text.len > 0) try window.add(face, opt.text, null);
    if (opt.spans.len == 0) {
        for (opt.labels, 0..) |label, i| try window.add(face, label.text, @intCast(i));
    }

    if (window.lines.items.len == 0) return .{ .lines = window.total };
    // Capacity is an upper bound when heights vary. Fill forward from the
    // requested row, then backfill only when we reached the end of the text.
    var first = @min(opt.scroll, window.total - 1);
    var visible: u32 = 1;
    if (first == 0 and viewport.initial == 0) return .{ .lines = window.total };
    var room = (if (first == 0) viewport.initial else viewport.full) -| window.lineAt(first).step;
    while (first + visible < window.total and visible < window.capacity) : (visible += 1) {
        const step = window.lineAt(first + visible).step;
        if (step > room) break;
        room -= step;
    }
    while (first + visible == window.total and first > 0 and visible < window.capacity) {
        const step = window.lineAt(first - 1).step;
        if (step > room or (first == 1 and viewport.full -| viewport.initial > room - step)) break;
        room -= step;
        first -= 1;
        visible += 1;
    }
    var runs: std.ArrayList(m.Run) = .empty;
    var offset: i32 = if (first == 0) 0 else -@as(i32, @intCast(viewport.full -| viewport.initial));
    for (0..visible) |i| {
        const line = window.lineAt(first + i);
        const size: i32 = @intCast(line.step);
        defer offset += size;
        const inset: i32 = if (first + i == 0) @intCast(indent) else 0;
        var pen = start + inset;
        var cursor = line.start;
        const end = cursor.offset + line.text.len;
        while (cursor.offset < end) {
            const part = cursor.next(&window, end, face.line_height);
            const text = line.text[cursor.offset - line.start.offset .. part.end - line.start.offset];
            cursor.offset = part.end;
            const style = try selectFace(face, part.span);
            const step: i32 = @intCast(part.step);
            const label = if (part.span) |id| opt.spans[id].label else line.label;
            if (!vertical) {
                const width = line.width orelse try style.measure(text);
                try appendRun(arena, &runs, clip, text, label, part.span, pen, origin.y + offset, step, width, false);
                pen += @intCast(width);
            } else {
                const left = origin.x - offset - step;
                pen = try appendColumn(arena, &runs, clip, style, text, label, part.span, left, pen, step);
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

    fn next(self: *Cursor, window: *const Window, end: usize, step: u32) Part {
        const spans = window.spans;
        while (self.index < spans.len) : (self.index += 1) {
            const span = &spans[self.index];
            if (self.offset >= span.end) continue;
            if (self.offset < span.start) return .{ .end = @min(end, span.start), .step = step };
            return .{
                .end = @min(end, span.end),
                .step = span.style.glyphStep(span.style.lineStep(step, window.disabled_height)),
                .span = @intCast(self.index),
            };
        }
        return .{ .end = end, .step = step };
    }
};

fn faceType(comptime T: type) type {
    return switch (@typeInfo(T)) {
        .pointer => |p| p.child,
        else => T,
    };
}

// A single-face caller can still lay out labeled text. Native body metrics
// select the same shaped face here as the painter will use for this run.
fn selectFace(face: anytype, span: ?u32) !@TypeOf(face) {
    if (@hasDecl(faceType(@TypeOf(face)), "forSpan")) return face.forSpan(span);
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
    const height = if (vertical) emSize(step) else step;
    if (w == 0 or left >= clip.right or left + w <= clip.left or y >= clip.bottom or y + height <= clip.top) return;
    try runs.append(arena, .{
        .text = text,
        .label = label,
        .span = span,
        .bounds = .{ .left = left, .right = left + w, .top = y, .bottom = y + height },
    });
}

fn appendColumn(arena: Allocator, runs: *std.ArrayList(m.Run), clip: m.Rect, style: anytype, text: Bytes, label: ?u32, span: ?u32, left: i32, top: i32, step: i32) !i32 {
    var pen = top;
    var index: usize = 0;
    const advance = emSize(step);
    while (pen < clip.bottom) : (pen += advance) {
        const glyph = clusters.next(text, &index) orelse break;
        if (pen + advance <= clip.top) continue;
        try appendRun(arena, runs, clip, glyph, label, span, left, pen, step, try style.measure(glyph), true);
    }
    return pen;
}

// Absolute cursor moves and backwards breaks can revisit an earlier row.
// Lay out these pages in document coordinates and scroll only after the last
// move. The ordinary path above still needs just its rolling window.
const Rich = struct {
    window: *const Window,
    opt: *const m.Options,
    origin: m.Point,
    pen: m.Point,
    wrap: i32,
    occupied: bool,
    body_step: u32,
    alignment: t.TextAlignment = .{},
    descent: i32 = 0,
    size: i32 = 0,
    content: i32 = 0,
    start: usize = 0,
    // A vertical text entry represents one span of upright cells until the
    // viewport is known. Only then do we measure its visible glyphs.
    items: std.ArrayList(m.Run) = .empty,
    rows: std.ArrayList(Row) = .empty,
    reordered: bool = false,

    const Row = struct {
        offset: i32,
        end: i32,

        fn before(_: void, a: Row, b: Row) bool {
            return a.offset < b.offset;
        }
    };

    fn layoutPage(window: *const Window, opt: *const m.Options, face: anytype, origin: m.Point, clip: m.Rect, wrap: i32, indent: u32, pieces: usize) !m.Page {
        if (!std.unicode.utf8ValidateSlice(opt.text)) return error.InvalidUtf8;
        var self: Rich = .{
            .window = window,
            .opt = opt,
            .origin = origin,
            .pen = origin,
            .wrap = wrap,
            .occupied = indent != 0,
            .body_step = face.line_height,
            // Avoid retaining successive copies of a dense page in the arena.
            .items = try .initCapacity(window.arena, pieces),
        };
        self.along().* += @intCast(@min(indent, 1 << 20));
        var cursor: Cursor = .{};
        for (opt.spans, 0..) |*span, i| {
            if (span.layout == null and !span.style.no_wrap and !span.compact_choice) continue;
            try self.text(face, cursor, span.start, false);
            cursor = .{ .offset = span.end, .index = i + 1 };
            const step: i32 = @intCast(span.style.lineStep(face.line_height, opt.disabled_height));
            switch (span.layout orelse {
                try self.text(face, .{ .offset = span.start, .index = i }, span.end, true);
                continue;
            }) {
                .alignment => |next| self.alignment = next,
                .position => |at| {
                    if (at.x == null and at.y == null) continue;
                    try self.finish(0);
                    self.alignment.horizontal = .left;
                    self.pen = try self.position(at, origin, .{}, step);
                },
                .newline => |percent| {
                    try self.newline(step, percent);
                    self.alignment.horizontal = .left;
                },
                .picture => |*pic| try self.picture(@intCast(i), pic, step),
            }
        }
        try self.text(face, cursor, opt.text.len, false);
        try self.finish(@intCast(face.line_height));
        return self.page(face, clip);
    }

    fn along(self: *Rich) *i32 {
        return if (self.window.vertical) &self.pen.y else &self.pen.x;
    }

    // Leave room for image extents, the scroll translation and signed
    // differences. Script units and their products need not fit an i32.
    fn coordinate(value: f64) !i32 {
        const limit = 1 << 29;
        if (!(@abs(value) <= limit)) return error.InvalidBalloonCoordinate;
        return @intFromFloat(@round(value));
    }

    fn position(self: *const Rich, at: t.Cursor, base: m.Point, image: t.Point, step: i32) !m.Point {
        var result = self.pen;
        inline for (.{ "x", "y" }) |key| {
            if (@field(at, key)) |axis| {
                const em: f64 = @floatFromInt(emSize(step));
                const from: f64 = @floatFromInt(@field(if (axis.relative) self.pen else base, key));
                @field(result, key) = switch (axis.unit) {
                    .center => @divFloor(@field(self.opt.canvas, key) - @field(image, key), 2),
                    .px => try coordinate(from + axis.value),
                    .em => try coordinate(from + axis.value * em),
                    .lh => try coordinate(from + axis.value * @as(f64, @floatFromInt(step))),
                    .percent => try coordinate(from + axis.value * em / 100),
                };
            }
        }
        return result;
    }

    // A positioned strip of U+2588 uses the font's actual advance but
    // solid ink. Clip instead of wrapping; later moves may overpaint it.
    fn blocks(self: *Rich, face: anytype, cursor: *Cursor, stop: usize) !void {
        if (!@hasDecl(faceType(@TypeOf(face)), "blockRun")) return;
        if (self.window.vertical or self.opt.input or cursor.index == 0) return;
        const previous = &self.opt.spans[cursor.index - 1];
        if (previous.layout == null or previous.layout.? != .position) return;
        const at = &previous.layout.?.position;
        if (at.x == null and at.y == null) return;
        const glyph = "█";
        const strip = self.opt.text[cursor.offset..stop];
        if (strip.len % glyph.len != 0) return;
        var off: usize = 0;
        while (off < strip.len) : (off += glyph.len) {
            if (!std.mem.eql(u8, strip[off..][0..glyph.len], glyph)) return;
        }
        while (cursor.offset < stop) {
            // Bound native shaping even for a long offscreen suffix at 512px.
            const end = cursor.offset + @min(stop - cursor.offset, 1024 * glyph.len);
            const part = cursor.next(self.window, end, face.line_height);
            const piece = self.opt.text[cursor.offset..part.end];
            const block = try face.blockRun(part.span, piece) orelse return;
            if (block.width > 1 << 29) return error.InvalidBalloonCoordinate;
            try self.place(part.span, null, piece, self.pen, @intCast(block.width), @intCast(emSize(part.step)), block.color);
            cursor.offset = part.end;
        }
    }

    fn text(self: *Rich, face: anytype, start: Cursor, stop: usize, no_wrap: bool) !void {
        if (start.offset == stop) return;
        const bytes = self.opt.text[0..stop];
        const step: i32 = @intCast(face.line_height);
        var cursor = start;
        try self.blocks(face, &cursor, stop);
        while (cursor.offset < stop) {
            const end = std.mem.findAnyPos(u8, bytes, cursor.offset, "\r\n") orelse stop;
            while (cursor.offset < end) {
                // Keep shaping bounded even for a long invisible suffix.
                // Its advance still matters for subsequent relative moves.
                const remaining = if (no_wrap) 16384 else self.wrap - self.along().*;
                const br = try self.window.fitLine(face, bytes, cursor, end, remaining, if (no_wrap) .nowrap else if (self.occupied) .occupied else .empty);
                if (br.end == 0) {
                    try self.newline(step, 100);
                    continue;
                }
                const last = cursor.offset + br.end;
                const next = cursor.offset + br.next;
                while (cursor.offset < last) {
                    const part = cursor.next(self.window, last, face.line_height);
                    const piece = bytes[cursor.offset..part.end];
                    const height: i32 = @intCast(part.step);
                    const width = br.width orelse if (self.window.vertical)
                        @as(u32, @intCast(clusters.count(piece))) * emSize(part.step)
                    else
                        try (try selectFace(face, part.span)).measure(piece);
                    if (width > 1 << 20) return error.InvalidFontMetrics;
                    const n: i32 = @intCast(width);
                    try self.place(part.span, null, piece, self.pen, if (self.window.vertical) height else n, if (self.window.vertical) n else height, null);
                    cursor.offset = part.end;
                }
                cursor.offset = next;
                if (next < end and !no_wrap) try self.newline(step, 100);
            }
            if (end == stop) break;
            const lf = cursor.next(self.window, stop, face.line_height);
            try self.newline(@intCast(lf.step), 100);
            self.alignment.horizontal = .left;
            cursor.offset = end + 1;
            if (bytes[end] == '\r' and cursor.offset < stop and bytes[cursor.offset] == '\n') cursor.offset += 1;
        }
    }

    fn picture(self: *Rich, id: u32, pic: *const t.Picture, step: i32) !void {
        const image = if (pic.balloon_marker)
            self.opt.inline_marker orelse return
        else if (id < self.opt.pictures.len)
            self.opt.pictures[id] orelse return
        else
            return;
        if (image.width > 32768 or image.height > 32768) return error.InvalidImageSize;
        const w: i32 = @intCast(image.width);
        const h: i32 = @intCast(image.height);
        if (pic.at) |at| {
            const pos = try self.position(at, .{ .x = 0, .y = 0 }, .{ .x = w, .y = h }, step);
            return self.place(id, id, "", pos, w, h, null);
        }
        const advance = if (self.window.vertical) h else w;
        if (!self.opt.spans[id].style.no_wrap and self.occupied and advance > self.wrap - self.along().*) try self.newline(step, 100);
        try self.place(id, id, "", self.pen, w, h, null);
        if (pic.balloon_marker) self.along().* += 2;
    }

    fn positioned(self: *const Rich, run: m.Run) ?*const t.Picture {
        const pic = &self.opt.spans[run.picture orelse return null].layout.?.picture;
        return if (pic.at != null) pic else null;
    }

    fn place(self: *Rich, span: ?u32, image: ?u32, bytes: Bytes, pen: m.Point, w: i32, h: i32, block_color: ?m.Color) !void {
        var run: m.Run = .{
            .text = bytes,
            .label = if (span) |id| self.opt.spans[id].label else null,
            .span = span,
            .picture = image,
            .block_color = block_color,
            .bounds = .{ .left = pen.x, .top = pen.y, .right = pen.x + w, .bottom = pen.y + h },
        };
        if (self.positioned(run) == null) {
            if (self.window.vertical) {
                run.bounds.left -= w;
                run.bounds.right -= w;
            }
            const cell = self.cellMetrics(run);
            self.size = @max(self.size, cell.step);
            self.content = @max(self.content, cell.extent);
            self.descent = @max(self.descent, cell.descent);
            const advance = if (self.window.vertical) h else w;
            if (self.along().* > (1 << 29) - advance) return error.InvalidBalloonCoordinate;
            self.along().* += advance;
            self.occupied = true;
        }
        try self.items.append(self.window.arena, run);
    }

    // Align to the largest em or inline picture, not to the leading after
    // a font. Superscripts and subscripts share the full-size alignment box.
    const Cell = struct { step: i32, extent: i32, shift: i32 = 0, descent: i32 = 0 };

    fn cellMetrics(self: *const Rich, run: m.Run) Cell {
        const actual = if (self.window.vertical) run.bounds.width() else run.bounds.height();
        if (run.picture != null) return .{ .step = actual, .extent = actual };
        if (run.block_color != null) return .{ .step = actual + leading, .extent = actual };
        var cell: Cell = .{ .step = actual, .extent = emSize(actual) };
        const style = &self.opt.spans[run.span orelse return cell].style;
        if (style.baseline == .normal) return cell;
        cell.step = @intCast(style.lineStep(self.body_step, self.opt.disabled_height));
        cell.extent = emSize(cell.step);
        if (style.baseline == .sub) {
            cell.descent = @divTrunc(cell.step, 6);
            cell.shift = cell.step - actual + cell.descent;
        }
        return cell;
    }

    fn newline(self: *Rich, fallback: i32, percent: i32) !void {
        const size = if (self.size == 0) fallback else self.size + self.descent;
        try self.finish(fallback);
        const delta = @as(f64, @floatFromInt(size)) * @as(f64, @floatFromInt(percent)) / 100;
        if (self.window.vertical) {
            self.pen.x = try coordinate(@as(f64, @floatFromInt(self.pen.x)) - delta);
            self.pen.y = self.origin.y;
        } else {
            self.pen.x = self.origin.x;
            self.pen.y = try coordinate(@as(f64, @floatFromInt(self.pen.y)) + delta);
        }
    }

    fn shift(rect: *m.Rect, dx: i32, dy: i32) void {
        rect.left += dx;
        rect.right += dx;
        rect.top += dy;
        rect.bottom += dy;
    }

    fn finish(self: *Rich, fallback: i32) !void {
        const vertical = self.window.vertical;
        const size = if (self.size == 0) fallback else self.size + self.descent;
        const room = @max(0, self.wrap - self.along().*);
        const inset: i32 = if (self.size == 0) 0 else switch (self.alignment.horizontal) {
            .left => 0,
            .center => @divTrunc(room, 2),
            .right => room,
        };
        self.along().* += inset;
        for (self.items.items[self.start..]) |*run| {
            if (self.positioned(run.*) != null) continue;
            const cell = self.cellMetrics(run.*);
            const spare = self.content - cell.extent;
            const cross = cell.shift + switch (self.alignment.vertical orelse .top) {
                .top => @as(i32, 0),
                .center => @divTrunc(spare, 2),
                .bottom => spare,
            };
            if (vertical) shift(&run.bounds, -cross, inset) else shift(&run.bounds, inset, cross);
        }
        self.size = 0;
        self.content = 0;
        self.descent = 0;
        self.occupied = false;
        self.start = self.items.items.len;
        if (size == 0) return;
        const delta = if (vertical) self.origin.x - self.pen.x else self.pen.y - self.origin.y;
        const row: Row = .{ .offset = @max(0, delta), .end = delta + size };
        if (self.rows.getLastOrNull()) |prev| {
            if (row.offset < prev.offset) self.reordered = true;
            if (row.offset == prev.offset) {
                self.rows.items[self.rows.items.len - 1].end = @max(prev.end, row.end);
                return;
            }
        } else if (row.offset > 0) {
            try self.rows.append(self.window.arena, .{ .offset = 0, .end = 0 });
        }
        try self.rows.append(self.window.arena, row);
    }

    fn page(self: *Rich, face: anytype, clip: m.Rect) !m.Page {
        const vertical = self.window.vertical;
        const viewport = Viewport.init(clip, self.origin, vertical);
        var rows = self.rows.items;
        if (self.reordered) {
            std.mem.sortUnstable(Row, rows, {}, Row.before);
            var n: usize = 0;
            for (rows) |row| {
                if (n > 0 and rows[n - 1].offset == row.offset) {
                    rows[n - 1].end = @max(rows[n - 1].end, row.end);
                } else {
                    rows[n] = row;
                    n += 1;
                }
            }
            rows = rows[0..n];
        }
        const lines: u32 = @intCast(rows.len);
        if (self.window.capacity == 0) return .{ .lines = lines };
        var first = @min(self.window.scroll, lines - 1);
        if (first == 0 and viewport.initial == 0) return .{ .lines = lines };
        const room: i32 = @intCast(if (first == 0) viewport.initial else viewport.full);
        var end = first + 1;
        var bottom = rows[first].end;
        while (end < lines and rows[end].end <= rows[first].offset + room) : (end += 1)
            bottom = @max(bottom, rows[end].end);
        if (end == lines) while (first > 0) {
            const available: i32 = @intCast(if (first == 1) viewport.initial else viewport.full);
            const next = @max(bottom, rows[first - 1].end);
            if (next > rows[first - 1].offset + available) break;
            first -= 1;
            bottom = next;
        };
        const inset: i32 = if (first == 0) 0 else @intCast(viewport.full -| viewport.initial);
        const offset = rows[first].offset + inset;
        // A \q title starts at the current pen even beyond wordwrappoint.
        // Only its advance axis can extend past validrect; scrolling still
        // clips rows/columns on the other axis.
        var result = m.Page{ .first = first, .lines = lines, .visible = end - first };
        if (vertical) {
            result.choice_clip = .{ .left = clip.left, .right = clip.right, .top = 0, .bottom = @max(clip.bottom, self.opt.canvas.y) };
        } else {
            result.choice_clip = .{ .left = 0, .right = @max(clip.right, self.opt.canvas.x), .top = clip.top, .bottom = clip.bottom };
        }
        var columns: std.ArrayList(m.Run) = .empty;
        var count: usize = 0;
        for (self.items.items, 0..) |*item, index| {
            if (offset != 0) {
                const pic = self.positioned(item.*);
                if (pic == null or !pic.?.fixed)
                    shift(&item.bounds, if (vertical) offset else 0, if (vertical) 0 else -offset);
            }
            const b = &item.bounds;
            const area = result.runClip(item.*, self.opt.spans, clip);
            if (b.bottom <= area.top or b.top >= area.bottom) continue;
            if (vertical and item.picture == null) {
                _ = try appendColumn(self.window.arena, &columns, area, try selectFace(face, item.span), item.text, item.label, item.span, b.left, b.top, b.width());
            } else if (b.left < area.right and b.right > area.left and b.width() != 0) {
                if (vertical) {
                    try columns.append(self.window.arena, item.*);
                } else {
                    if (count != index) self.items.items[count] = item.*;
                    count += 1;
                }
            }
        }
        result.runs = if (vertical) columns.items else self.items.items[0..count];
        return result;
    }
};

// Keep a rolling page until the requested scroll position. This also gives
// us the last page when the request is past EOF, without a second layout.
const Window = struct {
    arena: Allocator,
    scroll: u32,
    capacity: u32,
    vertical: bool,
    extent: i32,
    first_extent: ?i32,
    // wordwrappoint is the last permitted pen position. The final glyph
    // may use the margin after it, but must still fit inside validrect.
    margin: u32,
    spans: []const t.Span,
    disabled_height: u16,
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
    fn fitLine(self: *const Window, face: anytype, text: Bytes, start: Cursor, end: usize, limit: i32, mode: enum { empty, occupied, nowrap }) !Break {
        if (limit < 0 and mode == .occupied) return .{ .end = 0, .next = 0 };
        var cursor = start;
        var remaining: u32 = @intCast(@max(0, limit));
        const margin = if (mode == .nowrap or limit < 0) 0 else self.margin;
        var width: ?u32 = null;
        while (cursor.offset < end) {
            const part = cursor.next(self, end, face.line_height);
            const piece = text[cursor.offset..part.end];
            const available = remaining + margin;
            const fit = if (self.vertical)
                columnFit(piece, emSize(part.step), remaining, available)
            else
                try (Span{ .text = piece }).fitWidth(try selectFace(face, part.span), remaining, .{ .wrap = margin });
            const advance = fit.width.?;
            const occupied = mode == .occupied or cursor.offset != start.offset;
            // Oversized first glyphs advance only on a fresh, unmarked line.
            if (advance > available and occupied) break;
            width = if (cursor.offset == start.offset) advance else null;
            cursor.offset += fit.end;
            if (cursor.offset != part.end or advance > remaining or advance == available) break;
            remaining -= advance;
        }
        const count = cursor.offset - start.offset;
        if (mode == .nowrap) return .{ .end = count, .next = count, .width = width };
        var br = wordBreak(text[start.offset..end], count);
        if (br.end == count) br.width = width;
        return br;
    }

    fn add(self: *Window, face: anytype, text: Bytes, label: ?u32) !void {
        if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
        var cursor: Cursor = .{};
        const blank = Line{ .text = "", .label = label, .step = face.line_height };
        while (true) {
            const end = std.mem.findAnyPos(u8, text, cursor.offset, "\r\n") orelse text.len;
            if (cursor.offset == end) {
                var empty = blank;
                if (end < text.len) empty.step = cursor.next(self, text.len, face.line_height).step;
                try self.push(empty);
            }
            while (cursor.offset < end) {
                const marked = self.total == 0 and self.first_extent != null;
                const limit = if (marked) self.first_extent.? else self.extent;
                const br = try self.fitLine(face, text, cursor, end, limit, if (marked) .occupied else .empty);
                if (br.end == 0) {
                    try self.push(blank);
                    continue;
                }
                const start = cursor;
                const last = start.offset + br.end;
                var step: u32 = 0;
                while (cursor.offset < last) {
                    const part = cursor.next(self, last, face.line_height);
                    step = @max(step, part.step);
                    cursor.offset = part.end;
                }
                try self.push(.{
                    .text = text[start.offset..last],
                    .start = start,
                    .label = label,
                    .step = step,
                    .width = br.width,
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

fn columnFit(text: Bytes, em: u32, point: u32, available: u32) Fit {
    var end: usize = 0;
    var advance: u32 = 0;
    const cells = @min(point / em + 1, available / em);
    for (0..@max(1, cells)) |_| {
        _ = clusters.next(text, &end) orelse break;
        advance += em;
    }
    return .{ .end = end, .width = advance };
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
    fn fitWidth(self: Span, face: anytype, limit: u32, mode: union(enum) { wrap: u32, cover }) !Fit {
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
            if (width != null and width.? <= limit) {
                fit = .{ .end = mid, .width = width };
            } else {
                end = mid;
                upper = width;
            }
        }
        // The first over-limit probe is also the last glyph starting at
        // or before the wrap point. A caption instead covers a clipped edge.
        const next = upper orelse return fit;
        switch (mode) {
            .cover => if (fit.end == 0 or fit.width.? < limit) return .{ .end = end, .width = next },
            .wrap => |margin| if (fit.end == 0 or next <= limit + margin) {
                // Keep marks and variation selectors with the overhanging glyph.
                if (end < self.text.len and self.text[end] >= 0x80) {
                    var after = fit.end;
                    _ = clusters.next(self.text, &after);
                    if (after > end) {
                        const width = try self.probe(face, after, first) orelse
                            return if (fit.end == 0) error.MaskTooLarge else fit;
                        if (fit.end == 0 or width <= limit + margin) return .{ .end = after, .width = width };
                        return fit;
                    }
                }
                return .{ .end = end, .width = next };
            },
        }
        return fit;
    }
};

const Break = struct { end: usize, next: usize, width: ?u32 = null };

fn wordBreak(text: Bytes, fit: usize) Break {
    const hard: Break = .{ .end = fit, .next = fit };
    if (fit == 0 or fit == text.len) return hard;
    if (text[fit - 1] != ' ' and text[fit - 1] != '\t' and isCjk(text[fit..])) return hard;

    // Remember the last break while walking forward: searching backwards
    // by scalar can back up into a hyphen or ideograph's combining sequence.
    var best = hard;
    var at: usize = 0;
    var end: usize = 0;
    while (clusters.next(text[0..fit], &at)) |cell| {
        if (cell.len == 1 and (cell[0] == ' ' or cell[0] == '\t')) {
            if (end > 0) best = .{ .end = end, .next = at };
        } else {
            end = at;
            if (cell[0] == '-' or isCjk(cell)) best = .{ .end = at, .next = at };
        }
    }
    // A separator with a combining mark is a visible cell, not whitespace.
    while (end > 0 and at < text.len and (text[at] == ' ' or text[at] == '\t')) {
        if (clusters.next(text, &at).?.len != 1) break;
        best = .{ .end = end, .next = at };
    }
    return best;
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

fn scriptPage(arena: Allocator, geo: m.Geometry, script: Bytes) !m.Page {
    const player = try arena.create(@import("../player.zig").Player);
    player.* = .init(arena, 0, null);
    try player.start(script, false, 0);
    try std.testing.expect((try player.step(0)).? == .finished);
    const actor = (try player.actors(arena))[0];
    var face: TestFace = .{};
    const labels = try arena.alloc(m.Label, actor.links.len);
    for (labels, actor.links) |*label, link| label.* = .{ .text = link.label };
    return layout(arena, geo, .{ .text = actor.text, .spans = actor.spans, .labels = labels, .canvas = .{ .x = 60, .y = 100 } }, &face, 0);
}

test "wordwrappoint admits the glyph starting on the boundary, not a second glyph or a clipped one" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var geo = testGeometry();
    var face: TestFace = .{};
    for ([_]i32{ 19, 20, 21, 29, 30 }, [_]Bytes{ "──", "───", "───", "───", "────" }) |room, first| {
        geo.wrap = geo.origin.x + room;
        const page = try layout(a, geo, .{ .text = "────" }, &face, 0);
        try std.testing.expectEqualStrings(first, page.runs[0].text);
    }
    geo.wrap = geo.origin.x;
    const joined = try layout(a, geo, .{ .text = "e\u{301}X" }, &face, 0);
    try std.testing.expectEqualStrings("e\u{301}", joined.runs[0].text);
    try std.testing.expectEqualStrings("X", joined.runs[1].text);
    geo.wrap = 23;
    geo.valid.right = 32;
    const clipped = try layout(a, geo, .{ .text = "───" }, &face, 0);
    try std.testing.expectEqualStrings("──", clipped.runs[0].text);
    try std.testing.expectEqualStrings("─", clipped.runs[1].text);
}

test "wordwrappoint carries through styles, choices and hard breaks without leaving a separator fragment" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var geo = testGeometry();
    geo.wrap = 23;
    for ([_]Bytes{ "\\_q──\\f[color,red]─\\f[default]\\n\\q[Next,go]", "\\_q──\\__q[go]─\\__q\\nNext" }) |script| {
        const page = try scriptPage(a, geo, script);
        try std.testing.expectEqual(2, page.lines);
        try std.testing.expectEqual(3, page.runs.len);
        try std.testing.expectEqual(5, page.runs[1].bounds.top);
        try std.testing.expectEqual(33, page.runs[1].bounds.right);
        try std.testing.expectEqual(15, page.runs[2].bounds.top);
        try std.testing.expectEqualStrings("Next", page.runs[2].text);
    }
    const title = try scriptPage(a, geo, "\\_q──\\q[──,go]");
    try std.testing.expectEqual(1, title.lines);
    try std.testing.expectEqual(0, title.runs[1].label);
    try std.testing.expectEqual(43, title.runs[1].bounds.right);
    const marked = try scriptPage(a, geo, "\\_q\\_l[21,0]A\\f[color,red]B\\nZ");
    try std.testing.expectEqual(5, marked.runs[0].bounds.top);
    try std.testing.expectEqual(15, marked.runs[1].bounds.top);
    try std.testing.expectEqual(25, marked.runs[2].bounds.top);
}

test "compact choices keep their shaped advance on plain and aligned rows even across the text edge" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var geo = testGeometry();
    // XX takes 8px, AV takes 7px with kerning.
    geo.wrap = 18;
    const exact = try scriptPage(a, geo, "\\_qXX\\q[AV,go]");
    try std.testing.expectEqual(1, exact.lines);
    try std.testing.expectEqual(m.Rect{ .left = 11, .top = 5, .right = 18, .bottom = 15 }, exact.runs[1].bounds);
    geo.wrap -= 1;
    geo.valid.right = geo.wrap;
    for ([_]Bytes{ "\\_qXX\\q[AV,go]", "\\_qXX\\f[align,right]\\q[AV,go]" }) |script| {
        const page = try scriptPage(a, geo, script);
        try std.testing.expectEqual(1, page.lines);
        try std.testing.expectEqualStrings("AV", page.runs[1].text);
        try std.testing.expectEqual(0, page.runs[1].label);
        try std.testing.expectEqual(m.Rect{ .left = 11, .top = 5, .right = 18, .bottom = 15 }, page.runs[1].bounds);
    }

    for ([_]Bytes{ "\\_qXX\\__q[go]AV\\__q", "\\_qXX\\_a[topic]AV\\_a" }) |script| {
        const page = try scriptPage(a, geo, script);
        try std.testing.expectEqual(3, page.runs.len);
        try std.testing.expectEqualStrings("A", page.runs[1].text);
        try std.testing.expectEqual(5, page.runs[1].bounds.top);
        try std.testing.expectEqualStrings("V", page.runs[2].text);
        try std.testing.expectEqual(15, page.runs[2].bounds.top);
        try std.testing.expectEqual(0, page.runs[1].label);
        try std.testing.expectEqual(0, page.runs[2].label);
    }
}

test "a wrapping choice still uses the space after an indivisible CJK or hyphen title" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    var geo = testGeometry();
    geo.valid.right = geo.wrap;
    for ([_]Bytes{ "\\_q\\q[猫,go]\\__q[next]ABC\\__q", "\\_q\\f[align,right]\\q[A-,go]\\__q[next]ABC\\__q" }) |script| {
        const page = try scriptPage(pool.allocator(), geo, script);
        try std.testing.expectEqual(3, page.runs.len);
        try std.testing.expectEqual(0, page.runs[0].label);
        try std.testing.expectEqualStrings("AB", page.runs[1].text);
        try std.testing.expectEqualStrings("C", page.runs[2].text);
        try std.testing.expectEqual(1, page.runs[1].label);
        try std.testing.expectEqual(1, page.runs[2].label);
        try std.testing.expectEqual(page.runs[0].bounds.right, page.runs[1].bounds.left);
        try std.testing.expectEqual(15, page.runs[2].bounds.top);
    }
}

test "compact choices preserve spaces and never split an oversized UTF-8 title" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var geo = testGeometry();
    geo.wrap = 13;
    geo.valid.right = geo.wrap;
    const adjacent = try scriptPage(a, geo, "\\_q\\q[\"AB \",first]\\q[\" CD\",second]");
    try std.testing.expectEqual(2, adjacent.runs.len);
    try std.testing.expectEqualStrings("AB ", adjacent.runs[0].text);
    try std.testing.expectEqualStrings(" CD", adjacent.runs[1].text);
    try std.testing.expectEqual(13, adjacent.runs[0].bounds.right);
    try std.testing.expectEqual(1, adjacent.lines);
    try std.testing.expectEqual(13, adjacent.runs[1].bounds.left);
    const page = try scriptPage(a, geo, "\\_q\\q[A B,first]Z\\q[𠮷甲乙,second]");
    try std.testing.expectEqual(3, page.runs.len);
    try std.testing.expectEqualStrings("A B", page.runs[0].text);
    try std.testing.expectEqual(0, page.runs[0].label);
    try std.testing.expectEqual(null, page.runs[1].label);
    try std.testing.expectEqualStrings("𠮷甲乙", page.runs[2].text);
    try std.testing.expectEqual(1, page.runs[2].label);
    try std.testing.expectEqual(m.Rect{ .left = 7, .top = 15, .right = 37, .bottom = 25 }, page.runs[2].bounds);
}

test "a second-column choice stays with its inline marker when the title overhangs by two pixels" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var player = @import("../player.zig").Player.init(a, 0, null);
    try player.start("\\_q\\q[占卜,First]\\_l[70,-]\\![*]\\q[拼圖遊戲,Second]\\nNext", false, 0);
    try std.testing.expect((try player.step(0)).? == .finished);
    const actor = (try player.actors(a))[0];
    var geo = testGeometry();
    geo.origin = .{ .x = 10, .y = 42 };
    geo.valid = .{ .left = 10, .top = 42, .right = 129, .bottom = 100 };
    geo.wrap = 119;
    var face: TestFace = .{};
    const page = try layout(a, geo, .{
        .text = actor.text,
        .spans = actor.spans,
        .labels = &.{ .{ .text = "占卜" }, .{ .text = "拼圖遊戲" } },
        .inline_marker = .{ .width = 9, .height = 9, .pixels = &.{} },
        .canvas = .{ .x = 157, .y = 120 },
    }, &face, 0);
    try std.testing.expectEqual(2, page.lines);
    try std.testing.expectEqual(4, page.runs.len);
    try std.testing.expectEqual(80, page.runs[1].bounds.left);
    try std.testing.expectEqual(1, page.runs[2].label);
    try std.testing.expectEqual(m.Rect{ .left = 91, .top = 42, .right = 131, .bottom = 52 }, page.runs[2].bounds);
    try std.testing.expectEqual(52, page.runs[3].bounds.top);
}

test "script typography empty moves preserve occupied rows, height and wrapped choice targets" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    var geo = testGeometry();
    geo.wrap = 19;
    geo.valid.right = geo.wrap;
    const page = try scriptPage(pool.allocator(), geo,
        \\\_q\f[height,18]ABCD\f[height,default]\_l[,]\__q[OnE]E\__q
    );
    try std.testing.expectEqual(2, page.lines);
    try std.testing.expectEqual(2, page.runs.len);
    try std.testing.expectEqual(0, page.runs[1].label);
    try std.testing.expectEqual(m.Rect{ .left = 3, .top = 25, .right = 7, .bottom = 35 }, page.runs[1].bounds);
}

test "script typography erasing a line drops its alignment and joins restore the preceding row state" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const page = try scriptPage(pool.allocator(), testGeometry(),
        \\\_q\f[align,right]A\n\q[B,OnB]\c[line,1,0]\f[align,left]
    );
    try std.testing.expectEqual(1, page.runs.len);
    try std.testing.expectEqual(0, page.runs[0].label);
    try std.testing.expectEqual(3, page.runs[0].bounds.left);

    const joined = try scriptPage(pool.allocator(), testGeometry(),
        \\\_q\f[align,right]A\n\q[B,OnB]\c[char,1,1]\f[align,left]
    );
    try std.testing.expectEqual(2, joined.runs.len);
    try std.testing.expectEqual(7, joined.runs[1].bounds.left);
    try std.testing.expectEqual(0, joined.runs[1].label);
}

test "script typography line deletion leaves a preceding alignment before a cursor move on its original row" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const page = try scriptPage(pool.allocator(), testGeometry(),
        \\\_qA\f[align,right]\_l[0,20]B\c[line,1,1]
    );
    try std.testing.expectEqual(1, page.runs.len);
    try std.testing.expectEqualStrings("A", page.runs[0].text);
    try std.testing.expectEqual(21, page.runs[0].bounds.right);
}

test "script typography line deletion preserves inherited vertical alignment on a surviving link" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const page = try scriptPage(pool.allocator(), testGeometry(),
        \\\_q\f[valign,top]A\n\q[B,OnB]\f[height,32]C\c[line,1,0]
    );
    try std.testing.expectEqual(2, page.runs.len);
    try std.testing.expectEqual(0, page.runs[0].label);
    try std.testing.expectEqual(m.Rect{ .left = 3, .right = 7, .top = 5, .bottom = 15 }, page.runs[0].bounds);
    try std.testing.expectEqual(5, page.runs[1].bounds.top);
}

test "script typography removing a positioned row carries vertical alignment past the next move without shifting prior links" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const page = try scriptPage(pool.allocator(), testGeometry(),
        \\\_q\q[A,OnA]\f[height,18]D\f[height,default]\_l[0,20]\f[valign,bottom]B\f[align,right]\_l[0,40]\q[C,OnC]\f[height,18]E\c[line,1,1]
    );
    try std.testing.expectEqual(4, page.runs.len);
    try std.testing.expectEqual(0, page.runs[0].label);
    try std.testing.expectEqual(5, page.runs[0].bounds.top);
    try std.testing.expectEqual(3, page.runs[0].bounds.left);
    try std.testing.expectEqual(1, page.runs[2].label);
    try std.testing.expectEqual(55, page.runs[2].bounds.top);
    try std.testing.expectEqual(3, page.runs[2].bounds.left);
}

test "script typography styled blank lines keep the choice at the same height after alignment" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    for ([_]Bytes{ "", "\\f[align,right]" }, [_]i32{ 3, 17 }) |suffix, left| {
        const script = try std.mem.join(pool.allocator(), "", &.{ "\\_q\\f[height,200%]\\n\\q[B,x]", suffix });
        const page = try scriptPage(pool.allocator(), testGeometry(), script);
        try std.testing.expectEqual(1, page.runs.len);
        try std.testing.expectEqual(0, page.runs[0].label);
        try std.testing.expectEqual(left, page.runs[0].bounds.left);
        try std.testing.expectEqual(23, page.runs[0].bounds.top);
    }
}

test "script typography realigns the current row including links, resets on intentional breaks, and centers after indent" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const page = try scriptPage(pool.allocator(), testGeometry(),
        \\\_qA\q[B,OnB]\f[align,right]C\nD\_l[4,20]\f[align,center]\q[E,OnE]\_l[2,30]F\f[align,right]
    );
    try std.testing.expectEqual(6, page.runs.len);
    try std.testing.expectEqual(9, page.runs[0].bounds.left);
    try std.testing.expectEqual(m.Rect{ .left = 13, .right = 17, .top = 5, .bottom = 15 }, page.runs[1].bounds);
    try std.testing.expectEqual(0, page.runs[1].label);
    try std.testing.expectEqual(21, page.runs[2].bounds.right);
    try std.testing.expectEqual(3, page.runs[3].bounds.left);
    try std.testing.expectEqual(12, page.runs[4].bounds.left);
    try std.testing.expectEqual(1, page.runs[4].label);
    try std.testing.expectEqual(21, page.runs[5].bounds.right);
}

test "script typography no wrap clips overflow without eating a forced break or the next compact link" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    var geo = testGeometry();
    geo.valid.right = geo.wrap;
    const page = try scriptPage(pool.allocator(), geo,
        \\\_qA\_nBCDEFGHIJKLMNOP\q[H,Hidden]\n[half]JKLMN\_n\q[Z,Visible]\n\f[align,right]12345
    );
    try std.testing.expectEqual(4, page.lines);
    try std.testing.expectEqual(6, page.runs.len);
    try std.testing.expectEqual(10, page.runs[2].bounds.top);
    try std.testing.expectEqualStrings("Z", page.runs[3].text);
    try std.testing.expectEqual(1, page.runs[3].label);
    try std.testing.expectEqual(10, page.runs[3].bounds.top);
    try std.testing.expectEqual(21, page.runs[4].bounds.right);
    try std.testing.expectEqual(21, page.runs[5].bounds.right);
}

test "script typography vertical alignment repositions earlier runs, survives moves and breaks, and resets independently" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    var geo = testGeometry();
    geo.valid.bottom = 100;
    const page = try scriptPage(pool.allocator(), geo,
        \\\_q\q[A,x]\f[height,18]B\f[valign,top]\nC\f[height,default]D\_l[0,40]E\f[height,18]F\f[valign,center]\nG\f[default]H
    );
    try std.testing.expectEqual(8, page.runs.len);
    try std.testing.expectEqual(5, page.runs[0].bounds.top);
    try std.testing.expectEqual(25, page.runs[3].bounds.top);
    try std.testing.expectEqual(50, page.runs[4].bounds.top);
    try std.testing.expectEqual(65, page.runs[7].bounds.top);
}

test "shaped line widths, soft word breaks and multiline label identity" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    const page = try layout(arena.allocator(), testGeometry(), .{
        .text = "AV  blue",
        .labels = &.{ .{ .text = "あいう" }, .{ .text = "OK", .kind = .anchor } },
    }, &face, 0);
    try std.testing.expectEqual(5, page.lines);
    try std.testing.expectEqual(5, page.runs.len);
    try std.testing.expectEqualStrings("AV", page.runs[0].text);
    try std.testing.expectEqual(m.Rect{ .left = 3, .top = 5, .right = 10, .bottom = 15 }, page.runs[0].bounds);
    try std.testing.expectEqualStrings("blue", page.runs[1].text);
    try std.testing.expectEqual(null, page.runs[1].label);
    try std.testing.expectEqualStrings("あい", page.runs[2].text);
    try std.testing.expectEqualStrings("う", page.runs[3].text);
    try std.testing.expectEqual(@as(?u32, 0), page.runs[3].label);
    try std.testing.expectEqual(@as(?u32, 1), page.runs[4].label);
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
    try std.testing.expectEqual(2, page.lines);
    try std.testing.expectEqual(6, page.runs.len);
    for (page.runs, [_]?u32{ null, 1, null, 0, 0, null }, [_]Bytes{ "A", "𠮷", "B", "あ", "い", "Z" }) |run, label, text| {
        try std.testing.expectEqualStrings(text, run.text);
        try std.testing.expectEqual(label, run.label);
    }
    try std.testing.expectEqual(m.Rect{ .left = 7, .top = 5, .right = 17, .bottom = 15 }, page.runs[1].bounds);
    try std.testing.expectEqual(m.Rect{ .left = 3, .top = 15, .right = 13, .bottom = 25 }, page.runs[4].bounds);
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
    try std.testing.expectEqual(5, page.runs[0].bounds.top);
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
    geo.wrap = 18;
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
    try std.testing.expectEqual(m.Rect{ .left = 33, .top = 5, .right = 43, .bottom = 13 }, page.runs[0].bounds);
    try std.testing.expectEqual(23, page.runs[2].bounds.left);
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

test "Balloon scrolling reclaims the initial top inset only after the first row" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.origin.y = 25;
    geo.valid.bottom = 45;
    for ([_][]const t.Span{ &.{}, &.{.{ .start = 1, .end = 2, .layout = .{ .newline = 100 } }} }) |spans| {
        var opt: m.Options = .{ .text = "A\nB\nC\nD\nE", .spans = spans };
        const top = try layout(arena.allocator(), geo, opt, &face, 0);
        try std.testing.expectEqual(2, top.visible);
        try std.testing.expectEqual(25, top.runs[0].bounds.top);
        opt.scroll = std.math.maxInt(u32);
        const end = try layout(arena.allocator(), geo, opt, &face, 0);
        try std.testing.expectEqual(1, end.first);
        try std.testing.expectEqual(4, end.visible);
        try std.testing.expectEqual(5, end.runs[0].bounds.top);
        try std.testing.expectEqualStrings("B", end.runs[0].text);
    }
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

test "vertical wordwrappoint uses em advances along the column and leading only between columns" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    var face: TestFace = .{ .line_height = 14 };
    var geo = testGeometry();
    geo.vertical = true;
    geo.origin.x = 43;
    geo.wrap = 29; // 24px from the origin: a third 12px cell starts here.
    const text = "甲乙丙丁";
    for ([_][]const t.Span{ &.{}, &.{
        .{ .start = 0, .end = 0, .layout = .{ .alignment = .{ .horizontal = .left } } },
        .{ .start = 6, .end = text.len, .label = 0 },
    } }) |spans| {
        const page = try layout(pool.allocator(), geo, .{
            .text = text,
            .spans = spans,
            .labels = if (spans.len == 0) &.{} else &.{.{ .text = "丙丁" }},
        }, &face, 0);
        try std.testing.expectEqual(2, page.lines);
        try std.testing.expectEqual(4, page.runs.len);
        for (page.runs, [_]i32{ 5, 17, 29, 5 }, [_]i32{ 43, 43, 43, 29 }) |run, top, right| {
            try std.testing.expectEqual(m.Rect{ .left = right - 14, .right = right, .top = top, .bottom = top + 12 }, labelCell(run, true));
        }
    }
    geo.valid.bottom = 40;
    const clipped = try layout(pool.allocator(), geo, .{ .text = text }, &face, 0);
    try std.testing.expectEqual(5, clipped.runs[2].bounds.top);
}

test "vertical clusters wrap in one-cell columns without separating marks or variation selectors" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.vertical = true;
    geo.origin.x = 43;
    geo.wrap = 12;
    const page = try layout(arena.allocator(), geo, .{ .text = "は\u{3099}葛\u{e0100}e\u{301}Z" }, &face, 0);
    try std.testing.expectEqual(4, page.lines);
    try std.testing.expectEqual(4, page.runs.len);
    for (page.runs, [_]Bytes{ "は\u{3099}", "葛\u{e0100}", "e\u{301}", "Z" }, [_]i32{ 38, 28, 18, 8 }) |run, glyph, center| {
        try std.testing.expectEqualStrings(glyph, run.text);
        try std.testing.expectEqual(5, run.bounds.top);
        try std.testing.expectEqual(center, run.bounds.left + @divTrunc(run.bounds.width(), 2));
    }
}

test "rich vertical clusters align and advance a joined emoji link as one cell" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.vertical = true;
    geo.origin.x = 33;
    geo.wrap = 45;
    const kana = "は\u{3099}";
    const link = "\u{1f469}\u{1f3fd}\u{200d}\u{1f4bb}";
    const page = try layout(arena.allocator(), geo, .{
        .text = kana ++ link ++ "X",
        .spans = &.{
            .{ .start = 0, .end = 0, .layout = .{ .alignment = .{ .horizontal = .right } } },
            .{ .start = kana.len, .end = kana.len + link.len, .label = 0 },
        },
        .labels = &.{.{ .text = link }},
    }, &face, 0);
    try std.testing.expectEqual(1, page.lines);
    try std.testing.expectEqual(3, page.runs.len);
    for (page.runs, [_]Bytes{ kana, link, "X" }, [_]i32{ 21, 29, 37 }, [_]?u32{ null, 0, null }) |run, glyph, top, label| {
        try std.testing.expectEqualStrings(glyph, run.text);
        try std.testing.expectEqual(top, run.bounds.top);
        try std.testing.expectEqual(label, run.label);
    }
}

test "vertical clusters survive word-break backtracking and separator skipping" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.vertical = true;
    geo.origin.x = 43;
    geo.wrap = 20;
    const page = try layout(arena.allocator(), geo, .{ .text = "-\u{301}ab" }, &face, 0);
    try std.testing.expectEqual(3, page.runs.len);
    try std.testing.expectEqualStrings("-\u{301}", page.runs[0].text);
    try std.testing.expectEqualStrings("a", page.runs[1].text);
    try std.testing.expectEqual(5, page.runs[1].bounds.top);

    geo.wrap = 12;
    const spaces = try layout(arena.allocator(), geo, .{ .text = "a \u{301}b" }, &face, 0);
    try std.testing.expectEqual(3, spaces.runs.len);
    try std.testing.expectEqualStrings(" \u{301}", spaces.runs[1].text);
}

test "vertical text scrolls by right-to-left column and centers each upright glyph" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.vertical = true;
    geo.origin.x = 23;
    geo.wrap = 20;
    const page = try layout(arena.allocator(), geo, .{ .text = "あい字A\n𠮷", .scroll = 1 }, &face, 0);
    try std.testing.expectEqual(3, page.lines);
    try std.testing.expectEqual(2, page.visible);
    try std.testing.expectEqual(3, page.runs.len);
    try std.testing.expectEqualStrings("字", page.runs[0].text);
    try std.testing.expectEqual(m.Rect{ .left = 33, .top = 5, .right = 43, .bottom = 13 }, page.runs[0].bounds);
    try std.testing.expectEqual(m.Rect{ .left = 36, .top = 13, .right = 40, .bottom = 21 }, page.runs[1].bounds);
    try std.testing.expectEqualStrings("𠮷", page.runs[2].text);
    try std.testing.expectEqual(23, page.runs[2].bounds.left);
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
    const page = try layout(arena.allocator(), geo, .{ .text = "OK あいうabcd" }, &face, 0);
    try std.testing.expectEqual(2, page.lines);
    try std.testing.expectEqualStrings("OK あい", page.runs[0].text);
    try std.testing.expectEqualStrings("うabcd", page.runs[1].text);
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
    try std.testing.expectEqualStrings("abc", top.runs[0].text);
    try std.testing.expectEqual(11, top.runs[0].bounds.left);
    try std.testing.expectEqualStrings("defgh", top.runs[1].text);
    try std.testing.expectEqual(3, top.runs[1].bounds.left);

    const next = try layout(arena.allocator(), geo, .{ .text = text, .scroll = 1 }, &face, 8);
    try std.testing.expectEqual(1, next.first);
    try std.testing.expectEqualStrings("defgh", next.runs[0].text);
    try std.testing.expectEqual(3, next.runs[0].bounds.left);
    try std.testing.expectEqualStrings("i", next.runs[1].text);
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
    const narrow = try layout(arena.allocator(), geo, .{ .text = "字ab" }, &face, 19);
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
    geo.wrap = 18;
    const options: m.Options = .{ .labels = &.{.{ .text = "甲乙丙" }} };
    const page = try layout(arena.allocator(), geo, options, &face, 6);
    try std.testing.expectEqual(2, page.lines);
    try std.testing.expectEqual(11, page.runs[0].bounds.top);
    try std.testing.expectEqual(3, page.runs[1].bounds.left);
    try std.testing.expectEqual(5, page.runs[1].bounds.top);
    try std.testing.expectEqual(13, page.runs[2].bounds.top);

    const full = try layout(arena.allocator(), geo, options, &face, 14);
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
    geo.valid.right = geo.wrap;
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
    try std.testing.expectEqual(820, page.lines);
    try std.testing.expectEqualStrings("aZ", page.runs[0].text);
    try std.testing.expect(face.measured_bytes < text.len * 32);
}

test "rich cursor uses the active em, line spacing, original axes, and canvas center" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.wrap = geo.valid.right;
    const page = try layout(arena.allocator(), geo, .{
        .canvas = .{ .x = 60, .y = 80 },
        .text = "AV\u{fffc}𠮷\u{fffc}B\u{fffc}中",
        .spans = &.{
            .{ .start = 2, .end = 5, .style = .{ .height = 12 }, .layout = .{ .position = .{
                .x = .{ .value = -25, .unit = .percent, .relative = true },
                .y = .{ .value = 1.5, .unit = .lh },
            } } },
            .{ .start = 5, .end = 9, .label = 0 },
            .{ .start = 9, .end = 12, .layout = .{ .position = .{ .x = .{ .value = 0.5, .unit = .em } } } },
            .{ .start = 13, .end = 16, .layout = .{ .position = .{ .x = .{ .unit = .center }, .y = .{ .unit = .center } } } },
        },
        .labels = &.{.{ .text = "𠮷" }},
    }, &face, 0);
    try std.testing.expectEqual(4, page.runs.len);
    try std.testing.expectEqualStrings("𠮷", page.runs[1].text);
    try std.testing.expectEqual(@as(?u32, 1), page.runs[1].span);
    try std.testing.expectEqual(@as(?u32, 0), page.runs[1].label);
    try std.testing.expectEqual(m.Rect{ .left = 7, .top = 26, .right = 17, .bottom = 36 }, page.runs[1].bounds);
    try std.testing.expectEqual(m.Rect{ .left = 7, .top = 26, .right = 11, .bottom = 36 }, page.runs[2].bounds);
    try std.testing.expectEqual(m.Rect{ .left = 30, .top = 40, .right = 40, .bottom = 50 }, page.runs[3].bounds);
}

test "rich pure image link keeps scaled half-open edges even across the clip and wrap point" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bitmap = try @import("../surface/model.zig").Bitmap.init(a, 9, 6);
    var face: TestFace = .{};
    const page = try layout(a, testGeometry(), .{
        .text = "\u{fffc}\u{fffc}",
        .labels = &.{.{ .text = "" }},
        .spans = &.{
            .{ .start = 0, .end = 3, .layout = .{ .position = .{ .x = .{ .value = 32 }, .y = .{ .value = 5 } } } },
            .{ .start = 3, .end = 6, .label = 0, .layout = .{ .picture = .{ .path = "icon.png", .scaling = "150% 150%" } } },
        },
        .pictures = &.{ null, bitmap },
    }, &face, 0);
    try std.testing.expectEqual(1, page.runs.len);
    const run = page.runs[0];
    try std.testing.expectEqualStrings("", run.text);
    try std.testing.expectEqual(@as(?u32, 1), run.picture);
    try std.testing.expectEqual(@as(?u32, 1), run.span);
    try std.testing.expectEqual(@as(?u32, 0), run.label);
    try std.testing.expectEqual(m.Rect{ .left = 35, .top = 10, .right = 44, .bottom = 16 }, run.bounds);
}

test "inline images align to the text em without borrowing the gap before the next row" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const icon = try @import("../surface/model.zig").Bitmap.init(a, 8, 7);
    var face: TestFace = .{ .line_height = 14 };
    const Case = struct { alignment: t.TextAlignment, y: i32 };
    for ([_]Case{
        .{ .alignment = .{}, .y = 5 },
        .{ .alignment = .{ .vertical = .top }, .y = 5 },
        .{ .alignment = .{ .vertical = .center }, .y = 7 },
        .{ .alignment = .{ .vertical = .bottom }, .y = 10 },
    }) |case| {
        const page = try layout(a, testGeometry(), .{
            .text = "\u{fffc}A\nB",
            .spans = &.{
                .{ .start = 0, .end = 3, .label = 0, .layout = .{ .picture = .{ .path = "icon" } } },
                .{ .start = 4, .end = 4, .layout = .{ .alignment = case.alignment } },
            },
            .labels = &.{.{ .text = "" }},
            .pictures = &.{icon},
        }, &face, 0);
        try std.testing.expectEqual(3, page.runs.len);
        try std.testing.expectEqual(m.Rect{ .left = 3, .top = case.y, .right = 11, .bottom = case.y + 7 }, page.runs[0].bounds);
        try std.testing.expectEqual(0, page.runs[0].label);
        try std.testing.expectEqual(5, page.runs[1].bounds.top);
        try std.testing.expectEqual(19, page.runs[2].bounds.top);
    }
}

test "rich inline images advance the shaped pen, wrap, and set the row height; explicit images do not" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bitmap = try @import("../surface/model.zig").Bitmap.init(a, 8, 14);
    var face: TestFace = .{};
    const page = try layout(a, testGeometry(), .{
        .canvas = .{ .x = 60, .y = 80 },
        .text = "A\u{fffc}\u{fffc}V\u{fffc}字",
        .spans = &.{
            .{ .start = 1, .end = 4, .layout = .{ .picture = .{ .path = "a" } } },
            .{ .start = 4, .end = 7, .layout = .{ .picture = .{ .path = "b", .at = .{ .x = .{ .unit = .center }, .y = .{ .unit = .center } } } } },
            .{ .start = 8, .end = 11, .layout = .{ .picture = .{ .path = "c" } } },
        },
        .pictures = &.{ bitmap, bitmap, bitmap },
    }, &face, 0);
    try std.testing.expectEqual(6, page.runs.len);
    try std.testing.expectEqual(5, page.runs[0].bounds.top);
    try std.testing.expectEqual(m.Rect{ .left = 7, .top = 5, .right = 15, .bottom = 19 }, page.runs[1].bounds);
    try std.testing.expectEqual(m.Rect{ .left = 26, .top = 33, .right = 34, .bottom = 47 }, page.runs[2].bounds);
    try std.testing.expectEqual(15, page.runs[3].bounds.left);
    try std.testing.expectEqual(m.Rect{ .left = 3, .top = 19, .right = 11, .bottom = 33 }, page.runs[4].bounds);
    try std.testing.expectEqual(m.Rect{ .left = 11, .top = 19, .right = 21, .bottom = 29 }, page.runs[5].bounds);
}

test "rich scrolling follows physical rows through signed breaks and keeps fixed art stationary" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bitmap = try @import("../surface/model.zig").Bitmap.init(a, 5, 5);
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.valid.bottom = 25;
    var opt: m.Options = .{
        .text = "\u{fffc}\u{fffc}A\nB\nC\nD\nE",
        .spans = &.{
            .{ .start = 0, .end = 3, .layout = .{ .picture = .{ .path = "a", .at = .{}, .fixed = true } } },
            .{ .start = 3, .end = 6, .layout = .{ .picture = .{ .path = "b", .at = .{ .x = .{ .value = 12 }, .y = .{ .value = 15 } } } } },
            .{ .start = 7, .end = 8, .layout = .{ .newline = 50 } },
            .{ .start = 9, .end = 10, .layout = .{ .newline = 150 } },
            .{ .start = 11, .end = 12, .layout = .{ .newline = -100 } },
        },
        .pictures = &.{ bitmap, bitmap, null, null, null },
    };
    const top = try layout(a, geo, opt, &face, 0);
    try std.testing.expectEqual(4, top.lines);
    try std.testing.expectEqual(3, top.visible);
    try std.testing.expectEqual(5, top.runs.len);
    try std.testing.expectEqual(10, top.runs[3].bounds.top);
    try std.testing.expectEqualStrings("D", top.runs[4].text);
    try std.testing.expectEqual(15, top.runs[4].bounds.top);
    opt.scroll = std.math.maxInt(u32);
    const end = try layout(a, geo, opt, &face, 0);
    try std.testing.expectEqual(2, end.first);
    try std.testing.expectEqual(2, end.visible);
    try std.testing.expectEqual(5, end.runs[0].bounds.top);
    try std.testing.expectEqual(5, end.runs[1].bounds.top);
    try std.testing.expectEqual(12, end.runs[1].bounds.left);
    const last = end.runs[end.runs.len - 1];
    try std.testing.expectEqualStrings("E", last.text);
    try std.testing.expectEqual(15, last.bounds.top);
}

test "rich vertical text moves left by a line, advances by image height, then wraps upright" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const bitmap = try @import("../surface/model.zig").Bitmap.init(a, 6, 12);
    var face: TestFace = .{};
    var geo = testGeometry();
    geo.vertical = true;
    geo.origin.x = 33;
    geo.wrap = 24;
    const page = try layout(a, geo, .{
        .text = "甲\u{fffc}\u{fffc}A乙",
        .spans = &.{
            .{ .start = 3, .end = 6, .layout = .{ .position = .{ .x = .{ .value = -1, .unit = .lh, .relative = true }, .y = .{} } } },
            .{ .start = 6, .end = 9, .label = 0, .layout = .{ .picture = .{ .path = "a" } } },
            .{ .start = 9, .end = 13, .label = 0 },
        },
        .labels = &.{.{ .text = "A乙" }},
        .pictures = &.{ null, bitmap, null },
    }, &face, 0);
    try std.testing.expectEqual(4, page.runs.len);
    try std.testing.expectEqual(m.Rect{ .left = 17, .top = 5, .right = 23, .bottom = 17 }, page.runs[1].bounds);
    try std.testing.expectEqual(m.Rect{ .left = 16, .top = 17, .right = 20, .bottom = 25 }, page.runs[2].bounds);
    try std.testing.expectEqual(m.Rect{ .left = 3, .top = 5, .right = 13, .bottom = 13 }, page.runs[3].bounds);
    try std.testing.expectEqual(@as(?u32, 0), page.runs[3].label);
}

test "rich absent pictures leave no fake glyph or target, and controls cannot swallow ordinary text" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var face: TestFace = .{};
    var opt: m.Options = .{
        .text = "\u{fffc}字",
        .labels = &.{.{ .text = "" }},
        .spans = &.{.{ .start = 0, .end = 3, .label = 0, .layout = .{ .picture = .{ .path = "missing" } } }},
    };
    const page = try layout(arena.allocator(), testGeometry(), opt, &face, 0);
    try std.testing.expectEqual(1, page.runs.len);
    try std.testing.expectEqualStrings("字", page.runs[0].text);
    try std.testing.expectEqual(null, page.runs[0].label);
    try std.testing.expectEqual(3, page.runs[0].bounds.left);
    opt.text = "abc";
    try std.testing.expectError(error.InvalidSpan, layout(arena.allocator(), testGeometry(), opt, &face, 0));
}
