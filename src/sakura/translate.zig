const std = @import("std");
const t = @import("../live_types.zig");
const sakura = @import("../sakura.zig");
const reply = @import("../shiori/reply.zig");
const Word = @import("../shiori/events.zig").Word;
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const testing = std.testing;
const eql = std.mem.eql;

fn decimal(buf: *[32]u8, number: u64) Bytes {
    return std.fmt.bufPrint(buf, "{d}", .{number}) catch unreachable;
}

const Variable = struct {
    offset: usize,
    end: usize,
    name: Bytes,
    property: ?Bytes,
    word: ?Word,
    before: enum { other, bare_command, separate, variable },
};

fn valueOf(a: Allocator, variable: Variable, ctx: t.Variables, buf: *[32]u8) !?Bytes {
    const name = variable.name;
    if (eql(u8, name, "username")) return try ctx.currentUsername(a);
    inline for (.{ "selfname", "selfname2", "friendname", "keroname", "lastghostname", "lastobjectname" }) |key| {
        if (eql(u8, name, key)) return @field(ctx, key);
    }
    inline for (.{ "month", "day", "hour", "minute", "second" }) |key| {
        if (eql(u8, name, key)) return decimal(buf, @field(ctx, key));
    }
    if (eql(u8, name, "screenwidth")) return decimal(buf, ctx.screen_width);
    if (eql(u8, name, "screenheight")) return decimal(buf, ctx.screen_height);
    if (eql(u8, name, "exh")) return decimal(buf, ctx.elapsed_ms / std.time.ms_per_hour);
    // These two joke variables explicitly request an incorrect time.
    if (eql(u8, name, "wronghour")) return decimal(buf, (ctx.hour + 1) % 24);
    if (eql(u8, name, "et")) return std.fmt.bufPrint(buf, "{d}時間", .{ctx.elapsed_ms / std.time.ms_per_hour + 1}) catch unreachable;

    const key = variable.property orelse return null;
    return try @import("../session/properties.zig").expandValue(a, ctx, key, buf) orelse "";
}

fn append(a: Allocator, out: *std.ArrayList(u8), bytes: Bytes) !void {
    // Repeated references to a large property must not amplify a small script
    // into an unbounded allocation before the transport checks its frame size.
    if (bytes.len > @import("../ipc.zig").max_payload - out.items.len) return error.FrameTooLarge;
    try out.appendSlice(a, bytes);
}

pub fn appendText(a: Allocator, out: *std.ArrayList(u8), value: Bytes) !void {
    var start: usize = 0;
    while (std.mem.findAnyPos(u8, value, start, "\\%\r\n\x00")) |index| {
        try append(a, out, value[start..index]);
        switch (value[index]) {
            '\\' => try append(a, out, "\\\\"),
            '%' => try append(a, out, "\\%"),
            else => try append(a, out, " "), // SHIORI references are single-line.
        }
        start = index + 1;
    }
    try append(a, out, value[start..]);
}

fn barePercent(text: Bytes) bool {
    if (!std.mem.endsWith(u8, text, "%")) return false;
    const prefix = text[0 .. text.len - 1];
    const escapes = prefix.len - std.mem.trimEnd(u8, prefix, "\\").len;
    return escapes % 2 == 0;
}

pub const WordLookup = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, Allocator, Word) anyerror!?Bytes,
    nested: bool = false,
};

// A modern dictionary entry can name another word. Resolve only the
// vocabulary, never parse a reply as a command or a property request.
// SSP stops after five substitutions along any one chain.
fn appendWord(a: Allocator, out: *std.ArrayList(u8), text: Bytes, words: WordLookup, depth: u8) anyerror!void {
    var start: usize = 0;
    if (words.nested and depth < 5) {
        var pos: usize = 0;
        while (std.mem.findScalarPos(u8, text, pos, '%')) |i| {
            pos = i + 1;
            const name = @import("catalog.zig").variablePrefix(text[pos..]) orelse continue;
            const kind = std.meta.stringToEnum(Word, name) orelse continue;
            const value = try words.call(words.context, a, kind) orelse continue;
            try appendText(a, out, text[start..i]);
            try appendWord(a, out, value, words, depth + 1);
            start = pos + name.len;
            pos = start;
        }
    }
    try appendText(a, out, text[start..]);
}

// An identifier and '[' in a word can otherwise swallow a bare command
// (\_q%ms -> \_qAlice[1]), even across adjacent ordinary text or variables.
fn wordBoundary(prefix: Bytes, value: Bytes, suffix: Bytes) bool {
    var i = prefix.len;
    while (i > 0) {
        i -= 1;
        const c = prefix[i];
        if (c == '%' or c == '\\') {
            // Ordinary words after a newline or scope need no synthetic
            // tags in OnTranslate. A following variable can still add '['.
            for ([_]Bytes{ value, suffix }) |part| {
                for (part) |next| {
                    if (next == '[' or next == '%') return true;
                    if (!std.ascii.isAlphanumeric(next) and next != '_' and next != '-' and next != '.') return false;
                }
            }
            return false;
        }
        if (!std.ascii.isAlphanumeric(c) and c != '_' and c != '-' and c != '.') break;
    }
    return false;
}

/// Expand text tokens once, before translation. The result borrows script or
/// lives in the event arena. Reuse the original bytes between substitutions:
/// decoded command arguments and literal regions must never be reinterpreted.
pub fn expand(a: Allocator, script: Bytes, ctx: t.Variables) !Bytes {
    return expandWithWords(a, script, ctx, null);
}

pub fn expandWithWords(a: Allocator, script: Bytes, ctx: t.Variables, words: ?WordLookup) !Bytes {
    if (std.mem.findScalar(u8, script, '%') == null) return script;
    // Validate the entire script before invoking Word or property callbacks.
    // Only substitutions and their left boundaries need to survive this pass.
    var iter: sakura.Iterator = .{ .source = script, .arena = a };
    var variables: std.ArrayList(Variable) = .empty;
    var before: @FieldType(Variable, "before") = .other;
    var lookup = words != null;
    while (try iter.next()) |token| {
        if (lookup and token.kind == .command) {
            if (eql(u8, token.name, "e") or eql(u8, token.name, "z")) {
                while (try iter.next() != null) {}
                break;
            }
            // A Word reply may have downgraded the script. The player then
            // ignores close, so keep expanding ordinary variables.
            if (eql(u8, token.name, "-")) lookup = false;
        }
        if (token.kind == .variable) {
            try variables.append(a, .{
                .offset = token.offset,
                .end = token.offset + token.raw.len,
                .name = token.name,
                .property = if (token.args.len == 1 and eql(u8, token.name, "property")) token.args[0] else null,
                .word = if (lookup) std.meta.stringToEnum(Word, token.name) else null,
                .before = before,
            });
        }
        before = switch (token.kind) {
            .command => if (token.args.len == 0) .bare_command else .other,
            .unknown => if (token.args.len == 0) .separate else .other,
            .text => if (barePercent(token.raw)) .separate else .other,
            .variable => .variable,
        };
    }
    var out: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    var buf: [32]u8 = undefined;
    var after_command = false;
    var word_start: usize = 0;
    for (variables.items) |variable| {
        if (variable.before != .variable) after_command = variable.before == .bare_command;
        const marker = eql(u8, variable.name, "*");
        const word = variable.word;
        const value = if (word) |kind|
            try words.?.call(words.?.context, a, kind) orelse {
                after_command = false;
                continue;
            }
        else if (marker)
            "\\![*]"
        else
            try valueOf(a, variable, ctx, &buf) orelse {
                after_command = false;
                continue;
            };
        if (start == 0 and script.len <= @import("../ipc.zig").max_payload)
            try out.ensureTotalCapacityPrecise(a, script.len);
        try append(a, &out, script[start..variable.offset]);
        start = variable.end;
        // Unknown commands (even \?) can consume a following identifier.
        // Also protect optional arguments and bare '%' from new syntax.
        const next = if (value.len == 0) script[start..] else value;
        if (variable.before == .separate or (word != null and wordBoundary(out.items[word_start..], value, script[start..])) or
            (after_command and std.mem.startsWith(u8, next, "[")))
            try append(a, &out, "\\_?\\_?");
        if (value.len != 0) after_command = false;
        if (marker) {
            try append(a, &out, value);
        } else if (word != null) {
            try appendWord(a, &out, value, words.?, 1);
        } else try appendText(a, &out, value);
        // No raw prefix can cross an isolated word. Avoid rescanning the
        // same text for a run of empty or canceled lookups.
        if (word != null) word_start = out.items.len;
    }
    if (start == 0) return script;
    try append(a, &out, script[start..]);
    return out.items;
}

pub fn flags(a: Allocator, source: t.Event) !?Bytes {
    var communicate = eql(u8, source.id, "OnCommunicate");
    var sstp = false;
    var owned = false;
    var plugin = false;
    var parts = std.mem.tokenizeAny(u8, source.sender_type, ", \t");
    while (parts.next()) |part| {
        if (eql(u8, part, "communicate")) communicate = true;
        if (eql(u8, part, "sstp")) sstp = true;
        if (eql(u8, part, "owned")) owned = true;
        if (eql(u8, part, "plugin")) plugin = true;
    }
    const raw = source.id.len == 0;
    var items: [6]Bytes = undefined;
    var count: usize = 0;
    for ([_]?Bytes{
        if (communicate) "communicate" else null,
        if (sstp and raw) "sstp-send" else null,
        if (sstp and owned) "owned" else null,
        if (sstp and source.external) "remote" else null,
        if (source.notranslate) "notranslate" else null,
        if (plugin) (if (raw) "plugin-script" else "plugin-event") else null,
    }) |item| {
        items[count] = item orelse continue;
        count += 1;
    }
    return switch (count) {
        0 => null,
        1 => items[0],
        else => try std.mem.join(a, ",", items[0..count]),
    };
}

fn joinedRefs(a: Allocator, refs: []const ?Bytes) !Bytes {
    if (refs.len == 0) return "";
    if (refs.len == 1) return refs[0] orelse "";
    var len = refs.len - 1;
    for (refs) |ref| {
        if (ref) |text| len += text.len;
    }
    const result = try a.alloc(u8, len);
    var pos: usize = 0;
    for (refs, 0..) |ref, i| {
        if (i != 0) {
            result[pos] = 1;
            pos += 1;
        }
        if (ref) |text| {
            @memcpy(result[pos..][0..text.len], text);
            pos += text.len;
        }
    }
    return result;
}

pub fn isScript(source: t.Event) bool {
    return !source.notify and !eql(u8, source.id, "OnTranslate") and !reply.isResource(source.id);
}

/// One raw GET only. The session expands the replacement under the reply's
/// security level, without sending it through OnTranslate a second time.
pub fn replacement(a: Allocator, dispatcher: t.Dispatcher, source: t.Event, expanded: Bytes) !?Bytes {
    const options = try flags(a, source);
    const raw = source.id.len == 0;
    const refs = [_]?Bytes{ expanded, options, source.id, if (raw) null else try joinedRefs(a, source.refs) };
    const count: usize = if (!raw) 4 else if (options != null) 2 else 1;
    const answer = dispatcher.send(a, .{
        .id = "OnTranslate",
        .refs = refs[0..count],
        .sender = source.sender,
        .sender_type = source.sender_type,
        .external = source.external,
        .security_origin = source.security_origin,
        .status = source.status,
    }) catch return null;
    if (answer.status != 200) return null;
    const script = answer.script orelse answer.value orelse return null;
    return if (script.len == 0) null else script;
}

test "expand preserves literal regions, raw command arguments and escaped percent" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const input =
        \\緑\0%selfname2\w3%selfname\1%keroname\%username\_!%username\_!\_?%username\_?\![raise,OnName,"%username,a"]%username%unknown\e
    ;
    const want =
        \\緑\0陽\w3陽子\1蛙\%username\_!%username\_!\_?%username\_?\![raise,OnName,"%username,a"]海%unknown\e
    ;
    try testing.expectEqualStrings(want, try expand(arena.allocator(), input, .{
        .username = "海",
        .selfname = "陽子",
        .selfname2 = "陽",
        .keroname = "蛙",
    }));
}

test "sparse variables in dense scripts retain command arguments and literal text through OnTranslate" {
    const run = "\\p[5]\\i[5876]\\_l[12,38]\\f[color,23,42,0]█";
    const end = "\\_?%username\\_?\\![raise,OnValue,%username]";
    const suffix = "%username" ++ end;
    const body_len = run.len * 256;
    var script: [body_len + suffix.len]u8 = undefined;
    for (0..256) |i| @memcpy(script[i * run.len ..][0..run.len], run);
    @memcpy(script[body_len..], suffix);
    var space: [script.len * 2]u8 = undefined;
    var pool = std.heap.FixedBufferAllocator.init(&space);
    var capture: Capture = .{};
    const result = try expand(pool.allocator(), &script, .{ .username = "陽" });
    try testing.expect(try replacement(pool.allocator(), capture.dispatcher(), .{ .id = "OnTalk" }, result) == null);
    const event = try capture.recorded(1, 4);
    try testing.expectEqualStrings(script[0..body_len], event.refs[0].?[0..body_len]);
    try testing.expectEqualStrings("陽" ++ end, event.refs[0].?[body_len..]);
    try testing.expectEqualStrings(event.refs[0].?, result);
}

test "word expansion validates ignored tails before any lookup and honors close boundaries" {
    const Lookup = struct {
        fn call(context: *anyopaque, _: Allocator, _: Word) !?Bytes {
            const count: *usize = @ptrCast(@alignCast(context));
            count.* += 1;
            return "result";
        }
    };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var count: usize = 0;
    const words: WordLookup = .{ .context = &count, .call = Lookup.call };
    try testing.expectError(error.UnclosedArguments, expandWithWords(a, "%ms\\e\\i[", .{}, words));
    try testing.expectEqual(0, count);
    const expanded = try expandWithWords(a, "%ms\\-%ms\\e%hour", .{ .hour = 4 }, words);
    try testing.expectEqualStrings("result\\-%ms\\e4", expanded);
    try testing.expectEqual(1, count);
}

test "expanded names and property data cannot become commands, variables or links" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const data = "\\![raise,OnBad]%*\\";
    const script = try expand(a, "\\0%username%property[user.note]\\_a%keroname\\e", .{
        .username = data,
        .keroname = "[script:evil]",
        .properties = &.{.{ .name = "user.note", .value = "%selfname\\-" }},
    });
    const tokens = try sakura.parse(a, script);
    try testing.expect(tokens.len >= 5);
    try testing.expectEqualStrings("0", tokens[0].name);
    try testing.expectEqualStrings(data ++ "%selfname\\-", tokens[1].text);
    try testing.expectEqualStrings("_a", tokens[2].name);
    try testing.expectEqual(0, tokens[2].args.len);
    try testing.expectEqualStrings("[script:evil]", tokens[tokens.len - 2].text);
    try testing.expectEqualStrings("e", tokens[tokens.len - 1].name);
}

test "empty fields cannot expose following user text to optional command arguments" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const script = try expand(a, "\\__q%selfname%username\\e", .{ .username = "[script:bad]" });
    const tokens = try sakura.parse(a, script);
    try testing.expect(tokens.len >= 3);
    try testing.expectEqual(0, tokens[0].args.len);
    try testing.expectEqualStrings("[script:bad]", tokens[tokens.len - 2].text);
    try testing.expectEqualStrings("\\%海", try expand(a, "\\%%username", .{ .username = "海" }));
}

test "expand uses one context for clock, display, uptime and installation names" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const script = "%property[system.year]/%month/%day %hour:%minute:%second %screenwidth×%screenheight %exh %property[system.os.uptime] %lastghostname:%lastobjectname %*";
    try testing.expectEqualStrings("2026/12/5 4:9:37 1280×960 2 7220 前:殻 \\![*]", try expand(arena.allocator(), script, .{
        .year = 2026,
        .month = 12,
        .day = 5,
        .hour = 4,
        .minute = 9,
        .second = 37,
        .screen_width = 1280,
        .screen_height = 960,
        .elapsed_ms = 7_220_999,
        .lastghostname = "前",
        .lastobjectname = "殻",
    }));
}

const Capture = struct {
    calls: usize = 0,
    event: t.Event = undefined,
    answer: anyerror!t.Answer = .{},

    fn dispatcher(self: *Capture) t.Dispatcher {
        return .{ .context = self, .call = call };
    }

    fn recorded(self: *const Capture, calls: usize, refs: usize) !t.Event {
        try testing.expectEqual(calls, self.calls);
        try testing.expectEqual(refs, self.event.refs.len);
        return self.event;
    }

    fn call(context: *anyopaque, arena: Allocator, event: t.Event) !t.Answer {
        const self: *Capture = @ptrCast(@alignCast(context));
        self.calls += 1;
        self.event = event;
        self.event.refs = try arena.dupe(?Bytes, event.refs);
        return self.answer;
    }
};

test "translate sends one expanded GET with sparse event provenance and returns only its replacement" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const source: t.Event = .{
        .id = "talk",
        .base = "OnBoot",
        .wire = .{ .raw = "source frame" },
        .refs = &.{ null, "a", "", "c", null },
        .sender = "sender",
        .sender_type = "external,sstp,communicate",
        .status = "talking",
        .external = true,
        .security_origin = "sstp://host",
    };
    const result = "\\1%username\\![raise,OnNext]";
    var capture: Capture = .{ .answer = .{ .status = 200, .script = result } };
    try testing.expectEqualStrings(result, (try replacement(arena.allocator(), capture.dispatcher(), source, "\\0海")).?);
    const event = try capture.recorded(1, 4);
    try testing.expectEqualStrings("OnTranslate", event.id);
    try testing.expect(!event.notify and event.external and event.base == null and event.wire == null);
    try testing.expectEqualStrings("sender", event.sender);
    try testing.expectEqualStrings("external,sstp,communicate", event.sender_type);
    try testing.expectEqualStrings("sstp://host", event.security_origin orelse return error.MissingOrigin);
    try testing.expectEqualStrings("talking", event.status);
    try testing.expectEqualStrings("\\0海", event.refs[0] orelse return error.MissingReference);
    try testing.expectEqualStrings("communicate,remote", event.refs[1] orelse return error.MissingReference);
    try testing.expectEqualStrings("talk", event.refs[2] orelse return error.MissingReference);
    try testing.expectEqualStrings("\x01a\x01\x01c\x01", event.refs[3] orelse return error.MissingReference);
}

test "translate omits absent flags and never fabricates an event for a raw script" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    var capture: Capture = .{};
    const a = arena.allocator();
    _ = try replacement(a, capture.dispatcher(), .{ .id = "OnBoot" }, "text");
    const boot = try capture.recorded(1, 4);
    try testing.expectEqual(null, boot.refs[1]);
    try testing.expectEqualStrings("OnBoot", boot.refs[2] orelse return error.MissingReference);
    try testing.expectEqualStrings("", boot.refs[3] orelse return error.MissingReference);
    _ = try replacement(a, capture.dispatcher(), .{ .id = "", .sender_type = "external,sstp", .external = true }, "raw");
    const raw = try capture.recorded(2, 2);
    try testing.expectEqualStrings("sstp-send,remote", raw.refs[1] orelse return error.MissingReference);
    _ = try replacement(a, capture.dispatcher(), .{ .id = "" }, "raw");
    _ = try capture.recorded(3, 1);
}

test "without a dictionary, word tokens are left for the translator" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const result = try expand(pool.allocator(), "%ms%m?%dms %et %wronghour", .{ .hour = 23, .elapsed_ms = 7_200_000 });
    try testing.expectEqualStrings("%ms%m?%dms 3時間 0", result);
}

test "translate keeps expanded original on no replacement, bad status or failed exchange" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]anyerror!t.Answer{
        .{},                                 .{ .status = 200 }, .{ .status = 200, .script = "" },
        .{ .status = 500, .script = "bad" }, error.BrokenPipe,
    }) |answer| {
        var capture: Capture = .{ .answer = answer };
        try testing.expect(try replacement(arena.allocator(), capture.dispatcher(), .{ .id = "OnBoot" }, "海") == null);
        try testing.expectEqual(1, capture.calls);
    }
}

test "word resources, notifications and OnTranslate cannot start another translation" {
    for ([_]t.Event{ .{ .id = "username" }, .{ .id = "\\ms" }, .{ .id = "OnTranslate" }, .{ .id = "OnBoot", .notify = true } }) |source| {
        try testing.expect(!isScript(source));
    }
}
