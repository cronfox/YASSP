//! Controller-owned Ghost settings. Keep the raw Wine paths separate from
//! escaped labels and hold the original package identity until Apply or OK.
const std = @import("std");
const builtin = @import("builtin");
const wx = @import("../ui/wx.zig");
const c = wx.c;
const lang = @import("../i18n.zig");
const Settings = @import("../settings.zig");
const personal = @import("personal.zig");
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
paths: []const Bytes,
previous: personal.Overrides,
selected: Bytes,
environment: bool,

pub const Result = struct { close: bool = false, display: ?personal.DisplayEdit = null };

pub fn open(io: Io, gpa: Allocator, a: Allocator, env: *const std.process.Environ.Map, base: Bytes, pack: ?t.Pack, settings: Settings) !Window {
    const global = pack == null;
    if (global and !linux) return error.UnsupportedPlatform;
    const api: *const c.YasspGhostOptionsApi = (try wx.get()).ghost_options;
    var memory = std.heap.ArenaAllocator.init(gpa);
    errdefer memory.deinit();
    const retained = memory.allocator();
    const root = if (pack) |ghost| try retained.dupe(u8, ghost.path) else "";
    const inode = if (global) null else (try Io.Dir.cwd().statFile(io, root, .{ .follow_symlinks = false })).inode;
    const values = if (global) personal.Overrides{} else (try personal.load(io, a, base, root, settings.display_revision)).overrides();
    const saved = if (linux) try personal.prefixFor(io, retained, base, root) else personal.Prefix{};
    const selected = if (global) saved.global else saved.individual;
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
            } else try paths.append(retained, path);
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
    }) orelse return error.DialogUnavailable;
    api.present.?(view);
    return .{ .memory = memory, .api = api, .view = view, .root = root, .inode = inode, .paths = paths.items, .selected = selected, .previous = values, .environment = override.len != 0 };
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

fn percentage(value: c_int, comptime key: Settings.Numeric) !?u16 {
    if (value == 0) return null;
    const range = Settings.range(key);
    if (value < range.min or value > range.max) return error.InvalidScale;
    return @intCast(value);
}

pub fn poll(self: *Window, io: Io, a: Allocator, base: Bytes, pulse: wx.Pulse) !Result {
    var values: c.YasspGhostValues = undefined;
    const action = self.api.poll.?(self.view, &values, pulse);
    switch (action) {
        0 => return .{},
        1, 2 => {},
        3 => return .{ .close = true },
        else => return error.DialogUnavailable,
    }
    var result = Result{ .close = action == 2 };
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
        result.display = personal.DisplayEdit.between(self.previous, overrides, values.reset != 0);
    }
    const choice: Bytes = if (!linux or values.selected == -1) "" else if (values.selected == -2 and values.custom != null)
        std.mem.span(values.custom)
    else if (values.selected >= 0 and values.selected < self.paths.len)
        self.paths[@intCast(values.selected)]
    else
        return error.InvalidSelection;
    const path: ?Bytes = if (!linux or (values.reset == 0 and same(choice, self.selected))) null else if (choice.len == 0) "" else try wine.canonical(io, a, choice);
    if (result.display != null or path != null) {
        const next = if (path) |p| try self.memory.allocator().dupe(u8, p) else self.selected;
        var effective: ?[*:0]const u8 = null;
        var missing = false;
        if (linux and path != null and !result.close and !self.environment) {
            const active = if (self.root.len != 0 and next.len == 0) (try personal.prefixFor(io, a, base, "")).global else next;
            var buffer: std.ArrayList(u8) = .empty;
            effective = if (active.len == 0) lang.text(.wine_automatic).ptr else (try picker.displayPath(a, &buffer, active)).ptr;
            missing = active.len != 0 and !try prefix.savedUsable(io, active);
        }
        try personal.configure(io, a, base, self.root, result.display, path);
        self.selected = next;
        if (result.display) |display| self.previous = display.values;
        self.api.saved.?(self.view, effective, @intFromBool(missing));
    }
    return result;
}
