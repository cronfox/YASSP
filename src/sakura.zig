const std = @import("std");
const catalog = @import("sakura/catalog.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Token = struct {
    kind: enum { text, command, variable, unknown },
    offset: usize,
    raw: Bytes,
    name: Bytes = "",
    args: []const Bytes = &.{},
    text: Bytes = "",
    legacy_choice: bool = false,
    // Fits in Token's existing alignment padding on 64-bit platforms.
    animation_id: u32 = 0,
    has_animation_id: bool = false,

    /// Only a single, unquoted decimal \i argument is eligible. A miss must
    /// still use the ordinary command path (names, options, escaped fields).
    pub fn numericAnimation(self: *const Token) ?u32 {
        return if (self.has_animation_id) self.animation_id else null;
    }

    /// Options remain in args in source order. Repeated names are significant.
    pub fn options(self: *const Token) Options {
        const first = self.optionStart() orelse return .{ .remaining = &.{} };
        return .{ .remaining = self.args[@min(self.args.len, first)..] };
    }

    // Earliest named-option slot, after the command path and its positional
    // arguments. In particular, ReferenceN and script: data are never options.
    fn optionStart(self: *const Token) ?usize {
        const a = self.args;
        if (self.kind != .command or a.len < 2) return null;
        if (is(self.name, "b")) return 1;
        if (is(self.name, "_b")) return if (is(a[1], "inline")) 2 else 3;
        if (!is(self.name, "!")) return null;
        const verb = a[0];
        const subject = a[1];
        if (oneOf(verb, &.{ "move", "moveasync", "updateother", "vanishbymyself" })) return 1;
        if (is(verb, "set")) {
            if (oneOf(subject, &.{ "wallpaper", "trayballoon" })) return 2;
            if (is(subject, "tasktrayicon")) return if (a.len > 2 and is(a[2], "--reset")) 2 else 3;
            if (oneOf(subject, &.{ "alpha", "scaling" })) return 3;
        } else if (is(verb, "open")) {
            if (is(subject, "communicatebox")) return 2;
            if (oneOf(subject, &.{ "inputbox", "passwordinput", "textareabox", "sliderinput", "dateinput", "timeinput", "ipinput", "dialog" })) return 3;
        } else if (is(verb, "execute")) {
            if (oneOf(subject, &.{ "ping", "nslookup", "schedule-add", "schedule-get", "dumpballoon", "dumpsurface" })) return 2;
            if (oneOf(subject, &.{ "extractarchive", "compressarchive" })) return 4;
            if (oneOf(subject, &.{
                "http-get", "http-post",       "http-head", "http-put",  "http-delete", "http-patch", "http-options",
                "rss-get",  "rss-post",        "ical-get",  "ical-post", "whois-get",   "rdap-get",   "websocket",
                "network",  "schedule-delete", "filewatch",
            })) return 3;
        } else if (is(verb, "sound") and oneOf(subject, &.{ "play", "load", "option" })) {
            return 3;
        } else if (is(verb, "change") and oneOf(subject, &.{ "ghost", "shell" })) {
            return 3;
        } else if (is(verb, "call") and is(subject, "ghost")) {
            return 3;
        }
        return null;
    }
};

pub const Option = struct { name: Bytes, value: ?Bytes };

pub const Options = struct {
    remaining: []const Bytes,

    pub fn next(self: *Options) ?Option {
        while (self.remaining.len != 0) {
            const arg = self.remaining[0];
            self.remaining = self.remaining[1..];
            if (!std.mem.startsWith(u8, arg, "--")) continue;
            const end = std.mem.findScalar(u8, arg, '=') orelse arg.len;
            if (end == 2) continue;
            return .{ .name = arg[2..end], .value = if (end == arg.len) null else arg[end + 1 ..] };
        }
        return null;
    }
};

/// Tokenize only; even script: values and text following \e remain inert data.
/// The source and arena must both outlive the result. Offsets count bytes.
pub fn parse(arena: Allocator, source: Bytes) ![]const Token {
    var parser: Iterator = .{ .source = source, .arena = arena };
    var tokens: std.ArrayList(Token) = .empty;
    while (try parser.advance()) |token| {
        try tokens.append(arena, token);
        // Wait for actual tokens before reserving: a large literal or an
        // escaped block can contain many markers and still be one record.
        if (tokens.items.len == 32 and source.len - parser.pos >= 2048)
            try tokens.ensureTotalCapacityPrecise(arena, tokens.items.len + tokenHint(source[parser.pos..]));
    }
    return tokens.items;
}

// A capacity estimate only. Count possible records and the text runs after
// bracketed arguments, without looking into the grammar or splitting fields.
fn tokenHint(source: Bytes) usize {
    var markers: usize = 0;
    var text: usize = 0;
    for (source[0 .. source.len - 1], source[1..]) |c, next| {
        const plain = next != '\\' and next != '%';
        markers += @intFromBool((c == '\\' and plain) or (c == '%' and variableInitial(next)));
        text += @intFromBool(c == ']' and plain);
    }
    return markers + @min(markers, text) + 8;
}

fn is(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn oneOf(value: Bytes, choices: []const Bytes) bool {
    for (choices) |choice| if (is(value, choice)) return true;
    return false;
}

fn variableInitial(c: u8) bool {
    return std.ascii.isAlphabetic(c) or c == '*' or c == '_';
}

fn identifier(c: u8) bool {
    return std.ascii.isAlphanumeric(c) or c == '_' or c == '-' or c == '.';
}

// Grammar, not command semantics. Only these forms may consume a bracket
// directly after the command, so \0[caption] leaves the caption intact.
const Form = enum { bare, optional, required, short, choice, unknown };

fn form(name: Bytes) Form {
    if (name.len == 1) switch (name[0]) {
        'p', 'b', 's', 'w' => return .short,
        'n', 'c', 'x' => return .optional,
        '!', 'f', 'i', '8', 'j', '&', 'm' => return .required,
        'q' => return .choice,
        else => {},
    };
    if (is(name, "_s") or is(name, "__q") or is(name, "_a") or is(name, "__v")) return .optional;
    for ([_]Bytes{ "_b", "_l", "_w", "__w", "_v", "_u", "_m" }) |required| {
        if (is(name, required)) return .required;
    }
    return if (catalog.classify(name, &.{}) != null) .bare else .unknown;
}

/// Tokenize on demand. A token's args are valid only until the next call;
/// source and arena must both outlive the iterator. Use parse for retention.
pub const Iterator = struct {
    source: Bytes,
    arena: Allocator,
    pos: usize = 0,
    // Unquoted extension content up to this offset already failed to close.
    failed_until: usize = 0,

    literal_marker: ?Bytes = null,
    scratch: [4]Bytes = undefined,
    spare: []Bytes = &.{},

    pub fn next(self: *Iterator) !?Token {
        self.spare = &self.scratch;
        return self.advance();
    }

    inline fn advance(self: *Iterator) !?Token {
        if (self.literal_marker) |marker| return try self.literal(marker);
        const offset = self.pos;
        if (offset == self.source.len) return null;
        if (self.at('\\') and !self.escaped(.text)) {
            if (try self.drawingCommand()) |token| return token;
            const token = try self.command();
            if (is(token.name, "_!") or is(token.name, "_?")) self.literal_marker = token.raw;
            return token;
        }
        if (self.variableStart()) return try self.variable();
        const text = try self.value(.text, null);
        return .{ .kind = .text, .offset = offset, .raw = self.source[offset..self.pos], .text = text };
    }

    // parse consumes stable chunks; next reuses scratch instead. The chunks
    // never move, even when decoded fields allocate in the same arena.
    inline fn smallArgs(self: *Iterator, fields: []const Bytes) ![]const Bytes {
        if (self.spare.len < fields.len) {
            const hint = @min(1024, self.pos / 4, (self.source.len - self.pos) / 8);
            self.spare = try self.arena.alloc(Bytes, @max(fields.len, hint));
        }
        const result = self.spare[0..fields.len];
        @memcpy(result, fields);
        self.spare = self.spare[fields.len..];
        return result;
    }

    // Recognize complete, ordinary drawing commands only. No state changes
    // until the closing bracket: every other spelling goes through command.
    inline fn drawingCommand(self: *Iterator) !?Token {
        const tail = self.source[self.pos..];
        if (tail.len < 5) return null;
        const offset = self.pos;
        if ((tail[1] == 'i' or tail[1] == 'p') and tail[2] == '[') {
            var end: usize = 3;
            var id: u64 = 0;
            while (end < tail.len and end < 13 and std.ascii.isDigit(tail[end])) : (end += 1)
                id = id * 10 + (tail[end] - '0');
            if (end == 3 or end == tail.len or tail[end] != ']' or id > std.math.maxInt(u32)) return null;
            self.pos += end + 1;
            return .{
                .kind = .command,
                .offset = offset,
                .raw = tail[0 .. end + 1],
                .name = tail[1..2],
                .args = try self.smallArgs(&.{tail[3..end]}),
                .animation_id = if (tail[1] == 'i') @intCast(id) else 0,
                .has_animation_id = tail[1] == 'i',
            };
        }
        const font = std.mem.startsWith(u8, tail, "\\f[color,");
        if (!font and !std.mem.startsWith(u8, tail, "\\_l[")) return null;
        var fields: [4]Bytes = undefined;
        var start: usize = if (font) "\\f[color,".len else "\\_l[".len;
        if (font) fields[0] = tail[3..8];
        const count: usize = if (font) 4 else 2;
        const first: usize = if (font) 1 else 0;
        for (first..count) |i| {
            var end = start;
            while (end < tail.len) : (end += 1) switch (tail[end]) {
                ',', ']' => break,
                '\\', '"' => return null,
                else => {},
            };
            if (end == tail.len or (tail[end] == ']') != (i + 1 == count)) return null;
            fields[i] = tail[start..end];
            start = end + 1;
        }
        self.pos += start;
        return .{
            .kind = .command,
            .offset = offset,
            .raw = tail[0..start],
            .name = if (font) tail[1..2] else tail[1..3],
            .args = try self.smallArgs(fields[0..count]),
        };
    }

    fn at(self: *const Iterator, c: u8) bool {
        return self.pos < self.source.len and self.source[self.pos] == c;
    }

    fn variableStart(self: *const Iterator) bool {
        if (!self.at('%') or self.pos + 1 == self.source.len) return false;
        return variableInitial(self.source[self.pos + 1]);
    }

    fn variable(self: *Iterator) !Token {
        const offset = self.pos;
        self.pos += 1;
        const start = self.pos;
        const name = catalog.variablePrefix(self.source[start..]) orelse {
            while (self.pos < self.source.len and identifier(self.source[self.pos])) self.pos += 1;
            return self.extension(offset, self.source[start..self.pos]);
        };
        self.pos += name.len;
        var args: []const Bytes = &.{};
        if (is(name, "property")) {
            if (!self.at('[')) {
                while (self.pos < self.source.len and identifier(self.source[self.pos])) self.pos += 1;
                if (self.pos > start + name.len) return self.extension(offset, self.source[start..self.pos]);
                return error.MissingArguments;
            }
            args = try self.arguments(name, .required, false, null);
            if (args[0].len == 0) return error.MissingArguments;
        }
        return .{ .kind = .variable, .offset = offset, .raw = self.source[offset..self.pos], .name = name, .args = args };
    }

    fn command(self: *Iterator) !Token {
        const offset = self.pos;
        self.pos += 1;
        if (self.pos == self.source.len) return error.DanglingEscape;
        const start = self.pos;
        while (self.pos - start < 2 and self.at('_')) self.pos += 1;
        if (self.pos < self.source.len and !self.at('\\') and !self.at('%') and !self.at('[')) {
            self.pos += 1;
            // Never split a non-ASCII unknown name in the middle of a UTF-8 character.
            while (self.pos < self.source.len and self.source[self.pos] & 0xc0 == 0x80) self.pos += 1;
        }
        const prefix = self.source[start..self.pos];
        const syntax = form(prefix);
        var name = prefix;
        var args: []const Bytes = &.{};
        var legacy_choice = false;
        if (syntax == .short and self.pos < self.source.len and std.ascii.isDigit(self.source[self.pos])) {
            if (is(prefix, "w") and self.at('0')) return error.InvalidWait;
            args = try self.smallArgs(&.{self.source[self.pos..][0..1]});
            self.pos += 1;
        } else {
            if (syntax == .choice) {
                if (self.at('*')) self.pos += 1 else {
                    while (self.pos < self.source.len and std.ascii.isDigit(self.source[self.pos])) self.pos += 1;
                }
            }
            name = self.source[start..self.pos];
            // Bare commands may run directly into English prose. A longer
            // identifier with its own [...] instead denotes an extension.
            // Punctuation commands such as \_? are unambiguous delimiters.
            if (syntax == .unknown or (name.len > 0 and std.ascii.isAlphanumeric(name[name.len - 1]) and
                !std.ascii.isDigit(name[0])))
            {
                var end = self.pos;
                while (end < self.source.len and identifier(self.source[end])) end += 1;
                if (end > self.pos and ((end < self.source.len and self.source[end] == '[') or
                    (syntax != .bare and syntax != .optional)))
                {
                    self.pos = end;
                    return self.extension(offset, self.source[start..end]);
                }
            }
            if (syntax == .unknown) return self.extension(offset, prefix);
            if (syntax != .bare and self.at('[') and !is(prefix, "w")) {
                args = try self.arguments(name, syntax, name.len != prefix.len, &legacy_choice);
            } else if (syntax != .bare and syntax != .optional) {
                return error.MissingArguments;
            }
        }
        return .{
            .kind = if (syntax == .bare or catalog.classify(name, args) != null) .command else .unknown,
            .offset = offset,
            .raw = self.source[offset..self.pos],
            .name = name,
            .args = args,
            .legacy_choice = legacy_choice,
        };
    }

    fn extension(self: *Iterator, offset: usize, name: Bytes) !Token {
        var args: []const Bytes = &.{};
        if (self.at('[')) {
            self.pos += 1;
            const start = self.pos;
            if (try self.extensionCount()) |count| {
                // Only confirmed lists own storage. Decode directly into the
                // exact-sized result, not an arena-backed speculative list.
                const items = try self.arena.alloc(Bytes, count);
                self.pos = start;
                for (items) |*item| {
                    item.* = try self.field(false, null);
                    self.pos += 1; // comma or closing bracket
                }
                args = items;
            }
        }
        return .{ .kind = .unknown, .offset = offset, .raw = self.source[offset..self.pos], .name = name, .args = args };
    }

    const Probe = struct {
        record: ?usize = null,
        inside_quote: ?usize = null,
    };

    // Probe with the normal field grammar, but without decoding or allocating.
    // Remember a synchronization point as we scan, never replay a broken quote
    // as top-level script. A subsequent probe inside the same failed span stops
    // at its first unquoted record instead of probing the entire suffix again.
    fn extensionCount(self: *Iterator) !?usize {
        var probe: Probe = .{};
        var count: usize = 0;
        while (true) {
            const start = self.pos;
            probe.inside_quote = null;
            _ = self.field(false, &probe) catch |err| switch (err) {
                error.NextRecord => return null,
                error.UnclosedQuote => {
                    self.failed_until = start;
                    self.pos = probe.record orelse probe.inside_quote orelse self.pos;
                    return null;
                },
                error.UnclosedArguments, error.InvalidQuote => {
                    self.failed_until = self.pos;
                    if (probe.record) |record| {
                        self.pos = record;
                    } else {
                        while (self.pos < self.source.len) {
                            if (self.escaped(.argument)) {
                                self.pos += 2;
                                continue;
                            }
                            if (self.at('\\') or self.variableStart()) break;
                            self.pos += 1;
                            if (self.source[self.pos - 1] == ']') break;
                        }
                    }
                    return null;
                },
                else => return err,
            };
            count += 1;
            if (self.at(']')) return count;
            self.pos += 1; // comma
        }
    }

    fn arguments(self: *Iterator, name: Bytes, syntax: Form, numbered: bool, legacy_choice: ?*bool) ![]const Bytes {
        self.pos += 1; // [
        const first = try self.field(false, null);
        if (self.at(']')) {
            self.pos += 1;
            if (syntax != .choice) return self.smallArgs(&.{first});
            // The legacy form has [ID][title], not [title,ID].
            if (!self.at('[')) return error.MissingArguments;
            self.pos += 1;
            const title = try self.field(true, null);
            self.pos += 1;
            legacy_choice.?.* = true;
            return self.smallArgs(&.{ first, title });
        }
        if (numbered) return error.InvalidChoice;
        var args: std.ArrayList(Bytes) = .empty;
        try args.append(self.arena, first);
        while (self.at(',')) {
            self.pos += 1;
            // 2025 InputBox examples quote the value, later ones quote the
            // entire field. Do not relax quote handling for arbitrary refs.
            if (is(name, "!") and is(first, "open") and args.items.len >= 2 and
                (is(args.items[1], "communicatebox") or (args.items.len >= 3 and
                    oneOf(args.items[1], &.{ "inputbox", "passwordinput", "textareabox", "dateinput", "timeinput", "ipinput", "sliderinput" }))) and
                std.mem.startsWith(u8, self.source[self.pos..], "--"))
            {
                const start = self.pos;
                var end = start + 2;
                while (end < self.source.len and identifier(self.source[end])) end += 1;
                if (end > start + 2 and std.mem.startsWith(u8, self.source[end..], "=\"")) {
                    self.pos = end + 1;
                    const payload = try self.field(false, null);
                    try args.append(self.arena, try std.mem.concat(self.arena, u8, &.{ self.source[start .. end + 1], payload }));
                    continue;
                }
            }
            try args.append(self.arena, try self.field(false, null));
        }
        self.pos += 1; // ]
        return args.items;
    }

    fn field(self: *Iterator, title: bool, probe: ?*Probe) !Bytes {
        const quoted = self.at('"');
        if (quoted) self.pos += 1;
        const item = try self.value(if (quoted) .quoted else if (title) .title else .argument, probe);
        if (quoted) {
            if (!self.at('"')) return error.UnclosedQuote;
            self.pos += 1;
        }
        if (self.pos == self.source.len) return error.UnclosedArguments;
        if (!self.at(']') and (title or !self.at(','))) return error.InvalidQuote;
        return item;
    }

    const Mode = enum { text, argument, quoted, title };

    fn escaped(self: *const Iterator, mode: Mode) bool {
        if (self.pos + 1 >= self.source.len) return false;
        const following = self.source[self.pos + 1];
        return switch (self.source[self.pos]) {
            '\\' => following == '\\' or following == '%' or (mode != .text and following == ']'),
            '"' => mode == .quoted and following == '"',
            else => false,
        };
    }

    // Leave plain values borrowed; copy only when removing an escape.
    fn value(self: *Iterator, mode: Mode, probe: ?*Probe) !Bytes {
        const start = self.pos;
        var part = start;
        var decoded: std.ArrayList(u8) = .empty;
        while (self.pos < self.source.len) {
            if (self.escaped(mode)) {
                if (probe == null) {
                    try decoded.appendSlice(self.arena, self.source[part..self.pos]);
                    part = self.pos + 1;
                }
                self.pos += 2;
                continue;
            }
            if (probe) |p| {
                const record = self.at('\\') or self.variableStart();
                if (mode == .quoted) {
                    if (p.inside_quote == null) {
                        if (record) p.inside_quote = self.pos;
                        if (self.at(']')) p.inside_quote = self.pos + 1;
                    }
                } else if (record) {
                    if (self.pos < self.failed_until) return error.NextRecord;
                    if (p.record == null) p.record = self.pos;
                }
            }
            if ((mode == .argument or mode == .title) and self.at('"')) return error.InvalidQuote;
            const done = switch (mode) {
                .text => self.at('\\') or self.variableStart(),
                .argument => self.at(',') or self.at(']'),
                .title => self.at(']'),
                .quoted => self.at('"'),
            };
            if (done) break;
            self.pos += 1;
        }
        if (part == start) return self.source[start..self.pos];
        try decoded.appendSlice(self.arena, self.source[part..self.pos]);
        return decoded.items;
    }

    fn literal(self: *Iterator, marker: Bytes) !Token {
        const start = self.pos;
        while (std.mem.findScalarPos(u8, self.source, self.pos, '\\')) |i| {
            if (std.mem.startsWith(u8, self.source[i..], marker)) {
                const body = self.source[start..i];
                if (body.len != 0) {
                    self.pos = i;
                    return .{ .kind = .text, .offset = start, .raw = body, .text = body };
                }
                self.literal_marker = null;
                self.pos = i + marker.len;
                const close = self.source[i..self.pos];
                return .{ .kind = .command, .offset = i, .raw = close, .name = close[1..] };
            }
            self.pos = i + 1;
            if (self.at('\\')) self.pos += 1;
        }
        return error.UnclosedLiteral;
    }
};

const testing = std.testing;

test "escape pairs stay literal; offsets and raw are byte ranges even after decoding" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const source =
        \\桜\\s1\%username 50%\0Hello\nworld\e\1後
    ;
    const tokens = try parse(arena.allocator(), source);
    try testing.expectEqual(8, tokens.len);
    try testing.expectEqual(.text, tokens[0].kind);
    try testing.expectEqualStrings("桜\\s1%username 50%", tokens[0].text);
    try testing.expectEqualStrings("\\0", tokens[1].raw);
    try testing.expectEqualStrings("Hello", tokens[2].text);
    try testing.expectEqualStrings("n", tokens[3].name);
    try testing.expectEqualStrings("world", tokens[4].text);
    try testing.expectEqualStrings("e", tokens[5].name);
    try testing.expectEqualStrings("1", tokens[6].name);
    try testing.expectEqualStrings("後", tokens[7].text);
    var pos: usize = 0;
    for (tokens) |token| {
        try testing.expectEqual(pos, token.offset);
        try testing.expectEqual(source.ptr + pos, token.raw.ptr);
        pos += token.raw.len;
    }
    try testing.expectEqual(source.len, pos);
}

test "dense commands retain their arguments, byte ranges and adjacent text on a bounded arena" {
    const run = "\\p[24]\\i[60342]\\_l[12,38]\\f[color,23,42,0]█";
    const count = 192;
    var source: [run.len * count]u8 = undefined;
    for (0..count) |i| @memcpy(source[i * run.len ..][0..run.len], run);
    var space: [count * (5 * @sizeOf(Token) + 8 * @sizeOf(Bytes)) * 3 / 2]u8 = undefined;
    var pool = std.heap.FixedBufferAllocator.init(&space);
    const tokens = try parse(pool.allocator(), &source);
    try testing.expectEqual(count * 5, tokens.len);
    for (0..count) |i| {
        const group = tokens[i * 5 ..][0..5];
        try testing.expectEqual(i * run.len, group[0].offset);
        try testing.expectEqualStrings("24", group[0].args[0]);
        try testing.expectEqualStrings("60342", group[1].args[0]);
        try testing.expectEqualStrings("38", group[2].args[1]);
        try testing.expectEqualStrings("42", group[3].args[2]);
        try testing.expectEqualStrings("█", group[4].text);
    }
}

test "numeric animations require a single plain decimal field without changing the original argument" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tokens = try parse(arena.allocator(),
        \\\i[00023]\i[4294967295]\i[4294967296]\i[1_0]\i[5,wait]\i["4"]\i[3\]0]\p[5]\i[]\invent[8]
    );
    try testing.expectEqual(10, tokens.len);
    try testing.expectEqualStrings("00023", tokens[0].args[0]);
    try testing.expectEqual(23, tokens[0].numericAnimation().?);
    try testing.expectEqual(4294967295, tokens[1].numericAnimation().?);
    for (tokens[2..]) |*token| try testing.expectEqual(null, token.numericAnimation());
    try testing.expectEqualStrings("1_0", tokens[3].args[0]);
    try testing.expectEqualStrings("wait", tokens[4].args[1]);
    try testing.expectEqualStrings("4", tokens[5].args[0]);
    try testing.expectEqualStrings("3]0", tokens[6].args[0]);
    try testing.expectEqual(.unknown, tokens[9].kind);
}

test "drawing commands fall back on quotes, escaped delimiters, extra fields and extensions" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tokens = try parse(arena.allocator(),
        \\\_l["@-2px",centerx]\f[color,1\]2,3,4]\f[color,1,2,3,4]\f[colored,1,2,3]\_long[1,2]\\i[12]
    );
    try testing.expectEqual(6, tokens.len);
    try testing.expectEqualStrings("@-2px", tokens[0].args[0]);
    try testing.expectEqualStrings("1]2", tokens[1].args[1]);
    try testing.expectEqualStrings("4", tokens[2].args[4]);
    try testing.expectEqual(.unknown, tokens[3].kind);
    try testing.expectEqual(.unknown, tokens[4].kind);
    try testing.expectEqualStrings("\\i[12]", tokens[5].text);
}

test "one-digit shorthands leave adjacent numerals and brackets in the text" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tokens = try parse(arena.allocator(), "\\p23\\s17\\b48\\w10\\0[abc]\\s[-1]\\p[12]");
    try testing.expectEqual(12, tokens.len);
    for ([_]u8{ 'p', 's', 'b', 'w' }, "2141", "3780", 0..) |name, digit, rest, i| {
        const token = tokens[i * 2];
        try testing.expectEqual(.command, token.kind);
        try testing.expectEqualStrings(&.{name}, token.name);
        try testing.expectEqualStrings(&.{digit}, token.args[0]);
        try testing.expectEqualStrings(&.{rest}, tokens[i * 2 + 1].text);
    }
    try testing.expectEqualStrings("[abc]", tokens[9].text);
    try testing.expectEqualStrings("-1", tokens[10].args[0]);
    try testing.expectEqualStrings("12", tokens[11].args[0]);
}

test "empty arguments, quotes, escaped brackets and nested scripts are data" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tokens = try parse(arena.allocator(),
        \\前\![raise,OnTest,,"100,2","a ""quote""",ab\]c,\%day,]\q[その１,"script:\q[その２,script:終]"]\_b["data:image/png;base64,AA==",inline]
    );
    const args = tokens[1].args;
    try testing.expectEqual(8, args.len);
    try testing.expectEqualStrings("", args[2]);
    try testing.expectEqualStrings("100,2", args[3]);
    try testing.expectEqualStrings("a \"quote\"", args[4]);
    try testing.expectEqualStrings("ab]c", args[5]);
    try testing.expectEqualStrings("%day", args[6]);
    try testing.expectEqualStrings("", args[7]);
    try testing.expectEqualStrings("script:\\q[その２,script:終]", tokens[2].args[1]);
    try testing.expectEqualStrings("data:image/png;base64,AA==", tokens[3].args[0]);
}

test "legacy choices keep their serial and both brackets, not the next modern choice" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tokens = try parse(arena.allocator(),
        \\\q[42][A,B]\q12[OnID][はい\]]\q*[7][古い]\q[好き,Like][text]\z
    );
    try testing.expectEqual(6, tokens.len);
    for (tokens[0..4]) |token| try testing.expectEqual(.command, token.kind);
    try testing.expectEqualStrings("42", tokens[0].args[0]);
    try testing.expectEqualStrings("A,B", tokens[0].args[1]);
    try testing.expectEqualStrings("q12", tokens[1].name);
    try testing.expectEqualStrings("はい]", tokens[1].args[1]);
    try testing.expectEqualStrings("q*", tokens[2].name);
    try testing.expectEqualStrings("好き", tokens[3].args[0]);
    try testing.expectEqualStrings("Like", tokens[3].args[1]);
    try testing.expectEqualStrings("[text]", tokens[4].text);
}

test "bare closing forms do not eat text or require another argument list" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tokens = try parse(arena.allocator(), "\\_a[id]A\\_aZ\\__q[OnX]\\n\\__q\\__v[disable]Y\\__v");
    try testing.expectEqual(10, tokens.len);
    for ([_]usize{ 2, 6, 9 }, [_][]const u8{ "_a", "__q", "__v" }) |index, name| {
        try testing.expectEqual(.command, tokens[index].kind);
        try testing.expectEqualStrings(name, tokens[index].name);
        try testing.expectEqual(0, tokens[index].args.len);
    }
    try testing.expectEqualStrings("Z", tokens[3].text);
    try testing.expectEqualStrings("n", tokens[5].name);
}

test "opaque sections do not tokenize, decode or terminate on escaped delimiters" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tokens = try parse(arena.allocator(), "\\_?\\s[\\\\_?%username\\_!\\_?\\_!\\%\\n\\_!\\e");
    try testing.expectEqual(7, tokens.len);
    try testing.expectEqualStrings("\\s[\\\\_?%username\\_!", tokens[1].text);
    try testing.expectEqualStrings("_?", tokens[2].name);
    try testing.expectEqualStrings("\\%\\n", tokens[4].text);
    try testing.expectEqualStrings("_!", tokens[5].name);
    try testing.expectEqualStrings("e", tokens[6].name);
}

test "literal punctuation markers cannot be the prefix of a bracketed extension" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tokens = try parse(arena.allocator(), "\\_?word[1]\\e\\_?\\_!\\_!\\e");
    try testing.expectEqual(6, tokens.len);
    try testing.expectEqualStrings("_?", tokens[0].name);
    try testing.expectEqualStrings("word[1]\\e", tokens[1].text);
    try testing.expectEqualStrings("_!", tokens[4].name);
    try testing.expectEqualStrings("e", tokens[5].name);
}

test "adjacent punctuation, optional lists and case-sensitive tags have separate boundaries" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tokens = try parse(arena.allocator(),
        \\\h\u\4\5\6\7\-\+\_+\*\8[a.wav]\_v[b.wav]\_V\_s[0,2]\x[noclear]\n[half]\c[line,1]\C\__t\__c\&[amp]\_u[0x22EE]\_m[0x41]\m[WM_CLOSE,0,0]
    );
    const names = [_]Bytes{
        "h", "u", "4", "5", "6", "7", "-", "+", "_+", "*", "8", "_v", "_V", "_s", "x", "n", "c", "C", "__t", "__c", "&", "_u", "_m", "m",
    };
    try testing.expectEqual(names.len, tokens.len);
    for (names, tokens) |name, token| {
        try testing.expectEqualStrings(name, token.name);
        try testing.expectEqual(.command, token.kind);
    }
    try testing.expectEqualStrings("2", tokens[13].args[1]);
    try testing.expectEqualStrings("WM_CLOSE", tokens[23].args[0]);
}

test "variable names are longest prefixes, property takes a bracketed argument" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tokens = try parse(arena.allocator(), "%selfname2x%selfname%m?%*%property[system.monitor.index(0).rect]%month[1]");
    try testing.expectEqual(8, tokens.len);
    try testing.expectEqualStrings("selfname2", tokens[0].name);
    try testing.expectEqualStrings("x", tokens[1].text);
    for (tokens[2..7], [_][]const u8{ "selfname", "m?", "*", "property", "month" }) |token, name| {
        try testing.expectEqual(.variable, token.kind);
        try testing.expectEqualStrings(name, token.name);
    }
    try testing.expectEqualStrings("system.monitor.index(0).rect", tokens[5].args[0]);
    try testing.expectEqualStrings("[1]", tokens[7].text);
}

test "named options preserve duplicates, bare flags and values containing equals" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tokens = try parse(arena.allocator(), "\\![execute,http-get,url,--param=a=1,--nodescript,--param=]");
    var opts = tokens[0].options();
    const first = opts.next().?;
    try testing.expectEqualStrings("param", first.name);
    try testing.expectEqualStrings("a=1", first.value.?);
    const flag = opts.next().?;
    try testing.expectEqualStrings("nodescript", flag.name);
    try testing.expectEqual(null, flag.value);
    try testing.expectEqualStrings("", opts.next().?.value.?);
    try testing.expectEqual(null, opts.next());
}

test "extensions retain unknown names and arguments rather than matching the first letter" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tokens = try parse(arena.allocator(), "\\future[1,2]\\unknown[x]\\![execute,future-action,y]\\f[future,true]%novel\\q23suffix[x]\\e");
    try testing.expectEqual(7, tokens.len);
    for (tokens[0..6]) |token| try testing.expectEqual(.unknown, token.kind);
    try testing.expectEqualStrings("future", tokens[0].name);
    try testing.expectEqualStrings("2", tokens[0].args[1]);
    try testing.expectEqualStrings("unknown", tokens[1].name);
    try testing.expectEqualStrings("future-action", tokens[2].args[1]);
    try testing.expectEqualStrings("novel", tokens[4].name);
    try testing.expectEqualStrings("q23suffix", tokens[5].name);
    try testing.expectEqual(.command, tokens[6].kind);
}

test "an unterminated extension cannot consume later records or conceal a malformed command" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    const tokens = try parse(alloc, "\\future[\"oops]\\0Hello\\e");
    try testing.expectEqual(4, tokens.len);
    try testing.expectEqual(.unknown, tokens[0].kind);
    try testing.expectEqualStrings("\\future[\"oops]", tokens[0].raw);
    try testing.expectEqualStrings("0", tokens[1].name);
    try testing.expectEqualStrings("Hello", tokens[2].text);
    try testing.expectEqualStrings("e", tokens[3].name);
    try testing.expectError(error.UnclosedArguments, parse(alloc, "%extra[\"a\\]b]\\s["));
    const missing = try parse(alloc, "\\future[value%day\\e");
    try testing.expectEqualStrings("\\future[value", missing[0].raw);
    try testing.expectEqual(.variable, missing[1].kind);
    try testing.expectEqualStrings("e", missing[2].name);
    const valid = try parse(alloc, "\\future[\"a]\\n\",b]\\0");
    try testing.expectEqualStrings("a]\\n", valid[0].args[0]);
}

test "malformed extensions keep completed quoted fields opaque during recovery" {
    var space: [2048]u8 = undefined;
    var pool = std.heap.FixedBufferAllocator.init(&space);
    const tokens = try parse(pool.allocator(),
        \\\future["\w0",a"b]\future["foo""\w0]bar",bad"quote]\e
    );
    try testing.expectEqual(3, tokens.len);
    try testing.expectEqualStrings("\\future[\"\\w0\",a\"b]", tokens[0].raw);
    try testing.expectEqualStrings("\\future[\"foo\"\"\\w0]bar\",bad\"quote]", tokens[1].raw);
    try testing.expectEqualStrings("e", tokens[2].name);
}

test "a run of unterminated extension lists fits a linear token budget" {
    const count = 256;
    const fragment = "\\future[a,b,c,";
    var source: [fragment.len * count + 2]u8 = undefined;
    for (0..count) |i| @memcpy(source[i * fragment.len ..][0..fragment.len], fragment);
    @memcpy(source[count * fragment.len ..], "\\e");
    var space: [count * @sizeOf(Token) * 3]u8 = undefined;
    var pool = std.heap.FixedBufferAllocator.init(&space);
    const tokens = try parse(pool.allocator(), &source);
    try testing.expectEqual(count + 1, tokens.len);
    for (tokens[0..count]) |token| {
        try testing.expectEqual(.unknown, token.kind);
        try testing.expectEqualStrings(fragment, token.raw);
    }
    try testing.expectEqualStrings("e", tokens[count].name);
}

test "valid extension arguments keep paths, command-like data and escaped delimiters" {
    var space: [2048]u8 = undefined;
    var pool = std.heap.FixedBufferAllocator.init(&space);
    const tokens = try parse(pool.allocator(),
        \\\future[C:\path,\w0,%day,"\e]a""b",x\]y]\e
    );
    try testing.expectEqual(2, tokens.len);
    try testing.expectEqual(5, tokens[0].args.len);
    for (tokens[0].args, [_]Bytes{ "C:\\path", "\\w0", "%day", "\\e]a\"b", "x]y" }) |arg, expected| {
        try testing.expectEqualStrings(expected, arg);
    }
    try testing.expectEqualStrings("e", tokens[1].name);
}

test "double quotes must delimit whole fields, not interrupt unquoted ones" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try testing.expectError(error.InvalidQuote, parse(alloc, "\\![raise,OnTest,a\"b]"));
    try testing.expectError(error.InvalidQuote, parse(alloc, "\\q[OnID][un\"quoted]"));
    const tokens = try parse(alloc, "\"text\"\\![open,sliderinput,ID,\"--text=50,0,100\"]\\![raise,OnTest,\"a\"\"b\"]");
    try testing.expectEqualStrings("\"text\"", tokens[0].text);
    var options = tokens[1].options();
    try testing.expectEqualStrings("50,0,100", options.next().?.value.?);
    try testing.expectEqualStrings("a\"b", tokens[2].args[2]);
}

test "option-like positional fields remain literal, including arbitrary event references" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const tokens = try parse(arena.allocator(),
        \\\![raise,OnTest,--flag,--time=2]\![notify,OnTest,--wait]\q[--label,--ID]\![set,property,my.key,--literal]\![execute,http-get,--url,--sync]\_b[--file,inline,--option=opaque]\![call,ghost,--name,--option=raise-event]\![move,--X=3]\b[0,--fallback=4]
    );
    for (tokens[0..4]) |token| {
        var opts = token.options();
        try testing.expectEqual(null, opts.next());
    }
    try testing.expectEqualStrings("--flag", tokens[0].args[2]);
    for (tokens[4..], [_]Bytes{ "sync", "option", "option", "X", "fallback" }) |token, name| {
        var opts = token.options();
        try testing.expectEqualStrings(name, opts.next().?.name);
        try testing.expectEqual(null, opts.next());
    }
}

test "malformed known syntax cannot silently absorb adjacent records" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const alloc = arena.allocator();
    try testing.expectError(error.UnclosedArguments, parse(alloc, "\\s[10"));
    try testing.expectError(error.UnclosedQuote, parse(alloc, "\\![raise,OnX,\"bad]"));
    try testing.expectError(error.InvalidQuote, parse(alloc, "\\q[X,\"foo\"x]"));
    try testing.expectError(error.UnclosedLiteral, parse(alloc, "\\_?\\n"));
    try testing.expectError(error.MissingArguments, parse(alloc, "\\q17[OnTest]"));
    try testing.expectError(error.MissingArguments, parse(alloc, "\\_w\\e"));
    try testing.expectError(error.MissingArguments, parse(alloc, "%property"));
    try testing.expectError(error.InvalidWait, parse(alloc, "\\w0"));
}
