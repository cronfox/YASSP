//! Optional system codecs for local audio and a nonblocking ALSA sink.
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

const Gst = @import("gstreamer.zig");
const Ffmpeg = @import("ffmpeg.zig");

pub const Stream = struct {
    hz: u32 = pcm.rate,
    total_frames: ?u64,
    decoder: union(enum) { gst: Gst, ffmpeg: Ffmpeg },

    pub fn open(io: Io, a: std.mem.Allocator, file: Io.File, size: u64) !Stream {
        const gst = Gst.open(io, a, file, size) catch |err| switch (err) {
            error.CodecUnavailable, error.InvalidAudio, error.CodecTimeout => {
                const ff = Ffmpeg.open(io, a, file) catch |fallback| switch (fallback) {
                    error.FileNotFound, error.AccessDenied => return err,
                    else => return fallback,
                };
                return .{ .total_frames = ff.total_frames, .decoder = .{ .ffmpeg = ff } };
            },
            else => return err,
        };
        return .{ .total_frames = gst.total_frames, .decoder = .{ .gst = gst } };
    }

    pub fn read(self: *Stream, io: Io, frames: []pcm.Frame) !usize {
        switch (self.decoder) {
            inline else => |*decoder| {
                const n = try decoder.read(io, frames);
                self.total_frames = decoder.total_frames;
                return n;
            },
        }
    }

    pub fn seek(self: *Stream, io: Io, frame: u64) !void {
        switch (self.decoder) {
            inline else => |*decoder| try decoder.seek(io, frame),
        }
    }

    pub fn close(self: *Stream, io: Io) void {
        switch (self.decoder) {
            inline else => |*decoder| decoder.close(io),
        }
    }
};

const DiscApi = struct {
    gst_init_check: *const fn (?*c_int, ?*anyopaque, ?*anyopaque) callconv(.c) c_int,
    gst_parse_launch_full: *const fn (Z, ?Handle, c_int, ?*anyopaque) callconv(.c) ?Handle,
    gst_element_get_bus: *const fn (Handle) callconv(.c) ?Handle,
    gst_element_set_state: *const fn (Handle, c_int) callconv(.c) c_int,
    gst_bus_pop_filtered: *const fn (Handle, c_uint) callconv(.c) ?Handle,
    gst_mini_object_unref: *const fn (Handle) callconv(.c) void,
    gst_object_unref: *const fn (Handle) callconv(.c) void,
};

// Keep the system registry resident. The drive provider doesn't require
// libgstapp or any of the local decoder plug-ins.
threadlocal var disc_api: ?DiscApi = null;
fn discApi() !DiscApi {
    if (disc_api) |api| return api;
    var lib = try std.DynLib.open("libgstreamer-1.0.so.0");
    const api = bind(DiscApi, &lib) catch {
        lib.close();
        return error.DriveUnavailable;
    };
    if (api.gst_init_check(null, null, null) == 0) return error.DriveUnavailable;
    disc_api = api;
    return api;
}

const linux = std.os.linux;
const device = "/dev/sr0";

pub const Disc = struct {
    fd: linux.fd_t,
    api: DiscApi,
    graph: Handle,
    bus: Handle,

    fn openDevice() !linux.fd_t {
        if (@import("builtin").is_test) return error.DriveUnavailable;
        return std.posix.openat(linux.AT.FDCWD, device, .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true }, 0);
    }

    pub fn open(number: u8) !Disc {
        // Do not ask a source to discover a drive. Check just the requested
        // TOC entry before opening the pipeline; never pass a script path.
        const fd = try openDevice();
        errdefer _ = linux.close(fd);
        if (linux.flock(fd, 2 | 4) != 0) return error.DriveUnavailable; // LOCK_EX | LOCK_NB, across residents
        var toc: [2]u8 = undefined;
        if (linux.ioctl(fd, 0x5305, @intFromPtr(&toc)) != 0 or number < toc[0] or number > toc[1]) return error.NoTrack;
        var entry: [12]u8 align(4) = @splat(0);
        entry[0] = number;
        entry[2] = 2; // CDROM_MSF
        const data_track: u8 = if (@import("builtin").cpu.arch.endian() == .little) 0x40 else 0x04;
        if (linux.ioctl(fd, 0x5306, @intFromPtr(&entry)) != 0 or entry[1] & data_track != 0) return error.NoTrack;

        const api = try discApi();
        var buffer: [160]u8 = undefined;
        const pipeline = try std.fmt.bufPrintSentinel(&buffer, "cdparanoiasrc device=" ++ device ++ " mode=normal track={d} ! audioconvert ! audioresample ! alsasink", .{number}, 0);
        // GST_PARSE_FLAG_FATAL_ERRORS: never run a partially linked graph.
        const graph = api.gst_parse_launch_full(pipeline, null, 1, null) orelse return error.DriveUnavailable;
        errdefer api.gst_object_unref(graph);
        const bus = api.gst_element_get_bus(graph) orelse return error.DriveUnavailable;
        return .{ .fd = fd, .api = api, .graph = graph, .bus = bus };
    }

    pub fn play(self: *Disc) bool {
        return self.api.gst_element_set_state(self.graph, 4) != 0; // PLAYING
    }

    pub fn playing(self: *Disc) bool {
        const message = self.api.gst_bus_pop_filtered(self.bus, 1 | 2) orelse return true; // EOS | ERROR
        self.api.gst_mini_object_unref(message);
        return false;
    }

    pub fn close(self: *Disc) void {
        _ = self.api.gst_element_set_state(self.graph, 1); // NULL stops playback and releases the source
        self.api.gst_object_unref(self.bus);
        self.api.gst_object_unref(self.graph);
        _ = linux.close(self.fd);
    }
};
