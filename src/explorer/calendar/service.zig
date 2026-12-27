//! A single profile calendar follows the resident that opened it. Reading a
//! date and raising an alarm never perform I/O or start a sensor connection.
const std = @import("std");
const calendar = @import("../calendar.zig");
const ical = @import("ical.zig");
const Zones = @import("time.zig").Zones;
const Id = @import("../model.zig").Id;
const Event = @import("../../live_types.zig").Event;
const Notice = @import("../../relay.zig").Notice;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Bytes = []const u8;

const Reminder = struct {
    due: i64,
    item: *const ical.Event,

    fn before(_: void, lhs: Reminder, rhs: Reminder) bool {
        return lhs.due < rhs.due;
    }
};

const Load = struct {
    io: Io,
    base: Bytes,
    skin: Bytes,
    memory: Arena,
    thread: std.Thread = undefined,
    done: std.atomic.Value(bool) = .init(false),
    failure: ?anyerror = null,
    view: calendar.View = .{},
    reminders: []const Reminder = &.{},

    fn destroy(self: *Load) void {
        const gpa = self.memory.child_allocator;
        self.memory.deinit();
        gpa.destroy(self);
    }

    fn run(self: *Load) void {
        defer self.done.store(true, .release);
        self.collect() catch |err| {
            self.failure = err;
        };
    }

    fn collect(self: *Load) !void {
        const a = self.memory.allocator();
        self.view = try calendar.schedule(self.io, a, self.base, self.skin);
        var scratch = Arena.init(self.memory.child_allocator);
        defer scratch.deinit();
        var zones: Zones = .{ .io = self.io, .arena = scratch.allocator() };
        var list: std.ArrayList(Reminder) = .empty;
        for (self.view.days) |day| {
            for (day.marks) |mark| {
                const item = mark.event;
                if (item.private or item.date != day.date) continue;
                const start = try zones.start(item) orelse continue;
                try list.append(a, .{ .due = start - 5 * 60, .item = item });
            }
        }
        std.mem.sort(Reminder, list.items, {}, Reminder.before);
        self.reminders = list.items;
    }
};

// A 60-second delivery window overlaps at most two civil minutes. Rotate
// only the older bucket, so a reload can insert events out of time order.
const Identity = struct { due: i64, key: u64 };

const Minute = struct {
    number: i64 = -1,
    seen: std.AutoHashMapUnmanaged(Identity, void) = .empty,

    fn accept(self: *Minute, gpa: Allocator, number: i64, reminder: Reminder) !bool {
        if (self.number != number) {
            self.seen.clearRetainingCapacity();
            self.number = number;
        }
        if (self.seen.count() == ical.max_view_marks) return false;
        const entry = try self.seen.getOrPut(gpa, .{ .due = reminder.due, .key = reminder.item.key });
        return !entry.found_existing;
    }
};

pub const Service = struct {
    owner: ?Id = null,
    show: bool = false,
    active: ?*Load = null,
    loading: ?*Load = null,
    queued: ?*Load = null,
    reading: []const ical.Mark = &.{},
    generation: u64 = 0,
    pending: ?struct { owner: Id, generation: u64, cancelling: bool = false } = null,
    offered: ?Identity = null,
    delivered: [2]Minute = .{ .{}, .{} },
    allocator: Allocator = undefined,

    pub fn deinit(self: *Service) void {
        if (self.loading) |load| {
            load.thread.join();
            load.destroy();
        }
        if (self.queued) |load| load.destroy();
        if (self.active) |load| load.destroy();
        for (&self.delivered) |*minute| if (minute.seen.capacity() != 0) minute.seen.deinit(self.allocator);
    }

    // A rescan can supersede an in-flight request. Keep just the latest
    // snapshot request and never publish a stale installation in between.
    pub fn request(self: *Service, io: Io, gpa: Allocator, base: Bytes, skin: Bytes, owner: ?Id, show: bool) !void {
        const load = try gpa.create(Load);
        load.* = .{ .io = io, .base = base, .skin = "", .memory = .init(gpa) };
        errdefer load.destroy();
        load.skin = try load.memory.allocator().dupe(u8, skin);
        if (self.loading == null) {
            load.thread = try std.Thread.spawn(.{}, Load.run, .{load});
            self.loading = load;
        } else {
            if (self.queued) |old| old.destroy();
            self.queued = load;
        }
        self.generation +%= 1;
        self.allocator = gpa;
        self.owner = owner;
        self.show = show;
        self.reading = &.{};
        if (self.active) |old| old.destroy();
        self.active = null;
    }

    pub fn ready(self: *Service) bool {
        const load = self.loading orelse return false;
        return load.done.load(.acquire);
    }

    pub fn finish(self: *Service) !void {
        const load = self.loading.?;
        load.thread.join();
        self.loading = null;
        if (self.queued) |next_load| {
            self.queued = null;
            load.destroy();
            errdefer next_load.destroy();
            next_load.thread = try std.Thread.spawn(.{}, Load.run, .{next_load});
            self.loading = next_load;
            return;
        }
        if (load.failure) |err| {
            load.destroy();
            return err;
        }
        self.active = load;
    }

    pub fn read(self: *Service, date: u32) void {
        self.reading = &.{};
        const load = self.active orelse return;
        const days = load.view.days;
        const index = std.sort.lowerBound(ical.Day, days, date, struct {
            fn order(key: u32, day: ical.Day) std.math.Order {
                return std.math.order(key, day.date);
            }
        }.order);
        if (index < days.len and days[index].date == date) self.reading = days[index].marks;
    }

    pub fn dispatch(self: *Service, a: Allocator, now: i64) !?Notice {
        if (self.pending != null) return null;
        const owner = self.owner orelse return null;
        const event = try self.next(a, now) orelse return null;
        self.pending = .{ .owner = owner, .generation = self.generation };
        return .{
            .kind = .calendar,
            .event = event,
            .calendar_generation = self.generation,
            .calendar_until = if (self.offered) |id| id.due + 60 else null,
        };
    }

    pub fn invalidation(self: *const Service) ?Notice {
        const pending = self.pending orelse return null;
        if (pending.generation == self.generation or pending.cancelling) return null;
        return .{ .kind = .calendar, .calendar_generation = pending.generation };
    }

    // No second item is offered until either the consumer or the pipe
    // reader has acquired the previous one. Only an unplayed reminder can
    // be reissued from the replacement snapshot.
    pub fn acknowledge(self: *Service, owner: Id, cancelled: bool) void {
        const pending = self.pending orelse return;
        if (!std.mem.eql(u8, &owner, &pending.owner)) return;
        self.pending = null;
        if (cancelled) if (self.offered) |id| {
            const minute = &self.delivered[@intCast(@mod(@divFloor(id.due, 60), 2))];
            _ = minute.seen.remove(id);
        };
        self.offered = null;
    }

    // The resident grants one slot at a time. Keep all remaining entries
    // here so a refreshed view can cancel stale reminders and reads.
    pub fn next(self: *Service, a: Allocator, now: i64) !?Event {
        const load = self.active orelse return null;
        while (load.reminders.len != 0) {
            const reminder = load.reminders[0];
            if (reminder.due > now) break;
            load.reminders = load.reminders[1..];
            if (now - reminder.due >= 60) continue;
            const number = @divFloor(reminder.due, 60);
            const minute = &self.delivered[@intCast(@mod(number, 2))];
            if (!try minute.accept(self.allocator, number, reminder)) continue;
            self.offered = .{ .due = reminder.due, .key = reminder.item.key };
            return try reminder.item.notification(a, .remind);
        }
        self.offered = null;
        while (self.reading.len != 0) {
            const item = self.reading[0].event;
            self.reading = self.reading[1..];
            if (!item.private) return try item.notification(a, .read);
        }
        return null;
    }
};
