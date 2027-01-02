//! Desktop effects never consume a guest path. Decode from one bounded,
//! no-follow read, then publish a private, metadata-free copy when allowed.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const t = @import("../live_types.zig");
const wx = @import("../ui/wx.zig");
const dialogs = @import("../ui/dialogs.zig");
const lang = @import("../i18n.zig");
const png = @import("../surface/png.zig");
const model = @import("../surface/model.zig");
const Pixel = model.Pixel;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;
const Mode = enum { center, tile, stretch, @"stretch-x", @"stretch-y", span };

fn clean(value: Bytes) bool {
    const view = std.unicode.Utf8View.init(value) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        0...31, 127...159, 0x061c, 0x200e, 0x200f, 0x2028...0x202e, 0x2066...0x2069 => return false,
        else => {},
    };
    return true;
}

fn supported(path: Bytes) bool {
    if (path.len > 4096 or !clean(path)) return false;
    for ([_]Bytes{ ".png", ".jpg", ".jpeg", ".bmp" }) |suffix|
        if (std.ascii.endsWithIgnoreCase(path, suffix)) return true;
    return false;
}

pub const Request = struct {
    path: Bytes,
    mode: Mode = .center,
    drop: bool = false,
    at: u64 = 0,

    pub fn script(args: []const Bytes, now: u64) ?Request {
        if (args.len > 2) return null;
        const path = if (args.len == 0) "" else args[0];
        if (path.len != 0 and !supported(path)) return null;
        const mode: Mode = if (args.len < 2 or args[1].len == 0) .center else std.meta.stringToEnum(Mode, args[1]) orelse return null;
        return .{ .path = path, .mode = mode, .at = now };
    }

    pub fn dropped(path: Bytes, now: u64) ?Request {
        if (!supported(path) or !local(path)) return null;
        return .{ .path = path, .drop = true, .at = now };
    }

    pub fn result(self: Request, a: Allocator, changed: bool, charset: Bytes) !?t.Event {
        if (!changed or !self.drop or dropped(self.path, self.at) == null) return null;
        @import("../charset.zig").check(self.path, charset) catch return null;
        return .{
            .id = "OnWallpaperChange",
            .refs = try a.dupe(?Bytes, &.{self.path}),
            .external = true,
            .confidential = true,
        };
    }

    pub fn apply(self: Request, io: Io, a: Allocator, host: Host) !bool {
        return self.applyWith(io, a, host, wx.wallpaper() orelse return false, dialogs.confirmWallpaper);
    }

    fn applyWith(self: Request, io: Io, a: Allocator, host: Host, api: *const wx.Wallpaper, comptime confirm: anytype) !bool {
        if (!clean(host.root) or api.available() != 1) return false;
        const reset = self.path.len == 0;
        if (reset and self.drop) return false;
        const path = if (reset) "" else try host.resolve(a, self);
        if (!clean(path)) return error.UnsafePath;
        const image = if (reset) null else try Image.read(io, a, path, api);
        if (self.drop) {
            const img = image.?;
            const details = try a.print("{s}\n{d} × {d}  ({s})\n\n{s}", .{ path, img.width, img.height, @tagName(self.mode), host.root });
            if (!try confirm(details)) return false;
        }

        var changed = false;
        defer if (!changed) dialogs.alert(lang.text(.wallpaper_failed));
        if (image) |img| {
            var snapshot = try Snapshot.create(io, a, host.base, img);
            defer snapshot.finish(io, changed);
            changed = api.apply(snapshot.path.ptr, @tagName(self.mode).ptr, img.width, img.height) == 1;
        } else {
            changed = api.apply(null, "center", 0, 0) == 1;
            if (changed) Snapshot.clear(io, host.base);
        }
        return changed;
    }
};

fn local(path: Bytes) bool {
    if (windows) return std.fs.path.parsePathWindows(u8, path).kind == .drive_absolute;
    return std.fs.path.isAbsolutePosix(path) and !std.mem.startsWith(u8, path, "//") and std.mem.findScalar(u8, path, '\\') == null;
}

fn inside(path: Bytes, root: Bytes) bool {
    return root.len != 0 and path.len > root.len and path[root.len] == std.fs.path.sep and
        @import("../library.zig").samePath(path[0..root.len], root);
}

pub const Host = struct {
    base: Bytes,
    exe: Bytes,
    root: Bytes,
    installed: []const t.Pack,

    fn trusted(self: Host, path: Bytes) bool {
        if (inside(path, self.root)) return true;
        for (self.installed) |pack| if (inside(path, pack.path)) return true;
        return false;
    }

    fn resolve(self: Host, a: Allocator, req: Request) !Bytes {
        if (!supported(req.path)) return error.UnsafePath;
        if (req.drop) return if (local(req.path)) req.path else error.UnsafePath;
        const normalized = try a.dupe(u8, req.path);
        std.mem.replaceScalar(u8, normalized, '\\', std.fs.path.sep);
        std.mem.replaceScalar(u8, normalized, '/', std.fs.path.sep);
        const name = std.mem.cutPrefix(u8, normalized, "." ++ std.fs.path.sep_str) orelse normalized;
        if (name.len != normalized.len and local(name)) return error.UnsafePath;
        const absolute = local(name);
        const offset: usize = if (!absolute) 0 else if (windows) 3 else 1;
        var parts = std.mem.splitScalar(u8, name[offset..], std.fs.path.sep);
        while (parts.next()) |part| if (!@import("../nar/types.zig").component(part)) return error.UnsafePath;
        if (absolute) return if (self.trusted(name)) name else error.UnsafePath;
        // SSP's executable-relative names map to the data root on split
        // installs. Neither base itself grants arbitrary filesystem access.
        for ([_]Bytes{ std.fs.path.dirname(self.exe) orelse "", self.base }) |base| {
            if (!local(base)) continue;
            const path = try std.fs.path.join(a, &.{ base, name });
            if (self.trusted(path)) return path;
        }
        return error.UnsafePath;
    }
};

fn directory(io: Io, path: Bytes) !Io.Dir {
    if (!local(path)) return error.UnsafePath;
    var parts = std.fs.path.componentIterator(path);
    const openComponent = @import("../platform/directory.zig").open;
    var dir = try openComponent(io, .cwd(), parts.root() orelse return error.UnsafePath, .{ .absolute_walk = true });
    errdefer dir.close(io);
    var depth: usize = 0;
    while (parts.next()) |part| {
        depth += 1;
        if (depth > 64 or !@import("../nar/types.zig").component(part.name)) return error.UnsafePath;
        const next = try openComponent(io, dir, part.name, .{ .absolute_walk = true, .verify_identity = true });
        dir.close(io);
        dir = next;
    }
    return dir;
}

fn dimensions(w: u32, h: u32) !png.Size {
    if (w == 0 or h == 0 or w > 16384 or h > 16384 or @as(u64, w) * h > 16 * 1024 * 1024) return error.InvalidImage;
    return .{ .width = w, .height = h };
}

// Check the actual frame size before allowing the native JPEG decoder to
// allocate. Reject unsupported coding modes rather than skipping their SOF.
pub fn jpegSize(bytes: Bytes) !png.Size {
    if (!std.mem.startsWith(u8, bytes, "\xff\xd8") or !std.mem.endsWith(u8, bytes, "\xff\xd9")) return error.InvalidImage;
    var rest = bytes[2..];
    while (rest.len >= 4 and rest[0] == 0xff) {
        if (rest[1] == 0xff) {
            rest = rest[1..];
            continue;
        }
        const len = std.mem.readInt(u16, rest[2..4], .big);
        if (len < 2 or len > rest.len - 2) return error.InvalidImage;
        switch (rest[1]) {
            0xc0, 0xc1, 0xc2 => {
                if (len < 11 or rest[4] != 8 or len != 8 + 3 * @as(usize, rest[9])) return error.InvalidImage;
                return dimensions(std.mem.readInt(u16, rest[7..9], .big), std.mem.readInt(u16, rest[5..7], .big));
            },
            0xc4, 0xdb, 0xdd, 0xe0...0xef, 0xfe => rest = rest[2 + @as(usize, len) ..],
            else => return error.InvalidImage,
        }
    }
    return error.InvalidImage;
}

const Image = struct {
    width: u32,
    height: u32,
    pixels: []Pixel,

    fn read(io: Io, a: Allocator, path: Bytes, api: ?*const wx.Wallpaper) !Image {
        const dir = try directory(io, std.fs.path.dirname(path) orelse return error.UnsafePath);
        defer dir.close(io);
        const name = std.fs.path.basename(path);
        if (!@import("../nar/types.zig").component(name)) return error.UnsafePath;
        const before = try dir.statFile(io, name, .{ .follow_symlinks = false });
        if (before.kind != .file or before.nlink != 1 or (windows and @backingInt(before.permissions) & 0x400 != 0)) return error.UnsafePath;
        const file = try dir.openFile(io, name, .{ .follow_symlinks = false });
        defer file.close(io);
        const info = try file.stat(io);
        if (info.kind != .file or info.nlink != 1 or info.inode != before.inode) return error.UnsafePath;
        if (info.size == 0 or info.size > 32 << 20) return error.InvalidImage;
        const bytes = try a.alloc(u8, @intCast(info.size));
        defer a.free(bytes);
        if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return error.InvalidImage;
        if (std.ascii.endsWithIgnoreCase(name, ".bmp")) return bitmap(a, bytes);
        if (std.ascii.endsWithIgnoreCase(name, ".png")) {
            if (bytes.len < @sizeOf(png.Header)) return error.InvalidImage;
            const size = try png.headerSize(bytes[0..@sizeOf(png.Header)]);
            _ = try dimensions(size.width, size.height);
            const img = (try png.decode(a, bytes)).bitmap;
            return .{ .width = img.width, .height = img.height, .pixels = img.pixels };
        }
        const size = try jpegSize(bytes);
        const native = api orelse return error.InvalidImage;
        const pixels = try a.alloc(Pixel, size.width * size.height);
        if (native.jpeg(bytes.ptr, bytes.len, size.width, size.height, std.mem.sliceAsBytes(pixels).ptr) != 1) return error.InvalidImage;
        return .{ .width = size.width, .height = size.height, .pixels = pixels };
    }

    fn bitmap(a: Allocator, bytes: Bytes) !Image {
        if (bytes.len < 54 or !std.mem.startsWith(u8, bytes, "BM") or
            std.mem.readInt(u32, bytes[2..6], .little) != bytes.len or
            std.mem.readInt(u32, bytes[14..18], .little) != 40 or
            std.mem.readInt(u16, bytes[26..28], .little) != 1 or
            std.mem.readInt(u32, bytes[30..34], .little) != 0) return error.InvalidImage;
        const offset = std.mem.readInt(u32, bytes[10..14], .little);
        const width = std.mem.readInt(u32, bytes[18..22], .little);
        const height = std.mem.readInt(i32, bytes[22..26], .little);
        const size = try dimensions(width, @abs(height));
        const step: usize = switch (std.mem.readInt(u16, bytes[28..30], .little)) {
            24 => 3,
            32 => 4,
            else => return error.InvalidImage,
        };
        const stride = std.mem.alignForward(usize, width * step, 4);
        if (offset < 54 or offset > bytes.len or stride * size.height > bytes.len - offset) return error.InvalidImage;
        const pixels = try a.alloc(Pixel, width * size.height);
        for (0..size.height) |y| {
            const row = bytes[offset + stride * (if (height > 0) size.height - y - 1 else y) ..];
            for (pixels[y * width ..][0..width], 0..) |*p, x| {
                const src = row[x * step ..];
                p.* = .{ .r = src[2], .g = src[1], .b = src[0], .a = 255 };
            }
        }
        return .{ .width = width, .height = size.height, .pixels = pixels };
    }
};

// Two exclusive profile slots: never overwrite the current desktop's file
// before a successful change. A failed request only discards its own copy.
const Snapshot = struct {
    const names = [_]Bytes{ ".yassp-wallpaper-0.bmp", ".yassp-wallpaper-1.bmp" };
    const marker = "YASSP wallpaper v1";
    dir: Io.Dir,
    index: usize,
    path: [:0]const u8,

    fn create(io: Io, a: Allocator, base: Bytes, image: Image) !Snapshot {
        const dir = try directory(io, base);
        errdefer dir.close(io);
        for (names, 0..) |name, index| {
            const file = dir.createFile(io, name, .{
                .exclusive = true,
                .permissions = if (windows) .default_file else .fromMode(0o600),
            }) catch |err| switch (err) {
                error.PathAlreadyExists => continue,
                else => return err,
            };
            errdefer dir.deleteFile(io, name) catch {};
            defer file.close(io);
            var header: [54]u8 = @splat(0);
            @memcpy(header[0..2], "BM");
            const size = 4 * image.width * image.height;
            std.mem.writeInt(u32, header[2..6], @intCast(header.len + size + marker.len), .little);
            std.mem.writeInt(u32, header[10..14], header.len, .little);
            std.mem.writeInt(u32, header[14..18], 40, .little);
            std.mem.writeInt(u32, header[18..22], image.width, .little);
            std.mem.writeInt(u32, header[22..26], image.height, .little);
            std.mem.writeInt(u16, header[26..28], 1, .little);
            std.mem.writeInt(u16, header[28..30], 32, .little);
            std.mem.writeInt(u32, header[34..38], size, .little);
            try file.writeStreamingAll(io, &header);
            const row = try a.alloc(u8, 4 * image.width);
            defer a.free(row);
            for (0..image.height) |i| {
                const y = image.height - i - 1;
                for (image.pixels[y * image.width ..][0..image.width], 0..) |pixel, x| {
                    for ([_]u8{ pixel.b, pixel.g, pixel.r }, 0..) |c, j|
                        row[4 * x + j] = @intCast((@as(u16, c) * pixel.a + 127) / 255);
                    row[4 * x + 3] = 255;
                }
                try file.writeStreamingAll(io, row);
            }
            try file.writeStreamingAll(io, marker);
            try file.sync(io);
            return .{ .dir = dir, .index = index, .path = try std.fs.path.joinZ(a, &.{ base, name }) };
        }
        return error.WallpaperCacheFull;
    }

    fn discard(io: Io, dir: Io.Dir, name: Bytes) void {
        const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch return;
        if (stat.kind != .file or stat.nlink != 1 or stat.size < 54 + marker.len) return;
        {
            const file = dir.openFile(io, name, .{ .follow_symlinks = false }) catch return;
            defer file.close(io);
            var tail: [marker.len]u8 = undefined;
            if ((file.readPositionalAll(io, &tail, stat.size - tail.len) catch return) != tail.len or !std.mem.eql(u8, &tail, marker)) return;
        }
        dir.deleteFile(io, name) catch {};
    }

    fn finish(self: Snapshot, io: Io, success: bool) void {
        defer self.dir.close(io);
        discard(io, self.dir, names[if (success) 1 - self.index else self.index]);
    }

    fn clear(io: Io, base: Bytes) void {
        const dir = directory(io, base) catch return;
        defer dir.close(io);
        for (names) |name| discard(io, dir, name);
    }
};

const TestDesktop = struct {
    const api: wx.Wallpaper = .{ .available = available, .jpeg = jpeg, .apply = apply };

    fn available() callconv(.c) c_int {
        return 1;
    }

    fn jpeg(_: [*]const u8, _: usize, _: u32, _: u32, _: [*]u8) callconv(.c) c_int {
        unreachable; // The fixture uses PNG only.
    }

    fn apply(path: ?[*:0]const u8, mode: [*:0]const u8, width: u32, height: u32) callconv(.c) c_int {
        const placement = std.mem.span(mode);
        if (path) |p| return @intFromBool(width == 1 and height == 1 and std.mem.endsWith(u8, std.mem.span(p), ".bmp") and
            (std.mem.eql(u8, placement, "tile") or std.mem.eql(u8, placement, "center")));
        return @intFromBool(width == 0 and height == 0 and std.mem.eql(u8, placement, "center"));
    }

    fn decline(_: Bytes) !bool {
        return false;
    }

    fn approveImage(details: Bytes) !bool {
        return std.mem.find(u8, details, "art.png") != null and std.mem.find(u8, details, "1 × 1") != null;
    }

    fn setup(io: Io, a: Allocator, dir: Io.Dir) !Host {
        const base = try dir.realPathFileAlloc(io, ".", a);
        var pixels = [_]Pixel{.{ .r = 17, .g = 18, .b = 19, .a = 255 }};
        const data = try png.encode(a, .{ .width = 1, .height = 1, .pixels = &pixels });
        try dir.writeFile(io, .{ .sub_path = "art.png", .data = data });
        return .{ .base = base, .exe = try std.fs.path.join(a, &.{ base, "yassp" }), .root = base, .installed = &.{} };
    }
};

test "wallpaper scripts set and reset directly but desktop drops still prompt" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const host = try TestDesktop.setup(io, a, tmp.dir);
    const script = Request.script(&.{ "art.png", "tile" }, 0).?;
    const reset = Request.script(&.{}, 0).?;
    try testing.expect(try script.applyWith(io, a, host, &TestDesktop.api, TestDesktop.decline));
    const snapshot = try tmp.dir.realPathFileAlloc(io, Snapshot.names[0], a);
    try testing.expectEqual(17, (try Image.read(io, a, snapshot, null)).pixels[0].r);
    try testing.expect(try reset.applyWith(io, a, host, &TestDesktop.api, TestDesktop.decline));
    try testing.expectError(error.FileNotFound, Image.read(io, a, snapshot, null));

    const drop = Request.dropped(try tmp.dir.realPathFileAlloc(io, "art.png", a), 0).?;
    try testing.expect(!try drop.applyWith(io, a, host, &TestDesktop.api, TestDesktop.decline));
    try testing.expectError(error.FileNotFound, Image.read(io, a, snapshot, null));
    try testing.expect(try drop.applyWith(io, a, host, &TestDesktop.api, TestDesktop.approveImage));
}

test "invalid wallpaper drops cannot reset or replace an existing snapshot" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const host = try TestDesktop.setup(io, a, tmp.dir);
    const drop = Request.dropped(try tmp.dir.realPathFileAlloc(io, "art.png", a), 0).?;
    try testing.expect(try drop.applyWith(io, a, host, &TestDesktop.api, TestDesktop.approveImage));
    const snapshot = try tmp.dir.realPathFileAlloc(io, Snapshot.names[0], a);
    const empty: Request = .{ .drop = true, .path = "" };
    try testing.expect(!try empty.applyWith(io, a, host, &TestDesktop.api, TestDesktop.approveImage));
    const relative: Request = .{ .drop = true, .path = "art.png" };
    try testing.expectError(error.UnsafePath, relative.applyWith(io, a, host, &TestDesktop.api, TestDesktop.approveImage));
    try tmp.dir.writeFile(io, .{ .sub_path = "art.png", .data = "broken" });
    try testing.expectError(error.InvalidImage, drop.applyWith(io, a, host, &TestDesktop.api, TestDesktop.approveImage));
    try testing.expectEqual(17, (try Image.read(io, a, snapshot, null)).pixels[0].r);
}

test "wallpaper confines script paths to installed images, rejects links and snapshots the bytes approved" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "ghost/A");
    const root = try tmp.dir.realPathFileAlloc(io, "ghost/A", a);
    const host: Host = .{ .base = base, .exe = try std.fs.path.join(a, &.{ base, "yassp" }), .root = root, .installed = &.{} };
    var pixels = [_]Pixel{.{ .r = 17, .g = 18, .b = 19, .a = 255 }};
    const data = try png.encode(a, .{ .width = 1, .height = 1, .pixels = &pixels });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/A/art.png", .data = data });
    try tmp.dir.writeFile(io, .{ .sub_path = "private.png", .data = data });
    const outside = try tmp.dir.realPathFileAlloc(io, "private.png", a);
    const absolute = try tmp.dir.realPathFileAlloc(io, "ghost/A/art.png", a);
    const path = try host.resolve(a, .{ .path = "ghost\\A\\art.png" });
    try testing.expectEqualStrings(absolute, path);
    try testing.expectEqualStrings(absolute, try host.resolve(a, .{ .path = absolute }));
    try testing.expectEqualStrings(absolute, try host.resolve(a, .{ .path = ".\\ghost\\A\\art.png" }));
    try testing.expectEqualStrings(outside, try host.resolve(a, .{ .path = outside, .drop = true }));
    for ([_]Bytes{ outside, "ghost/A/../../private.png", "ghost/A/NUL.png", "ghost/A/art.png:copy.png", "https://example.com/x.png" }) |bad| {
        try testing.expectError(error.UnsafePath, host.resolve(a, .{ .path = bad }));
    }
    if (!windows) {
        try tmp.dir.symLink(io, "../../private.png", "ghost/A/link.png", .{});
        const link = try host.resolve(a, .{ .path = "ghost/A/link.png" });
        try testing.expectError(error.UnsafePath, Image.read(io, a, link, null));
    }
    const image = try Image.read(io, a, path, null);
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/A/art.png", .data = data[0 .. data.len - 1] });
    try testing.expectError(error.InvalidPng, Image.read(io, a, path, null));
    const snapshot = try Snapshot.create(io, a, base, image);
    snapshot.finish(io, true);
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/A/fake.png", .data = "not an image" });
    try testing.expectError(error.InvalidImage, Image.read(io, a, try host.resolve(a, .{ .path = "ghost/A/fake.png" }), null));
    const rejected = try Snapshot.create(io, a, base, image);
    rejected.finish(io, false);
    try testing.expectError(error.FileNotFound, Image.read(io, a, rejected.path, null));
    const copy = try Image.read(io, a, snapshot.path, null);
    try testing.expectEqualDeep(pixels[0], copy.pixels[0]);
    Snapshot.clear(io, base);
    try testing.expectError(error.FileNotFound, Image.read(io, a, snapshot.path, null));
}

test "wallpaper rejects malformed placement or image headers and never treats invalid input as a reset" {
    for ([_][]const Bytes{ &.{}, &.{""}, &.{ "", "" } }) |args| try testing.expect((Request.script(args, 0) orelse return error.ExpectedReset).path.len == 0);
    for ([_]Bytes{ "center", "tile", "stretch", "stretch-x", "stretch-y", "span" }) |name| {
        const command = Request.script(&.{ "photo.jpg", name }, 0) orelse return error.MissingPlacement;
        try testing.expectEqualStrings(name, @tagName(command.mode));
    }
    for ([_][]const Bytes{ &.{ "photo.png", "span", "--more" }, &.{ "photo.png", "fill" }, &.{"file.exe"}, &.{"a\n.png"}, &.{"a\x00.png"} }) |args| try testing.expect(Request.script(args, 0) == null);
    try testing.expectError(error.InvalidImage, jpegSize("\xff\xd8\xff\xc0\x00\x11\x08\x00\x02\xff\xff\xff\xd9"));
    try testing.expectError(error.InvalidImage, Image.bitmap(testing.allocator, "BMnot a bitmap"));
}

test "wallpaper event contains the original single drop path only on successful applicable changes" {
    const path = if (windows) "C:\\Public\\夏.png" else "/public/夏.png";
    const dropped = Request.dropped(path, 10) orelse return error.MissingDrop;
    try testing.expect(Request.dropped("a.png\x01b.png", 10) == null);
    try testing.expect(Request.dropped("file:///x.png", 10) == null);
    try testing.expect(Request.dropped("", 10) == null);
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try testing.expect(try dropped.result(a, false, "UTF-8") == null);
    try testing.expect(try dropped.result(a, true, "ASCII") == null);
    try testing.expect(try (Request.script(&.{path}, 10).?).result(a, true, "UTF-8") == null);
    try testing.expect(try (Request.script(&.{}, 10).?).result(a, true, "UTF-8") == null);
    const ev = try dropped.result(a, true, "CP932") orelse return error.MissingEvent;
    try testing.expectEqualStrings("OnWallpaperChange", ev.id);
    try testing.expectEqual(1, ev.refs.len);
    try testing.expectEqualStrings(path, ev.refs[0].?);
    try testing.expect(ev.confidential and ev.external);
}
