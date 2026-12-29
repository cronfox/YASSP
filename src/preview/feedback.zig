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
    fallback_file: Bytes = "",

    // The native decoder can still reject a structurally valid file. Keep
    // both candidates in the reply, followed by the stock shape.
    pub fn files(self: Cursor) [2]Bytes {
        return .{ self.file, self.fallback_file };
    }
};

pub const Display = struct {
    window: t.WindowId,
    cursor: Cursor = .{},
    tip: [:0]const u8 = "",
    tip_changed: bool = true,
    stationary: bool = false,
};

fn cursorRole(hit: t.Hit) Shape {
    return switch (hit.editor) {
        .field => .text,
        .ok, .cancel, .mode, .slider => .finger,
        .none => if (hit.label != null or hit.scroll_arrow != null or
            (hit.part == .shell and hit.region.name.len != 0)) .finger else .arrow,
    };
}

// SHIORI header values cannot contain physical line breaks. Decode only
// tooltip escapes when making the owned native string, never run a script.
fn tooltipText(a: Allocator, raw: Bytes) ![:0]const u8 {
    if (raw.len == 0 or raw.len > 65536 or std.mem.findScalar(u8, raw, 0) != null or !std.unicode.utf8ValidateSlice(raw)) return "";
    const out = try a.allocSentinel(u8, raw.len, 0);
    var src: usize = 0;
    var dst: usize = 0;
    while (src < raw.len) : (dst += 1) {
        const c = raw[src];
        src += 1;
        if (c == '\\' and src < raw.len and (raw[src] == 'n' or raw[src] == '\\')) {
            out[dst] = if (raw[src] == 'n') '\n' else '\\';
            src += 1;
        } else out[dst] = c;
    }
    out[dst] = 0;
    return out[0..dst :0];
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
        return init(io, gpa, stage.pointerState(), .{ stage.info.shell.path, stage.g.master, stage.info.balloon.path }, hit, id, tip);
    }

    fn init(io: std.Io, gpa: Allocator, state: *const pointer.State, paths: [3]Bytes, hit: t.Hit, id: u64, tip: Bytes) !Feedback {
        var result: Feedback = .{ .memory = .init(gpa), .id = id };
        errdefer result.memory.deinit();
        const a = result.memory.allocator();
        result.tip = try tooltipText(a, tip);
        const speech = hit.part == .balloon;
        var scratch = Arena.init(gpa);
        defer scratch.deinit();
        var files: Files = .{
            .io = io,
            .scratch = scratch.allocator(),
            .arena = a,
            .paths = paths,
        };
        defer files.close();
        const name = hit.region.name;
        const bust = !speech and std.ascii.eqlIgnoreCase(name, "Bust");
        const normal: Shape = if (bust) .hand else cursorRole(hit);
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
                @field(result, field) = try files.resolve(path, role);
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
        const sources = state.cursor(speech, shape);
        var primary: Bytes = "";
        if (sources.balloon) |path| {
            if (pointer.system(path)) |system| return .{ .shape = system };
            if (sources.local or !std.mem.eql(u8, path, sources.ghost orelse ""))
                primary = try self.file(path, sources.local);
        }
        const fallback = if (sources.ghost) |path| try self.resolve(path, sources.fallback) else Cursor{ .shape = sources.fallback };
        if (primary.len == 0) return fallback;
        return .{ .shape = fallback.shape, .file = primary, .fallback_file = fallback.file };
    }

    fn resolve(self: *Files, path: Bytes, fallback: Shape) !Cursor {
        if (pointer.system(path)) |shape| return .{ .shape = shape };
        return .{ .shape = fallback, .file = try self.file(path, false) };
    }

    fn file(self: *Files, path: Bytes, local: bool) !Bytes {
        const roots: []const usize = if (local) &.{2} else &.{ 0, 1 };
        for (roots) |i| {
            if (self.paths[i].len == 0) continue;
            if (!self.attempted[i]) {
                self.attempted[i] = true;
                var loader = Loader.open(self.io, self.scratch, self.paths[i]) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => continue,
                };
                loader.index_arena = self.scratch;
                loader.arena = self.arena;
                self.loaders[i] = loader;
            }
            const loader = if (self.loaders[i]) |*l| l else continue;
            const data = loader.cursor(path) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            if (validContainer(data)) return data;
            self.arena.free(data);
        }
        return "";
    }

    fn validContainer(data: Bytes) bool {
        if (std.mem.startsWith(u8, data, "RIFF")) {
            if (data.len < 20 or !std.mem.eql(u8, data[8..12], "ACON")) return false;
            const size = std.mem.readInt(u32, data[4..8], .little);
            return size >= 12 and size <= data.len - 8;
        }
        if (data.len < 22 or !std.mem.startsWith(u8, data, "\x00\x00\x02\x00")) return false;
        const count: usize = std.mem.readInt(u16, data[4..6], .little);
        const end = 6 + count * 16;
        if (count == 0 or end > data.len) return false;
        for (0..count) |i| {
            const entry = data[6 + i * 16 ..][0..16];
            const size = std.mem.readInt(u32, entry[8..12], .little);
            const offset = std.mem.readInt(u32, entry[12..16], .little);
            if (offset < end or offset > data.len or size == 0 or size > data.len - offset) return false;
        }
        return true;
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
    scroll_arrow: @FieldType(t.Hit, "scroll_arrow") = null,
    provisional: Shape = .arrow,
    busy: bool = false,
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
            self.scroll_arrow != hit.scroll_arrow or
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
            self.scroll_arrow = hit.scroll_arrow;
            self.provisional = pointer.stock(hit.part == .balloon, cursorRole(hit));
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
        self.show(now, changed, result);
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
        self.busy = busy;
        if (self.window != null) self.show(now, refresh, result);
    }

    fn show(self: *Tracker, now: u64, refresh: bool, result: *t.Update) void {
        const phase: @FieldType(Tracker, "phase") = if (self.busy) .wait else if (self.button) |b| (if (b == 1) .right else .down) else if (now >= self.due) .hover else if (self.wheel) .wheel else .normal;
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
        } else display.cursor.shape = if (self.busy) .wait else self.provisional;
        result.feedback = display;
    }
};

test "Balloon cursor files respect descriptor roots, native decode fallback and property reset" {
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = std.testing.io;
    const a = std.testing.allocator;
    var paths = Arena.init(a);
    defer paths.deinit();
    var roots: [3]Bytes = undefined;
    for ([_]Bytes{ "shell", "master", "balloon" }, &roots) |name, *root| {
        try tmp.dir.createDirPath(io, name);
        root.* = try tmp.dir.realPathFileAlloc(io, name, paths.allocator());
    }
    // Distinct one-pixel DIBs, including a same-name decoy outside the Balloon.
    const header = "\x00\x00\x02\x00\x01\x00\x01\x01\x00\x00\x00\x00\x00\x00\x30\x00\x00\x00\x16\x00\x00\x00" ++
        "\x28\x00\x00\x00\x01\x00\x00\x00\x02\x00\x00\x00\x01\x00\x20\x00" ++ @as([24]u8, @splat(0));
    const local = header ++ "\xff\x00\x00\xff\x00\x00\x00\x00";
    const ghost = header ++ "\x00\xff\x00\xff\x00\x00\x00\x00";
    const other = header ++ "\x00\x00\xff\xff\x00\x00\x00\x00";
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/Point.cur", .data = local });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/broken.cur", .data = header });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/invalid.ani", .data = "RIFF\x44\x00\x00\x00ACON" });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/point.cur", .data = other });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/missing.cur", .data = other });
    try tmp.dir.writeFile(io, .{ .sub_path = "master/missing.cur", .data = other });
    try tmp.dir.writeFile(io, .{ .sub_path = "master/ghost.cur", .data = ghost });

    var state: pointer.State = .{};
    defer state.deinit(a);
    state.bind(&.{}, pointer.descriptor("cursor,ghost.cur\nmousecursor.text,system:help\nmousecursor.wait,ghost.cur"));
    state.balloon(pointer.descriptor("mousecursor,point.CUR\nmousecursor.text,broken.cur\nmousecursor.wait,invalid.ani\nmousecursor.arrow,missing.cur"));
    var packet = try Feedback.init(io, a, &state, roots, .{ .part = .balloon, .label = 0 }, 1, "");
    defer packet.memory.deinit();
    try std.testing.expectEqualSlices(u8, local, packet.up.files()[0]);
    try std.testing.expectEqualSlices(u8, ghost, packet.up.files()[1]);
    try std.testing.expectEqual(.arrow, packet.up.shape);
    try std.testing.expectEqualSlices(u8, ghost, packet.wait.file);
    try std.testing.expectEqual(.wait, packet.wait.shape);

    var field = try Feedback.init(io, a, &state, roots, .{ .part = .balloon, .editor = .field }, 2, "");
    defer field.memory.deinit();
    try std.testing.expectEqual(.help, field.up.shape);
    try std.testing.expectEqual(0, field.up.file.len);
    var empty = try Feedback.init(io, a, &state, roots, .{ .part = .balloon }, 3, "");
    defer empty.memory.deinit();
    try std.testing.expectEqual(.arrow, empty.up.shape);
    try std.testing.expectEqual(0, empty.up.file.len);

    try state.write(a, "balloon.mousecursor", "point.cur");
    var overridden = try Feedback.init(io, a, &state, roots, .{ .part = .balloon, .scroll_arrow = .up }, 4, "");
    defer overridden.memory.deinit();
    try std.testing.expectEqualSlices(u8, other, overridden.up.file);
    try state.write(a, "balloon.mousecursor", "");
    state.balloon(pointer.descriptor("cursor,missing.cur"));
    var missing = try Feedback.init(io, a, &state, roots, .{ .part = .balloon, .scroll_arrow = .down }, 5, "");
    defer missing.memory.deinit();
    try std.testing.expectEqualSlices(u8, ghost, missing.up.file);
}

test "Balloon cursor roles follow arrow and editor transitions and keep wait during motion" {
    const a = std.testing.allocator;
    var state: pointer.State = .{};
    state.balloon(pointer.descriptor("cursor,system:help\nmousecursor.text,system:cross\nmousecursor.arrow,system:no\nmousecursor.wait,system:move"));
    var tracker: Tracker = .{};
    defer tracker.deinit(a);
    const input: t.Input = .{ .kind = .move, .window = .{ .part = .balloon } };
    const cases = [_]t.Hit{
        .{ .part = .balloon },
        .{ .part = .balloon, .scroll_arrow = .up },
        .{ .part = .balloon, .scroll_arrow = .down },
        .{ .part = .balloon },
        .{ .part = .balloon, .editor = .field },
        .{ .part = .balloon, .editor = .mode },
        .{ .part = .balloon, .editor = .ok },
        .{ .part = .balloon, .editor = .cancel },
        .{ .part = .balloon, .editor = .slider },
        .{ .part = .balloon, .label = 1 },
    };
    for (cases, [_]Shape{ .no, .help, .help, .no, .cross, .help, .help, .help, .help, .help }) |hit, expected| {
        var result = t.Update{};
        const id = try tracker.observe(a, input, hit, 1, &result);
        try std.testing.expectEqual(if (hit.editor == .field) Shape.text else Shape.arrow, result.feedback.?.cursor.shape);
        const packet = try Feedback.init(std.testing.io, a, &state, @splat(""), hit, id, "");
        tracker.tick(packet, 2, false, &result);
        try std.testing.expectEqual(expected, result.feedback.?.cursor.shape);
        tracker.tick(null, 510, true, &result);
        try std.testing.expectEqual(.move, result.feedback.?.cursor.shape);
        _ = try tracker.observe(a, input, hit, 520, &result);
        try std.testing.expectEqual(.move, result.feedback.?.cursor.shape);
        tracker.tick(null, 530, false, &result);
        try std.testing.expectEqual(expected, result.feedback.?.cursor.shape);
    }
}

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
