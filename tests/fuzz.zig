//! Noninteractive replay: zig build fuzz -- [iterations] [seed]
const std = @import("std");
const y = @import("yassp");
const mem = std.mem;
const Allocator = mem.Allocator;
const Bytes = []const u8;
const expect = std.testing.expect;
const same = std.testing.expectEqualDeep;

const Target = enum { script, message, fmo, link, dau, txt, charset, shell, balloon, png };
const Seed = struct { target: Target, data: Bytes, valid: bool = true };
const max_input = 1024;
const scratch_size = 4 * 1024 * 1024;
const digest = "0123456789abcdef0123456789abcdef";
const owner = "ssp_fmo_header_00004468_000f0dea";

// Independent zlib fixtures, one pixel each. The final RGBA seed is missing
// one channel despite a valid CRC and Adler checksum.
fn png(comptime chunks: Bytes) [chunks.len / 2 + 20]u8 {
    @setEvalBranchQuota(3000);
    var bytes: [chunks.len / 2 + 20]u8 = undefined;
    _ = std.fmt.hexToBytes(&bytes, "89504e470d0a1a0a" ++ chunks ++ "0000000049454e44ae426082") catch unreachable;
    return bytes;
}

const corpus = [_]Seed{
    .{ .target = .script, .data = "\\0\\s[12]雪%selfname2\\q[yes,OnChoose]\\e" },
    .{ .target = .script, .data = "\\![raise,OnX,,\"a,b\",--flag,--x=a=b]\\_?\\s[0]\\_?" },
    .{ .target = .script, .data = "%property[system.year]\\q2[OnX][a,b]\\vendor[\\]]" },
    .{ .target = .script, .data = "\\0\\i[3,wait]\\__w[animation,3]\\![anim,stop,3]\\x\\![raise,OnDone]\\e" },
    .{ .target = .script, .data = "\\__q[OnChoice]a\\f[bold,1]雪\\__q\\c[char,1]\\_a[tag]link\\_a\\z" },
    .{ .target = .script, .data = "\\_q\\p[2]\\s[-1]\\![timerraise,120,0,OnTick]\\b[1]\\e" },
    .{ .target = .script, .data = "\\q[\"missing quote]", .valid = false },
    .{ .target = .message, .data = "Get Sentence SHIORI/2.2\r\nEvent: OnBoot\r\nReference1: \x82\xa0\r\n\r\n" },
    .{ .target = .message, .data = "NOTIFY OtherGhostName SHIORI/2.3\r\nGhostEx: 猫\x010\x0110\r\nGhost: fox\r\n\r\n" },
    .{ .target = .message, .data = "SHIORI/2.4 311 Not Enough\r\nSentence: \\0More?\\e\r\n\r\n" },
    .{ .target = .message, .data = "GET String SHIORI/2.5\r\nID: homeurl\r\n\r\n" },
    .{ .target = .message, .data = "GET SHIORI/3.0\r\nID: OnBoot\r\nReference1: \x82\xa0\r\nReference1:\r\n\r\n" },
    .{ .target = .message, .data = "NOTIFY SHIORI/3.0\r\nID: OnClose\r\n\r\n" },
    .{ .target = .message, .data = "SHIORI/3.0 200 OK\r\nValue: \\0Hi\\e\r\nErrorLevel: 1\x012\r\n\r\n" },
    .{ .target = .message, .data = "SEND SSTP/1.4\r\nIfGhost: A\r\nScript: \\e\r\nOption: a,b\r\n\r\n" },
    .{ .target = .message, .data = "NOTIFY SSTP/1.1\r\nEvent: OnTest\r\n\r\n" },
    .{ .target = .message, .data = "EXECUTE SSTP/1.4\r\nCommand: GetProperty[a,,b]\r\n\r\n" },
    .{ .target = .message, .data = "COMMUNICATE SSTP/1.1\r\nSentence: Hi\r\n\r\n" },
    .{ .target = .message, .data = "GIVE SSTP/1.1\r\nDocument: abc\r\n\r\n" },
    .{ .target = .message, .data = "SSTP/1.4 200 OK\r\nContent-Length: 5\r\n\r\na\x00\r\n\xff" },
    .{ .target = .message, .data = "SSTP/1.1 200 OK\r\n\r\ndata\r\n\r\n" },
    .{ .target = .message, .data = "GET PLUGIN/2.0\r\nID: OnMenuExec\r\n\r\n" },
    .{ .target = .message, .data = "NOTIFY PLUGIN/2.0\r\nID: OnX\r\n\r\n" },
    .{ .target = .message, .data = "PLUGIN/2.0 200 OK\r\nEvent: OnX\r\nReference0: a\r\n\r\n" },
    .{ .target = .message, .data = "GET Version SAORI/1.0\r\n\r\n" },
    .{ .target = .message, .data = "EXECUTE SAORI/1.0\r\nArgument18446744073709551616: a\r\n\r\n" },
    .{ .target = .message, .data = "SAORI/1.0 200 OK\r\nResult: ok\r\nValue0: 1\r\n\r\n" },
    .{ .target = .message, .data = "GET Version HEADLINE/2.0\r\n\r\n" },
    .{ .target = .message, .data = "GET Headline HEADLINE/2.0\r\nPath: /\r\n\r\n" },
    .{ .target = .message, .data = "HEADLINE/2.0 200 OK\r\nHeadline: title\x01https://x\r\nHeadline: two\r\n\r\n" },
    .{ .target = .message, .data = "OTHER SSTP/1.1\r\n\r\n" },
    .{ .target = .message, .data = "SSTP/1.4 200 OK\r\nContent-Length: 4\r\n\r\nabc", .valid = false },
    .{ .target = .message, .data = "GET SHIORI/3.0\r\n\r\nextra", .valid = false },
    .{ .target = .fmo, .data = "\x00\x00\x01\x00" ++ owner ++ ".name\x01\x82\xa0\r\n" ++ owner ++ ".hwnd\x0142\r\n\x00stale" },
    .{ .target = .fmo, .data = "\x00\x00\x01\x00short.key\x01value\r\n\x00", .valid = false },
    .{ .target = .fmo, .data = "\x00\x00\x01\x00" ++ owner ++ ".name\x01unterminated\r\n", .valid = false },
    .{ .target = .link, .data = "x-ukagaka-link:type=event&ghost=%E9%9B%AA&info=a%26b+%00" },
    .{ .target = .link, .data = "x-ukagaka-link:type=install&url=https%3A%2F%2Fexample.org%2Fg.nar" },
    .{ .target = .link, .data = "x-ukagaka-link:type=homeurl&url=https%3A%2F%2Fexample.org" },
    .{ .target = .link, .data = "x-ukagaka-link:type=event&ghost=a&info=%ff", .valid = false },
    .{ .target = .dau, .data = "ghost/a%20b\x01" ++ digest ++ "\x01size=10\x01charset=Shift_JIS\r\nshell/\x95\x5c\x01" ++ digest },
    .{ .target = .dau, .data = "../x\x01" ++ digest, .valid = false },
    .{ .target = .txt, .data = "charset,UTF-8\r\nfile,shell/a%20b\x01" ++ digest ++ "\x01size=42\x01\r\n" },
    .{ .target = .txt, .data = "file,%2e%2e/x\x01" ++ digest, .valid = false },
    .{ .target = .txt, .data = "charset,UTF-8\nfile,shell/%82%a0\x01" ++ digest, .valid = false },
    .{ .target = .charset, .data = "\u{feff}charset,UTF-8\r\nname,雪\x00a" },
    .{ .target = .charset, .data = "charset,Shift_JIS\nname,\x82\xa0" },
    .{ .target = .charset, .data = "charset,GB18030\nname,\x90\x30\x81\x30" },
    .{ .target = .charset, .data = "charset,UTF-8\n\x82\xa0" },
    .{ .target = .charset, .data = "charset,Shift_JIS\n//微笑" },
    .{ .target = .charset, .data = "charset,UTF-8\n\x81\x30", .valid = false },
    .{ .target = .shell, .data = "surface2-5,!3\n{\nelement0,base,x.png,0,0\n2interval,always\n2pattern0,1,3-5,overlay,-1,2\n}\nsurface.append2\n{\nname,blink\n}" },
    .{ .target = .shell, .data = "descript\n{\nversion,1\n}\nsurface2\n{\nname,blink\nelement9,overlay,目.png,-2,4,--alpha,90\nanimation4.interval,bind\nanimation4.pattern0,overlay,3,30-50,1,2\n}" },
    .{ .target = .shell, .data = "surface1\n{\nelement0,base,a.png\nelement0,overlay,b.png\n}", .valid = false },
    .{ .target = .shell, .data = "surface0-4294967295\n{\n}\n", .valid = false },
    .{ .target = .balloon, .data = "origin.x,-16\nvalidrect.bottom,-9\narrow0.y,--8\nfont.color.r,42\n" },
    .{ .target = .balloon, .data = "vertical,1\nwordwrappoint.y,-5\nfont.name,ＭＳ ゴシック,Serif\n" },
    .{ .target = .balloon, .data = "marker.filename,..\\sibling\n", .valid = false },
    .{ .target = .balloon, .data = "origin.x,2147483648\n", .valid = false },
    .{ .target = .png, .data = &png("0000000d494844520000000100000001010300000025db56ca00000006504c54450b1621223344869d91420000000274524e53ff55feb695310000000a49444154789c636800000082008177cd72b6") },
    .{ .target = .png, .data = &png("0000000d4948445200000001000000011004000001928be0d70000000d49444154789c6350520a0d050001f200ef79c0e286") },
    .{ .target = .png, .data = &png("0000000d4948445200000001000000010802000000907753de0000000c49444154789c6350327601000114009ac330f8b4") },
    .{ .target = .png, .data = &png("0000000d4948445200000001000000010400000001888946c20000000a49444154789c6350000000220021e3ef670b") },
    .{ .target = .png, .data = &png("0000000d49484452000000010000000108060000001f15c4890000000d49444154789c63503276090500020300ef8ca075e7") },
    .{ .target = .png, .data = &png("0000000d49484452000000010000000108060000001f15c4890000000c49444154789c6350327601000114009ac330f8b4"), .valid = false },
};

fn script(a: Allocator, input: Bytes) !bool {
    const tokens = y.sakura.parse(a, input) catch |err| switch (err) {
        error.MissingArguments, error.InvalidChoice, error.InvalidQuote, error.InvalidWait, error.DanglingEscape, error.UnclosedQuote, error.UnclosedArguments, error.UnclosedLiteral => return false,
        else => return err,
    };
    var cursor: usize = 0;
    for (tokens) |token| {
        try expect(token.offset == cursor and token.raw.len != 0 and token.raw.len <= input.len - cursor);
        try same(input[cursor..][0..token.raw.len], token.raw);
        cursor += token.raw.len;
        switch (token.kind) {
            .variable => try same(token.name, y.catalog.variablePrefix(token.raw[1..]) orelse return error.UnknownVariable),
            .command => try expect(token.raw[0] == '\\' and y.catalog.classify(token.name, token.args) != null),
            .text => try expect(token.text.len <= token.raw.len),
            .unknown => try expect(token.raw[0] == '\\' or token.raw[0] == '%'),
        }
        var options = token.options();
        while (options.next()) |opt| try expect(opt.name.len != 0 and mem.findScalar(u8, opt.name, '=') == null);
    }
    try expect(cursor == input.len);
    if (std.unicode.utf8ValidateSlice(input)) try playback(a, input);
    return true;
}

// Consume the VM's effects as data, never actually contact an engine. Every
// interactive span must still name a live link after partial erasures.
fn playback(a: Allocator, input: Bytes) !void {
    var player = y.player.Player.init(a, 0, 10);
    defer player.deinit();
    try player.start(input, false, 0);
    const now = std.math.maxInt(u64);
    for (0..max_input + 1) |_| {
        if (!player.busy) break;
        if (player.waiting) player.advance(now);
        _ = player.step(now) catch |err| switch (err) {
            error.ScriptLimit => return,
            else => return err,
        };
    } else return error.StuckPlayback;
    for (try player.actors(a)) |actor| {
        try expect(std.unicode.utf8ValidateSlice(actor.text));
        for (actor.spans) |span| {
            try expect(span.start <= span.end and span.end <= actor.text.len);
            try expect(std.unicode.utf8ValidateSlice(actor.text[span.start..span.end]));
            if (span.label) |index| try expect(index < actor.links.len);
        }
    }
}

// Remote suffixes are identifiers, not array offsets. Compare the typed view
// to wire order, including repeated, empty, and unrepresentably large fields.
fn indexed(msg: y.protocol.Message, prefix: Bytes, fields: []const y.messages.Indexed) !void {
    var count: usize = 0;
    for (msg.headers) |h| {
        if (!std.ascii.startsWithIgnoreCase(h.name, prefix)) continue;
        const digits = h.name[prefix.len..];
        if (digits.len == 0 or mem.findNone(u8, digits, "0123456789") != null) continue;
        try expect(count < fields.len);
        const field = fields[count];
        try same(h.name, field.name);
        try same(h.value, field.value);
        try expect(field.index == (std.fmt.parseUnsigned(u64, digits, 10) catch null));
        count += 1;
    }
    try expect(count == fields.len);
}

fn message(a: Allocator, input: Bytes, pristine: bool) !bool {
    // Also feed arbitrary bytes through a *valid* length-delimited envelope;
    // neither the stream scanner nor payload view may stop at embedded NUL.
    const envelope = try a.print("SSTP/1.4 200 OK\r\nContent-Length: {d}\r\n\r\n{s}", .{ input.len, input });
    try expect(try y.protocol.prefixLength(envelope) == envelope.len);
    const binary = try y.messages.interpret(a, try y.protocol.parse(a, envelope));
    try expect(binary == .sstp_response);
    try same(input, binary.sstp_response.body);

    const prefix = y.protocol.prefixLength(input) catch |err| switch (err) {
        error.InvalidHeader, error.InvalidStartLine, error.InvalidContentLength, error.InvalidBody, error.UnknownProtocol, error.UnsupportedVersion => {
            try std.testing.expectError(err, y.protocol.parse(a, input));
            return false;
        },
        else => return err,
    };
    const n = prefix orelse input.len;
    try expect(n <= input.len);
    if (n < input.len) try std.testing.expectError(error.TrailingData, y.protocol.parse(a, input));
    const msg = y.protocol.parse(a, input[0..n]) catch |err| {
        if (err == error.IncompleteMessage and prefix == null) return false;
        return err;
    };
    try expect((msg.method == null) != (msg.status == null));
    if (prefix == null) {
        try expect(msg.protocol == .sstp and msg.status != null and msg.get("Content-Length") == null);
        const terminated = try a.print("{s}\x00", .{input});
        try expect(try y.protocol.prefixLength(terminated) == terminated.len);
        try same(msg, try y.protocol.parse(a, terminated));
    }
    const payload = try y.messages.interpret(a, msg);
    if (pristine) try expect((payload == .other) == mem.eql(u8, msg.method orelse "", "OTHER"));
    if (payload == .other) {
        try same(msg.method orelse return error.MissingMethod, payload.other.method);
    } else {
        try expect(mem.startsWith(u8, @tagName(payload), @tagName(msg.protocol)));
        try expect(mem.endsWith(u8, @tagName(payload), "_response") == (msg.status != null));
    }
    switch (payload) {
        .saori_execute, .saori_version => |v| try indexed(msg, "Argument", v.arguments),
        .saori_response => |v| try indexed(msg, "Value", v.values),
        inline else => |v| if (@hasField(@TypeOf(v), "references")) try indexed(msg, "Reference", v.references),
    }
    if (msg.get("Content-Length")) |length| {
        if (msg.protocol == .sstp) {
            try expect(try std.fmt.parseUnsigned(usize, mem.trim(u8, length, " \t"), 10) == msg.body.len);
            try same(input[n - msg.body.len .. n], msg.body);
        }
    }
    return n == input.len;
}

fn fmo(a: Allocator, input: Bytes) !bool {
    // Mutate only the live prefix, padding to the real shared-memory size.
    const mapping = try a.alloc(u8, y.discovery.fmo_size);
    @memcpy(mapping[0..input.len], input);
    @memset(mapping[input.len..], 0xff);
    const records = y.discovery.parseFmo(a, mapping) catch |err| switch (err) {
        error.InvalidFmoRecord, error.InvalidFmoSize, error.MissingFmoTerminator => return false,
        else => return err,
    };
    var rest: Bytes = mapping[4..];
    for (records) |r| {
        try expect(r.id.len == 32 and r.key.len != 0);
        for ([_]Bytes{ r.id, ".", r.key, "\x01", r.value, "\r\n" }) |part|
            rest = mem.cutPrefix(u8, rest, part) orelse return error.RecordMismatch;
    }
    try expect(rest.len != 0 and rest[0] == 0);
    return true;
}

fn link(a: Allocator, input: Bytes) !bool {
    const parsed = y.discovery.parseLink(a, input) catch |err| switch (err) {
        error.InvalidLink => return false,
        else => return err,
    };
    var out: std.Io.Writer.Allocating = .init(a);
    const w = &out.writer;
    try w.print("x-ukagaka-link:type={s}", .{@tagName(parsed)});
    switch (parsed) {
        .event => |event| {
            try expect(event.ghost.len > 0 and std.unicode.utf8ValidateSlice(event.ghost) and std.unicode.utf8ValidateSlice(event.info));
            try w.writeAll("&ghost=");
            try std.Uri.Component.formatEscaped(.{ .raw = event.ghost }, w);
            try w.writeAll("&info=");
            try std.Uri.Component.formatEscaped(.{ .raw = event.info }, w);
        },
        .install, .homeurl => |url| {
            try expect((try std.Uri.parse(url)).host != null and std.unicode.utf8ValidateSlice(url));
            try w.writeAll("&url=");
            try std.Uri.Component.formatEscaped(.{ .raw = url }, w);
        },
    }
    try same(parsed, try y.discovery.parseLink(a, out.written()));
    return true;
}

fn updates(a: Allocator, input: Bytes, txt: bool) !bool {
    const records = (if (txt) y.updates.parseTxt(a, input) else y.updates.parseDau(a, input)) catch |err| switch (err) {
        error.InvalidField, error.InvalidMd5, error.UnsafePath, error.InvalidEncoding, error.InvalidUtf8, error.UnsupportedCharset => return false,
        else => return err,
    };
    var lines = mem.tokenizeScalar(u8, input, '\n');
    var i: usize = 0;
    while (lines.next()) |line| {
        const raw = mem.cutSuffix(u8, line, "\r") orelse line;
        if (raw.len == 0 or (txt and !mem.startsWith(u8, raw, "file,"))) continue;
        try expect(i < records.len);
        const r = records[i];
        i += 1;
        try same(raw, r.raw);
        try expect(r.md5.len == 32);
        for (r.md5) |byte| try expect(std.ascii.isHex(byte));
        var parts = mem.splitAny(u8, r.path, "/\\");
        while (parts.next()) |part| {
            try expect(part.len != 0 and !mem.eql(u8, part, ".") and !mem.eql(u8, part, ".."));
            try expect(mem.findAny(u8, part, ":\x00") == null);
        }
        var url: std.Io.Writer.Allocating = .init(a);
        try r.url_path.formatPath(&url.writer);
        const wire = std.Uri.percentDecodeInPlace(url.written());
        const label = r.charset orelse if (std.unicode.utf8ValidateSlice(wire)) "UTF-8" else "CP932";
        try expect(std.unicode.utf8ValidateSlice(r.path));
        try same(r.path, try y.charset.decode(a, wire, label));
    }
    try expect(i == records.len);
    return true;
}

fn charset(a: Allocator, input: Bytes) !bool {
    const text = y.charset.text(a, input) catch |err| switch (err) {
        error.InvalidEncoding, error.InvalidUtf8, error.UnsupportedCharset => return false,
        else => return err,
    };
    try expect(std.unicode.utf8ValidateSlice(text));
    for ([_]Bytes{ "UTF-8", "ASCII", "CP932", "GBK", "GB18030", "Big5", "EUC-KR" }) |label| {
        const wire = y.charset.encode(a, text, label) catch |err| switch (err) {
            error.UnrepresentableCharacter => continue,
            else => return err,
        };
        try same(text, try y.charset.decode(a, wire, label));
    }
    return true;
}

fn ordered(items: anytype) !void {
    for (items, 0..) |item, i| if (i > 0) try expect(item.id > items[i - 1].id);
}

fn shell(a: Allocator, input: Bytes, pristine: bool) !bool {
    const model = y.shell.parse(a, &.{.{ .name = "surfaces.txt", .text = input }}, &.{ 0, 1 }) catch |err| switch (err) {
        error.InvalidNumber, error.InvalidSurfaceRange, error.TooManySurfaces, error.DuplicateSurfaceName, error.UnsupportedSerikoVersion, error.SerikoVersionMismatch, error.InvalidElement, error.InvalidScale, error.InvalidPattern, error.InvalidWait, error.MissingInterval, error.MissingPattern, error.DuplicateElement, error.DuplicateAnimation, error.DuplicatePattern => return false,
        else => return err,
    };
    try expect(model.surfaces.contains(0) and model.surfaces.contains(1));
    if (pristine) {
        try expect(model.names.get("blink") == 2 and !model.surfaces.contains(3));
        const surface = model.surfaces.get(2) orelse return error.MissingSurface;
        try expect(surface.elements.len == 1 and surface.animations.len == 1);
        const p = surface.animations[0].patterns[0];
        try expect(p.wait_min_ms == 30 and p.wait_max_ms == 50);
    }
    var it = model.surfaces.iterator();
    while (it.next()) |entry| {
        const s = entry.value_ptr;
        try expect(s.id == entry.key_ptr.*);
        if (s.name) |name| try expect(model.names.get(name) == s.id);
        try ordered(s.elements);
        try ordered(s.animations);
        for (s.elements) |item| try expect(item.method.len != 0 and item.file.len != 0);
        for (s.animations) |anim| {
            try expect(anim.interval.len != 0 and anim.patterns.len > 0);
            try ordered(anim.patterns);
            for (anim.patterns) |p| try expect(p.wait_min_ms <= p.wait_max_ms and p.method.len != 0 and p.target.len != 0);
        }
    }
    return true;
}

fn balloon(a: Allocator, input: Bytes) !bool {
    const fields = y.balloon.descriptor.parse(a, input, "origin.y,6\n") catch |err| switch (err) {
        error.InvalidUtf8, error.InvalidBalloonDescriptor, error.UnsafeBalloonPath, error.TooManyBalloonFields, error.FileTooBig => return false,
        else => return err,
    };
    const geo = y.balloon.geometry.resolve(&fields, 300, 120, null) catch |err| switch (err) {
        error.InvalidBalloonCoordinate => return false,
    };
    const theme = y.balloon.styles.resolve(&fields, .{}) catch |err| switch (err) {
        error.InvalidFontHeight => return false,
    };
    try expect(theme.body.height > 0 and theme.body.height <= 512);
    for ([_]y.balloon.model.Rect{ geo.valid, geo.box }) |r| {
        try expect(0 <= r.left and r.left <= r.right and r.right <= 300);
        try expect(0 <= r.top and r.top <= r.bottom and r.bottom <= 120);
    }
    try expect(geo.origin.x >= geo.valid.left and geo.origin.x <= geo.valid.right);
    try expect(geo.origin.y == std.math.clamp(@as(i32, 6), geo.valid.top, geo.valid.bottom));
    return true;
}

fn roundTrip(a: Allocator, bitmap: y.model.Bitmap) !void {
    const decoded = try y.png.decode(a, try y.png.encode(a, bitmap));
    try expect(decoded.has_alpha);
    try same(bitmap, decoded.bitmap);
}

fn image(a: Allocator, input: Bytes, pristine: bool) !bool {
    const decoded = y.png.decode(a, input) catch |err| switch (err) {
        error.InvalidPng, error.InvalidImageSize, error.UnsupportedAnimatedPng => return false,
        else => return err,
    };
    const b = decoded.bitmap;
    try expect(b.width == mem.readInt(u32, input[16..20], .big) and b.height == mem.readInt(u32, input[20..24], .big));
    try expect(b.width != 0 and b.height != 0 and b.pixels.len == @as(u64, b.width) * b.height);
    if (!decoded.has_alpha) for (b.pixels) |p| try expect(p.a == 255);
    if (pristine) {
        const expected: Bytes = switch (input[25]) {
            0 => "\x22\x22\x22\xff",
            2 => "\x22\x33\x44\xff",
            4 => "\x22\x22\x22\x55",
            else => "\x22\x33\x44\x55",
        };
        try same(expected, @as(Bytes, mem.sliceAsBytes(b.pixels)));
        try expect(decoded.has_alpha == (expected[3] != 255));
    }
    try roundTrip(a, b);
    return true;
}

fn exercise(a: Allocator, target: Target, input: Bytes, pristine: bool) !bool {
    return switch (target) {
        .script => script(a, input),
        .message => message(a, input, pristine),
        .fmo => fmo(a, input),
        .link => link(a, input),
        .dau, .txt => updates(a, input, target == .txt),
        .charset => charset(a, input),
        .shell => shell(a, input, pristine),
        .balloon => balloon(a, input),
        .png => image(a, input, pristine),
    };
}

fn mutate(r: std.Random, seed: Seed, buf: *[max_input]u8) Bytes {
    const src = seed.data;
    const i = r.uintLessThan(usize, src.len);
    const mode = r.int(u3);
    if (mode == 0) {
        const data = buf[0..r.uintAtMost(usize, buf.len)];
        r.bytes(data);
        return data;
    }
    if (mode == 1) return src[0..i];
    if (mode == 2 or mode == 3) {
        const remove = if (mode == 2) r.intRangeAtMost(usize, 1, src.len - i) else 0;
        const insert = if (mode == 3) r.intRangeAtMost(usize, 1, 16) else 0;
        @memcpy(buf[0..i], src[0..i]);
        r.bytes(buf[i..][0..insert]);
        @memcpy(buf[i + insert ..][0 .. src.len - i - remove], src[i + remove ..]);
        return buf[0 .. src.len + insert - remove];
    }
    const out = buf[0..src.len];
    @memcpy(out, src);
    if (seed.target == .png and mode >= 6) {
        // All PNG seeds end with one IDAT then IEND. Reseal IDAT to reach
        // zlib and filter validation rather than always failing the outer CRC.
        const start = mem.find(u8, src, "IDAT").?;
        const end = src.len - 16;
        out[r.intRangeLessThan(usize, start + 4, end)] ^= @as(u8, 1) << r.int(u3);
        mem.writeInt(u32, out[end..][0..4], std.hash.Crc32.hash(out[start..end]), .big);
    } else if (mode == 5) {
        r.bytes(out[i..][0..r.intRangeAtMost(usize, 1, @min(12, src.len - i))]);
    } else {
        out[i] ^= @as(u8, 1) << r.int(u3);
    }
    return out;
}

pub fn main(init: std.process.Init) !void {
    var args = try std.process.Args.Iterator.initAllocator(init.minimal.args, init.gpa);
    defer args.deinit();
    _ = args.skip();
    const iterations = if (args.next()) |n| try std.fmt.parseUnsigned(usize, n, 10) else 4096;
    const cases = try std.math.add(usize, iterations, corpus.len);
    const seed = if (args.next()) |s| try std.fmt.parseUnsigned(u64, s, 0) else 0x5941535350;
    if (args.next() != null) return error.TooManyArguments;
    std.debug.print("fuzz: seed={d} iterations={d} corpus={d}\n", .{ seed, iterations, corpus.len });
    var prng = std.Random.DefaultPrng.init(seed);
    const r = prng.random();
    const scratch = try init.arena.allocator().alloc(u8, scratch_size);
    var buf: [max_input]u8 = undefined;
    var accepted: u64 = 0;
    var rejected: u64 = 0;
    var limited: u64 = 0;
    for (0..cases) |i| {
        const fixed = i < corpus.len;
        const source = corpus[if (fixed) i else r.uintLessThan(usize, corpus.len)];
        const input = if (fixed) source.data else mutate(r, source, &buf);
        errdefer std.debug.print("fuzz: seed={d} case={d} target={s} input={x}\n", .{ seed, i, @tagName(source.target), input });
        var arena = std.heap.FixedBufferAllocator.init(scratch);
        const a = arena.allocator();
        if (!fixed and source.target == .png) {
            const b = try y.model.Bitmap.init(a, r.intRangeAtMost(u32, 1, 16), r.intRangeAtMost(u32, 1, 16));
            r.bytes(mem.sliceAsBytes(b.pixels));
            try roundTrip(a, b);
            arena.reset();
        }
        const ok = exercise(a, source.target, input, fixed and source.valid) catch |err| {
            // A short selector may expand to hundreds of thousands of IDs.
            if (!fixed and source.target == .shell and err == error.OutOfMemory) {
                limited += 1;
                continue;
            }
            return err;
        };
        if (fixed) try expect(ok == source.valid);
        if (ok) accepted += 1 else rejected += 1;
    }
    std.debug.print("fuzz: accepted={d} rejected={d} memory_limited={d}\n", .{ accepted, rejected, limited });
}

// Also expose the same oracles to Zig's coverage-guided fuzzer. Smith.slice's
// replay format prefixes the bytes with a little-endian u32 length.
test "fuzz library parser inputs" {
    const inputs = comptime blk: {
        var inputs: [corpus.len]Bytes = undefined;
        for (corpus, &inputs) |entry, *dest| {
            const n = mem.nativeToLittle(u32, entry.data.len);
            dest.* = mem.toBytes(n) ++ entry.data;
        }
        break :blk inputs;
    };
    const scratch = try std.testing.allocator.alloc(u8, scratch_size);
    defer std.testing.allocator.free(scratch);
    try std.testing.fuzz(scratch, fuzzOne, .{ .corpus = &inputs });
}

fn fuzzOne(scratch: []u8, smith: *std.testing.Smith) !void {
    var buf: [max_input]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    for (std.enums.values(Target)) |target| {
        var arena = std.heap.FixedBufferAllocator.init(scratch);
        _ = exercise(arena.allocator(), target, input, false) catch |err| {
            if (err == error.OutOfMemory and (target == .shell or target == .png)) continue;
            return err;
        };
    }
}
