//! Private packaged fonts for one frame. Only validated, bounded package
//! reads reach native code; never ask the font mapper to open a script path.
const std = @import("std");
const Assets = @import("inline/assets.zig");
const t = @import("../live_types.zig");
const Bytes = t.Bytes;
const Allocator = std.mem.Allocator;
const Files = @This();
const windows = @import("builtin").os.tag == .windows;
const Native = if (windows) Gdi else Linux;

const max_fonts = 8;
entries: [max_fonts]Entry = undefined,
len: usize = 0,
const Entry = struct { path: Bytes, family: Bytes, native: Native };

pub fn deinit(self: *Files) void {
    for (self.entries[0..self.len]) |entry| entry.native.close();
}

fn indexFor(self: *const Files, path: Bytes) ?usize {
    for (self.entries[0..self.len], 0..) |*entry, i| if (std.mem.eql(u8, path, entry.path)) return i;
    return null;
}

/// Borrow installed-only lists unchanged. Never forward a missing filename
/// to a font mapper, even if none of the requested files loaded.
pub fn families(self: *const Files, arena: Allocator, requested: Bytes) !Bytes {
    if (std.mem.findScalar(u8, requested, '.') == null) return requested;
    var it = std.mem.tokenizeScalar(u8, requested, ',');
    while (it.next()) |raw| {
        if (Assets.fontFile(std.mem.trim(u8, raw, " \t"))) break;
    } else return requested;

    it.reset();
    var emitted: [max_fonts]bool = @splat(false);
    var first: ?Bytes = null;
    var list: std.ArrayList(u8) = .empty;
    while (it.next()) |raw| {
        const name = std.mem.trim(u8, raw, " \t");
        if (name.len == 0) continue;
        const family = if (Assets.fontFile(name)) blk: {
            const i = self.indexFor(name) orelse continue;
            if (emitted[i]) continue;
            emitted[i] = true;
            break :blk self.entries[i].family;
        } else name;
        if (first == null) {
            first = family;
            continue;
        }
        if (list.items.len == 0) try list.appendSlice(arena, first.?);
        try list.append(arena, ',');
        try list.appendSlice(arena, family);
    }
    return if (list.items.len == 0) first orelse "" else list.items;
}

pub fn load(self: *Files, io: std.Io, arena: Allocator, master: Bytes, balloon: Bytes, spans: []const t.Span) !void {
    var loader: Loader = .{ .files = self, .io = io, .arena = arena, .paths = &.{ master, balloon } };
    defer loader.deinit();
    for (spans) |*span| {
        if (!span.style.local_fonts) continue;
        try loader.add(span.style.name orelse continue);
    }
}

/// Use a separate Files from script spans: descriptor paths are relative to
/// the balloon only. As with load, requested names must outlive the frame.
pub fn loadBalloon(self: *Files, io: std.Io, arena: Allocator, balloon: Bytes, requested: []const Bytes) !void {
    var loader: Loader = .{ .files = self, .io = io, .arena = arena, .paths = &.{balloon} };
    defer loader.deinit();
    for (requested) |names| try loader.add(names);
}

const Loader = struct {
    files: *Files,
    io: std.Io,
    arena: Allocator,
    paths: []const Bytes,
    roots: [2]?Assets = @splat(null),
    // Inherited lists repeat on choices and captions. Count failures once,
    // so repetition cannot starve later candidates.
    attempted: [32]Bytes = undefined,
    attempts: usize = 0,

    fn deinit(self: *Loader) void {
        for (&self.roots) |*root| if (root.*) |*dir| dir.close();
    }

    fn add(self: *Loader, names: Bytes) !void {
        const files = self.files;
        var choices = std.mem.tokenizeScalar(u8, names, ',');
        candidate: while (choices.next()) |raw| {
            if (self.attempts == self.attempted.len or files.len == files.entries.len) return;
            const path = std.mem.trim(u8, raw, " \t");
            if (!Assets.fontFile(path)) continue;
            for (self.attempted[0..self.attempts]) |previous| {
                if (std.mem.eql(u8, previous, path)) continue :candidate;
            }
            if (files.indexFor(path) != null) continue; // loaded by an earlier batch
            if (self.attempts == 0) {
                for (self.paths, 0..) |root, i| {
                    // Static CLI paths can be relative. Resolve the host's
                    // package root only on the first private font request.
                    if (root.len == 0) continue;
                    const absolute = if (self.paths.len == 1 and !std.fs.path.isAbsolute(root))
                        try std.Io.Dir.cwd().realPathFileAlloc(self.io, root, self.arena)
                    else
                        root;
                    self.roots[i] = Assets.open(self.io, absolute) catch |err| switch (err) {
                        error.Canceled => return err,
                        else => null,
                    };
                }
            }
            self.attempted[self.attempts] = path;
            self.attempts += 1;
            for (&self.roots) |*root| {
                const dir = if (root.*) |*d| d else continue;
                var buf: [512]u8 = undefined;
                var family: Bytes = undefined;
                const native = blk: {
                    const bytes = dir.readFont(self.arena, path) catch |err| switch (err) {
                        error.OutOfMemory, error.Canceled => return err,
                        else => continue,
                    };
                    // Release the large temporary allocation before retaining
                    // the small name, so an arena can reuse the font buffer.
                    defer self.arena.free(bytes);
                    family = familyName(bytes, &buf) orelse continue;
                    break :blk Native.open(bytes) orelse continue;
                };
                errdefer native.close();
                files.entries[files.len] = .{ .path = path, .family = try self.arena.dupe(u8, family), .native = native };
                files.len += 1;
                break;
            }
        }
    }
};

// TrueType/OpenType name ID 1 (Windows/Unicode UTF-16BE). The native
// rasterizer remains responsible for parsing the actual glyph data.
fn familyName(bytes: Bytes, buf: *[512]u8) ?Bytes {
    if (bytes.len < 12) return null;
    // A filename selects the first face. Table offsets stay relative to the
    // start of the collection, not to that face's offset table.
    const offset: usize = if (std.mem.eql(u8, bytes[0..4], "ttcf")) blk: {
        const extra: usize = switch (std.mem.readInt(u32, bytes[4..8], .big)) {
            0x10000 => 0,
            0x20000 => 12, // DSIG fields
            else => return null,
        };
        const faces: usize = std.mem.readInt(u32, bytes[8..12], .big);
        if (faces == 0 or faces > 512 or 12 + faces * 4 + extra > bytes.len) return null;
        const first = std.mem.readInt(u32, bytes[12..16], .big);
        if (first < 12 + faces * 4 + extra) return null;
        break :blk first;
    } else 0;
    if (offset > bytes.len or bytes.len - offset < 12) return null;
    const face = bytes[offset..];
    if (std.mem.readInt(u32, face[0..4], .big) != 0x10000 and !std.mem.eql(u8, face[0..4], "OTTO")) return null;
    const count = std.mem.readInt(u16, face[4..6], .big);
    if (count > 512 or count > (face.len - 12) / 16) return null;
    for (0..count) |i| {
        const table = face[12 + i * 16 ..][0..16];
        if (!std.mem.eql(u8, table[0..4], "name")) continue;
        const start = std.mem.readInt(u32, table[8..12], .big);
        const size = std.mem.readInt(u32, table[12..16], .big);
        if (size < 6 or start > bytes.len or size > bytes.len - start) return null;
        const data = bytes[start..][0..size];
        const names: usize = std.mem.readInt(u16, data[2..4], .big);
        const strings: usize = std.mem.readInt(u16, data[4..6], .big);
        if (strings < 6 + names * 12 or strings > data.len) return null;
        for (0..names) |j| {
            const rec = data[6 + j * 12 ..][0..12];
            const platform = std.mem.readInt(u16, rec[0..2], .big);
            if ((platform != 0 and platform != 3) or std.mem.readInt(u16, rec[6..8], .big) != 1) continue;
            const len = std.mem.readInt(u16, rec[8..10], .big);
            const pos = strings + std.mem.readInt(u16, rec[10..12], .big);
            if (len == 0 or len > 256 or len % 2 != 0 or pos + len > data.len) continue;
            var units: [128]u16 = undefined;
            for (units[0 .. len / 2], 0..) |*unit, k| unit.* = std.mem.nativeToLittle(u16, std.mem.readInt(u16, data[pos + k * 2 ..][0..2], .big));
            const n = std.unicode.utf16LeToUtf8(buf, units[0 .. len / 2]) catch continue;
            if (std.mem.findAny(u8, buf[0..n], "\x00\r\n,") == null) return buf[0..n];
        }
    }
    return null;
}

const Linux = struct {
    fd: i32,

    fn open(bytes: Bytes) ?Linux {
        const linux = std.os.linux;
        const result: isize = @bitCast(linux.memfd_create("yassp-font", 1)); // MFD_CLOEXEC
        if (result < 0) return null;
        const fd: i32 = @intCast(result);
        if (linux.write(fd, bytes.ptr, bytes.len) != bytes.len) {
            _ = linux.close(fd);
            return null;
        }
        return .{ .fd = fd };
    }

    fn close(self: Linux) void {
        _ = std.os.linux.close(self.fd);
    }
};

const Gdi = struct {
    handle: *anyopaque,
    extern "gdi32" fn AddFontMemResourceEx([*]const u8, u32, ?*anyopaque, *u32) callconv(.winapi) ?*anyopaque;
    extern "gdi32" fn RemoveFontMemResourceEx(*anyopaque) callconv(.winapi) i32;

    fn open(bytes: Bytes) ?Gdi {
        var count: u32 = 0;
        return .{ .handle = AddFontMemResourceEx(bytes.ptr, @intCast(bytes.len), null, &count) orelse return null };
    }

    fn close(self: Gdi) void {
        _ = RemoveFontMemResourceEx(self.handle);
    }
};

// Minimal sfnt directories and UTF-16BE name tables, not renderable fonts.
const TestFonts = struct {
    const directory = "\x00\x01\x00\x10\x00\x00\x00\x00name\x00\x00\x00\x00";
    const names = "\x00\x00\x00\x16" ++ // table length
        "\x00\x00\x00\x01\x00\x12" ++ // one record, storage at 18
        "\x00\x03\x00\x01\x04\x09\x00\x01\x00\x04\x00\x00";
    const ttf = "\x00\x01\x00\x00" ++ directory ++ "\x00\x00\x00\x1c" ++ names ++ "\x00G\x00H";
    const otf = "OTTO" ++ directory ++ "\x00\x00\x00\x1c" ++ names ++ "\x98\xa8\x82\x39";
    const ttc = "ttcf\x00\x01\x00\x00\x00\x00\x00\x02\x00\x00\x00\x14\x00\x00\x00\x48" ++
        "\x00\x01\x00\x00" ++ directory ++ "\x00\x00\x00\x30" ++ names ++ "\x00T\x001\x00\x00" ++
        "\x00\x01\x00\x00" ++ directory ++ "\x00\x00\x00\x64" ++ names ++ "\x00T\x002";
};

test "balloon font families borrow installed-only lists and remove unavailable files" {
    const files: Files = .{};
    const installed = "  MS Gothic, Noto Sans CJK JP ,A.B ";
    const result = try files.families(std.testing.failing_allocator, installed);
    try std.testing.expectEqualStrings(installed, result);
    try std.testing.expect(result.ptr == installed.ptr);
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    try std.testing.expectEqualStrings("A,B", try files.families(pool.allocator(), " , A, missing.TTF, ../bad.otf,,B,missing.ttc "));
}

test "balloon font names use collection-relative offsets and reject malformed metadata" {
    var buf: [512]u8 = undefined;
    try std.testing.expectEqualStrings("GH", familyName(TestFonts.ttf, &buf).?);
    try std.testing.expectEqualStrings("風船", familyName(TestFonts.otf, &buf).?);
    try std.testing.expectEqualStrings("T1", familyName(TestFonts.ttc, &buf).?);
    var collection = TestFonts.ttc.*;
    collection[11] = 0;
    try std.testing.expect(familyName(&collection, &buf) == null);
    collection[11] = 2;
    collection[40] = 0xff;
    try std.testing.expect(familyName(&collection, &buf) == null);
    var face = TestFonts.ttf.*;
    face[49] = ',';
    try std.testing.expect(familyName(&face, &buf) == null);
    face[33] = 6; // points into the record, not the string storage
    try std.testing.expect(familyName(&face, &buf) == null);
}

test "balloon font lists preserve priority, isolate script files and reject escapes" {
    // Linux registers the bytes in a memfd; GDI requires a renderable face.
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "balloon");
    try tmp.dir.writeFile(io, .{ .sub_path = "same.ttf", .data = TestFonts.ttf });
    var local = TestFonts.ttf.*;
    local[47] = 'B';
    local[49] = 'L';
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/same.ttf", .data = &local });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/input.otf", .data = TestFonts.otf });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/menu.ttc", .data = TestFonts.ttc });
    try tmp.dir.symLink(io, "../same.ttf", "balloon/escape.otf", .{});
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const master = try tmp.dir.realPathFileAlloc(io, ".", a);
    const balloon = try tmp.dir.realPathFileAlloc(io, "balloon", a);
    var script: Files = .{};
    defer script.deinit();
    try script.load(io, a, master, balloon, &.{.{
        .start = 0,
        .end = 1,
        .style = .{ .name = "same.ttf,menu.ttc", .local_fonts = true },
    }});
    var descriptor: Files = .{};
    defer descriptor.deinit();
    const body = "A, ../same.ttf, escape.otf, same.ttf, B, same.ttf";
    const caption = " menu.ttc, same.ttf, C";
    var lists: [42]Bytes = @splat("missing.otf");
    lists[0] = body;
    lists[41] = caption;
    try descriptor.loadBalloon(io, a, balloon, &lists);
    const editor = "same.ttf, input.OTF";
    try descriptor.loadBalloon(io, a, balloon, &.{editor});
    try std.testing.expectEqualStrings("A,BL,B", try descriptor.families(a, body));
    try std.testing.expectEqualStrings("T1,BL,C", try descriptor.families(a, caption));
    try std.testing.expectEqualStrings("BL,風船", try descriptor.families(a, editor));
    try std.testing.expectEqualStrings("GH,T1", try script.families(a, "same.ttf,menu.ttc"));
    try std.testing.expectEqual(3, descriptor.len);
    var relative: Files = .{};
    defer relative.deinit();
    const cwd = try std.Io.Dir.cwd().realPathFileAlloc(io, ".", a);
    try relative.loadBalloon(io, a, try std.fs.path.relativeAlloc(a, cwd, null, cwd, balloon), &.{"same.ttf"});
    try std.testing.expectEqualStrings("BL", try relative.families(a, "same.ttf"));
}
