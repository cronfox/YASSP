//! Inspect descriptors and installation terms in a private, already extracted NAR tree.
const std = @import("std");
const n = @import("types.zig");
const charset = @import("../charset.zig");
const fold = @import("../filename.zig").fold;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = n.Bytes;
const path = std.fs.path;
const eql = std.ascii.eqlIgnoreCase;
const testing = std.testing;

const max_objects = 128;
const max_packages_deep = 8;
const max_terms = 512 * 1024;
const Fields = std.StringHashMapUnmanaged(Bytes);
const dir_options: Io.Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };

fn component(value: Bytes) !Bytes {
    return if (n.component(value)) value else error.UnsafePath;
}

// Inputs have already passed charset.text or component. Neither terminal
// controls nor direction overrides may obscure the origin of a condition.
pub fn displayable(value: Bytes, multiline: bool) bool {
    const view = std.unicode.Utf8View.init(value) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |c| switch (c) {
        '\t', '\r', '\n', 0x2028, 0x2029 => if (!multiline) return false,
        0...8, 11, 12, 14...31, 0x7f...0x9f, 0x61c, 0x200e, 0x200f, 0x202a...0x202e, 0x2066...0x206f => return false,
        else => {},
    };
    return true;
}

fn validateText(value: Bytes) !void {
    if (value.len == 0 or value.len > 4096 or !displayable(value, false)) return error.InvalidInstallTxt;
}

fn textValue(a: Allocator, value: Bytes) !Bytes {
    try validateText(value);
    return a.dupe(u8, value);
}

fn product(value: Bytes) !n.Kind {
    inline for (std.meta.tags(n.Kind)) |kind| if (eql(value, kind.name())) return kind;
    if (eql(value, "calendar")) return .calendar_skin;
    return error.UnknownInstallType;
}

// Resolve one component at a time. Preserve the actual spelling for both
// opening it and excluding precisely the same subtree from its parent.
fn lookup(io: Io, scratch: Allocator, dir: Io.Dir, name: Bytes, kind: Io.File.Kind) !?Bytes {
    var key_buf: [255]u16 = undefined;
    const key = try fold(name, &key_buf);
    var found: ?Bytes = null;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        var buf: [255]u16 = undefined;
        const candidate = fold(entry.name, &buf) catch continue;
        if (!std.mem.eql(u16, candidate, key)) continue;
        if (found != null) return error.InvalidPackage;
        const stat = try dir.statFile(io, entry.name, .{ .follow_symlinks = false });
        if (stat.kind == .sym_link) return error.UnsafePath;
        if (stat.kind != kind) return error.InvalidPackage;
        found = try scratch.dupe(u8, entry.name);
    }
    return found;
}

fn readText(io: Io, scratch: Allocator, dir: Io.Dir, actual: Bytes, limit: usize, comptime kind: enum { install, descriptor, terms }) !Bytes {
    const invalid = if (kind == .install) error.InvalidInstallTxt else error.InvalidPackage;
    const file = try dir.openFile(io, actual, .{ .follow_symlinks = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.nlink != 1) return error.UnsafePath;
    if (stat.size > limit) return error.PackageTooLarge;
    const raw = try scratch.alloc(u8, @intCast(stat.size));
    if (try file.readPositionalAll(io, raw, 0) != raw.len) return invalid;
    const decode = if (kind == .descriptor) charset.text else charset.strictText;
    const text = decode(scratch, raw) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return invalid,
    };
    // A legacy declaration must not reinterpret UTF-8 marked with a BOM.
    const bom = "\u{feff}";
    if (std.mem.startsWith(u8, raw, bom) and !std.mem.eql(u8, raw[bom.len..], text)) return invalid;
    return text;
}

fn definition(io: Io, scratch: Allocator, dir: Io.Dir, comptime manifest: bool) !Fields {
    const filename = if (manifest) "install.txt" else "descript.txt";
    const invalid = if (manifest) error.InvalidInstallTxt else error.InvalidPackage;
    const actual = try lookup(io, scratch, dir, filename, .file) orelse
        return if (manifest) error.MissingInstallTxt else error.InvalidPackage;
    const text = try readText(io, scratch, dir, actual, if (manifest) 256 * 1024 else 4 * 1024 * 1024, if (manifest) .install else .descriptor);
    if (std.mem.findScalar(u8, text, 0) != null) return invalid;
    var fields: Fields = .empty;
    var lines = std.mem.tokenizeAny(u8, text, "\r\n");
    while (lines.next()) |line| {
        const key, const data = std.mem.cutScalar(u8, line, ',') orelse continue;
        const field = std.mem.trim(u8, key, " \t");
        const value = std.mem.trim(u8, data, " \t");
        if (!manifest and !eql(field, "name") and !eql(field, "type")) continue;
        if (field.len == 0 or field.len > 80 or std.mem.startsWith(u8, field, "//")) continue;
        if (fields.count() >= 1024) return error.PackageTooLarge;
        const entry = try fields.getOrPut(scratch, try std.ascii.allocLowerString(scratch, field));
        if (manifest and entry.found_existing) return invalid;
        entry.value_ptr.* = value;
    }
    return fields;
}

fn firstBalloon(fields: Fields) ?Bytes {
    return fields.get("balloon.directory") orelse fields.get("balloon0.directory");
}

/// The bundled source has moved away by launch time. Only read the installed
/// manifest's destination, never a path selected by its source.directory.
pub fn preferredBalloon(io: Io, a: Allocator, root: Bytes) !?Bytes {
    const dir = try Io.Dir.openDirAbsolute(io, root, dir_options);
    defer dir.close(io);
    var scratch = std.heap.ArenaAllocator.init(a);
    defer scratch.deinit();
    const fields = definition(io, scratch.allocator(), dir, true) catch |err| switch (err) {
        error.MissingInstallTxt => return null,
        else => return err,
    };
    const value = firstBalloon(fields) orelse return null;
    return try a.dupe(u8, try component(value));
}

fn masks(a: Allocator, value: ?Bytes) ![]const Bytes {
    const names = value orelse return &.{};
    if (names.len == 0) return &.{};
    var result: std.ArrayList(Bytes) = .empty;
    var parts = std.mem.splitScalar(u8, names, ':');
    while (parts.next()) |part| {
        if (result.items.len == 256) return error.PackageTooLarge;
        try result.append(a, try a.dupe(u8, try component(std.mem.trim(u8, part, " \t"))));
    }
    return result.items;
}

fn validateRelative(selector: Bytes) !void {
    var parts = std.mem.splitAny(u8, selector, "/\\");
    var depth: usize = 0;
    while (parts.next()) |part| {
        depth += 1;
        if (depth > 32) return error.PackageTooLarge;
        _ = try component(part);
    }
}

fn installDirectory(a: Allocator, kind: n.Kind, value: ?Bytes) !Bytes {
    if (kind != .supplement) return a.dupe(u8, try component(value orelse return error.InvalidInstallTxt));
    // The mount lives in the receiving Ghost, not the staged supplement.
    const mount = value orelse return "";
    try validateRelative(mount);
    const normalized = try a.dupe(u8, mount);
    std.mem.replaceScalar(u8, normalized, '\\', '/');
    return normalized;
}

const Subtree = struct {
    dir: Io.Dir,
    relative: Bytes,

    fn open(io: Io, scratch: Allocator, parent: Io.Dir, selector: Bytes) !Subtree {
        var dir: ?Io.Dir = null;
        errdefer if (dir) |opened| opened.close(io);
        var relative: std.ArrayList(u8) = .empty;
        try validateRelative(selector);
        var parts = std.mem.splitAny(u8, selector, "/\\");
        while (parts.next()) |part| {
            const current = dir orelse parent;
            const name = try lookup(io, scratch, current, part, .directory) orelse return error.InvalidPackage;
            const next = try current.openDir(io, name, dir_options);
            if (dir) |old| old.close(io);
            dir = next;
            if (relative.items.len != 0) try relative.append(scratch, '/');
            try relative.appendSlice(scratch, name);
        }
        return .{ .dir = dir.?, .relative = relative.items };
    }
};

fn includes(ancestor: Bytes, descendant: Bytes) bool {
    return std.mem.startsWith(u8, descendant, ancestor) and
        (descendant.len == ancestor.len or descendant[ancestor.len] == '/');
}

// A supplement has no descriptor of its own. At least one file must remain
// after the install manifest and separately installed companions are removed.
fn hasOverlay(io: Io, a: Allocator, dir: Io.Dir, excluded: []const Bytes, relative: *std.ArrayList(u8), depth: usize) anyerror!bool {
    if (depth > 64) return error.PackageTooLarge;
    const start = relative.items.len;
    var it = dir.iterate();
    outer: while (try it.next(io)) |entry| {
        if (depth == 0 and eql(entry.name, "install.txt")) continue;
        _ = try component(entry.name);
        defer relative.shrinkRetainingCapacity(start);
        if (start != 0) try relative.append(a, '/');
        try relative.appendSlice(a, entry.name);
        for (excluded) |name| if (std.mem.eql(u8, name, relative.items)) continue :outer;
        switch ((try dir.statFile(io, entry.name, .{ .follow_symlinks = false })).kind) {
            .file => return true,
            .directory => {
                const sub = try dir.openDir(io, entry.name, dir_options);
                defer sub.close(io);
                if (try hasOverlay(io, a, sub, excluded, relative, depth + 1)) return true;
            },
            else => return error.UnsafePath,
        }
    }
    return false;
}

fn descriptor(io: Io, gpa: Allocator, a: Allocator, dir: Io.Dir, kind: n.Kind, companion: bool) !Bytes {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const master = if (kind == .ghost) try Subtree.open(io, scratch.allocator(), dir, "ghost/master") else null;
    defer if (master) |m| m.dir.close(io);
    const fields = try definition(io, scratch.allocator(), if (master) |m| m.dir else dir, false);
    if (fields.get("type")) |decl| {
        const actual: n.Kind = if (eql(decl, "rss"))
            .headline
        else if (eql(decl, "calendar.skin"))
            .calendar_skin
        else if (eql(decl, "calendar.plugin"))
            .calendar_plugin
        else
            product(decl) catch return error.InvalidPackage;
        if (actual != kind) return error.InvalidPackage;
    }
    const name = fields.get("name") orelse return error.InvalidPackage;
    if (name.len == 0) return error.InvalidPackage;
    return if (companion) textValue(a, name) else "";
}

fn less(_: void, lhs: Bytes, rhs: Bytes) bool {
    return std.mem.lessThan(u8, lhs, rhs);
}

fn children(io: Io, scratch: Allocator, dir: Io.Dir) ![]const Bytes {
    var names: std.ArrayList(Bytes) = .empty;
    var it = dir.iterate();
    while (try it.next(io)) |entry| {
        const kind = if (entry.kind == .unknown)
            (try dir.statFile(io, entry.name, .{ .follow_symlinks = false })).kind
        else
            entry.kind;
        if (kind == .file) continue;
        if (kind != .directory) return error.UnsafePath;
        if (names.items.len == max_objects) return error.PackageTooLarge;
        try names.append(scratch, try scratch.dupe(u8, try component(entry.name)));
    }
    std.mem.sort(Bytes, names.items, {}, less);
    return names.items;
}

fn termsBody(text: Bytes) Bytes {
    const end = std.mem.findAny(u8, text, "\r\n") orelse text.len;
    const key, _ = std.mem.cutScalar(u8, text[0..end], ',') orelse return text;
    if (!eql(std.mem.trim(u8, key, " \t"), "charset")) return text;
    if (end == text.len) return "";
    const newline: usize = if (std.mem.startsWith(u8, text[end..], "\r\n")) 2 else 1;
    return text[end + newline ..];
}

/// Read one complete agreement. Running Ghosts use only terms.txt;
/// installation separately assembles its own list of package agreements.
pub fn readTermsFile(io: Io, scratch: Allocator, dir: Io.Dir, filename: Bytes) !?Bytes {
    const actual = try lookup(io, scratch, dir, filename, .file) orelse return null;
    const body = termsBody(try readText(io, scratch, dir, actual, max_terms, .terms));
    if (std.mem.trim(u8, body, " \t\r\n").len == 0) return null;
    if (!displayable(body, true)) return error.InvalidPackage;
    return body;
}

const Builder = struct {
    io: Io,
    gpa: Allocator,
    a: Allocator,
    items: std.ArrayList(n.Item) = .empty,
    manifests: usize = 0,
    bootghost: ?Bytes = null,
    terms: std.ArrayList(u8) = .empty,

    fn collectTerms(self: *Builder, dir: Io.Dir, kind: Bytes, name: Bytes) !void {
        for ([_]Bytes{ "terms.txt", "terms.md" }) |filename| {
            var arena = std.heap.ArenaAllocator.init(self.gpa);
            defer arena.deinit();
            const scratch = arena.allocator();
            const body = try readTermsFile(self.io, scratch, dir, filename) orelse continue;

            // Include the normalized byte count so a heading inside a file
            // cannot encode the same agreement as two separate products.
            const len = std.mem.replacementSize(u8, body, "\r\n", "\n");
            var buf: [96]u8 = undefined;
            const separator: Bytes = if (self.terms.items.len == 0) "" else "\n\n";
            const heading = try std.fmt.bufPrint(&buf, "{s}[{s} / {s} / {d} B] ", .{ separator, kind, filename, len });
            const added = heading.len + name.len + 1 + len;
            if (added > max_terms - self.terms.items.len) return error.PackageTooLarge;
            try self.terms.ensureUnusedCapacity(self.a, added);
            self.terms.appendSliceAssumeCapacity(heading);
            self.terms.appendSliceAssumeCapacity(name);
            self.terms.appendAssumeCapacity('\n');
            const out = self.terms.addManyAsSliceAssumeCapacity(len);
            _ = std.mem.replace(u8, body, "\r\n", "\n", out);
            std.mem.replaceScalar(u8, out, '\r', '\n');
        }
    }

    fn append(self: *Builder, item: n.Item) !void {
        if (self.items.items.len == max_objects) return error.PackageTooLarge;
        try self.items.append(self.a, item);
    }

    fn companions(self: *Builder, scratch: Allocator, dir: Io.Dir, source: Bytes, fields: Fields) ![]const Bytes {
        const types = [_]struct { Bytes, n.Kind }{
            .{ "balloon", .balloon },             .{ "headline", .headline },               .{ "plugin", .plugin },
            .{ "calendar.skin", .calendar_skin }, .{ "calendar.plugin", .calendar_plugin },
        };
        var exclusions: std.ArrayList(Bytes) = .empty;
        for (types) |entry| {
            // The unnumbered companion and #0 are independent. A gap ends
            // the numbered series, even if a later number is present.
            var index: usize = 0;
            while (true) : (index += 1) {
                var prefix_buf: [32]u8 = undefined;
                const prefix = if (index == 0) entry[0] else try std.fmt.bufPrint(&prefix_buf, "{s}{d}", .{ entry[0], index - 1 });
                var buf: [64]u8 = undefined;
                const dest = fields.get(try std.fmt.bufPrint(&buf, "{s}.directory", .{prefix})) orelse {
                    if (index == 0) continue;
                    break;
                };
                _ = try component(dest);
                const selector = fields.get(try std.fmt.bufPrint(&buf, "{s}.source.directory", .{prefix})) orelse dest;
                const child = try Subtree.open(self.io, scratch, dir, selector);
                defer child.dir.close(self.io);
                for (exclusions.items) |other| {
                    if (includes(other, child.relative) or includes(child.relative, other)) return error.InvalidPackage;
                }
                const relative = try self.a.dupe(u8, child.relative);
                try exclusions.append(self.a, relative);
                const full = try path.join(self.a, &.{ source, relative });
                if (path.sep != '/') std.mem.replaceScalar(u8, full, '/', path.sep);
                const name = try descriptor(self.io, self.gpa, self.a, child.dir, entry[1], true);
                try self.collectTerms(child.dir, entry[1].name(), name);
                try self.append(.{
                    .kind = entry[1],
                    .name = name,
                    .directory = try self.a.dupe(u8, dest),
                    .source = full,
                    .companion = true,
                    .refresh = eql(fields.get(try std.fmt.bufPrint(&buf, "{s}.refresh", .{prefix})) orelse "", "1"),
                    .masks = try masks(self.a, fields.get(try std.fmt.bufPrint(&buf, "{s}.refreshundeletemask", .{prefix}))),
                });
            }
        }
        return exclusions.items;
    }

    fn visit(self: *Builder, source: Bytes, depth: usize, allow_wrapper: bool) anyerror!void {
        if (depth > max_packages_deep or self.manifests == max_objects) return error.PackageTooLarge;
        const dir = try Io.Dir.openDirAbsolute(self.io, source, dir_options);
        defer dir.close(self.io);
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const scratch = arena.allocator();
        const fields = definition(self.io, scratch, dir, true) catch |err| {
            if (err != error.MissingInstallTxt or !allow_wrapper) return err;
            var wrapper: ?Bytes = null;
            for (try children(self.io, scratch, dir)) |folder| {
                if (eql(folder, ".nar_icon")) continue;
                if (wrapper != null) return error.MissingInstallTxt;
                wrapper = folder;
            }
            const folder = wrapper orelse return error.MissingInstallTxt;
            try validateText(folder);
            try self.collectTerms(dir, "NAR", folder);
            return self.visit(try path.join(self.a, &.{ source, folder }), depth, false);
        };
        self.manifests += 1;
        const name = fields.get("name") orelse return error.InvalidInstallTxt;
        try validateText(name);
        const kind_name = fields.get("type") orelse return error.InvalidInstallTxt;
        if (eql(kind_name, "package")) {
            try self.collectTerms(dir, "package", name);
            if (fields.get("directory")) |value| _ = try component(value);
            if (depth == 0) {
                if (fields.get("bootghost")) |value| self.bootghost = try self.a.dupe(u8, try component(value));
            }
            const start = self.items.items.len;
            const excluded = try self.companions(scratch, dir, source, fields);
            outer: for (try children(self.io, scratch, dir)) |child| {
                for (excluded) |relative| if (includes(child, relative)) continue :outer;
                try self.visit(try path.join(self.a, &.{ source, child }), depth + 1, false);
            }
            if (start == self.items.items.len) return error.InvalidPackage;
            return;
        }

        const kind = try product(kind_name);
        try self.collectTerms(dir, kind.name(), name);
        const directory = try installDirectory(self.a, kind, fields.get("directory"));
        if (kind != .supplement) _ = try descriptor(self.io, self.gpa, self.a, dir, kind, false);
        const primary = self.items.items.len;
        try self.append(.{
            .kind = kind,
            .name = try self.a.dupe(u8, name),
            .directory = directory,
            .source = source,
            .accept = if (fields.get("accept")) |v| try textValue(self.a, v) else null,
            .refresh = eql(fields.get("refresh") orelse "", "1"),
            .masks = try masks(self.a, fields.get("refreshundeletemask")),
        });
        const excluded = try self.companions(scratch, dir, source, fields);
        const item = &self.items.items[primary];
        item.exclude = excluded;
        if (kind == .supplement) {
            var relative: std.ArrayList(u8) = .empty;
            if (!try hasOverlay(self.io, scratch, dir, excluded, &relative, 0)) return error.InvalidPackage;
        }
        if (kind == .ghost) {
            for (excluded) |relative| {
                if (eql(relative, "ghost") or eql(relative, "ghost/master")) return error.InvalidPackage;
            }
        }
        if (kind == .ghost or kind == .shell) {
            if (firstBalloon(fields) != null) item.balloon = self.items.items[primary + 1].directory;
        }
    }
};

pub fn plan(io: Io, gpa: Allocator, a: Allocator, dir: Bytes) !n.Plan {
    if (!path.isAbsolute(dir)) return error.UnsafePath;
    var builder: Builder = .{ .io = io, .gpa = gpa, .a = a };
    try builder.visit(try a.dupe(u8, dir), 0, true);
    return .{ .items = builder.items.items, .bootghost = builder.bootghost, .terms = builder.terms.items };
}

fn put(dir: Io.Dir, file: Bytes, content: Bytes) !void {
    if (path.dirname(file)) |parent| try dir.createDirPath(testing.io, parent);
    try dir.writeFile(testing.io, .{ .sub_path = file, .data = content });
}

// Descriptor from tests/engines/minato/master; planning must not look for a DLL.
const minato =
    \\charset,UTF-8
    \\type,ghost
    \\name,YASSP Minato
    \\sakura.name,Kitsune
    \\kero.name,Rabbit
    \\shiori,minato.dll
;

test "NAR manifest unwraps a Ghost and separates nested, numbered companions in SSP order" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try put(tmp.dir, "Template/INSTALL.TXT", "\u{feff}CHARSET,utf8\r\n" ++
        \\Name, 湊,Minato
        \\TYPE , Ghost
        \\directory,Minato
        \\refresh,1
        \\refreshundeletemask,save.dat: settings.txt
        \\balloon1.directory,Night
        \\balloon0.directory,Day
        \\Balloon0.Source.Directory,extra\daytime
        \\balloon0.refresh,1
        \\balloon0.refreshundeletemask,style.ini
        \\balloon.directory,Classic
        \\balloon3.directory,AfterGap
        \\plugin0.directory,Clock
    );
    try put(tmp.dir, ".nar_icon/common.ico", "archive icon");
    try put(tmp.dir, "Template/Ghost/Master/DESCRIPT.TXT", minato);
    try put(tmp.dir, "Template/Classic/descript.txt", "name,Classic Balloon");
    try put(tmp.dir, "Template/Classic/install.txt", "not the controlling manifest");
    try put(tmp.dir, "Template/Extra/Daytime/descript.txt", "type,balloon\nname,Sun");
    try put(tmp.dir, "Template/Night/descript.txt", "name,Moon");
    try put(tmp.dir, "Template/Clock/descript.txt", "type,plugin\nname,Timekeeper");
    const items = (try plan(io, testing.allocator, a, root)).items;
    try testing.expectEqual(5, items.len);
    const ghost = items[0];
    try testing.expectEqual(n.Kind.ghost, ghost.kind);
    try testing.expectEqualStrings("湊,Minato", ghost.name);
    try testing.expectEqualStrings(try path.join(a, &.{ root, "Template" }), ghost.source);
    try testing.expect(ghost.refresh and !ghost.companion);
    try testing.expectEqualStrings("settings.txt", ghost.masks[1]);
    try testing.expectEqualStrings("Classic", ghost.balloon.?);
    try testing.expectEqualStrings("Classic", (try preferredBalloon(io, a, ghost.source)).?);
    try testing.expectEqualStrings("Classic Balloon", items[1].name);
    try testing.expectEqualStrings("Extra/Daytime", ghost.exclude[1]);
    try testing.expectEqualStrings(try path.join(a, &.{ ghost.source, "Extra", "Daytime" }), items[2].source);
    try testing.expectEqualStrings("Day", items[2].directory);
    try testing.expect(items[2].refresh and items[2].companion);
    try testing.expectEqualStrings("style.ini", items[2].masks[0]);
    try testing.expectEqualStrings("Moon", items[3].name);
    try testing.expect(!items[3].refresh);
    try testing.expectEqual(n.Kind.plugin, items[4].kind);
}

test "NAR manifest flattens sorted packages, reads each child's encoding and retains bootghost" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try put(tmp.dir, "install.txt", "type,package\nname,Box\nbootghost,Minato");
    try put(tmp.dir, "Z/install.txt", "type,package\nname,Extras");
    try put(tmp.dir, "Z/patch/install.txt", "type,supplement\nname,Patch\naccept,Kitsune");
    try put(tmp.dir, "Z/patch/ghost/master/dic.txt", "data");
    try put(tmp.dir, "A/Install.txt", "type,ghost\nname,Minato\ndirectory,Minato");
    try put(tmp.dir, "A/ghost/master/descript.txt", minato);
    try put(tmp.dir, "B/install.txt", "charset,Shift_JIS\rname,\x82\xa0\rtype,shell\raccept,\x82\xa2\rdirectory,extra\rballoon0.directory,Blue");
    try put(tmp.dir, "B/descript.txt", "name,\x82\xa0");
    try put(tmp.dir, "B/Blue/descript.txt", "name,Blue");
    const result = try plan(io, testing.allocator, a, root);
    try testing.expectEqualStrings("Minato", result.bootghost.?);
    try testing.expectEqual(4, result.items.len);
    try testing.expectEqual(n.Kind.ghost, result.items[0].kind);
    const shell = result.items[1];
    try testing.expectEqualStrings("あ", shell.name);
    try testing.expectEqualStrings("い", shell.accept.?);
    try testing.expect(!shell.companion);
    try testing.expectEqualStrings("Blue", shell.balloon.?);
    try testing.expectEqualStrings("Blue", (try preferredBalloon(io, a, shell.source)).?);
    try testing.expectEqual(n.Kind.balloon, result.items[2].kind);
    try testing.expectEqual(n.Kind.supplement, result.items[3].kind);
    try testing.expectEqualStrings("Kitsune", result.items[3].accept.?);
}

test "NAR manifest selects the full_data_pack wrapper beside .nar_icon and preserves its supplement mount" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try put(tmp.dir, ".nar_icon/common.ico", "archive icon");
    try put(tmp.dir, "full_data_pack/dic.txt", "data");
    const manifest = "full_data_pack/install.txt";
    const header = "\u{feff}charset,UTF-8\r\nname,Full data\r\ntype,supplement\r\naccept,橘花\r\ndirectory,";
    try put(tmp.dir, manifest, header ++ "ghost/master\r\n");
    const item = (try plan(io, testing.allocator, a, root)).items[0];
    try testing.expectEqual(n.Kind.supplement, item.kind);
    try testing.expectEqualStrings("橘花", item.accept.?);
    try testing.expectEqualStrings("ghost/master", item.directory);
    try testing.expectEqualStrings(try path.join(a, &.{ root, "full_data_pack" }), item.source);
    try put(tmp.dir, manifest, header ++ "Ghost\\Master/辞書");
    try testing.expectEqualStrings("Ghost/Master/辞書", (try plan(io, testing.allocator, a, root)).items[0].directory);
    try put(tmp.dir, "Taromati2/install.txt", "name,Taromati2\ntype,ghost\ndirectory,Taromati2");
    try put(tmp.dir, "Taromati2/ghost/master/descript.txt", "name,Taromati2");
    try testing.expectError(error.MissingInstallTxt, plan(io, testing.allocator, a, root));
}

test "NAR manifest rejects unsafe supplement mounts and multi-component product directories" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try put(tmp.dir, "dic.txt", "data");
    for ([_]Bytes{ "", "/ghost", "\\ghost", "x:/ghost", "C:ghost", "ghost/file:stream", "ghost/../master", "ghost\\.\\master", "a//b", "a/\\b", "a/", "ghost/con.txt" }) |mount| {
        try put(tmp.dir, "install.txt", try std.mem.concat(a, u8, &.{ "name,Extra\ntype,supplement\ndirectory,", mount }));
        try testing.expectError(error.UnsafePath, plan(io, testing.allocator, a, root));
    }
    try put(tmp.dir, "install.txt", "name,Main\ntype,ghost\ndirectory,ghost/master");
    try testing.expectError(error.UnsafePath, plan(io, testing.allocator, a, root));
    const eight = "a/b/c/d/e/f/g/h/";
    try put(tmp.dir, "install.txt", "name,Extra\ntype,supplement\ndirectory," ++ eight ++ eight ++ eight ++ eight ++ "y");
    try testing.expectError(error.PackageTooLarge, plan(io, testing.allocator, a, root));
}

test "NAR manifest recognizes SSP calendar aliases, headline and language products" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try testing.expectEqual(null, try preferredBalloon(io, a, root));
    try put(tmp.dir, "install.txt",
        \\type,language
        \\name,Translation
        \\directory,lang
        \\calendar.skin.directory,Paper
        \\calendar.plugin0.directory,Dates
        \\headline.directory,News
    );
    try put(tmp.dir, "descript.txt", "name,English");
    try put(tmp.dir, "Paper/descript.txt", "type,calendar\nname,Paper");
    try put(tmp.dir, "Dates/descript.txt", "type,calendar plugin\nname,Calendar");
    try put(tmp.dir, "News/descript.txt", "name,Headlines");
    const items = (try plan(io, testing.allocator, a, root)).items;
    try testing.expectEqual(4, items.len);
    try testing.expectEqual(n.Kind.language, items[0].kind);
    try testing.expectEqual(n.Kind.headline, items[1].kind);
    try testing.expectEqual(n.Kind.calendar_skin, items[2].kind);
    try testing.expectEqual(n.Kind.calendar_plugin, items[3].kind);
}

test "NAR manifest recognizes RSS as a standalone or bundled headline descriptor, not an install type" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try put(tmp.dir, "install.txt", "type,headline\nname,News\ndirectory,news\nheadline0.directory,Sports");
    try put(tmp.dir, "descript.txt", "type,rss\nname,News\nurl,https://example.org/\nfeed,https://example.org/news.xml");
    try put(tmp.dir, "Sports/descript.txt", "type,RSS\nname,Fixtures\nurl,https://example.org/\nfeed,https://example.org/sports.xml");
    const items = (try plan(io, testing.allocator, a, root)).items;
    try testing.expectEqual(n.Kind.headline, items[0].kind);
    try testing.expectEqual(n.Kind.headline, items[1].kind);
    try testing.expect(items[1].companion);
    try testing.expectEqualStrings("Fixtures", items[1].name);
    try put(tmp.dir, "install.txt", "type,rss\nname,News\ndirectory,news");
    try testing.expectError(error.UnknownInstallType, plan(io, testing.allocator, a, root));
    try put(tmp.dir, "install.txt", "type,plugin\nname,News\ndirectory,news");
    try testing.expectError(error.InvalidPackage, plan(io, testing.allocator, a, root));
}

test "NAR manifest refuses unsafe selectors, malformed metadata and incomplete products" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try testing.expectError(error.MissingInstallTxt, plan(io, testing.allocator, a, root));
    const base = "name,G\ntype,ghost\ndirectory,G\n";
    try put(tmp.dir, "install.txt", base);
    try testing.expectError(error.InvalidPackage, plan(io, testing.allocator, a, root));
    try put(tmp.dir, "ghost/master/descript.txt", minato);
    for ([_]struct { Bytes, anyerror }{
        .{ "type,ghost\ndirectory,G", error.InvalidInstallTxt },
        .{ "name,G\ntype,ghost", error.InvalidInstallTxt },
        .{ "name,G\ntype,unsupported\ndirectory,G", error.UnknownInstallType },
        .{ "name,G\ntype,ghost\ndirectory,../dest", error.UnsafePath },
        .{ "name,spoof\x01other\ntype,ghost\ndirectory,G", error.InvalidInstallTxt },
        .{ base ++ "accept,a\x00b", error.InvalidInstallTxt },
        .{ base ++ "Directory,second", error.InvalidInstallTxt },
        .{ base ++ "refreshundeletemask,good:foo/bar", error.UnsafePath },
        .{ base ++ "balloon.directory,B\nballoon.source.directory,extra\\..\\B", error.UnsafePath },
        .{ base ++ "balloon.directory,Missing", error.InvalidPackage },
        .{ "type,package\nname,P\nbootghost,C:foo", error.UnsafePath },
        .{ "type,package\nname,P", error.MissingInstallTxt },
    }) |case| {
        try put(tmp.dir, "install.txt", case[0]);
        try testing.expectError(case[1], plan(io, testing.allocator, a, root));
    }
    try put(tmp.dir, "install.txt", base);
    try put(tmp.dir, "ghost/master/descript.txt", "name,Not a Ghost\ntype,balloon");
    try testing.expectError(error.InvalidPackage, plan(io, testing.allocator, a, root));
}

test "NAR terms merge wrapper, package, product and companion in order, not arbitrary subtrees" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try put(tmp.dir, ".nar_icon/terms.txt", "not an agreement");
    try put(tmp.dir, "Wrap/install.txt", "type,package\nname,Box");
    try put(tmp.dir, "Wrap/A/install.txt", "type,ghost\nname,湊\ndirectory,A\nballoon.directory,B\nballoon.source.directory,extra/B");
    try put(tmp.dir, "Wrap/A/ghost/master/descript.txt", minato);
    try put(tmp.dir, "Wrap/A/ghost/master/terms.md", "not an agreement");
    try put(tmp.dir, "Wrap/A/extra/B/descript.txt", "name,Blue");
    try put(tmp.dir, "Wrap/A/extra/terms.txt", "not an agreement");
    try put(tmp.dir, "Wrap/A/TERMS.txt", "charset,utf8\r\n \t\r\n");
    try testing.expectEqualStrings("", (try plan(io, testing.allocator, a, root)).terms);

    try put(tmp.dir, "terms.MD", "Outer");
    try put(tmp.dir, "Wrap/TeRmS.TxT", "\u{feff} Charset , UTF-8\r\n使用条件\rnext\r\n");
    try put(tmp.dir, "Wrap/A/TERMS.txt", "\tfirst  \r\r\ncharset,keep me");
    try put(tmp.dir, "Wrap/A/terms.md", "**literal**");
    try put(tmp.dir, "Wrap/A/extra/B/tErMs.MD", "charset,CP932\r\xc2\xb1\x82\xa0");
    const text = (try plan(io, testing.allocator, a, root)).terms;
    var remaining = text;
    for ([_]Bytes{ "Outer", "Box", "使用条件\nnext\n", "湊", "\tfirst  \n\ncharset,keep me", "**literal**", "Blue", "ﾂｱあ" }) |part| {
        const pos = std.mem.find(u8, remaining, part) orelse return error.MissingTerms;
        remaining = remaining[pos + part.len ..];
    }
    try testing.expect(std.mem.find(u8, text, "not an agreement") == null);
    try testing.expect(std.mem.find(u8, text, "Charset") == null);
    try testing.expect(std.mem.find(u8, text, "charset,CP932") == null);
    try testing.expect(std.mem.findScalar(u8, text, '\r') == null);
}

test "NAR terms reject invalid encodings, display controls and misleading product headings" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try put(tmp.dir, "install.txt", "type,package\nname,Box");
    try put(tmp.dir, "B/install.txt", "type,balloon\nname,B\ndirectory,B");
    try put(tmp.dir, "B/descript.txt", "name,B");
    for ([_]Bytes{
        "charset,unknown\ntext", "charset,utf8\n\x82\xa0", "\u{feff}charset,sjis\n\xc2\xb1",
        "first\x00last",         "\x1b[2J",                "first\x7flast",
        "next\u{9b}2J",          "\u{202e}reversed",       "line\x08",
    }) |bad| {
        try put(tmp.dir, "terms.txt", bad);
        try testing.expectError(error.InvalidPackage, plan(io, testing.allocator, a, root));
    }
    try put(tmp.dir, "terms.txt", "condition");
    for ([_]Bytes{ "erase\x1b[2J", "a\u{85}b", "a\u{2028}b", "a\u{202e}b" }) |bad| {
        try put(tmp.dir, "install.txt", try std.mem.concat(a, u8, &.{ "type,package\nname,", bad }));
        try testing.expectError(error.InvalidInstallTxt, plan(io, testing.allocator, a, root));
    }
}

test "NAR terms enforce combined UTF-8 budget including headers and legacy expansion" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try put(tmp.dir, "install.txt", "type,balloon\nname,B\ndirectory,B");
    try put(tmp.dir, "descript.txt", "name,B");
    const data = try a.alloc(u8, 512 * 1024);
    @memset(data, 'a');
    try put(tmp.dir, "terms.txt", data);
    try testing.expectError(error.PackageTooLarge, plan(io, testing.allocator, a, root));
    const half = data[0 .. 256 * 1024];
    try put(tmp.dir, "terms.txt", half);
    try put(tmp.dir, "terms.md", half);
    try testing.expectError(error.PackageTooLarge, plan(io, testing.allocator, a, root));
    try put(tmp.dir, "terms.md", "");
    @memset(half, 0xb1);
    try put(tmp.dir, "terms.txt", half);
    try testing.expectError(error.PackageTooLarge, plan(io, testing.allocator, a, root));
}

test "NAR terms reject links and ambiguous case variants" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try put(tmp.dir, "install.txt", "type,balloon\nname,B\ndirectory,B");
    try put(tmp.dir, "descript.txt", "name,B");
    try put(tmp.dir, "other.txt", "condition");
    try tmp.dir.symLink(io, "other.txt", "terms.txt", .{});
    try testing.expectError(error.UnsafePath, plan(io, testing.allocator, a, root));
    try tmp.dir.deleteFile(io, "terms.txt");
    try tmp.dir.hardLink("other.txt", tmp.dir, "terms.txt", io, .{});
    try testing.expectError(error.UnsafePath, plan(io, testing.allocator, a, root));
    try tmp.dir.deleteFile(io, "terms.txt");
    try put(tmp.dir, "terms.txt", "one");
    try put(tmp.dir, "TERMS.TXT", "two");
    try testing.expectError(error.InvalidPackage, plan(io, testing.allocator, a, root));
}

test "NAR manifest rejects empty overlays and companion exclusions that remove the Ghost itself" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try put(tmp.dir, "install.txt", "name,Patch\ntype,supplement\nrefresh,1");
    try tmp.dir.createDirPath(io, "Ghost/Master");
    try testing.expectError(error.InvalidPackage, plan(io, testing.allocator, a, root));
    try put(tmp.dir, "Ghost/Master/descript.txt", minato);
    try put(tmp.dir, "Ghost/descript.txt", "name,Balloon");
    try put(tmp.dir, "install.txt", "name,G\ntype,ghost\ndirectory,G\nballoon.directory,ghost");
    try testing.expectError(error.InvalidPackage, plan(io, testing.allocator, a, root));
}

test "NAR manifest never guesses between roots or follows unbounded package nesting" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try put(tmp.dir, "A/install.txt", "name,A\ntype,balloon\ndirectory,A");
    try put(tmp.dir, "A/descript.txt", "name,A");
    try put(tmp.dir, "B/install.txt", "name,B\ntype,package");
    try testing.expectError(error.MissingInstallTxt, plan(io, testing.allocator, a, root));
    var prefix: Bytes = "";
    for (0..16) |_| {
        try put(tmp.dir, try path.join(a, &.{ prefix, "install.txt" }), "name,P\ntype,package");
        prefix = try path.join(a, &.{ prefix, "B" });
    }
    try testing.expectError(error.PackageTooLarge, plan(io, testing.allocator, a, root));
}

test "NAR manifest does not traverse a symlink on the way to a companion" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try put(tmp.dir, "install.txt", "type,shell\nname,A\ndirectory,A\nballoon0.directory,B\nballoon0.source.directory,extra/B");
    try put(tmp.dir, "descript.txt", "name,A");
    try put(tmp.dir, "real/B/descript.txt", "name,B");
    try tmp.dir.symLink(io, "real", "extra", .{ .is_directory = true });
    try testing.expectError(error.UnsafePath, plan(io, testing.allocator, a, root));
}
