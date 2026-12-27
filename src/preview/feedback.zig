//! A target serial follows a gesture to the interpreter and back. The desktop
//! never waits on SHIORI, and never reuses a response after leaving a target.
const std = @import("std");
const t = @import("../live_types.zig");
const pointer = @import("../surface/pointer.zig");
const Loader = @import("../surface.zig").Loader;
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const Shape = pointer.Shape;
const Arena = std.heap.ArenaAllocator;

pub const Cursor = struct {
    shape: Shape = .arrow,
    file: Bytes = "",
};

pub const Display = struct {
    window: t.WindowId,
    cursor: Cursor = .{},
    tip: [:0]const u8 = "",
    tip_changed: bool = true,
    stationary: bool = false,
};

fn cursorRole(editor: @FieldType(t.Hit, "editor"), link: bool, name: Bytes) Shape {
    return switch (editor) {
        .field => .text,
        .ok, .cancel, .slider => .finger,
        .none => if (link or name.len != 0) .finger else .arrow,
    };
}

pub const Feedback = struct {
    memory: Arena,
    id: u64,
    tip: [:0]const u8 = "",
    up: Cursor = .{},
    down: Cursor = .{},
    right: Cursor = .{ .shape = .finger },
    hover: Cursor = .{},
    wheel: Cursor = .{},
    wait: Cursor = .{ .shape = .wait },

    pub fn create(io: std.Io, gpa: Allocator, stage: anytype, hit: t.Hit, id: u64, tip: Bytes) !Feedback {
        var result: Feedback = .{ .memory = .init(gpa), .id = id };
        errdefer result.memory.deinit();
        const a = result.memory.allocator();
        if (tip.len != 0 and tip.len <= 65536 and std.mem.findScalar(u8, tip, 0) == null and std.unicode.utf8ValidateSlice(tip))
            result.tip = try a.dupeSentinel(u8, tip, 0);
        const state = stage.pointerState();
        const speech = hit.part == .balloon;
        var scratch = Arena.init(gpa);
        defer scratch.deinit();
        var files: Files = .{
            .io = io,
            .scratch = scratch.allocator(),
            .arena = a,
            .paths = .{ stage.info.shell.path, stage.g.master, stage.info.balloon.path },
        };
        defer files.close();
        const name = hit.region.name;
        const bust = !speech and std.ascii.eqlIgnoreCase(name, "Bust");
        const normal: Shape = if (bust) .hand else cursorRole(hit.editor, hit.label != null, name);
        const pressed: Shape = if (bust) .grip else normal;
        result.wait = try files.default(state, speech, .wait);
        if (speech or name.len == 0) {
            result.up = try files.default(state, speech, normal);
            result.down = result.up;
            result.right = result.up;
            result.hover = result.up;
            result.wheel = result.up;
            return result;
        }
        // SERIKO gives each collision action its own default, not the last
        // cursor displayed. Cache shared role files just for this target.
        var defaults = std.EnumArray(Shape, ?Cursor).initFill(null);
        inline for (.{ .mouseup, .mousedown, .mouserightdown, .mousehover, .mousewheel }, .{ "up", "down", "right", "hover", "wheel" }, .{ normal, pressed, Shape.finger, Shape.arrow, Shape.arrow }) |kind, field, role| {
            const path = state.lookup(hit.scope, kind, name) orelse "";
            if (path.len != 0) {
                @field(result, field) = try files.resolve(path, role, false);
            } else {
                const cached = defaults.getPtr(role);
                if (cached.* == null) cached.* = try files.default(state, false, role);
                @field(result, field) = cached.*.?;
            }
        }
        return result;
    }
};

// File access stays on the interpreter side. Reuse the Shell loader’s folded,
// no-follow directory walk; never pass an untrusted pathname to a native API.
const Files = struct {
    io: std.Io,
    scratch: Allocator,
    arena: Allocator,
    paths: [3]Bytes,
    loaders: [3]?Loader = @splat(null),
    attempted: [3]bool = @splat(false),

    fn close(self: *Files) void {
        for (&self.loaders) |*slot| if (slot.*) |*loader| loader.close();
    }

    fn default(self: *Files, state: *const pointer.State, speech: bool, shape: Shape) !Cursor {
        return self.resolve(state.cursor(speech, shape), shape, speech and state.fromBalloon(shape));
    }

    fn resolve(self: *Files, path: Bytes, fallback: Shape, balloon: bool) !Cursor {
        if (pointer.system(path)) |shape| return .{ .shape = shape };
        const order = if (balloon) [_]usize{ 2, 0, 1 } else [_]usize{ 0, 1, 2 };
        for (order) |i| {
            if ((!balloon and i == 2) or self.paths[i].len == 0) continue;
            if (!self.attempted[i]) {
                self.attempted[i] = true;
                self.loaders[i] = Loader.open(self.io, self.scratch, self.paths[i]) catch null;
            }
            const loader = if (self.loaders[i]) |*l| l else continue;
            const data = loader.cursor(path) catch continue;
            if (!std.mem.startsWith(u8, data, "\x00\x00\x02\x00") and
                !(data.len >= 12 and std.mem.eql(u8, data[0..4], "RIFF") and std.mem.eql(u8, data[8..12], "ACON"))) continue;
            return .{ .shape = fallback, .file = try self.arena.dupe(u8, data) };
        }
        return .{ .shape = fallback };
    }
};

pub const Tracker = struct {
    serial: u64 = 0,
    window: ?t.WindowId = null,
    point: t.Point = .{},
    name: std.ArrayList(u8) = .empty,
    label: ?u32 = null,
    link_revision: u64 = 0,
    choice_revision: u64 = 0,
    editor: @FieldType(t.Hit, "editor") = .none,
    editor_serial: u64 = 0,
    button: ?u8 = null,
    reply: ?Feedback = null,
    due: u64 = 0,
    phase: enum { normal, down, right, hover, wheel, wait } = .normal,
    wheel: bool = false,
    invalidate: bool = false,

    pub fn sync(self: *Tracker, old: *const @import("../relay.zig").Snapshot, next: *const @import("../relay.zig").Snapshot) void {
        const page_changed = old.generation != next.generation or (old.scene.balloon_locked and !next.scene.balloon_locked);
        if (old.scene.shell_revision != next.scene.shell_revision or old.pointer_version != next.pointer_version or
            (self.label != null and page_changed)) self.invalidate = true;
    }

    pub fn deinit(self: *Tracker, gpa: Allocator) void {
        self.name.deinit(gpa);
        self.discard();
    }

    fn discard(self: *Tracker) void {
        if (self.reply) |*reply| reply.memory.deinit();
        self.reply = null;
    }

    pub fn changedTarget(self: *const Tracker, hit: t.Hit) bool {
        return self.invalidate or hit.part == .empty or self.label != hit.label or
            self.editor != hit.editor or self.editor_serial != hit.editor_serial or
            (hit.label != null and (self.link_revision != hit.link_revision or self.choice_revision != hit.choice_revision)) or
            !std.mem.eql(u8, self.name.items, hit.region.name);
    }

    pub fn observe(self: *Tracker, gpa: Allocator, input: t.Input, hit: t.Hit, now: u64, result: *t.Update) !u64 {
        switch (input.kind) {
            .tick, .move, .down, .up, .wheel, .double_click, .drag_start, .drag_end, .leave, .focus_lost => {},
            else => return 0,
        }
        if (hit.part == .empty) {
            const old = self.window orelse return 0;
            if (!std.meta.eql(old, input.window) and input.kind == .leave) return 0;
            self.discard();
            self.window = null;
            self.button = null;
            result.feedback = .{ .window = old };
            return 0;
        }
        const changed = self.window == null or !std.meta.eql(self.window.?, input.window) or self.changedTarget(hit);
        self.invalidate = false;
        if (changed) {
            if (self.window) |old| if (!std.meta.eql(old, input.window)) {
                result.clear_pointer = old;
                self.button = null;
            };
            self.name.clearRetainingCapacity();
            try self.name.appendSlice(gpa, hit.region.name);
            self.serial +%= 1;
            self.window = input.window;
            self.label = hit.label;
            self.link_revision = hit.link_revision;
            self.choice_revision = hit.choice_revision;
            self.editor = hit.editor;
            self.editor_serial = hit.editor_serial;
            self.discard();
        }
        self.point = input.point;
        self.due = now +| 500;
        self.wheel = input.kind == .wheel;
        switch (input.kind) {
            .down, .drag_start => self.button = input.button,
            .up, .drag_end, .double_click => self.button = null,
            else => {},
        }
        self.show(now, false, changed, result);
        return self.serial;
    }

    pub fn tick(self: *Tracker, incoming: ?Feedback, now: u64, busy: bool, result: *t.Update) void {
        var refresh = false;
        if (incoming) |packet| {
            if (self.window != null and self.serial == packet.id) {
                self.discard();
                self.reply = packet;
                refresh = true;
            } else {
                var retired = packet.memory;
                retired.deinit();
            }
        }
        if (self.window != null) self.show(now, busy, refresh, result);
    }

    fn show(self: *Tracker, now: u64, busy: bool, refresh: bool, result: *t.Update) void {
        const phase: @FieldType(Tracker, "phase") = if (busy) .wait else if (self.button) |b| (if (b == 1) .right else .down) else if (now >= self.due) .hover else if (self.wheel) .wheel else .normal;
        if (!refresh and phase == self.phase) return;
        self.phase = phase;
        var display: Display = .{ .window = self.window.?, .tip_changed = refresh, .stationary = phase == .hover };
        if (self.reply) |*f| {
            display.tip = f.tip;
            display.cursor = switch (phase) {
                .normal => f.up,
                .down => f.down,
                .right => f.right,
                .hover => f.hover,
                .wheel => f.wheel,
                .wait => f.wait,
            };
        } else display.cursor.shape = if (busy) .wait else cursorRole(self.editor, self.label != null, self.name.items);
        result.feedback = display;
    }
};

test "pointer feedback forgets retired tips immediately and ignores delayed replies" {
    const a = std.testing.allocator;
    var tracker: Tracker = .{};
    defer tracker.deinit(a);
    const input = t.Input{ .kind = .move };
    var result = t.Update{};
    const hit = t.Hit{ .part = .shell, .region = .{ .name = "Head" } };
    const id = try tracker.observe(a, input, hit, 10, &result);
    var reply: Feedback = .{ .memory = .init(a), .id = id, .tip = "\\e", .up = .{ .shape = .hand }, .down = .{ .shape = .grip }, .hover = .{ .shape = .help } };
    result = .{};
    tracker.tick(reply, 50, false, &result);
    try std.testing.expectEqualStrings("\\e", result.feedback.?.tip);
    try std.testing.expect(result.feedback.?.cursor.shape == .hand);
    result = .{};
    tracker.tick(null, 550, false, &result);
    try std.testing.expect(result.feedback.?.cursor.shape == .help);
    result = .{};
    _ = try tracker.observe(a, .{ .kind = .down }, hit, 560, &result);
    try std.testing.expect(result.feedback.?.cursor.shape == .grip);
    result = .{};
    _ = try tracker.observe(a, .{ .kind = .leave }, .{}, 600, &result);
    try std.testing.expect(result.feedback.?.tip.len == 0 and result.feedback.?.cursor.shape == .arrow);
    result = .{};
    const next = try tracker.observe(a, input, hit, 610, &result);
    try std.testing.expect(next != id);
    result = .{};
    reply.memory = .init(a);
    reply.tip = try reply.memory.allocator().dupeSentinel(u8, "old", 0);
    tracker.tick(reply, 620, false, &result);
    try std.testing.expect(result.feedback == null);
}
