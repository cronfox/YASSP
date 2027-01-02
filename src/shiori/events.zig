const std = @import("std");
const t = @import("../live_types.zig");
const protocol = @import("../protocol.zig");
const wire = @import("shiori_wire");
const charset = @import("../charset.zig");
const reply = @import("reply.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const Buffer = std.ArrayList(u8);
const is = std.ascii.eqlIgnoreCase;

fn field(value: Bytes) !Bytes {
    if (std.mem.findAny(u8, value, "\r\n\x00") != null) return error.InvalidHeader;
    return value;
}

fn header(a: Allocator, out: *Buffer, name: Bytes, value: Bytes) !void {
    try out.print(a, "{s}: {s}\r\n", .{ name, try field(value) });
}

fn checkId(id: Bytes) !void {
    _ = try field(id);
    if (std.mem.trim(u8, id, " \t").len == 0) return error.InvalidShioriRequest;
    for (id) |c| if (std.ascii.isControl(c)) return error.InvalidShioriRequest;
}

// Parse first so an untrusted encoding label cannot affect frame boundaries.
// All supported code pages preserve ASCII; avoid a second parse for UTF-8.
fn decoded(a: Allocator, raw: Bytes, fallback: Bytes, startup_default: ?Bytes, selected: ?*Bytes, comptime invalid: anyerror) !protocol.Message {
    const msg = try protocol.parse(a, raw);
    if (msg.protocol != .shiori) return invalid;
    var label: ?Bytes = null;
    for (msg.headers) |h| {
        if (!is(h.name, "Charset")) continue;
        if (label != null) return invalid;
        label = h.value;
    }
    if (selected) |out| out.* = label orelse fallback;
    const utf8 = charset.decode(a, raw, label orelse fallback) catch |err| retry: {
        if (label != null or (err != error.InvalidEncoding and err != error.InvalidUtf8)) return err;
        const automatic = startup_default orelse return err;
        if (is(automatic, fallback)) return err;
        if (selected) |out| out.* = automatic;
        break :retry try charset.decode(a, raw, automatic);
    };
    return if (utf8.ptr == raw.ptr) msg else protocol.parse(a, utf8);
}

fn age(msg: protocol.Message) !?u32 {
    const value = msg.get("Age") orelse return null;
    if (std.mem.findNone(u8, value, "0123456789") != null) return error.InvalidAge;
    return std.fmt.parseUnsigned(u32, value, 10) catch return error.InvalidAge;
}

fn numbered(name: Bytes) !?usize {
    const prefix = "Reference";
    if (name.len <= prefix.len or !is(name[0..prefix.len], prefix)) return null;
    const digits = name[prefix.len..];
    if (std.mem.findNone(u8, digits, "0123456789") != null) return null;
    // Bound sparse expansion independently of the number of digits supplied.
    return std.fmt.parseUnsigned(u16, digits, 10) catch return error.ReferenceOutOfRange;
}

// Modern events put the speaker and text (or the word being taught) before
// the numbered extras. A missing slot is not an empty string.
fn references(a: Allocator, msg: protocol.Message, prefix: []const ?Bytes) ![]const ?Bytes {
    var count: usize = 0;
    for (msg.headers) |h| {
        if (try numbered(h.name)) |n| count = @max(count, n + 1);
    }
    if (count + prefix.len == 0) return &.{};
    const refs = try a.alloc(?Bytes, prefix.len + count);
    @memcpy(refs[0..prefix.len], prefix);
    const rest = refs[prefix.len..];
    @memset(rest, null);
    for (msg.headers) |h| {
        const n = try numbered(h.name) orelse continue;
        if (rest[n] != null) {
            if (msg.method != null) return error.InvalidShioriRequest;
            continue;
        }
        rest[n] = h.value;
    }
    return refs;
}

/// The complete set of Type values for SHIORI/2.0 GET Word, without '\'.
pub const Word = enum { ms, mz, ml, mc, mh, mt, me, mp, @"m?", dms };

fn methodName(method: wire.Method) Bytes {
    return switch (method) {
        .get => "GET",
        .notify => "NOTIFY",
        .version => "GET Version",
        .sentence => "GET Sentence",
        .word => "GET Word",
        .status => "GET Status",
        .string => "GET String",
        .owner_ghost => "NOTIFY OwnerGhostName",
        .other_ghost => "NOTIFY OtherGhostName",
        .communicate => "COMMUNICATE Sentence",
        .teach => "TEACH",
    };
}

fn methodFor(ev: t.Event, legacy: bool) wire.Method {
    if (!legacy) return if (ev.notify) .notify else .get;
    if (ev.notify) {
        if (std.mem.eql(u8, ev.id, "ownerghostname")) return .owner_ghost;
        if (std.mem.eql(u8, ev.id, "otherghostname")) return .other_ghost;
    }
    if (std.mem.eql(u8, ev.id, "OnTeach")) return .teach;
    if (reply.isResource(ev.id)) return .string;
    return .sentence;
}

fn encode(a: Allocator, ev: t.Event, encoding: Bytes, version: Bytes, method: wire.Method) !Bytes {
    const legacy = wire.legacy(version);
    const communicating = method == .sentence and std.mem.eql(u8, ev.id, "OnCommunicate");
    var refs = ev.refs;
    const sender = if (communicating and refs.len != 0) refs[0] orelse ev.sender else ev.sender;
    var out: Buffer = .empty;
    try out.print(a, "{s} SHIORI/{s}\r\n", .{ methodName(method), version });
    try header(a, &out, "Charset", encoding);
    try header(a, &out, "Sender", sender);
    if (!legacy) try header(a, &out, "SenderType", ev.sender_type);
    try header(a, &out, "SecurityLevel", if (ev.external) "external" else "local");
    if (ev.security_origin) |origin| try header(a, &out, "SecurityOrigin", origin);
    switch (method) {
        .get, .notify => {
            try header(a, &out, "Status", ev.status);
            try header(a, &out, "ID", ev.id);
            if (ev.base) |base| try header(a, &out, "BaseID", base);
        },
        .owner_ghost, .other_ghost => {
            for (refs) |ref| if (ref) |value| {
                try header(a, &out, if (method == .owner_ghost) "Ghost" else "GhostEx", value);
            };
            refs = &.{};
        },
        .string => try header(a, &out, "ID", ev.id),
        .word => try out.print(a, "Type: \\{s}\r\n", .{ev.id}),
        .teach => if (refs.len != 0) {
            if (refs[0]) |word| try header(a, &out, "Word", word);
            refs = refs[1..];
        },
        .sentence => {
            if (communicating) {
                if (refs.len > 1) {
                    if (refs[1]) |text| try header(a, &out, "Sentence", text);
                }
                refs = refs[@min(2, refs.len)..];
            } else try header(a, &out, "Event", ev.id);
            // SHIORI 2.2/2.3 define Reference0 through Reference7.
            refs = refs[0..@min(8, refs.len)];
        },
        else => unreachable,
    }
    if (ev.age) |n| try out.print(a, "Age: {d}\r\n", .{n});
    if (ev.surface) |surface| try header(a, &out, "Surface", surface);
    for (refs, 0..) |ref, n| {
        if (ref) |value| try out.print(a, "Reference{d}: {s}\r\n", .{ n, try field(value) });
    }
    try out.appendSlice(a, "\r\n");
    return charset.encode(a, out.items, encoding);
}

fn sstpSender(source: Bytes) bool {
    return std.mem.eql(u8, source, "external,sstp") or std.mem.eql(u8, source, "external,sstp,communicate");
}

const Incoming = struct {
    msg: protocol.Message,
    req: reply.Request,
    sender_type: Bytes,
    marker: ?Bytes,
    nodescript: bool,
    external: bool,
    verbatim: bool,

    fn parse(a: Allocator, raw: Bytes, fallback: Bytes, local_sstp: bool) !Incoming {
        const msg = try decoded(a, raw, fallback, null, null, error.InvalidShioriRequest);
        const method = wire.classify(msg.version, msg.method orelse return error.InvalidShioriRequest) orelse
            return error.InvalidShioriRequest;
        // These fields feed one event slot each. Entry, Ghost and pass-through
        // headers may repeat and must survive a status or level rewrite.
        const singletons = [_]Bytes{ "SecurityOrigin", "Sender", "Status", "BaseID", "Age", "Surface", "Word", "Sentence" };
        var seen: [singletons.len]bool = @splat(false);
        var level: ?Bytes = null;
        var sender_type: ?Bytes = null;
        var marker: ?Bytes = null;
        var nodescript: ?Bytes = null;
        var id: ?Bytes = null;
        var event: ?Bytes = null;
        var ordered = true;
        for (msg.headers) |h| {
            const slot = if (is(h.name, "SecurityLevel"))
                &level
            else if (is(h.name, "SenderType"))
                &sender_type
            else if (is(h.name, "Marker"))
                &marker
            else if (is(h.name, "X-YASSP-NoDescript"))
                &nodescript
            else if (is(h.name, "ID"))
                &id
            else if (is(h.name, "Event"))
                &event
            else {
                for (singletons, 0..) |key, i| {
                    if (!is(h.name, key)) continue;
                    if (seen[i]) return error.InvalidShioriRequest;
                    seen[i] = true;
                    break;
                }
                continue;
            };
            if (slot.* != null) return error.InvalidShioriRequest;
            if (slot == &level and (id != null or event != null)) ordered = false;
            slot.* = h.value;
        }
        if (id != null and event != null) return error.InvalidShioriRequest;
        const name = switch (method) {
            .get, .notify, .string => id orelse return error.InvalidShioriRequest,
            .version => "version",
            .status => "status",
            // Only a local script may query the dictionary. Never translate
            // an incoming legacy noun into a modern event named "word".
            .word => return error.InvalidShioriRequest,
            .sentence => event orelse "OnCommunicate",
            .communicate => "OnCommunicate",
            .teach => "OnTeach",
            .owner_ghost => "ownerghostname",
            .other_ghost => "otherghostname",
        };
        try checkId(name);

        const source = sender_type orelse "";
        const sstp = sstpSender(source);
        const known = sstp or std.mem.eql(u8, source, "external");
        const local = local_sstp and std.mem.eql(u8, level orelse "", "local");
        return .{
            .msg = msg,
            .req = .{ .method = method, .id = name },
            .sender_type = if (known) source else "external",
            .marker = marker,
            .nodescript = local and std.mem.eql(u8, nodescript orelse "", "1"),
            .external = !local,
            .verbatim = marker == null and nodescript == null and ordered and
                (local or std.mem.eql(u8, level orelse "", "external")) and
                (known or (wire.legacy(msg.version) and sender_type == null)),
        };
    }

    fn eventRefs(self: Incoming, a: Allocator) ![]const ?Bytes {
        const msg = self.msg;
        switch (self.req.method) {
            .owner_ghost, .other_ghost => {
                var ghosts: std.ArrayList(?Bytes) = .empty;
                for (msg.headers) |h| {
                    if (is(h.name, "Ghost") or is(h.name, "GhostEx")) try ghosts.append(a, h.value);
                }
                return ghosts.items;
            },
            .teach => return references(a, msg, &.{msg.get("Word")}),
            .sentence, .communicate => if (msg.get("Event") == null)
                return references(a, msg, &.{ msg.get("Sender"), msg.get("Sentence") }),
            else => {},
        }
        return references(a, msg, &.{});
    }

    fn frame(self: Incoming, a: Allocator, raw: Bytes, status: ?Bytes, encoding: Bytes) !Bytes {
        const msg = self.msg;
        const set_status = status != null and !wire.legacy(msg.version) and
            !std.mem.eql(u8, status.?, msg.get("Status") orelse "");
        if (self.verbatim and !set_status) return raw;
        var out: Buffer = .empty;
        try out.print(a, "{s} SHIORI/{s}\r\n", .{ msg.method.?, msg.version });
        if (msg.get("Charset") != null) try header(a, &out, "Charset", encoding);
        if (!wire.legacy(msg.version)) try header(a, &out, "SenderType", self.sender_type);
        try header(a, &out, "SecurityLevel", if (self.external) "external" else "local");
        if (set_status) try header(a, &out, "Status", status.?);
        for (msg.headers) |h| {
            // Strip session-only balloon metadata, not X-SSTP-PassThru-*.
            if (is(h.name, "Charset") or is(h.name, "SenderType") or is(h.name, "SecurityLevel") or
                is(h.name, "Marker") or is(h.name, "X-YASSP-NoDescript") or (set_status and is(h.name, "Status"))) continue;
            try header(a, &out, h.name, h.value);
        }
        try out.appendSlice(a, "\r\n");
        return charset.encode(a, out.items, encoding);
    }
};

/// Borrowed until the caller's request arena is reset. The Session decides
/// whether the pair can be retained *after* inspecting the decoded response.
pub const Observation = struct {
    io: std.Io,
    method: Bytes = "",
    request: Bytes = "",
    response: Bytes = "",
    request_charset: Bytes = "",
    response_charset: Bytes = "",
    elapsed_us: u64 = 0,
    malformed: ?anyerror = null,
    response_headers: []const protocol.Header = &.{},
    external: bool = false,
    error_level: ?Bytes = null,
    error_description: ?Bytes = null,
};

/// One synchronous exchange. The caller owns the arena and all scheduling;
/// this layer never plays a script, translates it or requests a continuation.
pub const Client = struct {
    context: *anyopaque,
    call: *const fn (*anyopaque, Allocator, Bytes) anyerror!Bytes,
    charset: Bytes,
    legacy: ?Bytes = null,
    trace: bool = false,
    observation: ?*Observation = null,
    // Only set during initial notifications for a user-selected default.
    // Never relax explicit encodings, external frames or later input checks.
    startup_default: ?Bytes = null,

    pub fn request(self: *Client, a: Allocator, ev: t.Event) !t.Answer {
        if (ev.wire) |frame| return self.forward(a, frame.raw, ev.status, frame.local and !ev.external);
        try checkId(ev.id);
        if (self.legacy) |version| if (!wire.legacy(version)) return error.UnsupportedVersion;
        const kind = methodFor(ev, self.legacy != null);
        var encoding = self.charset;
        const version = self.legacy orelse "3.0";
        const raw = encode(a, ev, encoding, version, kind) catch |err| fallback: {
            if (err != error.UnrepresentableCharacter or self.startup_default == null or ev.external) return err;
            // A name, peer or selected package may not fit a legacy page.
            // Re-encode before transport: never send the event twice.
            encoding = "UTF-8";
            break :fallback try encode(a, ev, encoding, version, kind);
        };
        // A legacy busy timer is still a GET Sentence, but its result must
        // be treated as a notification, not as an invitation to talk.
        const req: reply.Request = .{ .method = if (ev.notify) .notify else kind, .id = ev.id };
        return self.exchange(a, raw, methodName(kind), req, encoding, ev.external, ev.optional_reply);
    }

    pub fn word(self: *Client, a: Allocator, kind: Word) !t.Answer {
        const version = self.legacy orelse return error.UnsupportedVersion;
        if (!wire.legacy(version)) return error.UnsupportedVersion;
        const name = @tagName(kind);
        const raw = try encode(a, .{ .id = name }, self.charset, version, .word);
        return self.exchange(a, raw, methodName(.word), .{ .method = .word, .id = name }, self.charset, false, false);
    }

    pub fn incoming(self: *Client, a: Allocator, raw: Bytes) !t.Event {
        return self.incomingSstp(a, raw, false);
    }

    /// `local` is the router's independent transport decision,
    /// never inferred from the SHIORI frame itself.
    pub fn incomingSstp(self: *Client, a: Allocator, raw: Bytes, local: bool) !t.Event {
        const input = try Incoming.parse(a, raw, self.charset, local);
        const msg = input.msg;
        return .{
            .id = input.req.id,
            .refs = try input.eventRefs(a),
            .notify = switch (input.req.method) {
                .notify, .owner_ghost, .other_ghost => true,
                else => false,
            },
            .base = msg.get("BaseID"),
            .sender = msg.get("Sender") orelse "YASSP",
            .sender_type = input.sender_type,
            .marker = input.marker,
            .nodescript = input.nodescript,
            .external = input.external,
            .security_origin = msg.get("SecurityOrigin"),
            .status = msg.get("Status") orelse "",
            .age = try age(msg),
            .surface = msg.get("Surface"),
            .wire = if (std.mem.eql(u8, msg.version, self.legacy orelse "3.0")) .{ .raw = raw, .local = local } else null,
        };
    }

    pub fn sendRaw(self: *Client, a: Allocator, raw: Bytes) !t.Answer {
        return self.forward(a, raw, null, false);
    }

    fn forward(self: *Client, a: Allocator, raw: Bytes, status: ?Bytes, local_sstp: bool) !t.Answer {
        const input = try Incoming.parse(a, raw, self.charset, local_sstp);
        // Marked SSTP frames stay UTF-8 until the session has consumed the
        // caption. Only the fields destined for SHIORI use its code page.
        const encoding = if (input.marker != null) self.charset else input.msg.get("Charset") orelse self.charset;
        const frame = try input.frame(a, raw, status, encoding);
        return self.exchange(a, frame, input.msg.method.?, input.req, encoding, input.external, false);
    }

    fn exchange(self: *Client, a: Allocator, frame: Bytes, method: Bytes, req: reply.Request, encoding: Bytes, external: bool, optional_reply: bool) !t.Answer {
        if (self.trace) std.debug.print("SHIORI {s} {s}\n", .{ method, req.id });
        const started = if (self.observation) |data| blk: {
            data.method = method;
            data.request = frame;
            data.request_charset = encoding;
            data.response_charset = encoding;
            break :blk std.Io.Clock.awake.now(data.io);
        } else null;
        const result = self.call(self.context, a, frame);
        if (self.observation) |data| {
            data.elapsed_us = @intCast(@max(0, started.?.durationTo(std.Io.Clock.awake.now(data.io)).toMicroseconds()));
            data.response = result catch "";
        }
        const raw = try result;
        return self.parseAnswer(a, raw, req, encoding, external) catch |err| {
            if (self.observation) |data| data.malformed = err;
            if (!optional_reply or err == error.OutOfMemory) return err;
            // The peer did respond. Keep the received bytes in the session's
            // event budget, but never play a partially decoded reply.
            if (self.trace) std.debug.print("SHIORI {s}: malformed reply ({t})\n", .{ req.id, err });
            return .{ .raw = raw, .external = external };
        };
    }

    fn parseAnswer(self: *const Client, a: Allocator, raw: Bytes, req: reply.Request, encoding: Bytes, external: bool) !t.Answer {
        const response = std.mem.cutPrefix(u8, raw, "\u{feff}") orelse raw;
        const bom = response.len != raw.len;
        const selected = if (self.observation) |data| &data.response_charset else null;
        const msg = try decoded(a, response, if (bom) "UTF-8" else encoding, if (bom or external) null else self.startup_default, selected, error.InvalidShioriResponse);
        const status = msg.status orelse return error.InvalidShioriResponse;
        if (self.observation) |data| {
            data.response_headers = msg.headers;
            data.error_level = msg.get("ErrorLevel");
            data.error_description = msg.get("ErrorDescription");
        }
        const success = status >= 200 and status < 300;
        var answer: t.Answer = .{ .raw = raw, .status = status, .external = external };
        var notifies: std.ArrayList(Bytes) = .empty;
        for (msg.headers) |h| {
            if (is(h.name, "SecurityLevel") and !is(h.value, "local")) {
                answer.external = true;
                // Later validation of Age or Reference can still fail.
                if (self.observation) |data| data.external = true;
            }
            if (req.method != .word and success and is(h.name, "ValueNotify")) try notifies.append(a, h.value);
        }
        answer.notifies = notifies.items;
        if (req.scriptHeader(msg, status)) |name| {
            answer.script = msg.get(name);
            if (answer.script) |script| {
                // Neither an empty Value nor a stale header accompanying a
                // fallback can label the SSTP caller's own script.
                if (script.len != 0) {
                    answer.marker = msg.get("Marker");
                    answer.marker_send = msg.get("MarkerSend");
                }
                const refs = try references(a, msg, &.{});
                if (is(name, "Sentence")) {
                    answer.target = msg.get("To");
                    answer.extras = refs;
                } else if (refs.len != 0) {
                    answer.target = refs[0];
                    answer.extras = refs[1..];
                }
                answer.age = try age(msg);
            }
        } else if (success and status != 204) {
            answer.value = switch (req.method) {
                .get => msg.get("Value"),
                .string => msg.get("String"),
                .version => msg.get("Version"),
                .word => if (status == 200) msg.get("Word") else null,
                .status => msg.get("Status"),
                else => null,
            };
        }
        return answer;
    }
};

const testing = std.testing;

fn required(value: ?Bytes) !Bytes {
    return value orelse error.TestUnexpectedNull;
}

fn expectText(expected: Bytes, actual: ?Bytes) !void {
    try testing.expectEqualStrings(expected, try required(actual));
}

const Peer = struct {
    sent: ?Bytes = null,
    response: Bytes = "SHIORI/3.0 204 No Content\r\n\r\n",

    fn call(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
        const self: *Peer = @ptrCast(@alignCast(ctx));
        self.sent = frame;
        return self.response;
    }

    fn client(self: *Peer) Client {
        return .{ .context = self, .call = call, .charset = "UTF-8" };
    }
};

test "runtime log observes actual legacy wire, duplicate fields, BOM and malformed optional responses" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var peer = Peer{ .response = "\u{feff}SHIORI/2.3 200 OK\r\nSentence: 語\r\nValueNotify: a\r\nValueNotify: b\r\n\r\n" };
    var client = peer.client();
    client.legacy = "2.3";
    client.charset = "CP932";
    var data = Observation{ .io = testing.io };
    client.observation = &data;
    const answer = try client.request(a, .{ .id = "OnTap", .refs = &.{"表"} });
    try expectText("語", answer.script);
    try testing.expectEqualStrings("GET Sentence", data.method);
    try testing.expectEqualStrings("CP932", data.request_charset);
    try testing.expect(std.mem.endsWith(u8, data.request, "Reference0: \x95\x5c\r\n\r\n"));
    try testing.expectEqualStrings("UTF-8", data.response_charset);
    try testing.expectEqualStrings(peer.response, data.response);
    peer.response = "not a frame";
    data = .{ .io = testing.io };
    _ = try client.request(a, .{ .id = "OnTap", .optional_reply = true });
    try testing.expect(data.malformed != null);
    try testing.expectEqualStrings("not a frame", data.response);
}

test "locale menu respects a UTF-8 BOM or an explicit Charset on a legacy resource reply" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    var peer = Peer{ .response = "\u{feff}SHIORI/3.0 200 OK\r\nValue: 表\r\n\r\n" };
    var client = peer.client();
    client.charset = "GBK";
    const event = t.Event{ .id = "charsetbutton.caption" };
    try expectText("表", (try client.request(pool.allocator(), event)).value);
    peer.response = "SHIORI/3.0 200 OK\r\nCharset: Shift_JIS\r\nValue: \x95\x5c\r\n\r\n";
    try expectText("表", (try client.request(pool.allocator(), event)).value);
}

test "event client preserves numbered holes, empty values and CP932 script bytes" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    var peer: Peer = .{ .response = "SHIORI/3.0 200 OK\r\nSecurityLevel: local\r\nValue:  \x95\x5c\\e \r\nReference0: \x82\xa0\r\nReference3:  here \r\nAge: 8\r\n\r\n" };
    var client = peer.client();
    client.charset = "Shift_JIS";
    const answer = try client.request(pool.allocator(), .{
        .id = "custom",
        .base = "OnBoot",
        .status = "talking,balloon(0=2)",
        .sender_type = "internal,raise",
        .security_origin = "sstp://host:9801",
        .external = true,
        .refs = &.{ " あ ", null, "", "a\x01b" },
    });
    try expectText("GET SHIORI/3.0\r\nCharset: Shift_JIS\r\nSender: YASSP\r\nSenderType: internal,raise\r\n" ++
        "SecurityLevel: external\r\nSecurityOrigin: sstp://host:9801\r\nStatus: talking,balloon(0=2)\r\nID: custom\r\nBaseID: OnBoot\r\n" ++
        "Reference0:  \x82\xa0 \r\nReference2: \r\nReference3: a\x01b\r\n\r\n", peer.sent);
    try testing.expectEqualStrings(peer.response, answer.raw);
    try expectText(" 表\\e ", answer.script);
    try testing.expect(answer.external);
    try expectText("あ", answer.target);
    try testing.expectEqual(@as(?u32, 8), answer.age);
    try testing.expectEqual(3, answer.extras.len);
    try testing.expect(answer.extras[0] == null and answer.extras[1] == null);
    try expectText(" here ", answer.extras[2]);
}

test "update provenance stays private and cannot grant permission to a SHIORI reply" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    var peer: Peer = .{ .response = "SHIORI/3.0 200 OK\r\nSecurityLevel: local\r\nValue: hi\r\n\r\n" };
    var client = peer.client();
    const answer = try client.request(pool.allocator(), .{ .id = "OnUpdateBegin", .external = true, .update_started = true });
    try expectText("GET SHIORI/3.0\r\nCharset: UTF-8\r\nSender: YASSP\r\nSenderType: internal\r\nSecurityLevel: external\r\nStatus: \r\nID: OnUpdateBegin\r\n\r\n", peer.sent);
    try testing.expect(answer.external);
}

test "event client isolates data, notifications, failures and continuations" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const headers = "Charset: CP932\r\nValue: \x82\xa0\\e\r\nValueNotify: first\r\nvaluenotify:  \x82\xa2 \r\nSecurityLevel: external\r\n\r\n";
    var peer: Peer = .{ .response = "SHIORI/3.0 200 OK\r\n" ++ headers };
    var client = peer.client();
    const data = try client.request(a, .{ .id = "closebutton.caption" });
    try expectText("あ\\e", data.value);
    try testing.expect(data.script == null and data.external);
    const notify = try client.request(a, .{ .id = "custom", .notify = true });
    try expectText("NOTIFY", (try protocol.parse(a, try required(peer.sent))).method);
    try testing.expect(notify.script == null and notify.value == null);
    try testing.expectEqual(2, notify.notifies.len);
    try testing.expectEqualStrings("first", notify.notifies[0]);
    try testing.expectEqualStrings(" い ", notify.notifies[1]);
    peer.response = "SHIORI/3.0 204 No Content\r\n" ++ headers;
    const empty = try client.request(a, .{ .id = "OnFirstBoot" });
    try testing.expectEqual(204, empty.status);
    try testing.expect(empty.script == null and empty.value == null);
    peer.response = "SHIORI/3.0 500 Error\r\n" ++ headers;
    const failed = try client.request(a, .{ .id = "OnFirstBoot" });
    try testing.expect(failed.script == null and failed.value == null and failed.notifies.len == 0);
    peer.response = "SHIORI/3.0 312 Advice\r\n" ++ headers;
    try testing.expect((try client.request(a, .{ .id = "other" })).script == null);
    const advice = try client.request(a, .{ .id = "OnTeach" });
    try expectText("あ\\e", advice.script);
    try testing.expectEqual(0, advice.notifies.len);
}

test "event client keeps SSTP marker out of verbatim and legacy requests" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var peer: Peer = .{};
    var client = peer.client();
    const raw = "GET SHIORI/3.0\r\nSender: player\r\nSenderType: external,sstp\r\nSecurityLevel: external\r\n" ++
        "ID: OnTrack\r\nMarker: caption\r\nEntry: item\r\nX-SSTP-PassThru-T: yes\r\n\r\n";
    const event = try client.incoming(a, raw);
    try expectText("caption", event.marker);
    _ = try client.request(a, event);
    const sent = try protocol.parse(a, peer.sent.?);
    try testing.expect(sent.get("Marker") == null);
    try expectText("item", sent.get("Entry"));
    try expectText("yes", sent.get("X-SSTP-PassThru-T"));
    client.legacy = "2.5";
    const legacy = try client.incoming(a, raw);
    try expectText("caption", legacy.marker);
    _ = try client.request(a, legacy);
    const converted = try protocol.parse(a, peer.sent.?);
    try expectText("GET Sentence", converted.method);
    try expectText("player", converted.get("Sender"));
    try expectText("external", converted.get("SecurityLevel"));
    try testing.expect(converted.get("Marker") == null);
}

test "event client decodes local and peer markers only for a spoken reply" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var peer: Peer = .{};
    var client = peer.client();
    const headers = "Charset: CP932\r\nMarker: \x82\xa0\r\nMarkerSend: remote\r\nValue: text\r\nReference0: Bob\r\n\r\n";
    peer.response = "SHIORI/3.0 200 OK\r\n" ++ headers;
    const talk = try client.request(a, .{ .id = "OnBoot" });
    try expectText("あ", talk.marker);
    try expectText("remote", talk.marker_send);
    try testing.expect(!talk.external);
    for ([_]t.Event{ .{ .id = "username" }, .{ .id = "OnTrack", .notify = true } }) |ev| {
        const silent = try client.request(a, ev);
        try testing.expect(silent.marker == null and silent.marker_send == null);
    }
    for ([_]Bytes{
        "SHIORI/3.0 204 No Content\r\n" ++ headers,
        "SHIORI/3.0 500 Error\r\n" ++ headers,
        "SHIORI/3.0 200 OK\r\nMarker: stale\r\nMarkerSend: remote\r\nValue: \r\nReference0: Bob\r\n\r\n",
    }) |response| {
        peer.response = response;
        const silent = try client.request(a, .{ .id = "OnBoot" });
        try testing.expect(silent.marker == null and silent.marker_send == null);
    }
}

test "event client never promotes incoming requests or a second security header" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var peer: Peer = .{ .response = "SHIORI/3.0 200 OK\r\nSecurityLevel: local\r\nValue: hi\r\n\r\n" };
    var client = peer.client();
    const raw = "GET SHIORI/3.0\r\nCharset: CP932\r\nSender: Bob\r\nSenderType: external,sstp\r\nSecurityLevel: external\r\n" ++
        "SecurityOrigin: null\r\nID: \x82\xa0\r\nReference002:  \x82\xa2 \r\nX-SSTP-PassThru-A: yes\r\nEntry: key\r\n\r\n";
    const event = try client.incoming(a, raw);
    try testing.expectEqualStrings("あ", event.id);
    try testing.expectEqualStrings("external,sstp", event.sender_type);
    try testing.expectEqual(3, event.refs.len);
    try testing.expect(event.external and event.refs[0] == null and event.refs[1] == null);
    try expectText(" い ", event.refs[2]);
    try testing.expect((try client.request(a, event)).external);
    try expectText(raw, peer.sent);
    const claim = "GET SHIORI/3.0\r\nSenderType: internal\r\nID: custom\r\nSecurityLevel: local\r\nX-SSTP-PassThru-A: a:b\r\n\r\n";
    const untrusted = try client.incoming(a, claim);
    try testing.expect(untrusted.external);
    try testing.expect((try client.sendRaw(a, claim)).external);
    const frame = try required(peer.sent);
    const sent = try protocol.parse(a, frame);
    try expectText("external", sent.get("SecurityLevel"));
    try expectText("external", sent.get("SenderType"));
    try expectText("a:b", sent.get("X-SSTP-PassThru-A"));
    const security = std.mem.find(u8, frame, "SecurityLevel") orelse return error.TestUnexpectedNull;
    const id = std.mem.find(u8, frame, "ID:") orelse return error.TestUnexpectedNull;
    try testing.expect(security < id);
    peer.response = "SHIORI/3.0 200 OK\r\nSecurityLevel: local\r\nsecuritylevel: external\r\nValue: talk\r\n\r\n";
    try testing.expect((try client.request(a, .{ .id = "OnBoot" })).external);
}

test "nodescript is session-only and a forged local SHIORI header cannot hide attribution" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var peer: Peer = .{};
    var client = peer.client();
    const raw = "GET SHIORI/3.0\r\nSender: Bob\r\nSenderType: external,sstp\r\nSecurityLevel: local\r\n" ++
        "ID: OnTalk\r\nX-YASSP-NoDescript: 1\r\nX-SSTP-PassThru-NoDescript: unmodified\r\n\r\n";
    for ([_]bool{ false, true }) |local| {
        const ev = try client.incomingSstp(a, raw, local);
        try testing.expectEqual(local, ev.nodescript);
        try testing.expectEqual(!local, ev.external);
        _ = try client.request(a, ev);
        const sent = try protocol.parse(a, peer.sent.?);
        try testing.expect(sent.get("X-YASSP-NoDescript") == null);
        try expectText("unmodified", sent.get("X-SSTP-PassThru-NoDescript"));
        try expectText(if (local) "local" else "external", sent.get("SecurityLevel"));
    }
    client.legacy = "2.5";
    const legacy = try client.incomingSstp(a, raw, true);
    try testing.expect(legacy.nodescript);
    _ = try client.request(a, legacy);
    const sent = try protocol.parse(a, peer.sent.?);
    try testing.expect(sent.get("X-YASSP-NoDescript") == null);
    try expectText("Bob", sent.get("Sender"));
}

test "authenticated SSTP preserves local wire provenance, live status and reply downgrades" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var peer: Peer = .{ .response = "SHIORI/3.0 200 OK\r\nValue: hi\r\n\r\n" };
    var client = peer.client();
    const raw = "GET SHIORI/3.0\r\nCharset: UTF-8\r\nSender: Bob\r\nSenderType: external,sstp\r\n" ++
        "ID: OnTalk\r\nSecurityLevel: local\r\nSecurityOrigin: sstp://localhost\r\n" ++
        "Status: old\r\nEntry: one\r\nEntry: two\r\nX-SSTP-PassThru-Test: yes\r\n\r\n";
    var ev = try client.incomingSstp(a, raw, true);
    try testing.expect(!ev.external);
    try expectText("sstp://localhost", ev.security_origin);
    ev.status = "talking";
    const answer = try client.request(a, ev);
    try expectText("hi", answer.script);
    try testing.expect(!answer.external);
    try expectText("GET SHIORI/3.0\r\nCharset: UTF-8\r\nSenderType: external,sstp\r\nSecurityLevel: local\r\n" ++
        "Status: talking\r\nSender: Bob\r\nID: OnTalk\r\nSecurityOrigin: sstp://localhost\r\n" ++
        "Entry: one\r\nEntry: two\r\nX-SSTP-PassThru-Test: yes\r\n\r\n", peer.sent);

    peer.response = "SHIORI/3.0 200 OK\r\nSecurityLevel: external\r\nValue: restricted\r\n\r\n";
    try testing.expect((try client.request(a, ev)).external);
    ev.external = true;
    _ = try client.request(a, ev);
    try expectText("external", (try protocol.parse(a, peer.sent.?)).get("SecurityLevel"));
}

test "SSTP local claims need trusted transport and an exact level, not a sender label" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var peer: Peer = .{ .response = "SHIORI/3.0 200 OK\r\nSecurityLevel: local\r\nValue: hi\r\n\r\n" };
    var client = peer.client();
    const start = "GET SHIORI/3.0\r\n";
    const sender = "SenderType: external,sstp\r\n";
    const level = "SecurityLevel: local\r\n";
    const end = "ID: OnTalk\r\n\r\n";
    const raw = start ++ sender ++ level ++ end;
    for ([_]t.Event{
        try client.incoming(a, raw),
        try client.incomingSstp(a, raw, false),
        .{ .id = "OnTalk", .wire = .{ .raw = raw } },
        try client.incomingSstp(a, start ++ sender ++ end, true),
        try client.incomingSstp(a, start ++ sender ++ "SecurityLevel: external\r\n" ++ end, true),
        try client.incomingSstp(a, start ++ sender ++ "SecurityLevel: local,external\r\n" ++ end, true),
    }) |ev| {
        try testing.expect((try client.request(a, ev)).external);
        try expectText("external", (try protocol.parse(a, peer.sent.?)).get("SecurityLevel"));
    }
    inline for ([_]Bytes{ "", "SenderType: external\r\n", "SenderType: internal\r\n" }) |label| {
        const ev = try client.incomingSstp(a, start ++ label ++ level ++ end, true);
        try testing.expect(!(try client.request(a, ev)).external);
        const sent = try protocol.parse(a, peer.sent.?);
        try expectText("local", sent.get("SecurityLevel"));
        try expectText("external", sent.get("SenderType"));
    }
    try testing.expect((try client.sendRaw(a, raw)).external);
    try expectText("external", (try protocol.parse(a, peer.sent.?)).get("SecurityLevel"));
    for ([_]Bytes{
        start ++ sender ++ level ++ "securitylevel: local\r\n" ++ end,
        start ++ sender ++ level ++ "sendertype: internal\r\n" ++ end,
        start ++ sender ++ level ++ "SecurityOrigin: null\r\nsecurityorigin: other\r\n" ++ end,
        start ++ sender ++ level ++ "Sender: Bob\r\nsender: Alice\r\n" ++ end,
        start ++ sender ++ level ++ "Status: talking\r\nstatus: passive\r\n" ++ end,
        start ++ sender ++ level ++ "Event: OnBoot\r\n" ++ end,
        start ++ sender ++ level ++ "Reference0: one\r\nReference00: two\r\n" ++ end,
    }) |bad| try testing.expectError(error.InvalidShioriRequest, client.incomingSstp(a, bad, true));
}

test "SSTP communication retains local security on native and translated legacy wire" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var peer: Peer = .{};
    var client = peer.client();
    const raw = "GET SHIORI/3.0\r\nSenderType: external,sstp,communicate\r\nSecurityLevel: local\r\n" ++
        "ID: OnCommunicate\r\nReference0: Bob\r\nReference1: hello\r\n\r\n";
    try testing.expect(!(try client.request(a, try client.incomingSstp(a, raw, true))).external);
    try expectText(raw, peer.sent);

    client.legacy = "2.5";
    peer.response = "SHIORI/2.5 200 OK\r\nSentence: reply\r\n\r\n";
    const answer = try client.request(a, try client.incomingSstp(a, raw, true));
    try expectText("GET Sentence SHIORI/2.5\r\nCharset: UTF-8\r\nSender: Bob\r\nSecurityLevel: local\r\nSentence: hello\r\n\r\n", peer.sent);
    try expectText("reply", answer.script);
    try testing.expect(!answer.external);
    try testing.expect((try client.request(a, try client.incomingSstp(a, raw, false))).external);
    try expectText("external", (try protocol.parse(a, peer.sent.?)).get("SecurityLevel"));
}

test "event client rejects injected, ambiguous and malformed frames before dispatch" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var peer: Peer = .{};
    var client = peer.client();
    for ([_]t.Event{
        .{ .id = "custom\r\nID: OnBoot" },
        .{ .id = "ok", .sender = "bad\r" },
        .{ .id = "ok", .sender_type = "bad\n" },
        .{ .id = "ok", .base = "bad\x00" },
        .{ .id = "ok", .security_origin = "bad\n" },
        .{ .id = "ok", .status = "ok\r\nSecurityLevel: local" },
        .{ .id = "ok", .refs = &.{ null, "bad\r\nID: evil" } },
    }) |event| try testing.expectError(error.InvalidHeader, client.request(a, event));
    try testing.expectError(error.InvalidShioriRequest, client.sendRaw(a, "GET SHIORI/3.0\r\nID: name\r\nid: custom\r\n\r\n"));
    try testing.expectError(error.InvalidShioriRequest, client.sendRaw(a, "NOTIFY SHIORI/3.0\r\n\r\n"));
    try testing.expectError(error.InvalidShioriRequest, client.sendRaw(a, "GET PLUGIN/2.0\r\nID: name\r\n\r\n"));
    try testing.expectError(error.ReferenceOutOfRange, client.incoming(a, "GET SHIORI/3.0\r\nID: id\r\nReference18446744073709551616: bad\r\n\r\n"));
    try testing.expectError(error.TrailingData, client.sendRaw(a, "GET SHIORI/3.0\r\nID: id\r\n\r\nextra"));
    try testing.expect(peer.sent == null);
    peer.response = "GET SHIORI/3.0\r\nID: id\r\n\r\n";
    try testing.expectError(error.InvalidShioriResponse, client.request(a, .{ .id = "id" }));
}

test "event client maps legacy sentences, silent timers, data and ghost lists" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var peer: Peer = .{ .response = "SHIORI/2.5 200 OK\r\nSentence: talk\r\nString: C:\\w0\r\n\r\n" };
    var client = peer.client();
    client.legacy = "2.5";
    const talk = try client.request(a, .{ .id = "custom", .refs = &.{ null, "argument" } });
    try expectText("GET Sentence SHIORI/2.5\r\nCharset: UTF-8\r\nSender: YASSP\r\nSecurityLevel: local\r\nEvent: custom\r\nReference1: argument\r\n\r\n", peer.sent);
    try expectText("talk", talk.script);
    const silent = try client.request(a, .{ .id = "OnSecondChange", .notify = true, .refs = &.{ "1", "0", "0", "0" } });
    try expectText("GET Sentence", (try protocol.parse(a, try required(peer.sent))).method);
    try testing.expect(silent.script == null);
    const data = try client.request(a, .{ .id = "username" });
    const get = try protocol.parse(a, try required(peer.sent));
    try expectText("GET String", get.method);
    try expectText("username", get.get("ID"));
    try expectText("C:\\w0", data.value);
    try testing.expect(data.script == null);
    _ = try client.request(a, .{ .id = "ownerghostname", .notify = true, .refs = &.{"Owner"} });
    const owner = try protocol.parse(a, try required(peer.sent));
    try expectText("NOTIFY OwnerGhostName", owner.method);
    try expectText("Owner", owner.get("Ghost"));
    _ = try client.request(a, .{ .id = "otherghostname", .notify = true, .refs = &.{ "One\x010\x0110", "Two\x012\x0110" } });
    try testing.expect(std.mem.endsWith(u8, try required(peer.sent), "GhostEx: One\x010\x0110\r\nGhostEx: Two\x012\x0110\r\n\r\n"));
}

test "GET Word is local legacy data, not an event, script or notification" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var peer: Peer = .{ .response = "SHIORI/2.0 200 OK\r\nWord: \x95\x5c\\e\r\nSentence: bad\r\nValueNotify: bad\r\nTo: Bob\r\nAge: invalid\r\n\r\n" };
    var client = peer.client();
    try testing.expectError(error.UnsupportedVersion, client.word(a, .ms));
    const incoming = "GET Word SHIORI/2.0\r\nType: \\ms\r\nSecurityLevel: local\r\n\r\n";
    try testing.expectError(error.InvalidShioriRequest, client.incoming(a, incoming));
    client.legacy = "2.0";
    try testing.expectError(error.InvalidShioriRequest, client.sendRaw(a, incoming));
    try testing.expect(peer.sent == null);

    client.charset = "Shift_JIS";
    const answer = try client.word(a, .ms);
    try expectText("GET Word SHIORI/2.0\r\nCharset: Shift_JIS\r\nSender: YASSP\r\nSecurityLevel: local\r\nType: \\ms\r\n\r\n", peer.sent);
    try expectText("表\\e", answer.value);
    try testing.expect(answer.script == null and answer.notifies.len == 0 and answer.target == null);
    peer.response = "SHIORI/2.0 200 OK\r\nCharset: UTF-8\r\nWord: 雪\r\nSecurityLevel: external\r\n\r\n";
    const restricted = try client.word(a, .@"m?");
    try expectText("雪", restricted.value);
    try testing.expect(restricted.external);
    peer.response = "SHIORI/2.0 200 OK\r\nWord: \x81\r\n\r\n";
    try testing.expectError(error.InvalidEncoding, client.word(a, .mp));
    peer.response = "SHIORI/2.0 200 OK\r\nSentence: ordinary\r\nWord: other\r\n\r\n";
    try expectText("ordinary", (try client.request(a, .{ .id = "word" })).script);
    try expectText("GET Sentence", (try protocol.parse(a, peer.sent.?)).method);
}

test "event client shifts legacy teach and communicate extras and preserves external security" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var peer: Peer = .{ .response = "SHIORI/2.4 311 Not Enough\r\nSentence: ask\r\n\r\n" };
    var client = peer.client();
    client.legacy = "2.4";
    const ask = try client.request(a, .{ .id = "OnTeach", .refs = &.{ "word", "detail" } });
    const teach = try protocol.parse(a, try required(peer.sent));
    try expectText("TEACH", teach.method);
    try expectText("word", teach.get("Word"));
    try expectText("detail", teach.get("Reference0"));
    try expectText("ask", ask.script);
    peer.response = "SHIORI/2.4 200 OK\r\nSentence: hi\r\nTo: Bob\r\nAge: 4\r\nReference0: extra\r\n\r\n";
    const event = try client.incoming(a, "GET SHIORI/3.0\r\nID: OnCommunicate\r\nReference0: Bob\r\nReference1: hello\r\nReference3: extra\r\nAge: 3\r\nSurface: 0,10\r\n\r\n");
    const answer = try client.request(a, event);
    const sent = try protocol.parse(a, try required(peer.sent));
    try expectText("GET Sentence", sent.method);
    try expectText("Bob", sent.get("Sender"));
    try expectText("hello", sent.get("Sentence"));
    try expectText("external", sent.get("SecurityLevel"));
    try expectText("3", sent.get("Age"));
    try expectText("0,10", sent.get("Surface"));
    try testing.expect(sent.get("Reference0") == null and sent.get("Event") == null);
    try expectText("extra", sent.get("Reference1"));
    try expectText("Bob", answer.target);
    try testing.expectEqual(@as(?u32, 4), answer.age);
    try testing.expectEqual(1, answer.extras.len);
    try expectText("extra", answer.extras[0]);
}
