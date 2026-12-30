//! Optional Linux fallback when GStreamer lacks a demuxer or decoder.
//! Only a descriptor crosses the process boundary. No shell, PATH lookup,
//! input filenames, file protocol, network protocols or playlist demuxers.
const std = @import("std");
const linux = std.os.linux;
const spawn = @import("shiori_transport").process.spawn;
const pcm = @import("clip.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Self = @This();

const formats = "aac,ac3,aiff,alac,amr,ape,asf,au,avi,caf,dts,eac3,flac,flv,matroska,webm,mov,mp4,m4a,3gp,3g2,mj2," ++
    "mp3,mpc,mpc8,mpeg,mpegts,ogg,oma,rm,spdif,tta,w64,wav,wv,xwma";
const input = [_]Bytes{ "-v", "error", "-protocol_whitelist", "fd", "-format_whitelist", formats, "-probesize", "4194304" };
const format = if (@import("builtin").cpu.arch.endian() == .little) "s16le" else "s16be";

allocator: Allocator,
file: Io.File,
pipe: ?Pipe,
total_frames: ?u64,
timing: Timing,
from_start: bool = true,
decoded: u64 = 0,

const Pipe = struct {
    pid: ?linux.pid_t,
    stdout: Io.File,

    fn open(a: Allocator, file: Io.File, argv: []const Bytes) !Pipe {
        // dup2 shares the open file description with the previous reader.
        if (linux.lseek(file.handle, 0, linux.SEEK.SET) != 0) return error.NotSeekable;
        const child = try spawn(a, argv, .{ .stdin_file = file });
        return .{ .pid = child.id.?, .stdout = child.stdout.? };
    }

    fn close(self: *Pipe, io: Io) void {
        self.stdout.close(io);
        const pid = self.pid orelse return;
        _ = linux.kill(pid, .KILL);
        var status: i32 = undefined;
        while (linux.errno(linux.waitpid(pid, &status, 0)) == .INTR) {}
    }

    fn read(self: *Pipe, io: Io, bytes: []u8) !usize {
        const pid = self.pid orelse return 0;
        const deadline = Io.Clock.awake.now(io).toMilliseconds() + 2000;
        var fds = [_]std.posix.pollfd{.{ .fd = self.stdout.handle, .events = std.posix.POLL.IN, .revents = 0 }};
        if (try std.posix.poll(&fds, 2000) == 0) return error.CodecTimeout;
        const n = try std.posix.read(self.stdout.handle, bytes);
        if (n != 0) return n;
        // EOF alone is not success: an unsupported codec also closes stdout.
        var status: i32 = undefined;
        while (Io.Clock.awake.now(io).toMilliseconds() < deadline) {
            const rc = linux.waitpid(pid, &status, linux.W.NOHANG);
            switch (linux.errno(rc)) {
                .SUCCESS => if (rc != 0) {
                    self.pid = null;
                    if (status != 0) return error.InvalidAudio;
                    return 0;
                },
                .INTR => continue,
                .CHILD => {
                    self.pid = null;
                    return error.CodecFailure;
                },
                else => return error.CodecFailure,
            }
            try io.sleep(.fromMilliseconds(1), .awake);
        }
        return error.CodecTimeout;
    }
};

const Timing = struct {
    offset_us: u64 = 0,
    frames: ?u64 = null,

    fn timestamp(self: Timing, frame: u64) u128 {
        return self.offset_us + @as(u128, frame) * std.time.us_per_s / pcm.rate;
    }

    fn parse(bytes: Bytes) Timing {
        var start_times: [2]f64 = .{ 0, 0 };
        var durations: [2]?f64 = .{ null, null };
        var lines = std.mem.tokenizeAny(u8, bytes, "\r\n");
        while (lines.next()) |line| {
            var fields = std.mem.tokenizeScalar(u8, line, '|');
            const name = fields.next() orelse continue;
            const i: usize = if (std.mem.eql(u8, name, "stream")) 0 else if (std.mem.eql(u8, name, "format")) 1 else continue;
            while (fields.next()) |field| {
                const key, const raw = std.mem.cutScalar(u8, field, '=') orelse continue;
                const value = std.fmt.parseFloat(f64, raw) catch continue;
                if (!(@abs(value) < 0x1p42)) continue;
                if (std.mem.eql(u8, key, "start_time")) start_times[i] = value;
                if (std.mem.eql(u8, key, "duration") and value > 0) durations[i] = value;
            }
        }
        // Input -ss is relative to the container, but the raw audio pipe
        // begins at the first selected sample, without leading video time.
        const offset = @max(0, start_times[0] - start_times[1]);
        const seconds = durations[0] orelse @max(0, (durations[1] orelse 0) - offset);
        const frames = @round(seconds * pcm.rate);
        return .{
            .offset_us = @intFromFloat(@round(offset * std.time.us_per_s)),
            .frames = if (frames > 0) @intFromFloat(frames) else null,
        };
    }
};

fn probe(io: Io, a: Allocator, file: Io.File) !Timing {
    const args = [_]Bytes{"/usr/bin/ffprobe"} ++ input ++ [_]Bytes{ "-select_streams", "a:0", "-show_entries", "stream=start_time,duration:format=start_time,duration", "-of", "compact=p=1", "fd:" };
    var pipe = try Pipe.open(a, file, &args);
    defer pipe.close(io);
    var buf: [256]u8 = undefined;
    var n: usize = 0;
    while (n < buf.len) {
        const got = try pipe.read(io, buf[n..]);
        if (got == 0) break;
        n += got;
    }
    return Timing.parse(buf[0..n]);
}

fn start(a: Allocator, file: Io.File, timestamp_us: u128) !Pipe {
    var buf: [40]u8 = undefined;
    const offset = try std.fmt.bufPrint(&buf, "{d}us", .{timestamp_us});
    const args = [_]Bytes{ "/usr/bin/ffmpeg", "-nostdin", "-xerror" } ++ input ++ [_]Bytes{ "-threads", "1", "-ss", offset, "-i", "fd:", "-map", "0:a:0", "-vn", "-sn", "-dn" } ++
        [_]Bytes{ "-ar", std.fmt.comptimePrint("{d}", .{pcm.rate}), "-ac", "2", "-f", format, "pipe:1" };
    return Pipe.open(a, file, &args);
}

pub fn open(io: Io, a: Allocator, file: Io.File) !Self {
    const timing = probe(io, a, file) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied, error.InvalidAudio => Timing{},
        else => return err,
    };
    return .{ .allocator = a, .file = file, .pipe = try start(a, file, 0), .timing = timing, .total_frames = timing.frames };
}

pub fn close(self: *Self, io: Io) void {
    if (self.pipe) |*pipe| pipe.close(io);
    self.pipe = null;
}

pub fn seek(self: *Self, io: Io, frame: u64) !void {
    self.close(io);
    self.pipe = try start(self.allocator, self.file, if (frame == 0) 0 else self.timing.timestamp(frame));
    self.from_start = frame == 0;
    self.decoded = 0;
}

pub fn read(self: *Self, io: Io, frames: []pcm.Frame) !usize {
    const bytes = std.mem.sliceAsBytes(frames);
    const pipe = &self.pipe.?;
    const stride = @sizeOf(pcm.Frame);
    var n = try pipe.read(io, bytes);
    if (n == 0) {
        if (self.decoded == 0) return error.InvalidAudio;
        if (self.from_start) self.total_frames = self.decoded;
        return 0;
    }
    while (n % stride != 0) {
        const got = try pipe.read(io, bytes[n..std.mem.alignForward(usize, n, stride)]);
        if (got == 0) return error.InvalidAudio;
        n += got;
    }
    self.decoded += n / stride;
    return n / stride;
}

test "optional audio fallback measures a delayed audio stream rather than its longer video" {
    const info = Timing.parse("stream|start_time=3.000000|duration=2.000000\nformat|start_time=1.000000|duration=7.000000\n");
    try std.testing.expectEqual(96000, info.frames.?);
    try std.testing.expectEqual(2500000, info.timestamp(24000));
    const unknown = Timing.parse("stream|start_time=N/A|duration=N/A\nformat|start_time=N/A|duration=N/A\n");
    try std.testing.expect(unknown.frames == null);
}

test "optional audio fallback reads the approved descriptor again on rewind and detects decoder failure" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "signal", .data = pcm.silence });
    const file = try tmp.dir.openFile(io, "signal", .{});
    defer file.close(io);
    // Old distributions without the fd: protocol cannot offer this backend.
    const timing = probe(io, a, file) catch |err| switch (err) {
        error.FileNotFound, error.InvalidAudio, error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    try std.testing.expectEqual(4800, timing.frames.?);
    var stream = open(io, a, file) catch |err| switch (err) {
        error.FileNotFound, error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    defer stream.close(io);
    var chunk: [83]pcm.Frame = undefined;
    try std.testing.expect(try stream.read(io, &chunk) > 0);
    try stream.seek(io, 0);
    var heard: usize = 0;
    while (true) {
        const n = try stream.read(io, &chunk);
        if (n == 0) break;
        heard += n;
    }
    try std.testing.expectEqual(4800, heard);
    try stream.seek(io, 9600);
    try std.testing.expectError(error.InvalidAudio, stream.read(io, &chunk));
    try std.testing.expectEqual(4800, stream.total_frames.?);
    try tmp.dir.writeFile(io, .{ .sub_path = "signal", .data = "#EXTM3U\nnot-media.wav\n" });
    try stream.seek(io, 0);
    try std.testing.expectError(error.InvalidAudio, stream.read(io, &chunk));
}
