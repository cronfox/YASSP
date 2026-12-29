const std = @import("std");
const protocol = @import("../protocol.zig");
const wire = @import("shiori_wire");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const eql = std.ascii.eqlIgnoreCase;

/// Views borrow bytes from the message; only the lists are allocated in the
/// supplied arena. Lists follow wire order, including duplicates and empties.
/// Keep the Message itself for framing, extension headers and wire spelling.
pub const Payload = union(enum) {
    sstp_send: Send,
    sstp_notify: Send,
    sstp_execute: struct {
        common: SstpCommon,
        commands: []const Command,
        references: []const Indexed,
    },
    sstp_communicate: struct {
        common: SstpCommon,
        sentence: ?Bytes,
        surface: ?Bytes,
        marker: ?Bytes,
        age: ?Bytes,
        references: []const Indexed,
    },
    sstp_give: struct {
        common: SstpCommon,
        marker: ?Bytes,
        document: ?Bytes,
        song: ?Bytes,
    },
    sstp_response: struct {
        scripts: []const Bytes,
        pass_thru: []const protocol.Header,
        body: Bytes,
    },

    shiori2_version: Shiori2Common,
    shiori2_status: Shiori2Common,
    shiori2_sentence: Shiori2Sentence,
    shiori2_communicate: Shiori2Sentence,
    shiori2_owner_ghost: Shiori2Ghosts,
    shiori2_other_ghost: Shiori2Ghosts,
    shiori2_word: struct { common: Shiori2Common, type: ?Bytes, sentence: ?Bytes },
    shiori2_string: struct { common: Shiori2Common, id: ?Bytes },
    shiori2_teach: struct { common: Shiori2Common, word: ?Bytes, references: []const Indexed },
    shiori2_response: struct {
        sender: ?Bytes,
        charset: ?Bytes,
        security_level: ?Bytes,
        version: ?Bytes,
        status: ?Bytes,
        sentence: ?Bytes,
        word: ?Bytes,
        string: ?Bytes,
        balloon_offset: ?Bytes,
        to: ?Bytes,
        target_hwnd: ?Bytes,
        age: ?Bytes,
        surface: ?Bytes,
        references: []const Indexed,
    },

    shiori_get: ShioriEvent,
    shiori_notify: ShioriEvent,
    shiori_response: struct {
        sender: ?Bytes,
        values: []const Bytes,
        value_notify: []const Bytes,
        security_level: ?Bytes,
        marker: ?Bytes,
        error_levels: []const Bytes,
        error_descriptions: []const Bytes,
        balloon_offset: ?Bytes,
        references: []const Indexed,
        age: ?Bytes,
        marker_send: ?Bytes,
        pass_thru: []const protocol.Header,
    },

    plugin_get: PluginEvent,
    plugin_notify: PluginEvent,
    plugin_response: struct {
        target: ?Bytes,
        event: ?Bytes,
        event_options: []const Bytes,
        references: []const Indexed,
        scripts: []const Bytes,
        script_options: []const Bytes,
    },

    saori_version: SaoriRequest,
    saori_execute: SaoriRequest,
    saori_response: struct {
        result: ?Bytes,
        values: []const Indexed,
        error_description: ?Bytes,
    },

    headline_version: struct { sender: ?Bytes },
    headline_get: struct { sender: ?Bytes, path: ?Bytes, options: []const Bytes },
    headline_response: struct { value: ?Bytes, request_charset: ?Bytes, rows: []const Headline },

    other: struct { method: Bytes },
};

/// The suffix is decimal only. Preserve its original spelling in `name`
/// even when it is too large to represent (`index == null`). Never use a
/// remote index to size an array or silently fill in absent positions.
pub const Indexed = struct { name: Bytes, index: ?u64, value: Bytes };
pub const Script = struct { if_ghost: ?Bytes, script: Bytes };
pub const Command = struct { name: Bytes, parameters: []const Bytes };
pub const Headline = struct { text: Bytes, url: ?Bytes };

pub const SstpCommon = struct {
    sender: ?Bytes,
    user_agent: ?Bytes,
    security_level: ?Bytes,
    security_origin: ?Bytes,
    id: ?Bytes,
    hwnd: ?Bytes,
    ghost: ?Bytes,
    receiver_ghost_name: ?Bytes,
    receiver_ghost_uuid: ?Bytes,
    receiver_ghost_hwnd: ?Bytes,
    options: []const Bytes,
    pass_thru: []const protocol.Header,
};

pub const Send = struct {
    common: SstpCommon,
    marker: ?Bytes,
    event: ?Bytes,
    entries: []const Bytes,
    scripts: []const Script,
    references: []const Indexed,
};

pub const Shiori2Common = struct {
    sender: ?Bytes,
    charset: ?Bytes,
    security_level: ?Bytes,
};

pub const Shiori2Sentence = struct {
    common: Shiori2Common,
    event: ?Bytes,
    sentence: ?Bytes,
    age: ?Bytes,
    surface: ?Bytes,
    references: []const Indexed,
};

pub const Shiori2Ghosts = struct { common: Shiori2Common, ghosts: []const Shiori2Ghost };

/// Keep the original row even for incomplete or extended GhostEx records.
pub const Shiori2Ghost = struct {
    header: Bytes,
    raw: Bytes,
    name: Bytes,
    sakura_surface: ?Bytes,
    kero_surface: ?Bytes,
};

pub const ShioriEvent = struct {
    sender: ?Bytes,
    sender_types: []const Bytes,
    security_level: ?Bytes,
    security_origin: ?Bytes,
    status: []const Bytes,
    id: ?Bytes,
    base_id: ?Bytes,
    references: []const Indexed,
    surface: ?Bytes,
    pass_thru: []const protocol.Header,
};

pub const PluginEvent = struct { sender: ?Bytes, id: ?Bytes, references: []const Indexed };

pub const SaoriRequest = struct {
    sender: ?Bytes,
    security_level: ?Bytes,
    module: ?Bytes,
    hwnd: ?Bytes,
    arguments: []const Indexed,
};

/// Interpret, don't execute or authorize. In particular SecurityLevel is
/// only the sender's claim, and references retain their protocol's numbering.
pub fn interpret(arena: Allocator, msg: protocol.Message) !Payload {
    const method = msg.method orelse return response(arena, msg);
    switch (msg.protocol) {
        .sstp => {
            const common: SstpCommon = .{
                .sender = msg.get("Sender"),
                .user_agent = msg.get("User-Agent"),
                .security_level = msg.get("SecurityLevel"),
                .security_origin = msg.get("SecurityOrigin"),
                .id = msg.get("ID"),
                .hwnd = msg.get("HWnd"),
                .ghost = msg.get("Ghost"),
                .receiver_ghost_name = msg.get("ReceiverGhostName"),
                .receiver_ghost_uuid = msg.get("ReceiverGhostUUID"),
                .receiver_ghost_hwnd = msg.get("ReceiverGhostHWnd"),
                .options = try values(arena, msg, "Option", .flags),
                .pass_thru = try passThru(arena, msg),
            };
            if (eql(method, "SEND") or eql(method, "NOTIFY")) {
                const event: Send = .{
                    .common = common,
                    .marker = msg.get("Marker"),
                    .event = msg.get("Event"),
                    .entries = try values(arena, msg, "Entry", .whole),
                    .scripts = try scripts(arena, msg),
                    .references = try indexed(arena, msg, "Reference"),
                };
                return if (eql(method, "SEND")) .{ .sstp_send = event } else .{ .sstp_notify = event };
            }
            if (eql(method, "EXECUTE")) return .{ .sstp_execute = .{
                .common = common,
                .commands = try commands(arena, msg),
                .references = try indexed(arena, msg, "Reference"),
            } };
            if (eql(method, "COMMUNICATE")) return .{ .sstp_communicate = .{
                .common = common,
                .sentence = msg.get("Sentence"),
                .surface = msg.get("Surface"),
                .marker = msg.get("Marker"),
                .age = msg.get("Age"),
                .references = try indexed(arena, msg, "Reference"),
            } };
            if (eql(method, "GIVE")) return .{ .sstp_give = .{
                .common = common,
                .marker = msg.get("Marker"),
                .document = msg.get("Document"),
                .song = msg.get("Song"),
            } };
        },
        .shiori => if (wire.classify(msg.version, method)) |kind| return shioriRequest(arena, msg, kind),
        .plugin => if (eql(method, "GET") or eql(method, "NOTIFY")) {
            const event: PluginEvent = .{
                .sender = msg.get("Sender"),
                .id = msg.get("ID"),
                .references = try indexed(arena, msg, "Reference"),
            };
            return if (eql(method, "GET")) .{ .plugin_get = event } else .{ .plugin_notify = event };
        },
        .saori => if (eql(method, "GET Version") or eql(method, "EXECUTE")) {
            const request: SaoriRequest = .{
                .sender = msg.get("Sender"),
                .security_level = msg.get("SecurityLevel"),
                .module = msg.get("Module"),
                .hwnd = msg.get("HWnd"),
                .arguments = try indexed(arena, msg, "Argument"),
            };
            return if (eql(method, "EXECUTE")) .{ .saori_execute = request } else .{ .saori_version = request };
        },
        .headline => {
            if (eql(method, "GET Version")) return .{ .headline_version = .{ .sender = msg.get("Sender") } };
            if (eql(method, "GET Headline")) return .{ .headline_get = .{
                .sender = msg.get("Sender"),
                .path = msg.get("Path"),
                .options = try values(arena, msg, "Option", .flags),
            } };
        },
    }
    return .{ .other = .{ .method = method } };
}

fn shioriRequest(arena: Allocator, msg: protocol.Message, kind: wire.Method) !Payload {
    const common: Shiori2Common = .{
        .sender = msg.get("Sender"),
        .charset = msg.get("Charset"),
        .security_level = msg.get("SecurityLevel"),
    };
    switch (kind) {
        .version => return .{ .shiori2_version = common },
        .status => return .{ .shiori2_status = common },
        .sentence, .communicate => {
            const sentence: Shiori2Sentence = .{
                .common = common,
                .event = msg.get("Event"),
                .sentence = msg.get("Sentence"),
                .age = msg.get("Age"),
                .surface = msg.get("Surface"),
                .references = try indexed(arena, msg, "Reference"),
            };
            return if (kind == .sentence) .{ .shiori2_sentence = sentence } else .{ .shiori2_communicate = sentence };
        },
        .word => return .{ .shiori2_word = .{
            .common = common,
            .type = msg.get("Type"),
            .sentence = msg.get("Sentence"),
        } },
        .string => return .{ .shiori2_string = .{ .common = common, .id = msg.get("ID") } },
        .teach => return .{ .shiori2_teach = .{
            .common = common,
            .word = msg.get("Word"),
            .references = try indexed(arena, msg, "Reference"),
        } },
        .owner_ghost, .other_ghost => {
            var rows: std.ArrayList(Shiori2Ghost) = .empty;
            for (msg.headers) |h| {
                const extended = eql(h.name, "GhostEx");
                if (!extended and !eql(h.name, "Ghost")) continue;
                var parts = std.mem.splitScalar(u8, h.value, 1);
                try rows.append(arena, .{
                    .header = h.name,
                    .raw = h.value,
                    .name = if (extended) parts.first() else h.value,
                    .sakura_surface = if (extended) parts.next() else null,
                    .kero_surface = if (extended) parts.next() else null,
                });
            }
            const names: Shiori2Ghosts = .{ .common = common, .ghosts = rows.items };
            return if (kind == .owner_ghost) .{ .shiori2_owner_ghost = names } else .{ .shiori2_other_ghost = names };
        },
        .get, .notify => {
            const event: ShioriEvent = .{
                .sender = common.sender,
                .sender_types = try values(arena, msg, "SenderType", .flags),
                .security_level = common.security_level,
                .security_origin = msg.get("SecurityOrigin"),
                .status = try values(arena, msg, "Status", .flags),
                .id = msg.get("ID"),
                .base_id = msg.get("BaseID"),
                .references = try indexed(arena, msg, "Reference"),
                .surface = msg.get("Surface"),
                .pass_thru = try passThru(arena, msg),
            };
            return if (kind == .get) .{ .shiori_get = event } else .{ .shiori_notify = event };
        },
    }
}

// The status line does not echo the request method. Preserve all applicable
// fields rather than guessing which method elicited the response.
fn response(arena: Allocator, msg: protocol.Message) !Payload {
    return switch (msg.protocol) {
        .sstp => .{ .sstp_response = .{
            .scripts = try values(arena, msg, "Script", .whole),
            .pass_thru = try passThru(arena, msg),
            .body = msg.body,
        } },
        .shiori => if (wire.legacy(msg.version)) .{ .shiori2_response = .{
            .sender = msg.get("Sender"),
            .charset = msg.get("Charset"),
            .security_level = msg.get("SecurityLevel"),
            .version = msg.get("Version"),
            .status = msg.get("Status"),
            .sentence = msg.get("Sentence"),
            .word = msg.get("Word"),
            .string = msg.get("String"),
            .balloon_offset = msg.get("BalloonOffset"),
            .to = msg.get("To"),
            .target_hwnd = msg.get("TargetHWnd"),
            .age = msg.get("Age"),
            .surface = msg.get("Surface"),
            .references = try indexed(arena, msg, "Reference"),
        } } else .{ .shiori_response = .{
            .sender = msg.get("Sender"),
            .values = try values(arena, msg, "Value", .whole),
            .value_notify = try values(arena, msg, "ValueNotify", .whole),
            .security_level = msg.get("SecurityLevel"),
            .marker = msg.get("Marker"),
            .error_levels = try values(arena, msg, "ErrorLevel", .diagnostics),
            .error_descriptions = try values(arena, msg, "ErrorDescription", .diagnostics),
            .balloon_offset = msg.get("BalloonOffset"),
            .references = try indexed(arena, msg, "Reference"),
            .age = msg.get("Age"),
            .marker_send = msg.get("MarkerSend"),
            .pass_thru = try passThru(arena, msg),
        } },
        .plugin => .{ .plugin_response = .{
            .target = msg.get("Target"),
            .event = msg.get("Event"),
            .event_options = try values(arena, msg, "EventOption", .flags),
            .references = try indexed(arena, msg, "Reference"),
            .scripts = try values(arena, msg, "Script", .whole),
            .script_options = try values(arena, msg, "ScriptOption", .flags),
        } },
        .saori => .{ .saori_response = .{
            .result = msg.get("Result"),
            .values = try indexed(arena, msg, "Value"),
            .error_description = msg.get("ErrorDescription"),
        } },
        .headline => .{ .headline_response = .{
            .value = msg.get("Value"),
            .request_charset = msg.get("RequestCharset"),
            .rows = try headlines(arena, msg),
        } },
    };
}

fn indexed(arena: Allocator, msg: protocol.Message, prefix: Bytes) ![]const Indexed {
    var result: std.ArrayList(Indexed) = .empty;
    headers: for (msg.headers) |h| {
        if (h.name.len <= prefix.len or !std.ascii.startsWithIgnoreCase(h.name, prefix)) continue;
        const digits = h.name[prefix.len..];
        for (digits) |c| if (!std.ascii.isDigit(c)) continue :headers;
        try result.append(arena, .{
            .name = h.name,
            .index = std.fmt.parseInt(u64, digits, 10) catch null,
            .value = h.value,
        });
    }
    return result.items;
}

fn passThru(arena: Allocator, msg: protocol.Message) ![]const protocol.Header {
    var result: std.ArrayList(protocol.Header) = .empty;
    for (msg.headers) |h| {
        if (std.ascii.startsWithIgnoreCase(h.name, "X-SSTP-PassThru-")) try result.append(arena, h);
    }
    return result.items;
}

fn values(arena: Allocator, msg: protocol.Message, name: Bytes, mode: enum { whole, flags, diagnostics }) ![]const Bytes {
    var result: std.ArrayList(Bytes) = .empty;
    for (msg.headers) |h| {
        if (!eql(h.name, name)) continue;
        if (mode == .whole) {
            try result.append(arena, h.value);
        } else {
            var parts = std.mem.splitScalar(u8, h.value, if (mode == .flags) ',' else 1);
            while (parts.next()) |part| {
                try result.append(arena, if (mode == .flags) std.mem.trim(u8, part, " \t") else part);
            }
        }
    }
    return result.items;
}

fn scripts(arena: Allocator, msg: protocol.Message) ![]const Script {
    var result: std.ArrayList(Script) = .empty;
    for (msg.headers, 0..) |h, i| {
        if (!eql(h.name, "Script")) continue;
        const targeted = i > 0 and eql(msg.headers[i - 1].name, "IfGhost");
        try result.append(arena, .{
            .if_ghost = if (targeted) msg.headers[i - 1].value else null,
            .script = h.value,
        });
    }
    return result.items;
}

fn commands(arena: Allocator, msg: protocol.Message) ![]const Command {
    var result: std.ArrayList(Command) = .empty;
    for (msg.headers) |h| {
        if (!eql(h.name, "Command")) continue;
        var command: Command = .{ .name = h.value, .parameters = &.{} };
        if (std.mem.findScalar(u8, h.value, '[')) |open| {
            if (h.value[h.value.len - 1] == ']') {
                command.name = h.value[0..open];
                const payload = h.value[open + 1 .. h.value.len - 1];
                var args: std.ArrayList(Bytes) = .empty;
                var it = std.mem.splitScalar(u8, payload, ',');
                while (it.next()) |arg| try args.append(arena, arg);
                command.parameters = args.items;
            }
        }
        try result.append(arena, command);
    }
    return result.items;
}

fn headlines(arena: Allocator, msg: protocol.Message) ![]const Headline {
    var result: std.ArrayList(Headline) = .empty;
    for (msg.headers) |h| {
        if (!eql(h.name, "Headline")) continue;
        const sep = std.mem.findScalar(u8, h.value, 1);
        try result.append(arena, .{
            .text = h.value[0 .. sep orelse h.value.len],
            .url = if (sep) |i| h.value[i + 1 ..] else null,
        });
    }
    return result.items;
}

const testing = std.testing;

fn parsePayload(arena: Allocator, raw: Bytes) !Payload {
    return interpret(arena, try protocol.parse(arena, raw));
}

test "SEND consumes only the adjacent IfGhost and retains defaults and entry order" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p = (try parsePayload(arena.allocator(), "SEND SSTP/1.4\r\n" ++
        "Sender: Sample\r\nEvent: OnMessage\r\nScript: default\r\n" ++
        "IfGhost: Emily,Teddy\r\nScript: pair\r\nScript: another\r\n" ++
        "IfGhost: orphan\r\nEntry: first\r\nScript: fallback\r\n" ++
        "Entry: second\r\nIfGhost: 1234567890123456789012==\r\nScript: \r\n" ++
        "Option: notify, nobreak\r\nReceiverGhostName: Emily\r\n\r\n")).sstp_send;
    try testing.expectEqualStrings("OnMessage", p.event.?);
    try testing.expectEqual(5, p.scripts.len);
    try testing.expect(p.scripts[0].if_ghost == null);
    try testing.expectEqualStrings("default", p.scripts[0].script);
    try testing.expectEqualStrings("Emily,Teddy", p.scripts[1].if_ghost.?);
    try testing.expectEqualStrings("pair", p.scripts[1].script);
    try testing.expect(p.scripts[2].if_ghost == null and p.scripts[3].if_ghost == null);
    try testing.expectEqualStrings("1234567890123456789012==", p.scripts[4].if_ghost.?);
    try testing.expectEqualStrings("", p.scripts[4].script);
    try testing.expectEqualStrings("first", p.entries[0]);
    try testing.expectEqualStrings("second", p.entries[1]);
    try testing.expectEqualStrings("nobreak", p.common.options[1]);
    try testing.expectEqualStrings("Emily", p.common.receiver_ghost_name.?);
}

test "NOTIFY retains fallback scripts, duplicate pass-throughs and sparse references" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p = (try parsePayload(arena.allocator(), "NOTIFY SSTP/1.1\r\n" ++
        "Event: OnMusicPlay\r\nMarker: title,artist\r\nReference12: high\r\nReference0: \r\nReference12: again\r\n" ++
        "IfGhost: Sakura\r\nScript: only\r\nX-SSTP-PassThru-A: first\r\nX-SSTP-PassThru-A: next\r\n\r\n")).sstp_notify;
    try testing.expectEqualStrings("Sakura", p.scripts[0].if_ghost.?);
    try testing.expectEqualStrings("title,artist", p.marker.?);
    try testing.expectEqual(12, p.references[0].index.?);
    try testing.expectEqual(0, p.references[1].index.?);
    try testing.expectEqualStrings("", p.references[1].value);
    try testing.expectEqualStrings("again", p.references[2].value);
    try testing.expectEqualStrings("next", p.common.pass_thru[1].value);
}

test "EXECUTE separates bracket arguments including empty positions from unsplit references" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p = (try parsePayload(arena.allocator(), "EXECUTE SSTP/1.1\r\n" ++
        "Command: DumpSurface[path,,0,]\r\nReference2: 0,1,5\r\nCommand: GetVersion\r\n\r\n")).sstp_execute;
    try testing.expectEqualStrings("DumpSurface", p.commands[0].name);
    try testing.expectEqual(4, p.commands[0].parameters.len);
    try testing.expectEqualStrings("", p.commands[0].parameters[1]);
    try testing.expectEqualStrings("", p.commands[0].parameters[3]);
    try testing.expectEqualStrings("0,1,5", p.references[0].value);
    try testing.expectEqualStrings("GetVersion", p.commands[1].name);
    try testing.expectEqual(0, p.commands[1].parameters.len);
}

test "COMMUNICATE does not renumber wire references; GIVE distinguishes empty documents from songs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p = (try parsePayload(arena.allocator(), "COMMUNICATE SSTP/1.2\r\n" ++
        "Sender: Emily\r\nSentence: hello, there\r\nSurface: 5,11\r\nReference0: extra\r\n\r\n")).sstp_communicate;
    try testing.expectEqualStrings("hello, there", p.sentence.?);
    try testing.expectEqualStrings("5,11", p.surface.?);
    try testing.expectEqual(0, p.references[0].index.?);
    const give = (try parsePayload(arena.allocator(), "GIVE SSTP/1.1\r\nDocument: \r\nSong: Name\r\nMarker: \r\n\r\n")).sstp_give;
    try testing.expectEqualStrings("", give.marker.?);
    try testing.expectEqualStrings("", give.document.?);
    try testing.expectEqualStrings("Name", give.song.?);
}

test "SSTP response retains additional data including empty lines and no charset" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const data = "one\r\n\r\nthree";
    const p = (try parsePayload(arena.allocator(), "SSTP/1.4 200 OK\r\n\r\n" ++ data ++ "\r\n\r\n")).sstp_response;
    try testing.expectEqualStrings(data, p.body);
}

test "SHIORI/2 sentence events use Event, not ID, and preserve sparse and repeated references" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try parsePayload(a, "Get Sentence SHIORI/2.2\r\n" ++
        "Sender: さくら\r\nSecurityLevel: external\r\nEvent: OnDisplayChange\r\nID: unrelated\r\n" ++
        "Reference2: 1024\r\nReference0: \r\nReference2: 二\r\nReference-1: ignored\r\n\r\n")).shiori2_sentence;
    try testing.expectEqualStrings("さくら", p.common.sender.?);
    try testing.expectEqualStrings("external", p.common.security_level.?);
    try testing.expectEqualStrings("OnDisplayChange", p.event.?);
    try testing.expect(p.sentence == null);
    try testing.expectEqual(3, p.references.len);
    try testing.expectEqual(2, p.references[0].index.?);
    try testing.expectEqualStrings("", p.references[1].value);
    try testing.expectEqualStrings("二", p.references[2].value);
    const bare = try parsePayload(a, "GET SHIORI/2.5\r\nID: OnBoot\r\n\r\n");
    try testing.expect(bare == .other);
    const modern = try parsePayload(a, "GET SHIORI/3.0\r\nEvent: unrelated\r\nID: OnBoot\r\n\r\n");
    try testing.expectEqualStrings("OnBoot", modern.shiori_get.id.?);
}

test "SHIORI/2 ghost lists retain mixed order, missing versus empty surfaces and unknown fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const owner = try parsePayload(a, "NOTIFY OwnerGhostName SHIORI/2.0\r\nGhost: さくら\r\n\r\n");
    try testing.expectEqualStrings("さくら", owner.shiori2_owner_ghost.ghosts[0].name);
    const others = try parsePayload(a, "NOTIFY OtherGhostName SHIORI/2.3b\r\n" ++
        "GhostEx: なる\x010\x0110\r\nGhost: まゆら\r\nGhost: まゆら\r\n" ++
        "ghostex: \x82\xa0\x01\r\nGhostEx: X\x012\x013\x01extension\r\n\r\n");
    const ghosts = others.shiori2_other_ghost.ghosts;
    try testing.expectEqual(5, ghosts.len);
    try testing.expectEqualStrings("なる", ghosts[0].name);
    try testing.expectEqualStrings("0", ghosts[0].sakura_surface.?);
    try testing.expectEqualStrings("10", ghosts[0].kero_surface.?);
    try testing.expectEqualStrings("まゆら", ghosts[1].name);
    try testing.expectEqualStrings("まゆら", ghosts[2].name);
    try testing.expectEqualStrings("ghostex", ghosts[3].header);
    try testing.expectEqualStrings("\x82\xa0", ghosts[3].name);
    try testing.expectEqualStrings("", ghosts[3].sakura_surface.?);
    try testing.expect(ghosts[3].kero_surface == null);
    try testing.expectEqualStrings("3", ghosts[4].kero_surface.?);
    try testing.expectEqualStrings("X\x012\x013\x01extension", ghosts[4].raw);
    const alone = try parsePayload(a, "NOTIFY OtherGhostName SHIORI/2.3\r\n\r\n");
    try testing.expectEqual(0, alone.shiori2_other_ghost.ghosts.len);
}

test "SHIORI/2 distinguishes word extraction, type lookup, resource strings and status" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const probe = try parsePayload(a, "GET Version SHIORI/2.0\r\nCharset: Shift_JIS\r\n\r\n");
    try testing.expectEqualStrings("Shift_JIS", probe.shiori2_version.charset.?);
    const status = try parsePayload(a, "GET Status SHIORI/2.0\r\nSender: Nobody\r\n\r\n");
    try testing.expectEqualStrings("Nobody", status.shiori2_status.sender.?);
    const lookup = try parsePayload(a, "GET Word SHIORI/2.0\r\nType: \\ms\r\n\r\n");
    try testing.expectEqualStrings("\\ms", lookup.shiori2_word.type.?);
    try testing.expect(lookup.shiori2_word.sentence == null);
    const extract = try parsePayload(a, "GET Word SHIORI/2.0\r\nSentence: おはよう\r\n\r\n");
    try testing.expectEqualStrings("おはよう", extract.shiori2_word.sentence.?);
    try testing.expect(extract.shiori2_word.type == null);
    const resource = try parsePayload(a, "GET String SHIORI/2.5\r\nID: sakura.recommendsites\r\n\r\n");
    try testing.expectEqualStrings("sakura.recommendsites", resource.shiori2_string.id.?);
    const reply = (try parsePayload(a, "SHIORI/2.5 200 OK\r\nVersion: 5.0\r\nStatus: 1,2,3,4,5,6\r\n" ++
        "String: 桜\x01url\x01\x02猫\x01other\r\nWord: 桜\x01\\ms\x02\r\nValue: unrelated\r\n\r\n")).shiori2_response;
    try testing.expectEqualStrings("5.0", reply.version.?);
    try testing.expectEqualStrings("1,2,3,4,5,6", reply.status.?);
    try testing.expectEqualStrings("桜\x01url\x01\x02猫\x01other", reply.string.?);
    try testing.expectEqualStrings("桜\x01\\ms\x02", reply.word.?);
    try testing.expect(reply.sentence == null);
}

test "SHIORI/2 conversation preserves both addressing forms and non-200 scripts" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const p = (try parsePayload(a, "COMMUNICATE Sentence SHIORI/2.1\r\n" ++
        "Sender: さくら\r\nSentence: \\0こんにちは\\e\r\nAge: 0\r\nSurface: 0,10\r\n\r\n")).shiori2_communicate;
    try testing.expectEqualStrings("\\0こんにちは\\e", p.sentence.?);
    try testing.expectEqualStrings("0", p.age.?);
    try testing.expectEqualStrings("0,10", p.surface.?);
    const old = (try parsePayload(a, "SHIORI/2.1 310 Communicate\r\n" ++
        "TargetHWnd: 1024\r\nSentence: \\h返事\\e\r\nBalloonOffset: 0,-1\x012,3\r\n\r\n")).shiori2_response;
    try testing.expectEqualStrings("1024", old.target_hwnd.?);
    try testing.expectEqualStrings("\\h返事\\e", old.sentence.?);
    try testing.expectEqualStrings("0,-1\x012,3", old.balloon_offset.?);
    const named = (try parsePayload(a, "SHIORI/2.3 200 OK\r\nTo: なる\r\n" ++
        "Age: 1\r\nSurface: 5,11\r\nReference0: extra\r\n\r\n")).shiori2_response;
    try testing.expectEqualStrings("なる", named.to.?);
    try testing.expectEqualStrings("1", named.age.?);
    try testing.expectEqualStrings("5,11", named.surface.?);
    try testing.expectEqualStrings("extra", named.references[0].value);
}

test "SHIORI/2 TEACH has no eight-reference cap and preserves advice" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const teach = (try parsePayload(a, "TEACH SHIORI/2.4\r\nWord: 桜\r\n" ++
        "Reference9: 木\r\nReference18446744073709551616: \x82\xa0\r\n\r\n")).shiori2_teach;
    try testing.expectEqualStrings("桜", teach.word.?);
    try testing.expectEqual(9, teach.references[0].index.?);
    try testing.expect(teach.references[1].index == null);
    try testing.expectEqualStrings("Reference18446744073709551616", teach.references[1].name);
    try testing.expectEqualStrings("\x82\xa0", teach.references[1].value);
    const reply = try parsePayload(a, "SHIORI/2.4 312 Advice\r\nSentence: もう一度\r\n\r\n");
    try testing.expectEqualStrings("もう一度", reply.shiori2_response.sentence.?);
}

test "SHIORI request distinguishes base ID, sender type and status from security" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p = (try parsePayload(arena.allocator(), "NOTIFY SHIORI/3.0\r\n" ++
        "SenderType: external,raise\r\nSecurityLevel: local\r\nStatus: choosing,balloon(0=2/1=0)\r\n" ++
        "ID: OnFirstBoot\r\nBaseID: OnBoot\r\nReference9: extension\r\n\r\n")).shiori_notify;
    try testing.expectEqualStrings("OnFirstBoot", p.id.?);
    try testing.expectEqualStrings("OnBoot", p.base_id.?);
    try testing.expectEqualStrings("external", p.sender_types[0]);
    try testing.expectEqualStrings("local", p.security_level.?);
    try testing.expectEqualStrings("balloon(0=2/1=0)", p.status[1]);
    try testing.expectEqual(9, p.references[0].index.?);
}

test "SHIORI response keeps Value and ValueNotify separate and never truncates unpaired diagnostics" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p = (try parsePayload(arena.allocator(), "SHIORI/3.0 200 OK\r\n" ++
        "ValueNotify: before\r\nValue: talk\r\nValueNotify: after\r\n" ++
        "ErrorLevel: warning\x01error\x01notice\r\nErrorDescription: first\x01second\r\n" ++
        "Reference0: Emily\r\nReference1: a,b\r\n\r\n")).shiori_response;
    try testing.expectEqualStrings("talk", p.values[0]);
    try testing.expectEqualStrings("before", p.value_notify[0]);
    try testing.expectEqualStrings("after", p.value_notify[1]);
    try testing.expectEqualStrings("notice", p.error_levels[2]);
    try testing.expectEqualStrings("second", p.error_descriptions[1]);
    try testing.expectEqualStrings("a,b", p.references[1].value);
}

test "SAORI indexes require decimal digits, preserve huge suffixes, empty slots and duplicates" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const p = (try parsePayload(arena.allocator(), "EXECUTE SAORI/1.0\r\nModule: sample\r\n" ++
        "Argument2: x,y\r\nArgument00: \r\nArgument2: next\r\nArgument: bad\r\n" ++
        "Argument1_0: bad\r\nArgument-1: bad\r\nArgument18446744073709551616: huge\r\n\r\n")).saori_execute;
    try testing.expectEqualStrings("sample", p.module.?);
    try testing.expectEqual(4, p.arguments.len);
    try testing.expectEqual(2, p.arguments[0].index.?);
    try testing.expectEqualStrings("x,y", p.arguments[0].value);
    try testing.expectEqual(0, p.arguments[1].index.?);
    try testing.expectEqualStrings("", p.arguments[1].value);
    try testing.expectEqualStrings("next", p.arguments[2].value);
    try testing.expect(p.arguments[3].index == null);
    try testing.expectEqualStrings("Argument18446744073709551616", p.arguments[3].name);
}

test "SAORI version probe and scalar Result are distinct from vector ValueN" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const probe = (try parsePayload(arena.allocator(), "GET Version SAORI/1.0\r\nModule: demo\r\n\r\n")).saori_version;
    try testing.expectEqualStrings("demo", probe.module.?);
    const p = (try parsePayload(arena.allocator(), "SAORI/1.0 200 OK\r\n" ++
        "Result: one\r\nValue0: a\r\nValue19: b\r\nValueNotify: not a vector\r\n\r\n")).saori_response;
    try testing.expectEqualStrings("one", p.result.?);
    try testing.expectEqual(2, p.values.len);
    try testing.expectEqual(19, p.values[1].index.?);
}

test "PLUGIN accepts empty caller name and separates event options from script options" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const req = (try parsePayload(arena.allocator(), "GET PLUGIN/2.0\r\nSender: \r\nID: OnMenuExec\r\nReference10: a%0Ab\r\n\r\n")).plugin_get;
    try testing.expectEqualStrings("", req.sender.?);
    try testing.expectEqualStrings("a%0Ab", req.references[0].value);
    const p = (try parsePayload(arena.allocator(), "PLUGIN/2.0 200 OK\r\n" ++
        "Target: __SYSTEM_ALL_GHOST__\r\nEvent: OnAlarm\r\nEventOption: notify\r\nReference1: 3\r\n" ++
        "Script: backup\r\nScriptOption: nobreak,notranslate\r\n\r\n")).plugin_response;
    try testing.expectEqualStrings("__SYSTEM_ALL_GHOST__", p.target.?);
    try testing.expectEqualStrings("notify", p.event_options[0]);
    try testing.expectEqualStrings("backup", p.scripts[0]);
    try testing.expectEqualStrings("notranslate", p.script_options[1]);
    try testing.expectEqual(1, p.references[0].index.?);
}

test "HEADLINE distinguishes two-word requests, repeated rows and absent versus empty URLs in JSON" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const req = (try parsePayload(a, "GET Headline HEADLINE/2.0\r\nOption: url\r\nPath: C:\\file.html\r\n\r\n")).headline_get;
    try testing.expectEqualStrings("C:\\file.html", req.path.?);
    try testing.expectEqualStrings("url", req.options[0]);
    const version = try parsePayload(a, "GET Version HEADLINE/2.0\r\nSender: SSP\r\n\r\n");
    try testing.expectEqualStrings("SSP", version.headline_version.sender.?);
    const payload = try parsePayload(a, "HEADLINE/2.0 200 OK\r\nRequestCharset: UTF-8\r\n" ++
        "Headline: plain\r\nHeadline: plain\x01\r\nHeadline: news\x01https://example.org/a,b\r\n\r\n");
    const p = payload.headline_response;
    try testing.expectEqualStrings("UTF-8", p.request_charset.?);
    try testing.expectEqual(3, p.rows.len);
    try testing.expect(p.rows[0].url == null);
    try testing.expectEqualStrings("", p.rows[1].url.?);
    try testing.expectEqualStrings("https://example.org/a,b", p.rows[2].url.?);
    const json = try std.json.Stringify.valueAlloc(a, payload, .{});
    try testing.expect(std.mem.find(u8, json, "\"url\":null") != null);
    try testing.expect(std.mem.find(u8, json, "\"url\":\"\"") != null);
}
