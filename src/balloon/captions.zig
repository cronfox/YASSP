//! Persistent, literal Balloon decorations, independent of the current page.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Captions = @This();

sender: ?Bytes = null,
number: ?Bytes = null,
shown: bool = false,

pub const Kind = enum { sender, number };

pub fn deinit(self: *Captions, gpa: Allocator) void {
    if (self.sender) |text| gpa.free(text);
    if (self.number) |text| gpa.free(text);
}

pub fn clear(self: *Captions, gpa: Allocator, kind: Kind) bool {
    const slot = if (kind == .sender) &self.sender else &self.number;
    gpa.free(slot.* orelse return false);
    slot.* = null;
    if (self.sender == null and self.number == null) self.shown = false;
    return true;
}

pub fn set(self: *Captions, gpa: Allocator, kind: Kind, args: []const Bytes) !bool {
    const label = if (args.len > 0) args[0] else "";
    if (label.len > 4096 or std.mem.findAny(u8, label, "\x00\r\n") != null) return false;
    const current = if (kind == .number and args.len > 1) args[1] else "";
    const maximum = if (kind == .number and args.len > 2) args[2] else "";
    if (label.len == 0 and current.len == 0 and maximum.len == 0) return self.clear(gpa, kind);
    const text = if (current.len == 0 and maximum.len == 0) try gpa.dupe(u8, label) else blk: {
        const n = if (current.len == 0) 0 else std.fmt.parseUnsigned(u32, current, 10) catch return false;
        const total = if (maximum.len == 0) 0 else std.fmt.parseUnsigned(u32, maximum, 10) catch return false;
        const space: Bytes = if (label.len > 0) " " else "";
        if (total == 0) break :blk try std.fmt.allocPrint(gpa, "{s}{s}{d}", .{ label, space, n });
        break :blk try std.fmt.allocPrint(gpa, "{s}{s}{d}/{d}", .{ label, space, n, total });
    };
    _ = self.clear(gpa, kind);
    if (kind == .sender) self.sender = text else self.number = text;
    self.shown = true;
    return true;
}
