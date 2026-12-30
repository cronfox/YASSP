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
const proxy_flag: u64 = 1 << 62;

/// Borrowed from the supervisor's immutable launch environment. No generic
/// proxy variables, userinfo, paths, queries or fragments are accepted.
pub const Proxy = struct {
    host: Io.net.HostName,
    port: u16,

    pub fn fromEnvironment(env: *const std.process.Environ.Map) ?Proxy {
        const value = env.get("YASSP_HTTP_PROXY") orelse return null;
        const uri = parse(value) catch return null;
        if (!std.mem.eql(u8, uri.scheme, "http") or uri.query != null or uri.fragment != null) return null;
        const path = uri.path.percent_encoded;
        if (path.len != 0 and !std.mem.eql(u8, path, "/")) return null;
        const host = uri.host.?.percent_encoded;
        if (uri.port != null) {
            // Uri.parse accepts Zig integer syntax such as +80 and 8_0.
            const port = value["http://".len + host.len + 1 .. value.len - path.len];
            for (port) |c| if (!std.ascii.isDigit(c)) return null;
        }
        return .{ .host = .{ .bytes = host }, .port = uri.port orelse 80 };
    }

    fn clientProxy(self: Proxy) std.http.Client.Proxy {
        return .{ .host = self.host, .port = self.port, .protocol = .plain, .authorization = null, .supports_connect = false };
    }
};

pub fn package(io: Io, a: Allocator, url: Bytes, max_bytes: usize) !Bytes {
    var ignored: u16 = undefined;
    return (try packageWithStatus(io, a, url, max_bytes, &ignored)).body;
}

pub fn packageWithStatus(io: Io, a: Allocator, url: Bytes, max_bytes: usize, status: *u16) !Response {
    status.* = 0;
    return downloadWithin(io, a, url, max_bytes, .fromSeconds(30), .{ .status = status, .same_origin = true });
}

pub fn get(io: Io, a: Allocator, url: Bytes, max_bytes: usize, proxy: ?Proxy) !Bytes {
    return (try download(io, a, url, max_bytes, proxy)).body;
}

/// Retain the final failing HTTP status for the update event, not the URL.
pub fn getWithStatus(io: Io, a: Allocator, url: Bytes, max_bytes: usize, status: *u16, proxy: ?Proxy) !Bytes {
    status.* = 0;
    return (try downloadWithin(io, a, url, max_bytes, .fromSeconds(30), .{ .status = status, .proxy = proxy })).body;
}

pub const Response = struct { url: Bytes, body: Bytes };

/// A single deadline includes connection, TLS, every redirect and the body.
/// The caller's arena is used exclusively by this operation until it joins.
pub fn download(io: Io, a: Allocator, url: Bytes, max_bytes: usize, proxy: ?Proxy) !Response {
    return downloadWithin(io, a, url, max_bytes, .fromSeconds(30), .{ .proxy = proxy });
}

const Transfer = struct {
    status: ?*u16 = null,
    same_origin: bool = false,
    proxy: ?Proxy = null,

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
    const limit = max_bytes | (if (transfer.same_origin) same_origin_flag else 0);
    const query = try metadata(a, limit, url, transfer.proxy);
    // The Zig test runner does not implement the private command line. Run
    // the same worker decoder and transfer unless a compiled host is supplied.
    const exe = if (builtin.is_test)
        testing.environ.getAlloc(gpa, "YASSP_TEST_HTTP") catch |err| switch (err) {
            error.EnvironmentVariableMissing => {
                var ignored: u16 = 0;
                return workerRequest(io, a, query, transfer.status orelse &ignored);
            },
            else => return err,
        }
    else if (builtin.os.tag == .linux)
        // Execute the image itself. After an atomic upgrade, readlink would
        // return a nonexistent "... (deleted)" path, not the running version.
        "/proc/self/exe"
    else
        try std.process.executablePathAlloc(io, gpa);
    defer if (builtin.is_test or builtin.os.tag != .linux) gpa.free(exe);
    var client = try ipc.Client.spawn(io, gpa, &.{ exe, "__http" });
    defer client.close(io);

    // Metadata is length (u64 LE), then URL. Payload frames go directly
    // into the final allocation, including downloads above ipc.max_payload.
    var buffer: [max_url + 8]u8 = undefined;
    var meta = std.heap.FixedBufferAllocator.init(&buffer);
    const reply = try client.call(io, meta.allocator(), .request, query);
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

// Only the private download pipe carries the validated host and port, never
// the command line, a resident notice, or the effective URL in a reply.
fn metadata(a: Allocator, size: u64, url: Bytes, proxy: ?Proxy) !Bytes {
    const extra = if (proxy) |p| 3 + p.host.bytes.len else 0;
    const header = try a.alloc(u8, 8 + extra + url.len);
    std.mem.writeInt(u64, header[0..8], size | (if (proxy != null) proxy_flag else 0), .little);
    if (proxy) |p| {
        std.mem.writeInt(u16, header[8..10], p.port, .little);
        header[10] = @intCast(p.host.bytes.len);
        @memcpy(header[11..][0..p.host.bytes.len], p.host.bytes);
    }
    @memcpy(header[8 + extra ..], url);
    return header;
}

fn workerRequest(io: Io, a: Allocator, data: Bytes, status: *u16) !Response {
    const limit = std.mem.readInt(u64, data[0..8], .little);
    const size = limit & ~(same_origin_flag | proxy_flag);
    if (size > max_body) return error.StreamTooLong;
    var transfer = Transfer{ .status = status, .same_origin = limit & same_origin_flag != 0 };
    var url = data[8..];
    if (limit & proxy_flag != 0) {
        if (transfer.same_origin or url.len < 3) return error.InvalidFrame;
        const port = std.mem.readInt(u16, url[0..2], .little);
        const len: usize = url[2];
        if (port == 0 or len > url.len - 3) return error.InvalidFrame;
        const host = Io.net.HostName.init(url[3..][0..len]) catch return error.InvalidFrame;
        transfer.proxy = .{ .host = host, .port = port };
        url = url[3 + len ..];
    }
    return request(io, a, url, @intCast(size), transfer);
}

/// Private __http endpoint. No URL or result ever enters argv or a file.
pub fn worker(io: Io, a: Allocator) !void {
    const out = Io.File.stdout();
    const in = Io.File.stdin();
    try ipc.send(io, out, .ready, "");
    var buffer: [max_url + 8 + 3 + Io.net.HostName.max_len]u8 = undefined;
    var meta = std.heap.FixedBufferAllocator.init(&buffer);
    const query = try ipc.receive(io, meta.allocator(), in) orelse return;
    if (query.kind == .shutdown) return;
    if (query.kind != .request or query.payload.len < 8) return error.InvalidFrame;
    var status: u16 = 0;
    var rest: Bytes = if (workerRequest(io, a, query.payload, &status)) |result| blk: {
        try ipc.send(io, out, .response, try metadata(a, result.body.len, result.url, null));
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

// A plain HTTP proxy's CONNECT produces a *plain* stream in std.http.Client.
// Never let its implicit fallback send an HTTPS request over that stream.
// Use the client's normal CA bundle and verify the destination, not the proxy.
const Tunnel = struct {
    const Tls = std.crypto.tls.Client;
    tls: Tls,
    read_buffer: [Tls.min_buffer_len + 8192]u8,
    write_buffer: [1024]u8,

    fn send(self: *Tunnel, req: *std.http.Client.Request) !void {
        const client = req.client;
        const connection = req.connection.?;
        var entropy: [Tls.Options.entropy_len]u8 = undefined;
        client.io.random(&entropy);
        self.tls = Tls.init(connection.reader(), connection.writer(), .{
            .host = .{ .explicit = req.uri.host.?.percent_encoded },
            .ca = .{ .bundle = .{ .gpa = client.allocator, .io = client.io, .lock = &client.ca_bundle_lock, .bundle = &client.ca_bundle } },
            .read_buffer = &self.read_buffer,
            .write_buffer = &self.write_buffer,
            .entropy = &entropy,
            .realtime_now = client.now.?,
            .allow_truncation_attacks = true,
        }) catch |err| switch (err) {
            error.Canceled => return err,
            else => return error.TlsInitializationFailed,
        };
        req.reader.in = &self.tls.reader;
        const writer = &self.tls.writer;
        try writer.writeAll("GET ");
        try req.uri.writeToStream(writer, .{ .path = true, .query = true });
        try writer.writeAll(" HTTP/1.1\r\nhost: ");
        try req.uri.writeToStream(writer, .{ .authority = true });
        try writer.writeAll("\r\nuser-agent: YASSP\r\nconnection: close\r\naccept-encoding: gzip, deflate\r\n\r\n");
        try writer.flush();
        try connection.writer().flush();
    }
};

fn request(io: Io, a: Allocator, url: Bytes, max_bytes: usize, transfer: Transfer) !Response {
    // Keep certificates and socket buffers out of the caller's long-lived
    // arena, especially for updates fetching multiple files in succession.
    var client: std.http.Client = .{ .io = io, .allocator = std.heap.smp_allocator };
    defer client.deinit();
    var proxy: std.http.Client.Proxy = undefined;
    const max_head_len = client.read_buffer_size;
    if (transfer.proxy) |endpoint| {
        proxy = endpoint.clientProxy();
        client.http_proxy = &proxy;
        // A redirect can require a tunnel even for a plain initial URL.
        client.read_buffer_size = client.tls_buffer_size;
        client.write_buffer_size = client.tls_buffer_size;
    }
    var current = url;
    for (0..max_redirects + 1) |hop| {
        const uri = try parse(current);
        const connection = if (transfer.proxy != null and std.mem.eql(u8, uri.scheme, "https")) blk: {
            var gateway = proxy;
            gateway.supports_connect = true;
            break :blk try client.connectProxied(&gateway, .{ .bytes = uri.host.?.percent_encoded }, uri.port orelse 443);
        } else null;
        var req = client.request(.GET, uri, .{
            .connection = connection,
            .redirect_behavior = .unhandled,
            .keep_alive = false,
            .headers = .{ .user_agent = .{ .override = "YASSP" } },
        }) catch |err| {
            if (connection) |conn| client.connection_pool.release(conn, io);
            return err;
        };
        defer req.deinit();
        req.reader.max_head_len = max_head_len;
        var tunnel: Tunnel = undefined;
        if (connection != null) try tunnel.send(&req) else try req.sendBodiless();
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

test "manager proxy ignores ambient variables, credentials and non-origin addresses" {
    var env = std.process.Environ.Map.init(testing.allocator);
    defer env.deinit();
    try env.put("HTTP_PROXY", "http://127.0.0.1");
    try env.put("ALL_PROXY", "http://127.0.0.1");
    try testing.expect(Proxy.fromEnvironment(&env) == null);
    for ([_]Bytes{ "", "https://localhost", "http://user@host", "http://:pass@host", "http://@host", "http:///broken", "http://host?token", "http://host/#part", "http://host:0", "http://host:65536", "http://host:+10", "http://host:1_2", "http://user%40host", "http://host/path", "http://host\r\nX: y", "host:3128" }) |invalid| {
        try env.put("YASSP_HTTP_PROXY", invalid);
        try testing.expect(Proxy.fromEnvironment(&env) == null);
    }
    try env.put("YASSP_HTTP_PROXY", "HTTP://localhost/");
    try testing.expectEqual(80, Proxy.fromEnvironment(&env).?.port);
}

test "manager proxy keeps direct and package traffic isolated, forwards redirects and fails closed" {
    const Fixture = struct {
        fn serve(io: Io, listener: *Io.net.Server, proxied: bool) !void {
            for (0..3) |i| {
                const stream = try listener.accept(io);
                defer stream.close(io);
                var buf: [2048]u8 = undefined;
                var reader = stream.reader(io, &buf);
                const line = try reader.interface.takeDelimiterInclusive('\n');
                if (proxied) {
                    try testing.expect(std.mem.startsWith(u8, line, "GET http://127.0.0.1:"));
                    try testing.expect(std.mem.endsWith(u8, line, if (i == 1) "/next HTTP/1.1\r\n" else "/feed HTTP/1.1\r\n"));
                } else try testing.expectEqualStrings("GET /feed HTTP/1.1\r\n", line);
                while (true) {
                    const header = try reader.interface.takeDelimiterInclusive('\n');
                    if (header.len == 2) break;
                    try testing.expect(!std.ascii.startsWithIgnoreCase(header, "proxy-authorization:"));
                }
                var writer = stream.writer(io, &.{});
                try writer.interface.writeAll(if (!proxied) "HTTP/1.1 200 OK\r\nContent-Length: 6\r\n\r\ndirect" else switch (i) {
                    0 => "HTTP/1.1 302 Found\r\nLocation: /next\r\nContent-Length: 0\r\n\r\n",
                    1 => "HTTP/1.1 200 OK\r\nContent-Length: 5\r\n\r\nproxy",
                    else => "HTTP/1.1 407 Proxy Authentication Required\r\nContent-Length: 0\r\n\r\n",
                });
            }
        }
    };
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var origin = try addr.listen(io, .{});
    defer origin.deinit(io);
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    var direct = try io.concurrent(Fixture.serve, .{ io, &origin, false });
    errdefer _ = direct.cancel(io) catch {};
    var gateway = try io.concurrent(Fixture.serve, .{ io, &listener, true });
    errdefer _ = gateway.cancel(io) catch {};
    const url = try a.print("http://127.0.0.1:{d}/feed", .{origin.socket.address.getPort()});
    var env = std.process.Environ.Map.init(a);
    var manager = try @import("../explorer.zig").Manager.init(io, testing.allocator, try tmp.dir.realPathFileAlloc(io, ".", a), "");
    defer manager.deinit();
    try testing.expect(!manager.setProxy(true));
    try env.put("YASSP_HTTP_PROXY", try a.print("http://127.0.0.1:{d}", .{listener.socket.address.getPort()}));
    manager.proxy = Proxy.fromEnvironment(&env);
    try testing.expectEqualStrings("direct", try get(io, a, url, 6, manager.activeProxy()));
    try testing.expect(manager.setProxy(true));
    const pending = manager.activeProxy();
    try testing.expectEqualStrings("direct", try package(io, a, url, 6));
    try testing.expect(manager.setProxy(false));
    var status: u16 = 0;
    const frame = try metadata(a, 6, url, pending);
    try testing.expectError(error.InvalidFrame, workerRequest(io, a, frame[0..11], &status));
    try testing.expectError(error.InvalidFrame, workerRequest(io, a, try metadata(a, 6 | same_origin_flag, url, pending), &status));
    const response = try downloadWithin(io, a, url, 6, .fromSeconds(2), .{ .proxy = pending });
    try testing.expectEqualStrings("proxy", response.body);
    try testing.expect(std.mem.endsWith(u8, response.url, "/next"));
    try testing.expectError(error.HttpFailure, getWithStatus(io, a, url, 6, &status, pending));
    try testing.expectEqual(407, status);
    try testing.expectEqualStrings("direct", try get(io, a, url, 6, manager.activeProxy()));
    try gateway.cancel(io);
    try direct.cancel(io);
}

test "manager proxy HTTPS tunnel sends a TLS handshake and never a cleartext GET" {
    const Fixture = struct {
        fn serve(io: Io, listener: *Io.net.Server) !void {
            const stream = try listener.accept(io);
            defer stream.close(io);
            var buf: [2048]u8 = undefined;
            var reader = stream.reader(io, &buf);
            try testing.expectEqualStrings("CONNECT 127.0.0.1:443 HTTP/1.1\r\n", try reader.interface.takeDelimiterInclusive('\n'));
            while ((try reader.interface.takeDelimiterInclusive('\n')).len > 2) {}
            var writer = stream.writer(io, &.{});
            try writer.interface.writeAll("HTTP/1.1 200 Connection Established\r\n\r\n");
            try testing.expectEqualSlices(u8, "\x16\x03", try reader.interface.take(2));
            try writer.interface.writeAll("\x15\x03\x03\x00\x02\x02\x28");
        }
    };
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    var gateway = try io.concurrent(Fixture.serve, .{ io, &listener });
    errdefer _ = gateway.cancel(io) catch {};
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var env = std.process.Environ.Map.init(a);
    try env.put("YASSP_HTTP_PROXY", try a.print("http://127.0.0.1:{d}", .{listener.socket.address.getPort()}));
    try testing.expectError(error.TlsInitializationFailed, downloadWithin(io, a, "https://127.0.0.1/private", 8, .fromSeconds(3), .{ .proxy = Proxy.fromEnvironment(&env) }));
    try gateway.cancel(io);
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
    const result = download(io, a, url, 64 << 20, null) catch |err| {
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
    try testing.expectEqualStrings("日", try get(io, a, url, 3, null));
    try testing.expectError(error.NotFound, get(io, a, url, 3, null));
    var status: u16 = 0;
    try testing.expectError(error.HttpFailure, getWithStatus(io, a, url, 3, &status, null));
    try testing.expectEqual(500, status);
    try testing.expectError(error.StreamTooLong, get(io, a, url, 3, null));
    try task.await(io);
}
