const std = @import("std");
const model = @import("model.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const is = std.ascii.eqlIgnoreCase;

/// Select a still at the end of the last concurrent runonce pass. Waits
/// precede their patterns. A periodic track contributes its initial pass
/// only; no timer, random trigger or alternative choice is fired.
pub fn select(arena: Allocator, shell: *const model.Shell, id: u32, selection: model.Selection) !model.Selection {
    const surface = shell.surfaces.getPtr(id) orelse return selection;
    const animations = surface.animations;
    for (animations) |a| {
        if (Interval.parse(a.interval).mode != .manual) break;
    } else return selection;

    var scene: Scene = .{
        .arena = arena,
        .animations = animations,
        .tracks = try arena.alloc(Track, animations.len),
    };
    @memset(scene.tracks, .{});
    for (selection.binds) |bind| {
        if (scene.index(bind)) |i| scene.tracks[i].bound = true;
    }
    for (selection.frames) |frame| {
        if (scene.index(frame.animation)) |i| scene.tracks[i].state = .disabled;
    }
    for (animations, scene.tracks, 0..) |a, *track, i| {
        if (track.state == .disabled) continue;
        const interval = Interval.parse(a.interval);
        if (interval.bind and (!track.bound or is(a.interval, "bind"))) {
            track.state = .disabled;
            continue;
        }
        track.mode = interval.mode;
        if (track.mode != .manual) try scene.start(i, .{});
    }

    var now: Time = .{};
    while (scene.events.pop()) |event| {
        if (scene.pending == 0 and event.time.later(now)) break;
        const track = &scene.tracks[event.track];
        if (track.state != .running) continue;
        now = event.time;
        const patterns = animations[event.track].patterns;
        const p = patterns[event.pattern];
        const action = Action.of(p.method);
        switch (action) {
            .draw => {
                if (is(p.target, "-2")) scene.stopOthers(track);
                track.show(p);
            },
            .start, .stop => try scene.control(action, p.target, now),
            .ignore => {},
        }
        if (track.state == .stopped) continue;
        const next = event.pattern + 1;
        if (next == patterns.len) {
            if (track.mode == .once) scene.pending -= 1;
            track.state = .finished;
            track.end = now;
        } else {
            try scene.events.push(arena, .{
                .track = event.track,
                .pattern = next,
                .time = now.after(patterns[next], action == .draw),
            });
        }
    }

    var count: usize = 0;
    for (animations, scene.tracks) |a, *track| {
        if (track.mode == .always and track.state == .finished) track.wrap(a.patterns, now);
        if (track.visible != null) count += 1;
    }
    if (count == 0) return selection;
    const frames = try arena.alloc(model.Frame, selection.frames.len + count);
    @memcpy(frames[0..selection.frames.len], selection.frames);
    var cursor = selection.frames.len;
    for (animations, scene.tracks) |a, track| {
        const pattern = track.visible orelse continue;
        frames[cursor] = .{ .animation = a.id, .pattern = pattern };
        cursor += 1;
    }
    var result = selection;
    result.frames = frames;
    return result;
}

const Interval = struct {
    const Mode = enum { manual, once, always, periodic };
    mode: Mode = .manual,
    bind: bool = false,

    fn parse(text: Bytes) Interval {
        var interval: Interval = .{};
        const flags = if (std.mem.cutScalar(u8, text, ',')) |pair| pair[0] else text;
        var words = std.mem.tokenizeAny(u8, flags, "+ \t");
        while (words.next()) |word| {
            if (is(word, "bind")) interval.bind = true;
            // A startup pass takes precedence over later triggers,
            // regardless of their order in the combined interval.
            if (is(word, "runonce")) interval.mode = .once;
            if (is(word, "always") and interval.mode != .once) interval.mode = .always;
            if (is(word, "periodic") and interval.mode == .manual) interval.mode = .periodic;
        }
        return interval;
    }
};

// Successive zero-wait drawings still occupy distinct steps. Controls
// instead share their step with the next drawing.
const Time = struct {
    ms: u64 = 0,
    step: usize = 0,

    fn later(a: Time, b: Time) bool {
        return a.ms > b.ms or (a.ms == b.ms and a.step > b.step);
    }

    fn after(t: Time, pattern: model.Pattern, drawn: bool) Time {
        // Use the uniform range's midpoint, rounded down, instead of
        // forcing every 0-N delay to trigger immediately in a still.
        const wait = (@as(u64, pattern.wait_min_ms) + pattern.wait_max_ms) / 2;
        if (wait != 0) return .{ .ms = t.ms + wait };
        return .{ .ms = t.ms, .step = t.step + @as(usize, @intFromBool(drawn)) };
    }
};

const Event = struct {
    time: Time,
    track: usize,
    pattern: usize,

    fn order(_: void, a: Event, b: Event) std.math.Order {
        if (a.time.later(b.time)) return .gt;
        if (b.time.later(a.time)) return .lt;
        return std.math.order(a.track, b.track);
    }
};

const Action = enum {
    draw,
    start,
    stop,
    ignore,

    fn of(method: Bytes) Action {
        if (is(method, "start") or is(method, "parallelstart")) return .start;
        if (is(method, "stop") or is(method, "parallelstop")) return .stop;
        if (is(method, "alternativestart") or is(method, "alternativestop") or is(method, "insert")) return .ignore;
        return .draw;
    }
};

const Track = struct {
    mode: Interval.Mode = .manual,
    state: enum { idle, disabled, running, stopped, finished } = .idle,
    bound: bool = false,
    visible: ?u32 = null,
    end: Time = .{},
    previous: ?*Track = null,

    fn show(self: *Track, p: model.Pattern) void {
        self.visible = if (is(p.target, "-1") or is(p.target, "-2")) null else p.id;
    }

    // Always tracks start at zero, so their first finish time is also
    // their period. Skip whole periods arithmetically, preserving the
    // last drawing at an exact boundary until the next zero-wait step.
    fn wrap(self: *Track, patterns: []const model.Pattern, now: Time) void {
        const period = self.end.ms;
        if (period == 0 or !now.later(self.end)) return;
        var t = self.end;
        const elapsed = now.ms - period;
        if (elapsed > 0) t.ms += (elapsed - 1) / period * period;
        var drawn = true;
        // At most a partial pass plus the zero-wait prefix across a seam.
        // Never replay control side effects when sampling another cycle.
        for (0..2) |_| {
            for (patterns) |p| {
                t = t.after(p, drawn);
                if (t.later(now)) return;
                drawn = Action.of(p.method) == .draw;
                if (drawn) self.show(p);
            }
        }
    }
};

const Scene = struct {
    arena: Allocator,
    animations: []const model.Animation,
    tracks: []Track,
    pending: usize = 0,
    started: ?*Track = null,
    events: std.PriorityQueue(Event, void, Event.order) = .empty,
    names: ?std.StringHashMapUnmanaged(usize) = null,

    fn index(self: *const Scene, id: u32) ?usize {
        return std.sort.binarySearch(model.Animation, self.animations, id, struct {
            fn order(key: u32, a: model.Animation) std.math.Order {
                return std.math.order(key, a.id);
            }
        }.order);
    }

    // Enqueue at most one pass per ID, even for cyclic or fan-out starts.
    fn start(self: *Scene, i: usize, time: Time) !void {
        const track = &self.tracks[i];
        if (track.state != .idle) return;
        const patterns = self.animations[i].patterns;
        var first: usize = 0;
        if (track.mode == .always) {
            // A zero-duration loop collapses to its final pattern in SSP.
            for (patterns) |p| {
                if (p.wait_min_ms != 0 or p.wait_max_ms != 0) break;
            } else first = patterns.len - 1;
        }
        track.state = .running;
        track.previous = self.started;
        self.started = track;
        if (track.mode == .once) self.pending += 1;
        try self.events.push(self.arena, .{
            .track = i,
            .pattern = first,
            .time = time.after(patterns[first], false),
        });
    }

    fn targetIndex(self: *Scene, name: Bytes) !?usize {
        if (std.mem.findScalar(u8, name, '_') == null) {
            if (std.fmt.parseInt(u32, name, 10)) |id| return self.index(id) else |_| {}
        }
        if (self.names == null) {
            self.names = .empty;
            for (self.animations, 0..) |a, i| {
                if (a.name) |key| try self.names.?.put(self.arena, key, i);
            }
        }
        return self.names.?.get(name);
    }

    fn stop(self: *Scene, track: *Track) void {
        if (track.state != .running and track.state != .finished) return;
        if (track.mode == .once and track.state == .running) self.pending -= 1;
        track.state = .stopped;
        track.visible = null;
    }

    // Drain only the tracks started since the previous -2, not the whole
    // surface on every stop. The issuing track may still have more frames.
    fn stopOthers(self: *Scene, current: *Track) void {
        var it = self.started;
        while (it) |track| : (it = track.previous) {
            if (track != current) self.stop(track);
        }
        current.previous = null;
        self.started = current;
    }

    fn control(self: *Scene, action: Action, target: Bytes, time: Time) !void {
        var targets = std.mem.tokenizeAny(u8, target, "(),[]");
        while (targets.next()) |name| {
            const i = try self.targetIndex(std.mem.trim(u8, name, " \t")) orelse continue;
            if (action == .start) {
                try self.start(i, time);
            } else {
                self.stop(&self.tracks[i]);
            }
        }
    }
};

fn snapshot(arena: Allocator, body: Bytes, selection: model.Selection) ![]const model.Frame {
    const text = try std.mem.concat(arena, u8, &.{ "descript\n{\nversion,1\n}\nsurface7\n{\n", body, "\n}\n" });
    const shell = try @import("shell.zig").parse(arena, &.{.{ .name = "surfaces.txt", .text = text }}, &.{});
    return (try select(arena, &shell, 7, selection)).frames;
}

test "startup waits precede the drawing and independent runonce tracks run concurrently" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const frames = try snapshot(pool.allocator(),
        \\animation1.interval,always
        \\animation1.pattern0,overlay,20,0
        \\animation1.pattern8,overlay,21,50
        \\animation1.pattern9,overlay,22,50
        \\animation2.interval,runonce
        \\animation2.pattern0,overlay,30,40
        \\animation2.pattern5,overlay,31,30
        \\animation3.interval,runonce
        \\animation3.pattern0,overlay,32,60
        \\animation4.interval,always
        \\animation4.pattern0,overlay,40,71
        \\animation5.interval,periodic,4
        \\animation5.pattern0,overlay,50,0
        \\animation5.pattern1,overlay,51,70
    , .{});
    try std.testing.expectEqualSlices(model.Frame, &.{
        .{ .animation = 1, .pattern = 8 }, .{ .animation = 2, .pattern = 5 },
        .{ .animation = 3, .pattern = 0 }, .{ .animation = 5, .pattern = 1 },
    }, frames);
}

test "startup respects explicit frames, costume gates and the first zero-wait step" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const frames = try snapshot(pool.allocator(),
        \\animation1.interval,runonce
        \\animation1.pattern0,overlay,11,0
        \\animation1.pattern1,overlay,12,100
        \\animation2.interval,bind+always
        \\animation2.pattern0,overlay,20,0
        \\animation2.pattern1,overlay,21,0
        \\animation2.pattern2,overlay,22,80
        \\animation3.interval,bind+runonce
        \\animation3.pattern0,overlay,30,50
        \\animation4.interval,bind
        \\animation4.pattern0,overlay,40,0
        \\animation5.interval,periodic,4
        \\animation5.pattern0,overlay,50,0
        \\animation5.pattern1,overlay,51,0-550
        \\animation6.interval,random,1
        \\animation6.pattern0,overlay,60,0
        \\animation7.interval,talk,1
        \\animation7.pattern0,overlay,70,0
    , .{ .frames = &.{.{ .animation = 1, .pattern = 0 }}, .binds = &.{ 2, 4 } });
    try std.testing.expectEqualSlices(model.Frame, &.{
        .{ .animation = 1, .pattern = 0 }, .{ .animation = 2, .pattern = 0 },
        .{ .animation = 5, .pattern = 0 },
    }, frames);
}

test "startup only executes reached controls and bounds cyclic starts" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const frames = try snapshot(pool.allocator(),
        \\animation1.interval,runonce
        \\animation1.pattern0,parallelstart,(1_2,3)
        \\animation1.pattern1,overlay,11,10
        \\animation1.pattern2,parallelstop,(3,4)
        \\animation2.interval,never
        \\animation2.name,1_2
        \\animation2.pattern0,start,1
        \\animation2.pattern1,overlay,21,10
        \\animation3.interval,never
        \\animation3.pattern0,overlay,31,0
        \\animation4.interval,runonce
        \\animation4.pattern0,overlay,41,100
        \\animation5.interval,always
        \\animation5.pattern0,overlay,51,0
        \\animation5.pattern1,overlay,52,20
        \\animation5.pattern2,start,6
        \\animation6.interval,never
        \\animation6.pattern0,overlay,61,0
        \\animation7.interval,runonce
        \\animation7.pattern0,overlay,71,0
        \\animation7.pattern1,overlay,-1,10
        \\animation8.interval,runonce
        \\animation8.pattern0,alternativestart,(6,9)
        \\animation9.interval,never
        \\animation9.pattern0,overlay,91,0
        \\animation12.interval,never
        \\animation12.pattern0,overlay,121,0
    , .{});
    try std.testing.expectEqualSlices(model.Frame, &.{
        .{ .animation = 1, .pattern = 1 }, .{ .animation = 2, .pattern = 1 },
        .{ .animation = 5, .pattern = 0 },
    }, frames);
}

test "startup -2 stops other tracks without extending the pass or suppressing later starts" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const frames = try snapshot(pool.allocator(),
        \\animation1.interval,always
        \\animation1.pattern0,overlay,10,0
        \\animation1.pattern1,overlay,11,4
        \\animation2.interval,runonce
        \\animation2.pattern0,overlay,20,0
        \\animation2.pattern1,overlay,21,100
        \\animation3.interval,runonce
        \\animation3.pattern0,overlay,-2,10
        \\animation3.pattern1,start,4
        \\animation3.pattern2,overlay,30,5
        \\animation4.interval,never
        \\animation4.pattern0,overlay,40,0
        \\animation4.pattern1,overlay,41,10
        \\animation5.interval,always
        \\animation5.pattern0,overlay,50,0
        \\animation6.interval,runonce
        \\animation6.pattern0,overlay,60,2
        \\animation7.interval,periodic,4
        \\animation7.pattern0,overlay,70,0
        \\animation7.pattern1,overlay,71,20
    , .{ .frames = &.{.{ .animation = 5, .pattern = 0 }} });
    try std.testing.expectEqualSlices(model.Frame, &.{
        .{ .animation = 5, .pattern = 0 }, .{ .animation = 3, .pattern = 2 },
        .{ .animation = 4, .pattern = 0 },
    }, frames);
}

test "startup runonce survives a periodic trigger in either interval order" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const arena = pool.allocator();
    for ([_]Bytes{ "bind+runonce+periodic,4", "bind+periodic+runonce,4" }) |interval| {
        const body = try std.mem.concat(arena, u8, &.{ "animation1.interval,", interval, "\nanimation1.pattern0,overlay,10,30" });
        const frames = try snapshot(arena, body, .{ .binds = &.{1} });
        try std.testing.expectEqualSlices(model.Frame, &.{.{ .animation = 1, .pattern = 0 }}, frames);
    }
}

test "startup samples the midpoint of ranged waits without forcing an immediate periodic flash" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const arena = pool.allocator();
    const initial = try snapshot(arena,
        \\animation1.interval,periodic,4
        \\animation1.pattern0,overlay,10,0-2000
        \\animation1.pattern1,overlay,-1,50
    , .{});
    try std.testing.expectEqual(0, initial.len);

    const frames = try snapshot(arena,
        \\animation1.interval,runonce
        \\animation1.pattern0,overlay,10,4294967293-4294967295
        \\animation2.interval,periodic,4
        \\animation2.pattern0,overlay,20,4294967294
        \\animation2.pattern1,overlay,21,1
        \\animation3.interval,always
        \\animation3.pattern0,overlay,30,0-2000
        \\animation3.pattern1,overlay,31,1000
    , .{});
    try std.testing.expectEqualSlices(model.Frame, &.{
        .{ .animation = 1, .pattern = 0 }, .{ .animation = 2, .pattern = 0 },
        .{ .animation = 3, .pattern = 0 },
    }, frames);
}

test "startup samples always cycles without iterating a long runonce delay" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const frames = try snapshot(pool.allocator(),
        \\animation1.interval,runonce
        \\animation1.pattern0,overlay,10,4294967295
        \\animation1.pattern1,overlay,11,4294967295
        \\animation2.interval,always
        \\animation2.pattern0,overlay,20,0
        \\animation2.pattern1,overlay,21,1
        \\animation2.pattern2,overlay,22,3
        \\animation3.interval,always
        \\animation3.pattern0,overlay,30,0
        \\animation3.pattern1,overlay,31,0
        \\animation4.interval,always
        \\animation4.pattern0,overlay,40,0
        \\animation4.pattern1,overlay,41,10
    , .{});
    try std.testing.expectEqualSlices(model.Frame, &.{
        .{ .animation = 1, .pattern = 1 }, .{ .animation = 2, .pattern = 1 },
        .{ .animation = 3, .pattern = 1 }, .{ .animation = 4, .pattern = 1 },
    }, frames);
}
