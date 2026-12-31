//! The profile owner is the sole writer. Residents get an owned snapshot;
//! their provisional boot isn't published unless configuration succeeds.
const std = @import("std");
const t = @import("../live_types.zig");
const library = @import("../library.zig");
const charset = @import("../charset.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const testing = std.testing;

const file_name = ".yassp-usage.json";
const permissions: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file;
const limit = 1024;
const eql = std.mem.eql;

pub const Kind = enum { ghost, balloon, headline, plugin };
pub const Used = struct {
    kind: Kind,
    entry: Entry,
    at_ns: u64,

    pub fn capture(io: Io, kind: Kind, entry: Entry) ?Used {
        if (!entry.valid()) return null;
        return .{ .kind = kind, .entry = entry, .at_ns = moment(io) };
    }
};

pub fn moment(io: Io) u64 {
    return @intCast(@max(0, Io.Clock.awake.now(io).nanoseconds));
}

pub const View = struct {
    ghost: []const Entry = &.{},
    balloon: []const Entry = &.{},
    headline: []const Entry = &.{},
    plugin: []const Entry = &.{},

    /// The empty root selects the public portion for shared broadcasts.
    pub fn forGhost(self: View, a: Allocator, root: Bytes) !View {
        const first = for (self.balloon, 0..) |row, i| {
            if (!row.visibleTo(root)) break i;
        } else return self;
        var result = self;
        var kept: std.ArrayList(Entry) = .empty;
        try kept.appendSlice(a, self.balloon[0..first]);
        for (self.balloon[first + 1 ..]) |row| {
            if (row.visibleTo(root)) try kept.append(a, row);
        }
        result.balloon = kept.items;
        return result;
    }

    pub fn hasPrivateBalloon(self: View, root: Bytes) bool {
        for (self.balloon) |row| {
            if (row.private_balloon == true and library.isGhostBalloon(root, row.pack.path)) return true;
        }
        return false;
    }
};

/// Never retain script selectors, arguments, user names, or plugin responses.
pub const Entry = struct {
    pack: t.Pack,
    id: Bytes = "",
    boots: u64 = 0,
    ms: u64 = 0,
    started: ?u64 = null,
    observed_ns: ?u64 = null,
    // Keep ownership even after removal or expiry of the Ghost's own MRU
    // entry. A loose --balloon path need not belong to a Ghost at all.
    private_balloon: ?bool = null,

    fn visibleTo(self: Entry, root: Bytes) bool {
        return self.private_balloon != true or library.isGhostBalloon(root, self.pack.path);
    }

    fn valid(self: Entry) bool {
        if (!std.fs.path.isAbsolute(self.pack.path) or self.pack.name.len == 0) return false;
        for ([_]Bytes{ self.pack.path, self.pack.name, self.pack.sakura, self.pack.kero, self.id }) |text| {
            if (text.len > 4096 or !std.unicode.utf8ValidateSlice(text)) return false;
            for (text) |byte| if (std.ascii.isControl(byte)) return false;
        }
        return true;
    }

    // No control bytes: JSON escaping can at most double the text size.
    fn budget(self: Entry) usize {
        return 256 + 2 * (self.pack.path.len + self.pack.name.len + self.pack.sakura.len + self.pack.kero.len + self.id.len);
    }

    fn same(self: Entry, other: Entry) bool {
        return self.private_balloon == other.private_balloon and eql(u8, self.pack.name, other.pack.name) and eql(u8, self.pack.path, other.pack.path) and
            eql(u8, self.pack.sakura, other.pack.sakura) and eql(u8, self.pack.kero, other.pack.kero) and eql(u8, self.id, other.id);
    }

    fn copy(self: Entry, a: Allocator) !Entry {
        var result: Entry = .{ .pack = .{ .path = "", .name = "" }, .boots = self.boots, .ms = self.ms, .started = self.started, .observed_ns = self.observed_ns, .private_balloon = self.private_balloon };
        errdefer result.deinit(a);
        inline for (.{ "path", "name", "sakura", "kero" }) |key|
            @field(result.pack, key) = try a.dupe(u8, @field(self.pack, key));
        result.id = try a.dupe(u8, self.id);
        return result;
    }

    fn deinit(self: Entry, a: Allocator) void {
        inline for (.{ "path", "name", "sakura", "kero" }) |key| a.free(@field(self.pack, key));
        a.free(self.id);
    }

    pub fn elapsed(self: Entry, now: u64) u64 {
        return self.ms +| (now -| (self.started orelse now));
    }
};

fn index(rows: []const Entry, path: Bytes) ?usize {
    for (rows, 0..) |row, i| if (library.samePath(row.pack.path, path)) return i;
    return null;
}

pub const Store = struct {
    lists: [4]std.ArrayList(Entry) = @splat(.empty),
    dirty: bool = false,
    resync: bool = false,

    pub fn deinit(self: *Store, gpa: Allocator) void {
        for (&self.lists) |*list| {
            for (list.items) |row| row.deinit(gpa);
            list.deinit(gpa);
        }
        self.* = .{};
    }

    pub fn view(self: *const Store) View {
        var result: View = .{};
        inline for (comptime std.meta.fieldNames(Kind), 0..) |field, i| @field(result, field) = self.lists[i].items;
        return result;
    }

    pub fn replace(self: *Store, gpa: Allocator, data: View) !void {
        var next: Store = .{};
        errdefer next.deinit(gpa);
        inline for (comptime std.meta.fieldNames(Kind), 0..) |field, i| {
            const list = &next.lists[i];
            const rows = @field(data, field);
            if (rows.len > limit) return error.InvalidHistory;
            try list.ensureTotalCapacity(gpa, rows.len);
            for (rows) |row| {
                if (!row.valid()) return error.InvalidHistory;
                list.appendAssumeCapacity(try row.copy(gpa));
            }
        }
        self.deinit(gpa);
        self.* = next;
    }

    pub fn load(self: *Store, io: Io, gpa: Allocator, scratch: Allocator, base: Bytes, installed: []const t.Pack) !void {
        const dir = try Io.Dir.openDirAbsolute(io, base, .{ .follow_symlinks = false });
        defer dir.close(io);
        const raw = library.readRegular(io, scratch, dir, file_name) catch |err| {
            if (err != error.FileNotFound) return err;
            // Older profiles have MRU paths, but no duration or boot count.
            const paths = try library.history(io, scratch, dir);
            var it = std.mem.tokenizeScalar(u8, paths, 0);
            const ghosts = &self.lists[@backingInt(Kind.ghost)];
            var bytes: usize = 0;
            while (it.next()) |path| {
                if (ghosts.items.len == limit) break;
                const pack = library.match(installed, path) orelse continue;
                const row: Entry = .{ .pack = pack };
                if (!row.valid() or index(ghosts.items, path) != null) continue;
                bytes += row.budget();
                if (bytes > maxBytes(.ghost)) break;
                try ghosts.ensureUnusedCapacity(gpa, 1);
                ghosts.appendAssumeCapacity(try row.copy(gpa));
            }
            return;
        };
        const data = try std.json.parseFromSliceLeaky(View, scratch, raw, .{});
        try self.replace(gpa, data);
        for (self.lists) |list| for (list.items) |*row| {
            row.started = null;
            row.observed_ns = null;
        };
    }

    pub fn save(self: *const Store, io: Io, scratch: Allocator, base: Bytes) !void {
        var data = self.view();
        // Monotonic timestamps belong to this run, not the next one.
        inline for (comptime std.meta.fieldNames(Kind)) |field| {
            const rows = try scratch.dupe(Entry, @field(data, field));
            for (rows) |*row| {
                row.started = null;
                row.observed_ns = null;
            }
            @field(data, field) = rows;
        }
        const raw = try std.json.Stringify.valueAlloc(scratch, data, .{ .emit_null_optional_fields = false });
        if (raw.len > 4 * 1024 * 1024) return error.FileTooBig;
        const dir = try Io.Dir.openDirAbsolute(io, base, .{ .follow_symlinks = false });
        defer dir.close(io);
        var file = try dir.createFileAtomic(io, file_name, .{ .replace = true, .permissions = permissions });
        defer file.deinit(io);
        try file.file.writeStreamingAll(io, raw);
        try file.replace(io);
    }

    // Reserve space within the shared 4 MiB file and IPC bounds even for
    // names that are much longer than typical descriptors.
    fn maxBytes(kind: Kind) usize {
        return if (kind == .ghost) 2 * 1024 * 1024 else 512 * 1024;
    }

    fn trim(gpa: Allocator, list: *std.ArrayList(Entry), kind: Kind) void {
        var bytes: usize = 0;
        for (list.items) |row| bytes += row.budget();
        var i = list.items.len;
        while ((list.items.len > limit or bytes > maxBytes(kind)) and i > 0) {
            i -= 1;
            if (list.items[i].started != null) continue;
            const old = list.orderedRemove(i);
            bytes -= old.budget();
            old.deinit(gpa);
        }
    }

    // A resident can report a use after a newer report from another resident.
    // Break equal timestamps by receipt order and never accept a future clock.
    pub fn record(self: *Store, gpa: Allocator, used: Used, received_ns: u64) !void {
        const at = @min(used.at_ns, received_ns);
        // The sender may have promoted this entry in a stale snapshot.
        // Reconcile its view even when the authoritative order won't change.
        const rows = self.lists[@backingInt(used.kind)].items;
        if (rows.len != 0 and (rows[0].observed_ns orelse 0) > at) self.resync = true;
        switch (used.kind) {
            .ghost => return, // Only a successful launch changes this list.
            .balloon => try self.selectBalloon(gpa, used.entry.pack, used.entry.private_balloon, false, at),
            .plugin, .headline => _ = try self.use(gpa, used.kind, .{ .pack = used.entry.pack, .id = used.entry.id, .observed_ns = at }),
        }
    }

    pub fn use(self: *Store, gpa: Allocator, kind: Kind, row: Entry) !bool {
        if (!row.valid()) return false;
        const list = &self.lists[@backingInt(kind)];
        const previous = index(list.items, row.pack.path);
        var pos: usize = 0;
        if (row.observed_ns) |stamp| {
            if (previous) |i| {
                const existing = &list.items[i];
                if ((existing.observed_ns orelse 0) > stamp) {
                    if (kind != .balloon) return false;
                    // Count even a late selection without moving the balloon
                    // behind another selection or replacing newer metadata.
                    existing.boots = row.boots;
                    self.dirty = true;
                    return true;
                }
            }
            while (pos < list.items.len and (list.items[pos].observed_ns orelse 0) > stamp) pos += 1;
            if (pos == limit) return false;
        }
        if (previous) |i| {
            if (list.items[i].same(row)) {
                const old = list.items[i];
                if (i == pos and kind != .ghost and old.boots == row.boots) {
                    list.items[i].observed_ns = row.observed_ns;
                    return false;
                }
                std.mem.copyBackwards(Entry, list.items[pos + 1 .. i + 1], list.items[pos..i]);
                list.items[pos] = .{ .pack = old.pack, .id = old.id, .boots = row.boots, .ms = row.ms, .started = row.started, .observed_ns = row.observed_ns, .private_balloon = old.private_balloon };
                self.dirty = true;
                return true;
            }
        } else try list.ensureUnusedCapacity(gpa, 1);
        const owned = try row.copy(gpa);
        if (previous) |i| list.orderedRemove(i).deinit(gpa);
        list.insertAssumeCapacity(pos, owned);
        trim(gpa, list, kind);
        self.dirty = true;
        return true;
    }

    pub fn boot(self: *Store, gpa: Allocator, ghost: t.Pack, balloon: t.Pack, reload: bool, now: u64) !void {
        var row: Entry = .{ .pack = ghost, .started = now, .boots = 1 };
        const ghosts = self.view().ghost;
        if (index(ghosts, ghost.path)) |i| {
            const prior = ghosts[i];
            row.ms = prior.elapsed(now);
            row.boots = if (reload and prior.boots != 0) prior.boots else prior.boots +| 1;
        }
        _ = try self.use(gpa, .ghost, row);
        try self.selectBalloon(gpa, balloon, if (library.isGhostBalloon(ghost.path, balloon.path)) true else null, reload, now *| std.time.ns_per_ms);
    }

    fn selectBalloon(self: *Store, gpa: Allocator, pack: t.Pack, private: ?bool, reload: bool, at_ns: u64) !void {
        if (pack.path.len == 0) return;
        const rows = self.view().balloon;
        const count = if (index(rows, pack.path)) |i| rows[i].boots else 0;
        _ = try self.use(gpa, .balloon, .{ .pack = pack, .boots = if (reload and count != 0) count else count +| 1, .observed_ns = at_ns, .private_balloon = private });
    }

    pub fn stop(self: *Store, path: Bytes, now: u64) void {
        const ghosts = self.lists[@backingInt(Kind.ghost)].items;
        const row = &ghosts[index(ghosts, path) orelse return];
        if (row.started == null) return;
        row.ms = row.elapsed(now);
        row.started = null;
        self.dirty = true;
    }

    pub fn move(self: *Store, gpa: Allocator, from: Bytes, to: Bytes) !void {
        if (library.samePath(from, to)) return;
        for (&self.lists, 0..) |*list, k| {
            const kind: Kind = @fromBackingInt(@intCast(k));
            var rebased = false;
            var i = list.items.len;
            while (i > 0) {
                i -= 1;
                const row = &list.items[i];
                const path = row.pack.path;
                // Private packages move with their owner, even if the Ghost
                // itself has already fallen out of the history.
                const root = if (kind == .balloon and row.private_balloon == true)
                    library.balloonRoot(path) orelse continue
                else
                    path;
                if (library.samePath(root, to)) {
                    list.orderedRemove(i).deinit(gpa);
                } else if (library.samePath(root, from)) {
                    row.pack.path = try std.mem.concat(gpa, u8, &.{ to, path[root.len..] });
                    gpa.free(path);
                    rebased = true;
                } else continue;
                self.dirty = true;
            }
            if (rebased) trim(gpa, list, kind);
        }
    }
};

pub fn basisPoints(amount: u64, total: u128) u16 {
    return if (total == 0) 0 else @intCast((@as(u128, amount) * 10000 + total / 2) / total);
}

/// Sort indices, never the MRU. All active sessions use the same time sample.
pub const Ranking = struct {
    rows: []const Entry,
    now: u64,
    order: [limit]u16 = undefined,
    len: usize = 0,
    total: u128 = 0,

    pub fn init(rows: []const Entry, now: u64) Ranking {
        var r: Ranking = .{ .rows = rows, .now = now };
        for (rows, 0..) |row, i| {
            if (row.boots == 0) continue;
            r.total += row.elapsed(now);
            r.order[r.len] = @intCast(i);
            r.len += 1;
        }
        std.mem.sortUnstable(u16, r.order[0..r.len], &r, higher);
        return r;
    }

    fn higher(r: *const Ranking, left: u16, right: u16) bool {
        const l = r.rows[left];
        const h = r.rows[right];
        const a = l.elapsed(r.now);
        const b = h.elapsed(r.now);
        if (a != b) return a > b;
        if (l.boots != h.boots) return l.boots > h.boots;
        if (!eql(u8, l.pack.name, h.pack.name)) return std.mem.lessThan(u8, l.pack.name, h.pack.name);
        return std.mem.lessThan(u8, l.pack.path, h.pack.path);
    }

    pub fn at(r: *const Ranking, i: usize) ?Entry {
        return if (i < r.len) r.rows[r.order[i]] else null;
    }

    pub fn percent(r: *const Ranking, row: Entry, buf: *[32]u8) Bytes {
        const points = basisPoints(row.elapsed(r.now), r.total);
        return std.fmt.bufPrint(buf, "{d}.{d:0>2}", .{ points / 100, points % 100 }) catch unreachable;
    }

    pub fn notify(r: *const Ranking, a: Allocator, d: t.Dispatcher, installed: []const t.Pack, encoding: Bytes) !void {
        const refs = try a.alloc(?Bytes, r.len);
        var count: usize = 0;
        for (0..r.len) |i| {
            const row = r.at(i).?;
            const p = row.pack;
            // Do not let a removed package prevent another Ghost from booting.
            // Skip unencodable titles; leave unsupported character slots empty.
            charset.check(p.name, encoding) catch |err| switch (err) {
                error.UnrepresentableCharacter => continue,
                else => return err,
            };
            const sakura = if (charset.check(p.sakura, encoding)) |_| p.sakura else |_| "";
            const kero = if (charset.check(p.kero, encoding)) |_| p.kero else |_| "";
            const status: Bytes = if (row.started != null) "boot" else if (library.match(installed, p.path) != null) "install" else "vanish";
            var buf: [32]u8 = undefined;
            refs[count] = try std.fmt.allocPrint(a, "{s}\x01{s}\x01{s}\x01{d}\x01{d}\x01{s}\x01{s}", .{
                p.name, sakura, kero, row.boots, row.elapsed(r.now) / std.time.ms_per_min, r.percent(row, &buf), status,
            });
            count += 1;
        }
        _ = try d.send(a, .{ .id = "rateofusegraph", .notify = true, .refs = refs[0..count] });
    }
};

test "profile activity keeps a running Ghost when trimming large histories and resolves ties independently of recency" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(base);
    const none: t.Pack = .{ .name = "", .path = "" };
    var log: Store = .{};
    defer log.deinit(gpa);
    try log.boot(gpa, .{ .name = "A", .path = base }, none, false, 0);
    const label: [4096]u8 = @splat('B');
    const long = &label;
    for (0..300) |i| {
        var path: [Io.Dir.max_path_bytes]u8 = undefined;
        const root = try std.fmt.bufPrint(&path, "{s}{c}{d}", .{ base, std.fs.path.sep, i });
        try log.boot(gpa, .{ .name = long, .path = root, .sakura = long, .kero = long }, none, false, 0);
        log.stop(root, 1000);
    }
    const rank = Ranking.init(log.view().ghost, 1000);
    try testing.expectEqualStrings("A", rank.at(0).?.pack.name);
    try testing.expectEqualStrings(long, rank.at(1).?.pack.name);
    try testing.expect(rank.len < 301);
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    try log.save(testing.io, pool.allocator(), base);
}

test "profile activity counts real balloon selections across Ghosts without recounting a reload" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(testing.io, ".", gpa);
    defer gpa.free(path);
    const ghost: t.Pack = .{ .name = "Pair", .path = path };
    const balloon: t.Pack = .{ .name = "Cloud", .path = path };
    var log: Store = .{};
    defer log.deinit(gpa);
    try log.boot(gpa, ghost, balloon, false, 0);
    log.stop(path, 60_000);
    try log.boot(gpa, ghost, balloon, true, 60_100);
    try testing.expectEqual(1, log.view().balloon[0].boots);
    log.stop(path, 90_000);
    try log.boot(gpa, ghost, balloon, false, 90_100);
    try testing.expectEqual(2, log.view().balloon[0].boots);
    try testing.expectEqual(2, log.view().ghost[0].boots);
}

test "private Balloon history remains visible only to its owner after a profile reopen" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const join = std.fs.path.join;
    const owner: t.Pack = .{ .name = "Twin", .path = try join(a, &.{ base, "ghost", "a" }) };
    const other: t.Pack = .{ .name = "Twin", .path = try join(a, &.{ base, "ghost", "b" }) };
    const shared: t.Pack = .{ .name = "Sky", .path = try join(a, &.{ base, "balloon", "sky" }) };
    const local: t.Pack = .{ .name = "Sky", .path = try join(a, &.{ owner.path, "Balloon", "sky" }) };
    var log: Store = .{};
    defer log.deinit(gpa);
    try log.boot(gpa, other, shared, false, 1);
    try log.boot(gpa, owner, local, false, 2);
    try log.boot(gpa, owner, local, true, 3);
    try log.save(io, a, base);
    try log.load(io, gpa, a, base, &.{ owner, other });
    const mine = try log.view().forGhost(a, owner.path);
    try testing.expectEqual(2, mine.balloon.len);
    try testing.expectEqualStrings(local.path, mine.balloon[0].pack.path);
    const theirs = try log.view().forGhost(a, other.path);
    try testing.expectEqual(1, theirs.balloon.len);
    try testing.expectEqualStrings(shared.path, theirs.balloon[0].pack.path);
}

test "group moves keep private Balloon MRU order and ownership even without a Ghost history row" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const join = std.fs.path.join;
    const from = try join(a, &.{ base, "ghost", "one" });
    const to = try join(a, &.{ base, "groups", "A", "ghost", "one" });
    const other = try join(a, &.{ base, "ghost", "one-more", "balloon", "second" });
    const shared = try join(a, &.{ base, "balloon", "second" });
    const second = try join(a, &.{ to, "Balloon", "second" });
    var log: Store = .{};
    defer log.deinit(gpa);
    try log.replace(gpa, .{ .balloon = &.{
        .{ .pack = .{ .name = "Stale", .path = second }, .private_balloon = true, .boots = 9 },
        .{ .pack = .{ .name = "Second", .path = try join(a, &.{ from, "Balloon", "second" }) }, .private_balloon = true, .boots = 3 },
        .{ .pack = .{ .name = "Shared", .path = shared } },
        .{ .pack = .{ .name = "Other", .path = other }, .private_balloon = true },
        .{ .pack = .{ .name = "First", .path = try join(a, &.{ from, "Balloon", "first" }) }, .private_balloon = true },
        .{ .pack = .{ .name = "Gone", .path = try join(a, &.{ to, "Balloon", "gone" }) }, .private_balloon = true },
    } });
    try log.move(gpa, from, to);
    try testing.expect(log.dirty);
    const rows = log.view().balloon;
    try testing.expectEqual(4, rows.len);
    try testing.expectEqualStrings(second, rows[0].pack.path);
    try testing.expectEqual(3, rows[0].boots);
    try testing.expectEqualStrings(shared, rows[1].pack.path);
    try testing.expectEqualStrings(other, rows[2].pack.path);
    try testing.expectEqualStrings(try join(a, &.{ to, "Balloon", "first" }), rows[3].pack.path);
    try testing.expectEqual(3, (try log.view().forGhost(a, to)).balloon.len);
    const old = try log.view().forGhost(a, from);
    try testing.expectEqual(1, old.balloon.len);
    try testing.expectEqualStrings(shared, old.balloon[0].pack.path);

    const grouped = try join(a, &.{ base, "groups", "A", "balloon", "second" });
    try log.move(gpa, shared, grouped);
    try testing.expectEqualStrings(grouped, log.view().balloon[1].pack.path);
    try testing.expectEqualStrings(second, log.view().balloon[0].pack.path);
}

test "profile activity late reports retain balloon counts and do not evict newer uses at the list limit" {
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    var log: Store = .{};
    defer log.deinit(gpa);
    const older: Entry = .{ .pack = .{ .name = "Cloud", .path = try std.fs.path.join(a, &.{ base, "old" }) } };
    const newest: Entry = .{ .pack = .{ .name = "Sky", .path = try std.fs.path.join(a, &.{ base, "new" }) } };
    try log.record(gpa, .{ .kind = .balloon, .entry = older, .at_ns = 20 }, 40);
    try log.record(gpa, .{ .kind = .balloon, .entry = newest, .at_ns = 30 }, 40);
    try log.record(gpa, .{ .kind = .balloon, .entry = older, .at_ns = 10 }, 40);
    try testing.expectEqualStrings("Sky", log.view().balloon[0].pack.name);
    try testing.expectEqual(2, log.view().balloon[1].boots);

    for (0..limit) |i| {
        const path = try std.fmt.allocPrint(a, "{s}{c}{d}", .{ base, std.fs.path.sep, i });
        try log.record(gpa, .{ .kind = .plugin, .entry = .{ .pack = .{ .name = "Reader", .path = path } }, .at_ns = 2 }, 4);
    }
    const lead = try a.dupe(u8, log.view().plugin[0].pack.path);
    try log.record(gpa, .{ .kind = .plugin, .entry = older, .at_ns = 1 }, 4);
    try testing.expectEqualStrings(lead, log.view().plugin[0].pack.path);
    try testing.expectEqual(limit, log.view().plugin.len);
    try testing.expectEqual(null, index(log.view().plugin, older.pack.path));
}

test "profile activity imports recent paths without inventing counters, and ignores stale running clocks" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const ghost: t.Pack = .{ .name = "First", .path = try std.fs.path.join(a, &.{ base, "first" }) };
    const newer: t.Pack = .{ .name = "Newer", .path = try std.fs.path.join(a, &.{ base, "newer" }) };
    try library.remember(io, a, base, ghost.path);
    try library.remember(io, a, base, newer.path);
    var log: Store = .{};
    defer log.deinit(gpa);
    try log.load(io, gpa, a, base, &.{ ghost, newer });
    try testing.expectEqualStrings("Newer", log.view().ghost[0].pack.name);
    var ranking = Ranking.init(log.view().ghost, 5000);
    try testing.expectEqual(0, ranking.len);
    try log.boot(gpa, ghost, .{ .name = "", .path = "" }, false, 1000);
    try log.save(io, a, base);
    var again: Store = .{};
    defer again.deinit(gpa);
    try again.load(io, gpa, a, base, &.{ ghost, newer });
    ranking = Ranking.init(again.view().ghost, 999_000);
    try testing.expectEqual(1, ranking.len);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("0.00", ranking.percent(ranking.at(0).?, &buf));
    try testing.expectEqual(0, ranking.at(0).?.elapsed(999_000));
    try tmp.dir.createDir(io, "separate", .default_dir);
    var separate: Store = .{};
    defer separate.deinit(gpa);
    try separate.load(io, gpa, a, try tmp.dir.realPathFileAlloc(io, "separate", a), &.{ghost});
    try testing.expectEqual(0, separate.view().ghost.len);
}
