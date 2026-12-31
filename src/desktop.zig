//! Presentation and input run on the main thread of each resident Ghost.
//! The interpreter publishes immutable frames of conversation state, not OS
//! callbacks. The native toolkit owns popup interaction, never the canvas.
const std = @import("std");
const t = @import("live_types.zig");
const relay = @import("relay.zig");
const scene = @import("scene.zig");
const Layout = @import("preview/placement.zig").Layout;
const menu = @import("menu.zig");
const ghost = @import("ghost.zig");
const Arena = std.heap.ArenaAllocator;
const Native = @import("platform.zig").Native;
const os_events = @import("platform/os_events.zig");

pub fn run(bridge: *relay.Bridge, g: *const ghost.Ghost) !void {
    if (Native == void) return error.UnsupportedPlatform;
    const title = try std.fmt.allocPrint(bridge.gpa, "YASSP · {s}", .{g.name});
    defer bridge.gpa.free(title);
    var ui = Desktop.init(bridge, .{ .path = g.root, .name = g.name, .sakura = g.sakura, .kero = g.kero });
    defer ui.deinit();
    ui.renderer.engine = @import("gpu.zig").Engine.desktop();
    Native.preview.live(bridge.io, bridge.gpa, .{
        .context = &ui,
        .title = title,
        .trace = bridge.journal.trace(),
        .update = Desktop.update,
        .acknowledge = Desktop.didPresent,
        .command = Desktop.command,
        .os_change = Desktop.osChange,
        .ended = &bridge.ended,
        .presented = &bridge.presented,
        .active_menu = &bridge.active_menu,
    }) catch |err| {
        bridge.journal.trace().log(.err, .render, "desktop.failed", "error={t}", .{err});
        return err;
    };
}

test "BIFF menu exposes only local aliases, respects both visibility switches and keeps All distinct" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "charset,UTF-8\n" });
    const pack: t.Pack = .{ .name = "Test", .path = path };
    const g: ghost.Ghost = .{ .root = path, .name = pack.name, .sakura = "A", .kero = "", .dll = "", .shell = path, .default_surface = 0, .charset = "UTF-8", .alpha = null };
    const owner = try @import("settings/user_info.zig").Owner.current(io, &g);
    const config = try std.json.Stringify.valueAlloc(a, .{ .provider = "local", .accounts = .{
        .{ .ghost = "other", .ghost_name = g.name, .owner = owner, .name = "Private", .id = "hidden" },
        .{ .ghost = path, .ghost_name = g.name, .owner = owner, .name = "A&B", .id = "box" },
    } }, .{});
    try tmp.dir.writeFile(io, .{ .sub_path = ".yassp-biff.json", .data = config });
    var bridge: relay.Bridge = .{
        .io = io,
        .gpa = gpa,
        .jobs = .empty,
        .config = .{
            .base = path,
            .headless = false,
            .trace = false,
            .identity = .{ .name = pack.name, .sakura = g.sakura, .id = "test", .shell = pack, .balloon = .{ .name = "", .path = "" } },
        },
    };
    defer bridge.deinit();
    var stage = try Stage.init(&bridge, &g);
    defer stage.deinit();
    var ui = Desktop.init(&bridge, pack);
    defer ui.deinit();
    const resources = [_]t.Resource{
        .{ .id = "char4.popupmenu.type", .value = "0" },
        .{ .id = "biffbutton.caption", .value = "&Inbox" },
        .{ .id = "biffallbutton.caption", .value = "A&B" },
        .{ .id = "biffallbutton.visible", .value = "0" },
        .{ .id = "biffbutton.visible", .value = "0" },
    };
    try stage.publish(&.{}, .{}, 4, resources[0..3]);
    ui.current = bridge.take() orelse return error.MissingSnapshot;
    var options = ui.options();
    for ([_]usize{ 3, 4, 5, 0 }) |count| {
        if (count != 3) options.resources = resources[0..count];
        const popup: menu.Popup = .{ .point = .{}, .options = options };
        var rows: menu.Rows = undefined;
        const root = popup.root(&rows);
        const mail = for (root.rows) |row| {
            if (row.action.kind == .check_biff) break row;
        } else null;
        if (count == 5 or count == 0) {
            try testing.expect(mail == null);
            continue;
        }
        const parent = mail orelse return error.MissingMailMenu;
        try testing.expectEqualStrings("&Inbox", parent.label);
        const list = parent.submenu.?;
        try testing.expectEqual(if (count == 3) @as(usize, 2) else 1, list.len);
        const alias = list.at(list.len - 1);
        try testing.expect(!alias.mnemonic);
        try testing.expectEqualStrings("A&B", alias.label);
        try testing.expectEqualStrings("A&B", alias.action.value);
        try testing.expectEqual(4, alias.action.scope);
        try testing.expectEqual(ui.current.?.mail.serial, alias.action.number);
        if (count == 3) {
            const all = list.at(0);
            try testing.expect(all.mnemonic);
            try testing.expectEqualStrings("A&B", all.label);
            try testing.expectEqualStrings("", all.action.value);
            try testing.expectEqual(4, all.action.scope);
            try testing.expectEqual(ui.current.?.mail.serial, all.action.number);
        }
    }
}

test "pointer held choice survives ordinary and partner edits, not hidden reuse or label edits" {
    try heldChoice("\\1\\q[Stay,OnStay]\\0\\q[Go,OnGo]X\\_w[2000]\\c[char,1]\\_w[2000]\\1\\c\\0\\_w[2000]\\b[-1]\\c\\b[0]\\q[Got,OnOther]\\_w[2000]\\c[char,1]", 0, &.{ false, false, true, true });
}

test "pointer held choice ignores edits to a sibling link but rejects edits and substitution of the pressed link" {
    const two = "\\q[Go,OnGo]\\__q[OnOther]A\\_w[2000]B\\__q";
    try heldChoice(two, 0, &.{false});
    try heldChoice(two, 1, &.{true});
    try heldChoice("\\q[Go,OnGo]\\q[Go,OnOther]\\_w[2000]\\c[char,2,0]", 0, &.{true});
    try heldChoice("\\q[Go,OnGo]\\q[Other,OnOther]\\_w[2000]\\c[char,1]", 0, &.{false});
}

fn heldChoice(script: t.Bytes, index: u32, moved: []const bool) !void {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    const g: ghost.Ghost = .{ .root = path, .name = "Test", .sakura = "A", .kero = "B", .dll = "", .shell = path, .default_surface = 0, .charset = "UTF-8", .alpha = null };
    var jobs: [16]relay.Job = undefined;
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
    defer while (bridge.next()) |job| {
        var memory = job.input.memory;
        memory.deinit();
    };
    var stage = try @import("stage.zig").Stage.init(&bridge, &g);
    defer stage.deinit();
    var ui = Desktop.init(&bridge, .{ .name = "Test", .path = path });
    defer ui.deinit();
    const window: t.WindowId = .{ .part = .balloon };
    const tick: t.Input = .{ .kind = .tick, .area = .{ .w = 1024, .h = 768 } };
    try stage.start(script, false, 0);
    var point: ?t.Point = null;
    for (0..moved.len + 1) |step| {
        const now = step * 2000;
        _ = try stage.player.step(now);
        try stage.updateSpeech(now, !stage.player.busy);
        try stage.publish(&.{}, null, 0, &.{});
        _ = try Desktop.update(&ui, tick);
        if (point == null) {
            const bitmap = ui.view.frames[1].bitmap orelse return error.MissingBalloon;
            outer: for (0..bitmap.height) |y| {
                for (0..bitmap.width) |x| {
                    const p = t.Point{ .x = @intCast(x), .y = @intCast(y) };
                    if (ui.view.hit(window, p).label == index) {
                        point = p;
                        break :outer;
                    }
                }
            }
        }
        const p = point orelse return error.MissingChoice;
        if (now != 0) {
            _ = try Desktop.update(&ui, .{ .kind = .up, .window = window, .point = p });
            var release: ?bool = null;
            while (bridge.next()) |job| {
                var input = job.input;
                defer input.memory.deinit();
                if (input.value.input.kind != .up) continue;
                try std.testing.expectEqual(@as(?u32, index), input.value.hit.label);
                release = input.value.moved;
            }
            try std.testing.expectEqual(moved[step - 1], release orelse return error.MissingRelease);
        }
        if (step < moved.len) _ = try Desktop.update(&ui, .{ .kind = .down, .window = window, .point = p });
    }
}

test "first frame shell recovery delivers the script minimize exactly once" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "surface0.png", .data = "broken" });
    const path = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(path);
    var slots: [1]relay.Job = undefined;
    var bridge = relay.Bridge{
        .io = io,
        .gpa = testing.allocator,
        .config = .{ .base = path, .identity = undefined, .headless = false, .trace = false, .personal = .{ .shell = path } },
        .jobs = .initBuffer(&slots),
    };
    defer bridge.deinit();
    const pack = t.Pack{ .name = "test", .path = path };
    var ui = Desktop{ .bridge = &bridge, .layout = .{ .bridge = &bridge }, .pack = pack, .canvas = .init(testing.allocator) };
    defer ui.canvas.deinit();
    defer ui.renderer.deinit(testing.allocator);
    defer bridge.selection_source.detach(bridge.io);
    defer if (ui.current) |*data| data.memory.deinit();
    bridge.publish(.{
        .memory = .init(testing.allocator),
        .generation = 1,
        .scene = .{ .actors = &.{.{}}, .shell = path, .balloon = "" },
        .shell = pack,
        .balloon = pack,
        .minimize = true,
    });
    const Recovery = struct {
        fn serve(b: *relay.Bridge) !void {
            try b.wake.wait(b.io);
            const request = (b.next() orelse return error.MissingRequest).request;
            defer request.done.set(b.io);
            try testing.expectEqual(.recover_shell, request.command.signal.kind);
            const recovered = t.Pack{ .name = "original", .path = "" };
            b.publish(.{
                .memory = .init(b.gpa),
                .generation = 2,
                .scene = .{ .actors = &.{.{ .surface = -1 }}, .shell = "", .balloon = "" },
                .shell = recovered,
                .balloon = recovered,
            });
            request.result = "";
        }
    };
    var recovery = try io.concurrent(Recovery.serve, .{&bridge});
    defer recovery.cancel(io) catch {};
    const tick = t.Input{ .kind = .tick, .area = .{ .w = 600, .h = 400 } };
    const first = try Desktop.update(&ui, tick);
    try recovery.await(io);
    try testing.expect(first.minimize);
    try testing.expect(!(try Desktop.update(&ui, tick)).minimize);
}

test "editor button release crossing a same-page replacement is not a click" {
    var jobs: [4]relay.Job = undefined;
    var bridge: relay.Bridge = .{
        .gpa = testing.allocator,
        .io = testing.io,
        .jobs = .initBuffer(&jobs),
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false },
    };
    defer bridge.deinit();
    const window: t.WindowId = .{ .part = .balloon };
    var pixel = [_]@import("surface/model.zig").Pixel{.{ .r = 1, .g = 2, .b = 3, .a = 255 }};
    var frames = [_]t.Frame{ .{ .id = .{} }, .{ .id = window, .bitmap = .{ .width = 1, .height = 1, .pixels = &pixel } } };
    const pack = t.Pack{ .name = "", .path = "" };
    var ui: Desktop = .{
        .bridge = &bridge,
        .layout = .{ .bridge = &bridge },
        .pack = pack,
        .canvas = .init(bridge.gpa),
        .current = .{ .memory = .init(bridge.gpa), .scene = .{ .actors = &.{}, .shell = "", .balloon = "" }, .shell = pack, .balloon = pack, .generation = 7, .input = true },
    };
    defer ui.canvas.deinit();
    defer ui.current.?.memory.deinit();
    defer ui.press_name.deinit(bridge.gpa);
    defer ui.pointer.deinit(bridge.gpa);
    for ([_]u64{ 3, 4, 4, 4 }, 0..) |serial, i| {
        ui.view = .{ .frames = &frames, .sizes = &.{}, .hits = &.{.{
            .balloon_width = 1,
            .balloon_height = 1,
            .editor_height = 1,
            .editor_serial = serial,
            .buttons = .{ .ok = .{ .left = 0, .top = 0, .right = 1, .bottom = 1 } },
        }} };
        const result = try Desktop.update(&ui, .{ .kind = if (i % 2 == 0) .down else .up, .window = window });
        if (i == 0) try testing.expectEqual(.arrow, result.feedback.?.cursor.shape);
        var job = bridge.next().?.input;
        defer job.memory.deinit();
        if (i % 2 == 1) {
            try testing.expectEqual(.ok, job.value.hit.editor);
            try testing.expectEqual(i == 1, job.value.moved);
        }
    }
}

test "failed first Shell render leaves no geometry before the recovery snapshot" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "surface0.png", .data = "broken" });
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    const shell = t.Pack{ .name = "broken", .path = path };
    const balloon = t.Pack{ .name = "", .path = "" };
    var bridge = relay.Bridge{
        .gpa = gpa,
        .io = io,
        .jobs = .empty,
        .config = .{ .base = path, .headless = false, .trace = false, .identity = .{
            .id = "test",
            .name = "Test",
            .sakura = "A",
            .shell = shell,
            .balloon = balloon,
        } },
    };
    defer bridge.deinit();
    var ui = Desktop{ .bridge = &bridge, .layout = .{ .bridge = &bridge }, .pack = shell, .canvas = .init(gpa) };
    defer ui.canvas.deinit();
    defer ui.renderer.deinit(gpa);
    defer if (ui.current) |*data| data.memory.deinit();
    var result: t.Update = .{};
    const input: t.Input = .{ .kind = .tick, .area = .{ .w = 800, .h = 600 } };
    var snapshot = relay.Snapshot{
        .memory = .init(gpa),
        .generation = 1,
        .scene = .{ .actors = &.{.{}}, .shell = path, .balloon = "" },
        .shell = shell,
        .balloon = balloon,
    };
    bridge.publish(snapshot);
    try std.testing.expectError(error.InvalidPng, ui.sync(input, &result));
    // The same sync entry is used recursively after recover_shell.
    snapshot.memory = .init(gpa);
    snapshot.scene.actors = &.{.{ .scope = 42, .surface = -1 }};
    snapshot.scene.shell_revision = 1;
    bridge.publish(snapshot);
    try ui.sync(input, &result);
    try std.testing.expectEqual(0, ui.geometry.view().windows.len);
    try std.testing.expectEqual(42, result.frames.?[0].id.scope);
}

test "held choice survives partner erasure but not replacement in its own balloon" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "charset,UTF-8\n" });
    var arena = Arena.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    const shell = t.Pack{ .name = "Test", .path = path };
    var jobs: [8]relay.Job = undefined;
    var bridge = relay.Bridge{
        .gpa = gpa,
        .io = io,
        .jobs = .initBuffer(&jobs),
        .config = .{
            .base = path,
            .headless = false,
            .trace = false,
            .settings = .{ .text_speed = 0 },
            .identity = .{ .id = "test", .name = "Test", .sakura = "A", .shell = shell, .balloon = .{ .name = "", .path = "" } },
        },
    };
    defer bridge.deinit();
    defer bridge.finish();
    const g = ghost.Ghost{ .root = path, .name = "Test", .sakura = "A", .kero = "", .dll = "", .shell = path, .default_surface = 0, .charset = "UTF-8", .alpha = null };
    var stage = try @import("stage.zig").Stage.init(&bridge, &g);
    defer stage.deinit();
    var ui = Desktop{ .bridge = &bridge, .layout = .{ .bridge = &bridge }, .pack = shell, .canvas = .init(gpa) };
    defer ui.canvas.deinit();
    defer ui.renderer.deinit(gpa);
    defer ui.press_name.deinit(gpa);
    defer ui.pointer.deinit(gpa);
    defer if (ui.current) |*data| data.memory.deinit();
    const tick: t.Input = .{ .kind = .tick, .area = .{ .w = 800, .h = 600 } };
    const window: t.WindowId = .{ .part = .balloon };
    try stage.start("\\q[Choose,OnA]\\1\\q[Other,OnB]\\w1\\c\\w1\\0\\c\\q[Choose,OnNew]", false, 0);
    _ = try stage.player.step(0);
    try stage.updateSpeech(0, false);
    try stage.publish(&.{}, null, 0, &.{});
    _ = try Desktop.update(&ui, tick);
    const point: t.Point = found: {
        for (0..64) |y| for (0..96) |x| {
            const p: t.Point = .{ .x = @intCast(x), .y = @intCast(y) };
            if (ui.view.hit(window, p).label == 0) break :found p;
        };
        return error.MissingChoice;
    };
    _ = try Desktop.update(&ui, .{ .kind = .move, .window = window, .point = point });
    for ([_]u64{ 50, 100 }) |now| {
        _ = try Desktop.update(&ui, .{ .kind = .down, .window = window, .point = point });
        const effect = try stage.player.step(now);
        try stage.updateSpeech(now, effect != null and effect.? == .finished);
        try stage.publish(&.{}, null, 0, &.{});
        _ = try Desktop.update(&ui, tick);
        // The replacement is under the pointer but does not inherit the press.
        try std.testing.expectEqual(ui.view.hit(window, point).link_revision, ui.hover.?.revision);
        _ = try Desktop.update(&ui, .{ .kind = .up, .window = window, .point = point });
        while (bridge.next()) |job| {
            var input = job.input;
            defer input.memory.deinit();
            if (input.value.input.kind != .up) continue;
            try std.testing.expectEqual(@as(?u32, 0), input.value.hit.label);
            try std.testing.expectEqual(now == 100, input.value.moved);
            break;
        } else return error.MissingRelease;
    }
}

test "temporary Ghost desktop forwards xdg visibility changes even when every rectangle is unchanged" {
    var bridge = relay.Bridge{ .io = testing.io, .gpa = testing.allocator, .config = undefined, .jobs = .empty };
    defer bridge.deinit();
    var desktop = Desktop{
        .bridge = &bridge,
        .layout = .{ .bridge = &bridge },
        .pack = .{ .name = "", .path = "" },
        .canvas = .init(testing.allocator),
    };
    defer desktop.canvas.deinit();
    var result: t.Update = .{};
    var input = t.Input{ .kind = .tick, .can_position = false, .geometry = .{}, .area = .{ .w = 800, .h = 600 } };
    for ([_]bool{ true, false, true }) |visible| {
        input.shell_visible = visible;
        try desktop.sync(input, &result);
        var tick = (bridge.next() orelse return error.MissingVisibilityChange).input;
        defer tick.memory.deinit();
        try testing.expectEqual(visible, tick.value.input.shell_visible);
        try testing.expectEqual(0, tick.value.input.geometry.?.windows.len);
        try desktop.sync(input, &result);
        try testing.expect(bridge.next() == null);
    }
}

test "requested geometry survives coalescing and acknowledges one applied frame even without monitor coordinates" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(path);
    const shell = t.Pack{ .name = "Shell", .path = path };
    const balloon = t.Pack{ .name = "", .path = "" };
    var bridge = relay.Bridge{
        .io = testing.io,
        .gpa = testing.allocator,
        .config = .{ .base = path, .identity = .{ .id = "test", .name = "Test", .sakura = "A", .shell = shell, .balloon = balloon }, .headless = false, .trace = false },
        .jobs = .empty,
    };
    defer bridge.deinit();
    var desktop = Desktop.init(&bridge, shell);
    defer desktop.deinit();
    bridge.read_geometry = true;
    for (1..3) |serial| bridge.publish(.{
        .memory = .init(testing.allocator),
        .generation = 1,
        .balloon_frame = @intCast(serial),
        .scene = .{ .actors = &.{.{ .surface = -1 }}, .shell = path, .balloon = "" },
        .shell = shell,
        .balloon = balloon,
    });
    var input = t.Input{ .kind = .tick, .can_position = false };
    _ = try Desktop.update(&desktop, input);
    try testing.expect(bridge.next() == null);
    Desktop.didPresent(&desktop);
    // Suspended GTK ticks have no sample; they must not acknowledge a
    // measurement or erase the previous monitor observations.
    _ = try Desktop.update(&desktop, input);
    try testing.expect(bridge.next() == null);
    input.geometry = .{};
    _ = try Desktop.update(&desktop, input);
    var ack = (bridge.next() orelse return error.MissingReadback).input;
    defer ack.memory.deinit();
    try testing.expectEqual(2, ack.value.geometry_frame.?);
    try testing.expectEqual(0, ack.value.input.geometry.?.windows.len);
    Desktop.didPresent(&desktop);
    _ = try Desktop.update(&desktop, input);
    try testing.expect(bridge.next() == null);
}

test "screen samples reach the interpreter before movement completion without waking on cursor-only ticks" {
    var bridge = relay.Bridge{
        .io = testing.io,
        .gpa = testing.allocator,
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false },
        .jobs = .initBuffer(&.{}),
    };
    defer bridge.deinit();
    var desktop: Desktop = .{
        .bridge = &bridge,
        .layout = .{ .bridge = &bridge },
        .pack = .{ .name = "", .path = "" },
        .canvas = .init(testing.allocator),
    };
    defer desktop.canvas.deinit();
    var frames = [_]t.Frame{
        .{ .id = .{}, .bitmap = try @import("surface/model.zig").Bitmap.init(testing.allocator, 30, 50) },
        .{ .id = .{ .part = .balloon } },
    };
    defer testing.allocator.free(frames[0].bitmap.?.pixels);
    var result: t.Update = .{};
    var input: t.Input = .{ .kind = .tick, .area = .{ .x = -800, .w = 800, .h = 600 } };
    try desktop.sync(input, &result);
    desktop.layout.sync(&frames, &.{.{ .scope = 0, .serial = 1, .x = 100, .y = 50 }}, false, false, 0);
    Desktop.didPresent(&desktop);
    try testing.expect(bridge.next() == null);
    try testing.expectEqual(t.Point{ .x = -700, .y = 50 }, frames[0].position);
    var observed: @import("desktop/screen.zig").Storage = .{};
    observed.addWindow(.{ .scope = 0, .rect = .{ .x = -700, .y = 50, .w = 30, .h = 50 } }, 7);
    input.geometry = observed.view();
    try desktop.sync(input, &result);
    var tick = bridge.next().?.input;
    defer tick.memory.deinit();
    try testing.expectEqual(-700, tick.value.input.geometry.?.windows[0].rect.x);
    try testing.expectEqual(-700, bridge.next().?.movement.position.?.x);
    input.cursor = .{ .x = -500, .y = 5 };
    try desktop.sync(input, &result);
    try testing.expectEqual(input.cursor, bridge.cursorPosition());
    try testing.expect(bridge.next() == null);
}

test "selectmode captures outside motion, ignores an orphaned release and restores normal dragging" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    const pixels = try @import("surface/model.zig").Bitmap.init(a, 12, 12);
    @memset(pixels.pixels, .{ .r = 255, .g = 255, .b = 255, .a = 255 });
    pixels.at(0, 0).a = 0;
    try tmp.dir.writeFile(io, .{ .sub_path = "surface0.png", .data = try @import("surface/image.zig").encode(a, pixels) });
    const pack: t.Pack = .{ .name = "test", .path = path };
    var jobs: [8]relay.Job = undefined;
    var bridge: relay.Bridge = .{
        .io = io,
        .gpa = gpa,
        .config = .{ .base = path, .identity = .{ .name = "Test", .sakura = "A", .shell = pack, .balloon = pack, .id = "test" }, .headless = false, .trace = false },
        .jobs = .initBuffer(&jobs),
    };
    defer bridge.deinit();
    defer bridge.finish();
    var actors = [_]t.Actor{.{ .selection = .{ .epoch = 7, .shell = path, .revision = 0 } }};
    var ui: Desktop = .{
        .bridge = &bridge,
        .pack = pack,
        .layout = .{ .bridge = &bridge },
        .canvas = .init(gpa),
        .current = .{
            .memory = .init(gpa),
            .scene = .{ .actors = &actors, .shell = path, .balloon = "", .shell_scale = 200, .alpha = "full" },
            .shell = pack,
            .balloon = pack,
            .generation = 0,
        },
    };
    defer ui.current.?.memory.deinit();
    defer ui.canvas.deinit();
    defer ui.renderer.deinit(gpa);
    defer bridge.selection_source.detach(io);
    defer ui.press_name.deinit(gpa);
    try ui.paint();
    const press: t.Input = .{ .kind = .down, .point = .{ .x = 6, .y = 6 } };
    try std.testing.expect(!(try Desktop.update(&ui, press)).draggable);
    _ = try Desktop.update(&ui, .{ .kind = .down, .button = 1, .point = press.point });
    _ = try Desktop.update(&ui, .{ .kind = .up, .button = 1, .point = press.point });
    _ = try Desktop.update(&ui, .{ .kind = .move, .point = .{ .x = 100, .y = -3 } });
    _ = try Desktop.update(&ui, .{ .kind = .up, .point = .{ .x = -4, .y = 30 } });
    _ = try Desktop.update(&ui, press);
    actors[0].selection = null;
    try ui.paint();
    _ = try Desktop.update(&ui, .{ .kind = .up, .point = press.point });
    try std.testing.expect((try Desktop.update(&ui, press)).draggable);
    var down = bridge.next().?.input;
    defer down.memory.deinit();
    try std.testing.expectEqual(7, down.value.hit.selection.?.epoch);
    for (0..2) |_| {
        var other = bridge.next().?.input;
        defer other.memory.deinit();
        try std.testing.expectEqual(1, other.value.input.button);
    }
    var move = bridge.next().?.input;
    defer move.memory.deinit();
    try std.testing.expectEqual(t.Point{ .x = 50, .y = -2 }, move.value.hit.point);
    try std.testing.expectEqual(t.Point{ .x = 12, .y = 0 }, move.value.hit.selection.?.endpoint);
    var up = bridge.next().?.input;
    defer up.memory.deinit();
    try std.testing.expectEqual(.up, up.value.input.kind);
    try std.testing.expectEqual(t.Point{ .x = 0, .y = 12 }, up.value.hit.selection.?.endpoint);
    var again = bridge.next().?.input;
    defer again.memory.deinit();
    try std.testing.expectEqual(7, again.value.hit.selection.?.epoch);
    var normal = bridge.next().?.input;
    defer normal.memory.deinit();
    try std.testing.expectEqual(.down, normal.value.input.kind);
    try std.testing.expectEqual(null, normal.value.hit.selection);

    // A Ghost reload can retire a captured HWND before the native system
    // reports button-up or loss of capture. Idle expiry must not stay held.
    try testing.expect(bridge.pointer_held.load(.acquire));
    bridge.publish(.{
        .memory = .init(gpa),
        .scene = .{ .actors = &.{.{ .scope = 7 }}, .shell = path, .balloon = "", .alpha = "full" },
        .shell = pack,
        .balloon = pack,
        .generation = 1,
    });
    _ = try Desktop.update(&ui, .{ .kind = .tick, .area = .{ .w = 800, .h = 600 } });
    try testing.expect(!bridge.pointer_held.load(.acquire));
    var lost = (bridge.next() orelse return error.MissingCancellation).input;
    defer lost.memory.deinit();
    try testing.expectEqual(.focus_lost, lost.value.input.kind);
    try testing.expectEqual(press.window, lost.value.input.window);
}

test "desktop lifecycle restores the current z-order without waiting for a new script frame" {
    const groups = @import("desktop/window_groups.zig");
    var bridge = relay.Bridge{
        .io = testing.io,
        .gpa = testing.allocator,
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false },
        .jobs = .initBuffer(&.{}),
    };
    defer bridge.deinit();
    const pack = t.Pack{ .name = "test", .path = "" };
    const image = try @import("surface/model.zig").Bitmap.init(testing.allocator, 2, 2);
    defer testing.allocator.free(image.pixels);
    var frames = [_]t.Frame{
        .{ .id = .{}, .bitmap = image, .input_bitmap = image },
        .{ .id = .{ .part = .balloon } },
        .{ .id = .{ .scope = 42 }, .bitmap = image },
        .{ .id = .{ .scope = 42, .part = .balloon } },
    };
    var ui = Desktop{
        .bridge = &bridge,
        .pack = pack,
        .layout = .{ .bridge = &bridge },
        .canvas = .init(testing.allocator),
        .view = .{ .frames = &frames, .sizes = &.{}, .hits = &.{} },
        .current = .{
            .memory = .init(testing.allocator),
            .scene = .{ .actors = &.{}, .shell = "", .balloon = "" },
            .groups = groups.Groups.descriptor("seriko.zorder,42,0\n"),
            .shell = pack,
            .balloon = pack,
            .generation = 0,
        },
    };
    defer ui.current.?.memory.deinit();
    defer ui.canvas.deinit();
    const tick = t.Input{ .kind = .tick };
    try Desktop.osChange(&ui, .{ .fullscreen = true });
    const hidden = try Desktop.update(&ui, tick);
    try testing.expect(hidden.frames.?[0].bitmap == null);
    try Desktop.osChange(&ui, .{ .fullscreen = false });
    const restored = try Desktop.update(&ui, tick);
    var stack: groups.Stack = .{};
    const plan = stack.sync(tick, &restored) orelse return error.MissingWindowOrder;
    try testing.expectEqualSlices(u32, &.{ 42, 0 }, plan.order.members(42));
    try testing.expect(hidden.frames.?[0].input_bitmap == null and restored.frames.?[0].input_bitmap != null);
}

const empty_view: scene.View = .{ .frames = &.{}, .sizes = &.{}, .hits = &.{} };

pub const Desktop = struct {
    bridge: *relay.Bridge,
    pack: t.Pack,
    renderer: scene.Renderer = .{},
    canvas: Arena,
    current: ?relay.Snapshot = null,
    balloon_generation: u64 = 0,
    presented_speech: [t.max_scopes]u64 = @splat(0),
    speech_visible: bool = false,
    editor_visible: bool = false,
    view: scene.View = empty_view,
    layout: Layout,
    screen: t.Point = .{},
    geometry: @import("desktop/screen.zig").Storage = .{},
    movement_presented: bool = false,
    presented_frame: ?u32 = null,
    presentations: Stage.FrameSample = .{},
    paint_us: i64 = 0,
    frame_pending: bool = false,
    cursor: ?t.Point = null,
    handles: [t.max_scopes]t.WindowHandles = undefined,
    handle_count: usize = 0,
    offscreen: bool = false,
    shell_visible: bool = false,
    os_history: os_events.History = .{},
    had_restore_route: bool = false,
    suppressed: bool = false,
    blank: [2 * t.max_scopes]t.Frame = undefined,
    press: ?struct { window: t.WindowId, hit: t.Hit, point: t.Point, button: u8, generation: u64, stroke: bool, moved: bool = false } = null,
    press_name: std.ArrayList(u8) = .empty,
    balloon_click: ?struct { generation: u64, scope: u32 } = null,
    sound_windows: @import("sound/windows_ui.zig") = .{},
    // Selection is not a native window drag. Other buttons can come and go
    // during the left grab without replacing its window or selection epoch.
    selection_presses: [8]?struct { window: t.WindowId, epoch: u64 } = @splat(null),
    slider_press: ?struct { window: t.WindowId, serial: u64, generation: u64, offset: i32 } = null,
    // Unmapping the editor may discard the native up. Swallow it if it
    // arrives, without consuming motion over other windows in the meantime.
    retired_slider: ?t.WindowId = null,
    pointer: @import("preview/feedback.zig").Tracker = .{},
    hover: ?struct { scope: u32, index: u32, revision: u64, choice_revision: u64 } = null,
    scroll: ?struct { scope: u32, page: u64, first: u32 } = null,
    editor_scroll: ?struct { serial: u64, first: u32 } = null,

    pub fn init(bridge: *relay.Bridge, pack: t.Pack) Desktop {
        return .{ .bridge = bridge, .layout = .{ .bridge = bridge }, .pack = pack, .canvas = .init(bridge.gpa) };
    }

    pub fn deinit(self: *Desktop) void {
        if (self.current) |*data| data.memory.deinit();
        self.sound_windows.deinit();
        self.pointer.deinit(self.bridge.gpa);
        self.press_name.deinit(self.bridge.gpa);
        self.bridge.selection_source.detach(self.bridge.io);
        self.renderer.deinit(self.bridge.gpa);
        self.canvas.deinit();
    }

    fn didPresent(context: *anyopaque) void {
        const self: *Desktop = @ptrCast(@alignCast(context));
        // A native tick samples the *previously applied* windows. Release a
        // movement callback only after that tick reports its final rectangle.
        self.movement_presented = self.layout.completed_count != 0;
        // Both native backends acknowledge idle updates too. Only an update
        // carrying windows is a presentation, including motion-only frames.
        if (!self.frame_pending) return;
        self.frame_pending = false;
        defer self.paint_us = 0;
        const data = &self.current.?;
        self.presented_frame = data.balloon_frame;
        const skipped = self.presentations.take(self.bridge.io, data.trace, data.generation, false) orelse return;
        var visible: usize = 0;
        if (!self.suppressed) {
            for (self.view.frames) |*frame| visible += @intFromBool(frame.bitmap != null);
        }
        data.trace.log(.verbose, .render, "frame.present", "generation={d} frame={d} windows={d} bitmaps={d} paint_us={d} skipped={d}", .{
            data.generation, data.balloon_frame, self.view.frames.len, visible, self.paint_us, skipped,
        });
    }

    fn command(context: *anyopaque, cmd: t.Control) !void {
        const self: *Desktop = @ptrCast(@alignCast(context));
        if (cmd.kind == .settings) {
            self.bridge.open_settings.store(true, .release);
        } else try self.bridge.post(.{ .input = .{ .kind = .tick }, .control = cmd });
    }

    fn options(self: *const Desktop) menu.Options {
        const data = &self.current.?;
        const opening = data.popup.?;
        return .{
            .scope = opening.scope,
            .dialogue_mode = opening.dialogue_mode,
            .popup_serial = opening.serial,
            .direct_enabled = self.bridge.config.direct_enabled,
            .io = self.bridge.io,
            .language = opening.language,
            .languages = opening.languages,
            .encoding = opening.encoding,
            .skin_master = if (opening.ghost_menu) data.scene.master else null,
            .diagnostics_available = @import("ui/wx.zig").diagnostics() != null,
            .script_log_available = @import("ui/wx.zig").scriptInspector() != null,
            .runtime_log_available = @import("ui/wx.zig").runtimeLog() != null,
            .developer = opening.developer,
            .render_policy = data.scene.render_policy,
            .ghost = self.pack,
            .shell = data.shell,
            .shell_revision = data.scene.shell_descriptor_revision orelse data.scene.shell_revision,
            .balloon = data.balloon,
            .ghosts = data.ghosts,
            .shells = data.shells,
            .balloons = data.balloons,
            .recent = data.recent,
            .dress = data.dress,
            .mail = data.mail,
            .resources = data.resources,
            .shell_scale = data.scene.shell_scale,
            .balloon_scale = data.scene.balloon_scale,
            .topmost = data.topmost,
            .talk = opening.talk,
            .drag = data.scene.drag,
            .quiet = opening.quiet,
            .can_minimize = opening.can_minimize,
            .talk_window = data.talk_window,
            .manager_proxy = opening.manager_proxy,
            .temporary = opening.temporary,
        };
    }

    fn paint(self: *Desktop) !void {
        // Frame slices belong to canvas. A failed first render may recurse
        // into sync() to recover the Shell before another draw succeeds.
        self.view = empty_view;
        _ = self.canvas.reset(.{ .retain_with_limit = 2 * 1024 * 1024 });
        const a = self.canvas.allocator();
        var state = self.current.?.scene;
        state.display_dpi = self.bridge.display_dpi.load(.monotonic);
        state.now_ms = relay.time(self.bridge.io);
        const pressed = self.pressedEditor();
        var scratch: [t.max_scopes]t.Actor = undefined;
        const actors = scratch[0..state.actors.len];
        var adjusted = false;
        for (state.actors, 0..) |*source, i| {
            const side = self.layout.side(source.scope);
            const hover = if (self.hover) |h| h.scope == source.scope and h.revision == source.link_revision and
                h.index < source.links.len and h.choice_revision == source.links[h.index].revision else false;
            if (!state.balloon_locked and !hover and self.hover != null and self.hover.?.scope == source.scope) self.hover = null;
            const scroll = if (self.scroll) |s| s.scope == source.scope and s.page == source.scroll_page else false;
            const holding = pressed != null and source.editor != null and source.editor.?.serial == pressed.?.serial;
            const editing = if (self.editor_scroll) |s| source.editor != null and source.editor.?.serial == s.serial else false;
            if (!hover and !scroll and side == null and !holding and !editing) continue;
            if (!adjusted) {
                @memcpy(actors, state.actors);
                adjusted = true;
            }
            if (hover) actors[i].selected = self.hover.?.index;
            if (scroll) actors[i].scroll = self.scroll.?.first;
            if (editing) actors[i].editor.?.scroll = self.editor_scroll.?.first;
            if (holding) actors[i].editor.?.pressed = pressed.?.button;
            actors[i].balloon_right = side;
        }
        if (adjusted) state.actors = actors;
        const data = &self.current.?;
        const started = if (data.trace.verbose()) std.Io.Clock.awake.now(self.bridge.io).toMicroseconds() else null;
        self.view = self.bridge.selection_source.draw(&self.renderer, self.bridge.io, self.bridge.gpa, a, state) catch |err| {
            data.trace.log(.err, .render, "frame.draw.failed", "generation={d} frame={d} actors={d} error={t}", .{ data.generation, data.balloon_frame, state.actors.len, err });
            return err;
        };
        if (started) |start| self.paint_us += std.Io.Clock.awake.now(self.bridge.io).toMicroseconds() - start;
    }

    fn present(self: *Desktop, result: *t.Update) !void {
        if (!self.current.?.scene.balloon_locked and self.layout.changedSide(self.view.frames)) {
            // The opposite side can have its own text rectangle and links.
            // Only a side transition needs new pixels during a drag or tween.
            try self.paint();
            self.layout.reflow(self.view.frames);
            result.repaint = true;
        }
        for (self.current.?.scene.actors, 0..) |*actor, i| {
            const right = self.layout.side(actor.scope);
            self.bridge.balloon_views[i].store(.{
                .side = if (right) |r| if (r) .right else .left else .auto,
                .extent = @intCast(self.view.balloon_extents[i]),
                .frame = self.current.?.balloon_frame,
            }, .monotonic);
        }
        result.frames = self.view.frames;
    }

    fn redraw(self: *Desktop, result: *t.Update, reset: bool, reset_balloons: bool) !void {
        try self.paint();
        self.layout.sync(self.view.frames, self.current.?.scene.moves, reset, reset_balloons, relay.time(self.bridge.io));
        result.repaint = true;
        try self.present(result);
    }

    fn changedHandles(self: *const Desktop, handles: []const t.WindowHandles) bool {
        if (handles.len != self.handle_count) return true;
        for (self.handles[0..self.handle_count], handles) |old, new| {
            if (!std.meta.eql(old, new)) return true;
        }
        return false;
    }

    fn sync(self: *Desktop, input: t.Input, result: *t.Update) !void {
        const changed = self.layout.configure(input);
        const dpi_changed = input.display_dpi != 0 and self.bridge.display_dpi.swap(input.display_dpi, .monotonic) != input.display_dpi;
        const new_handles = self.changedHandles(input.handles);
        if (!std.meta.eql(input.cursor, self.cursor)) {
            self.cursor = input.cursor;
            self.bridge.setCursor(input.cursor);
        }
        // Input is the native readback of the previous presentation, never
        // of the snapshot taken below. A hidden or unpositionable Shell also
        // completes a request, even if the window list is still empty.
        const readback = if (self.current) |*data| input.geometry != null and data.read_geometry and self.presented_frame == data.balloon_frame else false;
        const geometry_changed = if (input.geometry) |data| !data.eql(self.geometry.view()) else false;
        if (readback or new_handles or geometry_changed or (input.screen.x > 0 and !std.meta.eql(input.screen, self.screen)) or
            input.shell_visible != self.shell_visible or input.offscreen != self.offscreen or input.idle_ms != null)
        {
            var status = input;
            status.monitors = null; // never send a native callback to the VM
            if (new_handles) {
                self.handle_count = input.handles.len;
                @memcpy(self.handles[0..self.handle_count], input.handles);
            } else status.handles = &.{};
            if (input.screen.x > 0) self.screen = input.screen;
            self.offscreen = input.offscreen;
            self.shell_visible = input.shell_visible;
            try self.bridge.post(.{ .input = status, .geometry_frame = if (status.geometry != null) self.presented_frame else null });
            if (readback) self.current.?.read_geometry = false;
            if (status.geometry) |data| self.geometry.store(data);
        }
        if (self.movement_presented) {
            self.movement_presented = false;
            self.layout.didPresent();
        }
        const data = self.bridge.take() orelse {
            const current = if (self.current) |*s| s else return;
            const animate = if (self.view.next_online) |due|
                !self.suppressed and !self.os_history.manual and relay.time(self.bridge.io) >= due
            else
                false;
            if (dpi_changed or animate) return self.redraw(result, false, false);
            const frames = self.view.frames;
            if (changed) {
                self.layout.sync(frames, current.scene.moves, false, false, relay.time(self.bridge.io));
                try self.present(result);
            } else if (current.scene.moves.len != 0 and self.layout.advance(frames, relay.time(self.bridge.io))) {
                try self.present(result);
            }
            return;
        };
        const first = self.current == null;
        const retry_readback = if (self.current) |*old| old.read_geometry else false;
        if (self.current) |*old| {
            self.pointer.sync(old, &data);
            if (old.generation != data.generation) self.hover = null;
            // With auto-scroll disabled the renderer already remembers the
            // clamped row per page. Never carry a wheel request across \c.
            if (old.generation != data.generation or !old.scene.autoscroll or !data.scene.autoscroll) self.scroll = null;
            if (old.editor_serial != data.editor_serial) self.editor_scroll = null;
            if (old.topmost != data.topmost) result.topmost = data.topmost;
            if (old.show_taskbar != data.show_taskbar) result.show_taskbar = data.show_taskbar;
            old.memory.deinit();
        } else {
            if (data.topmost) result.topmost = true;
            if (data.show_taskbar) result.show_taskbar = true;
        }
        self.current = data;
        // Recovery can replace a failed first draw before didPresent.
        if (retry_readback) self.current.?.read_geometry = true;
        // A removed scope cannot deliver another native capture event.
        // Cancel before the adapter reuses its window records, without
        // committing a partial drag against the new Ghost layout.
        if (self.press) |press| {
            for (data.scene.actors) |actor| {
                if (actor.scope == press.window.scope) break;
            } else {
                self.press = null;
                self.balloon_click = null;
                self.layout.dragging = null;
                try self.bridge.post(.{ .input = .{ .kind = .focus_lost, .window = press.window } });
            }
        }
        // A recovery snapshot supplies fresh artwork, not a second copy of
        // the one-shot command already consumed by this display tick.
        result.minimize = result.minimize or data.minimize;
        if (!data.scene.balloon_locked) {
            self.balloon_generation = data.generation;
            self.editor_visible = data.input;
        }
        self.layout.sticky = data.groups.sticky;
        self.redraw(result, data.reset, data.reset_balloons) catch |err| {
            // Definitions can be valid even after a partial reinstall left
            // a broken bitmap. Recover once, without booting SHIORI twice.
            switch (err) {
                error.InvalidPng, error.InvalidImageSize, error.UnsupportedAnimatedPng, error.ImageBudgetExceeded, error.EndOfStream, error.FileTooBig, error.AccessDenied, error.PermissionDenied, error.UnexpectedEndOfFile, error.UnsafeShellPath, error.TooManyShellFiles => {},
                else => return err,
            }
            if (!first or !std.mem.eql(u8, data.shell.path, self.bridge.config.personal.shell)) return err;
            var scratch = Arena.init(self.bridge.gpa);
            defer scratch.deinit();
            _ = self.bridge.submit(scratch.allocator(), .{ .signal = &.{ .kind = .recover_shell } }) catch return err;
            return self.sync(input, result);
        };
        result.zorder = &self.current.?.groups.zorder;
        if (data.popup) |opening| {
            result.popup = .{ .point = opening.point, .options = self.options() };
        }
    }

    fn openSite(self: *Desktop, url: t.Bytes) !void {
        var scratch = Arena.init(self.bridge.gpa);
        defer scratch.deinit();
        const api = try @import("ui/wx.zig").get();
        try @import("explorer/window.zig").openWeb(api.explorer, scratch.allocator(), url);
    }

    fn osChange(context: *anyopaque, change: os_events.Change) !void {
        const self: *Desktop = @ptrCast(@alignCast(context));
        if (self.bridge.ended.isSet()) return;
        const event = self.os_history.observe(change, @import("builtin").os.tag == .windows) orelse return;
        try self.bridge.post(.{ .input = .{ .kind = .tick }, .os_event = &event });
    }

    fn retireSlider(self: *Desktop) void {
        self.retired_slider = self.slider_press.?.window;
        self.slider_press = null;
    }

    // Follow the rendered page, not Player.busy: instant text and choices
    // stay on screen beyond \e, and a locked balloon still shows old pixels.
    fn speechOrder(self: *Desktop, input: t.Input, result: *const t.Update) ?t.SpeechOrder {
        const data = &self.current.?;
        const policy = data.talk_window;
        if (self.suppressed or self.os_history.manual or result.minimize) {
            self.speech_visible = false;
            return null;
        }
        if (data.scene.balloon_locked) return null;

        const was_visible = self.speech_visible;
        const visible = self.view.speech_slots;
        self.speech_visible = visible != 0;
        var raise = false;
        // Decide against the entire previous frame before replacing any
        // slot. A hidden partner can retain a token after its speaker moves
        // on, but its own unpresented dialogue must remain eligible.
        var remember: t.ScopeMask = 0;
        for (data.scene.actors, 0..) |*actor, slot| {
            const speech = actor.speech;
            if (speech.serial == 0 or self.presented_speech[slot] == speech.serial) continue;
            const bit = @as(t.ScopeMask, 1) << @intCast(slot);
            if (std.mem.findScalar(u64, &self.presented_speech, speech.serial) == null) {
                if (visible & bit == 0) continue;
                if (policy.raise == .always or (policy.raise == .except_updates and !speech.updating)) raise = true;
            }
            remember |= bit;
        }
        while (remember != 0) : (remember &= remember - 1) {
            const slot = @ctz(remember);
            self.presented_speech[slot] = data.scene.actors[slot].speech.serial;
        }
        if (!input.can_restack or data.topmost or result.activate or result.topmost != null) return null;
        if (raise) return .front;
        return if (was_visible and !self.speech_visible and policy.lower) .back else null;
    }

    const Pressed = struct { serial: u64, button: @import("balloon/model.zig").Pressed };

    fn pressedEditor(self: *const Desktop) ?Pressed {
        const press = self.press orelse return null;
        const data = if (self.current) |*current| current else return null;
        if (press.moved or press.button != 0 or !data.input or data.scene.balloon_locked or
            data.generation != press.generation or data.editor_serial != press.hit.editor_serial) return null;
        return .{ .serial = data.editor_serial, .button = switch (press.hit.editor) {
            .ok => .ok,
            .cancel => .cancel,
            .mode => .mode,
            else => return null,
        } };
    }

    fn scrollRows(self: *Desktop, hit: t.Hit, delta: i64, result: *t.Update) !void {
        if (self.current.?.scene.balloon_locked) return;
        const scope = hit.scope;
        for (self.view.sizes) |size| {
            if (size.scope != scope) continue;
            if (hit.editor_serial != 0) if (size.editor_page) |editor| {
                if (editor.lines <= editor.visible) return;
                const first: u32 = @intCast(std.math.clamp(@as(i64, editor.first) + delta, 0, editor.lines - editor.visible));
                self.editor_scroll = .{ .serial = hit.editor_serial, .first = first };
                if (first != editor.first) try self.redraw(result, false, false);
                return;
            };
            if (size.lines <= size.visible) return;
            const first: u32 = @intCast(std.math.clamp(@as(i64, size.first) + delta, 0, size.lines - size.visible));
            // Without a skin the draft is part of the dialogue page, but
            // editing must still release its scroll override to show the caret.
            if (size.inline_editor != 0)
                self.editor_scroll = .{ .serial = size.inline_editor, .first = first }
            else
                self.scroll = .{ .scope = scope, .page = size.scroll_page, .first = first };
            if (first != size.first) try self.redraw(result, false, false);
            return;
        }
    }

    pub fn update(context: *anyopaque, input: t.Input) !t.Update {
        const self: *Desktop = @ptrCast(@alignCast(context));
        if (input.kind == .minimize or input.kind == .restore) self.os_history.manual = input.kind == .minimize;
        const was_held = self.press != null or self.slider_press != null;
        const held_button = self.pressedEditor();
        var result = try updateScene(context, input);
        if (result.done) return result;
        if (!result.repaint and !std.meta.eql(held_button, self.pressedEditor())) try self.redraw(&result, false, false);
        // Hide every Shell and Balloon without taking focus, destroying HWNDs
        // or reviving a script-hidden actor. On return use the latest frame.
        const hidden = self.os_history.hidden();
        if (self.slider_press) |press| {
            const data = &self.current.?;
            if (hidden or result.minimize or input.kind == .minimize or data.scene.balloon_locked or
                !data.input or data.editor_serial != press.serial or data.generation != press.generation)
                self.retireSlider();
        }
        const held = self.press != null or self.slider_press != null;
        if (held != was_held) self.bridge.pointer_held.store(held, .release);
        if (hidden != self.suppressed) {
            self.suppressed = hidden;
            result.zorder = &self.current.?.groups.zorder;
            result.frames = self.view.frames;
            result.repaint = true;
        }
        if (hidden) {
            if (result.frames) |frames| {
                const blank = self.blank[0..frames.len];
                for (blank, frames) |*dst, src| {
                    dst.* = src;
                    dst.bitmap = null;
                    dst.input_bitmap = null;
                }
                result.frames = blank;
            }
        }
        if (input.kind == .tick and result.repaint) result.speech_order = self.speechOrder(input, &result);
        if (result.frames != null) self.frame_pending = true;
        return result;
    }

    fn selectHover(self: *Desktop, hit: t.Hit, result: *t.Update) !void {
        const data = &self.current.?;
        const old = self.hover;
        self.hover = if (self.balloon_generation == data.generation and hit.label != null)
            .{ .scope = hit.scope, .index = hit.label.?, .revision = hit.link_revision, .choice_revision = hit.choice_revision }
        else
            null;
        if (!data.scene.balloon_locked and !std.meta.eql(old, self.hover)) try self.redraw(result, false, false);
    }

    fn rehit(self: *Desktop, now: u64, result: *t.Update) !void {
        const window = self.pointer.window orelse return;
        const hit = self.view.hit(window, self.pointer.point);
        if (!self.pointer.changedTarget(hit)) return;
        const input: t.Input = .{ .kind = .tick, .window = window, .point = self.pointer.point };
        const id = try self.pointer.observe(self.bridge.gpa, input, hit, now, result);
        // Even an empty pixel must retire a pending link hover.
        if (id != 0 or window.part == .balloon) try self.bridge.post(.{
            .input = input,
            .hit = hit,
            .feedback_only = true,
            .feedback_id = id,
            .generation = if (window.part == .balloon) self.balloon_generation else self.current.?.generation,
        });
        if (window.part == .balloon) try self.selectHover(hit, result);
    }

    fn updateScene(context: *anyopaque, input: t.Input) !t.Update {
        const self: *Desktop = @ptrCast(@alignCast(context));
        const bridge = self.bridge;
        if (bridge.ended.isSet()) return .{ .done = true };
        var result: t.Update = .{};
        if (input.kind == .tick) {
            result.restore_minimized = bridge.restore_minimized.swap(false, .acq_rel);
            if (bridge.activate.isSet()) {
                bridge.activate.reset();
                result.activate = true;
            }
            self.sound_windows.tick(&bridge.sound, bridge.io, &bridge.wake, self.pack.name);
            if (bridge.takeSite()) |url| {
                defer bridge.gpa.free(url);
                self.openSite(url) catch |err| std.log.warn("cannot open selected site: {t}", .{err});
            }
            try self.sync(input, &result);
        }
        const data = if (self.current) |*s| s else return if (bridge.ended.isSet()) .{ .done = true } else error.MissingDesktopFrame;
        result.text_input = data.input;
        if (input.kind == .tick) {
            const can_restore = data.show_taskbar or bridge.tray_available.load(.acquire);
            if (self.had_restore_route and !can_restore and (self.os_history.manual or result.minimize))
                result.restore_minimized = true;
            self.had_restore_route = can_restore;
            const now = relay.time(bridge.io);
            if (result.repaint) try self.rehit(now, &result);
            const since = bridge.requesting_since.load(.acquire);
            self.pointer.tick(bridge.takeFeedback(), now, since != 0 and now -| since >= 500, &result);
            return result;
        }
        if (input.kind == .reposition) {
            const frames = self.view.frames;
            const now = relay.time(bridge.io);
            if (self.layout.reposition(frames, input.window, input.point, input.area, now))
                try self.present(&result);
            if (result.repaint) try self.rehit(now, &result);
            return result;
        }
        if (@import("input/interaction.zig").shortcut(&input)) |cmd| {
            const vk = std.math.cast(u8, if (input.physical_vk != 0) input.physical_vk else input.vk);
            const peer_bound = if (vk) |key| bridge.peerAssigned(key) else false;
            // If only a peer bound this key, Session forwards its edge and
            // then performs the focused Ghost's own shortcut normally.
            if (cmd.kind == .force_quit or cmd.kind == .force_break or self.editor_visible or
                (!bridge.assigned(input) and (!peer_bound or input.repeat > 1)))
            {
                if (input.repeat == 1) try command(context, cmd);
                return result;
            }
        }
        // The worker may have processed a key assignment since the desktop
        // saw the press. Let the same worker decide both edges of a tap.
        if (input.key_up) {
            try bridge.post(.{ .input = input });
            return result;
        }
        // A frozen password field can remain visible after the VM closed
        // it. Neither keyboard events nor text may leave the UI in that gap.
        const editor_input = self.editor_visible and (input.kind == .key or input.kind == .text);
        if (editor_input and (input.kind == .text or input.vk == 8 or input.vk == 13 or input.vk == 46)) self.editor_scroll = null;
        if (editor_input and data.scene.balloon_locked) return result;
        var hit: t.Hit = switch (input.kind) {
            .down, .up, .move, .double_click, .wheel, .drag_start, .drag_end => self.view.hit(input.window, input.point),
            else => .{},
        };
        if (input.kind == .focus_lost or (input.kind == .down and input.button == 0)) self.balloon_click = null;
        // A slider is a captured edit, not a window drag or a click on the
        // link/button underneath the release. Native grabs survive leave.
        if (input.kind == .focus_lost) {
            if (self.slider_press) |press| {
                if (std.meta.eql(press.window, input.window)) self.retireSlider();
            }
        } else if ((input.kind == .down or input.kind == .double_click) and input.button == 0) {
            self.slider_press = null;
            if (self.retired_slider) |window| {
                if (std.meta.eql(window, input.window)) self.retired_slider = null;
            }
            if (hit.editor == .slider) {
                self.press = null;
                if (data.scene.balloon_locked) {
                    self.retired_slider = input.window;
                    return result;
                }
                const sample = self.view.sliderSample(input.window, input.point, null).?;
                // A rapid re-press can be the start of another drag. Tell
                // both adapters it needs an ordinary matching release.
                result.keep_release = input.kind == .double_click;
                self.slider_press = .{
                    .window = input.window,
                    .serial = hit.editor_serial,
                    .generation = self.balloon_generation,
                    .offset = sample.offset,
                };
                hit = sample.hit;
            }
        } else if (input.kind == .move or (input.kind == .up and input.button == 0)) {
            if (input.kind == .up) {
                if (self.retired_slider) |window| if (std.meta.eql(window, input.window)) {
                    self.retired_slider = null;
                    return result;
                };
            }
            if (self.slider_press) |press| {
                if (std.meta.eql(press.window, input.window)) {
                    if (input.kind == .up) self.slider_press = null;
                    hit = (self.view.sliderSample(input.window, input.point, press.offset) orelse return result).hit;
                    if (hit.editor_serial != press.serial) return result;
                }
            }
        }
        if (input.kind == .focus_lost) {
            for (&self.selection_presses) |*held| {
                if (held.*) |press| {
                    if (std.meta.eql(press.window, input.window)) held.* = null;
                }
            }
        } else if (input.kind == .down or input.kind == .double_click) {
            self.selection_presses[input.button] = if (hit.selection) |s| .{ .window = input.window, .epoch = s.epoch } else null;
        } else if (input.kind == .move or input.kind == .up) {
            const held = &self.selection_presses[if (input.kind == .move) 0 else input.button];
            if (held.*) |press| {
                if (input.kind == .up) held.* = null;
                if (std.meta.eql(press.window, input.window)) {
                    if (hit.part == .empty) hit = self.view.capturedSelection(input.window, input.point);
                    // Never turn a late release into a click on another pose.
                    if (hit.selection == null or hit.selection.?.epoch != press.epoch) return result;
                } else if (input.kind == .up) return result;
            }
        }
        if (hit.selection != null) {
            try bridge.post(.{ .input = input, .hit = hit, .generation = data.generation });
            return result;
        }
        if (input.kind == .wheel and hit.part == .balloon) {
            try self.scrollRows(hit, -@as(i64, input.wheel), &result);
            if (result.repaint) hit = self.view.hit(input.window, input.point);
        }
        // Never resolve a frozen label against a newer page's callbacks.
        const generation = if (hit.part == .balloon) self.balloon_generation else data.generation;
        // An unpaired release (e.g. after focus loss) cannot accept a draft.
        var moved = input.kind == .up and (hit.editor != .none or hit.scroll_arrow != null);
        if (input.kind == .down and hit.slider_value == null) {
            self.press_name.clearRetainingCapacity();
            try self.press_name.appendSlice(bridge.gpa, hit.region.name);
            self.press = .{
                .window = input.window,
                .hit = hit,
                .point = input.point,
                .button = input.button,
                .generation = generation,
                .stroke = @import("input/pointer.zig").captures(input, hit),
            };
            self.press.?.hit.region.name = self.press_name.items;
        } else if (input.kind == .drag_start or input.kind == .drag_end) {
            // A pointer grab can carry the cursor over a transparent hole or
            // outside the source bitmap. The drag still belongs to that part.
            if (self.press) |*press| {
                press.moved = true;
                if (hit.part == .empty and std.meta.eql(press.window, input.window)) {
                    hit = press.hit;
                    hit.point = self.view.local(input.window, input.point) orelse hit.point;
                }
            }
            if (input.kind == .drag_start) {
                self.layout.startDrag(self.view.frames, input.window, relay.time(bridge.io));
            } else {
                self.press = null;
                try self.layout.endDrag(input.window);
            }
        } else if (input.kind == .focus_lost or input.kind == .double_click) {
            if (input.kind == .focus_lost) self.layout.dragging = null;
            self.press = null;
            // The first release may already have turned the page or started
            // a reply. A native double press belongs to that first page.
            if (input.kind == .double_click and input.button == 0 and hit.slider_value == null) {
                if (hit.part == .balloon) {
                    const first = self.balloon_click orelse return result;
                    moved = first.generation != generation or first.scope != hit.scope;
                }
                self.balloon_click = null;
            }
        } else if (input.kind == .move or input.kind == .up) {
            if (self.press) |*press| {
                const dx = @as(i64, input.point.x) - press.point.x;
                const dy = @as(i64, input.point.y) - press.point.y;
                press.moved = press.moved or @abs(dx) >= 4 or @abs(dy) >= 4;
                const captured = std.meta.eql(press.window, input.window);
                const outside = captured and hit.part == .empty;
                if (captured and press.stroke and input.kind == .move) moved = press.moved;
                // Project captured samples without inventing a collision at
                // the end of a gesture or treating an outside release as a click.
                if (outside and (press.stroke or (input.kind == .up and press.hit.region.nodrag))) {
                    hit.scope = press.hit.scope;
                    hit.point = self.view.local(input.window, input.point) orelse press.hit.point;
                }
                if (input.kind == .up and input.button == press.button) {
                    moved = press.moved or hit.part != press.hit.part or hit.scope != press.hit.scope or
                        hit.label != press.hit.label or hit.link_revision != press.hit.link_revision or hit.scroll_arrow != press.hit.scroll_arrow or
                        hit.choice_revision != press.hit.choice_revision or
                        hit.editor != press.hit.editor or hit.editor_serial != press.hit.editor_serial or
                        (hit.part == .balloon and press.generation != generation);
                    if (outside and press.hit.region.nodrag and (!press.stroke or !press.moved)) {
                        hit.part = press.hit.part;
                        hit.region = press.hit.region;
                    }
                    hit.region.nocontextmenu = press.hit.region.nocontextmenu;
                    if (input.button == 0 and !moved and hit.part == .balloon and hit.label == null and hit.editor == .none and hit.scroll_arrow == null)
                        self.balloon_click = .{ .generation = generation, .scope = hit.scope };
                    self.press = null;
                }
            }
        }
        if (hit.scroll_arrow) |arrow| {
            if (input.kind == .up and input.button == 0 and !moved) {
                try self.scrollRows(hit, if (arrow == .up) -1 else 1, &result);
                if (result.repaint) try self.rehit(relay.time(bridge.io), &result);
            }
        }
        result.draggable = hit.part != .empty and hit.label == null and hit.editor == .none and hit.scroll_arrow == null and !hit.region.nodrag and !data.input and
            !(input.touch and hit.part == .shell);
        if (result.draggable) {
            for (self.view.frames) |*frame| if (std.meta.eql(frame.id, input.window)) {
                result.draggable = !frame.locked;
                break;
            };
        }
        const now = relay.time(bridge.io);
        const feedback_id = try self.pointer.observe(bridge.gpa, input, hit, now, &result);
        const at = if (input.kind == .up or input.kind == .double_click) now else null;
        try bridge.post(.{ .input = input, .at = at, .feedback_id = feedback_id, .hit = hit, .moved = moved, .generation = generation, .editor_serial = if (editor_input) data.editor_serial else 0 });
        if (input.kind == .move or input.kind == .leave or input.kind == .focus_lost or input.kind == .wheel)
            try self.selectHover(hit, &result);
        return result;
    }
};

const testing = std.testing;
const Stage = @import("stage.zig").Stage;

// Exercise the interpreter, snapshot handoff, render cache and real pointer
// handling without opening any native windows.
fn playTo(stage: *Stage, ui: *Desktop, now: u64) !void {
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    if (try stage.outfit.motion.tick(testing.allocator, now)) stage.dirty = true;
    while (stage.player.busy) {
        const result = try stage.player.step(now);
        try stage.updateSpeech(now, if (result) |e| e == .finished else false);
        switch (result orelse break) {
            .finished => break,
            .control => |c| switch (c.kind) {
                .surface => try stage.pose(a, c.scope, @bitCast(c.number), now),
                .animation => try stage.animation(c, now),
                else => return error.UnexpectedControl,
            },
            else => return error.UnexpectedEffect,
        }
    }
    try stage.publish(&.{}, null, 0, &.{});
    _ = try Desktop.update(ui, .{ .kind = .tick, .area = .{ .w = 800, .h = 600 } });
}

test "repaint locks hold independent pixels and hits across ticks, replacement and explicit unlock" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "charset,UTF-8\nuse_self_alpha,1\norigin.x,5\norigin.y,5\nvalidrect.bottom,16\nfont.height,12\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\collision0,0,0,2,2,Head
        \\animation7.interval,never
        \\animation7.pattern0,overlay,1,0,0,0
        \\animation7.pattern1,overlay,1,10,2,0
        \\}
        \\surface1
        \\{
        \\collision0,0,0,2,2,Hand
        \\}
    });
    const sm = @import("surface/model.zig");
    const blue = sm.Pixel{ .r = 0, .g = 0, .b = 255, .a = 255 };
    const red = sm.Pixel{ .r = 255, .g = 0, .b = 0, .a = 255 };
    inline for (.{ "surface0.png", "surface1.png", "balloons0.png", "balloons2.png" }, 0..) |name, i| {
        const bitmap = try sm.Bitmap.init(a, if (i < 2) 4 else 96, if (i < 2) 4 else 64);
        @memset(bitmap.pixels, if (i % 2 == 0) blue else red);
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = try @import("surface/image.zig").encode(a, bitmap) });
    }
    const g: ghost.Ghost = .{ .root = path, .name = "Test", .sakura = "A", .kero = "", .dll = "", .shell = path, .default_surface = 0, .charset = "UTF-8", .alpha = "full" };
    const pack: t.Pack = .{ .name = g.name, .path = path };
    var jobs: [4]relay.Job = undefined;
    var bridge: relay.Bridge = .{
        .io = io,
        .gpa = gpa,
        .jobs = .initBuffer(&jobs),
        .config = .{
            .base = path,
            .headless = false,
            .trace = false,
            .settings = .{ .text_speed = 0 },
            .identity = .{ .name = g.name, .sakura = g.sakura, .id = "test", .shell = pack, .balloon = pack },
        },
    };
    defer bridge.deinit();
    defer bridge.finish();
    var stage = try Stage.init(&bridge, &g);
    defer stage.deinit();
    var ui = Desktop.init(&bridge, pack);
    defer ui.deinit();

    const balloon: t.WindowId = .{ .part = .balloon };
    const point: t.Point = .{ .x = 6, .y = 6 };
    try stage.start("\\q[old,Old]\\_w[10]\\![lock,repaint]\\s[1]\\b[2]\\_w[10]\\![lock,balloonrepaint,manual]\\c\\b[0]\\q[hidden,Hidden]\\_w[10]\\![unlock,repaint]\\_w[10]\\e", false, 0);
    try playTo(&stage, &ui, 0);
    try testing.expectEqual(blue, ui.view.frames[1].bitmap.?.at(0, 0).*);
    try playTo(&stage, &ui, 10);
    try testing.expectEqual(1, stage.player.surface(0).?);
    try testing.expectEqual(blue, ui.view.frames[0].bitmap.?.at(1, 1).*);
    try testing.expectEqualStrings("Head", ui.view.hit(.{}, .{ .x = 1, .y = 1 }).region.name);
    try testing.expectEqual(red, ui.view.frames[1].bitmap.?.at(0, 0).*);
    const page = stage.generation;
    const balloon_id = ui.view.frames[1].bitmap_id;
    try playTo(&stage, &ui, 20);
    try testing.expectEqualStrings("hidden", (try stage.player.actors(a))[0].text);
    try testing.expect(ui.view.hit(balloon, point).link_revision != stage.player.linkRevision(0));
    try testing.expectEqual(red, ui.view.frames[1].bitmap.?.at(0, 0).*);
    try testing.expectEqual(0, ui.view.hit(balloon, point).label.?);
    try playTo(&stage, &ui, 30);
    try testing.expectEqualStrings("Hand", ui.view.hit(.{}, .{ .x = 1, .y = 1 }).region.name);
    try testing.expectEqual(red, ui.view.frames[0].bitmap.?.at(1, 1).*);
    try testing.expectEqual(balloon_id, ui.view.frames[1].bitmap_id);
    try playTo(&stage, &ui, 40);
    try stage.start("\\![lock,repaint,manual]\\s[0]\\![lock,balloonrepaint]\\q[new,New]\\e", false, 50);
    try playTo(&stage, &ui, 50);
    try testing.expectEqual(red, ui.view.frames[0].bitmap.?.at(1, 1).*);
    try testing.expectEqual(red, ui.view.frames[1].bitmap.?.at(0, 0).*);
    _ = try Desktop.update(&ui, .{ .kind = .up, .window = balloon, .point = point });
    var click = (bridge.next() orelse return error.MissingClick).input;
    defer click.memory.deinit();
    try testing.expectEqual(0, click.value.hit.label.?);
    try testing.expectEqual(page, click.value.generation);
    try testing.expect(click.value.generation != stage.generation);

    try stage.start("\\![unlock,repaint]\\![unlock,balloonrepaint]", true, 60);
    try playTo(&stage, &ui, 60);
    try testing.expectEqual(red, ui.view.frames[0].bitmap.?.at(1, 1).*);
    try testing.expectEqual(red, ui.view.frames[1].bitmap.?.at(0, 0).*);
    try stage.start("\\![unlock,balloonrepaint]latest\\_w[10]\\![unlock,repaint]", false, 70);
    try playTo(&stage, &ui, 70);
    try testing.expectEqual(null, ui.view.hit(balloon, point).label);
    try testing.expectEqual(blue, ui.view.frames[1].bitmap.?.at(0, 0).*);
    try testing.expectEqual(red, ui.view.frames[0].bitmap.?.at(1, 1).*);
    try playTo(&stage, &ui, 80);
    try testing.expectEqual(blue, ui.view.frames[0].bitmap.?.at(1, 1).*);

    try stage.start("\\![lock,repaint]\\s[1]\\![lock,balloonrepaint]\\b[2]new\\_w[10]", false, 90);
    try playTo(&stage, &ui, 90);
    try testing.expectEqual(blue, ui.view.frames[0].bitmap.?.at(1, 1).*);
    try testing.expectEqual(blue, ui.view.frames[1].bitmap.?.at(0, 0).*);
    try stage.start("\\C\\_w[10]", false, 91);
    try playTo(&stage, &ui, 91);
    try testing.expectEqual(red, ui.view.frames[0].bitmap.?.at(1, 1).*);
    try testing.expectEqual(red, ui.view.frames[1].bitmap.?.at(0, 0).*);
    try stage.start("\\![lock,repaint]\\s[0]\\![lock,balloonrepaint]end\\_w[10]", false, 100);
    try playTo(&stage, &ui, 100);
    try testing.expectEqual(red, ui.view.frames[0].bitmap.?.at(1, 1).*);
    try playTo(&stage, &ui, 110);
    try testing.expectEqual(blue, ui.view.frames[0].bitmap.?.at(1, 1).*);
    try testing.expectEqual(blue, ui.view.frames[1].bitmap.?.at(0, 0).*);

    // Stop at an already scrolled line. Manual scrolling must still route
    // to layout, and enabling auto-scroll must drop the wheel override.
    try stage.start("one\\n\\q[two,Two]\\_w[10]\\![set,autoscroll,disable]\\nthree\\_w[10]\\nfour\\_w[10]\\![set,autoscroll,enable]\\_w[10]", false, 120);
    try playTo(&stage, &ui, 120);
    try testing.expectEqual(1, ui.view.sizes[0].first);
    try playTo(&stage, &ui, 130);
    try testing.expectEqual(1, ui.view.sizes[0].first);
    try testing.expectEqual(0, ui.view.hit(balloon, point).label.?);
    _ = try Desktop.update(&ui, .{ .kind = .wheel, .window = balloon, .point = point, .wheel = 1 });
    try testing.expectEqual(0, ui.view.sizes[0].first);
    try testing.expectEqual(null, ui.view.hit(balloon, point).label);
    try playTo(&stage, &ui, 140);
    try testing.expectEqual(0, ui.view.sizes[0].first);
    try playTo(&stage, &ui, 150);
    try testing.expectEqual(3, ui.view.sizes[0].first);

    try stage.start("\\![set,autoscroll,disable]top\\n[5000]\\q[bottom,Bottom]\\_w[10]\\cfirst\\nsecond", false, 160);
    try playTo(&stage, &ui, 160);
    try testing.expectEqual(0, ui.view.sizes[0].first);
    try testing.expectEqual(null, ui.view.hit(balloon, point).label);
    _ = try Desktop.update(&ui, .{ .kind = .wheel, .window = balloon, .point = point, .wheel = -1 });
    try testing.expectEqual(0, ui.view.hit(balloon, point).label.?);
    try playTo(&stage, &ui, 170);
    try testing.expectEqual(0, ui.view.sizes[0].first);

    // SERIKO's clock runs under the lock. The first overlay must never
    // appear, not even for one tick as drawing resumes.
    try stage.start("\\![lock,repaint]\\i[7]\\_w[10]still\\_w[10]\\![unlock,repaint]\\_w[10]", false, 180);
    try playTo(&stage, &ui, 180);
    try testing.expectEqual(blue, ui.view.frames[0].bitmap.?.at(0, 0).*);
    try playTo(&stage, &ui, 190);
    try testing.expectEqual(blue, ui.view.frames[0].bitmap.?.at(2, 0).*);
    try playTo(&stage, &ui, 200);
    try testing.expectEqual(blue, ui.view.frames[0].bitmap.?.at(0, 0).*);
    try testing.expectEqual(red, ui.view.frames[0].bitmap.?.at(2, 0).*);

    // A wheel override belongs only to the page where it was made. Clearing
    // the partner must leave A in view; clearing this page must reveal B.
    try stage.start("\\![set,autoscroll,enable]\\q[A,Old]\\nmore\\_w[10]\\1\\q[C,Other]\\c\\0\\_w[10]\\cfirst\\n\\q[B,New]", false, 210);
    try playTo(&stage, &ui, 210);
    try testing.expectEqual(1, ui.view.sizes[0].first);
    _ = try Desktop.update(&ui, .{ .kind = .wheel, .window = balloon, .point = point, .wheel = 1 });
    try testing.expectEqual(0, ui.view.sizes[0].first);
    try playTo(&stage, &ui, 220);
    try testing.expectEqual(0, ui.view.sizes[0].first);
    try testing.expectEqual(0, ui.view.hit(balloon, point).label.?);
    try playTo(&stage, &ui, 230);
    try testing.expectEqual(1, ui.view.sizes[0].first);
    try testing.expectEqual(0, ui.view.hit(balloon, point).label.?);

    // Parking must hide both windows, not replace the manually held Shell
    // with a blank frame or resurrect the old page on restore.
    const held_id = ui.view.frames[0].bitmap_id;
    try stage.start("\\![lock,repaint,manual]\\s[1]", false, 240);
    try playTo(&stage, &ui, 240);
    stage.clear();
    try stage.hideCached();
    _ = try Desktop.update(&ui, .{ .kind = .tick });
    try testing.expectEqual(null, ui.view.frames[0].bitmap);
    try testing.expectEqual(.empty, ui.view.hit(.{}, .{}).part);
    try testing.expectEqual(null, ui.view.frames[1].bitmap);
    try playTo(&stage, &ui, 250);
    try testing.expectEqual(held_id, ui.view.frames[0].bitmap_id);
    try testing.expectEqualStrings("Head", ui.view.hit(.{}, .{}).region.name);
    try testing.expectEqual(null, ui.view.frames[1].bitmap);
    try stage.start("\\![unlock,repaint]", false, 260);
    try playTo(&stage, &ui, 260);
    try testing.expectEqualStrings("Hand", ui.view.hit(.{}, .{}).region.name);
}

test "frozen balloon tracks hover departures without repaint and protects the displayed editor until refresh" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "charset,UTF-8\n" });
    const g: ghost.Ghost = .{ .root = path, .name = "Test", .sakura = "A", .kero = "", .dll = "", .shell = path, .default_surface = 0, .charset = "UTF-8", .alpha = null };
    const pack: t.Pack = .{ .name = g.name, .path = path };
    var jobs: [8]relay.Job = undefined;
    var bridge: relay.Bridge = .{
        .io = io,
        .gpa = gpa,
        .jobs = .initBuffer(&jobs),
        .config = .{
            .base = path,
            .headless = false,
            .trace = false,
            .settings = .{ .text_speed = 0 },
            .identity = .{ .name = g.name, .sakura = g.sakura, .id = "test", .shell = pack, .balloon = .{ .name = "", .path = "" } },
        },
    };
    defer bridge.deinit();
    defer bridge.finish();
    var stage = try Stage.init(&bridge, &g);
    defer stage.deinit();
    var ui = Desktop.init(&bridge, pack);
    defer ui.deinit();

    const balloon: t.WindowId = .{ .part = .balloon };
    try stage.start("\\q[old,Old]\\_w[10]\\![lock,balloonrepaint]\\_w[10]\\![unlock,balloonrepaint]", false, 0);
    try playTo(&stage, &ui, 0);
    const normal = try gpa.dupe(@import("surface/model.zig").Pixel, ui.view.frames[1].bitmap.?.pixels);
    defer gpa.free(normal);
    const bounds = ui.view.hits[0].targets[0].bounds;
    const point = t.Point{ .x = bounds.left, .y = bounds.top };
    const move: t.Input = .{ .kind = .move, .window = balloon, .point = point };
    try testing.expect((try Desktop.update(&ui, move)).feedback.?.cursor.shape == .arrow);
    try testing.expect(!std.mem.eql(u8, std.mem.sliceAsBytes(normal), std.mem.sliceAsBytes(ui.view.frames[1].bitmap.?.pixels)));
    const selected = ui.view.frames[1].bitmap_id;
    try playTo(&stage, &ui, 10);
    const left = try Desktop.update(&ui, .{ .kind = .leave, .window = balloon });
    try testing.expect(!left.repaint);
    try testing.expectEqual(selected, ui.view.frames[1].bitmap_id);
    try playTo(&stage, &ui, 20);
    try testing.expectEqualSlices(u8, std.mem.sliceAsBytes(normal), std.mem.sliceAsBytes(ui.view.frames[1].bitmap.?.pixels));

    try stage.prompt.open(gpa, .{ .kind = .input, .value = "OnCode", .args = &.{ "open", "passwordinput", "OnCode", "-1" } }, 30, .{});
    try stage.start("Code?\\_w[10]\\![lock,balloonrepaint,manual]", false, 30);
    try playTo(&stage, &ui, 30);
    const editor_id = ui.view.frames[1].bitmap_id;
    const key: t.Input = .{ .kind = .key, .vk = 'A' };
    _ = try Desktop.update(&ui, key);
    var queued = (bridge.next() orelse return error.MissingMove).input;
    queued.memory.deinit();
    queued = (bridge.next() orelse return error.MissingLeave).input;
    queued.memory.deinit();
    queued = (bridge.next() orelse return error.MissingKey).input;
    defer queued.memory.deinit();
    try testing.expectEqual(stage.prompt.serial, queued.value.editor_serial);
    try playTo(&stage, &ui, 40);
    stage.prompt.closeInput(gpa, "OnCode");
    try stage.start("behind", false, 50);
    try playTo(&stage, &ui, 50);
    try testing.expectEqual(editor_id, ui.view.frames[1].bitmap_id);
    _ = try Desktop.update(&ui, key);
    _ = try Desktop.update(&ui, .{ .kind = .text, .text = "a" });
    try testing.expectEqual(0, bridge.jobs.len);
    try stage.start("\\![unlock,balloonrepaint]new", false, 60);
    try playTo(&stage, &ui, 60);
    _ = try Desktop.update(&ui, key);
    var fresh = (bridge.next() orelse return error.MissingKey).input;
    defer fresh.memory.deinit();
    try testing.expectEqual(0, fresh.value.editor_serial);
}

test "captured pointer paths preserve scaled outside coordinates and distinct turns without moving a touch target" {
    const gpa = std.testing.allocator;
    var slots: [12]relay.Job = undefined;
    var bridge: relay.Bridge = .{ .io = std.testing.io, .gpa = gpa, .config = undefined, .jobs = .initBuffer(&slots) };
    defer bridge.deinit();
    defer bridge.finish();
    const pack: t.Pack = .{ .name = "Test", .path = "" };
    var pixels = [_]@import("surface/model.zig").Pixel{.{ .r = 0, .g = 0, .b = 0, .a = 255 }};
    var frames = [_]t.Frame{.{ .id = .{ .scope = 2 }, .bitmap = .{ .width = 1, .height = 1, .pixels = &pixels } }};
    var metadata: @import("surface.zig").Metadata = .{ .width = 2, .height = 2, .left = -3, .scope = 2 };
    defer metadata.options.deinit(gpa);
    var desktop: Desktop = .{
        .bridge = &bridge,
        .layout = .{ .bridge = &bridge },
        .pack = pack,
        .canvas = .init(gpa),
        .current = .{ .memory = .init(gpa), .scene = .{ .actors = &.{}, .shell = "", .balloon = "" }, .shell = pack, .balloon = pack, .generation = 1 },
        .view = .{ .frames = &frames, .sizes = &.{}, .hits = &.{.{ .metadata = &metadata }} },
    };
    defer desktop.press_name.deinit(gpa);
    defer desktop.pointer.deinit(gpa);
    defer desktop.canvas.deinit();
    defer desktop.current.?.memory.deinit();
    const id = frames[0].id;
    const down = try Desktop.update(&desktop, .{ .kind = .down, .window = id, .touch = true });
    try std.testing.expect(!down.draggable);
    _ = try Desktop.update(&desktop, .{ .kind = .move, .window = id, .touch = true, .point = .{ .x = -5 } });
    _ = try Desktop.update(&desktop, .{ .kind = .move, .window = id, .touch = true, .point = .{ .x = -5, .y = 6 } });
    _ = try Desktop.update(&desktop, .{ .kind = .up, .window = id, .touch = true, .point = .{ .x = -4, .y = 6 } });
    for ([_]i32{ -3, -13, -13, -11 }, [_]i32{ 0, 0, 12, 12 }, 0..) |x, y, i| {
        var posted = (bridge.next() orelse return error.MissingGesture).input;
        defer posted.memory.deinit();
        try std.testing.expectEqual(t.Point{ .x = x, .y = y }, posted.value.hit.point);
        try std.testing.expectEqual(2, posted.value.hit.scope);
        if (i == 3) try std.testing.expect(posted.value.moved);
    }

    // A one-pixel slip off a nodrag region has no gesture samples. Keep
    // the release and its scaled coordinates, but do not turn it into a click.
    metadata.layout.base = &.{.{ .id = 0, .name = "Arm", .shape = .{ .rect = .{ .left = -3, .top = 0, .right = -1, .bottom = 2 } } }};
    try metadata.options.put(gpa, .{ .scope = 2, .id = 0, .kind = .nodrag }, "Arm");
    _ = try Desktop.update(&desktop, .{ .kind = .down, .window = id, .touch = true });
    _ = try Desktop.update(&desktop, .{ .kind = .up, .window = id, .touch = true, .point = .{ .x = -1 } });
    var press = (bridge.next() orelse return error.MissingDown).input;
    defer press.memory.deinit();
    try std.testing.expect(press.value.hit.region.nodrag);
    var release = (bridge.next() orelse return error.MissingUp).input;
    defer release.memory.deinit();
    try std.testing.expectEqual(.up, release.value.input.kind);
    try std.testing.expect(release.value.input.touch and release.value.moved);
    try std.testing.expectEqual(.shell, release.value.hit.part);
    try std.testing.expectEqual(2, release.value.hit.scope);
    try std.testing.expectEqualStrings("Arm", release.value.hit.region.name);
    try std.testing.expectEqual(-5, release.value.hit.point.x);
}
