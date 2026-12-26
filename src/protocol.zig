const std = @import("std");
const wire = @import("shiori_wire");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const mem = std.mem;

pub const Protocol = enum { shiori, sstp, saori, plugin, headline };

pub const Header = struct {
    name: Bytes,
    value: Bytes,

    fn split(line: Bytes) ?Header {
        const colon = mem.findScalar(u8, line, ':') orelse return null;
        var value = line[colon + 1 ..];
        // Only the separator belongs to the wire syntax, not subsequent spaces.
        if (value.len != 0 and (value[0] == ' ' or value[0] == '\t')) value = value[1..];
        return .{ .name = line[0..colon], .value = value };
    }
};

pub const Message = struct {
    protocol: Protocol,
    version: Bytes,
    method: ?Bytes = null,
    status: ?u16 = null,
    reason: Bytes = "",
    headers: []const Header = &.{},
    body: Bytes = "",

    /// First match; use headers directly for repeated fields such as Headline.
    pub fn get(self: Message, name: Bytes) ?Bytes {
        for (self.headers) |header| {
            if (std.ascii.eqlIgnoreCase(header.name, name)) return header.value;
        }
        return null;
    }
};

/// Parse exactly one complete message. Only the header array is allocated;
/// all text and body slices borrow input, with no character set conversion.
pub fn parse(arena: Allocator, input: Bytes) !Message {
    const frame = try scan(input, true);
    if (frame.consumed != input.len) return error.TrailingData;

    // Allocate once, only after validating the complete frame.
    const headers = try arena.alloc(Header, frame.header_count);
    var lines = mem.splitSequence(u8, frame.header_block, "\r\n");
    for (headers) |*header| header.* = Header.split(lines.next().?).?;
    var message = frame.message;
    message.headers = headers;
    return message;
}

/// Number of bytes in the first frame, or null if more bytes are needed.
/// A legacy SSTP response without Content-Length can have optional extra
/// data. Wait for its NUL terminator or call parse on the whole buffer at EOF.
pub fn prefixLength(input: Bytes) !?usize {
    const frame = scan(input, false) catch |err| switch (err) {
        error.IncompleteMessage => return null,
        else => return err,
    };
    return frame.consumed;
}

const Frame = struct {
    message: Message,
    header_block: Bytes,
    header_count: usize,
    consumed: usize,
};

fn takeLine(input: Bytes, pos: *usize, comptime invalid: anyerror) !Bytes {
    const end = mem.findAnyPos(u8, input, pos.*, "\r\n\x00") orelse return error.IncompleteMessage;
    if (input[end] != '\r') return invalid;
    if (end + 1 == input.len) return error.IncompleteMessage;
    if (input[end + 1] != '\n') return invalid;
    const line = input[pos.*..end];
    pos.* = end + 2;
    return line;
}

fn scan(input: Bytes, eof: bool) !Frame {
    var pos: usize = 0;
    var message = try startLine(try takeLine(input, &pos, error.InvalidStartLine));
    const header_start = pos;
    var count: usize = 0;
    var length: ?usize = null;
    var connection: ?Bytes = null;
    while (true) {
        const line = try takeLine(input, &pos, error.InvalidHeader);
        if (line.len == 0) break;
        const header = Header.split(line) orelse return error.InvalidHeader;
        if (header.name.len == 0) return error.InvalidHeader;
        for (header.name) |c| {
            if (c <= ' ' or c == 0x7f) return error.InvalidHeader;
        }
        count += 1;
        if (message.protocol != .sstp) continue;
        if (std.ascii.eqlIgnoreCase(header.name, "Content-Length")) {
            const value = mem.trim(u8, header.value, " \t");
            if (length != null or !decimal(value)) return error.InvalidContentLength;
            length = std.fmt.parseUnsigned(usize, value, 10) catch return error.InvalidContentLength;
        } else if (std.ascii.eqlIgnoreCase(header.name, "Connection")) {
            if (connection != null) return error.InvalidHeader;
            connection = mem.trim(u8, header.value, " \t");
        }
    }

    const header_block = input[header_start .. pos - 2];
    if (message.protocol == .sstp and message.status != null) {
        if (length) |n| {
            if (n > std.math.maxInt(usize) - pos) return error.InvalidContentLength;
            if (n > input.len - pos) return error.IncompleteMessage;
            message.body = input[pos..][0..n];
            pos += n;
        } else if (!std.ascii.eqlIgnoreCase(connection orelse "", "keep-alive")) {
            const nul = mem.findScalarPos(u8, input, pos, 0);
            if (nul == null and !eof) return error.IncompleteMessage;
            const end = nul orelse input.len;
            if (end != pos) {
                const data = input[pos..end];
                if (!mem.endsWith(u8, data, "\r\n\r\n")) {
                    if (nul != null) return error.InvalidBody;
                    return error.IncompleteMessage;
                }
                message.body = data[0 .. data.len - 4];
            }
            pos = end + @as(usize, @intFromBool(nul != null));
        }
    } else if ((length orelse 0) != 0) {
        // The HTTP envelope can have a body, not the SSTP request within it.
        return error.InvalidContentLength;
    }
    return .{ .message = message, .header_block = header_block, .header_count = count, .consumed = pos };
}

fn decimal(value: Bytes) bool {
    if (value.len == 0) return false;
    for (value) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

fn startLine(line: Bytes) !Message {
    const first = mem.findScalar(u8, line, ' ') orelse return error.InvalidStartLine;
    if (first == 0) return error.InvalidStartLine;
    if (mem.findScalar(u8, line[0..first], '/') != null) {
        var message = try identify(line[0..first]);
        const status = line[first + 1 ..];
        if (status.len < 5 or status[3] != ' ' or !decimal(status[0..3]) or
            status[0] < '1' or status[0] > '5') return error.InvalidStartLine;
        message.status = try std.fmt.parseUnsigned(u16, status[0..3], 10);
        message.reason = status[4..];
        return message;
    }

    const last = mem.findScalarLast(u8, line, ' ').?;
    const method = line[0..last];
    for (line[0..first]) |c| {
        if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return error.InvalidStartLine;
    }
    var message = try identify(line[last + 1 ..]);
    // Keep single-token extensions available to dispatchers. When there is a
    // noun, require a known command for this dialect, not arbitrary whitespace.
    if (first != last) {
        const known = switch (message.protocol) {
            .shiori => wire.classify(message.version, method) != null,
            else => std.ascii.eqlIgnoreCase(method, "GET Version") or
                std.ascii.eqlIgnoreCase(method, "GET Headline"),
        };
        if (!known) return error.InvalidStartLine;
    }
    message.method = method;
    return message;
}

fn identify(token: Bytes) !Message {
    const slash = mem.findScalar(u8, token, '/') orelse return error.InvalidStartLine;
    const name = token[0..slash];
    const version = token[slash + 1 ..];
    const protocol: Protocol = if (mem.eql(u8, name, "SHIORI"))
        .shiori
    else if (mem.eql(u8, name, "SSTP"))
        .sstp
    else if (mem.eql(u8, name, "SAORI"))
        .saori
    else if (mem.eql(u8, name, "PLUGIN"))
        .plugin
    else if (mem.eql(u8, name, "HEADLINE"))
        .headline
    else
        return error.UnknownProtocol;

    const supported = switch (protocol) {
        .sstp => mem.startsWith(u8, version, "1.") and decimal(version[2..]),
        .shiori => wire.supported(version),
        .saori => mem.eql(u8, version, "1.0"),
        .plugin, .headline => mem.eql(u8, version, "2.0"),
    };
    if (!supported) return error.UnsupportedVersion;
    return .{ .protocol = protocol, .version = version };
}

const testing = std.testing;

test "preserve duplicate headers, original spelling and opaque values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const response = try parse(arena.allocator(), "HEADLINE/2.0 200 OK\r\n" ++
        "Headline: \x82\xa0\x01https://example.org/\r\nheadline:  second  \r\nHeadline:\r\n\r\n");
    try testing.expectEqual(.headline, response.protocol);
    try testing.expectEqual(@as(?u16, 200), response.status);
    try testing.expect(response.method == null);
    try testing.expectEqualStrings("OK", response.reason);
    try testing.expectEqualStrings("\x82\xa0\x01https://example.org/", response.get("HEADLINE").?);
    try testing.expectEqualStrings("headline", response.headers[1].name);
    try testing.expectEqualStrings(" second  ", response.headers[1].value);
    try testing.expectEqualStrings("", response.headers[2].value);
    try testing.expect(response.get("Value") == null);
}

test "request method includes Version or Headline, empty arguments remain present" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const version = try parse(a, "GET Version SAORI/1.0\r\n\r\n");
    try testing.expectEqual(.saori, version.protocol);
    try testing.expectEqualStrings("GET Version", version.method.?);
    try testing.expectEqualStrings("1.0", version.version);
    try testing.expect(version.status == null);
    const call = try parse(a, "EXECUTE SAORI/1.0\r\nArgument0: \r\nArgument1: a:b\r\n\r\n");
    try testing.expectEqualStrings("", call.get("Argument0").?);
    try testing.expectEqualStrings("a:b", call.get("Argument1").?);
    const headline = try parse(a, "GET Headline HEADLINE/2.0\r\nPath: C:\\x\r\n\r\n");
    try testing.expectEqualStrings("GET Headline", headline.method.?);
    const plugin = try parse(a, "NOTIFY PLUGIN/2.0\r\nID: OnMenuExec\r\n\r\n");
    try testing.expectEqual(.plugin, plugin.protocol);
    try testing.expectEqualStrings("OnMenuExec", plugin.get("ID").?);
    const shiori = try parse(a, "SHIORI/3.0 311 Not Enough\r\n\r\n");
    try testing.expectEqual(.shiori, shiori.protocol);
    try testing.expectEqualStrings("Not Enough", shiori.reason);
}

test "stream request ends at exact blank line; complete parser rejects a second message" {
    const request = "SEND SSTP/1.0\r\nScript: \\0hello\\e\r\n\r\n";
    const next = "EXECUTE SSTP/1.4\r\nCommand: GetVersion\r\n\r\n";
    for (0..request.len) |n| try testing.expect(try prefixLength(request[0..n]) == null);
    try testing.expectEqual(request.len, (try prefixLength(request ++ next)).?);
    try testing.expectError(error.TrailingData, parse(testing.allocator, request ++ next));
    try testing.expectError(error.TrailingData, parse(testing.allocator, request ++ "\x00"));
    try testing.expectError(error.IncompleteMessage, parse(testing.allocator, request[0 .. request.len - 1]));
}

test "length counts bytes even across CRLF and NUL; trailing data is not body" {
    const head = "SSTP/1.4 200 OK\r\nCharset: UTF-8\r\nConnection: Keep-Alive\r\ncontent-LENGTH: 8\r\n\r\n";
    const body = "猫\r\n\r\n\x00";
    const next = "SSTP/1.4 204 No Content\r\nConnection: keep-alive\r\n\r\n";
    const raw = head ++ body;
    for (head.len..raw.len) |n| try testing.expect(try prefixLength(raw[0..n]) == null);
    try testing.expectError(error.IncompleteMessage, parse(testing.allocator, raw[0 .. raw.len - 1]));
    try testing.expectEqual(raw.len, (try prefixLength(raw ++ next)).?);
    try testing.expectEqual(next.len, (try prefixLength(next ++ raw)).?);
    try testing.expectError(error.TrailingData, parse(testing.allocator, raw ++ "\r\n\r\n"));
    try testing.expectError(error.TrailingData, parse(testing.allocator, next ++ "abc"));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const parsed = try parse(arena.allocator(), raw);
    try testing.expectEqual(.sstp, parsed.protocol);
    try testing.expectEqualStrings("1.4", parsed.version);
    try testing.expectEqualStrings(body, parsed.body);
}

test "legacy SSTP responses wait for EOF or NUL, excluding the final blank line" {
    const head = "SSTP/1.1 200 OK\r\n\r\n";
    const data = "first\r\nsecond";
    const raw = head ++ data ++ "\r\n\r\n";
    try testing.expect(try prefixLength(head) == null);
    try testing.expect(try prefixLength(raw) == null);
    try testing.expectEqual(raw.len + 1, (try prefixLength(raw ++ "\x00other")).?);
    try testing.expectEqualStrings("", (try parse(testing.allocator, head)).body);
    try testing.expectEqualStrings("", (try parse(testing.allocator, head ++ "\x00")).body);
    try testing.expectEqualStrings(data, (try parse(testing.allocator, raw)).body);
    try testing.expectEqualStrings(data, (try parse(testing.allocator, raw ++ "\x00")).body);
    try testing.expectError(error.IncompleteMessage, parse(testing.allocator, head ++ data ++ "\r\n"));
    try testing.expectError(error.TrailingData, parse(testing.allocator, raw ++ "\x00other"));
}

test "SHIORI legacy request verbs and versions retain wire spelling" {
    const cases = [_]struct { method: Bytes, version: Bytes }{
        .{ .method = "GET Version", .version = "2.0" },
        .{ .method = "NOTIFY OwnerGhostName", .version = "2.0" },
        .{ .method = "GET Word", .version = "2.0" },
        .{ .method = "GET Status", .version = "2.0" },
        .{ .method = "COMMUNICATE Sentence", .version = "2.1" },
        .{ .method = "Get Sentence", .version = "2.2" },
        .{ .method = "NOTIFY OtherGhostName", .version = "2.3" },
        .{ .method = "GET Sentence", .version = "2.3b" },
        .{ .method = "TEACH", .version = "2.4" },
        .{ .method = "GET String", .version = "2.5" },
        .{ .method = "GET Version", .version = "2.6" },
        .{ .method = "NOTIFY", .version = "2.6" },
        .{ .method = "X-Extension", .version = "2.007" },
    };
    for (cases) |case| {
        var buf: [80]u8 = undefined;
        const raw = try std.fmt.bufPrint(&buf, "{s} SHIORI/{s}\r\n\r\n", .{ case.method, case.version });
        const message = try parse(testing.allocator, raw);
        try testing.expectEqual(.shiori, message.protocol);
        try testing.expectEqualStrings(case.method, message.method.?);
        try testing.expectEqualStrings(case.version, message.version);
        try testing.expect(message.status == null);
    }
}

test "SHIORI legacy frames keep repeats, control delimiters and non-UTF8 bytes" {
    const first = "NOTIFY OtherGhostName SHIORI/2.3b\r\n" ++
        "Ghost: なる\r\nGhostEx: なる\x010\x011\r\nGhostEx: まゆら\x010\x0110\r\n\r\n";
    const reply = "SHIORI/2.1 310 Communicate\r\nSentence: \\0\x82\xa0\\e\r\nTargetHWnd: 1024\r\n\r\n";
    const teach = "SHIORI/2.4 311 Not Enough\r\nSentence: 何？\r\n\r\n";
    const stream = first ++ reply ++ teach;
    try testing.expect(try prefixLength(first[0 .. first.len - 1]) == null);
    try testing.expectEqual(first.len, (try prefixLength(stream)).?);
    try testing.expectEqual(reply.len, (try prefixLength(stream[first.len..])).?);
    try testing.expectError(error.TrailingData, parse(testing.allocator, stream));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const notify = try parse(arena.allocator(), first);
    try testing.expectEqualStrings("なる", notify.get("Ghost").?);
    try testing.expectEqualStrings("なる\x010\x011", notify.headers[1].value);
    try testing.expectEqualStrings("まゆら\x010\x0110", notify.headers[2].value);
    const response = try parse(arena.allocator(), reply);
    try testing.expectEqual(@as(?u16, 310), response.status);
    try testing.expectEqualStrings("2.1", response.version);
    try testing.expectEqualStrings("\\0\x82\xa0\\e", response.get("Sentence").?);
    const prompt = try parse(arena.allocator(), teach);
    try testing.expectEqualStrings("Not Enough", prompt.reason);
    try testing.expectEqualStrings("何？", prompt.get("Sentence").?);
}

test "SHIORI legacy and modern multi-word verbs are not interchangeable" {
    for ([_]Bytes{
        "GET Sentence SHIORI/3.0",    "GET Version SHIORI/3.0",          "GET Headline SHIORI/2.6",
        "GET  Sentence SHIORI/2.2",   "GET Sentence  SHIORI/2.2",        "GET\tSentence SHIORI/2.2",
        "GET Status Word SHIORI/2.0", "NOTIFY Sentence SHIORI/2.3",      "GET Sentence SSTP/1.4",
        "GET String HEADLINE/2.0",    "COMMUNICATE Sentence PLUGIN/2.0", "GET Word SAORI/1.0",
    }) |start| {
        var buf: [64]u8 = undefined;
        const raw = try std.fmt.bufPrint(&buf, "{s}\r\n\r\n", .{start});
        try testing.expectError(error.InvalidStartLine, parse(testing.allocator, raw));
        try testing.expectError(error.InvalidStartLine, prefixLength(raw));
    }
}

test "reject unknown versions, malformed start lines and broken headers" {
    for ([_]Bytes{
        "GET SHIORI/1.1",      "SHIORI/2. 200 OK",    "GET SHIORI/2.+3",   "GET SHIORI/2.3B",
        "GET SHIORI/2.3bb",    "GET SHIORI/2.3.1",    "GET SHIORI/2.x",    "GET SHIORI/3.00",
        "GET SHIORI/3.999",    "SHIORI/3.999 200 OK", "GET SHIORI/4",      "SHIORI/4.0 200 OK",
        "HEADLINE/1.1 200 OK", "GET PLUGIN/1.0",      "EXECUTE SAORI/1.1", "SEND SSTP/2.0",
        "SSTP/1.x 200 OK",     "SEND SSTP/1.",        "SEND SSTP/1.4.1",
    }) |start| {
        var buf: [64]u8 = undefined;
        try testing.expectError(error.UnsupportedVersion, parse(testing.allocator, try std.fmt.bufPrint(&buf, "{s}\r\n\r\n", .{start})));
    }
    try testing.expectError(error.UnknownProtocol, parse(testing.allocator, "GET OTHER/3.0\r\n\r\n"));
    for ([_]Bytes{
        " SHIORI/3.0",        "SHIORI/3.0",         "GET  SHIORI/3.0",  "SHIORI/3.0 20 OK",
        "SHIORI/3.0 +20 Bad", "SHIORI/3.0 2000 OK", "SHIORI/3.0 200OK",
    }) |start| {
        var buf: [64]u8 = undefined;
        try testing.expectError(error.InvalidStartLine, parse(testing.allocator, try std.fmt.bufPrint(&buf, "{s}\r\n\r\n", .{start})));
    }
    inline for (.{ "No colon", ": x", "Bad Name: 1", " ID: hidden", "ID: a\x00b", "ID: a\rb", "ID: a\nb" }) |bad| {
        try testing.expectError(error.InvalidHeader, parse(testing.allocator, "GET SHIORI/3.0\r\n" ++ bad ++ "\r\n\r\n"));
    }
}

test "ambiguous or invalid length cannot change message boundary" {
    inline for (.{ "", "-1", "+1", "1_0", "1a", "18446744073709551616", "0\r\nContent-length: 0" }) |bad| {
        const raw = "SSTP/1.4 200 OK\r\nContent-Length: " ++ bad ++ "\r\n\r\n";
        try testing.expectError(error.InvalidContentLength, prefixLength(raw));
        try testing.expectError(error.InvalidContentLength, parse(testing.allocator, raw));
    }
    try testing.expectError(error.InvalidContentLength, prefixLength("SEND SSTP/1.1\r\nContent-Length: 1\r\n\r\na"));
    try testing.expectError(error.InvalidHeader, prefixLength("SSTP/1.4 200 OK\r\nConnection: close\r\nConnection: keep-alive\r\n\r\n"));
}
