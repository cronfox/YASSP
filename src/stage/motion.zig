const std = @import("std");
const model = @import("../surface/model.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const is = std.ascii.eqlIgnoreCase;

/// Runtime SERIKO state. Surface definitions live in the caller's Shell
/// arena; only the playback cursors, timers and lookup tables are owned here.
pub const Motion = struct {
    scenes: std.array_hash_map.Auto(u32, Scene) = .empty,
    catalogs: std.array_hash_map.Auto(Catalog.Key, *Catalog) = .empty,

    pub fn deinit(self: *Motion, gpa: Allocator) void {
        for (self.scenes.values()) |*scene| scene.deinit(gpa);
        self.scenes.deinit(gpa);
        for (self.catalogs.values()) |catalog| catalog.destroy(gpa);
        self.catalogs.deinit(gpa);
        self.* = .{};
    }

    pub fn setSurface(self: *Motion, gpa: Allocator, scope: u32, s: ?*const model.Surface, now: u64) !void {
        if (s == null or s.?.animations.len == 0) {
            if (self.scenes.fetchSwapRemove(scope)) |entry| {
                var old = entry.value;
                old.deinit(gpa);
            }
            return;
        }
        const surface = s.?;
        const key: Catalog.Key = .{ .first = &surface.animations[0], .len = surface.animations.len };
        const catalog = self.catalogs.get(key) orelse blk: {
            const catalog = try Catalog.create(gpa, surface.animations);
            errdefer catalog.destroy(gpa);
            try self.catalogs.put(gpa, key, catalog);
            break :blk catalog;
        };
        var scene: Scene = .{
            .allocator = gpa,
            .catalog = catalog,
            .prng = .init(now ^ (@as(u64, scope) << 32) ^ surface.id),
        };
        errdefer scene.deinit(gpa);
        for (catalog.automatic.items) |anim| {
            const track = try scene.add(anim);
            track.interval = Interval.parse(anim.interval);
            if (!track.interval.bind) scene.enable(track, now);
        }
        _ = try scene.advance(now, null);
        const slot = try self.scenes.getOrPut(gpa, scope);
        if (slot.found_existing) slot.value_ptr.deinit(gpa);
        slot.value_ptr.* = scene;
    }

    /// Static bind groups belong to the renderer; only compound intervals
    /// have a clock. Reapplying a wardrobe must not restart unchanged tracks.
    pub fn setBinds(self: *Motion, scope: u32, enabled: []const u32, now: u64) !void {
        const scene = self.scenes.getPtr(scope) orelse return;
        for (enabled) |id| {
            if (scene.tracks.get(id)) |track| track.selected = track.interval.bind;
        }
        for (scene.automatic()) |track| {
            defer track.selected = false;
            if (!track.interval.bind or track.selected == track.enabled) continue;
            if (track.selected) {
                scene.enable(track, now);
            } else {
                scene.stopTrack(track);
                track.enabled = false;
                track.chars = 0;
            }
        }
        _ = try scene.advance(now, null);
    }

    pub fn trigger(self: *Motion, gpa: Allocator, scope: u32, id: Bytes, now: u64) !void {
        _ = gpa;
        const scene = self.scenes.getPtr(scope) orelse return;
        const number = scene.resolveId(id) orelse return;
        // Finish elapsed passes before checking whether this ID is busy.
        if (scene.events.peek()) |ev| {
            if (ev.due <= now) _ = try scene.advance(now, null);
        }
        const t = try scene.acquire(number) orelse return;
        try scene.trigger(t, now);
    }

    /// Execute only bounded, independent drawings in a large script burst.
    /// On false the caller must dispatch the original control normally.
    pub fn triggerVisual(self: *Motion, scope: u32, id: u32, now: u64) !bool {
        const scene = self.scenes.getPtr(scope) orelse return false;
        // Advancing unrelated timers can itself dispatch nested controls.
        if (scene.events.peek()) |ev| {
            if (ev.due <= now) return false;
        }
        const live = scene.tracks.get(id);
        const anim = if (live) |t| t.anim else scene.catalog.lookup(id) orelse return false;
        if (!is(anim.interval, "never") or anim.patterns.len == 0 or anim.patterns.len > 2) return false;
        for (anim.patterns) |p| {
            if (!is(p.method, "overlay") or is(p.target, "-2")) return false;
        }
        const t = live orelse try scene.addManual(anim);
        if (t.playing) return true;
        // No other event is due, and these drawings cannot touch a peer.
        // Avoid a queue drain, change log and stale-timer sweep per layer.
        scene.begin(t, now);
        if (t.paused_at == null and t.due == now) {
            try scene.execute(t, now, now);
            scene.recycle(t);
        } else scene.enqueue(t);
        return true;
    }

    pub fn stop(self: *Motion, scope: u32, id: Bytes) void {
        const scene = self.scenes.getPtr(scope) orelse return;
        if (scene.find(id)) |track| {
            scene.stopTrack(track);
            scene.recycle(track);
            scene.prune();
        }
    }

    pub fn pause(self: *Motion, scope: u32, id: Bytes, now: u64) !void {
        const scene = self.scenes.getPtr(scope) orelse return;
        const track = try scene.acquire(scene.resolveId(id) orelse return) orelse return;
        if (track.paused_at != null) return;
        track.paused_at = now;
        scene.prune();
    }

    pub fn unpause(self: *Motion, scope: u32, id: Bytes, now: u64) !void {
        const scene = self.scenes.getPtr(scope) orelse return;
        const track = scene.find(id) orelse return;
        scene.resumeTrack(track, now);
        _ = try scene.advance(now, null);
    }

    pub fn resolveId(self: *const Motion, scope: u32, raw: Bytes) ?u32 {
        const scene = self.scenes.getPtr(scope) orelse return null;
        return scene.resolveId(raw);
    }

    pub fn setOffset(self: *Motion, scope: u32, id: u32, offset: model.Offset, wardrobe: bool) !void {
        const scene = self.scenes.getPtr(scope) orelse return;
        const reset = offset.x == 0 and offset.y == 0;
        const track = if (reset) scene.tracks.get(id) else try scene.acquire(id);
        defer if (track) |t| scene.recycle(t);
        // Only descriptor-backed IDs can outlive the absence of a root
        // track. A disabled group can become active later in this pose.
        if (wardrobe) {
            if (reset) {
                _ = scene.bind_offsets.swapRemove(id);
            } else try scene.bind_offsets.put(scene.allocator, id, offset);
        }
        if (track) |t| t.offset = offset;
    }

    // Selecting the same surface clears script overrides without replaying
    // runonce tracks or manufacturing a surface-change notification.
    pub fn resetAdjustments(self: *Motion, scope: u32, now: u64) !void {
        const scene = self.scenes.getPtr(scope) orelse return;
        scene.bind_offsets.clearRetainingCapacity();
        // Walk backwards: dropping the last adjustment can recycle a slot.
        var i = scene.tracks.count();
        while (i != 0) {
            i -= 1;
            const track = scene.tracks.values()[i];
            track.offset = .{};
            scene.resumeTrack(track, now);
        }
        _ = try scene.advance(now, null);
    }

    pub fn running(self: *const Motion, scope: u32, id: Bytes) bool {
        const scene = self.scenes.getPtr(scope) orelse return false;
        const track = scene.find(id) orelse return false;
        return track.playing;
    }

    // Zero means text was spoken with lip sync disabled. starttalk and
    // endtalk are distinct intervals, independent of the talk counter.
    pub fn talk(self: *Motion, scope: u32, chars_delta: usize, now: u64) !void {
        const scene = self.scenes.getPtr(scope) orelse return;
        for (scene.automatic()) |track| {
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
        _ = try scene.advance(now, null);
    }

    pub fn interruptTalk(self: *Motion) void {
        for (self.scenes.values()) |*scene| {
            if (!scene.talking) continue;
            scene.talking = false;
            for (scene.automatic()) |track| track.chars = 0;
        }
    }

    pub fn endTalk(self: *Motion, scope: u32, now: u64) !void {
        const scene = self.scenes.getPtr(scope) orelse return;
        if (!scene.talking) return;
        scene.talking = false;
        for (scene.automatic()) |track| {
            track.chars = 0;
            if (track.interval.endtalk) scene.start(track, now);
        }
        _ = try scene.advance(now, null);
    }

    pub fn yenE(self: *Motion, now: u64) !void {
        for (self.scenes.values()) |*scene| {
            for (scene.automatic()) |track| {
                if (track.interval.yen_e) scene.start(track, now);
            }
            _ = try scene.advance(now, null);
        }
    }

    pub fn tick(self: *Motion, gpa: Allocator, now: u64) !bool {
        _ = gpa;
        var changed = false;
        for (self.scenes.values()) |*scene| {
            if (scene.events.peek()) |event| {
                if (event.due <= now and try scene.advance(now, null)) changed = true;
            }
        }
        return changed;
    }

    pub fn frames(self: *const Motion, arena: Allocator, scope: u32) ![]const model.Frame {
        const scene = self.scenes.getPtr(scope) orelse return &.{};
        const visible = scene.visible.items;
        const count = visible.len + scene.bind_offsets.count();
        if (count == 0) return &.{};
        const out = try arena.alloc(model.Frame, count);
        var sorted = true;
        for (visible, 0..) |track, i| {
            if (i != 0 and out[i - 1].animation > track.anim.id) sorted = false;
            out[i] = .{ .animation = track.anim.id, .pattern = track.visible, .offset = track.offset };
        }
        if (!sorted) std.mem.sortUnstable(model.Frame, out[0..visible.len], {}, struct {
            fn less(_: void, a: model.Frame, b: model.Frame) bool {
                return a.animation < b.animation;
            }
        }.less);
        for (scene.bind_offsets.keys(), scene.bind_offsets.values(), out[visible.len..]) |id, offset, *frame| {
            frame.* = .{ .animation = id, .pattern = null, .offset = offset };
        }
        return out;
    }

    pub fn next(self: *const Motion) ?u64 {
        var earliest: ?u64 = null;
        for (self.scenes.values()) |*scene| {
            if (scene.events.peek()) |ev| earliest = @min(earliest orelse ev.due, ev.due);
        }
        return earliest;
    }
};

// The Shell owns the immutable, ID-sorted definitions. Index them once even
// if many scopes enter, leave and re-enter the same pose.
const Catalog = struct {
    // A surface range may share the very same slice across distinct poses.
    const Key = struct { first: *const model.Animation, len: usize };

    animations: []const model.Animation,
    names: std.StringHashMapUnmanaged(u32) = .empty,
    automatic: std.ArrayList(*const model.Animation) = .empty,

    fn create(gpa: Allocator, animations: []const model.Animation) !*Catalog {
        const c = try gpa.create(Catalog);
        c.* = .{ .animations = animations };
        errdefer c.destroy(gpa);
        for (animations) |*anim| {
            if (anim.name) |name| try c.names.put(gpa, name, anim.id);
            if (!is(anim.interval, "never")) try c.automatic.append(gpa, anim);
        }
        return c;
    }

    fn destroy(c: *Catalog, gpa: Allocator) void {
        c.names.deinit(gpa);
        c.automatic.deinit(gpa);
        gpa.destroy(c);
    }

    fn lookup(c: *const Catalog, id: u32) ?*const model.Animation {
        const animations = c.animations;
        const index = id -% animations[0].id;
        if (index < animations.len and animations[index].id == id) return &animations[index];
        const found = std.sort.binarySearch(model.Animation, animations, id, struct {
            fn order(key: u32, anim: model.Animation) std.math.Order {
                return std.math.order(key, anim.id);
            }
        }.order) orelse return null;
        return &animations[found];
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
    interval: Interval = .{},
    manual: bool = false,
    touched: bool = false,
    next_touched: ?*Track = null,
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
    visible_index: usize = undefined,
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
};

const Event = struct {
    due: u64,
    id: u32,

    fn order(_: void, a: Event, b: Event) std.math.Order {
        if (a.due != b.due) return std.math.order(a.due, b.due);
        return std.math.order(a.id, b.id);
    }
};

// Increasing deadlines (including ID-ordered simultaneous starts) already
// form a sorted heap. Consume these in FIFO order without sifting each pop.
// On the first inversion the unconsumed suffix is still a valid min-heap.
const Timers = struct {
    heap: std.PriorityQueue(Event, void, Event.order) = .empty,
    head: usize = 0,
    ordered: bool = true,

    fn count(q: *const Timers) usize {
        return q.heap.count() - q.head;
    }

    fn peek(q: *const Timers) ?Event {
        return if (q.count() == 0) null else q.heap.items[q.head];
    }

    fn clear(q: *Timers) void {
        q.heap.clearRetainingCapacity();
        q.head = 0;
        q.ordered = true;
    }

    fn pop(q: *Timers) void {
        if (q.ordered) {
            q.head += 1;
        } else {
            _ = q.heap.pop();
        }
        if (q.count() == 0) q.clear();
    }

    fn push(q: *Timers, gpa: Allocator, ev: Event) void {
        const items = q.heap.items;
        if (q.ordered and items.len != 0 and Event.order({}, items[items.len - 1], ev) == .gt)
            q.ordered = false;
        if (q.head != 0 and (!q.ordered or q.head >= q.count())) {
            const rest = items[q.head..];
            @memmove(items[0..rest.len], rest);
            q.heap.items.len = rest.len;
            q.head = 0;
        }
        q.heap.push(gpa, ev) catch unreachable; // Reserved when acquiring a track.
    }
};

const Scene = struct {
    allocator: Allocator,
    catalog: *const Catalog,
    // Control patterns can start more tracks while their caller is stepping.
    // Pool storage keeps pointers stable as the lookup table grows.
    pool: std.heap.MemoryPool(Track) = .empty,
    tracks: std.array_hash_map.Auto(u32, *Track) = .empty,
    touched: ?*Track = null,
    prng: std.Random.DefaultPrng,
    bind_offsets: std.array_hash_map.Auto(u32, model.Offset) = .empty,
    visible: std.ArrayList(*Track) = .empty,
    events: Timers = .{},
    talking: bool = false,

    fn deinit(scene: *Scene, gpa: Allocator) void {
        scene.pool.deinit(gpa);
        scene.tracks.deinit(gpa);
        scene.bind_offsets.deinit(gpa);
        scene.visible.deinit(gpa);
        scene.events.heap.deinit(gpa);
    }

    fn automatic(scene: *const Scene) []const *Track {
        // Only manual tracks are recycled; the prefix keeps definition order.
        return scene.tracks.values()[0..scene.catalog.automatic.items.len];
    }

    fn add(scene: *Scene, anim: *const model.Animation) !*Track {
        // Once a track is live, drawing, pausing and rearming its clock
        // cannot fail. Reserve space for its timer and amortize stale entries.
        const capacity = scene.tracks.count() + 1;
        try scene.events.heap.ensureTotalCapacity(scene.allocator, 2 * capacity);
        try scene.visible.ensureTotalCapacity(scene.allocator, capacity);
        const t = try scene.pool.create(scene.allocator);
        errdefer scene.pool.destroy(t);
        t.* = .{ .anim = anim };
        try scene.tracks.putNoClobber(scene.allocator, anim.id, t);
        return t;
    }

    fn acquire(scene: *Scene, id: u32) !?*Track {
        if (scene.tracks.get(id)) |t| return t;
        const anim = scene.catalog.lookup(id) orelse return null;
        if (anim.patterns.len == 0) return null;
        return try scene.addManual(anim);
    }

    fn addManual(scene: *Scene, anim: *const model.Animation) !*Track {
        const t = try scene.add(anim);
        t.manual = true;
        t.enabled = true;
        return t;
    }

    fn setVisible(scene: *Scene, t: *Track, pattern: ?u32) void {
        if (t.visible == null and pattern != null) {
            t.visible_index = scene.visible.items.len;
            scene.visible.appendAssumeCapacity(t);
        } else if (t.visible != null and pattern == null) {
            const i = t.visible_index;
            _ = scene.visible.swapRemove(i);
            if (i < scene.visible.items.len) scene.visible.items[i].visible_index = i;
        }
        t.visible = pattern;
    }

    fn stopTrack(scene: *Scene, t: *Track) void {
        scene.setVisible(t, null);
        t.playing = false;
        t.due = null;
        t.clock = null;
    }

    fn recycle(scene: *Scene, t: *Track) void {
        if (!t.manual or t.playing or t.visible != null or t.paused_at != null or
            t.offset.x != 0 or t.offset.y != 0) return;
        _ = scene.tracks.swapRemove(t.anim.id);
        scene.pool.destroy(t);
    }

    fn resumeTrack(scene: *Scene, t: *Track, now: u64) void {
        if (t.paused_at != null) {
            t.unpause(now);
            scene.enqueue(t);
        }
        scene.recycle(t);
    }

    fn resolveId(scene: *const Scene, raw: Bytes) ?u32 {
        const name = std.mem.trim(u8, raw, " \t");
        if (std.mem.findNone(u8, name, "0123456789") == null)
            return std.fmt.parseUnsigned(u32, name, 10) catch null;
        return scene.catalog.names.get(name);
    }

    fn find(scene: *const Scene, raw: Bytes) ?*Track {
        return scene.tracks.get(scene.resolveId(raw) orelse return null);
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
        if (iv.once or iv.always or (iv.period != 0 and iv.chance == 0)) scene.begin(t, now);
        scene.enqueue(t);
    }

    fn trigger(scene: *Scene, t: *Track, now: u64) !void {
        // An in-progress pass retains its original waits (including clears);
        // a request exactly at completion can start the next pass immediately.
        if (!t.enabled or t.playing) return;
        scene.begin(t, now);
        const direct = t.paused_at == null and t.due == now;
        if (!direct) scene.enqueue(t);
        _ = try scene.advance(now, if (direct) t else null);
    }

    fn start(scene: *Scene, t: *Track, at: u64) void {
        if (!t.enabled or t.playing) return;
        scene.begin(t, at);
        scene.enqueue(t);
    }

    fn begin(scene: *Scene, t: *Track, at: u64) void {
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

    fn enqueue(scene: *Scene, t: *Track) void {
        if (t.paused_at != null) return;
        const due = t.due orelse return;
        if (scene.events.heap.count() == scene.events.heap.capacity()) {
            // Rebuilding also includes the new deadline. A track currently
            // executing a control has no deadline until that step completes.
            scene.rebuildTimers();
        } else scene.events.push(scene.allocator, .{ .due = due, .id = t.anim.id });
    }

    fn rebuildTimers(scene: *Scene) void {
        scene.events.clear();
        for (scene.tracks.values()) |t| {
            if (t.paused_at != null) continue;
            const due = t.due orelse continue;
            scene.events.push(scene.allocator, .{ .due = due, .id = t.anim.id });
        }
    }

    // Timers carry IDs rather than pointers: a restart or a stop can leave
    // an obsolete timer in the heap even after its slot has been reused.
    fn pending(scene: *const Scene, ev: Event) ?*Track {
        const t = scene.tracks.get(ev.id) orelse return null;
        if (t.paused_at != null or t.due != ev.due) return null;
        return t;
    }

    fn prune(scene: *Scene) void {
        // Bound the cost of repeated rescheduling behind an earlier timer.
        if (scene.events.count() > 2 * scene.tracks.count()) {
            scene.rebuildTimers();
        } else {
            while (scene.events.peek()) |ev| {
                if (scene.pending(ev) != null) break;
                scene.events.pop();
            }
        }
    }

    fn popDue(scene: *Scene, now: u64) ?*Track {
        while (scene.events.peek()) |ev| {
            if (ev.due > now) break;
            scene.events.pop();
            const t = scene.pending(ev) orelse continue;
            if (!t.playing) {
                // Missed timer firings coalesce at the latest boundary,
                // ordered against other tracks by this adjusted time.
                const due = now - (now - ev.due) % t.interval.period;
                if (due != ev.due) {
                    t.due = due;
                    scene.enqueue(t);
                    continue;
                }
            }
            return t;
        }
        return null;
    }

    // Snapshot just the tracks affected in this dispatch. Holding their
    // slots until completion also keeps the command-cycle guard intact.
    fn touch(scene: *Scene, t: *Track) void {
        if (t.touched) return;
        t.previous_visible = t.visible;
        t.previous_playing = t.playing;
        t.touched = true;
        t.next_touched = scene.touched;
        scene.touched = t;
    }

    fn finish(scene: *Scene) bool {
        var changed = false;
        while (scene.touched) |t| {
            scene.touched = t.next_touched;
            t.touched = false;
            t.commanded = false;
            // A return to the original pose needs no redraw. A transition
            // to a held still still matters to an animation wait.
            if (t.previous_visible != t.visible or t.previous_playing != t.playing) changed = true;
            scene.recycle(t);
        }
        scene.prune();
        return changed;
    }

    fn advance(scene: *Scene, now: u64, immediate: ?*Track) !bool {
        errdefer _ = scene.finish();
        var first = immediate;
        while (first orelse scene.popDue(now)) |t| {
            first = null;
            const at = t.due.?;
            scene.touch(t);
            if (!t.playing) {
                t.clock = at +| t.interval.period;
                t.due = t.clock;
                const n = t.interval.chance;
                if (n == 0 or scene.prng.random().uintLessThan(u32, n) == 0) scene.begin(t, at);
                scene.rearm(t, at);
            } else try scene.execute(t, at, now);
        }
        return scene.finish();
    }

    fn execute(scene: *Scene, t: *Track, at: u64, now: u64) !void {
        t.due = null;
        scene.step(t, at, now) catch |err| {
            // A nested start may need a new slot. Keep its caller
            // at the unexecuted pattern, with a retryable deadline.
            t.due = at;
            scene.enqueue(t);
            return err;
        };
        scene.rearm(t, at);
    }

    fn rearm(scene: *Scene, t: *Track, at: u64) void {
        if (at == std.math.maxInt(u64)) {
            t.due = null;
            t.playing = false;
        } else scene.enqueue(t);
    }

    fn step(scene: *Scene, t: *Track, at: u64, now: u64) !void {
        const p = t.anim.patterns[t.cursor];
        const command_pattern = is(p.method, "start") or is(p.method, "stop") or
            is(p.method, "parallelstart") or is(p.method, "parallelstop") or
            is(p.method, "alternativestart") or is(p.method, "alternativestop");
        const draw = !command_pattern and !is(p.method, "insert");
        if (command_pattern) {
            try scene.control(p, at);
            if (!t.playing) return;
        } else if (draw) {
            if (is(p.target, "-2")) {
                for (scene.tracks.values()) |other| {
                    if (other == t or (!other.playing and other.visible == null)) continue;
                    scene.touch(other);
                    scene.stopTrack(other);
                }
            }
            scene.setVisible(t, if (is(p.target, "-1") or is(p.target, "-2")) null else p.id);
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

    fn control(scene: *Scene, p: model.Pattern, at: u64) !void {
        const start_action = std.ascii.endsWithIgnoreCase(p.method, "start");
        const choose = std.ascii.startsWithIgnoreCase(p.method, "alternative");
        const single = is(p.method, "start") or is(p.method, "stop");
        var names = std.mem.tokenizeAny(u8, p.target, if (single) "()," else "(),[].");
        if (start_action and !single and !choose) {
            // Reserve the whole parallel start before applying any part of
            // it. finish() recycles the unused slots if acquisition fails.
            var preflight = names;
            while (preflight.next()) |name| {
                const id = scene.resolveId(name) orelse continue;
                const target = try scene.acquire(id) orelse continue;
                scene.touch(target);
            }
        }
        var picked: ?u32 = null;
        var count: usize = 0;
        while (names.next()) |name| {
            const id = scene.resolveId(name) orelse continue;
            if (scene.catalog.lookup(id) == null) continue;
            if (choose) {
                count += 1;
                if (scene.prng.random().uintLessThan(usize, count) == 0) picked = id;
            } else {
                try scene.command(id, start_action, at);
                if (single) break;
            }
        }
        if (picked) |id| try scene.command(id, start_action, at);
    }

    fn command(scene: *Scene, id: u32, play: bool, at: u64) !void {
        const target = if (play) try scene.acquire(id) orelse return else scene.tracks.get(id) orelse return;
        scene.touch(target);
        if (!play) return scene.stopTrack(target);
        // Each target may enter the queue through a control only once
        // per dispatch. Self-start and cyclic fan-out cannot grow the queue.
        if (!target.enabled or target.playing or target.commanded) return;
        target.commanded = true;
        scene.start(target, at);
    }
};

const testing = std.testing;
const g = testing.allocator;

fn fixture(arena: Allocator, body: Bytes) !*const model.Surface {
    const text = try std.mem.concat(arena, u8, &.{ "descript\n{\nversion,1\n}\nsurface7\n{\n", body, "\n}\n" });
    const shell = try @import("../surface/shell.zig").parse(arena, &.{.{ .name = "surfaces.txt", .text = text }}, &.{});
    return shell.surfaces.getPtr(7) orelse error.MissingFixture;
}

fn expectFrames(m: *const Motion, scope: u32, expected: []const model.Frame) !void {
    const frames = try m.frames(g, scope);
    defer g.free(frames);
    try testing.expectEqualSlices(model.Frame, expected, frames);
}

test "bracketed start draws one alternative even with repeated and unknown animation IDs" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    const s = try fixture(pool.allocator(),
        \\animation2000.interval,none
        \\animation2000.pattern0,start,[2001.2001.2001.9999.2011]
        \\animation2001.interval,none
        \\animation2001.pattern0,overlay,5,0
        \\animation2011.interval,none
        \\animation2011.pattern0,overlay,6,0
    );
    var m: Motion = .{};
    defer m.deinit(g);
    var seen = [_]bool{ false, false };
    for (0..64) |n| {
        try m.setSurface(g, 0, s, n);
        try m.trigger(g, 0, "2000", n);
        const frames = try m.frames(g, 0);
        defer g.free(frames);
        try testing.expectEqual(1, frames.len);
        switch (frames[0].animation) {
            2001 => seen[0] = true,
            2011 => seen[1] = true,
            else => return error.WrongAnimation,
        }
    }
    try testing.expect(seen[0] and seen[1]);
}

test "motion visual bursts decline controls, global clears and overdue work without side effects" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    const s = try fixture(pool.allocator(),
        \\animation1.interval,never
        \\animation1.pattern0,overlay,5,0
        \\animation1.pattern1,overlay,-1,10
        \\animation2.interval,never
        \\animation2.pattern0,overlay,-2,0
        \\animation3.interval,never
        \\animation3.pattern0,stop,1
        \\animation4.interval,never
        \\animation4.pattern0,overlay,6,0
        \\animation4.pattern1,start,2
        \\animation5.interval,never
        \\animation5.pattern0,overlay,6,0
        \\animation5.pattern1,overlay,7,1
        \\animation5.pattern2,overlay,8,1
        \\animation6.interval,talk,1
        \\animation6.pattern0,overlay,7,0
        \\animation7.interval,never
        \\animation7.pattern0,overlay,8,0
    );
    var m: Motion = .{};
    defer m.deinit(g);
    try m.setSurface(g, 0, s, 0);
    try testing.expect(try m.triggerVisual(0, 1, 0));
    for ([_]u32{ 2, 3, 4, 5, 6, 99 }) |id| try testing.expect(!try m.triggerVisual(0, id, 1));
    try testing.expect(!try m.triggerVisual(0, 7, 10));
    try expectFrames(&m, 0, &.{.{ .animation = 1, .pattern = 0 }});
    try testing.expectEqual(@as(?u64, 10), m.next());
    try m.trigger(g, 0, "7", 10);
    try expectFrames(&m, 0, &.{.{ .animation = 7, .pattern = 0 }});
    try m.trigger(g, 0, "2", 10);
    try expectFrames(&m, 0, &.{});
}

test "motion visual draws keep paused deadlines, zero-wait seams and terminal clears" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    const s = try fixture(pool.allocator(),
        \\animation1.interval,never
        \\animation1.pattern0,overlay,5,0
        \\animation1.pattern1,overlay,-1,0
        \\animation2.interval,never
        \\animation2.pattern0,overlay,-1,0
    );
    var m: Motion = .{};
    defer m.deinit(g);
    try m.setSurface(g, 0, s, 0);
    try m.pause(0, "1", 4);
    try testing.expect(try m.triggerVisual(0, 1, 6));
    try expectFrames(&m, 0, &.{});
    try testing.expectEqual(null, m.next());
    try m.unpause(0, "1", 10);
    try expectFrames(&m, 0, &.{.{ .animation = 1, .pattern = 0 }});
    try testing.expectEqual(@as(?u64, 11), m.next());
    try testing.expect(try m.tick(g, 11));
    try testing.expect(try m.triggerVisual(0, 2, 15));
    try expectFrames(&m, 0, &.{});
    try testing.expect(!m.running(0, "2"));
    try testing.expect(try m.triggerVisual(0, 1, 20));
    try expectFrames(&m, 0, &.{.{ .animation = 1, .pattern = 0 }});
    try testing.expect(try m.tick(g, 21));
    try expectFrames(&m, 0, &.{});
}

test "motion sparse scopes replay at completion and retain dormant adjustments" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    var m: Motion = .{};
    defer m.deinit(g);
    const s = try fixture(pool.allocator(),
        \\animation4.interval,never
        \\animation4.pattern0,overlay,9,0
        \\animation4.pattern1,overlay,-1,30
        \\animation500000.interval,never
        \\animation500000.name,blink
        \\animation500000.pattern3,overlay,6,0
        \\animation500000.pattern9,overlay,-1,30
    );
    for ([_]u32{ 1, 42 }) |scope| {
        try m.setSurface(g, scope, s, 0);
        try m.trigger(g, scope, "blink", 0);
    }
    try m.pause(42, "4", 20);
    try m.setOffset(42, 4, .{ .x = -6 }, false);
    try testing.expect(try m.triggerVisual(42, 4, 20));
    try m.trigger(g, 1, "500000", 30);
    try testing.expect(try m.tick(g, 30));
    try expectFrames(&m, 1, &.{.{ .animation = 500000, .pattern = 3 }});
    try expectFrames(&m, 42, &.{});
    try testing.expectEqual(@as(?u64, 60), m.next());
    try m.unpause(42, "4", 32);
    try expectFrames(&m, 42, &.{.{ .animation = 4, .pattern = 0, .offset = .{ .x = -6 } }});
    try testing.expect(try m.tick(g, 62));
    try expectFrames(&m, 1, &.{});
    try m.trigger(g, 42, "blink", 63);
    try testing.expect(try m.triggerVisual(42, 4, 63));
    try expectFrames(&m, 42, &.{
        .{ .animation = 4, .pattern = 0, .offset = .{ .x = -6 } },
        .{ .animation = 500000, .pattern = 3 },
    });
    try m.resetAdjustments(42, 64);
    m.stop(42, "blink");
    try expectFrames(&m, 42, &.{.{ .animation = 4, .pattern = 0 }});
    try testing.expect(try m.tick(g, 93));
    try testing.expectEqual(null, m.next());
}

test "motion repeated requests preserve delayed passes and expire independent layers in either ID order" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    const s = try fixture(pool.allocator(),
        \\animation1.interval,never
        \\animation1.pattern0,overlay,5,0
        \\animation1.pattern1,overlay,-1,57
        \\animation2.interval,never
        \\animation2.pattern0,overlay,6,0
        \\animation2.pattern1,overlay,-1,57
        \\animation3.interval,never
        \\animation3.name,late
        \\animation3.pattern0,overlay,7,40
        \\animation3.pattern1,overlay,8,17
    );
    var m: Motion = .{};
    defer m.deinit(g);
    for ([_]u32{ 1, 2 }) |id| {
        try m.setSurface(g, id, s, 0);
        try testing.expect(try m.triggerVisual(id, id, 0));
        try testing.expect(try m.triggerVisual(id, id, 28));
        try m.trigger(g, id, if (id == 1) "2" else "1", 57);
        try expectFrames(&m, id, &.{.{ .animation = 3 - id, .pattern = 0 }});
    }
    try m.setSurface(g, 0, s, 100);
    try m.trigger(g, 0, "late", 100);
    try testing.expect(try m.triggerVisual(0, 3, 125));
    try testing.expect(try m.tick(g, 140));
    try expectFrames(&m, 0, &.{.{ .animation = 3, .pattern = 0 }});
    try m.trigger(g, 0, "late", 150);
    try testing.expect(try m.tick(g, 157));
    try testing.expect(!m.running(0, "late"));
    try expectFrames(&m, 0, &.{.{ .animation = 3, .pattern = 1 }});
    try testing.expect(try m.triggerVisual(0, 2, 160));
    try testing.expect(try m.triggerVisual(0, 1, 161));
    try expectFrames(&m, 0, &.{
        .{ .animation = 1, .pattern = 0 },
        .{ .animation = 2, .pattern = 0 },
        .{ .animation = 3, .pattern = 1 },
    });
}

test "motion shared animation ranges reuse the name index but distinguish slice lengths" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    var animations: [64]model.Animation = undefined;
    for (&animations, 0..) |*anim, i| anim.* = .{
        .id = @intCast(i),
        .interval = "never",
        .name = try std.fmt.allocPrint(pool.allocator(), "overlay{d}", .{i}),
    };
    var buffer: [64 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const a = fixed.allocator();
    var m: Motion = .{};
    defer m.deinit(a);
    var poses: [64]model.Surface = undefined;
    for (&poses, 0..) |*pose, i| {
        pose.* = .{ .id = @intCast(i), .animations = &animations };
        try m.setSurface(a, 0, pose, 0);
        try testing.expectEqual(@as(?u32, 63), m.resolveId(0, "overlay63"));
    }
    const subset: model.Surface = .{ .id = 100, .animations = animations[0..10] };
    try m.setSurface(a, 0, &subset, 0);
    try testing.expectEqual(null, m.resolveId(0, "overlay63"));
    try testing.expectEqual(@as(?u32, 9), m.resolveId(0, "overlay9"));
}

test "motion cannot strand a delayed or visible track when timer allocation fails" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    const s = try fixture(pool.allocator(),
        \\animation1.interval,never
        \\animation1.pattern0,overlay,5,0
        \\animation1.pattern1,overlay,-1,25
        \\animation2.interval,never
        \\animation2.pattern0,overlay,6,25
        \\animation2.pattern1,overlay,-1,25
    );
    for ([_]Bytes{ "1", "2" }) |id| {
        var failures: usize = 0;
        while (true) : (failures += 1) {
            var failing = testing.FailingAllocator.init(g, .{});
            const a = failing.allocator();
            var m: Motion = .{};
            defer m.deinit(a);
            try m.setSurface(a, 0, s, 0);
            failing.fail_index = failing.alloc_index + failures;
            m.trigger(a, 0, id, 0) catch |err| {
                try testing.expectEqual(error.OutOfMemory, err);
                try testing.expectEqual(null, m.next());
                try testing.expect(!m.running(0, "1") and !m.running(0, "2"));
                try expectFrames(&m, 0, &.{});
                failing.fail_index = std.math.maxInt(usize);
                try m.trigger(a, 0, id, 0);
            };
            try testing.expectEqual(@as(?u64, 25), m.next());
            _ = try m.tick(a, 50);
            try expectFrames(&m, 0, &.{});
            try testing.expectEqual(null, m.next());
            if (!failing.has_induced_failure) break;
        }
    }
}

test "motion retries a delayed nested start after allocation failure without losing its clock" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    var body: std.ArrayList(u8) = .empty;
    try body.appendSlice(arena.allocator(),
        \\animation0.interval,never
        \\animation0.pattern0,overlay,1,5
        \\animation0.pattern1,parallelstart,[1.2.3.4.5.6.7.8.9.10.11.12.13.14.15.16.17.18.19.20]
    );
    for (1..21) |id| try body.print(arena.allocator(), "\nanimation{d}.interval,never\nanimation{d}.pattern0,overlay,8,10", .{ id, id });
    const s = try fixture(arena.allocator(), body.items);
    var failing = testing.FailingAllocator.init(g, .{});
    const a = failing.allocator();
    var m: Motion = .{};
    defer m.deinit(a);
    try m.setSurface(a, 0, s, 0);
    try m.trigger(a, 0, "0", 0);
    try testing.expect(try m.tick(a, 5));
    failing.fail_index = failing.alloc_index;
    failing.resize_fail_index = failing.resize_index;
    try testing.expectError(error.OutOfMemory, m.tick(a, 6));
    try testing.expectEqual(@as(?u64, 6), m.next());
    failing.fail_index = std.math.maxInt(usize);
    failing.resize_fail_index = std.math.maxInt(usize);
    _ = try m.tick(a, 6);
    try testing.expectEqual(@as(?u64, 16), m.next());
    try testing.expect(try m.tick(a, 16));
    const frames = try m.frames(g, 0);
    defer g.free(frames);
    try testing.expectEqual(21, frames.len);
    try testing.expectEqual(20, frames[20].animation);
    try testing.expectEqual(null, m.next());
}

test "motion cycles through a shared manual library with memory bounded by simultaneous playback" {
    const animations = try g.alloc(model.Animation, 4096);
    defer g.free(animations);
    for (animations, 0..) |*anim, i| anim.* = .{
        .id = @intCast(i),
        .interval = "never",
        .patterns = &.{
            .{ .id = 2, .method = "overlay", .target = "5" },
            .{ .id = 4, .method = "overlay", .target = "-1", .wait_min_ms = 10, .wait_max_ms = 10 },
        },
    };
    const surface: model.Surface = .{ .id = 1, .animations = animations };
    var buffer: [128 * 1024]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&buffer);
    const a = fixed.allocator();
    var m: Motion = .{};
    defer m.deinit(a);
    for (0..8) |scope| try m.setSurface(a, @intCast(scope), &surface, 0);
    for (0..animations.len) |i| {
        const scope: u32 = @intCast(i % 8);
        const now = i * 2;
        _ = try m.tick(a, now);
        try testing.expect(try m.triggerVisual(scope, @intCast(i), now));
        try expectFrames(&m, scope, &.{.{ .animation = @intCast(i), .pattern = 2 }});
    }
    try testing.expect(try m.tick(a, 8200));
    for (0..8) |scope| try expectFrames(&m, @intCast(scope), &.{});
    try testing.expectEqual(null, m.next());
}

test "motion an earlier deadline interrupts an ordered timer run after partial expiry" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    var m: Motion = .{};
    defer m.deinit(g);
    const s = try fixture(pool.allocator(),
        \\animation1.interval,never
        \\animation1.pattern0,overlay,1,10
        \\animation2.interval,never
        \\animation2.pattern0,overlay,2,20
        \\animation3.interval,never
        \\animation3.pattern0,overlay,3,30
        \\animation4.interval,never
        \\animation4.pattern0,overlay,4,5
    );
    try m.setSurface(g, 0, s, 0);
    for (1..4) |id| try testing.expect(try m.triggerVisual(0, @intCast(id), 0));
    try testing.expect(try m.tick(g, 10));
    try testing.expect(try m.triggerVisual(0, 4, 10));
    try testing.expectEqual(@as(?u64, 15), m.next());
    try testing.expect(try m.tick(g, 15));
    try expectFrames(&m, 0, &.{ .{ .animation = 1, .pattern = 0 }, .{ .animation = 4, .pattern = 0 } });
    m.stop(0, "1");
    try testing.expectEqual(@as(?u64, 20), m.next());
    try testing.expect(try m.tick(g, 30));
    try expectFrames(&m, 0, &.{
        .{ .animation = 2, .pattern = 0 },
        .{ .animation = 3, .pattern = 0 },
        .{ .animation = 4, .pattern = 0 },
    });
    try testing.expectEqual(null, m.next());
}

test "motion nested commands can grow the live set and cancel peers at the same deadline" {
    var pool = std.heap.ArenaAllocator.init(g);
    defer pool.deinit();
    var m: Motion = .{};
    defer m.deinit(g);
    const s = try fixture(pool.allocator(),
        \\animation1.interval,never
        \\animation1.pattern0,parallelstart,[3.2]
        \\animation2.interval,never
        \\animation2.pattern0,stop,3
        \\animation2.pattern1,start,4
        \\animation3.interval,never
        \\animation3.pattern0,overlay,-2,0
        \\animation4.interval,never
        \\animation4.pattern1,overlay,4,0
    );
    try m.setSurface(g, 0, s, 0);
    try m.trigger(g, 0, "1", 0);
    try expectFrames(&m, 0, &.{.{ .animation = 4, .pattern = 1 }});
    try testing.expectEqual(null, m.next());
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
    try m.pause(0, "1", 40);
    try m.pause(0, "1", 50);
    try testing.expectEqual(@as(?u64, 60), m.next());
    _ = try m.tick(g, 2000);
    try expectFrames(&m, 0, &.{ .{ .animation = 1, .pattern = 0 }, .{ .animation = 2, .pattern = 0 } });
    try testing.expectEqual(null, m.next());
    try m.unpause(0, "1", 2000);
    try testing.expectEqual(@as(?u64, 2060), m.next());
    _ = try m.tick(g, 2060);
    try testing.expect(!m.running(0, "1"));
    try testing.expectEqual(@as(?u64, 2960), m.next());
    try m.pause(0, "1", 2100);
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
    try m.setBinds(2, &.{ 1, 2 }, 50);
    try m.setBinds(2, &.{ 1, 2 }, 65);
    try testing.expectEqual(@as(?u64, 70), m.next());
    _ = try m.tick(g, 70);
    try expectFrames(&m, 2, &.{.{ .animation = 1, .pattern = 0 }});
    try m.setBinds(2, &.{2}, 71);
    try m.talk(2, 2, 80);
    try expectFrames(&m, 2, &.{.{ .animation = 3, .pattern = 0 }});
    try m.talk(2, 1, 90);
    try m.endTalk(0, 95);
    try m.endTalk(2, 95);
    try m.yenE(100);
    try expectFrames(&m, 0, &.{.{ .animation = 6, .pattern = 0 }});
    try expectFrames(&m, 2, &.{ .{ .animation = 3, .pattern = 0 }, .{ .animation = 4, .pattern = 0 }, .{ .animation = 5, .pattern = 0 }, .{ .animation = 6, .pattern = 0 } });
}
