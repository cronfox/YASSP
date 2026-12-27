//! wx owns the menu tree. The command behind a selected item may outlive the
//! frame that supplied its label and package path, particularly on GTK.
const std = @import("std");
const menu = @import("../menu.zig");
const t = @import("../live_types.zig");
const wx = @import("../ui/wx.zig");
const Allocator = std.mem.Allocator;
const Row = wx.c.YasspWxMenuRow;

const Actions = struct {
    commands: std.ArrayList(t.Control) = .empty,

    fn retain(self: *Actions, arena: Allocator, row: menu.Row) !c_int {
        if (self.commands.items.len >= std.math.maxInt(c_int)) return error.TooManyMenuItems;
        var cmd: t.Control = if (row.enabled) row.action else .{ .kind = .none };
        // As in relay.Input.copy, menu commands have no SakuraScript tail.
        std.debug.assert(cmd.args.len == 0);
        if (cmd.value.len != 0) cmd.value = try arena.dupe(u8, cmd.value);
        try self.commands.append(arena, cmd);
        return @intCast(self.commands.items.len);
    }

    fn flatten(self: *Actions, arena: Allocator, a: Allocator, rows: *std.ArrayList(Row), list: menu.List, depth: c_uint) error{ OutOfMemory, TooManyMenuItems }!void {
        for (0..list.len) |i| {
            const row = list.at(i);
            const hint = row.hint();
            try rows.append(a, .{
                .label = row.label.ptr,
                .length = row.label.len,
                .hint = hint.ptr,
                .hint_length = hint.len,
                .id = if (row.submenu == null) try self.retain(arena, row) else 0,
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
        if (id <= 0 or id > self.commands.items.len) return null;
        const cmd = self.commands.items[@intCast(id - 1)];
        return if (cmd.kind == .none) null else cmd;
    }
};

pub const Popup = struct {
    api: wx.Api = undefined,
    handle: ?*wx.c.YasspWxMenu = null,
    arena: ?std.heap.ArenaAllocator = null,
    actions: Actions = .{},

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
        try self.actions.flatten(self.arena.?.allocator(), a, &rows, root, 0);
        self.handle = self.api.menu.?(parent, model.point.x, model.point.y, rows.items.ptr, rows.items.len, pulse) orelse
            return error.MenuCreationFailed;
    }

    pub fn deinit(self: *Popup) void {
        if (self.handle) |handle| self.api.menu_destroy.?(handle);
        if (self.arena) |arena| arena.deinit();
        self.* = .{};
    }

    pub fn finished(self: *const Popup) bool {
        const handle = self.handle orelse return false;
        return self.api.menu_result.?(handle) >= 0;
    }

    // Called by the outer pump, never by a native activation/hide callback.
    // Return true only for Install, after the menu has released its grabs.
    pub fn dispatch(self: *Popup, driver: t.Driver) !bool {
        const handle = self.handle orelse return false;
        const id = self.api.menu_result.?(handle);
        if (id < 0) return false;
        defer self.deinit();
        const cmd = self.actions.lookup(id) orelse return false;
        if (driver.stopping()) return false;
        if (cmd.kind == .install) return true;
        try driver.choose(cmd);
        return false;
    }
};

pub fn archive(a: Allocator, owner: usize, pulse: wx.Pulse) ?[]u8 {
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

test "late submenu activation keeps the original scoped payload and ignores disabled and stale IDs" {
    const a = std.testing.allocator;
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    var actions: Actions = .{};
    var rows: std.ArrayList(Row) = .empty;
    defer rows.deinit(a);
    var path = "/ghost/A".*;
    const items = [_]menu.Row{
        .{ .label = "Active", .action = .{ .kind = .call_ghost }, .enabled = false },
        .{ .label = "A_B & C", .action = .{ .kind = .switch_ghost, .scope = 2, .value = &path } },
    };
    const group = [_]menu.Row{.{
        .label = "&Ghosts",
        .action = .{ .kind = .none },
        .submenu = .{ .o = undefined, .rows = &items, .len = items.len },
    }};
    try actions.flatten(arena.allocator(), a, &rows, .{ .o = undefined, .rows = &group, .len = group.len }, 0);
    path[7] = 'B';
    const cmd = actions.lookup(rows.items[2].id) orelse return error.MissingCommand;
    try std.testing.expectEqual(.switch_ghost, cmd.kind);
    try std.testing.expectEqual(2, cmd.scope);
    try std.testing.expectEqualStrings("/ghost/A", cmd.value);
    try std.testing.expect(actions.lookup(rows.items[1].id) == null);
    try std.testing.expect(actions.lookup(0) == null);
    try std.testing.expect(actions.lookup(999) == null);
}
