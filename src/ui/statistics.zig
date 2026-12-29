const std = @import("std");
const t = @import("../live_types.zig");
const stats = @import("../session/statistics.zig");
const relay = @import("../relay.zig");
const lang = @import("../i18n.zig");
const wx = @import("wx.zig");
const c = wx.c;
const Allocator = std.mem.Allocator;
const Window = @This();
const Native = struct { api: *const c.YasspStatisticsApi, view: *c.YasspStatistics };
const State = enum { absent, idle, refresh, closed };
const Batch = struct {
    memory: std.heap.ArenaAllocator,
    graphs: stats.Enumeration = .{},
    waiting: bool = false,
    refresh_depth: ?u8 = null,
    depth: u8,
    raise: bool,
};

native: ?Native = null,
open_depth: ?u8 = null,
reload_depth: ?u8 = null,
ticket: u64 = 0,
pending: ?Batch = null,

pub fn close(self: *Window) void {
    if (self.native) |native| native.api.destroy.?(native.view);
    self.abort();
    self.* = .{ .ticket = self.ticket };
}

pub fn abort(self: *Window) void {
    if (self.pending) |*batch| batch.memory.deinit();
    self.pending = null;
}

pub fn visible(self: *const Window) bool {
    return self.native != null;
}

// A modal dialog can service IPC too. Coalesce requests until the next
// main-thread pump instead of entering another UI loop from a callback.
pub fn request(self: *Window, action: t.GraphAction, depth: u8) void {
    if (action == .reload_ai) self.reload_depth = depth else self.open_depth = depth;
}

fn consume(self: *Window, state: State) ?u8 {
    defer self.open_depth = null;
    defer self.reload_depth = null;
    if (self.open_depth) |depth| return depth;
    return switch (state) {
        .absent, .closed => null,
        .refresh => 0,
        .idle => self.reload_depth,
    };
}

fn poll(self: *Window) !State {
    const native = self.native orelse return .absent;
    switch (native.api.poll.?(native.view)) {
        0 => return .idle,
        1 => return .refresh,
        2 => {
            native.api.destroy.?(native.view);
            self.native = null;
            return .closed;
        },
        else => {
            self.close();
            return error.DialogUnavailable;
        },
    }
}

pub fn reply(self: *Window, ticket: u64, value: ?t.Bytes) !void {
    const batch = if (self.pending) |*p| p else return;
    if (ticket != self.ticket or !batch.waiting) return;
    batch.waiting = false;
    errdefer self.abort();
    try batch.graphs.accept(batch.memory.allocator(), value orelse return self.abort());
}

fn show(self: *Window, title: [:0]const u8, pages: []const c.YasspGraphPage, raise: bool) !void {
    const form: c.YasspGraphForm = .{
        .label = @import("../explorer/window.zig").label,
        .title = title.ptr,
        .pages = pages.ptr,
        .count = pages.len,
    };
    if (self.native) |native| {
        if (native.api.update.?(native.view, &form, @intFromBool(raise)) == 0) {
            self.close();
            return error.DialogUnavailable;
        }
    } else {
        const api: *const c.YasspStatisticsApi = (try wx.get()).statistics;
        self.native = .{ .api = api, .view = api.create.?(&form) orelse return error.DialogUnavailable };
    }
}

const AiStep = union(enum) { idle, query: relay.Notice, present: Batch };

fn advanceAi(self: *Window, gpa: Allocator, state: State) AiStep {
    const raise = self.open_depth != null;
    const requested = self.consume(state);
    if (state == .closed and self.pending != null) {
        self.abort();
        return .{ .query = .{ .kind = .query_ai_graph } };
    }
    if (requested) |depth| {
        if (self.pending) |*active| {
            // OnSecondChange may request a refresh more often than a full
            // set can be fetched. Never restart or discard a completed set.
            active.refresh_depth = depth;
            active.raise = active.raise or raise;
        } else self.pending = .{ .memory = .init(gpa), .depth = depth, .raise = raise };
    }
    const batch = if (self.pending) |*p| p else return .idle;
    if (batch.waiting) return .idle;
    if (!batch.graphs.finished) {
        self.ticket +%= 1;
        batch.waiting = true;
        return .{ .query = .{
            .kind = .query_ai_graph,
            .graph_ticket = self.ticket,
            .graph_index = batch.graphs.index,
            .depth = batch.depth,
        } };
    }
    // Transfer ownership to the presenter. Only a subsequent pump may
    // consume the deferred refresh, and only if the window is still open.
    const snapshot = batch.*;
    self.pending = null;
    self.reload_depth = snapshot.refresh_depth;
    return .{ .present = snapshot };
}

/// Never wait for an interpreter here. The pipe acknowledges one handoff;
/// a later supervisor poll delivers its result. Commit the entire batch
/// only after a successful terminator, while the view is still current.
pub fn pumpAi(self: *Window, gpa: Allocator, a: Allocator, name: t.Bytes) !?relay.Notice {
    var batch = switch (self.advanceAi(gpa, try self.poll())) {
        .idle => return null,
        .query => |msg| return msg,
        .present => |snapshot| snapshot,
    };
    defer batch.memory.deinit();
    const graphs = batch.graphs.pages.items;
    if (graphs.len == 0) return null;
    const pages = try a.alloc(c.YasspGraphPage, graphs.len);
    for (pages, graphs) |*page, graph| page.* = try aiPage(a, graph);
    const title = try a.printSentinel("{s} - {s}", .{ lang.text(.graph_ai), name }, 0);
    try self.show(title, pages, batch.raise);
    return null;
}

pub fn pumpUsage(self: *Window, a: Allocator, kind: t.GraphAction, activity: *const @import("../app/history.zig").Store, io: std.Io) !void {
    const raise = self.open_depth != null;
    _ = self.consume(try self.poll()) orelse return;
    const history = activity.view();
    const entries = if (kind == .ghost) history.ghost else history.balloon;
    const rows = try stats.usage(a, kind, entries, relay.time(io));
    const page = try usagePage(a, kind, rows);
    try self.show(lang.text(if (kind == .ghost) .graph_ghost else .graph_balloon), &.{page}, raise);
}

fn aiPage(a: Allocator, axes: stats.Graph) !c.YasspGraphPage {
    const rows = try a.alloc(c.YasspGraphRow, axes.len);
    const added = for (axes) |axis| {
        if (axis.addition != 0) break true;
    } else false;
    const name = lang.text(.ex_name).ptr;
    const value = lang.text(.graph_value).ptr;
    const max = lang.text(.graph_max).ptr;
    for (rows, axes) |*row, axis| {
        const label = (try a.dupeSentinel(u8, axis.label, 0)).ptr;
        const base = (try stats.decimal(a, axis.value)).ptr;
        const limit = (try stats.decimal(a, axis.maximum)).ptr;
        row.* = .{
            .text = if (added)
                .{ label, base, (try stats.decimal(a, axis.addition)).ptr, (try stats.decimal(a, axis.total())).ptr, limit }
            else
                .{ label, base, limit, null, null },
            .percent = axis.percent(),
        };
    }
    return .{
        .columns = if (added)
            .{ name, value, lang.text(.graph_added).ptr, lang.text(.graph_total).ptr, max }
        else
            .{ name, value, max, null, null },
        .rows = rows.ptr,
        .count = rows.len,
    };
}

fn usagePage(a: Allocator, kind: t.GraphAction, items: []const stats.Usage) !c.YasspGraphPage {
    const ghost = kind == .ghost;
    const rows = try a.alloc(c.YasspGraphRow, items.len);
    for (rows, items) |*row, item| {
        const label = (try a.dupeSentinel(u8, item.name, 0)).ptr;
        const count = (try a.printSentinel("{d}", .{item.boots}, 0)).ptr;
        const pct = (try a.printSentinel("{d}.{d:0>2}%", .{ item.basis_points / 100, item.basis_points % 100 }, 0)).ptr;
        const sec = item.duration / 1000;
        row.* = .{
            .text = if (ghost)
                .{ label, count, (try a.printSentinel("{d}:{d:0>2}:{d:0>2}", .{ sec / 3600, sec / 60 % 60, sec % 60 }, 0)).ptr, pct, null }
            else
                .{ label, count, pct, null, null },
            .percent = @intCast((item.basis_points + 50) / 100),
        };
    }
    const name = lang.text(.ex_name).ptr;
    return .{
        .columns = if (ghost)
            .{ name, lang.text(.graph_boots).ptr, lang.text(.graph_time).ptr, "%", null }
        else
            .{ name, lang.text(.graph_selections).ptr, "%", null, null },
        .rows = rows.ptr,
        .count = rows.len,
    };
}

test "statistics reload cannot open a closed chart or race a native close, idle ticks never query" {
    var w: Window = .{};
    w.request(.reload_ai, 4);
    try std.testing.expect(w.consume(.absent) == null);
    w.request(.ai, 2);
    try std.testing.expectEqual(2, w.consume(.absent).?);
    try std.testing.expect(w.consume(.idle) == null);
    w.request(.reload_ai, 6);
    try std.testing.expectEqual(6, w.consume(.idle).?);
    try std.testing.expect(w.consume(.idle) == null);
    try std.testing.expectEqual(0, w.consume(.refresh).?);
    w.request(.reload_ai, 7);
    try std.testing.expect(w.consume(.closed) == null);
    try std.testing.expect(w.consume(.absent) == null);
}

test "statistics repeated refreshes finish the current snapshot then schedule just one new batch" {
    const gpa = std.testing.allocator;
    var w: Window = .{};
    defer w.close();
    w.request(.reload_ai, 4);
    var query = w.advanceAi(gpa, .idle).query;
    for ([_]t.Bytes{ "1\x01A", "2\x01B", "3\x01C", "" }, 0..) |value, i| {
        try std.testing.expectEqual(i, query.graph_index.?);
        try std.testing.expectEqual(4, query.depth);
        w.request(.reload_ai, 7);
        try std.testing.expect(w.advanceAi(gpa, .idle) == .idle);
        try std.testing.expect(w.advanceAi(gpa, .refresh) == .idle);
        try w.reply(query.graph_ticket.?, value);
        w.request(.reload_ai, 9);
        const step = w.advanceAi(gpa, .idle);
        if (value.len == 0) {
            try std.testing.expect(step == .present);
            var snapshot = step.present;
            defer snapshot.memory.deinit();
            try std.testing.expectEqual(3, snapshot.graphs.pages.items.len);
            try std.testing.expectEqualStrings("A", snapshot.graphs.pages.items[0][0].label);
            try std.testing.expectEqualStrings("C", snapshot.graphs.pages.items[2][0].label);
        } else {
            try std.testing.expect(step == .query);
            query = step.query;
        }
    }
    const next = w.advanceAi(gpa, .idle).query;
    try std.testing.expectEqual(0, next.graph_index.?);
    try std.testing.expectEqual(9, next.depth);
    try w.reply(next.graph_ticket.?, "");
    const legacy = w.advanceAi(gpa, .idle).query;
    try std.testing.expect(legacy.graph_index == null);
    try w.reply(legacy.graph_ticket.?, "5");
    var last = w.advanceAi(gpa, .idle).present;
    defer last.memory.deinit();
    try std.testing.expectEqualStrings("Neuron", last.graphs.pages.items[0][0].label);
    try std.testing.expect(w.advanceAi(gpa, .idle) == .idle);
}

test "statistics close or failure discards deferred refresh and partial graphs" {
    const gpa = std.testing.allocator;
    var w: Window = .{};
    defer w.close();
    for ([_]bool{ true, false }) |closing| {
        w.request(.reload_ai, 3);
        const first = w.advanceAi(gpa, .idle).query;
        try w.reply(first.graph_ticket.?, "1");
        const next = w.advanceAi(gpa, .refresh).query;
        try std.testing.expectEqual(1, next.graph_index.?);
        if (closing) {
            try std.testing.expect(w.advanceAi(gpa, .closed).query.graph_ticket == null);
            try w.reply(next.graph_ticket.?, "");
        } else try w.reply(next.graph_ticket.?, null);
        try std.testing.expect(w.advanceAi(gpa, .idle) == .idle);
    }
}

test "statistics asynchronously waits for each graph response and rejects failed or superseded batches" {
    const gpa = std.testing.allocator;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var w: Window = .{};
    defer w.close();
    w.request(.ai, 6);
    const initial = (try w.pumpAi(gpa, a, "Test")).?;
    try std.testing.expectEqual(0, initial.graph_index.?);
    try std.testing.expectEqual(6, initial.depth);
    try std.testing.expect(try w.pumpAi(gpa, a, "Test") == null);
    try w.reply(initial.graph_ticket.?, null);
    // A failed index zero must not trigger the legacy request.
    try std.testing.expect(try w.pumpAi(gpa, a, "Test") == null);
    try std.testing.expect(!w.visible());

    w.request(.ai, 2);
    const retry = (try w.pumpAi(gpa, a, "Test")).?;
    try w.reply(initial.graph_ticket.?, "9");
    try std.testing.expect(try w.pumpAi(gpa, a, "Test") == null);
    try w.reply(retry.graph_ticket.?, "1,2");
    const next = (try w.pumpAi(gpa, a, "Test")).?;
    try std.testing.expectEqual(1, next.graph_index.?);
    try std.testing.expectEqual(2, next.depth);
    try w.reply(next.graph_ticket.?, null);
    // No partial display, and no further request after a 500 or transport error.
    try std.testing.expect(try w.pumpAi(gpa, a, "Test") == null);
    try std.testing.expect(!w.visible());

    w.request(.ai, 0);
    const silent = (try w.pumpAi(gpa, a, "Test")).?;
    try w.reply(silent.graph_ticket.?, "");
    const legacy = (try w.pumpAi(gpa, a, "Test")).?;
    try std.testing.expect(legacy.graph_index == null);
    try w.reply(legacy.graph_ticket.?, "");
    try std.testing.expect(try w.pumpAi(gpa, a, "Test") == null);
    try std.testing.expect(!w.visible());

    w.request(.ai, 1);
    const cancelled = (try w.pumpAi(gpa, a, "Test")).?;
    w.close();
    w.request(.ai, 0);
    const fresh = (try w.pumpAi(gpa, a, "Test")).?;
    try std.testing.expect(fresh.graph_ticket != cancelled.graph_ticket);
    try w.reply(cancelled.graph_ticket.?, "1");
    try std.testing.expect(try w.pumpAi(gpa, a, "Test") == null);
    w.abort();
    try w.reply(fresh.graph_ticket.?, "2");
    try std.testing.expect(try w.pumpAi(gpa, a, "Test") == null);
}

test "statistics chart cells keep additions visible only when relevant and format fractional usage" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const with_add = try aiPage(a, &.{.{ .label = "P", .value = 1_000_000_000_000_000_000, .addition = -500_000_000_000_000_000, .maximum = 2_000_000_000_000_000_000 }});
    try std.testing.expectEqualStrings("-0.5", std.mem.span(with_add.rows[0].text[2]));
    try std.testing.expectEqualStrings("0.5", std.mem.span(with_add.rows[0].text[3]));
    try std.testing.expectEqual(25, with_add.rows[0].percent);
    const plain = try aiPage(a, &.{.{ .label = "X", .value = 0, .addition = 0, .maximum = 0 }});
    try std.testing.expect(plain.columns[3] == null);
    const usage_page = try usagePage(a, .ghost, &.{.{ .name = "Example", .boots = 12, .duration = 3723000, .basis_points = 1203 }});
    try std.testing.expectEqualStrings("1:02:03", std.mem.span(usage_page.rows[0].text[2]));
    try std.testing.expectEqualStrings("12.03%", std.mem.span(usage_page.rows[0].text[3]));
}
