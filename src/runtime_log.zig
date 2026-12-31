//! Per-resident producers share only this bounded queue. The supervisor owns
//! history; neither a slow viewer nor a full notice outbox can stall playback.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

pub const Level = enum { verbose, info, notice, warning, err, critical };
pub const Category = enum { system, lifecycle, input, shiori, script, player, render, sound, network, update, ipc, menu, timer, plugin };
pub const Packet = enum(u8) { none, captured, private, off, oversize, expired, pending };
pub const max_packet = 256 * 1024;
pub const max_detail = 8192;
const max_queue = 2 * 1024 * 1024;
const max_rows = 1024;

pub const Options = struct {
    enabled: bool = false,
    verbose: bool = false,
    packets: bool = false,
    epoch: u64 = 0,

    fn bits(self: Options) u64 {
        if (!self.enabled) return 0;
        return self.epoch << 3 | @as(u64, @intFromBool(self.packets)) << 2 | @as(u64, @intFromBool(self.verbose)) << 1 | 1;
    }
};

// Arbitrary code-page bytes, duplicate headers, BOMs and line endings must
// survive JSON transport unchanged. Only an explicit inspection decodes them.
pub const Wire = struct {
    request: Bytes,
    response: Bytes,
    request_charset: Bytes,
    response_charset: Bytes,
};

pub const Entry = struct {
    epoch: u64 = 0,
    time_ms: i64 = 0,
    flow: u64 = 0,
    exchange: u64 = 0,
    level: Level = .info,
    category: Category,
    event: Bytes,
    detail: Bytes = "",
    elapsed_us: u64 = 0,
    status: u16 = 0,
    request_bytes: u32 = 0,
    response_bytes: u32 = 0,
    packet: Packet = .none,
    wire: ?Wire = null,
    dropped: u64 = 0,
};

pub const Trace = struct {
    journal: ?*Journal = null,
    flow: u64 = 0,
    exchange: u64 = 0,

    pub fn enabled(self: Trace) bool {
        return self.token() != 0;
    }

    pub fn verbose(self: Trace) bool {
        return self.token() & 2 != 0;
    }

    pub fn token(self: Trace) u64 {
        return if (self.journal) |j| j.mode.load(.acquire) else 0;
    }

    pub fn child(self: Trace) Trace {
        const j = self.journal orelse return .{};
        if (!self.enabled()) return .{};
        return .{ .journal = j, .flow = if (self.flow != 0) self.flow else j.serial(), .exchange = j.serial() };
    }

    pub fn log(self: Trace, level: Level, category: Category, event: Bytes, comptime fmt: Bytes, args: anytype) void {
        const state = self.token();
        if (state == 0 or (level == .verbose and state & 2 == 0)) return;
        var buf: [1024]u8 = undefined;
        const detail = std.fmt.bufPrint(&buf, fmt, args) catch "[detail exceeds limit]";
        self.write(state, .{ .level = level, .category = category, .event = event, .detail = detail });
    }

    pub fn write(self: Trace, state: u64, entry: Entry) void {
        if (state == 0 or (entry.level == .verbose and state & 2 == 0)) return;
        const j = self.journal orelse return;
        var row = entry;
        row.flow = self.flow;
        row.exchange = self.exchange;
        row.time_ms = Io.Clock.real.now(j.io).toMilliseconds();
        row.epoch = state >> 3;
        j.enqueue(state, row);
    }

    /// `state` was sampled before calling the engine, not after it returned.
    /// Revocation or a clear while that call is pending invalidates the pair.
    pub fn exchangeResult(self: Trace, state: u64, entry: Entry, private: bool, wire: Wire) void {
        if (!accepts(state, self.token(), entry.level)) return;
        var row = entry;
        row.request_bytes = @intCast(wire.request.len);
        row.response_bytes = @intCast(wire.response.len);
        row.packet = if (private) .private else if (state & 4 == 0) .off else if (wire.request.len + wire.response.len > max_packet) .oversize else .captured;
        if (row.packet != .captured) return self.write(state, row);
        const j = self.journal.?;
        const encoder = std.base64.standard.Encoder;
        const split = encoder.calcSize(wire.request.len);
        const buffer = j.gpa.alloc(u8, split + encoder.calcSize(wire.response.len)) catch return j.drop();
        defer j.gpa.free(buffer);
        row.wire = .{
            .request = encoder.encode(buffer[0..split], wire.request),
            .response = encoder.encode(buffer[split..], wire.response),
            .request_charset = safeLabel(wire.request_charset),
            .response_charset = safeLabel(wire.response_charset),
        };
        self.write(state, row);
    }
};

// Changing verbosity is not a revocation. Never retroactively capture a
// request that began before the user opted in, or after the buffer was reset.
fn accepts(before: u64, now: u64, level: Level) bool {
    return before != 0 and now != 0 and before >> 3 == now >> 3 and
        (before & 4 == 0 or now & 4 != 0) and (level != .verbose or now & 2 != 0);
}

fn safeLabel(name: Bytes) Bytes {
    if (name.len > 64 or std.mem.findNone(u8, name, "abcdefghijklmnopqrstuvwxyzABCDEFGHIJKLMNOPQRSTUVWXYZ0123456789_-.") != null) return "unknown";
    return name;
}

pub const Journal = struct {
    io: Io = undefined,
    gpa: Allocator = .failing,
    mode: std.atomic.Value(u64) = .init(0),
    sequence: std.atomic.Value(u64) = .init(0),
    lost: std.atomic.Value(u64) = .init(0),
    mutex: Io.Mutex = .init,
    lines: std.Deque(Bytes) = .empty,
    bytes: usize = 0,

    pub fn init(io: Io, gpa: Allocator, opts: Options) Journal {
        return .{ .io = io, .gpa = gpa, .mode = .init(opts.bits()) };
    }

    pub fn deinit(self: *Journal) void {
        self.discard();
        self.lines.deinit(self.gpa);
    }

    pub fn configure(self: *Journal, opts: Options) void {
        const next = opts.bits();
        if (self.mode.load(.acquire) == next) return;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const previous = self.mode.swap(next, .acq_rel);
        if (previous >> 3 != next >> 3 or next == 0 or (previous & 4 != 0 and next & 4 == 0)) {
            self.discard();
            self.lost.store(0, .monotonic);
        }
    }

    fn discard(self: *Journal) void {
        while (self.lines.popFront()) |line| self.gpa.free(line);
        self.bytes = 0;
    }

    fn serial(self: *Journal) u64 {
        return self.sequence.fetchAdd(1, .monotonic) +% 1;
    }

    pub fn trace(self: *Journal) Trace {
        return .{ .journal = self };
    }

    pub fn begin(self: *Journal) Trace {
        if (self.mode.load(.acquire) == 0) return .{};
        return .{ .journal = self, .flow = self.serial() };
    }

    fn drop(self: *Journal) void {
        _ = self.lost.fetchAdd(1, .monotonic);
    }

    fn enqueue(self: *Journal, state: u64, entry: Entry) void {
        if (entry.event.len > 512 or entry.detail.len > max_detail or !std.unicode.utf8ValidateSlice(entry.event) or
            !std.unicode.utf8ValidateSlice(entry.detail) or std.mem.findScalar(u8, entry.detail, 0) != null or
            std.mem.findAny(u8, entry.event, "\x00\r\n") != null) return self.drop();
        // Encode before locking. This is a normal private relay notice; its
        // contents can never become separate commands in the newline stream.
        const line = std.json.Stringify.valueAlloc(self.gpa, .{ .kind = "runtime_log", .log_entry = entry }, .{ .emit_null_optional_fields = false }) catch return self.drop();
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!accepts(state, self.mode.load(.acquire), entry.level)) return self.gpa.free(line);
        while (self.lines.len >= max_rows or self.bytes + line.len + 1 > max_queue) {
            const old = self.lines.popFront().?;
            self.bytes -= old.len + 1;
            self.gpa.free(old);
            self.drop();
        }
        self.lines.pushBack(self.gpa, line) catch {
            self.gpa.free(line);
            return self.drop();
        };
        self.bytes += line.len + 1;
    }

    /// Lifecycle notices keep both priority and the last line. Never return
    /// partial JSON, nor let a diagnostics allocation fail an ordinary poll.
    pub fn report(self: *Journal, a: Allocator, notices: Bytes) Bytes {
        if (self.mode.load(.acquire) == 0) return notices;
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // Keep loss accounting outside the evictable queue. In particular
        // the last insertion can itself evict a row before the next poll.
        const lost = self.lost.load(.monotonic);
        if (self.lines.len == 0 and lost == 0) return notices;
        var buffer: [512]u8 = undefined;
        const loss = if (lost == 0) "" else std.fmt.bufPrint(&buffer, "{f}\n", .{std.json.fmt(.{
            .kind = "runtime_log",
            .log_entry = Entry{
                .epoch = self.mode.load(.acquire) >> 3,
                .time_ms = Io.Clock.real.now(self.io).toMilliseconds(),
                .category = .system,
                .level = .warning,
                .event = "queue.dropped",
                .dropped = lost,
            },
        }, .{ .emit_null_optional_fields = false })}) catch unreachable;
        const space = @import("ipc.zig").max_payload -| notices.len;
        if (loss.len > space) return notices;
        const available = space - loss.len;
        var n = self.bytes;
        if (n > available) {
            n = 0;
            var it = self.lines.iterator();
            while (it.next()) |line| {
                if (n + line.len + 1 > available) break;
                n += line.len + 1;
            }
            if (n == 0 and lost == 0) return notices;
        }
        const result = a.alloc(u8, loss.len + n + notices.len) catch return notices;
        if (lost != 0) {
            @memcpy(result[0..loss.len], loss);
            _ = self.lost.fetchSub(lost, .monotonic);
        }
        var offset = loss.len;
        while (offset < loss.len + n) {
            const line = self.lines.popFront().?;
            @memcpy(result[offset..][0..line.len], line);
            result[offset + line.len] = '\n';
            offset += line.len + 1;
            self.gpa.free(line);
        }
        self.bytes -= n;
        @memcpy(result[offset..], notices);
        return result;
    }
};

test "runtime log keeps an actual byte pair, survives scratch reuse, and never exports a revoked exchange" {
    const testing = std.testing;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var j = Journal.init(testing.io, testing.allocator, .{});
    defer j.deinit();
    j.begin().log(.info, .input, "before", "", .{});
    j.configure(.{ .enabled = true, .packets = true, .epoch = 1 });
    const t = j.begin().child();
    const state = t.token();
    var response = "\x95\\\xff\x00".*;
    const wire = Wire{ .request = "A\r\n", .response = &response, .request_charset = "UTF-8", .response_charset = "CP932" };
    t.log(.verbose, .ipc, "hidden", "", .{});
    t.exchangeResult(state, .{ .category = .shiori, .event = "OnTest" }, false, wire);
    j.configure(.{ .enabled = true, .verbose = true, .packets = true, .epoch = 1 });
    t.exchangeResult(state, .{ .category = .shiori, .event = "InFlight" }, false, wire);
    @memset(&response, 0);
    const lines = j.report(a, "{\"kind\":\"stopped\"}\n");
    const relay = @import("relay.zig");
    try testing.expect(relay.endedReport(lines));
    var it = std.mem.tokenizeScalar(u8, lines, '\n');
    const item = (try relay.decode(relay.Notice, a, it.next().?)).log_entry.?;
    try testing.expectEqualStrings("OnTest", item.event);
    try testing.expectEqual(t.exchange, item.exchange);
    try testing.expectEqualStrings("QQ0K", item.wire.?.request);
    try testing.expectEqualStrings("lVz/AA==", item.wire.?.response);
    const inflight = (try relay.decode(relay.Notice, a, it.next().?)).log_entry.?;
    try testing.expectEqualStrings("InFlight", inflight.event);
    try testing.expectEqualStrings("lVz/AA==", inflight.wire.?.response);
    try testing.expectEqual(.stopped, (try relay.decode(relay.Notice, a, it.next().?)).kind);
    t.exchangeResult(state, .{ .category = .shiori, .event = "Queued" }, false, wire);
    j.configure(.{ .enabled = true, .verbose = true, .epoch = 2 });
    t.exchangeResult(state, .{ .category = .shiori, .event = "Late" }, false, wire);
    try testing.expectEqualStrings("", j.report(a, ""));
    t.log(.verbose, .player, "step", "n={d}", .{9});
    try testing.expect(std.mem.find(u8, j.report(a, ""), "n=9") != null);
}

test "runtime log bounds a busy producer and never admits packet bodies for private, oversized or disabled capture" {
    const testing = std.testing;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var j = Journal.init(testing.io, testing.allocator, .{ .enabled = true });
    defer j.deinit();
    var wire = Wire{ .request = "hidden", .response = "echo", .request_charset = "UTF-8", .response_charset = "UTF-8" };
    for ([_]Packet{ .off, .private, .oversize }) |expected| {
        j.configure(.{ .enabled = true, .packets = expected != .off });
        if (expected == .oversize) wire.response = try a.alloc(u8, max_packet);
        const t = j.begin().child();
        t.exchangeResult(t.token(), .{ .category = .shiori, .event = "OnTest" }, expected == .private, wire);
        const item = (try @import("relay.zig").decode(@import("relay.zig").Notice, a, j.report(a, ""))).log_entry.?;
        try testing.expectEqual(expected, item.packet);
        try testing.expect(item.wire == null);
    }
    const relay = @import("relay.zig");
    for ([_]usize{ 1, max_rows + 3 }) |overflow| {
        for (0..max_rows + overflow) |n| j.trace().log(.info, .timer, "tick", "{d}", .{n});
        try testing.expectEqualStrings("", j.report(.failing, ""));
        const lines = j.report(a, "");
        var it = std.mem.tokenizeScalar(u8, lines, '\n');
        const loss = (try relay.decode(relay.Notice, a, it.next().?)).log_entry.?;
        try testing.expectEqual(overflow, loss.dropped);
        try testing.expectEqual(max_rows, std.mem.countScalar(u8, it.rest(), '\n'));
        try testing.expect(std.mem.find(u8, lines, "\"detail\":\"0\"") == null);
        try testing.expectEqualStrings("", j.report(a, ""));
    }
}
