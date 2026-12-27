//! The calendar displays installed sensors; user posts go to an external PIM.
const std = @import("std");
const library = @import("../library.zig");
const charset = @import("../charset.zig");
const Pack = @import("../live_types.zig").Pack;
const http = @import("http.zig");
const cache = @import("calendar/cache.zig");
const ical = @import("calendar/ical.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;
const eq = std.ascii.eqlIgnoreCase;

pub const Day = ical.Day;
pub const Service = @import("calendar/service.zig").Service;
pub const View = struct {
    days: []const Day = &.{},
    foreground: i32 = -1,
    background: i32 = -1,
    highlight: i32 = -1,
    first_weekday: i32 = -1,
};

const Descriptor = struct {
    lines: std.mem.TokenIterator(u8, .any),

    fn open(io: Io, a: Allocator, root: Bytes) !Descriptor {
        const dir = try Io.Dir.openDirAbsolute(io, root, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io);
        const data = try charset.text(a, try library.descriptor(io, a, dir));
        if (std.mem.findScalar(u8, data, 0) != null) return error.InvalidDescriptor;
        return .{ .lines = std.mem.tokenizeAny(u8, data, "\r\n") };
    }

    fn next(self: *Descriptor) ?struct { Bytes, Bytes } {
        while (self.lines.next()) |line| {
            const key, const value = std.mem.cutScalar(u8, line, ',') orelse continue;
            return .{ std.mem.trim(u8, key, " \t"), std.mem.trim(u8, value, " \t") };
        }
        return null;
    }
};

pub fn address(io: Io, a: Allocator, root: Bytes) !Bytes {
    var descriptor = try Descriptor.open(io, a, root);
    return subscription(&descriptor);
}

fn subscription(descriptor: *Descriptor) !Bytes {
    var url: Bytes = "";
    var feed: ?Bytes = null;
    while (descriptor.next()) |pair| {
        const key, const value = pair;
        if (eq(key, "url")) url = value;
        if (eq(key, "feed") or eq(key, "icalurl") or eq(key, "ical.url") or eq(key, "subscribeurl") or eq(key, "ical")) feed = value;
    }
    const target = feed orelse url;
    _ = try http.parse(target);
    return target;
}

// Project discovery's decoded descriptor directly into a cache identity. A
// legacy DLL sensor or a broken URL must not hide other providers' schedules.
const Sensor = struct {
    root: Bytes,
    id: ?cache.Key,

    pub fn fromDescriptor(_: Io, _: Allocator, _: Allocator, _: Io.Dir, _: @import("../nar/types.zig").Kind, pack: Pack, _: Bytes, data: Bytes) !Sensor {
        var descriptor = Descriptor{ .lines = std.mem.tokenizeAny(u8, data, "\r\n") };
        const url = subscription(&descriptor) catch |err| switch (err) {
            error.InvalidUrl => return .{ .root = pack.path, .id = null },
        };
        return .{ .root = pack.path, .id = try cache.key(pack.path, url) };
    }
};

/// Request only the URL shown to the user. Check the current installation
/// again after networking, but never use a replacement URL for the request.
pub fn fetchAddress(io: Io, a: Allocator, base: Bytes, root: Bytes, url: Bytes, proxy: ?http.Proxy) !usize {
    const body = try http.get(io, a, url, ical.max_bytes, proxy);
    return finishFetch(io, a, base, root, url, body);
}

fn finishFetch(io: Io, a: Allocator, base: Bytes, root: Bytes, url: Bytes, body: Bytes) !usize {
    const requested = try cache.key(root, url);
    for (try library.discover(Sensor, io, a, base, .calendar_plugin, null)) |sensor| {
        if (!library.samePath(root, sensor.root)) continue;
        const current = sensor.id orelse return error.StaleSelection;
        if (!std.mem.eql(u8, &requested, &current)) return error.StaleSelection;
        return cache.store(io, a, base, requested, body);
    }
    return error.StaleSelection;
}

pub fn cachePath(io: Io, a: Allocator, base: Bytes, root: Bytes) !Bytes {
    const url = try address(io, a, root);
    return cache.cachePath(a, base, try cache.key(root, url));
}

fn color(value: Bytes) i32 {
    if (value.len == 7 and value[0] == '#') {
        for (value[1..]) |ch| if (!std.ascii.isHex(ch)) return -1;
        return std.fmt.parseInt(i32, value[1..], 16) catch -1;
    }
    var rgb: i32 = 0;
    var parts = std.mem.splitScalar(u8, value, ',');
    for (0..3) |_| {
        const channel = std.mem.trim(u8, parts.next() orelse return -1, " \t");
        const byte = std.fmt.parseInt(u8, channel, 10) catch return -1;
        rgb = (rgb << 8) | byte;
    }
    return if (parts.next() == null) rgb else -1;
}

// As in other SSP descriptors, a colour may also be given channel by channel.
// Never turn a missing channel into a spurious black component.
const Channels = struct {
    rgb: [3]?u8 = @splat(null),

    fn set(self: *Channels, name: Bytes, value: Bytes) ?i32 {
        if (name.len != 1) return null;
        const index = std.mem.findScalar(u8, "rgb", std.ascii.toLower(name[0])) orelse return null;
        self.rgb[index] = std.fmt.parseInt(u8, value, 10) catch null;
        var result: i32 = 0;
        for (self.rgb) |byte| result = (result << 8) | (byte orelse return null);
        return result;
    }
};

// Only settings expressible by the native calendar are applied; no images,
// filenames or layout coordinates supplied by the skin are opened or used.
fn applySkin(io: Io, a: Allocator, root: Bytes, view: *View) !void {
    var descriptor = try Descriptor.open(io, a, root);
    const Field = struct { names: []const Bytes, target: *i32, channels: Channels = .{} };
    var fields = [_]Field{
        .{ .names = &.{ "foreground", "font.color", "day.color" }, .target = &view.foreground },
        .{ .names = &.{ "background", "background.color" }, .target = &view.background },
        .{ .names = &.{ "highlight", "highlight.color", "current.color", "today.color" }, .target = &view.highlight },
    };
    while (descriptor.next()) |pair| {
        const key, const value = pair;
        if (eq(key, "first.weekday") or eq(key, "first_weekday") or eq(key, "firstweekday") or eq(key, "week.start")) {
            view.first_weekday = if (eq(value, "0") or eq(value, "sunday")) 0 else if (eq(value, "1") or eq(value, "monday")) 1 else -1;
            continue;
        }
        for (&fields) |*field| {
            for (field.names) |name| {
                if (eq(key, name)) {
                    field.target.* = color(value);
                } else if (key.len == name.len + 2 and key[name.len] == '.' and eq(key[0..name.len], name)) {
                    if (field.channels.set(key[name.len + 1 ..], value)) |rgb| field.target.* = rgb;
                }
            }
        }
    }
}

pub fn schedule(io: Io, a: Allocator, base: Bytes, skin: Bytes) !View {
    var view: View = .{};
    if (skin.len > 0) {
        for (try library.discover(Pack, io, a, base, .calendar_skin, null)) |pack| {
            if (!library.samePath(pack.path, skin)) continue;
            try applySkin(io, a, pack.path, &view);
            break;
        }
    }
    const dir = try Io.Dir.openDirAbsolute(io, base, .{ .follow_symlinks = false });
    defer dir.close(io);
    var events: std.ArrayList(ical.Event) = .empty;
    var budget: usize = 8 * ical.max_bytes;
    // Enumerate installed packages, not cache files: removing a sensor also
    // removes it from the read-only view, without ever consulting personal ICS.
    for (try library.discover(Sensor, io, a, base, .calendar_plugin, null)) |sensor| {
        const id = sensor.id orelse continue;
        const items = try cache.load(io, a, dir, id, &budget);
        if (events.items.len + items.len > ical.max_view_marks) return error.CalendarTooLarge;
        const start = events.items.len;
        try events.appendSlice(a, items);
        for (events.items[start..]) |*item| item.key = std.hash.Wyhash.hash(item.key, &id);
    }
    view.days = try ical.days(a, events.items);
    return view;
}

test "calendar sensor reads marked dates and reminds once across midnight, reload and expiry" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const dir = "calendar/plugin/plan";
    const url = "https://example.org/plan";
    try tmp.dir.createDirPath(io, dir);
    const root = try tmp.dir.realPathFileAlloc(io, dir, a);
    try tmp.dir.writeFile(io, .{ .sub_path = dir ++ "/descript.txt", .data = "name,Plan\nurl," ++ url });
    _ = try finishFetch(io, a, base, root, url,
        \\BEGIN:VCALENDAR
        \\BEGIN:VEVENT
        \\DTSTART:20241231
        \\DTEND:20250102
        \\SUMMARY:Break
        \\END:VEVENT
        \\BEGIN:VEVENT
        \\DTSTART:20250101T000200Z
        \\SUMMARY:Team\, A
        \\DESCRIPTION:Hall\nWest
        \\CATEGORIES:MEETING
        \\UID:1
        \\END:VEVENT
        \\BEGIN:VEVENT
        \\DTSTART;TZID=Asia/Tokyo:20250101T090200
        \\SUMMARY:Japan
        \\END:VEVENT
        \\BEGIN:VEVENT
        \\DTSTART;TZID=Invalid/Zone:20250101T000200
        \\SUMMARY:Unknown
        \\END:VEVENT
        \\BEGIN:VEVENT
        \\DTSTART:20250101T000200Z
        \\CLASS:PRIVATE
        \\SUMMARY:Private
        \\END:VEVENT
        \\BEGIN:VEVENT
        \\DTSTART:20250101T010000Z
        \\SUMMARY:Expired
        \\END:VEVENT
        \\END:VCALENDAR
    );
    var service: Service = .{};
    defer service.deinit();
    const owner: [32]u8 = @splat(1);
    try service.request(io, testing.allocator, base, "", owner, false);
    try service.finish();
    try testing.expect(try service.next(a, 1735689419) == null);
    service.read(20241231);
    const read = (try service.next(a, 1735689419)).?;
    try testing.expectEqualStrings("OnScheduleRead", read.id);
    try testing.expectEqualStrings("Break", read.refs[1].?);
    try testing.expect(try service.next(a, 1735689419) == null);
    const due = (try service.next(a, 1735689420)).?;
    try testing.expectEqualStrings("OnSchedule5MinutesToGo", due.id);
    try testing.expectEqualStrings("meeting", due.refs[0].?);
    try testing.expectEqualStrings("Team, A", due.refs[1].?);
    try testing.expectEqualStrings("Hall West", due.refs[2].?);
    try testing.expectEqualStrings("", due.refs[3].?);
    try service.request(io, testing.allocator, base, "", owner, false);
    try service.finish();
    try testing.expectEqualStrings("Japan", (try service.next(a, 1735689421)).?.refs[1].?);
    try testing.expect(try service.next(a, 1735689422) == null);
    service.read(20250101);
    for ([_]Bytes{ "Break", "Team, A", "Unknown", "Expired", "Japan" }) |caption| {
        const item = (try service.next(a, 1735689423)).?;
        try testing.expectEqualStrings("OnScheduleRead", item.id);
        try testing.expectEqualStrings(caption, item.refs[1].?);
    }
    try testing.expect(try service.next(a, 1735689423) == null);
    service.read(20250102);
    try testing.expect(try service.next(a, 1735693200) == null);
    // A second request supersedes the in-flight snapshot even if its worker
    // has already finished. Never report a hover against the discarded view.
    try service.request(io, testing.allocator, base, "", owner, true);
    try service.request(io, testing.allocator, base, "", owner, false);
    try service.finish();
    service.read(20250101);
    try testing.expect(try service.next(a, 1735693200) == null);
    try service.finish();
    service.read(20250101);
    try testing.expectEqualStrings("Break", (try service.next(a, 1735693200)).?.refs[1].?);
    try tmp.dir.deleteFile(io, dir ++ "/descript.txt");
    try service.request(io, testing.allocator, base, "", owner, false);
    try service.finish();
    service.read(20250101);
    try testing.expect(try service.next(a, 1735693200) == null);
}

test "calendar sensor reload retains due and identity without hiding newly discovered earlier reminders" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = "calendar/plugin/updates";
    const url = "https://example.org/updates";
    try tmp.dir.createDirPath(io, path);
    const root = try tmp.dir.realPathFileAlloc(io, path, a);
    try tmp.dir.writeFile(io, .{ .sub_path = path ++ "/descript.txt", .data = "name,Updates\nurl," ++ url });
    const first = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nDTSTART:20250101T000530Z\nUID:one\nSUMMARY:First\nEND:VEVENT\n";
    const updated = first ++
        "BEGIN:VEVENT\nDTSTART:20250101T000520Z\nUID:two\nSUMMARY:Added\nEND:VEVENT\n" ++
        "BEGIN:VEVENT\nDTSTART:20250101T000600Z\nUID:one\nSUMMARY:Next instance\nEND:VEVENT\n";
    _ = try finishFetch(io, a, base, root, url, first ++ "END:VCALENDAR\n");
    var service: Service = .{};
    defer service.deinit();
    const owner: [32]u8 = @splat(2);
    try service.request(io, testing.allocator, base, "", owner, false);
    try service.finish();
    try testing.expectEqualStrings("First", (try service.next(a, 1735689630)).?.refs[1].?);
    _ = try finishFetch(io, a, base, root, url, updated ++ "END:VCALENDAR\n");
    try service.request(io, testing.allocator, base, "", owner, false);
    try service.finish();
    const new = try service.next(a, 1735689635) orelse return error.MissingEarlierReminder;
    try testing.expectEqualStrings("Added", new.refs[1].?);
    try testing.expect(try service.next(a, 1735689635) == null);
    try testing.expectEqualStrings("Next instance", (try service.next(a, 1735689660)).?.refs[1].?);
    try service.request(io, testing.allocator, base, "", owner, false);
    try service.finish();
    try testing.expect(try service.next(a, 1735689661) == null);
}

test "calendar consent uses only validated subscription URLs from the installed descriptor" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "Descript.txt", .data = "charset,Shift_JIS\nname,\x82\xa0\nhomeurl,https://example.org/update\nURL, https://example.org/t.ics?a=1,2\n" });
    try testing.expectEqualStrings("https://example.org/t.ics?a=1,2", try address(io, a, root));
    try tmp.dir.writeFile(io, .{ .sub_path = "Descript.txt", .data = "name,Local\nurl,file:///local/user.ics" });
    try testing.expectError(error.InvalidUrl, address(io, a, root));
    try tmp.dir.writeFile(io, .{ .sub_path = "Descript.txt", .data = "name,No URL\ndllname,sensor.dll\nhomeurl,https://example.org" });
    try testing.expectError(error.InvalidUrl, address(io, a, root));
}

test "calendar replacement in the same folder cannot export old data or complete the previous fetch" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const dir = "calendar/plugin/installed";
    const path = dir ++ "/descript.txt";
    const old = "https://example.org/old.ics";
    const new = "https://example.org/new.ics";
    const input = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nDTSTART:20260101\nSUMMARY:Old\nEND:VEVENT\nEND:VCALENDAR\n";
    try tmp.dir.createDirPath(io, dir);
    const root = try tmp.dir.realPathFileAlloc(io, dir, a);
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "name,Calendar\nurl," ++ old });
    _ = try finishFetch(io, a, base, root, old, input);
    try Io.Dir.cwd().access(io, try cachePath(io, a, base, root), .{});
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = "name,Calendar\nurl," ++ new });
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, try cachePath(io, a, base, root), .{}));
    try testing.expectEqual(0, (try schedule(io, a, base, "")).days.len);
    try testing.expectError(error.StaleSelection, finishFetch(io, a, base, root, old, input));
    try tmp.dir.createDirPath(io, "calendar/plugin/broken");
    try tmp.dir.writeFile(io, .{ .sub_path = "calendar/plugin/broken/descript.txt", .data = "name,Unconfigured" });
    _ = try finishFetch(io, a, base, root, new, "BEGIN:VCALENDAR\nBEGIN:VEVENT\nDTSTART:20260101\nSUMMARY:New\nEND:VEVENT\nEND:VCALENDAR\n");
    const view = try schedule(io, a, base, "");
    try testing.expectEqual(1, view.days.len);
    try testing.expectEqualStrings("New", view.days[0].text);
    try tmp.dir.deleteFile(io, path);
    try testing.expectError(error.StaleSelection, finishFetch(io, a, base, root, new, input));
}

test "calendar ignores removed providers and only applies an installed native palette" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "Calendar/Plugin/dates");
    try tmp.dir.createDirPath(io, "Calendar/Skin/sky");
    const root = try tmp.dir.realPathFileAlloc(io, "Calendar/Plugin/dates", a);
    const skin = try tmp.dir.realPathFileAlloc(io, "Calendar/Skin/sky", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "Calendar/Plugin/dates/descript.txt", .data = "name,Dates\nurl,https://example.org/test.ics" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Calendar/Skin/sky/descript.txt", .data = "name,Sky\nforeground,16, 32, 64\nbackground,#abcdef\nhighlight,256,1,1\nfirst.weekday,1\n" });
    _ = try finishFetch(io, a, base, root, "https://example.org/test.ics", "BEGIN:VCALENDAR\nBEGIN:VEVENT\nDTSTART:20250702\nSUMMARY:Birthday\nEND:VEVENT\nEND:VCALENDAR\n");
    const view = try schedule(io, a, base, skin);
    try testing.expectEqual(0x102040, view.foreground);
    try testing.expectEqual(0xabcdef, view.background);
    try testing.expectEqual(-1, view.highlight);
    try testing.expectEqual(1, view.first_weekday);
    try testing.expectEqual(1, view.days.len);
    try testing.expectEqualStrings("Birthday", view.days[0].text);
    try tmp.dir.writeFile(io, .{ .sub_path = "Calendar/Skin/sky/descript.txt", .data = "name,Sky\nfont.color.g,34\nfont.color.r,17\nfont.color.b,51\ncurrent.color,#ff0011\nweek.start,sunday" });
    const changed = try schedule(io, a, base, skin);
    try testing.expectEqual(0x112233, changed.foreground);
    try testing.expectEqual(0xff0011, changed.highlight);
    try testing.expectEqual(0, changed.first_weekday);
    try tmp.dir.deleteFile(io, "Calendar/Plugin/dates/descript.txt");
    try tmp.dir.deleteFile(io, "Calendar/Skin/sky/descript.txt");
    const after = try schedule(io, a, base, skin);
    try testing.expectEqual(0, after.days.len);
    try testing.expectEqual(-1, after.first_weekday);
    try testing.expectEqual(-1, after.background);
}
