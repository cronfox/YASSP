//! The desktop and unattended mode run the same resident Ghosts. Only this
//! supervisor owns the profile lock, installed package list and SSTP endpoints.
const std = @import("std");
const builtin = @import("builtin");
const t = @import("live_types.zig");
const relay = @import("relay.zig");
const screen = @import("desktop/screen.zig");
const ghost_peers = @import("ghost/peers.zig");
const peer_calls = @import("ghost/peer_calls.zig");
const library = @import("library.zig");
const history = @import("app/history.zig");
const Guard = @import("app/instance.zig").Guard;
const ghost = @import("ghost.zig");
const ipc = @import("ipc.zig");
const router = @import("sstp/router.zig");
const Network = @import("sstp/roster.zig").Network;
const nar = @import("nar.zig");
const n = @import("nar/types.zig");
const mail = @import("nar/inbox.zig");
const requests = @import("nar/requests.zig");
const Download = @import("nar/download.zig").Job;
const Settings = @import("settings.zig");
const PermissionMode = @import("permissions.zig").Mode;
const personal = @import("settings/personal.zig");
const user = @import("settings/user_info.zig");
const GhostOptions = @import("settings/ghost.zig");
const GraphWindow = @import("ui/statistics.zig");
const InspectorWindow = @import("settings/inspector_window.zig");
const RuntimeLog = @import("runtime_log/window.zig");
const explorer = @import("explorer.zig");
const model = @import("explorer/model.zig");
const management = @import("explorer/live.zig");
const vanish = @import("ghost/vanish.zig");
const advice = @import("balloon/recommend.zig");
const jobs = @import("explorer/jobs.zig");
const asset_request = @import("explorer/asset_request.zig");
const package_update = @import("explorer/update/request.zig");
const headline = @import("explorer/headline.zig");
const sensing = @import("explorer/headline/request.zig");
const lang = @import("i18n.zig");
const ui = @import("platform.zig").Native;
const SettingsWindow = if (ui == void) void else ui.SettingsWindow;
const settings_help = @import("settings/help.zig");
const documents = @import("terms/documents.zig");
const media = @import("media.zig");
const statusfeed = @import("app/statusfeed.zig");
const recycle = @import("desktop/recycle_bin.zig");
const dialogs = @import("desktop/dialog.zig");
const chat = @import("ui/messenger.zig");
const messenger = @import("session/messenger.zig");
const upgrade = @import("app/update.zig");
const desktop_action = @import("desktop/action.zig");
const Tray = @import("ui/tray.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Bytes = t.Bytes;
const max_ghosts = t.max_ghosts;
const windows = builtin.os.tag == .windows;

fn is(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn resetDisplay(io: Io, a: Allocator, base: Bytes, target: *const ghost.Ghost, sent: Settings.DisplayRevision, current: Settings.DisplayRevision) !personal.DisplayEdit {
    // A modeless Apply between confirmation and poll owns the fields it touched.
    var display: personal.DisplayEdit = .{};
    inline for (comptime std.meta.fieldNames(personal.Pins)) |field| {
        @field(display.fields, field) = @field(sent, field) == @field(current, field);
    }
    if (!std.meta.eql(display.fields, personal.Pins{}))
        try personal.configure(io, a, base, target.root, display, null);
    return display;
}

test "display menu reset inherits saved defaults and preserves same-named Ghosts and Wine" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const settings: Settings = .{ .language = lang.Code.parse("ja").?, .shell_scale = 119, .balloon_scale = 87, .topmost = true };
    try settings.save(io, a, base);
    const first: ghost.Ghost = .{ .root = "one", .name = "Same", .sakura = "Same", .kero = "", .dll = "", .shell = "red", .default_surface = 0, .charset = "UTF-8", .alpha = null };
    var second = first;
    second.root = "two";
    try personal.configure(io, a, base, first.root, .{ .values = .{ .shell_scale = 151 } }, "/wine/one");
    try personal.configure(io, a, base, second.root, .{ .values = .{ .topmost = false, .balloon_scale = 76 } }, "/wine/two");
    try personal.remember(io, a, base, second.root, .{ .shell_scale = 137 }, .{});
    try personal.remember(io, a, base, second.root, .{ .shell = "red" }, .{});
    const edit = try resetDisplay(io, a, base, &second, .{}, .{});
    try std.testing.expectEqualDeep(settings, try Settings.load(io, a, base));
    const reset = try personal.load(io, a, base, second.root, settings.display_revision);
    try std.testing.expectEqual(null, reset.shell_scale);
    try std.testing.expectEqual(null, reset.balloon_scale);
    try std.testing.expectEqual(null, reset.topmost);
    try std.testing.expectEqualStrings("/wine/two", reset.wine_prefix);
    try std.testing.expectEqualStrings("red", reset.shell);
    try std.testing.expectEqual(151, (try personal.load(io, a, base, first.root, settings.display_revision)).overrides().shell_scale);
    try std.testing.expect(!personal.current(.{ .shell_scale = 137 }, .{}, edit.advance(.{})));
}

test "display menu reset does not overwrite a newer pinned field before the supervisor polls" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const target: ghost.Ghost = .{ .root = "one", .name = "A", .sakura = "A", .kero = "", .dll = "", .shell = "red", .default_surface = 0, .charset = "UTF-8", .alpha = null };
    try personal.configure(io, a, base, target.root, .{ .values = .{ .shell_scale = 137, .balloon_scale = 80 } }, null);
    const now: Settings.DisplayRevision = .{ .balloon_scale = 1 };
    const edit = try resetDisplay(io, a, base, &target, .{}, now);
    const saved = try personal.load(io, a, base, target.root, .{});
    try std.testing.expectEqual(null, saved.shell_scale);
    try std.testing.expectEqual(80, saved.overrides().balloon_scale);
    const epoch = edit.advance(now);
    try std.testing.expect(personal.current(.{ .balloon_scale = 90 }, now, epoch));
    try std.testing.expect(!personal.current(.{ .shell_scale = 137 }, now, epoch));
}

test "unattended transport limits are explicit and ghost lists stop at flags" {
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const opts = try Options.parse(a, &.{ "--ghost", "A", "B", "--headless", "--sstp-listen", "0", "--limit", "2" });
    try std.testing.expectEqualStrings("B", opts.roots[1]);
    try std.testing.expectEqual(0, opts.port.?);
    try std.testing.expectError(error.InvalidLimit, Options.parse(a, &.{ "--limit", "1" }));
    try std.testing.expectError(error.InvalidLimit, Options.parse(a, &.{ "--headless", "--limit", "2", "--sstp-listen", "none" }));
    try std.testing.expectError(error.DuplicateOption, Options.parse(a, &.{ "--media", "--no-media" }));
    try std.testing.expectError(error.MissingArgument, Options.parse(a, &.{ "--ghost", "--trace" }));
    try std.testing.expectError(error.ConflictingTransports, Options.parse(a, &.{ "--explorer", "--headless" }));
    try std.testing.expectError(error.ConflictingTransports, Options.parse(a, &.{ "--headless", "--log-shiori" }));
    const logs = try Options.parse(a, &.{ "--verbose", "--log-shiori" });
    try std.testing.expect(logs.verbose and logs.log_window and logs.log_shiori and !logs.trace);
    const plain = try Options.parse(a, &.{ "--headless", "--trace" });
    try std.testing.expect(!plain.verbose and !plain.log_window and !plain.log_shiori);
    if (builtin.os.tag == .linux) {
        try std.testing.expectEqual(.off, (try Options.parse(a, &.{})).direct);
        const local = try Options.parse(a, &.{ "--headless", "--direct", "--limit", "2" });
        try std.testing.expectEqual(.kagari, local.direct);
        try std.testing.expect(local.port == null);
        const desktop = try Options.parse(a, &.{ "--direct=ninixw", "--sstp-listen", "9821" });
        try std.testing.expectEqual(.ninixw, desktop.direct);
        try std.testing.expectEqual(9821, desktop.port.?);
        try std.testing.expectError(error.ConflictingTransports, Options.parse(a, &.{ "--direct", "--direct=ninixw" }));
        try std.testing.expectError(error.ConflictingTransports, Options.parse(a, &.{ "--headless", "--direct=ninix-kagari", "--sstp-listen", "0" }));
    }
    try std.testing.expectError(error.InvalidDataRoot, Options.parse(a, &.{ "--profile", "relative", "--explorer" }));
    const profile = if (windows) "C:\\YASSP profile" else "/test/YASSP profile";
    const shortcut = try Options.parse(a, &.{ "--profile", profile, "--ghost", "a", "b" });
    try std.testing.expectEqualStrings(profile, shortcut.profile.?);
    try std.testing.expectEqualStrings("b", shortcut.roots[1]);
}

test "gamepad routes shared assignments and retires only holds still owned by a departing window" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    // File-backed IPC exercises the actual private notices without a desktop.
    {
        const replies = try tmp.dir.createFile(io, "replies", .{});
        defer replies.close(io);
        for (0..32) |_| try ipc.send(io, replies, .response, "");
    }
    const replies = try tmp.dir.openFile(io, "replies", .{});
    defer replies.close(io);
    var net: Network = undefined;
    var app: App = undefined;
    app.io = io;
    app.gpa = a;
    app.opts = .{};
    app.quitting = false;
    app.pickers = .{};
    app.activity = .{};
    app.pad_press_time = @splat(0);
    app.count = 4;
    var residents: [4]Instance = undefined;
    const names = [_]Bytes{ "first", "shared", "single", "second" };
    var opened: usize = 0;
    defer for (residents[0..opened]) |*inst| inst.client.child.stdin.?.close(io);
    for (&residents, names, 0..) |*inst, name, i| {
        app.instances[i] = inst;
        inst.io = io;
        inst.id = @splat(@intCast(i));
        inst.g.name = name;
        inst.g.root = name;
        inst.closing = false;
        inst.disconnected = false;
        inst.pad = .{};
        inst.client = .{ .child = undefined, .allocator = a, .ready = "", .ghost = true };
        inst.client.child.id = null;
        inst.client.child.stdin = try tmp.dir.createFile(io, name, .{});
        inst.client.child.stdout = replies;
        opened += 1;
    }
    const both = relay.Notice{ .kind = .pad_interest, .pad_mask = .{ 0, 18, 0, 0 } };
    const one = relay.Notice{ .kind = .pad_interest, .pad_mask = .{ 0, 2, 0, 0 } };
    const none = relay.Notice{ .kind = .pad_interest, .pad_mask = .{ 0, 0, 0, 0 } };
    const first = relay.Notice{ .kind = .pad_button, .pad_key = 'A', .pad_down = true, .pad_time = 10 };
    const other = relay.Notice{ .kind = .pad_button, .pad_key = 'D', .pad_down = true, .pad_time = 10 };
    const up = relay.Notice{ .kind = .pad_button, .pad_key = 'A', .pad_time = 10 };
    const reset = relay.Notice{ .kind = .pad_button };
    const close = relay.Notice{ .kind = .close };
    _ = try app.message(&net, a, 1, both);
    _ = try app.message(&net, a, 2, one);
    _ = try app.message(&net, a, 2, one);
    // An interested source handles its own binding locally, without echo.
    _ = try app.message(&net, a, 1, first);
    _ = try app.message(&net, a, 1, up);
    var press = first;
    press.event = .{ .id = "OnKeyPress", .refs = &.{"not pad input"} };
    _ = try app.message(&net, a, 0, press);
    var hold = first;
    hold.pad_time = 20;
    _ = try app.message(&net, a, 3, hold);
    // The old window's pipe still contains a release and a complete tap.
    // Neither can cancel the newer hold, even when focus is reset.
    _ = try app.message(&net, a, 0, up);
    _ = try app.message(&net, a, 0, first);
    _ = try app.message(&net, a, 0, up);
    // A different key and a repeated press in the same clock tick still count.
    _ = try app.message(&net, a, 0, other);
    _ = try app.message(&net, a, 0, reset);
    _ = try app.message(&net, a, 0, other);
    _ = try app.message(&net, a, 3, close);
    _ = try app.message(&net, a, 3, hold);
    // Even after retirement a queued old press must not revive the key.
    _ = try app.message(&net, a, 0, first);
    _ = try app.message(&net, a, 2, none);
    app.detach(0); // No final release arrived for D.
    _ = try app.message(&net, a, 0, none);

    const expected = [_][]const relay.Notice{
        &.{both},
        &.{ one, first, first, other, .{ .kind = .pad_button, .pad_key = 'D' }, other, up, none, reset },
        &.{ both, first, up, first, first, reset, none },
        &.{ both, close },
    };
    for (names, expected) |name, messages| {
        const file = try tmp.dir.openFile(io, name, .{});
        defer file.close(io);
        for (messages) |*want| {
            const frame = try ipc.receive(io, a, file) orelse return error.MissingPadNotice;
            const actual = try relay.decode(relay.Notice, a, frame.payload);
            try std.testing.expectEqual(want.kind, actual.kind);
            try std.testing.expectEqualDeep(want.pad_mask, actual.pad_mask);
            try std.testing.expectEqual(want.pad_key, actual.pad_key);
            try std.testing.expectEqual(want.pad_down, actual.pad_down);
            try std.testing.expect(actual.pad_time == null);
            try std.testing.expect(actual.event == null);
        }
        try std.testing.expect(try ipc.receive(io, a, file) == null);
    }
}

test "Ghost lifecycle supervisor resolves aliases against installed and available Ghosts, not launch history" {
    const packs = [_]t.Pack{
        .{ .name = "One", .path = "/one" },
        .{ .name = "Two", .path = "/two" },
        .{ .name = "Three", .path = "/three" },
    };
    var app: App = undefined;
    app.io = std.testing.io;
    app.inventory.ghosts = &packs;
    app.manager.job = null;
    app.manager.view = null;
    app.manager.store.data = .{};
    app.last_installed_ghost = "";
    var source: Instance = undefined;
    source.g.root = "/two";
    var other: Instance = undefined;
    other.g.root = "/three";
    app.instances[0] = &source;
    app.instances[1] = &other;
    app.count = 2;
    const change = relay.Notice{ .kind = .switch_ghost, .target = "sequential", .trigger = .script };
    try std.testing.expectEqualStrings("/one", app.destination(&source, change).?.path);
    const random = relay.Notice{ .kind = .call_ghost, .target = "random", .trigger = .script };
    try std.testing.expectEqualStrings("/one", app.destination(&source, random).?.path);
    const last = relay.Notice{ .kind = .call_ghost, .target = "lastinstalled", .trigger = .script };
    try std.testing.expect(app.destination(&source, last) == null);
    app.last_installed_ghost = "/one";
    try std.testing.expectEqualStrings("/one", app.destination(&source, last).?.path);
    app.inventory.ghosts = packs[1..];
    try std.testing.expect(app.destination(&source, last) == null);
    try std.testing.expect(app.destination(&source, random) == null);
    try std.testing.expect(app.destination(&source, .{ .kind = .switch_ghost, .target = "/not-installed" }) == null);
}

test "temporary Ghost first boot records the visit but only keeping its instance promotes it for restart" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const original = try std.fs.path.join(a, &.{ base, "one" });
    const temporary = try std.fs.path.join(a, &.{ base, "two" });
    var app: App = undefined;
    app.io = io;
    app.base = base;
    app.quitting = false;
    var net: Network = undefined;
    var caller: Instance = undefined;
    caller.g.root = original;
    caller.temporary = false;
    caller.closing = false;
    var peer: Instance = undefined;
    peer.g.root = temporary;
    peer.temporary = true;
    peer.closing = false;
    app.instances[0] = &caller;
    app.instances[1] = &peer;
    app.count = 2;
    try library.remember(io, a, base, original);
    try library.recordLaunch(io, a, base, temporary, true);
    try std.testing.expect(!try library.first(io, a, base, temporary));
    try std.testing.expectEqualStrings(original, (try library.last(io, a, base)).?);
    _ = try app.message(&net, a, 1, .{ .kind = .kept_temporary, .target = original });
    try std.testing.expectEqualStrings(temporary, (try library.last(io, a, base)).?);
    try std.testing.expect(!peer.temporary);
    _ = try app.message(&net, a, 0, .{ .kind = .kept_temporary });
    try std.testing.expectEqualStrings(temporary, (try library.last(io, a, base)).?);
}

test "private Balloon launch honors explicit and saved paths before local defaults and keeps bundled destinations global" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    inline for (.{ "ghost/one/balloon/blue", "balloon/blue", "balloon/default" }) |dir| {
        try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = dir ++ "/descript.txt", .data = "name,Blue" });
    }
    try tmp.dir.createDirPath(io, "ghost/one/ghost/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/one/ghost/master/descript.txt", .data = "name,One" });
    try tmp.dir.createDirPath(io, "ghost/two");
    const other = try tmp.dir.realPathFileAlloc(io, "ghost/two", a);
    const root = try tmp.dir.realPathFileAlloc(io, "ghost/one", a);
    const local = try tmp.dir.realPathFileAlloc(io, "ghost/one/balloon/blue", a);
    const shared = try tmp.dir.realPathFileAlloc(io, "balloon/blue", a);
    const generic = try tmp.dir.realPathFileAlloc(io, "balloon/default", a);
    var app: App = undefined;
    app.io = io;
    app.base = base;
    app.selected = null;
    app.inventory = try library.inventory(io, a, base);
    app.manager.store.data = .{ .balloon = generic };
    var scoped = app.inventory;
    try library.scopeBalloons(io, a, base, root, &scoped);
    try std.testing.expectEqualStrings(local, (try app.launchBalloon(a, root, scoped.balloons, "", null)).path);
    try std.testing.expectEqualStrings(local, (try app.launchBalloon(a, root, scoped.balloons, "missing", "Blue")).path);
    try std.testing.expectEqualStrings(shared, (try app.launchBalloon(a, root, scoped.balloons, shared, "Blue")).path);
    app.selected = try ExplicitBalloon.resolve(io, a, base, app.inventory, shared);
    try std.testing.expectEqualStrings(shared, (try app.launchBalloon(a, root, scoped.balloons, local, "Blue")).path);
    app.selected = try ExplicitBalloon.resolve(io, a, base, app.inventory, local);
    try std.testing.expectEqualStrings(local, (try app.launchBalloon(a, root, scoped.balloons, shared, null)).path);
    app.inventory.ghosts = &.{};
    try std.testing.expectEqualStrings(generic, (try app.launchBalloon(a, other, app.inventory.balloons, local, null)).path);
    app.selected = null;
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/one/install.txt", .data = "type,ghost\nname,One\ndirectory,one\nballoon.directory,blue\n" });
    try std.testing.expectEqualStrings(shared, (try app.launchBalloon(a, root, scoped.balloons, "", null)).path);
    try std.testing.expectEqualStrings(local, (try app.launchBalloon(a, root, scoped.balloons, local, null)).path);
}

test "private Balloon supplied for an unpacked Ghost stays private even when its peer launches first" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    inline for (.{ "A/ghost/master", "B/ghost/master" }) |dir| {
        try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = dir ++ "/descript.txt", .data = "name,Twin" });
    }
    inline for (.{ "A/Balloon/local", "profile/balloon/shared", "profile/groups/G/balloon/group", "loose/balloon/custom" }) |dir| {
        try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = dir ++ "/descript.txt", .data = "name,Blue" });
    }
    const base = try tmp.dir.realPathFileAlloc(io, "profile", a);
    var app: App = undefined;
    app.io = io;
    app.base = base;
    app.inventory = try library.inventory(io, a, base);
    app.manager.store.data = .{};
    const owner = try tmp.dir.realPathFileAlloc(io, "A", a);
    const other = try tmp.dir.realPathFileAlloc(io, "B", a);
    const local = try tmp.dir.realPathFileAlloc(io, "A/Balloon/local", a);
    const shared = try tmp.dir.realPathFileAlloc(io, "profile/balloon/shared", a);
    var scoped = app.inventory;
    try library.scopeBalloons(io, a, base, owner, &scoped);
    app.selected = try ExplicitBalloon.resolve(io, a, base, app.inventory, local);
    try std.testing.expectEqualStrings(shared, (try app.launchBalloon(a, other, app.inventory.balloons, shared, null)).path);
    try std.testing.expectEqualStrings(local, (try app.launchBalloon(a, owner, scoped.balloons, shared, null)).path);

    for ([_]Bytes{ "profile/balloon/shared", "profile/groups/G/balloon/group", "loose/balloon/custom" }) |dir| {
        const path = try tmp.dir.realPathFileAlloc(io, dir, a);
        app.selected = try ExplicitBalloon.resolve(io, a, base, app.inventory, path);
        try std.testing.expectEqualStrings(path, (try app.launchBalloon(a, owner, scoped.balloons, local, null)).path);
        try std.testing.expectEqualStrings(path, (try app.launchBalloon(a, other, app.inventory.balloons, "", null)).path);
    }
}

test "temporary Ghost reload and failed switch preserve restart history until Keep or a new call" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    inline for (.{ "a", "b" }) |folder| {
        try tmp.dir.createDirPath(io, folder ++ "/ghost/master");
        try tmp.dir.createDirPath(io, folder ++ "/shell/master");
        try tmp.dir.writeFile(io, .{ .sub_path = folder ++ "/ghost/master/descript.txt", .data = "name,Twin\nshiori.transport,shiori-exe\nshiori.cache,1\n" });
        try tmp.dir.writeFile(io, .{ .sub_path = folder ++ "/ghost/master/shiori.exe", .data = "" });
    }
    const original = try tmp.dir.realPathFileAlloc(io, "a", a);
    const temporary = try tmp.dir.realPathFileAlloc(io, "b", a);
    const missing = try std.fs.path.join(a, &.{ base, "missing" });
    const packs = [_]t.Pack{
        .{ .name = "Twin", .path = original },
        .{ .name = "Twin", .path = temporary },
        .{ .name = "Missing", .path = missing },
    };
    const Resident = struct {
        fn start(inst: *Instance, allocator: Allocator, scratch: Allocator, _: Bytes, config: *const relay.Config) !void {
            var bridge: relay.Bridge = .{
                .io = inst.io,
                .gpa = allocator,
                .jobs = .empty,
                .config = try relay.decode(relay.Config, scratch, try relay.encode(scratch, config.*)),
            };
            defer bridge.deinit();
            var stage = try @import("stage.zig").Stage.init(&bridge, &inst.g);
            defer stage.deinit();
            if (stage.info.reload) {
                try std.testing.expect(stage.info.origin == null);
                try std.testing.expectEqualStrings("YASSP", stage.info.balloon.name);
            }
            try std.testing.expectEqual(inst.temporary, stage.temporary);
            inst.username = null;
            // Only the process boundary is synthetic: acknowledge the bounded
            // switch and peer notices, draining the input through shutdown.
            inst.client = try ipc.Client.spawnGhost(inst.io, allocator, &.{
                "/bin/sh", "-c",
                \\printf 'YSP1\001\000\000\000\000'
                \\for i in 1 2 3 4 5 6 7 8; do printf 'YSP1\003\000\000\000\000'; done
                \\cat >/dev/null
            });
        }
    };
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var app: App = .{
        .io = io,
        .gpa = gpa,
        .exe = "",
        .base = base,
        .env = &env,
        .opts = .{ .headless = true },
        .guard = undefined,
        .inbox = undefined,
        .catalog = .init(gpa),
        .inventory = .{ .ghosts = &packs },
        .selected = null,
        .saved = .{},
        .settings = .{},
        .lifetime = a,
        .manager = try .init(io, gpa, base, ""),
        .bin = .{ .next = std.math.maxInt(u64) },
        .start_resident = Resident.start,
    };
    defer app.catalog.deinit();
    defer app.manager.deinit();
    defer app.purgeCache();
    defer app.activity.deinit(gpa);
    defer while (app.count != 0) app.remove(app.count - 1);
    var net = Network.init(io, gpa, null, true, .off, null);
    defer net.shutdown();

    try library.remember(io, a, base, original);
    const call: App.Launch = .{ .caller = @splat('a'), .temporary = true, .origin = .{ .kind = .call, .sakura = "A", .name = "Twin", .path = original } };
    try app.open(packs[1], call);
    // The explicit launch path may have been trashed after switching to a
    // different Balloon. A stale argument must not abort reload or rollback.
    app.selected = .{ .pack = .{ .name = "Removed", .path = try std.fs.path.join(a, &.{ base, "balloon", "removed" }) } };
    for ([_]relay.Notice{
        .{ .kind = .reload },
        .{ .kind = .switch_ghost, .target = temporary },
        .{ .kind = .switch_ghost, .target = missing },
        .{ .kind = .switch_ghost, .target = missing },
    }, 0..) |request, index| {
        const before = app.instances[0].id;
        _ = try app.message(&net, a, 0, request);
        try std.testing.expect(app.instances[0].closing);
        _ = try app.message(&net, a, 0, .{ .kind = if (index == 3) .cache_suspended else .stopped });
        const reopened = app.residentAt(temporary) orelse return error.MissingResident;
        try std.testing.expectEqual(index == 3, is(&before, &reopened.id));
        try std.testing.expectEqualStrings(original, (try library.last(io, a, base)).?);
        try std.testing.expect(reopened.temporary);
    }
    _ = try app.message(&net, a, 0, .{ .kind = .kept_temporary });
    try std.testing.expectEqualStrings(temporary, (try library.last(io, a, base)).?);
    try app.publish(&net, app.instances[0]);
    app.remove(0);

    try app.open(packs[1], call);
    _ = try app.message(&net, a, 0, .{ .kind = .switch_ghost, .target = original });
    _ = try app.message(&net, a, 0, .{ .kind = .cache_suspended });
    try std.testing.expectEqualStrings(original, (try library.last(io, a, base)).?);
    _ = try app.message(&net, a, 0, .{ .kind = .call_ghost, .target = temporary });
    try std.testing.expectEqualStrings(temporary, (try library.last(io, a, base)).?);
    try std.testing.expect(!app.residentAt(temporary).?.temporary);
}

test "temporary Ghost supervisor accepts only explicit installed paths without touching namesakes or live instances" {
    const packs = [_]t.Pack{
        .{ .name = "Same", .path = "/one" },
        .{ .name = "Same", .path = "/two" },
        .{ .name = "Same", .path = "/three" },
    };
    var app: App = undefined;
    app.opts.headless = false;
    app.inventory.ghosts = &packs;
    var caller: Instance = undefined;
    caller.g.root = packs[0].path;
    var peer: Instance = undefined;
    peer.g.root = packs[1].path;
    app.instances[0] = &caller;
    app.instances[1] = &peer;
    app.count = 2;
    var msg = relay.Notice{ .kind = .call_ghost, .temporary = true };
    for ([_]Bytes{ "Same", "/one", "/two", "/missing" }) |target| {
        msg.target = target;
        try std.testing.expect(app.destination(&caller, msg) == null);
    }
    msg.target = "/three";
    try std.testing.expectEqualStrings("/three", app.destination(&caller, msg).?.path);
    msg.trigger = .script;
    try std.testing.expect(app.destination(&caller, msg) == null);
    msg.trigger = .automatic;
    try std.testing.expect(app.destination(&caller, msg) == null);
    msg.trigger = .manual;
    app.opts.headless = true;
    try std.testing.expect(app.destination(&caller, msg) == null);
    msg.temporary = false;
    msg.target = "/two";
    try std.testing.expectEqualStrings("/two", app.destination(&caller, msg).?.path);
}

test "Ghost lifecycle sequential change follows stable Explorer display order and update rank" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    inline for (.{ "a", "b", "c", "d" }, .{ "Alpha", "Charlie", "Bravo", "bravo" }) |folder, name| {
        const root = "ghost/" ++ folder ++ "/ghost/master";
        try tmp.dir.createDirPath(io, root);
        try tmp.dir.writeFile(io, .{ .sub_path = root ++ "/descript.txt", .data = "name," ++ name ++ "\n" });
    }
    var app: App = undefined;
    app.io = io;
    app.base = try tmp.dir.realPathFileAlloc(io, ".", a);
    app.inventory.ghosts = try library.list(io, a, app.base, .ghost);
    app.manager.view = null;
    app.manager.store.data = .{};
    var source: Instance = undefined;
    const change = relay.Notice{ .kind = .switch_ghost, .trigger = .script, .target = "sequential" };
    const ordered = [_]Bytes{ "a", "c", "d", "b" };
    const ranked = [_]Bytes{ "b", "d", "a", "c" };
    for ([_][]const Bytes{ &ordered, &ranked }, 0..) |folders, pass| {
        if (pass == 1) app.manager.store.data.results = &.{
            .{ .path = app.inventory.ghosts[1].path, .status = .checked, .count = 1 },
            .{ .path = app.inventory.ghosts[3].path, .status = .failed },
        };
        const context = model.Context{ .io = io, .base = app.base, .preferences = app.manager.store.data, .owner = null, .active = &.{} };
        const rows = try context.list(a, .ghost);
        for (folders, rows, 0..) |folder, row, index| {
            try std.testing.expectEqualStrings(folder, row.entry.pack.folder);
            source.g.root = row.entry.pack.path;
            try std.testing.expectEqualStrings(folders[(index + 1) % folders.len], app.destination(&source, change).?.folder);
        }
    }
}

test "Ghost lifecycle sequential switches follow persisted Explorer sort column, direction and favorites" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    inline for (.{ "a", "b", "c" }, .{ "Alpha", "Charlie", "Bravo" }, .{ "Wayne", "Yuki", "Zoe" }) |folder, name, author| {
        const root = "ghost/" ++ folder ++ "/ghost/master";
        try tmp.dir.createDirPath(io, root);
        try tmp.dir.writeFile(io, .{ .sub_path = root ++ "/descript.txt", .data = "name," ++ name ++ "\ncraftman," ++ author ++ "\n" });
    }
    var app: App = undefined;
    app.io = io;
    app.gpa = std.testing.allocator;
    app.base = try tmp.dir.realPathFileAlloc(io, ".", a);
    app.inventory.ghosts = try library.list(io, a, app.base, .ghost);
    app.count = 0;
    app.manager.view = null;
    const Store = @import("explorer/profile.zig").Store;
    const columns = comptime blk: {
        var widths: Bytes = "";
        for (0..9) |_| widths = widths ++ " 0 85 185 130 145 265 120 115 115 172 172 170";
        break :blk widths;
    };
    const head = "1 60 15 1024 768 ";
    const change = relay.Notice{ .kind = .switch_ghost, .trigger = .script, .target = "sequential" };
    var source: Instance = undefined;
    for ([_]struct { layout: Bytes, start: usize, next: Bytes }{
        .{ .layout = head ++ "1 1 0 1" ++ columns, .start = 2, .next = "Alpha" },
        .{ .layout = head ++ "1 1 0 1" ++ columns, .start = 0, .next = "Charlie" },
        .{ .layout = head ++ "3 0 0 1" ++ columns, .start = 0, .next = "Charlie" },
        .{ .layout = head ++ "4 1 0 1" ++ columns, .start = 2, .next = "Charlie" },
        .{ .layout = head ++ "1 0 1 1" ++ columns, .start = 0, .next = "Charlie" },
        .{ .layout = head ++ "1 1 0 1", .start = 2, .next = "Charlie" },
    }) |case| {
        var settings = try Store.init(io, app.gpa, app.base);
        defer settings.deinit();
        try settings.save(.{ .layout = case.layout, .favorites = &.{ app.inventory.ghosts[0].path, app.inventory.ghosts[1].path } });
        app.manager.store = try Store.init(io, app.gpa, app.base);
        defer app.manager.store.deinit();
        source.g.root = app.inventory.ghosts[case.start].path;
        try std.testing.expectEqualStrings(case.next, app.destination(&source, change).?.name);
    }
}

test "Ghost lifecycle lastinstalled survives a real catalog refresh but not removal" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/new/ghost/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/new/ghost/master/descript.txt", .data = "name,Newest\nsakura.name,B\n" });
    var controller: App = undefined;
    controller.io = io;
    controller.gpa = std.testing.allocator;
    controller.base = try tmp.dir.realPathFileAlloc(io, ".", a);
    controller.manager = try .init(io, controller.gpa, controller.base, "");
    defer controller.manager.deinit();
    controller.catalog = .init(controller.gpa);
    defer controller.catalog.deinit();
    controller.count = 0;
    controller.last_installed = .{};
    controller.last_installed_ghost = "";
    const installed = try tmp.dir.realPathFileAlloc(io, "ghost/new", a);
    try controller.refresh(a, .{ .items = &.{.{ .kind = .ghost, .name = "Newest", .path = installed, .replaced = false }} });
    _ = try controller.readCatalog(.{ .ghost = true });
    try controller.refresh(a, .{ .items = &.{} });
    var source: Instance = undefined;
    source.g.root = "/other";
    const change = relay.Notice{ .kind = .switch_ghost, .trigger = .script, .target = "lastinstalled" };
    try std.testing.expectEqualStrings("B", controller.destination(&source, change).?.sakura);
    try tmp.dir.deleteFile(io, "ghost/new/ghost/master/descript.txt");
    try controller.refresh(a, .{ .items = &.{} });
    try std.testing.expect(controller.destination(&source, change) == null);
}

test "resident reload reopens the requested Ghost when the cached backend disconnected" {
    try exerciseCache(.disconnected);
}

test "resident cache preserves an unchanged installation across rescan and an unrelated failed launch" {
    try exerciseCache(.unchanged);
}

test "resident cache launches the replacement after a descriptor change at the same path" {
    try exerciseCache(.changed);
}

test "resident cache rejects a stale directory generation even with an identical descriptor" {
    try exerciseCache(.replaced);
}

test "resident cache never resumes a removed interpreter without a rescan" {
    try exerciseCache(.missing);
}

test "resident cache never resumes a replaced interpreter without a rescan" {
    try exerciseCache(.backend);
}

fn exerciseCache(scenario: enum { disconnected, unchanged, changed, replaced, missing, backend }) !void {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "ghost/a/ghost/master");
    try tmp.dir.createDirPath(io, "ghost/a/shell/master");
    const root = try tmp.dir.realPathFileAlloc(io, "ghost/a", a);
    const descriptor = "ghost/a/ghost/master/descript.txt";
    const backend = "ghost/a/ghost/master/shiori.exe";
    const config = "\nshiori.transport,shiori-exe\nshiori.cache,1\n";
    try tmp.dir.writeFile(io, .{ .sub_path = descriptor, .data = "name,A" ++ config });
    try tmp.dir.writeFile(io, .{ .sub_path = backend, .data = "" });
    try tmp.dir.writeFile(io, .{
        .sub_path = "resident",
        .flags = .{ .permissions = .executable_file },
        .data = try a.print(
            \\#!/bin/sh
            \\[ "$1" = "__live" ] || exit 2
            \\printf 'YSP1\001\005\000\000\000fresh'
            \\printf 'YSP1\003\000\000\000\000'
            \\printf 'YSP1{s}'
            \\IFS= read -r stop || exit 0
            \\
        , .{if (scenario == .disconnected) "\\004\\021\\000\\000\\000ChildDisconnected" else "\\003\\000\\000\\000\\000"}),
    });
    const exe = try tmp.dir.realPathFileAlloc(io, "resident", a);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    var app: App = .{
        .io = io,
        .gpa = gpa,
        .exe = exe,
        .base = base,
        .env = &env,
        .opts = .{ .headless = true },
        .guard = undefined,
        .inbox = undefined,
        .catalog = .init(gpa),
        .inventory = .{},
        .selected = null,
        .saved = .{},
        .settings = .{},
        .lifetime = a,
        .manager = try .init(io, gpa, base, exe),
    };
    defer app.manager.deinit();
    defer app.catalog.deinit();
    defer app.purgeCache();
    defer app.activity.deinit(gpa);
    defer while (app.count != 0) app.remove(app.count - 1);
    _ = try app.readCatalog(.{ .ghost = true });
    try app.open(app.inventory.ghosts[0], .{});
    const cached = app.instances[0];
    const original = cached.id;
    cached.closing = true;
    app.detach(0);
    app.cached = cached;

    switch (scenario) {
        .disconnected => {},
        .unchanged => {
            try app.refresh(a, .{ .items = &.{} });
            const other = try std.fs.path.join(a, &.{ base, "absent" });
            try std.testing.expectError(error.FileNotFound, app.open(.{ .name = "Absent", .path = other }, .{}));
        },
        .changed => {
            try tmp.dir.writeFile(io, .{ .sub_path = descriptor, .data = "name,C" ++ config });
            try app.refresh(a, .{ .items = &.{} });
        },
        .replaced => {
            try tmp.dir.rename("ghost/a", tmp.dir, "old", io);
            try tmp.dir.createDirPath(io, "ghost/a");
            try tmp.dir.rename("old/ghost", tmp.dir, "ghost/a/ghost", io);
            try tmp.dir.rename("old/shell", tmp.dir, "ghost/a/shell", io);
        },
        .missing => {
            try tmp.dir.deleteFile(io, backend);
            try std.testing.expectError(error.FileNotFound, app.open(app.inventory.ghosts[0], .{}));
            try std.testing.expect(app.cached == null and app.count == 0);
            try std.testing.expectEqual(1, app.activity.view().ghost[0].boots);
            return;
        },
        .backend => {
            try tmp.dir.rename(backend, tmp.dir, "old.exe", io);
            try tmp.dir.writeFile(io, .{ .sub_path = backend, .data = "" });
        },
    }
    try app.open(app.inventory.ghosts[0], .{ .origin = .{ .kind = .change, .name = "Previous", .sakura = "B", .path = "/previous" } });
    try std.testing.expectEqual(1, app.count);
    try std.testing.expect(app.cached == null);
    try std.testing.expectEqualStrings("fresh", app.instances[0].client.ready);
    try std.testing.expectEqualStrings(root, app.instances[0].g.root);
    try std.testing.expectEqualStrings(if (scenario == .changed) "C" else "A", app.instances[0].g.name);
    try std.testing.expectEqual(scenario == .unchanged, is(&original, &app.instances[0].id));
    try std.testing.expectEqual(@as(u64, if (scenario == .unchanged) 1 else 2), app.activity.view().ghost[0].boots);
}

test "recent menu authorization stops on cancellation, owner loss and disabled or replaced plugins" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Bytes{ "headline/news", "plugin/tool" }) |dir| try tmp.dir.createDirPath(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "headline/news/descript.txt", .data = "name,News\ntype,rss\nurl,https://example.org/\nfeed,https://example.org/feed\n" });
    const original = "name,Tool\nid,T1\nfilename,old.so\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/tool/descript.txt", .data = original });
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/tool/old.so", .data = "old" });
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/tool/new.so", .data = "new" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const view = try library.inventory(io, a, base);
    const owner: model.Id = @splat('1');
    const Consent = struct {
        accept: bool = false,
        alive: bool = true,
        details: Bytes = "",
        replace: ?Io.Dir = null,

        pub fn confirm(self: *@This(), arena_alloc: Allocator, _: lang.Key, details: Bytes) !bool {
            self.details = try arena_alloc.dupe(u8, details);
            if (self.replace) |dir| try dir.writeFile(std.testing.io, .{
                .sub_path = "plugin/tool/descript.txt",
                .data = "name,Tool\nid,T1\nfilename,new.so\n",
            });
            return self.accept;
        }

        fn active(self: *@This()) bool {
            return self.alive;
        }
    };
    var consent: Consent = .{};
    var manager = try explorer.Manager.init(io, std.testing.allocator, base, "");
    defer manager.deinit();
    var recent = try RecentRequest.init(std.testing.allocator, owner, true, view.headlines[0].path, t.RecentKey.capture(io, view.headlines[0]).?);
    defer recent.memory.deinit();
    try std.testing.expect(try recent.authorize(a, &manager, "Owner", null, &consent) == null);
    try std.testing.expectEqualStrings("https://example.org/feed", consent.details);
    try std.testing.expect(manager.job == null);
    consent.accept = true;
    consent.alive = false;
    try std.testing.expect(try recent.authorize(a, &manager, "Owner", null, &consent) == null);
    try std.testing.expect(manager.job == null);

    const path = view.plugins[0].path;
    var plugin = try RecentRequest.init(std.testing.allocator, owner, false, path, t.RecentKey.capture(io, view.plugins[0]).?);
    defer plugin.memory.deinit();
    consent = .{ .accept = true, .replace = tmp.dir };
    try std.testing.expect(try plugin.authorize(a, &manager, "Owner", null, &consent) == null);
    try std.testing.expectEqualStrings(try tmp.dir.realPathFileAlloc(io, "plugin/tool/old.so", a), consent.details);
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/tool/descript.txt", .data = original });
    consent = .{ .accept = true };
    const cmd = (try plugin.authorize(a, &manager, "Owner", null, &consent)).?;
    try std.testing.expectEqual(.plugin, cmd.kind);
    try std.testing.expectEqualStrings(path, cmd.path);
    try std.testing.expectEqualStrings(consent.details, cmd.plugin_image.?.dll);
    try management.setPlugin(io, a, base, path, false, false);
    consent.details = "";
    try std.testing.expect(try plugin.authorize(a, &manager, "Owner", null, &consent) == null);
    try std.testing.expectEqualStrings("", consent.details);
    try management.setPlugin(io, a, base, path, true, false);
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/tool/descript.txt", .data = "name,Tool\nid,T2\nfilename,old.so\n" });
    try std.testing.expect(try plugin.authorize(a, &manager, "Owner", null, &consent) == null);
    try std.testing.expectEqualStrings("", consent.details);
}

test "offline voice supervisor drops a pending authorization when its resident disappears" {
    var app: App = undefined;
    app.opts = .{};
    app.count = 0;
    app.voice = .{};
    app.voice.request(@splat('0'), .{ .kind = .open_voice_recognition, .scope = 1 });
    try std.testing.expect(app.voice.pending != null);
    var net: Network = undefined;
    try app.pumpVoice(&net, std.testing.allocator);
    try std.testing.expect(app.voice.pending == null and app.voice.job == null);
}

test "recycle bin empty permission is an explicit desktop-only launch option" {
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const flag = "--allow-empty-recycle-bin-once";
    try std.testing.expect(!(try Options.parse(a, &.{})).bin_gate.enabled);
    try std.testing.expect((try Options.parse(a, &.{flag})).bin_gate.enabled);
    try std.testing.expectError(error.ConflictingTransports, Options.parse(a, &.{ flag, "--headless" }));
    try std.testing.expectError(error.DuplicateOption, Options.parse(a, &.{ flag, flag }));
}

const Options = struct {
    roots: []const Bytes = &.{},
    profile: ?Bytes = null,
    explorer: bool = false,
    balloon: ?Bytes = null,
    headless: bool = false,
    trace: bool = false,
    verbose: bool = false,
    log_window: bool = false,
    log_shiori: bool = false,
    port: ?u16 = 9801,
    direct: Network.Direct = .off,
    limit: ?usize = null,
    share_media: ?bool = null,
    bin_gate: recycle.Gate = .{},

    fn parse(a: Allocator, args: []const Bytes) !Options {
        var opt: Options = .{};
        var roots: std.ArrayList(Bytes) = .empty;
        var listen = false;
        var it: usize = 0;
        while (it < args.len) {
            const key = args[it];
            it += 1;
            if (is(key, "--explorer")) {
                opt.explorer = true;
            } else if (is(key, "--profile")) {
                if (opt.profile != null) return error.DuplicateOption;
                if (it == args.len) return error.MissingArgument;
                if (!std.fs.path.isAbsolute(args[it])) return error.InvalidDataRoot;
                opt.profile = args[it];
                it += 1;
            } else if (is(key, "--headless")) {
                opt.headless = true;
            } else if (is(key, "--media") or is(key, "--no-media")) {
                if (opt.share_media != null) return error.DuplicateOption;
                opt.share_media = is(key, "--media");
            } else if (is(key, "--allow-empty-recycle-bin-once")) {
                if (opt.bin_gate.enabled) return error.DuplicateOption;
                opt.bin_gate.enabled = true;
            } else if (is(key, "--trace")) {
                opt.trace = true;
            } else if (is(key, "--verbose")) {
                opt.verbose = true;
            } else if (is(key, "--log-window") or is(key, "--log-shiori")) {
                opt.log_window = true;
                if (is(key, "--log-shiori")) opt.log_shiori = true;
            } else if (is(key, "--direct") or is(key, "--direct=ninix-kagari") or is(key, "--direct=ninixw")) {
                if (opt.direct != .off) return error.ConflictingTransports;
                opt.direct = switch (builtin.os.tag) {
                    .windows => if (is(key, "--direct")) .win32 else return error.UnsupportedPlatform,
                    .linux => if (is(key, "--direct=ninixw")) .ninixw else .kagari,
                    else => return error.UnsupportedPlatform,
                };
            } else if (is(key, "--ghost")) {
                const start = it;
                while (it < args.len and !std.mem.startsWith(u8, args[it], "--")) : (it += 1) {
                    if (roots.items.len == max_ghosts) return error.TooManyGhosts;
                    try roots.append(a, args[it]);
                }
                if (start == it) return error.MissingArgument;
            } else if (is(key, "--balloon") or is(key, "--sstp-listen") or is(key, "--limit")) {
                if (it == args.len or std.mem.startsWith(u8, args[it], "--")) return error.MissingArgument;
                const arg = args[it];
                it += 1;
                if (is(key, "--balloon")) {
                    if (opt.balloon != null) return error.DuplicateBalloon;
                    opt.balloon = arg;
                } else if (is(key, "--limit")) {
                    if (opt.limit != null) return error.InvalidLimit;
                    opt.limit = std.fmt.parseUnsigned(usize, arg, 10) catch return error.InvalidLimit;
                } else {
                    if (listen) return error.ConflictingTransports;
                    listen = true;
                    opt.port = if (is(arg, "none")) null else std.fmt.parseUnsigned(u16, arg, 10) catch return error.InvalidPort;
                }
            } else return error.UnknownOption;
        }
        if (opt.headless and (opt.explorer or opt.bin_gate.enabled or opt.log_window)) return error.ConflictingTransports;
        if (opt.headless and opt.direct != .off) {
            if (listen) return error.ConflictingTransports;
            opt.port = null;
        } else if (windows and !opt.headless) {
            if (opt.direct != .off) return error.ConflictingTransports;
            opt.direct = .win32;
        }
        if (opt.limit != null and (!opt.headless or opt.limit.? == 0 or (opt.port == null and opt.direct == .off))) return error.InvalidLimit;
        opt.roots = roots.items;
        return opt;
    }
};

test "property metadata survives an absolute launch, peer transfer and path-only reload" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = std.testing.allocator;
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.createDirPath(io, "shell/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/shiori.dll", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var player = @import("player.zig").Player.init(gpa, 0, null);
    defer player.deinit();
    var props: @import("session/properties.zig").Properties = .{};
    defer props.deinit(gpa);
    var info: t.Identity = .{ .name = "Away", .sakura = "A", .root = root, .id = "id", .shell = .{ .name = "", .path = "" }, .balloon = .{ .name = "", .path = "" } };
    const created = @import("library/package_time.zig").created(tmp.dir);
    for ([_]Bytes{ "Author", "Reloaded" }, 0..) |author, i| {
        const descriptor = try std.fmt.allocPrint(a, "name,Away\nsakura.name,A\ncraftmanw,{s}\nhomeurl,https://name:private@example.org/\n", .{author});
        try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/descript.txt", .data = descriptor });
        var peer: t.ActiveGhost = undefined;
        {
            var temp = Arena.init(gpa);
            defer temp.deinit();
            const scratch = temp.allocator();
            const pack = if (i == 0) try library.resolve(io, scratch, root, &.{}, root) else t.Pack{ .name = "", .path = root };
            const g = try ghost.load(io, scratch, pack.path);
            info.metadata = try library.ghostMetadata(io, a, scratch, &.{}, pack, &g);
            try std.testing.expectEqual(created, info.metadata.?.install_time);
            try std.testing.expect(g.package_uuid != null);
            try std.testing.expectEqual(g.package_uuid, info.metadata.?.package_uuid);
            const active = t.ActiveGhost{ .name = g.name, .path = g.root, .sakura = g.sakura, .metadata = info.metadata };
            const bytes = try relay.encode(scratch, active);
            try std.testing.expect(std.mem.find(u8, bytes, "private") == null);
            peer = try (try relay.decode(t.ActiveGhost, scratch, bytes)).copy(a);
            try std.testing.expectEqual(created, peer.metadata.?.install_time);
        }
        const local = try props.variables(io, a, info, .{}, "", .{ .player = &player });
        try std.testing.expectEqualStrings(author, try @import("sakura/translate.zig").expand(a, "%property[currentghost.craftmanw]", local));
        var other = info;
        other.name = "Other";
        other.sakura = "Other";
        other.root = "/other";
        other.metadata = null;
        other.active = &.{peer};
        const remote = try props.variables(io, a, other, .{}, "", .{ .player = &player });
        try std.testing.expectEqualStrings(author, try @import("sakura/translate.zig").expand(a, "%property[activeghostlist.index(1).craftmanw]", remote));
    }
}

test "live roster delivers installed author edits and public username changes to another resident only on change" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const file = "ghost/a/ghost/master/descript.txt";
    try tmp.dir.createDirPath(io, "ghost/a/ghost/master");
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "name,A\nsakura.name,One\ncraftmanw,Old\n" });
    {
        const replies = try tmp.dir.createFile(io, "replies", .{});
        defer replies.close(io);
        for (0..12) |_| try ipc.send(io, replies, .response, "");
    }
    const replies = try tmp.dir.openFile(io, "replies", .{});
    defer replies.close(io);
    const first = try tmp.dir.createFile(io, "first", .{});
    defer first.close(io);
    const second = try tmp.dir.createFile(io, "second", .{});
    defer second.close(io);
    const inbox = try tmp.dir.openFile(io, "second", .{});
    defer inbox.close(io);
    var app: App = undefined;
    app.io = io;
    app.base = base;
    app.gpa = a;
    app.catalog = .init(a);
    defer app.catalog.deinit();
    app.inventory = try library.inventory(io, app.catalog.allocator(), base);
    app.last_installed = .{};
    app.last_installed_ghost = "";
    app.quitting = false;
    app.cached = null;
    app.count = 2;
    var residents: [2]Instance = undefined;
    const root = try tmp.dir.realPathFileAlloc(io, "ghost/a", a);
    for (&residents, [_]Io.File{ first, second }, 0..) |*inst, input, i| {
        inst.io = io;
        inst.id = @splat(@intCast(i));
        inst.g = .{ .root = if (i == 0) root else base, .name = if (i == 0) "A" else "B", .sakura = if (i == 0) "One" else "Two", .kero = "", .dll = "", .shell = "", .default_surface = 0, .charset = "UTF-8", .alpha = null };
        inst.ids = .{ 0, -1 };
        inst.metadata = null;
        inst.username = if (i == 0) try a.dupe(u8, "First") else null;
        inst.closing = false;
        inst.disconnected = false;
        inst.client = .{ .child = undefined, .allocator = a, .ready = "", .ghost = true };
        inst.client.child.id = null;
        inst.client.child.stdin = input;
        inst.client.child.stdout = replies;
        app.instances[i] = inst;
    }
    var net: Network = undefined;
    const descriptor = relay.Notice{ .kind = .descriptors_changed, .descriptors = .{ .ghost = true }, .others = &.{ "A", "One", "", "" } };
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "name,A\nsakura.name,One\ncraftmanw,Changed\n" });
    _ = try app.message(&net, a, 0, descriptor);
    _ = try app.message(&net, a, 0, descriptor);
    // Full Ghost reloads also report the reset surfaces, even if identical.
    _ = try app.message(&net, a, 0, .{ .kind = .surface, .ids = .{ 0, -1 } });
    const frame = try ipc.receive(io, a, inbox) orelse return error.MissingCatalogRefresh;
    const update = try relay.decode(relay.Notice, a, frame.payload);
    try std.testing.expectEqual(.refresh, update.kind);
    var info: t.Identity = .{ .name = "B", .sakura = "Two", .root = base, .id = "id", .shell = .{ .name = "", .path = "" }, .balloon = .{ .name = "", .path = "" }, .active = try app.activeGhosts(a, &residents[1]) };
    update.inventory.?.apply(&info);
    var player = @import("player.zig").Player.init(a, 0, null);
    defer player.deinit();
    var props: @import("session/properties.zig").Properties = .{};
    defer props.deinit(a);
    const vars = try props.variables(io, a, info, .{}, "", .{ .player = &player });
    try std.testing.expectEqualStrings("Changed", try @import("sakura/translate.zig").expand(a, "%property[activeghostlist(A).craftmanw]", vars));
    try std.testing.expect(try ipc.receive(io, a, inbox) == null);
    for ([_]Bytes{ "表", "" }) |name| {
        const msg = relay.Notice{ .kind = .public_username, .target = name };
        _ = try app.message(&net, a, 0, msg);
        _ = try app.message(&net, a, 0, msg);
        const peer_frame = try ipc.receive(io, a, inbox) orelse return error.MissingPeerUpdate;
        const peers = try relay.decode(relay.Notice, a, peer_frame.payload);
        try std.testing.expectEqual(.peers, peers.kind);
        if (name.len != 0) {
            try std.testing.expectEqualStrings("表", peers.active[0].username.?);
        } else try std.testing.expect(peers.active[0].username == null);
        try std.testing.expect(try ipc.receive(io, a, inbox) == null);
    }
    var save = App.GhostSave{ .app = &app, .root = root, .count = 1 };
    save.recipients[0] = &residents[0];
    App.GhostSave.committed(&save, a, null, .{ .owner = user.Owner.init(1, "A") });
    _ = try app.message(&net, a, 0, .{ .kind = .public_username, .target = "Stale" });
    try std.testing.expect(try ipc.receive(io, a, inbox) == null);
    try std.testing.expect((try app.activeGhosts(a, &residents[1]))[0].username == null);
}

const property_metadata = @import("library/metadata.zig");

/// A menu may be dismissed and its originating IPC frame released before
/// the outer UI pump can safely ask for consent.
const RecentRequest = struct {
    memory: Arena,
    owner: model.Id,
    sensor: bool,
    path: Bytes,
    key: t.RecentKey,

    fn init(gpa: Allocator, owner: model.Id, sensor: bool, path: Bytes, key: t.RecentKey) !RecentRequest {
        var memory = Arena.init(gpa);
        errdefer memory.deinit();
        const a = memory.allocator();
        const target = try a.dupe(u8, path);
        const identity = try key.copy(a);
        return .{ .memory = memory, .owner = owner, .sensor = sensor, .path = target, .key = identity };
    }

    fn authorize(self: *const RecentRequest, a: Allocator, manager: *explorer.Manager, owner_name: Bytes, wine_prefix: ?Bytes, consent: anytype) !?management.Command {
        if (manager.job != null) return error.PackageBusy;
        if (!self.sensor) {
            const command = try explorer.confirmPlugin(manager.io, a, manager.base, self.path, self.key, consent);
            return if (consent.active()) command else null;
        }
        const catalog = @import("explorer/catalog.zig");
        const entry = for (try catalog.list(manager.io, a, manager.base, .headline, "")) |entry| {
            if (is(entry.pack.path, self.path)) break entry;
        } else return null;
        if (entry.inode != self.key.inode or !is(entry.pack.name, self.key.name)) return null;
        const row = model.Row{ .entry = entry, .key = self.path };
        const job = try jobs.Job.prepare(manager.io, manager.gpa, manager.base, manager.exe, self.owner, owner_name, .headline, &.{&row});
        defer if (manager.job != job) job.destroy();
        const sensor = try explorer.confirmHeadline(a, job, wine_prefix, consent) orelse return null;
        if (!consent.active() or manager.job != null) return null;
        try row.verify(manager.io, a);
        const events = try headline.begin(a, sensor);
        job.action = .{ .headline = sensor };
        if (manager.trace.journal) |journal| job.trace = journal.begin();
        try job.start();
        manager.job = job;
        manager.dirty = true;
        return .{ .kind = .headline, .events = events };
    }
};

fn launchPreferences(io: Io, a: Allocator, base: Bytes, root: Bytes, revision: Settings.DisplayRevision) struct { choices: personal.Personal, unavailable: bool } {
    var choices = personal.load(io, a, base, root, revision) catch |err| {
        std.log.warn("cannot read Ghost preferences: {t}", .{err});
        // Display defaults are safe, but the Ghost may remember private fields.
        return .{ .choices = .{}, .unavailable = true };
    };
    // Only the supervisor consults grants. Never send the list to a resident.
    choices.web_origins = null;
    return .{ .choices = choices, .unavailable = false };
}

test "user profile launch distinguishes missing preferences from unreadable authorization history" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const fresh = launchPreferences(io, a, base, "ghost", .{});
    try std.testing.expect(!fresh.unavailable and fresh.choices.user_info == null);
    try std.testing.expectEqual(.ssp, PermissionMode.resolve(.ssp, fresh.choices.permission_mode, fresh.unavailable));
    try tmp.dir.writeFile(io, .{ .sub_path = ".yassp-ghosts.json", .data = "[{\"root\":\"ghost\",\"choices\":" });
    const failed = launchPreferences(io, a, base, "ghost", .{});
    try std.testing.expect(failed.unavailable and failed.choices.user_info == null);
    try std.testing.expectEqual(.restricted, PermissionMode.resolve(.ssp, failed.choices.permission_mode, failed.unavailable));
}

// A descriptor can select the same filename after a binary replacement.
const BackendGeneration = struct {
    inode: Io.File.INode,
    size: u64,
    mtime: i96,

    fn capture(io: Io, path: Bytes) ?BackendGeneration {
        const stat = Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false }) catch return null;
        if (stat.kind != .file) return null;
        return .{ .inode = stat.inode, .size = stat.size, .mtime = stat.mtime.nanoseconds };
    }
};

const pad_key_count = 256;
const PadKeys = std.bit_set.Array(u64, pad_key_count);
const PadRoute = struct {
    assigned: PadKeys = .empty,
    peers: PadKeys = .empty,
    // Exactly one source owns a key at a time. A recipient only gets
    // releases for presses actually forwarded during its registration.
    sent: PadKeys = .empty,
    received: PadKeys = .empty,
};

const Instance = struct {
    arena: Arena,
    io: Io,
    g: ghost.Ghost,
    id: [32]u8,
    client: ipc.Client,
    ids: [2]i32,
    // Null locks publication for this resident (even for queued reports
    // predating a profile edit). Empty means a public engine had no name.
    username: ?Bytes = null,
    profile_owner: ?user.Owner = null,
    permission_mode: PermissionMode = .ssp,
    metadata: ?*const property_metadata.Metadata = null,
    replacement: ?t.Pack = null,
    caller: ?model.Id = null,
    temporary: bool = false,
    installed: ?vanish.Bound = null,
    ticket: ?vanish.Ticket = null,
    names: ?Arena = null,
    cache_enabled: bool = false,
    backend_generation: ?BackendGeneration = null,
    replacement_key: ?t.RecentKey = null,
    recent: ?RecentRequest = null,
    encoding_changed: bool = false,
    playback: media.History,
    status_cursor: statusfeed.Cursor = .{},
    bin_history: recycle.History = .{},
    dialog_dir: ?Bytes,
    windows_seen: [t.max_scopes]screen.Window = undefined,
    windows_count: usize = 0,
    geometry_pending: bool = false,
    pad: PadRoute = .{},
    address_bar: ?relay.AddressBar = null,
    prompt: union(enum) { none, active: usize, dismissed: u64 } = .none,
    asset_queue: asset_request.Queue,
    desktop_after: u64,
    tray: ?Tray,
    wine_prefix: ?Bytes,
    pins: personal.Pins,
    display_epoch: Settings.DisplayRevision,
    closing: bool = false,
    disconnected: bool = false,
    ai_graph: GraphWindow = .{},
    terms_pending: bool = false,
    inspector: ?InspectorWindow = null,

    fn closeInspector(self: *Instance) void {
        if (self.inspector) |*window| window.deinit();
        self.inspector = null;
    }

    pub fn inspect(self: *Instance, a: Allocator, cmd: @import("settings/inspector.zig").Command) !Bytes {
        if (self.closing or self.disconnected) return error.GhostStopped;
        const msg = relay.Notice{ .kind = .inspect_engine, .inspector = cmd };
        return self.call(a, .signal, try relay.encode(a, msg));
    }

    fn matchesLaunch(self: *const Instance, g: *const ghost.Ghost, owner: ?user.Owner, backend: ?BackendGeneration) bool {
        // The launch owner pins both the installation directory and the
        // original descriptor, independently of mutable display names.
        if (owner == null or !std.meta.eql(self.profile_owner, owner)) return false;
        if (backend == null or !std.meta.eql(self.backend_generation, backend)) return false;
        if (!library.samePath(self.g.master, g.master) or self.g.transport != g.transport or !library.samePath(self.g.dll, g.dll)) return false;
        if (!is(self.g.load_charset, g.load_charset) or self.g.argv.len != g.argv.len) return false;
        for (self.g.argv, g.argv) |old, current| if (!is(old, current)) return false;
        return true;
    }

    fn matchesWebOwner(self: *const Instance, a: Allocator, owner: user.Owner) !bool {
        // Owner.current stats the directory but hashes the supplied descriptor.
        // Refresh that too: a replacement in place can keep the same inode.
        const current = try ghost.appearance(self.io, a, &self.g, null, "");
        return std.meta.eql(owner, try user.Owner.current(self.io, &current));
    }

    fn matchesRecent(self: *const Instance, key: t.RecentKey) bool {
        const bound = self.installed orelse return false;
        return bound.inode == key.inode and is(self.g.name, key.name) and library.samePath(self.g.descriptorDir(), key.ghost_dir) and
            std.meta.eql(self.g.package_uuid, key.package_uuid);
    }

    // A switch to another Ghost can still be cancelled or parked for later
    // restoration. A same-path reload and a final farewell cannot resume.
    fn canResume(self: *const Instance) bool {
        if (!self.closing) return true;
        const pack = self.replacement orelse return false;
        return !library.samePath(pack.path, self.g.root);
    }

    fn settingsFor(self: *const Instance, next: Settings, include_final: bool) ?Settings {
        if (self.disconnected) return null;
        if (self.canResume()) return next;
        // A final farewell or same-path reload must not gain new permissions
        // when a revocation or tracing change reaches the departing Ghost.
        if (!include_final) return null;
        var final = next;
        final.audio_cd = false;
        final.program_mode = .restricted;
        return final;
    }

    fn start(self: *Instance, gpa: Allocator, a: Allocator, exe: Bytes, config: *const relay.Config) !void {
        self.client = try ipc.Client.spawnGhost(self.io, gpa, &.{ exe, "__live", self.g.root });
        errdefer self.client.close(self.io);
        const public_name = try self.call(a, .configure, try relay.encode(a, config.*));
        self.username = if (config.personal.user_info != null or config.preferences_unavailable)
            null
        else if (public_name.len == 0)
            ""
        else
            try gpa.dupe(u8, try relay.decode(Bytes, a, public_name));
    }

    fn publicUsername(self: *const Instance) ?Bytes {
        const name = self.username orelse return null;
        return if (name.len == 0) null else name;
    }

    fn retireUsername(self: *Instance, gpa: Allocator) void {
        if (self.username) |name| gpa.free(name);
        self.username = null;
    }

    fn desktopReady(self: *const Instance, now: u64) bool {
        return !self.closing and !self.disconnected and now >= self.desktop_after;
    }

    fn closeTray(self: *Instance) void {
        if (self.tray) |*tray| tray.deinit();
        self.tray = null;
    }

    fn clearReplacement(self: *Instance, gpa: Allocator) void {
        if (self.replacement) |pack| gpa.free(pack.path);
        self.replacement = null;
        if (self.replacement_key) |key| {
            gpa.free(key.name);
            gpa.free(key.id);
        }
        self.replacement_key = null;
    }

    fn destroy(self: *Instance, gpa: Allocator) !void {
        defer gpa.destroy(self);
        defer self.arena.deinit();
        self.clearReplacement(gpa);
        self.asset_queue.deinit(gpa);
        self.ai_graph.close();
        self.closeInspector();
        self.closeTray();
        if (self.dialog_dir) |path| gpa.free(path);
        if (self.recent) |*pending| pending.memory.deinit();
        if (self.names) |*names| names.deinit();
        self.retireUsername(gpa);
        self.cancelVanish();
        try self.client.shutdown(self.io);
    }

    fn cancelVanish(self: *Instance) void {
        if (self.ticket) |*ticket| ticket.deinit();
        self.ticket = null;
    }

    fn call(self: *Instance, a: Allocator, kind: ipc.Kind, data: Bytes) !Bytes {
        return payload(&self.id, try self.client.call(self.io, a, kind, data));
    }

    fn payload(name: Bytes, frame: ipc.Frame) !Bytes {
        if (frame.kind == .failure) {
            if (is(frame.payload, "InvalidShioriResponse")) return error.InvalidShioriResponse;
            if (is(frame.payload, "PackageBusy")) return error.PackageBusy;
            if (is(frame.payload, "Timeout")) return error.Timeout;
            if (is(frame.payload, "ChildDisconnected")) return error.ChildDisconnected;
            if (is(frame.payload, "GhostStopped")) return error.GhostStopped;
            std.log.warn("{s}: {s}", .{ name, frame.payload });
            return error.ChildRequestFailed;
        }
        return frame.payload;
    }

    pub fn send(self: *Instance, a: Allocator, msg: relay.Notice) !void {
        _ = try self.call(a, .signal, try relay.encode(a, msg));
    }

    fn sendPad(self: *Instance, a: Allocator, key: ?u8, down: bool, encoded: *?Bytes) void {
        // Never relay the incoming notice: no event, text or other key data.
        if (encoded.* == null) encoded.* = relay.encode(a, .{
            .kind = @as(@FieldType(relay.Notice, "kind"), .pad_button),
            .pad_key = key,
            .pad_down = down,
        }) catch |err| {
            std.log.warn("gamepad notice: {t}", .{err});
            return;
        };
        _ = self.call(a, .signal, encoded.*.?) catch return;
        if (key) |vk| self.pad.received.setValue(vk, down) else self.pad.received = .empty;
    }

    fn peerRequest(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
        const self: *Instance = @ptrCast(@alignCast(ctx));
        return self.call(a, .signal, raw);
    }

    fn manage(self: *Instance, a: Allocator, cmd: management.Command) !Bytes {
        if (self.closing or self.disconnected) return error.GhostStopped;
        const msg = relay.Notice{ .kind = .explorer, .explorer = cmd };
        return self.call(a, .signal, try relay.encode(a, msg));
    }

    fn deliverHeadline(self: *Instance, a: Allocator, sensor: headline.Sensor, speech: management.Command, result: headline.Result) !void {
        // Only a completed resident dispatch can retire unread content.
        _ = try self.manage(a, speech);
        try headline.delivered(self.io, a, sensor, result);
    }

    fn request(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
        return incoming(ctx, a, raw, false, false);
    }

    fn incoming(ctx: *anyopaque, a: Allocator, raw: Bytes, notranslate: bool, local: bool) !Bytes {
        const self: *Instance = @ptrCast(@alignCast(ctx));
        const kind: ipc.Kind = if (local)
            (if (notranslate) .local_request_untranslated else .local_request)
        else if (notranslate) .request_untranslated else .request;
        return self.call(a, kind, raw);
    }

    fn play(ctx: *anyopaque, a: Allocator, message: relay.ExternalScript, notranslate: bool, notify: bool, local: bool) !void {
        const self: *Instance = @ptrCast(@alignCast(ctx));
        const kind: ipc.Kind = if (local)
            (if (notify) .local_value_notify else if (notranslate) .local_script_untranslated else .local_script)
        else if (notify) .value_notify else if (notranslate) .script_untranslated else .script;
        _ = try self.call(a, kind, if (notify) message.text else try relay.encode(a, message));
    }

    fn target(self: *Instance) router.Target {
        return .{
            .context = self,
            .name = self.g.name,
            .sakura = self.g.sakura,
            .kero = self.g.kero,
            .charset = self.g.charset,
            .id = self.id,
            .root = self.g.root,
            .permission_mode = self.permission_mode,
            .request = request,
            .live_request = incoming,
            .script = play,
        };
    }
};

test "resident calls: a stopped worker awaiting its final poll is notfound, not a server error" {
    const Stopped = struct {
        fn submit(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const bridge: *relay.Bridge = @ptrCast(@alignCast(ctx));
            const msg = try relay.decode(relay.Notice, a, raw);
            return bridge.submit(a, .{ .signal = &msg }) catch |err|
                Instance.payload("Closed", .{ .kind = .failure, .payload = @errorName(err) });
        }
    };
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    var slots: [1]relay.Job = undefined;
    var bridge: relay.Bridge = .{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&slots) };
    defer bridge.deinit();
    bridge.finish();
    const result = try peer_calls.route(pool.allocator(), &.{
        .{ .name = "Closed", .sakura = "C", .id = "id", .context = &bridge, .submit = Stopped.submit },
    }, .{ .kind = .other_call, .target = "C", .event = .{ .id = "OnLast" } });
    try std.testing.expectEqualDeep(@as([]const ?Bytes, &.{ "notfound", "C", "OnLast" }), result.?.event.?.refs);
}

test "Ghost lifecycle activation of a retiring resident declines only waiting requests" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const attempts = [_]relay.Notice{
        .{ .kind = .call_ghost, .trigger = .manual, .target = "/b" },
        .{ .kind = .call_ghost, .trigger = .automatic, .target = "B" },
        .{ .kind = .switch_ghost, .trigger = .script, .target = "B" },
    };
    {
        const replies = try tmp.dir.createFile(io, "replies", .{});
        defer replies.close(io);
        try ipc.send(io, replies, .failure, "GhostStopped");
        for (0..2) |_| {
            try ipc.send(io, replies, .failure, "GhostStopped");
            try ipc.send(io, replies, .response, "");
        }
    }
    const replies = try tmp.dir.openFile(io, "replies", .{});
    defer replies.close(io);
    const caller = try tmp.dir.createFile(io, "caller", .{});
    defer caller.close(io);
    const target = try tmp.dir.createFile(io, "target", .{});
    defer target.close(io);
    var residents: [2]Instance = undefined;
    var app: App = undefined;
    app.count = 2;
    app.quitting = false;
    app.manager.job = null;
    app.inventory.ghosts = &.{.{ .name = "B", .path = "/b" }};
    for (&residents, [_]Io.File{ caller, target }, [_]Bytes{ "/a", "/b" }, 0..) |*inst, input, path, i| {
        inst.io = io;
        inst.id = @splat(@intCast(i));
        inst.g.root = path;
        inst.closing = false;
        inst.disconnected = false;
        inst.client = .{ .child = undefined, .allocator = a, .ready = "", .ghost = true };
        inst.client.child.id = null;
        inst.client.child.stdin = input;
        inst.client.child.stdout = replies;
        app.instances[i] = inst;
    }
    var net: Network = undefined;
    for (attempts) |request| try std.testing.expect(!try app.message(&net, a, 0, request));
    try std.testing.expect(app.count == 2 and !app.quitting and !residents[0].closing);
    const signals = [_]@FieldType(relay.Notice, "kind"){ .peer_declined, .activate };
    for ([_]Bytes{ "caller", "target" }, [_]usize{ 2, 3 }, signals) |file, count, signal| {
        const inbox = try tmp.dir.openFile(io, file, .{});
        defer inbox.close(io);
        for (0..count) |_| {
            const frame = try ipc.receive(io, a, inbox) orelse return error.MissingPeerSignal;
            const notice = try relay.decode(relay.Notice, a, frame.payload);
            try std.testing.expectEqual(signal, notice.kind);
        }
        try std.testing.expect(try ipc.receive(io, a, inbox) == null);
    }
}

// Do not tear down SSTP until all active residents permit a user Quit All.
// A failed query must not become permission. Emergency and host exits never
// depend on a query; a single-Ghost Close was checked by its own session.
fn shutdownForExit(net: *Network, a: Allocator, msg: relay.Notice, residents: anytype) bool {
    if (msg.kind == .quit) {
        for (residents) |peer| {
            if (peer.closing or peer.disconnected) continue;
            const mode = peer.manage(a, .{ .kind = .query_dialogue_mode }) catch return false;
            if (is(mode, "passive")) return false;
        }
    }
    net.shutdown();
    return true;
}

test "dialogue mode protects a passive peer and the listener from ordinary Quit All but not emergency quit" {
    const Peer = struct {
        mode: @import("session/dialogue_mode.zig").Mode,
        closing: bool = false,
        disconnected: bool = false,

        fn manage(self: *@This(), _: Allocator, command: management.Command) !Bytes {
            if (command.kind != .query_dialogue_mode) return error.InvalidWorkerCommand;
            return self.mode.status();
        }
    };
    var peers = [_]Peer{ .{ .mode = .normal }, .{ .mode = .passive } };
    const a = std.testing.allocator;
    var net = Network.init(std.testing.io, a, null, false, .off, null);
    defer net.shutdown();
    const residents = [_]*Peer{ &peers[0], &peers[1] };
    try std.testing.expect(!shutdownForExit(&net, a, .{ .kind = .quit }, &residents));
    try std.testing.expect(!net.stop.load(.acquire));
    try std.testing.expect(shutdownForExit(&net, a, .{ .kind = .force_quit }, &residents));
    try std.testing.expect(net.stop.load(.acquire));

    peers[1].mode = .induction;
    var next = Network.init(std.testing.io, a, null, false, .off, null);
    defer next.shutdown();
    try std.testing.expect(shutdownForExit(&next, a, .{ .kind = .quit }, &residents));
    try std.testing.expect(next.stop.load(.acquire));
}

const ExplicitBalloon = struct {
    pack: t.Pack,
    owner: ?Bytes = null,

    fn resolve(io: Io, a: Allocator, base: Bytes, inventory: t.Inventory, selector: Bytes) !ExplicitBalloon {
        const pack = try library.resolve(io, a, null, inventory.balloons, selector);
        const shared: ExplicitBalloon = .{ .pack = pack };
        const root = library.balloonRoot(pack.path) orelse return shared;
        if (library.samePath(root, base) or App.remembered(inventory.balloons, pack.path) != null) return shared;

        // An unpacked Ghost may launch after its peers or never appear in
        // the catalog. Resolve its descriptor once, not on every launch.
        var scratch = Arena.init(std.heap.page_allocator);
        defer scratch.deinit();
        const owner = library.resolve(io, scratch.allocator(), base, inventory.ghosts, root) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.InvalidDescriptor => return shared,
            else => return err,
        };
        if (owner.ghost_dir.len == 0) return shared;
        return .{ .pack = pack, .owner = root };
    }
};

const App = struct {
    io: Io,
    gpa: Allocator,
    exe: Bytes,
    base: Bytes,
    opts: Options,
    guard: Guard,
    inbox: mail.Inbox,
    catalog: Arena,
    last_installed: @import("stage/appearance.zig").Installed = .{},
    inventory: t.Inventory,
    last_installed_ghost: Bytes = "",
    selected: ?ExplicitBalloon,
    env: *const std.process.Environ.Map,
    ghost_window: ?GhostOptions = null,
    ghost_usage: GraphWindow = .{},
    balloon_usage: GraphWindow = .{},
    saved: Settings,
    settings: Settings,
    unsaved: bool = false,
    lifetime: Allocator,
    settings_window: ?SettingsWindow = null,
    logs: RuntimeLog = .{},
    prompt_depth: usize = 0,
    settings_owner: ?model.Id = null,
    last_settings_page: settings_help.Selection = .{},
    readers: documents.Windows = .{},
    diagnostics_owner: ?model.Id = null,
    manager: explorer.Manager,
    pending_headline: ?sensing.Pending = null,
    pending_update: ?package_update.Pending = null,
    pending_upgrade: ?upgrade.Pending = null,
    upgrade_retry_at: u64 = 0,
    reserved_packages: []const Bytes = &.{},
    download: ?*Download = null,
    monitor: media.Monitor = .{},
    status_source: statusfeed.Source = .{},
    bin: recycle.Monitor = .{},
    pickers: dialogs.Queue = .{},
    pad_press_time: [pad_key_count]u64 = @splat(0),
    geometry_dirty: bool = false,
    relations: screen.Relations = .{},
    activity: history.Store = .{},
    activity_writable: bool = true,
    voice: @import("voice/desktop.zig") = .{},
    chat_request: ?model.Id = null,
    chat: ?chat.Window = null,
    // Monotonic across close/reopen. Only the live window and original
    // resident can complete its current send; no draft is stored here.
    chat_serial: u64 = 0,
    chat_pending: ?struct { id: model.Id, serial: u64, expires: u64 } = null,
    start_resident: *const fn (*Instance, Allocator, Allocator, Bytes, *const relay.Config) anyerror!void = Instance.start,
    wallpaper_after: u64 = 0,
    instances: [max_ghosts]*Instance = undefined,
    cached: ?*Instance = null,
    count: usize = 0,
    failed: bool = false,
    quitting: bool = false,

    fn peers(self: *App, a: Allocator, except: ?*Instance) ![]const Bytes {
        var others: std.ArrayList(Bytes) = .empty;
        for (self.instances[0..self.count]) |peer| {
            if (peer == except) continue;
            try others.append(a, try std.fmt.allocPrint(a, "{s}\x01{d}\x01{d}", .{ peer.g.sakura, peer.ids[0], peer.ids[1] }));
        }
        return others.items;
    }

    fn activeGhosts(self: *App, a: Allocator, except: ?*Instance) ![]const t.ActiveGhost {
        const profiles = try a.alloc(t.ActiveGhost, self.count - @as(usize, @intFromBool(except != null)));
        var index: usize = 0;
        for (self.instances[0..self.count]) |peer| {
            if (peer == except) continue;
            profiles[index] = .{
                .path = peer.g.root,
                .ghost_dir = peer.g.descriptorDir(),
                .name = peer.g.name,
                .sakura = peer.g.sakura,
                .kero = peer.g.kero,
                .username = peer.publicUsername(),
                .metadata = peer.metadata,
            };
            index += 1;
        }
        return profiles;
    }

    // A single opt-in slot keeps a switch back cheap, without making cached
    // Ghosts discoverable peers or holding package locks across an update.
    fn purgeCache(self: *App) void {
        if (self.cached) |old| old.destroy(self.gpa) catch |err| std.log.warn("cached Ghost teardown: {t}", .{err});
        self.cached = null;
    }

    fn openTray(self: *App, inst: *const Instance) ?Tray {
        return if (ui == void or self.opts.headless) null else Tray.open(self.io, self.gpa, &inst.g);
    }

    const Launch = struct {
        caller: ?model.Id = null,
        origin: ?t.GhostOrigin = null,
        vanished: ?t.Vanished = null,
        reload: bool = false,
        temporary: bool = false,
    };

    fn restore(self: *App, a: Allocator, cached: *Instance, options: Launch) !bool {
        // As at cold startup, the resident is not yet in the published roster.
        const notice: relay.Notice = .{
            .kind = .cache_restore,
            .origin = options.origin,
            .temporary = options.temporary,
            .inventory = &self.inventory,
            .activity = try self.activity.view().forGhost(a, cached.g.root),
            .manager_proxy = self.manager.proxyState(),
            .others = try self.peers(a, null),
            .active = try self.activeGhosts(a, null),
            .updates = self.manager.store.data.results,
        };
        self.cached = null;
        const started = relay.time(self.io);
        cached.send(a, notice) catch |err| {
            cached.destroy(self.gpa) catch |shutdown_err| std.log.warn("cached Ghost teardown: {t}", .{shutdown_err});
            // A dead parked engine is a cache miss, not a failed switch.
            // Fall through to normal checked startup for the requested pack.
            return switch (err) {
                error.ChildDisconnected, error.GhostStopped, error.Timeout => false,
                else => err,
            };
        };
        cached.closing = false;
        cached.tray = self.openTray(cached);
        cached.playback = .{};
        cached.caller = options.caller;
        cached.temporary = options.temporary;
        cached.prompt = .none;
        cached.windows_count = 0;
        cached.geometry_pending = self.count != 0;
        self.geometry_dirty = true;
        self.instances[self.count] = cached;
        self.count += 1;
        self.publishPadPeers(a);
        self.manager.dirty = true;
        // Resume elapsed time and MRU order without another launch or Balloon selection.
        const g = &cached.g;
        self.activity.boot(self.gpa, .{ .name = g.name, .sakura = g.sakura, .kero = g.kero, .path = g.root }, .{ .name = "", .path = "" }, true, started) catch |err| std.log.warn("usage: {t}", .{err});
        library.recordLaunch(self.io, a, self.base, g.root, cached.temporary) catch |err| std.log.warn("launch history: {t}", .{err});
        return true;
    }

    fn residentAt(self: *const App, path: Bytes) ?*Instance {
        for (self.instances[0..self.count]) |inst| if (library.samePath(inst.g.root, path)) return inst;
        return null;
    }

    fn sequential(self: *const App, current: Bytes) ?t.Pack {
        const manager = &self.manager;
        const prefs = manager.store.data;
        const layout = if (manager.view) |view| view.layoutState() orelse prefs.layout else prefs.layout;
        const order = model.GhostOrder.fromLayout(layout);
        if (!order.needsRows()) return order.next(self.inventory.ghosts, current, prefs);

        // Additional columns such as author and install date live only in
        // Explorer's descriptor inventory. Reuse an open page when current.
        var pool = Arena.init(self.gpa);
        defer pool.deinit();
        const rows = if (manager.view != null and manager.kind == .ghost and !manager.dirty)
            manager.rows
        else blk: {
            var active: [max_ghosts]model.Active = undefined;
            for (self.instances[0..self.count], 0..) |inst, i| active[i] = .{
                .id = inst.id,
                .name = inst.g.name,
                .root = inst.g.root,
                .state = .{ .shell = "", .balloon = "" },
                .replacement = if (inst.replacement) |pack| pack.path else "",
            };
            const context = model.Context{ .io = self.io, .base = self.base, .preferences = prefs, .active = active[0..self.count], .owner = null, .last = current };
            break :blk context.list(pool.allocator(), .ghost) catch |err| {
                std.log.warn("sequential Ghost order: {t}", .{err});
                return null;
            };
        };
        const target = order.next(rows, current, prefs) orelse return null;
        return remembered(self.inventory.ghosts, target.path);
    }

    fn destination(self: *const App, source: *const Instance, msg: relay.Notice) ?t.Pack {
        if (msg.temporary) {
            if (msg.kind != .call_ghost or msg.trigger != .manual or self.opts.headless) return null;
            const pack = remembered(self.inventory.ghosts, msg.target) orelse return null;
            return if (self.residentAt(pack.path) == null) pack else null;
        }
        if (msg.kind == .reload) return .{ .path = source.g.root, .name = source.g.name };
        if (msg.trigger == .manual) return remembered(self.inventory.ghosts, msg.target);
        if (is(msg.target, "lastinstalled")) return remembered(self.inventory.ghosts, self.last_installed_ghost);
        if (is(msg.target, "sequential") and msg.kind == .switch_ghost) return self.sequential(source.g.root);
        if (is(msg.target, "random")) {
            // Reservoir sampling without copying the catalog or selecting a
            // resident which cannot be called a second time.
            var seed: u64 = undefined;
            self.io.random(std.mem.asBytes(&seed));
            var prng = std.Random.DefaultPrng.init(seed);
            var chosen: ?t.Pack = null;
            var count: usize = 0;
            for (self.inventory.ghosts) |pack| {
                if (self.residentAt(pack.path) != null or self.manager.reserved(pack.path)) continue;
                count += 1;
                if (prng.random().uintLessThan(usize, count) == 0) chosen = pack;
            }
            return chosen;
        }
        return library.match(self.inventory.ghosts, msg.target);
    }

    fn open(self: *App, pack: t.Pack, options: Launch) !void {
        const trace = self.logs.host.begin();
        trace.log(.info, .lifecycle, "ghost.open", "reload={} temporary={}", .{ options.reload, options.temporary });
        return self.launchGhost(pack, options, trace) catch |err| {
            trace.log(.err, .lifecycle, "ghost.failed", "{t}", .{err});
            return err;
        };
    }

    fn launchGhost(self: *App, pack: t.Pack, options: Launch, trace: @import("runtime_log.zig").Trace) !void {
        var scratch = Arena.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        if (self.residentAt(pack.path)) |live| return live.send(a, .{ .kind = .activate });
        if (self.manager.reserved(pack.path)) return error.PackageBusy;
        if (self.count == max_ghosts) return error.TooManyGhosts;
        // The catalog (or a path retained through a switch) can predate a
        // replacement. Resolve once, using the same checks for hits and misses.
        const parked = if (self.cached) |old| (if (library.samePath(pack.path, old.g.root)) old else null) else null;
        const prefs = launchPreferences(self.io, a, self.base, pack.path, self.settings.display_revision);
        var choices = prefs.choices;
        const policy = PermissionMode.resolve(self.settings.permission_mode, choices.permission_mode, prefs.unavailable);
        var memory = Arena.init(self.gpa);
        defer memory.deinit();
        const g = ghost.loadConfigured(self.io, memory.allocator(), pack.path, choices.encoding) catch |err| {
            if (parked != null) self.purgeCache();
            return err;
        };
        if (pack.ghost_dir.len != 0 and !library.samePath(pack.ghost_dir, g.descriptorDir())) return error.StaleSelection;
        const owner = user.Owner.current(self.io, &g) catch null;
        const cache_enabled = ghost.cacheEnabled(&g);
        const backend = if (cache_enabled) BackendGeneration.capture(self.io, g.dll) else null;
        if (parked) |cached| {
            if (options.vanished == null and cached.permission_mode == policy and cached.matchesLaunch(&g, owner, backend)) {
                if (try self.restore(a, cached, options)) return;
            } else self.purgeCache();
        }
        const inst = try self.gpa.create(Instance);
        errdefer self.gpa.destroy(inst);
        inst.arena = .init(self.gpa);
        std.mem.swap(Arena, &memory, &inst.arena);
        errdefer inst.arena.deinit();
        inst.io = self.io;
        inst.g = g;
        inst.permission_mode = policy;
        inst.metadata = try library.ghostMetadata(self.io, inst.arena.allocator(), a, self.inventory.ghosts, pack, &g);
        inst.id = @import("sstp/direct.zig").instanceId(self.io);
        inst.ids = .{ std.math.cast(i32, g.default_surface) orelse return error.InvalidSurfaceId, if (g.partner_surface) |id| std.math.cast(i32, id) orelse -1 else -1 };
        inst.playback = .{};
        inst.status_cursor = .{};
        inst.dialog_dir = null;
        inst.windows_count = 0;
        inst.geometry_pending = self.count != 0;
        inst.pad = .{};
        inst.address_bar = null;
        inst.prompt = .none;
        inst.asset_queue = .{};
        inst.desktop_after = 0;
        inst.replacement = null;
        inst.caller = options.caller;
        inst.temporary = options.temporary;
        inst.ticket = null;
        inst.installed = if (self.opts.headless) null else vanish.Bound.capture(self.io, self.inventory.ghosts, g.root) catch null;
        inst.names = null;
        inst.cache_enabled = cache_enabled;
        inst.backend_generation = backend;
        inst.replacement_key = null;
        inst.recent = null;
        inst.encoding_changed = false;
        inst.closing = false;
        inst.disconnected = false;
        inst.ai_graph = .{};
        inst.terms_pending = false;
        inst.inspector = null;
        const shells = try library.list(self.io, a, g.root, .shell);
        inst.profile_owner = owner;
        if (choices.user_info) |*grant| {
            // Never put a previous occupant's profile in a resident's pipe.
            grant.info = if (owner) |current| grant.authorized(current) else null;
        }
        // Saved paths never go through resolve(): missing or moved choices
        // must not select a different item by name or open an external path.
        const shell = remembered(shells, choices.shell) orelse remembered(shells, g.shell) orelse t.Pack{ .name = g.shell_name, .path = g.shell, .folder = std.fs.path.basename(g.shell) };
        const first = try library.first(self.io, a, self.base, g.root);
        const halted = library.lastHalt(self.io, a, self.base) catch |err| blk: {
            std.log.warn("Ghost halt history: {t}", .{err});
            break :blk null;
        };
        var scoped = self.inventory;
        try library.scopeBalloons(self.io, a, self.base, g.root, &scoped);
        var balloon = try self.launchBalloon(a, g.root, scoped.balloons, choices.balloon, g.preferred_balloon);
        const owner_pack = t.Pack{ .name = g.name, .path = g.root, .metadata = &.{ .package_uuid = g.package_uuid } };
        if (!advice.matches(balloon, owner_pack)) {
            const accepted = blk: {
                const details = advice.description(a, balloon, owner_pack, self.inventory.ghosts) catch |err| switch (err) {
                    error.InvalidDescriptor => break :blk false,
                    else => return err,
                };
                if (self.opts.headless or ui == void) {
                    std.log.warn("{s}\n{s}", .{ lang.text(.balloon_mismatch), details });
                    break :blk false;
                }
                break :blk ui.dialogs.confirmOnce("YASSP - Balloon", .balloon_mismatch, details) catch false;
            };
            if (!accepted) balloon = advice.compatible(scoped.balloons, owner_pack, self.reserved_packages);
        }
        if (self.manager.reserved(balloon.path)) return error.PackageBusy;
        inst.pins = choices.pinned;
        inst.display_epoch = .{};
        inst.wine_prefix = null;
        const wine_shiori = builtin.os.tag == .linux and g.transport == .dll and try @import("wrapper.zig").needsWine(self.io, g.dll);
        if (wine_shiori) {
            const prefix = @import("wine.zig").select(self.io, a, .{ .ghost = .{
                .base = self.base,
                .root = g.root,
                .name = g.name,
            } }, self.env, !self.opts.headless) catch |err| {
                if (!self.opts.headless and err == error.StoredWinePrefixMissing) alert(lang.text(.wine_missing));
                return err;
            };
            inst.wine_prefix = try inst.arena.allocator().dupe(u8, prefix);
            if (self.opts.trace) std.debug.print("Wine prefix: {s}\n", .{prefix});
        } else if (builtin.os.tag == .linux) {
            if (try @import("wine.zig").deferred(self.io, a, .{ .base = self.base, .root = g.root }, self.env)) |prefix|
                inst.wine_prefix = try inst.arena.allocator().dupe(u8, prefix);
        }
        var config = relay.Config{ .activity = try self.activity.view().forGhost(a, g.root), .base = self.base, .last_installed = self.last_installed, .settings = self.settings, .personal = choices, .deferred_languages = try lang.deferredLanguages(a), .language_snapshot = try lang.snapshot(a, self.settings.language), .reserved_packages = self.reserved_packages, .wine_prefix = inst.wine_prefix, .wine_shiori = wine_shiori, .headless = self.opts.headless, .trace = self.opts.trace, .identity = .{
            .root = g.root,
            .ghost_dir = g.descriptorDir(),
            .selfname2 = g.selfname2,
            .name = g.name,
            .sakura = g.sakura,
            .kero = g.kero,
            .id = &inst.id,
            .shell = shell,
            .balloon = balloon,
            .shells = shells,
            .first = first,
            .vanish_count = if (first and options.vanished == null) library.vanishCount(self.io, a, self.base, g.name) catch |err| blk: {
                std.log.warn("vanish history: {t}", .{err});
                break :blk 0;
            } else 0,
            .vanished = options.vanished,
            .legacy = g.legacy != null,
            .others = try self.peers(a, null),
            .active = try self.activeGhosts(a, null),
            .updates = self.manager.store.data.results,
            .metadata = inst.metadata,
            .origin = options.origin,
            .halted = halted,
            .reload = options.reload,
        } };
        config.temporary = options.temporary;
        config.logging = self.logs.options;
        config.preferences_unavailable = prefs.unavailable;
        const bin_now = relay.time(self.io);
        if (bin_now >= self.bin.next) _ = self.bin.refresh(self.io, bin_now);
        config.bin_snapshot = self.bin.current;
        inst.bin_history = .{ .previous = config.bin_snapshot };
        config.direct_enabled = !self.opts.headless and self.opts.direct != .off;
        config.manager_proxy = self.manager.proxyState();
        scoped.apply(&config.identity);
        self.status_source.opening(self.io, self.gpa, self.exe);
        const started = relay.time(self.io);
        try self.start_resident(inst, self.gpa, a, self.exe, &config);
        trace.log(.info, .lifecycle, "ghost.ready", "id={s} transport={s} elapsed_ms={d}", .{ &inst.id, @tagName(g.transport), relay.time(self.io) -| started });
        inst.tray = self.openTray(inst);
        self.instances[self.count] = inst;
        self.count += 1;
        self.publishPadPeers(a);
        self.geometry_dirty = true;
        self.manager.dirty = true;
        if (halted != null) library.recordHalt(self.io, self.base, null) catch |err| std.log.warn("Ghost halt history: {t}", .{err});
        library.recordLaunch(self.io, a, self.base, g.root, inst.temporary) catch |err| std.log.warn("launch history: {t}", .{err});
        self.activity.boot(self.gpa, .{ .name = g.name, .sakura = g.sakura, .kero = g.kero, .path = g.root }, balloon, options.reload, started) catch |err| std.log.warn("usage: {t}", .{err});
        // A cancelled launch, failed worker or merely requested download must
        // not consume the next successful boot's version transition.
        if (!is(choices.baseware_version, upgrade.current))
            personal.recordBaseware(self.io, a, self.base, g.root, upgrade.current) catch |err| std.log.warn("baseware history: {t}", .{err});
    }

    fn explicitBalloon(self: *const App, root: Bytes) ?t.Pack {
        const selected = self.selected orelse return null;
        if (selected.owner) |owner| if (!library.samePath(root, owner)) return null;
        return selected.pack;
    }

    fn launchBalloon(self: *const App, a: Allocator, root: Bytes, balloons: []const t.Pack, saved: Bytes, declared: ?Bytes) !t.Pack {
        // --balloon was validated at startup. A later removal should fall
        // through to the saved or recommended pack, not strand a switch.
        if (self.explicitBalloon(root)) |explicit| {
            if (library.reloadBalloon(self.io, a, root, balloons, explicit.path)) |pack| return pack else |err| switch (err) {
                error.FileNotFound, error.NotDir => {},
                else => return err,
            }
        }
        if (remembered(balloons, saved)) |pack| return pack;
        if (declared) |name| {
            if (library.match(balloons, name)) |pack| return pack;
        } else if (nar.preferredBalloon(self.io, a, root) catch null) |folder| {
            // install.txt names a shared destination, not a private source.
            if (library.match(self.inventory.balloons, folder)) |pack| return pack;
        }
        if (balloons.len > self.inventory.balloons.len) return balloons[0];
        return remembered(balloons, self.manager.store.data.balloon) orelse
            if (balloons.len > 0) balloons[0] else t.Pack{ .name = "YASSP", .path = "" };
    }

    fn remembered(packs: []const t.Pack, path: Bytes) ?t.Pack {
        if (path.len == 0) return null;
        for (packs) |pack| if (library.samePath(pack.path, path)) return pack;
        return null;
    }

    fn recentGhost(self: *App, a: Allocator, path: Bytes, key: t.RecentKey) !?t.Pack {
        const pack = remembered(try library.list(self.io, a, self.base, .ghost), path) orelse return null;
        if (!key.matches(self.io, pack)) return null;
        if (self.residentAt(path)) |live| if (!live.matchesRecent(key)) return null;
        if (self.cached) |cached| {
            if (library.samePath(cached.g.root, path) and !cached.matchesRecent(key)) self.purgeCache();
        }
        return pack;
    }

    fn remove(self: *App, i: usize) void {
        self.removeChecked(i) catch |err| std.log.warn("resident teardown: {t}", .{err});
    }

    fn removeChecked(self: *App, i: usize) !void {
        const inst = self.instances[i];
        if (self.manager.job) |job| {
            if (job.action == .dump and job.owner != null and is(&job.owner.?, &inst.id)) job.stop.store(true, .release);
        }
        self.detach(i);
        try inst.destroy(self.gpa);
    }

    fn detach(self: *App, i: usize) void {
        const inst = self.instances[i];
        self.windowsChanged(inst);
        self.manager.dirty = true;
        self.pickers.forget(inst.id);
        self.activity.stop(inst.g.root, relay.time(self.io));
        self.count -= 1;
        for (i..self.count) |j| self.instances[j] = self.instances[j + 1];
        // Also cover a worker that disappeared without a close request.
        if (!inst.closing and !inst.disconnected) {
            var scratch = Arena.init(self.gpa);
            defer scratch.deinit();
            self.retirePad(scratch.allocator(), inst);
        }
        inst.pad.received = .empty;
    }

    fn publishPadPeers(self: *App, a: Allocator) void {
        if (self.quitting) return;
        var all: PadKeys = .empty;
        var shared: PadKeys = .empty;
        for (self.instances[0..self.count]) |inst| {
            if (inst.closing or inst.disconnected) continue;
            shared.setUnion(all.intersectWith(inst.pad.assigned));
            all.setUnion(inst.pad.assigned);
        }
        for (self.instances[0..self.count]) |inst| {
            if (inst.closing or inst.disconnected) continue;
            const mask = all.differenceWith(inst.pad.assigned).unionWith(shared);
            if (mask.eql(inst.pad.peers)) continue;
            inst.pad.sent.setIntersection(mask);
            inst.send(a, .{ .kind = .pad_interest, .pad_mask = mask.masks }) catch continue;
            inst.pad.peers = mask;
        }
    }

    fn padButton(self: *App, a: Allocator, source: *Instance, key: ?u8, down: bool, time: ?u64) void {
        if (key) |vk| {
            if (source.pad.sent.isSet(vk) == down) return;
            if (down) {
                if (!source.pad.peers.isSet(vk)) return;
                // Each pipe is FIFO, but an older tap can arrive after another
                // window's press. Keep its watermark even after release.
                if (time) |stamp| {
                    if (stamp < self.pad_press_time[vk]) return;
                    self.pad_press_time[vk] = stamp;
                }
                source.pad.received.unset(vk);
            }
            source.pad.sent.setValue(vk, down);
        } else if (source.pad.sent.eql(.empty)) return;

        var encoded: ?Bytes = null;
        for (self.instances[0..self.count]) |peer| {
            if (peer == source or peer.closing or peer.disconnected) continue;
            if (key) |vk| {
                // A new focus owner's press can overtake the old owner's
                // release because the two pipes are polled independently.
                if (down) peer.pad.sent.unset(vk);
                if (!peer.pad.assigned.isSet(vk) or (!down and !peer.pad.received.isSet(vk))) continue;
            } else {
                if (peer.pad.received.eql(.empty)) continue;
                // Cancel opposing directions together, but never reset keys
                // already owned by a different window.
                if (!peer.pad.received.subsetOf(source.pad.sent)) {
                    var keys = peer.pad.received.intersectWith(source.pad.sent);
                    while (keys.toggleFirstSet()) |vk| {
                        var single: ?Bytes = null;
                        peer.sendPad(a, @intCast(vk), false, &single);
                    }
                    continue;
                }
            }
            peer.sendPad(a, key, down, &encoded);
        }
        if (key == null) source.pad.sent = .empty;
    }

    fn retirePad(self: *App, a: Allocator, inst: *Instance) void {
        if (self.quitting) return;
        self.padButton(a, inst, null, false, null);
        if (!inst.pad.assigned.eql(.empty)) self.publishPadPeers(a);
    }

    fn beginClosing(self: *App, a: Allocator, inst: *Instance) void {
        inst.closing = true;
        self.retirePad(a, inst);
    }

    // A move may leave both relation sets unchanged. Only other residents
    // need the new reference coordinates unless the relations also changed.
    fn windowsChanged(self: *App, source: *Instance) void {
        self.geometry_dirty = true;
        for (self.instances[0..self.count]) |peer| {
            if (peer != source) peer.geometry_pending = true;
        }
    }

    // At most one comparison per controller round. New residents need the
    // current state even if no previously visible pair changed.
    fn publishGeometry(self: *App, a: Allocator) !void {
        if (!self.geometry_dirty or self.quitting) return;
        self.geometry_dirty = false;
        var groups: [max_ghosts]screen.Group = undefined;
        var count: usize = 0;
        for (self.instances[0..self.count]) |peer| {
            if (peer.disconnected or peer.windows_count == 0) continue;
            groups[count] = .{ .id = &peer.id, .name = peer.g.sakura, .windows = peer.windows_seen[0..peer.windows_count] };
            count += 1;
        }
        const next = try screen.collect(a, groups[0..count]);
        const changed = !self.relations.eql(next);
        if (changed) {
            const owned = try next.copy(self.gpa);
            self.relations.deinit(self.gpa);
            self.relations = owned;
        }
        var encoded: ?Bytes = null;
        for (self.instances[0..self.count]) |peer| {
            if (peer.closing or peer.disconnected or (!changed and !peer.geometry_pending)) continue;
            if (encoded == null) encoded = try relay.encode(a, relay.Notice{ .kind = .geometry, .relations = next, .window_groups = groups[0..count] });
            _ = peer.call(a, .signal, encoded.?) catch |err| {
                std.log.warn("{s}: screen notifications: {t}", .{ peer.g.name, err });
                continue;
            };
            peer.geometry_pending = false;
        }
    }

    // Share the encoded history except with owners of private Balloons.
    fn flushActivity(self: *App, a: Allocator) void {
        if (!self.activity.dirty and !self.activity.resync) return;
        if (self.activity_writable and self.activity.dirty) self.activity.save(self.io, a, self.base) catch |err| std.log.warn("saving usage: {t}", .{err});
        self.activity.dirty = false;
        self.activity.resync = false;
        if (self.quitting or self.count == 0) return;
        const activity = self.activity.view();
        const public = activity.forGhost(a, "") catch |err| {
            std.log.warn("sharing usage: {t}", .{err});
            return;
        };
        var shared: ?Bytes = null;
        for (self.instances[0..self.count]) |inst| {
            if (inst.closing or inst.disconnected) continue;
            if (public.balloon.len != activity.balloon.len and activity.hasPrivateBalloon(inst.g.root)) {
                const scoped = activity.forGhost(a, inst.g.root) catch |err| {
                    std.log.warn("sharing usage: {t}", .{err});
                    continue;
                };
                inst.send(a, .{ .kind = .activity, .activity = scoped }) catch |err| std.log.warn("sharing usage: {t}", .{err});
                continue;
            }
            if (shared == null) shared = relay.encode(a, relay.Notice{ .kind = .activity, .activity = public }) catch |err| {
                std.log.warn("sharing usage: {t}", .{err});
                return;
            };
            _ = inst.call(a, .signal, shared.?) catch |err| {
                std.log.warn("sharing usage: {t}", .{err});
                continue;
            };
        }
    }

    fn sendPeers(self: *App, a: Allocator) !void {
        for (self.instances[0..self.count]) |peer| try self.sendRoster(a, peer);
    }

    fn sendRoster(self: *App, a: Allocator, peer: *Instance) !void {
        const others = try self.peers(a, peer);
        peer.send(a, .{ .kind = .peers, .others = others, .active = try self.activeGhosts(a, peer) }) catch |err| std.log.warn("{s}: {t}", .{ peer.g.name, err });
    }

    fn deliver(self: *App, a: Allocator, source: *Instance, msg: relay.Notice) !void {
        if (msg.depth > 64) return;
        const event = msg.event orelse return;
        if (event.confidential or msg.picked != null) return;
        if (msg.kind == .other_call) {
            var recipients: [max_ghosts]peer_calls.Peer = undefined;
            var count: usize = 0;
            for (self.instances[0..self.count]) |peer| {
                if (peer == source or peer.closing or peer.disconnected) continue;
                recipients[count] = .{ .context = peer, .name = peer.g.name, .sakura = peer.g.sakura, .id = &peer.id, .submit = Instance.peerRequest };
                count += 1;
            }
            if (try peer_calls.route(a, recipients[0..count], msg)) |failure| {
                if (!source.closing and !source.disconnected) try source.send(a, failure);
            }
            return;
        }
        // Talk, surface and automatic communication are not explicit calls.
        // In particular, a missed communication has no *OtherFailure event.
        const broadcast = msg.kind != .event or is(msg.target, "__SYSTEM_ALL_GHOST__");
        const raw = try relay.encode(a, msg);
        for (self.instances[0..self.count]) |peer| {
            if (peer.closing or peer.disconnected or (broadcast and peer == source)) continue;
            if (!broadcast) {
                var targets = std.mem.splitScalar(u8, msg.target, 1);
                while (targets.next()) |name| {
                    if (is(name, peer.g.sakura) or is(name, peer.g.name) or is(name, &peer.id)) break;
                } else continue;
            }
            _ = peer.call(a, .signal, raw) catch continue;
        }
    }

    fn finishAll(self: *App, a: Allocator, scope: u32, menu_scope: ?u32, reason: enum { quit, upgrade }) void {
        // A picker can be servicing this request inside its modal loop.
        // The outer loop owns the parent and destroys it after the picker returns.
        self.quitting = true;
        for (self.instances[0..self.count]) |peer| {
            const switching = peer.replacement != null;
            peer.clearReplacement(self.gpa);
            if ((peer.closing and !switching) or peer.disconnected) continue;
            peer.closing = true;
            peer.send(a, .{ .kind = if (reason == .upgrade) .baseware_updating else .quit, .scope = scope, .menu_scope = menu_scope }) catch {};
        }
    }

    fn publish(self: *App, net: *Network, except: ?*Instance) !void {
        var targets: [max_ghosts]router.Target = undefined;
        var count: usize = 0;
        for (self.instances[0..self.count]) |inst| {
            if (inst == except) continue;
            targets[count] = inst.target();
            count += 1;
            // Undirected SSTP uses slot zero. Preserve relative order for the
            // rest, and publish the identical order for DirectSSTP and FMO.
            if (count > 1 and library.samePath(inst.g.root, self.manager.store.data.priority))
                std.mem.rotate(router.Target, targets[0..count], count - 1);
        }
        try net.publish(targets[0..count]);
    }

    fn sameMetadata(left: ?*const property_metadata.Metadata, right: ?*const property_metadata.Metadata) bool {
        if (left) |data| return data.same((right orelse return false).*);
        return right == null;
    }

    fn sameGhosts(old: []const t.Pack, new: []const t.Pack) bool {
        if (old.len != new.len) return false;
        for (old, new) |left, right| {
            inline for (.{ "path", "folder", "ghost_dir", "name", "sakura", "kero" }) |field| {
                if (!is(@field(left, field), @field(right, field))) return false;
            }
            if (!sameMetadata(left.metadata, right.metadata)) return false;
        }
        return true;
    }

    fn readCatalog(self: *App, selection: @import("stage/reload.zig").Selection) !bool {
        var ghosts_changed = false;
        var fresh = Arena.init(self.gpa);
        defer fresh.deinit();
        if (selection.ghost or selection.balloon or selection.headline or selection.plugin) {
            const inventory = try library.reloadInventory(self.io, fresh.allocator(), self.base, selection, self.inventory);
            ghosts_changed = selection.ghost and !sameGhosts(self.inventory.ghosts, inventory.ghosts);
            self.last_installed = try self.last_installed.updated(fresh.allocator(), .{ .items = &.{} });
            self.last_installed_ghost = if (remembered(inventory.ghosts, self.last_installed_ghost)) |pack| pack.path else "";
            std.mem.swap(Arena, &fresh, &self.catalog);
            self.inventory = inventory;
        }
        self.manager.dirty = true;
        return ghosts_changed;
    }

    fn refresh(self: *App, a: Allocator, result: n.Result) !void {
        var fresh = Arena.init(self.gpa);
        errdefer fresh.deinit();
        // Explorer moves rekey existing results without changing their count.
        // Publish paths and outcomes together before any catalog notifications.
        const inventory = try library.inventory(self.io, fresh.allocator(), self.base);
        const frame = if (self.count == 0) "" else try relay.encode(a, relay.Notice{ .kind = .refresh, .result = result, .inventory = &inventory, .updates = self.manager.store.data.results });
        self.last_installed = try self.last_installed.updated(fresh.allocator(), result);
        var last = self.last_installed_ghost;
        for (result.items) |item| {
            if (item.kind == .ghost) last = item.path;
        }
        // Borrow the new catalog, never the install transaction or a path
        // from a previous session. A removed package invalidates the alias.
        self.last_installed_ghost = if (remembered(inventory.ghosts, last)) |pack| pack.path else "";
        self.catalog.deinit();
        self.catalog = fresh;
        self.inventory = inventory;
        self.manager.dirty = true;
        const schedules = &self.manager.schedules;
        if (schedules.show or schedules.owner != null) {
            const rescan = result.items.len == 0 or for (result.items) |item| {
                if (item.kind == .calendar_plugin or item.kind == .calendar_skin) break true;
            } else false;
            if (rescan) self.manager.showCalendar(schedules.owner, schedules.show) catch |err| std.log.warn("calendar: {t}", .{err});
            self.invalidateCalendar(a) catch |err| std.log.warn("calendar: {t}", .{err});
        }
        for (result.items) |item| if (item.kind == .language) {
            lang.rescan(self.io, self.lifetime, self.exe, self.base) catch |err| std.log.warn("language catalog: {t}", .{err});
            break;
        };
        self.sendRefresh(a, frame, null);
    }

    fn sendRefresh(self: *App, a: Allocator, frame: Bytes, except: ?*Instance) void {
        for (self.instances[0..self.count]) |inst| {
            if (inst == except or inst.closing or inst.disconnected) continue;
            _ = inst.call(a, .signal, frame) catch |err| {
                std.log.warn("refresh {s}: {t}", .{ inst.g.name, err });
                continue;
            };
        }
    }

    // A terms preview is not an installation. Send the event just before
    // publication, or before reporting an earlier rejection, never twice.
    const InstallStart = struct {
        receiver: *Instance,
        depth: u8,
        sent: bool = false,

        fn notify(context: *anyopaque, a: Allocator) void {
            const self: *InstallStart = @ptrCast(@alignCast(context));
            if (self.sent) return;
            self.sent = true;
            self.receiver.send(a, .{ .kind = .install_begin, .depth = self.depth }) catch |err| std.log.warn("OnInstallBegin: {t}", .{err});
        }
    };

    const Origin = struct {
        interactive: bool = false,
        request_depth: ?u8 = null,
        review: bool = false,
        homeurl: bool = false,
    };

    fn installDestination(self: *App, a: Allocator, receiver: *Instance, feedback: nar.Feedback, depth: u8) *Instance {
        if (feedback.recipient) |root| {
            for (self.instances[0..self.count]) |inst| if (is(root, inst.g.root)) {
                receiver.send(a, .{ .kind = .install_reroute, .item = feedback.item, .depth = depth }) catch {};
                return inst;
            };
        }
        return receiver;
    }

    fn installOne(self: *App, a: Allocator, source: ?*Instance, req: mail.Request, origin: Origin, feedback: *nar.Feedback) !n.Result {
        if (self.manager.job != null or self.reserved_packages.len != 0) return error.PackageBusy;
        const from_drop = origin.interactive;
        const depth = origin.request_depth orelse 0;
        self.purgeCache();
        // Startup Explorer can receive an archive before any SHIORI exists.
        const receiver = source orelse {
            const result = try nar.install(self.io, self.gpa, a, self.base, req.path, .{
                .preferred = req.preferred,
                .accepted = req.accepted,
                .confirm = if (from_drop) confirmTerms else null,
            }, feedback);
            try self.refresh(a, result);
            if (from_drop and !self.opts.headless) self.readers.installedBalloons(self.io, a, result);
            return result;
        };
        var running: [max_ghosts]Bytes = undefined;
        // Closing residents still protect their files, but cannot receive a handoff.
        var active: usize = 0;
        var end = self.count;
        for (self.instances[0..self.count]) |inst| {
            if (inst.closing or inst.disconnected) {
                end -= 1;
                running[end] = inst.g.root;
            } else {
                running[active] = inst.g.root;
                active += 1;
            }
        }
        var start = InstallStart{ .receiver = receiver, .depth = depth };
        // A modal terms prompt must not submit the modeless settings draft.
        const dialog = if (SettingsWindow != void and from_drop and !self.opts.headless) self.beginResidentPrompt(receiver) else null;
        defer if (dialog) |guard| guard.end();
        const result = nar.install(self.io, self.gpa, a, self.base, req.path, .{
            .begin = .{ .context = &start, .notify = InstallStart.notify },
            .running = running[0..self.count],
            .preferred = if (from_drop) receiver.g.root else req.preferred,
            .reroute = from_drop,
            .recipients = running[0..active],
            .accepted = req.accepted,
            .confirm = if (from_drop and !self.opts.headless) confirmTerms else null,
            .review = if (origin.review) reviewInstall else null,
            .homeurl = origin.homeurl,
        }, feedback) catch |err| {
            if (!from_drop and (err == error.TermsRequired or err == error.TermsChanged)) return err;
            InstallStart.notify(&start, a);
            self.installDestination(a, receiver, feedback.*, depth).send(a, .{
                .kind = .install_error,
                .depth = depth,
                .target = @errorName(err),
                .reason = nar.events.reason(err),
                .item = if (err == error.InstallRefused) feedback.item else null,
            }) catch {};
            return err;
        };
        // Publication has succeeded. A broken notification recipient cannot
        // turn it into a failed transaction or cause a second installation.
        self.refresh(a, result) catch |err| std.log.warn("installed; refresh: {t}", .{err});
        if (from_drop and !self.opts.headless) self.readers.installedBalloons(self.io, a, result);
        const recipient = self.installDestination(a, receiver, feedback.*, depth);
        recipient.send(a, .{ .kind = .install_success, .result = result, .depth = depth }) catch |err| std.log.warn("OnInstallComplete: {t}", .{err});
        return result;
    }

    fn dropped(self: *App, a: Allocator, source: ?*Instance, files: []const Bytes) !void {
        var batches: [max_ghosts]std.ArrayList(n.Installed) = @splat(.empty);
        var scratch = Arena.init(self.gpa);
        defer scratch.deinit();
        var success = true;
        for (files) |file| {
            defer _ = scratch.reset(.free_all);
            if (!std.fs.path.isAbsolute(file) or !nar.isArchive(file)) return error.InvalidArchivePath;
            var feedback: nar.Feedback = .{};
            const result = self.installOne(scratch.allocator(), source, .{ .path = file }, .{ .interactive = true }, &feedback) catch |err| {
                success = false;
                std.log.warn("install {s}: {t}", .{ file, err });
                if ((source == null or err == error.PackageBusy) and err != error.TermsDeclined)
                    alert(try std.fmt.allocPrint(a, "{s}: {s} ({t})", .{ lang.text(.install_failed), file, err }));
                continue;
            };
            if (source == null or !success) continue;
            const recipient = feedback.recipient orelse source.?.g.root;
            const index = for (self.instances[0..self.count], 0..) |inst, i| {
                if (is(inst.g.root, recipient)) break i;
            } else return error.GhostStopped;
            if (files.len == 1) return self.instances[index].send(a, .{ .kind = .install_all, .result = result });
            for (result.items) |item| {
                var copy = item;
                copy.name = try a.dupe(u8, item.name);
                copy.path = try a.dupe(u8, item.path);
                try batches[index].append(a, copy);
            }
        }
        if (success) for (batches[0..self.count], self.instances[0..self.count]) |all, inst| {
            if (all.items.len != 0) inst.send(a, .{ .kind = .install_all, .result = .{ .items = all.items } }) catch |err| std.log.warn("OnInstallCompleteAll: {t}", .{err});
        };
    }

    fn openEventLink(self: *App, a: Allocator, raw: Bytes) !void {
        const link = try requests.eventLink(a, raw);
        var target: ?*Instance = null;
        for (self.instances[0..self.count]) |inst| {
            if (inst.closing or inst.disconnected or !inst.g.acceptsEventLink(link.ghost)) continue;
            if (target != null) return error.AmbiguousTarget;
            target = inst;
        }
        const receiver = target orelse return error.GhostNotFound;
        try receiver.send(a, .{ .kind = .event, .event = .{
            .id = "OnXUkagakaLinkOpen",
            .refs = &.{link.info},
            .external = true,
            .confidential = true,
        } });
    }

    fn requestFailure(a: Allocator, inst: *Instance, depth: u8, err: anyerror) !void {
        try inst.send(a, .{ .kind = .install_error, .depth = depth, .target = @errorName(err), .reason = nar.events.reason(err) });
    }

    fn transferFailure(a: Allocator, inst: *Instance, depth: u8, scope: u32, request: requests.Request, err: anyerror) !void {
        if (try request.event(a, scope, .{ .failed = err })) |event|
            return inst.send(a, .{ .kind = .install_url, .depth = depth, .event = event });
        try requestFailure(a, inst, depth, err);
    }

    fn publishRequested(self: *App, a: Allocator, inst: *Instance, depth: u8, path: Bytes, kind: requests.Kind, review: bool) !void {
        var feedback: nar.Feedback = .{};
        const result = self.installOne(a, inst, .{ .path = path }, .{ .interactive = true, .request_depth = depth, .review = review, .homeurl = kind == .homeurl }, &feedback) catch |err| {
            // installOne reports every transaction failure. A reservation is
            // rejected earlier, without entering the installer.
            if (err == error.PackageBusy) try requestFailure(a, inst, depth, err);
            return;
        };
        const root = feedback.recipient orelse inst.g.root;
        for (self.instances[0..self.count]) |peer| if (is(root, peer.g.root))
            return peer.send(a, .{ .kind = .install_all, .result = result, .depth = depth });
    }

    fn requestInstall(self: *App, a: Allocator, inst: *Instance, msg: relay.Notice) !void {
        if (inst.closing or inst.disconnected or self.quitting or msg.depth > 64) return;
        const req = requests.parse(msg.others) catch |err| return requestFailure(a, inst, msg.depth, err);
        if (self.download != null or self.manager.job != null or self.reserved_packages.len != 0)
            return transferFailure(a, inst, msg.depth, msg.scope, req, error.PackageBusy);
        // Browser drops and the address bar are not a local script. Keep
        // their approval through the download, including final inspection.
        const decision = if (msg.trigger == .script) inst.permission_mode.decide(.install, .ghost) else .confirm;
        const approved = blk: {
            if (decision == .allow) break :blk true;
            if (decision == .deny or ui == void or self.opts.headless or !requests.displayable(inst.g.name)) break :blk false;
            const details = try a.print("{s}\n\n{s}: {s}", .{ inst.g.name, @tagName(req.kind), req.value });
            const guard = self.beginResidentPrompt(inst);
            defer guard.end();
            break :blk ui.dialogs.installQuestion(if (req.kind == .path) .install_inspect else .install_download, details) catch false;
        };
        if (!approved) return transferFailure(a, inst, msg.depth, msg.scope, req, error.Canceled);
        if (req.kind == .path) return self.publishRequested(a, inst, msg.depth, req.value, req.kind, decision == .confirm);
        if (try req.event(a, msg.scope, .starting)) |event|
            try inst.send(a, .{ .kind = .install_url, .depth = msg.depth, .event = event });
        self.download = Download.start(self.io, self.gpa, self.base, inst.id, msg.scope, msg.depth, req) catch |err|
            return transferFailure(a, inst, msg.depth, msg.scope, req, err);
        self.download.?.review = decision == .confirm;
    }

    fn reportDownload(a: Allocator, inst: *Instance, job: *Download) !bool {
        // Future.await retains the result, including failures, across polls.
        job.task.await(job.io) catch |err| {
            try transferFailure(a, inst, job.depth, job.scope, job.request, err);
            return false;
        };
        if (try job.request.event(a, job.scope, .{ .received = job.path })) |event|
            try inst.send(a, .{ .kind = .install_url, .depth = job.depth, .event = event });
        return true;
    }

    fn finishDownload(self: *App, a: Allocator) !void {
        const job = self.download orelse return;
        const owner = self.residentIndex(job.owner);
        if (owner != null and !self.quitting and !job.done.isSet()) return;
        self.download = null;
        defer if (self.download != job) job.destroy();
        if (self.quitting) return;
        const inst = self.instances[owner orelse return];
        const received = reportDownload(a, inst, job) catch |err| {
            // Messenger refused admission before dispatch. Keep the one
            // download slot and its private file, never retry publication.
            if (err != error.PackageBusy) return err;
            self.download = job;
            return;
        };
        if (received) try self.publishRequested(a, inst, job.depth, job.path, job.request.kind, job.review);
    }

    fn activated(self: *App, a: Allocator) !void {
        const req = try self.inbox.receive(self.io, a) orelse {
            if (!self.opts.headless and (self.guard.wantsExplorer() or self.count == 0)) {
                if (self.manager.view) |view| view.present() else try self.manager.request(a, null, "", self.count == 0);
                return;
            }
            for (self.instances[0..self.count]) |inst| if (!inst.closing and !inst.disconnected) {
                try inst.send(a, .{ .kind = .activate });
                break;
            };
            return;
        };
        if (requests.association(req.path)) {
            self.openEventLink(a, req.path) catch |err|
                return self.inbox.respond(self.io, a, .{ .ok = false, .text = @errorName(err) });
            return self.inbox.respond(self.io, a, .{ .ok = true, .text = "" });
        }
        var normalized = req;
        normalized.preferred = nar.owner(self.io, a, self.base, req.preferred) catch |err|
            return self.inbox.respond(self.io, a, .{ .ok = false, .text = @errorName(err) });
        var recipient: ?*Instance = if (self.count == 0) null else self.instances[0];
        if (normalized.preferred) |root| {
            for (self.instances[0..self.count]) |inst| if (library.samePath(root, inst.g.root)) {
                recipient = inst;
                break;
            };
        }
        var feedback: nar.Feedback = .{};
        const result = self.installOne(a, recipient, normalized, .{}, &feedback) catch |err| {
            // The submitting process owns its UI. Don't hold the mailbox
            // or the supervisor loop open while the user reads a document.
            if (err == error.TermsRequired)
                return self.inbox.respond(self.io, a, .{ .ok = false, .terms = true, .text = feedback.terms });
            return self.inbox.respond(self.io, a, .{ .ok = false, .text = @errorName(err) });
        };
        try self.inbox.respond(self.io, a, .{ .ok = true, .text = try nar.format(a, result) });
        if (req.show_readme and !self.opts.headless) self.readers.installedBalloons(self.io, a, result);
    }

    fn configureMedia(self: *App) void {
        self.monitor.configure(self.io, self.gpa, self.settings) catch |err| std.log.warn("media: {t}", .{err});
    }

    // All native settings UI is owned by the supervisor's main thread. A
    // Ghost requests the window, but cannot submit its own preference values.
    fn openSettings(self: *App, owner: ?model.Id, target: Bytes) !void {
        if (SettingsWindow == void or self.opts.headless or self.quitting) return;
        if (self.settings_window) |*window| {
            if (target.len != 0) try window.navigate(window.selection().request(target, self.settings.developer));
            window.raise();
        } else {
            self.settingsOpened(try SettingsWindow.open(self.settings, self.last_settings_page.request(target, self.settings.developer)));
        }
        self.settings_owner = owner;
    }

    fn settingsOpened(self: *App, window: SettingsWindow) void {
        self.settings_window = window;
        if (self.prompt_depth != 0) self.settings_window.?.suspendDialog();
    }

    // A resident can open Preferences in a modal pulse. Hold one suspension
    // across the entire stack, including windows created after the first push.
    fn beginPrompt(self: *App) void {
        self.prompt_depth += 1;
        if (self.prompt_depth == 1) {
            if (self.settings_window) |*window| window.suspendDialog();
        }
    }

    fn endPrompt(self: *App) void {
        self.prompt_depth -= 1;
        if (self.prompt_depth == 0) {
            if (self.settings_window) |*window| window.resumeDialog();
        }
    }

    fn openInspector(self: *App, a: Allocator, inst: *Instance, page: Bytes, scope: u32) !void {
        if (!self.settings.developer or self.opts.headless or self.quitting or inst.closing or inst.disconnected) return;
        if (is(page, "runtime_log")) return self.logs.open();
        if (inst.inspector == null) inst.inspector = try InspectorWindow.create(a, inst.g.name);
        errdefer inst.closeInspector();
        try inst.inspector.?.show(a, inst, page, scope);
    }

    fn publishLogging(self: *App, a: Allocator) void {
        const msg = relay.Notice{ .kind = .runtime_log, .logging = self.logs.options };
        for (self.instances[0..self.count]) |inst| {
            if (inst.disconnected) continue;
            inst.send(a, msg) catch |err| std.log.warn("runtime log policy: {t}", .{err});
        }
        // A parked interpreter is not polled. Revoke pending raw data there
        // too, before the same process can be restored under another menu.
        if (self.cached) |inst| inst.send(a, msg) catch self.purgeCache();
    }

    fn pumpInspectors(self: *App, a: Allocator) void {
        for (self.instances[0..self.count]) |inst| {
            const window = if (inst.inspector) |*w| w else continue;
            if (inst.closing or inst.disconnected) {
                inst.closeInspector();
            } else if (!window.poll(a, inst)) {
                inst.closeInspector();
                _ = inst.inspect(a, .{ .kind = .reset }) catch |err| std.log.warn("SHIORI: {t}", .{err});
            }
        }
    }

    // The modal pulse may remove, reorder or replace residents. Never retain
    // an Instance pointer across it or charge activity to a reused index.
    const ResidentPrompt = struct {
        app: *App,
        owner: ?model.Id,

        fn end(self: ResidentPrompt) void {
            self.endAt(relay.time(self.app.io));
        }

        fn endAt(self: ResidentPrompt, now: u64) void {
            self.app.endPrompt();
            const owner = self.owner orelse return;
            for (self.app.instances[0..self.app.count]) |inst| {
                if (!is(&inst.id, &owner)) continue;
                if (inst.prompt == .active) {
                    inst.prompt.active -= 1;
                    if (inst.prompt.active == 0) inst.prompt = .{ .dismissed = now };
                }
                break;
            }
        }
    };

    fn beginResidentPrompt(self: *App, resident: ?*Instance) ResidentPrompt {
        if (resident) |inst| {
            if (inst.prompt == .active) {
                inst.prompt.active += 1;
            } else {
                inst.prompt = .{ .active = 1 };
            }
        }
        self.beginPrompt();
        return .{ .app = self, .owner = if (resident) |inst| inst.id else null };
    }

    fn idleReply(self: *const App, inst: *const Instance, now: u64) relay.Notice {
        var allowed = inst.prompt != .active and inst.address_bar == null;
        for (self.pickers.waiting[0..self.pickers.len]) |entry| {
            if (is(&entry.owner, &inst.id)) allowed = false;
        }
        return .{
            .kind = .temporary_idle,
            .idle_allowed = allowed,
            .idle_last = self.count == 1,
            .idle_limit_ms = if (inst.prompt == .dismissed) now -| inst.prompt.dismissed else null,
        };
    }

    fn openGhostOptions(self: *App, a: Allocator, pack: ?t.Pack) !void {
        if (self.opts.headless or self.quitting) return;
        if (self.ghost_window) |*window| {
            if (!library.samePath(window.root, if (pack) |p| p.path else "")) alert(lang.text(.ghost_pending));
            return window.raise();
        }
        self.ghost_window = try GhostOptions.open(self.io, self.gpa, a, self.env, self.base, pack, self.settings);
    }

    fn closeGhostOptions(self: *App) void {
        if (self.ghost_window) |*window| window.deinit();
        self.ghost_window = null;
    }

    const GhostSave = struct {
        app: *App,
        recipients: [max_ghosts]*Instance = undefined,
        reset_owner: ?*Instance = null,
        profile_failed: bool = false,
        root: Bytes = "",
        count: usize = 0,

        fn callbacks(self: *GhostSave) GhostOptions.Save {
            return .{ .context = self, .check = check, .committed = committed };
        }

        fn check(ctx: *anyopaque, a: Allocator, live_root: ?Bytes) !void {
            const self: *GhostSave = @ptrCast(@alignCast(ctx));
            if (self.app.quitting) return error.GhostStopped;
            const root = live_root orelse return;
            self.root = root;
            // Only this supervisor thread can submit a messenger request.
            // No window pump runs between probing recipients and applying.
            self.count = 0;
            for (self.app.instances[0..self.app.count]) |inst| {
                if (!library.samePath(root, inst.g.root)) continue;
                if (inst.closing or inst.disconnected) return error.PackageBusy;
                try inst.send(a, .{ .kind = .ghost_options_check });
                self.recipients[self.count] = inst;
                self.count += 1;
            }
        }

        fn reset(self: *GhostSave, a: Allocator, inst: *Instance, sent: Settings.DisplayRevision) !void {
            try check(self, a, inst.g.root);
            const display = try resetDisplay(self.app.io, a, self.app.base, &inst.g, sent, inst.display_epoch);
            self.reset_owner = inst;
            committed(self, a, display, null);
        }

        fn committed(ctx: *anyopaque, a: Allocator, display: ?personal.DisplayEdit, profile: ?user.Grant) void {
            const self: *GhostSave = @ptrCast(@alignCast(ctx));
            self.app.purgeCache();
            if (profile) |grant| {
                for (self.recipients[0..self.count]) |inst| {
                    if (!is(self.root, inst.g.root)) continue;
                    if (grant.info != null and (inst.profile_owner == null or !std.meta.eql(grant.owner, inst.profile_owner.?))) {
                        self.profile_failed = true;
                        break;
                    }
                    const published = inst.publicUsername() != null;
                    inst.retireUsername(self.app.gpa);
                    inst.send(a, .{ .kind = .user_info, .user_info = grant }) catch |err| {
                        std.log.warn("user info notification: {t}", .{err});
                        self.profile_failed = true;
                    };
                    if (published) self.app.sendPeers(a) catch |err| {
                        std.log.warn("user info roster: {t}", .{err});
                        self.profile_failed = true;
                    };
                    break;
                }
            }
            const edit = display orelse return;
            for (self.recipients[0..self.count]) |inst| {
                // The resident changes its pins before calling OnShellScaling.
                // Even a malformed reply must fence off older menu edits.
                inst.display_epoch = edit.advance(inst.display_epoch);
                edit.updatePins(&inst.pins);
                inst.send(a, .{
                    .kind = if (inst == self.reset_owner) .reset_display else .ghost_options,
                    .overrides = edit,
                    .settings = self.app.settings,
                    .display_epoch = inst.display_epoch,
                }) catch |err|
                    std.log.warn("Ghost settings saved; live update for {s}: {t}", .{ inst.g.name, err });
            }
        }
    };

    fn pumpGhostOptions(self: *App, net: *Network, a: Allocator) !void {
        const window = if (self.ghost_window) |*value| value else return;
        var modal = Modal{ .app = self, .net = net };
        var save = GhostSave{ .app = self };
        const close = window.poll(self.io, a, self.base, if (self.count == 0)
            .{ .context = null, .stop = null }
        else
            .{ .context = &modal, .stop = Modal.stop }, save.callbacks()) catch |err| {
            if (err == error.DialogUnavailable or err == error.StaleSelection) self.closeGhostOptions();
            std.log.warn("Ghost settings: {t}", .{err});
            alert(lang.text(switch (err) {
                error.InvalidWinePrefix => .wine_invalid,
                error.InvalidUserInfo => .user_info_invalid,
                error.StaleSelection => .ex_stale,
                error.PackageBusy => .ghost_busy,
                else => .settings_failed,
            }));
            return;
        };
        if (modal.failure) |err| return err;
        if (save.profile_failed) alert(lang.text(.user_info_failed));
        if (close) self.closeGhostOptions();
    }

    fn closeSettings(self: *App) void {
        if (SettingsWindow == void) return;
        if (self.settings_window) |*window| {
            self.last_settings_page = window.selection();
            window.deinit();
        }
        self.settings_window = null;
        self.settings_owner = null;
    }

    // wxFileDialog owns a nested event loop. Keep servicing Ghosts and
    // installation requests, but never poll or destroy its parent reentrantly.
    const Modal = struct {
        app: *App,
        net: *Network,
        failure: ?anyerror = null,
        owner: ?model.Id = null,
        prompt_owner: ?model.Id = null,
        help_owner: ?model.Id = null,
        deadline: ?u64 = null,
        menu_prompt: ?ResidentPrompt = null,

        fn menuStop(ctx: ?*anyopaque) callconv(.c) c_int {
            const self: *Modal = @ptrCast(@alignCast(ctx.?));
            // Explorer and tray polls only count when a native modal opens.
            if (self.menu_prompt == null) {
                const app = self.app;
                self.menu_prompt = app.beginResidentPrompt(if (app.residentIndex(self.owner)) |i| app.instances[i] else null);
            }
            return stop(ctx);
        }

        fn stop(ctx: ?*anyopaque) callconv(.c) c_int {
            const self: *Modal = @ptrCast(@alignCast(ctx.?));
            if (self.failure != null or self.app.quitting or self.app.count == 0) return 1;
            if (self.deadline) |until| if (relay.time(self.app.io) >= until) return 1;
            var pool = Arena.init(self.app.gpa);
            defer pool.deinit();
            const a = pool.allocator();
            _ = self.app.service(self.net, a) catch |err| {
                self.failure = err;
                return 1;
            };
            if (self.app.quitting or self.app.count == 0) return 1;
            if (self.owner != null and (self.app.manager.raise or self.app.residentIndex(self.owner) == null)) return 1;
            if (self.app.pickers.active) |item| {
                if (item.cancelled or self.app.residentIndex(item.owner) == null) return 1;
            }
            if (self.prompt_owner != null and self.app.residentIndex(self.prompt_owner) == null) return 1;
            if (self.help_owner) |id| if (self.app.helpRecipient(id) == null) return 1;
            // Advance every tray without recursively tracking another menu.
            self.app.tickTrays(a) catch |err| {
                self.failure = err;
                return 1;
            };
            self.app.playback(a) catch |err| {
                self.failure = err;
                return 1;
            };
            return 0;
        }
    };

    fn helpRecipient(self: *App, requested: model.Id) ?*Instance {
        const owner = self.settings_owner orelse return null;
        if (!is(&owner, &requested)) return null;
        return self.instances[self.residentIndex(owner) orelse return null];
    }

    fn settingsHelp(self: *App, window: *SettingsWindow, a: Allocator, modal: *Modal) !void {
        if (!window.help_requested) return;
        const owner = self.settings_owner;
        if (self.residentIndex(owner) != null) modal.help_owner = owner;
        defer modal.help_owner = null;
        const choice = try window.takeHelp(a, modal.help_owner != null, .{ .context = modal, .stop = Modal.stop }) orelse return;
        // The popup's nested pump may have removed or reordered residents.
        const recipient = self.helpRecipient(owner orelse return) orelse return;
        const event = try choice.page.event(a, choice.item, .{}, recipient.g.charset);
        try recipient.send(a, .{ .kind = .event, .event = event });
    }

    fn pumpSettings(self: *App, net: *Network, a: Allocator) !void {
        if (SettingsWindow == void) return;
        const window = if (self.settings_window) |*value| value else return;
        const next = window.poll() catch |err| {
            self.closeSettings();
            std.log.warn("settings window: {t}", .{err});
            return;
        };
        if (window.closed()) {
            self.closeSettings();
        } else {
            var modal = Modal{ .app = self, .net = net };
            self.settingsHelp(window, a, &modal) catch |err| std.log.warn("settings help: {t}", .{err});
            if (modal.failure) |err| return err;
            if (self.quitting or self.count == 0) return;
            self.handleImport(window, a, &modal) catch |err| std.log.warn("language import: {t}", .{err});
            if (modal.failure) |err| return err;
            if (builtin.os.tag == .linux and window.takeWine()) self.openGhostOptions(a, null) catch |err| self.explorerError(a, err);
            if (window.inspector_requested) {
                window.inspector_requested = false;
                for (self.instances[0..self.count]) |inst| {
                    if (inst.closing or inst.disconnected) continue;
                    self.openInspector(a, inst, "developer", 0) catch |err| self.explorerError(a, err);
                    break;
                }
            }
        }
        if (next) |value| self.applySettings(a, value);
    }

    fn handleImport(self: *App, window: *SettingsWindow, a: Allocator, modal: *Modal) !void {
        const selection = window.takeImport(a, .{ .context = modal, .stop = Modal.stop }) catch |err| {
            if (err == error.InvalidSelection) return window.imported(.invalid);
            std.log.warn("language file chooser: {t}", .{err});
            return window.imported(.unavailable);
        };
        const path = selection orelse return;
        try window.imported(lang.importFile(self.io, self.lifetime, self.base, path));
    }

    fn applySettings(self: *App, a: Allocator, change: Settings.Change) void {
        const before = self.settings;
        const next = change.resolve(before);
        const switching = change == .apply and (!std.meta.eql(before.language, next.language) or lang.needsApply(next.language));
        if (switching and self.manager.reserved(lang.choicePath(next.language))) {
            self.explorerError(a, error.PackageInUse);
            return;
        }
        if (!self.unsaved and !switching and std.meta.eql(before, next)) return;
        self.purgeCache();
        const saved_before = self.saved;
        self.saved.update(before, next);
        self.settings = next;
        if (switching) {
            lang.apply(next.language);
            if (ui != void) ui.wx.refreshIcons();
        }
        if (before.music != next.music or before.video != next.video) {
            // Never publish a sample acquired before its category was enabled.
            self.monitor.close(self.io);
            self.configureMedia();
        }
        if (self.unsaved or !std.meta.eql(saved_before, self.saved)) self.saveSettings(a);
        if (self.ghost_window) |*window| {
            if (!std.meta.eql(before.display_revision, next.display_revision)) window.defaults(next);
        }
        const tracing_changed = before.trace_shiori != next.trace_shiori or before.developer != next.developer;
        if (before.developer != next.developer and !self.opts.headless) {
            self.logs.developerMode(next.developer);
            self.publishLogging(a);
        }
        if (switching or before.developer != next.developer) self.manager.dirty = true;
        if (switching) {
            if (self.chat) |*window| window.dirty = true;
        }
        if (switching and self.manager.calendar_open) self.manager.showCalendar(self.manager.schedules.owner, true) catch |err| std.log.warn("calendar: {t}", .{err});
        const program_changed = before.program_mode != next.program_mode;
        const notify_ghosts = switching or tracing_changed or program_changed or before.audio_cd != next.audio_cd or before.ghost_menu != next.ghost_menu or before.presentationChanged(next);
        const include_final = tracing_changed or program_changed or (before.audio_cd and !next.audio_cd);
        for (self.instances[0..self.count]) |inst| {
            if (!next.developer) inst.closeInspector();
            const snapshot = inst.settingsFor(next, include_final) orelse continue;
            if (before.music != next.music) inst.playback.forget(.music);
            if (before.video != next.video) inst.playback.forget(.video);
            if (!notify_ghosts) continue;
            inst.send(a, .{
                .kind = .settings,
                .settings = snapshot,
                .reload_language = switching and lang.imported(next.language),
            }) catch |err| std.log.warn("settings: {t}", .{err});
        }
        if (self.unsaved) {
            if (self.settings_window) |*window| window.suspendDialog();
            defer if (self.settings_window) |*window| window.resumeDialog();
            alert(lang.text(.settings_failed));
        }
    }

    fn saveSettings(self: *App, a: Allocator) void {
        self.unsaved = if (self.saved.save(self.io, a, self.base)) |_| false else |err| blk: {
            std.log.warn("cannot save settings: {t}", .{err});
            break :blk true;
        };
    }

    fn systemStatus(self: *App, a: Allocator) !void {
        const sample = self.status_source.poll(self.io, self.gpa, self.exe) orelse return;
        for (self.instances[0..self.count]) |inst| {
            if (inst.closing or inst.disconnected) continue;
            const flags = inst.status_cursor.companions(sample);
            const event = try inst.status_cursor.update(a, sample, inst.g.charset);
            if (flags == 0 and event == null) continue;
            inst.send(a, .{ .kind = .system_status, .companions = flags, .event = event }) catch |err|
                std.log.warn("system status: {t}", .{err});
        }
    }

    fn playback(self: *App, a: Allocator) !void {
        if (self.bin.poll(self.io, relay.time(self.io)) catch null) |reading| try self.binStatus(a, reading);
        var sample = self.monitor.take(self.io) orelse return;
        defer sample.deinit();
        var messages: [@import("media/types.zig").max_sessions]?Bytes = @splat(null);
        for (self.instances[0..self.count]) |inst| {
            if (inst.closing or inst.disconnected) continue;
            var changed = inst.playback.changes(sample.tracks, self.settings);
            while (changed != 0) : (changed &= changed - 1) {
                const i = @ctz(changed);
                if (messages[i] == null) {
                    const event = media.event(a, sample.tracks[i]) catch |err| switch (err) {
                        error.InvalidMediaField => continue,
                        else => return err,
                    };
                    messages[i] = try relay.encode(a, relay.Notice{ .kind = .media, .event = event });
                }
                _ = inst.call(a, .signal, messages[i].?) catch |err| std.log.warn("media event: {t}", .{err});
            }
        }
    }

    fn askVanish(self: *App, a: Allocator, inst: *Instance, id: u64, target: Bytes) !?vanish.Ticket {
        if (ui == void or self.opts.headless or self.quitting or inst.closing or inst.disconnected) return null;
        const source = inst.installed orelse return error.StaleSelection;
        if (self.manager.reserved(source.path)) return error.PackageBusy;
        const packs = try library.list(self.io, a, self.base, .ghost);
        try source.verify(self.io, packs);
        const candidate = vanish.replacement(packs, source.path, target, try self.currentResidents(a));
        const next = if (candidate) |p| try vanish.Bound.capture(self.io, packs, p.path) else null;
        if (next) |dest| if (self.manager.reserved(dest.path)) return error.PackageBusy;
        const guard = self.beginResidentPrompt(inst);
        defer guard.end();
        return vanish.Ticket.ask(self.gpa, a, id, source, next, inst.g.name, inst.g.sakura, ui.dialogs.confirmVanish);
    }

    fn startAfterVanish(self: *App, a: Allocator, ticket: *const vanish.Ticket, attached: bool) !Bytes {
        const dest = ticket.next orelse return "";
        try dest.verify(self.io, self.inventory.ghosts);
        for (self.instances[0..self.count]) |peer| {
            if (library.samePath(dest.path, peer.g.root)) return error.PackageInUse;
            if (peer.replacement) |next| if (library.samePath(next.path, dest.path)) return error.PackageInUse;
        }
        try self.open(.{ .name = "", .path = dest.path }, .{ .vanished = ticket.old });
        const replacement = self.instances[self.count - 1];
        if (attached) self.manager.owner = replacement.id;
        // Stage may have fallen back from an unreadable remembered Shell.
        return replacement.call(a, .signal, try relay.encode(a, relay.Notice{ .kind = .vanish_shell }));
    }

    // Ghost removal is already committed. Companion removal is a separate
    // choice; a missing, active or reinstalled package is never recycled.
    fn offerBalloons(self: *App, a: Allocator, removed: []const t.Pack, from_explorer: bool) !void {
        if (ui == void or self.opts.headless or self.quitting or self.manager.job != null or self.reserved_packages.len != 0) return;
        const remaining = try library.list(self.io, a, self.base, .ghost);
        const balloons = try library.list(self.io, a, self.base, .balloon);
        const active = try self.currentResidents(a);
        var offered: std.ArrayList(vanish.Bound) = .empty;
        var paths: std.ArrayList(Bytes) = .empty;
        for (balloons) |pack| {
            if (!advice.associated(pack, removed, remaining) or !requests.displayable(pack.path)) continue;
            if (self.selected) |selected| if (library.samePath(selected.pack.path, pack.path)) continue;
            if (model.protected(active, pack.path)) continue;
            try offered.append(a, try vanish.Bound.capture(self.io, &.{pack}, pack.path));
            try paths.append(a, pack.path);
        }
        if (offered.items.len == 0) return;
        const guard = self.beginResidentPrompt(if (self.residentIndex(self.manager.owner)) |i| self.instances[i] else null);
        defer guard.end();
        if (!try ui.dialogs.confirmOnce("YASSP - Balloon", .balloon_remove_offer, try std.mem.join(a, "\n\n", paths.items))) return;
        if (from_explorer) try checkDialogue(self, a);
        if (self.quitting or self.manager.job != null or self.reserved_packages.len != 0) return error.PackageBusy;
        try reserve(self, a, paths.items);
        defer self.releasePackages(a);
        const current = try library.list(self.io, a, self.base, .balloon);
        const ghosts = try library.list(self.io, a, self.base, .ghost);
        for (offered.items) |bound| {
            try bound.verify(self.io, current);
            const pack = remembered(current, bound.path) orelse return error.StaleSelection;
            const original = remembered(balloons, bound.path) orelse return error.StaleSelection;
            if (!sameMetadata(pack.metadata, original.metadata) or !advice.associated(pack, removed, ghosts)) return error.StaleSelection;
        }
        for (offered.items) |bound| {
            try (@import("explorer/files.zig").Trash{}).put(self.io, a, self.base, .balloon, bound.path, bound.inode);
            self.manager.rescan = true;
            var draft = self.manager.store.data;
            draft.forget(bound.path);
            try self.manager.store.save(draft);
        }
    }

    /// The owner has already been unpublished and its IPC client reaped.
    fn finishVanish(self: *App, a: Allocator, ticket: *vanish.Ticket, attached: bool) !void {
        if (self.manager.reserved(ticket.source.path)) return error.PackageBusy;
        self.purgeCache();
        try ticket.recycle(self.io, a, self.base, .{}, .stopped, try self.currentResidents(a));
        ticket.record(self.io, a, self.base) catch |err| self.explorerError(a, err);
        var draft = self.manager.store.data;
        draft.forget(ticket.source.path);
        self.manager.store.save(draft) catch |err| self.explorerError(a, err);
        if (remembered(self.inventory.ghosts, ticket.source.path)) |removed|
            self.offerBalloons(a, &.{removed}, false) catch |err| self.explorerError(a, err);
        const observers = self.count;
        const shell: Bytes = if (self.refresh(a, .{ .items = &.{} })) |_|
            self.startAfterVanish(a, ticket, attached) catch |err| blk: {
                self.explorerError(a, err);
                break :blk "";
            }
        else |err| blk: {
            self.manager.rescan = true;
            self.explorerError(a, err);
            break :blk "";
        };
        for (self.instances[0..observers]) |peer| {
            if (peer.closing or peer.disconnected) continue;
            peer.send(a, .{ .kind = .other_ghost_vanished, .vanished = ticket.old, .target = shell }) catch |err|
                std.log.warn("OnOtherGhostVanished: {t}", .{err});
        }
    }

    fn binStatus(self: *App, a: Allocator, reading: recycle.Snapshot) !void {
        for (self.instances[0..self.count]) |inst| {
            if (inst.closing or inst.disconnected) continue;
            const change = inst.bin_history.observe(reading) orelse continue;
            inst.send(a, .{ .kind = .event, .event = try change.status(a) }) catch |err| std.log.warn("bin status: {t}", .{err});
        }
    }

    fn emptyRecycleBin(self: *App, a: Allocator, inst: *Instance, generation: u64) !void {
        if (inst.closing or inst.disconnected or self.quitting or self.opts.headless) return;
        const start = relay.time(self.io);
        var result = self.bin.begin(self.io, start);
        // Windows always owns the final confirmation. The optional
        // restricted policy also needs a one-shot YASSP grant.
        if (windows and ui != void and !builtin.is_test and result.before != null and result.before.?.count != 0 and
            (inst.permission_mode == .ssp or self.opts.bin_gate.take(self.opts.headless, result.before)))
        {
            const offered = result.before.?;
            const guard = self.beginResidentPrompt(inst);
            defer guard.end();
            const allowed = inst.permission_mode == .ssp or (ui.dialogs.confirmRecycleBin(a, inst.g.sakura, offered) catch false);
            // Re-check the originating talk after the modal, not a name or
            // a replacement resident. A disconnected owner grants nothing.
            const current = if (allowed) inst.call(a, .signal, try relay.encode(a, relay.Notice{
                .kind = .confirm_recycle_bin,
                .bin_generation = generation,
            })) catch "" else "";
            result.after = self.bin.refresh(self.io, relay.time(self.io));
            if (is(current, "current") and recycle.Gate.valid(offered, result.after, start, relay.time(self.io))) {
                result.completed = @import("platform/recycle_windows.zig").askShell();
                result.after = self.bin.refresh(self.io, relay.time(self.io));
            }
        }
        for (result.statusSnapshots()) |snapshot| if (snapshot) |reading| try self.binStatus(a, reading);
        for (self.instances[0..self.count]) |peer| {
            if (peer.closing or peer.disconnected) continue;
            const event = try result.event(a, peer == inst, inst.g.sakura, peer.g.charset);
            if (result.completed) _ = peer.bin_history.observe(result.after);
            peer.send(a, .{ .kind = .event, .event = event, .depth = 1 }) catch |err| std.log.warn("bin result: {t}", .{err});
        }
    }

    fn desktopAction(self: *App, a: Allocator, inst: *Instance, msg: relay.Notice) !void {
        if (ui == void or self.opts.headless or self.quitting or self.pickers.active != null or
            !inst.desktopReady(relay.time(self.io))) return;
        const request = msg.desktop orelse return;
        const generation = msg.desktop_generation orelse return;
        const context: desktop_action.Context = .{
            .io = self.io,
            .permission_mode = inst.permission_mode,
            .program_mode = self.settings.program_mode,
            .map_windows_programs = self.settings.map_windows_programs,
            .wine_prefix = inst.wine_prefix,
            .env = self.env,
            .base = self.base,
            .root = inst.g.root,
            .master = inst.g.master,
            .name = inst.g.name,
        };
        const Host = struct {
            app: *App,
            owner: *Instance,
            check: Bytes,
            arena: Allocator,
            exe: Bytes,
            profile: Bytes,

            fn current(host: @This()) bool {
                const state = host.owner.call(host.arena, .signal, host.check) catch return false;
                return is(state, "current");
            }

            pub fn confirm(host: @This(), heading: lang.Key, details: Bytes) !bool {
                const guard = host.app.beginResidentPrompt(host.owner);
                defer guard.end();
                if (!try ui.dialogs.confirmOnce("YASSP (×1)", heading, details)) return false;
                return host.current();
            }

            pub fn openFile(host: @This(), arena: Allocator, plan: @import("desktop/open_file.zig").Plan) !void {
                const app = host.app;
                const prefix = if (builtin.os.tag == .linux and plan.kind == .wine)
                    try @import("wine.zig").forModule(app.io, arena, app.base, host.owner.wine_prefix, app.env)
                else
                    null;
                try @import("ui/desktop_action.zig").openFile(app.io, arena, app.env, plan, host.owner.g.master, prefix);
            }

            pub fn launch(host: @This(), arena: Allocator, target: desktop_action.Target) !void {
                return @import("ui/desktop_action.zig").launch(arena, target, host.exe, host.profile, host.owner.g.name);
            }
        };
        const host = Host{
            .app = self,
            .owner = inst,
            .arena = a,
            .exe = self.exe,
            .profile = self.base,
            .check = try relay.encode(a, relay.Notice{ .kind = .desktop_current, .desktop_generation = generation }),
        };
        if (!host.current()) return;
        // A refusal also suppresses a burst of repeated prompts from this Ghost.
        if (!try context.run(a, request, host)) inst.desktop_after = relay.time(self.io) +| 10_000;
    }

    fn allowWeb(self: *App, a: Allocator, inst: *Instance, msg: *const relay.Notice) !bool {
        if (inst.permission_mode != .ssp or self.settings.program_mode == .restricted) return false;
        const origin = msg.web_origin orelse {
            // Peer and other one-shot prompts cannot consume or create grants.
            if (ui == void or self.opts.headless) return false;
            const guard = self.beginResidentPrompt(inst);
            defer guard.end();
            return try ui.dialogs.confirmWeb(msg.target) and self.settings.program_mode != .restricted;
        };
        if (self.settings.program_mode != .ghost_path or origin.len == 0) return false;
        const owner = inst.profile_owner orelse return false;
        const saved = try personal.load(self.io, a, self.base, inst.g.root, self.settings.display_revision);
        if (saved.allowsWebOrigin(owner, origin)) return inst.matchesWebOwner(a, owner);
        if (ui == void or self.opts.headless or !try inst.matchesWebOwner(a, owner)) return false;

        const guard = self.beginResidentPrompt(inst);
        defer guard.end();
        if (!try ui.dialogs.confirmWebOrigin(a, origin, msg.target)) return false;
        // The prompt can outlive the resident, the talk or the installation.
        if (self.quitting or self.settings.program_mode != .ghost_path) return false;
        const live = self.instances[self.residentIndex(guard.owner) orelse return false];
        if (live != inst or live.permission_mode != .ssp or !try live.matchesWebOwner(a, owner)) return false;
        const check = try relay.encode(a, relay.Notice{ .kind = .web_current, .scope = msg.scope });
        if (!is(try live.call(a, .signal, check), "current")) return false;
        try personal.grantWebOrigin(self.io, a, self.base, live.g.root, owner, origin);
        return true;
    }

    fn syncManagerProxy(self: *const App, a: Allocator, inst: *Instance) void {
        if (inst.closing or inst.disconnected) return;
        const enabled = self.manager.proxyState() orelse return;
        inst.send(a, .{ .kind = .manager_proxy, .manager_proxy = enabled }) catch |err| std.log.warn("Explorer menu: {t}", .{err});
    }

    fn message(self: *App, net: *Network, a: Allocator, i: usize, msg: relay.Notice) !bool {
        const inst = self.instances[i];
        switch (msg.kind) {
            .balloon_question => if (!inst.closing and !inst.disconnected and !self.quitting) {
                const ticket = msg.balloon_ticket orelse return false;
                const accepted = if (self.opts.headless or ui == void) false else blk: {
                    const guard = self.beginResidentPrompt(inst);
                    defer guard.end();
                    break :blk ui.dialogs.confirmOnce("YASSP - Balloon", .balloon_mismatch, msg.target) catch false;
                };
                inst.send(a, .{ .kind = if (accepted) .balloon_accept else .balloon_decline, .balloon_ticket = ticket }) catch |err|
                    std.log.warn("Balloon: {t}", .{err});
            },
            .vanish_query => {
                if (inst.closing or self.quitting or self.opts.headless) return false;
                const id = msg.vanish_id orelse return false;
                inst.cancelVanish();
                inst.ticket = self.askVanish(a, inst, id, msg.target) catch |err| blk: {
                    self.explorerError(a, err);
                    break :blk null;
                };
                inst.send(a, .{ .kind = if (inst.ticket != null) .vanish_accepted else .vanish_declined, .vanish_id = id }) catch |err| {
                    inst.cancelVanish();
                    self.explorerError(a, err);
                };
            },
            .vanish_abort => if (inst.ticket) |ticket| {
                if (ticket.id == msg.vanish_id) inst.cancelVanish();
            },
            .vanish_ready => if (inst.ticket) |*ticket| {
                if (!inst.closing and !self.quitting and try ticket.ready(msg.vanish_id orelse return false, msg.reason))
                    self.beginClosing(a, inst);
            },
            .install => if (!self.quitting and !inst.closing and !inst.disconnected) self.dropped(a, inst, msg.others) catch |err| std.log.warn("drop: {t}", .{err}),
            .manager_proxy => {
                if (self.opts.headless or self.quitting or inst.closing or inst.disconnected or msg.trigger != .manual) return false;
                if (!self.manager.setProxy(msg.manager_proxy orelse return false)) return false;
                for (self.instances[0..self.count]) |resident| self.syncManagerProxy(a, resident);
            },
            .open_address_bar, .purge_ghost_cache, .reload_info, .update_fmo => {
                if (self.opts.headless or self.quitting or inst.closing or inst.disconnected) return false;
                // A notice can arrive in another dialog's modal pulse. Defer
                // native entry and the Explorer snapshot to the outer loop.
                switch (msg.kind) {
                    .open_address_bar => inst.address_bar = msg.address,
                    .purge_ghost_cache => self.purgeCache(),
                    .reload_info => self.manager.rescan = true,
                    .update_fmo => {
                        if (!is(msg.target, &inst.id) or net.mode == .off) return false;
                        net.republish(inst.id) catch |err| std.log.warn("FMO refresh: {t}", .{err});
                    },
                    else => unreachable,
                }
            },
            .request_install => self.requestInstall(a, inst, msg) catch |err| std.log.warn("install request: {t}", .{err}),
            .ukagaka_link => if (!self.quitting and !inst.closing) self.openEventLink(a, msg.target) catch |err| std.log.warn("event link: {t}", .{err}),
            .empty_recycle_bin => try self.emptyRecycleBin(a, inst, msg.bin_generation orelse return false),
            .desktop_action => self.desktopAction(a, inst, msg) catch |err| switch (err) {
                error.OpenFailed, error.ShortcutFailed, error.StaleSelection => self.explorerError(a, err),
                else => std.log.warn("desktop action: {t}", .{err}),
            },
            .wallpaper => if (ui != void and !self.opts.headless and !inst.closing and !inst.disconnected and !self.quitting) {
                const request = msg.wallpaper orelse return false;
                const now = relay.time(self.io);
                const interactive = request.drop or inst.permission_mode.decide(.wallpaper, .ghost) == .confirm;
                if ((interactive and request.at < self.wallpaper_after) or request.at > now or now - request.at > 10_000) return false;
                var pool = Arena.init(self.gpa);
                defer pool.deinit();
                const guard = self.beginResidentPrompt(inst);
                defer guard.end();
                // Discard requests accumulated during the modal loop as well.
                defer if (interactive) {
                    self.wallpaper_after = relay.time(self.io) +| 5_000;
                };
                const changed = request.apply(self.io, pool.allocator(), .{
                    .permission_mode = inst.permission_mode,
                    .base = self.base,
                    .exe = self.exe,
                    .root = inst.g.root,
                    .installed = self.inventory.ghosts,
                }) catch |err| {
                    std.log.warn("wallpaper: {t}", .{err});
                    return false;
                };
                if (try request.result(a, changed, inst.g.charset)) |event| {
                    inst.send(a, .{ .kind = .event, .event = event, .depth = 1 }) catch |err|
                        std.log.warn("wallpaper event: {t}", .{err});
                }
            },
            .web_permission, .sntp_query, .sntp_correct => if (!inst.closing and !inst.disconnected and !self.quitting) {
                const allowed = if (msg.kind == .web_permission) web: {
                    const id = inst.id;
                    const accepted = self.allowWeb(a, inst, &msg) catch |err| blk: {
                        std.log.warn("web consent: {t}", .{err});
                        break :blk false;
                    };
                    if (self.quitting or self.instances[self.residentIndex(id) orelse return false] != inst) return false;
                    break :web accepted;
                } else if (ui == void or self.opts.headless) false else consent: {
                    const guard = self.beginResidentPrompt(inst);
                    defer guard.end();
                    break :consent ui.dialogs.confirmSntp(msg.target, msg.kind == .sntp_correct) catch false;
                };
                // The resident can exit while the modal is open. Never retry
                // a one-shot grant, or take other residents down with it.
                const decision: relay.Notice = if (msg.kind == .web_permission)
                    .{ .kind = .web_decision, .scope = msg.scope, .web_allowed = allowed }
                else
                    .{ .kind = .sntp_decision, .scope = msg.scope, .sntp_allowed = allowed };
                inst.send(a, decision) catch |err| switch (err) {
                    error.ChildDisconnected, error.ChildRequestFailed => {},
                    else => std.log.warn("consent delivery: {t}", .{err}),
                };
            },
            .asset_request => if (!inst.closing and !self.quitting) {
                // Queue only: message() may be running inside a wx modal pulse.
                if (inst.permission_mode.decide(.export_assets, .ghost) != .allow and (self.opts.headless or !self.settings.developer)) {
                    try inst.send(a, .{ .kind = .asset_done, .scope = msg.scope });
                } else try inst.asset_queue.push(self.gpa, msg.scope, msg.depth, msg.target);
            },
            .used => if (msg.used) |report| {
                var used = report;
                if (used.kind == .balloon and library.isGhostBalloon(inst.g.root, used.entry.pack.path)) used.entry.private_balloon = true;
                try self.activity.record(self.gpa, used, history.moment(self.io));
            },
            .personal => if (msg.personal) |edit| {
                if (edit == .encoding and (inst.closing or inst.disconnected or self.quitting or self.opts.headless)) return false;
                const revision = self.settings.display_revision;
                const pinned = switch (edit) {
                    inline .topmost, .shell_scale, .balloon_scale => |_, tag| blk: {
                        if (!personal.current(edit, msg.display_epoch orelse .{}, inst.display_epoch)) return false;
                        break :blk @field(inst.pins, @tagName(tag));
                    },
                    else => false,
                };
                if (!pinned and !personal.current(edit, msg.display_revision orelse .{}, revision)) return false;
                // A dependent override must never outlive an uncommitted
                // revision and reappear when a later edit reuses that number.
                if (self.unsaved and !pinned) switch (edit) {
                    .topmost, .shell_scale, .balloon_scale => {
                        self.saveSettings(a);
                        if (self.unsaved) {
                            if (!self.opts.headless) alert(lang.text(.settings_failed));
                            return false;
                        }
                    },
                    else => {},
                };
                personal.remember(self.io, a, self.base, inst.g.root, edit, revision) catch |err| {
                    std.log.warn("cannot save Ghost preferences: {t}", .{err});
                    if (!self.opts.headless) alert(lang.text(.settings_failed));
                    return false;
                };
                // A warm restore keeps its interpreter and negotiated wire
                // charset. An edited fallback needs a fresh launch instead.
                if (edit == .encoding) inst.encoding_changed = inst.g.encoding != edit.encoding;
            },
            .language => if (!inst.closing and !inst.disconnected and !self.opts.headless and !self.quitting) {
                // Never commit a modeless settings draft through the popup.
                if (self.settings_window) |*window| {
                    window.raise();
                    return false;
                }
                if (try lang.menuSelection(self.io, self.lifetime, self.exe, self.base, msg.target)) |code|
                    self.selectLanguage(a, code);
            },
            .open_inspector => self.openInspector(a, inst, msg.target, msg.scope) catch |err| self.explorerError(a, err),
            .inspector_changed => if (inst.inspector) |*window| {
                _ = window.refresh(a, inst, -1) catch |err| std.log.warn("SHIORI: {t}", .{err});
            },
            .recent_plugin, .recent_headline => {
                if (inst.closing or inst.disconnected or self.opts.headless or self.quitting or inst.recent != null) return false;
                inst.recent = try RecentRequest.init(self.gpa, inst.id, msg.kind == .recent_headline, msg.target, msg.recent orelse return false);
            },
            .open_voice_synthesis, .open_voice_recognition, .voice_unavailable => {
                if (!inst.closing and !self.opts.headless and !self.quitting) self.voice.request(inst.id, msg);
            },
            .reset_display => if (!inst.closing and !inst.disconnected and !self.opts.headless and !self.quitting) {
                const sent = msg.display_epoch orelse return error.InvalidSettings;
                var save = GhostSave{ .app = self };
                save.reset(a, inst, sent) catch |err| {
                    std.log.warn("cannot reset Ghost display settings: {t}", .{err});
                    // No settings payload means the reset did not commit.
                    inst.send(a, .{ .kind = .reset_display }) catch |failure|
                        std.log.warn("Ghost reset acknowledgement: {t}", .{failure});
                    alert(lang.text(if (err == error.PackageBusy) .ghost_busy else .settings_failed));
                    return false;
                };
            },
            .open_ghost_options => if (!inst.closing) {
                self.openGhostOptions(a, .{ .name = inst.g.name, .path = inst.g.root }) catch |err| self.explorerError(a, err);
            },
            .ai_graph_result => if (!inst.closing and !self.opts.headless and !self.quitting) {
                inst.ai_graph.reply(msg.graph_ticket orelse return false, msg.graph_value) catch |err|
                    std.log.warn("AI graph data: {t}", .{err});
            },
            .statistics => if (!inst.closing and !self.opts.headless and !self.quitting) {
                const action = msg.graph orelse return false;
                const window = switch (action) {
                    .ai, .reload_ai => &inst.ai_graph,
                    .ghost => &self.ghost_usage,
                    .balloon => &self.balloon_usage,
                };
                window.request(action, msg.depth);
            },
            .explorer_changed => self.manager.dirty = true,
            .tray => if (!inst.closing and !inst.disconnected and !self.quitting and !self.opts.headless) {
                if (inst.tray) |*tray| tray.apply(self.io, self.gpa, &inst.g, msg.tray orelse return false, msg.depth) catch |err|
                    std.log.warn("tray: {t}", .{err});
            },
            .system_dialog => if (!inst.closing and !self.opts.headless and !self.quitting) {
                const cmd = msg.dialog orelse return false;
                self.pickers.submit(self.gpa, inst.id, cmd) catch |err| switch (err) {
                    error.DialogQueueFull => {
                        const rejected: dialogs.Entry = .{ .arena = .init(self.gpa), .owner = inst.id, .command = cmd };
                        try self.dialogResult(a, &rejected, .cancel);
                    },
                    else => return err,
                };
                while (self.pickers.takeCancelled()) |cancelled| {
                    var item = cancelled;
                    defer item.deinit();
                    try self.dialogResult(a, &item, .cancel);
                }
            },
            .calendar => self.manager.schedules.acknowledge(inst.id, msg.calendar_cancelled orelse false),
            .package_update => if (!inst.closing and !self.quitting and msg.depth > 0 and msg.depth <= 64 and
                (inst.permission_mode.decide(.update, .ghost) == .allow or (!self.opts.headless and msg.depth == 1)))
            {
                const request = package_update.Request.parse(msg.others);
                if (request.invalid or self.pending_update != null or self.pending_headline != null or self.manager.job != null) {
                    try rejectUpdate(a, inst, &request, if (request.invalid) error.InvalidSelection else error.PackageBusy);
                } else self.pending_update = try package_update.Pending.init(self.gpa, inst.id, request);
            },
            .sense_headline => if (!inst.closing and !self.quitting and (!self.opts.headless or inst.permission_mode.decide(.headline, .ghost) == .allow)) {
                if (self.pending_headline == null and self.pending_update == null and self.manager.job == null) {
                    self.pending_headline = sensing.Pending.init(inst.id, msg.depth, msg.target);
                } else {
                    _ = inst.manage(a, .{ .kind = .headline, .headline_depth = msg.depth, .events = try headline.failure(a, false, error.PackageBusy) }) catch |err| std.log.warn("headline: {t}", .{err});
                }
            },
            .public_username => {
                if (inst.disconnected or self.quitting) return false;
                const old = inst.username orelse return false;
                if (is(old, msg.target)) return false;
                inst.username = try self.gpa.dupe(u8, msg.target);
                self.gpa.free(old);
                for (self.instances[0..self.count]) |peer| {
                    if (peer == inst or peer.closing or peer.disconnected) continue;
                    try self.sendRoster(a, peer);
                }
            },
            .descriptors_changed => {
                const names = msg.others;
                if (inst.closing or self.quitting or names.len != 4) return false;
                if (msg.cache_enabled) |enabled| inst.cache_enabled = enabled;
                inst.g.package_uuid = msg.package_uuid;
                if (msg.descriptors) |selection| {
                    const changed = self.readCatalog(selection) catch |err| blk: {
                        std.log.warn("descriptors: {t}", .{err});
                        break :blk false;
                    };
                    // The sender already refreshed its own catalog.
                    if (changed and self.count > 1) {
                        const frame = try relay.encode(a, relay.Notice{ .kind = .refresh, .descriptors = selection, .result = .{ .items = &.{} }, .inventory = &self.inventory });
                        self.sendRefresh(a, frame, inst);
                    }
                }
                const same_names = is(inst.g.name, names[0]) and is(inst.g.sakura, names[1]) and is(inst.g.kero, names[2]) and is(inst.g.descriptor_sakura, names[3]);
                if (same_names and sameMetadata(inst.metadata, msg.metadata)) return false;
                {
                    var next = Arena.init(self.gpa);
                    errdefer next.deinit();
                    const owner = next.allocator();
                    const storage = try std.mem.concat(owner, u8, names);
                    const metadata = if (msg.metadata) |meta| try meta.copy(owner) else null;
                    if (inst.names) |*old| old.deinit();
                    inst.names = next;
                    inst.metadata = metadata;
                    inst.g.name = storage[0..names[0].len];
                    inst.g.sakura = storage[names[0].len..][0..names[1].len];
                    inst.g.kero = storage[names[0].len + names[1].len ..][0..names[2].len];
                    inst.g.descriptor_sakura = storage[storage.len - names[3].len ..];
                }
                if (!same_names) try self.publish(net, null);
                try self.sendPeers(a);
            },
            .request_upgrade => if (!inst.closing and !inst.disconnected and !self.opts.headless and !self.quitting and self.pending_upgrade == null) {
                const now = relay.time(self.io);
                // Throttle Ghost prompts, not an explicit retry from Functions.
                if (msg.trigger == .manual or now >= self.upgrade_retry_at) self.pending_upgrade = .{
                    .owner = inst.id,
                    .scope = msg.scope,
                    .menu_scope = msg.menu_scope,
                    .expires = now +| 30_000,
                };
            },
            .open_explorer => if (!inst.closing and !self.opts.headless and !self.quitting) {
                self.manager.request(a, inst.id, msg.target, false) catch |err| self.explorerError(a, err);
            },
            .open_messenger => if (!inst.closing and !inst.disconnected and !self.opts.headless and !self.quitting) {
                self.chat_request = inst.id;
            },
            .messenger_reply => if (msg.chat_reply) |reply| {
                if (self.acceptMessage(inst, reply.serial, relay.time(self.io))) {
                    if (self.chat) |*window|
                        window.result(reply.text orelse error.InvalidShioriResponse) catch self.closeMessenger();
                }
            },
            .open_calendar => if (!inst.closing and !self.opts.headless and !self.quitting) {
                self.manager.showCalendar(inst.id, true) catch |err| self.explorerError(a, err);
            },
            .open_help => if (!inst.closing and !self.opts.headless and !self.quitting) {
                self.readers.openHelp(a, msg.target) catch |err| std.log.warn("SSP help: {t}", .{err});
            },
            .open_balloon_readme => if (!inst.closing and !inst.disconnected and !self.quitting and !self.opts.headless) {
                const pack = remembered(self.inventory.balloons, msg.target) orelse blk: {
                    if (library.isGhostBalloon(inst.g.root, msg.target)) {
                        var local: t.Inventory = .{};
                        try library.scopeBalloons(self.io, a, self.base, inst.g.root, &local);
                        break :blk remembered(local.balloons, msg.target) orelse return false;
                    }
                    const loose = self.explicitBalloon(inst.g.root) orelse return false;
                    if (!library.samePath(loose.path, msg.target)) return false;
                    break :blk loose;
                };
                self.readers.openBalloonReadme(self.io, a, pack) catch |err| std.log.warn("Balloon README: {t}", .{err});
            },
            .open_readme => if (!inst.closing and !self.opts.headless and !self.quitting) {
                var pool = Arena.init(self.gpa);
                defer pool.deinit();
                self.readers.openReadme(self.io, pool.allocator(), self.base, .{ .name = inst.g.name, .path = inst.g.root }, msg.reason, msg.target) catch |err| std.log.warn("README: {t}", .{err});
            },
            .open_system_info => if (!inst.closing and !inst.disconnected and !self.opts.headless and !self.quitting) {
                self.diagnostics_owner = inst.id;
            },
            .open_ghost_terms => if (!inst.closing and !self.opts.headless and !self.quitting) {
                inst.terms_pending = true;
            },
            .open_settings => if (!inst.closing) {
                self.openSettings(inst.id, msg.target) catch |err| {
                    std.log.warn("settings window: {t}", .{err});
                    alert(lang.text(.settings_open_failed));
                };
            },
            .event, .other_call, .talk_before, .talk_after => self.deliver(a, inst, msg) catch |err| std.log.warn("peer event: {t}", .{err}),
            .pad_interest => {
                if (self.quitting or inst.disconnected or self.opts.headless) return false;
                const keys = PadKeys{ .masks = msg.pad_mask orelse return error.InvalidWorkerCommand };
                if (inst.pad.assigned.eql(keys)) return false;
                inst.pad.assigned = keys;
                inst.pad.received.setIntersection(keys);
                // A switch may be cancelled or cached. Remember assignments
                // made during farewell, but never advertise an inactive peer.
                if (!inst.closing) self.publishPadPeers(a);
            },
            .pad_button => {
                if (self.quitting or inst.closing or inst.disconnected or self.opts.headless) return false;
                if (msg.pad_key == null and msg.pad_down) return error.InvalidWorkerCommand;
                self.padButton(a, inst, msg.pad_key, msg.pad_down, msg.pad_time);
            },
            .geometry => {
                const report = msg.windows orelse return error.InvalidWorkerCommand;
                if (report.len > t.max_scopes) return error.InvalidWorkerCommand;
                @memcpy(inst.windows_seen[0..report.len], report);
                inst.windows_count = report.len;
                self.windowsChanged(inst);
            },
            .surface => {
                const changed = !std.meta.eql(inst.ids, msg.ids);
                inst.ids = msg.ids;
                if (self.count > 1) {
                    try self.deliver(a, inst, msg);
                    if (changed) try self.sendPeers(a);
                }
            },
            .kept_temporary => {
                if (!inst.temporary or inst.closing or self.quitting) return false;
                inst.temporary = false;
                library.remember(self.io, a, self.base, inst.g.root) catch |err| std.log.warn("launch history: {t}", .{err});
            },
            .temporary_idle => {
                if (!inst.temporary or inst.closing or self.quitting) return false;
                // Modal pulses also service IPC. Keep the owner of an active
                // dialog alive without suspending other temporary residents.
                const reply = self.idleReply(inst, relay.time(self.io));
                const result = inst.call(a, .signal, try relay.encode(a, reply)) catch |err| {
                    std.log.warn("temporary Ghost close: {t}", .{err});
                    return false;
                };
                if (is(result, "closing")) {
                    self.beginClosing(a, inst);
                    if (reply.idle_last == true) {
                        // The only resident already accepted its farewell.
                        // Stop admission without broadcasting another quit.
                        net.shutdown();
                        self.quitting = true;
                    }
                }
            },
            .close, .quit, .force_quit => {
                if (msg.kind != .close or self.count == 1) {
                    if (!shutdownForExit(net, a, msg, self.instances[0..self.count])) return false;
                    self.finishAll(a, msg.scope, msg.menu_scope, .quit);
                } else if (!inst.closing) {
                    try inst.send(a, msg);
                    self.beginClosing(a, inst);
                }
            },
            .peer_boot => {
                if (self.quitting) return false;
                const event = msg.event orelse return false;
                if (!is(event.id, if (inst.caller != null) "OnOtherGhostBooted" else "OnOtherGhostChanged")) return false;
                ghost_peers.announce(a, self.instances[0..self.count], inst.id, inst.caller, event) catch |err| std.log.warn("Ghost startup notification: {t}", .{err});
                inst.caller = null;
            },
            .switch_cancelled => {
                if (self.quitting or inst.replacement == null) return false;
                inst.clearReplacement(self.gpa);
                inst.closing = false;
                self.manager.dirty = true;
                // The farewell excluded this resident from snapshot broadcasts.
                if (!inst.disconnected and !inst.pad.received.eql(.empty)) {
                    var encoded: ?Bytes = null;
                    inst.sendPad(a, null, false, &encoded);
                }
                self.publishPadPeers(a);
                self.syncManagerProxy(a, inst);
                if (!inst.disconnected) inst.send(a, .{
                    .kind = .activity,
                    .activity = try self.activity.view().forGhost(a, inst.g.root),
                    .updates = self.manager.store.data.results,
                }) catch |err| std.log.warn("sharing usage: {t}", .{err});
            },
            .reload, .switch_ghost, .call_ghost => {
                if (inst.closing or self.quitting) return false;
                var pending = msg.waitsForPeer();
                defer if (pending and !inst.closing)
                    inst.send(a, .{ .kind = .peer_declined }) catch |err| std.log.warn("resume Ghost: {t}", .{err});
                const next = if (msg.recent) |key|
                    try self.recentGhost(a, msg.target, key) orelse return false
                else
                    self.destination(inst, msg) orelse return false;
                if (self.manager.reserved(next.path)) return false;
                if (self.residentAt(next.path)) |live| {
                    if (live != inst or msg.kind == .call_ghost) {
                        // The target can stop before its final poll. Leave
                        // removal to that poll and resume any waiting caller.
                        if (!live.closing and !live.disconnected) {
                            live.send(a, .{ .kind = .activate }) catch |err| {
                                if (err != error.GhostStopped) std.log.warn("activate Ghost: {t}", .{err});
                            };
                        }
                        return false;
                    }
                }
                var request = msg;
                request.destination = next;
                if (msg.kind == .call_ghost) {
                    if (self.count == max_ghosts) return false;
                    // The call event itself resumes playback. Never send a
                    // second acknowledgement after the next request starts.
                    pending = false;
                    const script = if (msg.trigger == .script) msg.script else inst.call(a, .signal, try relay.encode(a, request)) catch |err| {
                        // Admission failed before the interpreter could clear
                        // its wait for this call. Resume it after the draft.
                        if (err == error.PackageBusy) pending = msg.waitsForPeer();
                        std.log.warn("OnGhostCalling: {t}", .{err});
                        return false;
                    };
                    if (msg.recent) |key| _ = try self.recentGhost(a, next.path, key) orelse return false;
                    const before = self.count;
                    self.open(next, .{
                        .caller = inst.id,
                        .temporary = msg.temporary,
                        .origin = .{ .kind = .call, .sakura = inst.g.sakura, .name = inst.g.name, .path = inst.g.root, .script = script },
                    }) catch |err| {
                        std.log.warn("cannot call {s}: {t}", .{ next.name, err });
                        return false;
                    };
                    if (self.count != before) {
                        try self.publish(net, null);
                        try self.sendPeers(a);
                    }
                    // The same batch may address the just-started Ghost.
                    return false;
                }
                if (library.samePath(next.path, inst.g.root)) request.kind = .reload;
                request.cache_enabled = request.kind == .switch_ghost and inst.ticket == null and inst.cache_enabled and !inst.encoding_changed and
                    self.manager.job == null and self.reserved_packages.len == 0;
                const path = try self.gpa.dupe(u8, next.path);
                errdefer self.gpa.free(path);
                inst.replacement_key = if (msg.recent) |key| try key.copy(self.gpa) else null;
                inst.replacement = .{ .name = "", .path = path };
                inst.send(a, request) catch |err| {
                    inst.clearReplacement(self.gpa);
                    std.log.warn("change Ghost: {t}", .{err});
                    return false;
                };
                self.beginClosing(a, inst);
            },
            .draining => if (!inst.closing) self.beginClosing(a, inst),
            .stopped, .failed, .cache_suspended => {
                if (msg.kind == .failed and !self.quitting)
                    library.recordHalt(self.io, self.base, inst.g.name) catch |err| std.log.warn("Ghost halt history: {t}", .{err});
                if (msg.kind == .failed and self.opts.limit != null and self.count > 1 and !self.quitting) {
                    // A bounded diagnostic exchange must still address the dead
                    // endpoint (503), not silently send the next packet to a peer.
                    self.activity.stop(inst.g.root, relay.time(self.io));
                    inst.disconnected = true;
                    self.retirePad(a, inst);
                    inst.closeTray();
                    self.windowsChanged(inst);
                    return false;
                }
                // Once the requested service budget was served, a delayed
                // failure report must not change the result of that service.
                if (msg.kind == .failed and !self.quitting) self.failed = true;
                if (!self.quitting) try self.publish(net, inst);
                const attached = self.manager.owner != null and is(&self.manager.owner.?, &inst.id);
                if (inst.ticket) |pending| {
                    if (msg.kind == .stopped and !self.quitting and pending.completed) {
                        var ticket = pending;
                        inst.ticket = null;
                        defer ticket.deinit();
                        if (self.removeChecked(i)) |_| {
                            self.finishVanish(a, &ticket, attached) catch |err| self.explorerError(a, err);
                        } else |err| self.explorerError(a, err);
                        try self.publish(net, null);
                        try self.sendPeers(a);
                        return true;
                    }
                    if (msg.kind == .failed and !self.quitting) self.explorerError(a, error.GhostStopped);
                }
                const next = inst.replacement;
                // A reload or rollback continues this launch, but has no
                // caller and must not replay OnGhostCalled or OnGhostChanged.
                const reopen = Launch{ .reload = true, .temporary = inst.temporary };
                var prev: ?t.GhostOrigin = null;
                var reload = false;
                var path: Bytes = "";
                if (next) |replacement| {
                    // The close speech can span several pages. If that exact
                    // installation disappeared, restore the former Ghost.
                    const stale = if (inst.replacement_key) |key|
                        (self.recentGhost(a, replacement.path, key) catch null) == null
                    else
                        false;
                    reload = stale or library.samePath(replacement.path, inst.g.root);
                    if (!stale or !library.samePath(replacement.path, inst.g.root))
                        path = try a.dupe(u8, if (stale) inst.g.root else replacement.path);
                    if (!reload) prev = .{
                        .kind = .change,
                        .sakura = try a.dupe(u8, inst.g.sakura),
                        .name = try a.dupe(u8, inst.g.name),
                        .path = try a.dupe(u8, inst.g.root),
                        .script = msg.script,
                        .shell = msg.shell,
                    };
                } else if (!self.quitting and self.count > 1) {
                    const event = try ghost_peers.closed(a, inst.g.sakura, inst.g.name, msg);
                    ghost_peers.announce(a, self.instances[0..self.count], inst.id, null, event) catch |err| std.log.warn("Ghost close notification: {t}", .{err});
                }
                var keep = msg.kind == .cache_suspended and path.len != 0 and !reload and !inst.encoding_changed and inst.ticket == null and !self.quitting and
                    self.reserved_packages.len == 0 and self.manager.job == null;
                if (keep) {
                    inst.address_bar = null;
                    inst.ai_graph.close();
                    inst.closeInspector();
                    inst.terms_pending = false;
                    if (inst.recent) |*recent| recent.memory.deinit();
                    inst.recent = null;
                    // A parked instance keeps its protocol ID. Retire its old
                    // UI actions even if it returns before the next wx pump.
                    if (self.chat_request) |id| {
                        if (is(&id, &inst.id)) self.chat_request = null;
                    }
                    if (self.chat_pending) |*pending| {
                        if (is(&pending.id, &inst.id)) pending.expires = 0;
                    }
                    if (self.chat) |*window| window.forget(inst.id);
                    self.detach(i);
                    inst.clearReplacement(self.gpa);
                    inst.closeTray();
                } else self.remove(i);
                // Leave the old slot available until open() can restore it.
                defer if (keep) {
                    self.purgeCache();
                    self.cached = inst;
                };
                if (path.len != 0) {
                    self.open(.{ .name = "", .path = path }, if (reload) reopen else .{ .origin = prev }) catch |err| {
                        if (keep) {
                            self.purgeCache();
                            self.cached = inst;
                            keep = false;
                        }
                        if (prev) |old| {
                            if (self.open(.{ .name = "", .path = old.path }, reopen)) |_| {
                                std.log.warn("change Ghost: {t}; restored previous Ghost", .{err});
                            } else |rollback| {
                                std.log.err("change Ghost: {t}; restore previous Ghost: {t}", .{ err, rollback });
                                self.failed = true;
                            }
                        } else {
                            std.log.err("reload Ghost: {t}", .{err});
                            self.failed = true;
                        }
                    };
                    if (attached) for (self.instances[0..self.count]) |peer| {
                        if (library.samePath(path, peer.g.root)) {
                            self.manager.owner = peer.id;
                            break;
                        }
                    };
                    if (!self.quitting) try self.publish(net, null);
                }
                if (!self.quitting) try self.sendPeers(a);
                return true;
            },
            else => {},
        }
        return false;
    }

    fn service(self: *App, net: *Network, a: Allocator) !bool {
        if (net.done.isSet() and !self.quitting) {
            net.shutdown();
            if (net.failure()) |err| return err;
            self.finishAll(a, 0, null, .quit);
        }
        if (try self.guard.activated(self.io)) self.activated(a) catch |err| std.log.warn("activation: {t}", .{err});
        var active = false;
        var i: usize = 0;
        while (i < self.count) {
            const inst = self.instances[i];
            if (inst.disconnected) {
                if (self.quitting) self.remove(i) else i += 1;
                continue;
            }
            const route: Bytes = if (inst.tray) |*tray| if (tray.canRestore(relay.time(self.io))) relay.tray_route else "" else "";
            const report = inst.call(a, .poll, route) catch |err| {
                self.logs.host.trace().log(.critical, .ipc, "resident.disconnected", "id={s} error={t}", .{ &inst.id, err });
                std.log.err("{s} disconnected: {t}", .{ inst.g.name, err });
                if (!try self.message(net, a, i, .{ .kind = .failed })) i += 1;
                continue;
            };
            var lines = std.mem.tokenizeScalar(u8, report, '\n');
            while (lines.next()) |item| {
                const msg = try relay.decode(relay.Notice, a, item);
                // Trace traffic alone must not make the supervisor busy-loop.
                if (msg.kind == .runtime_log) {
                    if (msg.log_entry) |entry| self.logs.ingest(&inst.id, inst.g.name, entry.*);
                    continue;
                }
                active = true;
                self.logs.host.trace().log(.verbose, .ipc, @tagName(msg.kind), "from={s} bytes={d}", .{ &inst.id, item.len });
                switch (msg.kind) {
                    .balloon_question, .web_permission, .package_update, .request_upgrade, .sntp_query, .sntp_correct, .desktop_action, .wallpaper, .tray, .empty_recycle_bin, .request_install, .ukagaka_link, .messenger_reply, .open_messenger, .update_fmo, .manager_proxy, .temporary_idle, .kept_temporary, .pad_interest, .pad_button => if (relay.endedReport(report)) continue,
                    else => {},
                }
                if (try self.message(net, a, i, msg)) break;
                if (inst.disconnected) {
                    i += 1;
                    break;
                }
            } else i += 1;
        }
        self.publishGeometry(a) catch |err| std.log.warn("screen notifications: {t}", .{err});
        self.flushActivity(a);
        return active;
    }

    fn residentIndex(self: *App, id: ?model.Id) ?usize {
        const expected = id orelse return null;
        for (self.instances[0..self.count], 0..) |inst, i| {
            if (!inst.closing and !inst.disconnected and is(&inst.id, &expected)) return i;
        }
        return null;
    }

    fn currentResidents(self: *App, a: Allocator) ![]const model.Active {
        const result = try a.alloc(model.Active, self.count);
        for (self.instances[0..self.count], result) |inst, *current| {
            current.* = .{
                .id = inst.id,
                .root = inst.g.root,
                .name = inst.g.name,
                .state = null,
                .wine_prefix = inst.wine_prefix,
                .replacement = if (inst.replacement) |pack| pack.path else "",
            };
            if (inst.closing or inst.disconnected) continue;
            const reply = inst.manage(a, .{ .kind = .query }) catch |err| {
                if (err == error.PackageBusy) {
                    current.busy = true;
                } else std.log.warn("Explorer state {s}: {t}", .{ inst.g.name, err });
                continue;
            };
            current.state = try relay.decode(management.State, a, reply);
        }
        return result;
    }

    fn updateQuery(ctx: *anyopaque, a: Allocator, owner: model.Id, event: t.Event) !Bytes {
        const self: *App = @ptrCast(@alignCast(ctx));
        const index = self.residentIndex(owner) orelse return error.GhostStopped;
        return self.instances[index].manage(a, .{ .kind = .update_query, .events = &.{event} });
    }

    fn moved(ctx: *anyopaque, from: Bytes, to: Bytes) !void {
        const self: *App = @ptrCast(@alignCast(ctx));
        try self.activity.move(self.gpa, from, to);
    }

    // Recheck after any modal prompt. An Explorer opened before a script
    // entered a restricted mode must not bypass the current menu policy.
    fn checkDialogue(ctx: *anyopaque, a: Allocator) !void {
        const self: *App = @ptrCast(@alignCast(ctx));
        const owner = self.manager.owner orelse return;
        const inst = self.instances[self.residentIndex(owner) orelse return error.GhostStopped];
        const mode = try inst.manage(a, .{ .kind = .query_dialogue_mode });
        if (mode.len != 0) return error.DialogueRestricted;
    }

    fn checkSelection(ctx: *anyopaque, a: Allocator, selected: []const *const model.Row) !void {
        try checkDialogue(ctx, a);
        const self: *App = @ptrCast(@alignCast(ctx));
        self.purgeCache();
        const active = try self.currentResidents(a);
        for (selected) |row| {
            try row.verify(self.io, a);
            try self.checkPackage(a, active, self.manager.kind.package(), row.entry.pack.path);
        }
    }

    fn checkPackage(self: *App, a: Allocator, active: []const model.Active, kind: n.Kind, path: Bytes) !void {
        if (model.protected(active, path)) return error.PackageInUse;
        switch (kind) {
            .plugin => {
                if ((try management.pluginSettings(self.io, a, self.base, path)).enabled) return error.PackageInUse;
                try self.unloadPlugin(a, path);
            },
            .language => if (model.contains(path, lang.currentDirectory())) return error.PackageInUse,
            .calendar_skin => if (library.samePath(self.manager.store.data.skin, path)) return error.PackageInUse,
            else => {},
        }
    }

    // An update can outlive a page and span several Ghost launches. Each
    // interpreter checks its current selection and installs the hold in one
    // serialized command, before the worker is allowed to touch any files.
    fn reserve(ctx: *anyopaque, a: Allocator, roots: []const Bytes) !void {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (roots.len == 0) return self.releasePackages(a);
        self.purgeCache();
        errdefer self.releasePackages(a);
        for (self.instances[0..self.count]) |inst| {
            _ = try inst.manage(a, .{ .kind = .reserve, .paths = roots });
        }
        self.reserved_packages = roots;
    }

    fn releasePackages(self: *App, a: Allocator) void {
        self.reserved_packages = &.{};
        for (self.instances[0..self.count]) |inst| {
            if (inst.disconnected or !inst.canResume()) continue;
            // Unlike ordinary Explorer commands, releasing an existing hold
            // must reach a resident even during a cancellable farewell.
            inst.send(a, .{ .kind = .explorer, .explorer = .{ .kind = .reserve } }) catch |err|
                std.log.warn("release {s}: {t}", .{ inst.g.name, err });
        }
    }

    fn unloadPlugin(self: *App, a: Allocator, path: Bytes) !void {
        self.purgeCache();
        for (self.instances[0..self.count]) |inst| {
            if (!inst.closing and !inst.disconnected) _ = try inst.manage(a, .{ .kind = .unload_plugin, .path = path });
        }
    }

    fn explorerError(self: *App, a: Allocator, err: anyerror) void {
        if (err == error.WinePrefixCancelled or err == error.TermsDeclined) return;
        const key: lang.Key = switch (err) {
            error.StaleSelection, error.GhostStopped, error.InstallConflict => .ex_stale,
            error.PackageInUse => .ex_protected,
            error.PackageBusy => .ex_busy,
            error.SettingsOpen => .ex_refresh_required,
            else => .ex_failed,
        };
        self.logs.host.trace().log(.err, .system, "explorer.failure", "{t}", .{err});
        std.log.warn("Explorer: {t}", .{err});
        if (!self.opts.headless) alert(std.fmt.allocPrint(a, "{s} ({t})", .{ lang.text(key), err }) catch lang.text(key));
    }

    fn chooseGhosts(self: *App) !void {
        var pool = Arena.init(self.gpa);
        defer pool.deinit();
        // The startup picker owns the profile lock and inbox, but must never
        // start SSTP, media monitoring or SHIORI until the user chooses Run.
        var net = Network.init(self.io, self.gpa, null, false, .off, null);
        defer net.shutdown();
        try self.manager.request(pool.allocator(), null, "ghost", true);
        while (self.manager.view != null and self.count == 0) {
            self.readers.reap();
            _ = pool.reset(.{ .retain_with_limit = 256 * 1024 });
            const a = pool.allocator();
            if (try self.guard.activated(self.io)) self.activated(a) catch |err| self.explorerError(a, err);
            try self.pumpGhostOptions(&net, a);
            try self.pumpExplorer(&net, a);
            if (self.manager.view != null and self.count == 0) try self.io.sleep(.fromMilliseconds(16), .awake);
        }
        self.manager.close();
        self.manager.startup = false;
    }

    fn selectFiles(self: *App, net: *Network, a: Allocator, language: bool, drop: Bytes) !void {
        const owner = self.manager.owner;
        if (language and self.settings_window != null) return error.SettingsOpen;
        var modal = Modal{ .app = self, .net = net };
        const dialog = self.beginResidentPrompt(if (self.residentIndex(owner)) |i| self.instances[i] else null);
        defer dialog.end();
        const selected = if (drop.len > 0) drop else blk: {
            const picked = try @import("ui/files.zig").choose(a, if (language) .language else .archive, 0, if (self.count == 0)
                .{ .context = null, .stop = null }
            else
                .{ .context = &modal, .stop = Modal.stop });
            if (modal.failure) |err| return err;
            break :blk picked orelse return;
        };
        if (self.quitting) return;
        if (language) {
            const result = lang.importFile(self.io, self.lifetime, self.base, selected);
            const code = switch (result) {
                .success => |code| code,
                .exists => return error.PathAlreadyExists,
                .invalid => return error.InvalidLanguage,
                else => return error.ImportFailed,
            };
            self.manager.kind = .language;
            self.manager.dirty = true;
            self.selectLanguage(a, code);
            return;
        }
        try checkDialogue(self, a);
        var archives: std.ArrayList(Bytes) = .empty;
        var it = std.mem.tokenizeScalar(u8, selected, 1);
        while (it.next()) |path| try archives.append(a, path);
        const receiver = if (owner == null and self.count == 0) null else self.instances[self.residentIndex(owner) orelse return error.GhostStopped];
        try self.dropped(a, receiver, archives.items);
    }

    fn selectLanguage(self: *App, a: Allocator, code: lang.Code) void {
        var draft = self.settings;
        draft.language = code;
        self.applySettings(a, .{ .apply = draft });
    }

    fn applyExplorer(self: *App, net: *Network, a: Allocator, effect: explorer.Effect) !void {
        const index = self.residentIndex(self.manager.owner);
        switch (effect) {
            .none => {},
            .refresh => self.manager.rescan = true,
            .removed_ghosts => |removed| try self.offerBalloons(a, removed, true),
            .settings => try self.openSettings(self.manager.owner, ""),
            .ghost_options => |pack| try self.openGhostOptions(a, pack),
            .install => |drop| try self.selectFiles(net, a, false, drop),
            .import_language => try self.selectFiles(net, a, true, ""),
            .language => |code| {
                if (self.settings_window != null) return error.SettingsOpen;
                self.selectLanguage(a, code);
            },
            .publish_roster => try self.publish(net, null),
            .unload => |path| try self.unloadPlugin(a, path),
            .schedule_begin => |event| {
                const inst = self.instances[self.residentIndex(self.manager.job.?.owner) orelse return];
                try inst.send(a, .{ .kind = .calendar_status, .event = event });
            },
            .schedule_post => |post| {
                const schedules = &self.manager.schedules;
                const inst = self.instances[self.residentIndex(schedules.owner) orelse return error.GhostStopped];
                try post.submit(self.io, a, schedules.generation, inst, Instance.send);
                @import("explorer/window.zig").calendarPosted();
            },
            .control => |command| {
                const inst = self.instances[index orelse return error.GhostStopped];
                _ = try inst.manage(a, command);
                self.manager.dirty = true;
            },
            .start => |paths| {
                for (paths) |path| {
                    const pack = remembered(self.inventory.ghosts, path) orelse return error.StaleSelection;
                    self.open(pack, .{}) catch |err| self.explorerError(a, err);
                }
                if (self.count == 0) return error.NoGhostStarted;
            },
            .call => |paths| {
                try checkDialogue(self, a);
                for (paths) |path| {
                    _ = try self.message(net, a, index orelse return error.GhostStopped, .{ .kind = .call_ghost, .target = path });
                }
            },
            .switch_ghost => |path| {
                try checkDialogue(self, a);
                _ = try self.message(net, a, index orelse return error.GhostStopped, .{ .kind = .switch_ghost, .target = path });
            },
        }
    }

    fn sendUpdates(self: *App, a: Allocator) !void {
        if (self.count == 0) return;
        const frame = try relay.encode(a, relay.Notice{ .kind = .update_results, .updates = self.manager.store.data.results });
        for (self.instances[0..self.count]) |peer| {
            if (peer.closing or peer.disconnected) continue;
            _ = peer.call(a, .signal, frame) catch |err| std.log.warn("update properties: {t}", .{err});
        }
    }

    fn invalidateCalendar(self: *App, a: Allocator) !void {
        const schedules = &self.manager.schedules;
        const pending = schedules.pending orelse return;
        const index = self.residentIndex(pending.owner) orelse return schedules.acknowledge(pending.owner, true);
        const cancel = schedules.invalidation() orelse return;
        try self.instances[index].send(a, cancel);
        schedules.pending.?.cancelling = true;
    }

    fn rejectUpdate(a: Allocator, inst: *Instance, req: *const package_update.Request, err: anyerror) !void {
        for (try req.failures(a, err)) |event| {
            inst.send(a, .{ .kind = .event, .event = event, .depth = 1 }) catch |failure| std.log.warn("update rejection: {t}", .{failure});
        }
    }

    fn explorerGuard(self: *App, owner: ?model.Id) explorer.Guard {
        return .{
            .context = self,
            .owner_name = if (self.residentIndex(owner)) |index| self.instances[index].g.name else "",
            .check = checkSelection,
            .check_dialogue = checkDialogue,
            .reserve = reserve,
            .update_query = updateQuery,
            .creating = creating,
            .moved = moved,
        };
    }

    fn startUpdate(self: *App, net: *Network, a: Allocator, pending: *const package_update.Pending) !void {
        const index = self.residentIndex(pending.owner) orelse return;
        if (self.manager.job != null) return error.PackageBusy;
        const inst = self.instances[index];
        const owner: model.Active = .{
            .id = inst.id,
            .name = inst.g.name,
            .root = inst.g.root,
            .state = try relay.decode(management.State, a, try inst.manage(a, .{ .kind = .query })),
        };
        const guard = self.explorerGuard(owner.id);
        const plan = try package_update.prepare(self.io, self.gpa, a, self.base, self.exe, owner, &pending.request, guard);
        errdefer plan.job.destroy();
        if (inst.permission_mode.decide(.update, .ghost) == .confirm) {
            const borrowed = self.manager.view != null;
            var view = self.manager.view orelse try @import("explorer/window.zig").Window.init(a, "");
            defer if (!borrowed) view.deinit();
            var modal = Modal{ .app = self, .net = net, .owner = owner.id };
            view.pulse = .{ .context = &modal, .stop = Modal.stop };
            const dialog = self.beginResidentPrompt(inst);
            defer dialog.end();
            try plan.confirm(a, view);
            if (modal.failure) |err| return err;
        }
        if (self.quitting or self.residentIndex(owner.id) == null) return error.GhostStopped;
        if (self.manager.job != null) return error.PackageBusy;
        // Consent pins the selection, not an assumption that the paths are
        // still idle. A live package can be compared but never swapped.
        if (!plan.check and !plan.job.options.test_only) {
            const active = try self.currentResidents(a);
            for (plan.job.packages) |*pkg| {
                if (pkg.rejected != null) continue;
                self.checkPackage(a, active, pkg.kind, pkg.path) catch |err| switch (err) {
                    error.PackageInUse => pkg.occupied = true,
                    else => pkg.rejected = err,
                };
            }
        }
        plan.job.trace = self.logs.host.begin();
        try plan.start(a, guard);
        self.manager.job = plan.job;
        self.manager.dirty = true;
    }

    fn startHeadline(self: *App, net: *Network, a: Allocator, pending: *sensing.Pending) !void {
        const index = self.residentIndex(pending.owner) orelse return;
        // Another Explorer confirmation may have started work while its
        // modal pump was queuing this request. Never overwrite a live job.
        if (self.manager.job != null) return error.PackageBusy;
        const job = try sensing.prepare(self.io, self.gpa, a, self.base, self.exe, pending.owner, pending.bytes[0..pending.len]);
        errdefer job.destroy();
        job.headline_depth = pending.depth;
        const sensor = try sensing.snapshot(job, self.instances[index].wine_prefix);
        pending.rss = sensor.rss;

        if (self.instances[index].permission_mode.decide(.headline, .ghost) == .confirm) {
            const borrowed = self.manager.view != null;
            var view = self.manager.view orelse try @import("explorer/window.zig").Window.init(a, "");
            defer if (!borrowed) view.deinit();
            var modal = Modal{ .app = self, .net = net, .owner = pending.owner };
            view.pulse = .{ .context = &modal, .stop = Modal.stop };
            const dialog = self.beginResidentPrompt(self.instances[index]);
            defer dialog.end();
            const accepted = try sensing.authorize(sensor, a, view);
            if (modal.failure) |err| return err;
            if (!accepted or self.quitting) return error.TermsDeclined;
        }
        // The modal pump may have stopped or replaced the requesting resident.
        const inst = self.instances[self.residentIndex(pending.owner) orelse return error.GhostStopped];
        _ = try inst.manage(a, .{ .kind = .headline, .headline_depth = pending.depth, .events = try headline.begin(a, sensor) });
        job.action = .{ .headline = sensor };
        job.trace = self.logs.host.begin();
        try job.start();
        self.manager.job = job;
        self.manager.dirty = true;
    }

    fn publication(self: *App, a: Allocator, job: *const jobs.Job, created: bool) !void {
        const inst = self.instances[self.residentIndex(job.owner) orelse return];
        for (try job.publicationEvents(a, created, inst.g.charset)) |event| {
            try inst.send(a, .{ .kind = .event, .event = event, .depth = job.asset_depth });
        }
    }

    fn creating(ctx: *anyopaque, a: Allocator, job: *const jobs.Job) !void {
        const self: *App = @ptrCast(@alignCast(ctx));
        if (self.quitting or (job.asset_slot == null and (!self.settings.developer or self.opts.headless))) return error.AccessDenied;
        try self.publication(a, job, false);
    }

    fn assetDone(self: *App, a: Allocator, owner: ?model.Id, slot: u32, result: Bytes) void {
        const inst = self.instances[self.residentIndex(owner) orelse return];
        inst.send(a, .{ .kind = .asset_done, .scope = slot, .target = result }) catch |err| std.log.warn("asset result: {t}", .{err});
    }

    fn pumpAssets(self: *App, net: *Network, a: Allocator) !void {
        if (self.manager.job != null) return;
        for (self.instances[0..self.count]) |inst| {
            if (inst.closing or inst.disconnected) continue;
            const item = inst.asset_queue.take() orelse continue;
            defer self.gpa.free(item.payload);
            const id = inst.id;
            var started = false;
            defer if (!started) self.assetDone(a, id, item.slot, "");
            const confirm = item.depth == 0 or inst.permission_mode.decide(.export_assets, .ghost) != .allow;
            if (confirm and (!self.settings.developer or self.opts.headless)) return;
            var modal = Modal{ .app = self, .net = net, .owner = id };
            const candidate = blk: {
                const dialog = if (self.opts.headless) null else self.beginResidentPrompt(inst);
                defer if (dialog) |guard| guard.end();
                break :blk try asset_request.confirm(&self.manager, a, id, .{ .name = inst.g.name, .path = inst.g.root }, self.inventory.ghosts, item, .{ .context = &modal, .stop = Modal.stop }, confirm);
            };
            defer if (!started) {
                if (candidate) |job| job.destroy();
            };
            if (modal.failure) |err| return err;
            const job = candidate orelse return;
            if (self.quitting or (confirm and !self.settings.developer)) return;
            const current = self.instances[self.residentIndex(id) orelse return];
            try current.send(a, .{ .kind = .asset_ready, .scope = item.slot });
            try creating(self, a, job);
            job.trace = self.logs.host.begin();
            try job.start();
            started = true;
            self.manager.job = job;
            self.manager.dirty = true;
            return;
        }
    }

    fn completed(self: *App, a: Allocator, job: *jobs.Job) !void {
        job.join();
        self.manager.job = null;
        if (self.reserved_packages.len != 0) self.releasePackages(a);
        defer job.destroy();
        if (job.action == .create) self.publication(a, job, true) catch |err| std.log.warn("publication event: {t}", .{err});
        if (job.asset_slot) |slot| {
            var buf: [24]u8 = undefined;
            const result = if (job.action == .dump and job.failure == null)
                std.fmt.bufPrint(&buf, "{d}", .{job.results[0].count}) catch unreachable
            else
                "";
            self.assetDone(a, job.owner, slot, result);
        }
        self.manager.finish(a, job) catch |err| self.explorerError(a, err);
        // Revoke the old credit before a synchronous sensor status can
        // wake the interpreter and resume an obsolete appointment.
        try self.invalidateCalendar(a);
        if (job.action == .check or job.action == .update) try self.sendUpdates(a);
        const inst = self.instances[self.residentIndex(job.owner) orelse return];
        switch (job.action) {
            .calendar => try inst.send(a, .{ .kind = .calendar_status, .event = try job.calendarResult(a) }),
            .headline => |sensor| {
                if (job.failure) |err| {
                    _ = try inst.manage(a, .{ .kind = .headline, .headline_depth = job.headline_depth, .events = try headline.failure(a, sensor.rss, err) });
                } else {
                    var speech = job.speech.?;
                    speech.headline_source = .{ .name = sensor.name, .path = sensor.root };
                    try inst.deliverHeadline(a, sensor, speech, job.headline_result.?);
                }
            },
            else => {},
        }
    }

    fn forwardUpdate(self: *App, a: Allocator, job: *jobs.Job) void {
        const event = job.progress.peek() orelse return;
        // The window can close, but a replacement resident must never
        // receive the original owner's selection.
        if (self.quitting) return job.progress.close(self.io);
        const index = self.residentIndex(job.owner) orelse return job.progress.close(self.io);
        self.instances[index].send(a, .{
            .kind = .event,
            .event = event,
            .depth = @intFromBool(job.options.source != .explorer),
        }) catch |err| {
            // Only Messenger's refusal guarantees no dispatch. Leave the
            // worker holding this one record until the next pump.
            if (err == error.PackageBusy) return;
            std.log.warn("update event {s}: {t}", .{ event.id, err });
        };
        job.progress.release(self.io);
    }

    fn pumpExplorer(self: *App, net: *Network, a: Allocator) !void {
        const manager = &self.manager;
        var modal = Modal{ .app = self, .net = net, .owner = manager.owner };
        if (manager.view) |*view| {
            if (self.count > 0) view.pulse = .{ .context = &modal, .stop = Modal.menuStop };
        }
        defer if (modal.menu_prompt) |dialog| dialog.end();
        defer if (manager.view) |*view| {
            view.pulse = .{ .context = null, .stop = null };
        };
        if (manager.job) |job| {
            if (job.done.load(.acquire)) {
                self.completed(a, job) catch |err| self.explorerError(a, err);
            } else self.forwardUpdate(a, job);
        }
        if (manager.rescan) {
            manager.rescan = false;
            try self.refresh(a, .{ .items = &.{} });
            try lang.rescan(self.io, self.lifetime, self.exe, self.base);
        }
        try self.invalidateCalendar(a);
        try manager.pumpCalendar(a);
        const schedules = &manager.schedules;
        if (self.residentIndex(schedules.owner)) |index| {
            const inst = self.instances[index];
            if (try schedules.dispatch(a, Io.Clock.real.now(self.io).toSeconds())) |notice| {
                inst.send(a, notice) catch |err| {
                    schedules.acknowledge(inst.id, true);
                    return err;
                };
            }
        }
        // Present any already-requested Explorer before entering consent:
        // only a subsequent raise should cancel the modal on its next pulse.
        if (manager.view != null and manager.dirty) {
            const active = try self.currentResidents(manager.beginPage());
            manager.draw(a, active, self.settings.developer, self.inventory.ghosts) catch |err| {
                manager.close();
                return err;
            };
        }
        if (self.pending_update) |*pending| {
            defer {
                pending.memory.deinit();
                self.pending_update = null;
            }
            self.startUpdate(net, a, pending) catch |err| {
                const inst = self.instances[self.residentIndex(pending.owner) orelse return];
                try rejectUpdate(a, inst, &pending.request, err);
            };
            return;
        }
        if (self.pending_headline) |*pending| {
            defer self.pending_headline = null;
            self.startHeadline(net, a, pending) catch |err| {
                const inst = self.instances[self.residentIndex(pending.owner) orelse return];
                _ = try inst.manage(a, .{ .kind = .headline, .headline_depth = pending.depth, .events = try headline.failure(a, pending.rss, err) });
            };
            return;
        }
        if (!manager.visible()) return;
        modal.owner = manager.owner;
        const had_results = manager.store.data.results.len != 0;
        const pending = manager.poll(a, self.explorerGuard(manager.owner)) catch |err| {
            manager.dirty = true;
            if (err == error.DialogUnavailable) manager.close();
            self.explorerError(a, err);
            return;
        };
        if (modal.failure) |err| return err;
        if (had_results and manager.store.data.results.len == 0) try self.sendUpdates(a);
        try self.invalidateCalendar(a);
        const request = pending orelse return;
        self.applyExplorer(net, a, request.effect) catch |err| {
            manager.dirty = true;
            self.explorerError(a, err);
            return;
        };
        if (request.close_after) manager.close();
    }

    fn dialogResult(self: *App, a: Allocator, item: *const dialogs.Entry, selection: dialogs.Selection) !void {
        if (self.quitting) return;
        const inst = self.instances[self.residentIndex(item.owner) orelse return];
        const reply = try relay.dialogResult(a, item, selection, inst.g.charset);
        if (reply.event.?.refs.len == 3 and item.command.kind != .color) {
            const path = reply.event.?.refs[2].?;
            const dir = if (item.command.kind == .folder) path else std.fs.path.dirname(path) orelse "";
            const saved = try self.gpa.dupe(u8, dir);
            if (inst.dialog_dir) |old| self.gpa.free(old);
            inst.dialog_dir = saved;
        }
        // Never use deliver(): a path is private to this instance, not its
        // name, a later incarnation of the same package, or a peer.
        inst.send(a, reply) catch |err| std.log.warn("system dialog event: {t}", .{err});
    }

    fn addressResult(self: *App, a: Allocator, owner: model.Id, scope: u32, selection: ?Bytes) !void {
        if (self.quitting or self.opts.headless) return;
        const inst = self.instances[self.residentIndex(owner) orelse return];
        const url = std.mem.trim(u8, selection orelse return, " \t");
        // Never fall back to a file, association or OnTextDrop on bad input.
        _ = requests.parse(&.{ "url", url }) catch return error.InvalidUrl;
        try inst.send(a, .{ .kind = .address_result, .scope = scope, .target = url });
    }

    fn pumpAddressBar(self: *App, net: *Network, a: Allocator, comptime show: anytype) !void {
        if (ui == void) return;
        for (self.instances[0..self.count]) |inst| {
            const address = inst.address_bar orelse continue;
            inst.address_bar = null;
            if (inst.closing or inst.disconnected) continue;
            // The pulse may retire this resident. Keep only value data and
            // re-resolve the original instance ID, never the slot or name.
            const owner = inst.id;
            var modal = Modal{ .app = self, .net = net, .owner = owner };
            const selection = blk: {
                const dialog = self.beginResidentPrompt(inst);
                defer dialog.end();
                break :blk try show(a, address, .{ .context = &modal, .stop = Modal.stop });
            };
            if (modal.failure) |err| return err;
            return self.addressResult(a, owner, address.scope, selection);
        }
    }

    fn pumpDialog(self: *App, net: *Network, a: Allocator) !void {
        if (ui == void) return;
        var item = self.pickers.take() orelse return;
        defer item.deinit();
        const index = self.residentIndex(item.owner) orelse return;
        const previous = self.instances[index].dialog_dir orelse "";
        var modal = Modal{ .app = self, .net = net };
        const selection: dialogs.Selection = blk: {
            self.pickers.active = &item;
            defer self.pickers.active = null;
            const dialog = self.beginResidentPrompt(self.instances[index]);
            defer dialog.end();
            break :blk @import("ui/files.zig").system(a, item.command, previous, .{ .context = &modal, .stop = Modal.stop }) catch |err| {
                std.log.warn("system dialog: {t}", .{err});
                break :blk .cancel;
            };
        };
        if (modal.failure) |err| return err;
        try self.dialogResult(a, &item, selection);
    }

    fn sendMessage(self: *App, a: Allocator, draft: chat.Message) !void {
        if (self.quitting or self.opts.headless) return error.GhostStopped;
        if (self.chat_pending != null) return error.MessengerBusy;
        const inst = self.instances[self.residentIndex(draft.id) orelse return error.GhostStopped];
        try messenger.validate(draft.body);
        try @import("charset.zig").check(draft.body, inst.g.charset);
        self.chat_serial = try std.math.add(u64, self.chat_serial, 1);
        // The resident pipe reader acknowledges ownership only. Never wait
        // here for the interpreter, resolve by name, or retry a failed send.
        try inst.send(a, .{ .kind = .messenger_send, .chat_request = .{ .serial = self.chat_serial, .body = draft.body } });
        self.chat_pending = .{ .id = draft.id, .serial = self.chat_serial, .expires = relay.time(self.io) +| messenger.max_wait_ms };
    }

    fn messageFailure(self: *App, now: u64) ?anyerror {
        const pending = self.chat_pending orelse return null;
        if (self.quitting or self.residentIndex(pending.id) == null) return error.GhostStopped;
        if (now >= pending.expires) return error.Timeout;
        return null;
    }

    fn acceptMessage(self: *App, inst: *Instance, serial: u64, now: u64) bool {
        const pending = self.chat_pending orelse return false;
        if (pending.serial != serial or !is(&pending.id, &inst.id) or self.messageFailure(now) != null) return false;
        self.chat_pending = null;
        return true;
    }

    fn closeMessenger(self: *App) void {
        self.chat_pending = null;
        if (self.chat) |*window| window.deinit();
        self.chat = null;
    }

    fn pumpMessenger(self: *App, a: Allocator) !void {
        if (ui == void) return;
        const show = self.residentIndex(self.chat_request) != null;
        self.chat_request = null;
        if (show and self.chat == null) self.chat = try chat.Window.open();
        const window = if (self.chat) |*view| view else return;
        if (self.chat_pending != null) {
            if (self.messageFailure(relay.time(self.io))) |err| {
                self.chat_pending = null;
                try window.result(err);
            }
        }
        var rows: [max_ghosts]chat.Recipient = undefined;
        var count: usize = 0;
        for (self.instances[0..self.count]) |inst| {
            if (inst.closing or inst.disconnected) continue;
            rows[count] = .{ .id = inst.id, .name = inst.g.name, .root = inst.g.root };
            count += 1;
        }
        switch (try window.poll(a, rows[0..count])) {
            .idle => if (show) window.present(),
            .close => self.closeMessenger(),
            .send => |draft| self.sendMessage(a, draft) catch |err| try window.result(err),
        }
    }

    fn windowsVisible(self: *App) bool {
        if (self.logs.view != null or self.settings_window != null or self.ghost_window != null or self.chat != null or self.manager.visible() or
            self.readers.count != 0 or self.ghost_usage.visible() or self.balloon_usage.visible()) return true;
        for (self.instances[0..self.count]) |inst| if (inst.ai_graph.visible() or inst.inspector != null) return true;
        return false;
    }

    fn pumpStatistics(self: *App, a: Allocator) void {
        for (self.instances[0..self.count]) |inst| {
            if (inst.closing or inst.disconnected) {
                inst.ai_graph.close();
                continue;
            }
            const command = inst.ai_graph.pumpAi(self.gpa, a, inst.g.name) catch |err| {
                std.log.warn("AI graph: {t}", .{err});
                continue;
            };
            if (command) |msg| inst.send(a, msg) catch |err| {
                inst.ai_graph.abort();
                std.log.warn("AI graph request: {t}", .{err});
            };
        }
        self.ghost_usage.pumpUsage(a, .ghost, &self.activity, self.io) catch |err| std.log.warn("Ghost usage: {t}", .{err});
        self.balloon_usage.pumpUsage(a, .balloon, &self.activity, self.io) catch |err| std.log.warn("Balloon usage: {t}", .{err});
    }

    // A pulse may remove the requester, replace it or shut down the profile.
    // Never keep an Instance pointer across the modal loop or re-enter it
    // from service(). At most one pending prompt per running Ghost.
    fn pumpTerms(self: *App, net: *Network, a: Allocator, comptime show: anytype) !void {
        if (SettingsWindow == void or self.opts.headless) return;
        for (self.instances[0..self.count]) |inst| {
            if (!inst.terms_pending or inst.closing or inst.disconnected) continue;
            inst.terms_pending = false;
            var modal = Modal{ .app = self, .net = net, .prompt_owner = inst.id };
            const dialog = self.beginResidentPrompt(inst);
            defer dialog.end();
            const response = show(self.io, a, .{ .name = inst.g.name, .path = inst.g.root }, .{ .context = &modal, .stop = Modal.stop }) catch |err| {
                std.log.warn("Ghost terms: {t}", .{err});
                return;
            };
            if (modal.failure) |err| return err;
            if (self.quitting) return;
            const i = self.residentIndex(modal.prompt_owner) orelse return;
            self.instances[i].terms_pending = false;
            if (response) |event| self.instances[i].send(a, .{ .kind = .event, .event = event }) catch |err| std.log.warn("Ghost terms event: {t}", .{err});
            return;
        }
    }

    const RecentConsent = struct {
        modal: *Modal,

        fn active(self: RecentConsent) bool {
            const app = self.modal.app;
            return self.modal.failure == null and !app.quitting and app.residentIndex(self.modal.prompt_owner) != null;
        }

        pub fn confirm(self: RecentConsent, a: Allocator, key: lang.Key, details: Bytes) !bool {
            if (!self.active()) return false;
            const wx = @import("ui/wx.zig");
            const api = try wx.get();
            const labels = wx.c.YasspWxTerms{
                .title = "YASSP",
                .heading = lang.text(key).ptr,
                .decline = lang.text(.cancel).ptr,
                .accept = lang.text(.ok).ptr,
                .missing_title = "YASSP",
                .missing = lang.text(.ex_unavailable).ptr,
            };
            if (is(lang.text(.cancel), lang.text(.ok))) return false;
            const app = self.modal.app;
            const dialog = app.beginResidentPrompt(app.instances[app.residentIndex(self.modal.prompt_owner) orelse return false]);
            defer dialog.end();
            if (api.ghost_terms.?(&labels, details.ptr, details.len, .{ .context = self.modal, .stop = Modal.stop }) != 1 or !self.active()) return false;
            const owner = app.instances[app.residentIndex(self.modal.prompt_owner) orelse return false];
            return (try owner.manage(a, .{ .kind = .query_dialogue_mode })).len == 0;
        }
    };

    fn pumpRecent(self: *App, net: *Network, a: Allocator) !void {
        for (self.instances[0..self.count]) |inst| {
            var request = inst.recent orelse continue;
            inst.recent = null;
            defer request.memory.deinit();
            var modal = Modal{ .app = self, .net = net, .prompt_owner = request.owner };
            const consent = RecentConsent{ .modal = &modal };
            if (!consent.active()) return;
            const result = request.authorize(a, &self.manager, inst.g.name, inst.wine_prefix, consent);
            if (modal.failure) |err| return err;
            const cmd = (result catch |err| {
                self.explorerError(a, err);
                return;
            }) orelse return;
            // service() inside the modal may have retired the original owner.
            const index = self.residentIndex(request.owner) orelse return;
            _ = self.instances[index].manage(a, cmd) catch |err| return self.explorerError(a, err);
            return;
        }
    }

    fn pumpDiagnostics(self: *App, net: *Network, a: Allocator) !void {
        if (ui == void or self.opts.headless) return;
        const owner = self.diagnostics_owner orelse return;
        self.diagnostics_owner = null;
        const index = self.residentIndex(owner) orelse return;
        const diagnostics = @import("ui/diagnostics.zig");
        var modal = Modal{ .app = self, .net = net, .prompt_owner = owner };
        const dialog = self.beginResidentPrompt(self.instances[index]);
        defer dialog.end();
        const path = diagnostics.prompt(a, .{ .context = &modal, .stop = Modal.stop }) catch |err| {
            if (modal.failure) |failure| return failure;
            std.log.warn("diagnostics dialog: {t}", .{err});
            return;
        };
        if (modal.failure) |failure| return failure;
        if (self.quitting or self.residentIndex(owner) == null) return;
        diagnostics.save(self.io, path orelse return) catch alert(lang.text(.system_info_failed));
    }

    fn pumpVoice(self: *App, net: *Network, a: Allocator) !void {
        if (ui == void or self.opts.headless) return;
        if (self.voice.job) |job| {
            const index = self.residentIndex(job.owner);
            if (try self.voice.poll(a, index != null)) |notice|
                self.instances[index.?].send(a, notice) catch |err| std.log.warn("voice callback: {t}", .{err});
        }
        if (self.voice.warning) |key| {
            self.voice.warning = null;
            alert(lang.text(key));
        }
        const prompt = self.voice.begin() orelse return;
        defer self.voice.end();
        const source = self.instances[self.residentIndex(prompt.owner) orelse return];
        var modal = Modal{ .app = self, .net = net, .prompt_owner = prompt.owner };
        const dialog = self.beginResidentPrompt(source);
        defer dialog.end();
        const path = prompt.consent(a, source.g.name, .{ .context = &modal, .stop = Modal.stop }) catch |err| {
            if (modal.failure) |failure| return failure;
            std.log.warn("voice consent: {t}", .{err});
            return;
        };
        if (modal.failure) |failure| return failure;
        // The dialog ran the service loop: the old instance may be gone.
        if (path == null or self.quitting or !self.voice.reserved(prompt)) return;
        const inst = self.instances[self.residentIndex(prompt.owner) orelse return];
        if (prompt.recognize) {
            self.voice.job = @import("voice.zig").Recognition.start(self.io, self.gpa, self.exe, path.?, inst.id, prompt.scope) catch {
                self.voice.warning = .voice_recognition_failed;
                return;
            };
        } else inst.send(a, .{ .kind = .voice_enable }) catch |err| std.log.warn("voice enable: {t}", .{err});
    }

    fn pumpUpgrade(self: *App, net: *Network, a: Allocator) !void {
        const request = self.pending_upgrade orelse return;
        // Keep the slot occupied throughout the nested wx loop. No other
        // resident can replace the owner or queue a second prompt on decline.
        defer self.pending_upgrade = null;
        if (ui == void or relay.time(self.io) >= request.expires) return;
        const index = self.residentIndex(request.owner) orelse return;
        defer self.upgrade_retry_at = relay.time(self.io) +| 30_000;
        if (self.manager.job != null) return error.PackageBusy;
        const borrowed = self.manager.view != null;
        var view = self.manager.view orelse try @import("explorer/window.zig").Window.init(a, "");
        defer if (!borrowed) view.deinit();
        const deadline = relay.time(self.io) +| 15 * 60 * 1000;
        var modal = Modal{ .app = self, .net = net, .owner = request.owner, .deadline = deadline };
        view.pulse = .{ .context = &modal, .stop = Modal.stop };
        const ready = blk: {
            const dialog = self.beginResidentPrompt(self.instances[index]);
            defer dialog.end();
            break :blk try upgrade.offer(a, upgrade.current, view);
        };
        if (modal.failure) |err| return err;
        if (!ready or self.quitting or self.manager.job != null or self.residentIndex(request.owner) == null or relay.time(self.io) >= deadline) return;
        net.shutdown();
        self.finishAll(a, request.scope, request.menu_scope, .upgrade);
    }

    fn tickTrays(self: *App, a: Allocator) !void {
        for (self.instances[0..self.count]) |inst| {
            if (inst.closing or inst.disconnected) continue;
            const tray = if (inst.tray) |*view| view else continue;
            const event = try tray.tick(self.io, a) orelse continue;
            // Reply to this very pipe, never broadcast the callback or
            // follow a replacement into the same slot.
            inst.send(a, event) catch |err| std.log.warn("tray callback: {t}", .{err});
        }
    }

    fn pumpTrayInput(self: *App, net: *Network, a: Allocator) !void {
        for (self.instances[0..self.count]) |inst| {
            if (inst.closing or inst.disconnected) continue;
            const tray = if (inst.tray) |*view| view else continue;
            var modal = Modal{ .app = self, .net = net, .owner = inst.id };
            const selected = blk: {
                defer if (modal.menu_prompt) |dialog| dialog.end();
                break :blk tray.input(.{ .context = &modal, .stop = Modal.menuStop });
            };
            // The menu may have outlived its Instance. Discard stale selections
            // and stop iterating a roster that the modal pulse could change.
            if (modal.failure) |err| return err;
            if (self.quitting) return;
            if (selected) |action| {
                const i = self.residentIndex(modal.owner) orelse return;
                if (action.kind == .activate) {
                    self.instances[i].send(a, action) catch |err| std.log.warn("tray activation: {t}", .{err});
                } else {
                    _ = try self.message(net, a, i, action);
                }
                return;
            }
            if (modal.menu_prompt != null) return;
        }
    }

    fn idleDelay(self: *App) i64 {
        if (self.quitting) return 70;
        var next: u64 = std.math.maxInt(u64);
        for (self.instances[0..self.count]) |inst| {
            if (inst.closing or inst.disconnected) continue;
            if (inst.tray) |*tray| next = @min(next, tray.animation.next orelse continue);
        }
        return if (next == std.math.maxInt(u64)) 70 else @intCast(@min(70, next -| relay.time(self.io)));
    }

    fn pumpWindows(self: *App, net: *Network, a: Allocator) !void {
        // Settings, Ghost options and Explorer already pump wx. Standalone
        // readers, charts and inspectors share one bounded pump.
        if (ui != void and self.settings_window == null and self.ghost_window == null and self.chat == null and !self.manager.visible()) ui.wx.idle();
        self.readers.reap();
        try self.pumpTerms(net, a, documents.prompt);
        if (self.quitting or self.count == 0) return;
        if (!self.opts.headless) try self.pumpRecent(net, a);
        if (self.quitting or self.count == 0) return;
        try self.pumpDiagnostics(net, a);
        if (self.quitting or self.count == 0) return;
        try self.pumpSettings(net, a);
        if (!self.quitting) try self.pumpGhostOptions(net, a);
        if (!self.quitting and self.count != 0 and !self.opts.headless) {
            if (self.settings.developer) {
                self.pumpInspectors(a);
                if (self.logs.view != null) {
                    var modal = Modal{ .app = self, .net = net };
                    if (self.logs.pump(a, .{ .context = &modal, .stop = Modal.stop })) self.publishLogging(a);
                    if (modal.failure) |err| return err;
                    if (self.quitting or self.count == 0) return;
                }
            }
            self.pumpStatistics(a);
        }
        if (!self.quitting and self.count != 0 and (!self.opts.headless or self.manager.job != null or self.pending_update != null or self.pending_headline != null or self.manager.rescan))
            self.pumpExplorer(net, a) catch |err| self.explorerError(a, err);
        if (!self.quitting and self.count != 0)
            self.pumpAssets(net, a) catch |err| self.explorerError(a, err);
        if (!self.quitting and self.count != 0 and !self.opts.headless)
            self.pumpAddressBar(net, a, @import("ui/files.zig").addressBar) catch |err| switch (err) {
                error.InvalidUrl => alert(lang.text(.address_invalid)),
                else => self.explorerError(a, err),
            };
        if (!self.quitting and self.count != 0 and !self.opts.headless and (self.chat != null or self.chat_request != null))
            self.pumpMessenger(a) catch |err| {
                self.closeMessenger();
                std.log.warn("messenger: {t}", .{err});
                alert(lang.text(.messenger_unavailable));
            };
        if (!self.quitting and self.count != 0 and !self.opts.headless) try self.pumpDialog(net, a);
        if (!self.quitting and self.count != 0 and !self.opts.headless)
            self.pumpUpgrade(net, a) catch |err| switch (err) {
                error.OpenFailed => alert(lang.text(.link_failed)),
                error.PackageBusy, error.DialogUnavailable => self.explorerError(a, err),
                else => return err,
            };
        if (!self.quitting and !self.opts.headless) {
            try self.tickTrays(a);
            try self.pumpTrayInput(net, a);
        }
    }

    fn drive(self: *App) !void {
        var pool = Arena.init(self.gpa);
        defer pool.deinit();
        var net = Network.init(self.io, self.gpa, self.opts.port, self.opts.headless, self.opts.direct, self.opts.limit);
        net.profile = self.base;
        defer net.shutdown();
        try self.publish(&net, null);
        try self.sendPeers(pool.allocator());
        if (self.opts.log_window) try self.logs.open();
        self.configureMedia();
        defer self.monitor.close(self.io);
        defer self.relations.deinit(self.gpa);
        defer self.ghost_usage.close();
        defer self.balloon_usage.close();
        defer self.voice.deinit();
        for (self.instances[0..self.count]) |inst| inst.status_cursor.startup = true;
        defer self.closeSettings();
        defer if (self.download) |job| job.destroy();
        defer self.closeMessenger();
        while (self.count > 0) {
            _ = pool.reset(.{ .retain_with_limit = 256 * 1024 });
            const a = pool.allocator();
            const active = try self.service(&net, a);
            self.logs.collect(a);
            self.finishDownload(a) catch |err| std.log.warn("download: {t}", .{err});
            if (self.count == 0) break;
            if (!self.quitting) try self.pumpVoice(&net, a);
            if (self.count == 0) break;
            if (!self.quitting) try self.pumpWindows(&net, a);
            if (self.count == 0) break;
            if (self.quitting) {
                self.closeSettings();
            } else {
                if (windows) try self.systemStatus(a);
                try self.playback(a);
            }
            if (!active) {
                if (!self.windowsVisible() or self.quitting) {
                    try self.io.sleep(.fromMilliseconds(self.idleDelay()), .awake);
                } else {
                    // Keep UI latency independent of the cross-process polling rate.
                    for (0..4) |_| {
                        try self.io.sleep(.fromMilliseconds(16), .awake);
                        if (!self.windowsVisible() or self.quitting or self.count == 0) break;
                        try self.pumpWindows(&net, a);
                    }
                }
            }
        }
    }
};

test "package update retains a busy Messenger event only until admission or owner loss" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var inst: Instance = undefined;
    inst.io = io;
    inst.closing = false;
    inst.disconnected = false;
    var app: App = undefined;
    app.io = io;
    app.count = 1;
    app.instances[0] = &inst;

    for ([_]enum { admitted, failed, replaced, shutdown }{ .admitted, .failed, .replaced, .shutdown }) |outcome| {
        const input = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        defer for (input) |fd| Io.Threaded.closeFd(fd);
        const output = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
        defer for (output) |fd| Io.Threaded.closeFd(fd);
        const receiver: Io.File = .{ .handle = input[0], .flags = .{ .nonblocking = false } };
        const sender: Io.File = .{ .handle = output[1], .flags = .{ .nonblocking = false } };
        inst.client = .{ .child = undefined, .allocator = gpa, .ready = "", .ghost = true };
        inst.client.child.stdin = .{ .handle = input[1], .flags = .{ .nonblocking = false } };
        inst.client.child.stdout = .{ .handle = output[0], .flags = .{ .nonblocking = false } };
        inst.id = @splat('a');
        app.quitting = false;
        const job = try jobs.Job.prepare(io, gpa, "", "", inst.id, "Owner", .ghost, &.{});
        defer job.destroy();
        job.options.source = .script;
        job.progress = .{
            .state = .init(.ready),
            .event = .{ .id = "OnUpdateComplete", .refs = &.{"changed"}, .external = true, .update_talk = true },
        };
        try ipc.send(io, sender, .failure, "PackageBusy");
        app.forwardUpdate(a, job);
        try std.testing.expect(job.progress.peek() != null and !job.progress.consumed.isSet());
        if (outcome == .replaced) inst.id = @splat('b');
        if (outcome == .shutdown) app.quitting = true;
        if (outcome == .failed) try ipc.send(io, sender, .failure, "InvalidShioriResponse");
        // Spare replies and a trailing marker turn a duplicate or missing
        // dispatch into a failed assertion instead of a blocked pipe.
        try ipc.send(io, sender, .response, "");
        try ipc.send(io, sender, .response, "");
        app.forwardUpdate(a, job);
        try std.testing.expect(job.progress.peek() == null and job.progress.consumed.isSet());
        app.forwardUpdate(a, job);
        try ipc.send(io, inst.client.child.stdin.?, .poll, "");
        const first = try relay.decode(relay.Notice, a, (try ipc.receive(io, a, receiver)).?.payload);
        try std.testing.expectEqual(.event, first.kind);
        try std.testing.expectEqual(1, first.depth);
        try std.testing.expectEqualStrings("OnUpdateComplete", first.event.?.id);
        try std.testing.expect(first.event.?.update_talk);
        if (outcome == .replaced or outcome == .shutdown) {
            try std.testing.expect(job.progress.state.load(.acquire) == .closed);
        } else {
            const retry = try relay.decode(relay.Notice, a, (try ipc.receive(io, a, receiver)).?.payload);
            try std.testing.expectEqualDeep(first, retry);
            try std.testing.expect(job.progress.state.load(.acquire) == .empty);
        }
        try std.testing.expectEqual(.poll, (try ipc.receive(io, a, receiver)).?.kind);
    }
}

fn announce(a: Allocator, enabled: bool, base: Bytes, err: anyerror) void {
    const heading = lang.text(if (err == error.NoGhostStarted) .no_ghost else .startup_failed);
    const text = std.fmt.allocPrint(a, "{s} ({t})\n\n{s}: {s}/ghost/<name>/ghost/master/descript.txt\n{s}: {s}/balloon/<name>/descript.txt", .{ heading, err, lang.text(.ghost_path), base, lang.text(.balloon_path), base }) catch return;
    std.log.err("{s}", .{text});
    if (enabled) alert(text);
}

fn alert(text: Bytes) void {
    if (ui != void) ui.dialogs.alert(text);
}

test "temporary Ghost expiry stops the listener only after the last resident accepts close" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var net = Network.init(io, gpa, null, false, .off, null);
    defer net.shutdown();
    const input = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (input) |fd| Io.Threaded.closeFd(fd);
    const output = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (output) |fd| Io.Threaded.closeFd(fd);
    const sender: Io.File = .{ .handle = output[1], .flags = .{ .nonblocking = false } };
    const receiver: Io.File = .{ .handle = input[0], .flags = .{ .nonblocking = false } };
    var app: App = undefined;
    app.io = io;
    app.pickers = .{};
    app.quitting = false;
    var pair: [2]Instance = undefined;
    for (&pair, 0..) |*inst, i| {
        app.instances[i] = inst;
        inst.io = io;
        inst.id = @splat(@intCast('a' + i));
        inst.temporary = true;
        inst.closing = false;
        inst.disconnected = false;
        inst.pad = .{};
        inst.prompt = .none;
        inst.address_bar = null;
        inst.client = .{ .child = undefined, .allocator = gpa, .ready = "", .ghost = true };
        inst.client.child.stdin = .{ .handle = input[1], .flags = .{ .nonblocking = false } };
        inst.client.child.stdout = .{ .handle = output[0], .flags = .{ .nonblocking = false } };
    }
    app.count = 2;
    try ipc.send(io, sender, .response, "closing");
    _ = try app.message(&net, a, 1, .{ .kind = .temporary_idle });
    const first = try relay.decode(relay.Notice, a, (try ipc.receive(io, a, receiver)).?.payload);
    try std.testing.expect(first.idle_last != true and pair[1].closing and !pair[0].closing);
    try std.testing.expect(!app.quitting and !net.stop.load(.acquire));

    app.count = 1;
    try ipc.send(io, sender, .response, "");
    _ = try app.message(&net, a, 0, .{ .kind = .temporary_idle });
    try std.testing.expect(!pair[0].closing and !app.quitting and !net.stop.load(.acquire));
    _ = try ipc.receive(io, a, receiver);
    try ipc.send(io, sender, .response, "closing");
    _ = try app.message(&net, a, 0, .{ .kind = .temporary_idle });
    const last = try relay.decode(relay.Notice, a, (try ipc.receive(io, a, receiver)).?.payload);
    try std.testing.expect(last.idle_last == true and pair[0].closing);
    try std.testing.expect(app.quitting and net.stop.load(.acquire));
}

test "temporary Ghost prompt activity follows only the original resident through cancellation and slot reuse" {
    if (ui == void) return error.SkipZigTest;
    const Dialog = struct {
        fn decline(_: Io, _: Allocator, _: t.Pack, pulse: @import("ui/wx.zig").Pulse) !?t.Event {
            const modal: *App.Modal = @ptrCast(@alignCast(pulse.context.?));
            const app = modal.app;
            const original = app.instances[0];
            const peer = app.instances[1];
            if (app.idleReply(original, 61000).idle_allowed != false or app.idleReply(peer, 61000).idle_allowed != true)
                modal.failure = error.WrongPromptOwner;
            app.instances[0] = peer;
            app.instances[1] = original;
            return null;
        }

        fn cancel(_: Allocator, _: relay.AddressBar, pulse: @import("ui/wx.zig").Pulse) !?Bytes {
            const modal: *App.Modal = @ptrCast(@alignCast(pulse.context.?));
            const app = modal.app;
            const original = app.instances[0];
            const peer = app.instances[1];
            try std.testing.expect(app.idleReply(original, 54000).idle_allowed == false);
            try std.testing.expect(app.idleReply(peer, 54000).idle_allowed == true);
            // A nested consent can finish at a new index while the outer
            // dialog is still active. Its dismissal must not release both.
            const inner = app.beginResidentPrompt(original);
            app.instances[0] = peer;
            app.instances[1] = original;
            inner.endAt(55000);
            try std.testing.expect(app.idleReply(original, 120000).idle_allowed == false);
            try std.testing.expect(app.idleReply(peer, 120000).idle_limit_ms == null);
            return null;
        }
    };
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var app: App = undefined;
    app.opts = .{};
    app.quitting = false;
    app.io = std.testing.io;
    app.pickers = .{};
    app.settings_window = null;
    app.prompt_depth = 0;
    var net: Network = undefined;
    var original: Instance = undefined;
    var peer: Instance = undefined;
    for ([_]*Instance{ &original, &peer }, 0..) |inst, i| {
        inst.id = @splat(@intCast('a' + i));
        inst.closing = false;
        inst.disconnected = false;
        inst.address_bar = null;
        inst.prompt = .none;
        app.instances[i] = inst;
    }
    app.count = 2;
    original.g.name = "Guest";
    original.g.root = "guest";
    original.terms_pending = true;
    try app.pumpTerms(&net, a, Dialog.decline);
    try std.testing.expectEqual(.dismissed, std.meta.activeTag(original.prompt));
    try std.testing.expectEqual(1000, app.idleReply(&original, original.prompt.dismissed + 1000).idle_limit_ms.?);
    try std.testing.expect(app.idleReply(&peer, 62000).idle_limit_ms == null);
    app.instances[0] = &original;
    app.instances[1] = &peer;
    original.address_bar = .{ .scope = 0 };
    try app.pumpAddressBar(&net, a, Dialog.cancel);
    try std.testing.expectEqual(.dismissed, std.meta.activeTag(original.prompt));
    try std.testing.expectEqual(5000, app.idleReply(&original, original.prompt.dismissed + 5000).idle_limit_ms.?);
    try std.testing.expect(app.idleReply(&peer, 60000).idle_limit_ms == null);

    // A silent picker must also count through dismissal, but a replacement
    // at the same index must never inherit that activity.
    app.beginResidentPrompt(&original).endAt(76000);
    try std.testing.expectEqual(1000, app.idleReply(&original, 77000).idle_limit_ms.?);
    const dialog = app.beginResidentPrompt(&original);
    app.count = 1;
    dialog.endAt(90000);
    try std.testing.expectEqual(0, app.prompt_depth);
    try std.testing.expect(app.idleReply(&peer, 91000).idle_limit_ms == null);
}

test "package menu balances Preferences opened during address confirmation, cancellation and nested prompts" {
    if (ui == void) return error.SkipZigTest;
    const wx = @import("ui/wx.zig");
    const Preferences = struct {
        const api = wx.c.YasspWxApi{ .enable = enable };
        disabled: usize = 0,
        enabled: usize = 0,

        fn enable(view: ?*wx.c.YasspWxView, on: c_int, _: c_uint) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(view.?));
            if (on == 0) self.disabled += 1 else self.enabled += 1;
        }

        fn create(self: *@This(), app: *App) void {
            app.settingsOpened(.{
                .native = .{ .api = &api, .view = @ptrCast(self), .choice = null },
                .state = .{},
                .list = .init(lang.choices(), app.settings.language),
                .draft = app.settings,
            });
        }

        fn from(app: *App) *@This() {
            return @ptrCast(@alignCast(app.settings_window.?.native.view));
        }

        fn expectSuspended(app: *App) !void {
            try std.testing.expectEqual(1, from(app).disabled);
            try std.testing.expectEqual(0, from(app).enabled);
            try std.testing.expectEqual(1, app.settings_window.?.native.modal_depth);
        }
    };
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var net: Network = undefined;
    inline for (.{ false, true }) |accept| {
        const Dialog = struct {
            fn show(arena: Allocator, _: relay.AddressBar, pulse: wx.Pulse) !?Bytes {
                const modal: *App.Modal = @ptrCast(@alignCast(pulse.context.?));
                const app = modal.app;
                if (app.settings_window == null) {
                    const prefs = try arena.create(Preferences);
                    prefs.* = .{};
                    prefs.create(app);
                }
                try Preferences.expectSuspended(app);
                // A second resident requesting the window must not raise it
                // or acquire a suspension that outlives this prompt.
                try app.openSettings(null, "");
                app.beginPrompt();
                app.endPrompt();
                try Preferences.expectSuspended(app);
                return if (accept) "https://example.org/test.nar" else null;
            }
        };
        for ([_]bool{ false, true }) |nested| {
            for ([_]bool{ false, true }) |already_open| {
                var app: App = undefined;
                app.io = std.testing.io;
                app.settings = .{};
                app.settings_window = null;
                app.prompt_depth = 0;
                app.opts = .{};
                app.quitting = false;
                var inst: Instance = undefined;
                inst.id = @splat('a');
                inst.closing = false;
                inst.disconnected = false;
                inst.address_bar = .{ .scope = 2 };
                inst.prompt = .none;
                inst.io = std.testing.io;
                inst.client = .{ .child = undefined, .allocator = a, .ready = "", .ghost = true, .closing = true };
                app.instances[0] = &inst;
                app.count = 1;
                var prefs: Preferences = .{};
                if (already_open) prefs.create(&app);
                if (nested) app.beginPrompt();
                const result = app.pumpAddressBar(&net, a, Dialog.show);
                if (accept) try std.testing.expectError(error.ChildDisconnected, result) else try result;
                if (nested) {
                    try Preferences.expectSuspended(&app);
                    app.endPrompt();
                }
                try std.testing.expectEqual(0, app.prompt_depth);
                try std.testing.expectEqual(0, app.settings_window.?.native.modal_depth);
                try std.testing.expectEqual(1, Preferences.from(&app).enabled);
            }
        }
    }
}

test "package menu discards cancelled and invalid addresses and never delivers to a replacement owner" {
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var app: App = undefined;
    app.opts = .{};
    app.quitting = false;
    app.download = null;
    var net: Network = undefined;
    var inst: Instance = undefined;
    inst.id = @splat('a');
    inst.closing = false;
    inst.disconnected = false;
    inst.address_bar = null;
    inst.io = std.testing.io;
    inst.client = .{ .child = undefined, .allocator = a, .ready = "", .ghost = true, .closing = true };
    app.instances[0] = &inst;
    app.count = 1;
    _ = try app.message(&net, a, 0, .{ .kind = .open_address_bar, .address = .{ .scope = 5 } });
    const owner = inst.id;
    const scope = inst.address_bar.?.scope;
    try app.addressResult(a, owner, scope, null);
    for ([_]Bytes{ "", "/tmp/test.nar", "file:///tmp/test.nar", "https://x@y.org/secret.nar", "https://host/a.nar\x01/evil.zip", "x-ukagaka-link:type=event&ghost=A&info=B", "https://host/a.nar\r\nID: OnBoot" }) |bad| {
        try std.testing.expectError(error.InvalidUrl, app.addressResult(a, owner, scope, bad));
    }
    const url = "https://example.org/ghost.nar";
    try std.testing.expectError(error.ChildDisconnected, app.addressResult(a, owner, scope, url));
    inst.id = @splat('b');
    try app.addressResult(a, owner, scope, url);
    inst.closing = true;
    try app.addressResult(a, inst.id, scope, url);
    try app.pumpAddressBar(&net, a, @import("ui/files.zig").addressBar);
    try std.testing.expect(inst.address_bar == null and app.download == null);
}

test "FMO refresh restores private Ninix discovery for live instances without restarting sockets or quotas" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    const locator = @import("transport/ninix_locator.zig");
    const socket = @import("sstp/socket.zig");
    const Unix = socket.Unix;
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const id = "0123456789ab4cde80123456789abcde";
    const uuid = "01234567-89ab-4cde-8012-3456789abcde";
    var app: App = undefined;
    app.opts = .{ .direct = .ninixw };
    app.quitting = false;
    app.manager.store.data = .{};
    var inst: Instance = undefined;
    inst.id = id.*;
    inst.closing = false;
    inst.disconnected = false;
    inst.g = .{ .root = "/one", .master = "", .name = "Live", .sakura = "A", .kero = "", .dll = "", .shell = "", .default_surface = 0, .charset = "UTF-8", .alpha = null };
    app.instances[0] = &inst;
    var second: Instance = undefined;
    second.id = "abcdef01234546789abcdef012345678".*;
    second.g = inst.g;
    second.g.name = "Other";
    second.g.sakura = "B";
    second.g.root = "/two";
    app.instances[1] = &second;
    app.count = 2;
    const address: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var reserved = try address.listen(io, .{});
    const port = reserved.socket.address.getPort();
    reserved.deinit(io);
    var net = Network.init(io, testing.allocator, port, false, .ninixw, 3);
    defer net.shutdown();
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const object = try a.printSentinel("/yassp-test-{x}", .{&nonce}, 0);
    net.ninix.object = object;
    try app.publish(&net, null);
    const directory = for (0..200) |_| {
        break locator.discover(a, object) catch |err| switch (err) {
            error.FileNotFound => {
                try io.sleep(.fromMilliseconds(5), .awake);
                continue;
            },
            else => return err,
        };
    } else return error.ListenerNotReady;
    const probe = "EXECUTE SSTP/1.4\r\nCharset: UTF-8\r\nCommand: GetGhostName\r\n\r\n";
    const initial = for (0..200) |_| {
        break socket.exchange(io, a, port, probe) catch |err| switch (err) {
            error.ConnectionRefused => {
                try io.sleep(.fromMilliseconds(5), .awake);
                continue;
            },
            else => return err,
        };
    } else return error.ListenerNotReady;
    try testing.expect(std.mem.endsWith(u8, initial, "\r\nLive\r\n\r\n"));
    const socket_path = try a.print("{s}/" ++ uuid, .{directory});
    const before = try Unix.connect(io, socket_path);
    defer before.close(io);
    try testing.expect(std.mem.endsWith(u8, try Unix.exchange(io, a, before, probe), "\r\nLive\r\n\r\n"));
    try testing.expectEqual(0, std.c.shm_unlink(object.ptr));
    const refresh = relay.Notice{ .kind = .update_fmo, .target = id };
    inst.closing = true;
    _ = try app.message(&net, a, 0, refresh);
    inst.closing = false;
    inst.disconnected = true;
    _ = try app.message(&net, a, 0, refresh);
    inst.disconnected = false;
    _ = try app.message(&net, a, 0, .{ .kind = .update_fmo, .target = "stale" });
    app.quitting = true;
    _ = try app.message(&net, a, 0, refresh);
    app.quitting = false;
    try testing.expectError(error.GhostStopped, net.republish(@splat('a')));
    try testing.expectError(error.FileNotFound, locator.discover(a, object));
    {
        var other = try locator.Owner.publish(object, .kagari, directory);
        defer other.close();
        try testing.expectError(error.AddressInUse, net.republish(id.*));
        try testing.expectEqualStrings(directory, try locator.discover(a, object));
    }
    for (0..2) |_| _ = try app.message(&net, a, 0, refresh);
    try testing.expectEqualStrings(directory, try locator.discover(a, object));
    const control = try Unix.connect(io, try a.print("{s}/ninix", .{directory}));
    defer control.close(io);
    try Unix.send(io, control, "GetFMO\r\n");
    var header: [4]u8 = undefined;
    try Unix.readExact(io, control, &header);
    const records = try a.alloc(u8, std.mem.readInt(u32, &header, .little));
    try Unix.readExact(io, control, records);
    try testing.expectEqual(uuid.*, try @import("transport/ninix_fmo.zig").resolve(records, "Live"));
    try testing.expectEqual("abcdef01-2345-4678-9abc-def012345678".*, try @import("transport/ninix_fmo.zig").resolve(records, "Other"));
    try testing.expect(std.mem.endsWith(u8, try socket.exchange(io, a, port, probe), "\r\nLive\r\n\r\n"));
    const after = try Unix.connect(io, socket_path);
    defer after.close(io);
    try testing.expect(std.mem.endsWith(u8, try Unix.exchange(io, a, after, probe), "\r\nLive\r\n\r\n"));
    net.shutdown();
    try testing.expectEqual(1, net.local_remaining.?);
    try testing.expectError(error.NetworkClosed, net.republish(id.*));
    try testing.expectError(error.FileNotFound, locator.discover(a, object));
}

test "package update releases a switching resident before cancellation without accepting new reservations" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    {
        const reply = try tmp.dir.createFile(io, "reply", .{});
        defer reply.close(io);
        try ipc.send(io, reply, .response, "");
    }
    const reply = try tmp.dir.openFile(io, "reply", .{});
    defer reply.close(io);
    const out = try tmp.dir.createFile(io, "release", .{});
    defer out.close(io);
    var inst: Instance = undefined;
    inst.io = io;
    inst.g.root = "/ghost/first";
    inst.g.name = "First";
    inst.id = @splat('a');
    inst.closing = true;
    inst.disconnected = false;
    inst.replacement = .{ .name = "Next", .path = "/ghost/next" };
    inst.client = .{ .child = undefined, .allocator = a, .ready = "", .ghost = true };
    inst.client.child.id = null;
    inst.client.child.stdin = out;
    inst.client.child.stdout = reply;
    var app: App = undefined;
    app.instances[0] = &inst;
    app.count = 1;
    app.reserved_packages = &.{"/balloon/cloud"};
    try std.testing.expectError(error.GhostStopped, inst.manage(a, .{ .kind = .reserve, .paths = app.reserved_packages }));
    app.releasePackages(a);
    const inbox = try tmp.dir.openFile(io, "release", .{});
    defer inbox.close(io);
    const frame = try ipc.receive(io, a, inbox) orelse return error.MissingPackageRelease;
    const notice = try relay.decode(relay.Notice, a, frame.payload);
    try std.testing.expect(notice.kind == .explorer and notice.explorer.?.kind == .reserve);
    try std.testing.expectEqual(0, notice.explorer.?.paths.len);
}

test "manager proxy resynchronizes a cancelled switch and a restored resident without changing the route" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = std.process.Environ.Map.init(a);
    try env.put("YASSP_HTTP_PROXY", "http://127.0.0.1:3128");

    // File-backed private IPC: exercise the actual supervisor delivery and
    // decode what each resident received, without a child or a proxy server.
    {
        const replies = try tmp.dir.createFile(io, "replies", .{});
        defer replies.close(io);
        for (0..6) |_| try ipc.send(io, replies, .response, "");
    }
    const replies = try tmp.dir.openFile(io, "replies", .{});
    defer replies.close(io);
    const first = try tmp.dir.createFile(io, "first", .{});
    defer first.close(io);
    const second = try tmp.dir.createFile(io, "second", .{});
    defer second.close(io);
    var residents: [2]Instance = undefined;
    for (&residents, [_]Io.File{ first, second }, 0..) |*inst, input, i| {
        inst.io = io;
        inst.id = @splat(@intCast(i));
        inst.g = .{ .root = base, .name = "Test", .sakura = "A", .kero = "B", .dll = "", .shell = "", .default_surface = 0, .charset = "UTF-8", .alpha = null };
        inst.replacement_key = null;
        inst.closing = false;
        inst.disconnected = false;
        inst.pad = .{};
        inst.client = .{ .child = undefined, .allocator = a, .ready = "", .ghost = true };
        inst.client.child.id = null;
        inst.client.child.stdin = input;
        inst.client.child.stdout = replies;
    }
    var net: Network = undefined;
    var app: App = undefined;
    app.io = io;
    app.base = base;
    app.gpa = a;
    app.opts = .{};
    app.quitting = false;
    app.activity = .{};
    defer app.activity.deinit(a);
    app.inventory = .{};
    app.manager = try .init(io, a, base, "");
    defer app.manager.deinit();
    app.manager.proxy = @import("explorer/http.zig").Proxy.fromEnvironment(&env);
    app.instances[0] = &residents[0];
    app.instances[1] = &residents[1];
    app.count = 2;

    const switching = &residents[0];
    switching.closing = true;
    switching.replacement = .{ .name = "", .path = try a.dupe(u8, "replacement") };
    const caller = &residents[1];
    caller.g.root = try std.fs.path.join(a, &.{ base, "caller" });
    caller.g.sakura = "Caller";
    caller.ids = .{ 3, 12 };
    caller.username = null;
    caller.metadata = &.{ .craftmanw = "Author" };

    const departed = try std.fs.path.join(a, &.{ base, "departed" });
    try app.activity.boot(a, .{ .name = "Departed", .path = departed }, .{ .name = "", .path = "" }, false, 100);
    app.activity.stop(departed, 600);
    app.activity_writable = false;
    app.flushActivity(a);
    app.manager.store.data.results = &.{.{ .path = base, .status = .checked, .time = 700 }};
    _ = try app.message(&net, a, 1, .{ .kind = .manager_proxy, .manager_proxy = true });
    try testing.expectEqual(0, (try first.stat(io)).size);
    _ = try app.message(&net, a, 0, .{ .kind = .switch_cancelled });
    try testing.expect(!switching.closing and switching.replacement == null);
    try testing.expect(app.manager.activeProxy() != null);
    const inbox = try tmp.dir.openFile(io, "first", .{});
    defer inbox.close(io);
    const resumed = try ipc.receive(io, a, inbox) orelse return error.MissingProxyRefresh;
    try testing.expectEqual(.signal, resumed.kind);
    const update = try relay.decode(relay.Notice, a, resumed.payload);
    try testing.expect(update.kind == .manager_proxy and update.manager_proxy.?);
    const sync = try ipc.receive(io, a, inbox) orelse return error.MissingActivityRefresh;
    const snapshot = try relay.decode(relay.Notice, a, sync.payload);
    try testing.expectEqual(.activity, snapshot.kind);
    const usage = snapshot.activity.?.ghost[0];
    try testing.expectEqualStrings(departed, usage.pack.path);
    try testing.expectEqual(500, usage.elapsed(9000));
    try testing.expectEqual(700, snapshot.updates.?[0].time);

    switching.closing = true;
    app.manager.store.data.results = &.{};
    app.cached = switching;
    app.instances[0] = &residents[1];
    app.count = 1;
    _ = try app.message(&net, a, 0, .{ .kind = .manager_proxy, .manager_proxy = false });
    try testing.expect(try app.restore(a, switching, .{ .caller = caller.id, .origin = .{ .kind = .call, .sakura = caller.g.sakura, .name = caller.g.name, .path = caller.g.root } }));
    defer switching.closeTray();
    const restored = try ipc.receive(io, a, inbox) orelse return error.MissingCacheRestore;
    const restore = try relay.decode(relay.Notice, a, restored.payload);
    try testing.expect(restore.kind == .cache_restore and restore.manager_proxy == false);
    try testing.expectEqual(1, restore.others.len);
    try testing.expectEqualStrings("Caller\x013\x0112", restore.others[0]);
    try testing.expectEqual(1, restore.active.len);
    try testing.expectEqualStrings(caller.g.root, restore.active[0].path);
    try testing.expectEqualStrings("Author", restore.active[0].metadata.?.craftmanw.?);
    try testing.expect(restore.active[0].username == null);
    try testing.expect(restore.updates != null and restore.updates.?.len == 0);
    try testing.expect(app.manager.activeProxy() == null);
}

test "package menu releases only a parked resident and tolerates an empty cache" {
    const gpa = std.testing.allocator;
    var app: App = undefined;
    app.gpa = gpa;
    app.opts = .{};
    app.quitting = false;
    app.manager.rescan = false;
    var net: Network = undefined;
    var live: Instance = undefined;
    live.closing = false;
    live.disconnected = false;
    app.instances[0] = &live;
    app.count = 1;
    const parked = try gpa.create(Instance);
    parked.* = .{
        .io = std.testing.io,
        .arena = .init(gpa),
        .id = @splat('a'),
        .g = undefined,
        .ids = .{ 0, -1 },
        .playback = .{},
        .wine_prefix = null,
        .pins = .{},
        .display_epoch = .{},
        .dialog_dir = null,
        .asset_queue = .{},
        .desktop_after = 0,
        .tray = null,
        .closing = true,
        .client = .{ .child = undefined, .allocator = gpa, .ready = "", .ghost = true, .closing = true },
    };
    app.cached = parked;
    defer app.purgeCache();
    live.closing = true;
    _ = try app.message(&net, gpa, 0, .{ .kind = .purge_ghost_cache });
    _ = try app.message(&net, gpa, 0, .{ .kind = .reload_info });
    try std.testing.expect(app.cached == parked and !app.manager.rescan);
    live.closing = false;
    for (0..2) |_| _ = try app.message(&net, gpa, 0, .{ .kind = .purge_ghost_cache });
    try std.testing.expect(app.cached == null);
    _ = try app.message(&net, gpa, 0, .{ .kind = .reload_info });
    try std.testing.expect(app.manager.rescan);
    try std.testing.expect(app.count == 1 and app.instances[0] == &live and !live.closing and !live.disconnected);
}

test "calendar post cannot follow the Explorer owner or a replacement resident" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var app: App = undefined;
    app.io = io;
    var net: Network = undefined;
    var next: Instance = undefined;
    next.id = @splat('b');
    next.closing = false;
    next.disconnected = false;
    app.instances[0] = &next;
    app.count = 1;
    app.manager.owner = next.id;
    app.manager.schedules = .{ .owner = @splat('a'), .generation = 1 };
    const effect: explorer.Effect = .{ .schedule_post = .{
        .provider = "Local",
        .inbox = try tmp.dir.realPathFileAlloc(io, ".", a),
        .authorized = true,
        .generation = 1,
        .date = 20250101,
        .title = "Meeting",
    } };
    try std.testing.expectError(error.GhostStopped, app.applyExplorer(&net, a, effect));
    app.manager.schedules = .{ .owner = next.id, .generation = 2 };
    try std.testing.expectError(error.StaleSelection, app.applyExplorer(&net, a, effect));
    var contents = tmp.dir.iterate();
    try std.testing.expect(try contents.next(io) == null);
}

test "recent menu rejects a same-name Ghost with a changed package UUID during close speech" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const file = "ghost/a/ghost/master/descript.txt";
    const name = "name,Pair\nsakura.name,A\n";
    try tmp.dir.createDirPath(io, "ghost/a/ghost/master");
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = name ++ "uuid_base,first\n" });
    var app: App = undefined;
    app.io = io;
    app.base = try tmp.dir.realPathFileAlloc(io, ".", a);
    app.count = 0;
    app.cached = null;
    const catalog = try library.list(io, a, app.base, .ghost);
    const pack = catalog[0];
    const key = try t.RecentKey.capture(io, pack).?.copy(a);
    try std.testing.expect(try app.recentGhost(a, pack.path, key) != null);
    const delayed = try relay.decode(t.RecentKey, a, try relay.encode(a, key));
    var live: Instance = undefined;
    live.g.root = pack.path;
    live.g.master = try std.fs.path.join(a, &.{ pack.path, pack.ghost_dir });
    live.g.name = pack.name;
    live.g.package_uuid = null;
    live.installed = .{ .path = pack.path, .inode = key.inode };
    app.instances[0] = &live;
    app.count = 1;
    try std.testing.expect(try app.recentGhost(a, pack.path, delayed) == null);
    live.g.package_uuid = key.package_uuid;
    try std.testing.expect(try app.recentGhost(a, pack.path, delayed) != null);
    app.count = 0;
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = name ++ "uuid_base,second\n" });
    try std.testing.expect(try app.recentGhost(a, pack.path, delayed) == null);
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = name });
    try std.testing.expect(try app.recentGhost(a, pack.path, delayed) == null);
}

test "recent menu Ghost targets never fall back to a namesake after removal or replacement" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const descriptor = "name,Pair\nsakura.name,A\n";
    for ([_]Bytes{ "ghost/a/ghost/master", "ghost/b/ghost/master" }) |dir| {
        try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dir, "descript.txt" }), .data = descriptor });
    }
    var app: App = undefined;
    app.io = io;
    app.base = try tmp.dir.realPathFileAlloc(io, ".", a);
    app.count = 0;
    app.cached = null;
    const path = try tmp.dir.realPathFileAlloc(io, "ghost/b", a);
    const packs = try library.list(io, a, app.base, .ghost);
    const key = t.RecentKey.capture(io, library.match(packs, path).?).?;
    const original = try app.recentGhost(a, path, key) orelse return error.MissingGhost;
    try std.testing.expectEqualStrings(path, original.path);
    try tmp.dir.rename("ghost/b", tmp.dir, "other", io);
    try std.testing.expect(try app.recentGhost(a, path, key) == null);
    try tmp.dir.rename("ghost/a", tmp.dir, "ghost/b", io);
    try std.testing.expect(try app.recentGhost(a, path, key) == null);
}

test "recent menu never authorizes for a replacement in the same resident slot" {
    const a = std.testing.allocator;
    var inst: Instance = undefined;
    inst.id = @splat('A');
    inst.closing = false;
    inst.disconnected = false;
    inst.recent = null;
    var app: App = undefined;
    app.gpa = a;
    app.opts = .{};
    app.quitting = false;
    app.instances[0] = &inst;
    app.count = 1;
    var net: Network = undefined;
    var id = "P1".*;
    const open: relay.Notice = .{ .kind = .recent_plugin, .target = "/plugin", .recent = .{ .id = &id, .name = "Tool", .inode = 20 } };
    _ = try app.message(&net, a, 0, open);
    id[1] = '2';
    try std.testing.expectEqualStrings("P1", inst.recent.?.key.id);
    inst.id = @splat('B');
    try app.pumpRecent(&net, a);
    try std.testing.expect(inst.recent == null);
    app.opts.headless = true;
    _ = try app.message(&net, a, 0, open);
    try std.testing.expect(inst.recent == null);
}

test "information menu diagnostics export contains only the displayed build data and rejects non-text targets" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const io = std.testing.io;
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = try std.fs.path.join(a, &.{ root, "private-profile.txt" });
    try @import("ui/diagnostics.zig").save(io, path);
    const body = try tmp.dir.readFileAlloc(io, "private-profile.txt", a, .limited(4096));
    try std.testing.expectEqualStrings(@import("settings/model.zig").diagnostics, body);
    try std.testing.expect(std.mem.findAny(u8, body, "/\\") == null);
    try std.testing.expect(std.mem.find(u8, body, "private-profile") == null);
    try std.testing.expectError(error.UnsafePath, @import("ui/diagnostics.zig").save(io, "relative.txt"));
    try std.testing.expectError(error.UnsafePath, @import("ui/diagnostics.zig").save(io, try std.fs.path.join(a, &.{ root, "not-text.exe" })));
}

test "information menu drops pending diagnostics when the requester closes or its slot is reused" {
    if (ui == void) return error.SkipZigTest;
    var owner: Instance = undefined;
    owner.id = @splat('A');
    owner.closing = false;
    owner.disconnected = false;
    var app: App = undefined;
    app.count = 1;
    app.instances[0] = &owner;
    app.opts = .{};
    app.quitting = false;
    app.diagnostics_owner = null;
    var net: Network = undefined;
    const a = std.testing.allocator;
    const request: relay.Notice = .{ .kind = .open_system_info };
    _ = try app.message(&net, a, 0, request);
    try std.testing.expectEqual(owner.id, app.diagnostics_owner.?);
    owner.id = @splat('B');
    try app.pumpDiagnostics(&net, a);
    try std.testing.expect(app.diagnostics_owner == null);
    owner.closing = true;
    _ = try app.message(&net, a, 0, request);
    try std.testing.expect(app.diagnostics_owner == null);
}

test "local messenger rejects a vanished recipient, a same-name replacement and an obsolete opener" {
    var app: App = undefined;
    var inst: Instance = undefined;
    app.count = 1;
    app.instances[0] = &inst;
    app.opts = .{};
    app.quitting = false;
    app.chat = null;
    app.chat_request = null;
    app.chat_pending = null;
    inst.closing = false;
    inst.disconnected = false;
    inst.g.name = "Twins";
    inst.id = @splat('a');
    const selection: chat.Message = .{ .id = inst.id, .body = "private" };
    var net: Network = undefined;
    const a = std.testing.allocator;
    _ = try app.message(&net, a, 0, .{ .kind = .open_messenger });
    inst.closing = true;
    try std.testing.expectError(error.GhostStopped, app.sendMessage(a, selection));
    inst.closing = false;
    inst.disconnected = true;
    try std.testing.expectError(error.GhostStopped, app.sendMessage(a, selection));
    inst.disconnected = false;
    inst.id = @splat('b');
    try app.pumpMessenger(a);
    try std.testing.expect(app.chat == null and app.chat_request == null);
    try std.testing.expectError(error.GhostStopped, app.sendMessage(a, selection));
}

test "local messenger routes a confirmed draft to exactly one same-name instance without a history file" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var app: App = undefined;
    app.io = io;
    app.gpa = gpa;
    app.base = try tmp.dir.realPathFileAlloc(io, ".", a);
    app.opts = .{};
    app.quitting = false;
    app.chat = null;
    app.chat_pending = null;
    app.chat_serial = 0;
    app.count = 2;

    const input = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (input) |fd| Io.Threaded.closeFd(fd);
    const output = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (output) |fd| Io.Threaded.closeFd(fd);
    var pair: [2]Instance = undefined;
    for (&pair, 0..) |*peer, i| {
        app.instances[i] = peer;
        peer.g.name = "Twins";
        peer.g.sakura = "Sakura";
        peer.g.charset = "CP932";
        peer.io = io;
        peer.id = @splat(if (i == 0) 'a' else 'b');
        peer.closing = false;
        peer.disconnected = false;
        peer.client = .{ .child = undefined, .allocator = gpa, .ready = "", .ghost = true, .aborted = i == 0 };
    }
    pair[1].client.child.stdin = .{ .handle = input[1], .flags = .{ .nonblocking = false } };
    pair[1].client.child.stdout = .{ .handle = output[0], .flags = .{ .nonblocking = false } };
    const target = pair[1].id;
    const oversized: [4097]u8 = @splat('x');
    for ([_]Bytes{ "", " \t ", "　", "one\r\nID: OnBoot", "x\x00y", "x\x01y", "\xff", &oversized }) |body| {
        try std.testing.expectError(error.InvalidMessage, app.sendMessage(a, .{ .id = target, .body = body }));
    }
    try std.testing.expectError(error.UnrepresentableCharacter, app.sendMessage(a, .{ .id = target, .body = "¥e" }));
    const receiver: Io.File = .{ .handle = input[0], .flags = .{ .nonblocking = false } };
    const sender: Io.File = .{ .handle = output[1], .flags = .{ .nonblocking = false } };
    try ipc.send(io, sender, .response, "");
    try app.sendMessage(a, .{ .id = target, .body = "秘密" });
    const request = (try ipc.receive(io, a, receiver)).?;
    try std.testing.expectEqual(.signal, request.kind);
    const message = try relay.decode(relay.Notice, a, request.payload);
    try std.testing.expectEqual(.messenger_send, message.kind);
    try std.testing.expectEqualStrings("秘密", message.chat_request.?.body);
    const serial = message.chat_request.?.serial;
    const pending = app.chat_pending.?;
    try std.testing.expectError(error.MessengerBusy, app.sendMessage(a, .{ .id = target, .body = "duplicate" }));
    try std.testing.expect(!app.acceptMessage(&pair[0], serial, 0));
    pair[1].id = @splat('c');
    try std.testing.expect(!app.acceptMessage(&pair[1], serial, 0));
    try std.testing.expectEqual(error.GhostStopped, app.messageFailure(0).?);
    pair[1].id = target;
    app.closeMessenger();
    try std.testing.expect(!app.acceptMessage(&pair[1], serial, 0));

    // Reopening against the very same instance cannot adopt the first reply.
    try ipc.send(io, sender, .response, "");
    try app.sendMessage(a, .{ .id = target, .body = "next" });
    const second = (try relay.decode(relay.Notice, a, (try ipc.receive(io, a, receiver)).?.payload)).chat_request.?;
    try std.testing.expectEqualStrings("next", second.body);
    try std.testing.expect(!app.acceptMessage(&pair[1], serial, 0));
    try std.testing.expect(app.acceptMessage(&pair[1], second.serial, 0));
    try std.testing.expect(!app.acceptMessage(&pair[1], second.serial, 0));
    app.chat_pending = pending;
    try std.testing.expect(!app.acceptMessage(&pair[1], serial, pending.expires));
    try std.testing.expectEqual(error.Timeout, app.messageFailure(pending.expires).?);
    var files = tmp.dir.iterate();
    try std.testing.expect(try files.next(io) == null);
}

test "local messenger busy Explorer refresh keeps package protection and never switches the owner to a ready twin" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var app: App = undefined;
    app.count = 2;
    var pair: [2]Instance = undefined;
    const input = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (input) |fd| Io.Threaded.closeFd(fd);
    const output = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (output) |fd| Io.Threaded.closeFd(fd);
    for (&pair, 0..) |*inst, i| {
        app.instances[i] = inst;
        inst.io = io;
        inst.g.root = if (i == 0) "/ghost/a" else "/ghost/b";
        inst.g.name = "Twins";
        inst.id = @splat(if (i == 0) 'a' else 'b');
        inst.wine_prefix = null;
        inst.replacement = null;
        inst.closing = false;
        inst.disconnected = false;
        inst.client = .{ .child = undefined, .allocator = std.testing.allocator, .ready = "", .ghost = true };
        inst.client.child.stdin = .{ .handle = input[1], .flags = .{ .nonblocking = false } };
        inst.client.child.stdout = .{ .handle = output[0], .flags = .{ .nonblocking = false } };
    }
    const sender: Io.File = .{ .handle = output[1], .flags = .{ .nonblocking = false } };
    try ipc.send(io, sender, .failure, "PackageBusy");
    try ipc.send(io, sender, .response, "{\"shell\":\"/ghost/b/shell/master\",\"balloon\":\"/balloon/b\"}");
    const active = try app.currentResidents(a);
    try std.testing.expect(active[0].state == null and active[1].state != null);
    try std.testing.expect(model.protected(active, "/balloon/a"));
    try std.testing.expectEqual(pair[0].id, model.pageOwner(active, pair[0].id).?.id);
}

test "local messenger rejects Ghost options before saving and applies an explicit retry against the latest revision" {
    try exerciseGhostOptions(.response, "");
}

test "local messenger unpins Ghost options after a malformed SHIORI live acknowledgement" {
    try exerciseGhostOptions(.failure, "InvalidShioriResponse");
}

fn exerciseGhostOptions(ack: ipc.Kind, detail: Bytes) !void {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const input = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (input) |fd| Io.Threaded.closeFd(fd);
    const output = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (output) |fd| Io.Threaded.closeFd(fd);
    const sender: Io.File = .{ .handle = output[1], .flags = .{ .nonblocking = false } };
    const receiver: Io.File = .{ .handle = input[0], .flags = .{ .nonblocking = false } };
    var inst: Instance = undefined;
    inst.io = io;
    inst.g.root = base;
    inst.g.name = "Test";
    inst.closing = false;
    inst.disconnected = false;
    inst.display_epoch = .{ .shell_scale = 5, .balloon_scale = 9 };
    inst.pins = .{};
    inst.client = .{ .child = undefined, .allocator = std.testing.allocator, .ready = "", .ghost = true };
    inst.client.child.stdin = .{ .handle = input[1], .flags = .{ .nonblocking = false } };
    inst.client.child.stdout = .{ .handle = output[0], .flags = .{ .nonblocking = false } };
    var app: App = undefined;
    app.quitting = false;
    app.io = io;
    app.count = 1;
    app.instances[0] = &inst;
    app.base = base;
    app.settings = .{};
    app.unsaved = false;
    app.cached = null;
    app.opts = .{ .headless = true };

    const c = @import("ui/wx.zig").c;
    const Form = struct {
        values: c.YasspGhostValues = .{ .topmost = -1, .shell_scale = 125, .selected = -1 },
        action: c_int = 1,
        dirty: bool = true,

        fn poll(view: ?*c.YasspGhostOptions, values: [*c]c.YasspGhostValues, _: c.YasspWxPulse) callconv(.c) c_int {
            const form: *@This() = @ptrCast(@alignCast(view.?));
            values.* = form.values;
            return form.action;
        }

        fn saved(view: ?*c.YasspGhostOptions, _: [*c]const u8, _: c_int) callconv(.c) void {
            const form: *@This() = @ptrCast(@alignCast(view.?));
            form.dirty = false;
        }
    };
    var form: Form = .{};
    var window = GhostOptions{
        .api = &.{ .poll = Form.poll, .saved = Form.saved },
        .view = @ptrCast(&form),
        .memory = .init(std.testing.allocator),
        .root = inst.g.root,
        .inode = (try Io.Dir.cwd().statFile(io, inst.g.root, .{})).inode,
        .owner = null,
        .previous = .{},
        .paths = &.{},
        .selected = "",
        .environment = false,
    };
    defer window.memory.deinit();
    var pending = App.GhostSave{ .app = &app };
    const save = pending.callbacks();
    try ipc.send(io, sender, .failure, "PackageBusy");
    try std.testing.expectError(error.PackageBusy, window.poll(io, a, base, .{}, save));
    try std.testing.expect(!inst.pins.shell_scale and inst.display_epoch.shell_scale == 5);
    try std.testing.expectEqual(null, (try personal.load(io, a, base, inst.g.root, .{})).shell_scale);
    inst.closing = true;
    try std.testing.expectError(error.PackageBusy, window.poll(io, a, base, .{}, save));
    try std.testing.expect(form.dirty);
    try std.testing.expectEqual(null, (try personal.load(io, a, base, inst.g.root, .{})).shell_scale);
    inst.closing = false;
    app.settings.balloon_scale = 115;
    app.settings.display_revision.balloon_scale = 6;
    try personal.remember(io, a, base, inst.g.root, .{ .balloon_scale = 90 }, app.settings.display_revision);
    try ipc.send(io, sender, .response, "");
    try ipc.send(io, sender, ack, detail);
    try std.testing.expect(!try window.poll(io, a, base, .{}, save));
    try std.testing.expect(!form.dirty);

    // A menu edit queued before Apply must not overwrite the committed pin.
    var net: Network = undefined;
    _ = try app.message(&net, a, 0, .{ .kind = .personal, .personal = .{ .shell_scale = 100 }, .display_epoch = .{ .shell_scale = 5 } });
    const saved = try personal.load(io, a, base, inst.g.root, app.settings.display_revision);
    try std.testing.expectEqual(125, saved.shell_scale);
    try std.testing.expectEqual(90, saved.balloon_scale);
    try std.testing.expect(inst.pins.shell_scale and !inst.pins.balloon_scale);
    for (0..2) |_| try std.testing.expectEqual(.ghost_options_check, (try relay.decode(relay.Notice, a, (try ipc.receive(io, a, receiver)).?.payload)).kind);
    const applied = try relay.decode(relay.Notice, a, (try ipc.receive(io, a, receiver)).?.payload);
    try std.testing.expectEqual(.ghost_options, applied.kind);
    try std.testing.expectEqual(6, applied.settings.?.display_revision.balloon_scale);
    try std.testing.expectEqual(6, applied.display_epoch.?.shell_scale);
    try std.testing.expectEqual(9, applied.display_epoch.?.balloon_scale);
    try std.testing.expectEqualDeep(inst.display_epoch, applied.display_epoch.?);

    // Uncheck the override and press OK in the same modeless dialog.
    form.values.shell_scale = 0;
    form.action = 2;
    form.dirty = true;
    try ipc.send(io, sender, .response, "");
    try ipc.send(io, sender, .response, "");
    try std.testing.expect(try window.poll(io, a, base, .{}, save));
    const unpinned = try personal.load(io, a, base, inst.g.root, app.settings.display_revision);
    try std.testing.expectEqual(null, unpinned.shell_scale);
    try std.testing.expectEqual(90, unpinned.balloon_scale);
    try std.testing.expect(!form.dirty and !inst.pins.shell_scale);
    try std.testing.expectEqual(7, inst.display_epoch.shell_scale);
    try std.testing.expectEqual(9, inst.display_epoch.balloon_scale);
}

test "local messenger busy and closing residents leave unread headlines out of the delivery cache" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "name,Site\ntype,rss\nurl,https://site.example/\nfeed,https://site.example/rss" });
    const sensor = try headline.sensor(io, a, root);
    const old: [32]u8 = @splat('a');
    const next: [32]u8 = @splat('b');
    try tmp.dir.writeFile(io, .{ .sub_path = ".yassp-rss", .data = &old });
    const result: headline.Result = .{ .title = "Site", .website = sensor.website, .items = &.{.{ .title = "Unread" }}, .rss = true, .pending = &next };
    const speech: management.Command = .{ .kind = .headline, .events = try headline.events(a, result), .fallback = try headline.fallback(a, result) };
    const input = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (input) |fd| Io.Threaded.closeFd(fd);
    const output = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (output) |fd| Io.Threaded.closeFd(fd);
    var inst: Instance = undefined;
    inst.io = io;
    inst.closing = false;
    inst.disconnected = false;
    inst.client = .{ .child = undefined, .allocator = std.testing.allocator, .ready = "", .ghost = true };
    inst.client.child.stdin = .{ .handle = input[1], .flags = .{ .nonblocking = false } };
    inst.client.child.stdout = .{ .handle = output[0], .flags = .{ .nonblocking = false } };
    const sender: Io.File = .{ .handle = output[1], .flags = .{ .nonblocking = false } };
    var buf: [64]u8 = undefined;
    try ipc.send(io, sender, .failure, "PackageBusy");
    try std.testing.expectError(error.PackageBusy, inst.deliverHeadline(a, sensor, speech, result));
    inst.closing = true;
    try std.testing.expectError(error.GhostStopped, inst.deliverHeadline(a, sensor, speech, result));
    try std.testing.expectEqualSlices(u8, &old, try tmp.dir.readFile(io, ".yassp-rss", &buf));
    inst.closing = false;
    try ipc.send(io, sender, .response, "");
    try inst.deliverHeadline(a, sensor, speech, result);
    try std.testing.expectEqualSlices(u8, &next, try tmp.dir.readFile(io, ".yassp-rss", &buf));
}

test "script update restricted mode queues only a direct request and never authorizes a successor in the same slot" {
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var app: App = undefined;
    app.gpa = std.testing.allocator;
    app.opts = .{};
    app.quitting = false;
    app.pending_headline = null;
    app.pending_update = null;
    app.manager.job = null;
    var net: Network = undefined;
    var inst: Instance = undefined;
    inst.permission_mode = .restricted;
    inst.id = @splat('a');
    inst.closing = false;
    inst.disconnected = false;
    app.instances[0] = &inst;
    app.count = 1;
    var msg: relay.Notice = .{ .kind = .package_update, .others = &.{ "updatebymyself", "testonly" }, .depth = 2 };
    _ = try app.message(&net, a, 0, msg);
    try std.testing.expect(app.pending_update == null);
    msg.depth = 1;
    _ = try app.message(&net, a, 0, msg);
    const pending = if (app.pending_update) |*item| item else return error.MissingUpdate;
    defer pending.memory.deinit();
    inst.id = @splat('b');
    try app.startUpdate(&net, a, pending);
    try std.testing.expect(app.manager.job == null);
}

test "baseware upgrade consent expires with the requesting resident and cannot be queued during shutdown" {
    var app: App = undefined;
    app.io = std.testing.io;
    app.opts = .{};
    app.quitting = false;
    app.pending_upgrade = null;
    app.upgrade_retry_at = 0;
    app.manager.job = null;
    var net: Network = undefined;
    var inst: Instance = undefined;
    inst.id = @splat('a');
    inst.closing = false;
    inst.disconnected = false;
    app.instances[0] = &inst;
    app.count = 1;
    const a = std.testing.allocator;
    const request = relay.Notice{ .kind = .request_upgrade, .trigger = .manual, .scope = 2, .menu_scope = 0 };
    app.upgrade_retry_at = std.math.maxInt(u64);
    const script = relay.Notice{ .kind = .request_upgrade, .trigger = .script };
    _ = try app.message(&net, a, 0, script);
    try std.testing.expect(app.pending_upgrade == null);
    _ = try app.message(&net, a, 0, request);
    try std.testing.expect(app.pending_upgrade != null and !app.quitting);
    app.upgrade_retry_at = 0;
    _ = try app.message(&net, a, 0, script);
    try std.testing.expectEqual(2, app.pending_upgrade.?.scope);
    try std.testing.expectEqual(0, app.pending_upgrade.?.menu_scope.?);
    inst.id = @splat('b');
    try app.pumpUpgrade(&net, a);
    try std.testing.expect(!app.quitting and app.pending_upgrade == null);
    app.upgrade_retry_at = 0;
    app.quitting = true;
    _ = try app.message(&net, a, 0, request);
    try std.testing.expect(app.pending_upgrade == null);
}

test "desktop actions start eligible when App opens a fresh Ghost, even on a reused slot" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = Arena.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.createDirPath(io, "shell/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/descript.txt", .data = "name,Test\nshiori.transport,shiolink\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/shiori.exe", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = std.process.Environ.Map.init(a);
    defer env.deinit();
    const Boundary = struct {
        fn start(inst: *Instance, _: Allocator, _: Allocator, _: Bytes, _: *const relay.Config) !void {
            // Exercise the real launch path up to the resident process boundary.
            try std.testing.expect(inst.desktopReady(1));
            inst.desktop_after = 10_001;
            try std.testing.expect(!inst.desktopReady(2));
            try std.testing.expect(inst.desktopReady(10_001));
            return error.ChildInitializationFailed;
        }
    };
    var app: App = .{
        .io = io,
        .gpa = gpa,
        .lifetime = a,
        .exe = "",
        .base = root,
        .env = &env,
        .opts = .{},
        .guard = undefined,
        .inbox = undefined,
        .catalog = .init(gpa),
        .inventory = .{},
        .saved = .{},
        .settings = .{},
        .selected = null,
        .manager = try .init(io, gpa, root, ""),
        .start_resident = Boundary.start,
    };
    defer app.manager.deinit();
    defer app.catalog.deinit();
    for (0..2) |_| try std.testing.expectError(error.ChildInitializationFailed, app.open(.{ .name = "Test", .path = root }, .{}));
}

test "tray menu pulses deliver completed modal clicks across replacement and stop on exit before selection" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const c = ui.wx.c;
    const Native = struct {
        clicked: bool = true,

        fn available(_: ?*c.YasspWxTray) callconv(.c) c_int {
            return 1;
        }

        fn result(view: ?*c.YasspWxTray, token: [*c]u64) callconv(.c) c.YasspWxTrayAction {
            const self: *@This() = @ptrCast(@alignCast(view.?));
            if (!self.clicked) return c.YWX_TRAY_IDLE;
            token.* = 1;
            self.clicked = false;
            return c.YWX_TRAY_CLICK;
        }

        fn notify(view: ?*c.YasspWxTray, _: u64, _: [*c]const u8, _: [*c]const u8, _: c.YasspWxTraySymbol, _: c_uint) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(view.?));
            self.clicked = false;
            return 1;
        }

        fn hide(view: ?*c.YasspWxTray) callconv(.c) void {
            const self: *@This() = @ptrCast(@alignCast(view.?));
            self.clicked = false;
        }

        fn input(_: ?*c.YasspWxTray, pulse: c.YasspWxPulse) callconv(.c) c.YasspWxTrayAction {
            // No real display: a replacement arrives on the first tick
            // while the user has left the menu open; exit arrives on the next.
            for (0..2) |_| if (pulse.stop.?(pulse.context) != 0) return c.YWX_TRAY_IDLE;
            return c.YWX_TRAY_ACTIVATE;
        }
    };
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const dir = try tmp.dir.realPathFileAlloc(io, ".", a);
    const replacement = relay.Notice{ .kind = .tray, .tray = .{ .balloon = .{ .title = "new", .text = "second" } }, .depth = 8 };
    {
        const file = try tmp.dir.createFile(io, "replies", .{});
        defer file.close(io);
        try ipc.send(io, file, .ready, "");
        try ipc.send(io, file, .response, try relay.encode(a, replacement));
        try ipc.send(io, file, .response, "");
        try ipc.send(io, file, .response, "{\"kind\":\"quit\"}\n");
        try ipc.send(io, file, .response, "normal");
        try ipc.send(io, file, .response, "");
    }
    var app: App = undefined;
    app.io = io;
    app.gpa = gpa;
    app.opts = .{};
    app.quitting = false;
    app.manager.raise = false;
    app.geometry_dirty = false;
    app.settings_window = null;
    app.logs = .{};
    app.prompt_depth = 0;
    app.activity = .{};
    app.bin = .{ .next = std.math.maxInt(u64) };
    app.monitor = .{};
    app.pickers = .{};
    app.guard = (try Guard.acquire(io, a, dir)).?;
    defer app.guard.close(io);
    var net = Network.init(io, gpa, null, true, .off, null);
    defer net.shutdown();
    var native: Native = .{};
    const api: c.YasspWxTrayApi = .{ .available = Native.available, .result = Native.result, .input = Native.input, .notify = Native.notify, .hide = Native.hide };
    var inst: Instance = undefined;
    inst.io = io;
    inst.id = @splat('a');
    inst.closing = false;
    inst.disconnected = false;
    inst.replacement = null;
    inst.replacement_key = null;
    inst.prompt = .none;
    inst.tray = .{ .view = @ptrCast(&native), .api = &api, .serial = 1 };
    defer inst.tray.?.notes.clear();
    inst.tray.?.notes.replace(try .init(gpa, .{ .title = "old", .text = "first" }, 4, relay.time(io), 1));
    inst.client = try ipc.Client.spawnGhost(io, gpa, &.{ "/bin/sh", "-c", "cat \"$1/replies\"; exec cat > \"$1/events\"", "tray", dir });
    defer inst.client.close(io);
    app.instances[0] = &inst;
    app.count = 1;
    try app.pumpTrayInput(&net, a);
    try std.testing.expect(app.quitting and inst.closing);
    inst.client.close(io);
    const file = try tmp.dir.openFile(io, "events", .{});
    defer file.close(io);
    try std.testing.expectEqual(.poll, (try ipc.receive(io, a, file)).?.kind);
    const click = try relay.decode(relay.Notice, a, (try ipc.receive(io, a, file)).?.payload);
    try std.testing.expectEqualStrings("OnTrayBalloonClick", click.event.?.id);
    try std.testing.expectEqualStrings("old", click.event.?.refs[0].?);
    try std.testing.expectEqualStrings("first", click.event.?.refs[1].?);
    try std.testing.expectEqual(4, click.depth);
    try std.testing.expectEqual(.poll, (try ipc.receive(io, a, file)).?.kind);
    const query = try relay.decode(relay.Notice, a, (try ipc.receive(io, a, file)).?.payload);
    try std.testing.expectEqual(.query_dialogue_mode, query.explorer.?.kind);
    try std.testing.expectEqual(.quit, (try relay.decode(relay.Notice, a, (try ipc.receive(io, a, file)).?.payload)).kind);
    try std.testing.expectEqual(.shutdown, (try ipc.receive(io, a, file)).?.kind);
}

test "tray deadlines only wake the live owner and never require a tray service" {
    var app: App = undefined;
    app.io = std.testing.io;
    app.quitting = false;
    app.opts = .{};
    var live: Instance = undefined;
    live.closing = false;
    live.disconnected = false;
    live.tray = null;
    app.instances[0] = &live;
    app.count = 1;
    var net: Network = undefined;
    const msg = relay.Notice{ .kind = .tray, .tray = .{ .balloon = .{ .text = "missing provider" } } };
    try std.testing.expect(!try app.message(&net, std.testing.allocator, 0, msg));
    try app.tickTrays(std.testing.allocator);
    try app.pumpTrayInput(&net, std.testing.allocator);
    try std.testing.expectEqual(70, app.idleDelay());
    live.tray = .{ .api = undefined, .view = undefined, .animation = .{ .next = 0 } };
    try std.testing.expectEqual(0, app.idleDelay());
    live.closing = true;
    try std.testing.expectEqual(70, app.idleDelay());
}

test "system dialogs never open for or deliver a path to a replacement in the same resident slot" {
    if (ui == void) return error.SkipZigTest;
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var app: App = undefined;
    app.gpa = std.testing.allocator;
    app.opts = .{};
    app.quitting = false;
    app.pickers = .{};
    defer app.pickers.deinit();
    var net: Network = undefined;
    var inst: Instance = undefined;
    inst.id = @splat('a');
    inst.closing = false;
    inst.disconnected = false;
    inst.dialog_dir = null;
    app.instances[0] = &inst;
    app.count = 1;
    const open: relay.Notice = .{ .kind = .system_dialog, .dialog = .{ .kind = .folder, .id = "OnPrivate" } };
    _ = try app.message(&net, a, 0, open);
    var active = app.pickers.take() orelse return error.MissingDialog;
    defer active.deinit();
    _ = try app.message(&net, a, 0, open);
    inst.id = @splat('b');
    try app.pumpDialog(&net, a);
    try std.testing.expect(app.pickers.take() == null);
    try app.dialogResult(a, &active, .{ .path = if (windows) "C:\\private" else "/private" });
    try std.testing.expect(inst.dialog_dir == null);
}

test "audio CD revocation reaches a switching resident before cancellation and final exits cannot regain access" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var bridge: relay.Bridge = .{
        .io = io,
        .gpa = gpa,
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false, .settings = .{ .audio_cd = true } },
        .jobs = .empty,
    };
    defer bridge.deinit();
    bridge.sound.allowDisc(io, true);
    // Cancellation resynchronizes the resident even without a configured proxy.
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const reply = try tmp.dir.createFile(io, "reply", .{});
        defer reply.close(io);
        try ipc.send(io, reply, .response, "");
    }
    const reply = try tmp.dir.openFile(io, "reply", .{});
    defer reply.close(io);
    const input = try tmp.dir.createFile(io, "input", .{});
    defer input.close(io);
    var child: Instance = undefined;
    child.io = io;
    child.id = @splat('a');
    child.client = .{ .child = undefined, .allocator = a, .ready = "", .ghost = true };
    child.client.child.id = null;
    child.client.child.stdin = input;
    child.client.child.stdout = reply;
    child.g.root = "/first";
    child.replacement_key = null;
    child.closing = true;
    child.disconnected = false;
    child.pad = .{};
    child.replacement = .{ .name = "", .path = try gpa.dupe(u8, "/second") };
    defer child.clearReplacement(gpa);
    var app: App = undefined;
    app.gpa = gpa;
    app.quitting = false;
    app.manager.proxy = null;
    app.manager.store.data = .{};
    app.activity = .{};
    app.instances[0] = &child;
    app.count = 1;
    var net: Network = undefined;

    // OnGhostChanging can still be blocked. Do not consume a settings job
    // before checking permission or dispatching the cancelled switch.
    try std.testing.expect(child.settingsFor(.{ .audio_cd = true }, false).?.audio_cd);
    if (child.settingsFor(.{}, true)) |settings| bridge.queueSettings(.{ .settings = settings });
    try std.testing.expect(!bridge.sound.disc_allowed);
    _ = try app.message(&net, a, 0, .{ .kind = .switch_cancelled });
    try std.testing.expect(!child.closing and child.replacement == null);
    _ = try bridge.sound.command(.{
        .io = io,
        .gpa = gpa,
        .paths = .{ .master = "", .root = "" },
        .wake = &bridge.wake,
    }, &.{ .offset = 0, .raw = "", .kind = .command, .name = "!", .args = &.{ "sound", "cdplay", "7" } });
    try std.testing.expect(bridge.sound.disc_worker == null);

    child.closing = true;
    const tracing: Settings = .{ .trace_shiori = true, .audio_cd = true };
    const farewell = child.settingsFor(tracing, true) orelse return error.MissingSettings;
    try std.testing.expect(farewell.trace_shiori and !farewell.audio_cd);
    child.replacement = .{ .name = "", .path = try gpa.dupe(u8, "/first") };
    try std.testing.expect(!child.settingsFor(tracing, true).?.audio_cd);
}

test "headless web consent reuses only a live installation's exact origin and respects program mode changes" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.createDirPath(io, "shell/master");
    const descriptor = "ghost/master/descript.txt";
    try tmp.dir.writeFile(io, .{ .sub_path = descriptor, .data = "name,Test\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/shiori.dll", .data = "" });
    var inst: Instance = undefined;
    inst.io = io;
    inst.id = @splat('a');
    inst.closing = false;
    inst.disconnected = false;
    inst.inspector = null;
    inst.permission_mode = .ssp;
    inst.g = try ghost.load(io, a, base);
    inst.profile_owner = try user.Owner.current(io, &inst.g);
    const origin = "http://localhost:8181";
    try personal.grantWebOrigin(io, a, base, inst.g.root, inst.profile_owner.?, origin);
    try std.testing.expect(launchPreferences(io, a, base, inst.g.root, .{}).choices.web_origins == null);

    const cases = [_]struct { origin: ?Bytes, allowed: bool }{
        .{ .origin = origin, .allowed = true },
        .{ .origin = "http://localhost:8182", .allowed = false },
        .{ .origin = null, .allowed = false },
    };
    {
        const replies = try tmp.dir.createFile(io, "replies", .{});
        defer replies.close(io);
        for (0..cases.len + 4) |_| try ipc.send(io, replies, .response, "");
    }
    const replies = try tmp.dir.openFile(io, "replies", .{});
    defer replies.close(io);
    const signals = try tmp.dir.createFile(io, "signals", .{});
    defer signals.close(io);
    inst.client = .{ .child = undefined, .allocator = a, .ready = "", .ghost = true };
    inst.client.child.id = null;
    inst.client.child.stdin = signals;
    inst.client.child.stdout = replies;
    var app: App = undefined;
    app.io = io;
    app.base = base;
    app.opts = .{ .headless = true };
    app.settings = .{ .language = lang.currentCode() };
    app.saved = app.settings;
    app.cached = null;
    app.unsaved = false;
    app.ghost_window = null;
    app.instances[0] = &inst;
    app.count = 1;
    app.quitting = false;
    var net: Network = undefined;
    var request = relay.Notice{ .kind = .web_permission, .scope = 12, .target = origin };
    for (cases) |case| {
        request.web_origin = case.origin;
        _ = try app.message(&net, a, 0, request);
    }
    request.web_origin = origin;
    inst.permission_mode = .restricted;
    _ = try app.message(&net, a, 0, request);
    inst.permission_mode = .ssp;
    try tmp.dir.writeFile(io, .{ .sub_path = descriptor, .data = "name,Replacement\n" });
    _ = try app.message(&net, a, 0, request);
    try tmp.dir.writeFile(io, .{ .sub_path = descriptor, .data = "name,Test\n" });
    var draft = app.settings;
    draft.program_mode = .restricted;
    app.applySettings(a, .{ .apply = draft });
    _ = try app.message(&net, a, 0, request);

    const file = try tmp.dir.openFile(io, "signals", .{});
    defer file.close(io);
    for (0..cases.len + 4) |i| {
        const frame = try ipc.receive(io, a, file) orelse return error.MissingConsent;
        const notice = try relay.decode(relay.Notice, a, frame.payload);
        if (i == cases.len + 2) {
            try std.testing.expectEqual(.settings, notice.kind);
            try std.testing.expectEqual(.restricted, notice.settings.?.program_mode);
        } else {
            try std.testing.expectEqual(.web_decision, notice.kind);
            try std.testing.expectEqual(request.scope, notice.scope);
            try std.testing.expectEqual(i < cases.len and cases[i].allowed, notice.web_allowed.?);
        }
    }
}

test "web consent reply to a stopped resident does not interrupt a second resident's notices" {
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var stopped: Instance = undefined;
    stopped.io = std.testing.io;
    stopped.id = @splat('a');
    stopped.closing = false;
    stopped.disconnected = false;
    stopped.permission_mode = .ssp;
    stopped.client = .{ .child = undefined, .allocator = std.testing.allocator, .ready = "", .ghost = true, .aborted = true };
    var second: Instance = undefined;
    var app: App = undefined;
    app.instances[0] = &stopped;
    app.instances[1] = &second;
    app.count = 2;
    app.quitting = false;
    app.opts = .{ .headless = true };
    app.settings = .{};
    app.manager.dirty = false;
    var net: Network = undefined;
    try std.testing.expect(!try app.message(&net, a, 0, .{ .kind = .web_permission, .scope = 12 }));
    _ = try app.message(&net, a, 1, .{ .kind = .explorer_changed });
    try std.testing.expect(app.manager.dirty and app.count == 2 and !app.quitting);
}

test "vanish supervisor revokes a cancelled ticket and ignores delayed or forged completion" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/demo/ghost/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/demo/ghost/master/descript.txt", .data = "name,Local Ghost\n" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const packs = try library.list(io, a, base, .ghost);
    const path = packs[0].path;
    var child: Instance = undefined;
    child.closing = false;
    child.ticket = try vanish.Ticket.ask(std.testing.allocator, a, 2, try vanish.Bound.capture(io, packs, path), null, "Local Ghost", "Local", struct {
        fn confirm(_: Bytes) !bool {
            return true;
        }
    }.confirm);
    defer child.cancelVanish();
    var app: App = undefined;
    app.instances[0] = &child;
    app.quitting = false;
    var net = Network.init(io, std.testing.allocator, null, false, .off, null);
    defer net.shutdown();
    _ = try app.message(&net, a, 0, .{ .kind = .vanish_ready, .vanish_id = 1 });
    try std.testing.expect(!child.closing);
    _ = try app.message(&net, a, 0, .{ .kind = .vanish_abort, .vanish_id = 2 });
    _ = try app.message(&net, a, 0, .{ .kind = .vanish_ready, .vanish_id = 2 });
    try std.testing.expect(child.ticket == null and !child.closing);
    try tmp.dir.access(io, "ghost/demo/ghost/master/descript.txt", .{});
}

test "script install retains a finished download until Messenger admits the callback or the owner leaves" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "download.nar" });
    const url = "https://example.org/download.nar";
    const input = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (input) |fd| Io.Threaded.closeFd(fd);
    const output = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer for (output) |fd| Io.Threaded.closeFd(fd);
    const receiver: Io.File = .{ .handle = input[0], .flags = .{ .nonblocking = false } };
    const sender: Io.File = .{ .handle = output[1], .flags = .{ .nonblocking = false } };
    var inst: Instance = undefined;
    inst.id = @splat('a');
    inst.io = io;
    inst.closing = false;
    inst.disconnected = false;
    inst.client = .{ .child = undefined, .allocator = gpa, .ready = "", .ghost = true };
    inst.client.child.stdin = .{ .handle = input[1], .flags = .{ .nonblocking = false } };
    inst.client.child.stdout = .{ .handle = output[0], .flags = .{ .nonblocking = false } };
    var app: App = undefined;
    app.io = io;
    app.count = 1;
    app.instances[0] = &inst;
    app.quitting = false;
    app.manager.job = null;
    // A reservation acquired during the transfer prevents real installation.
    app.reserved_packages = &.{"reserved"};

    for ([_]enum { received, failed, rejected, replaced }{ .received, .failed, .rejected, .replaced }) |outcome| {
        try tmp.dir.writeFile(io, .{ .sub_path = "download.nar", .data = "archive" });
        const job = try gpa.create(Download);
        job.* = .{
            .io = io,
            .gpa = gpa,
            .owner = inst.id,
            .scope = 3,
            .depth = 4,
            .path = try gpa.dupe(u8, path),
            .request = .{ .kind = .nar, .value = try gpa.dupe(u8, url), .status = 503 },
            .task = .{ .any_future = null, .result = if (outcome == .failed) error.HttpFailure else {} },
        };
        job.done.set(io);
        app.download = job;
        defer if (app.download) |pending| pending.destroy();
        try ipc.send(io, sender, .failure, "PackageBusy");
        try app.finishDownload(a);
        const first = try relay.decode(relay.Notice, a, (try ipc.receive(io, a, receiver)).?.payload);
        try std.testing.expectEqual(.install_url, first.kind);
        try std.testing.expectEqual(4, first.depth);
        try std.testing.expectEqualStrings(if (outcome == .failed) "OnURLDropFailure" else "OnURLDropped", first.event.?.id);
        try std.testing.expect(app.download == job);
        try std.testing.expectEqualStrings("archive", try tmp.dir.readFileAlloc(io, "download.nar", a, .limited(64)));

        if (outcome == .replaced) {
            inst.id = @splat('b');
            try app.finishDownload(a);
        } else {
            if (outcome == .rejected) {
                try ipc.send(io, sender, .failure, "InvalidShioriResponse");
                try std.testing.expectError(error.InvalidShioriResponse, app.finishDownload(a));
            } else {
                try ipc.send(io, sender, .response, "");
                if (outcome == .received) try ipc.send(io, sender, .response, "");
                try app.finishDownload(a);
            }
            const retry = try relay.decode(relay.Notice, a, (try ipc.receive(io, a, receiver)).?.payload);
            try std.testing.expectEqualDeep(first, retry);
            if (outcome == .received) {
                const result = try relay.decode(relay.Notice, a, (try ipc.receive(io, a, receiver)).?.payload);
                try std.testing.expectEqual(.install_error, result.kind);
                try std.testing.expectEqualStrings("PackageBusy", result.target);
            }
        }
        try std.testing.expect(app.download == null);
        try std.testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "download.nar", .{}));
    }
}

test "script install cancels an orphaned download without publishing or retaining a temporary archive" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(base);
    // Invalid scheme: even if the worker wins the cancellation race it
    // cannot contact a server or run a child.
    var app: App = undefined;
    app.count = 0;
    app.quitting = false;
    app.io = io;
    const job = try Download.start(io, gpa, base, @splat('a'), 3, 1, .{ .kind = .nar, .value = "file:///never" });
    app.download = job;
    const path = try gpa.dupe(u8, job.path);
    defer gpa.free(path);
    try app.finishDownload(gpa);
    try std.testing.expect(app.download == null);
    try std.testing.expectError(error.FileNotFound, Io.Dir.cwd().statFile(io, path, .{}));
}

test "script install headless request refuses to inspect a selected file even when the recipient disconnects" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "not.nar", .data = "invalid" });
    const path = try tmp.dir.realPathFileAlloc(io, "not.nar", a);
    var inst: Instance = undefined;
    inst.closing = false;
    inst.disconnected = false;
    inst.io = io;
    inst.client = .{ .child = undefined, .allocator = a, .ready = "", .ghost = true, .closing = true };
    var app: App = undefined;
    app.io = io;
    app.count = 0;
    app.quitting = false;
    app.opts = .{ .headless = true };
    app.manager.job = null;
    app.reserved_packages = &.{};
    app.download = null;
    try std.testing.expectError(error.ChildDisconnected, app.requestInstall(a, &inst, .{ .kind = .request_install, .others = &.{ "path", path } }));
    try std.testing.expectError(error.GhostNotFound, app.openEventLink(a, "x-ukagaka-link:type=event&ghost=Nobody&info=hello"));
}

test "context help follows the same resident through reordering but not owner replacement or close" {
    var first: Instance = undefined;
    first.id = @splat('A');
    first.closing = false;
    first.disconnected = false;
    var second: Instance = undefined;
    second.id = @splat('B');
    second.closing = false;
    second.disconnected = false;
    var app: App = undefined;
    app.count = 2;
    app.instances[0] = &first;
    app.instances[1] = &second;
    app.settings_owner = first.id;
    const requested = app.settings_owner.?;
    std.mem.swap(*Instance, &app.instances[0], &app.instances[1]);
    try std.testing.expect(app.helpRecipient(requested) == &first);
    app.settings_owner = second.id;
    try std.testing.expect(app.helpRecipient(requested) == null);
    app.settings_owner = first.id;
    first.closing = true;
    try std.testing.expect(app.helpRecipient(requested) == null);
    app.count = 1;
    try std.testing.expect(app.helpRecipient(requested) == null);
}

test "inspector drops a stale open after revocation and forgets the old resident on shutdown" {
    const c = @import("ui/wx.zig").c;
    const Closed = struct {
        fn destroy(view: ?*c.YasspInspector) callconv(.c) void {
            const closed: *bool = @ptrCast(view.?);
            closed.* = true;
        }
    };
    var closed = false;
    var inst: Instance = undefined;
    inst.closing = false;
    inst.disconnected = false;
    inst.inspector = .{ .api = &.{ .destroy = Closed.destroy }, .view = @ptrCast(&closed) };
    var app: App = undefined;
    app.opts = .{};
    app.quitting = false;
    app.settings = .{};
    app.settings_window = null;
    app.ghost_window = null;
    app.logs = .{};
    app.chat = null;
    app.manager.view = null;
    app.manager.calendar_open = false;
    app.ghost_usage = .{};
    app.balloon_usage = .{};
    app.readers = .{};
    inst.ai_graph = .{};
    app.settings.developer = true;
    app.instances[0] = &inst;
    app.count = 1;
    try std.testing.expect(app.windowsVisible());
    inst.closing = true;
    app.pumpInspectors(std.testing.allocator);
    try std.testing.expect(closed);
    try std.testing.expect(!app.windowsVisible());
    app.settings.developer = false;
    inst.closing = false;
    try app.openInspector(std.testing.allocator, &inst, "shiorirequest", 0);
    try std.testing.expect(inst.inspector == null);
    app.settings.developer = true;
    inst.closing = true;
    try app.openInspector(std.testing.allocator, &inst, "developer", 0);
    try std.testing.expect(inst.inspector == null);
    inst.closing = false;
    app.opts.headless = true;
    try app.openInspector(std.testing.allocator, &inst, "surfacetest", 0);
    try std.testing.expect(inst.inspector == null);
}

test "installation dialogs cannot consent to truncated or invalid terms" {
    for ([_]Bytes{ "", "First\x00Last", "First\xffLast" }) |text| {
        try std.testing.expectError(error.DialogUnavailable, confirmTerms(std.testing.allocator, text));
    }
}

fn reviewInstall(a: Allocator, result: n.Result) anyerror!bool {
    if (ui == void) return false;
    for (result.items) |item| if (!requests.displayable(item.path)) return false;
    return ui.dialogs.installQuestion(.install_review, try nar.format(a, result));
}

fn confirmTerms(a: Allocator, text: Bytes) anyerror!bool {
    if (ui == void or text.len == 0 or std.mem.findScalar(u8, text, 0) != null or
        !std.unicode.utf8ValidateSlice(text)) return error.DialogUnavailable;
    return ui.dialogs.confirm(a, text);
}

fn printTerms(text: Bytes, selector: ?Bytes) void {
    const digest = std.fmt.bytesToHex(nar.termsId(text), .lower);
    const target = if (selector != null) " --ghost TARGET" else "";
    std.debug.print("{s}\n\nIf you agree, use: yassp --install --accept-terms {s} FILE.nar{s}\n", .{ text, digest, target });
}

fn installLocal(io: Io, gpa: Allocator, a: Allocator, base: Bytes, args: []const Bytes, encoding: @import("charset.zig").Fallback) !u8 {
    const positional = nar.isArchive(args[0]);
    var start: usize = @intFromBool(!positional);
    var approved: ?nar.TermsId = null;
    if (!positional and args.len > 1 and is(args[1], "--accept-terms")) {
        var id: nar.TermsId = undefined;
        if (args.len < 3 or args[2].len != 2 * id.len) return error.InvalidTermsId;
        _ = std.fmt.hexToBytes(&id, args[2]) catch return error.InvalidTermsId;
        approved = id;
        start = 3;
    }
    const selector = if (args.len >= start + 3 and is(args[args.len - 2], "--ghost")) args[args.len - 1] else null;
    const end = args.len - @as(usize, if (selector == null) 0 else 2);
    if (end <= start) return error.MissingArchive;
    if (approved != null and end != start + 1) return error.ExpectedSingleArchive;
    for (args[start..end]) |path| if (!nar.isArchive(path)) return error.UnsupportedArchive;
    var guard = try Guard.acquire(io, a, base);
    defer if (guard) |*owner| owner.close(io);
    var readers = documents.Windows{ .readme_fallback = encoding };
    defer readers.deinit();
    var scratch = Arena.init(gpa);
    defer scratch.deinit();
    for (args[start..end]) |path| {
        defer _ = scratch.reset(.free_all);
        const temp = scratch.allocator();
        const result = if (guard != null) blk: {
            var feedback: nar.Feedback = .{};
            const installed = nar.install(io, gpa, temp, base, path, .{
                .preferred = try nar.owner(io, temp, base, selector),
                .confirm = if (positional) confirmTerms else null,
                .accepted = approved,
            }, &feedback) catch |err| {
                if (err == error.TermsRequired) printTerms(feedback.terms, selector);
                return err;
            };
            if (positional and ui != void) readers.installedBalloons(io, temp, installed);
            break :blk try nar.format(temp, installed);
        } else blk: {
            // Only the owner writes to this profile. Forward an absolute file
            // name, not an event, script or the sender's current directory.
            if ((try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })).kind != .file) return error.InvalidArchivePath;
            const absolute = try Io.Dir.cwd().realPathFileAlloc(io, path, temp);
            var request = mail.Request{ .path = absolute, .preferred = selector, .accepted = approved, .show_readme = positional };
            var reply = try mail.submit(io, temp, base, request);
            if (reply.terms) {
                const accepted = if (positional) confirmTerms(temp, reply.text) catch |err| switch (err) {
                    error.DialogUnavailable => null,
                    else => return err,
                } else null;
                if (accepted == null) {
                    printTerms(reply.text, selector);
                    return error.TermsRequired;
                }
                if (!accepted.?) return error.TermsDeclined;
                request.accepted = nar.termsId(reply.text);
                reply = try mail.submit(io, temp, base, request);
            }
            if (!reply.ok) {
                std.log.err("install {s}: {s}", .{ path, reply.text });
                if (positional) alert(try std.fmt.allocPrint(temp, "{s}: {s}", .{ lang.text(.install_failed), reply.text }));
                return 1;
            }
            break :blk reply.text;
        };
        Io.File.stdout().writeStreamingAll(io, result) catch |err| {
            if (!positional) return err;
            if (windows and guard != null) alert(result);
        };
    }
    // A double-click without a running supervisor owns the reader pump,
    // but never keeps the profile lock while the user reads a document.
    if (ui != void and readers.count != 0) {
        if (guard) |*owner| owner.close(io);
        guard = null;
        while (readers.count != 0) {
            ui.wx.idle();
            readers.reap();
            if (readers.count != 0) try io.sleep(.fromMilliseconds(16), .awake);
        }
    }
    return 0;
}

pub fn loadLanguage(io: Io, a: Allocator, exe: Bytes, base: Bytes) !Settings {
    const saved = if (base.len == 0) Settings{} else Settings.load(io, a, base) catch |err| blk: {
        if (err == error.FileNotFound) break :blk Settings{};
        std.log.warn("cannot read settings: {t}", .{err});
        break :blk Settings.invalid;
    };
    try lang.init(io, a, exe, base, saved.language, &.{});
    @import("balloon/descriptor.zig").configure(saved.balloon_encoding);
    return saved;
}

pub fn launch(io: Io, gpa: Allocator, a: Allocator, env: *const std.process.Environ.Map, exe: Bytes, args: []const Bytes) !u8 {
    if (ui != void) ui.wx.configure(exe);
    if (args.len != 0 and requests.association(args[0])) {
        if (args.len != 1) return error.InvalidLink;
        _ = try requests.eventLink(a, args[0]);
        // Association dispatch must not launch a Ghost or create a profile.
        const base = try library.dataLocation(io, a, exe, env);
        const reply = try mail.submit(io, a, base, .{ .path = args[0] });
        return if (reply.ok) 0 else 1;
    }
    const installation = args.len != 0 and (is(args[0], "--install") or nar.isArchive(args[0]));
    const opts = if (installation) Options{} else try Options.parse(a, args);
    const base = if (opts.profile) |root| try library.openProfile(io, a, root) else try library.dataRoot(io, a, exe, env);
    const saved = try loadLanguage(io, a, exe, base);
    if (installation) {
        return installLocal(io, gpa, a, base, args, saved.readme_encoding) catch |err| {
            if (nar.isArchive(args[0]) and err != error.TermsDeclined and err != error.TermsRequired and err != error.TermsFontUnavailable)
                alert(try std.fmt.allocPrint(a, "{s} ({t})", .{ lang.text(.install_failed), err }));
            return err;
        };
    }
    if (opts.log_window and !saved.developer) return error.DeveloperDisabled;
    if (opts.trace) std.debug.print("profile: {s}\n", .{base});
    var guard = try Guard.launch(io, base, opts.explorer) orelse {
        std.debug.print("YASSP already running: {s}\n", .{base});
        return 0;
    };
    defer guard.close(io);
    if (ui != void and !opts.headless) _ = try ui.wx.get();
    const inventory = try library.inventory(io, a, base);
    const ghosts = inventory.ghosts;
    var inbox = try mail.Inbox.open(io, a, base);
    defer inbox.close(io);
    var app = App{
        .io = io,
        .gpa = gpa,
        .lifetime = a,
        .exe = exe,
        .base = base,
        .env = env,
        .opts = opts,
        .guard = guard,
        .inbox = inbox,
        .catalog = .init(gpa),
        .inventory = inventory,
        .saved = saved,
        .settings = saved.forLaunch(opts.share_media),
        .logs = .init(io, gpa, saved.developer and !opts.headless, opts.verbose, opts.log_shiori),
        .selected = if (opts.balloon) |b| try ExplicitBalloon.resolve(io, a, base, inventory, b) else null,
        .manager = try .init(io, gpa, base, exe),
    };
    defer app.logs.deinit();
    defer app.logs.collect(a);
    defer app.manager.deinit();
    app.manager.trace = app.logs.host.trace();
    app.manager.trace.log(.info, .system, "app.start", "headless={} installed={d}", .{ opts.headless, ghosts.len });
    defer app.status_source.close(io);
    defer if (app.pending_update) |*pending| pending.memory.deinit();
    app.readers.readme_fallback = saved.readme_encoding;
    defer app.readers.deinit();
    app.manager.readme_fallback = saved.readme_encoding;
    app.manager.proxy = @import("explorer/http.zig").Proxy.fromEnvironment(env);
    defer app.pickers.deinit();
    defer app.bin.close();
    defer app.closeGhostOptions();
    defer app.catalog.deinit();
    defer app.purgeCache();
    {
        var scratch = Arena.init(gpa);
        defer scratch.deinit();
        app.activity.load(io, gpa, scratch.allocator(), base, ghosts) catch |err| {
            std.log.warn("loading usage: {t}", .{err});
            app.activity_writable = false;
        };
    }
    defer app.activity.deinit(gpa);
    defer app.flushActivity(a);
    defer while (app.count > 0) app.remove(app.count - 1);
    if (opts.roots.len == 0 and !opts.headless and (opts.explorer or saved.choose_ghost or ghosts.len == 0)) {
        try app.chooseGhosts();
        if (app.count == 0) return 0;
    } else if (opts.roots.len == 0) {
        const last = try library.last(io, a, base);
        // A saved absolute path is not an instruction to execute arbitrary code.
        // Only a currently installed, enumerated package is eligible on double-click.
        if (last) |path| for (ghosts) |pack| {
            if (!is(path, pack.path)) continue;
            app.open(pack, .{}) catch |err| {
                if (builtin.os.tag == .linux and err == error.WinePrefixCancelled) return 0;
                std.log.warn("{s}: {t}", .{ pack.name, err });
            };
            break;
        };
        if (app.count == 0) if (App.remembered(ghosts, app.manager.store.data.ghost)) |pack| {
            if (last == null or !library.samePath(last.?, pack.path))
                app.open(pack, .{}) catch |err| {
                    if (builtin.os.tag == .linux and err == error.WinePrefixCancelled) return 0;
                    std.log.warn("{s}: {t}", .{ pack.name, err });
                };
        };
        if (app.count == 0) for (ghosts) |pack| {
            if (last != null and is(last.?, pack.path)) continue;
            app.open(pack, .{}) catch |err| {
                if (builtin.os.tag == .linux and err == error.WinePrefixCancelled) return 0;
                std.log.warn("{s}: {t}", .{ pack.name, err });
                continue;
            };
            break;
        };
    } else for (opts.roots) |selector| {
        const pack = try library.resolve(io, a, base, ghosts, selector);
        app.open(pack, .{}) catch |err| {
            if (builtin.os.tag == .linux and err == error.WinePrefixCancelled) {
                if (app.count == 0) return 0;
                break;
            }
            app.failed = true;
            std.log.err("cannot start {s}: {t}", .{ pack.name, err });
        };
    }
    if (app.count == 0) {
        announce(a, args.len == 0, base, error.NoGhostStarted);
        return 1;
    }
    if (opts.explorer and opts.roots.len != 0) try app.manager.request(a, app.instances[0].id, "ghost", false);
    try app.drive();
    return @intFromBool(app.failed);
}
