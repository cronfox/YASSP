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

entries: [8]Entry = undefined,
len: usize = 0,
const Entry = struct { path: Bytes, family: Bytes, native: Native };

pub fn deinit(self: *Files) void {
    for (self.entries[0..self.len]) |entry| entry.native.close();
}

fn familyFor(self: *const Files, path: Bytes) ?Bytes {
    for (self.entries[0..self.len]) |entry| if (std.mem.eql(u8, path, entry.path)) return entry.family;
    return null;
}

pub fn families(self: *const Files, arena: Allocator, requested: Bytes) !Bytes {
    var list: std.ArrayList(u8) = .empty;
    var it = std.mem.tokenizeScalar(u8, requested, ',');
    while (it.next()) |raw| {
        const name = std.mem.trim(u8, raw, " \t");
        const family = if (Assets.fontFile(name)) self.familyFor(name) orelse continue else name;
        if (family.len == 0) continue;
        if (list.items.len != 0) try list.append(arena, ',');
        try list.appendSlice(arena, family);
    }
    return list.items;
}

pub fn load(self: *Files, io: std.Io, arena: Allocator, master: Bytes, balloon: Bytes, spans: []const t.Span) !void {
    const first = for (spans, 0..) |*span, i| {
        if (span.style.local_fonts) break i;
    } else return;
    var roots = [_]?Assets{ Assets.open(io, master) catch null, Assets.open(io, balloon) catch null };
    defer for (&roots) |*root| if (root.*) |*dir| dir.close();
    // Each choice can inherit the same font list. Remember failures too:
    // many repetitions of a missing file must not starve later candidates.
    var attempted: [32]Bytes = undefined;
    var attempts: usize = 0;
    for (spans[first..]) |*span| {
        if (!span.style.local_fonts) continue;
        var choices = std.mem.tokenizeScalar(u8, span.style.name orelse continue, ',');
        candidate: while (choices.next()) |raw| {
            const path = std.mem.trim(u8, raw, " \t");
            if (!Assets.fontFile(path)) continue;
            for (attempted[0..attempts]) |previous| {
                if (std.mem.eql(u8, previous, path)) continue :candidate;
            }
            if (attempts == attempted.len or self.len == self.entries.len) return;
            attempted[attempts] = path;
            attempts += 1;
            for (&roots) |*root| {
                const dir = if (root.*) |*d| d else continue;
                const bytes = dir.readFont(arena, path) catch |err| switch (err) {
                    error.OutOfMemory, error.Canceled => return err,
                    else => continue,
                };
                defer arena.free(bytes);
                var buf: [512]u8 = undefined;
                const family = familyName(bytes, &buf) orelse continue;
                const owned = try arena.dupe(u8, family);
                const native = Native.open(bytes) orelse continue;
                self.entries[self.len] = .{ .path = path, .family = owned, .native = native };
                self.len += 1;
                break;
            }
        }
    }
}

// TrueType/OpenType name ID 1 (Windows/Unicode UTF-16BE). The native
// rasterizer remains responsible for parsing the actual glyph data.
fn familyName(bytes: Bytes, buf: *[512]u8) ?Bytes {
    const offset = if (bytes.len >= 16 and std.mem.eql(u8, bytes[0..4], "ttcf")) std.mem.readInt(u32, bytes[12..16], .big) else 0;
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
        const names = std.mem.readInt(u16, data[2..4], .big);
        const strings: usize = std.mem.readInt(u16, data[4..6], .big);
        if (names > (data.len - 6) / 12) return null;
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
