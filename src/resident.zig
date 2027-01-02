//! Process entry point for a desktop Ghost. The engine and UI never read
//! stdin; the pipe owner is the only writer to the supervisor channel.
const std = @import("std");
const ipc = @import("ipc.zig");
const ghost = @import("ghost.zig");
const relay = @import("relay.zig");
const session = @import("session.zig");
const desktop = @import("desktop.zig");
const lang = @import("i18n.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const Reply = struct {
    payload: Bytes = "",
    settings: ?relay.SettingsUpdate = null,
};

fn handle(bridge: *relay.Bridge, arena: Allocator, frame: ipc.Frame) !Reply {
    switch (frame.kind) {
        .poll => {
            bridge.tray_available.store(std.mem.eql(u8, frame.payload, relay.tray_route), .release);
            return .{ .payload = bridge.journal.report(arena, try bridge.poll(arena)) };
        },
        .signal => {
            const msg = try relay.decode(relay.Notice, arena, frame.payload);
            // Capture policy and revocation must not wait behind a slow DLL.
            if (msg.kind == .runtime_log) {
                const options = msg.logging orelse return error.InvalidWorkerCommand;
                if (bridge.config.headless and options.packets) return error.DeveloperOnly;
                bridge.journal.configure(options);
                return .{};
            }
            if (msg.kind == .messenger_send) {
                try bridge.queueMessenger(msg.chat_request orelse return error.InvalidWorkerCommand);
                return .{};
            }
            if (msg.kind == .calendar) {
                const generation = msg.calendar_generation orelse return error.InvalidWorkerCommand;
                if (msg.event) |event| {
                    try bridge.queueCalendar(event, msg.calendar_until, generation);
                } else bridge.calendar.invalidate(generation);
                return .{};
            }
            if (msg.kind == .pad_interest) {
                bridge.setPeerAssignments(msg.pad_mask orelse return error.InvalidWorkerCommand);
                return .{};
            }
            if (msg.kind == .pad_button) {
                if (msg.pad_key == null and msg.pad_down) return error.InvalidWorkerCommand;
                try bridge.postPad(msg.pad_key, msg.pad_down);
                return .{};
            }
            if (msg.kind == .geometry) {
                try bridge.queueRelations(msg.relations orelse return error.InvalidWorkerCommand, msg.window_groups);
                return .{};
            }
            if (msg.kind == .query_ai_graph) {
                try bridge.queueGraph(if (msg.graph_ticket) |ticket| .{
                    .ticket = ticket,
                    .index = msg.graph_index,
                    .depth = msg.depth,
                } else null);
                return .{};
            }
            if (msg.kind == .settings) return .{ .settings = .{
                .settings = msg.settings orelse return error.InvalidSettings,
                .reload_language = msg.reload_language,
            } };
            if (try bridge.deferForMessenger(&msg, frame.payload)) return .{};
            if (msg.kind == .ghost_options_check) {
                if (bridge.stop.isSet() or bridge.ended.isSet()) return error.GhostStopped;
                return .{};
            }
            return .{ .payload = try bridge.submit(arena, .{ .signal = &msg }) };
        },
        .request, .request_untranslated, .script, .script_untranslated, .value_notify, .local_request, .local_request_untranslated, .local_script, .local_script_untranslated, .local_value_notify => {
            _ = try bridge.deferForMessenger(null, frame.payload);
            return .{ .payload = try bridge.submit(arena, .{ .frame = frame }) };
        },
        else => return error.InvalidWorkerCommand,
    }
}

test "gamepad notices bypass a busy interpreter and queue pad-only edges without echoing input" {
    const testing = std.testing;
    var jobs: [3]relay.Job = undefined;
    var bridge: relay.Bridge = .{
        .io = testing.io,
        .gpa = testing.allocator,
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false },
        .jobs = .initBuffer(&jobs),
    };
    defer bridge.deinit();
    defer bridge.finish();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try bridge.queueMessenger(.{ .serial = 1, .body = "held" });
    const held = bridge.next().?.messenger;
    defer bridge.releaseMessenger(held);
    for ([_]relay.Notice{
        .{ .kind = .pad_interest, .pad_mask = .{ 0, 2, 0, 0 } },
        .{ .kind = .pad_button, .pad_key = 'A', .pad_down = true },
        .{ .kind = .pad_button, .pad_key = 'A' },
        .{ .kind = .pad_button },
    }) |msg| {
        _ = try handle(&bridge, a, .{ .kind = .signal, .payload = try relay.encode(a, msg) });
    }
    _ = pool.reset(.free_all);
    try testing.expect(bridge.peerAssigned('A') and !bridge.peerAssigned('B'));
    try testing.expect(!bridge.assigned(.{ .kind = .key, .vk = 'A' }));
    for (0..3) |i| {
        var job = (bridge.next() orelse return error.MissingPadInput).input;
        defer job.memory.deinit();
        try testing.expect(job.value.pad_only);
        const input = job.value.input;
        if (i == 2) {
            try testing.expectEqual(.focus_lost, input.kind);
        } else {
            try testing.expectEqual(.key, input.kind);
            try testing.expectEqual('A', input.vk);
            try testing.expectEqual(i == 1, input.key_up);
        }
    }
    try testing.expectEqualStrings("", try bridge.poll(a));
}

test "local messenger accepts one owned draft without waiting for a stalled interpreter or a free gesture slot" {
    const testing = std.testing;
    var jobs: [1]relay.Job = undefined;
    var bridge: relay.Bridge = .{
        .io = testing.io,
        .gpa = testing.allocator,
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false },
        .jobs = .initBuffer(&jobs),
    };
    defer bridge.deinit();
    defer bridge.finish();
    try bridge.post(.{ .input = .{ .kind = .tick, .offscreen = true } });
    bridge.wake.reset();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const frame: ipc.Frame = .{ .kind = .signal, .payload = try relay.encode(a, relay.Notice{
        .kind = .messenger_send,
        .chat_request = .{ .serial = 17, .body = "private draft" },
    }) };
    // No interpreter is running. Unblock a regressed synchronous submit so
    // this test fails instead of leaving the suite hung in the pipe reader.
    var ack = try testing.io.concurrent(handle, .{ &bridge, a, frame });
    bridge.wake.waitUncancelable(testing.io);
    if (bridge.pending_request != null) bridge.finish();
    try testing.expectEqualStrings("", (try ack.await(testing.io)).payload);
    try testing.expectError(error.MessengerBusy, handle(&bridge, a, frame));
    _ = pool.reset(.free_all);
    const queued = (bridge.next() orelse return error.MissingMessage).messenger;
    defer bridge.releaseMessenger(queued);
    try testing.expectEqual(17, queued.request.serial);
    try testing.expectEqualStrings("private draft", queued.request.body);
    try testing.expectEqualStrings("", (try handle(&bridge, a, .{ .kind = .poll, .payload = "" })).payload);
    var input = (bridge.next() orelse return error.LostGesture).input;
    defer input.memory.deinit();
    try testing.expect(input.value.input.offscreen);
}

test "local messenger lets a second resident speak and Explorer refresh or close while the recipient is held" {
    const testing = std.testing;
    const io = testing.io;
    const gpa = testing.allocator;
    var recipient: relay.Bridge = .{
        .io = io,
        .gpa = gpa,
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false },
        .jobs = .initBuffer(&.{}),
    };
    defer recipient.deinit();
    defer recipient.finish();
    var peer: relay.Bridge = .{ .io = io, .gpa = gpa, .config = undefined, .jobs = .initBuffer(&.{}) };
    defer peer.deinit();
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();

    try recipient.queueMessenger(.{ .serial = 1, .body = "private" });
    const held = (recipient.next() orelse return error.MissingMessage).messenger;
    var released = false;
    defer if (!released) recipient.releaseMessenger(held);
    // A is in OnCommunicate. Forward B's real poll report; the pipe reader
    // must acknowledge it without any interpreter activity on A.
    try peer.signal(a, .{ .kind = .talk_before, .depth = 4, .event = .{
        .id = "OnOtherGhostTalk",
        .refs = &.{ "B", "B", "remote", "OnTalk", "hello" },
        .external = true,
    } });
    const report = (try handle(&peer, a, .{ .kind = .poll, .payload = "" })).payload;
    const talk = ipc.Frame{ .kind = .signal, .payload = std.mem.trimEnd(u8, report, "\n") };
    recipient.wake.reset();
    var ack = try io.concurrent(handle, .{ &recipient, a, talk });
    recipient.wake.waitUncancelable(io);
    if (recipient.pending_request != null) recipient.finish();
    try testing.expectEqualStrings("", (try ack.await(io)).payload);
    const query: ipc.Frame = .{ .kind = .signal, .payload = try relay.encode(a, relay.Notice{ .kind = .explorer, .explorer = .{ .kind = .query } }) };
    try testing.expectError(error.PackageBusy, handle(&recipient, a, query));
    try testing.expectError(error.PackageBusy, handle(&recipient, a, .{ .kind = .request, .payload = "GET SHIORI/3.0\r\nID: OnTalk\r\n\r\n" }));
    const refresh: ipc.Frame = .{ .kind = .signal, .payload = try relay.encode(a, relay.Notice{ .kind = .refresh, .result = .{ .items = &.{} } }) };
    _ = try handle(&recipient, a, refresh);
    try testing.expectEqualStrings("", try recipient.poll(a));
    _ = scratch.reset(.free_all);
    recipient.releaseMessenger(held);
    released = true;
    {
        const raw = (recipient.next() orelse return error.LostPeerTalk).deferred;
        defer recipient.releaseDeferred(raw);
        const msg = try relay.decode(relay.Notice, a, raw);
        try testing.expect(msg.kind == .talk_before and msg.event.?.external and msg.depth == 4);
        try testing.expectEqualStrings("hello", msg.event.?.refs[4].?);
    }
    {
        const raw = (recipient.next() orelse return error.LostRefresh).deferred;
        defer recipient.releaseDeferred(raw);
        try testing.expectEqual(.refresh, (try relay.decode(relay.Notice, a, raw)).kind);
    }
    try testing.expectEqual(.explorer_changed, (try relay.decode(relay.Notice, a, try recipient.poll(a))).kind);
    try testing.expect(recipient.next() == null);

    try recipient.queueMessenger(.{ .serial = 2, .body = "second" });
    const second = (recipient.next() orelse return error.MissingMessage).messenger;
    const notice: ipc.Frame = .{ .kind = .signal, .payload = try relay.encode(a, relay.Notice{ .kind = .event, .event = .{ .id = "OnTalk" } }) };
    _ = try handle(&recipient, a, notice);
    const close: ipc.Frame = .{ .kind = .signal, .payload = try relay.encode(a, relay.Notice{ .kind = .close, .scope = 9 }) };
    _ = try handle(&recipient, a, close);
    recipient.releaseMessenger(second);
    const raw = (recipient.next() orelse return error.LostClose).deferred;
    defer recipient.releaseDeferred(raw);
    const end = try relay.decode(relay.Notice, a, raw);
    try testing.expect(end.kind == .close and end.scope == 9);
    try testing.expect(recipient.next() == null);
}

test "local messenger never acknowledges a busy options commit or headline and keeps pending display changes" {
    const testing = std.testing;
    var bridge: relay.Bridge = .{
        .io = testing.io,
        .gpa = testing.allocator,
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false },
        .jobs = .initBuffer(&.{}),
    };
    defer bridge.deinit();
    defer bridge.finish();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const check: ipc.Frame = .{ .kind = .signal, .payload = try relay.encode(a, relay.Notice{ .kind = .ghost_options_check }) };
    const edit: ipc.Frame = .{ .kind = .signal, .payload = try relay.encode(a, relay.Notice{
        .kind = .ghost_options,
        .settings = .{},
        .overrides = .{ .values = .{ .shell_scale = 125 } },
        .display_epoch = .{ .shell_scale = 7 },
    }) };
    const speech: ipc.Frame = .{ .kind = .signal, .payload = try relay.encode(a, relay.Notice{
        .kind = .explorer,
        .explorer = .{ .kind = .headline, .fallback = "unseen", .headline_depth = 2 },
    }) };
    try bridge.queueMessenger(.{ .serial = 9, .body = "held" });
    try testing.expectError(error.PackageBusy, handle(&bridge, a, check));
    const held = bridge.next().?.messenger;
    try testing.expectError(error.PackageBusy, handle(&bridge, a, edit));
    try testing.expectError(error.PackageBusy, handle(&bridge, a, speech));
    bridge.queueSettings(.{ .settings = .{ .shell_scale = 105, .display_revision = .{ .shell_scale = 4 } } });
    bridge.releaseMessenger(held);
    _ = try handle(&bridge, a, check);
    const defaults = (bridge.next() orelse return error.LostDisplayChange).settings;
    try testing.expectEqual(4, defaults.settings.display_revision.shell_scale);
    try testing.expect(defaults.changed.shell_scale and bridge.next() == null);

    try bridge.queueMessenger(.{ .serial = 10, .body = "closing" });
    _ = try handle(&bridge, a, .{ .kind = .signal, .payload = try relay.encode(a, relay.Notice{ .kind = .close }) });
    try testing.expectError(error.GhostStopped, handle(&bridge, a, check));
    try testing.expectError(error.GhostStopped, handle(&bridge, a, speech));
}

test "calendar sensor IPC returns while the resident input queue is occupied" {
    const testing = std.testing;
    var jobs: [1]relay.Job = undefined;
    var bridge: relay.Bridge = .{ .io = testing.io, .gpa = testing.allocator, .config = undefined, .jobs = .initBuffer(&jobs) };
    defer bridge.deinit();
    defer bridge.finish();
    try bridge.post(.{ .input = .{ .kind = .tick, .offscreen = true } });
    bridge.wake.reset();
    var request = std.heap.ArenaAllocator.init(testing.allocator);
    defer request.deinit();
    const a = request.allocator();
    const frame: ipc.Frame = .{ .kind = .signal, .payload = try relay.encode(a, relay.Notice{
        .kind = .calendar,
        .calendar_generation = 1,
        .event = .{ .id = "OnScheduleRead", .refs = &.{ "work", "First", "", "" } },
    }) };
    // No interpreter is running here. Both the ordinary submit path and
    // the calendar handoff wake it; only the latter can return unaided.
    var pending = try testing.io.concurrent(handle, .{ &bridge, a, frame });
    bridge.wake.waitUncancelable(testing.io);
    if (bridge.pending_request != null) bridge.finish();
    _ = try pending.await(testing.io);
    try testing.expectError(error.CalendarBusy, handle(&bridge, a, frame));
    _ = request.reset(.free_all);
    const item = bridge.calendar.take() orelse return error.MissingAppointment;
    defer item.destroy();
    try testing.expectEqualStrings("First", item.event.refs[1].?);
    try testing.expect(!item.event.external and item.event.confine_reply);
    const job = bridge.next() orelse return error.LostGesture;
    var memory = job.input.memory;
    defer memory.deinit();
    try testing.expect(job.input.value.input.offscreen);
}

test "calendar sensor empty refresh retires an unplayed reminder and returns its credit exactly once" {
    const testing = std.testing;
    const io = testing.io;
    const cache = @import("explorer/calendar/cache.zig");
    const Calendar = @import("explorer/calendar.zig").Service;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = "calendar/plugin/plan";
    const url = "https://example.org/plan";
    try tmp.dir.createDirPath(io, path);
    try tmp.dir.writeFile(io, .{ .sub_path = path ++ "/descript.txt", .data = "name,Plan\nurl," ++ url });
    const key = try cache.key(try tmp.dir.realPathFileAlloc(io, path, a), url);
    const original = "BEGIN:VCALENDAR\nBEGIN:VEVENT\nUID:one\nDTSTART:20250101T000500Z\nSUMMARY:Visit\nEND:VEVENT\nEND:VCALENDAR\n";
    const owner: [32]u8 = @splat(1);
    var service: Calendar = .{};
    defer service.deinit();
    var bridge: relay.Bridge = .{ .io = io, .gpa = testing.allocator, .config = undefined, .jobs = undefined };
    defer bridge.deinit();

    _ = try cache.store(io, a, base, key, original);
    try service.request(io, testing.allocator, base, "", owner, false);
    try service.finish();
    const first = try service.dispatch(a, 1735689600) orelse return error.MissingReminder;
    _ = try handle(&bridge, a, .{ .kind = .signal, .payload = try relay.encode(a, first) });
    // Keep the interpreter busy until an empty feed has replaced its cache.
    try testing.expectEqualStrings("", try bridge.poll(a));
    _ = try cache.store(io, a, base, key, "BEGIN:VCALENDAR\nEND:VCALENDAR\n");
    try service.request(io, testing.allocator, base, "", owner, false);
    try service.finish();
    const cancel = service.invalidation() orelse return error.MissingInvalidation;
    const frame: ipc.Frame = .{ .kind = .signal, .payload = try relay.encode(a, cancel) };
    _ = try handle(&bridge, a, frame);
    try testing.expect(bridge.calendar.take() == null);
    const ack = try relay.decode(relay.Notice, a, try bridge.poll(a));
    try testing.expect(ack.kind == .calendar and (ack.calendar_cancelled orelse false));
    service.acknowledge(owner, ack.calendar_cancelled orelse false);
    try testing.expect(try service.dispatch(a, 1735689601) == null);

    // Restoring an unplayed appointment within the same minute must work.
    _ = try cache.store(io, a, base, key, original);
    try service.request(io, testing.allocator, base, "", owner, false);
    try service.finish();
    const next = try service.dispatch(a, 1735689602) orelse return error.CreditNotReleased;
    _ = try handle(&bridge, a, .{ .kind = .signal, .payload = try relay.encode(a, next) });
    _ = try handle(&bridge, a, frame);
    try testing.expectEqualStrings("", try bridge.poll(a));
    const item = bridge.calendar.take() orelse return error.StaleCancellation;
    defer item.destroy();
    try testing.expectEqualStrings("Visit", item.event.refs[1].?);
    // The consumer can also win the race with a fresh invalidation.
    try service.request(io, testing.allocator, base, "", owner, false);
    try service.finish();
    _ = try handle(&bridge, a, .{ .kind = .signal, .payload = try relay.encode(a, service.invalidation().?) });
    const taken = try relay.decode(relay.Notice, a, try bridge.poll(a));
    try testing.expect(taken.kind == .calendar and !(taken.calendar_cancelled orelse false));
    service.acknowledge(owner, taken.calendar_cancelled orelse false);
    try testing.expect(try service.dispatch(a, 1735689603) == null);
    try testing.expectEqualStrings("", try bridge.poll(a));
}

test "AI graph pipe acknowledges before interpreter work and cancels queued queries without waiting" {
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var jobs: [1]relay.Job = undefined;
    var bridge: relay.Bridge = .{ .io = std.testing.io, .gpa = std.testing.allocator, .jobs = .initBuffer(&jobs), .config = undefined };
    defer bridge.deinit();
    const send = struct {
        fn signal(b: *relay.Bridge, arena: Allocator, id: ?u64) !void {
            const command = relay.Notice{ .kind = .query_ai_graph, .graph_ticket = id, .graph_index = 2, .depth = 3 };
            _ = try handle(b, arena, .{ .kind = .signal, .payload = try relay.encode(arena, command) });
        }
    }.signal;
    // No interpreter thread is running here; an ordinary submit would deadlock.
    try send(&bridge, a, 7);
    const first = (bridge.next() orelse return error.NoQuery).ai_graph;
    try std.testing.expectEqual(2, first.index.?);
    try std.testing.expectEqual(3, first.depth);
    try std.testing.expectEqualStrings("", (try handle(&bridge, a, .{ .kind = .poll, .payload = "" })).payload);
    try send(&bridge, a, 8);
    try send(&bridge, a, null);
    try std.testing.expect(bridge.next() == null);
    try bridge.graphReply(first.ticket, "stale");
    try std.testing.expectEqualStrings("", try bridge.poll(a));
    try send(&bridge, a, 9);
    try send(&bridge, a, 10);
    const latest = (bridge.next() orelse return error.NoQuery).ai_graph;
    try std.testing.expectEqual(10, latest.ticket);
    try std.testing.expect(bridge.next() == null);
    try bridge.graphReply(latest.ticket, "1,2\x01a,b");
    _ = scratch.reset(.free_all);
    const reply = try relay.decode(relay.Notice, a, try bridge.poll(a));
    try std.testing.expectEqual(10, reply.graph_ticket.?);
    try std.testing.expectEqualStrings("1,2\x01a,b", reply.graph_value.?);
    try std.testing.expectEqualStrings("", try bridge.poll(a));
    try send(&bridge, a, 11);
    const queued = (bridge.next() orelse return error.NoQuery).ai_graph;
    try bridge.signal(a, .{ .kind = .close });
    try bridge.graphReply(queued.ticket, "");
    var notices = std.mem.tokenizeScalar(u8, try bridge.poll(a), '\n');
    try std.testing.expectEqual(.close, (try relay.decode(relay.Notice, a, notices.next().?)).kind);
    try std.testing.expectEqual(.ai_graph_result, (try relay.decode(relay.Notice, a, notices.next().?)).kind);
}

fn receive(bridge: *relay.Bridge) !void {
    const io = bridge.io;
    var scratch = std.heap.ArenaAllocator.init(bridge.gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    while (try ipc.receive(io, a, .stdin())) |frame| {
        defer _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        if (frame.kind == .shutdown) return;
        const reply = handle(bridge, a, frame) catch |err| {
            try ipc.send(io, .stdout(), .failure, @errorName(err));
            continue;
        };
        // Acknowledge before the engine can start a slow OnLanguageChange.
        try ipc.send(io, .stdout(), .response, reply.payload);
        if (reply.settings) |update| bridge.queueSettings(update);
    }
}

fn pipeLoop(bridge: *relay.Bridge) void {
    defer bridge.shutdown();
    receive(bridge) catch |err| std.log.err("supervisor pipe: {t}", .{err});
}

fn desktopPipe(bridge: *relay.Bridge) void {
    const io = bridge.io;
    bridge.presented.waitUncancelable(io);
    if (bridge.window_error) |err| {
        ipc.send(io, .stdout(), .failure, @errorName(err)) catch {};
        return;
    }
    ipc.send(io, .stdout(), .response, bridge.public_username_json) catch return bridge.shutdown();
    pipeLoop(bridge);
}

fn start(io: Io, gpa: Allocator, exe: Bytes, root: Bytes) !void {
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    try ipc.send(io, .stdout(), .ready, "");
    const frame = try ipc.receive(io, a, .stdin()) orelse return;
    if (frame.kind == .shutdown) return;
    if (frame.kind != .configure) return error.InvalidWorkerCommand;
    const config = try relay.decode(relay.Config, a, frame.payload);
    @import("balloon/descriptor.zig").configure(config.settings.balloon_encoding);
    const g = try ghost.loadConfigured(io, a, root, config.personal.encoding);
    if (!@import("library.zig").samePath(config.identity.ghost_dir, g.descriptorDir())) return error.StaleSelection;
    if (!config.headless) @import("ui/wx.zig").configure(exe);
    if (config.language_snapshot) |snapshot|
        try lang.restore(a, exe, snapshot)
    else
        try lang.init(io, a, exe, config.base, config.settings.language, config.deferred_languages);
    var jobs: [128]relay.Job = undefined;
    var bridge: relay.Bridge = .{ .io = io, .gpa = gpa, .config = config, .jobs = .initBuffer(&jobs), .journal = .init(io, gpa, config.logging) };
    defer bridge.deinit();
    bridge.journal.trace().log(.info, .lifecycle, "resident.start", "transport={s} headless={} Wine={}", .{ @tagName(g.transport), config.headless, config.wine_shiori });
    bridge.sound.allowDisc(io, !config.headless and config.settings.audio_cd);
    // Imported labels published by the engine can still be in use by the
    // desktop during teardown. Free them only after both threads have left.
    var engine_pool = std.heap.ArenaAllocator.init(gpa);
    defer engine_pool.deinit();
    // The first desktop tick follows OnBoot. Sample on the UI thread before
    // starting SHIORI, without creating a window or touching GTK headlessly.
    const Native = @import("platform.zig").Native;
    const screen: @import("live_types.zig").Point = if (config.headless or Native == void) .{} else try Native.preview.initialScreen();
    const engine = try std.Thread.spawn(.{}, session.serve, .{ &bridge, exe, &g, engine_pool.allocator(), screen });
    defer {
        bridge.shutdown();
        engine.join();
    }
    bridge.booted.waitUncancelable(io);
    if (bridge.failure) |err| return err;
    if (config.headless or bridge.ended.isSet()) {
        try ipc.send(io, .stdout(), .response, bridge.public_username_json);
        return pipeLoop(&bridge);
    }
    const pipes = try std.Thread.spawn(.{}, desktopPipe, .{&bridge});
    defer pipes.join();
    defer bridge.presented.set(io);
    desktop.run(&bridge, &g) catch |err| {
        std.log.err("desktop {s}: {t}", .{ g.name, err });
        if (!bridge.presented.isSet()) {
            bridge.window_error = err;
        } else {
            bridge.signal(a, .{ .kind = .failed }) catch {};
        }
    };
    // On a native teardown the reader is still needed until the controller
    // consumes our final report and closes the corresponding child.
    bridge.shutdown();
}

pub fn run(io: Io, gpa: Allocator, exe: Bytes, root: Bytes) !void {
    start(io, gpa, exe, root) catch |err| {
        ipc.send(io, .stdout(), .failure, @errorName(err)) catch return err;
    };
}
