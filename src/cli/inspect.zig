const std = @import("std");
const charset = @import("../charset.zig");
const sakura = @import("../sakura.zig");
const catalog = @import("../sakura/catalog.zig");
const protocol = @import("../protocol.zig");
const messages = @import("../protocol/messages.zig");
const discovery = @import("../sstp/discovery.zig");
const updates = @import("../library/updates.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Json = std.json.Stringify;

/// Write one LF-terminated UTF-8 JSON document. Parse before writing so bad
/// input produces no partial document. The caller owns and flushes the writer.
pub fn write(arena: Allocator, command: Bytes, input: Bytes, out: *std.Io.Writer) !void {
    var json: Json = .{ .writer = out };
    if (std.mem.eql(u8, command, "parse-script")) {
        const tokens = try sakura.parse(arena, try scriptText(arena, input));
        try json.beginObject();
        try json.objectField("tokens");
        try json.beginArray();
        for (tokens) |t| {
            const category: ?catalog.Category = switch (t.kind) {
                .command => catalog.classify(t.name, t.args),
                .variable => .environment,
                .text, .unknown => null,
            };
            try json.write(.{
                .kind = t.kind,
                .offset = t.offset,
                .raw = t.raw,
                .name = t.name,
                .category = category,
                .args = t.args,
                .text = t.text,
            });
        }
        try json.endArray();
        try json.endObject();
    } else if (std.mem.eql(u8, command, "parse-message")) {
        const message = try protocol.parse(arena, input);
        const payload = try messages.interpret(arena, message);
        try emit(&json, .{ .message = message, .payload = payload });
    } else if (std.mem.eql(u8, command, "parse-fmo")) {
        try emit(&json, .{ .records = try discovery.parseFmo(arena, input) });
    } else if (std.mem.eql(u8, command, "parse-link")) {
        // Accept a single line from stdin; encoded line breaks are link data.
        const line = std.mem.cutSuffix(u8, input, "\r\n") orelse std.mem.cutSuffix(u8, input, "\n") orelse input;
        try emit(&json, .{ .link = try discovery.parseLink(arena, line) });
    } else {
        const txt = try isUpdatesTxt(command, input);
        const records = if (txt) try updates.parseTxt(arena, input) else try updates.parseDau(arena, input);
        try emit(&json, .{ .version = @as(u8, if (txt) 3 else 2), .records = records });
    }
    try out.writeByte('\n');
}

// Scripts have no descriptor header. A UTF-8 BOM is authoritative; otherwise
// prefer valid UTF-8 and fall back to the legacy Japanese code page.
fn scriptText(arena: Allocator, input: Bytes) !Bytes {
    if (std.mem.cutPrefix(u8, input, "\u{feff}")) |body| return charset.decode(arena, body, "UTF-8");
    if (std.unicode.utf8ValidateSlice(input)) return input;
    return charset.decode(arena, input, "CP932");
}

// The filename overrides sniffing: a v2 path may literally start with "file,".
// For unnamed input, look for v3 markers even after ignored lines. Never retry
// malformed v3 records as v2 paths.
fn isUpdatesTxt(command: Bytes, input: Bytes) !bool {
    if (std.mem.eql(u8, command, "parse-updates.txt")) return true;
    if (std.mem.eql(u8, command, "parse-updates2.dau")) return false;
    if (!std.mem.eql(u8, command, "parse-updates")) return error.UnknownCommand;
    var lines = std.mem.splitScalar(u8, input, '\n');
    while (lines.next()) |line| {
        if (std.mem.startsWith(u8, line, "charset,") or std.mem.startsWith(u8, line, "file,")) return true;
    }
    return false;
}

// Follow std.json's field and tagged-union layout, but preserve arbitrary
// bytes even inside nested payloads without building a second object tree.
fn emit(json: *Json, value: anytype) Json.Error!void {
    switch (@typeInfo(@TypeOf(value))) {
        .@"struct" => |info| {
            try json.beginObject();
            inline for (info.field_names) |name| {
                try json.objectField(name);
                try emit(json, @field(value, name));
            }
            try json.endObject();
        },
        .@"union" => {
            try json.beginObject();
            try json.objectField(@tagName(value));
            switch (value) {
                inline else => |payload| try emit(json, payload),
            }
            try json.endObject();
        },
        .optional => if (value) |v| try emit(json, v) else try json.write(null),
        inline .pointer, .array => |info| {
            if (info.child == u8) {
                const bytes: Bytes = value[0..];
                if (!std.unicode.utf8ValidateSlice(bytes)) {
                    return json.print("{{\"hex\":\"{x}\"}}", .{bytes});
                }
                try json.beginWriteRaw();
                try Json.encodeJsonString(bytes, json.options, json.writer);
                json.endWriteRaw();
            } else {
                try json.beginArray();
                for (value) |item| try emit(json, item);
                try json.endArray();
            }
        },
        .void => try json.write(null),
        else => try json.write(value),
    }
}

test "inspect: distinguish raw bytes, valid UTF-8 controls, empty and missing values" {
    const Entry = union(enum) { value: ?Bytes };
    const entries: []const Entry = &.{
        .{ .value = "\x00\x81\xff" },
        .{ .value = "雪\n\"" },
        .{ .value = "" },
        .{ .value = null },
    };
    var buf: [128]u8 = undefined;
    var out = std.Io.Writer.fixed(&buf);
    var json: Json = .{ .writer = &out };
    try emit(&json, .{ .entries = entries });
    try std.testing.expectEqualStrings(
        \\{"entries":[{"value":{"hex":"0081ff"}},{"value":"雪\n\""},{"value":""},{"value":null}]}
    , out.buffered());
}

fn inspect(arena: Allocator, command: Bytes, input: Bytes) !std.json.ObjectMap {
    var out: std.Io.Writer.Allocating = .init(arena);
    try write(arena, command, input, &out.writer);
    const bytes = out.written();
    try std.testing.expect(std.mem.endsWith(u8, bytes, "\n"));
    try std.testing.expectEqual(1, std.mem.countScalar(u8, bytes, '\n'));
    return (try std.json.parseFromSliceLeaky(std.json.Value, arena, bytes, .{})).object;
}

test "inspect: script prose is not a descriptor charset declaration" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]Bytes{ "charset,hello\\e", "\u{feff}charset,hello\\e" }) |input| {
        const obj = try inspect(arena.allocator(), "parse-script", input);
        const tokens = obj.get("tokens").?.array.items;
        try std.testing.expectEqualStrings("charset,hello", tokens[0].object.get("text").?.string);
        try std.testing.expectEqualStrings("e", tokens[1].object.get("name").?.string);
    }
    var out = std.Io.Writer.fixed(&.{});
    try std.testing.expectError(error.InvalidUtf8, write(arena.allocator(), "parse-script", "\u{feff}\x82\xa0", &out));
}

test "inspect: script offsets refer to decoded UTF-8 and arguments preserve holes and escaped quotes" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const cmd =
        \\\![raise,OnDemo,,"a,b""c",--flag]
    ;
    const obj = try inspect(arena.allocator(), "parse-script", "\x82\xa0" ++ cmd ++ "%selfname");
    const tokens = obj.get("tokens").?.array.items;
    try std.testing.expectEqualStrings("あ", tokens[0].object.get("text").?.string);
    const token = tokens[1].object;
    try std.testing.expectEqual(3, token.get("offset").?.integer);
    try std.testing.expectEqualStrings(cmd, token.get("raw").?.string);
    try std.testing.expectEqualStrings("command", token.get("kind").?.string);
    try std.testing.expectEqualStrings("!", token.get("name").?.string);
    try std.testing.expectEqualStrings("event", token.get("category").?.string);
    const args = token.get("args").?.array.items;
    try std.testing.expectEqualStrings("", args[2].string);
    try std.testing.expectEqualStrings("a,b\"c", args[3].string);
    try std.testing.expectEqualStrings("--flag", args[4].string);
    try std.testing.expectEqualStrings("environment", tokens[2].object.get("category").?.string);
}

test "inspect: preserve duplicate wire headers and typed arguments in order without transcoding" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const obj = try inspect(arena.allocator(), "parse-message", "EXECUTE SAORI/1.0\r\n" ++
        "Argument2: \x82\xa0\r\nArgument0: \r\nArgument2: 雪\r\n\r\n");
    const headers = obj.get("message").?.object.get("headers").?.array.items;
    const args = obj.get("payload").?.object.get("saori_execute").?.object.get("arguments").?.array.items;
    for ([_][]const std.json.Value{ headers, args }) |values| {
        try std.testing.expectEqualStrings("82a0", values[0].object.get("value").?.object.get("hex").?.string);
        try std.testing.expectEqualStrings("", values[1].object.get("value").?.string);
        try std.testing.expectEqualStrings("雪", values[2].object.get("value").?.string);
    }
    try std.testing.expectEqual(2, args[0].object.get("index").?.integer);
}

test "inspect: FMO legacy bytes and link escaped delimiters survive JSON" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const data = "\x00\x00\x01\x00" ++ "0123456789abcdef0123456789abcdef.vendor.name\x01\x82\xa0\r\n\x00";
    var fmo: [65536]u8 = undefined;
    @memcpy(fmo[0..data.len], data);
    const mapping = try inspect(arena.allocator(), "parse-fmo", &fmo);
    const record = mapping.get("records").?.array.items[0].object;
    try std.testing.expectEqualStrings("vendor.name", record.get("key").?.string);
    try std.testing.expectEqualStrings("82a0", record.get("value").?.object.get("hex").?.string);
    const obj = try inspect(arena.allocator(), "parse-link", "x-ukagaka-link:type=event&ghost=%E9%9B%AA&info=%22a%26b%22%0A\r\n");
    const event = obj.get("link").?.object.get("event").?.object;
    try std.testing.expectEqualStrings("雪", event.get("ghost").?.string);
    try std.testing.expectEqualStrings("\"a&b\"\n", event.get("info").?.string);
}

test "inspect: a file, path prefix is data in updates2.dau but a record marker in updates.txt" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const input = "file,x\x01deadbeefdeadbeefdeadbeefdeadbeef\x01\r\n";
    const a = arena.allocator();
    const dau = try inspect(a, "parse-updates2.dau", input);
    try std.testing.expectEqualStrings("file,x", dau.get("records").?.array.items[0].object.get("path").?.string);
    const txt = try inspect(a, "parse-updates", "ignored\r\n" ++ input);
    try std.testing.expectEqual(3, txt.get("version").?.integer);
    try std.testing.expectEqualStrings("x", txt.get("records").?.array.items[0].object.get("path").?.string);
    var out = std.Io.Writer.fixed(&.{});
    try std.testing.expectError(error.UnsafePath, write(a, "parse-updates", "file,../" ++ input, &out));
}
