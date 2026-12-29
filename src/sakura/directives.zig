const std = @import("std");
const t = @import("../live_types.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const testing = std.testing;

const Command = struct {
    kind: @FieldType(t.Directive, "kind"),
    target: enum { local, ghost, plugin } = .local,
    timer: bool = false,
};

const commands = std.StaticStringMap(Command).initComptime(.{
    .{ "embed", Command{ .kind = .embed } },
    .{ "embedrestart", Command{ .kind = .embedrestart } },
    .{ "raise", Command{ .kind = .raise } },
    .{ "raiseother", Command{ .kind = .raise, .target = .ghost } },
    .{ "raiseplugin", Command{ .kind = .raise, .target = .plugin } },
    .{ "notify", Command{ .kind = .notify } },
    .{ "notifyother", Command{ .kind = .notify, .target = .ghost } },
    .{ "notifyplugin", Command{ .kind = .notify, .target = .plugin } },
    .{ "timerraise", Command{ .kind = .raise, .timer = true } },
    .{ "timerraiseother", Command{ .kind = .raise, .target = .ghost, .timer = true } },
    .{ "timerraiseplugin", Command{ .kind = .raise, .target = .plugin, .timer = true } },
    .{ "timernotify", Command{ .kind = .notify, .timer = true } },
    .{ "timernotifyother", Command{ .kind = .notify, .target = .ghost, .timer = true } },
    .{ "timernotifyplugin", Command{ .kind = .notify, .target = .plugin, .timer = true } },
});

fn safeFields(args: []const Bytes) bool {
    for (args) |arg| if (std.mem.findAny(u8, arg, "\r\n\x00") != null) return false;
    return true;
}

fn decimal(s: Bytes) ?u64 {
    if (s.len == 0 or std.mem.findNone(u8, s, "0123456789") != null) return null;
    return std.fmt.parseUnsigned(u64, s, 10) catch null;
}

fn interval(ms: u64) u64 {
    return if (ms == 0) 0 else @max(ms, 50);
}

/// Decode one ! token. All returned strings and the reference list borrow args.
pub fn parse(args: []const Bytes, external: bool) !?t.Directive {
    if (args.len == 0) return null;
    const cmd = commands.get(args[0]) orelse return null;
    const target_at: usize = if (cmd.timer) 3 else 1;
    const id_at = target_at + @as(usize, @intFromBool(cmd.target != .local));
    if (args.len <= id_at or args[id_at].len == 0 or !safeFields(args[target_at..])) return null;
    const target = if (cmd.target != .local) args[target_at] else null;
    if (target) |name| {
        var names = std.mem.splitScalar(u8, name, '\x01');
        while (names.next()) |part| if (part.len == 0) return null;
    }
    return .{
        .kind = cmd.kind,
        .id = args[id_at],
        .refs = args[id_at + 1 ..],
        .target = target,
        .plugin = cmd.target == .plugin,
        .external = external,
        .delay = if (cmd.timer) interval(decimal(args[1]) orelse return null) else null,
        .repeat = cmd.timer and (decimal(args[2]) orelse return null) == 0,
    };
}

/// Failure is a separate GET to the caller, even for a failed NOTIFY. Its
/// original arguments start at Reference3; never collapse holes or empties.
pub fn failure(a: Allocator, role: enum { ghost, plugin }, event: t.Event, reason: Bytes, target: ?Bytes) !t.Event {
    const args = try a.alloc(?Bytes, 3 + event.refs.len);
    args[0] = reason;
    args[1] = target;
    args[2] = event.id;
    @memcpy(args[3..], event.refs);
    return .{
        .id = switch (role) {
            .ghost => if (event.notify) "OnNotifyOtherFailure" else "OnRaiseOtherFailure",
            .plugin => if (event.notify) "OnNotifyPluginFailure" else "OnRaisePluginFailure",
        },
        .refs = args,
        .external = event.external,
        .confidential = event.confidential,
    };
}

/// SHIORI/3 ValueNotify permits only these ! command paths. Arguments are
/// still checked by the command handler, including parse for event commands.
pub fn allowedNotify(args: []const Bytes) bool {
    if (args.len == 0 or !safeFields(args)) return false;
    const verb = args[0];
    if (commands.get(verb)) |cmd| return switch (cmd.kind) {
        .raise => !cmd.timer or cmd.target != .local,
        .notify => !cmd.timer,
        .embed, .embedrestart => false,
    };
    if (std.mem.eql(u8, verb, "sound")) return true;
    if (args.len < 2) return false;
    const name = args[1];
    if (std.mem.eql(u8, verb, "get")) return std.mem.eql(u8, name, "property");
    if (std.mem.eql(u8, verb, "set")) return std.mem.eql(u8, name, "property") or
        std.mem.eql(u8, name, "trayicon") or std.mem.eql(u8, name, "trayballoon");
    if (std.mem.eql(u8, verb, "gamepad")) return std.mem.eql(u8, name, "keyassign") or
        std.mem.eql(u8, name, "keyunassign") or std.mem.eql(u8, name, "keyclear");
    return false;
}

pub const Timers = struct {
    const max_entries = 256;
    const max_bytes = 1024 * 1024;

    // Keep registration order for tied deadlines, including repeat firings.
    entries: std.ArrayList(Entry) = .empty,
    bytes: usize = 0,

    const Entry = struct {
        due: u64,
        event: t.Directive,
        data: []align(@alignOf(Bytes)) u8,
    };

    pub fn deinit(self: *Timers, gpa: Allocator) void {
        for (self.entries.items) |entry| gpa.free(entry.data);
        self.entries.deinit(gpa);
        self.* = .{};
    }

    fn remove(self: *Timers, gpa: Allocator, index: usize) void {
        const entry = self.entries.orderedRemove(index);
        self.bytes -= entry.data.len;
        gpa.free(entry.data);
    }

    pub fn set(self: *Timers, gpa: Allocator, now: u64, d: t.Directive) !void {
        const delay = interval(d.delay orelse return);
        const old = for (self.entries.items, 0..) |entry, i| {
            if (std.mem.eql(u8, entry.event.id, d.id)) break i;
        } else null;
        // A remote or private script must not replace or cancel a timer
        // registered with broader privileges, even through a different verb.
        if (old) |i| {
            const prior = self.entries.items[i].event;
            if ((d.external and !prior.external) or (d.confidential and !prior.confidential)) return;
        }
        if (delay == 0) {
            if (old) |i| self.remove(gpa, i);
            return;
        }
        if (old == null and self.entries.items.len == max_entries) return error.TimerLimitExceeded;
        const available = max_bytes - self.bytes + if (old) |i| self.entries.items[i].data.len else 0;
        var size = d.refs.len *| @sizeOf(Bytes) +| d.id.len;
        if (d.target) |target| size +|= target.len;
        for (d.refs) |ref| size +|= ref.len;
        if (size > available) return error.TimerLimitExceeded;

        // Commit a replacement only once the new data is fully owned.
        if (old == null) try self.entries.ensureUnusedCapacity(gpa, 1);
        const data = try gpa.alignedAlloc(u8, .of(Bytes), size);
        var event = snapshot(data, d);
        event.delay = delay;
        if (old) |i| self.remove(gpa, i);
        self.entries.appendAssumeCapacity(.{ .due = now +| delay, .event = event, .data = data });
        self.bytes += size;
    }

    fn earliest(self: *const Timers) ?usize {
        const entries = self.entries.items;
        if (entries.len == 0) return null;
        var first: usize = 0;
        for (entries[1..], 1..) |entry, i| {
            if (entry.due < entries[first].due) first = i;
        }
        return first;
    }

    pub fn next(self: *const Timers) ?u64 {
        return self.entries.items[self.earliest() orelse return null].due;
    }

    /// A firing is an immediate event valid for the lifetime of arena, even if
    /// its handler replaces or cancels the timer before consuming all fields.
    pub fn pop(self: *Timers, gpa: Allocator, arena: Allocator, now: u64) !?t.Directive {
        const index = self.earliest() orelse return null;
        const entry = &self.entries.items[index];
        if (entry.due > now) return null;
        const data = try arena.alignedAlloc(u8, .of(Bytes), entry.data.len);
        var result = snapshot(data, entry.event);
        if (result.repeat and now != std.math.maxInt(u64)) {
            // Skip missed periods without drifting from the original schedule.
            const period = result.delay.?;
            entry.due = now +| (period - (now - entry.due) % period);
        } else {
            self.remove(gpa, index);
        }
        result.delay = null;
        result.repeat = false;
        return result;
    }

    // One allocation for both the reference descriptors and all string bytes.
    fn snapshot(data: []align(@alignOf(Bytes)) u8, d: t.Directive) t.Directive {
        const start = d.refs.len * @sizeOf(Bytes);
        const refs = std.mem.bytesAsSlice(Bytes, data[0..start]);
        var tail: []u8 = data[start..];
        var copy = d;
        copy.id = writeField(&tail, d.id);
        if (d.target) |target| copy.target = writeField(&tail, target);
        for (refs, d.refs) |*out, ref| out.* = writeField(&tail, ref);
        copy.refs = refs;
        return copy;
    }

    fn writeField(tail: *[]u8, field: Bytes) Bytes {
        const out = tail.*[0..field.len];
        @memcpy(out, field);
        tail.* = tail.*[field.len..];
        return out;
    }
};

fn expectEvent(args: []const Bytes, external: bool) !t.Directive {
    return try parse(args, external) orelse error.TestUnexpectedResult;
}

test "event fields stay positional, including empty and option-like references" {
    const d = try expectEvent(&.{ "raiseother", "A\x01B", "custom", "", "--x", "a,b", "" }, true);
    try testing.expectEqual(.raise, d.kind);
    try testing.expectEqualDeep(@as(?Bytes, "A\x01B"), d.target);
    try testing.expect(!d.plugin and d.external and d.delay == null);
    try testing.expectEqualStrings("custom", d.id);
    try testing.expectEqualDeep(@as([]const Bytes, &.{ "", "--x", "a,b", "" }), d.refs);

    const plugin = try expectEvent(&.{ "notifyplugin", "stamp", "OnAdd" }, false);
    try testing.expectEqual(.notify, plugin.kind);
    try testing.expect(plugin.plugin and !plugin.external);
    try testing.expectEqualDeep(@as(?Bytes, "stamp"), plugin.target);
    try testing.expectEqualStrings("OnAdd", plugin.id);
    try testing.expectEqual(.embed, (try expectEvent(&.{ "embed", "inline" }, false)).kind);
    try testing.expectEqual(.embedrestart, (try expectEvent(&.{ "embedrestart", "loop" }, false)).kind);
}

test "invalid directives never fall back to another recipient or shift arguments" {
    for ([_][]const Bytes{
        &.{},
        &.{"raise"},
        &.{ "notify", "", "ref" },
        &.{ "raiseother", "ghost" },
        &.{ "notifyother", "", "Event" },
        &.{ "raiseplugin", "plugin", "", "ref" },
        &.{ "raiseother", "A\rB", "id" },
        &.{ "embed", "bad\nid" },
        &.{ "raise", "id", "bad\x00ref" },
        &.{ "timernotifyplugin", "50", "0", "plugin" },
        &.{ "timerraise", "0", "", "id" },
        &.{ "timerraise", "1_0", "1", "id" },
        &.{ "timerraise", "1", "-1", "id" },
        &.{ "timerraise", "18446744073709551616", "0", "id" },
        &.{ "timerembed", "50", "0", "id" },
        &.{ "raiseasync", "id" },
    }) |args| try testing.expect(try parse(args, false) == null);
}

test "ValueNotify only admits the documented command paths" {
    for ([_]Bytes{ "sound", "raise", "raiseother", "raiseplugin", "timerraiseother", "timerraiseplugin", "notify", "notifyother", "notifyplugin" }) |verb| {
        try testing.expect(allowedNotify(&.{verb}));
    }
    for ([_]Bytes{ "trayicon", "trayballoon", "property" }) |name| try testing.expect(allowedNotify(&.{ "set", name }));
    try testing.expect(allowedNotify(&.{ "get", "property" }));
    for ([_]Bytes{ "keyassign", "keyunassign", "keyclear" }) |name| try testing.expect(allowedNotify(&.{ "gamepad", name }));
    for ([_][]const Bytes{
        &.{},               &.{"set"},              &.{ "get", "trayicon" },      &.{ "set", "wallpaper" }, &.{ "gamepad", "other" },
        &.{"timerraise"},   &.{"timernotifyother"}, &.{"timernotifyplugin"},      &.{"timernotify"},        &.{"embed"},
        &.{"embedrestart"}, &.{"raiseextra"},       &.{ "execute", "http-post" },
    }) |args| try testing.expect(!allowedNotify(args));
}

test "timer owns arguments and emits an immediate independent snapshot on each firing" {
    const gpa = testing.allocator;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    var timers: Timers = .{};
    defer timers.deinit(gpa);
    {
        var input = "stampOnAdddata".*;
        var args = [_]Bytes{ "timernotifyplugin", "1", "0", input[0..5], input[5..10], "", input[10..] };
        try timers.set(gpa, 100, try expectEvent(&args, true));
        @memset(&input, 'x');
        @memset(&args, "changed");
    }
    try testing.expectEqual(@as(?u64, 150), timers.next());
    try testing.expect(try timers.pop(gpa, pool.allocator(), 149) == null);
    const first = try timers.pop(gpa, pool.allocator(), 150) orelse return error.TestUnexpectedResult;
    try testing.expectEqual(@as(?u64, 200), timers.next());
    const late = try timers.pop(gpa, pool.allocator(), 321) orelse return error.TestUnexpectedResult;
    try testing.expect(try timers.pop(gpa, pool.allocator(), 321) == null);
    try testing.expectEqual(@as(?u64, 350), timers.next());
    try timers.set(gpa, 321, try expectEvent(&.{ "timerraise", "0", "1", "OnAdd" }, false));
    try testing.expect(timers.next() == null);
    for ([_]t.Directive{ first, late }) |d| {
        try testing.expect(d.external and d.plugin and d.delay == null and !d.repeat);
        try testing.expectEqual(.notify, d.kind);
        try testing.expectEqualDeep(@as(?Bytes, "stamp"), d.target);
        try testing.expectEqualStrings("OnAdd", d.id);
        try testing.expectEqualDeep(@as([]const Bytes, &.{ "", "data" }), d.refs);
    }
}

test "exact ID replacement spans timer kinds and tied deadlines follow registration order" {
    const gpa = testing.allocator;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    var timers: Timers = .{};
    defer timers.deinit(gpa);
    try timers.set(gpa, 0, try expectEvent(&.{ "timerraiseplugin", "50", "0", "P", "Tick" }, false));
    try timers.set(gpa, 0, try expectEvent(&.{ "timernotify", "100", "1", "tick" }, false));
    try timers.set(gpa, 20, try expectEvent(&.{ "timerraiseother", "80", "2", "Ghost", "Tick", "new" }, false));
    try timers.set(gpa, 30, try expectEvent(&.{ "timernotifyother", "70", "1", "B", "last" }, false));
    try testing.expectEqual(@as(?u64, 100), timers.next());
    const first = try timers.pop(gpa, pool.allocator(), 100) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("tick", first.id);
    const d = try timers.pop(gpa, pool.allocator(), 100) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("Tick", d.id);
    try testing.expectEqualDeep(@as(?Bytes, "Ghost"), d.target);
    try testing.expectEqualDeep(@as([]const Bytes, &.{"new"}), d.refs);
    try testing.expect(!d.plugin and d.delay == null);
    const last = try timers.pop(gpa, pool.allocator(), 100) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("last", last.id);
    try testing.expect(timers.next() == null);
}

test "timer limits preserve earlier registrations and cancellation releases capacity" {
    const gpa = testing.allocator;
    var timers: Timers = .{};
    defer timers.deinit(gpa);
    for (0..Timers.max_entries) |i| {
        var buf: [32]u8 = undefined;
        const id = try std.fmt.bufPrint(&buf, "{d}", .{i});
        try timers.set(gpa, 0, .{ .kind = .raise, .id = id, .delay = 100 });
    }
    const extra: t.Directive = .{ .kind = .notify, .id = "extra", .delay = 50 };
    try testing.expectError(error.TimerLimitExceeded, timers.set(gpa, 0, extra));
    const oversized = try gpa.alloc(u8, Timers.max_bytes);
    defer gpa.free(oversized);
    try testing.expectError(error.TimerLimitExceeded, timers.set(gpa, 0, .{
        .kind = .raise,
        .id = "0",
        .delay = 50,
        .refs = &.{oversized},
    }));
    try testing.expectEqual(@as(?u64, 100), timers.next());
    try timers.set(gpa, 0, .{ .kind = .raise, .id = "0", .delay = 0 });
    try timers.set(gpa, 0, extra);
    try testing.expectEqual(@as(?u64, 50), timers.next());
}

test "saturated deadline cannot wrap or re-fire forever" {
    const gpa = testing.allocator;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    var timers: Timers = .{};
    defer timers.deinit(gpa);
    const end = std.math.maxInt(u64);
    try timers.set(gpa, end - 10, try expectEvent(&.{ "timerraise", "60", "0", "final" }, false));
    try testing.expectEqual(@as(?u64, end), timers.next());
    const final = try timers.pop(gpa, pool.allocator(), end) orelse return error.TestUnexpectedResult;
    try testing.expectEqualStrings("final", final.id);
    try testing.expect(timers.next() == null);
}
