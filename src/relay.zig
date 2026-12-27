//! A resident Ghost has one interpreter owner, one UI owner and an IPC reader.
//! No native window callback waits on a DLL, and no engine-owned slices escape.
const std = @import("std");
const ipc = @import("ipc.zig");
const t = @import("live_types.zig");
const Menu = @import("menu.zig");
const Settings = @import("settings.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Bytes = t.Bytes;

pub const Config = struct {
    settings: Settings = .{},
    deferred_languages: []const @import("i18n.zig").Code = &.{},
    base: Bytes,
    wine_prefix: ?Bytes = null,
    identity: t.Identity,
    headless: bool,
    trace: bool,
};

/// This is a private supervisor channel. It is never parsed from SSTP data.
pub const Notice = struct {
    kind: enum { activate, event, media, open_settings, settings, peers, close, quit, reload, switch_ghost, call_ghost, surface, talk_before, talk_after, stopped, failed, install, install_begin, install_success, install_all, install_error, install_reroute, refresh, wine_prefix },
    settings: ?Settings = null,
    reload_language: bool = false,
    result: ?@import("nar/types.zig").Result = null,
    item: ?@import("nar/types.zig").Item = null,
    reason: Bytes = "",
    target: Bytes = "",
    event: ?t.Event = null,
    others: []const Bytes = &.{},
    ids: [2]i32 = .{ -1, -1 },
    scope: u32 = 0,
    depth: u8 = 0,
};

pub fn encode(a: Allocator, value: anytype) !Bytes {
    const json = try std.json.Stringify.valueAlloc(a, value, .{ .emit_null_optional_fields = false });
    if (json.len > ipc.max_payload) return error.FrameTooLarge;
    return json;
}

pub fn decode(comptime T: type, a: Allocator, data: Bytes) !T {
    return std.json.parseFromSliceLeaky(T, a, data, .{ .allocate = .alloc_if_needed });
}

pub fn time(io: Io) u64 {
    return @intCast(@max(0, Io.Clock.awake.now(io).toMilliseconds()));
}

/// Synchronous calls borrow the pipe reader's scratch space until done.
pub const Command = union(enum) { frame: ipc.Frame, signal: *const Notice };

pub const Request = struct {
    arena: Allocator,
    command: Command,
    done: Io.Event = .unset,
    result: anyerror!Bytes = error.GhostStopped,
};

pub const Gesture = struct {
    input: t.Input,
    hit: t.Hit = .{},
    moved: bool = false,
    generation: u64 = 0,
    control: ?t.Control = null,
};

pub const Input = struct {
    memory: Arena,
    value: Gesture,

    fn copy(memory: Arena, gesture: Gesture) !Input {
        var result = Input{ .memory = memory, .value = gesture };
        errdefer result.memory.deinit();
        const a = result.memory.allocator();
        result.value.input.text = try a.dupe(u8, gesture.input.text);
        result.value.input.key = try a.dupe(u8, gesture.input.key);
        result.value.hit.region.name = try a.dupe(u8, gesture.hit.region.name);
        if (result.value.control) |*cmd| {
            cmd.value = try a.dupe(u8, cmd.value);
            // Native menu actions have no SakuraScript parameter tail.
            std.debug.assert(cmd.args.len == 0);
        }
        return result;
    }
};

pub const Display = struct {
    shell_scale: u32,
    balloon_scale: u32,
    topmost: bool,

    pub fn from(settings: *const Settings) Display {
        return .{ .shell_scale = settings.shell_scale, .balloon_scale = settings.balloon_scale, .topmost = settings.topmost };
    }
};

/// Settings and the language code are inline values, never views of IPC data.
pub const SettingsUpdate = struct {
    settings: Settings,
    reload_language: bool = false,
    // Preserve a change followed by a reset even when a busy Ghost receives
    // both as one update. Only the changed fields cancel local overrides.
    changed: struct {
        topmost: bool = false,
        shell_scale: bool = false,
        balloon_scale: bool = false,
    } = .{},
};

/// Menu actions carry a scope; keyboard and window closes use Session's focus.
const Exit = struct {
    kind: @FieldType(t.Control, "kind"),
    scope: ?u32 = null,

    fn fromGesture(g: *const Gesture) ?Exit {
        if (g.control) |cmd| return switch (cmd.kind) {
            .close, .quit => .{ .kind = cmd.kind, .scope = cmd.scope },
            else => null,
        };
        if (g.input.kind == .close) return .{ .kind = .close };
        if (g.input.kind != .key or !g.input.ctrl) return null;
        return switch (g.input.vk) {
            'W', 115 => .{ .kind = .close }, // Ctrl+W, Ctrl+F4
            'Q' => .{ .kind = .quit },
            else => null,
        };
    }

    pub fn control(self: Exit, focus: u32) t.Control {
        return .{ .kind = self.kind, .scope = self.scope orelse focus };
    }
};

pub const Job = union(enum) { input: Input, request: *Request, settings: SettingsUpdate, exit: Exit };

/// Once published the entire allocation belongs to the display. Immutable
/// catalog names are borrowed from Config, which outlives both threads.
pub const Snapshot = struct {
    memory: Arena,
    scene: t.Scene,
    shell: t.Pack,
    balloon: t.Pack,
    generation: u64,
    input: bool = false,
    topmost: bool = false,
    popup: ?struct { point: t.Point, scope: u32 } = null,
    resources: []const t.Resource = &.{},
    shells: []const t.Pack = &.{},
    ghosts: []const t.Pack = &.{},
    balloons: []const t.Pack = &.{},
    dress: []const Menu.Dress = &.{},
    reset: bool = false,

    /// Actor headers, frames and resolved wardrobe lists are already allocated
    /// in this snapshot. Copy only the text and attributes owned by the VM.
    pub fn freeze(self: *Snapshot, actors: []t.Actor) !void {
        const a = self.memory.allocator();
        for (actors) |*actor| {
            // An active editor has already composed scope 0 in this arena.
            if (!self.input or actor.scope != 0) actor.text = try a.dupe(u8, actor.text);
            const spans = try a.dupe(t.Span, actor.spans);
            for (spans) |*span| if (span.style.name) |name| {
                span.style.name = try a.dupe(u8, name);
            };
            actor.spans = spans;
            const links = try a.alloc(t.Link, actor.links.len);
            // The renderer only needs labels. The actual callback targets live
            // exclusively on the interpreter thread and are generation-checked.
            for (links, actor.links) |*dst, src| dst.* = .{ .label = try a.dupe(u8, src.label), .anchor = src.anchor, .id = "" };
            actor.links = links;
        }
    }
};

pub const Bridge = struct {
    io: Io,
    gpa: Allocator,
    config: Config,
    // The mutex protects the bounded FIFO and all three pending jobs.
    jobs: std.Deque(Job),
    closed: bool = false,
    pending_request: ?*Request = null,
    pending_exit: ?Exit = null,
    wake: Io.Event = .unset,
    booted: Io.Event = .unset,
    presented: Io.Event = .unset,
    window_error: ?anyerror = null,
    failure: ?anyerror = null,
    ended: Io.Event = .unset,
    stop: Io.Event = .unset,
    activate: Io.Event = .unset,
    mutex: Io.Mutex = .init,
    pending: ?Snapshot = null,
    pending_menu: ?Snapshot = null,
    pending_settings: ?SettingsUpdate = null,
    display_defaults: ?Display = null,
    outbox: std.ArrayList(u8) = .empty,
    open_settings: std.atomic.Value(bool) = .init(false),

    pub fn deinit(self: *Bridge) void {
        if (self.pending) |*s| s.memory.deinit();
        if (self.pending_menu) |*s| s.memory.deinit();
        self.outbox.deinit(self.gpa);
    }

    pub fn signal(self: *Bridge, a: Allocator, message: Notice) !void {
        const data = try encode(a, message);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (data.len + self.outbox.items.len + 1 > ipc.max_payload - 128) return error.OutboxFull;
        try self.outbox.ensureUnusedCapacity(self.gpa, data.len + 1);
        self.outbox.appendSliceAssumeCapacity(data);
        self.outbox.appendAssumeCapacity('\n');
    }

    pub fn poll(self: *Bridge, a: Allocator) !Bytes {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const suffix: Bytes = if (!self.ended.isSet()) "" else if (self.failure != null) "{\"kind\":\"failed\"}\n" else "{\"kind\":\"stopped\"}\n";
        const prefix: Bytes = if (self.open_settings.swap(false, .acq_rel)) "{\"kind\":\"open_settings\"}\n" else "";
        if (prefix.len == 0 and self.outbox.items.len == 0) return suffix;
        const data = try std.mem.concat(a, u8, &.{ prefix, self.outbox.items, suffix });
        self.outbox.clearRetainingCapacity();
        return data;
    }

    pub fn publish(self: *Bridge, snapshot: Snapshot) void {
        self.mutex.lockUncancelable(self.io);
        // Preserve complete popup data rather than merging its coordinates
        // into an unrelated glyph frame with no resources or dress entries.
        const slot = if (snapshot.popup != null) &self.pending_menu else &self.pending;
        var old = slot.*;
        slot.* = snapshot;
        if (old) |prev| slot.*.?.reset = snapshot.reset or prev.reset;
        var obsolete: ?Snapshot = null;
        if (snapshot.popup != null) {
            obsolete = self.pending;
            self.pending = null;
        }
        self.mutex.unlock(self.io);
        if (old) |*prev| prev.memory.deinit();
        if (obsolete) |*prev| prev.memory.deinit();
    }

    pub fn take(self: *Bridge) ?Snapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = if (self.pending_menu != null) &self.pending_menu else &self.pending;
        const result = slot.*;
        slot.* = null;
        return result;
    }

    pub fn post(self: *Bridge, gesture: Gesture) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return;
        if (Exit.fromGesture(&gesture)) |exit| {
            // Quit All wins; repeats must not erase an explicit menu scope.
            if (self.pending_exit) |prior| {
                if (prior.kind == .quit and exit.kind == .close) return;
                if (prior.kind == exit.kind and exit.scope == null) return;
            }
            self.pending_exit = exit;
        } else {
            const full = self.jobs.len == self.jobs.buffer.len;
            var memory = Arena.init(self.gpa);
            // Replace only the tail, never a move preceding a click, leave
            // or IPC request. At capacity a discrete event wins that slot.
            if (self.jobs.backPtr()) |tail| {
                if (tail.* == .input and tail.input.value.input.kind == .move and
                    self.pending_request == null and (gesture.input.kind == .move or full))
                {
                    memory = self.jobs.popBack().?.input.memory;
                    _ = memory.reset(.retain_capacity);
                }
            }
            if (self.jobs.len == self.jobs.buffer.len) return;
            self.jobs.pushBackAssumeCapacity(.{ .input = try Input.copy(memory, gesture) });
        }
        self.wake.set(self.io);
    }

    /// Independent of the bounded gesture queue. A menu-only change must
    /// not lose the pending import, nor transfer it to another language.
    pub fn queueSettings(self: *Bridge, update: SettingsUpdate) void {
        self.mutex.lockUncancelable(self.io);
        if (self.closed) {
            self.mutex.unlock(self.io);
            return;
        }
        var merged = update;
        if (self.pending_settings) |old| {
            if (old.reload_language and std.meta.eql(old.settings.language, update.settings.language))
                merged.reload_language = true;
            merged.changed = old.changed;
        }
        const before = self.display_defaults orelse Display.from(&self.config.settings);
        const after = Display.from(&update.settings);
        if (!std.meta.eql(before, after)) {
            inline for (comptime std.meta.fieldNames(Display)) |field| {
                if (@field(before, field) != @field(after, field)) @field(merged.changed, field) = true;
            }
            self.discardOverrides(before, after);
        }
        self.display_defaults = after;
        self.pending_settings = merged;
        self.mutex.unlock(self.io);
        self.wake.set(self.io);
    }

    // Settings bypass the FIFO. Remove superseded menu gestures entirely:
    // their carrier tick has no screen geometry and must never be dispatched.
    // Use this Apply's delta, not the accumulated changes of earlier Applies.
    fn discardOverrides(self: *Bridge, before: Display, after: Display) void {
        var keep: usize = 0;
        for (0..self.jobs.len) |i| {
            const job = self.jobs.atPtr(i);
            if (job.* == .input) if (job.input.value.control) |cmd| switch (cmd.kind) {
                inline .topmost, .shell_scale, .balloon_scale => |kind| {
                    const field = @tagName(kind);
                    if (@field(before, field) != @field(after, field)) {
                        job.input.memory.deinit();
                        continue;
                    }
                },
                else => {},
            };
            if (i != keep) self.jobs.atPtr(keep).* = job.*;
            keep += 1;
        }
        if (keep == self.jobs.len) return;
        self.jobs.len = keep;
        // A waiting synchronous request precedes any newly posted gestures.
        if (self.pending_request) |request| {
            self.jobs.pushBackAssumeCapacity(.{ .request = request });
            self.pending_request = null;
        }
    }

    fn enqueueRequest(self: *Bridge, request: *Request) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return error.GhostStopped;
        // There is one synchronous pipe reader. Reserve its place at the
        // tail rather than blocking on space or competing with UI posts.
        std.debug.assert(self.pending_request == null);
        self.jobs.pushBackBounded(.{ .request = request }) catch {
            self.pending_request = request;
        };
    }

    pub fn submit(self: *Bridge, a: Allocator, command: Command) !Bytes {
        var request: Request = .{ .arena = a, .command = command };
        try self.enqueueRequest(&request);
        self.wake.set(self.io);
        request.done.waitUncancelable(self.io);
        return request.result;
    }

    pub fn shutdown(self: *Bridge) void {
        self.stop.set(self.io);
        self.wake.set(self.io);
    }

    pub fn next(self: *Bridge) ?Job {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.pending_exit) |exit| {
            self.pending_exit = null;
            return .{ .exit = exit };
        }
        if (self.pending_settings) |update| {
            self.pending_settings = null;
            return .{ .settings = update };
        }
        const item = self.jobs.popFront();
        if (self.pending_request) |request| {
            self.pending_request = null;
            if (item == null) return .{ .request = request };
            self.jobs.pushBackAssumeCapacity(.{ .request = request });
        }
        return item;
    }

    pub fn finish(self: *Bridge) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        self.mutex.unlock(self.io);
        while (self.next()) |job| switch (job) {
            .exit, .settings => {},
            .request => |r| r.done.set(self.io),
            .input => |value| {
                var owner = value.memory;
                owner.deinit();
            },
        };
        self.ended.set(self.io);
        self.booted.set(self.io);
    }
};

test "the supervisor gets a single settings request even when the input queue is full" {
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var slots: [1]Job = undefined;
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&slots) };
    defer bridge.deinit();
    defer bridge.finish();
    try bridge.post(.{ .input = .{ .kind = .move } });
    bridge.open_settings.store(true, .release);
    bridge.open_settings.store(true, .release);
    const msg = try decode(Notice, a, try bridge.poll(a));
    try std.testing.expectEqual(.open_settings, msg.kind);
    try std.testing.expectEqualStrings("", try bridge.poll(a));
}

test "settings bypass a full input queue and retain an import only for the selected code" {
    var slots: [1]Job = undefined;
    var bridge = Bridge{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false },
        .jobs = .initBuffer(&slots),
    };
    defer bridge.deinit();
    defer bridge.finish();
    try bridge.post(.{ .input = .{ .kind = .key, .key = "a" } });
    bridge.wake.reset();

    const imported = @import("i18n.zig").Code.parse("fr").?;
    bridge.queueSettings(.{ .settings = .{ .language = imported }, .reload_language = true });
    bridge.queueSettings(.{ .settings = .{ .language = imported, .ghost_menu = false } });
    try std.testing.expect(bridge.wake.isSet());
    const first = (bridge.next() orelse return error.MissingSettings).settings;
    try std.testing.expect(!first.settings.ghost_menu and first.reload_language);
    try std.testing.expectEqualStrings("fr", first.settings.language.slice());

    bridge.queueSettings(.{ .settings = .{ .language = imported }, .reload_language = true });
    bridge.queueSettings(.{ .settings = .{} });
    const second = (bridge.next() orelse return error.MissingSettings).settings;
    try std.testing.expect(!second.reload_language);
    try std.testing.expectEqualStrings("", second.settings.language.slice());
    var input = (bridge.next() orelse return error.MissingInput).input;
    defer input.memory.deinit();
    try std.testing.expectEqualStrings("a", input.value.input.key);
    try std.testing.expect(bridge.next() == null);
}

test "a superseded menu action releases its slot to an already waiting request first" {
    var slots: [2]Job = undefined;
    var bridge = Bridge{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false },
        .jobs = .initBuffer(&slots),
    };
    defer bridge.deinit();
    var request = Request{ .arena = std.testing.allocator, .command = .{ .signal = &.{ .kind = .activate } } };
    defer bridge.finish();
    try bridge.post(.{ .input = .{ .kind = .tick }, .control = .{ .kind = .shell_scale, .number = 150 } });
    try bridge.post(.{ .input = .{ .kind = .tick }, .control = .{ .kind = .topmost } });
    try bridge.enqueueRequest(&request);
    bridge.queueSettings(.{ .settings = .{ .shell_scale = 125, .topmost = true } });
    try bridge.post(.{ .input = .{ .kind = .key, .key = "b" } });
    try std.testing.expect((bridge.next() orelse return error.MissingSettings) == .settings);
    const next = bridge.next() orelse return error.MissingRequest;
    try std.testing.expect(next == .request and next.request == &request);
    var key = (bridge.next() orelse return error.MissingInput).input;
    defer key.memory.deinit();
    try std.testing.expectEqualStrings("b", key.value.input.key);
    try std.testing.expect(bridge.next() == null);
}

test "menu, window and keyboard exits reach Session with a full gesture queue" {
    var slots: [1]Job = undefined;
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&slots) };
    defer bridge.deinit();
    defer bridge.finish();
    try bridge.post(.{ .input = .{ .kind = .down } });
    const Case = struct { gesture: Gesture, kind: @FieldType(t.Control, "kind"), scope: u32 };
    for ([_]Case{
        .{ .gesture = .{ .input = .{ .kind = .close } }, .kind = .close, .scope = 3 },
        .{ .gesture = .{ .input = .{ .kind = .key, .ctrl = true, .vk = 'W' } }, .kind = .close, .scope = 3 },
        .{ .gesture = .{ .input = .{ .kind = .key, .ctrl = true, .vk = 'Q' } }, .kind = .quit, .scope = 3 },
        .{ .gesture = .{ .input = .{ .kind = .key, .ctrl = true, .vk = 115 } }, .kind = .close, .scope = 3 },
        .{ .gesture = .{ .input = .{ .kind = .tick }, .control = .{ .kind = .close, .scope = 0 } }, .kind = .close, .scope = 0 },
        .{ .gesture = .{ .input = .{ .kind = .tick }, .control = .{ .kind = .quit, .scope = 5 } }, .kind = .quit, .scope = 5 },
    }) |case| {
        bridge.wake.reset();
        try bridge.post(case.gesture);
        try std.testing.expect(bridge.wake.isSet() and !bridge.stop.isSet());
        const action = (bridge.next() orelse return error.MissingExit).exit.control(3);
        try std.testing.expectEqual(case.kind, action.kind);
        try std.testing.expectEqual(case.scope, action.scope);
    }

    try bridge.post(.{ .input = .{ .kind = .close } });
    try bridge.post(.{ .input = .{ .kind = .tick }, .control = .{ .kind = .quit, .scope = 2 } });
    try bridge.post(.{ .input = .{ .kind = .key, .ctrl = true, .vk = 'Q' } });
    try bridge.post(.{ .input = .{ .kind = .close } });
    const quit = (bridge.next() orelse return error.MissingExit).exit.control(3);
    try std.testing.expectEqual(.quit, quit.kind);
    try std.testing.expectEqual(2, quit.scope);
    var click = (bridge.next() orelse return error.MissingInput).input;
    defer click.memory.deinit();
    try std.testing.expectEqual(.down, click.value.input.kind);
    try std.testing.expect(bridge.next() == null);
}

test "finishing a saturated bridge releases the waiting pipe reader and refuses new requests" {
    var slots: [1]Job = undefined;
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&slots) };
    defer bridge.deinit();
    try bridge.post(.{ .input = .{ .kind = .key, .key = "a" } });
    var request = Request{ .arena = std.testing.allocator, .command = .{ .signal = &.{ .kind = .activate } } };
    try bridge.enqueueRequest(&request);
    bridge.finish();
    try std.testing.expect(request.done.isSet());
    try std.testing.expectError(error.GhostStopped, request.result);
    try std.testing.expectError(error.GhostStopped, bridge.submit(request.arena, request.command));
}

test "motion bursts keep their latest owned hit on each side of activation and leave" {
    var slots: [5]Job = undefined;
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&slots) };
    defer bridge.deinit();
    defer bridge.finish();
    var region = "Head".*;
    for (0..12) |i| try bridge.post(.{
        .input = .{ .kind = .move, .point = .{ .x = @intCast(i) } },
        .hit = .{ .part = .shell, .scope = 1, .region = .{ .name = if (i == 11) &region else "Foot" } },
        .generation = i,
    });
    @memset(&region, 0);
    try bridge.post(.{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon, .label = 4 } });
    try bridge.post(.{ .input = .{ .kind = .move }, .hit = .{ .part = .balloon, .label = 4 } });
    try bridge.post(.{ .input = .{ .kind = .move }, .hit = .{ .part = .balloon, .label = 7 } });
    try bridge.post(.{ .input = .{ .kind = .leave } });
    try bridge.post(.{ .input = .{ .kind = .move }, .hit = .{ .part = .shell, .scope = 2 } });

    var first = (bridge.next() orelse return error.MissingMove).input;
    defer first.memory.deinit();
    try std.testing.expectEqual(.move, first.value.input.kind);
    try std.testing.expectEqual(11, first.value.input.point.x);
    try std.testing.expectEqual(11, first.value.generation);
    try std.testing.expectEqualStrings("Head", first.value.hit.region.name);
    var click = (bridge.next() orelse return error.MissingClick).input;
    defer click.memory.deinit();
    try std.testing.expectEqual(.up, click.value.input.kind);
    try std.testing.expectEqual(4, click.value.hit.label.?);
    var hover = (bridge.next() orelse return error.MissingMove).input;
    defer hover.memory.deinit();
    try std.testing.expectEqual(.move, hover.value.input.kind);
    try std.testing.expectEqual(7, hover.value.hit.label.?);
    var leave = (bridge.next() orelse return error.MissingLeave).input;
    defer leave.memory.deinit();
    try std.testing.expectEqual(.leave, leave.value.input.kind);
    var last = (bridge.next() orelse return error.MissingMove).input;
    defer last.memory.deinit();
    try std.testing.expectEqual(2, last.value.hit.scope);
    try std.testing.expect(bridge.next() == null);
}

test "a full queue gives its trailing move slot to a leave or click" {
    var slots: [1]Job = undefined;
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&slots) };
    defer bridge.deinit();
    defer bridge.finish();
    for ([_]@FieldType(t.Input, "kind"){ .leave, .focus_lost, .up }) |kind| {
        try bridge.post(.{ .input = .{ .kind = .move }, .hit = .{ .part = .shell, .region = .{ .name = "Head" } } });
        try bridge.post(.{ .input = .{ .kind = kind } });
        var next = (bridge.next() orelse return error.MissingInput).input;
        defer next.memory.deinit();
        try std.testing.expectEqual(kind, next.value.input.kind);
        try std.testing.expectEqual(.empty, next.value.hit.part);
        try std.testing.expect(bridge.next() == null);
    }
}

test "a queued UI hit owns its text and region even after repaint" {
    var name = "Head".*;
    var bytes = "a".*;
    var gesture = try Input.copy(.init(std.testing.allocator), .{ .input = .{ .kind = .key, .key = &bytes }, .hit = .{ .region = .{ .name = &name } } });
    defer gesture.memory.deinit();
    @memset(&name, 0);
    @memset(&bytes, 0);
    try std.testing.expectEqualStrings("Head", gesture.value.hit.region.name);
    try std.testing.expectEqualStrings("a", gesture.value.input.key);
}
