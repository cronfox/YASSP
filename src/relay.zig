//! A resident Ghost has one interpreter owner, one UI owner and an IPC reader.
//! No native window callback waits on a DLL, and no engine-owned slices escape.
const std = @import("std");
const ipc = @import("ipc.zig");
const t = @import("live_types.zig");
const dialogs = @import("desktop/dialog.zig");
const screen = @import("desktop/screen.zig");
const messenger = @import("session/messenger.zig");
const Menu = @import("menu.zig");
const runtime_log = @import("runtime_log.zig");
const lang = @import("i18n.zig");
const Settings = @import("settings.zig");
const personal = @import("settings/personal.zig");
const history = @import("app/history.zig");
const MoveResult = @import("desktop/window_move.zig").Result;
const Feedback = @import("preview/feedback.zig").Feedback;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Bytes = t.Bytes;

/// Private supervisor poll marker, never supplied by a Ghost or SSTP.
pub const tray_route = "tray";

pub const Config = struct {
    bin_snapshot: ?@import("desktop/recycle_bin.zig").Snapshot = null,
    last_installed: @import("stage/appearance.zig").Installed = .{},
    activity: history.View = .{},
    settings: Settings = .{},
    personal: personal.Personal = .{},
    preferences_unavailable: bool = false,
    manager_proxy: ?bool = null,
    temporary: bool = false,
    deferred_languages: []const @import("i18n.zig").Code = &.{},
    language_snapshot: ?@import("i18n.zig").Snapshot = null,
    reserved_packages: []const Bytes = &.{},
    base: Bytes,
    wine_prefix: ?Bytes = null,
    // Native SHIORIs may also have a deferred Wine prefix for plug-ins.
    wine_shiori: bool = false,
    identity: t.Identity,
    discover_inventory: bool = false,
    direct_enabled: bool = false,
    headless: bool,
    trace: bool,
    logging: runtime_log.Options = .{},

    pub fn permissions(self: *const Config) @import("permissions.zig").Mode {
        return .resolve(self.settings.permission_mode, self.personal.permission_mode, self.preferences_unavailable);
    }
};

/// The transport level travels separately in ipc.Kind; origin and sender
/// here are display/translation data, not evidence of local authority.
pub const ExternalScript = struct {
    text: Bytes,
    sender: Bytes,
    origin: Bytes = "null",
    marker: ?Bytes = null,
    nodescript: bool = false,
};

pub const AddressBar = struct {
    scope: u32,
    left: ?i32 = null,
    top: ?i32 = null,
};

/// This is a private supervisor channel. It is never parsed from SSTP data.
pub const Notice = struct {
    kind: enum { activate, event, media, open_settings, open_ghost_options, ghost_options, open_explorer, open_calendar, explorer, explorer_changed, settings, personal, recover_shell, peers, pad_interest, pad_button, close, quit, reload, switch_ghost, call_ghost, surface, talk_before, talk_after, stopped, failed, draining, install, install_begin, install_success, install_all, install_error, install_reroute, refresh, system_dialog, update_results, calendar, calendar_status, sense_headline, web_permission, web_current, web_decision, geometry, peer_declined, switch_cancelled, peer_boot, other_call, force_quit, balloon_question, balloon_accept, balloon_decline, open_balloon_readme, vanish_query, vanish_accepted, vanish_declined, vanish_abort, vanish_ready, vanish_shell, other_ghost_vanished, cache_suspended, cache_restore, descriptors_changed, request_install, ukagaka_link, install_url, asset_request, asset_ready, asset_done, open_address_bar, address_result, purge_ghost_cache, reload_info, activity, used, statistics, query_ai_graph, ai_graph_result, open_help, open_readme, open_ghost_terms, open_inspector, inspect_engine, inspector_changed, runtime_log, open_voice_synthesis, open_voice_recognition, voice_enable, voice_begin, voice_result, voice_unavailable, recent_headline, recent_plugin, open_system_info, user_info, public_username, system_status, empty_recycle_bin, confirm_recycle_bin, open_messenger, messenger_send, messenger_reply, ghost_options_check, language, reset_display, package_update, request_upgrade, baseware_updating, sntp_query, sntp_correct, sntp_decision, desktop_action, desktop_current, wallpaper, tray, update_fmo, manager_proxy, temporary_idle, kept_temporary },
    logging: ?runtime_log.Options = null,
    log_entry: ?*const runtime_log.Entry = null,
    pad_mask: ?[4]u64 = null,
    pad_key: ?u8 = null,
    pad_down: bool = false,
    pad_time: ?u64 = null,
    manager_proxy: ?bool = null,
    temporary: bool = false,
    idle_allowed: ?bool = null,
    idle_limit_ms: ?u64 = null,
    idle_last: ?bool = null,
    address: ?AddressBar = null,
    recent: ?t.RecentKey = null,
    package_uuid: ?[24]u8 = null,
    user_info: ?@import("settings/user_info.zig").Grant = null,
    companions: ?u8 = null,
    bin_generation: ?u64 = null,
    chat_request: ?messenger.Request = null,
    chat_reply: ?messenger.Reply = null,
    sntp_allowed: ?bool = null,
    desktop: ?@import("desktop/action.zig").Request = null,
    desktop_generation: ?u64 = null,
    wallpaper: ?@import("desktop/wallpaper.zig").Request = null,
    tray: ?@import("desktop/tray.zig").Command = null,
    dialog: ?dialogs.Command = null,
    // Native dialog path, independent of permission to play it. In
    // particular a save result is a filename, never an audio grant.
    picked: ?struct { epoch: ?u64, kind: @import("wine/paths.zig").Kind, grant: bool } = null,
    calendar_until: ?i64 = null,
    calendar_generation: ?u64 = null,
    calendar_cancelled: ?bool = null,
    web_origin: ?Bytes = null,
    web_allowed: ?bool = null,
    windows: ?[]const screen.Window = null,
    window_groups: []const screen.Group = &.{},
    relations: ?screen.Relations = null,
    trigger: enum { manual, automatic, script } = .manual,
    destination: ?t.Pack = null,
    menu_scope: ?u32 = null,
    script: Bytes = "",
    shell: Bytes = "",
    balloon_ticket: ?u64 = null,
    vanish_id: ?u64 = null,
    vanished: ?t.Vanished = null,
    descriptors: ?@import("stage/reload.zig").Selection = null,
    cache_enabled: ?bool = null,
    metadata: ?*const @import("library/metadata.zig").Metadata = null,
    origin: ?t.GhostOrigin = null,
    activity: ?history.View = null,
    used: ?history.Used = null,
    graph_ticket: ?u64 = null, // absent on cancellation
    graph_value: ?Bytes = null, // null = failed, empty = successful end
    graph: ?t.GraphAction = null,
    graph_index: ?u8 = null,
    inspector: ?@import("settings/inspector.zig").Command = null,
    overrides: ?personal.DisplayEdit = null,
    explorer: ?@import("explorer/live.zig").Command = null,
    personal: ?personal.Change = null,
    display_revision: ?Settings.DisplayRevision = null,
    display_epoch: ?Settings.DisplayRevision = null,
    settings: ?Settings = null,
    reload_language: bool = false,
    result: ?@import("nar/types.zig").Result = null,
    inventory: ?*const t.Inventory = null,
    item: ?@import("nar/types.zig").Item = null,
    reason: Bytes = "",
    target: Bytes = "",
    event: ?t.Event = null,
    others: []const Bytes = &.{},
    active: []const t.ActiveGhost = &.{},
    updates: ?[]const @import("explorer/profile.zig").Result = null,
    ids: [2]i32 = .{ -1, -1 },
    scope: u32 = 0,
    depth: u8 = 0,

    pub fn beginsCalendarPost(self: *const Notice) bool {
        return self.kind == .calendar_status and self.event != null and std.mem.eql(u8, self.event.?.id, "OnSchedulepostBegin");
    }

    pub fn waitsForPeer(self: *const Notice) bool {
        return (self.kind == .switch_ghost and self.trigger != .manual) or
            (self.kind == .call_ghost and self.trigger == .automatic);
    }
};

/// Validate the final path (including a save extension) before delivery, not
/// by retrying a SHIORI call that may already have had side effects.
pub fn dialogResult(a: Allocator, item: *const dialogs.Entry, selection: dialogs.Selection, encoding: Bytes) !Notice {
    var event = try item.event(a, selection);
    if (selection == .path and event.refs.len == 3) {
        @import("charset.zig").check(event.refs[2].?, encoding) catch |err| switch (err) {
            error.UnrepresentableCharacter => {
                event.id = "OnSystemDialogCancel";
                event.refs = event.refs[0..2];
                event.confidential = false;
            },
            else => return err,
        };
    }
    var notice: Notice = .{ .kind = .event, .event = event, .depth = item.command.callback_depth };
    if (selection == .path and event.refs.len == 3) {
        notice.picked = .{
            .epoch = item.command.selection_epoch,
            .kind = if (item.command.kind == .folder) .folder else .file,
            .grant = item.command.kind == .open or item.command.kind == .folder,
        };
    }
    return notice;
}

const json_options: std.json.Stringify.Options = .{ .emit_null_optional_fields = false };

// Measure the escaped frame, not just the raw descriptor bytes. If the shared
// snapshot won't fit, let the resident discover the same profile locally;
// never cut a list in the middle or drop unrelated packages.
fn encodeInventory(a: Allocator, value: anytype) !Bytes {
    var message = value;
    var len = std.fmt.count("{f}", .{std.json.fmt(message, json_options)});
    if (len > ipc.max_payload) {
        if (@TypeOf(value) == Config) {
            const empty: t.Inventory = .{};
            empty.apply(&message.identity);
            message.identity.shells = &.{};
            message.discover_inventory = true;
        } else {
            message.inventory = null;
        }
        len = std.fmt.count("{f}", .{std.json.fmt(message, json_options)});
        if (len > ipc.max_payload) return error.FrameTooLarge;
    }
    const out = try a.alloc(u8, @intCast(len));
    return std.fmt.bufPrint(out, "{f}", .{std.json.fmt(message, json_options)}) catch unreachable;
}

pub fn encode(a: Allocator, value: anytype) !Bytes {
    if (@TypeOf(value) == Config) return encodeInventory(a, value);
    if (@TypeOf(value) == Notice and value.inventory != null) return encodeInventory(a, value);
    const json = try std.json.Stringify.valueAlloc(a, value, json_options);
    if (json.len > ipc.max_payload) return error.FrameTooLarge;
    return json;
}

pub fn decode(comptime T: type, a: Allocator, data: Bytes) !T {
    return std.json.parseFromSliceLeaky(T, a, data, .{ .allocate = .alloc_if_needed });
}

pub fn time(io: Io) u64 {
    return @intCast(@max(0, Io.Clock.awake.now(io).toMilliseconds()));
}

/// Synchronous calls borrow the pipe reader's scratch space until done.
pub const Command = union(enum) { frame: ipc.Frame, signal: *const Notice };

pub const Request = struct {
    arena: Allocator,
    command: Command,
    done: Io.Event = .unset,
    result: anyerror!Bytes = error.GhostStopped,
};

pub const Gesture = struct {
    // A supervised gamepad edge is never an editor key or a shortcut.
    pad_only: bool = false,
    pad_time: ?u64 = null,
    feedback_id: u64 = 0,
    // Repaint changed the stationary target (cursor, tooltip and link hover).
    feedback_only: bool = false,
    visibility_interrupted: bool = false,
    // Publication serial of the windows sampled by this display tick.
    geometry_frame: ?u32 = null,
    input: t.Input,
    // Capture click time before queueing: SHIORI may still be speaking.
    at: ?u64 = null,
    os_event: ?*const @import("platform/os_events.zig").Transition = null,
    hit: t.Hit = .{},
    moved: bool = false,
    generation: u64 = 0,
    editor_serial: u64 = 0,
    control: ?t.Control = null,
    relations: ?screen.Relations = null,
};

pub const Input = struct {
    memory: Arena,
    value: Gesture,
    release_after: bool = false,
    movement_peers: []const @import("desktop/window_move.zig").Peer = &.{},

    fn copy(memory: Arena, gesture: Gesture) !Input {
        var result = Input{ .memory = memory, .value = gesture };
        errdefer result.memory.deinit();
        const a = result.memory.allocator();
        result.value.input.text = try a.dupe(u8, gesture.input.text);
        if (gesture.input.drop_paths.len != 0) result.value.input.drop_paths = try a.dupe(u8, gesture.input.drop_paths);
        result.value.input.key = try a.dupe(u8, gesture.input.key);
        result.value.input.handles = try a.dupe(t.WindowHandles, gesture.input.handles);
        if (gesture.input.geometry) |data| result.value.input.geometry = try data.copy(a);
        if (gesture.relations) |relations| result.value.relations = try relations.copy(a);
        result.value.hit.region.name = try a.dupe(u8, gesture.hit.region.name);
        if (result.value.control) |*cmd| {
            cmd.value = try a.dupe(u8, cmd.value);
            if (cmd.recent) |key| cmd.recent = try key.copy(a);
            // Native menu actions have no SakuraScript parameter tail.
            std.debug.assert(cmd.args.len == 0);
        }
        return result;
    }
};

pub const Display = struct {
    shell_scale: u32,
    balloon_scale: u32,
    topmost: bool,

    pub fn from(settings: *const Settings) Display {
        return .{ .shell_scale = settings.shell_scale, .balloon_scale = settings.balloon_scale, .topmost = settings.topmost };
    }
};

/// Settings and the language code are inline values, never views of IPC data.
pub const SettingsUpdate = struct {
    settings: Settings,
    reset_inspector: bool = false,
    reload_language: bool = false,
    // Preserve a change followed by a reset even when a busy Ghost receives
    // both as one update. Only the changed fields cancel local overrides.
    changed: struct {
        topmost: bool = false,
        shell_scale: bool = false,
        balloon_scale: bool = false,
    } = .{},

    // Both the pipe and a switching interpreter can coalesce several Applies.
    // Keep effects from earlier snapshots, but use only the latest values.
    pub fn retainChanges(self: *SettingsUpdate, old: *const SettingsUpdate) void {
        self.reset_inspector = self.reset_inspector or old.reset_inspector or !old.settings.developer;
        if (old.reload_language and std.meta.eql(old.settings.language, self.settings.language))
            self.reload_language = true;
        inline for (comptime std.meta.fieldNames(Display)) |field| {
            if (@field(old.changed, field)) @field(self.changed, field) = true;
        }
    }
};

/// Keyboard and close messages belong to the window that received them,
/// which need not be the last character touched with the mouse.
const Exit = struct {
    kind: @FieldType(t.Control, "kind"),
    scope: u32,
    menu_scope: ?u32 = null,

    fn fromGesture(g: *const Gesture) ?Exit {
        if (g.control) |cmd| return switch (cmd.kind) {
            .close, .quit, .force_quit => .{ .kind = cmd.kind, .scope = cmd.scope, .menu_scope = cmd.menu_scope },
            else => null,
        };
        const scope = g.input.window.scope;
        if (g.input.kind == .close) return .{ .kind = .close, .scope = scope };
        if (g.input.kind != .key or g.input.key_up or !g.input.ctrl) return null;
        return switch (g.input.vk) {
            'W', 115 => .{ .kind = .close, .scope = scope }, // Ctrl+W, Ctrl+F4
            'Q' => .{ .kind = if (g.input.shift and !g.input.alt) .force_quit else .quit, .scope = scope },
            else => null,
        };
    }

    pub fn control(self: Exit) t.Control {
        return .{ .kind = self.kind, .scope = self.scope, .menu_scope = self.menu_scope };
    }
};

pub const GraphQuery = struct { ticket: u64, index: ?u8, depth: u8 };
pub const Job = union(enum) { input: Input, request: *Request, settings: SettingsUpdate, exit: Exit, movement: MoveResult, ai_graph: GraphQuery, messenger: messenger.Queued, deferred: Bytes, release_packages, release_keys, reset_declined, manager_proxy: bool };

test "inspector reset survives developer mode being re-enabled before the interpreter wakes" {
    var bridge: Bridge = .{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .jobs = .initBuffer(&.{}),
        .config = .{ .base = "", .identity = undefined, .settings = .{ .developer = true }, .headless = false, .trace = false },
    };
    defer bridge.deinit();
    bridge.queueSettings(.{ .settings = .{} });
    bridge.queueSettings(.{ .settings = .{ .developer = true } });
    const update = bridge.next().?.settings;
    try std.testing.expect(update.settings.developer and update.reset_inspector);
}

/// Once published the entire allocation belongs to the display. Immutable
/// catalog names are borrowed from Config, which outlives both threads.
pub const Snapshot = struct {
    memory: Arena,
    trace: runtime_log.Trace = .{},
    scene: t.Scene,
    groups: @import("desktop/window_groups.zig").Groups = .{},
    shell: t.Pack,
    balloon: t.Pack,
    generation: u64,
    balloon_frame: u32 = 0,
    read_geometry: bool = false,
    pointer_version: u64 = 0,
    input: bool = false,
    editor_serial: u64 = 0,
    topmost: bool = false,
    talk_window: t.TalkWindow = .{},
    popup: ?struct {
        point: t.Point,
        scope: u32,
        ghost_menu: bool,
        dialogue_mode: @import("session/dialogue_mode.zig").Mode,
        serial: u64 = 0,
        developer: bool = false,
        quiet: bool,
        can_minimize: bool,
        talk: t.TalkOptions = .{},
        manager_proxy: ?bool = null,
        temporary: bool = false,
        language: lang.Code = .{},
        languages: []const lang.Choice = &.{},
        encoding: ?@import("charset.zig").Fallback = null,
    } = null,
    resources: []const t.Resource = &.{},
    recent: Menu.Recent = .{},
    shells: []const t.Pack = &.{},
    ghosts: []const t.Pack = &.{},
    balloons: []const t.Pack = &.{},
    dress: []const Menu.Dress = &.{},
    mail: @import("session/biff.zig").Aliases = .{},
    show_taskbar: bool = false,
    reset: bool = false,
    reset_balloons: bool = false,
    minimize: bool = false,

    fn inheritResets(self: *Snapshot, previous: *const Snapshot) void {
        self.minimize = self.minimize or previous.minimize;
        self.read_geometry = self.read_geometry or previous.read_geometry;
        self.reset = self.reset or previous.reset;
        self.reset_balloons = self.reset_balloons or previous.reset_balloons;
    }

    /// Actor headers, frames and resolved wardrobe lists are already allocated
    /// in this snapshot. Copy only the text and attributes owned by the VM.
    pub fn freeze(self: *Snapshot, actors: []t.Actor) !void {
        const a = self.memory.allocator();
        for (actors) |*actor| {
            // Only the edited scope was already composed into this arena.
            if (actor.editor == null) actor.text = try a.dupe(u8, actor.text);
            actor.balloon_fallbacks = try a.dupe(u32, actor.balloon_fallbacks);
            if (actor.balloon_sender) |text| actor.balloon_sender = try a.dupe(u8, text);
            if (actor.balloon_number) |text| actor.balloon_number = try a.dupe(u8, text);
            const spans = try a.dupe(t.Span, actor.spans);
            const Palette = @import("sakura/link_style.zig").Palette;
            var previous: ?*const Palette = null;
            var frozen: ?*const Palette = null;
            var previous_name: Bytes = "";
            var frozen_name: Bytes = "";
            for (spans) |*span| {
                if (span.link_palette) |palette| {
                    if (previous != palette) {
                        const copy = try a.create(Palette);
                        copy.* = palette.*;
                        previous = palette;
                        frozen = copy;
                    }
                    span.link_palette = frozen;
                }
                // A single font selection may style every run in a dense
                // page. The VM retains the same slice until the next change.
                if (span.style.name) |name| {
                    if (previous_name.ptr != name.ptr or previous_name.len != name.len) {
                        frozen_name = try a.dupe(u8, name);
                        previous_name = name;
                    }
                    span.style.name = frozen_name;
                }
                if (span.layout) |*layout| {
                    if (layout.* != .picture) continue;
                    layout.picture.path = try a.dupe(u8, layout.picture.path);
                    layout.picture.scaling = try a.dupe(u8, layout.picture.scaling);
                }
            }
            actor.spans = spans;
            const links = try a.alloc(t.Link, actor.links.len);
            // Retain the displayed revision, never the callback ID or its arguments.
            for (links, actor.links) |*dst, src| dst.* = .{ .label = try a.dupe(u8, src.label), .anchor = src.anchor, .revision = src.revision, .visited = src.visited, .id = "" };
            actor.links = links;
        }
    }
};

test "freezing positioned text owns a long shared font without expanding it per glyph" {
    var name: [4096]u8 = @splat('N');
    const spans = try std.testing.allocator.alloc(t.Span, 1024);
    defer std.testing.allocator.free(spans);
    for (spans, 0..) |*span, i| span.* = .{ .start = i, .end = i + 1, .style = .{ .name = &name } };
    const text: [1024]u8 = @splat('X');
    var actors = [_]t.Actor{.{ .text = &text, .spans = spans }};
    const storage = try std.testing.allocator.alloc(u8, 3 * std.mem.sliceAsBytes(spans).len + 16384);
    defer std.testing.allocator.free(storage);
    var fixed = std.heap.FixedBufferAllocator.init(storage);
    const pack = t.Pack{ .name = "example", .path = "" };
    var snapshot = Snapshot{
        .memory = .init(fixed.allocator()),
        .generation = 0,
        .shell = pack,
        .balloon = pack,
        .scene = .{ .actors = &actors, .shell = "", .balloon = "" },
    };
    defer snapshot.memory.deinit();
    try snapshot.freeze(&actors);
    @memset(&name, 0);
    const expected: [4096]u8 = @splat('N');
    try std.testing.expectEqualStrings(&expected, actors[0].spans[1023].style.name.?);
}

test "a frozen picture outlives the script that supplied its filename and scaling" {
    var path = "badge.png".*;
    var scale = "150% 200%".*;
    const spans = [_]t.Span{.{ .start = 0, .end = 3, .layout = .{ .picture = .{ .path = &path, .scaling = &scale } } }};
    var actors = [_]t.Actor{.{ .text = "\u{fffc}", .spans = &spans }};
    const pack = t.Pack{ .name = "example", .path = "" };
    var snapshot = Snapshot{
        .memory = .init(std.testing.allocator),
        .generation = 0,
        .shell = pack,
        .balloon = pack,
        .scene = .{ .actors = &actors, .shell = "", .balloon = "" },
    };
    defer snapshot.memory.deinit();
    try snapshot.freeze(&actors);
    @memset(&path, 0);
    @memset(&scale, 0);
    const image = snapshot.scene.actors[0].spans[0].layout.?.picture;
    try std.testing.expectEqualStrings("badge.png", image.path);
    try std.testing.expectEqualStrings("150% 200%", image.scaling);
}

const stopped_notice = "{\"kind\":\"stopped\"}\n";
const failed_notice = "{\"kind\":\"failed\"}\n";

const draining_notice = "{\"kind\":\"draining\"}\n";

pub fn endedReport(report: Bytes) bool {
    if (std.mem.endsWith(u8, report, stopped_notice) or std.mem.endsWith(u8, report, failed_notice) or std.mem.endsWith(u8, report, draining_notice)) return true;
    // A successful departure can include public script and Shell data.
    // Only the last newline-delimited notice belongs to the terminal slot.
    const trimmed = std.mem.trimEnd(u8, report, "\n");
    const start = if (std.mem.findScalarLast(u8, trimmed, '\n')) |i| i + 1 else 0;
    return std.mem.startsWith(u8, trimmed[start..], "{\"kind\":\"stopped\",");
}

test "web consent expires with a peer departure carrying script and Shell references" {
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .empty };
    defer bridge.deinit();
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try bridge.signal(a, .{ .kind = .web_permission, .scope = 7 });
    try std.testing.expect(!endedReport(bridge.outbox.items));
    bridge.final_report = try encode(bridge.gpa, Notice{ .kind = .stopped, .script = "Bye\\e", .shell = "Light" });
    bridge.finish();
    const report = try bridge.poll(a);
    try std.testing.expect(endedReport(report));
    var frames = std.mem.tokenizeScalar(u8, report, '\n');
    try std.testing.expectEqual(.web_permission, (try decode(Notice, a, frames.next().?)).kind);
    try std.testing.expectEqualStrings("Bye\\e", (try decode(Notice, a, frames.next().?)).script);
}

// One live native popup per resident. Its one-shot choice must not compete
// for space with pointer events. Only sites can return a URL to the UI;
// a clock selection is bound to the page on which its menu was opened.
const BalloonView = packed struct(u64) {
    side: enum(u2) { auto, left, right } = .auto,
    extent: u30 = 0,
    frame: u32 = 0,
};

const SiteMailbox = struct {
    serial: u64 = 0,
    state: enum { idle, open, processing } = .idle,
    ghost_menu: bool = false,
    clock: ?struct { scope: u32, generation: u64 } = null,
    pending: ?Input = null,
    accepted: ?[]u8 = null,

    fn invalidate(self: *SiteMailbox, gpa: Allocator) void {
        if (self.pending) |*item| item.memory.deinit();
        if (self.accepted) |url| gpa.free(url);
        self.* = .{ .serial = self.serial +% 1 };
    }
};

pub const Bridge = struct {
    io: Io,
    gpa: Allocator,
    config: Config,
    journal: runtime_log.Journal = .{},
    // The mutex protects the bounded FIFO and pending out-of-band updates.
    jobs: std.Deque(Job),
    closed: bool = false,
    pending_request: ?*Request = null,
    pending_graph: ?GraphQuery = null,
    graph_ticket: ?u64 = null,
    graph_result: ?Bytes = null,
    pending_message: ?messenger.Queued = null,
    message_active: bool = false,
    deferred: messenger.Backlog = .{},
    retry_temporary: bool = false,
    pending_exit: ?Exit = null,
    pending_display: ?Input = null,
    // Native minimize/restore transitions alternate. Keep all of them in
    // order, without allocating a queue or competing with pointer events.
    window_minimized: bool = false,
    window_changes: u64 = 0,
    window_delivered: u64 = 0,
    tray_report: ?bool = null,
    os_events: @import("platform/os_events.zig").Pending = .{},
    pending_relations: ?Input = null,
    cursor: ?t.Point = null,
    window_report: [t.max_scopes]screen.Window = undefined,
    report_count: ?usize = null,
    movements: [t.max_scopes]MoveResult = undefined,
    movement_count: usize = 0,
    wake: Io.Event = .unset,
    booted: Io.Event = .unset,
    public_username_json: Bytes = "",
    presented: Io.Event = .unset,
    window_error: ?anyerror = null,
    failure: ?anyerror = null,
    ended: Io.Event = .unset,
    stop: Io.Event = .unset,
    activate: Io.Event = .unset,
    tray_available: std.atomic.Value(bool) = .init(false),
    display_dpi: std.atomic.Value(u32) = .init(96),
    restore_minimized: std.atomic.Value(bool) = .init(false),
    mutex: Io.Mutex = .init,
    // Interpreter-owned until publish attaches it to the next snapshot.
    read_geometry: bool = false,
    pending: ?Snapshot = null,
    pending_menu: ?Snapshot = null,
    pending_feedback: ?Feedback = null,
    requesting_since: std.atomic.Value(u64) = .init(0),
    selection_source: @import("scene.zig").SelectionSource = .{},
    site: SiteMailbox = .{},
    active_menu: std.atomic.Value(u64) = .init(0),
    pointer_held: std.atomic.Value(bool) = .init(false),
    // Only a key's assignment crosses to the desktop; the interpreter
    // owns all held state and SHIORI transitions.
    pad_keys: [4]std.atomic.Value(u64) = @splat(.init(0)),
    peer_keys: [4]std.atomic.Value(u64) = @splat(.init(0)),
    pad_report: ?[4]u64 = null,
    routing_pad: bool = false,
    release_pending: bool = false,
    release_peers: bool = false,
    pending_settings: ?SettingsUpdate = null,
    display_defaults: ?Display = null,
    display_pins: ?personal.Pins = null,
    outbox: std.ArrayList(u8) = .empty,
    // Written once before ended is set. The supervisor must not see a
    // stopped report while OnDestroy or backend shutdown is still pending.
    final_report: Bytes = "",
    open_settings: std.atomic.Value(bool) = .init(false),
    explorer_changed: std.atomic.Value(bool) = .init(false),
    sound: @import("sound/engine.zig").Engine = .{},
    // Actor slots are append-only. Publish the actual unscaled canvas and
    // its side as one sample; the VM never borrows a frame or native handle.
    balloon_views: [t.max_scopes]std.atomic.Value(BalloonView) = @splat(.init(.{})),
    calendar: @import("explorer/calendar/delivery.zig").Inbox = .{},

    pub fn deinit(self: *Bridge) void {
        self.sound.deinit(self.io, self.gpa);
        self.journal.deinit();
        self.calendar.deinit();
        if (self.pending_message) |queued| self.gpa.free(queued.request.body);
        self.deferred.discard(self.gpa);
        if (self.pending) |*s| s.memory.deinit();
        if (self.pending_menu) |*s| s.memory.deinit();
        if (self.pending_feedback) |*f| f.memory.deinit();
        self.site.invalidate(self.gpa);
        if (self.pending_display) |*entry| entry.memory.deinit();
        if (self.pending_relations) |*entry| entry.memory.deinit();
        self.os_events.deinit();
        self.outbox.deinit(self.gpa);
        self.gpa.free(self.final_report);
        if (self.graph_result) |result| self.gpa.free(result);
    }

    pub fn signal(self: *Bridge, a: Allocator, message: Notice) !void {
        const data = try encode(a, message);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (!try self.appendNotice(data)) {
            if (message.kind == .pad_button) {
                self.release_peers = true;
                return;
            }
            return error.OutboxFull;
        }
        // A switch can end without stopping this interpreter. Open the pipe
        // gate before the supervisor observes cancellation or a parked slot.
        if (message.kind == .switch_cancelled or message.kind == .cache_suspended) self.deferred.closing = false;
    }

    fn appendNotice(self: *Bridge, data: Bytes) !bool {
        if (data.len + self.outbox.items.len + 1 > ipc.max_payload - 160) return false;
        try self.outbox.ensureUnusedCapacity(self.gpa, data.len + 1);
        self.outbox.appendSliceAssumeCapacity(data);
        self.outbox.appendAssumeCapacity('\n');
        return true;
    }

    fn messengerBusy(self: *const Bridge) bool {
        return self.pending_message != null or self.message_active or self.deferred.busy();
    }

    // Only the interpreter emits expiry requests. A busy acknowledgement
    // releases exactly one retry after the draft and its backlog have drained.
    pub fn temporaryReady(self: *Bridge, pending: bool) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if ((pending and !self.retry_temporary) or self.messengerBusy() or self.deferred.closing) return false;
        self.retry_temporary = false;
        return true;
    }

    // Keep the pipe reader free to acknowledge polls and settings while the
    // interpreter is busy. The one credit includes work already in SHIORI.
    pub fn queueMessenger(self: *Bridge, draft: messenger.Request) !void {
        if (self.config.headless) return error.GhostStopped;
        try messenger.validate(draft.body);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed or self.stop.isSet() or self.deferred.closing) return error.GhostStopped;
        if (self.messengerBusy()) return error.MessengerBusy;
        self.pending_message = .{
            .request = .{ .serial = draft.serial, .body = try self.gpa.dupe(u8, draft.body) },
            .expires = time(self.io) +| messenger.max_wait_ms,
        };
        self.wake.set(self.io);
    }

    pub fn releaseMessenger(self: *Bridge, queued: messenger.Queued) void {
        self.gpa.free(queued.request.body);
        self.mutex.lockUncancelable(self.io);
        self.message_active = false;
        self.messengerDrained();
        self.mutex.unlock(self.io);
    }

    // The pipe reader must not park in submit() behind OnCommunicate: that
    // would block the supervisor's very next poll, even for an SSTP request.
    // Never acknowledge an operation that requires an interpreter result.
    pub fn deferForMessenger(self: *Bridge, notice: ?*const Notice, raw: Bytes) !bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // A switch queued behind OnCommunicate is still cancellable. A
        // release retires a hold; it never acquires a new one or runs SHIORI.
        const releasing = if (notice) |msg| msg.kind == .explorer and msg.explorer != null and
            msg.explorer.?.kind == .reserve and msg.explorer.?.paths.len == 0 else false;
        if (self.deferred.closing and !releasing and (notice == null or (notice.?.kind != .quit and notice.?.kind != .baseware_updating))) return error.GhostStopped;
        if (!self.messengerBusy()) return false;
        if (self.closed or self.stop.isSet()) return error.GhostStopped;
        const msg = notice orelse return error.PackageBusy;
        // Acknowledging Begin lets the supervisor publish the staged .ics.
        // Other calendar status notifications can still use the FIFO.
        if (msg.beginsCalendarPost()) return error.PackageBusy;
        switch (msg.kind) {
            .close, .quit, .baseware_updating, .switch_ghost, .reload => {
                // A farewell always fits and supersedes unplayed work. The
                // active SHIORI call retains its own input until it returns.
                self.deferred.discard(self.gpa);
                if (self.pending_message) |queued| self.gpa.free(queued.request.body);
                self.pending_message = null;
                try self.deferred.push(self.gpa, raw);
                self.deferred.closing = true;
            },
            .explorer => {
                const cmd = msg.explorer orelse return error.InvalidWorkerCommand;
                if (cmd.kind == .query) self.deferred.redraw = true;
                // Do not strand an existing hold behind a saturated FIFO.
                // No new reservation can be acquired while this is pending.
                // In particular, headline success commits the sensor cache;
                // a queued and potentially discarded command is not delivery.
                if (!releasing) return error.PackageBusy;
                self.deferred.release_packages = true;
            },
            // Do not replay stale prompt or last-resident permission. The
            // empty response means no close; ask the supervisor again later.
            .temporary_idle => self.retry_temporary = true,
            .reset_display => {
                // A successful edit requires the live preflight and cannot be
                // deferred. A failed preflight must release the reset barrier.
                if (msg.overrides != null) return error.PackageBusy;
                self.deferred.reset_declined = true;
            },
            // The supervisor broadcasts the current checkmark, not a toggle.
            // Keep only its latest value even when the notice FIFO is full.
            .manager_proxy => self.deferred.manager_proxy = msg.manager_proxy orelse return error.InvalidWorkerCommand,
            .event,
            .talk_before,
            .talk_after,
            .surface,
            .peers,
            .activate,
            .media,
            .refresh,
            .update_results,
            .calendar_status,
            .web_decision,
            .sntp_decision,
            .system_status,
            .activity,
            .voice_begin,
            .voice_result,
            .voice_enable,
            .asset_done,
            .address_result,
            .balloon_accept,
            .balloon_decline,
            .other_ghost_vanished,
            .peer_declined,
            .vanish_declined,
            .install_begin,
            .install_success,
            .install_reroute,
            .install_error,
            .install_all,
            => try self.deferred.push(self.gpa, raw),
            else => return error.PackageBusy,
        }
        self.wake.set(self.io);
        return true;
    }

    fn messengerDrained(self: *Bridge) void {
        if (!self.deferred.redraw or self.deferred.busy() or self.deferred.closing or self.closed) return;
        self.deferred.redraw = false;
        self.explorer_changed.store(true, .release);
    }

    pub fn releaseDeferred(self: *Bridge, raw: Bytes) void {
        self.gpa.free(raw);
        self.mutex.lockUncancelable(self.io);
        self.deferred.running = false;
        self.messengerDrained();
        self.mutex.unlock(self.io);
    }

    pub fn queueCalendar(self: *Bridge, event: t.Event, expires: ?i64, generation: u64) !void {
        try self.calendar.offer(self.gpa, event, expires, generation);
        self.wake.set(self.io);
    }

    // Cursor polling should not schedule a VM pass for every pixel moved.
    pub fn setCursor(self: *Bridge, point: ?t.Point) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.cursor = point;
    }

    pub fn cursorPosition(self: *Bridge) ?t.Point {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.cursor;
    }

    // SHIORI needs every transition, but the tray only needs the latest
    // accepted state. Keep it pending if this poll's outbox is full.
    pub fn reportTrayMinimized(self: *Bridge, minimized: bool) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.tray_report = minimized;
    }

    pub fn reportWindows(self: *Bridge, windows: []const screen.Window) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        @memcpy(self.window_report[0..windows.len], windows);
        self.report_count = windows.len;
    }

    pub fn queueRelations(self: *Bridge, relations: screen.Relations, groups: []const screen.Group) !void {
        var next_input = try Input.copy(.init(self.gpa), .{ .input = .{ .kind = .tick }, .relations = relations });
        errdefer next_input.memory.deinit();
        next_input.movement_peers = try screen.movementPeers(next_input.memory.allocator(), groups, self.config.identity.id);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) {
            var owner = next_input.memory;
            owner.deinit();
            return;
        }
        if (self.pending_relations) |*old| old.memory.deinit();
        self.pending_relations = next_input;
        self.wake.set(self.io);
    }

    /// The pipe reader only hands off a value. The interpreter remains the
    /// sole producer and can be inside a previous, now superseded exchange.
    pub fn queueGraph(self: *Bridge, query: ?GraphQuery) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return error.GhostStopped;
        if (self.graph_result) |result| self.gpa.free(result);
        self.graph_result = null;
        self.graph_ticket = if (query) |q| q.ticket else null;
        self.pending_graph = query;
        if (query != null) self.wake.set(self.io);
    }

    pub fn graphReply(self: *Bridge, ticket: u64, value: ?Bytes) !void {
        const data = try encode(self.gpa, Notice{ .kind = .ai_graph_result, .graph_ticket = ticket, .graph_value = value });
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.graph_ticket != ticket) return self.gpa.free(data);
        self.graph_ticket = null;
        self.graph_result = data;
    }

    pub fn poll(self: *Bridge, a: Allocator) !Bytes {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        // Give lifecycle notices priority. A saturated outbox can defer a
        // graph reply to the next poll without losing either payload.
        if (self.release_peers) {
            if (try self.appendNotice("{\"kind\":\"pad_button\"}")) self.release_peers = false;
        }
        if (self.tray_report) |minimized| {
            const state = try encode(a, Notice{ .kind = .tray, .tray = .{ .minimized = minimized } });
            if (try self.appendNotice(state)) self.tray_report = null;
        }
        if (self.graph_result) |result| {
            if (try self.appendNotice(result)) {
                self.gpa.free(result);
                self.graph_result = null;
            }
        }
        // This poll can only arrive after the controller handled the
        // previous report, including updating the other residents.
        if (self.routing_pad) {
            self.routing_pad = false;
            self.wake.set(self.io);
        }
        var prefix: Bytes = if (self.open_settings.swap(false, .acq_rel)) "{\"kind\":\"open_settings\"}\n" else "";
        if (self.pad_report) |mask| {
            // Register before peer_boot or cache_suspended in this batch.
            const assignment = try encode(a, Notice{ .kind = .pad_interest, .pad_mask = mask });
            if (assignment.len + self.outbox.items.len + 1 <= ipc.max_payload - 160) {
                prefix = try std.mem.concat(a, u8, &.{ assignment, "\n", prefix });
                self.pad_report = null;
                self.routing_pad = true;
            }
        }
        const changed: Bytes = if (self.explorer_changed.swap(false, .acq_rel)) "{\"kind\":\"explorer_changed\"}\n" else "";
        const consumed: Bytes = switch (self.calendar.consumed.swap(.none, .acq_rel)) {
            .none => "",
            .taken => "{\"kind\":\"calendar\"}\n",
            .cancelled => "{\"kind\":\"calendar\",\"calendar_cancelled\":true}\n",
        };
        // A full batch can leave no room for a farewell. Mark it as
        // draining so the supervisor does not open stale consent dialogs.
        const suffix: Bytes = if (!self.ended.isSet())
            ""
        else if (self.failure != null)
            failed_notice
        else if (self.final_report.len == 0)
            stopped_notice
        else if (self.final_report.len + self.outbox.items.len + prefix.len + changed.len + consumed.len > ipc.max_payload)
            draining_notice
        else
            self.final_report;
        if (self.report_count) |count| {
            const report = try encode(a, Notice{ .kind = .geometry, .windows = self.window_report[0..count] });
            if (report.len + self.outbox.items.len + 1 + prefix.len + changed.len + consumed.len + suffix.len <= ipc.max_payload) {
                const data = try std.mem.concat(a, u8, &.{ prefix, changed, consumed, self.outbox.items, report, "\n", suffix });
                self.report_count = null;
                self.outbox.clearRetainingCapacity();
                return data;
            }
        }
        if (prefix.len == 0 and self.outbox.items.len == 0 and consumed.len == 0 and suffix.len == 0) return changed;
        if (prefix.len == 0 and self.outbox.items.len == 0 and consumed.len == 0 and changed.len == 0) return suffix;
        const data = try std.mem.concat(a, u8, &.{ prefix, changed, consumed, self.outbox.items, suffix });
        self.outbox.clearRetainingCapacity();
        return data;
    }

    pub fn publish(self: *Bridge, snapshot: Snapshot) void {
        self.mutex.lockUncancelable(self.io);
        // Preserve complete popup data rather than merging its coordinates
        // into an unrelated glyph frame with no resources or dress entries.
        const slot = if (snapshot.popup != null) &self.pending_menu else &self.pending;
        var old = slot.*;
        slot.* = snapshot;
        if (self.read_geometry) {
            slot.*.?.read_geometry = true;
            self.read_geometry = false;
        }
        if (old) |*prev| slot.*.?.inheritResets(prev);
        var obsolete: ?Snapshot = null;
        if (slot.*.?.popup) |*opening| {
            self.site.invalidate(self.gpa);
            opening.serial = self.site.serial;
            if (self.pending_settings == null or self.pending_settings.?.settings.ghost_menu == opening.ghost_menu) {
                self.site.state = .open;
                self.site.ghost_menu = opening.ghost_menu;
                if (opening.dialogue_mode.allowsUser(.query_sntp) and Menu.offersClock(snapshot.resources, opening.scope))
                    self.site.clock = .{ .scope = opening.scope, .generation = snapshot.generation };
            }
            obsolete = self.pending;
            if (obsolete) |*prev| slot.*.?.inheritResets(prev);
            self.pending = null;
        }
        self.mutex.unlock(self.io);
        if (old) |*prev| prev.memory.deinit();
        if (obsolete) |*prev| prev.memory.deinit();
    }

    pub fn take(self: *Bridge) ?Snapshot {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const slot = if (self.pending_menu != null) &self.pending_menu else &self.pending;
        const result = slot.*;
        slot.* = null;
        return result;
    }

    pub fn publishFeedback(self: *Bridge, value: Feedback) void {
        self.mutex.lockUncancelable(self.io);
        var old = self.pending_feedback;
        self.pending_feedback = value;
        self.mutex.unlock(self.io);
        if (old) |*f| f.memory.deinit();
    }

    pub fn takeFeedback(self: *Bridge) ?Feedback {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const result = self.pending_feedback;
        self.pending_feedback = null;
        return result;
    }

    pub fn revokeSites(self: *Bridge) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        self.site.invalidate(self.gpa);
    }

    pub fn takeClockChoice(self: *Bridge, cmd: t.Control, generation: u64, ghost_menu: bool) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.site.state != .processing or self.site.serial != cmd.site_serial or self.closed or self.stop.isSet()) return false;
        const clock = self.site.clock orelse return false;
        self.site.state = .idle;
        self.site.clock = null;
        return clock.scope == cmd.scope and clock.generation == generation and self.site.ghost_menu == ghost_menu;
    }

    /// Only Session calls this, after the original choice has reached SHIORI.
    /// A settings change can revoke the popup while the worker is in the DLL.
    pub fn acceptSite(self: *Bridge, serial: u64, url: Bytes) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (serial != self.site.serial or self.site.state != .processing or self.closed or self.stop.isSet()) return;
        self.site.state = .idle;
        self.site.accepted = try self.gpa.dupe(u8, url);
    }

    /// Transfer the acknowledgement to the UI exactly once.
    pub fn takeSite(self: *Bridge) ?[]u8 {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed or self.stop.isSet()) return null;
        const url = self.site.accepted;
        self.site.accepted = null;
        return url;
    }

    pub fn interacting(self: *Bridge) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.active_menu.load(.acquire) != 0 or self.pointer_held.load(.acquire) or
            self.site.pending != null or self.pending_menu != null or self.pending_exit != null or self.window_changes != 0) return true;
        if (self.pending_display) |*pending| {
            const status = &pending.value;
            if (status.visibility_interrupted or !status.input.shell_visible or status.input.offscreen) return true;
        }
        // A queued supervisor request may itself be the idle acknowledgement.
        for (0..self.jobs.len) |i| if (self.jobs.atPtr(i).* == .input) return true;
        return false;
    }

    pub fn updateAssignments(self: *Bridge, pad: *const @import("input/gamepad.zig").Pad, resuming: bool) void {
        var report: [4]u64 = @splat(0);
        var changed = false;
        for (&self.pad_keys, &report, 0..) |*word, *mask, i| {
            for (0..64) |bit| if (pad.assigned(@intCast(i * 64 + bit))) {
                mask.* |= @as(u64, 1) << @intCast(bit);
            };
            if (word.swap(mask.*, .acq_rel) != mask.*) changed = true;
        }
        // A farewell can be the last notice consumed before suspension.
        // Re-advertise even an empty mask after resuming from the cache.
        if ((changed or resuming) and !self.config.headless) {
            self.mutex.lockUncancelable(self.io);
            defer self.mutex.unlock(self.io);
            self.pad_report = report;
        }
    }

    pub fn padRoutingPending(self: *Bridge) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        return self.routing_pad or self.pad_report != null;
    }

    pub fn setPeerAssignments(self: *Bridge, mask: [4]u64) void {
        for (&self.peer_keys, mask) |*word, bits| word.store(bits, .release);
    }

    pub fn peerAssigned(self: *const Bridge, vk: u8) bool {
        return (self.peer_keys[vk / 64].load(.acquire) & (@as(u64, 1) << @truncate(vk))) != 0;
    }

    pub fn postPad(self: *Bridge, key: ?u8, down: bool) !void {
        try self.post(.{ .pad_only = true, .input = if (key) |vk|
            .{ .kind = .key, .vk = vk, .key_up = !down }
        else
            .{ .kind = .focus_lost } });
    }

    pub fn assigned(self: *const Bridge, input: t.Input) bool {
        if (input.kind != .key) return false;
        const vk = if (input.physical_vk == 0) input.vk else input.physical_vk;
        return vk < 256 and (self.pad_keys[vk / 64].load(.acquire) & (@as(u64, 1) << @truncate(vk))) != 0;
    }

    pub fn post(self: *Bridge, gesture: Gesture) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return;
        if (gesture.control) |cmd| if (cmd.kind == .portal or cmd.kind == .recommend or cmd.kind == .query_sntp or cmd.kind == .call_temporary or cmd.kind == .keep_temporary) {
            if (self.site.state != .open or cmd.site_serial != self.site.serial or self.stop.isSet()) return;
            if (cmd.kind == .call_temporary or cmd.kind == .keep_temporary) {
                // Only a displayed native menu may grant a temporary call or keep.
                if (cmd.site_serial == 0 or self.active_menu.cmpxchgStrong(cmd.site_serial, 0, .acq_rel, .acquire) != null) return;
            } else if (cmd.kind == .query_sntp) {
                if (self.site.clock == null or cmd.value.len != 0 or cmd.args.len != 0) return;
            } else if (!self.site.ghost_menu) return;
            self.site.pending = try Input.copy(.init(self.gpa), gesture);
            if (cmd.kind != .query_sntp) self.site.clock = null;
            self.site.state = .idle;
            self.wake.set(self.io);
            return;
        };
        const bound = gesture.control == null and gesture.editor_serial == 0 and self.assigned(gesture.input);
        const exiting = if (bound) null else Exit.fromGesture(&gesture);
        if (exiting) |exit| {
            self.site.invalidate(self.gpa);
            // A forced exit must survive both a full FIFO and any pending
            // ordinary exit, which the current dialogue might reject.
            if (self.pending_exit) |prior| {
                if (prior.kind == .force_quit or prior.kind == exit.kind or (prior.kind == .quit and exit.kind == .close)) return;
            }
            self.pending_exit = exit;
        } else if (gesture.os_event) |event| {
            try self.os_events.push(self.gpa, event, self.window_delivered +% self.window_changes);
        } else if (gesture.input.kind == .minimize or gesture.input.kind == .restore) {
            const minimized = gesture.input.kind == .minimize;
            if (self.window_minimized == minimized) return;
            self.window_minimized = minimized;
            self.window_changes += 1;
        } else if (gesture.input.kind == .tick and gesture.control == null and
            (gesture.input.screen.x > 0 or gesture.input.handles.len != 0 or gesture.input.geometry != null))
        {
            // Geometry changes and handle discovery share one ordered slot.
            // A newer geometry-only tick must not erase unpublished HWNDs.
            if (self.pending_display) |*old| {
                var merged = gesture;
                // Preserve an intervening hide even if a slow SHIORI only
                // consumes the eventual remap and its current geometry.
                merged.visibility_interrupted = old.value.visibility_interrupted or !old.value.input.shell_visible or old.value.input.offscreen;
                if (merged.input.handles.len == 0) merged.input.handles = old.value.input.handles;
                const next_input = try Input.copy(.init(self.gpa), merged);
                old.memory.deinit();
                old.* = next_input;
            } else self.pending_display = try Input.copy(.init(self.gpa), gesture);
        } else {
            const full = self.jobs.len == self.jobs.buffer.len;
            var memory = Arena.init(self.gpa);
            // Preserve turns of a captured stroke until the queue is half
            // full. Plain motion still coalesces; a discrete event wins at
            // capacity. Never replace a move preceding a pending request.
            const coalesce = gesture.input.kind == .move and (!gesture.moved or self.jobs.len >= self.jobs.buffer.len / 2);
            if (self.jobs.backPtr()) |tail| {
                if (tail.* == .input and tail.input.value.input.kind == .move and
                    self.pending_request == null and (coalesce or full))
                {
                    memory = self.jobs.popBack().?.input.memory;
                    _ = memory.reset(.retain_capacity);
                }
            }
            if (self.jobs.len == self.jobs.buffer.len) {
                // A dropped release must never leave movement held indefinitely.
                if (gesture.input.key_up or (gesture.input.kind == .focus_lost and !gesture.input.pointer_only)) {
                    // Each lost release belongs after its own last queued
                    // press. A second overflow must not move the first one.
                    var i = self.jobs.len;
                    while (i != 0) {
                        i -= 1;
                        const job = self.jobs.atPtr(i);
                        if (job.* != .input or job.input.value.input.kind != .key or job.input.value.input.key_up) continue;
                        job.input.release_after = true;
                        break;
                    } else self.release_pending = true;
                    self.wake.set(self.io);
                }
                return;
            }
            var queued = try Input.copy(memory, gesture);
            // Compare presses across resident pipes at admission, not when
            // the respective SHIORIs finish their current frames.
            if (gesture.input.kind == .key and !gesture.pad_only and gesture.editor_serial == 0)
                queued.value.pad_time = history.moment(self.io);
            self.jobs.pushBackAssumeCapacity(.{ .input = queued });
        }
        self.wake.set(self.io);
    }

    // A saturated gesture FIFO must not strand a script waiting for movement.
    // A scope waits for acknowledgement before the next move, except when
    // switching Shells discards a whole generation of outstanding requests.
    pub fn reportMovements(self: *Bridge, results: []const MoveResult) void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return;
        for (results) |result| {
            for (self.movements[0..self.movement_count]) |*old| {
                if (old.scope != result.scope) continue;
                old.* = result;
                break;
            } else {
                self.movements[self.movement_count] = result;
                self.movement_count += 1;
            }
        }
        self.wake.set(self.io);
    }

    /// Independent of the bounded gesture queue. A menu-only change must
    /// not lose the pending import, nor transfer it to another language.
    pub fn queueSettings(self: *Bridge, update: SettingsUpdate) void {
        self.mutex.lockUncancelable(self.io);
        if (self.closed) {
            self.mutex.unlock(self.io);
            return;
        }
        // Revocation must reach the device even while SHIORI is busy.
        self.sound.allowDisc(self.io, !self.config.headless and update.settings.audio_cd);
        if (!update.settings.ghost_menu) self.site.invalidate(self.gpa);
        var merged = update;
        if (self.pending_settings) |*old| merged.retainChanges(old);
        const before = self.display_defaults orelse Display.from(&self.config.settings);
        const after = Display.from(&update.settings);
        if (!std.meta.eql(before, after)) {
            inline for (comptime std.meta.fieldNames(Display)) |field| {
                if (@field(before, field) != @field(after, field)) @field(merged.changed, field) = true;
            }
            self.discardOverrides(before, after);
        }
        self.display_defaults = after;
        self.pending_settings = merged;
        self.mutex.unlock(self.io);
        self.wake.set(self.io);
    }

    // Settings bypass the FIFO. Remove superseded menu gestures entirely:
    // their carrier tick has no screen geometry and must never be dispatched.
    // Use this Apply's delta, not the accumulated changes of earlier Applies.
    fn discardOverrides(self: *Bridge, before: Display, after: Display) void {
        var keep: usize = 0;
        for (0..self.jobs.len) |i| {
            const job = self.jobs.atPtr(i);
            if (job.* == .input) if (job.input.value.control) |cmd| switch (cmd.kind) {
                inline .topmost, .shell_scale, .balloon_scale => |kind| {
                    const field = @tagName(kind);
                    const pinned = self.display_pins orelse self.config.personal.pinned;
                    if (!@field(pinned, field) and @field(before, field) != @field(after, field)) {
                        job.input.memory.deinit();
                        continue;
                    }
                },
                else => {},
            };
            if (i != keep) self.jobs.atPtr(keep).* = job.*;
            keep += 1;
        }
        if (keep == self.jobs.len) return;
        self.jobs.len = keep;
        // A waiting synchronous request precedes any newly posted gestures.
        if (self.pending_request) |request| {
            self.jobs.pushBackAssumeCapacity(.{ .request = request });
            self.pending_request = null;
        }
    }

    fn enqueueRequest(self: *Bridge, request: *Request) !void {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.closed) return error.GhostStopped;
        // There is one synchronous pipe reader. Reserve its place at the
        // tail rather than blocking on space or competing with UI posts.
        std.debug.assert(self.pending_request == null);
        self.jobs.pushBackBounded(.{ .request = request }) catch {
            self.pending_request = request;
        };
    }

    pub fn submit(self: *Bridge, a: Allocator, command: Command) !Bytes {
        var request: Request = .{ .arena = a, .command = command };
        try self.enqueueRequest(&request);
        self.wake.set(self.io);
        request.done.waitUncancelable(self.io);
        return request.result;
    }

    pub fn shutdown(self: *Bridge) void {
        self.stop.set(self.io);
        self.wake.set(self.io);
    }

    // A synchronous SHIORI call can outlast the hover timer. Inspect the
    // bounded queue only at expiry, without consuming or reordering jobs.
    pub fn pointerQueued(self: *Bridge) bool {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        for (0..self.jobs.len) |i| {
            const job = self.jobs.atPtr(i);
            if (job.* != .input) continue;
            if (job.input.value.feedback_only) return true;
            switch (job.input.value.input.kind) {
                .move, .leave, .focus_lost, .minimize, .down, .up, .double_click, .wheel, .drag_start, .drag_end => return true,
                else => {},
            }
        }
        return false;
    }

    pub fn next(self: *Bridge) ?Job {
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (self.pending_exit) |exit| {
            self.pending_exit = null;
            return .{ .exit = exit };
        }
        if (self.pending_message == null and !self.message_active and !self.deferred.running) {
            if (self.deferred.release_packages) {
                self.deferred.release_packages = false;
                self.messengerDrained();
                return .release_packages;
            }
            if (self.deferred.reset_declined) {
                self.deferred.reset_declined = false;
                self.messengerDrained();
                return .reset_declined;
            }
            if (self.deferred.manager_proxy) |enabled| {
                self.deferred.manager_proxy = null;
                self.messengerDrained();
                return .{ .manager_proxy = enabled };
            }
            if (self.deferred.pop()) |raw| {
                self.deferred.running = true;
                return .{ .deferred = raw };
            }
        }
        if (self.pending_settings) |update| {
            self.pending_settings = null;
            return .{ .settings = update };
        }
        if (self.pending_message) |queued| {
            self.pending_message = null;
            self.message_active = true;
            return .{ .messenger = queued };
        }
        if (self.os_events.pop(self.window_delivered)) |event| {
            return .{ .input = .{ .memory = event.memory, .value = .{ .input = .{ .kind = .tick }, .os_event = event.value } } };
        }
        if (self.window_changes != 0) {
            const minimized = if (self.window_changes % 2 == 1) self.window_minimized else !self.window_minimized;
            self.window_changes -= 1;
            self.window_delivered +%= 1;
            return .{ .input = .{
                .memory = .init(self.gpa),
                .value = .{ .input = .{ .kind = if (minimized) .minimize else .restore } },
            } };
        }
        if (self.site.pending) |entry| {
            self.site.pending = null;
            self.site.state = .processing;
            return .{ .input = entry };
        }
        if (self.pending_display) |entry| {
            self.pending_display = null;
            return .{ .input = entry };
        }
        if (self.pending_relations) |entry| {
            self.pending_relations = null;
            return .{ .input = entry };
        }
        if (self.movement_count != 0) {
            const result = self.movements[0];
            self.movement_count -= 1;
            @memmove(self.movements[0..self.movement_count], self.movements[1 .. self.movement_count + 1]);
            return .{ .movement = result };
        }
        if (self.release_pending) {
            self.release_pending = false;
            return .release_keys;
        }
        const item = self.jobs.popFront();
        if (item != null and item.? == .input) self.release_pending = item.?.input.release_after;
        if (self.pending_request) |request| {
            self.pending_request = null;
            if (item == null) return .{ .request = request };
            self.jobs.pushBackAssumeCapacity(.{ .request = request });
        }
        if (item == null) if (self.pending_graph) |query| {
            self.pending_graph = null;
            return .{ .ai_graph = query };
        };
        return item;
    }

    pub fn finish(self: *Bridge) void {
        self.mutex.lockUncancelable(self.io);
        self.closed = true;
        self.mutex.unlock(self.io);
        while (self.next()) |job| switch (job) {
            .exit, .settings, .movement, .ai_graph, .release_packages, .release_keys, .reset_declined, .manager_proxy => {},
            .messenger => |queued| self.releaseMessenger(queued),
            .deferred => |raw| self.releaseDeferred(raw),
            .request => |r| r.done.set(self.io),
            .input => |value| {
                var owner = value.memory;
                owner.deinit();
            },
        };
        self.ended.set(self.io);
        self.booted.set(self.io);
    }
};

test "local messenger keeps one credit through processing and releases unsent drafts at shutdown" {
    var bridge = Bridge{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false },
        .jobs = .initBuffer(&.{}),
    };
    defer bridge.deinit();
    const first: messenger.Request = .{ .serial = 3, .body = "first" };
    const next_request: messenger.Request = .{ .serial = 4, .body = "next" };
    try bridge.queueMessenger(first);
    const active = (bridge.next() orelse return error.MissingMessage).messenger;
    try std.testing.expectError(error.MessengerBusy, bridge.queueMessenger(next_request));
    try std.testing.expect(bridge.next() == null);
    bridge.releaseMessenger(active);
    try bridge.queueMessenger(next_request);
    bridge.finish();
    try std.testing.expect(bridge.next() == null);
    try std.testing.expectError(error.GhostStopped, bridge.queueMessenger(first));
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    try std.testing.expectEqualStrings(stopped_notice, try bridge.poll(pool.allocator()));
}

test "local messenger coalesces manager proxy broadcasts across message and deferred releases" {
    var bridge = Bridge{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false },
        .jobs = .initBuffer(&.{}),
    };
    defer bridge.deinit();
    defer bridge.finish();
    const enable: Notice = .{ .kind = .manager_proxy, .manager_proxy = true };
    const disable: Notice = .{ .kind = .manager_proxy, .manager_proxy = false };
    const on = "{\"kind\":\"manager_proxy\",\"manager_proxy\":true}";
    const off = "{\"kind\":\"manager_proxy\",\"manager_proxy\":false}";
    const capacity = bridge.deferred.frames.len;
    try bridge.queueMessenger(.{ .serial = 1, .body = "held" });
    try std.testing.expect(try bridge.deferForMessenger(&enable, on));
    {
        const held = bridge.next().?.messenger;
        defer bridge.releaseMessenger(held);
        for (0..capacity) |_| try std.testing.expect(try bridge.deferForMessenger(&.{ .kind = .talk_before }, "{\"kind\":\"talk_before\"}"));
        try std.testing.expect(try bridge.deferForMessenger(&disable, off));
        try std.testing.expect(bridge.next() == null);
    }
    const update = bridge.next() orelse return error.LostProxy;
    try std.testing.expect(!update.manager_proxy);
    for (0..capacity) |i| {
        const raw = bridge.next().?.deferred;
        defer bridge.releaseDeferred(raw);
        try std.testing.expectEqualStrings("{\"kind\":\"talk_before\"}", raw);
        if (i + 1 == capacity) try std.testing.expect(try bridge.deferForMessenger(&enable, on));
    }
    const second: messenger.Request = .{ .serial = 2, .body = "next" };
    try std.testing.expectError(error.MessengerBusy, bridge.queueMessenger(second));
    try std.testing.expect(bridge.next().?.manager_proxy);
    try std.testing.expect(bridge.next() == null);
    try bridge.queueMessenger(second);
}

test "local messenger admits a package release even after a switch is queued" {
    var bridge = Bridge{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false },
        .jobs = .initBuffer(&.{}),
    };
    defer bridge.deinit();
    defer bridge.finish();
    try bridge.queueMessenger(.{ .serial = 1, .body = "held" });
    try std.testing.expect(try bridge.deferForMessenger(&.{ .kind = .switch_ghost }, "{\"kind\":\"switch_ghost\"}"));
    const release: Notice = .{ .kind = .explorer, .explorer = .{ .kind = .reserve } };
    try std.testing.expect(try bridge.deferForMessenger(&release, "{\"kind\":\"explorer\",\"explorer\":{\"kind\":\"reserve\"}}"));
    try std.testing.expectError(error.GhostStopped, bridge.deferForMessenger(&.{ .kind = .explorer, .explorer = .{ .kind = .reserve, .paths = &.{"/balloon/cloud"} } }, ""));
    try std.testing.expect(bridge.next().? == .release_packages);
}

test "local messenger bounds deferred peer traffic and always admits a pending quit" {
    var bridge = Bridge{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false },
        .jobs = .initBuffer(&.{}),
    };
    defer bridge.deinit();
    defer bridge.finish();
    try bridge.queueMessenger(.{ .serial = 1, .body = "held" });
    const held = bridge.next().?.messenger;
    const msg: Notice = .{ .kind = .talk_before };
    const raw = "{\"kind\":\"talk_before\"}";
    for (0..32) |_| try std.testing.expect(try bridge.deferForMessenger(&msg, raw));
    try std.testing.expectError(error.PackageBusy, bridge.deferForMessenger(&msg, raw));
    // Refusing a reset is a completion, not an ordinary notification. A full
    // queue must still release the user's later display gestures.
    try std.testing.expect(try bridge.deferForMessenger(&.{ .kind = .reset_display }, "{\"kind\":\"reset_display\"}"));
    const release: Notice = .{ .kind = .explorer, .explorer = .{ .kind = .reserve } };
    try std.testing.expect(try bridge.deferForMessenger(&release, "{\"kind\":\"explorer\",\"explorer\":{\"kind\":\"reserve\"}}"));
    try bridge.post(.{ .input = .{ .kind = .close } });
    bridge.releaseMessenger(held);
    try std.testing.expectEqual(.close, bridge.next().?.exit.kind);
    try std.testing.expect(bridge.next().? == .release_packages);
    try std.testing.expect(bridge.next().? == .reset_declined);
    try std.testing.expect(try bridge.deferForMessenger(&.{ .kind = .switch_ghost }, "{\"kind\":\"switch_ghost\"}"));
    try std.testing.expect(try bridge.deferForMessenger(&.{ .kind = .baseware_updating }, "{\"kind\":\"baseware_updating\"}"));
    {
        const upgrade = (bridge.next() orelse return error.MissingUpgrade).deferred;
        defer bridge.releaseDeferred(upgrade);
        try std.testing.expectEqualStrings("{\"kind\":\"baseware_updating\"}", upgrade);
        // A quit arriving while the handoff is in progress must not block.
        try std.testing.expect(try bridge.deferForMessenger(&.{ .kind = .quit }, "{\"kind\":\"quit\"}"));
    }
    const end = (bridge.next() orelse return error.MissingQuit).deferred;
    defer bridge.releaseDeferred(end);
    try std.testing.expectEqualStrings("{\"kind\":\"quit\"}", end);
    try std.testing.expect(bridge.next() == null);
}

test "temporary Ghost display coalescing preserves a hidden interval across a fast remap" {
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .empty };
    defer bridge.deinit();
    for ([_]bool{ false, true, true }) |visible| {
        try bridge.post(.{ .input = .{ .kind = .tick, .can_position = false, .geometry = .{}, .shell_visible = visible } });
    }
    try std.testing.expect(bridge.interacting());
    var latest = bridge.next().?.input;
    defer latest.memory.deinit();
    try std.testing.expect(latest.value.input.shell_visible and latest.value.visibility_interrupted);
    try std.testing.expect(!bridge.interacting());
}

test "wardrobe invalidation coalesces without swallowing an explicit Explorer request" {
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = undefined };
    defer bridge.deinit();
    bridge.explorer_changed.store(true, .release);
    try bridge.signal(a, .{ .kind = .open_explorer, .target = "dress", .scope = 42 });
    bridge.explorer_changed.store(true, .release);
    var lines = std.mem.tokenizeScalar(u8, try bridge.poll(a), '\n');
    try std.testing.expectEqual(.explorer_changed, (try decode(Notice, a, lines.next().?)).kind);
    const open = try decode(Notice, a, lines.next().?);
    try std.testing.expectEqual(.open_explorer, open.kind);
    try std.testing.expectEqualStrings("dress", open.target);
    try std.testing.expectEqual(42, open.scope);
    try std.testing.expect(lines.next() == null);
    try std.testing.expectEqualStrings("", try bridge.poll(a));
}

test "the supervisor gets a single settings request even when the input queue is full" {
    var arena = Arena.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var slots: [1]Job = undefined;
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&slots) };
    defer bridge.deinit();
    defer bridge.finish();
    try bridge.post(.{ .input = .{ .kind = .move } });
    bridge.open_settings.store(true, .release);
    bridge.open_settings.store(true, .release);
    const msg = try decode(Notice, a, try bridge.poll(a));
    try std.testing.expectEqual(.open_settings, msg.kind);
    try std.testing.expectEqualStrings("", try bridge.poll(a));
}

test "settings bypass a full input queue and retain an import only for the selected code" {
    var slots: [1]Job = undefined;
    var bridge = Bridge{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false },
        .jobs = .initBuffer(&slots),
    };
    defer bridge.deinit();
    defer bridge.finish();
    try bridge.post(.{ .input = .{ .kind = .key, .key = "a" } });
    bridge.wake.reset();

    const imported = @import("i18n.zig").Code.parse("fr").?;
    bridge.queueSettings(.{ .settings = .{ .language = imported }, .reload_language = true });
    bridge.queueSettings(.{ .settings = .{ .language = imported, .ghost_menu = false } });
    try std.testing.expect(bridge.wake.isSet());
    const first = (bridge.next() orelse return error.MissingSettings).settings;
    try std.testing.expect(!first.settings.ghost_menu and first.reload_language);
    try std.testing.expectEqualStrings("fr", first.settings.language.slice());

    bridge.queueSettings(.{ .settings = .{ .language = imported }, .reload_language = true });
    bridge.queueSettings(.{ .settings = .{} });
    const second = (bridge.next() orelse return error.MissingSettings).settings;
    try std.testing.expect(!second.reload_language);
    try std.testing.expectEqualStrings("", second.settings.language.slice());
    var input = (bridge.next() orelse return error.MissingInput).input;
    defer input.memory.deinit();
    try std.testing.expectEqualStrings("a", input.value.input.key);
    try std.testing.expect(bridge.next() == null);
}

test "a superseded menu action releases its slot to an already waiting request first" {
    var slots: [2]Job = undefined;
    var bridge = Bridge{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false },
        .jobs = .initBuffer(&slots),
    };
    defer bridge.deinit();
    var request = Request{ .arena = std.testing.allocator, .command = .{ .signal = &.{ .kind = .activate } } };
    defer bridge.finish();
    try bridge.post(.{ .input = .{ .kind = .tick }, .control = .{ .kind = .shell_scale, .number = 150 } });
    try bridge.post(.{ .input = .{ .kind = .tick }, .control = .{ .kind = .topmost } });
    try bridge.enqueueRequest(&request);
    bridge.queueSettings(.{ .settings = .{ .shell_scale = 125, .topmost = true } });
    try bridge.post(.{ .input = .{ .kind = .key, .key = "b" } });
    try std.testing.expect((bridge.next() orelse return error.MissingSettings) == .settings);
    const next = bridge.next() orelse return error.MissingRequest;
    try std.testing.expect(next == .request and next.request == &request);
    var key = (bridge.next() orelse return error.MissingInput).input;
    defer key.memory.deinit();
    try std.testing.expectEqualStrings("b", key.value.input.key);
    try std.testing.expect(bridge.next() == null);
}

test "gamepad bindings precede boot reports but do not steal an editor's close command" {
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var slots: [1]Job = undefined;
    var bridge = Bridge{
        .io = std.testing.io,
        .gpa = std.testing.allocator,
        .config = .{ .headless = false, .base = "", .trace = false, .identity = undefined },
        .jobs = .initBuffer(&slots),
    };
    defer bridge.deinit();
    defer bridge.finish();
    var pad: @import("input/gamepad.zig").Pad = .{};
    pad.configure(&.{ "gamepad", "keyassign", "w", "A" });
    try bridge.signal(a, .{ .kind = .peer_boot });
    bridge.updateAssignments(&pad, false);
    try std.testing.expect(bridge.padRoutingPending());
    var report = std.mem.tokenizeScalar(u8, try bridge.poll(a), '\n');
    try std.testing.expectEqual(.pad_interest, (try decode(Notice, a, report.next().?)).kind);
    try std.testing.expectEqual(.peer_boot, (try decode(Notice, a, report.next().?)).kind);
    try std.testing.expect(bridge.padRoutingPending());
    _ = try bridge.poll(a);
    try std.testing.expect(!bridge.padRoutingPending());
    try bridge.post(.{ .editor_serial = 9, .input = .{ .kind = .key, .ctrl = true, .vk = 'W' } });
    try std.testing.expectEqual(.close, (bridge.next() orelse return error.MissingExit).exit.kind);
}

test "gamepad overflow releases the old press before a new one arrives" {
    var slots: [1]Job = undefined;
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&slots) };
    defer bridge.deinit();
    defer bridge.finish();
    try bridge.post(.{ .input = .{ .kind = .key, .vk = 'W' } });
    try bridge.post(.{ .input = .{ .kind = .key, .vk = 'W', .key_up = true } });
    var first = (bridge.next() orelse return error.MissingPress).input;
    defer first.memory.deinit();
    try std.testing.expectEqual('W', first.value.input.vk);
    try bridge.post(.{ .input = .{ .kind = .key, .vk = 'D' } });
    try bridge.post(.{ .input = .{ .kind = .key, .vk = 'D', .key_up = true } });
    try std.testing.expect((bridge.next() orelse return error.MissingRelease) == .release_keys);
    var last = (bridge.next() orelse return error.MissingPress).input;
    defer last.memory.deinit();
    try std.testing.expectEqual('D', last.value.input.vk);
    try std.testing.expect((bridge.next() orelse return error.MissingRelease) == .release_keys);
    try std.testing.expect(bridge.next() == null);
}

test "menu, window and keyboard exits reach Session with a full gesture queue" {
    var slots: [1]Job = undefined;
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&slots) };
    defer bridge.deinit();
    defer bridge.finish();
    try bridge.post(.{ .input = .{ .kind = .down } });
    const Case = struct { gesture: Gesture, kind: @FieldType(t.Control, "kind"), scope: u32 };
    for ([_]Case{
        .{ .gesture = .{ .input = .{ .kind = .close, .window = .{ .scope = 3 } } }, .kind = .close, .scope = 3 },
        .{ .gesture = .{ .input = .{ .kind = .key, .ctrl = true, .vk = 'W', .window = .{ .part = .balloon, .scope = 1 } } }, .kind = .close, .scope = 1 },
        .{ .gesture = .{ .input = .{ .kind = .key, .ctrl = true, .vk = 'Q' } }, .kind = .quit, .scope = 0 },
        .{ .gesture = .{ .input = .{ .kind = .key, .ctrl = true, .vk = 115, .window = .{ .scope = 4 } } }, .kind = .close, .scope = 4 },
        .{ .gesture = .{ .input = .{ .kind = .tick }, .control = .{ .kind = .close, .scope = 0 } }, .kind = .close, .scope = 0 },
        .{ .gesture = .{ .input = .{ .kind = .tick }, .control = .{ .kind = .quit, .scope = 5 } }, .kind = .quit, .scope = 5 },
    }) |case| {
        bridge.wake.reset();
        try bridge.post(case.gesture);
        try std.testing.expect(bridge.wake.isSet() and !bridge.stop.isSet());
        const action = (bridge.next() orelse return error.MissingExit).exit.control();
        try std.testing.expectEqual(case.kind, action.kind);
        try std.testing.expectEqual(case.scope, action.scope);
    }

    try bridge.post(.{ .input = .{ .kind = .close } });
    try bridge.post(.{ .input = .{ .kind = .tick }, .control = .{ .kind = .quit, .scope = 2 } });
    try bridge.post(.{ .input = .{ .kind = .key, .ctrl = true, .vk = 'Q' } });
    try bridge.post(.{ .input = .{ .kind = .close } });
    const quit = (bridge.next() orelse return error.MissingExit).exit.control();
    try std.testing.expectEqual(.quit, quit.kind);
    try std.testing.expectEqual(2, quit.scope);
    var click = (bridge.next() orelse return error.MissingInput).input;
    defer click.memory.deinit();
    try std.testing.expectEqual(.down, click.value.input.kind);
    try std.testing.expect(bridge.next() == null);
}

test "dialogue mode emergency exit outranks a queued quit even when gesture slots are full" {
    var slots: [1]Job = undefined;
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&slots) };
    defer bridge.deinit();
    defer bridge.finish();
    try bridge.post(.{ .input = .{ .kind = .down } });
    try bridge.post(.{ .input = .{ .kind = .key, .ctrl = true, .vk = 'Q' } });
    const key: t.Input = .{ .kind = .key, .ctrl = true, .shift = true, .vk = 'Q', .window = .{ .scope = 3 } };
    try bridge.post(.{ .input = .{ .kind = .tick }, .control = @import("input/interaction.zig").shortcut(&key).? });
    try bridge.post(.{ .input = .{ .kind = .close } });
    try bridge.post(.{ .input = .{ .kind = .key, .ctrl = true, .vk = 'Q' } });
    const action = (bridge.next() orelse return error.MissingExit).exit.control();
    try std.testing.expectEqual(.force_quit, action.kind);
    try std.testing.expectEqual(3, action.scope);
}

test "fresh moves supersede undrained completions from a discarded Shell without exhausting the mailbox" {
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&.{}) };
    defer bridge.deinit();
    var results: [t.max_scopes]MoveResult = undefined;
    for (&results, 0..) |*r, i| r.* = .{ .scope = @intCast(i * 3), .serial = 1 + i, .canceled = false };
    bridge.reportMovements(&results);
    for (&results) |*r| r.serial += t.max_scopes;
    bridge.reportMovements(&results);
    for (results) |r| {
        const result = (bridge.next() orelse return error.MissingCompletion).movement;
        try std.testing.expectEqual(r.serial, result.serial);
        try std.testing.expectEqual(r.scope, result.scope);
    }
    try std.testing.expect(bridge.next() == null);
}

test "a full input queue cannot stall a synchronous move or lose newly created window handles" {
    var slots: [1]Job = undefined;
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&slots) };
    defer bridge.deinit();
    defer bridge.finish();
    try bridge.post(.{ .input = .{ .kind = .key, .key = "a" } });
    var pair = [_]t.WindowHandles{.{ .scope = 2, .shell = 9, .balloon = 17 }};
    try bridge.post(.{ .input = .{ .kind = .tick, .screen = .{ .x = 960 } } });
    try bridge.post(.{ .input = .{ .kind = .tick, .screen = .{ .x = 800 }, .handles = &pair } });
    pair[0].balloon = 24;
    try bridge.post(.{ .input = .{ .kind = .tick, .screen = .{ .x = 1280 }, .offscreen = true } });
    bridge.reportMovements(&.{.{ .scope = 2, .serial = 1, .canceled = false, .position = .{ .x = 20 }, .elapsed = 60 }});
    var finished = false;
    var notified = false;
    var typed = false;
    while (bridge.next()) |job| switch (job) {
        .movement => |m| {
            try std.testing.expect(!finished);
            try std.testing.expectEqual(20, m.position.?.x);
            finished = true;
        },
        .input => |entry| {
            var memory = entry.memory;
            defer memory.deinit();
            const input = entry.value.input;
            if (input.kind == .tick) {
                try std.testing.expect(!notified and input.offscreen);
                try std.testing.expectEqual(1280, input.screen.x);
                try std.testing.expectEqual(17, input.handles[0].balloon);
                notified = true;
            } else {
                try std.testing.expectEqualStrings("a", input.key);
                typed = true;
            }
        },
        else => return error.UnexpectedJob,
    };
    try std.testing.expect(finished and notified and typed);
}

test "finishing a saturated bridge releases the waiting pipe reader and refuses new requests" {
    var slots: [1]Job = undefined;
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&slots) };
    defer bridge.deinit();
    try bridge.post(.{ .input = .{ .kind = .key, .key = "a" } });
    var request = Request{ .arena = std.testing.allocator, .command = .{ .signal = &.{ .kind = .activate } } };
    try bridge.enqueueRequest(&request);
    bridge.finish();
    try std.testing.expect(request.done.isSet());
    try std.testing.expectError(error.GhostStopped, request.result);
    try std.testing.expectError(error.GhostStopped, bridge.submit(request.arena, request.command));
}

test "motion bursts keep their latest owned hit on each side of activation and leave" {
    var slots: [5]Job = undefined;
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&slots) };
    defer bridge.deinit();
    defer bridge.finish();
    var region = "Head".*;
    for (0..12) |i| try bridge.post(.{
        .input = .{ .kind = .move, .point = .{ .x = @intCast(i) } },
        .hit = .{ .part = .shell, .scope = 1, .region = .{ .name = if (i == 11) &region else "Foot" } },
        .generation = i,
    });
    @memset(&region, 0);
    try bridge.post(.{ .input = .{ .kind = .up }, .hit = .{ .part = .balloon, .label = 4 } });
    try bridge.post(.{ .input = .{ .kind = .move }, .hit = .{ .part = .balloon, .label = 4 } });
    try bridge.post(.{ .input = .{ .kind = .move }, .hit = .{ .part = .balloon, .label = 7 } });
    try bridge.post(.{ .input = .{ .kind = .leave } });
    try bridge.post(.{ .input = .{ .kind = .move }, .hit = .{ .part = .shell, .scope = 2 } });

    var first = (bridge.next() orelse return error.MissingMove).input;
    defer first.memory.deinit();
    try std.testing.expectEqual(.move, first.value.input.kind);
    try std.testing.expectEqual(11, first.value.input.point.x);
    try std.testing.expectEqual(11, first.value.generation);
    try std.testing.expectEqualStrings("Head", first.value.hit.region.name);
    var click = (bridge.next() orelse return error.MissingClick).input;
    defer click.memory.deinit();
    try std.testing.expectEqual(.up, click.value.input.kind);
    try std.testing.expectEqual(4, click.value.hit.label.?);
    var hover = (bridge.next() orelse return error.MissingMove).input;
    defer hover.memory.deinit();
    try std.testing.expectEqual(.move, hover.value.input.kind);
    try std.testing.expectEqual(7, hover.value.hit.label.?);
    var leave = (bridge.next() orelse return error.MissingLeave).input;
    defer leave.memory.deinit();
    try std.testing.expectEqual(.leave, leave.value.input.kind);
    var last = (bridge.next() orelse return error.MissingMove).input;
    defer last.memory.deinit();
    try std.testing.expectEqual(2, last.value.hit.scope);
    try std.testing.expect(bridge.next() == null);
}

test "a full queue gives its trailing move slot to a leave or click" {
    var slots: [1]Job = undefined;
    var bridge = Bridge{ .io = std.testing.io, .gpa = std.testing.allocator, .config = undefined, .jobs = .initBuffer(&slots) };
    defer bridge.deinit();
    defer bridge.finish();
    for ([_]@FieldType(t.Input, "kind"){ .leave, .focus_lost, .up }) |kind| {
        try bridge.post(.{ .input = .{ .kind = .move }, .hit = .{ .part = .shell, .region = .{ .name = "Head" } } });
        try bridge.post(.{ .input = .{ .kind = kind } });
        var next = (bridge.next() orelse return error.MissingInput).input;
        defer next.memory.deinit();
        try std.testing.expectEqual(kind, next.value.input.kind);
        try std.testing.expectEqual(.empty, next.value.hit.part);
        try std.testing.expect(bridge.next() == null);
    }
}

test "a queued UI hit owns its text and region even after repaint" {
    var name = "Head".*;
    var bytes = "a".*;
    var gesture = try Input.copy(.init(std.testing.allocator), .{ .input = .{ .kind = .key, .key = &bytes }, .hit = .{ .region = .{ .name = &name } } });
    defer gesture.memory.deinit();
    @memset(&name, 0);
    @memset(&bytes, 0);
    try std.testing.expectEqualStrings("Head", gesture.value.hit.region.name);
    try std.testing.expectEqualStrings("a", gesture.value.input.key);
}
