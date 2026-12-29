//! Build wire-ready lists only when the selected artwork changes. No pixels
//! are decoded, and sparse IDs cost space proportional to the number present.
const std = @import("std");
const t = @import("../live_types.zig");
const Shell = @import("model.zig").Shell;
const Loader = @import("../surface.zig").Loader;
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;

fn append(a: Allocator, out: *std.ArrayList(u8), id: u32) !void {
    if (out.items.len != 0) try out.append(a, ',');
    try out.print(a, "{d}", .{id});
}

pub fn shell(gpa: Allocator, arena: Allocator, definitions: *const Shell) !t.SurfaceLists {
    const ids = try gpa.alloc(u32, definitions.surfaces.count());
    defer gpa.free(ids);
    var keys = definitions.surfaces.keyIterator();
    for (ids) |*id| id.* = keys.next().?.*;
    std.mem.sortUnstable(u32, ids, {}, std.sort.asc(u32));
    var all: std.ArrayList(u8) = .empty;
    var n: usize = 0;
    for (ids) |id| {
        try append(arena, &all, id);
        if (definitions.surfaces.getPtr(id).?.defined) {
            ids[n] = id;
            n += 1;
        }
    }
    if (n == ids.len) return .{ .all = all.items, .defined = all.items };
    var defined: std.ArrayList(u8) = .empty;
    for (ids[0..n]) |id| try append(arena, &defined, id);
    return .{ .all = all.items, .defined = defined.items };
}

const number = @import("../balloon/names.zig").bodyNumber;

// Only body images have a character ID. balloonc*.png is an input box.
fn body(name: Bytes) ?u64 {
    if (!std.ascii.startsWithIgnoreCase(name, "balloon") or !std.ascii.endsWithIgnoreCase(name, ".png")) return null;
    const stem = name["balloon".len .. name.len - 4];
    if (stem.len < 2) return null;
    var digits = stem[1..];
    const scope: u32 = switch (std.ascii.toLower(stem[0])) {
        's' => 0,
        'k' => 1,
        'p' => blk: {
            const end = std.mem.findNone(u8, digits, "0123456789") orelse return null;
            if (!std.ascii.startsWithIgnoreCase(digits[end..], "def")) return null;
            const actor = number(digits[0..end]) orelse return null;
            if (actor < 2) return null;
            digits = digits[end + 3 ..];
            break :blk actor;
        },
        else => return null,
    };
    return (@as(u64, scope) << 32) | (number(digits) orelse return null);
}

pub fn balloon(io: std.Io, gpa: Allocator, path: Bytes) !Bytes {
    if (path.len == 0) return "";
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const temp = scratch.allocator();
    // UnsafeShellPath is specific to Windows reparse points.
    var loader = Loader.open(io, temp, path) catch |err| switch (@as(anyerror, err)) {
        error.FileNotFound, error.NotDir, error.AccessDenied, error.PermissionDenied, error.SymLinkLoop, error.UnsafeShellPath, error.TooManyShellFiles => return "",
        else => return err,
    };
    defer loader.close();
    var keys: std.ArrayList(u64) = .empty;
    for (loader.entries) |*entry| {
        const key = body(entry.name) orelse continue;
        if (try loader.regularImage(entry)) try keys.append(temp, key);
    }
    std.mem.sortUnstable(u64, keys.items, {}, std.sort.asc(u64));
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(gpa);
    var previous: ?u64 = null;
    for (keys.items) |key| {
        if (previous == key) continue;
        if (previous == null or previous.? >> 32 != key >> 32) {
            if (previous != null) try out.append(gpa, ' ');
            try out.print(gpa, "{d}:", .{key >> 32});
        } else try out.append(gpa, ',');
        try out.print(gpa, "{d}", .{@as(u32, @truncate(key))});
        previous = key;
    }
    return out.toOwnedSlice(gpa);
}
