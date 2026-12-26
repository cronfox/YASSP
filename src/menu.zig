//! Platform-neutral popup model. Native menus own navigation, placement and
//! painting. A backend retaining an action after the next frame must copy it.
const std = @import("std");
const t = @import("live_types.zig");
const lang = @import("i18n.zig");
const Kind = @FieldType(t.Control, "kind");

pub const Dress = struct { id: u32, name: t.Bytes, enabled: bool };
pub const Options = struct {
    scope: u32,
    ghost: t.Pack,
    shell: t.Pack,
    balloon: t.Pack,
    ghosts: []const t.Pack,
    shells: []const t.Pack,
    balloons: []const t.Pack,
    dress: []const Dress,
    resources: []const t.Resource,
    shell_scale: u32,
    balloon_scale: u32,
    topmost: bool,
};

const Item = struct {
    kind: Kind,
    id: t.Bytes,
    label: lang.Key,
    group: enum { size, actions, packages, exit },
    brief: bool = false,
};

const items = [_]Item{
    .{ .kind = .shell_scale, .id = "shellscalerootbutton", .label = .menu_shell_size, .group = .size },
    .{ .kind = .balloon_scale, .id = "balloonscalerootbutton", .label = .menu_balloon_size, .group = .size },
    .{ .kind = .communicate, .id = "communicatebutton", .label = .menu_talk, .group = .actions },
    .{ .kind = .hide_balloon, .id = "closeballoonbutton", .label = .menu_hide, .group = .actions },
    .{ .kind = .topmost, .id = "alwaysstayontopbutton", .label = .menu_topmost, .group = .actions },
    .{ .kind = .reset, .id = "switchmovetodefaultpositionbutton", .label = .menu_reset, .group = .actions },
    .{ .kind = .settings, .id = "configurationrootbutton", .label = .menu_settings, .group = .actions },
    .{ .kind = .install, .id = "ghostinstallbutton", .label = .menu_install, .group = .packages },
    .{ .kind = .switch_ghost, .id = "ghostrootbutton", .label = .menu_switch, .group = .packages },
    .{ .kind = .call_ghost, .id = "callghostrootbutton", .label = .menu_call, .group = .packages },
    .{ .kind = .shell, .id = "shellrootbutton", .label = .menu_shell, .group = .packages },
    .{ .kind = .dress, .id = "dressuprootbutton", .label = .menu_dress, .group = .packages, .brief = true },
    .{ .kind = .balloon, .id = "balloonrootbutton", .label = .menu_balloon, .group = .packages },
    .{ .kind = .close, .id = "closebutton", .label = .menu_close, .group = .exit, .brief = true },
    .{ .kind = .quit, .id = "quitbutton", .label = .menu_quit, .group = .exit, .brief = true },
};

pub const resource_ids: []const t.Bytes = blk: {
    var ids: [4 + 2 * items.len]t.Bytes = undefined;
    ids[0..4].* = .{ "sakura.popupmenu.visible", "kero.popupmenu.visible", "sakura.popupmenu.type", "kero.popupmenu.type" };
    for (items, 0..) |item, i| {
        ids[4 + 2 * i] = item.id ++ ".caption";
        ids[5 + 2 * i] = item.id ++ ".visible";
    }
    const result = ids;
    break :blk &result;
};

fn resource(o: *const Options, id: t.Bytes) t.Bytes {
    for (o.resources) |r| {
        if (std.ascii.eqlIgnoreCase(id, r.id)) return std.mem.trim(u8, r.value, " \t\r\n");
    }
    return "";
}

fn popup(o: *const Options, scope: u32, comptime suffix: t.Bytes) t.Bytes {
    var name: [48]u8 = undefined;
    return resource(o, switch (scope) {
        0 => "sakura.popupmenu." ++ suffix,
        1 => "kero.popupmenu." ++ suffix,
        else => std.fmt.bufPrint(&name, "char{d}.popupmenu." ++ suffix, .{scope}) catch unreachable,
    });
}

const scales = [_]u32{ 300, 200, 166, 150, 133, 125, 100, 80, 75, 66, 50, 33, 25 };
const percentages = blk: {
    var labels: [scales.len]t.Bytes = undefined;
    for (scales, 0..) |percent, i| labels[i] = std.fmt.comptimePrint("{d}%", .{percent});
    break :blk labels;
};

pub const Row = struct {
    label: t.Bytes,
    action: t.Control,
    enabled: bool = true,
    checked: bool = false,
    cascade: bool = false,
    divider: bool = false,

    pub fn hint(self: Row) t.Bytes {
        return switch (self.action.kind) {
            .settings => "Ctrl+,",
            .close => "Ctrl+W",
            .quit => "Ctrl+Q",
            else => "",
        };
    }
};

pub const Rows = [items.len]Row;

pub const Popup = struct {
    point: t.Point,
    options: Options,

    pub fn root(self: *const Popup, buffer: *Rows) List {
        return rootList(buffer, &self.options);
    }
};

pub const List = struct {
    o: *const Options,
    len: usize,
    rows: []const Row = &.{},
    kind: Kind = .none,

    pub fn children(self: List, kind: Kind) List {
        return .{
            .o = self.o,
            .kind = kind,
            .len = switch (kind) {
                .switch_ghost, .call_ghost => self.o.ghosts.len,
                .shell => self.o.shells.len,
                .balloon => self.o.balloons.len,
                .dress => self.o.dress.len,
                .shell_scale, .balloon_scale => scales.len,
                else => unreachable,
            },
        };
    }

    pub fn at(self: List, i: usize) Row {
        if (self.kind == .none) return self.rows[i];
        const o = self.o;
        var action = t.Control{ .kind = self.kind, .scope = o.scope };
        switch (self.kind) {
            .shell_scale, .balloon_scale => {
                action.number = scales[i];
                const current = if (self.kind == .shell_scale) o.shell_scale else o.balloon_scale;
                return .{ .action = action, .label = percentages[i], .checked = action.number == current };
            },
            .dress => {
                const dress = o.dress[i];
                action.number = dress.id;
                return .{ .action = action, .label = dress.name, .checked = dress.enabled };
            },
            else => {
                const pack, const current = switch (self.kind) {
                    .switch_ghost, .call_ghost => .{ o.ghosts[i], o.ghost },
                    .shell => .{ o.shells[i], o.shell },
                    .balloon => .{ o.balloons[i], o.balloon },
                    else => unreachable,
                };
                action.value = pack.path;
                const active = std.mem.eql(u8, pack.path, current.path);
                return .{
                    .action = action,
                    .label = if (pack.name.len != 0) pack.name else if (pack.folder.len != 0) pack.folder else pack.path,
                    .checked = active,
                    .enabled = !active or self.kind != .call_ghost,
                };
            },
        }
    }

    fn available(self: List) bool {
        if (self.kind == .call_ghost) {
            for (self.o.ghosts) |pack| if (!std.mem.eql(u8, pack.path, self.o.ghost.path)) return true;
            return false;
        }
        return self.len != 0;
    }
};

fn rootList(buffer: *Rows, o: *const Options) List {
    var list = List{ .o = o, .len = 0 };
    const scope = o.scope;
    if (std.mem.eql(u8, popup(o, scope, "visible"), "0")) return list;
    const mode = popup(o, scope, "type");
    const brief = if (mode.len == 0) scope != 0 else std.mem.eql(u8, mode, "1");
    var last: ?@FieldType(Item, "group") = null;
    for (items, 0..) |item, i| {
        if (brief and !item.brief) continue;
        if (item.kind == .settings and scope != 0) continue;
        if (std.mem.eql(u8, resource(o, resource_ids[5 + 2 * i]), "0")) continue;
        const override = resource(o, resource_ids[4 + 2 * i]);
        const cascade = switch (item.kind) {
            .switch_ghost, .call_ghost, .shell, .balloon, .dress, .shell_scale, .balloon_scale => true,
            else => false,
        };
        buffer[list.len] = .{
            .label = if (override.len != 0) override else lang.text(item.label),
            .action = .{ .kind = item.kind, .scope = scope },
            .enabled = !cascade or list.children(item.kind).available(),
            .checked = item.kind == .topmost and o.topmost,
            .cascade = cascade,
            .divider = last != null and last != item.group,
        };
        last = item.group;
        list.len += 1;
    }
    list.rows = buffer[0..list.len];
    return list;
}

const test_packs = [_]t.Pack{
    .{ .name = "Current", .path = "/ghost/current" },
    .{ .name = "Other", .path = "/ghost/other" },
};
const test_options = Options{
    .scope = 0,
    .ghost = test_packs[0],
    .shell = .{ .name = "Master", .path = "/shell/master" },
    .balloon = .{ .name = "Default", .path = "/balloon/default" },
    .ghosts = &test_packs,
    .shells = &.{},
    .balloons = &.{},
    .dress = &.{},
    .resources = &.{},
    .shell_scale = 100,
    .balloon_scale = 100,
    .topmost = false,
};

fn find(list: List, kind: Kind) ?Row {
    for (list.rows) |row| if (row.action.kind == kind) return row;
    return null;
}

test "native menu honors Ghost captions and hidden actions without exposing settings on a secondary scope" {
    var rows: Rows = undefined;
    var model = Popup{ .point = .{}, .options = test_options };
    model.options.resources = &.{
        .{ .id = "ghostinstallbutton.caption", .value = "Add package (&A)" },
        .{ .id = "quitbutton.visible", .value = "0" },
        .{ .id = "kero.popupmenu.type", .value = "0" },
    };
    const main = model.root(&rows);
    try std.testing.expectEqualStrings("Add package (&A)", find(main, .install).?.label);
    try std.testing.expect(find(main, .settings) != null);
    try std.testing.expect(find(main, .quit) == null);
    model.options.scope = 1;
    const partner = model.root(&rows);
    try std.testing.expect(find(partner, .settings) == null);
    try std.testing.expect(find(partner, .install) != null);
    model.options.resources = &.{.{ .id = "kero.popupmenu.visible", .value = "0" }};
    try std.testing.expectEqual(0, model.root(&rows).len);
}

test "native submenus retain paths, marks and disabled states rather than acting on display indices" {
    var rows: Rows = undefined;
    var o = test_options;
    const main = rootList(&rows, &o);
    try std.testing.expect(!find(main, .shell).?.enabled);
    const calls = main.children(.call_ghost);
    try std.testing.expect(calls.at(0).checked and !calls.at(0).enabled);
    try std.testing.expectEqualStrings("/ghost/other", calls.at(1).action.value);
    try std.testing.expect(main.children(.switch_ghost).at(0).enabled);
    o.ghosts = test_packs[0..1];
    try std.testing.expect(!find(rootList(&rows, &o), .call_ghost).?.enabled);

    o.scope = 4;
    var choices: [40]Dress = undefined;
    for (&choices, 0..) |*choice, i| choice.* = .{ .id = @intCast(i + 100), .name = "Coat", .enabled = i == 39 };
    o.dress = &choices;
    const brief = rootList(&rows, &o);
    try std.testing.expect(find(brief, .install) == null);
    const last = brief.children(.dress).at(39);
    try std.testing.expect(last.checked);
    try std.testing.expectEqual(4, last.action.scope);
    try std.testing.expectEqual(139, last.action.number);
}
