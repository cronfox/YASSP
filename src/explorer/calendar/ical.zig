const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const eq = std.ascii.eqlIgnoreCase;
const epoch = std.time.epoch;
const ShioriEvent = @import("../../live_types.zig").Event;

pub const max_bytes = 4 * 1024 * 1024;
const max_events = 10_000;
const max_marks = 32_768;
pub const max_view_marks = 4 * max_marks;
const max_text = max_bytes * 2;

pub const Mark = struct { date: u32, event: *const Event };

pub const Day = struct { date: u32, text: Bytes, marks: []const Mark };

pub fn buildEvent(a: Allocator, id: Bytes, fields: []const Bytes) !ShioriEvent {
    const refs = try a.alloc(?Bytes, fields.len);
    for (refs, fields) |*ref, raw| {
        // Keep individual headers small even for a multi-megabyte DESCRIPTION.
        var end = @min(raw.len, 4096);
        while (end < raw.len and raw[end] & 0xc0 == 0x80) end -= 1;
        const part = raw[0..end];
        if (std.mem.findAny(u8, part, "\\%\r\n\x00") != null) {
            var escaped: std.ArrayList(u8) = .empty;
            try @import("../../sakura/translate.zig").appendText(a, &escaped, part);
            ref.* = escaped.items;
        } else ref.* = part;
    }
    return .{ .id = id, .refs = refs, .external = true, .confidential = true, .sender_type = "external,calendar" };
}

const Category = enum { default, event, meeting, appointment, reservation, duedate, party, date, work, go, tv, recording, cd, game, video, book, release };

fn category(raw: Bytes) Category {
    var values = std.mem.tokenizeScalar(u8, raw, ',');
    while (values.next()) |s| {
        const value = std.mem.trim(u8, s, " \t");
        inline for (@typeInfo(Category).@"enum".field_names) |name| {
            if (eq(name, value)) return @field(Category, name);
        }
    }
    return .default;
}
pub const Event = struct {
    date: u32,
    time: u32,
    text: Bytes,
    span: usize,
    zone: Bytes,
    caption: Bytes,
    subtitle: Bytes,
    script: Bytes,
    kind: Category,
    private: bool,
    key: u64,

    pub fn notification(self: Event, a: Allocator, action: enum { read, remind }) !ShioriEvent {
        return buildEvent(a, if (action == .read) "OnScheduleRead" else "OnSchedule5MinutesToGo", &.{
            @tagName(self.kind), self.caption, self.subtitle, self.script,
        });
    }
};

fn monthDays(date: u32) u32 {
    return epoch.getDaysInMonth(@intCast(date / 10000), @fromBackingInt(@intCast(date / 100 % 100)));
}

pub fn validDate(date: u32) bool {
    return date >= 10000 and date <= 99991231 and date / 100 % 100 >= 1 and date / 100 % 100 <= 12 and
        date % 100 != 0 and date % 100 <= monthDays(date);
}

fn tomorrow(date: u32) u32 {
    if (date % 100 < monthDays(date)) return date + 1;
    if (date / 100 % 100 < 12) return date / 100 * 100 + 101;
    return date / 10000 * 10000 + 10101;
}

fn numeric(value: Bytes) !u32 {
    var n: u32 = 0;
    for (value) |c| {
        if (!std.ascii.isDigit(c)) return error.InvalidCalendar;
        n = n * 10 + (c - '0');
    }
    return n;
}

const Stamp = struct {
    date: u32,
    time: ?u32 = null,
    zone: Bytes = "",

    fn read(p: Property) !Stamp {
        const s = p.value;
        if (s.len != 8 and s.len != 15 and s.len != 16) return error.InvalidCalendar;
        const date = try numeric(s[0..8]);
        if (!validDate(date)) return error.InvalidCalendar;
        if (p.kind) |kind| if (!eq(kind, if (s.len == 8) "DATE" else "DATE-TIME")) return error.InvalidCalendar;
        if (s.len == 8) {
            if (p.zone.len != 0) return error.InvalidCalendar;
            return .{ .date = date };
        }
        if (std.ascii.toUpper(s[8]) != 'T') return error.InvalidCalendar;
        const time = try numeric(s[9..15]);
        if (time / 10000 > 23 or time / 100 % 100 > 59 or time % 100 > 60) return error.InvalidCalendar;
        if (s.len == 16 and (std.ascii.toUpper(s[15]) != 'Z' or p.zone.len != 0)) return error.InvalidCalendar;
        return .{ .date = date, .time = time, .zone = if (s.len == 16) "UTC" else p.zone };
    }

    fn write(self: Stamp, w: *std.Io.Writer) !void {
        const t = self.time orelse return;
        try w.print("{d:0>2}:{d:0>2}", .{ t / 10000, t / 100 % 100 });
        if (self.zone.len > 0) try w.print(" {s}", .{self.zone});
    }
};

fn text(w: *std.Io.Writer, value: Bytes) !void {
    var rest = value;
    while (std.mem.cutScalar(u8, rest, '\\')) |pair| {
        try w.writeAll(pair[0]);
        if (pair[1].len == 0) return w.writeByte('\\');
        switch (pair[1][0]) {
            'n', 'N' => try w.writeByte('\n'),
            '\\', ',', ';' => try w.writeByte(pair[1][0]),
            else => try w.writeAll(rest[pair[0].len..][0..2]),
        }
        rest = pair[1][1..];
    }
    try w.writeAll(rest);
}

const Appointment = struct {
    from: ?Stamp = null,
    until: ?Stamp = null,
    summary: Bytes = "",
    location: Bytes = "",
    description: Bytes = "",
    uid: Bytes = "",
    kind: Category = .event,
    script: Bytes = "",
    private: bool = false,
    cancelled: bool = false,

    fn property(self: *Appointment, p: Property) !void {
        if (eq(p.name, "DTSTART")) {
            if (self.from != null) return error.InvalidCalendar;
            self.from = try Stamp.read(p);
        } else if (eq(p.name, "DTEND")) {
            if (self.until != null) return error.InvalidCalendar;
            self.until = try Stamp.read(p);
        } else if (eq(p.name, "SUMMARY")) {
            self.summary = p.value;
        } else if (eq(p.name, "LOCATION")) {
            self.location = p.value;
        } else if (eq(p.name, "DESCRIPTION")) {
            self.description = p.value;
        } else if (eq(p.name, "UID")) {
            self.uid = p.value;
        } else if (eq(p.name, "CATEGORIES")) {
            self.kind = category(p.value);
        } else if (eq(p.name, "CLASS")) {
            if (!eq(p.value, "PUBLIC")) self.private = true;
        } else if (eq(p.name, "X-SAKURASCRIPT")) {
            self.script = p.value;
        } else if (eq(p.name, "STATUS")) {
            self.cancelled = eq(p.value, "CANCELLED");
        }
    }

    fn finish(self: Appointment, a: Allocator) !Event {
        const from = self.from orelse return error.InvalidCalendar;
        var span: usize = 1;
        if (self.until) |end| {
            if ((from.time == null) != (end.time == null) or end.date < from.date or
                (end.date == from.date and (end.time orelse 0) <= (from.time orelse 0)))
                return error.InvalidCalendar;
            // DTEND is exclusive for all-day and midnight end times.
            var date = from.date;
            while (date < end.date) {
                date = tomorrow(date);
                if (date == end.date and (end.time orelse 0) == 0) break;
                span += 1;
                if (span > max_marks) return error.CalendarTooLarge;
            }
        }
        var out: std.Io.Writer.Allocating = .init(a);
        const w = &out.writer;
        try from.write(w);
        if (self.until) |end| {
            if (end.time != null) {
                try w.writeAll(" – ");
                if (end.date != from.date) try w.print("{d:0>8} ", .{end.date});
                try end.write(w);
            }
        }
        var caption: [2]usize = .{ 0, 0 };
        var subtitle: ?usize = null;
        var first = true;
        for ([_]Bytes{ self.summary, self.location, self.description }, 0..) |part, i| {
            if (part.len == 0) continue;
            if (w.end > 0) try w.writeAll(if (first) "  " else "\n");
            const start_pos = w.end;
            try text(w, part);
            if (i == 0) caption = .{ start_pos, w.end } else if (subtitle == null) {
                subtitle = start_pos;
            }
            first = false;
        }
        if (w.end == 0) {
            if (self.uid.len > 0) try text(w, self.uid) else try w.print("{d:0>8}", .{from.date});
        }
        const rendered = out.written();
        return .{
            .date = from.date,
            .time = if (from.time) |time| time + 1 else 0,
            .text = rendered,
            .span = span,
            .zone = from.zone,
            .caption = rendered[caption[0]..caption[1]],
            .subtitle = rendered[subtitle orelse rendered.len ..],
            .script = self.script,
            .kind = self.kind,
            .private = self.private,
            .key = std.hash.Wyhash.hash(0, if (self.uid.len == 0) rendered else self.uid),
        };
    }
};

fn token(s: Bytes) bool {
    for (s) |c| if (!std.ascii.isAlphanumeric(c) and c != '-') return false;
    return s.len > 0;
}

const Property = struct {
    name: Bytes,
    value: Bytes,
    kind: ?Bytes = null,
    zone: Bytes = "",

    fn read(line: Bytes) !Property {
        for (line) |c| if ((c < 32 and c != '\t') or c == 127) return error.InvalidCalendar;
        if (!std.unicode.utf8ValidateSlice(line)) return error.InvalidCalendar;
        var pos = std.mem.findAny(u8, line, ";:") orelse return error.InvalidCalendar;
        var p: Property = .{ .name = line[0..pos], .value = "" };
        if (!token(p.name)) return error.InvalidCalendar;
        while (line[pos] == ';') {
            const begin = pos + 1;
            pos = begin;
            var quoted = false;
            while (pos < line.len) : (pos += 1) {
                if (line[pos] == '"') quoted = !quoted;
                if (!quoted and (line[pos] == ';' or line[pos] == ':')) break;
            }
            if (pos == line.len) return error.InvalidCalendar;
            const name, const raw = std.mem.cutScalar(u8, line[begin..pos], '=') orelse return error.InvalidCalendar;
            if (!token(name)) return error.InvalidCalendar;
            const v = std.mem.trim(u8, raw, "\"");
            if (eq(name, "VALUE")) p.kind = v;
            if (eq(name, "TZID")) p.zone = v;
        }
        p.value = line[pos + 1 ..];
        return p;
    }
};

// A physical line may even split one UTF-8 codepoint. Unfold first, and
// borrow the response directly when the sender didn't fold anything.
fn unfold(a: Allocator, data: Bytes) !Bytes {
    const bom = "\u{feff}";
    const input = if (std.mem.startsWith(u8, data, bom)) data[bom.len..] else data;
    var out: std.ArrayList(u8) = .empty;
    var rest = input;
    var offset: usize = 0;
    while (std.mem.findScalarPos(u8, rest, offset, '\n')) |eol| {
        offset = eol + 1;
        if (offset == rest.len or (rest[offset] != ' ' and rest[offset] != '\t')) continue;
        if (out.capacity == 0) try out.ensureTotalCapacityPrecise(a, input.len);
        out.appendSliceAssumeCapacity(std.mem.trimEnd(u8, rest[0..eol], "\r"));
        rest = rest[offset + 1 ..];
        offset = 0;
    }
    if (out.capacity == 0) return input;
    out.appendSliceAssumeCapacity(rest);
    return out.items;
}

/// Parse exactly one complete VCALENDAR. Only direct VEVENT fields are
/// displayed. In particular, no alarm, script, URL or attachment is run.
pub fn parse(a: Allocator, input: Bytes) ![]const Event {
    if (input.len > max_bytes) return error.CalendarTooLarge;
    var lines = std.mem.splitScalar(u8, try unfold(a, input), '\n');
    var stack: [8]Bytes = undefined;
    var depth: usize = 0;
    var complete = false;
    var current: Appointment = .{};
    var result: std.ArrayList(Event) = .empty;
    var marks: usize = 0;
    var size: usize = 0;
    while (lines.next()) |raw| {
        const line = std.mem.trimEnd(u8, raw, "\r");
        if (line.len == 0) continue;
        if (complete) return error.InvalidCalendar;
        const p = try Property.read(line);
        if (eq(p.name, "BEGIN")) {
            if (depth == stack.len or !token(p.value) or (depth == 0) != eq(p.value, "VCALENDAR"))
                return error.InvalidCalendar;
            if (eq(p.value, "VEVENT")) {
                if (depth != 1) return error.InvalidCalendar;
                current = .{};
            }
            stack[depth] = p.value;
            depth += 1;
            continue;
        }
        if (depth == 0) return error.InvalidCalendar;
        if (eq(p.name, "END")) {
            depth -= 1;
            if (!eq(stack[depth], p.value)) return error.InvalidCalendar;
            complete = depth == 0;
            if (eq(p.value, "VEVENT") and !current.cancelled) {
                const event = try current.finish(a);
                marks += event.span;
                size +|= event.text.len *| event.span;
                if (marks > max_marks or size > max_text or result.items.len == max_events) return error.CalendarTooLarge;
                try result.append(a, event);
            }
        } else if (depth == 2 and eq(stack[1], "VEVENT")) {
            try current.property(p);
        } else if (depth == 1 and eq(p.name, "VERSION") and !eq(p.value, "2.0")) {
            return error.InvalidCalendar;
        } else if (eq(p.name, "ACTION") and eq(p.value, "PROCEDURE")) {
            return error.InvalidCalendar;
        }
    }
    if (!complete) return error.InvalidCalendar;
    return result.items;
}

fn before(_: void, x: Mark, y: Mark) bool {
    return if (x.date == y.date) x.event.time < y.event.time else x.date < y.date;
}

/// Merge sensors in stable start-time order. Preserve the advertised civil
/// date and zone rather than silently interpreting remote times as local.
pub fn days(a: Allocator, events: []const Event) ![]const Day {
    var count: usize = 0;
    var size: usize = 0;
    for (events) |event| {
        count += event.span;
        size += event.text.len * event.span;
        if (count > max_view_marks or size > 4 * max_text) return error.CalendarTooLarge;
    }
    var marks = try std.ArrayList(Mark).initCapacity(a, count);
    for (events) |*event| {
        var mark = Mark{ .date = event.date, .event = event };
        for (0..event.span) |_| {
            marks.appendAssumeCapacity(mark);
            mark.date = tomorrow(mark.date);
        }
    }
    std.mem.sort(Mark, marks.items, {}, before);
    var result: std.ArrayList(Day) = .empty;
    var i: usize = 0;
    while (i < marks.items.len) {
        const begin = i;
        const first = marks.items[i];
        i += 1;
        var combined: std.Io.Writer.Allocating = .init(a);
        while (i < marks.items.len and marks.items[i].date == first.date) : (i += 1) {
            if (combined.writer.end == 0) try combined.writer.writeAll(first.event.text);
            try combined.writer.writeAll("\n\n");
            try combined.writer.writeAll(marks.items[i].event.text);
        }
        try result.append(a, .{ .date = first.date, .text = if (combined.writer.end == 0) first.event.text else combined.written(), .marks = marks.items[begin..i] });
    }
    return result.items;
}

const start = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\n";
const stop = "END:VCALENDAR\r\n";

test "calendar unfolds split UTF-8, ignores nested alarms and keeps provider text inert" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = try parse(a, start ++
        "BEGIN:VEVENT\r\nDTSTART;TZID=\"Asia/Tokyo\":20240229T111500\r\n" ++
        "SUMMARY;ALTREP=\"cid:a\":\xe6\r\n\t\x97\xa5\\, A\\;B\r\nLOCATION:Hall\r\n" ++
        "DESCRIPTION:first\\nsecond\\\\![raise\\,Test]\\q\r\nX-SAKURASCRIPT:untrusted\r\n" ++
        "BEGIN:VALARM\r\nACTION:DISPLAY\r\nDESCRIPTION:alarm\r\nEND:VALARM\r\nEND:VEVENT\r\n" ++
        "begin:vevent\ndtstart:20240229T090000Z\nsummary:Earlier\nend:vevent\n" ++ stop);
    const result = try days(a, items);
    try testing.expectEqual(1, result.len);
    try testing.expectEqual(20240229, result[0].date);
    try testing.expectEqualStrings("09:00 UTC  Earlier\n\n11:15 Asia/Tokyo  日, A;B\nHall\nfirst\nsecond\\![raise,Test]\\q", result[0].text);
}

test "calendar includes intervening dates but not the exclusive DTEND, or cancelled events" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const items = try parse(a, start ++
        "BEGIN:VEVENT\nDTSTART;VALUE=DATE:20241231\nDTEND;VALUE=DATE:20250102\nSUMMARY:Holiday\nEND:VEVENT\n" ++
        "BEGIN:VEVENT\nDTSTART:20250102T130000\nDTEND:20250103T000000\nSUMMARY:Day shift\nEND:VEVENT\n" ++
        "BEGIN:VEVENT\nDTSTART:20250103\nSUMMARY:Cancelled\nSTATUS:CANCELLED\nEND:VEVENT\n" ++ stop);
    const result = try days(a, items);
    try testing.expectEqual(3, result.len);
    try testing.expectEqual(20241231, result[0].date);
    try testing.expectEqual(20250101, result[1].date);
    try testing.expectEqualStrings("Holiday", result[1].text);
    try testing.expectEqual(20250102, result[2].date);
    try testing.expectEqual(0, (try parse(a, start ++ stop)).len);
}

test "calendar rejects broken envelopes, dates and unsafe input before replacement" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Bytes{
        "",                                                                                                          "<html>error</html>",                                           start,                                                                                start ++ stop ++ "junk",                                                       start ++ stop ++ start ++ stop,
        start ++ "BEGIN:VEVENT\nEND:VEVENT\n" ++ stop,                                                               start ++ "BEGIN:VEVENT\nDTSTART:20260101\nEND:VTODO\n" ++ stop, start ++ "BEGIN:VEVENT\nDTSTART:20260101\nSUMMARY:bad\x00data\nEND:VEVENT\n" ++ stop, start ++ "BEGIN:VEVENT\nDTSTART:20260101\nSUMMARY:\xff\nEND:VEVENT\n" ++ stop, start ++ "BEGIN:VEVENT\nDTSTART:20260101\nDTEND:20251231\nEND:VEVENT\n" ++ stop,
        start ++ "BEGIN:VEVENT\nDTSTART:20260101\nBEGIN:VALARM\nACTION:PROCEDURE\nEND:VALARM\nEND:VEVENT\n" ++ stop,
    }) |input| try testing.expectError(error.InvalidCalendar, parse(a, input));
    for ([_]Bytes{ "00000101", "20230229", "21000229", "20260431", "20260001", "2026_101", "20260710T250000", "20260710T236100Z", "20250105X" }) |date| {
        const input = try a.print(start ++ "BEGIN:VEVENT\nDTSTART:{s}\nEND:VEVENT\n" ++ stop, .{date});
        try testing.expectError(error.InvalidCalendar, parse(a, input));
    }
    try testing.expectError(error.CalendarTooLarge, parse(a, start ++ "BEGIN:VEVENT\nDTSTART:10000101\nDTEND:99991231\nEND:VEVENT\n" ++ stop));
}
