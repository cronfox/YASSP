//! The sole SHIORI caller for a resident Ghost. A normal reply starts a new
//! talk, an embed pushes a program, and a notification cannot speak via Value.
//! No wait, animation or user prompt blocks incoming events on this thread.
const std = @import("std");
const t = @import("live_types.zig");
const relay = @import("relay.zig");
const screen = @import("screen.zig");
const explorer = @import("explorer/live.zig");
const calendar = @import("explorer/calendar/delivery.zig");
const biff = @import("biff.zig");
const assets = @import("assets.zig");
const messenger = @import("messenger.zig");
const sntp = @import("sntp.zig");
const Change = @import("settings/personal.zig").Change;
const inspector = @import("settings/inspector.zig");
const profile_data = @import("settings/user_info.zig");
const DisplayRevision = @import("settings.zig").DisplayRevision;
const ipc = @import("ipc.zig");
const Channel = @import("worker.zig").Channel;
const reloads = @import("reload.zig");
const Ghost = @import("ghost.zig").Ghost;
const library = @import("library.zig");
const history = @import("history.zig");
const surface = @import("surface.zig");
const events = @import("events.zig");
const lifecycle = @import("lifecycle.zig");
const ghost_peers = @import("ghost_peers.zig");
const upgrade = @import("baseware_update.zig");
const directives = @import("directives.zig");
const peer_calls = @import("peer_calls.zig");
const translate = @import("translate.zig");
const sakura = @import("sakura.zig");
const interaction = @import("interaction.zig");
const pointing = @import("pointer.zig");
const drops = @import("drop.zig");
const nar = @import("nar.zig");
const menu = @import("menu.zig");
const voice = @import("voice.zig");
const lang = @import("i18n.zig");
const Stage = @import("stage.zig").Stage;
const appearance = @import("appearance.zig");
const scaling = @import("scaling.zig");
const window_move = @import("window_move.zig");
const Wallpaper = @import("wallpaper.zig").Request;
const Plugins = @import("plugin_events.zig").Plugins;
const Properties = @import("runtime_properties.zig").Properties;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Bytes = t.Bytes;
const Mode = enum { replace, embed, restart, web_reply, menu_resource, sntp_reply, restricted_link };
const DialogueMode = @import("dialogue_mode.zig").Mode;

// A retained link belongs to its original talk, not to a later \C continuation.
// Do not change SHIORI security headers just to restrict this desktop effect.
fn linkMode(link: t.Link) Mode {
    return if (link.wallpaper_script) .replace else .restricted_link;
}
const max_depth = 64;

fn is(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn speaks(reply: t.Answer) bool {
    return if (reply.script) |script| script.len != 0 else false;
}

fn privateScript(script: Bytes) bool {
    if (std.mem.find(u8, script, "--password") != null) return true;
    // A bare password question has no secret yet. Its other choices (e.g.
    // Skip) must still be able to close the local editor. Keep defaults,
    // references and ambiguous syntax private, even before the box opens.
    var rest = script;
    const marker = "passwordinput";
    while (std.mem.find(u8, rest, marker)) |at| {
        const tail = std.mem.cutPrefix(u8, rest[at + marker.len ..], ",") orelse return true;
        const fields, const next = std.mem.cutScalar(u8, tail, ']') orelse return true;
        rest = next;
        if (std.mem.findAny(u8, fields, "\"\\[") != null) return true;
        if (std.mem.cutScalar(u8, fields, ',')) |pair| {
            if (std.mem.findNone(u8, pair[1], "-0123456789") != null) return true;
        }
    }
    return false;
}

fn privateReferences(values: []const ?Bytes) bool {
    for (values) |value| if (privateScript(value orelse continue)) return true;
    return false;
}

fn refs(a: Allocator, args: []const Bytes) ![]const ?Bytes {
    const out = try a.alloc(?Bytes, args.len);
    for (out, args) |*dst, src| dst.* = src;
    return out;
}

/// Script-originated arguments may point into the program about to be
/// replaced, including by a nested ValueNotify. Preserve them for this call.
fn detached(a: Allocator, event: t.Event) !t.Event {
    var result = event;
    result.id = try a.dupe(u8, event.id);
    const args = try a.alloc(?Bytes, event.refs.len);
    for (args, event.refs) |*dst, src| dst.* = if (src) |v| try a.dupe(u8, v) else null;
    result.refs = args;
    return result;
}

fn installScript(a: Allocator, label: Bytes, detail: ?Bytes) !Bytes {
    var script: std.ArrayList(u8) = .empty;
    // The numeric scope command cannot absorb a following name[argument]
    // as an extension of the quick-display command.
    try script.appendSlice(a, "\\_q\\0");
    try translate.appendText(a, &script, label);
    if (detail) |reason| {
        try script.appendSlice(a, ": ");
        try translate.appendText(a, &script, reason);
    }
    try script.appendSlice(a, "\\e");
    return script.items;
}

test "install feedback displays a bracketed translation and literal script characters immediately" {
    var scratch = Arena.init(std.testing.allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    var player = @import("player.zig").Player.init(std.testing.allocator, 0, null);
    defer player.deinit();
    try player.start(try installScript(a, "NAR[OK]", "\\e%username"), true, 0);
    _ = try player.step(0);
    try std.testing.expectEqualStrings("NAR[OK]: \\e%username", (try player.actors(a))[0].text);
}

fn drainGestures(a: Allocator, session: *Session) !void {
    while (session.bridge.next()) |job| try session.consumeInput(a, job.input);
}

test "session dispatches changed display defaults per field and defers dialogue settings until the next talk" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "charset,UTF-8\n" });
    const g: Ghost = .{ .root = path, .name = "Test", .sakura = "A", .kero = "", .dll = "", .shell = path, .default_surface = 0, .charset = "UTF-8", .alpha = null };
    var jobs: [4]relay.Job = undefined;
    var bridge: relay.Bridge = .{
        .io = io,
        .gpa = gpa,
        .jobs = .initBuffer(&jobs),
        .config = .{
            .base = path,
            .headless = false,
            .trace = false,
            .identity = .{ .name = g.name, .sakura = g.sakura, .id = "test", .shell = .{ .name = "Day", .path = path }, .balloon = .{ .name = "", .path = "" } },
            .settings = .{ .language = lang.currentCode(), .shell_scale = 125, .balloon_scale = 90, .topmost = true, .text_speed = 25, .balloon_timeout = 120 },
        },
    };
    defer bridge.deinit();
    var session: Session = .{
        .io = io,
        .gpa = gpa,
        .exe = "",
        .lifetime = a,
        .bridge = &bridge,
        .channel = null,
        .client = .{ .charset = g.charset, .context = &bridge, .call = struct {
            fn scaling(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
                if (std.mem.find(u8, frame, "ID: OnShellScaling\r\n") == null and
                    std.mem.find(u8, frame, "ID: OnBalloonScaling\r\n") == null) return error.UnexpectedShioriRequest;
                return "SHIORI/3.0 204 No Content\r\n\r\n";
            }
        }.scaling },
        .stage = try Stage.init(&bridge, &g),
        .peers = .init(gpa),
        .observer = .init(gpa),
    };
    defer session.deinit();
    const stage = &session.stage;
    try stage.start("A\\![set,balloonwait,default]B\\![set,balloontimeout,42]\\![set,balloontimeout]", false, 0);
    try session.advance(0);
    try stage.publish(&session.properties, null, 0, &.{});
    var first = bridge.take() orelse return error.MissingFrame;
    defer first.memory.deinit();
    try std.testing.expect(first.topmost);
    try std.testing.expectEqual(125, first.scene.shell_scale);
    try std.testing.expectEqual(90, first.scene.balloon_scale);
    try std.testing.expectEqualStrings("A", first.scene.actors[0].text);

    _ = try session.control(a, .{ .kind = .topmost });
    _ = try session.control(a, .{ .kind = .shell_scale, .number = 150 });
    _ = try session.control(a, .{ .kind = .balloon_scale, .number = 75 });
    try stage.publish(&session.properties, null, 0, &.{});
    var edited = bridge.take() orelse return error.MissingFrame;
    defer edited.memory.deinit();
    try std.testing.expectEqual(75, edited.scene.balloon_scale);

    var settings = bridge.config.settings;
    settings.balloon_scale = 110;
    settings.text_speed = 0;
    settings.balloon_timeout = 0;
    settings.choice_timeout = 3;
    bridge.queueSettings(.{ .settings = settings });
    try session.applySettings(a, (bridge.next() orelse return error.MissingSettings).settings);
    try stage.publish(&session.properties, null, 0, &.{});
    var live = bridge.take() orelse return error.MissingFrame;
    defer live.memory.deinit();
    try std.testing.expect(!live.topmost);
    try std.testing.expectEqual(150, live.scene.shell_scale);
    try std.testing.expectEqual(110, live.scene.balloon_scale);
    try std.testing.expectEqual(first.generation, live.generation);
    try session.advance(49);
    try std.testing.expect(stage.player.busy);
    try session.advance(50);
    try std.testing.expectEqual(120_050, session.timeout_at);

    try stage.start("Immediate", false, 100);
    try session.advance(100);
    try std.testing.expect(!stage.player.busy and session.timeout_at == null);
    try stage.start("\\q[Yes,OnYes]", false, 200);
    try session.advance(200);
    try std.testing.expectEqual(3200, session.timeout_at);

    // A later Apply compares with the last accepted profile, not launch values.
    _ = try session.control(a, .{ .kind = .topmost });
    _ = try session.control(a, .{ .kind = .balloon_scale, .number = 80 });
    try stage.publish(&session.properties, null, 0, &.{});
    var before = bridge.take() orelse return error.MissingFrame;
    defer before.memory.deinit();
    try std.testing.expect(before.topmost);
    settings.topmost = false;
    settings.shell_scale = 95;
    settings.choice_timeout = 0;
    bridge.queueSettings(.{ .settings = settings });
    try session.applySettings(a, (bridge.next() orelse return error.MissingSettings).settings);
    try stage.publish(&session.properties, null, 0, &.{});
    var after = bridge.take() orelse return error.MissingFrame;
    defer after.memory.deinit();
    try std.testing.expect(!after.topmost);
    try std.testing.expectEqual(95, after.scene.shell_scale);
    try std.testing.expectEqual(80, after.scene.balloon_scale);
    try std.testing.expectEqual(3200, session.timeout_at);

    // While SHIORI is busy the same field may be changed, reset, and
    // superseded again from the menu. Preserve the order per field.
    _ = try session.control(a, .{ .kind = .shell_scale, .number = 150 });
    try bridge.post(.{ .input = .{ .kind = .tick, .offscreen = true } });
    try bridge.post(.{ .input = .{ .kind = .tick }, .control = .{ .kind = .shell_scale, .number = 175 } });
    try bridge.post(.{ .input = .{ .kind = .tick }, .control = .{ .kind = .balloon_scale, .number = 90 } });
    settings.shell_scale = 125;
    settings.topmost = true;
    settings.display_revision = .{ .topmost = 4, .balloon_scale = 2 };
    bridge.queueSettings(.{ .settings = settings });
    settings.shell_scale = 95;
    bridge.queueSettings(.{ .settings = settings });
    try bridge.post(.{ .input = .{ .kind = .tick }, .control = .{ .kind = .topmost } });
    settings.ghost_menu = false;
    bridge.queueSettings(.{ .settings = settings });
    try session.applySettings(a, (bridge.next() orelse return error.MissingSettings).settings);
    try drainGestures(a, &session);
    try stage.publish(&session.properties, null, 0, &.{});
    var combined = bridge.take() orelse return error.MissingFrame;
    defer combined.memory.deinit();
    try std.testing.expectEqual(95, combined.scene.shell_scale);
    try std.testing.expectEqual(90, combined.scene.balloon_scale);
    try std.testing.expect(!combined.topmost);
    var edits = std.mem.tokenizeScalar(u8, try bridge.poll(a), '\n');
    const scale = try relay.decode(relay.Notice, a, edits.next().?);
    try std.testing.expectEqual(90, scale.personal.?.balloon_scale);
    try std.testing.expectEqual(2, scale.display_revision.?.balloon_scale);
    const pin = try relay.decode(relay.Notice, a, edits.next().?);
    try std.testing.expect(!pin.personal.?.topmost);
    try std.testing.expectEqual(4, pin.display_revision.?.topmost);
    try std.testing.expect(edits.next() == null);
    // Cancelling a menu action must not introduce a synthetic geometry report.
    try std.testing.expect(session.offscreen);
    try stage.start("\\q[No,OnNo]", false, 300);
    try session.advance(300);
    try std.testing.expect(session.timeout_at == null);
}

test "only accepted manual choices persist and survive a round trip between Shells" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "Night");
    const descriptor =
        \\charset,UTF-8
        \\sakura.bindgroup4.name,Pin,Red
        \\sakura.bindgroup4.default,1
        \\sakura.bindgroup4.addid,7
        \\sakura.bindgroup5.name,Pin,Blue
        \\kero.bindgroup1.name,Hat,Red
        \\kero.bindgroup2.name,Hat,Blue
        \\kero.bindgroup2.addid,3
        \\kero.bindoption.group,Hat,mustselect
    ;
    for ([_]Bytes{ "descript.txt", "Night/descript.txt" }) |name|
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = descriptor });
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    const day: t.Pack = .{ .name = "Day", .path = path };
    const night: t.Pack = .{ .name = "Night", .path = try tmp.dir.realPathFileAlloc(io, "Night", a) };
    const g: Ghost = .{ .root = path, .name = "Test", .sakura = "A", .kero = "B", .dll = "", .shell = path, .default_surface = 0, .charset = "UTF-8", .alpha = null };
    var bridge: relay.Bridge = .{
        .io = io,
        .gpa = gpa,
        .jobs = undefined,
        .config = .{
            .base = path,
            .headless = false,
            .trace = false,
            .identity = .{ .name = g.name, .sakura = g.sakura, .id = "test", .shell = day, .shells = &.{ day, night }, .balloon = day, .balloons = &.{night} },
            .settings = .{ .topmost = true, .shell_scale = 80, .balloon_scale = 70, .display_revision = .{ .shell_scale = 6 } },
            .personal = .{
                .topmost = false,
                .shell_scale = 150,
                .pinned = .{ .shell_scale = true },
                .dress = &.{.{ .shell = path, .scope = 1, .id = 2, .category = "Hat", .name = "Blue", .selected = true }},
            },
        },
    };
    defer bridge.deinit();
    var session: Session = .{
        .io = io,
        .gpa = gpa,
        .exe = "",
        .lifetime = a,
        .bridge = &bridge,
        .channel = null,
        .client = .{ .charset = g.charset, .context = &bridge, .call = struct {
            fn silent(_: *anyopaque, _: Allocator, _: Bytes) !Bytes {
                return "SHIORI/3.0 204 No Content\r\n\r\n";
            }
        }.silent },
        .stage = try Stage.init(&bridge, &g),
        .peers = .init(gpa),
        .observer = .init(gpa),
    };
    defer session.deinit();
    const stage = &session.stage;
    try std.testing.expect(!stage.display.topmost);
    try std.testing.expectEqual(150, stage.display.shell_scale);
    try std.testing.expectEqual(70, stage.display.balloon_scale);
    var actor: t.Actor = .{ .scope = 1 };
    try stage.outfit.wardrobe.apply(a, &actor);
    try std.testing.expectEqualSlices(u32, &.{ 3, 2 }, actor.binds);

    try session.userControl(a, t.Control.dress(path, stage.shell_revision, 1, 2, true));
    try session.userControl(a, .{ .kind = .shell, .value = "gone" });
    try session.userControl(a, .{ .kind = .balloon, .value = "gone" });
    _ = try session.control(a, .{ .kind = .reset });
    try std.testing.expectEqualStrings("", try bridge.poll(a));

    try session.gesture(a, .{ .input = .{ .kind = .tick }, .control = t.Control.dress(path, stage.shell_revision, 1, 1, false) });
    try session.userControl(a, .{ .kind = .shell, .value = "Night" });
    try session.userControl(a, .{ .kind = .balloon, .value = "Night" });
    try session.gesture(a, .{ .input = .{ .kind = .key, .ctrl = true, .shift = true, .vk = 123 } });
    var notices = std.mem.tokenizeScalar(u8, try bridge.poll(a), '\n');
    try std.testing.expectEqual(.explorer_changed, (try relay.decode(relay.Notice, a, notices.next().?)).kind);
    const outfit = try relay.decode(relay.Notice, a, notices.next().?);
    try std.testing.expectEqual(6, outfit.display_revision.?.shell_scale);
    const chosen = outfit.personal.?.dress;
    try std.testing.expectEqualStrings(path, chosen.shell);
    try std.testing.expectEqual(1, chosen.scope);
    try std.testing.expectEqual(1, chosen.id);
    try std.testing.expectEqualStrings("Hat", chosen.category);
    try std.testing.expectEqualStrings("Red", chosen.name);
    try std.testing.expect(chosen.selected);
    try std.testing.expectEqualStrings(night.path, (try relay.decode(relay.Notice, a, notices.next().?)).personal.?.shell);
    try std.testing.expectEqualStrings(night.path, (try relay.decode(relay.Notice, a, notices.next().?)).used.?.entry.pack.path);
    try std.testing.expectEqualStrings(night.path, (try relay.decode(relay.Notice, a, notices.next().?)).personal.?.balloon);
    try std.testing.expect((try relay.decode(relay.Notice, a, notices.next().?)).personal.? == .reset_positions);
    try std.testing.expect(notices.next() == null);

    // Clearing an exclusive, optional category must not bring the descriptor
    // default (or its dependent layer) back when the Shell is reloaded.
    for ([_]bool{ false, true }) |enabled| try session.userControl(a, t.Control.dress(night.path, stage.shell_revision, 0, 5, enabled));
    var pins = std.mem.tokenizeScalar(u8, try bridge.poll(a), '\n');
    try std.testing.expectEqual(.explorer_changed, (try relay.decode(relay.Notice, a, pins.next().?)).kind);
    try std.testing.expect((try relay.decode(relay.Notice, a, pins.next().?)).personal.?.dress.selected);
    const removed = (try relay.decode(relay.Notice, a, pins.next().?)).personal.?.dress;
    try std.testing.expect(!removed.selected and removed.clear_category);
    _ = try session.control(a, .{ .kind = .shell, .value = "Day" });
    try stage.outfit.wardrobe.apply(a, &actor);
    try std.testing.expectEqualSlices(u32, &.{1}, actor.binds);
    _ = try session.control(a, .{ .kind = .bind, .scope = 1, .args = &.{ "bind", "Hat", "Blue", "1" } });
    _ = try session.control(a, .{ .kind = .shell, .value = "Night" });
    _ = try session.control(a, .{ .kind = .shell, .value = "Day" });
    try stage.outfit.wardrobe.apply(a, &actor);
    try std.testing.expectEqualSlices(u32, &.{1}, actor.binds);
    _ = try session.control(a, .{ .kind = .shell, .value = "Night" });
    actor.scope = 0;
    try stage.outfit.wardrobe.apply(a, &actor);
    try std.testing.expectEqual(0, actor.binds.len);
    try std.testing.expectEqual(.explorer_changed, (try relay.decode(relay.Notice, a, try bridge.poll(a))).kind);

    // A pin loaded at launch still applies to this Ghost after changing Shells.
    stage.applySettings(&.{
        .settings = .{ .shell_scale = 100, .balloon_scale = 110, .display_revision = .{ .shell_scale = 7 } },
        .changed = .{ .shell_scale = true, .balloon_scale = true },
    });
    try std.testing.expectEqual(150, stage.display.shell_scale);
    try std.testing.expectEqual(110, stage.display.balloon_scale);
}

test "first-run prompts share the balloon with choices and F2 follows the Ghost's reply" {
    const Peer = struct {
        const Turn = struct {
            id: Bytes,
            notify: bool = false,
            opening: ?Bytes = null,
            fields: Bytes = "",
            script: ?Bytes = null,
        };
        const turns = [_]Turn{
            .{ .id = "OnFirstBoot", .fields = "BaseID: OnBoot\r\n", .script = "\\q[First,OnWrong]\\_w[250]\\t\\xWelcome\\x\\q[Next,OnNextPage]\\xWrong" },
            .{ .id = "OnChoiceEnter", .fields = "Reference0: First\r\nReference1: OnWrong\r\n" },
            .{ .id = "balloon_tooltip", .fields = "Reference0: First\r\nReference1: OnWrong\r\n" },
            .{ .id = "OnNextPage", .script = "Ready" },
            .{ .id = "OnSecondChange", .fields = "Reference3: 1\r\n", .script = "Name?\\q[Skip,skip]\\![set,choicetimeout,0]\\![open,inputbox,OnAlias,-1]" },
            .{ .id = "inputbox.autocomplete", .opening = "opening(input)", .fields = "Reference0: inputbox\r\nReference1: OnAlias\r\n", .script = "青空\x01青海" },
            .{ .id = "OnSecondChange", .notify = true, .opening = "opening(input)", .fields = "Reference3: 0\r\n", .script = "Ignored" },
            .{ .id = "OnAlias", .fields = "Reference0: 青空\r\nReference1: \r\n", .script = "Saved" },
            .{ .id = "OnSecondChange", .fields = "Reference3: 1\r\n", .script = "Code?\\q[Skip,skip,step2,\"\\![close,inputbox,OnCode]\"]\\![set,balloontimeout,0]\\![open,passwordinput,OnCode,-1]" },
            .{ .id = "OnChoiceSelectEx", .opening = "opening(input)", .fields = "Reference0: Skip\r\nReference1: skip\r\nReference2: step2\r\nReference3: \\![close,inputbox,OnCode]\r\n", .script = "\\![close,inputbox,OnCode]\\![raise,OnReady]" },
            .{ .id = "OnReady", .script = "\\q[More,OnMore]\\![set,choicetimeout,125]" },
            .{ .id = "OnMore", .script = "\\![open,inputbox,task,-1]\\![close,inputbox,other]" },
            .{ .id = "inputbox.autocomplete", .opening = "opening(input)", .fields = "Reference0: inputbox\r\nReference1: task\r\n" },
            .{ .id = "OnUserInputCancel", .fields = "Reference0: task\r\nReference1: close\r\nReference2: \r\n" },
            .{ .id = "OnKeyPress", .fields = "Reference0: f2\r\nReference1: 113\r\n" },
            .{ .id = "OnKeyPress", .fields = "Reference0: f2\r\nReference1: 113\r\n", .script = "\\![open,communicatebox,--limit=0]" },
            .{ .id = "inputbox.autocomplete", .opening = "opening(communicate)", .fields = "Reference0: communicatebox\r\n" },
            .{ .id = "OnSecondChange", .notify = true, .opening = "opening(communicate)", .fields = "Reference3: 0\r\n" },
            .{ .id = "OnCommunicate", .fields = "Reference0: user\r\nReference1: 你好\r\n", .script = "\\q[Continue,OnContinue]" },
            .{ .id = "OnContinue", .script = "\\![open,passwordinput,OnCode,-1]" },
            .{ .id = "OnCode", .fields = "Reference0: 星\r\nReference1: \r\n", .script = "星\\![set,balloontimeout,25]" },
            .{ .id = "OnBalloonTimeout", .fields = "Reference0: 星\\![set,balloontimeout,25]\r\n", .script = "Finished" },
            .{ .id = "OnTeachStart", .opening = "opening(teach)" },
            .{ .id = "inputbox.autocomplete", .opening = "opening(teach)", .fields = "Reference0: teachbox\r\n" },
            .{ .id = "inputbox.autocomplete", .opening = "opening(communicate)", .fields = "Reference0: communicatebox\r\n" },
            .{ .id = "OnUserInputCancel", .fields = "Reference0: OnSlider\r\nReference1: timeout\r\nReference2: -1,3\r\nReference3: note\r\n" },
            .{ .id = "OnUserInput", .fields = "Reference0: OnSlider\r\nReference1: timeout\r\nReference2: -1,3\r\nReference3: note\r\n" },
            .{ .id = "OnDay", .fields = "Reference0: 2024,2,29\r\nReference1: \r\nReference2: date\r\n" },
            .{ .id = "OnUserInputCancel", .fields = "Reference0: OnTimer\r\nReference1: close\r\nReference2: \r\n" },
            .{ .id = "OnUserInputCancel", .fields = "Reference0: silence\r\nReference1: timeout\r\nReference2: \r\n", .script = "Expired" },
            .{ .id = "OnPromptRestart", .script = "Password?\\![open,passwordinput,OnPass,--text=\"private\"]\\![set,balloontimeout,100]" },
            .{ .id = "OnBalloonTimeout", .opening = "opening(input)", .fields = "Reference0: Password?\\![open,passwordinput,OnPass,--text=\"private\"]", .script = "Done" },
        };
        next: usize = 0,

        fn call(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID") orelse return error.MissingEvent;
            const empty = "SHIORI/3.0 204 No Content\r\n\r\n";
            if (is(id, "OnTranslate")) return empty;
            if (is(id, "sliderinput.defaultleft")) return "SHIORI/3.0 200 OK\r\nValue: -115\r\n\r\n";
            if (is(id, "sliderinput.defaulttop")) return "SHIORI/3.0 200 OK\r\nValue: 143\r\n\r\n";
            if (std.mem.endsWith(u8, id, ".defaultleft") or std.mem.endsWith(u8, id, ".defaulttop")) return empty;
            if (is(id, "inputbox.autocomplete") and !is(msg.get("Reference0") orelse "", "inputbox"))
                try std.testing.expect(msg.get("Reference1") == null);
            if (self.next == turns.len) return error.UnexpectedEvent;
            const turn = turns[self.next];
            // Do not retain or print requests, even on a failed assertion.
            try std.testing.expect(is(id, turn.id));
            try std.testing.expect(is(msg.method.?, if (turn.notify) "NOTIFY" else "GET"));
            try std.testing.expect(std.mem.find(u8, raw, turn.fields) != null);
            const status = msg.get("Status") orelse return error.MissingStatus;
            if (turn.opening) |flag| {
                try std.testing.expect(std.mem.find(u8, status, flag) != null);
            } else try std.testing.expect(std.mem.find(u8, status, "opening(") == null);
            self.next += 1;
            const script = turn.script orelse return empty;
            return a.print("SHIORI/3.0 200 OK\r\nValue: {s}\r\n\r\n", .{script});
        }
    };
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "charset,UTF-8\n" });
    const g: Ghost = .{ .root = path, .name = "Test", .sakura = "A", .kero = "", .dll = "", .shell = path, .default_surface = 0, .charset = "UTF-8", .alpha = null };
    var bridge: relay.Bridge = .{
        .io = io,
        .gpa = gpa,
        .jobs = .empty,
        .config = .{
            .base = path,
            .headless = false,
            .trace = false,
            .identity = .{ .name = g.name, .sakura = g.sakura, .id = "test", .shell = .{ .name = "Day", .path = path }, .balloon = .{ .name = "", .path = "" }, .first = true },
            .settings = .{ .text_speed = 0, .choice_timeout = 3 },
        },
    };
    defer bridge.deinit();
    var peer: Peer = .{};
    var s: Session = .{
        .io = io,
        .gpa = gpa,
        .exe = "",
        .lifetime = a,
        .bridge = &bridge,
        .channel = null,
        .client = .{ .charset = g.charset, .context = &peer, .call = Peer.call },
        .stage = try Stage.init(&bridge, &g),
        .peers = .init(gpa),
        .observer = .init(gpa),
    };
    defer s.deinit();
    const stage = &s.stage;
    const enter: relay.Gesture = .{ .input = .{ .kind = .key, .vk = 13 } };
    const f2: relay.Gesture = .{ .input = .{ .kind = .key, .vk = 113 } };
    const type_code: relay.Gesture = .{ .input = .{ .kind = .text, .text = "星" } };
    try lifecycle.boot(a, s.dispatcher(), stage.info);
    try s.advance(stage.player.due);
    // A delayed hover armed before \t must not fire inside the critical
    // section. A release from the old page must not select a reused index.
    const first_page = stage.generation;
    const first_link = t.Hit{ .part = .balloon, .label = 0 };
    try s.gesture(a, .{ .input = .{ .kind = .move }, .hit = first_link, .generation = first_page, .feedback_id = 1 });
    const hover_due = s.hover.?.at.?;
    try s.advance(stage.player.due);
    try std.testing.expect(stage.player.waiting and stage.player.critical);
    try s.fireHover(a, hover_due);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = .{ .part = .shell }, .generation = first_page });
    try s.gesture(a, .{ .input = enter.input, .generation = first_page });
    try s.advance(stage.player.due);
    const turn = relay.Gesture{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon }, .generation = stage.generation };
    try std.testing.expectEqualStrings("Welcome", (try stage.player.actors(a))[0].text);
    try s.gesture(a, .{ .input = enter.input, .generation = first_page });
    try std.testing.expect(stage.player.waiting);
    try s.gesture(a, turn);
    try s.advance(stage.player.due);
    try s.gesture(a, turn);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = first_link, .generation = first_page });
    try std.testing.expect(stage.player.waiting and stage.player.choices());
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon, .label = 0 }, .generation = stage.generation });
    try s.advance(stage.player.due);
    try std.testing.expectEqualStrings("Ready", (try stage.player.actors(a))[0].text);
    try s.timeEvent(a, stage.player.due, "OnSecondChange");
    try s.advance(stage.player.due);
    try std.testing.expect(stage.prompt.active() and stage.player.choices() and s.timeout_at == null);
    try s.timeEvent(a, stage.player.due, "OnSecondChange");
    try s.gesture(a, .{ .input = .{ .kind = .text, .text = "青" }, .editor_serial = stage.prompt.serial });
    try s.gesture(a, .{ .input = .{ .kind = .key, .vk = 9 }, .editor_serial = stage.prompt.serial });
    try s.gesture(a, .{ .input = enter.input, .editor_serial = stage.prompt.serial });
    try s.advance(stage.player.due);
    try std.testing.expect(!stage.prompt.active() and !stage.player.choices());
    try s.timeEvent(a, stage.player.due, "OnSecondChange");
    try s.advance(stage.player.due);
    try std.testing.expectEqual(stage.player.due + 3000, s.timeout_at);
    try s.gesture(a, .{ .input = type_code.input, .editor_serial = stage.prompt.serial });
    try stage.publish(&s.properties, null, 0, &.{});
    var view = bridge.take() orelse return error.MissingFrame;
    defer view.memory.deinit();
    const actor = view.scene.actors[0];
    try std.testing.expect(view.input and std.mem.startsWith(u8, actor.text, "Code?Skip"));
    try std.testing.expect(std.mem.find(u8, actor.text, "星") == null);
    const label = actor.spans[actor.spans.len - 1].label orelse return error.MissingChoice;
    var click: relay.Gesture = .{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon, .label = label }, .generation = view.generation };
    try s.gesture(a, click);
    try s.advance(stage.player.due);
    try s.advance(stage.player.due); // The raise can start a new script on a later tick.
    try std.testing.expect(!stage.prompt.active() and stage.player.choices());
    try std.testing.expectEqual(stage.player.due + 125, s.timeout_at);
    try s.gesture(a, click); // A queued release from the previous question must not pick More.
    try std.testing.expect(!stage.player.busy);
    click.generation = stage.generation;
    try s.gesture(a, click);
    try s.advance(stage.player.due);
    try std.testing.expect(stage.prompt.active());
    try s.gesture(a, .{ .input = .{ .kind = .key, .vk = 27 }, .editor_serial = stage.prompt.serial });
    try s.gesture(a, f2);
    try std.testing.expect(!stage.prompt.active());
    try s.gesture(a, f2);
    try s.advance(stage.player.due);
    try s.timeEvent(a, stage.player.due, "OnSecondChange");
    try s.gesture(a, .{ .input = .{ .kind = .text, .text = "你好" }, .editor_serial = stage.prompt.serial });
    try s.gesture(a, .{ .input = enter.input, .editor_serial = stage.prompt.serial });
    try s.advance(stage.player.due);
    try std.testing.expect(!stage.prompt.active() and stage.player.choices());
    click.generation = stage.generation;
    try s.gesture(a, click);
    try s.advance(stage.player.due);
    stage.info.others = &.{"Listener"};
    try s.gesture(a, .{ .input = type_code.input, .editor_serial = stage.prompt.serial });
    try s.gesture(a, .{ .input = enter.input, .editor_serial = stage.prompt.serial });
    try s.advance(stage.player.due);
    try std.testing.expectEqual(stage.player.due + 25, s.timeout_at);
    try s.expireBalloon(a);
    try s.advance(stage.player.due);
    try std.testing.expect((try bridge.poll(a)).len == 0);
    try s.play(a, .{ .id = "OnAsk" }, "\\![open,passwordinput,OnPrivate,--text=private]", .replace, 0);
    try s.advance(stage.player.due);
    try std.testing.expect(stage.prompt.active() and (try bridge.poll(a)).len == 0);
    stage.info.others = &.{};
    try s.play(a, .{ .id = "OnAsk" }, "\\![close,inputbox,__SYSTEM_ALL_INPUT__]\\__t\\![close,communicatebox]", .replace, 0);
    try s.advance(stage.player.due);
    try std.testing.expect(stage.prompt.mode == .teach);
    try s.play(a, .{ .id = "OnAsk" }, "\\![close,teachbox]", .replace, 0);
    try s.advance(stage.player.due);
    try std.testing.expect(!stage.prompt.active());
    try s.play(a, .{ .id = "OnAsk" }, "\\__c\\![close,communicatebox]", .replace, 0);
    try s.advance(stage.player.due);
    try std.testing.expect(!stage.prompt.active());
    try s.play(a, .{ .id = "OnAsk" }, "\\![open,sliderinput,OnSlider,--timeout=30000,--text=\"2,-1,3\",--reference=note]", .replace, 0);
    try s.advance(stage.player.due);
    try stage.publish(&s.properties, null, 0, &.{});
    var slider_view = bridge.take().?;
    defer slider_view.memory.deinit();
    const editor = slider_view.scene.actors[0].editor.?;
    try std.testing.expectEqual(-115, editor.position.left);
    try std.testing.expectEqual(143, editor.position.top);
    stage.prompt.expires = 0;
    try s.edit(a, .{ .kind = .tick });
    try std.testing.expect(!stage.prompt.active());
    // Two openings in one script share the page but not pending button clicks.
    try s.play(a, .{ .id = "OnAsk" }, "\\![open,dateinput,OnDay,,2020,1,2]\\_w[1000]\\![open,dateinput,OnDay,,2024,2,29,--reference=date]", .replace, 0);
    try s.advance(stage.player.due);
    try stage.publish(&s.properties, null, 0, &.{});
    var old_box = bridge.take().?;
    defer old_box.memory.deinit();
    const pending = relay.Gesture{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon, .editor = .ok, .editor_serial = old_box.scene.actors[0].editor.?.serial }, .generation = old_box.generation };
    try s.advance(stage.player.due);
    try s.gesture(a, pending);
    try std.testing.expect(stage.prompt.active());
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon, .editor = .ok, .editor_serial = stage.prompt.serial }, .generation = stage.generation });
    try s.play(a, .{ .id = "OnAsk" }, "\\![open,timeinput,OnTimer]", .replace, 0);
    try s.advance(stage.player.due);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon, .editor = .cancel, .editor_serial = stage.prompt.serial }, .generation = stage.generation });
    try s.play(a, .{ .id = "OnAsk" }, "\\![open,ipinput,silence,1,127,0,0,1]", .replace, 0);
    try s.advance(stage.player.due);
    stage.prompt.expires = 0;
    try s.edit(a, .{ .kind = .tick });
    try s.advance(stage.player.due);
    try std.testing.expectEqualStrings("Expired", (try stage.player.actors(a))[0].text);
    try s.play(a, .{ .id = "OnAsk" }, "\\![embedrestart,OnPromptRestart]", .replace, 0);
    stage.info.others = &.{"Listener"};
    try s.advance(stage.player.due);
    try std.testing.expectEqual(stage.player.due + 100, s.timeout_at);
    try s.expireBalloon(a);
    try s.advance(stage.player.due);
    try std.testing.expectEqualStrings("Done", (try stage.player.actors(a))[0].text);
    try std.testing.expectEqual(Peer.turns.len, peer.next);
    try std.testing.expect((try bridge.poll(a)).len == 0);
}

test "move waits for its own result; async motion survives new speech and signals only once" {
    const Capture = struct {
        arena: Allocator,
        last: Bytes = "",
        count: usize = 0,

        fn call(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, frame, "\r\nID: OnTranslate\r\n") != null) return "SHIORI/3.0 204 No Content\r\n\r\n";
            self.count += 1;
            self.last = try self.arena.dupe(u8, frame);
            if (std.mem.find(u8, frame, "\r\nID: OnArrived\r\n") != null or std.mem.startsWith(u8, frame, "NOTIFY "))
                return "SHIORI/3.0 200 OK\r\nValue: arrived\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var capture = Capture{ .arena = a };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "charset,UTF-8\n" });
    const g: Ghost = .{ .root = path, .name = "Test", .sakura = "A", .kero = "", .dll = "", .shell = path, .default_surface = 0, .charset = "UTF-8", .alpha = null };
    var jobs: [4]relay.Job = undefined;
    var bridge: relay.Bridge = .{
        .io = io,
        .gpa = gpa,
        .jobs = .initBuffer(&jobs),
        .config = .{
            .base = path,
            .headless = false,
            .trace = false,
            .identity = .{ .name = g.name, .sakura = g.sakura, .id = "test", .shell = .{ .name = "Day", .path = path }, .balloon = .{ .name = "", .path = "" } },
            .settings = .{ .text_speed = 0 },
        },
    };
    defer bridge.deinit();
    var session: Session = .{
        .io = io,
        .gpa = gpa,
        .exe = "",
        .lifetime = a,
        .bridge = &bridge,
        .channel = null,
        .client = .{ .charset = g.charset, .context = &capture, .call = Capture.call },
        .stage = try Stage.init(&bridge, &g),
        .peers = .init(gpa),
        .observer = .init(gpa),
    };
    defer session.deinit();
    const stage = &session.stage;
    try stage.start("\\p[42]\\![moveasync,--X=33,--async=OnArrived]\\0before\\![move,--X=0,--event=sync]after", false, 0);
    try session.advance(0);
    try stage.publish(&session.properties, null, 0, &.{});
    var waiting = bridge.take() orelse return error.MissingFrame;
    defer waiting.memory.deinit();
    try std.testing.expectEqualStrings("before", waiting.scene.actors[0].text);
    try std.testing.expectEqual(2, waiting.scene.moves.len);
    const first = waiting.scene.moves[0];
    const other = waiting.scene.moves[1];
    try std.testing.expectEqual(0, first.scope);
    try std.testing.expectEqual(42, other.scope);
    try session.movement(a, .{ .scope = 0, .serial = other.serial, .canceled = true });
    try session.advance(500);
    try std.testing.expect(stage.player.busy and capture.count == 0);
    try session.movement(a, .{ .scope = 0, .serial = first.serial, .canceled = true, .position = .{ .x = -70, .y = 11 }, .remaining = .{ .x = 70 }, .elapsed = 300 });
    try session.advance(500);
    try std.testing.expectEqualStrings("beforeafter", (try stage.player.actors(a))[0].text);
    try std.testing.expect(std.mem.startsWith(u8, capture.last, "NOTIFY "));
    try std.testing.expect(std.mem.find(u8, capture.last, "ID: OnMoveComplete\r\nReference0: sync\r\nReference1: 0\r\nReference2: canceled\r\nReference3: -70\r\nReference4: 11\r\nReference5: 70\r\nReference6: 0\r\nReference7: 300\r\n") != null);

    try stage.start("\\![move,--X=500]\\p[42]\\![moveasync,cancel]external", true, 600);
    try session.advance(600);
    try std.testing.expect(!stage.player.busy);
    try stage.publish(&session.properties, null, 0, &.{});
    var next = bridge.take() orelse return error.MissingFrame;
    defer next.memory.deinit();
    try std.testing.expectEqual(1, next.scene.moves.len);
    try std.testing.expectEqual(other.serial, next.scene.moves[0].serial);
    const result: window_move.Result = .{ .scope = 42, .serial = other.serial, .canceled = false, .position = .{ .x = 33 } };
    try session.movement(a, result);
    try session.movement(a, result);
    try session.advance(stage.player.due);
    try std.testing.expectEqual(2, capture.count);
    try std.testing.expect(std.mem.startsWith(u8, capture.last, "GET "));
    try std.testing.expect(std.mem.find(u8, capture.last, "ID: OnArrived\r\nReference0: OnArrived\r\nReference1: 42\r\nReference2: complete\r\n") != null);
    try std.testing.expectEqualStrings("arrived", (try stage.player.actors(a))[0].text);

    try stage.start("\\![moveasync,--X=0,--event=old]\\![moveasync,--Y=0,--event=new]replacement", false, 700);
    try session.advance(700);
    try std.testing.expect(stage.player.busy and capture.count == 2);
    try stage.publish(&session.properties, null, 0, &.{});
    var stopping = bridge.take() orelse return error.MissingFrame;
    defer stopping.memory.deinit();
    try std.testing.expectEqual(1, stopping.scene.moves.len);
    const old = stopping.scene.moves[0];
    try std.testing.expect(old.cancel and old.x == 0 and old.y == null);

    // The old request may have already arrived before the cancellation
    // reached the display. Its terminal result must not be overwritten.
    const arrived: window_move.Result = .{ .scope = 0, .serial = old.serial, .canceled = false, .position = .{ .x = 0, .y = 55 } };
    try session.movement(a, arrived);
    try std.testing.expectEqual(3, capture.count);
    try std.testing.expect(std.mem.find(u8, capture.last, "Reference0: old\r\nReference1: 0\r\nReference2: complete\r\n") != null);
    try session.advance(710);
    try stage.publish(&session.properties, null, 0, &.{});
    var replaced = bridge.take() orelse return error.MissingFrame;
    defer replaced.memory.deinit();
    const replacement = replaced.scene.moves[0];
    try std.testing.expect(!replacement.cancel and replacement.serial != old.serial and replacement.y == 0);
    try std.testing.expectEqualStrings("replacement", replaced.scene.actors[0].text);
    try stage.start("\\![moveasync,cancel]resumed", false, 720);
    try session.advance(720);
    try session.movement(a, arrived);
    try session.advance(730);
    try std.testing.expect(stage.player.busy and capture.count == 3);
    try stage.publish(&session.properties, null, 0, &.{});
    var cancel = bridge.take() orelse return error.MissingFrame;
    defer cancel.memory.deinit();
    try std.testing.expect(cancel.scene.moves[0].cancel and cancel.scene.moves[0].serial == replacement.serial);
    try session.movement(a, .{ .scope = 0, .serial = replacement.serial, .canceled = true, .position = .{ .x = 0, .y = 10 }, .remaining = .{ .y = -10 }, .elapsed = 7 });
    try session.advance(740);
    try std.testing.expectEqualStrings("resumed", (try stage.player.actors(a))[0].text);
    try std.testing.expectEqual(4, capture.count);
    try std.testing.expect(std.mem.find(u8, capture.last, "Reference0: new\r\nReference1: 0\r\nReference2: canceled\r\nReference3: 0\r\nReference4: 10\r\nReference5: 0\r\nReference6: -10\r\nReference7: 7\r\n") != null);
    _ = try session.control(a, .{ .kind = .reset, .value = "balloon" });
    try stage.publish(&session.properties, null, 0, &.{});
    var reset = bridge.take() orelse return error.MissingFrame;
    defer reset.memory.deinit();
    try std.testing.expect(reset.reset_balloons and !reset.reset);
    try std.testing.expectEqual(0, reset.scene.moves.len);
    _ = try session.control(a, .{ .kind = .reset, .value = "shell" });
    try stage.publish(&session.properties, null, 0, &.{});
    var shell = bridge.take() orelse return error.MissingFrame;
    defer shell.memory.deinit();
    try std.testing.expect(shell.reset and !shell.reset_balloons);

    try stage.start("\\![set,zorder,0,1]\\![set,sticky-window,1,0]\\4apart\\1\\5touch", false, 750);
    try session.advance(750);
    try stage.publish(&session.properties, null, 0, &.{});
    var apart = bridge.take() orelse return error.MissingFrame;
    defer apart.memory.deinit();
    try std.testing.expectEqualSlices(u32, &.{ 1, 0 }, apart.groups.sticky.members(0));
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, apart.groups.zorder.members(1));
    try std.testing.expectEqualStrings("", apart.scene.actors[0].text);
    try std.testing.expectEqual(1, apart.scene.moves[0].peerScope().?);
    try session.movement(a, .{ .scope = 0, .serial = apart.scene.moves[0].serial, .canceled = false });
    try session.advance(760);
    try stage.publish(&session.properties, null, 0, &.{});
    var touch = bridge.take() orelse return error.MissingFrame;
    defer touch.memory.deinit();
    try std.testing.expectEqualStrings("apart", touch.scene.actors[0].text);
    const partner = for (touch.scene.actors, 0..) |actor, index| {
        if (actor.scope == 1) break index;
    } else return error.MissingActor;
    try std.testing.expectEqualStrings("", touch.scene.actors[partner].text);
    try session.movement(a, .{ .scope = 1, .serial = touch.scene.moves[0].serial, .canceled = false });
    try session.advance(770);
    try std.testing.expectEqualStrings("touch", (try stage.player.actors(a))[partner].text);
    try stage.start("\\![reset,sticky-window]\\![reset,zorder]\\4\\1\\5external", true, 780);
    try session.advance(780);
    try stage.publish(&session.properties, null, 0, &.{});
    var denied = bridge.take() orelse return error.MissingFrame;
    defer denied.memory.deinit();
    try std.testing.expectEqual(0, denied.scene.moves.len);
    try std.testing.expectEqualSlices(u32, &.{ 1, 0 }, denied.groups.sticky.members(0));
    try std.testing.expectEqualSlices(u32, &.{ 0, 1 }, denied.groups.zorder.members(1));
    try stage.start("\\![reset,sticky-window]\\![reset,zorder]\\p[42]\\4\\5done", false, 790);
    try session.advance(790);
    try stage.publish(&session.properties, null, 0, &.{});
    var ungrouped = bridge.take() orelse return error.MissingFrame;
    defer ungrouped.memory.deinit();
    try std.testing.expectEqual(0, ungrouped.scene.moves.len);
    try std.testing.expectEqualSlices(u32, &.{}, ungrouped.groups.sticky.members(0));
    try std.testing.expectEqualSlices(u32, &.{}, ungrouped.groups.zorder.members(1));

    bridge.config.headless = true;
    try stage.start("\\![move,--event=missing]done", false, 800);
    try session.advance(800);
    try std.testing.expect(!stage.player.busy);
    try std.testing.expectEqualStrings("done", (try stage.player.actors(a))[0].text);
    try std.testing.expect(std.mem.find(u8, capture.last, "Reference2: canceled\r\nReference3: \r\nReference4: \r\nReference5: \r\nReference6: \r\nReference7: 0\r\n") != null);
}

test "movement peers resolve live foreign script bases by instance and forget removed windows" {
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const bridge = &fixture.bridge;
    bridge.jobs = .initBuffer(&.{});
    const s = &fixture.session;
    const own = window_move.Reference{ .area = .{ .w = 30, .h = 50 }, .base = .{ .x = 6, .y = 10 } };
    const command = "\\![moveasync,--base=相手/42,--X=5,--Y=-3,--base-offset=base.base,--move-offset=base.base]";
    var peer = [_]screen.Window{.{ .scope = 42, .rect = .{ .x = -500, .y = -20, .w = 20, .h = 50 }, .surface_base = .{ .x = 11, .y = 18 } }};
    const same = screen.Window{ .scope = 42, .rect = .{ .x = 50, .w = 10, .h = 10 } };
    const unlocated = screen.Window{ .scope = 42, .rect = .{ .x = 30, .w = 10, .h = 10 }, .relative_to = .{ .w = 800, .h = 600 } };
    const groups = [_]screen.Group{
        .{ .id = bridge.config.identity.id, .name = "相手", .windows = &.{same} },
        .{ .id = "wayland", .name = "相手", .windows = &.{unlocated} },
        .{ .id = "foreign", .name = "相手", .windows = &peer },
    };
    const expected = [_]?t.Point{ .{ .x = -490, .y = -15 }, .{ .x = -410, .y = -15 }, null };
    for (expected, 0..) |want, index| {
        const visible: []const screen.Group = if (want != null) &groups else groups[0..2];
        {
            var wire = Arena.init(std.testing.allocator);
            defer wire.deinit();
            const message = relay.Notice{ .kind = .geometry, .relations = try screen.collect(a, visible), .window_groups = visible };
            const decoded = try relay.decode(relay.Notice, wire.allocator(), try relay.encode(wire.allocator(), message));
            try bridge.queueRelations(decoded.relations.?, decoded.window_groups);
        }
        try drainGestures(a, s);
        try s.stage.start(command, false, index);
        try s.advance(index);
        try s.stage.publish(&s.properties, null, 0, &.{});
        var frame = bridge.take() orelse return error.MissingFrame;
        defer frame.memory.deinit();
        const request = frame.scene.moves[0];
        try std.testing.expectEqual(want, request.target(own, .{}, .{}, null));
        try s.movement(a, .{ .scope = 0, .serial = request.serial, .canceled = want == null });
        peer[0].rect.x = -420;
    }
}

test "screen handover errors do not consume HWND discovery or fabricate panel origins" {
    const Capture = struct {
        received: bool = false,
        panel_unknown: bool = false,
        coordinates_absent: bool = false,

        fn call(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID") orelse return error.MissingEvent;
            if (is(id, "OnDisplayChangeEx")) self.panel_unknown = is(msg.get("Reference1") orelse "", "0,0,1920,1080,24,1,unknown,");
            if (is(id, "OnDisplayHandover")) return "GET SHIORI/3.0\r\nID: not-a-response\r\n\r\n";
            if (is(id, "hwnd")) self.received = is(msg.get("Reference0") orelse "", "123") and is(msg.get("Reference1") orelse "", "456");
            if (is(id, "OnRead")) self.coordinates_absent = msg.get("Reference0") == null and msg.get("Reference1") == null and msg.get("Reference2") == null;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    var capture: Capture = .{};
    session.client.context = &capture;
    session.client.call = Capture.call;
    var sample: screen.Storage = .{};
    sample.displays[0] = .{ .id = 1, .bounds = .{ .w = 1920, .h = 1080 }, .work = .{ .w = 1920, .h = 1040 }, .work_origin_known = false, .depth = 24, .primary = true };
    sample.display_count = 1;
    sample.addWindow(.{ .scope = 0, .rect = .{ .x = 30, .y = 980, .w = 50, .h = 60 }, .relative_to = sample.displays[0].bounds }, 1);
    try std.testing.expectError(error.InvalidShioriResponse, session.gesture(a, .{ .input = .{
        .kind = .tick,
        .geometry = sample.view(),
        .handles = &.{.{ .scope = 0, .shell = 123, .balloon = 456 }},
    } }));
    try std.testing.expect(capture.received and capture.panel_unknown);
    try std.testing.expectEqual(123, session.stage.info.handles[0].shell);
    try session.property(a, .{ .kind = .get_property, .args = &.{ "get", "property", "OnRead", "currentghost.scope(0).x", "currentghost.scope(0).y", "currentghost.scope(0).rect" } }, 0);
    try std.testing.expect(capture.coordinates_absent);
}

test "screen observations drive SHIORI changes, property callbacks and controller overlap including removal" {
    const Capture = struct {
        frames: std.ArrayList(Bytes) = .empty,
        fn call(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.frames.append(a, try a.dupe(u8, frame));
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }

        fn event(self: *@This(), method: Bytes, id: Bytes, fields: Bytes) !void {
            for (self.frames.items, 0..) |frame, i| {
                var scratch = Arena.init(std.testing.allocator);
                defer scratch.deinit();
                const msg = try @import("protocol.zig").parse(scratch.allocator(), frame);
                if (!is(msg.get("ID") orelse "", id)) continue;
                try std.testing.expectEqualStrings(method, msg.method.?);
                try std.testing.expect(std.mem.find(u8, frame, fields) != null);
                _ = self.frames.orderedRemove(i);
                return;
            }
            return error.MissingScreenEvent;
        }
    };
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var test_case: ExplorerTest = undefined;
    try test_case.init(a, tmp.dir);
    defer test_case.deinit();
    const session = &test_case.session;
    const bridge = &test_case.bridge;
    var jobs: [2]relay.Job = undefined;
    bridge.jobs = .initBuffer(&jobs);
    var capture: Capture = .{};
    session.client.context = &capture;
    session.client.call = Capture.call;

    var displays = [_]screen.Display{
        .{ .id = 4, .bounds = .{ .w = 800, .h = 600 }, .work = .{ .w = 800, .h = 570 }, .depth = 24, .primary = true },
        .{ .id = 5, .bounds = .{ .x = -600, .w = 600, .h = 600 }, .work = .{ .x = -580, .w = 580, .h = 600 }, .depth = 32, .primary = false },
    };
    var windows = [_]screen.Window{
        .{ .scope = 0, .rect = .{ .x = -590, .y = 10, .w = 80, .h = 90 }, .display = 1, .clipped = true },
        .{ .scope = 23, .rect = .{ .x = -530, .y = 20, .w = 41, .h = 80 }, .display = 1 },
    };
    const tick: t.Input = .{ .kind = .tick, .screen = .{ .x = 800, .y = 600 }, .geometry = .{ .displays = &displays, .windows = &windows } };
    bridge.setCursor(.{ .x = -555, .y = 8 });
    try bridge.post(.{ .input = tick });
    windows[0].rect.x = -580;
    try drainGestures(a, session);
    try capture.event("NOTIFY", "OnDisplayChange", "Reference0: 24\r\nReference1: 800\r\nReference2: 600\r\n");
    try capture.event("NOTIFY", "OnDisplayChangeEx", "Reference0: init\r\nReference1: 0,0,800,600,24,1,bottom,570\r\nReference2: -600,0,0,600,32,0,left,-580\r\n");
    try capture.event("NOTIFY", "OnDisplayHandover", "Reference0: init\r\nReference1: 0\r\nReference2: \r\nReference3: -600,0,0,600,32,0\r\n");
    try capture.event("NOTIFY", "OnDisplayHandover", "Reference1: 23\r\n");
    try capture.event("GET", "OnOverlap", "Reference0: 0-23\r\nReference1: \r\n");
    try capture.event("GET", "OnOffscreen", "Reference0: 0\r\nReference1: \r\n");
    try session.property(a, .{ .kind = .get_property, .args = &.{ "get", "property", "OnCoordinates", "system.cursor.pos", "currentghost.scope(0).x", "currentghost.scope(23).y", "currentghost.scope(0).rect", "currentghost.scope(1).rect" } }, 0);
    try capture.event("GET", "OnCoordinates", "Reference0: -555,8\r\nReference1: -550\r\nReference2: 100\r\nReference3: -590,10,-510,100\r\n");
    const notice = try relay.decode(relay.Notice, a, try bridge.poll(a));
    const peer = screen.Window{ .scope = 1, .rect = .{ .x = -500, .y = 20, .w = 20, .h = 50 }, .clipped = true };
    const global = try screen.collect(a, &.{ .{ .name = "A", .windows = notice.windows.? }, .{ .name = "B", .windows = &.{peer} } });
    try bridge.queueRelations(global, &.{});
    try drainGestures(a, session);
    try capture.event("GET", "OnOtherOverlap", "Reference0: A/0-A/23\x01A/23-B/1\r\nReference1: \r\n");
    try capture.event("GET", "OnOtherOffscreen", "Reference0: A/0\x01B/1\r\n");
    windows[0].rect.x = -590;
    try bridge.post(.{ .input = tick });
    try bridge.queueRelations(global, &.{});
    try drainGestures(a, session);
    try std.testing.expectEqual(0, capture.frames.items.len);

    windows[0].rect.x = 45;
    windows[0].display = 0;
    windows[0].clipped = false;
    displays[0].depth = 32;
    try bridge.post(.{ .input = tick });
    try bridge.queueRelations(.{}, &.{});
    try drainGestures(a, session);
    try capture.event("GET", "OnDisplayChange", "Reference0: 32\r\n");
    try capture.event("GET", "OnDisplayChangeEx", "Reference0: update\r\n");
    try capture.event("GET", "OnDisplayHandover", "Reference0: update\r\nReference1: 0\r\nReference2: -600,0,0,600,32,0\r\nReference3: 0,0,800,600,32,1\r\n");
    try capture.event("GET", "OnOverlap", "Reference0: \r\nReference1: 0-23\r\n");
    try capture.event("GET", "OnOffscreen", "Reference0: \r\nReference1: 0\r\n");
    try capture.event("GET", "OnOtherOverlap", "Reference0: \r\nReference1: A/0-A/23\x01A/23-B/1\r\n");
    try capture.event("GET", "OnOtherOffscreen", "Reference0: \r\nReference1: A/0\x01B/1\r\n");
    try std.testing.expectEqual(0, capture.frames.items.len);
    try std.testing.expect(!session.offscreen);
    try std.testing.expectEqual(0, session.geometry.local.overlap.len);

    // An adjacent rectangle shares no pixels. A work-area change is not a
    // primary resolution change or a handover, even when one Shell hides.
    windows[0].rect.x = -489;
    windows[0].display = 1;
    try bridge.post(.{ .input = tick });
    try drainGestures(a, session);
    try capture.event("GET", "OnDisplayHandover", "Reference0: update\r\nReference1: 0\r\n");
    displays[0].work.h = 550;
    var hidden = tick;
    hidden.geometry.?.windows = &.{};
    bridge.setCursor(null);
    try bridge.post(.{ .input = hidden });
    try drainGestures(a, session);
    try capture.event("GET", "OnDisplayChangeEx", "Reference1: 0,0,800,600,32,1,bottom,550\r\n");
    try session.property(a, .{ .kind = .get_property, .args = &.{ "get", "property", "OnHidden", "currentghost.scope(23).rect", "system.cursor.pos", "currentghost.scope(0).name" } }, 0);
    try std.testing.expectEqual(1, capture.frames.items.len);
    try std.testing.expect(std.mem.find(u8, capture.frames.items[0], "Reference0:") == null);
    try std.testing.expect(std.mem.find(u8, capture.frames.items[0], "Reference1:") == null);
    try capture.event("GET", "OnHidden", "Reference2: A\r\n");
    try bridge.post(.{ .input = tick });
    try drainGestures(a, session);
    try std.testing.expectEqual(0, capture.frames.items.len);
}

const ExplorerTest = struct {
    bridge: relay.Bridge,
    ghost: Ghost,
    session: Session,
    pages: usize = 0,
    rss: bool = false,
    answer_page: bool = false,
    answer_last: bool = false,
    appointments: usize = 0,
    transitions: std.ArrayList(u8) = .empty,
    graph: ?Bytes = null,
    booted: bool = false,

    fn exchange(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (std.mem.find(u8, frame, "ID: OnSchedule") != null and std.mem.find(u8, frame, "Reference0: work\r\n") != null) {
            try std.testing.expect(std.mem.find(u8, frame, "SecurityLevel: external\r\n") != null);
            try std.testing.expect(std.mem.find(u8, frame, "Reference2: \r\nReference3: tail\r\n") != null);
            self.appointments += 1;
            if (std.mem.find(u8, frame, "Reference1: First\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \\_w[500]first\r\n\r\n";
            try std.testing.expect(std.mem.find(u8, frame, "Reference1: Second\r\n") != null);
            return "SHIORI/3.0 200 OK\r\nValue: \\_w[500]second\r\n\r\n";
        }
        if (std.mem.find(u8, frame, "ID: OnScheduleRead\r\n") != null) {
            try std.testing.expect(std.mem.find(u8, frame, "SecurityLevel: external\r\n") != null);
            try std.testing.expect(std.mem.find(u8, frame, "Reference1: \\\\![open,pluginexplorer]\r\n") != null);
            try std.testing.expect(std.mem.find(u8, frame, "Reference2: Hall\r\n") != null);
            return "SHIORI/3.0 200 OK\r\nValue: \\![open,pluginexplorer]read\r\n\r\n";
        }
        inline for (.{ "OnBoot", "OnClose", "OnCloseAll", "OnGhostChanging", "OnCacheSuspend", "OnCacheRestore" }) |id| {
            if (std.mem.find(u8, frame, "\r\nID: " ++ id ++ "\r\n") != null) try self.transitions.appendSlice(self.session.lifetime, id ++ " ");
        }
        if (std.mem.find(u8, frame, "ID: rateofusegraph\r\n") != null) self.graph = try self.session.lifetime.dupe(u8, frame);
        if (std.mem.find(u8, frame, "ID: OnBoot\r\n") != null) self.booted = true;
        const rss = std.mem.find(u8, frame, "ID: OnRSSComplete\r\n") != null;
        const page = std.mem.find(u8, frame, "ID: OnHeadlinesense.OnFind\r\n") != null;
        if (rss or page) {
            try std.testing.expect(std.mem.find(u8, frame, "SecurityLevel: external\r\n") != null);
            if (page) self.pages += 1;
            if (page and self.answer_last and std.mem.find(u8, frame, "Reference0: last\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: final\r\n\r\n";
            if ((rss and self.rss) or (page and self.answer_page and self.pages == 1))
                return "SHIORI/3.0 200 OK\r\nValue: handled\r\n\r\n";
        }
        return "SHIORI/3.0 204 No Content\r\n\r\n";
    }

    fn init(self: *@This(), a: Allocator, dir: Io.Dir) !void {
        const io = std.testing.io;
        const gpa = std.testing.allocator;
        const path = try dir.realPathFileAlloc(io, ".", a);
        try dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "charset,UTF-8\nsakura.bindgroup4.name,Hat,Red\nchar42.bindgroup4.name,Cap,Green\n" });
        self.* = .{
            .ghost = .{ .root = path, .master = path, .name = "Test", .sakura = "A", .kero = "", .dll = "", .shell = path, .default_surface = 0, .charset = "UTF-8", .alpha = null },
            .bridge = .{
                .io = io,
                .gpa = gpa,
                .jobs = .empty,
                .config = .{
                    .base = path,
                    .headless = false,
                    .trace = false,
                    .settings = .{ .text_speed = 0 },
                    .identity = .{ .name = "Test", .sakura = "A", .id = "test", .shell = .{ .name = "Day", .path = path }, .balloon = .{ .name = "", .path = "" } },
                },
            },
            .session = undefined,
        };
        self.session = .{
            .io = io,
            .gpa = gpa,
            .exe = "",
            .lifetime = a,
            .bridge = &self.bridge,
            .channel = null,
            .client = .{ .charset = "UTF-8", .context = self, .call = exchange },
            .stage = try Stage.init(&self.bridge, &self.ghost),
            .peers = .init(gpa),
            .observer = .init(gpa),
        };
    }

    fn deinit(self: *@This()) void {
        self.session.deinit();
        self.bridge.deinit();
    }

    fn run(self: *@This(), a: Allocator, command: explorer.Command) !Bytes {
        return self.session.handle(a, .{ .signal = &.{ .kind = .explorer, .explorer = command } });
    }
};

test "status feed notifies during boot talk and waits for an idle turn to speak" {
    const Capture = struct {
        count: usize = 0,

        fn call(ctx: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            const capture: *@This() = @ptrCast(@alignCast(ctx));
            const empty = "SHIORI/3.0 204 No Content\r\n\r\n";
            if (std.mem.find(u8, raw, "ID: OnOSUpdateInfo\r\n") == null and
                std.mem.find(u8, raw, "ID: OnEmbryoExist\r\n") == null) return empty;
            const expected = [_]Bytes{
                "ID: OnOSUpdateInfo\r\nReference0: scan\r\n",
                "ID: OnEmbryoExist\r\n\r\n",
                "ID: OnOSUpdateInfo\r\nReference0: newer\r\n",
            };
            try std.testing.expect(capture.count < expected.len);
            try std.testing.expect(std.mem.find(u8, raw, expected[capture.count]) != null);
            try std.testing.expect(std.mem.find(u8, raw, "SecurityLevel: external\r\n") != null);
            try std.testing.expect(std.mem.startsWith(u8, raw, if (capture.count == 0) "NOTIFY " else "GET "));
            capture.count += 1;
            return if (capture.count == 1) "SHIORI/3.0 200 OK\r\nValue: should not speak\r\n\r\n" else empty;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var capture: Capture = .{};
    s.client = .{ .charset = "UTF-8", .context = &capture, .call = Capture.call };
    s.stage.player.dialogue_mode = .passive;
    try s.notice(a, .{ .kind = .system_status, .companions = 1, .event = .{ .id = "OnOSUpdateInfo", .notify = true, .refs = &.{"scan"} } });
    try std.testing.expect(!s.stage.player.busy);
    for ([_]Bytes{ "older", "newer" }) |value|
        try s.notice(a, .{ .kind = .system_status, .event = .{ .id = "OnOSUpdateInfo", .refs = &.{value} } });
    for ([_]usize{ 1, 2, 3, 3 }, 0..) |want, i| {
        s.stage.player.dialogue_mode = if (i == 0) .passive else .normal;
        s.clock_second = 0;
        try s.scheduled(a, relay.time(s.io));
        try std.testing.expectEqual(want, capture.count);
    }
}

test "recycle bin command is confined to one direct local talk and cannot outlive its generation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const Peer = struct {
        fn exchange(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            if (std.mem.find(u8, frame, "ID: OnTranslate\r\n") != null) return "SHIORI/3.0 204 No Content\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnMarked\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nSecurityLevel: external\r\nValue: \\![execute,emptyrecyclebin]\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnBadArgs\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \\![execute,emptyrecyclebin,force]\r\n\r\n";
            return "SHIORI/3.0 200 OK\r\nValue: \\![execute,emptyrecyclebin]\\![execute,emptyrecyclebin]done\r\n\r\n";
        }
    };
    s.client.call = Peer.exchange;
    for ([_]t.Event{
        .{ .id = "OnMarked" },
        .{ .id = "OnBadArgs" },
        .{ .id = "OnTest", .external = true },
        .{ .id = "OnOtherGhostTalk", .sender_type = "external" },
        .{ .id = "OnTest", .sender_type = "external,raise" },
    }) |ev| {
        _ = try s.send(a, ev);
        try s.advance(relay.time(s.io));
    }
    try s.restricted(a, "\\![execute,emptyrecyclebin]", false, 0, false);
    try s.directive(a, .{ .kind = .raise, .id = "OnTimer" }, 0);
    try s.advance(relay.time(s.io));
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));

    _ = try s.send(a, .{ .id = "OnMouseDoubleClick" });
    try s.advance(relay.time(s.io));
    const notice = try relay.decode(relay.Notice, a, std.mem.trim(u8, try fixture.bridge.poll(a), "\n"));
    try std.testing.expectEqual(.empty_recycle_bin, notice.kind);
    try std.testing.expectEqualStrings("done", (try s.stage.player.actors(a))[0].text);
    const validation: relay.Notice = .{ .kind = .confirm_recycle_bin, .bin_generation = notice.bin_generation };
    try std.testing.expectEqualStrings("current", try s.handle(a, .{ .signal = &validation }));
    try std.testing.expectEqualStrings("", try s.handle(a, .{ .signal = &validation }));
    _ = try s.send(a, .{ .id = "OnMouseClick" });
    try s.advance(relay.time(s.io));
    const later = try relay.decode(relay.Notice, a, std.mem.trim(u8, try fixture.bridge.poll(a), "\n"));
    try s.stage.start("new", false, 0);
    try std.testing.expectEqualStrings("", try s.handle(a, .{ .signal = &.{ .kind = .confirm_recycle_bin, .bin_generation = later.bin_generation } }));
}

test "recycle bin unspent eligibility follows page turns but not an embedded or restarted producer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    s.client.call = struct {
        fn exchange(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            if (std.mem.find(u8, frame, "ID: OnTranslate\r\n") != null) return "SHIORI/3.0 204 No Content\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnPages\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: first\\x\\![execute,emptyrecyclebin]\\x\\![execute,emptyrecyclebin]\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnParent\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \\![embed,OnChild]\\x\\![execute,emptyrecyclebin]\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnRestart\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \\![embedrestart,OnChild]\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnChild\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: child\\x\\![execute,emptyrecyclebin]\r\n\r\n";
            return error.UnexpectedShioriRequest;
        }
    }.exchange;

    for ([_]Bytes{ "OnPages", "OnParent", "OnRestart" }) |id| {
        _ = try s.send(a, .{ .id = id });
        try s.advance(relay.time(s.io));
        try std.testing.expect(s.stage.player.waiting);
        try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
        if (!is(id, "OnPages")) {
            try std.testing.expectEqualStrings("child", (try s.stage.player.actors(a))[0].text);
            s.turnPage(relay.time(s.io));
            try s.advance(relay.time(s.io));
            try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
            if (is(id, "OnRestart")) {
                try std.testing.expect(!s.stage.player.busy);
                continue;
            }
            try std.testing.expect(s.stage.player.waiting);
        }
        s.turnPage(relay.time(s.io));
        try s.advance(relay.time(s.io));
        const request = try relay.decode(relay.Notice, a, std.mem.trim(u8, try fixture.bridge.poll(a), "\n"));
        try std.testing.expectEqual(.empty_recycle_bin, request.kind);
        try std.testing.expectEqual(s.stage.generation, request.bin_generation.?);
        if (is(id, "OnPages")) {
            try std.testing.expect(s.stage.player.waiting);
            s.turnPage(relay.time(s.io));
            try s.advance(relay.time(s.io));
            try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
            const stale: relay.Notice = .{ .kind = .confirm_recycle_bin, .bin_generation = request.bin_generation };
            try std.testing.expectEqualStrings("", try s.handle(a, .{ .signal = &stale }));
        }
    }
}

test "recycle bin startup is a silent six-field notification including on SHIORI 2" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const Peer = struct {
        legacy: bool,
        notifications: usize = 0,

        fn exchange(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, frame, "OnRecycleBinStatusUpdate\r\n") != null) {
                self.notifications += 1;
                try std.testing.expect(std.mem.startsWith(u8, frame, if (self.legacy) "GET Sentence SHIORI/2.5" else "NOTIFY SHIORI/3.0"));
                try std.testing.expect(std.mem.find(u8, frame, "Reference0: 2\r\nReference1: 47\r\nReference2: 0\r\nReference3: 0\r\nReference4: 1\r\nReference5: \r\n") != null);
                if (self.legacy) return "SHIORI/2.5 200 OK\r\nSentence: \\![execute,emptyrecyclebin]\r\n\r\n";
                return "SHIORI/3.0 200 OK\r\nValue: \\![execute,emptyrecyclebin]\r\n\r\n";
            }
            return if (self.legacy) "SHIORI/2.5 204 No Content\r\n\r\n" else "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    for ([_]bool{ false, true }) |legacy| {
        var fixture: ExplorerTest = undefined;
        try fixture.init(a, tmp.dir);
        defer fixture.deinit();
        const s = &fixture.session;
        var peer: Peer = .{ .legacy = legacy };
        fixture.bridge.config.bin_snapshot = .{ .count = 2, .bytes = 47 };
        s.stage.info.legacy = legacy;
        s.client = .{ .charset = "UTF-8", .legacy = if (legacy) "2.5" else null, .context = &peer, .call = Peer.exchange };
        try s.startup();
        try std.testing.expectEqual(1, peer.notifications);
        try std.testing.expect(!s.stage.player.busy);
    }
}

test "CP932 link callbacks keep ID fallback and omit unencodable captions and line breaks" {
    const Peer = struct {
        requests: std.ArrayList(Bytes) = .empty,

        fn call(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const empty = "SHIORI/3.0 204 No Content\r\n\r\n";
            if (std.mem.find(u8, raw, "\r\nID: OnTranslate\r\n") != null) return empty;
            try self.requests.append(a, raw);
            if (std.mem.find(u8, raw, "\r\nReference0: price\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: selected\r\n\r\n";
            return empty;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var peer: Peer = .{};
    s.client = .{ .charset = "CP932", .context = &peer, .call = Peer.call };

    inline for (.{
        .{ "Choice", "\\__q[price]Pay\\&[yen]10\\__q", "Pay¥10", "" },
        .{ "Anchor", "\\_a[price]A\\_m[13]B\\&[NewLine]\\_u[0x8868]\\_a", "AB表", "AB\x95\x5c" },
    }) |case| {
        peer.requests.clearRetainingCapacity();
        const now = relay.time(s.io);
        try s.stage.start(case[1], true, now);
        try s.advance(now);
        const hit = t.Hit{ .part = .balloon, .label = 0, .choice_revision = s.stage.player.link(0, 0).?.revision };
        try s.gesture(a, .{ .input = .{ .kind = .move }, .hit = hit, .generation = s.stage.generation });
        try s.fireHover(a, s.hover.?.at.?);
        try std.testing.expectEqualStrings(case[2], s.stage.player.link(0, 0).?.label);
        try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = hit, .generation = s.stage.generation });
        try std.testing.expectEqual(4, peer.requests.items.len);
        inline for (.{ "Enter", "Hover", "SelectEx", "Select" }, 0..) |suffix, i| {
            const frame = peer.requests.items[i];
            try std.testing.expect(std.mem.find(u8, frame, "SecurityLevel: external\r\n") != null);
            const fields = if (i == 3) "Reference0: price\r\n\r\n" else "Reference0: " ++ case[3] ++ "\r\nReference1: price\r\n\r\n";
            try std.testing.expect(std.mem.endsWith(u8, frame, "ID: On" ++ case[0] ++ suffix ++ "\r\n" ++ fields));
        }
        try s.advance(s.stage.player.due);
        try std.testing.expectEqualStrings("selected", (try s.stage.player.actors(a))[0].text);
        try std.testing.expect(s.stage.player.external);
    }
}

test "baseware upgrade menu uses a user gesture without a Ghost grant or caption payload" {
    const Server = struct {
        fn exchange(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            if (std.mem.find(u8, frame, "ID: char2.popupmenu.type\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: 0\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: updateplatformbutton.caption\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: &Check https://example.invalid/\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    s.client.call = Server.exchange;
    try s.openMenu(a, .{}, 2);
    var snapshot = fixture.bridge.take() orelse return error.MissingMenu;
    defer snapshot.memory.deinit();
    const popup = menu.Popup{ .point = .{}, .options = .{
        .scope = snapshot.popup.?.scope,
        .io = std.testing.io,
        .ghost = snapshot.shell,
        .shell = snapshot.shell,
        .balloon = snapshot.balloon,
        .ghosts = snapshot.ghosts,
        .shells = snapshot.shells,
        .balloons = snapshot.balloons,
        .dress = snapshot.dress,
        .resources = snapshot.resources,
        .shell_scale = 100,
        .balloon_scale = 100,
        .topmost = false,
    } };
    var rows: menu.Rows = undefined;
    const command = outer: for (popup.root(&rows).rows) |parent| {
        const tools = parent.submenu orelse continue;
        for (tools.rows) |row| {
            if (!is(row.label, "&Check https://example.invalid/")) continue;
            try std.testing.expect(row.enabled and row.mnemonic);
            break :outer row.action;
        }
    } else return error.MissingUpgrade;
    try std.testing.expect(!try s.control(a, command));
    const click = relay.Gesture{ .input = .{ .kind = .tick }, .control = command };
    s.stage.player.dialogue_mode = .passive;
    try s.gesture(a, click);
    s.stage.player.dialogue_mode = .normal;
    fixture.bridge.config.headless = true;
    try s.gesture(a, click);
    fixture.bridge.config.headless = false;
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try s.gesture(a, click);
    const request = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.request_upgrade, request.kind);
    try std.testing.expectEqual(.manual, request.trigger);
    try std.testing.expectEqual(2, request.scope);
    try std.testing.expectEqual(0, request.menu_scope.?);
    try std.testing.expect(request.target.len == 0 and request.others.len == 0 and !s.done and s.close_by == null);
}

test "baseware upgrade requests require one direct local desktop talk and never inherit a relay, timer or notification" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const request = "\\![update,platform]";
    const Reply = struct {
        fn exchange(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            if (std.mem.find(u8, frame, "ID: OnRelay\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: " ++ request ++ "\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnRestricted\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nSecurityLevel: external\r\nValue: " ++ request ++ "\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    session.client.call = Reply.exchange;
    const local: t.Event = .{ .id = "OnTalk" };
    try session.play(a, local, "\\![update,platform,extra]\\![update,ghost+platform]", .replace, 0);
    try session.advance(session.stage.player.due);
    _ = try session.handle(a, .{ .frame = .{ .kind = .script_untranslated, .payload = request } });
    try session.advance(session.stage.player.due);
    _ = try session.send(a, .{ .id = "OnRestricted" });
    try session.advance(session.stage.player.due);
    try session.notice(a, .{ .kind = .event, .event = .{ .id = "OnRelay", .sender_type = "external,raise" } });
    try session.advance(session.stage.player.due);
    try session.restricted(a, request ++ "\\![raise,OnRelay]", false, 0, false);
    try session.advance(session.stage.player.due);
    try session.play(a, local, "\\![timerraise,50,1,OnRelay]", .replace, 0);
    try session.advance(session.stage.player.due);
    try session.directive(a, (try session.timers.pop(session.gpa, a, std.math.maxInt(u64))).?, 0);
    try session.advance(session.stage.player.due);
    fixture.bridge.config.headless = true;
    try session.play(a, local, request, .replace, 0);
    try session.advance(session.stage.player.due);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    fixture.bridge.config.headless = false;
    try session.play(a, local, "\\1" ++ request ++ request ++ "after", .replace, 0);
    try session.advance(session.stage.player.due);
    const message = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.request_upgrade, message.kind);
    try std.testing.expectEqual(.script, message.trigger);
    try std.testing.expectEqual(1, message.scope);
    try std.testing.expectEqualStrings("after", (try session.stage.player.actors(a))[1].text);
}

test "baseware upgrade follows the same talk across pages but never repeats a spent request" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const player = &s.stage.player;
    try s.play(a, .{ .id = "OnTalk" }, "Ready?\\x\\![update,platform]Next\\x\\![update,platform]Done", .replace, 0);
    try s.advance(player.due);
    try std.testing.expect(player.waiting);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    const enter = t.Input{ .kind = .key, .vk = 13 };
    try s.gesture(a, .{ .input = enter, .generation = s.stage.generation });
    try s.advance(player.due);
    try std.testing.expectEqualStrings("Next", (try player.actors(a))[0].text);
    try std.testing.expectEqual(.request_upgrade, (try relay.decode(relay.Notice, a, try fixture.bridge.poll(a))).kind);
    try s.gesture(a, .{ .input = enter, .generation = s.stage.generation });
    try s.advance(player.due);
    try std.testing.expectEqualStrings("Done", (try player.actors(a))[0].text);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "baseware upgrade belongs to the resumed parent, not an embed or its replacement root" {
    const Reply = struct {
        fn exchange(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            if (std.mem.find(u8, frame, "ID: OnIntro\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: intro\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnProbe\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \\1\\![update,platform]ask\\x\\1\\![update,platform]child\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const player = &s.stage.player;
    s.client.call = Reply.exchange;
    const source: t.Event = .{ .id = "OnTalk" };
    try s.play(a, source, "\\![embed,OnIntro]\\![update,platform]parent", .replace, 0);
    try s.advance(player.due);
    try std.testing.expectEqualStrings("introparent", (try player.actors(a))[0].text);
    try std.testing.expectEqual(.request_upgrade, (try relay.decode(relay.Notice, a, try fixture.bridge.poll(a))).kind);

    for ([_]Bytes{ "embed", "embedrestart" }) |verb| {
        const script = try std.fmt.allocPrint(a, "\\![{s},OnProbe]\\0\\![update,platform]parent", .{verb});
        try s.play(a, source, script, .replace, 0);
        try s.advance(player.due);
        try std.testing.expect(player.waiting);
        try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
        try s.gesture(a, .{ .input = .{ .kind = .key, .vk = 32 }, .generation = s.stage.generation });
        try s.advance(player.due);
        try std.testing.expectEqualStrings("child", (try player.actors(a))[1].text);
        const report = try fixture.bridge.poll(a);
        if (is(verb, "embed")) {
            const message = try relay.decode(relay.Notice, a, report);
            try std.testing.expectEqual(.request_upgrade, message.kind);
            try std.testing.expectEqual(0, message.scope);
        } else try std.testing.expectEqualStrings("", report);
    }
}

test "baseware upgrade delivers old and new version pairs and falls back only without talk in both SHIORI dialects" {
    const release = @import("release");
    const Capture = struct {
        legacy: bool,
        reply: Bytes,
        menu_scope: ?u32,
        events: std.ArrayList(Bytes) = .empty,
        arena: Allocator,

        fn exchange(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const req = try @import("protocol.zig").parse(a, frame);
            const id = req.get(if (self.legacy) "Event" else "ID") orelse "";
            const special = is(id, "OnBasewareUpdating") or is(id, "OnBasewareUpdated");
            if (special or is(id, "OnClose") or is(id, "OnCloseAll") or is(id, "OnBoot") or is(id, "OnFirstBoot")) {
                try self.events.append(self.arena, try self.arena.dupe(u8, id));
                try std.testing.expectEqualStrings(if (self.legacy) "GET Sentence" else "GET", req.method.?);
                if (special) {
                    try std.testing.expectEqualStrings(release.version, req.get("Reference0").?);
                    try std.testing.expectEqualStrings(release.version ++ ".0", req.get("Reference1").?);
                    try std.testing.expect(req.get("Reference2") == null);
                    return self.reply;
                }
                if (is(id, "OnBoot")) try std.testing.expectEqualStrings("Day", req.get("Reference0").?);
                if (is(id, "OnClose") or is(id, "OnCloseAll")) {
                    try std.testing.expectEqualStrings("user", req.get("Reference0").?);
                    try std.testing.expectEqualStrings(if (self.menu_scope == null) "2" else "0", req.get("Reference1").?);
                    try std.testing.expectEqualStrings("2", req.get("Reference2").?);
                }
            }
            return if (self.legacy) "SHIORI/2.5 204 No Content\r\n\r\n" else "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]bool{ false, true }) |legacy| for (0..4) |scenario| {
        var pool = Arena.init(std.testing.allocator);
        defer pool.deinit();
        const a = pool.allocator();
        var fixture: ExplorerTest = undefined;
        try fixture.init(a, tmp.dir);
        defer fixture.deinit();
        const session = &fixture.session;
        const prefix: Bytes = if (legacy) "SHIORI/2.5 200 OK\r\nSentence: " else "SHIORI/3.0 200 OK\r\nValue: ";
        var capture = Capture{
            .legacy = legacy,
            .arena = a,
            .menu_scope = if (scenario == 1) 0 else null,
            .reply = switch (scenario) {
                0 => try std.mem.concat(a, u8, &.{ prefix, "handled\\e\r\n\r\n" }),
                1 => try std.mem.concat(a, u8, &.{ prefix, "\r\n\r\n" }),
                2 => "SHIORI/3.0 400 Bad Request\r\n\r\n",
                else => "SHIORI/3.0 204 No Content\r\n\r\n",
            },
        };
        session.client = .{ .charset = "CP932", .legacy = if (legacy) "2.5" else null, .context = &capture, .call = Capture.exchange };
        session.stage.info.legacy = legacy;
        session.stage.info.first = scenario == 3;
        fixture.bridge.config.personal.baseware_version = "0.0.1";
        try session.startup();
        if (scenario == 0) try std.testing.expectEqualStrings("handled", (try session.stage.player.actors(a))[0].text);
        try session.notice(a, .{ .kind = .baseware_updating, .scope = 2, .menu_scope = capture.menu_scope });
        if (scenario == 0) {
            try std.testing.expect(session.stage.player.busy and !session.done);
            try session.advance(session.stage.player.due);
            try std.testing.expectEqualStrings("handled", (try session.stage.player.actors(a))[0].text);
        }
        try std.testing.expect(session.done);
        try std.testing.expectEqualStrings(switch (scenario) {
            0 => "OnBasewareUpdated,OnBasewareUpdating",
            3 => "OnFirstBoot,OnBoot,OnBasewareUpdating,OnCloseAll,OnClose",
            else => "OnBasewareUpdated,OnBoot,OnBasewareUpdating,OnCloseAll,OnClose",
        }, try std.mem.join(a, ",", capture.events.items));
    };
}

test "resident system samples keep CP932 startup callbacks alive with unencodable OS metadata" {
    const Capture = struct {
        read: bool = false,
        notified: bool = false,
        booted: bool = false,

        fn exchange(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, frame, "ID: OnInitialize\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValueNotify: \\![get,property,OnRead,system.os.name,system.cpu.num,system.cpu.name]\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnRead\r\n") != null) {
                try std.testing.expect(std.mem.startsWith(u8, frame, "GET SHIORI/3.0\r\nCharset: CP932\r\n"));
                try std.testing.expect(std.mem.find(u8, frame, "Reference0:") == null);
                try std.testing.expect(std.mem.find(u8, frame, "Reference1: 8\r\nReference2: \x95\x5c\r\n") != null);
                self.read = true;
            } else if (std.mem.find(u8, frame, "ID: OnNotifyOSInfo\r\n") != null) {
                try std.testing.expect(std.mem.find(u8, frame, ",10.0,\r\nReference1: \x95\x5c,") != null);
                self.notified = true;
            } else if (std.mem.find(u8, frame, "ID: OnBoot\r\n") != null) {
                self.booted = true;
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    var fixture: ExplorerTest = undefined;
    try fixture.init(pool.allocator(), tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    var capture: Capture = .{};
    fixture.ghost.charset = "CP932";
    const stage = try Stage.init(&fixture.bridge, &fixture.ghost);
    session.stage.deinit();
    session.stage = stage;
    session.client = .{ .charset = fixture.ghost.charset, .context = &capture, .call = Capture.exchange };
    session.properties.system = .{};
    const machine = &session.properties.system.?.machine;
    machine.name.set("OS \u{20bb7}");
    machine.version.set("10.0");
    machine.count = 8;
    machine.cpu_name.set("表");
    try session.startup();
    try std.testing.expect(capture.read and capture.notified and capture.booted);
}

test "resident system samples notify before boot and deliver load edges only once when idle" {
    const Capture = struct {
        started: u8 = 0,
        edges: usize = 0,

        fn exchange(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const capture: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, frame, "ID: OnNotifyOSInfo\r\n") != null) {
                try std.testing.expectEqual(0, capture.started);
                try std.testing.expect(std.mem.startsWith(u8, frame, "NOTIFY "));
                try std.testing.expect(std.mem.find(u8, frame, "Reference0: " ++ (if (@import("builtin").os.tag == .windows) "Windows" else "Linux") ++ ",") != null);
                const pos = std.mem.find(u8, frame, "Reference2: ") orelse return error.MissingMemory;
                const total = std.mem.sliceTo(frame[pos + "Reference2: ".len ..], ',');
                try std.testing.expect(try std.fmt.parseInt(u64, total, 10) > 0);
                capture.started = 1;
            } else if (std.mem.find(u8, frame, "ID: OnNotifyInternationalInfo\r\n") != null) {
                try std.testing.expectEqual(1, capture.started);
                try std.testing.expect(std.mem.startsWith(u8, frame, "NOTIFY "));
                try std.testing.expect(std.mem.find(u8, frame, "Reference3: ") != null);
                capture.started = 2;
            } else if (std.mem.find(u8, frame, "ID: OnBoot\r\n") != null) {
                try std.testing.expectEqual(2, capture.started);
                capture.started = 3;
            } else if (std.mem.find(u8, frame, "LoadHigh\r\n") != null or std.mem.find(u8, frame, "LoadLow\r\n") != null) {
                const expected = [_]Bytes{
                    "ID: OnCPULoadHigh\r\nReference0: 80\r\n",
                    "ID: OnMemoryLoadHigh\r\nReference0: 85\r\n",
                    "ID: OnCPULoadLow\r\nReference0: 59\r\n",
                    "ID: OnMemoryLoadLow\r\nReference0: 59\r\n",
                };
                try std.testing.expect(capture.edges < expected.len);
                try std.testing.expect(std.mem.startsWith(u8, frame, "GET "));
                try std.testing.expect(std.mem.find(u8, frame, expected[capture.edges]) != null);
                capture.edges += 1;
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    var capture: Capture = .{};
    session.client.context = &capture;
    session.client.call = Capture.exchange;
    try session.startup();
    try std.testing.expectEqual(3, capture.started);

    const monitor = &session.properties.system.?;
    monitor.* = .{ .next_ms = std.math.maxInt(u64) };
    var idle: u64 = 0;
    monitor.sample(.{ .ticks = .{ .total = 0, .idle = idle } });
    // A pending High cools off in the dead band. After a real High, the
    // pending Low rebounds immediately; neither stale event may escape.
    for ([_]u8{ 99, 30, 80, 80, 70, 80, 80, 80, 80, 40, 95, 95, 60, 59, 59, 59 }, 1..) |load, i| {
        idle += 100 - load;
        const mem: u64 = if (load == 80) 85 else load;
        monitor.sample(.{ .ticks = .{ .total = i * 100, .idle = idle }, .memory = .{ .total_kb = 100, .available_kb = 100 - mem } });
        session.stage.player.dialogue_mode = if (i == 4 or i == 7 or i == 10) .passive else .normal;
        session.clock_second = 0;
        try session.scheduled(a, relay.time(session.io));
        if (i <= 7) try std.testing.expectEqual(0, capture.edges);
        if (i >= 9 and i <= 13) try std.testing.expectEqual(2, capture.edges);
    }
    try std.testing.expectEqual(4, capture.edges);
}

test "resident dictionary resolves each legacy word once in speaking text and never plays word headers" {
    const Peer = struct {
        const kinds = [_]Bytes{ "\\ms", "\\mz", "\\ml", "\\mc", "\\mh", "\\mt", "\\me", "\\mp", "\\m?", "\\dms", "\\ms" };
        count: usize = 0,

        fn call(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const req = try @import("protocol.zig").parse(a, raw);
            if (is(req.get("Event") orelse "", "OnBoot"))
                return "SHIORI/2.5 200 OK\r\nSentence: \\0\\%ms\\_!%me\\_!\\_?%mp\\_?\\![unknown,%mz]%mx\\_q%ms%mz%ml%mc%mh%mt%me%mp%m?%dms\\?%ms\\e%ms\r\n\r\n";
            try std.testing.expectEqualStrings("GET Word", req.method.?);
            try std.testing.expectEqualStrings("2.5", req.version);
            try std.testing.expect(self.count < kinds.len);
            try std.testing.expectEqualStrings(kinds[self.count], req.get("Type") orelse "");
            self.count += 1;
            return switch (self.count) {
                1 => "SHIORI/2.5 200 OK\r\nWord: Alice[1]\\![raise,OnBad]%ms%*\\-\r\nValueNotify: \\![raise,OnBad]\r\nSentence: wrong\r\n\r\n",
                2 => "SHIORI/2.5 204 No Content\r\nWord: wrong\r\n\r\n",
                3 => "SHIORI/2.5 200 OK\r\nWord: \r\n\r\n",
                4 => "SHIORI/2.5 200 OK\r\nValue: wrong\r\n\r\n",
                5 => "SHIORI/2.5 500 Error\r\nWord: wrong\r\n\r\n",
                11 => "SHIORI/2.5 200 OK\r\nWord: Alice\r\n\r\n",
                else => try a.print("SHIORI/2.5 200 OK\r\nWord: {d}\r\n\r\n", .{self.count}),
            };
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var peer: Peer = .{};
    s.client = .{ .charset = "UTF-8", .legacy = "2.5", .context = &peer, .call = Peer.call };
    s.stage.info.legacy = true;
    var event_pool = Arena.init(std.testing.allocator);
    defer event_pool.deinit();
    _ = try s.send(event_pool.allocator(), .{ .id = "OnBoot" });
    _ = event_pool.reset(.free_all);
    try s.advance(s.stage.player.due);
    const actor = (try s.stage.player.actors(a))[0];
    // The unknown punctuation command before the last word must not
    // consume Alice as part of its extension name.
    try std.testing.expectEqualStrings("%ms%me%mpAlice[1]\\![raise,OnBad]%ms%*\\-678910Alice", actor.text);
    try std.testing.expect(!actor.marker and !s.done and actor.links.len == 0);
    try std.testing.expectEqual(Peer.kinds.len, peer.count);
}

test "resident dictionary rejects external input, stops on downgrade and shares the event budget" {
    const Peer = struct {
        const answer = "SHIORI/2.5 200 OK\r\nWord: [script:bad]\r\n\r\n";
        count: usize = 0,
        restricted: bool = false,

        fn call(ctx: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.startsWith(u8, raw, "GET Sentence ")) return "SHIORI/2.5 200 OK\r\nSentence: X%ms\r\n\r\n";
            try std.testing.expect(std.mem.startsWith(u8, raw, "GET Word "));
            self.count += 1;
            if (self.restricted) return "SHIORI/2.5 200 OK\r\nWord: first\r\nSecurityLevel: external\r\n\r\n";
            return answer;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var peer: Peer = .{};
    s.client = .{ .charset = "UTF-8", .legacy = "2.5", .context = &peer, .call = Peer.call };
    s.stage.info.legacy = true;
    const local: t.Event = .{ .id = "" };
    _ = try s.handle(a, .{ .frame = .{ .kind = .script_untranslated, .payload = "%ms" } });
    _ = try s.handle(a, .{ .frame = .{ .kind = .request, .payload = "GET SHIORI/3.0\r\nID: OnTalk\r\nSecurityLevel: local\r\n\r\n" } });
    try s.play(a, .{ .id = "OnTalk", .sender_type = "external,raise" }, "%ms", .replace, 0);
    try std.testing.expectEqual(0, peer.count);

    s.exchanges_left = 1;
    s.bytes_left = Peer.answer.len;
    try s.play(a, local, "\\_a%ms%*", .replace, 0);
    try s.advance(s.stage.player.due);
    const actor = (try s.stage.player.actors(a))[0];
    try std.testing.expectEqualStrings("[script:bad]", actor.text);
    try std.testing.expect(actor.marker and actor.links.len == 0);
    try std.testing.expectEqual(0, s.bytes_left);
    try std.testing.expectError(error.EventChainLimit, s.play(a, local, "%ms", .replace, 0));
    try std.testing.expectEqual(1, peer.count);
    s.exchanges_left = 3;
    s.bytes_left = Peer.answer.len - 1;
    try std.testing.expectError(error.EventChainLimit, s.play(a, local, "%ms", .replace, 0));
    try std.testing.expectEqual(2, peer.count);

    s.bytes_left = ipc.max_payload;
    peer.restricted = true;
    try s.play(a, local, "%ms%ms\\-%selfname%*%mp", .replace, 0);
    try s.advance(s.stage.player.due);
    try std.testing.expectEqual(3, peer.count);
    const downgraded = (try s.stage.player.actors(a))[0];
    try std.testing.expectEqualStrings("firstA", downgraded.text);
    try std.testing.expect(downgraded.marker);
    try std.testing.expect(s.stage.player.external and !s.done);
    s.bridge.stop.set(s.io);
    try s.play(a, local, "%ms", .replace, 0);
    try std.testing.expectEqual(3, peer.count);
}

test "desktop actions require a direct local talk and expire on script replacement" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const script =
        \\\j[mailto:to@example.org]\![open,browser,https://example.org/]\![create,shortcut]
        \\\![open,mailer,]\![open,file,]\![create,shortcut,startup]\j[script:ignored]\![open,editor,notes.txt,8]
    ;
    for ([_]t.Event{
        .{ .id = "OnTest", .external = true },     .{ .id = "OnOtherGhostTalk", .sender_type = "external" },
        .{ .id = "OnTest", .confidential = true }, .{ .id = "OnTest" },
    }, 0..) |ev, i| {
        try s.play(a, ev, script, .replace, @intFromBool(i == 3));
        try s.advance(relay.time(s.io));
        try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    }
    try s.restricted(a, script, false, 0, false);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try s.play(a, .{ .id = "OnBoot" }, script, .replace, 0);
    try s.advance(relay.time(s.io));
    var notices = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
    const check: relay.Notice = .{ .kind = .desktop_current, .desktop_generation = s.stage.generation };
    for ([_]Bytes{ "mailer", "browser", "shortcut", "editor" }) |kind| {
        const msg = try relay.decode(relay.Notice, a, notices.next() orelse return error.MissingDesktopAction);
        try std.testing.expectEqual(.desktop_action, msg.kind);
        try std.testing.expectEqualStrings(kind, @tagName(msg.desktop.?.kind));
        try std.testing.expectEqual(check.desktop_generation, msg.desktop_generation);
    }
    try std.testing.expect(notices.next() == null);
    try std.testing.expectEqualStrings("current", try s.handle(a, .{ .signal = &check }));
    try s.play(a, .{ .id = "OnNext" }, "next", .replace, 0);
    try std.testing.expectEqualStrings("", try s.handle(a, .{ .signal = &check }));
}

test "desktop actions survive page turns but a retained peer choice cannot inherit local permission" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const now = relay.time(s.io);
    try s.play(a, .{ .id = "OnOtherGhostTalk", .sender_type = "external" }, "\\q[go,\"script:\\![create,shortcut]\\![update,platform]\\![updatebymyself]\"]", .replace, 1);
    try s.advance(relay.time(s.io));
    try s.play(a, .{ .id = "OnTest" }, "\\C\\x\\j[https://example.org/]", .replace, 0);
    try s.advance(relay.time(s.io));
    const old = s.stage.player.link(0, 0) orelse return error.MissingChoice;
    try std.testing.expect(try s.choose(a, try interaction.select(a, old), old, .{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon, .label = 0 }, .generation = s.stage.generation }));
    try s.advance(relay.time(s.io));
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));

    try s.play(a, .{ .id = "OnTest" }, "\\x\\j[https://example.org/]", .replace, 0);
    try s.advance(relay.time(s.io));
    s.turnPage(now);
    try s.advance(relay.time(s.io));
    const msg = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqualStrings("https://example.org/", msg.desktop.?.value);
    try std.testing.expectEqual(s.stage.generation, msg.desktop_generation.?);
}

test "desktop actions keep prompt origin across submit, cancel and timeout fallback after a new talk" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const Peer = struct {
        fallback: bool = false,
        ids: [2]Bytes = undefined,
        count: usize = 0,

        fn call(ctx: *anyopaque, arena: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(arena, frame);
            const id = msg.get("ID") orelse return error.MissingEvent;
            if (is(id, "OnTranslate") or is(id, "inputbox.defaultleft") or is(id, "inputbox.defaulttop") or is(id, "inputbox.autocomplete"))
                return "SHIORI/3.0 204 No Content\r\n\r\n";
            if (self.count == self.ids.len) return error.UnexpectedEvent;
            self.ids[self.count] = try arena.dupe(u8, id);
            self.count += 1;
            if (self.fallback and is(id, "OnUserInputCancel")) return "SHIORI/3.0 204 No Content\r\n\r\n";
            return "SHIORI/3.0 200 OK\r\nValue: \\![create,shortcut]\r\n\r\n";
        }
    };
    var peer: Peer = .{};
    s.client.context = &peer;
    s.client.call = Peer.call;
    const local: t.Event = .{ .id = "OnTest" };
    for ([_]t.Event{ .{ .id = "OnOtherGhostTalk", .sender_type = "external" }, .{ .id = "OnTest", .confidential = true }, local }, 0..) |origin, index| {
        for ([_]u32{ 13, 27, 0 }) |key| {
            peer = .{ .fallback = key == 0 };
            try s.play(a, origin, "\\![open,inputbox,task,60000]", .replace, @intFromBool(index == 0));
            try s.advance(relay.time(s.io));
            try std.testing.expect(s.stage.prompt.active());
            // The editor survives replacement; the new talk must neither give
            // a peer permission nor revoke a local prompt's original authority.
            try s.play(a, .{ .id = "OnNext", .confidential = index == 2 }, "next", .replace, 0);
            try s.advance(relay.time(s.io));
            if (key == 0) {
                s.stage.prompt.expires = 0;
                try s.edit(a, .{ .kind = .tick });
            } else try s.edit(a, .{ .kind = .key, .vk = key });
            try s.advance(relay.time(s.io));
            try std.testing.expectEqual(@as(usize, if (key == 0) 2 else 1), peer.count);
            try std.testing.expectEqualStrings(if (key == 13) "OnUserInput" else "OnUserInputCancel", peer.ids[0]);
            if (key == 0) try std.testing.expectEqualStrings("OnUserInput", peer.ids[1]);
            const report = try fixture.bridge.poll(a);
            if (index == 2) {
                const msg = try relay.decode(relay.Notice, a, report);
                try std.testing.expectEqual(.shortcut, msg.desktop.?.kind);
            } else try std.testing.expectEqualStrings("", report);
        }
    }
}

test "wallpaper routes a local root request or a single unhandled image drop, never peer, nested or external replies" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const script = "\\![set,wallpaper,ghost/Test/picture.png,stretch-y]";
    for ([_]t.Event{ .{ .id = "OnBoot", .external = true }, .{ .id = "OnOtherGhostTalk", .sender_type = "external" }, .{ .id = "OnPrivate", .confidential = true } }) |ev| {
        try s.play(a, ev, script, .replace, 0);
        try s.advance(s.stage.player.due);
    }
    try s.play(a, .{ .id = "OnRaised" }, script, .replace, 1);
    try s.advance(s.stage.player.due);
    try s.restricted(a, script, false, 0, false);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try s.play(a, .{ .id = "OnBoot" }, script, .replace, 0);
    try s.advance(s.stage.player.due);
    const request = (try relay.decode(relay.Notice, a, try fixture.bridge.poll(a))).wallpaper.?;
    try std.testing.expect(!request.drop);
    try std.testing.expectEqual(.@"stretch-y", request.mode);
    try std.testing.expectEqualStrings("ghost/Test/picture.png", request.path);
    const path = try std.fs.path.join(a, &.{ fixture.ghost.root, "picture.png" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "picture.png", .data = "" });
    try s.gesture(a, .{ .input = .{ .kind = .drop, .text = try std.mem.join(a, "\x01", &.{ path, path }) } });
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try s.gesture(a, .{ .input = .{ .kind = .drop, .text = path } });
    const drop = (try relay.decode(relay.Notice, a, try fixture.bridge.poll(a))).wallpaper.?;
    try std.testing.expect(drop.drop);
    try std.testing.expectEqualStrings(path, drop.path);
}

test "wallpaper script choices keep their own authority across opposite continuations" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const peer: t.Event = .{ .id = "OnOtherGhostTalk", .sender_type = "external" };
    const normal: t.Event = .{ .id = "OnBoot" };
    const choice =
        \\\q[Continue,"script:\![set,wallpaper]chosen"]
    ;
    for ([_]bool{ false, true }) |allowed| {
        try s.play(a, if (allowed) normal else peer, choice, .replace, if (allowed) 0 else 1);
        try s.advance(s.stage.player.due);
        try s.play(a, if (allowed) peer else normal, "\\Cnext", .replace, if (allowed) 1 else 0);
        try s.advance(s.stage.player.due);
        try s.gesture(a, .{
            .input = .{ .kind = .up },
            .hit = .{ .part = .balloon, .label = 0 },
            .generation = s.stage.generation,
        });
        try s.advance(s.stage.player.due);
        try std.testing.expectEqualStrings("chosen", (try s.stage.player.actors(a))[0].text);
        const messages = try fixture.bridge.poll(a);
        if (allowed) {
            const request = (try relay.decode(relay.Notice, a, messages)).wallpaper.?;
            try std.testing.expect(!request.drop and request.path.len == 0);
        } else try std.testing.expectEqualStrings("", messages);
    }
}

test "wallpaper choice starts a fresh restore after one authorized request but never elevates a peer" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    s.client.call = struct {
        fn exchange(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            if (std.mem.find(u8, frame, "ID: OnRestore\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \\![set,wallpaper]clicked\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    }.exchange;
    const script = "\\![set,wallpaper,ghost/Test/picture.png]\\![set,wallpaper]\\q[Restore,OnRestore]";
    for ([_]t.Event{ .{ .id = "OnBoot" }, .{ .id = "OnOtherGhostTalk", .sender_type = "external" } }, 0..) |event, depth| {
        try s.play(a, event, script, .replace, @intCast(depth));
        try s.advance(s.stage.player.due);
        const initial = try fixture.bridge.poll(a);
        if (depth == 0) {
            const set = (try relay.decode(relay.Notice, a, initial)).wallpaper.?;
            try std.testing.expectEqualStrings("ghost/Test/picture.png", set.path);
        } else try std.testing.expectEqualStrings("", initial);
        try s.gesture(a, .{
            .input = .{ .kind = .up },
            .hit = .{ .part = .balloon, .label = 0 },
            .generation = s.stage.generation,
        });
        try s.advance(s.stage.player.due);
        try std.testing.expectEqualStrings("clicked", (try s.stage.player.actors(a))[0].text);
        const messages = try fixture.bridge.poll(a);
        if (depth == 0) {
            const restore = (try relay.decode(relay.Notice, a, messages)).wallpaper.?;
            try std.testing.expect(!restore.drop and restore.path.len == 0);
        } else try std.testing.expectEqualStrings("", messages);
    }
}

test "wallpaper fallback bypasses unencodable file events but honors the ordered SHIORI handlers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const Receiver = struct {
        calls: usize = 0,
        fn exchange(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, frame, "ID: OnTranslate\r\n") != null) return "SHIORI/3.0 204 No Content\r\n\r\n";
            self.calls += 1;
            if (self.calls == 1) {
                try std.testing.expect(std.mem.find(u8, frame, "ID: OnFileDropEx\r\n") != null);
                return "SHIORI/3.0 204 No Content\r\n\r\n";
            }
            if (self.calls == 2) {
                try std.testing.expect(std.mem.find(u8, frame, "ID: OnFileDrop2\r\n") != null);
                return "SHIORI/3.0 204 No Content\r\n\r\n";
            }
            try std.testing.expect(std.mem.find(u8, frame, "ID: OnFileDrop\r\n") != null);
            return "SHIORI/3.0 200 OK\r\nValue: handled\r\n\r\n";
        }
    };
    var receiver: Receiver = .{};
    s.client.context = &receiver;
    s.client.call = Receiver.exchange;
    s.client.charset = "ASCII";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "夏.png", .data = "" });
    const path = try std.fs.path.join(a, &.{ fixture.ghost.root, "夏.png" });
    try s.gesture(a, .{ .input = .{ .kind = .drop, .text = path } });
    const drop = (try relay.decode(relay.Notice, a, try fixture.bridge.poll(a))).wallpaper.?;
    try std.testing.expect(drop.drop);
    try std.testing.expectEqualStrings(path, drop.path);
    try std.testing.expect(try drop.result(a, true, s.client.charset) == null);
    try std.testing.expectEqual(0, receiver.calls);
    s.client.charset = "UTF-8";
    try s.gesture(a, .{ .input = .{ .kind = .drop, .text = path } });
    try s.advance(s.stage.player.due);
    try std.testing.expectEqual(3, receiver.calls);
    try std.testing.expectEqualStrings("handled", (try s.stage.player.actors(a))[0].text);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "resident tray confines peer replies, nested raises and ValueNotify and preserves SHIORI callback headers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const Capture = struct {
        frame: Bytes = "",
        fn call(ctx: *anyopaque, arena: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, frame, "ID: OnTrayProbe\r\n") != null)
                return "SHIORI/3.0 204 No Content\r\nValueNotify: \\![set,trayicon,test.ico,--duration=100]\r\nValueNotify: \\![set,trayballoon,--text=allowed]\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnTrayDeny\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nSecurityLevel: external\r\nValueNotify: \\![set,trayicon,denied.ico]\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnOtherGhostTalk\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \\![raise,OnNested]\r\nValueNotify: \\![set,trayballoon,--text=peer]\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnNested\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \\![set,tasktrayicon,nested.ico]\r\n\r\n";
            self.frame = try arena.dupe(u8, frame);
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var capture: Capture = .{};
    session.client = .{ .context = &capture, .call = Capture.call, .charset = "UTF-8" };
    const script = "\\![set,tasktrayicon,foo.ico,Test,--duration=80,--runcount=3]\\![set,trayballoon,--text=first,--text=second,--title=Hello,--icon=warning,--timeout=30]";
    try session.stage.start(script, true, 0);
    try session.advance(0);
    _ = try session.handle(a, .{ .frame = .{ .kind = .value_notify, .payload = script } });
    try session.notice(a, .{ .kind = .event, .event = .{ .id = "OnOtherGhostTalk", .sender_type = "external" } });
    try session.advance(relay.time(session.io) + 100);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));

    try session.stage.start(script, false, 0);
    try session.advance(0);
    var lines = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
    const icon = (try relay.decode(relay.Notice, a, lines.next().?)).tray.?.icon;
    try std.testing.expectEqual(80, icon.duration);
    try std.testing.expectEqual(3, icon.runs.?);
    const msg = try relay.decode(relay.Notice, a, lines.next().?);
    const note = msg.tray.?.balloon;
    try std.testing.expectEqualStrings("first\nsecond", note.text);
    try std.testing.expectEqual(.warning, note.icon);
    try std.testing.expectEqual(30, note.timeout);
    _ = try session.fire(a, .{ .id = "OnTrayDeny" }, .replace, 3);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    _ = try session.fire(a, .{ .id = "OnTrayProbe" }, .replace, 3);
    var notifications = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
    const image = (try relay.decode(relay.Notice, a, notifications.next().?)).tray.?.icon;
    try std.testing.expectEqualStrings("test.ico", image.path);
    try std.testing.expectEqual(100, image.duration);
    const allowed = try relay.decode(relay.Notice, a, notifications.next().?);
    try std.testing.expectEqual(4, allowed.depth);
    try std.testing.expectEqualStrings("allowed", allowed.tray.?.balloon.text);
    try std.testing.expect(notifications.next() == null);
    fixture.bridge.config.headless = true;
    try session.stage.start(script, false, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));

    var pending: @import("tray.zig").Notifications = .{};
    defer pending.clear();
    for ([_]?Bytes{ null, "2.5" }) |legacy| {
        session.client.legacy = legacy;
        pending.replace(try .init(session.gpa, note, msg.depth, 0, 1));
        try std.testing.expect(pending.capture(99, .click, 1));
        const result = (try pending.finish(a)).?;
        try session.notice(a, .{ .kind = .event, .event = result.event, .depth = result.depth });
        const header = if (legacy != null) "Event: OnTrayBalloonClick\r\n" else "ID: OnTrayBalloonClick\r\n";
        try std.testing.expect(std.mem.find(u8, capture.frame, header) != null);
        try std.testing.expect(std.mem.endsWith(u8, capture.frame, "Reference0: Hello\r\nReference1: first\\nsecond\r\n\r\n"));
    }
}

test "system dialogs deliver private path, custom On ID, RGB and close callbacks from local scripts only" {
    const dialogs = @import("system_dialog.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const Capture = struct {
        frame: Bytes = "",
        fn call(ctx: *anyopaque, arena: Allocator, frame: Bytes) !Bytes {
            if (std.mem.find(u8, frame, "ID: OnTranslate\r\n") == null) {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                self.frame = try arena.dupe(u8, frame);
                return "SHIORI/3.0 200 OK\r\nValue: received\r\n\r\n";
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var capture: Capture = .{};
    session.client.context = &capture;
    session.client.call = Capture.call;
    session.stage.info.others = &.{"Listener"};
    const owner: [32]u8 = @splat('a');
    var queue: dialogs.Queue = .{};
    defer queue.deinit();
    const script =
        \\\![open,dialog,open,--title=Open here,--filter=Text|*.txt;*.dic|All|*.*,--id=read]
        \\\![open,dialog,folder,--id=OnPick]
        \\\![open,dialog,color,--color=255 0 12,--id=palette]
        \\\![open,dialog,save,--dir=__system_mydocument__,--name=test,--ext=txt,--id=OnSave]
        \\\![close,dialog,OnSave]
    ;
    try session.stage.start(script, true, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try session.stage.start(script, false, 0);
    try session.advance(0);
    try std.testing.expect(!session.stage.player.busy);
    var lines = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
    while (lines.next()) |line| {
        const msg = try relay.decode(relay.Notice, a, line);
        try std.testing.expectEqual(.system_dialog, msg.kind);
        try queue.submit(std.testing.allocator, owner, msg.dialog.?);
    }
    const path = try std.fs.path.join(a, &.{ fixture.ghost.root, "文,書.txt" });
    const cases = [_]struct { selection: dialogs.Selection, header: Bytes }{
        .{ .selection = .{ .path = path }, .header = try std.fmt.allocPrint(a, "ID: OnSystemDialog\r\nReference0: open\r\nReference1: read\r\nReference2: {s}\r\n", .{path}) },
        .{ .selection = .{ .path = fixture.ghost.root }, .header = try std.fmt.allocPrint(a, "ID: OnPick\r\nReference0: folder\r\nReference1: OnPick\r\nReference2: {s}\r\n", .{fixture.ghost.root}) },
        .{ .selection = .{ .rgb = 0x0a00ff }, .header = "ID: OnSystemDialog\r\nReference0: color\r\nReference1: palette\r\nReference2: 10,0,255\r\n" },
        .{ .selection = .{ .path = path }, .header = "ID: OnSystemDialogCancel\r\nReference0: save\r\nReference1: OnSave\r\n\r\n" },
    };
    for (cases) |case| {
        var entry = queue.take() orelse return error.MissingDialog;
        defer entry.deinit();
        switch (entry.command.kind) {
            .open => {
                try std.testing.expectEqualStrings("Open here", entry.command.title);
                try std.testing.expectEqualStrings("Text|*.txt;*.dic|All|*.*", entry.command.filter);
            },
            .color => try std.testing.expectEqual(0xff000c, entry.command.color),
            .save => {
                try std.testing.expectEqualStrings("__system_mydocument__", entry.command.dir);
                try std.testing.expectEqualStrings("test.txt", try entry.command.initialName(a));
            },
            else => {},
        }
        const bytes = try relay.encode(a, try relay.dialogResult(a, &entry, case.selection, session.client.charset));
        const reply = try relay.decode(relay.Notice, a, bytes);
        _ = try session.handle(a, .{ .signal = &reply });
        try std.testing.expect(std.mem.find(u8, capture.frame, case.header) != null);
        try session.advance(session.stage.player.due);
        try std.testing.expectEqualStrings("received", (try session.stage.player.actors(a))[0].text);
        try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    }
    try std.testing.expect(queue.take() == null);
    fixture.bridge.config.headless = true;
    try session.stage.start(script, false, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "system dialogs stop recursive cancellation chains at the originating event limit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const Repeat = struct {
        cancellations: usize = 0,

        fn call(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, frame, "ID: OnTranslate\r\n") != null) return "SHIORI/3.0 204 No Content\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnSystemDialogCancel\r\n") != null) self.cancellations += 1;
            return "SHIORI/3.0 200 OK\r\nValue: \\![open,dialog,folder,--id=x]\\![close,dialog,x]\r\n\r\n";
        }
    };
    var repeat: Repeat = .{};
    session.client.context = &repeat;
    session.client.call = Repeat.call;
    var queue: @import("system_dialog.zig").Queue = .{};
    defer queue.deinit();
    _ = try session.fire(a, .{ .id = "OnBoot" }, .replace, max_depth - 2);
    for (0..3) |_| {
        try session.advance(session.stage.player.due);
        var lines = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
        while (lines.next()) |line| {
            const msg = try relay.decode(relay.Notice, a, line);
            try queue.submit(std.testing.allocator, @splat('a'), msg.dialog.?);
        }
        var item = queue.takeCancelled() orelse break;
        defer item.deinit();
        const reply = try relay.dialogResult(a, &item, .cancel, session.client.charset);
        _ = try session.handle(a, .{ .signal = &reply });
    }
    try std.testing.expectEqual(2, repeat.cancellations);
    try std.testing.expect(queue.take() == null);
}

test "system dialogs send CP932 paths losslessly or cancel without invoking the custom success event" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const Capture = struct {
        frames: std.ArrayList(Bytes) = .empty,

        fn call(ctx: *anyopaque, arena: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.frames.append(arena, try arena.dupe(u8, frame));
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var capture: Capture = .{};
    session.client = .{ .charset = "CP932", .context = &capture, .call = Capture.call };
    var queue: @import("system_dialog.zig").Queue = .{};
    defer queue.deinit();
    const base = if (@import("builtin").os.tag == .windows) "C:\\tmp\\" else "/tmp/";
    for ([_]Bytes{ base ++ "表", base ++ "\u{1f600}" }) |path| {
        try session.stage.start("\\![open,dialog,save,--id=OnPicked,--ext=txt]", false, 0);
        try session.advance(0);
        const msg = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
        try queue.submit(std.testing.allocator, @splat('a'), msg.dialog.?);
        var item = queue.take().?;
        defer item.deinit();
        const reply = try relay.dialogResult(a, &item, .{ .path = path }, session.client.charset);
        _ = try session.handle(a, .{ .signal = &reply });
    }
    try std.testing.expectEqual(2, capture.frames.items.len);
    try std.testing.expect(std.mem.find(u8, capture.frames.items[0], "ID: OnPicked\r\nReference0: save\r\nReference1: OnPicked\r\nReference2: " ++ base ++ "\x95\x5c.txt\r\n") != null);
    try std.testing.expect(std.mem.find(u8, capture.frames.items[1], "ID: OnSystemDialogCancel\r\nReference0: save\r\nReference1: OnPicked\r\n\r\n") != null);
}

const AppearancePeer = struct {
    const Turn = struct {
        id: Bytes,
        refs: []const Bytes = &.{},
        notify: bool = false,
        reply: Bytes = "",
    };
    turns: []const Turn,
    legacy: bool = false,

    fn attach(self: *@This(), session: *Session) void {
        session.client.context = self;
        session.client.call = exchange;
    }

    fn exchange(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const msg = try @import("protocol.zig").parse(a, frame);
        const id = msg.get(if (self.legacy) "Event" else "ID") orelse return error.MissingEvent;
        const empty = if (self.legacy) "SHIORI/2.6 204 No Content\r\n\r\n" else "SHIORI/3.0 204 No Content\r\n\r\n";
        if (is(id, "OnTranslate")) return empty;
        if (self.turns.len == 0) return error.UnexpectedShioriRequest;
        const turn = self.turns[0];
        try std.testing.expectEqualStrings(turn.id, id);
        try std.testing.expectEqualStrings(if (self.legacy) "GET Sentence" else if (turn.notify) "NOTIFY" else "GET", msg.method.?);
        for (turn.refs, 0..) |value, i| {
            try std.testing.expectEqualStrings(value, msg.get(try a.print("Reference{d}", .{i})) orelse return error.MissingReference);
        }
        try std.testing.expect(msg.get(try a.print("Reference{d}", .{turn.refs.len})) == null);
        self.turns = self.turns[1..];
        return if (turn.reply.len == 0) empty else a.print("SHIORI/3.0 200 OK\r\nValue: {s}\r\n\r\n", .{turn.reply});
    }
};

test "appearance scaling composes script axes with settings, animates per scope and persists only manual choices" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    const stage = &s.stage;
    var peer = AppearancePeer{ .turns = &.{
        .{ .id = "OnShellScaling", .refs = &.{ "125", "100", "125", "100" } },
        .{ .id = "OnBalloonScaling", .refs = &.{ "80", "100", "80", "100" } },
        .{ .id = "OnShellScaling", .refs = &.{ "-62.5", "125", "250", "125" } },
        .{ .id = "OnShellScaling", .refs = &.{ "62.5", "125", "62.5", "125" } },
        .{ .id = "OnShellScaling", .refs = &.{ "-75", "-62.5", "300", "250" } },
        .{ .id = "OnBalloonScaling", .refs = &.{ "90", "80", "90", "80" } },
    } };
    peer.attach(s);
    try s.userControl(a, .{ .kind = .shell_scale, .number = 125 });
    try s.userControl(a, .{ .kind = .shell_scale, .number = 125 });
    try s.userControl(a, .{ .kind = .balloon_scale, .number = 80 });
    try stage.start("\\![set,scaling,-50,200]\\![set,scaling,-50,200]\\p[42]\\![set,scaling,50,50,100]", false, 0);
    try s.advance(0);
    try s.advance(50);
    try stage.publish(&s.properties, null, 0, &.{});
    var mid = f.bridge.take() orelse return error.MissingFrame;
    defer mid.memory.deinit();
    try std.testing.expectEqual(125, mid.scene.shell_scale);
    try std.testing.expectEqual(80, mid.scene.balloon_scale);
    try std.testing.expectEqual(42, mid.scene.actors[mid.scene.actors.len - 1].scope);
    try std.testing.expectEqual(7500, mid.scene.actors[mid.scene.actors.len - 1].scaling.x);
    try s.advance(100);
    try stage.start("\\![set,scaling,25]", true, 101);
    try s.advance(101);
    var settings = f.bridge.config.settings;
    settings.language = lang.currentCode();
    settings.shell_scale = 150;
    settings.balloon_scale = 90;
    try s.applySettings(a, .{ .settings = settings, .changed = .{ .shell_scale = true, .balloon_scale = true } });
    try stage.publish(&s.properties, null, 0, &.{});
    var end = f.bridge.take() orelse return error.MissingFrame;
    defer end.memory.deinit();
    try std.testing.expectEqual(150, end.scene.shell_scale);
    try std.testing.expectEqual(-5000, end.scene.actors[0].scaling.x);
    try std.testing.expectEqual(20000, end.scene.actors[0].scaling.y);
    try std.testing.expectEqual(5000, end.scene.actors[end.scene.actors.len - 1].scaling.y);
    var notices = std.mem.tokenizeScalar(u8, try f.bridge.poll(a), '\n');
    try std.testing.expectEqual(125, (try relay.decode(relay.Notice, a, notices.next().?)).personal.?.shell_scale);
    try std.testing.expectEqual(80, (try relay.decode(relay.Notice, a, notices.next().?)).personal.?.balloon_scale);
    try std.testing.expect(notices.next() == null);
    try std.testing.expectEqual(0, peer.turns.len);
}

test "appearance uniform scale survives talk replacement and waits only for explicit timed changes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    var peer = AppearancePeer{ .turns = &.{
        .{ .id = "OnShellScaling", .refs = &.{ "50", "100", "50", "100" } },
        .{ .id = "OnShellScaling", .refs = &.{ "100", "50", "200", "50" } },
    } };
    peer.attach(s);
    try s.stage.start("\\![set,scaling,50]\\![set,scaling,100,bad]", false, 0);
    try s.advance(0);
    try s.stage.start("\\![set,scaling,100,200,--time=100,--wait]ready", false, 100);
    try s.advance(100);
    try s.advance(150);
    const mid = (try s.stage.player.actors(a))[0];
    try std.testing.expectEqualStrings("", mid.text);
    try std.testing.expectEqual(7500, mid.scaling.x);
    try std.testing.expectEqual(12500, mid.scaling.y);
    try s.advance(200);
    const end = (try s.stage.player.actors(a))[0];
    try std.testing.expectEqualStrings("ready", end.text);
    try std.testing.expectEqual(20000, end.scaling.y);
    try std.testing.expectEqual(0, peer.turns.len);
}

test "appearance menu reset delegates once while script reset is direct and silence falls back" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    var peer = AppearancePeer{ .turns = &.{
        .{ .id = "OnResetWindowPos", .reply = "\\![execute,resetwindowpos]" },
        .{ .id = "OnResetWindowPos" },
    } };
    peer.attach(s);
    try s.userControl(a, .{ .kind = .reset });
    try std.testing.expect(!s.stage.reset);
    try s.advance(s.stage.player.due);
    try std.testing.expect(s.stage.reset and !s.stage.reset_balloons);
    try std.testing.expectEqualStrings("", try f.bridge.poll(a));
    s.stage.reset = false;
    try s.userControl(a, .{ .kind = .reset });
    try std.testing.expect(s.stage.reset and !s.stage.reset_balloons);
    try std.testing.expectEqual(0, peer.turns.len);
}

test "appearance menu Balloon reset forgets all actor offsets on restart but preserves Shell anchors" {
    const personal = @import("settings/personal.zig");
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const root = f.ghost.root;
    const saved = [_]personal.Position{
        .{ .scope = 0, .anchor = .{ .x = -200, .y = 50 }, .drag = .{ .x = 9 } },
        .{ .scope = 1, .anchor = .{ .x = 85, .y = 72 } },
        .{ .scope = 42, .drag = .{ .y = -17 } },
    };
    for (saved) |position| try personal.remember(testing.io, a, root, root, .{ .position = position }, .{});
    try personal.remember(testing.io, a, root, "other", .{ .position = saved[2] }, .{});

    const reset: t.Control = .{ .kind = .reset, .scope = 42, .value = "balloon" };
    _ = try f.session.control(a, reset);
    try testing.expectEqualSlices(personal.Position, &saved, (try saveDisplayEdits(a, &f, .{})).positions);

    try f.session.gesture(a, .{ .input = .{ .kind = .tick }, .control = reset });
    const restarted = try saveDisplayEdits(a, &f, .{});
    try testing.expectEqualSlices(personal.Position, &.{
        .{ .scope = 0, .anchor = .{ .x = -200, .y = 50 } },
        saved[1],
    }, restarted.positions);
    try testing.expectEqualSlices(personal.Position, saved[2..], (try personal.load(testing.io, a, root, "other", .{})).positions);
}

test "locale menu bounds malformed reply storage and preserves the next valid caption" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    var f: ExplorerTest = undefined;
    try f.init(pool.allocator(), tmp.dir);
    defer f.deinit();
    try f.session.publish(pool.allocator(), null, 0, &.{});
    f.session.client.call = struct {
        fn exchange(_: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            if (std.mem.find(u8, raw, "ID: closebutton.caption\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: Dismiss\r\n\r\n";
            const prefix = "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: ";
            const frame = try a.alloc(u8, 32 * 1024);
            @memcpy(frame[0..prefix.len], prefix);
            @memset(frame[prefix.len .. frame.len - 4], 0xff);
            @memcpy(frame[frame.len - 4 ..], "\r\n\r\n");
            return frame;
        }
    }.exchange;
    // The menu turn can fit two malformed frames but not the entire sequence.
    var memory: [96 * 1024]u8 = undefined;
    var turn = std.heap.FixedBufferAllocator.init(&memory);
    try f.session.openMenu(turn.allocator(), .{}, 0);
    var frame = f.bridge.take() orelse return error.MissingMenu;
    defer frame.memory.deinit();
    try std.testing.expectEqual(1, frame.resources.len);
    try std.testing.expectEqualStrings("Dismiss", frame.resources[0].value);
}

test "locale menu saved GBK name keeps Shift_JIS owner, catalog and boot slots on SHIORI 3 and 2.6" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.createDirPath(io, "shell/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/shiori.dll", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const personal = @import("settings/personal.zig");
    try personal.remember(io, a, root, root, .{ .encoding = .gbk }, .{});
    const saved = try personal.load(io, a, root, root, .{});
    const Recorder = struct {
        legacy: bool,
        owner: usize = 0,
        peers: usize = 0,
        installed: usize = 0,
        identity: usize = 0,
        resources: usize = 0,
        changed: usize = 0,
        boot: usize = 0,

        fn exchange(ctx: *anyopaque, arena: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(arena, raw);
            try std.testing.expectEqualStrings("Shift_JIS", msg.get("Charset").?);
            const id = msg.get("ID") orelse msg.get("Event") orelse msg.method.?;
            if (is(id, "ownerghostname") or is(id, "NOTIFY OwnerGhostName")) {
                self.owner += 1;
                try std.testing.expectEqualStrings("", msg.get(if (self.legacy) "Ghost" else "Reference0") orelse return error.MissingOwner);
            } else if (is(id, "otherghostname") or is(id, "NOTIFY OtherGhostName")) {
                self.peers += 1;
                try std.testing.expectEqualStrings("\x0112\x01-1", msg.get(if (self.legacy) "GhostEx" else "Reference0").?);
                try std.testing.expect(std.mem.find(u8, raw, "Next\x010\x0110\r\n") != null);
            } else if (is(id, "installedghostname")) {
                self.installed += 1;
                try std.testing.expectEqualStrings("", msg.get("Reference0").?);
                try std.testing.expectEqualStrings("Next", msg.get("Reference1").?);
            } else if (is(id, "OnNotifySelfInfo")) {
                self.identity += 1;
                try std.testing.expectEqualStrings("", msg.get("Reference0").?);
                try std.testing.expectEqualStrings("", msg.get("Reference1").?);
                try std.testing.expectEqualStrings("Partner", msg.get("Reference2").?);
                try std.testing.expectEqualStrings("", msg.get("Reference3").?);
                try std.testing.expectEqualStrings("/shell", msg.get("Reference4").?);
                try std.testing.expectEqualStrings("Cloud", msg.get("Reference5").?);
                try std.testing.expectEqualStrings("", msg.get("Reference6").?);
            } else if (is(id, "OnGhostChanged")) {
                self.changed += 1;
                try std.testing.expectEqualStrings("", msg.get("Reference0").?);
                try std.testing.expect(msg.get("Reference1") == null);
                try std.testing.expectEqualStrings("", msg.get("Reference2").?);
                try std.testing.expectEqualStrings("/peer", msg.get("Reference3").?);
                try std.testing.expectEqualStrings("", msg.get("Reference7").?);
            } else if (is(id, "OnBoot")) {
                self.boot += 1;
                try std.testing.expectEqualStrings("", msg.get("Reference0").?);
            } else if (is(id, "name")) self.resources += 1;
            return if (self.legacy) "SHIORI/2.6 204 No Content\r\n\r\n" else "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    inline for (.{ "3.0", "2.6" }) |version| {
        try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/descript.txt", .data = "name,\xba\xba\nshiori.encoding,Shift_JIS\nkero.name,Partner\nshiori.version," ++ version ++ "\n" });
        const ghost = @import("ghost.zig");
        try std.testing.expectEqualStrings("ｺｺ", (try ghost.load(io, a, root)).name);
        const g = try ghost.loadConfigured(io, a, root, saved.encoding);
        try std.testing.expectEqualStrings("汉", g.name);
        var capture = Recorder{ .legacy = g.legacy != null };
        const s = &f.session;
        s.client = .{ .charset = g.charset, .legacy = g.legacy, .startup_default = g.startup_default, .context = &capture, .call = Recorder.exchange };
        var info = s.stage.info;
        info.name = g.name;
        info.sakura = g.sakura;
        info.kero = g.kero;
        info.charset = g.charset;
        info.legacy = g.legacy != null;
        info.shell = .{ .name = "汉", .path = "/shell" };
        info.balloon = .{ .name = "Cloud", .path = "/汉" };
        info.others = &.{ "汉\x0112\x01-1", "Next\x010\x0110" };
        info.installed = &.{ .{ .name = "汉", .sakura = "汉", .path = "/peer" }, .{ .name = "Next", .path = "/next" } };
        info.origin = .{ .kind = .change, .sakura = "汉", .script = "汉", .name = "汉", .path = "/peer" };
        _ = try lifecycle.initialize(a, s.dispatcher(), info);
        try lifecycle.boot(a, s.dispatcher(), info);
        try std.testing.expectEqual(1, capture.owner);
        try std.testing.expectEqual(1, capture.peers);
        try std.testing.expectEqual(@intFromBool(!info.legacy), capture.installed);
        try std.testing.expectEqual(@intFromBool(!info.legacy), capture.identity);
        try std.testing.expectEqual(@intFromBool(!info.legacy), capture.resources);
        try std.testing.expectEqual(1, capture.changed);
        try std.testing.expectEqual(1, capture.boot);
    }
}

test "locale menu startup recovers unrepresentable names without resending or changing explicit wire charsets" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.createDirPath(io, "shell/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/shiori.dll", .data = "" });
    const file = "ghost/master/descript.txt";
    const descriptor = "charset,UTF-8\nname,\u{10000}\n";
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = descriptor });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const g = try @import("ghost.zig").loadConfigured(io, a, root, "Shift_JIS");
    const Recorder = struct {
        owner: usize = 0,
        fn exchange(ctx: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, raw, "ID: ownerghostname\r\n") != null) {
                self.owner += 1;
                try std.testing.expect(std.mem.find(u8, raw, "Charset: Shift_JIS\r\n") != null);
                try std.testing.expect(std.mem.find(u8, raw, "Reference0: \r\n") != null);
            }
            if (std.mem.find(u8, raw, "ID: name\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \u{10000}\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var recorder: Recorder = .{};
    const s = &f.session;
    s.client = .{ .charset = g.charset, .startup_default = g.startup_default, .context = &recorder, .call = Recorder.exchange };
    var identity = s.stage.info;
    identity.name = g.name;
    identity.sakura = g.sakura;
    identity.charset = g.charset;
    identity.others = &.{"\u{10000}\x010\x0110"};
    _ = try lifecycle.initialize(a, s.dispatcher(), identity);
    try lifecycle.boot(a, s.dispatcher(), identity);
    try std.testing.expectEqual(1, recorder.owner);
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = descriptor ++ "shiori.encoding,Shift_JIS\n" });
    const explicit = try @import("ghost.zig").loadConfigured(io, a, root, "GBK");
    s.client.charset = explicit.charset;
    s.client.startup_default = explicit.startup_default;
    try std.testing.expectError(error.UnrepresentableCharacter, s.client.request(a, .{ .id = "ownerghostname", .notify = true, .refs = &.{explicit.name} }));
    try std.testing.expectEqual(1, recorder.owner);
}

test "locale menu skips undecodable SHIORI resources and keeps later captions usable" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    f.session.client.call = struct {
        fn exchange(_: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            if (std.mem.find(u8, raw, "ID: configurationbutton.caption\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: \xff\r\n\r\n";
            if (std.mem.find(u8, raw, "ID: charsetbutton.caption\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nCharset: GBK\r\nValue: \xd6\xd0\xce\xc4\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    }.exchange;
    try f.session.openMenu(a, .{}, 0);
    var frame = f.bridge.take() orelse return error.MissingMenu;
    defer frame.memory.deinit();
    try std.testing.expectEqual(1, frame.resources.len);
    try std.testing.expectEqualStrings("charsetbutton.caption", frame.resources[0].id);
    try std.testing.expectEqualStrings("中文", frame.resources[0].value);
}

test "locale menu selections are native only and publish the selected profile on reopening" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    const old = lang.currentCode();
    defer lang.apply(old);
    try s.publish(a, null, 0, &.{});
    const command = t.Control{ .kind = .language, .value = "ja" };
    try std.testing.expectError(error.NativeMenuOnly, s.control(a, command));
    try s.userControl(a, command);
    const request = try relay.decode(relay.Notice, a, try f.bridge.poll(a));
    try std.testing.expectEqual(.language, request.kind);
    try std.testing.expectEqualStrings("ja", request.target);
    try std.testing.expectEqual(old, lang.currentCode());
    var peer = AppearancePeer{ .turns = &.{
        .{ .id = "OnLanguageChange", .refs = &.{ "日本語", "ja", "", "" }, .reply = "live" },
    } };
    peer.attach(s);
    const update = relay.SettingsUpdate{ .settings = .{ .language = lang.Code.parse("ja").?, .ghost_menu = false } };
    try s.applySettings(a, update);
    try s.applySettings(a, update);
    try std.testing.expectEqual(0, peer.turns.len);
    const encoding = t.Control{ .kind = .charset, .value = "GBK" };
    try std.testing.expectError(error.NativeMenuOnly, s.control(a, encoding));
    try s.userControl(a, encoding);
    const pref = try relay.decode(relay.Notice, a, try f.bridge.poll(a));
    try std.testing.expectEqual(.gbk, pref.personal.?.encoding);
    try s.openMenu(a, .{}, 0);
    var frame = f.bridge.take() orelse return error.MissingMenu;
    defer frame.memory.deinit();
    try std.testing.expectEqualStrings("ja", frame.popup.?.language.slice());
    try std.testing.expectEqual(.gbk, frame.popup.?.encoding.?);
}

test "appearance language announcement cannot speak at startup but a live change can" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    const code = lang.currentCode();
    const fields = &[_]Bytes{ lang.text(.name), code.slice(), lang.currentDirectory(), "" };
    var peer = AppearancePeer{ .turns = &.{
        .{ .id = "OnLanguageChange", .notify = true, .refs = fields, .reply = "ignored" },
        .{ .id = "OnLanguageChange", .refs = fields, .reply = "changed" },
    } };
    peer.attach(s);
    try s.languageChanged(a, true);
    try std.testing.expect(!s.stage.player.busy);
    try s.languageChanged(a, false);
    try s.advance(s.stage.player.due);
    try std.testing.expectEqualStrings("changed", (try s.stage.player.actors(a))[0].text);
    try std.testing.expectEqual(0, peer.turns.len);
}

test "Shell render switches keep animated poses and later wardrobe changes across rejected numeric and property surfaces" {
    const testing = std.testing;
    const io = testing.io;
    const sm = @import("surface/model.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const red: sm.Pixel = .{ .r = 255, .g = 0, .b = 0, .a = 255 };
    const blue: sm.Pixel = .{ .r = 0, .g = 0, .b = 255, .a = 255 };
    for ([_]u32{ 0, 7, 8 }) |id| {
        const bitmap = try sm.Bitmap.init(a, if (id == 0) 4 else 1, 1);
        @memset(bitmap.pixels, if (id == 0) blue else red);
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("surface{d}.png", .{id}), .data = try @import("surface/image.zig").encode(a, bitmap) });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\animation2.interval,runonce
        \\animation2.pattern0,overlay,7,0,0,0
        \\animation2.pattern1,overlay,7,20,1,0
        \\animation4.interval,bind
        \\animation4.pattern0,overlay,8,0,3,0
        \\}
    });
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    f.ghost.alpha = "full";
    const s = &f.session;
    const stage = &s.stage;
    try stage.activate(a, 0);
    _ = try stage.setRenderPolicy(.{ .defined_only = true });
    var renderer: @import("scene.zig").Renderer = .{};
    defer renderer.deinit(testing.allocator);
    try stage.publish(&s.properties, null, 0, &.{});
    var first = f.bridge.take().?;
    defer first.memory.deinit();
    const before = try renderer.draw(io, testing.allocator, a, first.scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ red, blue, blue, blue }, before.frames[0].bitmap.?.pixels);

    try stage.start("\\s[7]\\![set,property,currentghost.scope(0).surface.num,8]\\_w[100]", false, 1);
    try s.advance(1);
    try testing.expectEqual(0, stage.player.surface(0).?);
    try testing.expectEqualStrings("", try f.bridge.poll(a));
    try testing.expect(stage.outfit.motion.running(0, "2"));
    try s.advance(20);
    try s.userControl(a, t.Control.dress(stage.info.shell.path, stage.shell_revision, 0, 4, false));
    try stage.publish(&s.properties, null, 0, &.{});
    var second = f.bridge.take().?;
    defer second.memory.deinit();
    const after = try renderer.draw(io, testing.allocator, a, second.scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ blue, red, blue, red }, after.frames[0].bitmap.?.pixels);

    try stage.start("\\s[-1]", false, 21);
    try s.advance(21);
    try testing.expectEqual(-1, stage.player.surface(0).?);
    _ = try stage.setRenderPolicy(.{});
    try stage.start("\\s[7]", false, 22);
    try s.advance(22);
    try testing.expectEqual(7, stage.player.surface(0).?);
}

test "Shell render switches exclude raw alias targets without forgetting their measured size on restore" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const pixels = try @import("surface/model.zig").Bitmap.init(a, 7, 3);
    @memset(pixels.pixels, .{ .r = 0, .g = 0, .b = 255, .a = 255 });
    try tmp.dir.writeFile(io, .{ .sub_path = "surface7.png", .data = try @import("surface/image.zig").encode(a, pixels) });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data = "sakura.surface.alias\n{\nPart,[7]\n}\n" });
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    const stage = &s.stage;
    stage.applySettings(&.{ .settings = .{ .developer = true } });
    const toggle = t.Control{ .kind = .defined_only, .value = stage.info.shell.path };
    const part = t.Control{ .kind = .surface, .value = "Part" };
    try std.testing.expectEqual(7, (try stage.dimensions(0, 7)).x);
    try s.userControl(a, toggle);
    try std.testing.expectEqual(0, (try stage.dimensions(0, 7)).x);
    try std.testing.expect(!try s.control(a, part));
    try std.testing.expectEqual(0, stage.player.surface(0).?);
    try s.userControl(a, toggle);
    try std.testing.expect(try s.control(a, part));
    try std.testing.expectEqual(7, stage.player.surface(0).?);
    try std.testing.expectEqual(7, (try stage.dimensions(0, 7)).x);
}

test "Shell render switches persist per Ghost and Shell without canceling script movement" {
    const io = std.testing.io;
    const personal = @import("settings/personal.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "night");
    const night: t.Pack = .{ .path = try tmp.dir.realPathFileAlloc(io, "night", a), .name = "Night" };
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    const stage = &s.stage;
    const day = stage.info.shell;
    const poses = t.Control{ .kind = .defined_only, .value = day.path };
    const movement = t.Control{ .kind = .ignore_seriko_move, .value = day.path };
    try s.userControl(a, poses);
    try std.testing.expectEqualStrings("", try f.bridge.poll(a));
    stage.applySettings(&.{ .settings = .{ .developer = true } });
    try stage.start("\\![moveasync,--X=33]", false, 0);
    try s.advance(0);
    try s.userControl(a, poses);
    try s.userControl(a, movement);
    var changes = std.mem.tokenizeScalar(u8, try f.bridge.poll(a), '\n');
    for (0..2) |_| {
        const notice = try relay.decode(relay.Notice, a, changes.next() orelse return error.MissingChoice);
        try personal.remember(io, a, day.path, day.path, notice.personal.?, .{});
    }
    try stage.publish(&s.properties, .{}, 0, &.{});
    var live = f.bridge.take().?;
    defer live.memory.deinit();
    try std.testing.expect(live.scene.render_policy.defined_only and live.scene.render_policy.ignore_seriko_move);
    try std.testing.expectEqual(1, live.scene.moves.len);

    try stage.changeShell(a, night, 1);
    try s.userControl(a, movement);
    try std.testing.expect(!stage.outfit.render_policy.defined_only and !stage.outfit.render_policy.ignore_seriko_move);
    try s.userControl(a, .{ .kind = .ignore_seriko_move, .value = night.path });
    try stage.changeShell(a, day, 2);
    try std.testing.expect(stage.outfit.render_policy.defined_only and stage.outfit.render_policy.ignore_seriko_move);
    try s.userControl(a, movement);
    try std.testing.expect(!stage.outfit.render_policy.ignore_seriko_move);
    try stage.changeShell(a, night, 3);
    try std.testing.expect(!stage.outfit.render_policy.defined_only and stage.outfit.render_policy.ignore_seriko_move);

    f.bridge.config.personal = try personal.load(io, a, day.path, day.path, .{});
    var restarted = try Stage.init(&f.bridge, &f.ghost);
    defer restarted.deinit();
    try std.testing.expect(restarted.outfit.render_policy.defined_only and restarted.outfit.render_policy.ignore_seriko_move);
    try restarted.changeShell(a, night, 0);
    try std.testing.expect(!restarted.outfit.render_policy.defined_only and !restarted.outfit.render_policy.ignore_seriko_move);
    f.bridge.config.personal = try personal.load(io, a, day.path, "other", .{});
    var other = try Stage.init(&f.bridge, &f.ghost);
    defer other.deinit();
    try std.testing.expect(!other.outfit.render_policy.defined_only and !other.outfit.render_policy.ignore_seriko_move);
}

test "appearance user shell switch waits for the old shell to finish speaking before persisting" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    try tmp.dir.createDirPath(std.testing.io, "shell/night");
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "shell/night/descript.txt", .data = "name,Night\n" });
    const night = try tmp.dir.realPathFileAlloc(std.testing.io, "shell/night", a);
    var peer = AppearancePeer{ .turns = &.{
        .{ .id = "OnShellChanging", .refs = &.{ "Night", "Day", night }, .reply = "wait\\_w[500]\\xBefore\\xAfter" },
        .{ .id = "OnNotifySelfInfo", .notify = true, .refs = &.{ "Test", "A", "", "Night", night, "", "" } },
        .{ .id = "OnNotifyShellInfo", .notify = true, .refs = &.{ "Night", night, "" } },
        .{ .id = "OnShellChanged", .refs = &.{ "Night", "Test", night } },
    } };
    peer.attach(s);
    _ = try f.run(a, .{ .kind = .shell, .path = night });
    const now = s.stage.player.due;
    try s.advance(now);
    try std.testing.expectEqualStrings("Day", s.stage.info.shell.name);
    try std.testing.expectEqualStrings("", try f.bridge.poll(a));
    try s.advance(now + 500);
    const enter: relay.Gesture = .{ .input = .{ .kind = .key, .vk = 13 }, .generation = s.stage.generation };
    try s.gesture(a, enter);
    try s.advance(s.stage.player.due);
    try s.gesture(a, enter); // Stale key from the first page.
    try std.testing.expect(s.stage.player.waiting);
    try std.testing.expectEqualStrings("Before", (try s.stage.player.actors(a))[0].text);
    try std.testing.expectEqualStrings("Day", s.stage.info.shell.name);
    try std.testing.expectEqualStrings("", try f.bridge.poll(a));
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon }, .generation = s.stage.generation });
    try s.advance(s.stage.player.due);
    try std.testing.expectEqualStrings(night, s.stage.info.shell.path);
    try std.testing.expectEqualStrings(night, (try explorerEdit(a, &f.bridge)).shell);
    try std.testing.expectEqual(0, peer.turns.len);
}

test "appearance Shift_JIS Shell switches keep each representable OnShellChanging field" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    s.client.charset = "Shift_JIS";
    s.client.legacy = "2.6";
    s.stage.info.charset = s.client.charset;
    s.stage.info.legacy = true;
    try tmp.dir.createDirPath(io, "shell/night");
    try tmp.dir.createDirPath(io, "shell/한");
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/night/descript.txt", .data = "name,Night\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/한/descript.txt", .data = "charset,UTF-8\nname,한\n" });
    const night = try tmp.dir.realPathFileAlloc(io, "shell/night", a);
    const other = try tmp.dir.realPathFileAlloc(io, "shell/한", a);
    var peer = AppearancePeer{ .legacy = true, .turns = &.{
        .{ .id = "OnShellChanging", .refs = &.{ "", "Day", "" } },
        .{ .id = "OnShellChanged", .refs = &.{ "", "Test", "" } },
        .{ .id = "OnShellChanging", .refs = &.{ "Night", "", night } },
        .{ .id = "OnShellChanged", .refs = &.{ "Night", "Test", night } },
    } };
    peer.attach(s);
    for ([_]Bytes{ other, night }) |path| {
        _ = try f.run(a, .{ .kind = .shell, .path = path });
        try std.testing.expectEqualStrings(path, s.stage.info.shell.path);
        try std.testing.expectEqualStrings(path, (try explorerEdit(a, &f.bridge)).shell);
    }
    try std.testing.expectEqual(0, peer.turns.len);
}

test "appearance checked menu choices save transient shell and balloon without reloading or notifying again" {
    const personal = @import("settings/personal.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    const base = f.bridge.config.base;
    try personal.remember(io, a, base, f.ghost.root, .{ .shell = f.ghost.shell }, .{});
    try tmp.dir.createDirPath(io, "shell/night");
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/night/descript.txt", .data = "name,Night\n" });
    try tmp.dir.createDirPath(io, "balloon/cloud");
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/cloud/descript.txt", .data = "name,Cloud\n" });
    const night = try tmp.dir.realPathFileAlloc(io, "shell/night", a);
    const cloud = try tmp.dir.realPathFileAlloc(io, "balloon/cloud", a);
    try s.stage.refresh(null, .{ .items = &.{} });
    try s.stage.start("\\![change,shell,Night]\\![change,balloon,Cloud]", false, 0);
    try s.advance(0);
    var changed = std.mem.tokenizeScalar(u8, try f.bridge.poll(a), '\n');
    try std.testing.expectEqual(.explorer_changed, (try relay.decode(relay.Notice, a, changed.next().?)).kind);
    const usage = (try relay.decode(relay.Notice, a, changed.next() orelse return error.MissingUsage)).used.?;
    try std.testing.expectEqualStrings(cloud, usage.entry.pack.path);
    try std.testing.expect(usage.at_ns <= history.moment(io));
    try std.testing.expect(changed.next() == null);
    const revision = s.stage.shell_revision;
    var peer = AppearancePeer{ .turns = &.{} };
    peer.attach(s);
    try s.gesture(a, .{ .input = .{ .kind = .tick }, .control = .{ .kind = .shell, .value = night } });
    try s.gesture(a, .{ .input = .{ .kind = .tick }, .control = .{ .kind = .balloon, .value = cloud } });
    try std.testing.expectEqual(revision, s.stage.shell_revision);
    var messages = std.mem.tokenizeScalar(u8, try f.bridge.poll(a), '\n');
    while (messages.next()) |line| {
        const msg = try relay.decode(relay.Notice, a, line);
        try std.testing.expectEqual(.personal, msg.kind);
        try personal.remember(io, a, base, f.ghost.root, msg.personal.?, msg.display_revision.?);
    }
    const saved = try personal.load(io, a, base, f.ghost.root, .{});
    try std.testing.expectEqualStrings(night, saved.shell);
    try std.testing.expectEqualStrings(cloud, saved.balloon);
}

test "appearance bind reports actual changed parts in order before the complete outfit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    s.stage.outfit.wardrobe = try @import("wardrobe.zig").Wardrobe.init(a,
        \\sakura.bindgroup2.name,Hat,Blue,blue.png
        \\sakura.bindgroup1.name,Hat,Red
    );
    var peer = AppearancePeer{ .turns = &.{
        .{ .id = "OnDressupChanged", .refs = &.{ "0", "Red", "1", "Hat", "script" } },
        .{ .id = "OnNotifyDressupInfo", .refs = &.{ "0\x01Hat\x01Blue\x01\x010\x01blue.png", "0\x01Hat\x01Red\x01\x011\x01" } },
        .{ .id = "OnDressupChanged", .notify = true, .refs = &.{ "0", "Red", "0", "Hat", "user" } },
        .{ .id = "OnDressupChanged", .refs = &.{ "0", "Blue", "1", "Hat", "user" } },
        .{ .id = "OnNotifyDressupInfo", .refs = &.{ "0\x01Hat\x01Blue\x01\x011\x01blue.png", "0\x01Hat\x01Red\x01\x010\x01" } },
    } };
    peer.attach(s);
    try s.stage.start("\\![bind,Hat,Red,1]\\![bind,Hat,Red,1]", false, 0);
    try s.advance(0);
    try s.userControl(a, t.Control.dress(s.stage.info.shell.path, s.stage.shell_revision, 0, 2, false));
    try std.testing.expectEqual(0, peer.turns.len);
}

test "appearance shell change honors options, cancellation and installed-only selectors" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    try tmp.dir.createDirPath(io, "shell/night");
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/night/descript.txt", .data = "name,Night\n" });
    try tmp.dir.createDirPath(io, "balloon/cloud");
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/cloud/descript.txt", .data = "name,Cloud\n" });
    const night = try tmp.dir.realPathFileAlloc(io, "shell/night", a);
    const cloud = try tmp.dir.realPathFileAlloc(io, "balloon/cloud", a);
    try s.notice(a, .{ .kind = .refresh, .result = .{ .items = &.{
        .{ .kind = .shell, .name = "Night", .path = night, .replaced = false },
        .{ .kind = .balloon, .name = "Cloud", .path = cloud, .replaced = false },
    } } });
    var peer = AppearancePeer{ .turns = &.{
        .{ .id = "OnShellChanging", .refs = &.{ "Night", "Day", night }, .reply = "wait\\_w[500]" },
        .{ .id = "OnBalloonBreak", .refs = &.{ "wait\\_w[500]", "0", "0" } },
        .{ .id = "OnNotifySelfInfo", .notify = true, .refs = &.{ "Test", "A", "", "Night", night, "", "" } },
        .{ .id = "OnNotifyShellInfo", .notify = true, .refs = &.{ "Night", night, "" } },
        .{ .id = "OnShellChanged", .refs = &.{ "Night", "Test", night } },
        .{ .id = "OnNotifySelfInfo", .notify = true, .refs = &.{ "Test", "A", "", "Night", night, "Cloud", cloud } },
        .{ .id = "OnNotifyBalloonInfo", .notify = true, .refs = &.{ "Cloud", cloud, "" } },
        .{ .id = "OnBalloonChange", .refs = &.{ "Cloud", cloud } },
    } };
    peer.attach(s);
    try s.stage.start("\\![change,shell,random,--option=raise-event]", false, 0);
    try s.advance(0);
    try std.testing.expectEqualStrings("Day", s.stage.info.shell.name);
    try s.gesture(a, .{ .input = .{ .kind = .up, .button = 1 }, .hit = .{ .part = .balloon }, .generation = s.stage.generation });
    try s.stage.start("\\![change,shell,missing]\\![change,shell,lastinstalled]\\![change,shell,Night]\\![change,balloon,lastinstalled]\\![change,balloon,Cloud]", false, 1);
    try s.advance(1);
    try std.testing.expectEqualStrings(night, s.stage.info.shell.path);
    try std.testing.expectEqualStrings(cloud, s.stage.info.balloon.path);
    try std.testing.expectEqual(0, peer.turns.len);
}

const MenuDesktop = @import("desktop.zig").Desktop;
const menu_tick = t.Input{ .kind = .tick, .area = .{ .w = 800, .h = 600 } };

fn menuRow(stage: *Stage, ui: *MenuDesktop, caption: Bytes) !menu.Row {
    try stage.publish(&.{}, .{}, 0, &.{
        .{ .id = "hidebutton.caption", .value = "Fold" },
        .{ .id = "switchquietbutton.caption", .value = "Silent" },
    });
    const popup = (try MenuDesktop.update(ui, menu_tick)).popup orelse return error.MissingPopup;
    var rows: menu.Rows = undefined;
    for (popup.root(&rows).rows) |row| {
        if (is(row.label, caption)) return row;
        if (row.submenu) |sub| for (sub.rows) |child| {
            if (is(child.label, caption)) return child;
        };
    }
    return error.MissingMenuAction;
}

test "menu minimize requires a restore route and reports user through native restore" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    var ui = MenuDesktop.init(&fixture.bridge, session.stage.info.shell);
    defer ui.deinit();
    var events_seen: SoundRequests = .{};
    defer events_seen.deinit();
    session.client = .{ .context = &events_seen, .call = SoundRequests.exchange, .charset = "UTF-8" };
    try std.testing.expect(!(try menuRow(&session.stage, &ui, "Fold")).enabled);
    fixture.bridge.tray_available.store(true, .release);
    const tray_row = try menuRow(&session.stage, &ui, "Fold");
    try std.testing.expect(tray_row.enabled);
    fixture.bridge.tray_available.store(false, .release);
    try session.gesture(a, .{ .input = .{ .kind = .tick }, .control = tray_row.action });
    try std.testing.expect(!session.stage.minimize);
    session.stage.applySettings(&.{ .settings = .{ .show_taskbar = true } });
    const row = try menuRow(&session.stage, &ui, "Fold");
    try std.testing.expect(row.enabled);
    const gesture = relay.Gesture{ .input = .{ .kind = .tick }, .control = row.action };
    // The user can revoke taskbar access while a native menu is open.
    session.stage.applySettings(&.{ .settings = .{} });
    try session.gesture(a, gesture);
    try std.testing.expect(!session.stage.minimize);
    session.stage.applySettings(&.{ .settings = .{ .show_taskbar = true } });
    try session.gesture(a, gesture);
    try session.stage.publish(&session.properties, null, 0, &.{});
    try std.testing.expect((try MenuDesktop.update(&ui, menu_tick)).minimize);
    try std.testing.expect(!session.minimized);
    _ = try MenuDesktop.update(&ui, .{ .kind = .minimize });
    try drainGestures(a, session);
    try std.testing.expect(session.minimized);
    // Hand off to the tray without forcing a restore. Losing the panel
    // must still recover the group, even if no new frame is published.
    fixture.bridge.tray_available.store(true, .release);
    session.stage.applySettings(&.{ .settings = .{} });
    try session.stage.publish(&session.properties, null, 0, &.{});
    const hidden = try MenuDesktop.update(&ui, menu_tick);
    try std.testing.expect(!hidden.activate and !hidden.restore_minimized and !hidden.show_taskbar.?);
    fixture.bridge.tray_available.store(false, .release);
    const revoked = try MenuDesktop.update(&ui, menu_tick);
    try std.testing.expect(revoked.restore_minimized and !revoked.activate);
    try std.testing.expect(!(try MenuDesktop.update(&ui, menu_tick)).restore_minimized);
    _ = try MenuDesktop.update(&ui, .{ .kind = .restore });
    try drainGestures(a, session);
    try std.testing.expect(!session.minimized);
    try std.testing.expectEqual(2, events_seen.frames.items.len);
    for (events_seen.frames.items, [_]Bytes{ "OnWindowStateMinimize", "OnWindowStateRestore" }) |frame, id| {
        const event = try @import("protocol.zig").parse(a, frame);
        try std.testing.expectEqualStrings(id, event.get("ID").?);
        try std.testing.expectEqualStrings("user", event.get("Reference0").?);
    }
}

test "partner menu minimize accepts programmatic activation and the restore script can swap visible Shells" {
    const Restore = struct {
        fn exchange(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            if (std.mem.find(u8, frame, "ID: kero.popupmenu.type\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: 0\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: hidebutton.caption\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: Fold partner\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnWindowStateRestore\r\n") != null) {
                try std.testing.expect(std.mem.find(u8, frame, "Reference0: user\r\n") != null);
                return "SHIORI/3.0 200 OK\r\nValue: \\0\\s[0]\\1\\s[-1]\r\n\r\n";
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    session.client.call = Restore.exchange;
    var ui = MenuDesktop.init(&fixture.bridge, session.stage.info.shell);
    defer ui.deinit();
    const stage = &session.stage;
    stage.applySettings(&.{ .settings = .{ .show_taskbar = true } });
    try stage.start("\\0\\s[-1]\\1\\s[0]", false, 0);
    try session.advance(0);
    try session.openMenu(a, .{}, 1);
    const popup = (try MenuDesktop.update(&ui, menu_tick)).popup.?;
    var rows: menu.Rows = undefined;
    const minimize = for (popup.root(&rows).rows) |row| {
        if (row.enabled and row.action.kind == .window_state) {
            try std.testing.expectEqualStrings("Fold partner", row.label);
            break row.action;
        }
    } else return error.MissingMinimize;
    try std.testing.expectEqual(1, minimize.scope);
    try session.gesture(a, .{ .input = .{ .kind = .tick }, .control = minimize });
    try stage.publish(&session.properties, null, 0, &.{});
    try std.testing.expect((try MenuDesktop.update(&ui, menu_tick)).minimize);
    _ = try MenuDesktop.update(&ui, .{ .kind = .minimize });
    try drainGestures(a, session);
    _ = try session.handle(a, .{ .signal = &.{ .kind = .activate } });
    const activation = try MenuDesktop.update(&ui, menu_tick);
    try std.testing.expect(activation.activate and session.minimized);
    try std.testing.expect(stage.player.surface(0) == -1 and stage.player.surface(1) == 0);
    _ = try MenuDesktop.update(&ui, .{ .kind = .restore });
    try drainGestures(a, session);
    try session.advance(relay.time(session.io));
    try std.testing.expect(!session.minimized);
    try std.testing.expect(stage.player.surface(0) == 0 and stage.player.surface(1) == -1);
}

test "desktop lifecycle keeps script native and forced minimize acknowledgements independent" {
    const Recorder = struct {
        trace: std.ArrayList(u8) = .empty,
        fn exchange(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const request = try @import("protocol.zig").parse(a, raw);
            const id = request.get("ID") orelse return error.MissingEvent;
            try self.trace.print(std.testing.allocator, "{s}:{s}\n", .{ id, request.get("Reference0") orelse "" });
            return "SHIORI/3.0 200 OK\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    defer recorder.trace.deinit(std.testing.allocator);
    const session = &fixture.session;
    session.client = .{ .context = &recorder, .call = Recorder.exchange, .charset = "UTF-8" };
    const bridge = &fixture.bridge;
    bridge.jobs = .initBuffer(&.{});
    var os_history: @import("platform/os_events.zig").History = .{};
    for ([_]bool{ false, true }) |restore_during_fullscreen| {
        try session.stage.start("\\![set,windowstate,minimize]", false, 0);
        try session.advance(0);
        try session.stage.publish(&session.properties, null, 0, &.{});
        var frame = bridge.take() orelse return error.MissingFrame;
        defer frame.memory.deinit();
        try std.testing.expect(frame.minimize);
        const hide = os_history.observe(.{ .fullscreen = true }, false).?;
        const show = os_history.observe(.{ .fullscreen = false }, false).?;
        try bridge.post(.{ .input = .{ .kind = .tick }, .os_event = &hide });
        try bridge.post(.{ .input = .{ .kind = .minimize } });
        if (restore_during_fullscreen) try bridge.post(.{ .input = .{ .kind = .restore } });
        try bridge.post(.{ .input = .{ .kind = .tick }, .os_event = &show });
        try drainGestures(a, session);
        try std.testing.expectEqual(!restore_during_fullscreen, session.minimized);
        if (!restore_during_fullscreen) {
            try bridge.post(.{ .input = .{ .kind = .restore } });
            try drainGestures(a, session);
        }
    }
    try bridge.post(.{ .input = .{ .kind = .minimize } });
    try bridge.post(.{ .input = .{ .kind = .restore } });
    try drainGestures(a, session);
    try std.testing.expectEqualStrings("OnFullScreenAppMinimize:fullscreen\nOnWindowStateRestore:script\n" ++
        "OnFullScreenAppMinimize:fullscreen\nOnFullScreenAppRestore:fullscreen\n" ++
        "OnWindowStateMinimize:system\nOnWindowStateRestore:system\n", recorder.trace.items);
}

test "script window states are absolute, session-only and minimize survives frame coalescing once" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    try stage.start("\\v\\![set,windowstate,stayontop]\\![set,windowstate,minimize]\\![set,windowstate,minimize]", false, 0);
    try session.advance(0);
    try stage.publish(&session.properties, null, 0, &.{});
    try stage.start("\\![set,windowstate,!stayontop]\\![set,windowstate,minimize]", true, 1);
    try session.advance(1);
    try stage.publish(&session.properties, null, 0, &.{});
    var first = fixture.bridge.take() orelse return error.MissingFrame;
    defer first.memory.deinit();
    try std.testing.expect(first.topmost and first.minimize);
    const Observe = struct {
        count: usize = 0,
        fn exchange(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const id = if (self.count == 0) "ID: OnWindowStateMinimize\r\n" else "ID: OnWindowStateRestore\r\n";
            try std.testing.expect(std.mem.find(u8, frame, id) != null);
            try std.testing.expect(std.mem.find(u8, frame, "Reference0: script\r\n") != null);
            self.count += 1;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var events_seen: Observe = .{};
    session.client.context = &events_seen;
    session.client.call = Observe.exchange;
    // A full queue of discrete gestures cannot swallow the window-state
    // acknowledgement or its matching restore.
    var slots: [1]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&slots);
    defer fixture.bridge.finish();
    try fixture.bridge.post(.{ .input = .{ .kind = .tick } });
    for (0..2) |_| try fixture.bridge.post(.{ .input = .{ .kind = .minimize } });
    try fixture.bridge.post(.{ .input = .{ .kind = .restore } });
    var minimized = (fixture.bridge.next() orelse return error.MissingMinimize).input;
    defer minimized.memory.deinit();
    try session.gesture(a, minimized.value);
    try std.testing.expect(session.minimized);
    try stage.start("\\![set,windowstate,!stayontop]\\![set,windowstate,!stayontop]\\![set,windowstate,minimize]", false, 2);
    try session.advance(2);
    try stage.publish(&session.properties, null, 0, &.{});
    var second = fixture.bridge.take() orelse return error.MissingFrame;
    defer second.memory.deinit();
    try std.testing.expect(!second.topmost and !second.minimize);
    try drainGestures(a, session);
    try std.testing.expectEqual(2, events_seen.count);
    try std.testing.expect(!session.minimized);
    try stage.start("\\v\\![set,windowstate,minimize]", false, 3);
    try session.advance(3);
    try stage.publish(&session.properties, null, 0, &.{});
    var third = fixture.bridge.take() orelse return error.MissingFrame;
    defer third.memory.deinit();
    try std.testing.expect(third.topmost and third.minimize);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "movement menu preserves Shell choices across switches and restart independently of Balloon correction" {
    const personal = @import("settings/personal.zig");
    const Desktop = @import("desktop.zig").Desktop;
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    const stage = &s.stage;
    const day = stage.info.shell;
    try tmp.dir.createDirPath(io, "shell/night");
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/night/descript.txt", .data = "name,Night\n" });
    const night: t.Pack = .{ .name = "Night", .path = try tmp.dir.realPathFileAlloc(io, "shell/night", a) };
    var ui = Desktop.init(&f.bridge, day);
    defer ui.deinit();
    const Menu = struct {
        fn row(list: menu.List, label: Bytes) ?menu.Row {
            for (list.rows) |item| {
                if (std.mem.eql(u8, item.label, label)) return item;
                if (item.submenu) |sub| if (row(sub, label)) |found| return found;
            }
            return null;
        }

        popup: menu.Popup = undefined,
        rows: menu.Rows = undefined,

        fn show(self: *@This(), session: *Session, desktop: *Desktop) !menu.List {
            try session.stage.publish(&session.properties, .{}, 0, &.{
                .{ .id = "switchdontforcealignbutton.caption", .value = "Default" },
                .{ .id = "switchforcealignfreebutton.caption", .value = "Free" },
                .{ .id = "switchforcealignlimitbutton.caption", .value = "Limit" },
                .{ .id = "enableballoonmovebutton.caption", .value = "Offset" },
            });
            const result = try Desktop.update(desktop, .{ .kind = .tick, .area = .{ .w = 800, .h = 600 } });
            self.popup = result.popup.?;
            return self.popup.root(&self.rows);
        }
    };
    var popup: Menu = .{};
    const initial = try popup.show(s, &ui);
    const free = Menu.row(initial, "Free") orelse return error.MissingMovementMenu;
    try s.gesture(a, .{ .input = .{ .kind = .tick }, .control = free.action });
    try s.userControl(a, Menu.row(initial, "Offset").?.action);
    try stage.changeShell(a, night, 1);
    // Discard an action retained by wx after the Shell changed.
    try s.userControl(a, Menu.row(initial, "Limit").?.action);
    const other = try popup.show(s, &ui);
    try testing.expect(Menu.row(other, "Default").?.checked);
    try testing.expect(!Menu.row(other, "Offset").?.checked);
    try s.userControl(a, Menu.row(other, "Limit").?.action);
    try stage.changeShell(a, day, 2);
    try testing.expect(Menu.row(try popup.show(s, &ui), "Free").?.checked);
    var notices = std.mem.tokenizeScalar(u8, try f.bridge.poll(a), '\n');
    while (notices.next()) |line| {
        const msg = try relay.decode(relay.Notice, a, line);
        try personal.remember(io, a, day.path, day.path, msg.personal.?, msg.display_revision.?);
    }
    f.bridge.config.personal = try personal.load(io, a, day.path, day.path, .{});
    const reopened = try Stage.init(&f.bridge, &f.ghost);
    stage.deinit();
    stage.* = reopened;
    const restarted = try popup.show(s, &ui);
    try testing.expect(Menu.row(restarted, "Free").?.checked);
    try testing.expect(!Menu.row(restarted, "Offset").?.checked);
    try stage.changeShell(a, night, 3);
    const limited = try popup.show(s, &ui);
    try testing.expect(Menu.row(limited, "Limit").?.checked);
    try s.userControl(a, Menu.row(limited, "Default").?.action);
    try stage.changeShell(a, day, 4);
    try stage.changeShell(a, night, 5);
    try testing.expect(Menu.row(try popup.show(s, &ui), "Default").?.checked);
    const reset = try relay.decode(relay.Notice, a, try f.bridge.poll(a));
    try personal.remember(io, a, day.path, day.path, reset.personal.?, reset.display_revision.?);
    const saved = try personal.load(io, a, day.path, day.path, .{});
    try testing.expectEqual(.ghost, saved.movementFor(night.path));
    try testing.expectEqual(.free, saved.movementFor(day.path));
    try testing.expect(!saved.balloon_correction);
}

test "SHIORI placement uses image bases, window corners and sparse scopes only in the absence of saved positions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    const Resources = struct {
        fn exchange(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const ok = "SHIORI/3.0 200 OK\r\nValue: ";
            if (std.mem.find(u8, frame, "ID: OnBoot\r\n") != null) return ok ++ "\\![set,alignmenttodesktop,free]\\_w[500]\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: sakura.defaultx\r\n") != null) return ok ++ "320\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: sakura.defaulty\r\n") != null) return ok ++ "210\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: kero.defaultx\r\n") != null) return ok ++ "bad\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: kero.defaultleft\r\n") != null) return ok ++ "92\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: kero.defaulttop\r\n") != null) return ok ++ "100\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: char42.defaulttop\r\n") != null) return ok ++ "39\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    session.client.call = Resources.exchange;
    const bitmap = try @import("surface/model.zig").Bitmap.init(a, 20, 30);
    @memset(bitmap.pixels, .{ .r = 255, .g = 255, .b = 255, .a = 255 });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "surface0.png", .data = try @import("surface/image.zig").encode(a, bitmap) });
    // The display may consume the very first publication before another
    // interpreter tick. It must already reflect OnBoot's free alignment.
    try session.startup();
    var boot = fixture.bridge.take() orelse return error.MissingFrame;
    defer boot.memory.deinit();
    var renderer: @import("scene.zig").Renderer = .{};
    defer renderer.deinit(std.testing.allocator);
    const first = try renderer.draw(std.testing.io, std.testing.allocator, a, boot.scene);
    const Layout = @import("preview/placement.zig").Layout;
    var initial = Layout{ .bridge = &fixture.bridge };
    const workspace = t.Input{ .kind = .tick, .area = .{ .w = 600, .h = 400 } };
    _ = initial.configure(workspace);
    initial.sync(first.frames, &.{}, false, false, 0);
    try std.testing.expectEqual(t.Point{ .x = 310, .y = 180 }, first.frames[0].position);
    try std.testing.expect(stage.player.busy);

    // A position resource anchors the transformed base, not the center of
    // the scaled bitmap. Mirroring changes only the horizontal coordinate.
    var scaled = boot.scene;
    scaled.ghost_descriptor = "sakura.defaultx,4\nsakura.defaulty,8\n";
    var actor = boot.scene.actors[0];
    actor.scaling = .{ .x = -7500, .y = 12500 };
    scaled.actors = &.{actor};
    scaled.shell_scale = 200;
    var alternate: @import("scene.zig").Renderer = .{};
    defer alternate.deinit(std.testing.allocator);
    const resized = try alternate.draw(std.testing.io, std.testing.allocator, a, scaled);
    var anchored = Layout{ .bridge = &fixture.bridge };
    _ = anchored.configure(workspace);
    anchored.sync(resized.frames, &.{}, false, false, 0);
    try std.testing.expectEqual(t.Point{ .x = 296, .y = 190 }, resized.frames[0].position);

    try stage.start("\\1\\s[0]\\![set,alignmenttodesktop,bottom]\\p[42]\\s[0]\\![set,alignmenttodesktop,free]", false, 0);
    try session.advance(0);
    try session.publish(a, null, 0, &.{});
    var snapshot = fixture.bridge.take() orelse return error.MissingFrame;
    defer snapshot.memory.deinit();
    const view = try renderer.draw(std.testing.io, std.testing.allocator, a, snapshot.scene);
    initial.sync(view.frames, &.{}, false, false, 1);
    try std.testing.expectEqual(t.Point{ .x = 310, .y = 180 }, view.frames[0].position);
    fixture.bridge.config.personal.positions = &.{.{ .scope = 0, .anchor = .{ .x = 25, .y = 41 } }};
    var layout = Layout{ .bridge = &fixture.bridge };
    _ = layout.configure(workspace);
    layout.sync(view.frames, &.{}, false, false, 0);
    try std.testing.expectEqual(t.Point{ .x = 25, .y = 41 }, view.frames[0].position);
    try std.testing.expectEqual(t.Point{ .x = 92, .y = 370 }, view.frames[2].position);
    try std.testing.expectEqual(t.Point{ .x = 90, .y = 39 }, view.frames[4].position);
    layout.sync(view.frames, &.{}, true, false, 1);
    try std.testing.expectEqual(t.Point{ .x = 310, .y = 180 }, view.frames[0].position);
    var notices = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
    while (notices.next()) |line| {
        const notice = try relay.decode(relay.Notice, a, line);
        try std.testing.expect(notice.personal == null);
    }
}

test "syncobject holds the suffix until the event or timeout and closes on script break" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const api = @import("platform/win32.zig");
    const win = std.os.windows;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    var random: [16]u8 = undefined;
    std.testing.io.random(&random);
    const name = try a.print("Local\\YASSP.桜.{s}", .{std.fmt.bytesToHex(random, .lower)});
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, name);
    const script = try a.print("A\\![wait,syncobject,{s},0]B\\_w[5]C", .{name});
    {
        const event = api.CreateEventW(null, 0, 0, wide) orelse return error.EventUnavailable;
        defer win.CloseHandle(event);
        try std.testing.expect(win.GetLastError() != .ALREADY_EXISTS);

        try stage.start(script, true, 10);
        try session.advance(10);
        try std.testing.expectEqualStrings("AB", (try stage.player.actors(a))[0].text);

        const wake = &session.bridge.wake;
        const limit: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } };
        const brief: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(30) } };
        // Model the stale frame clock after a synchronous SHIORI exchange.
        const stale = relay.time(session.io) -| 5000;
        const slow = try a.print("\\![notify,OnSlow]A\\![wait,syncobject,{s},1000]B\\_w[5]C", .{name});
        wake.reset();
        try stage.start(slow, false, stale);
        try session.advance(stale);
        try std.testing.expectError(error.Timeout, wake.waitTimeout(session.io, brief));
        try session.advance(relay.time(session.io));
        try std.testing.expectEqualStrings("A", (try stage.player.actors(a))[0].text);
        try std.testing.expect(api.SetEvent(event) != 0);
        try wake.waitTimeout(session.io, limit);
        const resumed = relay.time(session.io);
        try session.advance(resumed);
        try std.testing.expectEqualStrings("AB", (try stage.player.actors(a))[0].text);
        try session.advance(resumed + 5);
        try std.testing.expectEqualStrings("ABC", (try stage.player.actors(a))[0].text);

        // Do not pump the VM until after the short deadline. The first wait
        // must still consume this signal, leaving the second wait blocked.
        const pair = try a.print("\\![wait,syncobject,{s},7]A\\![wait,syncobject,{s},0]B", .{ name, name });
        wake.reset();
        try stage.start(pair, false, relay.time(session.io));
        try session.advance(relay.time(session.io));
        try std.testing.expect(api.SetEvent(event) != 0);
        try wake.waitTimeout(session.io, limit);
        wake.reset();
        try std.testing.expectError(error.Timeout, wake.waitTimeout(session.io, brief));
        try session.advance(relay.time(session.io));
        try std.testing.expectError(error.Timeout, wake.waitTimeout(session.io, brief));
        try session.advance(relay.time(session.io));
        try std.testing.expectEqualStrings("A", (try stage.player.actors(a))[0].text);
        try std.testing.expect(api.SetEvent(event) != 0);
        try wake.waitTimeout(session.io, limit);
        try session.advance(relay.time(session.io));
        try std.testing.expectEqualStrings("AB", (try stage.player.actors(a))[0].text);

        wake.reset();
        try stage.start(try a.print("D\\![wait,syncobject,{s},7]E", .{name}), false, relay.time(session.io));
        try session.advance(relay.time(session.io));
        try std.testing.expectEqualStrings("D", (try stage.player.actors(a))[0].text);
        try wake.waitTimeout(session.io, limit);
        try session.advance(relay.time(session.io));
        try std.testing.expectEqualStrings("DE", (try stage.player.actors(a))[0].text);

        try stage.start(script, false, 5300);
        try session.advance(5300);
        try session.interrupt(a);
        try std.testing.expect(api.SetEvent(event) != 0);
        try session.advance(5400);
        try std.testing.expectEqualStrings("", (try stage.player.actors(a))[0].text);
        try std.testing.expectEqual(0, api.WaitForSingleObject(event, 0));
    }
    // A leaked wait handle would keep the name alive after its creator exits.
    try std.testing.expect(api.OpenEventW(api.synchronize, 0, wide) == null);
}

test "syncobject unavailable on this platform does not suspend playback" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    try session.stage.start("A\\![wait,syncobject,Local\\absent]B\\![wait,syncobject,another,40]C", false, 100);
    try session.advance(100);
    try std.testing.expect(!session.stage.player.busy);
    try std.testing.expectEqualStrings("ABC", (try session.stage.player.actors(a))[0].text);
}

test "resident archive waits only for synchronous scripts, preserves detached callbacks and ignores external commands" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    try tmp.dir.createDirPath(io, "ghost/master/data/from");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/data/from/message", .data = "abcd" });
    fixture.ghost.master = try tmp.dir.realPathFileAlloc(io, "ghost/master", a);
    const Capture = struct {
        pool: Allocator,
        frame: Bytes = "",
        fn exchange(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.frame = try self.pool.dupe(u8, frame);
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var capture: Capture = .{ .pool = a };
    const s = &fixture.session;
    s.client.context = &capture;
    s.client.call = Capture.exchange;
    const stage = &s.stage;
    const script = "a\\![execute,compressarchive,data/test.zip,data/from]b\\![execute,extractarchive,data/test.zip,data/out,--event=OnUnzip]c";
    try stage.start(script, true, 0);
    try s.advance(0);
    try std.testing.expectEqualStrings("abc", (try stage.player.actors(a))[0].text);
    try std.testing.expect(!s.archives.pending());
    try stage.start(script, false, 1);
    try s.advance(1);
    try std.testing.expectEqualStrings("a", (try stage.player.actors(a))[0].text);
    try fixture.bridge.wake.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    fixture.bridge.wake.reset();
    try s.advance(2);
    try std.testing.expectEqualStrings("abc", (try stage.player.actors(a))[0].text);
    try std.testing.expectEqualStrings("", capture.frame);
    try stage.start("replacement", false, 3);
    try fixture.bridge.wake.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    fixture.bridge.wake.reset();
    try s.advance(3);
    try std.testing.expect(std.mem.find(u8, capture.frame, "ID: OnUnzip\r\n") != null);
    try std.testing.expect(std.mem.find(u8, capture.frame, "Reference0: OnUnzip\r\nReference1: 1\r\nReference2: 132\r\nReference3: 4\r\n") != null);
    try std.testing.expectEqualStrings("replacement", (try stage.player.actors(a))[0].text);

    try stage.start("\\![execute,compressarchive,data/test2.zip,data/missing,--event=job]done", false, 4);
    try s.advance(4);
    try std.testing.expectEqualStrings("done", (try stage.player.actors(a))[0].text);
    try fixture.bridge.wake.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try s.advance(5);
    try std.testing.expect(std.mem.find(u8, capture.frame, "ID: OnCompressArchiveFailure\r\n") != null);
    try std.testing.expect(std.mem.find(u8, capture.frame, "Reference0: job\r\nReference1: directory not found\r\n") != null);
}

test "resident archive keeps restarted and reflected password scripts out of peer notices" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const Capture = struct {
        const backup = "\\![execute,compressarchive,data/save.zip,data/from,--password=test-value,--event=task]visible";
        timeout_received: bool = false,

        fn exchange(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, frame, "ID: OnBackup\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: " ++ backup ++ "\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnBalloonTimeout\r\n") != null) {
                self.timeout_received = std.mem.find(u8, frame, "Reference0: " ++ backup ++ "\r\n") != null;
                return "SHIORI/3.0 200 OK\r\nValue: timeout\r\n\r\n";
            }
            if (std.mem.find(u8, frame, "ID: OnForward\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: message\r\nReference0: Other\r\nReference1: " ++ backup ++ "\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var capture: Capture = .{};
    const s = &fixture.session;
    s.client.context = &capture;
    s.client.call = Capture.exchange;
    s.stage.info.others = &.{"Other"};
    try s.stage.start("\\![embedrestart,OnBackup]", false, 0);
    try s.advance(0);
    try std.testing.expect(s.stage.player.confidential);
    try s.expireBalloon(a);
    try std.testing.expect(capture.timeout_received);
    try std.testing.expectEqualStrings("timeout", s.stage.player.source);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));

    // A local event can independently contain a script in any ReferenceN.
    try s.play(a, .{ .id = "OnRead", .refs = &.{ "safe", Capture.backup } }, "ok", .replace, 0);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    _ = try s.send(a, .{ .id = "OnForward" });
    try std.testing.expect(std.mem.find(u8, try fixture.bridge.poll(a), "test-value") == null);
}

test "resident archive preserves synchronous execution after eight asynchronous operations" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    var fixture: ExplorerTest = undefined;
    try fixture.init(pool.allocator(), tmp.dir);
    defer fixture.deinit();
    try tmp.dir.createDirPath(io, "ghost/master/data/from");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/data/from/entry", .data = "payload" });
    fixture.ghost.master = try tmp.dir.realPathFileAlloc(io, "ghost/master", pool.allocator());
    const s = &fixture.session;
    const burst: [8]Bytes = @splat("\\![execute,extractarchive,data/missing.zip,data/out,--event=queued]");
    const script = try std.mem.concat(pool.allocator(), u8, &(burst ++ [_]Bytes{"\\![execute,compressarchive,data/final.zip,data/from]done"}));
    try s.stage.start(script, false, 0);
    try s.advance(0);
    try std.testing.expect(s.stage.player.busy);
    for (1..10) |i| {
        try fixture.bridge.wake.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
        fixture.bridge.wake.reset();
        try s.advance(i);
        if (i < 9) try std.testing.expect(s.stage.player.busy);
    }
    try std.testing.expectEqualStrings("done", (try s.stage.player.actors(pool.allocator()))[0].text);
    const data = try tmp.dir.readFileAlloc(io, "ghost/master/data/final.zip", pool.allocator(), .limited(1024));
    try std.testing.expect(std.mem.find(u8, data, "entrypayload") != null);
}

test "resident archive malformed detached reply leaves replacement playback running" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    var fixture: ExplorerTest = undefined;
    try fixture.init(pool.allocator(), tmp.dir);
    defer fixture.deinit();
    const Capture = struct {
        received: bool = false,
        fn exchange(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.received = std.mem.find(u8, frame, "ID: OnExtractArchiveFailure\r\n") != null;
            return "invalid response\r\n\r\n";
        }
    };
    var capture: Capture = .{};
    const s = &fixture.session;
    s.client.context = &capture;
    s.client.call = Capture.exchange;
    try s.stage.start("\\![execute,extractarchive,data/missing.zip,data/out,--event=queued]", false, 0);
    try s.advance(0);
    try s.stage.start("replacement\\w9 complete", false, 1);
    try fixture.bridge.wake.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } });
    try s.advance(1);
    try std.testing.expect(capture.received and s.stage.player.busy);
    try s.advance(2000);
    try std.testing.expectEqualStrings("replacement complete", (try s.stage.player.actors(pool.allocator()))[0].text);
}

const InventoryTrace = struct {
    arena: Allocator,
    frames: std.ArrayList(Bytes) = .empty,

    fn capture(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        try self.frames.append(self.arena, try self.arena.dupe(u8, frame));
        return "SHIORI/3.0 204 No Content\r\n\r\n";
    }

    fn expect(self: *@This(), id: Bytes, refs_want: []const ?Bytes) !void {
        for (self.frames.items, 0..) |frame, i| {
            const msg = try @import("protocol.zig").parse(self.arena, frame);
            if (!is(msg.get("ID") orelse continue, id)) continue;
            if (!is(id, "OnInventory"))
                try std.testing.expect(std.mem.startsWith(u8, frame, "NOTIFY SHIORI/3.0\r\n"));
            for (refs_want, 0..) |want, j| {
                const key = try self.arena.print("Reference{d}", .{j});
                try std.testing.expectEqualDeep(want, msg.get(key));
            }
            try std.testing.expect(msg.get(try self.arena.print("Reference{d}", .{refs_want.len})) == null);
            _ = self.frames.orderedRemove(i);
            return;
        }
        std.debug.print("missing {s}\n", .{id});
        return error.MissingInventoryEvent;
    }
};

test "resident inventory shares boot directories and descriptors with properties and clears removed packages" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for ([_]Bytes{ "Ghost", "Balloon", "Headline/news", "plugin/a", "groups/B/Plugin/b", "groups/B/ghost", "Calendar/Skin", "Calendar/Plugin" }) |dir|
        try tmp.dir.createDirPath(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "Headline/news/descript.txt", .data = "name,News\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/a/descript.txt", .data = "name,Clock\nid,C1\n" });
    try tmp.dir.createDirPath(io, "plugin/bad");
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/bad/descript.txt", .data = "name,Split\nid,a\x01b\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "groups/B/Plugin/b/descript.txt", .data = "name,Weather\nID,W2\n" });
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    var trace = InventoryTrace{ .arena = a };
    session.client.context = &trace;
    session.client.call = InventoryTrace.capture;
    try session.stage.refresh(null, .{ .items = &.{} });
    try session.startup();
    try trace.expect("installedheadlinename", &.{"News"});
    try trace.expect("installedplugin", &.{ "Clock\x01C1", "Weather\x01W2" });
    try trace.expect("configuredbiffname", &.{});
    try trace.expect("ghostpathlist", &.{ try tmp.dir.realPathFileAlloc(io, "Ghost", a), try tmp.dir.realPathFileAlloc(io, "groups/B/ghost", a) });
    try trace.expect("balloonpathlist", &.{try tmp.dir.realPathFileAlloc(io, "Balloon", a)});
    try trace.expect("headlinepathlist", &.{try tmp.dir.realPathFileAlloc(io, "Headline", a)});
    try trace.expect("pluginpathlist", &.{ try tmp.dir.realPathFileAlloc(io, "plugin", a), try tmp.dir.realPathFileAlloc(io, "groups/B/Plugin", a) });
    try trace.expect("calendarskinpathlist", &.{try tmp.dir.realPathFileAlloc(io, "Calendar/Skin", a)});
    try trace.expect("calendarpluginpathlist", &.{try tmp.dir.realPathFileAlloc(io, "Calendar/Plugin", a)});
    const path = try tmp.dir.realPathFileAlloc(io, "groups/B/Plugin/b", a);
    const news = try tmp.dir.realPathFileAlloc(io, "Headline/news", a);
    try tmp.dir.deleteFile(io, "groups/B/Plugin/b/descript.txt");
    try tmp.dir.deleteFile(io, "Headline/news/descript.txt");
    const query: t.Control = .{ .kind = .get_property, .args = &.{
        "get",                                         "property",             "OnInventory",        "pluginlist.count",           "pluginlist(W2).name",                           "pluginlist.index(1).path",
        try a.print("pluginlist({s}).index", .{path}), "pluginlist(Clock).id", "headlinelist.count", "headlinelist.index(0).name", try a.print("headlinelist({s}).index", .{news}), "headlinelist(News).path",
        "pluginlist.index(2).name",
    } };
    _ = try session.control(a, query);
    try trace.expect("OnInventory", &.{ "2", "Weather", path, "1", "C1", "1", "News", "0", news, null });
    try std.testing.expectEqualStrings("News/Weather", try translate.expand(a, "%property[headlinelist.index(0).name]/%property[pluginlist(W2).name]", try session.variables(a, false, null)));
    {
        var incoming = Arena.init(std.testing.allocator);
        defer incoming.deinit();
        const inventory = try library.inventory(io, incoming.allocator(), fixture.ghost.root);
        const msg: relay.Notice = .{ .kind = .refresh, .result = .{ .items = &.{} }, .inventory = &inventory };
        try session.notice(a, try relay.decode(relay.Notice, incoming.allocator(), try relay.encode(incoming.allocator(), msg)));
    }
    try trace.expect("installedplugin", &.{"Clock\x01C1"});
    try trace.expect("installedheadlinename", &.{});
    _ = try session.control(a, query);
    try trace.expect("OnInventory", &.{ "1", null, null, null, "C1", "0", null, null, null, null });
}

test "resident inventory rejects oversized optional fields without losing other packages at launch or refresh" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for ([_]Bytes{ "plugin/a", "plugin/b", "headline/news" }) |dir| try tmp.dir.createDirPath(io, dir);
    const oversized: [8192]u8 = @splat('x');
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/a/descript.txt", .data = "name,Clock\nid," ++ &oversized ++ "\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/b/descript.txt", .data = "name,Weather\nid,W2\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "headline/news/descript.txt", .data = "name,News\n" });
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    var inventory = try library.inventory(io, a, fixture.ghost.root);
    // A large catalogue of valid individual fields can still overflow the
    // frame after JSON escaping. Do not allocate the full frame before sizing.
    const label: [4096]u8 = @splat(3);
    const entries = try a.alloc(t.Pack, 700);
    @memset(entries, .{ .name = &label, .path = "/plugin/example" });
    inventory.plugins = entries;
    var config = fixture.bridge.config;
    inventory.apply(&config.identity);
    var buffer: [128 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    fixture.bridge.config = try relay.decode(relay.Config, a, try relay.encode(fixed.allocator(), config));
    const fresh = try Stage.init(&fixture.bridge, &fixture.ghost);
    session.stage.deinit();
    session.stage = fresh;
    var trace = InventoryTrace{ .arena = a };
    session.client = .{ .charset = fixture.ghost.charset, .context = &trace, .call = InventoryTrace.capture };
    try session.startup();
    try trace.expect("installedplugin", &.{ "Clock\x01", "Weather\x01W2" });
    try trace.expect("installedheadlinename", &.{"News"});
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/b/descript.txt", .data = "name,Forecast\nid,W2\n" });
    const msg: relay.Notice = .{ .kind = .refresh, .result = .{ .items = &.{} }, .inventory = &inventory };
    try session.notice(a, try relay.decode(relay.Notice, a, try relay.encode(fixed.allocator(), msg)));
    try trace.expect("installedplugin", &.{ "Clock\x01", "Forecast\x01W2" });
    try trace.expect("installedheadlinename", &.{"News"});
    try std.testing.expectEqualStrings("2/Forecast", try translate.expand(a, "%property[pluginlist.count]/%property[pluginlist(W2).name]", try session.variables(a, false, null)));
}

test "resident inventory bounds actual SHIORI frames after discovery and retains plugin IDs and property indices" {
    // The relay's local rediscovery fallback can still produce a catalogue
    // too large for a single SHIORI request. Check bytes at the backend.
    const Capture = struct {
        plugins: bool = false,
        headlines: bool = false,
        boot: bool = false,

        fn receive(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try std.testing.expect(raw.len <= ipc.max_payload);
            const msg = try @import("protocol.zig").parse(a, raw);
            try std.testing.expect(msg.headers.len <= std.math.maxInt(u16));
            const id = msg.get("ID") orelse return error.MissingID;
            if (is(id, "installedplugin")) {
                try std.testing.expect(!self.plugins);
                self.plugins = true;
                const first = msg.get("Reference0") orelse return error.MissingReference;
                try std.testing.expectEqualStrings("Clock\x01C1", first);
                const full = msg.get("Reference1") orelse return error.MissingReference;
                try std.testing.expectEqual(4096 + 3, full.len);
                try std.testing.expectEqualStrings("\x01C2", msg.get("Reference4096").?);
            } else if (is(id, "installedheadlinename")) {
                self.headlines = true;
                try std.testing.expectEqualStrings("Daily", msg.get("Reference0").?);
                try std.testing.expectEqualStrings("Daily", msg.get("Reference60000").?);
                try std.testing.expect(msg.get("Reference65536") == null);
            } else if (is(id, "OnBoot")) {
                self.boot = true;
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const long: [4096]u8 = @splat('x');
    const plugins = try a.alloc(t.Pack, 4097);
    plugins[0] = .{ .name = "Clock", .plugin_id = "C1", .path = "/clock" };
    @memset(plugins[1..], .{ .name = &long, .plugin_id = "C2", .path = "/large" });
    const headlines = try a.alloc(t.Pack, 65537);
    @memset(headlines, .{ .name = "Daily", .path = "/daily" });
    session.stage.info.plugins = plugins;
    session.stage.info.headlines = headlines;
    var capture: Capture = .{};
    session.client = .{ .charset = "UTF-8", .context = &capture, .call = Capture.receive };
    try session.startup();
    try std.testing.expect(capture.plugins and capture.headlines and capture.boot);
    const vars = try session.variables(a, false, null);
    try std.testing.expectEqualStrings("Daily", try translate.expand(a, "%property[headlinelist.index(65536).name]", vars));
    try std.testing.expectEqualStrings(&long, try translate.expand(a, "%property[pluginlist.index(4096).name]", vars));
}

test "resident inventory keeps indices and plugin IDs when a descriptor exceeds the Ghost charset" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for ([_]Bytes{ "plugin/clock", "headline/a", "headline/b", "balloon/start" }) |dir|
        try tmp.dir.createDirPath(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/clock/descript.txt", .data = "name,時計\nid,C1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "headline/a/descript.txt", .data = "name,新聞\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "headline/b/descript.txt", .data = "name,News\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/start/descript.txt", .data = "name,Start\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/start/balloons4.png", .data = "" });
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const inventory = try library.inventory(io, a, fixture.ghost.root);
    var config = fixture.bridge.config;
    inventory.apply(&config.identity);
    config.identity.balloon = inventory.balloons[0];
    fixture.bridge.config = try relay.decode(relay.Config, a, try relay.encode(a, config));
    fixture.ghost.charset = "ASCII";
    const fresh = try Stage.init(&fixture.bridge, &fixture.ghost);
    session.stage.deinit();
    session.stage = fresh;
    var trace = InventoryTrace{ .arena = a };
    session.client = .{ .charset = fixture.ghost.charset, .context = &trace, .call = InventoryTrace.capture };
    try session.startup();
    try trace.expect("installedplugin", &.{"\x01C1"});
    try trace.expect("installedheadlinename", &.{ "", "News" });
    try trace.expect("OnNotifyBalloonInfo", &.{ "Start", inventory.balloons[0].path, "0:4" });
    _ = try session.control(a, .{ .kind = .get_property, .args = &.{
        "get", "property", "OnInventory", "pluginlist(C1).name", "pluginlist(C1).id", "headlinelist.index(0).name", "headlinelist.index(1).name", "currentghost.keroname",
    } });
    try trace.expect("OnInventory", &.{ null, "C1", null, "News", "" });
}

test "resident inventory refreshes sparse shell and balloon IDs on switch and replacement" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "shell/night");
    try tmp.dir.createDirPath(io, "balloon/cloud");
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/night/descript.txt", .data = "name,Night\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/cloud/descript.txt", .data = "name,Cloud\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data = "surface42,2-4,!3\n{\n}\nsurface.append10,88\n{\n}\n" });
    for ([_]Bytes{ "balloons07.png", "balloonk00.png", "balloonp05def7.png", "balloonp23def02.png" }) |file|
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("balloon/cloud/{s}", .{file}), .data = "" });
    if (@import("builtin").os.tag != .windows) {
        try tmp.dir.symLink(io, "surface10.png", "surface99.png", .{});
        try tmp.dir.symLink(io, "surface10.png", "surface98.png", .{});
        try tmp.dir.writeFile(io, .{ .sub_path = "surface098.png", .data = "" });
    }
    for ([_]Bytes{ "surface10.png", "surface02.png", "SURFACE0.PNG", "surface7.pna", "shell/night/surface91.png", "balloon/cloud/balloons10.png", "balloon/cloud/BALLOONS2.PNG", "balloon/cloud/balloonk4.png", "balloon/cloud/balloonp23def3.png", "balloon/cloud/balloonp5def1.png", "balloon/cloud/balloonc0.png", "balloon/cloud/balloons2s.txt" }) |file|
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "" });
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var trace = InventoryTrace{ .arena = a };
    const session = &fixture.session;
    session.client.context = &trace;
    session.client.call = InventoryTrace.capture;
    try session.stage.refresh(null, .{ .items = &.{} });
    try session.startup();
    const root = fixture.ghost.root;
    const night = try tmp.dir.realPathFileAlloc(io, "shell/night", a);
    const cloud = try tmp.dir.realPathFileAlloc(io, "balloon/cloud", a);
    try trace.expect("OnNotifyShellInfo", &.{ "Day", root, "0,2,4,10,42" });
    try trace.expect("OnNotifyBalloonInfo", &.{ "", "", "" });
    try trace.expect("OnNotifySelfInfo", &.{ "Test", "A", "", "Day", root, "", "" });
    const query: t.Control = .{ .kind = .get_property, .args = &.{ "get", "property", "OnInventory", "currentghost.seriko.surfacelist.all", "currentghost.seriko.surfacelist.defined" } };
    _ = try session.control(a, query);
    try trace.expect("OnInventory", &.{ "0,2,4,10,42", "2,4,10,42" });
    _ = try session.control(a, .{ .kind = .shell, .value = "Night" });
    try trace.expect("OnNotifyShellInfo", &.{ "Night", night, "91" });
    try trace.expect("OnNotifySelfInfo", &.{ "Test", "A", "", "Night", night, "", "" });
    _ = try session.control(a, query);
    try trace.expect("OnInventory", &.{ "91", "" });
    _ = try session.control(a, .{ .kind = .balloon, .value = "Cloud" });
    try trace.expect("OnNotifyBalloonInfo", &.{ "Cloud", cloud, "0:2,10 1:4 5:1 23:3" });
    try trace.expect("OnNotifySelfInfo", &.{ "Test", "A", "", "Night", night, "Cloud", cloud });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/night/surfaces2.txt", .data = "surface3\n{\n}\n" });
    try tmp.dir.deleteFile(io, "balloon/cloud/balloonk4.png");
    const inventory = try library.inventory(io, a, root);
    try session.notice(a, .{ .kind = .refresh, .inventory = &inventory, .result = .{ .items = &.{
        .{ .kind = .shell, .name = "Night", .path = night, .replaced = true },
        .{ .kind = .balloon, .name = "Cloud", .path = cloud, .replaced = true },
    } } });
    try trace.expect("OnNotifyShellInfo", &.{ "Night", night, "3,91" });
    try trace.expect("OnNotifyBalloonInfo", &.{ "Cloud", cloud, "0:2,10 5:1 23:3" });
    _ = try session.control(a, query);
    try trace.expect("OnInventory", &.{ "3,91", "3" });
}

test "resident properties report live sparse scopes, shell defaults and SHIORI status to both consumers" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    fixture.ghost.balloon_descriptor = "char42.name,Green\nchar42.seriko.defaultsurface,15\n";
    try tmp.dir.createDirPath(io, "shell/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/master/descript.txt", .data = "name,Default\nmenu,hidden\nsakura.menu,hidden\nkero.menu,auto\nchar42.menu,hidden\nchar42.seriko.defaultsurface,19\n" ++
        "char42.bindgroup4.name,Cap,Green\nchar42.bindgroup5.name,Cap,Blue\nchar42.menuitem0,4\n" });
    const s = &fixture.session;
    try s.stage.refresh(null, .{ .items = &.{} });
    try s.stage.changeShell(a, s.stage.info.shells[0], 0);
    try s.stage.player.setSurface(42, 88);
    s.stage.player.dialogue_mode = .passive;
    const vars = try s.variables(a, false, null);
    try std.testing.expectEqualStrings("passive/43/Green/88/19//0/hidden/auto", try translate.expand(a, "%property[currentghost.status]/%property[currentghost.scope.count]/%property[currentghost.scope(42).name]/" ++
        "%property[currentghost.scope(42).surface.num]/%property[currentghost.scope(42).seriko.defaultsurface]/" ++
        "%property[currentghost.keroname]/%property[currentghost.scope(0).seriko.defaultsurface]/" ++
        "%property[currentghost.sakura.bind.menu]/%property[currentghost.kero.bind.menu]", vars));
    try s.userControl(a, .{ .kind = .leave_dialogue });
    s.stage.ghost_menu = true;
    try s.stage.publish(&s.properties, .{}, 42, &.{});
    var before = fixture.bridge.take() orelse return error.MissingPopup;
    defer before.memory.deinit();
    try std.testing.expectEqual(0, before.shells.len);
    try std.testing.expectEqual(0, before.dress.len);
    const Wire = struct {
        read: bool = false,
        fn exchange(ptr: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ptr));
            if (std.mem.find(u8, frame, "ID: OnProperties\r\n") != null) {
                self.read = true;
                for ([_]Bytes{ "Reference0: Green", "Reference1: 88", "Reference2: 19", "Reference4: ", "Reference5: auto", "Reference6: talking,passive" }) |ref|
                    try std.testing.expect(std.mem.find(u8, frame, ref) != null);
                try std.testing.expect(std.mem.find(u8, frame, "Reference3:") == null);
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var wire: Wire = .{};
    s.client.context = &wire;
    s.client.call = Wire.exchange;
    try s.stage.start("\\![enter,passivemode]\\![set,property,currentghost.shelllist(master).menu,]\\![set,property,currentghost.char42.bind.menu,auto]" ++
        "\\![get,property,OnProperties,currentghost.scope(42).name,currentghost.scope(42).surface.num,currentghost.scope(42).seriko.defaultsurface," ++
        "currentghost.scope(41).surface.num,currentghost.shelllist.current.menu,currentghost.char42.bind.menu,currentghost.status]", false, 0);
    try s.advance(1);
    try std.testing.expect(wire.read);
    try s.userControl(a, .{ .kind = .leave_dialogue });
    try s.stage.publish(&s.properties, .{}, 42, &.{});
    var after = fixture.bridge.take() orelse return error.MissingPopup;
    defer after.memory.deinit();
    try std.testing.expectEqual(1, after.shells.len);
    try std.testing.expectEqual(2, after.dress.len);
}

test "selfname2 follows even a hidden Shell in OnShellChanged without replacing the Ghost identity" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    f.ghost.balloon_descriptor = "name,Test\nsakura.name,A\n";
    s.stage.info.selfname2 = "Launch";
    try tmp.dir.createDirPath(io, "shell/night");
    try tmp.dir.createDirPath(io, "shell/plain");
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/night/descript.txt", .data = "charset,CP932\r\nname,Night\r\nmenu,hidden\r\nsakura.name,Shadow\r\nSakura.Name2,\x95\x5c\\%selfname\r\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/plain/descript.txt", .data = "name,Plain\nkero.name2,Wrong\n" });
    try s.stage.refresh(null, .{ .items = &.{} });
    const night = try tmp.dir.realPathFileAlloc(io, "shell/night", a);
    var peer = AppearancePeer{ .turns = &.{
        .{ .id = "OnNotifySelfInfo", .notify = true, .refs = &.{ "Test", "A", "", "Night", night, "", "" } },
        .{ .id = "OnNotifyShellInfo", .notify = true, .refs = &.{ "Night", night, "" } },
        .{ .id = "OnShellChanged", .refs = &.{ "Night", "Test", night }, .reply = "%selfname2:%selfname:%property[currentghost.sakuraname]" },
    } };
    peer.attach(s);
    try s.stage.start("\\![change,shell,Night]", false, 0);
    try s.advance(0);
    try s.advance(s.stage.player.due);
    try std.testing.expectEqualStrings("表%selfname:Shadow:A", (try s.stage.player.actors(a))[0].text);

    try s.stage.player.setSurface(0, -1);
    try std.testing.expectEqualStrings("表%selfname", (try s.variables(a, false, null)).selfname2);
    try s.stage.changeShell(a, library.match(s.stage.info.shells, "Plain").?, 0);
    try std.testing.expectEqualStrings("A::A", try translate.expand(a, "%selfname:%selfname2:%property[currentghost.sakuraname]", try s.variables(a, false, null)));
}

test "Shell descriptor reload keeps character names and aliases separate from the published Ghost identity" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    // A is the launch identity, distinct from the master descriptor's link name.
    f.ghost.balloon_descriptor = "name,Test\nsakura.name,Original\n";
    f.ghost.descriptor_sakura = "Original";
    try tmp.dir.createDirPath(io, "shell/night");
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/night/descript.txt", .data = "name,Night\nsakura.name,Shadow\nsakura.name2,Moon\nkero.name,Star\n" });
    try s.stage.refresh(null, .{ .items = &.{} });
    try s.stage.changeShell(a, library.match(s.stage.info.shells, "Night").?, 0);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "name,Pair\nsakura.name,B\nkero.name,C\n" });

    const identity = "%property[activeghostlist.current.sakuraname]:%property[currentghost.keroname]";
    const characters = "%selfname:%selfname2:%property[currentghost.scope(1).name]";
    for ([_]struct { Bytes, Bytes, Bytes, Bytes, Bytes }{
        .{ "shell", "Test", "A", "", "Original" },
        .{ "ghost", "Pair", "B", "C", "B" },
        .{ "shell", "Pair", "B", "C", "B" },
    }) |row| {
        const selection, const name, const primary, const partner, const link = row;
        try s.stage.start(try a.print("\\![reload,descript,{s}]", .{selection}), false, 0);
        try s.advance(0);
        const vars = try s.variables(a, false, null);
        try std.testing.expectEqualStrings("Shadow:Moon:Star", try translate.expand(a, characters, vars));
        try std.testing.expectEqualStrings(try a.print("{s}:{s}", .{ primary, partner }), try translate.expand(a, identity, vars));
        var packets = std.mem.tokenizeScalar(u8, try f.bridge.poll(a), '\n');
        while (packets.next()) |packet| {
            const notice = try relay.decode(relay.Notice, a, packet);
            if (notice.kind != .descriptors_changed) continue;
            for ([_]Bytes{ name, primary, partner, link }, notice.others) |want, got|
                try std.testing.expectEqualStrings(want, got);
            break;
        } else return error.MissingIdentity;
    }
}

test "selfname2 respects Ghost override changes and clears removed aliases on descriptor reload" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    try tmp.dir.createDirPath(io, "ghost/master");
    f.ghost.master = try tmp.dir.realPathFileAlloc(io, "ghost/master", a);
    const path = "ghost/master/descript.txt";
    const base = "charset,CP932\nname,Test\nsakura.name,A\n";
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = base ++ "sakura.name2,\x82\xa0\nname.allowoverride,0\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "name,Day\nsakura.name2,Sun\n" });
    try s.stage.start("\\![reload,descript,ghost shell]\\![reload,shell]", false, 0);
    try s.advance(0);
    try std.testing.expectEqualStrings("A:あ", try translate.expand(a, "%selfname:%selfname2", try s.variables(a, false, null)));
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = base ++ "sakura.name2,Moon\n" });
    try s.stage.start("\\![reload,descript,ghost]", false, 1);
    try s.advance(1);
    try std.testing.expectEqualStrings("Sun", (try s.variables(a, false, null)).selfname2);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "name,Day\n" });
    try s.stage.start("\\![reload,descript,shell]", false, 2);
    try s.advance(2);
    try std.testing.expectEqualStrings("Moon", (try s.variables(a, false, null)).selfname2);
    try tmp.dir.writeFile(io, .{ .sub_path = path, .data = base });
    try s.stage.start("\\![reload,descript,ghost]", false, 3);
    try s.advance(3);
    try std.testing.expectEqualStrings("", (try s.variables(a, false, null)).selfname2);
}

test "resident properties switch both character names and defaults without inheriting the launch shell" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    fixture.ghost.balloon_descriptor = "name,Pair\nkero.name,Partner\n";
    s.stage.info.sakura = "Day";
    s.stage.info.kero = "Sun";
    var peer_dir = std.testing.tmpDir(.{});
    defer peer_dir.cleanup();
    var peer: ExplorerTest = undefined;
    try peer.init(a, peer_dir.dir);
    defer peer.deinit();
    const roster = relay.Notice{
        .kind = .peers,
        .others = &.{"Day\x017\x0117"},
        .active = &.{.{ .path = fixture.ghost.root, .name = s.stage.info.name, .sakura = "Day", .kero = "Sun" }},
    };
    _ = try peer.session.handle(a, .{ .signal = &roster });
    s.stage.player.defaults = .{ 7, 17 };
    try s.stage.player.setSurface(1, 17);
    try tmp.dir.createDirPath(io, "shell/day");
    try tmp.dir.createDirPath(io, "shell/night");
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/day/descript.txt", .data = "name,Primary\nsakura.name,Day\nkero.name,Sun\nsakura.seriko.defaultsurface,7\nkero.seriko.defaultsurface,17\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/night/descript.txt", .data = "name,Other\nsakura.name,Night\n" });
    try s.stage.refresh(null, .{ .items = &.{} });
    for ([_]struct { usize, Bytes, Bytes, Bytes, Bytes }{
        .{ 0, "Day", "Sun", "7", "17" },
        .{ 1, "Night", "Partner", "0", "10" },
        .{ 0, "Day", "Sun", "7", "17" },
    }) |expect| {
        try s.stage.changeShell(a, s.stage.info.shells[expect[0]], 0);
        const vars = try s.variables(a, false, null);
        const got = (try s.properties.command(s.gpa, a, .{ .kind = .get_property, .args = &.{
            "get",                                         "property",                                    "OnPair", "currentghost.scope(0).name", "currentghost.scope(1).name",
            "currentghost.scope(0).seriko.defaultsurface", "currentghost.scope(1).seriko.defaultsurface",
        } }, vars, s.dispatcher())).?;
        for ([_]Bytes{ expect[1], expect[2], expect[3], expect[4] }, got.refs) |want, ref|
            try std.testing.expectEqualStrings(want, ref orelse return error.NoCharacter);
        try std.testing.expectEqualStrings(expect[1], try translate.expand(a, "%property[currentghost.scope(0).name]", vars));
        try std.testing.expectEqualStrings(expect[4], try translate.expand(a, "%property[currentghost.scope(1).seriko.defaultsurface]", vars));
        // The peer addresses this Ghost by the original SHIORI identity,
        // never by an outfit's display name, including during the night shell.
        const remote = try peer.session.variables(a, false, null);
        try std.testing.expectEqualStrings("Day:Sun", try translate.expand(a, "%property[activeghostlist.current.sakuraname]:%property[currentghost.keroname]", vars));
        try std.testing.expectEqualStrings("Day:Sun", try translate.expand(a, "%property[activeghostlist.index(1).sakuraname]:%property[activeghostlist(Day).keroname]", remote));
        for ([_]t.Variables{ vars, remote }, [_]*Session{ s, &peer.session }) |view, owner| {
            const names = (try owner.properties.command(owner.gpa, a, .{ .kind = .get_property, .args = &.{
                "get", "property", "OnNames", "activeghostlist(Day).sakuraname", "activeghostlist(Night).sakuraname",
            } }, view, owner.dispatcher())).?;
            try std.testing.expectEqualStrings("Day", names.refs[0] orelse return error.MissingIdentity);
            try std.testing.expectEqual(null, names.refs[1]);
        }
    }
    fixture.ghost.balloon_descriptor = "name,Pair\nname.allowoverride,0\nkero.name,Partner\nsakura.seriko.defaultsurface,3\n";
    try s.stage.changeShell(a, s.stage.info.shells[1], 0);
    try std.testing.expectEqualStrings("Pair:3", try translate.expand(a, "%property[currentghost.scope(0).name]:%property[currentghost.scope(0).seriko.defaultsurface]", try s.variables(a, false, null)));
}

test "resident properties follow checked Explorer packages into another group during refresh" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    try tmp.dir.createDirPath(io, "ghost/away/ghost/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/away/ghost/master/descript.txt", .data = "name,Away\n" });
    try s.stage.refresh(null, .{ .items = &.{} });
    const before = s.stage.info.installed[0].path;
    var draft: @import("explorer/profile.zig").Data = .{ .results = &.{.{ .path = before, .status = .checked, .time = 1234567 }} };
    _ = try s.handle(a, .{ .signal = &.{ .kind = .update_results, .updates = draft.results } });
    const inode: u64 = @bitCast((try tmp.dir.statFile(io, before, .{})).inode);
    const moved = try @import("explorer/files.zig").move(io, a, fixture.bridge.config.base, .ghost, before, inode, "Summer");
    try draft.rekey(a, before, moved);
    {
        var packet = Arena.init(std.testing.allocator);
        defer packet.deinit();
        const temp = packet.allocator();
        const notice = relay.Notice{ .kind = .refresh, .result = .{ .items = &.{} }, .updates = draft.results };
        const event = try relay.decode(relay.Notice, temp, try relay.encode(temp, notice));
        _ = try s.handle(temp, .{ .signal = &event });
    }
    try std.testing.expectEqualStrings(moved, s.stage.info.installed[0].path);
    try std.testing.expectEqualStrings("checked:1234567", try translate.expand(a, "%property[ghostlist(Away).update_result]:%property[ghostlist.index(0).update_time]", try s.variables(a, false, null)));
}

test "resident properties replace same-named peers and preserve private values across supervisor bursts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    for ([_]Bytes{ "/old", "/new" }) |root| {
        var scratch = Arena.init(std.testing.allocator);
        defer scratch.deinit();
        const temp = scratch.allocator();
        const msg: relay.Notice = .{
            .kind = .peers,
            .others = &.{"Same\x010\x0110"},
            .active = &.{.{ .name = "Pair", .sakura = "Same", .path = root, .username = "Friend" }},
        };
        const peers = try relay.decode(relay.Notice, temp, try relay.encode(temp, msg));
        _ = try s.handle(temp, .{ .signal = &peers });
        _ = try s.handle(temp, .{ .signal = &.{ .kind = .update_results, .updates = &.{.{ .path = try temp.dupe(u8, root), .status = .checked, .time = 500 }} } });
    }
    const line = "%property[activeghostlist.index(1).path]/%property[activeghostlist(Same).username]/%property[activeghostlist(/new).update_time]";
    try std.testing.expectEqualStrings("/new/Friend/500", try translate.expand(a, line, try s.variables(a, false, null)));
    const external = "%property[activeghostlist(Same).username]/%property[currentghost.ext.no]";
    try std.testing.expectEqualStrings(external, try translate.expand(a, external, try s.variables(a, true, null)));
    try s.play(a, .{ .id = "OnTalk", .notranslate = true }, line, .replace, 0);
    try std.testing.expect(s.talk == null);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "choice wrapping moves scaled vertical targets and sends the whole title through SHIORI selection" {
    const Peer = struct {
        received_title: bool = false,

        fn call(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID") orelse return error.MissingEvent;
            if (is(id, "OnChoiceSelectEx")) {
                try std.testing.expectEqualStrings("ij", msg.get("Reference0").?);
                try std.testing.expectEqualStrings("go", msg.get("Reference1").?);
                try std.testing.expectEqualStrings("extra", msg.get("Reference2").?);
                self.received_title = true;
            } else if (is(id, "OnChoiceSelect")) {
                try std.testing.expect(self.received_title);
                try std.testing.expectEqualStrings("go", msg.get("Reference0").?);
                return "SHIORI/3.0 200 OK\r\nValue: chosen\r\n\r\n";
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var peer: Peer = .{};
    s.client = .{ .charset = "UTF-8", .context = &peer, .call = Peer.call };
    try tmp.dir.createDirPath(io, "paper");
    try tmp.dir.writeFile(io, .{ .sub_path = "paper/descript.txt", .data =
        \\use_self_alpha,1
        \\vertical,1
        \\origin.x,70
        \\origin.y,8
        \\font.height,16
        \\wordwrappoint.y,44
    });
    const paper = try @import("surface/model.zig").Bitmap.init(a, 100, 80);
    @memset(paper.pixels, .{ .r = 255, .g = 255, .b = 255, .a = 255 });
    try tmp.dir.writeFile(io, .{ .sub_path = "paper/balloons0.png", .data = try @import("surface/image.zig").encode(a, paper) });
    try s.stage.changeBalloon(.{ .name = "Paper", .path = try tmp.dir.realPathFileAlloc(io, "paper", a) });
    s.stage.display.balloon_scale = 150;
    try s.stage.start("\\_a[OnRead]i\\_a\\q[ij,go,extra]\\*", false, 0);
    try s.advance(0);
    try s.stage.publish(&s.properties, null, 0, &.{});
    var snapshot = fixture.bridge.take() orelse return error.MissingFrame;
    defer snapshot.memory.deinit();
    var renderer: @import("scene.zig").Renderer = .{};
    defer renderer.deinit(gpa);
    const view = try renderer.draw(io, gpa, a, snapshot.scene);
    const id = t.WindowId{ .part = .balloon };
    // The anchor occupies the top cell of column one. The choice must
    // leave its second cell empty and fill [51,78) x [12,66) at 150%.
    const anchor = view.hit(id, .{ .x = 90, .y = 12 });
    try std.testing.expectEqual(0, anchor.label);
    try std.testing.expectEqual(null, view.hit(id, .{ .x = 78, .y = 42 }).label);
    try std.testing.expectEqual(null, view.hit(id, .{ .x = 50, .y = 12 }).label);
    try std.testing.expectEqual(1, view.hit(id, .{ .x = 51, .y = 12 }).label);
    try std.testing.expectEqual(null, view.hit(id, .{ .x = 77, .y = 66 }).label);
    const choice = view.hit(id, .{ .x = 77, .y = 65 });
    try std.testing.expectEqual(1, choice.label);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = anchor, .generation = snapshot.generation });
    try std.testing.expect(s.stage.player.link(0, 0).?.visited);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = choice, .generation = snapshot.generation });
    try s.advance(s.stage.player.due);
    try std.testing.expectEqualStrings("chosen", (try s.stage.player.actors(a))[0].text);
}

test "offline voice protects property-derived links across an embed and a continued public page" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const player = &s.stage.player;
    player.reading.enabled = true;
    s.username = try s.gpa.dupe(u8, "Private");
    const local = t.Event{ .id = "OnTalk", .notranslate = true };
    try s.play(a, local, "\\_q\\_a[hidden]%property[currentghost.username]\\_a", .replace, 0);
    try s.advance(player.due);
    try std.testing.expectEqualStrings("Private", player.link(0, 0).?.label);
    try std.testing.expectEqualStrings("", player.reading.pending.items);
    try std.testing.expect(player.link(0, 0).?.confidential);

    // A public link can enclose private text supplied by an embedded event.
    try s.play(a, local, "\\C\\_q\\_a[second]A\\![embed,OnInner]B\\_a\\q[Public,next]", .replace, 0);
    try std.testing.expectEqual(.embed, (try player.step(player.due)).?.directive.kind);
    try s.play(a, local, "%property[currentghost.username]", .embed, 1);
    try s.advance(player.due);
    try std.testing.expectEqualStrings("APrivateB", player.link(0, 1).?.label);
    try std.testing.expectEqualStrings("ABPublic", player.reading.pending.items);
    try std.testing.expect(player.link(0, 0).?.confidential and player.link(0, 1).?.confidential);
    try std.testing.expect(!player.link(0, 2).?.confidential);
}

test "script link palette freezes visited anchors after a valid release and isolates other scopes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const gpa = std.testing.allocator;
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    var renderer: @import("scene.zig").Renderer = .{};
    defer renderer.deinit(gpa);
    try stage.start("\\f[height,24]\\f[bold,true]\\f[anchor.font.color,100%,0%,0%]" ++
        "\\f[anchornotselectstyle,square]\\f[anchornotselectbrushcolor,#013]\\f[anchornotselectpencolor,green]\\f[anchornotselectmethod,copypen]" ++
        "\\f[anchorstyle,square]\\f[anchorcolor,#123]\\f[anchorpencolor,aqua]\\f[anchormethod,copypen]\\f[anchorfontcolor,default.cursor]" ++
        "\\f[anchorvisitedstyle,square]\\f[anchorvisitedcolor,#345]\\f[anchorvisitedpencolor,purple]\\f[anchorvisitedfontcolor,lime]\\f[anchorvisitedmethod,copypen]" ++
        "\\_a[OnRead]HHH\\f[anchornotselectfontcolor,yellow]HHH\\_a\\1\\_a[OnRead]HHH\\_a", false, 0);
    try session.advance(relay.time(session.io) + 10000);
    try stage.publish(&session.properties, null, 0, &.{});
    var initial = fixture.bridge.take() orelse return error.MissingFrame;
    defer initial.memory.deinit();
    const before = try renderer.draw(std.testing.io, gpa, a, initial.scene);
    const Pixel = @import("surface/model.zig").Pixel;
    const normal = before.frames[1].bitmap.?;
    const initial_ink = try a.dupe(Pixel, normal.pixels);
    const partner = try a.dupe(Pixel, before.frames[3].bitmap.?.pixels);
    try std.testing.expectEqual(Pixel{ .r = 0, .g = 128, .b = 0, .a = 255 }, normal.at(14, 14).*);
    try std.testing.expectEqual(Pixel{ .r = 0, .g = 17, .b = 51, .a = 255 }, normal.at(15, 15).*);
    try std.testing.expectEqual(Pixel{ .r = 255, .g = 254, .b = 248, .a = 255 }, before.frames[3].bitmap.?.at(14, 14).*);
    for (normal.pixels) |pixel| {
        if (std.meta.eql(pixel, Pixel{ .r = 255, .g = 255, .b = 0, .a = 255 })) break;
    } else return error.MissingInlineAnchorInk;
    const hit = before.hit(.{ .part = .balloon }, .{ .x = 15, .y = 15 });
    try std.testing.expectEqual(0, hit.label);
    var click: relay.Gesture = .{ .input = .{ .kind = .up }, .hit = hit, .generation = initial.generation - 1 };
    try session.gesture(a, click);
    try std.testing.expect(!stage.dirty);
    click.generation = initial.generation;
    try session.gesture(a, click);
    try stage.publish(&session.properties, null, 0, &.{});
    var visited = fixture.bridge.take() orelse return error.MissingVisitedFrame;
    defer visited.memory.deinit();
    stage.clear();
    const after = try renderer.draw(std.testing.io, gpa, a, visited.scene);
    const visited_ink = try a.dupe(Pixel, after.frames[1].bitmap.?.pixels);
    try std.testing.expectEqual(0, after.hit(.{ .part = .balloon }, .{ .x = 15, .y = 15 }).label);
    try std.testing.expectEqual(Pixel{ .r = 128, .g = 0, .b = 128, .a = 255 }, after.frames[1].bitmap.?.at(14, 14).*);
    try std.testing.expectEqual(Pixel{ .r = 51, .g = 68, .b = 85, .a = 255 }, after.frames[1].bitmap.?.at(15, 15).*);
    try std.testing.expectEqualSlices(Pixel, partner, after.frames[3].bitmap.?.pixels);
    var selected = visited.scene;
    const actors = try a.dupe(t.Actor, selected.actors);
    actors[0].selected = hit.label;
    selected.actors = actors;
    const hover = try renderer.draw(std.testing.io, gpa, a, selected);
    try std.testing.expectEqual(Pixel{ .r = 0, .g = 255, .b = 255, .a = 255 }, hover.frames[1].bitmap.?.at(14, 14).*);
    try std.testing.expectEqual(Pixel{ .r = 17, .g = 34, .b = 51, .a = 255 }, hover.frames[1].bitmap.?.at(15, 15).*);
    for ([_]struct { []const Pixel, Pixel }{
        .{ initial_ink, .{ .r = 255, .g = 0, .b = 0, .a = 255 } },
        .{ visited_ink, .{ .r = 0, .g = 255, .b = 0, .a = 255 } },
        .{ hover.frames[1].bitmap.?.pixels, .{ .r = 255, .g = 254, .b = 248, .a = 255 } },
    }) |case| {
        for (16..38) |y| {
            for (case[0][y * 320 + 16 .. y * 320 + 52]) |pixel| {
                if (std.meta.eql(pixel, case[1])) break;
            } else continue;
            break;
        } else return error.MissingAnchorInk;
    }
}

test "SERIKO script offsets reach live pixels and hit regions for held frames and whole binds until surface selection" {
    const testing = std.testing;
    const sm = @import("surface/model.zig");
    const image = @import("surface/image.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const red: sm.Pixel = .{ .r = 255, .g = 0, .b = 0, .a = 255 };
    const blue: sm.Pixel = .{ .r = 0, .g = 0, .b = 255, .a = 255 };
    const base = try sm.Bitmap.init(a, 6, 2);
    @memset(base.pixels, red);
    const dot = try sm.Bitmap.init(a, 1, 1);
    dot.pixels[0] = blue;
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "surface0.png", .data = try image.encode(a, base) });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "surface1.png", .data = try image.encode(a, dot) });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\animation2.interval,never
        \\animation2.pattern7,overlay,1,0,1,1
        \\animation2.collision0,1,1,2,2,Hand
        \\animation4.interval,bind
        \\animation4.pattern3,overlay,1,0,4,0
        \\animation4.pattern5,overlay,1,0,5,0
        \\animation4.collision0,4,0,6,1,Hat
        \\}
    });
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    fixture.ghost.alpha = "full";
    const session = &fixture.session;
    const stage = &session.stage;
    try stage.activate(a, 0);
    var renderer: @import("scene.zig").Renderer = .{};
    defer renderer.deinit(testing.allocator);

    try stage.start("\\i[2]\\![anim,offset,4,-2,1]\\![bind,Hat,Red,1]\\![anim,offset,2,3,-1]", false, 0);
    try session.advance(0);
    try stage.publish(&session.properties, null, 0, &.{});
    var shifted = fixture.bridge.take() orelse return error.MissingFrame;
    defer shifted.memory.deinit();
    const view = try renderer.draw(testing.io, testing.allocator, a, shifted.scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ red, red, red, red, blue, red, red, red, blue, blue, red, red }, view.frames[0].bitmap.?.pixels);
    try testing.expectEqualStrings("Hand", view.hit(.{}, .{ .x = 4, .y = 0 }).region.name);
    try testing.expectEqualStrings("Hat", view.hit(.{}, .{ .x = 3, .y = 1 }).region.name);

    // Change only the offset, keeping the exact same frame and bind IDs.
    try stage.start("\\![anim,offset,2,-1,-1]\\![anim,offset,4,broken,0]", false, 1);
    try session.advance(1);
    try stage.publish(&session.properties, null, 0, &.{});
    var moved = fixture.bridge.take() orelse return error.MissingFrame;
    defer moved.memory.deinit();
    const updated = try renderer.draw(testing.io, testing.allocator, a, moved.scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ blue, red, red, red, red, red, red, red, blue, blue, red, red }, updated.frames[0].bitmap.?.pixels);

    try stage.start("\\s[0]\\i[2]", false, 2);
    try session.advance(2);
    try stage.publish(&session.properties, null, 0, &.{});
    var restored = fixture.bridge.take() orelse return error.MissingFrame;
    defer restored.memory.deinit();
    const reset = try renderer.draw(testing.io, testing.allocator, a, restored.scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ red, red, red, red, blue, blue, red, blue, red, red, red, red }, reset.frames[0].bitmap.?.pixels);
}

test "SERIKO nested wardrobe offsets survive missing root tracks and invalid extents preserve a usable picture" {
    const testing = std.testing;
    const sm = @import("surface/model.zig");
    const image = @import("surface/image.zig");
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const red: sm.Pixel = .{ .r = 255, .g = 0, .b = 0, .a = 255 };
    const blue: sm.Pixel = .{ .r = 0, .g = 0, .b = 255, .a = 255 };
    const green: sm.Pixel = .{ .r = 0, .g = 255, .b = 0, .a = 255 };
    for ([_]sm.Pixel{ red, blue, green }, 0..) |color, id| {
        const bitmap = try sm.Bitmap.init(a, if (id == 0) 6 else 1, 1);
        @memset(bitmap.pixels, color);
        try tmp.dir.writeFile(testing.io, .{ .sub_path = try a.print("surface{d}.png", .{id}), .data = try image.encode(a, bitmap) });
    }
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\animation2.interval,never
        \\animation2.name,hand
        \\animation2.pattern0,overlay,1,0,1,0
        \\}
        \\surface1
        \\{
        \\animation2.interval,never
        \\animation2.pattern0,overlay,2,0,0,0
        \\animation4.interval,bind
        \\animation4.pattern0,overlay,2,0,1,0
        \\}
    });
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    fixture.ghost.alpha = "full";
    const session = &fixture.session;
    const stage = &session.stage;
    try stage.activate(a, 0);
    var renderer: @import("scene.zig").Renderer = .{};
    defer renderer.deinit(testing.allocator);

    // A cold renderer has no last good picture. Discard offsets, not the
    // selected frame and wardrobe, if composition exceeds the bitmap limit.
    try stage.start("\\![anim,offset,4,2,0]\\![bind,Hat,Red,1]\\i[hand]\\![anim,offset,hand,32768,0]", false, 0);
    try session.advance(0);
    try stage.publish(&session.properties, null, 0, &.{});
    var cold = fixture.bridge.take() orelse return error.MissingFrame;
    defer cold.memory.deinit();
    const initial = try renderer.draw(testing.io, testing.allocator, a, cold.scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ red, blue, green, red, red, red }, initial.frames[0].bitmap.?.pixels);

    try stage.start("\\![anim,offset,hand,1,0]", false, 1);
    try session.advance(1);
    try stage.publish(&session.properties, null, 0, &.{});
    var shifted = fixture.bridge.take() orelse return error.MissingFrame;
    defer shifted.memory.deinit();
    const good = try renderer.draw(testing.io, testing.allocator, a, shifted.scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ red, red, blue, red, red, green }, good.frames[0].bitmap.?.pixels);

    // Each delta is legal alone; the composed width is not.
    try stage.start("\\![anim,offset,4,20000,0]\\![anim,offset,hand,13000,0]", false, 2);
    try session.advance(2);
    try stage.publish(&session.properties, null, 0, &.{});
    var huge = fixture.bridge.take() orelse return error.MissingFrame;
    defer huge.memory.deinit();
    const retained = try renderer.draw(testing.io, testing.allocator, a, huge.scene);
    try testing.expectEqual(good.frames[0].bitmap_id, retained.frames[0].bitmap_id);
    try testing.expectEqualSlices(sm.Pixel, &.{ red, red, blue, red, red, green }, retained.frames[0].bitmap.?.pixels);

    try stage.start("\\s[0]\\![anim,offset,hand,1_0,0]", false, 3);
    try session.advance(3);
    try stage.publish(&session.properties, null, 0, &.{});
    var reset = fixture.bridge.take() orelse return error.MissingFrame;
    defer reset.memory.deinit();
    const restored = try renderer.draw(testing.io, testing.allocator, a, reset.scene);
    try testing.expectEqualSlices(sm.Pixel, &.{ red, blue, green, red, red, red }, restored.frames[0].bitmap.?.pixels);
}

test "SERIKO playback waits hold the script, pause retains the pose, clear cannot be resumed" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\animation6.interval,never
        \\animation6.name,1_0
        \\animation6.pattern0,overlay,1,0
        \\animation6.pattern1,overlay,2,60000
        \\animation10.interval,never
        \\animation10.pattern0,overlay,3,0
        \\}
    });
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    const motion = &stage.outfit.motion;
    try stage.activate(a, 0);
    try stage.start("\\i[1_0]\\![anim,pause,1_0]\\__w[animation,1_0]later", false, 0);
    try session.advance(0);
    try testing.expect(stage.player.busy and motion.running(0, "6"));
    try testing.expectEqual(null, motion.next());
    try testing.expectEqualStrings("", (try stage.player.actors(a))[0].text);
    try testing.expectEqual(0, (try motion.frames(a, 0))[0].pattern);
    try stage.start("\\![anim,resume,1_0]\\__w[animation,1_0]later", false, 1);
    try session.advance(1);
    const due = motion.next() orelse return error.MissingDeadline;
    try session.advance(due - 1);
    try testing.expectEqualStrings("", (try stage.player.actors(a))[0].text);
    try session.advance(due);
    try testing.expectEqualStrings("later", (try stage.player.actors(a))[0].text);
    try testing.expectEqual(1, (try motion.frames(a, 0))[0].pattern);

    try stage.start("\\i[1_0,wait]after", false, 2);
    try session.advance(2);
    try testing.expectEqualStrings("", (try stage.player.actors(a))[0].text);
    try session.advance(motion.next() orelse return error.MissingDeadline);
    try testing.expectEqualStrings("after", (try stage.player.actors(a))[0].text);
    try stage.start("\\i[6]\\![anim,pause,6]\\![anim,clear,1_0]\\![anim,resume,6]\\__w[animation,6]done", false, 3);
    try session.advance(3);
    try testing.expectEqualStrings("done", (try stage.player.actors(a))[0].text);
    try testing.expectEqual(0, (try motion.frames(a, 0)).len);
    try testing.expectEqual(null, motion.next());
    try stage.start("\\i[+10]\\i[4294967296]\\i[unknown,wait]\\i[006,wait]numeric", false, 4);
    try session.advance(4);
    try testing.expect(stage.player.busy and motion.running(0, "6"));
    try testing.expectEqual(1, (try motion.frames(a, 0)).len);
    try session.advance(motion.next() orelse return error.MissingDeadline);
    try testing.expectEqualStrings("numeric", (try stage.player.actors(a))[0].text);
}

test "SERIKO talk gates only lip-sync glyphs across quick text, page waits, interruption and script end" {
    const testing = std.testing;
    const Frame = @import("surface/model.zig").Frame;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\animation1.interval,talk,2
        \\animation1.pattern0,overlay,1,0
        \\animation2.interval,starttalk
        \\animation2.pattern0,overlay,2,0
        \\animation3.interval,endtalk
        \\animation3.pattern0,overlay,3,0
        \\}
    });
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    const motion = &stage.outfit.motion;
    try stage.activate(a, 0);
    try stage.start("\\![set,serikotalk,false]あい\\xうえ\\![set,serikotalk,true]お\\e", false, 0);
    try session.advance(0);
    try testing.expectEqualSlices(Frame, &.{.{ .animation = 2, .pattern = 0 }}, try motion.frames(a, 0));
    stage.player.advance(1);
    try session.advance(1);
    try testing.expectEqualSlices(Frame, &.{ .{ .animation = 2, .pattern = 0 }, .{ .animation = 3, .pattern = 0 } }, try motion.frames(a, 0));
    try stage.start("あ\\![set,serikotalk,false]いう\\![set,serikotalk,true]え", false, 2);
    try session.advance(2);
    try testing.expectEqual(1, (try motion.frames(a, 0))[0].animation);
    try stage.start("\\![anim,clear,1]\\![set,serikotalk,false]あい", false, 3);
    try session.advance(3);
    try testing.expectEqual(2, (try motion.frames(a, 0))[0].animation);
    try stage.start("\\Cうえ", false, 4);
    try session.advance(4);
    try testing.expectEqual(1, (try motion.frames(a, 0))[0].animation);
    try stage.start("\\![anim,clear,1]\\![set,serikotalk,false]\\x", false, 5);
    try session.advance(5);
    try stage.start("\\![set,serikotalk,false]あい", true, 6);
    try session.advance(6);
    try testing.expectEqual(1, (try motion.frames(a, 0))[0].animation);
}

test "resident Balloon fallback never advertises a replacement for an unsafe primary" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    try tmp.dir.createDirPath(io, "paper/balloons6.png");
    try tmp.dir.writeFile(io, .{ .sub_path = "paper/descript.txt", .data = "use_self_alpha,1\n" });
    const bg = try @import("surface/model.zig").Bitmap.init(a, 96, 96);
    @memset(bg.pixels, .{ .r = 42, .g = 0, .b = 0, .a = 255 });
    const png = try @import("surface/image.zig").encode(a, bg);
    try tmp.dir.writeFile(io, .{ .sub_path = "paper/balloons2.png", .data = png });
    try tmp.dir.writeFile(io, .{ .sub_path = "paper/balloons9.png", .data = png });
    try stage.changeBalloon(.{ .name = "Paper", .path = try tmp.dir.realPathFileAlloc(io, "paper", a) });
    try stage.start("\\b[6,--fallback=2]A\\1\\b[10,--fallback=8,--fallback=2]B", false, 0);
    try session.advance(0);
    try std.testing.expectEqual(null, stage.balloon_metrics.read(stage, 0, "num"));
    try std.testing.expectEqual(9, stage.balloon_metrics.read(stage, 1, "num").?);
    try std.testing.expectEqualStrings("balloon(1=8)", try session.status(a));
}

test "resident Balloon fallback resolves each pair in order and reports the artwork on screen" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    try tmp.dir.createDirPath(io, "paper");
    try tmp.dir.createDirPath(io, "night");
    try tmp.dir.writeFile(io, .{ .sub_path = "paper/descript.txt", .data = "use_self_alpha,1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "night/descript.txt", .data = "use_self_alpha,1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "paper/balloonp42def5s.txt", .data = "origin.x,31\n" });
    for ([_]Bytes{
        "paper/balloons0.png", "paper/balloons2.png",      "paper/balloonk4.png", "paper/balloonp42def5.png",
        "paper/balloonc6.png", "paper/balloonp42def9.png", "night/balloons8.png", "night/balloons10.png",
    }, [_]u32{ 100, 102, 104, 105, 106, 109, 208, 210 }) |name, width| {
        const bg = try @import("surface/model.zig").Bitmap.init(a, width, 96);
        @memset(bg.pixels, .{ .r = @intCast(width), .g = 0, .b = 0, .a = 255 });
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = try @import("surface/image.zig").encode(a, bg) });
    }
    const paper = t.Pack{ .name = "Paper", .path = try tmp.dir.realPathFileAlloc(io, "paper", a) };
    const night = t.Pack{ .name = "Night", .path = try tmp.dir.realPathFileAlloc(io, "night", a) };
    stage.info.balloons = &.{ paper, night };
    try stage.changeBalloon(paper);
    const request = "\\b[10,--fallback=6,--fallback=4,--fallback=2]";
    try stage.start(request ++ "A\\p[42]\\![set,balloonalign,right]" ++ request ++ "B\\_w[10]\\b[10,--fallback=8,--fallback=2]\\_w[10]\\b[10]\\_w[10]\\b[-1,--fallback=4]", false, 0);
    try session.advance(0);
    try stage.publish(&session.properties, null, 0, &.{});
    var first = fixture.bridge.take() orelse return error.MissingFrame;
    defer first.memory.deinit();
    const probe = "%property[currentghost.balloon.scope(0).num]:%property[currentghost.balloon.scope(42).num]";
    try std.testing.expectEqualStrings("2:5", try translate.expand(a, probe, try session.variables(a, false, null)));
    try std.testing.expectEqualStrings("31", try translate.expand(a, "%property[currentghost.balloon.scope(42).basepos.x]", try session.variables(a, false, null)));
    try std.testing.expectEqualStrings("talking,balloon(0=2/42=4)", try session.status(a));

    // Same primary, no new glyph: a new list must repaint and invalidate metrics.
    try session.advance(10);
    try stage.publish(&session.properties, null, 0, &.{});
    var second = fixture.bridge.take() orelse return error.MissingFrame;
    defer second.memory.deinit();
    var renderer: @import("scene.zig").Renderer = .{};
    defer renderer.deinit(gpa);
    const old = try renderer.draw(io, gpa, a, first.scene);
    try std.testing.expectEqual(102, old.frames[1].bitmap.?.width);
    try std.testing.expectEqual(105, old.frames[3].bitmap.?.at(0, 0).r);
    const current = try renderer.draw(io, gpa, a, second.scene);
    try std.testing.expectEqual(109, current.frames[3].bitmap.?.width);
    try std.testing.expectEqualStrings("2:9", try translate.expand(a, probe, try session.variables(a, false, null)));

    _ = try session.control(a, .{ .kind = .balloon, .value = "Night" });
    try std.testing.expectEqualStrings("10:10", try translate.expand(a, probe, try session.variables(a, false, null)));
    try stage.publish(&session.properties, null, 0, &.{});
    var switched = fixture.bridge.take() orelse return error.MissingFrame;
    defer switched.memory.deinit();
    try std.testing.expectEqual(210, (try renderer.draw(io, gpa, a, switched.scene)).frames[3].bitmap.?.width);
    try stage.changeBalloon(paper);
    try session.advance(20);
    try std.testing.expectEqualStrings("2:0", try translate.expand(a, probe, try session.variables(a, false, null)));
    try session.advance(30);
    try std.testing.expectEqualStrings("2:4294967295", try translate.expand(a, probe, try session.variables(a, false, null)));
    try stage.publish(&session.properties, null, 0, &.{});
    var hidden = fixture.bridge.take() orelse return error.MissingFrame;
    defer hidden.memory.deinit();
    try std.testing.expect((try renderer.draw(io, gpa, a, hidden.scene)).frames[3].bitmap == null);
    try session.property(a, .{ .kind = .set_property, .args = &.{ "set", "property", "currentghost.balloon.scope(0).num", "10" } }, 0);
    try std.testing.expectEqualStrings("0:4294967295", try translate.expand(a, probe, try session.variables(a, false, null)));
}

test "resident Balloon metrics follow sparse actors, directional artwork, independent zoom and resource changes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const io = std.testing.io;
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    try tmp.dir.createDirPath(io, "paper");
    try tmp.dir.createDirPath(io, "night");
    const paper: t.Pack = .{ .name = "Paper", .path = try tmp.dir.realPathFileAlloc(io, "paper", a) };
    const night: t.Pack = .{ .name = "Night", .path = try tmp.dir.realPathFileAlloc(io, "night", a) };
    stage.info.balloons = &.{ paper, night };
    try tmp.dir.writeFile(io, .{ .sub_path = "paper/descript.txt", .data =
        \\charset,UTF-8
        \\use_self_alpha,1
        \\validrect.left,6
        \\validrect.top,4
        \\validrect.right,-10
        \\validrect.bottom,-8
        \\origin.x,20
        \\origin.y,24
        \\font.height,18
        \\font.name,monospace
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "paper/balloonp42def3s.txt", .data = "origin.x,28\nfont.height,8\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "night/descript.txt", .data = "vertical,1\norigin.x,60\nvalidrect.left,10\nfont.height,8\n" });
    const Bitmap = @import("surface/model.zig").Bitmap;
    const image = @import("surface/image.zig");
    for ([_]Bytes{ "paper/balloons0.png", "paper/balloons2.png", "paper/balloonk2.png", "paper/balloonp42def3.png", "paper/balloonc5.png", "night/balloons0.png" }, [_]u32{ 120, 130, 140, 150, 160, 170 }) |file, width| {
        const bg = try Bitmap.init(a, width, 112);
        @memset(bg.pixels, .{ .r = 255, .g = 255, .b = 255, .a = 255 });
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = try image.encode(a, bg) });
    }
    _ = try session.control(a, .{ .kind = .balloon, .value = "Paper" });
    _ = try session.control(a, .{ .kind = .shell_scale, .number = 75 });
    _ = try session.control(a, .{ .kind = .balloon_scale, .number = 150 });
    try stage.start("\\0A\\p[42]\\b[2]\\![set,balloonalign,right]B", false, 0);
    _ = try stage.player.step(100);
    const vars = try session.variables(a, false, null);
    const root = "currentghost.balloon.";
    const actor = root ++ "scope(42).";
    const ev = (try session.properties.command(std.testing.allocator, a, .{ .kind = .get_property, .args = &.{
        "get",                    "property",                    "OnLayout",                       root ++ "count",                   root ++ "scope(0).count", actor ++ "count",     actor ++ "num",
        actor ++ "validwidth",    actor ++ "validwidth.initial", actor ++ "validheight",           actor ++ "validheight.initial",    actor ++ "basepos.x",     actor ++ "basepos.y", actor ++ "lines",
        actor ++ "lines.initial", root ++ "scope(1).num",        root ++ "scope(0).lines.initial", root ++ "scope(4294967296).count",
    } }, vars, session.dispatcher())).?;
    for (ev.refs, [_]?Bytes{ "2", "2", "3", "3", "201", "168", "150", "120", "42", "36", "10", "8", null, "4", null }) |actual, expected| {
        if (expected) |want| try std.testing.expectEqualStrings(want, actual orelse return error.MissingMetric) else try std.testing.expect(actual == null);
    }
    if (@import("builtin").os.tag == .linux) {
        try std.testing.expectEqualStrings("6", try translate.expand(a, "%property[" ++ actor ++ "char_width]", vars));
    }
    const probe = "%property[" ++ actor ++ "num]:%property[" ++ actor ++ "validwidth]:%property[" ++ actor ++ "lines.initial]";
    _ = try session.control(a, .{ .kind = .balloon_scale, .number = 100 });
    try stage.start("\\p[42]\\b[2]\\![set,balloonalign,left]C", false, 200);
    _ = try stage.player.step(300);
    try std.testing.expectEqualStrings("2:124:4", try translate.expand(a, probe, try session.variables(a, false, null)));
    try stage.start("\\p[42]\\b[2]\\![set,balloonalign,none]D", false, 400);
    _ = try stage.player.step(500);
    fixture.bridge.balloon_sides[1].store(.right, .monotonic);
    try std.testing.expectEqualStrings("3:134:8", try translate.expand(a, probe, try session.variables(a, false, null)));
    fixture.bridge.balloon_sides[1].store(.left, .monotonic);
    try std.testing.expectEqualStrings("2:124:4", try translate.expand(a, probe, try session.variables(a, false, null)));
    _ = try session.control(a, .{ .kind = .balloon, .value = "Night" });
    try std.testing.expectEqualStrings("0:160:5", try translate.expand(a, probe, try session.variables(a, false, null)));
    try stage.player.setBalloon(42, -1);
    try std.testing.expectEqualStrings("4294967295", try translate.expand(a, "%property[" ++ actor ++ "num]", try session.variables(a, false, null)));
}

test "speech foreground choices survive restart for the invoking Ghost alone" {
    const personal = @import("settings/personal.zig");
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const base = fixture.bridge.config.base;
    for ([_]Bytes{ "except_updates", "lower" }) |value| {
        try fixture.session.gesture(a, .{ .input = .{ .kind = .tick }, .control = .{ .kind = .talk_window, .scope = 1, .value = value } });
        const notice = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
        try personal.remember(io, a, base, fixture.ghost.root, notice.personal.?, notice.display_revision.?);
    }
    fixture.bridge.config.personal = try personal.load(io, a, base, fixture.ghost.root, .{ .topmost = 2 });
    var reopened = try Stage.init(&fixture.bridge, &fixture.ghost);
    defer reopened.deinit();
    try std.testing.expectEqual(.except_updates, reopened.talk_window.raise);
    try std.testing.expect(reopened.talk_window.lower);
    const other = try personal.load(io, a, base, "other", .{});
    try std.testing.expectEqual(.never, other.talk_window.raise);
    try std.testing.expect(!other.talk_window.lower);
}

test "speech foreground follows visible dialogue through updates, nested speech, interruption and topmost" {
    const Desktop = @import("desktop.zig").Desktop;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    const stage = &s.stage;
    var jobs: [8]relay.Job = undefined;
    f.bridge.jobs = .initBuffer(&jobs);
    defer f.bridge.finish();
    var ui = Desktop.init(&f.bridge, .{ .name = "Test", .path = f.ghost.root });
    defer ui.deinit();
    const check = struct {
        fn frame(session: *Session, desktop: *Desktop, expected: ?t.SpeechOrder, supported: bool) !void {
            try session.advance(session.stage.player.due);
            try session.stage.publish(&session.properties, null, 0, &.{});
            const update = try Desktop.update(desktop, .{ .kind = .tick, .area = .{ .w = 800, .h = 600 }, .can_restack = supported });
            try std.testing.expectEqual(expected, update.speech_order);
            try std.testing.expect(!update.activate);
        }
    }.frame;
    stage.talk_window = .{ .raise = .except_updates, .lower = true };
    var peer = AppearancePeer{ .turns = &.{
        .{ .id = "OnUpdateBegin" },
        .{ .id = "OnUpdateReady", .reply = "\\![embed,OnDetails]" },
        .{ .id = "OnDetails", .reply = "Updating" },
        .{ .id = "OnTalk", .reply = "\\1Hi\\_w[20]\\![embed,OnMore]\\_w[20]!" },
        .{ .id = "OnMore", .reply = "\\0More" },
    } };
    peer.attach(s);
    _ = try s.send(a, .{ .id = "OnUpdateBegin", .update_started = true });
    try check(s, &ui, null, true);
    _ = try s.send(a, .{ .id = "OnUpdateReady", .update_talk = true });
    try check(s, &ui, null, true);
    try std.testing.expect(stage.player.hasBalloon());
    _ = try s.send(a, .{ .id = "OnTalk" });
    try check(s, &ui, .front, true);
    try check(s, &ui, null, true);
    try std.testing.expectEqual(0, peer.turns.len);
    try s.interrupt(a);
    try check(s, &ui, .back, true);
    try check(s, &ui, null, true);

    stage.talk_window.raise = .always;
    try s.play(a, .{ .id = "OnUpdateResult", .update_talk = true }, "Done", .replace, 0);
    try check(s, &ui, .front, true);
    try std.testing.expect(!stage.player.busy);
    _ = try s.control(a, .{ .kind = .topmost });
    try check(s, &ui, null, true);
    try s.interrupt(a);
    try check(s, &ui, null, true);
    try stage.start("Pinned", false, 0);
    try check(s, &ui, null, true);
    _ = try s.control(a, .{ .kind = .topmost });
    try s.interrupt(a);
    try check(s, &ui, null, true);

    try stage.start("\\b[-1]Hidden", false, 0);
    try check(s, &ui, null, true);
    // A page wait has a rendered balloon even if it has no text or links.
    try stage.start("\\x", false, 0);
    try check(s, &ui, .front, true);
    try s.interrupt(a);
    try check(s, &ui, .back, true);
    try stage.start("No restacking", false, 0);
    try check(s, &ui, null, false);
    try s.interrupt(a);
    try check(s, &ui, null, false);
    stage.talk_window.raise = .never;
    try stage.start("Stay behind", false, 0);
    try check(s, &ui, null, true);
    try s.interrupt(a);
    try check(s, &ui, .back, true);
}

test "speech foreground keeps the owner of retained dialogue through silent continuations and delayed unlock" {
    const Desktop = @import("desktop.zig").Desktop;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    var jobs: [8]relay.Job = undefined;
    f.bridge.jobs = .initBuffer(&jobs);
    defer f.bridge.finish();
    var ui = Desktop.init(&f.bridge, .{ .name = "Test", .path = f.ghost.root });
    defer ui.deinit();
    const s = &f.session;
    const stage = &s.stage;
    const tick: t.Input = .{ .kind = .tick, .area = .{ .w = 800, .h = 600 } };
    const Turn = struct { Bytes, bool, ?t.SpeechOrder };
    for ([_]Turn{
        .{ "Updating", true, null },
        .{ "\\C\\e", false, null },
        .{ "\\C\\![lock,balloonrepaint,manual] done", true, null },
        .{ "\\C\\![unlock,balloonrepaint]\\e", false, null },
        .{ "\\C\\1\\b[-1]Hidden", false, null },
        .{ "\\C\\0Ready", false, .front },
        .{ "\\C\\1\\b[0]Later", false, .front },
        .{ "\\C\\1\\c", false, null },
        // The older ordinary token is new to the screen, even when a
        // newer updater balloon stays visible. Neither should replay.
        .{ "\\0\\b[-1]Hello", false, null },
        .{ "\\C\\1Updating", true, null },
        .{ "\\C\\0\\b[0]", false, .front },
        .{ "\\C\\e", false, null },
        .{ "\\C\\0\\b[-1]", false, null },
        .{ "\\C\\0\\b[0]", false, null },
        .{ "\\C\\1\\c", false, null },
        // Actor slots are append-only but rendering sorts by scope ID.
        .{ "\\p[42]\\b[-1]Earlier", false, null },
        .{ "\\C\\p[3]Checking", true, null },
        .{ "\\C\\p[42]\\b[0]", false, .front },
        .{ "\\C\\p[3]\\c", false, null },
        // Both scopes share the ordinary utterance. The updater replaces
        // the visible scope as it reveals the other, in both slot orders.
        .{ "\\_q\\0A\\1\\b[-1]B", false, .front },
        .{ "\\C\\_q\\0Update\\1\\b[0]", true, null },
        .{ "\\_q\\1A\\0\\b[-1]B", false, .front },
        .{ "\\C\\_q\\1Update\\0\\b[0]", true, null },
        // The hidden owner must survive a separate intervening frame too.
        .{ "\\_q\\0A\\1\\b[-1]B", false, .front },
        .{ "\\C\\0Update", true, null },
        .{ "\\C\\1\\b[0]", false, null },
        .{ "\\C\\1\\b[-1]Fresh", false, null },
        .{ "\\C\\0Progress\\1\\b[0]", true, .front },
        .{ "\\C\\e", false, null },
    }) |turn| {
        stage.talk_window.raise = .except_updates;
        try s.play(a, .{ .id = if (turn[1]) "OnUpdateReady" else "OnTalk", .update_talk = turn[1] }, turn[0], .replace, 0);
        try s.advance(stage.player.due);
        try stage.publish(&s.properties, null, 0, &.{});
        try std.testing.expectEqual(turn[2], (try Desktop.update(&ui, tick)).speech_order);
    }
    stage.talk_window.raise = .always;
    for ([_]struct { Bytes, ?t.SpeechOrder }{
        .{ "Ordinary", .front },
        .{ "\\C\\e", null },
        .{ "\\C\\e", null },
        .{ "\\C\\![lock,balloonrepaint,manual] more", null },
        .{ "\\C\\![unlock,balloonrepaint]\\e", .front },
        .{ "\\C\\![lock,balloonrepaint,manual]", null },
        .{ "\\C\\![unlock,balloonrepaint]\\e", null },
        .{ "\\C!", .front },
    }) |turn| {
        try s.play(a, .{ .id = "OnTalk" }, turn[0], .replace, 0);
        try s.advance(stage.player.due);
        try stage.publish(&s.properties, null, 0, &.{});
        try std.testing.expectEqual(turn[1], (try Desktop.update(&ui, tick)).speech_order);
    }
    try std.testing.expectEqualStrings("Ordinary more!", (try stage.player.actors(a))[0].text);

    // Reload replaces Player but not the native window's presentation history.
    const io = std.testing.io;
    try tmp.dir.createDirPath(io, "ghost/master");
    f.ghost.master = try tmp.dir.realPathFileAlloc(io, "ghost/master", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/descript.txt", .data = "name,Test\nsakura.name,A\n" });
    for ([_]Bytes{ "\\p[42]First", "\\p[3]Second" }) |script| {
        try stage.reread(a, .all, .{ .ghost = .{ .synthesis = false } }, 0);
        try s.play(a, .{ .id = "OnTalk" }, script, .replace, 0);
        try s.advance(stage.player.due);
        try stage.publish(&s.properties, null, 0, &.{});
        try std.testing.expectEqual(@as(?t.SpeechOrder, .front), (try Desktop.update(&ui, tick)).speech_order);
    }
}

test "resident Balloon captions yield independently to SSTP and update traffic" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const player = &session.stage.player;
    try player.start("\\![set,balloonmarker,local]\\![set,balloonnum,file,2,3]A", false, 0);
    _ = try player.step(0);
    _ = try session.handle(a, .{ .frame = .{ .kind = .script_untranslated, .payload = "B" } });
    _ = try player.step(player.due);
    const incoming = (try player.actors(a))[0];
    try std.testing.expect(incoming.balloon_sender == null);
    try std.testing.expectEqualStrings("file 2/3", incoming.balloon_number.?);
    try player.start("\\![set,balloonmarker,second]C", false, 10);
    _ = try player.step(10);
    _ = try session.send(a, .{ .id = "OnUpdateBegin", .external = true, .update_started = true });
    const updated = (try player.actors(a))[0];
    try std.testing.expectEqualStrings("second", updated.balloon_sender.?);
    try std.testing.expect(updated.balloon_number == null);
}

test "idle Balloon frame loses its marker on silent SSTP and counter on the owner's update notice" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    for ([_]Bytes{ "OnUpdateBegin", "OnUpdateOtherBegin" }) |id| {
        try stage.start("\\![set,balloonmarker,Mail]\\![set,balloonnum,file,1,5]A", false, 0);
        try session.advance(0);
        try std.testing.expect(!stage.player.busy);
        try stage.publish(&session.properties, null, 0, &.{});
        var original = fixture.bridge.take() orelse return error.MissingFrame;
        defer original.memory.deinit();
        try std.testing.expectEqualStrings("Mail", original.scene.actors[0].balloon_sender.?);

        // A local raise and an incoming event can both spell the updater's
        // ID, but neither originates from a confirmed update job.
        try session.issue(a, .{ .kind = .raise, .id = id }, false, 0);
        const request = try std.fmt.allocPrint(a, "GET SHIORI/3.0\r\nSenderType: external,sstp\r\nUpdateStarted: true\r\nID: {s}\r\n\r\n", .{id});
        const response = try session.handle(a, .{ .frame = .{ .kind = .request, .payload = request } });
        try std.testing.expect(std.mem.startsWith(u8, response, "SHIORI/3.0 204"));
        try session.advance(1);
        try stage.publish(&session.properties, null, 0, &.{});
        var after_sstp = fixture.bridge.take() orelse return error.MissingSstpRedraw;
        defer after_sstp.memory.deinit();
        try std.testing.expect(after_sstp.scene.actors[0].balloon_sender == null);
        try std.testing.expectEqualStrings("file 1/5", after_sstp.scene.actors[0].balloon_number.?);

        const bytes = try relay.encode(a, relay.Notice{
            .kind = .event,
            .event = .{ .id = id, .external = true, .update_started = true },
        });
        const notice = try relay.decode(relay.Notice, a, bytes);
        _ = try session.handle(a, .{ .signal = &notice });
        try session.advance(2);
        try stage.publish(&session.properties, null, 0, &.{});
        var after_update = fixture.bridge.take() orelse return error.MissingUpdateRedraw;
        defer after_update.memory.deinit();
        try std.testing.expect(after_update.scene.actors[0].balloon_number == null);
        try std.testing.expectEqualStrings("A", after_update.scene.actors[0].text);
    }
}

test "resident Balloon num follows the active editor without un-hiding other scopes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    const probe = "%property[currentghost.balloon.scope(0).num]:%property[currentghost.balloon.scope(1).num]";
    try stage.start("\\1\\b[-1]\\0\\b[-1]\\![open,inputbox,test]", false, 0);
    try session.advance(0);
    try stage.publish(&session.properties, null, 0, &.{});
    var editor = fixture.bridge.take() orelse return error.MissingFrame;
    defer editor.memory.deinit();
    try std.testing.expect(editor.input);
    try std.testing.expectEqual(0, editor.scene.actors[0].balloon);
    try std.testing.expectEqualStrings("0:4294967295", try translate.expand(a, probe, try session.variables(a, false, null)));
    _ = try session.control(a, .{ .kind = .close_input, .value = "test" });
    try std.testing.expectEqualStrings("4294967295:4294967295", try translate.expand(a, probe, try session.variables(a, false, null)));
    try stage.start("\\b[2]\\![open,inputbox,next]", false, 1);
    try session.advance(1);
    try std.testing.expectEqualStrings("2:4294967295", try translate.expand(a, probe, try session.variables(a, false, null)));
}

test "BIFF startup never binds path-only grants to the current resident" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const config = try std.json.Stringify.valueAlloc(a, .{ .provider = "local", .accounts = .{
        .{ .ghost = fixture.ghost.root, .name = "Private", .id = "box" },
    } }, .{});
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = ".yassp-biff.json", .data = config });
    var trace = InventoryTrace{ .arena = a };
    fixture.session.client.context = &trace;
    fixture.session.client.call = InventoryTrace.capture;
    try fixture.session.startup();
    try trace.expect("configuredbiffname", &.{});
}

fn testBiffConfig(a: Allocator, g: *const Ghost, provider: Bytes, accounts: []const struct { Bytes, Bytes }) !Bytes {
    const owner = try profile_data.Owner.current(std.testing.io, g);
    const entries = try a.alloc(struct { ghost: Bytes, ghost_name: Bytes, owner: profile_data.Owner, name: Bytes, id: Bytes }, accounts.len);
    for (entries, accounts) |*entry, account| {
        entry.* = .{ .ghost = g.root, .ghost_name = g.name, .owner = owner, .name = account[0], .id = account[1] };
    }
    return std.json.Stringify.valueAlloc(a, .{ .provider = provider, .accounts = entries }, .{});
}

test "BIFF menu rechecks the selected grant and keeps delayed All replies confidential" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const io = std.testing.io;
    const config = try testBiffConfig(a, &fixture.ghost, "local", &.{ .{ "A", "one" }, .{ "B", "two" } });
    try tmp.dir.writeFile(io, .{ .sub_path = ".yassp-biff.json", .data = config });
    try tmp.dir.writeFile(io, .{ .sub_path = ".yassp-biff-local.one.json", .data = "{\"count\":3,\"bytes\":7,\"new\":0}" });
    const Receiver = struct {
        calls: usize = 0,

        fn exchange(ctx: *anyopaque, arena: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const sequence = [_]struct { Bytes, Bytes, ?Bytes }{
                .{ "OnBIFFBegin", "B", null },
                .{ "OnBIFFFailure", "B", "unavailable" },
                .{ "OnBIFFBegin", "A", null },
                .{ "OnBIFFComplete", "A", "3" },
                .{ "OnBIFFBegin", "B", null },
                .{ "OnBIFFFailure", "B", "unavailable" },
            };
            try std.testing.expect(self.calls < sequence.len);
            const id, const name, const count = sequence[self.calls];
            const msg = try @import("protocol.zig").parse(arena, frame);
            try std.testing.expectEqualStrings(id, msg.get("ID").?);
            try std.testing.expectEqualStrings("external", msg.get("SecurityLevel").?);
            try std.testing.expectEqualStrings(name, msg.get("Reference2").?);
            try std.testing.expectEqualDeep(count, msg.get("Reference0"));
            try std.testing.expect(msg.get("Reference4") == null);
            self.calls += 1;
            if (self.calls == 3) return "SHIORI/3.0 200 OK\r\nValue: private\\![biff]\\![raiseother,Peer,OnSecret,A]\r\nReference0: Peer\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    const lifecycle_client = s.client;
    var receiver: Receiver = .{};
    s.client = .{ .charset = "UTF-8", .context = &receiver, .call = Receiver.exchange };
    s.stage.info.others = &.{"Peer"};
    s.stage.ghost_menu = false;
    s.placed_scopes = s.stage.player.count;
    for (0..6) |step| {
        try s.openMenu(a, .{}, 0);
        var frame = fixture.bridge.take() orelse return error.MissingSnapshot;
        defer frame.memory.deinit();
        try std.testing.expectEqualDeep(@as([]const Bytes, &.{ "A", "B" }), frame.mail.names);
        var cmd = t.Control{ .kind = .check_biff, .number = frame.mail.serial, .value = "B" };
        switch (step) {
            0 => {
                try tmp.dir.deleteFile(io, ".yassp-biff.json");
                try s.userControl(a, cmd);
                try tmp.dir.writeFile(io, .{ .sub_path = ".yassp-biff.json", .data = config });
            },
            1 => {
                const rebound = try std.mem.replaceOwned(u8, a, config, "two", "one");
                try tmp.dir.writeFile(io, .{ .sub_path = ".yassp-biff.json", .data = rebound });
                try s.userControl(a, cmd);
                try tmp.dir.writeFile(io, .{ .sub_path = ".yassp-biff.json", .data = config });
            },
            2 => {
                cmd.scope = 1;
                try s.userControl(a, cmd);
                cmd.scope = 0;
                try std.testing.expectEqual(0, receiver.calls);
                try s.userControl(a, cmd);
                try s.userControl(a, cmd);
                try std.testing.expectEqual(2, receiver.calls);
            },
            3 => {
                cmd.value = "";
                try s.stage.start("unrelated", true, 0);
                try s.gesture(a, .{ .input = .{ .kind = .tick }, .control = cmd });
                try s.advance(s.stage.player.due);
                try std.testing.expectEqualStrings("private", (try s.stage.player.actors(a))[0].text);
                try std.testing.expectEqual(3, receiver.calls);
                try s.resumeBiff(a, s.stage.player.due + 1000);
                try std.testing.expectEqual(6, receiver.calls);
                try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
            },
            4 => {
                const receiver_client = s.client;
                s.client = lifecycle_client;
                try s.close(a, .{ .kind = .switch_ghost, .cache_enabled = true, .destination = .{ .name = "Other", .sakura = "B", .path = "/other" } });
                try s.park(a);
                try s.notice(a, .{ .kind = .cache_restore });
                s.client = receiver_client;
                try s.userControl(a, cmd);
                try std.testing.expectEqual(6, receiver.calls);
            },
            5 => {
                s.setDialogueMode(.passive, 0);
                s.setDialogueMode(.normal, 1);
                try s.userControl(a, cmd);
                try std.testing.expectEqual(6, receiver.calls);
            },
            else => unreachable,
        }
    }
}

test "BIFF menu rejects an unbound native action without notifying an unauthorized Ghost" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    session.client.call = struct {
        fn unexpected(_: *anyopaque, _: Allocator, _: Bytes) !Bytes {
            return error.UnexpectedMailDisclosure;
        }
    }.unexpected;
    try session.gesture(a, .{ .input = .{ .kind = .tick }, .control = .{ .kind = .check_biff, .value = "Private" } });
}

test "local messenger opens only from a local command or user action, never with guest-provided input" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const script = "\\![open,messenger]";
    try session.stage.start(script, true, 0);
    try session.advance(0);
    try session.restricted(a, script, false, 0, false);
    try session.stage.start("\\![open,messenger,Peer,secret]", false, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));

    try session.stage.start(script, false, 0);
    try session.advance(0);
    const notice = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.open_messenger, notice.kind);
    try std.testing.expect(notice.event == null and notice.target.len == 0);
    fixture.bridge.config.headless = true;
    try session.userControl(a, .{ .kind = .messenger });
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try std.testing.expectError(error.GhostStopped, fixture.bridge.queueMessenger(.{ .serial = 1, .body = "test" }));
}

test "local messenger deferred peer playback runs serially and cannot open a local window" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    fixture.bridge.jobs = .initBuffer(&.{});
    session.listen_talk = .before;
    session.client.call = struct {
        fn exchange(_: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            if (std.mem.find(u8, raw, "ID: OnTranslate\r\n") != null) return "SHIORI/3.0 204 No Content\r\n\r\n";
            try std.testing.expect(std.mem.find(u8, raw, "ID: OnOtherGhostTalk\r\n") != null);
            try std.testing.expect(std.mem.find(u8, raw, "SecurityLevel: external\r\n") != null);
            return "SHIORI/3.0 200 OK\r\nValue: peer\\![open,messenger]\r\n\r\n";
        }
    }.exchange;
    try fixture.bridge.queueMessenger(.{ .serial = 8, .body = "private" });
    const item = fixture.bridge.next().?.messenger;
    const msg: relay.Notice = .{ .kind = .talk_before, .event = .{ .id = "OnOtherGhostTalk", .external = true } };
    try std.testing.expect(try fixture.bridge.deferForMessenger(&msg, try relay.encode(a, msg)));
    fixture.bridge.releaseMessenger(item);
    try session.deferredNotice(a, fixture.bridge.next().?.deferred);
    try session.advance(session.stage.player.due);
    try std.testing.expectEqualStrings("peer", (try session.stage.player.actors(a))[0].text);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "local messenger gets private SHIORI 3 and CP932 legacy replies without playing scripts, notifying peers or retaining input" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const Peer = struct {
        count: u8 = 0,

        fn exchange(ctx: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.count += 1;
            try std.testing.expect(std.mem.find(u8, raw, "SecurityLevel: external\r\n") != null);
            switch (self.count) {
                1 => {
                    try std.testing.expect(std.mem.startsWith(u8, raw, "GET SHIORI/3.0\r\n"));
                    try std.testing.expect(std.mem.find(u8, raw, "ID: OnCommunicate\r\nReference0: user\r\nReference1: 秘密\\![open,messenger]\r\n\r\n") != null);
                    return "SHIORI/3.0 200 OK\r\nSecurityLevel: local\r\nValueNotify: \\![raiseother,Peer,OnPrivate]\r\nReference0: Peer\r\nValue: \\0こんにちは\\n\\_u[33]\\![raise,OnSecret]\\![open,messenger]\\eHidden\r\n\r\n";
                },
                2 => {
                    try std.testing.expect(std.mem.startsWith(u8, raw, "GET Sentence SHIORI/2.4\r\n"));
                    try std.testing.expect(std.mem.find(u8, raw, "Sender: user\r\n") != null);
                    try std.testing.expect(std.mem.find(u8, raw, "Sentence: \x82\xa0\r\n\r\n") != null);
                    return "SHIORI/2.4 310 Communicate\r\nSentence: \\h\x82\xa2\\e\r\nTo: Peer\r\n\r\n";
                },
                3 => return "SHIORI/2.4 204 No Content\r\n\r\n",
                else => return error.UnexpectedShioriRequest,
            }
        }
    };
    var peer: Peer = .{};
    session.client = .{ .charset = "UTF-8", .context = &peer, .call = Peer.exchange };
    session.stage.info.others = &.{"Peer"};
    try session.stage.start("ongoing", false, 0);
    try session.advance(0);
    const generation = session.stage.generation;
    fixture.bridge.jobs = .initBuffer(&.{});
    try std.testing.expectError(error.InvalidMessage, fixture.bridge.queueMessenger(.{ .serial = 1, .body = " " }));
    for ([_]Bytes{ "秘密\\![open,messenger]", "¥e", "あ", "silent", "expired" }, 0..) |body, i| {
        if (i == 1) {
            session.client.legacy = "2.4";
            session.client.charset = "CP932";
        }
        const serial = i + 2;
        try fixture.bridge.queueMessenger(.{ .serial = serial, .body = body });
        const item = (fixture.bridge.next() orelse return error.MissingMessage).messenger;
        try session.deliverMessage(a, item, if (i == 4) item.expires else item.expires - 1);
        const reply = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
        try std.testing.expectEqual(.messenger_reply, reply.kind);
        try std.testing.expectEqual(serial, reply.chat_reply.?.serial);
        const expected = [_]?Bytes{ "こんにちは\n!", null, "い", "", null };
        try std.testing.expectEqualDeep(expected[i], reply.chat_reply.?.text);
    }
    try session.advance(session.stage.player.due);
    try std.testing.expectEqual(3, peer.count);
    try std.testing.expectEqual(generation, session.stage.generation);
    try std.testing.expectEqualStrings("ongoing", (try session.stage.player.actors(a))[0].text);
    try std.testing.expect(session.talk == null and !session.stage.prompt.active());
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "resident feed commands reject external playback and keep BIFF replies inside the requesting Ghost" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const io = std.testing.io;
    const config = try testBiffConfig(a, &fixture.ghost, "desktop", &.{.{ "Work", "box" }});
    try tmp.dir.writeFile(io, .{ .sub_path = ".yassp-biff.json", .data = config });
    try tmp.dir.writeFile(io, .{ .sub_path = ".yassp-biff-desktop.box.json", .data = "{\"count\":3,\"bytes\":7,\"new\":1}" });
    const Receiver = struct {
        calls: usize = 0,
        fn exchange(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, frame, "ID: OnTranslate\r\n") != null) return "SHIORI/3.0 204 No Content\r\n\r\n";
            self.calls += 1;
            try std.testing.expect(std.mem.find(u8, frame, "SecurityLevel: external\r\n") != null);
            try std.testing.expect(std.mem.find(u8, frame, "Reference2: Work\r\n") != null);
            if (self.calls == 1) {
                try std.testing.expect(std.mem.find(u8, frame, "ID: OnBIFFBegin\r\n") != null);
                return "SHIORI/3.0 204 No Content\r\n\r\n";
            }
            try std.testing.expect(std.mem.find(u8, frame, "ID: OnBIFFComplete\r\n") != null);
            return "SHIORI/3.0 200 OK\r\nValue: private\\![raiseother,Peer,OnSecret,Work]\\![biff]\r\nReference0: Peer\r\n\r\n";
        }
    };
    var receiver: Receiver = .{};
    session.client = .{ .charset = "UTF-8", .context = &receiver, .call = Receiver.exchange };
    const script = "\\![execute,headline,lastinstalled]\\![biff,Work]";
    try session.stage.start(script, true, 0);
    try session.advance(0);
    try std.testing.expectEqual(0, receiver.calls);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));

    session.stage.info.others = &.{"Peer"};
    try session.stage.start(script, false, 0);
    try session.advance(0);
    const request = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.sense_headline, request.kind);
    try std.testing.expectEqualStrings("lastinstalled", request.target);
    try session.advance(session.stage.player.due);
    try std.testing.expectEqual(2, receiver.calls);
    try std.testing.expectEqualStrings("private", (try session.stage.player.actors(a))[0].text);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "resident BIFF serializes speaking begin and both accounts, drops revoked or interrupted work" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const io = std.testing.io;
    const config = try testBiffConfig(a, &fixture.ghost, "local", &.{ .{ "A", "one" }, .{ "B", "two" } });
    try tmp.dir.writeFile(io, .{ .sub_path = ".yassp-biff.json", .data = config });
    try tmp.dir.writeFile(io, .{ .sub_path = ".yassp-biff-local.one.json", .data = "{\"count\":3,\"bytes\":7,\"new\":1}" });
    try tmp.dir.writeFile(io, .{ .sub_path = ".yassp-biff-local.two.json", .data = "{\"count\":9,\"bytes\":47,\"new\":2}" });
    const Receiver = struct {
        calls: usize = 0,
        fn exchange(ctx: *anyopaque, arena: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const sequence = [_]struct { Bytes, Bytes, Bytes }{
                .{ "OnBIFFBegin", "A", "begin" },
                .{ "OnBIFFComplete", "A", "first" },
                .{ "OnBIFFBegin", "B", "" },
                .{ "OnBIFFComplete", "B", "" },
                .{ "OnBIFF2Complete", "B", "second" },
            };
            try std.testing.expect(self.calls < sequence.len);
            const id, const name, const script = sequence[self.calls];
            const message = try @import("protocol.zig").parse(arena, frame);
            try std.testing.expectEqualStrings(id, message.get("ID").?);
            try std.testing.expectEqualStrings(name, message.get("Reference2").?);
            self.calls += 1;
            if (script.len == 0) return "SHIORI/3.0 204 No Content\r\n\r\n";
            return arena.print("SHIORI/3.0 200 OK\r\nValue: {s}\r\n\r\n", .{script});
        }
    };
    var receiver: Receiver = .{};
    session.client = .{ .charset = "UTF-8", .context = &receiver, .call = Receiver.exchange };
    try session.stage.start("\\![biff]", false, 0);
    try session.advance(0);
    for ([_]Bytes{ "begin", "first", "second" }, [_]usize{ 1, 2, 5 }) |text, expected| {
        const now = session.stage.player.due;
        try session.advance(now);
        try std.testing.expectEqualStrings(text, (try session.stage.player.actors(a))[0].text);
        try session.resumeBiff(a, now + 999);
        try std.testing.expectEqual(expected, receiver.calls);
        try session.resumeBiff(a, now + 1000);
    }
    for ([_]bool{ false, true }) |revoke| {
        receiver.calls = 0;
        try session.stage.start("\\![biff]", false, 0);
        try session.advance(0);
        const now = session.stage.player.due;
        try session.advance(now);
        if (revoke) try tmp.dir.deleteFile(io, ".yassp-biff.json") else try session.interrupt(a);
        try session.resumeBiff(a, now + 1000);
        try std.testing.expectEqual(1, receiver.calls);
        try std.testing.expect(session.pending_biff == null);
    }
}

const BiffChoice = struct {
    mode: enum { silent_timeout, speaking_timeout, indefinite },
    phase: enum { initial, choice, expired, complete, installed } = .initial,

    fn exchange(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const message = try @import("protocol.zig").parse(a, frame);
        const id = message.get("ID") orelse return error.MissingEvent;
        if (is(id, "OnBIFFBegin")) {
            try std.testing.expectEqual(.initial, self.phase);
            self.phase = .choice;
            return a.print("SHIORI/3.0 200 OK\r\nValue: \\q[Wait,OnWait]\\![set,choicetimeout,{d}]\r\n\r\n", .{@as(u8, if (self.mode == .indefinite) 0 else 125)});
        }
        if (is(id, "OnChoiceTimeout")) {
            try std.testing.expectEqual(.choice, self.phase);
            try std.testing.expectEqualStrings("\\q[Wait,OnWait]\\![set,choicetimeout,125]", message.get("Reference0").?);
            try std.testing.expectEqualStrings("external", message.get("SecurityLevel").?);
            self.phase = .expired;
            if (self.mode == .speaking_timeout) return "SHIORI/3.0 200 OK\r\nValue: expired\r\nReference0: Peer\r\n\r\n";
        }
        if (is(id, "OnBIFFComplete")) {
            try std.testing.expectEqual(.expired, self.phase);
            self.phase = .complete;
            return "SHIORI/3.0 200 OK\r\nValue: complete\r\n\r\n";
        }
        if (is(id, "OnInstallFailure")) {
            try std.testing.expectEqual(.choice, self.phase);
            self.phase = .installed;
        }
        return "SHIORI/3.0 204 No Content\r\n\r\n";
    }

    fn begin(self: *@This(), a: Allocator, session: *Session, dir: Io.Dir) !u64 {
        const config = try testBiffConfig(a, session.stage.g, "local", &.{.{ "A", "one" }});
        try dir.writeFile(std.testing.io, .{ .sub_path = ".yassp-biff.json", .data = config });
        try dir.writeFile(std.testing.io, .{ .sub_path = ".yassp-biff-local.one.json", .data = "{\"count\":3,\"bytes\":7,\"new\":1}" });
        session.client = .{ .context = self, .charset = "UTF-8", .call = exchange };
        try session.stage.start("\\![biff,A]", false, 0);
        try session.advance(0);
        const now = session.stage.player.due;
        try session.advance(now);
        try std.testing.expect(session.stage.player.choices());
        return now;
    }
};

test "resident BIFF fires choice timeout and lets a speaking timeout finish before continuing" {
    for ([_]BiffChoice{ .{ .mode = .silent_timeout }, .{ .mode = .speaking_timeout } }) |entry| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var pool = Arena.init(std.testing.allocator);
        defer pool.deinit();
        const a = pool.allocator();
        var fixture: ExplorerTest = undefined;
        try fixture.init(a, tmp.dir);
        defer fixture.deinit();
        const session = &fixture.session;
        session.stage.info.others = &.{"Peer"};
        var receiver = entry;
        const now = try receiver.begin(a, session, tmp.dir);
        try session.scheduled(a, now + 124);
        try std.testing.expectEqual(.choice, receiver.phase);
        try session.scheduled(a, now + 125);
        if (entry.mode == .speaking_timeout) {
            try std.testing.expectEqual(.expired, receiver.phase);
            const due = session.stage.player.due;
            try session.advance(due);
            try std.testing.expectEqualStrings("expired", (try session.stage.player.actors(a))[0].text);
            try session.scheduled(a, due + 1000);
        }
        try std.testing.expectEqual(.complete, receiver.phase);
        try session.advance(session.stage.player.due);
        try std.testing.expectEqualStrings("complete", (try session.stage.player.actors(a))[0].text);
        try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    }
}

test "resident BIFF native installation feedback abandons an indefinite choice and its pending check" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    var receiver = BiffChoice{ .mode = .indefinite };
    _ = try receiver.begin(a, session, tmp.dir);
    try std.testing.expect(session.timeout_at == null);
    try session.notice(a, .{ .kind = .install_error, .reason = "invalid type", .target = "InvalidPackage" });
    const now = session.stage.player.due;
    try session.advance(now);
    try std.testing.expect(!session.stage.player.choices());
    try std.testing.expect(std.mem.find(u8, (try session.stage.player.actors(a))[0].text, "InvalidPackage") != null);
    try session.scheduled(a, now + 1000);
    try std.testing.expectEqual(.installed, receiver.phase);
    try std.testing.expect(session.pending_biff == null);
}

test "resident BIFF retained links keep script selections, fallback and hover private after a public continuation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const Receiver = struct {
        fn exchange(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            for ([_]Bytes{ "OnChoiceSelect", "OnChoiceHover" }) |id| {
                var buf: [64]u8 = undefined;
                const header = try std.fmt.bufPrint(&buf, "ID: {s}\r\n", .{id});
                if (std.mem.find(u8, frame, header) != null)
                    return "SHIORI/3.0 200 OK\r\nValue: private\r\nReference0: Peer\r\n\r\n";
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    session.client.call = Receiver.exchange;
    for ([_]Bytes{ "script:private", "details", "hover" }, 0..) |id, i| {
        session.stage.info.others = &.{};
        try session.play(a, .{ .id = "OnBIFFComplete", .sender_type = biff.sender_type, .confidential = true, .external = true }, try a.print("\\q[Details,{s}]", .{id}), .replace, 0);
        try session.advance(session.stage.player.due);
        try session.play(a, .{ .id = "OnTest" }, "\\Cpublic", .replace, 0);
        try session.advance(session.stage.player.due);
        session.stage.info.others = &.{"Peer"};
        const hit: t.Hit = .{ .part = .balloon, .label = 0 };
        if (i == 2) {
            try session.move(a, .{ .input = .{ .kind = .move }, .hit = hit, .generation = session.stage.generation }, 0);
            try session.fireHover(a, 500);
        } else {
            try session.gesture(a, .{ .input = .{ .kind = .up }, .hit = hit, .generation = session.stage.generation });
        }
        try session.advance(session.stage.player.due);
        try std.testing.expectEqualStrings("private", (try session.stage.player.actors(a))[0].text);
        try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    }
}

fn clockMenuChoice(a: Allocator, s: *Session, caption: ?Bytes) !t.Control {
    try s.openMenu(a, .{}, 0);
    var snapshot = s.bridge.take() orelse return error.MissingMenu;
    defer snapshot.memory.deinit();
    const opening = snapshot.popup.?;
    const popup = menu.Popup{ .point = opening.point, .options = .{
        .scope = opening.scope,
        .popup_serial = opening.serial,
        .dialogue_mode = opening.dialogue_mode,
        .io = s.io,
        .ghost = snapshot.shell,
        .shell = snapshot.shell,
        .balloon = snapshot.balloon,
        .ghosts = snapshot.ghosts,
        .shells = snapshot.shells,
        .balloons = snapshot.balloons,
        .dress = snapshot.dress,
        .resources = snapshot.resources,
        .shell_scale = 100,
        .balloon_scale = 100,
        .topmost = false,
    } };
    var rows: menu.Rows = undefined;
    for (popup.root(&rows).rows) |parent| {
        const submenu = parent.submenu orelse continue;
        for (submenu.rows) |row| {
            if (row.action.kind != .query_sntp) continue;
            if (caption) |label| try std.testing.expectEqualStrings(label, row.label);
            try std.testing.expect(row.enabled and row.action.value.len == 0);
            return row.action;
        }
    }
    return error.MissingClockCommand;
}

test "resident SNTP menu rejects stale choices and sends confined failures for absent grants and denial" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const bridge = &fixture.bridge;
    defer bridge.finish();
    const Replies = struct {
        const label = "\\![executesntp,untrusted]";
        hidden: bool = false,
        count: usize = 0,

        fn exchange(ctx: *anyopaque, arena: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const frame = try @import("protocol.zig").parse(arena, raw);
            const id = frame.get("ID").?;
            if (is(id, "sntpbutton.caption")) return "SHIORI/3.0 200 OK\r\nValue: " ++ label ++ "\r\n\r\n";
            if (self.hidden and is(id, "sntpbutton.visible")) return "SHIORI/3.0 200 OK\r\nValue: 0\r\n\r\n";
            if (std.mem.startsWith(u8, id, "On")) {
                const failure = self.count % 2 != 0;
                try std.testing.expectEqualStrings(if (failure) "OnSNTPFailure" else "OnSNTPBegin", id);
                try std.testing.expectEqualStrings(if (self.count < 2) "" else "::1", frame.get("Reference0").?);
                self.count += 1;
                if (failure) return "SHIORI/3.0 200 OK\r\nValue: \\7\\6Denied\\e\r\n\r\n";
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var replies: Replies = .{};
    s.client.context = &replies;
    s.client.call = Replies.exchange;
    replies.hidden = true;
    try std.testing.expectError(error.MissingClockCommand, clockMenuChoice(a, s, null));
    replies.hidden = false;
    var click = relay.Gesture{ .input = .{ .kind = .tick }, .control = try clockMenuChoice(a, s, Replies.label) };
    const current = try clockMenuChoice(a, s, Replies.label);
    try bridge.post(click);
    try drainGestures(a, s);
    click.control = current;
    try bridge.post(click);
    s.setDialogueMode(.passive, 0);
    s.setDialogueMode(.normal, 0);
    try drainGestures(a, s);
    click.control = try clockMenuChoice(a, s, Replies.label);
    try s.play(a, .{ .id = "OnBoot", .notranslate = true }, "\\_w[500]local", .replace, 0);
    try bridge.post(click);
    try drainGestures(a, s);
    try s.userControl(a, .{ .kind = .query_sntp });
    try s.userControl(a, .{ .kind = .correct_sntp });
    try std.testing.expectEqual(0, replies.count);
    try std.testing.expectEqualStrings("", try bridge.poll(a));

    click.control = try clockMenuChoice(a, s, Replies.label);
    try bridge.post(click);
    try drainGestures(a, s);
    try s.advance(relay.time(s.io));
    try std.testing.expectEqual(2, replies.count);
    try std.testing.expectEqualStrings("Denied", (try s.stage.player.actors(a))[0].text);
    try std.testing.expectEqualStrings("", try bridge.poll(a));

    const config = try std.json.Stringify.valueAlloc(a, .{ .ghost = s.stage.g.root, .server = "::1" }, .{});
    try tmp.dir.writeFile(s.io, .{ .sub_path = ".yassp-sntp.json", .data = config });
    s.stage.ghost_menu = false;
    click.control = try clockMenuChoice(a, s, null);
    try bridge.post(click);
    try drainGestures(a, s);
    const prompt = try relay.decode(relay.Notice, a, try bridge.poll(a));
    try std.testing.expectEqual(.sntp_query, prompt.kind);
    try std.testing.expectEqual(3, replies.count);
    try s.notice(a, .{ .kind = .sntp_decision, .scope = prompt.scope, .sntp_allowed = false });
    try bridge.post(click);
    try drainGestures(a, s);
    try std.testing.expectEqual(4, replies.count);
    try std.testing.expectEqualStrings("", try bridge.poll(a));
}

test "resident SNTP loopback delivers Ex then silent fallback, confines compare and requires separate correction consent" {
    const io = std.testing.io;
    const local: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    const server = try local.bind(io, .{ .mode = .dgram, .protocol = .udp });
    defer server.close(io);
    const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } };
    const Scenario = enum { page_turn, legacy_fallback, expired, menu_fallback };
    for ([_]Scenario{ .page_turn, .legacy_fallback, .expired, .menu_fallback }) |scenario| {
        const legacy = scenario == .legacy_fallback;
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var pool = Arena.init(std.testing.allocator);
        defer pool.deinit();
        const a = pool.allocator();
        var fixture: ExplorerTest = undefined;
        try fixture.init(a, tmp.dir);
        defer fixture.deinit();
        const s = &fixture.session;
        const config = try std.json.Stringify.valueAlloc(a, .{ .ghost = s.stage.g.root, .server = "127.0.0.1", .port = server.address.getPort(), .allow_correction = true }, .{});
        try tmp.dir.writeFile(io, .{ .sub_path = ".yassp-sntp.json", .data = config });
        const Replies = struct {
            legacy: bool,
            fallback: bool,
            expired: bool,
            n: usize = 0,
            fn exchange(ctx: *anyopaque, arena: Allocator, raw: Bytes) !Bytes {
                const self: *@This() = @ptrCast(@alignCast(ctx));
                const frame = try @import("protocol.zig").parse(arena, raw);
                const id = frame.get(if (self.legacy) "Event" else "ID").?;
                const sequence = [_]Bytes{ "OnSNTPBegin", "OnSNTPCompareEx", "OnSNTPCompare", "OnSNTPFailure" };
                const index = if (self.n == 2 and !self.fallback) 3 else self.n;
                try std.testing.expectEqualStrings(sequence[index], id);
                try std.testing.expectEqualStrings("127.0.0.1", frame.get("Reference0").?);
                self.n += 1;
                if (index == 1 or index == 2) {
                    try std.testing.expect((try std.fmt.parseInt(i64, frame.get("Reference4").?, 10)) > 0);
                    if (self.expired) return "SHIORI/3.0 200 OK\r\nValue: \\_w[31000]\\6\\e\r\n\r\n";
                    if (!self.fallback) return "SHIORI/3.0 200 OK\r\nValue: \\7\\![raise,OnEscape]\\x\\6\\e\r\nValueNotify: \\![raise,OnEscape]\r\nReference0: Other\r\n\r\n";
                    if (index == 2) return if (self.legacy) "SHIORI/2.5 200 OK\r\nSentence: \\6\\e\r\n\r\n" else "SHIORI/3.0 200 OK\r\nValue: \\6\\e\r\n\r\n";
                }
                return if (self.legacy) "SHIORI/2.5 204 No Content\r\n\r\n" else "SHIORI/3.0 204 No Content\r\n\r\n";
            }
        };
        const choice = if (scenario == .menu_fallback) try clockMenuChoice(a, s, null) else null;
        var replies: Replies = .{ .legacy = legacy, .fallback = legacy or scenario == .menu_fallback, .expired = scenario == .expired };
        s.client.context = &replies;
        s.client.call = Replies.exchange;
        if (legacy) s.client.legacy = "2.5";
        if (choice) |cmd| {
            try fixture.bridge.post(.{ .input = .{ .kind = .tick }, .control = cmd });
            try drainGestures(a, s);
            try std.testing.expect(!s.stage.player.busy);
        } else try s.play(a, .{ .id = "OnBoot", .notranslate = true }, if (legacy) "\\7" else "\\![executesntp]", .replace, 0);
        try s.advance(relay.time(io));
        const prompt = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
        try std.testing.expectEqual(.sntp_query, prompt.kind);
        try std.testing.expectEqual(1, replies.n);
        try s.notice(a, .{ .kind = .sntp_decision, .scope = prompt.scope, .sntp_allowed = true });
        const Datagram = struct {
            fn receive(sock: Io.net.Socket, buf: []u8, ready: *Io.Event) !Io.net.IncomingMessage {
                defer ready.set(std.testing.io);
                return sock.receive(std.testing.io, buf);
            }
        };
        var buf: [64]u8 = undefined;
        var ready: Io.Event = .unset;
        var task = try io.concurrent(Datagram.receive, .{ server, &buf, &ready });
        defer _ = task.cancel(io) catch {};
        try ready.waitTimeout(io, timeout);
        const request = try task.await(io);
        try std.testing.expectEqual(48, request.data.len);
        try std.testing.expectEqual(0x23, request.data[0]);
        var reply: [48]u8 = @splat(0);
        reply[0] = 0x24;
        reply[1] = 1;
        @memcpy(reply[24..32], request.data[40..48]);
        const seconds: u32 = @truncate(@as(u64, @intCast(Io.Clock.real.now(io).toSeconds() + 2_208_988_804)));
        std.mem.writeInt(u32, reply[32..36], seconds, .big);
        std.mem.writeInt(u32, reply[40..44], seconds, .big);
        try server.send(io, &request.from, &reply);
        try s.sntp.done.waitTimeout(io, timeout);
        try s.sntp.poll(a, s.clockHost(), relay.time(io));
        try s.advance(relay.time(io));
        if (scenario == .expired) {
            const due = s.stage.player.due;
            try s.sntp.poll(a, s.clockHost(), due);
            try std.testing.expectEqual(2, replies.n);
            try s.advance(due);
            try std.testing.expectEqual(3, replies.n);
            try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
            continue;
        }
        if (scenario == .page_turn) {
            try std.testing.expect(s.stage.player.waiting);
            try s.gesture(a, .{ .input = .{ .kind = .key, .vk = 13 }, .generation = s.stage.generation });
            try s.sntp.poll(a, s.clockHost(), relay.time(io));
            try s.advance(relay.time(io));
        }
        const correction = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
        try std.testing.expectEqual(.sntp_correct, correction.kind);
        try std.testing.expect(correction.scope != prompt.scope);
        // An ordinary balloon expiry is not a refusal in the modal dialog.
        const instant = relay.time(io);
        s.timeout_at = instant;
        try std.testing.expect(s.balloonDeadline() == null);
        try s.notice(a, .{ .kind = .sntp_decision, .scope = prompt.scope, .sntp_allowed = true });
        try std.testing.expectEqual(if (replies.fallback) @as(usize, 3) else 2, replies.n);
        try s.notice(a, .{ .kind = .sntp_decision, .scope = correction.scope, .sntp_allowed = false });
        try std.testing.expectEqual(if (replies.fallback) @as(usize, 4) else 3, replies.n);
        try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    }
}

test "resident SNTP resumes the local root after embed without authorizing nested or restarted scripts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const config = try std.json.Stringify.valueAlloc(a, .{ .ghost = s.stage.g.root, .server = "::1" }, .{});
    try tmp.dir.writeFile(s.io, .{ .sub_path = ".yassp-sntp.json", .data = config });
    const Replies = struct {
        begins: usize = 0,
        fn exchange(ctx: *anyopaque, arena: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const frame = try @import("protocol.zig").parse(arena, raw);
            const id = frame.get("ID").?;
            if (is(id, "OnIntro")) return "SHIORI/3.0 200 OK\r\nValue: intro\r\n\r\n";
            if (is(id, "OnNested")) return "SHIORI/3.0 200 OK\r\nValue: \\7\\![executesntp]\\6\r\n\r\n";
            if (is(id, "OnSNTPBegin")) self.begins += 1 else try std.testing.expectEqualStrings("OnTranslate", id);
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var replies: Replies = .{};
    s.client.context = &replies;
    s.client.call = Replies.exchange;
    const root: t.Event = .{ .id = "OnBoot", .notranslate = true };
    for ([_]Bytes{ "\\![embed,OnNested]", "\\![embedrestart,OnNested]\\7" }) |script| {
        try s.play(a, root, script, .replace, 0);
        try s.advance(relay.time(s.io) + 1000);
        try std.testing.expectEqual(0, replies.begins);
        try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    }
    try s.play(a, root, "\\![embed,OnIntro]\\7", .replace, 0);
    try s.advance(relay.time(s.io) + 1000);
    try std.testing.expectEqual(1, replies.begins);
    const prompt = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.sntp_query, prompt.kind);
    try s.play(a, root, "\\7\\![embedrestart,OnNested]", .replace, 0);
    try s.advance(relay.time(s.io) + 1000);
    const abandoned = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try s.notice(a, .{ .kind = .sntp_decision, .scope = abandoned.scope, .sntp_allowed = false });
    try std.testing.expectEqual(2, replies.begins);
}

test "resident SNTP rejects untrusted scripts, absent grants, revoked decisions and detached corrections" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const Replies = struct {
        owner: Allocator,
        ids: std.ArrayList(Bytes) = .empty,
        fn exchange(ctx: *anyopaque, arena: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const frame = try @import("protocol.zig").parse(arena, raw);
            try self.ids.append(self.owner, try self.owner.dupe(u8, frame.get("ID").?));
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var replies: Replies = .{ .owner = a };
    s.client.context = &replies;
    s.client.call = Replies.exchange;
    for ([_]t.Event{
        .{ .id = "OnSNTPCompareEx", .external = true },
        .{ .id = "OnOtherGhostTalk", .sender_type = "external" },
        .{ .id = "OnTimer", .sender_type = "internal,raise" },
    }) |source| {
        var event = source;
        event.notranslate = true;
        try s.play(a, event, "\\7\\![executesntp]\\6", .replace, 0);
        try s.advance(relay.time(s.io));
    }
    const local: t.Event = .{ .id = "OnBoot", .notranslate = true };
    try s.play(a, local, "\\7", .replace, 1);
    try s.advance(relay.time(s.io));
    try s.play(a, local, "\\![executesntp,other]\\6\\7", .replace, 0);
    try s.advance(relay.time(s.io));
    try std.testing.expectEqualDeep(@as([]const Bytes, &.{ "OnSNTPFailure", "OnSNTPBegin", "OnSNTPFailure" }), @as([]const Bytes, replies.ids.items));
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    const config = try std.json.Stringify.valueAlloc(a, .{ .ghost = s.stage.g.root, .server = "::1" }, .{});
    try tmp.dir.writeFile(s.io, .{ .sub_path = ".yassp-sntp.json", .data = config });
    try s.play(a, local, "\\7", .replace, 0);
    try s.advance(relay.time(s.io));
    const prompt = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try tmp.dir.deleteFile(s.io, ".yassp-sntp.json");
    try s.notice(a, .{ .kind = .sntp_decision, .scope = prompt.scope, .sntp_allowed = true });
    try std.testing.expectEqualStrings("OnSNTPFailure", replies.ids.items[4]);
    try tmp.dir.writeFile(s.io, .{ .sub_path = ".yassp-sntp.json", .data = config });
    try s.play(a, local, "\\7", .replace, 0);
    try s.advance(relay.time(s.io));
    const interrupted = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try s.interrupt(a);
    try s.notice(a, .{ .kind = .sntp_decision, .scope = interrupted.scope, .sntp_allowed = false });
    try std.testing.expectEqual(6, replies.ids.items.len);
    try s.play(a, local, "\\7", .replace, 0);
    try s.advance(relay.time(s.io));
    try s.sntp.poll(a, s.clockHost(), relay.time(s.io) + 120_001);
    try std.testing.expectEqualStrings("OnSNTPFailure", replies.ids.items[7]);

    // A visible page may reach both the Balloon and surface deadlines while
    // the user is still deciding whether to allow the comparison.
    _ = try fixture.bridge.poll(a);
    const now = relay.time(s.io);
    try s.play(a, local, "\\_qWaiting\\7\\e", .replace, 0);
    s.stage.player.balloon_timeout = 1000;
    try s.advance(now);
    const waiting = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try s.scheduled(a, now + 16001);
    try std.testing.expectEqualStrings("Waiting", (try s.stage.player.actors(a))[0].text);
    try s.notice(a, .{ .kind = .sntp_decision, .scope = waiting.scope, .sntp_allowed = false });
    try std.testing.expectEqualStrings("OnSNTPFailure", replies.ids.items[replies.ids.items.len - 1]);
}

test "resident web consent pauses only sync playback, rejects stale answers and preserves external authority" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const Replies = struct {
        calls: usize = 0,
        fn exchange(ctx: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, raw, "ID: OnReadFailure\r\n") != null) {
                try std.testing.expect(std.mem.find(u8, raw, "SecurityLevel: external\r\n") != null);
                try std.testing.expect(std.mem.find(u8, raw, "Reference4: artificial\r\n") != null);
                self.calls += 1;
                return "SHIORI/3.0 200 OK\r\nValue: failed\\e\r\n\r\n";
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var replies: Replies = .{};
    s.client.context = &replies;
    s.client.call = Replies.exchange;
    const script = "\\_q\\![execute,http-get,https://news.example/feed,--sync=OnRead,--nofile]next\\e";
    try s.play(a, .{ .id = "", .external = true }, script, .replace, 0);
    try s.advance(relay.time(s.io));
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try s.play(a, .{ .id = "OnBoot" }, script, .replace, 0);
    try s.advance(relay.time(s.io));
    const msg = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.web_permission, msg.kind);
    try s.notice(a, .{ .kind = .web_decision, .scope = msg.scope + 1, .web_allowed = true });
    try s.advance(relay.time(s.io));
    try std.testing.expect(s.stage.player.busy);
    try s.notice(a, .{ .kind = .web_decision, .scope = msg.scope });
    try s.scheduled(a, relay.time(s.io));
    try s.advance(relay.time(s.io));
    try std.testing.expectEqual(1, replies.calls);
    try std.testing.expect(!s.stage.player.busy);
    try std.testing.expectEqualStrings("failednext", (try s.stage.player.actors(a))[0].text);
    try s.play(a, .{ .id = "OnBoot" }, "\\_q\\![execute,rss-get,https://news.example/feed,--async=OnRead]done\\e", .replace, 0);
    try s.advance(relay.time(s.io));
    try std.testing.expect(!s.stage.player.busy);
    const second = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try s.notice(a, .{ .kind = .web_decision, .scope = second.scope });
    try s.scheduled(a, relay.time(s.io));
    try std.testing.expectEqual(2, replies.calls);
    fixture.bridge.config.headless = true;
    try s.play(a, .{ .id = "OnBoot" }, script, .replace, 0);
    try s.advance(relay.time(s.io));
    try std.testing.expectEqual(3, replies.calls);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "resident web sync plays each progress reply before the next one and before resuming the caller" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const Replies = struct {
        progress: usize = 0,
        fn exchange(ctx: *anyopaque, arena: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, raw, "ID: OnReadProgress\r\n") != null) {
                const letter: u8 = 'A' + @as(u8, @intCast(self.progress));
                self.progress += 1;
                return arena.print("SHIORI/3.0 200 OK\r\nValue: {c}\\w1.\\e\r\n\r\n", .{letter});
            }
            if (std.mem.find(u8, raw, "ID: OnReadFailure\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: F\\e\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var replies: Replies = .{};
    s.client.context = &replies;
    s.client.call = Replies.exchange;
    try s.play(a, .{ .id = "OnBoot" }, "\\_q\\![execute,http-get,https://news.example/,--sync=OnRead,--progress-notify,--nofile]next\\e", .replace, 0);
    var now = relay.time(s.io);
    try s.advance(now);
    const job = s.web.jobs[0].?;
    job.interim = .{ .id = "OnReadProgress", .external = true, .confidential = true };
    job.pending.set(s.io);
    const expected = "A.B.C.D.E.F.G.H.I.J.K.L.M.N.O.P.Q.";
    for (0..17) |i| {
        try s.scheduled(a, now);
        try s.advance(now);
        if (i < 16) job.pending.set(s.io) else s.web.decide("", s.stage.generation, job.id, false);
        try s.scheduled(a, now);
        try std.testing.expectEqual(i + 1, replies.progress);
        now += 100;
        try s.advance(now);
        try std.testing.expectEqualStrings(expected[0 .. (i + 1) * 2], (try s.stage.player.actors(a))[0].text);
    }
    try s.scheduled(a, now);
    try s.advance(now);
    try std.testing.expectEqualStrings(expected ++ "Fnext", (try s.stage.player.actors(a))[0].text);
    try std.testing.expect(!s.stage.player.external and !s.stage.player.confidential and s.depth == 0);
}

test "resident web progress pages finish before completion and never adopt an interrupted request" {
    const Replies = struct {
        terminal: ?enum { success, cancelled } = null,

        fn exchange(ctx: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, raw, "ID: OnReadProgress\r\n") != null) {
                try std.testing.expect(std.mem.find(u8, raw, "Reference3: partial\r\n") != null);
                return "SHIORI/3.0 200 OK\r\nValue: A\\xB\\xC\\e\r\n\r\n";
            }
            if (std.mem.find(u8, raw, "ID: OnRead\r\n") != null) {
                try std.testing.expect(self.terminal == null);
                self.terminal = .success;
                return "SHIORI/3.0 200 OK\r\nValue: \\CD\\e\r\n\r\n";
            }
            if (std.mem.find(u8, raw, "ID: OnReadFailure\r\n") != null) {
                try std.testing.expect(self.terminal == null and std.mem.startsWith(u8, raw, "NOTIFY "));
                try std.testing.expect(std.mem.find(u8, raw, "Reference4: artificial\r\n") != null);
                self.terminal = .cancelled;
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    const Case = enum { sync, detached, interrupted };
    for ([_]Case{ .sync, .detached, .interrupted }) |case| {
        var tmp = std.testing.tmpDir(.{});
        defer tmp.cleanup();
        var pool = Arena.init(std.testing.allocator);
        defer pool.deinit();
        const a = pool.allocator();
        var gate: Io.Event = .unset;
        var replies: Replies = .{};
        var fixture: ExplorerTest = undefined;
        try fixture.init(a, tmp.dir);
        defer fixture.deinit();
        const s = &fixture.session;
        const player = &s.stage.player;
        s.client.context = &replies;
        s.client.call = Replies.exchange;
        const script = if (case == .detached)
            "\\![execute,http-get,https://page.invalid/,--async=OnRead,--progress-notify,--nofile]\\e"
        else
            "\\![execute,http-get,https://page.invalid/,--sync=OnRead,--progress-notify,--nofile]next\\e";
        try s.play(a, .{ .id = "OnBoot" }, script, .replace, 0);
        try s.advance(player.due);
        const job = s.web.jobs[0].?;
        // Supply the download in-process; no permission or network operation.
        const Download = struct {
            fn run(active: @TypeOf(job), stall: ?*Io.Event) anyerror!t.Event {
                const io = active.bridge.io;
                defer active.done.set(io);
                try active.head(.{ .status = 200 });
                try active.data("partial");
                if (stall) |blocked| try blocked.wait(io);
                return .{ .id = active.request.id, .external = true, .confidential = true, .sender_type = "external,http" };
            }
        };
        job.future = try s.io.concurrent(Download.run, .{ job, if (case == .interrupted) &gate else null });
        const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } };
        try job.pending.waitTimeout(s.io, timeout);
        try s.scheduled(a, relay.time(s.io));
        try s.advance(player.due);
        try std.testing.expect(player.waiting);
        try std.testing.expectEqualStrings("A", (try player.actors(a))[0].text);
        if (case != .interrupted) try job.done.waitTimeout(s.io, timeout);
        const enter = relay.Gesture{ .input = .{ .kind = .key, .vk = 13 }, .hit = .{}, .generation = s.stage.generation };
        try s.gesture(a, enter);
        try s.scheduled(a, relay.time(s.io));
        try std.testing.expect(replies.terminal == null);
        try s.advance(player.due);
        try std.testing.expectEqualStrings("B", (try player.actors(a))[0].text);
        try s.gesture(a, enter);
        try std.testing.expect(player.waiting);
        if (case == .interrupted) {
            try s.interrupt(a);
            try s.play(a, .{ .id = "OnOther" }, "new\\xother\\e", .replace, 0);
            try s.advance(player.due);
        }
        try s.gesture(a, .{ .input = enter.input, .hit = .{}, .generation = s.stage.generation });
        try s.advance(player.due);
        try std.testing.expectEqualStrings(if (case == .interrupted) "other" else "C", (try player.actors(a))[0].text);
        try s.scheduled(a, relay.time(s.io));
        try s.advance(player.due);
        try std.testing.expect(if (case == .interrupted) replies.terminal == .cancelled else replies.terminal == .success);
        try std.testing.expectEqualStrings(switch (case) {
            .sync => "CDnext",
            .detached => "CD",
            .interrupted => "other",
        }, (try player.actors(a))[0].text);
        try std.testing.expect(!player.busy);
    }
}

test "dialogue dismissal preserves source progress and callback playback across SSTP and pages" {
    const Peer = struct {
        const turns = [_]struct { id: Bytes, refs: []const Bytes, external: bool = false, script: Bytes = "" }{
            .{ .id = "OnSurfaceChange", .refs = &.{ "0", "-1", "0,0,0,0" } },
            .{ .id = "OnBalloonBreak", .refs = &.{ "\\s[0]あいうえお", "0", "6" }, .script = "reply" },
            .{ .id = "OnBalloonClose", .refs = &.{"reply"} },
            .{ .id = "OnSSTPBreak", .refs = &.{ "\\p[42]星\\%次", "42", "9" }, .external = true, .script = "remote" },
            .{ .id = "OnBalloonBreak", .refs = &.{ "page\\x次\\xend", "0", "9" }, .external = true },
        };
        next: usize = 0,

        fn call(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, frame);
            const id = msg.get("ID").?;
            if (is(id, "OnTranslate")) return "SHIORI/3.0 204 No Content\r\n\r\n";
            if (self.next >= turns.len) return error.UnexpectedEvent;
            const turn = turns[self.next];
            self.next += 1;
            try std.testing.expectEqualStrings(turn.id, id);
            try std.testing.expectEqual(turn.external, is(msg.get("SecurityLevel").?, "external"));
            for (turn.refs, 0..) |ref, i| try std.testing.expectEqualStrings(ref, msg.get(try a.print("Reference{d}", .{i})).?);
            try std.testing.expect(msg.get(try a.print("Reference{d}", .{turn.refs.len})) == null);
            if (turn.script.len == 0) return "SHIORI/3.0 204 No Content\r\n\r\n";
            return a.print("SHIORI/3.0 200 OK\r\nValue: {s}\r\n\r\n", .{turn.script});
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var peer = Peer{};
    const s = &fixture.session;
    s.client = .{ .charset = "UTF-8", .context = &peer, .call = Peer.call };
    const stage = &s.stage;
    const player = &stage.player;
    player.configure(&.{ .text_speed = 20 });
    try stage.start("\\s[0]あいうえお", false, 0);
    try s.advance(0);
    const release = relay.Gesture{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon }, .generation = stage.generation };
    try s.gesture(a, release);
    try s.gesture(a, release);
    try std.testing.expectEqualStrings("reply", player.source);
    try s.advance(player.due + 100);
    try s.userControl(a, .{ .kind = .hide_balloon });
    try s.userControl(a, .{ .kind = .hide_balloon });
    _ = try s.handle(a, .{ .frame = .{ .kind = .script_untranslated, .payload = "\\p[42]星\\%次" } });
    try s.advance(player.due + 20);
    try s.gesture(a, .{ .input = release.input, .hit = .{ .part = .balloon, .scope = 42 }, .generation = stage.generation });
    try std.testing.expect(player.busy and player.external);
    try std.testing.expectEqualStrings("remote", player.source);
    player.configure(&.{ .text_speed = 0 });
    try s.play(a, .{ .id = "remote", .external = true }, "page\\x次\\xend", .replace, 0);
    try s.advance(player.due);
    try s.gesture(a, .{ .input = release.input, .hit = release.hit, .generation = stage.generation });
    try s.advance(player.due);
    try std.testing.expect(player.waiting and s.timeout_at == null);
    try s.gesture(a, .{ .input = .{ .kind = .up, .button = 1 }, .hit = release.hit, .generation = stage.generation });
    try std.testing.expectEqual(Peer.turns.len, peer.next);
}

test "critical balloon double click interrupts once at the source cursor and preserves SSTP provenance" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var peer: PointerPeer = .{ .reply = "OnBalloonBreak" };
    const s = peer.connect(&fixture);
    const stage = &s.stage;
    const player = &stage.player;
    player.configure(&.{ .text_speed = 20 });
    const local = "\\t\\t\\1春\\%風";
    try stage.start(local, false, 0);
    try s.advance(20);
    const balloon: t.Hit = .{ .part = .balloon, .scope = 1 };
    const pair: relay.Gesture = .{ .input = .{ .kind = .double_click }, .hit = balloon, .generation = stage.generation };
    for ([_]@FieldType(t.Input, "kind"){ .move, .down, .up, .double_click, .wheel, .drag_start, .drag_end }) |kind|
        try s.gesture(a, .{ .input = .{ .kind = kind }, .hit = .{ .part = .shell }, .generation = pair.generation });
    try s.gesture(a, .{ .input = .{ .kind = .down }, .hit = balloon, .generation = pair.generation });
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = balloon, .generation = pair.generation });
    try peer.expect(&.{});
    try s.gesture(a, pair);
    try s.gesture(a, pair);
    try std.testing.expectEqualStrings("handled", player.source);
    try std.testing.expect(!player.critical);
    try peer.arguments(0, &.{ local, "1", "9" });
    try std.testing.expectEqualStrings("local", peer.frames.items[0].get("SecurityLevel").?);
    try peer.expect(&.{"OnBalloonBreak"});

    const remote = "\\t\\![enter,nouserbreakmode]星空";
    _ = try s.handle(a, .{ .frame = .{ .kind = .script_untranslated, .payload = remote } });
    try s.advance(player.due);
    try s.gesture(a, .{ .input = pair.input, .hit = .{ .part = .balloon }, .generation = stage.generation });
    try std.testing.expect(!player.busy);
    try peer.arguments(0, &.{ remote, "0", "28" });
    try std.testing.expectEqualStrings("external", peer.frames.items[0].get("SecurityLevel").?);
    try peer.expect(&.{"OnSSTPBreak"});
}

test "critical balloon double click respects protected dialogue, drag, labels, selection and click waits" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var peer: PointerPeer = .{};
    const s = peer.connect(&fixture);
    const stage = &s.stage;
    const player = &stage.player;
    const balloon: t.Hit = .{ .part = .balloon };
    const pair: t.Input = .{ .kind = .double_click };
    try stage.start("\\t\\![enter,nouserbreakmode]A\\_w[10]\\![leave,nouserbreakmode]\\_a[OnInfo]B\\_a\\_w[10]", false, 0);
    try s.advance(0);
    try s.gesture(a, .{ .input = pair, .hit = balloon, .generation = stage.generation });
    try std.testing.expect(player.no_break and player.busy);
    try s.advance(10);
    try s.gesture(a, .{ .input = pair, .hit = balloon, .moved = true, .generation = stage.generation });
    try s.gesture(a, .{ .input = .{ .kind = .double_click, .button = 1 }, .hit = balloon, .generation = stage.generation });
    try s.gesture(a, .{ .input = pair, .hit = .{ .part = .shell, .selection = .{ .epoch = 1, .endpoint = .{} } }, .generation = stage.generation });
    try s.gesture(a, .{ .input = pair, .hit = .{ .part = .balloon, .label = 0 }, .generation = stage.generation });
    try std.testing.expect(player.busy and !player.no_break);
    try s.gesture(a, .{ .input = pair, .hit = balloon, .generation = stage.generation });
    try peer.expect(&.{"OnBalloonBreak"});

    try stage.start("\\tA\\x[noclear]\\q[B,OnPick]\\_w[100]", false, 0);
    try s.advance(0);
    try s.gesture(a, .{ .input = pair, .hit = balloon, .generation = stage.generation });
    try std.testing.expect(player.waiting);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = balloon, .generation = stage.generation });
    try s.advance(player.due);
    try s.gesture(a, .{ .input = pair, .hit = balloon, .generation = stage.generation });
    try std.testing.expect(player.critical and player.choices());
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon, .label = 0, .link_revision = player.linkRevision(0) }, .generation = stage.generation });
    try peer.expect(&.{"OnPick"});
    try std.testing.expect(!player.busy);

    for ([_]Bytes{ "\\t\\![enter,passivemode]A\\_w[10]", "\\t\\![enter,inductionmode]B\\_w[10]" }) |protected| {
        try stage.start(protected, false, 0);
        try s.advance(0);
        try s.gesture(a, .{ .input = pair, .hit = balloon, .generation = stage.generation });
        try std.testing.expect(player.busy and player.critical);
        try peer.expect(&.{});
        try s.userControl(a, .{ .kind = .leave_dialogue });
    }
}

test "critical balloon double click stays on the displayed partner page across a turn and repaint lock" {
    const Desktop = @import("desktop.zig").Desktop;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var peer: PointerPeer = .{};
    const s = peer.connect(&fixture);
    const stage = &s.stage;
    var jobs: [16]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    defer fixture.bridge.finish();
    var ui = Desktop.init(&fixture.bridge, .{ .name = "Test", .path = fixture.ghost.root });
    defer ui.deinit();
    const tick: t.Input = .{ .kind = .tick, .area = .{ .w = 800, .h = 600 } };
    const partner: t.WindowId = .{ .part = .balloon, .scope = 1 };
    const point: t.Point = .{ .x = 10, .y = 10 };
    const down: t.Input = .{ .kind = .down, .window = partner, .point = point };
    const up: t.Input = .{ .kind = .up, .window = partner, .point = point };
    const pair: t.Input = .{ .kind = .double_click, .window = partner, .point = point };
    try stage.start("\\t\\1A\\x\\1B\\_w[100]", false, 0);
    try s.advance(0);
    try stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    _ = try Desktop.update(&ui, down);
    _ = try Desktop.update(&ui, up);
    try drainGestures(a, s);
    try std.testing.expect(!stage.player.waiting);
    try s.advance(stage.player.due);
    try stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    _ = try Desktop.update(&ui, pair);
    try drainGestures(a, s);
    try peer.expect(&.{});

    const script = "\\t\\![lock,balloonrepaint]\\1C\\_w[10]\\![unlock,balloonrepaint]\\0D\\_w[10]";
    try stage.start(script, false, 0);
    for ([_]u64{ 0, 10 }) |now| {
        try s.advance(now);
        try stage.publish(&s.properties, null, 0, &.{});
        _ = try Desktop.update(&ui, tick);
        _ = try Desktop.update(&ui, down);
        _ = try Desktop.update(&ui, up);
        _ = try Desktop.update(&ui, pair);
        try drainGestures(a, s);
        if (now == 0) try peer.expect(&.{});
    }
    try std.testing.expectEqual(1, peer.frames.items.len);
    try peer.arguments(0, &.{ script, "1", "70" });
    try peer.expect(&.{"OnBalloonBreak"});
}

test "dialogue deadlines reject expired choices and restore only the latest talk once" {
    const Peer = struct {
        events: std.ArrayList(u8) = .empty,
        restore_reply: bool = true,
        fn call(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, frame);
            const id = msg.get("ID").?;
            if (is(id, "OnTranslate") or is(id, "OnSecondChange") or is(id, "OnMinuteChange") or is(id, "OnHourTimeSignal")) return "SHIORI/3.0 204 No Content\r\n\r\n";
            try self.events.print(a, "{s}:{s}:{s};", .{ id, msg.get("Reference0") orelse "", msg.get("Reference1") orelse "" });
            if (is(id, "OnChoiceTimeout")) return "SHIORI/3.0 200 OK\r\nValue: next\\![set,balloontimeout,30]\r\n\r\n";
            if (is(id, "OnBalloonTimeout")) return "SHIORI/3.0 200 OK\r\nValue: \\e\r\n\r\n";
            if (is(id, "OnSurfaceRestore") and self.restore_reply)
                return "SHIORI/3.0 200 OK\r\nValue: \\s[0]\\e\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var peer = Peer{};
    const s = &fixture.session;
    s.client = .{ .charset = "UTF-8", .context = &peer, .call = Peer.call };
    s.clock_second = Io.Clock.real.now(s.io).toSeconds();
    const stage = &s.stage;
    const player = &stage.player;
    try stage.start("\\q[Old,OnExpired]\\![set,choicetimeout,1]", false, 0);
    try s.advance(0);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon, .label = 0 }, .generation = stage.generation });
    try std.testing.expectEqualStrings("OnChoiceTimeout:\\q[Old,OnExpired]\\![set,choicetimeout,1]:;", peer.events.items);
    const now = player.due;
    try s.advance(now);
    try s.scheduled(a, now + 29);
    try std.testing.expect(player.source.len != 0);
    try s.scheduled(a, now + 31);
    try std.testing.expect(std.mem.endsWith(u8, peer.events.items, "OnBalloonTimeout:next\\![set,balloontimeout,30]:0;"));
    try s.advance(player.due);
    peer.events.clearRetainingCapacity();
    try s.scheduled(a, now + 15029);
    try std.testing.expectEqualStrings("", peer.events.items);
    try s.scheduled(a, now + 15030);
    try s.advance(player.due);
    try s.scheduled(a, now + 45030);
    try std.testing.expectEqualStrings("OnSurfaceRestore:0:-1;OnSurfaceChange:0:-1;", peer.events.items);
    peer.events.clearRetainingCapacity();
    player.configure(&.{ .text_speed = 0, .balloon_timeout = 0 });
    try s.play(a, .{ .id = "OnNew" }, "stay", .replace, 0);
    try s.advance(now + 46000);
    try s.scheduled(a, now + 60999);
    try std.testing.expectEqualStrings("stay", player.source);
    try s.scheduled(a, now + 61000);
    try s.advance(player.due);
    try s.scheduled(a, now + 76000);
    try std.testing.expect(!player.hasBalloon() and s.restore_at == null);
    try std.testing.expectEqualStrings("OnSurfaceRestore:0:-1;", peer.events.items);

    peer.events.clearRetainingCapacity();
    peer.restore_reply = false;
    try s.play(a, .{ .id = "OnPinned" }, "pinned\\![set,balloontimeout,0]", .replace, 0);
    try s.advance(now + 77000);
    try s.scheduled(a, now + 92000);
    try std.testing.expectEqualStrings("pinned", (try player.actors(a))[0].text);
    try s.userControl(a, .{ .kind = .hide_balloon });
    try s.scheduled(a, now + 107000);
    try std.testing.expectEqualStrings("OnSurfaceRestore:0:-1;OnBalloonClose:pinned\\![set,balloontimeout,0]:;", peer.events.items);
}

test "manager proxy switch only accepts native gestures and reflects the supervisor decision" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    const enable: t.Control = .{ .kind = .manager_proxy, .number = 1 };
    try std.testing.expectError(error.NativeMenuOnly, s.control(a, enable));
    try s.userControl(a, enable);
    try std.testing.expectEqualStrings("", try f.bridge.poll(a));
    try s.notice(a, .{ .kind = .manager_proxy, .manager_proxy = false });
    try s.userControl(a, enable);
    const selected = try relay.decode(relay.Notice, a, try f.bridge.poll(a));
    try std.testing.expect(selected.kind == .manager_proxy and selected.manager_proxy.?);
    try std.testing.expect(selected.personal == null and selected.target.len == 0 and selected.event == null);
    try s.notice(a, selected);
    try s.stage.publish(&s.properties, .{}, 0, &.{});
    var view = f.bridge.take() orelse return error.MissingMenu;
    defer view.memory.deinit();
    try std.testing.expect(view.popup.?.manager_proxy.?);
    s.stage.player.dialogue_mode = .passive;
    try s.userControl(a, .{ .kind = .manager_proxy });
    try std.testing.expectEqualStrings("", try f.bridge.poll(a));
}

test "legacy dialogue switches preserve the 2.x wire, skip blocked minutes and survive reopening" {
    const Peer = struct {
        ai: usize = 0,
        old: usize = 0,
        blocked: bool = false,

        fn exchange(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, frame);
            try std.testing.expectEqualStrings("2.3", msg.version);
            try std.testing.expectEqualStrings("GET Sentence", msg.method.?);
            const id = msg.get("Event") orelse return error.MissingEvent;
            if (is(id, "OnMinuteChange") or is(id, "OnSecondChange")) {
                try std.testing.expectEqualStrings(if (self.blocked) "0" else "1", msg.get("Reference3").?);
                if (self.blocked) return "SHIORI/2.3 200 OK\r\nSentence: ignored\r\n\r\n";
            } else if (is(id, "OnAITalk")) {
                self.ai += 1;
                return "SHIORI/2.3 200 OK\r\nSentence: \r\n\r\n";
            } else if (is(id, "OnTalk")) {
                self.old += 1;
                if (self.old == 1) return "SHIORI/2.3 200 OK\r\nSentence: legacy\\e\r\n\r\n";
            } else return error.UnexpectedShioriRequest;
            return "SHIORI/2.3 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    var peer = Peer{};
    s.client = .{ .context = &peer, .call = Peer.exchange, .charset = "CP932", .legacy = "2.3" };
    s.stage.info.legacy = true;
    try s.timeEvent(a, 0, "OnMinuteChange");
    try std.testing.expectEqual(0, peer.ai);
    try s.userControl(a, .{ .kind = .talk_ghost });
    try s.timeEvent(a, 1000, "OnSecondChange");
    try std.testing.expectEqual(0, peer.ai);
    try s.timeEvent(a, 60_000, "OnMinuteChange");
    try std.testing.expectEqual(1, peer.ai);
    try std.testing.expect(!s.stage.player.busy and peer.old == 0);
    try s.userControl(a, .{ .kind = .compatible_mode });
    const personal = @import("settings/personal.zig");
    var edits = std.mem.tokenizeScalar(u8, try f.bridge.poll(a), '\n');
    while (edits.next()) |line| {
        const notice = try relay.decode(relay.Notice, a, line);
        try personal.remember(s.io, a, f.ghost.root, "first", notice.personal.?, .{});
    }
    f.bridge.config.identity.legacy = true;
    f.bridge.config.personal = try personal.load(s.io, a, f.ghost.root, "first", .{});
    try std.testing.expectEqual(t.TalkOptions{}, (try personal.load(s.io, a, f.ghost.root, "other", .{})).talk);
    const reopened = try Stage.init(&f.bridge, &f.ghost);
    s.stage.deinit();
    s.stage = reopened;
    try s.stage.publish(&s.properties, .{}, 0, &.{});
    var menu_view = f.bridge.take() orelse return error.MissingMenu;
    defer menu_view.memory.deinit();
    try std.testing.expectEqual(t.TalkOptions{ .talk_ghost = false, .compatible_mode = true }, menu_view.popup.?.talk);
    try s.timeEvent(a, 120_000, "OnMinuteChange");
    try s.advance(s.stage.player.due);
    try std.testing.expectEqualStrings("legacy", (try s.stage.player.actors(a))[0].text);
    try std.testing.expectEqual(2, peer.ai);
    try std.testing.expectEqual(1, peer.old);

    peer.blocked = true;
    s.setDialogueMode(.passive, 180_000);
    try s.timeEvent(a, 180_000, "OnMinuteChange");
    s.setDialogueMode(.normal, 180_000);
    s.minimized = true;
    try s.timeEvent(a, 240_000, "OnMinuteChange");
    s.minimized = false;
    try std.testing.expect(!s.stage.player.busy);
    try s.stage.start("\\q[Stay,pick]", false, 0);
    try s.timeEvent(a, 300_000, "OnMinuteChange");
    try s.advance(0);
    try s.timeEvent(a, 360_000, "OnMinuteChange");
    try std.testing.expect(s.stage.player.choices());
    try std.testing.expectEqual(2, peer.ai);
    try std.testing.expectEqual(1, peer.old);
    try s.interrupt(a);
    peer.blocked = false;
    try s.timeEvent(a, 420_000, "OnMinuteChange");
    try std.testing.expect(!s.stage.player.busy);
    try std.testing.expectEqual(2, peer.old);
    try s.userControl(a, .{ .kind = .talk_ghost });
    try s.timeEvent(a, 480_000, "OnMinuteChange");
    try std.testing.expectEqual(3, peer.ai);
    try std.testing.expectEqual(2, peer.old);
}

test "legacy dialogue switches only adapt local 3.0 random talk requests" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    var peer = AppearancePeer{ .turns = &.{
        .{ .id = "OnAITalk" },
        .{ .id = "OnTalk", .reply = "classic" },
        .{ .id = "OnAITalk" },
        .{ .id = "OnAITalk" },
    } };
    peer.attach(s);
    try s.userControl(a, .{ .kind = .compatible_mode });
    try s.stage.start("\\a", false, 0);
    try s.advance(0);
    try s.advance(s.stage.player.due);
    try std.testing.expectEqualStrings("classic", (try s.stage.player.actors(a))[0].text);
    try s.stage.start("\\a", true, 0);
    try s.advance(0);
    try s.userControl(a, .{ .kind = .compatible_mode });
    try s.stage.start("\\a", false, 0);
    try s.advance(0);
    try std.testing.expectEqual(0, peer.turns.len);
    try std.testing.expect(!s.stage.player.busy);
}

test "legacy dialogue switches keep 3.0 clock and AI replies authoritative" {
    const Peer = struct {
        minute: usize = 0,
        ai: usize = 0,

        fn exchange(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, frame);
            try std.testing.expectEqualStrings("3.0", msg.version);
            const id = msg.get("ID") orelse return error.MissingEvent;
            const empty = "SHIORI/3.0 204 No Content\r\n\r\n";
            if (is(id, "OnTranslate")) return empty;
            if (is(id, "OnMinuteChange")) {
                self.minute += 1;
                if (self.minute == 1) return "SHIORI/3.0 200 OK\r\nValue: clock\r\n\r\n";
                if (self.minute == 2) {
                    try std.testing.expectEqualStrings("NOTIFY", msg.method.?);
                    try std.testing.expectEqualStrings("0", msg.get("Reference3").?);
                    return "SHIORI/3.0 200 OK\r\nValue: ignored\r\n\r\n";
                }
                return empty;
            }
            if (!is(id, "OnAITalk")) return error.UnexpectedShioriRequest;
            try std.testing.expectEqualStrings("GET", msg.method.?);
            self.ai += 1;
            return "SHIORI/3.0 200 OK\r\nValue: requested\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const s = &f.session;
    var peer = Peer{};
    s.client = .{ .context = &peer, .call = Peer.exchange, .charset = "UTF-8" };
    try s.userControl(a, .{ .kind = .talk_ghost });
    try s.userControl(a, .{ .kind = .compatible_mode });
    try s.timeEvent(a, 60_000, "OnMinuteChange");
    try s.timeEvent(a, 120_000, "OnMinuteChange");
    try s.advance(s.stage.player.due);
    try std.testing.expectEqualStrings("clock", (try s.stage.player.actors(a))[0].text);
    try std.testing.expectEqual(0, peer.ai);
    s.hour_pending = true;
    try s.timeEvent(a, 180_000, "OnMinuteChange");
    try std.testing.expectEqual(0, peer.ai);
    s.hour_pending = false;
    try s.timeEvent(a, 240_000, "OnMinuteChange");
    try s.advance(s.stage.player.due);
    try std.testing.expectEqualStrings("requested", (try s.stage.player.actors(a))[0].text);
    try std.testing.expectEqual(1, peer.ai);
}

test "dialogue hover and selection use current link arguments and defer the hourly signal" {
    const Peer = struct {
        trace: std.ArrayList(u8) = .empty,
        fn call(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, frame);
            const id = msg.get("ID").?;
            if (is(id, "OnTranslate")) return "SHIORI/3.0 204 No Content\r\n\r\n";
            if (is(id, "OnMinuteChange") or is(id, "OnHourTimeSignal")) {
                try self.trace.print(a, "{s}:{s}:{s}:{s};", .{ msg.method.?, id, msg.get("Reference2").?, msg.get("Reference3").? });
            } else {
                try self.trace.print(a, "{s}:{s}:{s}:{s};", .{ id, msg.get("Reference0") orelse "", msg.get("Reference1") orelse "", msg.get("Reference2") orelse "" });
            }
            if (is(id, "OnMinuteChange")) return "SHIORI/3.0 200 OK\r\nValue: ignored\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var peer = Peer{};
    const s = &fixture.session;
    s.client = .{ .charset = "UTF-8", .context = &peer, .call = Peer.call };
    const stage = &s.stage;
    try stage.start("\\q[old,OnWrong]\\w1\\c\\_a[hint,1]A\\_a\\q[B,pick,2]\\*", false, 0);
    const stale = stage.generation;
    try s.advance(0);
    var windows = [_]screen.Window{
        .{ .scope = 0, .rect = .{ .x = -10, .w = 20, .h = 10 } },
        .{ .scope = 42, .rect = .{ .x = 10, .w = 20, .h = 10 } },
    };
    const sample: relay.Gesture = .{ .input = .{ .kind = .tick, .geometry = .{ .windows = &windows } } };
    try s.gesture(a, sample);
    try std.testing.expectEqual(0, peer.trace.items.len);
    windows[1].rect.x = 9;
    try s.gesture(a, sample);
    s.hour_pending = true;
    try s.timeEvent(a, 0, "OnMinuteChange");
    try s.timeEvent(a, 0, "OnHourTimeSignal");
    try std.testing.expect(s.hour_pending);
    var anchor = t.Hit{ .part = .balloon, .label = 0 };
    try s.advance(50);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = anchor, .generation = stale });
    anchor.link_revision = stage.player.linkRevision(0);
    const choice = t.Hit{ .part = .balloon, .label = 1, .link_revision = anchor.link_revision, .choice_revision = stage.player.link(0, 1).?.revision };
    const gen = stage.generation;
    try s.gesture(a, .{ .input = .{ .kind = .move }, .hit = anchor, .generation = gen });
    try s.fireHover(a, s.hover.?.at.?);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = anchor, .generation = gen });
    try s.gesture(a, .{ .input = .{ .kind = .move }, .hit = choice, .generation = gen });
    try s.fireHover(a, s.hover.?.at.?);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = choice, .generation = gen });
    try s.timeEvent(a, 1, "OnHourTimeSignal");
    try std.testing.expect(!s.hour_pending);
    try std.testing.expectEqualStrings("OnOverlap:0-42::;NOTIFY:OnMinuteChange:1:0;OnAnchorEnter:A:hint:1;OnAnchorHover:A:hint:1;OnAnchorSelectEx:A:hint:1;OnAnchorSelect:hint::;OnAnchorEnter:::;OnChoiceEnter:B:pick:2;OnChoiceHover:B:pick:2;OnChoiceSelectEx:B:pick:2;OnChoiceSelect:pick::;GET:OnHourTimeSignal:1:1;", peer.trace.items);
}

test "dialogue erasing a hidden or unrelated choice preserves the visible page and stationary hover" {
    const Peer = struct {
        hovered: usize = 0,
        chosen: usize = 0,
        fn call(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const id = (try @import("protocol.zig").parse(a, frame)).get("ID").?;
            if (is(id, "OnChoiceHover")) self.hovered += 1;
            if (is(id, "OnA")) self.chosen += 1;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const stage = &s.stage;
    var peer = Peer{};
    s.client = .{ .charset = "UTF-8", .context = &peer, .call = Peer.call };
    const hit: t.Hit = .{ .part = .balloon, .label = 0 };
    for ([_]Bytes{ "\\q[A,OnA]\\1\\b[-1]\\q[B,OnB]\\w9\\c\\x", "\\q[A,OnA]\\1\\q[B,OnB]\\w9\\c\\x" }, 1..) |script, n| {
        try stage.start(script, false, 0);
        try s.advance(0);
        try stage.publish(&s.properties, null, 0, &.{});
        var first = fixture.bridge.take().?;
        defer first.memory.deinit();
        try s.gesture(a, .{ .input = .{ .kind = .move }, .hit = hit, .generation = first.generation });
        const due = s.hover.?.at.?;
        try s.advance(450);
        try stage.publish(&s.properties, null, 0, &.{});
        const generation = if (fixture.bridge.take()) |snapshot| blk: {
            var next = snapshot;
            defer next.memory.deinit();
            break :blk next.generation;
        } else first.generation;
        try std.testing.expectEqual(first.generation, generation);
        try s.fireHover(a, due);
        try std.testing.expectEqual(n, peer.hovered);
        try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = hit, .generation = generation });
        try std.testing.expectEqual(n, peer.chosen);
    }
}

test "dialogue idle ValueNotify balloon changes refresh hit revisions without disturbing other scopes" {
    const Peer = struct {
        chosen: bool = false,
        fn call(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const id = (try @import("protocol.zig").parse(a, frame)).get("ID").?;
            if (is(id, "OnChoiceSelectEx")) return "SHIORI/3.0 204 No Content\r\nValueNotify: \\![set,property,currentghost.balloon.scope(0).num,-1]\\![set,property,currentghost.balloon.scope(0).num,0]\r\n\r\n";
            if (is(id, "OnChoiceSelect")) return error.StaleFallback;
            if (is(id, "HidePartner")) return "SHIORI/3.0 204 No Content\r\nValueNotify: \\![set,property,currentghost.balloon.scope(1).num,-1]\r\n\r\n";
            if (is(id, "RefreshPrimary")) return "SHIORI/3.0 204 No Content\r\nValueNotify: \\![set,property,currentghost.balloon.scope(0).num,-1]\\![set,property,currentghost.balloon.scope(0).num,0]\r\n\r\n";
            if (is(id, "OnChoose")) self.chosen = true;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const stage = &s.stage;
    var peer = Peer{};
    s.client = .{ .charset = "UTF-8", .context = &peer, .call = Peer.call };
    try stage.start("\\q[Choose,OnChoose]\\1\\q[Other,OnOther]\\*", false, 0);
    try s.advance(0);
    try stage.publish(&s.properties, null, 0, &.{});
    var initial = fixture.bridge.take().?;
    defer initial.memory.deinit();
    var hit: t.Hit = .{ .part = .balloon, .label = 0, .link_revision = initial.scene.actors[0].link_revision };
    try s.gesture(a, .{ .input = .{ .kind = .move }, .hit = hit, .generation = initial.generation });
    _ = try s.send(a, .{ .id = "HidePartner" });
    try s.advance(1);
    try stage.publish(&s.properties, null, 0, &.{});
    var hidden = fixture.bridge.take() orelse return error.MissingHiddenFrame;
    defer hidden.memory.deinit();
    try std.testing.expectEqual(-1, hidden.scene.actors[1].balloon);
    try std.testing.expect(s.hover != null);
    _ = try s.send(a, .{ .id = "RefreshPrimary" });
    try s.advance(2);
    try stage.publish(&s.properties, null, 0, &.{});
    var refreshed = fixture.bridge.take() orelse return error.MissingRestoredFrame;
    defer refreshed.memory.deinit();
    try std.testing.expectEqual(0, refreshed.scene.actors[0].balloon);
    try std.testing.expect(s.hover == null);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = hit, .generation = initial.generation });
    try std.testing.expect(!peer.chosen);
    hit.link_revision = refreshed.scene.actors[0].link_revision;
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = hit, .generation = refreshed.generation });
    try std.testing.expect(peer.chosen);

    // A nested ValueNotify can retire a choice without replacing the script.
    const now = relay.time(s.io);
    try stage.start("\\q[Choose,ordinary]\\_w[1000]", false, now);
    try s.advance(now);
    hit.link_revision = stage.player.linkRevision(0);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = hit, .generation = stage.generation });
    try std.testing.expectEqualStrings("ordinary", stage.player.link(0, 0).?.id);
    try std.testing.expect(hit.link_revision != stage.player.linkRevision(0));
}

test "dialogue confidential dismissal keeps raised and delayed replies out of other Ghost talk" {
    const Peer = struct {
        followed: bool = false,
        delayed: bool = false,
        fn call(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, frame);
            const id = msg.get("ID").?;
            if (is(id, "OnBalloonClose")) return "SHIORI/3.0 204 No Content\r\nValueNotify: \\![raise,OnFollow,private]\r\n\r\n";
            if (is(id, "OnFollow")) {
                self.followed = is(msg.get("Reference0") orelse "", "private");
                return "SHIORI/3.0 200 OK\r\nValue: next\\![timerraise,50,1,OnLater,private]\r\n\r\n";
            }
            if (is(id, "OnLater")) {
                self.delayed = is(msg.get("Reference0") orelse "", "private");
                return "SHIORI/3.0 200 OK\r\nValue: done\r\n\r\n";
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var peer = Peer{};
    s.client = .{ .charset = "UTF-8", .context = &peer, .call = Peer.call };
    s.stage.info.others = &.{"Listener"};
    try s.play(a, .{ .id = "OnCode", .confidential = true }, "private", .replace, 0);
    try s.advance(s.stage.player.due);
    try s.userControl(a, .{ .kind = .hide_balloon });
    try std.testing.expect(peer.followed);
    try s.advance(s.stage.player.due);
    try s.play(a, .{ .id = "OnPublic" }, "visible", .replace, 0);
    try s.advance(s.stage.player.due);
    const visible = try fixture.bridge.poll(a);
    try std.testing.expect(std.mem.find(u8, visible, "OnPublic") != null and std.mem.find(u8, visible, "private") == null);
    try s.scheduled(a, s.timers.next().?);
    try s.advance(s.stage.player.due);
    try std.testing.expect(peer.delayed);
    try std.testing.expect((try fixture.bridge.poll(a)).len == 0);
}

test "frozen active link erasure rejects a reused click and delayed hover even when playback fails" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const Recorder = struct {
        calls: usize = 0,
        fn exchange(ctx: *anyopaque, _: Allocator, _: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    const script = "\\__q[OnOld]A\\_w[100]\\![lock,balloonrepaint,manual]\\c[char,1]\\__q\\q[B,OnNew]";
    const overflow = "\\p[1]\\p[2]\\p[3]\\p[4]\\p[5]\\p[6]\\p[7]\\p[8]\\p[9]\\p[10]\\p[11]\\p[12]\\p[13]\\p[14]\\p[15]\\p[16]";
    const hide = "\\q[A,OnOld]\\_w[100]\\![lock,balloonrepaint,manual]\\b[-1]\\c\\b[0]\\q[B,OnNew]\\_w[100]";
    for ([_]Bytes{ script ++ "\\_w[100]", script ++ overflow, hide }) |source| {
        var fixture: ExplorerTest = undefined;
        try fixture.init(a, tmp.dir);
        defer fixture.deinit();
        const s = &fixture.session;
        var recorder: Recorder = .{};
        s.client.context = &recorder;
        s.client.call = Recorder.exchange;
        try s.stage.start(source, false, 0);
        try s.advance(0);
        const page = s.stage.generation;
        const hit: t.Hit = .{ .part = .balloon, .label = 0 };
        try s.gesture(a, .{ .input = .{ .kind = .move }, .hit = hit, .generation = page });
        const due = s.hover.?.at.?;
        const before = recorder.calls;
        if (std.mem.endsWith(u8, source, overflow)) {
            try std.testing.expectError(error.ScriptLimit, s.advance(100));
        } else try s.advance(100);
        try std.testing.expectEqualStrings("OnNew", s.stage.player.link(0, 0).?.id);
        try s.fireHover(a, due);
        try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = hit, .generation = page });
        try std.testing.expectEqual(before, recorder.calls);
        try std.testing.expect(s.hover == null);
    }
}

test "unrelated link edits keep pending hover and hidden edits do not retire the current page" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    try s.stage.start("\\q[A,OnOld]\\1\\b[-1]\\q[B,OnOther]\\_w[10]\\c\\_w[10]\\b[0]\\q[C,OnThird]\\_w[10]\\c", false, 0);
    try s.advance(0);
    const page = s.stage.generation;
    try s.gesture(a, .{ .input = .{ .kind = .move }, .hit = .{ .part = .balloon, .label = 0 }, .generation = page });
    const due = s.hover.?.at.?;
    try s.advance(10);
    try std.testing.expectEqual(page, s.stage.generation);
    try s.advance(20);
    try s.advance(30);
    try std.testing.expectEqual(due, s.hover.?.at.?);
}

test "keys queued by a password editor do not become OnKeyPress after a frozen close" {
    const Recorder = struct {
        keys: usize = 0,
        fn exchange(ctx: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, raw, "ID: OnKeyPress\r\n") != null) self.keys += 1;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var recorder: Recorder = .{};
    s.client.context = &recorder;
    s.client.call = Recorder.exchange;
    try s.stage.start("\\![open,passwordinput,OnCode,-1]\\_w[10]\\![lock,balloonrepaint,manual]\\![close,inputbox,OnCode]\\_w[10]\\![unlock,balloonrepaint]", false, 0);
    try s.advance(0);
    try s.stage.publish(&s.properties, null, 0, &.{});
    var displayed = fixture.bridge.take().?;
    defer displayed.memory.deinit();
    try std.testing.expect(displayed.input);
    var key: relay.Gesture = .{ .input = .{ .kind = .key, .vk = 'A' }, .editor_serial = displayed.editor_serial, .generation = displayed.generation };
    try s.advance(10);
    try std.testing.expect(!s.stage.prompt.active());
    try s.gesture(a, key);
    try s.advance(20);
    try s.gesture(a, key);
    try std.testing.expectEqual(0, recorder.keys);
    key.editor_serial = 0;
    try s.gesture(a, key);
    try std.testing.expectEqual(1, recorder.keys);
}

test "slider pointer captures scaled motion and outside release without moving or accepting the balloon" {
    const Desktop = @import("desktop.zig").Desktop;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const stage = &s.stage;
    var jobs: [12]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    defer fixture.bridge.finish();
    var ui = Desktop.init(&fixture.bridge, .{ .name = "Test", .path = fixture.ghost.root });
    defer ui.deinit();
    const tick: t.Input = .{ .kind = .tick, .area = .{ .w = 1000, .h = 700 } };
    const window: t.WindowId = .{ .part = .balloon };
    stage.display.balloon_scale = 200;
    try stage.start("\\![open,sliderinput,level,--text=\"-5,-20,-1\"]", false, 0);
    try s.advance(0);
    try stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    const origin = ui.view.frames[1].position;
    const start: t.Point = .{ .x = 16, .y = 28 };
    const down = t.Input{ .kind = .down, .window = window, .point = start };
    const press = try Desktop.update(&ui, down);
    try std.testing.expect(!press.draggable);
    try drainGestures(a, s);
    try std.testing.expectEqualStrings("-20", stage.prompt.text.items);
    _ = try Desktop.update(&ui, .{ .kind = .leave, .window = window });
    _ = try Desktop.update(&ui, .{ .kind = .move, .window = window, .point = .{ .x = 270, .y = -90 } });
    try drainGestures(a, s);
    try std.testing.expectEqualStrings("-10", stage.prompt.text.items);
    try stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    try std.testing.expectEqual(origin, ui.view.frames[1].position);
    _ = try Desktop.update(&ui, .{ .kind = .up, .window = window, .point = .{ .x = 800, .y = -100 } });
    _ = try Desktop.update(&ui, .{ .kind = .move, .window = window, .point = start });
    try drainGestures(a, s);
    try std.testing.expectEqualStrings("-1", stage.prompt.text.items);
    _ = try Desktop.update(&ui, .{ .kind = .key, .vk = 37 });
    try drainGestures(a, s);
    try std.testing.expectEqualStrings("-2", stage.prompt.text.items);
    const ok = t.Point{ .x = 556, .y = 28 };
    _ = try Desktop.update(&ui, .{ .kind = .down, .window = window, .point = ok });
    _ = try Desktop.update(&ui, .{ .kind = .up, .window = window, .point = ok });
    try drainGestures(a, s);
    try std.testing.expect(!stage.prompt.active());
}

test "slider rapid second press captures motion and the final outside release" {
    const Desktop = @import("desktop.zig").Desktop;
    const native = @import("preview/common.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const stage = &s.stage;
    var jobs: [12]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    defer fixture.bridge.finish();
    var ui = Desktop.init(&fixture.bridge, .{ .name = "Test", .path = fixture.ghost.root });
    defer ui.deinit();
    const tick: t.Input = .{ .kind = .tick, .area = .{ .w = 800, .h = 600 } };
    const window: t.WindowId = .{ .part = .balloon };
    try stage.start("\\![open,sliderinput,level,,0,0,100]", false, 0);
    try s.advance(0);
    const point: t.Point = .{ .x = 131, .y = 14 };
    var buttons: native.Buttons = .{};
    for (0..2) |i| {
        try stage.publish(&s.properties, null, 0, &.{});
        _ = try Desktop.update(&ui, tick);
        const kind: @FieldType(t.Input, "kind") = if (i == 0) .down else .double_click;
        const update = try Desktop.update(&ui, .{ .kind = kind, .window = window, .point = point });
        buttons.press(0, point, .from(kind, &update));
        if (i == 1) {
            try drainGestures(a, s);
            try std.testing.expectEqualStrings("50", stage.prompt.text.items);
            const outside: t.Point = .{ .x = -100, .y = 65 };
            try std.testing.expect(!buttons.move(outside));
            _ = try Desktop.update(&ui, .{ .kind = .move, .window = window, .point = outside });
            try drainGestures(a, s);
            try std.testing.expectEqualStrings("0", stage.prompt.text.items);
        }
        var up = buttons.release(0, if (i == 0) point else .{ .x = 400 }) orelse return error.MissingRelease;
        up.window = window;
        _ = try Desktop.update(&ui, up);
        try drainGestures(a, s);
        try std.testing.expectEqualStrings(if (i == 0) "50" else "100", stage.prompt.text.items);
        // Move the thumb without moving the pointer. The next rapid press
        // must update the rail immediately, before any motion or release.
        if (i == 0) try s.gesture(a, .{ .input = .{ .kind = .key, .vk = 36 }, .editor_serial = stage.prompt.serial });
    }
}

test "slider release cannot edit a reopened ID, a lost capture or an expired prompt" {
    const Desktop = @import("desktop.zig").Desktop;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const bitmap = try @import("surface/model.zig").Bitmap.init(a, 20, 30);
    @memset(bitmap.pixels, .{ .r = 255, .g = 255, .b = 255, .a = 255 });
    bitmap.pixels[0].r = 0;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "surface0.png", .data = try @import("surface/image.zig").encode(a, bitmap) });
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const stage = &s.stage;
    var jobs: [12]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    defer fixture.bridge.finish();
    var ui = Desktop.init(&fixture.bridge, .{ .name = "Test", .path = fixture.ghost.root });
    defer ui.deinit();
    const tick: t.Input = .{ .kind = .tick, .area = .{ .w = 800, .h = 600 } };
    const window: t.WindowId = .{ .part = .balloon };
    const down = t.Input{ .kind = .down, .window = window, .point = .{ .x = 8, .y = 14 } };
    const outside = t.Input{ .kind = .up, .window = window, .point = .{ .x = std.math.maxInt(i32) } };
    const cmd: t.Control = .{ .kind = .input, .value = "level", .args = &.{ "open", "sliderinput", "level", "", "3", "-2147483648", "2147483647" } };
    _ = try s.control(a, cmd);
    try stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    _ = try Desktop.update(&ui, down);
    try drainGestures(a, s);
    try std.testing.expectEqualStrings("-2147483648", stage.prompt.text.items);
    _ = try Desktop.update(&ui, .{ .kind = .move, .window = window, .point = outside.point });
    _ = try s.control(a, cmd);
    try drainGestures(a, s);
    try stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    _ = try Desktop.update(&ui, outside);
    try drainGestures(a, s);
    try std.testing.expectEqualStrings("3", stage.prompt.text.items);
    // The exact draft may lie between two pointer steps. Grabbing just
    // off the thumb's center must not round it to a different value.
    const edge: t.Point = .{ .x = 135, .y = 14 };
    _ = try Desktop.update(&ui, .{ .kind = .down, .window = window, .point = edge });
    _ = try Desktop.update(&ui, .{ .kind = .up, .window = window, .point = edge });
    try drainGestures(a, s);
    try std.testing.expectEqualStrings("3", stage.prompt.text.items);
    _ = try Desktop.update(&ui, down);
    _ = try Desktop.update(&ui, .{ .kind = .focus_lost, .window = window });
    _ = try Desktop.update(&ui, outside);
    try drainGestures(a, s);
    try std.testing.expectEqualStrings("-2147483648", stage.prompt.text.items);
    _ = try Desktop.update(&ui, down);
    _ = try Desktop.update(&ui, outside);
    try drainGestures(a, s);
    try std.testing.expectEqualStrings("2147483647", stage.prompt.text.items);
    stage.prompt.expires = 0;
    _ = try Desktop.update(&ui, down);
    try drainGestures(a, s);
    try std.testing.expect(!stage.prompt.active());
    try stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    try std.testing.expect(ui.view.frames[1].bitmap == null);
    // GTK can unmap the balloon and drop the physical release. Independent
    // Shell motion must work without a fresh button press.
    _ = try Desktop.update(&ui, .{ .kind = .move, .point = .{ .x = 5, .y = 7 } });
    try drainGestures(a, s);
    try std.testing.expectEqual(.shell, s.pointer.part);
    try std.testing.expectEqual(t.Point{ .x = 5, .y = 7 }, s.pointer.point);
    // If a release does arrive, it must not dismiss the next dialogue.
    try stage.start("Later", false, 1);
    try s.advance(1);
    try stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    const late = t.Input{ .kind = .up, .window = window, .point = down.point };
    _ = try Desktop.update(&ui, late);
    try drainGestures(a, s);
    try std.testing.expectEqualStrings("Later", (try stage.player.actors(a))[0].text);
    _ = try Desktop.update(&ui, down);
    _ = try Desktop.update(&ui, late);
    try drainGestures(a, s);
    try std.testing.expectEqual(0, (try stage.player.actors(a))[0].text.len);
}

test "editor input follows its instance across silent script replacements and rejects stale queued text" {
    const Desktop = @import("desktop.zig").Desktop;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const stage = &s.stage;
    var jobs: [8]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    defer fixture.bridge.finish();
    var ui = Desktop.init(&fixture.bridge, .{ .name = "Test", .path = fixture.ghost.root });
    defer ui.deinit();
    const tick: t.Input = .{ .kind = .tick, .area = .{ .w = 800, .h = 600 } };
    stage.talk_window = .{ .raise = .always };
    try stage.start("\\![open,passwordinput,OnCode,-1]", false, 0);
    try s.advance(0);
    try stage.publish(&s.properties, null, 0, &.{});
    const editor = try Desktop.update(&ui, tick);
    try std.testing.expect(editor.text_input);
    try std.testing.expectEqual(null, editor.speech_order);

    try stage.start("\\C\\_w[60000]", false, 10);
    try s.advance(10);
    try stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    _ = try Desktop.update(&ui, .{ .kind = .text, .text = "a" });
    try drainGestures(a, s);
    try std.testing.expectEqual(1, stage.prompt.count);

    // A release queued just before repaint was frozen cannot submit a
    // partially updated draft, even if the editor is still the same one.
    stage.player.balloon_lock = .manual;
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon, .editor = .ok, .editor_serial = stage.prompt.serial }, .generation = stage.generation });
    try std.testing.expect(stage.prompt.active());
    stage.player.balloon_lock = .unlocked;
    // Reopening the very same ID is still a different editor. Neither
    // pending text nor an old Enter may submit to the new question.
    _ = try Desktop.update(&ui, .{ .kind = .text, .text = "b" });
    _ = try Desktop.update(&ui, .{ .kind = .key, .vk = 13 });
    _ = try s.control(a, .{ .kind = .input, .value = "OnCode", .args = &.{ "open", "passwordinput", "OnCode", "-1" } });
    try drainGestures(a, s);
    try std.testing.expect(stage.prompt.active());
    try std.testing.expectEqual(0, stage.prompt.count);
    try stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    _ = try Desktop.update(&ui, .{ .kind = .text, .text = "c" });
    try drainGestures(a, s);
    try std.testing.expectEqual(1, stage.prompt.count);
}

test "desktop frozen partner edits leave primary choices live and reject stale presses" {
    const Desktop = @import("desktop.zig").Desktop;
    const Recorder = struct {
        primary: usize = 0,
        replacement: usize = 0,
        entered: usize = 0,

        fn exchange(ctx: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, raw, "ID: OnKeep\r\n") != null) self.primary += 1;
            if (std.mem.find(u8, raw, "ID: OnNew\r\n") != null) self.replacement += 1;
            if (std.mem.find(u8, raw, "ID: OnChoiceEnter\r\n") != null) self.entered += 1;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const stage = &s.stage;
    var recorder: Recorder = .{};
    s.client.context = &recorder;
    s.client.call = Recorder.exchange;
    var jobs: [8]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    defer fixture.bridge.finish();
    var ui = Desktop.init(&fixture.bridge, .{ .name = "Test", .path = fixture.ghost.root });
    defer ui.deinit();
    const tick: t.Input = .{ .kind = .tick, .area = .{ .w = 800, .h = 600 } };
    try stage.start("\\q[A,OnKeep]\\1\\q[B,OnOld]\\_w[10]\\![lock,balloonrepaint,manual]\\b[-1]\\_w[10]\\c\\b[0]\\q[C,OnNew]\\_w[10]", false, 0);
    try s.advance(0);
    try stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    const bounds = ui.view.hits[0].targets[0].bounds;
    const point: t.Point = .{ .x = bounds.left, .y = bounds.top };
    const primary: t.WindowId = .{ .part = .balloon };
    const partner: t.WindowId = .{ .part = .balloon, .scope = 1 };
    _ = try Desktop.update(&ui, .{ .kind = .down, .window = primary, .point = point });
    for ([_]u64{ 10, 20 }) |now| {
        try s.advance(now);
        try stage.publish(&s.properties, null, 0, &.{});
        _ = try Desktop.update(&ui, tick);
    }
    try std.testing.expect((try Desktop.update(&ui, .{ .kind = .move, .window = partner, .point = point })).feedback.?.cursor.shape == .finger);
    _ = try Desktop.update(&ui, .{ .kind = .up, .window = primary, .point = point });
    try drainGestures(a, s);
    try std.testing.expectEqual(0, recorder.entered);
    try std.testing.expectEqual(1, recorder.primary);

    // Reuse the same label number under a held button. A release cannot
    // select new pixels, but a fresh press on those pixels can.
    const now = relay.time(s.io);
    try stage.start("\\![unlock,balloonrepaint]\\q[A,OnOld]\\_w[10]\\c\\q[B,OnNew]", false, now);
    try s.advance(now);
    try stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    const down: t.Input = .{ .kind = .down, .window = primary, .point = point };
    const up: t.Input = .{ .kind = .up, .window = primary, .point = point };
    _ = try Desktop.update(&ui, down);
    try s.advance(now + 10);
    try stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    _ = try Desktop.update(&ui, up);
    try drainGestures(a, s);
    try std.testing.expectEqual(0, recorder.replacement);
    _ = try Desktop.update(&ui, down);
    _ = try Desktop.update(&ui, up);
    try drainGestures(a, s);
    try std.testing.expectEqual(1, recorder.replacement);
}

const PointerPeer = struct {
    frames: std.ArrayList(@import("protocol.zig").Message) = .empty,
    reply: Bytes = "",
    leave_on_move: ?*relay.Bridge = null,

    fn connect(self: *@This(), fixture: *ExplorerTest) *Session {
        fixture.session.client = .{ .charset = "UTF-8", .context = self, .call = exchange };
        fixture.session.stage.ghost_menu = false;
        return &fixture.session;
    }

    fn exchange(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        const msg = try @import("protocol.zig").parse(a, raw);
        const id = msg.get("ID") orelse return error.MissingEvent;
        if (!is(id, "OnTranslate")) try self.frames.append(a, msg);
        if (is(id, "OnMouseMove")) {
            if (self.leave_on_move) |bridge| try bridge.post(.{ .input = .{ .kind = .leave } });
        }
        if (is(id, "OnMouseUp") and is(self.reply, "OnNested"))
            return "SHIORI/3.0 204 No Content\r\nValueNotify: \\![raise,OnNested]\r\n\r\n";
        if (is(id, self.reply)) return "SHIORI/3.0 200 OK\r\nValue: handled\r\n\r\n";
        return "SHIORI/3.0 204 No Content\r\n\r\n";
    }

    fn expect(self: *@This(), ids: []const Bytes) !void {
        try std.testing.expectEqual(ids.len, self.frames.items.len);
        for (self.frames.items, ids) |msg, id| try std.testing.expectEqualStrings(id, msg.get("ID").?);
        self.frames.clearRetainingCapacity();
    }

    fn arguments(self: *@This(), index: usize, expected: []const Bytes) !void {
        const msg = self.frames.items[index];
        var buf: [32]u8 = undefined;
        for (expected, 0..) |value, i| {
            const name = try std.fmt.bufPrint(&buf, "Reference{d}", .{i});
            try std.testing.expectEqualStrings(value, msg.get(name) orelse return error.MissingArgument);
        }
        try std.testing.expect(msg.get(try std.fmt.bufPrint(&buf, "Reference{d}", .{expected.len})) == null);
    }
};

test "resident pointer dispatches Ex first, preserves middle compatibility and honors replies before clicks and menus" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var peer: PointerPeer = .{};
    const s = peer.connect(&fixture);
    const hit: t.Hit = .{ .part = .shell, .scope = 2, .point = .{ .x = 5, .y = 8 }, .region = .{ .name = "Hat" } };
    for ([_]u8{ 2, 3, 4 }) |b| {
        try s.gesture(a, .{ .input = .{ .kind = .down, .button = b }, .hit = hit });
        try s.gesture(a, .{ .input = .{ .kind = .up, .button = b }, .hit = hit });
        if (b == 2) {
            try peer.arguments(0, &.{ "5", "8", "0", "2", "Hat", "middle", "mouse" });
            try peer.arguments(5, &.{ "5", "8", "0", "2", "Hat", "2", "mouse" });
            try peer.expect(&.{ "OnMouseDownEx", "OnMouseDown", "OnMouseUpEx", "OnMouseUp", "OnMouseClickEx", "OnMouseClick" });
        } else {
            try peer.arguments(2, &.{ "5", "8", "0", "2", "Hat", if (b == 3) "xbutton1" else "xbutton2", "mouse" });
            try peer.expect(&.{ "OnMouseDownEx", "OnMouseUpEx", "OnMouseClickEx" });
        }
    }
    peer.reply = "OnMouseUpEx";
    try s.gesture(a, .{ .input = .{ .kind = .up, .button = 2 }, .hit = hit });
    try peer.expect(&.{"OnMouseUpEx"});
    peer.reply = "OnMouseClickEx";
    try s.gesture(a, .{ .input = .{ .kind = .up, .button = 2 }, .hit = hit });
    try peer.expect(&.{ "OnMouseUpEx", "OnMouseUp", "OnMouseClickEx" });
    peer.reply = "OnMouseUp";
    const right: relay.Gesture = .{ .input = .{ .kind = .up, .button = 1, .point = .{ .x = 17 } }, .hit = hit };
    try s.gesture(a, right);
    try peer.expect(&.{"OnMouseUp"});
    try std.testing.expect(fixture.bridge.take() == null);
    peer.reply = "OnNested";
    try s.gesture(a, right);
    try peer.expect(&.{ "OnMouseUp", "OnNested" });
    try std.testing.expect(fixture.bridge.take() == null);
    peer.reply = "";
    var blocked = right;
    blocked.hit.region.nocontextmenu = true;
    try s.gesture(a, blocked);
    try peer.expect(&.{ "OnMouseUp", "OnMouseClick" });
    try std.testing.expect(fixture.bridge.take() == null);
    try s.gesture(a, right);
    try peer.expect(&.{ "OnMouseUp", "OnMouseClick", "sakura.defaultx", "sakura.defaultleft", "sakura.defaulty", "sakura.defaulttop" });
    var view = fixture.bridge.take() orelse return error.MissingMenu;
    defer view.memory.deinit();
    try std.testing.expectEqual(2, view.popup.?.scope);
    try std.testing.expectEqual(17, view.popup.?.point.x);

    try s.gesture(a, .{ .input = .{ .kind = .key, .vk = 'G', .ctrl = true, .alt = true, .repeat = 5, .window = .{ .scope = 3 } } });
    try peer.arguments(0, &.{ "g", "71", "5", "3", "ctrl,alt" });
    try peer.expect(&.{"OnKeyPress"});
}

test "resident pointer extends native pairs, falls back by parity, stops on reply and resets on a drag or timeout" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var peer: PointerPeer = .{};
    const s = peer.connect(&fixture);
    const hit: t.Hit = .{ .part = .shell };
    const up: relay.Gesture = .{ .input = .{ .kind = .up, .button = 4 }, .hit = hit, .at = 120 };
    const pair: relay.Gesture = .{ .input = .{ .kind = .double_click, .button = 4 }, .hit = hit, .at = 120 };
    try s.gesture(a, up);
    try s.gesture(a, pair);
    try s.gesture(a, up);
    try s.gesture(a, pair);
    try peer.arguments(4, &.{ "0", "0", "0", "0", "", "xbutton2", "mouse", "3" });
    try peer.arguments(6, &.{ "0", "0", "0", "0", "", "xbutton2", "mouse", "4" });
    try peer.expect(&.{ "OnMouseUpEx", "OnMouseClickEx", "OnMouseDoubleClickEx", "OnMouseUpEx", "OnMouseMultipleClickEx", "OnMouseClickEx", "OnMouseMultipleClickEx", "OnMouseDoubleClickEx" });
    peer.reply = "OnMouseMultipleClickEx";
    try s.gesture(a, up);
    try peer.arguments(1, &.{ "0", "0", "0", "0", "", "xbutton2", "mouse", "5" });
    try peer.expect(&.{ "OnMouseUpEx", "OnMouseMultipleClickEx" });
    var late = up;
    late.at = 3000;
    try s.gesture(a, late);
    try peer.expect(&.{ "OnMouseUpEx", "OnMouseClickEx" });

    const left: relay.Gesture = .{ .input = .{ .kind = .up }, .hit = hit, .at = 3100 };
    try s.gesture(a, .{ .input = .{ .kind = .double_click }, .hit = hit, .at = 3050 });
    try s.gesture(a, left);
    try peer.arguments(2, &.{ "0", "0", "0", "0", "", "0", "mouse", "3" });
    try peer.expect(&.{ "OnMouseDoubleClick", "OnMouseUp", "OnMouseMultipleClick", "OnMouseClick" });
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = hit, .moved = true, .at = 3100 });
    try s.gesture(a, left);
    try peer.expect(&.{ "OnMouseUp", "OnMouseUp", "OnMouseClick" });
}

test "resident pointer hover owns the last region, fires once and disarms on leave, lost focus or critical input" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var peer: PointerPeer = .{};
    const s = peer.connect(&fixture);
    var name = "Hat".*;
    var motion: relay.Gesture = .{ .input = .{ .kind = .move }, .hit = .{ .part = .shell, .scope = 1, .region = .{ .name = &name } } };
    try s.move(a, motion, 0);
    motion.hit.point.x = 10;
    try s.move(a, motion, 400);
    @memset(&name, 'x');
    try s.fireHover(a, 500);
    try peer.expect(&.{ "OnMouseEnterAll", "OnMouseEnter", "OnMouseMove", "OnMouseMove" });
    try s.fireHover(a, 900);
    try s.fireHover(a, 2000);
    try peer.arguments(0, &.{ "10", "0", "0", "1", "Hat", "0", "mouse" });
    try peer.expect(&.{"OnMouseHover"});

    motion.hit.region.name = "Hat";
    for ([_]@FieldType(t.Input, "kind"){ .leave, .focus_lost }) |kind| {
        motion.hit.point.x += 1;
        try s.gesture(a, motion);
        try s.gesture(a, .{ .input = .{ .kind = kind } });
        try s.fireHover(a, std.math.maxInt(u64));
        if (kind == .leave) try peer.expect(&.{ "OnMouseMove", "OnMouseLeave", "OnMouseLeaveAll" }) else try peer.expect(&.{ "OnMouseEnterAll", "OnMouseEnter", "OnMouseMove", "OnMouseLeave", "OnMouseLeaveAll" });
    }
    try s.gesture(a, motion);
    s.stage.player.critical = true;
    try s.gesture(a, .{ .input = .{ .kind = .leave } });
    s.stage.player.critical = false;
    try s.fireHover(a, std.math.maxInt(u64));
    try peer.expect(&.{ "OnMouseEnterAll", "OnMouseEnter", "OnMouseMove" });
}

test "resident pointer skips an expired hover when a leave queued during OnMouseMove" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var jobs: [4]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    defer fixture.bridge.finish();
    var peer: PointerPeer = .{ .leave_on_move = &fixture.bridge };
    const s = peer.connect(&fixture);

    // A synchronous SHIORI response can finish after the deadline but
    // before the next FIFO job is consumed by the interpreter.
    try s.move(a, .{ .input = .{ .kind = .move }, .hit = .{ .part = .shell } }, 100);
    try s.fireHover(a, 700);
    try peer.expect(&.{ "OnMouseEnterAll", "OnMouseMove" });
    try drainGestures(a, s);
    try s.fireHover(a, 1200);
    try peer.expect(&.{"OnMouseLeaveAll"});

    peer.leave_on_move = null;
    try s.move(a, .{ .input = .{ .kind = .move }, .hit = .{ .part = .shell } }, 1300);
    try s.fireHover(a, 1800);
    try peer.expect(&.{ "OnMouseEnterAll", "OnMouseMove", "OnMouseHover" });

    try s.stage.start("\\q[Next,OnNext]\\_w[1000]", false, 1800);
    try s.advance(1800);
    try s.move(a, .{ .input = .{ .kind = .move }, .hit = .{ .part = .balloon, .label = 0 }, .generation = s.stage.generation }, 1900);
    try peer.expect(&.{ "OnChoiceEnter", "OnMouseLeaveAll" });
    try fixture.bridge.post(.{ .input = .{ .kind = .leave } });
    try s.fireHover(a, 2500);
    try peer.expect(&.{});
    try drainGestures(a, s);
    try peer.expect(&.{"OnChoiceEnter"});
}

test "resident pointer nodrag suppresses left but not right drag notifications and preserves outside touch releases" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var peer: PointerPeer = .{};
    const s = peer.connect(&fixture);
    const edge: t.Hit = .{ .part = .shell, .scope = 2, .point = .{ .x = -3 }, .region = .{ .name = "Arm", .nodrag = true } };
    const down: relay.Gesture = .{ .input = .{ .kind = .down, .touch = true }, .hit = edge };
    const other: t.Hit = .{ .part = .shell, .scope = 2, .point = .{ .x = 13 } };
    try s.gesture(a, down);
    try s.gesture(a, .{ .input = .{ .kind = .up, .touch = true, .point = .{ .x = 8 } }, .hit = other, .moved = true });
    try peer.expect(&.{ "OnMouseDown", "OnMouseGesture", "OnMouseGesture", "OnMouseUp" });

    // The same collision only blocks left-button window movement.
    try s.gesture(a, .{ .input = .{ .kind = .down, .button = 1 }, .hit = edge });
    try s.gesture(a, .{ .input = .{ .kind = .up, .button = 1, .point = .{ .x = 8 } }, .hit = other, .moved = true });
    try peer.expect(&.{ "OnMouseDown", "OnMouseDragStart", "OnMouseGesture", "OnMouseGesture", "OnMouseDragEnd", "OnMouseUp" });
    try std.testing.expect(fixture.bridge.take() == null);

    var release = edge;
    release.point.x = -5;
    try s.gesture(a, down);
    try s.gesture(a, .{ .input = .{ .kind = .up, .touch = true, .point = .{ .x = -1 } }, .hit = release, .moved = true });
    try peer.arguments(1, &.{ "-5", "0", "0", "2", "Arm", "0", "touch" });
    try peer.expect(&.{ "OnMouseDown", "OnMouseUp" });
}

test "resident pointer gestures retain their origin across captures, suppress click and honor passive and touch fallback" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var peer: PointerPeer = .{};
    const s = peer.connect(&fixture);
    var start = "Arm".*;
    const down: t.Hit = .{ .part = .shell, .point = .{ .x = 10, .y = 20 }, .region = .{ .name = &start } };
    const outside: t.Hit = .{ .point = .{ .x = 30, .y = 0 } };
    try s.gesture(a, .{ .input = .{ .kind = .down, .button = 1, .point = down.point }, .hit = down });
    @memset(&start, 'x');
    try s.gesture(a, .{ .input = .{ .kind = .move, .point = outside.point }, .hit = outside });
    try s.gesture(a, .{ .input = .{ .kind = .wheel, .wheel = 1 }, .hit = .{ .part = .shell } });
    try s.gesture(a, .{ .input = .{ .kind = .wheel, .wheel = -1 }, .hit = .{ .part = .balloon } });
    try s.gesture(a, .{ .input = .{ .kind = .up, .button = 1, .point = outside.point }, .hit = outside, .moved = true });
    try peer.arguments(1, &.{ "10", "20", "0", "0", "Arm", "1", "mouse" });
    try peer.arguments(2, &.{ "0", "30\x010", "", "10\x0120", "Arm", "right_up", "45" });
    try peer.arguments(3, &.{ "0", "0", "1", "0", "", "0", "mouse" });
    try peer.arguments(4, &.{ "0", "30\x010", "", "10\x0120", "Arm", "end", "45" });
    try peer.expect(&.{ "OnMouseDown", "OnMouseDragStart", "OnMouseGesture", "OnMouseWheel", "OnMouseGesture", "OnMouseDragEnd", "OnMouseUp" });
    try std.testing.expect(fixture.bridge.take() == null);

    s.setDialogueMode(.passive, 0);
    const end: t.Hit = .{ .part = .shell, .point = .{ .x = 10, .y = 32 }, .region = .{ .name = "Hand" } };
    for ([_]u8{ 1, 2 }) |button| {
        // Even if motion was compressed away, the up itself can end a drag.
        try s.gesture(a, .{ .input = .{ .kind = .down, .button = button, .point = down.point }, .hit = down });
        try s.gesture(a, .{ .input = .{ .kind = .up, .button = button, .point = end.point }, .hit = end, .moved = true });
        if (button == 1) try peer.expect(&.{ "OnMouseDown", "OnMouseGesture", "OnMouseGesture", "OnMouseUp" }) else try peer.expect(&.{ "OnMouseDownEx", "OnMouseDown", "OnMouseGesture", "OnMouseGesture", "OnMouseUpEx", "OnMouseUp" });
    }
    // A path returning to its start must not reopen the menu.
    for ([_]Bytes{ "circle.cw", "circle.ccw" }, [_]i32{ 20, -20 }) |circle, dy| {
        try s.gesture(a, .{ .input = .{ .kind = .down, .button = 1, .point = down.point }, .hit = down });
        for ([_]t.Point{ .{ .x = 30, .y = 20 }, .{ .x = 30, .y = 20 + dy }, .{ .x = 10, .y = 20 + dy }, down.point }) |p| {
            try s.gesture(a, .{ .input = .{ .kind = .move, .point = p }, .hit = .{ .point = p } });
        }
        try s.gesture(a, .{ .input = .{ .kind = .up, .button = 1, .point = down.point }, .hit = down });
        try std.testing.expectEqualStrings(circle, peer.frames.items[4].get("Reference5").?);
        try peer.expect(&.{ "OnMouseDown", "OnMouseGesture", "OnMouseGesture", "OnMouseGesture", "OnMouseGesture", "OnMouseGesture", "OnMouseUp" });
    }
    for ([_]bool{ false, true }) |handled| {
        peer.reply = if (handled) "OnMouseGesture" else "";
        try s.gesture(a, .{ .input = .{ .kind = .down, .point = down.point, .touch = true }, .hit = down });
        try s.gesture(a, .{ .input = .{ .kind = .up, .point = end.point, .touch = true }, .hit = end, .moved = true });
        try peer.arguments(1, &.{ "0", "10\x0132", "Hand", "10\x0120", "xxx", "down", "270" });
        if (!handled) {
            try peer.arguments(2, &.{ "10", "32", "-12", "0", "Hand", "0", "touch" });
            try peer.expect(&.{ "OnMouseDown", "OnMouseGesture", "OnMouseWheel", "OnMouseGesture", "OnMouseUp" });
        } else try peer.expect(&.{ "OnMouseDown", "OnMouseGesture", "OnMouseGesture", "OnMouseUp" });
    }
    peer.reply = "";
    try s.gesture(a, .{ .input = .{ .kind = .down, .point = end.point, .touch = true }, .hit = end });
    try s.gesture(a, .{ .input = .{ .kind = .up, .point = down.point, .touch = true }, .hit = down, .moved = true });
    try peer.arguments(2, &.{ "10", "20", "12", "0", "xxx", "0", "touch" });
    try peer.expect(&.{ "OnMouseDown", "OnMouseGesture", "OnMouseWheel", "OnMouseGesture", "OnMouseUp" });
    try std.testing.expect(fixture.bridge.take() == null);
}

test "pointer resources prefer shell metadata, preserve literal replies and refresh after edits and shell changes" {
    const Peer = struct {
        shell_calls: usize = 0,
        choices: usize = 0,

        fn call(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID") orelse return error.MissingEvent;
            if (is(id, "tooltip")) {
                self.shell_calls += 1;
                try std.testing.expect(std.mem.find(u8, raw, "Reference0: -2\r\nReference1: 17\r\nReference2: 0\r\nReference3: 42\r\nReference4: Face\r\nReference5: 0\r\n") != null);
                try std.testing.expect(msg.get("Reference6") == null);
            } else if (is(id, "balloon_tooltip")) {
                self.choices += 1;
                try std.testing.expect(std.mem.find(u8, raw, "Reference0: More\r\nReference1: OnMore\r\nReference2: x,y\r\nReference3: z\r\n") != null);
                try std.testing.expectEqualStrings("external", msg.get("SecurityLevel").?);
            } else return "SHIORI/3.0 204 No Content\r\n\r\n";
            try std.testing.expectEqualStrings("GET", msg.method.?);
            return "SHIORI/3.0 200 OK\r\nValue: \\s[77]%username\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\sakura.tooltips
        \\{
        \\Face,wrong
        \\}
        \\char42.tooltips
        \\{
        \\Face,look, here
        \\Hand,touch
        \\}
        \\char42.cursor
        \\{
        \\mouseup8,Face,system:cross
        \\mousedown3,Face,system:grip
        \\mousehover1,Face,system:help
        \\mousewheel2,Face,system:move
        \\}
    });
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var peer: Peer = .{};
    const s = &fixture.session;
    s.client.context = &peer;
    s.client.call = Peer.call;
    var g: relay.Gesture = .{ .input = .{ .kind = .move }, .hit = .{ .scope = 42, .part = .shell, .region = .{ .name = "Face" }, .point = .{ .x = -2, .y = 17 } }, .feedback_id = 1 };
    try s.gesture(a, g);
    var first = fixture.bridge.takeFeedback() orelse return error.MissingFeedback;
    defer first.memory.deinit();
    try std.testing.expectEqualStrings("look, here", first.tip);
    try std.testing.expect(first.up.shape == .cross and first.down.shape == .grip and first.hover.shape == .help and first.wheel.shape == .move);
    try std.testing.expectEqual(0, peer.shell_calls);
    const tip = "currentghost.seriko.tooltip.scope(42).textlist";
    const up = "currentghost.seriko.cursor.scope(42).mouseuplist";
    try s.stage.start("\\![set,property," ++ tip ++ ".index(0).text,edited]\\![set,property," ++ up ++ "(Face).path,system:no]", false, 0);
    try s.advance(0);
    const vars = try s.variables(a, false, null);
    try std.testing.expectEqualStrings("2/Face/edited/1/Face/system:no", try translate.expand(a, "%property[" ++ tip ++ ".count]/%property[" ++ tip ++ "(Face).name]/%property[" ++ tip ++ "(Face).text]/%property[" ++ up ++ ".count]/%property[" ++ up ++ ".index(0).name]/%property[" ++ up ++ ".index(0).path]", vars));
    g.feedback_id += 1;
    try s.gesture(a, g);
    var edited = fixture.bridge.takeFeedback() orelse return error.MissingFeedback;
    defer edited.memory.deinit();
    try std.testing.expectEqualStrings("edited", edited.tip);
    try std.testing.expect(edited.up.shape == .no);
    try s.stage.start("\\![set,property," ++ tip ++ "(Face).text,]\\![set,property," ++ up ++ ".index(0).path,]", false, 0);
    try s.advance(0);
    try std.testing.expectEqualStrings("1/Hand/0", try translate.expand(a, "%property[" ++ tip ++ ".count]/%property[" ++ tip ++ ".index(0).name]/%property[" ++ up ++ ".count]", try s.variables(a, false, null)));
    g.feedback_id += 1;
    try s.gesture(a, g);
    var removed = fixture.bridge.takeFeedback() orelse return error.MissingFeedback;
    defer removed.memory.deinit();
    try std.testing.expectEqualStrings("", removed.tip);
    try std.testing.expect(removed.up.shape == .finger);
    try std.testing.expectEqual(0, peer.shell_calls);

    try tmp.dir.createDirPath(io, "night");
    try tmp.dir.writeFile(io, .{ .sub_path = "night/descript.txt", .data = "mousecursor,system:help\n" });
    try s.stage.changeShell(a, .{ .name = "Night", .path = try tmp.dir.realPathFileAlloc(io, "night", a) }, 0);
    g.feedback_id += 1;
    try s.gesture(a, g);
    var night = fixture.bridge.takeFeedback() orelse return error.MissingFeedback;
    defer night.memory.deinit();
    try std.testing.expectEqual(1, peer.shell_calls);
    try std.testing.expectEqualStrings("\\s[77]%username", night.tip);
    try std.testing.expect(night.up.shape == .help and night.hover.shape == .arrow);
    try std.testing.expectEqualStrings("0", try translate.expand(a, "%property[" ++ tip ++ ".count]", try s.variables(a, false, null)));

    const now = relay.time(s.io);
    try s.stage.start("\\q[More,OnMore,\"x,y\",z]", true, now);
    try s.advance(now);
    g.generation = s.stage.generation;
    g.hit = .{ .part = .balloon, .label = 0 };
    g.feedback_id += 1;
    try s.gesture(a, g);
    try s.gesture(a, g);
    var choice = fixture.bridge.takeFeedback() orelse return error.MissingFeedback;
    defer choice.memory.deinit();
    try std.testing.expectEqualStrings("\\s[77]%username", choice.tip);
    try std.testing.expectEqual(1, peer.choices);
    try std.testing.expectEqual(g.generation, s.stage.generation);
}

test "pointer repaint cancels a displaced choice before its deadline and reenters without motion" {
    const Desktop = @import("desktop.zig").Desktop;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var jobs: [8]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    defer fixture.bridge.finish();
    var peer: PointerPeer = .{};
    const s = peer.connect(&fixture);
    var ui = Desktop.init(&fixture.bridge, .{ .name = "Test", .path = fixture.ghost.root });
    defer ui.deinit();
    const tick: t.Input = .{ .kind = .tick, .area = .{ .w = 800, .h = 600 } };
    try s.stage.start("\\q[Pick,ID]\\_w[250]\\f[align,right]\\_w[250]\\f[align,left]\\_w[2000]", false, 0);
    try s.advance(0);
    try s.stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    const b = ui.view.hits[0].targets[0].bounds;
    const motion: t.Input = .{ .kind = .move, .window = .{ .part = .balloon }, .point = .{ .x = b.left, .y = b.top } };
    _ = try Desktop.update(&ui, motion);
    try drainGestures(a, s);
    try peer.expect(&.{ "OnChoiceEnter", "balloon_tooltip" });
    const due = s.hover.?.at.?;
    s.idle_from = 17;
    try s.advance(250);
    try s.stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    try std.testing.expectEqual(null, ui.view.hit(motion.window, motion.point).label);
    // SHIORI may still be busy when the desktop queues the new hit.
    try s.fireHover(a, due);
    try peer.expect(&.{});
    try drainGestures(a, s);
    try s.fireHover(a, due);
    try std.testing.expect(ui.hover == null);
    try peer.arguments(0, &.{});
    try peer.expect(&.{"OnChoiceEnter"});

    try s.advance(500);
    try s.stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    try drainGestures(a, s);
    try std.testing.expectEqual(0, ui.hover.?.index);
    try peer.arguments(0, &.{ "Pick", "ID" });
    try peer.expect(&.{ "OnChoiceEnter", "balloon_tooltip" });
    try std.testing.expectEqual(17, s.idle_from);
    const next_due = s.hover.?.at.?;
    try s.fireHover(a, next_due - 1);
    try peer.expect(&.{});
    try s.fireHover(a, next_due);
    try peer.arguments(0, &.{ "Pick", "ID" });
    try peer.expect(&.{"OnChoiceHover"});
}

test "pointer wheel retargets the partner balloon selection and callback to the displayed row" {
    const Desktop = @import("desktop.zig").Desktop;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var jobs: [8]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    defer fixture.bridge.finish();
    var peer: PointerPeer = .{};
    const s = peer.connect(&fixture);
    var ui = Desktop.init(&fixture.bridge, .{ .name = "Test", .path = fixture.ghost.root });
    defer ui.deinit();
    try s.stage.start("Hi\\1\\![set,autoscroll,disable]\\q[First,OnFirst]\\n\\q[Second,OnSecond]\\n[5000]end\\_w[2000]", false, 0);
    try s.advance(0);
    try s.stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, .{ .kind = .tick, .area = .{ .w = 800, .h = 600 } });
    const b = ui.view.hits[1].targets[0].bounds;
    const window: t.WindowId = .{ .part = .balloon, .scope = 1 };
    const point: t.Point = .{ .x = b.left, .y = b.top };
    _ = try Desktop.update(&ui, .{ .kind = .move, .window = window, .point = point });
    try drainGestures(a, s);
    try peer.arguments(0, &.{ "First", "OnFirst" });
    try peer.expect(&.{ "OnChoiceEnter", "balloon_tooltip" });
    _ = try Desktop.update(&ui, .{ .kind = .wheel, .window = window, .point = point, .wheel = -1 });
    try drainGestures(a, s);
    try std.testing.expectEqual(1, ui.view.hit(window, point).label.?);
    try std.testing.expectEqual(1, ui.hover.?.index);
    try peer.arguments(0, &.{});
    try peer.arguments(1, &.{ "Second", "OnSecond" });
    try peer.expect(&.{ "OnChoiceEnter", "OnChoiceEnter", "balloon_tooltip" });
    try s.fireHover(a, s.hover.?.at.?);
    try peer.arguments(0, &.{ "Second", "OnSecond" });
    try peer.expect(&.{"OnChoiceHover"});
}

test "pointer text cursor belongs only to the hit editor even with an active prompt" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    try s.stage.start("\\![open,inputbox,Name,-1]", false, 0);
    try s.advance(0);
    try std.testing.expect(s.stage.prompt.active());
    try s.property(a, .{ .kind = .set_property, .args = &.{ "set", "property", "currentghost.balloon.mousecursor.arrow", "system:cross" } }, 0);
    try s.property(a, .{ .kind = .set_property, .args = &.{ "set", "property", "currentghost.balloon.mousecursor.text", "system:help" } }, 0);
    const Shape = @import("surface/pointer.zig").Shape;
    var tracker: @import("preview/feedback.zig").Tracker = .{};
    defer tracker.deinit(s.gpa);
    for ([_]t.Hit{
        .{ .part = .shell },
        .{ .part = .balloon, .scope = 1 },
        .{ .part = .balloon },
        .{ .part = .balloon, .editor = .field, .editor_serial = s.stage.prompt.serial },
        .{ .part = .balloon, .editor = .ok, .editor_serial = s.stage.prompt.serial },
    }, [_]Shape{ .arrow, .arrow, .arrow, .text, .finger }, [_]Shape{ .arrow, .cross, .cross, .help, .finger }) |hit, immediate, resolved| {
        const input: t.Input = .{ .kind = .move, .window = .{ .scope = hit.scope, .part = if (hit.part == .shell) .shell else .balloon } };
        var result: t.Update = .{};
        const id = try tracker.observe(s.gpa, input, hit, 0, &result);
        try std.testing.expectEqual(immediate, result.feedback.?.cursor.shape);
        try s.gesture(a, .{ .input = input, .hit = hit, .generation = s.stage.generation, .feedback_id = id });
        tracker.tick(fixture.bridge.takeFeedback(), 1, false, &result);
        try std.testing.expectEqual(resolved, result.feedback.?.cursor.shape);
    }
}

test "pointer frozen feedback follows the displayed page and refreshes a reused choice on unlock" {
    const Desktop = @import("desktop.zig").Desktop;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var jobs: [8]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    defer fixture.bridge.finish();
    var peer: PointerPeer = .{};
    const s = peer.connect(&fixture);
    const stage = &s.stage;
    var ui = Desktop.init(&fixture.bridge, .{ .name = "Test", .path = fixture.ghost.root });
    defer ui.deinit();
    const tick: t.Input = .{ .kind = .tick, .area = .{ .w = 800, .h = 600 } };
    try stage.start("\\q[Go,OnOld]\\_w[1000]", false, 0);
    try s.advance(0);
    try stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    const b = ui.view.hits[0].targets[0].bounds;
    const motion: t.Input = .{ .kind = .move, .window = .{ .part = .balloon }, .point = .{ .x = b.left, .y = b.top } };
    _ = try Desktop.update(&ui, motion);
    try drainGestures(a, s);
    try peer.arguments(1, &.{ "Go", "OnOld" });
    try peer.expect(&.{ "OnChoiceEnter", "balloon_tooltip" });

    // Both pages have index 0 with the same caption and initial revision.
    try stage.start("\\![lock,balloonrepaint]\\q[Go,OnNew]\\_w[10]\\![unlock,balloonrepaint]\\_w[1000]", false, 10);
    try s.advance(10);
    try stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    try drainGestures(a, s);
    try peer.expect(&.{});
    try s.advance(20);
    try stage.publish(&s.properties, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    try drainGestures(a, s);
    try peer.arguments(0, &.{ "Go", "OnNew" });
    try peer.expect(&.{ "OnChoiceEnter", "balloon_tooltip" });
}

test "pointer feedback replaces a stationary choice after a same-step clear reuses its index" {
    for ([_]Bytes{ "\\c", "\\b[-1]\\c\\b[0]" }) |erase| try stationaryReuse(erase);
}

fn stationaryReuse(erase: Bytes) !void {
    const Peer = struct {
        fn call(_: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const msg = try @import("protocol.zig").parse(a, raw);
            if (!is(msg.get("ID") orelse "", "balloon_tooltip")) return "SHIORI/3.0 204 No Content\r\n\r\n";
            const id = msg.get("Reference1") orelse return error.MissingChoice;
            if (is(id, "OnFirst")) return "SHIORI/3.0 200 OK\r\nValue: old\r\n\r\n";
            try std.testing.expectEqualStrings("OnOther", id);
            return "SHIORI/3.0 200 OK\r\nValue: new\r\n\r\n";
        }
    };
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    s.client.call = Peer.call;
    const stage = &s.stage;
    const now = relay.time(s.io);
    try stage.start(try a.print("\\q[First,OnFirst]\\_w[2000]{s}\\q[Other,OnOther]", .{erase}), false, now);
    try s.advance(now);
    try stage.publish(&s.properties, null, 0, &.{});
    var first = fixture.bridge.take() orelse return error.MissingFrame;
    defer first.memory.deinit();
    var tracker: @import("preview/feedback.zig").Tracker = .{};
    defer tracker.deinit(gpa);
    const motion = t.Input{ .kind = .move, .window = .{ .part = .balloon } };
    var hit = t.Hit{ .part = .balloon, .label = 0, .link_revision = first.scene.actors[0].link_revision };
    var result = t.Update{};
    const serial = try tracker.observe(gpa, motion, hit, 0, &result);
    const old = relay.Gesture{ .input = motion, .hit = hit, .generation = first.generation, .feedback_id = serial };
    try s.gesture(a, old);
    tracker.tick(fixture.bridge.takeFeedback(), 500, false, &result);
    try std.testing.expectEqualStrings("old", result.feedback.?.tip);
    try s.advance(now + 2000);
    try stage.publish(&s.properties, null, 0, &.{});
    var next = fixture.bridge.take() orelse return error.MissingFrame;
    defer next.memory.deinit();
    try std.testing.expectEqual(first.generation, next.generation);
    hit.link_revision = next.scene.actors[0].link_revision;
    tracker.sync(&first, &next);
    result = .{};
    const current = try tracker.observe(gpa, motion, hit, 2000, &result);
    try std.testing.expect(result.feedback != null and result.feedback.?.tip.len == 0);
    try s.gesture(a, .{ .input = .{ .kind = .tick }, .feedback_only = true, .hit = hit, .generation = next.generation, .feedback_id = current });
    // A stale queued target must not replace the fresh UI packet.
    try s.gesture(a, .{ .input = .{ .kind = .tick }, .feedback_only = true, .hit = old.hit, .generation = old.generation, .feedback_id = old.feedback_id });
    tracker.tick(fixture.bridge.takeFeedback(), 2500, false, &result);
    try std.testing.expectEqualStrings("new", result.feedback.?.tip);
}

test "pointer held and hovered Go remains live when a sibling caption extends" {
    const Peer = struct {
        hovered: bool = false,
        selected: bool = false,

        fn call(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID") orelse return error.MissingEvent;
            if (is(id, "OnOther")) return error.StaleChoiceDispatched;
            if (is(id, "OnGo")) self.selected = true;
            if (is(id, "OnChoiceHover")) {
                try std.testing.expectEqualStrings("OnGo", msg.get("Reference1").?);
                self.hovered = true;
            }
            if (is(id, "balloon_tooltip")) {
                try std.testing.expectEqualStrings("OnGo", msg.get("Reference1").?);
                return "SHIORI/3.0 200 OK\r\nValue: Go tip\r\n\r\n";
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var peer = Peer{};
    const s = &fixture.session;
    s.client.context = &peer;
    s.client.call = Peer.call;
    const now = relay.time(s.io);
    try s.stage.start("\\q[Go,OnGo]\\__q[OnOther]A\\_w[2000]B\\__q", false, now);
    try s.advance(now);
    try s.stage.publish(&s.properties, null, 0, &.{});
    var frame = fixture.bridge.take() orelse return error.MissingFrame;
    defer frame.memory.deinit();
    const actor = frame.scene.actors[0];
    const go = t.Hit{ .part = .balloon, .label = 0, .link_revision = actor.link_revision, .choice_revision = actor.links[0].revision };
    const other = t.Hit{ .part = .balloon, .label = 1, .link_revision = actor.link_revision, .choice_revision = actor.links[1].revision };
    try s.gesture(a, .{ .input = .{ .kind = .move }, .hit = go, .generation = frame.generation, .feedback_id = 1 });
    const due = s.hover.?.at.?;
    try s.gesture(a, .{ .input = .{ .kind = .down }, .hit = go, .generation = frame.generation, .feedback_id = 1 });
    try s.advance(now + 2000);
    try s.fireHover(a, due);
    try std.testing.expect(peer.hovered);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = other, .generation = frame.generation, .feedback_id = 2 });
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = go, .generation = frame.generation, .feedback_id = 1 });
    try std.testing.expect(peer.selected);
    var result = fixture.bridge.takeFeedback() orelse return error.MissingFeedback;
    defer result.memory.deinit();
    try std.testing.expectEqualStrings("Go tip", result.tip);
}

test "pointer malformed resource preserves button input, permits recovery and uses independent action defaults" {
    const Peer = struct {
        malformed: bool = true,
        pressed: bool = false,

        fn call(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID") orelse return error.MissingEvent;
            if (is(id, "tooltip")) {
                if (self.malformed) {
                    self.malformed = false;
                    return "SHIORI/3.0 200 OK\r\nBroken header\r\n\r\n";
                }
                return "SHIORI/3.0 200 OK\r\nValue: recovered\r\n\r\n";
            }
            if (is(id, "OnMouseDown")) {
                try std.testing.expectEqualStrings("Head", msg.get("Reference4").?);
                self.pressed = true;
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "surfaces.txt", .data = "sakura.cursor\n{\nmouseup0,Head,system:cross\nmousedown0,Head,system:grip\n}\n" });
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var peer = Peer{};
    const s = &fixture.session;
    s.client.context = &peer;
    s.client.call = Peer.call;
    var tracker: @import("preview/feedback.zig").Tracker = .{};
    defer tracker.deinit(gpa);
    const hit = t.Hit{ .part = .shell, .region = .{ .name = "Head" } };
    var result = t.Update{};
    const id = try tracker.observe(gpa, .{ .kind = .down }, hit, 0, &result);
    try s.gesture(a, .{ .input = .{ .kind = .down }, .hit = hit, .feedback_id = id });
    try std.testing.expect(peer.pressed);
    tracker.tick(fixture.bridge.takeFeedback(), 10, false, &result);
    try std.testing.expect(result.feedback.?.tip.len == 0 and result.feedback.?.cursor.shape == .grip);
    _ = try tracker.observe(gpa, .{ .kind = .up }, hit, 20, &result);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = hit, .feedback_id = id });
    tracker.tick(fixture.bridge.takeFeedback(), 30, false, &result);
    try std.testing.expectEqualStrings("recovered", result.feedback.?.tip);
    try std.testing.expect(result.feedback.?.cursor.shape == .cross);
    tracker.tick(null, 550, false, &result);
    try std.testing.expect(result.feedback.?.cursor.shape == .arrow);
    _ = try tracker.observe(gpa, .{ .kind = .move }, hit, 560, &result);
    try std.testing.expect(result.feedback.?.cursor.shape == .cross);
    _ = try tracker.observe(gpa, .{ .kind = .wheel, .wheel = 1 }, hit, 570, &result);
    try std.testing.expect(result.feedback.?.cursor.shape == .arrow);
    _ = try tracker.observe(gpa, .{ .kind = .down, .button = 1 }, hit, 580, &result);
    try std.testing.expect(result.feedback.?.cursor.shape == .finger);
}

test "pointer files use the shell before ghost master and remain owned after package changes" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "icons");
    try tmp.dir.createDirPath(io, "master/icons");
    // A one-pixel 32bpp DIB with a padded AND mask.
    const header = "\x00\x00\x02\x00\x01\x00\x01\x01\x00\x00\x00\x00\x00\x00\x30\x00\x00\x00\x16\x00\x00\x00" ++
        "\x28\x00\x00\x00\x01\x00\x00\x00\x02\x00\x00\x00\x01\x00\x20\x00" ++ @as([24]u8, @splat(0));
    const shell = header ++ "\x00\x00\xff\xff\x00\x00\x00\x00";
    const ghost = header ++ "\xff\x00\x00\xff\x00\x00\x00\x00";
    try tmp.dir.writeFile(io, .{ .sub_path = "icons/Only.cur", .data = shell });
    try tmp.dir.writeFile(io, .{ .sub_path = "master/icons/only.cur", .data = ghost });
    try tmp.dir.writeFile(io, .{ .sub_path = "master/icons/down.cur", .data = ghost });
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    fixture.ghost.master = try tmp.dir.realPathFileAlloc(io, "master", a);
    const s = &fixture.session;
    try s.property(a, .{ .kind = .set_property, .args = &.{ "set", "property", "currentghost.mousecursor", "Icons\\Only.CUR" } }, 0);
    try s.property(a, .{ .kind = .set_property, .args = &.{ "set", "property", "currentghost.seriko.cursor.scope(0).mousedownlist(Arm).path", "icons/down.cur" } }, 0);
    try s.gesture(a, .{ .input = .{ .kind = .move }, .hit = .{ .part = .shell, .region = .{ .name = "Arm" } }, .feedback_id = 1 });
    var packet = fixture.bridge.takeFeedback() orelse return error.MissingFeedback;
    defer packet.memory.deinit();
    try s.stage.changeShell(a, s.stage.info.shell, 0);
    try std.testing.expectEqualSlices(u8, shell, packet.up.file);
    try std.testing.expectEqualSlices(u8, ghost, packet.down.file);
}

test "pointer properties restore defaults and reject invalid selectors and readonly fields" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const fields = [_]Bytes{ "mousecursor", "mousecursor.text", "mousecursor.wait", "mousecursor.hand", "mousecursor.grip", "mousecursor.arrow", "balloon.mousecursor", "balloon.mousecursor.text", "balloon.mousecursor.wait", "balloon.mousecursor.arrow" };
    for (fields, [_]Bytes{ "system:finger", "system:text", "system:wait", "system:hand", "system:grip", "system:arrow", "system:finger", "system:text", "system:wait", "system:arrow" }) |field, default| {
        const key = try a.print("currentghost.{s}", .{field});
        const script = try a.print("%property[{s}]", .{key});
        for ([_]Bytes{ "system:cross", "" }, [_]Bytes{ "system:cross", default }) |value, expected| {
            try s.property(a, .{ .kind = .set_property, .args = &.{ "set", "property", key, value } }, 0);
            try std.testing.expectEqualStrings(expected, try translate.expand(a, script, try s.variables(a, false, null)));
        }
    }
    const list = "currentghost.seriko.cursor.scope(2).mousedownlist";
    for ([_]Bytes{ "(Arm).name", ".count", ".index(7).path", ".index(-1).path", "().path", "(Arm).path.extra", "(Arm).path" }) |suffix| {
        const key = try a.print("{s}{s}", .{ list, suffix });
        try s.property(a, .{ .kind = .set_property, .args = &.{ "set", "property", key, "../other.cur" } }, 0);
    }
    try std.testing.expectEqualStrings("0", try translate.expand(a, "%property[" ++ list ++ ".count]", try s.variables(a, false, null)));
}

test "selectmode freezes the current pose and drag across transparent pixels until explicit completion" {
    const Capture = struct {
        arena: Allocator,
        last: Bytes = "",
        count: usize = 0,

        fn exchange(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, frame, "OnSelectMode") != null) {
                self.last = try self.arena.dupe(u8, frame);
                self.count += 1;
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }

        fn expect(self: *@This(), header: Bytes) !void {
            try std.testing.expect(std.mem.find(u8, self.last, header) != null);
        }
    };
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const sm = @import("surface/model.zig");
    const image = @import("surface/image.zig");
    const pixels = try sm.Bitmap.init(a, 32, 24);
    @memset(pixels.pixels, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
    pixels.at(5, 4).* = .{ .r = 255, .g = 255, .b = 255, .a = 255 };
    try tmp.dir.writeFile(io, .{ .sub_path = "face.png", .data = try image.encode(a, pixels) });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\surface0
        \\{
        \\element0,overlay,face.png,-4,-3
        \\collision0,-2,-1,8,7,Head
        \\}
    });
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var capture = Capture{ .arena = a };
    const session = &fixture.session;
    session.client = .{ .charset = "UTF-8", .context = &capture, .call = Capture.exchange };
    const stage = &session.stage;
    stage.display.shell_scale = 200;
    try stage.start("\\![enter,selectmode,rect,Head]\\s[-1]", false, 0);
    try session.advance(0);
    try capture.expect("ID: OnSelectModeBegin\r\nReference0: 0\r\nReference1: rect\r\n");
    try std.testing.expectEqual(-1, stage.player.surface(0).?);
    try stage.publish(&session.properties, null, 0, &.{});
    var snap = fixture.bridge.take().?;
    defer snap.memory.deinit();
    var renderer: @import("scene.zig").Renderer = .{};
    defer renderer.deinit(gpa);
    const view = try renderer.draw(io, gpa, a, snap.scene);
    try std.testing.expectEqual(64, view.frames[0].bitmap.?.width);
    const down = view.hit(.{}, .{ .x = 48, .y = 26 });
    try std.testing.expect(down.part == .shell and down.region.nodrag);
    try session.gesture(a, .{ .input = .{ .kind = .down }, .hit = down });
    try capture.expect("ID: OnSelectModeMouseDown\r\nReference0: 0\r\nReference1: rect\r\nReference2: 20,10\r\n");
    try session.gesture(a, .{ .input = .{ .kind = .move }, .hit = view.hit(.{}, .{ .x = 16, .y = 12 }) });
    try stage.publish(&session.properties, null, 0, &.{});
    var dragging = fixture.bridge.take().?;
    defer dragging.memory.deinit();
    try std.testing.expectEqual(sm.Clip{ .left = 4, .top = 3, .right = 20, .bottom = 10 }, dragging.scene.actors[0].selection.?.rect.?);
    const up = view.hit(.{}, .{ .x = 2, .y = 2 });
    try session.gesture(a, .{ .input = .{ .kind = .up }, .hit = up, .moved = true });
    try capture.expect("ID: OnSelectModeMouseUp\r\nReference0: 0\r\nReference1: rect\r\nReference2: -3,-2\r\n");
    try stage.start("\\![leave,selectmode]", false, 1);
    try session.advance(1);
    try capture.expect("ID: OnSelectModeComplete\r\nReference0: 0\r\nReference1: rect\r\nReference2: -3,-2,20,10\r\n");
    try stage.publish(&session.properties, null, 0, &.{});
    var released = fixture.bridge.take().?;
    defer released.memory.deinit();
    try std.testing.expect((try renderer.draw(io, gpa, a, released.scene)).frames[0].bitmap == null);

    try stage.start("\\s[0]\\![enter,selectmode,rect,Head]\\![leave,selectmode]", false, 2);
    try session.advance(2);
    try capture.expect("Reference2: -2,-1,8,7\r\n");
    try stage.start("\\![enter,selectmode]\\![leave,selectmode]", false, 3);
    try session.advance(3);
    try capture.expect("ID: OnSelectModeCancel\r\nReference0: 0\r\nReference1: rect\r\n");
    try std.testing.expectEqual(8, capture.count);
    try stage.start("\\![enter,selectmode]\\![enter,collisionmode]", true, 4);
    try session.advance(4);
    try std.testing.expectEqual(8, capture.count);
    try stage.publish(&session.properties, null, 0, &.{});
    var normal = fixture.bridge.take().?;
    defer normal.memory.deinit();
    const resumed = try renderer.draw(io, gpa, a, normal.scene);
    try std.testing.expectEqual(.empty, resumed.hit(.{}, .{ .x = 48, .y = 26 }).part);
    const ordinary = resumed.hit(.{}, .{ .x = 10, .y = 8 });
    try std.testing.expect(!ordinary.region.nodrag);
    try std.testing.expectEqualStrings("Head", ordinary.region.name);
    session.client.legacy = "2.5";
    try stage.start("\\![enter,selectmode,rect,10,12,-1,0]\\![leave,selectmode]", false, 5);
    try session.advance(5);
    try capture.expect("GET Sentence SHIORI/2.5\r\n");
    try capture.expect("Event: OnSelectModeComplete\r\nReference0: 0\r\nReference1: rect\r\nReference2: -1,0,10,12\r\n");
    try stage.start("\\![enter,selectmode,rect,1,2,1,8]\\![leave,selectmode]", false, 6);
    try session.advance(6);
    try capture.expect("Event: OnSelectModeCancel\r\n");
    try stage.start("\\![enter,collisionmode,rect]\\![enter,selectrect]\\![bind-noevent,Hat,Red,1]", false, 7);
    try session.advance(7);
    try stage.publish(&session.properties, null, 0, &.{});
    var frozen = fixture.bridge.take().?;
    defer frozen.memory.deinit();
    try std.testing.expectEqual(.outline, frozen.scene.collision_mode);
    try std.testing.expectEqual(0, frozen.scene.actors[0].binds.len);
    try capture.expect("Event: OnSelectModeBegin\r\n");
    try stage.start("\\![leave,selectrect]\\![leave,collisionmode]", false, 8);
    try session.advance(8);
    try stage.publish(&session.properties, null, 0, &.{});
    var changed = fixture.bridge.take().?;
    defer changed.memory.deinit();
    try std.testing.expectEqual(.off, changed.scene.collision_mode);
    try std.testing.expectEqualSlices(u32, &.{4}, changed.scene.actors[0].binds);

    // The last resolved artwork is not necessarily surface0. A missing
    // request must keep its geometry even when no new UI tick intervenes.
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\surface7
        \\{
        \\element0,overlay,face.png,-6,-4
        \\collision0,-5,2,4,9,Head
        \\}
    });
    try stage.start("\\s[7]", false, 9);
    try session.advance(9);
    try stage.publish(&session.properties, null, 0, &.{});
    var seven = fixture.bridge.take().?;
    defer seven.memory.deinit();
    defer fixture.bridge.selection_source.detach(io);
    _ = try fixture.bridge.selection_source.draw(&renderer, io, gpa, a, seven.scene);
    try tmp.dir.deleteFile(io, "face.png");
    try stage.start("\\s[999]\\![enter,selectmode,rect,Head]\\![leave,selectmode]", false, 10);
    try session.advance(10);
    try capture.expect("Event: OnSelectModeComplete\r\nReference0: 0\r\nReference1: rect\r\nReference2: -5,2,4,9\r\n");
    try stage.start("\\![enter,selectmode,rect,80,80,-80,-80]\\![leave,selectmode]", false, 11);
    try session.advance(11);
    try capture.expect("Reference2: -6,-4,26,20\r\n");

    // A manual lock protects the displayed canvas, even if another unlocked
    // snapshot is already on its way to the UI when selection takes over.
    const larger = try sm.Bitmap.init(a, 64, 48);
    @memset(larger.pixels, .{ .r = 255, .g = 0, .b = 0, .a = 255 });
    try tmp.dir.writeFile(io, .{ .sub_path = "surface8.png", .data = try image.encode(a, larger) });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data = "surface8\n{\ncollision0,40,30,50,40,Head\n}\n" });
    try stage.start("\\s[8]", false, 12);
    try session.advance(12);
    try stage.publish(&session.properties, null, 0, &.{});
    var queued = fixture.bridge.take().?;
    defer queued.memory.deinit();
    try stage.start("\\![lock,repaint,manual]\\s[8]\\![enter,selectmode,rect,Head]", false, 13);
    try session.advance(13);
    try stage.publish(&session.properties, null, 0, &.{});
    var locked = fixture.bridge.take().?;
    defer locked.memory.deinit();
    try std.testing.expectEqual(sm.Clip{ .left = -5, .top = 2, .right = 4, .bottom = 9 }, locked.scene.actors[0].selection.?.rect.?);
    const source = &fixture.bridge.selection_source;
    _ = try source.draw(&renderer, io, gpa, a, queued.scene);
    const held = try source.draw(&renderer, io, gpa, a, locked.scene);
    try std.testing.expectEqual(64, held.frames[0].bitmap.?.width);
    try std.testing.expectEqual(t.Point{ .x = 26, .y = 20 }, held.capturedSelection(.{}, .{ .x = 128, .y = 96 }).selection.?.endpoint);
    try stage.start("\\![unlock,repaint]", false, 14);
    try session.advance(14);
    try stage.publish(&session.properties, null, 0, &.{});
    var selecting = fixture.bridge.take().?;
    defer selecting.memory.deinit();
    const still = try source.draw(&renderer, io, gpa, a, selecting.scene);
    try std.testing.expectEqual(64, still.frames[0].bitmap.?.width);
    try stage.start("\\![leave,selectmode]", false, 15);
    try session.advance(15);
    try capture.expect("Event: OnSelectModeComplete\r\nReference0: 0\r\nReference1: rect\r\nReference2: -5,2,4,9\r\n");
    try stage.publish(&session.properties, null, 0, &.{});
    var unlocked = fixture.bridge.take().?;
    defer unlocked.memory.deinit();
    const live = try source.draw(&renderer, io, gpa, a, unlocked.scene);
    try std.testing.expectEqual(128, live.frames[0].bitmap.?.width);
    try std.testing.expectEqual(null, live.frames[0].select_epoch);

    // With no previous picture to pin, freeze the new actor's request. The
    // selection must be ready for the very first visible frame on unlock.
    try stage.start("\\![lock,repaint,manual]\\p[7]\\s[8]\\![enter,selectmode,rect,Head]", false, 16);
    try session.advance(16);
    try stage.publish(&session.properties, null, 0, &.{});
    var unseen = fixture.bridge.take().?;
    defer unseen.memory.deinit();
    const hidden = try source.draw(&renderer, io, gpa, a, unseen.scene);
    const point: t.Point = .{ .x = 84, .y = 64 };
    try std.testing.expect(hidden.hit(.{ .scope = 7 }, point).selection == null);
    try stage.start("\\![unlock,repaint]", false, 17);
    try session.advance(17);
    try stage.publish(&session.properties, null, 0, &.{});
    var revealed = fixture.bridge.take().?;
    defer revealed.memory.deinit();
    const visible = try source.draw(&renderer, io, gpa, a, revealed.scene);
    try std.testing.expect(visible.hit(.{ .scope = 7 }, point).selection != null);
    try stage.start("\\p[7]\\![leave,selectmode]", false, 18);
    try session.advance(18);
    try capture.expect("Event: OnSelectModeComplete\r\nReference0: 7\r\nReference1: rect\r\nReference2: 40,30,50,40\r\n");
}

test "selectmode keeps scope and program lifetime separate and rejects stale or canceled gestures" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    try stage.start("\\p[42]\\![enter,selectmode]\\0\\![enter,selectmode]", false, 0);
    try session.advance(0);
    try stage.publish(&session.properties, null, 0, &.{});
    var snap = fixture.bridge.take().?;
    defer snap.memory.deinit();
    const old = snap.scene.actors[1].selection.?.epoch;
    const down: relay.Gesture = .{ .input = .{ .kind = .down, .window = .{ .scope = 42 } }, .hit = .{ .part = .shell, .scope = 42, .selection = .{ .epoch = old, .endpoint = .{} } } };
    var move = down;
    move.input.kind = .move;
    move.hit.selection.?.endpoint = .{ .x = 8, .y = 7 };
    try session.gesture(a, down);
    try session.gesture(a, move);
    try session.gesture(a, .{ .input = .{ .kind = .focus_lost, .window = .{ .scope = 42 } } });
    try session.gesture(a, move);
    try stage.publish(&session.properties, null, 0, &.{});
    var canceled = fixture.bridge.take().?;
    defer canceled.memory.deinit();
    try std.testing.expectEqual(null, canceled.scene.actors[1].selection.?.rect);
    try stage.start("\\p[42]\\![leave,selectmode]\\![enter,selectmode]", false, 1);
    try session.advance(1);
    try session.gesture(a, down);
    try session.gesture(a, move);
    try stage.publish(&session.properties, null, 0, &.{});
    var fresh = fixture.bridge.take().?;
    defer fresh.memory.deinit();
    try std.testing.expect(fresh.scene.actors[0].selection != null);
    try std.testing.expectEqual(null, fresh.scene.actors[1].selection.?.rect);
}

test "Ghost lifecycle reports a called startup only after its final page and never after interruption" {
    const Resident = struct {
        id: [32]u8,
        closing: bool = false,
        disconnected: bool = false,
        fixture: ExplorerTest = undefined,
        completed: usize = 0,
        booted: usize = 0,
        called: usize = 0,
        changed: usize = 0,
        closed: usize = 0,

        fn exchange(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID") orelse return error.MissingEvent;
            if (is(id, "OnGhostCalled") or is(id, "OnGhostChanged")) {
                self.called += 1;
                try std.testing.expectEqualStrings("Twin", msg.get("Reference0").?);
                try std.testing.expectEqualStrings("bye", msg.get("Reference1").?);
                try std.testing.expectEqualStrings("Caller", msg.get("Reference2").?);
                try std.testing.expectEqualStrings("/caller", msg.get("Reference3").?);
                try std.testing.expectEqualStrings("Day", msg.get("Reference7").?);
            } else if (is(id, "OnBoot")) {
                return "SHIORI/3.0 200 OK\r\nValue: Hi\\xthere\\e\r\n\r\n";
            } else if (is(id, "OnGhostCallComplete") or is(id, "OnOtherGhostBooted") or is(id, "OnOtherGhostClosed")) {
                if (is(id, "OnGhostCallComplete")) self.completed += 1 else if (is(id, "OnOtherGhostBooted")) self.booted += 1 else self.closed += 1;
                try std.testing.expectEqualStrings("A", msg.get("Reference0").?);
                try std.testing.expectEqualStrings("Hi\\xthere\\e", msg.get("Reference1").?);
                try std.testing.expectEqualStrings("Test", msg.get("Reference2").?);
                try std.testing.expect(msg.get("Reference3") == null);
                try std.testing.expectEqualStrings("Day", msg.get("Reference7").?);
            } else if (is(id, "OnOtherGhostChanged")) {
                self.changed += 1;
                try std.testing.expectEqualStrings("Twin", msg.get("Reference0").?);
                try std.testing.expectEqualStrings("A", msg.get("Reference1").?);
                try std.testing.expectEqualStrings("bye", msg.get("Reference2").?);
                try std.testing.expectEqualStrings("Hi\\xthere\\e", msg.get("Reference3").?);
                try std.testing.expectEqualStrings("Caller", msg.get("Reference4").?);
                try std.testing.expectEqualStrings("Test", msg.get("Reference5").?);
                try std.testing.expect(msg.get("Reference6") == null);
                try std.testing.expectEqualStrings("Night", msg.get("Reference14").?);
                try std.testing.expectEqualStrings("Day", msg.get("Reference15").?);
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }

        pub fn send(self: *@This(), a: Allocator, msg: relay.Notice) !void {
            const wire = try relay.encode(a, msg);
            const notice = try relay.decode(relay.Notice, a, wire);
            _ = try self.fixture.session.handle(a, .{ .signal = &notice });
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var caller = Resident{ .id = @splat('1') };
    var subject = Resident{ .id = @splat('2') };
    var witness = Resident{ .id = @splat('3') };
    const residents = [_]*Resident{ &caller, &subject, &witness };
    var initialized: usize = 0;
    defer for (residents[0..initialized]) |r| r.fixture.deinit();
    for (residents) |r| {
        try r.fixture.init(a, tmp.dir);
        initialized += 1;
        r.fixture.session.client.context = r;
        r.fixture.session.client.call = Resident.exchange;
    }
    const peers = @import("ghost_peers.zig");
    const s = &subject.fixture.session;
    s.stage.info.origin = .{ .kind = .call, .sakura = "Twin", .name = "Caller", .path = "/caller", .shell = "Night", .script = "bye" };
    try s.startup();
    try s.advance(s.stage.player.due);
    try std.testing.expect(s.stage.player.waiting);
    try std.testing.expectEqualStrings("", try s.bridge.poll(a));
    s.turnPage(900);
    try s.advance(900);
    const report = try relay.decode(relay.Notice, a, try s.bridge.poll(a));
    try std.testing.expectEqual(.peer_boot, report.kind);
    try peers.announce(a, &residents, subject.id, caller.id, report.event.?);
    try std.testing.expectEqual(1, subject.called);
    try std.testing.expectEqual(1, caller.completed);
    try std.testing.expectEqual(1, witness.booted);
    try std.testing.expectEqual(0, caller.booted + witness.completed + subject.completed + subject.booted);
    try s.advance(1000);
    try std.testing.expectEqualStrings("", try s.bridge.poll(a));
    try s.reportDeparture();
    s.bridge.jobs = .empty;
    s.bridge.finish();
    const final = try relay.decode(relay.Notice, a, try s.bridge.poll(a));
    try std.testing.expectEqual(.stopped, final.kind);
    try peers.announce(a, &residents, subject.id, null, try peers.closed(a, "A", "Test", final));
    try std.testing.expectEqual(1, caller.closed);
    try std.testing.expectEqual(1, witness.closed);
    try std.testing.expectEqual(0, subject.closed);

    const other = &witness.fixture.session;
    other.stage.info.origin = s.stage.info.origin;
    try other.startup();
    try other.advance(other.stage.player.due);
    try other.interrupt(a);
    try other.stage.start("unrelated", false, 0);
    try other.advance(100);
    try std.testing.expectEqualStrings("", try other.bridge.poll(a));
    const next = &caller.fixture.session;
    next.stage.info.origin = s.stage.info.origin;
    next.stage.info.origin.?.kind = .change;
    try next.startup();
    const changed = try relay.decode(relay.Notice, a, try next.bridge.poll(a));
    try peers.announce(a, &[_]*Resident{ &caller, &witness }, caller.id, null, changed.event.?);
    try std.testing.expectEqual(1, witness.changed);
    try std.testing.expectEqual(0, caller.changed);
}

test "Ghost lifecycle aliases and options distinguish script, menu, cancellation and private replies" {
    const Capture = struct {
        manual: bool = false,
        calls: usize = 0,
        changes: usize = 0,
        closes: usize = 0,
        fallback: bool = false,

        fn exchange(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID") orelse return error.MissingEvent;
            if (is(id, "OnGhostCalling") or is(id, "OnGhostChanging")) {
                try std.testing.expectEqualStrings("B", msg.get("Reference0").?);
                try std.testing.expectEqualStrings(if (self.manual) "manual" else "automatic", msg.get("Reference1").?);
                try std.testing.expectEqualStrings("Second", msg.get("Reference2").?);
                try std.testing.expectEqualStrings("/second", msg.get("Reference3").?);
                if (is(id, "OnGhostCalling")) {
                    self.calls += 1;
                    return "SHIORI/3.0 200 OK\r\nValue: Come\\e\r\n\r\n";
                }
                self.changes += 1;
                if (!self.fallback) return "SHIORI/3.0 200 OK\r\nValue: Bye\\_w[500]\\e\r\n\r\n";
            } else if (is(id, "OnClose")) {
                self.closes += 1;
                try std.testing.expectEqualStrings("0", msg.get("Reference1").?);
                try std.testing.expectEqualStrings("1", msg.get("Reference2").?);
            } else if (is(id, "OnPrivate")) {
                return "SHIORI/3.0 200 OK\r\nValue: secret\\![call,ghost,Second]\\![raiseother,Second,OnSecret,secret]\\e\r\nReference0: Second\r\n\r\n";
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var capture = Capture{};
    s.client.context = &capture;
    s.client.call = Capture.exchange;
    const second: t.Pack = .{ .sakura = "B", .name = "Second", .path = "/second" };
    for ([_]Bytes{ "\\+", "\\_+", "\\![change,ghost,lastinstalled]", "\\![call,ghost,random]" }, [_]Bytes{ "random", "sequential", "lastinstalled", "random" }, 0..) |script, target, i| {
        try s.stage.start(script, false, 0);
        try s.advance(100);
        const request = try relay.decode(relay.Notice, a, try s.bridge.poll(a));
        try std.testing.expectEqual(if (i == 3) @as(@FieldType(relay.Notice, "kind"), .call_ghost) else .switch_ghost, request.kind);
        try std.testing.expectEqualStrings(target, request.target);
        try std.testing.expectEqual(.script, request.trigger);
        try std.testing.expectEqualStrings(script, request.script);
        if (request.kind == .switch_ghost) try s.notice(a, .{ .kind = .peer_declined });
        try s.stage.start(script, true, 0);
        try s.advance(100);
        try std.testing.expectEqualStrings("", try s.bridge.poll(a));
    }
    try s.stage.start("\\![call,ghost,Second,--option=raise-event]", false, 0);
    try s.advance(100);
    var request = try relay.decode(relay.Notice, a, try s.bridge.poll(a));
    try std.testing.expectEqual(.automatic, request.trigger);
    request.destination = second;
    try std.testing.expectEqualStrings("Come\\e", try s.handle(a, .{ .signal = &request }));
    try std.testing.expectEqual(1, capture.calls);
    try s.userControl(a, .{ .kind = .switch_ghost, .scope = 1, .menu_scope = 0, .value = second.path });
    var menu_request = try relay.decode(relay.Notice, a, try s.bridge.poll(a));
    try std.testing.expectEqual(.manual, menu_request.trigger);
    menu_request.destination = second;
    capture.manual = true;
    try s.userControl(a, .{ .kind = .ghost_options, .value = "reset_display" });
    _ = try s.bridge.poll(a);
    _ = try s.handle(a, .{ .signal = &menu_request });
    try s.advance(s.stage.player.due);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon }, .generation = s.stage.generation });
    try std.testing.expect(!s.done and s.close_by == null);
    try std.testing.expectEqual(.switch_cancelled, (try relay.decode(relay.Notice, a, try s.bridge.poll(a))).kind);
    try s.userControl(a, .{ .kind = .shell_scale, .number = 139 });
    try std.testing.expectEqual(139, s.stage.display.shell_scale);
    _ = try s.bridge.poll(a);
    _ = try s.handle(a, .{ .signal = &.{ .kind = .manager_proxy, .manager_proxy = true } });
    try s.stage.publish(&s.properties, .{}, 0, &.{});
    var resumed = fixture.bridge.take() orelse return error.MissingMenu;
    defer resumed.memory.deinit();
    try std.testing.expect(resumed.popup.?.manager_proxy == true);
    _ = try s.send(a, .{ .id = "OnPrivate", .confidential = true });
    try s.advance(s.stage.player.due);
    try std.testing.expectEqualStrings("", try s.bridge.poll(a));
    try s.reportDeparture();
    try std.testing.expect(std.mem.find(u8, s.bridge.final_report, "secret") == null);
    capture.fallback = true;
    _ = try s.handle(a, .{ .signal = &menu_request });
    try std.testing.expect(s.done);
    try std.testing.expectEqual(2, capture.changes);
    try std.testing.expectEqual(1, capture.closes);
}

test "Ghost lifecycle silent switch snapshots the initiating script without running OnClose or trailing commands" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const script = "switch\\_+\\![call,ghost,Next]\\-";
    try s.stage.start(script, false, 0);
    try s.advance(0);
    try std.testing.expect(!s.done);
    const switch_request = try relay.decode(relay.Notice, a, try s.bridge.poll(a));
    try std.testing.expectEqual(.switch_ghost, switch_request.kind);
    _ = try s.handle(a, .{ .signal = &.{ .kind = .peer_declined } });
    try s.advance(0);
    try std.testing.expect(s.done);
    try std.testing.expectEqual(.call_ghost, (try relay.decode(relay.Notice, a, try s.bridge.poll(a))).kind);

    var target: ExplorerTest = undefined;
    try target.init(a, tmp.dir);
    defer target.deinit();
    target.session.client.call = struct {
        fn reject(_: *anyopaque, _: Allocator, _: Bytes) !Bytes {
            return error.UnexpectedEvent;
        }
    }.reject;
    _ = try target.session.handle(a, .{ .signal = &switch_request });
    try std.testing.expect(target.session.done);
    try target.session.reportDeparture();
    const final = try relay.decode(relay.Notice, a, target.bridge.final_report);
    try std.testing.expectEqualStrings(script, final.script);
}

test "Ghost lifecycle private choices retain confidentiality after a public continuation and a hover" {
    const Private = struct {
        fn exchange(_: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID") orelse return error.MissingEvent;
            if (is(id, "OnCode")) {
                try std.testing.expect(is("secret", msg.get("Reference0").?));
                return "SHIORI/3.0 200 OK\r\nValue: \\q[OK,\"script:secret\\![call,ghost,B]\"]\\q[More,private]\\e\r\n\r\n";
            }
            if (is(id, "OnChoiceEnter")) return "SHIORI/3.0 200 OK\r\nValue: \\Csecret\\e\r\n\r\n";
            if (is(id, "OnChoiceSelect")) return "SHIORI/3.0 200 OK\r\nValue: secret\\![call,ghost,B]\\e\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for (0..2) |index| {
        var fixture: ExplorerTest = undefined;
        try fixture.init(a, tmp.dir);
        defer fixture.deinit();
        const s = &fixture.session;
        s.client.call = Private.exchange;
        try s.stage.start("\\![open,passwordinput,OnCode,-1]", false, 0);
        try s.advance(0);
        try s.gesture(a, .{ .editor_serial = s.stage.prompt.serial, .input = .{ .kind = .text, .text = "secret" } });
        try s.gesture(a, .{ .editor_serial = s.stage.prompt.serial, .input = .{ .kind = .key, .vk = 13 } });
        try s.advance(s.stage.player.due);
        try s.play(a, .{ .id = "OnContinue" }, "\\Cpublic\\e", .replace, 0);
        try s.advance(s.stage.player.due);
        s.stage.info.others = &.{"B"};
        const hit = t.Hit{ .part = .balloon, .label = @intCast(index), .link_revision = s.stage.player.linkRevision(0), .choice_revision = s.stage.player.link(0, @intCast(index)).?.revision };
        try s.gesture(a, .{ .input = .{ .kind = .move }, .hit = hit, .generation = s.stage.generation });
        try s.advance(s.stage.player.due);
        try std.testing.expect((try s.bridge.poll(a)).len == 0);
        try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = hit, .generation = s.stage.generation });
        try s.advance(s.stage.player.due);
        try std.testing.expect(is("secret\\![call,ghost,B]", std.mem.trimEnd(u8, s.stage.player.source, "\\e")));
        try std.testing.expect((try s.bridge.poll(a)).len == 0);
        try s.reportDeparture();
        try std.testing.expect(std.mem.find(u8, s.bridge.final_report, "secret") == null);
    }
}

test "Ghost lifecycle unknown and valid raised calls serialize before the script closes" {
    const Handler = struct {
        calls: usize = 0,

        fn exchange(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, raw);
            try std.testing.expectEqualStrings("OnGhostCalling", msg.get("ID").?);
            try std.testing.expectEqualStrings("B", msg.get("Reference0").?);
            try std.testing.expectEqualStrings("automatic", msg.get("Reference1").?);
            self.calls += 1;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var handler = Handler{};
    s.client.context = &handler;
    s.client.call = Handler.exchange;
    try s.stage.start("\\![call,ghost,unknown,--option=raise-event]\\![call,ghost,Second,--option=raise-event]\\-", false, 0);
    try s.advance(0);
    try s.advance(100);
    try std.testing.expect(!s.done);
    const missing = try relay.decode(relay.Notice, a, try s.bridge.poll(a));
    try std.testing.expectEqualStrings("unknown", missing.target);
    _ = try s.handle(a, .{ .signal = &.{ .kind = .peer_declined } });
    try s.advance(100);
    try std.testing.expect(!s.done);
    var request = try relay.decode(relay.Notice, a, try s.bridge.poll(a));
    try std.testing.expectEqualStrings("Second", request.target);
    request.destination = .{ .name = "Second", .sakura = "B", .path = "/b" };
    _ = try s.handle(a, .{ .signal = &request });
    try std.testing.expectEqual(1, handler.calls);
    try s.advance(200);
    try std.testing.expect(s.done);
}

test "Ghost lifecycle mixed charset requests preserve the trigger and usable target fields" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var probe = CallProbe{};
    s.client.charset = "Shift_JIS";
    probe.attach(s);
    _ = try s.handle(a, .{ .signal = &.{
        .kind = .call_ghost,
        .trigger = .manual,
        .destination = .{ .sakura = "B", .name = "Second\u{1f600}", .path = "/b" },
    } });
    try std.testing.expect(std.mem.find(u8, probe.last, "ID: OnGhostCalling\r\nReference0: B\r\nReference1: manual\r\nReference2: \r\nReference3: /b\r\n") != null);
    probe.answer = "SHIORI/3.0 200 OK\r\nValue: Bye\\e\r\n\r\n";
    _ = try s.handle(a, .{ .signal = &.{
        .kind = .switch_ghost,
        .trigger = .automatic,
        .destination = .{ .sakura = "\u{1f600}", .name = "Second", .path = "/\u{1f600}" },
    } });
    const msg = try @import("protocol.zig").parse(a, probe.last);
    try std.testing.expectEqualStrings("OnGhostChanging", msg.get("ID").?);
    try std.testing.expectEqualStrings("", msg.get("Reference0").?);
    try std.testing.expectEqualStrings("automatic", msg.get("Reference1").?);
    try std.testing.expectEqualStrings("Second", msg.get("Reference2").?);
    try std.testing.expectEqualStrings("", msg.get("Reference3").?);
}

test "Ghost lifecycle mixed charset announcements preserve scripts and original metadata for other recipients" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var probe = CallProbe{};
    s.client.charset = "Shift_JIS";
    probe.attach(s);
    var info = s.stage.info;
    info.origin = .{ .kind = .change, .sakura = "\u{1f600}", .name = "Previous", .path = "/prev", .script = "bye", .shell = "Night\u{1f600}" };
    info.name = "Next\u{1f600}";
    const event = try ghost_peers.booted(a, info, "hello");
    try s.notice(a, .{ .kind = .event, .event = event });
    const msg = try @import("protocol.zig").parse(a, probe.last);
    try std.testing.expectEqualStrings("OnOtherGhostChanged", msg.get("ID").?);
    try std.testing.expectEqualStrings("", msg.get("Reference0").?);
    try std.testing.expectEqualStrings("A", msg.get("Reference1").?);
    try std.testing.expectEqualStrings("bye", msg.get("Reference2").?);
    try std.testing.expectEqualStrings("hello", msg.get("Reference3").?);
    try std.testing.expectEqualStrings("Previous", msg.get("Reference4").?);
    try std.testing.expectEqualStrings("", msg.get("Reference5").?);
    try std.testing.expectEqualStrings("", msg.get("Reference14").?);
    try std.testing.expectEqualStrings("Day", msg.get("Reference15").?);
    s.client.charset = "UTF-8";
    try s.notice(a, .{ .kind = .event, .event = event });
    const original = try @import("protocol.zig").parse(a, probe.last);
    try std.testing.expectEqualStrings("Next\u{1f600}", original.get("Reference5").?);
    try std.testing.expectEqualStrings("Night\u{1f600}", original.get("Reference14").?);
}

test "Ghost lifecycle unrepresentable scripts do not abort a Shift_JIS recipient or shift other references" {
    const Capture = struct {
        received: u32 = 0,

        fn exchange(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID") orelse return error.MissingEvent;
            if (is(id, "OnGhostCalled") or is(id, "OnGhostChanged") or is(id, "OnOtherGhostClosed")) {
                self.received += 1;
                try std.testing.expectEqualStrings("Caller", msg.get("Reference0").?);
                try std.testing.expect(msg.get("Reference1") == null);
                try std.testing.expectEqualStrings("First", msg.get("Reference2").?);
                try std.testing.expectEqualStrings("Day", msg.get("Reference7").?);
            } else if (is(id, "OnOtherGhostChanged")) {
                self.received += 1;
                try std.testing.expect(msg.get("Reference2") == null);
                try std.testing.expectEqualStrings("OK", msg.get("Reference3").?);
                try std.testing.expectEqualStrings("Day", msg.get("Reference15").?);
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var capture = Capture{};
    const s = &fixture.session;
    s.client = .{ .charset = "Shift_JIS", .context = &capture, .call = Capture.exchange };
    const source = "hello\u{1f600}";
    s.stage.info.origin = .{ .kind = .call, .sakura = "Caller", .name = "First", .path = "/first", .script = source };
    try s.startup();
    s.stage.info.origin.?.kind = .change;
    try lifecycle.boot(a, s.dispatcher(), s.stage.info);
    try s.notice(a, .{ .kind = .event, .event = try ghost_peers.booted(a, s.stage.info, "OK") });
    try s.notice(a, .{ .kind = .event, .event = try ghost_peers.closed(a, "Caller", "First", .{ .kind = .stopped, .script = source, .shell = "Day" }) });
    try std.testing.expectEqual(4, capture.received);
}

test "Ghost lifecycle installation interrupts boot and a later balloon timeout retains public closing text" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    s.client.call = struct {
        fn exchange(_: *anyopaque, arena: Allocator, raw: Bytes) !Bytes {
            const msg = try @import("protocol.zig").parse(arena, raw);
            if (is(msg.get("ID") orelse "", "OnGhostCalled")) return "SHIORI/3.0 200 OK\r\nValue: wait\\xboot\\e\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    }.exchange;
    s.stage.info.origin = .{ .kind = .call, .sakura = "Caller", .name = "First", .path = "/first" };
    try s.startup();
    try s.advance(s.stage.player.due);
    try std.testing.expect(s.stage.player.waiting);
    try s.notice(a, .{ .kind = .install_error, .reason = "unsupported", .target = "InvalidPackage" });
    try s.advance(s.stage.player.due);
    try std.testing.expect(!s.stage.player.busy);
    try std.testing.expectEqualStrings("", try s.bridge.poll(a));
    try s.play(a, .{ .id = "OnTalk" }, "last public\\e", .replace, 0);
    try s.advance(s.stage.player.due);
    try s.expireBalloon(a);
    try std.testing.expectEqualStrings("", s.stage.player.source);
    try s.close(a, .{ .kind = .close });
    try s.reportDeparture();
    const final = try relay.decode(relay.Notice, a, s.bridge.final_report);
    try std.testing.expectEqualStrings("last public\\e", final.script);
}

test "Ghost lifecycle silent manual switch never exports speech from before the switch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for ([_]bool{ false, true }) |expired| {
        var fixture: ExplorerTest = undefined;
        try fixture.init(a, tmp.dir);
        defer fixture.deinit();
        const s = &fixture.session;
        try s.play(a, .{ .id = "OnTalk" }, "previous dialogue\\e", .replace, 0);
        try s.advance(s.stage.player.due);
        if (expired) try s.expireBalloon(a);
        try s.notice(a, .{ .kind = .switch_ghost, .destination = .{ .path = "/next", .name = "Next", .sakura = "B" } });
        try std.testing.expect(s.done);
        try s.reportDeparture();
        const final = try relay.decode(relay.Notice, a, s.bridge.final_report);
        try std.testing.expectEqualStrings("", final.script);
    }
}

const CallProbe = struct {
    answer: Bytes = "SHIORI/3.0 204 No Content\r\n\r\n",
    memory: Allocator = undefined,
    last: Bytes = "",
    count: usize = 0,

    fn attach(self: *@This(), session: *Session) void {
        self.memory = session.lifetime;
        session.client.context = self;
        session.client.call = exchange;
        session.plugins.dispatcher = session.dispatcher();
    }

    fn exchange(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        if (std.mem.find(u8, frame, "ID: OnTranslate\r\n") != null) return "SHIORI/3.0 204 No Content\r\n\r\n";
        self.count += 1;
        self.last = try self.memory.dupe(u8, frame);
        return self.answer;
    }

    fn submit(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
        const session: *Session = @ptrCast(@alignCast(ctx));
        return session.handle(a, .{ .signal = &try relay.decode(relay.Notice, a, raw) });
    }
};

test "resident calls: timer notifyother routes once, aggregates only failures and keeps original arguments and privilege" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixtures: [4]ExplorerTest = undefined;
    var probes: [fixtures.len]CallProbe = @splat(.{});
    for (&fixtures, &probes) |*fixture, *probe| {
        try fixture.init(a, tmp.dir);
        probe.attach(&fixture.session);
    }
    defer for (&fixtures) |*fixture| fixture.deinit();
    const sender = &fixtures[0].session;
    probes[1].answer = "SHIORI/3.0 200 OK\r\nValue: ignored\r\n\r\n";
    const peers = [_]peer_calls.Peer{
        .{ .name = "OK", .sakura = "alias", .id = "one", .context = &fixtures[1].session, .submit = CallProbe.submit },
        .{ .name = "Silent", .sakura = "B", .id = "two", .context = &fixtures[2].session, .submit = CallProbe.submit },
        .{ .name = "Busy", .sakura = "C", .id = "three", .context = &fixtures[3].session, .submit = CallProbe.submit },
    };
    fixtures[3].session.minimized = true;
    try sender.stage.start("\\![timernotifyother,80,1,C\x01alias\x01Missing\x01B\x01one,OnCommunicate,,x,]", true, 0);
    try sender.advance(0);
    try std.testing.expectEqualStrings("", try sender.bridge.poll(a));
    sender.clock_second = Io.Clock.real.now(sender.io).toSeconds();
    try sender.scheduled(a, sender.timers.next().?);
    try std.testing.expect(sender.timers.next() == null);
    const msg = try relay.decode(relay.Notice, a, try sender.bridge.poll(a));
    const failure = (try peer_calls.route(a, &peers, msg)).?;
    _ = try CallProbe.submit(sender, a, try relay.encode(a, failure));
    try std.testing.expectEqual(1, probes[1].count);
    try std.testing.expect(!fixtures[1].session.stage.player.busy);
    try std.testing.expect(std.mem.startsWith(u8, probes[1].last, "NOTIFY SHIORI/3.0\r\n"));
    try std.testing.expect(std.mem.find(u8, probes[1].last, "Sender: A\r\nSenderType: external,raise\r\nSecurityLevel: external\r\n") != null);
    try std.testing.expectEqual(0, probes[3].count);
    try std.testing.expect(std.mem.find(u8, probes[0].last, "SecurityLevel: external\r\n") != null);
    try std.testing.expect(std.mem.find(u8, probes[0].last, "ID: OnNotifyOtherFailure\r\nReference0: minimized\x01notfound\x01204\r\nReference1: C\x01Missing\x01B\r\nReference2: OnCommunicate\r\nReference3: \r\nReference4: x\r\nReference5: \r\n") != null);

    try sender.stage.start("\\![raiseother,__SYSTEM_ALL_GHOST__,OnWave,a]", false, 0);
    try sender.advance(0);
    const all = try relay.decode(relay.Notice, a, try sender.bridge.poll(a));
    const mixed = (try peer_calls.route(a, &peers, all)).?;
    _ = try CallProbe.submit(sender, a, try relay.encode(a, mixed));
    try std.testing.expect(fixtures[1].session.stage.player.busy);
    try std.testing.expect(!fixtures[1].session.stage.player.external);
    try std.testing.expect(std.mem.find(u8, probes[1].last, "SenderType: external,raise\r\nSecurityLevel: local\r\n") != null);
    try std.testing.expect(std.mem.find(u8, probes[0].last, "ID: OnRaiseOtherFailure\r\nReference0: 204\x01minimized\r\nReference1: Silent\x01Busy\r\nReference2: OnWave\r\nReference3: a\r\n") != null);
    try std.testing.expect(try peer_calls.route(a, peers[0..1], all) == null);
    const alone = (try peer_calls.route(a, &.{}, all)).?;
    try std.testing.expectEqualStrings("notfound", alone.event.?.refs[0].?);
}

test "resident calls: actual worker blocks busy targets without invoking SHIORI and reports legacy status" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const session = &f.session;
    var probe: CallProbe = .{ .answer = "SHIORI/2.6 503 Service Unavailable\r\n\r\n" };
    probe.attach(session);
    session.client.legacy = "2.6";
    const incoming: relay.Notice = .{ .kind = .other_call, .target = "A", .event = .{ .id = "OnTest", .refs = &.{ "", "arg" }, .external = true } };
    const command: relay.Command = .{ .signal = &incoming };
    try session.stage.start("\\t\\x", false, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("timecritical", try session.handle(a, command));
    try session.stage.start("\\![enter,passivemode]", false, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("passivemode", try session.handle(a, command));
    try session.stage.start("\\![leave,passivemode]\\![enter,inductionmode]", false, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("inductionmode", try session.handle(a, command));
    try std.testing.expectEqual(0, probe.count);
    try session.stage.start("\\![leave,inductionmode]", false, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("503", try session.handle(a, command));
    try std.testing.expect(std.mem.startsWith(u8, probe.last, "GET Sentence SHIORI/2.6\r\n"));
    try std.testing.expect(std.mem.find(u8, probe.last, "SecurityLevel: external\r\nEvent: OnTest\r\nReference0: \r\nReference1: arg\r\n") != null);
}

test "resident calls: missing and disabled plugin failures play as events, timer and external roles stay separate" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const session = &f.session;
    var probe: CallProbe = .{};
    probe.attach(session);
    try tmp.dir.createDirPath(session.io, "plugin/p");
    try tmp.dir.writeFile(session.io, .{ .sub_path = "plugin/p/descript.txt", .data = "type,plugin\nname,Stamp\nid,stamp-id\nfilename,module.so\n" });
    try tmp.dir.writeFile(session.io, .{ .sub_path = "plugin/p/module.so", .data = "never load this" });
    try explorer.setPlugin(session.io, a, f.bridge.config.base, try tmp.dir.realPathFileAlloc(session.io, "plugin/p", a), false, false);
    try session.stage.start("\\![timerraiseplugin,50,1,Stamp,OnAdd,,late,]\\![notifyplugin,Missing,OnProbe,--x,]", false, 0);
    try session.advance(0);
    try std.testing.expect(std.mem.find(u8, probe.last, "ID: OnNotifyPluginFailure\r\nReference0: notfound\r\nReference1: Missing\r\nReference2: OnProbe\r\nReference3: --x\r\nReference4: \r\n") != null);
    try session.stage.start("\\![timerraiseplugin,0,1,Stamp,OnAdd]\\![raiseplugin,Stamp,OnAdd]\\![timerraise,0,1,OnAdd]", true, 0);
    try session.advance(0);
    try std.testing.expectEqual(1, probe.count);
    probe.answer = "SHIORI/3.0 200 OK\r\nValue: fallback\r\n\r\n";
    session.clock_second = Io.Clock.real.now(session.io).toSeconds();
    try session.scheduled(a, session.timers.next().?);
    try std.testing.expect(std.mem.find(u8, probe.last, "ID: OnRaisePluginFailure\r\nReference0: disabled\r\nReference1: stamp-id\r\nReference2: OnAdd\r\nReference3: \r\nReference4: late\r\nReference5: \r\n") != null);
    try std.testing.expectEqualStrings("fallback", session.stage.player.source);
    try std.testing.expectEqual(1, session.depth);
    probe.answer = "SHIORI/3.0 204 No Content\r\n\r\n";
    try session.stage.start("\\![raiseplugin,random,OnPick,first]", false, 0);
    try session.advance(0);
    try std.testing.expect(std.mem.find(u8, probe.last, "ID: OnRaisePluginFailure\r\nReference0: disabled\r\nReference1: stamp-id\r\nReference2: OnPick\r\nReference3: first\r\n") != null);
    try session.stage.start("\\![notifyplugin,lastinstalled,OnNew,last]", false, 0);
    try session.advance(0);
    try std.testing.expect(std.mem.find(u8, probe.last, "ID: OnNotifyPluginFailure\r\nReference0: disabled\r\nReference1: stamp-id\r\nReference2: OnNew\r\nReference3: last\r\n") != null);
}

test "resident calls: CP932 plugin failures use a representable name or omit only the unavailable identity" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const session = &f.session;
    session.client.charset = "CP932";
    var probe: CallProbe = .{};
    probe.attach(session);
    const io = session.io;
    try tmp.dir.createDirPath(io, "plugin/p");
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/p/module.so", .data = "never load this" });
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/p/descript.txt", .data = "charset,UTF-8\ntype,plugin\nname,Stamp\nid,도장\nfilename,module.so\n" });
    try explorer.setPlugin(io, a, f.bridge.config.base, try tmp.dir.realPathFileAlloc(io, "plugin/p", a), false, false);
    try session.stage.start("\\![raiseplugin,Stamp,OnAdd,,あ]", false, 0);
    try session.advance(0);
    try std.testing.expect(std.mem.find(u8, probe.last, "ID: OnRaisePluginFailure\r\nReference0: disabled\r\nReference1: Stamp\r\nReference2: OnAdd\r\nReference3: \r\nReference4: \x82\xa0\r\n") != null);

    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/p/descript.txt", .data = "charset,UTF-8\ntype,plugin\nname,스탬프\nid,도장\nfilename,module.so\n" });
    session.client.legacy = "2.6";
    probe.answer = "SHIORI/2.6 204 No Content\r\n\r\n";
    try session.stage.start("\\![notifyplugin,random,OnPick,あ,,later]", false, 0);
    try session.advance(0);
    try std.testing.expect(std.mem.find(u8, probe.last, "Event: OnNotifyPluginFailure\r\nReference0: disabled\r\nReference2: OnPick\r\nReference3: \x82\xa0\r\nReference4: \r\nReference5: later\r\n") != null);
    try std.testing.expectEqual(2, probe.count);
}

test "resident calls: observers receive exact sender flags before and after, private nested replies stay local" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var f: ExplorerTest = undefined;
    try f.init(a, tmp.dir);
    defer f.deinit();
    const session = &f.session;
    session.stage.info.others = &.{"B"};
    try session.play(a, .{ .id = "OnStamp", .sender_type = "external,plugin", .external = true, .refs = &.{ "a", null, "", "b" } }, "stamp", .replace, 1);
    const before = try relay.decode(relay.Notice, a, try f.bridge.poll(a));
    try std.testing.expectEqual(.talk_before, before.kind);
    try std.testing.expectEqualDeep(@as([]const ?Bytes, &.{ "Test", "A", "plugin-event", "OnStamp", "stamp", "a\x01\x01\x01b" }), before.event.?.refs);
    try session.finishTalk(a, true);
    const after = try relay.decode(relay.Notice, a, try f.bridge.poll(a));
    try std.testing.expectEqualStrings("break,plugin-event", after.event.?.refs[2].?);
    try session.play(a, .{ .id = "", .sender_type = "external,plugin", .external = true, .notranslate = true }, "fallback", .replace, 1);
    const raw = try relay.decode(relay.Notice, a, try f.bridge.poll(a));
    try std.testing.expectEqualStrings("notranslate,plugin-script", raw.event.?.refs[2].?);
    try session.finishTalk(a, false);
    _ = try f.bridge.poll(a);
    try session.play(a, .{ .id = "", .sender_type = "external,sstp,owned", .external = true, .notranslate = true }, "hello", .replace, 0);
    const remote = try relay.decode(relay.Notice, a, try f.bridge.poll(a));
    try std.testing.expectEqualStrings("sstp-send,owned,remote,notranslate", remote.event.?.refs[2].?);
    try session.finishTalk(a, false);
    _ = try f.bridge.poll(a);
    var probe: CallProbe = .{ .answer = "SHIORI/3.0 200 OK\r\nValue: \\![raiseother,B,OnLeak,hidden]\\![notifyplugin,P,OnLeak]\\![timerraiseother,50,1,B,OnLeak]\\![raise,OnNested]\r\nReference0: B\r\nValueNotify: \\![raiseother,B,OnLeak]\r\n\r\n" };
    probe.attach(session);
    _ = try session.send(a, .{ .id = "OnPassword", .confidential = true });
    probe.answer = "SHIORI/3.0 200 OK\r\nValue: \\q[private,OnClick,hidden]\r\n\r\n";
    try session.advance(relay.time(session.io));
    try std.testing.expectEqual(2, probe.count);
    try std.testing.expect(std.mem.find(u8, probe.last, "SecurityLevel: external\r\n") != null);
    try std.testing.expect(session.timers.next() == null);
    try session.advance(relay.time(session.io));
    const label = (try session.stage.player.actors(a))[0].spans[0].label.?;
    probe.answer = "SHIORI/3.0 200 OK\r\nValue: hidden\r\nReference0: B\r\n\r\n";
    try session.gesture(a, .{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon, .label = label, .link_revision = session.stage.player.linkRevision(0), .choice_revision = session.stage.player.link(0, label).?.revision }, .generation = session.stage.generation });
    try std.testing.expect(std.mem.find(u8, probe.last, "ID: OnClick\r\nReference0: hidden\r\n") != null);
    try std.testing.expectEqualStrings("", try f.bridge.poll(a));
}

test "resident calls: password references cannot escape through communication or ValueNotify" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    var probe: CallProbe = .{ .answer = "SHIORI/3.0 200 OK\r\nValue: secret\r\nReference0: Other\r\nValueNotify: \\![raiseother,Other,OnForward,secret]\r\n\r\n" };
    probe.attach(session);
    _ = try session.send(a, .{ .id = "OnRead", .refs = &.{ "safe", "--password=secret" } });
    try std.testing.expectEqualStrings("secret", session.stage.player.source);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "resident calls: retained choices use their own privacy after either direction of append" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for ([_]bool{ true, false }) |private| {
        for ([_]@FieldType(t.Input, "kind"){ .move, .up }) |action| {
            var f: ExplorerTest = undefined;
            try f.init(a, tmp.dir);
            defer f.deinit();
            const session = &f.session;
            var probe: CallProbe = .{ .answer = "SHIORI/3.0 200 OK\r\nValue: \\q[retained,OnRetained,argument]\r\n\r\n" };
            probe.attach(session);
            _ = try session.send(a, .{ .id = "OnOriginal", .confidential = private });
            try session.advance(session.stage.player.due);
            probe.answer = "SHIORI/3.0 200 OK\r\nValue: \\Cmore\r\n\r\n";
            _ = try session.send(a, .{ .id = "OnAppend", .confidential = !private });
            try session.advance(session.stage.player.due);
            session.stage.info.others = &.{"B"};
            probe.answer = "SHIORI/3.0 200 OK\r\nValue: reaction\r\n\r\n";
            const label = (try session.stage.player.actors(a))[0].spans[0].label.?;
            try session.gesture(a, .{ .input = .{ .kind = action }, .hit = .{ .part = .balloon, .label = label, .link_revision = session.stage.player.linkRevision(0), .choice_revision = session.stage.player.link(0, label).?.revision }, .generation = session.stage.generation });
            const id: Bytes = if (action == .move) "OnChoiceEnter" else "OnRetained";
            const request = try @import("protocol.zig").parse(a, probe.last);
            try std.testing.expectEqualStrings(id, request.get("ID").?);
            try std.testing.expectEqualStrings(if (private) "external" else "local", request.get("SecurityLevel").?);
            const out = try f.bridge.poll(a);
            if (private) {
                try std.testing.expectEqualStrings("", out);
            } else {
                const talk = (try relay.decode(relay.Notice, a, out)).event.?;
                try std.testing.expectEqualStrings("OnOtherGhostTalk", talk.id);
                try std.testing.expectEqualStrings(id, talk.refs[3].?);
                try std.testing.expectEqualStrings(if (action == .move) "retained\x01OnRetained\x01argument" else "argument", talk.refs[5].?);
            }
        }
    }
}

test "dialogue modes suppress restoration and speech clocks but only passive disarms choice and balloon deadlines" {
    const Watch = struct {
        mode: Bytes = "passive",
        second: bool = false,
        minute: bool = false,
        hour: bool = false,
        choice: bool = false,
        balloon: bool = false,

        fn exchange(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID") orelse return error.MissingEvent;
            const status = msg.get("Status") orelse "";
            if (is(id, "OnSecondChange") or is(id, "OnMinuteChange")) {
                const normal = self.mode.len == 0;
                try std.testing.expectEqualStrings(if (normal) "GET" else "NOTIFY", msg.method.?);
                try std.testing.expectEqualStrings(if (normal) "1" else "0", msg.get("Reference3").?);
                if (normal) {
                    try std.testing.expect(std.mem.find(u8, status, "passive") == null and std.mem.find(u8, status, "induction") == null);
                } else try std.testing.expect(std.mem.find(u8, status, self.mode) != null);
                if (is(id, "OnSecondChange")) self.second = true else self.minute = true;
            } else if (is(id, "OnHourTimeSignal")) {
                try std.testing.expect(self.mode.len == 0);
                try std.testing.expectEqualStrings("1", msg.get("Reference3").?);
                self.hour = true;
            } else if (is(id, "OnChoiceTimeout")) {
                self.choice = true;
            } else if (is(id, "OnBalloonTimeout")) {
                self.balloon = true;
            } else return error.UnexpectedEvent;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var watch: Watch = .{};
    s.client.context = &watch;
    s.client.call = Watch.exchange;
    s.bridge.config.headless = true; // Isolate the dialogue clock from live interface changes.
    s.hour_pending = true;
    try s.stage.start("first\\![set,balloontimeout,25]", false, 0);
    try s.advance(0);
    try std.testing.expectEqual(25, s.timeout_at);
    try s.stage.start("\\![enter,passivemode]held\\![set,balloontimeout,2]", false, 10);
    try s.advance(10);
    try s.scheduled(a, 100);
    try std.testing.expect(!watch.balloon and s.timeout_at == null);
    try s.timeEvent(a, 100, "OnSecondChange");
    try s.timeEvent(a, 100, "OnMinuteChange");
    try std.testing.expect(watch.second and watch.minute);
    try s.stage.start("\\![leave,passivemode]\\q[yes,OnYes]\\![set,choicetimeout,3]", true, 101);
    try s.advance(101);
    try s.scheduled(a, 999);
    try std.testing.expect(!watch.choice and s.stage.player.choices() and s.timeout_at == null);

    watch = .{ .mode = "induction" };
    try s.stage.start("\\![enter,inductionmode]\\![leave,passivemode]\\q[yes,OnYes]\\![set,choicetimeout,15]", false, 1000);
    try s.advance(1000);
    try s.scheduled(a, 1014);
    try std.testing.expect(!watch.choice);
    try s.scheduled(a, 1015);
    try std.testing.expect(watch.choice and !s.stage.player.choices() and s.restore_at == null);
    try s.stage.start("second\\![set,balloontimeout,8]", false, 1020);
    try s.advance(1020);
    try s.timeEvent(a, 1020, "OnSecondChange");
    try s.timeEvent(a, 1020, "OnMinuteChange");
    try std.testing.expect(watch.second and watch.minute);
    try s.scheduled(a, 1028);
    try std.testing.expect(watch.balloon and s.restore_at == null);
    watch = .{ .mode = "" };
    try s.stage.start("\\![leave,inductionmode]back\\![set,balloontimeout,7]", false, 1030);
    try s.advance(1030);
    try s.timeEvent(a, 1030, "OnSecondChange");
    try s.scheduled(a, 1037);
    try std.testing.expect(watch.second and watch.hour and watch.balloon and s.restore_at != null);
    try s.stage.start("\\![enter,passivemode]held", false, 1040);
    try s.advance(1040);
    try std.testing.expect(s.restore_at == null);
}

test "dialogue mode protects playback from stale controls and file drops without blocking choices, pages or script actions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const player = &s.stage.player;
    const noCalls = struct {
        fn exchange(_: *anyopaque, _: Allocator, _: Bytes) !Bytes {
            return error.UnexpectedEvent;
        }
    };
    s.client.call = noCalls.exchange;
    try s.stage.start("\\![enter,passivemode]protected\\_w[500]\\x\\![change,ghost,Other]", false, 0);
    try s.advance(0);
    const generation = s.stage.generation;
    const click: relay.Gesture = .{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon }, .generation = generation };
    try s.gesture(a, click);
    var right = click;
    right.input.button = 1;
    try s.gesture(a, right);
    var emergency = fixture.bridge.take() orelse return error.MissingEscapeMenu;
    defer emergency.memory.deinit();
    try std.testing.expectEqual(.passive, emergency.popup.?.dialogue_mode);
    try s.gesture(a, .{ .input = .{ .kind = .drop, .text = "/tmp/p.nar\x01/tmp/notes" } });
    const installed: nar.Result = .{ .items = &.{.{ .kind = .balloon, .name = "New", .path = fixture.ghost.root, .replaced = false }} };
    try s.notice(a, .{ .kind = .install_begin });
    try s.notice(a, .{ .kind = .refresh, .result = installed });
    try s.notice(a, .{ .kind = .install_success, .result = installed });
    try s.userControl(a, .{ .kind = .switch_ghost, .value = "Other" });
    try s.userControl(a, .{ .kind = .hide_balloon });
    try std.testing.expectError(error.DialogueRestricted, fixture.run(a, .{ .kind = .headline, .fallback = "replace" }));
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try std.testing.expectEqual(generation, s.stage.generation);
    s.client.call = ExplorerTest.exchange;
    try s.gesture(a, .{ .input = .{ .kind = .key, .vk = 27 } });
    try s.advance(500);
    try std.testing.expect(player.waiting);
    try s.gesture(a, click);
    try s.advance(player.due);
    const action = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.switch_ghost, action.kind);
    try std.testing.expectEqualStrings("Other", action.target);
    try s.notice(a, .{ .kind = .peer_declined });

    try s.stage.start("\\q[Continue,OnContinue]\\![set,choicetimeout,40]", false, 600);
    try s.advance(600);
    try s.userControl(a, .{ .kind = .leave_dialogue });
    try std.testing.expect(player.choices() and s.timeout_at != null);
    try s.stage.start("\\![enter,inductionmode]\\q[Continue,OnContinue]", false, 700);
    try s.advance(700);
    var choice = click;
    choice.generation = s.stage.generation;
    choice.hit.label = 0;
    try s.gesture(a, choice);
    try std.testing.expect(!player.choices());
}

test "dialogue mode distinguishes ordinary, emergency, script and host exits and passive minimization" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    try s.stage.start("\\![enter,passivemode]\\t\\x", false, 0);
    try s.advance(0);
    try s.gesture(a, .{ .input = .{ .kind = .minimize } });
    try std.testing.expect(!s.minimized and fixture.bridge.restore_minimized.swap(false, .acq_rel));
    try s.gesture(a, .{ .input = .{ .kind = .restore } });
    try s.stage.start("\\![set,windowstate,minimize]\\x", false, 10);
    try s.advance(10);
    try s.gesture(a, .{ .input = .{ .kind = .minimize } });
    try std.testing.expect(s.minimized and !fixture.bridge.restore_minimized.load(.acquire));
    try s.gesture(a, .{ .input = .{ .kind = .restore } });
    try s.userControl(a, .{ .kind = .close });
    try s.userControl(a, .{ .kind = .quit });
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try s.userControl(a, .{ .kind = .force_quit });
    try std.testing.expectEqual(.force_quit, (try relay.decode(relay.Notice, a, try fixture.bridge.poll(a))).kind);
    try s.gesture(a, .{ .input = .{ .kind = .key, .ctrl = true, .shift = true, .vk = 46 } });
    try std.testing.expect(!s.stage.player.busy and s.stage.player.dialogue_mode == .normal);
    try s.stage.start("\\![enter,inductionmode]text", false, 100);
    try s.advance(100);
    try s.gesture(a, .{ .input = .{ .kind = .minimize } });
    try std.testing.expect(s.minimized);
    try s.gesture(a, .{ .input = .{ .kind = .restore } });
    try std.testing.expect(!s.minimized);
    try s.userControl(a, .{ .kind = .close });
    try std.testing.expectEqual(.close, (try relay.decode(relay.Notice, a, try fixture.bridge.poll(a))).kind);
    try s.userControl(a, .{ .kind = .quit });
    try std.testing.expectEqual(.quit, (try relay.decode(relay.Notice, a, try fixture.bridge.poll(a))).kind);
    try s.stage.start("\\![enter,passivemode]\\-", false, 200);
    try s.advance(200);
    try std.testing.expect(s.done);
}

test "dialogue mode rolls back repeated native minimizes even with a full gesture FIFO" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var slots: [1]relay.Job = undefined;
    const bridge = &fixture.bridge;
    bridge.jobs = .initBuffer(&slots);
    defer bridge.finish();
    const s = &fixture.session;
    try s.stage.start("\\![enter,passivemode]\\x", false, 0);
    try s.advance(0);
    try bridge.post(.{ .input = .{ .kind = .down } });
    try bridge.post(.{ .input = .{ .kind = .minimize } });
    try bridge.post(.{ .input = .{ .kind = .restore } });
    try bridge.post(.{ .input = .{ .kind = .minimize } });
    var rollbacks: u8 = 0;
    while (bridge.next()) |job| {
        var input = job.input;
        defer input.memory.deinit();
        try s.gesture(a, input.value);
        if (bridge.restore_minimized.swap(false, .acq_rel)) rollbacks += 1;
    }
    try std.testing.expectEqual(2, rollbacks);
    try std.testing.expect(!s.minimized and s.stage.player.waiting);
}

test "dialogue mode keeps legacy silent clocks from replacing the held page" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    var fixture: ExplorerTest = undefined;
    try fixture.init(pool.allocator(), tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    s.client.legacy = "2.3";
    s.client.call = struct {
        fn exchange(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            try std.testing.expect(std.mem.startsWith(u8, frame, "GET Sentence SHIORI/2.3\r\n"));
            try std.testing.expect(std.mem.find(u8, frame, "Event: OnMinuteChange\r\n") != null);
            try std.testing.expect(std.mem.find(u8, frame, "Reference3: 0\r\n") != null);
            return "SHIORI/2.3 200 OK\r\nSentence: unwanted\r\n\r\n";
        }
    }.exchange;
    try s.stage.start("\\![enter,inductionmode]held", false, 0);
    try s.advance(0);
    try s.timeEvent(pool.allocator(), 100, "OnMinuteChange");
    try std.testing.expect(!s.stage.player.busy);
    try std.testing.expectEqualStrings("held", (try s.stage.player.actors(pool.allocator()))[0].text);
}

test "dialogue mode cannot veto supervisor shutdown" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    var fixture: ExplorerTest = undefined;
    try fixture.init(pool.allocator(), tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    try s.stage.start("\\![enter,passivemode]\\t\\x", false, 0);
    try s.advance(0);
    try s.notice(pool.allocator(), .{ .kind = .quit });
    try std.testing.expect(s.done and s.close_by != null);
}

test "site menus carry a snapshot through the input queue and use the choice reply before fallback" {
    const Server = struct {
        calls: usize = 0,
        chosen: Bytes = "",
        reply: enum { none, direct, nested } = .none,

        fn exchange(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (std.mem.find(u8, frame, "ID: sakura.recommendsites\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: Junk\x01file:///x\x02First\x01https://a.example/\x01" ++ @as([1100]u8, @splat('a')) ++ "\x02Second\x01https://b.example/\x01banner.png\x01\\0Fallback\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: sakura.portalsites\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: Run\x01script:\\0Script\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnRecommendsiteChoice\r\n") != null) {
                self.chosen = try a.dupe(u8, frame);
                if (self.reply == .direct) return "SHIORI/3.0 200 OK\r\nValue: \\0Reply\r\n\r\n";
                if (self.reply == .nested) return "SHIORI/3.0 204 No Content\r\nValueNotify: \\![raise,OnNested]\r\n\r\n";
            }
            if (std.mem.find(u8, frame, "ID: OnNested\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \\0Nested\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var jobs: [1]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    defer fixture.bridge.finish();
    const session = &fixture.session;
    var server: Server = .{};
    session.client.context = &server;
    session.client.call = Server.exchange;
    // Non-coalescible input occupies the only FIFO slot throughout the test.
    try fixture.bridge.post(.{ .input = .{ .kind = .down } });
    for ([_]Bytes{ "Fallback", "Reply", "Script", "Nested" }, 0..) |expected, i| {
        server.chosen = "";
        server.reply = switch (i) {
            1 => .direct,
            3 => .nested,
            else => .none,
        };
        session.exchanges_left = 128;
        try session.gesture(a, .{ .at = (i + 1) * 1000, .input = .{ .kind = .up, .button = 1 }, .hit = .{ .part = .shell, .scope = 0 } });
        {
            var snapshot = fixture.bridge.take() orelse return error.MissingMenu;
            defer snapshot.memory.deinit();
            try std.testing.expect(!session.stage.player.busy and server.chosen.len == 0);
            const popup = menu.Popup{ .point = .{}, .options = .{
                .scope = 0,
                .popup_serial = snapshot.popup.?.serial,
                .io = std.testing.io,
                .ghost = snapshot.shell,
                .shell = snapshot.shell,
                .balloon = snapshot.balloon,
                .ghosts = snapshot.ghosts,
                .shells = snapshot.shells,
                .balloons = snapshot.balloons,
                .dress = snapshot.dress,
                .resources = snapshot.resources,
                .shell_scale = 100,
                .balloon_scale = 100,
                .topmost = false,
            } };
            var rows: menu.Rows = undefined;
            const root = popup.root(&rows);
            const kind: @FieldType(t.Control, "kind") = if (i == 2) .portal else .recommend;
            for (root.rows) |row| {
                if (row.action.kind != kind) continue;
                const choice = row.submenu.?.at(if (kind == .recommend) 1 else 0);
                try fixture.bridge.post(.{ .input = .{ .kind = .tick }, .control = choice.action });
                break;
            } else return error.MissingSite;
        }
        try std.testing.expect(fixture.bridge.takeSite() == null);
        {
            var input = fixture.bridge.next().?.input;
            defer input.memory.deinit();
            try session.gesture(a, input.value);
        }
        if (i != 2) {
            const accepted = fixture.bridge.takeSite() orelse return error.MissingSiteAcknowledgement;
            defer fixture.bridge.gpa.free(accepted);
            try std.testing.expectEqualStrings("https://b.example/", accepted);
        }
        try std.testing.expect(fixture.bridge.takeSite() == null);
        try session.advance(relay.time(std.testing.io));
        try std.testing.expectEqualStrings(expected, (try session.stage.player.actors(a))[0].text);
        const refs_text = if (i == 2)
            "Reference0: Run\r\nReference1: script:\\0Script\r\nReference2: \r\nReference3: portal\r\nReference4: 0\r\nReference5: 0\r\n"
        else
            "Reference0: Second\r\nReference1: https://b.example/\r\nReference2: banner.png\r\nReference3: recommend\r\nReference4: 0\r\nReference5: 1\r\n";
        try std.testing.expect(std.mem.find(u8, server.chosen, refs_text) != null);
    }
    var original = fixture.bridge.next().?.input;
    defer original.memory.deinit();
    try std.testing.expectEqual(.down, original.value.input.kind);
    session.stage.ghost_menu = false;
    const before = server.calls;
    try session.openMenu(a, .{}, 0);
    var default = fixture.bridge.take() orelse return error.MissingMenu;
    defer default.memory.deinit();
    try std.testing.expectEqual(before, server.calls);
    try std.testing.expectEqual(0, default.resources.len);
}

test "site menus discard stale, disabled and cancelled choices without a launch acknowledgement" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const bridge = &fixture.bridge;
    bridge.jobs = .initBuffer(&.{});
    defer bridge.finish();
    var choice = t.Control{ .kind = .portal, .value = "Link\x01https://a.example/\x01\x01\\0ShouldNotPlay" };
    for (0..5) |step| {
        session.stage.ghost_menu = true;
        try session.stage.publish(&session.properties, .{}, 0, &.{.{ .id = "sakura.portalsites", .value = choice.value }});
        var snapshot = bridge.take().?;
        defer snapshot.memory.deinit();
        try bridge.post(.{ .input = .{ .kind = .tick }, .control = choice });
        try std.testing.expect(bridge.next() == null);
        choice.site_serial = snapshot.popup.?.serial;
        const click = relay.Gesture{ .input = .{ .kind = .tick }, .control = choice };
        if (step == 0) continue;
        try bridge.post(click);
        if (step == 1) {
            session.stage.ghost_menu = false;
            try drainGestures(a, session);
            try std.testing.expect(!session.stage.player.busy and bridge.takeSite() == null);
            continue;
        }
        if (step == 3) {
            session.setDialogueMode(.passive, 0);
            try drainGestures(a, session);
            try std.testing.expect(!session.stage.player.busy and bridge.takeSite() == null);
            session.setDialogueMode(.normal, 0);
            continue;
        }
        if (step == 4) {
            try drainGestures(a, session);
            try std.testing.expect(session.stage.player.busy);
        }
        var settings = bridge.config.settings;
        settings.ghost_menu = false;
        bridge.queueSettings(.{ .settings = settings });
        settings.ghost_menu = true;
        bridge.queueSettings(.{ .settings = settings });
        try std.testing.expect(bridge.next().? == .settings);
        try bridge.post(click);
        try std.testing.expect(bridge.next() == null and bridge.takeSite() == null);
    }
}

test "site menus keep untrusted resources out of local scripts and execute a selected raise on the partner side" {
    const Server = struct {
        choice: Bytes = "",
        fn exchange(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, frame, "ID: sakura.portalsites\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nSecurityLevel: external\r\nValue: Run\x01script:\\![raise,OnRun]\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: ghostconfigurationbutton.caption\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \\0Not a script\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnRecommendsiteChoice\r\n") != null) self.choice = try a.dupe(u8, frame);
            if (std.mem.find(u8, frame, "ID: OnRun\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \\0Raised\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var server: Server = .{};
    const session = &fixture.session;
    session.client.context = &server;
    session.client.call = Server.exchange;
    try session.openMenu(a, .{}, 0);
    var snapshot = fixture.bridge.take() orelse return error.MissingMenu;
    defer snapshot.memory.deinit();
    for (snapshot.resources) |r| try std.testing.expect(!is(r.id, "sakura.portalsites"));
    try std.testing.expect(!session.stage.player.busy);
    const record = "Run\x01script:\\![raise,OnRun]";
    try session.stage.publish(&session.properties, .{}, 1, &.{.{ .id = "kero.recommendsites", .value = record }});
    var partner = fixture.bridge.take().?;
    defer partner.memory.deinit();
    const choice = t.Control{ .kind = .recommend, .scope = 1, .value = record, .site_serial = partner.popup.?.serial };
    try std.testing.expectError(error.NativeMenuOnly, session.control(a, choice));
    fixture.bridge.jobs = .initBuffer(&.{});
    defer fixture.bridge.finish();
    try fixture.bridge.post(.{ .input = .{ .kind = .tick }, .control = choice });
    try drainGestures(a, session);
    // The reply to the nested raise can start in the next clock tick.
    try session.advance(session.stage.player.due);
    try session.advance(session.stage.player.due);
    try std.testing.expect(std.mem.find(u8, server.choice, "Reference3: recommend\r\nReference4: 1\r\nReference5: 0\r\n") != null);
    try std.testing.expectEqualStrings("Raised", (try session.stage.player.actors(a))[0].text);
}

test "site menus fetch char2 resources and apply bind ownership to rows and changes" {
    const Server = struct {
        legacy: bool = false,
        fn exchange(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, frame, "ID: char2.popupmenu.type\r\n") != null or
                (self.legacy and std.mem.find(u8, frame, "ID: char2.popupmenu.applybindtoself\r\n") != null))
                return "SHIORI/3.0 200 OK\r\nValue: 0\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: char2.recommendsites\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: Two\x01script:\\0Hi\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: char2.recommendbuttoncaption\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: Custom\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var server: Server = .{};
    s.client.context = &server;
    s.client.call = Server.exchange;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "descript.txt", .data = "charset,UTF-8\nsakura.bindgroup4.name,Hat,Red\nchar2.bindgroup8.name,Cap,Blue\n" });
    try s.stage.changeShell(a, s.stage.info.shell, 0);
    for ([_]u32{ 2, 0 }, [_]u32{ 8, 4 }) |scope, id| {
        server.legacy = scope == 0;
        // Even after earlier input used most of this tick's callback budget,
        // char2's visibility, site names and wardrobe ownership must agree.
        s.exchanges_left = 16;
        try s.openMenu(a, .{}, 2);
        var snapshot = fixture.bridge.take() orelse return error.MissingMenu;
        defer snapshot.memory.deinit();
        const popup = menu.Popup{ .point = .{}, .options = .{
            .scope = 2,
            .io = std.testing.io,
            .ghost = snapshot.shell,
            .shell = snapshot.shell,
            .shell_revision = snapshot.scene.shell_descriptor_revision orelse snapshot.scene.shell_revision,
            .balloon = snapshot.balloon,
            .ghosts = snapshot.ghosts,
            .shells = snapshot.shells,
            .balloons = snapshot.balloons,
            .dress = snapshot.dress,
            .resources = snapshot.resources,
            .shell_scale = 100,
            .balloon_scale = 100,
            .topmost = false,
        } };
        var rows: menu.Rows = undefined;
        const root = popup.root(&rows);
        for (root.rows) |row| {
            if (row.action.kind == .recommend) {
                try std.testing.expectEqualStrings("Custom", row.label);
                try std.testing.expectEqual(2, row.submenu.?.at(0).action.scope);
                break;
            }
        } else return error.MissingRecommendation;
        for (root.rows) |row| {
            if (row.action.kind != .dress) continue;
            const cmd = row.submenu.?.at(0).action;
            try std.testing.expectEqual(scope, cmd.scope);
            try std.testing.expectEqual(id, cmd.number);
            try s.userControl(a, cmd);
            var messages = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
            while (messages.next()) |line| {
                const notice = try relay.decode(relay.Notice, a, line);
                if (notice.kind != .personal) continue;
                try std.testing.expectEqual(scope, notice.personal.?.dress.scope);
                break;
            } else return error.MissingDressChange;
            break;
        } else return error.MissingDress;
    }
}

test "vanish never forwards a private farewell as a peer script" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    s.stage.info.installed = &.{.{ .name = "Test", .path = fixture.ghost.root }};
    var probe: CallProbe = .{};
    probe.attach(s);
    try s.userControl(a, .{ .kind = .vanish_ghost });
    const query = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    probe.answer = "SHIORI/3.0 200 OK\r\nValue: --password=private\\e\r\n\r\n";
    try s.notice(a, .{ .kind = .vanish_accepted, .vanish_id = query.vanish_id });
    try s.advance(s.stage.player.due);
    try std.testing.expect(s.done);
    try s.vanish.report(&fixture.bridge, a);
    const ready = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.vanish_ready, ready.kind);
    try std.testing.expectEqualStrings("", ready.reason);
}

test "dialogue mode emergency exit overrides a pending Ghost switch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var probe: CallProbe = .{ .answer = "SHIORI/3.0 200 OK\r\nValue: \\![enter,passivemode]held\\x\r\n\r\n" };
    probe.attach(s);
    try s.notice(a, .{ .kind = .switch_ghost, .destination = .{ .path = "/next", .name = "Next", .sakura = "B" } });
    try s.advance(s.stage.player.due);
    try std.testing.expect(s.switching and s.stage.player.waiting);
    try s.userControl(a, .{ .kind = .force_quit, .scope = 3, .menu_scope = 1 });
    const request = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.force_quit, request.kind);
    try std.testing.expectEqual(1, request.menu_scope.?);
    probe.answer = "SHIORI/3.0 204 No Content\r\n\r\n";
    try s.notice(a, .{ .kind = .quit, .scope = request.scope, .menu_scope = request.menu_scope });
    try std.testing.expect(s.done and !s.switching);
}

test "vanish is local and cancellable; a balloon double click reports the raw Unicode position before shutdown" {
    const Peer = struct {
        const selected = "\\_q\\0あ\\\\b\\xrest";
        const turns = [_]Bytes{ "OnVanishSelecting", "OnVanishCancel", "OnVanishSelecting", "OnVanishSelected", "OnVanishButtonHold", "OnVanishSelecting", "OnVanishSelected" };
        index: usize = 0,

        fn call(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const peer: *@This() = @ptrCast(@alignCast(ctx));
            const frame = try @import("protocol.zig").parse(a, raw);
            const id = frame.get("ID") orelse return error.MissingEvent;
            const empty = "SHIORI/3.0 204 No Content\r\n\r\n";
            if (is(id, "OnTranslate")) return empty;
            if (peer.index >= turns.len) return error.UnexpectedEvent;
            try std.testing.expectEqualStrings(turns[peer.index], id);
            peer.index += 1;
            if (is(id, "OnVanishSelected")) return "SHIORI/3.0 200 OK\r\nValue: " ++ selected ++ "\r\n\r\n";
            if (is(id, "OnVanishButtonHold")) {
                try std.testing.expectEqualStrings(selected, frame.get("Reference0").?);
                try std.testing.expectEqualStrings("3", frame.get("Reference1").?);
                try std.testing.expectEqualStrings("11", frame.get("Reference2").?);
            }
            return empty;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var peer: Peer = .{};
    s.client = .{ .charset = "UTF-8", .context = &peer, .call = Peer.call };
    s.stage.info.installed = &.{.{ .name = "Test", .path = fixture.ghost.root }};
    const script = "\\![vanishbymyself,Next,--option=query]";
    try s.stage.start(script, true, 0);
    try s.advance(0);
    fixture.bridge.config.headless = true;
    try s.stage.start(script, false, 0);
    try s.advance(0);
    try std.testing.expectEqual(0, peer.index);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));

    fixture.bridge.config.headless = false;
    try s.stage.start(script, false, 0);
    try s.advance(0);
    const query = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.vanish_query, query.kind);
    try std.testing.expectEqualStrings("Next", query.target);
    try s.notice(a, .{ .kind = .vanish_declined, .vanish_id = query.vanish_id });
    try std.testing.expect(!s.done);
    try std.testing.expectEqual(2, peer.index);

    for (0..2) |attempt| {
        try s.userControl(a, .{ .kind = .vanish_ghost });
        const menu_query = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
        try s.notice(a, .{ .kind = .vanish_accepted, .vanish_id = query.vanish_id });
        try std.testing.expect(!s.done and !s.stage.player.busy);
        try s.notice(a, .{ .kind = .vanish_accepted, .vanish_id = menu_query.vanish_id });
        try s.advance(s.stage.player.due);
        try std.testing.expect(s.stage.player.waiting and !s.done);
        if (attempt == 0) {
            const hit: t.Hit = .{ .part = .balloon, .scope = 3 };
            const gen = s.stage.generation;
            const first_release = relay.time(s.io);
            try s.gesture(a, .{ .input = .{ .kind = .up, .double_click_ms = 800 }, .hit = hit, .generation = gen });
            try std.testing.expect(s.vanish.turn_due.? >= first_release + 800);
            try s.gesture(a, .{ .input = .{ .kind = .double_click }, .hit = hit, .generation = gen });
            try std.testing.expect(!s.done);
            const abort = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
            try std.testing.expectEqual(.vanish_abort, abort.kind);
            try std.testing.expectEqual(menu_query.vanish_id, abort.vanish_id);
            try std.testing.expectEqual(5, peer.index);
        } else {
            s.turnPage(0);
            try s.advance(0);
            try std.testing.expect(s.done);
            try s.vanish.report(&fixture.bridge, a);
            const ready = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
            try std.testing.expectEqual(.vanish_ready, ready.kind);
            try std.testing.expectEqual(menu_query.vanish_id, ready.vanish_id);
            try std.testing.expectEqualStrings(Peer.selected, ready.reason);
        }
    }
    try std.testing.expectEqual(Peer.turns.len, peer.index);
}

test "vanish readiness requires successful OnDestroy, SHIORI-EXE unload acknowledgement and clean exit" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const Peer = struct {
        fn failedDestroy(_: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            if (std.mem.find(u8, raw, "ID: OnDestroy\r\n") == null) return error.UnexpectedEvent;
            return "SHIORI/3.0 500 Internal Server Error\r\n\r\n";
        }
    };
    for ([_]struct { ack: Bytes, exit: Bytes, failure: ?anyerror }{
        .{ .ack = "1", .exit = "0", .failure = error.DestroyFailed },
        .{ .ack = "0", .exit = "0", .failure = error.UnloadFailed },
        .{ .ack = "1", .exit = "7", .failure = error.ChildExitFailed },
        .{ .ack = "1", .exit = "0", .failure = null },
    }) |case| {
        var fixture: ExplorerTest = undefined;
        try fixture.init(a, tmp.dir);
        defer fixture.deinit();
        const s = &fixture.session;
        const peer =
            \\IFS= read -r load && IFS= read -r path && IFS= read -r blank || exit 1
            \\printf 'load:5\r\n1\r\n\r\n'
            \\IFS= read -r unload && IFS= read -r blank || exit 1
            \\printf 'unload:5\r\n%s\r\n\r\n' "$1"
            \\exit "$2"
        ;
        var channel = Channel{ .io = io, .pool = .init(std.testing.allocator), .loaded = true, .backend = .{ .direct = try @import("shiori_transport").Client.spawn(io, std.testing.allocator, .shiori_exe, &.{ "/bin/sh", "-c", peer, "fixture", case.ack, case.exit }, fixture.ghost.root) } };
        defer channel.deinit();
        s.channel = &channel;
        s.vanish.phase = .finished;
        s.done = true;
        if (case.failure) |err| {
            if (err == error.DestroyFailed) s.client.call = Peer.failedDestroy;
        }
        const result = s.teardown(a);
        try std.testing.expect(channel.backend == null and !channel.loaded);
        if (case.failure) |err| {
            try std.testing.expectError(err, result);
            try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
        } else {
            try result;
            const ready = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
            try std.testing.expectEqual(.vanish_ready, ready.kind);
        }
    }
}

test "vanish legacy selecting waits for its script and a failed selected callback cannot finish a ticket" {
    const Peer = struct {
        n: usize = 0,
        fn call(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const frame = try @import("protocol.zig").parse(a, raw);
            try std.testing.expectEqualStrings("GET Sentence", frame.method.?);
            const id = frame.get("Event").?;
            self.n += 1;
            if (is(id, "OnVanishSelecting")) return "SHIORI/2.5 200 OK\r\nSentence: wait\\xconfirm\r\n\r\n";
            if (is(id, "OnVanishSelected")) return "SHIORI/2.5 500 Internal Server Error\r\n\r\n";
            return error.UnexpectedEvent;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var peer: Peer = .{};
    s.client = .{ .charset = "UTF-8", .legacy = "2.5", .context = &peer, .call = Peer.call };
    s.stage.info.legacy = true;
    try s.userControl(a, .{ .kind = .vanish_ghost });
    try std.testing.expectEqual(0, peer.n);
    s.stage.info.installed = &.{.{ .name = "Test", .path = fixture.ghost.root }};
    try s.userControl(a, .{ .kind = .vanish_ghost });
    try s.advance(s.stage.player.due);
    try std.testing.expect(s.stage.player.waiting);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    s.turnPage(0);
    try s.advance(0);
    const query = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectError(error.VanishEventFailed, s.notice(a, .{ .kind = .vanish_accepted, .vanish_id = query.vanish_id }));
    try s.vanish.report(&fixture.bridge, a);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try std.testing.expect(!s.done);
}

test "native drop through the input queue partitions packages and directories and falls back per file on the receiving scope" {
    const Wire = struct {
        const Expected = struct { id: Bytes, value: Bytes, reply: bool = false };
        expected: []const Expected,
        fn call(context: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(context));
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID") orelse return error.MissingEvent;
            if (is(id, "OnTranslate")) return "SHIORI/3.0 204 No Content\r\n\r\n";
            if (self.expected.len == 0) return error.UnexpectedDrop;
            const next = self.expected[0];
            try std.testing.expectEqualStrings(next.id, id);
            try std.testing.expectEqualStrings(next.value, msg.get("Reference0").?);
            try std.testing.expectEqualStrings("42", msg.get("Reference1").?);
            self.expected = self.expected[1..];
            return if (next.reply) "SHIORI/3.0 200 OK\r\nValue: handled\r\n\r\n" else "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var jobs: [4]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    try tmp.dir.createDir(io, "目录.nar", .default_dir);
    const directory = try tmp.dir.realPathFileAlloc(io, "目录.nar", a);
    var files: [4]Bytes = undefined;
    for ([_]Bytes{ "桜.txt", "one.NaR", "two.ZIP", "カ ナ.png" }, &files) |name, *file| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "" });
        file.* = try tmp.dir.realPathFileAlloc(io, name, a);
    }
    const combined = try std.mem.join(a, "\x01", &.{ files[0], files[3] });
    var wire: Wire = .{ .expected = &.{
        .{ .id = "OnFileDropping", .value = files[1] },
        .{ .id = "OnDirectoryDrop", .value = directory },
        .{ .id = "OnFileDropEx", .value = combined },
        .{ .id = "OnFileDrop2", .value = combined },
        .{ .id = "OnFileDrop", .value = files[0] },
        .{ .id = "OnFileDropped", .value = files[0] },
        .{ .id = "OnFileDrop", .value = files[3], .reply = true },
        .{ .id = "OnFileDropEx", .value = combined },
        .{ .id = "OnFileDrop2", .value = combined, .reply = true },
        .{ .id = "OnFileDropEx", .value = combined, .reply = true },
    } };
    fixture.session.client = .{ .charset = "UTF-8", .context = &wire, .call = Wire.call };
    const window: t.WindowId = .{ .scope = 42, .part = .balloon };
    try fixture.bridge.post(.{ .input = .{ .kind = .drop, .window = window, .text = files[1], .drop_enter = true } });
    try drainGestures(a, &fixture.session);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    const mixed = try std.mem.join(a, "\x01", &.{ files[0], files[1], directory, files[2], files[3] });
    for ([_]Bytes{ mixed, combined, combined }) |paths|
        try fixture.bridge.post(.{ .input = .{ .kind = .drop, .window = window, .text = paths } });
    @memset(mixed, 0);
    try drainGestures(a, &fixture.session);
    try std.testing.expectEqual(0, wire.expected.len);
    const install = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.install, install.kind);
    try std.testing.expectEqual(2, install.others.len);
    try std.testing.expectEqualStrings(files[1], install.others[0]);
    try std.testing.expectEqualStrings(files[2], install.others[1]);

    // The explicit archive chooser has no SHIORI event fan-out. The
    // per-gesture fallback budget must not truncate a large selection.
    const selected: [64]Bytes = @splat(files[1]);
    try fixture.bridge.post(.{ .input = .{ .kind = .drop, .window = window, .drop_kind = .archives, .text = try std.mem.join(a, "\x01", &selected) } });
    try drainGestures(a, &fixture.session);
    const batch = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.install, batch.kind);
    try std.testing.expectEqual(selected.len, batch.others.len);
    for (batch.others) |path| try std.testing.expectEqualStrings(files[1], path);
}

test "native drop retains ordered directory URL and per-file replies beyond input lifetime until interrupted" {
    const Wire = struct {
        files: [2]Bytes,
        turns: usize = 0,
        fn call(context: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(context));
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID") orelse return error.MissingEvent;
            const empty = "SHIORI/3.0 204 No Content\r\n\r\n";
            if (is(id, "OnTranslate") or is(id, "OnNetworkStatusChange") or is(id, "OnSecondChange") or is(id, "OnHourTimeSignal") or is(id, "OnMinuteChange")) return empty;
            try std.testing.expectEqualStrings("7", msg.get("Reference1").?);
            try std.testing.expectEqualStrings("external", msg.get("SecurityLevel").?);
            if (is(id, "OnFileDropEx") or is(id, "OnFileDrop2")) {
                try std.testing.expectEqual(2, self.turns);
                return empty;
            }
            const turn = self.turns;
            self.turns += 1;
            switch (turn) {
                0, 4 => try std.testing.expectEqualStrings("OnDirectoryDrop", id),
                1 => {
                    try std.testing.expectEqualStrings("OnURLQuery", id);
                    try std.testing.expectEqualStrings("https://example.org/a", msg.get("Reference0").?);
                },
                2, 3 => {
                    try std.testing.expectEqualStrings("OnFileDrop", id);
                    try std.testing.expectEqualStrings(self.files[turn - 2], msg.get("Reference0").?);
                },
                else => return error.UnexpectedDrop,
            }
            return a.print("SHIORI/3.0 200 OK\r\nValue: reply{d}\r\n\r\n", .{turn});
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var jobs: [2]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    try tmp.dir.writeFile(io, .{ .sub_path = "extra", .data = "" });
    var wire: Wire = .{ .files = .{ try tmp.dir.realPathFileAlloc(io, "descript.txt", a), try tmp.dir.realPathFileAlloc(io, "extra", a) } };
    const session = &fixture.session;
    session.client = .{ .charset = "UTF-8", .context = &wire, .call = Wire.call };
    const paths = try std.mem.join(a, "\x01", &.{ fixture.ghost.root, "https://example.org/a", wire.files[0], wire.files[1] });
    const input: t.Input = .{ .window = .{ .scope = 7 }, .kind = .drop, .text = paths };
    {
        var request = Arena.init(std.testing.allocator);
        defer request.deinit();
        try fixture.bridge.post(.{ .input = input });
        try drainGestures(request.allocator(), session);
    }
    const now = session.stage.player.due;
    for ([_]Bytes{ "reply0", "reply1", "reply2", "reply3" }, 0..) |expected, index| {
        if (index != 0) try session.scheduled(a, now + index * 1000);
        try std.testing.expectEqual(index + 1, wire.turns);
        try session.advance(@max(session.stage.player.due, now + index * 1000));
        try std.testing.expectEqualStrings(expected, (try session.stage.player.actors(a))[0].text);
        try std.testing.expect(session.stage.player.external and session.stage.player.confidential);
    }
    try session.gesture(a, .{ .input = input });
    try session.advance(session.stage.player.due);
    try session.interrupt(a);
    try session.scheduled(a, now + 5000);
    try std.testing.expectEqual(5, wire.turns);
}

test "native drop plays a mixed gesture through its final file before unrelated installation feedback" {
    const Wire = struct {
        count: usize = 0,

        fn call(context: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(context));
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID").?;
            const empty = "SHIORI/3.0 204 No Content\r\n\r\n";
            if (is(id, "OnTranslate") or is(id, "OnNetworkStatusChange") or is(id, "OnSecondChange") or is(id, "OnHourTimeSignal") or is(id, "OnMinuteChange")) return empty;
            const order = [_]Bytes{ "OnDirectoryDrop", "OnInstallBegin", "OnInstallFailure", "OnFileDropEx", "OnInstallBegin" };
            if (self.count >= order.len) return error.UnexpectedEvent;
            try std.testing.expectEqualStrings(order[self.count], id);
            self.count += 1;
            if (is(id, "OnInstallFailure")) {
                try std.testing.expectEqualStrings("extraction", msg.get("Reference0").?);
                return empty;
            }
            return a.print("SHIORI/3.0 200 OK\r\nValue: {s}\r\n\r\n", .{id});
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var wire: Wire = .{};
    const session = &fixture.session;
    session.client = .{ .charset = "UTF-8", .context = &wire, .call = Wire.call };
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.zip", .data = "not a zip" });
    const package = try tmp.dir.realPathFileAlloc(io, "bad.zip", a);
    const paths = try std.mem.join(a, "\x01", &.{ fixture.ghost.root, try tmp.dir.realPathFileAlloc(io, "descript.txt", a), package });
    try session.gesture(a, .{ .input = .{ .kind = .drop, .text = paths } });
    const notice = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqualStrings(package, notice.others[0]);
    const now = session.stage.player.due;
    {
        var request = Arena.init(std.testing.allocator);
        defer request.deinit();
        const arena = request.allocator();
        _ = try session.handle(arena, .{ .signal = &.{ .kind = .install_begin } });
        try std.testing.expectEqual(2, wire.count);
        _ = try session.handle(arena, .{ .signal = &.{ .kind = .install_error, .reason = try arena.dupe(u8, "extraction"), .target = "ZipBadFile" } });
        try std.testing.expectEqual(3, wire.count);
    }
    try session.advance(now);
    try std.testing.expectEqualStrings("OnDirectoryDrop", (try session.stage.player.actors(a))[0].text);
    try session.scheduled(a, now + 1000);
    try session.advance(now + 1000);
    try std.testing.expectEqualStrings("OnFileDropEx", (try session.stage.player.actors(a))[0].text);
    try std.testing.expectEqual(4, wire.count);
    try session.scheduled(a, now + 2000);
    try session.advance(now + 2000);
    try std.testing.expectEqualStrings("OnInstallBegin", (try session.stage.player.actors(a))[0].text);
    try session.scheduled(a, now + 2001);
    try session.advance(now + 2001);
    try std.testing.expectEqualStrings("OnInstallBegin", (try session.stage.player.actors(a))[0].text);
    try session.scheduled(a, now + 3000);
    try session.advance(now + 3000);
    try std.testing.expect(std.mem.endsWith(u8, (try session.stage.player.actors(a))[0].text, "ZipBadFile"));
    // Another package can arrive after the last queued reply was taken.
    // Its event is synchronous, but it must not erase that visible result.
    _ = try session.handle(a, .{ .signal = &.{ .kind = .install_begin } });
    try std.testing.expectEqual(5, wire.count);
    try session.advance(now + 3001);
    try std.testing.expect(std.mem.endsWith(u8, (try session.stage.player.actors(a))[0].text, "ZipBadFile"));
    try session.scheduled(a, now + 4000);
    try session.advance(now + 4000);
    try std.testing.expectEqualStrings("OnInstallBegin", (try session.stage.player.actors(a))[0].text);
}

test "native drop survives synchronous active shell refresh, reroute and completion and plays only their replies later" {
    const Wire = struct {
        count: usize = 0,
        fn call(context: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(context));
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID").?;
            const empty = "SHIORI/3.0 204 No Content\r\n\r\n";
            if (is(msg.method.?, "NOTIFY") or is(id, "OnTranslate") or is(id, "OnNetworkStatusChange") or is(id, "OnSecondChange") or is(id, "OnHourTimeSignal") or is(id, "OnMinuteChange")) return empty;
            const order = [_]Bytes{ "OnDirectoryDrop", "OnInstallBegin", "OnShellChanged", "OnInstallReroute", "OnInstallCompleteEx", "OnFileDropEx" };
            if (self.count >= order.len) return error.UnexpectedEvent;
            try std.testing.expectEqualStrings(order[self.count], id);
            self.count += 1;
            if (is(id, "OnInstallBegin")) return empty;
            return a.print("SHIORI/3.0 200 OK\r\nSecurityLevel: external\r\nValue: {s}\r\n\r\n", .{id});
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var wire: Wire = .{};
    const session = &fixture.session;
    session.client = .{ .charset = "UTF-8", .context = &wire, .call = Wire.call };
    const paths = try std.mem.join(a, "\x01", &.{ fixture.ghost.root, try tmp.dir.realPathFileAlloc(io, "descript.txt", a) });
    try session.gesture(a, .{ .input = .{ .kind = .drop, .text = paths } });
    const now = session.stage.player.due;
    {
        var request = Arena.init(std.testing.allocator);
        defer request.deinit();
        const arena = request.allocator();
        const result: nar.Result = .{ .items = &.{.{ .kind = .shell, .name = "Day", .path = try arena.dupe(u8, fixture.ghost.root), .replaced = true }} };
        _ = try session.handle(arena, .{ .signal = &.{ .kind = .install_begin } });
        try std.testing.expectEqual(2, wire.count);
        _ = try session.handle(arena, .{ .signal = &.{ .kind = .refresh, .result = result } });
        try std.testing.expectEqual(3, wire.count);
        _ = try session.handle(arena, .{ .signal = &.{ .kind = .install_reroute, .item = .{ .kind = .shell, .name = "Day", .accept = "Test", .source = "" } } });
        try std.testing.expectEqual(4, wire.count);
        _ = try session.handle(arena, .{ .signal = &.{ .kind = .install_success, .result = result } });
        try std.testing.expectEqual(5, wire.count);
    }
    try session.stage.refresh(null, .{ .items = &.{} });
    for ([_]Bytes{ "OnDirectoryDrop", "OnFileDropEx", "OnShellChanged", "OnInstallReroute", "OnInstallCompleteEx" }, 0..) |reply, i| {
        if (i != 0) try session.scheduled(a, now + 1000 * i);
        try session.advance(now + 1000 * i);
        try std.testing.expectEqualStrings(reply, (try session.stage.player.actors(a))[0].text);
        try std.testing.expect(session.stage.player.external);
    }
    try session.scheduled(a, now + 5000);
    try session.advance(now + 5000);
    try std.testing.expectEqualStrings("OnInstallCompleteEx", (try session.stage.player.actors(a))[0].text);
    try std.testing.expectEqual(6, wire.count);
}

test "native drop does not attach a new text gesture to an abandoned same-scope file hover" {
    const Wire = struct {
        fn call(_: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID").?;
            if (is(id, "OnFileDropping")) return "SHIORI/3.0 200 OK\r\nValue: hover\\xmore\r\n\r\n";
            if (is(id, "OnTextDrop")) return "SHIORI/3.0 200 OK\r\nValue: replacement\r\n\r\n";
            if (is(id, "OnTranslate") or is(id, "OnNetworkStatusChange") or is(id, "OnSecondChange") or is(id, "OnHourTimeSignal") or is(id, "OnMinuteChange")) return "SHIORI/3.0 204 No Content\r\n\r\n";
            return error.UnexpectedDrop;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    session.client = .{ .charset = "UTF-8", .context = &fixture, .call = Wire.call };
    const file_drag = drops.newGesture();
    const text_drag = drops.newGesture();
    const paths = try std.mem.join(a, "\x01", &.{ fixture.ghost.root, "https://example.org/abandoned" });
    try session.gesture(a, .{ .input = .{ .kind = .drop, .drop_id = file_drag, .drop_enter = true, .text = paths } });
    try session.advance(session.stage.player.due);
    try std.testing.expect(session.stage.player.waiting);
    for ([_]bool{ true, false }) |entering| {
        try session.gesture(a, .{ .input = .{ .kind = .drop, .drop_id = text_drag, .drop_enter = entering, .drop_kind = .text, .text = "text" } });
    }
    const now = session.stage.player.due;
    try session.advance(now);
    try std.testing.expectEqualStrings("replacement", (try session.stage.player.actors(a))[0].text);
    try session.interrupt(a);
    try session.scheduled(a, now + 2000);
    try std.testing.expect(!session.stage.player.busy);
}

test "native drop queued commit waits for every entry event and its reply" {
    const Wire = struct {
        count: usize = 0,
        fn call(context: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(context));
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID").?;
            const empty = "SHIORI/3.0 204 No Content\r\n\r\n";
            if (is(id, "OnTranslate") or is(id, "OnNetworkStatusChange") or is(id, "OnSecondChange") or is(id, "OnHourTimeSignal") or is(id, "OnMinuteChange")) return empty;
            const expected = [_]Bytes{ "OnFileDropping", "OnURLDragDropping", "OnURLQuery", "OnFileDropEx" };
            if (self.count >= expected.len) return error.UnexpectedEvent;
            try std.testing.expectEqualStrings(expected[self.count], id);
            try std.testing.expectEqualStrings("12", msg.get("Reference1").?);
            if (self.count == 1 or self.count == 2) try std.testing.expectEqualStrings("https://example.org/a.nar", msg.get("Reference0").?);
            self.count += 1;
            if (is(id, "OnURLQuery")) return empty;
            return a.print("SHIORI/3.0 200 OK\r\nValue: {s}\r\n\r\n", .{id});
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var wire: Wire = .{};
    const session = &fixture.session;
    session.client = .{ .charset = "UTF-8", .context = &wire, .call = Wire.call };
    var jobs: [2]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    {
        var request = Arena.init(std.testing.allocator);
        defer request.deinit();
        const arena = request.allocator();
        const paths = try std.mem.join(arena, "\x01", &.{ try tmp.dir.realPathFileAlloc(std.testing.io, "descript.txt", arena), "https://example.org/a.nar" });
        const gesture_id = drops.newGesture();
        for ([_]bool{ true, false }) |entering| {
            try fixture.bridge.post(.{ .input = .{ .kind = .drop, .text = paths, .drop_id = gesture_id, .drop_enter = entering, .window = .{ .scope = 12 } } });
        }
        try drainGestures(arena, session);
    }
    const now = session.stage.player.due;
    try session.advance(now);
    try std.testing.expectEqual(1, wire.count);
    try std.testing.expectEqualStrings("OnFileDropping", (try session.stage.player.actors(a))[0].text);
    try session.scheduled(a, now + 1000);
    try session.advance(now + 1000);
    try std.testing.expectEqual(2, wire.count);
    try std.testing.expectEqualStrings("OnURLDragDropping", (try session.stage.player.actors(a))[0].text);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try session.scheduled(a, now + 2000);
    try session.advance(now + 2000);
    try std.testing.expectEqual(4, wire.count);
    const notice = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.request_install, notice.kind);
    try std.testing.expectEqual(12, notice.scope);
    try std.testing.expectEqualDeep(@as([]const Bytes, &.{ "url", "https://example.org/a.nar", "nar" }), notice.others);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try std.testing.expectEqualStrings("OnFileDropEx", (try session.stage.player.actors(a))[0].text);
}

test "native drop keeps mixed Shell files and archives when CP932 cannot represent adjacent entries" {
    const Wire = struct {
        file: Bytes,
        index: usize = 0,
        fn call(context: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(context));
            const msg = try @import("protocol.zig").parse(a, raw);
            const id = msg.get("ID") orelse return error.MissingEvent;
            switch (self.index) {
                0 => {
                    try std.testing.expectEqualStrings("OnOtherObjectDropped", id);
                    try std.testing.expectEqualStrings("PC", msg.get("Reference1").?);
                    try std.testing.expectEqualStrings("::{a}", msg.get("Reference2").?);
                },
                1 => {
                    try std.testing.expectEqualStrings("OnFileDropEx", id);
                    try std.testing.expectEqualStrings(self.file, msg.get("Reference0").?);
                },
                2 => try std.testing.expectEqualStrings("OnFileDrop2", id),
                3 => try std.testing.expectEqualStrings("OnFileDrop", id),
                4 => try std.testing.expectEqualStrings("OnFileDropped", id),
                else => return error.UnexpectedDrop,
            }
            self.index += 1;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var jobs: [2]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    try tmp.dir.createDir(io, "\u{10000}", .default_dir);
    const dir = try tmp.dir.realPathFileAlloc(io, "\u{10000}", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "\u{10000}.nar", .data = "" });
    const package = try tmp.dir.realPathFileAlloc(io, "\u{10000}.nar", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "\u{10000}.txt", .data = "" });
    const skipped = try tmp.dir.realPathFileAlloc(io, "\u{10000}.txt", a);
    var wire: Wire = .{ .file = try tmp.dir.realPathFileAlloc(io, "descript.txt", a) };
    fixture.session.client = .{ .charset = "CP932", .context = &wire, .call = Wire.call };
    const paths = try std.mem.join(a, "\x01", &.{ dir, package, skipped, wire.file });
    try fixture.bridge.post(.{ .input = .{ .kind = .drop, .drop_kind = .objects, .text = "PC\x01\u{10000}", .key = "::{a}\x01::{b}", .drop_paths = paths } });
    @memset(paths, 0);
    try drainGestures(a, &fixture.session);
    const notice = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.install, notice.kind);
    try std.testing.expectEqual(1, notice.others.len);
    try std.testing.expectEqualStrings(package, notice.others[0]);
    try std.testing.expectEqual(5, wire.index);
}

test "script install requests keep scope and depth, never run externally or masquerade as a chosen file" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const script = "\\p[3]\\![execute,install,url,https://example.org/demo.nar,nar]\\e";
    try s.stage.start(script, true, 0);
    try std.testing.expectEqual(.finished, (try s.stage.player.step(0)).?);
    try s.stage.start(script, false, 0);
    const cmd = (try s.stage.player.step(0)).?.control;
    s.cause = 4;
    _ = try s.control(a, cmd);
    const msg = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.request_install, msg.kind);
    try std.testing.expectEqual(3, msg.scope);
    try std.testing.expectEqual(4, msg.depth);
    try std.testing.expectEqualDeep(@as([]const Bytes, &.{ "url", "https://example.org/demo.nar", "nar" }), msg.others);
}

test "script install last names survive result memory and failed attempts without turning package names into commands" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var ghost_name = "Moon".*;
    var object_name = "Cloud\\e".*;
    try s.installation(a, .{ .kind = .install_success, .result = .{ .items = &.{
        .{ .kind = .ghost, .name = &ghost_name, .path = "/g", .replaced = false },
        .{ .kind = .balloon, .name = &object_name, .path = "/b", .replaced = false },
    } } });
    @memset(&ghost_name, 'x');
    @memset(&object_name, 'x');
    try s.installation(a, .{ .kind = .install_error, .reason = "artificial", .target = "Canceled" });
    try s.play(a, .{ .id = "OnTest", .notranslate = true }, "%lastghostname:%lastobjectname!", .replace, 0);
    _ = try s.stage.player.step(std.math.maxInt(u64));
    try std.testing.expectEqualStrings("Moon:Cloud\\e!", (try s.stage.player.actors(a))[0].text);
}

test "script install ignores malformed optional URL replies, budgets received bytes and propagates transport failures" {
    const Wire = struct {
        response: anyerror!Bytes,
        fn call(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try std.testing.expect(std.mem.find(u8, frame, "ID: OnURLDropped\r\n") != null);
            return self.response;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var wire: Wire = .{ .response = error.ChildDisconnected };
    const s = &fixture.session;
    s.client = .{ .charset = "UTF-8", .context = &wire, .call = Wire.call };
    const request = try @import("nar/requests.zig").parse(&.{ "url", "https://example.org/a.nar" });
    const msg: relay.Notice = .{ .kind = .install_url, .event = try request.event(a, 0, .{ .received = "/tmp/a.nar" }) };
    try std.testing.expectError(error.ChildDisconnected, s.handle(a, .{ .signal = &msg }));
    // A transport can itself report a decoding error on disconnection.
    wire.response = error.InvalidUtf8;
    try std.testing.expectError(error.InvalidUtf8, s.handle(a, .{ .signal = &msg }));
    const prior = s.stage.generation;
    for ([_]Bytes{
        "SHIORI/3.0 200 OK\r\nValue: \xff\r\n\r\n",
        "SHIORI/3.0 200 OK\r\nValue: bad\r\nAge: oops\r\n\r\n",
        "SHIORI/3.0 200 OK\r\nValue: bad\r\nReference65536: bad\r\n\r\n",
        "SHIORI/3.0 200 OK\r\nValue: truncated",
    }) |bad| {
        wire.response = bad;
        const before = s.bytes_left;
        _ = try s.handle(a, .{ .signal = &msg });
        try std.testing.expectEqual(before - bad.len, s.bytes_left);
        try std.testing.expectEqual(prior, s.stage.generation);
    }
    try std.testing.expectError(error.IncompleteMessage, s.client.request(a, msg.event.?));
}

test "script install legacy recipient keeps URL and scope when a temporary path cannot be represented" {
    const Wire = struct {
        seen: usize = 0,
        fn call(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try std.testing.expect(std.mem.find(u8, frame, "GET Sentence SHIORI/2.5\r\nCharset: Shift_JIS\r\n") != null);
            try std.testing.expect(std.mem.find(u8, frame, "SecurityLevel: external\r\n") != null);
            const fields: Bytes = if (self.seen == 0)
                "Event: OnURLDropped\r\nReference0: \r\nReference1: https://example.org/a.nar\r\nReference2: 4\r\n"
            else
                "Event: OnInstallCompleteAll\r\nReference0: ghost\x01balloon\r\nReference1: A\x01B\r\nReference2: \x01/plain\r\n";
            try std.testing.expect(std.mem.find(u8, frame, fields) != null);
            self.seen += 1;
            return "SHIORI/2.5 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var wire: Wire = .{};
    fixture.session.client = .{ .charset = "Shift_JIS", .legacy = "2.5", .context = &wire, .call = Wire.call };
    const req = try @import("nar/requests.zig").parse(&.{ "url", "https://example.org/a.nar" });
    const path = "/\u{10000}/a.nar";
    try fixture.session.notice(a, .{ .kind = .install_url, .event = try req.event(a, 4, .{ .received = path }) });
    try fixture.session.notice(a, .{ .kind = .install_all, .result = .{ .items = &.{
        .{ .kind = .ghost, .name = "A", .path = path, .replaced = false },
        .{ .kind = .balloon, .name = "B", .path = "/plain", .replaced = false },
    } } });
    try std.testing.expectEqual(2, wire.seen);
}

test "package menu address bar requests screen coordinates and sends only a scoped external URL query before consent" {
    const Wire = struct {
        const url = "https://example.org/a.nar?mode=2";
        queries: usize = 0,
        invalid_top: bool = false,
        fn call(ctx: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, raw, "ID: addressbar.defaultleft\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: -420\r\n\r\n";
            if (std.mem.find(u8, raw, "ID: addressbar.defaulttop\r\n") != null)
                return if (self.invalid_top) "SHIORI/3.0 200 OK\r\nValue: 2147483648\r\n\r\n" else "SHIORI/3.0 200 OK\r\nValue: 125\r\n\r\n";
            try std.testing.expect(std.mem.find(u8, raw, "ID: OnURLQuery\r\nReference0: " ++ url ++ "\r\nReference1: 3\r\nReference2: \r\nReference3: nar\r\n") != null);
            try std.testing.expect(std.mem.find(u8, raw, "SecurityLevel: external\r\n") != null);
            self.queries += 1;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var wire: Wire = .{};
    s.client = .{ .charset = "UTF-8", .context = &wire, .call = Wire.call };
    s.stage.ghost_menu = true;
    const cmd = t.Control{ .kind = .address_bar, .scope = 3 };
    try std.testing.expectError(error.NativeMenuOnly, s.control(a, cmd));
    try s.userControl(a, cmd);
    const open = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.open_address_bar, open.kind);
    try std.testing.expectEqual(-420, open.address.?.left.?);
    try std.testing.expectEqual(125, open.address.?.top.?);
    try std.testing.expectEqual(3, open.address.?.scope);
    try s.notice(a, .{ .kind = .address_result, .target = Wire.url, .scope = open.address.?.scope });
    const request = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(1, wire.queries);
    try std.testing.expectEqual(.request_install, request.kind);
    try std.testing.expectEqual(3, request.scope);
    try std.testing.expectEqualDeep(@as([]const Bytes, &.{ "url", Wire.url, "nar" }), request.others);

    wire.invalid_top = true;
    try s.userControl(a, cmd);
    const partial = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expect(partial.address.?.left == -420 and partial.address.?.top == null);
    s.stage.ghost_menu = false;
    try s.userControl(a, cmd);
    const plain = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expect(plain.address.?.left == null and plain.address.?.top == null);
    s.close_by = 1;
    try s.notice(a, .{ .kind = .address_result, .target = Wire.url, .scope = 3 });
    try s.userControl(a, .{ .kind = .reload_info });
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try std.testing.expectEqual(1, wire.queries);
}

test "FMO refresh is a native menu gesture scoped to an active desktop instance" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const cmd: t.Control = .{ .kind = .update_fmo };
    try s.userControl(a, cmd);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    fixture.bridge.config.direct_enabled = true;
    try std.testing.expectError(error.NativeMenuOnly, s.control(a, cmd));
    try s.userControl(a, cmd);
    const msg = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.update_fmo, msg.kind);
    try std.testing.expectEqualStrings("test", msg.target);
    s.stage.player.dialogue_mode = .passive;
    try s.userControl(a, cmd);
    s.stage.player.dialogue_mode = .normal;
    fixture.bridge.config.headless = true;
    try s.userControl(a, cmd);
    fixture.bridge.config.headless = false;
    s.close_by = 1;
    try s.userControl(a, cmd);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "package menu rescan refreshes installed categories without replacing the running shell" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    try s.userControl(a, .{ .kind = .purge_ghost_cache });
    try std.testing.expectEqual(.purge_ghost_cache, (try relay.decode(relay.Notice, a, try fixture.bridge.poll(a))).kind);
    try s.userControl(a, .{ .kind = .reload_info });
    try std.testing.expectEqual(.reload_info, (try relay.decode(relay.Notice, a, try fixture.bridge.poll(a))).kind);
    const rev = s.stage.shell_revision;
    for ([_]Bytes{ "ghost/neighbor/ghost/master", "headline/news", "plugin/test", "balloon/cloud", "shell/new" }) |dir| {
        try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/descript.txt", .{dir}), .data = "name,New\n" });
    }
    try s.notice(a, .{ .kind = .refresh, .result = .{ .items = &.{} } });
    const info = s.stage.info;
    try std.testing.expectEqualStrings(fixture.ghost.shell, info.shell.path);
    try std.testing.expectEqual(rev, s.stage.shell_revision);
    for ([_][]const t.Pack{ info.installed, info.headlines, info.plugins, info.balloons, info.shells }) |packs| {
        try std.testing.expect(library.match(packs, "New") != null);
    }
    try std.testing.expect(!s.done and s.close_by == null);
}

test "script install never schedules an accepted URL query or follows commands in the external answer" {
    const Wire = struct {
        fn call(_: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            if (std.mem.find(u8, raw, "ID: OnTranslate\r\n") != null) return "SHIORI/3.0 204 No Content\r\n\r\n";
            try std.testing.expect(std.mem.find(u8, raw, "ID: OnURLQuery\r\n") != null);
            return "SHIORI/3.0 200 OK\r\nValue: \\![execute,install,url,https://example.org/no.nar]\\e\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    fixture.session.client = .{ .charset = "UTF-8", .context = &fixture, .call = Wire.call };
    var jobs: [2]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    try fixture.bridge.post(.{ .input = .{ .kind = .drop, .text = "https://example.org/ok.nar" } });
    try drainGestures(a, &fixture.session);
    try std.testing.expect(fixture.session.stage.player.external);
    try std.testing.expectEqual(.finished, (try fixture.session.stage.player.step(std.math.maxInt(u64))).?);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "native drop keeps multiline text and URLs external and never installs typed paths or hover data" {
    const Wire = struct {
        const url = "https://example.org/桜.nar";
        const fields = [_]Bytes{
            "ID: OnTextDrop\r\nReference0: 甲\x01乙\x01ID: OnClose\x01\x01\r\nReference1: 3\r\n",
            "ID: OnTextDrop\r\nReference0: /tmp/one.nar\r\nReference1: 3\r\n",
            "ID: OnURLDragDropping\r\nReference0: " ++ url ++ "\r\nReference1: 3\r\n",
            "ID: OnURLQuery\r\nReference0: " ++ url ++ "\r\nReference1: 3\r\nReference2: \r\nReference3: nar\r\n",
            "ID: OnOtherObjectDropping\r\nReference0: 3\r\nReference1: PC\x01ごみ箱\r\nReference2: ::{a}\x01::{b}\r\n",
            "ID: OnOtherObjectDropped\r\nReference0: 3\r\nReference1: PC\x01ごみ箱\r\nReference2: ::{a}\x01::{b}\r\n",
        };
        index: usize = 0,
        fn call(context: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(context));
            if (self.index == fields.len) return error.UnexpectedEvent;
            try std.testing.expect(std.mem.find(u8, raw, fields[self.index]) != null);
            try std.testing.expect(std.mem.find(u8, raw, "SecurityLevel: external\r\n") != null);
            self.index += 1;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var wire: Wire = .{};
    fixture.session.client = .{ .charset = "UTF-8", .context = &wire, .call = Wire.call };
    var jobs: [4]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    for ([_]t.Input{
        .{ .kind = .drop, .drop_kind = .text, .text = "甲\r\n乙\rID: OnClose\n\n" },
        .{ .kind = .drop, .drop_kind = .text, .text = "/tmp/one.nar" },
        .{ .kind = .drop, .drop_kind = .text, .text = Wire.url, .drop_enter = true },
        .{ .kind = .drop, .text = Wire.url },
        .{ .kind = .drop, .drop_kind = .objects, .text = "PC\x01ごみ箱", .key = "::{a}\x01::{b}", .drop_enter = true },
        .{ .kind = .drop, .drop_kind = .objects, .text = "PC\x01ごみ箱", .key = "::{a}\x01::{b}" },
        .{ .kind = .drop, .drop_kind = .objects, .text = "PC\x01ごみ箱", .key = "::{a}" },
        .{ .kind = .drop, .drop_kind = .text, .text = "preview", .drop_enter = true },
        .{ .kind = .drop, .drop_kind = .text, .text = "bad\x00text" },
        .{ .kind = .drop, .drop_kind = .text, .text = "bad\xff" },
        .{ .kind = .drop, .text = "https://user:secret@example.org/pkg.nar" },
        .{ .kind = .drop, .text = "file://remote/tmp/pkg.nar" },
        .{ .kind = .drop, .text = "relative.zip" },
        .{ .kind = .drop, .text = "/tmp/missing\r\nID: OnClose" },
    }) |input| {
        var scoped = input;
        scoped.window.scope = 3;
        try fixture.bridge.post(.{ .input = scoped });
        try drainGestures(a, &fixture.session);
    }
    try std.testing.expectEqual(Wire.fields.len, wire.index);
    const msg = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.request_install, msg.kind);
    try std.testing.expectEqual(3, msg.scope);
    try std.testing.expectEqualDeep(@as([]const Bytes, &.{ "url", Wire.url, "nar" }), msg.others);
}

test "profile activity startup notifies real boot, installed and vanished records without committing a failed launch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const base = fixture.bridge.config.base;
    const older: t.Pack = .{ .name = "Old", .path = try std.fs.path.join(a, &.{ base, "old" }), .sakura = "X" };
    const gone: t.Pack = .{ .name = "Gone", .path = try std.fs.path.join(a, &.{ base, "gone" }), .sakura = "Y" };
    var log: history.Store = .{};
    defer log.deinit(std.testing.allocator);
    const none: t.Pack = .{ .name = "Default", .path = "" };
    try log.boot(std.testing.allocator, older, none, false, 0);
    log.stop(older.path, 180_000);
    try log.boot(std.testing.allocator, gone, none, false, 0);
    log.stop(gone.path, 60_000);
    fixture.bridge.config.activity = log.view();
    s.stage.info.installed = &.{older};
    fixture.bridge.config.reserved_packages = &.{fixture.ghost.shell};
    try std.testing.expectError(error.PackageInUse, s.startup());
    try std.testing.expect(fixture.graph == null);
    fixture.bridge.config.reserved_packages = &.{};
    try s.startup();
    const frame = try @import("protocol.zig").parse(a, fixture.graph.?);
    try std.testing.expectEqualStrings("NOTIFY", frame.method.?);
    try std.testing.expectEqualStrings("Old\x01X\x01\x011\x013\x0175.00\x01install", frame.get("Reference0").?);
    try std.testing.expectEqualStrings("Gone\x01Y\x01\x011\x011\x0125.00\x01vanish", frame.get("Reference1").?);
    try std.testing.expectEqualStrings("Test\x01A\x01\x011\x010\x010.00\x01boot", frame.get("Reference2").?);
    try std.testing.expectEqualStrings("Test/0/1", try translate.expand(a, "%property[history.ghost.index(0).name]/%property[history.balloon.count]/%property[rateofuselist(Test).boottime]", try s.variables(a, false, null)));
    try std.testing.expectEqual(2, log.view().ghost.len);
}

test "profile activity vanished names outside Shift_JIS do not block startup or erase other graph rows" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    s.client.charset = "Shift_JIS";
    const base = fixture.bridge.config.base;
    fixture.bridge.config.activity = .{ .ghost = &.{
        .{ .boots = 1, .ms = 120_000, .pack = .{ .name = "\u{1f600}", .path = try std.fs.path.join(a, &.{ base, "removed" }) } },
        .{ .boots = 2, .ms = 60_000, .pack = .{ .name = "Other", .sakura = "あ", .kero = "\u{1f600}", .path = try std.fs.path.join(a, &.{ base, "other" }) } },
    } };
    try s.startup();
    try std.testing.expect(fixture.booted);
    const frame = try @import("protocol.zig").parse(a, fixture.graph.?);
    try std.testing.expectEqualStrings("Other\x01\x82\xa0\x01\x012\x011\x0133.33\x01vanish", frame.get("Reference0").?);
    try std.testing.expectEqualStrings("Test\x01A\x01\x011\x010\x010.00\x01boot", frame.get("Reference1").?);
    try std.testing.expect(frame.get("Reference2") == null);
    try std.testing.expectEqualStrings("\u{1f600}", try translate.expand(a, "%property[rateofuselist.index(0).name]", try s.variables(a, false, null)));
}

test "profile activity repeated sensor use survives reverse resident poll order and profile reopen" {
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var x: ExplorerTest = undefined;
    try x.init(a, tmp.dir);
    defer x.deinit();
    var y: ExplorerTest = undefined;
    try y.init(a, tmp.dir);
    defer y.deinit();
    const base = x.bridge.config.base;
    const first: t.Pack = .{ .name = "First", .path = try std.fs.path.join(a, &.{ base, "first" }) };
    const second: t.Pack = .{ .name = "Second", .path = try std.fs.path.join(a, &.{ base, "second" }) };
    var supervisor: history.Store = .{};
    defer supervisor.deinit(gpa);
    _ = try supervisor.use(gpa, .headline, .{ .pack = first });
    for ([_]*ExplorerTest{ &x, &y }) |resident|
        try resident.session.notice(a, .{ .kind = .activity, .activity = supervisor.view() });
    const pages = [_]t.Event{.{ .id = "OnRSSComplete" }};
    _ = try x.run(a, .{ .kind = .headline, .headline_source = second, .events = &pages });
    _ = try y.run(a, .{ .kind = .headline, .headline_source = first, .events = &pages });
    var earlier = (try relay.decode(relay.Notice, a, try x.bridge.poll(a))).used.?;
    var later = (try relay.decode(relay.Notice, a, try y.bridge.poll(a))).used.?;
    // Fix the clock samples, including a receiver behind the second sender.
    earlier.at_ns = 90;
    later.at_ns = 120;
    try supervisor.record(gpa, later, 100);
    try supervisor.record(gpa, earlier, 101);
    try supervisor.save(std.testing.io, a, base);
    var reopened: history.Store = .{};
    defer reopened.deinit(gpa);
    try reopened.load(std.testing.io, gpa, a, base, &.{});
    try x.session.notice(a, .{ .kind = .activity, .activity = reopened.view() });
    const query = "%property[history.headline.index(0).name]/%property[history.headline.index(1).name]";
    try std.testing.expectEqualStrings("First/Second", try translate.expand(a, query, try x.session.variables(a, false, null)));

    // An ahead-of-controller sender cannot pin the top indefinitely.
    earlier.at_ns = 101;
    try supervisor.record(gpa, earlier, 102);
    try y.session.notice(a, .{ .kind = .activity, .activity = supervisor.view() });
    try std.testing.expectEqualStrings("Second/First", try translate.expand(a, query, try y.session.variables(a, false, null)));
    earlier.at_ns = 1;
    try reopened.record(gpa, earlier, 1);
    try std.testing.expectEqualStrings("Second", reopened.view().headline[0].pack.name);
}

test "information menu requests independent local targets during external playback but not after close" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    try s.stage.start("\\![open,aigraph]\\![open,rateofusegraph]text", true, 0);
    try s.advance(0);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    const actions = [_]t.Control{
        .{ .kind = .statistics, .graph = .ai },
        .{ .kind = .statistics, .graph = .ghost },
        .{ .kind = .ghost_terms },
        .{ .kind = .settings_help },
        .{ .kind = .open_inspector, .value = "scriptlog", .scope = 3 },
        .{ .kind = .about },
        .{ .kind = .system_info },
    };
    try std.testing.expectError(error.NativeMenuOnly, s.control(a, .{ .kind = .system_info }));
    for (actions) |action| try s.userControl(a, action);
    var packets = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
    for ([_]t.GraphAction{ .ai, .ghost }) |graph| {
        const notice = try relay.decode(relay.Notice, a, packets.next() orelse return error.MissingGraph);
        try std.testing.expectEqual(.statistics, notice.kind);
        try std.testing.expectEqual(graph, notice.graph.?);
    }
    try std.testing.expectEqual(.open_ghost_terms, (try relay.decode(relay.Notice, a, packets.next().?)).kind);
    try std.testing.expectEqual(.open_help, (try relay.decode(relay.Notice, a, packets.next().?)).kind);
    const about = try relay.decode(relay.Notice, a, packets.next().?);
    try std.testing.expectEqual(.open_settings, about.kind);
    try std.testing.expectEqualStrings("about", about.target);
    try std.testing.expectEqual(.open_system_info, (try relay.decode(relay.Notice, a, packets.next().?)).kind);
    try std.testing.expect(packets.next() == null);
    try s.applySettings(a, .{ .settings = .{ .developer = true } });
    try s.userControl(a, actions[4]);
    const log = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.open_inspector, log.kind);
    try std.testing.expectEqualStrings("scriptlog", log.target);
    try std.testing.expectEqual(3, log.scope);
    s.close_by = 123;
    for (actions) |action| try s.userControl(a, action);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "information menu resolves caption and visibility pairs from SHIORI on the live popup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    s.client.call = struct {
        fn exchange(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            if (std.mem.find(u8, frame, "ID: inforootbutton.caption\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: Data\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: rateofusebutton.caption\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: Activity\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: aistatebutton.visible\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: 0\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    }.exchange;
    try s.openMenu(a, .{}, 0);
    var opened = fixture.bridge.take() orelse return error.MissingPopup;
    defer opened.memory.deinit();
    const popup = menu.Popup{ .point = .{}, .options = .{
        .io = std.testing.io,
        .scope = 0,
        .ghost = .{ .name = fixture.ghost.name, .path = fixture.ghost.root },
        .shell = opened.shell,
        .balloon = opened.balloon,
        .shells = opened.shells,
        .ghosts = opened.ghosts,
        .balloons = opened.balloons,
        .dress = opened.dress,
        .resources = opened.resources,
        .shell_scale = opened.scene.shell_scale,
        .balloon_scale = opened.scene.balloon_scale,
        .topmost = opened.topmost,
    } };
    var rows: menu.Rows = undefined;
    for (popup.root(&rows).rows) |row| {
        if (!is(row.label, "Data")) continue;
        var found = false;
        for (row.submenu.?.rows) |item| {
            try std.testing.expect(item.action.graph != .ai);
            if (is(item.label, "Activity") and item.action.graph == .ghost) found = true;
        }
        return std.testing.expect(found);
    }
    return error.MissingInformation;
}

test "information menu carries only real terms and current developer access even without Ghost captions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    try s.applySettings(a, .{ .settings = .{ .developer = true, .ghost_menu = false } });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "Terms.TXT", .data = "read this" });
    try s.openMenu(a, .{}, 0);
    var opened = fixture.bridge.take() orelse return error.MissingPopup;
    defer opened.memory.deinit();
    var allowed = false;
    var agreement = false;
    for (opened.resources) |r| {
        if (is(r.id, "yassp.developer")) allowed = is(r.value, "1");
        if (is(r.id, "yassp.terms")) agreement = is(r.value, "1");
    }
    try std.testing.expect(allowed and agreement);
    try tmp.dir.deleteFile(std.testing.io, "Terms.TXT");
    try s.applySettings(a, .{ .settings = .{ .ghost_menu = false } });
    try s.openMenu(a, .{}, 0);
    var locked = fixture.bridge.take() orelse return error.MissingPopup;
    defer locked.memory.deinit();
    for (locked.resources) |r| try std.testing.expect(!is(r.id, "yassp.developer") and !is(r.id, "yassp.terms"));
}

test "statistics commands stay local and AI resources use numbered GETs without playing responses" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const script = "\\![open,aigraph]\\![reload,aigraph]\\![open,rateofusegraph]\\![open,rateofusegraphballoon]done";
    try session.stage.start(script, true, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try session.stage.start(script, false, 1);
    try session.advance(1);
    try std.testing.expectEqual(128, session.exchanges_left);
    var lines = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
    for ([_]t.GraphAction{ .ai, .reload_ai, .ghost, .balloon }) |action| {
        const notice = try relay.decode(relay.Notice, a, lines.next() orelse return error.MissingGraph);
        try std.testing.expectEqual(.statistics, notice.kind);
        try std.testing.expectEqual(action, notice.graph.?);
    }
    try std.testing.expect(lines.next() == null);
    session.client.call = struct {
        fn respond(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            if (std.mem.startsWith(u8, frame, "GET String SHIORI/2.3\r\n")) {
                try std.testing.expect(std.mem.endsWith(u8, frame, "ID: getaistate\r\n\r\n"));
                return "SHIORI/2.3 200 OK\r\nString: 42\r\n\r\n";
            }
            try std.testing.expect(std.mem.endsWith(u8, frame, "ID: getaistateex\r\nReference0: 1\r\n\r\n"));
            return "SHIORI/3.0 200 OK\r\nValue: 1,2\x01A,B\r\n\r\n";
        }
    }.respond;
    const query: relay.GraphQuery = .{ .ticket = 5, .index = 1, .depth = 2 };
    try std.testing.expectEqualStrings("1,2\x01A,B", try session.graphValue(a, query));
    session.client.legacy = "2.3";
    try std.testing.expectEqualStrings("42", try session.graphValue(a, .{ .ticket = 6, .index = null, .depth = 2 }));
    session.client.legacy = null;
    session.client.call = struct {
        fn fail(_: *anyopaque, _: Allocator, _: Bytes) !Bytes {
            return "SHIORI/3.0 500 Internal Server Error\r\nValue: 99\r\n\r\n";
        }
    }.fail;
    try fixture.bridge.queueGraph(query);
    try session.answerGraph(a, query);
    const failure = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.ai_graph_result, failure.kind);
    try std.testing.expectEqual(5, failure.graph_ticket.?);
    try std.testing.expect(failure.graph_value == null);
    session.client.call = ExplorerTest.exchange;
    try fixture.bridge.queueGraph(query);
    try session.answerGraph(a, query);
    const end = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqualStrings("", end.graph_value.?);
    try std.testing.expectEqualStrings("done", (try session.stage.player.actors(a))[0].text);
    session.exchanges_left = 0;
    try std.testing.expectError(error.EventChainLimit, session.graphValue(a, query));
    fixture.bridge.config.headless = true;
    try session.stage.start(script, false, 2);
    try session.advance(2);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try std.testing.expectError(error.GhostStopped, session.graphValue(a, query));
}

test "loose Ghost README opens the invoking resident from a full partner popup" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var ui = MenuDesktop.init(&fixture.bridge, .{ .name = fixture.ghost.name, .path = fixture.ghost.root });
    defer ui.deinit();
    try s.stage.publish(&s.properties, .{}, 2, &.{
        .{ .id = "char2.popupmenu.type", .value = "0" },
        .{ .id = "readmebutton.caption", .value = "About this Ghost" },
    });
    const popup = (try MenuDesktop.update(&ui, menu_tick)).popup orelse return error.MissingPopup;
    var rows: menu.Rows = undefined;
    const action = for (popup.root(&rows).rows) |row| {
        if (row.enabled and is(row.label, "About this Ghost")) break row.action;
    } else return error.MissingReadme;
    try s.gesture(a, .{ .input = menu_tick, .control = action });
    const notice = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.open_readme, notice.kind);
    try std.testing.expectEqual(2, notice.scope);
    try std.testing.expectEqualStrings("", notice.reason);
    try std.testing.expectEqualStrings("", notice.target);
}

test "script documents preserve page and package names only for local interactive playback" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const script = "\\![open,configurationdialog,talk]\\![open,help,display]\\![open,readme,ghost,Emily/Phase4]\\![open,terms]";
    try session.stage.start(script, true, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try session.stage.start(script, false, 1);
    try session.advance(1);
    var packets = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
    const settings = try relay.decode(relay.Notice, a, packets.next() orelse return error.MissingSettings);
    try std.testing.expectEqual(.open_settings, settings.kind);
    try std.testing.expectEqualStrings("talk", settings.target);
    const help = try relay.decode(relay.Notice, a, packets.next() orelse return error.MissingHelp);
    try std.testing.expectEqual(.open_help, help.kind);
    try std.testing.expectEqualStrings("display", help.target);
    const doc = try relay.decode(relay.Notice, a, packets.next() orelse return error.MissingReadme);
    try std.testing.expectEqual(.open_readme, doc.kind);
    try std.testing.expectEqualStrings("ghost", doc.reason);
    try std.testing.expectEqualStrings("Emily/Phase4", doc.target);
    try std.testing.expectEqual(.open_ghost_terms, (try relay.decode(relay.Notice, a, packets.next() orelse return error.MissingTerms)).kind);
    try std.testing.expect(packets.next() == null);
    fixture.bridge.config.headless = true;
    try session.stage.start(script, false, 2);
    try session.advance(2);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "information menu script log excludes password initializers and their submitted callbacks" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    try s.applySettings(a, .{ .settings = .{ .developer = true, .text_speed = 0 } });
    s.client.call = struct {
        fn exchange(_: *anyopaque, arena: Allocator, frame: Bytes) !Bytes {
            const msg = try @import("protocol.zig").parse(arena, frame);
            if (is(msg.get("ID") orelse "", "OnPass"))
                return arena.print("SHIORI/3.0 200 OK\r\nValue: {s}\r\n\r\n", .{msg.get("Reference0").?});
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    }.exchange;
    const read = relay.Notice{ .kind = .inspect_engine, .inspector = .{ .kind = .script_log } };
    for ([_]Bytes{
        "\\![open,passwordinput,OnPass,-1,initial]",
        "\\![open,passwordinput,OnPass,--text=initial]",
    }) |script| {
        try s.play(a, .{ .id = "OnBoot" }, script, .replace, 0);
        try s.advance(s.stage.player.due);
        try std.testing.expectEqual(.passwordinput, s.stage.prompt.kind);
        try std.testing.expectEqualStrings("", try s.handle(a, .{ .signal = &read }));
        try s.gesture(a, .{ .input = .{ .kind = .key, .vk = 13 }, .editor_serial = s.stage.prompt.serial });
        try s.advance(s.stage.player.due);
        try std.testing.expectEqualStrings("initial", (try s.stage.player.actors(a))[0].text);
        try std.testing.expectEqualStrings("", try s.handle(a, .{ .signal = &read }));
    }
}

test "information menu keeps direct, ordinary, Teach and communicate prompt replies out of nested and deferred logs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    try s.applySettings(a, .{ .settings = .{ .developer = true, .text_speed = 0 } });
    s.client.call = struct {
        fn exchange(_: *anyopaque, arena: Allocator, frame: Bytes) !Bytes {
            const msg = try @import("protocol.zig").parse(arena, frame);
            const id = msg.get("ID") orelse return error.MissingEvent;
            if (is(id, "OnName") or is(id, "OnTeach") or is(id, "OnUserInput") or is(id, "OnCommunicate")) {
                const value = msg.get(if (is(id, "OnName") or is(id, "OnTeach")) "Reference0" else "Reference1").?;
                return arena.print("SHIORI/3.0 200 OK\r\nValue: {s}\\![embed,OnNested,{s}]\r\nValueNotify: \\![raise,OnNow,{s}]\r\n\r\n", .{ value, value, value });
            }
            if (is(id, "OnNested")) {
                const value = msg.get("Reference0").?;
                return arena.print("SHIORI/3.0 200 OK\r\nValue: :{s}\\![timerraise,100,1,OnLater,{s}]\r\n\r\n", .{ value, value });
            }
            if (is(id, "OnNow") or is(id, "OnLater"))
                return arena.print("SHIORI/3.0 200 OK\r\nValue: {s}:{s}\r\n\r\n", .{ id, msg.get("Reference0").? });
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    }.exchange;
    const read = relay.Notice{ .kind = .inspect_engine, .inspector = .{ .kind = .script_log } };
    for ([_]Bytes{
        "\\![open,inputbox,OnName,-1]",
        "\\![open,inputbox,name,-1]",
        "\\![open,teachbox]",
        "\\![open,communicatebox]",
    }) |open| {
        try s.stage.start(open, false, 0);
        try s.advance(0);
        try std.testing.expect(s.stage.prompt.active());
        try s.gesture(a, .{ .input = .{ .kind = .text, .text = "draft" }, .editor_serial = s.stage.prompt.serial });
        try s.gesture(a, .{ .input = .{ .kind = .key, .vk = 13 }, .editor_serial = s.stage.prompt.serial });
        try s.advance(s.stage.player.due);
        try std.testing.expectEqualStrings("draft:draft", (try s.stage.player.actors(a))[0].text);
        const due = s.timers.next() orelse return error.MissingTimer;
        s.clock_second = Io.Clock.real.now(s.io).toSeconds();
        try s.scheduled(a, due);
        try s.advance(s.stage.player.due);
        try std.testing.expectEqualStrings("OnLater:draft", (try s.stage.player.actors(a))[0].text);
        try std.testing.expectEqualStrings("", try s.handle(a, .{ .signal = &read }));
    }
    _ = try s.send(a, .{ .id = "OnLater", .refs = &.{"public"} });
    try std.testing.expectEqualStrings("OnLater:public", try s.handle(a, .{ .signal = &read }));
}

test "information menu excludes callbacks from a prompt link continued into an unrelated public talk" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    try s.applySettings(a, .{ .settings = .{ .developer = true, .text_speed = 0 } });
    s.client.call = struct {
        fn exchange(_: *anyopaque, arena: Allocator, frame: Bytes) !Bytes {
            const msg = try @import("protocol.zig").parse(arena, frame);
            const id = msg.get("ID") orelse return error.MissingEvent;
            if (is(id, "OnName"))
                return arena.print("SHIORI/3.0 200 OK\r\nValue: \\q[click,OnNext,{s}]\r\n\r\n", .{msg.get("Reference0").?});
            if (is(id, "OnNext") or is(id, "OnBalloonTimeout") or is(id, "OnBalloonClose"))
                return arena.print("SHIORI/3.0 200 OK\r\nValue: {s}\r\n\r\n", .{msg.get("Reference0").?});
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    }.exchange;
    try s.stage.start("\\![open,inputbox,OnName,-1]", false, 0);
    try s.advance(0);
    try s.gesture(a, .{ .input = .{ .kind = .text, .text = "draft" }, .editor_serial = s.stage.prompt.serial });
    try s.gesture(a, .{ .input = .{ .kind = .key, .vk = 13 }, .editor_serial = s.stage.prompt.serial });
    try s.advance(s.stage.player.due);
    try s.play(a, .{ .id = "OnPublic" }, "\\Cmore", .replace, 0);
    try s.advance(s.stage.player.due);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon, .label = 0, .link_revision = s.stage.player.linkRevision(0), .choice_revision = s.stage.player.link(0, 0).?.revision }, .generation = s.stage.generation });
    try s.advance(s.stage.player.due);
    try std.testing.expectEqualStrings("draft", (try s.stage.player.actors(a))[0].text);
    try s.expireBalloon(a);
    try s.advance(s.stage.player.due);
    try std.testing.expectEqualStrings("draft", (try s.stage.player.actors(a))[0].text);
    const read = relay.Notice{ .kind = .inspect_engine, .inspector = .{ .kind = .script_log } };
    try s.userControl(a, .{ .kind = .hide_balloon });
    try s.advance(s.stage.player.due);
    try std.testing.expectEqualStrings("draft", (try s.stage.player.actors(a))[0].text);
    try std.testing.expectEqualStrings("\\Cmore", try s.handle(a, .{ .signal = &read }));
}

test "information menu script log retains local scripts but not private, remote or revoked history" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const read = relay.Notice{ .kind = .inspect_engine, .inspector = .{ .kind = .script_log } };
    try std.testing.expectError(error.DeveloperDisabled, s.handle(a, .{ .signal = &read }));
    try s.play(a, .{ .id = "OnBoot" }, "before", .replace, 0);
    try s.applySettings(a, .{ .settings = .{ .developer = true } });
    try s.play(a, .{ .id = "OnBoot" }, "\\0hello\\e", .replace, 0);
    try s.play(a, .{ .id = "OnSample", .confidential = true }, "private", .replace, 0);
    s.stage.player.reading.enabled = true;
    var probe: CallProbe = .{ .answer = "SHIORI/3.0 200 OK\r\nValue: private-local\r\n\r\n" };
    probe.attach(s);
    _ = try s.send(a, .{ .id = "OnControl", .confine_reply = true, .notranslate = true });
    try s.advance(s.stage.player.due);
    try std.testing.expect(s.stage.player.confidential and !s.stage.player.external);
    try std.testing.expectEqualStrings("", s.stage.player.reading.pending.items);
    probe.answer = "SHIORI/3.0 204 No Content\r\n\r\n";
    try s.play(a, .{ .id = "OnSample", .external = true }, "external", .replace, 0);
    try s.play(a, .{ .id = "OnSample" }, "\\![open,inputbox,test,--password,secret]", .replace, 0);
    try std.testing.expectEqualStrings("\\0hello\\e", try s.handle(a, .{ .signal = &read }));
    _ = try s.handle(a, .{ .signal = &.{ .kind = .inspect_engine, .inspector = .{ .kind = .clear_scripts } } });
    try std.testing.expectEqualStrings("", try s.handle(a, .{ .signal = &read }));
    for (0..34) |i| try s.play(a, .{ .id = "OnSample" }, try a.print("item{d}", .{i}), .replace, 0);
    const history_text = try s.handle(a, .{ .signal = &read });
    try std.testing.expect(std.mem.startsWith(u8, history_text, "item2\n\nitem3\n\n"));
    try std.testing.expect(std.mem.endsWith(u8, history_text, "item32\n\nitem33"));
    try s.applySettings(a, .{ .settings = .{ .developer = false } });
    try s.applySettings(a, .{ .settings = .{ .developer = true } });
    try std.testing.expectEqualStrings("", try s.handle(a, .{ .signal = &read }));
    try s.play(a, .{ .id = "OnBoot" }, "after", .replace, 0);
    _ = try s.handle(a, .{ .signal = &.{ .kind = .inspect_engine, .inspector = .{ .kind = .reset } } });
    try std.testing.expectEqualStrings("", try s.handle(a, .{ .signal = &read }));
}

test "inspector requires unlock, isolates manual answers and revokes SHIORI modes on disable and reload" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "surfaces.txt", .data = "surface21\n{\ncollision0,0,0,4,4,Head\n}\nsurface7\n{\ncollision0,0,0,2,2,Eye\n}\n" });
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const Recording = struct {
        storage: Allocator,
        frames: std.ArrayList(u8) = .empty,
        fn exchange(ctx: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.frames.appendSlice(self.storage, raw);
            if (std.mem.find(u8, raw, "ID: OnSample\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \\![open,developer]\r\nValueNotify: \\![notify,OnLeaked]\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var recording: Recording = .{ .storage = a };
    s.client = .{ .charset = "UTF-8", .context = &recording, .call = Recording.exchange };
    const enable = relay.Notice{ .kind = .inspect_engine, .inspector = .{ .kind = .enable_log, .enabled = true } };
    try std.testing.expectError(error.DeveloperDisabled, s.handle(a, .{ .signal = &enable }));
    const script = "\\_q\\![open,developer]\\![open,surfacetest]\\![open,shiorirequest]\\![set,shioridebugmode,true]";
    try s.stage.player.start(script, false, 0);
    try s.advance(1);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try s.applySettings(a, .{ .settings = .{ .developer = true } });
    try s.stage.player.start(script, true, 0);
    try s.advance(1);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    for ([_]Bytes{ "enable_log", "enable_debug", "log_path" }) |id| {
        const payload = try a.print("GET SHIORI/3.0\r\nID: {s}\r\n\r\n", .{id});
        try std.testing.expectError(error.DeveloperOnly, s.handle(a, .{ .frame = .{ .kind = .request, .payload = payload } }));
    }
    try std.testing.expectEqual(0, recording.frames.items.len);
    try s.stage.player.start(script, false, 0);
    try s.advance(1);
    var messages = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
    for ([_]Bytes{ "developer", "surfacetest", "shiorirequest" }) |page| {
        const msg = try relay.decode(relay.Notice, a, messages.next().?);
        try std.testing.expectEqual(.open_inspector, msg.kind);
        try std.testing.expectEqualStrings(page, msg.target);
    }
    try std.testing.expect(s.inspector.modes.debug);
    _ = try s.handle(a, .{ .signal = &enable });
    _ = try s.handle(a, .{ .signal = &enable });
    const output = try s.handle(a, .{ .signal = &.{ .kind = .inspect_engine, .inspector = .{ .kind = .get, .id = "OnSample", .refs = "test" } } });
    try std.testing.expect(std.mem.find(u8, output, "\\![open,developer]") != null);
    try std.testing.expect(!s.stage.player.busy);
    const view = try relay.decode(inspector.View, a, try s.handle(a, .{ .signal = &.{ .kind = .inspect_engine, .inspector = .{ .kind = .snapshot } } }));
    try std.testing.expectEqualStrings("7,21", view.surfaces);
    try std.testing.expectEqualStrings("Day", view.shell.name);
    try s.applySettings(a, .{ .settings = .{} });
    try std.testing.expect(!s.inspector.modes.debug and !s.inspector.modes.log);
    try std.testing.expectEqual(1, std.mem.count(u8, recording.frames.items, "ID: enable_debug\r\nReference0: 1"));
    try std.testing.expectEqual(1, std.mem.count(u8, recording.frames.items, "ID: enable_log\r\nReference0: 1"));
    try std.testing.expectEqual(1, std.mem.count(u8, recording.frames.items, "ID: enable_debug\r\nReference0: 0"));
    try std.testing.expectEqual(1, std.mem.count(u8, recording.frames.items, "ID: enable_log\r\nReference0: 0"));
    try std.testing.expectEqual(4, std.mem.count(u8, recording.frames.items, "NOTIFY SHIORI/3.0"));
    try std.testing.expect(std.mem.find(u8, recording.frames.items, "OnLeaked") == null);
    try std.testing.expect(std.mem.find(u8, recording.frames.items, "log_path") == null);
    try s.applySettings(a, .{ .settings = .{ .developer = true } });
    _ = try s.handle(a, .{ .signal = &enable });
    try s.close(a, .{ .kind = .reload });
    try std.testing.expectEqual(2, std.mem.count(u8, recording.frames.items, "ID: enable_log\r\nReference0: 0"));
    try std.testing.expectError(error.GhostStopped, s.handle(a, .{ .signal = &enable }));
}

test "inspector rejection keeps the rest of the talk and retries a failed log reset on shutdown" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const Engine = struct {
        resets: usize = 0,
        fn exchange(ctx: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, raw, "ID: enable_debug\r\nReference0: 1") != null)
                return "SHIORI/3.0 400 Bad Request\r\n\r\n";
            if (std.mem.find(u8, raw, "ID: enable_log\r\nReference0: 0") != null) {
                self.resets += 1;
                if (self.resets == 1) return "SHIORI/3.0 500 Internal Server Error\r\n\r\n";
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var peer: Engine = .{};
    s.client = .{ .charset = "UTF-8", .context = &peer, .call = Engine.exchange };
    s.inspector.unlocked = true;
    try s.stage.player.start("\\_q\\![set,shioridebugmode,true]Hello", false, 0);
    try s.advance(1);
    try std.testing.expectEqualStrings("Hello", (try s.stage.player.actors(a))[0].text);
    try std.testing.expect(!s.inspector.modes.debug);
    _ = try s.handle(a, .{ .signal = &.{ .kind = .inspect_engine, .inspector = .{ .kind = .enable_log, .enabled = true } } });
    _ = try s.handle(a, .{ .signal = &.{ .kind = .inspect_engine, .inspector = .{ .kind = .reset } } });
    const data = try s.handle(a, .{ .signal = &.{ .kind = .inspect_engine, .inspector = .{ .kind = .snapshot } } });
    try std.testing.expect((try relay.decode(inspector.View, a, data)).modes.log);
    try s.close(a, .{ .kind = .reload });
    try std.testing.expectEqual(2, peer.resets);
    try std.testing.expect(!s.inspector.modes.log);
}

test "inspector legacy engine information uses GET String and never requests a log until Open" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const Legacy = struct {
        calls: usize = 0,
        fn exchange(ctx: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.calls += 1;
            if (!std.mem.startsWith(u8, raw, "GET String SHIORI/2.5\r\n")) return error.UnexpectedRequest;
            if (std.mem.find(u8, raw, "ID: name\r\n") != null) return "SHIORI/2.5 200 OK\r\nString: TestEngine\r\n\r\n";
            if (std.mem.find(u8, raw, "ID: version\r\n") != null) return "SHIORI/2.5 200 OK\r\nString: 5.12\r\n\r\n";
            if (std.mem.find(u8, raw, "ID: log_path\r\n") != null) return "SHIORI/2.5 200 OK\r\nString: C:\\w0\\engine.log\r\n\r\n";
            return "SHIORI/2.5 204 No Content\r\n\r\n";
        }
    };
    var peer: Legacy = .{};
    s.client = .{ .charset = "UTF-8", .legacy = "2.5", .context = &peer, .call = Legacy.exchange };
    s.inspector.unlocked = true;
    for (0..2) |_| {
        const data = try s.handle(a, .{ .signal = &.{ .kind = .inspect_engine, .inspector = .{ .kind = .snapshot } } });
        const view = try relay.decode(inspector.View, a, data);
        try std.testing.expectEqualStrings("TestEngine", view.engine.name);
        try std.testing.expectEqualStrings("5.12", view.engine.version);
        try std.testing.expectEqual(4, peer.calls);
    }
    const path = try s.handle(a, .{ .signal = &.{ .kind = .inspect_engine, .inspector = .{ .kind = .log_path } } });
    try std.testing.expectEqualStrings("C:\\w0\\engine.log", path);
    try std.testing.expectEqual(5, peer.calls);
}

test "offline voice recognition is menu-only, private, one-shot and limited to the original scope" {
    const testing = std.testing;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, temp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const Capture = struct {
        frames: std.ArrayList(Bytes) = .empty,
        fn call(ctx: *anyopaque, aa: Allocator, frame: Bytes) !Bytes {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            try c.frames.append(aa, frame);
            if (std.mem.find(u8, frame, "ID: OnVoiceRecognitionWord\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: private answer\\![timerraise,50,1,OnLater,secret]\\![raiseother,peer,OnReply,secret]\r\nValueNotify: \\![notifyother,peer,OnReply,secret]\r\nReference0: peer\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var capture: Capture = .{};
    s.client.context = &capture;
    s.client.call = Capture.call;
    s.stage.info.others = &.{"peer"};
    try testing.expectError(error.NativeMenuOnly, s.control(a, .{ .kind = .voice_recognition }));
    try s.userControl(a, .{ .kind = .voice_recognition, .scope = 4 });
    const request = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try testing.expectEqual(.open_voice_recognition, request.kind);
    try testing.expectEqual(4, request.scope);
    try s.notifyVoice(a);
    try s.notice(a, .{ .kind = .voice_result, .scope = 4, .target = "stale" });
    try s.notice(a, .{ .kind = .voice_begin, .scope = 4 });
    try s.notice(a, .{ .kind = .voice_result, .scope = 1, .target = "wrong" });
    try s.notice(a, .{ .kind = .voice_result, .scope = 4, .target = "hello" });
    try s.notice(a, .{ .kind = .voice_result, .scope = 4, .target = "duplicate" });
    const frames = capture.frames.items;
    try testing.expectEqual(5, frames.len);
    try testing.expect(std.mem.startsWith(u8, frames[0], "NOTIFY SHIORI/3.0"));
    try testing.expect(std.mem.find(u8, frames[0], "ID: OnSpeechSynthesisStatus\r\nReference0: 0\r\n") != null);
    try testing.expect(std.mem.startsWith(u8, frames[1], "NOTIFY SHIORI/3.0"));
    try testing.expect(std.mem.find(u8, frames[1], "ID: OnVoiceRecognitionStatus\r\nReference0: 0\r\n") != null);
    try testing.expect(std.mem.startsWith(u8, frames[2], "GET SHIORI/3.0"));
    try testing.expect(std.mem.find(u8, frames[2], "ID: OnVoiceRecognitionStatus\r\nReference0: 1\r\n") != null);
    try testing.expect(std.mem.find(u8, frames[3], "SecurityLevel: external\r\n") != null);
    try testing.expect(std.mem.find(u8, frames[3], "ID: OnVoiceRecognitionWord\r\nReference0: 4\r\nReference1: hello\r\n") != null);
    try testing.expect(std.mem.find(u8, frames[4], "ID: OnVoiceRecognitionStatus\r\nReference0: 0\r\n") != null);
    try testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try testing.expect(s.stage.player.confidential and s.stage.player.external);
    try s.advance(s.stage.player.due);
    try testing.expect(s.timers.next() == null);
    try testing.expectEqualStrings("private answer", (try s.stage.player.actors(a))[0].text);
    try testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "offline voice serializes word and status dialogue, and keeps old links private on continued pages" {
    const testing = std.testing;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, temp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const Peer = struct {
        off: bool = false,

        fn call(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, frame, "ID: OnVoiceRecognitionWord\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \\q[secret,confirm]\\q[private,script:hidden]\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnVoiceRecognitionStatus\r\nReference0: 0\r\n") != null) {
                self.off = true;
                return "SHIORI/3.0 200 OK\r\nValue: stopped\r\n\r\n";
            }
            if (std.mem.find(u8, frame, "ID: OnChoiceHover\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \\Cmore\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var peer = Peer{};
    s.client.context = &peer;
    s.client.call = Peer.call;
    s.stage.info.others = &.{"peer"};
    try s.notice(a, .{ .kind = .voice_begin });
    try s.notice(a, .{ .kind = .voice_result, .target = "secret" });
    try testing.expect(peer.off);
    const player = &s.stage.player;
    try s.advance(player.due);
    try testing.expectEqualStrings("secretprivate", (try player.actors(a))[0].text);
    try s.resumeVoice(a, player.due + 3000);
    try testing.expect(player.choices());
    try s.gesture(a, .{ .input = .{ .kind = .move }, .hit = .{ .part = .balloon, .label = 0, .link_revision = player.linkRevision(0), .choice_revision = player.link(0, 0).?.revision }, .generation = s.stage.generation });
    s.hover.?.at = 0;
    try s.fireHover(a, player.due);
    try s.advance(player.due);
    try testing.expectEqualStrings("secretprivatemore", (try player.actors(a))[0].text);
    try testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon, .label = 1, .link_revision = player.linkRevision(0), .choice_revision = player.link(0, 1).?.revision }, .generation = s.stage.generation });
    try s.advance(player.due);
    try testing.expectEqualStrings("hidden", (try player.actors(a))[0].text);
    try s.resumeVoice(a, player.due + 3000);
    try s.advance(player.due);
    try testing.expectEqualStrings("stopped", (try player.actors(a))[0].text);
    try s.notice(a, .{ .kind = .voice_begin });
    try s.notice(a, .{ .kind = .voice_result, .target = "secret" });
    try s.advance(player.due);
    // Character links retained by \\C can have a different origin from the
    // current dialogue. A script: link must carry its own permission bits.
    try s.play(a, .{ .id = "public" }, "\\C\\q[next,public]", .replace, 0);
    try s.advance(player.due);
    _ = try fixture.bridge.poll(a);
    try testing.expect(!player.link(0, 2).?.confidential);
    try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon, .label = 1, .link_revision = player.linkRevision(0), .choice_revision = player.link(0, 1).?.revision }, .generation = s.stage.generation });
    try s.advance(player.due);
    try testing.expectEqualStrings("hidden", (try player.actors(a))[0].text);
    try testing.expect(s.stage.player.confidential and player.external);
    try testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try s.resumeVoice(a, player.due + 3000);
    try testing.expect(!player.busy);
}

test "offline voice queues nested OFF speech in order and unrelated private media cancels the generation" {
    const testing = std.testing;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, temp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const Peer = struct {
        raised: bool = false,
        fn call(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, frame, "ID: OnVoiceRecognitionWord\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \\q[choose,OnAnswer]\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnAnswer\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: chosen\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnVoiceRecognitionStatus\r\nReference0: 0\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValueNotify: \\![raise,OnStopped,extra]\r\nValue: final\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnStopped\r\nReference0: extra\r\n") != null) {
                self.raised = true;
                return "SHIORI/3.0 200 OK\r\nValue: nested\r\n\r\n";
            }
            if (std.mem.find(u8, frame, "ID: OnMusicPlayEx\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: media\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var peer = Peer{};
    s.client.context = &peer;
    s.client.call = Peer.call;
    const player = &s.stage.player;
    for ([_]bool{ false, true }) |replace| {
        var request = Arena.init(testing.allocator);
        {
            defer request.deinit();
            try s.notice(request.allocator(), .{ .kind = .voice_begin });
            try s.notice(request.allocator(), .{ .kind = .voice_result, .target = "word" });
        }
        try testing.expect(peer.raised);
        try s.advance(player.due);
        try testing.expectEqualStrings("choose", (try player.actors(a))[0].text);
        try s.resumeVoice(a, player.due + 2000);
        try testing.expect(player.choices());
        if (replace) {
            const song = try @import("media.zig").event(a, .{ .title = "title", .source = "test" });
            try s.notice(a, .{ .kind = .media, .event = song });
            try s.advance(player.due);
            try testing.expect(s.stage.player.confidential);
            try s.resumeVoice(a, player.due + 2000);
            try s.advance(player.due);
            try testing.expectEqualStrings("media", (try player.actors(a))[0].text);
        } else {
            try s.gesture(a, .{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon, .label = 0, .link_revision = player.linkRevision(0), .choice_revision = player.link(0, 0).?.revision }, .generation = s.stage.generation });
            try s.advance(player.due);
            try testing.expectEqualStrings("chosen", (try player.actors(a))[0].text);
            for ([_]Bytes{ "nested", "final" }) |expected| {
                try s.resumeVoice(a, player.due + 2000);
                try s.advance(player.due);
                try testing.expectEqualStrings(expected, (try player.actors(a))[0].text);
            }
        }
    }
}

test "offline voice rejects headless activation and reports recognition loss without an empty legacy word" {
    const testing = std.testing;
    var temp = testing.tmpDir(.{});
    defer temp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, temp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const Capture = struct {
        frames: std.ArrayList(Bytes) = .empty,
        fn call(ctx: *anyopaque, aa: Allocator, frame: Bytes) !Bytes {
            const c: *@This() = @ptrCast(@alignCast(ctx));
            try c.frames.append(aa, frame);
            return "SHIORI/2.3 204 No Content\r\n\r\n";
        }
    };
    var capture: Capture = .{};
    s.client = .{ .context = &capture, .charset = "UTF-8", .call = Capture.call, .legacy = "2.3" };
    fixture.bridge.config.headless = true;
    try s.userControl(a, .{ .kind = .voice_synthesis });
    try s.notice(a, .{ .kind = .voice_begin });
    try testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try testing.expectEqual(0, capture.frames.items.len);
    fixture.bridge.config.headless = false;
    try s.notice(a, .{ .kind = .voice_begin });
    try s.notice(a, .{ .kind = .voice_result });
    try testing.expectEqual(2, capture.frames.items.len);
    for (capture.frames.items, [_]Bytes{ "Reference0: 1", "Reference0: 0" }) |frame, field| {
        try testing.expect(std.mem.startsWith(u8, frame, "GET Sentence SHIORI/2.3"));
        try testing.expect(std.mem.find(u8, frame, "Event: OnVoiceRecognitionStatus\r\n") != null);
        try testing.expect(std.mem.find(u8, frame, field) != null);
    }
}

test "user profile protects startup ValueNotify greetings and cached names even with unknown history" {
    const Peer = struct {
        greeted: bool = false,

        fn exchange(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, frame, "ID: OnInitialize\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValueNotify: \\![raise,OnGreeting]\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnGreeting\r\n") != null) {
                self.greeted = true;
                return "SHIORI/3.0 200 OK\r\nValue: Hello CachedName\r\n\r\n";
            }
            if (std.mem.find(u8, frame, "ID: username\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: CachedName\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    for ([_]enum { authorized, revoked, unavailable, fresh }{ .authorized, .revoked, .unavailable, .fresh }) |grant_history| {
        var pool = Arena.init(std.testing.allocator);
        defer pool.deinit();
        const a = pool.allocator();
        var fixture: ExplorerTest = undefined;
        try fixture.init(a, tmp.dir);
        defer fixture.deinit();
        var peer: Peer = .{};
        const s = &fixture.session;
        s.client.context = &peer;
        s.client.call = Peer.exchange;
        s.stage.info.others = &.{"Listener\x010\x011"};
        const config = &fixture.bridge.config;
        const owner = try profile_data.Owner.current(std.testing.io, &fixture.ghost);
        switch (grant_history) {
            .authorized => config.personal.user_info = .{ .owner = owner, .info = .{ .nickname = "CachedName" } },
            .revoked => config.personal.user_info = .{ .owner = owner },
            .unavailable => config.preferences_unavailable = true,
            .fresh => {},
        }
        config.* = try relay.decode(relay.Config, a, try relay.encode(a, config.*));
        try s.startup();
        try std.testing.expect(peer.greeted);
        const outbox = try fixture.bridge.poll(a);
        if (grant_history == .fresh) {
            try std.testing.expect(std.mem.find(u8, outbox, "Hello CachedName") != null);
            try std.testing.expectEqualStrings("\"CachedName\"", fixture.bridge.public_username_json);
        } else {
            try std.testing.expect(std.mem.find(u8, outbox, "Hello CachedName") == null);
            try std.testing.expectEqualStrings("", fixture.bridge.public_username_json);
            if (grant_history != .authorized) try std.testing.expectEqualStrings("", s.username);
        }
    }
}

test "live roster publishes reloaded public usernames in UTF-8 and withdraws a missing resource" {
    const Engine = struct {
        value: Bytes = "First",

        fn exchange(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (self.value.len != 0 and std.mem.find(u8, frame, "ID: username\r\n") != null)
                return a.print("SHIORI/3.0 200 OK\r\nCharset: CP932\r\nValue: {s}\r\n\r\n", .{self.value});
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var engine: Engine = .{};
    const s = &fixture.session;
    s.client = .{ .charset = "CP932", .context = &engine, .call = Engine.exchange };
    try s.startup();
    try std.testing.expectEqualStrings("\"First\"", fixture.bridge.public_username_json);
    _ = try fixture.bridge.poll(a);
    for ([_]Bytes{ "Second", "\x95\x5c", "" }, [_]Bytes{ "Second", "表", "" }) |wire, name| {
        engine.value = wire;
        s.exchanges_left = 128; // Each reload is a separate interpreter turn.
        try s.initializeEngine(a, true, false, relay.time(s.io));
        var lines = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
        while (lines.next()) |line| {
            const msg = try relay.decode(relay.Notice, a, line);
            if (msg.kind != .public_username) continue;
            try std.testing.expectEqualStrings(name, msg.target);
            break;
        } else return error.MissingUsernameUpdate;
    }
    const owner = try profile_data.Owner.current(std.testing.io, &fixture.ghost);
    engine.value = "Secret";
    s.exchanges_left = 128;
    try s.notice(a, .{ .kind = .user_info, .user_info = .{ .owner = owner, .info = .{ .nickname = "Private" } } });
    try s.initializeEngine(a, true, false, relay.time(s.io));
    try std.testing.expectEqualStrings("Secret", s.username);
    try std.testing.expect(std.mem.find(u8, try fixture.bridge.poll(a), "Secret") == null);
}

test "user profile notifies before username and boot, remains private on edit and clears on revoke" {
    const Capture = struct {
        notices: usize = 0,
        booted: bool = false,

        fn exchange(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, frame);
            const id = msg.get("ID") orelse "";
            if (is(id, "OnNotifyUserInfo")) {
                try std.testing.expectEqualStrings("NOTIFY", msg.method.?);
                try std.testing.expect(self.notices < 4);
                try std.testing.expectEqualStrings(([_]Bytes{ "Alice", "Bob", "", "" })[self.notices], msg.get("Reference0").?);
                try std.testing.expectEqualStrings("", msg.get("Reference1").?);
                try std.testing.expectEqualStrings(if (self.notices == 1) "2004,2,29" else "", msg.get("Reference2").?);
                try std.testing.expectEqualStrings(if (self.notices == 1) "female" else "undef", msg.get("Reference3").?);
                self.notices += 1;
                return "SHIORI/3.0 200 OK\r\nValue: ignored\r\nValueNotify: \\![raise,OnLeaked]\r\n\r\n";
            } else if (is(id, "username")) {
                try std.testing.expect(self.notices != 0);
                return if (self.notices == 1) "SHIORI/3.0 200 OK\r\nValue: Alice-san\r\n\r\n" else "SHIORI/3.0 204 No Content\r\n\r\n";
            } else if (is(id, "OnBoot")) {
                try std.testing.expectEqual(1, self.notices);
                self.booted = true;
            } else if (is(id, "OnLeaked")) return error.ProfileEscaped;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var capture: Capture = .{};
    const s = &fixture.session;
    s.client.context = &capture;
    s.client.call = Capture.exchange;
    const owner = profile_data.Owner.init((try tmp.dir.stat(std.testing.io)).inode, fixture.ghost.balloon_descriptor);
    fixture.bridge.config.personal.user_info = .{ .owner = owner, .info = .{ .nickname = "Alice" } };
    try s.startup();
    try std.testing.expect(capture.booted);
    try std.testing.expectEqualStrings("Alice-san", (try s.variables(a, false, null)).username);
    try std.testing.expectEqualStrings("", fixture.bridge.public_username_json);
    const update = relay.Notice{ .kind = .user_info, .user_info = .{ .owner = owner, .info = .{ .nickname = "Bob", .birthday = "2004-02-29", .gender = .female } } };
    _ = try s.handle(a, .{ .signal = &try relay.decode(relay.Notice, a, try relay.encode(a, update)) });
    try std.testing.expectEqualStrings("Bob", (try s.variables(a, false, null)).username);
    try std.testing.expectEqualStrings("", (try s.variables(a, true, null)).username);
    try s.play(a, .{ .id = "OnExample" }, "%username", .replace, 0);
    try std.testing.expect(s.stage.player.confidential);
    // A SHIORI can interpolate the name itself, not only via %username.
    s.stage.info.others = &.{"Other\x010\x011"};
    try s.play(a, .{ .id = "OnExample" }, "Hello Bob", .replace, 0);
    try std.testing.expect(s.talk == null);
    _ = try s.handle(a, .{ .signal = &.{ .kind = .user_info, .user_info = .{ .owner = owner } } });
    try std.testing.expectEqualStrings("", (try s.variables(a, false, null)).username);
    try std.testing.expectEqual(3, capture.notices);
    // Reloading SHIORI must not replay the original launch grant.
    try s.initializeEngine(a, true, false, relay.time(s.io));
    try std.testing.expectEqual(4, capture.notices);
    try std.testing.expectEqualStrings("", s.username);
}

test "user profile defaults share no fields and legacy grants send silent encoded sentences" {
    const Peer = struct {
        frames: std.ArrayList(Bytes) = .empty,

        fn exchange(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try self.frames.append(a, frame);
            if (std.mem.startsWith(u8, frame, "GET Sentence "))
                return "SHIORI/2.5 200 OK\r\nSentence: wrong\r\nValueNotify: \\![raise,OnLeaked]\r\n\r\n";
            if (std.mem.startsWith(u8, frame, "GET String "))
                return "SHIORI/2.5 200 OK\r\nString: \x95\x5c\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var peer: Peer = .{};
    const s = &fixture.session;
    s.client = .{ .charset = "CP932", .context = &peer, .call = Peer.exchange };
    try s.userInfo(a, null);
    try std.testing.expect(std.mem.endsWith(u8, peer.frames.items[0], "ID: OnNotifyUserInfo\r\nReference0: \r\nReference1: \r\nReference2: \r\nReference3: undef\r\n\r\n"));
    peer.frames.clearRetainingCapacity();
    s.stage.info.legacy = true;
    s.client.legacy = "2.5";
    const grant = profile_data.Grant{
        .owner = try profile_data.Owner.current(std.testing.io, &fixture.ghost),
        .info = .{ .nickname = "表", .full_name = "\u{20bb7}", .gender = .male },
    };
    try s.userInfo(a, grant);
    try std.testing.expectEqual(2, peer.frames.items.len);
    try std.testing.expect(std.mem.startsWith(u8, peer.frames.items[0], "GET Sentence SHIORI/2.5\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, peer.frames.items[0], "Event: OnNotifyUserInfo\r\nReference0: \x95\x5c\r\nReference1: \r\nReference2: \r\nReference3: male\r\n\r\n"));
    try std.testing.expect(std.mem.endsWith(u8, peer.frames.items[1], "ID: username\r\n\r\n"));
    try std.testing.expectEqualStrings("表", s.username);
    try std.testing.expect(!s.stage.player.busy);
    try std.testing.expectError(error.StaleSelection, s.userInfo(a, .{ .owner = .init(grant.owner.inode, "Other"), .info = grant.info }));
    try std.testing.expectEqual(2, peer.frames.items.len);
}

test "display menu sends manual scaling and resets only through trusted user actions" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var peer = AppearancePeer{ .turns = &.{
        .{ .id = "OnShellScaling", .refs = &.{ "137", "100", "137", "100" } },
        .{ .id = "OnShellScaling", .refs = &.{ "119", "137", "119", "137" } },
    } };
    peer.attach(s);
    try s.userControl(a, .{ .kind = .shell_scale, .number = 137 });
    const edit = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(137, edit.personal.?.shell_scale);
    const reset: t.Control = .{ .kind = .ghost_options, .value = "reset_display" };
    _ = try s.control(a, reset);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try s.userControl(a, reset);
    const request = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.reset_display, request.kind);
    try std.testing.expectEqual(137, s.stage.display.shell_scale);
    _ = try s.handle(a, .{ .signal = &.{
        .kind = .reset_display,
        .settings = .{ .shell_scale = 119 },
        .overrides = .{},
        .display_epoch = .{ .shell_scale = 1, .topmost = 1, .balloon_scale = 1 },
    } });
    try std.testing.expectEqual(119, s.stage.display.shell_scale);
    try std.testing.expectEqual(0, peer.turns.len);
    fixture.bridge.config.headless = true;
    try s.userControl(a, reset);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

fn drainDisplay(a: Allocator, session: *Session) void {
    while (session.replayDisplay(a)) {}
}

fn saveDisplayEdits(a: Allocator, fixture: *ExplorerTest, epoch: DisplayRevision) !@import("settings/personal.zig").Personal {
    const personal = @import("settings/personal.zig");
    const root = fixture.ghost.root;
    const io = std.testing.io;
    var messages = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
    while (messages.next()) |line| {
        const notice = try relay.decode(relay.Notice, a, line);
        const edit = notice.personal orelse return error.MissingEdit;
        if (personal.current(edit, notice.display_epoch.?, epoch))
            try personal.remember(io, a, root, root, edit, notice.display_revision.?);
    }
    return personal.load(io, a, root, root, fixture.session.stage.display_revision);
}

test "display menu holds later gestures through reset and preserves concurrent Ghost settings" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const root = fixture.ghost.root;
    const personal = @import("settings/personal.zig");
    try s.userControl(a, .{ .kind = .ghost_options, .value = "reset_display" });
    try s.userControl(a, .{ .kind = .shell_scale, .number = 151 });
    try s.userControl(a, .{ .kind = .balloon_scale, .number = 149 });
    try s.userControl(a, .{ .kind = .topmost });
    const request = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.reset_display, request.kind);
    try std.testing.expectEqual(0, request.display_epoch.?.shell_scale);

    // The modeless Ghost window applied a balloon override while the
    // supervisor had not yet processed the reset from its poll.
    const window: personal.DisplayEdit = .{ .values = .{ .balloon_scale = 80 }, .fields = .{ .balloon_scale = true } };
    try personal.configure(std.testing.io, a, root, root, window, null);
    _ = try s.handle(a, .{ .signal = &.{ .kind = .ghost_options, .overrides = window, .settings = .{}, .display_epoch = window.advance(.{}) } });
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    const reset: personal.DisplayEdit = .{ .fields = .{ .topmost = true, .shell_scale = true } };
    try personal.configure(std.testing.io, a, root, root, reset, null);
    const epoch = reset.advance(window.advance(.{}));
    _ = try s.handle(a, .{ .signal = &.{
        .kind = .reset_display,
        .settings = .{ .shell_scale = 119, .topmost = true },
        .overrides = reset,
        .display_epoch = epoch,
    } });
    drainDisplay(a, s);
    try std.testing.expectEqual(151, s.stage.display.shell_scale);
    try std.testing.expect(!s.stage.display.topmost);
    try std.testing.expectEqual(80, s.stage.display.balloon_scale);
    const saved = try saveDisplayEdits(a, &fixture, epoch);
    try std.testing.expectEqual(151, saved.shell_scale);
    try std.testing.expectEqual(false, saved.topmost);
    try std.testing.expectEqual(80, saved.overrides().balloon_scale);
}

test "display menu duplicate resets keep their original field order across a modeless Apply" {
    const personal = @import("settings/personal.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const reset: t.Control = .{ .kind = .ghost_options, .value = "reset_display" };
    try s.userControl(a, reset);
    try s.userControl(a, .{ .kind = .shell_scale, .number = 151 });
    try s.userControl(a, reset);
    try s.userControl(a, .{ .kind = .topmost });
    _ = try fixture.bridge.poll(a);
    const root = fixture.ghost.root;
    const window: personal.DisplayEdit = .{ .values = .{ .balloon_scale = 80 }, .fields = .{ .balloon_scale = true } };
    try personal.configure(std.testing.io, a, root, root, window, null);
    _ = try s.handle(a, .{ .signal = &.{ .kind = .ghost_options, .overrides = window, .settings = .{}, .display_epoch = window.advance(.{}) } });
    const applied: personal.DisplayEdit = .{ .fields = .{ .topmost = true, .shell_scale = true } };
    const first = applied.advance(window.advance(.{}));
    _ = try s.handle(a, .{ .signal = &.{ .kind = .reset_display, .overrides = applied, .settings = .{}, .display_epoch = first } });
    drainDisplay(a, s);
    var lines = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
    const scale = try relay.decode(relay.Notice, a, lines.next() orelse return error.MissingEdit);
    try personal.remember(std.testing.io, a, root, root, scale.personal.?, scale.display_revision.?);
    const again = try relay.decode(relay.Notice, a, lines.next() orelse return error.MissingReset);
    try std.testing.expectEqual(.reset_display, again.kind);
    try std.testing.expectEqual(0, again.display_epoch.?.balloon_scale);
    try std.testing.expectEqual(1, again.display_epoch.?.shell_scale);
    try std.testing.expectEqual(1, again.display_epoch.?.topmost);
    try personal.configure(std.testing.io, a, root, root, applied, null);
    const second = applied.advance(first);
    _ = try s.handle(a, .{ .signal = &.{ .kind = .reset_display, .overrides = applied, .settings = .{}, .display_epoch = second } });
    drainDisplay(a, s);
    const saved = try saveDisplayEdits(a, &fixture, second);
    try std.testing.expectEqual(80, saved.overrides().balloon_scale);
    try std.testing.expectEqual(null, saved.shell_scale);
    try std.testing.expectEqual(true, saved.topmost);
}

test "display menu full gesture queue respects preempting Settings and persists the final scale" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const b = &fixture.bridge;
    var jobs: [128]relay.Job = undefined;
    b.jobs = .initBuffer(&jobs);
    defer b.finish();
    try s.userControl(a, .{ .kind = .ghost_options, .value = "reset_display" });
    try b.post(.{ .input = .{ .kind = .tick }, .control = .{ .kind = .balloon_scale, .number = 133 } });
    for (1..jobs.len) |i| {
        try b.post(.{ .input = .{ .kind = .tick }, .control = .{ .kind = .shell_scale, .number = @intCast(101 + i) } });
    }
    try drainGestures(a, s);
    const request = try relay.decode(relay.Notice, a, try b.poll(a));
    try std.testing.expectEqual(.reset_display, request.kind);
    const display: @import("settings/personal.zig").DisplayEdit = .{};
    const epoch = display.advance(.{});
    _ = try s.handle(a, .{ .signal = &.{ .kind = .reset_display, .overrides = display, .settings = b.config.settings, .display_epoch = epoch } });
    try std.testing.expectEqualStrings("", try b.poll(a));
    var defaults = b.config.settings;
    defaults.language = lang.currentCode();
    defaults.balloon_scale = 94;
    defaults.display_revision.balloon_scale = 1;
    b.queueSettings(.{ .settings = defaults });
    try std.testing.expect(!s.replayDisplay(a));
    try s.applySettings(a, (b.next() orelse return error.MissingSettings).settings);
    drainDisplay(a, s);
    const saved = try saveDisplayEdits(a, &fixture, epoch);
    try std.testing.expectEqual(228, saved.shell_scale);
    try std.testing.expectEqual(null, saved.balloon_scale);
    try std.testing.expectEqual(94, s.stage.display.balloon_scale);
}

test "display menu failed reset releases later gestures against the unchanged epoch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    try s.userControl(a, .{ .kind = .ghost_options, .value = "reset_display" });
    try s.userControl(a, .{ .kind = .shell_scale, .number = 169 });
    _ = try fixture.bridge.poll(a);
    _ = try s.handle(a, .{ .signal = &.{ .kind = .reset_display } });
    drainDisplay(a, s);
    const saved = try saveDisplayEdits(a, &fixture, .{});
    try std.testing.expectEqual(169, saved.shell_scale);
    try std.testing.expectEqual(169, s.stage.display.shell_scale);

    // Passive mode still permits display settings, even if it started
    // while the first reset awaited acknowledgement.
    for (0..2) |_| try s.userControl(a, .{ .kind = .ghost_options, .value = "reset_display" });
    _ = try fixture.bridge.poll(a);
    s.setDialogueMode(.passive, 0);
    try s.notice(a, .{ .kind = .reset_display });
    drainDisplay(a, s);
    const queued = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.reset_display, queued.kind);
    try s.notice(a, .{ .kind = .reset_display, .overrides = .{}, .settings = .{ .shell_scale = 119 }, .display_epoch = .{ .shell_scale = 1 } });
    try std.testing.expectEqual(119, s.stage.display.shell_scale);
    try std.testing.expectEqual(.passive, s.stage.player.dialogue_mode);
}

test "display menu acknowledges committed reset despite malformed scaling response and persists later edits" {
    for ([_]Bytes{
        "GET SHIORI/3.0\r\nID: not-a-response\r\n\r\n",
        "SHIORI/3.0 200 OK\r\nValue: hello\r\nAge: bad\r\n\r\n",
        "SHIORI/3.0 200 OK\r\nValue: hello\r\nReference65536: bad\r\n\r\n",
    }) |reply| try rejectedDisplayReply(reply);
}

fn rejectedDisplayReply(reply: Bytes) !void {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    try s.userControl(a, .{ .kind = .shell_scale, .number = 137 });
    try std.testing.expectEqual(137, (try saveDisplayEdits(a, &fixture, .{})).shell_scale);
    try s.userControl(a, .{ .kind = .ghost_options, .value = "reset_display" });
    _ = try fixture.bridge.poll(a);
    const root = fixture.ghost.root;
    const personal = @import("settings/personal.zig");
    const display: personal.DisplayEdit = .{};
    try personal.configure(std.testing.io, a, root, root, display, null);
    const Peer = struct {
        response: Bytes,
        rejected: bool = false,
        balloon: bool = false,

        fn call(ctx: *anyopaque, _: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (!self.rejected and std.mem.find(u8, raw, "ID: OnShellScaling\r\n") != null) {
                self.rejected = true;
                return self.response;
            }
            if (std.mem.find(u8, raw, "ID: OnBalloonScaling\r\n") != null) self.balloon = true;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var peer: Peer = .{ .response = reply };
    s.client.context = &peer;
    s.client.call = Peer.call;
    const epoch = display.advance(.{});
    _ = try s.handle(a, .{ .signal = &.{ .kind = .reset_display, .settings = .{ .shell_scale = 119, .balloon_scale = 95 }, .overrides = display, .display_epoch = epoch } });
    try std.testing.expect(peer.rejected and peer.balloon);
    try std.testing.expectEqual(119, s.stage.display.shell_scale);
    try s.userControl(a, .{ .kind = .shell_scale, .number = 157 });
    try s.userControl(a, .{ .kind = .topmost });
    const saved = try saveDisplayEdits(a, &fixture, epoch);
    try std.testing.expectEqual(157, saved.shell_scale);
    try std.testing.expectEqual(true, saved.topmost);
}
test "resident Ghost options pin only selected fields and reset to current and future defaults" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const bridge = &fixture.bridge;
    const session = &fixture.session;
    const stage = &session.stage;
    var jobs: [2]relay.Job = undefined;
    bridge.jobs = .initBuffer(&jobs);
    defer bridge.finish();

    try session.userControl(a, .{ .kind = .ghost_options });
    try std.testing.expectEqual(.open_ghost_options, (try relay.decode(relay.Notice, a, try bridge.poll(a))).kind);
    try session.userControl(a, .{ .kind = .shell_scale, .number = 125 });
    try stage.publish(&session.properties, null, 0, &.{});
    var initial = bridge.take() orelse return error.MissingFrame;
    defer initial.memory.deinit();
    try std.testing.expectEqual(125, initial.scene.shell_scale);

    var defaults = bridge.config.settings;
    defaults.language = lang.currentCode();
    defaults.ghost_menu = false;
    _ = try session.handle(a, .{ .signal = &.{
        .kind = .ghost_options,
        .settings = defaults,
        .overrides = .{ .values = .{ .topmost = false, .balloon_scale = 75 }, .fields = .{ .topmost = true, .balloon_scale = true } },
        .display_epoch = .{ .topmost = 1, .balloon_scale = 1 },
    } });
    try stage.publish(&session.properties, null, 0, &.{});
    var pinned = bridge.take() orelse return error.MissingFrame;
    defer pinned.memory.deinit();
    try std.testing.expectEqual(125, pinned.scene.shell_scale);
    try std.testing.expectEqual(75, pinned.scene.balloon_scale);
    try std.testing.expect(stage.ghost_menu);

    // A queued adjustment of the pinned field survives the new defaults.
    // A queued quick adjustment to the inherited field is superseded.
    try bridge.post(.{ .input = .{ .kind = .tick }, .control = .{ .kind = .shell_scale, .number = 150 } });
    try bridge.post(.{ .input = .{ .kind = .tick }, .control = .{ .kind = .balloon_scale, .number = 90 } });
    defaults.topmost = true;
    defaults.shell_scale = 110;
    defaults.balloon_scale = 130;
    defaults.display_revision = .{ .topmost = 1, .shell_scale = 1, .balloon_scale = 1 };
    bridge.queueSettings(.{ .settings = defaults });
    try session.applySettings(a, (bridge.next() orelse return error.MissingSettings).settings);
    try std.testing.expect(!stage.display.topmost);
    try std.testing.expectEqual(75, stage.display.balloon_scale);
    try drainGestures(a, session);
    try std.testing.expectEqual(110, stage.display.shell_scale);
    try std.testing.expectEqual(90, stage.display.balloon_scale);
    // The controller can distinguish a menu choice still in flight at Apply.
    var outbox = std.mem.tokenizeScalar(u8, try bridge.poll(a), '\n');
    const stale = try relay.decode(relay.Notice, a, outbox.next().?);
    try std.testing.expectEqual(125, stale.personal.?.shell_scale);
    try std.testing.expectEqual(0, stale.display_epoch.?.shell_scale);
    const edit = try relay.decode(relay.Notice, a, outbox.next().?);
    try std.testing.expectEqual(90, edit.personal.?.balloon_scale);
    try std.testing.expectEqual(1, edit.display_revision.?.balloon_scale);
    try std.testing.expectEqual(1, edit.display_epoch.?.balloon_scale);
    try std.testing.expectEqual(0, edit.display_epoch.?.shell_scale);
    try std.testing.expect(outbox.next() == null);

    _ = try session.handle(a, .{ .signal = &.{ .kind = .ghost_options, .settings = defaults, .overrides = .{}, .display_epoch = .{ .topmost = 2, .balloon_scale = 2, .shell_scale = 1 } } });
    try std.testing.expect(stage.display.topmost);
    try std.testing.expectEqual(130, stage.display.balloon_scale);
    try bridge.post(.{ .input = .{ .kind = .tick }, .control = .{ .kind = .balloon_scale, .number = 90 } });
    defaults.topmost = false;
    defaults.balloon_scale = 105;
    defaults.display_revision = .{ .topmost = 2, .shell_scale = 1, .balloon_scale = 2 };
    bridge.queueSettings(.{ .settings = defaults });
    try session.applySettings(a, (bridge.next() orelse return error.MissingSettings).settings);
    try drainGestures(a, session);
    try std.testing.expect(!stage.display.topmost);
    try std.testing.expectEqual(105, stage.display.balloon_scale);
    bridge.config.headless = true;
    try session.userControl(a, .{ .kind = .ghost_options });
    try std.testing.expectEqualStrings("", try bridge.poll(a));
}

test "native wardrobe selections expire on Shell descriptor, path or checkmark changes" {
    const Desktop = @import("desktop.zig").Desktop;
    const Popup = struct {
        fn firstDress(s: *Session, ui: *Desktop) !menu.Row {
            try s.stage.publish(&s.properties, .{}, 0, &.{});
            const update = try Desktop.update(ui, .{ .kind = .tick, .area = .{ .w = 1024, .h = 768 } });
            const popup = update.popup orelse return error.MissingMenu;
            var rows: menu.Rows = undefined;
            for (popup.root(&rows).rows) |row| {
                if (row.action.kind == .dress) return row.submenu.?.at(0);
            }
            return error.MissingDress;
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var jobs: [2]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    defer fixture.bridge.finish();
    var ui = Desktop.init(&fixture.bridge, .{ .name = "Test", .path = fixture.ghost.root });
    defer ui.deinit();

    const old = try Popup.firstDress(s, &ui);
    try std.testing.expectEqualStrings("Red", old.label);
    try fixture.bridge.post(.{ .input = .{ .kind = .tick }, .control = old.action });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "descript.txt", .data = "charset,UTF-8\nsakura.bindgroup4.name,Hat,Blue\nchar42.bindgroup4.name,Cap,Green\n" });
    try s.stage.start("\\![reload,descript,shell]", false, 0);
    try s.advance(0);
    _ = try fixture.bridge.poll(a);
    const current = try Popup.firstDress(s, &ui);
    try std.testing.expectEqualStrings("Blue", current.label);
    try drainGestures(a, s);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));

    var other = current.action;
    other.value = "/another/shell";
    try s.gesture(a, .{ .input = .{ .kind = .tick }, .control = other });
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    const click = relay.Gesture{ .input = .{ .kind = .tick }, .control = current.action };
    try s.gesture(a, click);
    const edit = (try explorerEdit(a, &fixture.bridge)).dress;
    try std.testing.expectEqualStrings("Blue", edit.name);
    try std.testing.expect(edit.selected);
    try s.gesture(a, click);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try std.testing.expect((try Popup.firstDress(s, &ui)).checked);
}

test "resident Explorer rejects stale dress rows and non-path shell selectors, including after a silent bind" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const before = try fixture.run(a, .{ .kind = .query });
    const toggle: explorer.Command = .{ .kind = .dress, .shell = fixture.ghost.shell, .scope = 42, .id = 4, .enabled = false };
    try std.testing.expectError(error.StaleSelection, fixture.run(a, .{ .kind = .shell, .path = "Day" }));
    try std.testing.expectError(error.StaleSelection, fixture.run(a, .{ .kind = .dress, .shell = "old", .scope = 42, .id = 4 }));
    try std.testing.expectEqualStrings("", try fixture.run(a, toggle));
    try std.testing.expectError(error.StaleSelection, fixture.run(a, toggle));
    const current = try relay.decode(explorer.State, a, try fixture.run(a, .{ .kind = .query }));
    try std.testing.expectEqualStrings(fixture.ghost.shell, current.shell);
    try std.testing.expectEqual(2, current.dress.len);
    try std.testing.expect(!current.dress[0].enabled and current.dress[1].enabled);
    try std.testing.expectEqual(42, current.dress[1].scope);
    try std.testing.expectEqualStrings("Green", current.dress[1].name);
    const prior = try relay.decode(explorer.State, a, before);
    try std.testing.expect(!prior.dress[1].enabled);
    const edit = try explorerEdit(a, &fixture.bridge);
    try std.testing.expectEqualStrings("Green", edit.dress.name);

    const silent: t.Control = .{ .kind = .bind, .scope = 42, .args = &.{ "bind-noevent", "Cap", "Green", "0" } };
    _ = try session.control(a, silent);
    try std.testing.expectEqual(.explorer_changed, (try relay.decode(relay.Notice, a, try fixture.bridge.poll(a))).kind);
    _ = try session.control(a, silent);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    _ = try session.control(a, .{ .kind = .explorer, .scope = 42, .value = "calendar" });
    const notice = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.open_calendar, notice.kind);
    try std.testing.expectEqual(42, notice.scope);
    fixture.bridge.config.headless = true;
    _ = try session.control(a, .{ .kind = .explorer });
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "asset export accepts only committed managed directory paths and never revives requests after a cache switch" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    s.plugins.developer = true;
    const root = fixture.ghost.root;
    const gesture = drops.newGesture();
    for ([_]t.Input{
        .{ .kind = .drop, .text = root, .drop_kind = .text },
        .{ .kind = .drop, .text = root, .drop_kind = .objects, .key = "::{virtual}" },
        .{ .kind = .drop, .text = root, .drop_kind = .archives },
        .{ .kind = .drop, .text = try std.mem.join(a, "\x01", &.{ root, root }) },
        .{ .kind = .drop, .text = root, .drop_enter = true, .drop_id = gesture },
    }) |input| {
        try s.gesture(a, .{ .input = input });
        try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    }
    try s.gesture(a, .{ .input = .{ .kind = .drop, .text = root, .drop_id = gesture } });
    const notice = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.asset_request, notice.kind);
    try std.testing.expectEqualStrings(root, (try relay.decode(assets.Request, a, notice.target)).dropped);
    try s.close(a, .{ .kind = .switch_ghost, .cache_enabled = true, .destination = .{ .name = "Next", .sakura = "Next", .path = "/next" } });
    try std.testing.expect(!s.parking);
}

test "asset commands need local developer mode and synchronous export waits only for its own confirmation" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const stage = &s.stage;
    const script = "\\![execute,createnar]\\![execute,createupdatedata]\\![execute,dumpsurface,pics,0,1]";
    try stage.start(script, false, 0);
    try s.advance(0);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    s.plugins.developer = true;
    try stage.start(script, true, 0);
    try s.advance(0);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try stage.start("\\![execute,dumpsurface,pics,42,\"0-4,!2\"]after", false, 0);
    try s.advance(0);
    const msg = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    const req = try relay.decode(assets.Request, a, msg.target);
    try std.testing.expectEqualStrings("0-4,!2", req.dump.selector);
    try std.testing.expectEqual(42, req.dump.scope);
    try std.testing.expect(stage.player.busy);
    try std.testing.expectEqualStrings("", (try stage.player.actors(a))[0].text);
    try s.notice(a, .{ .kind = .asset_done, .scope = msg.scope });
    try s.advance(relay.time(s.io));
    try std.testing.expectEqualStrings("after", (try stage.player.actors(a))[0].text);
    try stage.start("\\![execute,createnar]continued", false, 0);
    try s.advance(0);
    const nar_msg = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try stage.start("interrupted", false, 0);
    try std.testing.expectError(error.StaleSelection, s.notice(a, .{ .kind = .asset_ready, .scope = nar_msg.scope }));
    try s.advance(0);
    try std.testing.expectEqualStrings("interrupted", (try stage.player.actors(a))[0].text);
}

test "asset async dump continues and owns the count callback after the original script is released" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    s.plugins.developer = true;
    try s.stage.start("\\![execute,dumpsurface,pics,0,,,OnSaved,1]done", false, 0);
    try s.advance(0);
    try std.testing.expectEqualStrings("done", (try s.stage.player.actors(a))[0].text);
    const msg = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    const req = try relay.decode(assets.Request, a, msg.target);
    try std.testing.expect(req.dump.zero);
    try std.testing.expectEqualStrings("surface", req.dump.prefix);
    var called = false;
    s.client.context = &called;
    s.client.call = struct {
        fn receive(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            try std.testing.expect(std.mem.find(u8, frame, "ID: OnSaved\r\n") != null);
            try std.testing.expect(std.mem.find(u8, frame, "Reference0: 0\r\n") != null);
            const seen: *bool = @ptrCast(ctx);
            seen.* = true;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    }.receive;
    try s.notice(a, .{ .kind = .asset_ready, .scope = msg.scope });
    try s.notice(a, .{ .kind = .asset_done, .scope = msg.scope, .target = "0" });
    try std.testing.expect(called);
}

test "asset rejected dumps complete once with zero without releasing another request's slot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var failures: usize = 0;
    s.client.context = &failures;
    s.client.call = struct {
        fn receive(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            try std.testing.expect(std.mem.find(u8, frame, "ID: OnSaved\r\n") != null);
            try std.testing.expect(std.mem.find(u8, frame, "Reference0: 0\r\n") != null);
            const count: *usize = @ptrCast(@alignCast(ctx));
            count.* += 1;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    }.receive;
    const save = "\\![execute,dumpsurface,pics,0,1,,OnSaved]";
    try s.stage.start(save, true, 0);
    try s.advance(0);
    try std.testing.expectEqual(0, failures);
    try s.stage.start(save, false, 0);
    try s.advance(0);
    try std.testing.expectEqual(1, failures);
    s.plugins.developer = true;
    try s.stage.start("\\![execute,dumpsurface,../outside,0,1,,OnSaved]\\![execute,dumpsurface,pics,0,1,../file,OnSaved]", false, 0);
    try s.advance(0);
    try std.testing.expectEqual(3, failures);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    const requests: [9][save.len]u8 = @splat(save.*);
    try s.stage.start(std.mem.asBytes(&requests) ++ "continued", false, 0);
    try s.advance(0);
    try std.testing.expectEqual(4, failures);
    try std.testing.expectEqualStrings("continued", (try s.stage.player.actors(a))[0].text);
    var submitted = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
    while (submitted.next()) |line| {
        const item = try relay.decode(relay.Notice, a, line);
        try s.notice(a, .{ .kind = .asset_done, .scope = item.scope, .target = "0" });
    }
    try std.testing.expectEqual(12, failures);
}

fn explorerEdit(a: Allocator, bridge: *relay.Bridge) !Change {
    var packets = std.mem.tokenizeScalar(u8, try bridge.poll(a), '\n');
    try std.testing.expectEqual(.explorer_changed, (try relay.decode(relay.Notice, a, packets.next() orelse return error.MissingInvalidation)).kind);
    var choice = try relay.decode(relay.Notice, a, packets.next() orelse return error.MissingChoice);
    if (choice.kind == .used) choice = try relay.decode(relay.Notice, a, packets.next() orelse return error.MissingChoice);
    try std.testing.expect(packets.next() == null);
    return choice.personal orelse error.MissingChoice;
}

test "resident Explorer rejects a pre-reinstall dress row even if the replacement reused all its keys" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const prior = try relay.decode(explorer.State, a, try fixture.run(a, .{ .kind = .query }));
    const stage = &fixture.session.stage;
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "descript.txt", .data = "charset,UTF-8\nsakura.bindgroup4.name,Hat,Blue\n" });
    try stage.changeShell(a, stage.info.shell, 0);
    var toggle: explorer.Command = .{ .kind = .dress, .shell = prior.shell, .scope = 0, .id = 4, .enabled = false, .revision = prior.revision };
    try std.testing.expectError(error.StaleSelection, fixture.run(a, toggle));
    const current = try relay.decode(explorer.State, a, try fixture.run(a, .{ .kind = .query }));
    try std.testing.expectEqualStrings("Blue", current.dress[0].name);
    toggle.revision = current.revision;
    try std.testing.expectEqualStrings("", try fixture.run(a, toggle));
    const changed = try relay.decode(explorer.State, a, try fixture.run(a, .{ .kind = .query }));
    try std.testing.expect(changed.dress[0].enabled);
}

test "headless startup notifies installed font families once before boot" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    var fixture: ExplorerTest = undefined;
    try fixture.init(pool.allocator(), tmp.dir);
    defer fixture.deinit();
    const Capture = struct {
        notified: bool = false,
        booted: bool = false,

        fn exchange(ctx: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const msg = try @import("protocol.zig").parse(a, frame);
            const id = msg.get("ID") orelse "";
            if (is(id, "OnNotifyFontInfo")) {
                try std.testing.expect(!self.booted and !self.notified);
                try std.testing.expectEqualStrings("NOTIFY", msg.method.?);
                const first = msg.get("Reference0") orelse return error.MissingFontName;
                try std.testing.expect(first.len > 0);
                self.notified = true;
            }
            if (is(id, "OnBoot")) self.booted = true;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var capture: Capture = .{};
    fixture.bridge.config.headless = true;
    fixture.session.client.context = &capture;
    fixture.session.client.call = Capture.exchange;
    try fixture.session.startup();
    try fixture.session.advance(relay.time(std.testing.io));
    try std.testing.expect(capture.booted);
    if (!capture.notified) {
        var face = @import("balloon/font.zig").Face.init(pool.allocator(), .{}) catch |err| switch (@as(anyerror, err)) {
            error.FileNotFound, error.FontUnavailable, error.DeviceContextFailed => return error.SkipZigTest,
            else => return err,
        };
        defer face.deinit();
        try std.testing.expect(capture.notified);
    }
}

test "desktop lifecycle sends startup status before boot, and cancels pending native events on close" {
    const Recorder = struct {
        stage: enum { new, initialized, online, booted, suspended } = .new,

        fn exchange(ctx: *anyopaque, _: Allocator, request: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, request, "ID: OnInitialize\r\n") != null) self.stage = .initialized;
            if (std.mem.find(u8, request, "ID: OnNetworkStatusChange\r\n") != null) {
                try std.testing.expect(self.stage == .initialized);
                try std.testing.expect(std.mem.startsWith(u8, request, "NOTIFY SHIORI/3.0\r\n"));
                self.stage = .online;
            }
            if (std.mem.find(u8, request, "ID: OnBoot\r\n") != null) {
                try std.testing.expect(self.stage == .online);
                self.stage = .booted;
            }
            if (std.mem.find(u8, request, "ID: OnSysSuspend\r\n") != null) {
                try std.testing.expect(self.stage == .booted);
                try std.testing.expect(std.mem.startsWith(u8, request, "NOTIFY SHIORI/3.0\r\n"));
                self.stage = .suspended;
            }
            if (std.mem.find(u8, request, "ID: OnSysResume\r\n") != null) return error.LateResume;
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    const session = &fixture.session;
    session.client = .{ .context = &recorder, .call = Recorder.exchange, .charset = "UTF-8" };
    try session.startup();
    session.offscreen = true;
    try session.gesture(a, .{ .input = .{ .kind = .tick }, .os_event = &.{ .change = .system_suspend } });
    session.close_by = 1;
    try session.gesture(a, .{ .input = .{ .kind = .tick }, .os_event = &.{ .change = .{ .resume_from_sleep = .normal } } });
    try std.testing.expect(recorder.stage == .suspended and session.offscreen);
}

test "desktop lifecycle preserves both screensaver events on a CP932 SHIORI 2.3 wire" {
    const Recorder = struct {
        started: bool = false,
        ended: bool = false,

        fn exchange(ctx: *anyopaque, _: Allocator, request: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try std.testing.expect(std.mem.startsWith(u8, request, "GET Sentence SHIORI/2.3\r\n"));
            try std.testing.expect(std.mem.find(u8, request, "Reference0: stars\r\nReference1: \r\nReference2: 60\r\n") != null);
            if (std.mem.find(u8, request, "Event: OnScreenSaverStart\r\n") != null) self.started = true;
            if (std.mem.find(u8, request, "Event: OnScreenSaverEnd\r\n") != null) self.ended = self.started;
            return "SHIORI/2.3 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var recorder: Recorder = .{};
    const session = &fixture.session;
    session.client = .{ .context = &recorder, .call = Recorder.exchange, .charset = "CP932", .legacy = "2.3" };
    for ([_]bool{ true, false }) |active| {
        try session.gesture(a, .{ .input = .{ .kind = .tick }, .os_event = &.{
            .change = .{ .saver = .{ .active = active, .name = "stars", .path = "C:\\\u{10000}\\stars.scr", .seconds = 60 } },
        } });
    }
    try std.testing.expect(recorder.ended);
}

test "recent menu Ghost UUID survives an inventory refresh and invalidates an old call" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const file = "ghost/other/ghost/master/descript.txt";
    try tmp.dir.createDirPath(io, "ghost/other/ghost/master");
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "name,Pair\nuuid_base,original\n" });
    const inventory = try library.inventory(io, a, fixture.ghost.root);
    const snapshot = try relay.decode(t.Inventory, a, try relay.encode(a, inventory));
    try s.stage.refresh(&snapshot, .{ .items = &.{} });
    _ = try s.properties.activity.use(s.gpa, .ghost, .{ .pack = inventory.ghosts[0] });
    try s.stage.publish(&s.properties, .{}, 0, &.{});
    var frame = fixture.bridge.take() orelse return error.MissingPopup;
    defer frame.memory.deinit();
    const entry = frame.recent.ghost[0];
    const cmd = t.Control{ .kind = .call_ghost, .value = entry.path, .recent = entry.key };
    try s.userControl(a, cmd);
    const notice = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.call_ghost, notice.kind);
    try std.testing.expect(notice.recent.?.package_uuid != null);
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "name,Pair\nuuid_base,replacement\n" });
    try s.userControl(a, cmd);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
}

test "recent menu selection survives snapshot retirement but not package removal or a changed plugin ID" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const bridge = &fixture.bridge;
    var slots: [4]relay.Job = undefined;
    bridge.jobs = .initBuffer(&slots);
    for ([_]Bytes{ "balloon/cloud", "plugin/a", "headline/a" }) |dir| try tmp.dir.createDirPath(io, dir);
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/cloud/descript.txt", .data = "name,Cloud\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/a/descript.txt", .data = "name,Clock\nid,C1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "headline/a/descript.txt", .data = "name,News\n" });
    try s.stage.refresh(null, .{ .items = &.{} });
    const cloud = try tmp.dir.realPathFileAlloc(io, "balloon/cloud", a);
    const clock = try tmp.dir.realPathFileAlloc(io, "plugin/a", a);
    const log = &s.properties.activity;
    _ = try log.use(s.gpa, .balloon, .{ .pack = s.stage.info.balloons[0] });
    _ = try log.use(s.gpa, .plugin, .{ .pack = s.stage.info.plugins[0], .id = "C1" });
    _ = try log.use(s.gpa, .headline, .{ .pack = s.stage.info.headlines[0] });
    try s.stage.publish(&s.properties, .{}, 0, &.{});
    var frame = bridge.take() orelse return error.MissingPopup;
    try s.stage.refresh(null, .{ .items = &.{} });
    try std.testing.expectEqualStrings("", try bridge.poll(a));
    const selected = frame.recent.plugin[0];
    const plugin = t.Control{ .kind = .recent_plugin, .value = selected.path, .recent = selected.key };
    try std.testing.expectError(error.NativeMenuOnly, s.control(a, plugin));
    try bridge.post(.{ .input = .{ .kind = .tick }, .control = plugin });
    const balloon = frame.recent.balloon[0];
    const choose = t.Control{ .kind = .balloon, .value = cloud, .recent = try balloon.key.copy(a) };
    const sensor = frame.recent.headline[0];
    const read = t.Control{ .kind = .recent_headline, .value = try a.dupe(u8, sensor.path), .recent = try sensor.key.copy(a) };
    frame.memory.deinit();
    try drainGestures(a, s);
    const request = try relay.decode(relay.Notice, a, try bridge.poll(a));
    try std.testing.expectEqual(.recent_plugin, request.kind);
    try std.testing.expectEqualStrings("C1", request.recent.?.id);
    try std.testing.expectEqualStrings(clock, request.target);
    try std.testing.expectEqual(0, s.plugins.instances.count());
    try s.userControl(a, read);
    try std.testing.expectEqual(.recent_headline, (try relay.decode(relay.Notice, a, try bridge.poll(a))).kind);
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/a/descript.txt", .data = "name,Clock\nid,C2\n" });
    try s.userControl(a, .{ .kind = .recent_plugin, .value = clock, .recent = request.recent });
    try tmp.dir.deleteFile(io, "headline/a/descript.txt");
    try s.userControl(a, read);
    try std.testing.expectEqualStrings("", try bridge.poll(a));
    try s.userControl(a, choose);
    try std.testing.expectEqualStrings(cloud, s.stage.info.balloon.path);
    _ = try bridge.poll(a);
    try tmp.dir.deleteFile(io, "balloon/cloud/descript.txt");
    try s.userControl(a, choose);
    try std.testing.expectEqualStrings("", try bridge.poll(a));
}

test "resident Explorer reservations cover boot, popup and script choices until replaced or released" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    try tmp.dir.createDirPath(io, "shell/night");
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/night/descript.txt", .data = "name,Night\n" });
    try tmp.dir.createDirPath(io, "balloon/cloud");
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/cloud/descript.txt", .data = "name,Cloud\n" });
    const night = try tmp.dir.realPathFileAlloc(io, "shell/night", a);
    const cloud = try tmp.dir.realPathFileAlloc(io, "balloon/cloud", a);
    fixture.bridge.config.reserved_packages = &.{night};
    try session.stage.refresh(null, .{ .items = &.{} });
    try session.startup();
    try std.testing.expect(!try session.control(a, .{ .kind = .shell, .value = "Night" }));
    try std.testing.expectEqualStrings(fixture.ghost.shell, session.stage.info.shell.path);
    try std.testing.expectError(error.PackageInUse, fixture.run(a, .{ .kind = .shell, .path = night }));

    // A failed replacement must not release the boot reservation.
    try std.testing.expectError(error.PackageInUse, fixture.run(a, .{ .kind = .reserve, .paths = &.{ cloud, fixture.ghost.shell } }));
    try session.userControl(a, .{ .kind = .shell, .value = night });
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    const input = try a.dupe(u8, cloud);
    _ = try fixture.run(a, .{ .kind = .reserve, .paths = &.{input} });
    @memset(input, 'x');
    try std.testing.expect(try session.control(a, .{ .kind = .shell, .value = "Night" }));
    try std.testing.expectEqualStrings(night, session.stage.info.shell.path);
    _ = try fixture.bridge.poll(a);
    try session.gesture(a, .{ .input = .{ .kind = .tick }, .control = .{ .kind = .balloon, .value = cloud } });
    try std.testing.expect(!try session.control(a, .{ .kind = .balloon, .value = "Cloud" }));
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try std.testing.expectEqualStrings("", session.stage.info.balloon.path);

    var farewell: CallProbe = .{ .answer = "SHIORI/3.0 200 OK\r\nValue: Bye\\x\r\n\r\n" };
    farewell.attach(session);
    try session.close(a, .{ .kind = .switch_ghost, .destination = .{ .name = "Other", .sakura = "B", .path = "/other" } });
    try session.advance(session.stage.player.due);
    farewell.answer = "SHIORI/3.0 204 No Content\r\n\r\n";
    try std.testing.expect(session.stage.player.waiting);
    _ = try fixture.run(a, .{ .kind = .reserve });
    try session.interrupt(a);
    try std.testing.expect(try session.control(a, .{ .kind = .balloon, .value = "Cloud" }));
    try std.testing.expectEqualStrings(cloud, session.stage.info.balloon.path);
    try std.testing.expectEqualStrings("Cloud/1", try translate.expand(a, "%property[history.balloon.index(0).name]/%property[history.balloon.count]", try session.variables(a, false, null)));
    try std.testing.expectError(error.PackageInUse, fixture.run(a, .{ .kind = .reserve, .paths = &.{cloud} }));
    _ = try fixture.run(a, .{ .kind = .reserve, .paths = &.{fixture.ghost.shell} });
    session.done = true;
    try std.testing.expectError(error.GhostStopped, fixture.run(a, .{ .kind = .reserve, .paths = &.{night} }));
}

test "resident Explorer refuses a boot outfit reserved by an update" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    var fixture: ExplorerTest = undefined;
    try fixture.init(pool.allocator(), tmp.dir);
    defer fixture.deinit();
    fixture.bridge.config.reserved_packages = &.{fixture.ghost.shell};
    try std.testing.expectError(error.PackageInUse, fixture.session.startup());
}

test "resident Explorer uses exact live catalogs and replies outlive the selected outfit" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const before = try fixture.run(a, .{ .kind = .query });
    try tmp.dir.createDirPath(io, "shell/night");
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/night/descript.txt", .data = "name,Night\n" });
    try tmp.dir.createDirPath(io, "balloon/cloud");
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/cloud/descript.txt", .data = "name,Cloud\n" });
    const night = try tmp.dir.realPathFileAlloc(io, "shell/night", a);
    const cloud = try tmp.dir.realPathFileAlloc(io, "balloon/cloud", a);
    try std.testing.expectError(error.StaleSelection, fixture.run(a, .{ .kind = .shell, .path = cloud }));
    try std.testing.expectEqualStrings("", try fixture.run(a, .{ .kind = .shell, .path = night }));
    try std.testing.expectEqualStrings(night, (try explorerEdit(a, &fixture.bridge)).shell);
    try std.testing.expectError(error.StaleSelection, fixture.run(a, .{ .kind = .balloon, .path = "Cloud" }));
    try std.testing.expectEqualStrings("", try fixture.run(a, .{ .kind = .balloon, .path = cloud }));
    try std.testing.expectEqualStrings(cloud, (try explorerEdit(a, &fixture.bridge)).balloon);
    const state = try relay.decode(explorer.State, a, try fixture.run(a, .{ .kind = .query }));
    try std.testing.expectEqualStrings(night, state.shell);
    try std.testing.expectEqualStrings(cloud, state.balloon);
    try std.testing.expectEqual(0, state.dress.len);
    const prior = try relay.decode(explorer.State, a, before);
    try std.testing.expectEqualStrings("Red", prior.dress[0].name);
    try tmp.dir.deleteFile(io, "balloon/cloud/descript.txt");
    try std.testing.expectError(error.StaleSelection, fixture.run(a, .{ .kind = .balloon, .path = cloud }));
}

test "Explorer lifecycle legacy owner retains the descriptor URL for unrepresentable optional override metadata" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    fixture.session.client.charset = "Shift_JIS";
    fixture.session.client.legacy = "2.3";
    fixture.session.client.call = struct {
        fn exchange(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            try std.testing.expect(std.mem.startsWith(u8, frame, "GET String SHIORI/2.3\r\n"));
            try std.testing.expect(std.mem.find(u8, frame, "Reference2: Artist\r\n") != null);
            return "SHIORI/2.3 200 OK\r\nString: https://new.example.org/\r\n\r\n";
        }
    }.exchange;
    var refs_override = [_]?Bytes{ "balloon", "Rain", "\u{10000}", "rain", "https://example.org/" };
    const query: explorer.Command = .{ .kind = .update_query, .events = &.{.{ .id = "other_homeurl_override", .refs = &refs_override }} };
    try std.testing.expectEqualStrings("", try fixture.run(a, query));
    refs_override[2] = "Artist";
    try std.testing.expectEqualStrings("https://new.example.org/", try fixture.run(a, query));
    try std.testing.expect(!fixture.session.stage.player.busy);
}

test "script update accepts only direct local commands and treats useorigin1 as inert legacy data" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const script = "\\![updatebymyself,checkonly]\\![update,ghost+shell,testonly,recovery]\\![updateother,--plugin=Clock,--option=checkonly]";
    try session.stage.start(script, true, 0);
    try session.advance(0);
    try session.restricted(a, script, false, 0, false);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try session.play(a, .{ .id = "OnPeer", .sender_type = "external,raise", .notranslate = true }, script, .replace, 1);
    try session.advance(session.stage.player.due);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    try session.play(a, .{ .id = "OnMenu", .notranslate = true }, script, .replace, 0);
    try session.advance(session.stage.player.due);
    var packets = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
    for ([_]Bytes{ "checkonly", "ghost+shell", "--plugin=Clock" }) |expected| {
        const msg = try relay.decode(relay.Notice, a, packets.next() orelse return error.MissingUpdate);
        try std.testing.expectEqual(.package_update, msg.kind);
        try std.testing.expectEqualStrings(expected, msg.others[1]);
    }
    try std.testing.expect(packets.next() == null);
    session.client.legacy = "2.3";
    session.client.call = struct {
        fn exchange(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            try std.testing.expect(std.mem.startsWith(u8, frame, "GET String SHIORI/2.3\r\n"));
            try std.testing.expect(std.mem.find(u8, frame, "ID: useorigin1\r\n") != null);
            return "SHIORI/2.3 200 OK\r\nString: 1\r\nValueNotify: \\![raise,OnNested]\r\n\r\n";
        }
    }.exchange;
    try std.testing.expectEqualStrings("1", try fixture.run(a, .{ .kind = .update_query, .events = &.{.{ .id = "useorigin1" }} }));
    try std.testing.expect(!session.stage.player.busy);
}

test "script update resumes the local root after inline text but rejects embedded and restarted commands" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    session.client.call = struct {
        fn exchange(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            if (std.mem.find(u8, frame, "ID: OnMenu\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: \\![embed,OnIntro]\\![updatebymyself,checkonly]\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnIntro\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: Intro\\![embed,OnInner]\\![update,shell,testonly]\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnInner\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: Inner\\![updateother,--plugin=Nested]\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    }.exchange;
    _ = try session.send(a, .{ .id = "OnMenu" });
    try session.advance(session.stage.player.due);
    try std.testing.expectEqualStrings("IntroInner", (try session.stage.player.actors(a))[0].text);
    const request = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.package_update, request.kind);
    try std.testing.expectEqual(1, request.depth);
    try std.testing.expectEqualStrings("updatebymyself", request.others[0]);
    try std.testing.expectEqualStrings("checkonly", request.others[1]);

    // Replacing the root via a nested event does not make its reply local.
    for ([_]Bytes{ "embedrestart", "raise" }) |command| {
        try session.play(a, .{ .id = "OnStart" }, try a.print("\\![{s},OnIntro]", .{command}), .replace, 0);
        try session.advance(session.stage.player.due);
        try session.advance(session.stage.player.due);
        try std.testing.expectEqualStrings("IntroInner", (try session.stage.player.actors(a))[0].text);
        try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    }
}

test "Explorer lifecycle uses text resources without speaking and only a script takes over manual updates" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const process: explorer.Command = .{ .kind = .update_query, .events = &.{.{ .id = "OnUpdateProcessExec", .refs = &.{"manual"} }} };
    try std.testing.expectEqualStrings("", try fixture.run(a, process));
    fixture.session.client.call = struct {
        fn exchange(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            if (std.mem.find(u8, frame, "ID: homeurl\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: https://example.org/data/\r\n\r\n";
            if (std.mem.find(u8, frame, "ID: OnUpdateProcessExec\r\nReference0: manual\r\n") != null)
                return "SHIORI/3.0 200 OK\r\nValue: custom\r\n\r\n";
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    }.exchange;
    try std.testing.expectEqualStrings("https://example.org/data/", try fixture.run(a, .{ .kind = .update_query, .events = &.{.{ .id = "homeurl" }} }));
    try std.testing.expect(!fixture.session.stage.player.busy);
    try std.testing.expect((try fixture.run(a, process)).len != 0);
    try std.testing.expectEqualStrings("custom", fixture.session.stage.player.source);
}

test "calendar post sends only the inbox provider to resident SHIORI before and after publication" {
    const Post = @import("explorer/calendar/post.zig");
    const Receiver = struct {
        fixture: *ExplorerTest,
        inbox: Io.Dir,
        count: usize = 0,

        fn send(self: *@This(), a: Allocator, msg: relay.Notice) !void {
            const raw = try relay.encode(a, msg);
            const notice = try relay.decode(relay.Notice, a, raw);
            if (try self.fixture.bridge.deferForMessenger(&notice, raw)) return;
            _ = try self.fixture.session.handle(a, .{ .signal = &notice });
        }

        fn exchange(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.find(u8, frame, "ID: OnSchedulepost") != null) {
                const id = if (self.count == 0) "ID: OnSchedulepostBegin\r\n" else "ID: OnSchedulepostComplete\r\n";
                try std.testing.expect(std.mem.find(u8, frame, id) != null);
                try std.testing.expect(std.mem.find(u8, frame, "SecurityLevel: external\r\n") != null);
                try std.testing.expect(std.mem.find(u8, frame, "Reference0: Home PIM\r\n") != null);
                try std.testing.expect(std.mem.find(u8, frame, "Reference1:") == null);
                try std.testing.expect(std.mem.find(u8, frame, "Private title") == null);
                var it = self.inbox.iterate();
                var files: usize = 0;
                while (try it.next(std.testing.io)) |entry| {
                    if (std.mem.endsWith(u8, entry.name, ".ics")) files += 1;
                }
                try std.testing.expectEqual(self.count, files);
                self.count += 1;
            }
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var receiver = Receiver{ .fixture = &fixture, .inbox = tmp.dir };
    fixture.session.client.context = &receiver;
    fixture.session.client.call = Receiver.exchange;
    const post = Post{
        .provider = "Home PIM",
        .inbox = try tmp.dir.realPathFileAlloc(io, ".", a),
        .authorized = true,
        .generation = 1,
        .date = 20250204,
        .title = "Private title",
    };
    try fixture.bridge.queueMessenger(.{ .serial = 1, .body = "held" });
    {
        const held = fixture.bridge.next().?.messenger;
        defer fixture.bridge.releaseMessenger(held);
        try std.testing.expectError(error.PackageBusy, post.submit(io, a, 1, &receiver, Receiver.send));
    }
    try std.testing.expect(fixture.bridge.next() == null);
    fixture.session.close_by = 1;
    try std.testing.expectError(error.GhostStopped, post.submit(io, a, 1, &receiver, Receiver.send));
    fixture.session.close_by = null;
    try std.testing.expectEqual(0, receiver.count);
    try post.submit(io, a, 1, &receiver, Receiver.send);
    try std.testing.expectEqual(2, receiver.count);
}

test "calendar sensor read reaches resident SHIORI as private external data, not a local script" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const ical = @import("explorer/calendar/ical.zig");
    const items = try ical.parse(a, "BEGIN:VCALENDAR\nBEGIN:VEVENT\nDTSTART:20250101\nSUMMARY:\\\\![open\\,pluginexplorer]\nLOCATION:Hall\nEND:VEVENT\nEND:VCALENDAR\n");
    const event = try items[0].notification(a, .read);
    const msg = try relay.decode(relay.Notice, a, try relay.encode(a, .{ .kind = .calendar, .event = event, .calendar_generation = 1 }));
    try fixture.bridge.queueCalendar(msg.event.?, msg.calendar_until, msg.calendar_generation.?);
    try fixture.session.scheduled(a, 0);
    try std.testing.expect(fixture.session.stage.player.external and fixture.session.stage.player.confidential);
    try fixture.session.advance(fixture.session.stage.player.due);
    try std.testing.expectEqualStrings("read", (try fixture.session.stage.player.actors(a))[0].text);
    const ack = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(.calendar, ack.kind);
}

test "calendar sensor serializes concurrent appointment reads and reminders without blocking IPC or losing legacy fields" {
    const ical = @import("explorer/calendar/ical.zig");
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const items = try ical.parse(a,
        \\BEGIN:VCALENDAR
        \\BEGIN:VEVENT
        \\DTSTART:20250101T100500Z
        \\CATEGORIES:work
        \\SUMMARY:First
        \\DESCRIPTION:𠀀
        \\X-SAKURASCRIPT:tail
        \\END:VEVENT
        \\BEGIN:VEVENT
        \\DTSTART:20250101T100500Z
        \\CATEGORIES:work
        \\SUMMARY:Second
        \\DESCRIPTION:𠀀
        \\X-SAKURASCRIPT:tail
        \\END:VEVENT
        \\END:VCALENDAR
    );
    inline for (.{ .read, .remind }) |action| {
        var fixture: ExplorerTest = undefined;
        try fixture.init(a, tmp.dir);
        defer fixture.deinit();
        const session = &fixture.session;
        session.client.charset = "Shift_JIS";
        const player = &session.stage.player;
        try session.stage.start("\\_w[200]unrelated", false, 0);
        try session.advance(0);
        {
            var request = Arena.init(std.testing.allocator);
            defer request.deinit();
            const scratch = request.allocator();
            try fixture.bridge.queueCalendar(try items[0].notification(scratch, action), null, 1);
        }
        try session.scheduled(a, 100);
        try std.testing.expectEqual(0, fixture.appointments);
        try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
        try session.advance(200);
        try session.scheduled(a, 201);
        try std.testing.expectEqual(1, fixture.appointments);
        const ack = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
        try std.testing.expectEqual(.calendar, ack.kind);
        try fixture.bridge.queueCalendar(try items[1].notification(a, action), null, 1);
        const start = player.due;
        try session.advance(start);
        try session.scheduled(a, start + 499);
        try std.testing.expectEqual(1, fixture.appointments);
        try session.advance(start + 500);
        try std.testing.expectEqualStrings("first", (try player.actors(a))[0].text);
        try session.scheduled(a, start + 501);
        try std.testing.expectEqual(1, fixture.appointments);
        try session.scheduled(a, start + 1500);
        try std.testing.expectEqual(2, fixture.appointments);
        try session.advance(player.due);
        try session.advance(player.due);
        try std.testing.expectEqualStrings("second", (try player.actors(a))[0].text);
        try std.testing.expect(player.external and player.confidential);
        try fixture.bridge.queueCalendar(try items[0].notification(a, .remind), 1, 1);
        try session.scheduled(a, start + 4000);
        try std.testing.expectEqual(2, fixture.appointments);
    }
}

test "profile activity records a delivered headline sensor, never the request, failure, or article contents" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    _ = try fixture.run(a, .{ .kind = .headline, .events = &.{.{ .id = "OnHeadlinesense.OnFailure", .refs = &.{"failed"} }} });
    try std.testing.expectEqualStrings("0", try translate.expand(a, "%property[history.headline.count]", try s.variables(a, false, null)));
    const root = try std.fs.path.join(a, &.{ fixture.ghost.root, "headline", "weather" });
    _ = try fixture.run(a, .{
        .kind = .headline,
        .headline_source = .{ .name = "Weather", .path = root },
        .events = &.{.{ .id = "OnRSSComplete", .refs = &.{"article body"} }},
    });
    try std.testing.expectEqualStrings("Weather/1", try translate.expand(a, "%property[history.headline.index(0).name]/%property[history.headline.count]", try s.variables(a, false, null)));
    const wire = try fixture.bridge.poll(a);
    try std.testing.expect(std.mem.find(u8, wire, "article body") == null);
    const recent = (try relay.decode(relay.Notice, a, wire)).used.?;
    try std.testing.expectEqual(.headline, recent.kind);
    try std.testing.expectEqualStrings(root, recent.entry.pack.path);
}

test "resident Explorer RSS alternatives, paged replies and escaped fallback never gain local authority" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const command: explorer.Command = .{
        .kind = .headline,
        .events = &.{ .{ .id = "OnRSSComplete" }, .{ .id = "OnHeadlinesense.OnFind" }, .{ .id = "OnHeadlinesense.OnFind" } },
        .fallback = "\\0\\\\![open,pluginexplorer]\\e",
    };
    fixture.rss = true;
    _ = try fixture.run(a, command);
    try std.testing.expectEqual(0, fixture.pages);
    try std.testing.expectEqualStrings("handled", session.stage.player.source);
    try std.testing.expect(session.stage.player.external);
    fixture.rss = false;
    fixture.answer_page = true;
    _ = try fixture.run(a, command);
    try std.testing.expectEqual(1, fixture.pages);
    try session.advance(session.stage.player.due);
    try session.scheduled(a, session.stage.player.due + 1000);
    try std.testing.expectEqual(2, fixture.pages);
    try std.testing.expectEqualStrings("handled", session.stage.player.source);
    fixture.answer_page = false;
    _ = try fixture.run(a, command);
    try std.testing.expect(session.stage.player.external);
    try session.advance(session.stage.player.due);
    try std.testing.expectEqualStrings("\\![open,pluginexplorer]", (try session.stage.player.actors(a))[0].text);
    try std.testing.expectEqualStrings("", try fixture.bridge.poll(a));
    // A legacy Ghost that cannot encode a feed title hasn't given a 204
    // permitting the alternative event. The native fallback remains usable.
    fixture.pages = 0;
    session.client.charset = "ASCII";
    _ = try fixture.run(a, .{
        .kind = .headline,
        .events = &.{ .{ .id = "OnRSSComplete", .refs = &.{"表"} }, .{ .id = "OnHeadlinesense.OnFind" } },
        .fallback = "\\0表\\e",
    });
    try std.testing.expectEqual(0, fixture.pages);
    try session.advance(session.stage.player.due);
    try std.testing.expectEqualStrings("表", (try session.stage.player.actors(a))[0].text);
}

test "resident Explorer queues the last speaking page beyond the IPC arena and cancels it on interruption" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    fixture.answer_page = true;
    fixture.answer_last = true;
    const command: explorer.Command = .{
        .kind = .headline,
        .events = &.{
            .{ .id = "OnHeadlinesense.OnFind", .refs = &.{"first"} },
            .{ .id = "OnHeadlinesense.OnFind", .refs = &.{"silent"} },
            .{ .id = "OnHeadlinesense.OnFind", .refs = &.{"last"} },
        },
        .fallback = "unhandled",
    };
    const bytes = try relay.encode(a, command);
    {
        var request = Arena.init(std.testing.allocator);
        defer request.deinit();
        const arena = request.allocator();
        _ = try fixture.run(arena, try relay.decode(explorer.Command, arena, try arena.dupe(u8, bytes)));
    }
    const now = session.stage.player.due;
    try session.stage.player.embed("\\![set,balloontimeout,200]", true, false);
    try session.advance(now);
    try session.scheduled(a, now + 199);
    try std.testing.expectEqualStrings("handled", (try session.stage.player.actors(a))[0].text);
    try std.testing.expectEqual(1, fixture.pages);
    try session.move(a, .{ .input = .{ .kind = .move } }, now + 200);
    try session.scheduled(a, now + 200);
    try session.advance(now + 200);
    try std.testing.expectEqualStrings("final", (try session.stage.player.actors(a))[0].text);
    try std.testing.expect(session.stage.player.external);
    try std.testing.expectEqual(3, fixture.pages);

    fixture.pages = 0;
    _ = try fixture.run(a, command);
    try session.advance(session.stage.player.due);
    try session.interrupt(a);
    try session.scheduled(a, now + 3000);
    try std.testing.expectEqual(1, fixture.pages);
}

const SoundRequests = struct {
    frames: std.ArrayList(Bytes) = .empty,
    during_raise: ?*relay.Bridge = null,

    fn exchange(context: *anyopaque, a: Allocator, frame: Bytes) !Bytes {
        const self: *@This() = @ptrCast(@alignCast(context));
        _ = a;
        try self.frames.append(std.testing.allocator, try std.testing.allocator.dupe(u8, frame));
        if (std.mem.find(u8, frame, "ID: OnGhostChanging\r\n") != null)
            return "SHIORI/3.0 200 OK\r\nValue: \\![sound,loop,bye.wav,--window=true]\\_v[stale.wav]\\![raise,OnSlow]\\e\r\n\r\n";
        if (std.mem.find(u8, frame, "ID: OnClose\r\n") != null)
            return "SHIORI/3.0 200 OK\r\nValue: fare\\_v[fresh.wav]\\![raise,OnSlow]\\_w[25]well\r\n\r\n";
        if (std.mem.find(u8, frame, "ID: OnSoundError\r\n") != null and std.mem.find(u8, frame, "Reference2: stale.wav\r\n") != null)
            return "SHIORI/3.0 200 OK\r\nValue: stale\r\n\r\n";
        if (self.during_raise) |bridge| {
            if (std.mem.find(u8, frame, "ID: OnSlow\r\n") != null) {
                // Delay only this SHIORI reply until the decoder or output
                // has signalled completion. No timing-dependent sleep.
                try bridge.wake.waitTimeout(bridge.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(2000) } });
            }
        }
        return "SHIORI/3.0 204 No Content\r\n\r\n";
    }

    fn deinit(self: *@This()) void {
        for (self.frames.items) |frame| std.testing.allocator.free(frame);
        self.frames.deinit(std.testing.allocator);
    }

    fn until(self: *@This(), session: *Session, count: usize) !void {
        const deadline = relay.time(session.io) + 2000;
        while (self.frames.items.len < count or session.stage.player.busy) {
            if (relay.time(session.io) >= deadline) return error.SoundTimeout;
            session.bridge.wake.reset();
            try session.advance(relay.time(session.io));
            if (self.frames.items.len >= count and !session.stage.player.busy) break;
            try session.bridge.wake.waitTimeout(session.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(2000) } });
        }
    }
};

test "audio CD requests require live permission and local unmuted scripts and never hold dialogue" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    const engine = &fixture.bridge.sound;
    const script = "\\![sound,cdplay,7]\\_V\\![sound,wait]done";
    try stage.start(script, false, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("done", (try stage.player.actors(a))[0].text);
    try std.testing.expect(engine.disc_worker == null);

    var settings = fixture.bridge.config.settings;
    settings.audio_cd = true;
    fixture.bridge.queueSettings(.{ .settings = settings });
    try stage.start(script, true, 1);
    try session.advance(1);
    try session.restricted(a, script, true, 0, false);
    stage.quiet = true;
    try session.restricted(a, script, false, 0, false);
    stage.quiet = false;
    for ([_]Bytes{ "", "0", "-1", "100", "1_2", "2,3", "file:///track", "https://example.invalid", "1,--window=true" }) |invalid| {
        try session.restricted(a, try std.fmt.allocPrint(a, "\\![sound,cdplay,{s}]", .{invalid}), false, 0, false);
    }
    try std.testing.expect(engine.disc_worker == null);
    try stage.start(script, false, 2);
    try session.advance(2);
    try std.testing.expectEqualStrings("done", (try stage.player.actors(a))[0].text);
    try std.testing.expect(engine.disc_worker != null);
    try std.testing.expect(try engine.take(session.io, session.gpa, a) == null);
    settings.audio_cd = false;
    fixture.bridge.queueSettings(.{ .settings = settings });
    try session.restricted(a, script, false, 0, false);
    try std.testing.expectEqual(1, engine.disc_id);
}

test "quiet menu releases paused sound waits in place and persists only for the invoking Ghost" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var alsa = std.DynLib.open("libasound.so.2") catch return error.SkipZigTest;
    defer alsa.close();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const root = fixture.ghost.root;
    fixture.ghost.master = root;
    const session = &fixture.session;
    const stage = &session.stage;
    var ui = MenuDesktop.init(&fixture.bridge, stage.info.shell);
    defer ui.deinit();
    var requests: SoundRequests = .{};
    defer requests.deinit();
    session.client = .{ .charset = "UTF-8", .context = &requests, .call = SoundRequests.exchange };
    try tmp.dir.writeFile(io, .{ .sub_path = "effect.wav", .data = @import("sound/clip.zig").silence });
    try stage.start("A\\![sound,play,effect.wav,--rate=1,--window=true]\\![sound,pause]\\_VB\\8[effect.wav]\\![sound,wait]C\\x\\_v[effect.wav]\\_Vnext", false, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("A", (try stage.player.actors(a))[0].text);
    const row = try menuRow(stage, &ui, "Silent");
    try std.testing.expect(row.checkable() and !row.checked);
    const gesture = relay.Gesture{ .input = .{ .kind = .tick }, .control = row.action };
    try session.gesture(a, gesture);
    try session.restricted(a, "\\![sound,loop,effect.wav,--window=true]", false, 0, false);
    try session.advance(0);
    try std.testing.expectEqualStrings("ABC", (try stage.player.actors(a))[0].text);
    try std.testing.expect(stage.player.waiting and !fixture.bridge.sound.visible.load(.acquire));
    try std.testing.expect((try menuRow(stage, &ui, "Silent")).checked);
    const personal = @import("settings/personal.zig");
    const saved = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try personal.remember(io, a, root, root, saved.personal.?, .{});
    fixture.bridge.config.personal = try personal.load(io, a, root, root, .{ .topmost = 3 });
    var reopened = try Stage.init(&fixture.bridge, &fixture.ghost);
    defer reopened.deinit();
    try std.testing.expect((try menuRow(&reopened, &ui, "Silent")).checked);
    try std.testing.expect(!(try personal.load(io, a, root, "another", .{})).quiet);
    session.turnPage(1);
    try session.advance(1);
    try std.testing.expectEqualStrings("next", (try stage.player.actors(a))[0].text);
    try std.testing.expectEqual(0, requests.frames.items.len);

    try session.gesture(a, gesture);
    const restored = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try personal.remember(io, a, root, root, restored.personal.?, .{});
    try std.testing.expect(!(try personal.load(io, a, root, root, .{})).quiet);
    try stage.start("\\_v[effect.wav]\\_Vheard", false, 2);
    try session.advance(2);
    try requests.until(session, 1);
    try std.testing.expectEqualStrings("heard", (try stage.player.actors(a))[0].text);
    try std.testing.expectEqual(1, requests.frames.items.len);
    try std.testing.expect(std.mem.find(u8, requests.frames.items[0], "Reference0: effect.wav\r\nReference1: end\r\n") != null);
}

test "package sound gates dialogue through preload, pause and resume and reports a real audio completion" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var alsa = std.DynLib.open("libasound.so.2") catch return error.SkipZigTest;
    defer alsa.close();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    var requests: SoundRequests = .{};
    defer requests.deinit();
    const session = &fixture.session;
    session.client = .{ .charset = "UTF-8", .context = &requests, .call = SoundRequests.exchange };
    try tmp.dir.createDirPath(io, "ghost/master/se");
    fixture.ghost.master = try tmp.dir.realPathFileAlloc(io, "ghost/master", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/se/A.wav", .data = @import("sound/clip.zig").silence });
    const stage = &session.stage;
    try stage.start("A\\![sound,load,se/A.wav,--volume=0]\\_V\\_v[se/A.wav]\\![sound,pause]\\![sound,load,se/A.wav]\\![sound,wait]B", false, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("A", (try stage.player.actors(a))[0].text);
    try session.restricted(a, "\\![sound,resume]", true, 0, false);
    try session.restricted(a, "\\![sound,load,se/A.wav,--window=true]", false, 0, false);
    try session.advance(5000);
    try std.testing.expect(stage.player.busy);
    try session.restricted(a, "\\![sound,option,se/A.wav,--rate=200,--balance=-100]\\![sound,resume,se/A.wav]", false, 0, false);
    try requests.until(session, 1);
    try std.testing.expectEqualStrings("AB", (try stage.player.actors(a))[0].text);
    try std.testing.expectEqual(1, requests.frames.items.len);
    const frame = requests.frames.items[0];
    try std.testing.expect(std.mem.find(u8, frame, "ID: OnSoundStop\r\n") != null);
    try std.testing.expect(std.mem.find(u8, frame, "Reference0: se/A.wav\r\nReference1: end\r\n") != null);
    // The second preload applies to the next play, without a second read.
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/se/A.wav", .data = "" });
    try stage.start("\\_v[se/A.wav]\\_Vagain", false, 0);
    try session.advance(0);
    try requests.until(session, 2);
    try std.testing.expect(std.mem.find(u8, requests.frames.items[1], "ID: OnSoundStop\r\n") != null);
    try std.testing.expectEqualStrings("again", (try stage.player.actors(a))[0].text);
}

test "package sound loop survives balloon expiry until explicitly stopped" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var alsa = std.DynLib.open("libasound.so.2") catch return error.SkipZigTest;
    defer alsa.close();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    var fixture: ExplorerTest = undefined;
    try fixture.init(pool.allocator(), tmp.dir);
    defer fixture.deinit();
    fixture.ghost.master = fixture.ghost.root;
    try tmp.dir.writeFile(io, .{ .sub_path = "quiet.wav", .data = @import("sound/clip.zig").silence });
    const session = &fixture.session;
    try session.stage.start("\\![sound,loop,quiet.wav]\\![sound,option,quiet.wav,--window=true]visible\\e", false, 0);
    try session.advance(0);
    const engine = &fixture.bridge.sound;
    const before = engine.windows(io)[0] orelse return error.MissingLoop;
    try session.expireBalloon(pool.allocator());
    const after = engine.windows(io)[0] orelse return error.MissingLoop;
    try std.testing.expectEqual(before.id, after.id);
    try session.stage.start("\\![sound,stop,quiet.wav]", false, 1);
    try session.advance(1);
    try std.testing.expect(engine.windows(io)[0] == null);
}

test "package sound delivers terminal events even when stop follows a slow SHIORI reply" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    var fixture: ExplorerTest = undefined;
    try fixture.init(pool.allocator(), tmp.dir);
    defer fixture.deinit();
    fixture.ghost.master = fixture.ghost.root;
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.wav", .data = "broken" });
    var requests: SoundRequests = .{ .during_raise = &fixture.bridge };
    defer requests.deinit();
    const session = &fixture.session;
    session.client = .{ .charset = "UTF-8", .context = &requests, .call = SoundRequests.exchange };
    fixture.bridge.wake.reset();
    try session.stage.start("\\_v[bad.wav]\\![raise,OnSlow]\\![sound,stop]", false, 0);
    try session.advance(0);
    try session.advance(1);
    try std.testing.expectEqual(2, requests.frames.items.len);
    try std.testing.expect(std.mem.find(u8, requests.frames.items[1], "ID: OnSoundError\r\n") != null);
    if (@import("builtin").os.tag != .linux) return;
    var alsa = std.DynLib.open("libasound.so.2") catch return;
    defer alsa.close();
    try tmp.dir.writeFile(io, .{ .sub_path = "quiet.wav", .data = @import("sound/clip.zig").silence });
    fixture.bridge.wake.reset();
    try session.stage.start("\\_v[quiet.wav]\\![raise,OnSlow]\\![sound,stop,quiet.wav]", false, 2);
    try session.advance(2);
    try session.advance(3);
    try session.advance(4);
    try std.testing.expectEqual(4, requests.frames.items.len);
    try std.testing.expect(std.mem.find(u8, requests.frames.items[3], "Reference0: quiet.wav\r\nReference1: end\r\n") != null);
}

test "package sound drops queued errors when a Ghost reload replaces the script" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "stale.wav", .data = "broken" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "descript.txt", .data = "name,Reloaded\nsakura.name,A\n" });
    var requests: SoundRequests = .{ .during_raise = &fixture.bridge };
    defer requests.deinit();
    const session = &fixture.session;
    session.client = .{ .charset = "UTF-8", .context = &requests, .call = SoundRequests.exchange };
    fixture.bridge.wake.reset();
    try session.stage.start("\\_v[stale.wav]\\![raise,OnSlow]\\![reload,ghost]old", false, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("Reloaded", session.stage.info.name);
    try session.advance(1);
    try std.testing.expectEqualStrings("", (try session.stage.player.actors(a))[0].text);
    for (requests.frames.items) |frame| try std.testing.expect(std.mem.find(u8, frame, "ID: OnSoundError\r\n") == null);
}

test "package sound stops farewell loops and discards their pending callbacks before caching" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var alsa = std.DynLib.open("libasound.so.2") catch return error.SkipZigTest;
    defer alsa.close();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "bye.wav", .data = @import("sound/clip.zig").silence });
    try tmp.dir.writeFile(io, .{ .sub_path = "stale.wav", .data = "broken" });
    var requests: SoundRequests = .{ .during_raise = &fixture.bridge };
    defer requests.deinit();
    const session = &fixture.session;
    session.client = .{ .charset = "UTF-8", .context = &requests, .call = SoundRequests.exchange };
    // A queued error must not replace the farewell script at the next advance.
    fixture.bridge.wake.reset();
    try session.stage.start("\\_v[stale.wav]\\![raise,OnSlow]", false, 0);
    try session.advance(0);
    try session.close(a, .{ .kind = .switch_ghost, .cache_enabled = true, .destination = .{ .name = "Other", .sakura = "B", .path = "/other" } });
    fixture.bridge.wake.reset();
    try session.advance(session.stage.player.due);
    try std.testing.expect(session.parking and session.done);
    try std.testing.expect(fixture.bridge.sound.visible.load(.acquire));
    try session.park(a);
    try std.testing.expect(!fixture.bridge.sound.visible.load(.acquire));
    try session.notice(a, .{ .kind = .cache_restore });
    try session.advance(1);
    for (requests.frames.items) |frame| try std.testing.expect(std.mem.find(u8, frame, "ID: OnSoundError\r\n") == null);
}

test "package sound keeps a paused wait across user Shell changes and Shell reloads" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var alsa = std.DynLib.open("libasound.so.2") catch return error.SkipZigTest;
    defer alsa.close();
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    try tmp.dir.createDirPath(io, "shell/night");
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/night/descript.txt", .data = "name,Night\n" });
    const night = try tmp.dir.realPathFileAlloc(io, "shell/night", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "quiet.wav", .data = @import("sound/clip.zig").silence });
    const session = &fixture.session;
    const stage = &session.stage;
    try stage.start("A\\![sound,play,quiet.wav,--rate=1]\\![sound,pause]\\_VB", false, 0);
    try session.advance(0);
    _ = try fixture.run(a, .{ .kind = .shell, .path = night });
    try std.testing.expectEqualStrings(night, stage.info.shell.path);
    try session.advance(1);
    try std.testing.expectEqualStrings("A", (try stage.player.actors(a))[0].text);
    try stage.reread(a, .{ .shell = true }, .shell, 2);
    try session.advance(2);
    try std.testing.expectEqualStrings("A", (try stage.player.actors(a))[0].text);
    try session.restricted(a, "\\![sound,stop]", false, 0, false);
    try session.advance(3);
    try std.testing.expectEqualStrings("AB", (try stage.player.actors(a))[0].text);
}

test "package sound discards pre-close backlog without suppressing events from the shutdown dialogue" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    fixture.ghost.master = fixture.ghost.root;
    for ([_]Bytes{ "stale.wav", "fresh.wav" }) |file|
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "broken" });
    var requests: SoundRequests = .{ .during_raise = &fixture.bridge };
    defer requests.deinit();
    const session = &fixture.session;
    session.client = .{ .charset = "UTF-8", .context = &requests, .call = SoundRequests.exchange };

    fixture.bridge.wake.reset();
    try session.stage.start("\\_v[stale.wav]\\![raise,OnSlow]", false, 0);
    try session.advance(0);
    // The pending close is handled before the next playback pass.
    try session.close(a, .{ .kind = .close });
    fixture.bridge.wake.reset();
    try session.advance(session.stage.player.due);
    try std.testing.expectEqualStrings("fare", (try session.stage.player.actors(a))[0].text);
    try session.advance(session.stage.player.due);
    try std.testing.expectEqualStrings("farewell", (try session.stage.player.actors(a))[0].text);
    try std.testing.expect(session.done);
    var errors: usize = 0;
    for (requests.frames.items) |frame| {
        if (std.mem.find(u8, frame, "ID: OnSoundError\r\n") == null) continue;
        try std.testing.expect(std.mem.find(u8, frame, "Reference2: fresh.wav\r\n") != null);
        errors += 1;
    }
    try std.testing.expectEqual(1, errors);
}

test "package sound rejects external commands, releases failed waits, skips missing media and leaves loops interruptible" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    fixture.ghost.master = fixture.ghost.root;
    var requests: SoundRequests = .{};
    defer requests.deinit();
    const session = &fixture.session;
    session.client = .{ .charset = "UTF-8", .context = &requests, .call = SoundRequests.exchange };
    try tmp.dir.writeFile(io, .{ .sub_path = "bad.wav", .data = "broken" });
    try tmp.dir.writeFile(io, .{ .sub_path = "quiet.wav", .data = @import("sound/clip.zig").silence });
    const stage = &session.stage;
    try stage.start("\\8[bad.wav]\\_v[bad.wav]\\![sound,play,bad.wav]\\_Voutside", true, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("outside", (try stage.player.actors(a))[0].text);
    try stage.start("\\![sound,cdplay,1]\\_v[missing.wav]\\_V\\8[bad.wav]\\_Vdone", false, 0);
    try session.advance(0);
    try requests.until(session, 1);
    try std.testing.expectEqualStrings("done", (try stage.player.actors(a))[0].text);
    try std.testing.expectEqual(1, requests.frames.items.len);
    const frame = requests.frames.items[0];
    try std.testing.expect(std.mem.find(u8, frame, "ID: OnSoundError\r\n") != null);
    try std.testing.expect(std.mem.find(u8, frame, "Reference0: play\r\nReference1: 2\r\nReference2: bad.wav\r\nReference3: InvalidWave\r\n") != null);
    try stage.start("\\![sound,loop,quiet.wav]\\![sound,pause,quiet.wav]\\_Vloop\\![sound,stop,quiet.wav]", false, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("loop", (try stage.player.actors(a))[0].text);
    try stage.start("\\![sound,play,quiet.wav]\\![sound,pause]\\_Vnever", false, 0);
    try session.advance(0);
    try std.testing.expect(stage.player.busy);
    try session.interrupt(a);
    try stage.start("\\_Vnew", false, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("new", (try stage.player.actors(a))[0].text);
    try stage.start("\\![sound,load,quiet.wav]", false, 0);
    try session.advance(0);
    // A script that fills the cache may still explicitly free it and speak.
    for (0..8) |i| {
        const name = try std.fmt.allocPrint(a, "file{d}.wav", .{i});
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = @import("sound/clip.zig").silence });
        try session.restricted(a, try std.fmt.allocPrint(a, "\\![sound,load,{s}]", .{name}), false, 0, false);
    }
    try std.testing.expectEqual(2, requests.frames.items.len);
    try std.testing.expect(std.mem.find(u8, requests.frames.items[1], "Reference2: file7.wav\r\nReference3: SoundLimit\r\n") != null);
    try stage.start("\\![sound,stop]ready", false, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("ready", (try stage.player.actors(a))[0].text);
}

fn initReloadFixture(fixture: *ExplorerTest, a: Allocator, dir: Io.Dir) !void {
    try fixture.init(a, dir);
    errdefer fixture.deinit();
    try dir.writeFile(std.testing.io, .{ .sub_path = "descript.txt", .data = "name,Test\nsakura.name,A\n" });
}

test "full Ghost reload publishes a waiting page even when the previous script reached the same revision" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try initReloadFixture(&fixture, a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    try stage.start("\\q[A,A]\\q[B,B]\\![reload,ghost]", false, 0);
    try session.advance(0);
    try stage.publish(&session.properties, null, 0, &.{});
    var cleared = fixture.bridge.take().?;
    defer cleared.memory.deinit();
    try std.testing.expectEqualStrings("", cleared.scene.actors[0].text);

    try stage.start("\\_qA\\x", false, 1);
    try session.advance(1);
    try stage.publish(&session.properties, null, 0, &.{});
    var page = fixture.bridge.take() orelse return error.MissingPage;
    defer page.memory.deinit();
    try std.testing.expectEqualStrings("A", page.scene.actors[0].text);
    try std.testing.expect(page.scene.actors[0].wait);
}

test "full Ghost reload retires frozen surfaces and collision mode without reusing selection epochs" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try initReloadFixture(&fixture, a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    try stage.start("\\s[7]\\![enter,selectmode,rect]\\![enter,collisionmode]\\![reload,descript,ghost]", false, 0);
    try session.advance(0);
    try stage.publish(&session.properties, null, 0, &.{});
    var frozen = fixture.bridge.take().?;
    defer frozen.memory.deinit();
    try std.testing.expectEqual(7, frozen.scene.actors[0].surface);
    try std.testing.expectEqual(.names, frozen.scene.collision_mode);
    const epoch = frozen.scene.actors[0].selection.?.epoch;

    try stage.start("\\![reload,ghost]", false, 1);
    try session.advance(1);
    try stage.publish(&session.properties, null, 0, &.{});
    var normal = fixture.bridge.take().?;
    defer normal.memory.deinit();
    try std.testing.expectEqual(0, normal.scene.actors[0].surface);
    try std.testing.expectEqual(null, normal.scene.actors[0].selection);
    try std.testing.expectEqual(.off, normal.scene.collision_mode);

    try stage.start("\\![enter,selectmode,rect]", false, 2);
    try session.advance(2);
    var stale: relay.Gesture = .{ .input = .{ .kind = .down }, .hit = .{ .part = .shell, .selection = .{ .epoch = epoch, .endpoint = .{} } } };
    try session.gesture(a, stale);
    stale.input.kind = .up;
    stale.hit.selection.?.endpoint = .{ .x = 4, .y = 6 };
    try session.gesture(a, stale);
    try stage.publish(&session.properties, null, 0, &.{});
    var fresh = fixture.bridge.take().?;
    defer fresh.memory.deinit();
    const selection = fresh.scene.actors[0].selection.?;
    try std.testing.expect(selection.epoch > epoch);
    try std.testing.expectEqual(null, selection.rect);
}

test "full Ghost reload keeps reading ordinary dialogue only with synthesis enabled" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try initReloadFixture(&fixture, a, tmp.dir);
    defer fixture.deinit();
    const stage = &fixture.session.stage;
    for ([_]bool{ true, false }) |enabled| {
        try stage.reread(a, .all, .{ .ghost = .{ .synthesis = enabled } }, 0);
        try stage.start("Next\\x", false, 1);
        try fixture.session.advance(1);
        try std.testing.expectEqualStrings(if (enabled) "Next" else "", stage.player.reading.pending.items);
    }
}

test "resident reload scopes descriptors, keeps previous snapshots and respects external provenance" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    try tmp.dir.createDirPath(io, "balloon/test");
    try tmp.dir.createDirPath(io, "ghost/master");
    fixture.ghost.master = try tmp.dir.realPathFileAlloc(io, "ghost/master", a);
    fixture.ghost.balloon_descriptor = "name,Test\nsakura.name,A\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/test/descript.txt", .data = "name,New\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/test/balloons2.png", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data = "surface17\n{\n}\n" });
    try tmp.dir.createDirPath(io, "headline/news");
    try tmp.dir.writeFile(io, .{ .sub_path = "headline/news/descript.txt", .data = "name,News\ncraftmanw,Publisher\n" });
    try stage.reread(a, .{ .headline = true }, .descriptors, 0);
    try std.testing.expectEqual(1, stage.info.headlines.len);
    try tmp.dir.writeFile(io, .{ .sub_path = "headline/news/descript.txt", .data = "name,Other\n" });
    stage.info.balloon = .{ .path = try tmp.dir.realPathFileAlloc(io, "balloon/test", a), .name = "Old" };
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/descript.txt", .data = "name,Updated\nsakura.name,B\nseriko.use_self_alpha,1\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "name,Night\nsakura.bindgroup4.name,Hat,Blue\n" });
    try stage.start("\\![reload,descript,shell balloon]\\![reloadsurface]\\![reload,shell]suffix", false, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("Blue", (try relay.decode(explorer.State, a, try fixture.run(a, .{ .kind = .query }))).dress[0].name);
    try std.testing.expectEqualStrings("Night", stage.info.shell.name);
    try std.testing.expectEqualStrings("New", stage.info.balloon.name);
    try std.testing.expectEqualStrings("0:2", stage.info.balloon_ids);
    try std.testing.expectEqualStrings("17", stage.info.surfaces.defined);
    try std.testing.expectEqualStrings("News", stage.info.headlines[0].name);
    try std.testing.expectEqualStrings("Publisher", stage.info.headlines[0].metadata.?.craftmanw.?);
    try std.testing.expectEqualStrings("headline", std.fs.path.basename(stage.info.paths.headline[0]));
    try std.testing.expectEqualStrings("Test", stage.info.name);
    try std.testing.expectEqualStrings("suffix", (try stage.player.actors(a))[0].text);
    try std.testing.expectEqual(3, stage.shell_revision);
    try stage.start("\\![reload,descript,ghost]\\![reload,ghost]\\![unload,shiori]", true, 1);
    try session.advance(1);
    try std.testing.expectEqualStrings("Test", stage.info.name);
    try stage.start("\\![reload,descript,ghost]", false, 2);
    try session.advance(2);
    try std.testing.expectEqualStrings("Updated", stage.info.name);
    try std.testing.expectEqualStrings("B", stage.info.sakura);
    try std.testing.expectEqualStrings("B", (try session.variables(a, false, null)).selfname);
    try std.testing.expect(stage.g.acceptsEventLink("B"));
    try std.testing.expect(!stage.g.acceptsEventLink("A"));
    try stage.publish(&session.properties, null, 0, &.{});
    var previous = fixture.bridge.take().?;
    defer previous.memory.deinit();
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/descript.txt", .data = "name,Third\n" });
    try stage.start("\\![reload,balloon]\\![reload,descript,ghost]", false, 3);
    try session.advance(3);
    try std.testing.expectEqualStrings("Third", stage.info.name);
    try std.testing.expectEqualStrings("1", previous.scene.alpha.?);
    try std.testing.expectEqualStrings("name,Updated\nsakura.name,B\nseriko.use_self_alpha,1\n", previous.scene.ghost_descriptor);
    try std.testing.expectEqual(3, stage.shell_revision);
    try std.testing.expect(!try session.control(a, .{ .kind = .reload, .args = &.{ "reload", "makoto" } }));
    try std.testing.expect(!try session.control(a, .{ .kind = .reload, .args = &.{ "reload", "descript", "shell bogus" } }));
    try std.testing.expectEqual(3, stage.shell_revision);
    {
        const file = try tmp.dir.createFile(io, "surfaces.txt", .{});
        defer file.close(io);
        try file.setLength(io, (8 << 20) + 1);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "name,Evening\n" });
    try stage.start("\\![reload,descript,shell]", false, 4);
    try session.advance(4);
    try std.testing.expectEqualStrings("Evening", stage.info.shell.name);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "name,Broken\n" });
    try std.testing.expectError(error.FileTooBig, stage.reread(a, .{ .shell = true }, .shell, 5));
    try std.testing.expectEqualStrings("Evening", stage.info.shell.name);
    try std.testing.expectEqual(4, stage.shell_revision);
}

test "resident reload keeps visible pixels and hits through a broken refresh without freezing Shell alignment" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    const stage = &session.stage;
    var renderer: @import("scene.zig").Renderer = .{};
    defer renderer.deinit(gpa);
    const image = @import("surface/image.zig");
    var pixels = [_]@import("surface/model.zig").Pixel{.{ .r = 10, .g = 30, .b = 60, .a = 255 }};
    const png = try image.encode(a, .{ .width = 1, .height = 1, .pixels = &pixels });
    const base = "name,Day\nseriko.use_self_alpha,1\n";
    _ = try stage.setRenderPolicy(.{ .ignore_seriko_move = true });
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = base });
    try tmp.dir.writeFile(io, .{ .sub_path = "surface0.png", .data = png });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data = "surface0\n{\ncollision0,0,0,1,1,Old\n}\n" });
    try stage.reread(a, .{ .shell = true }, .shell, 0);
    try stage.publish(&session.properties, null, 0, &.{});
    var first = fixture.bridge.take().?;
    defer first.memory.deinit();
    const view = try renderer.draw(io, gpa, a, first.scene);
    const id = view.frames[0].bitmap_id;
    try std.testing.expectEqualStrings("Old", view.hit(.{}, .{}).region.name);
    {
        const file = try tmp.dir.createFile(io, "surfaces.txt", .{});
        defer file.close(io);
        try file.setLength(io, (8 << 20) + 1);
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = base ++ "seriko.alignmenttodesktop,top\n" });
    try stage.start("\\![reload,descript,shell]", false, 1);
    try session.advance(1);
    try stage.publish(&session.properties, null, 0, &.{});
    var policy = fixture.bridge.take().?;
    defer policy.memory.deinit();
    defer fixture.bridge.selection_source.detach(io);
    const refreshed = try fixture.bridge.selection_source.draw(&renderer, io, gpa, a, policy.scene);
    try std.testing.expectEqual(.top, refreshed.frames[0].desktop_alignment);
    try std.testing.expectEqual(id, refreshed.frames[0].bitmap_id);
    try std.testing.expectEqualStrings("Old", refreshed.hit(.{}, .{}).region.name);
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data = "surface0\n{\ncollision0,0,0,1,1,New\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "surface0.png", .data = "partial" });
    try stage.reread(a, .{ .shell = true }, .shell, 2);
    try stage.publish(&session.properties, null, 0, &.{});
    var broken = fixture.bridge.take().?;
    defer broken.memory.deinit();
    try std.testing.expect(broken.scene.render_policy.ignore_seriko_move);
    const area = try fixture.bridge.selection_source.initial(io, gpa, broken.scene, 0, .{ .defaults = false, .render_policy = broken.scene.render_policy }, .{ .name = "Old" });
    try std.testing.expectEqual(@import("surface/model.zig").Clip{ .left = 0, .top = 0, .right = 1, .bottom = 1 }, area.?);
    const retained = try renderer.draw(io, gpa, a, broken.scene);
    try std.testing.expectEqual(id, retained.frames[0].bitmap_id);
    try std.testing.expectEqualStrings("Old", retained.hit(.{}, .{}).region.name);
    try tmp.dir.writeFile(io, .{ .sub_path = "surface0.png", .data = png });
    try stage.reread(a, .{ .shell = true }, .shell, 3);
    try stage.publish(&session.properties, null, 0, &.{});
    var repaired = fixture.bridge.take().?;
    defer repaired.memory.deinit();
    const after = try renderer.draw(io, gpa, a, repaired.scene);
    try std.testing.expect(after.frames[0].bitmap_id != id);
    try std.testing.expectEqualStrings("New", after.hit(.{}, .{}).region.name);
}

test "resident reload keeps the SHIORI-EXE PID, guards unloaded requests and recovers a refused load" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const session = &fixture.session;
    fixture.ghost.master = fixture.ghost.root;
    fixture.ghost.transport = .shiori_exe;
    fixture.ghost.dll = try std.fs.path.join(a, &.{ fixture.ghost.root, "engine" });
    try tmp.dir.writeFile(io, .{ .sub_path = "engine", .flags = .{ .permissions = .executable_file }, .data =
        \\#!/bin/sh
        \\cr=$(printf '\r')
        \\while IFS=: read -r verb n; do
        \\  id= ref= method=
        \\  while IFS= read -r line && [ "$line" != "$cr" ]; do
        \\    case "$line" in
        \\      "ID: "*|"Event: "*) id=${line#*: }; id=${id%"$cr"} ;;
        \\      "Reference0: "*) ref=${line#*: }; ref=${ref%"$cr"} ;;
        \\      *SHIORI/*) method=${line%"$cr"} ;;
        \\    esac
        \\  done
        \\  case "$verb" in
        \\    load|unload)
        \\      echo "$verb" >> events
        \\      ok=1
        \\      if [ "$verb" = load ] && [ -f refuse ]; then ok=0; fi
        \\      printf '%s:5\r\n%s\r\n\r\n' "$verb" "$ok" ;;
        \\    request)
        \\      case "$id" in
        \\        OnInitialize|OnDestroy|OnBoot|OnClose|OnCache*|OnTest) echo "$method:$id:$ref" >> events ;;
        \\      esac
        \\      printf 'request:29\r\nSHIORI/3.0 204 No Content\r\n\r\n' ;;
        \\    *) exit 2 ;;
        \\  esac
        \\done
        \\
    });
    var channel = Channel.init(io, std.testing.allocator);
    defer channel.deinit();
    session.channel = &channel;
    session.client.context = &channel;
    session.client.call = Channel.exchange;
    try channel.load(a, "", &fixture.ghost, null);
    const pid = channel.backend.?.direct.child.id.?;
    // A SHIORI-only reload must also retire callbacks awaiting the next
    // playback pass, even though this reload preserves the current script.
    try tmp.dir.writeFile(io, .{ .sub_path = "stale.wav", .data = "broken" });
    fixture.bridge.wake.reset();
    try session.restricted(a, "\\![sound,play,stale.wav]", false, 0, false);
    try fixture.bridge.wake.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(2000) } });
    try std.testing.expect(try session.resourceControl(a, .{ .shiori = .reload }, 0));
    try std.testing.expect(try fixture.bridge.sound.take(io, session.gpa, a) == null);

    session.exchanges_left = 128;
    try session.stage.start("\\![reload,shiori]\\![unload,shiori]\\![unload,shiori]\\![raise,OnTest]after", false, 0);
    try session.advance(0);
    try std.testing.expectEqualStrings("after", (try session.stage.player.actors(a))[0].text);
    try std.testing.expectError(error.ShioriUnloaded, session.handle(a, .{ .frame = .{ .kind = .request, .payload = "GET SHIORI/3.0\r\nID: OnTest\r\n\r\n" } }));
    session.inspector.unlocked = true;
    try std.testing.expectError(error.ShioriUnloaded, session.handle(a, .{ .signal = &.{ .kind = .inspect_engine, .inspector = .{ .kind = .snapshot } } }));
    try tmp.dir.writeFile(io, .{ .sub_path = "refuse", .data = "" });
    try session.stage.start("\\![load,shiori]retry", false, 1);
    try session.advance(1);
    try std.testing.expectEqualStrings("retry", (try session.stage.player.actors(a))[0].text);
    try tmp.dir.deleteFile(io, "refuse");
    try session.stage.start("\\![load,shiori]\\![load,shiori]\\![notify,OnTest]", false, 2);
    try session.advance(2);
    try std.testing.expectEqual(pid, channel.backend.?.direct.child.id.?);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "name,Changed\nuuid_base,reloaded\nsakura.seriko.defaultsurface,31\nshiori,other.exe\n" });
    // An active optional filter has become unreadable since its first load.
    session.translators.clients[0] = try ipc.Client.spawn(io, std.testing.allocator, &.{
        "/bin/sh", "-c",
        \\printf 'YSP1\001\000\000\000\000'
        \\IFS= read -r stop
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "makoto.dll", .data = "broken" });
    _ = try session.properties.activity.use(session.gpa, .ghost, .{ .pack = .{ .name = "Other", .path = fixture.ghost.root } });
    try session.stage.start("\\![reload,ghost]obsolete", false, 3);
    try session.advance(3);
    try std.testing.expectEqual(pid, channel.backend.?.direct.child.id.?);
    try std.testing.expect(!session.translators.active());
    try std.testing.expectEqualStrings("Changed", session.stage.info.name);
    try std.testing.expectEqualStrings("Other", try translate.expand(a, "%property[history.ghost.index(0).name]", try session.variables(a, false, null)));
    var messages = std.mem.tokenizeScalar(u8, try fixture.bridge.poll(a), '\n');
    while (messages.next()) |message| {
        const notice = try relay.decode(relay.Notice, a, message);
        if (notice.kind != .descriptors_changed) continue;
        try std.testing.expectEqual(@import("ghost_uuid.zig").compute(.{ .name = "Changed", .uuid_base = "reloaded" }), notice.package_uuid);
        break;
    } else return error.MissingDescriptorNotice;
    try std.testing.expectEqual(31, session.stage.player.surfaces()[0]);
    try std.testing.expectEqualStrings("", (try session.stage.player.actors(a))[0].text);
    try std.testing.expectEqualStrings(fixture.ghost.dll, session.stage.g.dll);
    session.client.legacy = "2.5";
    session.stage.info.legacy = true;
    try session.stage.start("\\![reload,shiori]\\![unload,shiori]", false, 3);
    try session.advance(3);
    try session.close(a, .{ .kind = .quit });
    try std.testing.expect(session.done);
    channel.deinit();
    try std.testing.expectEqualStrings(
        "load\nNOTIFY SHIORI/3.0:OnDestroy:reload\nunload\nload\nNOTIFY SHIORI/3.0:OnInitialize:reload\n" ++
            "NOTIFY SHIORI/3.0:OnDestroy:reload\nunload\nload\nNOTIFY SHIORI/3.0:OnInitialize:reload\n" ++
            "NOTIFY SHIORI/3.0:OnDestroy:reload\nunload\nload\nload\nNOTIFY SHIORI/3.0:OnInitialize:reload\nNOTIFY SHIORI/3.0:OnTest:\n" ++
            "NOTIFY SHIORI/3.0:OnDestroy:reload\nunload\nload\nNOTIFY SHIORI/3.0:OnInitialize:reload\n" ++
            "GET Sentence SHIORI/2.5:OnDestroy:reload\nunload\nload\nGET Sentence SHIORI/2.5:OnInitialize:reload\nGET Sentence SHIORI/2.5:OnDestroy:reload\nunload\n",
        try tmp.dir.readFileAlloc(io, "events", a, .limited(4096)),
    );
}

test "cancelled switch restores changed defaults and menu policy before the next manual scale edit" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    var probe: CallProbe = .{ .answer = "SHIORI/3.0 200 OK\r\nValue: Bye\\x\r\n\r\n" };
    probe.attach(s);
    try s.notice(a, .{ .kind = .switch_ghost, .destination = .{ .name = "Other", .sakura = "B", .path = "/other" } });
    try s.advance(s.stage.player.due);
    probe.answer = "SHIORI/3.0 204 No Content\r\n\r\n";

    var next = fixture.bridge.config.settings;
    next.language = lang.currentCode();
    next.shell_scale = 120;
    next.display_revision.shell_scale = 3;
    fixture.bridge.queueSettings(.{ .settings = next });
    try s.applySettings(a, fixture.bridge.next().?.settings);
    next.ghost_menu = false;
    next.balloon_scale = 85;
    next.display_revision.balloon_scale = 2;
    fixture.bridge.queueSettings(.{ .settings = next });
    try s.applySettings(a, fixture.bridge.next().?.settings);
    try std.testing.expect(s.stage.player.waiting and s.switching);
    try std.testing.expectEqual(100, s.stage.display.shell_scale);

    try s.interrupt(a);
    try std.testing.expectEqual(.switch_cancelled, (try relay.decode(relay.Notice, a, try fixture.bridge.poll(a))).kind);
    try std.testing.expectEqual(120, s.stage.display.shell_scale);
    try std.testing.expectEqual(85, s.stage.display.balloon_scale);
    try s.openMenu(a, .{}, 0);
    var opened = fixture.bridge.take() orelse return error.MissingPopup;
    defer opened.memory.deinit();
    try std.testing.expect(!opened.popup.?.ghost_menu);
    try s.userControl(a, .{ .kind = .shell_scale, .number = 135 });
    const edit = try relay.decode(relay.Notice, a, try fixture.bridge.poll(a));
    try std.testing.expectEqual(135, edit.personal.?.shell_scale);
    try std.testing.expectEqual(3, edit.display_revision.?.shell_scale);
}

test "cached resident applies settings queued across suspension before resuming" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    try s.close(a, .{ .kind = .switch_ghost, .cache_enabled = true, .destination = .{ .name = "Other", .sakura = "B", .path = "/other" } });
    var next = fixture.bridge.config.settings;
    next.language = lang.currentCode();
    next.shell_scale = 115;
    next.display_revision.shell_scale = 1;
    fixture.bridge.queueSettings(.{ .settings = next });
    try s.applySettings(a, fixture.bridge.next().?.settings);
    try s.park(a);
    next.ghost_menu = false;
    fixture.bridge.queueSettings(.{ .settings = next });

    // Run the parked interpreter with a restore followed by a silent exit.
    var channel = Channel.init(s.io, s.gpa);
    defer channel.deinit();
    s.channel = &channel;
    var jobs: [2]relay.Job = undefined;
    fixture.bridge.jobs = .initBuffer(&jobs);
    var restore: relay.Request = .{ .arena = a, .command = .{ .signal = &.{ .kind = .cache_restore } } };
    var exit: relay.Request = .{ .arena = a, .command = .{ .signal = &.{ .kind = .reload } } };
    fixture.bridge.jobs.pushBackAssumeCapacity(.{ .request = &restore });
    fixture.bridge.jobs.pushBackAssumeCapacity(.{ .request = &exit });
    try s.loop();
    _ = try restore.result;
    _ = try exit.result;
    try std.testing.expect(!s.stage.ghost_menu);
    try std.testing.expectEqual(115, s.stage.display.shell_scale);
    try std.testing.expectEqual(1, s.stage.display_revision.shell_scale);
}

test "audio CD revocation while switching survives cache suspension and restoration" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    s.bridge.sound.allowDisc(s.io, true);
    try s.close(a, .{ .kind = .switch_ghost, .cache_enabled = true, .destination = .{ .name = "Other", .sakura = "B", .path = "/other" } });
    s.bridge.queueSettings(.{ .settings = .{} });
    try s.park(a);
    try std.testing.expect(s.cached);
    try s.notice(a, .{ .kind = .cache_restore });
    try s.restricted(a, "\\![sound,cdplay,7]", false, 0, false);
    try std.testing.expect(!s.cached and s.close_by == null and s.bridge.sound.disc_worker == null);
}

test "temporary Ghost menu cancellation replacement and replay cannot call or keep another instance" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const bridge = &fixture.bridge;
    s.stage.info.installed = &.{.{ .name = "Test", .path = "/another" }};
    try s.stage.publish(&s.properties, .{}, 0, &.{});
    var old = bridge.take().?;
    defer old.memory.deinit();
    var cmd = t.Control{ .kind = .call_temporary, .value = "/another", .site_serial = old.popup.?.serial };
    const tick = t.Input{ .kind = .tick };
    try std.testing.expectError(error.NativeMenuOnly, s.control(a, cmd));
    try bridge.post(.{ .input = tick, .control = cmd });
    try std.testing.expect(bridge.next() == null);
    try s.stage.publish(&s.properties, .{}, 0, &.{});
    var current = bridge.take().?;
    defer current.memory.deinit();
    bridge.active_menu.store(current.popup.?.serial, .release);
    try bridge.post(.{ .input = tick, .control = cmd });
    try std.testing.expect(bridge.next() == null);
    cmd.site_serial = current.popup.?.serial;
    try bridge.post(.{ .input = tick, .control = cmd });
    try s.consumeInput(a, bridge.next().?.input);
    try bridge.post(.{ .input = tick, .control = cmd });
    try std.testing.expect(bridge.next() == null);
    const request = try relay.decode(relay.Notice, a, try bridge.poll(a));
    try std.testing.expect(request.temporary and request.kind == .call_ghost and request.trigger == .manual);
    try std.testing.expectEqualStrings("/another", request.target);
    try s.stage.start("\\![call,ghost,another]", true, 0);
    try s.advance(0);
    try std.testing.expectEqualStrings("", try bridge.poll(a));
}

test "temporary Ghost on geometry-free Wayland restarts after remapping and cancelled native prompts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const bridge = &fixture.bridge;
    s.stage.temporary = true;
    const visible = t.Input{ .kind = .tick, .geometry = .{}, .can_position = false, .shell_visible = true };
    try s.gesture(a, .{ .input = visible });
    try s.checkTemporary(a, 0);
    try s.gesture(a, .{ .input = visible, .visibility_interrupted = true });
    try s.checkTemporary(a, 10000);
    try s.checkTemporary(a, 69999);
    try std.testing.expectEqualStrings("", try bridge.poll(a));
    try s.checkTemporary(a, 70000);
    try std.testing.expectEqual(.temporary_idle, (try relay.decode(relay.Notice, a, try bridge.poll(a))).kind);
    // The native dialog was dismissed five seconds before the initial expiry.
    try std.testing.expect(!try s.finishTemporary(a, &.{ .kind = .temporary_idle, .idle_allowed = true, .idle_limit_ms = 5000 }, 70000));
    try s.checkTemporary(a, 124999);
    try std.testing.expectEqualStrings("", try bridge.poll(a));
    try s.checkTemporary(a, 125000);
    try std.testing.expectEqual(.temporary_idle, (try relay.decode(relay.Notice, a, try bridge.poll(a))).kind);
    try std.testing.expect(try s.finishTemporary(a, &.{ .kind = .temporary_idle, .idle_allowed = true, .idle_limit_ms = 60000 }, 125000));
    try std.testing.expectEqualStrings("OnClose ", fixture.transitions.items);
}

test "temporary Ghost restarts idle time for silent private messages but not expired drafts" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const bridge = &fixture.bridge;
    s.stage.temporary = true;
    try s.gesture(a, .{ .input = .{ .kind = .tick, .shell_visible = true } });
    try s.checkTemporary(a, 0);
    try s.checkTemporary(a, 60000);
    try std.testing.expectEqual(.temporary_idle, (try relay.decode(relay.Notice, a, try bridge.poll(a))).kind);

    try bridge.queueMessenger(.{ .serial = 1, .body = "hello" });
    var item = (bridge.next() orelse return error.MissingMessage).messenger;
    item.expires = 60002;
    try s.deliverMessage(a, item, 60001);
    const reply = try relay.decode(relay.Notice, a, try bridge.poll(a));
    try std.testing.expectEqualStrings("", reply.chat_reply.?.text.?);
    try s.checkTemporary(a, 60001);
    try std.testing.expect(!try s.finishTemporary(a, &.{ .kind = .temporary_idle, .idle_allowed = true }, 60002));

    try bridge.queueMessenger(.{ .serial = 2, .body = "late" });
    item = (bridge.next() orelse return error.MissingMessage).messenger;
    item.expires = 120000;
    try s.deliverMessage(a, item, 120000);
    try std.testing.expect((try relay.decode(relay.Notice, a, try bridge.poll(a))).chat_reply.?.text == null);
    try s.checkTemporary(a, 120000);
    try std.testing.expectEqualStrings("", try bridge.poll(a));
    try s.checkTemporary(a, 120001);
    try std.testing.expectEqual(.temporary_idle, (try relay.decode(relay.Notice, a, try bridge.poll(a))).kind);
    try std.testing.expect(try s.finishTemporary(a, &.{ .kind = .temporary_idle, .idle_allowed = true }, 120001));
    try std.testing.expectEqualStrings("OnClose ", fixture.transitions.items);
}

test "temporary Ghost waits for a full visible idle minute and rechecks input before normal close" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const bridge = &fixture.bridge;
    s.stage.temporary = true;
    try s.checkTemporary(a, 0);
    try s.checkTemporary(a, 70000);
    try s.gesture(a, .{ .input = .{ .kind = .tick, .shell_visible = true } });
    try s.checkTemporary(a, 80000);
    try s.stage.start("wait\\x", false, 80001);
    try s.advance(80001);
    try s.checkTemporary(a, 150000);
    try s.interrupt(a);
    try s.checkTemporary(a, 160000);
    // The compositor has not acknowledged the minimize yet.
    for ([_]Session.MinimizeReason{ .script, .user }) |reason| {
        s.minimize_reason = reason;
        try s.checkTemporary(a, 219999);
        try std.testing.expect(s.temporary_since == null);
    }
    s.minimize_reason = .system;
    s.minimized = true;
    try s.checkTemporary(a, 220000);
    s.minimized = false;
    try s.checkTemporary(a, 230000);
    bridge.active_menu.store(7, .release);
    try s.checkTemporary(a, 290000);
    bridge.active_menu.store(0, .release);
    try s.checkTemporary(a, 300000);
    try s.checkTemporary(a, 359999);
    try std.testing.expectEqualStrings("", try bridge.poll(a));
    try s.checkTemporary(a, 360000);
    const expiry = try relay.decode(relay.Notice, a, try bridge.poll(a));
    try std.testing.expectEqual(.temporary_idle, expiry.kind);
    try s.stage.start("\\![open,inputbox,OnName,-1]", false, 360001);
    try s.advance(360001);
    try std.testing.expect(s.stage.prompt.active());
    try std.testing.expect(!try s.finishTemporary(a, &.{ .kind = .temporary_idle, .idle_allowed = true }, 360002));
    try s.checkTemporary(a, 500000);
    try std.testing.expect(!s.done and s.stage.prompt.active() and fixture.transitions.items.len == 0);
    s.stage.prompt.deinit(s.gpa);
    try s.checkTemporary(a, 510000);
    try s.checkTemporary(a, 570000);
    try std.testing.expectEqual(.temporary_idle, (try relay.decode(relay.Notice, a, try bridge.poll(a))).kind);
    try std.testing.expect(try s.finishTemporary(a, &.{ .kind = .temporary_idle, .idle_allowed = true }, 570000));
    try std.testing.expect(s.done);
    try std.testing.expectEqualStrings("OnClose ", fixture.transitions.items);
}

test "temporary Ghost retries expiry once after Messenger admission and deferred traffic drain" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const bridge = &fixture.bridge;
    s.stage.temporary = true;
    try s.gesture(a, .{ .input = .{ .kind = .tick, .shell_visible = true } });
    try s.checkTemporary(a, 0);
    try s.checkTemporary(a, 60000);
    try bridge.queueMessenger(.{ .serial = 1, .body = "private" });
    try std.testing.expectEqual(.temporary_idle, (try relay.decode(relay.Notice, a, try bridge.poll(a))).kind);
    const reply = relay.Notice{ .kind = .temporary_idle, .idle_allowed = true };
    try std.testing.expect(try bridge.deferForMessenger(&reply, try relay.encode(a, reply)));
    const peer = relay.Notice{ .kind = .activate };
    try std.testing.expect(try bridge.deferForMessenger(&peer, try relay.encode(a, peer)));
    try s.checkTemporary(a, 60001);
    bridge.releaseMessenger(bridge.next().?.messenger);
    try s.checkTemporary(a, 60002);
    try std.testing.expectEqualStrings("", try bridge.poll(a));
    bridge.releaseDeferred(bridge.next().?.deferred);
    try s.checkTemporary(a, 60003);
    try s.checkTemporary(a, 60004);
    try std.testing.expectEqual(.temporary_idle, (try relay.decode(relay.Notice, a, try bridge.poll(a))).kind);
    try std.testing.expect(!try bridge.deferForMessenger(&reply, try relay.encode(a, reply)));
    try std.testing.expect(try s.finishTemporary(a, &reply, 60005));
    try std.testing.expectEqualStrings("OnClose ", fixture.transitions.items);
}

test "temporary Ghost expiry of the last resident sends OnCloseAll before the silent OnClose fallback" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    s.stage.temporary = true;
    try s.gesture(a, .{ .input = .{ .kind = .tick, .shell_visible = true } });
    try s.checkTemporary(a, 0);
    try s.checkTemporary(a, 60000);
    try std.testing.expectEqual(.temporary_idle, (try relay.decode(relay.Notice, a, try fixture.bridge.poll(a))).kind);
    const reply = relay.Notice{ .kind = .temporary_idle, .idle_allowed = true, .idle_last = true };
    try std.testing.expect(try s.finishTemporary(a, &reply, 60000));
    try std.testing.expectEqualStrings("OnCloseAll OnClose ", fixture.transitions.items);
}

test "temporary Ghost ignores a cancelled close and a stale popup after catalog refresh" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const bridge = &fixture.bridge;
    s.stage.temporary = true;
    try s.gesture(a, .{ .input = .{ .kind = .tick, .shell_visible = true } });
    try s.checkTemporary(a, 0);
    try s.checkTemporary(a, 60000);
    try std.testing.expectEqual(.temporary_idle, (try relay.decode(relay.Notice, a, try bridge.poll(a))).kind);
    try std.testing.expect(!try s.finishTemporary(a, &.{ .kind = .temporary_idle, .idle_allowed = false }, 60000));
    try s.checkTemporary(a, 61000);
    bridge.pointer_held.store(true, .release);
    try s.checkTemporary(a, 121000);
    bridge.pointer_held.store(false, .release);
    try s.checkTemporary(a, 122000);
    try std.testing.expectEqualStrings("", try bridge.poll(a));
    try std.testing.expect(!s.done);
    s.stage.info.installed = &.{.{ .name = "B", .path = "/another" }};
    try s.stage.publish(&s.properties, .{}, 0, &.{});
    var view = bridge.take().?;
    defer view.memory.deinit();
    const cmd = t.Control{ .kind = .call_temporary, .value = "/another", .site_serial = view.popup.?.serial };
    bridge.active_menu.store(cmd.site_serial, .release);
    try s.notice(a, .{ .kind = .refresh, .inventory = &.{}, .result = .{ .items = &.{} } });
    try bridge.post(.{ .input = .{ .kind = .tick }, .control = cmd });
    try std.testing.expect(bridge.next() == null);
}

test "temporary Ghost keep cancels a pending expiry and never reboots the running Ghost" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    const bridge = &fixture.bridge;
    s.stage.temporary = true;
    try s.gesture(a, .{ .input = .{ .kind = .tick, .shell_visible = true } });
    try s.checkTemporary(a, 0);
    try s.checkTemporary(a, 60000);
    try std.testing.expectEqual(.temporary_idle, (try relay.decode(relay.Notice, a, try bridge.poll(a))).kind);
    try s.stage.publish(&s.properties, .{}, 0, &.{});
    var view = bridge.take().?;
    defer view.memory.deinit();
    try std.testing.expect(view.popup.?.temporary);
    const cmd = t.Control{ .kind = .keep_temporary, .site_serial = view.popup.?.serial };
    try std.testing.expectError(error.NativeMenuOnly, s.control(a, cmd));
    bridge.active_menu.store(cmd.site_serial, .release);
    try bridge.post(.{ .input = .{ .kind = .tick }, .control = cmd });
    bridge.active_menu.store(0, .release);
    try s.consumeInput(a, bridge.next().?.input);
    try std.testing.expectEqual(.kept_temporary, (try relay.decode(relay.Notice, a, try bridge.poll(a))).kind);
    try std.testing.expect(!try s.finishTemporary(a, &.{ .kind = .temporary_idle, .idle_allowed = true }, 61000));
    try s.checkTemporary(a, 70000);
    try s.checkTemporary(a, 140000);
    try std.testing.expect(!s.stage.temporary and !s.done);
    try std.testing.expectEqualStrings("", try bridge.poll(a));
    try std.testing.expectEqualStrings("", fixture.transitions.items);
}

test "resident reload cache refreshes properties before restore and the first call or switch" {
    const Capture = struct {
        session: *Session,
        called: bool,
        events: std.ArrayList(u8) = .empty,

        fn exchange(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const event = (try @import("protocol.zig").parse(a, raw)).get("ID") orelse return error.MissingEvent;
            try self.events.appendSlice(self.session.lifetime, event);
            try self.events.append(self.session.lifetime, ' ');
            const vars = try self.session.variables(a, false, null);
            const path = "%property[activeghostlist.index(1).path]";
            const update = "%property[currentghost.update_result]/%property[currentghost.update_time]";
            try std.testing.expectEqualStrings(if (self.called) "/caller" else path, try translate.expand(a, path, vars));
            try std.testing.expectEqualStrings(if (self.called) update else "updated/750", try translate.expand(a, update, vars));
            return "SHIORI/3.0 204 No Content\r\n\r\n";
        }
    };
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    s.stage.info.root = fixture.ghost.root;
    try s.notice(a, .{ .kind = .update_results, .updates = &.{.{ .path = fixture.ghost.root, .status = .checked, .time = 500 }} });
    const original = s.client;
    for ([_]bool{ true, false }) |called| {
        try s.park(a);
        var capture: Capture = .{ .session = s, .called = called };
        s.client = .{ .charset = "UTF-8", .context = &capture, .call = Capture.exchange };
        defer s.client = original;
        const restore: relay.Notice = .{
            .kind = .cache_restore,
            .origin = .{ .kind = if (called) .call else .change, .sakura = "B", .name = "Caller", .path = "/caller" },
            .others = if (called) &.{"B\x010\x0110"} else &.{},
            .active = if (called) &.{.{ .name = "Caller", .path = "/caller", .sakura = "B", .metadata = &.{ .craftmanw = "Author" } }} else &.{},
            .updates = if (called) &.{} else &.{.{ .path = fixture.ghost.root, .status = .updated, .time = 750 }},
        };
        {
            var packet = Arena.init(std.testing.allocator);
            defer packet.deinit();
            const temp = packet.allocator();
            const notice = try relay.decode(relay.Notice, temp, try relay.encode(temp, restore));
            _ = try s.handle(temp, .{ .signal = &notice });
        }
        try s.notice(a, .{ .kind = .peers, .others = restore.others, .active = restore.active });
        if (!called) {
            try s.notice(a, .{ .kind = .activity, .activity = .{}, .updates = &.{} });
            const update = "%property[currentghost.update_time]";
            try std.testing.expectEqualStrings(update, try translate.expand(a, update, try s.variables(a, false, null)));
        }
        try std.testing.expectEqualStrings(if (called) "OnCacheRestore OnGhostCalled OnBoot otherghostname " else "OnCacheRestore OnGhostChanged OnBoot otherghostname ", capture.events.items);
    }
}

test "resident reload cache parks a switching ghost without a second boot or stale timers" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var fixture: ExplorerTest = undefined;
    try fixture.init(a, tmp.dir);
    defer fixture.deinit();
    const s = &fixture.session;
    try s.stage.start("\\![timerraise,200,1,OnTick]old", false, 0);
    try s.advance(0);
    // Switching away can overtake a reset before the supervisor polls it.
    try s.userControl(a, .{ .kind = .ghost_options, .value = "reset_display" });
    try s.userControl(a, .{ .kind = .shell_scale, .number = 146 });
    try fixture.bridge.queueMessenger(.{ .serial = 7, .body = "stale" });
    const change: relay.Notice = .{ .kind = .switch_ghost, .cache_enabled = true, .destination = .{ .name = "Other", .sakura = "B", .path = "/other" } };
    try std.testing.expect(try fixture.bridge.deferForMessenger(&change, try relay.encode(a, change)));
    try s.deferredNotice(a, fixture.bridge.next().?.deferred);
    try s.park(a);
    try std.testing.expect(s.cached and !s.done);
    try std.testing.expect(s.timers.next() == null);
    var hidden = fixture.bridge.take().?;
    defer hidden.memory.deinit();
    try std.testing.expectEqual(0, hidden.scene.actors[0].scope);
    try std.testing.expectEqual(-1, hidden.scene.actors[0].surface);
    try std.testing.expectEqual(-1, hidden.scene.actors[0].balloon);
    try std.testing.expectError(error.GhostStopped, s.handle(a, .{ .frame = .{ .kind = .script, .payload = "remote" } }));
    const restore: relay.Notice = .{ .kind = .cache_restore, .temporary = true, .manager_proxy = false, .activity = .{ .ghost = &.{
        .{ .pack = .{ .name = "Other", .path = "/other" }, .boots = 1 },
        .{ .pack = .{ .name = "Test", .path = fixture.ghost.root }, .boots = 3 },
    } } };
    try std.testing.expect(!try fixture.bridge.deferForMessenger(&restore, try relay.encode(a, restore)));
    try s.notice(a, restore);
    const query = "%property[history.ghost.index(0).name]/%property[history.ghost.index(1).name]/%property[rateofuselist(Test).boottime]";
    try std.testing.expectEqualStrings("Test/Other/3", try translate.expand(a, query, try s.variables(a, false, null)));
    try std.testing.expect(!s.cached and !s.done and s.close_by == null);
    drainDisplay(a, s);
    try std.testing.expectEqual(100, s.stage.display.shell_scale);
    try s.userControl(a, .{ .kind = .shell_scale, .number = 125 });
    try std.testing.expectEqual(125, s.stage.display.shell_scale);
    try s.stage.publish(&s.properties, .{}, 0, &.{});
    var restored = fixture.bridge.take() orelse return error.MissingMenu;
    defer restored.memory.deinit();
    try std.testing.expect(restored.popup.?.manager_proxy == false);
    try std.testing.expect(restored.popup.?.temporary);
    try std.testing.expectEqualStrings("OnGhostChanging OnClose OnCacheSuspend OnCacheRestore ", fixture.transitions.items);
}

pub fn serve(bridge: *relay.Bridge, exe: Bytes, g: *const Ghost, lifetime: Allocator) void {
    defer bridge.finish();
    var channel = Channel.init(bridge.io, bridge.gpa);
    defer channel.deinit();
    channel.load(lifetime, exe, g, bridge.config.wine_prefix) catch |err| {
        bridge.failure = err;
        return;
    };
    var self: Session = .{
        .io = bridge.io,
        .gpa = bridge.gpa,
        .exe = exe,
        .bridge = bridge,
        .channel = &channel,
        .lifetime = lifetime,
        .plugins = .{ .wine_prefix = bridge.config.wine_prefix, .developer = bridge.config.settings.developer },
        .inspector = .{ .unlocked = bridge.config.settings.developer and !bridge.config.headless },
        .client = .{
            .context = &channel,
            .call = Channel.exchange,
            .charset = g.charset,
            .startup_default = g.startup_default,
            .legacy = g.legacy,
            .trace = bridge.config.trace or bridge.config.settings.trace_shiori,
        },
        .stage = Stage.init(bridge, g) catch |err| {
            bridge.failure = err;
            return;
        },
        .peers = .init(bridge.gpa),
        .observer = .init(bridge.gpa),
    };
    defer self.deinit();
    self.startup() catch |err| {
        bridge.failure = err;
        return;
    };
    self.client.startup_default = null;
    bridge.booted.set(bridge.io);
    self.loop() catch |err| {
        self.vanish.reset(self.gpa);
        std.log.err("{s} session: {t}", .{ g.name, err });
        bridge.signal(lifetime, .{ .kind = .failed }) catch {};
    };
    if (self.vanish.phase != .finished) self.reportDeparture() catch |err| std.log.warn("Ghost departure: {t}", .{err});
    self.teardown(lifetime) catch |err| {
        std.log.warn("SHIORI teardown: {t}", .{err});
        if (self.vanish.phase == .finished) bridge.signal(lifetime, .{ .kind = .failed }) catch {};
    };
}

const Hover = struct { generation: u64, scope: u32, label: u32, revision: u64, choice_revision: u64, anchor: bool, external: bool, at: ?u64, biff: bool = false, confidential: bool = false, suppress_log: bool = false, desktop_allowed: bool = false, voice_generation: ?u64 = null, mode: Mode = .restricted_link };
const Session = struct {
    io: Io,
    gpa: Allocator,
    exe: Bytes,
    bridge: *relay.Bridge,
    channel: ?*Channel = null,
    translators: reloads.Translators = .{},
    parking: bool = false,
    cached: bool = false,
    deferred_settings: ?relay.SettingsUpdate = null,
    lifetime: Allocator,
    cause: u8 = 0,
    client: events.Client,
    stage: Stage,
    properties: Properties = .{},
    status_events: @import("statusfeed.zig").Pending = .{},
    update_memory: ?Arena = null,
    plugins: Plugins = .{},
    inspector: inspector.State = .{},
    inspector_memory: ?Arena = null,
    timers: directives.Timers = .{},
    archives: @import("script_archive.zig").Queue = .{},
    web: @import("web.zig").Manager = .{},
    sntp: sntp.Manager = .{},
    web_root: ?u64 = null,
    bin_allowed: ?u64 = null,
    bin_pending: ?struct { generation: u64, at: u64 } = null,
    upgrade_generation: ?u64 = null,
    web_caller_confidential: bool = false,
    asset_requests: assets.PendingList = .{},
    peers: Arena,
    movement_peers: []const window_move.Peer = &.{},
    movement_memory: ?Arena = null,
    observer: Arena,
    power: @import("platform/power.zig").Monitor = .{},
    reserved_packages: []const Bytes = &.{},
    reservation_memory: ?Arena = null,
    pending_shell: ?struct { path: Bytes, generation: u64, user: bool, cause: u8 } = null,
    display_reset_pending: bool = false,
    deferred_display: std.Deque(DisplayGesture) = .empty,
    scaling_due: ?u64 = null,
    talk: ?t.Event = null,
    calendar_speaking: bool = false,
    calendar_resume: ?u64 = null,
    pending_drop: ?drops.Pending = null,
    install_feedback: std.Deque(Bytes) = .empty,
    install_feedback_bytes: usize = 0,
    install_feedback_at: ?u64 = null,
    capturing_install: bool = false,
    playing_install: bool = false,
    headlines: ?struct {
        memory: Arena,
        pages: []const t.Event,
        depth: u8,
        due: ?u64 = null,
    } = null,
    listen_talk: enum { disabled, before, after } = .disabled,
    listen_surface: bool = false,
    username: Bytes = "",
    install_names: @import("nar/requests.zig").Names = .{},
    private_username: bool = false,
    user_grant: ?profile_data.Grant = null,
    user_memory: ?Arena = null,
    clock_second: i64 = 0,
    hour_pending: bool = false,
    idle_from: u64 = 0,
    temporary_since: ?u64 = null,
    temporary_pending: bool = false,
    screen: t.Point = .{},
    geometry: screen.State = .{},
    handles: [t.max_scopes]t.WindowHandles = undefined,
    offscreen: bool = false,
    shell_visible: bool = false,
    minimized: bool = false,
    minimize_reason: MinimizeReason = .system,
    placed_scopes: usize = 0,
    os_window: @import("platform/os_events.zig").WindowState = .{},
    connectivity: @import("platform/connectivity.zig").History = .{},
    timeout_at: ?u64 = null,
    sstp_talk: bool = false,
    desktop_blocked: bool = false,
    desktop_remaining: u8 = 0,
    pending_biff: ?struct {
        memory: Arena,
        checks: biff.Pending,
        depth: u8,
        due: ?u64 = null,
    } = null,
    // Stack-scoped, unlike the current page: a nested handler can replace
    // that page while its caller still has ValueNotify commands to process.
    confidential_context: bool = false,
    saved_public: Bytes = "",
    boot_pending: bool = false,
    awaiting_peer: bool = false,
    switching: bool = false,
    switch_script: ?Bytes = null,
    // Dynamic dispatch scope for nested ValueNotify, translation and
    // script controls; never infer user input from the callback ID.
    suppress_log: bool = false,
    synthesis: ?voice.Synthesis = null,
    recognition_scope: ?u32 = null,
    voice_reply: ?voice.Replies = null,
    // Set only while dispatching a callback caused by a recognition talk.
    voice_origin: ?u64 = null,
    update_context: bool = false,
    restore_at: ?u64 = null,
    close_by: ?u64 = null,
    vanish: @import("vanish.zig").Dialogue = .{},
    done: bool = false,
    reload: bool = false,
    // The synchronous nesting cap covers ValueNotify. The causal cap crosses
    // await points, programs and peer IPC, not unrelated timers or clicks.
    nesting: u8 = 0,
    depth: u8 = 0,
    exchanges_left: u16 = 128,
    bytes_left: usize = ipc.max_payload,
    pointer: t.Hit = .{},
    pointer_touch: bool = false,
    pointer_at: ?u64 = null,
    clicks: pointing.Clicks = .{},
    stroke: pointing.Stroke = .{},
    feedback_id: ?u64 = null,
    hover: ?Hover = null,

    fn deinit(self: *Session) void {
        if (self.inspector_memory) |*memory| memory.deinit();
        self.power.deinit(self.io);
        self.cancelShell();
        self.inspector.clearScripts();
        self.deferred_display.deinit(self.gpa);
        self.bridge.sound.stop(self.io, self.gpa);
        self.archives.deinit();
        self.web.deinit();
        self.vanish.reset(self.gpa);
        if (self.synthesis) |provider| provider.deinit();
        self.cancelVoiceReply();
        self.sntp.cancel(self.io);
        self.cancelHeadlines();
        self.cancelBiff();
        drops.cancel(&self.pending_drop);
        self.cancelInstallation();
        self.install_feedback.deinit(self.gpa);
        self.releasePackages();
        self.timers.deinit(self.gpa);
        self.asset_requests.deinit(self.gpa);
        self.plugins.deinit(self.io, self.gpa);
        self.translators.close(self.io);
        self.properties.deinit(self.gpa);
        self.status_events.deinit();
        if (self.update_memory) |*mem| mem.deinit();
        self.geometry.deinit(self.gpa);
        if (self.movement_memory) |*mem| mem.deinit();
        self.stage.deinit();
        self.peers.deinit();
        self.observer.deinit();
        if (self.user_memory) |*mem| mem.deinit();
        self.gpa.free(self.username);
        self.gpa.free(self.saved_public);
        self.install_names.deinit(self.gpa);
        self.gpa.free(self.pointer.region.name);
        self.stroke.name.deinit(self.gpa);
        if (self.switch_script) |script| self.gpa.free(script);
    }

    /// Always unload, even if OnDestroy failed. A normal-ended bridge alone
    /// is not permission to recycle; only successful teardown emits readiness.
    fn teardown(self: *Session, a: Allocator) !void {
        const channel = self.channel.?;
        if (channel.disconnection == null and channel.loaded) self.inspector.reset(a, self.inspectorDispatcher());
        const destroyed: anyerror!void = if (channel.disconnection) |err|
            err
        else if (channel.loaded and self.client.legacy == null)
            lifecycle.destroy(a, self.dispatcher(), self.reload)
        else {};
        const unloaded: anyerror!void = if (channel.backend) |*backend| backend.shutdown(self.io) else {};
        channel.backend = null;
        channel.loaded = false;
        try destroyed;
        try unloaded;
        try self.vanish.report(self.bridge, a);
    }

    fn dispatcher(self: *Session) t.Dispatcher {
        return .{ .context = self, .call = dispatch, .charset = self.client.charset };
    }

    fn dispatch(ctx: *anyopaque, a: Allocator, event: t.Event) anyerror!t.Answer {
        const self: *Session = @ptrCast(@alignCast(ctx));
        const input = if (event.base != null and is(event.base.?, "OnBoot")) try ghost_peers.forRecipient(a, event, self.client.charset) else event;
        return self.fire(a, input, .replace, self.cause);
    }

    fn clockHost(self: *Session) sntp.Host {
        return .{
            .bridge = self.bridge,
            .ghost = self.stage.g.root,
            .generation = &self.stage.generation,
            .dispatcher = .{ .context = self, .call = clockDispatch },
        };
    }

    fn clockDispatch(ctx: *anyopaque, a: Allocator, event: t.Event) anyerror!t.Answer {
        const self: *Session = @ptrCast(@alignCast(ctx));
        return self.fire(a, event, .sntp_reply, 1);
    }

    fn mailProvider(self: *Session) biff.Provider {
        return self.stage.mailProvider(self.client.charset);
    }

    fn startup(self: *Session) !void {
        // A startup ValueNotify can raise a greeting with a cached name
        // before OnNotifyUserInfo. Unknown history must be private too.
        self.user_grant = self.bridge.config.personal.user_info;
        self.private_username = self.bridge.config.preferences_unavailable or self.user_grant != null;
        // Config outlives the interpreter. Establish the lock before even
        // OnInitialize can return a program that switches a package.
        self.reserved_packages = self.bridge.config.reserved_packages;
        try self.checkReservations(self.reserved_packages);
        var pool = Arena.init(self.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        const now = relay.time(self.io);
        self.idle_from = now;
        self.clock_second = Io.Clock.real.now(self.io).toSeconds();
        self.plugins.dispatcher = self.dispatcher();
        self.power.start(self.io, self.gpa) catch |err| std.log.warn("power monitor: {t}", .{err});
        self.plugins.activity = .{ .context = self, .record = recordPlugin };
        try self.stage.activate(a, now);
        const info = self.stage.info;
        const log = &self.properties.activity;
        try log.replace(self.gpa, self.bridge.config.activity);
        try log.boot(self.gpa, .{ .path = self.stage.g.root, .name = info.name, .sakura = info.sakura, .kero = info.kero }, info.balloon, info.reload, now);
        try self.initializeEngine(a, info.reload, true, now);
        if (!self.bridge.config.headless) try self.connectivity.poll(self.io, a, self.dispatcher(), true);
        try self.boot(a);
        // Layout consumes defaults once, at the first visible Shell. Run
        // the ordinary bounded playback pass before exposing that frame,
        // so leading OnBoot commands apply even on a fast display thread.
        if (!self.bridge.config.headless and self.stage.player.busy) self.playback(a);
        try self.publish(a, null, 0, &.{});
    }

    fn boot(self: *Session, a: Allocator) !void {
        const generation = self.stage.generation;
        try upgrade.boot(a, self.dispatcher(), self.stage.info, self.bridge.config.personal.baseware_version);
        if (self.stage.info.origin) |origin| {
            const speaking = self.stage.generation != generation and self.stage.player.busy;
            self.boot_pending = origin.kind == .call and speaking;
            if (!self.boot_pending) try self.reportBoot(a, if (speaking) self.publicScript() else "");
        }
    }

    fn initializeEngine(self: *Session, a: Allocator, reloaded: bool, startup_name: bool, now: u64) !void {
        const monitor = self.properties.monitor(self.io);
        var info = self.stage.info;
        info.reload = reloaded;
        if (try lifecycle.initialize(a, self.dispatcher(), info)) |engine|
            self.inspector.engine = try engine.retain(self.inspectorAllocator());
        if (startup_name) {
            if (self.bridge.config.bin_snapshot) |snapshot| _ = try self.send(a, try snapshot.initial(a));
        }
        if (!info.legacy) {
            try monitor.notify(self.io, a, self.dispatcher(), self.client.charset);
            try self.mailProvider().notify(a, self.dispatcher());
            const ranking = history.Ranking.init(self.properties.activity.view().ghost, now);
            try ranking.notify(a, self.dispatcher(), info.installed, self.client.charset);
            try self.languageChanged(a, true);
            _ = try self.send(a, try self.stage.outfit.wardrobe.info(a, self.client.charset));
            if (try @import("balloon/font_info.zig").event(a, self.client.charset)) |fonts| _ = try self.send(a, fonts);
        }
        if (startup_name) try self.power.poll(self.io, a, self.dispatcher(), self.client.charset, true);
        try self.notifyVoice(a);
        // Reloads use the latest committed grant, never the launch copy. A
        // descriptor refresh may have changed the identity of the recipient.
        if (!startup_name) if (self.user_grant) |*grant| {
            if (grant.info != null) grant.info = grant.authorized(try profile_data.Owner.current(self.io, self.stage.g));
        };
        try self.userInfo(a, self.user_grant);
        if (self.private_username) return;
        if (startup_name) {
            if (self.username.len != 0) self.bridge.public_username_json = try relay.encode(self.lifetime, self.username);
        } else {
            // The configure reply belongs to startup. An empty live update
            // retires the previous engine's name (including a 204 response).
            try self.bridge.signal(a, .{ .kind = .public_username, .target = self.username });
        }
    }

    fn inspectorAllocator(self: *Session) Allocator {
        if (self.inspector_memory == null) self.inspector_memory = Arena.init(self.gpa);
        return self.inspector_memory.?.allocator();
    }

    fn online(self: *const Session) bool {
        return if (self.channel) |channel| channel.loaded else true;
    }

    fn engineControl(self: *Session, a: Allocator, op: reloads.Operation) !bool {
        const channel = self.channel orelse return false;
        const published = !self.private_username and self.username.len != 0;
        errdefer if (published and !channel.loaded) {
            self.bridge.signal(a, .{ .kind = .public_username }) catch |err| std.log.warn("username withdrawal: {t}", .{err});
        };
        if (channel.loaded) {
            if (op == .load) return false;
            self.inspector.reset(a, self.inspectorDispatcher());
            try lifecycle.destroy(a, self.dispatcher(), true);
        } else if (op == .unload) return false;
        // Even after a full Ghost reset, OnDestroy can issue more sound
        // commands. Retire those before handing callbacks to a new engine.
        self.bridge.sound.beginShutdown(self.io, self.gpa);
        if (channel.loaded) {
            try channel.unload(a, self.stage.g);
            self.inspector.clearScripts();
            self.inspector = .{ .unlocked = self.inspector.unlocked };
            if (self.inspector_memory) |*memory| _ = memory.reset(.free_all);
            self.gpa.free(self.username);
            self.username = "";
            if (op == .unload) {
                if (published) try self.bridge.signal(a, .{ .kind = .public_username });
                return true;
            }
        }
        // SHIOLINK always goes through Backend.spawn, which checks its
        // executable both here and on the very first launch.
        if (self.stage.g.transport != .shiolink) try @import("ghost.zig").checkBackend(self.io, a, self.stage.g);
        try channel.load(a, self.exe, self.stage.g, self.bridge.config.wine_prefix);
        errdefer channel.unload(a, self.stage.g) catch channel.deinit();
        try self.initializeEngine(a, true, false, relay.time(self.io));
        return true;
    }

    fn resourceControl(self: *Session, a: Allocator, command: reloads.Command, now: u64) !bool {
        const stage = &self.stage;
        if (self.close_by != null or self.done or stage.player.external) return false;
        const selection: reloads.Selection = switch (command) {
            .shiori => |op| return self.engineControl(a, op),
            .makoto => |op| return self.translators.change(op, a, stage, self.exe),
            .shell => .{ .shell = true },
            .balloon => .{ .balloon = true },
            .descript => |selection| selection,
            .ghost => .all,
        };
        if ((selection.shell and self.reserved(stage.info.shell.path)) or
            (selection.balloon and self.reserved(stage.info.balloon.path)) or
            (selection.ghost and self.reserved(stage.g.root))) return false;
        try stage.reread(a, selection, switch (command) {
            .ghost => .{ .ghost = .{ .synthesis = self.synthesis != null } },
            .shell => .shell,
            else => .descriptors,
        }, now);
        // The resident Explorer owns cached headline/plugin rows. Plugins
        // resolve their descriptors again on every dispatch, not on a timer.
        try self.bridge.signal(a, .{
            .kind = .descriptors_changed,
            .descriptors = selection,
            .others = &.{ stage.info.name, stage.info.sakura, stage.info.kero, stage.g.descriptor_sakura },
            .cache_enabled = @import("ghost.zig").cacheEnabled(stage.g),
            .package_uuid = stage.g.package_uuid,
            .metadata = stage.info.metadata,
        });
        if (command == .ghost) {
            try self.finishTalk(a, true);
            self.cancelShell();
            self.cancelInstallation();
            self.placed_scopes = 0;
            self.timers.deinit(self.gpa);
            // A script reload resets engine-local settings, not profile history.
            const activity = self.properties.activity;
            self.properties.activity = .{};
            self.properties.deinit(self.gpa);
            self.properties.activity = activity;
            self.cancelVoiceReply();
            stage.prompt.deinit(self.gpa);
            self.timeout_at = null;
            self.restore_at = null;
            self.hover = null;
            self.revokeMenuActions();
            self.abortVanish(a);
            self.web.deinit();
            self.web_root = null;
            self.archives.cancel();
            self.bridge.sound.beginShutdown(self.io, self.gpa);
            self.cancelPointer();
            self.listen_talk = .disabled;
            self.listen_surface = false;
            try self.bridge.signal(a, .{ .kind = .surface, .ids = stage.player.surfaces() });
            const reloaded = try self.engineControl(a, .reload);
            if (self.translators.active()) {
                _ = self.translators.change(.reload, a, stage, self.exe) catch |err| {
                    self.translators.close(self.io);
                    if (err == error.OutOfMemory or err == error.Canceled) return err;
                    std.log.warn("MAKOTO reload: {t}", .{err});
                    return reloaded;
                };
            }
            return reloaded;
        }
        return true;
    }

    fn publish(self: *Session, a: Allocator, popup: ?t.Point, scope: u32, resources: []const t.Resource) !void {
        if (self.bridge.config.headless) return;
        // Player slots are append-only. Ask once per scope, including late
        // charN entries. A reset can reuse the numbers without re-entering SHIORI.
        const player = &self.stage.player;
        while (self.placed_scopes < player.count) : (self.placed_scopes += 1) {
            const slot = &player.scopes[self.placed_scopes];
            slot.default_position = t.DefaultPosition.load(a, self.dispatcher(), slot.id, player.external) catch |err| switch (err) {
                error.EventChainLimit => .{},
                else => return err,
            };
        }
        try self.stage.publish(&self.properties, popup, scope, resources);
    }

    fn publicScript(self: *const Session) Bytes {
        const player = &self.stage.player;
        if (player.confidential or player.external or std.mem.findAny(u8, player.source, "\r\n\x00") != null) return "";
        return player.source;
    }

    // Only keep a copy when clearing or replacing a public script with
    // non-shareable material. Ordinary speech already owns its source.
    fn savePublic(self: *Session) !void {
        const script = self.publicScript();
        if (script.len == 0) return;
        const copy = try self.gpa.dupe(u8, script);
        self.gpa.free(self.saved_public);
        self.saved_public = copy;
    }

    fn reportBoot(self: *Session, a: Allocator, script: Bytes) !void {
        try self.bridge.signal(a, .{ .kind = .peer_boot, .event = try ghost_peers.booted(a, self.stage.info, script) });
    }

    fn reportDeparture(self: *Session) !void {
        if (self.reload) return;
        const current = self.publicScript();
        self.bridge.final_report = try relay.encode(self.gpa, relay.Notice{
            .kind = .stopped,
            .shell = self.stage.info.shell.name,
            .script = if (self.switching) self.switch_script orelse current else if (current.len != 0) current else self.saved_public,
        });
    }

    fn notifyVoice(self: *Session, a: Allocator) !void {
        _ = try self.send(a, voice.status(.synthesis, self.synthesis != null, true));
        _ = try self.send(a, voice.status(.recognition, self.recognition_scope != null, true));
    }

    fn stopSynthesis(self: *Session, a: Allocator) !void {
        const provider = self.synthesis orelse return;
        provider.deinit();
        self.synthesis = null;
        self.stage.player.reading.enabled = false;
        self.stage.player.reading.discard();
        _ = try self.send(a, voice.status(.synthesis, false, false));
    }

    fn voiceResult(self: *Session, a: Allocator, msg: relay.Notice) !void {
        if (self.recognition_scope != msg.scope) return;
        self.recognition_scope = null;
        const name = switch (msg.scope) {
            0 => self.stage.info.sakura,
            1 => self.stage.info.kero,
            else => "",
        };
        const generation = self.stage.generation;
        const event = try voice.word(a, msg.scope, msg.target, name, self.client.charset);
        if (event) |ev| {
            self.voice_origin = generation;
            defer self.voice_origin = null;
            _ = self.send(a, ev) catch |err| {
                _ = self.send(a, voice.status(.recognition, false, false)) catch |failure| std.log.warn("voice status: {t}", .{failure});
                return err;
            };
        }
        // Keep the GET and ValueNotify calls synchronous, but collect *all*
        // resulting speech, including nested raises, behind the word reply.
        if (generation != self.stage.generation) {
            self.stage.player.voice_generation = self.stage.generation;
            self.voice_reply = .{ .generation = self.stage.generation, .memory = .init(self.gpa) };
        }
        errdefer self.cancelVoiceReply();
        _ = try self.send(a, voice.status(.recognition, false, false));
        if (self.voice_reply) |*pending| {
            pending.collecting = false;
            if (pending.talks.items.len == 0) self.cancelVoiceReply();
        }
    }

    fn cancelVoiceReply(self: *Session) void {
        if (self.voice_reply) |*reply| reply.memory.deinit();
        self.voice_reply = null;
    }

    fn resumeVoice(self: *Session, a: Allocator, now: u64) !void {
        const pending = if (self.voice_reply) |*p| p else return;
        const player = &self.stage.player;
        if (player.voice_generation != pending.generation) return self.cancelVoiceReply();
        if (now < (pending.due orelse return) or player.busy or player.choices() or self.stage.prompt.active()) return;
        const talk = pending.talks.items[pending.next];
        pending.next += 1;
        pending.due = null;
        errdefer self.cancelVoiceReply();
        try self.replaceTalk(a, .{ .event = talk.event, .script = talk.script, .external = talk.external, .depth = talk.depth, .voice_generation = pending.generation });
        if (pending.next == pending.talks.items.len) self.cancelVoiceReply();
    }

    fn userInfo(self: *Session, a: Allocator, grant: ?profile_data.Grant) !void {
        self.gpa.free(self.username);
        self.username = "";
        if (grant != null) self.private_username = true;
        var info: profile_data.Info = .{};
        if (grant) |saved| {
            if (saved.info != null) info = saved.authorized(try profile_data.Owner.current(self.io, self.stage.g)) orelse return error.StaleSelection;
        }
        const event = try profile_data.notification(a, info, self.client.charset);
        // SHIORI/2.x uses silent GET Sentence for event notifications. Avoid
        // introducing a new legacy sentence when no grant has ever existed.
        if (!self.stage.info.legacy or grant != null) _ = try self.send(a, event);
        const fallback = event.refs[0].?;
        if (self.private_username and fallback.len == 0) return;
        const name = try self.send(a, .{ .id = "username", .confidential = self.private_username });
        const value = if (name.status == 200 and !name.external) name.value orelse fallback else fallback;
        if (value.len > 4096 or std.mem.findAny(u8, value, "\r\n\x00") != null) return;
        self.username = try self.gpa.dupe(u8, value);
    }

    fn languageChanged(self: *Session, a: Allocator, initial: bool) !void {
        const code = lang.currentCode();
        const dir = lang.currentDirectory();
        const charset = @import("charset.zig");
        const label = lang.text(.name);
        const name = if (charset.check(label, self.client.charset)) |_| label else |_| code.slice();
        const folder = if (std.mem.findAny(u8, dir, "\r\n") == null and std.unicode.utf8ValidateSlice(dir) and
            (if (charset.check(dir, self.client.charset)) |_| true else |_| false)) dir else "";
        _ = try self.send(a, .{ .id = "OnLanguageChange", .notify = initial, .refs = &.{ name, code.slice(), folder, "" } });
    }

    // Profile-only changes refresh properties without another otherghostname.
    fn replacePeers(self: *Session, msg: relay.Notice) !bool {
        const old = self.stage.info;
        const unchanged = old.others.len == msg.others.len and for (msg.others, old.others) |left, right| {
            if (!is(left, right)) break false;
        } else true;
        if (unchanged and msg.active.len == old.active.len) {
            for (msg.active, old.active) |left, right| {
                if (!left.same(right)) break;
            } else return false;
        }
        var next = Arena.init(self.gpa);
        errdefer next.deinit();
        const owner = next.allocator();
        const names = try owner.alloc(Bytes, msg.others.len);
        for (names, msg.others) |*dst, src| dst.* = try owner.dupe(u8, src);
        const active = try owner.alloc(t.ActiveGhost, msg.active.len);
        for (active, msg.active) |*dst, src| dst.* = try src.copy(owner);
        self.peers.deinit();
        self.peers = next;
        self.stage.info.active = active;
        self.stage.info.others = names;
        return !unchanged;
    }

    fn notifyPeers(self: *Session, a: Allocator) !void {
        _ = try self.send(a, .{ .id = "otherghostname", .notify = true, .refs = try refs(a, self.stage.info.others) });
    }

    fn replaceUpdates(self: *Session, msg: relay.Notice) !void {
        const updates = msg.updates orelse return;
        var next = Arena.init(self.gpa);
        errdefer next.deinit();
        const owner = next.allocator();
        const results = try owner.dupe(@import("explorer/profile.zig").Result, updates);
        for (results) |*result| {
            result.path = try owner.dupe(u8, result.path);
            result.reason = "";
        }
        if (self.update_memory) |*old| old.deinit();
        self.update_memory = next;
        self.stage.info.updates = results;
    }

    fn variables(self: *Session, a: Allocator, external: bool, confidential: ?*bool) !t.Variables {
        self.properties.pointer = self.stage.pointerState();
        self.properties.cursor = self.bridge.cursorPosition();
        self.properties.balloon_stage = &self.stage;
        var vars = try self.properties.variables(self.io, a, self.stage.info, self.screen, self.username, .{
            .player = &self.stage.player,
            .characters = &self.stage.outfit.characters,
            .status = try self.status(a),
            .external = external,
            .extensions = if (external) null else self.dispatcher(),
            .confidential = confidential,
        });
        vars.lastghostname = self.install_names.ghost;
        vars.lastobjectname = self.install_names.object;
        return vars;
    }

    fn status(self: *Session, a: Allocator) !Bytes {
        const stage = &self.stage;
        var displayed: [t.max_scopes]?u32 = @splat(null);
        const installed = stage.info.balloon.path.len != 0;
        if (installed) for (stage.player.scopes[0..stage.player.count], 0..) |*actor, i| {
            if (stage.player.balloonVisible(i)) displayed[i] = stage.balloon_metrics.read(stage, actor.id, "num");
        };
        const flags = try stage.player.status(a, if (installed) &displayed else null);
        const opening: Bytes = switch (self.stage.prompt.mode) {
            .input => "opening(input)",
            .communicate => "opening(communicate)",
            .teach => "opening(teach)",
            .closed, .awaiting_teach => "",
        };
        var parts: [4]Bytes = undefined;
        var n: usize = 0;
        for ([_]Bytes{ flags, opening, self.stage.player.dialogue_mode.status(), if (self.minimized) "minimizing" else "" }) |part| {
            if (part.len == 0) continue;
            parts[n] = part;
            n += 1;
        }
        return switch (n) {
            0 => "",
            1 => parts[0],
            else => std.mem.join(a, ",", parts[0..n]),
        };
    }

    fn send(self: *Session, a: Allocator, event: t.Event) anyerror!t.Answer {
        return self.fire(a, event, .replace, self.cause);
    }

    fn inspectorDispatcher(self: *Session) t.Dispatcher {
        return .{ .context = self, .call = inspectRequest };
    }

    // Inspector replies are data, never a source of scripts, ValueNotify,
    // peer events or input callbacks. Share the normal exchange budget.
    fn inspectRequest(ctx: *anyopaque, a: Allocator, event: t.Event) anyerror!t.Answer {
        const self: *Session = @ptrCast(@alignCast(ctx));
        if (self.cause > max_depth or self.nesting >= 8) return error.EventChainLimit;
        var ev = event;
        ev.status = try self.status(a);
        return self.exchange(a, ev, .replace);
    }

    fn exchange(self: *Session, a: Allocator, ev: t.Event, mode: Mode) !t.Answer {
        // A native popup walks a fixed set of keys, not a script-selected
        // event chain. Only those top-level reads are outside the causal
        // count. Response bytes and nested ValueNotify still share limits.
        if (mode != .menu_resource) {
            if (self.exchanges_left == 0) return error.EventChainLimit;
            self.exchanges_left -= 1;
        }
        self.bridge.requesting_since.store(relay.time(self.io), .release);
        defer self.bridge.requesting_since.store(0, .release);
        const answer = try self.client.request(a, ev);
        if (answer.raw.len > self.bytes_left) return error.EventChainLimit;
        self.bytes_left -= answer.raw.len;
        return answer;
    }

    fn fire(self: *Session, a: Allocator, event: t.Event, mode: Mode, depth: u8) anyerror!t.Answer {
        if (inspector.reserved(event.id)) return error.DeveloperOnly;
        if (!self.online()) return .{};
        if (depth > max_depth or self.nesting >= 8) return error.EventChainLimit;
        self.nesting += 1;
        defer self.nesting -= 1;
        const old_cause = self.cause;
        self.cause = depth + 1;
        defer self.cause = old_cause;
        var ev = event;
        const old_suppression = self.suppress_log;
        // Legacy requests may originate outside the balloon editor. Keep
        // the original exclusions as well as the direct callback marker.
        ev.suppress_log = old_suppression or ev.suppress_log or ev.confidential or
            is(ev.id, "OnUserInput") or is(ev.id, "OnTeach") or is(ev.id, "OnCommunicate");
        self.suppress_log = ev.suppress_log;
        defer self.suppress_log = old_suppression;
        if (ev.update_started) self.stage.clearBalloonCaption(.number);
        const prior_update = self.update_context;
        self.update_context = prior_update or ev.update_started or ev.update_talk;
        defer self.update_context = prior_update;
        const prior_private = self.confidential_context;
        const private_input = ev.confidential or prior_private or privateReferences(ev.refs);
        ev.confidential = private_input or ev.confine_reply;
        self.confidential_context = ev.confidential;
        defer self.confidential_context = prior_private;
        ev.status = try self.status(a);
        const answer = try self.exchange(a, ev, mode);
        // Both calls are data-only. A profile echo in a ValueNotify must not
        // become a nested request, a timer or a peer communication.
        if (ev.confidential and (is(ev.id, "OnNotifyUserInfo") or is(ev.id, "username"))) return answer;
        if (is(ev.id, "OnTeach")) try self.stage.prompt.answered(self.gpa, ev, answer, relay.time(self.io));
        ev.external = ev.external or answer.external or private_input;
        // Provider grants name one Ghost, never a communication target
        // or a second script submitted through ValueNotify.
        const confined = biff.privateEvent(ev) or mode == .sntp_reply;
        if (!confined) for (answer.notifies) |script| try self.restricted(a, script, ev.external, depth, ev.confidential);
        if (mode != .menu_resource and speaks(answer) and !self.done) {
            const script = answer.script.?;
            if (answer.target) |target| if (!confined and target.len != 0 and !ev.confidential and !privateScript(script) and
                !privateScript(target) and !privateReferences(answer.extras))
            {
                const args = try a.alloc(?Bytes, 2 + answer.extras.len);
                args[0] = self.stage.info.sakura;
                args[1] = script;
                @memcpy(args[2..], answer.extras);
                try self.bridge.signal(a, .{ .kind = .event, .target = target, .depth = depth + 1, .event = .{ .id = "OnCommunicate", .refs = args, .age = (answer.age orelse ev.age orelse 0) +| 1, .sender = self.stage.info.sakura, .sender_type = "external,communicate", .external = ev.external, .suppress_log = ev.suppress_log } });
            };
            try self.play(a, ev, script, mode, depth);
        }
        return answer;
    }

    const Translation = struct {
        owner: *Session,
        external: bool,
        confidential: bool,
        depth: u8,

        // A word consumes the same per-turn limits as an event, but cannot
        // start a talk, relay a target or dispatch ValueNotify.
        fn word(ctx: *anyopaque, a: Allocator, kind: events.Word) anyerror!Bytes {
            const self: *Translation = @ptrCast(@alignCast(ctx));
            const s = self.owner;
            if (self.external or s.bridge.stop.isSet()) return "";
            if (self.depth >= max_depth or s.nesting >= 8 or s.exchanges_left == 0 or s.bytes_left == 0)
                return error.EventChainLimit;
            s.exchanges_left -= 1;
            const response = try s.client.word(a, kind);
            if (response.raw.len > s.bytes_left) return error.EventChainLimit;
            s.bytes_left -= response.raw.len;
            self.external = response.external;
            return response.value orelse "";
        }

        fn raw(ctx: *anyopaque, a: Allocator, event: t.Event) anyerror!t.Answer {
            const self: *Translation = @ptrCast(@alignCast(ctx));
            var request = event;
            request.confidential = self.confidential;
            const response = try self.owner.client.request(a, request);
            self.external = self.external or response.external;
            for (response.notifies) |script| try self.owner.restricted(a, script, self.external, self.depth, self.confidential);
            return response;
        }
    };

    fn play(self: *Session, a: Allocator, ev: t.Event, text: Bytes, mode: Mode, depth: u8) !void {
        if (text.len == 0) return;
        if (text.len > 256 * 1024) return error.ScriptLimit;
        const old_suppression = self.suppress_log;
        self.suppress_log = old_suppression or ev.suppress_log;
        defer self.suppress_log = old_suppression;
        const prior_private = self.confidential_context;
        self.confidential_context = prior_private or ev.confidential or ev.confine_reply or privateScript(text) or privateReferences(ev.refs);
        defer self.confidential_context = prior_private;
        // A Ghost can interpolate saved fields itself. Once entrusted with a
        // profile, its talks must not go into passive peer broadcasts.
        var state: Translation = .{ .owner = self, .external = ev.external, .depth = depth, .confidential = self.confidential_context or self.private_username };
        const vars: t.Variables = if (std.mem.findScalar(u8, text, '%') != null) try self.variables(a, ev.external, &state.confidential) else .{};
        var script = if (self.stage.info.legacy or !self.online())
            try translate.expandWithWords(a, text, vars, if (self.online() and !ev.external and is(std.mem.sliceTo(ev.sender_type, ','), "internal"))
                .{ .context = &state, .call = Translation.word }
            else
                null)
        else
            try translate.translate(a, .{ .context = &state, .call = Translation.raw }, ev, text, vars);
        if (self.translators.active() and !state.external and !state.confidential and !privateScript(script) and !ev.notranslate)
            script = try self.translators.filter(self.io, a, script, &self.bytes_left);
        const private = state.confidential or privateScript(script);
        // Retain only the original local reply, not the expansion of user
        // variables, references, inspector input, or a remote script.
        if (self.inspector.unlocked and self.close_by == null and !private and !self.suppress_log and !state.external and ev.id.len != 0)
            try self.inspector.record(self.gpa, text);
        self.stage.player.wallpaper_script = false;
        if (mode == .replace or mode == .restricted_link or mode == .sntp_reply or (mode == .web_reply and !self.stage.player.busy)) {
            // Translating a local property can make an otherwise public
            // reply private, including one queued behind a voice menu.
            var event = ev;
            event.confidential = private;
            event.update_talk = self.update_context or ev.update_talk;
            event.suppress_log = self.suppress_log;
            if (self.voice_reply) |*pending| {
                if (pending.collecting) return pending.enqueue(event, script, state.external, depth);
                if (self.voice_origin != pending.generation) self.cancelVoiceReply();
            }
            return self.replaceTalk(a, .{
                .event = event,
                .script = script,
                .external = state.external,
                .depth = depth,
                .voice_generation = self.voice_origin,
                .kind = switch (mode) {
                    .sntp_reply => .sntp,
                    .web_reply => .web,
                    .restricted_link => .restricted_link,
                    else => .dialogue,
                },
            });
        } else if (mode == .web_reply) {
            if (script.len == 0) return;
            try self.stage.player.webReply(script);
            self.web_caller_confidential = self.stage.player.confidential;
            self.stage.player.confidential = true;
            self.stage.player.programs[self.stage.player.depth - 1].event_depth = depth;
            self.depth = depth;
            return;
        }
        if (mode == .restart) if (self.synthesis) |provider| provider.cancel();
        const player = &self.stage.player;
        if (!player.busy or script.len == 0) return;
        try player.embed(script, state.external, mode == .restart);
        if (mode == .restart) {
            // Replacing the root without changing the generation must
            // invalidate both unused eligibility and pending consent.
            self.bin_allowed = null;
            self.bin_pending = null;
            self.upgrade_generation = null;
            self.sntp.cancel(self.io);
        }
        player.confidential = player.confidential or private;
        player.suppress_log = player.suppress_log or self.suppress_log;
        player.desktop_allowed = false;
        player.programs[player.depth - 1].event_depth = depth;
        self.depth = depth;
    }

    const Playback = struct {
        event: ?t.Event = null,
        script: Bytes,
        external: bool,
        depth: u8 = 0,
        voice_generation: ?u64 = null,
        kind: enum { dialogue, restricted_link, web, sntp } = .dialogue,
    };

    fn replaceTalk(self: *Session, a: Allocator, talk: Playback) !void {
        // Installation and active-Shell refresh must reach SHIORI before
        // the supervisor proceeds. Only the translated playback is delayed.
        if (self.capturing_install and (self.pending_drop != null or self.playing_install or self.install_feedback.len != 0)) {
            const data = try relay.encode(a, talk);
            if (data.len > ipc.max_payload - self.install_feedback_bytes) return error.OutboxFull;
            const owned = try self.gpa.dupe(u8, data);
            errdefer self.gpa.free(owned);
            try self.install_feedback.pushBack(self.gpa, owned);
            self.install_feedback_bytes += owned.len;
            return;
        }
        const confidential = if (talk.event) |ev| ev.confidential else false;
        try self.finishTalk(a, true);
        if (talk.external or confidential) try self.savePublic();
        try self.stage.start(talk.script, talk.external or talk.kind == .sntp, relay.time(self.io));
        self.stage.player.programs[0].event_depth = talk.depth;
        self.temporary_since = null;
        self.abortVanish(a);
        self.stage.player.confidential = confidential;
        self.stage.player.voice_generation = talk.voice_generation;
        // A locally trusted peer response is not this Ghost's own request.
        const direct_local = (talk.kind == .dialogue or talk.kind == .restricted_link) and !confidential and !talk.external and talk.depth == 0 and !self.desktop_blocked and
            talk.event != null and is(talk.event.?.sender_type, "internal") and !biff.privateEvent(talk.event.?);
        self.stage.player.programs[0].direct_local = direct_local;
        self.stage.player.desktop_allowed = direct_local and !self.bridge.config.headless;
        self.stage.player.wallpaper_script = direct_local and talk.kind == .dialogue and self.nesting <= 1;
        self.desktop_remaining = 4;
        self.bin_allowed = if (direct_local and self.nesting == 1) self.stage.generation else null;
        self.upgrade_generation = if (direct_local) self.stage.generation else null;
        self.bin_pending = null;
        if (talk.kind == .sntp) {
            // A trusted comparison can request correction, never other local actions.
            self.stage.player.clock_access = if (talk.external) .restricted else .compare;
        } else if (direct_local) self.stage.player.clock_access = .query;
        self.web_root = if (talk.kind == .web) self.stage.generation else null;
        self.sstp_talk = false;
        self.hover = null;
        self.timeout_at = null;
        if (talk.event) |ev| {
            self.stage.player.biff = biff.privateEvent(ev);
            self.stage.player.suppress_log = ev.suppress_log;
            self.stage.player.speech.updating = ev.update_talk;
            self.sstp_talk = is(ev.sender_type, "external,sstp") or is(ev.sender_type, "external,sstp,communicate");
            if (!confidential and self.stage.info.others.len > 0) try self.observe(a, ev, talk.script, talk.external, talk.depth);
        }
        self.depth = talk.depth;
        self.playing_install = self.capturing_install;
    }

    fn observe(self: *Session, a: Allocator, ev: t.Event, script: Bytes, external: bool, depth: u8) !void {
        const owner = self.observer.allocator();
        const references = try a.alloc(Bytes, ev.refs.len);
        for (references, ev.refs) |*out, ref| out.* = ref orelse "";
        const flags = try translate.flags(owner, ev) orelse "";
        const info = self.stage.info;
        const sender = try owner.dupe(u8, info.sakura);
        self.talk = .{ .id = "OnOtherGhostTalk", .sender_type = "external", .external = external, .suppress_log = ev.suppress_log, .sender = sender, .refs = try owner.dupe(?Bytes, &.{ try owner.dupe(u8, info.name), sender, flags, try owner.dupe(u8, ev.id), try owner.dupe(u8, script), try std.mem.join(owner, "\x01", references) }) };
        try self.bridge.signal(a, .{ .kind = .talk_before, .event = self.talk, .depth = depth + 1 });
    }

    fn finishTalk(self: *Session, a: Allocator, interrupted: bool) !void {
        if (interrupted) {
            self.sntp.cancel(self.io);
            self.cancelHeadlines();
            self.cancelShell();
            drops.cancel(&self.pending_drop);
            self.playing_install = false;
            self.install_feedback_at = null;
            if (self.synthesis) |provider| provider.cancel();
            self.calendar_speaking = false;
            self.calendar_resume = null;
            self.cancelBiff();
        }
        if (self.boot_pending) {
            self.boot_pending = false;
            if (!interrupted) try self.bridge.signal(a, .{ .kind = .peer_boot, .event = try ghost_peers.called(a, self.stage.info, self.publicScript()) });
        }
        var event = self.talk orelse return;
        defer {
            self.talk = null;
            _ = self.observer.reset(.free_all);
        }
        if (interrupted) {
            const args = try a.dupe(?Bytes, event.refs);
            const flags = args[2] orelse "";
            args[2] = if (flags.len == 0) "break" else try std.mem.concat(a, u8, &.{ "break,", flags });
            event.refs = args;
        }
        try self.bridge.signal(a, .{ .kind = .talk_after, .event = event, .depth = self.depth + 1 });
    }

    fn sound(self: *Session, a: Allocator, token: *const sakura.Token, depth: u8, confidential: bool) anyerror!?u64 {
        // Includes ValueNotify and both forms of wait. No decoder, output
        // device or playback window should be opened for a muted Ghost.
        if (self.stage.quiet) return null;
        if (self.close_by != null and token.args.len >= 2 and is(token.args[1], "cdplay")) return null;
        return self.bridge.sound.command(.{
            .io = self.io,
            .gpa = self.gpa,
            .paths = .{ .root = self.stage.g.root, .master = self.stage.g.master },
            .wake = &self.bridge.wake,
            .depth = depth + 1,
            .confidential = confidential,
        }, token) catch |err| {
            if (err == error.OutOfMemory) return err;
            const name = token.args[if (is(token.name, "!")) @as(usize, 2) else 0];
            const event = try @import("sound/engine.zig").failureEvent(a, name, err, confidential);
            _ = try self.fire(a, event, .replace, depth + 1);
            return null;
        };
    }

    fn tray(self: *Session, a: Allocator, args: []const Bytes, depth: u8) !void {
        if (self.bridge.config.headless or self.close_by != null or depth >= max_depth) return;
        const cmd = try @import("tray.zig").parse(a, args) orelse return;
        if (cmd == .balloon) {
            // Do not show a notification whose references could not make the
            // round trip through this resident's negotiated charset.
            const charset = @import("charset.zig");
            charset.check(cmd.balloon.title, self.client.charset) catch return;
            charset.check(cmd.balloon.text, self.client.charset) catch return;
        }
        try self.bridge.signal(a, .{ .kind = .tray, .tray = cmd, .depth = depth + 1 });
    }

    fn restricted(self: *Session, a: Allocator, script: Bytes, external: bool, depth: u8, confidential: bool) anyerror!void {
        const prior_private = self.confidential_context;
        self.confidential_context = prior_private or confidential;
        defer self.confidential_context = prior_private;
        if (script.len > 256 * 1024) return error.ScriptLimit;
        for (try sakura.parse(a, script)) |token| {
            if (token.kind != .command or !is(token.name, "!") or !directives.allowedNotify(token.args)) continue;
            if (try directives.parse(token.args, external)) |d| {
                try self.issue(a, d, confidential, depth);
            } else if (!external and is(token.args[0], "set") and (is(token.args[1], "trayicon") or is(token.args[1], "trayballoon"))) {
                try self.tray(a, token.args, depth);
            } else if (!external and is(token.args[0], "sound")) {
                _ = try self.sound(a, &token, depth, confidential);
            } else if (!external and token.args.len >= 4 and is(token.args[1], "property")) {
                try self.property(a, .{ .kind = if (is(token.args[0], "get")) .get_property else .set_property, .args = token.args, .value = token.args[2] }, depth);
            }
        }
    }

    fn issue(self: *Session, a: Allocator, command: t.Directive, confidential: bool, depth: u8) anyerror!void {
        var d = command;
        d.confidential = confidential or self.confidential_context;
        d.suppress_log = d.suppress_log or self.suppress_log;
        d.external = d.external or d.confidential;
        if ((d.external and d.plugin) or (d.confidential and d.target != null)) return;
        // A recognition reply may echo the transcript. Never queue it in a
        // timer, including timers raised through a retained private link.
        if (d.confidential and self.voice_origin != null and d.delay != null) return;
        if (d.delay != null) return self.timers.set(self.gpa, relay.time(self.io), d);
        try self.directive(a, d, depth);
    }

    fn pluginScript(self: *Session, a: Allocator, script: @import("plugin_events.zig").Script, depth: u8) !void {
        try self.play(a, .{
            .id = "",
            .sender = script.sender,
            .sender_type = "external,plugin",
            .external = true,
            .notranslate = script.notranslate and !self.stage.g.always_translate,
        }, script.text, .replace, depth);
    }

    fn directive(self: *Session, a: Allocator, d: t.Directive, depth: u8) anyerror!void {
        if (depth >= max_depth) return error.EventChainLimit;
        if (d.plugin) {
            const prior = self.cause;
            self.cause = depth + 1;
            defer self.cause = prior;
            const result = try self.plugins.send(self.io, self.gpa, a, self.exe, self.bridge.config.base, self.stage.info, d);
            switch (result) {
                .done => {},
                .script => |script| try self.pluginScript(a, script, depth + 1),
                .failure => |failed| {
                    const original: t.Event = .{ .id = d.id, .notify = d.kind == .notify, .refs = try refs(a, d.refs), .external = d.external };
                    const failure = try directives.failure(a, .plugin, original, failed.reason, try failed.forRecipient(self.client.charset));
                    _ = try self.fire(a, try detached(a, failure), .replace, depth + 1);
                },
            }
            return;
        }
        // Local \a requests share the same compatibility path as the clock.
        // Do not reinterpret external requests, notifications or custom arguments.
        if (d.kind == .raise and d.target == null and !d.external and d.refs.len == 0 and is(d.id, "OnAITalk"))
            return self.requestTalk(a, depth + 1, "internal,raise");
        const inline_event = d.kind == .embed or d.kind == .embedrestart;
        const event: t.Event = .{
            .id = d.id,
            .notify = d.kind == .notify,
            .refs = try refs(a, d.refs),
            .suppress_log = self.suppress_log or d.suppress_log,
            .external = d.external,
            .confidential = d.confidential,
            .sender = if (d.target != null) self.stage.info.sakura else "YASSP",
            .sender_type = if (d.target != null) "external,raise" else if (inline_event) "internal,embed" else "internal,raise",
        };
        if (d.target) |name| {
            try self.bridge.signal(a, .{ .kind = .other_call, .target = name, .event = event, .depth = depth + 1 });
        } else {
            _ = try self.fire(a, try detached(a, event), switch (d.kind) {
                .embed => .embed,
                .embedrestart => .restart,
                else => .replace,
            }, depth + 1);
        }
    }

    fn property(self: *Session, a: Allocator, c: t.Control, depth: u8) !void {
        if (c.args.len < 4 or depth >= max_depth) return;
        if (c.kind == .set_property) {
            if (c.args.len != 4 or !is(c.args[0], "set") or !is(c.args[1], "property")) return;
            const key = c.args[2];
            const balloon = std.mem.startsWith(u8, key, "currentghost.balloon.scope(");
            const rest = std.mem.cutPrefix(u8, key, if (balloon) "currentghost.balloon.scope(" else "currentghost.scope(");
            if (rest) |tail| if (std.mem.cutScalar(u8, tail, ')')) |pair| {
                const scope = std.fmt.parseUnsigned(u32, pair[0], 10) catch return;
                if (balloon and is(pair[1], ".num")) {
                    const before = self.stage.player.revision;
                    try self.stage.player.setBalloon(scope, std.fmt.parseInt(i32, c.args[3], 10) catch return);
                    // ValueNotify may run without another playback step.
                    if (before != self.stage.player.revision) {
                        self.stage.dirty = true;
                        self.invalidateStaleHover();
                    }
                    return;
                }
                if (!balloon and is(pair[1], ".surface.num")) {
                    const id = std.fmt.parseInt(i32, c.args[3], 10) catch return;
                    if (self.stage.player.surface(scope) == id) return;
                    if (self.stage.poseFilter()) |shell| if (id >= 0 and !shell.hasDefinition(@intCast(id))) return;
                    try self.stage.player.setSurface(scope, id);
                    try self.pose(a, scope);
                    return;
                }
                if (!balloon and is(pair[1], ".animation.num")) {
                    try self.stage.animation(.{ .kind = .animation, .scope = scope, .value = c.args[3], .args = c.args[3..] }, relay.time(self.io));
                    return;
                }
            };
        }
        const vars = try self.variables(a, false, null);
        const version = self.stage.outfit.pointer_state.version;
        if (try self.properties.command(self.gpa, a, c, vars, self.dispatcher())) |ev| _ = try self.fire(a, try detached(a, ev), .replace, depth + 1);
        if (version != self.stage.outfit.pointer_state.version) self.stage.dirty = true;
    }

    fn pose(self: *Session, a: Allocator, scope: u32) !void {
        const id = self.stage.player.surface(scope) orelse return;
        const previous = self.stage.outfit.poses.get(scope) orelse -1;
        const external = self.stage.player.external;
        const depth = self.depth + 1;
        try self.stage.pose(a, scope, id, relay.time(self.io));
        const size = try self.stage.dimensions(scope, id);
        const ids = self.stage.player.surfaces();
        var ev = try lifecycle.surface(a, ids, scope, id, @intCast(size.x), @intCast(size.y));
        ev.external = external;
        _ = try self.fire(a, ev, .replace, depth);
        const info = self.stage.info;
        try self.bridge.signal(a, .{ .kind = .surface, .ids = ids, .depth = depth, .event = .{
            .id = "OnOtherSurfaceChange",
            .sender = info.sakura,
            .sender_type = "external",
            .external = external,
            .refs = &.{ info.name, info.sakura, try a.print("{d}", .{scope}), try a.print("{d}", .{id}), try a.print("{d}", .{previous}), try a.print("0,0,{d},{d}", .{ size.x, size.y }) },
        } });
    }

    fn movement(self: *Session, a: Allocator, result: window_move.Result) !void {
        const entry = self.stage.moves.finish(result) orelse return;
        defer self.gpa.free(entry.id);
        self.stage.dirty = true;
        if (entry.id.len != 0) _ = try self.fire(a, try entry.event(a, result), .replace, entry.depth);
    }

    fn startMove(self: *Session, a: Allocator, c: t.Control) !void {
        const stage = &self.stage;
        stage.dirty = true;
        const started = try stage.moves.submit(self.gpa, c, self.depth + 1, self.movement_peers) orelse return;
        if (started.synchronous) stage.waiting = .{ .movement = started.serial };
        if (self.bridge.config.headless)
            try self.movement(a, .{ .scope = c.scope, .serial = started.serial, .canceled = true });
    }

    fn checkReservations(self: *const Session, paths: []const Bytes) !void {
        const info = &self.stage.info;
        for (paths) |path| {
            if (library.samePath(info.shell.path, path) or library.samePath(info.balloon.path, path)) return error.PackageInUse;
        }
    }

    fn releasePackages(self: *Session) void {
        if (self.reservation_memory) |*memory| memory.deinit();
        self.reservation_memory = null;
        self.reserved_packages = &.{};
    }

    fn reservePackages(self: *Session, paths: []const Bytes) !void {
        if (paths.len == 0) return self.releasePackages();
        try self.checkReservations(paths);
        // A rejected replacement or allocation failure must leave the
        // previous reservation intact. IPC slices expire when we reply.
        var memory = Arena.init(self.gpa);
        errdefer memory.deinit();
        const owner = memory.allocator();
        const next = try owner.alloc(Bytes, paths.len);
        for (next, paths) |*dst, path| dst.* = try owner.dupe(u8, path);
        self.releasePackages();
        self.reservation_memory = memory;
        self.reserved_packages = next;
    }

    fn reserved(self: *const Session, path: Bytes) bool {
        for (self.reserved_packages) |item| if (library.samePath(item, path)) return true;
        return false;
    }

    fn recordPlugin(ctx: *anyopaque, a: Allocator, entry: history.Entry) anyerror!void {
        const self: *Session = @ptrCast(@alignCast(ctx));
        try self.used(a, .plugin, entry);
    }

    fn used(self: *Session, a: Allocator, kind: history.Kind, entry: history.Entry) !void {
        const report = history.Used.capture(self.io, kind, entry) orelse return;
        try self.properties.activity.record(self.gpa, report, report.at_ns);
        // A local MRU hit can still be newer than another resident's use.
        try self.bridge.signal(a, .{ .kind = .used, .used = report });
    }

    fn explorerChanged(self: *Session) void {
        if (!self.bridge.config.headless) self.bridge.explorer_changed.store(true, .release);
    }

    fn cancelShell(self: *Session) void {
        if (self.pending_shell) |pending| self.gpa.free(pending.path);
        self.pending_shell = null;
    }

    fn applyShell(self: *Session, a: Allocator, pack: t.Pack, user: bool) !void {
        try self.stage.changeShell(a, pack, relay.time(self.io));
        self.translators.closeShell(self.io);
        self.stage.dirty = true;
        self.explorerChanged();
        if (user) try self.persist(a, .{ .shell = pack.path });
        try lifecycle.changed(a, self.dispatcher(), self.stage.info);
    }

    fn switchAppearance(self: *Session, a: Allocator, c: t.Control, user: bool) !bool {
        const info = &self.stage.info;
        const shell = c.kind == .shell;
        const packs = if (shell) info.shells else info.balloons;
        const current = if (shell) info.shell.path else info.balloon.path;
        const last = if (shell) self.stage.last_installed.shell else self.stage.last_installed.balloon;
        const pack = appearance.select(self.io, packs, c.value, current, last, self.reserved_packages) orelse return false;
        if (self.reserved(pack.path)) return false;
        if (library.samePath(pack.path, current)) {
            // A checked menu entry can be a transient script choice. Save
            // the user's selection without reloading or replaying callbacks.
            if (!user) return false;
            if (shell) self.cancelShell();
            try self.persist(a, if (shell) .{ .shell = pack.path } else .{ .balloon = pack.path });
            return true;
        }
        if (!shell) {
            self.explorerChanged();
            try self.stage.changeBalloon(pack);
            try self.used(a, .balloon, .{ .pack = pack });
            if (user) try self.persist(a, .{ .balloon = pack.path });
            try lifecycle.balloonChanged(a, self.dispatcher(), info.*);
            _ = try self.send(a, .{ .id = "OnBalloonChange", .refs = &.{ pack.name, pack.path } });
            return true;
        }
        self.cancelShell();
        var raise = user;
        if (c.args.len > 3) {
            var options = sakura.Options{ .remaining = c.args[3..] };
            while (options.next()) |opt| {
                if (is(opt.name, "option") and is(opt.value orelse "", "raise-event")) raise = true;
            }
        }
        if (raise) {
            const answer = try lifecycle.changing(a, self.dispatcher(), info.shell, pack);
            if (speaks(answer)) {
                // Playback is interruptible. Catalog refreshes may replace
                // every borrowed Pack before the last line has been shown.
                self.pending_shell = .{ .path = try self.gpa.dupe(u8, pack.path), .generation = self.stage.generation, .user = user, .cause = self.cause };
                return true;
            }
        }
        try self.applyShell(a, pack, user);
        return true;
    }

    fn finishShell(self: *Session, a: Allocator) !void {
        const pending = self.pending_shell orelse return;
        self.pending_shell = null;
        defer self.gpa.free(pending.path);
        if (pending.generation != self.stage.generation or self.close_by != null or self.reserved(pending.path)) return;
        const info = &self.stage.info;
        const pack = library.match(info.shells, pending.path) orelse return;
        if (library.samePath(pack.path, info.shell.path)) return;
        self.cause = pending.cause;
        defer self.cause = 0;
        try self.applyShell(a, pack, pending.user);
    }

    fn scaleEvent(self: *Session, a: Allocator, id: Bytes, before: scaling.Axes, after: scaling.Axes) !void {
        if (std.meta.eql(before, after)) return;
        var buf: [4][16]u8 = undefined;
        _ = try self.send(a, .{ .id = id, .refs = &.{
            scaling.Axes.text(&buf[0], after.x, ""), scaling.Axes.text(&buf[1], before.x, ""),
            scaling.Axes.text(&buf[2], after.y, ""), scaling.Axes.text(&buf[3], before.y, ""),
        } });
    }

    // Post-commit notifications have no veto over persistence or the IPC
    // acknowledgement. Report each independently. The session loop still
    // checks channel.disconnection after every job, including these calls.
    fn displayChanged(self: *Session, a: Allocator, old: relay.Display) void {
        const new = self.stage.display;
        const relative = self.stage.player.scopes[0].scaling.current;
        self.scaleEvent(a, "OnShellScaling", relative.effective(old.shell_scale), relative.effective(new.shell_scale)) catch |err|
            std.log.warn("OnShellScaling: {t}", .{err});
        self.scaleEvent(a, "OnBalloonScaling", .uniform(old.balloon_scale), .uniform(new.balloon_scale)) catch |err|
            std.log.warn("OnBalloonScaling: {t}", .{err});
    }

    fn tickScaling(self: *Session, now: u64) void {
        const player = &self.stage.player;
        self.scaling_due = null;
        for (player.scopes[0..player.count]) |*scope| {
            const transition = &scope.scaling;
            const previous = transition.current;
            if (std.meta.eql(previous, transition.goal)) continue;
            transition.tick(now);
            if (!std.meta.eql(previous, transition.current)) self.stage.dirty = true;
            if (transition.end > now) self.scaling_due = @min(self.scaling_due orelse (now +| 16), transition.end);
        }
    }

    fn scriptScale(self: *Session, a: Allocator, args: []const Bytes, now: u64) !void {
        const request = scaling.Request.parse(args) orelse return;
        const player = &self.stage.player;
        const transition = &player.scopes[player.current].scaling;
        if (self.scaling_due != null) self.tickScaling(now);
        const before = transition.current;
        const same = std.meta.eql(transition.goal, request.scale);
        if (!same or (request.ms == 0 and !std.meta.eql(before, request.scale))) {
            transition.set(request, now);
            if (request.ms != 0) self.tickScaling(now);
            self.stage.dirty = true;
        }
        if (request.wait) player.due = @max(player.due, transition.end);
        if (!same) {
            const base = self.stage.display.shell_scale;
            try self.scaleEvent(a, "OnShellScaling", before.effective(base), request.scale.effective(base));
        }
    }

    fn requestGhost(self: *Session, a: Allocator, cmd: t.Control, manual: bool) !void {
        if (self.close_by != null) return;
        const raise = cmd.args.len > 3 and is(cmd.args[3], "--option=raise-event");
        const request = relay.Notice{
            .kind = if (cmd.kind == .switch_ghost) .switch_ghost else .call_ghost,
            .temporary = manual and cmd.kind == .call_temporary,
            .target = cmd.value,
            .scope = cmd.scope,
            .menu_scope = cmd.menu_scope,
            .recent = cmd.recent,
            .trigger = if (manual) .manual else if (raise) .automatic else .script,
            .script = if (!manual and !raise) self.publicScript() else "",
        };
        try self.bridge.signal(a, request);
        // Keep the caller alive until the supervisor either requests its
        // event or declines the target. A menu action cannot lift this wait.
        if (request.waitsForPeer()) self.awaiting_peer = true;
    }

    fn setDialogueMode(self: *Session, next: DialogueMode, now: u64) void {
        const player = &self.stage.player;
        const old = player.dialogue_mode;
        if (old == next) return;
        player.dialogue_mode = next;
        if (next != .normal) {
            self.revokeMenuActions();
            self.restore_at = null;
            self.cancelHeadlines();
        }
        // A script arms its own fresh deadline at .finished. When the user
        // releases a held page instead, give them the full selection period.
        if (next == .passive or player.busy) {
            self.timeout_at = null;
        } else if (old == .passive and player.source.len != 0) {
            self.timeout_at = next.deadline(now, if (player.choices()) player.choice_timeout else player.balloon_timeout);
        }
    }

    fn recentControl(self: *Session, a: Allocator, cmd: t.Control, key: t.RecentKey) !void {
        if (self.bridge.config.headless or self.close_by != null or self.done or !std.fs.path.isAbsolute(cmd.value) or self.reserved(cmd.value)) return;
        const activity = self.properties.activity.view();
        const rows = switch (cmd.kind) {
            .switch_ghost, .call_ghost => activity.ghost,
            .balloon => activity.balloon,
            .recent_headline => activity.headline,
            .recent_plugin => activity.plugin,
            else => return,
        };
        for (rows) |row| {
            if (library.samePath(row.pack.path, cmd.value) and is(row.id, key.id)) break;
        } else return;
        if (cmd.kind == .call_ghost and library.samePath(self.stage.g.root, cmd.value)) return;

        // Only a gesture can reach here. Refresh before looking up the exact
        // path: a displayed menu may outlive both its frame and its catalog.
        try self.stage.refresh(null, .{ .items = &.{} });
        const info = &self.stage.info;
        const packs = switch (cmd.kind) {
            .switch_ghost, .call_ghost => info.installed,
            .balloon => info.balloons,
            .recent_headline => info.headlines,
            .recent_plugin => info.plugins,
            else => unreachable,
        };
        const pack = library.match(packs, cmd.value) orelse return;
        if (!key.matches(self.io, pack)) return;
        if (cmd.kind == .switch_ghost or cmd.kind == .call_ghost) return self.requestGhost(a, cmd, true);
        if (cmd.kind == .balloon) {
            _ = try self.switchAppearance(a, cmd, true);
            return;
        }
        if (cmd.kind == .recent_plugin and !(try explorer.pluginSettings(self.io, a, self.bridge.config.base, pack.path)).enabled) return;
        try self.bridge.signal(a, .{
            .kind = switch (cmd.kind) {
                .recent_headline => .recent_headline,
                .recent_plugin => .recent_plugin,
                else => unreachable,
            },
            .target = pack.path,
            .recent = key,
            .scope = cmd.scope,
        });
    }

    const MinimizeReason = enum { system, script, user };

    fn requestMinimize(self: *Session, reason: MinimizeReason) bool {
        if (self.minimized or self.minimize_reason != .system or self.bridge.config.headless) return false;
        // Native menus can outlive the settings snapshot used to build them.
        if (reason == .user and !self.stage.canMinimize()) return false;
        self.minimize_reason = reason;
        self.stage.minimize = true;
        self.stage.dirty = true;
        return true;
    }

    // A supervisor poll can be delayed by another Ghost's modal dialog.
    // Retain only scalar menu state, never slices owned by an input arena.
    const DisplayGesture = struct {
        kind: @FieldType(t.Control, "kind"),
        scope: u32,
        number: u32,
        epoch: DisplayRevision,
    };

    fn discardDeferredDisplay(self: *Session, fields: anytype, defaults: bool) void {
        var keep: usize = 0;
        const queue = &self.deferred_display;
        for (0..queue.len) |i| {
            const action = queue.atPtr(i).*;
            switch (action.kind) {
                inline .shell_scale, .balloon_scale, .topmost => |kind| {
                    const field = @tagName(kind);
                    if (@field(fields, field) and (!defaults or !@field(self.stage.pinned, field))) continue;
                },
                else => {},
            }
            if (keep != i) queue.atPtr(keep).* = action;
            keep += 1;
        }
        queue.len = keep;
    }

    fn requestDisplayReset(self: *Session, a: Allocator, epoch: DisplayRevision) !void {
        if (self.bridge.config.headless or self.close_by != null) return;
        try self.bridge.signal(a, .{ .kind = .reset_display, .display_epoch = epoch });
        self.display_reset_pending = true;
    }

    fn retireDisplayEdits(self: *Session) void {
        self.display_reset_pending = false;
        self.deferred_display.deinit(self.gpa);
        self.deferred_display = .empty;
    }

    fn acknowledgeDisplayReset(self: *Session, previous: DisplayRevision) void {
        self.display_reset_pending = false;
        // Our own earlier reset precedes a queued reset. Rebase only those
        // fields, never a field changed by an intervening modeless Apply.
        for (0..self.deferred_display.len) |i| {
            const action = self.deferred_display.atPtr(i);
            if (action.kind != .ghost_options) continue;
            inline for (comptime std.meta.fieldNames(DisplayRevision)) |field| {
                if (@field(action.epoch, field) == @field(previous, field))
                    @field(action.epoch, field) = @field(self.stage.display_epoch, field);
            }
        }
    }

    // Run at most one deferred gesture per interpreter turn. Never spend a
    // whole queue's event budget or hold up a synchronous reset response.
    fn replayDisplay(self: *Session, a: Allocator) bool {
        if (self.display_reset_pending or self.deferred_display.len == 0 or self.close_by != null) return false;
        const bridge = self.bridge;
        bridge.mutex.lockUncancelable(self.io);
        const preempt = bridge.pending_exit != null or bridge.pending_settings != null;
        bridge.mutex.unlock(self.io);
        if (preempt) return false;
        const action = self.deferred_display.popFront().?;
        const result = if (action.kind == .ghost_options)
            self.requestDisplayReset(a, action.epoch)
        else
            self.userControl(a, .{ .kind = action.kind, .scope = action.scope, .number = action.number });
        result catch |err| std.log.warn("display gesture: {t}", .{err});
        return true;
    }

    /// The gesture (or trusted Explorer selection), not its Control tag, is
    /// what distinguishes a persistent choice from a transient script effect.
    fn userControl(self: *Session, a: Allocator, cmd: t.Control) !void {
        // A native menu can outlive both the page and the mode it opened in.
        if (!self.stage.player.dialogue_mode.allowsUser(cmd.kind)) return;
        // The menu can request comparison, never correction. Do not borrow
        // clock access from the script that happens to be playing.
        if (cmd.kind == .correct_sntp) return;
        if (cmd.kind == .query_sntp) {
            if (self.done or self.close_by != null or self.bridge.config.headless) return;
            if (self.bridge.takeClockChoice(cmd, self.stage.generation, self.stage.ghost_menu))
                try self.sntp.begin(a, self.clockHost());
            return;
        }
        if (cmd.recent) |key| return self.recentControl(a, cmd, key);
        if (cmd.kind == .dress) {
            const stage = &self.stage;
            if (stage.shell_revision != cmd.dress_revision or !is(stage.info.shell.path, cmd.value)) return error.StaleSelection;
            const scope = stage.outfit.wardrobe.scopes.getPtr(cmd.scope) orelse return error.StaleSelection;
            const part = scope.parts.getPtr(cmd.number) orelse return error.StaleSelection;
            if (part.name.len == 0 or part.enabled != cmd.dress_enabled) return error.StaleSelection;
        }
        if (cmd.kind == .hide_balloon and self.stage.player.no_break) return;
        if (cmd.kind == .request_upgrade) {
            // A native selection neither needs nor consumes the current talk's grant.
            if (self.close_by == null and !self.done and !self.bridge.config.headless)
                try self.bridge.signal(a, .{ .kind = .request_upgrade, .trigger = .manual, .scope = cmd.scope, .menu_scope = cmd.menu_scope });
            return;
        }
        if (cmd.kind == .call_temporary or cmd.kind == .keep_temporary) {
            if (self.bridge.config.headless or self.close_by != null or self.done) return;
            if (cmd.kind == .call_temporary) return self.requestGhost(a, cmd, true);
            if (!self.stage.temporary) return;
            try self.bridge.signal(a, .{ .kind = .kept_temporary });
            self.stage.temporary = false;
            self.temporary_since = null;
            self.temporary_pending = false;
            return;
        }
        if (cmd.kind == .check_biff) {
            // A native selection is independent of the currently playing
            // script. Script effects still go through control's external gate.
            if (self.bridge.config.headless or self.close_by != null or self.done) return;
            var entry = self.stage.mail_menu.take(cmd) orelse return;
            errdefer entry.memory.deinit();
            self.cancelBiff();
            if (try self.mailProvider().resumeCheck(a, self.dispatcher(), entry.checks)) |remaining| {
                self.pending_biff = .{ .memory = entry.memory, .checks = remaining, .depth = self.cause };
            } else entry.memory.deinit();
            return;
        }
        if (cmd.kind == .manager_proxy) {
            if (self.bridge.config.headless or self.close_by != null or self.done or self.stage.manager_proxy == null) return;
            try self.bridge.signal(a, .{ .kind = .manager_proxy, .manager_proxy = cmd.number == 1 });
            return;
        }
        if (cmd.kind == .talk_ghost or cmd.kind == .compatible_mode) {
            if (self.close_by != null) return;
            var talk = self.stage.talk_options;
            if (cmd.kind == .talk_ghost) talk.talk_ghost = !talk.talk_ghost else talk.compatible_mode = !talk.compatible_mode;
            try self.persist(a, .{ .talk = talk });
            self.stage.talk_options = talk;
            return;
        }
        if (cmd.kind == .reload) {
            if (self.close_by == null) try self.bridge.signal(a, .{ .kind = .reload, .scope = cmd.scope, .menu_scope = cmd.menu_scope });
            return;
        }
        if (cmd.kind == .window_state and is(cmd.value, "minimize")) {
            _ = self.requestMinimize(.user);
            return;
        }
        if (cmd.kind == .quiet) {
            self.stage.quiet = !self.stage.quiet;
            // Like sound,stop: release current waits and loops, but retain
            // any terminal events already delivered by the output thread.
            if (self.stage.quiet) self.bridge.sound.stop(self.io, self.gpa);
            return self.persist(a, .{ .quiet = self.stage.quiet });
        }
        if (cmd.kind == .language or cmd.kind == .charset) {
            if (cmd.scope != 0 or self.close_by != null or self.bridge.config.headless) return;
            if (cmd.kind == .language) {
                if (lang.Code.parse(cmd.value) == null) return;
                return self.bridge.signal(a, .{ .kind = .language, .target = cmd.value });
            }
            if (self.stage.encoding == null) return;
            const encoding = @import("charset.zig").Fallback.parse(cmd.value) orelse return;
            try self.persist(a, .{ .encoding = encoding });
            self.stage.encoding = encoding;
            return;
        }
        // These come from an actual menu selection. The script playing in
        // the background does not confer (or remove) the user's authority.
        switch (cmd.kind) {
            .about, .system_info, .statistics => {
                if (self.bridge.config.headless or self.close_by != null or self.done) return;
                return self.bridge.signal(a, switch (cmd.kind) {
                    .about => .{ .kind = .open_settings, .target = "about" },
                    .system_info => .{ .kind = .open_system_info },
                    .statistics => .{ .kind = .statistics, .graph = cmd.graph orelse return },
                    else => unreachable,
                });
            },
            .address_bar, .purge_ghost_cache, .reload_info, .update_fmo => {
                if (self.bridge.config.headless or self.close_by != null or self.done) return;
                if (cmd.kind == .update_fmo) {
                    if (!self.bridge.config.direct_enabled) return;
                    return self.bridge.signal(a, .{ .kind = .update_fmo, .target = self.bridge.config.identity.id });
                }
                if (cmd.kind != .address_bar)
                    return self.bridge.signal(a, .{ .kind = if (cmd.kind == .reload_info) .reload_info else .purge_ghost_cache });
                var address = relay.AddressBar{ .scope = cmd.scope };
                if (self.stage.ghost_menu) {
                    inline for (.{ "left", "top" }) |axis| {
                        const answer = try self.send(a, .{ .id = "addressbar.default" ++ axis });
                        if (answer.value) |value|
                            @field(address, axis) = std.fmt.parseInt(i32, std.mem.trim(u8, value, " \t"), 10) catch null;
                    }
                }
                return self.bridge.signal(a, .{ .kind = .open_address_bar, .address = address });
            },
            inline .defined_only, .ignore_seriko_move => |kind| {
                const stage = &self.stage;
                if (kind == .defined_only and !stage.developer) return;
                if (!library.samePath(cmd.value, stage.info.shell.path)) return;
                var policy = stage.outfit.render_policy;
                const flag = &@field(policy, @tagName(kind));
                flag.* = !flag.*;
                return self.persist(a, .{ .shell_render = try stage.setRenderPolicy(policy) });
            },
            else => {},
        }
        const reset = cmd.kind == .ghost_options and is(cmd.value, "reset_display");
        if (self.display_reset_pending and (reset or cmd.kind == .shell_scale or cmd.kind == .balloon_scale or cmd.kind == .topmost)) {
            return self.deferred_display.pushBack(self.gpa, .{ .kind = cmd.kind, .scope = cmd.scope, .number = cmd.number, .epoch = self.stage.display_epoch });
        }
        if (reset) return self.requestDisplayReset(a, self.stage.display_epoch);
        if (cmd.kind == .shell or cmd.kind == .balloon) {
            _ = try self.switchAppearance(a, cmd, true);
            return;
        }
        if (cmd.kind == .shell_movement) {
            const shell = self.stage.info.shell.path;
            if (!library.samePath(cmd.value, shell)) return;
            const mode = std.enums.fromInt(t.Movement, cmd.number) orelse return;
            if (mode == self.stage.drag.movement) return;
            try self.stage.setMovement(mode);
            return self.persist(a, .{ .shell_movement = .{ .shell = shell, .mode = mode } });
        }
        if (cmd.kind == .balloon_correction) {
            self.stage.drag.balloon_correction = !self.stage.drag.balloon_correction;
            self.stage.dirty = true;
            return self.persist(a, .{ .balloon_correction = self.stage.drag.balloon_correction });
        }
        if (cmd.kind == .reset and cmd.value.len == 0) {
            if (speaks(try self.send(a, .{ .id = "OnResetWindowPos" }))) return;
            _ = try self.control(a, .{ .kind = .reset, .value = "shell" });
            return self.persist(a, .reset_shell_positions);
        }
        if (cmd.kind == .switch_ghost or cmd.kind == .call_ghost) return self.requestGhost(a, cmd, true);
        if (cmd.kind == .voice_synthesis or cmd.kind == .voice_recognition) {
            if (self.bridge.config.headless or self.close_by != null) return;
            if (cmd.kind == .voice_synthesis and self.synthesis != null) return self.stopSynthesis(a);
            return self.bridge.signal(a, .{
                .kind = if (cmd.kind == .voice_synthesis) .open_voice_synthesis else .open_voice_recognition,
                .scope = cmd.scope,
            });
        }
        if (cmd.kind == .talk_window) {
            const option = &self.stage.talk_window;
            if (is(cmd.value, "lower")) {
                option.lower = !option.lower;
            } else {
                option.raise = std.meta.stringToEnum(@FieldType(t.TalkWindow, "raise"), cmd.value) orelse return;
            }
            self.stage.dirty = true;
            return self.persist(a, .{ .talk_window = option.* });
        }
        if (!try self.control(a, cmd)) return;
        const stage = &self.stage;
        const change: Change = switch (cmd.kind) {
            .topmost => .{ .topmost = stage.display.topmost },
            .shell_scale => .{ .shell_scale = @intCast(stage.display.shell_scale) },
            .balloon_scale => .{ .balloon_scale = @intCast(stage.display.balloon_scale) },
            .dress => blk: {
                const part = stage.outfit.wardrobe.user orelse return;
                const choice = Change{ .dress = .{
                    .shell = stage.info.shell.path,
                    .scope = cmd.scope,
                    .id = cmd.number,
                    .category = part.category,
                    .name = part.name,
                    .selected = part.selected,
                    .clear_category = !part.selected and !part.multiple and !part.required,
                } };
                try stage.rememberDress(choice.dress);
                break :blk choice;
            },
            .reset => if (is(cmd.value, "all"))
                .reset_positions
            else if (is(cmd.value, "balloon"))
                .reset_balloon_positions
            else
                return,
            else => return,
        };
        try self.persist(a, change);
    }

    fn persist(self: *Session, a: Allocator, change: Change) !void {
        const stage = &self.stage;
        try self.bridge.signal(a, .{
            .kind = .personal,
            .personal = change,
            .display_revision = stage.display_revision,
            .display_epoch = stage.display_epoch,
        });
    }

    fn abortVanish(self: *Session, a: Allocator) void {
        if (self.vanish.phase == .idle) return;
        defer self.vanish.reset(self.gpa);
        if (self.vanish.phase == .asking or self.vanish.phase == .selected) {
            self.bridge.signal(a, .{ .kind = .vanish_abort, .vanish_id = self.vanish.id }) catch |err|
                std.log.warn("vanish cancellation: {t}", .{err});
        }
    }

    fn beginVanish(self: *Session, a: Allocator, target: Bytes) !bool {
        if (self.bridge.config.headless or self.done or self.close_by != null or self.vanish.phase != .idle) return false;
        if (library.match(self.stage.info.installed, self.stage.g.root) == null) return false;
        // Copy before interrupting the program containing the selector.
        {
            const requested = try self.gpa.dupe(u8, target);
            errdefer self.gpa.free(requested);
            try self.interrupt(a);
            const answer = try self.send(a, .{ .id = "OnVanishSelecting" });
            if (answer.status < 200 or answer.status >= 300) return error.VanishEventFailed;
            self.restore_at = null;
            self.vanish = .{ .phase = .selecting, .id = self.vanish.id +% 1, .depth = self.cause, .payload = requested };
        }
        if (!self.stage.player.busy) self.done = try self.vanish.complete(self.bridge, a);
        return true;
    }

    fn decideVanish(self: *Session, a: Allocator, msg: relay.Notice) !void {
        if (self.vanish.phase != .asking or self.vanish.id != msg.vanish_id or self.done or self.close_by != null) return;
        const depth = self.vanish.depth;
        self.vanish.reset(self.gpa);
        if (msg.kind == .vanish_declined) {
            try self.interrupt(a);
            _ = try self.fire(a, .{ .id = "OnVanishCancel" }, .replace, depth);
            return;
        }
        const answer = try self.fire(a, .{ .id = "OnVanishSelected" }, .replace, depth);
        if (answer.status < 200 or answer.status >= 300) return error.VanishEventFailed;
        const farewell = answer.script orelse "";
        if (self.publicScript().len != 0 and !privateScript(farewell))
            self.vanish.payload = try self.gpa.dupe(u8, farewell);
        self.vanish.phase = .selected;
        if (!self.stage.player.busy) self.done = try self.vanish.complete(self.bridge, a);
    }

    fn control(self: *Session, a: Allocator, c: t.Control) anyerror!bool {
        const stage = &self.stage;
        const now = relay.time(self.io);
        switch (c.kind) {
            .none => {},
            .install, .portal, .recommend, .address_bar, .purge_ghost_cache, .reload_info, .update_fmo, .manager_proxy, .call_temporary, .keep_temporary, .talk_ghost, .compatible_mode, .voice_synthesis, .voice_recognition, .recent_plugin, .recent_headline, .about, .system_info, .language, .charset, .shell_movement, .balloon_correction, .quiet, .defined_only, .ignore_seriko_move, .talk_window => return error.NativeMenuOnly,
            .package_update => {
                // Neither an inline frame nor a root installed by a nested
                // raise/restart, peer, timer or ValueNotify can ask for consent.
                const player = &stage.player;
                if (player.external or player.depth != 1 or !player.programs[0].direct_local or self.close_by != null) return false;
                const req = @import("explorer/update/request.zig").Request.parse(c.args);
                if (req.invalid or self.bridge.config.headless) {
                    const err = if (req.invalid) error.InvalidSelection else error.Headless;
                    for (try req.failures(a, err)) |event| _ = try self.send(a, event);
                } else try self.bridge.signal(a, .{ .kind = .package_update, .others = c.args, .depth = self.cause });
                return true;
            },
            .check_biff, .sense_headline => {
                if (stage.player.external or self.close_by != null or self.cause > max_depth) return false;
                if (c.kind == .check_biff) {
                    self.cancelBiff();
                    if (try self.mailProvider().check(a, self.dispatcher(), c.value)) |checks| {
                        var memory = Arena.init(self.gpa);
                        errdefer memory.deinit();
                        const owned = try checks.own(memory.allocator());
                        self.pending_biff = .{ .memory = memory, .checks = owned, .depth = self.cause };
                    }
                } else if (self.bridge.config.headless or c.value.len > 1024) {
                    _ = try self.send(a, .{ .id = "OnHeadlinesenseFailure", .refs = &.{"can't download"}, .external = true, .sender_type = "external,headline" });
                } else {
                    try self.bridge.signal(a, .{ .kind = .sense_headline, .target = c.value, .depth = self.cause });
                }
                return true;
            },
            .empty_recycle_bin => {
                // Session depth tracks event chains, not the currently
                // executing program after an embed returns to its parent.
                if (stage.player.external or self.close_by != null or stage.player.depth != 1 or
                    self.bin_allowed != stage.generation or self.bridge.config.headless) return false;
                self.bin_allowed = null;
                try self.bridge.signal(a, .{ .kind = .empty_recycle_bin, .bin_generation = stage.generation });
                self.bin_pending = .{ .generation = stage.generation, .at = now };
                return true;
            },
            .request_upgrade => {
                // Session.depth bounds the causal chain, not the active program.
                // Only the original root can spend this grant after an embed.
                if (stage.player.external or stage.player.biff or stage.player.depth != 1 or self.upgrade_generation != stage.generation or
                    self.bridge.config.headless or self.close_by != null) return false;
                self.upgrade_generation = null;
                try self.bridge.signal(a, .{ .kind = .request_upgrade, .trigger = .script, .scope = c.scope });
                return true;
            },
            .query_sntp, .correct_sntp => {
                if (self.close_by != null or self.bridge.stop.isSet() or stage.player.depth != 1) return false;
                const access = stage.player.clock_access;
                // Session.depth tracks event causality, not the active program
                // after an embed returns. Only a local root was granted .query.
                if (access == .query and !stage.player.external) {
                    if (c.kind == .query_sntp) try self.sntp.begin(a, self.clockHost()) else try self.sntp.correct(a, self.clockHost());
                } else if (access == .compare and c.kind == .correct_sntp) {
                    stage.player.clock_access = .restricted;
                    try self.sntp.correct(a, self.clockHost());
                } else return false;
                return true;
            },
            .web_request => {
                if (stage.player.external or self.close_by != null or self.depth >= max_depth) return false;
                if (try self.web.start(a, self.bridge, stage.g, stage.generation, self.depth + 1, c.args[1..])) |failure| {
                    _ = try self.fire(a, try detached(a, failure), .web_reply, self.depth + 1);
                }
                return true;
            },
            .vanish_ghost => return self.beginVanish(a, c.value),
            .messenger => {
                if (self.bridge.config.headless or self.close_by != null or (c.args.len != 0 and stage.player.external)) return false;
                try self.bridge.signal(a, .{ .kind = .open_messenger });
                return true;
            },
            .script_install => {
                if (stage.player.external or stage.player.confidential or self.close_by != null or self.cause > max_depth) return false;
                try self.bridge.signal(a, .{ .kind = .request_install, .others = c.args[2..], .scope = c.scope, .depth = self.cause });
            },
            .asset_export => {
                if (stage.player.external or self.close_by != null or self.depth >= max_depth) return false;
                self.asset_requests.execute(a, stage, c.args, self.depth + 1, self.plugins.developer) catch |err| {
                    if (err == error.OutOfMemory) return err;
                    if (assets.dumpCallback(c.args)) |id| {
                        // A replying event may replace the program owning c.args.
                        try self.dumpComplete(a, try a.dupe(u8, id), "0", self.depth + 1);
                    }
                    return false;
                };
                return true;
            },
            .settings, .settings_help, .package_readme, .ghost_terms => {
                if (self.bridge.config.headless or self.close_by != null) return false;
                if (c.kind == .settings and c.args.len == 0) {
                    self.bridge.open_settings.store(true, .release);
                } else try self.bridge.signal(a, switch (c.kind) {
                    .settings => .{ .kind = .open_settings, .target = c.value },
                    .settings_help => .{ .kind = .open_help, .target = c.value },
                    .package_readme => .{ .kind = .open_readme, .scope = c.scope, .reason = c.value, .target = if (c.args.len == 4) c.args[3] else "" },
                    .ghost_terms => .{ .kind = .open_ghost_terms },
                    else => unreachable,
                });
                return true;
            },
            .open_inspector, .shiori_debug => {
                if (!self.inspector.unlocked or !self.online() or self.close_by != null or self.done) return false;
                if (c.kind == .open_inspector) {
                    try self.bridge.signal(a, .{ .kind = .open_inspector, .target = c.value, .scope = c.scope });
                } else {
                    const changed = self.inspector.toggle(a, self.inspectorDispatcher(), .enable_debug, c.number != 0) catch |err| switch (err) {
                        error.InspectorModeRejected => return false,
                        else => return err,
                    };
                    if (changed) try self.bridge.signal(a, .{ .kind = .inspector_changed });
                }
                return true;
            },
            .ghost_options => {
                if (self.bridge.config.headless or c.value.len != 0) return false;
                try self.bridge.signal(a, .{ .kind = .open_ghost_options });
                return true;
            },
            .statistics => {
                if (self.bridge.config.headless or self.close_by != null or stage.player.external) return false;
                try self.bridge.signal(a, .{ .kind = .statistics, .graph = c.graph orelse return false, .depth = self.cause });
                return true;
            },
            .explorer => {
                if (self.bridge.config.headless or self.close_by != null) return false;
                try self.bridge.signal(a, .{ .kind = if (is(c.value, "calendar")) .open_calendar else .open_explorer, .target = c.value, .scope = c.scope });
                return true;
            },
            .wallpaper => {
                if (self.depth != 0 or self.bridge.config.headless or self.close_by != null) return false;
                const request = Wallpaper.script(c.args[2..], now) orelse return false;
                if (!stage.player.claimWallpaper()) return false;
                try self.bridge.signal(a, .{ .kind = .wallpaper, .wallpaper = request });
                return true;
            },
            .tray => {
                if (stage.player.external) return false;
                try self.tray(a, c.args, self.depth);
                return true;
            },
            .system_dialog => {
                if (stage.player.external or self.bridge.config.headless or self.close_by != null) return false;
                var cmd = @import("system_dialog.zig").Command.parse(c.args) orelse return false;
                if (cmd.kind != .close) {
                    if (self.depth >= max_depth) return false;
                    cmd.callback_depth = self.depth + 1;
                }
                try self.bridge.signal(a, .{ .kind = .system_dialog, .dialog = cmd });
                return true;
            },
            .close_input => stage.prompt.closeBox(self.gpa, c),
            .switch_ghost, .call_ghost => {
                if (stage.player.external or stage.player.confidential) return false;
                try self.requestGhost(a, c, false);
            },
            .reload => {
                const command = reloads.Command.parse(c.args) orelse return false;
                return self.resourceControl(a, command, now) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled, error.EventChainLimit => return err,
                    else => {
                        std.log.warn("resource control: {t}", .{err});
                        return false;
                    },
                };
            },
            .close, .quit, .force_quit => {
                if (self.close_by != null and !(self.switching and (c.kind == .quit or c.kind == .force_quit))) return false;
                try self.bridge.signal(a, .{ .kind = switch (c.kind) {
                    .close => .close,
                    .quit => .quit,
                    .force_quit => .force_quit,
                    else => unreachable,
                }, .target = c.value, .scope = c.scope, .menu_scope = c.menu_scope });
            },
            .surface => {
                if (c.value.len > 0) {
                    const id = try surface.resolveAlias(self.io, a, stage.info.shell.path, c.scope, c.value, stage.outfit.render_policy.defined_only) orelse return false;
                    const signed = std.math.cast(i32, id) orelse return false;
                    try stage.player.setSurface(c.scope, signed);
                }
                if (stage.outfit.poses.get(c.scope) == stage.player.surface(c.scope)) {
                    stage.outfit.motion.resetAdjustments(c.scope, now);
                } else try self.pose(a, c.scope);
            },
            .animation => try stage.animation(c, now),
            .move => {
                try self.startMove(a, c);
                return true;
            },
            .window_group => if (!stage.groups.command(&stage.outfit.groups, c.args)) return false,
            .dress, .bind => {
                if (try stage.outfit.wardrobe.change(c)) {
                    self.explorerChanged();
                    stage.outfit.dimensions.clearRetainingCapacity();
                    try stage.applyBinds(a, c.scope, now);
                    for (try stage.outfit.wardrobe.notifications(a, c.scope)) |ev| _ = try self.send(a, ev);
                }
            },
            .shell, .balloon => return self.switchAppearance(a, c, false),
            .reset => {
                if (!is(c.value, "shell")) stage.reset_balloons = true;
                if (!is(c.value, "balloon")) {
                    stage.reset = true;
                    stage.moves.cancelAll();
                }
            },
            .topmost => stage.display.topmost = !stage.display.topmost,
            .window_state => {
                if (is(c.value, "minimize")) return self.requestMinimize(.script);
                const top = is(c.value, "stayontop");
                if (stage.display.topmost == top) return false;
                stage.display.topmost = top;
            },
            .shell_scale, .balloon_scale => {
                const old = stage.display;
                const percent = if (c.kind == .shell_scale) &stage.display.shell_scale else &stage.display.balloon_scale;
                const next = std.math.clamp(c.number, 25, 400);
                if (percent.* == next) return false;
                percent.* = next;
                stage.dirty = true;
                self.displayChanged(a, old);
            },
            .hide_balloon => try self.dismiss(a, c.scope),
            .communicate, .input, .teach => try self.openPrompt(a, c, now),
            .get_property, .set_property, .property => try self.property(a, c, self.depth),
            .select_mode, .collision_mode => {
                if (try stage.shell_modes.change(a, stage, c)) |ev| _ = try self.send(a, ev);
            },
            .passive, .induction => {
                const requested: DialogueMode = if (c.kind == .passive) .passive else .induction;
                if (c.number != 0) {
                    self.setDialogueMode(requested, now);
                } else if (stage.player.dialogue_mode == requested) self.setDialogueMode(.normal, now);
            },
            .leave_dialogue => self.setDialogueMode(.normal, now),
            .force_break => {
                self.setDialogueMode(.normal, now);
                try self.interrupt(a);
            },
            .other_talk => self.listen_talk = if (is(c.value, "before")) .before else if (is(c.value, "true") or is(c.value, "after")) .after else .disabled,
            .other_surface => self.listen_surface = is(c.value, "true") or is(c.value, "1"),
            .script => try self.play(a, .{ .id = "" }, c.value, .replace, 0),
        }
        stage.dirty = true;
        return true;
    }

    fn openPrompt(self: *Session, a: Allocator, c: t.Control, now: u64) !void {
        const prompt = &self.stage.prompt;
        const kind = @import("prompt_value.zig").Kind.of(c);
        const clock = switch (kind) {
            .dateinput, .timeinput => try self.variables(a, self.stage.player.external, null),
            else => t.Variables{},
        };
        try prompt.open(self.gpa, c, now, clock);
        if (!prompt.active()) return;
        prompt.encoding = self.client.charset;
        // Native controls have no script cause. A script-originated editor
        // must not acquire authority by waiting for a gesture.
        prompt.desktop_allowed = self.cause == 0 or self.desktopCurrent();
        // No borrowed program arguments survive a possibly replacing SHIORI call.
        if (kind == .teachbox) try self.linkedEvent(a, .{ .id = "OnTeachStart" }, prompt.desktop_allowed, .replace);
        const name = @tagName(kind);
        inline for (.{ "left", "top" }) |axis| {
            var buf: [40]u8 = undefined;
            const id = std.fmt.bufPrint(&buf, "{s}.default" ++ axis, .{name}) catch unreachable;
            const answer = try self.send(a, .{ .id = id });
            if (answer.value) |v| @field(prompt.position, axis) = std.fmt.parseInt(i32, v, 10) catch null;
        }
        if (kind.completes()) {
            const answer = try self.send(a, .{
                .id = "inputbox.autocomplete",
                .refs = if (kind == .inputbox) &.{ name, prompt.id } else &.{name},
            });
            if (answer.value) |list| try prompt.setCompletions(self.gpa, list);
        }
    }

    fn menuResource(ctx: *anyopaque, a: Allocator, event: t.Event) anyerror!t.Answer {
        const self: *Session = @ptrCast(@alignCast(ctx));
        return self.fire(a, event, .menu_resource, self.cause) catch |err| switch (err) {
            error.InvalidUtf8, error.InvalidEncoding, error.UnsupportedCharset => return .{},
            else => return err,
        };
    }

    fn revokeMenuActions(self: *Session) void {
        self.bridge.revokeSites();
        self.stage.mail_menu.deinit();
    }

    fn openMenu(self: *Session, a: Allocator, point: t.Point, scope: u32) !void {
        if (self.bridge.config.headless) return;
        const resources = if (self.stage.ghost_menu) try menu.query(a, self.gpa, .{ .context = self, .call = menuResource }, scope) else &.{};
        var local: [3]t.Resource = undefined;
        var flags = std.ArrayList(t.Resource).initBuffer(&local);
        if (self.synthesis != null) flags.appendAssumeCapacity(.{ .id = "yassp.synthesis", .value = "1" });
        if (self.inspector.unlocked) flags.appendAssumeCapacity(.{ .id = "yassp.developer", .value = "1" });
        if (@import("terms/documents.zig").hasTerms(self.io, a, self.stage.g.root))
            flags.appendAssumeCapacity(.{ .id = "yassp.terms", .value = "1" });
        if (resources.len == 0) return self.publish(a, point, scope, flags.items);
        if (flags.items.len == 0) return self.publish(a, point, scope, resources);
        try self.publish(a, point, scope, try std.mem.concat(a, t.Resource, &.{ resources, flags.items }));
    }

    fn interrupt(self: *Session, a: Allocator) !void {
        self.abortVanish(a);
        const switching = self.switching;
        if (switching) {
            try self.bridge.signal(a, .{ .kind = .switch_cancelled });
            // The supervisor skips reset requests from closing residents.
            // A canceled switch cannot leave the resumed menu blocked.
            self.retireDisplayEdits();
            self.switching = false;
            self.parking = false;
            self.close_by = null;
            self.stage.player.reading.enabled = self.synthesis != null;
        }
        self.bridge.sound.stop(self.io, self.gpa);
        defer if (switching) self.resumeSettings(a);
        try self.dismissBalloon(a);
    }

    fn dismissBalloon(self: *Session, a: Allocator) !void {
        try self.finishTalk(a, true);
        try self.savePublic();
        self.cancelVoiceReply();
        self.stage.clear();
        self.hover = null;
        self.timeout_at = null;
        self.restore_at = if (self.stage.player.dialogue_mode == .normal) relay.time(self.io) +| 15000 else null;
    }

    // A character reference may have no reversible mapping in the Ghost's
    // charset. Send an empty caption as for an image-only link, keeping the
    // displayed label, ID, extra references and security level intact.
    fn callbackLink(self: *const Session, link: t.Link) !t.Link {
        var result = link;
        @import("charset.zig").check(link.label, self.client.charset) catch |err| switch (err) {
            error.UnrepresentableCharacter => result.label = "",
            else => return err,
        };
        return result;
    }

    // Clear the old page before dispatch: the response may start a new one.
    fn dismiss(self: *Session, a: Allocator, scope: u32) !void {
        const player = &self.stage.player;
        if (!player.busy and !player.hasBalloon()) return;
        if (try self.expiredBeforeInput(a, relay.time(self.io))) return;
        const script = try a.dupe(u8, player.source);
        const event = biff.protect(.{
            .id = if (!player.busy) "OnBalloonClose" else if (self.sstp_talk) "OnSSTPBreak" else "OnBalloonBreak",
            .refs = if (player.busy) &.{ script, try a.print("{d}", .{scope}), try a.print("{d}", .{player.position()}) } else &.{script},
            .external = player.external,
            .confidential = player.confidential,
            .suppress_log = player.suppress_log,
        }, player.biff);
        const restored = !player.busy and player.keep_balloon and !player.choices() and self.restore_at == null;
        try self.interrupt(a);
        if (restored) self.restore_at = null;
        _ = try self.send(a, event);
    }

    fn choose(self: *Session, a: Allocator, target: interaction.Selection, link: t.Link, g: relay.Gesture) !bool {
        const confidential = link.confidential;
        // A public \C continuation can leave a private choice on the page.
        const blocked = self.desktop_blocked;
        self.desktop_blocked = blocked or !link.desktop_allowed;
        defer self.desktop_blocked = blocked;
        const private = link.biff;
        const mode = linkMode(link);
        if (target.script) |script| {
            try self.play(a, biff.protect(.{ .id = "", .external = script.external, .confidential = script.confidential, .suppress_log = script.suppress_log }, private), try a.dupe(u8, script.text), mode, 0);
            return true;
        }
        for ([_]?t.Event{ target.primary, target.fallback }) |candidate| {
            var event = try detached(a, candidate orelse continue);
            event.confidential = confidential;
            if (speaks(try self.fire(a, biff.protect(event, private), mode, self.cause)) or !self.currentBalloon(g)) return true;
        }
        return false;
    }

    fn edit(self: *Session, a: Allocator, input: t.Input) !void {
        self.stage.dirty = true;
        const allowed = self.stage.prompt.desktop_allowed;
        const ev = try self.stage.prompt.handle(self.gpa, a, input, relay.time(self.io)) orelse return;
        const blocked = self.desktop_blocked;
        self.desktop_blocked = blocked or !allowed;
        defer self.desktop_blocked = blocked;
        const answer = try self.send(a, ev);
        if (!speaks(answer) and is(ev.id, "OnUserInputCancel") and ev.refs.len > 1 and is(ev.refs[1] orelse "", "timeout"))
            _ = try self.send(a, .{ .id = "OnUserInput", .refs = ev.refs, .confidential = ev.confidential, .suppress_log = ev.suppress_log });
    }

    fn turnPage(self: *Session, now: u64) void {
        self.vanish.turn_due = null;
        self.hover = null;
        // A page turn invalidates old gestures but continues the same talk.
        const previous = self.stage.generation;
        self.stage.generation +%= 1;
        if (self.bin_allowed == previous) self.bin_allowed = self.stage.generation;
        if (self.upgrade_generation == previous) self.upgrade_generation = self.stage.generation;
        if (self.web_root == previous) self.web_root = self.stage.generation;
        self.web.turnPage(previous, self.stage.generation);
        self.sntp.turnPage(previous, self.stage.generation);
        if (self.pending_shell) |*pending| {
            if (pending.generation == previous) pending.generation = self.stage.generation;
        }
        self.stage.player.advance(now);
    }

    fn chooseSite(self: *Session, a: Allocator, cmd: t.Control) !void {
        if (self.close_by != null or self.bridge.config.headless or !self.stage.ghost_menu or !self.stage.player.dialogue_mode.allowsUser(cmd.kind)) return;
        const site = @import("menu/sites.zig").Site.parse(cmd.value) orelse return;
        const ev = try site.choice(a, cmd);
        const generation = self.stage.generation;
        const reply = try self.send(a, ev);
        if (!speaks(reply) and generation == self.stage.generation) {
            var source = ev;
            source.external = reply.external;
            try self.play(a, source, site.script() orelse site.talk, .replace, 0);
        }
        if (site.script() == null and !self.done) try self.bridge.acceptSite(cmd.site_serial, site.target);
    }

    fn handled(self: *Session, a: Allocator, event: t.Event) !bool {
        // A nested ValueNotify may replace the target without a Value.
        const generation = self.stage.generation;
        return speaks(try self.send(a, event)) or generation != self.stage.generation;
    }

    // Only Down, Up and Click have a pre-Ex middle-button form. The
    // corresponding Ex handler always has first refusal.
    fn button(self: *Session, a: Allocator, event: t.Event, b: u8) !bool {
        if (try self.handled(a, event)) return true;
        if (b != 2) return false;
        var args = event.refs[0..7].*;
        args[5] = "2";
        return self.handled(a, .{ .id = event.id[0 .. event.id.len - "Ex".len], .refs = &args });
    }

    fn click(self: *Session, a: Allocator, input: t.Input, hit: t.Hit, moved: bool, now: u64) !void {
        if (moved) {
            self.clicks = .{};
            _ = try self.button(a, try interaction.mouse(a, "OnMouseUp", input, hit), input.button);
            return;
        }
        const count = self.clicks.record(input, hit, now);
        var single: ?t.Event = null;
        if (input.kind == .up) {
            const sequence = try interaction.release(a, input, hit);
            if (try self.button(a, sequence.primary.?, input.button)) return;
            single = sequence.fallback;
        }
        if (count >= 3 and try self.handled(a, try interaction.multiple(a, input, hit, count))) return;
        if (count % 2 == 0) {
            _ = try self.send(a, try interaction.mouse(a, "OnMouseDoubleClick", input, hit));
        } else {
            const event = single orelse try interaction.mouse(a, "OnMouseClick", input, hit);
            if (!try self.button(a, event, input.button) and input.button == 1 and !hit.region.nocontextmenu)
                try self.openMenu(a, input.point, hit.scope);
        }
    }

    fn sampleStroke(self: *Session, a: Allocator, input: t.Input, hit: t.Hit) !bool {
        const stroke = &self.stroke;
        if (stroke.origin.part != .shell or (input.kind == .up and input.button != stroke.button)) return false;
        if (hit.part == .balloon or hit.scope != stroke.origin.scope) {
            stroke.cancel();
            return false;
        }
        defer if (input.kind == .up) stroke.cancel();
        var source = input;
        source.button = stroke.button;
        source.touch = stroke.touch;
        const drag = self.stage.player.dialogue_mode == .normal and (stroke.button == 1 or (stroke.button == 0 and !stroke.origin.region.nodrag));
        const first = stroke.angle == null;
        if (stroke.sample(input.point, hit.point)) |step| {
            if (first and drag) _ = try self.send(a, try interaction.mouse(a, "OnMouseDragStart", source, stroke.origin));
            const answer = try self.send(a, try interaction.gesture(a, stroke.origin, hit, step.direction, stroke.angle.?));
            if (step.wheel != 0 and answer.status == 204) {
                source.wheel = step.wheel;
                _ = try self.send(a, try interaction.mouse(a, "OnMouseWheel", source, hit));
            }
        }
        const angle = stroke.angle orelse return false;
        if (input.kind == .up) {
            _ = try self.send(a, try interaction.gesture(a, stroke.origin, hit, "end", angle));
            if (drag) _ = try self.send(a, try interaction.mouse(a, "OnMouseDragEnd", source, hit));
        }
        return true;
    }

    // A valid 204 is cacheable. A malformed optional resource is not: still
    // deliver this gesture and let a subsequent gesture refresh the same hit.
    fn tooltipValue(self: *Session, a: Allocator, event: t.Event) !?Bytes {
        const answer = self.send(a, event) catch |err| switch (err) {
            error.InvalidShioriResponse,
            error.InvalidStartLine,
            error.IncompleteMessage,
            error.InvalidBody,
            error.TrailingData,
            error.InvalidHeader,
            error.InvalidContentLength,
            error.UnknownProtocol,
            error.UnsupportedVersion,
            error.UnsupportedCharset,
            error.InvalidEncoding,
            error.InvalidUtf8,
            error.UnrepresentableCharacter,
            => return null,
            else => return err,
        };
        return answer.value orelse "";
    }

    fn currentLink(self: *const Session, scope: u32, index: u32, revision: u64, choice_revision: u64) ?t.Link {
        const player = &self.stage.player;
        if (revision != player.linkRevision(scope)) return null;
        const link = player.link(scope, index) orelse return null;
        return if (link.revision == choice_revision) link else null;
    }

    fn currentBalloon(self: *const Session, g: relay.Gesture) bool {
        if (g.generation != self.stage.generation) return false;
        const hit = g.hit;
        return self.currentLink(hit.scope, hit.label orelse return true, hit.link_revision, hit.choice_revision) != null;
    }

    fn feedback(self: *Session, a: Allocator, g: relay.Gesture) !void {
        const hit = g.hit;
        if (hit.part == .empty) {
            self.feedback_id = null;
            return;
        }
        if (hit.part == .balloon and !self.currentBalloon(g)) return;
        if (self.feedback_id == g.feedback_id) return;
        const tip: ?Bytes = if (hit.part == .shell) shell: {
            if (self.stage.pointerState().lookup(hit.scope, .text, hit.region.name)) |text| break :shell text;
            if (self.stage.player.critical) break :shell "";
            break :shell try self.tooltipValue(a, try interaction.tooltip(a, hit));
        } else balloon: {
            if (self.stage.player.critical) break :balloon "";
            const link = self.stage.player.link(hit.scope, hit.label orelse break :balloon "") orelse break :balloon "";
            if (link.anchor or link.confidential) break :balloon "";
            const value = try self.tooltipValue(a, try detached(a, try interaction.choiceTooltip(a, try self.callbackLink(link))));
            if (!self.currentBalloon(g)) return;
            break :balloon value;
        };
        self.bridge.publishFeedback(try @import("preview/feedback.zig").Feedback.create(self.io, self.gpa, &self.stage, hit, g.feedback_id, tip orelse ""));
        self.feedback_id = if (tip != null) g.feedback_id else null;
    }

    fn consumeInput(self: *Session, a: Allocator, data: relay.Input) !void {
        var memory = data.memory;
        defer memory.deinit();
        if (data.value.relations != null) {
            // Transfer the queued peer names and rectangles before dispatch:
            // even an OnOtherOverlap reply can move against the new snapshot.
            if (self.movement_memory) |*previous| previous.deinit();
            self.movement_memory = null;
            self.movement_peers = data.movement_peers;
            if (data.movement_peers.len != 0) {
                self.movement_memory = memory;
                memory = .init(self.gpa);
            }
        }
        try self.gesture(a, data.value);
    }

    fn cancelPointer(self: *Session) void {
        self.pointer_at = null;
        self.clicks = .{};
        self.stroke.cancel();
    }

    fn gesture(self: *Session, a: Allocator, g: relay.Gesture) !void {
        if (g.os_event) |event| {
            if (self.close_by != null or self.done) return;
            defer if (self.minimized) self.cancelPointer();
            try event.dispatch(a, self.dispatcher(), &self.minimized, &self.os_window, self.client.charset);
            return;
        }
        const input = g.input;
        var hit = g.hit;
        const now = relay.time(self.io);
        if (g.feedback_only) {
            if (hit.part != .shell) try self.stationaryLink(a, g, now);
            return self.feedback(a, g);
        }
        if (input.kind != .tick) self.idle_from = now;
        if (input.kind != .tick or g.control != null) self.temporary_since = null;
        if (g.control) |cmd| return switch (cmd.kind) {
            .portal, .recommend => self.chooseSite(a, cmd),
            // Unlike Explorer, a dismissed popup has no row to refresh.
            .dress => self.userControl(a, cmd) catch |err| switch (err) {
                error.StaleSelection => {},
                else => return err,
            },
            else => self.userControl(a, cmd),
        };
        if (g.relations) |relations| return self.geometry.global.update(self.gpa, a, self.dispatcher(), relations, true);
        if (input.kind == .key and input.ctrl and input.shift and input.vk == 'M' and self.synthesis != null)
            return self.stopSynthesis(a);
        if (interaction.shortcut(&input)) |cmd| return self.userControl(a, cmd);
        if (self.vanish.playing() and hit.part == .balloon and input.button == 0) {
            if (g.moved or g.generation != self.stage.generation) return;
            if (input.kind == .double_click) {
                const at = self.stage.player.interruption();
                const script = try a.dupe(u8, at.script);
                const external = self.stage.player.external;
                const confidential = self.stage.player.confidential;
                const suppress_log = self.stage.player.suppress_log;
                try self.interrupt(a);
                _ = try self.send(a, .{ .id = "OnVanishButtonHold", .external = external, .confidential = confidential, .suppress_log = suppress_log, .refs = &.{
                    script, try a.print("{d}", .{hit.scope}), try a.print("{d}", .{at.position}),
                } });
                return;
            }
            // Don't let the first release of a double click finish a page.
            if (input.kind == .up and hit.label == null) {
                if (self.stage.player.waiting) self.vanish.turn_due = now +| input.double_click_ms +| 1;
                return;
            }
            if (input.kind == .move) return;
        }
        if (input.kind == .key or input.kind == .text) {
            // A prompt can outlive several scripts. Accept only input for
            // that instance, never an older editor or an ordinary key.
            const active = self.stage.prompt.active();
            if (g.editor_serial != (if (active) self.stage.prompt.serial else 0)) return;
            if (active) {
                if (self.stage.player.balloon_lock != .unlocked) return;
                return self.edit(a, input);
            }
        }
        const player = &self.stage.player;
        if (hit.slider_value) |value| {
            const prompt = &self.stage.prompt;
            if (player.balloon_lock != .unlocked or g.generation != self.stage.generation or
                prompt.kind != .sliderinput or hit.editor_serial != prompt.serial) return;
            self.cancelPointer();
            if (g.feedback_id != 0) try self.feedback(a, g);
            if (prompt.deadline()) |due| if (now >= due) return self.edit(a, .{ .kind = .tick });
            if (try prompt.setSlider(self.gpa, value)) self.stage.dirty = true;
            return;
        }
        const modes = &self.stage.shell_modes;
        if (input.kind == .focus_lost and modes.lostCapture(input.window)) self.stage.dirty = true;
        if (hit.selection != null) {
            if (!player.critical) {
                if (try modes.pointer(a, input, hit, &self.stage.dirty)) |ev| _ = try self.send(a, ev);
            } else if (input.kind == .up and modes.lostCapture(input.window)) self.stage.dirty = true;
            return;
        }
        if (hit.part == .shell and modes.active.contains(hit.scope)) return;
        const can_break = player.dialogue_mode == .normal and !player.no_break;
        switch (input.kind) {
            .tick => {
                if (input.screen.x > 0) self.screen = input.screen;
                self.shell_visible = input.shell_visible;
                if (g.visibility_interrupted) self.temporary_since = null;
                self.offscreen = input.offscreen;
                if (input.idle_ms) |ms| self.idle_from = now -| ms;
                var observation_error: ?anyerror = null;
                if (input.geometry) |data| {
                    self.offscreen = for (data.windows) |win| {
                        if (win.clipped) break true;
                    } else false;
                    if (!data.eql(self.geometry.previous.view())) self.bridge.reportWindows(data.windows);
                    self.properties.windows = data.windows;
                    defer self.properties.windows = self.geometry.previous.view().windows;
                    // The next geometry-only tick omits handles. A rejected
                    // display event must not consume a one-shot HWND update.
                    self.geometry.observe(self.gpa, a, self.dispatcher(), data) catch |err| {
                        observation_error = err;
                    };
                }
                if (input.handles.len != 0) {
                    // A geometry-only tick omits HWNDs. Retain the most recent
                    // complete list beyond the lifetime of this input job.
                    const handles = self.handles[0..input.handles.len];
                    @memcpy(handles, input.handles);
                    self.stage.info.handles = handles;
                    if (!self.stage.info.legacy) try lifecycle.notifyWindows(a, self.dispatcher(), handles);
                }
                if (observation_error) |err| return err;
            },
            .minimize, .restore => {
                if (input.kind == .minimize and self.minimize_reason == .system and !self.os_window.forced and player.dialogue_mode == .passive) {
                    self.bridge.restore_minimized.store(true, .release);
                    return;
                }
                const reason = @tagName(self.minimize_reason);
                if (input.kind == .restore) self.minimize_reason = .system;
                if (!self.os_window.manualChanged(input.kind == .minimize, &self.minimized)) return;
                if (self.minimized) self.cancelPointer();
                _ = try self.send(a, .{
                    .id = if (self.minimized) "OnWindowStateMinimize" else "OnWindowStateRestore",
                    .notify = self.minimized,
                    .refs = &.{reason},
                });
            },
            .key => {
                if (self.inspector.unlocked and input.ctrl and input.shift and !input.alt and input.vk == 'I')
                    return self.userControl(a, .{ .kind = .open_inspector, .scope = input.window.scope, .value = "developer" });
                if (input.ctrl and input.shift and (input.vk == 123 or input.vk == 121)) return self.userControl(a, .{ .kind = .reset, .value = "all" });
                if (player.waiting and (input.vk == 13 or input.vk == 32)) {
                    if (g.generation == self.stage.generation) self.turnPage(now);
                    return;
                }
                const response = try self.send(a, try interaction.key(a, input, input.window.scope));
                if (!speaks(response) and input.vk == 27 and can_break and g.generation == self.stage.generation) try self.dismiss(a, input.window.scope);
            },
            .drop => {
                if (player.dialogue_mode != .normal or self.close_by != null) return;
                if (self.plugins.developer and !self.bridge.config.headless and self.close_by == null and drops.singlePath(input) and
                    (library.samePath(input.text, self.stage.g.root) or library.match(self.stage.info.installed, input.text) != null))
                {
                    if (self.pending_drop) |pending| {
                        if (pending.entering and pending.commit == null) drops.cancel(&self.pending_drop);
                    }
                    try self.asset_requests.submit(a, self.bridge, .{ .dropped = input.text }, null, "", 0);
                    return;
                }
                try drops.dispatch(a, self.bridge, self.dispatcher(), input, self.client.charset, &self.pending_drop);
            },
            .move, .leave, .focus_lost => {
                if (input.kind != .move or player.critical) {
                    self.pointer_at = null;
                    self.clicks = .{};
                    if (input.kind == .focus_lost or player.critical) self.stroke.cancel();
                }
                if (player.critical) {
                    if (g.feedback_id != 0) try self.feedback(a, g);
                    self.hover = null;
                    self.pointer.part = .empty;
                    return;
                }
                try self.move(a, g, now);
                if (g.feedback_id != 0 or hit.part == .empty) try self.feedback(a, g);
                if (input.kind == .move) _ = try self.sampleStroke(a, input, hit);
            },
            .wheel => {
                try self.stationaryLink(a, g, now);
                if (g.feedback_id != 0) try self.feedback(a, g);
                // Scrolling is independent of button capture, even if the
                // native pump routes it to a different window.
                self.pointer_at = null;
                self.clicks = .{};
                if (!player.critical and hit.part == .shell)
                    _ = try self.send(a, try interaction.mouse(a, "OnMouseWheel", input, hit));
            },
            .down, .up, .double_click, .drag_start, .drag_end => {
                if (g.feedback_id != 0) try self.feedback(a, g);
                self.pointer_at = null;
                if (player.critical or hit.part == .balloon or input.kind == .drag_start or input.kind == .drag_end) {
                    self.stroke.cancel();
                    self.clicks = .{};
                }
                if (input.kind == .double_click) self.stroke.cancel();
                var moved = g.moved;
                if (input.kind == .up and try self.sampleStroke(a, input, hit)) {
                    moved = true;
                    hit.part = .shell;
                }
                if (hit.part == .empty) return;
                // An unhandled right click on a protected balloon would
                // otherwise do nothing. Always provide a native escape route
                // there, even if the Ghost handles Shell clicks or locks input.
                if (player.dialogue_mode != .normal and input.kind == .up and input.button == 1 and !g.moved and
                    (hit.part == .balloon or player.critical or hit.region.nocontextmenu))
                {
                    if (g.generation == self.stage.generation)
                        try self.stage.publish(&self.properties, input.point, hit.scope, &.{});
                    return;
                }
                if (hit.editor != .none) {
                    if (player.balloon_lock != .unlocked or !self.stage.prompt.active() or hit.editor_serial != self.stage.prompt.serial or
                        input.kind != .up or input.button != 0 or g.moved or g.generation != self.stage.generation) return;
                    switch (hit.editor) {
                        .ok => try self.edit(a, .{ .kind = .key, .vk = 13 }),
                        .cancel => try self.edit(a, .{ .kind = .key, .vk = 27 }),
                        else => {},
                    }
                    return;
                }
                // The native pair replaces the second press and release.
                // Script break is a user action, not an OnMouse event.
                if (hit.part == .balloon and input.kind == .double_click) {
                    if (input.button == 0 and !g.moved and hit.label == null and self.currentBalloon(g) and
                        player.busy and can_break and !player.waiting and !player.choices())
                        try self.dismiss(a, hit.scope);
                    return;
                }
                // A critical section suppresses mouse events but may itself
                // require an explicit choice or page advance to finish.
                if (player.critical and !(hit.part == .balloon and input.button == 0 and
                    (hit.label != null or player.waiting))) return;
                if (hit.part == .balloon) {
                    if (input.kind != .up or g.moved or !self.currentBalloon(g)) return;
                    if (try self.expiredBeforeInput(a, now)) return;
                    if (input.button == 1) {
                        if (can_break) try self.dismiss(a, hit.scope);
                    } else if (input.button == 0) {
                        if (hit.label) |index| {
                            if (player.activateLink(hit.scope, index)) |link| {
                                if (link.anchor and !link.visited) self.stage.dirty = true;
                                self.voice_origin = link.voice_generation;
                                defer self.voice_origin = null;
                                const target = try interaction.select(a, try self.callbackLink(link));
                                if (!try self.choose(a, target, link, g) and !link.anchor) try self.interrupt(a);
                            }
                        } else if (player.waiting) self.turnPage(now) else if (can_break and !player.choices()) try self.dismiss(a, hit.scope);
                    }
                    return;
                }
                if (input.kind == .up or input.kind == .double_click) return self.click(a, input, hit, moved, g.at orelse now);
                if (input.kind == .down) {
                    try self.stroke.begin(self.gpa, input, hit);
                    _ = try self.button(a, try interaction.mouse(a, "OnMouseDown", input, hit), input.button);
                    return;
                }
                if (player.dialogue_mode != .normal) return;
                const id: Bytes = if (input.kind == .drag_start) "OnMouseDragStart" else "OnMouseDragEnd";
                _ = try self.send(a, try interaction.mouse(a, id, input, hit));
            },
            .close, .text, .reposition => {},
        }
    }

    fn linkedEvent(self: *Session, a: Allocator, ev: t.Event, allowed: bool, mode: Mode) !void {
        const blocked = self.desktop_blocked;
        self.desktop_blocked = blocked or !allowed;
        defer self.desktop_blocked = blocked;
        _ = try self.fire(a, ev, mode, self.cause);
    }

    fn stationaryLink(self: *Session, a: Allocator, g: relay.Gesture, now: u64) !void {
        if (!self.currentBalloon(g) or self.vanish.playing()) return;
        if (self.stage.player.critical) {
            self.hover = null;
            return;
        }
        try self.linkHover(a, g, now);
    }

    fn linkHover(self: *Session, a: Allocator, g: relay.Gesture, now: u64) !void {
        const hit = g.hit;
        if (self.hover) |h| if (hit.scope != h.scope or hit.label != h.label or hit.link_revision != h.revision or hit.choice_revision != h.choice_revision) {
            self.hover = null;
            var leave = try interaction.hover(a, null, h.anchor, false);
            leave.external = h.external;
            leave.confidential = h.confidential;
            leave.suppress_log = h.suppress_log;
            self.voice_origin = h.voice_generation;
            defer self.voice_origin = null;
            try self.linkedEvent(a, biff.protect(leave, h.biff), h.desktop_allowed, h.mode);
        };
        if (hit.label) |index| if (self.currentBalloon(g)) {
            if (self.stage.player.link(hit.scope, index)) |link| {
                if (self.hover == null) {
                    self.hover = .{ .generation = g.generation, .scope = hit.scope, .label = index, .revision = hit.link_revision, .choice_revision = hit.choice_revision, .anchor = link.anchor, .external = link.external, .at = now +| 500, .biff = link.biff, .confidential = link.confidential, .suppress_log = link.suppress_log, .voice_generation = link.voice_generation, .desktop_allowed = link.desktop_allowed, .mode = linkMode(link) };
                    self.voice_origin = link.voice_generation;
                    defer self.voice_origin = null;
                    var enter = try interaction.hover(a, try self.callbackLink(link), link.anchor, false);
                    enter.confidential = link.confidential;
                    try self.linkedEvent(a, try detached(a, biff.protect(enter, link.biff)), link.desktop_allowed, linkMode(link));
                } else if (g.input.kind == .move) self.hover.?.at = now +| 500;
            }
        };
    }

    fn move(self: *Session, a: Allocator, g: relay.Gesture, now: u64) !void {
        const hit = g.hit;
        const input = g.input;
        if (hit.part == .balloon and !self.currentBalloon(g)) return;
        _ = try self.expiredBeforeInput(a, now);
        try self.linkHover(a, g, now);
        const prev = self.pointer;
        const owner_changed = prev.part != hit.part or prev.scope != hit.scope;
        const changed = owner_changed or !is(prev.region.name, hit.region.name);
        if (hit.part != .shell or self.stroke.origin.part == .shell or g.moved) {
            self.pointer_at = null;
        } else if (changed or !std.meta.eql(prev.point, hit.point) or input.touch != self.pointer_touch) {
            self.pointer_at = now +| 500;
        }
        if (changed and prev.part == .shell) {
            var leave = input;
            leave.touch = self.pointer_touch;
            if (prev.region.name.len != 0) _ = try self.send(a, try interaction.mouse(a, "OnMouseLeave", leave, prev));
            if (owner_changed) _ = try self.send(a, try interaction.mouse(a, "OnMouseLeaveAll", leave, prev));
        }
        if (hit.part == .shell) {
            if (owner_changed) _ = try self.send(a, try interaction.mouse(a, "OnMouseEnterAll", input, hit));
            if (changed and hit.region.name.len != 0) _ = try self.send(a, try interaction.mouse(a, "OnMouseEnter", input, hit));
            if (!hit.region.no_move) _ = try self.send(a, try interaction.mouse(a, "OnMouseMove", input, hit));
        }
        const name = if (changed) try self.gpa.dupe(u8, hit.region.name) else prev.region.name;
        if (changed) self.gpa.free(prev.region.name);
        self.pointer = hit;
        self.pointer.region.name = name;
        self.pointer_touch = input.touch;
    }

    fn cancelInstallation(self: *Session) void {
        while (self.install_feedback.popFront()) |data| self.gpa.free(data);
        self.install_feedback_bytes = 0;
        self.install_feedback_at = null;
        self.playing_install = false;
    }

    fn resumeInstallation(self: *Session, a: Allocator, now: u64) !void {
        if (self.pending_drop != null or self.stage.player.busy or now < (self.install_feedback_at orelse 0)) return;
        self.playing_install = false;
        self.install_feedback_at = null;
        const data = self.install_feedback.popFront() orelse return;
        defer self.gpa.free(data);
        self.install_feedback_bytes -= data.len;
        try self.replaceTalk(a, try relay.decode(Playback, a, data));
        self.playing_install = true;
    }

    fn installEvent(ctx: *anyopaque, a: Allocator, event: t.Event) anyerror!t.Answer {
        const self: *Session = @ptrCast(@alignCast(ctx));
        var ev = try @import("nar/requests.zig").forRecipient(a, event, self.client.charset);
        ev.confidential = true;
        // Names in a manifest can be arbitrary script text echoed by SHIORI.
        ev.external = event.refs.len != 0;
        return self.send(a, ev);
    }

    fn installation(self: *Session, a: Allocator, msg: relay.Notice) !void {
        // A package opened through the desktop may still be installed, but
        // neither its events nor YASSP's fallback talk interrupt the Ghost.
        if (self.stage.player.dialogue_mode != .normal) return;
        if (self.close_by != null or self.done) return error.GhostStopped;
        const saved = self.cause;
        self.cause = msg.depth;
        defer self.cause = saved;
        const d: t.Dispatcher = .{ .context = self, .call = installEvent, .charset = self.client.charset };
        const prior = self.stage.generation;
        const queued = self.install_feedback.len;
        self.capturing_install = true;
        defer self.capturing_install = false;
        if (msg.item) |item| try self.install_names.remember(self.gpa, item.accept, item.name);
        if (msg.kind == .install_success) try self.install_names.complete(self.gpa, (msg.result orelse return error.InvalidInstallResult).items);
        switch (msg.kind) {
            .install_url => {
                var event = msg.event orelse return error.InvalidInstallResult;
                event.optional_reply = true;
                _ = try d.send(a, event);
            },
            .install_begin => _ = try self.send(a, try nar.events.begin(a, "")),
            .install_success => try nar.events.success(a, d, msg.result orelse return error.InvalidInstallResult),
            .install_all => try nar.events.completeAll(a, d, msg.result orelse return error.InvalidInstallResult),
            .install_reroute => try nar.events.reroute(a, d, msg.item orelse return error.InvalidInstallResult),
            .install_error => if (msg.item) |item| try nar.events.refuse(a, d, item) else try nar.events.failed(a, d, msg.reason),
            else => unreachable,
        }
        if (self.bridge.config.headless or self.stage.generation != prior or self.install_feedback.len != queued) return;
        if (msg.kind != .install_error and msg.kind != .install_success) return;
        // Use literal, application-owned text only. Package names are never
        // parsed as commands, even when the receiving Ghost has no handler.
        const key: lang.Key = if (msg.kind == .install_success) .installed else if (is(msg.target, "GhostRunning")) .ghost_running else .install_failed;
        const script = try installScript(a, lang.text(key), if (key == .install_failed) msg.target else null);
        self.cancelVoiceReply();
        try self.replaceTalk(a, .{ .script = script, .external = true });
    }

    fn deferSettings(self: *Session, update: relay.SettingsUpdate) void {
        var latest = update;
        if (self.deferred_settings) |*old| latest.retainChanges(old);
        self.deferred_settings = latest;
    }

    fn resumeSettings(self: *Session, a: Allocator) void {
        const update = self.deferred_settings orelse return;
        self.deferred_settings = null;
        self.applySettings(a, update) catch |err| std.log.warn("settings: {t}", .{err});
    }

    fn applySettings(self: *Session, a: Allocator, update: relay.SettingsUpdate) !void {
        const settings = update.settings;
        self.client.trace = self.bridge.config.trace or settings.trace_shiori;
        self.plugins.developer = settings.developer;
        self.inspector.unlocked = settings.developer and !self.bridge.config.headless;
        if (!self.inspector.unlocked or update.reset_inspector) self.inspector.reset(a, self.inspectorDispatcher());
        // Scaling and language replies can replace the farewell. Keep the
        // update until it is safe to dispatch them, even across suspension.
        if (self.switching) return self.deferSettings(update);
        if (self.close_by != null) return;
        const before = self.stage.display;
        self.discardDeferredDisplay(update.changed, true);
        self.stage.applySettings(&update);
        self.displayChanged(a, before);
        if (update.reload_language) try lang.refresh(self.io, self.lifetime, self.bridge.config.base, settings.language);
        if (!lang.needsApply(settings.language)) return;
        lang.apply(settings.language);
        self.stage.dirty = true;
        if (!self.stage.info.legacy) try self.languageChanged(a, false);
    }

    fn dumpComplete(self: *Session, a: Allocator, callback: Bytes, count: Bytes, depth: u8) !void {
        _ = try self.fire(a, .{ .id = callback, .refs = &.{if (count.len == 0) "0" else count}, .confidential = true }, .replace, depth);
    }

    fn notice(self: *Session, a: Allocator, msg: relay.Notice) !void {
        switch (msg.kind) {
            .activate => self.bridge.activate.set(self.io),
            .web_decision => if (self.close_by == null) self.web.decide(self.exe, self.stage.generation, msg.scope, msg.web_allowed orelse false),
            .vanish_accepted, .vanish_declined => try self.decideVanish(a, msg),
            .other_ghost_vanished => if (self.close_by == null) {
                try @import("vanish.zig").observe(a, self.dispatcher(), msg.vanished orelse return error.InvalidWorkerCommand, msg.target);
            },
            .asset_ready, .asset_done => {
                if (msg.scope >= assets.max_pending) return error.InvalidWorkerCommand;
                const slot = &self.asset_requests.slots[msg.scope];
                const pending = slot.* orelse return error.StaleSelection;
                if (msg.kind == .asset_ready) {
                    if (self.close_by != null or !self.plugins.developer or self.bridge.config.headless or
                        (pending.generation != null and (pending.generation != self.stage.generation or !self.stage.player.busy)))
                        return error.StaleSelection;
                    return;
                }
                slot.* = null;
                defer self.gpa.free(pending.callback);
                if (self.close_by != null) return;
                if (pending.generation == self.stage.generation) self.stage.player.due = @max(self.stage.player.due, relay.time(self.io));
                if (pending.callback.len != 0) try self.dumpComplete(a, pending.callback, msg.target, pending.depth);
            },
            .sntp_decision => if (self.close_by == null) try self.sntp.decide(a, self.clockHost(), msg.scope, msg.sntp_allowed orelse false),
            .recover_shell => {
                const stage = &self.stage;
                if (stage.shell_revision != 0 or !library.samePath(stage.info.shell.path, self.bridge.config.personal.shell) or
                    library.samePath(stage.info.shell.path, stage.g.shell)) return error.InvalidShell;
                const original = Stage.defaultShell(stage.g, stage.info.shells);
                try stage.changeShell(a, original, relay.time(self.io));
                self.translators.closeShell(self.io);
                try self.publish(a, null, 0, &.{});
                try lifecycle.changed(a, self.dispatcher(), stage.info);
            },
            .calendar_status => {
                if (msg.beginsCalendarPost()) {
                    if (self.close_by != null or self.done) return error.GhostStopped;
                    if (!self.online()) return error.ShioriUnloaded;
                } else if (self.close_by != null) return;
                _ = try self.send(a, try calendar.forRecipient(a, msg.event orelse return, self.client.charset));
            },
            .voice_enable => {
                if (self.bridge.config.headless or self.close_by != null or self.synthesis != null) return;
                const code = lang.currentCode();
                self.synthesis = voice.Synthesis.open(a, self.exe, code.slice()) catch
                    return self.bridge.signal(a, .{ .kind = .voice_unavailable });
                self.stage.player.reading.enabled = true;
                _ = try self.send(a, voice.status(.synthesis, true, false));
            },
            .voice_begin => {
                if (self.bridge.config.headless or self.close_by != null or self.recognition_scope != null) return;
                self.cancelVoiceReply();
                self.recognition_scope = msg.scope;
                _ = try self.send(a, voice.status(.recognition, true, false));
            },
            .voice_result => if (self.close_by == null) try self.voiceResult(a, msg),
            .system_status => {
                if (self.close_by != null) return;
                self.status_events.companions |= (msg.companions orelse 0) & 3;
                if (msg.event) |event| {
                    if (event.notify) {
                        _ = try self.send(a, .{ .id = "OnOSUpdateInfo", .notify = true, .external = true, .confidential = true, .refs = event.refs });
                    } else try self.status_events.replace(self.gpa, event.refs);
                }
            },
            .media => {
                if (self.close_by != null) return;
                const event = try @import("media.zig").forRecipient(a, msg.event orelse return, self.client.charset);
                const answer = try self.send(a, event);
                // This fallback belongs to the native player, not an arbitrary
                // externally raised ID or SSTP GIVE Song.
                if (answer.status == 204 and is(event.id, "OnMusicPlayEx")) {
                    _ = try self.send(a, .{ .id = "OnMusicPlay", .external = true, .confidential = true, .refs = event.refs[0..2] });
                }
            },
            .user_info => {
                if (self.close_by != null) return;
                // The notice expires at the end of this turn. Retire any old
                // authorization even when delivery to this engine fails.
                var grant = msg.user_info orelse return error.InvalidSettings;
                self.private_username = true;
                self.user_grant = .{ .owner = grant.owner };
                if (self.user_memory) |*mem| mem.deinit();
                self.user_memory = null;
                if (grant.info) |*info| {
                    self.user_memory = .init(self.gpa);
                    const owner = self.user_memory.?.allocator();
                    info.nickname = try owner.dupe(u8, info.nickname);
                    info.full_name = try owner.dupe(u8, info.full_name);
                    info.birthday = try owner.dupe(u8, info.birthday);
                    self.user_grant = grant;
                }
                try self.userInfo(a, grant);
            },
            .ghost_options, .reset_display => {
                if (self.close_by != null) return;
                if (msg.kind == .reset_display and msg.overrides == null) {
                    self.display_reset_pending = false;
                    return;
                }
                const settings = msg.settings orelse return error.InvalidSettings;
                const overrides = msg.overrides orelse return error.InvalidSettings;
                const before = self.stage.display;
                const previous = self.stage.display_epoch;
                self.stage.applyGhostOptions(&settings, overrides, msg.display_epoch orelse return error.InvalidSettings);
                if (msg.kind == .ghost_options)
                    self.discardDeferredDisplay(overrides.fields, false)
                else
                    self.acknowledgeDisplayReset(previous);
                // This synchronous request separates older menu actions from
                // newer ones. The pipe reader needs the same pins when it
                // coalesces global updates ahead of the gesture queue.
                self.bridge.mutex.lockUncancelable(self.io);
                self.bridge.display_pins = self.stage.pinned;
                self.bridge.mutex.unlock(self.io);
                self.displayChanged(a, before);
            },
            .refresh => {
                const installed = msg.result orelse return error.InvalidInstallResult;
                const notify = installed.items.len == 0 or self.stage.player.dialogue_mode == .normal;
                self.capturing_install = true;
                defer self.capturing_install = false;
                self.revokeMenuActions();
                try self.stage.refresh(msg.inventory, installed);
                // Peer descriptor changes only update the shared catalog.
                if (msg.descriptors != null) return;
                try self.replaceUpdates(msg);
                for (installed.items) |item| {
                    if (item.kind == .shell and library.samePath(item.path, self.stage.info.shell.path)) {
                        try self.stage.changeShell(a, self.stage.info.shell, relay.time(self.io));
                        self.translators.closeShell(self.io);
                        self.explorerChanged();
                        if (notify) try lifecycle.changed(a, self.dispatcher(), self.stage.info);
                    } else if (item.kind == .balloon and library.samePath(item.path, self.stage.info.balloon.path)) {
                        try self.stage.changeBalloon(self.stage.info.balloon);
                        if (notify) try lifecycle.balloonChanged(a, self.dispatcher(), self.stage.info);
                    }
                }
                if (notify and !self.stage.info.legacy) {
                    try lifecycle.catalog(a, self.dispatcher(), self.stage.info);
                    try self.mailProvider().notify(a, self.dispatcher());
                }
            },
            .address_result => {
                if (self.bridge.config.headless or self.close_by != null or self.done) return;
                // Treat a typed address like a committed browser link, including
                // the external OnURLQuery handler's right to consume the drop.
                try drops.dispatch(a, self.bridge, self.dispatcher(), .{
                    .kind = .drop,
                    .drop_kind = .text,
                    .window = .{ .scope = msg.scope },
                    .text = msg.target,
                }, self.client.charset, &self.pending_drop);
            },
            .install_url, .install_begin, .install_success, .install_reroute, .install_error, .install_all => try self.installation(a, msg),
            .update_results => try self.replaceUpdates(msg),
            .event, .talk_before, .talk_after, .surface => {
                if (msg.kind == .talk_before and self.listen_talk != .before) return;
                if (msg.kind == .talk_after and self.listen_talk != .after) return;
                if (msg.kind == .surface and !self.listen_surface) return;
                if (msg.event) |event| {
                    // A peer's local script is not local authority here. Mark
                    // it before dispatch so nested raises and ValueNotify
                    // inherit the same boundary as the visible reply.
                    var incoming = if (msg.kind == .event) try ghost_peers.forRecipient(a, event, self.client.charset) else event;
                    if (msg.kind != .event or is(std.mem.sliceTo(event.sender_type, ','), "external")) incoming.external = true;
                    _ = try self.fire(a, incoming, .replace, msg.depth);
                }
            },
            .activity => {
                try self.properties.activity.replace(self.gpa, msg.activity orelse return error.InvalidHistory);
                try self.replaceUpdates(msg);
            },
            .peers => if (try self.replacePeers(msg)) try self.notifyPeers(a),
            .peer_declined => self.awaiting_peer = false,
            .close, .quit, .baseware_updating, .switch_ghost, .reload => try self.close(a, msg),
            .manager_proxy => self.stage.manager_proxy = msg.manager_proxy,
            .cache_restore => {
                if (!self.cached) return error.GhostNotCached;
                const names_changed = try self.replacePeers(msg);
                try self.replaceUpdates(msg);
                self.stage.manager_proxy = msg.manager_proxy;
                self.cached = false;
                self.stage.player.reading.enabled = self.synthesis != null;
                self.stage.temporary = msg.temporary;
                self.temporary_pending = false;
                self.temporary_since = null;
                self.close_by = null;
                self.stage.dirty = true;
                self.clock_second = Io.Clock.real.now(self.io).toSeconds();
                self.idle_from = relay.time(self.io);
                if (msg.activity) |snapshot| {
                    const info = self.stage.info;
                    try self.properties.activity.replace(self.gpa, snapshot);
                    try self.properties.activity.boot(self.gpa, .{ .name = info.name, .sakura = info.sakura, .kero = info.kero, .path = self.stage.g.root }, .{ .name = "", .path = "" }, true, self.idle_from);
                }
                self.resumeSettings(a);
                _ = try self.send(a, .{ .id = "OnCacheRestore" });
                if (msg.origin) |origin| {
                    self.stage.info.first = false;
                    self.stage.info.vanished = null;
                    self.stage.info.halted = null;
                    // Only the immediate switch notification reads the source
                    // strings. Deferred call completion uses the callee only.
                    self.stage.info.origin = origin;
                    defer self.stage.info.origin = null;
                    try self.boot(a);
                }
                // Keep the normal post-start notification order. The following
                // supervisor roster broadcast will see an unchanged snapshot.
                if (names_changed) self.notifyPeers(a) catch |err| std.log.warn("otherghostname: {t}", .{err});
            },
            else => {},
        }
    }

    fn close(self: *Session, a: Allocator, msg: relay.Notice) !void {
        if (self.done or (self.close_by != null and !(self.switching and (msg.kind == .quit or msg.kind == .baseware_updating)))) return;
        self.switching = false;
        self.parking = false;
        self.awaiting_peer = false;
        self.revokeMenuActions();
        self.abortVanish(a);
        self.close_by = relay.time(self.io) +| 10000;
        self.cancelInstallation();
        errdefer self.close_by = null;
        self.bridge.sound.beginShutdown(self.io, self.gpa);
        self.archives.cancel();
        self.web.deinit();
        self.inspector.reset(a, self.inspectorDispatcher());
        self.reload = msg.kind == .reload;
        self.stage.prompt.deinit(self.gpa);
        self.stage.moves.discard(self.gpa);
        self.recognition_scope = null;
        self.cancelVoiceReply();
        self.stage.player.reading.enabled = false;
        self.stage.dirty = true;
        self.stage.waiting = null;
        try self.finishTalk(a, true);
        self.stage.player.stop();
        if (self.reload) {
            self.done = true;
            return;
        }
        self.switching = msg.kind == .switch_ghost;
        self.parking = self.switching and msg.cache_enabled == true and self.online();
        // A parked resident cannot consume a supervisor completion. Retire
        // it normally rather than reviving a stale confirmation or callback.
        if (self.parking) for (self.asset_requests.slots) |slot| {
            if (slot != null) {
                self.parking = false;
                break;
            }
        };
        errdefer {
            self.switching = false;
            self.parking = false;
        }
        if (self.switching and msg.trigger == .script) {
            self.switch_script = try self.gpa.dupe(u8, msg.script);
            self.done = true;
            return;
        }
        if (msg.kind == .baseware_updating)
            try upgrade.closing(a, self.dispatcher(), msg.scope, msg.menu_scope)
        else if (!self.switching or (try ghost_peers.requested(a, self.dispatcher(), msg)).status == 204)
            try lifecycle.close(a, self.dispatcher(), msg.kind == .quit, msg.scope, msg.menu_scope, if (is(msg.reason, "system")) "system" else "user");
        self.done = !self.stage.player.busy;
        if (self.switching) {
            // A silent switch has no transition script. Neither an old
            // balloon nor the E12 closing snapshot belongs to E5/E11.
            if (self.done) self.switch_script = "" else self.close_by = std.math.maxInt(u64);
        }
    }

    fn park(self: *Session, a: Allocator) !void {
        self.parking = false;
        self.done = true;
        const script = try a.dupe(u8, self.switch_script orelse self.publicScript());
        if (self.switch_script) |owned| self.gpa.free(owned);
        self.switch_script = null;
        self.switching = false;
        _ = try self.send(a, .{ .id = "OnCacheSuspend" });
        // Both the farewell and OnCacheSuspend's ValueNotify can start audio.
        self.bridge.sound.beginShutdown(self.io, self.gpa);
        try self.finishTalk(a, true);
        self.stage.clear();
        self.stage.prompt.deinit(self.gpa);
        self.stage.moves.discard(self.gpa);
        self.timers.deinit(self.gpa);
        self.timeout_at = null;
        self.restore_at = null;
        self.hover = null;
        self.retireDisplayEdits();
        try self.stage.hideCached();
        try self.bridge.signal(a, .{ .kind = .cache_suspended, .script = script, .shell = self.stage.info.shell.name });
        self.cached = true;
        self.done = false;
    }

    /// Read only the current interpreter state, including sparse scopes. The
    /// encoded bytes, unlike the borrowed labels, belong to the request arena.
    fn explorerState(self: *const Session, a: Allocator) !Bytes {
        const scopes = &self.stage.outfit.wardrobe.scopes;
        var count: usize = 0;
        for (scopes.values()) |*s| count += s.named;
        const rows = try a.alloc(explorer.Dress, count);
        var i: usize = 0;
        for (scopes.keys(), scopes.values()) |scope, *s| {
            for (s.parts.keys(), s.parts.values()) |id, *part| {
                if (part.name.len == 0) continue;
                rows[i] = .{ .scope = scope, .id = id, .name = part.name, .enabled = part.enabled, .thumbnail = part.thumbnail };
                i += 1;
            }
        }
        const info = &self.stage.info;
        return relay.encode(a, explorer.State{ .shell = info.shell.path, .balloon = info.balloon.path, .revision = self.stage.shell_revision, .dress = rows });
    }

    fn cancelBiff(self: *Session) void {
        if (self.pending_biff) |*pending| pending.memory.deinit();
        self.pending_biff = null;
    }

    fn resumeBiff(self: *Session, a: Allocator, now: u64) !void {
        var pending = self.pending_biff orelse return;
        if (now < (pending.due orelse return)) return;
        // Replacement playback cancels queued work. Hold this batch outside
        // the session until the dispatcher has finished borrowing its data.
        self.pending_biff = null;
        errdefer pending.memory.deinit();
        const cause = self.cause;
        self.cause = pending.depth;
        defer self.cause = cause;
        // Interactive responses resume at the choice deadline. Dispatch its
        // timeout first, while the original program is still available.
        if (self.stage.player.choices()) {
            try self.expireBalloon(a);
            if (self.stage.player.busy) {
                pending.due = null;
                self.pending_biff = pending;
                return;
            }
        }
        if (try self.mailProvider().resumeCheck(a, self.dispatcher(), pending.checks)) |remaining| {
            self.pending_biff = .{ .memory = pending.memory, .checks = remaining, .depth = pending.depth };
        } else pending.memory.deinit();
    }

    fn cancelHeadlines(self: *Session) void {
        if (self.headlines) |*pending| pending.memory.deinit();
        self.headlines = null;
    }

    /// Dispatch through the first speaking response. A second GET can start
    /// a replacement program, so don't issue it while this page is playing.
    fn headlinePages(self: *Session, a: Allocator, pages: []const t.Event, depth: u8) ![]const t.Event {
        const generation = self.stage.generation;
        for (pages, 0..) |event, i| {
            const ev: t.Event = .{ .id = event.id, .refs = event.refs, .notify = event.notify, .sender_type = "external,headline", .external = true };
            const rss = i == 0 and std.mem.startsWith(u8, ev.id, "OnRSS");
            const answer = self.fire(a, ev, .replace, depth) catch |err| switch (err) {
                // An older SHIORI may not represent a title. The native
                // fallback can still display the original escaped Unicode.
                error.UnrepresentableCharacter => if (rss) break else continue,
                else => return err,
            };
            // RSS is an alternative to the entire legacy page sequence.
            if (rss and answer.status != 204) break;
            if (self.stage.generation != generation) return pages[i + 1 ..];
        }
        return &.{};
    }

    fn headline(self: *Session, a: Allocator, command: explorer.Command) !void {
        self.cancelHeadlines();
        const generation = self.stage.generation;
        const remaining = try self.headlinePages(a, command.events, command.headline_depth);
        if (remaining.len != 0) {
            // Only the unplayed tail needs to outlive the IPC request. A
            // spoken page already rules out the native fallback for this run.
            var memory = Arena.init(self.gpa);
            errdefer memory.deinit();
            const owner = memory.allocator();
            const pages = try owner.alloc(t.Event, remaining.len);
            for (pages, remaining) |*out, ev| {
                out.* = try detached(owner, .{ .id = ev.id, .refs = ev.refs, .notify = ev.notify });
            }
            self.headlines = .{ .memory = memory, .pages = pages, .depth = command.headline_depth };
        } else if (command.fallback.len != 0 and self.stage.generation == generation) {
            try self.play(a, .{ .id = "", .external = true, .notranslate = true, .sender_type = "external,headline" }, command.fallback, .replace, command.headline_depth);
        }
    }

    fn resumeHeadlines(self: *Session, a: Allocator, now: u64) !void {
        var pending = self.headlines orelse return;
        if (now < (pending.due orelse return)) return;
        // play() cancels interrupted talks. Hold ownership locally until all
        // references have been consumed, then retain only the remaining tail.
        self.headlines = null;
        errdefer pending.memory.deinit();
        const remaining = try self.headlinePages(a, pending.pages, pending.depth);
        if (remaining.len == 0) {
            pending.memory.deinit();
        } else {
            self.headlines = .{ .memory = pending.memory, .pages = remaining, .depth = pending.depth };
        }
    }

    fn explorerCommand(self: *Session, a: Allocator, cmd: explorer.Command) !Bytes {
        if (cmd.kind == .reserve) {
            if (cmd.paths.len != 0 and (self.close_by != null or self.done)) return error.GhostStopped;
            try self.reservePackages(cmd.paths);
            return "";
        }
        if (cmd.kind == .unload_plugin) {
            self.plugins.unload(self.io, self.gpa, cmd.path);
            return "";
        }
        if (self.close_by != null or self.done) return error.GhostStopped;
        const stage = &self.stage;
        if (cmd.kind == .query_dialogue_mode) return stage.player.dialogue_mode.status();
        if (self.bridge.config.headless) return error.Headless;
        if (cmd.kind != .query and stage.player.dialogue_mode != .normal) return error.DialogueRestricted;
        switch (cmd.kind) {
            .query => return self.explorerState(a),
            .update_query => {
                if (cmd.events.len != 1) return error.InvalidWorkerCommand;
                const event = cmd.events[0];
                if (is(event.id, "OnUpdateProcessExec")) {
                    const answer = try self.send(a, .{ .id = event.id, .refs = event.refs, .update_talk = true });
                    return if (speaks(answer)) "handled" else "";
                }
                if (!is(event.id, "homeurl") and !is(event.id, "useorigin1") and !is(event.id, "other_homeurl_override")) return error.InvalidWorkerCommand;
                // A URL or numbering preference is data, not a new talk or a
                // grant to execute a nested ValueNotify during authorization.
                const answer = self.client.request(a, .{ .id = event.id, .refs = event.refs, .status = try self.status(a), .confidential = true, .external = event.refs.len != 0 }) catch |err| {
                    // A legacy Ghost may not encode another package's author.
                    // Only the optional override may fall back to descript.txt.
                    if (err == error.UnrepresentableCharacter and is(event.id, "other_homeurl_override")) return "";
                    return err;
                };
                return answer.value orelse "";
            },
            .shell, .balloon => {
                if (!std.fs.path.isAbsolute(cmd.path)) return error.StaleSelection;
                if (self.reserved(cmd.path)) return error.PackageInUse;
                // A package can be moved between displaying a row and acting
                // on it. Never allow the name/folder fallback used by scripts.
                try stage.refresh(null, .{ .items = &.{} });
                const packs = if (cmd.kind == .shell) stage.info.shells else stage.info.balloons;
                const pack = library.match(packs, cmd.path) orelse return error.StaleSelection;
                if (!is(pack.path, cmd.path)) return error.StaleSelection;
                try self.userControl(a, .{ .kind = if (cmd.kind == .shell) .shell else .balloon, .value = pack.path });
            },
            .dress => try self.userControl(a, t.Control.dress(cmd.shell, cmd.revision, cmd.scope, cmd.id, cmd.enabled)),
            .plugin => if (try self.plugins.menu(self.io, self.gpa, a, self.exe, self.bridge.config.base, stage.info, cmd.path, cmd.plugin_image orelse return error.InvalidWorkerCommand)) |script| {
                try self.pluginScript(a, script, 1);
            },
            .reserve, .unload_plugin, .query_dialogue_mode => unreachable,
            .headline => {
                if (cmd.headline_source) |pack| try self.used(a, .headline, .{ .pack = pack });
                try self.headline(a, cmd);
            },
        }
        return "";
    }

    fn otherCall(self: *Session, a: Allocator, msg: relay.Notice) !Bytes {
        if (self.close_by != null or self.done) return "notfound";
        if (self.stage.player.critical) return "timecritical";
        if (self.stage.player.dialogue_mode == .passive) return "passivemode";
        if (self.stage.player.dialogue_mode == .induction) return "inductionmode";
        if (self.minimized) return "minimized";
        // SenderType external,raise identifies a peer; SecurityLevel follows
        // the initiating program separately, including delayed invocations.
        const event = msg.event orelse return error.InvalidWorkerCommand;
        const answer = try self.fire(a, event, .replace, msg.depth);
        if (speaks(answer) or (answer.status >= 200 and answer.status < 300 and answer.status != 204)) return "200";
        return a.print("{d}", .{answer.status});
    }

    fn graphValue(self: *Session, a: Allocator, query: relay.GraphQuery) !Bytes {
        if (self.cached or self.close_by != null or self.bridge.stop.isSet() or self.bridge.config.headless) return error.GhostStopped;
        const stats = @import("statistics.zig");
        var buf: [3]u8 = undefined;
        const event: t.Event = if (query.index) |i| blk: {
            if (i > stats.max_graphs) return error.InvalidWorkerCommand;
            break :blk .{ .id = "getaistateex", .refs = &.{try std.fmt.bufPrint(&buf, "{d}", .{i})}, .confidential = true };
        } else .{ .id = "getaistate", .confidential = true };
        const response = try self.fire(a, event, .replace, query.depth);
        if (response.status < 200 or response.status >= 300) return error.InvalidShioriResponse;
        const value = response.value orelse return "";
        if (value.len > stats.max_bytes) return error.InvalidAiGraph;
        return value;
    }

    fn answerGraph(self: *Session, a: Allocator, query: relay.GraphQuery) !void {
        const value = self.graphValue(a, query) catch return self.bridge.graphReply(query.ticket, null);
        try self.bridge.graphReply(query.ticket, value);
    }

    fn messageText(self: *Session, a: Allocator, queued: messenger.Queued, now: u64) !Bytes {
        if (self.close_by != null or self.done or self.bridge.stop.isSet()) return error.GhostStopped;
        if (now >= queued.expires) return error.Timeout;
        // Private input bypasses both gesture and talk playback, including
        // when the Ghost answers silently. Invalidate any pending idle check.
        self.temporary_since = null;
        const script = try messenger.request(a, &self.client, queued.request.body, try self.status(a));
        const expanded = if (std.mem.findScalar(u8, script, '%') != null)
            try translate.expand(a, script, try self.variables(a, true, null))
        else
            script;
        return messenger.text(a, expanded);
    }

    fn deliverMessage(self: *Session, a: Allocator, queued: messenger.Queued, now: u64) !void {
        const text = self.messageText(a, queued, now) catch null;
        // The response is owned by this pass's arena, not the draft. Release
        // the credit before the supervisor can see the completion.
        self.bridge.releaseMessenger(queued);
        try self.bridge.signal(a, .{ .kind = .messenger_reply, .chat_reply = .{ .serial = queued.request.serial, .text = text } });
    }

    fn deferredNotice(self: *Session, a: Allocator, raw: Bytes) !void {
        defer self.bridge.releaseDeferred(raw);
        if (self.done or self.bridge.stop.isSet()) return;
        const msg = try relay.decode(relay.Notice, a, raw);
        if (self.close_by != null and !(self.switching and msg.kind == .quit)) return;
        _ = self.handle(a, .{ .signal = &msg }) catch |err| {
            if (msg.kind == .switch_ghost) try self.bridge.signal(a, .{ .kind = .switch_cancelled });
            return err;
        };
    }

    fn handle(self: *Session, a: Allocator, command: relay.Command) !Bytes {
        if (self.cached and (command != .signal or command.signal.kind != .cache_restore)) return error.GhostStopped;
        const frame = switch (command) {
            .signal => |msg| {
                if (msg.kind == .inspect_engine) {
                    if (self.close_by != null or self.done) return error.GhostStopped;
                    if (!self.online()) return error.ShioriUnloaded;
                    const cmd = msg.inspector orelse return error.InvalidWorkerCommand;
                    return self.inspector.execute(a, self.inspectorAllocator(), self.inspectorDispatcher(), cmd, self.stage.info.shell, &self.stage.outfit.definitions, self.stage.player.surface(cmd.scope));
                }
                if (msg.kind == .desktop_current) {
                    return if (self.desktopCurrent() and msg.desktop_generation == self.stage.generation) "current" else "";
                }
                if (msg.kind == .explorer) return self.explorerCommand(a, msg.explorer orelse return error.InvalidWorkerCommand);
                if (msg.kind == .temporary_idle) return if (try self.finishTemporary(a, msg, relay.time(self.io))) "closing" else "";
                if (msg.kind == .call_ghost) {
                    if (self.close_by != null or self.done) return error.GhostStopped;
                    if (msg.waitsForPeer()) self.awaiting_peer = false;
                    const answer = try ghost_peers.requested(a, self.dispatcher(), msg.*);
                    // The request arena must own the response before the
                    // interpreter resumes and replaces its current program.
                    return if (speaks(answer)) try a.dupe(u8, self.publicScript()) else "";
                }
                if (msg.kind == .other_call) return self.otherCall(a, msg.*);
                if (msg.kind == .vanish_shell) return a.dupe(u8, self.stage.info.shell.name);
                if (msg.kind == .confirm_recycle_bin) {
                    const request = self.bin_pending orelse return "";
                    if (msg.bin_generation != request.generation) return "";
                    self.bin_pending = null;
                    if (self.done or self.close_by != null or self.bridge.stop.isSet() or self.stage.generation != request.generation or
                        self.stage.player.external or relay.time(self.io) -| request.at >= 60_000) return "";
                    return "current";
                }
                try self.notice(a, msg.*);
                return "";
            },
            .frame => |frame| frame,
        };
        if (self.close_by != null) return error.GhostStopped;
        switch (frame.kind) {
            .request, .request_untranslated => {
                if (!self.online()) return error.ShioriUnloaded;
                var ev = try self.client.incoming(a, frame.payload);
                self.stage.clearBalloonCaption(.sender);
                ev.notranslate = frame.kind == .request_untranslated and !self.stage.g.always_translate;
                return (try self.send(a, ev)).raw;
            },
            .script, .script_untranslated => {
                self.stage.clearBalloonCaption(.sender);
                try self.play(a, .{ .id = "", .external = true, .sender_type = "external,sstp", .notranslate = frame.kind == .script_untranslated and !self.stage.g.always_translate }, frame.payload, .replace, 0);
            },
            .value_notify => try self.restricted(a, frame.payload, true, 0, false),
            else => return error.InvalidWorkerCommand,
        }
        return "";
    }

    // Count one uninterrupted minute of visible, unattended desktop time.
    // SHIORI's global idle reference also counts time spent away or minimized.
    fn temporaryIdle(self: *Session) bool {
        if (!self.stage.temporary or self.done or self.close_by != null or self.bridge.config.headless or
            self.minimize_reason != .system or self.offscreen or !self.shell_visible or
            !self.canTalk() or self.stage.player.hasBalloon() or self.stage.shell_modes.active.count() != 0 or
            self.awaiting_peer or self.boot_pending or self.calendar_speaking or self.stage.waiting != null) return false;
        for (self.web.jobs) |job| if (job != null) return false;
        for (self.asset_requests.slots) |slot| if (slot != null) return false;
        return !self.bridge.interacting();
    }

    fn checkTemporary(self: *Session, a: Allocator, now: u64) !void {
        if (!self.temporaryIdle()) {
            self.temporary_since = null;
            return;
        }
        const since = self.temporary_since orelse {
            self.temporary_since = now;
            return;
        };
        if (now -| since < std.time.ms_per_min or !self.bridge.temporaryReady(self.temporary_pending)) return;
        self.temporary_pending = false;
        try self.bridge.signal(a, .{ .kind = .temporary_idle });
        self.temporary_pending = true;
    }

    fn finishTemporary(self: *Session, a: Allocator, reply: *const relay.Notice, now: u64) !bool {
        if (!self.temporary_pending) return false;
        self.temporary_pending = false;
        const since = self.temporary_since orelse return false;
        self.temporary_since = null;
        if (reply.idle_allowed != true or !self.temporaryIdle()) return false;
        // The supervisor knows how long its native prompt has been closed.
        // Compare durations, never absolute timestamps from another process.
        const elapsed = @min(now -| since, reply.idle_limit_ms orelse std.math.maxInt(u64));
        if (elapsed < std.time.ms_per_min) {
            self.temporary_since = now - elapsed;
            return false;
        }
        try self.close(a, .{ .kind = if (reply.idle_last == true) .quit else .close });
        return true;
    }

    fn canTalk(self: *Session) bool {
        const player = &self.stage.player;
        return self.vanish.phase == .idle and !player.busy and self.sntp.active == null and self.headlines == null and self.pending_biff == null and self.pending_drop == null and self.install_feedback.len == 0 and !player.choices() and player.dialogue_mode == .normal and !self.minimized and !self.stage.prompt.active();
    }

    fn unanswered(answer: t.Answer) bool {
        return (answer.status == 204 or answer.status == 200) and !speaks(answer) and
            answer.notifies.len == 0 and !answer.external;
    }

    fn requestTalk(self: *Session, a: Allocator, depth: u8, sender_type: Bytes) !void {
        const answer = try self.fire(a, .{ .id = "OnAITalk", .sender_type = sender_type }, .replace, depth);
        // Old handlers (including the SHIORI/1.x bridge) understand OnTalk.
        // Fall back once by event name, never by changing the wire protocol.
        if (self.stage.talk_options.compatible_mode and unanswered(answer))
            _ = try self.fire(a, .{ .id = "OnTalk", .sender_type = sender_type }, .replace, depth);
    }

    fn timeEvent(self: *Session, a: Allocator, now: u64, id: Bytes) !void {
        const free = self.canTalk();
        if (is(id, "OnHourTimeSignal")) {
            if (!free) return;
            self.hour_pending = false;
        }
        const uptime = @import("platform/system.zig").uptimeMs(self.io) / 1000;
        const ev = try lifecycle.clock(a, id, .{
            .can_talk = free,
            .idle_seconds = if (@import("builtin").os.tag == .windows)
                @import("platform/win32.zig").idleSeconds() orelse (now -| self.idle_from) / 1000
            else
                (now -| self.idle_from) / 1000,
            .uptime_hours = @intCast(@divFloor(uptime, 3600)),
            .offscreen = self.offscreen,
            .overlapping = self.geometry.local.overlap.len != 0,
        });
        const answer = try self.send(a, ev);
        // Keep delivering ordinary clock events. Only an unused minute slot
        // invites a host-timed talk; missed slots never queue behind speech.
        if (!self.stage.talk_options.talk_ghost and free and !self.hour_pending and
            is(id, "OnMinuteChange") and unanswered(answer))
            try self.requestTalk(a, self.cause, "internal");
    }

    fn balloonDeadline(self: *const Session) ?u64 {
        return if (self.pending_drop == null and self.sntp.active == null) self.timeout_at else null;
    }

    fn expiredBeforeInput(self: *Session, a: Allocator, now: u64) !bool {
        if (now < (self.balloonDeadline() orelse return false)) return false;
        // Match scheduled(): a speaking headline replaces the page and its
        // timeout. A silent tail still leaves the old deadline to consume.
        try self.resumeHeadlines(a, now);
        if (self.timeout_at) |due| if (now >= due) try self.expireBalloon(a);
        return true;
    }

    fn expireBalloon(self: *Session, a: Allocator) !void {
        const player = &self.stage.player;
        const choices = player.choices();
        const original = try a.dupe(u8, player.source);
        const external = player.external;
        const private = player.biff;
        const confidential = player.confidential;
        const suppress_log = player.suppress_log;
        const due = self.timeout_at.?;
        const desktop_allowed = player.desktop_allowed;
        try self.dismissBalloon(a);
        self.restore_at = if (player.dialogue_mode == .normal) due +| 15000 else null;
        try self.linkedEvent(a, biff.protect(.{
            .id = if (choices) "OnChoiceTimeout" else "OnBalloonTimeout",
            .refs = if (choices) &.{original} else &.{ original, "0" },
            .external = external,
            .confidential = confidential,
            .suppress_log = suppress_log,
        }, private), desktop_allowed, .replace);
    }

    fn invalidateStaleHover(self: *Session) void {
        const h = self.hover orelse return;
        if (h.generation != self.stage.generation or self.currentLink(h.scope, h.label, h.revision, h.choice_revision) == null) self.hover = null;
    }

    fn fireHover(self: *Session, a: Allocator, now: u64) !void {
        if (self.pointer_at) |at| if (now >= at) {
            // Let already queued motion rearm or cancel this deadline first.
            if (self.bridge.pointerQueued()) return;
            self.pointer_at = null;
            if (!self.stage.player.critical) {
                const input: t.Input = .{ .kind = .move, .touch = self.pointer_touch };
                _ = try self.send(a, try interaction.mouse(a, "OnMouseHover", input, self.pointer));
            }
        };
        const hover = self.hover orelse return;
        if (now < (hover.at orelse return) or self.bridge.pointerQueued()) return;
        self.hover.?.at = null;
        if (self.stage.player.critical or hover.generation != self.stage.generation) return;
        const link = self.currentLink(hover.scope, hover.label, hover.revision, hover.choice_revision) orelse return;
        self.voice_origin = link.voice_generation;
        defer self.voice_origin = null;
        var event = try interaction.hover(a, try self.callbackLink(link), link.anchor, true);
        event.confidential = link.confidential;
        try self.linkedEvent(a, try detached(a, biff.protect(event, link.biff)), link.desktop_allowed, linkMode(link));
    }

    fn resumeCalendar(self: *Session, a: Allocator, now: u64) !void {
        if (self.calendar_resume) |due| {
            if (now < due) return;
            self.calendar_resume = null;
        }
        if (self.stage.player.dialogue_mode != .normal or self.bridge.calendar.pending.load(.acquire) == null) return;
        const player = &self.stage.player;
        if (player.busy or player.choices() or self.sntp.active != null or self.headlines != null or self.pending_biff != null or self.pending_drop != null or self.install_feedback.len != 0 or self.stage.prompt.active()) return;
        const item = self.bridge.calendar.take() orelse return;
        defer item.destroy();
        if (item.expires) |expires| if (Io.Clock.real.now(self.io).toSeconds() >= expires) return;
        const generation = self.stage.generation;
        _ = try self.send(a, try calendar.forRecipient(a, item.event, self.client.charset));
        self.calendar_speaking = self.stage.generation != generation;
    }

    fn webPlaying(self: *const Session) bool {
        return self.stage.player.web_parent != null or (self.stage.player.busy and self.web_root == self.stage.generation);
    }

    fn webBlocked(self: *const Session) bool {
        return self.stage.player.web_parent == null and self.web.waiting(self.stage.generation);
    }

    fn restoreDeadline(self: *const Session) ?u64 {
        // Do not wake or replace a script still rendering (including waits).
        return if (self.stage.player.busy or self.sntp.active != null) null else self.restore_at;
    }

    fn scheduled(self: *Session, a: Allocator, now: u64) !void {
        if (self.vanish.turn_due) |due| if (now >= due) self.turnPage(now);
        try self.sntp.poll(a, self.clockHost(), now);
        if (try self.web.poll(a, now, self.stage.generation, self.webPlaying())) |delivery| {
            defer delivery.finish();
            if (delivery.sync) self.stage.player.due = @max(now, self.stage.player.due);
            _ = try self.fire(a, delivery.event, .web_reply, delivery.depth);
        }
        if (self.synthesis) |*provider| {
            if (!provider.healthy()) {
                try self.stopSynthesis(a);
                try self.bridge.signal(a, .{ .kind = .voice_unavailable });
            }
        }
        try self.resumeHeadlines(a, now);
        try drops.resumeDue(a, self.bridge, self.dispatcher(), &self.pending_drop, now);
        try self.resumeInstallation(a, now);
        try self.resumeVoice(a, now);
        try self.resumeBiff(a, now);
        try self.resumeCalendar(a, now);
        if (self.stage.prompt.deadline()) |due| if (now >= due) try self.edit(a, .{ .kind = .tick });
        if (self.balloonDeadline()) |due| if (now >= due) try self.expireBalloon(a);
        if (self.restoreDeadline()) |due| if (now >= due) {
            self.restore_at = null;
            if (self.stage.player.hasBalloon() and !self.stage.player.keep_balloon) {
                self.stage.clear();
                self.hover = null;
            }
            const ids = self.stage.player.surfaces();
            _ = try self.send(a, .{ .id = "OnSurfaceRestore", .refs = &.{ try std.fmt.allocPrint(a, "{d}", .{ids[0]}), try std.fmt.allocPrint(a, "{d}", .{ids[1]}) } });
        };
        try self.fireHover(a, now);
        const second = Io.Clock.real.now(self.io).toSeconds();
        if (second != self.clock_second) {
            const previous = self.clock_second;
            self.clock_second = second;
            const elapsed_minutes = @divFloor(second, 60) - @divFloor(previous, 60);
            // Local hours need not line up with UTC hours.
            if (elapsed_minutes > 0 and elapsed_minutes > try @import("runtime_properties.zig").localMinute(second * 1000)) self.hour_pending = true;
            if (self.close_by == null) {
                if (self.status_events.take(self.canTalk())) |event| {
                    defer if (self.status_events.companions == 0 and self.status_events.refs == null) self.status_events.deinit();
                    _ = try self.send(a, event);
                }
            }
            if (self.properties.system) |*monitor| {
                monitor.poll(self.io);
                if (!self.stage.info.legacy and self.canTalk()) {
                    if (try monitor.next(a)) |event| _ = try self.send(a, event);
                }
            }
            if (!self.bridge.config.headless) try self.connectivity.poll(self.io, a, self.dispatcher(), false);
            try self.timeEvent(a, now, "OnSecondChange");
            if (elapsed_minutes != 0) try self.timeEvent(a, now, "OnMinuteChange");
        }
        if (self.hour_pending) try self.timeEvent(a, now, "OnHourTimeSignal");
        try self.power.poll(self.io, a, self.dispatcher(), self.client.charset, false);
        // Bound any one pass even if several hundred timers expire together.
        for (0..16) |_| {
            const d = try self.timers.pop(self.gpa, a, now) orelse break;
            try self.directive(a, d, 0);
        }
    }

    fn completeArchive(self: *Session, a: Allocator, now: u64) !void {
        const stage = &self.stage;
        const completion = try self.archives.take(a, stage.generation) orelse return;
        if (completion.event) |event| {
            _ = try self.fire(a, event, .replace, completion.depth);
        } else stage.player.due = @max(stage.player.due, now);
    }

    fn desktopCurrent(self: *Session) bool {
        return self.stage.player.desktop_allowed and self.depth == 0 and !self.stage.player.confidential and
            !self.stage.player.external and !self.done and self.close_by == null and !self.bridge.stop.isSet();
    }

    fn advance(self: *Session, now: u64) !void {
        const stage = &self.stage;
        if (try stage.outfit.motion.tick(self.gpa, now) and stage.player.shell_lock == .unlocked) stage.dirty = true;
        if (self.scaling_due) |due| if (now >= due) self.tickScaling(now);
        var scratch = Arena.init(self.gpa);
        defer scratch.deinit();
        for (0..@import("sound/engine.zig").max_events) |_| {
            const completion = try self.bridge.sound.take(self.io, self.gpa, scratch.allocator()) orelse break;
            _ = try self.fire(scratch.allocator(), completion.event, .replace, completion.depth);
        }
        // A detached callback may belong to a long-finished talk. Don't
        // route its errors through playback cancellation. The loop still
        // checks the transport's disconnection immediately after advance.
        self.completeArchive(scratch.allocator(), now) catch |err| {
            std.log.warn("archive callback: {t}", .{err});
            return;
        };
        for (0..64) |_| {
            if (!stage.player.busy or self.done or self.awaiting_peer or self.webBlocked() or self.archives.blocked(stage.generation) or self.asset_requests.waiting(stage.generation) or !stage.ready(now)) break;
            _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
            const a = scratch.allocator();
            const callback = stage.player.web_parent != null;
            const effect = stage.player.stepWithSurfaces(now, stage.poseFilter()) catch |err| {
                stage.dirty = true;
                self.hover = null;
                return err;
            };
            self.invalidateStaleHover();
            // step can pop multiple embeds and immediately return an effect
            // from their caller. Attribute it to the actual executing frame.
            if (stage.player.busy) self.depth = stage.player.programs[stage.player.depth - 1].event_depth;
            const resumed = callback and stage.player.web_parent == null and stage.player.busy;
            if (resumed) stage.player.confidential = self.web_caller_confidential;
            const prior_private = self.confidential_context;
            self.confidential_context = stage.player.confidential;
            defer self.confidential_context = prior_private;
            const old_suppression = self.suppress_log;
            self.suppress_log = old_suppression or stage.player.suppress_log or stage.player.confidential;
            defer self.suppress_log = old_suppression;
            // Synchronous raises and embeds are still part of the root
            // update. An unrelated event interrupting it starts afresh.
            const prior_update = self.update_context;
            self.update_context = stage.player.speech.updating;
            defer self.update_context = prior_update;
            stage.updateSpeech(now, if (effect) |e| e == .finished else false);
            if (resumed) continue;
            if (effect) |e| switch (e) {
                .finished => {
                    self.sntp.finishComparison();
                    try self.finishTalk(a, false);
                    try self.finishShell(a);
                    if (stage.player.busy) continue;
                    if (self.vanish.playing()) {
                        self.done = try self.vanish.complete(self.bridge, a);
                        break;
                    }
                    const choices = stage.player.choices();
                    const duration = if (choices) stage.player.choice_timeout else stage.player.balloon_timeout;
                    const visible = stage.player.hasBalloon();
                    self.timeout_at = if (visible) stage.player.dialogue_mode.deadline(now, duration) else null;
                    if (visible) self.restore_at = if (choices or stage.player.dialogue_mode != .normal) null else (now +| (duration orelse 0)) +| 15000;
                    // Leave instant text visible, but resume by the expiry
                    // deadline: scheduled() gives the next page first refusal.
                    if (self.headlines) |*pending| pending.due = now +| @min(duration orelse 1000, 1000);
                    if (self.calendar_speaking) {
                        self.calendar_speaking = false;
                        self.calendar_resume = now +| @min(duration orelse 1000, 1000);
                    }
                    if (self.pending_biff) |*pending| {
                        // Do not auto-dismiss an interactive reply before the
                        // choice deadline (including an indefinite wait).
                        pending.due = if (stage.player.choices()) self.timeout_at else now +| @min(duration orelse 1000, 1000);
                    }
                    if (self.pending_drop) |*pending| pending.due = now +| @min(duration orelse 1000, 1000);
                    if (self.playing_install or self.install_feedback.len != 0) self.install_feedback_at = now +| @min(duration orelse 1000, 1000);
                    if (self.voice_reply) |*reply| reply.due = now +| @min(duration orelse 1000, 1000);
                    if (self.close_by != null) self.done = true;
                },
                .close => {
                    try self.finishTalk(a, false);
                    self.done = if (self.vanish.playing()) try self.vanish.complete(self.bridge, a) else true;
                },
                .sound => |token| {
                    if (try self.sound(a, token, self.depth, stage.player.confidential)) |serial| stage.waiting = .{ .sound = serial };
                },
                .directive => |d| if (!stage.player.biff and stage.player.clock_access != .compare and stage.player.clock_access != .restricted) {
                    self.voice_origin = stage.player.voice_generation;
                    defer self.voice_origin = null;
                    try self.issue(a, d, stage.player.confidential, self.depth);
                },
                .sync_wait => |request| {
                    try stage.player.sync_wait.start(request, self.io, &self.bridge.wake);
                },
                .desktop_action => |request| {
                    if (self.desktop_remaining == 0 or !self.desktopCurrent()) continue;
                    self.desktop_remaining -= 1;
                    try self.bridge.signal(a, .{ .kind = .desktop_action, .desktop = request, .desktop_generation = stage.generation });
                },
                .script_archive => |request| {
                    if (stage.player.external or self.close_by != null) continue;
                    if (request.event.len != 0 and self.depth >= max_depth) return error.EventChainLimit;
                    self.archives.submit(self.io, self.gpa, &self.bridge.wake, stage.g.root, stage.g.master, request, stage.generation, self.depth + 1) catch |err| {
                        if (request.event.len != 0) {
                            _ = self.fire(a, try request.callback(a, err), .replace, self.depth + 1) catch |failure| {
                                std.log.warn("archive callback: {t}", .{failure});
                                return;
                            };
                        }
                    };
                },
                .control => |c| {
                    self.voice_origin = stage.player.voice_generation;
                    defer self.voice_origin = null;
                    self.cause = self.depth + 1;
                    defer self.cause = 0;
                    if (c.kind == .vanish_ghost and (stage.player.external or stage.player.confidential)) continue;
                    if (c.kind == .shell_scale) {
                        try self.scriptScale(a, c.args[2..], now);
                    } else if (c.kind != .explorer or !stage.player.external) _ = try self.control(a, c);
                },
            };
            if (self.synthesis) |*provider| {
                const p = &stage.player;
                if (!p.busy or p.waiting or p.sync_wait.active() or self.archives.blocked(stage.generation) or stage.waiting != null or p.due > now +| 150 or p.reading.ready()) {
                    p.reading.flush(self.gpa, provider) catch {
                        // Only dispatch after consuming the effect: arguments
                        // may borrow from the program a status GET replaces.
                        try self.stopSynthesis(a);
                        try self.bridge.signal(a, .{ .kind = .voice_unavailable });
                    };
                }
            }
            if (effect == null or stage.player.sync_wait.active()) break;
        }
    }

    fn wait(self: *Session, now: u64) void {
        const wall = Io.Clock.real.now(self.io).toMilliseconds();
        var next = now +| @as(u64, @intCast(1000 - @mod(wall, 1000)));
        const player = &self.stage.player;
        if (self.web.next(self.stage.generation, self.webPlaying())) |due| next = @min(next, due);
        if (self.sntp.active) |ticket| next = @min(next, ticket.expires);
        if (player.busy and !self.awaiting_peer and !player.waiting and self.stage.waiting == null and !self.webBlocked() and !self.archives.blocked(self.stage.generation) and !self.asset_requests.waiting(self.stage.generation) and !self.stage.moves.stopping() and !player.sync_wait.active())
            next = @min(next, player.due);
        const hover_at: ?u64 = if (self.hover) |h| h.at else null;
        const headline_at: ?u64 = if (self.headlines) |pending| pending.due else null;
        const drop_at: ?u64 = if (self.pending_drop) |pending| pending.due else null;
        const feedback_at: ?u64 = if (self.pending_drop == null and self.install_feedback.len != 0 and !player.busy)
            self.install_feedback_at orelse now
        else
            null;
        if (self.voice_reply) |reply| {
            if (reply.due) |due| {
                if (!player.busy and !player.choices() and !self.stage.prompt.active()) next = @min(next, due);
            }
        }
        const biff_at: ?u64 = if (self.pending_biff) |pending| pending.due else null;
        for ([_]?u64{ self.stage.outfit.motion.next(), self.scaling_due, self.close_by, self.vanish.turn_due }) |at| if (at) |due| {
            next = @min(next, due);
        };
        if (self.close_by == null) for ([_]?u64{ self.timers.next(), self.balloonDeadline(), self.restoreDeadline(), self.stage.prompt.deadline(), hover_at, self.pointer_at, headline_at, biff_at, self.calendar_resume, drop_at, feedback_at }) |at| if (at) |due| {
            next = @min(next, due);
        };
        const ms = next -| relay.time(self.io);
        if (ms != 0) self.bridge.wake.waitTimeout(self.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(@intCast(ms)) } }) catch {};
    }

    fn playback(self: *Session, a: Allocator) void {
        self.advance(relay.time(self.io)) catch |err| {
            std.log.warn("playback: {t}", .{err});
            self.boot_pending = false;
            self.abortVanish(a);
            if (self.synthesis) |provider| provider.cancel();
            self.sntp.cancel(self.io);
            self.cancelHeadlines();
            self.cancelBiff();
            drops.cancel(&self.pending_drop);
            self.cancelVoiceReply();
            self.stage.player.stop();
            self.stage.dirty = true;
            self.stage.waiting = null;
        };
    }

    fn loop(self: *Session) !void {
        var scratch = Arena.init(self.gpa);
        defer scratch.deinit();
        const bridge = self.bridge;
        while (!self.done or self.parking) {
            _ = scratch.reset(.{ .retain_with_limit = 128 * 1024 });
            const a = scratch.allocator();
            self.exchanges_left = 128;
            self.bytes_left = ipc.max_payload;
            // Reset before inspecting the queue: writers publishing during
            // this pass must wake the following wait, never the previous one.
            bridge.wake.reset();
            if (bridge.stop.isSet()) {
                if (self.cached) break;
                self.parking = false;
                if (self.close_by == null or self.switching) try self.close(a, .{ .kind = .quit, .reason = "system" });
            }
            if (self.parking and (self.done or !self.stage.player.busy or relay.time(self.io) >= self.close_by.?))
                try self.park(a);
            const replayed = !self.cached and self.replayDisplay(a);
            const job = if (replayed) null else bridge.next();
            if (self.cached) {
                if (job) |item| switch (item) {
                    .request => |req| {
                        req.result = self.handle(req.arena, req.command);
                        req.done.set(self.io);
                    },
                    .input => |data| {
                        var memory = data.memory;
                        memory.deinit();
                    },
                    .messenger => |queued| bridge.releaseMessenger(queued),
                    .deferred => |raw| bridge.releaseDeferred(raw),
                    .settings => |update| self.deferSettings(update),
                    .release_packages => self.releasePackages(),
                    else => {},
                } else bridge.wake.waitUncancelable(self.io);
                continue;
            }
            if (job) |item| switch (item) {
                .exit => |exit| self.userControl(a, exit.control()) catch |err| std.log.warn("exit: {t}", .{err}),
                .movement => |result| self.movement(a, result) catch |err| std.log.warn("movement: {t}", .{err}),
                .settings => |update| self.applySettings(a, update) catch |err| std.log.warn("settings: {t}", .{err}),
                .ai_graph => |query| try self.answerGraph(a, query),
                .messenger => |queued| self.deliverMessage(a, queued, relay.time(self.io)) catch |err| std.log.warn("messenger reply: {t}", .{err}),
                .deferred => |raw| self.deferredNotice(a, raw) catch |err| std.log.warn("deferred notice: {t}", .{err}),
                .release_packages => self.releasePackages(),
                .reset_declined => self.display_reset_pending = false,
                .manager_proxy => |enabled| self.stage.manager_proxy = enabled,
                .request => |req| {
                    req.result = self.handle(req.arena, req.command);
                    req.done.set(self.io);
                },
                .input => |data| self.consumeInput(a, data) catch |err| std.log.warn("input: {t}", .{err}),
            };
            if (self.channel.?.disconnection) |err| return err;
            if (self.done) {
                if (self.parking) continue;
                break;
            }
            const now = relay.time(self.io);
            if (self.close_by) |deadline| {
                if (now >= deadline or !self.stage.player.busy) {
                    if (self.parking) continue;
                    break;
                }
            } else self.scheduled(a, now) catch |err| std.log.warn("scheduled: {t}", .{err});
            self.playback(a);
            if (self.channel.?.disconnection) |err| return err;
            try self.publish(a, null, 0, &.{});
            if (self.stage.temporary) self.checkTemporary(a, relay.time(self.io)) catch |err| std.log.warn("temporary Ghost idle: {t}", .{err});
            if (!self.done and !replayed and job == null) self.wait(relay.time(self.io));
        }
    }
};
