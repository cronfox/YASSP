//! Optional system codecs for in-memory audio and a nonblocking ALSA sink.
const std = @import("std");
const pcm = @import("clip.zig");
const Io = std.Io;
const Handle = *anyopaque;
const Z = [*:0]const u8;

fn bind(comptime Api: type, lib: *std.DynLib) !Api {
    var api: Api = undefined;
    inline for (comptime std.meta.fieldNames(Api)) |name| {
        @field(api, name) = lib.lookup(@FieldType(Api, name), name) orelse return error.MissingLibrarySymbol;
    }
    return api;
}

const Alsa = struct {
    snd_pcm_open: *const fn (*Handle, Z, c_int, c_int) callconv(.c) c_int,
    snd_pcm_close: *const fn (Handle) callconv(.c) c_int,
    snd_pcm_set_params: *const fn (Handle, c_int, c_int, c_uint, c_uint, c_int, c_uint) callconv(.c) c_int,
    snd_pcm_writei: *const fn (Handle, [*]const pcm.Frame, c_ulong) callconv(.c) c_long,
    snd_pcm_recover: *const fn (Handle, c_int, c_int) callconv(.c) c_int,
    snd_pcm_delay: *const fn (Handle, *c_long) callconv(.c) c_int,
    snd_pcm_state: *const fn (Handle) callconv(.c) c_int,
    snd_pcm_start: *const fn (Handle) callconv(.c) c_int,
};

pub const Output = struct {
    lib: std.DynLib,
    api: Alsa,
    handle: Handle,

    pub fn open() !Output {
        var lib = std.DynLib.open("libasound.so.2") catch return error.OutputUnavailable;
        errdefer lib.close();
        const api = bind(Alsa, &lib) catch return error.OutputUnavailable;
        var h: Handle = undefined;
        // Tests drive the real PCM interface, never the user's audio device.
        if (api.snd_pcm_open(&h, if (@import("builtin").is_test) "null" else "default", 0, 1) < 0) return error.OutputUnavailable;
        errdefer _ = api.snd_pcm_close(h);
        const s16: c_int = if (@import("builtin").cpu.arch.endian() == .little) 2 else 3;
        if (api.snd_pcm_set_params(h, s16, 3, 2, pcm.rate, 1, 30000) < 0) return error.OutputUnavailable;
        return .{ .lib = lib, .api = api, .handle = h };
    }

    pub fn close(self: *Output) void {
        _ = self.api.snd_pcm_close(self.handle);
        self.lib.close();
    }

    pub fn queued(self: *Output) !u64 {
        var frames: c_long = 0;
        const status = self.api.snd_pcm_delay(self.handle, &frames);
        if (status < 0) {
            if (self.api.snd_pcm_recover(self.handle, status, 1) < 0) return error.DeviceFailure;
            return 0;
        }
        return @intCast(@max(0, frames));
    }

    pub fn write(self: *Output, io: Io, input: *const [pcm.block]pcm.Frame) !void {
        var rest: []const pcm.Frame = input;
        var stalls: usize = 0;
        while (rest.len > 0) {
            const n = self.api.snd_pcm_writei(self.handle, rest.ptr, rest.len);
            if (n > 0) {
                rest = rest[@intCast(n)..];
                continue;
            }
            if (n != -11 and self.api.snd_pcm_recover(self.handle, @intCast(n), 1) < 0) return error.DeviceFailure;
            stalls += 1;
            if (stalls == 50) return error.DeviceFailure;
            try io.sleep(.fromMilliseconds(2), .awake);
        }
        // A short effect may never reach the driver's start threshold.
        if (self.api.snd_pcm_state(self.handle) == 2 and self.api.snd_pcm_start(self.handle) < 0) return error.DeviceFailure;
    }
};

const Gst = struct {
    gst_init_check: *const fn (?*c_int, ?*anyopaque, ?*anyopaque) callconv(.c) c_int,
    gst_parse_launch: *const fn (Z, ?*anyopaque) callconv(.c) ?Handle,
    gst_bin_get_by_name: *const fn (Handle, Z) callconv(.c) ?Handle,
    gst_element_set_state: *const fn (Handle, c_int) callconv(.c) c_int,
    gst_object_unref: *const fn (Handle) callconv(.c) void,
    gst_buffer_new_allocate: *const fn (?Handle, usize, ?Handle) callconv(.c) ?Handle,
    gst_buffer_fill: *const fn (Handle, usize, [*]const u8, usize) callconv(.c) usize,
    gst_buffer_get_size: *const fn (Handle) callconv(.c) usize,
    gst_buffer_extract: *const fn (Handle, usize, [*]u8, usize) callconv(.c) usize,
    gst_app_src_push_buffer: *const fn (Handle, Handle) callconv(.c) c_int,
    gst_app_src_end_of_stream: *const fn (Handle) callconv(.c) c_int,
    gst_app_sink_try_pull_sample: *const fn (Handle, u64) callconv(.c) ?Handle,
    gst_app_sink_is_eos: *const fn (Handle) callconv(.c) c_int,
    gst_sample_get_buffer: *const fn (Handle) callconv(.c) ?Handle,
    gst_sample_unref: *const fn (Handle) callconv(.c) void,
};

// The registry and its native plug-ins are process-global. Never dlclose a
// successfully initialized GStreamer while its worker pool is still alive.
threadlocal var codecs: ?Gst = null;
fn codecApi() !Gst {
    if (codecs) |api| return api;
    var lib = std.DynLib.open("libgstapp-1.0.so.0") catch return error.CodecUnavailable;
    const api = bind(Gst, &lib) catch {
        lib.close();
        return error.CodecUnavailable;
    };
    if (api.gst_init_check(null, null, null) == 0) return error.CodecUnavailable;
    codecs = api;
    return api;
}

/// Deliberately no playbin, URI source, file source or generic container
/// probing. Only audio pads from the selected local demuxer reach decodebin.
pub fn decode(io: Io, a: std.mem.Allocator, bytes: []const u8, container: pcm.Container) !pcm.Clip {
    const start = "appsrc name=input ! ";
    const end = " ! decodebin ! audioconvert ! audioresample ! audio/x-raw,format=S16LE,layout=interleaved,channels=2,rate=48000 ! appsink name=output max-buffers=4 sync=false";
    const pipeline: Z = switch (container) {
        .mp3 => start ++ "mpegaudioparse" ++ end,
        .asf => start ++ "asfdemux ! audio/x-wma" ++ end,
        .mp4 => start ++ "qtdemux ! audio/mpeg" ++ end,
    };
    const api = try codecApi();
    const graph = api.gst_parse_launch(pipeline, null) orelse return error.CodecUnavailable;
    defer api.gst_object_unref(graph);
    const src = api.gst_bin_get_by_name(graph, "input") orelse return error.CodecUnavailable;
    defer api.gst_object_unref(src);
    const sink = api.gst_bin_get_by_name(graph, "output") orelse return error.CodecUnavailable;
    defer api.gst_object_unref(sink);
    defer _ = api.gst_element_set_state(graph, 1); // NULL
    if (api.gst_element_set_state(graph, 4) == 0) return error.CodecUnavailable; // PLAYING
    const buffer = api.gst_buffer_new_allocate(null, bytes.len, null) orelse return error.OutOfMemory;
    _ = api.gst_buffer_fill(buffer, 0, bytes.ptr, bytes.len);
    if (api.gst_app_src_push_buffer(src, buffer) != 0 or api.gst_app_src_end_of_stream(src) != 0) return error.InvalidAudio;
    var frames: std.ArrayList(pcm.Frame) = .empty;
    errdefer frames.deinit(a);
    const deadline = Io.Clock.awake.now(io).toMilliseconds() + 2000;
    while (Io.Clock.awake.now(io).toMilliseconds() < deadline) {
        const sample = api.gst_app_sink_try_pull_sample(sink, 20 * std.time.ns_per_ms) orelse {
            if (api.gst_app_sink_is_eos(sink) == 0) continue;
            if (frames.items.len == 0) return error.InvalidAudio;
            return .{ .frames = try frames.toOwnedSlice(a), .hz = pcm.rate };
        };
        defer api.gst_sample_unref(sample);
        const buf = api.gst_sample_get_buffer(sample) orelse return error.InvalidAudio;
        const size = api.gst_buffer_get_size(buf);
        if (size % 4 != 0 or size / 4 > pcm.max_frames - frames.items.len) return error.FileTooBig;
        const destination = try frames.addManyAsSlice(a, size / 4);
        if (api.gst_buffer_extract(buf, 0, std.mem.sliceAsBytes(destination).ptr, size) != size) return error.InvalidAudio;
    }
    return error.CodecTimeout;
}
