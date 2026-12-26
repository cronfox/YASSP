const std = @import("std");
const wire = @import("shiori_wire");
const Io = std.Io;
const mem = std.mem;
const Bytes = []const u8;
const testing = std.testing;

pub const max_payload: usize = 16 * 1024 * 1024;

pub fn validateRequest(input: Bytes) !void {
    if (input.len > max_payload) return error.FrameTooLarge;
    if (!validRecord(input, true)) return error.InvalidShioriRequest;
}

pub fn validateResponse(input: Bytes) !void {
    if (input.len > max_payload) return error.FrameTooLarge;
    if (!validRecord(input, false)) return error.InvalidShioriResponse;
}

fn validRecord(input: Bytes, comptime request: bool) bool {
    var pos: usize = 0;
    while (mem.findScalarPos(u8, input, pos, '\n')) |end| {
        if (end == pos or input[end - 1] != '\r') return false;
        const line = input[pos .. end - 1];
        if (line.len == 0) return pos != 0 and end + 1 == input.len;
        if (!validLine(line, pos == 0, request)) return false;
        pos = end + 1;
    }
    return false;
}

fn validLine(line: Bytes, first: bool, comptime request: bool) bool {
    if (mem.findAny(u8, line, "\r\x00") != null) return false;
    if (first) {
        const prefix = "SHIORI/";
        if (request) {
            const split = mem.findScalarLast(u8, line, ' ') orelse return false;
            const protocol = line[split + 1 ..];
            if (!mem.startsWith(u8, protocol, prefix)) return false;
            return wire.classify(protocol[prefix.len..], line[0..split]) != null;
        }
        if (!mem.startsWith(u8, line, prefix)) return false;
        const split = mem.findScalarPos(u8, line, prefix.len, ' ') orelse return false;
        if (!wire.supported(line[prefix.len..split])) return false;
        const status = line[split + 1 ..];
        return status.len >= 5 and status[0] >= '1' and status[0] <= '5' and
            std.ascii.isDigit(status[1]) and std.ascii.isDigit(status[2]) and status[3] == ' ';
    }
    const colon = mem.findScalar(u8, line, ':') orelse return false;
    for (line[0..colon]) |c| if (c <= ' ' or c == 0x7f) return false;
    return colon != 0;
}

/// The buffer must fit the line including any CR, excluding LF.
pub fn readLine(r: *Io.Reader, buf: []u8) !Bytes {
    var out = Io.Writer.fixed(buf);
    _ = r.streamDelimiter(&out, '\n') catch |err| switch (err) {
        error.WriteFailed => return error.StreamTooLong,
        else => return err,
    };
    r.toss(1);
    return stripCr(out.buffered());
}

fn stripCr(line: Bytes) Bytes {
    return if (mem.endsWith(u8, line, "\r")) line[0 .. line.len - 1] else line;
}

/// Read exactly one line-framed response. A record may span arbitrarily
/// many pipe reads; its *normalized* size, not the reader buffer, is the cap.
pub fn readMessage(r: *Io.Reader, arena: mem.Allocator) !Bytes {
    return readMessageLimit(r, arena, max_payload);
}

fn readMessageLimit(r: *Io.Reader, arena: mem.Allocator, limit: usize) !Bytes {
    var out: Io.Writer.Allocating = .init(arena);
    defer out.deinit();
    while (true) {
        const start = out.writer.end;
        const remaining = limit - start;
        if (remaining < 2) return error.FrameTooLarge;
        _ = r.streamDelimiterLimit(&out.writer, '\n', .limited(remaining)) catch |err| switch (err) {
            error.StreamTooLong => return error.FrameTooLarge,
            error.WriteFailed => return error.OutOfMemory,
            error.ReadFailed => return err,
        };
        if (r.seek == r.end) return error.EndOfStream;
        r.toss(1);
        const line = stripCr(out.written()[start..]);
        if (line.len > remaining - 2) return error.FrameTooLarge;
        const blank = line.len == 0;
        if (blank and start == 0) return error.InvalidShioriResponse;
        if (!blank and !validLine(line, start == 0, false)) return error.InvalidShioriResponse;
        out.shrinkRetainingCapacity(start + line.len);
        out.writer.writeAll("\r\n") catch return error.OutOfMemory;
        if (blank) return out.toOwnedSlice();
    }
}

test "one complete request only; opaque header values survive" {
    const valid = "GET SHIORI/3.0\r\nReference0: \x82\xa0\x01\x02\r\n\r\n";
    try validateRequest(valid);
    try validateRequest("NOTIFY SHIORI/3.0\r\n\r\n");
    for ([_]Bytes{
        valid ++ valid,
        valid ++ "\r\n",
        valid[0 .. valid.len - 2],
        "GET SHIORI/3.0\r\nID: one\nID: two\r\n\r\n",
        "GET SHIORI/3.0\r\nID: one\r*U:\r\n\r\n",
        "GET SHIORI/3.0\r\nID: one\x00two\r\n\r\n",
        "GET SHIORI/3.0\r\n*U\r\n\r\n",
        "GET SHIORI/3.0\r\n: blank name\r\n\r\n",
        "LOAD SHIORI/3.0\r\n\r\n",
        "GET SHIORI/9.0\r\n\r\n",
    }) |bad| try testing.expectError(error.InvalidShioriRequest, validateRequest(bad));
}

test "accept version-specific legacy requests without accepting malformed or concatenated frames" {
    const event = "Get Sentence SHIORI/2.2\r\nEvent: OnTest\r\nReference0: \x90\xe1\r\n\r\n";
    try validateRequest(event);
    try validateRequest("GET Version SHIORI/2.0\r\n\r\n");
    try validateRequest("TEACH SHIORI/2.4\r\nWord: \x90\xe1\r\n\r\n");
    try validateRequest("NOTIFY OtherGhostName SHIORI/2.3b\r\nGhostEx: A\x010\x011\r\nGhostEx: B\x012\x013\r\n\r\n");
    for ([_]Bytes{
        event ++ "GET SHIORI/3.0\r\n\r\n",
        "GET Sentence SHIORI/3.0\r\n\r\n",
        "GET SHIORI/2.2\r\n\r\n",
        "GET  Sentence SHIORI/2.2\r\n\r\n",
        "TEACH SHIORI/2.4 extra\r\n\r\n",
        "GET Word SHIORI/2.\r\n\r\n",
        "TEACH SHIORI/2.3c\r\n\r\n",
        "TEACH SHIORI/2.4\r\nWord: X\n*U:\r\n\r\n",
    }) |bad| try testing.expectError(error.InvalidShioriRequest, validateRequest(bad));
}

test "legacy response versions and raw Sentence bytes survive both codecs' framing" {
    const sentence = "SHIORI/2.2 200 OK\r\nSentence: \\0\x90\xe1\\e\r\n\r\n";
    const advice = "SHIORI/2.4 312 Advice\r\nSentence: \\0X\\e\r\n\r\n";
    try validateResponse(sentence);
    try validateResponse(advice);
    var r = Io.Reader.fixed("SHIORI/2.2 200 OK\nSentence: \\0\x90\xe1\\e\n\n" ++ advice);
    const first = try readMessage(&r, testing.allocator);
    defer testing.allocator.free(first);
    try testing.expectEqualStrings(sentence, first);
    const next = try readMessage(&r, testing.allocator);
    defer testing.allocator.free(next);
    try testing.expectEqualStrings(advice, next);
    for ([_]Bytes{
        sentence ++ advice,
        "SHIORI/2.3b 31x Advice\r\n\r\n",
        "SHIORI/2.4  200 OK\r\n\r\n",
        "SHIORI/2.3c 200 OK\r\n\r\n",
        "SHIORI/3.1 200 OK\r\n\r\n",
    }) |bad| try testing.expectError(error.InvalidShioriResponse, validateResponse(bad));
}

test "length-framed reply cannot hide extra messages or partial headers" {
    const reply = "SHIORI/3.0 204 No Content\r\n\r\n";
    try validateResponse(reply);
    for ([_]Bytes{
        reply ++ reply,
        "SHIORI/3.0 200 OK\r\nValue: X\r\n",
        "SHIORI/3.0 2xx Bad\r\n\r\n",
        "SHIORI/3.0 200 OK\r\nValue: X\nExtra: X\r\n\r\n",
        "GET SHIORI/3.0\r\n\r\n",
    }) |bad| try testing.expectError(error.InvalidShioriResponse, validateResponse(bad));
}

test "line reader bounds the echo and leaves the following record intact" {
    var input = Io.Reader.fixed("abc\r\ndef\nabcde\n");
    var buf: [4]u8 = undefined;
    try testing.expectEqualStrings("abc", try readLine(&input, &buf));
    try testing.expectEqualStrings("def", try readLine(&input, &buf));
    try testing.expectError(error.StreamTooLong, readLine(&input, &buf));
}

test "normalize only line endings and retain the next buffered response" {
    const next = "SHIORI/3.0 204 No Content\r\n\r\n";
    var input = Io.Reader.fixed("SHIORI/3.0 200 OK\nValue:  \x82\xa0\x01 \r\nValue:\n\n" ++ next);
    const first = try readMessage(&input, testing.allocator);
    defer testing.allocator.free(first);
    try testing.expectEqualStrings("SHIORI/3.0 200 OK\r\nValue:  \x82\xa0\x01 \r\nValue:\r\n\r\n", first);
    const second = try readMessage(&input, testing.allocator);
    defer testing.allocator.free(second);
    try testing.expectEqualStrings(next, second);
}

test "reject truncated, malformed and oversized responses including normalized CR bytes" {
    const prefix = "SHIORI/3.0 200 OK\n";
    var truncated = Io.Reader.fixed(prefix ++ "Value: incomplete");
    try testing.expectError(error.EndOfStream, readMessage(&truncated, testing.allocator));
    var malformed = Io.Reader.fixed(prefix ++ "Value: X\rY\n\n");
    try testing.expectError(error.InvalidShioriResponse, readMessage(&malformed, testing.allocator));
    var oversized = Io.Reader.fixed(prefix ++ "\n");
    try testing.expectError(error.FrameTooLarge, readMessageLimit(&oversized, testing.allocator, prefix.len + 2));
    var exact = Io.Reader.fixed(prefix ++ "\n");
    const reply = try readMessageLimit(&exact, testing.allocator, prefix.len + 3);
    defer testing.allocator.free(reply);
    try testing.expectEqualStrings("SHIORI/3.0 200 OK\r\n\r\n", reply);
}
