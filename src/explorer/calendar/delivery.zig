//! The supervisor keeps the list. Only one appointment can wait in the
//! resident, and the pipe reader never waits for a speaking SHIORI.
const std = @import("std");
const t = @import("../../live_types.zig");
const charset = @import("../../charset.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;

// Calendar references are positional. Unlike media extensions they cannot be
// compacted when one provider field is outside the Ghost's code page.
pub fn forRecipient(a: Allocator, event: t.Event, label: Bytes) !t.Event {
    if (std.ascii.eqlIgnoreCase(label, "UTF-8")) return event;
    var adapted: ?[]?Bytes = null;
    for (event.refs, 0..) |ref, i| {
        charset.check(ref orelse continue, label) catch |err| switch (err) {
            error.UnrepresentableCharacter => {
                if (adapted == null) adapted = try a.dupe(?Bytes, event.refs);
                adapted.?[i] = "";
            },
            else => return err,
        };
    }
    var result = event;
    if (adapted) |refs| result.refs = refs;
    return result;
}

const Item = struct {
    memory: std.heap.ArenaAllocator,
    event: t.Event,
    expires: ?i64,

    pub fn destroy(self: *Item) void {
        const gpa = self.memory.child_allocator;
        self.memory.deinit();
        gpa.destroy(self);
    }
};

pub const Inbox = struct {
    pending: std.atomic.Value(?*Item) = .init(null),
    // Only the pipe reader writes or inspects the generation. It can
    // check it without dereferencing an item the interpreter may own.
    generation: u64 = 0,
    consumed: std.atomic.Value(enum(u8) { none, taken, cancelled }) = .init(.none),

    pub fn deinit(self: *Inbox) void {
        if (self.pending.load(.acquire)) |item| item.destroy();
    }

    pub fn offer(self: *Inbox, gpa: Allocator, event: t.Event, expires: ?i64, generation: u64) !void {
        // One pipe writer. Never borrow from its frame or accept a local
        // security context, raw SHIORI request, or provider-chosen ID.
        if (self.pending.load(.acquire) != null) return error.CalendarBusy;
        const id: Bytes = if (std.mem.eql(u8, event.id, "OnScheduleRead")) "OnScheduleRead" else if (std.mem.eql(u8, event.id, "OnSchedule5MinutesToGo")) "OnSchedule5MinutesToGo" else return error.InvalidWorkerCommand;
        const item = try gpa.create(Item);
        item.* = .{
            .memory = .init(gpa),
            .expires = expires,
            .event = .{ .id = id, .external = true, .confidential = true, .sender_type = "external,calendar" },
        };
        errdefer item.destroy();
        const a = item.memory.allocator();
        const refs = try a.alloc(?Bytes, event.refs.len);
        for (refs, event.refs) |*dst, src| dst.* = if (src) |value| try a.dupe(u8, value) else null;
        item.event.refs = refs;
        self.generation = generation;
        self.pending.store(item, .release);
    }

    pub fn invalidate(self: *Inbox, generation: u64) void {
        if (self.generation != generation) return;
        const item = self.pending.swap(null, .acq_rel) orelse return;
        item.destroy();
        self.consumed.store(.cancelled, .release);
    }

    pub fn take(self: *Inbox) ?*Item {
        const item = self.pending.swap(null, .acq_rel) orelse return null;
        self.consumed.store(.taken, .release);
        return item;
    }
};
