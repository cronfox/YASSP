const std = @import("std");
const t = @import("../live_types.zig");
const Bindings = @import("../surface/defaults.zig").Bindings;
const Dress = @import("../settings/personal.zig").Dress;
const samePath = @import("../library.zig").samePath;
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const eq = std.ascii.eqlIgnoreCase;

pub const Entry = struct { id: u32, name: Bytes, enabled: bool, thumbnail: Bytes = "" };

fn trim(s: Bytes) Bytes {
    return std.mem.trim(u8, s, " \t");
}

fn number(s: Bytes) ?u32 {
    for (s) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseUnsigned(u32, s, 10) catch null;
}

const scopeId = @import("../library/metadata.zig").scopeId;

const Part = struct {
    category: Bytes = "",
    name: Bytes = "",
    thumbnail: Bytes = "",
    multiple: bool = false,
    required: bool = false,
    extra: []const u32 = &.{},
    selected: bool = false,
    enabled: bool = false,
    previous: bool = false,

    fn options(self: *const Part) Bytes {
        if (self.multiple) return if (self.required) "multiple,mustselect" else "multiple";
        return if (self.required) "mustselect" else "";
    }
};

const MenuItem = struct {
    position: u32,
    id: ?u32,
    prefix: Bytes = "",

    fn before(_: void, left: MenuItem, right: MenuItem) bool {
        return left.position < right.position;
    }
};

// Use the renderer's descriptor parser and default resolver. The extra fields
// needed by the menu and SHIORI are not part of the static render model.
const Draft = struct {
    bindings: Bindings = .{},
    names: std.AutoHashMapUnmanaged(u32, Bytes) = .empty,
    menu: std.ArrayList(MenuItem) = .empty,

    fn read(self: *Draft, a: Allocator, scope: u32, key: Bytes, tag: Bytes, value: Bytes) !void {
        if (std.ascii.startsWithIgnoreCase(tag, "menuitem")) {
            const extended = std.ascii.startsWithIgnoreCase(tag, "menuitemex");
            const position = number(tag[if (extended) @as(usize, 10) else 8..]) orelse return;
            var fields = std.mem.splitScalar(u8, value, ',');
            const prefix = if (extended) trim(fields.next().?) else "";
            const id = trim(fields.next() orelse return);
            try self.menu.append(a, .{
                .position = position,
                .id = if (std.mem.eql(u8, id, "-")) null else number(id) orelse return,
                .prefix = prefix,
            });
            return;
        }
        try self.bindings.read(a, scope, key, value);
        if (!std.ascii.startsWithIgnoreCase(tag, "bindgroup")) return;
        const group, const property = std.mem.cutScalar(u8, tag, '.') orelse return;
        if (!eq(property, "name")) return;
        const id = number(group["bindgroup".len..]) orelse return;
        const category, const rest = std.mem.cutScalar(u8, value, ',') orelse return;
        var fields = std.mem.splitScalar(u8, rest, ',');
        if (trim(category).len != 0 and trim(fields.first()).len != 0) try self.names.put(a, id, rest);
    }

    fn compile(self: *Draft, a: Allocator, temp: Allocator) !Scope {
        var scope: Scope = .{};
        const groups = &self.bindings.groups;
        try scope.parts.ensureTotalCapacity(a, groups.count() + self.bindings.edges);
        for (groups.keys(), groups.values()) |id, *group| {
            var part: Part = .{ .extra = try a.dupe(u32, group.extra.items) };
            // Resolve roots separately: an addid layer must not become an
            // independent selection that survives removing its last parent.
            group.extra = .empty;
            if (group.category) |category| {
                const rules = self.bindings.categories.get(category).?;
                var fields = std.mem.splitScalar(u8, self.names.get(id).?, ',');
                part.category = try a.dupe(u8, category);
                part.name = try a.dupe(u8, trim(fields.first()));
                part.thumbnail = try a.dupe(u8, trim(fields.next() orelse ""));
                part.multiple = rules.multiple;
                part.required = rules.required;
                scope.named += 1;
            }
            scope.parts.putAssumeCapacityNoClobber(id, part);
        }
        for (scope.parts.values()) |*part| {
            for (part.extra) |id| _ = try scope.parts.getOrPutValue(a, id, .{});
        }
        const defaults = try self.bindings.select(temp, .{});
        for (defaults.binds) |id| scope.parts.getPtr(id).?.selected = true;
        scope.ids = try a.alloc(u32, scope.parts.count());
        scope.refresh();
        if (self.menu.items.len != 0) {
            std.mem.sortUnstable(MenuItem, self.menu.items, {}, MenuItem.before);
            const items = try a.alloc(MenuItem, self.menu.items.len);
            for (items, self.menu.items) |*dst, item| {
                dst.* = item;
                dst.prefix = try a.dupe(u8, item.prefix);
            }
            scope.menu = items;
        }
        return scope;
    }
};

const Mode = enum { off, on, toggle };

const Scope = struct {
    parts: std.array_hash_map.Auto(u32, Part) = .empty,
    named: usize = 0,
    menu: ?[]const MenuItem = null,
    ids: []u32 = &.{},
    active: usize = 0,
    inactive: usize = 0,

    fn refresh(self: *Scope) void {
        self.active = 0;
        for (self.parts.keys(), self.parts.values()) |id, *part| {
            part.previous = part.enabled;
            part.enabled = part.selected;
            if (part.enabled) {
                self.ids[self.active] = id;
                self.active += 1;
            }
        }
        // Queue each ID at most once, including shared or cyclic dependencies.
        const roots = self.active;
        var i: usize = 0;
        while (i < self.active) : (i += 1) {
            for (self.parts.getPtr(self.ids[i]).?.extra) |id| {
                const child = self.parts.getPtr(id).?;
                if (child.enabled) continue;
                child.enabled = true;
                self.ids[self.active] = id;
                self.active += 1;
            }
        }
        // The renderer re-applies exclusivity before expanding addid. Give
        // explicit choices priority over dependencies in the same category.
        std.mem.rotate(u32, self.ids[0..self.active], roots);
        self.inactive = self.active;
        for (self.parts.keys(), self.parts.values()) |id, *part| {
            if (part.name.len == 0 or part.enabled) continue;
            self.ids[self.inactive] = id;
            self.inactive += 1;
        }
    }

    fn choose(self: *Scope, target: *Part, mode: Mode) void {
        const on = switch (mode) {
            .on => true,
            .off => false,
            .toggle => !target.enabled,
        };
        if (target.selected == on) return;
        if ((on and !target.multiple) or (!on and target.required)) {
            var other = false;
            for (self.parts.values()) |*part| {
                if (part == target or !part.selected or !std.mem.eql(u8, part.category, target.category)) continue;
                other = true;
                if (on) part.selected = false;
            }
            if (!on and !other) return;
        }
        target.selected = on;
    }

    fn category(self: *Scope, name: Bytes, mode: Mode) void {
        var first: ?u32 = null;
        var selected: ?u32 = null;
        for (self.parts.keys(), self.parts.values()) |id, *part| {
            if (!std.mem.eql(u8, part.category, name)) continue;
            first = @min(first orelse id, id);
            if (part.selected) selected = @min(selected orelse id, id);
        }
        const fallback = selected orelse first orelse return;
        const on = mode == .on or (mode == .toggle and selected == null);
        for (self.parts.keys(), self.parts.values()) |id, *part| {
            if (!std.mem.eql(u8, part.category, name)) continue;
            part.selected = if (on) part.multiple or id == fallback else part.required and id == fallback;
        }
    }
};

/// One shell arena owns all descriptor data and scratch space for transitions.
pub const Wardrobe = struct {
    scopes: std.array_hash_map.Auto(u32, Scope) = .empty,
    last: ?u32 = null,
    user: ?*const Part = null,
    changes: usize = 0,

    pub fn init(a: Allocator, descriptor: Bytes) !Wardrobe {
        var scratch = std.heap.ArenaAllocator.init(a);
        defer scratch.deinit();
        const temp = scratch.allocator();
        var drafts: std.array_hash_map.Auto(u32, Draft) = .empty;
        var disabled = false;
        var lines = std.mem.tokenizeAny(u8, std.mem.cutPrefix(u8, descriptor, "\xef\xbb\xbf") orelse descriptor, "\r\n");
        while (lines.next()) |line| {
            const raw_key, const raw_value = std.mem.cutScalar(u8, line, ',') orelse continue;
            const key = trim(raw_key);
            const value = trim(raw_value);
            if (eq(key, "disable.bind") or eq(key, "don't need bind")) {
                disabled = eq(value, "1") or eq(value, "true");
                continue;
            }
            const prefix, const tag = std.mem.cutScalar(u8, key, '.') orelse continue;
            if (!std.ascii.startsWithIgnoreCase(tag, "bind") and !std.ascii.startsWithIgnoreCase(tag, "menuitem")) continue;
            const scope = scopeId(prefix) orelse continue;
            const draft = try drafts.getOrPutValue(temp, scope, .{});
            try draft.value_ptr.read(temp, scope, key, tag, value);
        }
        var w: Wardrobe = .{};
        if (!disabled) {
            for (drafts.keys(), drafts.values()) |id, *draft| {
                if (draft.bindings.groups.count() > 0) try w.scopes.put(a, id, try draft.compile(a, temp));
            }
        }
        return w;
    }

    /// Replay only explicit roots. Descriptor updates can reuse IDs, and an
    /// enabled addid dependency is not itself a choice. Expand it only once.
    pub fn restore(self: *Wardrobe, shell: Bytes, choices: []const Dress) void {
        var changed = false;
        // Only the last edit per ID is stored. In multiple+mustselect groups,
        // a removal can thus precede the only surviving replacement. Revisit
        // those removals once roots are known, without reordering exclusive picks.
        for ([_]bool{ false, true }) |removals| {
            var pending = false;
            for (choices) |choice| {
                if (!samePath(shell, choice.shell)) continue;
                const scope = self.scopes.getPtr(choice.scope) orelse continue;
                const part = scope.parts.getPtr(choice.id) orelse continue;
                if (part.name.len == 0 or !std.mem.eql(u8, part.category, choice.category) or !std.mem.eql(u8, part.name, choice.name)) continue;
                if (removals and !(part.multiple and part.required and !choice.selected)) continue;
                // Clearing an optional exclusive pick also removes the default
                // it replaced, even when the pick itself starts out unselected.
                if (choice.clear_category and !choice.selected and !part.multiple and !part.required) {
                    scope.category(part.category, .off);
                    changed = true;
                    continue;
                }
                if (part.selected == choice.selected) continue;
                scope.choose(part, if (choice.selected) .on else .off);
                if (part.selected == choice.selected) changed = true else if (part.multiple) pending = true;
            }
            if (!pending) break;
        }
        if (changed) for (self.scopes.values()) |*scope| scope.refresh();
    }

    /// True requests repaint, including for bind-noevent. Only notifications()
    /// decides whether to send events for this transition.
    pub fn change(self: *Wardrobe, c: t.Control) !bool {
        self.last = null;
        self.user = null;
        self.changes = 0;
        const scope = self.scopes.getPtr(c.scope) orelse return false;
        var silent = false;
        switch (c.kind) {
            .dress => {
                const part = scope.parts.getPtr(c.number) orelse return false;
                if (part.name.len == 0) return false;
                const before = part.selected;
                scope.choose(part, .toggle);
                // An explicit deselection may leave this layer visible via addid.
                if (part.selected != before) self.user = part;
            },
            .bind => {
                if (c.args.len < 2 or c.args.len > 4) return false;
                silent = eq(c.args[0], "bind-noevent");
                if (!silent and !eq(c.args[0], "bind")) return false;
                const category = trim(c.args[1]);
                if (category.len == 0) return false;
                const name = if (c.args.len > 2) trim(c.args[2]) else "";
                const value = if (c.args.len > 3) trim(c.args[3]) else "";
                const mode: Mode = if (value.len == 0 or eq(value, "2")) .toggle else if (eq(value, "1")) .on else if (eq(value, "0")) .off else return false;
                if (name.len == 0) {
                    scope.category(category, mode);
                } else {
                    for (scope.parts.values()) |*part| {
                        if (std.mem.eql(u8, part.category, category) and std.mem.eql(u8, part.name, name)) {
                            scope.choose(part, mode);
                            break;
                        }
                    } else return false;
                }
            },
            else => return false,
        }
        scope.refresh();
        for (scope.parts.values()) |*part| {
            if (part.enabled != part.previous and part.name.len != 0) self.changes += 1;
        }
        if (!silent and self.changes != 0) self.last = c.scope;
        return self.changes != 0;
    }

    pub fn hasGroup(self: *const Wardrobe, scope: u32, id: u32) bool {
        const groups = self.scopes.getPtr(scope) orelse return false;
        return groups.parts.contains(id);
    }

    pub fn apply(self: *const Wardrobe, a: Allocator, actor: *t.Actor) !void {
        const scope = self.scopes.getPtr(actor.scope) orelse {
            actor.binds = &.{};
            actor.unbinds = &.{};
            return;
        };
        const ids = try a.dupe(u32, scope.ids[0..scope.inactive]);
        actor.binds = ids[0..scope.active];
        actor.unbinds = ids[scope.active..];
    }

    pub fn entries(self: *const Wardrobe, a: Allocator, scope: u32) ![]const Entry {
        return self.menuEntries(a, scope, false);
    }

    pub fn menuEntries(self: *const Wardrobe, a: Allocator, scope: u32, automatic: bool) ![]const Entry {
        const s = self.scopes.getPtr(scope) orelse return &.{};
        if (if (automatic) null else s.menu) |menu| {
            var rows: std.ArrayList(Entry) = .empty;
            for (menu) |item| {
                const id = item.id orelse continue;
                const part = s.parts.getPtr(id) orelse continue;
                if (part.name.len == 0) continue;
                const label = if (item.prefix.len == 0) part.name else try std.fmt.allocPrint(a, "{s} / {s}", .{ item.prefix, part.name });
                try rows.append(a, .{ .id = id, .name = label, .enabled = part.enabled, .thumbnail = part.thumbnail });
            }
            return rows.items;
        }
        const rows = try a.alloc(Entry, s.named);
        var i: usize = 0;
        for (s.parts.keys(), s.parts.values()) |id, *part| {
            if (part.name.len == 0) continue;
            rows[i] = .{ .id = id, .name = part.name, .enabled = part.enabled, .thumbnail = part.thumbnail };
            i += 1;
        }
        return rows;
    }

    pub fn info(self: *const Wardrobe, a: Allocator, encoding: Bytes) !t.Event {
        const metadata = @import("../charset.zig").metadata;
        var count: usize = 0;
        for (self.scopes.values()) |*s| count += s.named;
        const refs = try a.alloc(?Bytes, count);
        var i: usize = 0;
        for (self.scopes.keys(), self.scopes.values()) |scope, *s| {
            for (s.parts.values()) |*part| {
                if (part.name.len == 0) continue;
                refs[i] = try std.fmt.allocPrint(a, "{d}\x01{s}\x01{s}\x01{s}\x01{d}\x01{s}", .{
                    scope, metadata(part.category, encoding), metadata(part.name, encoding), part.options(), @intFromBool(part.enabled), metadata(part.thumbnail, encoding),
                });
                i += 1;
            }
        }
        return .{ .id = "OnNotifyDressupInfo", .refs = refs, .notify = true };
    }

    fn delta(self: *const Wardrobe, a: Allocator, scope: u32, part: *const Part) !t.Event {
        const refs = try a.alloc(?Bytes, 5);
        refs[0..5].* = .{
            try std.fmt.allocPrint(a, "{d}", .{scope}), part.name,                                   if (part.enabled) "1" else "0",
            part.category,                              if (self.user != null) "user" else "script",
        };
        return .{ .id = "OnDressupChanged", .refs = refs };
    }

    pub fn notification(self: *const Wardrobe, a: Allocator, scope: u32) !t.Event {
        if (self.last != scope) return error.NoDressupChange;
        if (self.changes >= 100) return self.snapshot(a);
        var last: ?*const Part = null;
        for (self.scopes.getPtr(scope).?.parts.values()) |*part| {
            if (part.name.len == 0 or part.enabled == part.previous) continue;
            if (last == null or part.enabled or !last.?.enabled) last = part;
        }
        return self.delta(a, scope, last.?);
    }

    fn snapshot(self: *const Wardrobe, a: Allocator) !t.Event {
        var event = try self.info(a, "UTF-8");
        event.notify = false;
        return event;
    }

    /// SSP sends removals before additions, with GET only for the final
    /// delta, followed by a complete GET snapshot (alone for bulk changes).
    pub fn notifications(self: *const Wardrobe, a: Allocator, scope: u32) ![]const t.Event {
        if (self.last != scope) return &.{};
        const count = if (self.changes >= 100) 0 else self.changes;
        const events = try a.alloc(t.Event, count + 1);
        var i: usize = 0;
        if (count != 0) {
            for ([_]bool{ false, true }) |enabled| {
                for (self.scopes.getPtr(scope).?.parts.values()) |*part| {
                    if (part.name.len == 0 or part.enabled != enabled or part.enabled == part.previous) continue;
                    events[i] = try self.delta(a, scope, part);
                    i += 1;
                    events[i - 1].notify = i != count;
                }
            }
        }
        events[count] = try self.snapshot(a);
        return events;
    }
};

const testing = std.testing;

fn expectRef(event: t.Event, index: usize, expected: Bytes) !void {
    try testing.expect(index < event.refs.len);
    try testing.expect(event.refs[index] != null);
    try testing.expectEqualStrings(expected, event.refs[index].?);
}

test "wardrobe preserves exclusive required defaults, menu ordering and source of deltas" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const descriptor = try a.dupe(u8,
        \\sakura.bindgroup8.name,服,Blue,blue.png
        \\sakura.bindgroup2.name,服,Red
        \\sakura.bindoption.group,服,mustselect
        \\sakura.menuitem1,8
        \\sakura.menuitem0,2
        \\kero.bindgroup2.name,服,Red
    );
    var w = try Wardrobe.init(a, descriptor);
    @memset(descriptor, 0);
    const rows = try w.entries(a, 0);
    try testing.expectEqual(2, rows.len);
    try testing.expectEqual(@as(u32, 2), rows[0].id);
    try testing.expect(rows[0].enabled and !rows[1].enabled);
    try testing.expect(!(try w.change(.{ .kind = .dress, .number = 2 })));
    try testing.expect(try w.change(.{ .kind = .dress, .number = 8 }));
    var actor: t.Actor = .{};
    try w.apply(a, &actor);
    try testing.expectEqualSlices(u32, &.{8}, actor.binds);
    try testing.expectEqualSlices(u32, &.{2}, actor.unbinds);
    const partner = try w.entries(a, 1);
    try testing.expectEqual(1, partner.len);
    try testing.expect(!partner[0].enabled);
    const events = try w.notifications(a, 0);
    try testing.expectEqual(3, events.len);
    try testing.expect(events[0].notify and !events[1].notify and !events[2].notify);
    try expectRef(events[0], 1, "Red");
    try expectRef(events[0], 2, "0");
    const changed = try w.notification(a, 0);
    try testing.expectEqualStrings("OnDressupChanged", changed.id);
    for ([_]Bytes{ "0", "Blue", "1", "服", "user" }, 0..) |expected, i| {
        try expectRef(changed, i, expected);
        try expectRef(events[1], i, expected);
    }
    try testing.expectEqualStrings("OnNotifyDressupInfo", events[2].id);
    try expectRef(events[2], 0, "0\x01服\x01Blue\x01mustselect\x011\x01blue.png");
    try expectRef(events[2], 2, "1\x01服\x01Red\x01\x010\x01");
}

test "locale menu startup leaves unencodable dress fields empty without dropping a part" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const w = try Wardrobe.init(a,
        \\sakura.bindgroup1.name,Hat,汉,red.png
        \\sakura.bindgroup2.name,汉,Blue,汉.png
    );
    const event = try w.info(a, "Shift_JIS");
    try expectRef(event, 0, "0\x01Hat\x01\x01\x010\x01red.png");
    try expectRef(event, 1, "0\x01\x01Blue\x01\x010\x01");
}

test "wardrobe binds by scope and part, with category operations and silent changes" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var w = try Wardrobe.init(a,
        \\char12.bindgroup5.name,Pin,Silver
        \\char12.bindgroup5.default,true
        \\char12.bindgroup6.name,Pin,Gold
        \\char12.bindoption1.group,Pin,multiple + mustselect
        \\char12.bindgroup7.name,Hat,Gold
    );
    const start = try w.info(a, "UTF-8");
    try testing.expect(start.notify);
    try expectRef(start, 0, "12\x01Pin\x01Silver\x01multiple,mustselect\x011\x01");
    const enable: t.Control = .{ .kind = .bind, .scope = 12, .args = &.{ "bind", "Pin", "Gold", "1" } };
    try testing.expect(try w.change(enable));
    try expectRef(try w.notification(a, 12), 4, "script");
    try testing.expect(!(try w.change(enable)));
    try testing.expectEqual(0, (try w.notifications(a, 12)).len);
    var actor: t.Actor = .{ .scope = 12 };
    try w.apply(a, &actor);
    try testing.expectEqualSlices(u32, &.{ 5, 6 }, actor.binds);
    try testing.expect(try w.change(.{ .kind = .bind, .scope = 12, .args = &.{ "bind-noevent", "Pin", "Silver", "2" } }));
    try testing.expectEqual(0, (try w.notifications(a, 12)).len);
    try testing.expect(!(try w.change(.{ .kind = .bind, .scope = 12, .args = &.{ "bind", "Pin", "", "0" } })));
    try w.apply(a, &actor);
    try testing.expectEqualSlices(u32, &.{6}, actor.binds);
    try testing.expect(try w.change(.{ .kind = .bind, .scope = 12, .args = &.{ "bind", "Pin", "", "1" } }));
    try testing.expect(try w.change(.{ .kind = .bind, .scope = 12, .args = &.{ "bind", "Hat", "Gold" } }));
    try testing.expect(try w.change(.{ .kind = .bind, .scope = 12, .args = &.{ "bind", "Hat", "", "0" } }));
    try w.apply(a, &actor);
    try testing.expectEqualSlices(u32, &.{ 5, 6 }, actor.binds);
    try testing.expect(!(try w.change(.{ .kind = .bind, .scope = 12, .args = &.{ "bind", "Pin", "Gold", "3" } })));
    try testing.expect(!(try w.change(.{ .kind = .bind, .scope = 12, .args = &.{ "bind", "Pin", "missing" } })));
}

test "remembered roots honor scope, descriptor identity, exclusivity and mustselect before expanding addid" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var w = try Wardrobe.init(a,
        \\sakura.bindgroup4.name,Hat,Blue
        \\char12.bindgroup1.name,Hat,Red
        \\char12.bindgroup4.name,Hat,Blue
        \\char12.bindgroup4.addid,7
        \\char12.bindgroup7.name,Trim,Gold
        \\char12.bindgroup7.default,1
        \\char12.bindoption.group,Hat,mustselect
    );
    w.restore("Day", &.{
        .{ .shell = "Day", .scope = 12, .id = 1, .category = "Hat", .name = "Red", .selected = true },
        .{ .shell = "Day", .scope = 12, .id = 4, .category = "Hat", .name = "Blue", .selected = true },
        .{ .shell = "Day", .scope = 12, .id = 7, .category = "Trim", .name = "Gold", .selected = false },
        .{ .shell = "Night", .scope = 12, .id = 1, .category = "Hat", .name = "Red", .selected = true },
        .{ .shell = "Day", .scope = 12, .id = 1, .category = "Coat", .name = "Red", .selected = true },
        .{ .shell = "Day", .scope = 12, .id = 1, .category = "Hat", .name = "Old", .selected = true },
        .{ .shell = "Day", .scope = 12, .id = 8, .category = "Hat", .name = "Red", .selected = true },
    });
    var actor: t.Actor = .{};
    try w.apply(a, &actor);
    try testing.expectEqual(0, actor.binds.len);
    actor.scope = 12;
    try w.apply(a, &actor);
    try testing.expectEqualSlices(u32, &.{ 7, 4 }, actor.binds);
    try testing.expectEqual(0, (try w.notifications(a, 12)).len);
    try testing.expect(!(try w.change(.{ .kind = .dress, .scope = 12, .number = 4 })));
    try testing.expect(try w.change(.{ .kind = .dress, .scope = 12, .number = 1 }));
    try w.apply(a, &actor);
    try testing.expectEqualSlices(u32, &.{1}, actor.binds);
}

test "a saved category clear respects later choices and changed group rules" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var w = try Wardrobe.init(a,
        \\sakura.bindgroup1.name,Hat,Red
        \\sakura.bindgroup1.default,1
        \\sakura.bindgroup2.name,Hat,Blue
        \\sakura.bindgroup3.name,Hat,Green
        \\sakura.bindgroup3.addid,9
        \\sakura.bindgroup4.name,Pin,Red
        \\sakura.bindgroup5.name,Pin,Blue
        \\sakura.bindoption.group,Pin,mustselect
        \\sakura.bindgroup6.name,Coat,Red
        \\sakura.bindgroup6.default,1
        \\sakura.bindgroup7.name,Coat,Blue
        \\sakura.bindoption.group,Coat,multiple
    );
    w.restore("Day", &.{
        .{ .shell = "Day", .scope = 0, .id = 2, .category = "Hat", .name = "Blue", .selected = false, .clear_category = true },
        .{ .shell = "Day", .scope = 0, .id = 3, .category = "Hat", .name = "Green", .selected = true },
        .{ .shell = "Day", .scope = 0, .id = 1, .category = "Hat", .name = "Old", .selected = false, .clear_category = true },
        .{ .shell = "Day", .scope = 0, .id = 5, .category = "Pin", .name = "Blue", .selected = false, .clear_category = true },
        .{ .shell = "Day", .scope = 0, .id = 7, .category = "Coat", .name = "Blue", .selected = false, .clear_category = true },
    });
    var actor: t.Actor = .{};
    try w.apply(a, &actor);
    try testing.expectEqualSlices(u32, &.{ 9, 3, 4, 6 }, actor.binds);
}

test "a required multiple group can lose its default when the surviving choice was made later" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var w = try Wardrobe.init(a,
        \\sakura.bindgroup1.name,Pin,Red
        \\sakura.bindgroup2.name,Pin,Blue
        \\sakura.bindgroup3.name,Pin,Green
        \\sakura.bindoption.group,Pin,multiple + mustselect
    );
    // Blue on, Red off, Green on, Blue off: only the last edit per ID survives.
    w.restore("Day", &.{
        .{ .shell = "Day", .scope = 0, .id = 1, .category = "Pin", .name = "Red", .selected = false },
        .{ .shell = "Day", .scope = 0, .id = 3, .category = "Pin", .name = "Green", .selected = true },
        .{ .shell = "Day", .scope = 0, .id = 2, .category = "Pin", .name = "Blue", .selected = false },
    });
    var actor: t.Actor = .{};
    try w.apply(a, &actor);
    try testing.expectEqualSlices(u32, &.{3}, actor.binds);
}

test "wardrobe keeps unnamed defaults and cyclic addid until the last owner is removed" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var w = try Wardrobe.init(a,
        \\kero.bindgroup1.name,Hat,Cap
        \\kero.bindgroup1.default,1
        \\kero.bindgroup1.addid,10
        \\kero.bindgroup2.name,Coat,Tweed
        \\kero.bindgroup2.default,1
        \\kero.bindgroup2.addid,10
        \\kero.bindgroup10.addid,11
        \\kero.bindgroup11.addid,10,12
        \\kero.bindgroup20.default,1
    );
    var actor: t.Actor = .{ .scope = 1 };
    try testing.expect(try w.change(.{ .kind = .dress, .scope = 1, .number = 1 }));
    try w.apply(a, &actor);
    try testing.expectEqual(5, actor.binds.len);
    for ([_]u32{ 2, 10, 11, 12, 20 }) |id| try testing.expect(std.mem.findScalar(u32, actor.binds, id) != null);
    try testing.expect(try w.change(.{ .kind = .dress, .scope = 1, .number = 2 }));
    try w.apply(a, &actor);
    try testing.expectEqualSlices(u32, &.{20}, actor.binds);
    try testing.expectEqualSlices(u32, &.{ 1, 2 }, actor.unbinds);
    actor.scope = 0;
    try w.apply(a, &actor);
    try testing.expectEqual(0, actor.binds.len);
    try testing.expectEqual(0, actor.unbinds.len);
}

test "wardrobe sends only the complete snapshot when a category changes a hundred parts" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var descriptor: std.Io.Writer.Allocating = .init(a);
    try descriptor.writer.writeAll("sakura.bindoption.group,Pin,multiple\n");
    for (0..100) |i| try descriptor.writer.print("sakura.bindgroup{d}.name,Pin,P{d}\n", .{ i, i });
    var w = try Wardrobe.init(a, descriptor.written());
    try testing.expect(try w.change(.{ .kind = .bind, .args = &.{ "bind", "Pin", "", "1" } }));
    const events = try w.notifications(a, 0);
    try testing.expectEqual(1, events.len);
    try testing.expectEqualStrings("OnNotifyDressupInfo", events[0].id);
    try testing.expectEqual(100, events[0].refs.len);
    try expectRef(events[0], 99, "0\x01Pin\x01P99\x01multiple\x011\x01");
}
