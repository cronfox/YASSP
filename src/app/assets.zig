//! Local developer requests. Programs never choose a publication source or
//! NAR filename. Only the supervisor may approve and start a file operation.
const std = @import("std");
const t = @import("../live_types.zig");
const n = @import("../nar/types.zig");
const surface = @import("../surface.zig");
const sm = @import("../surface/model.zig");
const png = @import("../surface/png.zig");
const library = @import("../library.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const testing = std.testing;
const path = std.fs.path;
const eql = std.mem.eql;

pub const Request = union(enum) {
    nar,
    manifests,
    dropped: Bytes,
    dump: Dump,
};

pub const max_pending = 8;

pub const Pending = struct {
    generation: ?u64,
    callback: Bytes,
    depth: u8,
};

/// The completion ID is independent of output validation: a rejected local
/// dump still has to release the Ghost waiting for its count.
pub fn dumpCallback(args: []const Bytes) ?Bytes {
    if (args.len < 7 or !eql(u8, args[1], "dumpsurface")) return null;
    const id = args[6];
    if (id.len > 1024 or std.mem.trim(u8, id, " \t").len == 0) return null;
    for (id) |c| if (std.ascii.isControl(c)) return null;
    return id;
}

pub const PendingList = struct {
    slots: [max_pending]?Pending = @splat(null),

    pub fn deinit(self: *PendingList, gpa: Allocator) void {
        for (self.slots) |slot| if (slot) |item| gpa.free(item.callback);
    }

    pub fn waiting(self: *const PendingList, generation: u64) bool {
        for (&self.slots) |*slot| if (slot.*) |item| {
            if (item.generation == generation) return true;
        };
        return false;
    }

    pub fn submit(self: *PendingList, a: Allocator, bridge: *@import("../relay.zig").Bridge, req: Request, generation: ?u64, callback: Bytes, depth: u8) !void {
        for (&self.slots, 0..) |*slot, i| {
            if (slot.* != null) continue;
            const owned = try bridge.gpa.dupe(u8, callback);
            errdefer bridge.gpa.free(owned);
            const payload = try @import("../relay.zig").encode(a, req);
            try bridge.signal(a, .{ .kind = .asset_request, .scope = @intCast(i), .depth = depth, .target = payload });
            slot.* = .{ .generation = generation, .callback = owned, .depth = depth };
            return;
        }
        return error.PackageBusy;
    }

    pub fn execute(self: *PendingList, a: Allocator, stage: *@import("../stage.zig").Stage, args: []const Bytes, depth: u8, developer: bool) !void {
        if (args.len < 2 or stage.player.external) return;
        const subject = args[1];
        const bridge = stage.bridge;
        const decision = bridge.config.permissions().decide(.export_assets, stage.player.authority);
        if (decision == .deny or (decision == .confirm and (!developer or bridge.config.headless))) return error.AccessDenied;
        if (bridge.config.headless and eql(u8, subject, "createnar")) return error.DialogUnavailable;
        if (args.len == 2 and eql(u8, subject, "createnar"))
            return self.submit(a, bridge, .nar, stage.generation, "", depth);
        if (args.len == 2 and eql(u8, subject, "createupdatedata"))
            return self.submit(a, bridge, .manifests, stage.generation, "", depth);
        if (!eql(u8, subject, "dumpsurface") or args.len < 5 or args.len > 8) return error.InvalidDump;
        const scope = try std.fmt.parseUnsigned(u32, args[3], 10);
        const prefix = if (args.len >= 6 and args[5].len != 0) args[5] else "surface";
        const callback = if (args.len >= 7 and args[6].len != 0) dumpCallback(args) orelse return error.InvalidDump else "";
        if (!validPrefix(prefix) or args[4].len > 16384) return error.InvalidDump;
        for (args[4]) |c| if (std.ascii.isControl(c)) return error.InvalidDump;
        const native = try @import("../wine/paths.zig").host(bridge.io, a, bridge.config.wine_prefix, args[2]);
        const directory = try outputPath(a, stage.g.root, stage.g.master, native);
        var actor: t.Actor = .{ .scope = scope };
        try stage.outfit.wardrobe.apply(a, &actor);
        try self.submit(a, bridge, .{ .dump = .{
            .directory = directory,
            .prefix = prefix,
            .selector = args[4],
            .shell = stage.info.shell.path,
            .alpha = stage.g.alpha,
            .paint_black = stage.g.paint_black,
            .scope = scope,
            .binds = actor.binds,
            .unbinds = actor.unbinds,
            .zero = args.len == 8 and eql(u8, args[7], "1"),
        } }, if (callback.len == 0) stage.generation else null, callback, depth);
    }
};

fn validPrefix(prefix: Bytes) bool {
    return prefix.len <= 241 and n.component(prefix);
}

/// Return only a path relative to the initiating Ghost. Relative SakuraScript
/// paths start in ghost/master. Never normalize a traversal into a valid path.
fn outputPath(a: Allocator, root: Bytes, master: Bytes, raw: Bytes) !Bytes {
    if (raw.len == 0 or raw.len > 4096) return error.UnsafePath;
    const native = try a.dupe(u8, raw);
    std.mem.replaceScalar(u8, native, if (path.sep == '/') '\\' else '/', path.sep);
    const target = if (path.isAbsolute(native)) native else try path.join(a, &.{ master, native });
    if (target.len < root.len or (target.len != root.len and target[root.len] != path.sep)) return error.UnsafePath;
    if (!library.samePath(root, target[0..root.len])) return error.UnsafePath;
    const tail = target[root.len..];
    var it = std.mem.tokenizeScalar(u8, tail, path.sep);
    var parts: std.ArrayList(Bytes) = .empty;
    while (it.next()) |part| {
        if (eql(u8, part, ".")) continue;
        if (!n.component(part) or parts.items.len >= 64) return error.UnsafePath;
        try parts.append(a, part);
    }
    return if (parts.items.len == 0) "" else path.join(a, parts.items);
}

fn openDestination(io: Io, root: Bytes, relative: Bytes) !Io.Dir {
    if (path.isAbsolute(relative)) return error.UnsafePath;
    var dir = try Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false });
    errdefer dir.close(io);
    var parts = std.mem.tokenizeScalar(u8, relative, path.sep);
    while (parts.next()) |part| {
        if (!n.component(part)) return error.UnsafePath;
        dir.createDir(io, part, if (Io.File.Permissions.has_executable_bit) .fromMode(0o700) else .default_dir) catch |err| switch (err) {
            error.PathAlreadyExists => {},
            else => return err,
        };
        if (@import("builtin").os.tag == .windows) {
            const stat = try dir.statFile(io, part, .{ .follow_symlinks = false });
            if (stat.kind != .directory or @backingInt(stat.permissions) & 0x400 != 0) return error.UnsafePath;
        }
        const child = try dir.openDir(io, part, .{ .follow_symlinks = false });
        dir.close(io);
        dir = child;
    }
    return dir;
}

/// The composed canvas includes the negative extents of inactive animations.
/// Compact in place; the PNG encoder consumes straight RGBA with no stride.
fn fromZero(a: Allocator, canvas: sm.Canvas) !sm.Bitmap {
    if (canvas.x == 0 and canvas.y == 0) return canvas.bitmap;
    const src = canvas.bitmap;
    const width = std.math.cast(u32, @as(i64, src.width) + canvas.x) orelse return error.InvalidImageSize;
    const height = std.math.cast(u32, @as(i64, src.height) + canvas.y) orelse return error.InvalidImageSize;
    if (width == 0 or height == 0) return error.InvalidImageSize;
    const dx: u32 = @intCast(@max(canvas.x, 0));
    const dy: u32 = @intCast(@max(canvas.y, 0));
    const sx: u32 = @intCast(-@as(i64, @min(canvas.x, 0)));
    const sy: u32 = @intCast(-@as(i64, @min(canvas.y, 0)));
    const dst: sm.Bitmap = if (dx == 0 and dy == 0)
        .{ .width = width, .height = height, .pixels = src.pixels[0 .. @as(usize, width) * height] }
    else
        try sm.Bitmap.init(a, width, height);
    if (dx != 0 or dy != 0) @memset(dst.pixels, .{ .r = 0, .g = 0, .b = 0, .a = 0 });
    for (0..height - dy) |y| {
        std.mem.copyForwards(sm.Pixel, dst.pixels[(dy + y) * width + dx ..][0 .. width - dx], src.pixels[(sy + y) * src.width + sx ..][0 .. width - dx]);
    }
    return dst;
}

pub const Dump = struct {
    directory: Bytes,
    prefix: Bytes = "surface",
    shell: Bytes,
    selector: Bytes,
    scope: u32,
    zero: bool = false,
    binds: []const u32 = &.{},
    unbinds: []const u32 = &.{},
    alpha: ?Bytes = null,
    paint_black: ?bool = null,

    pub fn run(self: Dump, io: Io, a: Allocator, gpa: Allocator, root: Bytes, stop: *const std.atomic.Value(bool)) !usize {
        if (!validPrefix(self.prefix)) return error.UnsafePath;
        if (self.selector.len == 0 or stop.load(.acquire)) return 0;
        // The live wardrobe already applied defaults (including disable.bind).
        // Only the startup animation still needs to be selected per surface.
        var batch = try surface.Batch.open(io, a, self.shell, .{ .scope = self.scope, .binds = self.binds, .unbinds = self.unbinds, .defaults = false }, .{ .alpha = self.alpha, .paint_black = self.paint_black });
        defer batch.close();
        const ids = try @import("../surface/shell.zig").exportIds(a, &batch.definitions, self.selector);
        if (ids.len == 0 or stop.load(.acquire)) return 0;
        const dir = try openDestination(io, root, self.directory);
        defer dir.close(io);
        var image = std.heap.ArenaAllocator.init(gpa);
        defer image.deinit();
        var count: usize = 0;
        var failure: ?anyerror = null;
        var remaining: usize = 1 << 30;
        for (ids) |id| {
            if (stop.load(.acquire)) break;
            defer _ = image.reset(.{ .retain_with_limit = 1 << 20 });
            self.writeOne(io, image.allocator(), &batch, dir, id, &remaining) catch |err| {
                if (failure == null) failure = err;
                switch (err) {
                    error.PackageTooLarge, error.NoSpaceLeft, error.OutOfMemory, error.AccessDenied, error.ReadOnlyFileSystem => break,
                    else => continue,
                }
            };
            count += 1;
        }
        // A mixed batch still returns the number of committed images.
        if (count == 0) if (failure) |err| return err;
        return count;
    }

    fn writeOne(self: Dump, io: Io, a: Allocator, batch: *surface.Batch, dir: Io.Dir, id: u32, remaining: *usize) !void {
        const name = try a.print("{s}{d}.png", .{ self.prefix, id });
        if (!n.component(name)) return error.UnsafePath;
        var output: @import("../explorer/publish/outputs.zig") = .{ .io = io, .a = a };
        defer output.deinit();
        const file = try output.stage(dir, name, false);
        const canvas = try batch.render(a, id, .startup);
        const bytes = try png.encode(a, if (self.zero) try fromZero(a, canvas) else canvas.bitmap);
        if (bytes.len > remaining.*) return error.PackageTooLarge;
        try file.writeStreamingAll(io, bytes);
        try output.publish();
        remaining.* -= bytes.len;
    }
};

test "asset export selects defined and raw surfaces separately, clips negative coordinates and skips existing PNGs" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "shell/master");
    const shell = try tmp.dir.realPathFileAlloc(io, "shell/master", a);
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/master/surfaces.txt", .data =
        \\surface1
        \\{
        \\element0,overlay,surface3.png,-1,0
        \\element1,overlay,surface3.png,1,0
        \\}
        \\surface2
        \\{
        \\element0,overlay,missing.png,0,0
        \\}
    });
    var pixels = [_]sm.Pixel{.{ .r = 0, .g = 25, .b = 70, .a = 255 }};
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/master/surface3.png", .data = try png.encode(a, .{ .width = 1, .height = 1, .pixels = &pixels }) });
    var stop = std.atomic.Value(bool).init(false);
    var dump: Dump = .{ .directory = "ghost/master/pics", .selector = "__system_surface_defined__", .shell = shell, .alpha = "full", .scope = 0 };
    try testing.expectEqual(1, try dump.run(io, a, testing.allocator, root, &stop));
    const full = try tmp.dir.readFileAlloc(io, "ghost/master/pics/surface1.png", a, .limited(4096));
    try testing.expectEqual(3, (try png.decode(a, full)).bitmap.width);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "ghost/master/pics/surface3.png", .{}));
    dump.selector = "__system_surface_all__";
    dump.zero = true;
    try testing.expectEqual(1, try dump.run(io, a, testing.allocator, root, &stop));
    try testing.expectEqualSlices(u8, full, try tmp.dir.readFileAlloc(io, "ghost/master/pics/surface1.png", a, .limited(4096)));
    try tmp.dir.access(io, "ghost/master/pics/surface3.png", .{});
    dump.selector = "!3,0-4,1";
    dump.prefix = "cut";
    try testing.expectEqual(1, try dump.run(io, a, testing.allocator, root, &stop));
    const cut = (try png.decode(a, try tmp.dir.readFileAlloc(io, "ghost/master/pics/cut1.png", a, .limited(4096)))).bitmap;
    try testing.expectEqual(2, cut.width);
    try testing.expectEqual(0, cut.at(0, 0).a);
    try testing.expectEqual(70, cut.at(1, 0).b);
    // The first pass failed to render the missing part; subsequent passes
    // must not report the old PNG as a newly created file.
    dump.selector = "1";
    try testing.expectError(error.PathAlreadyExists, dump.run(io, a, testing.allocator, root, &stop));
    dump.selector = "";
    try testing.expectEqual(0, try dump.run(io, a, testing.allocator, root, &stop));
    dump.selector = "3";
    dump.prefix = "stopped";
    stop.store(true, .release);
    try testing.expectEqual(0, try dump.run(io, a, testing.allocator, root, &stop));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "ghost/master/pics/stopped3.png", .{}));
}

test "asset export respects disabled wardrobe defaults and keeps the startup animation still" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const descriptor =
        \\charset,UTF-8
        \\seriko.use_self_alpha,1
        \\disable.bind,1
        \\sakura.bindgroup4.name,Hat,Blue
        \\sakura.bindgroup4.default,1
    ;
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = descriptor });
    try tmp.dir.writeFile(io, .{ .sub_path = "surfaces.txt", .data =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\animation4.interval,bind
        \\animation4.pattern0,overlay,1,0,0,0
        \\animation8.interval,runonce
        \\animation8.pattern0,overlay,2,0,1,0
        \\}
    });
    for ([_]u8{ 25, 105, 180 }, 0..) |shade, id| {
        var pixels = [_]sm.Pixel{.{ .r = shade, .g = 0, .b = 0, .a = 255 }};
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("surface{d}.png", .{id}), .data = try png.encode(a, .{ .width = 1, .height = 1, .pixels = &pixels }) });
    }
    const wardrobe = try @import("../stage/wardrobe.zig").Wardrobe.init(a, descriptor);
    var actor: t.Actor = .{ .scope = 0 };
    try wardrobe.apply(a, &actor);
    var stop = std.atomic.Value(bool).init(false);
    const dump: Dump = .{ .directory = "out", .shell = root, .scope = actor.scope, .selector = "0", .binds = actor.binds, .unbinds = actor.unbinds };
    try testing.expectEqual(1, try dump.run(io, a, testing.allocator, root, &stop));
    const output = (try png.decode(a, try tmp.dir.readFileAlloc(io, "out/surface0.png", a, .limited(4096)))).bitmap;
    try testing.expectEqual(2, output.width);
    try testing.expectEqual(25, output.at(0, 0).r);
    try testing.expectEqual(180, output.at(1, 0).r);
}

test "asset export rejects traversal, sibling roots, streams and symlinked destination ancestors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "pack/ghost/master");
    const root = try tmp.dir.realPathFileAlloc(io, "pack", a);
    const master = try tmp.dir.realPathFileAlloc(io, "pack/ghost/master", a);
    for ([_]Bytes{ "", "../private", "..\\private", "C:pic", "//host/share", "a\\..\\b", try a.print("{s}2/pics", .{root}) }) |unsafe|
        try testing.expectError(error.UnsafePath, outputPath(a, root, master, unsafe));
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ "ghost", "master", "画像" }), try outputPath(a, root, master, ".\\画像"));
    try testing.expectEqualStrings("pics", try outputPath(a, root, master, try std.fs.path.join(a, &.{ root, "pics" })));
    for ([_]Bytes{ "../x", "file:stream", "\\a", "file\nname" }) |prefix| try testing.expect(!validPrefix(prefix));
    if (@import("builtin").os.tag == .windows) return;
    try tmp.dir.symLink(io, "..", "pack/bad", .{});
    if (openDestination(io, root, "bad/escaped")) |dir| {
        dir.close(io);
        return error.UnsafeSymlinkFollowed;
    } else |_| {}
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "escaped", .{}));
}
