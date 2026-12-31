//! wx owns the menu tree. The command behind a selected item may outlive the
//! frame that supplied its label and package path, particularly on GTK.
const std = @import("std");
const menu = @import("../menu.zig");
const t = @import("../live_types.zig");
const wx = @import("../ui/wx.zig");
const thumbnail = @import("../ui/thumbnail.zig");
const Site = @import("sites.zig").Site;
const Allocator = std.mem.Allocator;
const Row = wx.c.YasspWxMenuRow;
const scale_range = @import("../settings.zig").range(.shell_scale);

const Actions = struct {
    entries: std.MultiArrayList(struct { command: t.Control, source: thumbnail.Source }) = .empty,

    fn retain(self: *Actions, arena: Allocator, row: menu.Row, dress: ?thumbnail.Source, master: ?t.Bytes) !c_int {
        if (self.entries.len >= std.math.maxInt(c_int)) return error.TooManyMenuItems;
        var cmd: t.Control = if (row.enabled) row.action else .{ .kind = .none };
        // As in relay.Input.copy, menu commands have no SakuraScript tail.
        std.debug.assert(cmd.args.len == 0);
        // Wardrobe previews already own the submenu's shared Shell path.
        if (cmd.value.len != 0) cmd.value = if (dress) |part| part.path else try arena.dupe(u8, cmd.value);
        if (cmd.recent) |key| cmd.recent = try key.copy(arena);
        const source: thumbnail.Source = switch (cmd.kind) {
            .switch_ghost, .call_ghost, .call_temporary => .{
                .path = cmd.value,
                .ghost_dir = if (cmd.recent) |key| key.ghost_dir else try arena.dupe(u8, row.ghost_dir),
            },
            .shell => .{ .path = cmd.value },
            .balloon => .{ .path = cmd.value, .balloon = true },
            .dress => dress orelse .{},
            .portal, .recommend => blk: {
                const root = master orelse break :blk .{};
                const site = Site.parse(cmd.value) orelse break :blk .{};
                if (site.banner.len == 0 or std.mem.findScalar(u8, site.banner, ':') != null) break :blk .{};
                // The thumbnail provider performs its own relative-file and
                // image budget checks. Remote banner URLs are metadata only.
                break :blk .{ .path = root, .filename = site.banner };
            },
            else => .{},
        };
        try self.entries.append(arena, .{ .command = cmd, .source = source });
        return @intCast(self.entries.len);
    }

    fn flatten(self: *Actions, arena: Allocator, a: Allocator, rows: *std.ArrayList(Row), list: menu.List, depth: c_uint) error{ OutOfMemory, TooManyMenuItems }!void {
        const shell = if (list.kind == .dress) try arena.dupe(u8, list.o.shell.path) else null;
        const master = if ((list.kind == .portal or list.kind == .recommend) and list.o.skin_master != null)
            try arena.dupe(u8, list.o.skin_master.?)
        else
            null;
        for (0..list.len) |i| {
            const row = list.at(i);
            const hint = row.hint();
            const dress: ?thumbnail.Source = if (shell) |root| .{
                .path = root,
                .filename = try arena.dupe(u8, list.o.dress[i].thumbnail),
            } else null;
            try rows.append(a, .{
                .label = row.label.ptr,
                .length = row.label.len,
                .hint = hint.ptr,
                .hint_length = hint.len,
                .id = if (row.submenu != null or (row.divider and row.label.len == 0)) 0 else try self.retain(arena, row, dress, master),
                .depth = depth,
                .divider = @intFromBool(row.divider),
                .enabled = @intFromBool(row.enabled),
                .checkable = @intFromBool(row.checkable()),
                .checked = @intFromBool(row.checked),
                .mnemonic = @intFromBool(row.mnemonic),
            });
            if (row.submenu) |children| try self.flatten(arena, a, rows, children, depth + 1);
        }
    }

    fn lookup(self: *const Actions, id: c_int) ?t.Control {
        if (id <= 0 or id > self.entries.len) return null;
        const cmd = self.entries.items(.command)[@intCast(id - 1)];
        return if (cmd.kind == .none) null else cmd;
    }
};

pub const Popup = struct {
    api: wx.Api = undefined,
    handle: ?*wx.c.YasspWxMenu = null,
    arena: ?std.heap.ArenaAllocator = null,
    actions: Actions = .{},
    style: ?wx.c.YasspWxMenuStyle = null,
    previews: ?thumbnail.Provider = null,

    pub fn show(self: *Popup, a: Allocator, parent: usize, model: menu.Popup, pulse: wx.Pulse) !void {
        self.deinit();
        // The catalogue may exceed wx's portable command ID space. Discard
        // the whole failed tree, not the resident window or the current frame.
        self.open(a, parent, model, pulse) catch |err| switch (err) {
            error.MenuCreationFailed, error.TooManyMenuItems, error.DialogUnavailable => std.log.warn("cannot open menu for scope {d}: {t}", .{ model.options.scope, err }),
            error.OutOfMemory => return err,
        };
    }

    fn open(self: *Popup, a: Allocator, parent: usize, model: menu.Popup, pulse: wx.Pulse) !void {
        var buffer: menu.Rows = undefined;
        const root = model.root(&buffer);
        if (root.len == 0 or pulse.stop.?(pulse.context) != 0) return;
        self.api = try wx.get();
        self.arena = .init(a);
        errdefer self.deinit();
        var rows: std.ArrayList(Row) = .empty;
        defer rows.deinit(a);
        const arena = self.arena.?.allocator();
        try self.actions.flatten(arena, a, &rows, root, 0);
        // A displayed menu can outlive the next SHIORI frame. Keep its
        // decoded artwork and command payloads in the same popup arena.
        const options = &model.options;
        if (options.skin_master) |master| {
            self.style = try @import("skin.zig").load(options.io, arena, master, options.shell.path, options.resources);
        }
        const style = if (self.style) |*value| value else null;
        self.previews = .init(options.io, a);
        const previews = self.previews.?.bind(self.actions.entries.items(.source));
        self.handle = self.api.menu.?(parent, model.point.x, model.point.y, rows.items.ptr, rows.items.len, pulse, style, previews) orelse
            return error.MenuCreationFailed;
    }

    pub fn deinit(self: *Popup) void {
        if (self.handle) |handle| self.api.menu_destroy.?(handle);
        if (self.previews) |*previews| previews.deinit();
        if (self.arena) |arena| arena.deinit();
        self.* = .{};
    }

    pub fn finished(self: *const Popup) bool {
        const handle = self.handle orelse return false;
        return self.api.menu_result.?(handle) >= 0;
    }

    // Called by the outer pump, never by a native activation/hide callback.
    // Release all menu grabs before entering another native modal loop.
    pub fn dispatch(self: *Popup, driver: t.Driver) !?Dialog {
        const handle = self.handle orelse return null;
        const id = self.api.menu_result.?(handle);
        if (id < 0) return null;
        defer self.deinit();
        const cmd = self.actions.lookup(id) orelse return null;
        if (driver.stopping()) return null;
        if (Dialog.from(cmd)) |dialog| return dialog;
        try driver.choose(cmd);
        return null;
    }
};

// Only copy scalar state out of the popup arena.
pub const Dialog = union(enum) {
    install,
    scale: struct { scope: u32, current: u32 },
    reset_display,

    fn from(cmd: t.Control) ?Dialog {
        return switch (cmd.kind) {
            .install => .install,
            .shell_scale => if (std.mem.eql(u8, cmd.value, "other")) .{ .scale = .{ .scope = cmd.scope, .current = cmd.number } } else null,
            .ghost_options => if (std.mem.eql(u8, cmd.value, "reset_display")) .reset_display else null,
            else => null,
        };
    }

    fn answer(self: Dialog, result: c_int, percent: c_int) ?t.Control {
        if (result != 1) return null;
        return switch (self) {
            .install => unreachable,
            .reset_display => .{ .kind = .ghost_options, .value = "reset_display" },
            .scale => |scale| if (percent >= scale_range.min and percent <= scale_range.max)
                .{ .kind = .shell_scale, .scope = scale.scope, .number = @intCast(percent) }
            else
                null,
        };
    }

    // Install returns paths to the original window's drop handler. Display
    // choices use the same resident gesture queue as the preset percentages.
    pub fn run(self: Dialog, a: Allocator, owner: usize, pulse: wx.Pulse, driver: t.Driver) !?[]u8 {
        if (self == .install) return archive(a, owner, pulse);
        const api = wx.get() catch return null;
        var percent: c_int = if (self == .scale) @intCast(self.scale.current) else 0;
        const result = api.display_prompt.?(owner, driver.title.ptr, driver.title.len, @import("../explorer/window.zig").label, scale_range.min, scale_range.max, if (self == .scale) &percent else null, pulse);
        if (pulse.stop.?(pulse.context) != 0) return null;
        if (result < 0) std.log.warn("cannot open Ghost display dialog", .{});
        if (self.answer(result, percent)) |cmd| try driver.choose(cmd);
        return null;
    }
};

fn archive(a: Allocator, owner: usize, pulse: wx.Pulse) ?[]u8 {
    const paths = @import("../ui/files.zig").choose(a, .archive, owner, pulse) catch |err| {
        std.log.warn("{s} ({t})", .{ @import("../i18n.zig").text(.archive_help), err });
        return null;
    } orelse return null;
    if (pulse.stop.?(pulse.context) != 0) {
        a.free(paths);
        return null;
    }
    return paths;
}

test "manager proxy native checkmark and action follow the refreshed supervisor state" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const pack: t.Pack = .{ .path = "/ghost", .name = "Test" };
    var model = menu.Popup{ .point = .{}, .options = .{
        .scope = 0,
        .io = std.testing.io,
        .ghost = pack,
        .shell = pack,
        .balloon = pack,
        .ghosts = &.{},
        .shells = &.{},
        .balloons = &.{},
        .dress = &.{},
        .resources = &.{},
        .shell_scale = 100,
        .balloon_scale = 100,
        .topmost = false,
    } };
    for ([_]bool{ false, true, false }) |enabled| {
        model.options.manager_proxy = enabled;
        var storage: menu.Rows = undefined;
        var actions: Actions = .{};
        var rows: std.ArrayList(Row) = .empty;
        try actions.flatten(a, a, &rows, model.root(&storage), 0);
        for (rows.items) |row| {
            const command = actions.lookup(row.id) orelse continue;
            if (command.kind != .manager_proxy) continue;
            try std.testing.expect(row.enabled != 0 and row.checkable != 0);
            try std.testing.expectEqual(enabled, row.checked != 0);
            try std.testing.expectEqual(@as(u32, @intFromBool(!enabled)), command.number);
            break;
        } else return error.MissingProxySwitch;
    }
}

test "site menus never open a browser just because the native driver returned success" {
    const Boundary = struct {
        id: c_int,
        chosen: ?@FieldType(t.Control, "kind") = null,
        threadlocal var opens: usize = 0;

        fn result(handle: ?*wx.c.YasspWxMenu) callconv(.c) c_int {
            const self: *@This() = @ptrCast(@alignCast(handle.?));
            return self.id;
        }

        fn destroy(_: ?*wx.c.YasspWxMenu) callconv(.c) void {}

        fn open(url: [*c]const u8, mode: c_int) callconv(.c) c_int {
            if (mode != 1 or !std.mem.eql(u8, std.mem.span(url), "https://a.example/")) unreachable;
            opens += 1;
            return 1;
        }

        fn choose(ctx: *anyopaque, cmd: t.Control) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.chosen = cmd.kind;
        }
    };
    Boundary.opens = 0;
    var explorer_api: wx.c.YasspExplorerApi = undefined;
    explorer_api.open = Boundary.open;
    var api: wx.c.YasspWxApi = undefined;
    api.explorer = &explorer_api;
    api.menu_result = Boundary.result;
    api.menu_destroy = Boundary.destroy;
    var ended: std.Io.Event = .unset;
    for ([_]c_int{ 0, 2, 1 }) |id| {
        var boundary = Boundary{ .id = id };
        var popup = Popup{ .api = &api, .handle = @ptrCast(&boundary), .arena = .init(std.testing.allocator) };
        defer popup.deinit();
        const a = popup.arena.?.allocator();
        _ = try popup.actions.retain(a, .{ .label = "Web", .action = .{ .kind = .portal, .value = "Web\x01https://a.example/" } }, null, null);
        _ = try popup.actions.retain(a, .{ .label = "Script", .action = .{ .kind = .recommend, .value = "Script\x01script:\\0Hi" } }, null, null);
        _ = try popup.dispatch(.{ .context = &boundary, .title = "", .command = Boundary.choose, .update = undefined, .os_change = undefined, .acknowledge = undefined, .ended = &ended, .presented = undefined });
        try std.testing.expectEqual(0, Boundary.opens);
        switch (id) {
            0 => try std.testing.expect(boundary.chosen == null),
            1 => try std.testing.expectEqual(.portal, boundary.chosen.?),
            2 => try std.testing.expectEqual(.recommend, boundary.chosen.?),
            else => unreachable,
        }
    }
    const openWeb = @import("../explorer/window.zig").openWeb;
    var scratch = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer scratch.deinit();
    try std.testing.expectError(error.InvalidUrl, openWeb(&explorer_api, scratch.allocator(), "file:///tmp/unsafe"));
    try openWeb(&explorer_api, scratch.allocator(), "https://a.example/");
    try std.testing.expectEqual(1, Boundary.opens);
}

test "site menus retain the selected record and local banner after frame replacement" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var actions: Actions = .{};
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(a);
    var master = "/ghost/master".*;
    var data = "One\x01https://one.example/\x01art/one.png\x01\\0Hello\x02-\x01\x02Section\x01\x01art/disabled.png\x01\\0Ignored\x02Two\x01script:\\0Two\x01https://two.example/banner.png".*;
    const pack = t.Pack{ .path = "/ghost", .name = "Test" };
    var model = menu.Popup{ .point = .{}, .options = .{
        .scope = 1,
        .io = std.testing.io,
        .skin_master = &master,
        .ghost = pack,
        .shell = pack,
        .balloon = pack,
        .ghosts = &.{},
        .shells = &.{},
        .balloons = &.{},
        .dress = &.{},
        .shell_scale = 100,
        .balloon_scale = 100,
        .topmost = false,
        .resources = &.{.{ .id = "kero.recommendsites", .value = &data }},
    } };
    var buffer: menu.Rows = undefined;
    try actions.flatten(arena.allocator(), a, &rows, model.root(&buffer), 0);
    @memset(&data, 'x');
    @memset(&master, 'x');
    const first = actions.lookup(rows.items[1].id).?;
    try std.testing.expectEqualStrings("One\x01https://one.example/\x01art/one.png\x01\\0Hello", first.value);
    const previews = actions.entries.items(.source);
    try std.testing.expectEqualStrings("/ghost/master", previews[0].path);
    try std.testing.expectEqualStrings("art/one.png", previews[0].filename.?);
    try std.testing.expect(rows.items[2].divider != 0 and rows.items[2].length == 0);
    try std.testing.expect(actions.lookup(rows.items[2].id) == null);
    try std.testing.expect(rows.items[3].enabled == 0 and actions.lookup(rows.items[3].id) == null);
    try std.testing.expectEqualStrings("", previews[1].path);
    try std.testing.expectEqualStrings("", previews[2].path);
    const next = actions.lookup(rows.items[4].id).?;
    try std.testing.expectEqual(3, next.number);
    try std.testing.expectEqual(1, next.scope);
    try std.testing.expectEqualStrings("Two\x01script:\\0Two\x01https://two.example/banner.png", next.value);
}

test "display menu accepts only confirmed in-range percentages and explicit resets" {
    const scale = Dialog.from(.{ .kind = .shell_scale, .value = "other", .scope = 4, .number = 137 }).?;
    try std.testing.expect(scale.answer(0, 139) == null);
    try std.testing.expect(scale.answer(-1, 139) == null);
    for ([_]c_int{ -1, 0, 24, 301, 65536 }) |bad| try std.testing.expect(scale.answer(1, bad) == null);
    for ([_]u32{ 25, 139, 300 }) |good| {
        try std.testing.expectEqualDeep(t.Control{ .kind = .shell_scale, .scope = 4, .number = good }, scale.answer(1, @intCast(good)).?);
    }
    const reset = Dialog.from(.{ .kind = .ghost_options, .value = "reset_display" }).?;
    try std.testing.expect(reset.answer(0, 0) == null);
    try std.testing.expect(reset.answer(-1, 0) == null);
    try std.testing.expectEqualDeep(t.Control{ .kind = .ghost_options, .value = "reset_display" }, reset.answer(1, 0).?);
    try std.testing.expect(Dialog.from(.{ .kind = .shell_scale, .number = 125 }) == null);
    try std.testing.expect(Dialog.from(.{ .kind = .ghost_options }) == null);
}
test "late submenu activation keeps the original scoped payload and ignores disabled and stale IDs" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var actions: Actions = .{};
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(a);
    var path = "/ghost/A".*;
    var folder = "Ghost/Other".*;
    var plugin_id = "P1".*;
    const items = [_]menu.Row{
        .{ .label = "Active", .action = .{ .kind = .call_ghost }, .enabled = false },
        .{ .label = "A_B & C", .action = .{ .kind = .switch_ghost, .scope = 2, .value = &path }, .ghost_dir = &folder },
        .{ .label = "Tool", .action = .{ .kind = .recent_plugin, .value = "/plugin", .recent = .{ .name = "Tool", .id = &plugin_id, .inode = 5 } } },
    };
    const group = [_]menu.Row{.{
        .label = "&Ghosts",
        .action = .{ .kind = .none },
        .submenu = .{ .o = undefined, .rows = &items, .len = items.len },
    }};
    try actions.flatten(arena.allocator(), a, &rows, .{ .o = undefined, .rows = &group, .len = group.len }, 0);
    path[7] = 'B';
    @memset(&folder, 'x');
    plugin_id[1] = '2';
    try std.testing.expectEqualStrings("P1", actions.lookup(rows.items[3].id).?.recent.?.id);
    const cmd = actions.lookup(rows.items[2].id) orelse return error.MissingCommand;
    try std.testing.expectEqual(.switch_ghost, cmd.kind);
    try std.testing.expectEqual(2, cmd.scope);
    try std.testing.expectEqualStrings("/ghost/A", cmd.value);
    const preview = actions.entries.items(.source)[@intCast(rows.items[2].id - 1)];
    try std.testing.expectEqualStrings("Ghost/Other", preview.ghost_dir);
    try std.testing.expectEqualStrings("/ghost/A", preview.path);
    try std.testing.expect(actions.lookup(rows.items[1].id) == null);
    try std.testing.expect(actions.lookup(0) == null);
    try std.testing.expect(actions.lookup(999) == null);
}
