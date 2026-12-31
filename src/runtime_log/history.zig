//! Supervisor-owned rows. A selection is a monotonic ID, never an offset
//! into a filtered list. Resident flow IDs only have meaning within source.
const std = @import("std");
const log = @import("../runtime_log.zig");
const charset = @import("../charset.zig");
const c = @import("../ui/wx.zig").c;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const History = @This();
const max_rows = 2048;
const max_bytes = 8 * 1024 * 1024;

const Stored = struct {
    storage: []u8,
    source: Bytes,
    row: c.YasspLogRow,
    wire: ?log.Wire,
};

rows: std.Deque(Stored) = .empty,
bytes: usize = 0,
next: u64 = 1,
dropped: u64 = 0,
pending: usize = 0,

pub fn first(self: *const History) u64 {
    return self.next - self.rows.len;
}

fn evict(self: *History, a: Allocator) void {
    const removed = self.rows.popFront().?;
    if (removed.row.packet == @backingInt(log.Packet.pending)) self.pending -= 1;
    self.bytes -= removed.storage.len;
    a.free(removed.storage);
}

pub fn clear(self: *History, a: Allocator) void {
    while (self.rows.len != 0) self.evict(a);
    self.dropped = 0;
}

pub fn forgetPackets(self: *History) void {
    var it = self.rows.iterator();
    while (it.nextPtr()) |item| {
        if (item.wire) |wire| {
            // The wire fields are the final region of the row's own storage.
            const offset = @intFromPtr(wire.request.ptr) - @intFromPtr(item.storage.ptr);
            @memset(item.storage[offset..], 0);
            item.wire = null;
        }
        if (item.row.packet_id != 0 or item.row.packet == @backingInt(log.Packet.pending)) {
            item.row.packet_id = 0;
            item.row.packet = @backingInt(log.Packet.expired);
        }
    }
    self.pending = 0;
}

pub fn deinit(self: *History, a: Allocator) void {
    self.clear(a);
    self.rows.deinit(a);
    self.rows = .empty;
}

fn copy(storage: *[]u8, text: Bytes) [:0]const u8 {
    const buf = storage.*;
    @memcpy(buf[0..text.len], text);
    buf[text.len] = 0;
    storage.* = buf[text.len + 1 ..];
    return buf[0..text.len :0];
}

pub fn append(self: *History, a: Allocator, source: Bytes, ghost: Bytes, event: log.Entry) !void {
    var size = source.len + ghost.len + event.event.len + event.detail.len + 4;
    if (event.wire) |wire| size += wire.request.len + wire.response.len + wire.request_charset.len + wire.response_charset.len + 4;
    if (size > max_bytes) return error.LogEntryTooLarge;
    const data = try a.alloc(u8, size);
    errdefer a.free(data);
    var buf = data;
    const key = copy(&buf, source);
    var item = Stored{
        .storage = data,
        .source = key,
        .wire = null,
        .row = .{
            .id = self.next,
            .packet_id = if (event.wire != null) self.next else 0,
            .begin_id = 0,
            .time_ms = event.time_ms,
            .source = key.ptr,
            .ghost = copy(&buf, ghost).ptr,
            .level = if (event.level == .err) "error" else @tagName(event.level).ptr,
            .category = @tagName(event.category).ptr,
            .event = copy(&buf, event.event).ptr,
            .detail = copy(&buf, event.detail).ptr,
            .flow = event.flow,
            .exchange = event.exchange,
            .elapsed_us = event.elapsed_us,
            .status = event.status,
            .request_bytes = event.request_bytes,
            .response_bytes = event.response_bytes,
            .packet = @backingInt(event.packet),
        },
    };
    if (event.wire) |wire| {
        item.wire = .{
            .request = copy(&buf, wire.request),
            .response = copy(&buf, wire.response),
            .request_charset = copy(&buf, wire.request_charset),
            .response_charset = copy(&buf, wire.response_charset),
        };
    }
    while (self.rows.len >= max_rows or self.bytes + size > max_bytes) {
        self.evict(a);
        self.dropped +|= 1;
    }
    try self.rows.pushBack(a, item);
    self.bytes += size;
    self.next += 1;
    self.dropped +|= event.dropped;
    if (event.packet == .pending) {
        self.pending += 1;
        return;
    }
    if (event.exchange == 0 or (event.packet != .none and self.pending == 0)) return;

    // Resolve in either direction: the verbose request precedes the pair;
    // scripts and asynchronous work follow it. No extra wire copies.
    var i = self.rows.len - 1;
    const current = &self.rows.atPtr(i).row;
    while (i != 0) {
        i -= 1;
        const prior = self.rows.atPtr(i);
        if (prior.row.exchange != event.exchange or prior.row.flow != event.flow or
            !std.mem.eql(u8, prior.source, source)) continue;
        if (event.packet == .none) {
            if (prior.row.packet == 0) continue;
            if (prior.row.packet == @backingInt(log.Packet.pending)) break;
            current.packet_id = prior.row.packet_id;
            current.packet = prior.row.packet;
        } else {
            if (prior.row.packet != @backingInt(log.Packet.pending)) continue;
            self.pending -= 1;
            prior.row.packet_id = current.packet_id;
            prior.row.packet = current.packet;
            current.begin_id = prior.row.id;
        }
        break;
    }
}

pub fn row(self: *const History, id: u64) ?c.YasspLogRow {
    const item = self.find(id) orelse return null;
    var result = item.row;
    if (result.packet_id != 0 and result.packet_id < self.first()) result.packet = @backingInt(log.Packet.expired);
    return result;
}

fn find(self: *const History, id: u64) ?*const Stored {
    if (id >= self.next or id < self.first()) return null;
    return self.rows.atPtr(@intCast(id - self.first()));
}

pub fn packets(self: *const History, a: Allocator, id: u64) !?c.YasspLogPackets {
    const target = self.find(id) orelse return null;
    const anchor = self.find(target.row.packet_id) orelse return null;
    const wire = anchor.wire orelse return null;
    const request = try message(a, wire.request, wire.request_charset);
    const response = try message(a, wire.response, wire.response_charset);
    return .{
        .request = request.text.ptr,
        .response = response.text.ptr,
        .request_hex = request.hex.ptr,
        .response_hex = response.hex.ptr,
        .request_charset = wire.request_charset.ptr,
        .response_charset = wire.response_charset.ptr,
    };
}

const Message = struct { text: [:0]const u8, hex: [:0]const u8 };

fn message(a: Allocator, encoded: Bytes, encoding: Bytes) !Message {
    const decoder = std.base64.standard.Decoder;
    const size = try decoder.calcSizeForSlice(encoded);
    if (size > log.max_packet) return error.LogEntryTooLarge;
    const raw = try a.alloc(u8, size);
    try decoder.decode(raw, encoded);
    const digits = "0123456789ABCDEF";
    const hex = try a.allocSentinel(u8, size * 3 -| 1, 0);
    for (raw, 0..) |byte, i| {
        if (i != 0) hex[3 * i - 1] = if (i % 16 == 0) '\n' else ' ';
        hex[3 * i] = digits[byte >> 4];
        hex[3 * i + 1] = digits[byte & 15];
    }
    // Keep byte order and header spacing. Escape embedded control bytes
    // instead of letting a NUL terminate the native text control early.
    const text = charset.decode(a, raw, encoding) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{ .text = hex, .hex = hex },
    };
    var out: std.ArrayList(u8) = .empty;
    var start: usize = 0;
    for (text, 0..) |ch, i| {
        if (!std.ascii.isControl(ch) or ch == '\t' or ch == '\r' or ch == '\n') continue;
        try out.appendSlice(a, text[start..i]);
        try out.appendSlice(a, &.{ '\\', 'x', digits[ch >> 4], digits[ch & 15] });
        start = i + 1;
    }
    try out.appendSlice(a, text[start..]);
    return .{ .text = try out.toOwnedSliceSentinel(a, 0), .hex = hex };
}

test "runtime log follows the right resident's original wire pair even with duplicate names and recycled flow IDs" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var h: History = .{};
    defer h.deinit(gpa);
    var packet: log.Entry = .{ .category = .shiori, .event = "OnA", .flow = 1, .exchange = 2, .packet = .captured, .wire = .{
        .request = "QQ0K",
        .response = "lVwA",
        .request_charset = "UTF-8",
        .response_charset = "CP932",
    } };
    try h.append(gpa, "first", "same", packet);
    packet.wire.?.request = "Qg0K";
    try h.append(gpa, "second", "same", packet);
    try h.append(gpa, "first", "same", .{ .category = .sound, .event = "mix", .flow = 1, .exchange = 2 });
    const frames = (try h.packets(a, 3)).?;
    try testing.expectEqualStrings("A\r\n", std.mem.span(frames.request));
    try testing.expectEqualStrings("表\\x00", std.mem.span(frames.response));
    try testing.expectEqualStrings("95 5C 00", std.mem.span(frames.response_hex));
    try testing.expectEqualStrings("B\r\n", std.mem.span((try h.packets(a, 2)).?.request));
    for (0..max_rows - 2) |_| try h.append(gpa, "first", "same", .{ .category = .system, .event = "tick" });
    try testing.expect(h.row(1) == null and (try h.packets(a, 3)) == null);
    try testing.expect((try h.packets(a, 2)) != null);
    h.forgetPackets();
    try testing.expect((try h.packets(a, 2)) == null);
    try testing.expectEqualStrings("OnA", std.mem.span(h.row(2).?.event));
    h.clear(gpa);
    try h.append(gpa, "first", "same", packet);
    try testing.expect(h.row(2) == null and h.row(3) == null and h.first() == max_rows + 2);
}

test "runtime log resolves earlier request rows without reviving expired or cross-resident packets" {
    const testing = std.testing;
    const gpa = testing.allocator;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var h: History = .{};
    defer h.deinit(gpa);
    const begin: log.Entry = .{ .category = .shiori, .event = "request.begin", .flow = 3, .exchange = 9, .packet = .pending };
    try h.append(gpa, "one", "Test", begin);
    try h.append(gpa, "two", "Test", begin);
    try testing.expect(try h.packets(a, 1) == null);
    try h.append(gpa, "one", "Test", .{ .category = .shiori, .event = "OnTest", .flow = 3, .exchange = 9, .packet = .captured, .wire = .{
        .request = "QQ0K",
        .response = "Qg0K",
        .request_charset = "UTF-8",
        .response_charset = "UTF-8",
    } });
    try testing.expectEqualStrings("B\r\n", std.mem.span((try h.packets(a, 1)).?.response));
    try testing.expect(try h.packets(a, 2) == null);
    try testing.expectEqual(1, h.row(3).?.begin_id);
    try h.append(gpa, "one", "Test", .{ .category = .player, .event = "wait", .flow = 3, .exchange = 9 });
    try testing.expectEqual(3, h.row(4).?.packet_id);
    for (0..max_rows - 1) |_| try h.append(gpa, "one", "Test", .{ .category = .timer, .event = "tick" });
    try testing.expectEqual(@backingInt(log.Packet.expired), h.row(4).?.packet);
    try testing.expect(try h.packets(a, 4) == null);
}

test "runtime log preserves malformed wire bytes rather than reconstructing the response" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const data = try message(pool.allocator(), "/w0K", "UTF-8");
    try std.testing.expectEqualStrings("FF 0D 0A", data.hex);
    try std.testing.expectEqualStrings(data.hex, data.text);
}
