//! Each talk can have one outstanding kernel wait. The waiter owns the named
//! handle and wakes the resident loop; only the resident thread touches the VM.
const std = @import("std");
const builtin = @import("builtin");
const win = std.os.windows;
const api = @import("../platform/win32.zig");

pub const Request = struct {
    name: []const u8,
    timeout_ms: u64 = 0,

    // The name borrows the VM token only until start().
    pub fn parse(args: []const []const u8) ?Request {
        if (args.len == 0 or args.len > 2 or args[0].len == 0 or std.mem.findAny(u8, args[0], "\x00\r\n") != null) return null;
        var request: Request = .{ .name = args[0] };
        if (args.len == 2 and args[1].len != 0) {
            const ms = std.mem.cutPrefix(u8, args[1], "--timeout=") orelse args[1];
            if (std.mem.findNone(u8, ms, "0123456789") != null) return null;
            request.timeout_ms = std.fmt.parseUnsigned(u64, ms, 10) catch return null;
        }
        return request;
    }
};

const Result = enum { inactive, pending, signaled, timed_out, failed };

const Timeout = struct {
    deadline: ?u64,

    fn init(now: u64, ms: u64) Timeout {
        return .{ .deadline = if (ms == 0) null else now +| ms };
    }

    fn remaining(self: Timeout, now: u64) ?u32 {
        const infinite = std.math.maxInt(u32);
        const deadline = self.deadline orelse return infinite;
        if (now >= deadline) return null;
        return @intCast(@min(deadline - now, infinite - 1));
    }
};

fn time(io: std.Io) u64 {
    return @intCast(@max(0, std.Io.Clock.awake.now(io).toMilliseconds()));
}

pub const Wait = struct {
    work: ?std.Io.Future(Result) = null,
    done: std.Io.Event = .unset,
    stop: win.HANDLE = undefined,
    io: std.Io = undefined,

    pub fn active(self: *const Wait) bool {
        return self.work != null;
    }

    // Both `self` (in the resident Player) and the bridge event stay in place
    // until completion or cancellation joins the waiter.
    pub fn start(self: *Wait, request: Request, io: std.Io, wake: *std.Io.Event) !void {
        if (builtin.os.tag != .windows) return;
        std.debug.assert(!self.active());
        const object = Native.open(request.name) orelse return;
        errdefer object.close();
        self.stop = api.CreateEventW(null, 1, 0, null) orelse return error.EventUnavailable;
        errdefer win.CloseHandle(self.stop);
        self.io = io;
        self.done.reset();
        self.work = try io.concurrent(Native.run, .{ object, self.stop, request.timeout_ms, io, &self.done, wake });
    }

    fn finish(self: *Wait) Result {
        if (builtin.os.tag != .windows) unreachable;
        const result = self.work.?.await(self.io);
        self.work = null;
        win.CloseHandle(self.stop);
        return result;
    }

    pub fn cancel(self: *Wait) void {
        if (builtin.os.tag != .windows or !self.active()) return;
        _ = api.SetEvent(self.stop);
        _ = self.finish();
    }

    pub fn poll(self: *Wait) Result {
        if (!self.active()) return .inactive;
        if (!self.done.isSet()) return .pending;
        return self.finish();
    }
};

const Native = struct {
    handle: win.HANDLE,
    kind: enum { event, mutex, semaphore },

    fn open(name: []const u8) ?Native {
        // A MAX_PATH name needs at most three UTF-8 bytes per UTF-16 unit.
        // Size the conversion buffer for the worst case before checking units.
        const max_units = 260;
        if (name.len > 3 * max_units) return null;
        var buf: [3 * max_units + 1]u16 = undefined;
        const len = std.unicode.utf8ToUtf16Le(&buf, name) catch return null;
        if (len > max_units) return null;
        buf[len] = 0;
        const wide = buf[0..len :0];
        if (api.OpenEventW(api.synchronize, 0, wide)) |h| return .{ .handle = h, .kind = .event };
        if (api.OpenMutexW(api.synchronize | api.mutex_modify_state, 0, wide)) |h| return .{ .handle = h, .kind = .mutex };
        if (api.OpenSemaphoreW(api.synchronize | api.semaphore_modify_state, 0, wide)) |h| return .{ .handle = h, .kind = .semaphore };
        return null;
    }

    fn close(self: Native) void {
        if (builtin.os.tag != .windows) unreachable;
        win.CloseHandle(self.handle);
    }

    fn run(self: Native, stop: win.HANDLE, timeout_ms: u64, io: std.Io, done: *std.Io.Event, wake: *std.Io.Event) Result {
        defer wake.set(io);
        defer done.set(io);
        defer self.close();
        // Cancellation wins ties. Windows decides whether the object fired
        // before the deadline even when the VM does not run until much later.
        const handles = [_]win.HANDLE{ stop, self.handle };
        // Measure from the actual native wait. Neither a prior synchronous
        // SHIORI call nor scheduling this task may exhaust a short timeout.
        var now = time(io);
        const timeout = Timeout.init(now, timeout_ms);
        while (timeout.remaining(now)) |ms| {
            switch (api.WaitForMultipleObjects(handles.len, &handles, 0, ms)) {
                0 => return .inactive,
                api.wait_timeout => {
                    // Only a timeout exceeding one finite DWORD needs another wait.
                    if (ms < std.math.maxInt(u32) - 1) return .timed_out;
                    now = time(io);
                    continue;
                },
                // A mutex, including an abandoned one, must be released on
                // the thread which acquired it.
                1, api.wait_abandoned + 1 => switch (self.kind) {
                    .event => {},
                    .mutex => if (api.ReleaseMutex(self.handle) == 0) return .failed,
                    .semaphore => if (api.ReleaseSemaphore(self.handle, 1, null) == 0) return .failed,
                },
                else => return .failed,
            }
            return .signaled;
        }
        return .timed_out;
    }
};

const testing = std.testing;

test "syncobject timeout counts only from dispatch and never wraps a finite slice to INFINITE" {
    const budget = Timeout.init(5000, 7);
    try testing.expectEqual(7, budget.remaining(5000));
    try testing.expectEqual(1, budget.remaining(5006));
    try testing.expectEqual(null, budget.remaining(5007));
    try testing.expectEqual(null, budget.remaining(5008));

    const long = Timeout.init(1, 0x100000000);
    try testing.expectEqual(0xfffffffe, long.remaining(1));
    try testing.expectEqual(2, long.remaining(0xffffffff));
    try testing.expectEqual(null, long.remaining(0x100000001));
}

test "syncobject omitted and zero timeouts still wait after a long pause" {
    const args = [_][]const u8{ "gate", "0" };
    for (1..3) |len| {
        const request = Request.parse(args[0..len]) orelse return error.InvalidRequest;
        const timeout = Timeout.init(100, request.timeout_ms);
        try testing.expectEqual(0xffffffff, timeout.remaining(std.math.maxInt(u64)));
    }
}

test "syncobject never creates a missing object or reports an unsupported wait as signaled" {
    var random: [16]u8 = undefined;
    testing.io.random(&random);
    var name_buf: [80]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "Local\\YASSP.桜.{s}", .{std.fmt.bytesToHex(random, .lower)});
    const request = Request.parse(&.{name}) orelse return error.InvalidRequest;
    var wake: std.Io.Event = .unset;
    var wait: Wait = .{};
    defer wait.cancel();
    try wait.start(request, testing.io, &wake);
    try testing.expectEqual(.inactive, wait.poll());
    try testing.expect(!wake.isSet());
}

test "syncobject waits on owned Windows names, leaves manual events set, releases mutex and restores one semaphore unit" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var random: [16]u8 = undefined;
    testing.io.random(&random);
    var name_buf: [80]u8 = undefined;
    const name = try std.fmt.bufPrint(&name_buf, "Local\\YASSP.桜.{s}", .{std.fmt.bytesToHex(random, .lower)});
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(testing.allocator, name);
    defer testing.allocator.free(wide);
    const request = Request.parse(&.{name}) orelse return error.InvalidRequest;
    const limit: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } };
    var wake: std.Io.Event = .unset;
    var wait: Wait = .{};
    defer wait.cancel();
    // Each kernel object must disappear before that name can change type.
    {
        const event = api.CreateEventW(null, 0, 0, wide) orelse return error.EventUnavailable;
        defer win.CloseHandle(event);
        try testing.expect(win.GetLastError() != .ALREADY_EXISTS);
        const brief: std.Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(30) } };
        try wait.start(.{ .name = name, .timeout_ms = 7 }, testing.io, &wake);
        try testing.expect(api.SetEvent(event) != 0);
        try wake.waitTimeout(testing.io, limit);
        wake.reset();
        try testing.expectError(error.Timeout, wake.waitTimeout(testing.io, brief));
        try testing.expectEqual(.signaled, wait.poll());
        try wait.start(request, testing.io, &wake);
        try testing.expectError(error.Timeout, wake.waitTimeout(testing.io, brief));
        try testing.expectEqual(.pending, wait.poll());
        wait.cancel();
        wake.reset();
    }
    {
        const event = api.CreateEventW(null, 1, 0, wide) orelse return error.EventUnavailable;
        defer win.CloseHandle(event);
        try testing.expect(win.GetLastError() != .ALREADY_EXISTS);
        try wait.start(request, testing.io, &wake);
        try testing.expectEqual(.pending, wait.poll());
        try testing.expect(api.SetEvent(event) != 0);
        try wake.waitTimeout(testing.io, limit);
        try testing.expectEqual(.signaled, wait.poll());
        try testing.expectEqual(0, api.WaitForSingleObject(event, 0));
    }
    {
        const mutex = api.CreateMutexW(null, 0, wide) orelse return error.MutexUnavailable;
        defer win.CloseHandle(mutex);
        try testing.expect(win.GetLastError() != .ALREADY_EXISTS);
        wake.reset();
        try wait.start(request, testing.io, &wake);
        try wake.waitTimeout(testing.io, limit);
        try testing.expectEqual(.signaled, wait.poll());
        // A leaked acquisition would leave the worker holding the mutex or
        // yield WAIT_ABANDONED if its thread had already exited.
        try testing.expectEqual(0, api.WaitForSingleObject(mutex, 0));
        try testing.expect(api.ReleaseMutex(mutex) != 0);
    }
    {
        const sem = api.CreateSemaphoreW(null, 1, 2, wide) orelse return error.SemaphoreUnavailable;
        defer win.CloseHandle(sem);
        try testing.expect(win.GetLastError() != .ALREADY_EXISTS);
        wake.reset();
        try wait.start(request, testing.io, &wake);
        try wake.waitTimeout(testing.io, limit);
        try testing.expectEqual(.signaled, wait.poll());
        try testing.expectEqual(0, api.WaitForSingleObject(sem, 0));
        try testing.expectEqual(api.wait_timeout, api.WaitForSingleObject(sem, 0));
        wake.reset();
        try wait.start(.{ .name = name, .timeout_ms = 7 }, testing.io, &wake);
        try wake.waitTimeout(testing.io, limit);
        try testing.expectEqual(.timed_out, wait.poll());
        try testing.expectEqual(api.wait_timeout, api.WaitForSingleObject(sem, 0));
        wake.reset();
        try wait.start(request, testing.io, &wake);
        wait.cancel();
        try testing.expectEqual(.inactive, wait.poll());
        try testing.expectEqual(api.wait_timeout, api.WaitForSingleObject(sem, 0));
    }
    try wait.start(request, testing.io, &wake);
    try testing.expectEqual(.inactive, wait.poll());
}
