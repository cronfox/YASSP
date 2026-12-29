//! Linux Wine Ghost workarounds. Package paths and engine hashes can vary;
//! only a verified set of dictionary paragraphs can produce a load view.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = mem.Allocator;
const Bytes = []const u8;
const Catalog = @import("catalog.zig");
pub const View = @import("view.zig");

fn before(_: void, lhs: View.File, rhs: View.File) bool {
    return mem.lessThan(u8, lhs.path, rhs.path);
}

fn locate(io: Io, a: Allocator, root: Bytes, master: Bytes, rules: []const Catalog.Rule) !?[]const View.File {
    const dir = try Dir.openDirAbsolute(io, master, .{ .follow_symlinks = false });
    defer dir.close(io);
    const dictionaries = try dir.openDir(io, "dic", .{ .iterate = true, .follow_symlinks = false });
    defer dictionaries.close(io);
    var it = try dictionaries.walk(a);
    defer it.deinit();
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    const relative = mem.trimStart(u8, master[root.len..], "/");
    var seen: [Catalog.max_rules]bool = @splat(false);
    var edits: [Catalog.max_rules]Catalog.Edit = undefined;
    var files: std.ArrayList(View.File) = .empty;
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
        var count: usize = 0;
        for (rules, 0..) |rule, i| {
            const edit = try rule.match(a, buf.items) orelse continue;
            if (seen[i]) return null;
            seen[i] = true;
            edits[count] = edit;
            count += 1;
        }
        if (count == 0) continue;
        try files.append(a, .{
            .path = try Dir.path.join(a, &.{ relative, "dic", entry.path }),
            .content = try Catalog.apply(a, buf.items, edits[0..count]),
        });
    }
    // Finish the entire walk to catch duplicate definitions in later files.
    if (mem.findScalar(bool, seen[0..rules.len], false) != null) return null;
    mem.sort(View.File, files.items, {}, before);
    return files.items;
}

pub fn prepare(io: Io, arena: Allocator, exe: Bytes, ghost: *const @import("../ghost.zig").Ghost) !?View {
    if (std.c.getenv("YASSP_DISABLE_GHOST_PATCHES")) |flag| {
        if (mem.eql(u8, mem.span(flag), "1")) return null;
    }
    if (!try @import("../wrapper.zig").needsWine(io, ghost.dll)) return null;
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    const a = tmp.allocator();
    const path = if (std.c.getenv("YASSP_GHOST_PATCH_FILE")) |p|
        mem.span(p)
    else
        try Dir.path.join(a, &.{ Dir.path.dirname(exe) orelse return null, "data", "ghost_patch.txt" });
    const rules = (Catalog.load(io, a, path, ghost.name, ghost.package_uuid) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => {
            std.log.warn("Wine Ghost patches disabled: {t}", .{err});
            return null;
        },
    }) orelse return null;
    return project(io, arena, ghost.root, ghost.master, ghost.dll, rules);
}

pub fn project(io: Io, arena: Allocator, root: Bytes, master: Bytes, dll: Bytes, rules: []const Catalog.Rule) !?View {
    var tmp = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer tmp.deinit();
    const files = locate(io, tmp.allocator(), root, master, rules) catch |err| switch (err) {
        error.AmbiguousParagraph, error.ChangedParagraph, error.InvalidPatch => return null,
        error.AccessDenied, error.PermissionDenied, error.FileNotFound, error.NotDir, error.IsDir, error.SymLinkLoop => return null,
        else => return err,
    } orelse return null;
    const view = try View.create(io, arena, root, dll, files);
    for (rules) |rule| std.log.info("Wine Ghost patch: {s}", .{rule.function});
    return view;
}

test {
    if (@import("builtin").os.tag == .linux) _ = @import("patch_test.zig");
}
