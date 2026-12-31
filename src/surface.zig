const std = @import("std");
const model = @import("surface/model.zig");
const t = @import("live_types.zig");
const Layout = @import("surface/collision.zig").Layout;
const charset = @import("charset.zig");
const fold = @import("filename.zig").fold;
const shell = @import("surface/shell.zig");
const Bindings = @import("surface/defaults.zig").Bindings;
const startup = @import("surface/startup.zig");
const renderer = @import("surface/render.zig");
const image = @import("surface/image.zig");
const png = @import("surface/png.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;

/// One-shot renders borrow their arena. Live pictures own the active layout
/// and placement fields, and share only their immutable descriptor.
pub const Metadata = struct {
    descriptor: Bytes = "",
    surface: ?model.Surface = null,
    layout: Layout = .{},
    window_scale: @import("desktop/scaling.zig").Animation = .{},
    scope: u32 = 0,
    no_move: bool = false,
    options: std.array_hash_map.Auto(model.CollisionOption, Bytes) = .empty,
    left: i32 = 0,
    top: i32 = 0,
    width: u32 = 0,
    height: u32 = 0,

    /// x,y are signed surface coordinates including the Canvas origin.
    /// Alpha hit testing belongs to the caller's displayed bitmap.
    pub fn hit(self: *const Metadata, x: i32, y: i32) t.Region {
        var result: t.Region = .{ .no_move = self.no_move };
        if (x < self.left or y < self.top or @as(i64, x) - self.left >= self.width or
            @as(i64, y) - self.top >= self.height) return result;
        result.name = self.layout.hit(x, y);
        if (result.name.len == 0) return result;
        for (self.options.keys(), self.options.values()) |key, value| {
            if (key.scope != self.scope or !std.ascii.eqlIgnoreCase(result.name, value)) continue;
            switch (key.kind) {
                .nodrag => result.nodrag = true,
                .nocontextmenu => result.nocontextmenu = true,
            }
        }
        return result;
    }
};

pub const Settings = struct {
    alpha: ?Bytes = null,
    paint_black: ?bool = null,
    /// When provided, only the returned RGBA pixels outlive the scratch arena.
    output: ?Allocator = null,
    metadata: ?*Metadata = null,
    /// Measure the pose or defer resampling until the scene's display pass.
    logical: bool = false,
    /// Ghost fallback; the shell can explicitly re-enable mouse movement.
    no_move: bool = false,
};

pub fn render(io: Io, arena: Allocator, dir: Bytes, id: u32, selection: model.Selection, ghost_alpha: ?Bytes) !model.Canvas {
    return renderWithOptions(io, arena, dir, id, selection, .{ .alpha = ghost_alpha });
}

pub fn renderWithOptions(io: Io, arena: Allocator, dir: Bytes, id: u32, selection: model.Selection, settings: Settings) !model.Canvas {
    var batch = try Batch.open(io, arena, dir, selection, settings);
    defer batch.close();
    return batch.render(arena, id, if (selection.defaults) .startup else .snapshot);
}

/// One shell snapshot for a sequence of renders. Keep the directory index
/// and definitions, but release decoded images and layer scratch per ID.
pub const Batch = struct {
    loader: Loader,
    definitions: model.Shell,
    dressed: model.Selection,
    descriptor: Bytes,
    settings: Settings,
    no_move: bool,

    pub fn open(io: Io, arena: Allocator, dir: Bytes, selection: model.Selection, settings: Settings) !Batch {
        var loader = try Loader.open(io, arena, dir);
        errdefer loader.close();
        const descriptor = try loader.textFile("descript.txt") orelse "";
        var batch = try configure(loader, arena, descriptor, selection, settings);
        batch.definitions = try batch.loader.definitions(.render);
        return batch;
    }

    fn configure(source: Loader, arena: Allocator, descriptor: Bytes, selection: model.Selection, settings: Settings) !Batch {
        var loader = source;
        loader.alpha = alphaMode(settings.alpha orelse "0");
        loader.paint_black = settings.paint_black;
        var no_move = settings.no_move;
        var bindings: Bindings = .{};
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
            } else if (std.ascii.eqlIgnoreCase(key, "disable.onmousemove") or std.ascii.eqlIgnoreCase(key, "don't need onmousemove")) {
                no_move = std.mem.eql(u8, value, "1") or std.ascii.eqlIgnoreCase(value, "true");
            } else if (selection.defaults or selection.binds.len != 0) {
                try bindings.read(arena, selection.scope, key, value);
            }
        }
        const dressed = try bindings.select(arena, selection);
        return .{ .loader = loader, .definitions = .{}, .dressed = dressed, .descriptor = descriptor, .settings = settings, .no_move = no_move };
    }

    pub fn close(self: *Batch) void {
        self.loader.close();
    }

    pub fn render(self: *Batch, arena: Allocator, id: u32, animation: enum { startup, snapshot }) !model.Canvas {
        return self.paint(arena, &self.definitions, id, animation == .startup, null);
    }

    fn paint(self: *Batch, arena: Allocator, definitions: *const model.Shell, id: u32, initial: bool, prepared: ?*const renderer.Prepared) !model.Canvas {
        const settings = self.settings;
        var loader = self.loader;
        loader.index_arena = loader.arena;
        loader.arena = arena;
        defer {
            self.loader.entries_left = loader.entries_left;
            self.loader.names_left = loader.names_left;
        }
        const snapshot = if (initial) try startup.select(arena, definitions, id, self.dressed) else self.dressed;
        var layout: Layout = .{};
        var window: renderer.Window = undefined;
        const canvas = try renderer.compose(arena, definitions, .{ .context = &loader, .load = Loader.load }, id, snapshot, .{
            .window = if (settings.metadata != null) &window else null,
            .logical = settings.logical,
            .minimum = try loader.frameSize(definitions, id),
            .output = settings.output,
            .layout = if (settings.metadata != null) &layout else null,
            .prepared = prepared,
        });
        errdefer if (settings.output) |output| output.free(canvas.bitmap.pixels);
        if (settings.metadata) |out| {
            var meta: Metadata = .{
                .descriptor = self.descriptor,
                .surface = definitions.surfaces.get(id),
                .layout = layout,
                .window_scale = window.scale,
                .scope = self.dressed.scope,
                .no_move = self.no_move,
                .options = definitions.collision_options,
                .left = window.origin.x,
                .top = window.origin.y,
                .width = window.size.width,
                .height = window.size.height,
            };
            var hits: HitData = .{ .loader = &loader, .owner = if (prepared != null) settings.output orelse arena else null };
            try hits.resolve(&meta);
            out.* = meta;
        }
        return canvas;
    }
};

/// Per-thread resources for one Shell revision. The returned definitions
/// borrow this object; neither Outfit nor the renderer has to stay pinned.
pub const Live = struct {
    pool: std.heap.ArenaAllocator,
    index: std.heap.ArenaAllocator,
    loader: Loader,
    mode: Loader.Mode,
    prepared: renderer.Prepared,
    images: Images,
    directory_time: Io.Timestamp,
    draw: u64,
    probe: ?Probe,
    sources: std.ArrayList(Source) = .empty,

    const Source = struct {
        name: Bytes,
        size: u64,
        mtime: Io.Timestamp,
    };

    pub fn discardImages(self: *Live) void {
        self.images.deinit();
        self.images = .{ .gpa = self.pool.child_allocator };
    }

    const Change = enum { unchanged, artwork, catalog };

    const Probe = struct {
        change: ?Change = null,
        checked_sources: bool = false,
    };

    /// A freshly opened or refreshed index needs no probes. On subsequent
    /// draws share each directory check across all scopes and layers.
    pub fn beginDraw(self: *Live) void {
        self.draw +%= 1;
        self.probe = .{};
    }

    fn directoryChange(self: *Live) Change {
        const probe = if (self.probe) |*p| p else return .unchanged;
        if (probe.change) |change| return change;
        probe.change = if (self.loader.root.stat(self.loader.io)) |root|
            if (root.mtime.nanoseconds != self.directory_time.nanoseconds) .artwork else .unchanged
        else |_|
            .catalog;
        return probe.change.?;
    }

    fn changed(self: *Live) Change {
        const probe = if (self.probe) |*p| p else return .unchanged;
        if (!probe.checked_sources) {
            probe.checked_sources = true;
            for (self.sources.items) |source| {
                const stat = self.loader.root.statFile(self.loader.io, source.name, .{ .follow_symlinks = false }) catch return .catalog;
                if (stat.size != source.size or stat.mtime.nanoseconds != source.mtime.nanoseconds) return .catalog;
            }
        }
        return self.directoryChange();
    }

    /// Probe only after a missing pose or file. A late element or PNG for
    /// an existing definition needs a new index, not a second parsed Shell.
    pub fn refreshOnMiss(self: *Live, path: Bytes, defs: *const model.Shell) !Change {
        const change = self.changed();
        if (change == .unchanged) return .unchanged;
        self.probe = null;
        if (change == .catalog) return .catalog;
        var pool = std.heap.ArenaAllocator.init(self.pool.child_allocator);
        defer pool.deinit();
        var next = try Loader.open(self.loader.io, pool.allocator(), path);
        defer next.close();
        var count: usize = 0;
        for (next.entries) |entry| {
            if (entry.kind != .directory and isSurfaceFile(entry.name)) count += 1;
        }
        if (count != self.sources.items.len) return .catalog;
        try next.indexImages(self.mode);
        for (next.images.keys()) |id| {
            if (!defs.surfaces.contains(id)) return .catalog;
        }
        self.directory_time = (try next.root.stat(next.io)).mtime;
        self.discardImages();
        std.mem.swap(std.heap.ArenaAllocator, &self.index, &pool);
        std.mem.swap(Loader, &self.loader, &next);
        self.loader.arena = self.index.allocator();
        self.loader.retained = self;
        return .artwork;
    }

    pub fn open(io: Io, gpa: Allocator, dir: Bytes, mode: Loader.Mode, definitions: *model.Shell) !*Live {
        const self = try gpa.create(Live);
        errdefer gpa.destroy(self);
        self.pool = .init(gpa);
        errdefer self.pool.deinit();
        self.index = .init(gpa);
        errdefer self.index.deinit();
        self.loader = try Loader.open(io, self.index.allocator(), dir);
        errdefer self.loader.close();
        self.mode = mode;
        self.directory_time = (try self.loader.root.stat(io)).mtime;
        self.draw = 0;
        self.probe = null;
        self.sources = .empty;
        const defs = try self.loader.definitionsWithSources(mode, self.pool.allocator(), &self.sources);
        self.prepared = try renderer.prepare(self.pool.allocator(), &defs);
        self.images = .{ .gpa = gpa };
        self.loader.retained = self;
        definitions.* = defs;
        return self;
    }

    pub fn deinit(self: *Live) void {
        const gpa = self.pool.child_allocator;
        self.images.deinit();
        self.loader.close();
        self.index.deinit();
        self.pool.deinit();
        gpa.destroy(self);
    }

    /// Only the descriptor and output allocator must survive a live picture.
    /// Dimensions use no metadata and can discard the whole result at once.
    pub fn render(self: *Live, arena: Allocator, definitions: *const model.Shell, descriptor: Bytes, id: u32, selection: model.Selection, settings: Settings) !model.Canvas {
        var batch = try Batch.configure(self.loader, arena, descriptor, selection, settings);
        defer {
            self.loader.entries_left = batch.loader.entries_left;
            self.loader.names_left = batch.loader.names_left;
            self.images.trim();
        }
        return batch.paint(arena, definitions, id, selection.defaults, &self.prepared);
    }
};

/// A replaced or locked pose must not pin an entire old animation catalog.
const HitData = struct {
    loader: *Loader,
    owner: ?Allocator,
    copies: std.AutoHashMapUnmanaged([*]model.Pixel, []model.Pixel) = .empty,

    fn resolve(self: *HitData, meta: *Metadata) !void {
        const layout = &meta.layout;
        if (self.owner) |a| {
            if (meta.surface) |s| meta.surface = .{
                .id = s.id,
                .defined = s.defined,
                .base_x = s.base_x,
                .base_y = s.base_y,
                .balloon_offsets = try a.dupe(model.BalloonOffset, s.balloon_offsets),
            };
            const options = meta.options;
            meta.options = .empty;
            for (options.keys(), options.values()) |key, value| {
                if (key.scope == meta.scope) try meta.options.put(a, key, try a.dupe(u8, value));
            }
            layout.foreground = try layout.foreground.clone(a);
            layout.background = try layout.background.clone(a);
        }
        layout.base = try self.regions(layout.base);
        for (layout.foreground.items) |*group| group.regions = try self.regions(group.regions);
        for (layout.background.items) |*group| group.regions = try self.regions(group.regions);
    }

    fn regions(self: *HitData, src: []const model.Collision) ![]const model.Collision {
        if (self.owner == null) {
            for (src) |c| {
                if (c.shape == .region) break;
            } else return src;
        }
        const a = self.owner orelse self.loader.arena;
        const dst = try a.dupe(model.Collision, src);
        for (dst) |*c| {
            if (self.owner != null) {
                c.name = try a.dupe(u8, c.name);
                if (c.shape == .polygon) c.shape.polygon = try a.dupe(model.Collision.Point, c.shape.polygon);
            }
            if (c.shape != .region) continue;
            const mask = try a.create(model.Collision.Mask);
            mask.* = c.shape.region.*;
            c.shape.region = mask;
            mask.bitmap = try self.loader.loadMask(mask.file);
            if (self.owner != null) {
                mask.file = try a.dupe(u8, mask.file);
                if (mask.bitmap) |*bitmap| {
                    const entry = try self.copies.getOrPut(self.loader.arena, bitmap.pixels.ptr);
                    if (!entry.found_existing) entry.value_ptr.* = try a.dupe(model.Pixel, bitmap.pixels);
                    bitmap.pixels = entry.value_ptr.*;
                }
            }
        }
        return dst;
    }
};

pub fn readDefinitions(io: Io, arena: Allocator, dir: Bytes) !model.Shell {
    var loader = try Loader.open(io, arena, dir);
    defer loader.close();
    return loader.definitions(.catalog);
}

/// Resolve explicit aliases without decoding any images. Repeated entries
/// in a candidate list retain their weighting; missing IDs are not targets.
pub fn resolveAlias(io: Io, arena: Allocator, dir: Bytes, scope: u32, name: Bytes, defined_only: bool) !?u32 {
    const definitions = try readDefinitions(io, arena, dir);
    var aliases = std.mem.reverseIterator(definitions.aliases);
    while (aliases.next()) |alias| {
        if (alias.scope != scope or !std.mem.eql(u8, name, alias.name)) continue;
        var ids = std.mem.tokenizeScalar(u8, alias.candidates, ',');
        var chosen: ?u32 = null;
        var count: u32 = 0;
        var generator: std.Random.DefaultPrng = undefined;
        while (ids.next()) |token| {
            const digits = std.mem.trim(u8, token, " \t");
            if (std.mem.findScalar(u8, digits, '_') != null) continue;
            const id = std.fmt.parseInt(u32, digits, 10) catch continue;
            const candidate = definitions.surfaces.getPtr(id) orelse continue;
            if (defined_only and !candidate.defined) continue;
            count += 1;
            if (count == 2) {
                var seed: u64 = undefined;
                io.random(std.mem.asBytes(&seed));
                generator = .init(seed);
            }
            if (count == 1 or generator.random().uintLessThan(u32, count) == 0) chosen = id;
        }
        if (chosen) |id| return id;
    }
    return definitions.names.get(name);
}

pub fn alphaMode(raw: Bytes) model.Alpha {
    const value = std.mem.trim(u8, raw, " \t");
    if (std.ascii.eqlIgnoreCase(value, "full")) return .full;
    if (std.ascii.eqlIgnoreCase(value, "true") or std.mem.eql(u8, value, "1")) return .self;
    return .key;
}

fn isSurfaceFile(name: Bytes) bool {
    return std.ascii.startsWithIgnoreCase(name, "surfaces") and std.ascii.endsWithIgnoreCase(name, ".txt");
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
    children: ?*Folder = null,

    const Folder = struct { entries: []Entry, mtime: ?Io.Timestamp, checked_draw: u64 };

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

/// A second-chance cache of immutable, decoded source pixels. Evict only
/// between renders: the compositor can borrow several sources at once.
const Images = struct {
    const Saved = struct {
        bitmap: model.Bitmap,
        bytes: usize,
        pixels: usize,
        used: bool = true,
    };

    gpa: Allocator,
    entries: std.array_hash_map.Auto(Loader.CacheKey, Saved) = .empty,
    frame_sizes: std.AutoHashMapUnmanaged(u32, png.Size) = .empty,
    pixels: usize = 0,
    hand: usize = 0,

    fn deinit(self: *Images) void {
        for (self.entries.values()) |item| self.gpa.free(item.bitmap.pixels);
        self.entries.deinit(self.gpa);
        self.frame_sizes.deinit(self.gpa);
    }

    fn trim(self: *Images) void {
        while (self.entries.count() > 4096 or self.pixels > 16 << 20) {
            if (self.hand >= self.entries.count()) self.hand = 0;
            const item = &self.entries.values()[self.hand];
            if (item.used) {
                item.used = false;
                self.hand += 1;
                continue;
            }
            self.pixels -= item.bitmap.pixels.len;
            self.gpa.free(item.bitmap.pixels);
            self.entries.swapRemoveAt(self.hand);
        }
    }
};

/// Case-folded resource lookup shared by Shells and Balloons. All resources
/// use the same no-follow, text, compressed-byte and decoded-pixel limits.
pub const Loader = struct {
    const CacheKey = struct { entry: *Entry, asis: bool, alpha: model.Alpha, paint_black: bool };
    const Mode = enum { render, catalog };

    io: Io,
    arena: Allocator,
    index_arena: ?Allocator = null,
    root: Io.Dir,
    alpha: model.Alpha,
    paint_black: ?bool = null,
    entries: []Entry = &.{},
    images: std.array_hash_map.Auto(u32, *Entry) = .empty,
    masks: std.array_hash_map.Auto(u32, *Entry) = .empty,
    cache: std.AutoHashMapUnmanaged(CacheKey, model.Bitmap) = .empty,
    retained: ?*Live = null,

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

    pub fn balloonText(self: *Loader, name: Bytes) !?Bytes {
        const entry = try Entry.find(self.entries, name) orelse return null;
        const raw = try self.readFile(self.root, entry, 8 << 20, &self.text_left);
        return try @import("balloon/descriptor.zig").decode(self.arena, raw);
    }

    /// Probe root-level artwork names before choosing which image to decode.
    pub fn firstRootName(self: *const Loader, names: []const Bytes) !?Bytes {
        for (names) |name| {
            if (try Entry.find(self.entries, name) != null) return name;
        }
        return null;
    }

    /// Only speculative alternate artwork may be ignored when it is unsafe.
    /// Explicit requests still go through openResource and report the error.
    pub fn pairedImage(self: *const Loader, names: []const Bytes) !?Bytes {
        for (names) |name| {
            const entry = try Entry.find(self.entries, name) orelse continue;
            return if (try self.regularImage(entry)) name else null;
        }
        return null;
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

    pub fn regularImage(self: *const Loader, entry: *const Entry) !bool {
        if (entry.kind != .unknown) return entry.kind == .file;
        const stat = self.root.statFile(self.io, entry.name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied, error.PermissionDenied => return false,
            else => return err,
        };
        return stat.kind == .file;
    }

    fn definitions(self: *Loader, mode: Mode) !model.Shell {
        return self.definitionsWithSources(mode, self.arena, null);
    }

    fn definitionsWithSources(self: *Loader, mode: Mode, arena: Allocator, sources: ?*std.ArrayList(Live.Source)) !model.Shell {
        try self.indexImages(mode);
        // All strings borrowed by the parser and change probe must outlive
        // replacement of the directory index, including converted text.
        const index = self.arena;
        self.arena = arena;
        defer self.arena = index;
        var files: std.ArrayList(model.File) = .empty;
        var surface_bytes: usize = 64 << 20;
        for (self.entries) |*entry| {
            if (entry.kind == .directory) continue;
            const name = entry.name;
            const surfaces = isSurfaceFile(name);
            if (surfaces or (mode == .catalog and std.ascii.eqlIgnoreCase(name, "alias.txt"))) {
                if (files.items.len >= 4096) return error.TooManyShellFiles;
                const text = if (surfaces) blk: {
                    const resource = try self.openResource(self.root, entry, @min(32 << 20, surface_bytes));
                    defer resource.file.close(self.io);
                    if (sources) |list| try list.append(arena, .{ .name = try arena.dupe(u8, name), .size = resource.size, .mtime = resource.mtime });
                    break :blk try charset.text(self.arena, try self.readOpened(resource, &surface_bytes));
                } else try self.readText(entry);
                try files.append(arena, .{ .name = name, .text = text });
            }
        }
        return shell.parse(arena, files.items, self.images.keys());
    }

    fn indexImages(self: *Loader, mode: Mode) !void {
        for (self.entries) |*entry| {
            if (entry.kind == .directory) continue;
            const name = entry.name;
            if (surfaceId(name)) |number| {
                const index = if (std.ascii.endsWithIgnoreCase(name, ".png")) &self.images else &self.masks;
                const slot = try index.getOrPut(self.arena, number);
                // Prefer the canonical spelling over a zero-padded alias.
                if (!slot.found_existing or name.len < slot.value_ptr.*.name.len) slot.value_ptr.* = entry;
            }
        }
        if (mode == .catalog) {
            // Check the winning spelling, not a padded alias shadowed by an
            // unsafe canonical entry. Rendering still reports UnsafeShellPath
            // on explicit requests instead of treating them as missing.
            var i = self.images.count();
            while (i > 0) {
                i -= 1;
                if (!try self.regularImage(self.images.values()[i])) self.images.swapRemoveAt(i);
            }
        }
    }

    fn loadMask(self: *Loader, file: Bytes) !?model.Bitmap {
        // Optional hit maps must never hide an otherwise usable shell.
        // As-is decoding preserves RGB independently of transparency.
        return load(self, self.arena, file, true) catch |err| switch (err) {
            error.FileNotFound,
            error.NotDir,
            error.UnsafeShellPath,
            error.AccessDenied,
            error.InvalidPng,
            error.InvalidImageSize,
            error.FileTooBig,
            error.ImageBudgetExceeded,
            error.TooManyShellFiles,
            error.NameTooLong,
            error.UnexpectedEndOfFile,
            => null,
            else => return err,
        };
    }

    fn scan(self: *Loader, dir: Io.Dir) ![]Entry {
        const index = self.index_arena orelse self.arena;
        var entries: std.ArrayList(Entry) = .empty;
        var it = dir.iterate();
        while (try it.next(self.io)) |item| {
            if (self.entries_left == 0 or item.name.len > self.names_left) return error.TooManyShellFiles;
            self.entries_left -= 1;
            self.names_left -= item.name.len;
            var scratch: [Io.Dir.max_name_bytes]u16 = undefined;
            const key = fold(item.name, &scratch) catch continue; // Non-WTF-8 POSIX filenames.
            try entries.append(index, .{
                .name = try index.dupe(u8, item.name),
                .key = try index.dupe(u16, key),
                .kind = item.kind,
            });
        }
        std.mem.sortUnstable(Entry, entries.items, {}, Entry.less);
        return entries.items;
    }

    const Opened = struct { file: Io.File, size: usize, mtime: Io.Timestamp };

    fn openResource(self: *Loader, dir: Io.Dir, entry: *const Entry, limit: usize) !Opened {
        if (entry.kind != .file and entry.kind != .unknown) return error.UnsafeShellPath;
        const file = try dir.openFile(self.io, entry.name, .{ .follow_symlinks = false, .resolve_beneath = true });
        errdefer file.close(self.io);
        const stat = try file.stat(self.io);
        if (stat.kind != .file) return error.UnsafeShellPath;
        if (stat.size > limit) return error.FileTooBig;
        return .{ .file = file, .size = @intCast(stat.size), .mtime = stat.mtime };
    }

    fn readFile(self: *Loader, dir: Io.Dir, entry: *const Entry, limit: usize, remaining: *usize) !Bytes {
        const resource = try self.openResource(dir, entry, @min(limit, remaining.*));
        defer resource.file.close(self.io);
        return self.readOpened(resource, remaining);
    }

    fn readOpened(self: *Loader, resource: Opened, remaining: *usize) !Bytes {
        const bytes = try self.arena.alloc(u8, resource.size);
        remaining.* -= bytes.len;
        if (try resource.file.readPositionalAll(self.io, bytes, 0) != bytes.len) return error.UnexpectedEndOfFile;
        return bytes;
    }

    pub fn imageSize(self: *Loader, name: Bytes) !png.Size {
        const entry = try Entry.find(self.entries, name) orelse return error.FileNotFound;
        return self.readSize(self.root, entry);
    }

    fn readSize(self: *Loader, dir: Io.Dir, entry: *const Entry) !png.Size {
        const resource = try self.openResource(dir, entry, 64 << 20);
        defer resource.file.close(self.io);
        var header: png.Header = undefined;
        if (self.bytes_left < header.len) return error.FileTooBig;
        self.bytes_left -= header.len;
        if (try resource.file.readPositionalAll(self.io, &header, 0) != header.len) return error.InvalidPng;
        return png.headerSize(&header);
    }

    const empty_size: png.Size = .{ .width = 0, .height = 0 };

    fn extend(size: *png.Size, x: i32, y: i32, part: anytype) void {
        const right = @as(i64, x) + part.width;
        const bottom = @as(i64, y) + part.height;
        if (right > model.Bitmap.max_dimension or bottom > model.Bitmap.max_dimension) return;
        size.width = @intCast(@max(size.width, right));
        size.height = @intCast(@max(size.height, bottom));
    }

    // Measure only the target's own artwork, not its animations. An
    // element0 replaces the numbered PNG just as it does during painting.
    fn partSize(self: *Loader, part: *const model.Surface, remaining: *usize) !png.Size {
        var size = empty_size;
        if (part.elements.len == 0 or part.elements[0].id != 0) {
            if (self.images.get(part.id)) |entry| {
                if (remaining.* == 0) return error.TooManyShellFiles;
                remaining.* -= 1;
                size = try self.readSize(self.root, entry);
            }
        }
        for (part.elements) |e| {
            if (remaining.* == 0) return error.TooManyShellFiles;
            remaining.* -= 1;
            const item = try self.locate(e.file);
            defer if (item.dir.handle != self.root.handle) item.dir.close(self.io);
            const input = try self.readSize(item.dir, item.entry);
            extend(&size, e.x, e.y, try image.dimensions(input, e));
        }
        return size;
    }

    // SSP reserves the right/bottom of all drawing patterns for this pose,
    // even when a hat is off. Probe PNG headers lazily, once per target,
    // and discard the live result together with the artwork on reload.
    fn frameSize(self: *Loader, defs: *const model.Shell, id: u32) !png.Size {
        const pose = defs.surfaces.getPtr(id) orelse return empty_size;
        if (pose.animations.len == 0) return empty_size;
        if (self.retained) |live| if (live.images.frame_sizes.get(id)) |size| return size;
        var size = empty_size;
        var remaining: usize = 4096;
        var parts: std.AutoHashMapUnmanaged(u32, png.Size) = .empty;
        for (pose.animations) |*anim| {
            for (anim.patterns) |*p| {
                const part = renderer.drawingSurface(defs, p) orelse continue;
                const entry = try parts.getOrPut(self.arena, part.id);
                if (!entry.found_existing) {
                    // An unavailable inactive part must not hide the base.
                    // Selecting it still goes through ordinary load errors.
                    entry.value_ptr.* = self.partSize(part, &remaining) catch |err| switch (err) {
                        error.FileNotFound,
                        error.NotDir,
                        error.SurfaceNotFound,
                        error.UnsafeShellPath,
                        error.AccessDenied,
                        error.InvalidPng,
                        error.InvalidImageSize,
                        error.InvalidClipping,
                        error.InvalidScale,
                        error.FileTooBig,
                        error.NameTooLong,
                        => empty_size,
                        else => return err,
                    };
                }
                const part_size = entry.value_ptr.*;
                if (part_size.width != 0 and part_size.height != 0) extend(&size, p.x, p.y, part_size);
            }
        }
        if (self.retained) |live| try live.images.frame_sizes.put(live.images.gpa, id, size);
        return size;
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

    const Resource = struct { dir: Io.Dir, entries: []Entry, entry: *Entry };

    const Parent = struct { dir: Io.Dir, entries: []Entry, name: Bytes, folder: ?*Entry.Folder };

    fn missing(self: *Loader, dir: Io.Dir, folder: ?*Entry.Folder) error{FileNotFound} {
        // A new file below an indexed directory need not change the root.
        // Its first miss can overturn an earlier scope's negative root probe.
        const live = self.retained orelse return error.FileNotFound;
        const child = folder orelse return error.FileNotFound;
        if (live.probe == null or child.checked_draw == live.draw) return error.FileNotFound;
        child.checked_draw = live.draw;
        const stat = dir.stat(self.io) catch return error.FileNotFound;
        if (child.mtime.?.nanoseconds != stat.mtime.nanoseconds) live.probe.?.change = .artwork;
        return error.FileNotFound;
    }

    fn parent(self: *Loader, path: Bytes) !Parent {
        if (path.len == 0 or path.len > 4096 or path[0] == '/' or path[0] == '\\' or
            std.mem.findAny(u8, path, ":\x00") != null) return error.UnsafeShellPath;

        // Open one component at a time beneath an already-open directory. A
        // no-follow flag on a multi-component path protects only its last name.
        var dir = self.root;
        errdefer if (dir.handle != self.root.handle) dir.close(self.io);
        var entries = self.entries;
        var folder: ?*Entry.Folder = null;
        var parts = std.mem.tokenizeAny(u8, path, "/\\");
        var name = parts.next() orelse return error.UnsafeShellPath;
        while (parts.next()) |next| : (name = next) {
            if (std.mem.eql(u8, name, ".")) continue;
            if (std.mem.eql(u8, name, "..")) return error.UnsafeShellPath;
            const part = try Entry.find(entries, name) orelse return self.missing(dir, folder);
            if (part.kind != .directory and part.kind != .unknown) return error.UnsafeShellPath;
            const child = try openDirectory(self.io, dir, part.name);
            if (dir.handle != self.root.handle) dir.close(self.io);
            dir = child;
            if (part.children == null) {
                const index = try (self.index_arena orelse self.arena).create(Entry.Folder);
                index.* = .{
                    .mtime = if (self.retained != null) (try dir.stat(self.io)).mtime else null,
                    .checked_draw = if (self.retained) |live| live.draw else 0,
                    .entries = try self.scan(dir),
                };
                part.children = index;
            }
            folder = part.children;
            entries = folder.?.entries;
        }
        if (std.mem.eql(u8, name, "..") or std.mem.eql(u8, name, ".")) return error.UnsafeShellPath;
        return .{ .dir = dir, .entries = entries, .name = name, .folder = folder };
    }

    /// Enumerate a marker series using exactly the same no-follow directory
    /// walk, ordinal matching and scan budget as an individual frame.
    pub fn siblings(self: *Loader, path: Bytes) ![]const Entry {
        const folder = try self.parent(path);
        defer if (folder.dir.handle != self.root.handle) folder.dir.close(self.io);
        return folder.entries;
    }

    fn locate(self: *Loader, path: Bytes) !Resource {
        const folder = try self.parent(path);
        const dir = folder.dir;
        errdefer if (dir.handle != self.root.handle) dir.close(self.io);
        const entries = folder.entries;
        const name = folder.name;
        const entry = try Entry.find(entries, name) orelse blk: {
            if (dir.handle != self.root.handle or !std.ascii.endsWithIgnoreCase(name, ".png")) return self.missing(dir, folder.folder);
            const id = surfaceId(name) orelse return error.FileNotFound;
            if (self.images.get(id)) |alias| break :blk alias;
            // The compositor may legally omit an absent implicit base. If the
            // index is stale, stop before it can cache an element-only pose.
            if (self.retained) |live| {
                if (live.directoryChange() != .unchanged) return error.SurfaceNotFound;
            }
            return error.FileNotFound;
        };
        return .{ .dir = dir, .entries = entries, .entry = entry };
    }

    pub fn cursor(self: *Loader, path: Bytes) !Bytes {
        if (!std.ascii.endsWithIgnoreCase(path, ".cur") and !std.ascii.endsWithIgnoreCase(path, ".ani")) return error.UnsafeShellPath;
        const item = try self.locate(path);
        defer if (item.dir.handle != self.root.handle) item.dir.close(self.io);
        return self.readFile(item.dir, item.entry, 1 << 20, &self.bytes_left);
    }

    fn load(context: *anyopaque, _: Allocator, path: Bytes, asis: bool) anyerror!model.Bitmap {
        const self: *Loader = @ptrCast(@alignCast(context));
        const item = try self.locate(path);
        const dir = item.dir;
        defer if (dir.handle != self.root.handle) dir.close(self.io);
        const entry = item.entry;
        const entries = item.entries;
        const paint_black = self.paint_black orelse (self.alpha == .key);
        const key: CacheKey = .{ .entry = entry, .asis = asis, .alpha = self.alpha, .paint_black = paint_black };
        if (self.cache.get(key)) |bitmap| return bitmap;
        if (self.cache.count() >= 4096) return error.TooManyShellFiles;
        if (self.retained) |live| {
            if (live.images.entries.getPtr(key)) |saved| {
                // A hit costs the same per-pose budget as the PNG and PNA
                // together, once even when several spellings name the file.
                if (saved.bytes > self.bytes_left) return error.FileTooBig;
                if (saved.pixels > self.pixels_left) return error.ImageBudgetExceeded;
                self.bytes_left -= saved.bytes;
                self.pixels_left -= saved.pixels;
                saved.used = true;
                try self.cache.put(self.arena, key, saved.bitmap);
                return saved.bitmap;
            }
        }
        const before_bytes = self.bytes_left;
        const before_pixels = self.pixels_left;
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
        const allocator = if (self.retained) |live| live.images.gpa else self.arena;
        const bitmap = try image.prepareWithOptions(allocator, data, mask, self.alpha, asis, paint_black);
        if (self.retained) |live| {
            errdefer allocator.free(bitmap.pixels);
            try live.images.entries.put(allocator, key, .{
                .bitmap = bitmap,
                .bytes = before_bytes - self.bytes_left,
                .pixels = before_pixels - self.pixels_left,
            });
            live.images.pixels += bitmap.pixels.len;
        }
        try self.cache.put(self.arena, key, bitmap);
        return bitmap;
    }
};

const testing = std.testing;

fn swatch(arena: Allocator, shade: u8, alpha: u8) !Bytes {
    var pixel = [_]model.Pixel{.{ .r = shade, .g = shade, .b = shade, .a = alpha }};
    return image.encode(arena, .{ .width = 1, .height = 1, .pixels = &pixel });
}

test "shell loader clips signed collisions, sorts IDs after appends and uses scoped mouse options" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "dot.png", .data = try swatch(a, 128, 255) });
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "disable.onmousemove,0\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\collision-sort,ascend
        \\}
        \\surface3-4
        \\{
        \\element0,overlay,dot.png,-4,-2
        \\element1,overlay,dot.png,5,6
        \\collision12,-20,-20,20,20,Body
        \\collisionex1,Old,rect,-4,-2,3,5
        \\}
        \\surface.append4
        \\{
        \\collision1,-4,-2,1,2,Head
        \\}
        \\char2.collisionoption
        \\{
        \\nodrag0,head
        \\nocontextmenu0,HEAD
        \\}
        \\kero.collisionoption
        \\{
        \\nodrag0,Body
        \\}
    });
    var meta: Metadata = .{};
    _ = try renderWithOptions(io, a, root, 4, .{ .scope = 2 }, .{ .metadata = &meta, .no_move = true });
    const head = meta.hit(-3, -1);
    try testing.expectEqualStrings("Head", head.name);
    try testing.expect(head.nodrag and head.nocontextmenu and !head.no_move);
    const body = meta.hit(2, 3);
    try testing.expectEqualStrings("Body", body.name);
    try testing.expect(!body.nodrag and !body.nocontextmenu);
    try testing.expectEqualStrings("", meta.hit(-5, 0).name);
    try testing.expectEqualStrings("", meta.hit(6, 6).name);
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "don't need onmousemove,1\n" });
    _ = try renderWithOptions(io, a, root, 3, .{}, .{ .metadata = &meta });
    const original = meta.hit(-3, -1);
    try testing.expectEqualStrings("Old", original.name);
    try testing.expect(original.no_move and !original.nodrag);
}

test "shell loader evaluates frontmost active animation, bind and replacement base in moved coordinates" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "surface0.png", .data = try swatch(a, 1, 255) });
    try tmp.dir.writeFile(io, .{ .sub_path = "surface1.png", .data = try swatch(a, 2, 255) });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\animation-sort,ascend
        \\}
        \\surface0
        \\{
        \\collision8,0,0,2,2,Base
        \\collision1,0,0,2,2,Later
        \\animation9.interval,bind
        \\animation9.pattern0,overlay,1,0,3,0
        \\animation9.collision1,0,0,2,2,Bind
        \\animation2.interval,never
        \\animation2.pattern0,overlay,1,0,0,0
        \\animation2.pattern1,overlay,-1,0,0,0
        \\animation2.collisionex1,Foreground,rect,0,0,2,2
        \\animation1.interval,bind
        \\animation1.option,background
        \\animation1.pattern0,overlay,1,0,4,0
        \\animation1.collision0,0,0,5,1,Back
        \\animation3.interval,never
        \\animation3.pattern0,base,Other,0,10,10
        \\animation4.interval,never
        \\animation4.pattern0,move,0,0,-8,2
        \\animation8.interval,bind
        \\animation8.pattern0,overlay,-2,0
        \\animation8.pattern1,overlay,1,0,1,0
        \\animation8.collision0,1,0,2,1,Visible
        \\}
        \\surface1
        \\{
        \\name,Other
        \\collision0,0,0,5,1,New
        \\}
    });
    var meta: Metadata = .{};
    const settings: Settings = .{ .metadata = &meta };
    const binds = &[_]u32{ 1, 9 };
    _ = try renderWithOptions(io, a, root, 0, .{ .binds = binds, .frames = &.{.{ .animation = 2, .pattern = 0 }} }, settings);
    try testing.expectEqualStrings("Foreground", meta.hit(0, 0).name);
    _ = try renderWithOptions(io, a, root, 0, .{ .binds = binds, .frames = &.{.{ .animation = 2, .pattern = 1 }} }, settings);
    try testing.expectEqualStrings("Bind", meta.hit(0, 0).name);
    _ = try renderWithOptions(io, a, root, 0, .{ .binds = &.{1} }, settings);
    try testing.expectEqualStrings("Base", meta.hit(0, 0).name);
    try testing.expectEqualStrings("Back", meta.hit(4, 0).name);
    _ = try renderWithOptions(io, a, root, 0, .{ .binds = &.{1}, .frames = &.{
        .{ .animation = 3, .pattern = 0 }, .{ .animation = 4, .pattern = 0 },
    } }, settings);
    try testing.expectEqualStrings("New", meta.hit(-8, 2).name);
    try testing.expectEqualStrings("Back", meta.hit(-4, 2).name);
    try testing.expectEqualStrings("", meta.hit(0, 0).name);
    _ = try renderWithOptions(io, a, root, 0, .{ .binds = &.{8} }, settings);
    try testing.expectEqualStrings("Visible", meta.hit(1, 0).name);
}

test "shell loader matches region masks by original RGB and bounds even for inverted regions" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var pixels = [_]model.Pixel{
        .{ .r = 120, .g = 25, .b = 0, .a = 0 }, .{ .r = 0, .g = 42, .b = 0, .a = 255 },
    };
    try tmp.dir.writeFile(io, .{ .sub_path = "Mask.PNG", .data = try image.encode(a, .{ .width = 2, .height = 1, .pixels = &pixels }) });
    try tmp.dir.writeFile(io, .{ .sub_path = "surface2.png", .data = try swatch(a, 20, 255) });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\collision-sort,descend
        \\}
        \\surface2
        \\{
        \\element1,overlay,surface2.png,3,0
        \\collisionex2,Other,region,mask.png,120,25,0,true
        \\collisionex1,All,rect,0,0,5,1
        \\collisionex3,Specific,region,mask.png,120,25,0
        \\collisionex4,Missing,region,bad.png,0,0,0,true
        \\collisionex5,Unsafe,region,../outside.png,0,0,0,true
        \\}
    });
    var meta: Metadata = .{};
    _ = try renderWithOptions(io, a, root, 2, .{}, .{ .metadata = &meta, .no_move = true });
    try testing.expectEqualStrings("Specific", meta.hit(0, 0).name);
    try testing.expectEqualStrings("Other", meta.hit(1, 0).name);
    try testing.expectEqualStrings("All", meta.hit(2, 0).name);
    try testing.expect(meta.hit(0, 0).no_move);
}

test "shell aliases select only defined surfaces in their own scope" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    // A definition lookup indexes PNG names but never decodes any pixels.
    try tmp.dir.writeFile(io, .{ .sub_path = "surface7.png", .data = "not an image" });
    try tmp.dir.writeFile(io, .{ .sub_path = "alias.txt", .data = "char2.surface.alias\n{\nLegacy,[7]\n}\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\surface3
        \\{
        \\name,Smile
        \\}
        \\sakura.surface.alias
        \\{
        \\Wave,[8, 7]
        \\}
        \\kero.surface.alias
        \\{
        \\Wave,[3]
        \\}
    });
    try testing.expectEqual(@as(?u32, 7), try resolveAlias(io, a, root, 0, "Wave", false));
    try testing.expectEqual(@as(?u32, 3), try resolveAlias(io, a, root, 1, "Wave", true));
    try testing.expectEqual(@as(?u32, 3), try resolveAlias(io, a, root, 2, "Smile", true));
    try testing.expectEqual(@as(?u32, null), try resolveAlias(io, a, root, 2, "Wave", false));
    try testing.expectEqual(@as(?u32, 7), try resolveAlias(io, a, root, 2, "Legacy", false));
    try testing.expectEqual(@as(?u32, null), try resolveAlias(io, a, root, 2, "Legacy", true));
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

test "mixed-case surface blocks dress the selected poses and retain the original hit names" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "Body.png", .data = try swatch(a, 30, 255) });
    try tmp.dir.writeFile(io, .{ .sub_path = "surface4.png", .data = try swatch(a, 90, 255) });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\DESCRIPT
        \\{
        \\Version,1
        \\}
        \\Surface0,SuRfAcE2
        \\{
        \\Element0,base,Body.png,0,0
        \\Collision0,0,0,1,1,Head
        \\}
        \\SURFACE.Append0-2,!Surface2
        \\{
        \\Animation51.Interval,bind
        \\Animation51.Pattern0,bind,4,2,0,0
        \\Animation51.CollisionEx0,HatPin,rect,0,0,1,1
        \\}
    });
    var meta: Metadata = .{};
    const settings: Settings = .{ .metadata = &meta, .alpha = "full" };
    const worn: model.Selection = .{ .binds = &.{51} };
    const dressed = try renderWithOptions(io, a, root, 0, worn, settings);
    try testing.expectEqual(90, dressed.bitmap.at(0, 0).r);
    try testing.expectEqualStrings("HatPin", meta.hit(0, 0).name);
    const bare = try renderWithOptions(io, a, root, 0, .{}, settings);
    try testing.expectEqual(30, bare.bitmap.at(0, 0).r);
    try testing.expectEqualStrings("Head", meta.hit(0, 0).name);
    const excluded = try renderWithOptions(io, a, root, 2, worn, settings);
    try testing.expectEqual(30, excluded.bitmap.at(0, 0).r);
    try testing.expectError(error.SurfaceNotFound, renderWithOptions(io, a, root, 1, worn, settings));
}

test "inactive clothes reserve the pose canvas without decoding their pixels or moving the base anchor" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const outfit = try model.Bitmap.init(a, 3, 2);
    @memset(outfit.pixels, .{ .r = 99, .g = 0, .b = 0, .a = 255 });
    try tmp.dir.writeFile(io, .{ .sub_path = "surface0.png", .data = try swatch(a, 42, 255) });
    try tmp.dir.writeFile(io, .{ .sub_path = "surface0001.png", .data = try image.encode(a, outfit) });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\Surface0
        \\{
        \\animation1.interval,bind
        \\animation1.pattern0,bind,1,0,2,1
        \\animation1.collision0,2,1,5,3,Hat
        \\animation2.interval,bind
        \\animation2.pattern0,add,Scarf,0,0,2
        \\animation3.interval,never
        \\animation3.pattern0,base,1,0,100,100
        \\animation3.pattern1,overlay,999,0,100,100
        \\}
        \\Surface2
        \\{
        \\name,Scarf
        \\element0,base,surface0001.png,0,0,--clipping,0,0,2,1,--scaling,100%,200%
        \\}
    });
    var definitions: model.Shell = undefined;
    const live = try Live.open(io, gpa, root, .catalog, &definitions);
    defer live.deinit();
    var meta: Metadata = .{};
    const settings: Settings = .{ .metadata = &meta, .alpha = "full" };
    live.loader.pixels_left = 1;
    const bare = try live.render(a, &definitions, "", 0, .{}, settings);
    try testing.expectEqual(5, bare.bitmap.width);
    try testing.expectEqual(4, bare.bitmap.height);
    try testing.expectEqual(1, meta.layout.base_width);
    try testing.expectEqual(1, meta.layout.base_height);
    try testing.expectEqual(0, bare.bitmap.at(4, 2).a);
    try testing.expectEqualStrings("", meta.hit(4, 2).name);
    live.loader.pixels_left = 7;
    const hat = try live.render(a, &definitions, "", 0, .{ .binds = &.{1} }, settings);
    try testing.expectEqual(5, hat.bitmap.width);
    try testing.expectEqual(4, hat.bitmap.height);
    try testing.expectEqual(99, hat.bitmap.at(4, 2).r);
    try testing.expectEqualStrings("Hat", meta.hit(4, 2).name);
    const plain = try live.render(a, &definitions, "", 1, .{}, settings);
    try testing.expectEqual(3, plain.bitmap.width);
    try testing.expectEqual(2, plain.bitmap.height);
    try tmp.dir.writeFile(io, .{ .sub_path = "surface0001.png", .data = try swatch(a, 99, 255) });
    live.discardImages();
    const resized = try live.render(a, &definitions, "", 0, .{}, settings);
    try testing.expectEqual(3, resized.bitmap.width);
    try testing.expectEqual(4, resized.bitmap.height);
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
        try testing.expectEqual(2, out.bitmap.width);
        for (case.shades, 0..) |shade, x| try testing.expectEqual(shade, out.bitmap.at(@intCast(x), 0).r);
        if (case.shades.len == 1) try testing.expectEqual(0, out.bitmap.at(1, 0).a);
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

test "warm Shell sources respect alpha changes and still charge companion mask pixels" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "surface0.png", .data = try swatch(a, 80, 255) });
    try tmp.dir.writeFile(io, .{ .sub_path = "surface0.pna", .data = try swatch(a, 100, 255) });
    var defs: model.Shell = undefined;
    const live = try Live.open(io, gpa, root, .catalog, &defs);
    defer live.deinit();
    const layers: model.Selection = .{ .defaults = false };
    const full = try live.render(a, &defs, "seriko.use_self_alpha,full", 0, layers, .{});
    try testing.expectEqual(255, full.bitmap.at(0, 0).a);
    const masked = try live.render(a, &defs, "", 0, layers, .{});
    try testing.expectEqual(100, masked.bitmap.at(0, 0).a);
    live.loader.pixels_left = 1;
    try testing.expectError(error.ImageBudgetExceeded, live.render(a, &defs, "", 0, layers, .{}));
}

test "only surfaces files have the larger Shell text allowance" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const file = try tmp.dir.createFile(io, "surfaces-extra.txt", .{});
    defer file.close(io);
    const header = "surface5\n{\nname,Hidden\n}\n//";
    try file.writePositionalAll(io, header, 0);
    try file.setLength(io, (8 << 20) + 1);
    const defs = try readDefinitions(io, a, root);
    try testing.expectEqual(5, defs.names.get("Hidden").?);
    const desc = try tmp.dir.createFile(io, "descript.txt", .{});
    defer desc.close(io);
    try desc.setLength(io, (8 << 20) + 1);
    try testing.expectError(error.FileTooBig, render(io, a, root, 5, .{}, null));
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
