const std = @import("std");
const Io = std.Io;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const ipc = @import("../ipc.zig");
const builtin = @import("builtin");
const max_body = 64 << 20; // largest updater record
const block_size = 1 << 20;

const max_url = 8192;
const max_redirects = 5;

fn checkText(text: Bytes) !void {
    if (text.len == 0 or text.len > max_url or !std.unicode.utf8ValidateSlice(text)) return error.InvalidUrl;
    for (text) |c| if (c <= ' ' or c == 127 or c == '\\') return error.InvalidUrl;
}

/// Reject userinfo rather than allowing Client to construct credentials.
pub fn parse(url: Bytes) !std.Uri {
    try checkText(url);
    var uri = std.Uri.parse(url) catch return error.InvalidUrl;
    if (uri.user != null or uri.password != null or uri.port == 0) return error.InvalidUrl;
    uri.scheme = if (std.ascii.eqlIgnoreCase(uri.scheme, "https"))
        "https"
    else if (std.ascii.eqlIgnoreCase(uri.scheme, "http"))
        "http"
    else
        return error.InvalidUrl;
    const host = uri.host orelse return error.InvalidUrl;
    Io.net.HostName.validate(host.percent_encoded) catch return error.InvalidUrl;
    return uri;
}

/// Both redirects and links embedded in feeds may be relative to the document.
pub fn resolve(a: Allocator, base: std.Uri, location: Bytes) !Bytes {
    try checkText(location);
    var buf: [3 * max_url + 1]u8 = undefined;
    @memcpy(buf[0..location.len], location);
    var space: []u8 = &buf;
    const resolved = std.Uri.resolveInPlace(base, location.len, &space) catch return error.InvalidUrl;
    const url = try a.print("{f}", .{resolved});
    _ = try parse(url);
    return url;
}

fn redirect(a: Allocator, from: std.Uri, location: Bytes) !Bytes {
    const to = try resolve(a, from, location);
    if (std.mem.eql(u8, from.scheme, "https") and !std.ascii.startsWithIgnoreCase(to, "https:"))
        return error.InsecureRedirect;
    return to;
}

fn packageRedirect(a: Allocator, from: std.Uri, location: Bytes) !Bytes {
    const url = try redirect(a, from, location);
    const to = try parse(url);
    if (!std.mem.eql(u8, from.scheme, to.scheme) or
        !std.ascii.eqlIgnoreCase(from.host.?.percent_encoded, to.host.?.percent_encoded) or
        from.port != to.port) return error.InsecureRedirect;
    return url;
}

// A package prompt grants access only to the displayed origin. Pass this
// restriction into the disposable worker, before it follows any Location.
const same_origin_flag: u64 = 1 << 63;

pub fn package(io: Io, a: Allocator, url: Bytes, max_bytes: usize) !Bytes {
    var ignored: u16 = undefined;
    return packageWithStatus(io, a, url, max_bytes, &ignored);
}

pub fn packageWithStatus(io: Io, a: Allocator, url: Bytes, max_bytes: usize, status: *u16) !Bytes {
    status.* = 0;
    return (try downloadWithin(io, a, url, max_bytes, .fromSeconds(30), .{ .status = status, .same_origin = true })).body;
}

pub fn get(io: Io, a: Allocator, url: Bytes, max_bytes: usize) !Bytes {
    return (try download(io, a, url, max_bytes)).body;
}

/// Retain the final failing HTTP status for the update event, not the URL.
pub fn getWithStatus(io: Io, a: Allocator, url: Bytes, max_bytes: usize, status: *u16) !Bytes {
    status.* = 0;
    return (try downloadWithin(io, a, url, max_bytes, .fromSeconds(30), .{ .status = status })).body;
}

pub const Response = struct { url: Bytes, body: Bytes };

/// A single deadline includes connection, TLS, every redirect and the body.
/// The caller's arena is used exclusively by this operation until it joins.
pub fn download(io: Io, a: Allocator, url: Bytes, max_bytes: usize) !Response {
    return downloadWithin(io, a, url, max_bytes, .fromSeconds(30), .{});
}

const Transfer = struct {
    status: ?*u16 = null,
    same_origin: bool = false,

    fn follow(self: Transfer, a: Allocator, from: std.Uri, location: Bytes) !Bytes {
        return if (self.same_origin) packageRedirect(a, from, location) else redirect(a, from, location);
    }
};

fn downloadWithin(io: Io, a: Allocator, url: Bytes, max_bytes: usize, limit: Io.Duration, transfer: Transfer) !Response {
    var done: Io.Event = .unset;
    _ = try parse(url);
    var task = try io.concurrent(exchange, .{ io, a, url, @min(max_bytes, max_body), &done, transfer });
    done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = limit } }) catch |err| {
        _ = task.cancel(io) catch {};
        return err;
    };
    return task.await(io);
}

// A synchronous OS resolver can outlive cancellation. Only the disposable
// child does network I/O; canceling the parent IPC call kills and reaps it.
fn exchange(io: Io, a: Allocator, url: Bytes, max_bytes: usize, done: *Io.Event, transfer: Transfer) !Response {
    defer done.set(io);
    const gpa = std.heap.smp_allocator;
    // The Zig test runner does not implement the private command line. Run
    // the real loopback transfer directly unless a compiled host is supplied.
    const exe = if (builtin.is_test)
        testing.environ.getAlloc(gpa, "YASSP_TEST_HTTP") catch |err| switch (err) {
            error.EnvironmentVariableMissing => return request(io, a, url, max_bytes, transfer),
            else => return err,
        }
    else
        try std.process.executablePathAlloc(io, gpa);
    defer gpa.free(exe);
    var client = try ipc.Client.spawn(io, gpa, &.{ exe, "__http" });
    defer client.close(io);

    // Metadata is length (u64 LE), then URL. Payload frames go directly
    // into the final allocation, including downloads above ipc.max_payload.
    var buffer: [max_url + 8]u8 = undefined;
    var meta = std.heap.FixedBufferAllocator.init(&buffer);
    const limit = max_bytes | (if (transfer.same_origin) same_origin_flag else 0);
    const reply = try client.call(io, meta.allocator(), .request, try metadata(a, limit, url));
    if (reply.kind == .failure) {
        if (transfer.status) |out| out.* = std.fmt.parseUnsigned(u16, reply.payload, 10) catch 0;
        inline for (.{ error.NotFound, error.InvalidUrl, error.InsecureRedirect, error.InvalidRedirect, error.TooManyRedirects, error.StreamTooLong, error.TlsInitializationFailed, error.CertificateBundleLoadFailure, error.ReadFailed, error.OutOfMemory }) |err|
            if (std.mem.eql(u8, reply.payload, @errorName(err))) return err;
        return error.HttpFailure;
    }
    if (reply.payload.len < 8) return error.InvalidFrame;
    const size = std.mem.readInt(u64, reply.payload[0..8], .little);
    if (size > max_bytes) return error.StreamTooLong;
    const effective = reply.payload[8..];
    _ = try parse(effective);
    const body = try a.alloc(u8, @intCast(size));
    var rest = body;
    while (rest.len != 0) {
        const n = @min(rest.len, block_size);
        var dest = std.heap.FixedBufferAllocator.init(rest[0..n]);
        const data = try client.call(io, dest.allocator(), .request, "");
        if (data.kind != .response or data.payload.len != n) return error.InvalidFrame;
        rest = rest[n..];
    }
    return .{ .url = if (std.mem.eql(u8, effective, url)) url else try a.dupe(u8, effective), .body = body };
}

fn metadata(a: Allocator, size: u64, url: Bytes) !Bytes {
    const header = try a.alloc(u8, 8 + url.len);
    std.mem.writeInt(u64, header[0..8], size, .little);
    @memcpy(header[8..], url);
    return header;
}

/// Private __http endpoint. No URL or result ever enters argv or a file.
pub fn worker(io: Io, a: Allocator) !void {
    const out = Io.File.stdout();
    const in = Io.File.stdin();
    try ipc.send(io, out, .ready, "");
    var buffer: [max_url + 8]u8 = undefined;
    var meta = std.heap.FixedBufferAllocator.init(&buffer);
    const query = try ipc.receive(io, meta.allocator(), in) orelse return;
    if (query.kind == .shutdown) return;
    if (query.kind != .request or query.payload.len < 8) return error.InvalidFrame;
    const limit = std.mem.readInt(u64, query.payload[0..8], .little);
    const size = limit & ~same_origin_flag;
    if (size > max_body) return error.StreamTooLong;
    var status: u16 = 0;
    var rest: Bytes = if (request(io, a, query.payload[8..], @intCast(size), .{ .status = &status, .same_origin = limit & same_origin_flag != 0 })) |result| blk: {
        try ipc.send(io, out, .response, try metadata(a, result.body.len, result.url));
        break :blk result.body;
    } else |err| blk: {
        var code: [5]u8 = undefined;
        try ipc.send(io, out, .failure, if (status == 0) @errorName(err) else try std.fmt.bufPrint(&code, "{d}", .{status}));
        break :blk "";
    };
    while (try ipc.receive(io, meta.allocator(), in)) |frame| {
        if (frame.kind == .shutdown) return;
        if (frame.kind != .request or frame.payload.len != 0 or rest.len == 0) return error.InvalidFrame;
        const n = @min(rest.len, block_size);
        try ipc.send(io, out, .response, rest[0..n]);
        rest = rest[n..];
    }
}

fn request(io: Io, a: Allocator, url: Bytes, max_bytes: usize, transfer: Transfer) !Response {
    // Keep certificates and socket buffers out of the caller's long-lived
    // arena, especially for updates fetching multiple files in succession.
    var client: std.http.Client = .{ .io = io, .allocator = std.heap.smp_allocator };
    defer client.deinit();
    var current = url;
    for (0..max_redirects + 1) |hop| {
        const uri = try parse(current);
        var req = try client.request(.GET, uri, .{
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .headers = .{ .user_agent = .{ .override = "YASSP" } },
        });
        defer req.deinit();
        try req.sendBodiless();
        var response = try req.receiveHead(&.{});
        const head = response.head;
        switch (head.status) {
            .ok => {},
            .not_found => return error.NotFound,
            .moved_permanently, .found, .see_other, .temporary_redirect, .permanent_redirect => {
                if (hop == max_redirects) return error.TooManyRedirects;
                const location = head.location orelse return error.InvalidRedirect;
                current = try transfer.follow(a, uri, location);
                continue;
            },
            else => {
                if (transfer.status) |out| out.* = @backingInt(head.status);
                return error.HttpFailure;
            },
        }
        if (head.content_length) |size| if (size > max_bytes) return error.StreamTooLong;
        var buffer: [64]u8 = undefined;
        var decompress: std.http.Decompress = undefined;
        var window: [std.compress.flate.max_window_len]u8 = undefined;
        const reader = switch (head.content_encoding) {
            .identity => response.reader(&buffer),
            .gzip, .deflate => response.readerDecompressing(&buffer, &decompress, &window),
            else => return error.UnsupportedCompressionMethod,
        };
        if (head.content_encoding == .identity and head.transfer_encoding == .none) {
            if (head.content_length) |size| {
                const body = try a.alloc(u8, @intCast(size));
                try reader.readSliceAll(body);
                return .{ .url = current, .body = body };
            }
        }
        return .{ .url = current, .body = try reader.allocRemaining(a, .limited(max_bytes)) };
    }
    unreachable;
}

test "script install refuses redirects outside the authorized origin before connecting" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const origin = try parse("https://site.example/g/download");
    var status: u16 = 0;
    const update: Transfer = .{ .status = &status };
    const install: Transfer = .{ .status = &status, .same_origin = true };
    try testing.expectEqualStrings("https://elsewhere.example/file", try update.follow(a, origin, "//elsewhere.example/file"));
    try testing.expectEqualStrings("https://site.example/g/new", try packageRedirect(a, origin, "new"));
    for ([_]Bytes{ "//elsewhere.example/file", "https://site.example:8080/file", "http://site.example/file" }) |other|
        try testing.expectError(error.InsecureRedirect, install.follow(a, origin, other));
}

test "Explorer HTTP rejects unsafe targets and redirect downgrades before connection" {
    for ([_]Bytes{ "file:///tmp/news", "ws://localhost", "http://name:secret@localhost", "https://localhost/\r\nFoo:", "http:///x", "http://localhost\\x" }) |url|
        try testing.expectError(error.InvalidUrl, parse(url));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const secure = try parse("https://localhost/path/feed");
    try testing.expectError(error.InsecureRedirect, redirect(a, secure, "HTTP://localhost/"));
    try testing.expectError(error.InvalidUrl, redirect(a, secure, "//user@localhost/"));
    try testing.expectEqualStrings("https://localhost/item?q=1", try resolve(a, secure, "../item?q=1"));
}

test "Explorer HTTP transfers multi-frame updates through the worker without exposing binary bytes as metadata" {
    const io = testing.io;
    const Fixture = struct {
        fn serve(conn_io: Io, server: *Io.net.Server) !void {
            const stream = try server.accept(conn_io);
            defer stream.close(conn_io);
            var buf: [1024]u8 = undefined;
            var reader = stream.reader(conn_io, &buf);
            while ((try reader.interface.takeDelimiterExclusive('\n')).len > 1) {}
            var writer = stream.writer(conn_io, &buf);
            try writer.interface.writeAll("HTTP/1.1 200 OK\r\nContent-Length: 1048579\r\n\r\n");
            try writer.interface.splatByteAll(0xff, 1048576);
            try writer.interface.writeAll("\x00\r\n");
            try writer.interface.flush();
        }
    };
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const url = try a.print("http://127.0.0.1:{d}/z", .{server.socket.address.getPort()});
    var task = try io.concurrent(Fixture.serve, .{ io, &server });
    const result = download(io, a, url, 64 << 20) catch |err| {
        _ = task.cancel(io) catch {};
        return err;
    };
    try task.await(io);
    try testing.expectEqualStrings(url, result.url);
    try testing.expectEqual(1048579, result.body.len);
    try testing.expectEqualSlices(u8, "\xff\x00\r\n", result.body[1048575..]);
}

test "Explorer HTTP deadline cancels a peer that never sends headers" {
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const url = try a.print("http://127.0.0.1:{d}/", .{server.socket.address.getPort()});
    try testing.expectError(error.Timeout, downloadWithin(io, a, url, 10, .fromMilliseconds(100), .{}));
}

test "Explorer HTTP follows relative redirects, distinguishes missing files and bounds chunked bytes" {
    const Fixture = struct {
        fn serve(io: Io, server: *Io.net.Server) !void {
            for ([_]Bytes{
                "302 Found\r\nLocation: ../news\r\nContent-Length: 0\r\n\r\n",
                "200 OK\r\nContent-Length: 3\r\n\r\n日",
                "404 Missing\r\nContent-Length: 8\r\n\r\nnot here",
                "500 Error\r\nContent-Length: 0\r\n\r\n",
                "200 OK\r\nTransfer-Encoding: chunked\r\n\r\n2\r\nab\r\n2\r\ncd\r\n0\r\n\r\n",
            }, 0..) |reply, i| {
                const stream = try server.accept(io);
                defer stream.close(io);
                var buf: [1024]u8 = undefined;
                var reader = stream.reader(io, &buf);
                const request_line = try reader.interface.takeDelimiterExclusive('\n');
                if (i == 1) try testing.expectEqualStrings("GET /news HTTP/1.1\r", request_line);
                while ((try reader.interface.takeDelimiterExclusive('\n')).len > 1) {}
                var writer = stream.writer(io, &.{});
                try writer.interface.writeAll("HTTP/1.1 ");
                try writer.interface.writeAll(reply);
            }
        }
    };
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const url = try a.print("http://127.0.0.1:{d}/dir/feed", .{listener.socket.address.getPort()});
    var task = try io.concurrent(Fixture.serve, .{ io, &listener });
    errdefer _ = task.cancel(io) catch {};
    try testing.expectEqualStrings("日", try get(io, a, url, 3));
    try testing.expectError(error.NotFound, get(io, a, url, 3));
    var status: u16 = 0;
    try testing.expectError(error.HttpFailure, getWithStatus(io, a, url, 3, &status));
    try testing.expectEqual(500, status);
    try testing.expectError(error.StreamTooLong, get(io, a, url, 3));
    try task.await(io);
}
