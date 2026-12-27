//! Platform-neutral popup model. Native menus own navigation, placement and
//! painting. A backend retaining an action after the next frame must copy it.
const std = @import("std");
const t = @import("live_types.zig");
const lang = @import("i18n.zig");
const Kind = @FieldType(t.Control, "kind");

pub const Dress = @import("wardrobe.zig").Entry;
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
    io: std.Io,
    skin_master: ?t.Bytes = null,
    shell_scale: u32,
    balloon_scale: u32,
    topmost: bool,
    dialogue_mode: @import("dialogue_mode.zig").Mode = .normal,
};

const Button = struct { caption: t.Bytes, visible: t.Bytes };

fn button(comptime id: t.Bytes) Button {
    return .{ .caption = id ++ ".caption", .visible = id ++ ".visible" };
}

const Item = struct {
    kind: Kind = .none,
    value: t.Bytes = "",
    id: Button,
    label: lang.Key,
    group: enum { install, tools, packages, exit } = .tools,
    brief: bool = false,
    children: []const Item = &.{},
};

const items = [_]Item{
    .{ .kind = .install, .id = button("ghostinstallbutton"), .label = .menu_install, .group = .install },
    .{ .kind = .shell_scale, .id = button("shellscalerootbutton"), .label = .menu_shell_size },
    .{ .kind = .balloon_scale, .id = button("balloonscalerootbutton"), .label = .menu_balloon_size },
    .{ .id = button("utilityrootbutton"), .label = .menu_functions, .children = &.{
        .{ .kind = .explorer, .value = "calendar", .id = button("calendarbutton"), .label = .menu_calendar },
        .{ .kind = .explorer, .id = button("ghostexplorerbutton"), .label = .menu_explorer },
        .{ .kind = .communicate, .id = button("communicatebutton"), .label = .menu_talk },
        .{ .kind = .hide_balloon, .id = button("closeballoonbutton"), .label = .menu_hide },
        .{ .kind = .reset, .id = button("switchmovetodefaultpositionbutton"), .label = .menu_reset },
    } },
    .{ .id = button("configurationrootbutton"), .label = .menu_settings, .children = &.{
        .{ .kind = .settings, .id = button("configurationbutton"), .label = .menu_preferences },
        .{ .kind = .ghost_options, .id = button("ghostconfigurationbutton"), .label = .menu_ghost_preferences },
        .{ .kind = .topmost, .id = button("alwaysstayontopbutton"), .label = .menu_topmost },
    } },
    .{ .kind = .switch_ghost, .id = button("ghostrootbutton"), .label = .menu_switch, .group = .packages },
    .{ .kind = .call_ghost, .id = button("callghostrootbutton"), .label = .menu_call, .group = .packages },
    .{ .kind = .shell, .id = button("shellrootbutton"), .label = .menu_shell, .group = .packages },
    .{ .kind = .dress, .id = button("dressuprootbutton"), .label = .menu_dress, .group = .packages, .brief = true },
    .{ .kind = .balloon, .id = button("balloonrootbutton"), .label = .menu_balloon, .group = .packages },
    .{ .kind = .close, .id = button("closebutton"), .label = .menu_close, .group = .exit, .brief = true },
    .{ .kind = .quit, .id = button("quitbutton"), .label = .menu_quit, .group = .exit, .brief = true },
};

fn buttonIds(comptime entries: []const Item) []const t.Bytes {
    comptime var ids: []const t.Bytes = &.{};
    inline for (entries) |item| {
        ids = ids ++ [_]t.Bytes{ item.id.caption, item.id.visible } ++ buttonIds(item.children);
    }
    return ids;
}

const button_ids = buttonIds(&items);
pub const resource_ids: []const t.Bytes = &[_]t.Bytes{
    "sakura.popupmenu.visible",   "kero.popupmenu.visible", "sakura.popupmenu.type", "kero.popupmenu.type",
    "leavepassivebutton.caption",
} ++ button_ids ++ @import("menu/skin.zig").resource_ids;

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
    submenu: ?List = null,
    mnemonic: bool = false,
    divider: bool = false,

    pub fn checkable(self: Row) bool {
        return self.checked or self.action.kind == .topmost or (self.action.kind == .dress and self.submenu == null);
    }

    pub fn hint(self: Row) t.Bytes {
        return switch (self.action.kind) {
            .settings => "Ctrl+,",
            .explorer => if (std.mem.eql(u8, self.action.value, "calendar")) "Ctrl+D" else "Ctrl+E",
            .close => "Ctrl+W",
            .quit => "Ctrl+Q",
            .force_quit => "Ctrl+Shift+Q",
            else => "",
        };
    }
};

// One row per caption/visible pair and two host-owned escape actions.
pub const Rows = [button_ids.len / 2 + 2]Row;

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

    fn choices(o: *const Options, kind: Kind) ?List {
        const len = switch (kind) {
            .switch_ghost, .call_ghost => o.ghosts.len,
            .shell => o.shells.len,
            .balloon => o.balloons.len,
            .dress => o.dress.len,
            .shell_scale, .balloon_scale => scales.len,
            else => return null,
        };
        return .{ .o = o, .kind = kind, .len = len };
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
                if (self.kind == .switch_ghost) action.menu_scope = menuScope(o);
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

fn menuScope(o: *const Options) ?u32 {
    const mode = popup(o, o.scope, "type");
    if (std.mem.eql(u8, mode, "0")) return 0;
    if (std.mem.eql(u8, mode, "1")) return 1;
    return null;
}

fn rootList(buffer: *Rows, o: *const Options) List {
    // Neither a short partner menu nor Ghost visibility resources may
    // remove the user's way out of a restricted dialogue.
    var n: usize = 0;
    if (o.dialogue_mode != .normal) {
        const caption = resource(o, "leavepassivebutton.caption");
        buffer[n] = .{
            .action = .{ .kind = .leave_dialogue, .scope = o.scope },
            .label = if (caption.len == 0) lang.text(.menu_leave_dialogue) else caption,
            .mnemonic = true,
        };
        n += 1;
        if (o.dialogue_mode == .passive) {
            buffer[n] = .{ .action = .{ .kind = .force_quit, .scope = o.scope }, .label = lang.text(.menu_force_quit) };
            n += 1;
        }
    }
    if (!std.mem.eql(u8, popup(o, o.scope, "visible"), "0")) {
        const mode = popup(o, o.scope, "type");
        const brief = if (mode.len == 0) o.scope != 0 else std.mem.eql(u8, mode, "1");
        var space: []Row = buffer[n..];
        const commands = commandList(&space, o, &items, brief);
        if (n != 0 and commands.len != 0) buffer[n].divider = true;
        n += commands.len;
    }
    return .{ .o = o, .len = n, .rows = buffer[0..n] };
}

fn commandList(space: *[]Row, o: *const Options, entries: []const Item, brief: bool) List {
    // Reserve a contiguous block before building any submenus in the same buffer.
    const buffer = space.*[0..entries.len];
    space.* = space.*[entries.len..];
    var len: usize = 0;
    var last: ?@FieldType(Item, "group") = null;
    for (entries) |item| {
        if (brief and !item.brief) continue;
        if (!o.dialogue_mode.allowsUser(item.kind)) continue;
        if ((item.kind == .settings or item.kind == .ghost_options) and o.scope != 0) continue;
        if (std.mem.eql(u8, resource(o, item.id.visible), "0")) continue;
        const submenu = if (item.children.len != 0)
            commandList(space, o, item.children, false)
        else
            List.choices(o, item.kind);
        if (submenu) |sub| if (sub.len == 0) continue;
        const override = resource(o, item.id.caption);
        buffer[len] = .{
            .label = if (override.len != 0) override else lang.text(item.label),
            .action = .{ .kind = item.kind, .scope = o.scope, .value = item.value, .menu_scope = if (item.kind == .close or item.kind == .quit) menuScope(o) else null },
            .enabled = if (submenu) |sub| sub.available() else true,
            .checked = item.kind == .topmost and o.topmost,
            .submenu = submenu,
            .mnemonic = true,
            .divider = last != null and last != item.group,
        };
        last = item.group;
        len += 1;
    }
    return .{ .o = o, .len = len, .rows = buffer[0..len] };
}

const test_packs = [_]t.Pack{
    .{ .name = "Current", .path = "/ghost/current" },
    .{ .name = "Other", .path = "/ghost/other" },
};
const test_options = Options{
    .io = std.testing.io,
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

fn byLabel(list: List, label: t.Bytes) ?Row {
    for (list.rows) |row| if (std.mem.eql(u8, row.label, label)) return row;
    return null;
}

test "dialogue modes keep an escape even on a hidden partner menu and limit user commands" {
    var rows: Rows = undefined;
    var o = test_options;
    o.dialogue_mode = .passive;
    const passive = rootList(&rows, &o);
    try std.testing.expect(find(passive, .switch_ghost) == null and find(passive, .install) == null);
    try std.testing.expect(find(passive, .quit) == null and find(passive, .close) == null);
    const tools = byLabel(passive, lang.text(.menu_functions)).?.submenu.?;
    try std.testing.expect(find(tools, .communicate) != null and find(tools, .hide_balloon) == null);
    o.dialogue_mode = .induction;
    const induction = rootList(&rows, &o);
    try std.testing.expect(find(induction, .switch_ghost) == null and find(induction, .close) != null);
    try std.testing.expect(find(induction, .quit) != null);
    o.dialogue_mode = .passive;
    o.scope = 1;
    o.resources = &.{
        .{ .id = "kero.popupmenu.visible", .value = "0" },
        .{ .id = "leavepassivebutton.visible", .value = "0" },
        .{ .id = "leavepassivebutton.caption", .value = "Unlimit" },
    };
    const hidden = rootList(&rows, &o);
    try std.testing.expectEqualStrings("Unlimit", find(hidden, .leave_dialogue).?.label);
    try std.testing.expectEqualStrings("Ctrl+Shift+Q", find(hidden, .force_quit).?.hint());
    o.dialogue_mode = .normal;
    try std.testing.expectEqual(0, rootList(&rows, &o).len);
}

test "native menu keeps Ghost mnemonics on command submenus but not on package names" {
    var rows: Rows = undefined;
    var model = Popup{ .point = .{}, .options = test_options };
    model.options.resources = &.{
        .{ .id = "ghostinstallbutton.caption", .value = "Add package (&A)" },
        .{ .id = "utilityrootbutton.caption", .value = "&Utilities" },
        .{ .id = "communicatebutton.caption", .value = "&Talk" },
        .{ .id = "closeballoonbutton.visible", .value = "0" },
        .{ .id = "configurationrootbutton.caption", .value = "Optio&ns" },
        .{ .id = "configurationbutton.caption", .value = "&Preferences" },
        .{ .id = "quitbutton.visible", .value = "0" },
    };
    model.options.ghosts = &.{.{ .name = "A_B (&P)", .path = "/ghost/a" }};
    model.options.topmost = true;
    const main = model.root(&rows);
    try std.testing.expectEqualStrings("Add package (&A)", main.at(0).label);
    try std.testing.expect(find(main, .quit) == null);
    try std.testing.expect(find(main, .settings) == null);
    const functions = byLabel(main, "&Utilities").?.submenu.?;
    try std.testing.expectEqualStrings("&Talk", find(functions, .communicate).?.label);
    try std.testing.expect(find(functions, .hide_balloon) == null);
    try std.testing.expect(find(functions, .reset) != null);
    const parent = byLabel(main, "Optio&ns").?;
    try std.testing.expect(parent.mnemonic and parent.hint().len == 0);
    const prefs = parent.submenu.?.at(0);
    try std.testing.expect(prefs.action.kind == .settings and prefs.mnemonic);
    try std.testing.expectEqualStrings("&Preferences", prefs.label);
    try std.testing.expectEqualStrings("Ctrl+,", prefs.hint());
    try std.testing.expect(find(parent.submenu.?, .topmost).?.checked);
    const ghost = find(main, .switch_ghost).?.submenu.?.at(0);
    try std.testing.expect(!ghost.mnemonic);
    try std.testing.expectEqualStrings("A_B (&P)", ghost.label);
}

test "partner menu keeps non-settings commands only when full and respects popup visibility" {
    var rows: Rows = undefined;
    var model = Popup{ .point = .{}, .options = test_options };
    model.options.scope = 1;
    const brief = model.root(&rows);
    try std.testing.expect(find(brief, .close) != null and find(brief, .quit) != null);
    try std.testing.expect(find(brief, .install) == null);
    try std.testing.expect(byLabel(brief, lang.text(.menu_settings)) == null);
    try std.testing.expect(byLabel(brief, lang.text(.menu_functions)) == null);
    model.options.resources = &.{.{ .id = "kero.popupmenu.type", .value = "0" }};
    const partner = model.root(&rows);
    try std.testing.expect(find(partner, .settings) == null);
    try std.testing.expect(find(partner, .install) != null);
    const exit = find(partner, .close).?.action;
    try std.testing.expectEqual(0, exit.menu_scope.?);
    try std.testing.expectEqual(1, exit.scope);
    const options = byLabel(partner, lang.text(.menu_settings)).?.submenu.?;
    try std.testing.expect(find(options, .settings) == null);
    try std.testing.expectEqual(1, find(options, .topmost).?.action.scope);
    const functions = byLabel(partner, lang.text(.menu_functions)).?.submenu.?;
    try std.testing.expectEqual(1, find(functions, .communicate).?.action.scope);
    model.options.resources = &.{.{ .id = "kero.popupmenu.visible", .value = "0" }};
    try std.testing.expectEqual(0, model.root(&rows).len);
}

test "Functions opens Explorer and Calendar for the invoking character even with custom captions" {
    var rows: Rows = undefined;
    var o = test_options;
    o.scope = 4;
    o.resources = &.{
        .{ .id = "char4.popupmenu.type", .value = "0" },
        .{ .id = "ghostexplorerbutton.caption", .value = "Browse" },
        .{ .id = "calendarbutton.caption", .value = "Schedule" },
    };
    const functions = byLabel(rootList(&rows, &o), lang.text(.menu_functions)).?.submenu.?;
    const explorer = byLabel(functions, "Browse") orelse return error.MissingExplorer;
    const calendar = byLabel(functions, "Schedule") orelse return error.MissingCalendar;
    try std.testing.expectEqualStrings("Ctrl+E", explorer.hint());
    try std.testing.expectEqualStrings("Ctrl+D", calendar.hint());
    try std.testing.expectEqualDeep(t.Control{ .kind = .explorer, .scope = 4 }, explorer.action);
    try std.testing.expectEqualDeep(t.Control{ .kind = .explorer, .scope = 4, .value = "calendar" }, calendar.action);
}

test "hidden parents suppress their commands and hidden children never leave empty cascades" {
    var rows: Rows = undefined;
    var o = test_options;
    o.resources = &.{
        .{ .id = "configurationrootbutton.visible", .value = "0" },
        .{ .id = "utilityrootbutton.visible", .value = "0" },
    };
    const hidden = rootList(&rows, &o);
    try std.testing.expect(byLabel(hidden, lang.text(.menu_settings)) == null);
    try std.testing.expect(byLabel(hidden, lang.text(.menu_functions)) == null);
    try std.testing.expect(find(hidden, .topmost) == null);
    try std.testing.expect(find(hidden, .reset) == null);

    o.resources = &.{
        .{ .id = "configurationbutton.visible", .value = "0" },
        .{ .id = "communicatebutton.visible", .value = "0" },
        .{ .id = "ghostexplorerbutton.visible", .value = "0" },
        .{ .id = "calendarbutton.visible", .value = "0" },
        .{ .id = "closeballoonbutton.visible", .value = "0" },
        .{ .id = "switchmovetodefaultpositionbutton.visible", .value = "0" },
    };
    const partial = rootList(&rows, &o);
    try std.testing.expect(byLabel(partial, lang.text(.menu_functions)) == null);
    const options = byLabel(partial, lang.text(.menu_settings)).?.submenu.?;
    try std.testing.expect(find(options, .settings) == null);
    try std.testing.expect(find(options, .topmost) != null);

    o.scope = 3;
    o.resources = &.{
        .{ .id = "char3.popupmenu.type", .value = "0" },
        .{ .id = "alwaysstayontopbutton.visible", .value = "0" },
    };
    const partner = rootList(&rows, &o);
    try std.testing.expect(byLabel(partner, lang.text(.menu_settings)) == null);
    try std.testing.expect(byLabel(partner, lang.text(.menu_functions)) != null);
}

test "native submenus retain paths, marks and disabled states rather than acting on display indices" {
    var rows: Rows = undefined;
    var o = test_options;
    const main = rootList(&rows, &o);
    try std.testing.expect(find(main, .shell) == null);
    const calls = find(main, .call_ghost).?.submenu.?;
    try std.testing.expect(calls.at(0).checked and !calls.at(0).enabled);
    try std.testing.expectEqualStrings("/ghost/other", calls.at(1).action.value);
    try std.testing.expect(find(main, .switch_ghost).?.submenu.?.at(0).enabled);
    o.ghosts = test_packs[0..1];
    try std.testing.expect(!find(rootList(&rows, &o), .call_ghost).?.enabled);

    o.scope = 4;
    var choices: [40]Dress = undefined;
    for (&choices, 0..) |*choice, i| choice.* = .{ .id = @intCast(i + 100), .name = "Coat", .enabled = i == 39 };
    o.dress = &choices;
    const brief = rootList(&rows, &o);
    try std.testing.expect(find(brief, .install) == null);
    const last = find(brief, .dress).?.submenu.?.at(39);
    try std.testing.expect(last.checked and !last.mnemonic);
    try std.testing.expectEqual(4, last.action.scope);
    try std.testing.expectEqual(139, last.action.number);
}
