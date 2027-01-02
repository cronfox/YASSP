const std = @import("std");
const http = @import("http.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;
const feed = @import("headline/feed.zig");
const charset = @import("../charset.zig");
const library = @import("../library.zig");
const Event = @import("../live_types.zig").Event;
const appendText = @import("../sakura/translate.zig").appendText;
const wrapper = @import("../wrapper.zig");
const protocol = @import("../protocol.zig");
const mem = std.mem;
const eql = std.ascii.eqlIgnoreCase;
const max_bytes = 4 * 1024 * 1024;
const max_items = 128;
const permissions: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file;

pub const Item = feed.Item;
pub const Result = struct {
    title: Bytes,
    website: Bytes,
    items: []const Item,
    rss: bool = false,
    url: Bytes = "",
    page: usize = 10,
    // Borrowed until the controller acknowledges successful presentation.
    pending: ?Bytes = null,
};

/// A consent snapshot. The worker must not substitute a newly configured
/// target or executable if the selected package changes while the UI is open.
pub const Sensor = struct {
    root: Bytes,
    inode: Io.File.INode,
    descriptor: Bytes,
    name: Bytes,
    url: Bytes,
    website: Bytes,
    address: Bytes,
    rss: bool,
    page: usize,
    always: bool,
    module: ?Module,
    wine: wrapper.Wine = .{},
};

const Module = struct {
    path: Bytes,
    inode: Io.File.INode,
    size: u64,
    mtime: ?Io.Timestamp,

    fn resolve(io: Io, a: Allocator, root: Bytes) !Module {
        const path = try @import("../ghost.zig").findModule(io, a, "headline", root);
        const stat = try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
        if (stat.kind != .file) return error.UnsafePath;
        return .{ .path = path, .inode = stat.inode, .size = stat.size, .mtime = stat.mtime };
    }
};

fn openRoot(io: Io, root: Bytes) !Io.Dir {
    return Io.Dir.openDirAbsolute(io, root, .{ .iterate = true, .follow_symlinks = false });
}

fn display(a: Allocator, value: Bytes) !Bytes {
    if (value.len == 0 or value.len > 1024) return error.InvalidDescriptor;
    if (mem.findAny(u8, value, "\\%") == null) return feed.text(a, value);
    var out: std.ArrayList(u8) = .empty;
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        if (value[i] == '\\' or value[i] == '%') {
            if (value[i] != '\\' or i + 1 >= value.len or (value[i + 1] != '\\' and value[i + 1] != '%'))
                return error.InvalidDescriptor;
            i += 1;
        }
        try out.append(a, value[i]);
    }
    return feed.text(a, out.items);
}

pub fn sensor(io: Io, a: Allocator, root: Bytes) !Sensor {
    const dir = try openRoot(io, root);
    defer dir.close(io);
    const raw = try library.descriptor(io, a, dir);
    const text = try charset.text(a, raw);
    if (mem.findScalar(u8, text, 0) != null) return error.InvalidDescriptor;
    var fields: struct {
        name: Bytes = "",
        type: Bytes = "headline",
        url: Bytes = "",
        openurl: Bytes = "",
        feed: Bytes = "",
        lineperpage: Bytes = "",
        alwaysdisplay: Bytes = "",
    } = .{};
    var lines = mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const pair = mem.cutScalar(u8, line, ',') orelse continue;
        const key = mem.trim(u8, pair[0], " \t");
        const value = mem.trim(u8, pair[1], " \t");
        if (value.len == 0) continue;
        inline for (comptime std.meta.fieldNames(@TypeOf(fields))) |field| {
            if (eql(key, field)) {
                @field(fields, field) = value;
                break;
            }
        }
    }
    const rss = eql(fields.type, "rss");
    if (!rss and !eql(fields.type, "headline")) return error.InvalidDescriptor;
    _ = try http.parse(fields.url);
    if (rss) _ = try http.parse(fields.feed);
    if (fields.openurl.len != 0) _ = try http.parse(fields.openurl);
    const page = std.fmt.parseUnsigned(usize, fields.lineperpage, 10) catch 0;
    return .{
        .root = root,
        .inode = (try dir.stat(io)).inode,
        .descriptor = raw,
        .name = try display(a, fields.name),
        .url = fields.url,
        .website = if (fields.openurl.len != 0) fields.openurl else fields.url,
        .address = if (rss) fields.feed else fields.url,
        .rss = rss,
        .page = if (page != 0) @min(page, max_items) else if (rss) 20 else 10,
        .always = mem.eql(u8, fields.alwaysdisplay, "1"),
        .module = if (rss) null else try Module.resolve(io, a, root),
    };
}

pub fn address(io: Io, a: Allocator, root: Bytes) !Bytes {
    return (try sensor(io, a, root)).address;
}

pub fn read(io: Io, a: Allocator, exe: Bytes, root: Bytes) !Result {
    return readSensor(io, a, exe, try sensor(io, a, root), null);
}

fn checkedRoot(io: Io, s: Sensor) !Io.Dir {
    const dir = try openRoot(io, s.root);
    errdefer dir.close(io);
    var scratch = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    if ((try dir.stat(io)).inode != s.inode or !mem.eql(u8, s.descriptor, try library.descriptor(io, a, dir)))
        return error.StaleSensor;
    if (s.module) |old| {
        const now = try Module.resolve(io, a, s.root);
        if (!mem.eql(u8, now.path, old.path) or now.inode != old.inode or now.size != old.size or !std.meta.eql(now.mtime, old.mtime))
            return error.StaleSensor;
    }
    return dir;
}

pub fn readSensor(io: Io, a: Allocator, exe: Bytes, s: Sensor, proxy: ?http.Proxy) !Result {
    (try checkedRoot(io, s)).close(io);
    const response = try http.download(io, a, s.address, max_bytes, proxy);
    const dir = try checkedRoot(io, s);
    defer dir.close(io);
    const base = try http.parse(response.url);
    if (s.rss) return readRss(io, a, dir, s, base, response.body) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return error.InvalidFeed,
    };
    const items = readModule(io, a, dir, exe, s, base, response.body) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        else => return error.InvalidHeadline,
    };
    return reading(s, items, response.body);
}

fn reading(s: Sensor, items: []const Item, pending: ?Bytes) Result {
    return .{
        .title = s.name,
        .website = s.website,
        .url = s.url,
        .rss = s.rss,
        .page = s.page,
        .items = items,
        .pending = if (s.always or items.len == 0) null else pending,
    };
}

fn previous(io: Io, dir: Io.Dir, filename: Bytes) !?Io.File {
    const stat = dir.statFile(io, filename, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return null,
        else => return err,
    };
    if (stat.kind != .file or stat.nlink != 1 or stat.size > max_bytes) return error.UnsafePath;
    return try dir.openFile(io, filename, .{ .follow_symlinks = false });
}

const rss_cache = ".yassp-rss";
const module_cache = ".yassp-headline.html";

/// Process an already downloaded feed using the sensor's checked package directory.
pub fn readRss(io: Io, a: Allocator, dir: Io.Dir, s: Sensor, base: std.Uri, body: Bytes) !Result {
    const raw = if (mem.startsWith(u8, body, "\u{feff}")) body[3..] else body;
    const xml = try charset.decode(a, raw, try feed.encoding(raw));
    const items = try feed.parse(a, xml, base, s.page);
    if (s.always or items.len == 0) return reading(s, items, null);

    // Compare the actual headlines, not the file's build timestamp. Keep no
    // copy of the feed content in the package.
    var hash = std.crypto.hash.Blake3.init(.{});
    hash.update(s.address);
    for (items) |item| {
        inline for (comptime std.meta.fieldNames(Item)) |name| {
            hash.update("\x00");
            hash.update(@field(item, name));
        }
    }
    const digest = try a.alloc(u8, 32);
    hash.final(digest);
    if (try previous(io, dir, rss_cache)) |file| {
        defer file.close(io);
        var old: [33]u8 = undefined;
        const n = try file.readPositionalAll(io, &old, 0);
        if (mem.eql(u8, old[0..n], digest)) return reading(s, &.{}, null);
    }
    return reading(s, items, digest);
}

/// Call only after the Ghost accepted the result or its fallback was shown.
/// A failed dispatch leaves no staged file and the preceding snapshot intact.
pub fn delivered(io: Io, a: Allocator, s: Sensor, result: Result) !void {
    const bytes = result.pending orelse return;
    const dir = try checkedRoot(io, s);
    defer dir.close(io);
    const filename = if (s.rss) rss_cache else module_cache;
    const actual = library.childName(io, a, dir, filename) catch |err| switch (err) {
        error.FileNotFound => filename,
        else => return err,
    };
    if (!mem.eql(u8, actual, filename)) return error.UnsafePath;
    if (try previous(io, dir, filename)) |file| file.close(io);
    var cache = dir.createFileAtomic(io, filename, .{ .replace = true, .permissions = permissions }) catch |err| switch (err) {
        error.ReadOnlyFileSystem, error.AccessDenied, error.PermissionDenied => return,
        else => return err,
    };
    defer cache.deinit(io);
    try cache.file.writeStreamingAll(io, bytes);
    try cache.replace(io);
}

fn moduleMessage(a: Allocator, wire: Bytes) !protocol.Message {
    if (wire.len > max_bytes) return error.InvalidHeadline;
    const reply = try protocol.parse(a, wire);
    if (reply.protocol != .headline or (reply.status != 200 and reply.status != 204)) return error.InvalidHeadline;
    return reply;
}

fn moduleItems(a: Allocator, wire: Bytes, encoding: Bytes, base: std.Uri) ![]const Item {
    const reply = try moduleMessage(a, wire);
    var list: std.ArrayList(Item) = .empty;
    for (reply.headers) |header| {
        if (!eql(header.name, "Headline")) continue;
        const value = try charset.decode(a, header.value, reply.get("Charset") orelse encoding);
        var parts = mem.splitScalar(u8, value, 1);
        const title = try feed.text(a, parts.first());
        if (title.len == 0) continue;
        const url = if (parts.next()) |raw| try feed.link(a, base, raw) else "";
        try list.append(a, .{ .title = title, .url = url });
        if (list.items.len == max_items) break;
    }
    return list.items;
}

fn execute(io: Io, a: Allocator, client: *@import("../ipc.zig").Client, path: Bytes, wine: bool, encoding: Bytes, base: std.Uri) ![]const Item {
    if (mem.findAny(u8, path, "\r\n\x00") != null) return error.UnsafePath;
    const local = if (wine) blk: {
        const dos = try a.print("Z:{s}", .{path});
        mem.replaceScalar(u8, dos, '/', '\\');
        break :blk dos;
    } else path;
    const request = try a.print("GET Headline HEADLINE/2.0\r\nCharset: {s}\r\nSender: YASSP\r\nOption: url\r\nPath: {s}\r\n\r\n", .{ encoding, try charset.encode(a, local, encoding) });
    const reply = try client.call(io, a, .request, request);
    if (reply.kind != .response) return error.InvalidHeadline;
    return moduleItems(a, reply.payload, encoding, base);
}

fn readModule(io: Io, a: Allocator, dir: Io.Dir, exe: Bytes, s: Sensor, base: std.Uri, body: Bytes) ![]const Item {
    const dll = s.module.?.path;
    const wine = try wrapper.needsWine(io, dll);
    var client = try wrapper.spawn(io, std.heap.smp_allocator, a, exe, "headline", dll, s.wine);
    defer client.close(io);
    const hello = try client.call(io, a, .request, "GET Version HEADLINE/2.0\r\nCharset: UTF-8\r\nSender: YASSP\r\n\r\n");
    if (hello.kind != .response) return error.InvalidHeadline;
    const version = try moduleMessage(a, hello.payload);
    const encoding = version.get("RequestCharset") orelse version.get("Charset") orelse "UTF-8";

    // HEADLINE/2.0 receives a path, never downloaded bytes as a command.
    // Keep the old document until the new one has been parsed successfully.
    const filename = module_cache;
    var old: []const Item = &.{};
    if (!s.always) {
        if (try previous(io, dir, filename)) |file| {
            defer file.close(io);
            var buf: [Io.Dir.max_path_bytes]u8 = undefined;
            old = try execute(io, a, &client, buf[0..try file.realPath(io, &buf)], wine, encoding, base);
        }
    }
    var temp = try dir.createFileAtomic(io, filename, .{ .replace = true, .permissions = permissions });
    defer temp.deinit(io);
    try temp.file.writeStreamingAll(io, body);
    var buf: [Io.Dir.max_path_bytes]u8 = undefined;
    const path = buf[0..try temp.file.realPath(io, &buf)];
    temp.file.close(io);
    temp.file_open = false;
    const items = try execute(io, a, &client, path, wine, encoding, base);
    if (items.len == 0) return error.InvalidHeadline;
    if (old.len == items.len) {
        for (items, old) |now, before| {
            if (!mem.eql(u8, now.title, before.title) or !mem.eql(u8, now.url, before.url)) return items;
        }
        return &.{};
    }
    return items;
}

fn escaped(a: Allocator, value: Bytes) !Bytes {
    if (mem.findAny(u8, value, "\\%\r\n\x00") == null) return value;
    var out: std.ArrayList(u8) = .empty;
    try appendText(a, &out, value);
    return out.items;
}

fn buildEvent(a: Allocator, id: Bytes, refs: []const ?Bytes) !Event {
    return .{ .id = id, .refs = try a.dupe(?Bytes, refs), .sender_type = "external,headline", .confine_reply = true };
}

fn statusEvents(a: Allocator, rss: bool, comptime suffix: Bytes, refs: []const ?Bytes) ![]const Event {
    const list = try a.alloc(Event, if (rss) 2 else 1);
    list[list.len - 1] = try buildEvent(a, "OnHeadlinesense" ++ suffix, refs);
    if (rss) {
        list[0] = list[1];
        list[0].id = "OnRSS" ++ suffix;
    }
    return list;
}

pub fn begin(a: Allocator, s: Sensor) ![]const Event {
    return statusEvents(a, s.rss, "Begin", &.{ try escaped(a, s.name), try escaped(a, s.url) });
}

pub fn failure(a: Allocator, rss: bool, err: anyerror) ![]const Event {
    const reason: Bytes = switch (err) {
        error.InvalidFeed, error.InvalidHeadline => "can't analyze",
        else => "can't download",
    };
    return statusEvents(a, rss, "Failure", &.{reason});
}

/// The first OnRSS event takes precedence: the subsequent Headline events
/// are the UKADOC fallback for a Ghost that returned 204 to OnRSS.
pub fn events(a: Allocator, result: Result) ![]const Event {
    if (result.items.len == 0) return statusEvents(a, result.rss, "Complete", &.{"no update"});
    const site = try escaped(a, if (result.url.len == 0) result.website else result.url);
    const title = try escaped(a, result.title);
    const pages = (result.items.len - 1) / result.page + 1;
    const start: usize = @intFromBool(result.rss);
    const list = try a.alloc(Event, pages + start);
    if (result.rss) {
        const refs = try a.alloc(?Bytes, result.items.len + 2);
        refs[0] = title;
        refs[1] = site;
        for (result.items, refs[2..]) |item, *ref| {
            var out: std.ArrayList(u8) = .empty;
            for ([_]Bytes{ item.title, item.url, item.date, item.author, item.summary }, 0..) |value, i| {
                if (i != 0) try out.append(a, 1);
                try appendText(a, &out, value);
            }
            ref.* = out.items;
        }
        list[0] = .{ .id = "OnRSSComplete", .refs = refs, .sender_type = "external,headline", .confine_reply = true };
    }
    for (list[start..], 0..) |*page, i| {
        const phase: Bytes = if (pages == 1) "First and Last" else if (i == 0) "First" else if (i + 1 == pages) "Last" else "Next";
        const items = result.items[i * result.page .. @min((i + 1) * result.page, result.items.len)];
        var out: std.ArrayList(u8) = .empty;
        try appendTitles(a, &out, items, false);
        page.* = try buildEvent(a, "OnHeadlinesense.OnFind", &.{ title, site, phase, out.items });
    }
    return list;
}

fn appendTitles(a: Allocator, out: *std.ArrayList(u8), items: []const Item, first_break: bool) !void {
    for (items, 0..) |item, i| {
        // End the optional newline argument with an empty literal section.
        // It cannot absorb a bracketed title or change the Ghost's speaker.
        if (first_break or i != 0) try out.appendSlice(a, "\\n\\_?\\_?");
        try appendText(a, out, item.title);
    }
}

pub fn fallback(a: Allocator, result: Result) !Bytes {
    if (result.items.len == 0) return "";
    var out: std.ArrayList(u8) = .empty;
    try out.appendSlice(a, "\\0");
    try appendText(a, &out, result.title);
    try appendTitles(a, &out, result.items, true);
    try out.appendSlice(a, "\\e");
    return out.items;
}

test "Explorer headline Atom skips non-alternate links and resolves xml:base without exposing tags or delimiters" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try feed.parse(a,
        \\<?xml version="1.0"?><atom:feed xml:base="../news/">
        \\<atom:entry><title type='html'>&lt;i&gt;A &amp;amp; B&lt;/i&gt;</title>
        \\<link rel="self" href="wrong"/><link href='1?a=b&amp;c=d' rel='alternate'/>
        \\<author><name>作者</name><email>not the name</email></author>
        \\<updated>2026-10-05T06:41:09.700Z</updated><summary>one
        \\two</summary></atom:entry><entry><title><![CDATA[<plain>]]></title>
        \\<link href="javascript:run()"/></entry></atom:feed>
    , try http.parse("https://news.example/d/feed.xml"), 20);
    try testing.expectEqual(2, list.len);
    try testing.expectEqualStrings("A & B", list[0].title);
    try testing.expectEqualStrings("https://news.example/news/1?a=b&c=d", list[0].url);
    try testing.expectEqualStrings("作者", list[0].author);
    try testing.expectEqualStrings("2026,10,5,6,41,9", list[0].date);
    try testing.expectEqualStrings("one two", list[0].summary);
    try testing.expectEqualStrings("<plain>", list[1].title);
    try testing.expectEqualStrings("", list[1].url);
}

test "Explorer headline rejects malformed feeds, out-of-band XML entities and hidden controls" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const base = try http.parse("https://news.example/");
    for ([_]Bytes{
        "<!DOCTYPE rss SYSTEM 'file:///tmp/x'><rss/>",
        "<rss><channel><item><title>&#1;X</title></item></channel></rss>",
        "<feed><entry><title>a</title></feed>",
        "<html><item><title>not a feed</title></item></html>",
        "<rss><channel><item><title>&unknown;</title></item></channel></rss>",
    }) |bad| try testing.expectError(error.InvalidFeed, feed.parse(arena.allocator(), bad, base, 20));
}

test "Explorer headline consent uses feed rather than website, pins descriptor and reads an actual RSS response" {
    const Fixture = struct {
        fn serve(io: Io, server: *Io.net.Server) !void {
            const stream = try server.accept(io);
            defer stream.close(io);
            var buf: [1024]u8 = undefined;
            var reader = stream.reader(io, &buf);
            try testing.expectEqualStrings("GET /dir/rss HTTP/1.1\r", try reader.interface.takeDelimiterExclusive('\n'));
            while ((try reader.interface.takeDelimiterExclusive('\n')).len > 1) {}
            var writer = stream.writer(io, &.{});
            try writer.interface.writeAll("HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n" ++
                "<?xml version='1.0' encoding='UTF-8'?><rss><channel><title>Channel</title>" ++
                "<item><title>日 &amp; &#x6708; \\![raise,OnBad]%username</title><link>../read?a=b&amp;x=y</link>" ++
                "<pubDate>Wed, 02 Oct 2002 08:00:01 GMT</pubDate><dc:creator>Me</dc:creator>" ++
                "<description><![CDATA[<p>今日 &amp; 明日</p>]]></description></item>" ++
                "<item><title>Not on first page</title></item></channel></rss>");
        }
    };
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    const feed_url = try a.print("http://127.0.0.1:{d}/dir/rss", .{server.socket.address.getPort()});
    const descriptor = try a.print("charset,UTF-8\nname,新聞\ntype,RSS\nurl,https://news.example/\nfeed,{s}\nlineperpage,1\n", .{feed_url});
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = descriptor });
    try testing.expectEqualStrings(feed_url, try address(io, a, root));
    const s = try sensor(io, a, root);
    try testing.expectEqualStrings("OnRSSBegin", (try begin(a, s))[0].id);
    try testing.expectEqualStrings("can't analyze", (try failure(a, s.rss, error.InvalidFeed))[1].refs[0].?);
    var task = try io.concurrent(Fixture.serve, .{ io, &server });
    const result = readSensor(io, a, "", s, null) catch |err| {
        _ = task.cancel(io) catch {};
        return err;
    };
    try task.await(io);
    const sequence = try events(a, result);
    try testing.expectEqualStrings("OnRSSComplete", sequence[0].id);
    try testing.expect(!sequence[0].external and !sequence[1].external);
    try testing.expect(sequence[0].confine_reply and sequence[1].confine_reply);
    try testing.expectEqualStrings("external,headline", sequence[0].sender_type);
    try testing.expectEqualStrings("新聞", sequence[0].refs[0].?);
    try testing.expectEqualStrings("https://news.example/", sequence[0].refs[1].?);
    try testing.expectEqual(3, sequence[0].refs.len);
    try testing.expectEqualStrings(try a.print("日 & 月 \\\\![raise,OnBad]\\%username\x01http://127.0.0.1:{d}/read?a=b&x=y\x012002,10,2,8,0,1\x01Me\x01今日 & 明日", .{server.socket.address.getPort()}), sequence[0].refs[2].?);
    try testing.expectEqualStrings("First and Last", sequence[1].refs[2].?);
    try testing.expectEqualStrings("日 & 月 \\\\![raise,OnBad]\\%username", sequence[1].refs[3].?);
    try testing.expect(mem.endsWith(u8, try fallback(a, result), "日 & 月 \\\\![raise,OnBad]\\%username\\e"));
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "name,Other\ntype,rss\nurl,https://news.example/\nfeed,file:///tmp/x" });
    try testing.expectError(error.InvalidUrl, address(io, a, root));
    try testing.expectError(error.StaleSensor, readSensor(io, a, "", s, null));
}

test "Explorer headline detects replaced native module before contacting the site" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "name,News\ndllname,news.dll\nurl,http://127.0.0.1:1/" });
    try tmp.dir.writeFile(io, .{ .sub_path = "news.dll", .data = "original" });
    const s = try sensor(io, a, root);
    const accepted = reading(s, &.{.{ .title = "First" }}, "<html>First</html>");
    try delivered(io, a, s, accepted);
    const pending = reading(s, &.{.{ .title = "Second" }}, "<html>Second</html>");
    try tmp.dir.rename("news.dll", tmp.dir, "old.dll", io);
    try tmp.dir.writeFile(io, .{ .sub_path = "news.dll", .data = "replacement" });
    try testing.expectError(error.StaleSensor, checkedRoot(io, s));
    try testing.expectError(error.StaleSensor, delivered(io, a, s, pending));
    var buf: [64]u8 = undefined;
    try testing.expectEqualStrings("<html>First</html>", try tmp.dir.readFile(io, module_cache, &buf));
}

test "Explorer headline RSS 1.0 compares decoded entries, not build metadata, unless alwaysdisplay" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "name,Site\ntype,rss\nurl,https://site.example/\nfeed,https://site.example/rss" });
    var s = try sensor(io, a, root);
    const base = try http.parse(s.address);
    const body = "<?xml version='1.0' encoding='Shift_JIS'?><rdf:RDF><item><title>\x82\xa0</title></item></rdf:RDF>";
    try testing.expectEqualStrings("あ", (try readRss(io, a, tmp.dir, s, base, body)).items[0].title);
    // Failed dispatch: another read must still offer the same headline.
    const retry = try readRss(io, a, tmp.dir, s, base, body);
    try testing.expectEqual(1, retry.items.len);
    try delivered(io, a, s, retry);
    const result = try readRss(io, a, tmp.dir, s, base, body ++ "<!--new timestamp-->");
    const list = try events(a, result);
    try testing.expectEqualStrings("no update", list[0].refs[0].?);
    try testing.expectEqualStrings("OnHeadlinesenseComplete", list[1].id);
    try testing.expectEqualStrings("", try fallback(a, result));
    s.always = true;
    try testing.expectEqualStrings("あ", (try readRss(io, a, tmp.dir, s, base, body)).items[0].title);
}

test "Explorer headline bracketed titles survive line breaks in OnFind and fallback" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const result: Result = .{
        .title = "Press",
        .website = "https://news.example/",
        .items = &.{ .{ .title = "[Breaking] first" }, .{ .title = "Story[2]" }, .{ .title = "[open" } },
    };
    const list = try events(a, result);
    const Player = @import("../player.zig").Player;
    var player = Player.init(testing.allocator, 0, 10);
    defer player.deinit();
    const titles = "[Breaking] first\nStory[2]\n[open";
    try player.start(try a.print("\\_q\\1{s} tail\\e", .{list[0].refs[3].?}), true, 0);
    _ = try player.step(0);
    const actors = try player.actors(a);
    try testing.expectEqualStrings("", actors[0].text);
    try testing.expectEqualStrings(titles ++ " tail", actors[1].text);

    try player.start(try fallback(a, result), true, 0);
    _ = try player.step(10000);
    try testing.expectEqualStrings("Press\n" ++ titles, (try player.actors(a))[0].text);
}

test "Explorer headline module reply uses its charset, sanitizes control data and pages OnFind" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const list = try moduleItems(a, "HEADLINE/2.0 200 OK\r\nCharset: Shift_JIS\r\n" ++
        "Headline: \x82\xa0\x01story\r\nHeadline: two\x01file:///bad\r\nHeadline: three\r\n\r\n", "UTF-8", try http.parse("https://site.example/dir/"));
    try testing.expectEqualStrings("あ", list[0].title);
    try testing.expectEqualStrings("https://site.example/dir/story", list[0].url);
    try testing.expectEqualStrings("", list[1].url);
    const sequence = try events(a, .{ .title = "News", .website = "https://site.example/", .items = list, .page = 1 });
    try testing.expectEqual(3, sequence.len);
    for (sequence, [_]Bytes{ "First", "Next", "Last" }) |event, phase| {
        try testing.expectEqualStrings("OnHeadlinesense.OnFind", event.id);
        try testing.expectEqualStrings(phase, event.refs[2].?);
    }
}
