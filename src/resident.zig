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
        .poll => return .{ .payload = try bridge.poll(arena) },
        .signal => {
            const msg = try relay.decode(relay.Notice, arena, frame.payload);
            if (msg.kind == .settings) return .{ .settings = .{
                .settings = msg.settings orelse return error.InvalidSettings,
                .reload_language = msg.reload_language,
            } };
            return .{ .payload = try bridge.submit(arena, .{ .signal = &msg }) };
        },
        .request, .request_untranslated, .script, .script_untranslated, .value_notify => return .{ .payload = try bridge.submit(arena, .{ .frame = frame }) },
        else => return error.InvalidWorkerCommand,
    }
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
    const g = try ghost.load(io, a, root);
    try ipc.send(io, .stdout(), .ready, "");
    const frame = try ipc.receive(io, a, .stdin()) orelse return;
    if (frame.kind == .shutdown) return;
    if (frame.kind != .configure) return error.InvalidWorkerCommand;
    const config = try relay.decode(relay.Config, a, frame.payload);
    if (!config.headless) @import("ui/wx.zig").configure(exe);
    if (config.language_snapshot) |snapshot|
        try lang.restore(a, exe, snapshot)
    else
        try lang.init(io, a, exe, config.base, config.settings.language, config.deferred_languages);
    var jobs: [128]relay.Job = undefined;
    var bridge: relay.Bridge = .{ .io = io, .gpa = gpa, .config = config, .jobs = .initBuffer(&jobs) };
    defer bridge.deinit();
    // Imported labels published by the engine can still be in use by the
    // desktop during teardown. Free them only after both threads have left.
    var engine_pool = std.heap.ArenaAllocator.init(gpa);
    defer engine_pool.deinit();
    const engine = try std.Thread.spawn(.{}, session.serve, .{ &bridge, exe, &g, engine_pool.allocator() });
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
