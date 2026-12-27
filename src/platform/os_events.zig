//! Native callbacks collect edges only. The UI owns window visibility; the
//! interpreter consumes an owned copy, never a toolkit or D-Bus object.
const std = @import("std");
const t = @import("../live_types.zig");
const Allocator = std.mem.Allocator;

pub const Change = union(enum) {
    system_suspend,
    resume_from_sleep: enum { normal, auto, critical },
    locked: bool,
    disconnected: bool,
    fullscreen: bool,
    workspace: struct { number: u32 = 0, guid: ?std.os.windows.GUID = null, current: bool },
    saver: struct { active: bool, name: t.Bytes = "", path: t.Bytes = "", seconds: ?u32 = null, baseline: bool = false },

    fn lane(self: Change) std.meta.Tag(Change) {
        return if (self == .resume_from_sleep) .system_suspend else std.meta.activeTag(self);
    }
};

/// Reentrant window procedures and sd-bus callbacks run on the native thread.
/// Only static data or values can be queued; saver paths come from polling.
pub const Queue = struct {
    active: bool = false,
    entries: [32]Change = undefined,
    head: usize = 0,
    len: usize = 0,

    pub fn start(self: *Queue) void {
        self.active = true;
    }

    pub fn stop(self: *Queue) void {
        self.active = false;
        self.len = 0;
    }

    pub fn push(self: *Queue, change: Change) void {
        if (!self.active) return;
        if (self.len == self.entries.len) discardSuperseded(self);
        self.entries[(self.head + self.len) % self.entries.len] = change;
        self.len += 1;
    }

    fn at(self: *Queue, index: usize) *Change {
        return &self.entries[(self.head + index) % self.entries.len];
    }

    fn edge(self: *Queue, index: usize) Transition {
        return .{ .change = self.at(index).* };
    }

    fn pop(self: *Queue) ?Change {
        if (self.len == 0) return null;
        const next = self.entries[self.head];
        self.head = (self.head + 1) % self.entries.len;
        self.len -= 1;
        return next;
    }

    pub fn drain(self: *Queue, driver: t.Driver) !void {
        while (self.pop()) |change| try driver.os_change(driver.context, change);
    }
};

// A burst larger than the reserved lane can collapse intermediate edges.
// Always preserve the latest edge of every independent state, including
// the aggregate forced visibility carried by disconnect or fullscreen.
fn discardSuperseded(self: anytype) void {
    var seen: std.EnumSet(std.meta.Tag(Change)) = .empty;
    var window = false;
    var discard: ?usize = null;
    var i = self.len;
    while (i > 0) {
        i -= 1;
        const event = self.edge(i);
        const lane = event.change.lane();
        if (seen.contains(lane) and (event.window == null or window)) discard = i;
        seen.insert(lane);
        window = window or event.window != null;
    }
    // Both rings hold 32 entries for six states plus window visibility.
    i = discard.?;
    if (@TypeOf(self) == *Pending) self.at(i).memory.deinit();
    while (i > 0) : (i -= 1) self.at(i).* = self.at(i - 1).*;
    self.head = (self.head + 1) % self.entries.len;
    self.len -= 1;
}

/// The native window changes form a lossless alternating counter in Bridge.
/// Bookmark that counter when posting each OS edge so the two sources keep
/// their relative order even if ordinary pointer input fills the entire FIFO.
pub const Pending = struct {
    const Entry = struct {
        memory: std.heap.ArenaAllocator,
        value: *const Transition,
        after_native: u64,
    };
    entries: [32]Entry = undefined,
    head: usize = 0,
    len: usize = 0,

    fn at(self: *Pending, index: usize) *Entry {
        return &self.entries[(self.head + index) % self.entries.len];
    }

    fn edge(self: *Pending, index: usize) Transition {
        return self.at(index).value.*;
    }

    pub fn push(self: *Pending, gpa: Allocator, event: *const Transition, after_native: u64) !void {
        var memory = std.heap.ArenaAllocator.init(gpa);
        errdefer memory.deinit();
        const value = try event.copy(memory.allocator());
        if (self.len == self.entries.len) discardSuperseded(self);
        self.at(self.len).* = .{ .memory = memory, .value = value, .after_native = after_native };
        self.len += 1;
    }

    pub fn pop(self: *Pending, delivered: u64) ?Entry {
        if (self.len == 0 or self.at(0).after_native != delivered) return null;
        const item = self.at(0).*;
        self.head = (self.head + 1) % self.entries.len;
        self.len -= 1;
        return item;
    }

    pub fn deinit(self: *Pending) void {
        for (0..self.len) |i| self.at(i).memory.deinit();
        self.len = 0;
    }
};

const Window = enum { fullscreen_minimize, fullscreen_restore, system_minimize, system_restore };

pub const History = struct {
    sleeping: ?bool = null,
    locked: ?bool = null,
    disconnected: ?bool = null,
    saver: ?bool = null,
    desktop: ?@FieldType(Change, "workspace") = null,
    manual: bool = false,
    fullscreen: bool = false,
    switched: bool = false,
    fullscreen_owner: bool = false,

    pub fn hidden(self: *const History) bool {
        return self.fullscreen or self.switched;
    }

    fn changed(previous: *?bool, value: bool) bool {
        if (previous.* == value) return false;
        previous.* = value;
        return true;
    }

    pub fn observe(self: *History, change: Change, windows: bool) ?Transition {
        const before = self.hidden();
        switch (change) {
            .system_suspend, .resume_from_sleep => if (!changed(&self.sleeping, change == .system_suspend)) return null,
            .locked => |value| if (!changed(&self.locked, value)) return null,
            .disconnected => |value| {
                if (!changed(&self.disconnected, value)) return null;
                if (windows) self.switched = value and (before or !self.manual);
            },
            .workspace => |value| {
                const old = self.desktop;
                self.desktop = value;
                if (old == null or (std.meta.eql(old.?.guid, value.guid) and old.?.number == value.number)) return null;
            },
            .saver => |s| if (!changed(&self.saver, s.active) or s.baseline) return null,
            .fullscreen => |value| {
                self.fullscreen = value and (before or !self.manual);
                if (before == self.hidden()) return null;
            },
        }
        var result = Transition{ .change = change };
        if (before != self.hidden()) {
            if (self.hidden()) {
                self.fullscreen_owner = self.fullscreen;
                result.window = if (self.fullscreen) .fullscreen_minimize else .system_minimize;
            } else result.window = if (self.fullscreen_owner) .fullscreen_restore else .system_restore;
        }
        return result;
    }
};

/// Releasing an OS suppression must not restore a native/script minimize,
/// nor should a native restore interrupt an active fullscreen suppression.
pub const WindowState = struct {
    native: bool = false,
    forced: bool = false,

    pub fn manualChanged(self: *WindowState, down: bool, minimized: *bool) bool {
        self.native = down;
        return self.sync(minimized);
    }

    fn sync(self: *const WindowState, minimized: *bool) bool {
        const down = self.native or self.forced;
        if (minimized.* == down) return false;
        minimized.* = down;
        return true;
    }
};

fn optional(text: t.Bytes, encoding: t.Bytes) t.Bytes {
    @import("../charset.zig").check(text, encoding) catch return "";
    return text;
}

pub const Transition = struct {
    change: Change,
    window: ?Window = null,

    pub fn copy(self: *const Transition, a: Allocator) !*const Transition {
        const out = try a.create(Transition);
        out.* = self.*;
        if (out.change == .saver) {
            const saver = &out.change.saver;
            saver.name = try a.dupe(u8, saver.name);
            saver.path = try a.dupe(u8, saver.path);
        }
        return out;
    }

    pub fn dispatch(self: *const Transition, a: Allocator, d: t.Dispatcher, minimized: *bool, window: *WindowState, encoding: t.Bytes) !void {
        switch (self.change) {
            .system_suspend => _ = try d.send(a, .{ .id = "OnSysSuspend", .notify = true }),
            .resume_from_sleep => |reason| _ = try d.send(a, .{ .id = "OnSysResume", .refs = &.{@tagName(reason)} }),
            .locked => |locked| _ = try d.send(a, .{ .id = if (locked) "OnSessionLock" else "OnSessionUnlock" }),
            .disconnected => |away| _ = try d.send(a, .{ .id = if (away) "OnSessionDisconnect" else "OnSessionReconnect" }),
            .fullscreen => {},
            .workspace => |ws| {
                const id = if (ws.guid) |guid| try std.fmt.allocPrint(a, "{f}", .{guid}) else try std.fmt.allocPrint(a, "{d}", .{ws.number});
                _ = try d.send(a, .{
                    .id = "OnVirtualDesktopChanged",
                    .refs = &.{ if (minimized.*) "minimize" else if (ws.current) "current" else "hidden", id },
                    .confidential = true,
                });
            },
            .saver => |s| _ = try d.send(a, .{
                .id = if (s.active) "OnScreenSaverStart" else "OnScreenSaverEnd",
                .notify = s.active,
                .refs = &.{ optional(s.name, encoding), optional(s.path, encoding), if (s.seconds) |n| try std.fmt.allocPrint(a, "{d}", .{n}) else "" },
                .confidential = true,
            }),
        }
        const state = self.window orelse return;
        const down = state == .fullscreen_minimize or state == .system_minimize;
        window.forced = down;
        if (!window.sync(minimized)) return;
        const base = if (down) "OnWindowStateMinimize" else "OnWindowStateRestore";
        const fullscreen = state == .fullscreen_minimize or state == .fullscreen_restore;
        if (fullscreen) {
            const response = try d.send(a, .{
                .id = if (down) "OnFullScreenAppMinimize" else "OnFullScreenAppRestore",
                .base = base,
                .refs = &.{"fullscreen"},
            });
            if (response.status != 204) return;
        }
        _ = try d.send(a, .{ .id = base, .notify = down, .refs = &.{if (fullscreen) "fullscreen" else "system"} });
    }
};

test {
    _ = @import("os_linux.zig");
    _ = @import("os_windows.zig");
    _ = @import("connectivity.zig");
}

test "desktop subscription cancels pending edges and ignores notifications outside its lifetime" {
    var queue: Queue = .{};
    queue.push(.system_suspend);
    queue.start();
    try std.testing.expect(queue.pop() == null);
    queue.push(.system_suspend);
    queue.push(.{ .resume_from_sleep = .normal });
    try std.testing.expect(queue.pop().? == .system_suspend);
    queue.stop();
    queue.push(.{ .locked = true });
    try std.testing.expect(queue.pop() == null);
    queue.start();
    try std.testing.expect(queue.pop() == null);
}

test "desktop event edges distinguish user switching from locking and preserve suspended order" {
    var history: History = .{};
    var muted = false;
    var trace: Trace = .{};
    for ([_]Change{
        .{ .locked = true },             .{ .locked = true },               .{ .disconnected = true },  .system_suspend,      .system_suspend,
        .{ .resume_from_sleep = .auto }, .{ .resume_from_sleep = .normal }, .{ .disconnected = false }, .{ .locked = false },
    }) |change| if (history.observe(change, true)) |event| try trace.record(event, &muted);
    try std.testing.expectEqualStrings("GET OnSessionLock\nGET OnSessionDisconnect\nNOTIFY OnWindowStateMinimize:system\n" ++
        "NOTIFY OnSysSuspend\nGET OnSysResume:auto\nGET OnSessionReconnect\nGET OnWindowStateRestore:system\nGET OnSessionUnlock\n", trace.text());
    try std.testing.expect(!muted and !history.hidden());
}

test "desktop switches require valid samples; a fullscreen app never restores the user's minimized shell" {
    var history: History = .{};
    var trace: Trace = .{};
    var minimized = false;
    for ([_]?Change{
        null,                                                 .{ .workspace = .{ .number = 1, .current = true } },  null,
        .{ .workspace = .{ .number = 1, .current = false } }, .{ .workspace = .{ .number = 2, .current = false } }, .{ .fullscreen = true },
        .{ .fullscreen = true },                              .{ .workspace = .{ .number = 3, .current = false } }, .{ .fullscreen = false },
    }) |sample| if (sample) |change| if (history.observe(change, false)) |event| try trace.record(event, &minimized);
    try std.testing.expectEqualStrings("GET OnVirtualDesktopChanged:hidden:2\nGET OnFullScreenAppMinimize:fullscreen\nGET OnVirtualDesktopChanged:minimize:3\nGET OnFullScreenAppRestore:fullscreen\n", trace.text());
    history.manual = true;
    try std.testing.expect(history.observe(.{ .fullscreen = true }, false) == null);
    try std.testing.expect(history.observe(.{ .fullscreen = false }, false) == null);
    try std.testing.expect(!history.hidden());
}

test "desktop queue detaches variable length screen saver metadata before the next native sample" {
    const relay = @import("../relay.zig");
    var jobs: [4]relay.Job = undefined;
    var bridge: relay.Bridge = .{ .gpa = std.testing.allocator, .io = std.testing.io, .jobs = .initBuffer(&jobs), .config = undefined };
    defer bridge.deinit();
    defer bridge.finish();
    var history: History = .{};
    var path = "C:\\stars.scr".*;
    for ([_]bool{ true, true, false }) |active| {
        const event = history.observe(.{ .saver = .{ .active = active, .name = path[3..8], .path = &path, .seconds = 300 } }, false) orelse continue;
        try bridge.post(.{ .input = .{ .kind = .tick }, .os_event = &event });
    }
    @memset(&path, 0);
    var trace: Trace = .{};
    var minimized = false;
    while (bridge.next()) |job| {
        var memory = job.input.memory;
        defer memory.deinit();
        try trace.record(job.input.value.os_event.?.*, &minimized);
    }
    try std.testing.expectEqualStrings("NOTIFY OnScreenSaverStart:stars:C:\\stars.scr:300\nGET OnScreenSaverEnd:stars:C:\\stars.scr:300\n", trace.text());
}

test "desktop screensaver retains timeout and representable fields for legacy Ghosts" {
    var trace: Trace = .{ .encoding = "CP932" };
    var minimized = false;
    try trace.record(.{ .change = .{ .saver = .{ .active = true, .name = "stars", .path = "C:\\\u{10000}\\stars.scr", .seconds = 180 } } }, &minimized);
    try trace.record(.{ .change = .{ .saver = .{ .active = false, .name = "\u{10000}", .path = "C:\\\u{10000}.scr", .seconds = 180 } } }, &minimized);
    try std.testing.expectEqualStrings("NOTIFY OnScreenSaverStart:stars::180\nGET OnScreenSaverEnd:::180\n", trace.text());
}

test "desktop lifecycle interleaves native and forced window changes even under full gesture pressure" {
    const relay = @import("../relay.zig");
    var jobs: [2]relay.Job = undefined;
    var bridge: relay.Bridge = .{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&jobs) };
    defer bridge.deinit();
    defer bridge.finish();
    try bridge.post(.{ .input = .{ .kind = .down } });
    var history: History = .{};
    const hide = history.observe(.{ .fullscreen = true }, true).?;
    try bridge.post(.{ .input = .{ .kind = .tick }, .os_event = &hide });
    try bridge.post(.{ .input = .{ .kind = .up } });
    const show = history.observe(.{ .fullscreen = false }, true).?;
    try bridge.post(.{ .input = .{ .kind = .tick }, .os_event = &show });
    try bridge.post(.{ .input = .{ .kind = .minimize } });
    const lock = history.observe(.{ .locked = true }, true).?;
    try bridge.post(.{ .input = .{ .kind = .tick }, .os_event = &lock });
    try bridge.post(.{ .input = .{ .kind = .restore } });
    var trace: Trace = .{};
    var minimized = false;
    var clicks: usize = 0;
    while (bridge.next()) |job| {
        var memory = job.input.memory;
        defer memory.deinit();
        const g = job.input.value;
        if (g.os_event) |event| {
            if (event.change == .locked) try std.testing.expect(minimized);
            try trace.record(event.*, &minimized);
        } else switch (g.input.kind) {
            .minimize, .restore => try std.testing.expect(trace.window.manualChanged(g.input.kind == .minimize, &minimized)),
            .down, .up => clicks += 1,
            else => return error.UnexpectedInput,
        }
    }
    try std.testing.expectEqualStrings("GET OnFullScreenAppMinimize:fullscreen\nGET OnFullScreenAppRestore:fullscreen\nGET OnSessionLock\n", trace.text());
    try std.testing.expect(!minimized);
    try std.testing.expectEqual(2, clicks);
}

test "desktop lifecycle preserves final states on a long burst and does not release native minimizes" {
    const relay = @import("../relay.zig");
    var jobs: [1]relay.Job = undefined;
    var bridge: relay.Bridge = .{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&jobs) };
    defer bridge.deinit();
    defer bridge.finish();
    var history: History = .{};
    const hide = history.observe(.{ .fullscreen = true }, true).?;
    try bridge.post(.{ .input = .{ .kind = .tick }, .os_event = &hide });
    var trace: Trace = .{};
    var minimized = false;
    var first = bridge.next().?.input;
    defer first.memory.deinit();
    try trace.record(first.value.os_event.?.*, &minimized);
    try std.testing.expect(minimized);
    history.manual = true;
    try std.testing.expect(!trace.window.manualChanged(true, &minimized));
    const show = history.observe(.{ .fullscreen = false }, true).?;
    try bridge.post(.{ .input = .{ .kind = .tick }, .os_event = &show });
    for (0..256) |i| {
        const event = history.observe(.{ .locked = i % 2 == 0 }, true).?;
        try bridge.post(.{ .input = .{ .kind = .tick }, .os_event = &event });
    }
    var last: ?bool = null;
    while (bridge.next()) |job| {
        var memory = job.input.memory;
        defer memory.deinit();
        const event = job.input.value.os_event.?;
        if (event.change == .locked) last = event.change.locked;
        try trace.record(event.*, &minimized);
    }
    try std.testing.expect(last == false and minimized and !trace.window.forced);
    try std.testing.expect(trace.window.manualChanged(false, &minimized));
    try std.testing.expect(!minimized);
}

const Trace = struct {
    encoding: t.Bytes = "UTF-8",
    window: WindowState = .{},
    bytes: [1024]u8 = undefined,
    len: usize = 0,
    fn record(self: *Trace, event: Transition, minimized: *bool) !void {
        var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        try event.dispatch(arena.allocator(), .{ .context = self, .call = send }, minimized, &self.window, self.encoding);
    }
    fn text(self: *Trace) []const u8 {
        return self.bytes[0..self.len];
    }
    fn send(ctx: *anyopaque, _: Allocator, event: t.Event) !t.Answer {
        const self: *Trace = @ptrCast(@alignCast(ctx));
        var w = std.Io.Writer.fixed(self.bytes[self.len..]);
        try w.print("{s} {s}", .{ if (event.notify) "NOTIFY" else "GET", event.id });
        for (event.refs) |ref| try w.print(":{s}", .{ref orelse ""});
        try w.writeByte('\n');
        self.len += w.end;
        return .{ .status = 200 };
    }
};
