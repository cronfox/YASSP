//! Main-thread wx messenger. Row numbers are scoped to the displayed snapshot.
const std = @import("std");
const lang = @import("../i18n.zig");
const wx = @import("wx.zig");
const c = wx.c;
const Id = @import("../explorer/model.zig").Id;
const Bytes = []const u8;
const max_ghosts = @import("../live_types.zig").max_ghosts;

pub const Recipient = struct { id: Id, name: Bytes, root: Bytes };
pub const Message = struct { id: Id, body: Bytes };
const Action = union(enum) { idle, close, send: Message };

const Snapshot = struct {
    ids: [max_ghosts]?Id = undefined,
    count: usize = 0,

    fn matches(self: *const Snapshot, rows: []const Recipient) bool {
        if (rows.len != self.count) return false;
        for (self.ids[0..self.count], rows) |id, row| if (id == null or !std.mem.eql(u8, &id.?, &row.id)) return false;
        return true;
    }

    fn remember(self: *Snapshot, rows: []const Recipient) void {
        self.count = rows.len;
        for (self.ids[0..self.count], rows) |*id, row| id.* = row.id;
    }

    fn selected(self: *const Snapshot, index: c_int) ?Id {
        const i = std.math.cast(usize, index) orelse return null;
        return if (i < self.count) self.ids[i] else null;
    }

    fn selection(self: *const Snapshot, index: c_int, rows: []const Recipient) c_int {
        const id = self.selected(index) orelse return -1;
        for (rows, 0..) |row, i| if (std.mem.eql(u8, &row.id, &id)) return @intCast(i);
        return -1;
    }

    fn message(self: *const Snapshot, index: c_int, body: Bytes) !Message {
        return .{ .id = self.selected(index) orelse return error.StaleSelection, .body = body };
    }
};

pub const Window = struct {
    api: *const c.YasspMessengerApi,
    view: *c.YasspMessenger,
    snapshot: Snapshot = .{},
    dirty: bool = true,

    pub fn open() !Window {
        const api = (try wx.get()).messenger;
        const view = api.*.create.?(@import("../session/messenger.zig").max_input) orelse return error.DialogUnavailable;
        return .{ .api = api, .view = view };
    }

    pub fn deinit(self: *Window) void {
        self.api.destroy.?(self.view);
    }

    pub fn forget(self: *Window, id: Id) void {
        for (self.snapshot.ids[0..self.snapshot.count]) |*row| {
            if (row.* != null and std.mem.eql(u8, &row.*.?, &id)) row.* = null;
        }
    }

    pub fn present(self: *Window) void {
        self.api.present.?(self.view);
    }

    pub fn poll(self: *Window, a: std.mem.Allocator, rows: []const Recipient) !Action {
        var input: c.YasspMessengerInput = undefined;
        // Any other wx window could have dispatched Send. Consume it against
        // the visible IDs before ever replacing the choice list.
        switch (self.api.poll.?(self.view, &input)) {
            0 => {},
            1 => return .{ .send = self.snapshot.message(input.index, input.text[0..input.length]) catch {
                try self.result(error.GhostStopped);
                return .idle;
            } },
            2 => return .close,
            else => return error.DialogUnavailable,
        }
        if (self.dirty or !self.snapshot.matches(rows)) {
            const index = self.snapshot.selection(input.index, rows);
            var labels: [max_ghosts][*:0]const u8 = undefined;
            for (rows, 0..) |row, i| {
                const title = try a.print("[{d}] {s} — {s}", .{ i + 1, std.fs.path.basename(row.root), row.name });
                var escaped: std.ArrayList(u8) = .empty;
                labels[i] = (try @import("../wine/picker.zig").displayPath(a, &escaped, title)).ptr;
            }
            if (self.api.update.?(self.view, @import("../explorer/window.zig").label, &labels, rows.len, index) == 0)
                return error.DialogUnavailable;
            self.snapshot.remember(rows);
            self.dirty = false;
        }
        return .idle;
    }

    pub fn result(self: *Window, response: anyerror!Bytes) !void {
        const success = if (response) |_| true else |_| false;
        const text = if (response) |reply|
            if (reply.len == 0) lang.text(.messenger_silent) else reply
        else |err|
            lang.text(switch (err) {
                error.InvalidMessage => .messenger_invalid,
                error.UnrepresentableCharacter, error.UnsupportedCharset => .messenger_encoding,
                error.GhostStopped, error.ChildDisconnected => .messenger_gone,
                else => .messenger_failed,
            });
        if (self.api.result.?(self.view, text.ptr, text.len, @intFromBool(success)) == 0)
            return error.DialogUnavailable;
    }
};

test "local messenger keeps the original send target across reordering and never selects a replacement" {
    const first: Recipient = .{ .id = @splat('a'), .name = "Twins", .root = "/a" };
    const second: Recipient = .{ .id = @splat('b'), .name = "Twins", .root = "/b" };
    var rows: Snapshot = .{};
    rows.remember(&.{ first, second });
    const send = try rows.message(1, "secret");
    try std.testing.expectEqual(second.id, send.id);
    try std.testing.expectEqual(0, rows.selection(1, &.{second}));
    var replacement = second;
    replacement.id = @splat('c');
    try std.testing.expectEqual(-1, rows.selection(1, &.{ first, replacement }));
    try std.testing.expectError(error.StaleSelection, rows.message(-1, "secret"));
    try std.testing.expectError(error.StaleSelection, rows.message(2, "secret"));
    rows.remember(&.{ first, replacement });
    try std.testing.expectEqual(second.id, send.id);
    var window: Window = .{ .snapshot = rows, .api = undefined, .view = undefined };
    window.forget(first.id);
    try std.testing.expectEqual(-1, window.snapshot.selection(0, &.{ first, replacement }));
    try std.testing.expectError(error.StaleSelection, window.snapshot.message(0, "stale"));
    try std.testing.expectEqual(replacement.id, (try window.snapshot.message(1, "current")).id);
}
