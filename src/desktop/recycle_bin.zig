//! Only aggregate counts leave the native reader. A missing reading isn't
//! evidence of an empty bin and must not erase the previous delta baseline.
const std = @import("std");
const builtin = @import("builtin");
const t = @import("../live_types.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = t.Bytes;

pub const Snapshot = struct {
    count: u64,
    bytes: u64,

    pub fn initial(self: Snapshot, a: Allocator) !t.Event {
        return (Change{ .before = null, .after = self }).status(a);
    }
};

const Change = struct {
    before: ?Snapshot,
    after: Snapshot,

    pub fn status(self: Change, a: Allocator) !t.Event {
        return report(a, "OnRecycleBinStatusUpdate", self.before orelse self.after, self.after, true, "", self.before == null);
    }
};

pub const Completion = struct {
    before: ?Snapshot,
    after: ?Snapshot,
    completed: bool = false,

    /// Publish external observations in order before reporting the command.
    /// A completed Shell operation already reports its own final delta.
    pub fn statusSnapshots(self: Completion) [2]?Snapshot {
        return .{ self.before, if (self.completed or std.meta.eql(self.before, self.after)) null else self.after };
    }

    pub fn event(self: Completion, a: Allocator, own: bool, name: Bytes, encoding: Bytes) !t.Event {
        const success = self.completed and self.before != null and self.before.?.count > 0 and
            self.after != null and self.after.?.count == 0 and self.after.?.bytes == 0;
        const id = if (own) "OnRecycleBinEmpty" else "OnRecycleBinEmptyFromOther";
        return report(a, id, self.before, self.after, success, sender(name, encoding), false);
    }

    fn sender(name: Bytes, encoding: Bytes) Bytes {
        if (name.len > 4096 or std.mem.findAny(u8, name, "\x00\r\n") != null) return "";
        @import("../charset.zig").check(name, encoding) catch return "";
        return name;
    }
};

fn report(a: Allocator, id: Bytes, before: ?Snapshot, after: ?Snapshot, success: bool, name: Bytes, notify: bool) !t.Event {
    const refs = try a.dupe(?Bytes, &.{ "", "", "", "", if (success) "1" else "0", name });
    if (after) |now| {
        refs[0] = try a.print("{d}", .{now.count});
        refs[1] = try a.print("{d}", .{now.bytes});
        if (before) |old| {
            refs[2] = try a.print("{d}", .{@as(i128, now.count) - old.count});
            refs[3] = try a.print("{d}", .{@as(i128, now.bytes) - old.bytes});
        }
    }
    return .{ .id = id, .refs = refs, .notify = notify, .external = true, .confidential = true };
}

pub const History = struct {
    previous: ?Snapshot = null,

    pub fn observe(self: *History, reading: ?Snapshot) ?Change {
        const now = reading orelse return null;
        const before = self.previous;
        if (before) |old| if (std.meta.eql(old, now)) return null;
        self.previous = now;
        return .{ .before = before, .after = now };
    }
};

/// The launch option allows one *question*, not an operation. A decline or
/// an unavailable dialog consumes it just as an affirmative answer does.
pub const Gate = struct {
    enabled: bool = false,

    pub fn take(self: *Gate, headless: bool, before: ?Snapshot) bool {
        if (!self.enabled or headless or (before orelse return false).count == 0) return false;
        self.enabled = false;
        return true;
    }

    pub fn valid(offered: Snapshot, current: ?Snapshot, start: u64, now: u64) bool {
        return now >= start and now - start < 60_000 and std.meta.eql(offered, current orelse return false);
    }
};

fn read(io: Io) ?Snapshot {
    // No unit test (including integration fixtures launching a supervisor)
    // may inspect the operator's real bin.
    if (builtin.is_test) return null;
    switch (builtin.os.tag) {
        .windows => return @import("../platform/recycle_windows.zig").snapshot(),
        .linux => {
            var storage: [std.fs.max_path_bytes]u8 = undefined;
            var fixed = std.heap.FixedBufferAllocator.init(&storage);
            const root = @import("../explorer/trash_linux.zig").dataHome(fixed.allocator()) catch return null;
            return @import("../platform/recycle_linux.zig").snapshot(io, root) catch null;
        },
        else => return null,
    }
}

pub const Monitor = struct {
    current: ?Snapshot = null,
    next: u64 = 0,
    thread: ?std.Thread = null,
    ready: std.atomic.Value(bool) = .init(false),
    pending: ?Snapshot = null,

    pub fn close(self: *Monitor) void {
        if (self.thread) |thread| thread.join();
        self.thread = null;
    }

    fn probe(self: *Monitor, io: Io) void {
        self.pending = read(io);
        self.ready.store(true, .release);
    }

    /// Startup and operation boundaries must not reuse an older queued
    /// sample. All other reads happen off the UI/SHIORI threads.
    pub fn refresh(self: *Monitor, io: Io, now: u64) ?Snapshot {
        self.close();
        self.next = now +| 3000;
        self.current = read(io);
        return self.current;
    }

    /// Even a denied command reports the current totals, never the cache.
    pub fn begin(self: *Monitor, io: Io, now: u64) Completion {
        const offered = self.refresh(io, now);
        return .{ .before = offered, .after = offered };
    }

    pub fn poll(self: *Monitor, io: Io, now: u64) !?Snapshot {
        if (self.thread != null) {
            if (!self.ready.load(.acquire)) return null;
            self.close();
            self.current = self.pending;
            return self.current;
        }
        if (now >= self.next) {
            self.next = now +| 3000;
            self.ready.store(false, .release);
            self.thread = try std.Thread.spawn(.{}, probe, .{ self, io });
        }
        return null;
    }
};

const testing = std.testing;

test {
    if (builtin.os.tag == .linux) _ = @import("../platform/recycle_linux.zig");
}

test "recycle bin baseline, silent duplicates, unavailable probes and opposite signed deltas" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var history: History = .{};
    const large: Snapshot = .{ .count = 1, .bytes = 18446744073709551615 };
    const first = try history.observe(large).?.status(a);
    try testing.expect(first.notify and first.external and first.confidential);
    try testing.expectEqualStrings("OnRecycleBinStatusUpdate", first.id);
    try expectFields(first, .{ "1", "18446744073709551615", "0", "0", "1", "" });
    try testing.expect(history.observe(null) == null);
    try testing.expect(history.observe(large) == null);
    const next = try history.observe(.{ .count = 2, .bytes = 0 }).?.status(a);
    try testing.expect(!next.notify);
    try expectFields(next, .{ "2", "0", "1", "-18446744073709551615", "1", "" });
    try expectFields(try history.observe(.{ .count = 2, .bytes = 54 }).?.status(a), .{ "2", "54", "0", "54", "1", "" });
}

test "recycle bin denied requests never return cached counts when a new reading is unavailable" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var monitor = Monitor{ .current = .{ .count = 9, .bytes = 92 }, .next = 5000 };
    // Native probes are unavailable in tests. Even within the poll interval,
    // neither the requester nor its peers should receive the old statistics.
    const denied = monitor.begin(testing.io, 1200);
    for ([_]bool{ true, false }) |own| {
        try expectFields(try denied.event(a, own, "A", "UTF-8"), .{ "", "", "", "", "0", "A" });
    }
}

test "recycle bin changes during declined consent precede failure without a duplicate on the next poll" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const offered: Snapshot = .{ .count = 5, .bytes = 123 };
    const changed: Snapshot = .{ .count = 6, .bytes = 193 };
    var history = History{ .previous = .{ .count = 4, .bytes = 150 } };
    const declined = Completion{ .before = offered, .after = changed };
    const observations = declined.statusSnapshots();
    const prior = try history.observe(observations[0]).?.status(a);
    try expectFields(prior, .{ "5", "123", "1", "-27", "1", "" });
    const during = try history.observe(observations[1]).?.status(a);
    try testing.expectEqualStrings("OnRecycleBinStatusUpdate", during.id);
    try expectFields(during, .{ "6", "193", "1", "70", "1", "" });
    try expectFields(try declined.event(a, true, "A", "UTF-8"), .{ "6", "193", "1", "70", "0", "A" });
    try testing.expect(history.observe(changed) == null);
    const emptied = Completion{ .before = changed, .after = .{ .count = 0, .bytes = 0 }, .completed = true };
    for (emptied.statusSnapshots()) |reading| try testing.expect(history.observe(reading) == null);
}

test "recycle bin reports only completed native success, never empty, partial, unknown or cancelled" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const full: Snapshot = .{ .count = 3, .bytes = 6000000000 };
    const zero: Snapshot = .{ .count = 0, .bytes = 0 };
    const result = Completion{ .before = full, .after = zero, .completed = true };
    const own = try result.event(a, true, "桜", "UTF-8");
    try testing.expectEqualStrings("OnRecycleBinEmpty", own.id);
    try testing.expect(!own.notify and own.external and own.confidential);
    try expectFields(own, .{ "0", "0", "-3", "-6000000000", "1", "桜" });
    const peer = try result.event(a, false, "𠀀", "CP932");
    try testing.expectEqualStrings("OnRecycleBinEmptyFromOther", peer.id);
    try expectFields(peer, .{ "0", "0", "-3", "-6000000000", "1", "" });
    const failed = [_]Completion{
        .{ .before = zero, .after = zero, .completed = true },
        .{ .before = full, .after = full, .completed = false },
        .{ .before = full, .after = zero, .completed = false },
        .{ .before = full, .after = .{ .count = 1, .bytes = 1 }, .completed = true },
        .{ .before = full, .after = null, .completed = true },
    };
    for (failed) |failure| {
        const ev = try failure.event(a, true, "A\r\nID: spoof", "UTF-8");
        try testing.expectEqualStrings("0", ev.refs[4].?);
        try testing.expectEqualStrings("", ev.refs[5].?);
    }
    try expectFields(try failed[3].event(a, false, "S", "UTF-8"), .{ "1", "1", "-2", "-5999999999", "0", "S" });
    try expectFields(try failed[4].event(a, true, "S", "UTF-8"), .{ "", "", "", "", "0", "S" });
}

fn expectFields(ev: t.Event, fields: [6]t.Bytes) !void {
    try testing.expectEqual(6, ev.refs.len);
    for (fields, ev.refs) |want, value| try testing.expectEqualStrings(want, value.?);
}

test "recycle bin approval is one use, expires and requires an unchanged nonempty snapshot" {
    var gate: Gate = .{};
    const bin: Snapshot = .{ .count = 1, .bytes = 19 };
    try testing.expect(!gate.take(false, bin));
    gate.enabled = true;
    try testing.expect(!gate.take(true, bin));
    try testing.expect(!gate.take(false, null));
    try testing.expect(!gate.take(false, .{ .count = 0, .bytes = 0 }));
    try testing.expect(gate.take(false, bin));
    try testing.expect(!gate.take(false, bin));
    try testing.expect(!Gate.valid(bin, .{ .count = 1, .bytes = 22 }, 100, 101));
    try testing.expect(!Gate.valid(bin, bin, 100, 100000));
    try testing.expect(!Gate.valid(bin, null, 100, 101));
    try testing.expect(Gate.valid(bin, bin, 100, 101));
}
