const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;
const wire = @import("../protocol.zig");
const ghost_request_s = @import("../timeouts.zig").ghost_request_s;
const mem = std.mem;
const eql = std.ascii.eqlIgnoreCase;
const Stream = if (@import("builtin").os.tag == .windows) WinTcp else PosixStream;
const max_header = 1024 * 1024;
const max_frame = 16 * 1024 * 1024;
const timeout: Io.Clock.Duration = .{ .raw = .fromSeconds(5), .clock = .awake };
const Deadline = Io.Clock.Timestamp;
const Stop = std.atomic.Value(bool);

/// Separate connections invoke handle concurrently. Shared state must be
/// thread-safe; reply bytes must live through the per-message arena's lifetime.
pub const Handler = struct {
    context: *anyopaque,
    handle: *const fn (*anyopaque, Allocator, Bytes) anyerror!Bytes,
};

/// Only an explicit call opens a listener. The allocator and handler must
/// support concurrent clients; requests on one connection stay ordered.
pub fn serve(io: Io, allocator: Allocator, port: u16, max_connections: ?usize, handler: Handler) !void {
    return listenAndServe(io, allocator, port, max_connections, handler, null);
}

/// Stop only this listener. All clients, including outstanding callbacks, are
/// joined before returning; callbacks should honor Io cancellation.
pub fn serveUntil(io: Io, gpa: Allocator, port: u16, limit: ?usize, handler: Handler, stop: *const Stop) !void {
    if (stop.load(.acquire)) return;
    return listenAndServe(io, gpa, port, limit, handler, stop);
}

fn listenAndServe(io: Io, allocator: Allocator, port: u16, limit: ?usize, handler: Handler, stop: ?*const Stop) !void {
    if (limit == 0) return;
    var listener = try Stream.listen(io, port);
    defer listener.close(io);
    try serveOn(io, allocator, &listener, limit, handler, stop);
}

fn serveOn(io: Io, allocator: Allocator, listener: *Stream, limit: ?usize, handler: Handler, stop: ?*const Stop) !void {
    var state: Server = .{ .io = io, .allocator = allocator, .handler = handler, .stop = stop };
    const flag = stop orelse return state.run(listener, limit);

    // One cancellation boundary covers accept, slot exhaustion and the final
    // drain at the connection limit, without closing a descriptor under a task.
    var task = try io.concurrent(Server.run, .{ &state, listener, limit });
    errdefer task.cancel(io) catch {};
    while (!flag.load(.acquire)) {
        state.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(100) } }) catch |err| switch (err) {
            error.Timeout => continue,
            error.Canceled => return err,
        };
        return task.await(io);
    }
    task.cancel(io) catch |err| switch (err) {
        error.Canceled => {},
        else => return err,
    };
}

const Server = struct {
    io: Io,
    allocator: Allocator,
    handler: Handler,
    slots: Io.Semaphore = .{ .permits = 16 },
    stop: ?*const Stop,
    done: Io.Event = .unset,

    fn stopping(s: *Server) bool {
        return if (s.stop) |flag| flag.load(.acquire) else false;
    }

    fn run(s: *Server, listener: *Stream, limit: ?usize) !void {
        const io = s.io;
        defer s.done.set(io);
        var clients: Io.Group = .init;
        defer clients.cancel(io);
        var remaining = limit;
        while (remaining != 0) {
            if (s.stopping()) return;
            try s.slots.wait(io);
            const stream = listener.accept(io) catch |err| switch (err) {
                error.ConnectionAborted => {
                    s.slots.post(io);
                    continue;
                },
                else => return err,
            };
            errdefer stream.close(io);
            try clients.concurrent(io, client, .{ s, stream });
            if (remaining) |*n| n.* -= 1;
        }
        try clients.await(io);
    }

    fn client(s: *Server, stream: Stream) Io.Cancelable!void {
        defer s.slots.post(s.io);
        defer stream.close(s.io);
        return s.process(stream, .request, null);
    }

    fn process(s: *Server, stream: Stream, kind: Kind, quota: ?*RequestLimit) Io.Cancelable!void {
        var reader: Reader = .{};
        defer reader.deinit(s.allocator);
        while (!s.stopping()) {
            const frame = reader.next(s.io, stream, s.allocator, kind) catch |err| {
                // A failed connection must not stop the listener.
                const status: Bytes = switch (err) {
                    error.Canceled => return error.Canceled,
                    error.TooLarge => "413 Payload Too Large",
                    error.LengthRequired => "411 Length Required",
                    error.BadRequest => "400 Bad Request",
                    error.UnsupportedVersion => "505 Version Not Supported",
                    error.NotFound => "404 Not Found",
                    error.UnsupportedMedia => "415 Unsupported Media Type",
                    error.ExpectationFailed => "417 Expectation Failed",
                    else => return,
                };
                var buf: [128]u8 = undefined;
                const proto: Bytes = if (kind == .request and isHttp(reader.buf.items)) "HTTP/1.1" else "SSTP/1.4";
                const response = std.fmt.bufPrint(&buf, "{s} {s}\r\nConnection: close\r\nContent-Length: 0\r\n\r\n", .{ proto, status }) catch unreachable;
                writeAll(s.io, stream, response) catch return;
                return;
            };
            if (s.stopping()) return;
            if (quota) |q| if (!q.admit()) return;
            defer if (quota) |q| q.finish();
            var arena = std.heap.ArenaAllocator.init(s.allocator);
            defer arena.deinit();
            const reply = s.respond(arena.allocator(), frame) catch |err| switch (err) {
                error.Canceled => return error.Canceled,
                else => "SSTP/1.4 500 Internal Server Error\r\nConnection: close\r\n\r\n",
            };
            if (reply.len > max_frame) return;
            if (frame.head.request != null) {
                respondHttp(s.io, stream, frame, reply) catch return;
                if (!frame.head.keep) return;
            } else {
                // A roster change can cancel idle Direct readers, but an
                // admitted Ghost event has already run. Finish its bounded
                // write before this client releases its roster reference.
                const old = if (kind == .direct_request) s.io.swapCancelProtection(.blocked) else null;
                defer if (old) |state| {
                    _ = s.io.swapCancelProtection(state);
                };
                writeAll(s.io, stream, reply) catch return;
                if (!frame.head.keep) return;
                const end = mem.find(u8, reply, "\r\n\r\n") orelse return;
                const response = Head.parse(reply[0 .. end + 4], .native_response) catch return;
                if (!response.keep or (response.length orelse 0) != reply.len - end - 4) return;
            }
        }
    }

    fn respond(s: *Server, arena: Allocator, frame: Frame) !Bytes {
        const request = if (frame.head.request != null) unwrap(arena, frame) catch |err| switch (err) {
            error.OutOfMemory => return err,
            error.UnsupportedVersion => return "SSTP/1.4 505 Version Not Supported\r\n\r\n",
            else => return "SSTP/1.4 400 Bad Request\r\n\r\n",
        } else frame.bytes;
        return s.handler.handle(s.handler.context, arena, request);
    }
};

// Native SSTP and HTTP share one deadline-aware stream, including on Windows.
// The frame reader has already consumed the body; std.http owns the response.
fn respondHttp(io: Io, stream: Stream, frame: Frame, reply: Bytes) !void {
    const Output = struct {
        writer: Io.Writer,
        io: Io,
        stream: Stream,
        deadline: Deadline,

        fn drain(w: *Io.Writer, data: []const Bytes, splat: usize) Io.Writer.Error!usize {
            const out: *const @This() = @alignCast(@fieldParentPtr("writer", w));
            const bytes = if (w.end != 0) w.buffered() else blk: {
                for (data, 0..) |part, i| {
                    if (i + 1 == data.len and splat == 0) break;
                    if (part.len != 0) break :blk part;
                }
                return 0;
            };
            const n = out.stream.write(out.io, bytes, out.deadline) catch return error.WriteFailed;
            if (n == 0) return error.WriteFailed;
            return w.consume(n);
        }
    };
    var buf: [512]u8 = undefined;
    var out: Output = .{
        .writer = .{ .buffer = &buf, .vtable = &.{ .drain = Output.drain } },
        .io = io,
        .stream = stream,
        .deadline = .fromNow(io, timeout),
    };
    var server = std.http.Server.init(.ending, &out.writer);
    var request: std.http.Server.Request = .{ .server = &server, .head = frame.head.request.?, .head_buffer = "" };
    const headers = [_]std.http.Header{
        .{ .name = "Content-Type", .value = "text/plain" },
        .{ .name = "Vary", .value = "Origin" },
        .{ .name = "Access-Control-Allow-Origin", .value = frame.origin() },
    };
    try request.respond(reply, .{ .extra_headers = headers[0..if (frame.head.local_origin) @as(usize, 3) else 2] });
}

// Only canonical browser origins. No credentials, paths, subdomains, opaque
// origins, or DNS resolution. CORS is read permission, not SSTP authority.
fn localOrigin(origin: Bytes) bool {
    const authority = if (mem.startsWith(u8, origin, "http://"))
        origin[7..]
    else if (mem.startsWith(u8, origin, "https://"))
        origin[8..]
    else
        return false;
    for ([_]Bytes{ "localhost", "127.0.0.1", "[::1]" }) |host| {
        if (!mem.startsWith(u8, authority, host)) continue;
        const tail = authority[host.len..];
        if (tail.len == 0) return true;
        if (tail.len < 2 or tail.len > 6 or tail[0] != ':' or tail[1] == '0') return false;
        for (tail[1..]) |c| if (!std.ascii.isDigit(c)) return false;
        _ = std.fmt.parseUnsigned(u16, tail[1..], 10) catch return false;
        return true;
    }
    return false;
}

/// The HTTP envelope, not any headers inside it, defines origin and persistence.
/// A local Origin only permits the sender to request local delivery.
fn unwrap(arena: Allocator, frame: Frame) !Bytes {
    const body = frame.body();
    try validateRequest(body);
    const origin = frame.origin();
    var out = try std.ArrayList(u8).initCapacity(arena, body.len + origin.len + 48);
    var lines = mem.splitSequence(u8, body, "\r\n");
    var level: ?Bytes = null;
    out.appendSliceAssumeCapacity(lines.first());
    out.appendSliceAssumeCapacity("\r\n");
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const name = line[0..mem.findScalar(u8, line, ':').?];
        if (eql(name, "SecurityLevel")) {
            // Do not collapse duplicate claims into one valid local request.
            level = if (level == null) mem.trim(u8, line[name.len + 1 ..], " \t") else "";
            continue;
        }
        if (eql(name, "Connection") or eql(name, "Keep-Alive") or eql(name, "SecurityOrigin") or eql(name, "ID")) continue;
        out.appendSliceAssumeCapacity(line);
        out.appendSliceAssumeCapacity("\r\n");
    }
    out.appendSliceAssumeCapacity("SecurityOrigin: ");
    out.appendSliceAssumeCapacity(origin);
    out.appendSliceAssumeCapacity(if (frame.head.local_origin and eql(level orelse "", "local"))
        "\r\nSecurityLevel: local\r\n\r\n"
    else
        "\r\nSecurityLevel: external\r\n\r\n");
    return out.items;
}

fn validateRequest(bytes: Bytes) !void {
    if (bytes.len > max_header) return error.TooLarge;
    // Preserve SAORI requests for the router's "direct sstp only" refusal.
    // A status line (including a protocol token in its reason) is not a request.
    const method, const version = mem.cutScalarLast(u8, firstLine(bytes), ' ') orelse return error.BadRequest;
    if (mem.findScalar(u8, method, '/') != null) return error.BadRequest;
    if (!mem.startsWith(u8, version, "SSTP/") and !mem.eql(u8, version, "SAORI/1.0")) return error.BadRequest;
    const n = wire.prefixLength(bytes) catch |err| switch (err) {
        error.UnsupportedVersion => return error.UnsupportedVersion,
        else => return error.BadRequest,
    };
    if (n != bytes.len) return error.BadRequest;
}

/// One exchange, preserving the envelope and response bytes on the wire.
pub fn exchange(io: Io, arena: Allocator, port: u16, request: Bytes) !Bytes {
    if (request.len > max_frame) return error.TooLarge;
    const http = isHttp(request);
    if (!http) try validateRequest(request);
    const stream = try Stream.connect(io, port);
    defer stream.close(io);
    return exchangeOn(io, arena, stream, request, if (http) .http_response else .native_response);
}

fn exchangeOn(io: Io, arena: Allocator, stream: Stream, request: Bytes, response: Kind) !Bytes {
    try writeAll(io, stream, request);
    var reader: Reader = .{};
    errdefer reader.deinit(arena);
    const frame = try reader.next(io, stream, arena, response);
    reader.buf.items.len = frame.bytes.len;
    return reader.buf.toOwnedSlice(arena);
}

fn firstLine(bytes: Bytes) Bytes {
    return bytes[0 .. mem.find(u8, bytes, "\r\n") orelse bytes.len];
}

fn isHttp(bytes: Bytes) bool {
    return mem.find(u8, firstLine(bytes), " HTTP/") != null;
}

const Kind = enum {
    request,
    direct_request,
    http_response,
    native_response,
    direct_execute,
    header_response,

    fn isRequest(kind: Kind) bool {
        return kind == .request or kind == .direct_request;
    }

    fn readDeadline(kind: Kind, start: Deadline) Deadline {
        if (kind.isRequest()) return start.addDuration(timeout);
        // The server admits 16 concurrent clients, but the client deliberately
        // budgets for just one same-ghost call ahead of its own, plus delivery.
        return start.addDuration(.{ .clock = .awake, .raw = .fromSeconds(2 * ghost_request_s + 5) });
    }
};

const Head = struct {
    request: ?std.http.Server.Request.Head = null,
    keep: bool = false,
    length: ?usize = null,
    origin: ?[2]usize = null,
    local_origin: bool = false,
    expect_continue: bool = false,

    fn parse(bytes: Bytes, kind: Kind) !Head {
        if (kind == .http_response or (kind == .request and isHttp(bytes))) return parseHttp(bytes, kind);
        var lines = mem.splitSequence(u8, bytes, "\r\n");
        const first = lines.first();
        var head: Head = .{};
        if (kind.isRequest()) {
            try validateRequest(bytes);
        } else if (!mem.startsWith(u8, first, "SSTP/") and !mem.startsWith(u8, first, "SAORI/1.0 ")) return error.BadRequest;

        var close = false;
        while (lines.next()) |line| {
            if (line.len == 0) break;
            const name, const raw = mem.cutScalar(u8, line, ':') orelse return error.BadRequest;
            if (name.len == 0) return error.BadRequest;
            const value = mem.trim(u8, raw, " \t");
            if (eql(name, "Content-Length")) {
                if (head.length != null or !decimal(value)) return error.BadRequest;
                const len = std.fmt.parseUnsigned(usize, value, 10) catch return error.TooLarge;
                if (len > max_frame - bytes.len) return error.TooLarge;
                head.length = len;
            } else if (eql(name, "Connection")) {
                head.connection(value, &close);
            }
        }
        if (kind == .direct_execute and head.length == null) {
            const status = (mem.cutScalar(u8, first, ' ') orelse return error.BadRequest)[1];
            if (!mem.startsWith(u8, status, "200 ")) head.length = 0;
        }
        if (!kind.isRequest() and mem.startsWith(u8, first, "SAORI/1.0 ")) {
            if ((head.length orelse 0) != 0) return error.BadRequest;
            head.length = 0;
            close = true;
        }
        head.keep = head.keep and !close;
        return head;
    }

    fn decimal(value: Bytes) bool {
        return value.len != 0 and mem.findNone(u8, value, "0123456789") == null;
    }

    fn connection(head: *Head, value: Bytes, close: *bool) void {
        var tokens = mem.splitScalar(u8, value, ',');
        while (tokens.next()) |part| {
            const token = mem.trim(u8, part, " \t");
            if (eql(token, "close")) close.* = true;
            if (eql(token, "keep-alive")) head.keep = true;
        }
    }

    fn parseHttp(bytes: Bytes, kind: Kind) !Head {
        var head: Head = .{};
        if (kind == .request) {
            var req = std.http.Server.Request.Head.parse(bytes) catch {
                const first = firstLine(bytes);
                if (!mem.startsWith(u8, first, "POST /api/sstp/v1 ")) return error.NotFound;
                if (!mem.endsWith(u8, first, " HTTP/1.1") and !mem.endsWith(u8, first, " HTTP/1.0")) return error.UnsupportedVersion;
                return error.BadRequest;
            };
            if (req.method != .POST or !mem.eql(u8, req.target, "/api/sstp/v1")) return error.NotFound;
            if (req.transfer_compression != .identity) return error.UnsupportedMedia;
            head.keep = req.version == .@"HTTP/1.1";
            // The shared frame buffer can grow while receiving the body.
            // Never retain pointers into its old allocation.
            req.target = "/api/sstp/v1";
            req.content_type = null;
            req.expect = null;
            head.request = req;
        } else {
            if (bytes.len < 12 or !decimal(bytes[9..12])) return error.BadRequest;
            const response = std.http.Client.Response.Head.parse(bytes) catch return error.BadRequest;
            head.keep = response.version == .@"HTTP/1.1";
            if (response.content_length) |length| {
                if (length > max_frame) return error.TooLarge;
                head.length = @intCast(length);
            }
        }
        // SSTP requires one uncompressed text/plain body with a decimal
        // byte count. std.http also accepts other encodings and counts.
        var close = false;
        var plain = false;
        var counted = false;
        var headers = std.http.HeaderIterator.init(bytes);
        while (headers.next()) |header| {
            const name = header.name;
            const value = header.value;
            if (bytes[@intFromPtr(name.ptr) - @intFromPtr(bytes.ptr) + name.len] != ':') return error.BadRequest;
            for (name) |b| if (b <= ' ' or b >= 127) return error.BadRequest;
            for (value) |b| if ((b < ' ' and b != '\t') or b == 127) return error.BadRequest;
            if (eql(name, "Content-Length")) {
                if (counted or !decimal(value)) return error.BadRequest;
                counted = true;
            } else if (eql(name, "Transfer-Encoding")) {
                return error.BadRequest;
            } else if (eql(name, "Connection")) {
                head.connection(value, &close);
            } else if (kind == .request) {
                if (eql(name, "Content-Type")) {
                    const media = value[0 .. mem.findScalar(u8, value, ';') orelse value.len];
                    if (plain or !eql(mem.trimEnd(u8, media, " \t"), "text/plain")) return error.UnsupportedMedia;
                    plain = true;
                } else if (eql(name, "Origin")) {
                    if (head.origin != null or value.len == 0) return error.BadRequest;
                    for (value) |b| if (b <= ' ' or b >= 127) return error.BadRequest;
                    const start = @intFromPtr(value.ptr) - @intFromPtr(bytes.ptr);
                    head.origin = .{ start, start + value.len };
                    head.local_origin = localOrigin(value);
                } else if (eql(name, "Expect")) {
                    if (!eql(value, "100-continue")) return error.ExpectationFailed;
                    head.expect_continue = true;
                }
            }
        }
        head.keep = head.keep and !close;
        if (head.request) |*req| {
            const length = req.content_length orelse return error.LengthRequired;
            if (length > max_frame - bytes.len) return error.TooLarge;
            if (!plain) return error.UnsupportedMedia;
            head.length = @intCast(length);
            req.keep_alive = head.keep;
        } else if (head.keep and head.length == null) return error.LengthRequired;
        return head;
    }
};

const Frame = struct {
    bytes: Bytes,
    header_size: usize,
    head: Head,

    fn origin(f: Frame) Bytes {
        const range = f.head.origin orelse return "null";
        return f.bytes[range[0]..range[1]];
    }

    fn body(f: Frame) Bytes {
        return f.bytes[f.header_size..];
    }
};

/// Keep surplus stream bytes for the next frame. Only re-scan the overlap of a
/// possible CRLFCRLF split between reads. A deadline covers the entire frame.
const Reader = struct {
    buf: std.ArrayList(u8) = .empty,
    consumed: usize = 0,

    fn deinit(r: *Reader, alloc: Allocator) void {
        r.buf.deinit(alloc);
    }

    fn more(r: *Reader, io: Io, stream: Stream, alloc: Allocator, deadline: Deadline, limit: usize) !bool {
        const used = r.buf.items.len;
        if (used >= limit) return error.TooLarge;
        if (used == r.buf.capacity) try r.buf.ensureTotalCapacityPrecise(alloc, @min(limit, @max(4096, used * 2)));
        const dst = r.buf.unusedCapacitySlice();
        const n = try stream.read(io, dst[0..@min(dst.len, limit - used)], deadline);
        r.buf.items.len += n;
        return n != 0;
    }

    fn discard(r: *Reader, n: usize) void {
        const tail = r.buf.items[n..];
        mem.copyForwards(u8, r.buf.items[0..tail.len], tail);
        r.buf.items.len = tail.len;
    }

    fn next(r: *Reader, io: Io, stream: Stream, alloc: Allocator, kind: Kind) !Frame {
        if (r.consumed != 0) r.discard(r.consumed);
        r.consumed = 0;
        const deadline = kind.readDeadline(.now(io, .awake));
        // Native SSTP can return the entire script inside a header, including
        // a full-sized request's script plus additional response fields.
        const header_limit = if (kind.isRequest() or kind == .http_response) max_header else @as(usize, max_frame);
        var scan: usize = 0;
        var allow_continue = kind == .http_response;
        const size = while (true) {
            if (mem.findPos(u8, r.buf.items, scan, "\r\n\r\n")) |i| {
                // Even an eager sender can get 100 Continue before the final
                // response if the server received the headers separately.
                if (allow_continue and mem.startsWith(u8, r.buf.items, "HTTP/1.1 100 ")) {
                    r.discard(i + 4);
                    allow_continue = false;
                    scan = 0;
                    continue;
                }
                break i + 4;
            }
            scan = r.buf.items.len -| 3;
            if (!try r.more(io, stream, alloc, deadline, header_limit)) return error.EndOfStream;
        };
        const head = try Head.parse(r.buf.items[0..size], kind);
        if (head.length) |length| {
            const total = size + length;
            if (head.expect_continue and r.buf.items.len < total) try writeAll(io, stream, "HTTP/1.1 100 Continue\r\n\r\n");
            while (r.buf.items.len < total) {
                if (!try r.more(io, stream, alloc, deadline, total)) return error.TruncatedBody;
            }
            r.consumed = total;
        } else if (kind.isRequest() or head.keep or kind == .header_response) {
            r.consumed = size;
        } else {
            // Legacy SSTP extra data may follow the header in a separate read.
            // Only close (or a legacy NUL), not a blank line, delimits it.
            const limit = max_frame + if (kind == .http_response) size else 0;
            scan = size;
            while (true) {
                if (kind != .http_response) {
                    if (mem.findScalarPos(u8, r.buf.items, scan, 0)) |i| {
                        r.consumed = i + 1;
                        break;
                    }
                }
                scan = r.buf.items.len;
                if (scan == limit) {
                    var extra: [1]u8 = undefined;
                    if (try stream.read(io, &extra, deadline) != 0) return error.TooLarge;
                } else if (try r.more(io, stream, alloc, deadline, limit)) continue;
                r.consumed = scan;
                break;
            }
        }
        return .{ .bytes = r.buf.items[0..r.consumed], .header_size = size, .head = head };
    }
};

fn writeAll(io: Io, stream: Stream, data: Bytes) !void {
    const deadline = Deadline.fromNow(io, timeout);
    var sent: usize = 0;
    while (sent < data.len) {
        const n = try stream.write(io, data[sent..], deadline);
        if (n == 0) return error.EndOfStream;
        sent += n;
    }
}

/// A Direct request, not a connection, consumes a slot. Keep the server alive
/// until all admitted replies have finished writing, including out of order.
pub const RequestLimit = struct {
    remaining: std.atomic.Value(usize),
    outstanding: std.atomic.Value(usize),

    pub fn init(count: usize) RequestLimit {
        return .{ .remaining = .init(count), .outstanding = .init(count) };
    }

    fn admit(q: *RequestLimit) bool {
        var n = q.remaining.load(.monotonic);
        while (n != 0) {
            n = q.remaining.cmpxchgWeak(n, n - 1, .monotonic, .monotonic) orelse return true;
        }
        return false;
    }

    fn finish(q: *RequestLimit) void {
        _ = q.outstanding.fetchSub(1, .release);
    }

    pub fn left(q: *const RequestLimit) usize {
        return q.outstanding.load(.acquire);
    }
};

/// Connected AF_UNIX streams share the native SSTP framing, deadlines and
/// request loop. The local transport owns discovery, addressing and close.
pub const Unix = struct {
    pub fn serve(io: Io, gpa: Allocator, peer: Io.net.Stream, handler: Handler, stop: *const Stop, quota: ?*RequestLimit) Io.Cancelable!void {
        var server: Server = .{ .io = io, .allocator = gpa, .handler = handler, .stop = stop };
        return server.process(.{ .socket = peer.socket }, .direct_request, quota);
    }

    pub fn connect(io: Io, path: Bytes) !Io.net.Stream {
        const addr = try Io.net.UnixAddress.init(path);
        return .{ .socket = (try PosixStream.connectTo(io, .{ .local = addr })).socket };
    }

    pub fn send(io: Io, peer: Io.net.Stream, data: Bytes) !void {
        return writeAll(io, .{ .socket = peer.socket }, data);
    }

    pub fn readExact(io: Io, peer: Io.net.Stream, dst: []u8) !void {
        const stream: PosixStream = .{ .socket = peer.socket };
        const deadline = Deadline.fromNow(io, timeout);
        var pos: usize = 0;
        while (pos < dst.len) {
            const n = try stream.read(io, dst[pos..], deadline);
            if (n == 0) return error.EndOfStream;
            pos += n;
        }
    }

    pub fn exchange(io: Io, arena: Allocator, peer: Io.net.Stream, request: Bytes) !Bytes {
        try validateRequest(request);
        // Ninixw waits for another request even after emitting Connection:
        // close. Only EXECUTE can carry uncounted data after the blank line.
        const extra = std.ascii.startsWithIgnoreCase(request, "EXECUTE SSTP/");
        return exchangeOn(io, arena, .{ .socket = peer.socket }, request, if (extra) .direct_execute else .header_response);
    }
};

const PosixStream = struct {
    socket: Io.net.Socket,

    fn listen(io: Io, number: u16) !PosixStream {
        const addr: Io.net.IpAddress = .{ .ip4 = .loopback(number) };
        return .{ .socket = (try addr.listen(io, .{})).socket };
    }

    fn accept(s: PosixStream, io: Io) !PosixStream {
        var listener: Io.net.Server = .{ .socket = s.socket, .options = {} };
        const peer = try listener.accept(io);
        // Check the source too: the listener's bind address is a destination.
        if (peer.socket.address != .ip4 or peer.socket.address.ip4.bytes[0] != 127) {
            peer.close(io);
            return error.ConnectionAborted;
        }
        return .{ .socket = peer.socket };
    }

    fn port(s: PosixStream) !u16 {
        return s.socket.address.getPort();
    }

    fn close(s: PosixStream, io: Io) void {
        s.socket.close(io);
    }

    // Threaded.connect does not implement ConnectOptions.timeout. Cancel the
    // connect operation on expiry and close a socket that raced cancellation.
    const Destination = union(enum) { tcp: Io.net.IpAddress, local: Io.net.UnixAddress };

    fn dial(io: Io, destination: Destination, done: *Io.Event) !PosixStream {
        defer done.set(io);
        const peer = switch (destination) {
            .tcp => |addr| try addr.connect(io, .{ .mode = .stream, .protocol = .tcp }),
            .local => |addr| try addr.connect(io),
        };
        return .{ .socket = peer.socket };
    }

    fn connect(io: Io, number: u16) !PosixStream {
        return connectTo(io, .{ .tcp = .{ .ip4 = .loopback(number) } });
    }

    fn connectTo(io: Io, destination: Destination) !PosixStream {
        var done: Io.Event = .unset;
        var future = try io.concurrent(dial, .{ io, destination, &done });
        done.waitTimeout(io, .{ .duration = timeout }) catch |err| {
            if (future.cancel(io)) |stream| stream.close(io) else |_| {}
            return err;
        };
        return future.await(io);
    }

    fn read(s: PosixStream, io: Io, dst: []u8, deadline: Deadline) !usize {
        var data = [_][]u8{dst};
        const result = try io.operateTimeout(.{ .net_read = .{
            .socket_handle = s.socket.handle,
            .data = &data,
        } }, .{ .deadline = deadline });
        return (try result.net_read).data_len;
    }

    fn write(s: PosixStream, io: Io, src: Bytes, deadline: Deadline) !usize {
        // Recheck writability between chunks rather than blocking on a large send.
        const result = try io.operateTimeout(.{ .net_write = .{
            .socket_handle = s.socket.handle,
            .data = &.{src[0..@min(src.len, 16 * 1024)]},
        } }, .{ .deadline = deadline });
        return result.net_write;
    }
};

// Threaded.operateTimeout does not support sockets on Windows. Use Winsock
// nonblocking sockets for both native Windows and Wine, never raw AFD handles.
const WinTcp = struct {
    const ws = std.os.windows.ws2_32;
    const Addr = ws.sockaddr.in;
    const invalid = std.math.maxInt(usize);
    const would_block = 10035;
    const readable = 0x0100;
    const writable = 0x0010;
    const PollFd = extern struct { fd: usize, events: i16, revents: i16 = 0 };
    const api = struct {
        extern "ws2_32" fn WSAStartup(u16, *anyopaque) callconv(.winapi) c_int;
        extern "ws2_32" fn WSACleanup() callconv(.winapi) c_int;
        extern "ws2_32" fn WSAGetLastError() callconv(.winapi) c_int;
        extern "ws2_32" fn WSASocketW(c_int, c_int, c_int, ?*anyopaque, u32, u32) callconv(.winapi) usize;
        extern "ws2_32" fn closesocket(usize) callconv(.winapi) c_int;
        extern "ws2_32" fn ioctlsocket(usize, u32, *u32) callconv(.winapi) c_int;
        extern "ws2_32" fn WSAPoll(*PollFd, u32, c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn bind(usize, *const Addr, c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn getsockname(usize, *Addr, *c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn getsockopt(usize, c_int, c_int, *c_int, *c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn listen(usize, c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn accept(usize, ?*Addr, ?*c_int) callconv(.winapi) usize;
        extern "ws2_32" fn connect(usize, *const Addr, c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn send(usize, [*]const u8, c_int, c_int) callconv(.winapi) c_int;
        extern "ws2_32" fn recv(usize, [*]u8, c_int, c_int) callconv(.winapi) c_int;
        extern "kernel32" fn SetHandleInformation(usize, u32, u32) callconv(.winapi) c_int;
    };

    fd: usize,
    startup: bool,

    fn addr(number: u16) Addr {
        return .{ .addr = mem.nativeToBig(u32, 0x7f000001), .port = mem.nativeToBig(u16, number) };
    }

    fn open() !WinTcp {
        // WSADATA is output-only and has different layouts on Win32 and Win64.
        var info: [512]u8 align(@alignOf(usize)) = undefined;
        if (api.WSAStartup(0x0202, &info) != 0) return error.NetworkDown;
        errdefer _ = api.WSACleanup();
        const fd = api.WSASocketW(ws.AF.INET, ws.SOCK.STREAM, 6, null, 0, 0x80); // WSA_FLAG_NO_HANDLE_INHERIT
        if (fd == invalid) return error.SocketOpenFailed;
        errdefer _ = api.closesocket(fd);
        var enabled: u32 = 1;
        if (api.ioctlsocket(fd, 0x8004667e, &enabled) != 0) return error.SocketModeUnsupported; // FIONBIO
        return .{ .fd = fd, .startup = true };
    }

    fn close(s: WinTcp, _: Io) void {
        _ = api.closesocket(s.fd);
        if (s.startup) _ = api.WSACleanup();
    }

    fn wait(s: WinTcp, io: Io, events: i16, deadline: ?Deadline) !void {
        var p: PollFd = .{ .fd = s.fd, .events = events };
        while (true) {
            try io.checkCancel();
            const ms = if (deadline) |d| d.durationFromNow(io).raw.toMilliseconds() else 100;
            if (ms <= 0) return error.Timeout;
            switch (api.WSAPoll(&p, 1, @intCast(@min(ms, 100)))) {
                0 => continue,
                1 => return,
                else => return error.SocketPollFailed,
            }
        }
    }

    fn listen(io: Io, number: u16) !WinTcp {
        const s = try open();
        errdefer s.close(io);
        if (api.bind(s.fd, &addr(number), @sizeOf(Addr)) != 0) return error.AddressInUse;
        if (api.listen(s.fd, 128) != 0) return error.ListenFailed;
        return s;
    }

    fn port(s: WinTcp) !u16 {
        var address: Addr = undefined;
        var size: c_int = @sizeOf(Addr);
        if (api.getsockname(s.fd, &address, &size) != 0) return error.AddressUnavailable;
        return mem.bigToNative(u16, address.port);
    }

    fn accept(s: WinTcp, io: Io) !WinTcp {
        while (true) {
            try s.wait(io, readable, null);
            var peer: Addr = undefined;
            var size: c_int = @sizeOf(Addr);
            const fd = api.accept(s.fd, &peer, &size);
            if (fd == invalid) switch (api.WSAGetLastError()) {
                would_block => continue,
                10053, 10054 => return error.ConnectionAborted,
                else => return error.AcceptFailed,
            };
            errdefer _ = api.closesocket(fd);
            if (mem.bigToNative(u32, peer.addr) >> 24 != 127) return error.ConnectionAborted;
            if (api.SetHandleInformation(fd, 1, 0) == 0) return error.HandleSetupFailed;
            return .{ .fd = fd, .startup = false };
        }
    }

    fn connect(io: Io, number: u16) !WinTcp {
        const s = try open();
        errdefer s.close(io);
        if (api.connect(s.fd, &addr(number), @sizeOf(Addr)) != 0) {
            if (api.WSAGetLastError() != would_block) return error.ConnectionRefused;
            try s.wait(io, writable, Deadline.fromNow(io, timeout));
            var code: c_int = undefined;
            var size: c_int = @sizeOf(c_int);
            if (api.getsockopt(s.fd, ws.SOL.SOCKET, ws.SO.ERROR, &code, &size) != 0 or code != 0)
                return error.ConnectionRefused;
        }
        return s;
    }

    fn read(s: WinTcp, io: Io, dst: []u8, deadline: Deadline) !usize {
        while (true) {
            try s.wait(io, readable, deadline);
            const n = api.recv(s.fd, dst.ptr, @intCast(dst.len), 0);
            if (n >= 0) return @intCast(n);
            if (api.WSAGetLastError() != would_block) return error.ReadFailed;
        }
    }

    fn write(s: WinTcp, io: Io, src: Bytes, deadline: Deadline) !usize {
        while (true) {
            try s.wait(io, writable, deadline);
            const n = api.send(s.fd, src.ptr, @intCast(src.len), 0);
            if (n >= 0) return @intCast(n);
            if (api.WSAGetLastError() != would_block) return error.WriteFailed;
        }
    }
};

const Fixture = struct {
    const request = "EXECUTE SSTP/1.4\r\nCharset: UTF-8\r\nCommand: GetVersion\r\n\r\n";
    const persistent = "EXECUTE SSTP/1.4\r\nCharset: UTF-8\r\nCommand: GetVersion\r\nConnection: keep-alive\r\n\r\n";
    const response = "SSTP/1.4 200 OK\r\nCharset: UTF-8\r\n\r\n版本\r\n\r\n";
    const counted = "SSTP/1.4 200 OK\r\nCharset: UTF-8\r\nConnection: keep-alive\r\nKeep-Alive: timeout=5\r\nContent-Length: 6\r\n\r\n版本";
    const post = "POST /api/sstp/v1 HTTP/1.1\r\nHost: localhost\r\nContent-Type: text/plain; charset=UTF-8\r\n";
    const saori = "EXECUTE SAORI/1.0\r\nCharset: UTF-8\r\nModule: internal_text\r\n";

    calls: std.atomic.Value(usize) = .init(0),

    fn handle(raw: *anyopaque, _: Allocator, input: Bytes) !Bytes {
        const self: *Fixture = @ptrCast(@alignCast(raw));
        _ = self.calls.fetchAdd(1, .monotonic);
        if (std.mem.eql(u8, input, persistent)) return counted;
        if (std.mem.eql(u8, input, request)) return response;
        if (std.mem.eql(u8, input, saori ++ "\r\n") or
            std.mem.eql(u8, input, saori ++ "SecurityOrigin: null\r\nSecurityLevel: external\r\n\r\n"))
            return "SAORI/1.0 400 Bad Request\r\nCharset: UTF-8\r\nErrorDescription: direct sstp only\r\n\r\n";
        if (std.mem.eql(u8, input, "NOTIFY SSTP/1.1\r\nCharset: UTF-8\r\nEvent: OnTest\r\nReference0: 伺か\r\nSecurityOrigin: https://localhost.example\r\nSecurityLevel: external\r\n\r\n")) return "SSTP/1.4 420 Refuse\r\n\r\n";
        return error.UnexpectedRequest;
    }

    fn handler(self: *Fixture) Handler {
        return .{ .context = self, .handle = handle };
    }
};

test "loopback: stop wakes idle accept and joins keep-alive clients even at the connection limit" {
    const io = testing.io;
    const Session = struct {
        stop: std.atomic.Value(bool) = .init(false),
        done: Io.Event = .unset,
        fixture: Fixture = .{},

        fn run(self: *@This(), listener: ?*Stream, limit: ?usize) !void {
            defer self.done.set(io);
            const handler = self.fixture.handler();
            if (listener) |tcp| return serveOn(io, testing.allocator, tcp, limit, handler, &self.stop);
            try serveUntil(io, testing.allocator, 0, limit, handler, &self.stop);
        }
    };
    for ([_]?usize{ null, 2, 1 }) |limit| {
        // Only pre-bind when the client needs to know the ephemeral port.
        var listener = if (limit != null) try Stream.listen(io, 0) else null;
        defer if (listener) |tcp| tcp.close(io);
        var session: Session = .{};
        var server = try io.concurrent(Session.run, .{ &session, if (listener) |*tcp| tcp else null, limit });
        defer server.cancel(io) catch {};
        const client = if (listener) |tcp| try Stream.connect(io, try tcp.port()) else null;
        defer if (client) |stream| stream.close(io);
        if (client) |stream| {
            try writeAll(io, stream, Fixture.persistent);
            var reader: Reader = .{};
            defer reader.deinit(testing.allocator);
            const frame = try reader.next(io, stream, testing.allocator, .native_response);
            try testing.expectEqualStrings(Fixture.counted, frame.bytes);
        }
        try testing.expectError(error.Timeout, session.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(30) } }));
        session.stop.store(true, .release);
        try session.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(1) } });
        try server.await(io);
        if (client) |stream| {
            var byte: [1]u8 = undefined;
            try testing.expectEqual(0, try stream.read(io, &byte, .fromNow(io, timeout)));
        }
    }
}

test "Direct stream: cancellation during a committed callback still delivers its reply" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    const Gate = struct {
        entered: Io.Event = .unset,

        fn handle(raw: *anyopaque, _: Allocator, _: Bytes) !Bytes {
            const gate: *@This() = @ptrCast(@alignCast(raw));
            var stop: Io.Event = .unset;
            gate.entered.set(io);
            stop.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } }) catch |err| switch (err) {
                // Simulate the deferred cancel observed after a Ghost's
                // protected IPC call has already performed the event.
                error.Canceled => io.recancel(),
                error.Timeout => return error.Timeout,
            };
            return Fixture.counted;
        }
    };
    var listener = try Stream.listen(io, 0);
    defer listener.close(io);
    const client = try Stream.connect(io, try listener.port());
    defer client.close(io);
    const peer = try listener.accept(io);
    defer peer.close(io);
    var gate: Gate = .{};
    var stop: Stop = .init(false);
    var serving = try io.concurrent(Unix.serve, .{ io, testing.allocator, .{ .socket = peer.socket }, .{ .context = &gate, .handle = Gate.handle }, &stop, null });
    defer serving.cancel(io) catch {};
    try writeAll(io, client, Fixture.persistent);
    try gate.entered.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
    stop.store(true, .release);
    serving.cancel(io) catch |err| switch (err) {
        error.Canceled => {},
    };
    var buf: [Fixture.counted.len]u8 = undefined;
    try Unix.readExact(io, .{ .socket = client.socket }, &buf);
    try testing.expectEqualStrings(Fixture.counted, &buf);
}

test "loopback: a stop flag does not delay normal completion at the connection limit" {
    const io = testing.io;
    var listener = try Stream.listen(io, 0);
    defer listener.close(io);
    const stop: std.atomic.Value(bool) = .init(false);
    var fixture: Fixture = .{};
    var server = try io.concurrent(serveOn, .{ io, testing.allocator, &listener, 1, fixture.handler(), &stop });
    defer server.cancel(io) catch {};
    const response = try exchange(io, testing.allocator, try listener.port(), Fixture.request);
    defer testing.allocator.free(response);
    try testing.expectEqualStrings(Fixture.response, response);
    try server.await(io);
}

test "loopback: idle peer does not block other exchanges and native framing preserves legacy and counted UTF-8 bytes" {
    const io = testing.io;
    var listener = try Stream.listen(io, 0);
    defer listener.close(io);
    const port = try listener.port();
    var fixture: Fixture = .{};
    var server = try io.concurrent(serveOn, .{ io, testing.allocator, &listener, 3, fixture.handler(), null });
    defer server.cancel(io) catch {};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const client = try Stream.connect(io, port);
    {
        defer client.close(io);
        try writeAll(io, client, "EXEC");
        try testing.expectEqualStrings(Fixture.response, try exchange(io, arena.allocator(), port, Fixture.request));
        try writeAll(io, client, Fixture.persistent[4..]);
        var reader: Reader = .{};
        defer reader.deinit(testing.allocator);
        const frame = try reader.next(io, client, testing.allocator, .native_response);
        try testing.expectEqualStrings(Fixture.counted, frame.bytes);
        try writeAll(io, client, Fixture.request);
        try testing.expectEqualStrings(Fixture.response, (try reader.next(io, client, testing.allocator, .native_response)).bytes);
    }
    try testing.expectEqualStrings(Fixture.counted, try exchange(io, arena.allocator(), port, Fixture.persistent));
    try server.await(io);
    try testing.expectEqual(@as(usize, 4), fixture.calls.load(.monotonic));
}

test "HTTP: framing, security override, SSTP errors as HTTP 200, and HTTP-only persistence" {
    const io = testing.io;
    var listener = try Stream.listen(io, 0);
    defer listener.close(io);
    const port = try listener.port();
    var fixture: Fixture = .{};
    var server = try io.concurrent(serveOn, .{ io, testing.allocator, &listener, 2, fixture.handler(), null });
    defer server.cancel(io) catch {};
    const body = "NOTIFY SSTP/1.1\r\nCharset: UTF-8\r\nEvent: OnTest\r\nReference0: 伺か\r\nConnection: close\r\nSecurityLevel: local\r\nSecurityOrigin: http://localhost\r\nID: secret\r\n\r\n";
    const post = Fixture.post ++ "Origin: https://localhost.example\r\nContent-Length: " ++ std.fmt.comptimePrint("{d}", .{body.len}) ++ "\r\n\r\n" ++ body;
    const refused = "SSTP/1.4 420 Refuse\r\n\r\n";
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const raw = try exchange(io, arena.allocator(), port, post);
    try testing.expect(std.mem.startsWith(u8, raw, "HTTP/1.1 200 OK\r\n"));
    try testing.expect(std.mem.endsWith(u8, raw, "\r\n\r\n" ++ refused));
    const client = try Stream.connect(io, port);
    defer client.close(io);
    var reader: Reader = .{};
    defer reader.deinit(testing.allocator);
    try writeAll(io, client, post[0 .. post.len - 1]);
    try writeAll(io, client, "\n" ++ post);
    for (0..2) |_| {
        const frame = try reader.next(io, client, testing.allocator, .http_response);
        try testing.expectEqualStrings(refused, frame.body());
    }
    try writeAll(io, client, Fixture.post ++ "Content-Length: 0\r\nContent-Length: 1\r\n\r\n");
    const bad = try reader.next(io, client, testing.allocator, .http_response);
    try testing.expect(std.mem.startsWith(u8, bad.bytes, "HTTP/1.1 400 "));
    try server.await(io);
    try testing.expectEqual(@as(usize, 3), fixture.calls.load(.monotonic));
}

test "loopback: native and HTTP preserve the router's direct-only SAORI refusal" {
    const io = testing.io;
    var listener = try Stream.listen(io, 0);
    defer listener.close(io);
    const port = try listener.port();
    var fixture: Fixture = .{};
    var server = try io.concurrent(serveOn, .{ io, testing.allocator, &listener, 2, fixture.handler(), null });
    defer server.cancel(io) catch {};
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const request = Fixture.saori ++ "\r\n";
    const post = Fixture.post ++ "Content-Length: " ++ std.fmt.comptimePrint("{d}", .{request.len}) ++ "\r\n\r\n" ++ request;
    const native = try exchange(io, arena.allocator(), port, request);
    const refusal = try wire.parse(arena.allocator(), native);
    try testing.expectEqual(.saori, refusal.protocol);
    try testing.expectEqual(400, refusal.status.?);
    try testing.expectEqualStrings("direct sstp only", refusal.get("ErrorDescription").?);
    const http = try exchange(io, arena.allocator(), port, post);
    try testing.expectEqualStrings("HTTP/1.1 200 OK", firstLine(http));
    const split = mem.find(u8, http, "\r\n\r\n").?;
    try testing.expectEqualStrings(native, http[split + 4 ..]);
    try server.await(io);
    try testing.expectEqual(@as(usize, 2), fixture.calls.load(.monotonic));
    try testing.expectError(error.BadRequest, validateRequest("SAORI/1.0 200 SSTP/1.4\r\n\r\n"));
}

test "loopback: expired reads time out and an HTTP interim response is not the SSTP result" {
    const io = testing.io;
    const listener = try Stream.listen(io, 0);
    defer listener.close(io);
    const client = try Stream.connect(io, try listener.port());
    defer client.close(io);
    const peer = try listener.accept(io);
    defer peer.close(io);
    var byte: [1]u8 = undefined;
    try testing.expectError(error.Timeout, client.read(io, &byte, Deadline.now(io, .awake)));
    const final = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\nContent-Length: 23\r\n\r\nSSTP/1.4 420 Refuse\r\n\r\n";
    try writeAll(io, peer, "HTTP/1.1 100 Continue\r\n\r\n" ++ final);
    var reader: Reader = .{};
    defer reader.deinit(testing.allocator);
    const frame = try reader.next(io, client, testing.allocator, .http_response);
    try testing.expectEqualStrings(final, frame.bytes);
}

test "an idle keep-alive expires before IPC completes, but queued responses still have time to arrive" {
    const start = Deadline.now(testing.io, .awake);
    const one_call: Io.Clock.Duration = .{ .clock = .awake, .raw = .fromSeconds(ghost_request_s) };
    const first_end = start.addDuration(one_call);
    const queued_end = first_end.addDuration(one_call);
    try testing.expect(Kind.request.readDeadline(start).compare(.lt, first_end));
    try testing.expect(Kind.http_response.readDeadline(start).compare(.gt, queued_end));
    try testing.expect(Kind.native_response.readDeadline(start).compare(.gt, queued_end));
}

test "HTTP: a peer waiting for 100 Continue receives the final reply after the body" {
    const io = testing.io;
    var listener = try Stream.listen(io, 0);
    defer listener.close(io);
    var fixture: Fixture = .{};
    var server = try io.concurrent(serveOn, .{ io, testing.allocator, &listener, 1, fixture.handler(), null });
    defer server.cancel(io) catch {};
    const stream = try Stream.connect(io, try listener.port());
    defer stream.close(io);
    const body = Fixture.saori ++ "\r\n";
    try writeAll(io, stream, Fixture.post ++ "Expect: 100-Continue\r\nConnection: close\r\nContent-Length: " ++
        std.fmt.comptimePrint("{d}", .{body.len}) ++ "\r\n\r\n");
    const interim = "HTTP/1.1 100 Continue\r\n\r\n";
    var received: [interim.len]u8 = undefined;
    const deadline = Deadline.fromNow(io, timeout);
    var n: usize = 0;
    while (n < received.len) {
        const count = try stream.read(io, received[n..], deadline);
        if (count == 0) return error.EndOfStream;
        n += count;
    }
    try testing.expectEqualStrings(interim, &received);
    try writeAll(io, stream, body);
    var reader: Reader = .{};
    defer reader.deinit(testing.allocator);
    const response = try reader.next(io, stream, testing.allocator, .http_response);
    try testing.expect(!response.head.keep);
    try testing.expect(mem.startsWith(u8, response.body(), "SAORI/1.0 400 "));
    try server.await(io);
    try testing.expectEqual(1, fixture.calls.load(.monotonic));
}

test "loopback: an outstanding callback does not stall another client" {
    const io = testing.io;
    const Gate = struct {
        started: Io.Event = .unset,
        released: Io.Event = .unset,

        fn handle(raw: *anyopaque, _: Allocator, bytes: Bytes) !Bytes {
            const g: *@This() = @ptrCast(@alignCast(raw));
            if (mem.eql(u8, bytes, Fixture.request)) {
                g.started.set(io);
                try g.released.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(1) } });
            } else g.released.set(io);
            return Fixture.response;
        }
    };
    var gate: Gate = .{};
    var listener = try Stream.listen(io, 0);
    defer listener.close(io);
    const port = try listener.port();
    var server = try io.concurrent(serveOn, .{ io, testing.allocator, &listener, 2, .{ .context = &gate, .handle = Gate.handle }, null });
    defer server.cancel(io) catch {};
    const first = try Stream.connect(io, port);
    defer first.close(io);
    try writeAll(io, first, Fixture.request);
    try gate.started.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(1) } });
    const second = try exchange(io, testing.allocator, port, "SEND SSTP/1.4\r\nCharset: UTF-8\r\nScript: hello\r\n\r\n");
    defer testing.allocator.free(second);
    try testing.expectEqualStrings(Fixture.response, second);
    var reader: Reader = .{};
    defer reader.deinit(testing.allocator);
    try testing.expectEqualStrings(Fixture.response, (try reader.next(io, first, testing.allocator, .native_response)).bytes);
    try server.await(io);
}

test "loopback: a legal full-sized SEND can expand in a persistent response header" {
    const io = testing.io;
    const Reply = struct {
        fn handle(_: *anyopaque, a: Allocator, bytes: Bytes) !Bytes {
            const request = try wire.parse(a, bytes);
            return std.fmt.allocPrint(a, "SSTP/1.4 200 OK\r\nCharset: UTF-8\r\nConnection: keep-alive\r\nKeep-Alive: timeout=5\r\nScript: {s}\r\n\r\n", .{request.get("Script").?});
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var listener = try Stream.listen(io, 0);
    defer listener.close(io);
    var server = try io.concurrent(serveOn, .{ io, testing.allocator, &listener, 1, .{ .context = &arena, .handle = Reply.handle }, null });
    defer server.cancel(io) catch {};
    const prefix = "SEND SSTP/1.4\r\nCharset: UTF-8\r\nSender: a\r\nConnection: keep-alive\r\nScript: ";
    const request = try a.alloc(u8, 1024 * 1024);
    @memcpy(request[0..prefix.len], prefix);
    @memset(request[prefix.len .. request.len - 4], 'a');
    @memcpy(request[request.len - 4 ..], "\r\n\r\n");
    const reply = try wire.parse(a, try exchange(io, a, try listener.port(), request));
    try testing.expect(mem.eql(u8, request[prefix.len .. request.len - 4], reply.get("Script").?));
    try server.await(io);
    const http = try Head.parse("HTTP/1.1 200 OK\r\nContent-Length: 16777216\r\n\r\n", .http_response);
    try testing.expectEqual(16777216, http.length.?);
}

test "HTTP: a large POST retains its origin and streams a reply beyond the header buffer" {
    const io = testing.io;
    const Echo = struct {
        fn handle(_: *anyopaque, a: Allocator, bytes: Bytes) !Bytes {
            const request = try wire.parse(a, bytes);
            return request.get("Script") orelse error.BadRequest;
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var listener = try Stream.listen(io, 0);
    defer listener.close(io);
    var server = try io.concurrent(serveOn, .{ io, testing.allocator, &listener, 1, .{ .context = &arena, .handle = Echo.handle }, null });
    defer server.cancel(io) catch {};
    const script: [16384]u8 = @splat('a');
    const body = "SEND SSTP/1.4\r\nScript: " ++ script ++ "\r\n\r\n";
    const post = Fixture.post ++ "Origin: http://localhost\r\nContent-Length: " ++ std.fmt.comptimePrint("{d}", .{body.len}) ++ "\r\n\r\n" ++ body;
    const reply = try exchange(io, a, try listener.port(), post);
    const header, const payload = mem.cut(u8, reply, "\r\n\r\n") orelse return error.BadRequest;
    try testing.expect(mem.find(u8, header, "Access-Control-Allow-Origin: http://localhost") != null);
    try testing.expectEqualStrings(&script, payload);
    try server.await(io);
}

test "loopback: only canonical local HTTP origins may forward explicit local SSTP" {
    const io = testing.io;
    const Web = struct {
        fn handle(_: *anyopaque, a: Allocator, bytes: Bytes) !Bytes {
            const request = try wire.parse(a, bytes);
            if (request.get("ID") != null) return error.UnexpectedOwner;
            return std.fmt.allocPrint(a, "{s} {s}", .{ request.get("SecurityOrigin").?, request.get("SecurityLevel").? });
        }
    };
    var listener = try Stream.listen(io, 0);
    defer listener.close(io);
    const port = try listener.port();
    const allowed = [_]Bytes{ "http://localhost:3000", "https://127.0.0.1", "http://[::1]:9000" };
    const denied = [_]Bytes{ "null", "https://localhost.example", "http://localhost@elsewhere", "http://localhost:65536", "http://localhost:1/other", "file://localhost" };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var server = try io.concurrent(serveOn, .{ io, testing.allocator, &listener, allowed.len + denied.len, .{ .context = &arena, .handle = Web.handle }, null });
    defer server.cancel(io) catch {};
    for (allowed ++ denied, 0..) |origin, i| {
        const body = "SEND SSTP/1.4\r\nSecurityLevel: local\r\nSecurityOrigin: http://localhost\r\nID: owned\r\nScript: hello\r\n\r\n";
        const post = try std.fmt.allocPrint(a, Fixture.post ++ "Origin: {s}\r\nContent-Length: {d}\r\n\r\n{s}", .{ origin, body.len, body });
        const response = try exchange(io, a, port, post);
        const expected = try std.fmt.allocPrint(a, "{s} {s}", .{ origin, if (i < allowed.len) "local" else "external" });
        try testing.expectEqualStrings(expected, (mem.cut(u8, response, "\r\n\r\n") orelse return error.BadRequest)[1]);
        if (i < allowed.len) {
            const header = try std.fmt.allocPrint(a, "\r\nAccess-Control-Allow-Origin: {s}\r\n", .{origin});
            try testing.expect(mem.find(u8, response, header) != null);
            try testing.expect(mem.find(u8, response, "\r\nVary: Origin\r\n") != null);
        } else try testing.expect(mem.find(u8, response, "Access-Control-Allow-Origin:") == null);
    }
    try server.await(io);
}

test "HTTP: missing origin or ambiguous, absent or lower SSTP levels stay external" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const local = "Origin: http://localhost\r\n";
    for ([_]struct { Bytes, Bytes }{
        .{ "", "SecurityLevel: local\r\n" },
        .{ local, "" },
        .{ local, "SecurityLevel: external\r\n" },
        .{ local, "SecurityLevel: local\r\nsecuritylevel: external\r\n" },
        .{ local, "SecurityLevel: local\r\nSecurityLevel: local\r\n" },
    }) |case| {
        const body = try std.fmt.allocPrint(a, "SEND SSTP/1.4\r\nSender: app\r\nSecurityOrigin: http://localhost\r\nID: owned\r\n{s}Script: hello\r\n\r\n", .{case[1]});
        const post = try std.fmt.allocPrint(a, Fixture.post ++ "{s}Content-Length: {d}\r\n\r\n{s}", .{ case[0], body.len, body });
        const n = post.len - body.len;
        const request = try wire.parse(a, try unwrap(a, .{ .head = try Head.parse(post[0..n], .request), .bytes = post, .header_size = n }));
        try testing.expectEqualStrings("external", request.get("SecurityLevel").?);
        try testing.expectEqualStrings(if (case[0].len == 0) "null" else "http://localhost", request.get("SecurityOrigin").?);
        try testing.expect(request.get("ID") == null);
    }
    try testing.expectError(error.BadRequest, Head.parse(Fixture.post ++ local ++ "Origin: https://remote.example\r\nContent-Length: 0\r\n\r\n", .request));
}

test "reject ambiguous lengths and transfer encodings, require byte lengths, honor HTTP 1.0 persistence" {
    const post = Fixture.post;
    try testing.expectError(error.LengthRequired, Head.parse(post ++ "\r\n", .request));
    try testing.expectError(error.BadRequest, Head.parse(post ++ "Content-Length: +1\r\n\r\n", .request));
    try testing.expectError(error.BadRequest, Head.parse(post ++ "Content-Length: 1_0\r\n\r\n", .request));
    try testing.expectError(error.BadRequest, Head.parse(post ++ "Content-Length: 1\r\nUnterminated\r\n\r\n", .request));
    try testing.expectError(error.BadRequest, Head.parse("HTTP/1.1 200 OK\r\nContent-Length: 1\r\nContent-Length: 1\r\n\r\n", .http_response));
    try testing.expectError(error.UnsupportedMedia, Head.parse(post ++ "Content-Encoding: gzip\r\nContent-Length: 1\r\n\r\n", .request));
    try testing.expectError(error.UnsupportedMedia, Head.parse(post ++ "Content-Type: text/plain\r\nContent-Length: 1\r\n\r\n", .request));
    try testing.expectError(error.ExpectationFailed, Head.parse(post ++ "Expect: other\r\nContent-Length: 1\r\n\r\n", .request));
    try testing.expectError(error.UnsupportedVersion, Head.parse("POST /api/sstp/v1 HTTP/2.0\r\n\r\n", .request));
    try testing.expectError(error.NotFound, Head.parse("GET /other HTTP/1.1\r\n\r\n", .request));
    try testing.expect(!(try Head.parse(post ++ "Connection: keep-alive, close\r\nContent-Length: 1\r\n\r\n", .request)).keep);
    try testing.expectError(error.BadRequest, Head.parse(post ++ "Transfer-Encoding: chunked\r\nContent-Length: 0\r\n\r\n", .request));
    try testing.expectError(error.TooLarge, Head.parse(post ++ "Content-Length: 9999999999\r\n\r\n", .request));
    const http10 = "POST /api/sstp/v1 HTTP/1.0\r\nContent-Type: text/plain\r\nContent-Length: 0\r\n";
    try testing.expect(!(try Head.parse(http10 ++ "\r\n", .request)).keep);
    try testing.expect((try Head.parse(http10 ++ "Connection: Keep-Alive\r\n\r\n", .request)).keep);
    try testing.expect(!(try Head.parse(post ++ "Connection: close\r\nContent-Length: 0\r\n\r\n", .request)).keep);
}
