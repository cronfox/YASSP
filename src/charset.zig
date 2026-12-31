const std = @import("std");
const enc = @import("encoding");
const pages = [_]enc.Encoding{ .shift_jis, .gbk, .gb18030, .big5, .euc_kr };
const Decoder = enc.DecoderFor(&pages);
const Encoder = enc.EncoderFor(&pages);
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const Page = enum {
    utf8,
    ascii,
    cp932,
    cp936,
    cp949,
    cp950,
    gb18030,

    fn encoding(self: Page) enc.Encoding {
        return switch (self) {
            .utf8, .ascii => unreachable, // Validated or borrowed without transcoding.
            .cp932 => .shift_jis,
            .cp936 => .gbk,
            .cp949 => .euc_kr,
            .cp950 => .big5,
            .gb18030 => .gb18030,
        };
    }

    fn parse(charset: Bytes) !Page {
        // Preserve Ghost-specific labels: unlike HTML, ASCII is never Windows-1252.
        const aliases = [_]struct { page: Page, labels: []const Bytes }{
            .{ .page = .utf8, .labels = &.{ "UTF-8", "UTF8", "UTF_8", "CP65001", "65001" } },
            .{ .page = .cp932, .labels = &.{
                "Shift_JIS",   "Shift-JIS",   "ShiftJIS", "SJIS",   "CP932",      "932",      "MS932",
                "Windows-31J", "Windows-932", "MS_Kanji", "x-sjis", "csShiftJIS", "SJIS-win",
            } },
            .{ .page = .cp936, .labels = &.{
                "GBK", "GB2312", "GB_2312-80", "CP936", "936", "Windows-936", "MS936", "x-gbk",
            } },
            .{ .page = .gb18030, .labels = &.{ "GB18030", "GB-18030", "CP54936", "54936" } },
            .{ .page = .cp950, .labels = &.{ "Big5", "Big-5", "CP950", "950", "Windows-950", "MS950", "CN-Big5" } },
            .{ .page = .cp949, .labels = &.{
                "EUC-KR",         "EUC_KR",   "EUCKR",   "CP949", "949", "Windows-949", "MS949",
                "KS_C_5601-1987", "KSC_5601", "KSC5601", "UHC",
            } },
            .{ .page = .ascii, .labels = &.{ "ASCII", "US-ASCII" } },
        };
        const label = std.mem.trim(u8, charset, " \t");
        for (aliases) |entry| {
            for (entry.labels) |alias| {
                if (std.ascii.eqlIgnoreCase(label, alias)) return entry.page;
            }
        }
        return error.UnsupportedCharset;
    }
};

/// Decode wire bytes without stripping a BOM. Unchanged bytes are borrowed;
/// transcoded bytes live in the caller's arena.
pub fn decode(arena: Allocator, bytes: Bytes, charset: Bytes) !Bytes {
    return convert(arena, bytes, try Page.parse(charset), .utf8);
}

pub fn encode(arena: Allocator, utf8: Bytes, charset: Bytes) !Bytes {
    return convert(arena, utf8, .utf8, try Page.parse(charset));
}

/// Only these canonical labels may travel from a menu or a saved preference
/// into SHIORI. An empty label keeps the existing automatic detection.
pub const Fallback = enum {
    automatic,
    shift_jis,
    utf8,
    gbk,
    gb18030,
    big5,
    euc_kr,

    pub fn label(self: Fallback) Bytes {
        return switch (self) {
            .automatic => "",
            .shift_jis => "Shift_JIS",
            .utf8 => "UTF-8",
            .gbk => "GBK",
            .gb18030 => "GB18030",
            .big5 => "Big5",
            .euc_kr => "EUC-KR",
        };
    }

    pub fn parse(value: Bytes) ?Fallback {
        for (std.enums.values(Fallback)) |item| if (std.mem.eql(u8, value, item.label())) return item;
        return null;
    }

    /// A saved preference has priority only on unmarked files. For a bad
    /// declaration it is the last resort, after detection on the same bytes.
    pub fn file(self: Fallback, arena: Allocator, bytes: Bytes) !Bytes {
        if (try identified(arena, bytes)) |value| return value;
        return self.defaultText(arena, bytes);
    }

    pub fn defaultText(self: Fallback, arena: Allocator, bytes: Bytes) !Bytes {
        const body = std.mem.cutPrefix(u8, bytes, "\u{feff}") orelse bytes;
        if (self != .automatic) {
            if (try attempt(arena, body, try Page.parse(self.label()))) |value| return value;
        }
        return unmarked(arena, body);
    }

    pub fn labeled(self: Fallback, arena: Allocator, bytes: Bytes, charset: Bytes) !Bytes {
        return try identify(arena, bytes, charset) orelse self.defaultText(arena, bytes);
    }
};

/// Return null only when the file needs the caller's default. A bare BOM
/// still identifies UTF-8; it is not a legacy charset declaration.
pub fn identified(arena: Allocator, bytes: Bytes) !?Bytes {
    const body = std.mem.cutPrefix(u8, bytes, "\u{feff}") orelse bytes;
    if (firstLineCharset(body)) |charset| return identify(arena, body, charset);
    if (body.len != bytes.len) return try convert(arena, body, .utf8, .utf8);
    return null;
}

fn identify(arena: Allocator, bytes: Bytes, charset: Bytes) !?Bytes {
    const stated = Page.parse(charset) catch null;
    if (stated) |page| {
        if (try attempt(arena, bytes, page)) |value| return value;
    }

    // Valid UTF-8 wins outright. Skip scoring all legacy encodings for
    // large UTF-8 surfaces whose first line still says Shift_JIS.
    if (stated != .utf8 and std.unicode.utf8ValidateSlice(bytes)) return bytes;
    var detector: enc.Detector = .init();
    detector.feed(bytes);
    const guessed: Page = switch (detector.guess(.{ .allow_utf8 = false }).encoding) {
        .shift_jis => .cp932,
        .gbk => .gb18030, // The detector groups these two encodings.
        .big5 => .cp950,
        .euc_kr => .cp949,
        else => return null,
    };
    if (guessed == stated) return null;
    return attempt(arena, bytes, guessed);
}

fn attempt(arena: Allocator, bytes: Bytes, page: Page) !?Bytes {
    return convert(arena, bytes, page, .utf8) catch |err| switch (err) {
        error.InvalidEncoding, error.InvalidUtf8 => null,
        else => return err,
    };
}

fn firstLineCharset(contents: Bytes) ?Bytes {
    const first = contents[0 .. std.mem.findAny(u8, contents, "\r\n") orelse contents.len];
    if (std.mem.cutScalar(u8, first, ',')) |pair| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, pair[0], " \t"), "charset"))
            return pair[1];
    }
    return null;
}

pub fn declared(bytes: Bytes) ?Bytes {
    const contents = std.mem.cutPrefix(u8, bytes, "\u{feff}") orelse bytes;
    return firstLineCharset(contents) orelse if (contents.len != bytes.len) "UTF-8" else null;
}

fn unmarked(arena: Allocator, bytes: Bytes) !Bytes {
    if (std.unicode.utf8ValidateSlice(bytes)) return bytes;
    return convert(arena, bytes, .cp932, .utf8);
}

/// Do not guess past a declaration in agreements or control files.
pub fn strictText(arena: Allocator, bytes: Bytes) !Bytes {
    if (declared(bytes)) |label| return decode(arena, std.mem.cutPrefix(u8, bytes, "\u{feff}") orelse bytes, label);
    return unmarked(arena, bytes);
}

/// Decode a definition file, preserving the declaration for descriptor parsers.
pub fn text(arena: Allocator, bytes: Bytes) !Bytes {
    return Fallback.automatic.file(arena, bytes);
}

test "short CP932 kana can expand past 128 bytes and back without loss" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const chars: [43][3]u8 = @splat("ｱ".*);
    const kana = std.mem.asBytes(&chars);
    const sjis: [43]u8 = @splat(0xb1);
    try std.testing.expectEqualStrings(kana, try decode(a, &sjis, "CP932"));
    try std.testing.expectEqualStrings(&sjis, try encode(a, kana, "CP932"));
    try std.testing.expectError(error.InvalidEncoding, decode(a, "\x81\x30\x81\x30", "GBK"));
    const prefix: [600][3]u8 = @splat("表".*);
    try check(std.mem.asBytes(&prefix), "CP932");
    try std.testing.expectError(error.UnrepresentableCharacter, check(std.mem.asBytes(&prefix) ++ "¥e", "CP932"));
}

fn ascii(input: Bytes) bool {
    for (input) |c| if (!std.ascii.isAscii(c)) return false;
    return true;
}

fn decoder(page: Page) Decoder {
    return .init(page.encoding(), .{ .mode = .fatal, .bom = .keep });
}

// Some otherwise valid mappings change the text (e.g. U+00A5 would
// become a SakuraScript backslash). Compare Unicode, not legacy aliases.
fn reversible(page: Page, wire: Bytes, utf8: Bytes) bool {
    var d = decoder(page);
    var buf: [1024]u8 = undefined;
    var input = wire;
    var expected = utf8;
    while (true) {
        const r = d.decodeToUtf8(input, &buf, true);
        if (r.status == .malformed or !std.mem.startsWith(u8, expected, buf[0..r.written])) return false;
        expected = expected[r.written..];
        if (r.status == .input_empty) return expected.len == 0;
        input = input[r.read..];
    }
}

/// Optional metadata is positional. Leave an empty field rather than losing
/// the entire notification or changing the Ghost's chosen wire encoding.
pub fn metadata(value: Bytes, encoding: Bytes) Bytes {
    if (std.mem.findAny(u8, value, "\r\n\x00") != null) return "";
    check(value, encoding) catch return "";
    return value;
}

/// A dry run for editable input and optional fields. Do not allocate a second
/// full-size frame or lose the user's draft when a character is unrepresentable.
pub fn check(utf8: Bytes, label: Bytes) !void {
    _ = try encodedLength(utf8, label);
}

/// Measure the same reversible conversion used by encode, without retaining
/// output. A non-UTF-8 wire representation can be larger than the source.
pub fn encodedLength(utf8: Bytes, label: Bytes) !usize {
    const page = try Page.parse(label);
    if (!std.unicode.utf8ValidateSlice(utf8)) return error.InvalidUtf8;
    if (page == .utf8 or ascii(utf8)) return utf8.len;
    if (page == .ascii) return error.UnrepresentableCharacter;
    var e = Encoder.init(page.encoding(), .{ .mode = .fatal });
    var buf: [1024]u8 = undefined;
    var input = utf8;
    var len: usize = 0;
    while (true) {
        const r = e.encodeFromUtf8(input, &buf, true);
        if (r.status == .unmappable or !reversible(page, buf[0..r.written], input[0..r.read])) return error.UnrepresentableCharacter;
        len += r.written;
        if (r.status == .input_empty) return len;
        input = input[r.read..];
    }
}

fn convert(arena: Allocator, input: Bytes, from: Page, to: Page) !Bytes {
    if (from == .utf8 and !std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
    if (from == to or ascii(input)) return input;
    if (from == .ascii) return error.InvalidEncoding;
    if (to == .ascii) return error.UnrepresentableCharacter;
    if (to == .utf8) {
        var d = decoder(from);
        const buf = try arena.alloc(u8, d.maxUtf8Len(input.len) orelse return error.InputTooLarge);
        errdefer arena.free(buf);
        const r = d.decodeToUtf8(input, buf, true);
        if (r.status != .input_empty) return error.InvalidEncoding;
        // WHATWG uses the GB18030 decoder for GBK. A four-byte-only
        // character must not slip through a narrower CP936 declaration.
        if (from == .cp936) check(buf[0..r.written], "GBK") catch return error.InvalidEncoding;
        return arena.realloc(buf, r.written);
    }
    var e = Encoder.init(to.encoding(), .{ .mode = .fatal });
    const buf = try arena.alloc(u8, e.maxLenFromUtf8(input.len) orelse return error.InputTooLarge);
    errdefer arena.free(buf);
    const r = e.encodeFromUtf8(input, buf, true);
    if (r.status != .input_empty or !reversible(to, buf[0..r.written], input)) return error.UnrepresentableCharacter;
    return arena.realloc(buf, r.written);
}

test "code page aliases preserve exact wire bytes, extensions and embedded NULs" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const Case = struct { label: Bytes, wire: Bytes, utf8: Bytes };
    for ([_]Case{
        .{ .label = "Shift_JIS", .wire = "\x82\xa0\x00\x87\x40\xb1", .utf8 = "あ\x00①ｱ" },
        .{ .label = "windows-31J", .wire = "\x87\x40", .utf8 = "①" },
        .{ .label = "CP932", .wire = "\x95\x5c\\e", .utf8 = "表\\e" },
        .{ .label = "sjis", .wire = "\xb1\xb1", .utf8 = "ｱｱ" },
        .{ .label = "gb2312", .wire = "\xd6\xd0\xce\xc4", .utf8 = "中文" },
        .{ .label = "CP936", .wire = "\xd6\xd0", .utf8 = "中" },
        .{ .label = "GBK", .wire = "\xce\xc4", .utf8 = "文" },
        .{ .label = "GB18030", .wire = "\x81\x30\x81\x30", .utf8 = "\u{80}" },
        .{ .label = "GB18030", .wire = "\x90\x30\x81\x30", .utf8 = "\u{10000}" },
        .{ .label = "Big5", .wire = "\xa4\xa4\xa4\xe5", .utf8 = "中文" },
        .{ .label = "EUC-KR", .wire = "\xc7\xd1\xb1\xdb", .utf8 = "한글" },
        .{ .label = "ks_c_5601-1987", .wire = "\xc7\xd1", .utf8 = "한" },
        .{ .label = "UTF8", .wire = "\xef\xbb\xbf日", .utf8 = "\u{feff}日" },
        .{ .label = "CP932", .wire = "", .utf8 = "" },
    }) |case| {
        try std.testing.expectEqualStrings(case.utf8, try decode(a, case.wire, case.label));
        try std.testing.expectEqualStrings(case.wire, try encode(a, case.utf8, case.label));
        try std.testing.expectEqual(case.wire.len, try encodedLength(case.utf8, case.label));
    }
}

test "malformed, unrepresentable and unknown inputs are not silently repaired" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try std.testing.expectError(error.InvalidUtf8, decode(a, "\xed\xa0\x80", "utf-8"));
    try std.testing.expectError(error.InvalidUtf8, encode(a, "\xc0\xaf", "cp932"));
    try std.testing.expectError(error.InvalidEncoding, decode(a, "abc\x82", "Shift-JIS"));
    try std.testing.expectError(error.InvalidEncoding, decode(a, "\x81\x30", "cp932"));
    try std.testing.expectError(error.UnrepresentableCharacter, encode(a, "a\u{10000}b", "cp932"));
    // A best-fit yen sign would produce a literal backslash in SakuraScript.
    try std.testing.expectError(error.UnrepresentableCharacter, encode(a, "¥e", "cp932"));
    try std.testing.expectError(error.UnrepresentableCharacter, encode(a, "A\u{e0001}B", "gbk"));
    try std.testing.expectError(error.UnrepresentableCharacter, encode(a, "あ", "US-ASCII"));
    try std.testing.expectError(error.InvalidEncoding, decode(a, "\x80", "ASCII"));
    try std.testing.expectError(error.UnsupportedCharset, encode(a, "abc", "cp932//IGNORE"));
    try std.testing.expectError(error.UnsupportedCharset, decode(a, "", "x-unknown"));
}

test "file charset is first-line only; declaration and line endings are retained" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const header = " Charset , Shift_JIS\t\r\nname,";
    // These bytes are both valid UTF-8 and two half-width characters in CP932.
    try std.testing.expectEqualStrings(header ++ "ﾂｱ", try text(a, header ++ "\xc2\xb1"));
    try std.testing.expectEqualStrings("name,±\ncharset,sjis", try text(a, "name,±\ncharset,sjis"));
    try std.testing.expectEqualStrings("name,あ", try text(a, "name,\x82\xa0"));
    try std.testing.expectEqualStrings("charset,UTF-8\r名", try text(a, "\u{feff}charset,UTF-8\r名"));
    try std.testing.expectError(error.InvalidUtf8, text(a, "\u{feff}\x82\xa0"));
}

test "mislabeled definitions detect the original bytes before using the default page" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const jp = "charset,UTF-8\r\ncraftmanw,笙はくさむのぶもり\r\n";
    try std.testing.expectEqualStrings(jp, try Fallback.gbk.file(a, try encode(a, jp, "CP932")));
    const utf8 = "charset,Shift_JIS\r\n//微笑\r\nsurface1\r\n";
    try std.testing.expectEqualStrings(utf8, try text(a, utf8));
    try std.testing.expectEqualStrings("charset,unknown\nname,雪", try text(a, "\u{feff}charset,unknown\nname,雪"));
    try std.testing.expectEqualStrings("charset,utf8\r\nあ", try text(a, "charset,utf8\r\n\x82\xa0"));
    try std.testing.expectEqualStrings("charset,UTF-8\nname,ｱ", try text(a, "charset,UTF-8\nname,\xb1"));
    try std.testing.expectError(error.InvalidEncoding, text(a, "charset,UTF-8\nname,\x81\x30"));
    try std.testing.expectError(error.OutOfMemory, text(std.testing.failing_allocator, "charset,Shift_JIS\n//微笑"));
    try std.testing.expectError(error.InvalidUtf8, strictText(a, "charset,utf8\r\n\x82\xa0"));
}
