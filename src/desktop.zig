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

pub fn run(bridge: *relay.Bridge, g: *const ghost.Ghost) !void {
    if (Native == void) return error.UnsupportedPlatform;
    const title = try std.fmt.allocPrint(bridge.gpa, "YASSP · {s}", .{g.name});
    defer bridge.gpa.free(title);
    var ui: Desktop = .{
        .bridge = bridge,
        .layout = .{ .bridge = bridge },
        .pack = .{ .path = g.root, .name = g.name, .sakura = g.sakura, .kero = g.kero },
        .canvas = .init(bridge.gpa),
        .renderer = .{ .engine = @import("gpu.zig").Engine.desktop() },
    };
    defer ui.canvas.deinit();
    defer ui.renderer.deinit(bridge.gpa);
    defer ui.press_name.deinit(bridge.gpa);
    defer ui.sound_windows.deinit();
    defer if (ui.current) |*data| data.memory.deinit();
    try Native.preview.live(bridge.io, bridge.gpa, .{
        .context = &ui,
        .title = title,
        .update = Desktop.update,
        .acknowledge = Desktop.didPresent,
        .command = Desktop.command,
        .ended = &bridge.ended,
        .presented = &bridge.presented,
    });
}

test "first frame shell recovery delivers the script minimize exactly once" {
    const testing = std.testing;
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
    const testing = std.testing;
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
    for ([_]u64{ 3, 4, 4, 4 }, 0..) |serial, i| {
        ui.view = .{ .frames = &frames, .sizes = &.{}, .hits = &.{.{
            .balloon_width = 1,
            .balloon_height = 1,
            .editor_height = 1,
            .editor_serial = serial,
            .buttons = .{ .ok = .{ .left = 0, .top = 0, .right = 1, .bottom = 1 } },
        }} };
        _ = try Desktop.update(&ui, .{ .kind = if (i % 2 == 0) .down else .up, .window = window });
        var job = bridge.next().?.input;
        defer job.memory.deinit();
        if (i % 2 == 1) {
            try testing.expectEqual(.ok, job.value.hit.editor);
            try testing.expectEqual(i == 1, job.value.moved);
        }
    }
}
fn overlappingShells(frames: []const t.Frame) bool {
    for (frames, 0..) |frame, i| {
        if (frame.id.part != .shell) continue;
        const image = frame.bitmap orelse continue;
        for (frames[0..i]) |other| {
            if (other.id.part != .shell) continue;
            const peer = other.bitmap orelse continue;
            const dx = @as(i64, other.position.x) - frame.position.x;
            const dy = @as(i64, other.position.y) - frame.position.y;
            if (dx < image.width and -dx < peer.width and dy < image.height and -dy < peer.height) return true;
        }
    }
    return false;
}

test "clock overlap excludes balloons, touching edges and hidden Shells" {
    var frames = [_]t.Frame{
        .{ .id = .{}, .bitmap = .{ .width = 20, .height = 10, .pixels = &.{} }, .position = .{ .x = -10 } },
        .{ .id = .{ .part = .balloon }, .bitmap = .{ .width = 20, .height = 20, .pixels = &.{} } },
        .{ .id = .{ .scope = 42 }, .bitmap = .{ .width = 20, .height = 10, .pixels = &.{} }, .position = .{ .x = 10 } },
    };
    try std.testing.expect(!overlappingShells(&frames));
    frames[2].position.x = 9;
    try std.testing.expect(overlappingShells(&frames));
    frames[2].bitmap = null;
    try std.testing.expect(!overlappingShells(&frames));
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
    try std.testing.expect(!ui.overlapping);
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
    defer if (ui.current) |*data| data.memory.deinit();
    const tick: t.Input = .{ .kind = .tick, .area = .{ .w = 800, .h = 600 } };
    const window: t.WindowId = .{ .part = .balloon };
    try stage.start("\\q[Choose,OnA]\\1\\q[Other,OnB]\\w1\\c\\w1\\0\\c\\q[Choose,OnNew]", false, 0);
    _ = try stage.player.step(0);
    stage.updateSpeech(0, false);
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
        stage.updateSpeech(now, effect != null and effect.? == .finished);
        try stage.publish(&.{}, null, 0, &.{});
        _ = try Desktop.update(&ui, tick);
        try std.testing.expectEqual(now == 50, ui.hover != null);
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

const empty_view: scene.View = .{ .frames = &.{}, .sizes = &.{}, .hits = &.{} };

const Desktop = struct {
    bridge: *relay.Bridge,
    pack: t.Pack,
    renderer: scene.Renderer = .{},
    canvas: Arena,
    current: ?relay.Snapshot = null,
    view: scene.View = empty_view,
    layout: Layout,
    screen: t.Point = .{},
    handles: [t.max_scopes]t.WindowHandles = undefined,
    handle_count: usize = 0,
    offscreen: bool = false,
    overlapping: bool = false,
    press: ?struct { window: t.WindowId, hit: t.Hit, point: t.Point, button: u8, generation: u64, moved: bool = false } = null,
    press_name: std.ArrayList(u8) = .empty,
    sound_windows: @import("sound/windows_ui.zig") = .{},
    hover: ?struct { scope: u32, index: u32, revision: u64 } = null,
    scroll: ?struct { scope: u32, first: u32 } = null,

    fn didPresent(context: *anyopaque) void {
        const self: *Desktop = @ptrCast(@alignCast(context));
        self.layout.didPresent();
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
            .io = self.bridge.io,
            .skin_master = if (opening.ghost_menu) data.scene.master else null,
            .ghost = self.pack,
            .shell = data.shell,
            .balloon = data.balloon,
            .ghosts = data.ghosts,
            .shells = data.shells,
            .balloons = data.balloons,
            .dress = data.dress,
            .resources = data.resources,
            .shell_scale = data.scene.shell_scale,
            .balloon_scale = data.scene.balloon_scale,
            .topmost = data.topmost,
        };
    }

    fn paint(self: *Desktop) !void {
        // Frame slices belong to canvas. A failed first render may recurse
        // into sync() to recover the Shell before another draw succeeds.
        self.view = empty_view;
        _ = self.canvas.reset(.{ .retain_with_limit = 2 * 1024 * 1024 });
        const a = self.canvas.allocator();
        var state = self.current.?.scene;
        var scratch: [t.max_scopes]t.Actor = undefined;
        const actors = scratch[0..state.actors.len];
        var adjusted = false;
        for (state.actors, 0..) |*source, i| {
            const side = self.layout.side(source.scope);
            if (self.hover) |h| {
                if (h.scope == source.scope and h.revision != source.link_revision) self.hover = null;
            }
            const hover = if (self.hover) |h| h.scope == source.scope and h.index < source.links.len else false;
            const scroll = if (self.scroll) |s| s.scope == source.scope else false;
            if (!hover and !scroll and side == null) continue;
            if (!adjusted) {
                @memcpy(actors, state.actors);
                adjusted = true;
            }
            if (hover) actors[i].selected = self.hover.?.index;
            if (scroll) actors[i].scroll = self.scroll.?.first;
            actors[i].balloon_right = side;
        }
        if (adjusted) state.actors = actors;
        self.view = try self.renderer.draw(self.bridge.io, self.bridge.gpa, a, state);
    }

    fn present(self: *Desktop, result: *t.Update) !void {
        if (self.layout.changedSide(self.view.frames)) {
            // The opposite side can have its own text rectangle and links.
            // Only a side transition needs new pixels during a drag or tween.
            try self.paint();
            self.layout.reflow(self.view.frames);
            result.repaint = true;
        }
        for (self.current.?.scene.actors, 0..) |*actor, i| {
            const right = self.layout.side(actor.scope);
            self.bridge.balloon_sides[i].store(if (right) |r| if (r) .right else .left else .auto, .monotonic);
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
        const new_handles = self.changedHandles(input.handles);
        const overlapping = self.current != null and input.can_position and overlappingShells(self.view.frames);
        if (new_handles or (input.screen.x > 0 and !std.meta.eql(input.screen, self.screen)) or input.offscreen != self.offscreen or overlapping != self.overlapping or input.idle_ms != null) {
            var status = input;
            status.overlapping = overlapping;
            self.overlapping = overlapping;
            status.monitors = null; // never send a native callback to the VM
            if (new_handles) {
                self.handle_count = input.handles.len;
                @memcpy(self.handles[0..self.handle_count], input.handles);
            } else status.handles = &.{};
            if (input.screen.x > 0) self.screen = input.screen;
            self.offscreen = input.offscreen;
            try self.bridge.post(.{ .input = status });
        }
        const data = self.bridge.take() orelse {
            const current = if (self.current) |*s| s else return;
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
        if (self.current) |*old| {
            if (old.generation != data.generation) {
                self.hover = null;
                self.scroll = null;
            }
            if (old.topmost != data.topmost) result.topmost = data.topmost;
            if (old.show_taskbar != data.show_taskbar) result.show_taskbar = data.show_taskbar;
            old.memory.deinit();
        } else {
            if (data.topmost) result.topmost = true;
            if (data.show_taskbar) result.show_taskbar = true;
        }
        self.current = data;
        // A recovery snapshot supplies fresh artwork, not a second copy of
        // the one-shot command already consumed by this display tick.
        result.minimize = result.minimize or data.minimize;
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
        if (data.popup) |opening| {
            result.popup = .{ .point = opening.point, .options = self.options() };
        }
    }

    fn update(context: *anyopaque, input: t.Input) !t.Update {
        const self: *Desktop = @ptrCast(@alignCast(context));
        const bridge = self.bridge;
        if (bridge.ended.isSet()) return .{ .done = true };
        var result: t.Update = .{};
        if (input.kind == .tick) {
            if (bridge.activate.isSet()) {
                bridge.activate.reset();
                result.activate = true;
            }
            self.sound_windows.tick(&bridge.sound, bridge.io, &bridge.wake, self.pack.name);
            try self.sync(input, &result);
        }
        const data = if (self.current) |*s| s else return if (bridge.ended.isSet()) .{ .done = true } else error.MissingDesktopFrame;
        result.text_input = data.input;
        if (input.kind == .tick) return result;
        if (input.kind == .reposition) {
            const frames = self.view.frames;
            if (self.layout.reposition(frames, input.window, input.point, input.area, relay.time(bridge.io)))
                try self.present(&result);
            return result;
        }
        if (@import("interaction.zig").shortcut(&input)) |cmd| {
            if (input.repeat == 1) try command(context, cmd);
            return result;
        }
        var hit: t.Hit = switch (input.kind) {
            .down, .up, .move, .double_click, .wheel, .drag_start, .drag_end => self.view.hit(input.window, input.point),
            else => .{},
        };
        // An unpaired release (e.g. after focus loss) cannot accept a draft.
        var moved = input.kind == .up and hit.editor != .none;
        if (input.kind == .down) {
            self.press_name.clearRetainingCapacity();
            try self.press_name.appendSlice(bridge.gpa, hit.region.name);
            self.press = .{ .window = input.window, .hit = hit, .point = input.point, .button = input.button, .generation = data.generation };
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
        } else if (input.kind == .move or input.kind == .up) {
            if (self.press) |*press| {
                const dx = @as(i64, input.point.x) - press.point.x;
                const dy = @as(i64, input.point.y) - press.point.y;
                press.moved = press.moved or @abs(dx) >= 4 or @abs(dy) >= 4;
                if (input.kind == .up and input.button == press.button) {
                    moved = press.moved or hit.part != press.hit.part or hit.scope != press.hit.scope or
                        hit.label != press.hit.label or hit.link_revision != press.hit.link_revision or
                        hit.editor != press.hit.editor or hit.editor_serial != press.hit.editor_serial or
                        (hit.part == .balloon and press.generation != data.generation);
                    if (hit.part == .empty and press.hit.region.nodrag and std.meta.eql(press.window, input.window)) {
                        hit = press.hit;
                        hit.point = self.view.local(input.window, input.point) orelse hit.point;
                    }
                    hit.region.nocontextmenu = press.hit.region.nocontextmenu;
                    self.press = null;
                }
            }
        }
        result.draggable = hit.part != .empty and hit.label == null and !hit.region.nodrag and !data.input;
        if (result.draggable) {
            for (self.view.frames) |*frame| if (std.meta.eql(frame.id, input.window)) {
                result.draggable = !frame.locked;
                break;
            };
        }
        result.pointer = hit.label != null or hit.region.name.len != 0 or hit.editor == .ok or hit.editor == .cancel;
        try bridge.post(.{ .input = input, .hit = hit, .moved = moved, .generation = data.generation });
        if (input.kind == .move or input.kind == .leave) {
            const old = self.hover;
            self.hover = if (hit.label) |index| .{ .scope = hit.scope, .index = index, .revision = hit.link_revision } else null;
            if (!std.meta.eql(old, self.hover)) {
                try self.redraw(&result, false, false);
            }
        } else if (input.kind == .wheel and hit.part == .balloon) {
            for (self.view.sizes) |size| {
                if (size.scope != hit.scope or size.lines <= size.visible) continue;
                const first: u32 = @intCast(std.math.clamp(@as(i64, size.first) - input.wheel, 0, size.lines - size.visible));
                self.scroll = .{ .scope = hit.scope, .first = first };
                try self.redraw(&result, false, false);
                break;
            }
        }
        return result;
    }
};
