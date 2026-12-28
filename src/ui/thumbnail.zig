//! Synchronous, local previews. Each native popup or Explorer owns its provider.
const std = @import("std");
const wx = @import("wx.zig");
const Assets = @import("../balloon/inline/assets.zig");
const png = @import("../surface/png.zig");
const image_io = @import("../surface/image.zig");
const Bitmap = @import("../surface/model.zig").Bitmap;

pub const Source = struct {
    path: []const u8 = "",
    ghost_dir: []const u8 = "",
    filename: []const u8 = "thumbnail.png",
};

pub const Provider = struct {
    io: std.Io,
    scratch: std.heap.ArenaAllocator,
    entries: []const Source = &.{},

    pub fn init(io: std.Io, gpa: std.mem.Allocator) Provider {
        return .{ .io = io, .scratch = .init(gpa) };
    }

    pub fn deinit(self: *Provider) void {
        self.scratch.deinit();
    }

    /// Borrows the rows and strings until rebind or deinit. Pixels are valid
    /// until the next load (including a miss) or deinit.
    pub fn bind(self: *Provider, entries: []const Source) wx.c.YasspThumbnails {
        self.entries = entries;
        return .{ .context = self, .load = load };
    }

    fn load(context: ?*anyopaque, index: usize, out: [*c]wx.c.YasspThumbnailImage) callconv(.c) c_int {
        const self: *Provider = @ptrCast(@alignCast(context.?));
        _ = self.scratch.reset(.free_all);
        out.* = .{ .rgba = null, .width = 0, .height = 0 };
        if (index >= self.entries.len) return 0;
        const entry = self.entries[index];
        if (entry.path.len == 0 or entry.filename.len == 0) return 0;
        const bitmap = self.open(entry) catch {
            _ = self.scratch.reset(.free_all);
            return 0;
        };
        out.* = .{
            .rgba = std.mem.sliceAsBytes(bitmap.pixels).ptr,
            .width = bitmap.width,
            .height = bitmap.height,
        };
        return 1;
    }

    fn open(self: *Provider, entry: Source) !Bitmap {
        var files = try Assets.open(self.io, entry.path);
        defer files.close();
        if (entry.ghost_dir.len != 0) {
            var buf: [4096]u8 = undefined;
            const path = try std.fmt.bufPrint(&buf, "{s}/{s}", .{ entry.ghost_dir, entry.filename });
            return self.read(&files, path) catch |err| switch (err) {
                error.FileNotFound => self.read(&files, entry.filename),
                else => err,
            };
        }
        return self.read(&files, entry.filename);
    }

    fn read(self: *Provider, files: *Assets, path: []const u8) !Bitmap {
        // Return compressed bytes immediately; only the decoded pixels need
        // to survive across the native callback boundary.
        const gpa = self.scratch.child_allocator;
        var keyed = std.ascii.endsWithIgnoreCase(path, ".pnr");
        const bytes = files.readThumbnail(gpa, path) catch |err| blk: {
            if (err != error.FileNotFound or keyed) return err;
            // Only a validated .png can reach this fallback.
            var buf: [4096]u8 = undefined;
            const alternative = try std.fmt.bufPrint(&buf, "{s}.pnr", .{path[0 .. path.len - 4]});
            keyed = true;
            break :blk try files.readThumbnail(gpa, alternative);
        };
        defer gpa.free(bytes);
        if (bytes.len < @sizeOf(png.Header)) return error.InvalidPng;
        const size = try png.headerSize(bytes[0..@sizeOf(png.Header)]);
        if (size.width > 4096 or size.height > 4096 or size.width * size.height > 4 << 20)
            return error.ImageBudgetExceeded;
        return image_io.prepare(self.scratch.allocator(), bytes, null, if (keyed) .key else .full, false);
    }
};

const testing = std.testing;

fn swatch(a: std.mem.Allocator, red: u8) ![]const u8 {
    var pixels = [_]@import("../surface/model.zig").Pixel{
        .{ .r = red, .g = 2, .b = 3, .a = 127 },
        .{ .r = 4, .g = 5, .b = 6, .a = 255 },
    };
    return png.encode(a, .{ .width = 2, .height = 1, .pixels = &pixels });
}

test "thumbnail: the descriptor folder wins before package fallback, even for a keyed image" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var provider = Provider.init(io, testing.allocator);
    defer provider.deinit();
    const source = provider.bind(&.{
        .{ .path = root },
        .{ .path = root, .ghost_dir = "Ghost/Master" },
        .{ .path = root, .ghost_dir = "Ghost/Other" },
    });
    var image: wx.c.YasspThumbnailImage = undefined;
    try tmp.dir.createDirPath(io, "Ghost/Master");
    try tmp.dir.createDirPath(io, "Ghost/Other");
    try tmp.dir.writeFile(io, .{ .sub_path = "Ghost/Master/Thumbnail.PNG", .data = try swatch(a, 18) });
    try testing.expectEqual(0, source.load.?(source.context, 0, &image));
    try testing.expectEqual(0, source.load.?(source.context, 2, &image));
    try tmp.dir.writeFile(io, .{ .sub_path = "THUMBNAIL.PNG", .data = try swatch(a, 23) });
    try testing.expectEqual(1, source.load.?(source.context, 1, &image));
    try testing.expectEqual(2, image.width);
    try testing.expectEqual(1, image.height);
    try testing.expectEqualSlices(u8, &.{ 18, 2, 3, 127, 4, 5, 6, 255 }, image.rgba[0..8]);
    try testing.expectEqual(1, source.load.?(source.context, 2, &image));
    try testing.expectEqual(23, image.rgba[0]);
    try tmp.dir.writeFile(io, .{ .sub_path = "Ghost/Other/thumbnail.PNR", .data = try swatch(a, 42) });
    try testing.expectEqual(1, source.load.?(source.context, 2, &image));
    try testing.expectEqual(0, image.rgba[3]);
    try tmp.dir.writeFile(io, .{ .sub_path = "Ghost/Other/thumbnail.png", .data = "bad" });
    try testing.expectEqual(0, source.load.?(source.context, 2, &image));
}

test "thumbnail: a missing PNG can use a keyed PNR, including a named dress image" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "Art");
    const data = try swatch(a, 19);
    try tmp.dir.writeFile(io, .{ .sub_path = "thumbnail.PNR", .data = data });
    try tmp.dir.writeFile(io, .{ .sub_path = "Art/Hat.PNR", .data = data });
    var provider = Provider.init(io, testing.allocator);
    defer provider.deinit();
    const source = provider.bind(&.{ .{ .path = root }, .{ .path = root, .filename = "art\\hat.pnr" } });
    var image: wx.c.YasspThumbnailImage = undefined;
    for (0..2) |index| {
        try testing.expectEqual(1, source.load.?(source.context, index, &image));
        try testing.expectEqual(0, image.rgba[3]);
        try testing.expectEqualSlices(u8, &.{ 4, 5, 6, 255 }, image.rgba[4..8]);
    }
}

test "thumbnail: invalid rows, corrupt art and escapes clear a previous dress preview" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "shell/art");
    const data = try swatch(a, 31);
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/thumbnail.png", .data = data });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/art/Hat.PNG", .data = data });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.png", .data = data });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/bad.png", .data = data[0 .. data.len - 1] });
    const root = try tmp.dir.realPathFileAlloc(io, "shell", a);
    const outside = try tmp.dir.realPathFileAlloc(io, "outside.png", a);
    var provider = Provider.init(io, testing.allocator);
    defer provider.deinit();
    const rows = [_]Source{
        .{ .path = root, .filename = "ART\\hat.png" },
        .{ .path = root, .filename = "bad.png" },
        .{ .path = root, .filename = "../outside.png" },
        .{ .path = root, .filename = outside },
        .{ .path = root, .filename = "" },
        .{ .path = outside },
        .{},
    };
    const source = provider.bind(&rows);
    var image: wx.c.YasspThumbnailImage = undefined;
    for (1..rows.len + 1) |index| {
        try testing.expectEqual(1, source.load.?(source.context, 0, &image));
        try testing.expectEqual(31, image.rgba[0]);
        try testing.expectEqual(0, source.load.?(source.context, index, &image));
        try testing.expect(image.rgba == null and image.width == 0 and image.height == 0);
    }
}

test "thumbnail: PNR fallback cannot follow a linked file or directory" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "shell");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.pnr", .data = try swatch(a, 17) });
    try tmp.dir.symLink(io, "../outside.pnr", "shell/thumbnail.pnr", .{});
    try tmp.dir.symLink(io, "..", "shell/alias", .{ .is_directory = true });
    const root = try tmp.dir.realPathFileAlloc(io, "shell", a);
    var provider = Provider.init(io, testing.allocator);
    defer provider.deinit();
    const source = provider.bind(&.{ .{ .path = root }, .{ .path = root, .filename = "alias/outside.pnr" } });
    var image: wx.c.YasspThumbnailImage = undefined;
    try testing.expectEqual(0, source.load.?(source.context, 0, &image));
    try testing.expectEqual(0, source.load.?(source.context, 1, &image));
}
