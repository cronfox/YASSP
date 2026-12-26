const std = @import("std");
const common = @import("common.zig");
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const testing = std.testing;

/// SHIOLINK 1.3.0.0 readme.txt, 通信プロトコル and 流れ:
/// https://storage.googleapis.com/google-code-archive-downloads/v2/code.google.com/shiori-basic/SHIOLINK_1_3_0_0.nar
pub const State = struct {
    /// The subprocess client supplies Io for a fresh UUID v4 per request.
    /// Standalone streams without an entropy source use a per-stream serial.
    random: ?std.Io = null,
    serial: u64 = 0,

    /// The caller removes the trailing separator before encoding the path.
    pub fn load(_: *State, _: *Reader, w: *Writer, dir: []const u8) !void {
        if (dir.len > common.max_payload) return error.FrameTooLarge;
        if (dir.len == 0 or std.mem.findAny(u8, dir, "\r\n\x00") != null) return error.InvalidLoadDirectory;
        try w.print("*L:{s}\r\n", .{dir});
        try w.flush();
    }

    pub fn request(self: *State, r: *Reader, w: *Writer, arena: std.mem.Allocator, input: []const u8) ![]const u8 {
        var id: [16]u8 = undefined;
        if (self.random) |io| {
            io.random(&id);
        } else {
            self.serial +%= 1;
            @memset(id[0..8], 0);
            std.mem.writeInt(u64, id[8..16], self.serial, .big);
        }
        id[6] = (id[6] & 0x0f) | 0x40;
        id[8] = (id[8] & 0x3f) | 0x80;

        var sync: [3 + 36 + 2]u8 = undefined;
        const line = std.fmt.bufPrint(&sync, "*S:{X}-{X}-{X}-{X}-{X}\r\n", .{
            id[0..4], id[4..6], id[6..8], id[8..10], id[10..16],
        }) catch unreachable;
        try w.writeAll(line);
        try w.flush();

        // This is a handshake: no request bytes may precede a matching echo.
        var echo_buf: [sync.len - 1]u8 = undefined;
        const echo = try common.readLine(r, &echo_buf);
        if (!std.mem.eql(u8, echo, line[0 .. line.len - 2])) return error.InvalidShiolinkEcho;

        try w.writeAll(input);
        try w.flush();
        return common.readMessage(r, arena);
    }

    pub fn unload(_: *State, _: *Reader, w: *Writer) !void {
        try w.writeAll("*U:\r\n");
        try w.flush();
    }
};

test "SHIOLINK sends the unbraced UUID v4 form from the reference transcript" {
    const source = struct {
        fn random(_: ?*anyopaque, dest: []u8) void {
            @memcpy(dest, "\xf6\xba\x26\x4e\xae\xa9\xf8\x86\x72\x91\x01\xc4\x66\x4c\x50\x4d");
        }
    };
    var vtable = std.Io.failing.vtable.*;
    vtable.random = source.random;
    var state: State = .{ .random = .{ .userdata = null, .vtable = &vtable } };
    const sync = "*S:F6BA264E-AEA9-4886-B291-01C4664C504D\r\n";
    const request = "GET SHIORI/3.0\r\nID: OnBoot\r\n\r\n";
    var r: Reader = .fixed(sync ++ "SHIORI/3.0 200 OK\r\nValue: truncated\r\n");
    var buf: [128]u8 = undefined;
    var w: Writer = .fixed(&buf);
    try testing.expectError(error.EndOfStream, state.request(&r, &w, testing.allocator, request));
    try testing.expectEqualStrings(sync ++ request, w.buffered());
}

test "SHIOLINK preserves load bytes and exchanges one response per sync" {
    const first = "*S:00000000-0000-4000-8000-000000000001";
    const second = "*S:00000000-0000-4000-8000-000000000002";
    const get = "GET SHIORI/3.0\r\nID: OnBoot\r\nReference0: \x82\xa0\r\n\r\n";
    const notify = "NOTIFY SHIORI/3.0\r\nID: OnDestroy\r\n\r\n";
    const empty = "SHIORI/3.0 204 No Content\r\n\r\n";
    var r: Reader = .fixed(first ++ "\nSHIORI/3.0 200 OK\nValue: \x82\xa2\n\n" ++ second ++ "\r\n" ++ empty);
    var buf: [256]u8 = undefined;
    var w: Writer = .fixed(&buf);
    var state: State = .{};
    // CP932 ソ ends in 0x5c, which must not be stripped as a separator.
    try state.load(&r, &w, "C:\\ghost dir\\\x83\x5c");
    const reply = try state.request(&r, &w, testing.allocator, get);
    defer testing.allocator.free(reply);
    try testing.expectEqualStrings("SHIORI/3.0 200 OK\r\nValue: \x82\xa2\r\n\r\n", reply);
    const ack = try state.request(&r, &w, testing.allocator, notify);
    defer testing.allocator.free(ack);
    try testing.expectEqualStrings(empty, ack);
    try state.unload(&r, &w);
    try testing.expectEqualStrings("*L:C:\\ghost dir\\\x83\x5c\r\n" ++ first ++ "\r\n" ++ get ++
        second ++ "\r\n" ++ notify ++ "*U:\r\n", w.buffered());
}

test "SHIOLINK withholds the request on stale, oversized or incomplete sync" {
    const stale = "*S:00000000-0000-4000-8000-000000000000";
    const cases = [_]struct { []const u8, anyerror }{
        .{ stale ++ "\r\nSHIORI/3.0 200 OK\r\n\r\n", error.InvalidShiolinkEcho },
        .{ "*S:\r\n", error.InvalidShiolinkEcho },
        .{ stale ++ "XX\n", error.StreamTooLong },
        .{ stale, error.EndOfStream },
    };
    for (cases) |case| {
        var r: Reader = .fixed(case[0]);
        var buf: [128]u8 = undefined;
        var w: Writer = .fixed(&buf);
        var state: State = .{};
        try testing.expectError(case[1], state.request(&r, &w, testing.allocator, "GET SHIORI/3.0\r\n\r\n"));
        try testing.expectEqualStrings("*S:00000000-0000-4000-8000-000000000001\r\n", w.buffered());
    }
}

test "SHIOLINK rejects ambiguous load commands before writing" {
    var r: Reader = .fixed("");
    var w: Writer = .failing;
    var state: State = .{};
    for ([_][]const u8{ "", "a\nb", "a\r*U:", "a\x00b" }) |path| {
        try testing.expectError(error.InvalidLoadDirectory, state.load(&r, &w, path));
    }
}
