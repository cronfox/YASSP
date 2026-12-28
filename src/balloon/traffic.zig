//! Literal counters live separately from script captions. No borrowed
//! network buffers or SHIORI references survive a delivery.
const std = @import("std");
const t = @import("../live_types.zig");
const Traffic = @This();
const eq = std.mem.eql;

pub const Transfer = struct {
    scope: u32 = 0,
    current: ?u32 = null,
    total: u32 = 0,

    pub fn caption(self: Transfer, a: std.mem.Allocator) !?t.Bytes {
        const value = self.current orelse return null;
        if (self.total == 0) return try a.print("{d}", .{value});
        return try a.print("{d}/{d}", .{ value, self.total });
    }
};

pub const Downloads = [4]?Transfer;
http: Downloads = @splat(null),
update: ?Transfer = null,

pub fn at(self: *const Traffic, scope: u32) ?Transfer {
    if (self.update != null and scope == 0) return self.update;
    for (self.http) |job| if (job != null and job.?.scope == scope) return job;
    return null;
}

pub fn downloading(self: *const Traffic) bool {
    for (self.http) |job| if (job != null) return true;
    return false;
}

pub fn observe(self: *Traffic, event: t.Event) bool {
    if (!event.update_started and !event.update_talk) return false;
    const before = self.update;
    if (event.update_started) {
        self.update = .{};
    } else if (eq(u8, event.id, "OnUpdate.OnDownloadBegin") or eq(u8, event.id, "OnUpdateOther.OnDownloadBegin")) {
        if (before == null or event.refs.len < 3) return false;
        self.update = .{
            .current = std.fmt.parseUnsigned(u32, event.refs[1] orelse return false, 10) catch return false,
            .total = std.fmt.parseUnsigned(u32, event.refs[2] orelse return false, 10) catch return false,
        };
    } else if (eq(u8, event.id, "OnUpdateComplete") or eq(u8, event.id, "OnUpdateOtherComplete") or
        eq(u8, event.id, "OnUpdateFailure") or eq(u8, event.id, "OnUpdateOtherFailure") or
        eq(u8, event.id, "OnUpdateResult") or eq(u8, event.id, "OnUpdateResultEx") or eq(u8, event.id, "OnUpdateResultExplorer"))
    {
        self.update = null;
    }
    return !std.meta.eql(before, self.update);
}

test "Balloon traffic keeps sparse downloads independent of verified update progress and releases their counters" {
    const testing = std.testing;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var state: Traffic = .{};
    state.http[0] = .{ .current = 72, .total = 200 };
    state.http[1] = .{ .scope = 42, .current = 340 };
    try testing.expect(!state.observe(.{ .id = "OnUpdateBegin" }));
    try testing.expect(state.observe(.{ .id = "OnUpdateOtherBegin", .update_started = true }));
    try testing.expect(state.observe(.{ .id = "OnUpdateOther.OnDownloadBegin", .update_talk = true, .refs = &.{ "x.txt", "2", "4" } }));
    try testing.expectEqualStrings("2/4", (try state.at(0).?.caption(a)).?);
    try testing.expectEqualStrings("340", (try state.at(42).?.caption(a)).?);
    try testing.expect(state.at(1) == null);
    try testing.expect(!state.observe(.{ .id = "OnUpdateOtherFailure" }));
    try testing.expect(state.observe(.{ .id = "OnUpdateOtherFailure", .update_talk = true }));
    try testing.expectEqualStrings("72/200", (try state.at(0).?.caption(a)).?);
}
