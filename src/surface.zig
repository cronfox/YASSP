const std = @import("std");
const model = @import("surface/model.zig");
const charset = @import("charset.zig");
const fold = @import("filename.zig").fold;
const shell = @import("surface/shell.zig");
const Bindings = @import("surface/defaults.zig").Bindings;
const startup = @import("surface/startup.zig");
const renderer = @import("surface/render.zig");
const image = @import("surface/image.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;

/// Borrowed from the render scratch arena. Allows Balloon placement without
/// opening the Shell and expanding the surface definitions a second time.
pub const Metadata = struct {
    descriptor: Bytes = "",
    surface: ?model.Surface = null,
};

pub const Settings = struct {
    alpha: ?Bytes = null,
    paint_black: ?bool = null,
    /// When provided, only the returned RGBA pixels outlive the scratch arena.
    output: ?Allocator = null,
    metadata: ?*Metadata = null,
};

pub fn render(io: Io, arena: Allocator, dir: Bytes, id: u32, selection: model.Selection, ghost_alpha: ?Bytes) !model.Canvas {
    return renderWithOptions(io, arena, dir, id, selection, .{ .alpha = ghost_alpha });
}

pub fn renderWithOptions(io: Io, arena: Allocator, dir: Bytes, id: u32, selection: model.Selection, settings: Settings) !model.Canvas {
    var loader = try Loader.open(io, arena, dir);
    defer loader.close();
    loader.alpha = alphaMode(settings.alpha orelse "0");
    loader.paint_black = settings.paint_black;
    var descriptor: Bytes = "";

    var bindings: Bindings = .{};
    var files: std.ArrayList(model.File) = .empty;
    for (loader.entries) |*entry| {
        if (entry.kind == .directory) continue;
        const name = entry.name;
        if (std.ascii.eqlIgnoreCase(name, "descript.txt")) {
            descriptor = try loader.readText(entry);
            var lines = std.mem.tokenizeAny(u8, descriptor, "\r\n");
            while (lines.next()) |line| {
                const comma = std.mem.findScalar(u8, line, ',') orelse continue;
                const key = std.mem.trim(u8, line[0..comma], " \t");
                const value = std.mem.trim(u8, line[comma + 1 ..], " \t");
                if (std.ascii.eqlIgnoreCase(key, "seriko.use_self_alpha")) {
                    loader.alpha = alphaMode(value);
                } else if (std.ascii.eqlIgnoreCase(key, "seriko.paint_transparent_region_black")) {
                    if (std.mem.eql(u8, value, "0") or std.ascii.eqlIgnoreCase(value, "false")) loader.paint_black = false;
                    if (std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true")) loader.paint_black = true;
                } else if (selection.defaults or selection.binds.len != 0) {
                    try bindings.read(arena, selection.scope, key, value);
                }
            }
        } else if (std.ascii.startsWithIgnoreCase(name, "surfaces") and std.ascii.endsWithIgnoreCase(name, ".txt")) {
            if (files.items.len >= 4096) return error.TooManyShellFiles;
            try files.append(arena, .{ .name = name, .text = try loader.readText(entry) });
        } else if (surfaceId(name)) |number| {
            const index = if (std.ascii.endsWithIgnoreCase(name, ".png")) &loader.images else &loader.masks;
            const slot = try index.getOrPut(arena, number);
            // Prefer the canonical spelling over a zero-padded alias.
            if (!slot.found_existing or name.len < slot.value_ptr.*.name.len) slot.value_ptr.* = entry;
        }
    }
    const definitions = try shell.parse(arena, files.items, loader.images.keys());
    if (settings.metadata) |out| out.* = .{ .descriptor = descriptor, .surface = definitions.surfaces.get(id) };
    const dressed = try bindings.select(arena, selection);
    const snapshot = if (selection.defaults) try startup.select(arena, &definitions, id, dressed) else dressed;
    return renderer.compose(arena, &definitions, .{ .context = &loader, .load = Loader.load }, id, snapshot, .{ .output = settings.output });
}

pub fn alphaMode(raw: Bytes) model.Alpha {
    const value = std.mem.trim(u8, raw, " \t");
    if (std.ascii.eqlIgnoreCase(value, "full")) return .full;
    if (std.ascii.eqlIgnoreCase(value, "true") or std.mem.eql(u8, value, "1")) return .self;
    return .key;
}

fn surfaceId(name: Bytes) ?u32 {
    if (!std.ascii.startsWithIgnoreCase(name, "surface")) return null;
    if (!std.ascii.endsWithIgnoreCase(name, ".png") and !std.ascii.endsWithIgnoreCase(name, ".pna")) return null;
    const digits = name["surface".len .. name.len - 4];
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return null;
    return std.fmt.parseUnsigned(u32, digits, 10) catch null;
}

const Entry = struct {
    name: Bytes,
    key: []const u16,
    kind: Io.File.Kind,
    children: ?[]Entry = null,

    fn less(_: void, lhs: Entry, rhs: Entry) bool {
        return switch (std.mem.order(u16, lhs.key, rhs.key)) {
            .eq => std.mem.lessThan(u8, lhs.name, rhs.name),
            .lt => true,
            .gt => false,
        };
    }

    fn compare(key: []const u16, item: Entry) std.math.Order {
        return std.mem.order(u16, key, item.key);
    }

    fn find(entries: []Entry, name: Bytes) !?*Entry {
        var buffer: [Io.Dir.max_name_bytes]u16 = undefined;
        const key = try fold(name, &buffer);
        const i = std.sort.lowerBound(Entry, entries, key, compare);
        if (i == entries.len or !std.mem.eql(u16, entries[i].key, key)) return null;
        return &entries[i];
    }
};

fn openDirectory(io: Io, parent: Io.Dir, name: Bytes) !Io.Dir {
    const dir = try parent.openDir(io, name, .{ .iterate = true, .follow_symlinks = false });
    errdefer dir.close(io);
    // On Windows a no-follow open can succeed with a reparse point handle.
    if (@import("builtin").os.tag == .windows and (try dir.stat(io)).kind != .directory)
        return error.UnsafeShellPath;
    return dir;
}

/// Case-folded resource lookup shared by Shells and Balloons. All resources
/// use the same no-follow, text, compressed-byte and decoded-pixel limits.
pub const Loader = struct {
    const CacheKey = struct { entry: *Entry, asis: bool };

    io: Io,
    arena: Allocator,
    root: Io.Dir,
    alpha: model.Alpha,
    paint_black: ?bool = null,
    entries: []Entry = &.{},
    images: std.array_hash_map.Auto(u32, *Entry) = .empty,
    masks: std.array_hash_map.Auto(u32, *Entry) = .empty,
    cache: std.AutoHashMapUnmanaged(CacheKey, model.Bitmap) = .empty,

    // Per-render budgets cover all directories and both normal and asis loads.
    entries_left: usize = 65536,
    names_left: usize = 8 << 20,
    text_left: usize = 16 << 20,
    bytes_left: usize = 256 << 20,
    pixels_left: usize = 64 << 20,

    pub fn open(io: Io, arena: Allocator, dir: Bytes) !Loader {
        const root = try openDirectory(io, .cwd(), dir);
        errdefer root.close(io);
        var loader: Loader = .{ .io = io, .arena = arena, .root = root, .alpha = .key };
        loader.entries = try loader.scan(root);
        return loader;
    }

    pub fn close(self: *Loader) void {
        self.root.close(self.io);
    }

    pub fn textFile(self: *Loader, name: Bytes) !?Bytes {
        const entry = try Entry.find(self.entries, name) orelse return null;
        return try self.readText(entry);
    }

    pub fn firstImage(self: *Loader, names: []const Bytes) !?struct { name: Bytes, bitmap: model.Bitmap } {
        for (names) |name| {
            const bitmap = load(self, self.arena, name, false) catch |err| switch (err) {
                error.FileNotFound => continue,
                else => return err,
            };
            return .{ .name = name, .bitmap = bitmap };
        }
        return null;
    }

    fn scan(self: *Loader, dir: Io.Dir) ![]Entry {
        var entries: std.ArrayList(Entry) = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |item| {
            if (self.entries_left == 0 or item.name.len > self.names_left) return error.TooManyShellFiles;
            self.entries_left -= 1;
            self.names_left -= item.name.len;
            var scratch: [Io.Dir.max_name_bytes]u16 = undefined;
            const key = fold(item.name, &scratch) catch continue; // Non-WTF-8 POSIX filenames.
            try entries.append(self.arena, .{
                .name = try self.arena.dupe(u8, item.name),
                .key = try self.arena.dupe(u16, key),
                .kind = item.kind,
            });
        }
        std.mem.sortUnstable(Entry, entries.items, {}, Entry.less);
        return entries.items;
    }

    fn readFile(self: *Loader, dir: Io.Dir, entry: *const Entry, limit: usize, remaining: *usize) !Bytes {
        if (entry.kind != .file and entry.kind != .unknown) return error.UnsafeShellPath;
        const file = try dir.openFile(self.io, entry.name, .{ .follow_symlinks = false, .resolve_beneath = true });
        defer file.close(self.io);
        const stat = try file.stat(self.io);
        if (stat.kind != .file) return error.UnsafeShellPath;
        if (stat.size > @min(limit, remaining.*)) return error.FileTooBig;
        const bytes = try self.arena.alloc(u8, @intCast(stat.size));
        remaining.* -= bytes.len;
        if (try file.readPositionalAll(self.io, bytes, 0) != bytes.len) return error.UnexpectedEndOfFile;
        return bytes;
    }

    fn readText(self: *Loader, entry: *Entry) !Bytes {
        return charset.text(self.arena, try self.readFile(self.root, entry, 8 << 20, &self.text_left));
    }

    fn readImage(self: *Loader, dir: Io.Dir, entry: *Entry) !Bytes {
        const data = try self.readFile(dir, entry, 64 << 20, &self.bytes_left);
        // Charge both PNGs and masks before decoding. The codec validates IHDR.
        if (data.len >= 24 and std.mem.eql(u8, data[12..16], "IHDR")) {
            const width = std.mem.readInt(u32, data[16..20], .big);
            const height = std.mem.readInt(u32, data[20..24], .big);
            const pixels = @as(u64, width) * height;
            if (pixels > self.pixels_left) return error.ImageBudgetExceeded;
            self.pixels_left -= @intCast(pixels);
        }
        return data;
    }

    fn load(context: *anyopaque, _: Allocator, path: Bytes, asis: bool) anyerror!model.Bitmap {
        const self: *Loader = @ptrCast(@alignCast(context));
        if (path.len == 0 or path.len > 4096 or path[0] == '/' or path[0] == '\\' or
            std.mem.findAny(u8, path, ":\x00") != null) return error.UnsafeShellPath;

        // Open one component at a time beneath an already-open directory. A
        // no-follow flag on a multi-component path protects only its last name.
        var dir = self.root;
        defer if (dir.handle != self.root.handle) dir.close(self.io);
        var entries = self.entries;
        var parts = std.mem.tokenizeAny(u8, path, "/\\");
        var name = parts.next() orelse return error.UnsafeShellPath;
        while (parts.next()) |next| : (name = next) {
            if (std.mem.eql(u8, name, ".")) continue;
            if (std.mem.eql(u8, name, "..")) return error.UnsafeShellPath;
            const part = try Entry.find(entries, name) orelse return error.FileNotFound;
            if (part.kind != .directory and part.kind != .unknown) return error.UnsafeShellPath;
            const child = try openDirectory(self.io, dir, part.name);
            if (dir.handle != self.root.handle) dir.close(self.io);
            dir = child;
            if (part.children == null) part.children = try self.scan(dir);
            entries = part.children.?;
        }
        if (std.mem.eql(u8, name, "..") or std.mem.eql(u8, name, ".")) return error.UnsafeShellPath;
        const entry = try Entry.find(entries, name) orelse blk: {
            if (dir.handle != self.root.handle or !std.ascii.endsWithIgnoreCase(name, ".png")) return error.FileNotFound;
            const id = surfaceId(name) orelse return error.FileNotFound;
            break :blk self.images.get(id) orelse return error.FileNotFound;
        };
        const key: CacheKey = .{ .entry = entry, .asis = asis };
        if (self.cache.get(key)) |bitmap| return bitmap;
        if (self.cache.count() >= 4096) return error.TooManyShellFiles;
        const data = try self.readImage(dir, entry);
        var mask: ?Bytes = null;
        if (!asis and std.ascii.endsWithIgnoreCase(entry.name, ".png")) {
            var buffer: [Io.Dir.max_name_bytes]u8 = undefined;
            const sibling = try std.fmt.bufPrint(&buffer, "{s}.pna", .{entry.name[0 .. entry.name.len - 4]});
            var companion = try Entry.find(entries, sibling);
            if (companion == null and dir.handle == self.root.handle) {
                if (surfaceId(entry.name)) |id| companion = self.masks.get(id);
            }
            if (companion) |pna| mask = try self.readImage(dir, pna);
        }
        // The implicit paint setting depends on the final, shell-overridden alpha mode.
        const paint_black = self.paint_black orelse (self.alpha == .key);
        const bitmap = try image.prepareWithOptions(self.arena, data, mask, self.alpha, asis, paint_black);
        try self.cache.put(self.arena, key, bitmap);
        return bitmap;
    }
};

const testing = std.testing;

fn swatch(arena: Allocator, shade: u8, alpha: u8) !Bytes {
    var pixel = [_]model.Pixel{.{ .r = shade, .g = shade, .b = shade, .a = alpha }};
    return image.encode(arena, .{ .width = 1, .height = 1, .pixels = &pixel });
}

test "preview owns only its final pixels after the shell arena is released" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const bitmap = blk: {
        var pool = std.heap.ArenaAllocator.init(testing.allocator);
        defer pool.deinit();
        const scratch = pool.allocator();
        const root = try tmp.dir.realPathFileAlloc(io, ".", scratch);
        try tmp.dir.writeFile(io, .{ .sub_path = "surface0.png", .data = try swatch(scratch, 128, 255) });
        try tmp.dir.writeFile(io, .{ .sub_path = "surface1.png", .data = try swatch(scratch, 72, 255) });
        try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data = "surface0\n{\nelement1,overlay,surface1.png,1,0\n}\n" });
        const canvas = try renderWithOptions(io, scratch, root, 0, .{}, .{ .alpha = "full", .output = testing.allocator });
        break :blk canvas.bitmap;
    };
    defer testing.allocator.free(bitmap.pixels);
    try testing.expectEqual(2, bitmap.width);
    try testing.expectEqual(128, bitmap.at(0, 0).r);
    try testing.expectEqual(72, bitmap.at(1, 0).r);
}

test "shell loader finds padded PNGs and applies shell alpha over the ghost default per setting" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "SuRfaCe0007.PnG", .data = try swatch(a, 94, 117) });
    try tmp.dir.writeFile(io, .{ .sub_path = "surface8.png", .data = "not used" });
    try tmp.dir.writeFile(io, .{ .sub_path = "DeScRiPt.TXT", .data = "name,sample\n" });
    const inherited = try render(io, a, root, 7, .{}, "true");
    try testing.expectEqual(117, inherited.bitmap.at(0, 0).a);
    try tmp.dir.writeFile(io, .{ .sub_path = "DeScRiPt.TXT", .data = "\u{feff}charset,UTF-8\r\n seriko.use_self_alpha , 0\r\n" });
    const overridden = try render(io, a, root, 7, .{}, "full");
    try testing.expectEqual(0, overridden.bitmap.at(0, 0).a);
    try tmp.dir.writeFile(io, .{ .sub_path = "surface7.PNA", .data = try swatch(a, 89, 255) });
    const numbered = try render(io, a, root, 7, .{}, null);
    try testing.expectEqual(89, numbered.bitmap.at(0, 0).a);
    try tmp.dir.writeFile(io, .{ .sub_path = "SURFACE0007.PnA", .data = try swatch(a, 52, 255) });
    const masked = try render(io, a, root, 7, .{}, null);
    try testing.expectEqual(52, masked.bitmap.at(0, 0).a);
}

test "shell loader preserves keyed RGB revealed by a PNA when the shell disables black paint" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "surface3.png", .data = try swatch(a, 161, 255) });
    try tmp.dir.writeFile(io, .{ .sub_path = "surface3.pna", .data = try swatch(a, 255, 255) });
    const default = try render(io, a, root, 3, .{}, null);
    try testing.expectEqual(0, default.bitmap.at(0, 0).r);
    const inherited = try renderWithOptions(io, a, root, 3, .{}, .{ .paint_black = false });
    try testing.expectEqual(161, inherited.bitmap.at(0, 0).r);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "seriko.paint_transparent_region_black,1\r\n" });
    const black = try renderWithOptions(io, a, root, 3, .{}, .{ .paint_black = false });
    try testing.expectEqual(0, black.bitmap.at(0, 0).r);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "seriko.paint_transparent_region_black,0\r\n" });
    const preserved = try renderWithOptions(io, a, root, 3, .{}, .{ .paint_black = true });
    try testing.expectEqual(161, preserved.bitmap.at(0, 0).r);
    try testing.expectEqual(255, preserved.bitmap.at(0, 0).a);
}

test "shell loader orders definitions case insensitively and decodes each charset before resolving nested assets" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "Parts/Éye");
    try tmp.dir.writeFile(io, .{ .sub_path = "Parts/Éye/ﾂｱ.PNG", .data = try swatch(a, 220, 255) });
    try tmp.dir.writeFile(io, .{ .sub_path = "Parts/Éye/ﾂｱ.PNA", .data = try swatch(a, 61, 255) });
    try tmp.dir.writeFile(io, .{ .sub_path = "Parts/ﾂｱ.PNG", .data = try swatch(a, 78, 255) });
    // The byte pair C2 B1 is also valid UTF-8 (±), so guessing would select the wrong file.
    try tmp.dir.writeFile(io, .{ .sub_path = "SURFACESz.TXT", .data = "charset,Shift_JIS\nsurface.append4\n{\nelement2,asis,parts\\\xc2\xb1.png,2,0\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces-a.txt", .data = "charset,UTF-8\nsurface4\n{\nelement0,overlay,.\\parts\\éYE\\ﾂｱ.png,0,0\nelement1,asis,parts/Éye/ﾂｱ.PNG,1,0\n}\n" });
    const canvas = try render(io, a, root, 4, .{}, null);
    try testing.expectEqual(3, canvas.bitmap.width);
    try testing.expectEqual(78, canvas.bitmap.at(2, 0).r);
    try testing.expectEqual(61, canvas.bitmap.at(0, 0).a);
    try testing.expectEqual(255, canvas.bitmap.at(1, 0).a);
    try testing.expectEqual(220, canvas.bitmap.at(1, 0).r);
}

test "shell loader renders scoped dress defaults, nested parts and explicit snapshot overrides" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    for ([_]u8{ 11, 22, 33, 44, 55 }, 0..) |shade, i| {
        try tmp.dir.writeFile(io, .{
            .sub_path = try std.fmt.allocPrint(a, "surface{d}.png", .{i}),
            .data = try swatch(a, shade, 255),
        });
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data =
        \\seriko.use_self_alpha,1
        \\sakura.bindgroup10.name,Head,Cap
        \\sakura.bindgroup10.default,1
        \\sakura.bindgroup10.addid,11,20
        \\sakura.bindgroup11.addid,12
        \\sakura.bindgroup13.name,Head,Hood
        \\kero.bindgroup13.default,1
    });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\animation10.interval,bind
        \\animation10.pattern0,overlay,1,0,0,0
        \\animation13.interval,bind
        \\animation13.pattern0,overlay,4,0,0,0
        \\animation20.interval,bind+runonce
        \\animation20.pattern0,overlay,3,30,1,0
        \\animation20.pattern1,overlay,4,30,1,0
        \\}
        \\surface1
        \\{
        \\animation11.interval,bind
        \\animation11.pattern0,overlay,2,0,0,0
        \\}
        \\surface2
        \\{
        \\animation12.interval,bind
        \\animation12.pattern0,overlay,3,0,0,0
        \\}
    });
    const first: []const model.Frame = &.{.{ .animation = 20, .pattern = 0 }};
    const Case = struct { selection: model.Selection, shades: Bytes };
    for ([_]Case{
        .{ .selection = .{}, .shades = &.{ 44, 55 } },
        .{ .selection = .{ .scope = 1 }, .shades = &.{55} },
        .{ .selection = .{ .binds = &.{13} }, .shades = &.{55} },
        .{ .selection = .{ .unbinds = &.{12} }, .shades = &.{ 33, 55 } },
        .{ .selection = .{ .unbinds = &.{10} }, .shades = &.{11} },
        .{ .selection = .{ .frames = first }, .shades = &.{ 44, 44 } },
        .{ .selection = .{ .defaults = false }, .shades = &.{11} },
        .{ .selection = .{ .defaults = false, .binds = &.{10} }, .shades = &.{44} },
        .{ .selection = .{ .defaults = false, .binds = &.{10}, .frames = first }, .shades = &.{ 44, 44 } },
    }) |case| {
        const out = try render(io, a, root, 0, case.selection, null);
        try testing.expectEqual(case.shades.len, out.bitmap.width);
        for (case.shades, 0..) |shade, x| try testing.expectEqual(shade, out.bitmap.at(@intCast(x), 0).r);
    }
}

test "shell loader rejects paths outside the shell and alternate streams" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "shell");
    const root = try tmp.dir.realPathFileAlloc(io, "shell", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.png", .data = try swatch(a, 188, 255) });
    for ([_]Bytes{ "..\\outside.png", "../outside.png", "\\\\host\\file.png", "C:\\outside.png", "/outside.png", "file.png:stream", "ok\x00.png" }) |filename| {
        try tmp.dir.writeFile(io, .{ .sub_path = "shell/surfaces.txt", .data = try std.fmt.allocPrint(a, "surface1\n{{\nelement0,overlay,{s},0,0\n}}\n", .{filename}) });
        try testing.expectError(error.UnsafeShellPath, render(io, a, root, 1, .{}, null));
    }
}

test "shell loader refuses links at directory, image, mask and definition boundaries" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest; // Symlink creation requires privileges.
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "shell");
    const root = try tmp.dir.realPathFileAlloc(io, "shell", a);
    const data = try swatch(a, 81, 255);
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.png", .data = data });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/surfaces.txt", .data = "surface1\n{\nelement0,base,parts/outside.png,0,0\n}\n" });
    try tmp.dir.symLink(io, "..", "shell/parts", .{ .is_directory = true });
    try testing.expectError(error.UnsafeShellPath, render(io, a, root, 1, .{}, null));
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/surface2.png", .data = data });
    try tmp.dir.symLink(io, "../outside.png", "shell/surface2.pna", .{});
    try testing.expectError(error.UnsafeShellPath, render(io, a, root, 2, .{}, null));
    try tmp.dir.symLink(io, "../outside.png", "shell/surface3.png", .{});
    try testing.expectError(error.UnsafeShellPath, render(io, a, root, 3, .{}, null));
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/surface4.png", .data = data });
    try tmp.dir.symLink(io, "../outside.png", "shell/surfaces-extra.txt", .{});
    try testing.expectError(error.UnsafeShellPath, render(io, a, root, 4, .{}, null));
}

test "shell loader counts decoded images, not case or separator aliases, against its pixel budget" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "parts");
    try tmp.dir.writeFile(io, .{ .sub_path = "parts/face.png", .data = try swatch(a, 92, 180) });
    try tmp.dir.writeFile(io, .{ .sub_path = "parts/eyes.png", .data = try swatch(a, 111, 255) });
    const root = try openDirectory(io, tmp.dir, ".");
    defer root.close(io);
    var loader: Loader = .{ .io = io, .arena = a, .root = root, .alpha = .self, .pixels_left = 1 };
    loader.entries = try loader.scan(root);
    const first = try Loader.load(&loader, a, "parts/face.png", false);
    try testing.expectEqual(92, first.at(0, 0).r);
    const again = try Loader.load(&loader, a, "PARTS\\Face.PNG", false);
    try testing.expectEqual(180, again.at(0, 0).a);
    try testing.expectError(error.ImageBudgetExceeded, Loader.load(&loader, a, "parts/eyes.png", false));
}

test "shell loader rejects oversized text before loading it into memory" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const file = try tmp.dir.createFile(io, "surfaces.txt", .{});
    defer file.close(io);
    try file.setLength(io, 1 << 30);
    try testing.expectError(error.FileTooBig, render(io, a, root, 0, .{}, null));
}
