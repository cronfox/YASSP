//! The desktop and unattended mode run the same resident Ghosts. Only this
//! supervisor owns the profile lock, installed package list and SSTP endpoints.
const std = @import("std");
const builtin = @import("builtin");
const t = @import("live_types.zig");
const relay = @import("relay.zig");
const library = @import("library.zig");
const Guard = @import("instance.zig").Guard;
const ghost = @import("ghost.zig");
const ipc = @import("ipc.zig");
const router = @import("router.zig");
const Network = @import("roster_net.zig").Network;
const nar = @import("nar.zig");
const n = @import("nar/types.zig");
const mail = @import("nar/inbox.zig");
const Settings = @import("settings.zig");
const personal = @import("settings/personal.zig");
const lang = @import("i18n.zig");
const ui = @import("platform.zig").Native;
const SettingsWindow = if (ui == void) void else ui.SettingsWindow;
const media = @import("media.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Bytes = t.Bytes;
const max_ghosts = 32;
const windows = builtin.os.tag == .windows;

fn is(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

test "unattended transport limits are explicit and ghost lists stop at flags" {
    var pool = Arena.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const opts = try Options.parse(a, &.{ "--ghost", "A", "B", "--headless", "--sstp-listen", "0", "--limit", "2" });
    try std.testing.expectEqualStrings("B", opts.roots[1]);
    try std.testing.expectEqual(0, opts.port.?);
    try std.testing.expectError(error.InvalidLimit, Options.parse(a, &.{ "--limit", "1" }));
    try std.testing.expectError(error.InvalidLimit, Options.parse(a, &.{ "--headless", "--limit", "2", "--sstp-listen", "none" }));
    try std.testing.expectError(error.DuplicateOption, Options.parse(a, &.{ "--media", "--no-media" }));
    try std.testing.expectError(error.MissingArgument, Options.parse(a, &.{ "--ghost", "--trace" }));
}

const Options = struct {
    roots: []const Bytes = &.{},
    balloon: ?Bytes = null,
    headless: bool = false,
    trace: bool = false,
    port: ?u16 = 9801,
    only_direct: bool = false,
    limit: ?usize = null,
    share_media: ?bool = null,

    fn parse(a: Allocator, args: []const Bytes) !Options {
        var opt: Options = .{};
        var roots: std.ArrayList(Bytes) = .empty;
        var listen = false;
        var it: usize = 0;
        while (it < args.len) {
            const key = args[it];
            it += 1;
            if (is(key, "--headless")) {
                opt.headless = true;
            } else if (is(key, "--media") or is(key, "--no-media")) {
                if (opt.share_media != null) return error.DuplicateOption;
                opt.share_media = is(key, "--media");
            } else if (is(key, "--trace")) {
                opt.trace = true;
            } else if (is(key, "--direct")) {
                opt.only_direct = true;
            } else if (is(key, "--ghost")) {
                const start = it;
                while (it < args.len and !std.mem.startsWith(u8, args[it], "--")) : (it += 1) {
                    if (roots.items.len == max_ghosts) return error.TooManyGhosts;
                    try roots.append(a, args[it]);
                }
                if (start == it) return error.MissingArgument;
            } else if (is(key, "--balloon") or is(key, "--sstp-listen") or is(key, "--limit")) {
                if (it == args.len or std.mem.startsWith(u8, args[it], "--")) return error.MissingArgument;
                const arg = args[it];
                it += 1;
                if (is(key, "--balloon")) {
                    if (opt.balloon != null) return error.DuplicateBalloon;
                    opt.balloon = arg;
                } else if (is(key, "--limit")) {
                    if (opt.limit != null) return error.InvalidLimit;
                    opt.limit = std.fmt.parseUnsigned(usize, arg, 10) catch return error.InvalidLimit;
                } else {
                    if (listen) return error.ConflictingTransports;
                    listen = true;
                    opt.port = if (is(arg, "none")) null else std.fmt.parseUnsigned(u16, arg, 10) catch return error.InvalidPort;
                }
            } else return error.UnknownOption;
        }
        if (opt.only_direct) {
            if (!windows) return error.UnsupportedPlatform;
            if (listen or !opt.headless) return error.ConflictingTransports;
            opt.port = null;
        }
        if (opt.limit != null and (!opt.headless or opt.limit.? == 0 or (opt.port == null and !opt.only_direct))) return error.InvalidLimit;
        opt.roots = roots.items;
        return opt;
    }
};

const Instance = struct {
    arena: Arena,
    io: Io,
    g: ghost.Ghost,
    id: [32]u8,
    client: ipc.Client,
    ids: [2]i32,
    replacement: ?t.Pack = null,
    playback: media.History,
    closing: bool = false,
    disconnected: bool = false,

    fn destroy(self: *Instance, gpa: Allocator) void {
        self.client.close(self.io);
        self.arena.deinit();
        gpa.destroy(self);
    }

    fn call(self: *Instance, a: Allocator, kind: ipc.Kind, data: Bytes) !Bytes {
        const frame = try self.client.call(self.io, a, kind, data);
        if (frame.kind == .failure) {
            if (is(frame.payload, "InvalidShioriResponse")) return error.InvalidShioriResponse;
            if (is(frame.payload, "Timeout")) return error.Timeout;
            std.log.warn("{s}: {s}", .{ self.g.name, frame.payload });
            return error.ChildRequestFailed;
        }
        return frame.payload;
    }

    fn send(self: *Instance, a: Allocator, msg: relay.Notice) !void {
        _ = try self.call(a, .signal, try relay.encode(a, msg));
    }

    fn request(ctx: *anyopaque, a: Allocator, raw: Bytes) !Bytes {
        return incoming(ctx, a, raw, false);
    }

    fn incoming(ctx: *anyopaque, a: Allocator, raw: Bytes, notranslate: bool) !Bytes {
        const self: *Instance = @ptrCast(@alignCast(ctx));
        return self.call(a, if (notranslate) .request_untranslated else .request, raw);
    }

    fn play(ctx: *anyopaque, a: Allocator, text: Bytes, notranslate: bool, notify: bool) !void {
        const self: *Instance = @ptrCast(@alignCast(ctx));
        _ = try self.call(a, if (notify) .value_notify else if (notranslate) .script_untranslated else .script, text);
    }

    fn target(self: *Instance) router.Target {
        return .{ .context = self, .name = self.g.name, .sakura = self.g.sakura, .kero = self.g.kero, .charset = self.g.charset, .request = request, .live_request = incoming, .script = play };
    }
};

const App = struct {
    io: Io,
    gpa: Allocator,
    exe: Bytes,
    base: Bytes,
    opts: Options,
    guard: Guard,
    inbox: mail.Inbox,
    catalog: Arena,
    ghosts: []const t.Pack,
    balloons: []const t.Pack,
    selected: ?t.Pack,
    env: *const std.process.Environ.Map,
    wine_prefix: ?Bytes = null,
    saved: Settings,
    settings: Settings,
    unsaved: bool = false,
    lifetime: Allocator,
    settings_window: ?SettingsWindow = null,
    monitor: media.Monitor = .{},
    instances: [max_ghosts]*Instance = undefined,
    count: usize = 0,
    failed: bool = false,
    quitting: bool = false,

    fn peers(self: *App, a: Allocator, except: ?*Instance) ![]const Bytes {
        var others: std.ArrayList(Bytes) = .empty;
        for (self.instances[0..self.count]) |peer| {
            if (peer == except) continue;
            try others.append(a, try std.fmt.allocPrint(a, "{s}\x01{d}\x01{d}", .{ peer.g.sakura, peer.ids[0], peer.ids[1] }));
        }
        return others.items;
    }

    fn open(self: *App, pack: t.Pack, caller: ?Bytes, previous: ?Bytes, reload: bool) !void {
        var scratch = Arena.init(self.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        for (self.instances[0..self.count]) |live| if (is(live.g.root, pack.path)) return live.send(a, .{ .kind = .activate });
        if (self.count == max_ghosts) return error.TooManyGhosts;
        const inst = try self.gpa.create(Instance);
        errdefer self.gpa.destroy(inst);
        inst.arena = .init(self.gpa);
        errdefer inst.arena.deinit();
        inst.io = self.io;
        inst.g = try ghost.load(self.io, inst.arena.allocator(), pack.path);
        const g = inst.g;
        var random: [16]u8 = undefined;
        self.io.random(&random);
        inst.id = std.fmt.bytesToHex(random, .lower);
        inst.ids = .{ std.math.cast(i32, g.default_surface) orelse return error.InvalidSurfaceId, if (g.partner_surface) |id| std.math.cast(i32, id) orelse -1 else -1 };
        inst.playback = .{};
        inst.replacement = null;
        inst.closing = false;
        inst.disconnected = false;
        const shells = try library.list(self.io, a, g.root, .shell);
        const choices = personal.load(self.io, a, self.base, g.root, self.settings.display_revision) catch |err| blk: {
            std.log.warn("cannot read Ghost preferences: {t}", .{err});
            break :blk personal.Personal{};
        };
        // Saved paths never go through resolve(): missing or moved choices
        // must not select a different item by name or open an external path.
        const shell = remembered(shells, choices.shell) orelse t.Pack{ .name = g.shell_name, .path = g.shell, .folder = std.fs.path.basename(g.shell) };
        const first = try library.first(self.io, a, self.base, g.root);
        const declared = g.preferred_balloon orelse (nar.preferredBalloon(self.io, a, g.root) catch null);
        const preferred = if (declared) |name| library.match(self.balloons, name) else null;
        const balloon = self.selected orelse remembered(self.balloons, choices.balloon) orelse preferred orelse if (self.balloons.len > 0) self.balloons[0] else t.Pack{ .name = "YASSP", .path = "" };
        if (builtin.os.tag == .linux and self.wine_prefix == null and g.transport == .dll and
            try @import("wrapper.zig").needsWine(self.io, g.dll))
        {
            const prefix = try @import("wine.zig").select(self.io, a, self.exe, self.env, !self.opts.headless);
            self.wine_prefix = try self.gpa.dupe(u8, prefix);
            if (self.opts.trace) std.debug.print("Wine prefix: {s}\n", .{prefix});
            // A native Ghost already on the desktop may later invoke a PE
            // plugin. Reuse the user's choice without prompting on its worker.
            for (self.instances[0..self.count]) |peer| {
                if (!peer.closing and !peer.disconnected)
                    peer.send(a, .{ .kind = .wine_prefix, .target = prefix }) catch |err| std.log.warn("Wine selection: {t}", .{err});
            }
        }
        const config = relay.Config{ .base = self.base, .settings = self.settings, .personal = choices, .deferred_languages = try lang.deferredLanguages(a), .wine_prefix = self.wine_prefix, .headless = self.opts.headless, .trace = self.opts.trace, .identity = .{
            .root = g.root,
            .selfname2 = g.selfname2,
            .name = g.name,
            .sakura = g.sakura,
            .kero = g.kero,
            .id = &inst.id,
            .shell = shell,
            .balloon = balloon,
            .installed = self.ghosts,
            .shells = shells,
            .balloons = self.balloons,
            .first = first,
            .legacy = g.legacy != null,
            .others = try self.peers(a, null),
            .previous = previous,
            .caller = caller,
            .reload = reload,
        } };
        inst.client = try ipc.Client.spawnGhost(self.io, self.gpa, &.{ self.exe, "__live", g.root });
        errdefer inst.client.close(self.io);
        _ = try inst.call(a, .configure, try relay.encode(a, config));
        self.instances[self.count] = inst;
        self.count += 1;
        library.remember(self.io, a, self.base, g.root) catch |err| std.log.warn("launch history: {t}", .{err});
    }

    fn remembered(packs: []const t.Pack, path: Bytes) ?t.Pack {
        if (path.len == 0) return null;
        for (packs) |pack| if (library.samePath(pack.path, path)) return pack;
        return null;
    }

    fn remove(self: *App, i: usize) void {
        self.instances[i].destroy(self.gpa);
        self.count -= 1;
        for (i..self.count) |j| self.instances[j] = self.instances[j + 1];
    }

    fn sendPeers(self: *App, a: Allocator) !void {
        for (self.instances[0..self.count]) |peer| {
            const others = try self.peers(a, peer);
            peer.send(a, .{ .kind = .peers, .others = others }) catch |err| std.log.warn("{s}: {t}", .{ peer.g.name, err });
        }
    }

    fn deliver(self: *App, a: Allocator, source: *Instance, msg: relay.Notice) !void {
        if (msg.depth > 64) return;
        const event = msg.event orelse return;
        const broadcast = msg.kind != .event or is(msg.target, "__SYSTEM_ALL_GHOST__");
        var delivered = false;
        for (self.instances[0..self.count]) |peer| {
            if (peer.closing or (broadcast and peer == source)) continue;
            if (!broadcast) {
                var targets = std.mem.splitScalar(u8, msg.target, 1);
                while (targets.next()) |name| {
                    if (is(name, peer.g.sakura) or is(name, peer.g.name) or is(name, &peer.id)) break;
                } else continue;
            }
            peer.send(a, msg) catch continue;
            delivered = true;
        }
        if (!broadcast and !delivered and !is(event.id, "OnCommunicate")) {
            try source.send(a, .{ .kind = .event, .depth = msg.depth, .event = .{
                .id = if (event.notify) "OnNotifyOtherFailure" else "OnRaiseOtherFailure",
                .refs = &.{ msg.target, event.id },
                .external = event.external,
            } });
        }
    }

    fn finishAll(self: *App, a: Allocator, scope: u32) void {
        // A picker can be servicing this request inside its modal loop.
        // The outer loop owns the parent and destroys it after the picker returns.
        self.quitting = true;
        for (self.instances[0..self.count]) |peer| {
            peer.replacement = null;
            if (peer.closing or peer.disconnected) continue;
            peer.closing = true;
            peer.send(a, .{ .kind = .quit, .scope = scope }) catch {};
        }
    }

    fn publish(self: *App, net: *Network, except: ?*Instance) !void {
        var targets: [max_ghosts]router.Target = undefined;
        var count: usize = 0;
        for (self.instances[0..self.count]) |inst| {
            if (inst == except) continue;
            targets[count] = inst.target();
            count += 1;
        }
        try net.publish(targets[0..count]);
    }

    fn refresh(self: *App, a: Allocator, result: n.Result) !void {
        var fresh = Arena.init(self.gpa);
        errdefer fresh.deinit();
        const ghosts = try library.list(self.io, fresh.allocator(), self.base, .ghost);
        const balloons = try library.list(self.io, fresh.allocator(), self.base, .balloon);
        self.catalog.deinit();
        self.catalog = fresh;
        self.ghosts = ghosts;
        self.balloons = balloons;
        for (self.instances[0..self.count]) |inst| {
            if (!inst.closing and !inst.disconnected) inst.send(a, .{ .kind = .refresh, .result = result }) catch |err| std.log.warn("refresh {s}: {t}", .{ inst.g.name, err });
        }
    }

    // A terms preview is not an installation. Send the event just before
    // publication, or before reporting an earlier rejection, never twice.
    const InstallStart = struct {
        receiver: *Instance,
        sent: bool = false,

        fn notify(context: *anyopaque, a: Allocator) void {
            const self: *InstallStart = @ptrCast(@alignCast(context));
            if (self.sent) return;
            self.sent = true;
            self.receiver.send(a, .{ .kind = .install_begin }) catch |err| std.log.warn("OnInstallBegin: {t}", .{err});
        }
    };

    fn installOne(self: *App, a: Allocator, receiver: *Instance, req: mail.Request, from_drop: bool, feedback: *nar.Feedback) !n.Result {
        var running: [max_ghosts]Bytes = undefined;
        for (self.instances[0..self.count], 0..) |inst, i| running[i] = inst.g.root;
        var start = InstallStart{ .receiver = receiver };
        // A modal terms prompt must not submit the modeless settings draft.
        const dialog = SettingsWindow != void and from_drop and self.settings_window != null;
        if (dialog) self.settings_window.?.suspendDialog();
        defer if (dialog) self.settings_window.?.resumeDialog();
        const result = nar.install(self.io, self.gpa, a, self.base, req.path, .{
            .begin = .{ .context = &start, .notify = InstallStart.notify },
            .running = running[0..self.count],
            .preferred = if (from_drop) receiver.g.root else req.preferred,
            .reroute = from_drop,
            .accepted = req.accepted,
            .confirm = if (from_drop) confirmTerms else null,
        }, feedback) catch |err| {
            if (err == error.TermsRequired or err == error.TermsChanged) return err;
            InstallStart.notify(&start, a);
            receiver.send(a, .{
                .kind = .install_error,
                .target = @errorName(err),
                .reason = nar.events.reason(err),
                .item = if (err == error.InstallRefused) feedback.item else null,
            }) catch {};
            return err;
        };
        // Publication has succeeded. A broken notification recipient cannot
        // turn it into a failed transaction or cause a second installation.
        self.refresh(a, result) catch |err| std.log.warn("installed; refresh: {t}", .{err});
        var destination = receiver;
        if (feedback.recipient) |name| {
            receiver.send(a, .{ .kind = .install_reroute, .item = feedback.item }) catch {};
            for (self.instances[0..self.count]) |inst| if (is(name, inst.g.root)) {
                destination = inst;
                break;
            };
        }
        destination.send(a, .{ .kind = .install_success, .result = result }) catch |err| std.log.warn("OnInstallComplete: {t}", .{err});
        return result;
    }

    fn dropped(self: *App, a: Allocator, source: *Instance, files: []const Bytes) !void {
        var all: std.ArrayList(n.Installed) = .empty;
        var scratch = Arena.init(self.gpa);
        defer scratch.deinit();
        var success = true;
        for (files) |file| {
            defer _ = scratch.reset(.free_all);
            if (!std.fs.path.isAbsolute(file) or !nar.isArchive(file)) return error.InvalidArchivePath;
            var feedback: nar.Feedback = .{};
            const result = self.installOne(scratch.allocator(), source, .{ .path = file }, true, &feedback) catch |err| {
                success = false;
                std.log.warn("install {s}: {t}", .{ file, err });
                continue;
            };
            if (files.len > 1 and success) for (result.items) |item| {
                var copy = item;
                copy.name = try a.dupe(u8, item.name);
                copy.path = try a.dupe(u8, item.path);
                try all.append(a, copy);
            };
        }
        if (success and files.len > 1) try source.send(a, .{ .kind = .install_all, .result = .{ .items = all.items } });
    }

    fn activated(self: *App, a: Allocator) !void {
        const req = try self.inbox.receive(self.io, a) orelse {
            for (self.instances[0..self.count]) |inst| if (!inst.closing and !inst.disconnected) {
                try inst.send(a, .{ .kind = .activate });
                break;
            };
            return;
        };
        var normalized = req;
        normalized.preferred = nar.owner(self.io, a, self.base, req.preferred) catch |err|
            return self.inbox.respond(self.io, a, .{ .ok = false, .text = @errorName(err) });
        var recipient = self.instances[0];
        if (normalized.preferred) |root| {
            for (self.instances[0..self.count]) |inst| if (library.samePath(root, inst.g.root)) {
                recipient = inst;
                break;
            };
        }
        var feedback: nar.Feedback = .{};
        const result = self.installOne(a, recipient, normalized, false, &feedback) catch |err| {
            // The submitting process owns its UI. Don't hold the mailbox
            // or the supervisor loop open while the user reads a document.
            if (err == error.TermsRequired)
                return self.inbox.respond(self.io, a, .{ .ok = false, .terms = true, .text = feedback.terms });
            return self.inbox.respond(self.io, a, .{ .ok = false, .text = @errorName(err) });
        };
        try self.inbox.respond(self.io, a, .{ .ok = true, .text = try nar.format(a, result) });
    }

    fn configureMedia(self: *App) void {
        self.monitor.configure(self.io, self.gpa, self.settings) catch |err| std.log.warn("media: {t}", .{err});
    }

    // All native settings UI is owned by the supervisor's main thread. A
    // Ghost requests the window, but cannot submit its own preference values.
    fn openSettings(self: *App) !void {
        if (SettingsWindow == void or self.opts.headless or self.quitting) return;
        if (self.settings_window) |*window| return window.raise();
        self.settings_window = try SettingsWindow.open(self.settings);
    }

    fn closeSettings(self: *App) void {
        if (SettingsWindow == void) return;
        if (self.settings_window) |*window| window.deinit();
        self.settings_window = null;
    }

    // wxFileDialog owns a nested event loop. Keep servicing Ghosts and
    // installation requests, but never poll or destroy its parent reentrantly.
    const Modal = struct {
        app: *App,
        net: *Network,
        failure: ?anyerror = null,

        fn stop(ctx: ?*anyopaque) callconv(.c) c_int {
            const self: *Modal = @ptrCast(@alignCast(ctx.?));
            if (self.failure != null or self.app.quitting or self.app.count == 0) return 1;
            var pool = Arena.init(self.app.gpa);
            defer pool.deinit();
            const a = pool.allocator();
            _ = self.app.service(self.net, a) catch |err| {
                self.failure = err;
                return 1;
            };
            if (self.app.quitting or self.app.count == 0) return 1;
            self.app.playback(a) catch |err| {
                self.failure = err;
                return 1;
            };
            return 0;
        }
    };

    fn pumpSettings(self: *App, net: *Network, a: Allocator) !void {
        if (SettingsWindow == void) return;
        const window = if (self.settings_window) |*value| value else return ui.wx.idle();
        const next = window.poll() catch |err| {
            self.closeSettings();
            std.log.warn("settings window: {t}", .{err});
            return;
        };
        if (window.closed()) {
            self.closeSettings();
        } else {
            var modal = Modal{ .app = self, .net = net };
            self.handleImport(window, a, &modal) catch |err| std.log.warn("language import: {t}", .{err});
            if (modal.failure) |err| return err;
        }
        if (next) |value| self.applySettings(a, value);
    }

    fn handleImport(self: *App, window: *SettingsWindow, a: Allocator, modal: *Modal) !void {
        const selection = window.takeImport(a, .{ .context = modal, .stop = Modal.stop }) catch |err| {
            if (err == error.InvalidSelection) return window.imported(.invalid);
            std.log.warn("language file chooser: {t}", .{err});
            return window.imported(.unavailable);
        };
        const path = selection orelse return;
        try window.imported(lang.importFile(self.io, self.lifetime, self.base, path));
    }

    fn applySettings(self: *App, a: Allocator, change: Settings.Change) void {
        const before = self.settings;
        const next = change.resolve(before);
        const switching = change == .apply and (!std.meta.eql(before.language, next.language) or lang.needsApply(next.language));
        if (!self.unsaved and !switching and std.meta.eql(before, next)) return;
        const saved_before = self.saved;
        self.saved.update(before, next);
        self.settings = next;
        if (switching) lang.apply(next.language);
        if (before.music != next.music or before.video != next.video) {
            // Never publish a sample acquired before its category was enabled.
            self.monitor.close(self.io);
            self.configureMedia();
        }
        if (self.unsaved or !std.meta.eql(saved_before, self.saved)) self.saveSettings(a);
        const tracing_changed = before.trace_shiori != next.trace_shiori;
        const notify_ghosts = switching or tracing_changed or before.ghost_menu != next.ghost_menu or before.presentationChanged(next);
        for (self.instances[0..self.count]) |inst| {
            // Closing Ghosts can still raise events during their farewell.
            if (inst.disconnected or (inst.closing and !tracing_changed)) continue;
            if (before.music != next.music) inst.playback.forget(.music);
            if (before.video != next.video) inst.playback.forget(.video);
            if (!notify_ghosts) continue;
            inst.send(a, .{
                .kind = .settings,
                .settings = next,
                .reload_language = switching and lang.imported(next.language),
            }) catch |err| std.log.warn("settings: {t}", .{err});
        }
        if (self.unsaved) {
            if (self.settings_window) |*window| window.suspendDialog();
            defer if (self.settings_window) |*window| window.resumeDialog();
            alert(lang.text(.settings_failed));
        }
    }

    fn saveSettings(self: *App, a: Allocator) void {
        self.unsaved = if (self.saved.save(self.io, a, self.base)) |_| false else |err| blk: {
            std.log.warn("cannot save settings: {t}", .{err});
            break :blk true;
        };
    }

    fn playback(self: *App, a: Allocator) !void {
        var sample = self.monitor.take(self.io) orelse return;
        defer sample.deinit();
        var messages: [@import("media/types.zig").max_sessions]?Bytes = @splat(null);
        for (self.instances[0..self.count]) |inst| {
            if (inst.closing or inst.disconnected) continue;
            var changed = inst.playback.changes(sample.tracks, self.settings);
            while (changed != 0) : (changed &= changed - 1) {
                const i = @ctz(changed);
                if (messages[i] == null) {
                    const event = media.event(a, sample.tracks[i]) catch |err| switch (err) {
                        error.InvalidMediaField => continue,
                        else => return err,
                    };
                    messages[i] = try relay.encode(a, relay.Notice{ .kind = .media, .event = event });
                }
                _ = inst.call(a, .signal, messages[i].?) catch |err| std.log.warn("media event: {t}", .{err});
            }
        }
    }

    fn message(self: *App, net: *Network, a: Allocator, i: usize, msg: relay.Notice) !bool {
        const inst = self.instances[i];
        switch (msg.kind) {
            .install => self.dropped(a, inst, msg.others) catch |err| std.log.warn("drop: {t}", .{err}),
            .personal => if (msg.personal) |edit| {
                const revision = self.settings.display_revision;
                if (!personal.current(edit, msg.display_revision orelse .{}, revision)) return false;
                // A dependent override must never outlive an uncommitted
                // revision and reappear when a later edit reuses that number.
                if (self.unsaved) switch (edit) {
                    .topmost, .shell_scale, .balloon_scale => {
                        self.saveSettings(a);
                        if (self.unsaved) {
                            if (!self.opts.headless) alert(lang.text(.settings_failed));
                            return false;
                        }
                    },
                    else => {},
                };
                personal.remember(self.io, a, self.base, inst.g.root, edit, revision) catch |err| {
                    std.log.warn("cannot save Ghost preferences: {t}", .{err});
                    if (!self.opts.headless) alert(lang.text(.settings_failed));
                };
            },
            .open_settings => if (!inst.closing) {
                self.openSettings() catch |err| {
                    std.log.warn("settings window: {t}", .{err});
                    alert(lang.text(.settings_open_failed));
                };
            },
            .event, .talk_before, .talk_after => self.deliver(a, inst, msg) catch |err| std.log.warn("peer event: {t}", .{err}),
            .surface => {
                inst.ids = msg.ids;
                if (self.count > 1) {
                    try self.deliver(a, inst, msg);
                    try self.sendPeers(a);
                }
            },
            .close, .quit => {
                if (msg.kind == .quit or self.count == 1) {
                    self.finishAll(a, msg.scope);
                } else if (!inst.closing) {
                    try inst.send(a, msg);
                    inst.closing = true;
                }
            },
            .reload, .switch_ghost, .call_ghost => {
                if (inst.closing or self.quitting) return false;
                const next = if (msg.kind == .reload)
                    t.Pack{ .path = inst.g.root, .name = inst.g.name }
                else
                    library.match(self.ghosts, msg.target) orelse return false;
                if (msg.kind == .call_ghost) {
                    const before = self.count;
                    self.open(next, inst.g.sakura, null, false) catch |err| {
                        std.log.warn("cannot call {s}: {t}", .{ next.name, err });
                        return false;
                    };
                    if (self.count != before) {
                        try self.publish(net, null);
                        try self.sendPeers(a);
                    }
                    // The same batch may address the just-started Ghost.
                    return false;
                }
                try inst.send(a, .{ .kind = if (is(next.path, inst.g.root)) .reload else .switch_ghost, .target = next.sakura });
                inst.replacement = .{ .name = "", .path = try inst.arena.allocator().dupe(u8, next.path) };
                inst.closing = true;
            },
            .stopped, .failed => {
                if (msg.kind == .failed and self.opts.limit != null and self.count > 1 and !self.quitting) {
                    // A bounded diagnostic exchange must still address the dead
                    // endpoint (503), not silently send the next packet to a peer.
                    inst.disconnected = true;
                    return false;
                }
                // Once the requested service budget was served, a delayed
                // failure report must not change the result of that service.
                if (msg.kind == .failed and !self.quitting) self.failed = true;
                if (!self.quitting) try self.publish(net, inst);
                const next = inst.replacement;
                var prev: ?Bytes = null;
                var reload = false;
                var path: Bytes = "";
                if (next) |replacement| {
                    reload = is(replacement.path, inst.g.root);
                    if (!reload) prev = try a.dupe(u8, inst.g.sakura);
                    path = try a.dupe(u8, replacement.path);
                }
                const old_path = if (next != null and !reload) try a.dupe(u8, inst.g.root) else null;
                self.remove(i);
                if (next != null) {
                    self.open(.{ .name = "", .path = path }, null, prev, reload) catch |err| {
                        std.log.err("change Ghost: {t}", .{err});
                        if (old_path) |old| self.open(.{ .name = "", .path = old }, null, null, true) catch {
                            self.failed = true;
                        } else self.failed = true;
                    };
                    if (!self.quitting) try self.publish(net, null);
                }
                if (!self.quitting) try self.sendPeers(a);
                return true;
            },
            else => {},
        }
        return false;
    }

    fn service(self: *App, net: *Network, a: Allocator) !bool {
        if (net.done.isSet() and !self.quitting) {
            net.shutdown();
            if (net.failure()) |err| return err;
            self.finishAll(a, 0);
        }
        if (try self.guard.activated(self.io)) self.activated(a) catch |err| std.log.warn("activation: {t}", .{err});
        var active = false;
        var i: usize = 0;
        while (i < self.count) {
            const inst = self.instances[i];
            if (inst.disconnected) {
                if (self.quitting) self.remove(i) else i += 1;
                continue;
            }
            const report = inst.call(a, .poll, "") catch |err| {
                std.log.err("{s} disconnected: {t}", .{ inst.g.name, err });
                if (!try self.message(net, a, i, .{ .kind = .failed })) i += 1;
                continue;
            };
            if (report.len != 0) active = true;
            var lines = std.mem.tokenizeScalar(u8, report, '\n');
            while (lines.next()) |item| {
                const msg = try relay.decode(relay.Notice, a, item);
                if (msg.kind == .quit or (msg.kind == .close and self.count == 1)) net.shutdown();
                if (try self.message(net, a, i, msg)) break;
                if (inst.disconnected) {
                    i += 1;
                    break;
                }
            } else i += 1;
        }
        return active;
    }

    fn drive(self: *App) !void {
        var pool = Arena.init(self.gpa);
        defer pool.deinit();
        var net = Network.init(self.io, self.gpa, self.opts.port, self.opts.headless, self.opts.only_direct, self.opts.limit);
        defer net.shutdown();
        try self.publish(&net, null);
        try self.sendPeers(pool.allocator());
        self.configureMedia();
        defer self.monitor.close(self.io);
        defer self.closeSettings();
        while (self.count > 0) {
            _ = pool.reset(.{ .retain_with_limit = 256 * 1024 });
            const a = pool.allocator();
            const active = try self.service(&net, a);
            if (self.count == 0) break;
            if (!self.quitting) try self.pumpSettings(&net, a);
            if (self.count == 0) break;
            if (self.quitting) self.closeSettings() else try self.playback(a);
            if (!active) {
                if (self.settings_window == null) {
                    try self.io.sleep(.fromMilliseconds(70), .awake);
                } else {
                    // Keep UI latency independent of the cross-process polling rate.
                    for (0..4) |_| {
                        try self.io.sleep(.fromMilliseconds(16), .awake);
                        if (self.settings_window == null or self.quitting or self.count == 0) break;
                        try self.pumpSettings(&net, a);
                    }
                }
            }
        }
    }
};

fn announce(a: Allocator, enabled: bool, base: Bytes, err: anyerror) void {
    const heading = lang.text(if (err == error.NoGhostStarted) .no_ghost else .startup_failed);
    const text = std.fmt.allocPrint(a, "{s} ({t})\n\n{s}: {s}/ghost/<name>/ghost/master/descript.txt\n{s}: {s}/balloon/<name>/descript.txt", .{ heading, err, lang.text(.ghost_path), base, lang.text(.balloon_path), base }) catch return;
    std.log.err("{s}", .{text});
    if (enabled) alert(text);
}

fn alert(text: Bytes) void {
    if (ui != void) ui.dialogs.alert(text);
}

test "installation dialogs cannot consent to truncated or invalid terms" {
    for ([_]Bytes{ "", "First\x00Last", "First\xffLast" }) |text| {
        try std.testing.expectError(error.DialogUnavailable, confirmTerms(std.testing.allocator, text));
    }
}

fn confirmTerms(a: Allocator, text: Bytes) anyerror!bool {
    if (ui == void or text.len == 0 or std.mem.findScalar(u8, text, 0) != null or
        !std.unicode.utf8ValidateSlice(text)) return error.DialogUnavailable;
    return ui.dialogs.confirm(a, text);
}

fn printTerms(text: Bytes, selector: ?Bytes) void {
    const digest = std.fmt.bytesToHex(nar.termsId(text), .lower);
    const target = if (selector != null) " --ghost TARGET" else "";
    std.debug.print("{s}\n\nIf you agree, use: yassp --install --accept-terms {s} FILE.nar{s}\n", .{ text, digest, target });
}

fn installLocal(io: Io, gpa: Allocator, a: Allocator, base: Bytes, args: []const Bytes) !u8 {
    const positional = nar.isArchive(args[0]);
    var start: usize = @intFromBool(!positional);
    var approved: ?nar.TermsId = null;
    if (!positional and args.len > 1 and is(args[1], "--accept-terms")) {
        var id: nar.TermsId = undefined;
        if (args.len < 3 or args[2].len != 2 * id.len) return error.InvalidTermsId;
        _ = std.fmt.hexToBytes(&id, args[2]) catch return error.InvalidTermsId;
        approved = id;
        start = 3;
    }
    const selector = if (args.len >= start + 3 and is(args[args.len - 2], "--ghost")) args[args.len - 1] else null;
    const end = args.len - @as(usize, if (selector == null) 0 else 2);
    if (end <= start) return error.MissingArchive;
    if (approved != null and end != start + 1) return error.ExpectedSingleArchive;
    for (args[start..end]) |path| if (!nar.isArchive(path)) return error.UnsupportedArchive;
    var guard = try Guard.acquire(io, a, base);
    defer if (guard) |*owner| owner.close(io);
    var scratch = Arena.init(gpa);
    defer scratch.deinit();
    for (args[start..end]) |path| {
        defer _ = scratch.reset(.free_all);
        const temp = scratch.allocator();
        const result = if (guard != null) blk: {
            var feedback: nar.Feedback = .{};
            const installed = nar.install(io, gpa, temp, base, path, .{
                .preferred = try nar.owner(io, temp, base, selector),
                .confirm = if (positional) confirmTerms else null,
                .accepted = approved,
            }, &feedback) catch |err| {
                if (err == error.TermsRequired) printTerms(feedback.terms, selector);
                return err;
            };
            break :blk try nar.format(temp, installed);
        } else blk: {
            // Only the owner writes to this profile. Forward an absolute file
            // name, not an event, script or the sender's current directory.
            if ((try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false })).kind != .file) return error.InvalidArchivePath;
            const absolute = try Io.Dir.cwd().realPathFileAlloc(io, path, temp);
            var request = mail.Request{ .path = absolute, .preferred = selector, .accepted = approved };
            var reply = try mail.submit(io, temp, base, request);
            if (reply.terms) {
                const accepted = if (positional) confirmTerms(temp, reply.text) catch |err| switch (err) {
                    error.DialogUnavailable => null,
                    else => return err,
                } else null;
                if (accepted == null) {
                    printTerms(reply.text, selector);
                    return error.TermsRequired;
                }
                if (!accepted.?) return error.TermsDeclined;
                request.accepted = nar.termsId(reply.text);
                reply = try mail.submit(io, temp, base, request);
            }
            if (!reply.ok) {
                std.log.err("install {s}: {s}", .{ path, reply.text });
                if (positional) alert(try std.fmt.allocPrint(temp, "{s}: {s}", .{ lang.text(.install_failed), reply.text }));
                return 1;
            }
            break :blk reply.text;
        };
        Io.File.stdout().writeStreamingAll(io, result) catch |err| {
            if (!positional) return err;
            if (windows and guard != null) alert(result);
        };
    }
    return 0;
}

pub fn loadLanguage(io: Io, a: Allocator, exe: Bytes, base: Bytes) !Settings {
    const saved = if (base.len == 0) Settings{} else Settings.load(io, a, base) catch |err| blk: {
        if (err != error.FileNotFound) std.log.warn("cannot read settings: {t}", .{err});
        break :blk Settings{};
    };
    try lang.init(io, a, exe, base, saved.language, &.{});
    return saved;
}

pub fn launch(io: Io, gpa: Allocator, a: Allocator, env: *const std.process.Environ.Map, exe: Bytes, args: []const Bytes) !u8 {
    if (ui != void) ui.wx.configure(exe);
    const base = try library.dataRoot(io, a, exe, env);
    const saved = try loadLanguage(io, a, exe, base);
    if (args.len != 0 and (is(args[0], "--install") or nar.isArchive(args[0]))) {
        return installLocal(io, gpa, a, base, args) catch |err| {
            if (nar.isArchive(args[0]) and err != error.TermsDeclined and err != error.TermsRequired and err != error.TermsFontUnavailable)
                alert(try std.fmt.allocPrint(a, "{s} ({t})", .{ lang.text(.install_failed), err }));
            return err;
        };
    }
    const opts = try Options.parse(a, args);
    if (opts.trace) std.debug.print("profile: {s}\n", .{base});
    var guard = try Guard.acquire(io, a, base) orelse {
        std.debug.print("YASSP already running: {s}\n", .{base});
        return 0;
    };
    defer guard.close(io);
    if (ui != void and !opts.headless) _ = try ui.wx.get();
    const ghosts = try library.list(io, a, base, .ghost);
    const balloons = try library.list(io, a, base, .balloon);
    var inbox = try mail.Inbox.open(io, a, base);
    defer inbox.close(io);
    var app = App{ .io = io, .gpa = gpa, .lifetime = a, .exe = exe, .base = base, .env = env, .opts = opts, .guard = guard, .inbox = inbox, .catalog = .init(gpa), .ghosts = ghosts, .balloons = balloons, .saved = saved, .settings = saved.forLaunch(opts.share_media), .selected = if (opts.balloon) |b| try library.resolve(io, a, balloons, b) else null };
    defer if (app.wine_prefix) |prefix| gpa.free(prefix);
    defer app.catalog.deinit();
    defer while (app.count > 0) app.remove(app.count - 1);
    if (opts.roots.len == 0) {
        const last = try library.last(io, a, base);
        // A saved absolute path is not an instruction to execute arbitrary code.
        // Only a currently installed, enumerated package is eligible on double-click.
        if (last) |path| for (ghosts) |pack| {
            if (!is(path, pack.path)) continue;
            app.open(pack, null, null, false) catch |err| {
                if (builtin.os.tag == .linux and err == error.WinePrefixCancelled) return 0;
                std.log.warn("{s}: {t}", .{ pack.name, err });
            };
            break;
        };
        if (app.count == 0) for (ghosts) |pack| {
            if (last != null and is(last.?, pack.path)) continue;
            app.open(pack, null, null, false) catch |err| {
                if (builtin.os.tag == .linux and err == error.WinePrefixCancelled) return 0;
                std.log.warn("{s}: {t}", .{ pack.name, err });
                continue;
            };
            break;
        };
    } else for (opts.roots) |selector| {
        const pack = try library.resolve(io, a, ghosts, selector);
        app.open(pack, null, null, false) catch |err| {
            if (builtin.os.tag == .linux and err == error.WinePrefixCancelled) {
                if (app.count == 0) return 0;
                break;
            }
            app.failed = true;
            std.log.err("cannot start {s}: {t}", .{ pack.name, err });
        };
    }
    if (app.count == 0) {
        announce(a, args.len == 0, base, error.NoGhostStarted);
        return 1;
    }
    try app.drive();
    return @intFromBool(app.failed);
}
