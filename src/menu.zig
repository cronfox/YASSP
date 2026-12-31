//! Platform-neutral popup model. Native menus own navigation, placement and
//! painting. A backend retaining an action after the next frame must copy it.
const std = @import("std");
const t = @import("live_types.zig");
const lang = @import("i18n.zig");
const Fallback = @import("charset.zig").Fallback;
const Kind = @FieldType(t.Control, "kind");
const site_list = @import("menu/sites.zig");
const Bytes = t.Bytes;
const eq = std.mem.eql;
const history = @import("app/history.zig");
const library = @import("library.zig");

/// Snapshot only installed entries. Never open a history path as a directory
/// or substitute a similarly named package when a stale row disappears.
pub const Recent = struct {
    ghost: []const Entry = &.{},
    balloon: []const Entry = &.{},
    headline: []const Entry = &.{},
    plugin: []const Entry = &.{},

    const Entry = struct { path: t.Bytes, key: t.RecentKey, label: t.Bytes };

    pub fn init(io: std.Io, a: std.mem.Allocator, base: t.Bytes, used: history.View, info: t.Identity) !Recent {
        return .{
            .ghost = try select(io, a, base, used.ghost, info.installed, false),
            .balloon = try select(io, a, base, used.balloon, info.balloons, false),
            .headline = try select(io, a, base, used.headline, info.headlines, false),
            .plugin = try select(io, a, base, used.plugin, info.plugins, true),
        };
    }

    fn select(io: std.Io, a: std.mem.Allocator, base: t.Bytes, used: []const history.Entry, packs: []const t.Pack, plugin: bool) ![]const Entry {
        if (packs.len == 0 or used.len == 0) return &.{};
        var entries: std.ArrayList(Entry) = .empty;
        var seen: std.StringHashMapUnmanaged(void) = .empty;
        defer seen.deinit(a);
        var names: std.StringHashMapUnmanaged(bool) = .empty;
        defer names.deinit(a);
        for (used) |row| {
            if (!std.fs.path.isAbsolute(row.pack.path)) continue;
            const pack = library.match(packs, row.pack.path) orelse continue;
            if (plugin and !std.mem.eql(u8, pack.plugin_id, row.id)) continue;
            if ((try seen.getOrPut(a, pack.path)).found_existing) continue;
            const key = t.RecentKey.capture(io, pack) orelse continue;
            if (plugin) {
                const permission = @import("explorer/live.zig").pluginSettings(io, a, base, pack.path) catch continue;
                if (!permission.enabled) continue;
            }
            const name = try names.getOrPut(a, pack.name);
            name.value_ptr.* = name.found_existing;
            const owned = try key.copy(a);
            try entries.append(a, .{ .path = try a.dupe(u8, pack.path), .key = owned, .label = owned.name });
        }
        for (entries.items) |*entry| {
            if (names.get(entry.label).?) entry.label = try a.print("{s} ({s})", .{ entry.label, entry.path });
        }
        return entries.items;
    }
};

pub const Dress = @import("stage/wardrobe.zig").Entry;
pub const Options = struct {
    scope: u32,
    ghost: t.Pack,
    shell: t.Pack,
    shell_revision: u64 = 0,
    balloon: t.Pack,
    ghosts: []const t.Pack,
    shells: []const t.Pack,
    balloons: []const t.Pack,
    recent: Recent = .{},
    dress: []const Dress,
    mail: @import("session/biff.zig").Aliases = .{},
    resources: []const t.Resource,
    io: std.Io,
    language: lang.Code = .{},
    languages: []const lang.Choice = &.{},
    encoding: ?Fallback = .automatic,
    skin_master: ?t.Bytes = null,
    popup_serial: u64 = 0,
    diagnostics_available: bool = false,
    script_log_available: bool = false,
    runtime_log_available: bool = false,
    direct_enabled: bool = false,
    temporary: bool = false,
    shell_scale: u32,
    balloon_scale: u32,
    topmost: bool,
    dialogue_mode: @import("session/dialogue_mode.zig").Mode = .normal,
    talk: t.TalkOptions = .{},
    drag: t.DragPolicy = .{},
    quiet: bool = false,
    can_minimize: bool = false,
    developer: bool = false,
    render_policy: @import("surface/model.zig").RenderPolicy = .{},
    talk_window: t.TalkWindow = .{},
    manager_proxy: ?bool = null,
};

const Button = struct { caption: t.Bytes, visible: t.Bytes };

fn button(comptime id: t.Bytes) Button {
    return .{ .caption = id ++ ".caption", .visible = id ++ ".visible" };
}

const Item = struct {
    kind: Kind = .none,
    value: t.Bytes = "",
    movement: t.Movement = .ghost,
    graph: ?t.GraphAction = null,
    id: ?Button,
    label: lang.Key,
    group: enum { install, sites, tools, packages, information, exit, after_talk } = .tools,
    legacy_caption: Bytes = "",
    opt_in: bool = false,
    brief: bool = false,
    recent: ?history.Kind = null,
    children: []const Item = &.{},
};

const items = [_]Item{
    .{ .kind = .install, .id = button("ghostinstallbutton"), .label = .menu_install, .group = .install },
    .{ .kind = .explorer, .value = "check_update", .id = button("updatebutton"), .legacy_caption = "updatebuttoncaption", .label = .menu_update, .group = .install, .opt_in = true },
    .{ .kind = .package_readme, .id = button("readmebutton"), .legacy_caption = "readmebuttoncaption", .label = .menu_readme, .group = .install, .opt_in = true },
    .{ .kind = .portal, .id = button("portalrootbutton"), .legacy_caption = "sakura.portalbuttoncaption", .label = .menu_portal, .group = .sites, .brief = true },
    .{ .kind = .recommend, .id = button("recommendrootbutton"), .label = .menu_recommend, .group = .sites, .brief = true },
    .{ .kind = .check_biff, .id = button("biffbutton"), .label = .menu_biff, .children = &.{
        .{ .kind = .check_biff, .id = button("biffallbutton"), .label = .menu_biff_all },
    } },
    .{ .kind = .shell_scale, .id = button("shellscalerootbutton"), .label = .menu_shell_size },
    .{ .kind = .balloon_scale, .id = button("balloonscalerootbutton"), .label = .menu_balloon_size },
    .{ .id = button("utilityrootbutton"), .label = .menu_functions, .children = &.{
        .{ .kind = .explorer, .value = "calendar", .id = button("calendarbutton"), .label = .menu_calendar },
        .{ .kind = .query_sntp, .id = button("sntpbutton"), .label = .menu_sntp },
        .{ .kind = .explorer, .id = button("ghostexplorerbutton"), .label = .menu_explorer },
        .{ .kind = .request_upgrade, .id = button("updateplatformbutton"), .label = .menu_update_platform, .opt_in = true },
        .{ .kind = .explorer, .value = "headline", .id = button("headlinesenserootbutton"), .label = .ex_headline, .opt_in = true },
        .{ .kind = .explorer, .value = "plugin", .id = button("pluginrootbutton"), .label = .ex_plugin, .opt_in = true },
        .{ .kind = .communicate, .id = button("communicatebutton"), .label = .menu_talk },
        .{ .kind = .address_bar, .id = button("addressbarbutton"), .label = .menu_address_bar },
        .{ .kind = .purge_ghost_cache, .id = button("purgeghostcachebutton"), .label = .menu_purge_ghost_cache },
        .{ .kind = .reload_info, .id = button("reloadinfobutton"), .label = .menu_reload_info },
        .{ .kind = .open_inspector, .value = "runtime_log", .id = null, .label = .runtime_log },
        .{ .kind = .voice_synthesis, .id = button("texttospeechbutton"), .label = .menu_voice_synthesis },
        .{ .kind = .voice_recognition, .id = button("dictationbutton"), .label = .menu_voice_recognition },
        .{ .kind = .messenger, .id = button("messengerbutton"), .label = .menu_messenger },
        .{ .kind = .update_fmo, .id = button("updatefmobutton"), .label = .menu_update_fmo },
        .{ .kind = .hide_balloon, .id = button("closeballoonbutton"), .label = .menu_hide },
        .{ .kind = .reset, .id = button("switchmovetodefaultpositionbutton"), .label = .menu_reset },
        .{ .kind = .reset, .value = "balloon", .id = button("resetballoonpositionbutton"), .label = .menu_reset_balloon, .opt_in = true },
        .{ .kind = .reload, .id = button("switchreloadbutton"), .label = .menu_reload, .opt_in = true },
        .{ .kind = .keep_temporary, .id = button("switchreloadtempghostbutton"), .label = .menu_keep_temporary },
    } },
    .{ .id = button("configurationrootbutton"), .label = .menu_settings, .children = &.{
        .{ .kind = .settings, .id = button("configurationbutton"), .label = .menu_preferences },
        .{ .kind = .ghost_options, .id = button("ghostconfigurationbutton"), .label = .menu_ghost_preferences },
        .{ .kind = .charset, .id = button("charsetbutton"), .label = .menu_charset },
        .{ .kind = .topmost, .id = button("alwaysstayontopbutton"), .label = .menu_topmost },
        .{ .kind = .talk_ghost, .id = button("switchtalkghostbutton"), .label = .menu_talk_ghost },
        .{ .kind = .compatible_mode, .id = button("switchcompatiblemodebutton"), .label = .menu_compatible_mode },
        .{ .id = button("activaterootbutton"), .label = .menu_foreground, .children = &.{
            .{ .kind = .talk_window, .value = "always", .id = button("switchactivatewhentalkbutton"), .label = .menu_raise_talk },
            .{ .kind = .talk_window, .value = "except_updates", .id = button("switchactivatewhentalkexceptupdatebutton"), .label = .menu_raise_except_updates },
            .{ .kind = .talk_window, .value = "never", .id = button("switchdontactivatebutton"), .label = .menu_raise_never },
            .{ .kind = .talk_window, .value = "lower", .id = button("switchdeactivatebutton"), .label = .menu_lower_after_talk, .group = .after_talk },
        } },
        .{ .id = button("alignrootbutton"), .label = .menu_movement, .children = &.{
            .{ .kind = .shell_movement, .movement = .free, .id = button("switchforcealignfreebutton"), .label = .menu_movement_free },
            .{ .kind = .shell_movement, .movement = .ghost, .id = button("switchdontforcealignbutton"), .label = .menu_movement_ghost },
            .{ .kind = .shell_movement, .movement = .limited, .id = button("switchforcealignlimitbutton"), .label = .menu_movement_limited },
        } },
        .{ .kind = .balloon_correction, .id = button("enableballoonmovebutton"), .label = .menu_balloon_correction },
        .{ .kind = .quiet, .id = button("switchquietbutton"), .label = .menu_quiet },
        .{ .kind = .ignore_seriko_move, .id = button("switchignoreserikomovebutton"), .label = .menu_ignore_seriko_move },
        .{ .kind = .defined_only, .id = button("definedsurfaceonlybutton"), .label = .menu_defined_only },
        .{ .kind = .ghost_options, .value = "reset_display", .id = button("resettodefaultbutton"), .label = .menu_reset_display },
        .{ .kind = .manager_proxy, .id = button("switchproxybutton"), .label = .menu_manager_proxy },
    } },
    .{ .kind = .switch_ghost, .id = button("ghostrootbutton"), .label = .menu_switch, .group = .packages },
    .{ .kind = .call_ghost, .id = button("callghostrootbutton"), .label = .menu_call, .group = .packages },
    .{ .kind = .shell, .id = button("shellrootbutton"), .label = .menu_shell, .group = .packages },
    .{ .kind = .dress, .id = button("dressuprootbutton"), .label = .menu_dress, .group = .packages, .brief = true },
    .{ .kind = .balloon, .id = button("balloonrootbutton"), .label = .menu_balloon, .group = .packages },
    .{ .id = button("historyrootbutton"), .label = .menu_recent, .group = .packages, .children = &.{
        .{ .kind = .switch_ghost, .recent = .ghost, .id = button("ghosthistorybutton"), .label = .menu_switch },
        .{ .kind = .call_ghost, .recent = .ghost, .id = button("callghosthistorybutton"), .label = .menu_call },
        .{ .kind = .balloon, .recent = .balloon, .id = button("balloonhistorybutton"), .label = .menu_balloon },
        .{ .kind = .recent_headline, .recent = .headline, .id = button("headlinesensehistorybutton"), .label = .ex_headline },
        .{ .kind = .recent_plugin, .recent = .plugin, .id = button("pluginhistorybutton"), .label = .ex_plugin },
    } },
    .{ .id = button("inforootbutton"), .label = .menu_information, .group = .information, .children = &.{
        .{ .kind = .about, .id = button("firststaffbutton"), .label = .about_heading },
        .{ .kind = .package_readme, .value = "balloon", .id = null, .label = .menu_balloon_readme },
        .{ .kind = .ghost_terms, .id = button("termsbutton"), .label = .ghost_terms_title },
        .{ .kind = .settings_help, .id = button("helpbutton"), .label = .help },
        .{ .kind = .statistics, .graph = .ai, .id = button("aistatebutton"), .label = .graph_ai },
        .{ .kind = .statistics, .graph = .ghost, .id = button("rateofusebutton"), .label = .graph_ghost },
        .{ .kind = .open_inspector, .value = "scriptlog", .id = button("scriptlogbutton"), .label = .inspector_scripts },
        .{ .kind = .system_info, .id = button("systeminfobutton"), .label = .system_info },
    } },
    .{ .kind = .language, .id = null, .label = .language, .group = .exit },
    .{ .kind = .vanish_ghost, .id = button("vanishbutton"), .legacy_caption = "vanishbuttoncaption", .label = .menu_vanish, .group = .exit },
    .{ .kind = .window_state, .value = "minimize", .id = button("hidebutton"), .label = .menu_minimize, .group = .exit },
    .{ .kind = .close, .id = button("closebutton"), .label = .menu_close, .group = .exit, .brief = true },
    .{ .kind = .quit, .id = button("quitbutton"), .label = .menu_quit, .group = .exit, .brief = true },
};

fn buttonIds(comptime entries: []const Item) []const t.Bytes {
    comptime var ids: []const t.Bytes = &.{};
    inline for (entries) |item| {
        if (item.id) |id| ids = ids ++ [_]t.Bytes{ id.caption, id.visible };
        ids = ids ++ buttonIds(item.children);
    }
    return ids;
}

const other_scale = button("shellscaleotherbutton");
const button_ids = buttonIds(&items);
const resource_ids = button_ids ++ @import("menu/skin.zig").resource_ids ++ [_]Bytes{
    other_scale.caption,   other_scale.visible,
    "updatebuttoncaption", "readmebuttoncaption",
    "vanishbuttoncaption", "vanishbuttonvisible",
};

fn resource(resources: []const t.Resource, id: Bytes) Bytes {
    for (resources) |r| {
        if (std.ascii.eqlIgnoreCase(id, r.id)) return std.mem.trim(u8, r.value, " \t\r\n");
    }
    return "";
}

fn scopedId(buf: *[64]u8, scope: u32, suffix: Bytes) Bytes {
    return switch (scope) {
        0 => std.fmt.bufPrint(buf, "sakura.{s}", .{suffix}) catch unreachable,
        1 => std.fmt.bufPrint(buf, "kero.{s}", .{suffix}) catch unreachable,
        else => std.fmt.bufPrint(buf, "char{d}.{s}", .{ scope, suffix }) catch unreachable,
    };
}

fn scoped(resources: []const t.Resource, scope: u32, suffix: Bytes) Bytes {
    var buf: [64]u8 = undefined;
    return resource(resources, scopedId(&buf, scope, suffix));
}

fn abbreviated(resources: []const t.Resource, scope: u32) bool {
    const mode = scoped(resources, scope, "popupmenu.type");
    if (eq(u8, mode, "0")) return false;
    if (eq(u8, mode, "1")) return true;
    return scope != 0;
}

// Only issue a one-shot clock choice for a full popup that offers it.
pub fn offersClock(resources: []const t.Resource, scope: u32) bool {
    return !abbreviated(resources, scope) and !eq(u8, scoped(resources, scope, "popupmenu.visible"), "0") and
        !eq(u8, resource(resources, "utilityrootbutton.visible"), "0") and !eq(u8, resource(resources, "sntpbutton.visible"), "0");
}

pub fn dressScope(resources: []const t.Resource, scope: u32) u32 {
    if (eq(u8, scoped(resources, scope, "popupmenu.applybindtoself"), "0"))
        return @intFromBool(abbreviated(resources, scope));
    return scope;
}

const Query = struct {
    a: std.mem.Allocator,
    dispatcher: t.Dispatcher,
    scratch: std.heap.ArenaAllocator,
    rows: std.ArrayList(t.Resource) = .empty,

    fn fetch(self: *Query, id: Bytes, sites: bool) !void {
        // Invalid replies fail before the event byte counter can charge them.
        // Retain only accepted values; never borrow the next request's arena.
        defer _ = self.scratch.reset(.{ .retain_with_limit = 64 * 1024 });
        const answer = try self.dispatcher.send(self.scratch.allocator(), .{ .id = id });
        const value = answer.value orelse return;
        // Do not turn an externally supplied response into a local script.
        if (sites and answer.external) return;
        if (value.len == 0 or value.len > @as(usize, if (sites) site_list.max_bytes else 1024)) return;
        try self.rows.append(self.a, .{ .id = try self.a.dupe(u8, id), .value = try self.a.dupe(u8, value) });
    }
};

pub fn query(a: std.mem.Allocator, gpa: std.mem.Allocator, dispatcher: t.Dispatcher, scope: u32) ![]const t.Resource {
    var q = Query{ .a = a, .dispatcher = dispatcher, .scratch = .init(gpa) };
    defer q.scratch.deinit();
    var buf: [64]u8 = undefined;
    try q.fetch("leavepassivebutton.caption", false);
    try q.fetch(scopedId(&buf, scope, "popupmenu.visible"), false);
    if (eq(u8, scoped(q.rows.items, scope, "popupmenu.visible"), "0")) return q.rows.items;
    for ([_]Bytes{ "popupmenu.type", "popupmenu.applybindtoself", "recommendbuttoncaption" }) |key|
        try q.fetch(scopedId(&buf, scope, key), false);
    if (scope >= 2) for ([_]Bytes{ "recommendsites.caption", "recommendsites.visible" }) |key|
        try q.fetch(scopedId(&buf, scope, key), false);
    try q.fetch(scopedId(&buf, scope, "recommendsites"), true);
    if (scope == 0) {
        try q.fetch("sakura.portalbuttoncaption", false);
        try q.fetch("sakura.portalsites", true);
    }
    for (resource_ids) |id| try q.fetch(id, false);
    return q.rows.items;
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
    ghost_dir: t.Bytes = "",
    enabled: bool = true,
    checked: bool = false,
    submenu: ?List = null,
    mnemonic: bool = false,
    divider: bool = false,

    pub fn checkable(self: Row) bool {
        return switch (self.action.kind) {
            .topmost, .talk_window, .quiet, .defined_only, .ignore_seriko_move, .shell_movement, .balloon_correction, .voice_synthesis, .talk_ghost, .compatible_mode, .manager_proxy => true,
            .dress => self.submenu == null,
            else => self.checked,
        };
    }

    pub fn hint(self: Row) t.Bytes {
        return switch (self.action.kind) {
            .settings => "Ctrl+,",
            .open_inspector => if (eq(u8, self.action.value, "runtime_log")) "Ctrl+L" else "",
            .explorer => if (eq(u8, self.action.value, "calendar")) "Ctrl+D" else if (self.action.value.len == 0) "Ctrl+E" else "",
            .close => "Ctrl+W",
            .quit => "Ctrl+Q",
            .force_quit => "Ctrl+Shift+Q",
            else => "",
        };
    }
};

// Resource pairs, Language, runtime log, two escape actions and temporary status.
pub const Rows = struct {
    commands: [button_ids.len / 2 + 5]Row,
    portals: site_list.Entries,
    recommendations: site_list.Entries,
};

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
    sites: ?*const site_list.Entries = null,
    kind: Kind = .none,
    dress_scope: u32 = 0,
    recent: []const Recent.Entry = &.{},

    fn historyList(o: *const Options, kind: Kind, category: history.Kind) List {
        const entries = switch (category) {
            inline else => |tag| @field(o.recent, @tagName(tag)),
        };
        return .{ .o = o, .kind = kind, .len = entries.len, .recent = entries };
    }

    fn choices(o: *const Options, kind: Kind, storage: *Rows) ?List {
        const len = switch (kind) {
            .switch_ghost => o.ghosts.len,
            .call_ghost => o.ghosts.len + @as(usize, @intFromBool(o.ghosts.len != 0)),
            .keep_temporary => 1,
            .shell => o.shells.len,
            .balloon => o.balloons.len,
            .dress => return .{ .o = o, .kind = kind, .len = o.dress.len, .dress_scope = dressScope(o.resources, o.scope) },
            .portal, .recommend => {
                const entries = if (kind == .portal) &storage.portals else &storage.recommendations;
                const value = scoped(o.resources, o.scope, if (kind == .portal) "portalsites" else "recommendsites");
                return .{ .o = o, .kind = kind, .len = site_list.collect(entries, value), .sites = entries };
            },
            .language => o.languages.len + 1,
            .charset => if (o.encoding != null) std.enums.values(Fallback).len else 0,
            .shell_scale => scales.len + @as(usize, @intFromBool(!std.mem.eql(u8, resource(o.resources, other_scale.visible), "0"))),
            .balloon_scale => scales.len,
            else => return null,
        };
        return .{ .o = o, .kind = kind, .len = len };
    }

    pub fn at(self: List, i: usize) Row {
        if (i < self.rows.len) return self.rows[i];
        const o = self.o;
        var action = t.Control{ .kind = self.kind, .scope = o.scope };
        if (self.kind == .switch_ghost) action.menu_scope = menuScope(o);
        if (self.recent.len != 0) {
            const entry = self.recent[i];
            action.value = entry.path;
            action.recent = entry.key;
            const checked = switch (self.kind) {
                .switch_ghost, .call_ghost => library.samePath(entry.path, o.ghost.path),
                .balloon => library.samePath(entry.path, o.balloon.path),
                else => false,
            };
            return .{ .label = entry.label, .action = action, .ghost_dir = entry.key.ghost_dir, .checked = checked, .enabled = !checked or self.kind != .call_ghost };
        }
        if (self.kind == .call_ghost and i == o.ghosts.len) return .{
            .label = lang.text(.menu_call_temporary),
            .action = .{ .kind = .none },
            .divider = true,
            .submenu = .{ .o = o, .len = o.ghosts.len, .kind = .call_temporary },
        };
        if (self.kind == .call_temporary or self.kind == .keep_temporary) action.site_serial = o.popup_serial;
        switch (self.kind) {
            .keep_temporary => return .{ .label = lang.text(.menu_keep_temporary), .action = action },
            .check_biff => {
                action.number = o.mail.serial;
                action.value = o.mail.names[i - self.rows.len];
                return .{ .action = action, .label = action.value, .divider = i != 0 and i == self.rows.len };
            },
            .language => {
                const label = if (i == 0) lang.text(.automatic) else o.languages[i - 1].name;
                if (i != 0) action.value = o.languages[i - 1].code.slice();
                return .{ .action = action, .label = label, .checked = std.ascii.eqlIgnoreCase(action.value, o.language.slice()) };
            },
            .charset => {
                const encoding = std.enums.values(Fallback)[i];
                action.value = encoding.label();
                return .{ .action = action, .label = if (encoding == .automatic) lang.text(.automatic) else action.value, .checked = encoding == o.encoding };
            },
            .shell_scale, .balloon_scale => {
                if (i == scales.len) {
                    const label = resource(o.resources, other_scale.caption);
                    return .{
                        .label = if (label.len != 0) label else lang.text(.menu_other_scale),
                        .action = .{ .kind = .shell_scale, .scope = o.scope, .number = o.shell_scale, .value = "other" },
                        .checked = std.mem.findScalar(u32, &scales, o.shell_scale) == null,
                        .divider = true,
                        .mnemonic = true,
                    };
                }
                action.number = scales[i];
                const current = if (self.kind == .shell_scale) o.shell_scale else o.balloon_scale;
                return .{ .action = action, .label = percentages[i], .checked = action.number == current };
            },
            .portal, .recommend => {
                const entry = self.sites.?[i];
                action.value = entry.raw orelse return .{
                    .label = entry.label,
                    .action = .{ .kind = .none },
                    .enabled = false,
                    .divider = entry.label.len == 0,
                };
                action.number = @intCast(i);
                action.site_serial = o.popup_serial;
                return .{ .action = action, .label = entry.label };
            },
            .dress => {
                const dress = o.dress[i];
                action = t.Control.dress(o.shell.path, o.shell_revision, self.dress_scope, dress.id, dress.enabled);
                return .{ .action = action, .label = dress.name, .checked = dress.enabled };
            },
            else => {
                const pack, const current = switch (self.kind) {
                    .switch_ghost, .call_ghost, .call_temporary => .{ o.ghosts[i], o.ghost },
                    .shell => .{ o.shells[i], o.shell },
                    .balloon => .{ o.balloons[i], o.balloon },
                    else => unreachable,
                };
                action.value = pack.path;
                const active = std.mem.eql(u8, pack.path, current.path);
                return .{
                    .action = action,
                    .ghost_dir = pack.ghost_dir,
                    .label = if (pack.name.len != 0) pack.name else if (pack.folder.len != 0) pack.folder else pack.path,
                    .checked = active,
                    .enabled = !active or (self.kind != .call_ghost and self.kind != .call_temporary),
                };
            },
        }
    }

    fn available(self: List) bool {
        if (self.kind == .call_ghost) {
            for (0..self.len) |i| {
                const row = self.at(i);
                if (row.enabled and row.submenu == null) return true;
            }
            return false;
        }
        return self.len != 0;
    }
};

fn menuScope(o: *const Options) ?u32 {
    const mode = scoped(o.resources, o.scope, "popupmenu.type");
    if (std.mem.eql(u8, mode, "0")) return 0;
    if (std.mem.eql(u8, mode, "1")) return 1;
    return null;
}

fn rootList(buffer: *Rows, o: *const Options) List {
    // Neither a short partner menu nor Ghost visibility resources may
    // remove the user's way out of a restricted dialogue.
    var n: usize = 0;
    if (o.dialogue_mode != .normal) {
        const leave_caption = resource(o.resources, "leavepassivebutton.caption");
        buffer.commands[n] = .{
            .action = .{ .kind = .leave_dialogue, .scope = o.scope },
            .label = if (leave_caption.len == 0) lang.text(.menu_leave_dialogue) else leave_caption,
            .mnemonic = true,
        };
        n += 1;
        if (o.dialogue_mode == .passive) {
            buffer.commands[n] = .{ .action = .{ .kind = .force_quit, .scope = o.scope, .menu_scope = menuScope(o) }, .label = lang.text(.menu_force_quit) };
            n += 1;
        }
    }
    if (!eq(u8, scoped(o.resources, o.scope, "popupmenu.visible"), "0")) {
        if (o.temporary) {
            buffer.commands[n] = .{ .label = lang.text(.menu_temporary_status), .action = .{ .kind = .none }, .enabled = false };
            n += 1;
        }
        var space: []Row = buffer.commands[n..];
        const commands = commandList(buffer, &space, o, &items, abbreviated(o.resources, o.scope));
        if (n != 0 and commands.len != 0) buffer.commands[n].divider = true;
        n += commands.len;
    }
    return .{ .o = o, .len = n, .rows = buffer.commands[0..n] };
}

fn caption(o: *const Options, item: Item, synthesis: bool) ?Bytes {
    const r = o.resources;
    const id = item.id orelse return if (item.kind == .language) "Language" else lang.text(item.label);
    var visible = resource(r, id.visible);
    var label = resource(r, id.caption);
    if (item.kind == .recommend) {
        const legacy = scoped(r, o.scope, "recommendbuttoncaption");
        if (legacy.len != 0 and (o.scope != 0 or label.len == 0)) label = legacy;
        if (o.scope >= 2) {
            const local = scoped(r, o.scope, "recommendsites.caption");
            if (local.len != 0) label = local;
            if (eq(u8, scoped(r, o.scope, "recommendsites.visible"), "0")) return null;
        }
    }
    if (item.label == .menu_vanish and visible.len == 0) visible = resource(r, "vanishbuttonvisible");
    if (!synthesis and eq(u8, visible, "0")) return null;
    if (label.len == 0 and item.legacy_caption.len != 0) label = resource(r, item.legacy_caption);
    if (item.opt_in and !eq(u8, visible, "1") and label.len == 0) return null;
    return if (label.len != 0) label else lang.text(item.label);
}

fn commandList(storage: *Rows, space: *[]Row, o: *const Options, entries: []const Item, brief: bool) List {
    // Reserve a contiguous block before building any submenus in the same buffer.
    const buffer = space.*[0..entries.len];
    space.* = space.*[entries.len..];
    var len: usize = 0;
    var last: ?@FieldType(Item, "group") = null;
    var installed: ?bool = null;
    for (entries) |item| {
        if (brief and !item.brief) continue;
        if (!o.dialogue_mode.allowsUser(item.kind)) continue;
        if (item.kind == .defined_only and !o.developer) continue;
        if (o.scope != 0) switch (item.kind) {
            .portal, .settings, .ghost_options, .talk_ghost, .compatible_mode, .language, .charset, .manager_proxy => continue,
            else => {},
        };
        if (item.kind == .system_info and !o.diagnostics_available) continue;
        if (item.label == .runtime_log and (!o.runtime_log_available or !o.developer)) continue;
        if (item.label == .inspector_scripts and (!o.script_log_available or !eq(u8, resource(o.resources, "yassp.developer"), "1"))) continue;
        if (item.kind == .ghost_terms and !std.mem.eql(u8, resource(o.resources, "yassp.terms"), "1")) continue;
        const synthesis = item.kind == .voice_synthesis and std.mem.eql(u8, resource(o.resources, "yassp.synthesis"), "1");
        const label = caption(o, item, synthesis) orelse continue;
        var action = t.Control{ .kind = item.kind, .scope = o.scope, .value = item.value, .graph = item.graph };
        if (item.label == .menu_balloon_readme) {
            if (!eq(u8, resource(o.resources, "yassp.balloon_readme"), "1")) continue;
        } else if (item.kind == .package_readme or item.kind == .vanish_ghost) {
            if (o.ghost.path.len == 0) continue;
            // Explorer needs a current catalog row. A namesake is not the owner.
            if (installed == null) installed = for (o.ghosts) |pack| {
                if (library.samePath(pack.path, o.ghost.path)) break true;
            } else false;
            if (item.kind == .vanish_ghost and !installed.?) continue;
            if (item.kind == .package_readme and installed.?)
                action = .{ .kind = .explorer, .scope = o.scope, .value = "readme" };
        }
        if (item.kind == .check_biff and o.mail.names.len == 0) continue;
        if (item.kind == .keep_temporary and !o.temporary) continue;
        const submenu = if (item.children.len != 0) blk: {
            var sub = commandList(storage, space, o, item.children, false);
            if (item.kind == .check_biff) {
                sub.kind = .check_biff;
                sub.len += o.mail.names.len;
            }
            break :blk sub;
        } else if (item.recent) |category| List.historyList(o, item.kind, category) else List.choices(o, item.kind, storage);
        if (submenu) |sub| if (sub.len == 0) continue;
        if (item.kind == .check_biff) action.number = o.mail.serial;
        // A stale selection requests the chosen state, not a second toggle.
        if (item.kind == .manager_proxy) action.number = @intFromBool(o.manager_proxy == false);
        if (item.kind == .query_sntp) action.site_serial = o.popup_serial;
        if (item.kind == .close or item.kind == .quit or item.kind == .request_upgrade) action.menu_scope = menuScope(o);
        if (item.kind == .shell_movement or item.kind == .defined_only or item.kind == .ignore_seriko_move)
            action.value = o.shell.path;
        if (item.kind == .shell_movement) action.number = @backingInt(item.movement);
        const checked = switch (item.kind) {
            .topmost => o.topmost,
            .voice_synthesis => synthesis,
            .talk_ghost => o.talk.talk_ghost,
            .compatible_mode => o.talk.compatible_mode,
            .manager_proxy => o.manager_proxy orelse false,
            .talk_window => if (std.mem.eql(u8, item.value, "lower")) o.talk_window.lower else std.mem.eql(u8, item.value, @tagName(o.talk_window.raise)),
            .shell_movement => item.movement == o.drag.movement,
            .balloon_correction => o.drag.balloon_correction,
            .quiet => o.quiet,
            inline .defined_only, .ignore_seriko_move => |kind| @field(o.render_policy, @tagName(kind)),
            else => false,
        };
        buffer[len] = .{
            .label = label,
            .action = action,
            .enabled = if (submenu) |sub| sub.available() else switch (item.kind) {
                .none => false,
                .window_state => o.can_minimize,
                .update_fmo => o.direct_enabled,
                .manager_proxy => o.manager_proxy != null,
                else => true,
            },
            .checked = checked,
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

test "site menus validate targets, count visible choices and keep per-character captions" {
    var rows: Rows = undefined;
    var o = test_options;
    o.resources = &.{
        .{ .id = "sakura.portalsites", .value = "No link\x02\x01https://example.org\x02Unsafe\x01file:///tmp/a\x02A&B\x01https://a.example/\x02Bad\x01script:\x02Next\x01script:\\![raise,OnGo]" },
        .{ .id = "sakura.portalbuttoncaption", .value = "Old" },
        .{ .id = "portalrootbutton.caption", .value = "&Links" },
        .{ .id = "sakura.recommendsites", .value = "Bad\x01https://user:pass@a.example/\x02Bad\x01javascript:alert(1)\x02Bad\x01https://a.example/\x01\x01talk\x01extra" },
        .{ .id = "kero.recommendsites", .value = "Kero\x01script:OK" },
        .{ .id = "kero.recommendbuttoncaption", .value = "&Kero" },
        .{ .id = "char2.recommendsites", .value = "Two\x01script:OK" },
        .{ .id = "char2.recommendsites.caption", .value = "&Two" },
        .{ .id = "recommendrootbutton.caption", .value = "Shared" },
    };
    const main = rootList(&rows, &o);
    try std.testing.expect(find(main, .recommend) == null);
    const portal = byLabel(main, "&Links").?;
    try std.testing.expect(portal.mnemonic);
    const sites = portal.submenu.?;
    try std.testing.expectEqual(4, sites.len);
    try std.testing.expectEqualStrings("No link", sites.at(0).label);
    try std.testing.expect(!sites.at(0).enabled);
    try std.testing.expect(sites.at(1).divider and !sites.at(1).enabled);
    try std.testing.expectEqualStrings("A&B", sites.at(2).label);
    try std.testing.expect(!sites.at(2).mnemonic);
    try std.testing.expectEqualDeep(t.Control{ .kind = .portal, .number = 3, .value = "Next\x01script:\\![raise,OnGo]" }, sites.at(3).action);

    for ([_]t.Bytes{ "&Kero", "&Two" }, 1..) |label, scope| {
        o.scope = @intCast(scope);
        const partner = rootList(&rows, &o);
        try std.testing.expect(find(partner, .portal) == null);
        const row = byLabel(partner, label).?.submenu.?.at(0);
        try std.testing.expectEqualStrings(label[1..], row.label);
        try std.testing.expectEqual(scope, row.action.scope);
    }
    o.resources = &.{
        .{ .id = "char2.recommendsites", .value = "Hidden\x01script:OK" },
        .{ .id = "char2.recommendsites.visible", .value = "0" },
    };
    try std.testing.expect(find(rootList(&rows, &o), .recommend) == null);
}

test "site menus remain readable when every item is an unlinked credit" {
    var rows: Rows = undefined;
    var o = test_options;
    o.scope = 2;
    o.resources = &.{.{ .id = "char2.recommendsites", .value = "- 作者相關 -\x01\x01\x01\x02SAORI「gomi.dll」\x01 \t\x01\x01\x02" }};
    const parent = find(rootList(&rows, &o), .recommend).?;
    try std.testing.expect(parent.enabled);
    const credits = parent.submenu.?;
    try std.testing.expectEqual(2, credits.len);
    for ([_]Bytes{ "- 作者相關 -", "SAORI「gomi.dll」" }, 0..) |label, i| {
        const row = credits.at(i);
        try std.testing.expectEqualStrings(label, row.label);
        try std.testing.expect(!row.enabled and !row.divider and row.action.kind == .none);
    }
}

test "site menus use scoped titles before shared defaults and route optional commands" {
    var rows: Rows = undefined;
    var o = test_options;
    o.scope = 2;
    o.resources = &.{
        .{ .id = "char2.popupmenu.type", .value = "0" },
        .{ .id = "char2.recommendsites", .value = "Two\x01script:OK" },
        .{ .id = "char2.recommendbuttoncaption", .value = "Second" },
        .{ .id = "recommendrootbutton.caption", .value = "Shared" },
        .{ .id = "pluginrootbutton.caption", .value = "Extensions" },
        .{ .id = "headlinesenserootbutton.caption", .value = "News" },
        .{ .id = "leavepassivebutton.caption", .value = "Resume" },
        .{ .id = "resetballoonpositionbutton.caption", .value = "Balloon only" },
        .{ .id = "switchreloadbutton.caption", .value = "Restart" },
    };
    const root = rootList(&rows, &o);
    try std.testing.expectEqualStrings("Second", find(root, .recommend).?.label);
    const tools = byLabel(root, lang.text(.menu_functions)).?.submenu.?;
    try std.testing.expectEqualStrings("plugin", byLabel(tools, "Extensions").?.action.value);
    try std.testing.expectEqualStrings("headline", byLabel(tools, "News").?.action.value);
    try std.testing.expect(byLabel(tools, "Resume") == null);
    try std.testing.expectEqualDeep(t.Control{ .kind = .reset, .scope = 2, .value = "balloon" }, byLabel(tools, "Balloon only").?.action);
    try std.testing.expectEqual(.reload, byLabel(tools, "Restart").?.action.kind);
    o.dialogue_mode = .passive;
    try std.testing.expectEqual(.leave_dialogue, byLabel(rootList(&rows, &o), "Resume").?.action.kind);
}

test "baseware upgrade menu is opt-in and independent of legacy Ghost updates" {
    var rows: Rows = undefined;
    var o = test_options;
    o.resources = &.{.{ .id = "updatebuttoncaption", .value = "Update Ghost" }};
    const legacy = rootList(&rows, &o);
    try std.testing.expectEqualStrings("check_update", byLabel(legacy, "Update Ghost").?.action.value);
    try std.testing.expect(find(byLabel(legacy, lang.text(.menu_functions)).?.submenu.?, .request_upgrade) == null);
    o.resources = &.{.{ .id = "updateplatformbutton.visible", .value = "1" }};
    const tools = byLabel(rootList(&rows, &o), lang.text(.menu_functions)).?.submenu.?;
    const row = find(tools, .request_upgrade) orelse return error.MissingUpgrade;
    try std.testing.expect(row.enabled and row.label.len != 0);
    o.resources = &.{
        .{ .id = "updateplatformbutton.caption", .value = "Update YASSP" },
        .{ .id = "updateplatformbutton.visible", .value = "0" },
    };
    try std.testing.expect(find(byLabel(rootList(&rows, &o), lang.text(.menu_functions)).?.submenu.?, .request_upgrade) == null);
}

test "site menus resolve modern and legacy commands including the confirmed removal action" {
    var rows: Rows = undefined;
    var o = test_options;
    o.resources = &.{
        .{ .id = "readmebuttoncaption", .value = "About me" },
        .{ .id = "updatebuttoncaption", .value = "Check" },
        .{ .id = "vanishbuttonvisible", .value = "1" },
        .{ .id = "vanishbutton.caption", .value = "Remove" },
    };
    const main = rootList(&rows, &o);
    try std.testing.expectEqualDeep(t.Control{ .kind = .explorer, .value = "readme" }, byLabel(main, "About me").?.action);
    try std.testing.expectEqualStrings("check_update", byLabel(main, "Check").?.action.value);
    const remove = byLabel(main, "Remove").?;
    try std.testing.expect(remove.enabled);
    try std.testing.expectEqual(.vanish_ghost, remove.action.kind);
    o.resources = &.{
        .{ .id = "readmebuttoncaption", .value = "About me" },
        .{ .id = "readmebutton.visible", .value = "0" },
        .{ .id = "vanishbuttonvisible", .value = "1" },
        .{ .id = "vanishbutton.visible", .value = "0" },
        .{ .id = "vanishbutton.caption", .value = "Remove" },
    };
    const hidden = rootList(&rows, &o);
    try std.testing.expect(byLabel(hidden, "About me") == null);
    try std.testing.expect(byLabel(hidden, "Remove") == null);
}

test "Balloon README menu follows readable artwork independently of the Ghost README button" {
    var rows: Rows = undefined;
    var o = test_options;
    const title = lang.text(.menu_balloon_readme);
    try std.testing.expect(byLabel(rootList(&rows, &o), title) == null);
    o.resources = &.{.{ .id = "yassp.balloon_readme", .value = "1" }};
    const info = byLabel(rootList(&rows, &o), lang.text(.menu_information)) orelse return error.MissingMenu;
    const readme = byLabel(info.submenu.?, title) orelse return error.MissingReadme;
    try std.testing.expectEqualStrings("balloon", readme.action.value);
}

test "loose Ghost README never follows an installed namesake or a hidden or ownerless button" {
    var rows: Rows = undefined;
    var o = test_options;
    o.ghost.path = "/outside/current";
    const resources = [_]t.Resource{
        .{ .id = "readmebuttoncaption", .value = "About me" },
        .{ .id = "readmebutton.visible", .value = "0" },
    };
    o.resources = resources[0..1];
    const readme = byLabel(rootList(&rows, &o), "About me") orelse return error.MissingReadme;
    try std.testing.expectEqualDeep(t.Control{ .kind = .package_readme }, readme.action);
    o.resources = &resources;
    try std.testing.expect(byLabel(rootList(&rows, &o), "About me") == null);
    o.resources = resources[0..1];
    o.ghost.path = "";
    try std.testing.expect(byLabel(rootList(&rows, &o), "About me") == null);
}

test "vanish menu respects legacy and owner-draw resources and never targets a loose Ghost" {
    var rows: Rows = undefined;
    var o = test_options;
    o.resources = &.{.{ .id = "vanishbuttoncaption", .value = "Farewell" }};
    try std.testing.expectEqualStrings("Farewell", find(rootList(&rows, &o), .vanish_ghost).?.label);
    o.resources = &.{
        .{ .id = "vanishbuttoncaption", .value = "Farewell" },
        .{ .id = "vanishbutton.caption", .value = "Goodbye" },
    };
    try std.testing.expectEqualStrings("Goodbye", find(rootList(&rows, &o), .vanish_ghost).?.label);
    o.resources = &.{.{ .id = "vanishbuttonvisible", .value = "0" }};
    try std.testing.expect(find(rootList(&rows, &o), .vanish_ghost) == null);
    o.resources = &.{};
    o.ghost.path = "/outside/current";
    try std.testing.expect(find(rootList(&rows, &o), .vanish_ghost) == null);
}

test "manager proxy menu cannot be enabled by a Ghost caption without host configuration" {
    var rows: Rows = undefined;
    var o = test_options;
    const resources = [_]t.Resource{
        .{ .id = "switchproxybutton.caption", .value = "Gateway" },
        .{ .id = "switchproxybutton.visible", .value = "0" },
    };
    o.resources = resources[0..1];
    const settings = byLabel(rootList(&rows, &o), lang.text(.menu_settings)).?.submenu.?;
    const proxy = byLabel(settings, "Gateway") orelse return error.MissingProxySwitch;
    try std.testing.expect(proxy.checkable() and !proxy.checked and !proxy.enabled);
    o.manager_proxy = false;
    const off = byLabel(byLabel(rootList(&rows, &o), lang.text(.menu_settings)).?.submenu.?, "Gateway").?;
    try std.testing.expect(off.enabled and !off.checked and off.action.number == 1);
    o.manager_proxy = true;
    const on = byLabel(byLabel(rootList(&rows, &o), lang.text(.menu_settings)).?.submenu.?, "Gateway").?;
    try std.testing.expect(on.enabled and on.checked and on.action.number == 0);
    o.resources = &resources;
    const hidden = byLabel(rootList(&rows, &o), lang.text(.menu_settings)).?.submenu.?;
    try std.testing.expect(byLabel(hidden, "Gateway") == null);
}

test "legacy dialogue switches honor separate captions, visibility and check marks" {
    var rows: Rows = undefined;
    var o = test_options;
    const labels = [_]t.Resource{
        .{ .id = "switchcompatiblemodebutton.caption", .value = "Older Ghost" },
        .{ .id = "switchtalkghostbutton.caption", .value = "Self-timed" },
        .{ .id = "switchcompatiblemodebutton.visible", .value = "0" },
    };
    o.resources = labels[0..2];
    const initial = byLabel(rootList(&rows, &o), lang.text(.menu_settings)).?.submenu.?;
    const compatibility = byLabel(initial, "Older Ghost") orelse return error.MissingCompatibilitySwitch;
    const timing = byLabel(initial, "Self-timed") orelse return error.MissingTimingSwitch;
    try std.testing.expect(compatibility.checkable() and !compatibility.checked);
    try std.testing.expect(timing.checkable() and timing.checked);
    try std.testing.expectEqual(.compatible_mode, compatibility.action.kind);
    try std.testing.expectEqual(.talk_ghost, timing.action.kind);
    o.talk = .{ .talk_ghost = false, .compatible_mode = true };
    const changed = byLabel(rootList(&rows, &o), lang.text(.menu_settings)).?.submenu.?;
    try std.testing.expect(byLabel(changed, "Older Ghost").?.checked);
    try std.testing.expect(!byLabel(changed, "Self-timed").?.checked);
    o.resources = &labels;
    const filtered = byLabel(rootList(&rows, &o), lang.text(.menu_settings)).?.submenu.?;
    try std.testing.expect(byLabel(filtered, "Older Ghost") == null);
    try std.testing.expect(byLabel(filtered, "Self-timed") != null);
}

test "recent menu retains MRU paths, distinguishes namesakes and respects independent history resources" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    for ([_]t.Bytes{ "one", "two", "news", "bubble", "plugin", "disabled" }) |dir| try tmp.dir.createDirPath(io, dir);
    const first = t.Pack{ .name = "A&B", .path = try tmp.dir.realPathFileAlloc(io, "one", a) };
    const second = t.Pack{ .name = "A&B", .path = try tmp.dir.realPathFileAlloc(io, "two", a), .ghost_dir = "Ghost/Other" };
    const news = t.Pack{ .name = "News", .path = try tmp.dir.realPathFileAlloc(io, "news", a) };
    const bubble = t.Pack{ .name = "Bubble", .path = try tmp.dir.realPathFileAlloc(io, "bubble", a) };
    const plugin = t.Pack{ .name = "Tool", .path = try tmp.dir.realPathFileAlloc(io, "plugin", a), .plugin_id = "new" };
    const disabled = t.Pack{ .name = "Tool", .path = try tmp.dir.realPathFileAlloc(io, "disabled", a) };
    try @import("explorer/live.zig").setPlugin(io, a, base, disabled.path, false, false);
    const info = t.Identity{
        .name = first.name,
        .sakura = "A",
        .id = "test",
        .shell = first,
        .balloon = bubble,
        .installed = &.{ first, second },
        .balloons = &.{bubble},
        .headlines = &.{news},
        .plugins = &.{ disabled, plugin },
    };
    var o = test_options;
    o.ghost = first;
    o.balloon = bubble;
    o.scope = 2;
    o.resources = &.{
        .{ .id = "char2.popupmenu.type", .value = "0" },
        .{ .id = "historyrootbutton.caption", .value = "Recents" },
        .{ .id = "ghosthistorybutton.caption", .value = "Switch" },
        .{ .id = "callghosthistorybutton.caption", .value = "Call" },
        .{ .id = "balloonhistorybutton.caption", .value = "Bubbles" },
        .{ .id = "headlinesensehistorybutton.caption", .value = "Read" },
        .{ .id = "pluginhistorybutton.caption", .value = "Run" },
        .{ .id = "ghostrootbutton.visible", .value = "0" },
    };
    o.recent = try Recent.init(io, a, base, .{
        .ghost = &.{ .{ .pack = second }, .{ .pack = .{ .name = "A&B", .path = base } }, .{ .pack = first }, .{ .pack = second } },
        .balloon = &.{.{ .pack = bubble }},
        .headline = &.{.{ .pack = news }},
        .plugin = &.{ .{ .pack = disabled }, .{ .pack = plugin, .id = "old" } },
    }, info);
    var rows: Rows = undefined;
    const main = rootList(&rows, &o);
    try std.testing.expect(find(main, .switch_ghost) == null);
    const recent = (byLabel(main, "Recents") orelse return error.MissingHistory).submenu.?;
    const switches = byLabel(recent, "Switch").?.submenu.?;
    try std.testing.expectEqual(2, switches.len);
    try std.testing.expectEqualStrings(second.path, switches.at(0).action.value);
    try std.testing.expectEqualStrings("Ghost/Other", switches.at(0).ghost_dir);
    try std.testing.expectEqual(2, switches.at(0).action.scope);
    try std.testing.expectEqual(0, switches.at(0).action.menu_scope.?);
    try std.testing.expectEqualStrings(first.path, switches.at(1).action.value);
    try std.testing.expect(!switches.at(0).mnemonic and !std.mem.eql(u8, switches.at(0).label, switches.at(1).label));
    try std.testing.expect(switches.at(1).checked and switches.at(1).enabled);
    const calls = byLabel(recent, "Call").?.submenu.?;
    try std.testing.expect(calls.at(0).enabled and !calls.at(1).enabled);
    try std.testing.expectEqual(.call_ghost, calls.at(0).action.kind);
    try std.testing.expect(byLabel(recent, "Bubbles").?.submenu.?.at(0).checked);
    try std.testing.expectEqualStrings(news.path, byLabel(recent, "Read").?.submenu.?.at(0).action.value);
    try std.testing.expect(byLabel(recent, "Run") == null);
    o.recent = try Recent.init(io, a, base, .{ .plugin = &.{.{ .pack = plugin, .id = "new" }} }, info);
    const tools = byLabel(rootList(&rows, &o), "Recents").?.submenu.?;
    try std.testing.expectEqualStrings("new", byLabel(tools, "Run").?.submenu.?.at(0).action.recent.?.id);
    for ([_]t.Bytes{ "pluginhistorybutton.visible", "historyrootbutton.visible" }) |id| {
        o.resources = &.{ .{ .id = "historyrootbutton.caption", .value = "Recents" }, .{ .id = id, .value = "0" } };
        try std.testing.expect(byLabel(rootList(&rows, &o), "Recents") == null);
    }
}

test "locale menu keeps Language fixed and routes automatic and installed languages separately" {
    var rows: Rows = undefined;
    var o = test_options;
    o.languages = &.{.{ .code = lang.Code.parse("ja").?, .name = "日本語" }};
    o.resources = &.{
        .{ .id = "languagebutton.caption", .value = "Renamed" },
        .{ .id = "languagebutton.visible", .value = "0" },
        .{ .id = "charsetbutton.caption", .value = "Encoding" },
    };
    const main = rootList(&rows, &o);
    const language = byLabel(main, "Language") orelse return error.MissingLanguage;
    const sub = language.submenu.?;
    try std.testing.expect(sub.at(0).checked);
    try std.testing.expectEqualStrings("", sub.at(0).action.value);
    try std.testing.expectEqualStrings("ja", sub.at(1).action.value);
    try std.testing.expect(!sub.at(1).checked);
    const settings = byLabel(main, lang.text(.menu_settings)).?.submenu.?;
    const encoding = byLabel(settings, "Encoding") orelse return error.MissingCharset;
    try std.testing.expect(encoding.submenu.?.at(0).checked);
    o.resources = &.{.{ .id = "charsetbutton.visible", .value = "0" }};
    o.language = lang.Code.parse("ja").?;
    const next = rootList(&rows, &o);
    const rest = byLabel(next, lang.text(.menu_settings)).?.submenu.?;
    try std.testing.expect(find(rest, .charset) == null);
    const reopened = byLabel(next, "Language").?.submenu.?;
    try std.testing.expect(reopened.at(1).checked and !reopened.at(0).checked);
}

test "display menu honors custom scale and reset resources without changing balloon presets" {
    var rows: Rows = undefined;
    var o = test_options;
    o.shell_scale = 137;
    o.resources = &.{
        .{ .id = "shellscaleotherbutton.caption", .value = "&Custom" },
        .{ .id = "resettodefaultbutton.caption", .value = "&Restore" },
    };
    const main = rootList(&rows, &o);
    const shell = find(main, .shell_scale).?.submenu.?;
    const other = shell.at(shell.len - 1);
    try std.testing.expectEqualStrings("&Custom", other.label);
    try std.testing.expect(other.checked and other.mnemonic);
    try std.testing.expectEqualDeep(t.Control{ .kind = .shell_scale, .number = 137, .value = "other" }, other.action);
    const options = byLabel(main, lang.text(.menu_settings)).?.submenu.?;
    const reset = byLabel(options, "&Restore") orelse return error.MissingReset;
    try std.testing.expectEqualDeep(t.Control{ .kind = .ghost_options, .value = "reset_display" }, reset.action);
    const balloon = find(main, .balloon_scale).?.submenu.?;
    try std.testing.expectEqual(25, balloon.at(balloon.len - 1).action.number);
    o.shell_scale = 125;
    try std.testing.expect(!shell.at(shell.len - 1).checked);
    o.resources = &.{
        .{ .id = "shellscaleotherbutton.visible", .value = "0" },
        .{ .id = "resettodefaultbutton.visible", .value = "0" },
        .{ .id = "resettodefaultbutton.caption", .value = "&Restore" },
    };
    const hidden = rootList(&rows, &o);
    const presets = find(hidden, .shell_scale).?.submenu.?;
    try std.testing.expectEqual(25, presets.at(presets.len - 1).action.number);
    try std.testing.expect(byLabel(byLabel(hidden, lang.text(.menu_settings)).?.submenu.?, "&Restore") == null);
}

test "native menu keeps Ghost mnemonics on command submenus but not on package names" {
    var rows: Rows = undefined;
    var model = Popup{ .point = .{}, .options = test_options };
    model.options.resources = &.{
        .{ .id = "ghostinstallbutton.caption", .value = "Add package (&A)" },
        .{ .id = "utilityrootbutton.caption", .value = "&Utilities" },
        .{ .id = "communicatebutton.caption", .value = "&Talk" },
        .{ .id = "messengerbutton.caption", .value = "Local &messages" },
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
    try std.testing.expectEqualStrings("Local &messages", find(functions, .messenger).?.label);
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

test "movement menu follows Ghost captions, visibility and the invoking Shell" {
    var rows: Rows = undefined;
    var o = test_options;
    o.scope = 12;
    o.resources = &.{
        .{ .id = "char12.popupmenu.type", .value = "0" },
        .{ .id = "alignrootbutton.caption", .value = "Move" },
        .{ .id = "switchdontforcealignbutton.caption", .value = "Default" },
        .{ .id = "switchforcealignfreebutton.caption", .value = "Free" },
        .{ .id = "switchforcealignlimitbutton.visible", .value = "0" },
        .{ .id = "enableballoonmovebutton.caption", .value = "Offset" },
    };
    const options = byLabel(rootList(&rows, &o), lang.text(.menu_settings)).?.submenu.?;
    const movement = byLabel(options, "Move") orelse return error.MissingMovementMenu;
    const modes = movement.submenu.?;
    try std.testing.expectEqual(2, modes.len);
    try std.testing.expect(byLabel(modes, "Default").?.checked);
    const free = byLabel(modes, "Free").?;
    try std.testing.expect(!free.checked and free.checkable());
    try std.testing.expectEqualStrings(o.shell.path, free.action.value);
    try std.testing.expectEqual(12, free.action.scope);
    try std.testing.expect(byLabel(options, "Offset").?.checked);
}

test "Shell render switches honor Ghost captions and visibility, including unchecked rows" {
    var rows: Rows = undefined;
    var o = test_options;
    o.resources = &.{
        .{ .id = "switchignoreserikomovebutton.caption", .value = "Stay still" },
        .{ .id = "definedsurfaceonlybutton.caption", .value = "Poses" },
    };
    const normal = byLabel(rootList(&rows, &o), lang.text(.menu_settings)).?.submenu.?;
    const movement = byLabel(normal, "Stay still") orelse return error.MissingMovementSwitch;
    try std.testing.expect(movement.checkable() and !movement.checked);
    try std.testing.expectEqualStrings(o.shell.path, movement.action.value);
    try std.testing.expect(byLabel(normal, "Poses") == null);
    o.developer = true;
    o.render_policy = .{ .defined_only = true, .ignore_seriko_move = true };
    const developer = byLabel(rootList(&rows, &o), lang.text(.menu_settings)).?.submenu.?;
    try std.testing.expect(byLabel(developer, "Poses").?.checked);
    try std.testing.expect(byLabel(developer, "Stay still").?.checked);
    o.resources = &.{
        .{ .id = "definedsurfaceonlybutton.visible", .value = "0" },
        .{ .id = "switchignoreserikomovebutton.visible", .value = "0" },
    };
    const hidden = byLabel(rootList(&rows, &o), lang.text(.menu_settings)).?.submenu.?;
    try std.testing.expect(find(hidden, .defined_only) == null and find(hidden, .ignore_seriko_move) == null);
}

test "speech foreground menu honors Ghost labels and hidden modes without changing actions" {
    var rows: Rows = undefined;
    var o = test_options;
    o.resources = &.{
        .{ .id = "activaterootbutton.caption", .value = "Front" },
        .{ .id = "switchactivatewhentalkbutton.caption", .value = "Raise" },
        .{ .id = "switchactivatewhentalkexceptupdatebutton.visible", .value = "0" },
        .{ .id = "switchdontactivatebutton.caption", .value = "Never" },
        .{ .id = "switchdeactivatebutton.caption", .value = "Sink" },
    };
    const options = byLabel(rootList(&rows, &o), lang.text(.menu_settings)).?.submenu.?;
    const root = byLabel(options, "Front") orelse return error.MissingForegroundMenu;
    const choices = root.submenu.?;
    try std.testing.expectEqual(3, choices.len);
    try std.testing.expectEqualStrings("always", byLabel(choices, "Raise").?.action.value);
    try std.testing.expect(byLabel(choices, "Never").?.checked);
    try std.testing.expect(byLabel(choices, "Sink").?.checkable());
    try std.testing.expect(!byLabel(choices, "Sink").?.checked);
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

test "FMO refresh reads Ghost labels and visibility without enabling a disabled transport" {
    const Wire = struct {
        visible: bool = true,

        fn answer(ctx: *anyopaque, _: std.mem.Allocator, event: t.Event) !t.Answer {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (eq(u8, event.id, "updatefmobutton.caption")) return .{ .value = "Repair &FMO" };
            if (eq(u8, event.id, "updatefmobutton.visible")) return .{ .value = if (self.visible) "1" else "0" };
            return .{};
        }
    };
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    var wire: Wire = .{};
    const dispatcher: t.Dispatcher = .{ .context = &wire, .call = Wire.answer };
    var rows: Rows = undefined;
    var o = test_options;
    o.resources = try query(pool.allocator(), std.testing.allocator, dispatcher, o.scope);
    const disabled = byLabel(rootList(&rows, &o), lang.text(.menu_functions)).?.submenu.?;
    const row = byLabel(disabled, "Repair &FMO") orelse return error.MissingFmoMenu;
    try std.testing.expect(!row.enabled);
    o.direct_enabled = true;
    const enabled = byLabel(rootList(&rows, &o), lang.text(.menu_functions)).?.submenu.?;
    const action = byLabel(enabled, "Repair &FMO").?;
    try std.testing.expect(action.enabled and action.mnemonic);
    try std.testing.expectEqual(.update_fmo, action.action.kind);
    wire.visible = false;
    o.resources = try query(pool.allocator(), std.testing.allocator, dispatcher, o.scope);
    const hidden = byLabel(rootList(&rows, &o), lang.text(.menu_functions)).?.submenu.?;
    try std.testing.expect(byLabel(hidden, "Repair &FMO") == null);
}

test "package menu honors custom address, purge and reload buttons on the invoking scope" {
    var rows: Rows = undefined;
    var o = test_options;
    o.scope = 4;
    o.resources = &.{
        .{ .id = "char4.popupmenu.type", .value = "0" },
        .{ .id = "addressbarbutton.caption", .value = "From &URL" },
        .{ .id = "purgeghostcachebutton.caption", .value = "Release" },
        .{ .id = "reloadinfobutton.caption", .value = "Rescan" },
    };
    const functions = byLabel(rootList(&rows, &o), lang.text(.menu_functions)).?.submenu.?;
    for ([_]t.Bytes{ "From &URL", "Release", "Rescan" }) |label| {
        const row = byLabel(functions, label) orelse return error.MissingPackageCommand;
        try std.testing.expect(row.enabled and row.mnemonic);
        try std.testing.expectEqual(4, row.action.scope);
    }
}

test "information menu omits unsupported native actions even when SHIORI requests them" {
    var rows: Rows = undefined;
    var o = test_options;
    o.resources = &.{
        .{ .id = "yassp.developer", .value = "1" },
        .{ .id = "scriptlogbutton.visible", .value = "1" },
        .{ .id = "systeminfobutton.visible", .value = "1" },
    };
    const info = byLabel(rootList(&rows, &o), lang.text(.menu_information)).?.submenu.?;
    try std.testing.expect(find(info, .system_info) == null);
    try std.testing.expect(find(info, .open_inspector) == null);
    try std.testing.expect(find(info, .about) != null);
    try std.testing.expect(find(info, .settings_help) != null);
}

test "information menu preserves custom captions and scoped targets without granting log access" {
    var rows: Rows = undefined;
    var o = test_options;
    o.diagnostics_available = true;
    o.script_log_available = true;
    o.scope = 3;
    const resources = [_]t.Resource{
        .{ .id = "char3.popupmenu.type", .value = "0" },
        .{ .id = "inforootbutton.caption", .value = "  &Info " },
        .{ .id = "FIRSTSTAFFBUTTON.caption", .value = "Version" },
        .{ .id = "termsbutton.caption", .value = "Agreement" },
        .{ .id = "helpbutton.caption", .value = "Manual" },
        .{ .id = "aistatebutton.caption", .value = "Stats" },
        .{ .id = "rateofusebutton.caption", .value = "Activity" },
        .{ .id = "scriptlogbutton.caption", .value = "Scripts" },
        .{ .id = "scriptlogbutton.visible", .value = "1" },
        .{ .id = "systeminfobutton.caption", .value = "Report" },
        .{ .id = "yassp.terms", .value = "1" },
        .{ .id = "yassp.developer", .value = "1" },
    };
    o.resources = resources[0..10];
    const info = (byLabel(rootList(&rows, &o), "&Info") orelse return error.MissingInformation).submenu.?;
    try std.testing.expect(byLabel(info, "Scripts") == null);
    try std.testing.expect(byLabel(info, "Agreement") == null);
    try std.testing.expectEqual(.settings_help, byLabel(info, "Manual").?.action.kind);
    try std.testing.expectEqual(.ghost, byLabel(info, "Activity").?.action.graph.?);
    try std.testing.expectEqual(.ai, byLabel(info, "Stats").?.action.graph.?);
    try std.testing.expectEqual(.about, byLabel(info, "Version").?.action.kind);
    try std.testing.expectEqual(.system_info, byLabel(info, "Report").?.action.kind);
    for (info.rows) |row| try std.testing.expectEqual(3, row.action.scope);

    o.resources = &resources;
    const unlocked = byLabel(rootList(&rows, &o), "&Info").?.submenu.?;
    try std.testing.expectEqual(.ghost_terms, byLabel(unlocked, "Agreement").?.action.kind);
    try std.testing.expectEqualDeep(t.Control{ .kind = .open_inspector, .value = "scriptlog", .scope = 3 }, byLabel(unlocked, "Scripts").?.action);
}

test "runtime log menu requires both a native viewer and a local developer setting" {
    var rows: Rows = undefined;
    var o = test_options;
    o.resources = &.{.{ .id = "yassp.developer", .value = "1" }};
    for ([_]bool{ false, true, true }, [_]bool{ true, false, true }) |developer, available| {
        o.developer = developer;
        o.runtime_log_available = available;
        const tools = byLabel(rootList(&rows, &o), lang.text(.menu_functions)).?.submenu.?;
        const item = byLabel(tools, lang.text(.runtime_log));
        if (developer and available) {
            try std.testing.expectEqualStrings("Ctrl+L", item.?.hint());
            try std.testing.expectEqualStrings("runtime_log", item.?.action.value);
        } else try std.testing.expect(item == null);
    }
}

test "information menu suppresses hidden parents, hidden developer logs and empty branches" {
    var rows: Rows = undefined;
    var o = test_options;
    o.diagnostics_available = true;
    o.script_log_available = true;
    const resources = [_]t.Resource{
        .{ .id = "inforootbutton.visible", .value = "0" },
        .{ .id = "inforootbutton.caption", .value = "Details" },
        .{ .id = "yassp.developer", .value = "1" },
        .{ .id = "yassp.terms", .value = "1" },
        .{ .id = "scriptlogbutton.visible", .value = "0" },
        .{ .id = "termsbutton.visible", .value = "0" },
        .{ .id = "helpbutton.visible", .value = "0" },
        .{ .id = "rateofusebutton.visible", .value = "0" },
        .{ .id = "aistatebutton.visible", .value = "0" },
        .{ .id = "systeminfobutton.visible", .value = "0" },
        .{ .id = "firststaffbutton.visible", .value = "0" },
    };
    o.resources = resources[0..4];
    try std.testing.expect(byLabel(rootList(&rows, &o), "Details") == null);
    o.resources = resources[1..10];
    const info = (byLabel(rootList(&rows, &o), "Details") orelse return error.MissingInformation).submenu.?;
    try std.testing.expectEqual(1, info.len);
    o.resources = resources[1..];
    try std.testing.expect(byLabel(rootList(&rows, &o), "Details") == null);
}

test "offline voice menu overrides retain invoking scope and checked synthesis can always be stopped" {
    var rows: Rows = undefined;
    var o = test_options;
    o.scope = 4;
    o.resources = &.{
        .{ .id = "char4.popupmenu.type", .value = "0" },
        .{ .id = "dictationbutton.caption", .value = "Recognize once" },
        .{ .id = "texttospeechbutton.caption", .value = "Read aloud" },
        .{ .id = "texttospeechbutton.visible", .value = "0" },
        .{ .id = "yassp.synthesis", .value = "1" },
    };
    const functions = byLabel(rootList(&rows, &o), lang.text(.menu_functions)).?.submenu.?;
    try std.testing.expectEqualDeep(t.Control{ .kind = .voice_recognition, .scope = 4 }, byLabel(functions, "Recognize once").?.action);
    try std.testing.expect(byLabel(functions, "Read aloud").?.checked);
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
        .{ .id = "dictationbutton.visible", .value = "0" },
        .{ .id = "texttospeechbutton.visible", .value = "0" },
        .{ .id = "messengerbutton.visible", .value = "0" },
        .{ .id = "ghostexplorerbutton.visible", .value = "0" },
        .{ .id = "calendarbutton.visible", .value = "0" },
        .{ .id = "sntpbutton.visible", .value = "0" },
        .{ .id = "closeballoonbutton.visible", .value = "0" },
        .{ .id = "switchmovetodefaultpositionbutton.visible", .value = "0" },
        .{ .id = "addressbarbutton.visible", .value = "0" },
        .{ .id = "purgeghostcachebutton.visible", .value = "0" },
        .{ .id = "reloadinfobutton.visible", .value = "0" },
        .{ .id = "updatefmobutton.visible", .value = "0" },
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
        .{ .id = "alignrootbutton.visible", .value = "0" },
        .{ .id = "enableballoonmovebutton.visible", .value = "0" },
        .{ .id = "switchquietbutton.visible", .value = "0" },
        .{ .id = "hidebutton.visible", .value = "0" },
        .{ .id = "switchignoreserikomovebutton.visible", .value = "0" },
        .{ .id = "activaterootbutton.visible", .value = "0" },
    };
    const partner = rootList(&rows, &o);
    try std.testing.expect(find(partner, .window_state) == null);
    try std.testing.expect(byLabel(partner, lang.text(.menu_settings)) == null);
    try std.testing.expect(byLabel(partner, lang.text(.menu_functions)) != null);
}

test "temporary Ghost calls are a separate explicit choice after the ordinary package paths" {
    var rows: Rows = undefined;
    var o = test_options;
    o.popup_serial = 17;
    const main = rootList(&rows, &o);
    const calls = find(main, .call_ghost).?.submenu.?;
    try std.testing.expectEqual(.call_ghost, calls.at(1).action.kind);
    try std.testing.expectEqualStrings("/ghost/other", calls.at(1).action.value);
    const temporary = calls.at(calls.len - 1).submenu orelse return error.MissingTemporaryCalls;
    try std.testing.expect(!temporary.at(0).enabled);
    try std.testing.expectEqualStrings("/ghost/other", temporary.at(1).action.value);
    try std.testing.expectEqual(.call_temporary, temporary.at(1).action.kind);
    try std.testing.expectEqual(17, temporary.at(1).action.site_serial);
    o.resources = &.{.{ .id = "callghostrootbutton.visible", .value = "0" }};
    try std.testing.expect(find(rootList(&rows, &o), .call_ghost) == null);
}

test "temporary Ghost keep confirmation obeys function visibility and cannot be renamed by the Ghost" {
    var rows: Rows = undefined;
    var o = test_options;
    const resources = [_]t.Resource{
        .{ .id = "switchreloadtempghostbutton.caption", .value = "&Stay" },
        .{ .id = "switchreloadtempghostbutton.visible", .value = "0" },
    };
    o.resources = resources[0..1];
    o.popup_serial = 21;
    for ([_]bool{ false, true, true }, 0..) |temporary, i| {
        o.temporary = temporary;
        if (i == 2) o.resources = &resources;
        const functions = byLabel(rootList(&rows, &o), lang.text(.menu_functions)).?.submenu.?;
        const keep = byLabel(functions, "&Stay");
        if (i != 1) {
            try std.testing.expect(keep == null);
            continue;
        }
        const confirm = keep.?.submenu.?.at(0);
        try std.testing.expectEqual(.keep_temporary, confirm.action.kind);
        try std.testing.expectEqualStrings(lang.text(.menu_keep_temporary), confirm.label);
        try std.testing.expectEqual(21, confirm.action.site_serial);
    }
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
