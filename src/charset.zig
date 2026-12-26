const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const Page = enum(u32) {
    utf8 = 65001,
    ascii = 20127,
    cp932 = 932,
    cp936 = 936,
    cp949 = 949,
    cp950 = 950,
    gb18030 = 54936,

    fn parse(charset: Bytes) !Page {
        // Only pass known names to iconv: never allow //IGNORE or //TRANSLIT
        // directives supplied by a file or a protocol peer.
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

/// Decode a definition file, preserving the declaration for descriptor parsers.
pub fn text(arena: Allocator, bytes: Bytes) !Bytes {
    const bom = "\u{feff}";
    const has_bom = std.mem.startsWith(u8, bytes, bom);
    const contents = if (has_bom) bytes[bom.len..] else bytes;
    const first = contents[0 .. std.mem.findAny(u8, contents, "\r\n") orelse contents.len];
    if (std.mem.cutScalar(u8, first, ',')) |pair| {
        if (std.ascii.eqlIgnoreCase(std.mem.trim(u8, pair[0], " \t"), "charset"))
            return decode(arena, contents, pair[1]);
    }
    if (std.unicode.utf8ValidateSlice(contents)) return contents;
    if (has_bom) return error.InvalidUtf8;
    return convert(arena, contents, .cp932, .utf8);
}

fn convert(arena: Allocator, input: Bytes, from: Page, to: Page) !Bytes {
    if (from == .utf8 and !std.unicode.utf8ValidateSlice(input)) return error.InvalidUtf8;
    if (from == to) return input;
    // All supported legacy pages preserve ASCII, including embedded NULs.
    for (input) |c| {
        if (!std.ascii.isAscii(c)) break;
    } else return input;

    if (from == .ascii) return error.InvalidEncoding;
    if (to == .ascii) return error.UnrepresentableCharacter;
    return switch (builtin.os.tag) {
        .windows => win32.convertBytes(arena, input, from, to),
        .linux => libc.convertBytes(arena, input, from, to),
        else => error.UnsupportedPlatform,
    };
}

const libc = struct {
    const Handle = *opaque {};
    extern "c" fn iconv_open(to: [*:0]const u8, from: [*:0]const u8) Handle;
    extern "c" fn iconv_close(handle: Handle) c_int;
    extern "c" fn iconv(handle: Handle, src: *[*]const u8, src_left: *usize, dst: *[*]u8, dst_left: *usize) usize;

    fn convertBytes(arena: Allocator, input: Bytes, from: Page, to: Page) !Bytes {
        // A single CP932 kana byte can need three UTF-8 bytes. In reverse,
        // only GB18030 can expand (two UTF-8 bytes to four GB18030 bytes).
        const factor: usize = if (to == .utf8) 3 else if (to == .gb18030) 2 else 1;
        const size = std.math.mul(usize, input.len, factor) catch return error.InputTooLarge;
        const output = try arena.alloc(u8, size);
        errdefer arena.free(output);
        const result = try transcode(input, from, output, to) orelse
            return if (to == .utf8) error.InvalidEncoding else error.UnrepresentableCharacter;

        // iconv can report success for lossy mappings such as U+00A5 to
        // CP932 0x5C. Verify the Unicode round trip, not byte identity:
        // multiple legacy sequences can legitimately decode to one scalar.
        if (to != .utf8) {
            const scratch = try arena.alloc(u8, input.len);
            defer arena.free(scratch);
            const check = try transcode(result, to, scratch, .utf8) orelse return error.UnrepresentableCharacter;
            if (!std.mem.eql(u8, check, input)) return error.UnrepresentableCharacter;
        }
        _ = arena.resize(output, result.len);
        return result;
    }

    fn transcode(input: Bytes, from: Page, output: []u8, to: Page) !?Bytes {
        const handle = iconv_open(@tagName(to), @tagName(from));
        if (@intFromPtr(handle) == std.math.maxInt(usize)) return error.UnsupportedCharset;
        defer _ = iconv_close(handle);
        var src = input.ptr;
        var src_left = input.len;
        var dst = output.ptr;
        var dst_left = output.len;
        // The pages are stateless. Reject both (size_t)-1 and non-reversible
        // conversions, including libc implementations that substitute '?'.
        if (iconv(handle, &src, &src_left, &dst, &dst_left) != 0) return null;
        return output[0 .. output.len - dst_left];
    }
};

const win32 = struct {
    const MB_ERR_INVALID_CHARS = 0x00000008;
    const WC_ERR_INVALID_CHARS = 0x00000080;
    const WC_NO_BEST_FIT_CHARS = 0x00000400;

    extern "kernel32" fn MultiByteToWideChar(
        page: u32,
        flags: u32,
        src: [*]const u8,
        len: i32,
        dst: [*]u16,
        capacity: i32,
    ) callconv(.winapi) i32;
    extern "kernel32" fn WideCharToMultiByte(
        page: u32,
        flags: u32,
        src: [*]const u16,
        len: i32,
        dst: ?[*]u8,
        capacity: i32,
        default_char: ?[*]const u8,
        used_default: ?*i32,
    ) callconv(.winapi) i32;

    fn convertBytes(arena: Allocator, input: Bytes, from: Page, to: Page) !Bytes {
        const len = std.math.cast(i32, input.len) orelse return error.InputTooLarge;
        // None of these pages produces more UTF-16 units than input bytes.
        const wide = try arena.alloc(u16, input.len);
        defer arena.free(wide);
        const units = MultiByteToWideChar(@backingInt(from), MB_ERR_INVALID_CHARS, input.ptr, len, wide.ptr, len);
        if (units == 0) return error.InvalidEncoding;

        // UTF-8 and GB18030 have different flag requirements from DBCS pages.
        const unicode = to == .utf8 or to == .gb18030;
        const flags: u32 = if (unicode) WC_ERR_INVALID_CHARS else WC_NO_BEST_FIT_CHARS;
        var substituted: i32 = 0;
        const check: ?*i32 = if (unicode) null else &substituted;
        const page = @backingInt(to);
        const size = WideCharToMultiByte(page, flags, wide.ptr, units, null, 0, null, check);
        if (size == 0 or substituted != 0) return error.UnrepresentableCharacter;
        const output = try arena.alloc(u8, @intCast(size));
        errdefer arena.free(output);
        const written = WideCharToMultiByte(page, flags, wide.ptr, units, output.ptr, size, null, check);
        if (written != size or substituted != 0) return error.UnrepresentableCharacter;
        return output;
    }
};

test "code page aliases preserve exact wire bytes, extensions and embedded NULs" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const Case = struct { label: Bytes, wire: Bytes, utf8: Bytes };
    for ([_]Case{
        .{ .label = "Shift_JIS", .wire = "\x82\xa0\x00\x87\x40\xb1", .utf8 = "あ\x00①ｱ" },
        .{ .label = "windows-31J", .wire = "\x87\x40", .utf8 = "①" },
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
    try std.testing.expectError(error.UnsupportedCharset, text(a, "\u{feff}charset,unknown"));
    try std.testing.expectError(error.InvalidUtf8, text(a, "\u{feff}\x82\xa0"));
    try std.testing.expectError(error.InvalidUtf8, text(a, "charset,utf8\r\n\x82\xa0"));
}
