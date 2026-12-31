//! Profile-scoped Explorer. A view generation names exactly one resident and
//! immutable inventory. Only the supervisor applies effects to that resident.
const std = @import("std");
const c = @import("wx_bridge");
const lang = @import("i18n.zig");
const n = @import("nar/types.zig");
const nar = @import("nar.zig");
const library = @import("library.zig");
const t = @import("live_types.zig");
const model = @import("explorer/model.zig");
const profile = @import("explorer/profile.zig");
const views = @import("explorer/window.zig");
const catalog = @import("explorer/catalog.zig");
const files = @import("explorer/files.zig");
const jobs = @import("explorer/jobs.zig");
const http = @import("explorer/http.zig");
const update_request = @import("explorer/update/request.zig");
const publishing = @import("explorer/publish.zig");
const calendar = @import("explorer/calendar.zig");
const headline = @import("explorer/headline.zig");
const live = @import("explorer/live.zig");
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Io = std.Io;
const Bytes = t.Bytes;
const Row = model.Row;
const Selection = []const *const Row;
const Action = c.YasspExplorerAction;
const testing = std.testing;

pub const Effect = union(enum) {
    none,
    refresh,
    settings,
    ghost_options: ?t.Pack,
    removed_ghosts: []const t.Pack,
    install: Bytes,
    import_language,
    language: lang.Code,
    publish_roster,
    start: []const Bytes,
    call: []const Bytes,
    switch_ghost: Bytes,
    control: live.Command,
    schedule_begin: t.Event,
    schedule_post: @import("explorer/calendar/post.zig"),
    unload: Bytes,
};

pub const Request = struct { effect: Effect, close_after: bool = false };

/// A fresh resident check is required *after* a modal confirmation. A page
/// snapshot alone cannot authorize moving a pack that is now in use.
pub const Guard = struct {
    context: *anyopaque,
    owner_name: Bytes,
    check: *const fn (*anyopaque, Allocator, Selection) anyerror!void,
    check_dialogue: *const fn (*anyopaque, Allocator) anyerror!void,
    reserve: *const fn (*anyopaque, Allocator, []const Bytes) anyerror!void,
    update_query: *const fn (*anyopaque, Allocator, model.Id, t.Event) anyerror!Bytes,
    creating: *const fn (*anyopaque, Allocator, *const jobs.Job) anyerror!void,
    moved: *const fn (*anyopaque, Bytes, Bytes) anyerror!void,
};

fn paths(a: Allocator, selected: Selection) ![]const Bytes {
    const list = try a.alloc(Bytes, selected.len);
    for (selected, list) |row, *path| path.* = row.entry.pack.path;
    return list;
}

fn describe(a: Allocator, selected: Selection, network: ?*const jobs.Job) !Bytes {
    var content: std.ArrayList(u8) = .empty;
    for (selected, 0..) |row, i| {
        const entry = row.entry;
        try content.print(a, "{s}\n{s}\n\n", .{ entry.pack.name, if (network) |job| job.packages[i].address else entry.pack.path });
    }
    return content.items;
}

fn confirmNetwork(a: Allocator, job: *jobs.Job, action: Action, selected: Selection, guard: Guard, view: anytype) !bool {
    for (selected, 0..) |row, index| try update_request.address(a, job, index, row, guard);
    // The destination in the modal is the exact validated, job-owned one.
    if (!try view.confirm(a, if (action == c.YEX_UPDATE) .ex_confirm_update else .ex_confirm_network, try describe(a, selected, job))) {
        job.trace.log(.verbose, .update, "admission.cancelled", "stage=confirmation", .{});
        return false;
    }
    const owner = job.owner orelse return true;
    const handled = try guard.update_query(guard.context, a, owner, .{ .id = "OnUpdateProcessExec", .refs = &.{"manual"} });
    if (handled.len != 0) {
        job.trace.log(.verbose, .update, "admission.handled", "stage=process_exec", .{});
        return false;
    }
    if (action == c.YEX_UPDATE) job.options.origin1 = try update_request.origin1(a, owner, guard);
    return true;
}

pub fn confirmPlugin(io: Io, a: Allocator, base: Bytes, root: Bytes, key: t.RecentKey, view: anytype) !?live.Command {
    const plugin = @import("session/plugin_events.zig");
    const image = try plugin.menuImage(io, a, base, root, key) orelse return null;
    if (!try view.confirm(a, .ex_confirm_plugin, image.dll)) return null;
    const current = try plugin.menuImage(io, a, base, root, key) orelse return null;
    if (!image.same(current)) return null;
    return .{ .kind = .plugin, .path = root, .plugin_image = image };
}

/// The consent details and worker share one immutable sensor snapshot. The
/// owner may disappear during either modal, so copy the prefix beforehand.
pub fn confirmHeadline(a: Allocator, job: *jobs.Job, wine_prefix: ?Bytes, view: anytype) !?headline.Sensor {
    const sensing = @import("explorer/headline/request.zig");
    const sensor = try sensing.snapshot(job, wine_prefix);
    if (!try sensing.authorize(sensor, a, view)) return null;
    return sensor;
}

fn selection(a: Allocator, event: c.YasspExplorerEvent, generation: u64, rows: []const Row, startup: bool) !Selection {
    if (event.generation != generation or event.count == 0 or event.count > rows.len) return error.StaleSelection;
    if (event.count > 1) switch (event.action) {
        c.YEX_FAVORITE, c.YEX_CALL, c.YEX_FOLDER, c.YEX_SITE, c.YEX_WEBSITE, c.YEX_TRASH, c.YEX_MOVE, c.YEX_UPDATE, c.YEX_CHECK, c.YEX_SHORTCUT, c.YEX_STARTUP => {},
        c.YEX_PRIMARY => if (!startup) return error.InvalidSelection,
        else => return error.InvalidSelection,
    };
    const result = try a.alloc(*const Row, event.count);
    errdefer a.free(result);
    for (event.indices[0..event.count], result) |index, *row| {
        if (index >= rows.len or !rows[index].allows(event.action)) return error.StaleSelection;
        row.* = &rows[index];
    }
    return result;
}

test "an old Explorer selection cannot activate its replacement or a disabled operation" {
    const a = testing.allocator;
    const rows = [_]Row{
        .{ .entry = .{ .pack = .{ .path = "a", .name = "same" } }, .key = "a", .actions = model.bit(c.YEX_PRIMARY) },
        .{ .entry = .{ .pack = .{ .path = "b", .name = "same" } }, .key = "b", .actions = model.bit(c.YEX_PRIMARY) },
    };
    const selected = [_]usize{ 1, 0 };
    var event: c.YasspExplorerEvent = .{ .action = c.YEX_PRIMARY, .indices = &selected, .generation = 81, .count = 2 };
    try testing.expectError(error.StaleSelection, selection(a, event, 82, &rows, true));
    try testing.expectError(error.InvalidSelection, selection(a, event, 81, &rows, false));
    const run = try selection(a, event, 81, &rows, true);
    defer a.free(run);
    try testing.expectEqualStrings("b", run[0].entry.pack.path);
    try testing.expectEqualStrings("a", run[1].entry.pack.path);
    event.action = c.YEX_TRASH;
    try testing.expectError(error.StaleSelection, selection(a, event, 81, &rows, false));
}

test "Explorer lifecycle confirms the validated override, honors cancellation and never replaces another Ghost's URL" {
    const Fixture = struct {
        override: Bytes = "https://new.example.org/",
        accepted: bool = false,
        intercepted: bool = false,
        processed: bool = false,
        details: Bytes = "",

        fn confirm(self: *@This(), _: Allocator, _: lang.Key, details: Bytes) !bool {
            self.details = details;
            return self.accepted;
        }
        fn query(ctx: *anyopaque, _: Allocator, _: model.Id, event: t.Event) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            if (std.mem.eql(u8, event.id, "OnUpdateProcessExec")) {
                self.processed = true;
                return if (self.intercepted) "handled" else "";
            }
            if (std.mem.eql(u8, event.id, "useorigin1")) return "1";
            try testing.expectEqualStrings("other_homeurl_override", event.id);
            for ([_]Bytes{ "shell", "Rain", "Author", "rain", "https://example.org/" }, event.refs) |want, got|
                try testing.expectEqualStrings(want, got.?);
            return self.override;
        }
    };
    var fixture = Fixture{};
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const row: Row = .{ .key = "rain", .entry = .{
        .pack = .{ .name = "Rain", .path = "rain", .folder = "rain" },
        .author = "Author",
        .homeurl = "https://example.org/",
    } };
    const guard = Guard{ .context = &fixture, .owner_name = "Demo", .update_query = Fixture.query, .creating = undefined, .moved = undefined, .check = undefined, .check_dialogue = undefined, .reserve = undefined };
    const job = try jobs.Job.prepare(testing.io, testing.allocator, "", "", @splat(1), guard.owner_name, .shell, &.{&row});
    defer job.destroy();
    try testing.expect(!try confirmNetwork(a, job, c.YEX_UPDATE, &.{&row}, guard, &fixture));
    try testing.expect(!fixture.processed);
    try testing.expectEqualStrings("Rain\nhttps://new.example.org/\n\n", fixture.details);
    fixture.accepted = true;
    fixture.intercepted = true;
    try testing.expect(!try confirmNetwork(a, job, c.YEX_UPDATE, &.{&row}, guard, &fixture));
    try testing.expect(fixture.processed);
    fixture.intercepted = false;
    try testing.expect(try confirmNetwork(a, job, c.YEX_UPDATE, &.{&row}, guard, &fixture));
    try testing.expect(job.options.origin1);
    fixture.override = "file:///tmp/unsafe";
    try testing.expectError(error.InvalidUrl, confirmNetwork(a, job, c.YEX_CHECK, &.{&row}, guard, &fixture));
    fixture.override = "http://example.org/";
    try testing.expectError(error.InsecureRedirect, confirmNetwork(a, job, c.YEX_UPDATE, &.{&row}, guard, &fixture));
    fixture.override = "";
    const fallback = try jobs.Job.prepare(testing.io, testing.allocator, "", "", @splat(1), guard.owner_name, .shell, &.{&row});
    defer fallback.destroy();
    try testing.expect(try confirmNetwork(a, fallback, c.YEX_CHECK, &.{&row}, guard, &fixture));
    try testing.expectEqualStrings("Rain\nhttps://example.org/\n\n", fixture.details);
    try testing.expectEqualStrings("https://example.org/", fallback.packages[0].address);
    const ghost_job = try jobs.Job.prepare(testing.io, testing.allocator, "", "", @splat(1), guard.owner_name, .ghost, &.{&row});
    defer ghost_job.destroy();
    try testing.expect(try confirmNetwork(a, ghost_job, c.YEX_CHECK, &.{&row}, guard, &fixture));
    try testing.expectEqualStrings("https://example.org/", ghost_job.packages[0].address);
}

// A popup refers to its original resident, never to a new selection if that
// resident closes before the manager has rebuilt the page.
const PopupAction = struct {
    owner: model.Id,
    action: Action,

    fn resolve(self: PopupAction, owner: ?model.Id, rows: []const Row) !*const Row {
        if (owner == null or !std.mem.eql(u8, &self.owner, &owner.?)) return error.StaleSelection;
        for (rows) |*row| {
            if (row.current and row.allows(self.action)) return row;
        }
        return error.StaleSelection;
    }
};

test "site menus never transfer readme or check requests to a different or disabled Ghost" {
    const first: model.Id = @splat(1);
    const other: model.Id = @splat(2);
    const rows = [_]Row{
        .{ .entry = .{ .pack = .{ .path = "a", .name = "same" } }, .key = "a", .actions = model.bit(c.YEX_CHECK) },
        .{ .entry = .{ .pack = .{ .path = "b", .name = "same" } }, .key = "b", .current = true, .actions = model.bit(c.YEX_README) },
    };
    const readme = PopupAction{ .owner = first, .action = c.YEX_README };
    try testing.expectEqualStrings("b", (try readme.resolve(first, &rows)).key);
    try testing.expectError(error.StaleSelection, readme.resolve(other, &rows));
    const check = PopupAction{ .owner = first, .action = c.YEX_CHECK };
    try testing.expectError(error.StaleSelection, check.resolve(first, &rows));
}

pub const Manager = struct {
    trace: @import("runtime_log.zig").Trace = .{},
    io: Io,
    readme_fallback: @import("charset.zig").Fallback = .automatic,
    gpa: Allocator,
    base: Bytes,
    exe: Bytes,
    store: profile.Store,
    memory: Arena,
    rows: []const Row = &.{},
    owner: ?model.Id = null,
    popup_action: ?PopupAction = null,
    foreign: Bytes = "",
    view: ?views.Window = null,
    kind: model.Kind = .ghost,
    generation: u64 = 0,
    startup: bool = false,
    dirty: bool = false,
    raise: bool = false,
    calendar_open: bool = false,
    schedules: calendar.Service = .{},
    rescan: bool = false,
    job: ?*jobs.Job = null,
    wine_prefix: ?Bytes = null,
    proxy: ?http.Proxy = null,
    proxy_enabled: bool = false,

    pub fn proxyState(self: *const Manager) ?bool {
        return if (self.proxy != null) self.proxy_enabled else null;
    }

    pub fn setProxy(self: *Manager, enabled: bool) bool {
        if (self.proxy == null or self.proxy_enabled == enabled) return false;
        self.proxy_enabled = enabled;
        return true;
    }

    pub fn activeProxy(self: *const Manager) ?http.Proxy {
        return if (self.proxy_enabled) self.proxy else null;
    }

    pub fn init(io: Io, gpa: Allocator, base: Bytes, exe: Bytes) !Manager {
        return .{ .io = io, .gpa = gpa, .base = base, .exe = exe, .store = try .init(io, gpa, base), .memory = .init(gpa) };
    }

    pub fn deinit(self: *Manager) void {
        if (self.job) |job| {
            job.join();
            job.destroy();
        }
        self.close();
        if (self.calendar_open) views.closeCalendar();
        self.schedules.deinit();
        self.memory.deinit();
        self.store.deinit();
    }

    pub fn close(self: *Manager) void {
        const view = self.view orelse return;
        defer view.deinit();
        self.view = null;
        self.owner = null;
        self.popup_action = null;
        self.clearForeign();
        self.rows = &.{};
        _ = self.memory.reset(.free_all);
        if (view.layoutState()) |layout| {
            var draft = self.store.data;
            if (std.mem.eql(u8, draft.layout, layout)) return;
            draft.layout = layout;
            self.store.save(draft) catch |err| std.log.warn("Explorer layout: {t}", .{err});
        }
    }

    fn clearForeign(self: *Manager) void {
        self.gpa.free(self.foreign);
        self.foreign = "";
    }

    pub fn request(self: *Manager, a: Allocator, owner: ?model.Id, target: Bytes, startup: bool) !void {
        if (self.view == null) self.view = try .init(a, self.store.data.layout);
        self.clearForeign();
        self.owner = owner;
        self.kind = std.meta.stringToEnum(model.Kind, target) orelse .ghost;
        self.popup_action = null;
        if (owner) |id| {
            if (std.mem.eql(u8, target, "readme")) self.popup_action = .{ .owner = id, .action = c.YEX_README };
            // Running Ghosts are protected: only offer a confirmed check.
            if (std.mem.eql(u8, target, "check_update")) self.popup_action = .{ .owner = id, .action = c.YEX_CHECK };
        }
        self.startup = startup;
        self.dirty = true;
        self.raise = true;
    }

    pub fn visible(self: *const Manager) bool {
        return self.view != null or self.calendar_open;
    }

    pub fn reserved(self: *const Manager, path: Bytes) bool {
        return if (self.job) |job| job.reserves(path) else false;
    }

    pub fn showCalendar(self: *Manager, owner: ?model.Id, show: bool) !void {
        try self.schedules.request(self.io, self.gpa, self.base, self.store.data.skin, owner, show);
    }

    pub fn pumpCalendar(self: *Manager, a: Allocator) !void {
        const service = &self.schedules;
        if (!service.ready()) return;
        try service.finish();
        const load = service.active orelse return;
        if (service.show) {
            try views.showCalendar(a, load.view, std.fs.path.basename(load.skin), service);
            self.calendar_open = true;
        }
    }

    /// The caller populates resident states in this arena, not in its next
    /// service tick's scratch space. Invalidating a page invalidates all rows.
    pub fn beginPage(self: *Manager) Allocator {
        self.generation +%= 1;
        self.rows = &.{};
        _ = self.memory.reset(.{ .retain_with_limit = 256 * 1024 });
        return self.memory.allocator();
    }

    pub fn draw(self: *Manager, a: Allocator, active: []const model.Active, developer: bool, ghosts: []const t.Pack) !void {
        const view = self.view orelse return;
        const owner = model.pageOwner(active, self.owner);
        self.owner = if (owner) |inst| inst.id else null;
        self.wine_prefix = null;
        if (self.kind == .headline) if (owner) |inst| {
            const memory = self.memory.allocator();
            if (inst.wine_prefix) |prefix| self.wine_prefix = try memory.dupe(u8, prefix);
        };
        var foreign_name: Bytes = "";
        if (self.foreign.len != 0) {
            if (library.match(ghosts, self.foreign)) |ghost| {
                if (owner != null and library.samePath(owner.?.root, ghost.path)) self.clearForeign() else foreign_name = ghost.name;
            } else {
                self.clearForeign();
                self.kind = .ghost;
            }
        }
        const context = model.Context{
            .io = self.io,
            .base = self.base,
            .preferences = self.store.data,
            .active = active,
            .owner = owner,
            .foreign = self.foreign,
            .last = if (self.startup) (try library.last(self.io, a, self.base)) orelse self.store.data.ghost else "",
            .developer = developer,
            .startup = self.startup,
            .busy = self.job != null or (owner != null and owner.?.busy),
        };
        self.rows = try context.list(self.memory.allocator(), self.kind);
        try view.page(a, context, self.kind, foreign_name, self.generation, self.rows);
        self.dirty = false;
        if (self.raise) view.present();
        self.raise = false;
    }

    pub fn poll(self: *Manager, a: Allocator, guard: Guard) !?Request {
        if (self.calendar_open) {
            if (!try views.calendarVisible(self.view == null, &self.schedules)) {
                views.closeCalendar();
                self.calendar_open = false;
                self.schedules.show = false;
                self.schedules.reading = &.{};
            } else if (try views.calendarPost()) |post| {
                return .{ .effect = .{ .schedule_post = post } };
            }
        }
        const view = self.view orelse return null;
        if (self.popup_action) |popup| {
            self.popup_action = null;
            if (self.job != null or self.kind != .ghost) return error.StaleSelection;
            const row = try popup.resolve(self.owner, self.rows);
            try row.verify(self.io, a);
            const effect = try self.execute(a, popup.action, &.{row}, guard) orelse return null;
            return .{ .effect = effect };
        }
        const event = try view.poll() orelse return null;
        if (event.action == c.YEX_CLOSE) {
            self.close();
            return null;
        }
        if (self.job != null) return null;
        // A repeated drop remains an installation request, not a row action.
        if (event.action != c.YEX_DROP and event.generation != self.generation) return null;
        const value = if (event.value == null) "" else std.mem.span(event.value);
        switch (event.action) {
            c.YEX_REFRESH => return .{ .effect = .refresh },
            c.YEX_INSTALL => return .{ .effect = .{ .install = "" } },
            c.YEX_DROP => return .{ .effect = .{ .install = try a.dupe(u8, value) } },
            c.YEX_PREFERENCES => return .{ .effect = .settings },
            c.YEX_WINE => return .{ .effect = .{ .ghost_options = null } },
            c.YEX_IMPORT_LANGUAGE => return .{ .effect = .import_language },
            c.YEX_TYPE => {
                self.kind = std.meta.stringToEnum(model.Kind, value) orelse return error.InvalidSelection;
                self.clearForeign();
                self.dirty = true;
                return null;
            },
            c.YEX_CLEAR_RESULTS => {
                var draft = self.store.data;
                draft.results = &.{};
                try self.store.save(draft);
                self.dirty = true;
                return null;
            },
            c.YEX_CALENDAR => {
                try self.showCalendar(self.owner, true);
                return null;
            },
            else => {},
        }
        const selected = try selection(a, event, self.generation, self.rows, self.startup);
        for (selected) |row| try row.verify(self.io, a);
        const action = try self.execute(a, event.action, selected, guard) orelse return null;
        return .{ .effect = action, .close_after = event.action == c.YEX_PRIMARY and event.stay == 0 };
    }

    fn execute(self: *Manager, a: Allocator, action: Action, selected: Selection, guard: Guard) !?Effect {
        const first = selected[0];
        const p = first.entry.pack;
        const view = self.view.?;
        var draft = self.store.data;
        switch (action) {
            c.YEX_PRIMARY => return self.primary(a, selected, guard),
            c.YEX_CALL => return .{ .call = try paths(a, selected) },
            c.YEX_GHOST_OPTIONS => return .{ .ghost_options = p },
            c.YEX_SHELLS => {
                self.clearForeign();
                self.foreign = try self.gpa.dupe(u8, p.path);
                self.kind = .shell;
                self.dirty = true;
                return null;
            },
            c.YEX_FAVORITE => {
                const keys = try a.alloc(Bytes, selected.len);
                for (keys, selected) |*key, row| key.* = row.key;
                try draft.toggle(a, keys);
            },
            c.YEX_DEFAULT, c.YEX_PRIORITY => {
                const target = if (action == c.YEX_PRIORITY) &draft.priority else if (self.kind == .ghost) &draft.ghost else &draft.balloon;
                target.* = if (library.samePath(target.*, p.path)) "" else p.path;
            },
            c.YEX_FOLDER, c.YEX_SITE, c.YEX_WEBSITE => {
                if (selected.len >= 6 and !try view.confirm(a, .ex_confirm_many, try describe(a, selected, null))) return null;
                for (selected) |row| {
                    const item = row.entry;
                    if (action == c.YEX_FOLDER) try view.open(a, item.pack.path, .folder) else try view.open(a, if (action == c.YEX_SITE) item.url else item.website, .web);
                }
                return null;
            },
            c.YEX_README => {
                const content = try files.readmeWithFallback(self.io, a, p.path, first.entry.readme, first.entry.readme_charset, self.readme_fallback);
                try view.text(a, p.name, content);
                return null;
            },
            c.YEX_TRASH, c.YEX_MOVE => return self.relocate(a, action, selected, guard),
            c.YEX_SHORTCUT, c.YEX_STARTUP => {
                const startup = action == c.YEX_STARTUP;
                if (!try view.confirm(a, if (startup) .ex_confirm_startup else .ex_confirm_launch, try describe(a, selected, null))) return null;
                try view.shortcut(a, self.exe, self.base, p.name, try paths(a, selected), startup);
                return null;
            },
            c.YEX_ENABLE, c.YEX_LOGGING => {
                const enabled = if (action == c.YEX_ENABLE) first.disabled else !first.disabled;
                const logging = enabled and if (action == c.YEX_LOGGING) !first.logging else first.logging;
                try live.setPlugin(self.io, a, self.base, p.path, enabled, logging);
                self.dirty = true;
                if (!enabled) return .{ .unload = p.path };
                return null;
            },
            c.YEX_EXPORT => {
                const path = try calendar.cachePath(self.io, a, self.base, p.path);
                if ((try Io.Dir.cwd().statFile(self.io, path, .{ .follow_symlinks = false })).kind != .file) return error.StaleSelection;
                try view.open(a, path, .ics);
                return null;
            },
            c.YEX_UPDATE, c.YEX_CHECK, c.YEX_MANIFESTS, c.YEX_NAR, c.YEX_BOTH, c.YEX_ZIP => return self.schedule(a, action, selected, guard),
            else => return error.InvalidSelection,
        }
        try self.store.save(draft);
        self.dirty = true;
        return if (action == c.YEX_PRIORITY) .publish_roster else null;
    }

    fn primary(self: *Manager, a: Allocator, selected: Selection, guard: Guard) !?Effect {
        const row = selected[0];
        const path = row.entry.pack.path;
        switch (self.kind) {
            .ghost => {
                if (self.startup) return .{ .start = try paths(a, selected) };
                return .{ .switch_ghost = path };
            },
            .shell => return .{ .control = .{ .kind = .shell, .path = path } },
            .balloon => return .{ .control = .{ .kind = .balloon, .path = path } },
            .dress => {
                const part = row.dress.?;
                return .{ .control = .{ .kind = .dress, .shell = path, .scope = part.scope, .id = part.id, .enabled = part.enabled, .revision = row.revision } };
            },
            .language => return .{ .language = row.locale.? },
            .plugin => {
                const key = t.RecentKey{ .name = row.entry.pack.name, .id = row.entry.id, .inode = row.entry.inode };
                const command = try confirmPlugin(self.io, a, self.base, path, key, self.view.?) orelse return null;
                return .{ .control = command };
            },
            .calendar_skin => {
                var draft = self.store.data;
                draft.skin = path;
                try self.store.save(draft);
                self.dirty = true;
                try self.showCalendar(self.owner, true);
                return .none;
            },
            .headline, .calendar_plugin => return self.schedule(a, c.YEX_PRIMARY, selected, guard),
        }
    }

    fn relocate(self: *Manager, a: Allocator, action: Action, selected: Selection, guard: Guard) !?Effect {
        const view = self.view.?;
        const kind = self.kind.package();
        var group: Bytes = "";
        if (action == c.YEX_MOVE) {
            const groups = try catalog.groups(self.io, a, self.base);
            const names = try std.mem.join(a, ", ", groups[@min(1, groups.len)..]);
            const question = if (names.len == 0) lang.text(.ex_choose_group) else try std.fmt.allocPrint(a, "{s}\n{s}: {s}", .{ lang.text(.ex_choose_group), lang.text(.ex_group_hint), names });
            group = try view.prompt(a, .ex_move, question, selected[0].entry.group, "") orelse return null;
            if (group.len != 0 and !n.component(group)) return error.InvalidGroup;
        } else {
            const details = try describe(a, selected, null);
            const warning = if (kind == .balloon and try self.recommended(a, selected)) try std.mem.concat(a, u8, &.{ lang.text(.ex_confirm_associated), "\n\n", details }) else details;
            if (!try view.confirm(a, .ex_confirm_trash, warning)) return null;
        }
        try guard.check(guard.context, a, selected);
        if (kind == .shell) {
            const parent = std.fs.path.dirname(selected[0].entry.pack.path) orelse return error.StaleSelection;
            const root = std.fs.path.dirname(parent) orelse return error.StaleSelection;
            const shells = try library.list(self.io, a, root, .shell);
            if (shells.len <= selected.len) return error.PackageInUse;
        }
        for (selected) |row| {
            const item = row.entry;
            const path = item.pack.path;
            var draft = self.store.data;
            if (action == c.YEX_MOVE) {
                if (library.samePath(group, item.group)) continue;
                const destination = files.move(self.io, a, self.base, kind, path, item.inode, group) catch |err| switch (err) {
                    error.SameGroup => continue,
                    else => return err,
                };
                self.rescan = true;
                try guard.moved(guard.context, path, destination);
                if (kind == .ghost) try library.moved(self.io, a, self.base, path, destination);
                if (kind == .ghost or kind == .balloon)
                    try @import("settings/personal.zig").moved(self.io, a, self.base, path, destination, kind == .ghost);
                if (kind == .plugin) try live.setPlugin(self.io, a, self.base, destination, !row.disabled, row.logging);
                try draft.rekey(a, path, destination);
            } else {
                try (files.Trash{}).put(self.io, a, self.base, kind, path, item.inode);
                self.rescan = true;
                draft.forget(path);
            }
            try self.store.save(draft);
        }
        if (action == c.YEX_TRASH and kind == .ghost) {
            const removed = try a.alloc(t.Pack, selected.len);
            for (selected, removed) |row, *pack| pack.* = row.entry.pack;
            return .{ .removed_ghosts = removed };
        }
        return null;
    }

    fn recommended(self: *Manager, a: Allocator, selected: Selection) !bool {
        for (try library.list(self.io, a, self.base, .ghost)) |ghost| {
            for (selected) |row| {
                if (@import("balloon/recommend.zig").associated(row.entry.pack, &.{ghost}, &.{})) return true;
            }
            const preferred = nar.preferredBalloon(self.io, a, ghost.path) catch continue;
            const name = preferred orelse continue;
            for (selected) |row| {
                const p = row.entry.pack;
                if (std.ascii.eqlIgnoreCase(name, p.name) or std.ascii.eqlIgnoreCase(name, p.folder)) return true;
            }
        }
        return false;
    }

    fn schedule(self: *Manager, a: Allocator, action: Action, selected: Selection, guard: Guard) !?Effect {
        const view = self.view.?;
        const trace = if (self.trace.journal) |journal| journal.begin() else self.trace;
        errdefer trace.log(.warning, .update, "admission.failed", "packages={d}", .{selected.len});
        const job = try jobs.Job.prepare(self.io, self.gpa, self.base, self.exe, self.owner, guard.owner_name, self.kind.package(), selected);
        defer if (self.job == null) job.destroy();
        job.trace = trace;
        const memory = job.memory.allocator();
        var effect: Effect = .none;
        const work: jobs.Action = switch (action) {
            c.YEX_UPDATE, c.YEX_CHECK => blk: {
                trace.log(.verbose, .update, "admission.begin", "check={} packages={d}", .{ action == c.YEX_CHECK, job.packages.len });
                if (!try confirmNetwork(a, job, action, selected, guard, view)) return null;
                if (action == c.YEX_UPDATE) try guard.check(guard.context, a, selected);
                break :blk if (action == c.YEX_UPDATE) .update else .check;
            },
            c.YEX_PRIMARY => blk: {
                const path = job.packages[0].path;
                if (self.kind == .calendar_plugin) {
                    const url = try calendar.address(self.io, memory, path);
                    if (!try view.confirm(a, .ex_confirm_network, url)) return null;
                    job.proxy = self.activeProxy();
                    const begin = try job.startCalendar(a, selected[0].entry.pack.name, url);
                    self.job = job;
                    self.dirty = true;
                    return if (job.owner != null) .{ .schedule_begin = begin } else .none;
                }
                const sensor = try confirmHeadline(a, job, self.wine_prefix, view) orelse return null;
                effect = .{ .control = .{ .kind = .headline, .events = try headline.begin(a, sensor) } };
                break :blk .{ .headline = sensor };
            },
            else => blk: {
                const mode: publishing.Mode = switch (action) {
                    c.YEX_MANIFESTS => .manifests,
                    c.YEX_NAR => .nar,
                    c.YEX_BOTH => .both,
                    c.YEX_ZIP => .zip,
                    else => unreachable,
                };
                const pack = selected[0].entry.pack;
                if (!try view.confirm(a, .ex_confirm_publish, pack.path)) return null;
                const output = if (mode == .manifests) "" else try view.prompt(memory, if (mode == .zip) .ex_zip else .ex_nar, "", try std.mem.concat(a, u8, &.{ pack.folder, if (mode == .zip) ".zip" else ".nar" }), if (mode == .zip) "ZIP (*.zip)|*.zip" else "NAR (*.nar)|*.nar") orelse return null;
                break :blk .{ .create = .{ .mode = mode, .output = output } };
            },
        };
        if (work == .headline or work == .check) try guard.check_dialogue(guard.context, a);
        const needs_lease = work == .update and (self.kind == .shell or self.kind == .balloon);
        if (needs_lease) {
            const roots = try memory.alloc(Bytes, job.packages.len);
            for (roots, job.packages) |*root, pack| root.* = pack.path;
            try guard.reserve(guard.context, a, roots);
        }
        errdefer if (needs_lease) guard.reserve(guard.context, a, &.{}) catch |err| std.log.warn("release packages: {t}", .{err});
        // Only this manual confirmation path snapshots the supervisor's
        // route. Script-initiated sensor jobs never inherit it.
        if (work != .create) job.proxy = self.activeProxy();
        job.action = work;
        if (work == .create) try guard.creating(guard.context, a, job);
        try job.start();
        self.job = job;
        self.dirty = true;
        return effect;
    }

    pub fn finish(self: *Manager, a: Allocator, job: *jobs.Job) !void {
        self.dirty = true;
        switch (job.action) {
            .check, .update => {
                if (job.results.len == 0) return;
                for (job.results) |result| {
                    if (result.status == .updated and result.count != 0) {
                        self.rescan = true;
                        break;
                    }
                }
                var draft = self.store.data;
                const completed = std.Io.Clock.real.now(self.io).toSeconds();
                for (job.results) |*result| result.time = completed;
                errdefer job.trace.log(.warning, .update, "results.failed", "packages={d}", .{job.results.len});
                try draft.record(a, job.results);
                try self.store.save(draft);
                job.trace.log(.verbose, .update, "results.saved", "packages={d}", .{job.results.len});
            },
            .calendar => if (job.failure == null) {
                // Opening the calendar from a different resident during a
                // download must not redirect that window's hover events.
                const owner = if (self.schedules.show) self.schedules.owner else job.owner;
                try self.showCalendar(owner, self.view != null or self.schedules.show);
            },
            .dump => {},
            .create => |req| if (job.failure == null and job.asset_slot == null) {
                if (self.view) |view| try view.text(a, lang.text(.ex_done), if (req.output.len == 0) job.packages[0].path else req.output);
            },
            .headline => {},
        }
        // Script updates already delivered the individual failures and the
        // batch summary. Persistence errors above still need a local alert.
        if (job.options.source == .explorer) {
            if (job.failure) |err| return err;
        }
    }
};
