//! Borrowed values at the boundaries of a resident Ghost. Strings are UTF-8
//! except for wire/raw. Receivers retaining a view must own its backing data.
const std = @import("std");
const sm = @import("surface/model.zig");
pub const Bytes = []const u8;
const Allocator = std.mem.Allocator;

pub const Pack = struct {
    name: Bytes,
    path: Bytes,
    folder: Bytes = "",
    // Actual spelling relative to path. The package remains the launch key.
    ghost_dir: Bytes = "",
    sakura: Bytes = "",
    kero: Bytes = "",
    plugin_id: Bytes = "",
    metadata: ?*const @import("library/metadata.zig").Metadata = null,
};

/// Separate from the public otherghostname wire records, which contain only
/// the Sakura name and two surface IDs and cannot identify duplicate names.
pub const ActiveGhost = struct {
    path: Bytes,
    ghost_dir: Bytes = "",
    name: Bytes,
    sakura: Bytes,
    kero: Bytes = "",
    username: ?Bytes = null,
    metadata: ?*const @import("library/metadata.zig").Metadata = null,

    pub fn same(self: ActiveGhost, other: ActiveGhost) bool {
        inline for (.{ "path", "ghost_dir", "name", "sakura", "kero" }) |key| {
            if (!std.mem.eql(u8, @field(self, key), @field(other, key))) return false;
        }
        if ((self.username == null) != (other.username == null)) return false;
        if (self.username) |name| if (!std.mem.eql(u8, name, other.username.?)) return false;
        if (self.metadata) |data| return data.same((other.metadata orelse return false).*);
        return other.metadata == null;
    }

    pub fn copy(self: ActiveGhost, a: Allocator) !ActiveGhost {
        return .{
            .path = try a.dupe(u8, self.path),
            .ghost_dir = try a.dupe(u8, self.ghost_dir),
            .name = try a.dupe(u8, self.name),
            .sakura = try a.dupe(u8, self.sakura),
            .kero = try a.dupe(u8, self.kero),
            .username = if (self.username) |name| try a.dupe(u8, name) else null,
            .metadata = if (self.metadata) |data| try data.copy(a) else null,
        };
    }
};

pub const PackagePaths = struct {
    ghost: []const Bytes = &.{},
    balloon: []const Bytes = &.{},
    headline: []const Bytes = &.{},
    plugin: []const Bytes = &.{},
    calendarskin: []const Bytes = &.{},
    calendarplugin: []const Bytes = &.{},
};

pub const Inventory = struct {
    ghosts: []const Pack = &.{},
    balloons: []const Pack = &.{},
    headlines: []const Pack = &.{},
    plugins: []const Pack = &.{},
    paths: PackagePaths = .{},

    pub fn apply(self: *const Inventory, info: *Identity) void {
        info.installed = self.ghosts;
        info.balloons = self.balloons;
        info.headlines = self.headlines;
        info.plugins = self.plugins;
        info.paths = self.paths;
    }
};

pub const SurfaceLists = struct { all: Bytes = "", defined: Bytes = "" };
pub const Event = struct {
    id: Bytes,
    refs: []const ?Bytes = &.{},
    notify: bool = false,
    base: ?Bytes = null,
    sender: Bytes = "YASSP",
    sender_type: Bytes = "internal",
    marker: ?Bytes = null,
    nodescript: bool = false,
    external: bool = false,
    security_origin: ?Bytes = null,
    status: Bytes = "",
    age: ?u32 = null,
    surface: ?Bytes = null,
    wire: ?Bytes = null,
    notranslate: bool = false,
    // Local policy, never a SHIORI header. Do not relay private replies or
    // their context through OnOtherGhostTalk, including deferred completion.
    confidential: bool = false,
    // A private local acknowledgement has no untrusted input, but its
    // reply and nested callbacks still belong to this Ghost alone.
    confine_reply: bool = false,
    // Exclude prompt-derived replies from developer history without
    // changing how ordinary (non-password) answers play or communicate.
    suppress_log: bool = false,
    // Private supervisor provenance, never a wire header. Update data and
    // replies remain external even when our updater started the job.
    update_started: bool = false,
    // Local notifications may discard a malformed reply, never a failed
    // transport. This policy is not exposed as a protocol header.
    optional_reply: bool = false,
    update_talk: bool = false,
};
pub const Answer = struct {
    status: u16 = 204,
    marker: ?Bytes = null,
    marker_send: ?Bytes = null,
    raw: Bytes = "",
    value: ?Bytes = null,
    script: ?Bytes = null,
    notifies: []const Bytes = &.{},
    target: ?Bytes = null,
    extras: []const ?Bytes = &.{},
    age: ?u32 = null,
    external: bool = false,
};
pub const Dispatcher = struct {
    charset: Bytes = "UTF-8",
    wine_shiori: bool = false,
    context: *anyopaque,
    call: *const fn (*anyopaque, Allocator, Event) anyerror!Answer,
    pub fn send(self: Dispatcher, arena: Allocator, event: Event) !Answer {
        return self.call(self.context, arena, event);
    }
};
pub const Directive = struct {
    authority: @import("permissions.zig").Source = .ghost,
    log_flow: u64 = 0,
    kind: enum { raise, notify, embed, embedrestart },
    id: Bytes,
    refs: []const Bytes = &.{},
    target: ?Bytes = null,
    plugin: bool = false,
    external: bool = false,
    suppress_log: bool = false,
    confidential: bool = false,
    delay: ?u64 = null,
    repeat: bool = false,
};
pub const Variables = struct {
    username: Bytes = "",
    username_lookup: ?struct {
        context: *anyopaque,
        call: *const fn (*anyopaque, Allocator) anyerror!Bytes,
    } = null,
    selfname: Bytes = "",
    selfname2: Bytes = "",
    friendname: Bytes = "",
    keroname: Bytes = "",
    lastghostname: Bytes = "",
    lastobjectname: Bytes = "",
    year: u16 = 0,
    month: u8 = 0,
    day: u8 = 0,
    hour: u8 = 0,
    minute: u8 = 0,
    second: u8 = 0,
    screen_width: u32 = 0,
    screen_height: u32 = 0,
    elapsed_ms: u64 = 0,
    properties: []const Property = &.{},
    context: ?*const anyopaque = null,
    lookup: ?*const fn (*const anyopaque, Bytes, *[32]u8) ?Bytes = null,
    pub const Property = struct { name: Bytes, value: Bytes };

    pub fn currentUsername(self: *const Variables, a: Allocator) !Bytes {
        const source = self.username_lookup orelse return self.username;
        return source.call(source.context, a);
    }
};
pub const Style = struct {
    name: ?Bytes = null,
    height: ?u16 = null,
    // Resolve sizes against the actual Balloon (including user overrides).
    scale: u32 = 10000,
    delta: i16 = 0,
    color: ?@import("sakura/font_color.zig").Color = null,
    bold: ?bool = null,
    italic: ?bool = null,
    underline: ?bool = null,
    strike: ?bool = null,
    effects: @import("balloon/effects.zig") = .{},
    baseline: enum { normal, sub, sup } = .normal,
    no_wrap: bool = false,
    local_fonts: bool = false,
    disabled: struct {
        name: bool = false,
        height: bool = false,
        bold: bool = false,
        italic: bool = false,
        strike: bool = false,
        underline: bool = false,
    } = .{},

    pub fn lineStep(self: *const Style, body: u32, disabled_height: u16) u32 {
        if (self.height) |px| return @as(u32, px) + 2;
        if (!self.disabled.height and self.scale == 10000 and self.delta == 0) return body;
        const base: i64 = if (self.disabled.height) disabled_height else body -| 2;
        const px = @divFloor(base * self.scale + 5000, 10000) + self.delta;
        return @intCast(std.math.clamp(px, 1, 512) + 2);
    }

    pub fn glyphStep(self: *const Style, step: u32) u32 {
        return if (self.baseline == .normal) step else @max(1, ((step -| 2) * 2 + 1) / 3) + 2;
    }
};
pub const TextAlignment = struct {
    horizontal: enum { left, center, right } = .left,
    vertical: ?enum { top, center, bottom } = null,
};
pub const Axis = struct {
    value: f64 = 0,
    unit: enum { px, em, lh, percent, center } = .px,
    relative: bool = false,
};
pub const Cursor = struct { x: ?Axis = null, y: ?Axis = null };
pub const Picture = struct {
    path: Bytes,
    balloon_marker: bool = false,
    at: ?Cursor = null,
    alpha: enum { key, @"opaque", self } = .key,
    clip: ?[4]i32 = null,
    scaling: Bytes = "",
    foreground: bool = false,
    fixed: bool = false,
};
pub const Inline = union(enum) { position: Cursor, newline: i32, picture: Picture, alignment: TextAlignment };
pub const Span = struct {
    start: usize,
    end: usize,
    label: ?u32 = null,
    // A single \q title, unlike a \__q range or anchor, moves as a unit.
    compact_choice: bool = false,
    style: Style = .{},
    link_palette: ?*const @import("sakura/link_style.zig").Palette = null,
    layout: ?Inline = null,
};
/// The wire level is not permission to read arbitrary files. A drop or
/// restricted selection cannot acquire SSP playback through its callback.
pub const AudioReceipt = struct { epoch: u64, local_origin: bool, local_files: bool = false };
pub const Link = struct {
    label: Bytes,
    id: Bytes,
    // Unique for this choice and caption within the scope's current page.
    revision: u64 = 0,
    refs: []const Bytes = &.{},
    anchor: bool = false,
    visited: bool = false,
    legacy: bool = false,
    external: bool = false,
    biff: bool = false,
    confidential: bool = false,
    suppress_log: bool = false,
    voice_generation: ?u64 = null,
    desktop_allowed: bool = false,
    wallpaper_script: bool = false,
    // A retained choice belongs to its creating program, even across \C.
    authority: @import("permissions.zig").Source = .ghost,
    profile_only: bool = false,
    selected_audio: ?AudioReceipt = null,
};
pub const max_ghosts = @import("ghost/peer_calls.zig").max_peers;
// Slots are dense and append-only. A sparse character ID is never a bit index.
pub const ScopeMask = u64;
pub const max_scopes = @bitSizeOf(ScopeMask);
pub const BalloonPosition = struct {
    pub const Axis = struct { value: i32, relative: bool };
    x: ?@This().Axis = null,
    y: ?@This().Axis = null,
    alignment: ?enum { left, right, center, bottom, none } = null,
    locked: bool = false,
};
pub const EditorPosition = struct { left: ?i32 = null, top: ?i32 = null };
pub const CollisionMode = enum { off, outline, names };
pub const ShellSelection = struct {
    epoch: u64,
    // A selection entered under repaint lock owns the displayed picture,
    // not the logical pose waiting behind the lock.
    retained: bool = false,
    render_policy: sm.RenderPolicy = .{},
    rect: ?sm.Clip = null,
    shell: Bytes,
    revision: u64,
};
/// The talk that wrote a balloon's contents, not the program currently
/// running. Zero means there has been no dialogue in this scope.
pub const Speech = struct {
    serial: u64 = 0,
    updating: bool = false,
};

pub const Actor = struct {
    scope: u32 = 0,
    speech: Speech = .{},
    speech_hidden: bool = false,
    surface: i32 = 0,
    balloon: i32 = 0,
    balloon_fallbacks: []const u32 = &.{},
    text: Bytes = "",
    spans: []const Span = &.{},
    links: []const Link = &.{},
    link_revision: u64 = 0,
    wait: bool = false,
    marker: bool = false,
    balloon_sender: ?Bytes = null,
    balloon_number: ?Bytes = null,
    online: bool = false,
    scroll: u32 = std.math.maxInt(u32),
    scroll_page: u64 = 0,
    selected: ?u32 = null,
    binds: []const u32 = &.{},
    unbinds: []const u32 = &.{},
    frames: []const sm.Frame = &.{},
    selection: ?ShellSelection = null,
    park_shell: bool = false,
    balloon_position: BalloonPosition = .{},
    scaling: @import("desktop/scaling.zig").Axes = .{},
    desktop_alignment: ?DesktopAlignment = null,
    default_position: DefaultPosition = .{},
    // Byte offsets in the masked, display-only fallback text.
    editor: ?struct {
        serial: u64,
        skin: u32,
        position: EditorPosition,
        dialogue_end: usize,
        completion_start: usize,
        field_start: usize,
        placeholder: bool,
        multiline: bool = false,
        scroll: u32 = std.math.maxInt(u32),
        pressed: ?@import("balloon/model.zig").Pressed = null,
        mode_switch: bool = false,
        slider: ?@import("prompt/value.zig").Slider.Display = null,
    } = null,
    // UI-only automatic side preference, separate from script alignment.
    balloon_right: ?bool = null,
    alpha: u8 = 255,
};
pub const Movement = enum { ghost, free, limited };
pub const DragPolicy = struct {
    movement: Movement = .ghost,
    balloon_correction: bool = true,
};
pub const Scene = struct {
    actors: []const Actor,
    display_dpi: u32 = 96,
    now_ms: u64 = 0,
    selection_epoch: u64 = 0,
    collision_mode: CollisionMode = .off,
    drag: DragPolicy = .{},
    moves: []const @import("desktop/window_move.zig").Request = &.{},
    ghost_descriptor: Bytes = "",
    master: Bytes = "",
    shell: Bytes,
    balloon: Bytes,
    shell_revision: u64 = 0,
    render_policy: sm.RenderPolicy = .{},
    shell_locked: bool = false,
    balloon_locked: bool = false,
    autoscroll: bool = true,
    shell_descriptor_revision: ?u64 = null,
    alpha: ?Bytes = null,
    paint_black: ?bool = null,
    no_move: bool = false,
    shell_scale: u32 = 100,
    balloon_scale: u32 = 100,
};
pub const Region = struct { name: Bytes = "", nodrag: bool = false, nocontextmenu: bool = false, no_move: bool = false };
pub const Point = struct { x: i32 = 0, y: i32 = 0 };
pub const Hit = struct {
    part: enum { empty, shell, balloon } = .empty,
    scope: u32 = 0,
    point: Point = .{},
    region: Region = .{},
    editor: enum { none, field, slider, ok, cancel, mode } = .none,
    scroll_arrow: ?enum { up, down } = null,
    editor_serial: u64 = 0,
    // Only a primary press or its captured samples edit the value, never hover.
    slider_value: ?i32 = null,
    // The reported pointer can be outside a captured window. Only the
    // rectangle endpoint is constrained to the frozen logical canvas.
    selection: ?struct { epoch: u64, endpoint: Point } = null,
    label: ?u32 = null,
    link_revision: u64 = 0,
    choice_revision: u64 = 0,
};
pub const Area = struct { x: i32 = 0, y: i32 = 0, w: i32 = 0, h: i32 = 0 };
/// A UI-thread lookup, valid for the lifetime of the native pump.
pub const Monitors = struct {
    context: *anyopaque,
    at: *const fn (*anyopaque, Area) ?Area,
};
pub const WindowId = struct {
    scope: u32 = 0,
    part: enum { shell, balloon } = .shell,
};
pub const WindowHandles = struct { scope: u32, shell: usize, balloon: usize };

/// The caller owns the title. Keep the primary Shell discoverable by its original title.
pub fn windowTitle(a: Allocator, title: Bytes, id: WindowId) ![:0]u8 {
    if (id.scope == 0 and id.part == .shell) return a.dupeSentinel(u8, title, 0);
    return a.printSentinel("{s} · {s} {d}", .{
        title, if (id.part == .shell) "Shell" else "Balloon", id.scope,
    }, 0);
}

pub const DesktopAlignment = enum { auto, bottom, top, left, right, free };
pub const DefaultPosition = @import("surface/defaults.zig").DefaultPosition;

/// A frame describes one native window. A hidden part retains its identity.
/// origin and alternate are bitmap top-left offsets from the scope's logical
/// anchor. position is the final desktop top-left after placement and drag.
pub const Frame = struct {
    id: WindowId,
    bitmap: ?sm.Bitmap = null,
    // A nonzero ID names immutable pixels across scene arenas. Zero means
    // the native adapter must upload again, even at the same address.
    bitmap_id: u64 = 0,
    select_epoch: ?u64 = null,
    // Native input follows these unmarked pixels when diagnostic ink
    // changes the visible alpha. Null means use the presented bitmap.
    input_bitmap: ?sm.Bitmap = null,
    origin: Point = .{},
    alternate: ?Point = null,
    // The opposite artwork can have different scaled dimensions (width, height).
    alternate_size: ?Point = null,
    // Visible decorations can extend beyond the body used to choose sides.
    balloon_body: ?Area = null,
    balloon_limit: bool = true,
    alternate_limit: ?bool = null,
    right: bool = false,
    position: Point = .{},
    editor_position: EditorPosition = .{},
    desktop_alignment: DesktopAlignment = .auto,
    default_position: DefaultPosition = .{},
    // Display pixels from the bitmap's top left. Null uses center-bottom.
    surface_base: ?Point = null,
    // Where a compositor with exclusive panel zones should anchor the pair.
    reference: enum { top, bottom, output } = .top,
    locked: bool = false,
};
pub const TalkWindow = struct {
    raise: enum { never, always, except_updates } = .never,
    lower: bool = false,
};

pub const SpeechOrder = enum { front, back };

pub const Input = struct {
    display_dpi: u32 = 0,
    kind: enum { tick, close, focus_lost, leave, move, down, up, double_click, wheel, drag_start, drag_end, reposition, key, text, drop, minimize, restore },
    window: WindowId = .{},
    // Local bitmap coordinates except .reposition: desired desktop top-left.
    point: Point = .{},
    button: u8 = 0,
    // Touchscreen-promoted pointer input only; a touchpad is a mouse.
    touch: bool = false,
    double_click_ms: u32 = 0,
    wheel: i32 = 0,
    key: Bytes = "",
    vk: u32 = 0,
    physical_vk: u32 = 0,
    key_up: bool = false,
    // Losing a pointer grab or moving between sibling windows does not
    // necessarily end keyboard focus for the resident.
    pointer_only: bool = false,
    repeat: u32 = 1,
    ctrl: bool = false,
    shift: bool = false,
    alt: bool = false,
    text: Bytes = "",
    // .drop: paths/URIs or object names are SOH-separated; objects carry
    // their parallel parsing names in key. Plain text is never a local file.
    drop_kind: enum { paths, text, objects, archives } = .paths,
    drop_enter: bool = false,
    // Per native drag, never a platform pointer. Zero means commit-only.
    drop_id: u64 = 0,
    // A Shell IDList may include both virtual objects and filesystem items.
    drop_paths: Bytes = "",
    screen: Point = .{},
    // On tick, supply the work area (including on the first tick) and
    // optional primary area. A native move can also supply the destination area.
    area: Area = .{},
    primary: Area = .{},
    monitors: ?Monitors = null,
    can_position: bool = true,
    can_restack: bool = true,
    // A compositor can display a Shell without exposing its global origin.
    shell_visible: bool = false,
    handles: []const WindowHandles = &.{},
    offscreen: bool = false,
    idle_ms: ?u64 = null,
    geometry: ?@import("desktop/screen.zig").Snapshot = null,
    cursor: ?Point = null,
};
pub const Update = struct {
    // Full list, sorted Shell/Balloon pairs per scope. null means no change.
    // A position-only update reuses native backing stores without repainting.
    frames: ?[]const Frame = null,
    zorder: ?*const @import("desktop/window_groups.zig").Table = null,
    repaint: bool = false,
    done: bool = false,
    activate: bool = false,
    // One-shot order change within the normal band, never a focus request.
    speech_order: ?SpeechOrder = null,
    minimize: bool = false,
    restore_minimized: bool = false,
    draggable: bool = false,
    // A control took the second press of a native double-click as a new grab.
    keep_release: bool = false,
    feedback: ?@import("preview/feedback.zig").Display = null,
    clear_pointer: ?WindowId = null,
    text_input: bool = false,
    popup: ?@import("menu.zig").Popup = null,
    topmost: ?bool = null,
    show_taskbar: ?bool = null,
};
pub const Driver = struct {
    context: *anyopaque,
    title: Bytes,
    trace: @import("runtime_log.zig").Trace = .{},
    update: *const fn (*anyopaque, Input) anyerror!Update,
    acknowledge: *const fn (*anyopaque) void,
    command: *const fn (*anyopaque, Control) anyerror!void,
    os_change: *const fn (*anyopaque, @import("platform/os_events.zig").Change) anyerror!void,
    ended: *const std.Io.Event,
    presented: *std.Io.Event,
    active_menu: ?*std.atomic.Value(u64) = null,

    pub fn menuActive(self: Driver, serial: u64) void {
        if (self.active_menu) |slot| slot.store(serial, .release);
    }

    pub fn send(self: Driver, input: Input) !Update {
        return self.update(self.context, input);
    }

    /// Motion events may query the real HWND, so publish them only after
    /// the native adapter has applied every member of the pair.
    pub fn didPresent(self: Driver) void {
        self.acknowledge(self.context);
    }

    pub fn choose(self: Driver, cmd: Control) !void {
        return self.command(self.context, cmd);
    }

    pub fn stopping(self: Driver) bool {
        return self.ended.isSet();
    }
};
pub const TalkOptions = struct {
    talk_ghost: bool = true,
    compatible_mode: bool = false,
};

/// A menu path is only a selector. Bind a recent choice to the installation
/// that supplied the label, including its descriptor ID when one exists.
pub const RecentKey = struct {
    name: Bytes,
    id: Bytes,
    ghost_dir: Bytes = "",
    inode: u64,
    package_uuid: ?[24]u8 = null,

    pub fn capture(io: std.Io, pack: Pack) ?RecentKey {
        const stat = std.Io.Dir.cwd().statFile(io, pack.path, .{ .follow_symlinks = false }) catch return null;
        if (stat.kind != .directory) return null;
        return .{
            .name = pack.name,
            .id = pack.plugin_id,
            .ghost_dir = pack.ghost_dir,
            .inode = @bitCast(stat.inode),
            .package_uuid = if (pack.metadata) |data| data.package_uuid else null,
        };
    }

    pub fn matches(self: RecentKey, io: std.Io, pack: Pack) bool {
        if (!std.mem.eql(u8, self.name, pack.name) or !std.mem.eql(u8, self.id, pack.plugin_id)) return false;
        if (!std.mem.eql(u8, self.ghost_dir, pack.ghost_dir)) return false;
        const current = capture(io, pack) orelse return false;
        return self.inode == current.inode and std.meta.eql(self.package_uuid, current.package_uuid);
    }

    pub fn copy(self: RecentKey, arena: Allocator) !RecentKey {
        var result = self;
        result.name = try arena.dupe(u8, self.name);
        errdefer arena.free(result.name);
        result.id = try arena.dupe(u8, self.id);
        errdefer arena.free(result.id);
        result.ghost_dir = try arena.dupe(u8, self.ghost_dir);
        return result;
    }
};

pub const GraphAction = enum { ai, reload_ai, ghost, balloon };
pub const Control = struct {
    kind: enum { none, close, quit, hide_balloon, reset, topmost, shell_scale, balloon_scale, switch_ghost, call_ghost, shell, balloon, dress, reload, communicate, input, close_input, teach, script, explorer, bind, animation, move, property, get_property, set_property, surface, passive, other_talk, other_surface, install, settings, ghost_options, system_dialog, window_state, check_biff, sense_headline, web_request, window_group, select_mode, collision_mode, induction, leave_dialogue, force_break, force_quit, portal, recommend, vanish_ghost, script_install, asset_export, address_bar, purge_ghost_cache, reload_info, talk_ghost, compatible_mode, statistics, settings_help, package_readme, ghost_terms, open_inspector, shiori_debug, voice_synthesis, voice_recognition, recent_headline, recent_plugin, about, system_info, empty_recycle_bin, messenger, language, charset, shell_movement, balloon_correction, quiet, defined_only, ignore_seriko_move, talk_window, package_update, request_upgrade, query_sntp, correct_sntp, wallpaper, tray, update_fmo, manager_proxy, call_temporary, keep_temporary, gamepad },
    recent: ?RecentKey = null,
    graph: ?GraphAction = null,
    scope: u32 = 0,
    menu_scope: ?u32 = null,
    number: u32 = 0,
    value: Bytes = "",
    args: []const Bytes = &.{},
    site_serial: u64 = 0,
    dress_revision: u64 = 0,
    dress_enabled: ?bool = null,

    /// A displayed part ID is local to one revision of one Shell.
    pub fn dress(shell: Bytes, revision: u64, scope: u32, id: u32, enabled: bool) Control {
        return .{
            .kind = .dress,
            .scope = scope,
            .number = id,
            .value = shell,
            .dress_revision = revision,
            .dress_enabled = enabled,
        };
    }
};
pub const Effect = union(enum) { directive: Directive, control: Control, sync_wait: @import("session/sync_wait.zig").Request, sound: *const @import("sakura.zig").Token, script_archive: @import("session/script_archive.zig").Request, desktop_action: @import("desktop/action.zig").Request, finished, close };
pub const Resource = struct { id: Bytes, value: Bytes };
pub const GhostOrigin = struct {
    kind: enum { call, change },
    sakura: Bytes,
    name: Bytes,
    path: Bytes,
    shell: Bytes = "",
    script: Bytes = "",
};
pub const Vanished = struct { name: Bytes, sakura: Bytes, script: Bytes };
pub const Identity = struct {
    charset: Bytes = "UTF-8",
    root: Bytes = "",
    ghost_dir: Bytes = "",
    selfname2: Bytes = "",
    name: Bytes,
    sakura: Bytes,
    kero: Bytes = "",
    shell: Pack,
    balloon: Pack,
    id: Bytes,
    handles: []const WindowHandles = &.{},
    installed: []const Pack = &.{},
    shells: []const Pack = &.{},
    balloons: []const Pack = &.{},
    headlines: []const Pack = &.{},
    plugins: []const Pack = &.{},
    paths: PackagePaths = .{},
    surfaces: SurfaceLists = .{},
    balloon_ids: Bytes = "",
    others: []const Bytes = &.{},
    active: []const ActiveGhost = &.{},
    updates: []const @import("explorer/profile.zig").Result = &.{},
    metadata: ?*const @import("library/metadata.zig").Metadata = null,
    first: bool = false,
    vanish_count: u32 = 0,
    vanished: ?Vanished = null,
    legacy: bool = false,
    reload: bool = false,
    origin: ?GhostOrigin = null,
    halted: ?Bytes = null,
};
pub const Clock = struct {
    uptime_hours: u64 = 0,
    idle_seconds: u64 = 0,
    can_talk: bool = true,
    offscreen: bool = false,
    overlapping: bool = false,
};
