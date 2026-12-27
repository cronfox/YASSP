const std = @import("std");
const model = @import("surface/model.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const is = std.ascii.eqlIgnoreCase;

/// Runtime SERIKO state. Surface definitions live in the caller's Shell
/// arena; only the playback cursors, timers and lookup tables are owned here.
pub const Motion = struct {
    scenes: std.array_hash_map.Auto(u32, Scene) = .empty,

    pub fn deinit(self: *Motion, gpa: Allocator) void {
        for (self.scenes.values()) |*scene| scene.deinit(gpa);
        self.scenes.deinit(gpa);
        self.* = .{};
    }

    pub fn setSurface(self: *Motion, gpa: Allocator, scope: u32, s: ?*const model.Surface, now: u64) !void {
        if (self.scenes.fetchSwapRemove(scope)) |entry| {
            var old = entry.value;
            old.deinit(gpa);
        }
        const surface = s orelse return;
        if (surface.animations.len == 0) return;
        var scene: Scene = .{
            .allocator = gpa,
            .tracks = try gpa.alloc(Track, surface.animations.len),
            .prng = .init(now ^ (@as(u64, scope) << 32) ^ surface.id),
        };
        errdefer scene.deinit(gpa);
        // One pending event per track, plus one control-initiated start
        // per track in this dispatch (which can supersede a pending timer).
        try scene.events.ensureTotalCapacityPrecise(gpa, 2 * scene.tracks.len);
        for (scene.tracks, surface.animations, 0..) |*track, *anim, i| {
            track.* = .{ .anim = anim, .interval = Interval.parse(anim.interval) };
            if (anim.name) |name| try scene.names.put(gpa, name, i);
            if (!track.interval.bind) scene.enable(track, now);
        }
        _ = scene.advance(now);
        try self.scenes.put(gpa, scope, scene);
    }

    /// Static bind groups belong to the renderer; only compound intervals
    /// have a clock. Reapplying a wardrobe must not restart unchanged tracks.
    pub fn setBinds(self: *Motion, scope: u32, enabled: []const u32, now: u64) void {
        const scene = self.scenes.getPtr(scope) orelse return;
        for (enabled) |id| {
            if (scene.byId(id)) |track| track.selected = true;
        }
        for (scene.tracks) |*track| {
            defer track.selected = false;
            if (!track.interval.bind or track.selected == track.enabled) continue;
            if (track.selected) {
                scene.enable(track, now);
            } else {
                track.stop();
                track.enabled = false;
                track.chars = 0;
            }
        }
        _ = scene.advance(now);
    }

    pub fn trigger(self: *Motion, gpa: Allocator, scope: u32, id: Bytes, now: u64) !void {
        _ = gpa;
        const scene = self.scenes.getPtr(scope) orelse return;
        const track = scene.find(id) orelse return;
        scene.start(track, now);
        _ = scene.advance(now);
    }

    pub fn stop(self: *Motion, scope: u32, id: Bytes) void {
        const scene = self.scenes.getPtr(scope) orelse return;
        if (scene.find(id)) |track| {
            track.stop();
            _ = scene.updateNext();
        }
    }

    pub fn pause(self: *Motion, scope: u32, id: Bytes, now: u64) void {
        const scene = self.scenes.getPtr(scope) orelse return;
        const track = scene.find(id) orelse return;
        if (track.paused_at != null) return;
        track.paused_at = now;
        _ = scene.updateNext();
    }

    pub fn unpause(self: *Motion, scope: u32, id: Bytes, now: u64) void {
        const scene = self.scenes.getPtr(scope) orelse return;
        const track = scene.find(id) orelse return;
        track.unpause(now);
        _ = scene.advance(now);
    }

    pub fn resolveId(self: *const Motion, scope: u32, raw: Bytes) ?u32 {
        const scene = self.scenes.getPtr(scope) orelse return null;
        return scene.resolveId(raw);
    }

    pub fn setOffset(self: *Motion, scope: u32, id: u32, offset: model.Offset, wardrobe: bool) !void {
        const scene = self.scenes.getPtr(scope) orelse return;
        // Only descriptor-backed IDs can outlive the absence of a root
        // track. A disabled group can become active later in this pose.
        if (wardrobe) {
            if (offset.x == 0 and offset.y == 0) {
                _ = scene.bind_offsets.swapRemove(id);
            } else try scene.bind_offsets.put(scene.allocator, id, offset);
        }
        if (scene.byId(id)) |track| track.offset = offset;
    }

    // Selecting the same surface clears script overrides without replaying
    // runonce tracks or manufacturing a surface-change notification.
    pub fn resetAdjustments(self: *Motion, scope: u32, now: u64) void {
        const scene = self.scenes.getPtr(scope) orelse return;
        scene.bind_offsets.clearRetainingCapacity();
        for (scene.tracks) |*track| {
            track.offset = .{};
            track.unpause(now);
        }
        _ = scene.advance(now);
    }

    pub fn running(self: *const Motion, scope: u32, id: Bytes) bool {
        const scene = self.scenes.getPtr(scope) orelse return false;
        const track = scene.find(id) orelse return false;
        return track.playing;
    }

    // Zero means text was spoken with lip sync disabled. starttalk and
    // endtalk are distinct intervals, independent of the talk counter.
    pub fn talk(self: *Motion, scope: u32, chars_delta: usize, now: u64) void {
        const scene = self.scenes.getPtr(scope) orelse return;
        for (scene.tracks) |*track| {
            if (!track.enabled) continue;
            var fire = !scene.talking and track.interval.starttalk;
            const n = track.interval.talk;
            if (n != 0 and chars_delta != 0) {
                if (chars_delta >= n - track.chars) fire = true;
                track.chars = @intCast((@as(u64, track.chars) + chars_delta % n) % n);
            }
            if (fire) scene.start(track, now);
        }
        scene.talking = true;
        _ = scene.advance(now);
    }

    pub fn interruptTalk(self: *Motion) void {
        for (self.scenes.values()) |*scene| {
            if (!scene.talking) continue;
            scene.talking = false;
            for (scene.tracks) |*track| track.chars = 0;
        }
    }

    pub fn endTalk(self: *Motion, scope: u32, now: u64) void {
        const scene = self.scenes.getPtr(scope) orelse return;
        if (!scene.talking) return;
        scene.talking = false;
        for (scene.tracks) |*track| {
            track.chars = 0;
            if (track.interval.endtalk) scene.start(track, now);
        }
        _ = scene.advance(now);
    }

    pub fn yenE(self: *Motion, now: u64) void {
        for (self.scenes.values()) |*scene| {
            for (scene.tracks) |*track| {
                if (track.interval.yen_e) scene.start(track, now);
            }
            _ = scene.advance(now);
        }
    }

    pub fn tick(self: *Motion, gpa: Allocator, now: u64) !bool {
        _ = gpa;
        var changed = false;
        for (self.scenes.values()) |*scene| {
            if (scene.next_due) |due| {
                if (due <= now and scene.advance(now)) changed = true;
            }
        }
        return changed;
    }

    pub fn frames(self: *const Motion, arena: Allocator, scope: u32) ![]const model.Frame {
        const scene = self.scenes.getPtr(scope) orelse return &.{};
        var count: usize = scene.bind_offsets.count();
        for (scene.tracks) |*track| count += @intFromBool(track.visible != null);
        if (count == 0) return &.{};
        const out = try arena.alloc(model.Frame, count);
        var i: usize = 0;
        for (scene.tracks) |*track| {
            const pattern = track.visible orelse continue;
            out[i] = .{ .animation = track.anim.id, .pattern = pattern, .offset = track.offset };
            i += 1;
        }
        for (scene.bind_offsets.keys(), scene.bind_offsets.values()) |id, offset| {
            out[i] = .{ .animation = id, .pattern = null, .offset = offset };
            i += 1;
        }
        return out;
    }

    pub fn next(self: *const Motion) ?u64 {
        var earliest: ?u64 = null;
        for (self.scenes.values()) |scene| {
            if (scene.next_due) |due| earliest = @min(earliest orelse due, due);
        }
        return earliest;
    }
};

const Interval = struct {
    bind: bool = false,
    once: bool = false,
    always: bool = false,
    period: u64 = 0,
    chance: u32 = 0,
    talk: u32 = 0,
    starttalk: bool = false,
    endtalk: bool = false,
    yen_e: bool = false,

    fn parse(raw: Bytes) Interval {
        var result: Interval = .{};
        var fields = std.mem.splitScalar(u8, raw, ',');
        var words = std.mem.tokenizeAny(u8, fields.first(), "+ \t");
        const arg = std.fmt.parseUnsigned(u32, std.mem.trim(u8, fields.next() orelse "", " \t"), 10) catch 0;
        while (words.next()) |word| {
            if (is(word, "bind")) result.bind = true;
            if (is(word, "always")) result.always = true;
            if (is(word, "runonce")) result.once = true;
            if (is(word, "periodic")) result.period = @as(u64, arg) * 1000;
            if (is(word, "random")) result.chance = arg;
            if (is(word, "rarely")) result.chance = 4;
            if (is(word, "sometimes")) result.chance = 2;
            if (is(word, "talk")) result.talk = arg;
            if (is(word, "starttalk")) result.starttalk = true;
            if (is(word, "endtalk")) result.endtalk = true;
            if (is(word, "yen-e")) result.yen_e = true;
        }
        if (result.chance != 0) result.period = 1000;
        return result;
    }
};

const Track = struct {
    anim: *const model.Animation,
    interval: Interval,
    offset: model.Offset = .{},
    paused_at: ?u64 = null,
    enabled: bool = false,
    selected: bool = false,
    playing: bool = false,
    commanded: bool = false,
    previous_playing: bool = false,
    previous_visible: ?u32 = null,
    chars: u32 = 0,
    cursor: usize = 0,
    visible: ?u32 = null,
    due: ?u64 = null,
    clock: ?u64 = null,
    pass: u64 = 0,
    nominal: u64 = 0,
    zero_loop: bool = false,
    ranged: bool = false,

    fn unpause(t: *Track, now: u64) void {
        const paused = t.paused_at orelse return;
        t.paused_at = null;
        // Shift both the next deadline and its reference clocks. Otherwise
        // a long pause skips the next pass or changes the repeat period.
        const elapsed = now -| paused;
        if (t.due) |*due| due.* +|= elapsed;
        if (t.clock) |*clock| clock.* +|= elapsed;
        t.nominal +|= elapsed;
        t.pass +|= elapsed;
    }

    fn stop(t: *Track) void {
        t.playing = false;
        t.visible = null;
        t.due = null;
        t.clock = null;
    }
};

const Event = struct {
    due: u64,
    track: *Track,

    fn order(_: void, a: Event, b: Event) std.math.Order {
        if (a.due != b.due) return std.math.order(a.due, b.due);
        return std.math.order(a.track.anim.id, b.track.anim.id);
    }
};

const Scene = struct {
    allocator: Allocator,
    tracks: []Track,
    prng: std.Random.DefaultPrng,
    names: std.StringHashMapUnmanaged(usize) = .empty,
    bind_offsets: std.array_hash_map.Auto(u32, model.Offset) = .empty,
    events: std.PriorityQueue(Event, void, Event.order) = .empty,
    next_due: ?u64 = null,
    talking: bool = false,

    fn deinit(scene: *Scene, gpa: Allocator) void {
        scene.names.deinit(gpa);
        scene.bind_offsets.deinit(gpa);
        scene.events.deinit(gpa);
        gpa.free(scene.tracks);
    }

    fn byId(scene: *const Scene, id: u32) ?*Track {
        const i = std.sort.binarySearch(Track, scene.tracks, id, struct {
            fn order(key: u32, t: Track) std.math.Order {
                return std.math.order(key, t.anim.id);
            }
        }.order) orelse return null;
        return &scene.tracks[i];
    }

    fn resolveId(scene: *const Scene, raw: Bytes) ?u32 {
        const name = std.mem.trim(u8, raw, " \t");
        if (std.mem.findNone(u8, name, "0123456789") == null)
            return std.fmt.parseUnsigned(u32, name, 10) catch null;
        const index = scene.names.get(name) orelse return null;
        return scene.tracks[index].anim.id;
    }

    fn find(scene: *const Scene, raw: Bytes) ?*Track {
        return scene.byId(scene.resolveId(raw) orelse return null);
    }

    fn enable(scene: *Scene, t: *Track, now: u64) void {
        if (is(t.anim.interval, "bind") or t.anim.patterns.len == 0) return;
        t.enabled = true;
        if (t.paused_at != null) t.paused_at = now;
        const iv = t.interval;
        if (iv.always) {
            t.zero_loop = true;
            for (t.anim.patterns) |p| {
                if (p.wait_max_ms != 0) t.zero_loop = false;
                if (p.wait_min_ms != p.wait_max_ms) t.ranged = true;
            }
        }
        if (iv.period != 0) {
            t.clock = now +| iv.period;
            t.due = t.clock;
        }
        if (iv.once or iv.always or (iv.period != 0 and iv.chance == 0)) scene.start(t, now);
    }

    fn start(scene: *Scene, t: *Track, at: u64) void {
        if (!t.enabled or t.playing) return;
        const start_at = t.paused_at orelse at;
        t.playing = true;
        t.cursor = 0;
        t.pass = start_at;
        t.nominal = start_at;
        scene.schedule(t, start_at, false);
    }

    // Waits precede their patterns. A zero wait after a drawing gets a
    // separate display step, without adding drift to later positive waits.
    fn schedule(scene: *Scene, t: *Track, at: u64, drawn: bool) void {
        const p = t.anim.patterns[t.cursor];
        const wait = if (p.wait_max_ms > p.wait_min_ms)
            scene.prng.random().intRangeAtMost(u32, p.wait_min_ms, p.wait_max_ms)
        else
            p.wait_min_ms;
        t.nominal +|= wait;
        const delay: u64 = @intFromBool(drawn and wait == 0 and !t.zero_loop);
        t.due = @max(at +| delay, t.nominal);
    }

    // Missed timer firings coalesce at the latest boundary, never at "now"
    // (which would slip phase) and never as a backlog of outstanding starts.
    fn enqueue(scene: *Scene, t: *Track, now: u64) void {
        if (t.paused_at != null) return;
        var due = t.due orelse return;
        if (due > now) return;
        if (!t.playing) {
            due = now - (now - due) % t.interval.period;
            t.due = due;
        }
        // Capacity for both kinds of event was reserved in setSurface.
        scene.events.push(scene.allocator, .{ .due = due, .track = t }) catch unreachable;
    }

    fn advance(scene: *Scene, now: u64) bool {
        for (scene.tracks) |*t| {
            t.commanded = false;
            t.previous_visible = t.visible;
            t.previous_playing = t.playing;
            scene.enqueue(t, now);
        }
        while (scene.events.pop()) |ev| {
            const t = ev.track;
            if (t.due != ev.due) continue; // Superseded by a start or stop.
            if (!t.playing) {
                t.clock = ev.due +| t.interval.period;
                t.due = t.clock;
                const n = t.interval.chance;
                if (n == 0 or scene.prng.random().uintLessThan(u32, n) == 0) scene.start(t, ev.due);
            } else {
                scene.step(t, ev.due, now);
            }
            if (ev.due == std.math.maxInt(u64)) {
                t.due = null;
                t.playing = false;
            } else scene.enqueue(t, now);
        }
        return scene.updateNext();
    }

    fn updateNext(scene: *Scene) bool {
        scene.next_due = null;
        var changed = false;
        for (scene.tracks) |t| {
            if (t.paused_at == null) {
                if (t.due) |due| scene.next_due = @min(scene.next_due orelse due, due);
            }
            // Coalescing can return to the same pose. A transition to a
            // held still still matters to an animation wait in the script.
            if (t.previous_visible != t.visible or t.previous_playing != t.playing) changed = true;
        }
        return changed;
    }

    fn step(scene: *Scene, t: *Track, at: u64, now: u64) void {
        const p = t.anim.patterns[t.cursor];
        const command_pattern = is(p.method, "start") or is(p.method, "stop") or
            is(p.method, "parallelstart") or is(p.method, "parallelstop") or
            is(p.method, "alternativestart") or is(p.method, "alternativestop");
        const draw = !command_pattern and !is(p.method, "insert");
        if (command_pattern) {
            scene.control(p, at, now);
            if (!t.playing) return;
        } else if (draw) {
            if (is(p.target, "-2")) {
                for (scene.tracks) |*other| {
                    if (other != t and (other.playing or other.visible != null)) other.stop();
                }
            }
            t.visible = if (is(p.target, "-1") or is(p.target, "-2")) null else p.id;
        }
        t.cursor += 1;
        if (t.cursor < t.anim.patterns.len) {
            scene.schedule(t, at, draw);
        } else if (t.interval.always and !t.zero_loop) {
            // Skip complete fixed cycles. For random durations re-sample
            // only the next pass; replaying an unbounded history is unsafe.
            const duration = t.nominal - t.pass;
            const base = if (t.ranged or duration == 0) now else now - (now - t.nominal) % duration;
            t.cursor = 0;
            t.pass = base;
            t.nominal = base;
            scene.schedule(t, @max(at, base), draw or duration == 0);
        } else {
            t.playing = false;
            if (t.clock) |clock| {
                if (clock <= at) t.clock = at +| (t.interval.period - (at - clock) % t.interval.period);
            }
            t.due = t.clock;
        }
    }

    fn control(scene: *Scene, p: model.Pattern, at: u64, now: u64) void {
        const start_action = std.ascii.endsWithIgnoreCase(p.method, "start");
        const choose = std.ascii.startsWithIgnoreCase(p.method, "alternative");
        const single = is(p.method, "start") or is(p.method, "stop");
        var names = std.mem.tokenizeAny(u8, p.target, if (single) "()," else "(),[].");
        var picked: ?*Track = null;
        var count: usize = 0;
        while (names.next()) |name| {
            const target = scene.find(name) orelse continue;
            if (choose) {
                count += 1;
                if (scene.prng.random().uintLessThan(usize, count) == 0) picked = target;
            } else {
                scene.command(target, start_action, at, now);
                if (single) break;
            }
        }
        if (picked) |target| scene.command(target, start_action, at, now);
    }

    fn command(scene: *Scene, target: *Track, play: bool, at: u64, now: u64) void {
        if (!play) return target.stop();
        // Each target may enter the queue through a control only once
        // per dispatch. Self-start and cyclic fan-out cannot grow the queue.
        if (!target.enabled or target.playing or target.commanded) return;
        target.commanded = true;
        scene.start(target, at);
        scene.enqueue(target, now);
    }
};

const testing = std.testing;
const g = testing.allocator;

fn fixture(arena: Allocator, body: Bytes) !*const model.Surface {
    const text = try std.mem.concat(arena, u8, &.{ "descript\n{\nversion,1\n}\nsurface7\n{\n", body, "\n}\n" });
    const shell = try @import("surface/shell.zig").parse(arena, &.{.{ .name = "surfaces.txt", .text = text }}, &.{});
    return shell.surfaces.getPtr(7) orelse error.MissingFixture;
}

fn expectFrames(m: *const Motion, scope: u32, expected: []const model.Frame) !void {
    const frames = try m.frames(g, scope);
    defer g.free(frames);
    try testing.expectEqualSlices(model.Frame, expected, frames);
}

test "motion waits precede frames, completion retains a still and replacement drops all old clocks" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    var m: Motion = .{};
    defer m.deinit(g);
    const s = try fixture(pool.allocator(),
        \\animation9.interval,runonce
        \\animation9.name,1_0
        \\animation9.pattern0,overlay,1,10
        \\animation9.pattern7,overlay,2,30
    );
    try m.setSurface(g, 0, s, 100);
    try expectFrames(&m, 0, &.{});
    try testing.expect(m.running(0, "1_0"));
    try testing.expectEqual(@as(?u64, 110), m.next());
    try testing.expect(!try m.tick(g, 109));
    try testing.expect(try m.tick(g, 110));
    try expectFrames(&m, 0, &.{.{ .animation = 9, .pattern = 0 }});
    try testing.expect(try m.tick(g, 142));
    try testing.expect(!m.running(0, "9"));
    try expectFrames(&m, 0, &.{.{ .animation = 9, .pattern = 7 }});
    try testing.expectEqual(null, m.next());
    try m.trigger(g, 0, "1_0", 200);
    try m.setSurface(g, 1, s, 220);
    try m.setSurface(g, 0, &.{ .id = 8 }, 221);
    try testing.expectEqual(@as(?u64, 230), m.next());
    try expectFrames(&m, 0, &.{});
    try m.setSurface(g, 1, null, 222);
    try testing.expectEqual(null, m.next());
    try testing.expect(!try m.tick(g, 500));
}

test "motion coalesces missed cycles, clears -1, runs periodic from surface entry and random once per second" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    var m: Motion = .{};
    defer m.deinit(g);
    try m.setSurface(g, 4, try fixture(pool.allocator(),
        \\animation1.interval,periodic,2
        \\animation1.pattern0,overlay,1,0
        \\animation1.pattern1,overlay,-1,120
        \\animation2.interval,always
        \\animation2.pattern0,overlay,5,10
        \\animation2.pattern1,overlay,6,30
        \\animation3.interval,random,1
        \\animation3.pattern0,overlay,8,0
        \\animation3.pattern1,overlay,-1,30
    ), 0);
    try expectFrames(&m, 4, &.{.{ .animation = 1, .pattern = 0 }});
    _ = try m.tick(g, 120);
    try expectFrames(&m, 4, &.{.{ .animation = 2, .pattern = 1 }});
    _ = try m.tick(g, 1_000_001_005);
    try expectFrames(&m, 4, &.{ .{ .animation = 2, .pattern = 1 }, .{ .animation = 3, .pattern = 0 } });
    try testing.expectEqual(@as(?u64, 1_000_001_010), m.next());
    _ = try m.tick(g, 1_000_002_010);
    try expectFrames(&m, 4, &.{ .{ .animation = 1, .pattern = 0 }, .{ .animation = 2, .pattern = 0 }, .{ .animation = 3, .pattern = 0 } });
}

test "motion zero-duration loop settles; zero wait seams show the last drawing; ranges respect both bounds" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    var m: Motion = .{};
    defer m.deinit(g);
    try m.setSurface(g, 0, try fixture(pool.allocator(),
        \\animation2.interval,always
        \\animation2.pattern0,overlay,1,0
        \\animation2.pattern1,overlay,2,0
        \\animation3.interval,always
        \\animation3.pattern0,overlay,4,0
        \\animation3.pattern1,overlay,6,50
        \\animation4.interval,never
        \\animation4.pattern0,overlay,8,30-80
    ), 0);
    try testing.expectEqual(@as(?u64, 50), m.next());
    _ = try m.tick(g, 50);
    try expectFrames(&m, 0, &.{ .{ .animation = 2, .pattern = 1 }, .{ .animation = 3, .pattern = 1 } });
    try testing.expect((m.next() orelse return error.MissingDeadline) > 50);
    m.stop(0, "3");
    try testing.expectEqual(null, m.next());
    try m.trigger(g, 0, "4", 100);
    const due = m.next() orelse return error.MissingDeadline;
    try testing.expect(due >= 130 and due <= 180);
    _ = try m.tick(g, due);
    try expectFrames(&m, 0, &.{ .{ .animation = 2, .pattern = 1 }, .{ .animation = 4, .pattern = 0 } });
}

test "motion orders delayed controls, terminates cycles and allows new starts after -2" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    var m: Motion = .{};
    defer m.deinit(g);
    try m.setSurface(g, 0, try fixture(pool.allocator(),
        \\animation1.interval,runonce
        \\animation1.pattern0,parallelstart,[wave.3]
        \\animation1.pattern1,overlay,-2,20
        \\animation1.pattern2,start,4
        \\animation2.interval,never
        \\animation2.name,wave
        \\animation2.pattern0,start,1
        \\animation2.pattern1,overlay,9,10
        \\animation2.pattern2,stop,3
        \\animation3.interval,never
        \\animation3.pattern0,overlay,7,0
        \\animation4.interval,never
        \\animation4.pattern0,overlay,5,5
    ), 0);
    try expectFrames(&m, 0, &.{.{ .animation = 3, .pattern = 0 }});
    _ = try m.tick(g, 12);
    try expectFrames(&m, 0, &.{.{ .animation = 2, .pattern = 1 }});
    _ = try m.tick(g, 30);
    try expectFrames(&m, 0, &.{.{ .animation = 4, .pattern = 0 }});
    try testing.expectEqual(null, m.next());
}

test "motion coalesced repeat with unchanged pose needs no redraw and a completed manual pass can be stopped" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    var m: Motion = .{};
    defer m.deinit(g);
    try m.setSurface(g, 1, try fixture(pool.allocator(),
        \\animation0.interval,periodic,1
        \\animation0.pattern0,overlay,10,0
        \\animation0.pattern1,overlay,-1,20
        \\animation1.interval,never
        \\animation1.name,pose
        \\animation1.pattern0,overlay,8,0
    ), 0);
    try m.trigger(g, 1, "pose", 0);
    try testing.expect(!m.running(1, "pose"));
    try testing.expect(!try m.tick(g, 1_000_000));
    m.stop(1, "pose");
    try expectFrames(&m, 1, &.{.{ .animation = 0, .pattern = 0 }});
    try testing.expect(try m.tick(g, 1_000_020));
    try expectFrames(&m, 1, &.{});
}

test "motion start after stop in a late tick replays an earlier target at the issuing control's time" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    var m: Motion = .{};
    defer m.deinit(g);
    try m.setSurface(g, 0, try fixture(pool.allocator(),
        \\animation0.interval,runonce
        \\animation0.pattern0,overlay,6,5
        \\animation1.interval,runonce
        \\animation1.pattern0,overlay,-2,10
        \\animation1.pattern1,start,0
    ), 0);
    _ = try m.tick(g, 15);
    try expectFrames(&m, 0, &.{});
    try testing.expectEqual(@as(?u64, 16), m.next());
    _ = try m.tick(g, 16);
    try expectFrames(&m, 0, &.{.{ .animation = 0, .pattern = 0 }});
}

test "motion pause shifts the remaining wait and interval phase without pausing other tracks" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    var m: Motion = .{};
    defer m.deinit(g);
    const surface = try fixture(pool.allocator(),
        \\animation1.interval,periodic,1
        \\animation1.pattern0,overlay,3,0
        \\animation1.pattern1,overlay,4,100
        \\animation2.interval,runonce
        \\animation2.pattern0,overlay,7,60
    );
    try m.setSurface(g, 0, surface, 0);
    m.pause(0, "1", 40);
    m.pause(0, "1", 50);
    try testing.expectEqual(@as(?u64, 60), m.next());
    _ = try m.tick(g, 2000);
    try expectFrames(&m, 0, &.{ .{ .animation = 1, .pattern = 0 }, .{ .animation = 2, .pattern = 0 } });
    try testing.expectEqual(null, m.next());
    m.unpause(0, "1", 2000);
    try testing.expectEqual(@as(?u64, 2060), m.next());
    _ = try m.tick(g, 2060);
    try testing.expect(!m.running(0, "1"));
    try testing.expectEqual(@as(?u64, 2960), m.next());
    m.pause(0, "1", 2100);
    try testing.expectEqual(null, m.next());
    try m.setSurface(g, 0, surface, 2200);
    try testing.expectEqual(@as(?u64, 2260), m.next());
    _ = try m.tick(g, 2300);
    try expectFrames(&m, 0, &.{ .{ .animation = 1, .pattern = 1 }, .{ .animation = 2, .pattern = 0 } });
}

test "motion binding activation, text and script-end triggers are scoped and do not retrigger unchanged binds" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    var m: Motion = .{};
    defer m.deinit(g);
    const s = try fixture(pool.allocator(),
        \\animation1.interval,bind+runonce
        \\animation1.pattern0,overlay,6,20
        \\animation2.interval,bind
        \\animation2.pattern0,overlay,7,0
        \\animation3.interval,starttalk
        \\animation3.pattern0,overlay,8,0
        \\animation4.interval,talk,3
        \\animation4.pattern0,overlay,9,0
        \\animation5.interval,endtalk
        \\animation5.pattern0,overlay,10,0
        \\animation6.interval,yen-e
        \\animation6.pattern0,overlay,11,0
    );
    try m.setSurface(g, 0, s, 0);
    try m.setSurface(g, 2, s, 0);
    try testing.expectEqual(null, m.next());
    m.setBinds(2, &.{ 1, 2 }, 50);
    m.setBinds(2, &.{ 1, 2 }, 65);
    try testing.expectEqual(@as(?u64, 70), m.next());
    _ = try m.tick(g, 70);
    try expectFrames(&m, 2, &.{.{ .animation = 1, .pattern = 0 }});
    m.setBinds(2, &.{2}, 71);
    m.talk(2, 2, 80);
    try expectFrames(&m, 2, &.{.{ .animation = 3, .pattern = 0 }});
    m.talk(2, 1, 90);
    m.endTalk(0, 95);
    m.endTalk(2, 95);
    m.yenE(100);
    try expectFrames(&m, 0, &.{.{ .animation = 6, .pattern = 0 }});
    try expectFrames(&m, 2, &.{ .{ .animation = 3, .pattern = 0 }, .{ .animation = 4, .pattern = 0 }, .{ .animation = 5, .pattern = 0 }, .{ .animation = 6, .pattern = 0 } });
}
