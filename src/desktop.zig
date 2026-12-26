//! Presentation and input run on the main thread of each resident Ghost.
//! The interpreter publishes immutable frames of conversation state, not OS
//! callbacks. The native toolkit owns popup interaction, never the canvas.
const std = @import("std");
const t = @import("live_types.zig");
const relay = @import("relay.zig");
const scene = @import("scene.zig");
const menu = @import("menu.zig");
const ghost = @import("ghost.zig");
const Arena = std.heap.ArenaAllocator;
const platform = switch (@import("builtin").os.tag) {
    .linux => @import("preview_linux.zig"),
    .windows => @import("preview_windows.zig"),
    else => void,
};

pub fn run(bridge: *relay.Bridge, g: *const ghost.Ghost) !void {
    if (platform == void) return error.UnsupportedPlatform;
    const title = try std.fmt.allocPrint(bridge.gpa, "YASSP · {s}", .{g.name});
    defer bridge.gpa.free(title);
    var ui: Desktop = .{
        .bridge = bridge,
        .pack = .{ .path = g.root, .name = g.name, .sakura = g.sakura, .kero = g.kero },
        .canvas = .init(bridge.gpa),
        .renderer = .{ .engine = @import("gpu.zig").Engine.desktop() },
    };
    defer ui.canvas.deinit();
    defer ui.renderer.deinit(bridge.gpa);
    defer ui.press_name.deinit(bridge.gpa);
    defer if (ui.current) |*data| data.memory.deinit();
    try platform.live(bridge.io, bridge.gpa, .{
        .context = &ui,
        .title = title,
        .update = Desktop.update,
        .command = Desktop.command,
        .ended = &bridge.ended,
        .presented = &bridge.presented,
    });
}

const Desktop = struct {
    bridge: *relay.Bridge,
    pack: t.Pack,
    renderer: scene.Renderer = .{},
    canvas: Arena,
    current: ?relay.Snapshot = null,
    view: scene.View = undefined,
    screen: t.Point = .{},
    hwnd: usize = 0,
    offscreen: bool = false,
    press: ?struct { hit: t.Hit, point: t.Point, button: u8, generation: u64, moved: bool = false } = null,
    press_name: std.ArrayList(u8) = .empty,
    hover: ?struct { scope: u32, index: u32 } = null,
    scroll: ?struct { scope: u32, first: u32 } = null,

    fn command(context: *anyopaque, cmd: t.Control) !void {
        const self: *Desktop = @ptrCast(@alignCast(context));
        if (cmd.kind == .settings) {
            self.bridge.open_settings.store(true, .release);
        } else try self.bridge.post(.{ .input = .{ .kind = .tick }, .control = cmd });
    }

    fn options(self: *const Desktop, scope: u32) menu.Options {
        const data = &self.current.?;
        return .{
            .scope = scope,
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

    fn redraw(self: *Desktop) !void {
        _ = self.canvas.reset(.{ .retain_with_limit = 2 * 1024 * 1024 });
        const a = self.canvas.allocator();
        var state = self.current.?.scene;
        if (self.hover != null or self.scroll != null) {
            const actors = try a.dupe(t.Actor, state.actors);
            for (actors) |*actor| {
                if (self.hover) |h| if (h.scope == actor.scope and h.index < actor.links.len) {
                    actor.selected = h.index;
                };
                if (self.scroll) |s| if (s.scope == actor.scope) {
                    actor.scroll = s.first;
                };
            }
            state.actors = actors;
        }
        self.view = try self.renderer.draw(self.bridge.io, self.bridge.gpa, a, state);
    }

    fn sync(self: *Desktop, result: *t.Update) !void {
        const data = self.bridge.take() orelse return;
        if (self.current) |*old| {
            if (old.generation != data.generation) {
                self.hover = null;
                self.scroll = null;
            }
            if (old.topmost != data.topmost) result.topmost = data.topmost;
            old.memory.deinit();
        } else if (data.topmost) result.topmost = true;
        self.current = data;
        try self.redraw();
        result.reset_position = data.reset;
        result.frame = self.view.frame;
        if (data.popup) |opening| {
            result.popup = .{ .point = opening.point, .options = self.options(opening.scope) };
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
            if ((input.screen.x > 0 and !std.meta.eql(input.screen, self.screen)) or
                (input.hwnd != 0 and input.hwnd != self.hwnd) or input.offscreen != self.offscreen)
            {
                if (input.screen.x > 0) self.screen = input.screen;
                if (input.hwnd != 0) self.hwnd = input.hwnd;
                self.offscreen = input.offscreen;
                try bridge.post(.{ .input = input });
            }
            try self.sync(&result);
        }
        const data = if (self.current) |*s| s else return if (bridge.ended.isSet()) .{ .done = true } else error.MissingDesktopFrame;
        result.text_input = data.input;
        if (input.kind == .tick) return result;
        if (input.kind == .key and input.ctrl and (input.vk == 188 or std.mem.eql(u8, input.key, ","))) {
            bridge.open_settings.store(true, .release);
            return result;
        }
        var hit: t.Hit = switch (input.kind) {
            .down, .up, .move, .double_click, .wheel, .drag_start, .drag_end => self.view.hit(input.point),
            else => .{},
        };
        var moved = false;
        if (input.kind == .down) {
            self.press_name.clearRetainingCapacity();
            try self.press_name.appendSlice(bridge.gpa, hit.region.name);
            self.press = .{ .hit = hit, .point = input.point, .button = input.button, .generation = data.generation };
            self.press.?.hit.region.name = self.press_name.items;
        } else if (input.kind == .drag_start or input.kind == .focus_lost or input.kind == .double_click) {
            self.press = null;
        } else if (input.kind == .move or input.kind == .up) {
            if (self.press) |*press| {
                const dx = @as(i64, input.point.x) - press.point.x;
                const dy = @as(i64, input.point.y) - press.point.y;
                press.moved = press.moved or @abs(dx) >= 4 or @abs(dy) >= 4;
                if (input.kind == .up and input.button == press.button) {
                    moved = press.moved or hit.part != press.hit.part or hit.scope != press.hit.scope or
                        hit.label != press.hit.label or (hit.part == .balloon and press.generation != data.generation);
                    if (hit.part == .empty and press.hit.region.nodrag) {
                        hit = press.hit;
                        hit.point.x +|= input.point.x -| press.point.x;
                        hit.point.y +|= input.point.y -| press.point.y;
                    }
                    hit.region.nocontextmenu = press.hit.region.nocontextmenu;
                    self.press = null;
                }
            }
        }
        result.draggable = hit.part != .empty and hit.label == null and !hit.region.nodrag and !data.input;
        result.pointer = hit.label != null or hit.region.name.len != 0;
        try bridge.post(.{ .input = input, .hit = hit, .moved = moved, .generation = data.generation });
        if (input.kind == .move or input.kind == .leave) {
            const old = self.hover;
            self.hover = if (hit.label) |index| .{ .scope = hit.scope, .index = index } else null;
            if (!std.meta.eql(old, self.hover)) {
                try self.redraw();
                result.frame = self.view.frame;
            }
        } else if (input.kind == .wheel and hit.part == .balloon) {
            for (self.view.sizes) |size| {
                if (size.scope != hit.scope or size.lines <= size.visible) continue;
                const first: u32 = @intCast(std.math.clamp(@as(i64, size.first) - input.wheel, 0, size.lines - size.visible));
                self.scroll = .{ .scope = hit.scope, .first = first };
                try self.redraw();
                result.frame = self.view.frame;
                break;
            }
        }
        return result;
    }
};
