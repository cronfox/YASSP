//! Per-Ghost shell lifetime and the handoff from playback to the UI. Expensive
//! image decoding belongs to Scene on the render thread, never to a timer tick.
const std = @import("std");
const t = @import("live_types.zig");
const relay = @import("relay.zig");
const Menu = @import("menu.zig");
const Player = @import("player.zig").Player;
const Wardrobe = @import("wardrobe.zig").Wardrobe;
const Settings = @import("settings.zig");
const preferences = @import("settings/personal.zig");
const Dress = preferences.Dress;
const Motion = @import("motion.zig").Motion;
const Moves = @import("window_move.zig").Moves;
const Groups = @import("window_groups.zig").Groups;
const Prompt = @import("prompt.zig").Prompt;
const Ghost = @import("ghost.zig").Ghost;
const sm = @import("surface/model.zig");
const pointer = @import("surface/pointer.zig");
const surface = @import("surface.zig");
const lists = @import("surface_lists.zig");
const charset = @import("charset.zig");
const library = @import("library.zig");
const Arena = std.heap.ArenaAllocator;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = t.Bytes;

const Outfit = struct {
    pool: Arena,
    definitions: sm.Shell,
    ids: t.SurfaceLists,
    descriptor: Bytes,
    pointer_state: pointer.State = .{},
    wardrobe: Wardrobe,
    characters: @import("property_metadata.zig").Characters,
    groups: Groups,
    motion: Motion = .{},
    poses: std.AutoHashMapUnmanaged(u32, i32) = .empty,
    dimensions: std.AutoHashMapUnmanaged(u64, t.Point) = .empty,

    fn load(io: Io, gpa: Allocator, shell: t.Pack, owner: Bytes) !Outfit {
        var pool = Arena.init(gpa);
        errdefer pool.deinit();
        const a = pool.allocator();
        var defs = try surface.readDefinitions(io, a, shell.path);
        const dir = try Io.Dir.openDirAbsolute(io, shell.path, .{ .iterate = true, .follow_symlinks = false });
        defer dir.close(io);
        const data = library.descriptor(io, a, dir) catch |err| switch (err) {
            error.FileNotFound => "",
            else => return err,
        };
        // Finish all allocations before moving the arena: its head can change
        // while decoding the descriptor or parsing a large bind menu.
        const text = try charset.text(a, data);
        const wardrobe = try Wardrobe.init(a, text);
        defs.pointer.defaults = pointer.descriptor(text);
        if (defs.pointer.defaults[0] == null) {
            if (library.childName(io, a, dir, "cursor.cur")) |name| defs.pointer.defaults[0] = name else |_| {}
        }
        const characters = try @import("property_metadata.zig").Characters.init(a, owner, text);
        const ids = try lists.shell(gpa, a, &defs);
        return .{ .pool = pool, .definitions = defs, .descriptor = text, .wardrobe = wardrobe, .characters = characters, .ids = ids, .groups = Groups.descriptor(text) };
    }

    fn deinit(self: *Outfit, gpa: Allocator) void {
        self.pointer_state.deinit(gpa);
        self.motion.deinit(gpa);
        self.pool.deinit();
    }
};

test "an outfit owns large converted descriptors through the last wardrobe allocation" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    const comment: [8192]u8 = @splat(0xb1);
    try tmp.dir.writeFile(io, .{
        .sub_path = "descript.txt",
        .data = "charset,Shift_JIS\n//" ++ &comment ++ "\nsakura.bindgroup0.name,hat,\x95\x5c\nseriko.zorder,2,1,0\nseriko.sticky-window,2,0\n",
    });
    var outfit = try Outfit.load(io, gpa, .{ .name = "Test", .path = path }, "");
    defer outfit.deinit(gpa);
    var scratch = Arena.init(gpa);
    defer scratch.deinit();
    const entries = try outfit.wardrobe.entries(scratch.allocator(), 0);
    try std.testing.expectEqual(1, entries.len);
    try std.testing.expect(std.mem.find(u8, entries[0].name, "表") != null);
    try std.testing.expectEqualSlices(u32, &.{ 2, 1, 0 }, outfit.groups.zorder.members(1));
    try std.testing.expectEqualSlices(u32, &.{ 2, 0 }, outfit.groups.sticky.members(0));
}

test "an installed remembered Shell with unreadable resources falls back to the Ghost's own Shell" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var scratch = Arena.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    try tmp.dir.createDirPath(io, "shell/master");
    try tmp.dir.createDirPath(io, "shell/large");
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/master/descript.txt", .data = "name,Day\nsakura.bindgroup1.name,Hat,Red\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/large/descript.txt", .data = "name,Night\n" });
    {
        const file = try tmp.dir.createFile(io, "shell/large/surfaces.txt", .{});
        defer file.close(io);
        try file.setLength(io, (8 << 20) + 1);
    }
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    const shells = try library.list(io, a, path, .shell);
    const night = library.match(shells, "Night").?;
    const day = library.match(shells, "Day").?;
    const g: Ghost = .{ .root = path, .name = "Test", .sakura = "A", .kero = "", .dll = "", .shell = day.path, .default_surface = 0, .charset = "UTF-8", .alpha = null };
    var bridge: relay.Bridge = .{
        .io = io,
        .gpa = gpa,
        .jobs = undefined,
        .config = .{
            .base = path,
            .headless = false,
            .trace = false,
            .identity = .{ .name = g.name, .sakura = g.sakura, .id = "test", .shell = night, .shells = shells, .balloon = .{ .name = "", .path = "" } },
            .personal = .{
                .shell = night.path,
                .dress = &.{.{ .shell = day.path, .scope = 0, .id = 1, .category = "Hat", .name = "Red", .selected = true }},
            },
        },
    };
    defer bridge.deinit();
    var stage = try Stage.init(&bridge, &g);
    defer stage.deinit();
    try std.testing.expectEqualStrings(day.path, stage.info.shell.path);
    try std.testing.expectEqualStrings("Day", stage.info.shell.name);
    try std.testing.expectEqualStrings("master", stage.info.shell.folder);
    var actor: t.Actor = .{};
    try stage.outfit.wardrobe.apply(a, &actor);
    try std.testing.expectEqualSlices(u32, &.{1}, actor.binds);
    // Only a remembered selection can fall back; explicit failures still propagate.
    bridge.config.personal.shell = "";
    try std.testing.expectError(error.FileTooBig, Stage.init(&bridge, &g));
}

test "disabling Ghost menus shows hidden shells and clothes without clearing Ghost policy" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "charset,UTF-8\nsakura.bindgroup0.name,hat,Red\n" });
    var scratch = Arena.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    const shell: t.Pack = .{ .name = "Day", .path = path };
    const g: Ghost = .{ .root = path, .name = "Test", .sakura = "A", .kero = "", .dll = "", .shell = path, .default_surface = 0, .charset = "UTF-8", .alpha = null };
    var bridge: relay.Bridge = .{
        .io = io,
        .gpa = gpa,
        .jobs = undefined,
        .config = .{
            .base = path,
            .headless = false,
            .trace = false,
            .identity = .{ .name = g.name, .sakura = g.sakura, .id = "test", .shell = shell, .shells = &.{shell}, .balloon = .{ .name = "", .path = "" } },
        },
    };
    defer bridge.deinit();
    var stage = try Stage.init(&bridge, &g);
    defer stage.deinit();
    var props: @import("runtime_properties.zig").Properties = .{};
    defer props.deinit(gpa);
    const vars = try props.variables(io, a, stage.info, .{}, "", .{ .player = &stage.player });
    for ([_]Bytes{ "currentghost.shelllist(Day).menu", "currentghost.sakura.bind.menu" }) |key| {
        _ = try props.command(gpa, a, .{ .kind = .set_property, .args = &.{ "set", "property", key, "hidden" } }, vars, undefined);
    }
    for ([_]bool{ false, true }) |enabled| {
        stage.ghost_menu = enabled;
        try stage.publish(&props, .{}, 0, &.{});
        var popup = bridge.take() orelse return error.MissingPopup;
        defer popup.memory.deinit();
        const count: usize = if (enabled) 0 else 1;
        try std.testing.expectEqual(count, popup.shells.len);
        try std.testing.expectEqual(count, popup.dress.len);
    }
}

fn copyPack(a: Allocator, pack: t.Pack) !t.Pack {
    var result: t.Pack = undefined;
    inline for (comptime std.meta.fieldNames(t.Pack)) |key| {
        if (comptime std.mem.eql(u8, key, "metadata")) {
            result.metadata = if (pack.metadata) |data| try data.copy(a) else null;
        } else @field(result, key) = try a.dupe(u8, @field(pack, key));
    }
    return result;
}

fn copyList(a: Allocator, items: []const t.Pack) ![]t.Pack {
    const out = try a.alloc(t.Pack, items.len);
    for (items, out) |pack, *item| item.* = try copyPack(a, pack);
    return out;
}

// Launch includes remembered menu choices; explicit overrides use the same
// fallback to the current profile's display defaults.
fn effectiveDisplay(settings: *const Settings, choices: anytype) relay.Display {
    var display = relay.Display.from(settings);
    inline for (comptime std.meta.fieldNames(relay.Display)) |field| {
        if (@field(choices, field)) |value| @field(display, field) = value;
    }
    return display;
}

pub const Stage = struct {
    bridge: *relay.Bridge,
    g: *const Ghost,
    info: t.Identity,
    catalog: Arena,
    last_installed: @import("appearance.zig").Installed,
    dress_pool: Arena,
    dress: std.ArrayList(Dress) = .empty,
    outfit: Outfit,
    ghost_cursors: pointer.Defaults = @splat(null),
    balloon_cursors: pointer.Defaults = @splat(null),
    cursor_pool: Arena,
    player: Player,
    balloon_metrics: @import("balloon/metrics.zig").Cache = .{},
    prompt: Prompt = .{},
    ghost_menu: bool,
    show_taskbar: bool,
    display: relay.Display,
    pinned: preferences.Pins,
    display_revision: Settings.DisplayRevision = .{},
    display_epoch: Settings.DisplayRevision = .{},
    dirty: bool = true,
    reset: bool = false,
    reset_balloons: bool = false,
    minimize: bool = false,
    moves: Moves = .{},
    groups: Groups = .{},
    shell_modes: @import("surface/selection.zig").Modes = .{},
    generation: u64 = 1,
    revision: u64 = 0,
    shell_revision: u64 = 0,
    waiting: ?union(enum) { animation: struct { scope: u32, id: u32 }, movement: u64, sound: u64 } = null,

    /// An implicit master Shell without a named descriptor can be used by
    /// its Ghost even though it isn't a selectable catalog item.
    pub fn defaultShell(g: *const Ghost, shells: []const t.Pack) t.Pack {
        return library.match(shells, g.shell) orelse .{
            .name = g.shell_name,
            .path = g.shell,
            .folder = std.fs.path.basename(g.shell),
        };
    }

    pub fn init(bridge: *relay.Bridge, g: *const Ghost) !Stage {
        var info = bridge.config.identity;
        info.charset = g.charset;
        var catalog = Arena.init(bridge.gpa);
        errdefer catalog.deinit();
        if (bridge.config.discover_inventory) {
            const a = catalog.allocator();
            const data = try library.inventory(bridge.io, a, bridge.config.base);
            data.apply(&info);
            info.shells = try library.list(bridge.io, a, g.root, .shell);
        }
        const settings = &bridge.config.settings;
        const personal = &bridge.config.personal;
        var outfit = Outfit.load(bridge.io, bridge.gpa, info.shell, g.balloon_descriptor) catch |err| fallback: {
            if (err == error.OutOfMemory or err == error.Canceled) return err;
            // A valid catalog descriptor doesn't guarantee readable resources.
            // Only undo an actual preference; never open a stored path directly.
            if (!library.samePath(info.shell.path, personal.shell) or library.samePath(info.shell.path, g.shell)) return err;
            info.shell = defaultShell(g, info.shells);
            break :fallback try Outfit.load(bridge.io, bridge.gpa, info.shell, g.balloon_descriptor);
        };
        errdefer outfit.deinit(bridge.gpa);
        info.surfaces = outfit.ids;
        info.balloon_ids = try lists.balloon(bridge.io, bridge.gpa, info.balloon.path);
        outfit.wardrobe.restore(info.shell.path, personal.dress);
        var player = Player.init(bridge.gpa, g.default_surface, g.partner_surface);
        player.configure(settings);
        var stage = Stage{
            .ghost_cursors = pointer.descriptor(g.balloon_descriptor),
            .cursor_pool = .init(bridge.gpa),
            .bridge = bridge,
            .g = g,
            .ghost_menu = settings.ghost_menu,
            .show_taskbar = settings.show_taskbar,
            .display = effectiveDisplay(settings, personal),
            .pinned = personal.pinned,
            .display_revision = settings.display_revision,
            .info = info,
            .catalog = catalog,
            .last_installed = bridge.config.last_installed,
            .dress_pool = .init(bridge.gpa),
            .outfit = outfit,
            .player = player,
        };
        stage.loadBalloonCursors();
        return stage;
    }

    pub fn loadBalloonCursors(self: *Stage) void {
        _ = self.cursor_pool.reset(.free_all);
        self.balloon_cursors = @splat(null);
        defer self.outfit.pointer_state.balloon(self.balloon_cursors);
        if (self.info.balloon.path.len == 0) return;
        const io = self.bridge.io;
        const a = self.cursor_pool.allocator();
        const dir = Io.Dir.openDirAbsolute(io, self.info.balloon.path, .{ .iterate = true, .follow_symlinks = false }) catch return;
        defer dir.close(io);
        const bytes = library.descriptor(io, a, dir) catch return;
        self.balloon_cursors = pointer.descriptor(charset.text(a, bytes) catch return);
    }

    pub fn pointerState(self: *Stage) *pointer.State {
        const state = &self.outfit.pointer_state;
        state.bind(&self.outfit.definitions.pointer, self.ghost_cursors);
        return state;
    }

    pub fn applyGhostOptions(self: *Stage, settings: *const Settings, edit: preferences.DisplayEdit, epoch: Settings.DisplayRevision) void {
        edit.updatePins(&self.pinned);
        self.display_revision = settings.display_revision;
        self.display_epoch = epoch;
        const display = effectiveDisplay(settings, &edit.values);
        inline for (comptime std.meta.fieldNames(relay.Display)) |field| {
            if (@field(edit.fields, field) and @field(self.display, field) != @field(display, field)) {
                @field(self.display, field) = @field(display, field);
                self.dirty = true;
            }
        }
    }

    pub fn applySettings(self: *Stage, update: *const relay.SettingsUpdate) void {
        const settings = &update.settings;
        self.display_revision = settings.display_revision;
        self.ghost_menu = settings.ghost_menu;
        if (self.show_taskbar != settings.show_taskbar) {
            self.show_taskbar = settings.show_taskbar;
            self.dirty = true;
        }
        self.player.configure(settings);
        inline for (comptime std.meta.fieldNames(relay.Display)) |field| {
            if (@field(update.changed, field) and !@field(self.pinned, field)) {
                @field(self.display, field) = @field(settings, field);
                self.dirty = true;
            }
        }
    }

    pub fn deinit(self: *Stage) void {
        self.shell_modes.deinit(self.bridge.gpa);
        self.moves.discard(self.bridge.gpa);
        self.prompt.deinit(self.bridge.gpa);
        self.player.deinit();
        self.outfit.deinit(self.bridge.gpa);
        self.bridge.gpa.free(self.info.balloon_ids);
        self.catalog.deinit();
        self.dress_pool.deinit();
        self.cursor_pool.deinit();
    }

    pub fn refresh(self: *Stage, snapshot: ?*const t.Inventory, installed: @import("nar/types.zig").Result) !void {
        var next = Arena.init(self.bridge.gpa);
        errdefer next.deinit();
        const a = next.allocator();
        const io = self.bridge.io;
        const base = self.bridge.config.base;
        var info = self.info;
        // Supervisor refreshes borrow the IPC frame. A live Explorer choice
        // instead needs fresh disk data to reject a stale selection.
        if (snapshot) |data| {
            info.installed = try copyList(a, data.ghosts);
            info.balloons = try copyList(a, data.balloons);
            info.headlines = try copyList(a, data.headlines);
            info.plugins = try copyList(a, data.plugins);
            inline for (comptime std.meta.fieldNames(t.PackagePaths)) |key| {
                const values = try a.dupe(Bytes, @field(data.paths, key));
                for (values) |*value| value.* = try a.dupe(u8, value.*);
                @field(info.paths, key) = values;
            }
        } else {
            const data = try library.inventory(io, a, base);
            data.apply(&info);
        }
        info.shells = try library.list(io, a, self.g.root, .shell);
        info.shell = library.match(info.shells, info.shell.path) orelse try copyPack(a, info.shell);
        info.balloon = library.match(info.balloons, info.balloon.path) orelse try copyPack(a, info.balloon);
        self.last_installed = try self.last_installed.updated(a, installed);
        self.catalog.deinit();
        self.catalog = next;
        self.info = info;
        self.balloon_metrics = .{};
        self.dirty = true;
    }

    /// Launch choices live with Config. Only a manual edit needs a mutable
    /// list, and new descriptor strings must survive both Shell and catalog changes.
    pub fn rememberDress(self: *Stage, choice: Dress) !void {
        const a = self.dress_pool.allocator();
        if (self.dress.items.len == 0) try self.dress.appendSlice(a, self.bridge.config.personal.dress);
        var path: ?Bytes = null;
        var replace: ?usize = null;
        for (self.dress.items, 0..) |old, i| {
            if (!library.samePath(old.shell, choice.shell)) continue;
            path = old.shell;
            if (old.scope != choice.scope or old.id != choice.id) continue;
            if (std.mem.eql(u8, old.category, choice.category) and std.mem.eql(u8, old.name, choice.name)) {
                var updated = self.dress.orderedRemove(i);
                updated.selected = choice.selected;
                updated.clear_category = choice.clear_category;
                self.dress.appendAssumeCapacity(updated);
                return;
            }
            replace = i;
            break;
        }
        var saved = choice;
        saved.shell = path orelse try a.dupe(u8, choice.shell);
        saved.category = try a.dupe(u8, choice.category);
        saved.name = try a.dupe(u8, choice.name);
        if (replace) |i| _ = self.dress.orderedRemove(i);
        try self.dress.append(a, saved);
    }

    pub fn changeBalloon(self: *Stage, pack: t.Pack) !void {
        const ids = try lists.balloon(self.bridge.io, self.bridge.gpa, pack.path);
        self.bridge.gpa.free(self.info.balloon_ids);
        self.info.balloon_ids = ids;
        self.info.balloon = pack;
        self.loadBalloonCursors();
        self.balloon_metrics = .{};
        self.dirty = true;
    }

    pub fn changeShell(self: *Stage, a: Allocator, pack: t.Pack, now: u64) !void {
        var fresh = try Outfit.load(self.bridge.io, self.bridge.gpa, pack, self.g.balloon_descriptor);
        fresh.wardrobe.restore(pack.path, if (self.dress.items.len == 0) self.bridge.config.personal.dress else self.dress.items);
        self.outfit.deinit(self.bridge.gpa);
        self.outfit = fresh;
        self.balloon_metrics = .{};
        self.outfit.pointer_state.balloon(self.balloon_cursors);
        self.info.shell = pack;
        self.info.surfaces = fresh.ids;
        self.shell_revision +%= 1;
        self.moves.discard(self.bridge.gpa);
        self.waiting = null;
        try self.activate(a, now);
    }

    pub fn activate(self: *Stage, a: Allocator, now: u64) !void {
        for (try self.player.actors(a)) |actor| try self.pose(a, actor.scope, actor.surface, now);
    }

    pub fn pose(self: *Stage, a: Allocator, scope: u32, id: i32, now: u64) !void {
        const def = if (id >= 0) self.outfit.definitions.surfaces.getPtr(@intCast(id)) else null;
        try self.outfit.motion.setSurface(self.bridge.gpa, scope, def, now);
        try self.outfit.poses.put(self.outfit.pool.allocator(), scope, id);
        try self.applyBinds(a, scope, now);
    }

    pub fn applyBinds(self: *Stage, a: Allocator, scope: u32, now: u64) !void {
        var actor: t.Actor = .{ .scope = scope };
        try self.outfit.wardrobe.apply(a, &actor);
        self.outfit.motion.setBinds(scope, actor.binds, now);
        self.dirty = true;
    }

    /// Surface-change events need the true unscaled dimensions even in an
    /// unattended session. Measure once per new logical pose, never per glyph.
    pub fn dimensions(self: *Stage, scope: u32, id: i32) !t.Point {
        if (id < 0) return .{};
        const key = (@as(u64, scope) << 32) | @as(u32, @intCast(id));
        if (self.outfit.dimensions.get(key)) |point| return point;
        var scratch = Arena.init(self.bridge.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        var actor: t.Actor = .{ .scope = scope };
        try self.outfit.wardrobe.apply(a, &actor);
        const view = surface.renderWithOptions(self.bridge.io, a, self.info.shell.path, @intCast(id), .{
            .scope = scope,
            .defaults = false,
            .binds = actor.binds,
            .unbinds = actor.unbinds,
            .frames = try self.outfit.motion.frames(a, scope),
        }, .{ .alpha = self.g.alpha, .paint_black = self.g.paint_black }) catch |err| switch (err) {
            error.SurfaceNotFound, error.FileNotFound => return .{},
            else => return err,
        };
        const point: t.Point = .{ .x = @intCast(view.bitmap.width), .y = @intCast(view.bitmap.height) };
        if (self.outfit.dimensions.count() >= 512) self.outfit.dimensions.clearRetainingCapacity();
        try self.outfit.dimensions.put(self.outfit.pool.allocator(), key, point);
        return point;
    }

    pub fn animation(self: *Stage, c: t.Control, now: u64) !void {
        if (c.args.len == 0) return;
        const motion = &self.outfit.motion;
        if (c.args.len >= 3 and std.mem.eql(u8, c.args[0], "anim")) {
            const action = c.args[1];
            if (std.mem.eql(u8, action, "pause")) {
                motion.pause(c.scope, c.value, now);
            } else if (std.mem.eql(u8, action, "resume")) {
                motion.unpause(c.scope, c.value, now);
            } else if (std.mem.eql(u8, action, "offset")) {
                if (c.args.len < 5) return;
                const id = motion.resolveId(c.scope, c.value) orelse return;
                for (c.args[3..5]) |axis| if (std.mem.findScalar(u8, axis, '_') != null) return;
                try motion.setOffset(c.scope, id, .{
                    .x = std.fmt.parseInt(i32, c.args[3], 10) catch return,
                    .y = std.fmt.parseInt(i32, c.args[4], 10) catch return,
                }, self.outfit.wardrobe.hasGroup(c.scope, id));
            } else if (std.mem.eql(u8, action, "clear") or std.mem.eql(u8, action, "stop")) {
                motion.stop(c.scope, c.value);
            }
        } else {
            const only_wait = c.args.len >= 2 and std.mem.eql(u8, c.args[0], "animation") and std.mem.eql(u8, c.args[1], c.value);
            if (!only_wait) try motion.trigger(self.bridge.gpa, c.scope, c.value, now);
            if (only_wait or (c.args.len >= 2 and std.mem.eql(u8, c.args[1], "wait"))) {
                const id = motion.resolveId(c.scope, c.value) orelse return;
                self.waiting = .{ .animation = .{ .scope = c.scope, .id = id } };
            }
        }
        self.dirty = true;
    }

    pub fn ready(self: *Stage, now: u64) bool {
        // This gate survives a talk interruption, unlike the synchronous
        // wait below: the display still owes the previous move's result.
        if (self.moves.stopping()) return false;
        if (self.waiting) |wait| {
            switch (wait) {
                .animation => |anim| {
                    var buf: [10]u8 = undefined;
                    const id = std.fmt.bufPrint(&buf, "{d}", .{anim.id}) catch unreachable;
                    if (self.outfit.motion.running(anim.scope, id)) return false;
                },
                .movement => |serial| if (self.moves.running(serial)) return false,
                .sound => |serial| if (self.bridge.sound.waiting(self.bridge.io, serial)) return false,
            }
            self.waiting = null;
            self.player.due = @max(self.player.due, now);
        }
        return true;
    }

    pub fn start(self: *Stage, script: Bytes, external: bool, now: u64) !void {
        try self.player.start(script, external, now);
        self.generation +%= 1;
        self.waiting = null;
        self.outfit.motion.interruptTalk();
    }

    pub fn clearBalloonCaption(self: *Stage, kind: @import("balloon/captions.zig").Kind) void {
        // An SSTP or update notification may not start a new talk. In that
        // case there is no player step to invalidate the published frame.
        const before = self.player.revision;
        self.player.clearBalloonCaption(kind);
        if (self.player.revision != before) self.dirty = true;
    }

    pub fn clear(self: *Stage) void {
        self.player.clear();
        self.dirty = true;
        self.generation +%= 1;
        self.waiting = null;
        self.outfit.motion.interruptTalk();
    }

    pub fn updateSpeech(self: *Stage, now: u64, finished: bool) void {
        if (self.player.revision == self.revision and !finished) return;
        self.revision = self.player.revision;
        self.dirty = true;
        for (self.player.scopes[0..self.player.count]) |*scope| {
            if (scope.spoken) |count| {
                self.outfit.motion.talk(scope.id, count, now);
                scope.spoken = null;
            }
            if (finished) self.outfit.motion.endTalk(scope.id, now);
        }
        if (finished) self.outfit.motion.yenE(now);
    }

    pub fn publish(self: *Stage, properties: *const @import("runtime_properties.zig").Properties, popup: ?t.Point, scope: u32, resources: []const t.Resource) !void {
        if (self.bridge.config.headless or (!self.dirty and popup == null)) return;
        var data = relay.Snapshot{
            .memory = .init(self.bridge.gpa),
            .shell = self.info.shell,
            .balloon = self.info.balloon,
            .scene = .{ .actors = &.{}, .shell = self.info.shell.path, .shell_revision = self.shell_revision, .balloon = self.info.balloon.path, .alpha = self.g.alpha, .paint_black = self.g.paint_black, .no_move = self.g.no_move, .shell_scale = self.display.shell_scale, .balloon_scale = self.display.balloon_scale },
            .generation = self.generation,
            .pointer_version = self.outfit.pointer_state.version,
            .input = self.prompt.active() and self.player.balloon_lock == .unlocked,
            .topmost = self.display.topmost,
            .show_taskbar = self.show_taskbar,
            .reset = self.reset,
            .reset_balloons = self.reset_balloons,
            .minimize = self.minimize,
            .groups = self.groups.resolve(&self.outfit.groups),
        };
        errdefer data.memory.deinit();
        const a = data.memory.allocator();
        // A package refresh may retire a catalog while a frame or submenu
        // is still on screen. Only popup frames need the full catalog.
        data.shell = try copyPack(a, self.info.shell);
        data.balloon = try copyPack(a, self.info.balloon);
        data.scene.shell = data.shell.path;
        data.scene.balloon = data.balloon.path;
        data.scene.shell_locked = self.player.shell_lock != .unlocked;
        data.scene.balloon_locked = self.player.balloon_lock != .unlocked;
        data.scene.autoscroll = self.player.autoscroll;
        data.scene.ghost_descriptor = self.g.balloon_descriptor;
        data.scene.master = self.g.master;
        data.scene.moves = try self.moves.snapshot(a);
        data.scene.collision_mode = self.shell_modes.collision_mode;
        const actors = try self.player.actors(a);
        if (data.input) {
            data.editor_serial = self.prompt.serial;
            try self.prompt.appendEditor(a, &actors[0]);
            actors[0].online = self.player.online_mode;
        }
        for (actors) |*actor| {
            // The UI owns the last displayed pixels. Do not copy intermediate
            // animation frames or rich text which cannot be presented.
            if (data.scene.balloon_locked) {
                actor.text = "";
                actor.spans = &.{};
                actor.links = &.{};
            }
            if (try self.shell_modes.publish(a, actor)) continue;
            if (!data.scene.shell_locked) {
                try self.outfit.wardrobe.apply(a, actor);
                actor.frames = try self.outfit.motion.frames(a, actor.scope);
            }
        }
        data.scene.actors = actors;
        if (popup) |point| {
            data.popup = .{ .point = point, .scope = scope, .ghost_menu = self.ghost_menu, .dialogue_mode = self.player.dialogue_mode };
            if (self.player.dialogue_mode == .normal) {
                var shells: std.ArrayList(t.Pack) = .empty;
                for (self.info.shells) |pack| {
                    if (self.ghost_menu and !properties.shellVisible(pack)) continue;
                    try shells.append(a, try copyPack(a, pack));
                }
                data.ghosts = try copyList(a, self.info.installed);
                data.balloons = try copyList(a, self.info.balloons);
                data.shells = shells.items;
                var dress: std.ArrayList(Menu.Dress) = .empty;
                const owner = Menu.dressScope(resources, scope);
                const mode = properties.dressMode(self.info.shell, owner, &self.outfit.characters);
                const entries = if (self.ghost_menu and mode == .hidden) &.{} else try self.outfit.wardrobe.menuEntries(a, owner, self.ghost_menu and mode == .auto);
                for (entries) |item| {
                    try dress.append(a, .{
                        .id = item.id,
                        .name = try a.dupe(u8, item.name),
                        .enabled = item.enabled,
                        .thumbnail = try a.dupe(u8, item.thumbnail),
                    });
                }
                data.dress = dress.items;
            }
            const theme = try a.alloc(t.Resource, resources.len);
            for (resources, theme) |item, *dest| dest.* = .{ .id = try a.dupe(u8, item.id), .value = try a.dupe(u8, item.value) };
            data.resources = theme;
        }
        try data.freeze(actors);
        self.bridge.publish(data);
        self.dirty = false;
        self.reset = false;
        self.reset_balloons = false;
        self.minimize = false;
    }
};
