const std = @import("std");
const encoding = @import("../charset.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const mem = std.mem;

/// Wire bytes borrow the input; records and any decoded paths live in the arena.
/// With no charset declaration, filenames use UTF-8 if valid, otherwise CP932.
pub const Record = struct {
    raw: Bytes, // Complete file line, including any prefix, without CRLF.
    path: Bytes, // Validated relative filename in UTF-8.
    url_path: std.Uri.Component, // Original path; formatPath escapes only raw names.
    md5: Bytes,
    size: ?u64 = null,
    date: ?Bytes = null,
    charset: ?Bytes,
};

/// updates2.dau (v2). A path can itself start with "file,", so the caller
/// selects the format by filename rather than sniffing the first record.
pub fn parseDau(arena: Allocator, input: Bytes) ![]const Record {
    return parseRecords(arena, input, .dau);
}

/// updates.txt (v3). Only file, and charset, lines are significant.
pub fn parseTxt(arena: Allocator, input: Bytes) ![]const Record {
    return parseRecords(arena, input, .txt);
}

const Format = enum { dau, txt };

fn parseRecords(arena: Allocator, input: Bytes, comptime format: Format) ![]const Record {
    var records: std.ArrayList(Record) = .empty;
    errdefer records.deinit(arena);

    var charset: ?Bytes = null;
    var all_encoded = true;
    var lines = mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        const raw = mem.cutSuffix(u8, line, "\r") orelse line;
        if (raw.len == 0) continue;
        const body = switch (format) {
            .dau => raw,
            .txt => blk: {
                if (mem.cutPrefix(u8, raw, "charset,")) |name| {
                    if (name.len == 0) return error.InvalidField;
                    charset = name;
                    continue;
                }
                break :blk mem.cutPrefix(u8, raw, "file,") orelse continue;
            },
        };

        var fields = mem.splitScalar(u8, body, 1);
        const path = fields.first();
        const md5 = fields.next() orelse return error.InvalidMd5;
        if (md5.len != 32) return error.InvalidMd5;
        for (md5) |byte| if (!std.ascii.isHex(byte)) return error.InvalidMd5;

        var record: Record = .{
            .raw = raw,
            .path = path,
            .url_path = .{ .raw = path },
            .md5 = md5,
            .charset = charset,
        };
        while (fields.next()) |field| {
            if (field.len == 0 and fields.peek() == null) break;
            const key, const value = mem.cutScalar(u8, field, '=') orelse return error.InvalidField;
            if (key.len == 0) return error.InvalidField;
            if (mem.eql(u8, key, "size")) {
                for (value) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidField;
                record.size = std.fmt.parseUnsigned(u64, value, 10) catch return error.InvalidField;
            } else if (mem.eql(u8, key, "date")) {
                if (value.len == 0) return error.InvalidField;
                record.date = value;
            } else if (format == .dau and records.items.len == 0 and mem.eql(u8, key, "charset") and fields.rest().len == 0) {
                if (value.len == 0) return error.InvalidField;
                charset = value;
                record.charset = value;
            }
        }
        all_encoded = all_encoded and isEncodedPath(path);
        try records.append(arena, record);
    }

    // UKADOC makes decoding a property of the entire file. Never decode a
    // single entry before seeing whether a later one contains a raw name.
    for (records.items) |*record| {
        if (all_encoded) {
            record.url_path = .{ .percent_encoded = record.path };
            record.path = try record.url_path.toRawMaybeAlloc(arena);
        }
        // A backslash byte may be part of a multibyte character, not a
        // separator. Decode the filename (not a descriptor) before splitting.
        if (record.charset) |name| {
            record.path = try encoding.decode(arena, record.path, name);
        } else if (!std.unicode.utf8ValidateSlice(record.path)) {
            record.path = try encoding.decode(arena, record.path, "CP932");
        }
        try validatePath(record.path);
    }
    return records.toOwnedSlice(arena);
}

/// URI-safe ASCII names are unchanged by encoding. A literal '%' or a byte
/// needing an escape means this is a raw list, including any apparent %XX.
fn isEncodedPath(path: Bytes) bool {
    var i: usize = 0;
    while (i < path.len) : (i += 1) {
        switch (path[i]) {
            'a'...'z', 'A'...'Z', '0'...'9', '-', '.', '_', '~', '/', '!', '$', '&', '\'', '(', ')', '*', '+', ',', ';', '=', '@', ':' => {},
            '%' => {
                if (path.len - i < 3 or !std.ascii.isHex(path[i + 1]) or !std.ascii.isHex(path[i + 2])) return false;
                i += 2;
            },
            else => return false,
        }
    }
    return true;
}

fn validatePath(path: Bytes) !void {
    // Apply both hosts' separator rules, even when parsing on Unix. Trailing
    // dots/spaces can alias dot components on Windows; colons allow drive or
    // stream names rather than a relative file.
    var parts = mem.splitAny(u8, path, "/\\");
    while (parts.next()) |part| {
        if (part.len == 0 or part[part.len - 1] == '.' or part[part.len - 1] == ' ') return error.UnsafePath;
        for (part) |byte| if (byte < 0x20 or byte == ':') return error.UnsafePath;
    }
}

const testing = std.testing;
const sample_md5 = "a1b2c3d4e5f6a1b2c3d4e5f6a1b2c3d4";

// Wire examples adapted from UKADOC project, https://ukatech.shillest.net/ukadoc-spec/spec/update-file/.
test "updates2.dau first entry sets charset for the whole file without changing wire bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const first = "ghost/master/descript.txt\x01" ++ sample_md5 ++ "\x01size=1234\x01date=2024-01-15T12:34:56\x01charset=Shift_JIS\x01";
    const records = try parseDau(arena.allocator(), first ++ "\r\n" ++
        "ghost/master/shiori.dll\x01f6e5d4c3b2a1f6e5d4c3b2a1f6e5d4c3\x01size=65536\x01date=2024-01-15T12:34:56\x01\r\n" ++
        "file,\x82\xa0.txt\x01DEADbeefDEADbeefDEADbeefDEADbeef");
    try testing.expectEqual(3, records.len);
    try testing.expectEqualStrings(first, records[0].raw);
    try testing.expectEqualStrings("ghost/master/descript.txt", records[0].path);
    try testing.expectEqualStrings(sample_md5, records[0].md5);
    try testing.expectEqual(1234, records[0].size.?);
    try testing.expectEqualStrings("2024-01-15T12:34:56", records[0].date.?);
    try testing.expectEqual(65536, records[1].size.?);
    for (records) |record| try testing.expectEqualStrings("Shift_JIS", record.charset.?);
    try testing.expectEqualStrings("file,\x82\xa0.txt", records[2].url_path.raw);
    try testing.expectEqualStrings("file,あ.txt", records[2].path);
    try testing.expectEqualStrings("DEADbeefDEADbeefDEADbeefDEADbeef", records[2].md5);
    try testing.expect(records[2].size == null and records[2].date == null);
}

test "updates.txt ignores unrelated lines and scopes charset to following file lines" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const last = "file,shell/master/surface0.png\x01deadbeefdeadbeefdeadbeefdeadbeef\x01size=32768\x01date=2024-01-15T12:34:56\x01";
    const records = try parseTxt(arena.allocator(), "ignored\nfile,one\x01" ++ sample_md5 ++ "\x01charset=ignored\x01\n" ++
        "charset,Shift_JIS\r\nfile,two,2\x01" ++ sample_md5 ++ "\x01future=a=b\x01size=0\x01\r\n" ++
        "text,not-a-file\x01ignored\ncharset,UTF-8\n\n" ++ last ++ "\r\n");
    try testing.expectEqual(3, records.len);
    try testing.expect(records[0].charset == null);
    try testing.expectEqualStrings("Shift_JIS", records[1].charset.?);
    try testing.expectEqualStrings("two,2", records[1].path);
    try testing.expectEqual(0, records[1].size.?);
    try testing.expectEqualStrings("UTF-8", records[2].charset.?);
    try testing.expectEqualStrings(last, records[2].raw);
    try testing.expectEqualStrings("shell/master/surface0.png", records[2].path);
    try testing.expectEqual(32768, records[2].size.?);
    try testing.expectEqualStrings("2024-01-15T12:34:56", records[2].date.?);
}

test "percent decoding is file-wide, single-pass and preserves original URL bytes" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const encoded = try parseTxt(arena.allocator(), "charset,Shift_JIS\nfile,shell/%82%a0+%2520\x01" ++ sample_md5 ++ "\r\nfile,plain.txt\x01" ++ sample_md5);
    try testing.expectEqualStrings("shell/あ+%20", encoded[0].path);
    try testing.expectEqualStrings("shell/%82%a0+%2520", encoded[0].url_path.percent_encoded);
    const mixed = try parseDau(arena.allocator(), "a%20b\x01" ++ sample_md5 ++ "\nb c\x01" ++ sample_md5);
    try testing.expectEqualStrings("a%20b", mixed[0].path);
    try testing.expectEqualStrings("a%2520b", try arena.allocator().print("{f}", .{std.fmt.alt(mixed[0].url_path, .formatPath)}));
    try testing.expectEqualStrings("b%20c", try arena.allocator().print("{f}", .{std.fmt.alt(mixed[1].url_path, .formatPath)}));
    const literal = try parseDau(arena.allocator(), "100%\x01" ++ sample_md5 ++ "\nx%20y\x01" ++ sample_md5);
    try testing.expectEqualStrings("x%20y", literal[1].path);
}

test "Shift_JIS trail byte 0x5c is not a path separator but a standalone backslash is" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const header = "charset,Shift_JIS\r\n";
    const line = "file,shell/%95%5C/surface0.png\x01" ++ sample_md5;
    const encoded = try parseTxt(arena.allocator(), header ++ line ++ "\r\n");
    try testing.expectEqualStrings("shell/表/surface0.png", encoded[0].path);
    try testing.expectEqualStrings(line, encoded[0].raw);
    try testing.expectEqualStrings("shell/%95%5C/surface0.png", encoded[0].url_path.percent_encoded);

    const raw = try parseDau(arena.allocator(), "shell/\x95\x5c/surface0.png\x01" ++ sample_md5 ++ "\x01charset=CP932\x01");
    try testing.expectEqualStrings("shell/表/surface0.png", raw[0].path);
    try testing.expectEqualStrings("shell/\x95\x5c/surface0.png", raw[0].url_path.raw);
    try testing.expectError(error.UnsafePath, parseTxt(arena.allocator(), header ++ "file,shell/%95%5C%5C..%5Cx\x01" ++ sample_md5));
}

test "undeclared filenames use UTF-8 then CP932 without treating filenames as charset declarations" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const records = try parseDau(arena.allocator(), "charset,表\x01" ++ sample_md5 ++ "\n\x95\x5c/x\x01" ++ sample_md5);
    try testing.expectEqualStrings("charset,表", records[0].path);
    try testing.expectEqualStrings("表/x", records[1].path);
}

test "reject hazardous paths after decoding and before returning any records" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const paths = [_]Bytes{
        "",        "/root",  "\\root",       "C:file", "a:b",     "a/",     "a\\",      "../x", "a\\..\\b", "a/..", "a/./x", "a//x",
        "a/.. /x", "a\x00b", "a/%2e%2E%2fb", "..%5cx", "%2Froot", "C%3A/x", "x%00.txt", "x%5C", "x%2f",
    };
    for (paths) |path| {
        const input = try std.mem.concat(arena.allocator(), u8, &.{ "file,ok\x01" ++ sample_md5 ++ "\nfile,", path, "\x01" ++ sample_md5 });
        try testing.expectError(error.UnsafePath, parseTxt(arena.allocator(), input));
    }
}

test "reject truncated or non-hex identifiers and malformed extension values" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]Bytes{ "x", "x\x01\x01size=42", "x\x01abcd", "x\x01" ++ sample_md5 ++ "0", "x\x01deadbeefdeadbeefdeadbeefdeadbeeg" }) |input| {
        try testing.expectError(error.InvalidMd5, parseDau(arena.allocator(), input));
    }
    for ([_]Bytes{ "size=", "size=-1", "size=1_0", "size=18446744073709551616", "date=", "badfield", "=value" }) |field| {
        const input = try std.mem.concat(arena.allocator(), u8, &.{ "x\x01" ++ sample_md5 ++ "\x01", field });
        try testing.expectError(error.InvalidField, parseDau(arena.allocator(), input));
    }
}
