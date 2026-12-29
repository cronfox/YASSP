const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;

pub const fmo_size = 65536;
pub const Record = struct { id: Bytes, key: Bytes, value: Bytes };

/// Parse a complete Sakura or SakuraUnicode mapping. Fields borrow the
/// snapshot: Sakura may contain bytes in the OS code page rather than UTF-8.
pub fn parseFmo(arena: Allocator, input: Bytes) ![]const Record {
    if (input.len != fmo_size or std.mem.readInt(u32, input[0..4], .little) != fmo_size)
        return error.InvalidFmoSize;

    const data = input[4..];
    const end = std.mem.findScalar(u8, data, 0) orelse return error.MissingFmoTerminator;
    const body = data[0..end];
    if (body.len == 0) return &.{};
    if (body[body.len - 1] != '\n') return error.InvalidFmoRecord;

    const count = std.mem.countScalar(u8, body, '\n');
    const id_len = 32;
    const min_line = id_len + ".k\x01\r\n".len;
    if (count > body.len / min_line) return error.InvalidFmoRecord;
    const records = try arena.alloc(Record, count);
    errdefer arena.free(records);

    var lines = std.mem.splitScalar(u8, body, '\n');
    for (records) |*record| {
        const line = lines.next().?;
        if (!std.mem.endsWith(u8, line, "\r")) return error.InvalidFmoRecord;
        const text = line[0 .. line.len - 1];
        if (std.mem.findScalar(u8, text, '\r') != null) return error.InvalidFmoRecord;
        const name, const value = std.mem.cutScalar(u8, text, 1) orelse return error.InvalidFmoRecord;
        if (name.len <= id_len + 1 or name[id_len] != '.') return error.InvalidFmoRecord;
        record.* = .{ .id = name[0..id_len], .key = name[id_len + 1 ..], .value = value };
    }
    return records;
}

pub const Link = union(enum) {
    event: struct { ghost: Bytes, info: Bytes },
    install: Bytes,
    homeurl: Bytes,
};

/// Decoded data only, never an activation request. Unescaped fields borrow input.
pub fn parseLink(arena: Allocator, input: Bytes) !Link {
    const scheme = "x-ukagaka-link:";
    if (!std.ascii.startsWithIgnoreCase(input, scheme)) return error.InvalidLink;

    var kind: ?Bytes = null;
    var ghost: ?Bytes = null;
    var info: ?Bytes = null;
    var url: ?Bytes = null;
    var fields = std.mem.splitScalar(u8, input[scheme.len..], '&');
    while (fields.next()) |field| {
        const key, const value = std.mem.cutScalar(u8, field, '=') orelse return error.InvalidLink;
        const name = try decode(arena, key);
        const slot = if (std.mem.eql(u8, name, "type"))
            &kind
        else if (std.mem.eql(u8, name, "ghost"))
            &ghost
        else if (std.mem.eql(u8, name, "info"))
            &info
        else if (std.mem.eql(u8, name, "url"))
            &url
        else
            return error.InvalidLink;
        if (slot.* != null) return error.InvalidLink;
        slot.* = try decode(arena, value);
    }

    const action = kind orelse return error.InvalidLink;
    if (std.mem.eql(u8, action, "event")) {
        const target = ghost orelse return error.InvalidLink;
        if (target.len == 0 or url != null) return error.InvalidLink;
        return .{ .event = .{ .ghost = target, .info = info orelse return error.InvalidLink } };
    }
    if (ghost != null or info != null) return error.InvalidLink;
    const location = url orelse return error.InvalidLink;
    const uri = std.Uri.parse(location) catch return error.InvalidLink;
    if (uri.host == null or std.mem.findAny(u8, location, "\x00\r\n ") != null) return error.InvalidLink;
    if (std.mem.eql(u8, action, "install")) return .{ .install = location };
    if (std.mem.eql(u8, action, "homeurl")) return .{ .homeurl = location };
    return error.InvalidLink;
}

// std.Uri's decoder is deliberately permissive; check every escape first.
// This scheme uses percent encoding, not form encoding ('+' stays literal).
fn decode(arena: Allocator, encoded: Bytes) !Bytes {
    var i: usize = 0;
    var size: usize = 0;
    while (i < encoded.len) : (size += 1) {
        switch (encoded[i]) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '_', '.', '~', '!', '\'', '(', ')', '*', '+' => i += 1,
            '%' => {
                if (encoded.len - i < 3 or !std.ascii.isHex(encoded[i + 1]) or !std.ascii.isHex(encoded[i + 2]))
                    return error.InvalidLink;
                i += 3;
            },
            else => return error.InvalidLink,
        }
    }
    if (size == encoded.len) return encoded;
    const decoded = std.Uri.percentDecodeBackwards(try arena.alloc(u8, size), encoded);
    if (!std.unicode.utf8ValidateSlice(decoded)) return error.InvalidLink;
    return decoded;
}

test "FMO preserves multiple owners, unknown dotted keys, repeated fields and native bytes up to NUL" {
    const first = "ssp_fmo_header_00004468_000f0dea";
    const second = "ssp_fmo_header_00004468_00120da6";
    const data = "\x00\x00\x01\x00" ++
        first ++ ".sakura.surface\x010\r\n" ++
        second ++ ".vendor.extra.key\x01 \x82\xa0.\x01 \r\n" ++
        second ++ ".vendor.extra.key\x01\r\n\x00stale data";
    var mapping: [65536]u8 = undefined;
    @memcpy(mapping[0..data.len], data);
    const records = try parseFmo(testing.allocator, &mapping);
    defer testing.allocator.free(records);
    try testing.expectEqual(3, records.len);
    try testing.expectEqualStrings(first, records[0].id);
    try testing.expectEqualStrings("sakura.surface", records[0].key);
    try testing.expectEqualStrings("0", records[0].value);
    try testing.expectEqualStrings(second, records[1].id);
    try testing.expectEqualStrings("vendor.extra.key", records[1].key);
    try testing.expectEqualStrings(" \x82\xa0.\x01 ", records[1].value);
    try testing.expectEqualStrings("vendor.extra.key", records[2].key);
    try testing.expectEqualStrings("", records[2].value);
}

test "FMO requires a complete 64 KiB mapping and a little-endian capacity, not a data length" {
    var mapping: [65537]u8 = @splat(0);
    mapping[2] = 1;
    try testing.expectError(error.InvalidFmoSize, parseFmo(testing.allocator, mapping[0..65535]));
    try testing.expectError(error.InvalidFmoSize, parseFmo(testing.allocator, &mapping));
    try testing.expectEqual(0, (try parseFmo(testing.allocator, mapping[0..65536])).len);
    mapping[2] = 0;
    mapping[1] = 1;
    try testing.expectError(error.InvalidFmoSize, parseFmo(testing.allocator, mapping[0..65536]));
}

test "FMO can fill the mapping up to its last byte, which must be NUL" {
    var mapping: [65536]u8 = @splat('x');
    const prefix = "\x00\x00\x01\x00ssp_fmo_header_00004468_000f0dea.name\x01";
    @memcpy(mapping[0..prefix.len], prefix);
    @memcpy(mapping[65533..], "\r\n\x00");
    const records = try parseFmo(testing.allocator, &mapping);
    defer testing.allocator.free(records);
    try testing.expectEqual(65491, records[0].value.len);
    mapping[65535] = 'x';
    try testing.expectError(error.MissingFmoTerminator, parseFmo(testing.allocator, &mapping));
}

test "FMO rejects partial lines, invalid IDs, missing keys and missing separators" {
    const id = "ssp_fmo_header_00004468_000f0dea";
    var mapping: [65536]u8 = undefined;
    @memcpy(mapping[0..4], "\x00\x00\x01\x00");
    for ([_]Bytes{
        id ++ ".name\x01E",
        id ++ ".name\x01E\n",
        id ++ ".name\x01E\rX\r\n",
        "short.name\x01E\r\n",
        id ++ "x.name\x01E\r\n",
        id ++ ".\x01E\r\n",
        id ++ ".name E\r\n",
        id ++ ".name\x01E\r\n\r\n",
        id ++ ".name\x01E\r\npartial",
        id ++ "-name\x01E\r\n",
    }) |body| {
        @memcpy(mapping[4..][0..body.len], body);
        mapping[4 + body.len] = 0;
        try testing.expectError(error.InvalidFmoRecord, parseFmo(testing.allocator, &mapping));
    }
}

test "event link decodes UTF-8 and escaped separators exactly once after splitting fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const link = try parseLink(arena.allocator(), "x-ukagaka-link:type=event&ghost=%e3%81%95%E3%81%8F%E3%82%89&info=a%26b%3Dc%20%2526%2B");
    try testing.expect(link == .event);
    try testing.expectEqualStrings("さくら", link.event.ghost);
    try testing.expectEqualStrings("a&b=c %26+", link.event.info);
    const empty = try parseLink(arena.allocator(), "X-Ukagaka-Link:info=&ghost=Emily&type=event");
    try testing.expectEqualStrings("Emily", empty.event.ghost);
    try testing.expectEqualStrings("", empty.event.info);
}

test "install and homeurl links distinguish archives from update roots and retain URL syntax" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const archive = try parseLink(arena.allocator(), "x-ukagaka-link:type=install&url=https%3A%2F%2Fexample.org%2Fg.nar%3Fx%3D1%26y%3D2");
    try testing.expect(archive == .install);
    try testing.expectEqualStrings("https://example.org/g.nar?x=1&y=2", archive.install);
    const update = try parseLink(arena.allocator(), "x-ukagaka-link:type=homeurl&url=http%3A%2F%2Fexample.org%2Fghost%2F");
    try testing.expect(update == .homeurl);
    try testing.expectEqualStrings("http://example.org/ghost/", update.homeurl);
}

test "link rejects ambiguous fields, bad escapes, raw or invalid UTF-8, and incomplete destinations" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const event = "x-ukagaka-link:type=event&ghost=Emily&info=";
    for ([_]Bytes{
        "https:type=event&ghost=Emily&info=x",
        "x-ukagaka-link:type=event&ghost=Emily",
        "x-ukagaka-link:type=event&ghost=&info=x",
        "x-ukagaka-link:type=other&url=x",
        "x-ukagaka-link:type=install",
        "x-ukagaka-link:type=install&url=archive.nar",
        "x-ukagaka-link:type=homeurl&url=https%3A%2F%2F",
        event ++ "x&ghost=Joe",
        event ++ "x&type=install",
        event ++ "x&url=foo",
        event ++ "x&bad",
        event ++ "%",
        event ++ "%a",
        event ++ "%xx",
        event ++ "%+0",
        event ++ "%E3%81",
        event ++ "%C0%AF",
        event ++ "さくら",
        event ++ "two words",
    }) |input| try testing.expectError(error.InvalidLink, parseLink(arena.allocator(), input));
}
