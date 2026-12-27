//! Linux Wine Ghost workarounds. Require both the descriptor's Ghost name
//! and a known dictionary paragraph. Package paths and engine hashes can vary.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = mem.Allocator;
const Bytes = []const u8;
const taromati2 = @import("taromati2.zig");
const paragraph = @import("paragraph.zig");
pub const View = @import("view.zig");

const Entry = struct {
    uuids: []const *const [24]u8,
    rules: []const Rule,
};

const registry = std.StaticStringMap(Entry).initComptime(.{
    .{ "Taromati2", Entry{ .uuids = &taromati2.uuids, .rules = &.{taromati2.git_walk} } },
});

/// A UUID derived from name alone carries no extra evidence. A conflicting
/// metainfo identity, however, must never fall back to a same-named package.
fn select(name: Bytes, uuid: ?[24]u8) ?[]const Rule {
    const entry = registry.get(name) orelse return null;
    if (uuid) |id| {
        for (entry.uuids) |known| {
            if (mem.eql(u8, known, &id)) break;
        } else return null;
    }
    return entry.rules;
}

test "Wine patch requires the Ghost name even with a valid UUID and rejects a conflicting identity" {
    const official = "R5dVNluBvKjtQqjP0dAuoA==".*;
    try std.testing.expect(select("Taromati2", official) != null);
    try std.testing.expect(select("Taromati2", null) != null);
    try std.testing.expect(select("Taromati2", "dw5Lb6PCUNEAxzFUgwjPvQ==".*) == null);
    try std.testing.expect(select("橘花", official) == null);
    try std.testing.expect(select("taromati2", official) == null);
}

pub const Rule = struct {
    heading: Bytes,
    sha256: *const [64]u8,
    insert: *const fn (Allocator, Bytes, usize, usize) Allocator.Error!Bytes,

    pub fn find(rule: Rule, text: Bytes) paragraph.Error!?usize {
        return paragraph.find(text, rule.heading, rule.sha256);
    }
};

const Change = struct { path: Bytes, content: Bytes, heading: Bytes };

fn locate(io: Io, a: Allocator, master: Bytes, candidates: []const Rule) !?Change {
    const dir = try Dir.openDirAbsolute(io, master, .{ .follow_symlinks = false });
    defer dir.close(io);
    const dictionaries = dir.openDir(io, "dic", .{ .iterate = true, .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.SymLinkLoop => return null,
        else => return err,
    };
    defer dictionaries.close(io);
    var it = try dictionaries.walk(a);
    defer it.deinit();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    var found: ?Change = null;
    var files_left: usize = 4096;
    var bytes_left: usize = 32 * 1024 * 1024;
    while (try it.next(io)) |entry| {
        if (files_left == 0 or entry.depth() > 32) return null;
        files_left -= 1;
        if (entry.kind != .file or !std.ascii.endsWithIgnoreCase(entry.basename, ".dic")) continue;
        const file = try entry.dir.openFile(io, entry.basename, .{ .follow_symlinks = false });
        defer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file or stat.size > @min(bytes_left, 4 * 1024 * 1024)) return null;
        bytes_left -= @intCast(stat.size);
        try buf.resize(a, @intCast(stat.size));
        if (try file.readPositionalAll(io, buf.items, 0) != buf.items.len) return null;
        for (candidates) |rule| {
            const start = try rule.find(buf.items) orelse continue;
            if (found != null) return null;
            found = .{
                .path = try a.dupe(u8, entry.path),
                .content = try rule.insert(a, buf.items, start, mem.countScalar(u8, master, '/')),
                .heading = rule.heading,
            };
        }
    }
    return found;
}

pub fn prepare(io: Io, arena: Allocator, ghost: *const @import("../ghost.zig").Ghost) !?View {
    const rules = select(ghost.name, ghost.package_uuid) orelse return null;
    if (std.c.getenv("YASSP_DISABLE_GHOST_PATCHES")) |flag| {
        if (mem.eql(u8, mem.span(flag), "1")) return null;
    }
    if (!try @import("../wrapper.zig").needsWine(io, ghost.dll)) return null;
    return project(io, arena, ghost.root, ghost.master, ghost.dll, rules);
}

pub fn project(io: Io, arena: Allocator, root: Bytes, master: Bytes, dll: Bytes, candidates: []const Rule) !?View {
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    const a = tmp.allocator();
    const change = locate(io, a, master, candidates) catch |err| switch (err) {
        error.AmbiguousParagraph, error.ChangedParagraph => return null,
        error.AccessDenied, error.PermissionDenied, error.FileNotFound, error.NotDir, error.IsDir, error.SymLinkLoop => return null,
        else => return err,
    } orelse return null;
    const target = try a.print("{s}/dic/{s}", .{ mem.trimStart(u8, master[root.len..], "/"), change.path });
    const view = try View.create(io, arena, root, dll, target, change.content);
    std.log.info("Wine Ghost patch: {s}", .{mem.trimEnd(u8, change.heading, "{")});
    return view;
}

test {
    if (@import("builtin").os.tag == .linux) _ = @import("patch_test.zig");
}
