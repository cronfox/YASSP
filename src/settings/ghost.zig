//! Controller-owned Ghost settings. Keep the raw Wine paths separate from
//! escaped labels and hold the original package identity until Apply or OK.
const std = @import("std");
const builtin = @import("builtin");
const wx = @import("../ui/wx.zig");
const c = wx.c;
const lang = @import("../i18n.zig");
const Settings = @import("../settings.zig");
const personal = @import("personal.zig");
const user = @import("user_info.zig");
const ghost_loader = @import("../ghost.zig");
const t = @import("../live_types.zig");
const prefix = @import("../wine/prefix.zig");
const picker = @import("../wine/picker.zig");
const wine = @import("../wine.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = t.Bytes;
const linux = builtin.os.tag == .linux;
const same = @import("../library.zig").samePath;
const Window = @This();

memory: std.heap.ArenaAllocator,
api: *const c.YasspGhostOptionsApi,
view: *c.YasspGhostOptions,
root: Bytes,
inode: ?Io.File.INode,
owner: ?user.Owner,
paths: []const Bytes,
previous: personal.Overrides,
selected: Bytes,
environment: bool,

pub const Save = struct {
    context: *anyopaque,
    /// Display and profile edits need live recipients. Wine-only saves pass null.
    check: *const fn (*anyopaque, Allocator, ?Bytes) anyerror!void,
    /// A live notification cannot reject an already committed profile.
    committed: *const fn (*anyopaque, Allocator, ?personal.DisplayEdit, ?user.Grant) void,
};

pub fn open(io: Io, gpa: Allocator, a: Allocator, env: *const std.process.Environ.Map, base: Bytes, pack: ?t.Pack, settings: Settings) !Window {
    const global = pack == null;
    if (global and !linux) return error.UnsupportedPlatform;
    const api: *const c.YasspGhostOptionsApi = (try wx.get()).ghost_options;
    var memory = std.heap.ArenaAllocator.init(gpa);
    errdefer memory.deinit();
    const retained = memory.allocator();
    const root = if (pack) |ghost| try retained.dupe(u8, ghost.path) else "";
    const inode = if (global) null else (try Io.Dir.cwd().statFile(io, root, .{ .follow_symlinks = false })).inode;
    const choices = try personal.load(io, a, base, root, settings.display_revision);
    const values = choices.overrides();
    const owner: ?user.Owner = if (inode) |id| blk: {
        // Display settings remain available for broken or incomplete packages.
        const g = ghost_loader.loadConfigured(io, a, root, choices.encoding) catch break :blk null;
        if (!std.mem.eql(u8, g.root, root)) break :blk null;
        break :blk .init(id, g.profile_descriptor orelse g.balloon_descriptor);
    } else null;
    const shared = if (owner != null and choices.user_info != null) choices.user_info.?.authorized(owner.?) else null;
    const info = shared orelse user.Info{};
    // Only the chosen paths, not every Ghost's preferences, outlive this call.
    const saved = if (linux) try personal.prefixFor(io, a, base, root) else personal.Prefix{};
    const selected = try retained.dupe(u8, if (global) saved.global else saved.individual);
    const override = if (linux) env.get("WINEPREFIX") orelse "" else "";
    const active = if (override.len != 0) override else saved.effective();
    const missing = linux and active.len != 0 and override.len == 0 and !try prefix.savedUsable(io, active);
    var paths: std.ArrayList(Bytes) = .empty;
    if (linux) {
        for (try prefix.discover(io, a, base, env)) |path| try paths.append(retained, try retained.dupe(u8, path));
        for ([_]Bytes{ selected, saved.global }) |path| {
            if (path.len == 0) continue;
            for (paths.items) |item| {
                if (same(item, path)) break;
            } else try paths.append(retained, try retained.dupe(u8, path));
        }
    }
    const labels = try a.alloc([*:0]const u8, paths.items.len);
    var index: c_int = -1;
    for (paths.items, labels, 0..) |path, *label, i| {
        var buffer: std.ArrayList(u8) = .empty;
        label.* = (try picker.displayPath(a, &buffer, path)).ptr;
        if (same(path, selected)) index = @intCast(i);
    }
    var buffer: std.ArrayList(u8) = .empty;
    const effective = if (active.len == 0) lang.text(.wine_automatic) else try picker.displayPath(a, &buffer, active);
    const title = if (pack) |ghost| try a.printSentinel("{s} - {s}", .{ lang.text(.ghost_options_title), ghost.name }, 0) else lang.text(.wine_global_title);
    const view = api.create.?(&.{
        .label = @import("../explorer/window.zig").label,
        .title = title.ptr,
        .global = @intFromBool(global),
        .wine = @intFromBool(linux),
        .environment = @intFromBool(override.len != 0),
        .missing = @intFromBool(missing),
        .topmost = if (values.topmost) |v| @intFromBool(v) else -1,
        .shell_scale = values.shell_scale orelse 0,
        .balloon_scale = values.balloon_scale orelse 0,
        .default_topmost = @intFromBool(settings.topmost),
        .default_shell = settings.shell_scale,
        .default_balloon = settings.balloon_scale,
        .current = effective.ptr,
        .paths = @ptrCast(labels.ptr),
        .count = labels.len,
        .selected = index,
        .recipient = if (owner == null) null else (try a.dupeSentinel(u8, root, 0)).ptr,
        .share = @intFromBool(shared != null),
        .nickname = (try a.dupeSentinel(u8, info.nickname, 0)).ptr,
        .full_name = (try a.dupeSentinel(u8, info.full_name, 0)).ptr,
        .birthday = (try a.dupeSentinel(u8, info.birthday, 0)).ptr,
        .gender = @backingInt(info.gender),
    }) orelse return error.DialogUnavailable;
    api.present.?(view);
    return .{ .memory = memory, .api = api, .view = view, .root = root, .inode = inode, .owner = owner, .paths = paths.items, .selected = selected, .previous = values, .environment = override.len != 0 };
}

pub fn deinit(self: *Window) void {
    self.api.destroy.?(self.view);
    self.memory.deinit();
}

pub fn raise(self: *Window) void {
    self.api.present.?(self.view);
}

pub fn defaults(self: *Window, settings: Settings) void {
    self.api.defaults.?(self.view, @intFromBool(settings.topmost), settings.shell_scale, settings.balloon_scale);
}

test "user profile cancel discards a changed share checkbox without revoking" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const owner = user.Owner.init((try tmp.dir.stat(io)).inode, "descriptor");
    _ = try personal.applyOptions(io, a, base, base, null, null, .{ .owner = owner, .info = .{ .nickname = "Saved" } });
    var api: c.YasspGhostOptionsApi = std.mem.zeroes(c.YasspGhostOptionsApi);
    api.poll = struct {
        fn cancel(_: ?*c.YasspGhostOptions, out: [*c]c.YasspGhostValues, _: wx.Pulse) callconv(.c) c_int {
            out.* = .{ .share = 0 };
            return 3;
        }
    }.cancel;
    var window: Window = undefined;
    window.api = &api;
    window.view = @ptrCast(&api);
    window.root = base;
    window.inode = owner.inode;
    window.owner = owner;
    try std.testing.expect(try window.poll(io, a, base, .{ .context = null, .stop = null }, undefined));
    const saved = (try personal.load(io, a, base, base, .{})).user_info.?;
    try std.testing.expectEqualStrings("Saved", saved.info.?.nickname);
}

fn percentage(value: c_int, comptime key: Settings.Numeric) !?u16 {
    if (value == 0) return null;
    const range = Settings.range(key);
    if (value < range.min or value > range.max) return error.InvalidScale;
    return @intCast(value);
}

/// Return true only on Cancel or a successful OK. An unsuccessful Apply/OK
/// leaves the original comparison baseline, reset flag and draft untouched.
pub fn poll(self: *Window, io: Io, a: Allocator, base: Bytes, pulse: wx.Pulse, save: Save) !bool {
    var values: c.YasspGhostValues = undefined;
    const action = self.api.poll.?(self.view, &values, pulse);
    switch (action) {
        0 => return false,
        1, 2 => {},
        3 => return true,
        else => return error.DialogUnavailable,
    }
    const close = action == 2;
    var display: ?personal.DisplayEdit = null;
    if (self.inode) |inode| {
        const stat = Io.Dir.cwd().statFile(io, self.root, .{ .follow_symlinks = false }) catch return error.StaleSelection;
        if (stat.kind != .directory or stat.inode != inode or !same(try Io.Dir.realPathFileAbsoluteAlloc(io, self.root, a), self.root)) return error.StaleSelection;
        const overrides = personal.Overrides{
            .topmost = switch (values.topmost) {
                -1 => null,
                0 => false,
                1 => true,
                else => return error.InvalidSelection,
            },
            .shell_scale = try percentage(values.shell_scale, .shell_scale),
            .balloon_scale = try percentage(values.balloon_scale, .balloon_scale),
        };
        display = personal.DisplayEdit.between(self.previous, overrides, values.reset != 0);
    }
    const choice: Bytes = if (!linux or values.selected == -1) "" else if (values.selected == -2 and values.custom != null)
        std.mem.span(values.custom)
    else if (values.selected >= 0 and values.selected < self.paths.len)
        self.paths[@intCast(values.selected)]
    else
        return error.InvalidSelection;
    const path: ?Bytes = if (!linux or (values.reset == 0 and same(choice, self.selected))) null else if (choice.len == 0) "" else try wine.canonical(io, a, choice);
    var profile: ?user.Grant = null;
    if (self.owner) |owner| {
        const saved = try personal.load(io, a, base, self.root, .{});
        const g = ghost_loader.loadConfigured(io, a, self.root, saved.encoding) catch return error.StaleSelection;
        if (!std.meta.eql(owner, try user.Owner.current(io, &g))) return error.StaleSelection;
        profile = .{ .owner = owner, .info = switch (values.share) {
            0 => null,
            1 => .{
                .nickname = std.mem.span(values.nickname),
                .full_name = std.mem.span(values.full_name),
                .birthday = std.mem.span(values.birthday),
                .gender = switch (values.gender) {
                    0 => .undef,
                    1 => .male,
                    2 => .female,
                    else => return error.InvalidUserInfo,
                },
            },
            else => return error.InvalidUserInfo,
        } };
        if (display == null and !profile.?.changed(saved.user_info)) profile = null;
    }
    if (display != null or path != null or profile != null) {
        const next = if (path) |p| try self.memory.allocator().dupe(u8, p) else self.selected;
        errdefer if (path != null) self.memory.allocator().free(next);
        var effective: ?[*:0]const u8 = null;
        var missing = false;
        if (linux and path != null and !close and !self.environment) {
            const active = if (self.root.len != 0 and next.len == 0) (try personal.prefixFor(io, a, base, "")).global else next;
            var buffer: std.ArrayList(u8) = .empty;
            effective = if (active.len == 0) lang.text(.wine_automatic).ptr else (try picker.displayPath(a, &buffer, active)).ptr;
            missing = active.len != 0 and !try prefix.savedUsable(io, active);
        }
        try save.check(save.context, a, if (display != null or profile != null) self.root else null);
        const changed = try personal.applyOptions(io, a, base, self.root, display, path, profile);
        self.selected = next;
        if (display) |edit| self.previous = edit.values;
        if (display != null or changed) save.committed(save.context, a, display, if (changed) profile else null);
        self.api.saved.?(self.view, effective, @intFromBool(missing));
    }
    return close;
}
