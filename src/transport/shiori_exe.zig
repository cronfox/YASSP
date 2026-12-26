//! SSP's experimental SHIORI-EXE, as specified under 仕様 (not the proposals
//! in 問題点): https://emily.shillest.net/specwiki/?SSP/仕様妄想メモ/SHIORI-EXE
const std = @import("std");
const common = @import("common.zig");
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const Bytes = []const u8;

pub const State = struct {
    /// The caller removes trailing separators before encoding, except for `/`.
    /// A final encoded 0x5c can be part of a CP932 character, not a separator.
    pub fn load(_: *State, r: *Reader, w: *Writer, dir: Bytes) !void {
        const suffix: Bytes = if (std.fs.path.sep == '/' and std.mem.eql(u8, dir, "/"))
            "\r\n\r\n"
        else
            std.fs.path.sep_str ++ "\r\n\r\n";
        if (dir.len > common.max_payload - suffix.len) return error.FrameTooLarge;
        if (dir.len == 0 or std.mem.findAny(u8, dir, "\r\n\x00") != null) return error.InvalidDirectory;
        const n = try exchange(r, w, "load", dir, suffix);
        if (!try acknowledged(r, n)) return error.LoadFailed;
    }

    /// The client has already validated that input is one complete SHIORI record.
    pub fn request(_: *State, r: *Reader, w: *Writer, arena: std.mem.Allocator, input: Bytes) !Bytes {
        const n = try exchange(r, w, "request", input, "");
        const reply = try r.readAllocAll(arena, n);
        errdefer arena.free(reply);
        try common.validateResponse(reply);
        return reply;
    }

    pub fn unload(_: *State, r: *Reader, w: *Writer) !void {
        const n = try exchange(r, w, "unload", "", "\r\n");
        if (!try acknowledged(r, n)) return error.UnloadFailed;
    }
};

/// The byte count includes the body's empty line but not the function header.
/// Return the size of the echoed function's reply, leaving its body unread.
fn exchange(r: *Reader, w: *Writer, comptime verb: Bytes, data: Bytes, suffix: Bytes) !usize {
    if (data.len > common.max_payload - suffix.len) return error.FrameTooLarge;
    try w.print(verb ++ ":{d}\r\n{s}{s}", .{ data.len + suffix.len, data, suffix });
    try w.flush();

    for (verb ++ ":") |expected| {
        if (try r.takeByte() != expected) return error.InvalidShioriExeFrame;
    }
    const max_digits = comptime std.fmt.count("{d}", .{common.max_payload});
    var size: usize = 0;
    var digits: usize = 0;
    while (true) : (digits += 1) {
        const c = try r.takeByte();
        if (c == '\r') break;
        if (!std.ascii.isDigit(c)) return error.InvalidShioriExeFrame;
        if (digits == max_digits) return error.FrameTooLarge;
        size = size * 10 + (c - '0');
        if (size > common.max_payload) return error.FrameTooLarge;
    }
    if (size == 0 or try r.takeByte() != '\n') return error.InvalidShioriExeFrame;
    return size;
}

fn acknowledged(r: *Reader, size: usize) !bool {
    var body: [5]u8 = undefined;
    if (size != body.len) return error.InvalidShioriExeFrame;
    try r.readSliceAll(&body);
    if (!std.mem.eql(u8, body[1..], "\r\n\r\n")) return error.InvalidShioriExeFrame;
    return switch (body[0]) {
        '1' => true,
        '0' => false,
        else => error.InvalidShioriExeFrame,
    };
}

const testing = std.testing;

test "SHIORI-EXE SpecWiki load, request and unload share one byte-counted stream" {
    const sep = std.fs.path.sep_str;
    const dir = "D:" ++ sep ++ "hoge" ++ sep ++ "hoge2" ++ sep ++ "hoge3";
    const input = "GET SHIORI/3.0\r\nCharset: UTF-8\r\nSender: SSP\r\nSecurityLevel: local\r\n" ++
        "ID: OnSecondChange\r\nReference0: 4\r\nReference1: 0\r\nReference2: 0\r\n" ++
        "Reference3: 1\r\nReference4: 0\r\n\r\n";
    const output = "SHIORI/3.0 204 No Content\r\nCharset: UTF-8\r\n\r\n";
    var r: Reader = .fixed("load:5\r\n1\r\n\r\nrequest:45\r\n" ++ output ++ "unload:5\r\n1\r\n\r\n");
    var buf: [256]u8 = undefined;
    var w: Writer = .fixed(&buf);
    var state: State = .{};
    try state.load(&r, &w, dir);
    const reply = try state.request(&r, &w, testing.allocator, input);
    defer testing.allocator.free(reply);
    try testing.expectEqualStrings(output, reply);
    try state.unload(&r, &w);
    try testing.expectEqualStrings("load:24\r\n" ++ dir ++ sep ++ "\r\n\r\n" ++
        "request:164\r\n" ++ input ++ "unload:2\r\n\r\n", w.buffered());
}

test "SHIORI-EXE appends a separator after CP932 ソ and preserves non-UTF-8 data" {
    var r: Reader = .fixed("load:5\r\n1\r\n\r\nrequest:32\r\nSHIORI/3.0 200 OK\r\nValue: \x82\xa2\r\n\r\n");
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    var state: State = .{};
    try state.load(&r, &w, "\x83\x5c");
    const input = "NOTIFY SHIORI/3.0\r\nID: OnTest\r\nReference0: \x82\xa0\r\n\r\n";
    const reply = try state.request(&r, &w, testing.allocator, input);
    defer testing.allocator.free(reply);
    try testing.expectEqualStrings("SHIORI/3.0 200 OK\r\nValue: \x82\xa2\r\n\r\n", reply);
    try testing.expectEqualStrings("load:7\r\n\x83\x5c" ++ std.fs.path.sep_str ++ "\r\n\r\nrequest:49\r\n" ++ input, w.buffered());
}

test "SHIORI-EXE sends the filesystem root with exactly one separator" {
    var r: Reader = .fixed("load:5\r\n1\r\n\r\n");
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    var state: State = .{};
    if (std.fs.path.sep == '/') {
        try state.load(&r, &w, "/");
        try testing.expectEqualStrings("load:5\r\n/\r\n\r\n", w.buffered());
    } else {
        try state.load(&r, &w, "D:");
        try testing.expectEqualStrings("load:7\r\nD:\\\r\n\r\n", w.buffered());
    }
}

test "SHIORI-EXE rejects line breaks in directory names before writing" {
    var r: Reader = .fixed("load:5\r\n1\r\n\r\n");
    var buf: [64]u8 = undefined;
    var w: Writer = .fixed(&buf);
    var state: State = .{};
    try testing.expectError(error.InvalidDirectory, state.load(&r, &w, "ghost\r\n\r\nextra"));
    try testing.expectEqualStrings("", w.buffered());
}

test "SHIORI-EXE rejects mismatched and malformed acknowledgements, reports negative results" {
    var r: Reader = .fixed("load:5\r\n0\r\n\r\nunload:5\r\n0\r\n\r\nload:5\r\n1xxx\nload:5\r\n1\r\n\r\n");
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    var state: State = .{};
    try testing.expectError(error.LoadFailed, state.load(&r, &w, "."));
    try testing.expectError(error.UnloadFailed, state.unload(&r, &w));
    try testing.expectError(error.InvalidShioriExeFrame, state.load(&r, &w, "."));
    try testing.expectError(error.InvalidShioriExeFrame, state.unload(&r, &w));
}

test "SHIORI-EXE rejects bad counts before allocation and never reads beyond the declared body" {
    const input = "GET SHIORI/3.0\r\nID: OnTest\r\n\r\n";
    const cases = [_]struct { []const u8, anyerror }{
        .{ "request:16777217\r\n", error.FrameTooLarge },
        .{ "request:999999999999999999999\r\n", error.FrameTooLarge },
        .{ "request:+29\r\n", error.InvalidShioriExeFrame },
        .{ "request:2_9\r\n", error.InvalidShioriExeFrame },
        .{ "request:\r\n", error.InvalidShioriExeFrame },
        .{ "request:29\n", error.InvalidShioriExeFrame },
        .{ "request:29\r\nSHIORI/3.0", error.EndOfStream },
        .{ "request:28\r\nSHIORI/3.0 204 No Content\r\n\r\n", error.InvalidShioriResponse },
        .{ "request:30\r\nSHIORI/3.0 204 No Content\r\n\r\nX", error.InvalidShioriResponse },
    };
    for (cases) |case| {
        var r: Reader = .fixed(case[0]);
        var buf: [64]u8 = undefined;
        var w: Writer = .fixed(&buf);
        var state: State = .{};
        try testing.expectError(case[1], state.request(&r, &w, testing.allocator, input));
    }
}
