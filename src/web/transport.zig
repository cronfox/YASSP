//! A disposable HTTP process keeps synchronous OS resolvers, TLS and slow
//! peers outside the interpreter. No URL, header or body enters argv.
const std = @import("std");
const Io = std.Io;
const mem = std.mem;
const Allocator = mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;
const ipc = @import("../ipc.zig");
const request = @import("request.zig");
const http = @import("../explorer/http.zig");
const Ip = Io.net.IpAddress;

pub const Command = struct {
    mode: @import("../permissions.zig").Mode,
    args: []const Bytes,
};

pub fn decode(a: Allocator, payload: Bytes) !request.Request {
    const cmd = try std.json.parseFromSliceLeaky(Command, a, payload, .{});
    if (cmd.args.len < 2 or !request.handles(cmd.args[0])) return error.InvalidFrame;
    return request.parse(a, cmd.args, cmd.mode);
}

pub const Response = struct {
    content_length: ?u64 = null,
    status: u16 = 0,
    headers: Bytes = "",
    version: Bytes = "",
    cipher: Bytes = "",
};

fn public(address: Ip) bool {
    switch (address) {
        .ip4 => |ip| {
            const b = ip.bytes;
            return switch (b[0]) {
                0, 10, 127, 224...255 => false,
                100 => b[1] < 64 or b[1] >= 128,
                169 => b[1] != 254,
                172 => b[1] < 16 or b[1] >= 32,
                192 => switch (b[1]) {
                    0 => (b[2] != 0 or b[3] == 9 or b[3] == 10) and b[2] != 2,
                    88 => b[2] != 99,
                    168 => false,
                    else => true,
                },
                198 => b[1] != 18 and b[1] != 19 and !(b[1] == 51 and b[2] == 100),
                203 => b[1] != 0 or b[2] != 113,
                else => true,
            };
        },
        .ip6 => |ip| {
            const b = ip.bytes;
            // Global unicast only. Exclude transition, special-use and
            // documentation prefixes, including IPv4-in-IPv6 tunnels.
            return b[0] & 0xe0 == 0x20 and !(b[0] == 0x20 and
                (b[1] == 2 or (b[1] == 1 and (b[2] < 2 or (b[2] == 0x0d and b[3] == 0xb8))))) and
                !(b[0] == 0x3f and b[1] == 0xff and b[2] < 0x10);
        },
    }
}

fn permitted(address: Ip, loopback_port: ?u16) bool {
    const port = loopback_port orelse return public(address);
    return switch (address) {
        .ip4 => |ip| ip.eql(.loopback(port)),
        .ip6 => |ip| ip.eql(.loopback(port)),
    };
}

const Network = struct {
    threaded: Io.Threaded,
    loopback_port: ?u16,
};

// Check the very address about to be connected, not a previous DNS answer.
// A localhost request cannot fall back to public addresses or other ports.
fn checkedConnect(ctx: ?*anyopaque, ip: *const Ip, options: Ip.ConnectOptions) Ip.ConnectError!Io.net.Socket {
    const threaded: *Io.Threaded = @ptrCast(@alignCast(ctx.?));
    const network: *Network = @alignCast(@fieldParentPtr("threaded", threaded));
    if (!permitted(ip.*, network.loopback_port)) return error.AccessDenied;
    return threaded.io().vtable.netConnectIp(ctx, ip, options);
}

fn responseHeaders(a: Allocator, head: std.http.Client.Response.Head) !Bytes {
    var out: std.ArrayList(u8) = .empty;
    var it = head.iterateHeaders();
    while (it.next()) |h| {
        if (mem.findAny(u8, h.name, "\r\n\x00\x01") != null or mem.findAny(u8, h.value, "\r\n\x00\x01") != null or
            !std.unicode.utf8ValidateSlice(h.name) or !std.unicode.utf8ValidateSlice(h.value)) continue;
        if (for ([_]Bytes{ "cookie", "auth", "token", "secret", "api-key", "session" }) |term| {
            if (std.ascii.findIgnoreCase(h.name, term) != null) break true;
        } else false) continue;
        if (out.items.len != 0) try out.append(a, 1);
        try out.print(a, "{s}: {s}", .{ h.name, h.value });
    }
    return out.items;
}

fn exchange(io: Io, a: Allocator, req: request.Request, sink: anytype) !void {
    var client: std.http.Client = .{ .io = io, .allocator = std.heap.smp_allocator };
    defer client.deinit();
    const has_body = req.method == .POST or req.method == .PUT;
    var r = try client.request(req.method, try http.parse(req.url), .{
        .redirect_behavior = .unhandled,
        .keep_alive = false,
        .headers = .{
            .user_agent = .{ .override = "YASSP" },
            .authorization = .omit,
            .content_type = if (has_body) .{ .override = req.content_type } else .omit,
        },
        .extra_headers = req.headers,
    });
    defer r.deinit();
    var meta: Response = .{};
    const connection = r.connection.?;
    if (connection.protocol == .tls) {
        // std.http exposes the verified TLS reader but not peer certificates.
        const tls: *const std.crypto.tls.Client = @alignCast(@fieldParentPtr("reader", connection.reader()));
        meta.version = switch (tls.tls_version) {
            .tls_1_2 => "TLSv1.2",
            .tls_1_3 => "TLSv1.3",
            else => return error.TlsInitializationFailed,
        };
        meta.cipher = @tagName(tls.application_cipher);
    }
    if (has_body) try r.sendBodyComplete(req.body) else try r.sendBodiless();
    var response = try r.receiveHead(&.{});
    const h = response.head;
    meta.status = @backingInt(h.status);
    if (h.content_encoding == .identity) meta.content_length = h.content_length;
    meta.headers = try responseHeaders(a, h);
    try sink.head(meta);
    // Only the original target was validated; never follow a redirect.
    if (req.method == .HEAD or meta.status == 204 or meta.status == 304 or (meta.status >= 300 and meta.status < 400)) return;
    if (h.content_length) |size| if (size > req.limit()) return error.StreamTooLong;
    var transfer: [64]u8 = undefined;
    var decompress: std.http.Decompress = undefined;
    var window: [std.compress.flate.max_window_len]u8 = undefined;
    const reader = switch (h.content_encoding) {
        .identity => response.reader(&transfer),
        .gzip, .deflate => response.readerDecompressing(&transfer, &decompress, &window),
        else => return error.UnsupportedCompressionMethod,
    };
    var buf: [32 << 10]u8 = undefined;
    var total: usize = 0;
    while (true) {
        var parts = [_][]u8{&buf};
        const n = reader.readVec(&parts) catch |err| switch (err) {
            error.EndOfStream => break,
            else => return err,
        };
        if (n == 0) continue;
        total += n;
        if (total > req.limit()) return error.StreamTooLong;
        try sink.data(buf[0..n]);
    }
    if (h.content_encoding == .identity and h.content_length != null and total != h.content_length.?) return error.Truncated;
}

const Pipe = struct {
    io: Io,
    a: Allocator,
    fn head(self: Pipe, response: Response) !void {
        try ipc.send(self.io, .stdout(), .ready, try std.json.Stringify.valueAlloc(self.a, response, .{}));
    }
    fn data(self: Pipe, bytes: Bytes) !void {
        try ipc.send(self.io, .stdout(), .response, bytes);
    }
};

pub fn worker(io: Io, a: Allocator) !void {
    const input = try ipc.receive(io, a, .stdin()) orelse return;
    if (input.kind != .request) return error.InvalidFrame;
    const req = try decode(a, input.payload);
    var context: Network = .{ .threaded = Io.Threaded.init(std.heap.smp_allocator, .{}), .loopback_port = req.loopback_port };
    defer context.threaded.deinit();
    var network = context.threaded.io();
    var table = network.vtable.*;
    table.netConnectIp = checkedConnect;
    network.vtable = &table;
    const pipe = Pipe{ .io = io, .a = a };
    exchange(network, a, req, pipe) catch |err| return ipc.send(io, .stdout(), .failure, @errorName(err));
    try pipe.data("");
}

pub fn run(io: Io, a: Allocator, exe: Bytes, command: Bytes, sink: anytype) !void {
    var child = try ipc.spawnWeb(io, std.heap.smp_allocator, exe);
    defer child.kill(io);
    try ipc.send(io, child.stdin.?, .request, command);
    var headed = false;
    var scratch = std.heap.ArenaAllocator.init(std.heap.smp_allocator);
    defer scratch.deinit();
    while (true) {
        _ = scratch.reset(.{ .retain_with_limit = 64 << 10 });
        const frame = try ipc.receive(io, scratch.allocator(), child.stdout.?) orelse return error.Truncated;
        switch (frame.kind) {
            .ready => {
                if (headed) return error.InvalidFrame;
                try sink.head(try std.json.parseFromSliceLeaky(Response, a, frame.payload, .{ .allocate = .alloc_always }));
                headed = true;
            },
            .response => {
                if (!headed) return error.InvalidFrame;
                if (frame.payload.len == 0) return;
                try sink.data(frame.payload);
            },
            .failure => {
                if (mem.eql(u8, frame.payload, "Timeout")) return error.Timeout;
                if (mem.eql(u8, frame.payload, "StreamTooLong")) return error.StreamTooLong;
                if (mem.eql(u8, frame.payload, "AccessDenied")) return error.AccessDenied;
                return error.HttpFailure;
            },
            else => return error.InvalidFrame,
        }
    }
}

test "web egress validates each actual socket destination including mapped addresses" {
    testing.refAllDecls(@This());
    for ([_]Bytes{ "127.0.0.1", "192.168.1.1", "10.0.0.1", "169.254.169.254", "100.70.1.1", "::1", "::ffff:127.0.0.1", "fe80::1", "fd00::1", "2002:7f00:1::", "0.0.0.0" }) |host| try testing.expect(!public(try Io.net.IpAddress.parse(host, 80)));
    try testing.expect(public(try Io.net.IpAddress.parse("93.184.216.34", 443)));
    for ([_]Bytes{ "192.0.0.1", "192.0.2.10", "192.88.99.1", "198.51.100.1", "198.19.255.255", "203.0.113.5" }) |ip|
        try testing.expect(!public(try Ip.parse(ip, 443)));
    for ([_]Bytes{ "192.0.78.24", "192.88.98.7", "198.51.101.1", "198.20.0.1", "203.0.114.5" }) |ip|
        try testing.expect(public(try Ip.parse(ip, 443)));
}

test "web worker confines a development request to its explicit loopback port" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const args = &[_]Bytes{ "http-get", "http://localhost:18080/test" };
    const local = try decode(a, try std.json.Stringify.valueAlloc(a, Command{ .args = args, .mode = .ssp }, .{}));
    try testing.expectError(error.InvalidUrl, decode(a, try std.json.Stringify.valueAlloc(a, Command{ .args = args, .mode = .restricted }, .{})));
    for ([_]Bytes{ "127.0.0.1", "::1" }) |host| {
        try testing.expect(permitted(try Ip.parse(host, 18080), local.loopback_port));
        try testing.expect(!permitted(try Ip.parse(host, 18081), local.loopback_port));
    }
    for ([_]Bytes{ "127.0.0.2", "10.0.0.1", "93.184.216.34", "::ffff:127.0.0.1" }) |host| {
        try testing.expect(!permitted(try Ip.parse(host, 18080), local.loopback_port));
    }
    const remote = try request.parse(a, &.{ "http-get", "http://news.example/" }, .ssp);
    try testing.expect(!permitted(try Ip.parse("127.0.0.1", 80), remote.loopback_port));
}

test "web HTTP loopback preserves status, strips sensitive headers, never follows redirects and bounds nofile data" {
    const Fixture = struct {
        fn serve(io: Io, server: *Io.net.Server) !void {
            for ([_]Bytes{ "200 OK\r\nSet-Cookie: private\r\nX-Info: ok\r\nContent-Length: 2\r\n\r\nhi", "302 Found\r\nLocation: /elsewhere\r\nContent-Length: 0\r\n\r\n", "200 OK\r\nContent-Length: 131073\r\n\r\n" }) |response| {
                const stream = try server.accept(io);
                defer stream.close(io);
                var buf: [1024]u8 = undefined;
                var reader = stream.reader(io, &buf);
                try testing.expectEqualStrings("POST /test HTTP/1.1\r\n", try reader.interface.takeDelimiterInclusive('\n'));
                while ((try reader.interface.takeDelimiterInclusive('\n')).len > 2) {}
                try testing.expectEqualStrings("a=b", try reader.interface.take(3));
                var writer = stream.writer(io, &.{});
                try writer.interface.writeAll("HTTP/1.1 ");
                try writer.interface.writeAll(response);
            }
        }
        const Capture = struct {
            response: Response = .{},
            body: std.ArrayList(u8) = .empty,
            a: Allocator,
            fn head(self: *@This(), response: Response) !void {
                self.response = response;
            }
            fn data(self: *@This(), bytes: Bytes) !void {
                try self.body.appendSlice(self.a, bytes);
            }
        };
    };
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const io = testing.io;
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    var task = try io.concurrent(Fixture.serve, .{ io, &server });
    errdefer _ = task.cancel(io) catch {};
    const url = try a.print("http://127.0.0.1:{d}/test", .{server.socket.address.getPort()});
    const req = try request.parse(a, &.{ "http-post", url, "a=b", "--nofile" }, .ssp);
    var sink: Fixture.Capture = .{ .a = a };
    try exchange(io, a, req, &sink);
    try testing.expectEqualStrings("hi", sink.body.items);
    try testing.expect(mem.find(u8, sink.response.headers, "private") == null);
    try testing.expect(mem.find(u8, sink.response.headers, "X-Info: ok") != null);
    try exchange(io, a, req, &sink);
    try testing.expectEqual(302, sink.response.status);
    try testing.expectError(error.StreamTooLong, exchange(io, a, req, &sink));
    try task.await(io);
}
