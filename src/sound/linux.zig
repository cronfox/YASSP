//! Optional system codecs for local audio and a nonblocking ALSA sink.
const std = @import("std");
const pcm = @import("clip.zig");
const Trace = @import("../runtime_log.zig").Trace;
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
    snd_pcm_get_params: *const fn (Handle, *c_ulong, *c_ulong) callconv(.c) c_int,
    snd_pcm_avail_update: *const fn (Handle) callconv(.c) c_long,
    snd_pcm_avail_delay: *const fn (Handle, *c_long, *c_long) callconv(.c) c_int,
    snd_pcm_prepare: *const fn (Handle) callconv(.c) c_int,
    snd_pcm_resume: *const fn (Handle) callconv(.c) c_int,
    snd_pcm_state: *const fn (Handle) callconv(.c) c_int,
    snd_pcm_state_name: *const fn (c_int) callconv(.c) Z,
    snd_pcm_type: *const fn (Handle) callconv(.c) c_int,
    snd_pcm_type_name: *const fn (c_int) callconv(.c) Z,
    snd_pcm_start: *const fn (Handle) callconv(.c) c_int,
};

fn alsaError(err: linux.E) c_int {
    return -@as(c_int, @backingInt(err));
}

fn transient(rc: c_long) bool {
    return rc == alsaError(.INTR) or rc == alsaError(.AGAIN);
}

pub const Output = struct {
    lib: std.DynLib,
    api: Alsa,
    handle: Handle,

    capacity: c_ulong,
    trace: Trace,
    stream: u64,
    state: c_int = -1,
    available: c_long = pcm.block,
    resume_attempts: u8 = 0,
    xruns: u32 = 0,
    since_recovery: u64 = 0,
    written: u64 = 0,

    const target = if (@import("builtin").is_test) "null" else "default";
    const prepared = 2;
    const suspended = 7;
    pub const backend = "ALSA/" ++ target;
    pub const pad_tail = true;

    pub fn open(trace: Trace, stream: u64) !Output {
        var lib = std.DynLib.open("libasound.so.2") catch return error.OutputUnavailable;
        errdefer lib.close();
        const api = bind(Alsa, &lib) catch return error.OutputUnavailable;
        var h: Handle = undefined;
        // Tests drive the real PCM interface, never the user's audio device.
        const rc = api.snd_pcm_open(&h, target, 0, 1); // playback, nonblocking
        if (rc < 0) {
            trace.log(.err, .sound, "alsa.error", "stream={d} pcm={s} op=open status={d}", .{ stream, target, rc });
            return error.OutputUnavailable;
        }
        errdefer _ = api.snd_pcm_close(h);
        var result: Output = .{ .lib = lib, .api = api, .handle = h, .trace = trace, .stream = stream, .capacity = 0 };
        const s16: c_int = if (@import("builtin").cpu.arch.endian() == .little) 2 else 3;
        // Leave room for a server quantum, refill jitter and block rounding.
        const setup = api.snd_pcm_set_params(h, s16, 3, 2, pcm.rate, 1, 60000);
        if (setup < 0) {
            result.failed("set_params", setup);
            return error.OutputUnavailable;
        }
        var period: c_ulong = undefined;
        const params = api.snd_pcm_get_params(h, &result.capacity, &period);
        if (params < 0) {
            result.failed("get_params", params);
            return error.OutputUnavailable;
        }
        result.state = api.snd_pcm_state(h);
        if (trace.verbose()) trace.log(.verbose, .sound, "alsa.open", "stream={d} pcm={s} type={s} capacity={d} period={d} state={s}", .{
            stream, target, api.snd_pcm_type_name(api.snd_pcm_type(h)), result.capacity, period, api.snd_pcm_state_name(result.state),
        });
        return result;
    }

    pub fn close(self: *Output) void {
        if (self.trace.verbose()) self.trace.log(.verbose, .sound, "alsa.close", "stream={d} state={s} written={d} xruns={d}", .{
            self.stream, self.api.snd_pcm_state_name(self.api.snd_pcm_state(self.handle)), self.written, self.xruns,
        });
        const rc = self.api.snd_pcm_close(self.handle);
        if (rc < 0) self.trace.log(.err, .sound, "alsa.error", "stream={d} op=close status={d}", .{ self.stream, rc });
        self.lib.close();
    }

    fn failed(self: *Output, op: []const u8, rc: c_long) void {
        self.trace.log(.err, .sound, "alsa.error", "stream={d} op={s} status={d} state={s} written={d}", .{
            self.stream, op, rc, self.api.snd_pcm_state_name(self.api.snd_pcm_state(self.handle)), self.written,
        });
    }

    // True means retry immediately; otherwise let the caller wait for space
    // or for the suspended device to become resumable.
    fn recover(self: *Output, op: []const u8, rc: c_long) !bool {
        if (transient(rc)) return false;
        if (rc == alsaError(.STRPIPE)) {
            // Only resume preserves unplayed samples. snd_pcm_recover can
            // sleep forever or fall back to prepare, discarding the queue.
            if (self.resume_attempts == 100) {
                self.failed("resume", rc);
                return error.DeviceFailure;
            }
            self.resume_attempts += 1;
            const result = self.api.snd_pcm_resume(self.handle);
            if (result == 0) return true;
            if (transient(result)) return false;
            self.failed("resume", result);
            return error.DeviceFailure;
        }
        if (rc != alsaError(.PIPE) or (self.xruns >= 3 and self.since_recovery < self.capacity)) {
            self.failed(op, rc);
            return error.DeviceFailure;
        }
        self.xruns += 1;
        self.since_recovery = 0;
        self.trace.log(.warning, .sound, "alsa.recover", "stream={d} op={s} status={d} state={s} written={d}", .{
            self.stream, op, rc, self.api.snd_pcm_state_name(self.api.snd_pcm_state(self.handle)), self.written,
        });
        const result = self.api.snd_pcm_prepare(self.handle);
        if (result < 0) {
            self.failed("prepare", result);
            return error.DeviceFailure;
        }
        return true;
    }

    fn start(self: *Output) !void {
        const rc = self.api.snd_pcm_start(self.handle);
        if (rc < 0) {
            self.failed("start", rc);
            return error.DeviceFailure;
        }
        self.trace.log(.verbose, .sound, "alsa.start", "stream={d} written={d}", .{ self.stream, self.written });
    }

    pub fn status(self: *Output) !pcm.Queue {
        var delay: c_long = 0;
        const state = while (true) {
            const current = self.api.snd_pcm_state(self.handle);
            // PulseAudio can have no timing data before start. The actual
            // ring still accounts for any blocks already accepted in prefill.
            const rc: c_long = switch (current) {
                prepared => blk: {
                    self.available = self.api.snd_pcm_avail_update(self.handle);
                    break :blk @min(0, self.available);
                },
                suspended => alsaError(.STRPIPE),
                else => self.api.snd_pcm_avail_delay(self.handle, &self.available, &delay),
            };
            if (rc == 0) break current;
            if (!try self.recover(if (current == prepared) "avail_update" else "avail_delay", rc))
                return .{ .capacity = self.capacity, .queued = self.written, .available = 0 };
            delay = 0;
        };
        self.resume_attempts = 0;
        const free: u64 = @intCast(self.available);
        const ring = self.capacity -| free;
        if (state != self.state) {
            self.state = state;
            self.trace.log(.verbose, .sound, "alsa.state", "stream={d} state={s} written={d} available={d} delay={d}", .{
                self.stream, self.api.snd_pcm_state_name(state), self.written, free, delay,
            });
        }
        // Prefill rather than starting on the very first 10 ms block. A
        // short effect is padded by the mixer, even below the auto threshold.
        if (state == prepared and ring != 0 and free < pcm.block) try self.start();
        return .{
            .capacity = self.capacity,
            .available = free,
            .queued = @max(ring, @as(u64, @intCast(@max(0, delay)))),
        };
    }

    pub fn write(self: *Output, io: Io, input: *const [pcm.block]pcm.Frame) !void {
        var rest: []const pcm.Frame = input;
        var deadline: ?i64 = null;
        while (true) {
            // Request only known free space: below avail_min a nonblocking
            // write larger than that can get EAGAIN instead of a short write.
            const n = if (self.available > 0)
                self.api.snd_pcm_writei(self.handle, rest.ptr, @intCast(@min(self.available, rest.len)))
            else
                self.available;
            if (n > 0) {
                self.resume_attempts = 0;
                self.written += @intCast(n);
                self.since_recovery += @intCast(n);
                rest = rest[@intCast(n)..];
                if (rest.len == 0) return;
            } else if (n == 0 or !try self.recover(if (self.available < 0) "avail_update" else "writei", n)) {
                if (rest.len < input.len and self.api.snd_pcm_state(self.handle) == prepared) try self.start();
                const now = Io.Clock.awake.now(io).toMilliseconds();
                if (deadline == null) deadline = now + 200;
                if (now >= deadline.?) {
                    self.failed("writei", n);
                    return error.DeviceFailure;
                }
                try io.sleep(pcm.refillDelay(self.capacity, 2), .awake);
            }
            self.available = self.api.snd_pcm_avail_update(self.handle);
        }
    }
};

// Drive the nonblocking ALSA boundary without opening a device or requiring
// an installed sound server. A prepared PCM has no latency clock yet.
const TestPcm = struct {
    state: c_int = 2,
    free: c_long = 720,
    delay: c_long = 0,
    resume_result: c_int = 0,
    frames: [pcm.block]pcm.Frame = undefined,
    received: usize = 0,

    fn output(self: *TestPcm, capacity: c_ulong) Output {
        var api: Alsa = undefined;
        api.snd_pcm_state = getState;
        api.snd_pcm_state_name = stateName;
        api.snd_pcm_avail_update = avail;
        api.snd_pcm_avail_delay = timing;
        api.snd_pcm_start = start;
        api.snd_pcm_resume = resumePcm;
        api.snd_pcm_prepare = prepare;
        api.snd_pcm_writei = transfer;
        return .{ .lib = undefined, .api = api, .handle = self, .trace = .{}, .stream = 1, .capacity = capacity };
    }

    fn fromHandle(h: Handle) *TestPcm {
        return @ptrCast(@alignCast(h));
    }

    fn getState(h: Handle) callconv(.c) c_int {
        return fromHandle(h).state;
    }

    fn stateName(_: c_int) callconv(.c) Z {
        return "test";
    }

    fn avail(h: Handle) callconv(.c) c_long {
        return fromHandle(h).free;
    }

    fn timing(h: Handle, available: *c_long, delay: *c_long) callconv(.c) c_int {
        const self = fromHandle(h);
        if (self.state == 2) return -5; // EIO: no initial PulseAudio timing
        if (self.state == 7) return alsaError(.STRPIPE);
        available.* = self.free;
        delay.* = self.delay;
        return 0;
    }

    fn start(h: Handle) callconv(.c) c_int {
        fromHandle(h).state = 3;
        return 0;
    }

    fn resumePcm(h: Handle) callconv(.c) c_int {
        const self = fromHandle(h);
        if (self.resume_result == 0) self.state = 3;
        return self.resume_result;
    }

    fn prepare(h: Handle) callconv(.c) c_int {
        const self = fromHandle(h);
        self.state = 2;
        self.free += self.delay;
        self.delay = 0;
        return 0;
    }

    fn transfer(h: Handle, frames: [*]const pcm.Frame, count: c_ulong) callconv(.c) c_long {
        const self = fromHandle(h);
        if (self.state == 7) return alsaError(.STRPIPE);
        // Below avail_min ALSA can reject an oversized request altogether.
        if (count > self.free) return -11;
        @memcpy(self.frames[self.received..][0..count], frames[0..count]);
        self.received += count;
        if (self.state == 2) self.free -= @intCast(count);
        return @intCast(count);
    }
};

test "ALSA prefill uses ring occupancy until playback has a clock" {
    var native: TestPcm = .{};
    var output = native.output(720);
    const empty = try output.status();
    try std.testing.expectEqual(720, empty.available);
    try std.testing.expectEqual(0, empty.queued);
    const frames: [pcm.block]pcm.Frame = @splat(@splat(0));
    try output.write(std.testing.io, &frames);
    const prefilled = try output.status();
    try std.testing.expectEqual(240, prefilled.available);
    try std.testing.expectEqual(480, prefilled.queued);
    native.free = 600;
    native.delay = 880;
    const running = try output.status();
    try std.testing.expectEqual(600, running.available);
    try std.testing.expectEqual(880, running.queued);
}

test "ALSA suspension preserves pending frames or fails playback" {
    var native: TestPcm = .{ .state = 7, .free = 240, .delay = 480, .resume_result = -11 };
    var output = native.output(720);
    output.written = 480;
    const waiting = try output.status();
    try std.testing.expect(!waiting.writable());
    try std.testing.expectEqual(480, waiting.queued);
    native.resume_result = 0;
    try std.testing.expectEqual(480, (try output.status()).queued);
    try std.testing.expectEqual(240, (try output.status()).available);

    native.state = 7;
    native.resume_result = -38; // ENOSYS: no lossless resume
    try std.testing.expectError(error.DeviceFailure, output.status());
    const frames: [pcm.block]pcm.Frame = @splat(@splat(0));
    try std.testing.expectError(error.DeviceFailure, output.write(std.testing.io, &frames));
}

test "ALSA suspension cannot keep playback pending indefinitely" {
    var native: TestPcm = .{ .state = 7, .free = 240, .delay = 480, .resume_result = -11 };
    var output = native.output(720);
    output.written = 480;
    for (0..1024) |_| {
        const queue = output.status() catch |err| {
            try std.testing.expect(err == error.DeviceFailure);
            return;
        };
        try std.testing.expectEqual(480, queue.queued);
    }
    return error.UnboundedSuspend;
}

test "ALSA splits a block into available sub-period writes without dropping frames" {
    var native: TestPcm = .{ .state = 3, .free = 60, .delay = 180 };
    var output = native.output(240);
    try std.testing.expect((try output.status()).writable());
    var frames: [pcm.block]pcm.Frame = undefined;
    for (&frames, 0..) |*pair, i| pair.* = @splat(@intCast(i));
    try output.write(std.testing.io, &frames);
    try std.testing.expectEqualSlices(pcm.Frame, &frames, native.frames[0..native.received]);
}

const Gst = @import("gstreamer.zig");
const Ffmpeg = @import("ffmpeg.zig");

pub const Stream = struct {
    hz: u32 = pcm.rate,
    total_frames: ?u64,
    decoder: union(enum) { gst: Gst, ffmpeg: Ffmpeg },

    pub fn open(io: Io, a: std.mem.Allocator, file: Io.File, size: u64, trace: Trace, track: u64) !Stream {
        const gst = Gst.open(io, a, file, size) catch |err| switch (err) {
            error.CodecUnavailable, error.InvalidAudio, error.CodecTimeout => {
                trace.log(.verbose, .sound, "codec.fallback", "track={d} from=GStreamer reason={s} to=FFmpeg", .{ track, @errorName(err) });
                const ff = Ffmpeg.open(io, a, file) catch |fallback| {
                    trace.log(.warning, .sound, "codec.error", "track={d} codec=FFmpeg reason={s}", .{ track, @errorName(fallback) });
                    return switch (fallback) {
                        error.FileNotFound, error.AccessDenied => err,
                        else => fallback,
                    };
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
