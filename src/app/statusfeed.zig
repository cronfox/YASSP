//! Public local status only. The supervisor samples once for all residents;
//! each interpreter has its own notification baseline and speaking queue.
const std = @import("std");
const ipc = @import("../ipc.zig");
const t = @import("../live_types.zig");
const charset = @import("../charset.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const testing = std.testing;
const windows = @import("builtin").os.tag == .windows;

// Fixed private ABI with platform/status_windows.c. UTC is used only for the
// high-water mark; a zone or DST change must not replay an old installation.
const Date = extern struct {
    utc: u64 = 0,
    local: [6]u16 = @splat(0),

    fn formatLocal(self: Date, a: Allocator) !Bytes {
        if (self.utc == 0) return "";
        const d = self.local;
        return a.print("{d},{d},{d},{d},{d},{d}", .{ d[0], d[1], d[2], d[3], d[4], d[5] });
    }
};

const Row = extern struct {
    date: Date = .{},
    result: u32 = 0,
    code: u32 = 0,
    title: [1024]u8 = @splat(0),

    fn reference(self: *const Row, a: Allocator, encoding: Bytes) !Bytes {
        const state: Bytes = switch (self.result) {
            0 => "not_started",
            1 => "in_progress",
            2 => "success",
            3 => "success_with_errors",
            4 => "fail",
            5 => "abort",
            else => "unknown",
        };
        const title = std.mem.sliceTo(&self.title, 0);
        const value = if (charset.check(title, encoding)) |_| title else |_| "";
        const line = try a.print("{s}\x01{X:0>8}\x01{s}\x01{s}", .{ state, self.code, try self.date.formatLocal(a), value });
        for (line[line.len - value.len ..]) |*c| {
            if (std.ascii.isControl(c.*)) c.* = ' ';
        }
        return line;
    }
};

const Sample = extern struct {
    checked: Date = .{},
    installed: Date = .{},
    rows: [8]Row = @splat(.{}),
    sampled_utc: u64 = 0,
    total: u32 = 0,
    history_available: u32 = 0,
    materia: u32 = 0,
    nekodorif: u32 = 0,
};

pub const Cursor = struct {
    startup: bool = false,
    after_utc: ?u64 = null,

    pub fn companions(self: *Cursor, sample: *const Sample) u8 {
        if (!self.startup) return 0;
        self.startup = false;
        return @as(u8, @intFromBool(sample.materia == 1)) | (@as(u8, @intFromBool(sample.nekodorif == 1)) << 1);
    }

    pub fn update(self: *Cursor, a: Allocator, sample: *const Sample, encoding: Bytes) !?t.Event {
        const history = sample.history_available == 1;
        if (!history and sample.installed.utc == 0 and sample.checked.utc == 0) return null;
        const rows = sample.rows[0..if (history) @min(sample.total, sample.rows.len) else 0];
        // LastInstallationSuccessDate can lag, or exclude a failed operation.
        // QueryHistory is newest first. Do not announce a scan or a purge.
        var latest = sample.installed;
        if (rows.len != 0 and rows[0].date.utc > latest.utc) latest = rows[0].date;
        if (self.after_utc) |previous| if (latest.utc <= previous) return null;
        const refs = try a.alloc(?Bytes, rows.len + 2);
        refs[0] = try sample.checked.formatLocal(a);
        refs[1] = try latest.formatLocal(a);
        for (rows, refs[2..]) |*row, *ref| ref.* = try row.reference(a, encoding);
        // The first reliable sample can be date-only or confirmed empty.
        // Use its observation time as a floor, never as a reported date.
        // Advancing that floor on later scans would hide updates during outages.
        const notify = self.after_utc == null;
        self.after_utc = if (notify) @max(sample.sampled_utc, latest.utc) else latest.utc;
        return .{ .id = "OnOSUpdateInfo", .notify = notify, .refs = refs, .external = true, .confidential = true };
    }
};

/// Only speaking events wait for a free turn. Keep at most one execution,
/// independently of the two one-shot presence bits.
pub const Pending = struct {
    companions: u8 = 0,
    memory: ?std.heap.ArenaAllocator = null,
    refs: ?[]const ?Bytes = null,

    pub fn deinit(self: *Pending) void {
        if (self.memory) |*mem| mem.deinit();
        self.* = .{};
    }

    pub fn replace(self: *Pending, gpa: Allocator, refs: []const ?Bytes) !void {
        var pool = std.heap.ArenaAllocator.init(gpa);
        errdefer pool.deinit();
        const a = pool.allocator();
        const owned = try a.alloc(?Bytes, refs.len);
        for (owned, refs) |*dst, src| dst.* = if (src) |s| try a.dupe(u8, s) else null;
        if (self.memory) |*mem| mem.deinit();
        self.memory = pool;
        self.refs = owned;
    }

    pub fn take(self: *Pending, talkable: bool) ?t.Event {
        if (!talkable) return null;
        if (self.companions != 0) {
            const materia = self.companions & 1 != 0;
            self.companions &= self.companions - 1;
            return .{ .id = if (materia) "OnEmbryoExist" else "OnNekodorifExist", .external = true, .confidential = true };
        }
        const refs = self.refs orelse return null;
        self.refs = null;
        return .{ .id = "OnOSUpdateInfo", .refs = refs, .external = true, .confidential = true };
    }
};

extern fn yassp_status_sample(*Sample, usize, c_int) void;

/// COM calls into local Windows services can stall. Run them in a disposable
/// copy of this executable using the existing timed, cancellable IPC channel.
pub fn worker(io: Io, a: Allocator, startup: bool) !void {
    if (!windows) return error.UnsupportedPlatform;
    var sample = std.mem.zeroes(Sample);
    yassp_status_sample(&sample, @sizeOf(Sample), @intFromBool(startup));
    try ipc.send(io, .stdout(), .ready, std.mem.asBytes(&sample));
    _ = try ipc.receive(io, a, .stdin());
}

pub const Source = struct {
    future: ?Io.Future(bool) = null,
    done: Io.Event = .unset,
    due: u64 = 0,
    started: u64 = 0,
    first: bool = true,
    sample: if (windows) Sample else void = if (windows) .{} else {},

    fn read(self: *Source, io: Io, gpa: Allocator, exe: Bytes, startup: bool) bool {
        defer self.done.set(io);
        var child = ipc.Client.spawn(io, gpa, &.{ exe, if (startup) "__statusboot" else "__statusfeed" }) catch return false;
        defer child.close(io);
        if (child.ready.len != @sizeOf(Sample)) return false;
        @memcpy(std.mem.asBytes(&self.sample), child.ready);
        return true;
    }

    pub fn close(self: *Source, io: Io) void {
        if (self.future) |*task| _ = task.cancel(io);
        self.future = null;
    }

    // Start the presence probe before the first SHIORI loads. Later Ghosts
    // need a fresh baseline, not presence or a full minute's wait.
    pub fn opening(self: *Source, io: Io, gpa: Allocator, exe: Bytes) void {
        if (!windows) return;
        if (self.first) {
            _ = self.poll(io, gpa, exe);
        } else if (self.future == null) {
            self.due = @min(self.due, self.started +| 5000);
        }
    }

    pub fn poll(self: *Source, io: Io, gpa: Allocator, exe: Bytes) ?*const Sample {
        if (!windows) return null;
        const now = @import("../relay.zig").time(io);
        if (self.future) |*task| {
            if (!self.done.isSet()) {
                if (now -| self.started >= 8000) self.close(io);
                return null;
            }
            const valid = task.await(io);
            self.future = null;
            return if (valid) &self.sample else null;
        }
        if (now < self.due) return null;
        self.done.reset();
        self.started = now;
        self.due = now +| std.time.ms_per_min;
        const startup = self.first;
        self.first = false;
        self.future = io.concurrent(read, .{ self, io, gpa, exe, startup }) catch return null;
        return null;
    }
};

test "status feed distinguishes checks, missed samples, failed installs and history resets" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var sample: Sample = .{};
    var cursor: Cursor = .{};
    try testing.expectEqual(null, try cursor.update(a, &sample, "UTF-8"));
    sample.checked = .{ .utc = 50, .local = .{ 2025, 12, 25, 9, 3, 2 } };
    sample.history_available = 1;
    const initial = (try cursor.update(a, &sample, "UTF-8")).?;
    try testing.expect(initial.notify and initial.external and initial.confidential);
    try testing.expectEqualStrings("OnOSUpdateInfo", initial.id);
    try testing.expectEqualDeep(@as([]const ?Bytes, &.{ "2025,12,25,9,3,2", "" }), initial.refs);
    sample.checked.utc += 1;
    try testing.expectEqual(null, try cursor.update(a, &sample, "UTF-8"));
    sample.total = 1;
    sample.rows[0] = .{ .result = 4, .code = 0x80240022, .date = .{ .utc = 52, .local = .{ 2025, 12, 25, 9, 5, 1 } } };
    @memcpy(sample.rows[0].title[0..8], "KB\r\nA\x01BC");
    sample.history_available = 0;
    try testing.expectEqual(null, try cursor.update(a, &sample, "UTF-8"));
    sample.history_available = 1;
    const failed = (try cursor.update(a, &sample, "UTF-8")).?;
    try testing.expect(!failed.notify and failed.external and failed.confidential);
    try testing.expectEqualStrings("2025,12,25,9,5,1", failed.refs[1].?);
    try testing.expectEqualStrings("fail\x0180240022\x012025,12,25,9,5,1\x01KB  A BC", failed.refs[2].?);
    try testing.expectEqual(null, try cursor.update(a, &sample, "UTF-8"));
    sample.total = 0;
    try testing.expectEqual(null, try cursor.update(a, &sample, "UTF-8"));
    sample.total = 1;
    sample.rows[0].date.local[3] = 10; // time zone changed, not another update
    try testing.expectEqual(null, try cursor.update(a, &sample, "UTF-8"));
    sample.rows[0].date.utc += 1;
    try testing.expect(!(try cursor.update(a, &sample, "UTF-8")).?.notify);
}

test "status feed recovery ignores pre-launch history but catches a failed update during the gap" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const boot = Sample{
        .sampled_utc = 1200,
        .installed = .{ .utc = 900, .local = .{ 2025, 12, 25, 9, 0, 0 } },
    };
    var cursor: Cursor = .{};
    const initial = (try cursor.update(a, &boot, "UTF-8")).?;
    try testing.expect(initial.notify);
    try testing.expectEqualStrings("2025,12,25,9,0,0", initial.refs[1].?);
    var recovered = boot;
    recovered.sampled_utc = 1201;
    recovered.history_available = 1;
    recovered.total = 1;
    recovered.rows[0] = .{ .result = 4, .code = 0x80070005, .date = .{ .utc = 1000, .local = .{ 2025, 12, 25, 10, 0, 0 } } };
    try testing.expectEqual(null, try cursor.update(a, &recovered, "UTF-8"));
    try testing.expectEqual(null, try cursor.update(a, &recovered, "UTF-8"));
    var delayed: Cursor = .{};
    _ = try delayed.update(a, &boot, "UTF-8");
    recovered.sampled_utc = 1203;
    recovered.rows[0].date = .{ .utc = 1202, .local = .{ 2025, 12, 25, 12, 2, 0 } };
    for ([_]*Cursor{ &cursor, &delayed }) |recipient| {
        const event = (try recipient.update(a, &recovered, "UTF-8")).?;
        try testing.expect(!event.notify);
        try testing.expectEqualStrings("fail\x0180070005\x012025,12,25,12,2,0\x01", event.refs[2].?);
        try testing.expectEqual(null, try recipient.update(a, &recovered, "UTF-8"));
    }
}

test "status feed distinguishes confirmed empty history from an unavailable provider" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var empty: Cursor = .{};
    var unknown: Cursor = .{};
    var sample = Sample{ .sampled_utc = 100 };
    try testing.expectEqual(null, try unknown.update(a, &sample, "UTF-8"));
    sample.history_available = 1;
    const initial = (try empty.update(a, &sample, "UTF-8")).?;
    try testing.expect(initial.notify);
    try testing.expectEqualDeep(@as([]const ?Bytes, &.{ "", "" }), initial.refs);
    try testing.expectEqual(null, try empty.update(a, &sample, "UTF-8"));
    sample.history_available = 0;
    try testing.expectEqual(null, try empty.update(a, &sample, "UTF-8"));
    sample.history_available = 1;
    sample.sampled_utc = 110;
    sample.total = 1;
    sample.rows[0] = .{ .result = 2, .date = .{ .utc = 105, .local = .{ 2025, 12, 25, 0, 1, 45 } } };
    const first = (try empty.update(a, &sample, "UTF-8")).?;
    try testing.expect(!first.notify);
    try testing.expectEqualStrings("2025,12,25,0,1,45", first.refs[1].?);
    try testing.expect((try unknown.update(a, &sample, "UTF-8")).?.notify);
}

test "status feed does not replay the same successful installation when history catches up" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var cursor: Cursor = .{};
    var sample = Sample{ .history_available = 1, .installed = .{ .utc = 200, .local = .{ 2025, 12, 25, 10, 11, 12 } } };
    try testing.expect((try cursor.update(a, &sample, "UTF-8")).?.notify);
    sample.total = 1;
    sample.rows[0] = .{ .result = 2, .date = sample.installed };
    try testing.expectEqual(null, try cursor.update(a, &sample, "UTF-8"));
    sample.installed.utc += 1;
    sample.installed.local[5] += 1;
    const next = (try cursor.update(a, &sample, "UTF-8")).?;
    try testing.expect(!next.notify);
    try testing.expectEqualStrings("2025,12,25,10,11,13", next.refs[1].?);
    sample.total += 1;
    sample.rows[0].date = sample.installed;
    try testing.expectEqual(null, try cursor.update(a, &sample, "UTF-8"));
}

test "status feed keeps reversible CP932 titles, hexadecimal HRESULTs and legacy silent boot" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var sample: Sample = .{ .history_available = 1, .total = 2 };
    const stamp = Date{ .utc = 123, .local = .{ 2025, 2, 3, 4, 5, 6 } };
    sample.rows[0] = .{ .date = stamp, .result = 3, .code = 0x000000af };
    sample.rows[1] = .{ .date = stamp, .result = 2 };
    @memcpy(sample.rows[0].title[0..4], "𠀀");
    @memcpy(sample.rows[1].title[0..3], "あ");
    var cursor: Cursor = .{};
    const ev = (try cursor.update(a, &sample, "CP932")).?;
    const Capture = struct {
        fn call(_: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            try testing.expect(std.mem.startsWith(u8, frame, "GET Sentence SHIORI/2.3\r\n"));
            try testing.expect(std.mem.find(u8, frame, "Event: OnOSUpdateInfo\r\nReference0: \r\nReference1: 2025,2,3,4,5,6\r\nReference2: success_with_errors\x01000000AF\x012025,2,3,4,5,6\x01\r\nReference3: success\x0100000000\x012025,2,3,4,5,6\x01\x82\xa0\r\n") != null);
            return "SHIORI/2.3 200 OK\r\nSentence: ignored\r\n\r\n";
        }
    };
    var client = @import("../shiori/events.zig").Client{ .context = &cursor, .call = Capture.call, .charset = "CP932", .legacy = "2.3" };
    try testing.expect((try client.request(a, ev)).script == null);
}

test "status feed companion edges survive busy playback once and never imply update availability" {
    var queue: Pending = .{};
    defer queue.deinit();
    const sample = Sample{ .materia = 1, .nekodorif = 1 };
    var cursor: Cursor = .{ .startup = true };
    const flags = cursor.companions(&sample);
    queue.companions |= flags;
    try testing.expectEqual(0, cursor.companions(&sample));
    var late: Cursor = .{};
    try testing.expectEqual(0, late.companions(&sample));
    try testing.expectEqual(null, queue.take(false));
    const first = queue.take(true).?;
    try testing.expect(first.external and first.confidential and !first.notify and first.refs.len == 0);
    try testing.expectEqualStrings("OnEmbryoExist", first.id);
    try testing.expectEqualStrings("OnNekodorifExist", queue.take(true).?.id);
    try testing.expectEqual(null, queue.take(true));
}

test "status feed coalesces busy executions and owns their fields until dispatch" {
    var queue: Pending = .{};
    defer queue.deinit();
    var title = "first".*;
    try queue.replace(testing.allocator, &.{&title});
    title = "later".*;
    try queue.replace(testing.allocator, &.{&title});
    title = "wrong".*;
    try testing.expectEqual(null, queue.take(false));
    const event = queue.take(true).?;
    try testing.expectEqualStrings("later", event.refs[0].?);
    try testing.expect(event.external and event.confidential and !event.notify);
    try testing.expectEqual(null, queue.take(true));
}
