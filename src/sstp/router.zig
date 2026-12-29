const std = @import("std");
const release = @import("release");
const protocol = @import("../protocol.zig");
const Request = @import("../shiori/reply.zig").Request;
const messages = @import("../protocol/messages.zig");
const charset = @import("../charset.zig");
const sakura = @import("../sakura.zig");
const windows = @import("builtin").os.tag == .windows;
const direct = if (windows) @import("direct.zig") else void;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Buffer = std.ArrayList(u8);
const is = std.ascii.eqlIgnoreCase;

pub const Target = struct {
    name: Bytes,
    sakura: Bytes,
    kero: ?Bytes = null,
    charset: Bytes = "UTF-8",
    id: ?[32]u8 = null,
    root: ?Bytes = null,
    permission_mode: @import("../permissions.zig").Mode = .ssp,
    context: *anyopaque,
    request: *const fn (*anyopaque, Allocator, Bytes) anyerror!Bytes,
    /// A live session handles its own SHIORI scripts, including ValueNotify.
    live_request: ?*const fn (*anyopaque, Allocator, Bytes, notranslate: bool, local: bool) anyerror!Bytes = null,
    /// Only selected, validated SSTP scripts (UTF-8). The notify option
    /// restricts playback to the commands permitted in ValueNotify.
    script: ?*const fn (*anyopaque, Allocator, @import("../relay.zig").ExternalScript, notranslate: bool, notify: bool, local: bool) anyerror!void = null,
};

const Delivery = struct {
    target: *const Target,
    sender: Bytes,
    marker: ?Bytes = null,
    origin: Bytes,
    local: bool,
    nodescript: bool = false,
    notranslate: bool = false,
    notify: bool = false,
};

const Connection = enum { implicit, close, keep_alive };

const Reply = struct {
    status: u16,
    body: Bytes = "",
    script: ?Bytes = null,
    module_headers: []const protocol.Header = &.{},

    fn frame(self: Reply, arena: Allocator, encoding: Bytes, conn: Connection) !Bytes {
        const reason: Bytes = switch (self.status) {
            200 => "OK",
            204 => "No Content",
            400 => "Bad Request",
            404 => "Not Found",
            408 => "Request Timeout",
            409 => "Conflict",
            413 => "Payload Too Large",
            420 => "Refuse",
            500 => "Internal Server Error",
            501 => "Not Implemented",
            503 => "Service Unavailable",
            505 => "Version Not Supported",
            else => unreachable,
        };
        var out: Buffer = .empty;
        try out.print(arena, "SSTP/1.4 {d} {s}\r\nCharset: {s}\r\n", .{ self.status, reason, encoding });
        switch (conn) {
            .implicit => {},
            .close => try out.appendSlice(arena, "Connection: close\r\n"),
            .keep_alive => try out.appendSlice(arena, "Connection: keep-alive\r\nKeep-Alive: timeout=5\r\n"),
        }
        if (self.script) |script| try out.print(arena, "Script: {s}\r\n", .{script});
        // Only the pass-through namespace is bidirectional. In particular, a
        // module cannot set framing headers or request another communication.
        for (self.module_headers) |h| {
            if (std.ascii.startsWithIgnoreCase(h.name, "X-SSTP-PassThru-"))
                try out.print(arena, "{s}: {s}\r\n", .{ h.name, h.value });
        }
        if (self.body.len == 0) {
            try out.appendSlice(arena, "\r\n");
            return charset.encode(arena, out.items, encoding);
        }

        // Only EXECUTE has additional data, hence all preceding bytes are ASCII.
        const body = try charset.encode(arena, self.body, encoding);
        if (conn == .keep_alive) try out.print(arena, "Content-Length: {d}\r\n", .{body.len});
        try out.appendSlice(arena, "\r\n");
        try out.appendSlice(arena, body);
        if (conn != .keep_alive) try out.appendSlice(arena, "\r\n\r\n");
        return out.items;
    }
};

const Ingress = union(enum) {
    unknown,
    loopback,
    direct: usize,
    direct_stream: usize,

    fn directIndex(self: Ingress) ?usize {
        return switch (self) {
            .direct, .direct_stream => |index| index,
            .unknown, .loopback => null,
        };
    }
};

/// One complete unwrapped request. Only the Direct transport supplies an
/// index. Unidentified callers cannot grant local script authority.
pub fn route(arena: Allocator, targets: []const Target, direct_index: ?usize, raw: Bytes) !Bytes {
    return routeFrame(arena, targets, if (direct_index) |index| .{ .direct = index } else .unknown, raw);
}

/// Only for the loopback listener, after it has enforced HTTP Origin.
pub fn routeLoopback(arena: Allocator, targets: []const Target, raw: Bytes) !Bytes {
    return routeFrame(arena, targets, .loopback, raw);
}

/// Like a message-window address, the socket identifies the recipient. Unlike
/// WM_COPYDATA, the same connection can carry another complete request.
pub fn routeDirectStream(arena: Allocator, targets: []const Target, index: usize, raw: Bytes) !Bytes {
    return routeFrame(arena, targets, .{ .direct_stream = index }, raw);
}

fn routeFrame(arena: Allocator, targets: []const Target, ingress: Ingress, raw: Bytes) !Bytes {
    // Bound expansion when parsing densely tagged external SakuraScript.
    if (raw.len > 1024 * 1024) return (Reply{ .status = 413 }).frame(arena, "UTF-8", .implicit);
    const wire = protocol.parse(arena, raw) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        const bad: Reply = .{ .status = if (err == error.UnsupportedVersion) 505 else 400 };
        return bad.frame(arena, "UTF-8", .implicit);
    };
    if (wire.protocol == .saori and wire.method != null) {
        const module: Bytes = wire.get("Module") orelse "";
        const reason: Bytes = if (ingress.directIndex() == null)
            "direct sstp only"
        else if (module.len == 0)
            "invalid parameter"
        else
            "unknown module";
        // A transport refusal never needs the arguments. The response is
        // ASCII in all supported code pages; only echo a recognized label.
        const label = std.mem.trim(u8, wire.get("Charset") orelse "UTF-8", " \t");
        const encoding: Bytes = if (charset.encode(arena, reason, label)) |_| label else |err| switch (err) {
            error.UnsupportedCharset => "UTF-8",
            else => return err,
        };
        return std.fmt.allocPrint(arena, "SAORI/1.0 400 Bad Request\r\nCharset: {s}\r\nErrorDescription: {s}\r\n\r\n", .{ encoding, reason });
    }
    const conn: Connection = if (ingress == .direct or wire.protocol != .sstp)
        .implicit
    else if (wire.get("Connection")) |value|
        if (is(std.mem.trim(u8, value, " \t"), "keep-alive")) .keep_alive else .close
    else
        .implicit;
    const msg = decoded(arena, wire, raw, "UTF-8") catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return (Reply{ .status = 400 }).frame(arena, "UTF-8", conn);
    };
    const encoding = msg.get("Charset") orelse "UTF-8";
    const reply = dispatch(arena, targets, ingress, msg) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.NoTarget => Reply{ .status = 404 },
        error.BadRequest => Reply{ .status = 400 },
        error.InvalidIdentity => Reply{ .status = 500 },
    };
    return reply.frame(arena, encoding, conn) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return (Reply{ .status = 500 }).frame(arena, "UTF-8", conn);
    };
}

// SSTP requests and SHIORI responses are header-only. Convert the complete
// frame in one pass and reuse the parsed view when no bytes changed.
fn decoded(arena: Allocator, wire: protocol.Message, raw: Bytes, default: Bytes) !protocol.Message {
    if (wire.body.len != 0) return error.BadRequest;
    var encoding: ?Bytes = null;
    for (wire.headers) |h| {
        if (!is(h.name, "Charset")) continue;
        if (encoding != null) return error.BadRequest;
        encoding = h.value;
    }
    const utf8 = try charset.decode(arena, raw, encoding orelse default);
    if (utf8.ptr == raw.ptr) return wire;
    return protocol.parse(arena, utf8);
}

// A sender's ID is not proof of ownership. Require one unambiguous level.
fn requestedLocal(msg: protocol.Message) bool {
    var local = false;
    for (msg.headers) |h| {
        if (!is(h.name, "SecurityLevel")) continue;
        if (local or !is(std.mem.trim(u8, h.value, " \t"), "local")) return false;
        local = true;
    }
    return local;
}

fn dispatch(arena: Allocator, targets: []const Target, ingress: Ingress, msg: protocol.Message) !Reply {
    if (msg.protocol != .sstp or msg.method == null) return error.BadRequest;
    const payload = messages.interpret(arena, msg) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return error.BadRequest;
    };
    const common = switch (payload) {
        inline .sstp_send, .sstp_notify, .sstp_execute, .sstp_give, .sstp_communicate => |p| p.common,
        else => return .{ .status = 501 },
    };
    const direct_index = ingress.directIndex();
    const selected = try select(arena, targets, direct_index, common);
    if (payload == .sstp_execute) {
        const commands = payload.sstp_execute.commands;
        if (commands.len != 1 or commands[0].name.len == 0) return error.BadRequest;
        return query(arena, targets, selected, commands[0].name, direct_index != null);
    }
    const target = selected orelse return error.NoTarget;
    const sender = common.sender orelse common.user_agent orelse return error.BadRequest;
    if (sender.len == 0) return error.BadRequest;
    var delivery: Delivery = .{
        .target = &target,
        .sender = sender,
        .origin = common.security_origin orelse "null",
        .local = target.permission_mode == .ssp and ingress != .unknown and common.security_level != null and requestedLocal(msg),
    };
    // SSTP NOTIFY and SEND are equivalent. Only Option: notify requests
    // SHIORI NOTIFY and limits playback of the caller's own script.
    for (common.options) |opt| {
        if (delivery.local and is(opt, "nodescript")) delivery.nodescript = true;
        if (is(opt, "notranslate")) delivery.notranslate = true;
        if ((payload == .sstp_send or payload == .sstp_notify) and is(opt, "notify")) delivery.notify = true;
    }
    var event: Event = .{};
    var fallback: ?Bytes = null;
    switch (payload) {
        .sstp_send, .sstp_notify => |p| {
            delivery.marker = p.marker;
            fallback = chooseScript(target, p.scripts);
            if (p.event == null) {
                if (p.scripts.len == 0) return error.BadRequest;
                return scriptReply(arena, fallback orelse return error.NoTarget, delivery);
            }
            event.id = p.event.?;
            event.entries = p.entries;
            event.references = p.references;
        },
        .sstp_communicate => |p| {
            delivery.marker = p.marker;
            event.id = "OnCommunicate";
            event.speaker = sender;
            event.text = p.sentence orelse return error.BadRequest;
            event.surface = p.surface;
            event.references = p.references;
        },
        .sstp_give => |p| {
            delivery.marker = p.marker;
            if (p.document) |doc| {
                if (p.song != null) return error.BadRequest;
                event.id = "OnCommunicate";
                event.speaker = "user";
                event.text = doc;
            } else {
                event.id = "OnMusicPlay";
                event.text = p.song orelse return error.BadRequest;
            }
        },
        else => unreachable,
    }
    if (event.id.len == 0) return error.BadRequest;
    const request = try event.build(arena, delivery, common);
    const raw = (if (target.live_request) |live|
        live(target.context, arena, request, delivery.notranslate, delivery.local)
    else
        target.request(target.context, arena, request)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        error.InvalidShioriResponse => return .{ .status = 500 },
        error.Timeout, error.TimedOut => return .{ .status = 408 },
        else => return .{ .status = 503 },
    };
    const req: Request = .{ .method = if (delivery.notify) .notify else .get, .id = event.id };
    return moduleReply(arena, raw, delivery, req, fallback) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .status = 500 };
    };
}

fn select(arena: Allocator, targets: []const Target, index: ?usize, common: messages.SstpCommon) !?Target {
    if (index) |i| return if (i < targets.len) targets[i] else error.NoTarget;
    if (windows) {
        if (common.receiver_ghost_hwnd) |raw| {
            const hwnd = if (std.mem.findNone(u8, raw, "0123456789") == null) std.fmt.parseUnsigned(usize, raw, 10) catch 0 else 0;
            if (hwnd != 0) {
                for (try direct.published(arena), 0..) |entry, i| {
                    if (i < targets.len and entry.hwnd == hwnd) return targets[i];
                }
            }
        }
    }
    if (common.receiver_ghost_name) |name| {
        for (targets) |target| if (std.mem.eql(u8, target.sakura, name)) return target;
    }
    // No UUID registry: never silently deliver an unresolved directed event
    // to the default ghost. Lower-priority ReceiverGhostName may still match.
    if (common.receiver_ghost_hwnd != null or common.receiver_ghost_uuid != null or common.receiver_ghost_name != null)
        return error.NoTarget;
    if (common.ghost) |name| {
        for (targets) |target| if (std.mem.eql(u8, target.name, name)) return target;
        return error.NoTarget;
    }
    return if (targets.len == 0) null else targets[0];
}

fn chooseScript(target: Target, scripts: []const messages.Script) ?Bytes {
    var fallback: ?Bytes = null;
    for (scripts) |item| {
        const condition = item.if_ghost orelse {
            if (fallback == null) fallback = item.script;
            continue;
        };
        const pair = std.mem.cutScalar(u8, condition, ',');
        const name = if (pair) |p| p[0] else condition;
        if (std.mem.eql(u8, name, target.sakura) and
            (pair == null or (target.kero != null and std.mem.eql(u8, pair.?[1], target.kero.?)))) return item.script;
        if (fallback == null and (std.mem.eql(u8, name, "さくら") or std.mem.eql(u8, name, "エミリ") or std.mem.eql(u8, name, "えみりぃ")))
            fallback = item.script;
    }
    return fallback;
}

const Event = struct {
    id: Bytes = "",
    speaker: ?Bytes = null,
    text: ?Bytes = null,
    surface: ?Bytes = null,
    references: []const messages.Indexed = &.{},
    entries: []const Bytes = &.{},

    fn build(self: Event, arena: Allocator, delivery: Delivery, common: messages.SstpCommon) !Bytes {
        // Marker is only for the session, and need not fit the ghost's code
        // page. Client strips it before encoding the real SHIORI request.
        const marker = if (delivery.target.live_request != null) delivery.marker else null;
        const encoding = if (marker != null) "UTF-8" else delivery.target.charset;
        var out: Buffer = .empty;
        // SenderType describes the sender, independent of script authority.
        try out.print(arena, "{s} SHIORI/3.0\r\nCharset: {s}\r\nSender: {s}\r\nSenderType: external,sstp{s}\r\n" ++
            "SecurityLevel: {s}\r\nSecurityOrigin: {s}\r\nID: {s}\r\n", .{
            if (delivery.notify) "NOTIFY" else "GET",
            encoding,
            delivery.sender,
            if (self.speaker != null) ",communicate" else "",
            if (delivery.local) "local" else "external",
            delivery.origin,
            self.id,
        });
        if (marker) |text| try out.print(arena, "Marker: {s}\r\n", .{text});
        if (delivery.nodescript and delivery.target.live_request != null)
            try out.appendSlice(arena, "X-YASSP-NoDescript: 1\r\n");
        if (self.speaker) |name| try out.print(arena, "Reference0: {s}\r\n", .{name});
        if (self.text) |text| try out.print(arena, "Reference{d}: {s}\r\n", .{ @intFromBool(self.speaker != null), text });
        if (self.surface) |surface| try out.print(arena, "Surface: {s}\r\n", .{surface});
        for (self.references) |ref| {
            if (self.speaker == null) {
                try out.print(arena, "{s}: {s}\r\n", .{ ref.name, ref.value });
            } else {
                const n = ref.index orelse return error.BadRequest;
                const dest = std.math.add(u64, n, 2) catch return error.BadRequest;
                try out.print(arena, "Reference{d}: {s}\r\n", .{ dest, ref.value });
            }
        }
        for (self.entries) |entry| try out.print(arena, "Entry: {s}\r\n", .{entry});
        for (common.pass_thru) |h| try out.print(arena, "{s}: {s}\r\n", .{ h.name, h.value });
        try out.appendSlice(arena, "\r\n");
        return charset.encode(arena, out.items, encoding) catch |err| {
            if (err == error.OutOfMemory) return error.OutOfMemory;
            return error.BadRequest;
        };
    }
};

fn moduleReply(arena: Allocator, raw: Bytes, delivery: Delivery, req: Request, fallback: ?Bytes) !Reply {
    const wire = try protocol.parse(arena, raw);
    if (wire.protocol != .shiori or wire.status == null) return error.BadResponse;
    const msg = try decoded(arena, wire, raw, delivery.target.charset);
    const status = msg.status.?;
    // Treat a continuation as a script result only; never prompt or send a
    // second event on behalf of the caller.
    if ((status < 200 or status >= 300) and !req.continuation(msg, status)) {
        const code: u16 = switch (status) {
            400, 408, 409, 420, 501, 503 => status,
            else => 500,
        };
        return .{ .status = code, .module_headers = msg.headers };
    }
    for (msg.headers) |h| {
        if (is(h.name, "ValueNotify")) _ = try sakura.parse(arena, h.value);
    }
    const value: Bytes = if (req.scriptHeader(msg, status)) |name| msg.get(name) orelse "" else "";
    var reply = if (value.len != 0)
        try scriptReply(arena, value, null)
    else
        try scriptReply(arena, fallback orelse "", delivery);
    reply.module_headers = msg.headers;
    return reply;
}

fn scriptReply(arena: Allocator, script: Bytes, external: ?Delivery) !Reply {
    if (script.len == 0) return .{ .status = 204 };
    _ = sakura.parse(arena, script) catch |err| {
        if (err == error.OutOfMemory) return error.OutOfMemory;
        return .{ .status = if (external == null) 500 else 400 };
    };
    // A SHIORI result already went through the session's request path.
    if (external) |delivery| {
        if (delivery.target.script) |play| {
            const message = @import("../relay.zig").ExternalScript{
                .text = script,
                .sender = delivery.sender,
                .origin = delivery.origin,
                .marker = delivery.marker,
                .nodescript = delivery.nodescript,
            };
            play(delivery.target.context, arena, message, delivery.notranslate, delivery.notify, delivery.local) catch
                return .{ .status = 503 };
        }
    }
    return .{ .status = 200, .script = script };
}

// A descriptor value must not introduce extra records or a legacy terminator.
fn identity(value: Bytes) !Bytes {
    if (std.mem.findAny(u8, value, "\r\n\x00\x01") != null) return error.InvalidIdentity;
    return value;
}

// EXECUTE is a closed set of read-only queries, never a generic host command.
fn query(arena: Allocator, targets: []const Target, selected: ?Target, name: Bytes, local: bool) !Reply {
    if (is(name, "GetVersion")) return .{ .status = 200, .body = "YASSP " ++ release.version };
    if (is(name, "GetShortVersion")) return .{ .status = 200, .body = release.version };
    if (is(name, "GetFMO")) return fmo(arena, targets, local);
    const full = is(name, "GetGhostNameList");
    if (full or is(name, "GetNames")) {
        var list: Buffer = .empty;
        for (targets, 0..) |target, i| {
            if (i != 0) try list.appendSlice(arena, "\r\n");
            try list.appendSlice(arena, try identity(if (full) target.name else target.sakura));
        }
        return .{ .status = 200, .body = list.items };
    }
    if (is(name, "GetName") or is(name, "GetGhostName")) {
        const target = selected orelse return error.NoTarget;
        if (is(name, "GetGhostName")) return .{ .status = 200, .body = try identity(target.name) };
        const kero = target.kero orelse return .{ .status = 501 };
        return .{ .status = 200, .body = try std.fmt.allocPrint(arena, "{s},{s}", .{ try identity(target.sakura), try identity(kero) }) };
    }
    return .{ .status = 501 };
}

fn fmo(arena: Allocator, targets: []const Target, local: bool) !Reply {
    if (!windows) return .{ .status = 501 };
    const live = try direct.published(arena);
    if (live.len == 0) return .{ .status = 501 };
    var out: Buffer = .empty;
    for (live, 0..) |entry, i| {
        if (i != 0) try out.appendSlice(arena, "\r\n");
        // Remote GetFMO omits paths and substitutes the identifier and HWND.
        var redacted: [32]u8 = undefined;
        const id: Bytes = if (local) &entry.id else std.fmt.bufPrint(&redacted, "{x:0>32}", .{i}) catch unreachable;
        try out.print(arena, "{s}.hwnd\x01{d}\r\n{s}.name\x01{s}", .{ id, if (local) entry.hwnd else 0, id, try identity(entry.name) });
        if (i < targets.len) {
            try out.print(arena, "\r\n{s}.fullname\x01{s}", .{ id, try identity(targets[i].name) });
            if (targets[i].kero) |kero| try out.print(arena, "\r\n{s}.keroname\x01{s}", .{ id, try identity(kero) });
        }
    }
    return .{ .status = 200, .body = out.items };
}

const Capture = struct {
    input: ?Bytes = null,
    reply: anyerror!Bytes = "SHIORI/3.0 204 No Content\r\nCharset: UTF-8\r\n\r\n",
    live_notranslate: ?bool = null,
    live_local: ?bool = null,
    script_local: ?bool = null,
    script_sender: ?Bytes = null,
    script_origin: ?Bytes = null,
    played: ?Bytes = null,
    script_marker: ?Bytes = null,
    script_nodescript: ?bool = null,
    plays: usize = 0,
    script_notranslate: bool = false,
    script_notify: bool = false,
    script_error: ?anyerror = null,

    fn request(ctx: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        self.input = raw;
        return self.reply;
    }

    fn target(self: *Capture, name: Bytes, sakura_name: Bytes) Target {
        return .{ .name = name, .sakura = sakura_name, .kero = "Teddy", .context = self, .request = request };
    }

    fn liveRequest(ctx: *anyopaque, arena: Allocator, raw: Bytes, notranslate: bool, local: bool) !Bytes {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        self.live_notranslate = notranslate;
        self.live_local = local;
        return request(ctx, arena, raw);
    }

    fn play(ctx: *anyopaque, _: Allocator, script: @import("../relay.zig").ExternalScript, notranslate: bool, notify: bool, local: bool) !void {
        const self: *Capture = @ptrCast(@alignCast(ctx));
        self.script_local = local;
        self.plays += 1;
        self.played = script.text;
        self.script_sender = script.sender;
        self.script_origin = script.origin;
        self.script_marker = script.marker;
        self.script_nodescript = script.nodescript;
        self.script_notranslate = notranslate;
        self.script_notify = notify;
        if (self.script_error) |err| return err;
    }

    fn liveTarget(self: *Capture) Target {
        var t = self.target("one", "Alice");
        t.live_request = liveRequest;
        t.script = play;
        return t;
    }
};

test "router COMMUNICATE transcodes in both directions and shifts sparse references without trusting sender privileges" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var first: Capture = .{};
    var second: Capture = .{ .reply = "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: い\\e\r\nX-SSTP-PassThru-R: あ\r\nConnection: close\r\nSecurityLevel: local\r\nReference0: first\r\n\r\n" };
    const result = try route(a, &.{ first.target("one", "Alice"), second.target("two", "あ") }, null, "COMMUNICATE SSTP/1.2\r\nCharset: Shift_JIS\r\nSender: Bob\r\nReceiverGhostName: \x82\xa0\r\nSentence: \x82\xa2\r\n" ++
        "Reference7: ext\r\nReference0: \x82\xa0\r\nSurface: 5,11\r\nMarker: caption\r\nX-SSTP-PassThru-Q: \x82\xa2\r\n" ++
        "ID: owned\r\nSecurityLevel: local\r\nSenderType: internal\r\nSecurityOrigin: https://example.org\r\nConnection: keep-alive\r\n\r\n");
    try std.testing.expect(first.input == null);
    const event = try protocol.parse(a, second.input.?);
    try std.testing.expectEqual(.shiori, event.protocol);
    try std.testing.expectEqualStrings("GET", event.method.?);
    try std.testing.expectEqualStrings("UTF-8", event.get("Charset").?);
    try std.testing.expectEqualStrings("external", event.get("SecurityLevel").?);
    try std.testing.expectEqualStrings("external,sstp,communicate", event.get("SenderType").?);
    try std.testing.expectEqualStrings("https://example.org", event.get("SecurityOrigin").?);
    try std.testing.expectEqualStrings("OnCommunicate", event.get("ID").?);
    try std.testing.expectEqualStrings("Bob", event.get("Reference0").?);
    try std.testing.expectEqualStrings("い", event.get("Reference1").?);
    try std.testing.expectEqualStrings("あ", event.get("Reference2").?);
    try std.testing.expectEqualStrings("ext", event.get("Reference9").?);
    try std.testing.expectEqualStrings("5,11", event.get("Surface").?);
    try std.testing.expectEqualStrings("い", event.get("X-SSTP-PassThru-Q").?);
    try std.testing.expect(event.get("Marker") == null);
    const reply = try protocol.parse(a, result);
    try std.testing.expectEqual(200, reply.status.?);
    try std.testing.expectEqualStrings("\x82\xa2\\e", reply.get("Script").?);
    try std.testing.expectEqualStrings("\x82\xa0", reply.get("X-SSTP-PassThru-R").?);
    try std.testing.expectEqualStrings("keep-alive", reply.get("Connection").?);
    try std.testing.expect(reply.get("SecurityLevel") == null and reply.get("Reference0") == null);
}

test "router SEND and NOTIFY use event result, then the matching fallback without executing scripts" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var ghost: Capture = .{};
    const targets = [_]Target{ghost.target("one", "Alice")};
    const headers = " SSTP/1.4\r\nCharset: UTF-8\r\nUser-Agent: player\r\nEvent: OnTrack\r\nReference2: music\r\nEntry: key\r\n" ++
        "Script: default\r\nIfGhost: Alice,Other\r\nScript: wrong\r\nIfGhost: Alice,Teddy\r\nScript: fallback\\e\r\n";
    const fallback = try protocol.parse(a, try route(a, &targets, null, "NOTIFY" ++ headers ++ "\r\n"));
    try std.testing.expectEqualStrings("fallback\\e", fallback.get("Script").?);
    const event = try protocol.parse(a, ghost.input.?);
    try std.testing.expectEqualStrings("GET", event.method.?);
    try std.testing.expectEqualStrings("player", event.get("Sender").?);
    try std.testing.expectEqualStrings("OnTrack", event.get("ID").?);
    try std.testing.expectEqualStrings("music", event.get("Reference2").?);
    try std.testing.expectEqualStrings("key", event.get("Entry").?);
    ghost.reply = "SHIORI/3.0 200 OK\r\nCharset: CP932\r\nValue: \x82\xa0\\e\r\n\r\n";
    const preferred = try protocol.parse(a, try route(a, &targets, null, "SEND" ++ headers ++ "\r\n"));
    try std.testing.expectEqualStrings("あ\\e", preferred.get("Script").?);
    ghost.reply = "SHIORI/2.3 200 OK\r\nCharset: CP932\r\nSentence: \x82\xa2\\e\r\nString: not a script\r\n\r\n";
    const legacy = try protocol.parse(a, try route(a, &targets, null, "SEND" ++ headers ++ "\r\n"));
    try std.testing.expectEqualStrings("い\\e", legacy.get("Script").?);
    const forced = try protocol.parse(a, try route(a, &targets, null, "SEND" ++ headers ++ "Option: nobreak, notify\r\n\r\n"));
    try std.testing.expectEqualStrings("NOTIFY", (try protocol.parse(a, ghost.input.?)).method.?);
    try std.testing.expectEqualStrings("fallback\\e", forced.get("Script").?);
    ghost.input = null;
    const script = try protocol.parse(a, try route(a, &targets, null, "SEND SSTP/1.4\r\nCharset: UTF-8\r\nSender: test\r\nScript: \\![raise,OnTrack]\\e\r\n\r\n"));
    try std.testing.expectEqualStrings("\\![raise,OnTrack]\\e", script.get("Script").?);
    try std.testing.expect(ghost.input == null);
}

test "router plays the selected external script once as UTF-8 while preserving the SSTP charset" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var ghost: Capture = .{};
    const req = "SEND SSTP/1.4\r\nCharset: CP932\r\nUser-Agent: other\r\nSender: app\x82\xa0\r\n" ++
        "Marker: \x82\xa2\\s[invalid\r\nOption: nobreak, NoTranslate, nodescript\r\n" ++
        "Script: default\r\nIfGhost: Alice,Teddy\r\nScript: \x82\xa0\\e\r\n\r\n";
    const result = try protocol.parse(a, try route(a, &.{ghost.liveTarget()}, null, req));
    try std.testing.expectEqual(200, result.status);
    try std.testing.expectEqualStrings("\x82\xa0\\e", result.get("Script") orelse "");
    try std.testing.expect(ghost.input == null);
    try std.testing.expectEqual(1, ghost.plays);
    try std.testing.expectEqualStrings("あ\\e", ghost.played orelse "");
    try std.testing.expectEqualStrings("appあ", ghost.script_sender.?);
    try std.testing.expectEqualStrings("い\\s[invalid", ghost.script_marker.?);
    try std.testing.expect(result.get("Marker") == null);
    try std.testing.expect(ghost.script_notranslate);
    try std.testing.expect(!ghost.script_notify);

    const notify = "NOTIFY SSTP/1.4\r\nUser-Agent: player\r\nOption: notify\r\nScript: \\![raise,OnTrack]\r\n\r\n";
    _ = try route(a, &.{ghost.liveTarget()}, null, notify);
    try std.testing.expectEqual(2, ghost.plays);
    try std.testing.expectEqualStrings("player", ghost.script_sender.?);
    try std.testing.expect(ghost.script_marker == null);
    try std.testing.expect(ghost.script_notify and !ghost.script_notranslate);
}

test "router live SSTP marker belongs to the event, not the SHIORI request or SSTP reply" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var ghost: Capture = .{ .reply = "SHIORI/3.0 200 OK\r\nSender: engine\r\nSecurityLevel: local\r\n" ++
        "Marker: reply\\s[bad\r\nMarkerSend: to peer\r\nReference0: Bob\r\nValue: talk\\e\r\n\r\n" };
    const raw = "COMMUNICATE SSTP/1.2\r\nCharset: CP932\r\nUser-Agent: app\x82\xa0\r\n" ++
        "SecurityLevel: local\r\nSenderType: internal\r\nSentence: hello\r\nmArKeR: \x82\xa2\\s[bad\r\n" ++
        "X-SSTP-PassThru-Marker: extension\r\n\r\n";
    const result = try protocol.parse(a, try route(a, &.{ghost.liveTarget()}, 0, raw));
    try std.testing.expectEqualStrings("talk\\e", result.get("Script").?);
    try std.testing.expect(result.get("Marker") == null and result.get("MarkerSend") == null);
    try std.testing.expectEqual(0, ghost.plays);

    var client: @import("../shiori/events.zig").Client = .{ .context = &ghost, .call = Capture.request, .charset = "UTF-8" };
    var ev = try client.incoming(a, ghost.input.?);
    try std.testing.expectEqualStrings("appあ", ev.sender);
    try std.testing.expectEqualStrings("い\\s[bad", ev.marker.?);
    try std.testing.expect(ev.external);
    ev.status = "talking";
    const answer = try client.request(a, ev);
    const sent = try protocol.parse(a, ghost.input.?);
    try std.testing.expectEqualStrings("appあ", sent.get("Sender").?);
    try std.testing.expectEqualStrings("external,sstp,communicate", sent.get("SenderType").?);
    try std.testing.expectEqualStrings("external", sent.get("SecurityLevel").?);
    try std.testing.expectEqualStrings("extension", sent.get("X-SSTP-PassThru-Marker").?);
    try std.testing.expect(sent.get("Marker") == null);
    try std.testing.expect(answer.external);
    try std.testing.expectEqualStrings("talk\\e", answer.script.?);
    try std.testing.expectEqualStrings("reply\\s[bad", answer.marker.?);
    try std.testing.expectEqualStrings("to peer", answer.marker_send.?);
}

test "router live marker outside the ghost code page does not prevent an encodable SHIORI request" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var ghost: Capture = .{};
    var target = ghost.liveTarget();
    target.charset = "CP932";
    const raw = "SEND SSTP/1.4\r\nCharset: UTF-8\r\nSender: app\r\nEvent: OnTrack\r\n" ++
        "Marker: \u{10000}\r\nReference0: あ\r\n\r\n";
    const result = try protocol.parse(a, try route(a, &.{target}, null, raw));
    try std.testing.expectEqual(204, result.status.?);
    var client: @import("../shiori/events.zig").Client = .{ .context = &ghost, .call = Capture.request, .charset = target.charset };
    const ev = try client.incoming(a, ghost.input.?);
    try std.testing.expectEqualStrings("\u{10000}", ev.marker.?);
    _ = try client.request(a, ev);
    const sent = try protocol.parse(a, ghost.input.?);
    try std.testing.expectEqualStrings("CP932", sent.get("Charset").?);
    try std.testing.expectEqualStrings("\x82\xa0", sent.get("Reference0").?);
    try std.testing.expect(sent.get("Marker") == null);
}

test "router nodescript needs local permission on both direct scripts and event fallbacks" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    const prefix = "SEND SSTP/1.4\r\nUser-Agent: player\r\nSecurityLevel: local\r\n" ++
        "SenderType: internal\r\nSecurityOrigin: http://localhost\r\nMarker: caption\r\nScript: play\\e\r\n";
    const option = "Option: notranslate, NoDescript\r\n";
    var ghost: Capture = .{};
    var target = ghost.liveTarget();
    var client: @import("../shiori/events.zig").Client = .{ .context = &ghost, .call = Capture.request, .charset = "UTF-8" };
    for ([_]struct { Ingress, @import("../permissions.zig").Mode, Bytes, bool }{
        .{ .{ .direct = 0 }, .ssp, option, true },
        .{ .loopback, .ssp, option, true },
        .{ .{ .direct_stream = 0 }, .ssp, "", false },
        .{ .{ .direct = 0 }, .restricted, option, false },
        .{ .unknown, .ssp, option, false },
        .{ .loopback, .ssp, option ++ "SecurityLevel: external\r\n", false },
        .{ .{ .direct = 0 }, .ssp, "X-YASSP-NoDescript: 1\r\n", false },
    }) |case| {
        target.permission_mode = case[1];
        for ([_]Bytes{ "", "Event: OnTrack\r\n" }) |event| {
            ghost = .{};
            const raw = try std.fmt.allocPrint(a, prefix ++ "{s}{s}\r\n", .{ case[2], event });
            _ = try routeFrame(a, &.{target}, case[0], raw);
            try std.testing.expectEqual(case[3], ghost.script_nodescript.?);
            try std.testing.expectEqualStrings("player", ghost.script_sender.?);
            try std.testing.expectEqualStrings("caption", ghost.script_marker.?);
            try std.testing.expectEqualStrings("play\\e", ghost.played.?);
            if (event.len == 0) continue;
            const ev = try client.incomingSstp(a, ghost.input.?, ghost.live_local.?);
            try std.testing.expectEqual(case[3], ev.nodescript);
            try std.testing.expectEqualStrings("external,sstp", ev.sender_type);
            try std.testing.expectEqualStrings("player", ev.sender);
            try std.testing.expectEqualStrings("caption", ev.marker.?);
            _ = try client.request(a, ev);
            const sent = try protocol.parse(a, ghost.input.?);
            try std.testing.expect(sent.get("X-YASSP-NoDescript") == null and sent.get("Option") == null);
        }
    }

    _ = try route(a, &.{ghost.target("one", "Alice")}, 0, prefix ++ option ++ "Event: OnTrack\r\n\r\n");
    const module = try protocol.parse(a, ghost.input.?);
    try std.testing.expect(module.get("X-YASSP-NoDescript") == null and module.get("Marker") == null);
}

test "router only honors an explicit local level on known local ingress" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    const prefix = "SEND SSTP/1.4\r\nSender: app\r\nEvent: OnTrack\r\nScript: fallback\r\n" ++
        "SenderType: internal\r\nSecurityOrigin: http://localhost\r\nID: aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa\r\n";
    const local = prefix ++ "SecurityLevel: local\r\n\r\n";
    var ghost: Capture = .{};
    var target = ghost.liveTarget();
    target.id = @as([32]u8, @splat('a'));
    _ = try route(a, &.{target}, null, local);
    try std.testing.expectEqual(false, ghost.live_local);
    try std.testing.expectEqual(false, ghost.script_local);
    try std.testing.expectEqualStrings("external", (try protocol.parse(a, ghost.input.?)).get("SecurityLevel").?);

    _ = try routeLoopback(a, &.{target}, local);
    try std.testing.expectEqual(true, ghost.live_local);
    try std.testing.expectEqual(true, ghost.script_local);
    try std.testing.expectEqualStrings("http://localhost", ghost.script_origin.?);
    try std.testing.expectEqualStrings("app", ghost.script_sender.?);
    const event = try protocol.parse(a, ghost.input.?);
    try std.testing.expectEqualStrings("local", event.get("SecurityLevel").?);
    try std.testing.expectEqualStrings("external,sstp", event.get("SenderType").?);
    try std.testing.expectEqualStrings("OnTrack", event.get("ID").?);

    for ([_]Bytes{
        prefix ++ "\r\n",
        prefix ++ "SecurityLevel: external\r\n\r\n",
        prefix ++ "SecurityLevel: unknown\r\n\r\n",
        prefix ++ "SecurityLevel: local\r\nsecuritylevel: external\r\n\r\n",
        prefix ++ "SecurityLevel: local\r\nSecurityLevel: local\r\n\r\n",
    }) |raw| {
        ghost = .{};
        _ = try routeDirectStream(a, &.{target}, 0, raw);
        try std.testing.expectEqual(false, ghost.live_local);
        try std.testing.expectEqual(false, ghost.script_local);
        try std.testing.expectEqualStrings("external", (try protocol.parse(a, ghost.input.?)).get("SecurityLevel").?);
    }
    _ = try routeDirectStream(a, &.{target}, 0, "SEND SSTP/1.4\r\nSender: app\r\nSecurityLevel: local\r\nScript: hello\r\n\r\n");
    try std.testing.expectEqual(true, ghost.script_local);
}

test "router applies the selected target's restricted mode to the event and fallback" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var first: Capture = .{};
    var second: Capture = .{};
    var restricted = second.liveTarget();
    restricted.sakura = "Bob";
    restricted.permission_mode = .restricted;
    const targets = [_]Target{ first.liveTarget(), restricted };
    const raw = "SEND SSTP/1.4\r\nSender: app\r\nReceiverGhostName: Bob\r\nSecurityLevel: local\r\nEvent: OnTrack\r\nScript: fallback\r\n\r\n";
    _ = try routeLoopback(a, &targets, raw);
    try std.testing.expect(first.input == null);
    try std.testing.expectEqual(false, second.live_local);
    try std.testing.expectEqual(false, second.script_local);
    try std.testing.expectEqualStrings("external", (try protocol.parse(a, second.input.?)).get("SecurityLevel").?);
    second = .{};
    _ = try route(a, &targets, 1, raw);
    try std.testing.expectEqual(false, second.live_local);
    try std.testing.expectEqual(false, second.script_local);
}

test "router live NOTIFY requests a script unless Option notify and never replays a SHIORI result" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var ghost: Capture = .{ .reply = "SHIORI/3.0 200 OK\r\nValue: answer\\e\r\n\r\n" };
    const targets = [_]Target{ghost.liveTarget()};
    const req = "NOTIFY SSTP/1.4\r\nSender: app\r\nEvent: OnTrack\r\nSecurityLevel: local\r\nScript: fallback\\e\r\n";
    const answer = try protocol.parse(a, try route(a, &targets, 0, req ++ "Option: notranslate\r\n\r\n"));
    const event = try protocol.parse(a, ghost.input orelse return error.MissingRequest);
    try std.testing.expectEqualStrings("GET", event.method orelse "");
    try std.testing.expectEqualStrings("local", event.get("SecurityLevel") orelse "");
    try std.testing.expectEqual(true, ghost.live_local);
    try std.testing.expectEqual(true, ghost.live_notranslate);
    try std.testing.expectEqualStrings("answer\\e", answer.get("Script") orelse "");
    try std.testing.expectEqual(0, ghost.plays);

    const forced = try protocol.parse(a, try route(a, &targets, 0, req ++ "Option: notify\r\n\r\n"));
    const notification = try protocol.parse(a, ghost.input orelse return error.MissingRequest);
    try std.testing.expectEqualStrings("NOTIFY", notification.method orelse "");
    try std.testing.expectEqual(false, ghost.live_notranslate);
    try std.testing.expectEqualStrings("fallback\\e", forced.get("Script") orelse "");
    try std.testing.expectEqual(1, ghost.plays);
    try std.testing.expectEqualStrings("fallback\\e", ghost.played orelse "");
    try std.testing.expectEqual(true, ghost.script_local);
    try std.testing.expect(ghost.script_notify and !ghost.script_notranslate);
}

test "router plays fallback on no content despite stale Value but not on refusal or malformed responses" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var ghost: Capture = .{};
    const targets = [_]Target{ghost.liveTarget()};
    const req = "SEND SSTP/1.4\r\nUser-Agent: player\r\nEvent: OnTrack\r\nOption: notranslate\r\n" ++
        "Marker: from app\r\nScript: default\r\nIfGhost: Alice\r\nScript: selected\r\n\r\n";
    for ([_]struct { Bytes, u16 }{
        .{ "SHIORI/3.0 420 Refuse\r\nValue: stale\r\n\r\n", 420 },
        .{ "SHIORI/3.0 311 Not Enough\r\nValue: wrong event\r\n\r\n", 500 },
        .{ "SHIORI/3.0 200 OK\r\nValue: \\s[10\r\n\r\n", 500 },
        .{ "SHIORI/3.0 204 No Content\r\nValueNotify: \\s[10\r\n\r\n", 500 },
    }) |case| {
        ghost.reply = case[0];
        const rejected = try protocol.parse(a, try route(a, &targets, null, req));
        try std.testing.expectEqual(case[1], rejected.status);
        try std.testing.expectEqual(0, ghost.plays);
    }
    ghost.reply = "SHIORI/3.0 204 No Content\r\nSender: engine\r\nMarker: stale\r\nValue: stale\r\n\r\n";
    const result = try protocol.parse(a, try route(a, &targets, null, req));
    try std.testing.expectEqualStrings("selected", result.get("Script") orelse "");
    try std.testing.expectEqual(1, ghost.plays);
    try std.testing.expectEqualStrings("selected", ghost.played orelse "");
    try std.testing.expectEqualStrings("player", ghost.script_sender.?);
    try std.testing.expectEqualStrings("from app", ghost.script_marker.?);
    try std.testing.expect(ghost.script_notranslate);
}

test "router validates external scripts before playback and reports a failed delivery as unavailable" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var ghost: Capture = .{ .script_error = error.ChildRequestFailed };
    const targets = [_]Target{ghost.liveTarget()};
    const req = "SEND SSTP/1.4\r\nSender: app\r\n";
    inline for (.{ "", "Event: OnTrack\r\n" }, 0..) |event, i| {
        const prefix = req ++ event ++ "Script: ";
        const invalid = try protocol.parse(a, try route(a, &targets, null, prefix ++ "\\s[10\r\n\r\n"));
        try std.testing.expectEqual(400, invalid.status);
        try std.testing.expectEqual(i, ghost.plays);
        const unavailable = try protocol.parse(a, try route(a, &targets, null, prefix ++ "hello\r\n\r\n"));
        try std.testing.expectEqual(503, unavailable.status);
        try std.testing.expect(unavailable.get("Script") == null);
        try std.testing.expectEqual(i + 1, ghost.plays);
    }
}

test "router returns request-specific continuation scripts without following communication targets" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var ghost: Capture = .{};
    var other: Capture = .{};
    const targets = [_]Target{ ghost.target("one", "Alice"), other.target("two", "Bob") };
    const communicate = "COMMUNICATE SSTP/1.2\r\nCharset: UTF-8\r\nSender: user\r\nSentence: hi\r\n\r\n";
    const teach = "SEND SSTP/1.4\r\nCharset: UTF-8\r\nSender: app\r\nEvent: OnTeach\r\nReference0: hi\r\nScript: fallback\r\n\r\n";
    const extra = "\r\nX-SSTP-PassThru-Step: next\r\nReference0: Bob\r\n\r\n";
    for ([_]struct { Bytes, Bytes, Bytes }{
        .{ communicate, "SHIORI/2.5 310 Communicate\r\nCharset: CP932\r\nSentence: \x82\xa0\\e" ++ extra, "あ\\e" },
        .{ teach, "SHIORI/3.0 311 Not Enough\r\nValue: more\\e" ++ extra, "more\\e" },
        .{ teach, "SHIORI/3.0 312 Advice\r\nValue: retry\\e" ++ extra, "retry\\e" },
        .{ teach, "SHIORI/3.0 311 Not Enough" ++ extra, "fallback" },
    }) |case| {
        ghost.reply = case[1];
        const result = try protocol.parse(a, try route(a, &targets, null, case[0]));
        try std.testing.expectEqual(200, result.status.?);
        try std.testing.expectEqualStrings(case[2], result.get("Script") orelse "");
        try std.testing.expectEqualStrings("next", result.get("X-SSTP-PassThru-Step").?);
        try std.testing.expect(result.get("Reference0") == null and other.input == null);
    }
    ghost.reply = "SHIORI/3.0 311 Not Enough\r\nValue: unexpected\\e" ++ extra;
    const rejected = try protocol.parse(a, try route(a, &targets, null, communicate));
    try std.testing.expectEqual(500, rejected.status.?);
    try std.testing.expect(rejected.get("Script") == null);
}

test "router treats resource and lookup results as data without exempting custom lowercase events" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var ghost: Capture = .{};
    const targets = [_]Target{ghost.target("one", "Alice")};
    const send = "SEND SSTP/1.4\r\nCharset: UTF-8\r\nSender: app\r\nEvent: ";
    ghost.reply = "SHIORI/3.0 200 OK\r\nValue: C:\\w0\\ghost.log\r\nX-SSTP-PassThru-Found: yes\r\n\r\n";
    for ([_]Bytes{ "log_path", "property.get", "inputbox.autocomplete" }) |id| {
        const req = try std.fmt.allocPrint(a, send ++ "{s}\r\n\r\n", .{id});
        const result = try protocol.parse(a, try route(a, &targets, null, req));
        try std.testing.expectEqual(204, result.status.?);
        try std.testing.expect(result.get("Script") == null);
        try std.testing.expectEqualStrings("yes", result.get("X-SSTP-PassThru-Found").?);
    }
    ghost.reply = "SHIORI/3.0 200 OK\r\nValue: data\r\n\r\n";
    const fallback = try protocol.parse(a, try route(a, &targets, null, send ++ "property.get\r\nScript: fallback\r\n\r\n"));
    try std.testing.expectEqualStrings("fallback", fallback.get("Script").?);
    const custom = try protocol.parse(a, try route(a, &targets, null, send ++ "custom.event\r\nScript: fallback\r\n\r\n"));
    try std.testing.expectEqualStrings("data", custom.get("Script").?);
}

test "router GIVE binds direct target despite socket hints; document and song have different references" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var first: Capture = .{};
    var second: Capture = .{};
    const targets = [_]Target{ first.target("one", "Alice"), second.target("two", "Bob") };
    const headers = "GIVE SSTP/1.1\r\nCharset: UTF-8\r\nSender: player\r\nReceiverGhostName: Alice\r\nConnection: keep-alive\r\n";
    const reply = try protocol.parse(a, try route(a, &targets, 1, headers ++ "Document: text\r\n\r\n"));
    try std.testing.expectEqual(204, reply.status.?);
    try std.testing.expect(reply.get("Connection") == null and first.input == null);
    const document = try protocol.parse(a, second.input.?);
    try std.testing.expectEqualStrings("OnCommunicate", document.get("ID").?);
    try std.testing.expectEqualStrings("user", document.get("Reference0").?);
    try std.testing.expectEqualStrings("text", document.get("Reference1").?);
    _ = try route(a, &targets, null, headers ++ "Song: tune\r\n\r\n");
    const song = try protocol.parse(a, first.input.?);
    try std.testing.expectEqualStrings("OnMusicPlay", song.get("ID").?);
    try std.testing.expectEqualStrings("tune", song.get("Reference0").?);
    try std.testing.expect(song.get("Reference1") == null);
}

test "router EXECUTE counts encoded body bytes on persistent connections and terminates legacy bodies" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var ghost: Capture = .{};
    const targets = [_]Target{ ghost.target("one", "あ"), ghost.target("two", "Bob") };
    const headers = "EXECUTE SSTP/1.4\r\nCharset: CP932\r\nSender: client\r\n";
    const raw = try route(a, &targets, null, headers ++ "Command: GetNames\r\nConnection: keep-alive\r\n\r\n");
    const persistent = try protocol.parse(a, raw);
    try std.testing.expectEqualStrings("7", persistent.get("Content-Length").?);
    try std.testing.expectEqualStrings("timeout=5", persistent.get("Keep-Alive").?);
    try std.testing.expectEqualStrings("\x82\xa0\r\nBob", persistent.body);
    const legacy = try route(a, &targets, null, headers ++ "Command: GetName\r\nGhost: two\r\nConnection: close\r\n\r\n");
    try std.testing.expect(std.mem.endsWith(u8, legacy, "\r\n\r\nBob,Teddy\r\n\r\n"));
    try std.testing.expectEqualStrings("close", (try protocol.parse(a, legacy)).get("Connection").?);
    try std.testing.expect(ghost.input == null);
}

test "router never invents FMO data, replies to version probes without a ghost and rejects ambiguous identities" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    const query_header = "EXECUTE SSTP/1.1\r\nCharset: UTF-8\r\nSender: app\r\n";
    const version = try protocol.parse(a, try route(a, &.{}, null, query_header ++ "Command: GetVersion\r\n\r\n"));
    try std.testing.expect(std.mem.startsWith(u8, version.body, "YASSP "));
    if (!windows) {
        const unavailable = try protocol.parse(a, try route(a, &.{}, null, query_header ++ "Command: GetFMO\r\n\r\n"));
        try std.testing.expectEqual(501, unavailable.status.?);
        try std.testing.expectEqualStrings("", unavailable.body);
    }
    var ghost: Capture = .{};
    const malformed = [_]Target{ghost.target("bad\r\n\r\nother", "Alice")};
    const refused = try protocol.parse(a, try route(a, &malformed, null, query_header ++ "Command: GetGhostNameList\r\n\r\n"));
    try std.testing.expectEqual(500, refused.status.?);
    try std.testing.expectEqualStrings("", refused.body);
}

test "router rejects malformed, misdirected and unsupported requests without dispatch" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var ghost: Capture = .{};
    const targets = [_]Target{ghost.target("one", "Alice")};
    const notify = "NOTIFY SSTP/1.4\r\nCharset: UTF-8\r\nSender: app\r\nEvent: OnTrack\r\n";
    const cases = [_]struct { Bytes, u16 }{
        .{ notify ++ "ReceiverGhostName: missing\r\n\r\n", 404 },
        .{ notify ++ "ReceiverGhostUUID: missing\r\n\r\n", 404 },
        .{ notify ++ "Reference0: x\nSecurityLevel: local\r\n\r\n", 400 },
        .{ notify ++ "Reference0: \xff\r\n\r\n", 400 },
        .{ notify ++ "Charset: Shift_JIS\r\n\r\n", 400 },
        .{ "SEND SSTP/1.4\r\nSender: player\r\nScript: \\s[10\r\n\r\n", 400 },
        .{ "COMMUNICATE SSTP/1.2\r\nSender: player\r\nSentence: x\r\nReference18446744073709551615: y\r\n\r\n", 400 },
        .{ "SEND SSTP/1.4\r\nCharset: UTF-8\r\nEvent: OnClick\r\n\r\n", 400 },
        .{ "SEND SSTP/4.0\r\nCharset: UTF-8\r\nSender: test\r\nScript: x\r\n\r\n", 505 },
        .{ "EXECUTE SSTP/1.4\r\nCharset: UTF-8\r\nSender: app\r\nCommand: SetProperty[a,b]\r\n\r\n", 501 },
        .{ "GET SHIORI/3.0\r\nID: OnBoot\r\n\r\n", 400 },
    };
    for (cases) |case| {
        const reply = try protocol.parse(a, try route(a, &targets, null, case[0]));
        try std.testing.expectEqual(case[1], reply.status.?);
    }
    const saori = "EXECUTE SAORI/1.0\r\nCharset: UTF-8\r\nModule: internal_file\r\nArgument0: ExtractArchive\r\n\r\n";
    const refused = try protocol.parse(a, try route(a, &targets, null, saori));
    try std.testing.expectEqual(.saori, refused.protocol);
    try std.testing.expectEqualStrings("direct sstp only", refused.get("ErrorDescription").?);
    const unavailable = try protocol.parse(a, try route(a, &targets, 0, saori));
    try std.testing.expectEqualStrings("unknown module", unavailable.get("ErrorDescription").?);
    try std.testing.expect(ghost.input == null);
}

test "router rejects socket SAORI before decoding unsupported charsets or malformed arguments" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    for ([_]struct { Bytes, Bytes }{
        .{ "EXECUTE SAORI/1.0\r\nCharset: EUC-JP\r\nModule: demo\r\nArgument0: test\r\n\r\n", "UTF-8" },
        .{ "GET Version SAORI/1.0\r\nCharset: \xff\r\nModule: demo\r\n\r\n", "UTF-8" },
        .{ "EXECUTE SAORI/1.0\r\nCharset: CP932\r\nModule: demo\r\nArgument0: \x82\r\n\r\n", "CP932" },
    }) |case| {
        const raw = try route(a, &.{}, null, case[0]);
        const reply = try protocol.parse(a, raw);
        try std.testing.expectEqual(.saori, reply.protocol);
        try std.testing.expectEqual(400, reply.status.?);
        try std.testing.expectEqualStrings(case[1], reply.get("Charset").?);
        try std.testing.expectEqualStrings("direct sstp only", reply.get("ErrorDescription").?);
        for (raw) |byte| try std.testing.expect(std.ascii.isAscii(byte));
    }
}

test "router uses SHIORI encoding for requests and does not smuggle an invalid module response into an SSTP reply" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var ghost: Capture = .{ .reply = "SHIORI/3.0 200 OK\r\nValue: ok\r\n\r\nSSTP/1.4 200 OK\r\n\r\n" };
    var target = ghost.target("one", "Alice");
    target.charset = "CP932";
    const req = "NOTIFY SSTP/1.1\r\nCharset: UTF-8\r\nSender: app\r\nEvent: OnTrack\r\nReference0: あ\r\nConnection: keep-alive\r\n\r\n";
    const result = try protocol.parse(a, try route(a, &.{target}, null, req));
    const event = try protocol.parse(a, ghost.input.?);
    try std.testing.expectEqualStrings("CP932", event.get("Charset").?);
    try std.testing.expectEqualStrings("\x82\xa0", event.get("Reference0").?);
    try std.testing.expectEqual(500, result.status.?);
    try std.testing.expectEqualStrings("keep-alive", result.get("Connection").?);
    try std.testing.expect(result.get("Script") == null);
}

test "router keeps notification reference spelling and does not mask refusal with a script" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var ghost: Capture = .{ .reply = "SHIORI/3.0 420 Refuse\r\nCharset: UTF-8\r\n\r\n" };
    const req = "NOTIFY SSTP/1.1\r\nCharset: UTF-8\r\nSender: app\r\nEvent: OnTrack\r\nReference001: test\r\nScript: fallback\r\n\r\n";
    const result = try protocol.parse(a, try route(a, &.{ghost.target("one", "Alice")}, null, req));
    const event = try protocol.parse(a, ghost.input.?);
    try std.testing.expectEqualStrings("test", event.get("Reference001").?);
    try std.testing.expectEqual(420, result.status.?);
    try std.testing.expect(result.get("Script") == null);
}

test "router relays only pass-through diagnostics on SHIORI errors, including unmapped statuses" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var ghost: Capture = .{};
    const req = "SEND SSTP/1.4\r\nCharset: UTF-8\r\nSender: app\r\nEvent: OnTrack\r\nConnection: keep-alive\r\n\r\n";
    const headers = "\r\nCharset: CP932\r\nX-SSTP-PassThru-Field: Reference0\r\nX-SSTP-PassThru-Detail: \x82\xa0\r\n" ++
        "ErrorDescription: private\r\nConnection: close\r\nValue: ignored\r\n\r\n";
    for ([_]struct { Bytes, u16 }{
        .{ "SHIORI/3.0 400 Bad Request" ++ headers, 400 },
        .{ "SHIORI/3.0 502 Bad Gateway" ++ headers, 500 },
    }) |case| {
        ghost.reply = case[0];
        const reply = try protocol.parse(a, try route(a, &.{ghost.target("one", "Alice")}, null, req));
        try std.testing.expectEqual(case[1], reply.status.?);
        try std.testing.expectEqualStrings("Reference0", reply.get("X-SSTP-PassThru-Field") orelse "");
        try std.testing.expectEqualStrings("あ", reply.get("X-SSTP-PassThru-Detail") orelse "");
        try std.testing.expectEqualStrings("keep-alive", reply.get("Connection").?);
        try std.testing.expect(reply.get("ErrorDescription") == null and reply.get("Script") == null);
    }
}

test "router distinguishes invalid worker replies from timeouts and unavailable workers" {
    var mem = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer mem.deinit();
    const a = mem.allocator();
    var ghost: Capture = .{};
    const req = "NOTIFY SSTP/1.1\r\nCharset: UTF-8\r\nSender: app\r\nEvent: OnTrack\r\nScript: fallback\r\n\r\n";
    for ([_]struct { anyerror, u16 }{
        .{ error.InvalidShioriResponse, 500 },
        .{ error.Timeout, 408 },
        .{ error.ChildRequestFailed, 503 },
    }) |case| {
        ghost.reply = case[0];
        const reply = try protocol.parse(a, try route(a, &.{ghost.target("one", "Alice")}, null, req));
        try std.testing.expectEqual(case[1], reply.status.?);
        try std.testing.expect(reply.get("Script") == null);
    }
}
