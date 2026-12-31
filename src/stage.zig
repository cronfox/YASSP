//! Per-Ghost shell lifetime and the handoff from playback to the UI. Expensive
//! image decoding belongs to Scene on the render thread, never to a timer tick.
const std = @import("std");
const t = @import("live_types.zig");
const relay = @import("relay.zig");
const Menu = @import("menu.zig");
const biff = @import("session/biff.zig");
const Player = @import("player.zig").Player;
const Wardrobe = @import("stage/wardrobe.zig").Wardrobe;
const Characters = @import("library/metadata.zig").Characters;
const Settings = @import("settings.zig");
const preferences = @import("settings/personal.zig");
const Dress = preferences.Dress;
const Motion = @import("stage/motion.zig").Motion;
const Moves = @import("desktop/window_move.zig").Moves;
const Groups = @import("desktop/window_groups.zig").Groups;
const Prompt = @import("prompt.zig").Prompt;
const ghost = @import("ghost.zig");
const Ghost = ghost.Ghost;
const Selection = @import("stage/reload.zig").Selection;
const sm = @import("surface/model.zig");
const pointer = @import("surface/pointer.zig");
const surface = @import("surface.zig");
const lists = @import("surface/lists.zig");
const charset = @import("charset.zig");
const lang = @import("i18n.zig");
const library = @import("library.zig");
const Arena = std.heap.ArenaAllocator;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = t.Bytes;
const Trace = @import("runtime_log.zig").Trace;

fn descriptor(io: Io, a: Allocator, path: Bytes, shell_cursors: ?*pointer.Defaults) !Bytes {
    const dir = try Io.Dir.openDirAbsolute(io, path, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    const data = library.descriptor(io, a, dir) catch |err| blk: {
        if (shell_cursors != null and err == error.FileNotFound) break :blk "";
        return err;
    };
    const text = try charset.text(a, data);
    if (shell_cursors) |cursors| {
        cursors.* = pointer.descriptor(text);
        if (cursors[0] == null) {
            if (library.childName(io, a, dir, "cursor.cur")) |name| cursors[0] = name else |_| {}
        }
    }
    return text;
}

const Outfit = struct {
    pool: Arena,
    resources: *surface.Live,
    definitions: sm.Shell,
    ids: t.SurfaceLists,
    render_policy: sm.RenderPolicy = .{},
    descriptor: Bytes,
    pointer_state: pointer.State = .{},
    wardrobe_pool: Arena,
    wardrobe: Wardrobe,
    characters: Characters,
    groups: Groups,
    motion: Motion = .{},
    poses: std.AutoHashMapUnmanaged(u32, i32) = .empty,
    dimensions: std.AutoHashMapUnmanaged(u64, t.Point) = .empty,

    fn load(io: Io, gpa: Allocator, shell: t.Pack, owner: ?Bytes) !Outfit {
        var pool = Arena.init(gpa);
        errdefer pool.deinit();
        const a = pool.allocator();
        var defs: sm.Shell = undefined;
        const resources = try surface.Live.open(io, gpa, shell.path, .catalog, &defs);
        errdefer resources.deinit();
        var wardrobe_pool = Arena.init(gpa);
        errdefer wardrobe_pool.deinit();
        const text = try descriptor(io, wardrobe_pool.allocator(), shell.path, &defs.pointer.defaults);
        const wardrobe = try Wardrobe.init(wardrobe_pool.allocator(), text);
        const characters: Characters = if (owner) |data| try Characters.init(wardrobe_pool.allocator(), data, text) else .{};
        const ids = try lists.shell(gpa, a, &defs);
        return .{ .pool = pool, .resources = resources, .definitions = defs, .wardrobe_pool = wardrobe_pool, .descriptor = text, .wardrobe = wardrobe, .characters = characters, .ids = ids, .groups = Groups.descriptor(text) };
    }

    fn deinit(self: *Outfit, gpa: Allocator) void {
        self.pointer_state.deinit(gpa);
        self.motion.deinit(gpa);
        self.resources.deinit();
        self.wardrobe_pool.deinit();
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

test "Stage dimensions discover late artwork and discard decoded pixels on a descriptor artwork change" {
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const path = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "name,Test\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\surface7
        \\{
        \\}
        \\surface8
        \\{
        \\element1,overlay,surface7.png,0,0
        \\}
    });
    try tmp.dir.setTimestamps(io, ".", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 1_000_000_000 } } });
    const pack: t.Pack = .{ .name = "Test", .path = path };
    const g: Ghost = .{ .root = path, .name = "Test", .sakura = "A", .kero = "", .dll = "", .shell = path, .default_surface = 0, .charset = "UTF-8", .alpha = "full" };
    var bridge: relay.Bridge = .{
        .io = io,
        .gpa = gpa,
        .jobs = undefined,
        .config = .{
            .base = path,
            .headless = false,
            .trace = false,
            .identity = .{ .name = g.name, .sakura = g.sakura, .id = "test", .shell = pack, .shells = &.{pack}, .balloon = .{ .name = "", .path = "" } },
        },
    };
    defer bridge.deinit();
    var stage = try Stage.init(&bridge, &g);
    defer stage.deinit();
    const image = @import("surface/image.zig");
    for ([_]u32{ 3, 5 }) |width| {
        const bitmap = try sm.Bitmap.init(a, width, 2);
        @memset(bitmap.pixels, .{ .r = 255, .g = 0, .b = 0, .a = 255 });
        try tmp.dir.writeFile(io, .{ .sub_path = "surface7.png", .data = try image.encode(a, bitmap) });
        if (width == 5) {
            try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "name,Test\ndisable.onmousemove,1\n" });
            try stage.reread(a, .{ .shell = true }, .descriptors, 1);
        }
        try std.testing.expectEqual(@as(i32, @intCast(width)), (try stage.dimensions(0, 7)).x);
    }
    // The element alone would render successfully with the wrong width.
    const base = try sm.Bitmap.init(a, 9, 2);
    @memset(base.pixels, .{ .r = 0, .g = 0, .b = 255, .a = 255 });
    try tmp.dir.writeFile(io, .{ .sub_path = "surface8.png", .data = try image.encode(a, base) });
    try tmp.dir.setTimestamps(io, ".", .{ .modify_timestamp = .{ .new = .{ .nanoseconds = 2_000_000_000 } } });
    try std.testing.expectEqual(9, (try stage.dimensions(0, 8)).x);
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
        try file.setLength(io, 1 << 30);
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

test "an embedded terminator attributes only the final snapshot, not later idle redraws" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const path = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(path);
    const shell: t.Pack = .{ .name = "Test", .path = path };
    const g: Ghost = .{ .root = path, .name = "Test", .sakura = "A", .kero = "", .dll = "", .shell = path, .default_surface = 0, .charset = "UTF-8", .alpha = null };
    var bridge: relay.Bridge = .{
        .io = io,
        .gpa = gpa,
        .jobs = .empty,
        .config = .{
            .base = path,
            .headless = false,
            .trace = false,
            .identity = .{ .name = g.name, .sakura = g.sakura, .id = "test", .shell = shell, .balloon = .{ .name = "", .path = "" } },
        },
    };
    defer bridge.deinit();
    var stage = try Stage.init(&bridge, &g);
    defer stage.deinit();
    try stage.start("\\_q\\![embed,Inner]tail", false, 0);
    stage.player.attachTrace(.{ .flow = 8, .exchange = 80 });
    try std.testing.expect((try stage.player.step(0)).? == .directive);
    try stage.player.embed("inner\\e", false, false);
    stage.player.attachTrace(.{ .flow = 8, .exchange = 81 });
    try std.testing.expect((try stage.player.step(0)).? == .finished);
    try stage.updateSpeech(0, true);
    try stage.publish(&.{}, null, 0, &.{});
    var last = bridge.take() orelse return error.MissingSnapshot;
    defer last.memory.deinit();
    try std.testing.expectEqualStrings("inner", last.scene.actors[0].text);
    try std.testing.expectEqual(81, last.trace.exchange);
    stage.dirty = true;
    try stage.publish(&.{}, null, 0, &.{});
    var idle = bridge.take() orelse return error.MissingSnapshot;
    defer idle.memory.deinit();
    try std.testing.expectEqual(0, idle.trace.flow);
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
    var props: @import("session/properties.zig").Properties = .{};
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
    last_installed: @import("stage/appearance.zig").Installed,
    appearance_pool: ?Arena = null,
    dress_pool: Arena,
    dress: std.ArrayList(Dress) = .empty,
    movement_edits: std.ArrayList(preferences.ShellMovement) = .empty,
    drag: t.DragPolicy = .{},
    render_edits: std.ArrayList(preferences.ShellRender) = .empty,
    outfit: Outfit,
    ghost_cursors: pointer.Defaults = @splat(null),
    balloon_cursors: pointer.Defaults = @splat(null),
    cursor_pool: Arena,
    player: Player,
    balloon_metrics: @import("balloon/metrics.zig").Cache = .{},
    balloon_frame: u32 = 0,
    prompt: Prompt = .{},
    ghost_menu: bool,
    temporary: bool = false,
    mail_menu: biff.Menu = .{},
    language: lang.Code,
    encoding: ?charset.Fallback,
    quiet: bool,
    developer: bool,
    show_taskbar: bool,
    talk_options: t.TalkOptions,
    manager_proxy: ?bool = null,
    display: relay.Display,
    talk_window: t.TalkWindow = .{},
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
    artwork_revision: u64 = 0,
    waiting: ?union(enum) { animation: struct { scope: u32, id: u32 }, movement: u64, sound: @import("sound/engine.zig").Wait } = null,
    gate: ?Gate = null,
    gate_since: u64 = 0,
    publications: FrameSample = .{},

    const Gate = enum { stopping, animation, movement, sound };

    /// Publication and presentation run on different threads. Sample each
    /// separately: relay may coalesce frames, and the desktop can repaint
    /// without a new snapshot. Always report a new producing exchange.
    pub const FrameSample = struct {
        generation: u64 = 0,
        flow: u64 = 0,
        exchange: u64 = 0,
        next_ms: u64 = 0,
        skipped: usize = 0,

        pub fn take(self: *FrameSample, io: Io, trace: Trace, generation: u64, force: bool) ?usize {
            if (!trace.verbose()) return null;
            const now = relay.time(io);
            const same = self.generation == generation and self.flow == trace.flow and self.exchange == trace.exchange;
            if (same and !force and now < self.next_ms) {
                self.skipped +|= 1;
                return null;
            }
            const skipped = self.skipped;
            self.* = .{
                .generation = generation,
                .flow = trace.flow,
                .exchange = trace.exchange,
                .next_ms = now +| @as(u64, if (trace.flow == 0) 1000 else 250),
            };
            return skipped;
        }
    };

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
        info.ghost_dir = g.descriptorDir();
        var catalog = Arena.init(bridge.gpa);
        errdefer catalog.deinit();
        if (bridge.config.discover_inventory) {
            const a = catalog.allocator();
            const data = try library.inventory(bridge.io, a, bridge.config.base);
            data.apply(&info);
            try library.scopeBalloons(bridge.io, a, bridge.config.base, g.root, &info);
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
        outfit.render_policy = preferences.ShellRender.findIn(personal.shell_render, info.shell.path) orelse .{};
        var player = Player.init(bridge.gpa, g.default_surface, g.partner_surface);
        player.background_trace = bridge.journal.trace();
        player.configure(settings);
        var stage = Stage{
            .ghost_cursors = pointer.descriptor(g.balloon_descriptor),
            .cursor_pool = .init(bridge.gpa),
            .bridge = bridge,
            .g = g,
            .ghost_menu = settings.ghost_menu,
            .language = settings.language,
            .encoding = g.encoding,
            .quiet = personal.quiet,
            .developer = settings.developer,
            .temporary = bridge.config.temporary,
            .show_taskbar = settings.show_taskbar,
            .talk_options = personal.talk,
            .manager_proxy = bridge.config.manager_proxy,
            .display = effectiveDisplay(settings, personal),
            .drag = .{ .movement = personal.movementFor(info.shell.path), .balloon_correction = personal.balloon_correction },
            .talk_window = personal.talk_window,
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
        const text = @import("balloon/descriptor.zig").decode(a, bytes) catch return;
        self.balloon_cursors = pointer.descriptor(@import("balloon/descriptor.zig").cleanText(a, text) catch return);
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
        self.language = settings.language;
        self.developer = settings.developer;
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
        self.mail_menu.deinit();
        self.shell_modes.deinit(self.bridge.gpa);
        self.moves.discard(self.bridge.gpa);
        self.prompt.deinit(self.bridge.gpa);
        self.player.deinit();
        self.outfit.deinit(self.bridge.gpa);
        self.bridge.gpa.free(self.info.balloon_ids);
        if (self.appearance_pool) |*pool| pool.deinit();
        self.catalog.deinit();
        self.dress_pool.deinit();
        self.cursor_pool.deinit();
    }

    const ReloadMode = union(enum) {
        descriptors,
        shell,
        ghost: struct { synthesis: bool },
    };

    /// Build the replacement in separate arenas before retiring any active
    /// resources. A descriptor refresh does not reparse surfaces or reset motion.
    pub fn reread(self: *Stage, scratch: Allocator, selection: Selection, mode: ReloadMode, now: u64) !void {
        const io = self.bridge.io;
        const gpa = self.bridge.gpa;
        const base = self.bridge.config.base;
        var next = Arena.init(gpa);
        defer next.deinit();
        const a = next.allocator();
        var info = self.info;
        const inventory = try library.reloadInventory(io, a, base, selection, .{
            .ghosts = info.installed,
            .balloons = info.balloons,
            .headlines = info.headlines,
            .plugins = info.plugins,
            .paths = info.paths,
        });
        inventory.apply(&info);
        // Unselected categories already contain the previous private entries.
        if (selection.balloon) try library.scopeBalloons(io, a, base, self.g.root, &info);
        const installed = try self.last_installed.updated(a, .{ .items = &.{} });
        info.shells = if (selection.shell) try library.list(io, a, self.g.root, .shell) else try library.copyList(a, info.shells);
        info.shell = library.match(info.shells, info.shell.path) orelse try library.copyPack(a, info.shell);
        info.balloon = try self.refreshedBalloon(a, &info, selection.balloon);

        // Character names borrow descriptor bytes. When replacing the Ghost
        // arena, build them only from the replacement, even on a Shell reload.
        const refresh_appearance = selection.ghost or (selection.shell and self.g.balloon_descriptor.len != 0);
        const owner = if (refresh_appearance) null else self.g.balloon_descriptor;
        var fresh: ?Outfit = if (mode != .descriptors) try Outfit.load(io, gpa, info.shell, owner) else null;
        defer if (fresh) |*outfit| outfit.deinit(gpa);
        var wardrobe_pool = Arena.init(gpa);
        defer wardrobe_pool.deinit();
        var cursors: pointer.Defaults = undefined;
        const text = if (fresh) |*outfit| outfit.descriptor else if (selection.shell)
            try descriptor(io, wardrobe_pool.allocator(), info.shell.path, &cursors)
        else
            self.outfit.descriptor;
        var wardrobe: Wardrobe = undefined;
        if (selection.shell) {
            if (try ghost.descriptorName(scratch, text)) |name| info.shell.name = try a.dupe(u8, name);
            const choices = if (self.dress.items.len == 0) self.bridge.config.personal.dress else self.dress.items;
            if (fresh) |*outfit| {
                outfit.wardrobe.restore(info.shell.path, choices);
                outfit.render_policy = self.outfit.render_policy;
            } else {
                wardrobe = try Wardrobe.init(wardrobe_pool.allocator(), text);
                wardrobe.restore(info.shell.path, choices);
            }
        }
        const balloon_ids = if (selection.balloon) try lists.balloon(io, gpa, info.balloon.path) else null;
        var pending_ids = balloon_ids;
        defer if (pending_ids) |ids| gpa.free(ids);
        if (refresh_appearance) {
            var memory = Arena.init(gpa);
            errdefer memory.deinit();
            const updated = try memory.allocator().create(Ghost);
            updated.* = try ghost.appearance(io, memory.allocator(), self.g, if (selection.ghost) null else self.g.balloon_descriptor, text);
            info.name = updated.name;
            info.sakura = updated.sakura;
            info.kero = updated.kero;
            info.selfname2 = updated.selfname2;
            info.ghost_dir = updated.descriptorDir();
            info.metadata = try library.ghostMetadata(io, memory.allocator(), scratch, info.installed, null, updated);
            const target = if (fresh) |*outfit| outfit else &self.outfit;
            target.characters = try Characters.init(memory.allocator(), updated.balloon_descriptor, text);
            if (self.appearance_pool) |*old| old.deinit();
            self.appearance_pool = memory;
            self.g = updated;
            self.ghost_cursors = pointer.descriptor(updated.balloon_descriptor);
            self.player.defaults = .{ std.math.cast(i32, updated.default_surface) orelse -1, if (updated.partner_surface) |id| std.math.cast(i32, id) orelse -1 else -1 };
            self.outfit.dimensions.clearRetainingCapacity();
        } else if (selection.shell and fresh == null) {
            self.outfit.characters = try Characters.init(wardrobe_pool.allocator(), "", text);
        }
        if (balloon_ids) |ids| {
            gpa.free(info.balloon_ids);
            info.balloon_ids = ids;
            pending_ids = null;
        }
        if (fresh) |*outfit| info.surfaces = outfit.ids;
        if (selection.ghost or selection.shell or selection.balloon) self.balloon_metrics = .{};
        self.last_installed = installed;
        std.mem.swap(Arena, &self.catalog, &next);
        self.info = info;
        self.dirty = true;
        if (selection.balloon) self.loadBalloonCursors();
        if (!selection.shell) {
            if (selection.ghost) self.pointerState().version +%= 1;
            return;
        }
        self.shell_revision +%= 1;
        // Always expire stale dress rows. Leave the renderer's artwork key
        // intact for descriptor-only changes to layout or labels.
        if (fresh != null or ghost.artworkChanged(self.outfit.descriptor, text)) {
            self.artwork_revision = self.shell_revision;
            // Motion still borrows the existing definitions on a descriptor
            // reload, but freshly measured poses need this revision's pixels.
            if (fresh == null) self.outfit.resources.discardImages();
        }
        if (fresh) |*outfit| {
            std.mem.swap(Outfit, &self.outfit, outfit);
            self.outfit.pointer_state.balloon(self.balloon_cursors);
            self.discardShellMotion();
            if (mode == .ghost) {
                self.clear();
                self.groups = .{};
                // A delayed drag must not match a new selection on the same scope.
                const epoch = self.shell_modes.epoch;
                self.shell_modes.deinit(gpa);
                self.shell_modes = .{ .epoch = epoch };
                const timing = self.player.preferences;
                const speech_serial = self.player.speech.serial;
                self.player.deinit();
                self.player = .init(gpa, self.g.default_surface, self.g.partner_surface);
                self.revision = self.player.revision;
                self.player.preferences = timing;
                self.player.speech.serial = speech_serial;
                self.player.reading.enabled = mode.ghost.synthesis;
            }
            try self.activate(scratch, now);
        } else {
            std.mem.swap(Arena, &self.outfit.wardrobe_pool, &wardrobe_pool);
            self.outfit.descriptor = text;
            self.outfit.wardrobe = wardrobe;
            self.outfit.groups = Groups.descriptor(text);
            self.outfit.definitions.pointer.defaults = cursors;
            self.pointerState().version +%= 1;
            self.outfit.dimensions.clearRetainingCapacity();
            for (try self.player.actors(scratch)) |actor| try self.applyBinds(scratch, actor.scope, now);
        }
    }

    pub fn hideCached(self: *Stage) !void {
        if (self.bridge.config.headless) return;
        const trace = self.bridge.journal.trace();
        // Keep scope membership so GTK handles and per-scope desktop
        // positions survive the switch. No old text or images are published.
        const empty: t.Pack = .{ .name = "", .path = "" };
        var memory = Arena.init(self.bridge.gpa);
        errdefer memory.deinit();
        const actors = self.player.actors(memory.allocator()) catch |err| {
            trace.log(.err, .render, "snapshot.park.failed", "generation={d} error={t}", .{ self.generation, err });
            return err;
        };
        for (actors) |*actor| actor.* = .{
            .scope = actor.scope,
            .surface = -1,
            .balloon = -1,
            .park_shell = self.player.shell_lock != .unlocked or self.shell_modes.active.contains(actor.scope),
        };
        self.bridge.publish(.{
            .memory = memory,
            .trace = trace,
            .scene = .{ .actors = actors, .selection_epoch = self.shell_modes.epoch, .shell = "", .balloon = "" },
            .shell = empty,
            .balloon = empty,
            .generation = self.generation,
        });
        trace.log(.verbose, .render, "snapshot.park", "generation={d} actors={d}", .{ self.generation, actors.len });
    }

    fn refreshedBalloon(self: *const Stage, a: Allocator, info: *const t.Identity, reload_loose: bool) !t.Pack {
        const current = info.balloon;
        if (library.match(info.balloons, current.path)) |pack| return pack;
        if (library.isGhostBalloon(self.g.root, current.path)) {
            // A parked Ghost can lose part of its own tree during an update.
            // Never reopen a path rejected by the new scoped inventory.
            return @import("balloon/recommend.zig").compatible(info.balloons, .{
                .name = info.name,
                .path = self.g.root,
                .metadata = info.metadata,
            }, self.bridge.config.reserved_packages);
        }
        if (reload_loose and current.path.len != 0) return library.resolve(self.bridge.io, a, null, info.balloons, current.path);
        return library.copyPack(a, current);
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
            info.installed = try library.copyList(a, data.ghosts);
            info.balloons = try library.copyList(a, data.balloons);
            info.headlines = try library.copyList(a, data.headlines);
            info.plugins = try library.copyList(a, data.plugins);
            inline for (comptime std.meta.fieldNames(t.PackagePaths)) |key| {
                const values = try a.dupe(Bytes, @field(data.paths, key));
                for (values) |*value| value.* = try a.dupe(u8, value.*);
                @field(info.paths, key) = values;
            }
        } else {
            const data = try library.inventory(io, a, base);
            data.apply(&info);
        }
        try library.scopeBalloons(io, a, base, self.g.root, &info);
        info.shells = try library.list(io, a, self.g.root, .shell);
        info.shell = library.match(info.shells, info.shell.path) orelse try library.copyPack(a, info.shell);
        info.balloon = try self.refreshedBalloon(a, &info, false);
        const updated = try self.last_installed.updated(a, installed);
        const changed = !library.samePath(info.balloon.path, self.info.balloon.path);
        if (changed) {
            info.balloon_ids = try lists.balloon(io, self.bridge.gpa, info.balloon.path);
            self.bridge.gpa.free(self.info.balloon_ids);
        }
        self.last_installed = updated;
        self.catalog.deinit();
        self.catalog = next;
        self.info = info;
        if (changed) self.loadBalloonCursors();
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

    pub fn setMovement(self: *Stage, mode: t.Movement) !void {
        const path = self.info.shell.path;
        // Catalog strings expire on refresh. Keep just the edited Shells
        // alongside dress choices for the lifetime of this resident.
        for (self.movement_edits.items) |*entry| {
            if (!library.samePath(entry.shell, path)) continue;
            entry.mode = mode;
            break;
        } else {
            const a = self.dress_pool.allocator();
            try self.movement_edits.append(a, .{ .shell = try a.dupe(u8, path), .mode = mode });
        }
        self.drag.movement = mode;
        self.dirty = true;
    }

    pub fn poseFilter(self: *const Stage) ?*const sm.Shell {
        return if (self.outfit.render_policy.defined_only) &self.outfit.definitions else null;
    }

    pub fn setRenderPolicy(self: *Stage, policy: sm.RenderPolicy) !preferences.ShellRender {
        const path = self.info.shell.path;
        const entry = for (self.render_edits.items) |*item| {
            if (library.samePath(item.shell, path)) break item;
        } else blk: {
            // Catalog refreshes and Shell changes can retire the menu's path.
            const a = self.dress_pool.allocator();
            const owned = try a.dupe(u8, path);
            const item = try self.render_edits.addOne(a);
            item.shell = owned;
            break :blk item;
        };
        entry.policy = policy;
        self.outfit.render_policy = policy;
        self.outfit.dimensions.clearRetainingCapacity();
        self.dirty = true;
        return entry.*;
    }

    pub fn changeShell(self: *Stage, a: Allocator, pack: t.Pack, now: u64) !void {
        var fresh = try Outfit.load(self.bridge.io, self.bridge.gpa, pack, self.g.balloon_descriptor);
        fresh.wardrobe.restore(pack.path, if (self.dress.items.len == 0) self.bridge.config.personal.dress else self.dress.items);
        fresh.render_policy = preferences.ShellRender.findIn(self.render_edits.items, pack.path) orelse
            preferences.ShellRender.findIn(self.bridge.config.personal.shell_render, pack.path) orelse .{};
        self.outfit.deinit(self.bridge.gpa);
        self.outfit = fresh;
        self.balloon_metrics = .{};
        self.outfit.pointer_state.balloon(self.balloon_cursors);
        self.info.shell = pack;
        self.info.surfaces = fresh.ids;
        self.drag.movement = for (self.movement_edits.items) |entry| {
            if (library.samePath(entry.shell, pack.path)) break entry.mode;
        } else self.bridge.config.personal.movementFor(pack.path);
        self.shell_revision +%= 1;
        self.artwork_revision = self.shell_revision;
        self.discardShellMotion();
        try self.activate(a, now);
    }

    fn discardShellMotion(self: *Stage) void {
        self.moves.discard(self.bridge.gpa);
        if (self.waiting) |wait| switch (wait) {
            .movement, .animation => self.waiting = null,
            .sound => {},
        };
    }

    pub fn activate(self: *Stage, a: Allocator, now: u64) !void {
        for (try self.player.actors(a)) |actor| try self.pose(a, actor.scope, actor.surface, now);
    }

    pub fn pose(self: *Stage, a: Allocator, scope: u32, id: i32, now: u64) !void {
        errdefer self.player.currentTrace().log(.err, .render, "surface.failed", "scope={d} surface={d}", .{ scope, id });
        const def = if (id >= 0) self.outfit.definitions.surfaces.getPtr(@intCast(id)) else null;
        try self.outfit.motion.setSurface(self.bridge.gpa, scope, def, now);
        try self.outfit.poses.put(self.outfit.pool.allocator(), scope, id);
        try self.applyBinds(a, scope, now);
    }

    pub fn applyBinds(self: *Stage, a: Allocator, scope: u32, now: u64) !void {
        var actor: t.Actor = .{ .scope = scope };
        try self.outfit.wardrobe.apply(a, &actor);
        try self.outfit.motion.setBinds(scope, actor.binds, now);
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
        const selection: sm.Selection = .{
            .render_policy = self.outfit.render_policy,
            .scope = scope,
            .defaults = false,
            .binds = actor.binds,
            .unbinds = actor.unbinds,
            .frames = try self.outfit.motion.frames(a, scope),
        };
        const settings: surface.Settings = .{ .alpha = self.g.alpha, .paint_black = self.g.paint_black, .logical = true };
        const resources = self.outfit.resources;
        const defs = &self.outfit.definitions;
        resources.beginDraw();
        const view = resources.render(a, defs, self.outfit.descriptor, @intCast(id), selection, settings) catch |err| retry: {
            if (err != error.SurfaceNotFound and err != error.FileNotFound) return err;
            // Only a changed catalog requires temporary definitions; an
            // element installed late can reuse the live motion catalog.
            break :retry (switch (try resources.refreshOnMiss(self.info.shell.path, defs)) {
                .unchanged => return .{},
                .artwork => resources.render(a, defs, self.outfit.descriptor, @intCast(id), selection, settings),
                .catalog => surface.renderWithOptions(self.bridge.io, a, self.info.shell.path, @intCast(id), selection, settings),
            }) catch |retry_err| switch (retry_err) {
                error.SurfaceNotFound, error.FileNotFound => return .{},
                else => return retry_err,
            };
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
                try motion.pause(c.scope, c.value, now);
            } else if (std.mem.eql(u8, action, "resume")) {
                try motion.unpause(c.scope, c.value, now);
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

    fn blocked(self: *Stage, gate: Gate, now: u64) bool {
        if (self.gate != gate) {
            self.gate = gate;
            self.gate_since = now;
            self.player.currentTrace().log(.verbose, .player, "wait.stage", "reason={t} generation={d}", .{ gate, self.generation });
        }
        return false;
    }

    pub fn ready(self: *Stage, now: u64) bool {
        // This gate survives a talk interruption, unlike the synchronous
        // wait below: the display still owes the previous move's result.
        if (self.moves.stopping()) return self.blocked(.stopping, now);
        if (self.waiting) |wait| {
            switch (wait) {
                .animation => |anim| {
                    var buf: [10]u8 = undefined;
                    const id = std.fmt.bufPrint(&buf, "{d}", .{anim.id}) catch unreachable;
                    if (self.outfit.motion.running(anim.scope, id)) return self.blocked(.animation, now);
                },
                .movement => |serial| if (self.moves.running(serial)) return self.blocked(.movement, now),
                .sound => |serial| if (self.bridge.sound.waiting(self.bridge.io, serial)) return self.blocked(.sound, now),
            }
            self.waiting = null;
            self.player.due = @max(self.player.due, now);
        }
        if (self.gate) |gate| {
            self.player.currentTrace().log(.verbose, .player, "wait.resume", "reason={t} elapsed_ms={d}", .{ gate, now -| self.gate_since });
            self.gate = null;
        }
        return true;
    }

    pub fn start(self: *Stage, script: Bytes, external: bool, now: u64) !void {
        try self.player.start(script, external, now);
        self.generation +%= 1;
        self.waiting = null;
        self.gate = null;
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
        self.gate = null;
        self.outfit.motion.interruptTalk();
    }

    pub fn updateSpeech(self: *Stage, now: u64, finished: bool) !void {
        if (self.player.revision == self.revision and !finished) return;
        self.revision = self.player.revision;
        self.dirty = true;
        for (self.player.scopes[0..self.player.count]) |*scope| {
            if (scope.spoken) |count| {
                try self.outfit.motion.talk(scope.id, count, now);
                scope.spoken = null;
            }
            if (finished) try self.outfit.motion.endTalk(scope.id, now);
        }
        if (finished) try self.outfit.motion.yenE(now);
    }

    pub fn mailProvider(self: *const Stage, encoding: Bytes) biff.Provider {
        return .{ .io = self.bridge.io, .base = self.bridge.config.base, .ghost = self.g, .encoding = encoding };
    }

    pub fn canMinimize(self: *const Stage) bool {
        return !self.bridge.config.headless and (self.show_taskbar or self.bridge.tray_available.load(.acquire));
    }

    pub fn publish(self: *Stage, properties: *const @import("session/properties.zig").Properties, popup: ?t.Point, scope: u32, resources: []const t.Resource) !void {
        if (self.bridge.config.headless or (!self.dirty and popup == null)) return;
        const trace = self.player.currentTrace();
        self.publishSnapshot(trace, properties, popup, scope, resources) catch |err| {
            trace.log(.err, .render, "snapshot.failed", "generation={d} revision={d} error={t}", .{ self.generation, self.player.revision, err });
            return err;
        };
    }

    fn publishSnapshot(self: *Stage, trace: Trace, properties: *const @import("session/properties.zig").Properties, popup: ?t.Point, scope: u32, resources: []const t.Resource) !void {
        var data = relay.Snapshot{
            .memory = .init(self.bridge.gpa),
            .trace = trace,
            .shell = self.info.shell,
            .balloon = self.info.balloon,
            .scene = .{
                .actors = &.{},
                .shell = self.info.shell.path,
                .shell_revision = self.artwork_revision,
                .shell_descriptor_revision = if (self.artwork_revision != self.shell_revision) self.shell_revision else null,
                .balloon = self.info.balloon.path,
                .alpha = self.g.alpha,
                .paint_black = self.g.paint_black,
                .no_move = self.g.no_move,
                .shell_scale = self.display.shell_scale,
                .balloon_scale = self.display.balloon_scale,
            },
            .generation = self.generation,
            .pointer_version = self.outfit.pointer_state.version,
            .input = self.prompt.active() and self.player.balloon_lock == .unlocked,
            .topmost = self.display.topmost,
            .talk_window = self.talk_window,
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
        data.shell = try library.copyPack(a, self.info.shell);
        data.balloon = try library.copyPack(a, self.info.balloon);
        data.scene.shell = data.shell.path;
        data.scene.balloon = data.balloon.path;
        data.scene.drag = self.drag;
        data.scene.render_policy = self.outfit.render_policy;
        data.scene.shell_locked = self.player.shell_lock != .unlocked;
        data.scene.balloon_locked = self.player.balloon_lock != .unlocked;
        data.scene.autoscroll = self.player.autoscroll;
        // Launch metadata outlives the desktop, but a reloaded descriptor can
        // be retired on the VM thread before the next frame has been drawn.
        if (self.appearance_pool != null) {
            data.scene.ghost_descriptor = try a.dupe(u8, self.g.balloon_descriptor);
            if (self.g.alpha) |alpha| data.scene.alpha = try a.dupe(u8, alpha);
        } else data.scene.ghost_descriptor = self.g.balloon_descriptor;
        data.scene.master = self.g.master;
        data.scene.moves = try self.moves.snapshot(a);
        data.scene.collision_mode = self.shell_modes.collision_mode;
        data.scene.selection_epoch = self.shell_modes.epoch;
        const actors = try self.player.actors(a);
        if (data.input) {
            data.editor_serial = self.prompt.serial;
            const editor = for (actors) |*actor| {
                if (actor.scope == self.prompt.scope) break actor;
            } else &actors[0];
            try self.prompt.appendEditor(a, editor);
            if (self.player.online_mode) actors[0].online = true;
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
            data.popup = .{
                .point = point,
                .scope = scope,
                .ghost_menu = self.ghost_menu,
                .dialogue_mode = self.player.dialogue_mode,
                .developer = self.developer,
                .quiet = self.quiet,
                .can_minimize = self.canMinimize(),
                .talk = self.talk_options,
                .manager_proxy = self.manager_proxy,
                .temporary = self.temporary,
                .language = self.language,
                .languages = if (scope == 0 and self.player.dialogue_mode == .normal) try lang.menuChoices(self.bridge.io, a, self.bridge.config.base) else &.{},
                .encoding = self.encoding,
            };
            if (self.player.dialogue_mode == .normal) {
                data.mail = try self.mail_menu.open(self.bridge.gpa, a, self.mailProvider(self.g.charset), scope);
                var shells: std.ArrayList(t.Pack) = .empty;
                for (self.info.shells) |pack| {
                    if (self.ghost_menu and !properties.shellVisible(pack)) continue;
                    try shells.append(a, try library.copyPack(a, pack));
                }
                data.ghosts = try library.copyList(a, self.info.installed);
                data.balloons = try library.copyList(a, self.info.balloons);
                data.recent = try Menu.Recent.init(self.bridge.io, a, self.bridge.config.base, properties.activity.view(), self.info);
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
            } else self.mail_menu.deinit();
            const theme = try a.alloc(t.Resource, resources.len);
            for (resources, theme) |item, *dest| dest.* = .{ .id = try a.dupe(u8, item.id), .value = try a.dupe(u8, item.value) };
            data.resources = theme;
        }
        try data.freeze(actors);
        self.balloon_frame +%= 1;
        data.balloon_frame = self.balloon_frame;
        self.bridge.publish(data);
        // The arena now belongs to relay, which may already have retired
        // it. Read only VM state and values captured before publication.
        if (self.publications.take(self.bridge.io, trace, self.generation, self.player.final_trace != null or popup != null)) |skipped| {
            trace.log(.verbose, .render, "snapshot.publish", "generation={d} frame={d} revision={d} actors={d} busy={} shell_lock={t} balloon_lock={t} skipped={d}", .{
                self.generation, self.balloon_frame, self.player.revision, actors.len, self.player.busy, self.player.shell_lock, self.player.balloon_lock, skipped,
            });
        }
        self.player.final_trace = null;
        self.dirty = false;
        self.reset = false;
        self.reset_balloons = false;
        self.minimize = false;
    }
};
