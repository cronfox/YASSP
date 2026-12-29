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
    balloon: bool = false,
    /// Explicit dress and banner names always use PNG/PNR rules.
    filename: ?[]const u8 = null,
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
        if (entry.path.len == 0) return 0;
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
        // Only the decoded pixels must survive the native callback boundary.
        const gpa = self.scratch.child_allocator;
        const input = files.readThumbnail(gpa, entry.ghost_dir, entry.filename, entry.balloon) catch |err| blk: {
            if (err != error.FileNotFound or entry.ghost_dir.len == 0) return err;
            break :blk try files.readThumbnail(gpa, "", entry.filename, entry.balloon);
        };
        const bytes = input.bytes;
        defer gpa.free(bytes);
        const size = if (input.format == .jpeg)
            try @import("../desktop/wallpaper.zig").jpegSize(bytes)
        else if (bytes.len >= @sizeOf(png.Header))
            try png.headerSize(bytes[0..@sizeOf(png.Header)])
        else
            return error.InvalidPng;
        if (size.width > 4096 or size.height > 4096 or size.width * size.height > 4 << 20)
            return error.ImageBudgetExceeded;
        const a = self.scratch.allocator();
        if (input.format == .jpeg) {
            // Reuse the bridge's in-memory wxJPEGHandler, not its desktop actions.
            const native = wx.wallpaper() orelse return error.DecoderUnavailable;
            const bitmap = try Bitmap.init(a, size.width, size.height);
            if (native.jpeg(bytes.ptr, bytes.len, size.width, size.height, std.mem.sliceAsBytes(bitmap.pixels).ptr) != 1)
                return error.InvalidImage;
            return bitmap;
        }
        if (entry.balloon and input.format == .pnr) return png.decodePnr(a, bytes);
        return image_io.prepare(a, bytes, null, if (input.format == .pnr) .key else .full, false);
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
    // Unrelated JPEGs in the descriptor directory must not mask the
    // package PNG, even when decoding JPEG is supported by the desktop.
    try tmp.dir.writeFile(io, .{ .sub_path = "Ghost/Other/thumbnail.jpg", .data = "\xff\xd8\xff\xd9" });
    try tmp.dir.writeFile(io, .{ .sub_path = "Ghost/Other/thumbnail.jpeg", .data = "\xff\xd8\xff\xd9" });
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

test "thumbnail: JPEG selection respects package precedence, named rows and frame limits without wx" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var provider = Provider.init(io, testing.allocator);
    defer provider.deinit();
    const package = Source{ .path = root, .balloon = true };

    // Single-component SOF headers only: the size gate must run before a
    // native decoder or output allocation is needed, even in a headless test.
    const frame = "\xff\xd8\xff\xc0\x00\x0b\x08";
    const tail = "\x01\x01\x11\x00\xff\xd9";
    try tmp.dir.writeFile(io, .{ .sub_path = "Thumbnail.JPEG", .data = frame ++ "\x08\x00\x08\x01" ++ tail });
    try testing.expectError(error.ImageBudgetExceeded, provider.open(package));
    try testing.expectError(error.FileNotFound, provider.open(.{ .path = root }));
    try testing.expectError(error.FileNotFound, provider.open(.{ .path = root, .balloon = true, .filename = "thumbnail.png" }));
    try testing.expectError(error.UnsafePath, provider.open(.{ .path = root, .filename = "Thumbnail.JPEG" }));

    try tmp.dir.writeFile(io, .{ .sub_path = "thumbnail.jpg", .data = "\xff\xd8\xff\xe0\xff\xff\xff\xd9" });
    try testing.expectError(error.InvalidImage, provider.open(package));
    try tmp.dir.writeFile(io, .{ .sub_path = "thumbnail.jpg", .data = frame ++ "\x00\x01\x00\x01" ++ tail });
    try testing.expectError(error.DecoderUnavailable, provider.open(package));
    try tmp.dir.writeFile(io, .{ .sub_path = "thumbnail.pnr", .data = try swatch(a, 71) });
    const keyed = try provider.open(package);
    try testing.expectEqual(0, keyed.pixels[0].a);
    try tmp.dir.writeFile(io, .{ .sub_path = "thumbnail.png", .data = frame ++ "\x00\x01\x10\x01" ++ tail });
    try testing.expectError(error.ImageBudgetExceeded, provider.open(package));
    try testing.expectError(error.InvalidPng, provider.open(.{ .path = root, .filename = "thumbnail.png" }));
    try testing.expectError(error.InvalidPng, provider.open(.{ .path = root }));

    const source = provider.bind(&.{package});
    var image: wx.c.YasspThumbnailImage = undefined;
    try testing.expectEqual(0, source.load.?(source.context, 0, &image));
    try testing.expect(image.rgba == null and image.width == 0 and image.height == 0);
}

test "thumbnail: a linked JPEG is not a missing candidate" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "balloon");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.jpg", .data = "\xff\xd8" });
    try tmp.dir.symLink(io, "../outside.jpg", "balloon/thumbnail.jpg", .{});
    const root = try tmp.dir.realPathFileAlloc(io, "balloon", testing.allocator);
    defer testing.allocator.free(root);
    var provider = Provider.init(io, testing.allocator);
    defer provider.deinit();
    try testing.expectError(error.UnsafePath, provider.open(.{ .path = root, .balloon = true }));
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
