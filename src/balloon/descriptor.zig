const std = @import("std");
const m = @import("model.zig");
const Allocator = std.mem.Allocator;
const Bytes = m.Bytes;
const testing = std.testing;
const charset = @import("../charset.zig");

// The profile owner and each resident are separate processes. User defaults
// are captured once at launch, before any catalog or render thread starts.
var preferred_encoding: charset.Fallback = .automatic;

pub fn configure(encoding: charset.Fallback) void {
    preferred_encoding = encoding;
}

pub fn decode(arena: Allocator, bytes: Bytes) !Bytes {
    return try preferred_encoding.selected(arena, bytes) orelse charset.text(arena, bytes);
}

test "Balloon descriptor strings cannot supply executable tags or hide inherited text" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const fields = try parse(memory.allocator(),
        \\name,\%literal name
        \\font.name,Default
        \\cursor,art\pointer.cur
        \\sstpmessage.font.name,\\a literal
        \\readme,  %profile%/unsafe.txt
        \\homeurl,\![raise,OnBad]
    ,
        \\font.name, \s[10]
        \\number.x,10
        \\number.xr,15
    );
    try testing.expectEqualStrings("%literal name", fields.get("name").?);
    try testing.expectEqualStrings("Default", fields.get("font.name").?);
    try testing.expectEqualStrings("art\\pointer.cur", fields.get("cursor").?);
    try testing.expectEqualStrings("\\a literal", fields.get("sstpmessage.font.name").?);
    try testing.expect(fields.get("readme") == null and fields.get("homeurl") == null);
    try testing.expectEqualStrings("15", fields.get("number.x").?);
}

/// Balloon values are data, not scripts. Process the prefix once, before
/// passing the same text to the catalog, cursor loader or field parser.
/// Most packs contain no escaped values and keep their original allocation.
pub fn cleanText(a: Allocator, text: Bytes) !Bytes {
    var out: std.ArrayList(u8) = .empty;
    var kept: usize = 0;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const raw = (std.mem.cutScalar(u8, line, ',') orelse continue)[1];
        const value = std.mem.trimStart(u8, raw, " \t");
        if (value.len == 0 or (value[0] != '\\' and value[0] != '%')) continue;
        const end = lines.index;
        const escaped = value.len >= 2 and value[0] == '\\' and (value[1] == '%' or value[1] == '\\');
        const start = end - (if (escaped) value.len else line.len);
        if (out.capacity == 0) try out.ensureTotalCapacityPrecise(a, text.len);
        out.appendSliceAssumeCapacity(text[kept..start]);
        kept = if (escaped) start + 1 else end;
    }
    if (kept == 0) return text;
    out.appendSliceAssumeCapacity(text[kept..]);
    return out.items;
}

/// Both files have already been decoded independently. The maps borrow their
/// input strings; only the indexes and case-folded keys live in the arena.
pub fn parse(arena: Allocator, base: Bytes, local: Bytes) !m.Fields {
    var fields: m.Fields = .{};
    try readFields(arena, &fields.base, base, false);
    try readFields(arena, &fields.local, local, true);
    return fields;
}

pub fn boolean(raw: ?Bytes, fallback: bool) bool {
    const value = std.mem.trim(u8, raw orelse return fallback, " \t");
    if (std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true")) return true;
    if (std.mem.eql(u8, value, "0") or std.ascii.eqlIgnoreCase(value, "false")) return false;
    return fallback;
}

// UKADOC caption_override: `cursor` is a mouse pointer, but `cursor.*`
// controls choice styling and may change from one image to the next.
fn globalOnly(key: Bytes) bool {
    if (std.mem.eql(u8, key, "cursor")) return true;
    const group = key[0 .. std.mem.findScalar(u8, key, '.') orelse key.len];
    for ([_]Bytes{
        "charset",                 "name",    "type",        "craftman",       "craftmanw",       "craftmanurl",
        "id",                      "homeurl", "metainfo",    "githubrepo",     "uuid_base",       "readme",
        "recommended",             "dpi",     "mousecursor", "use_self_alpha", "use_input_alpha", "paint_transparent_region_black",
        "overlay_outside_balloon",
    }) |name| {
        if (std.mem.eql(u8, group, name)) return true;
    }
    return false;
}

// Check only the raw stem here. The resource resolver adds frame numbers,
// extensions and fallback names, and the loader confines opens to the package.
fn checkStem(stem: Bytes) !void {
    if (stem.len > 4096 or stem[0] == '/' or stem[0] == '\\' or std.mem.findScalar(u8, stem, ':') != null)
        return error.UnsafeBalloonPath;
    var parts = std.mem.tokenizeAny(u8, stem, "/\\");
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, "..")) return error.UnsafeBalloonPath;
    }
}

fn readFields(arena: Allocator, map: *std.StringHashMapUnmanaged(Bytes), text: Bytes, local: bool) !void {
    if (text.len > 8 << 20) return error.FileTooBig;
    if (!std.unicode.utf8ValidateSlice(text)) return error.InvalidUtf8;
    if (std.mem.findScalar(u8, text, 0) != null) return error.InvalidBalloonDescriptor;

    var folded: [256]u8 = undefined;
    const clean = try cleanText(arena, std.mem.cutPrefix(u8, text, "\u{feff}") orelse text);
    var lines = std.mem.tokenizeAny(u8, clean, "\r\n");
    while (lines.next()) |line| {
        const left, const right = std.mem.cutScalar(u8, line, ',') orelse continue;
        const name = std.mem.trim(u8, left, " \t");
        const value = std.mem.trim(u8, right, " \t");
        if (name.len == 0 or value.len == 0 or std.mem.startsWith(u8, name, "//") or name[0] == '#') continue;
        if (name.len > folded.len or value.len > 65535) return error.InvalidBalloonDescriptor;

        var uppercase = false;
        for (name) |c| {
            if (!std.ascii.isAlphanumeric(c) and c != '.' and c != '_' and c != '-') break;
            uppercase = uppercase or std.ascii.isUpper(c);
        } else {
            const raw_key = if (uppercase) std.ascii.lowerString(&folded, name) else name;
            const key = if (std.mem.eql(u8, raw_key, "number.xr")) "number.x" else if (std.mem.eql(u8, raw_key, "number.yb")) "number.y" else raw_key;
            if (local and globalOnly(key)) continue;
            if (std.mem.endsWith(u8, key, ".filename")) try checkStem(value);

            const slot = try map.getOrPut(arena, key);
            if (!slot.found_existing) {
                if (map.count() > 4096) return error.TooManyBalloonFields;
                if (uppercase) slot.key_ptr.* = try arena.dupe(u8, key);
            }
            slot.value_ptr.* = value;
        }
    }
}

test "balloon per-image overrides keep independent coordinates, channels and resource stems" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const fields = try parse(pool.allocator(),
        \\charset,UTF-8
        \\name,雨, ときどき晴れ
        \\homeurl,https://example.org/雨/
        \\origin.x,20
        \\origin.y,20
        \\font.name,ＭＳ ゴシック
        \\font.color.r,120
        \\font.color.b,60
        \\arrow.filename,Arrows/細
    , "\u{feff}Origin.Y,40\r\n\tORIGIN.y , --4\t\rfont.color.B,42\nArrow.Filename,Parts\\Wide");
    try testing.expectEqualStrings("雨, ときどき晴れ", fields.get("name").?);
    try testing.expectEqualStrings("https://example.org/雨/", fields.get("homeurl").?);
    try testing.expectEqualStrings("20", fields.get("origin.x").?);
    try testing.expectEqualStrings("--4", fields.get("origin.y").?);
    try testing.expectEqualStrings("ＭＳ ゴシック", fields.get("font.name").?);
    try testing.expectEqualStrings("120", fields.get("font.color.r").?);
    try testing.expectEqualStrings("42", fields.get("font.color.b").?);
    try testing.expectEqualStrings("Arrows/細", fields.base.get("arrow.filename").?);
    try testing.expectEqualStrings("Parts\\Wide", fields.local.get("arrow.filename").?);
}

test "sidecars cannot replace package metadata, mouse cursors or transparency policy" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const fields = try parse(pool.allocator(), "\u{feff}name,雪\nuse_self_alpha,full\ncursor.style,square\ncursor,Hand.cur",
        \\NAME,別名
        \\charset,Shift_JIS
        \\dpi,72
        \\recommended.ghost.path,../other
        \\readme.charset,CP932
        \\Cursor,Other.cur
        \\MouseCursor.Arrow,../other.cur
        \\USE_SELF_ALPHA,0
        \\use_input_alpha,1
        \\paint_transparent_region_black,1
        \\Overlay_Outside_Balloon,1
        \\Cursor.Style,underline
        \\windowposition.x,top
    );
    try testing.expectEqualStrings("雪", fields.get("name").?);
    try testing.expectEqualStrings("full", fields.get("use_self_alpha").?);
    try testing.expectEqualStrings("Hand.cur", fields.get("cursor").?);
    for ([_]Bytes{ "charset", "dpi", "recommended.ghost.path", "readme.charset", "mousecursor.arrow", "use_input_alpha", "paint_transparent_region_black", "overlay_outside_balloon" }) |key| {
        try testing.expect(fields.get(key) == null);
    }
    try testing.expectEqualStrings("underline", fields.get("cursor.style").?);
    try testing.expectEqualStrings("top", fields.get("windowposition.x").?);
}

test "blank or malformed sidecar records do not clear inherited settings" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const fields = try parse(pool.allocator(), "font.height,14",
        \\ // font.height,22
        \\#font.height,33
        \\font.height,
        \\font.height
        \\,45
        \\font height,70
        \\validrect.bottom,-15
    );
    try testing.expectEqualStrings("14", fields.get("font.height").?);
    try testing.expectEqualStrings("-15", fields.get("validrect.bottom").?);
    try testing.expect(fields.get("") == null);
    try testing.expect(fields.get("font height") == null);
}

test "invalid UTF-8, embedded terminators and oversized fields cannot reach consumers" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try testing.expectError(error.InvalidUtf8, parse(a, "name,\xc0\x80", ""));
    try testing.expectError(error.InvalidBalloonDescriptor, parse(a, "", "font.name,Arial\x00Black"));
    try testing.expectError(error.InvalidBalloonDescriptor, parse(a, "marker.filename,icon\x00/../../part", ""));
    try testing.expectError(error.InvalidBalloonDescriptor, parse(a, "", "font.name," ++ @as([65536]u8, @splat('x'))));
    try testing.expectError(error.InvalidBalloonDescriptor, parse(a, @as([257]u8, @splat('A')) ++ ",x", ""));
}

test "unsafe part stems are rejected in either descriptor before any suffix is added" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try testing.expectError(error.UnsafeBalloonPath, parse(a, "arrow.filename,../Arrows", ""));
    try testing.expectError(error.UnsafeBalloonPath, parse(a, "", "Marker.Filename,parts\\..\\mark"));
    try testing.expectError(error.UnsafeBalloonPath, parse(a, "", "clickwaitmarker.filename,C:\\Windows\\icon"));
    try testing.expectError(error.UnsafeBalloonPath, parse(a, "onlinemarker.filename,/tmp/net", ""));
}

test "boolean flags distinguish explicit false from missing or malformed values" {
    try testing.expect(boolean("1", false));
    try testing.expect(boolean(" TrUE\t", false));
    try testing.expect(!boolean("0", true));
    try testing.expect(!boolean("FALSE", true));
    try testing.expect(boolean(null, true));
    try testing.expect(boolean("", true));
    try testing.expect(!boolean("1,0", false));
    try testing.expect(boolean("-1", true));
}
