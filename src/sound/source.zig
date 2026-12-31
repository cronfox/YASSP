//! Only the host resolves paths. Decoders receive a seekable regular file,
//! never a caller-supplied filename, device, playlist or network URI.
const std = @import("std");
const builtin = @import("builtin");
const Access = @import("access.zig");
const wine = @import("../wine/paths.zig");
const Assets = @import("../balloon/inline/assets.zig");
const Wave = @import("wave.zig");
const pcm = @import("clip.zig");
const Stream = if (builtin.os.tag == .windows) @import("windows.zig").Stream else @import("linux.zig").Stream;
const Io = std.Io;
const Bytes = []const u8;
const Source = @This();
pub const Paths = struct { master: Bytes, root: Bytes };
pub const Origin = struct {
    trace: @import("../runtime_log.zig").Trace = .{},
    track: u64 = 0,
    legacy: bool = false,
    route: Access.Route = .package,
    private: bool = false,
};

file: Io.File,
decoder: union(enum) { wave: Wave, system: Stream },

extern "kernel32" fn GetDriveTypeW([*:0]const u16) callconv(.winapi) c_uint;

fn resolve(io: Io, paths: Paths, name: Bytes, origin: Origin) !Assets.LocalFile {
    const legacy = origin.legacy;
    var scratch: [4096]u8 = undefined;
    const path = wine.nativePath(name, &scratch);
    for ([_]Bytes{ ".m3u", ".m3u8", ".pls", ".asx", ".wpl", ".wax", ".wvx", ".xspf", ".mpd", ".smil", ".cue" }) |ext| {
        if (std.ascii.endsWithIgnoreCase(path, ext)) return error.UnsafePath;
    }
    if (legacy and !std.ascii.endsWithIgnoreCase(path, ".wav") and !std.ascii.endsWithIgnoreCase(path, ".wave")) return error.UnsafePath;
    if (origin.route != .package) {
        // Only canonical names authorized by Access.route reach this branch.
        if (legacy or !std.fs.path.isAbsolute(path)) return error.UnsafePath;
        if (builtin.os.tag == .windows) {
            const root = [_:0]u16{ path[0], ':', '\\' };
            switch (GetDriveTypeW(&root)) {
                2, 3, 5, 6 => {},
                else => return error.UnsafePath,
            }
        }
        const local = try Assets.openSelected(io, path);
        origin.trace.log(.verbose, .sound, "asset.open", "track={d} base={s} bytes={d}", .{ origin.track, @tagName(origin.route), local.size });
        return local;
    }
    var base = if (legacy) paths.root else paths.master;
    var relative = path;
    const absolute = std.fs.path.isAbsolute(path);
    if (absolute) {
        base = paths.root;
        var full = std.mem.splitAny(u8, path, "/\\");
        var root = std.mem.splitScalar(u8, base, std.fs.path.sep);
        while (root.next()) |part| {
            const actual = full.next() orelse return error.UnsafePath;
            if (!@import("../library.zig").samePath(part, actual)) return error.UnsafePath;
        }
        relative = full.rest();
    }
    if (base.len == 0 or paths.root.len == 0) return error.UnsafePath;
    if (std.mem.find(u8, relative, "..") != null)
        relative = try resolveParents(paths.root, &base, relative, &scratch);
    const location: Bytes = if (std.mem.eql(u8, base, paths.master)) "master" else if (std.mem.eql(u8, base, paths.root)) "root" else "master-parent";
    origin.trace.log(.verbose, .sound, "asset.resolve", "track={d} base={s}", .{ origin.track, location });
    var assets = try Assets.open(io, base);
    defer assets.close();
    // Only log a path after openSound has validated its package-relative
    // components. Never log picker names, absolute aliases or rejected input.
    const display = if (origin.private or absolute) "[private]" else relative;
    const local = assets.openSound(relative) catch |err| {
        if (err == error.FileNotFound)
            origin.trace.log(.verbose, .sound, "asset.missing", "track={d} base={s} path={s}", .{ origin.track, location, display });
        return err;
    };
    origin.trace.log(.verbose, .sound, "asset.open", "track={d} base={s} path={s} bytes={d}", .{ origin.track, location, display, local.size });
    return local;
}

// SSP collapses directory components before lookup, even if the cancelled
// directory doesn't exist. Never pass ".." to the filesystem or climb out
// of this Ghost. The original script name remains the playback/event key.
fn resolveParents(root: Bytes, base: *Bytes, relative: Bytes, scratch: []u8) !Bytes {
    if (relative.len > scratch.len or relative[0] == '/' or relative[0] == '\\') return error.UnsafePath;
    var parts = std.mem.splitAny(u8, relative, "/\\");
    var used: usize = 0;
    while (parts.next()) |part| {
        if (parts.index != null and (part.len == 0 or std.mem.eql(u8, part, "."))) continue;
        if (parts.index != null and std.mem.eql(u8, part, "..")) {
            if (used != 0) {
                used = std.mem.findScalarLast(u8, scratch[0..used], '/') orelse 0;
            } else {
                if (base.*.len <= root.len) return error.UnsafePath;
                base.* = std.fs.path.dirname(base.*) orelse return error.UnsafePath;
            }
            continue;
        }
        if (!@import("../nar/types.zig").component(part)) return error.UnsafePath;
        if (used != 0) {
            scratch[used] = '/';
            used += 1;
        }
        // Wine names may already occupy scratch. Output never overtakes input.
        @memmove(scratch[used..][0..part.len], part);
        used += part.len;
    }
    return scratch[0..used];
}

fn binaryMedia(bytes: Bytes) bool {
    if (bytes.len < 4) return false;
    // FF FE doubles as an MPEG-1 Layer I header with a CRC. Validate the
    // bitrate, sample-rate and minimum frame size before treating it as a BOM.
    if (std.mem.startsWith(u8, bytes, "\xff\xfe")) {
        const bitrate = bytes[2] >> 4;
        const frequency = (bytes[2] >> 2) & 3;
        if (bitrate == 15 or frequency == 3 or bytes[3] & 3 == 2) return false;
        const rates = [_]usize{ 44100, 48000, 32000 };
        if (bitrate == 0) return bytes.len >= 6; // free format
        const length = (12 * @as(usize, bitrate) * 32000 / rates[frequency] + (bytes[2] >> 1 & 1)) * 4;
        if (bytes.len < length) return false;
        return bytes.len < length + 2 or (bytes[length] == 0xff and bytes[length + 1] & 0xfe == 0xfe);
    }
    for ([_]Bytes{ "MZ", "\x7fELF", "PK\x03\x04", "\xfe\xff" }) |magic|
        if (std.mem.startsWith(u8, bytes, magic)) return false;
    const prefix = std.mem.trimStart(u8, if (std.mem.startsWith(u8, bytes, "\xef\xbb\xbf")) bytes[3..] else bytes, " \r\n\t");
    for ([_]Bytes{ "#EXTM3U", "[playlist]", "<", "[Reference]", "ffconcat ", "file:", "http:", "https:" }) |marker|
        if (std.ascii.startsWithIgnoreCase(prefix, marker)) return false;
    for (bytes) |c| if (c < ' ' and !std.ascii.isWhitespace(c)) return true;
    return !std.unicode.utf8ValidateSlice(bytes);
}

pub fn open(io: Io, a: std.mem.Allocator, paths: Paths, name: Bytes, origin: Origin) !Source {
    const legacy = origin.legacy;
    const local = resolve(io, paths, name, origin) catch |err| {
        origin.trace.log(.warning, .sound, "asset.error", "track={d} reason={s}", .{ origin.track, @errorName(err) });
        return err;
    };
    const file = local.file;
    errdefer file.close(io);
    var buf: [1024]u8 = undefined; // includes the longest Layer I frame and the next sync
    const bytes = buf[0..try file.readPositionalAll(io, &buf, 0)];
    if (bytes.len >= 12 and std.mem.eql(u8, bytes[0..4], "RIFF") and std.mem.eql(u8, bytes[8..12], "WAVE")) {
        if (Wave.open(io, file, local.size, bytes[0..12])) |wave| {
            return .{ .file = file, .decoder = .{ .wave = wave } };
        } else |err| switch (err) {
            error.UnsupportedWave => {
                if (legacy) return error.InvalidWave;
                origin.trace.log(.verbose, .sound, "codec.fallback", "track={d} from=Wave reason=UnsupportedWave to=system", .{origin.track});
            },
            else => return err,
        }
    }
    if (legacy) return error.InvalidWave;
    if (!binaryMedia(bytes)) return error.InvalidAudio;
    const stream = if (builtin.os.tag == .windows)
        try Stream.open(io, a, file, local.size)
    else
        try Stream.open(io, a, file, local.size, origin.trace, origin.track);
    return .{ .file = file, .decoder = .{ .system = stream } };
}

pub fn codec(self: *const Source) Bytes {
    return switch (self.decoder) {
        .wave => "Wave",
        .system => |*s| if (builtin.os.tag == .windows) "MediaFoundation" else switch (s.decoder) {
            .gst => "GStreamer",
            .ffmpeg => "FFmpeg",
        },
    };
}

pub fn close(self: *Source, io: Io) void {
    if (self.decoder == .system) self.decoder.system.close(io);
    self.file.close(io);
}

pub fn totalFrames(self: *const Source) ?u64 {
    return switch (self.decoder) {
        inline else => |*s| s.total_frames,
    };
}

pub fn newClip(self: *const Source, a: std.mem.Allocator) !pcm.Clip {
    const hz = switch (self.decoder) {
        inline else => |*s| s.hz,
    };
    // For PCM the length is exact; codec durations can be estimates. Keep
    // one spare frame so even a preloaded effect can discover EOF.
    const size = pcm.Clip.capacity(hz);
    const n = if (self.decoder == .wave) @min(size, self.decoder.wave.total_frames + 1) else size;
    return .{ .frames = try a.alloc(pcm.Frame, @intCast(n)), .hz = hz, .total_frames = self.totalFrames() };
}

pub fn read(self: *Source, io: Io, frames: []pcm.Frame) !usize {
    return switch (self.decoder) {
        inline else => |*s| s.read(io, frames),
    };
}

pub fn seek(self: *Source, io: Io, frame: u64) !void {
    switch (self.decoder) {
        inline else => |*s| try s.seek(io, frame),
    }
}

test "a protected MPEG-1 Layer I frame is not a UTF-16 playlist" {
    // CRC present, 128 kbit/s, 48 kHz, one 128-byte frame.
    var frame: [128]u8 = @splat(0);
    frame[0..6].* = .{ 0xff, 0xfe, 0x44, 0xc0, 0x1b, 0x34 };
    try std.testing.expect(binaryMedia(&frame));
    try std.testing.expect(!binaryMedia("\xff\xfe#\x00E\x00X\x00T\x00M\x003\x00U\x00"));
}

test "sound resolves relative and absolute names from the Ghost without crossing its package root" {
    const io = std.testing.io;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "pkg/ghost/master/voice");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/ghost/master/voice/effect.wav", .data = pcm.silence });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/ghost/shared.wav", .data = pcm.silence });
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/root.wav", .data = pcm.silence });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.wav", .data = pcm.silence });
    const paths: Paths = .{
        .root = try tmp.dir.realPathFileAlloc(io, "pkg", a),
        .master = try tmp.dir.realPathFileAlloc(io, "pkg/ghost/master", a),
    };
    const absolute = try std.fs.path.join(a, &.{ paths.master, "voice", "..", "voice", "effect.wav" });
    const slash = try a.dupe(u8, absolute);
    std.mem.replaceScalar(u8, slash, '\\', '/');
    for ([_]Bytes{
        "voice/effect.wav",
        ".\\voice\\effect.wav",
        "../shared.wav",
        "..\\..\\root.wav",
        "voice/gone/../effect.wav",
        absolute,
        slash,
        try wine.forWine(a, absolute, .file),
    }) |name| {
        var source = try open(io, a, paths, name, .{});
        defer source.close(io);
        try std.testing.expectEqual(800, source.totalFrames().?);
    }
    try std.testing.expectError(error.FileNotFound, open(io, a, paths, "../missing.wav", .{}));
    try std.testing.expectError(error.UnsafePath, open(io, a, paths, "../outside.wav", .{ .legacy = true }));
    for ([_]Bytes{
        "../../../outside.wav",
        "..\\..\\..\\pkg\\root.wav",
        "voice/../../../../outside.wav",
        "file:bad/../voice/effect.wav",
        "NUL/../voice/effect.wav",
        "\\\\host\\..\\..\\voice\\effect.wav",
        try std.fs.path.join(a, &.{ paths.root, "..", "outside.wav" }),
    }) |name| try std.testing.expectError(error.UnsafePath, open(io, a, paths, name, .{}));
    if (builtin.os.tag == .linux) {
        try tmp.dir.symLink(io, "..", "pkg/link", .{ .is_directory = true });
        try std.testing.expectError(error.UnsafePath, open(io, a, paths, "../../link/outside.wav", .{}));
    }
}

test "local audio rejects disguised text playlists, executables and link substitutions" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const paths: Paths = .{ .master = root, .root = root };
    for ([_]Bytes{ "\xef\xbb\xbf #EXTM3U\nhttps://example.invalid/track\n", "[playlist]\nFile1=file:///test", "<ASX><ref/></ASX>\x00", "MZ\x00\x00", "\x7fELF\x01\x01" }) |data| {
        try tmp.dir.writeFile(io, .{ .sub_path = "test.mp3", .data = data });
        try std.testing.expectError(error.InvalidAudio, open(io, a, paths, "test.mp3", .{}));
    }
    if (builtin.os.tag != .linux) return;
    try tmp.dir.createDirPath(io, "real");
    try tmp.dir.writeFile(io, .{ .sub_path = "real/a.wav", .data = pcm.silence });
    try tmp.dir.symLink(io, "real", "alias", .{ .is_directory = true });
    try tmp.dir.symLink(io, "real/a.wav", "selected.wav", .{});
    const swapped = try std.fs.path.join(a, &.{ root, "selected.wav" });
    defer a.free(swapped);
    const playlist = try std.fs.path.join(a, &.{ root, "a.m3u8" });
    defer a.free(playlist);
    for ([_]Access.Route{ .selected, .local }) |route| {
        try std.testing.expectError(error.UnsafePath, open(io, a, paths, swapped, .{ .route = route }));
        try std.testing.expectError(error.UnsafePath, open(io, a, paths, playlist, .{ .route = route }));
    }
    try std.testing.expectError(error.UnsafePath, open(io, a, paths, "alias/a.wav", .{}));
}
