//! Download to a private, single-use archive. Only the supervisor can
//! publish it, after rechecking the resident and active package reservations.
const std = @import("std");
const testing = std.testing;
const n = @import("types.zig");
const nar = @import("../nar.zig");
const requests = @import("requests.zig");
const http = @import("../explorer/http.zig");
const feed = @import("../explorer/headline/feed.zig");
const Archive = @import("../explorer/publish/archive.zig");
const updates = @import("../library/updates.zig");
const tree = @import("../explorer/update/tree.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = n.Bytes;

pub const Job = struct {
    io: Io,
    gpa: Allocator,
    owner: [32]u8,
    scope: u32,
    depth: u8,
    request: requests.Request,
    // Supervisor-only: retain the initiating gesture's review requirement.
    review: bool = true,
    path: Bytes,
    done: Io.Event = .unset,
    task: Io.Future(anyerror!void),

    pub fn start(io: Io, gpa: Allocator, base: Bytes, owner: [32]u8, scope: u32, depth: u8, request: requests.Request) !*Job {
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        var nonce: [16]u8 = undefined;
        io.random(&nonce);
        const name = ".yassp-download-".* ++ std.fmt.bytesToHex(nonce, .lower) ++ ".nar".*;
        const path = try std.fs.path.join(gpa, &.{ base, &name });
        errdefer gpa.free(path);
        const url = try gpa.dupe(u8, request.value);
        errdefer gpa.free(url);
        const file = try Io.Dir.cwd().createFile(io, path, .{
            .exclusive = true,
            .permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file,
        });
        errdefer {
            file.close(io);
            Io.Dir.cwd().deleteFile(io, path) catch {};
        }
        job.* = .{
            .io = io,
            .gpa = gpa,
            .owner = owner,
            .scope = scope,
            .depth = depth,
            .path = path,
            .request = .{ .kind = request.kind, .value = url },
            .task = undefined,
        };
        job.task = try io.concurrent(run, .{ job, file });
        return job;
    }

    fn run(self: *Job, file: Io.File) anyerror!void {
        defer self.done.set(self.io);
        defer file.close(self.io);
        var pool = std.heap.ArenaAllocator.init(self.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        const url = self.request.value;
        switch (self.request.kind) {
            .path => unreachable,
            .nar => {
                const response = try http.packageWithStatus(self.io, a, url, 64 << 20, &self.request.status);
                errdefer self.request.notePartial(self.io, file, self.path);
                try file.writeStreamingAll(self.io, response.body);
            },
            .feed => try register(self.io, a, file, url, try http.packageWithStatus(self.io, a, url, 4 << 20, &self.request.status)),
            .homeurl => try collect(self.io, self.gpa, a, file, url),
        }
    }

    pub fn destroy(self: *Job) void {
        self.task.cancel(self.io) catch {};
        Io.Dir.cwd().deleteFile(self.io, self.path) catch |err| std.log.warn("temporary NAR: {t}", .{err});
        self.gpa.free(self.request.value);
        self.gpa.free(self.path);
        self.gpa.destroy(self);
    }
};

fn register(io: Io, a: Allocator, file: Io.File, url: Bytes, response: http.Response) !void {
    // Relative links belong to the final document, not the subscription URL.
    const base = try http.parse(response.url);
    const data = std.mem.cutPrefix(u8, response.body, "\u{feff}") orelse response.body;
    const xml = try @import("../charset.zig").decode(a, data, try feed.encoding(data));
    const site = try feed.publishingSite(a, xml, base) orelse url;
    // Do not copy XML titles into line-based control files. The address is
    // already validated; a stable folder permits separate feeds on one site.
    const host = base.host.?.percent_encoded;
    const key = std.hash.Wyhash.hash(0, url);
    const name = try a.print("{s} ({x})", .{ host, key });
    var buffer: [8192]u8 = undefined;
    var archive: Archive = .{ .writer = file.writer(io, &buffer), .a = a };
    try archive.add("install.txt", try a.print("charset,UTF-8\ntype,headline\nname,{s}\ndirectory,rss-{x}\n", .{ name, key }));
    try archive.add("descript.txt", try a.print("charset,UTF-8\ntype,rss\nname,{s}\nurl,{s}\nfeed,{s}\n", .{ name, site, url }));
    try archive.finish();
}

fn prefixFor(a: Allocator, url: Bytes) !Bytes {
    for ([_]Bytes{ "updates2.dau", "updates.txt" }) |name| {
        if (std.mem.cutSuffix(u8, url, name)) |prefix| if (std.mem.endsWith(u8, prefix, "/")) return prefix;
    }
    return if (std.mem.endsWith(u8, url, "/")) url else try a.print("{s}/", .{url});
}

fn records(a: Allocator, manifest: Bytes, txt: bool) ![]const updates.Record {
    if (std.mem.countScalar(u8, manifest, '\n') > 65534) return error.TooManyFiles;
    const entries = try if (txt) updates.parseTxt(a, manifest) else updates.parseDau(a, manifest);
    if (entries.len >= 65534) return error.TooManyFiles; // reserve the inventory entry
    var install = false;
    for (entries) |entry| {
        if (try tree.protected(entry.path)) return error.UnsafePath;
        if (std.ascii.eqlIgnoreCase(entry.path, "install.txt")) install = true;
    }
    if (!install) return error.MissingInstallTxt;
    return entries;
}

fn check(entry: updates.Record, data: Bytes) !void {
    if (entry.size) |size| if (size != data.len) return error.SizeMismatch;
    const digest = std.crypto.hash.Md5.hashResult(data);
    if (!std.ascii.eqlIgnoreCase(entry.md5, &std.fmt.bytesToHex(digest, .lower))) return error.HashMismatch;
}

fn collect(io: Io, gpa: Allocator, a: Allocator, file: Io.File, url: Bytes) !void {
    const start = Io.Clock.awake.now(io);
    const prefix = try prefixFor(a, url);
    var txt = std.mem.endsWith(u8, url, "/updates.txt");
    const manifest = if (txt) try http.package(io, a, url, 8 << 20) else http.package(io, a, try a.print("{s}updates2.dau", .{prefix}), 8 << 20) catch |err| switch (err) {
        error.NotFound => blk: {
            txt = true;
            break :blk try http.package(io, a, try a.print("{s}updates.txt", .{prefix}), 8 << 20);
        },
        else => return err,
    };
    var buffer: [8192]u8 = undefined;
    var archive: Archive = .{ .writer = file.writer(io, &buffer), .a = a };
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    var remaining: usize = 256 << 20;
    for (try records(a, manifest, txt)) |entry| {
        defer _ = scratch.reset(.free_all);
        if (start.untilNow(io, .awake).toSeconds() >= 300) return error.Timeout;
        const temp = scratch.allocator();
        const target = try temp.print("{s}{f}", .{ prefix, std.fmt.alt(entry.url_path, .formatPath) });
        const body = try http.package(io, temp, target, @min(remaining, 64 << 20));
        try check(entry, body);
        remaining -= body.len;
        try archive.add(entry.path, body);
    }
    try finishInventory(&archive, manifest, txt);
}

fn finishInventory(archive: *Archive, manifest: Bytes, txt: bool) !void {
    // Preserve the authoritative wire bytes, including encoded paths and
    // charset declarations. Payload records may not impersonate this file.
    try archive.add(if (txt) "updates.txt" else "updates2.dau", manifest);
    try archive.finish();
}

test "script install homeurl publishes the verified inventory, preserves old modes and enables only a declared native program" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try std.fs.path.join(a, &.{ base, "download.nar" });
    const entries = [_]struct { Bytes, Bytes }{
        .{ "install.txt", "type,ghost\nname,Test\ndirectory,Test\n" },
        .{ "ghost/master/descript.txt", "name,Test\nshiori.transport,shiori-exe\nshiori,bin\\engine\n" },
        .{ "ghost/master/bin/engine", "#!/bin/sh\nexit 1\n" },
        .{ "ghost/master/bin/extra", "#!/bin/sh\nexit 2\n" },
        .{ "shell/master/descript.txt", "name,Test\n" },
    };
    var manifest: std.ArrayList(u8) = .empty;
    for (entries) |entry| {
        const hash = std.fmt.bytesToHex(std.crypto.hash.Md5.hashResult(entry[1]), .lower);
        try manifest.print(a, "file,{s}\x01{s}\n", .{ entry[0], hash });
    }
    {
        const file = try tmp.dir.createFile(io, "download.nar", .{ .exclusive = true });
        defer file.close(io);
        var buffer: [4096]u8 = undefined;
        var archive: Archive = .{ .writer = file.writer(io, &buffer), .a = a };
        for (try records(a, manifest.items, true), entries) |record, entry| {
            try check(record, entry[1]);
            try archive.add(record.path, entry[1]);
        }
        try finishInventory(&archive, manifest.items, true);
    }
    var feedback: nar.Feedback = .{};
    const engine = "ghost/Test/ghost/master/bin/engine";
    const extra = "ghost/Test/ghost/master/bin/extra";
    const opts: nar.Options = .{ .homeurl = true };
    _ = try nar.install(io, gpa, a, base, path, opts, &feedback);
    if (Io.File.Permissions.has_executable_bit) {
        try testing.expectEqual(0o700, (try tmp.dir.statFile(io, engine, .{})).permissions.toMode() & 0o777);
        try testing.expectEqual(0, (try tmp.dir.statFile(io, extra, .{})).permissions.toMode() & 0o111);
        try tmp.dir.setFilePermissions(io, engine, .fromMode(0o750), .{});
        try tmp.dir.setFilePermissions(io, extra, .fromMode(0o710), .{});
    }
    // A case-preserving merge must not retain the old spelling: Explorer
    // validates exact inventory names even on case-insensitive filesystems.
    try tmp.dir.deleteFile(io, "ghost/Test/updates.txt");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/Test/UPDATES.TXT", .data = "old inventory" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/Test/updates2.dau", .data = "old" });
    _ = try nar.install(io, gpa, a, base, path, opts, &feedback);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "ghost/Test/updates2.dau", .{}));
    const installed = try tmp.dir.openDir(io, "ghost/Test", .{ .iterate = true });
    defer installed.close(io);
    var files: tree.Inventory = .{ .a = a };
    try files.scan(io, installed, "", 0);
    try testing.expect(try files.find("updates.txt") != null);
    try testing.expectEqualStrings(manifest.items, try tmp.dir.readFileAlloc(io, "ghost/Test/updates.txt", a, .limited(8192)));
    if (Io.File.Permissions.has_executable_bit) {
        try testing.expectEqual(0o750, (try tmp.dir.statFile(io, engine, .{})).permissions.toMode() & 0o777);
        try testing.expectEqual(0o710, (try tmp.dir.statFile(io, extra, .{})).permissions.toMode() & 0o777);
    }
}

test "script install creates a validated RSS package and preserves final approval before publication" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const url = "https://example.org/news.xml?q=1,2";
    const path = try std.fs.path.join(a, &.{ base, "feed.nar" });
    {
        const file = try tmp.dir.createFile(io, "feed.nar", .{ .exclusive = true });
        defer file.close(io);
        try testing.expectError(error.InvalidFeed, register(io, a, file, url, .{ .url = url, .body = "<html>oops</html>" }));
        try register(io, a, file, url, .{ .url = url, .body = "<rss><channel><title>Example</title></channel></rss>" });
    }
    const Review = struct {
        fn decline(_: Allocator, result: n.Result) !bool {
            try testing.expectEqual(.headline, result.items[0].kind);
            return false;
        }
    };
    var feedback: nar.Feedback = .{};
    try testing.expectError(error.Canceled, nar.install(io, testing.allocator, a, base, path, .{ .review = Review.decline }, &feedback));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "headline", .{}));
    const result = try nar.install(io, testing.allocator, a, base, path, .{}, &feedback);
    try testing.expect(!result.items[0].replaced);
    try testing.expectEqualStrings(url, try @import("../explorer/headline.zig").address(io, a, result.items[0].path));
}

test "registered feed resolves relative site links after redirect but keeps its subscribed URL" {
    const headline = @import("../explorer/headline.zig");
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const server = struct {
        const feed_xml = "<feed><link rel='alternate' href='home'/><entry><title>One</title><link href='article'/></entry></feed>";

        fn serve(listener: *Io.net.Server) !void {
            for ([_]Bytes{
                "302 Found\r\nLocation: /news/feed.xml\r\nContent-Length: 0\r\n\r\n",
                "200 OK\r\nContent-Length: " ++ std.fmt.comptimePrint("{d}", .{feed_xml.len}) ++ "\r\n\r\n" ++ feed_xml,
            }) |reply| {
                const stream = try listener.accept(testing.io);
                defer stream.close(testing.io);
                var buf: [1024]u8 = undefined;
                var reader = stream.reader(testing.io, &buf);
                while ((try reader.interface.takeDelimiterExclusive('\n')).len > 1) {}
                var writer = stream.writer(testing.io, &.{});
                try writer.interface.writeAll("HTTP/1.1 ");
                try writer.interface.writeAll(reply);
            }
        }
    };
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    var task = try io.concurrent(server.serve, .{&listener});
    defer _ = task.cancel(io) catch {};
    const origin = try a.print("http://127.0.0.1:{d}", .{listener.socket.address.getPort()});
    const endpoint = try a.print("{s}/feed.xml", .{origin});
    const job = try Job.start(io, testing.allocator, base, @splat('f'), 0, 0, .{ .kind = .feed, .value = endpoint });
    defer job.destroy();
    try job.task.await(io);
    try task.await(io);

    var feedback: nar.Feedback = .{};
    const installed = try nar.install(io, testing.allocator, a, base, job.path, .{}, &feedback);
    const sensor = try headline.sensor(io, a, installed.items[0].path);
    try testing.expectEqualStrings(endpoint, sensor.address);
    const dir = try Io.Dir.openDirAbsolute(io, sensor.root, .{ .follow_symlinks = false });
    defer dir.close(io);
    const result = try headline.readRss(io, a, dir, sensor, try http.parse(try a.print("{s}/news/feed.xml", .{origin})), server.feed_xml);
    const sequence = try headline.events(a, result);
    try testing.expectEqualStrings("OnRSSComplete", sequence[0].id);
    try testing.expectEqualStrings(try a.print("{s}/news/home", .{origin}), sequence[0].refs[1].?);
}

test "registered feeds report the publishing site in OnRSSComplete without changing the download address" {
    const headline = @import("../explorer/headline.zig");
    const io = testing.io;
    const endpoint = "https://feeds.example/dir/feed.xml?lang=en";
    const item = "<item><title>Article</title><link>story</link></item>";
    const entry = "<entry><title>Article</title><link href='story'/></entry>";
    for ([_]struct { xml: Bytes, site: Bytes }{
        .{
            .xml = "<rss><channel><image><link>logo</link></image><atom:link rel='self' href='feed.xml'/>" ++
                "<link> https://news.example/home?a=1&amp;b=2 </link>" ++ item ++ "</channel></rss>",
            .site = "https://news.example/home?a=1&b=2",
        },
        .{
            .xml = "<rdf:RDF>" ++ item ++ "<channel xml:base='../site/'><link><![CDATA[index]]></link></channel></rdf:RDF>",
            .site = "https://feeds.example/site/index",
        },
        .{
            .xml = "<atom:feed><link rel='self' href='feed.xml'/><link rel='related' href='other'/>" ++ entry ++
                "<atom:link rel='alternate' xml:base='http://publisher.example/news/' href='archive?a=1&amp;b=2'/></atom:feed>",
            .site = "http://publisher.example/news/archive?a=1&b=2",
        },
        .{
            .xml = "<feed><link href='/home'/>" ++ entry ++ "</feed>",
            .site = "https://feeds.example/home",
        },
        .{
            .xml = "<feed><link rel='self' href='feed.xml'/><link href='file:///bad'/><link href='https://user@bad.example/'/>" ++ entry ++ "</feed>",
            .site = endpoint,
        },
        .{
            .xml = "<rss><channel><link>https://bad.example/&#10;feed,https://other.example/</link>" ++ item ++ "</channel></rss>",
            .site = endpoint,
        },
        .{ .xml = "<rss><channel>" ++ item ++ "</channel></rss>", .site = endpoint },
    }) |case| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        var pool = std.heap.ArenaAllocator.init(testing.allocator);
        defer pool.deinit();
        const a = pool.allocator();
        const base = try tmp.dir.realPathFileAlloc(io, ".", a);
        const path = try std.fs.path.join(a, &.{ base, "feed.nar" });
        {
            const file = try tmp.dir.createFile(io, "feed.nar", .{ .exclusive = true });
            defer file.close(io);
            try register(io, a, file, endpoint, .{ .url = endpoint, .body = case.xml });
        }
        var feedback: nar.Feedback = .{};
        const installed = try nar.install(io, testing.allocator, a, base, path, .{}, &feedback);
        const sensor = try headline.sensor(io, a, installed.items[0].path);
        try testing.expectEqualStrings(endpoint, sensor.address);
        const dir = try Io.Dir.openDirAbsolute(io, sensor.root, .{ .follow_symlinks = false });
        defer dir.close(io);
        const result = try headline.readRss(io, a, dir, sensor, try http.parse(sensor.address), case.xml);
        const sequence = try headline.events(a, result);
        try testing.expectEqualStrings("OnRSSComplete", sequence[0].id);
        try testing.expectEqualStrings(case.site, sequence[0].refs[1].?);
        try testing.expectEqualStrings("Article\x01https://feeds.example/dir/story\x01\x01\x01", sequence[0].refs[2].?);
    }
}

test "script install download cleanup after the worker has already finished does not leave a partial file" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const job = try Job.start(io, gpa, root, @splat('b'), 2, 1, .{ .kind = .nar, .value = "file:///tmp/not-a-url" });
    const path = try gpa.dupe(u8, job.path);
    defer gpa.free(path);
    try testing.expectError(error.InvalidUrl, job.task.await(io));
    job.destroy();
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, path, .{}));
}

test "script install homeurl requires a hashed install manifest and rejects private paths and corrupt payloads" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const checksum = "\x01900150983cd24fb0d6963f7d28e17f72";
    try testing.expectError(error.MissingInstallTxt, records(a, "readme.txt" ++ checksum, false));
    try testing.expectError(error.UnsafePath, records(a, "install.txt" ++ checksum ++ "\nprofile/data" ++ checksum, false));
    try testing.expectError(error.UnsafePath, records(a, "install.txt" ++ checksum ++ "\nUPDATES.TXT" ++ checksum, false));
    const entries = try records(a, "file,install.txt" ++ checksum ++ "\nfile,ghost/master/descript.txt" ++ checksum, true);
    try check(entries[0], "abc");
    try testing.expectError(error.HashMismatch, check(entries[1], "abd"));
    try testing.expectEqualStrings("https://example.org/root/", try prefixFor(a, "https://example.org/root/updates2.dau"));
}
