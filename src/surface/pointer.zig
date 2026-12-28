//! Shell strings are borrowed. Only lists edited by a Ghost acquire an owned
//! overlay, and an empty tooltip masks the SHIORI fallback until Shell reload.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const eql = std.mem.eql;

pub const Shape = enum { arrow, cross, no, hand, grip, finger, wait, text, move, help };
pub const Kind = enum { text, mouseup, mousedown, mousehover, mousewheel, mouserightdown };
const Group = struct { scope: u32, kind: Kind };
const Field = enum { value, name, count };
const Row = struct { value: Bytes, owned_name: bool = false, owned_value: bool = false };
const List = std.array_hash_map.String(Row);
const Lists = std.AutoHashMapUnmanaged(Group, List);

fn trim(value: Bytes) Bytes {
    return std.mem.trim(u8, value, " \t");
}

fn number(value: Bytes) ?u32 {
    if (value.len == 0 or std.mem.findNone(u8, value, "0123456789") != null) return null;
    return std.fmt.parseUnsigned(u32, value, 10) catch null;
}

pub fn system(value: Bytes) ?Shape {
    const key = std.mem.cutPrefix(u8, value, "system:") orelse return null;
    return std.meta.stringToEnum(Shape, key);
}

fn validCursor(value: Bytes) bool {
    if (system(value) != null) return true;
    if (value.len > 4096 or !(std.ascii.endsWithIgnoreCase(value, ".cur") or std.ascii.endsWithIgnoreCase(value, ".ani"))) return false;
    if (value[0] == '/' or value[0] == '\\' or std.mem.findAny(u8, value, ":\x00\r\n") != null) return false;
    var parts = std.mem.tokenizeAny(u8, value, "/\\");
    while (parts.next()) |part| if (eql(u8, part, "..")) return false;
    return true;
}

const slots = [_]Shape{ .finger, .text, .wait, .arrow, .hand, .grip };
const keys = [_]Bytes{ "mousecursor", "mousecursor.text", "mousecursor.wait", "mousecursor.arrow", "mousecursor.hand", "mousecursor.grip" };
const Globals = [10]?Bytes;
fn global(key: Bytes) ?usize {
    const balloon = std.mem.cutPrefix(u8, key, "balloon.");
    for (keys, 0..) |field, i| if (eql(u8, balloon orelse key, field)) return if (balloon == null) i else if (i < 4) i + slots.len else null;
    return null;
}

pub const Defaults = [slots.len]?Bytes;

// Balloon's actionable role uses the finger setting but falls back to the OS
// arrow, unlike Shell's actionable role. An explicit system:finger still wins.
pub fn stock(speech: bool, role: Shape) Shape {
    return if (speech and role == .finger) .arrow else role;
}

pub const Sources = struct {
    balloon: ?Bytes = null,
    local: bool = false,
    ghost: ?Bytes,
    fallback: Shape,
};

pub fn descriptor(text: Bytes) Defaults {
    var result: Defaults = @splat(null);
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const name, const raw = std.mem.cutScalar(u8, line, ',') orelse continue;
        const key = trim(name);
        const value = trim(raw);
        if (!validCursor(value)) continue;
        for (keys, 0..) |field, i| {
            if (std.ascii.eqlIgnoreCase(field, key) or (i == 0 and std.ascii.eqlIgnoreCase(key, "cursor"))) result[i] = value;
        }
    }
    return result;
}

test "Balloon cursor aliases share one property without changing Shell defaults" {
    const a = std.testing.allocator;
    var state: State = .{};
    defer state.deinit(a);
    var buf: [32]u8 = undefined;
    try std.testing.expectEqualStrings("system:finger", state.read("mousecursor", &buf).?);
    try std.testing.expectEqualStrings("system:arrow", state.read("balloon.mousecursor", &buf).?);

    state.balloon(descriptor(
        \\mousecursor,old.cur
        \\Cursor,local.cur
        \\cursor.style,square
        \\mousecursor,..\external.cur
        \\mousecursor.text,input.ani
        \\mousecursor.wait,system:help
        \\mousecursor.arrow,C:\absolute.cur
    ));
    try std.testing.expectEqualStrings("local.cur", state.read("balloon.mousecursor", &buf).?);
    try std.testing.expectEqualStrings("input.ani", state.read("balloon.mousecursor.text", &buf).?);
    try std.testing.expectEqualStrings("system:help", state.read("balloon.mousecursor.wait", &buf).?);
    try std.testing.expectEqualStrings("system:arrow", state.read("balloon.mousecursor.arrow", &buf).?);
    try state.write(a, "balloon.mousecursor", "system:move");
    state.balloon(descriptor("cursor,old.cur\nmousecursor,new.cur"));
    try std.testing.expectEqualStrings("system:move", state.read("balloon.mousecursor", &buf).?);
    try state.write(a, "balloon.mousecursor", "");
    try std.testing.expectEqualStrings("new.cur", state.read("balloon.mousecursor", &buf).?);
    try std.testing.expectEqualStrings("system:text", state.read("balloon.mousecursor.text", &buf).?);
    try std.testing.expectEqualStrings("system:wait", state.read("balloon.mousecursor.wait", &buf).?);
}

pub const Metadata = struct {
    lists: Lists = .empty,
    defaults: [slots.len]?Bytes = @splat(null),
    rows: usize = 0,

    pub fn read(self: *Metadata, arena: Allocator, scope: u32, tips: bool, body: Bytes) !void {
        var lines = std.mem.tokenizeAny(u8, body, "\r\n");
        while (lines.next()) |line| {
            const key, const rest = std.mem.cutScalar(u8, trim(line), ',') orelse continue;
            if (std.mem.startsWith(u8, key, "//")) continue;
            var kind: Kind = .text;
            var name = trim(key);
            var value = trim(rest);
            if (!tips) {
                const pos = std.mem.findAny(u8, name, "0123456789") orelse continue;
                if (number(name[pos..]) == null) continue;
                kind = std.meta.stringToEnum(Kind, name[0..pos]) orelse continue;
                if (kind == .text) continue;
                const pair = std.mem.cutScalar(u8, rest, ',') orelse continue;
                name = trim(pair[0]);
                value = trim(pair[1]);
                if (!validCursor(value)) continue;
            }
            if (name.len == 0 or name.len > 4096 or value.len == 0 or value.len > 65536 or std.mem.findScalar(u8, value, 0) != null) continue;
            if (self.rows >= 65536) return error.SurfaceExpansionLimit;
            const entry = try self.lists.getOrPutValue(arena, .{ .scope = scope, .kind = kind }, .empty);
            try entry.value_ptr.put(arena, name, .{ .value = value });
            self.rows += 1;
        }
    }
};

const Selector = struct {
    group: Group,
    field: Field,
    name: ?Bytes = null,
    index: ?u32 = null,

    fn parse(key: Bytes) ?Selector {
        const tip = std.mem.cutPrefix(u8, key, "seriko.tooltip.scope(");
        const tail = tip orelse std.mem.cutPrefix(u8, key, "seriko.cursor.scope(") orelse return null;
        const id, const rest = std.mem.cut(u8, tail, ").") orelse return null;
        const pos = std.mem.find(u8, rest, "list") orelse return null;
        const kind = std.meta.stringToEnum(Kind, rest[0..pos]) orelse return null;
        if ((kind == .text) != (tip != null) or kind == .mouserightdown) return null;
        const group = Group{ .scope = number(id) orelse return null, .kind = kind };
        const part = rest[pos + 4 ..];
        if (eql(u8, part, ".count")) return .{ .group = group, .field = .count };
        const index = std.mem.cutPrefix(u8, part, ".index(");
        const target = index orelse std.mem.cutPrefix(u8, part, "(") orelse return null;
        const name, const field = std.mem.cut(u8, target, ").") orelse return null;
        if (name.len == 0) return null;
        var result = Selector{ .group = group, .field = if (eql(u8, field, "name")) .name else if (eql(u8, field, if (tip != null) "text" else "path")) .value else return null };
        if (index != null) result.index = number(name) orelse return null else result.name = name;
        return result;
    }

    fn resolve(self: Selector, list: *const List) ?Bytes {
        if (self.name) |name| return name;
        var n = self.index orelse return null;
        for (list.keys(), list.values()) |name, row| {
            if (row.value.len == 0) continue;
            if (n == 0) return name;
            n -= 1;
        }
        return null;
    }
};

pub const State = struct {
    base: *const Metadata = &.{},
    edits: Lists = .empty,
    changes: usize = 0,
    bytes: usize = 0,
    version: u64 = 0,
    defaults: Globals = @splat(null),
    overrides: Globals = @splat(null),

    pub fn deinit(self: *State, gpa: Allocator) void {
        var it = self.edits.valueIterator();
        while (it.next()) |items| {
            for (items.keys(), items.values()) |name, row| {
                if (row.owned_name) gpa.free(name);
                if (row.owned_value) gpa.free(row.value);
            }
            items.deinit(gpa);
        }
        self.edits.deinit(gpa);
        for (self.overrides) |value| if (value) |path| gpa.free(path);
        self.* = .{};
    }

    pub fn bind(self: *State, base: *const Metadata, ghost: [slots.len]?Bytes) void {
        self.base = base;
        for (base.defaults, ghost, 0..) |shell, fallback, i| self.defaults[i] = shell orelse fallback;
    }

    pub fn balloon(self: *State, values: [slots.len]?Bytes) void {
        @memcpy(self.defaults[slots.len..], values[0..4]);
        self.version +%= 1;
    }

    fn list(self: *const State, group: Group) *const List {
        return self.edits.getPtr(group) orelse self.base.lists.getPtr(group) orelse &List.empty;
    }

    pub fn lookup(self: *const State, scope: u32, kind: Kind, name: Bytes) ?Bytes {
        const row = self.list(.{ .scope = scope, .kind = kind }).get(name) orelse return null;
        return row.value;
    }

    fn sources(self: *const State, slot: usize) Sources {
        const speech = slot >= slots.len;
        const i = if (speech) slot - slots.len else slot;
        return .{
            .balloon = if (speech) self.overrides[slot] orelse self.defaults[slot] else null,
            // SET paths always follow Shell → ghost/master. Only the Balloon
            // descriptor can name resources relative to the Balloon folder.
            .local = speech and self.overrides[slot] == null,
            .ghost = self.overrides[i] orelse self.defaults[i],
            .fallback = stock(speech, slots[i]),
        };
    }

    pub fn cursor(self: *const State, speech: bool, shape: Shape) Sources {
        for (slots, 0..) |item, i| if (item == shape) return self.sources(if (speech and i < 4) slots.len + i else i);
        unreachable;
    }

    pub fn read(self: *const State, key: Bytes, buf: *[32]u8) ?Bytes {
        if (global(key)) |slot| {
            const paths = self.sources(slot);
            return paths.balloon orelse paths.ghost orelse switch (paths.fallback) {
                inline else => |shape| "system:" ++ @tagName(shape),
            };
        }
        const sel = Selector.parse(key) orelse return null;
        const items = self.list(sel.group);
        if (sel.field == .count) {
            var count: usize = 0;
            for (items.values()) |row| count += @intFromBool(row.value.len != 0);
            return std.fmt.bufPrint(buf, "{d}", .{count}) catch unreachable;
        }
        const name = sel.resolve(items) orelse return null;
        const row = items.get(name) orelse return null;
        if (row.value.len == 0) return null;
        return if (sel.field == .name) name else row.value;
    }

    pub fn write(self: *State, gpa: Allocator, key: Bytes, value: Bytes) !void {
        if (global(key)) |slot| {
            if (value.len != 0 and !validCursor(value)) return;
            if (eql(u8, self.overrides[slot] orelse "", value)) return;
            const next = if (value.len != 0) try gpa.dupe(u8, value) else null;
            if (self.overrides[slot]) |old| gpa.free(old);
            self.overrides[slot] = next;
            self.version +%= 1;
            return;
        }
        const sel = Selector.parse(key) orelse return;
        if (sel.field != .value or (sel.group.kind != .text and value.len != 0 and !validCursor(value))) return;
        const current = self.list(sel.group);
        const name = sel.resolve(current) orelse return;
        const old = current.get(name);
        if (old) |row| if (eql(u8, row.value, value)) return;
        if (old == null and (self.changes >= 4096 or (value.len == 0 and sel.group.kind != .text))) return;
        const old_bytes = if (old != null and old.?.owned_value) old.?.value.len else 0;
        const cost = self.bytes - old_bytes + value.len + (if (old == null) name.len else 0);
        if (cost > 4 << 20) return;
        const slot = try self.edits.getOrPut(gpa, sel.group);
        if (!slot.found_existing) {
            errdefer _ = self.edits.remove(sel.group);
            slot.value_ptr.* = try current.clone(gpa);
        }
        const copy = try gpa.dupe(u8, value);
        errdefer gpa.free(copy);
        if (old) |prev| {
            if (prev.owned_value) gpa.free(prev.value);
            const row = slot.value_ptr.getPtr(name).?;
            row.value = copy;
            row.owned_value = true;
        } else {
            const owned = try gpa.dupe(u8, name);
            errdefer gpa.free(owned);
            try slot.value_ptr.put(gpa, owned, .{ .value = copy, .owned_name = true, .owned_value = true });
            self.changes += 1;
        }
        self.bytes = cost;
        self.version +%= 1;
    }
};
