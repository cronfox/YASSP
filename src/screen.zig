//! Desktop snapshots use the primary monitor's top left as the origin. Only
//! visible Shell rectangles cross the supervisor channel, never native IDs.
const std = @import("std");
const t = @import("live_types.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;

pub const max_displays = 32;

pub const Display = struct {
    id: usize,
    bounds: t.Area,
    work: t.Area,
    work_origin_known: bool = true,
    depth: i32,
    primary: bool,

    fn reference(self: Display, a: Allocator, extended: bool) !Bytes {
        const b = self.bounds;
        const w = if (self.work_origin_known) self.work else self.bounds;
        var text: std.ArrayList(u8) = .empty;
        try text.print(a, "{d},{d},{d},{d},{d},{d}", .{ b.x, b.y, right(b), bottom(b), self.depth, @intFromBool(self.primary) });
        if (extended) {
            if (w.x > b.x) {
                try text.print(a, ",left,{d}", .{w.x});
            } else if (w.y > b.y) {
                try text.print(a, ",top,{d}", .{w.y});
            } else if (right(w) < right(b)) {
                try text.print(a, ",right,{d}", .{right(w)});
            } else if (bottom(w) < bottom(b)) {
                try text.print(a, ",bottom,{d}", .{bottom(w)});
            } else try text.appendSlice(a, ",unknown,");
        }
        return text.items;
    }
};

pub const Window = struct {
    scope: u32,
    rect: t.Area,
    surface_base: ?t.Point = null,
    // A layer-shell work-area probe gives an extent, not an origin. Only
    // compare like coordinate spaces; never expose these as desktop pixels.
    relative_to: ?t.Area = null,
    clipped: bool = false,
    display: ?u8 = null,
};

pub fn right(r: t.Area) i64 {
    return @as(i64, r.x) + r.w;
}

pub fn bottom(r: t.Area) i64 {
    return @as(i64, r.y) + r.h;
}

fn overlaps(a: t.Area, b: t.Area) bool {
    return a.x < right(b) and b.x < right(a) and a.y < bottom(b) and b.y < bottom(a);
}

fn equal(comptime T: type, lhs: []const T, rhs: []const T) bool {
    if (lhs.len != rhs.len) return false;
    for (lhs, rhs) |l, r| if (!std.meta.eql(l, r)) return false;
    return true;
}

pub const Snapshot = struct {
    displays: []const Display = &.{},
    windows: []const Window = &.{},

    pub fn eql(self: Snapshot, other: Snapshot) bool {
        return equal(Display, self.displays, other.displays) and equal(Window, self.windows, other.windows);
    }

    pub fn copy(self: Snapshot, a: Allocator) !Snapshot {
        return .{ .displays = try a.dupe(Display, self.displays), .windows = try a.dupe(Window, self.windows) };
    }

    fn displayChange(self: Snapshot, other: Snapshot) bool {
        if (self.displays.len != other.displays.len) return true;
        for (self.displays, other.displays) |now, before| {
            if (!std.meta.eql(now.bounds, before.bounds) or now.depth != before.depth or now.primary != before.primary) return true;
            // Probe configuration can change visibility of the origin without
            // changing the taskbar fields exposed to SHIORI.
            if (!std.meta.eql(if (now.work_origin_known) now.work else now.bounds, if (before.work_origin_known) before.work else before.bounds)) return true;
        }
        return false;
    }

    fn primary(self: Snapshot) ?Display {
        for (self.displays) |display| if (display.primary) return display;
        return null;
    }
};

pub const Storage = struct {
    displays: [max_displays]Display = undefined,
    display_count: usize = 0,
    windows: [t.max_scopes]Window = undefined,
    window_count: usize = 0,

    pub fn view(self: *const Storage) Snapshot {
        return .{ .displays = self.displays[0..self.display_count], .windows = self.windows[0..self.window_count] };
    }

    pub fn store(self: *Storage, next: Snapshot) void {
        self.display_count = next.displays.len;
        @memcpy(self.displays[0..self.display_count], next.displays);
        self.window_count = next.windows.len;
        @memcpy(self.windows[0..self.window_count], next.windows);
    }

    pub fn addWindow(self: *Storage, window: Window, monitor: usize) void {
        const index: ?u8 = for (self.view().displays, 0..) |display, i| {
            if (display.id == monitor) break @intCast(i);
        } else null;
        // Win32 retains hidden HWNDs in creation order. Keep pair ordering
        // stable even if a lower-numbered scope is created later.
        var i = self.window_count;
        while (i > 0 and self.windows[i - 1].scope > window.scope) : (i -= 1) self.windows[i] = self.windows[i - 1];
        self.windows[i] = window;
        self.windows[i].display = index;
        self.window_count += 1;
    }
};

pub const Group = struct { id: Bytes = "", name: ?Bytes = null, windows: []const Window };

const MovementPeer = @import("window_move.zig").Peer;

/// Preserve controller order for duplicate Sakura names. A work-relative
/// layer surface can overlap its neighbors but is not a desktop move base.
pub fn movementPeers(arena: Allocator, groups: []const Group, self_id: Bytes) ![]const MovementPeer {
    var peers: std.ArrayList(MovementPeer) = .empty;
    for (groups) |group| {
        if (std.mem.eql(u8, group.id, self_id)) continue;
        const name = group.name orelse continue;
        var owned: ?Bytes = null;
        for (group.windows) |win| {
            if (win.relative_to != null) continue;
            if (owned == null) owned = try arena.dupe(u8, name);
            try peers.append(arena, .{
                .sakura = owned.?,
                .scope = win.scope,
                .reference = .{ .area = win.rect, .base = win.surface_base },
            });
        }
    }
    return peers.items;
}

fn appendId(a: Allocator, list: *std.ArrayList(u8), name: ?Bytes, id: u32, separator: u8) !void {
    // Up to 32 residents with 16 scopes each. Bound repeated package names
    // before expanding them into a potentially quadratic SHIORI reference.
    if (list.items.len + (if (name) |s| s.len else 0) + 12 > 1024 * 1024) return error.ScreenReferenceTooLong;
    if (list.items.len != 0) try list.append(a, separator);
    if (name) |s| try list.print(a, "{s}/", .{s});
    try list.print(a, "{d}", .{id});
}

pub fn collect(a: Allocator, groups: []const Group) !Relations {
    var overlap: std.ArrayList(u8) = .empty;
    var offscreen: std.ArrayList(u8) = .empty;
    for (groups, 0..) |group, i| {
        for (group.windows, 0..) |first, j| {
            if (first.clipped) try appendId(a, &offscreen, group.name, first.scope, 1);
            for (groups[i..], 0..) |peer, k| {
                for (peer.windows[if (k == 0) j + 1 else 0..]) |second| {
                    if (!overlaps(first.rect, second.rect) or !std.meta.eql(first.relative_to, second.relative_to)) continue;
                    try appendId(a, &overlap, group.name, first.scope, 1);
                    try appendId(a, &overlap, peer.name, second.scope, '-');
                }
            }
        }
    }
    return .{ .overlap = overlap.items, .offscreen = offscreen.items };
}

pub const Relations = struct {
    overlap: Bytes = "",
    offscreen: Bytes = "",

    pub fn deinit(self: Relations, gpa: Allocator) void {
        gpa.free(self.overlap);
        gpa.free(self.offscreen);
    }

    pub fn eql(self: Relations, next: Relations) bool {
        return std.mem.eql(u8, self.overlap, next.overlap) and std.mem.eql(u8, self.offscreen, next.offscreen);
    }

    pub fn copy(self: Relations, a: Allocator) !Relations {
        const overlap = try a.dupe(u8, self.overlap);
        errdefer a.free(overlap);
        return .{ .overlap = overlap, .offscreen = try a.dupe(u8, self.offscreen) };
    }

    pub fn update(self: *Relations, gpa: Allocator, a: Allocator, d: t.Dispatcher, next: Relations, global: bool) !void {
        inline for (.{ "overlap", "offscreen" }, .{ "Overlap", "Offscreen" }) |field, suffix| {
            const before = &@field(self, field);
            const after = @field(next, field);
            if (!std.mem.eql(u8, before.*, after)) {
                const saved = try gpa.dupe(u8, after);
                errdefer gpa.free(saved);
                _ = try d.send(a, .{ .id = if (global) "OnOther" ++ suffix else "On" ++ suffix, .refs = &.{ after, before.* } });
                gpa.free(before.*);
                before.* = saved;
            }
        }
    }
};

pub const State = struct {
    previous: Storage = .{},
    locations: [t.max_scopes]struct { scope: u32, display: Display } = undefined,
    count: usize = 0,
    local: Relations = .{},
    global: Relations = .{},

    pub fn deinit(self: *State, gpa: Allocator) void {
        self.local.deinit(gpa);
        self.global.deinit(gpa);
    }

    pub fn observe(self: *State, gpa: Allocator, a: Allocator, d: t.Dispatcher, next: Snapshot) !void {
        const old = self.previous.view();
        if (next.eql(old)) return;
        // Readback describes the applied desktop even if a Ghost rejects a
        // notification or its reply cannot be decoded.
        defer self.previous.store(next);
        if (next.primary()) |primary| {
            const before = old.primary();
            if (before == null or primary.depth != before.?.depth or primary.bounds.w != before.?.bounds.w or primary.bounds.h != before.?.bounds.h) {
                _ = try d.send(a, .{ .id = "OnDisplayChange", .notify = before == null, .refs = &.{
                    try a.print("{d}", .{primary.depth}), try a.print("{d}", .{primary.bounds.w}), try a.print("{d}", .{primary.bounds.h}),
                } });
            }
        }
        if (next.displays.len != 0 and next.displayChange(old)) {
            const initial = old.displays.len == 0;
            const refs = try a.alloc(?Bytes, next.displays.len + 1);
            refs[0] = if (initial) "init" else "update";
            for (refs[1..], next.displays) |*ref, output| ref.* = try output.reference(a, true);
            _ = try d.send(a, .{ .id = "OnDisplayChangeEx", .notify = initial, .refs = refs });
        }
        for (next.windows) |window| {
            const target = next.displays[window.display orelse continue];
            const index = for (self.locations[0..self.count], 0..) |location, i| {
                if (location.scope == window.scope) break i;
            } else self.count;
            const from = if (index < self.count) self.locations[index].display else null;
            if (from == null or from.?.id != target.id) {
                _ = try d.send(a, .{ .id = "OnDisplayHandover", .notify = from == null, .refs = &.{
                    if (from == null) "init" else "update",                  try a.print("{d}", .{window.scope}),
                    if (from) |prior| try prior.reference(a, false) else "", try target.reference(a, false),
                } });
            }
            // A temporarily hidden window keeps its monitor, but a retired
            // scope must not prevent a new sparse ID from being observed.
            const slot = if (index < self.locations.len) index else for (self.locations, 0..) |location, i| {
                for (next.windows) |visible| {
                    if (visible.scope == location.scope) break;
                } else break i;
            } else unreachable;
            self.locations[slot] = .{ .scope = window.scope, .display = target };
            self.count = @max(self.count, slot + 1);
        }
        if (!equal(Window, old.windows, next.windows)) {
            try self.local.update(gpa, a, d, try collect(a, &.{.{ .windows = next.windows }}), false);
        }
    }
};
