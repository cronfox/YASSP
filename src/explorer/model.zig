//! One immutable page per view generation. The widget never hands a path,
//! command or display name back as authorization for a package operation.
const std = @import("std");
const t = @import("../live_types.zig");
const n = @import("../nar/types.zig");
const lang = @import("../i18n.zig");
const library = @import("../library.zig");
const catalog = @import("catalog.zig");
const live = @import("live.zig");
const profile = @import("profile.zig");
const c = @import("wx_bridge");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = t.Bytes;
const same = library.samePath;
const testing = std.testing;

pub const Id = [32]u8;
pub const Kind = enum {
    ghost,
    shell,
    balloon,
    dress,
    language,
    plugin,
    headline,
    calendar_skin,
    calendar_plugin,

    pub fn package(self: Kind) n.Kind {
        return switch (self) {
            .dress => unreachable,
            inline else => |kind| @field(n.Kind, @tagName(kind)),
        };
    }
};

pub const Active = struct {
    id: Id,
    name: Bytes,
    root: Bytes,
    state: ?live.State,
    busy: bool = false,
    wine_prefix: ?Bytes = null,
    replacement: Bytes = "",
};

/// An unavailable state cannot authorize edits, but a busy owner is still
/// running. Never transfer its page or actions to a different resident.
pub fn pageOwner(active: []const Active, requested: ?Id) ?Active {
    var first: ?Active = null;
    for (active) |inst| {
        if (inst.state == null and !inst.busy) continue;
        if (requested) |id| if (std.mem.eql(u8, &inst.id, &id)) return inst;
        if (first == null) first = inst;
    }
    return first;
}

pub fn contains(root: Bytes, path: Bytes) bool {
    if (root.len == 0 or path.len == 0) return false;
    var current: ?Bytes = path;
    while (current) |dir| : (current = std.fs.path.dirname(dir)) {
        if (same(root, dir)) return true;
    }
    return false;
}

pub fn protected(active: []const Active, path: Bytes) bool {
    for (active) |inst| {
        if (contains(path, inst.root) or contains(path, inst.replacement)) return true;
        // Until a closing or busy resident reports a fresh selection, do not
        // assume its Shell, Balloon or a nested package is free to move.
        const state = inst.state orelse return true;
        if (contains(path, state.shell) or contains(path, state.balloon)) return true;
    }
    return false;
}

pub fn webAddress(value: Bytes) bool {
    if (value.len == 0) return false;
    _ = @import("http.zig").parse(value) catch return false;
    return true;
}

pub fn bit(action: c.YasspExplorerAction) u64 {
    return @as(u64, 1) << @intCast(action);
}

pub const Row = struct {
    entry: catalog.Entry,
    key: Bytes,
    current: bool = false,
    disabled: bool = false,
    logging: bool = false,
    dress: ?live.Dress = null,
    revision: u64 = 0,
    locale: ?lang.Code = null,
    actions: u64 = 0,
    status: Bytes = "",
    result: Bytes = "",
    rank: u8 = 0,

    pub fn allows(self: Row, action: c.YasspExplorerAction) bool {
        return self.actions & bit(action) != 0;
    }

    fn allow(self: *Row, action: c.YasspExplorerAction) void {
        self.actions |= bit(action);
    }

    fn mark(self: *Row, a: Allocator, key: lang.Key) !void {
        const label = lang.text(key);
        self.status = if (self.status.len == 0) label else try std.mem.concat(a, u8, &.{ self.status, " · ", label });
    }

    pub fn verify(self: Row, io: Io, a: Allocator) !void {
        if (self.dress != null or self.entry.pack.path.len == 0) return;
        const path = self.entry.pack.path;
        const stat = try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
        if (stat.kind != .directory or @as(u64, @bitCast(stat.inode)) != self.entry.inode) return error.StaleSelection;
        const actual = try Io.Dir.realPathFileAbsoluteAlloc(io, path, a);
        if (!same(actual, path)) return error.StaleSelection;
    }
};

fn resultRank(result: profile.Result) u8 {
    return switch (result.status) {
        .checked => if (result.count != 0) 2 else 0,
        .failed => 1,
        .updated => 0,
    };
}

/// The ordering fields in the versioned layout written by ui/explorer.cpp.
/// An incomplete layout, like one rejected by the widget, uses the defaults.
pub const GhostOrder = struct {
    const Column = enum(u8) { favorite, name, status, author, path, group, sakura, kero, installed, updated, result };
    column: Column = .name,
    descending: bool = false,
    favorites: bool = false,

    fn integer(tokens: *std.mem.TokenIterator(u8, .any), min: i64, max: i64) !i64 {
        const raw = tokens.next() orelse return error.InvalidLayout;
        const value = try std.fmt.parseInt(i64, raw, 10);
        if (value < min or value > max) return error.InvalidLayout;
        return value;
    }

    fn read(layout: Bytes) !GhostOrder {
        var tokens = std.mem.tokenizeAny(u8, layout, " \t\r\n");
        _ = try integer(&tokens, 1, 1);
        for (0..2) |_| _ = try integer(&tokens, -100000, 100000);
        for (0..2) |_| _ = try integer(&tokens, 1, 32768);
        const column_count = @typeInfo(Column).@"enum".field_names.len;
        const order = GhostOrder{
            .column = @fromBackingInt(@intCast(try integer(&tokens, 0, column_count - 1))),
            .descending = try integer(&tokens, 0, 1) != 0,
            .favorites = try integer(&tokens, 0, 1) != 0,
        };
        _ = try integer(&tokens, 0, 1);
        for (0..@typeInfo(Kind).@"enum".field_names.len) |_| {
            const hidden = try integer(&tokens, 0, std.math.maxInt(u32));
            if (hidden & 2 != 0) return error.InvalidLayout;
            for (0..column_count) |_| _ = try integer(&tokens, 24, 4096);
        }
        return order;
    }

    pub fn fromLayout(layout: Bytes) GhostOrder {
        return read(layout) catch .{};
    }

    pub fn needsRows(self: GhostOrder) bool {
        return switch (self.column) {
            .status, .author, .group, .installed, .updated, .result => true,
            else => false,
        };
    }

    fn packAt(items: anytype, i: usize) t.Pack {
        return if (@TypeOf(items[i]) == Row) items[i].entry.pack else items[i];
    }

    fn key(self: GhostOrder, items: anytype, index: usize, prefs: profile.Data) GhostKey {
        const pack = packAt(items, index);
        const row: ?*const Row = if (@TypeOf(items[index]) == Row) &items[index] else null;
        const rank = if (row) |r| r.rank else for (prefs.results) |result| {
            if (same(result.path, pack.path)) break resultRank(result);
        } else 0;
        var value = GhostKey{ .name = pack.name, .rank = rank, .index = index };
        switch (self.column) {
            .name => {},
            .favorite => value.number = @intFromBool(prefs.favorite(pack.path)),
            .path => value.text = pack.path,
            .sakura => value.text = pack.sakura,
            .kero => value.text = pack.kero,
            else => if (row) |r| switch (self.column) {
                .author => value.text = r.entry.author,
                .status => value.text = r.status,
                .result => value.text = r.result,
                .group => value.text = if (r.entry.group.len == 0) lang.text(.ex_base_group) else r.entry.group,
                .installed => value.number = r.entry.installed,
                .updated => value.number = r.entry.updated,
                else => unreachable,
            } else unreachable,
        }
        return value;
    }

    /// Use the same stable tie-breaks as the widget without copying or
    /// reordering the installed catalog. Hidden entries are not candidates.
    pub fn next(self: GhostOrder, items: anytype, current: Bytes, prefs: profile.Data) ?t.Pack {
        const origin = for (0..items.len) |i| {
            if (same(packAt(items, i).path, current)) break self.key(items, i, prefs);
        } else null;
        var first: ?GhostKey = null;
        var successor: ?GhostKey = null;
        for (0..items.len) |i| {
            if (origin != null and origin.?.index == i) continue;
            if (self.favorites and !prefs.favorite(packAt(items, i).path)) continue;
            const candidate = self.key(items, i, prefs);
            if (first == null or candidate.before(first.?, self)) first = candidate;
            if (origin != null and origin.?.before(candidate, self) and
                (successor == null or candidate.before(successor.?, self))) successor = candidate;
        }
        const choice = successor orelse first orelse return null;
        return packAt(items, choice.index);
    }
};

const GhostKey = struct {
    rank: u8,
    name: Bytes,
    index: usize = 0,
    number: i64 = 0,
    text: Bytes = "",

    fn fold(ch: u21) u21 {
        if (ch < 128) return std.ascii.toLower(@intCast(ch));
        return if (ch <= 0xffff) std.os.windows.toUpperWtf16(@intCast(ch)) else ch;
    }

    fn compare(lhs: Bytes, rhs: Bytes) std.math.Order {
        var left = std.unicode.Utf8View.initUnchecked(lhs).iterator();
        var right = std.unicode.Utf8View.initUnchecked(rhs).iterator();
        while (left.nextCodepoint()) |l| {
            const r = right.nextCodepoint() orelse return .gt;
            const result = std.math.order(fold(l), fold(r));
            if (result != .eq) return result;
        }
        return if (right.nextCodepoint() != null) .lt else .eq;
    }

    fn before(lhs: GhostKey, rhs: GhostKey, order: GhostOrder) bool {
        // The widget sorts non-name columns over the model's stable default
        // order. Descending never reverses rank groups or equal-name ties.
        if (order.column != .name) {
            if (lhs.number != rhs.number) return (lhs.number < rhs.number) != order.descending;
            const primary = compare(lhs.text, rhs.text);
            if (primary != .eq) return (primary == .lt) != order.descending;
        }
        if (lhs.rank != rhs.rank) return lhs.rank > rhs.rank;
        const names = compare(lhs.name, rhs.name);
        if (names != .eq) return (names == .lt) != (order.column == .name and order.descending);
        return lhs.index < rhs.index;
    }

    fn rowBefore(_: void, lhs: Row, rhs: Row) bool {
        return before(.{ .rank = lhs.rank, .name = lhs.entry.pack.name }, .{ .rank = rhs.rank, .name = rhs.entry.pack.name }, .{});
    }
};

pub const Context = struct {
    io: Io,
    base: Bytes,
    preferences: profile.Data,
    active: []const Active,
    owner: ?Active,
    last: Bytes = "",
    foreign: Bytes = "",
    startup: bool = false,
    developer: bool = false,
    busy: bool = false,

    fn describe(self: Context, a: Allocator, kind: Kind, item: catalog.Entry, count: usize) !Row {
        const p = item.pack;
        var row = Row{ .key = p.path, .entry = item };
        const selected = self.owner;
        const state = if (selected) |inst| inst.state else null;
        const current = switch (kind) {
            .ghost => if (selected) |inst| inst.root else self.last,
            .shell => if (state) |s| s.shell else "",
            .balloon => if (state) |s| s.balloon else "",
            .calendar_skin => self.preferences.skin,
            .language => lang.currentDirectory(),
            else => "",
        };
        row.current = same(p.path, current);
        const used = protected(self.active, p.path);
        if (used and !row.current) try row.mark(a, .ex_active);
        if (kind == .plugin) {
            const settings = try live.pluginSettings(self.io, a, self.base, p.path);
            row.disabled = !settings.enabled;
            row.logging = settings.logging;
            try row.mark(a, if (row.disabled) .ex_disabled else .ex_enabled);
            if (row.logging) try row.mark(a, .ex_logging);
        }
        if (kind == .language) {
            for (lang.choices()) |choice| {
                const source = lang.choicePath(choice.code);
                if (!contains(p.path, source)) continue;
                row.locale = choice.code;
                row.current = std.meta.eql(choice.code, lang.currentCode());
                break;
            }
            if (row.locale == null) row.status = lang.text(.ex_language_pack);
        }
        if (row.current) try row.mark(a, .ex_active);
        if (same(p.path, self.preferences.ghost) or same(p.path, self.preferences.balloon)) try row.mark(a, .ex_default_mark);
        if (same(p.path, self.preferences.priority)) try row.mark(a, .ex_preferred);
        for (self.preferences.results) |item_result| {
            if (!same(item_result.path, p.path)) continue;
            row.rank = resultRank(item_result);
            row.result = switch (item_result.status) {
                .failed => try std.fmt.allocPrint(a, "{s}: {s}", .{ lang.text(.ex_failed), item_result.reason }),
                .updated, .checked => if (item_result.count == 0) lang.text(.ex_ready) else try std.fmt.allocPrint(a, "{s}: {d}", .{
                    lang.text(if (item_result.status == .checked) .ex_available else .ex_done), item_result.count,
                }),
            };
            break;
        }
        if (self.busy) return row;
        if (kind != .shell) row.allow(c.YEX_FAVORITE);
        if (kind == .ghost) row.allow(c.YEX_GHOST_OPTIONS);
        row.allow(c.YEX_FOLDER);
        if (webAddress(item.url)) row.allow(c.YEX_SITE);
        if (kind == .headline and webAddress(item.website)) row.allow(c.YEX_WEBSITE);
        if (item.readme.len != 0) row.allow(c.YEX_README);
        if (self.startup) {
            if (kind == .ghost) row.allow(c.YEX_PRIMARY);
            return row;
        }
        const locked = used or (kind == .plugin and !row.disabled) or
            ((kind == .language or kind == .calendar_skin) and row.current);
        if (!locked) {
            if (kind != .shell or (count > 1 and !std.ascii.eqlIgnoreCase(p.folder, "master"))) row.allow(c.YEX_TRASH);
            if (kind == .ghost or kind == .balloon or kind == .headline or kind == .plugin) row.allow(c.YEX_MOVE);
            if (webAddress(item.homeurl)) row.allow(c.YEX_UPDATE);
        }
        // Explorer prefers descript.txt. Only its resident owner can supply
        // a missing homeurl without loading another Ghost's code.
        if (webAddress(item.homeurl) or (kind == .ghost and item.homeurl.len == 0 and row.current and state != null))
            row.allow(c.YEX_CHECK);
        if (self.developer) {
            row.allow(c.YEX_MANIFESTS);
            row.allow(c.YEX_NAR);
            row.allow(c.YEX_BOTH);
            row.allow(c.YEX_ZIP);
        }
        switch (kind) {
            .ghost => {
                row.allow(c.YEX_SHELLS);
                row.allow(c.YEX_DEFAULT);
                row.allow(c.YEX_PRIORITY);
                row.allow(c.YEX_SHORTCUT);
                row.allow(c.YEX_STARTUP);
                if (!row.current and selected != null) {
                    row.allow(c.YEX_PRIMARY);
                    row.allow(c.YEX_CALL);
                }
            },
            .shell => if (self.foreign.len == 0 and state != null and !row.current) row.allow(c.YEX_PRIMARY),
            .balloon => {
                row.allow(c.YEX_DEFAULT);
                if (state != null and !row.current) row.allow(c.YEX_PRIMARY);
            },
            .language => if (row.locale != null and !row.current) row.allow(c.YEX_PRIMARY),
            .plugin => {
                row.allow(c.YEX_ENABLE);
                if (!row.disabled) {
                    if (selected != null) row.allow(c.YEX_PRIMARY);
                    if (self.developer) row.allow(c.YEX_LOGGING);
                }
            },
            .headline => if (selected != null) row.allow(c.YEX_PRIMARY),
            .calendar_plugin => {
                row.allow(c.YEX_PRIMARY);
                const cache = @import("calendar.zig").cachePath(self.io, a, self.base, p.path) catch |err| switch (err) {
                    error.OutOfMemory => return err,
                    else => return row,
                };
                if (Io.Dir.cwd().statFile(self.io, cache, .{ .follow_symlinks = false })) |stat| {
                    if (stat.kind == .file) row.allow(c.YEX_EXPORT);
                } else |_| {}
            },
            .calendar_skin => row.allow(c.YEX_PRIMARY),
            .dress => unreachable,
        }
        return row;
    }

    pub fn list(self: Context, a: Allocator, kind: Kind) ![]const Row {
        var rows: std.ArrayList(Row) = .empty;
        if (kind == .dress) {
            const inst = self.owner orelse return &.{};
            const state = inst.state orelse return &.{};
            for (state.dress) |part| {
                const scope = try std.fmt.allocPrint(a, "\\{d}", .{part.scope});
                try rows.append(a, .{
                    .entry = .{ .pack = .{ .name = part.name, .path = state.shell }, .group = scope },
                    .key = try std.fmt.allocPrint(a, "{s}\x01{d}:{d}", .{ state.shell, part.scope, part.id }),
                    .current = part.enabled,
                    .dress = part,
                    .revision = state.revision,
                    .status = lang.text(if (part.enabled) .ex_enabled else .ex_disabled),
                    .actions = if (self.busy) 0 else bit(c.YEX_PRIMARY) | bit(c.YEX_FAVORITE),
                });
            }
            return rows.items;
        }
        const root = if (self.foreign.len != 0) self.foreign else if (self.owner) |owner| owner.root else "";
        if (kind == .shell and root.len == 0) return &.{};
        const packages = try catalog.list(self.io, a, self.base, kind.package(), root);
        try rows.ensureTotalCapacity(a, packages.len);
        for (packages) |item| rows.appendAssumeCapacity(try self.describe(a, kind, item, packages.len));
        if (kind == .ghost) std.mem.sort(Row, rows.items, {}, GhostKey.rowBefore);
        if (kind == .language) for (lang.choices()) |*choice| {
            for (rows.items) |row| {
                if (row.locale != null and std.meta.eql(choice.code, row.locale.?)) break;
            } else {
                const current = std.meta.eql(choice.code, lang.currentCode());
                try rows.append(a, .{
                    .entry = .{ .pack = .{ .name = choice.name, .path = "" }, .group = choice.code.slice() },
                    .key = try std.mem.concat(a, u8, &.{ "lang:", choice.code.slice() }),
                    .current = current,
                    .status = if (current) lang.text(.ex_active) else "",
                    .locale = choice.code,
                    .actions = if (self.busy) 0 else if (current) bit(c.YEX_FAVORITE) else bit(c.YEX_PRIMARY) | bit(c.YEX_FAVORITE),
                });
            }
        };
        return rows.items;
    }
};

test "protection follows every resident, pending replacement and contained active package, not similarly named siblings" {
    const active = [_]Active{.{ .id = @splat(1), .name = "a", .root = "one/nested", .replacement = "pending", .state = .{ .shell = "one/nested/shell/master", .balloon = "balloon/b" } }};
    for ([_]Bytes{ "one", "one/nested", "one/nested/shell/master", "balloon/b", "pending" }) |path| {
        try testing.expect(protected(&active, path));
    }
    try testing.expect(!protected(&active, "one/nested/shell/other"));
    try testing.expect(!protected(&active, "balloon/b2"));
    try testing.expect(!protected(&active, "ballooner"));
}

test "package links cannot open local documents, credentials or injected commands" {
    for ([_]Bytes{ "file:///tmp/hello", "https://user:password@test.local", "tel:x", "http://example.org/\r\n", "javascript:alert(0)", "https://a\\b" }) |value| {
        try testing.expect(!webAddress(value));
    }
    try testing.expect(webAddress("https://example.org/some%20page"));
}
