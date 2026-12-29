//! The package manager or user supplies and installs the release. The desktop
//! only offers the official page and a confirmed all-Ghost shutdown. A target
//! typed into that dialog is never evidence that the running version changed.
const std = @import("std");
const t = @import("../live_types.zig");
const lang = @import("../i18n.zig");
const lifecycle = @import("../shiori/lifecycle.zig");
const personal = @import("../settings/personal.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const testing = std.testing;

pub const current = @import("release").version;
pub const project = "https://github.com/cronfox/YASSP";
const releases = project ++ "/releases/latest";
const file_version = blk: {
    // Match the host's VERSIONINFO resource, also on non-Windows hosts.
    const v = std.SemanticVersion.parse(current) catch unreachable;
    break :blk std.fmt.comptimePrint("{d}.{d}.{d}.0", .{ v.major, v.minor, v.patch });
};

pub const Pending = struct {
    owner: @import("../explorer/model.zig").Id,
    scope: u32,
    menu_scope: ?u32,
    expires: u64,
};

fn stable(text: Bytes) ?std.SemanticVersion {
    // SemVer's numeric parser also permits Zig integer separators. A release
    // tag must instead have three decimal components that fit VERSIONINFO.
    if (text.len > "65535.65535.65535".len or std.mem.findNone(u8, text, "0123456789.") != null) return null;
    const version = std.SemanticVersion.parse(text) catch return null;
    if (@max(version.major, version.minor, version.patch) > std.math.maxInt(u16)) return null;
    return version;
}

fn upgraded(previous: Bytes, running: Bytes) bool {
    const old = stable(previous) orelse return false;
    const new = stable(running) orelse return false;
    return new.order(old) == .gt;
}

/// Every browser launch and every shutdown needs its own affirmative choice.
/// No path, argument, URL or pre-filled version comes from the requesting Ghost.
pub fn offer(a: Allocator, running: Bytes, view: anytype) !bool {
    const heading = try std.fmt.allocPrint(a, "YASSP {s}\n\n{s}", .{ running, lang.text(.baseware_ready) });
    const question = try std.fmt.allocPrint(a, "{s}\n{s}", .{ heading, lang.text(.baseware_browse) });
    var input = try view.prompt(a, .baseware_title, question, "", "") orelse return false;
    if (input.len == 0) {
        if (!try view.confirm(a, .baseware_open, releases)) return false;
        try view.open(a, releases, .web);
        input = try view.prompt(a, .baseware_title, heading, "", "") orelse return false;
    }
    const next = if (std.mem.startsWith(u8, input, "v")) input[1..] else input;
    if (!upgraded(running, next)) {
        try view.text(a, lang.text(.baseware_title), lang.text(.baseware_not_newer));
        return false;
    }
    return view.confirm(a, .baseware_quit, try std.fmt.allocPrint(a, "YASSP {s} → {s}", .{ running, next }));
}

fn spoke(a: Allocator, d: t.Dispatcher, id: Bytes, base: Bytes) !bool {
    const answer = try d.send(a, .{ .id = id, .base = base, .refs = &.{ current, file_version } });
    return if (answer.script) |script| script.len != 0 else false;
}

pub fn boot(a: Allocator, d: t.Dispatcher, info: t.Identity, previous: Bytes) !void {
    if (!info.first and !info.reload and info.origin == null and info.vanished == null and
        upgraded(previous, current) and try spoke(a, d, "OnBasewareUpdated", "OnBoot")) return;
    try lifecycle.boot(a, d, info);
}

pub fn closing(a: Allocator, d: t.Dispatcher, scope: u32, menu_scope: ?u32) !void {
    if (!try spoke(a, d, "OnBasewareUpdating", "OnClose"))
        try lifecycle.close(a, d, true, scope, menu_scope, "user");
}

test "baseware upgrade accepts only a newer stable release prepared and confirmed by the user" {
    const Dialog = struct {
        inputs: []const ?Bytes,
        open_site: bool = false,
        quit: bool = false,
        opened: bool = false,
        warned: bool = false,

        fn prompt(self: *@This(), _: Allocator, _: lang.Key, _: Bytes, initial: Bytes, _: [:0]const u8) !?Bytes {
            try testing.expectEqualStrings("", initial);
            if (self.inputs.len == 0) return error.UnexpectedPrompt;
            defer self.inputs = self.inputs[1..];
            return self.inputs[0];
        }

        fn confirm(self: *@This(), _: Allocator, key: lang.Key, details: Bytes) !bool {
            if (key == .baseware_open) {
                try testing.expectEqualStrings("https://github.com/cronfox/YASSP/releases/latest", details);
                return self.open_site;
            }
            try testing.expectEqual(.baseware_quit, key);
            try testing.expectEqualStrings("YASSP 0.9.9 → 0.10.0", details);
            return self.quit;
        }

        fn open(self: *@This(), _: Allocator, url: Bytes, mode: enum { web }) !void {
            try testing.expect(self.open_site and !self.opened and mode == .web);
            try testing.expectEqualStrings("https://github.com/cronfox/YASSP/releases/latest", url);
            self.opened = true;
        }

        fn text(self: *@This(), _: Allocator, _: Bytes, _: Bytes) !void {
            self.warned = true;
        }
    };
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for ([_]Bytes{ "0.9.9", "0.9.8", "0.10.0-dev", "1.0.0+local", "0.10", "1_0.0.0", "https://example.org", "1.0.0\nextra" }) |input| {
        var dialog = Dialog{ .inputs = &.{input}, .quit = true };
        try testing.expect(!try offer(a, "0.9.9", &dialog));
        try testing.expect(dialog.warned and !dialog.opened);
    }
    var cancel = Dialog{ .inputs = &.{null}, .open_site = true, .quit = true };
    try testing.expect(!try offer(a, "0.9.9", &cancel));
    try testing.expect(!cancel.opened);
    var declined = Dialog{ .inputs = &.{""} };
    try testing.expect(!try offer(a, "0.9.9", &declined));
    try testing.expect(!declined.opened);
    var browse = Dialog{ .inputs = &.{ "", null }, .open_site = true, .quit = true };
    try testing.expect(!try offer(a, "0.9.9", &browse));
    try testing.expect(browse.opened);
    var stay = Dialog{ .inputs = &.{"v0.10.0"} };
    try testing.expect(!try offer(a, "0.9.9", &stay));
    var prepared = Dialog{ .inputs = &.{"0.10.0"}, .quit = true };
    try testing.expect(try offer(a, "0.9.9", &prepared));
    try testing.expect(!prepared.opened);
}

test "baseware upgrade tracks successful launches independently through interruption, rollback and a group move" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const Version = struct {
        fn previous(arena: Allocator, profile: Bytes, root: Bytes) !Bytes {
            return (try personal.load(testing.io, arena, profile, root, .{})).baseware_version;
        }
    };
    try testing.expect(!upgraded(try Version.previous(a, base, "one"), "1.0.0"));
    try testing.expect(!upgraded("truncated", "1.0.1"));
    try testing.expect(!upgraded("1.0.0", "1.0.1-rc.1"));
    try personal.remember(io, a, base, "one", .{ .shell_scale = 135 }, .{});
    for ([_]Bytes{ "one", "two" }) |root| try personal.recordBaseware(io, a, base, root, "1.0.0");
    // An interrupted handoff or unchanged binary cannot report completion.
    try testing.expect(!upgraded(try Version.previous(a, base, "one"), "1.0.0"));
    try testing.expect(upgraded(try Version.previous(a, base, "one"), "1.1.0"));
    try personal.recordBaseware(io, a, base, "one", "1.1.0");
    try testing.expect(!upgraded(try Version.previous(a, base, "one"), "1.1.0"));
    try testing.expectEqual(135, (try personal.load(io, a, base, "one", .{})).shell_scale);
    try personal.moved(io, a, base, "two", "moved", true);
    try testing.expect(upgraded(try Version.previous(a, base, "moved"), "1.1.0"));
    try testing.expect(!upgraded(try Version.previous(a, base, "two"), "1.1.0"));
    try testing.expect(!upgraded(try Version.previous(a, base, "one"), "1.0.0"));
    try personal.recordBaseware(io, a, base, "one", "1.0.0");
    try testing.expect(upgraded(try Version.previous(a, base, "one"), "1.1.0"));
}
