//! Tray commands contain data only. Native widgets and their pending results
//! belong to a single supervisor Instance, never to a resident array index.
const std = @import("std");
const t = @import("../live_types.zig");
const Assets = @import("../balloon/inline/assets.zig");
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Bytes = t.Bytes;

pub const Icon = struct {
    path: Bytes,
    tip: Bytes = "",
    duration: u32 = 0,
    runs: ?u32 = null,
};

pub const Balloon = struct {
    title: Bytes = "",
    text: Bytes,
    icon: enum { info, warning, @"error", none } = .info,
    timeout: u8 = 10,
};

pub const Command = union(enum) { icon: Icon, balloon: Balloon, minimized: bool };

fn is(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn positive(text: Bytes) ?u32 {
    if (text.len == 0 or std.mem.findNone(u8, text, "0123456789") != null) return null;
    const n = std.fmt.parseUnsigned(u32, text, 10) catch return null;
    return if (n > 0) n else null;
}

pub fn parse(a: Allocator, args: []const Bytes) !?Command {
    if (args.len < 3 or args.len > 24 or !is(args[0], "set")) return null;
    for (args[2..]) |field| {
        if (field.len > 4096 or std.mem.findAny(u8, field, "\r\n\x00") != null or !std.unicode.utf8ValidateSlice(field)) return null;
    }
    if (is(args[1], "tasktrayicon") or is(args[1], "trayicon")) {
        var icon: Icon = .{ .path = args[2] };
        if (icon.path.len <= 4 or !std.ascii.endsWithIgnoreCase(icon.path, ".ico")) return null;
        var options = args[3..];
        if (options.len != 0 and !std.mem.startsWith(u8, options[0], "--")) {
            if (options[0].len > 512) return null;
            icon.tip = options[0];
            options = options[1..];
        }
        for (options) |opt| {
            if (std.mem.startsWith(u8, opt, "--duration=") and icon.duration == 0) {
                icon.duration = positive(opt["--duration=".len..]) orelse return null;
            } else if (std.mem.startsWith(u8, opt, "--runcount=") and icon.runs == null) {
                icon.runs = positive(opt["--runcount=".len..]) orelse return null;
            } else return null;
        }
        if (icon.runs != null and icon.duration == 0) return null;
        return .{ .icon = icon };
    }
    if (!is(args[1], "trayballoon")) return null;
    var b: Balloon = .{ .text = "" };
    var lines: [16]Bytes = undefined;
    var count: usize = 0;
    var size: usize = 0;
    for (args[2..]) |arg| {
        const eq = std.mem.findScalar(u8, arg, '=') orelse return null;
        const name = arg[0..eq];
        const value = arg[eq + 1 ..];
        if (is(name, "--text")) {
            size += value.len;
            if (count == lines.len or size > 2048) return null;
            lines[count] = value;
            count += 1;
        } else if (is(name, "--title")) {
            if (value.len > 512) return null;
            b.title = value;
        } else if (is(name, "--icon")) {
            b.icon = std.meta.stringToEnum(@TypeOf(b.icon), value) orelse return null;
        } else if (is(name, "--timeout")) {
            const seconds = positive(value) orelse return null;
            if (seconds < 10 or seconds > 30) return null;
            b.timeout = @intCast(seconds);
        } else return null;
    }
    if (size == 0) return null;
    b.text = if (count == 1) lines[0] else try std.mem.join(a, "\n", lines[0..count]);
    return .{ .balloon = b };
}

pub const max_frames = 100;

fn load(io: std.Io, a: Allocator, base: Bytes, icon: Icon) ![]const Bytes {
    var assets = try Assets.open(io, base);
    defer assets.close();
    assets.bytes_left = 4 << 20;
    if (icon.duration == 0) return a.dupe(Bytes, &.{try assets.readIcon(a, icon.path)});
    const cut = icon.path.len - 4;
    var list: [max_frames]Bytes = undefined;
    var buf: [4096]u8 = undefined;
    for (&list, 0..) |*item, i| {
        const name = try std.fmt.bufPrint(&buf, "{s}{d:0>2}{s}", .{ icon.path[0..cut], i, icon.path[cut..] });
        item.* = assets.readIcon(a, name) catch |err| {
            if (err == error.FileNotFound and i != 0) return a.dupe(Bytes, list[0..i]);
            return err;
        };
    }
    return a.dupe(Bytes, &list);
}

/// Only SakuraScript can name an icon relative to the package itself.
pub fn frames(io: std.Io, a: Allocator, script_root: ?Bytes, master: Bytes, icon: Icon) ![]const Bytes {
    if (icon.path.len <= 4 or !std.ascii.endsWithIgnoreCase(icon.path, ".ico")) return error.UnsafePath;
    if (script_root) |root| {
        return load(io, a, root, icon) catch |err| switch (err) {
            error.FileNotFound => load(io, a, master, icon),
            else => err,
        };
    }
    return load(io, a, master, icon);
}

pub const Animation = struct {
    start_ms: u64 = 0,
    next: ?u64 = null,
    delay: u32 = 0,
    count: usize = 0,
    runs: ?u32 = null,
    current: usize = 0,

    pub fn start(now: u64, count: usize, duration: u32, runs: ?u32) Animation {
        if (count <= 1) return .{};
        const delay = @max(16, duration);
        return .{ .start_ms = now, .next = now +| delay, .delay = delay, .count = count, .runs = runs };
    }

    pub fn advance(self: *Animation, now: u64) ?usize {
        if (now < (self.next orelse return null)) return null;
        const elapsed = now - self.start_ms;
        const tick = elapsed / self.delay;
        const done = if (self.runs) |runs| tick +| 1 >= @as(u64, runs) * self.count else false;
        self.next = if (done) null else now +| (self.delay - elapsed % self.delay);
        const index: usize = if (done) self.count - 1 else @intCast(tick % self.count);
        if (index == self.current) return null;
        self.current = index;
        return index;
    }
};

pub const Pending = struct {
    memory: Arena,
    title: [:0]const u8,
    text: [:0]const u8,
    depth: u8,
    expires: u64,
    token: u64,

    pub fn init(gpa: Allocator, balloon: Balloon, depth: u8, now: u64, token: u64) !Pending {
        var memory = Arena.init(gpa);
        errdefer memory.deinit();
        const title = try memory.allocator().dupeSentinel(u8, balloon.title, 0);
        const text = try memory.allocator().dupeSentinel(u8, balloon.text, 0);
        return .{
            .memory = memory,
            .title = title,
            .text = text,
            .depth = depth,
            .expires = now +| @as(u64, balloon.timeout) * 1000,
            .token = token,
        };
    }
};

pub const Callback = struct { event: t.Event, depth: u8 };
pub const Result = enum { idle, click, dismiss };

pub const Notifications = struct {
    const Completion = struct { item: Pending, clicked: bool };

    pending: ?Pending = null,
    ready: [8]Completion = undefined,
    len: usize = 0,

    pub fn clear(self: *Notifications) void {
        if (self.pending) |*item| item.memory.deinit();
        for (self.ready[0..self.len]) |*result| result.item.memory.deinit();
        self.pending = null;
        self.len = 0;
    }

    pub fn replace(self: *Notifications, item: Pending) void {
        if (self.pending) |*previous| previous.memory.deinit();
        self.pending = item;
    }

    // A native modal loop can complete a notification and service one or
    // more new commands before the supervisor gets to send the callback.
    pub fn capture(self: *Notifications, now: u64, result: Result, token: u64) bool {
        const item = self.pending orelse return false;
        if (now < item.expires and (result == .idle or token != item.token)) return false;
        self.ready[self.len] = .{ .item = item, .clicked = result == .click and token == item.token };
        self.len += 1;
        self.pending = null;
        return true;
    }

    pub fn finish(self: *Notifications, a: Allocator) !?Callback {
        if (self.len == 0) return null;
        var item = self.ready[0].item;
        defer item.memory.deinit();
        const clicked = self.ready[0].clicked;
        self.len -= 1;
        std.mem.copyForwards(Completion, self.ready[0..self.len], self.ready[1 .. self.len + 1]);
        // Physical line breaks are forbidden in both generations of SHIORI.
        const body = try std.mem.replaceOwned(u8, a, item.text, "\n", "\\n");
        return .{
            .event = .{
                .id = if (clicked) "OnTrayBalloonClick" else "OnTrayBalloonTimeout",
                .refs = try a.dupe(?Bytes, &.{ try a.dupe(u8, item.title), body }),
                .confidential = true,
            },
            .depth = item.depth,
        };
    }
};

test "tray descriptor icons never borrow a script icon from the package root or another Ghost folder" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Bytes{ "img/ico", "ghost/master/img/ico", "ghost/Other/img/ico" }) |dir| {
        try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fs.path.join(a, &.{ dir, "face.ICO" }), .data = dir });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const master = try tmp.dir.realPathFileAlloc(io, "ghost/master", a);
    const other = try tmp.dir.realPathFileAlloc(io, "ghost/Other", a);
    const icon = Icon{ .path = "./img\\ico/face.ico" };
    try std.testing.expectEqualStrings("ghost/master/img/ico", (try frames(io, a, null, master, icon))[0]);
    try std.testing.expectEqualStrings("ghost/Other/img/ico", (try frames(io, a, null, other, icon))[0]);
    try std.testing.expectEqualStrings("img/ico", (try frames(io, a, root, other, icon))[0]);
    try tmp.dir.deleteFile(io, "ghost/Other/img/ico/face.ICO");
    try std.testing.expectError(error.FileNotFound, frames(io, a, null, other, icon));
}

test "tray numbered icons start at 00, stop at gaps and never cross package directories" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "ghost/master/icons");
    try tmp.dir.createDirPath(io, "icons");
    for ([_]Bytes{ "ghost/master/icons/pulse00.ico", "ghost/master/icons/pulse01.ICO", "icons/pulse02.ico", "icons/steady.ico" }) |name|
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = name });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const master = try tmp.dir.realPathFileAlloc(io, "ghost/master", a);
    const cmd = (try parse(a, &.{ "set", "tasktrayicon", "icons\\pulse.ico", "Hover", "--duration=75", "--runcount=2" })).?.icon;
    const sequence = try frames(io, a, root, master, cmd);
    try std.testing.expectEqualStrings("Hover", cmd.tip);
    try std.testing.expectEqual(2, sequence.len);
    try std.testing.expectEqualStrings("ghost/master/icons/pulse01.ICO", sequence[1]);
    const single = try frames(io, a, root, master, .{ .path = "icons/steady.ico" });
    try std.testing.expectEqualStrings("icons/steady.ico", single[0]);
    for ([_]Bytes{ "../secret.ico", "NUL.ico", "C:\\x.ico", "icons/wrong.png" }) |bad|
        try std.testing.expectError(error.UnsafePath, frames(io, a, root, master, .{ .path = bad }));
    if (@import("builtin").os.tag == .linux) {
        try tmp.dir.symLink(io, "icons/steady.ico", "bad.ico", .{});
        try std.testing.expectError(error.UnsafePath, frames(io, a, root, master, .{ .path = "bad.ico" }));
    }
}

test "tray animation skips missed frames without drifting and holds the final image after runcount" {
    var anim = Animation.start(100, 3, 75, 2);
    try std.testing.expectEqual(null, anim.advance(174));
    try std.testing.expectEqual(1, anim.advance(175).?);
    try std.testing.expectEqual(0, anim.advance(343).?);
    try std.testing.expectEqual(2, anim.advance(475).?);
    try std.testing.expectEqual(null, anim.advance(550));
    try std.testing.expectEqual(null, anim.next);
    anim = Animation.start(500, 2, 100, null);
    try std.testing.expectEqual(1, anim.advance(1_000_605).?);
    try std.testing.expectEqual(1_000_700, anim.next.?);
    anim = Animation.start(800, 1, 0, null);
    try std.testing.expectEqual(null, anim.advance(900));
}

test "tray balloon replacement keeps borrowed data and click or timeout on the original resident only" {
    const gpa = std.testing.allocator;
    var a = Arena.init(gpa);
    defer a.deinit();
    var first: Notifications = .{};
    defer first.clear();
    var second: Notifications = .{};
    defer second.clear();
    var title = "Title".*;
    const msg = Balloon{ .title = &title, .text = "one\ntwo", .timeout = 12 };
    first.replace(try Pending.init(gpa, msg, 7, 100, 1));
    second.replace(try Pending.init(gpa, msg, 2, 200, 1));
    first.replace(try Pending.init(gpa, .{ .text = "new" }, 8, 300, 2));
    title[0] = 'X';
    try std.testing.expect(!first.capture(500, .click, 1));
    try std.testing.expect(!second.capture(12_199, .idle, 0));
    try std.testing.expect(first.capture(501, .click, 2));
    first.replace(try Pending.init(gpa, .{ .text = "third" }, 9, 502, 3));
    try std.testing.expect(!first.capture(503, .dismiss, 2));
    try std.testing.expect(first.capture(504, .dismiss, 3));
    const click = (try first.finish(a.allocator())).?;
    try std.testing.expectEqualStrings("OnTrayBalloonClick", click.event.id);
    try std.testing.expectEqualStrings("", click.event.refs[0].?);
    try std.testing.expectEqualStrings("new", click.event.refs[1].?);
    try std.testing.expectEqual(8, click.depth);
    const closed = (try first.finish(a.allocator())).?;
    try std.testing.expectEqualStrings("OnTrayBalloonTimeout", closed.event.id);
    try std.testing.expectEqualStrings("third", closed.event.refs[1].?);
    try std.testing.expect(try first.finish(a.allocator()) == null);
    try std.testing.expect(second.capture(12_200, .idle, 0));
    const timeout = (try second.finish(a.allocator())).?;
    try std.testing.expectEqualStrings("OnTrayBalloonTimeout", timeout.event.id);
    try std.testing.expectEqualStrings("Title", timeout.event.refs[0].?);
    try std.testing.expectEqualStrings("one\\ntwo", timeout.event.refs[1].?);
    try std.testing.expectEqual(2, timeout.depth);
    try std.testing.expect(!second.capture(12_201, .click, 1));
}

test "tray refuses forged headers and malformed limits without sending callbacks" {
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    for ([_][]const Bytes{
        &.{ "set", "trayballoon", "--title=missing text" },
        &.{ "set", "trayballoon", "--text=x", "--title=x\r\nID: forged" },
        &.{ "set", "trayballoon", "--text=x", "--timeout=31" },
        &.{ "set", "trayballoon", "--text=x", "--timeout=9" },
        &.{ "set", "trayballoon", "--text=x", "--icon=bad" },
        &.{ "set", "tasktrayicon", "x.ico", "--duration=0" },
        &.{ "set", "tasktrayicon", "x.ico", "--runcount=2" },
    }) |args| try std.testing.expect(try parse(arena.allocator(), args) == null);
}
