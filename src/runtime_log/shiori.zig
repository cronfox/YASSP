//! Observation never changes protocol behavior or sends an extra query.
//! In particular, inspect the response's downgrade and private fields before
//! any bytes can be copied into a log, including the corresponding request.
const std = @import("std");
const log = @import("../runtime_log.zig");
const events = @import("../shiori/events.zig");
const t = @import("../live_types.zig");
const Access = @import("../sound/access.zig");
const Bytes = []const u8;

pub fn sensitive(text: Bytes) bool {
    for ([_]Bytes{ "--password", "passwordinput", "authorization:", "cookie:", "password:", "access_token=" }) |marker| {
        if (std.ascii.findIgnoreCase(text, marker) != null) return true;
    }
    return false;
}

fn reserved(id: Bytes) bool {
    for ([_]Bytes{ "username", "OnNotifyUserInfo", "OnUserInput", "OnCommunicate", "OnTeach", "OnClipboardChange", "OnKeyPress", "OnKeyDown", "OnKeyUp" }) |name| {
        if (std.ascii.eqlIgnoreCase(id, name)) return true;
    }
    return false;
}

fn protected(data: *const events.Observation, ev: t.Event, answer: t.Answer, access: *const Access, capture: bool) bool {
    if (ev.external or answer.external or data.external or ev.wire != null or ev.confidential or ev.suppress_log or ev.confine_reply or
        !std.mem.eql(u8, std.mem.sliceTo(ev.sender_type, ','), "internal") or reserved(ev.id)) return true;
    if (std.mem.eql(u8, ev.id, "OnTranslate") and ev.refs.len > 2 and reserved(ev.refs[2] orelse "")) return true;
    if (!capture and data.error_level == null) return false;
    if (sensitive(data.request) or sensitive(data.response)) return true;
    for (ev.refs) |ref| if (access.privateValue(ref orelse continue)) return true;
    // Check decoded fields even when later validation discarded the answer.
    // A malformed frame without headers may still contain a visible script.
    for (data.response_headers) |header| if (access.privateValue(header.value)) return true;
    if (data.response_headers.len == 0 and data.malformed != null and access.mentions(data.response)) return true;
    if (data.error_description) |description| {
        var words = std.mem.tokenizeAny(u8, description, " \t=\"'(\x01");
        while (words.next()) |word| if (Access.absolute(word)) return true;
    }
    return false;
}

fn diagnostics(trace: log.Trace, state: u64, data: *const events.Observation, private: bool) void {
    var levels = std.mem.splitScalar(u8, data.error_level orelse return, 1);
    var messages = std.mem.splitScalar(u8, data.error_description orelse "", 1);
    // A single malformed or very large diagnostic must not crowd out an
    // entire Ghost's history or alter its response byte budget.
    for (0..32) |_| {
        const name = levels.next() orelse break;
        const message = messages.next() orelse "";
        const level: log.Level = if (std.ascii.eqlIgnoreCase(name, "error")) .err else std.meta.stringToEnum(log.Level, name) orelse .warning;
        trace.write(state, .{
            .level = level,
            .category = .shiori,
            .event = "ErrorDescription",
            .detail = if (private) "[private]" else if (message.len > log.max_detail) "[description exceeds limit]" else message,
        });
    }
}

pub fn request(io: std.Io, a: std.mem.Allocator, client: *events.Client, trace: log.Trace, ev: t.Event, word: ?events.Word, private_context: bool, access: *const Access) !t.Answer {
    const state = trace.token();
    if (state == 0) return if (word) |kind| client.word(a, kind) else client.request(a, ev);
    var observation = events.Observation{ .io = io };
    var observed = client.*;
    observed.observation = &observation;
    // A picker callback was named before the selection. An event raised
    // by its private reply may instead embed that selection in the ID.
    const private_name = (ev.suppress_log or ev.confidential) and
        (!std.mem.eql(u8, ev.sender_type, "internal") or !std.mem.startsWith(u8, ev.id, "On") or
            std.mem.findNone(u8, ev.id, "ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789._-") != null);
    const id = if (ev.id.len > 256 or std.mem.findAny(u8, ev.id, "\x00\r\n") != null or ev.external or ev.wire != null or private_name) "[private]" else ev.id;
    if (state & 2 != 0) {
        var description: [384]u8 = undefined;
        trace.write(state, .{
            .category = .shiori,
            .level = .verbose,
            .event = "request.begin",
            .detail = std.fmt.bufPrint(&description, "id={s} notify={} refs={d}", .{ id, ev.notify, ev.refs.len }) catch unreachable,
            .packet = .pending,
        });
    }
    const result = if (word) |kind| observed.word(a, kind) else observed.request(a, ev);
    const answer = result catch t.Answer{};
    const failure: ?anyerror = if (result) |_| observation.malformed else |err| err;
    if (observation.request.len == 0) {
        trace.log(.err, .shiori, "request.encode", "id={s} error={t}", .{ id, failure.? });
        return result;
    }
    const private = private_context or protected(&observation, ev, answer, access, state & 4 != 0);
    const severity: log.Level = if (failure != null)
        if (observation.malformed != null and ev.optional_reply) .warning else .err
    else if (answer.status >= 500)
        .err
    else if (answer.status >= 400)
        .warning
    else
        .info;
    var detail: [512]u8 = undefined;
    const summary = std.fmt.bufPrint(&detail, "{s} SHIORI/{s} · refs={d} notify={d} · {d} → {d} B{s}{s}", .{
        observation.method,                         client.legacy orelse "3.0", ev.refs.len, answer.notifies.len, observation.request.len, observation.response.len,
        if (failure != null) " · " else "",
        if (failure) |err| @errorName(err) else "",
    }) catch "SHIORI";
    trace.exchangeResult(state, .{
        .level = severity,
        .category = .shiori,
        .event = id,
        .detail = summary,
        .status = if (failure == null) answer.status else 0,
        .elapsed_us = observation.elapsed_us,
    }, private, .{
        .request = observation.request,
        .response = observation.response,
        .request_charset = observation.request_charset,
        .response_charset = observation.response_charset,
    });
    diagnostics(trace, state, &observation, private);
    return result;
}

test "runtime log captures real request failure bytes and honors response downgrade, password and confidential input" {
    const testing = std.testing;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var journal = log.Journal.init(testing.io, testing.allocator, .{ .enabled = true, .packets = true });
    defer journal.deinit();
    const Peer = struct {
        response: Bytes = "",
        fn exchange(ctx: *anyopaque, _: std.mem.Allocator, _: Bytes) !Bytes {
            const peer: *@This() = @ptrCast(@alignCast(ctx));
            return peer.response;
        }
    };
    var peer = Peer{};
    var client = events.Client{ .context = &peer, .call = Peer.exchange, .charset = "UTF-8" };
    var access: Access = .{};
    defer access.revoke(testing.allocator);
    const relay = @import("../relay.zig");
    for ([_]Bytes{ "SecurityLevel: external", "Value: \\![open,passwordinput,OnPass,-1,hidden]", "ValueNotify: \\![open,inputbox,n,--password,hidden]", "X-Test: OK", "X-Test: OK" }, 0..) |header, i| {
        peer.response = try a.print("SHIORI/3.0 200 OK\r\n{s}\r\nErrorLevel: warning\x01error\r\nErrorDescription: hidden\x01hidden\r\n\r\n", .{header});
        const ev = t.Event{ .id = "OnTap", .confidential = i == 3, .suppress_log = i == 4 };
        _ = try request(testing.io, a, &client, journal.begin().child(), ev, null, false, &access);
        const report = journal.report(a, "");
        try testing.expect(std.mem.find(u8, report, "hidden") == null);
        var lines = std.mem.tokenizeScalar(u8, report, '\n');
        const item = (try relay.decode(relay.Notice, a, lines.next().?)).log_entry.?;
        try testing.expect(item.packet == .private and item.wire == null);
        try testing.expectEqual(.warning, (try relay.decode(relay.Notice, a, lines.next().?)).log_entry.?.level);
        try testing.expectEqual(.err, (try relay.decode(relay.Notice, a, lines.next().?)).log_entry.?.level);
    }
    peer.response = "SHIORI/3.0 200 OK\r\nSecurityLevel: external\r\nValue: hidden\r\nAge: invalid\r\nErrorLevel: warning\r\nErrorDescription: hidden\r\n\r\n";
    for ([_]bool{ true, false }) |optional| {
        const reply = request(testing.io, a, &client, journal.begin().child(), .{ .id = "OnTap", .optional_reply = optional }, null, false, &access);
        if (optional) {
            try testing.expect((try reply).script == null);
        } else try testing.expectError(error.InvalidAge, reply);
        const report = journal.report(a, "");
        var lines = std.mem.tokenizeScalar(u8, report, '\n');
        const item = (try relay.decode(relay.Notice, a, lines.next().?)).log_entry.?;
        try testing.expect(item.packet == .private and item.wire == null);
        try testing.expectEqualStrings("[private]", (try relay.decode(relay.Notice, a, lines.next().?)).log_entry.?.detail);
    }
    // A saved playlist can return after the session that picked it ended.
    // Its script, callback and error diagnostics must still be private.
    const track = "Z:\\music\\Disc 1\\song.mp3";
    for ([_]t.Event{
        .{ .id = "OnPlay" },
        .{ .id = "OnSoundError", .refs = &.{ "play", "1", track, "UnsafePath" } },
    }, 0..) |ev, i| {
        peer.response = if (i == 0) "SHIORI/3.0 200 OK\r\nValue: \\![sound,play,\"" ++ track ++ "\"]\r\n\r\n" else "SHIORI/3.0 400 Bad Request\r\n\r\n";
        _ = try request(testing.io, a, &client, journal.begin().child(), ev, null, false, &access);
        const row = (try relay.decode(relay.Notice, a, journal.report(a, ""))).log_entry.?;
        try testing.expect(row.packet == .private and row.wire == null);
        try testing.expectEqual(if (i == 0) @as(u16, 200) else 400, row.status);
    }
    for ([_]Bytes{
        "Value: \\q[Play,\"script:\\![sound,play," ++ track ++ "]\"]\r\nAge: invalid",
        "ErrorLevel: error\r\nErrorDescription: Cannot play " ++ track,
    }) |fields| {
        peer.response = try a.print("SHIORI/3.0 200 OK\r\n{s}\r\n\r\n", .{fields});
        _ = try request(testing.io, a, &client, journal.begin().child(), .{ .id = "OnPlay", .optional_reply = true }, null, false, &access);
        const report = journal.report(a, "");
        var rows = std.mem.tokenizeScalar(u8, report, '\n');
        const row = (try relay.decode(relay.Notice, a, rows.next().?)).log_entry.?;
        try testing.expect(row.packet == .private and row.wire == null);
        if (rows.next()) |line| try testing.expectEqualStrings("[private]", (try relay.decode(relay.Notice, a, line)).log_entry.?.detail);
    }
    peer.response = "SHIORI/3.0 200 OK\r\nValue: \\q[A,OnA]/\\q[B,OnB]\r\n\r\n";
    _ = try request(testing.io, a, &client, journal.begin().child(), .{ .id = "OnGhostCalling", .refs = &.{ "name", "manual", "peer", "/ghost/peer" } }, null, false, &access);
    try testing.expect((try relay.decode(relay.Notice, a, journal.report(a, ""))).log_entry.?.wire != null);
    _ = try request(testing.io, a, &client, journal.begin().child(), .{
        .id = "OnPrivateSave",
        .refs = &.{ "save", "OnPrivateSave", track },
        .confidential = true,
    }, null, false, &access);
    const save = (try relay.decode(relay.Notice, a, journal.report(a, ""))).log_entry.?;
    try testing.expectEqualStrings("OnPrivateSave", save.event);
    try testing.expect(save.packet == .private and save.wire == null);
    _ = try request(testing.io, a, &client, journal.begin().child(), .{
        .id = "OnSave_confidential.m3u8",
        .sender_type = "internal,raise",
        .confidential = true,
    }, null, true, &access);
    const nested = (try relay.decode(relay.Notice, a, journal.report(a, ""))).log_entry.?;
    try testing.expectEqualStrings("[private]", nested.event);
    try testing.expect(nested.packet == .private and nested.wire == null);
    peer.response = "\xff\r\n";
    const result = request(testing.io, a, &client, journal.begin().child(), .{ .id = "OnTap" }, null, false, &access);
    if (result) |_| return error.ExpectedInvalidResponse else |_| {}
    const failed = (try relay.decode(relay.Notice, a, journal.report(a, ""))).log_entry.?;
    try testing.expect(failed.level == .err and failed.status == 0);
    try testing.expectEqualStrings("/w0K", failed.wire.?.response);
}
