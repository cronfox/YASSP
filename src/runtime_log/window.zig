//! The main process owns one modeless viewer. Only the supervisor assigns
//! the Ghost identity; a record never selects a resident by display name.
const std = @import("std");
const log = @import("../runtime_log.zig");
const History = @import("history.zig");
const Console = @import("console.zig");
const wx = @import("../ui/wx.zig");
const c = wx.c;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Window = @This();

host: log.Journal = .{},
options: log.Options = .{},
console: bool = false,
output: Console = .{},
developer: bool = false,
history: History = .{},
view: ?*c.YasspLogView = null,
api: *const c.YasspLogApi = undefined,
sent: u64 = 0,

pub fn init(io: std.Io, a: Allocator, developer: bool, verbose: bool, packets: bool) Window {
    const opts = log.Options{ .enabled = developer or verbose, .verbose = verbose, .packets = developer and packets, .epoch = 1 };
    return .{ .host = .init(io, a, opts), .options = opts, .console = verbose, .developer = developer };
}

fn clear(self: *Window) void {
    self.options.epoch +%= 1;
    self.host.configure(self.options);
    self.history.clear(self.host.gpa);
    if (self.view) |view| self.api.append.?(view, null, 0, self.history.next, 0);
    self.sent = self.history.next - 1;
}

fn close(self: *Window) void {
    if (self.view) |view| self.api.destroy.?(view);
    self.view = null;
    self.options.packets = false;
    self.options.verbose = self.console;
    self.clear();
}

pub fn deinit(self: *Window) void {
    self.close();
    self.history.deinit(self.host.gpa);
    self.output.deinit(self.host.io, self.host.gpa);
    self.host.deinit();
}

pub fn developerMode(self: *Window, enabled: bool) void {
    if (enabled == self.developer) return;
    self.developer = enabled;
    self.options.enabled = enabled or self.console;
    self.close();
}

pub fn open(self: *Window) !void {
    if (!self.developer) return error.DeveloperDisabled;
    if (self.view == null) {
        self.api = wx.runtimeLog() orelse return error.DialogUnavailable;
        self.view = self.api.create.?(@import("../explorer/window.zig").label, @intFromBool(self.options.verbose), @intFromBool(self.options.packets)) orelse return error.DialogUnavailable;
        self.sent = self.history.first() - 1;
    }
    self.api.present.?(self.view.?);
}

pub fn ingest(self: *Window, source: Bytes, ghost: Bytes, entry: log.Entry) void {
    if (!self.options.enabled or entry.epoch != self.options.epoch) return;
    if (self.console) self.output.submit(self.host.io, self.host.gpa, .stderr(), source, ghost, entry);
    if (!self.developer or (entry.wire != null and !self.options.packets)) return;
    self.history.append(self.host.gpa, source, ghost, entry) catch {
        self.history.dropped +|= 1;
    };
}

pub fn collect(self: *Window, a: Allocator) void {
    const relay = @import("../relay.zig");
    var lines = std.mem.tokenizeScalar(u8, self.host.report(a, ""), '\n');
    while (lines.next()) |line| {
        const msg = relay.decode(relay.Notice, a, line) catch continue;
        if (msg.log_entry) |entry| self.ingest("host", "YASSP", entry.*);
    }
}

fn refresh(self: *Window, view: *c.YasspLogView) void {
    const oldest = self.history.first();
    self.sent = @max(self.sent, oldest - 1);
    if (self.sent + 1 >= self.history.next) return;
    // Bound work per pump even when several busy Ghosts start together.
    var rows: [256]c.YasspLogRow = undefined;
    const count: usize = @intCast(@min(self.history.next - self.sent - 1, rows.len));
    for (rows[0..count], 0..) |*row, i| row.* = self.history.row(self.sent + 1 + i).?;
    self.api.append.?(view, &rows, count, oldest, self.history.dropped);
    self.sent += count;
}

/// Returns true only when the pipe owners must receive a new capture policy.
pub fn pump(self: *Window, a: Allocator, pulse: wx.Pulse) bool {
    const view = self.view orelse return false;
    self.refresh(view);
    var input = std.mem.zeroes(c.YasspLogInput);
    const action = self.api.poll.?(view, &input);
    switch (action) {
        c.YLOG_IDLE => return false,
        c.YLOG_CONFIGURE => {
            const revoke = self.options.packets and input.packets == 0;
            self.options.verbose = input.verbose != 0;
            self.options.packets = input.packets != 0;
            if (revoke) {
                self.options.epoch +%= 1;
                self.history.forgetPackets();
            }
            self.host.configure(self.options);
        },
        c.YLOG_CLEAR => self.clear(),
        c.YLOG_INSPECT => {
            const pair = if (self.options.packets) self.history.packets(a, input.id) catch null else null;
            self.api.inspect.?(view, input.id, if (pair) |*data| data else null);
            return false;
        },
        c.YLOG_SAVE_CSV, c.YLOG_SAVE_JSON => {
            self.api.save.?(view, @intFromBool(action == c.YLOG_SAVE_JSON), pulse);
            return false;
        },
        else => self.close(),
    }
    return true;
}

test "runtime log revocation drops old resident batches and body capture does not return on unlock" {
    const testing = std.testing;
    var w = init(testing.io, testing.allocator, true, false, true);
    defer w.deinit();
    var item = log.Entry{ .epoch = 1, .category = .shiori, .event = "OnBoot", .packet = .captured, .wire = .{
        .request = "QQ==",
        .response = "",
        .request_charset = "ASCII",
        .response_charset = "ASCII",
    } };
    w.ingest("one", "Example", item);
    try testing.expect(w.history.row(1).?.packet == 1);
    w.developerMode(false);
    w.developerMode(true);
    w.ingest("one", "Example", item);
    try testing.expect(w.history.rows.len == 0 and !w.options.packets);
    item.epoch = w.options.epoch;
    w.ingest("one", "Example", item);
    try testing.expectEqual(0, w.history.rows.len);
    w.host.begin().log(.info, .system, "started", "", .{});
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    w.collect(pool.allocator());
    try testing.expectEqualStrings("started", std.mem.span(w.history.row(2).?.event));
}
