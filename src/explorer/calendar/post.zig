//! One native Post action authorizes a single handoff to an existing, local
//! PIM inbox. A subscription, a package descriptor and a read are never inputs.
const std = @import("std");
const ical = @import("ical.zig");
const Notice = @import("../../relay.zig").Notice;
const Post = @This();
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

provider: Bytes,
inbox: Bytes,
authorized: bool = false,
generation: u64,
date: u32,
time: Bytes = "",
title: Bytes,

fn validText(value: Bytes, limit: usize) bool {
    if (value.len > limit or std.mem.trim(u8, value, " ").len == 0 or !std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |byte| if (std.ascii.isControl(byte)) return false;
    return true;
}

fn openInbox(io: Io, path: Bytes) !Io.Dir {
    if (!validText(path, Io.Dir.max_path_bytes - 1) or path.len <= 1 or std.mem.startsWith(u8, path, "//"))
        return error.UnsafePath;
    if (@import("builtin").os.tag == .windows and
        (path.len <= 3 or !std.ascii.isAlphabetic(path[0]) or path[1] != ':' or std.mem.findScalar(u8, path[2..], ':') != null))
        return error.UnsafePath;
    // Drop-only inboxes allow creating files without reading other entries.
    return @import("../files.zig").openAbsolute(io, path, false);
}

fn summary(w: *Io.Writer, title: Bytes) !void {
    try w.writeAll("SUMMARY:");
    var column: usize = "SUMMARY:".len;
    var rest = title;
    // RFC 5545 folds at 75 octets, never inside a UTF-8 sequence.
    while (rest.len != 0) {
        const len = std.unicode.utf8ByteSequenceLength(rest[0]) catch unreachable;
        const escape = std.mem.findScalar(u8, "\\,;", rest[0]) != null;
        const width: usize = len + @as(usize, @intFromBool(escape));
        if (column + width > 75) {
            try w.writeAll("\r\n ");
            column = 1;
        }
        if (escape) try w.writeByte('\\');
        try w.writeAll(rest[0..len]);
        rest = rest[len..];
        column += width;
    }
}

fn encode(self: Post, a: Allocator, id: Bytes, now: i64) !Bytes {
    if (!validText(self.title, 1024) or !ical.validDate(self.date)) return error.InvalidCalendar;
    const time = self.time;
    if (time.len != 0) {
        if (time.len != 5 or time[2] != ':') return error.InvalidCalendar;
        for ([_]usize{ 0, 1, 3, 4 }) |i| if (!std.ascii.isDigit(time[i])) return error.InvalidCalendar;
        if (std.mem.order(u8, time[0..2], "23") == .gt or time[3] > '5') return error.InvalidCalendar;
    }
    if (now < 0 or now > 253402300799) return error.InvalidTimestamp;
    const epoch = std.time.epoch.EpochSeconds{ .secs = @intCast(now) };
    const year = epoch.getEpochDay().calculateYearDay();
    const day = year.calculateMonthDay();
    const clock = epoch.getDaySeconds();
    var out: Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.print("BEGIN:VCALENDAR\r\nVERSION:2.0\r\nPRODID:-//YASSP//Schedule//EN\r\nBEGIN:VEVENT\r\nUID:{s}@yassp\r\n", .{id});
    try w.print("DTSTAMP:{d:0>4}{d:0>2}{d:0>2}T{d:0>2}{d:0>2}{d:0>2}Z\r\n", .{
        year.year, @backingInt(day.month), day.day_index + 1, clock.getHoursIntoDay(), clock.getMinutesIntoHour(), clock.getSecondsIntoMinute(),
    });
    if (time.len == 0) {
        try w.print("DTSTART;VALUE=DATE:{d:0>8}\r\n", .{self.date});
    } else {
        try w.print("DTSTART:{d:0>8}T{s}{s}00\r\n", .{ self.date, time[0..2], time[3..] });
    }
    try summary(w, self.title);
    try w.writeAll("\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n");
    return out.written();
}

pub fn submit(self: Post, io: Io, a: Allocator, generation: u64, receiver: anytype, comptime send: anytype) !void {
    if (generation != self.generation) return error.StaleSelection;
    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    try self.publish(io, a, nonce, Io.Clock.real.now(io).toSeconds(), receiver, send);
}

fn publish(self: Post, io: Io, a: Allocator, nonce: [16]u8, now: i64, receiver: anytype, comptime send: anytype) !void {
    if (!self.authorized) return error.AccessDenied;
    if (!validText(self.provider, 128) or std.mem.findAny(u8, self.provider, "/\\") != null) return error.InvalidCalendar;
    const id = std.fmt.bytesToHex(nonce, .lower);
    const name = id ++ ".ics".*;
    const body = try self.encode(a, &id, now);
    const begin = try ical.buildEvent(a, "OnSchedulepostBegin", &.{self.provider});
    const dir = try openInbox(io, self.inbox);
    defer dir.close(io);
    // An exclusive staging file proves writability. The watcher sees the
    // .ics extension only after all bytes have been flushed, without replace.
    var file = try dir.createFileAtomic(io, &name, .{
        .replace = false,
        .permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file,
    });
    defer file.deinit(io);
    try send(receiver, a, Notice{ .kind = .calendar_status, .event = begin });
    try file.file.writeStreamingAll(io, body);
    try file.file.sync(io);
    try file.link(io);
    var complete = begin;
    complete.id = "OnSchedulepostComplete";
    // A notification failure cannot roll back the PIM handoff or warrant a retry.
    send(receiver, a, Notice{ .kind = .calendar_status, .event = complete }) catch |err|
        std.log.warn("calendar post notification: {t}", .{err});
}

const Recorder = struct {
    ids: [2]Bytes = undefined,
    count: usize = 0,

    fn send(self: *Recorder, _: Allocator, msg: Notice) !void {
        self.ids[self.count] = msg.event.?.id;
        self.count += 1;
    }
};

test "calendar post delivers to a write-only searchable Linux inbox without listing it" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDir(io, "drop", .fromMode(0o700));
    const drop = try tmp.dir.openDir(io, "drop", .{ .iterate = true });
    defer drop.close(io);
    const post = Post{
        .provider = "PIM",
        .inbox = try drop.realPathFileAlloc(io, ".", a),
        .authorized = true,
        .generation = 1,
        .date = 20250102,
        .title = "Meeting",
    };
    var events: Recorder = .{};
    {
        const original = (try drop.stat(io)).permissions;
        try drop.setPermissions(io, .fromMode(0o300));
        defer drop.setPermissions(io, original) catch unreachable;
        try post.submit(io, a, 1, &events, Recorder.send);
        try testing.expectEqual(0o300, (try drop.stat(io)).permissions.toMode() & 0o777);
    }
    try testing.expectEqual(2, events.count);
    try testing.expectEqualStrings("OnSchedulepostComplete", events.ids[1]);
    // Read as a fresh consumer after restoring permissions; an iterator on
    // the original handle can reflect the directory snapshot from open time.
    const inbox = try tmp.dir.openDir(io, "drop", .{ .iterate = true });
    defer inbox.close(io);
    var it = inbox.iterate();
    const file = try it.next(io) orelse return error.MissingPost;
    try testing.expect(std.mem.endsWith(u8, file.name, ".ics"));
    const items = try ical.parse(a, try inbox.readFileAlloc(io, file.name, a, .limited(4096)));
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings("Meeting", items[0].caption);
    try testing.expect(try it.next(io) == null);
}

test "calendar post publishes a single escaped UTF-8 iCalendar event and refuses a collision" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const title = "A,B;C\\D 会議会議会議会議会議会議会議会議会議会議会議会議";
    var post = Post{ .provider = "Desk", .inbox = try tmp.dir.realPathFileAlloc(io, ".", a), .authorized = true, .generation = 7, .date = 20240229, .time = "09:03", .title = title };
    var events: Recorder = .{};
    const nonce: [16]u8 = @splat(0x12);
    try post.publish(io, a, nonce, 1622924906, &events, Recorder.send);
    const name = "12121212121212121212121212121212.ics";
    const data = try tmp.dir.readFileAlloc(io, name, a, .limited(4096));
    try testing.expect(std.mem.find(u8, data, "DTSTAMP:20210605T202826Z\r\n") != null);
    try testing.expect(std.mem.find(u8, data, "UID:12121212121212121212121212121212@yassp\r\n") != null);
    try testing.expect(std.mem.find(u8, data, "DTSTART:20240229T090300\r\nSUMMARY:A\\,B\\;C\\\\D ") != null);
    var lines = std.mem.splitSequence(u8, data, "\r\n");
    while (lines.next()) |line| try testing.expect(line.len <= 75 and std.unicode.utf8ValidateSlice(line));
    const items = try ical.parse(a, data);
    try testing.expectEqual(1, items.len);
    try testing.expectEqualStrings(title, items[0].caption);
    try testing.expectEqualStrings("OnSchedulepostComplete", events.ids[1]);
    post.title = "Different title";
    events = .{};
    try testing.expectError(error.PathAlreadyExists, post.publish(io, a, nonce, 1, &events, Recorder.send));
    try testing.expectEqual(1, events.count);
    try testing.expectEqualStrings("OnSchedulepostBegin", events.ids[0]);
    try testing.expectEqualStrings(data, try tmp.dir.readFileAlloc(io, name, a, .limited(4096)));
}

test "calendar post rejects stale, unauthorized, malformed and redirected submissions without disclosure" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var post = Post{ .provider = "Local", .inbox = root, .generation = 1, .date = 20250228, .title = "Office" };
    var events: Recorder = .{};
    try testing.expectError(error.AccessDenied, post.submit(io, a, 1, &events, Recorder.send));
    post.authorized = true;
    try testing.expectError(error.StaleSelection, post.submit(io, a, 2, &events, Recorder.send));
    post.date = 20250229;
    try testing.expectError(error.InvalidCalendar, post.submit(io, a, 1, &events, Recorder.send));
    post.date = 20250228;
    for ([_]Bytes{ "24:01", "09:60", "0_:00", "+1:00" }) |bad| {
        post.time = bad;
        try testing.expectError(error.InvalidCalendar, post.submit(io, a, 1, &events, Recorder.send));
    }
    post.time = "";
    for ([_]Bytes{ "", "   ", "a\r\nEND:VEVENT", "\xff" }) |bad| {
        post.title = bad;
        try testing.expectError(error.InvalidCalendar, post.submit(io, a, 1, &events, Recorder.send));
    }
    post.title = "Office";
    post.provider = "Local\nReference1: bad";
    try testing.expectError(error.InvalidCalendar, post.submit(io, a, 1, &events, Recorder.send));
    post.provider = "Local";
    for ([_]Bytes{ "", "../external", "https://example.org/calendar", try std.fs.path.join(a, &.{ root, ".." }) }) |bad| {
        post.inbox = bad;
        try testing.expectError(error.UnsafePath, post.submit(io, a, 1, &events, Recorder.send));
    }
    var it = tmp.dir.iterate();
    try testing.expect(try it.next(io) == null);
    if (@import("builtin").os.tag != .windows) {
        try tmp.dir.createDirPath(io, "actual/inbox");
        try tmp.dir.symLink(io, "actual", "link", .{ .is_directory = true });
        post.inbox = try std.fs.path.join(a, &.{ root, "link", "inbox" });
        if (post.submit(io, a, 1, &events, Recorder.send)) |_| return error.FollowedLink else |_| {}
        const actual = try tmp.dir.openDir(io, "actual/inbox", .{ .iterate = true });
        defer actual.close(io);
        var contents = actual.iterate();
        try testing.expect(try contents.next(io) == null);
    }
    try testing.expectEqual(0, events.count);
}
