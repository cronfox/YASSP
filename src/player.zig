const std = @import("std");
const t = @import("live_types.zig");
const sakura = @import("sakura.zig");
const markup = @import("sakura/inline.zig");
const characters = @import("sakura/characters.zig");
const sync_object = @import("session/sync_wait.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const directives = @import("sakura/directives.zig");
const Settings = @import("settings.zig");
const Shell = @import("surface/model.zig").Shell;
const BalloonCaptions = @import("balloon/captions.zig");
const Trace = @import("runtime_log.zig").Trace;

const balloon = @import("balloon.zig");
const max_metadata = 256 * 1024;
const max_text = balloon.max_text;

pub fn scriptLimit(external: bool) usize {
    return if (external) 256 * 1024 else 2 * 1024 * 1024;
}

const Timing = struct {
    glyph_ms: u16,
    choice_seconds: u16,
    balloon_seconds: u16,

    fn from(settings: *const Settings) Timing {
        return .{
            .glyph_ms = settings.text_speed,
            .choice_seconds = settings.choice_timeout,
            .balloon_seconds = settings.balloon_timeout,
        };
    }
};

const initial_timing = Timing.from(&.{});

fn timeout(seconds: u16) ?u64 {
    return if (seconds == 0) null else @as(u64, seconds) * 1000;
}

fn is(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn arg(args: []const Bytes, index: usize) Bytes {
    return if (index < args.len) args[index] else "";
}

fn boolean(value: Bytes) ?bool {
    if (is(value, "true") or is(value, "1")) return true;
    if (is(value, "false") or is(value, "0")) return false;
    return null;
}

fn defaultPosition(value: Bytes) bool {
    return value.len == 0 or is(value, "default") or is(value, "reset");
}

fn balloonAxis(value: Bytes) ?t.BalloonPosition.Axis {
    const relative = std.mem.cutPrefix(u8, value, "@");
    const n = std.fmt.parseInt(i32, relative orelse value, 10) catch return null;
    if (@abs(n) > 1 << 20) return null;
    return .{ .value = n, .relative = relative != null };
}

fn duration(value: Bytes, default_seconds: u16, old: ?u64) ?u64 {
    if (value.len == 0 or is(value, "default")) return timeout(default_seconds);
    const ms = std.fmt.parseInt(i64, value, 10) catch return old;
    return if (ms > 0) @intCast(ms) else null;
}

fn speed(value: Bytes, normal: u64, current: u64) u64 {
    if (value.len == 0 or is(value, "default")) return normal;
    if (std.mem.endsWith(u8, value, "ms"))
        return @min(10_000, std.fmt.parseInt(u64, value[0 .. value.len - 2], 10) catch return current);
    if (std.mem.endsWith(u8, value, "%")) {
        const percent = std.fmt.parseInt(u64, value[0 .. value.len - 1], 10) catch return current;
        return @min(10_000, percent) * normal / 100;
    }
    const scale = std.fmt.parseFloat(f32, value) catch return current;
    return if (scale >= 0 and scale <= 100) @intFromFloat(@round(scale * @as(f32, @floatFromInt(normal)))) else current;
}

fn fontHeight(style: *t.Style, value: Bytes) void {
    if (value.len == 0) return;
    if (is(value, "default") or is(value, "disable")) {
        style.height = null;
        style.scale = 10000;
        style.delta = 0;
        style.disabled.height = is(value, "disable");
        return;
    }
    const relative = value[0] == '+' or value[0] == '-';
    const units = .{ .{ "%", 100.0, true }, .{ "em", 10000.0, true }, .{ "px", 1.0, false }, .{ "pt", 96.0 / 72.0, false }, .{ "", 1.0, false } };
    inline for (units) |unit| {
        if (std.mem.cutSuffix(u8, value, unit[0])) |raw| {
            const n = std.fmt.parseFloat(f64, raw) catch return;
            if (!std.math.isFinite(n)) return;
            if (unit[2]) {
                style.height = null;
                style.delta = 0;
                style.scale = @intFromFloat(std.math.clamp(@round(n * unit[1]), 0, 5120000));
                style.disabled.height = false;
            } else {
                const px: i32 = @intFromFloat(std.math.clamp(@round(n * unit[1]), -32768, 32767));
                if (relative and style.height == null) {
                    style.delta +|= @intCast(px);
                } else {
                    const base: i32 = if (relative) style.height.? else 0;
                    style.height = @intCast(std.math.clamp(base + px, 1, 512));
                    style.delta = 0;
                    style.scale = 10000;
                    style.disabled.height = false;
                }
            }
            return;
        }
    }
}

const Header = struct { id: u64, explicit: bool, text: Bytes };

// Each program owns its token arena. Balloon state never borrows from these
// arenas: returning from an embed can release the entire program immediately.
const Program = struct {
    arena: std.heap.ArenaAllocator,
    source: Bytes,
    tokens: []const sakura.Token,
    trace: Trace = .{},
    pc: usize = 0,
    byte: usize = 0,
    parent_confidential: bool = false,
    parent_suppress_log: bool = false,
    header: ?Header = null,
    event_depth: u8 = 0,
    // A download's reply ends at its own terminator, unlike an ordinary
    // embed. On return the caller keeps its original SecurityLevel.
    web_parent_external: ?bool = null,
    // Only Session can attach a live selection epoch. It checks the name
    // again at command time; all unrelated external restrictions still apply.
    selected_audio: ?t.AudioReceipt = null,
    // The owner's profile forbids publication, but did not supply the
    // script or a private argument to the internal event.
    profile_only: bool = false,
    timed: bool = false,

    fn init(gpa: Allocator, source: Bytes, external: bool) !Program {
        if (source.len > scriptLimit(external)) return error.ScriptLimit;
        if (!std.unicode.utf8ValidateSlice(source)) return error.InvalidUtf8;
        const owned = try gpa.dupe(u8, source);
        errdefer gpa.free(owned);
        var arena = std.heap.ArenaAllocator.init(gpa);
        errdefer arena.deinit();
        const tokens = try sakura.parse(arena.allocator(), owned);
        return .{ .arena = arena, .source = owned, .tokens = tokens };
    }
};

// A link normally borrows its text directly. Only labels broken up by
// controls or pictures need joined storage. An image alone is a valid body.
const Caption = struct {
    offset: ?usize = null,
    joined: bool = false,

    fn contiguous(c: Caption, len: usize, start: usize) bool {
        return len == 0 or (!c.joined and c.offset.? + len == start);
    }
};

fn layoutTag(layout: ?t.Inline) ?std.meta.Tag(t.Inline) {
    return std.meta.activeTag(layout orelse return null);
}

fn movesCursor(layout: ?t.Inline) bool {
    const item = layout orelse return false;
    return item == .position and (item.position.x != null or item.position.y != null);
}

fn character(layout: ?t.Inline) bool {
    return switch (layout orelse return true) {
        .position, .alignment => false,
        .picture => |picture| picture.at == null,
        .newline => true,
    };
}

// Script order matters for \c, not the final XY positions or wrapping.
// A cursor move starts a line even if no text follows. Repeated LFs don't.
const Units = struct {
    text: Bytes,
    spans: []const t.Span,
    lines: bool,
    pos: usize = 0,

    const Range = struct {
        start: usize,
        end: usize,

        // A mark at a line boundary follows a newline, but precedes the
        // cursor move at the same byte offset. In the latter case it still
        // belongs to the row ending there, as does a final mark at EOF.
        fn ownsMark(self: Range, text: Bytes, at: usize) bool {
            if (at == self.start) return at == 0 or text[at - 1] == '\n';
            if (at == self.end) return text[at - 1] != '\n';
            return self.start < at and at < self.end;
        }
    };

    fn layout(it: *Units) ?t.Inline {
        while (it.spans.len != 0 and it.spans[0].end <= it.pos) it.spans = it.spans[1..];
        return if (it.spans.len != 0 and it.spans[0].start == it.pos) it.spans[0].layout else null;
    }

    fn next(it: *Units) ?Range {
        if (it.lines) {
            while (it.pos < it.text.len and it.text[it.pos] == '\n') it.pos += 1;
            if (it.pos == it.text.len) return null;
            const start = it.pos;
            while (it.pos < it.text.len) {
                if (it.text[it.pos] == '\n') {
                    it.pos += 1;
                    break;
                }
                if (it.pos != start and layoutTag(it.layout()) == .position) break;
                it.pos += std.unicode.utf8ByteSequenceLength(it.text[it.pos]) catch unreachable;
            }
            return .{ .start = start, .end = it.pos };
        }
        while (it.pos < it.text.len) {
            const start = it.pos;
            const count = character(it.layout());
            it.pos += std.unicode.utf8ByteSequenceLength(it.text[it.pos]) catch unreachable;
            if (count) return .{ .start = start, .end = it.pos };
        }
        return null;
    }

    fn range(units: Units, count: usize, offset: ?usize) ?Range {
        if (count == 0) return null;
        var it = units;
        const first = offset orelse blk: {
            var total: usize = 0;
            while (it.next() != null) total += 1;
            it = units;
            break :blk total -| count;
        };
        for (0..first) |_| _ = it.next() orelse return null;
        var result = it.next() orelse return null;
        if (offset == null) {
            result.end = units.text.len;
        } else {
            for (1..count) |_| result.end = (it.next() orelse break).end;
        }
        return result;
    }
};

const Scope = struct {
    id: u32,
    pose: i32,
    balloon: i32 = 0,
    balloon_fallbacks: std.ArrayList(u32) = .empty,
    fallback_revision: u64 = 0,
    balloon_position: t.BalloonPosition = .{},
    scaling: @import("desktop/scaling.zig").Transition = .{},
    desktop_alignment: ?t.DesktopAlignment = null,
    default_position: t.DefaultPosition = .{},
    alpha: u8 = 255,
    scroll_page: u64 = 0,
    speech: t.Speech = .{},
    marker: bool = false,
    decorations: BalloonCaptions = .{},
    header: ?Header = null,
    text: std.ArrayList(u8) = .empty,
    spans: std.ArrayList(t.Span) = .empty,
    links: std.ArrayList(t.Link) = .empty,
    link_revision: u64 = 0,
    next_choice_revision: u64 = 0,
    captions: std.ArrayList(Caption) = .empty,
    joined: std.ArrayList(u8) = .empty,
    position_bytes: usize = 0,
    // Null means no dialogue this step; zero is dialogue with muted lip sync.
    spoken: ?usize = null,
    metadata: std.heap.ArenaAllocator,
    style: t.Style = .{},
    alignment: t.TextAlignment = .{},
    markers: @import("sakura/link_style.zig").State = .{},
    active: ?u32 = null,

    fn init(gpa: Allocator, id: u32, pose: i32) Scope {
        return .{ .id = id, .pose = pose, .metadata = .init(gpa) };
    }

    fn deinit(s: *Scope, gpa: Allocator) void {
        s.decorations.deinit(gpa);
        if (s.header) |header| gpa.free(header.text);
        s.balloon_fallbacks.deinit(gpa);
        s.metadata.deinit();
        s.text.deinit(gpa);
        s.spans.deinit(gpa);
        s.links.deinit(gpa);
        s.captions.deinit(gpa);
        s.joined.deinit(gpa);
    }

    fn replaceFallbacks(s: *Scope, gpa: Allocator, next: std.ArrayList(u32)) bool {
        if (std.mem.eql(u32, s.balloon_fallbacks.items, next.items)) {
            var unused = next;
            unused.deinit(gpa);
            return false;
        }
        s.balloon_fallbacks.deinit(gpa);
        s.balloon_fallbacks = next;
        s.fallback_revision +%= 1;
        return true;
    }

    fn noteSpeech(s: *Scope, bytes: Bytes, lip_sync: bool) void {
        if (s.balloon < 0) return;
        const count = if (lip_sync) std.unicode.utf8CountCodepoints(bytes) catch 1 else 0;
        s.spoken = (s.spoken orelse 0) + count;
    }

    fn visible(s: *const Scope) bool {
        return s.balloon >= 0 and (s.text.items.len != s.position_bytes or s.marker or s.decorations.shown);
    }

    fn clear(s: *Scope) void {
        s.scroll_page +%= 1;
        s.speech = .{};
        s.text.clearRetainingCapacity();
        s.spans.clearRetainingCapacity();
        s.links.clearRetainingCapacity();
        s.next_choice_revision = 0;
        s.captions.clearRetainingCapacity();
        s.joined.clearRetainingCapacity();
        s.position_bytes = 0;
        s.marker = false;
        s.decorations.shown = false;
        s.active = null;
        s.style = .{};
        s.alignment = .{};
        s.markers = .{};
        _ = s.metadata.reset(.free_all);
    }

    fn clearText(s: *Scope, gpa: Allocator) !void {
        // \c erases the current balloon; unlike a page break it isn't a font reset.
        var style = s.style;
        const alignment = s.alignment;
        const palette = s.markers.current;
        var fresh = std.heap.ArenaAllocator.init(gpa);
        errdefer fresh.deinit();
        if (style.name) |name| style.name = try fresh.allocator().dupe(u8, name);
        // Visibility only controls repaint; even hidden choices may be
        // replaced before the next frame reaches the desktop.
        if (s.next_choice_revision != 0) s.link_revision +%= 1;
        s.clear();
        s.metadata = fresh;
        fresh = .init(gpa);
        s.style = style;
        s.markers = .{ .current = palette, .changed = true };
        try s.alignText(gpa, alignment, false);
    }

    fn shifted(pos: usize, from: usize, to: usize) usize {
        return pos - (@min(pos, to) -| from);
    }

    // Deletion can join rows or remove the command that set alignment.
    // Reconstruct the live state from the same boundaries the renderer sees.
    fn alignmentAt(text: Bytes, spans: []const t.Span) t.TextAlignment {
        var moved = false;
        var i = spans.len;
        while (i != 0) {
            i -= 1;
            const span = &spans[i];
            const item = span.layout orelse continue;
            if (item == .alignment) {
                var result = item.alignment;
                if (moved or std.mem.findAny(u8, text[span.start..], "\r\n") != null)
                    result.horizontal = .left;
                return result;
            }
            if (movesCursor(item)) moved = true;
        }
        return .{};
    }

    const RemovedMark = struct { index: usize, alignment: t.TextAlignment };

    fn carryVertical(s: *Scope, mark: RemovedMark, from: usize) void {
        var index = mark.index;
        var at = from;
        const spans = s.spans.items;
        // Apply inherited valign *after* a surviving move. Before it the
        // marker would retroactively move the previous, unrelated row.
        if (index < spans.len and spans[index].start == at and layoutTag(spans[index].layout) == .position) {
            at = spans[index].end;
            index += 1;
        } else if (at == s.text.items.len and at > 0 and s.text.items[at - 1] != '\n') {
            return;
        }
        if (index < spans.len and spans[index].start == at and layoutTag(spans[index].layout) == .alignment) return;
        var before = alignmentAt(s.text.items[0..at], spans[0..index]);
        if (before.vertical == mark.alignment.vertical) return;
        before.vertical = mark.alignment.vertical;
        // Removing at least one alignment span made room for this boundary.
        s.spans.insertAssumeCapacity(index, .{ .start = at, .end = at, .layout = .{ .alignment = before } });
    }

    fn erase(s: *Scope, gpa: Allocator, args: []const Bytes) !bool {
        if (args.len == 0) {
            const changed = s.visible();
            try s.clearText(gpa);
            return changed;
        }
        const count = if (arg(args, 1).len == 0) 1 else std.fmt.parseInt(usize, args[1], 10) catch return false;
        const offset = if (arg(args, 2).len == 0) null else std.fmt.parseInt(usize, args[2], 10) catch return false;
        const text = s.text.items;
        const units: Units = .{ .text = text, .spans = s.spans.items, .lines = is(args[0], "line") };
        const remove = units.range(count, offset) orelse return false;
        var from = remove.start;
        const to = remove.end;
        // A partial line edit must not leave an oversized ordinary page
        // which the renderer cannot accept. Character edits retain pen marks.
        if (units.lines and text.len - (to - from) > max_text) {
            for (s.spans.items) |*span| {
                if (layoutTag(span.layout) == .position and (span.start < from or span.start >= to)) break;
            } else return error.ScriptLimit;
        }
        // A character deletion leaves cursor moves and positioned art intact.
        var n: usize = 0;
        var removed_mark: ?RemovedMark = null;
        s.position_bytes = 0;
        s.marker = false;
        for (s.spans.items) |old| {
            if (units.lines and layoutTag(old.layout) == .alignment and remove.ownsMark(text, old.start)) {
                removed_mark = .{ .index = n, .alignment = old.layout.?.alignment };
                continue;
            }
            var span = old;
            if (!units.lines and old.start >= remove.start and old.start < to and !character(old.layout)) {
                std.mem.copyForwards(u8, text[from..], text[old.start..old.end]);
                span.start = from;
                from += old.end - old.start;
                span.end = from;
            } else {
                span.start = shifted(old.start, from, to);
                span.end = shifted(old.end, from, to);
                // Moving the span because unrelated text disappeared does not
                // change the choice. Removing any of its caption does.
                if (old.label) |index| {
                    if (span.end - span.start != old.end - old.start) s.links.items[index].revision = s.issueChoiceRevision();
                }
                if (span.start == span.end and layoutTag(span.layout) != .alignment) continue;
            }
            if (layoutTag(span.layout) == .position) s.position_bytes += span.end - span.start;
            if (layoutTag(span.layout) == .picture and span.layout.?.picture.balloon_marker) s.marker = true;
            s.spans.items[n] = span;
            n += 1;
        }
        s.spans.shrinkRetainingCapacity(n);
        std.mem.copyForwards(u8, text[from..], text[to..]);
        s.text.shrinkRetainingCapacity(text.len - (to - from));
        if (removed_mark) |mark| s.carryVertical(mark, from);
        s.alignment = alignmentAt(s.text.items, s.spans.items);
        if (s.text.items.len == 0 and s.active == null) {
            try s.clearText(gpa);
        } else {
            s.rebuildLinks();
        }
        return s.balloon >= 0;
    }

    fn spanLimit(positioned: bool) usize {
        return if (positioned) balloon.max_spans else 8192;
    }

    // A zero-byte boundary can move text even with no following glyph (e.g.
    // before a wait). Never put it in the UTF-8 buffer or a link caption.
    fn alignText(s: *Scope, gpa: Allocator, next: t.TextAlignment, local: bool) !void {
        if (std.meta.eql(next, s.alignment)) return;
        const at = s.text.items.len;
        if (s.spans.getLastOrNull()) |last| {
            if (last.start == at and layoutTag(last.layout) == .alignment) {
                s.spans.items[s.spans.items.len - 1].layout = .{ .alignment = next };
                s.alignment = next;
                return;
            }
        }
        if (s.spans.items.len >= spanLimit(local and s.position_bytes != 0)) return error.ScriptLimit;
        try s.spans.append(gpa, .{ .start = at, .end = at, .layout = .{ .alignment = next } });
        s.alignment = next;
    }

    fn font(s: *Scope, gpa: Allocator, args: []const Bytes, external: bool) !void {
        const key = args[0];
        const value = arg(args, 1);
        const disabled = is(value, "disable");
        if (is(key, "align") or is(key, "valign")) {
            var next = s.alignment;
            if (is(key, "align")) {
                next.horizontal = std.meta.stringToEnum(@TypeOf(next.horizontal), value) orelse return;
            } else {
                next.vertical = std.meta.stringToEnum(@TypeOf(next.vertical.?), value) orelse return;
            }
            try s.alignText(gpa, next, !external);
        } else if (is(key, "default") or is(key, "disable")) {
            s.markers = .{};
            s.style = .{ .no_wrap = s.style.no_wrap };
            if (is(key, "disable")) {
                inline for (comptime std.meta.fieldNames(@TypeOf(s.style.disabled))) |name| @field(s.style.disabled, name) = true;
                s.style.color = .disable;
                s.style.effects = .disabled;
            }
            try s.alignText(gpa, .{}, !external);
        } else if (std.mem.startsWith(u8, key, "cursor") or std.mem.startsWith(u8, key, "anchor")) {
            s.markers.set(key, args[1..]);
        } else if (is(key, "name")) {
            s.style.disabled.name = disabled;
            s.style.local_fonts = false;
            if (is(value, "default") or disabled or value.len == 0) {
                s.style.name = null;
            } else {
                if (s.metadata.queryCapacity() > max_metadata) return error.ScriptLimit;
                const name = if (args.len == 2 and is(s.style.name orelse "", value))
                    s.style.name.?
                else
                    try std.mem.join(s.metadata.allocator(), ",", args[1..]);
                if (name.len > 4096 or std.mem.findAny(u8, name, "\r\n\x00") != null) return;
                s.style.name = name;
                if (!external) {
                    var choices = std.mem.tokenizeScalar(u8, name, ',');
                    while (choices.next()) |choice| {
                        if (@import("balloon/inline/assets.zig").fontFile(std.mem.trim(u8, choice, " \t"))) {
                            s.style.local_fonts = true;
                            break;
                        }
                    }
                }
            }
        } else if (is(key, "height")) {
            fontHeight(&s.style, value);
        } else if (is(key, "color")) {
            const parsed = @import("sakura/font_color.zig").parse(args[1..]) orelse return;
            s.style.color = if (parsed == .default) null else parsed;
        } else if (is(key, "sub") or is(key, "sup")) {
            const baseline: @TypeOf(s.style.baseline) = if (is(key, "sub")) .sub else .sup;
            if (boolean(value) orelse false) {
                s.style.baseline = baseline;
            } else if (s.style.baseline == baseline and (disabled or is(value, "default") or boolean(value) != null)) {
                s.style.baseline = .normal;
            }
        } else {
            inline for (.{ "bold", "italic", "underline", "strike" }) |attribute| {
                if (is(key, attribute)) {
                    const flag = boolean(value);
                    if (flag == null and !disabled and !is(value, "default")) return;
                    @field(s.style, attribute) = flag;
                    @field(s.style.disabled, attribute) = disabled;
                }
            }
            s.style.effects.set(key, args[1..]);
        }
    }

    fn endLink(s: *Scope) void {
        if (s.active) |index| {
            if (s.captions.items[index].offset == null) {
                _ = s.links.pop();
                _ = s.captions.pop();
            }
            s.active = null;
        }
    }

    // The array index can be recycled during compaction. A new or edited
    // link must never inherit a previous occupant's pending input.
    fn issueChoiceRevision(s: *Scope) u64 {
        const revision = s.next_choice_revision;
        s.next_choice_revision +%= 1;
        return revision;
    }

    fn beginLink(s: *Scope, gpa: Allocator, target: t.Link) !void {
        s.endLink();
        if (s.links.items.len >= 4096 or s.metadata.queryCapacity() > max_metadata) return error.ScriptLimit;
        try s.links.ensureUnusedCapacity(gpa, 1);
        try s.captions.ensureUnusedCapacity(gpa, 1);
        const arena = s.metadata.allocator();
        var owned = target;
        owned.id = try arena.dupe(u8, target.id);
        const refs = try arena.alloc(Bytes, target.refs.len);
        for (refs, target.refs) |*copy, ref| copy.* = try arena.dupe(u8, ref);
        owned.refs = refs;
        owned.revision = s.issueChoiceRevision();
        s.active = @intCast(s.links.items.len);
        s.links.appendAssumeCapacity(owned);
        s.captions.appendAssumeCapacity(.{});
    }

    fn shownLinks(s: *const Scope) []const t.Link {
        const items = s.links.items;
        return if (items.len > 0 and s.captions.getLast().offset == null) items[0 .. items.len - 1] else items;
    }

    fn extendCaption(s: *Scope, index: u32, start: usize, end: usize, picture: bool) void {
        const caption = &s.captions.items[index];
        const label = &s.links.items[index].label;
        if (picture) {
            if (caption.offset == null) caption.offset = start;
        } else if (caption.contiguous(label.len, start)) {
            if (label.len == 0) caption.offset = start;
            label.* = s.text.items[caption.offset.?..end];
        } else {
            if (!caption.joined) {
                caption.joined = true;
                caption.offset = s.joined.items.len;
                s.joined.appendSliceAssumeCapacity(label.*);
            }
            s.joined.appendSliceAssumeCapacity(s.text.items[start..end]);
            label.* = s.joined.items[caption.offset.?..];
        }
    }

    // Surviving spans remain in link order. Deletion cannot introduce a
    // new gap in a label, so joined storage never needs to grow here.
    fn rebuildLinks(s: *Scope) void {
        s.joined.clearRetainingCapacity();
        var n: u32 = 0;
        var last: ?u32 = null;
        for (s.spans.items) |*span| {
            const old = span.label orelse continue;
            if (last != old) {
                last = old;
                s.links.items[n] = s.links.items[old];
                s.links.items[n].label = "";
                s.captions.items[n] = .{};
                n += 1;
            }
            span.label = n - 1;
            s.extendCaption(n - 1, span.start, span.end, layoutTag(span.layout) == .picture);
        }
        if (s.active) |index| {
            if (last != index) {
                s.links.items[n] = s.links.items[index];
                s.links.items[n].label = "";
                s.captions.items[n] = .{};
                n += 1;
            }
            s.active = n - 1;
        }
        s.links.shrinkRetainingCapacity(n);
        s.captions.shrinkRetainingCapacity(n);
    }

    fn rebind(s: *Scope, joined: bool) void {
        const text = if (joined) s.joined.items else s.text.items;
        for (s.links.items, s.captions.items) |*target, caption| {
            if (caption.joined != joined or target.label.len == 0) continue;
            target.label = text[caption.offset.?..][0..target.label.len];
        }
    }

    fn append(s: *Scope, gpa: Allocator, bytes: Bytes, layout: ?t.Inline, compact_choice: bool, owner: t.Speech, local: bool) !void {
        const tag = layoutTag(layout);
        const positioned = local and (tag == .position or s.position_bytes != 0);
        const limit: usize = if (positioned) balloon.max_positioned_text else max_text;
        if (bytes.len > limit -| s.text.items.len) return error.ScriptLimit;
        const start = s.text.items.len;
        const end = start + bytes.len;
        const label = if (tag == .position or is(bytes, "\n") or is(bytes, "\r")) null else s.active;
        const palette = if (label != null) try s.markers.snapshot(&s.metadata, max_metadata) else null;
        const rich = layout != null or label != null or !std.meta.eql(s.style, t.Style{});
        const last = s.spans.getLastOrNull();
        const merge = rich and layout == null and last != null and last.?.layout == null and
            last.?.end == start and last.?.label == label and last.?.link_palette == palette and std.meta.eql(last.?.style, s.style);
        if (rich and !merge) {
            if (s.spans.items.len >= spanLimit(positioned)) return error.ScriptLimit;
            try s.spans.ensureUnusedCapacity(gpa, 1);
        }
        if (label) |index| {
            const caption = s.captions.items[index];
            const len = s.links.items[index].label.len;
            if (tag != .picture and !caption.contiguous(len, start)) {
                const capacity = s.joined.capacity;
                try s.joined.ensureUnusedCapacity(gpa, bytes.len + if (caption.joined) 0 else len);
                if (capacity != s.joined.capacity) s.rebind(true);
            }
        }
        var owned = layout;
        if (tag == .picture) {
            if (s.metadata.queryCapacity() > max_metadata) return error.ScriptLimit;
            const img = &owned.?.picture;
            img.path = try s.metadata.allocator().dupe(u8, img.path);
            img.scaling = try s.metadata.allocator().dupe(u8, img.scaling);
        }
        const capacity = s.text.capacity;
        try s.text.appendSlice(gpa, bytes);
        if (capacity != s.text.capacity) s.rebind(false);
        if (label) |index| {
            if (s.captions.items[index].offset != null) s.links.items[index].revision = s.issueChoiceRevision();
            s.extendCaption(index, start, end, tag == .picture);
        }
        if (tag == .position) {
            s.position_bytes += bytes.len;
        } else {
            s.speech = owner;
        }
        if (tag == .picture and owned.?.picture.balloon_marker) s.marker = true;
        if (movesCursor(layout) or tag == .newline or std.mem.findAny(u8, bytes, "\r\n") != null)
            s.alignment.horizontal = .left;
        if (merge) {
            s.spans.items[s.spans.items.len - 1].end = end;
        } else if (rich) {
            s.spans.appendAssumeCapacity(.{
                .start = start,
                .end = end,
                .label = label,
                .compact_choice = compact_choice and label != null,
                .style = s.style,
                .link_palette = palette,
                .layout = owned,
            });
        }
    }
};

const RepaintLock = enum { unlocked, script, manual };

pub const Player = struct {
    gpa: Allocator,
    defaults: [2]i32,
    scopes: [t.max_scopes]Scope = undefined,
    count: usize = 0,
    current: usize = 0,
    sync: t.ScopeMask = 0,
    programs: [16]Program = undefined,
    background_trace: Trace = .{},
    final_trace: ?Trace = null,
    sync_pending: bool = false,
    web_depth: u8 = 0,
    reading: @import("voice.zig").Reading = .{},
    suppress_log: bool = false,
    voice_generation: ?u64 = null,
    depth: usize = 0,
    due: u64 = 0,
    epoch: u64 = 0,
    sync_wait: sync_object.Wait = .{},
    preferences: Timing = initial_timing,
    timing: Timing = initial_timing,
    glyph_ms: u64 = initial_timing.glyph_ms,
    quick: bool = false,
    seriko_talk: bool = true,
    noclear: bool = false,
    external: bool = false,
    biff: bool = false,
    shell_lock: RepaintLock = .unlocked,
    balloon_lock: RepaintLock = .unlocked,
    autoscroll: bool = true,
    // Links may outlive the talk that created them through a \C continuation.
    confidential: bool = false,
    // A local script may contain a selected name without being external.
    private_audio: bool = false,
    clock_access: enum { none, query, compare, restricted } = .none,
    desktop_allowed: bool = false,
    wallpaper_script: bool = false,
    wallpaper_requested: bool = false,

    speech: t.Speech = .{},
    revision: u64 = 0,
    busy: bool = false,
    waiting: bool = false,
    critical: bool = false,
    no_break: bool = false,
    dialogue_mode: @import("session/dialogue_mode.zig").Mode = .normal,
    online_mode: bool = false,
    traffic: @import("balloon/traffic.zig") = .{},
    header_id: u64 = 0,
    choice_timeout: ?u64 = timeout(initial_timing.choice_seconds),
    balloon_timeout: ?u64 = timeout(initial_timing.balloon_seconds),
    keep_balloon: bool = false,
    source: Bytes = "",

    pub fn init(gpa: Allocator, primary: u32, partner: ?u32) Player {
        const pair: [2]i32 = .{ std.math.cast(i32, primary) orelse -1, if (partner) |id| std.math.cast(i32, id) orelse -1 else -1 };
        var p: Player = .{ .gpa = gpa, .defaults = pair, .count = if (partner == null) 1 else 2 };
        for (0..p.count) |i| p.scopes[i] = Scope.init(gpa, @intCast(i), pair[i]);
        return p;
    }

    /// Session attaches the producing exchange after installing a program.
    /// A web reply has already been trimmed to its executable prefix here.
    pub fn attachTrace(p: *Player, trace: Trace) void {
        const program = &p.programs[p.depth - 1];
        program.trace = trace;
        // A script started while capture was disabled has no exchange.
        // Turning it on mid-talk can still explain the next blocking tag.
        if (program.trace.journal == null) program.trace.journal = p.background_trace.journal;
        if (!program.trace.verbose()) return;
        const web = program.web_parent_external != null;
        program.trace.log(.verbose, .player, "program.parsed", "depth={d} parent_exchange={d} web={} external={} bytes={d} tokens={d}", .{
            p.depth, if (p.depth > 1) p.programs[p.depth - 2].trace.exchange else 0, web, p.external, program.source.len, program.tokens.len,
        });
    }

    /// A step can return through several callers or terminate the whole
    /// stack. The terminating exchange owns the effect and last publication.
    pub fn currentTrace(p: *const Player) Trace {
        if (p.depth != 0) return p.programs[p.depth - 1].trace;
        return p.final_trace orelse p.background_trace;
    }

    /// Snapshot these only at start: even a later reset or embed in the
    /// current talk must keep using that talk's original timing.
    pub fn configure(p: *Player, settings: *const Settings) void {
        p.preferences = .from(settings);
    }

    pub fn deinit(p: *Player) void {
        p.stop();
        p.reading.pending.deinit(p.gpa);
        p.gpa.free(p.source);
        for (p.scopes[0..p.count]) |*s| s.deinit(p.gpa);
        p.* = undefined;
    }

    fn index(p: *const Player, scope: u32) ?usize {
        for (p.scopes[0..p.count], 0..) |s, i| if (s.id == scope) return i;
        return null;
    }

    fn defaultPose(p: *const Player, scope: u32) i32 {
        return if (scope < 2) p.defaults[scope] else -1;
    }

    fn slot(p: *Player, scope: u32) !usize {
        if (p.index(scope)) |i| return i;
        if (p.count == t.max_scopes) return error.ScriptLimit;
        const i = p.count;
        p.scopes[i] = Scope.init(p.gpa, scope, p.defaultPose(scope));
        p.count += 1;
        return i;
    }

    pub fn ensureScope(p: *Player, scope: u32) !void {
        _ = try p.slot(scope);
    }

    pub fn surface(p: *const Player, scope: u32) ?i32 {
        return p.scopes[p.index(scope) orelse return null].pose;
    }

    pub fn surfaces(p: *const Player) [2]i32 {
        return .{ p.scopes[0].pose, p.surface(1) orelse -1 };
    }

    pub fn setSurface(p: *Player, scope: u32, id: i32) !void {
        const s = &p.scopes[try p.slot(scope)];
        if (s.pose != id) {
            p.currentTrace().log(.verbose, .player, "surface.change", "scope={d} from={d} to={d}", .{ scope, s.pose, id });
            s.pose = id;
            p.revision +%= 1;
        }
    }

    pub fn setBalloon(p: *Player, scope: u32, id: i32) !void {
        try p.selectBalloon(scope, id, .{ .remaining = &.{} });
    }

    fn selectBalloon(p: *Player, scope: u32, id: i32, options: sakura.Options) !void {
        if (id < -1) return;
        const i = try p.slot(scope);
        const s = &p.scopes[i];
        var next: std.ArrayList(u32) = .empty;
        errdefer next.deinit(p.gpa);
        var it = options;
        if (id >= 0) while (it.next()) |opt| {
            if (!is(opt.name, "fallback")) continue;
            const digits = opt.value orelse continue;
            if (std.mem.findNone(u8, digits, "0123456789") != null) continue;
            const candidate = std.fmt.parseUnsigned(u32, digits, 10) catch continue;
            if (candidate % 2 == 0) try next.append(p.gpa, candidate);
        };
        if (!s.replaceFallbacks(p.gpa, next) and s.balloon == id) return;
        p.currentTrace().log(.verbose, .player, "balloon.change", "scope={d} from={d} to={d}", .{ scope, s.balloon, id });
        if (id < 0 and s.shownLinks().len != 0) s.link_revision +%= 1;
        if (s.text.items.len != s.position_bytes or s.marker or s.decorations.shown or (p.waiting and i == p.current) or
            (i == 0 and p.online_mode) or p.traffic.at(scope) != null) p.revision +%= 1;
        s.balloon = id;
    }

    fn clearHeader(p: *Player) void {
        for (p.scopes[0..p.count]) |*s| {
            const old = s.header orelse continue;
            p.gpa.free(old.text);
            s.header = null;
            p.revision +%= 1;
        }
    }

    pub fn attribute(p: *Player, sender: ?Bytes, marker: ?Bytes) !void {
        const program = &p.programs[p.depth - 1];
        for ([_]?Bytes{ marker, sender }, 0..) |candidate, i| {
            const label = candidate orelse continue;
            if (label.len == 0 or label.len > 4096 or std.mem.findAny(u8, label, "\r\n\x00") != null or !std.unicode.utf8ValidateSlice(label)) continue;
            const a = program.arena.allocator();
            p.header_id +%= 1;
            program.header = .{
                .id = p.header_id,
                .explicit = i == 0,
                .text = if (i == 0) try a.dupe(u8, label) else try a.print("from {s}", .{label}),
            };
            break;
        }
    }

    // A nested answer owns only the scopes it actually writes. Copy once on
    // first use, not per glyph: the program can return before the next paint.
    fn markSpeaker(p: *Player, s: *Scope) !void {
        var header = p.programs[p.depth - 1].header orelse return;
        if (s.header) |old| if (old.id == header.id) return;
        header.text = try p.gpa.dupe(u8, header.text);
        if (s.header) |old| p.gpa.free(old.text);
        s.header = header;
    }

    fn senderText(p: *const Player, s: *const Scope) ?Bytes {
        if (s.speech.serial == p.speech.serial) {
            if (s.header) |h| return if (h.explicit) h.text else s.decorations.sender orelse h.text;
        }
        return s.decorations.sender;
    }

    pub fn clearBalloonCaption(p: *Player, kind: BalloonCaptions.Kind) void {
        // Inbound traffic retires the script's custom caption. Only a
        // replacement talk can retire an active sender's attribution.
        for (p.scopes[0..p.count]) |*s| {
            if (s.decorations.clear(p.gpa, kind)) p.revision +%= 1;
        }
    }

    pub fn balloonVisible(p: *const Player, i: usize) bool {
        return p.hasContent(i) or (i == 0 and p.onlineVisible()) or
            (p.scopes[i].balloon >= 0 and p.traffic.at(p.scopes[i].id) != null);
    }

    fn hasContent(p: *const Player, i: usize) bool {
        const s = &p.scopes[i];
        return s.visible() or (s.balloon >= 0 and p.waiting and p.current == i);
    }

    // The switch survives clear/timeout, but isn't itself a new talk.
    fn onlineVisible(p: *const Player) bool {
        if (!p.online_mode or p.scopes[0].balloon < 0) return false;
        for (0..p.count) |i| if (p.hasContent(i)) return true;
        return false;
    }

    pub fn actors(p: *Player, arena: Allocator) ![]t.Actor {
        const result = try arena.alloc(t.Actor, p.count);
        for (result, p.scopes[0..p.count], 0..) |*item, *s, i| {
            const receiving = if (s.balloon >= 0) p.traffic.at(s.id) else null;
            const visible = receiving != null or p.balloonVisible(i);
            item.* = .{
                .scope = s.id,
                .surface = s.pose,
                // Hidden text can share an already presented partner's
                // token. A prompt drawn in its place isn't that speech.
                .speech = s.speech,
                .speech_hidden = !visible,
                .balloon = s.balloon,
                .balloon_fallbacks = s.balloon_fallbacks.items,
                .balloon_position = s.balloon_position,
                .scaling = s.scaling.current,
                .desktop_alignment = s.desktop_alignment,
                .default_position = s.default_position,
                .alpha = s.alpha,
                .scroll_page = s.scroll_page,
                .marker = s.marker,
                .balloon_sender = if (visible) p.senderText(s) else null,
                .balloon_number = if (!visible) null else if (receiving) |job|
                    try job.caption(arena) orelse s.decorations.number
                else
                    s.decorations.number,
                .online = receiving != null or (i == 0 and p.onlineVisible()),
                .wait = p.waiting and i == p.current,
                .text = if (s.text.items.len == s.position_bytes) "" else s.text.items,
                .spans = if (s.text.items.len == s.position_bytes) &.{} else s.spans.items,
                .links = s.shownLinks(),
                .link_revision = s.link_revision,
            };
        }
        return result;
    }

    pub fn linkRevision(p: *const Player, scope: u32) u64 {
        return p.scopes[p.index(scope) orelse return 0].link_revision;
    }

    pub fn link(p: *const Player, scope: u32, n: u32) ?t.Link {
        const s = &p.scopes[p.index(scope) orelse return null];
        const items = s.shownLinks();
        return if (s.visible() and n < items.len) items[n] else null;
    }

    /// Record the visit before delivering the callback: its response may
    /// replace this page or keep it with \C. Only this occurrence is visited.
    pub fn activateLink(p: *Player, scope: u32, n: u32) ?t.Link {
        const clicked = p.link(scope, n) orelse return null;
        p.currentTrace().log(.verbose, .player, "link.activate", "scope={d} index={d} anchor={} revision={d}", .{ scope, n, clicked.anchor, clicked.revision });
        if (clicked.anchor and !clicked.visited) {
            p.scopes[p.index(scope).?].links.items[n].visited = true;
            p.revision +%= 1;
        }
        return clicked;
    }

    pub fn hasBalloon(p: *const Player) bool {
        for (p.scopes[0..p.count]) |*s| if (s.visible()) return true;
        return false;
    }

    /// Count the original script only on interruption. While embedded, the
    /// outer cursor is already past the embedding tag, not in the child text.
    pub fn position(p: *const Player) usize {
        const root = &p.programs[0];
        if (p.depth == 0 or root.pc == root.tokens.len)
            return std.unicode.utf8CountCodepoints(p.source) catch unreachable;
        const token = root.tokens[root.pc];
        var offset = token.offset;
        if (token.raw.len == token.text.len) {
            offset += root.byte;
        } else {
            // Decoded text has one byte removed from each \\ or \% pair.
            for (0..root.byte) |_| offset += if (p.source[offset] == '\\') @as(usize, 2) else 1;
        }
        return std.unicode.utf8CountCodepoints(p.source[0..offset]) catch unreachable;
    }

    pub fn choices(p: *const Player) bool {
        for (p.scopes[0..p.count]) |*s| {
            if (!s.visible()) continue;
            for (s.shownLinks()) |l| if (!l.anchor) return true;
        }
        return false;
    }

    pub fn status(p: *const Player, arena: Allocator, displayed: ?[]const ?u32) !Bytes {
        var out: std.ArrayList(u8) = .empty;
        errdefer out.deinit(arena);
        if (p.busy) try out.appendSlice(arena, "talking,");
        if (p.critical) try out.appendSlice(arena, "timecritical,");
        if (p.no_break) try out.appendSlice(arena, "nouserbreak,");
        if (p.online_mode or p.traffic.update != null or p.traffic.downloading()) try out.appendSlice(arena, "online,");
        if (p.choices()) try out.appendSlice(arena, "choosing,");
        var first = true;
        for (p.scopes[0..p.count], 0..) |*s, i| {
            if (!p.balloonVisible(i)) continue;
            const id: u32 = if (displayed) |ids| ids[i] orelse continue else @intCast(s.balloon);
            try out.appendSlice(arena, if (first) "balloon(" else "/");
            try out.print(arena, "{d}={d}", .{ s.id, id & ~@as(u32, 1) });
            first = false;
        }
        if (!first) try out.append(arena, ')') else _ = out.pop();
        return out.toOwnedSlice(arena);
    }

    fn pop(p: *Player) void {
        p.depth -= 1;
        const top = &p.programs[p.depth];
        top.arena.deinit();
        // Retain the original source for the timeout event, not the token arena.
        if (p.depth > 0) p.gpa.free(top.source);
        if (top.web_parent_external) |external| {
            for (p.scopes[0..p.count]) |*s| s.endLink();
            p.external = external;
            p.web_depth -= 1;
        }
    }

    fn releaseScriptLocks(p: *Player) void {
        for ([_]*RepaintLock{ &p.shell_lock, &p.balloon_lock }) |lock| {
            if (lock.* != .script) continue;
            lock.* = .unlocked;
            p.revision +%= 1;
        }
    }

    /// SHIORI counts source characters, including tags and escapes. The
    /// playback cursor instead addresses decoded bytes inside a text token.
    pub fn interruption(p: *const Player) struct { script: Bytes, position: usize } {
        const program = &p.programs[p.depth - 1];
        var end = program.source.len;
        if (program.pc < program.tokens.len) {
            const token = program.tokens[program.pc];
            end = token.offset;
            if (token.text.len == token.raw.len) {
                end += program.byte;
            } else {
                for (0..program.byte) |_| {
                    if (program.source[end] == '\\') end += 1;
                    end += 1;
                }
            }
        }
        return .{ .script = program.source, .position = std.unicode.utf8CountCodepoints(program.source[0..end]) catch unreachable };
    }

    pub fn stop(p: *Player) void {
        p.reading.discard();
        p.complete(.stopped);
    }

    fn complete(p: *Player, reason: enum { finished, stopped }) void {
        if (p.depth != 0) {
            const top = &p.programs[p.depth - 1];
            p.final_trace = top.trace;
            top.trace.log(.verbose, .player, "program.end", "reason={t} depth={d} pc={d}/{d} revision={d}", .{ reason, p.depth, top.pc, top.tokens.len, p.revision });
        }
        p.sync_pending = false;
        p.sync_wait.cancel();
        p.releaseScriptLocks();
        p.reading.muted = false;
        p.clock_access = .none;
        while (p.depth > 0) p.pop();
        if (p.waiting and p.scopes[p.current].balloon >= 0) p.revision +%= 1;
        for (p.scopes[0..p.count]) |*s| {
            s.endLink();
            s.style = .{};
            s.markers = .{};
        }
        p.busy = false;
        p.waiting = false;
        p.critical = false;
        p.no_break = false;
        p.quick = false;
        p.seriko_talk = true;
        p.sync = 0;
        p.current = 0;
    }

    fn resetPage(p: *Player) void {
        for (p.scopes[0..p.count]) |*s| {
            if (s.visible()) p.revision +%= 1;
            s.clear();
        }
        p.current = 0;
    }

    pub fn clear(p: *Player) void {
        p.stop();
        p.final_trace = null;
        p.clearHeader();
        p.desktop_allowed = false;
        p.resetPage();
        p.gpa.free(p.source);
        p.source = "";
    }

    pub fn start(p: *Player, script: Bytes, external: bool, now: u64) !void {
        // The replacement may itself be a script: target in the old balloon.
        const program = try Program.init(p.gpa, script, external);
        p.stop();
        p.final_trace = null;
        p.clearHeader();
        p.gpa.free(p.source);
        if (program.tokens.len == 0 or !is(program.tokens[0].name, "C")) {
            p.resetPage();
            for (p.scopes[0..p.count]) |*s| {
                s.balloon = 0;
                _ = s.replaceFallbacks(p.gpa, .empty);
            }
        }
        for (p.scopes[0..p.count]) |*s| s.spoken = null;
        // A leading \C keeps each scope's previous owner until this
        // program actually appends dialogue, even across a repaint lock.
        p.speech = .{ .serial = p.speech.serial +% 1 };
        p.programs[0] = program;
        p.programs[0].trace = p.background_trace;
        p.depth = 1;
        p.source = program.source;
        p.busy = true;
        p.external = external;
        p.biff = false;
        p.suppress_log = false;
        p.confidential = false;
        p.private_audio = false;
        p.voice_generation = null;
        p.desktop_allowed = false;
        p.wallpaper_script = false;
        p.wallpaper_requested = false;
        p.due = now;
        p.epoch = now;
        p.timing = p.preferences;
        p.glyph_ms = p.timing.glyph_ms;
        p.choice_timeout = timeout(p.timing.choice_seconds);
        p.balloon_timeout = timeout(p.timing.balloon_seconds);
        p.keep_balloon = false;
    }

    // Only the current talk spends its request. Its later links still carry
    // the original eligibility into a new user-initiated talk.
    pub fn claimWallpaper(p: *Player) bool {
        if (!p.wallpaper_script or p.wallpaper_requested or p.external or p.biff) return false;
        p.wallpaper_requested = true;
        return true;
    }

    /// A web callback is its own reply: its terminator must not discard the
    /// script that waited for the request, or play anything after the end.
    pub fn webReply(p: *Player, script: Bytes, external: bool) !void {
        if (!p.busy or script.len == 0) return;
        const parent_external = p.external;
        try p.embed(script, external, false);
        for (p.scopes[0..p.count]) |*s| s.endLink();
        const reply = &p.programs[p.depth - 1];
        reply.web_parent_external = parent_external;
        p.web_depth += 1;
        for (reply.tokens, 0..) |token, i| {
            if (token.kind == .command and (is(token.name, "e") or is(token.name, "z"))) {
                reply.tokens = reply.tokens[0..i];
                break;
            }
        }
    }

    pub fn embed(p: *Player, script: Bytes, external: bool, restart: bool) !void {
        if (!p.busy or script.len == 0) return;
        if (!restart) {
            if (p.depth == p.programs.len) return error.ScriptLimit;
            var remaining = scriptLimit(p.external);
            for (p.programs[0..p.depth]) |program| remaining -|= program.source.len;
            if (script.len > remaining) return error.ScriptLimit;
        }
        const restricted = p.external or external;
        var program = try Program.init(p.gpa, script, restricted);
        program.trace = p.currentTrace();
        if (restart) {
            program.trace.log(.verbose, .player, "program.restart", "replaced_depth={d}", .{p.depth});
            p.sync_pending = false;
            p.sync_wait.cancel();
            p.releaseScriptLocks();
            p.reading.discard();
            p.reading.muted = false;
            p.clock_access = .none;
            while (p.depth > 0) p.pop();
            p.gpa.free(p.source);
            p.source = program.source;
        }
        p.external = restricted;
        if (p.external) p.reading.discard();
        p.programs[p.depth] = program;
        // A child can inherit a parent's header because the parent arena
        // stays pinned until all of its children have returned.
        if (p.depth != 0) p.programs[p.depth].header = p.programs[p.depth - 1].header;
        p.programs[p.depth].parent_confidential = p.confidential;
        p.programs[p.depth].parent_suppress_log = p.suppress_log;
        p.depth += 1;
    }

    pub fn advance(p: *Player, now: u64) void {
        if (!p.waiting) return;
        p.currentTrace().log(.verbose, .player, "page.advance", "scope={d} clear={}", .{ p.scopes[p.current].id, !p.noclear });
        if (p.scopes[p.current].balloon >= 0) p.revision +%= 1;
        p.waiting = false;
        if (!p.noclear) p.resetPage();
        p.speech.serial +%= 1;
        p.due = now;
        p.epoch = now;
    }

    fn write(p: *Player, bytes: Bytes, layout: ?t.Inline) !void {
        if (bytes.len == 0) return;
        if (!p.external and !p.confidential and (layout == null or bytes[0] == '\n')) try p.reading.append(p.gpa, bytes);
        var targets = p.targetMask();
        while (targets != 0) : (targets &= targets - 1) {
            const s = &p.scopes[@ctz(targets)];
            if (s.active) |link_index| {
                // An embedded response may add private or untrusted text to
                // a caption opened in a different program.
                const link_item = &s.links.items[link_index];
                link_item.confidential = link_item.confidential or p.confidential;
                link_item.suppress_log = link_item.suppress_log or p.suppress_log;
                link_item.external = link_item.external or p.external;
                link_item.desktop_allowed = link_item.desktop_allowed and p.desktop_allowed;
                link_item.wallpaper_script = link_item.wallpaper_script and p.wallpaper_script;
                const program = &p.programs[p.depth - 1];
                if (!std.meta.eql(link_item.selected_audio, program.selected_audio)) link_item.selected_audio = null;
                link_item.profile_only = link_item.profile_only and program.profile_only;
            }
            try s.append(p.gpa, bytes, layout, false, p.speech, !p.external and p.sync == 0);
            if (layoutTag(layout) != .position) try p.markSpeaker(s);
            if (layout == null and !is(bytes, "\n")) s.noteSpeech(bytes, p.seriko_talk);
            if (s.visible()) p.revision +%= 1;
        }
    }

    fn targetMask(p: *const Player) t.ScopeMask {
        return if (p.sync == 0) @as(t.ScopeMask, 1) << @intCast(p.current) else p.sync;
    }

    fn synchronize(p: *Player, args: []const Bytes) !void {
        if (args.len == 0 and p.sync != 0) {
            p.sync = 0;
            return;
        }
        var mask: t.ScopeMask = 0;
        const ids: []const Bytes = if (args.len == 0) &.{ "0", "1" } else args;
        for (ids) |value| {
            const id = std.fmt.parseInt(u32, value, 10) catch continue;
            mask |= @as(t.ScopeMask, 1) << @intCast(try p.slot(id));
        }
        p.sync = mask;
    }

    fn links(p: *Player, token: *const sakura.Token) !void {
        const args = token.args;
        const single = token.name[0] == 'q';
        const anchor = is(token.name, "_a");
        if (single and args.len >= 2 and !p.external and !p.confidential) try p.reading.append(p.gpa, args[@intFromBool(token.legacy_choice)]);
        var targets = p.targetMask();
        while (targets != 0) : (targets &= targets - 1) {
            const s = &p.scopes[@ctz(targets)];
            if (args.len == 0) {
                if (s.active) |link_index| p.currentTrace().log(.verbose, .player, "link.end", "scope={d} index={d}", .{ s.id, link_index });
                s.endLink();
                continue;
            }
            const id = if (single and !token.legacy_choice) args[1] else args[0];
            try s.beginLink(p.gpa, .{
                .label = "",
                .id = id,
                .refs = args[if (single) @as(usize, 2) else 1..],
                .anchor = anchor,
                .legacy = token.legacy_choice,
                .external = p.external,
                .biff = p.biff,
                .confidential = p.confidential,
                .suppress_log = p.suppress_log,
                .voice_generation = p.voice_generation,
                .desktop_allowed = p.desktop_allowed and !p.external,
                .wallpaper_script = p.wallpaper_script,
                .profile_only = p.programs[p.depth - 1].profile_only,
                .selected_audio = p.programs[p.depth - 1].selected_audio,
            });
            p.currentTrace().log(.verbose, .player, "link.begin", "scope={d} index={d} anchor={} inline={}", .{ s.id, s.active.?, anchor, single });
            if (single) {
                const label = args[@intFromBool(token.legacy_choice)];
                if (label.len != 0) {
                    try s.append(p.gpa, label, null, !token.legacy_choice, p.speech, !p.external and p.sync == 0);
                    try p.markSpeaker(s);
                    s.noteSpeech(label, p.seriko_talk);
                    if (s.visible()) p.revision +%= 1;
                }
                s.endLink();
            }
        }
        if (token.legacy_choice) try p.write("\n", null);
    }

    fn command(p: *Player, token: *const sakura.Token, defined_only: ?*const Shell) !?t.Effect {
        const s = &p.scopes[p.current];
        const name = token.name;
        const args = token.args;
        const first = arg(args, 0);
        if (is(name, "0") or is(name, "h")) {
            p.current = 0;
        } else if (is(name, "1") or is(name, "u")) {
            p.current = try p.slot(1);
        } else if (is(name, "p")) {
            if (args.len != 1 or std.mem.findScalar(u8, first, '_') != null) return null;
            p.current = try p.slot(std.fmt.parseUnsigned(u32, first, 10) catch return null);
        } else if (is(name, "s")) {
            if (first.len == 0) return null;
            var id = if (is(first, "default") or is(first, "reset")) p.defaultPose(s.id) else std.fmt.parseInt(i32, first, 10) catch {
                if (p.external) return null;
                return .{ .control = .{ .kind = .surface, .scope = s.id, .value = first, .args = args } };
            };
            // SSP uses the partner range for \s0…\s9 on every nonzero
            // scope. Bracketed IDs (including \s[0]) are absolute.
            if (s.id != 0 and token.raw.len == "\\s0".len) id += 10;
            if (id < -1 or (s.pose == id and (id == -1 or p.external))) return null;
            if (defined_only) |shell| if (id >= 0 and !shell.hasDefinition(@intCast(id))) return null;
            try p.setSurface(s.id, id);
            return .{ .control = .{ .kind = .surface, .scope = s.id, .number = @bitCast(id), .args = args } };
        } else if (is(name, "b")) {
            const id = if (is(first, "default") or is(first, "reset")) 0 else std.fmt.parseInt(i32, first, 10) catch return null;
            try p.selectBalloon(s.id, id, token.options());
        } else if (is(name, "n")) {
            try p.write("\n", markup.newline(first));
        } else if (is(name, "_l")) {
            const pos = markup.position(args) orelse return null;
            try p.write("\u{fffc}", .{ .position = pos });
        } else if (is(name, "_b")) {
            if (p.external) return null;
            const img = markup.picture(token) orelse return null;
            try p.write("\u{fffc}", .{ .picture = img });
        } else if (is(name, "c")) {
            if (try s.erase(p.gpa, args)) p.revision +%= 1;
        } else if (is(name, "f")) {
            const previous = s.alignment;
            try s.font(p.gpa, args, p.external);
            if (!std.meta.eql(previous, s.alignment) and s.visible()) p.revision +%= 1;
        } else if (is(name, "_n")) {
            s.style.no_wrap = !s.style.no_wrap;
        } else if (is(name, "__v")) {
            if (!p.external and !p.confidential) try p.reading.tag(p.gpa, args);
        } else if (is(name, "_q")) {
            p.quick = !p.quick;
        } else if (is(name, "_s")) {
            try p.synchronize(args);
        } else if (is(name, "w") or is(name, "_w")) {
            const ms = std.fmt.parseInt(u64, first, 10) catch return null;
            p.due +|= if (is(name, "w")) ms *| 50 else ms;
            if (ms > 0) p.programs[p.depth - 1].timed = true;
        } else if (is(name, "__w")) {
            if (is(first, "animation") and !p.external) {
                return animation(s.id, args, arg(args, 1));
            } else if (is(first, "clear")) {
                p.epoch = p.due;
            } else {
                const ms = std.fmt.parseInt(u64, first, 10) catch return null;
                const at = p.epoch +| ms;
                if (at > p.due) p.programs[p.depth - 1].timed = true;
                p.due = @max(p.due, at);
            }
        } else if (is(name, "x")) {
            p.waiting = true;
            p.noclear = is(first, "noclear");
            p.currentTrace().log(.verbose, .player, "wait.page", "scope={d} keep={}", .{ s.id, p.noclear });
            if (!s.visible()) s.speech = p.speech;
            try p.markSpeaker(s);
            if (s.balloon >= 0) p.revision +%= 1;
        } else if (is(name, "t")) {
            p.critical = true;
        } else if (name[0] == 'q' or is(name, "__q") or is(name, "_a")) {
            try p.links(token);
        } else if (is(name, "*")) {
            p.choice_timeout = null;
        } else if (is(name, "e") or is(name, "z")) {
            p.complete(.finished);
            return .finished;
        } else if (is(name, "!")) {
            if (is(first, "sound") and (!p.external or p.programs[p.depth - 1].selected_audio != null)) return .{ .sound = token };
            return p.bang(args);
        } else if ((is(name, "_v") or is(name, "_V")) and (!p.external or p.programs[p.depth - 1].selected_audio != null)) {
            return .{ .sound = token };
        } else if (is(name, "a")) {
            return .{ .directive = .{ .kind = .raise, .id = "OnAITalk", .external = p.external } };
        } else if (is(name, "6") and (!p.external or p.clock_access == .compare)) {
            return .{ .control = .{ .kind = .correct_sntp } };
        } else if (is(name, "7") and !p.external) {
            return .{ .control = .{ .kind = .query_sntp } };
        } else if (!p.external) {
            if (is(name, "-")) {
                p.stop();
                return .close;
            }
            if (is(name, "j") and args.len == 1) {
                if (@import("desktop/action.zig").Request.jump(first)) |request| return .{ .desktop_action = request };
            }
            if (is(name, "8")) return .{ .sound = token };
            if (is(name, "+") or is(name, "_+")) {
                return .{ .control = .{ .kind = .switch_ghost, .scope = s.id, .value = if (name.len == 1) "random" else "sequential" } };
            }
            if (is(name, "i")) return animation(s.id, args, first);
            if (is(name, "v")) return .{ .control = .{ .kind = .window_state, .value = "stayontop" } };
            if (s.id < 2 and (is(name, "4") or is(name, "5"))) return .{ .control = .{
                .kind = .move,
                .scope = s.id,
                .args = if (is(name, "4")) &.{"4"} else &.{"5"},
            } };
            if (is(name, "__c") or is(name, "__t")) return .{ .control = .{
                .kind = if (is(name, "__c")) .communicate else .teach,
                .scope = s.id,
            } };
        }
        return null;
    }

    fn positionBalloon(p: *Player, args: []const Bytes) void {
        const s = &p.scopes[p.current];
        var next = s.balloon_position;
        const value = arg(args, 2);
        if (is(args[1], "balloonmove")) {
            next.locked = is(args[0], "lock");
        } else if (is(args[1], "balloonalign")) {
            next.alignment = if (defaultPosition(value)) null else @import("balloon/positioning.zig").parseAlignment(value);
        } else {
            // Omitting X restores both axes. Omitting just Y uses the
            // descriptor/surface value, not the previous script's Y.
            const y = arg(args, 3);
            next.x = if (defaultPosition(value)) null else balloonAxis(value) orelse return;
            next.y = if (next.x == null or defaultPosition(y)) null else balloonAxis(y) orelse return;
        }
        if (std.meta.eql(next, s.balloon_position)) return;
        s.balloon_position = next;
        p.revision +%= 1;
    }

    fn bang(p: *Player, args: []const Bytes) !?t.Effect {
        if (try directives.parse(args, p.external)) |d| return .{ .directive = d };
        const s = &p.scopes[p.current];
        const verb = args[0];
        const subject = arg(args, 1);
        const value = arg(args, 2);
        if (is(verb, "quicksection") or is(verb, "quicksession")) {
            p.quick = if (args.len == 1) true else boolean(subject) orelse p.quick;
        } else if (is(verb, "*")) {
            try p.write("\u{fffc}", .{ .picture = .{ .path = "", .balloon_marker = true } });
        } else if (!p.external and is(verb, "set") and (is(subject, "balloonmarker") or is(subject, "balloonnum"))) {
            const kind: BalloonCaptions.Kind = if (is(subject, "balloonmarker")) .sender else .number;
            if (try s.decorations.set(p.gpa, kind, args[2..])) {
                if (s.speech.serial == 0) s.speech = p.speech;
                try p.markSpeaker(s);
                if (s.balloon >= 0) p.revision +%= 1;
            }
        } else if (is(verb, "set") and is(subject, "choicetimeout")) {
            p.choice_timeout = duration(value, p.timing.choice_seconds, p.choice_timeout);
        } else if (is(verb, "set") and is(subject, "balloontimeout")) {
            p.balloon_timeout = duration(value, p.timing.balloon_seconds, p.balloon_timeout);
            if (value.len == 0 or is(value, "default")) {
                p.keep_balloon = false;
            } else if (std.fmt.parseInt(i64, value, 10)) |ms| {
                p.keep_balloon = ms <= 0;
            } else |_| {}
        } else if (is(verb, "set") and is(subject, "balloonwait")) {
            p.glyph_ms = speed(value, p.timing.glyph_ms, p.glyph_ms);
        } else if (!p.external) {
            if (is(verb, "gamepad"))
                return .{ .control = .{ .kind = .gamepad, .args = args } };
            if (is(verb, "wait") and is(subject, "syncobject"))
                return .{ .sync_wait = sync_object.Request.parse(args[2..]) orelse return null };
            if (@import("session/script_archive.zig").Request.parse(args)) |r| return .{ .script_archive = r };
            if (@import("desktop/action.zig").Request.parse(args)) |request| return .{ .desktop_action = request };
            if (is(verb, "set") and is(subject, "serikotalk")) {
                p.seriko_talk = boolean(value) orelse p.seriko_talk;
                return null;
            }
            if (is(verb, "anim") and (is(subject, "stop") or is(subject, "pause") or is(subject, "resume") or is(subject, "clear") or is(subject, "offset")))
                return animation(s.id, args, value);
            if ((is(verb, "lock") or is(verb, "unlock")) and (is(subject, "repaint") or is(subject, "balloonrepaint"))) {
                const lock = if (is(subject, "repaint")) &p.shell_lock else &p.balloon_lock;
                // A second ordinary lock must not shorten a manual lock.
                const next: RepaintLock = if (is(verb, "unlock")) .unlocked else if (is(value, "manual") or lock.* == .manual) .manual else .script;
                if (lock.* != next) {
                    lock.* = next;
                    p.revision +%= 1;
                }
            } else if (is(verb, "set") and is(subject, "autoscroll")) {
                if (!is(value, "enable") and !is(value, "disable")) return null;
                const enabled = is(value, "enable");
                if (p.autoscroll != enabled) {
                    p.autoscroll = enabled;
                    p.revision +%= 1;
                }
            } else if ((is(verb, "set") and (is(subject, "balloonoffset") or is(subject, "balloonalign"))) or
                (is(subject, "balloonmove") and (is(verb, "lock") or is(verb, "unlock"))))
            {
                p.positionBalloon(args);
            } else if (is(verb, "set") and (is(subject, "alignmenttodesktop") or is(subject, "alignmentondesktop"))) {
                const next: ?t.DesktopAlignment = if (is(value, "default")) null else @import("surface/defaults.zig").alignment(value) orelse return null;
                if (s.desktop_alignment != next) {
                    s.desktop_alignment = next;
                    p.revision +%= 1;
                }
            } else if (is(verb, "set") and is(subject, "alpha")) {
                const percent = std.fmt.parseUnsigned(u8, value, 10) catch return null;
                if (percent > 100) return null;
                const alpha: u8 = @intCast((@as(u16, percent) * 255 + 50) / 100);
                if (s.alpha != alpha) {
                    s.alpha = alpha;
                    p.revision +%= 1;
                }
            } else if (is(subject, "onlinemode") and (is(verb, "enter") or is(verb, "leave"))) {
                const enable = is(verb, "enter");
                if (p.online_mode != enable) p.revision +%= 1;
                p.online_mode = enable;
            } else if (is(subject, "nouserbreakmode") and (is(verb, "enter") or is(verb, "leave"))) {
                p.no_break = is(verb, "enter");
            } else if (control(args, s.id)) |c| return .{ .control = c };
        }
        return null;
    }

    /// Run until an effect, a clock barrier or a page wait. A large script
    /// without any waits still yields periodically to the resident event loop.
    pub fn step(p: *Player, now: u64) !?t.Effect {
        return p.stepWithSurfaces(now, null, null);
    }

    const Frame = struct {
        motion: *@import("stage/motion.zig").Motion,
        dirty: *bool,
        speech_revision: u64,
        motion_now: u64,
        drew: *bool,
        restarted: bool,
    };

    fn traceToken(p: *const Player, program: *const Program, token: *const sakura.Token) void {
        if (!program.trace.verbose()) return;
        // Only catalog commands have a fixed spelling. Never print an
        // extension, a variable name, or the numeric suffix of legacy \q.
        const name: Bytes = switch (token.kind) {
            .command => if (token.name[0] == 'q') "q" else token.name,
            else => @tagName(token.kind),
        };
        const category = if (token.kind == .command) @import("sakura/catalog.zig").classify(name, token.args) else null;
        program.trace.log(.verbose, .player, "token", "pc={d}/{d} offset={d} scope={d} tag={s} kind={s}", .{
            program.pc, program.tokens.len, token.offset, p.scopes[p.current].id, if (category != null) name else @tagName(token.kind), if (category) |kind| @tagName(kind) else @tagName(token.kind),
        });
    }

    // Borrow only for this step: a yielded effect may replace the Shell.
    pub fn stepWithSurfaces(p: *Player, now: u64, defined_only: ?*const Shell, frame: ?Frame) !?t.Effect {
        return p.play(now, defined_only, frame) catch |err| {
            const program = &p.programs[p.depth - 1];
            program.trace.log(.err, .player, "step.failed", "error={t} depth={d} pc={d}/{d} scope={d}", .{ err, p.depth, program.pc, program.tokens.len, p.scopes[p.current].id });
            p.stop();
            return err;
        };
    }

    fn play(p: *Player, now: u64, defined_only: ?*const Shell, frame: ?Frame) !?t.Effect {
        const sync_result = p.sync_wait.poll();
        switch (sync_result) {
            .inactive => {},
            .pending => {
                if (!p.sync_pending) p.currentTrace().log(.verbose, .player, "wait.sync", "state=pending", .{});
                p.sync_pending = true;
                return null;
            },
            .signaled, .timed_out, .failed => {
                p.currentTrace().log(if (sync_result == .failed) .warning else .verbose, .player, "wait.sync", "state={t}", .{sync_result});
                p.sync_pending = false;
                p.due = now;
            },
        }
        var budget: usize = 2048;
        var instant: usize = 192 * 1024;
        while (p.busy and !p.waiting and p.due <= now and budget > 0 and instant > 0) : (instant -= 1) {
            const program = &p.programs[p.depth - 1];
            if (program.pc == program.tokens.len) {
                if (p.depth > 1) {
                    const callback = program.web_parent_external != null;
                    const caller = &p.programs[p.depth - 2];
                    program.trace.log(.verbose, .player, "program.return", "depth={d} caller_exchange={d} caller_pc={d}", .{ p.depth, caller.trace.exchange, caller.pc });
                    p.confidential = program.parent_confidential;
                    p.suppress_log = program.parent_suppress_log;
                    p.pop();
                    // The session must re-check a synchronous barrier before
                    // consuming even one token from the suspended program.
                    if (callback) return null;
                    continue;
                }
                p.complete(.finished);
                return .finished;
            }
            const token = &program.tokens[program.pc];
            // Never consume an overdue chain of timed replacements in one
            // turn. A control may already have flushed this pass's speech.
            if (frame) |live| {
                if (program.timed and p.depth == 1 and is(token.name, "!") and is(arg(token.args, 0), "embedrestart") and
                    (live.restarted or live.drew.* or live.speech_revision != p.revision))
                {
                    program.trace.log(.verbose, .player, "yield.restart", "offset={d} restarted={}", .{ token.offset, live.restarted });
                    break;
                }
            }
            // Pure animation triggers need no callback, new event arena or
            // intermediate snapshot. Keep the entire burst on one clock.
            // Speech can start or stop tracks. Yield its first following
            // trigger through the ordinary control path to preserve order.
            if (frame) |live| if (!p.external and live.speech_revision == p.revision) {
                if (token.numericAnimation()) |id| {
                    if (try live.motion.triggerVisual(p.scopes[p.current].id, id, live.motion_now)) {
                        p.traceToken(program, token);
                        live.dirty.* = true;
                        live.drew.* = true;
                        program.pc += 1;
                        continue;
                    }
                }
            };
            // Only cheap positioned text and its styling can extend the
            // normal quantum. All other commands retain the regular bound.
            if (frame == null or p.external or !p.quick or p.sync != 0 or
                !(token.kind == .text or is(token.name, "_l") or (is(token.name, "f") and is(arg(token.args, 0), "color"))))
                budget -= 1;
            var buf: [4]u8 = undefined;
            // A missing dictionary entry survives OnTranslate as literal text.
            const visible = if (!p.external and token.kind == .variable and std.meta.stringToEnum(@import("shiori/events.zig").Word, token.name) != null)
                token.raw
            else
                characters.text(token, &buf);
            if (visible) |text| {
                const cursor = program.byte;
                if (p.quick or p.glyph_ms == 0) {
                    program.byte = text.len;
                } else {
                    while (program.byte < text.len and p.due <= now) {
                        program.byte += std.unicode.utf8ByteSequenceLength(text[program.byte]) catch unreachable;
                        p.due +|= p.glyph_ms;
                    }
                }
                try p.write(text[cursor..program.byte], null);
                if (program.byte < text.len) {
                    if (cursor == 0 and token.kind == .text) program.trace.log(.verbose, .player, "wait.pacing", "offset={d} bytes={d}/{d} glyph_ms={d}", .{ token.offset, program.byte, text.len, p.glyph_ms });
                    break;
                }
                program.byte = 0;
            } else p.traceToken(program, token);
            program.pc += 1;
            if (visible == null and token.kind == .command) {
                const before = p.due;
                const prior_scope = p.current;
                if (try p.command(token, defined_only)) |effect| return effect;
                if (p.current != prior_scope) program.trace.log(.verbose, .player, "scope.change", "from={d} to={d}", .{ p.scopes[prior_scope].id, p.scopes[p.current].id });
                if (p.due > before) program.trace.log(.verbose, .player, "wait.clock", "delay_ms={d} remaining_ms={d} absolute={}", .{ p.due - before, p.due -| now, is(token.name, "__w") });
                // A late absolute wait still separates visual frames. Publish
                // before asking SHIORI for the next one, not after parsing it.
                if (frame) |live| {
                    if (p.due > before and is(token.name, "__w") and (live.drew.* or live.speech_revision != p.revision)) break;
                }
            }
        }
        if (budget == 0 or instant == 0) p.currentTrace().log(.verbose, .player, "yield.quantum", "pc={d} revision={d}", .{ p.programs[p.depth - 1].pc, p.revision });
        return null;
    }
};

fn animation(scope: u32, args: []const Bytes, value: Bytes) ?t.Effect {
    // Animation names (even "1_0") belong to the current surface. Do not
    // coerce them to a number before Motion has a chance to resolve them.
    if (value.len == 0) return null;
    return .{ .control = .{ .kind = .animation, .scope = scope, .value = value, .args = args } };
}

// `open,explorer` is the external file manager, not a resident Explorer list.
const explorer_targets = std.StaticStringMap(Bytes).initComptime(.{
    .{ "ghostexplorer", "ghost" },
    .{ "shellexplorer", "shell" },
    .{ "balloonexplorer", "balloon" },
    .{ "dressupexplorer", "dress" },
    .{ "headlinesensorexplorer", "headline" },
    .{ "pluginexplorer", "plugin" },
    .{ "calendarskinexplorer", "calendar_skin" },
    .{ "calendarpluginexplorer", "calendar_plugin" },
    .{ "calendar", "calendar" },
});

fn control(args: []const Bytes, scope: u32) ?t.Control {
    const verb = args[0];
    const subject = arg(args, 1);
    const value = arg(args, 2);
    var c: t.Control = .{ .kind = .none, .args = args, .scope = scope, .value = value };
    if (is(verb, "vanishbymyself")) return @import("ghost/vanish.zig").parse(args, scope);
    if (is(verb, "move") or is(verb, "moveasync")) {
        c.kind = .move;
    } else if ((is(verb, "set") or is(verb, "reset")) and (is(subject, "zorder") or is(subject, "sticky-window"))) {
        c.kind = .window_group;
    } else if ((is(verb, "bind") or is(verb, "bind-noevent")) and args.len >= 3) {
        c.kind = .bind;
        c.value = subject;
        c.number = std.fmt.parseInt(u32, arg(args, 3), 10) catch 0;
    } else if (is(verb, "change") and value.len != 0) {
        if (is(subject, "shell")) c.kind = .shell;
        if (is(subject, "balloon")) c.kind = .balloon;
        if (is(subject, "ghost")) c.kind = .switch_ghost;
    } else if (is(verb, "call") and is(subject, "ghost") and value.len != 0) {
        c.kind = .call_ghost;
    } else if (is(subject, "dialog") and (is(verb, "open") or is(verb, "close"))) {
        c.kind = .system_dialog;
    } else if (is(verb, "close") and (is(subject, "inputbox") or is(subject, "textareabox") or is(subject, "teachbox") or is(subject, "communicatebox"))) {
        c.kind = .close_input;
    } else if (is(verb, "open")) {
        if (std.meta.stringToEnum(@import("prompt/value.zig").Kind, subject)) |kind| c.kind = switch (kind) {
            .communicatebox => .communicate,
            .teachbox => .teach,
            else => .input,
        };
        if (is(subject, "messenger") and args.len == 2) c.kind = .messenger;
        if (is(subject, "addressbar") and args.len == 2) c.kind = .address_bar;
        if (is(subject, "configurationdialog") and args.len <= 3) c.kind = .settings;
        if (is(subject, "help") and args.len <= 3) c.kind = .settings_help;
        if (is(subject, "terms") and args.len == 2) c.kind = .ghost_terms;
        if (is(subject, "readme") and (args.len == 2 or (args.len == 4 and value.len != 0 and args[3].len != 0)))
            c.kind = .package_readme;
        if (is(subject, "aigraph")) return .{ .kind = .statistics, .graph = .ai };
        if (is(subject, "rateofusegraph")) return .{ .kind = .statistics, .graph = .ghost };
        if (is(subject, "rateofusegraphballoon")) return .{ .kind = .statistics, .graph = .balloon };
        if (args.len == 2 and (is(subject, "developer") or is(subject, "surfacetest") or is(subject, "shiorirequest"))) {
            c.kind = .open_inspector;
            c.value = subject;
        }
        if (explorer_targets.get(subject)) |target| {
            c.kind = .explorer;
            c.value = target;
        }
    } else if (is(subject, "property") and args.len >= 4 and value.len != 0) {
        if (is(verb, "get")) c.kind = .get_property;
        if (is(verb, "set")) c.kind = .set_property;
    } else if (is(verb, "set")) {
        if (is(subject, "windowstate") and (is(value, "stayontop") or is(value, "!stayontop") or is(value, "minimize")))
            c.kind = .window_state;
        if (is(subject, "shioridebugmode") and args.len == 3 and (is(value, "true") or is(value, "false"))) {
            c.kind = .shiori_debug;
            c.number = @intFromBool(is(value, "true"));
        }
        if (is(subject, "wallpaper")) c.kind = .wallpaper;
        if (is(subject, "tasktrayicon") or is(subject, "trayballoon")) c.kind = .tray;
        if (is(subject, "otherghosttalk")) c.kind = .other_talk;
        if (is(subject, "othersurfacechange")) c.kind = .other_surface;
        if (is(subject, "scaling") and args.len >= 3) c.kind = .shell_scale;
    } else if ((is(subject, "selectmode") or is(subject, "selectrect") or is(subject, "collisionmode")) and (is(verb, "enter") or is(verb, "leave"))) {
        // The OnSelectMode event entries spell the command selectrect.
        if (value.len != 0 and !is(value, "rect")) return null;
        c.kind = if (is(subject, "collisionmode")) .collision_mode else .select_mode;
        c.number = @intFromBool(is(verb, "enter"));
    } else if ((is(subject, "passivemode") or is(subject, "inductionmode")) and (is(verb, "enter") or is(verb, "leave"))) {
        c.kind = if (is(subject, "passivemode")) .passive else .induction;
        c.number = @intFromBool(is(verb, "enter"));
    } else if (is(verb, "reset") and is(subject, "position")) {
        c.kind = .reset;
        c.value = "";
    } else if (is(verb, "update") and is(subject, "platform") and args.len == 2) {
        c.kind = .request_upgrade;
    } else if (is(verb, "updatebymyself") or is(verb, "updateother") or (is(verb, "update") and !is(subject, "platform"))) {
        c.kind = .package_update;
    } else if (is(verb, "executesntp") and args.len == 1) {
        c.kind = .query_sntp;
    } else if (is(verb, "biff") and (args.len == 1 or (args.len == 2 and subject.len != 0))) {
        c.kind = .check_biff;
        c.value = subject;
    } else if (is(verb, "execute") and is(subject, "headline") and args.len == 3 and value.len != 0) {
        c.kind = .sense_headline;
    } else if (is(verb, "execute") and is(subject, "emptyrecyclebin") and args.len == 2) {
        c.kind = .empty_recycle_bin;
    } else if (is(verb, "execute") and @import("web/request.zig").handles(subject)) {
        c.kind = .web_request;
    } else if (is(verb, "execute") and is(subject, "install")) {
        c.kind = .script_install;
    } else if (is(verb, "execute") and (is(subject, "createnar") or is(subject, "createupdatedata") or is(subject, "dumpsurface"))) {
        c.kind = .asset_export;
    } else if (is(verb, "execute") and (is(subject, "resetwindowpos") or is(subject, "resetballoonpos"))) {
        c.kind = .reset;
        c.value = if (is(subject, "resetwindowpos")) "shell" else "balloon";
    } else if (is(verb, "reload") and is(subject, "aigraph")) {
        return .{ .kind = .statistics, .graph = .reload_ai };
    } else if (is(verb, "reload") or is(verb, "reloadsurface") or is(verb, "load") or is(verb, "unload")) {
        c.kind = .reload;
        c.value = subject;
    }
    return if (c.kind != .none) c else null;
}

const testing = std.testing;

fn present(value: anytype) !@typeInfo(@TypeOf(value)).optional.child {
    try testing.expect(value != null);
    return value.?;
}

fn expectStep(p: *Player, now: u64, comptime tag: std.meta.Tag(t.Effect)) !@FieldType(t.Effect, @tagName(tag)) {
    const effect = try present(try p.step(now));
    try testing.expectEqual(tag, std.meta.activeTag(effect));
    return @field(effect, @tagName(tag));
}

fn actor(p: *Player, scope: u32) !t.Actor {
    const list = try p.actors(testing.allocator);
    defer testing.allocator.free(list);
    for (list) |item| if (item.scope == scope) return item;
    return error.MissingActor;
}

test "player paces character references like text and keeps source and synchronized captions intact" {
    var p = Player.init(testing.allocator, 0, 10);
    defer p.deinit();
    p.configure(&.{ .text_speed = 10 });
    const script =
        \\\_s\__q[OnPick]\_m[0x41]\&[amp]\_u[8942]\&[fjlig]\__q\_s\e
    ;
    try p.start(script, false, 0);
    for ([_]Bytes{ "A", "A&", "A&⋮", "A&⋮f", "A&⋮fj" }, 0..) |text, i| {
        try testing.expect(try p.step(i * 10) == null);
        try testing.expectEqualStrings(text, (try actor(&p, 0)).text);
        try testing.expectEqualStrings(text, (try actor(&p, 1)).text);
    }
    try expectStep(&p, 50, .finished);
    try testing.expectEqualStrings("A&⋮fj", (try present(p.link(1, 0))).label);
    try testing.expectEqualStrings(script, p.source);
}

test "player skips malformed character references without truncation or extra waits" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start(
        \\\_m[128]\_m[-1]\_m[0x10041]\_u[0]\_u[0xd800]\_u[0x110000]\_u[4_1]\_u[0x]\_u[65,66]\&[amp;]\&[unknown]\&[#xDC00]\&[#9999999999999999999]\_q\_m[66]\_u[0x22EE]\_u[0x20000]\&[lt]\&[quot]\&[apos]\&[gt]\&[copy]\&[alpha]\&[Alpha]\&[#65]\&[#x42]
    , true, 0);
    try expectStep(&p, 0, .finished);
    try testing.expectEqualStrings("B⋮𠀀<\"'>©αΑAB", (try actor(&p, 0)).text);
}

test "player leaves decoded commands and both kinds of literal regions inert through expansion" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const script = try @import("sakura/translate.zig").expand(arena.allocator(),
        \\\_q\_m[92]![raise,Bad]\&[bsol]e\_u[37]username\_?\1\&[amp]\n%username\_?\_!\s2\e\_m[65]\_!%username
    , .{ .username = "End" });
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start(script, false, 0);
    try expectStep(&p, 0, .finished);
    try testing.expectEqualStrings(
        \\\![raise,Bad]\e%username\1\&[amp]\n%username\s2\e\_m[65]End
    , (try actor(&p, 0)).text);
    try testing.expect(p.surface(1) == null);
}

test "short surfaces use the partner range on nonzero scopes but bracketed IDs stay absolute" {
    var p = Player.init(testing.allocator, 0, 11);
    defer p.deinit();
    try p.start("\\1\\s0\\s[0]\\u\\s9\\p[1]\\s1\\0\\s2\\p[2]\\s2\\s[2]", false, 0);
    for ([_]u32{ 10, 0, 19, 11, 2, 12, 2 }, [_]u32{ 1, 1, 1, 1, 0, 2, 2 }) |pose, scope| {
        const change = try expectStep(&p, 0, .control);
        try testing.expectEqual(scope, change.scope);
        try testing.expectEqual(pose, change.number);
        try testing.expectEqual(@as(i32, @intCast(pose)), p.surface(scope).?);
    }
    try expectStep(&p, 0, .finished);
}

test "player keeps character references on the selected scope across short and bracketed surface changes" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start(
        \\\_qA\uB\hC\1D\p23\s17\&[amp]\p[12]\s[100]\_m[65]\p[2,3]\p[1_3]\_m[66]\s[-1]\0E
    , false, 0);
    const short = try expectStep(&p, 0, .control);
    try testing.expectEqual(.surface, short.kind);
    try testing.expectEqual(2, short.scope);
    try testing.expectEqual(11, short.number);
    const long = try expectStep(&p, 0, .control);
    try testing.expectEqual(12, long.scope);
    try testing.expectEqual(100, long.number);
    const hidden = try expectStep(&p, 0, .control);
    try testing.expectEqual(12, hidden.scope);
    try expectStep(&p, 0, .finished);
    try testing.expectEqual(-1, p.surface(12));
    try testing.expectEqualStrings("ACE", (try actor(&p, 0)).text);
    try testing.expectEqualStrings("BD", (try actor(&p, 1)).text);
    try testing.expectEqualStrings("37&", (try actor(&p, 2)).text);
    try testing.expectEqualStrings("AB", (try actor(&p, 12)).text);
}

test "player rejects a character reference that exceeds the remaining balloon bytes" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    const prefix: [max_text - 2]u8 = @splat('A');
    try p.start("\\_q" ++ prefix ++ "\\&[hellip]", false, 0);
    try testing.expectError(error.ScriptLimit, p.step(0));
    try testing.expectEqual(max_text - 2, (try actor(&p, 0)).text.len);
}

test "Balloon nested Marker updates only the scopes it speaks on, even after popping its program" {
    var p = Player.init(testing.allocator, 0, 10);
    defer p.deinit();
    try p.start("\\_q\\0A\\_w[5]\\0C", false, 0);
    try p.attribute("Clock", null);
    try testing.expect(try p.step(0) == null);
    try p.embed("\\1\\q[B,OnChoice]", false, false);
    try p.attribute(null, "Inner");
    try expectStep(&p, 5, .finished);
    const first = try actor(&p, 0);
    const second = try actor(&p, 1);
    try testing.expectEqualStrings("AC", first.text);
    try testing.expectEqualStrings("from Clock", first.balloon_sender orelse return error.MissingAttribution);
    try testing.expectEqualStrings("B", second.text);
    try testing.expectEqualStrings("Inner", second.balloon_sender orelse return error.MissingAttribution);
}

test "Balloon header attribution wins over a custom caption and only belongs to the speaking scope" {
    var p = Player.init(testing.allocator, 0, 10);
    defer p.deinit();
    try p.start("\\_q\\0A\\1\\![set,balloonmarker,local]B", false, 0);
    try p.attribute("Sender", "header");
    try expectStep(&p, 0, .finished);
    try testing.expectEqualStrings("header", (try actor(&p, 1)).balloon_sender.?);
    try p.start("\\C\\_q\\0C\\![set,balloonmarker,custom]\\_w[1]\\![set,balloonmarker,]", false, 1);
    try p.attribute("Sender", null);
    try testing.expect(try p.step(1) == null);
    try testing.expectEqualStrings("custom", (try actor(&p, 0)).balloon_sender.?);
    try testing.expectEqualStrings("local", (try actor(&p, 1)).balloon_sender.?);
    try expectStep(&p, 2, .finished);
    try testing.expectEqualStrings("from Sender", (try actor(&p, 0)).balloon_sender.?);
    p.clearBalloonCaption(.sender);
    try testing.expectEqualStrings("from Sender", (try actor(&p, 0)).balloon_sender.?);
    try testing.expect((try actor(&p, 1)).balloon_sender == null);
}

test "Balloon transfer-only scopes repaint immediately on hide and restore" {
    var p = Player.init(testing.allocator, 0, 10);
    defer p.deinit();
    try p.setBalloon(42, 0);
    p.traffic.http[0] = .{ .scope = 42 };
    const before = p.revision;
    try testing.expect((try actor(&p, 42)).online);
    try p.setBalloon(42, -1);
    try testing.expect(p.revision != before);
    try testing.expect(!(try actor(&p, 42)).online);
    const hidden = p.revision;
    try p.setBalloon(42, 2);
    try testing.expect(p.revision != hidden);
    try testing.expect((try actor(&p, 42)).online);
}

test "online mode follows live content across talks, never the selected speaker or the ordinary marker" {
    var p = Player.init(testing.allocator, 0, 10);
    defer p.deinit();
    try p.start("\\1\\![enter,onlinemode]\\![*]B", false, 0);
    try expectStep(&p, 500, .finished);
    const main = try actor(&p, 0);
    const partner = try actor(&p, 1);
    try testing.expect(main.online and !main.marker and main.text.len == 0);
    try testing.expect(partner.marker and !partner.online);
    const flags = try p.status(testing.allocator, null);
    defer testing.allocator.free(flags);
    try testing.expect(std.mem.find(u8, flags, "balloon(0=0/1=0)") != null);

    p.clear();
    try testing.expect(!(try actor(&p, 0)).online);
    try p.start("\\p[5]\\![leave,onlinemode]remote", true, 600);
    try expectStep(&p, 1500, .finished);
    try testing.expect((try actor(&p, 0)).online);
    try testing.expect(!(try actor(&p, 5)).online);
    try p.start("\\C\\0\\![*]\\1\\![leave,onlinemode]", false, 1600);
    try expectStep(&p, 1600, .finished);
    const left = try actor(&p, 0);
    try testing.expect(!left.online and left.marker);
    try p.start("\\![enter,onlinemode]remote", true, 1700);
    try expectStep(&p, 3000, .finished);
    try testing.expect(!(try actor(&p, 0)).online);
}

test "offline voice preserves visual glyphs and speaks alternate once across pauses and synchronized scopes" {
    var p = Player.init(testing.allocator, 0, 10);
    defer p.deinit();
    p.reading.enabled = true;
    p.configure(&.{ .text_speed = 0 });
    try p.start("A\\__v[disable]secret\\__v\\_s\\__v[alternate,\"さく,ら\"]桜\\x[noclear]子\\__v\\_s\\_u[33]\\q[OK,OnYes]\\e", false, 0);
    try testing.expect(try p.step(0) == null);
    try testing.expectEqualStrings("Asecret桜", (try actor(&p, 0)).text);
    try testing.expectEqualStrings("Aさく,ら", p.reading.pending.items);
    p.reading.discard();
    p.advance(10);
    try expectStep(&p, 10, .finished);
    try testing.expectEqualStrings("Asecret桜子!OK", (try actor(&p, 0)).text);
    try testing.expectEqualStrings("桜子", (try actor(&p, 1)).text);
    try testing.expectEqualStrings("!OK", p.reading.pending.items);
}

test "offline voice suppresses external and cancelled phrases without poisoning the next program" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    p.configure(&.{ .text_speed = 0 });
    try p.start("disabled", false, 0);
    try expectStep(&p, 0, .finished);
    try testing.expectEqualStrings("", p.reading.pending.items);
    p.reading.enabled = true;
    try p.start("before\\__v[disable]private\\x", false, 0);
    try testing.expect(try p.step(0) == null);
    try p.start("\\__v[alternate,attack]remote\\__vtext", true, 0);
    try expectStep(&p, 0, .finished);
    try testing.expectEqualStrings("", p.reading.pending.items);
    try p.start("local\\x", false, 0);
    try testing.expect(try p.step(0) == null);
    try testing.expectEqualStrings("local", p.reading.pending.items);
    p.stop();
    try testing.expectEqualStrings("", p.reading.pending.items);
}

test "player paces whole UTF-8 characters and stops at raise before the suffix" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    var input = "桜子\\w2\\![raise,Tick,,\"x,y\",]next".*;
    try p.start(&input, false, 1000);
    @memset(&input, 0);
    try testing.expect(try p.step(1000) == null);
    try testing.expectEqualStrings("桜", (try actor(&p, 0)).text);
    const first = p.revision;
    try testing.expect(try p.step(1039) == null);
    try testing.expectEqual(first, p.revision);
    try testing.expect(try p.step(1179) == null);
    try testing.expectEqualStrings("桜子", (try actor(&p, 0)).text);
    const d = try expectStep(&p, 1180, .directive);
    try testing.expectEqual(.raise, d.kind);
    try testing.expectEqualStrings("Tick", d.id);
    try testing.expectEqual(3, d.refs.len);
    try testing.expectEqualStrings("", d.refs[0]);
    try testing.expectEqualStrings("x,y", d.refs[1]);
    try testing.expectEqualStrings("", d.refs[2]);
    try testing.expectEqualStrings("桜子", (try actor(&p, 0)).text);
    try expectStep(&p, 2000, .finished);
    try testing.expectEqualStrings("桜子next", (try actor(&p, 0)).text);
    try testing.expect(try p.step(2000) == null);
}

test "both quick section spellings start explicitly, honor waits, then resume paced dialogue" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    p.configure(&.{ .text_speed = 40 });
    inline for (.{ "quicksection", "quicksession" }) |name| {
        try p.start("\\![" ++ name ++ "]AB\\![" ++ name ++ ",true]CD\\_w[20]EF\\![" ++ name ++ ",0]GH", false, 0);
        try testing.expect(try p.step(0) == null);
        try testing.expectEqualStrings("ABCD", (try actor(&p, 0)).text);
        try testing.expect(try p.step(20) == null);
        try testing.expectEqualStrings("ABCDEFG", (try actor(&p, 0)).text);
        try expectStep(&p, 100, .finished);
        try testing.expectEqualStrings("ABCDEFGH", (try actor(&p, 0)).text);
    }
}

test "player scales balloon waits from the talk's character delay, not the previous directive" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    p.configure(&.{ .text_speed = 60 });
    try p.start("A\\![set,balloonwait,7ms]B\\![set,balloonwait,50%]C\\![set,balloonwait,1.5]D\\![set,balloonwait,default]E", false, 0);
    for ([_]u64{ 59, 66, 96, 186, 246 }, 1..) |now, len| {
        try testing.expect(try p.step(now) == null);
        try testing.expectEqualStrings("ABCDE"[0..len], (try actor(&p, 0)).text);
    }
    try expectStep(&p, 247, .finished);
}

test "syncobject splits local scripts at the wait and never grants external scripts access" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    const script =
        \\\_qA\![wait,syncobject,"Local\桜,1",21]B\![wait,syncobject,y,0]C\![wait,syncobject,z]D\e
    ;
    try p.start(script, false, 0);
    const first = try expectStep(&p, 0, .sync_wait);
    try testing.expectEqualStrings("Local\\桜,1", first.name);
    try testing.expectEqual(21, first.timeout_ms);
    try testing.expectEqualStrings("A", (try actor(&p, 0)).text);
    try testing.expectEqual(0, (try expectStep(&p, 0, .sync_wait)).timeout_ms);
    try testing.expectEqual(0, (try expectStep(&p, 0, .sync_wait)).timeout_ms);
    try expectStep(&p, 0, .finished);

    try p.start(script, true, 0);
    try expectStep(&p, 0, .finished);
    try testing.expectEqualStrings("ABCD", (try actor(&p, 0)).text);
    try p.start("\\![wait,syncobject,,3]\\![wait,syncobject,x,-1]\\![wait,syncobject,x,1_0]\\![wait,syncobject,x\x00y]\\![wait,syncobject,x,18446744073709551616]\\e", false, 0);
    try expectStep(&p, 0, .finished);
}

test "player keeps explicit waits and timeouts even with immediate text and disabled expiry" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    p.configure(&.{ .text_speed = 0, .balloon_timeout = 0, .choice_timeout = 0 });
    try p.start("桜子\\_w[40]\\![set,balloonwait,9ms]AB\\![set,balloontimeout,42]\\![set,choicetimeout,51]", false, 0);
    try testing.expect(try p.step(0) == null);
    try testing.expectEqualStrings("桜子", (try actor(&p, 0)).text);
    try testing.expect(try p.step(48) == null);
    try testing.expectEqualStrings("桜子A", (try actor(&p, 0)).text);
    try expectStep(&p, 58, .finished);
    try testing.expectEqual(42, p.balloon_timeout);
    try testing.expectEqual(51, p.choice_timeout);

    try p.start("\\![set,balloontimeout,20]\\![set,balloontimeout,default]\\![set,choicetimeout,30]\\![set,choicetimeout]Now", false, 100);
    try expectStep(&p, 100, .finished);
    try testing.expect(p.balloon_timeout == null and p.choice_timeout == null);
}

test "player embeds inline, inherits the clock and font, and an embedded end cuts off every suffix" {
    var p = Player.init(testing.allocator, 0, 10);
    defer p.deinit();
    try p.start("\\_q\\u\\f[name,Example]A\\_w[15]\\![embed,More]D\\![embed,End]\\![raise,Wrong]", false, 10);
    try testing.expect(try p.step(24) == null);
    try testing.expectEqual(.embed, (try expectStep(&p, 25, .directive)).kind);
    try p.embed("\\__w[30]BC", false, false);
    try testing.expect(try p.step(39) == null);
    try testing.expectEqualStrings("End", (try expectStep(&p, 40, .directive)).id);
    try p.embed("E\\e\\![raise,AlsoWrong]", false, false);
    try expectStep(&p, 40, .finished);
    const a = try actor(&p, 1);
    try testing.expectEqualStrings("ABCDE", a.text);
    try testing.expectEqual(1, a.spans.len);
    try testing.expectEqualStrings("Example", try present(a.spans[0].style.name));
    try testing.expect(try p.step(50) == null);
}

test "player keeps styled choices, anchor targets and legacy ordering across page wait" {
    var p = Player.init(testing.allocator, 0, 10);
    defer p.deinit();
    try p.start(
        \\\_q\t\![enter,nouserbreakmode]\1\b2\_a[topic,,arg]日\_a\__q[OnX,,b]A\f[bold,1]\f[color,#123456]\f[height,28]本\__q\x[noclear]\q["a][b",Modern]\q[Legacy][Old]\*\zIgnored
    , false, 0);
    try testing.expect(try p.step(0) == null);
    try testing.expect(p.critical and p.no_break and p.busy and p.waiting and p.choices());
    const status = try p.status(testing.allocator, null);
    defer testing.allocator.free(status);
    for ([_]Bytes{ "talking", "timecritical", "nouserbreak", "choosing", "balloon(1=2)" }) |field| {
        try testing.expect(std.mem.find(u8, status, field) != null);
    }
    const a = try actor(&p, 1);
    try testing.expect(a.wait);
    try testing.expectEqualStrings("日A本", a.text);
    try testing.expectEqual(3, a.spans.len);
    try testing.expectEqual(2, a.links.len);
    try testing.expect(a.links[0].anchor);
    try testing.expectEqualStrings("日", a.links[0].label);
    try testing.expectEqualStrings("A本", (try present(p.link(1, 1))).label);
    try testing.expectEqual(2, a.links[1].refs.len);
    try testing.expectEqualStrings("", a.links[1].refs[0]);
    try testing.expectEqualStrings("b", a.links[1].refs[1]);
    try testing.expectEqual(1, a.spans[1].label);
    try testing.expectEqual(1, a.spans[2].label);
    try testing.expectEqual(4, a.spans[2].start);
    try testing.expectEqual(7, a.spans[2].end);
    try testing.expectEqual(true, a.spans[2].style.bold);
    try testing.expectEqual(0x123456, a.spans[2].style.color.?.rgb);
    try testing.expectEqual(28, a.spans[2].style.height);
    p.advance(5000);
    try expectStep(&p, 5000, .finished);
    try testing.expect(!p.critical and !p.no_break and !p.busy and !p.waiting);
    try testing.expectEqualStrings("日A本a][bOld\n", (try actor(&p, 1)).text);
    const modern = try present(p.link(1, 2));
    const old = try present(p.link(1, 3));
    try testing.expectEqualStrings("Modern", modern.id);
    try testing.expect(!modern.legacy);
    try testing.expectEqualStrings("Legacy", old.id);
    try testing.expect(old.legacy);
    try testing.expect(p.choice_timeout == null);
    try testing.expect(p.link(1, 4) == null);
    try testing.expect(p.link(2, 0) == null);
}

test "player resets the page epoch and current scope, but not quick mode" {
    var p = Player.init(testing.allocator, 0, 10);
    defer p.deinit();
    try p.start("\\_q\\_s[1,2]Both\\_s\\p2\\q[Yes,OnYes]\\x\\__w[10]Now", false, 0);
    try testing.expect(try p.step(0) == null);
    try testing.expectEqualStrings("Both", (try actor(&p, 1)).text);
    try testing.expectEqualStrings("BothYes", (try actor(&p, 2)).text);
    p.advance(3000);
    try testing.expect(!p.choices());
    try testing.expect(try p.step(3009) == null);
    try testing.expectEqualStrings("", (try actor(&p, 2)).text);
    try expectStep(&p, 3010, .finished);
    try testing.expectEqualStrings("Now", (try actor(&p, 0)).text);
}

test "Balloon captions support partial counts and cannot be overwritten by an external script" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\![set,balloonmarker,news]\\![set,balloonnum,x,,5]", false, 0);
    try expectStep(&p, 0, .finished);
    try testing.expectEqualStrings("x 0/5", (try actor(&p, 0)).balloon_number.?);
    try p.start("\\![set,balloonmarker,spoof]\\![set,balloonnum,other]A", true, 1);
    _ = try p.step(1);
    const a = try actor(&p, 0);
    try testing.expectEqualStrings("news", a.balloon_sender.?);
    try testing.expectEqualStrings("x 0/5", a.balloon_number.?);
    try p.start("\\![set,balloonnum,name,2,0]", false, 2);
    try expectStep(&p, 2, .finished);
    try testing.expectEqualStrings("name 2", (try actor(&p, 0)).balloon_number.?);
    try p.start("\\![set,balloonnum,name]", false, 3);
    try expectStep(&p, 3, .finished);
    try testing.expectEqualStrings("name", (try actor(&p, 0)).balloon_number.?);
    p.clear();
    try testing.expect((try actor(&p, 0)).balloon_number == null);
}

test "player replaces interrupted scripts, treats literal tags as text, and keeps anchors out of choosing" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\_q\\t\\q[old,OnOld]\\x\\![raise,Wrong]", false, 10);
    try testing.expect(try p.step(10) == null);
    try p.start("\\_q\\_!\\![raise,Inert]\\_!\\_a[help]Help\\_a\\![*]\\![set,balloontimeout,0]\\e", false, 11);
    try expectStep(&p, 11, .finished);
    try testing.expect(!p.choices() and !p.critical and !p.waiting);
    try testing.expect(p.balloon_timeout == null);
    const a = try actor(&p, 0);
    try testing.expectEqualStrings("\\![raise,Inert]Help\u{fffc}", a.text);
    try testing.expectEqual(1, a.links.len);
    try testing.expect(a.marker and a.links[0].anchor);
    try p.start("\\C\\_q!", false, 12);
    try expectStep(&p, 12, .finished);
    try testing.expectEqualStrings("\\![raise,Inert]Help\u{fffc}!", (try actor(&p, 0)).text);
    try testing.expectEqualStrings("help", (try present(p.link(0, 0))).id);
    p.clear();
    try testing.expectEqualStrings("", (try actor(&p, 0)).text);
    try testing.expect(p.link(0, 0) == null);
}

test "player hiding a balloon disables its existing choices until shown again" {
    var p = Player.init(testing.allocator, 0, 10);
    defer p.deinit();
    try p.start("\\1\\q[Yes,OnYes]\\e", false, 0);
    try expectStep(&p, 0, .finished);
    try testing.expect(p.choices());
    const before = p.revision;
    try p.setBalloon(1, -1);
    try testing.expect(p.revision != before);
    try testing.expect(!p.choices());
    try testing.expect(p.link(1, 0) == null);
    try p.setBalloon(1, 2);
    try testing.expectEqualStrings("OnYes", (try present(p.link(1, 0))).id);
    try testing.expectEqual(2, (try actor(&p, 1)).balloon);
}

test "player keeps balloon overrides on their scope across pages and scripts until reset" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start(
        \\\_q\p[4294967295]\![set,balloonoffset,@-20,+12]\![set,balloonalign,top]\![lock,balloonmove]One\x\p[4294967295]Two
    , false, 0);
    try testing.expect(try p.step(0) == null);
    p.advance(1);
    try expectStep(&p, 1, .finished);
    const scope = std.math.maxInt(u32);
    const position = t.BalloonPosition{
        .x = .{ .value = -20, .relative = true },
        .y = .{ .value = 12, .relative = false },
        .alignment = .center,
        .locked = true,
    };
    try testing.expectEqualDeep(position, (try actor(&p, scope)).balloon_position);
    try testing.expectEqualDeep(t.BalloonPosition{}, (try actor(&p, 0)).balloon_position);
    try p.start("\\p[4294967295]\\![set,balloonoffset,22,@bad]", false, 2);
    try expectStep(&p, 2, .finished);
    try testing.expectEqualDeep(position, (try actor(&p, scope)).balloon_position);

    try p.start("\\p[4294967295]\\![set,balloonoffset,-5,@+7]\\![set,balloonalign,none]\\![unlock,balloonmove]", false, 3);
    try expectStep(&p, 3, .finished);
    try testing.expectEqualDeep(t.BalloonPosition{
        .x = .{ .value = -5, .relative = false },
        .y = .{ .value = 7, .relative = true },
        .alignment = .none,
    }, (try actor(&p, scope)).balloon_position);
    try p.start("\\p[4294967295]\\![set,balloonoffset,0]\\![set,balloonalign]", false, 4);
    try expectStep(&p, 4, .finished);
    try testing.expectEqualDeep(t.BalloonPosition{ .x = .{ .value = 0, .relative = false } }, (try actor(&p, scope)).balloon_position);
    try p.start("\\p[4294967295]\\![set,balloonoffset,,19]", false, 5);
    try expectStep(&p, 5, .finished);
    try testing.expectEqualDeep(t.BalloonPosition{}, (try actor(&p, scope)).balloon_position);
}

test "player updates a visible balloon without new text and resets offsets independently of alignment" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\_qHello\\![set,balloonalign,bottom]\\![set,balloonoffset,2,8]", false, 0);
    try expectStep(&p, 0, .finished);
    const before = p.revision;
    try p.start("\\C\\![set,balloonoffset,default]", false, 1);
    try expectStep(&p, 1, .finished);
    try testing.expect(p.revision != before);
    try testing.expectEqualDeep(t.BalloonPosition{ .alignment = .bottom }, (try actor(&p, 0)).balloon_position);
    try p.start("\\C\\![set,balloonalign,reset]", false, 2);
    try expectStep(&p, 2, .finished);
    try testing.expectEqualDeep(t.BalloonPosition{}, (try actor(&p, 0)).balloon_position);
}

test "player forwards full scoped moves and distinct position resets only for internal scripts" {
    var p = Player.init(testing.allocator, 0, 10);
    defer p.deinit();
    const script =
        \\\1\![move,--X=-100,--base=me,--time=50]\![moveasync,cancel]\![execute,resetballoonpos]\![execute,resetwindowpos]\![reset,position]
    ;
    try p.start(script, false, 0);
    const move = try expectStep(&p, 0, .control);
    try testing.expectEqual(.move, move.kind);
    try testing.expectEqual(1, move.scope);
    try testing.expectEqualDeep(@as([]const Bytes, &.{ "move", "--X=-100", "--base=me", "--time=50" }), move.args);
    const cancel = try expectStep(&p, 0, .control);
    try testing.expectEqual(.move, cancel.kind);
    try testing.expectEqualDeep(@as([]const Bytes, &.{ "moveasync", "cancel" }), cancel.args);
    for ([_]Bytes{ "balloon", "shell", "" }) |target| {
        const reset = try expectStep(&p, 0, .control);
        try testing.expectEqual(.reset, reset.kind);
        try testing.expectEqualStrings(target, reset.value);
    }
    try expectStep(&p, 0, .finished);
    try p.start(script ++ "\\![set,balloonoffset,3,4]\\![set,balloonalign,left]\\![lock,balloonmove]", true, 1);
    try expectStep(&p, 1, .finished);
    try testing.expectEqualDeep(t.BalloonPosition{}, (try actor(&p, 1)).balloon_position);
}

test "player yields surface transitions and scoped controls in execution order" {
    var p = Player.init(testing.allocator, 4, 10);
    defer p.deinit();
    try p.start("\\1\\s[-1]\\s[-1]\\s[default]\\s[smile]\\i[5]\\![bind,hat,blue,1]\\![open,inputbox,Ask,2000]\\-", false, 10);
    const hide = try expectStep(&p, 10, .control);
    try testing.expectEqual(.surface, hide.kind);
    try testing.expectEqual(1, hide.scope);
    try testing.expectEqual(-1, p.surfaces()[1]);
    try testing.expectEqual(10, (try expectStep(&p, 10, .control)).number);
    try testing.expectEqualStrings("smile", (try expectStep(&p, 10, .control)).value);
    try p.setSurface(1, 14);
    try testing.expectEqual(14, p.surface(1));
    const play = try expectStep(&p, 10, .control);
    try testing.expectEqual(.animation, play.kind);
    try testing.expectEqualStrings("5", play.value);
    const bind = try expectStep(&p, 10, .control);
    try testing.expectEqual(.bind, bind.kind);
    try testing.expectEqualStrings("blue", arg(bind.args, 2));
    const input = try expectStep(&p, 10, .control);
    try testing.expectEqual(.input, input.kind);
    try testing.expectEqualStrings("Ask", input.value);
    try expectStep(&p, 10, .close);
    try testing.expect(!p.busy);
}

test "vanish break counts raw tags and escaped characters before the current glyph" {
    var p = Player.init(testing.allocator, 2, null);
    defer p.deinit();
    try p.start("\\s[2]あい\\\\う", false, 0);
    p.glyph_ms = 50;
    while (try p.step(0) != null) {}
    try testing.expectEqual(6, p.interruption().position);
    _ = try p.step(100);
    try testing.expectEqual(9, p.interruption().position);
    try p.start("\\![vanishbymyself,--option=force]\\![vanishbymyself]", false, 0);
    const c = try expectStep(&p, 0, .control);
    try testing.expectEqual(.vanish_ghost, c.kind);
    try testing.expectEqualStrings("", c.value);
    try expectStep(&p, 0, .finished);
}

test "player opens only named Explorer lists and Calendar from trusted scripts in the current scope" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    const script =
        \\\_q\p[4]\![open,ghostexplorer]\![open,shellexplorer]\![open,balloonexplorer]\![open,dressupexplorer]
        \\\![open,headlinesensorexplorer]\![open,pluginexplorer]\![open,calendarskinexplorer]\![open,calendarpluginexplorer]\![open,calendar]
    ;
    try p.start(script, false, 0);
    for ([_]Bytes{ "ghost", "shell", "balloon", "dress", "headline", "plugin", "calendar_skin", "calendar_plugin", "calendar" }) |target| {
        const open = try expectStep(&p, 0, .control);
        try testing.expectEqualStrings(target, open.value);
        try testing.expectEqual(4, open.scope);
        try testing.expectEqual(.explorer, open.kind);
    }
    try expectStep(&p, 0, .finished);

    try p.start(script, true, 1);
    try expectStep(&p, 1, .finished);
    try p.start("\\![open,explorer]\\![open,explorer,ghost,Emily/Phase4]\\![open,explorer,file]\\![open,unknownexplorer]", false, 2);
    const named = try expectStep(&p, 2, .desktop_action);
    try testing.expectEqual(.ghost, named.package.?);
    try testing.expectEqualStrings("Emily/Phase4", named.value);
    const file = try expectStep(&p, 2, .desktop_action);
    try testing.expectEqual(.explorer, file.kind);
    try testing.expectEqualStrings("file", file.value);
    try expectStep(&p, 2, .finished);
}

test "player feed commands distinguish all accounts from invalid extra arguments" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\![biff]\\![biff,Work,Other]\\![execute,headline]\\![execute,headline,random,more]\\![execute,headline,random]", false, 0);
    const all = try expectStep(&p, 0, .control);
    try testing.expectEqual(.check_biff, all.kind);
    try testing.expectEqualStrings("", all.value);
    const random = try expectStep(&p, 0, .control);
    try testing.expectEqual(.sense_headline, random.kind);
    try testing.expectEqualStrings("random", random.value);
    try expectStep(&p, 0, .finished);
}

test "structured prompts accept both option quote forms and cannot be opened or closed externally" {
    const script =
        \\\![open,dateinput,day,--text="2024,2,29"]\![open,timeinput,time,"--text=23,59,59"]\![open,ipinput,ip,0,192,168,0,1]\![open,sliderinput,level,0,1,0,9]\![close,inputbox,__SYSTEM_ALL_INPUT__]\__c\![close,communicatebox]\__t\![close,teachbox]
    ;
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var prompt: @import("prompt.zig").Prompt = .{};
    defer prompt.deinit(testing.allocator);
    try p.start(script, false, 0);
    for ([_]Bytes{ "2024,2,29", "23,59,59", "192.168.0.1", "1" }) |expected| {
        try prompt.open(testing.allocator, try expectStep(&p, 0, .control), 0, .{});
        const ev = (try prompt.handle(testing.allocator, arena.allocator(), .{ .kind = .key, .vk = 13 }, 1)).?;
        try testing.expectEqualStrings(expected, ev.refs[1].?);
    }
    try p.start(script, true, 0);
    try expectStep(&p, 0, .finished);
}

test "inspector accepts only local exact tool commands and boolean debug state" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    const script = "\\_q\\p[42]\\![open,surfacetest]\\![set,shioridebugmode,false]\\![set,shioridebugmode,yes]\\![open,shiorirequest,OnSecret]";
    try p.start(script, false, 0);
    const open = try expectStep(&p, 0, .control);
    try testing.expectEqual(.open_inspector, open.kind);
    try testing.expectEqual(42, open.scope);
    const debug = try expectStep(&p, 0, .control);
    try testing.expectEqual(.shiori_debug, debug.kind);
    try testing.expectEqual(0, debug.number);
    try expectStep(&p, 0, .finished);
    try p.start(script, true, 0);
    try expectStep(&p, 0, .finished);
}

test "player preserves password input type so prompts can mask the answer" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\![open,passwordinput,OnPassword,5000]", false, 0);
    const input = try expectStep(&p, 0, .control);
    try testing.expectEqual(.input, input.kind);
    try testing.expectEqualStrings("passwordinput", arg(input.args, 1));
    try testing.expectEqualStrings("OnPassword", input.value);
}

test "player preserves animation names across play, wait and stop, but skips empty IDs" {
    var p = Player.init(testing.allocator, 0, 10);
    defer p.deinit();
    try p.start("\\1\\i[1_0,wait]\\__w[animation,1_0]\\![anim,stop,1_0]\\![anim,stop,]\\e", false, 0);
    for ([_]Bytes{ "1_0", "animation", "anim" }) |first| {
        const c = try expectStep(&p, 0, .control);
        try testing.expectEqual(.animation, c.kind);
        try testing.expectEqualStrings("1_0", c.value);
        try testing.expectEqualStrings(first, arg(c.args, 0));
        try testing.expectEqual(1, c.scope);
    }
    try expectStep(&p, 0, .finished);
}

test "player keeps cursor units and signed line heights scoped, unpaced and distinct from glyphs" {
    var p = Player.init(testing.allocator, 0, 10);
    defer p.deinit();
    try p.start(
        \\\1\f[height,22]\_l[12]\_l[0,-]\_l[,2.5em]\_l[-,@-0.5lh]\_l[@-125.5%,+2px]\_l[centerx,centery]\n[half]\n[-250]\n[150]\nA
    , false, 0);
    try testing.expect(try p.step(0) == null);
    try testing.expectEqualStrings("", (try actor(&p, 0)).text);
    const a = try actor(&p, 1);
    try testing.expectEqualStrings("\u{fffc}\u{fffc}\u{fffc}\u{fffc}\u{fffc}\u{fffc}\n\n\n\nA", a.text);
    const coords = [_]t.Cursor{
        .{ .x = .{ .value = 12 } },
        .{ .x = .{ .value = 0 } },
        .{ .y = .{ .value = 2.5, .unit = .em } },
        .{ .y = .{ .value = -0.5, .unit = .lh, .relative = true } },
        .{ .x = .{ .value = -125.5, .unit = .percent, .relative = true }, .y = .{ .value = 2 } },
        .{ .x = .{ .unit = .center }, .y = .{ .unit = .center } },
    };
    for (coords, 0..) |want, i| {
        const span = a.spans[i];
        try testing.expectEqualDeep(want, (try present(span.layout)).position);
        try testing.expectEqual(22, span.style.height);
        try testing.expectEqualStrings("\u{fffc}", a.text[span.start..span.end]);
    }
    for ([_]i32{ 50, -250, 150 }, 6..) |want, i| {
        const span = a.spans[i];
        try testing.expectEqual(want, (try present(span.layout)).newline);
        try testing.expectEqualStrings("\n", a.text[span.start..span.end]);
    }
    try testing.expect(a.spans[9].layout == null);
    try expectStep(&p, 40, .finished);
}

test "player keeps embedded image-only choices actionable without synthetic label bytes" {
    var p = Player.init(testing.allocator, 0, 10);
    defer p.deinit();
    try p.start("\\_q\\1\\f[bold,1]\\![embed,Menu]\\q[Last,done]", false, 0);
    _ = try expectStep(&p, 0, .directive);
    try p.embed(
        \\\__q[pick,,"a,b"]\_b["icons\a,b.png",inline,--clipping=1  2 9 10,--scaling=-50% 0,--option=use_self_alpha,--option=foreground,--option=fixed]\__q
    , false, false);
    try expectStep(&p, 0, .finished);
    const a = try actor(&p, 1);
    try testing.expectEqualStrings("\u{fffc}Last", a.text);
    try testing.expectEqual(0, a.spans[0].label);
    try testing.expectEqual(true, a.spans[0].style.bold);
    try testing.expectEqualDeep(t.Picture{
        .path = "icons\\a,b.png",
        .alpha = .self,
        .clip = .{ 1, 2, 9, 10 },
        .scaling = "-50% 0",
        .foreground = true,
    }, (try present(a.spans[0].layout)).picture);
    const item = try present(p.link(1, 0));
    try testing.expectEqualStrings("", item.label);
    try testing.expectEqualStrings("pick", item.id);
    try testing.expectEqualDeep(@as([]const Bytes, &.{ "", "a,b" }), item.refs);
    try testing.expectEqualStrings("Last", (try present(p.link(1, 1))).label);
    try p.start("\\C\\1\\c[char,4]", false, 1);
    try expectStep(&p, 1, .finished);
    try testing.expect(p.choices());
    try testing.expectEqualStrings("pick", (try present(p.link(1, 0))).id);
    try p.start("\\C\\1\\c[char]", false, 2);
    try expectStep(&p, 2, .finished);
    try testing.expect(!p.choices());
    try testing.expectEqualStrings("", (try actor(&p, 1)).text);
}

test "player retains positioned picture options and omits external image requests" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    const script =
        \\\__q[icon]\_b[a.png,centerx,centery,opaque]\__q\_b[b.png,,-7,--option=fixed,--option=opaque,--scaling=32 longmax]\_b[c.png,,]
    ;
    try p.start(script, false, 0);
    try expectStep(&p, 0, .finished);
    const a = try actor(&p, 0);
    try testing.expectEqualStrings("\u{fffc}\u{fffc}\u{fffc}", a.text);
    try testing.expectEqualDeep(t.Picture{
        .path = "a.png",
        .at = .{ .x = .{ .unit = .center }, .y = .{ .unit = .center } },
        .alpha = .@"opaque",
    }, (try present(a.spans[0].layout)).picture);
    try testing.expectEqualDeep(t.Picture{
        .path = "b.png",
        .at = .{ .y = .{ .value = -7 } },
        .alpha = .@"opaque",
        .fixed = true,
        .scaling = "32 longmax",
    }, (try present(a.spans[1].layout)).picture);
    try testing.expectEqualDeep(t.Picture{ .path = "c.png", .at = .{} }, (try present(a.spans[2].layout)).picture);
    try p.start(script ++ "\\_b[d.png,inline]", true, 1);
    try expectStep(&p, 1, .finished);
    try testing.expectEqualStrings("", (try actor(&p, 0)).text);
    try testing.expect(!p.choices());
}

test "player compacts mixed labels after UTF-8 edits without exposing pen controls or dangling links" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start(
        \\\_q\__q[empty]\_l[12,-]\__q\q[削,old]\_a[help]春\_b[x.png,inline]夏\_l[,2em]秋\n[half]冬\_a\__q[OnIcon,42]\_b[i.png,inline]\__q\c[char,1,0]
    , false, 0);
    try expectStep(&p, 0, .finished);
    try testing.expectEqualStrings("春夏秋冬", (try present(p.link(0, 0))).label);
    try testing.expect((try present(p.link(0, 0))).anchor);
    try testing.expectEqualStrings("OnIcon", (try present(p.link(0, 1))).id);
    const suffix: [256]u8 = @splat('x');
    try p.start("\\C\\c[char,2,1]\\_q" ++ suffix, false, 1);
    try expectStep(&p, 1, .finished);
    try testing.expectEqualStrings("春秋冬", (try present(p.link(0, 0))).label);
    try testing.expectEqualStrings("42", (try present(p.link(0, 1))).refs[0]);
    const a = try actor(&p, 0);
    try testing.expectEqual(1, a.spans[a.spans.len - 1].label);
    try p.start("\\C\\c\\__q[none]\\_l[1]\\__q", false, 2);
    try expectStep(&p, 2, .finished);
    try testing.expect(!p.choices());
    try testing.expectEqualStrings("", (try actor(&p, 0)).text);
}

test "player counts cursor-separated lines and inline images but not position changes as characters" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\_qA\\_l[32]B\\_l[64]\\_b[x.png,inline]\\c[line,1,1]\\c[char,1]", false, 0);
    try expectStep(&p, 0, .finished);
    try testing.expectEqualStrings("A\u{fffc}", (try actor(&p, 0)).text);
    try p.start("\\C\\c[line]", false, 1);
    try expectStep(&p, 1, .finished);
    try testing.expectEqualStrings("A", (try actor(&p, 0)).text);
    try p.start("\\C\\_q\\_l[,]B\\c[line]", false, 2);
    try expectStep(&p, 2, .finished);
    try testing.expectEqualStrings("A", (try actor(&p, 0)).text);
}

test "player keeps UTF-8 spans and labels aligned through text edits" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\_qX\\q[削除,A]\\__q[B]甲乙\\f[bold,1]丙\\__q\\c[char,3,1]終\\nLast\\c[line,1]", false, 0);
    try expectStep(&p, 0, .finished);
    const a = try actor(&p, 0);
    try testing.expectEqualStrings("X乙丙終\n", a.text);
    try testing.expectEqual(1, a.links.len);
    try testing.expectEqualStrings("B", a.links[0].id);
    try testing.expectEqualStrings("乙丙", a.links[0].label);
    try testing.expect(a.spans.len >= 2);
    try testing.expectEqual(0, a.spans[0].label);
    try testing.expectEqual(0, a.spans[1].label);
    try testing.expectEqual(4, a.spans[1].start);
    try testing.expectEqual(7, a.spans[1].end);
    try testing.expect(p.link(0, 1) == null);
}

test "wallpaper eligibility follows each link, not the spent talk allowance" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\_q\\![set,wallpaper,ghost/Test/art.png]\\q[Restore,OnRestore]", false, 0);
    p.wallpaper_script = true;
    try testing.expectEqual(.wallpaper, (try expectStep(&p, 0, .control)).kind);
    try testing.expect(p.claimWallpaper());
    try testing.expect(!p.claimWallpaper());
    try expectStep(&p, 0, .finished);
    try p.start("\\C\\_q\\q[Peer,OnPeer]", false, 0);
    try expectStep(&p, 0, .finished);
    try testing.expect((try present(p.link(0, 0))).wallpaper_script);
    try testing.expect(!(try present(p.link(0, 1))).wallpaper_script);
    try testing.expect(!p.claimWallpaper());
    try p.start("\\![set,wallpaper]", false, 0);
    p.wallpaper_script = true;
    try testing.expect(p.claimWallpaper());
}

test "verbose playback trace omits glyphs, extension names, paths and legacy link IDs" {
    var journal = @import("runtime_log.zig").Journal.init(testing.io, testing.allocator, .{ .enabled = true, .verbose = true });
    defer journal.deinit();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    p.configure(&.{ .text_speed = 10 });
    try p.start("SecretText\\SecretExtension[SecretValue]\\q987654321[SecretTarget][SecretLabel]\\_v[SecretPath]\\e", false, 0);
    p.attachTrace(journal.begin().child());
    try testing.expect(try p.step(0) == null);
    const initial = journal.report(arena.allocator(), "");
    try testing.expect(std.mem.find(u8, initial, "Secret") == null);
    for (1..9) |i| try testing.expect(try p.step(i * 10) == null);
    try testing.expectEqualStrings("", journal.report(arena.allocator(), ""));
    _ = try expectStep(&p, 100, .sound);
    try expectStep(&p, 100, .finished);
    const rows = journal.report(arena.allocator(), "");
    try testing.expect(std.mem.find(u8, rows, "link.begin") != null);
    try testing.expect(std.mem.find(u8, rows, "Secret") == null);
    try testing.expect(std.mem.find(u8, rows, "q987654321") == null);
}

test "playback trace follows nested returns and the web barrier back to the executing caller" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\![embed,First]\\![raise,Root]", false, 0);
    p.attachTrace(.{ .flow = 5, .exchange = 10 });
    _ = try expectStep(&p, 0, .directive);
    try p.embed("\\![embed,Second]\\![execute,http-get,https://example.invalid]", false, false);
    p.attachTrace(.{ .flow = 5, .exchange = 11 });
    _ = try expectStep(&p, 0, .directive);
    try p.embed("\\_w[10]", false, false);
    p.attachTrace(.{ .flow = 5, .exchange = 12 });
    try testing.expect(try p.step(0) == null);
    try testing.expectEqual(12, p.currentTrace().exchange);
    try testing.expectEqual(.web_request, (try expectStep(&p, 10, .control)).kind);
    try testing.expectEqual(11, p.currentTrace().exchange);
    try p.webReply("\\_w[5]\\e\\![raise,Unreachable]", false);
    p.attachTrace(.{ .flow = 6, .exchange = 13 });
    try testing.expect(try p.step(10) == null);
    try testing.expectEqual(6, p.currentTrace().flow);
    try testing.expect(try p.step(15) == null);
    try testing.expectEqual(11, p.currentTrace().exchange);
    try testing.expectEqualStrings("Root", (try expectStep(&p, 15, .directive)).id);
    try testing.expectEqual(10, p.currentTrace().exchange);
    try expectStep(&p, 15, .finished);
    try testing.expectEqual(5, p.currentTrace().flow);
}

test "playback trace survives failed replacement but never revives a caller after restart or stop" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\x", false, 0);
    p.attachTrace(.{ .flow = 2, .exchange = 20 });
    try p.embed("\\![embedrestart,Again]", false, false);
    p.attachTrace(.{ .flow = 2, .exchange = 21 });
    _ = try expectStep(&p, 0, .directive);
    try testing.expectError(error.InvalidUtf8, p.embed("\xff", false, true));
    try testing.expectEqual(21, p.currentTrace().exchange);
    try p.embed("\\_w[5]", false, true);
    p.attachTrace(.{ .flow = 2, .exchange = 22 });
    try testing.expect(try p.step(0) == null);
    p.stop();
    try testing.expectEqual(22, p.currentTrace().exchange);
    try p.start("\\e", false, 1);
    try expectStep(&p, 1, .finished);
    try testing.expectEqual(0, p.currentTrace().flow);
}

test "web reply restores only the caller and retains external link and timer provenance" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\_q\\![execute,http-get,https://news.example/1]\\![execute,http-get,https://news.example/2]\\e", false, 0);
    _ = try expectStep(&p, 0, .control);
    try p.webReply("\\![execute,http-get,https://news.example/blocked]\\q[Choice,OnWebChoice]\\![timerraise,200,1,OnWebLater]\\e", true);
    const timer = try expectStep(&p, 0, .directive);
    var timers: directives.Timers = .{};
    defer timers.deinit(testing.allocator);
    try timers.set(testing.allocator, 0, timer);
    try testing.expect(try p.step(0) == null);
    const next = try expectStep(&p, 0, .control);
    try testing.expectEqualStrings("https://news.example/2", next.value);
    try testing.expect(!p.external);
    try testing.expect((try present(p.link(0, 0))).external);
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const later = (try timers.pop(testing.allocator, pool.allocator(), 200)).?;
    try testing.expect(later.external and is(later.id, "OnWebLater"));
    try p.start("\\_qA", true, 0);
    try p.webReply("B", false);
    try testing.expect(try p.step(0) == null);
    try testing.expect(p.external);
}

test "nested web replies restore the suspended program's level at each sync barrier" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\![raise,Root]", false, 0);
    try p.webReply("\\![execute,http-get,https://news.example/feed]\\![raise,Outer]", false);
    try testing.expectEqual(.web_request, (try expectStep(&p, 0, .control)).kind);
    try p.webReply("\\![raise,Inner]\\e", true);
    try testing.expect((try expectStep(&p, 0, .directive)).external);
    try testing.expect(try p.step(0) == null);
    const outer = try expectStep(&p, 0, .directive);
    try testing.expect(!outer.external and is(outer.id, "Outer"));
    try testing.expect(try p.step(0) == null);
    try testing.expectEqualStrings("Root", (try expectStep(&p, 0, .directive)).id);
}

test "player embedrestart preserves state and never upgrades an external result or its links" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    try p.start("\\_q\\f[name,Sample]A\\![embed,First]\\![raise,Old]", false, 0);
    try testing.expectEqual(.embed, (try expectStep(&p, 0, .directive)).kind);
    try p.embed("\\q[Go,OnGo]\\![embedrestart,Next]", true, false);
    try testing.expect((try expectStep(&p, 0, .directive)).external);
    try p.embed("\\![change,ghost,Unsafe]\\![open,inputbox,Bad]\\-B\\![raise,Last]", false, true);
    const last = try expectStep(&p, 0, .directive);
    try testing.expect(last.external);
    try testing.expectEqualStrings("Last", last.id);
    try expectStep(&p, 0, .finished);
    const a = try actor(&p, 0);
    try testing.expectEqualStrings("AGoB", a.text);
    try testing.expectEqual(3, a.spans.len);
    try testing.expectEqualStrings("Sample", try present(a.spans[2].style.name));
    try testing.expect((try present(p.link(0, 0))).external);
}

test "player synchronizes sparse characters beyond the first sixteen without touching adjacent slots" {
    var p = Player.init(testing.allocator, 0, 10);
    defer p.deinit();
    for (2..58) |i| try p.ensureScope(@intCast(i));
    try p.ensureScope(40000);
    try p.start("\\_q\\_s[1,57,40000]abc\\_s\\p[56]def\\e", false, 0);
    try expectStep(&p, 0, .finished);
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    for (try p.actors(pool.allocator())) |item| {
        const want: Bytes = switch (item.scope) {
            1, 57, 40000 => "abc",
            56 => "def",
            else => "",
        };
        try testing.expectEqualStrings(want, item.text);
    }
}

test "player accepts large local positioned pages and clears them without relaxing the external budget" {
    const a = testing.allocator;
    var script: std.ArrayList(u8) = .empty;
    defer script.deinit(a);
    try script.appendSlice(a, "\\_q");
    for (0..12000) |_| try script.appendSlice(a, "\\_l[12,4]\\f[color,7,10,25]█");
    try script.appendSlice(a, "\\f[align,right]\\_w[1]\\cOK\\e");
    var p = Player.init(a, 0, null);
    defer p.deinit();
    try testing.expectError(error.ScriptLimit, p.start(script.items, true, 0));
    try p.start(script.items, false, 0);
    while (p.due == 0) try testing.expect(try p.step(0) == null);
    try testing.expectEqual(.right, p.scopes[0].alignment.horizontal);
    try testing.expectEqual(24001, p.scopes[0].spans.items.len);
    try testing.expectEqual(72000, p.scopes[0].text.items.len);
    try expectStep(&p, 1, .finished);
    try testing.expectEqualStrings("OK", p.scopes[0].text.items);
}

test "player retains a renderable page when line erasure would remove the only position from oversized text" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    const line: [max_text + 1]u8 = @splat('a');
    try p.start("\\_q\\_l[0,0]\\n" ++ line ++ "\\c[line,1,0]\\e", false, 0);
    try testing.expectError(error.ScriptLimit, p.step(0));
    try testing.expectEqualStrings("\u{fffc}\n" ++ line, p.scopes[0].text.items);
    try testing.expectEqual(3, p.scopes[0].position_bytes);
}

test "player bounds depth and input, but clearing restarts can run without exhausting either" {
    var p = Player.init(testing.allocator, 0, null);
    defer p.deinit();
    const loop = "\\c\\q[Again,ID]\\![embedrestart,Next]";
    try p.start(loop, false, 0);
    for (0..128) |_| {
        try testing.expectEqual(.embedrestart, (try expectStep(&p, 0, .directive)).kind);
        try p.embed(loop, false, true);
    }
    try testing.expectEqual(.embedrestart, (try expectStep(&p, 0, .directive)).kind);
    try testing.expectEqualStrings("Again", (try actor(&p, 0)).text);
    const more = "\\![embed,More]";
    try p.embed(more, false, true);
    for (0..100) |_| {
        try testing.expectEqual(.embed, (try expectStep(&p, 0, .directive)).kind);
        p.embed(more, false, false) catch |err| {
            try testing.expectEqual(error.ScriptLimit, err);
            break;
        };
    } else return error.UnboundedDepth;
    const huge = try testing.allocator.alloc(u8, scriptLimit(false) + 1);
    defer testing.allocator.free(huge);
    @memset(huge, 'a');
    try testing.expectError(error.ScriptLimit, p.start(huge, false, 0));
    p.stop();
    try testing.expect(try p.step(10) == null);
}
