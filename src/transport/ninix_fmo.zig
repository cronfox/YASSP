const std = @import("std");
const mem = std.mem;
const Bytes = []const u8;
const testing = std.testing;

/// Ninix GetFMO record body only. The socket layer owns the size and terminator.
/// https://gist.github.com/Tatakinov/4961d66f9d0ff2031a425246c4a8abe1
pub const max_size: usize = 1024 * 1024;

pub const Ghost = struct {
    id: [36]u8,
    name: Bytes,
    fullname: Bytes,
    keroname: ?Bytes = null,
    path: ?Bytes = null,
    ghostpath: ?Bytes = null,
};

/// The caller supplies 32 ASCII hex digits with UUID version and variant set.
pub fn uuid(hex: [32]u8) [36]u8 {
    return (hex[0..8] ++ "-" ++ hex[8..12] ++ "-" ++ hex[12..16] ++ "-" ++ hex[16..20] ++ "-" ++ hex[20..]).*;
}

fn validUuid(id: *const [36]u8) bool {
    for (id, 0..) |byte, i| {
        switch (i) {
            8, 13, 18, 23 => if (byte != '-') return false,
            else => if (!std.ascii.isHex(byte)) return false,
        }
    }
    return true;
}

fn validField(value: Bytes) bool {
    return mem.findAny(u8, value, "\x00\x01\r\n") == null and std.unicode.utf8ValidateSlice(value);
}

pub fn encode(arena: mem.Allocator, ghosts: []const Ghost) !Bytes {
    const keys = .{ "path", "name", "keroname", "ghostpath", "fullname" };

    // Bound the entire response before allocating even for an oversized field.
    var size: usize = 0;
    for (ghosts) |*ghost| {
        if (!validUuid(&ghost.id)) return error.InvalidFmo;
        inline for (keys) |key| {
            const field: ?Bytes = @field(ghost, key);
            if (field) |value| {
                size += ghost.id.len + key.len + ".\x01\r\n".len;
                size +|= value.len;
                if (size > max_size) return error.FrameTooLarge;
                if (!validField(value)) return error.InvalidFmo;
            }
        }
    }

    const body = try arena.alloc(u8, size);
    var out = std.Io.Writer.fixed(body);
    for (ghosts) |*ghost| {
        inline for (keys) |key| {
            const field: ?Bytes = @field(ghost, key);
            if (field) |value| {
                out.print("{s}." ++ key ++ "\x01{s}\r\n", .{ &ghost.id, value }) catch unreachable;
            }
        }
    }
    return body;
}

/// Only a UUID advertised by the peer can become a socket basename. Delay
/// choosing until all records are valid: an exact ID outranks even shared names.
pub fn resolve(body: Bytes, target: Bytes) ![36]u8 {
    if (body.len > max_size) return error.FrameTooLarge;
    if (mem.eql(u8, body, "\r\n")) return error.GhostNotFound;

    var exact: ?*const [36]u8 = null;
    var named: ?*const [36]u8 = null;
    var ambiguous = false;
    var rest = body;
    while (rest.len != 0) {
        const end = mem.find(u8, rest, "\r\n") orelse return error.InvalidFmo;
        const line = rest[0..end];
        rest = rest[end + 2 ..];
        if (line.len <= 36 or line[36] != '.') return error.InvalidFmo;
        const id = line[0..36];
        if (!validUuid(id)) return error.InvalidFmo;
        const sep = mem.findScalarPos(u8, line, 37, '\x01') orelse return error.InvalidFmo;
        const key = line[37..sep];
        const value = line[sep + 1 ..];
        if (key.len == 0 or !validField(key) or !validField(value)) return error.InvalidFmo;

        if (mem.eql(u8, id, target)) exact = id;
        if (!mem.eql(u8, key, "name") and !mem.eql(u8, key, "fullname")) continue;
        if (target.len == 0 or !mem.eql(u8, value, target)) continue;
        if (named) |prev| {
            if (!mem.eql(u8, prev, id)) ambiguous = true;
        }
        named = id;
    }

    if (exact) |id| return id.*;
    if (ambiguous) return error.AmbiguousGhost;
    return (named orelse return error.GhostNotFound).*;
}

const test_id = "01234567-89ab-4cde-8012-3456789abcde";
const other_id = "abcdef01-2345-4678-9abc-def012345678";

test "encode Ninix records without a wire prefix, trailing NUL or window handles" {
    const id = uuid("0123456789ab4cde80123456789abcde".*);
    const body = try encode(testing.allocator, &.{
        .{ .id = id, .name = "雪", .fullname = "雪と月", .keroname = "月", .path = "/家", .ghostpath = "/家/ghost/雪" },
        .{ .id = other_id.*, .name = "A", .fullname = "A.B" },
    });
    defer testing.allocator.free(body);
    try testing.expectEqualStrings(test_id ++ ".path\x01/家\r\n" ++
        test_id ++ ".name\x01雪\r\n" ++
        test_id ++ ".keroname\x01月\r\n" ++
        test_id ++ ".ghostpath\x01/家/ghost/雪\r\n" ++
        test_id ++ ".fullname\x01雪と月\r\n" ++
        other_id ++ ".name\x01A\r\n" ++
        other_id ++ ".fullname\x01A.B\r\n", body);
}

test "resolve exact UTF-8 names in interleaved records, not paths or other keys" {
    const body = other_id ++ ".fullname\x01月.夜\r\n" ++
        test_id ++ ".name\x01雪\r\n" ++
        other_id ++ ".shell.name\x01雪\r\n" ++
        test_id ++ ".keroname\x01月\r\n" ++
        other_id ++ ".path\x01/家\r\n" ++
        test_id ++ ".fullname\x01雪\r\n";
    try testing.expectEqual(test_id.*, try resolve(body, "雪"));
    try testing.expectEqual(other_id.*, try resolve(body, "月.夜"));
    for ([_]Bytes{ "月", "/家", "雪 ", "", "00000000-1111-2222-3333-444444444444" }) |target| {
        try testing.expectError(error.GhostNotFound, resolve(body, target));
    }
    try testing.expectError(error.GhostNotFound, resolve("", "雪"));
    try testing.expectError(error.GhostNotFound, resolve("\r\n", "雪"));
}

test "a shared name is ambiguous but cannot shadow an exact UUID" {
    const aliases = test_id ++ ".name\x01雪\r\n" ++ other_id ++ ".fullname\x01雪\r\n";
    try testing.expectError(error.AmbiguousGhost, resolve(aliases, "雪"));
    const exact = "12345678-1234-1234-1234-123456789abc";
    const shadows = test_id ++ ".name\x01" ++ exact ++ "\r\n" ++ other_id ++ ".fullname\x01" ++ exact ++ "\r\n";
    const record = exact ++ ".name\x01月\r\n";
    try testing.expectEqual(exact.*, try resolve(shadows ++ record, exact));
    try testing.expectEqual(exact.*, try resolve(record ++ shadows, exact));
}

test "only canonical hyphenated hex UUIDs may become socket basenames" {
    for ([_]Bytes{
        "../other",
        "01234567-89ab-4cde-8012-3456789abcd/",
        "01234567-89ab-4cde-8012-3456789abcdg",
        "012345678-9ab-4cde-8012-3456789abcde",
        "01234567-89ab-4cde-8012-3456789abcd",
    }) |id| {
        var buf: [80]u8 = undefined;
        const body = try std.fmt.bufPrint(&buf, "{s}.name\x01雪\r\n", .{id});
        try testing.expectError(error.InvalidFmo, resolve(body, "雪"));
    }
    const bad = Ghost{ .id = "01234567-89ab-4cde-8012-3456789abcd/".*, .name = "A", .fullname = "B" };
    try testing.expectError(error.InvalidFmo, encode(testing.allocator, &.{bad}));
}

test "malformed records invalidate the body even after an exact match" {
    const valid = test_id ++ ".name\x01雪\r\n";
    inline for (.{
        ".name\x01A",
        ".name\x01A\n",
        ".name\x01A\rB\r\n",
        ".name\x01A\nB\r\n",
        ".name\x01A\x01B\r\n",
        ".name\x01A\x00\r\n",
        ".name\x01\xff\r\n",
        ".name\r\n",
        ".\x01A\r\n",
        "-name\x01A\r\n",
        ".key\n.name\x01A\r\n",
    }) |suffix| {
        try testing.expectError(error.InvalidFmo, resolve(valid ++ other_id ++ suffix, test_id));
    }
}

test "encode rejects field and record injection even in optional metadata" {
    for ([_]Bytes{ "A\r\n" ++ other_id ++ ".name\x01B", "A\r", "A\n", "A\x01B", "A\x00", "\xff" }) |value| {
        const ghost = Ghost{ .id = test_id.*, .name = "A", .fullname = "B", .path = value };
        try testing.expectError(error.InvalidFmo, encode(testing.allocator, &.{ghost}));
    }
}

test "one MiB bounds the complete body, including record overhead" {
    const data = try testing.allocator.alloc(u8, 1024 * 1024 + 1);
    defer testing.allocator.free(data);
    @memset(data, 'a');
    try testing.expectError(error.FrameTooLarge, resolve(data, "a"));

    // The name and fullname records cost 44 and 48 bytes plus their values.
    const n = 1024 * 1024 - 44 - 48 - 1;
    var ghost = Ghost{ .id = test_id.*, .name = data[0..n], .fullname = "B" };
    const body = try encode(testing.allocator, &.{ghost});
    defer testing.allocator.free(body);
    try testing.expectEqual(test_id.*, try resolve(body, "B"));
    ghost.name = data[0 .. n + 1];
    try testing.expectError(error.FrameTooLarge, encode(testing.allocator, &.{ghost}));
}
