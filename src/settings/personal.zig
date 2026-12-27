//! Per-Ghost choices are distinct from defaults, scripts and launch flags.
const std = @import("std");
const t = @import("../live_types.zig");
const Bytes = t.Bytes;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const same = @import("../library.zig").samePath;
const Settings = @import("../settings.zig");
const testing = std.testing;

pub const Position = struct { scope: u32, anchor: ?t.Point = null, drag: ?t.Point = null };
pub const Dress = struct { shell: Bytes, scope: u32, id: u32, category: Bytes, name: Bytes, selected: bool, clear_category: bool = false };
pub const Personal = struct {
    revision: Settings.DisplayRevision = .{},
    shell: Bytes = "",
    balloon: Bytes = "",
    topmost: ?bool = null,
    shell_scale: ?u16 = null,
    balloon_scale: ?u16 = null,
    positions: []const Position = &.{},
    dress: []const Dress = &.{},
};

pub const Change = union(enum) {
    shell: Bytes,
    balloon: Bytes,
    topmost: bool,
    shell_scale: u16,
    balloon_scale: u16,
    position: Position, // null fields are unchanged
    reset_positions,
    dress: Dress, // explicit user choice, not dependencies
};

const file_name = ".yassp-ghosts.json";
const limit = 4 * 1024 * 1024;
const Record = struct { root: Bytes, choices: Personal };
const Revision = Settings.DisplayRevision;

test "per-Ghost choices survive restart without replacing defaults or other scopes" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(base);
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    for ([_]Change{
        .{ .shell = "shell/red" },
        .{ .balloon = "balloon/blue" },
        .{ .shell_scale = 125 },
        .{ .topmost = false },
        .{ .position = .{ .scope = 9, .anchor = .{ .x = -200, .y = 7 } } },
        .{ .position = .{ .scope = 9, .drag = .{ .x = 50, .y = 15 } } },
        .{ .position = .{ .scope = 1, .anchor = .{ .x = 40 } } },
    }) |edit| try remember(io, a, base, "one", edit, .{});
    try remember(io, a, base, "two", .{ .shell_scale = 75 }, .{});
    _ = memory.reset(.free_all);
    const data = try load(io, a, base, "one", .{});
    try testing.expectEqualStrings("shell/red", data.shell);
    try testing.expectEqualStrings("balloon/blue", data.balloon);
    try testing.expectEqual(125, data.shell_scale.?);
    try testing.expect(!data.topmost.?);
    try testing.expectEqual(-200, data.positions[0].anchor.?.x);
    try testing.expectEqual(15, data.positions[0].drag.?.y);
    try testing.expectEqual(40, data.positions[1].anchor.?.x);
    try testing.expectEqual(75, (try load(io, a, base, "two", .{})).shell_scale.?);
    try testing.expectEqual(null, (try load(io, a, base, "other", .{})).shell_scale);
    const change: Settings.Change = .{ .apply = .{ .music = true, .shell_scale = 110 } };
    const next = change.resolve(.{});
    // A failed global save leaves the previous defaults and overrides intact.
    try testing.expectEqual(75, (try load(io, a, base, "two", (try Settings.load(io, a, base)).display_revision)).shell_scale.?);
    try next.save(io, a, base);
    const revision = (try Settings.load(io, a, base)).display_revision;
    try testing.expectEqual(null, (try load(io, a, base, "two", revision)).shell_scale);
    try testing.expect(!current(.{ .shell_scale = 125 }, .{}, revision));
    try testing.expect(current(.{ .topmost = true }, .{}, revision));
    try remember(io, a, base, "one", .reset_positions, revision);
    const reset = try load(io, a, base, "one", revision);
    try testing.expectEqual(null, reset.shell_scale);
    try testing.expect(!reset.topmost.?);
    try testing.expectEqual(0, reset.positions.len);
}

test "a new dress choice replays last and another Shell with identical bind IDs stays independent" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    var choices: Personal = .{};
    const a = memory.allocator();
    for ([_]Bytes{ "red", "blue", "red", "red" }, [_]u32{ 3, 3, 4, 3 }) |shell, id| {
        try update(a, &choices, .{ .dress = .{ .shell = shell, .scope = 0, .id = id, .category = "hat", .name = "item", .selected = true } });
    }
    try testing.expectEqual(3, choices.dress.len);
    try testing.expectEqualStrings("blue", choices.dress[0].shell);
    try testing.expectEqual(4, choices.dress[1].id);
    try testing.expectEqual(3, choices.dress[2].id);
}

fn records(io: Io, a: Allocator, base: Bytes) ![]Record {
    const dir = try Io.Dir.openDirAbsolute(io, base, .{});
    defer dir.close(io);
    const stat = dir.statFile(io, file_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    if (stat.kind != .file or stat.size > limit) return error.InvalidGhostPreferences;
    const file = try dir.openFile(io, file_name, .{ .follow_symlinks = false });
    defer file.close(io);
    const bytes = try a.alloc(u8, @intCast(stat.size));
    const length = try file.readPositionalAll(io, bytes, 0);
    return std.json.parseFromSliceLeaky([]Record, a, bytes[0..length], .{ .ignore_unknown_fields = true });
}

fn save(io: Io, a: Allocator, base: Bytes, data: []const Record) !void {
    const bytes = try std.json.Stringify.valueAlloc(a, data, .{ .emit_null_optional_fields = false });
    if (bytes.len > limit) return error.FileTooBig;
    const dir = try Io.Dir.openDirAbsolute(io, base, .{});
    defer dir.close(io);
    var file = try dir.createFileAtomic(io, file_name, .{
        .replace = true,
        .permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file,
    });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

pub fn load(io: Io, a: Allocator, base: Bytes, root: Bytes, revision: Revision) !Personal {
    for (try records(io, a, base)) |record| {
        if (!same(record.root, root)) continue;
        var result = record.choices;
        inline for (comptime std.meta.fieldNames(Revision)) |field| {
            if (@field(result.revision, field) != @field(revision, field)) @field(result, field) = null;
        }
        inline for (.{ "shell_scale", "balloon_scale" }) |field| {
            if (@field(result, field)) |value| {
                const range = Settings.range(@field(Settings.Numeric, field));
                if (value < range.min or value > range.max) @field(result, field) = null;
            }
        }
        if (result.positions.len > t.max_scopes) result.positions = &.{};
        return result;
    }
    return .{};
}

fn update(a: Allocator, choices: *Personal, change: Change) !void {
    switch (change) {
        inline .shell, .balloon, .topmost, .shell_scale, .balloon_scale => |value, tag| @field(choices, @tagName(tag)) = value,
        .reset_positions => choices.positions = &.{},
        .position => |value| {
            const old = choices.positions;
            const idx = for (old, 0..) |part, i| {
                if (part.scope == value.scope) break i;
            } else old.len;
            if (idx >= t.max_scopes) return error.TooManyScopes;
            const positions = try a.alloc(Position, @max(idx + 1, old.len));
            @memcpy(positions[0..old.len], old);
            if (idx == old.len) positions[idx] = .{ .scope = value.scope };
            if (value.anchor) |point| positions[idx].anchor = point;
            if (value.drag) |point| positions[idx].drag = point;
            choices.positions = positions;
        },
        .dress => |value| {
            // Replaying in selection order preserves exclusive groups. Values
            // pulled in implicitly by addid are never recorded as user choices.
            var list: std.ArrayList(Dress) = .empty;
            for (choices.dress) |existing| {
                if (existing.scope == value.scope and existing.id == value.id and same(existing.shell, value.shell)) continue;
                try list.append(a, existing);
            }
            try list.append(a, value);
            choices.dress = list.items;
        },
    }
}

/// Calls are serialized with settings and Ghost switches by the supervisor.
/// The caller's arena lives only for this command, not the rest of the session.
pub fn remember(io: Io, a: Allocator, base: Bytes, root: Bytes, change: Change, revision: Revision) !void {
    var data = try records(io, a, base);
    const item = for (data) |*record| {
        if (same(record.root, root)) break record;
    } else blk: {
        const grown = try a.alloc(Record, data.len + 1);
        @memcpy(grown[0..data.len], data);
        const last = &grown[data.len];
        last.* = .{ .root = root, .choices = .{} };
        data = grown;
        break :blk last;
    };
    try update(a, &item.choices, change);
    switch (change) {
        inline .topmost, .shell_scale, .balloon_scale => |_, tag| @field(item.choices.revision, @tagName(tag)) = @field(revision, @tagName(tag)),
        else => {},
    }
    try save(io, a, base, data);
}

/// A group move changes the installed identity but not the user's choices.
/// Never reattach settings that once belonged to a reused destination.
pub fn moved(io: Io, a: Allocator, base: Bytes, source: Bytes, destination: Bytes, ghost: bool) !void {
    const data = try records(io, a, base);
    var changed = false;
    var count: usize = 0;
    for (data) |record| {
        var next = record;
        if (ghost) {
            if (same(record.root, destination)) {
                changed = true;
                continue;
            }
            if (same(record.root, source)) {
                changed = true;
                next.root = destination;
                next.choices.shell = try movedShell(a, source, destination, record.choices.shell);
                const choices = try a.dupe(Dress, record.choices.dress);
                for (choices) |*item| item.shell = try movedShell(a, source, destination, item.shell);
                next.choices.dress = choices;
            }
        } else if (same(record.choices.balloon, source)) {
            next.choices.balloon = destination;
            changed = true;
        } else if (same(record.choices.balloon, destination)) {
            next.choices.balloon = "";
            changed = true;
        }
        data[count] = next;
        count += 1;
    }
    if (changed) try save(io, a, base, data[0..count]);
}

fn movedShell(a: Allocator, source: Bytes, destination: Bytes, shell: Bytes) !Bytes {
    const parent = std.fs.path.dirname(shell) orelse return shell;
    if (!same(std.fs.path.dirname(parent) orelse return shell, source)) return shell;
    return std.fs.path.join(a, &.{ destination, std.fs.path.basename(parent), std.fs.path.basename(shell) });
}

test "moving a Ghost carries its per-Shell selections and forgets a previous occupant" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const from = try std.fs.path.join(a, &.{ base, "ghost", "one" });
    const to = try std.fs.path.join(a, &.{ base, "groups", "A", "ghost", "one" });
    const red = try std.fs.path.join(a, &.{ from, "shell", "red" });
    try remember(io, a, base, to, .{ .topmost = true }, .{});
    try remember(io, a, base, from, .{ .shell = red }, .{});
    try remember(io, a, base, from, .{ .dress = .{ .shell = red, .scope = 0, .id = 1, .category = "cap", .name = "red", .selected = true } }, .{});
    try moved(io, a, base, from, to, true);
    const saved = try load(io, a, base, to, .{});
    try testing.expectEqual(null, saved.topmost);
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ to, "shell", "red" }), saved.shell);
    try testing.expectEqualStrings(saved.shell, saved.dress[0].shell);
    try testing.expectEqualStrings("", (try load(io, a, base, from, .{})).shell);
}

pub fn current(change: Change, sent: Revision, now: Revision) bool {
    return switch (change) {
        inline .topmost, .shell_scale, .balloon_scale => |_, tag| @field(sent, @tagName(tag)) == @field(now, @tagName(tag)),
        else => true,
    };
}
