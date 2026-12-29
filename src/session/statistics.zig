const std = @import("std");
const t = @import("../live_types.zig");
const history = @import("../app/history.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const testing = std.testing;

pub const max_bytes = 16 * 1024;
pub const max_graphs = 16;
const max_axes = 64;
const default_labels = [_]Bytes{ "Neuron", "NeuronM", "NeuronK", "NeuronD", "NeuronE", "Synapse" };

// Fixed decimal arithmetic avoids rejecting valid maxima such as 0.1 + 0.2
// against 0.3 or displaying binary rounding noise in calculated totals.
const scale = 1_000_000_000_000_000_000;

fn number(raw: Bytes) !i128 {
    const text = std.mem.trim(u8, raw, " \t");
    if (text.len == 0) return error.InvalidAiGraph;
    const negative = text[0] == '-';
    const digits = text[@intFromBool(negative or text[0] == '+')..];
    const dot = std.mem.findScalar(u8, digits, '.') orelse digits.len;
    const whole = digits[0..dot];
    const fraction = if (dot < digits.len) digits[dot + 1 ..] else "";
    if (whole.len + fraction.len == 0 or whole.len > 18 or fraction.len > 18) return error.InvalidAiGraph;
    var value: i128 = 0;
    for ([_]Bytes{ whole, fraction }) |part| for (part) |ch| {
        if (!std.ascii.isDigit(ch)) return error.InvalidAiGraph;
        value = value * 10 + (ch - '0');
    };
    for (fraction.len..18) |_| value *= 10;
    return if (negative) -value else value;
}

pub fn decimal(a: Allocator, value: i128) ![:0]const u8 {
    const magnitude = @abs(value);
    const fraction = magnitude % scale;
    if (fraction == 0) return a.printSentinel("{d}", .{@divTrunc(value, scale)}, 0);
    var buf: [18]u8 = undefined;
    const tail = try std.fmt.bufPrint(&buf, "{d:0>18}", .{fraction});
    return a.printSentinel("{s}{d}.{s}", .{ if (value < 0) "-" else "", magnitude / scale, std.mem.trimEnd(u8, tail, "0") }, 0);
}

pub const Axis = struct {
    label: Bytes,
    value: i128,
    addition: i128,
    maximum: i128,

    pub fn total(self: Axis) i128 {
        return self.value + self.addition;
    }

    pub fn percent(self: Axis) c_int {
        if (self.total() <= 0) return 0;
        const n: f64 = @floatFromInt(self.total());
        const limit: f64 = @floatFromInt(self.maximum);
        return @intFromFloat(@round(n / limit * 100));
    }
};

pub const Graph = []const Axis;

fn parse(a: Allocator, data: Bytes) !Graph {
    if (data.len == 0 or data.len > max_bytes) return error.InvalidAiGraph;
    var groups = std.mem.splitScalar(u8, data, 1);
    const values = groups.next().?;
    const count = 1 + std.mem.countScalar(u8, values, ',');
    if (count > max_axes) return error.InvalidAiGraph;
    const labels = groups.next() orelse "";
    const additions = groups.next() orelse "";
    const maxima = groups.next() orelse "";
    if (groups.next() != null) return error.InvalidAiGraph;
    for ([_]Bytes{ labels, additions, maxima }) |group| {
        if (group.len != 0 and std.mem.countScalar(u8, group, ',') + 1 != count) return error.InvalidAiGraph;
    }
    var base = std.mem.splitScalar(u8, values, ',');
    var names = std.mem.splitScalar(u8, labels, ',');
    var extra = std.mem.splitScalar(u8, additions, ',');
    var limits = std.mem.splitScalar(u8, maxima, ',');
    const axes = try a.alloc(Axis, count);
    var peak: i128 = std.math.minInt(i128);
    for (axes, 0..) |*axis, i| {
        const label = names.next() orelse "";
        if (label.len > 256 or !std.unicode.utf8ValidateSlice(label)) return error.InvalidAiGraph;
        for (label) |ch| if (std.ascii.isControl(ch)) return error.InvalidAiGraph;
        axis.* = .{
            .label = if (label.len != 0) label else if (i < default_labels.len) default_labels[i] else try std.fmt.allocPrint(a, "#{d}", .{i + 1}),
            .value = try number(base.next().?),
            .addition = if (additions.len == 0) 0 else try number(extra.next().?),
            .maximum = if (maxima.len == 0) 0 else try number(limits.next().?),
        };
        if (maxima.len != 0 and axis.maximum < axis.total()) return error.InvalidAiGraph;
        peak = @max(peak, axis.total());
    }
    if (maxima.len == 0) for (axes) |*axis| {
        axis.maximum = peak;
    };
    return axes;
}

/// Retain a batch until a successful terminator arrives. Each reply comes
/// from a different supervisor poll; labels must outlive the poll's arena.
pub const Enumeration = struct {
    pages: std.ArrayList(Graph) = .empty,
    index: ?u8 = 0,
    finished: bool = false,

    pub fn accept(self: *Enumeration, a: Allocator, raw: Bytes) !void {
        if (raw.len == 0) {
            if (self.index == 0) self.index = null else self.finished = true;
            return;
        }
        if (self.pages.items.len == max_graphs) return error.TooManyAiGraphs;
        if (raw.len > max_bytes) return error.InvalidAiGraph;
        const axes = try parse(a, try a.dupe(u8, raw));
        try self.pages.append(a, axes);
        if (self.index) |i| self.index = i + 1 else self.finished = true;
    }
};

pub const Usage = struct {
    name: Bytes,
    boots: u64,
    duration: u64,
    basis_points: u16 = 0,

    fn moreSelections(_: void, left: Usage, right: Usage) bool {
        return left.boots > right.boots;
    }
};

/// Borrow names without exposing package paths or rearranging the MRU.
pub fn usage(a: Allocator, kind: t.GraphAction, entries: []const history.Entry, now: u64) ![]const Usage {
    std.debug.assert(kind == .ghost or kind == .balloon);
    if (kind == .ghost) {
        const rank = history.Ranking.init(entries, now);
        const rows = try a.alloc(Usage, rank.len);
        for (rows, 0..) |*row, i| {
            const entry = rank.at(i).?;
            const duration = entry.elapsed(now);
            row.* = .{ .name = entry.pack.name, .boots = entry.boots, .duration = duration, .basis_points = history.basisPoints(duration, rank.total) };
        }
        return rows;
    }
    const rows = try a.alloc(Usage, entries.len);
    var sum: u128 = 0;
    for (entries, rows) |*entry, *row| {
        row.* = .{ .name = entry.pack.name, .boots = entry.boots, .duration = 0 };
        sum += entry.boots;
    }
    for (rows) |*row| row.basis_points = history.basisPoints(row.boots, sum);
    std.mem.sort(Usage, rows, {}, Usage.moreSelections);
    return rows;
}

test "AI graph decimal sums respect exact maxima, default labels and a shared peak" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const axes = try parse(a, "0.1,0,4,8,2,1\x01\x010.2,0,-1,0,0,9");
    try testing.expectEqualStrings("Neuron", axes[0].label);
    try testing.expectEqualStrings("Synapse", axes[5].label);
    try testing.expectEqualStrings("0.3", try decimal(a, axes[0].total()));
    try testing.expectEqualStrings("10", try decimal(a, axes[0].maximum));
    try testing.expectEqual(30, axes[2].percent());
    const explicit = try parse(a, "0.1,0\x01速度,Power\x010.2,0\x010.3,0");
    try testing.expectEqualStrings("速度", explicit[0].label);
    try testing.expectEqual(100, explicit[0].percent());
    try testing.expectEqual(0, explicit[1].percent());
}

test "AI graph rejects malformed numbers, invalid groups and oversized input" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const axes: [64][2]u8 = @splat("1,".*);
    const digits: [128]u8 = @splat('1');
    const overflow: [16384]u8 = @splat('A');
    for ([_]Bytes{ "", "1,", "NaN", "+Inf", "0x1", "2.3.4", "3e9", "-", ".", "1\x01\x01bad", "1\x01a\x01.5\x011.49", "1,2\x01a", "1\x01a\x01\x012,3", "1\x01\x01\x01\x01", "2\x01a\x00b", "2\x01\xff", std.mem.asBytes(&axes).* ++ "1", &digits, "1\x01" ++ overflow }) |input|
        try testing.expectError(error.InvalidAiGraph, parse(pool.allocator(), input));
}

test "AI graph terminates at first empty resource, falls back only for index zero and bounds endless replies" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var sequence: Enumeration = .{};
    try sequence.accept(a, "");
    try testing.expect(sequence.index == null and !sequence.finished);
    try sequence.accept(a, "");
    try testing.expect(sequence.finished and sequence.pages.items.len == 0);

    sequence = .{};
    try sequence.accept(a, "");
    try sequence.accept(a, "1,2");
    try testing.expect(sequence.finished);
    try testing.expectEqual(50, sequence.pages.items[0][0].percent());

    sequence = .{};
    var first = "4\x01P".*;
    try sequence.accept(a, &first);
    @memset(&first, 0);
    try testing.expectEqual(1, sequence.index.?);
    try sequence.accept(a, "10,25");
    try testing.expectEqual(2, sequence.index.?);
    try sequence.accept(a, "");
    try testing.expect(sequence.finished);
    try testing.expectEqual(2, sequence.pages.items.len);
    try testing.expectEqualStrings("P", sequence.pages.items[0][0].label);
    try testing.expectEqual(40, sequence.pages.items[1][0].percent());

    sequence = .{};
    try testing.expectError(error.InvalidAiGraph, sequence.accept(a, "bad"));
    try testing.expectEqual(0, sequence.index.?);
    for (0..16) |_| try sequence.accept(a, "1");
    try testing.expectError(error.TooManyAiGraphs, sequence.accept(a, "1"));
}

test "usage omits unmeasured MRU entries and matches duration ties in rateofuselist" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const sample = [_]history.Entry{
        .{ .pack = .{ .name = "B", .path = "b" }, .boots = 1, .started = 5000 },
        .{ .pack = .{ .name = "A", .path = "a" }, .boots = 3, .ms = 5000 },
        .{ .pack = .{ .name = "Unknown", .path = "c" } },
    };
    const rows = try usage(pool.allocator(), .ghost, &sample, 10000);
    try testing.expectEqual(2, rows.len);
    try testing.expectEqualStrings("A", rows[0].name);
    try testing.expectEqualStrings("B", rows[1].name);
    try testing.expectEqual(5000, rows[1].basis_points);
}

test "usage sorts Ghosts by live duration and Balloons by selection count without changing profile order" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const sample = [_]history.Entry{
        .{ .pack = .{ .name = "A", .path = "secret" }, .boots = 3, .started = 9000 },
        .{ .pack = .{ .name = "B", .path = "private" }, .boots = 1, .started = 6000 },
    };
    const ghosts = try usage(a, .ghost, &sample, 10000);
    try testing.expectEqualStrings("B", ghosts[0].name);
    try testing.expectEqual(8000, ghosts[0].basis_points);
    try testing.expectEqual(4000, ghosts[0].duration);
    const balloons = try usage(a, .balloon, &sample, 10000);
    try testing.expectEqualStrings("A", balloons[0].name);
    try testing.expectEqual(7500, balloons[0].basis_points);
    try testing.expectEqual(0, balloons[0].duration);
    try testing.expectEqual(0, (try usage(a, .ghost, sample[0..1], 9000))[0].basis_points);
}
