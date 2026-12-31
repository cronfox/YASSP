const std = @import("std");
const release = @import("release");
const t = @import("../live_types.zig");
const metadata = @import("../charset.zig").metadata;
const wine_paths = @import("../wine/paths.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const Engine = @import("../settings/inspector.zig").Engine;

fn notify(a: Allocator, d: t.Dispatcher, id: Bytes, refs: []const ?Bytes) !void {
    _ = try d.send(a, .{ .id = id, .refs = refs, .notify = true });
}

/// Native windows arrive in scope order. An absent scope leaves an empty
/// SOH field, never the handle belonging to the next character.
pub fn notifyWindows(a: Allocator, d: t.Dispatcher, handles: []const t.WindowHandles) !void {
    if (handles.len == 0) return;
    var shells: std.ArrayList(u8) = .empty;
    defer shells.deinit(a);
    var balloons: std.ArrayList(u8) = .empty;
    defer balloons.deinit(a);
    var previous: u32 = 0;
    for (handles) |pair| {
        // Scope IDs come from scripts. Bound the padding for sparse IDs
        // without restricting which characters can actually own windows.
        if (pair.scope > std.math.maxInt(u16)) break;
        const gap = pair.scope - previous;
        try shells.appendNTimes(a, 1, gap);
        try balloons.appendNTimes(a, 1, gap);
        try shells.print(a, "{d}", .{pair.shell});
        try balloons.print(a, "{d}", .{pair.balloon});
        previous = pair.scope;
    }
    if (shells.items.len > 0) try notify(a, d, "hwnd", &.{ shells.items, balloons.items });
}

/// The dispatcher consumes each event synchronously. Reuse one reference list
/// for every catalogue, retaining empty names so indices still identify peers.
pub fn initialize(a: Allocator, d: t.Dispatcher, info: t.Identity) !?Engine {
    const engine = if (info.legacy) null else try Engine.load(a, d);
    try notify(a, d, "OnInitialize", if (info.reload) &.{"reload"} else &.{});
    if (!info.legacy) {
        try notify(a, d, "capability", &.{
            "request.sendertype", "request.securitylevel", "request.status", "request.baseid", "response.valuenotify", "response.marker", "response.markersend",
        });
        try notify(a, d, "basewareversion", &.{ release.version, "YASSP", release.number });
        try notifyWindows(a, d, info.handles);
        try notify(a, d, "uniqueid", &.{info.id});
    }

    const refs = try a.alloc(?Bytes, info.others.len);
    defer a.free(refs);
    try notify(a, d, "ownerghostname", &.{metadata(info.name, info.charset)});
    // Keep the SOH-separated surface numbers even if the name does not fit.
    for (info.others, 0..) |other, i| {
        const end = std.mem.findScalar(u8, other, 1) orelse other.len;
        refs[i] = if (metadata(other[0..end], info.charset).len == end) other else other[end..];
    }
    try notify(a, d, "otherghostname", refs[0..info.others.len]);
    if (info.legacy) return null;
    try catalog(a, d, info);
    try report(a, d, info, .startup);
    return engine;
}

// SHIORI has no catalogue continuation. Keep the index-aligned prefix that
// fits the header count, and leave excess values empty, never partially
// encoded. Properties still address the entire installed inventory.
const CatalogFrame = struct {
    // Charset, Sender, SenderType, SecurityLevel, Status and ID.
    const max_refs = std.math.maxInt(u16) - 6;

    encoding: Bytes,
    remaining: usize,

    fn init(count: usize, encoding: Bytes) CatalogFrame {
        // Reserve the request line, fixed headers, status flags and each
        // scope's longest "4294967295=2147483647/" entry. Reference reserve
        // includes the SOH for an installedplugin pair, even for empty names.
        const envelope = 512 + t.max_scopes * "4294967295=2147483647/".len;
        const headers = count * "Reference65535: \x01\r\n".len;
        return .{
            .encoding = encoding,
            .remaining = @import("../ipc.zig").max_payload - envelope - headers -| encoding.len,
        };
    }

    fn field(self: *CatalogFrame, value: Bytes) Bytes {
        if (value.len > self.remaining or std.mem.findAny(u8, value, "\r\n\x00") != null) return "";
        const size = if (std.ascii.eqlIgnoreCase(self.encoding, "UTF-8"))
            value.len
        else
            @import("../charset.zig").encodedLength(value, self.encoding) catch return "";
        if (size > self.remaining) return "";
        self.remaining -= @max(size, value.len);
        return value;
    }

    fn folder(self: *CatalogFrame, a: Allocator, path: Bytes, wine: bool) !Bytes {
        if (!wine or path.len > self.remaining) return self.field(path);
        const converted = try wine_paths.forWine(a, path, .folder);
        const value = self.field(converted);
        if (value.len == 0 and converted.ptr != path.ptr) a.free(converted);
        return value;
    }
};

pub fn catalog(a: Allocator, d: t.Dispatcher, info: t.Identity) !void {
    var count = @max(info.installed.len, info.shells.len, info.balloons.len, info.headlines.len, info.plugins.len);
    inline for (comptime std.meta.fieldNames(t.PackagePaths)) |key| count = @max(count, @field(info.paths, key).len);
    const refs = try a.alloc(?Bytes, @min(count, CatalogFrame.max_refs));
    defer a.free(refs);
    const installed = info.installed[0..@min(info.installed.len, refs.len)];
    inline for (.{ "sakura", "kero", "name" }, .{ "installedsakuraname", "installedkeroname", "installedghostname" }) |field, id| {
        var frame = CatalogFrame.init(installed.len, info.charset);
        for (installed, 0..) |pack, i| refs[i] = frame.field(@field(pack, field));
        try notify(a, d, id, refs[0..installed.len]);
    }
    inline for (.{ "shell", "balloon", "headline" }) |kind| {
        const packs = @field(info, kind ++ "s");
        const n = @min(packs.len, refs.len);
        var frame = CatalogFrame.init(n, info.charset);
        for (packs[0..n], 0..) |pack, i| refs[i] = frame.field(pack.name);
        try notify(a, d, "installed" ++ kind ++ "name", refs[0..n]);
    }
    {
        const plugins = info.plugins[0..@min(info.plugins.len, refs.len)];
        var frame = CatalogFrame.init(plugins.len, info.charset);
        // Give the short, stable IDs priority over potentially large labels.
        for (plugins, 0..) |pack, i| refs[i] = frame.field(pack.plugin_id);
        var used: usize = 0;
        defer for (refs[0..used]) |value| a.free(value.?);
        for (plugins) |pack| {
            refs[used] = try std.mem.concat(a, u8, &.{ frame.field(pack.name), "\x01", refs[used].? });
            used += 1;
        }
        try notify(a, d, "installedplugin", refs[0..used]);
    }
    inline for (comptime std.meta.fieldNames(t.PackagePaths)) |key| {
        const paths = @field(info.paths, key);
        const n = @min(paths.len, refs.len);
        var frame = CatalogFrame.init(n, info.charset);
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        for (paths[0..n], 0..) |path, i| refs[i] = try frame.folder(scratch.allocator(), path, d.wine_shiori);
        try notify(a, d, key ++ "pathlist", refs[0..n]);
    }
}

fn fields(encoding: Bytes, values: anytype) [values.len]?Bytes {
    var refs: [values.len]?Bytes = undefined;
    inline for (values, 0..) |value, i| refs[i] = metadata(value, encoding);
    return refs;
}

fn folder(a: Allocator, d: t.Dispatcher, path: Bytes) !Bytes {
    return if (d.wine_shiori) wine_paths.forWine(a, path, .folder) else path;
}

// The self notification and the following event share the same folder
// spellings. Keep the native identity intact for subsequent host lookups.
fn report(a: Allocator, d: t.Dispatcher, info: t.Identity, reason: enum { startup, shell, balloon }) !void {
    const shell = try folder(a, d, info.shell.path);
    defer if (shell.ptr != info.shell.path.ptr) a.free(shell);
    if (!info.legacy) {
        const balloon = try folder(a, d, info.balloon.path);
        defer if (balloon.ptr != info.balloon.path.ptr) a.free(balloon);
        try notify(a, d, "OnNotifySelfInfo", &fields(info.charset, .{
            info.name, info.sakura, info.kero, info.shell.name, shell, info.balloon.name, balloon,
        }));
        if (reason != .balloon) try notify(a, d, "OnNotifyShellInfo", &fields(info.charset, .{ info.shell.name, shell, info.surfaces.all }));
        if (reason != .shell) try notify(a, d, "OnNotifyBalloonInfo", &fields(info.charset, .{ info.balloon.name, balloon, info.balloon_ids }));
    }
    if (reason == .shell) {
        _ = try d.send(a, .{ .id = "OnShellChanged", .refs = &fields(info.charset, .{ info.shell.name, info.name, shell }) });
    }
}

pub fn balloonChanged(a: Allocator, d: t.Dispatcher, info: t.Identity) !void {
    if (!info.legacy) try report(a, d, info, .balloon);
}

pub fn changing(a: Allocator, d: t.Dispatcher, current: t.Pack, next: t.Pack) !t.Answer {
    const path = try folder(a, d, next.path);
    defer if (path.ptr != next.path.ptr) a.free(path);
    return d.send(a, .{ .id = "OnShellChanging", .refs = &fields(d.charset, .{ next.name, current.name, path }) });
}

pub fn changed(a: Allocator, d: t.Dispatcher, info: t.Identity) !void {
    try report(a, d, info, .shell);
}

pub fn boot(a: Allocator, d: t.Dispatcher, info: t.Identity) !void {
    var owned_origin: ?Bytes = null;
    defer if (owned_origin) |path| a.free(path);
    var refs: [8]?Bytes = @splat(null);
    var special: ?t.Event = null;
    const shell = metadata(info.shell.name, info.charset);
    var count: [10]u8 = undefined;
    if (info.vanished) |old| {
        refs = try @import("../ghost/vanish.zig").references(old, info.shell.name, d.charset);
        special = .{ .id = "OnVanished", .refs = &refs };
    } else if (info.first) {
        refs[0] = try std.fmt.bufPrint(&count, "{d}", .{info.vanish_count});
        special = .{ .id = "OnFirstBoot", .refs = refs[0..1] };
    } else if (info.origin) |sender| {
        const path = try folder(a, d, sender.path);
        if (path.ptr != sender.path.ptr) owned_origin = path;
        refs = .{ metadata(sender.sakura, info.charset), sender.script, metadata(sender.name, info.charset), metadata(path, info.charset), null, null, null, shell };
        special = .{ .id = if (sender.kind == .change) "OnGhostChanged" else "OnGhostCalled", .refs = &refs };
    }
    if (special) |*event| {
        event.base = "OnBoot";
        if ((try d.send(a, event.*)).status != 204) return;
    }
    const boot_shell = if (info.vanished != null) refs[7] else shell;
    _ = try d.send(a, .{ .id = "OnBoot", .refs = if (info.halted) |name| &.{ boot_shell, null, null, null, null, null, "halt", metadata(name, info.charset) } else &.{boot_shell} });
}

pub fn close(a: Allocator, d: t.Dispatcher, all: bool, scope: u32, menu_scope: ?u32, reason: Bytes) !void {
    var buffer: [10]u8 = undefined;
    var menu: [10]u8 = undefined;
    const owner = try std.fmt.bufPrint(&buffer, "{d}", .{scope});
    const refs = [_]?Bytes{ reason, if (menu_scope) |id| try std.fmt.bufPrint(&menu, "{d}", .{id}) else owner, owner };
    if (all) {
        // SSP 2.9.53 also sends OnClose when an unknown OnCloseAll returns
        // Bad Request. Do not extend that exception to startup events.
        const answer = try d.send(a, .{ .id = "OnCloseAll", .base = "OnClose", .refs = &refs });
        if (answer.status != 204 and answer.status != 400) return;
    }
    _ = try d.send(a, .{ .id = "OnClose", .refs = &refs });
}

pub fn destroy(a: Allocator, d: t.Dispatcher, reload: bool) !void {
    const answer = try d.send(a, .{ .id = "OnDestroy", .notify = true, .refs = if (reload) &.{"reload"} else &.{} });
    if (answer.status < 200 or answer.status >= 300) return error.DestroyFailed;
}

fn flag(value: bool) Bytes {
    return if (value) "1" else "0";
}

/// The caller schedules the hourly event once talk is possible. Second and
/// minute changes still reach SHIORI while busy, as silent notifications.
pub fn clock(a: Allocator, id: Bytes, values: t.Clock) !t.Event {
    if (!values.can_talk and std.mem.eql(u8, id, "OnHourTimeSignal")) return error.NotTalkable;
    return .{
        .id = id,
        .notify = !values.can_talk,
        .refs = try a.dupe(?Bytes, &.{
            try std.fmt.allocPrint(a, "{d}", .{values.uptime_hours}),
            flag(values.offscreen),
            flag(values.overlapping),
            flag(values.can_talk),
            try std.fmt.allocPrint(a, "{d}", .{values.idle_seconds}),
        }),
    };
}

pub fn surface(a: Allocator, ids: [2]i32, scope: u32, id: i32, width: u32, height: u32) !t.Event {
    return .{
        .id = "OnSurfaceChange",
        .notify = true,
        .refs = try a.dupe(?Bytes, &.{
            try std.fmt.allocPrint(a, "{d}", .{ids[0]}),
            try std.fmt.allocPrint(a, "{d}", .{ids[1]}),
            try std.fmt.allocPrint(a, "{d},{d},{d},{d}", .{ scope, id, width, height }),
        }),
    };
}

// Compare at dispatch time: references can be borrowed for one call only.
const Trace = struct {
    expected: []const t.Event,
    status: u16 = 204,

    fn dispatcher(self: *Trace) t.Dispatcher {
        return .{ .context = self, .call = capture };
    }

    fn capture(ctx: *anyopaque, _: Allocator, event: t.Event) !t.Answer {
        const self: *Trace = @ptrCast(@alignCast(ctx));
        if (self.expected.len == 0) return error.UnexpectedEvent;
        try std.testing.expectEqualDeep(self.expected[0], event);
        self.expected = self.expected[1..];
        return .{ .status = self.status };
    }

    fn end(self: Trace) !void {
        try std.testing.expectEqual(0, self.expected.len);
    }
};

const example: t.Identity = .{
    .id = "test-id",
    .name = "Sun and Moon",
    .sakura = "Sun",
    .kero = "Moon",
    .shell = .{ .name = "summer", .path = "/ghost/shell/1" },
    .balloon = .{ .name = "cloud", .path = "/balloon/cloud" },
    .installed = &.{
        .{ .name = "Solo", .path = "/solo", .sakura = "Star" },
        .{ .name = "Sun and Moon", .path = "/ghost", .sakura = "Sun", .kero = "Moon" },
    },
    .others = &.{"Star\x0112\x01-1"},
    .shells = &.{.{ .name = "summer", .path = "/ghost/shell/1" }},
    .balloons = &.{.{ .name = "cloud", .path = "/balloon/cloud" }},
};

const self_info: t.Event = .{
    .id = "OnNotifySelfInfo",
    .notify = true,
    .refs = &.{ "Sun and Moon", "Sun", "Moon", "summer", "/ghost/shell/1", "cloud", "/balloon/cloud" },
};
const shell_info: t.Event = .{ .id = "OnNotifyShellInfo", .notify = true, .refs = &.{ "summer", "/ghost/shell/1", "" } };

test "startup sends resources before notifications and keeps installed identities aligned even for a missing partner" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var info = example;
    info.handles = &.{
        .{ .scope = 0, .shell = 456, .balloon = 789 },
        .{ .scope = 1, .shell = 654, .balloon = 987 },
        .{ .scope = 3, .shell = 701, .balloon = 702 },
    };
    info.reload = true;
    var trace = Trace{ .expected = &.{
        .{ .id = "version" },
        .{ .id = "craftman" },
        .{ .id = "craftmanw" },
        .{ .id = "name" },
        .{ .id = "OnInitialize", .notify = true, .refs = &.{"reload"} },
        .{ .id = "capability", .notify = true, .refs = &.{ "request.sendertype", "request.securitylevel", "request.status", "request.baseid", "response.valuenotify", "response.marker", "response.markersend" } },
        .{ .id = "basewareversion", .notify = true, .refs = &.{ release.version, "YASSP", release.number } },
        .{ .id = "hwnd", .notify = true, .refs = &.{ "456\x01654\x01\x01701", "789\x01987\x01\x01702" } },
        .{ .id = "uniqueid", .notify = true, .refs = &.{"test-id"} },
        .{ .id = "ownerghostname", .notify = true, .refs = &.{"Sun and Moon"} },
        .{ .id = "otherghostname", .notify = true, .refs = &.{"Star\x0112\x01-1"} },
        .{ .id = "installedsakuraname", .notify = true, .refs = &.{ "Star", "Sun" } },
        .{ .id = "installedkeroname", .notify = true, .refs = &.{ "", "Moon" } },
        .{ .id = "installedghostname", .notify = true, .refs = &.{ "Solo", "Sun and Moon" } },
        .{ .id = "installedshellname", .notify = true, .refs = &.{"summer"} },
        .{ .id = "installedballoonname", .notify = true, .refs = &.{"cloud"} },
        .{ .id = "installedheadlinename", .notify = true },
        .{ .id = "installedplugin", .notify = true },
        .{ .id = "ghostpathlist", .notify = true },
        .{ .id = "balloonpathlist", .notify = true },
        .{ .id = "headlinepathlist", .notify = true },
        .{ .id = "pluginpathlist", .notify = true },
        .{ .id = "calendarskinpathlist", .notify = true },
        .{ .id = "calendarpluginpathlist", .notify = true },
        self_info,
        shell_info,
        .{ .id = "OnNotifyBalloonInfo", .notify = true, .refs = &.{ "cloud", "/balloon/cloud", "" } },
    } };
    _ = try initialize(arena.allocator(), trace.dispatcher(), info);
    try trace.end();
}

test "Wine catalog maps only directory lists and budgets the converted values" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const a = std.testing.allocator;
    var info = example;
    info.paths.ghost = &.{ "/home/ghost", "/second/" };
    info.paths.balloon = &.{"/home/balloon"};
    info.headlines = &.{.{ .name = "/news", .path = "/home/headline/news" }};
    var trace = Trace{ .expected = &.{
        .{ .id = "installedsakuraname", .notify = true, .refs = &.{ "Star", "Sun" } },
        .{ .id = "installedkeroname", .notify = true, .refs = &.{ "", "Moon" } },
        .{ .id = "installedghostname", .notify = true, .refs = &.{ "Solo", "Sun and Moon" } },
        .{ .id = "installedshellname", .notify = true, .refs = &.{"summer"} },
        .{ .id = "installedballoonname", .notify = true, .refs = &.{"cloud"} },
        .{ .id = "installedheadlinename", .notify = true, .refs = &.{"/news"} },
        .{ .id = "installedplugin", .notify = true },
        .{ .id = "ghostpathlist", .notify = true, .refs = &.{ "Z:\\home\\ghost\\", "Z:\\second\\" } },
        .{ .id = "balloonpathlist", .notify = true, .refs = &.{"Z:\\home\\balloon\\"} },
        .{ .id = "headlinepathlist", .notify = true },
        .{ .id = "pluginpathlist", .notify = true },
        .{ .id = "calendarskinpathlist", .notify = true },
        .{ .id = "calendarpluginpathlist", .notify = true },
    } };
    var d = trace.dispatcher();
    d.wine_shiori = true;
    try catalog(a, d, info);
    try trace.end();
    var frame: CatalogFrame = .{ .encoding = "UTF-8", .remaining = 5 };
    try std.testing.expectEqualStrings("", try frame.folder(a, "/abc", true));
    const last = try frame.folder(a, "/a", true);
    defer a.free(last);
    try std.testing.expectEqualStrings("Z:\\a\\", last);
}

test "Wine lifecycle directories preserve shell names and caller scripts verbatim" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var info = example;
    info.shell.name = "/summer";
    info.origin = .{ .kind = .call, .sakura = "Star", .name = "/Double", .path = "/double", .script = "/not/a/path\\e" };
    const self: t.Event = .{
        .id = "OnNotifySelfInfo",
        .notify = true,
        .refs = &.{ "Sun and Moon", "Sun", "Moon", "/summer", "Z:\\ghost\\shell\\1\\", "cloud", "Z:\\balloon\\cloud\\" },
    };
    var trace = Trace{ .expected = &.{
        .{ .id = "OnShellChanging", .refs = &.{ "/summer", "spring", "Z:\\ghost\\shell\\1\\" } },
        self,
        .{ .id = "OnNotifyShellInfo", .notify = true, .refs = &.{ "/summer", "Z:\\ghost\\shell\\1\\", "" } },
        .{ .id = "OnShellChanged", .refs = &.{ "/summer", "Sun and Moon", "Z:\\ghost\\shell\\1\\" } },
        self,
        .{ .id = "OnNotifyBalloonInfo", .notify = true, .refs = &.{ "cloud", "Z:\\balloon\\cloud\\", "" } },
        .{ .id = "OnGhostCalled", .base = "OnBoot", .refs = &.{ "Star", "/not/a/path\\e", "/Double", "Z:\\double\\", null, null, null, "/summer" } },
        .{ .id = "OnBoot", .refs = &.{"/summer"} },
    } };
    var d = trace.dispatcher();
    d.wine_shiori = true;
    const a = std.testing.allocator;
    _ = try changing(a, d, .{ .name = "spring", .path = "/spring" }, info.shell);
    try changed(a, d, info);
    try balloonChanged(a, d, info);
    try boot(a, d, info);
    try trace.end();
}

test "legacy initialization notifies startup and can clear a stale peer list" {
    var info = example;
    info.legacy = true;
    info.others = &.{};
    var trace = Trace{ .expected = &.{
        .{ .id = "OnInitialize", .notify = true },
        .{ .id = "ownerghostname", .notify = true, .refs = &.{"Sun and Moon"} },
        .{ .id = "otherghostname", .notify = true },
        .{ .id = "OnShellChanged", .refs = &.{ "summer", "Sun and Moon", "/ghost/shell/1" } },
    } };
    _ = try initialize(std.testing.allocator, trace.dispatcher(), info);
    try changed(std.testing.allocator, trace.dispatcher(), info);
    try trace.end();
}

test "a shell switch refreshes current shell before the script-bearing event" {
    var trace = Trace{ .expected = &.{
        self_info,
        shell_info,
        .{ .id = "OnShellChanged", .refs = &.{ "summer", "Sun and Moon", "/ghost/shell/1" } },
    } };
    try changed(std.testing.allocator, trace.dispatcher(), example);
    try trace.end();
}

test "vanish gives the replacement OnVanished then OnBoot only on 204 and never boots observers" {
    var info = example;
    info.first = true;
    info.vanished = .{ .name = "Solo", .sakura = "Star", .script = "\\0Bye" };
    const refs = &[_]?Bytes{ "Star", "\\0Bye", "Solo", null, null, null, null, "summer" };
    const replacement = [_]t.Event{
        .{ .id = "OnVanished", .base = "OnBoot", .refs = refs },
        .{ .id = "OnBoot", .refs = &.{"summer"} },
    };
    const observer = [_]t.Event{
        .{ .id = "OnOtherGhostVanished", .base = "OnVanished", .refs = refs },
        .{ .id = "OnVanished", .refs = refs },
    };
    for ([_]u16{ 204, 200, 400 }) |status| {
        const n: usize = if (status == 204) 2 else 1;
        var trace = Trace{ .expected = replacement[0..n], .status = status };
        try boot(std.testing.allocator, trace.dispatcher(), info);
        try trace.end();
        trace.expected = observer[0..n];
        try @import("../ghost/vanish.zig").observe(std.testing.allocator, trace.dispatcher(), info.vanished.?, "summer");
        try trace.end();
    }
}

test "vanish replacement and observers omit only references outside the recipient charset" {
    var info = example;
    info.legacy = true;
    info.vanished = .{ .sakura = "Star", .name = "Solo", .script = "\\0Bye\\n\u{20000}" };
    const refs = &[_]?Bytes{ "Star", null, "Solo", null, null, null, null, "summer" };
    var trace: Trace = .{ .expected = &.{
        .{ .id = "OnVanished", .base = "OnBoot", .refs = refs },
        .{ .id = "OnBoot", .refs = &.{"summer"} },
        .{ .id = "OnOtherGhostVanished", .base = "OnVanished", .refs = refs },
        .{ .id = "OnVanished", .refs = refs },
    } };
    var recipient = trace.dispatcher();
    recipient.charset = "Shift_JIS";
    try boot(std.testing.allocator, recipient, info);
    try @import("../ghost/vanish.zig").observe(std.testing.allocator, recipient, info.vanished.?, "summer");
    try trace.end();
}

test "a reinstalled Ghost receives its prior vanish count instead of a launch count" {
    var info = example;
    info.first = true;
    info.vanish_count = 12;
    var trace: Trace = .{ .status = 200, .expected = &.{.{ .id = "OnFirstBoot", .base = "OnBoot", .refs = &.{"12"} }} };
    try boot(std.testing.allocator, trace.dispatcher(), info);
    try trace.end();
}

test "first boot uses vanish count and falls back to the selected shell only on 204" {
    var info = example;
    info.first = true;
    const events = [_]t.Event{
        .{ .id = "OnFirstBoot", .base = "OnBoot", .refs = &.{"0"} },
        .{ .id = "OnBoot", .refs = &.{"summer"} },
    };
    for ([_]u16{ 200, 204, 400, 500 }) |status| {
        var trace = Trace{ .expected = if (status == 204) &events else events[0..1], .status = status };
        try boot(std.testing.allocator, trace.dispatcher(), info);
        try trace.end();
    }
    var failing = Trace{ .expected = &.{} };
    try std.testing.expectError(error.UnexpectedEvent, boot(std.testing.allocator, failing.dispatcher(), info));
}

test "change and call preserve the actual caller even with duplicate names and outside the library" {
    var info = example;
    var trace = Trace{ .expected = &.{
        .{ .id = "OnGhostChanged", .base = "OnBoot", .refs = &.{ "Star", "Goodbye", "Double", "/double", null, null, null, "summer" } },
        .{ .id = "OnBoot", .refs = &.{ "summer", null, null, null, null, null, "halt", "Last" } },
        .{ .id = "OnGhostCalled", .base = "OnBoot", .refs = &.{ "Guest", "", "Visitor", "/outside", null, null, null, "summer" } },
        .{ .id = "OnBoot", .refs = &.{"summer"} },
        .{ .id = "OnBoot", .refs = &.{"summer"} },
    } };
    info.halted = "Last";
    info.origin = .{ .kind = .change, .sakura = "Star", .name = "Double", .path = "/double", .script = "Goodbye" };
    try boot(std.testing.allocator, trace.dispatcher(), info);
    info.halted = null;
    info.origin = .{ .kind = .call, .sakura = "Guest", .name = "Visitor", .path = "/outside" };
    try boot(std.testing.allocator, trace.dispatcher(), info);
    try boot(std.testing.allocator, trace.dispatcher(), example);
    try trace.end();
}

test "quit-all sends OnClose immediately after 204 or 400, preserving reason and both scopes" {
    const events = [_]t.Event{
        .{ .id = "OnCloseAll", .base = "OnClose", .refs = &.{ "system", "12", "12" } },
        .{ .id = "OnClose", .refs = &.{ "system", "12", "12" } },
    };
    for ([_]u16{ 204, 400 }) |status| {
        var trace = Trace{ .expected = &events, .status = status };
        try close(std.testing.allocator, trace.dispatcher(), true, 12, null, "system");
        try trace.end();
    }
    for ([_]u16{ 200, 500 }) |status| {
        var trace = Trace{ .expected = events[0..1], .status = status };
        try close(std.testing.allocator, trace.dispatcher(), true, 12, null, "system");
        try trace.end();
    }
}

test "individual close sends only OnClose and leaves OnDestroy to teardown" {
    var trace = Trace{ .expected = &.{
        .{ .id = "OnClose", .refs = &.{ "user", "0", "0" } },
    } };
    try close(std.testing.allocator, trace.dispatcher(), false, 0, null, "user");
    try trace.end();
    trace.expected = &.{
        .{ .id = "OnDestroy", .notify = true },
        .{ .id = "OnDestroy", .notify = true, .refs = &.{"reload"} },
    };
    try destroy(std.testing.allocator, trace.dispatcher(), false);
    try destroy(std.testing.allocator, trace.dispatcher(), true);
    try trace.end();
}

test "busy second and minute become silent while an hour requires talk permission" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    var values = t.Clock{ .uptime_hours = 120, .offscreen = true, .can_talk = false, .idle_seconds = 17 };
    for ([_]Bytes{ "OnSecondChange", "OnMinuteChange" }) |id| {
        try std.testing.expectEqualDeep(t.Event{ .id = id, .notify = true, .refs = &.{ "120", "1", "0", "0", "17" } }, try clock(arena.allocator(), id, values));
    }
    try std.testing.expectError(error.NotTalkable, clock(arena.allocator(), "OnHourTimeSignal", values));
    values.can_talk = true;
    values.offscreen = false;
    values.overlapping = true;
    try std.testing.expectEqualDeep(t.Event{ .id = "OnHourTimeSignal", .refs = &.{ "120", "0", "1", "1", "17" } }, try clock(arena.allocator(), "OnHourTimeSignal", values));
}

test "surface change reports the changed partner's ID and keeps a hidden primary signed" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    try std.testing.expectEqualDeep(t.Event{ .id = "OnSurfaceChange", .notify = true, .refs = &.{ "-1", "23", "1,23,240,300" } }, try surface(arena.allocator(), .{ -1, 23 }, 1, 23, 240, 300));
    try std.testing.expectEqualDeep(t.Event{ .id = "OnSurfaceChange", .notify = true, .refs = &.{ "0", "10", "2,45,240,300" } }, try surface(arena.allocator(), .{ 0, 10 }, 2, 45, 240, 300));
}
