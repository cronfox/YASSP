const std = @import("std");
const t = @import("../live_types.zig");
const samePath = @import("../library.zig").samePath;
const component = @import("../nar/types.zig").component;
const Bytes = t.Bytes;
const testing = std.testing;

const List = struct {
    kind: enum { name, path },
    items: std.mem.TokenIterator(u8, .scalar),

    fn next(self: *List) ?Bytes {
        while (self.items.next()) |raw| {
            const value = std.mem.trim(u8, raw, " \t");
            if (value.len != 0) return value;
        }
        return null;
    }
};

fn lists(balloon: t.Pack) [2]List {
    const data = balloon.metadata orelse &@import("../property_metadata.zig").Metadata{};
    return .{
        .{ .kind = .name, .items = std.mem.tokenizeScalar(u8, data.recommended_ghost orelse "", ',') },
        .{ .kind = .path, .items = std.mem.tokenizeScalar(u8, data.recommended_ghost_path orelse "", ',') },
    };
}

test "balloon recommendations: a name-derived ID is a selector, not an installation grant" {
    const ghost: t.Pack = .{ .name = "Test", .path = "/ghost/test" };
    const balloon: t.Pack = .{ .name = "Blue", .path = "/balloon/b", .metadata = &.{ .recommended_ghost = "DLxmEfVUC9CAmjiNyVphWw==" } };
    try testing.expect(matches(balloon, ghost));
    try testing.expect(exclusive(balloon, ghost, &.{}));
    const label = try labels(testing.allocator, balloon, &.{ghost});
    defer testing.allocator.free(label);
    try testing.expectEqualStrings("Test", label);
    var with_url = ghost;
    with_url.metadata = &.{ .package_uuid = "R5dVNluBvKjtQqjP0dAuoA==".* };
    try testing.expect(!matches(balloon, with_url));
}

fn uuidMatches(value: Bytes, ghost: t.Pack) bool {
    if (value.len != 24 or !std.mem.endsWith(u8, value, "==")) return false;
    // Installed package guards deliberately distinguish a real identity
    // from a name-only UUID. SSP selectors support both, without changing
    // any authorization state or treating a name match as proof of ownership.
    if (ghost.metadata) |data| if (data.package_uuid) |uuid| return std.mem.eql(u8, value, &uuid);
    const fallback = @import("../ghost_uuid.zig").compute(.{ .name = ghost.name, .uuid_base = "" }).?;
    return std.mem.eql(u8, value, &fallback);
}

// Compare whole components from the package folder back through any specified
// Ghost root or group. Descriptor paths never become filesystem requests.
fn pathMatches(value: Bytes, ghost: t.Pack) bool {
    const Path = std.fs.path.ComponentIterator(.windows, u8);
    var selector: Path = .init(value);
    if (selector.root() != null) return false;
    var installed: Path = .init(if (ghost.path.len != 0) ghost.path else ghost.folder);
    var actual = installed.last();
    var wanted = selector.last();
    var matched = false;
    while (wanted) |part| : (wanted = selector.previous()) {
        if (std.mem.eql(u8, part.name, ".")) continue;
        if (!component(part.name)) return false;
        if (!std.os.windows.eqlIgnoreCaseWtf8(part.name, (actual orelse return false).name)) return false;
        matched = true;
        actual = installed.previous();
    }
    return matched;
}

// Unspecified recommendations allow use, but do not establish ownership.
fn recommended(balloon: t.Pack, ghost: t.Pack) ?bool {
    var selectors = lists(balloon);
    var result: ?bool = null;
    for (&selectors) |*list| {
        while (list.next()) |value| {
            const hit = switch (list.kind) {
                .name => std.mem.eql(u8, value, ghost.name) or uuidMatches(value, ghost),
                .path => pathMatches(value, ghost),
            };
            if (hit) return true;
            result = false;
        }
    }
    return result;
}

/// A false result calls for a warning, not an automatic refusal.
pub fn matches(balloon: t.Pack, ghost: t.Pack) bool {
    return recommended(balloon, ghost) orelse true;
}

pub fn description(a: std.mem.Allocator, balloon: t.Pack, ghost: t.Pack, installed: []const t.Pack) !Bytes {
    const lang = @import("../i18n.zig");
    const list = try labels(a, balloon, installed);
    for ([_]Bytes{ balloon.name, balloon.path, ghost.name, list }) |line| {
        if (!@import("../nar/manifest.zig").displayable(line, false)) return error.InvalidDescriptor;
    }
    return a.print("Ghost: {s}\n{s}: {s}\n{s}\n\n{s}: {s}", .{
        ghost.name, lang.text(.menu_balloon), balloon.name, balloon.path, lang.text(.balloon_recommended_for), list,
    });
}

pub fn compatible(available: []const t.Pack, ghost: t.Pack, reserved: []const Bytes) t.Pack {
    outer: for (available) |pack| {
        for (reserved) |path| if (samePath(pack.path, path)) continue :outer;
        if (matches(pack, ghost)) return pack;
    }
    return .{ .name = "YASSP", .path = "" };
}

/// Caller owns the warning text. Preserve unresolved IDs and relative paths.
pub fn labels(a: std.mem.Allocator, balloon: t.Pack, ghosts: []const t.Pack) ![]const u8 {
    var text: std.ArrayList(u8) = .empty;
    errdefer text.deinit(a);
    var selectors = lists(balloon);
    for (&selectors) |*list| {
        while (list.next()) |value| {
            var label = value;
            if (list.kind == .name and value.len == 24) {
                for (ghosts) |ghost| {
                    if (uuidMatches(value, ghost)) {
                        label = ghost.name;
                        break;
                    }
                }
            }
            if (text.items.len != 0) try text.appendSlice(a, ", ");
            try text.appendSlice(a, label);
        }
    }
    return text.toOwnedSlice(a);
}

/// Supply the complete installed Ghost catalog, with or without the removed
/// package. A namesake or another installation of the same UUID is an owner.
pub fn exclusive(balloon: t.Pack, ghost: t.Pack, ghosts: []const t.Pack) bool {
    if (!(recommended(balloon, ghost) orelse false)) return false;
    for (ghosts) |other| {
        if (samePath(ghost.path, other.path)) continue;
        if (matches(balloon, other)) return false;
    }
    return true;
}

/// The second catalog is read after removal. A new installation occupying
/// the old path must also veto the offer, even if its display name changed.
pub fn associated(balloon: t.Pack, removed: []const t.Pack, remaining: []const t.Pack) bool {
    for (removed) |owner| {
        if (!exclusive(balloon, owner, remaining)) continue;
        for (remaining) |current| {
            if (samePath(current.path, owner.path)) return false;
        }
        return true;
    }
    return false;
}

test "balloon recommendations: absent and empty lists neither warn nor bind" {
    const ghost: t.Pack = .{ .name = "One", .path = "/ghost/one" };
    var balloon: t.Pack = .{ .name = "General", .path = "/balloon/general" };
    try testing.expect(matches(balloon, ghost));
    try testing.expect(!exclusive(balloon, ghost, &.{ghost}));
    balloon.metadata = &.{ .recommended_ghost = " ,\t,", .recommended_ghost_path = ", " };
    try testing.expect(matches(balloon, ghost));
    try testing.expect(!exclusive(balloon, ghost, &.{}));
    const text = try labels(testing.allocator, balloon, &.{ghost});
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("", text);
}

test "balloon recommendations: full title only, UUID is case sensitive and displayed by installed name" {
    const ghost: t.Pack = .{
        .name = "Emily/Phase4.5",
        .sakura = "Emily",
        .folder = "emily4",
        .path = "/ghost/emily4",
        .metadata = &.{ .package_uuid = "R5dVNluBvKjtQqjP0dAuoA==".* },
    };
    var balloon: t.Pack = .{ .name = "Paper", .path = "/balloon/paper" };
    balloon.metadata = &.{ .recommended_ghost = "Emily, emily4, r5dVNluBvKjtQqjP0dAuoA==" };
    try testing.expect(!matches(balloon, ghost));
    balloon.metadata = &.{ .recommended_ghost = "Other, Emily/Phase4.5\t" };
    try testing.expect(matches(balloon, ghost));
    balloon.metadata = &.{ .recommended_ghost = " 他 , ,R5dVNluBvKjtQqjP0dAuoA== , hSzfhPpfqXTMQSijWGoR7w==" };
    try testing.expect(matches(balloon, ghost));
    const twin: t.Pack = .{ .name = ghost.name, .path = "/ghost/twin" };
    try testing.expect(!matches(balloon, twin));
    const text = try labels(testing.allocator, balloon, &.{ twin, ghost });
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("他, Emily/Phase4.5, hSzfhPpfqXTMQSijWGoR7w==", text);
}

test "balloon recommendations: relative Windows paths keep component boundaries on either platform" {
    const ghost: t.Pack = .{ .name = "Summer", .path = "/base/Groups/Books/Ghost/ÉTÉ", .folder = "ÉTÉ" };
    var balloon: t.Pack = .{ .name = "Paper", .path = "/balloon/paper" };
    for ([_]t.Bytes{ "été", "other, .\\ghost\\été\\", "groups/BOOKS\\ghost/été" }) |value| {
        balloon.metadata = &.{ .recommended_ghost_path = value };
        try testing.expect(matches(balloon, ghost));
    }
    for ([_]t.Bytes{ "té", "Summer", "groups/Else/ghost/été", "../ghost/été", "/ghost/été", "C:\\ghost\\été", "C:été", "." }) |value| {
        balloon.metadata = &.{ .recommended_ghost_path = value };
        try testing.expect(!matches(balloon, ghost));
        try testing.expect(!exclusive(balloon, ghost, &.{ghost}));
    }
    const win: t.Pack = .{ .name = "Summer", .path = "D:\\Base\\GHOST\\ÉTÉ" };
    balloon.metadata = &.{ .recommended_ghost_path = "ghost/été" };
    try testing.expect(matches(balloon, win));
}

test "balloon recommendations: removal respects all installed owners across names and paths" {
    const removed: t.Pack = .{ .name = "One", .path = "/ghost/one" };
    const twin: t.Pack = .{ .name = "One", .path = "/groups/other/ghost/one" };
    const other: t.Pack = .{ .name = "Two", .path = "/ghost/next" };
    const balloon: t.Pack = .{
        .name = "Paper",
        .path = "/balloon/paper",
        .metadata = &.{ .recommended_ghost = "One", .recommended_ghost_path = "Ghost\\Next" },
    };
    try testing.expect(matches(balloon, other));
    try testing.expect(!exclusive(balloon, removed, &.{ removed, twin }));
    try testing.expect(!exclusive(balloon, removed, &.{other}));
    try testing.expect(!exclusive(balloon, other, &.{ other, removed }));
    try testing.expect(exclusive(balloon, removed, &.{removed}));
    try testing.expect(exclusive(balloon, other, &.{}));
    try testing.expect(associated(balloon, &.{ removed, other }, &.{}));
    try testing.expect(!associated(balloon, &.{removed}, &.{.{ .name = "Replacement", .path = removed.path }}));
    try testing.expect(!associated(balloon, &.{removed}, &.{twin}));
    const general = t.Pack{ .name = "General", .path = "/balloon/general" };
    try testing.expectEqualStrings("General", compatible(&.{ balloon, general }, .{ .name = "Third", .path = "/ghost/three" }, &.{}).name);
    try testing.expectEqualStrings("", compatible(&.{balloon}, .{ .name = "Third", .path = "/ghost/three" }, &.{}).path);
    const text = try labels(testing.allocator, balloon, &.{removed});
    defer testing.allocator.free(text);
    try testing.expectEqualStrings("One, Ghost\\Next", text);
}
