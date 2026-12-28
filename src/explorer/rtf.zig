//! Text extraction only. Never interpret field instructions, load a font or
//! image, open a target, or hand package data to a native rich-text control.
const std = @import("std");
const enc = @import("encoding");
const charset = @import("../charset.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Encoding = enc.Encoding;
const Decoder = enc.DecoderFor(&.{
    .windows_1250, .windows_1251, .windows_1252, .windows_1253, .windows_1254,
    .windows_1255, .windows_1256, .windows_1257, .windows_1258, .windows_874,
    .ibm437,       .ibm850,       .ibm866,       .macintosh,    .x_mac_cyrillic,
    .shift_jis,    .gbk,          .gb18030,      .big5,         .euc_kr,
    .utf_8,
});
const limit = 4 * 1024 * 1024;

const ignored = std.StaticStringMap(void).initComptime(.{
    .{"colortbl"}, .{"stylesheet"}, .{"filetbl"},    .{"listtable"}, .{"listoverridetable"},
    .{"info"},     .{"generator"},  .{"xmlnstbl"},   .{"datastore"}, .{"themedata"},
    .{"pict"},     .{"shppict"},    .{"nonshppict"}, .{"shp"},       .{"shpinst"},
    .{"object"},   .{"objdata"},    .{"objclass"},   .{"objname"},   .{"result"},
    .{"fldinst"},  .{"datafield"},  .{"annotation"}, .{"doccomm"},   .{"private"},
    .{"header"},   .{"headerl"},    .{"headerr"},    .{"headerf"},   .{"footnote"},
    .{"footer"},   .{"footerl"},    .{"footerr"},    .{"footerf"},   .{"background"},
});

const characters = std.StaticStringMap(Bytes).initComptime(.{
    .{ "par", "\n" },   .{ "line", "\n" }, .{ "page", "\n" }, .{ "row", "\n" },
    .{ "tab", "\t" },   .{ "cell", "\t" },
    .{ "bullet", "•" },
    .{ "emdash", "—" },
    .{ "endash", "–" },
    .{ "lquote", "‘" },
    .{ "rquote", "’" },
    .{ "ldblquote", "“" },
    .{ "rdblquote", "”" },
    .{ "~", "\u{a0}" },
    .{ "_", "‑" },
    .{ "\n", "\n" },    .{ "\r", "\n" },
});

const State = struct {
    destination: enum { body, fonts, ignore } = .body,
    hidden: bool = false,
    font: i32 = 0,
    page: ?i32 = null,
    uc: u16 = 1,

    fn visible(self: State) bool {
        return self.destination == .body and !self.hidden;
    }
};

fn codePage(number: i32) !Encoding {
    return switch (number) {
        437 => .ibm437,
        850 => .ibm850,
        866 => .ibm866,
        874 => .windows_874,
        932 => .shift_jis,
        936 => .gbk,
        949 => .euc_kr,
        950 => .big5,
        1250 => .windows_1250,
        1251 => .windows_1251,
        1252 => .windows_1252,
        1253 => .windows_1253,
        1254 => .windows_1254,
        1255 => .windows_1255,
        1256 => .windows_1256,
        1257 => .windows_1257,
        1258 => .windows_1258,
        10000 => .macintosh,
        10007 => .x_mac_cyrillic,
        54936 => .gb18030,
        65001 => .utf_8,
        else => error.UnsupportedCharset,
    };
}

// Keep adjacent escaped bytes together: one glyph can span several \'hh
// controls. ASCII before the first high byte needs no intermediate buffer.
const Writer = struct {
    a: Allocator,
    label: Bytes,
    out: std.ArrayList(u8) = .empty,
    run: std.ArrayList(u8) = .empty,
    high: ?u16 = null,

    fn byte(self: *Writer, b: u8) !void {
        if (self.high != null) return error.InvalidText;
        if (self.run.items.len == 0 and b < 0x80)
            try self.out.append(self.a, b)
        else
            try self.run.append(self.a, b);
    }

    fn flush(self: *Writer, page: ?i32) !void {
        const input = self.run.items;
        if (input.len == 0) return;
        defer self.run.clearRetainingCapacity();
        if (page == null and self.label.len != 0) {
            const text = try charset.decode(self.a, input, self.label);
            defer if (text.ptr != input.ptr) self.a.free(text);
            if (text.len > limit - self.out.items.len) return error.FileTooBig;
            return self.out.appendSlice(self.a, text);
        }
        // An unused font or skipped Unicode fallback can name a code page
        // we don't support. Only visible non-ASCII byte runs require one.
        const encoding: Encoding = if (page) |number|
            try codePage(number)
        else if (std.unicode.utf8ValidateSlice(input)) .utf_8 else .windows_1252;
        var decoder = Decoder.init(encoding, .{ .mode = .fatal, .bom = .keep });
        const space = @min(limit - self.out.items.len, decoder.maxUtf8Len(input.len) orelse return error.FileTooBig);
        const dst = try self.out.addManyAsSlice(self.a, space);
        const result = decoder.decodeToUtf8(input, dst, true);
        if (result.status == .malformed) return error.InvalidText;
        if (result.status != .input_empty) return error.FileTooBig;
        self.out.shrinkRetainingCapacity(self.out.items.len - space + result.written);
    }

    fn unicode(self: *Writer, number: i32) !void {
        if (number < -32768 or number > 65535) return error.InvalidText;
        const unit: u16 = @intCast(@mod(number, 65536));
        if (self.high == null and unit >= 0xd800 and unit <= 0xdbff) {
            self.high = unit;
            return;
        }
        const scalar: u21 = if (self.high) |hi|
            std.unicode.utf16DecodeSurrogatePair(&.{ hi, unit }) catch return error.InvalidText
        else
            unit;
        self.high = null;
        var buf: [4]u8 = undefined;
        const n = std.unicode.utf8Encode(scalar, &buf) catch return error.InvalidText;
        try self.out.appendSlice(self.a, buf[0..n]);
    }
};

const Control = struct {
    word: Bytes,
    number: ?i32 = null,
    byte: ?u8 = null,

    // The leading backslash has already been consumed. A control symbol
    // has no delimiter, whereas a word consumes one optional space.
    fn read(src: Bytes, pos: *usize) !Control {
        const start = pos.*;
        if (start == src.len) return error.InvalidText;
        const first = src[start];
        pos.* += 1;
        if (!std.ascii.isAlphabetic(first)) {
            var token = Control{ .word = src[start..pos.*] };
            switch (first) {
                '\\', '{', '}' => token.byte = first,
                '\'' => {
                    if (src.len - pos.* < 2) return error.InvalidText;
                    const digits = src[pos.*..][0..2];
                    if (!std.ascii.isHex(digits[0]) or !std.ascii.isHex(digits[1])) return error.InvalidText;
                    token.byte = std.fmt.parseInt(u8, digits, 16) catch return error.InvalidText;
                    pos.* += 2;
                },
                else => {},
            }
            return token;
        }
        while (pos.* < src.len and std.ascii.isAlphabetic(src[pos.*])) pos.* += 1;
        const end = pos.*;
        var token = Control{ .word = src[start..end] };
        if (pos.* < src.len and src[pos.*] == '-') pos.* += 1;
        while (pos.* < src.len and std.ascii.isDigit(src[pos.*])) pos.* += 1;
        if (pos.* != end) token.number = std.fmt.parseInt(i32, src[end..pos.*], 10) catch return error.InvalidText;
        if (pos.* < src.len and src[pos.*] == ' ') pos.* += 1;
        return token;
    }
};

/// `src` is the original file without an optional BOM and surrounding
/// whitespace. The caller's arena owns the resulting plain UTF-8.
pub fn decode(a: Allocator, src: Bytes, label: Bytes) !Bytes {
    if (src.len > limit) return error.FileTooBig;
    const header = "{\\rtf1";
    if (!std.ascii.startsWithIgnoreCase(src, header)) return error.UnsupportedFormat;
    var i: usize = header.len;
    if (i < src.len and src[i] == ' ') i += 1;
    var text = Writer{ .a = a, .label = label };
    defer text.run.deinit(a);
    errdefer text.out.deinit(a);
    var fonts: std.AutoHashMapUnmanaged(i32, i32) = .empty;
    defer fonts.deinit(a);
    var default_font: i32 = 0;
    var state: State = .{};
    var stack: [128]State = undefined;
    var depth: usize = 0;
    var skip: u16 = 0;
    const eq = std.mem.eql;
    while (i < src.len) {
        if (text.out.items.len > limit) return error.FileTooBig;
        const ch = src[i];
        i += 1;
        switch (ch) {
            '\n', '\r' => continue,
            '{', '}' => {
                skip = 0;
                try text.flush(fonts.get(state.font) orelse state.page);
                if (ch == '{') {
                    if (depth == stack.len) return error.InvalidText;
                    stack[depth] = state;
                    depth += 1;
                } else if (depth == 0) {
                    if (i != src.len or text.high != null) return error.InvalidText;
                    return text.out.items;
                } else {
                    depth -= 1;
                    state = stack[depth];
                }
                continue;
            },
            '\\' => {},
            else => {
                if (skip != 0) skip -= 1 else if (state.visible()) try text.byte(ch);
                continue;
            },
        }
        const token = try Control.read(src, &i);
        const word = token.word;
        const n = token.number orelse -1;
        // Even ignored destinations can carry bytes that look like braces.
        if (eq(u8, word, "bin")) {
            if (n < 0 or n > src.len - i) return error.InvalidText;
            i += @intCast(n);
            if (skip != 0) skip -= 1;
            continue;
        }
        if (skip != 0) {
            skip -= 1;
            continue;
        }
        if (state.destination == .ignore) continue;
        if (token.byte) |b| {
            if (state.visible()) try text.byte(b);
            continue;
        }
        try text.flush(fonts.get(state.font) orelse state.page);
        if (eq(u8, word, "*") or ignored.has(word)) {
            state.destination = .ignore;
        } else if (eq(u8, word, "fonttbl")) {
            state.destination = .fonts;
        } else if (eq(u8, word, "f")) {
            state.font = n;
        } else if (state.destination == .fonts) {
            const page: ?i32 = if (eq(u8, word, "cpg")) n else if (eq(u8, word, "fcharset")) switch (n) {
                77 => 10000,
                128 => 932,
                129 => 949,
                134 => 936,
                136 => 950,
                161 => 1253,
                162 => 1254,
                163 => 1258,
                177 => 1255,
                178 => 1256,
                186 => 1257,
                204 => 1251,
                222 => 874,
                238 => 1250,
                else => null,
            } else null;
            if (page) |p| {
                if (fonts.count() >= 1024) return error.InvalidText;
                try fonts.put(a, state.font, p);
            }
        } else if (eq(u8, word, "deff")) {
            default_font = n;
            state.font = n;
        } else if (eq(u8, word, "ansicpg")) {
            state.page = n;
        } else if (eq(u8, word, "plain")) {
            state.font = default_font;
            state.hidden = false;
        } else if (eq(u8, word, "v")) {
            state.hidden = n != 0;
        } else if (eq(u8, word, "uc")) {
            if (n < 0 or n > 65535) return error.InvalidText;
            state.uc = @intCast(n);
        } else if (eq(u8, word, "u")) {
            if (state.visible()) try text.unicode(token.number orelse return error.InvalidText);
            skip = state.uc;
        } else if (state.visible()) {
            if (characters.get(word)) |s| {
                if (text.high != null) return error.InvalidText;
                try text.out.appendSlice(a, s);
            }
        }
    }
    return error.InvalidText;
}

test "Balloon README RTF decodes Cyrillic ANSI bytes and Unicode independently of the document code page" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try std.testing.expectEqualStrings("А", try decode(a, "{\\rtf1\\ansi\\ansicpg1251\\u1040?}", ""));
    try std.testing.expectEqualStrings("АБ", try decode(a, "{\\rtf1\\ansi\\ansicpg1251\\'c0\\'c1}", ""));
    try std.testing.expectEqualStrings("А€", try decode(a, "{\\rtf1\\ansicpg1252{\\fonttbl{\\f1\\fcharset204 Arial;}}{\\f1\\'c0}\\'80}", ""));
}

test "Balloon README RTF defers unknown code pages until visible ANSI bytes need conversion" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const document = "{\\rtf1\\ansicpg99999{\\fonttbl{\\f1\\cpg99998 Other;}{\\f2\\fcharset128 Japanese;}}" ++
        "ASCII {\\f1\\u1040\\'c0}{\\f2\\'82\\'a0}{\\v\\'80}{\\object\\'ff}}";
    try std.testing.expectEqualStrings("ASCII Аあ", try decode(a, document, ""));
    try std.testing.expectError(error.UnsupportedCharset, decode(a, "{\\rtf1\\ansicpg99999\\'c0}", "GBK"));
    try std.testing.expectError(error.UnsupportedCharset, decode(a, "{\\rtf1\\ansicpg1252{\\fonttbl{\\f1\\cpg99998 Other;}}\\f1\\'80}", ""));
}

test "Balloon README RTF respects Unicode fallback units, scoped code pages and escaped punctuation" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const mixed =
        \\{\rtf1\ansi\ansicpg1252\deff0
        \\{\fonttbl{\f0\fnil\fcharset0 Arial;}{\f1\fcharset128 Japanese;}{\f2\fcharset134 Chinese;}}
        \\{\f1\'82\'a0\'95\'5c}{\f2\'d6\'d0\'ce\'c4}\'80\par
        \\{\uc2\u26085\'93\'fa}\u26412?\tab\u-10176?\u-9216?\line
        \\{\uc0\u20013\u25991}\{end\}\\}
    ;
    try std.testing.expectEqualStrings("あ表中文€\n日本\t\u{20000}\n中文{end}\\", try decode(a, mixed, ""));
    try std.testing.expectEqualStrings("中", try decode(a, "{\\rtf1\\ansi\\ansicpg936 \\'d6\\'d0}", "UTF-8"));
    try std.testing.expectEqualStrings("あ", try decode(a, "{\\rtf1\\ansi \\'82\\'a0}", "Shift_JIS"));
}

test "Balloon README RTF only renders visible text, not embedded objects, fields or binary destinations" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const document = "{\\rtf1\\ansi{\\info{\\title secret}}{\\*\\extension hidden}Hello" ++
        "{\\v private}{\\pict\\bin4 }{\x00\\}{\\object{\\objdata ABC}{\\result hidden}}" ++
        "{\\field{\\*\\fldinst HYPERLINK \"https://invalid.example/\"}{\\fldrslt  World}}!}";
    try std.testing.expectEqualStrings("Hello World!", try decode(pool.allocator(), document, ""));
}

test "Balloon README RTF rejects malformed groups, numbers, escapes and surrogate pairs" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    for ([_]Bytes{
        "{\\rtf1 unclosed",                                                  "{\\rtf1 ok}extra",  "{\\rtf1\\bin40 x}", "{\\rtf1\\bin-2 hidden}",
        "{\\rtf1\\u-10176?}",                                                "{\\rtf1\\u-9216?}", "{\\rtf1\\'zz}",     "{\\rtf1\\u9999999999999999?}",
        "{\\rtf1" ++ @as([256]u8, @splat('{')) ++ @as([257]u8, @splat('}')),
    }) |bad| try std.testing.expectError(error.InvalidText, decode(pool.allocator(), bad, ""));
}
