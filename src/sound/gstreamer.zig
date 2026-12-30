//! Optional, file-descriptor-only GStreamer audio decoder for Linux.
const std = @import("std");
const builtin = @import("builtin");
const pcm = @import("clip.zig");
const Io = std.Io;
const Self = @This();
const Handle = *anyopaque;
const Z = [*:0]const u8;

hz: u32 = pcm.rate,
total_frames: ?u64 = null,
source: *Source,
graph: Handle,
bus: Handle,
sink: Handle,
pending: ?struct {
    sample: Handle,
    buffer: Handle, // borrowed from sample
    offset: usize = 0,
    size: usize,
} = null,
measured: ?u64 = 0, // only a complete pass from zero gives an exact length

const Gst = struct {
    gst_init_check: *const fn (?*c_int, ?Handle, ?Handle) callconv(.c) c_int,
    gst_parse_launch_full: *const fn (Z, ?Handle, c_int, ?Handle) callconv(.c) ?Handle,
    gst_bin_get_by_name: *const fn (Handle, Z) callconv(.c) ?Handle,
    gst_element_get_bus: *const fn (Handle) callconv(.c) ?Handle,
    gst_element_set_state: *const fn (Handle, c_int) callconv(.c) c_int,
    gst_element_query_duration: *const fn (Handle, c_int, *i64) callconv(.c) c_int,
    gst_element_seek_simple: *const fn (Handle, c_int, c_uint, i64) callconv(.c) c_int,
    gst_element_factory_get_metadata: *const fn (Handle, Z) callconv(.c) ?Z,
    gst_object_get_name: *const fn (Handle) callconv(.c) ?[*:0]u8,
    gst_object_unref: *const fn (Handle) callconv(.c) void,
    gst_bus_pop_filtered: *const fn (Handle, c_uint) callconv(.c) ?Handle,
    gst_mini_object_unref: *const fn (Handle) callconv(.c) void,
    gst_buffer_new_wrapped: *const fn (Handle, usize) callconv(.c) Handle,
    gst_buffer_get_size: *const fn (Handle) callconv(.c) usize,
    gst_buffer_extract: *const fn (Handle, usize, [*]u8, usize) callconv(.c) usize,
    gst_app_src_push_buffer: *const fn (Handle, Handle) callconv(.c) c_int,
    gst_app_src_end_of_stream: *const fn (Handle) callconv(.c) c_int,
    gst_app_sink_try_pull_sample: *const fn (Handle, u64) callconv(.c) ?Handle,
    gst_app_sink_is_eos: *const fn (Handle) callconv(.c) c_int,
    gst_sample_get_buffer: *const fn (Handle) callconv(.c) ?Handle,
    g_signal_connect_data: *const fn (Handle, Z, *const fn () callconv(.c) void, Handle, ?Handle, c_uint) callconv(.c) c_ulong,
    g_try_malloc: *const fn (usize) callconv(.c) ?[*]u8,
    g_free: *const fn (Handle) callconv(.c) void,
};

// The plug-in registry and its worker threads outlive individual decoders.
// Keep a single library reference and a stable API address for callbacks.
var registry_lock: Io.Mutex = .init;
var registry: ?Gst = null;

fn codecApi(io: Io) !*const Gst {
    try registry_lock.lock(io);
    defer registry_lock.unlock(io);
    if (registry) |*api| return api;
    var lib = std.DynLib.open("libgstapp-1.0.so.0") catch return error.CodecUnavailable;
    errdefer lib.close();
    var api: Gst = undefined;
    inline for (comptime std.meta.fieldNames(Gst)) |name| {
        @field(api, name) = lib.lookup(@FieldType(Gst, name), name) orelse return error.CodecUnavailable;
    }
    if (api.gst_init_check(null, null, null) == 0) return error.CodecUnavailable;
    registry = api;
    return &registry.?;
}

// fdsrc is push-only, which can force a demuxer to cache an entire mdat
// before a trailing MP4 index. Give demuxers true pull access to the same
// approved descriptor. GStreamer serializes these callbacks on the source.
const Source = struct {
    allocator: std.mem.Allocator,
    api: *const Gst,
    io: Io,
    file: Io.File,
    length: u64,
    position: u64 = 0,
    failed: std.atomic.Value(bool) = .init(false),

    fn seekData(_: Handle, position: u64, self: *Source) callconv(.c) c_int {
        if (position > self.length) return 0;
        self.position = position;
        return 1;
    }

    fn needData(src: Handle, request: c_uint, self: *Source) callconv(.c) void {
        const len: usize = @intCast(@min(request, self.length - self.position));
        if (len != 0) {
            if (self.push(src, len)) return;
            self.failed.store(true, .release);
        }
        _ = self.api.gst_app_src_end_of_stream(src);
    }

    fn push(self: *Source, src: Handle, len: usize) bool {
        if (len > 8 << 20) return false;
        const api = self.api;
        const bytes = api.g_try_malloc(len) orelse return false;
        if ((self.file.readPositionalAll(self.io, bytes[0..len], self.position) catch 0) != len) {
            api.g_free(bytes);
            return false;
        }
        self.position += len;
        // new_wrapped frees bytes with g_free; push takes the buffer even
        // when a concurrent flushing seek interrupts the transfer.
        const status = api.gst_app_src_push_buffer(src, api.gst_buffer_new_wrapped(bytes, len));
        return status == 0 or status == -2; // OK or FLUSHING
    }

    fn select(_: Handle, _: Handle, _: Handle, factory: Handle, self: *Source) callconv(.c) c_int {
        const skip = 2; // GST_AUTOPLUG_SELECT_SKIP
        const api = self.api;
        const klass = std.mem.span(api.gst_element_factory_get_metadata(factory, "klass") orelse return skip);
        if (std.mem.startsWith(u8, klass, "Codec/Parser/Audio")) return 0;

        const name = api.gst_object_get_name(factory) orelse return skip;
        defer api.g_free(name);
        const factory_name = std.mem.span(name);
        // Audio classes may have additional roles (e.g. opusdec is also a
        // Converter). Exclude full-file module players and MIDI synthesis.
        if (std.mem.startsWith(u8, klass, "Codec/Decoder/Audio") or std.mem.eql(u8, klass, "Decoder/Audio")) {
            for ([_][]const u8{ "modplug", "openmptdec", "wildmididec", "fluiddec" }) |blocked| {
                if (std.mem.eql(u8, factory_name, blocked)) return skip;
            }
            return 0;
        }

        // Enumerate local demuxers rather than trying to blacklist all
        // current and future URI, playlist, adaptive and session elements.
        const local = [_][]const u8{
            "id3demux",    "apedemux",    "wavparse",      "aiffparse",   "auparse",
            "oggdemux",    "qtdemux",     "matroskademux", "asfdemux",    "avidemux",
            "flvdemux",    "mpegpsdemux", "tsdemux",       "mxfdemux",    "dvdemux",
            "avdemux_ape", "avdemux_mpc", "avdemux_mpc8",  "avdemux_tta", "avdemux_xwma",
        };
        for (local) |allowed| if (std.mem.eql(u8, factory_name, allowed)) return 0;
        return skip;
    }
};

pub fn open(io: Io, a: std.mem.Allocator, file: Io.File, size: u64) !Self {
    if (size == 0 or size > std.math.maxInt(i64)) return error.InvalidAudio;
    const api = try codecApi(io);
    const source = try a.create(Source);
    errdefer a.destroy(source);
    source.* = .{ .allocator = a, .api = api, .io = io, .file = file, .length = size };

    const format = comptime if (builtin.cpu.arch.endian() == .little) "S16LE" else "S16BE";
    var buf: [512]u8 = undefined;
    const pipeline = try std.fmt.bufPrintSentinel(&buf, "appsrc name=input stream-type=random-access size={d}" ++
        " ! decodebin name=decoder caps=audio/x-raw expose-all-streams=false max-size-buffers=32 max-size-bytes=2097152" ++
        " ! audioconvert ! audioresample ! audio/x-raw,format=" ++ format ++ ",layout=interleaved,channels=2,rate={d}" ++
        " ! appsink name=output max-buffers=4 sync=false enable-last-sample=false wait-on-eos=false", .{ size, pcm.rate }, 0);
    const graph = api.gst_parse_launch_full(pipeline, null, 1, null) orelse return error.CodecUnavailable; // FATAL_ERRORS
    errdefer api.gst_object_unref(graph);
    const src = api.gst_bin_get_by_name(graph, "input") orelse return error.CodecUnavailable;
    defer api.gst_object_unref(src);
    const decoder = api.gst_bin_get_by_name(graph, "decoder") orelse return error.CodecUnavailable;
    defer api.gst_object_unref(decoder);
    if (api.g_signal_connect_data(src, "need-data", @ptrCast(&Source.needData), source, null, 0) == 0 or
        api.g_signal_connect_data(src, "seek-data", @ptrCast(&Source.seekData), source, null, 0) == 0 or
        api.g_signal_connect_data(decoder, "autoplug-select", @ptrCast(&Source.select), source, null, 0) == 0)
        return error.CodecUnavailable;
    const sink = api.gst_bin_get_by_name(graph, "output") orelse return error.CodecUnavailable;
    errdefer api.gst_object_unref(sink);
    const bus = api.gst_element_get_bus(graph) orelse return error.CodecUnavailable;
    errdefer api.gst_object_unref(bus);
    errdefer _ = api.gst_element_set_state(graph, 1); // NULL
    if (api.gst_element_set_state(graph, 4) == 0) return error.InvalidAudio; // PLAYING
    var stream: Self = .{ .source = source, .graph = graph, .bus = bus, .sink = sink };
    if (!try stream.pull(io)) return error.InvalidAudio;
    var duration: i64 = 0;
    if (api.gst_element_query_duration(graph, 3, &duration) != 0 and duration > 0) { // GST_FORMAT_TIME
        const ns: u128 = @intCast(duration);
        stream.total_frames = @intCast((ns * stream.hz + std.time.ns_per_s / 2) / std.time.ns_per_s);
    }
    return stream;
}

fn checkError(self: *Self) !void {
    const api = self.source.api;
    if (self.source.failed.load(.acquire)) return error.InvalidAudio;
    // Also discard notifications such as tags instead of accumulating
    // unbounded messages over the lifetime of a looping track.
    if (api.gst_bus_pop_filtered(self.bus, 2)) |msg| { // GST_MESSAGE_ERROR
        api.gst_mini_object_unref(msg);
        return error.InvalidAudio;
    }
}

fn pull(self: *Self, io: Io) !bool {
    const api = self.source.api;
    const deadline = Io.Clock.awake.now(io).toMilliseconds() + 2000;
    while (Io.Clock.awake.now(io).toMilliseconds() < deadline) {
        try self.checkError();
        const sample = api.gst_app_sink_try_pull_sample(self.sink, 20 * std.time.ns_per_ms) orelse {
            if (api.gst_app_sink_is_eos(self.sink) == 0) continue;
            try self.checkError();
            if (self.measured) |frames| self.total_frames = frames;
            return false;
        };
        errdefer api.gst_mini_object_unref(sample);
        const buffer = api.gst_sample_get_buffer(sample) orelse return error.InvalidAudio;
        const len = api.gst_buffer_get_size(buffer);
        if (len == 0) {
            api.gst_mini_object_unref(sample);
            continue;
        }
        if (len % @sizeOf(pcm.Frame) != 0) return error.InvalidAudio;
        self.pending = .{ .sample = sample, .buffer = buffer, .size = len };
        return true;
    }
    return error.CodecTimeout;
}

fn discard(self: *Self) void {
    if (self.pending) |p| self.source.api.gst_mini_object_unref(p.sample);
    self.pending = null;
}

pub fn read(self: *Self, io: Io, frames: []pcm.Frame) !usize {
    if (self.pending == null and !try self.pull(io)) return 0;
    const p = &self.pending.?;
    const bytes = std.mem.sliceAsBytes(frames);
    const len = @min(bytes.len, p.size - p.offset);
    if (self.source.api.gst_buffer_extract(p.buffer, p.offset, bytes.ptr, len) != len) return error.InvalidAudio;
    p.offset += len;
    if (p.offset == p.size) self.discard();
    const count = len / @sizeOf(pcm.Frame);
    if (self.measured) |*n| n.* += count;
    return count;
}

pub fn seek(self: *Self, _: Io, frame: u64) !void {
    const ns = (@as(u128, frame) * std.time.ns_per_s + self.hz / 2) / self.hz;
    if (ns > std.math.maxInt(i64)) return error.NotSeekable;
    try self.checkError();
    // GST_FORMAT_TIME, GST_SEEK_FLAG_FLUSH | GST_SEEK_FLAG_ACCURATE
    if (self.source.api.gst_element_seek_simple(self.graph, 3, 1 | 2, @intCast(ns)) == 0) return error.NotSeekable;
    self.discard();
    self.measured = if (frame == 0) 0 else null;
}

pub fn close(self: *Self, _: Io) void {
    const api = self.source.api;
    self.discard();
    _ = api.gst_element_set_state(self.graph, 1); // NULL joins the source before releasing callback state.
    api.gst_object_unref(self.bus);
    api.gst_object_unref(self.sink);
    api.gst_object_unref(self.graph);
    self.source.allocator.destroy(self.source);
}

test "GStreamer keeps partial buffers and flushes them on seek and repeat" {
    if (builtin.os.tag != .linux or !builtin.link_libc) return error.SkipZigTest;
    const io = std.testing.io;
    const api = codecApi(io) catch return error.SkipZigTest;
    const parser = api.gst_parse_launch_full("wavparse", null, 1, null) orelse return error.SkipZigTest;
    api.gst_object_unref(parser);

    // A stereo ramp with different channels makes dropped, duplicated and
    // stale frames visible, even across decoder buffer boundaries.
    var bytes = ("RIFF\x24\x40\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x02\x00" ++
        "\x80\xbb\x00\x00\x00\xee\x02\x00\x04\x00\x10\x00data\x00\x40\x00\x00" ++ @as([16384]u8, @splat(0))).*;
    for (0..4096) |i| {
        std.mem.writeInt(i16, bytes[44 + i * 4 ..][0..2], @intCast(i), .little);
        std.mem.writeInt(i16, bytes[46 + i * 4 ..][0..2], -@as(i16, @intCast(i)), .little);
    }
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "ramp", .data = &bytes });
    const file = try tmp.dir.openFile(io, "ramp", .{});
    defer file.close(io);
    var stream = open(io, std.testing.allocator, file, bytes.len) catch |err| switch (err) {
        error.CodecUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer stream.close(io);
    var frames: [37]pcm.Frame = undefined;
    try std.testing.expect(try stream.read(io, &frames) > 0);
    for ([_]usize{ 2401, 0 }) |start| {
        try stream.seek(io, start);
        var cursor = start;
        while (true) {
            const n = try stream.read(io, &frames);
            if (n == 0) break;
            for (frames[0..n]) |frame| {
                const value: i16 = @intCast(cursor);
                try std.testing.expectEqual(pcm.Frame{ value, -value }, frame);
                cursor += 1;
            }
        }
        try std.testing.expectEqual(4096, cursor);
    }
    try std.testing.expectEqual(@as(?u64, 4096), stream.total_frames);
}

test "GStreamer rejects an adaptive playlist rather than trying to play its entries" {
    if (builtin.os.tag != .linux or !builtin.link_libc) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const playlist = "#EXTM3U\n#EXT-X-TARGETDURATION:10\n#EXTINF:10,\npart.ts\n#EXT-X-ENDLIST\n";
    try tmp.dir.writeFile(io, .{ .sub_path = "stream", .data = playlist });
    const file = try tmp.dir.openFile(io, "stream", .{});
    defer file.close(io);
    var stream = open(io, std.testing.allocator, file, playlist.len) catch |err| switch (err) {
        error.CodecUnavailable => return error.SkipZigTest,
        error.InvalidAudio => return,
        else => return err,
    };
    defer stream.close(io);
    return error.ExpectedInvalidAudio;
}
