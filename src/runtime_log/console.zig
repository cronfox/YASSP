//! A single supervisor produces whole lines. Only the writer task touches
//! stderr, and it never takes the process-wide debug output lock.
const std = @import("std");
const log = @import("../runtime_log.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Console = @This();

const capacity = 512;
const line_limit = 4096; // Linux PIPE_BUF, including the newline.

pending: ?*Pending = null,
worker: Io.Future(void) = undefined,
unavailable: bool = false,

// The worker must not borrow the Window, a poll arena or any entry fields.
fn start(self: *Console, io: Io, a: Allocator, file: Io.File) !void {
    const pending = try Pending.create(a);
    errdefer a.destroy(pending);
    self.worker = try io.concurrent(Pending.run, .{ pending, io, file });
    self.pending = pending;
}

pub fn submit(self: *Console, io: Io, a: Allocator, file: Io.File, source: Bytes, ghost: Bytes, entry: log.Entry) void {
    if (self.unavailable) return;
    if (self.pending == null) self.start(io, a, file) catch {
        self.unavailable = true;
        return;
    };
    const pending = self.pending.?;
    if (!pending.done.isSet()) pending.enqueue(io, source, ghost, entry);
}

pub fn deinit(self: *Console, io: Io, a: Allocator) void {
    const pending = self.pending orelse return;
    defer a.destroy(pending);
    pending.queue.close(io);
    // Closing drains the backlog, including the final headless poll. Cancel
    // a stalled write rather than waiting for an absent reader at shutdown.
    pending.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(250) } }) catch {
        return self.worker.cancel(io);
    };
    self.worker.await(io);
}

const Pending = struct {
    queue: Io.Queue(Bytes),
    items: [capacity]Bytes,
    // Besides the FIFO, one line may be in writeStreaming and another
    // being formatted. Only successful insertion advances the producer.
    lines: [capacity + 2][line_limit]u8,
    next: usize,
    dropped: u64,
    done: Io.Event,

    fn create(a: Allocator) !*Pending {
        const pending = try a.create(Pending);
        pending.queue = .init(&pending.items);
        pending.next = 0;
        pending.dropped = 0;
        pending.done = .unset;
        return pending;
    }

    fn enqueue(self: *Pending, io: Io, source: Bytes, ghost: Bytes, entry: log.Entry) void {
        self.dropped +|= entry.dropped;
        // Never serialize the packet, typed input or the viewer's local
        // script history. Encode before the supervisor reuses its scratch.
        const line = .{
            .time_ms = entry.time_ms,
            .source = source,
            .ghost = ghost,
            .level = if (entry.level == .err) @as(Bytes, "error") else @tagName(entry.level),
            .category = entry.category,
            .event = entry.event,
            .flow = entry.flow,
            .exchange = entry.exchange,
            .status = entry.status,
            .elapsed_us = entry.elapsed_us,
            .request_bytes = entry.request_bytes,
            .response_bytes = entry.response_bytes,
            .detail = if (entry.category == .script and std.mem.eql(u8, entry.event, "script.original")) @as(Bytes, "") else entry.detail,
            .dropped = self.dropped,
        };
        const bytes = std.fmt.bufPrint(&self.lines[self.next], "{f}\n", .{std.json.fmt(line, .{})}) catch {
            self.dropped +|= 1;
            return;
        };
        // min=0: discard a whole new record rather than wait for space.
        const inserted = self.queue.putUncancelable(io, &.{bytes}, 0) catch return;
        if (inserted == 0) {
            self.dropped +|= 1;
            return;
        }
        self.next = (self.next + 1) % self.lines.len;
        self.dropped = 0;
    }

    fn run(self: *Pending, io: Io, file: Io.File) void {
        defer self.done.set(io);
        while (true) {
            var line = self.queue.getOne(io) catch return;
            while (line.len != 0) {
                const n = file.writeStreaming(io, &.{}, &.{line}, 1) catch |err| switch (err) {
                    error.WouldBlock => {
                        io.sleep(.fromMilliseconds(10), .awake) catch return;
                        continue;
                    },
                    else => return,
                };
                if (n == 0) return;
                line = line[n..];
            }
        }
    }
};

test "runtime log console preserves the in-flight line under pressure and reports lost rows on recovery" {
    const testing = std.testing;
    const io = testing.io;
    const pending = try Pending.create(testing.allocator);
    defer testing.allocator.destroy(pending);
    pending.enqueue(io, "host", "YASSP", .{ .category = .system, .event = "first" });
    var item: [1]Bytes = undefined;
    try testing.expectEqual(1, try pending.queue.get(io, &item, 0));
    const writing = item[0];
    for (0..capacity) |_| pending.enqueue(io, "host", "YASSP", .{ .category = .system, .event = "queued" });
    pending.enqueue(io, "host", "YASSP", .{ .category = .system, .event = "overflow", .dropped = 2 });
    try testing.expect(std.mem.find(u8, writing, "\"event\":\"first\"") != null);
    for (0..capacity) |_| {
        try testing.expectEqual(1, try pending.queue.get(io, &item, 0));
        try testing.expect(std.mem.find(u8, item[0], "\"event\":\"queued\"") != null);
    }
    const oversized: [log.max_detail]u8 = @splat('x');
    pending.enqueue(io, "host", "YASSP", .{ .category = .system, .event = "oversized", .detail = &oversized });
    pending.enqueue(io, "host", "YASSP", .{ .category = .system, .event = "resumed" });
    try testing.expectEqual(1, try pending.queue.get(io, &item, 0));
    const resumed = item[0];
    try testing.expect(std.mem.find(u8, resumed, "\"event\":\"resumed\"") != null);
    try testing.expect(std.mem.find(u8, resumed, "\"dropped\":4") != null);
}

test "runtime log console drains short runs in order without script or wire payloads" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const file = try tmp.dir.createFile(io, "output", .{});
        defer file.close(io);
        var console: Console = .{};
        defer console.deinit(io, testing.allocator);
        var name = "Test\nGhost".*;
        console.submit(io, testing.allocator, file, "one", &name, .{
            .category = .script,
            .event = "script.original",
            .detail = "private script",
            .wire = .{ .request = "private request", .response = "private response", .request_charset = "UTF-8", .response_charset = "UTF-8" },
        });
        @memset(&name, 'x');
        console.submit(io, testing.allocator, file, "two", "Other", .{ .category = .shiori, .event = "OnBoot", .status = 200 });
    }
    var bytes: [1024]u8 = undefined;
    const output = try tmp.dir.readFile(io, "output", &bytes);
    try testing.expect(std.mem.find(u8, output, "private") == null);
    try testing.expect(std.mem.find(u8, output, "wire") == null);
    var lines = std.mem.splitScalar(u8, output, '\n');
    const Row = struct { ghost: Bytes, event: Bytes, status: u16, detail: Bytes };
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const first = try std.json.parseFromSliceLeaky(Row, arena.allocator(), lines.next().?, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings("Test\nGhost", first.ghost);
    try testing.expectEqualStrings("script.original", first.event);
    try testing.expectEqualStrings("", first.detail);
    const last = try std.json.parseFromSliceLeaky(Row, arena.allocator(), lines.next().?, .{ .ignore_unknown_fields = true });
    try testing.expectEqualStrings("OnBoot", last.event);
    try testing.expectEqual(200, last.status);
    try testing.expectEqualStrings("", lines.next().?);
    try testing.expect(lines.next() == null);
}
