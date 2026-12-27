//! Stereo signed PCM. A frame cursor is measured in output-rate hundredths
//! so a rate of 1% never rounds down to a zero increment, even at 8 kHz.
const std = @import("std");
const sakura = @import("../sakura.zig");
const Bytes = []const u8;
pub const rate = 48000;
pub const Frame = [2]i16;
pub const Container = enum { mp3, asf, mp4 };
pub const block = 480;
pub const max_frames = (8 << 20) / @sizeOf(Frame);
const ticks = rate * 100;

pub const Options = struct {
    volume: i32 = 100,
    balance: i32 = 0,
    speed: u32 = 100,
    window: bool = false,

    pub fn apply(self: *Options, args: []const Bytes) void {
        var options: sakura.Options = .{ .remaining = args };
        while (options.next()) |opt| {
            const value = opt.value orelse continue;
            if (std.mem.eql(u8, opt.name, "window")) {
                if (std.ascii.eqlIgnoreCase(value, "true") or std.ascii.eqlIgnoreCase(value, "on")) self.window = true;
                if (std.ascii.eqlIgnoreCase(value, "false") or std.ascii.eqlIgnoreCase(value, "off")) self.window = false;
                continue;
            }
            const n = std.fmt.parseInt(i32, value, 10) catch continue;
            if (std.mem.eql(u8, opt.name, "volume") and n >= 0 and n <= 100) self.volume = n;
            if (std.mem.eql(u8, opt.name, "balance") and n >= -100 and n <= 100) self.balance = n;
            if (std.mem.eql(u8, opt.name, "rate") and n >= 1 and n <= 10000) self.speed = @intCast(n);
        }
    }

    fn gains(self: Options) [2]i32 {
        return .{ self.volume * (100 - @max(0, self.balance)), self.volume * (100 + @min(0, self.balance)) };
    }
};

pub const Clip = struct {
    frames: []Frame,
    hz: u32,

    pub fn duration(self: Clip) u64 {
        return @as(u64, self.frames.len) * ticks;
    }

    pub fn mix(self: Clip, samples: [][2]i32, cursor: *u64, opts: Options, loop: bool) bool {
        const gain = opts.gains();
        const end = self.duration();
        const increment = @as(u64, self.hz) * opts.speed;
        for (samples) |*output| {
            const i: usize = @intCast(cursor.* / ticks);
            const next = if (i + 1 < self.frames.len) i + 1 else if (loop) 0 else i;
            const fraction: i64 = @intCast(cursor.* % ticks);
            inline for (0..2) |ch| {
                const first: i64 = self.frames[i][ch];
                const second: i64 = self.frames[next][ch];
                const level = first + @divTrunc((second - first) * fraction, ticks);
                output[ch] += @intCast(@divTrunc(level * gain[ch], 10000));
            }
            cursor.* += increment;
            if (cursor.* >= end) {
                if (!loop) return true;
                cursor.* %= end;
            }
        }
        return false;
    }
};

fn num(comptime T: type, b: Bytes) T {
    return std.mem.readInt(T, b[0..@sizeOf(T)], .little);
}

fn sample(b: Bytes, bits: u16) i16 {
    return switch (bits) {
        8 => (@as(i16, b[0]) - 128) * 256,
        16 => num(i16, b),
        24 => num(i16, b[1..]),
        32 => num(i16, b[2..]),
        else => unreachable,
    };
}

/// Common package effects need no codec plug-ins. Check chunk lengths and
/// stride before accessing samples, including the pad after odd-length chunks.
pub fn wave(a: std.mem.Allocator, bytes: Bytes) !Clip {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.InvalidWave;
    const size = num(u32, bytes[4..]);
    if (size < 4 or size > bytes.len - 8) return error.InvalidWave;
    var chunks = bytes[12 .. 8 + @as(usize, size)];
    var format: Bytes = "";
    var data: Bytes = "";
    while (chunks.len >= 8) {
        const len: usize = num(u32, chunks[4..]);
        if (len > chunks.len - 8) return error.InvalidWave;
        const payload = chunks[8..][0..len];
        if (std.mem.eql(u8, chunks[0..4], "fmt ")) format = payload;
        if (std.mem.eql(u8, chunks[0..4], "data")) data = payload;
        chunks = chunks[8 + len ..];
        if (len % 2 == 1 and chunks.len != 0) chunks = chunks[1..];
    }
    if (format.len < 16 or data.len == 0) return error.InvalidWave;
    const channels = num(u16, format[2..]);
    const hz = num(u32, format[4..]);
    const stride = num(u16, format[12..]);
    const bits = num(u16, format[14..]);
    if (num(u16, format) != 1 or channels < 1 or channels > 2 or hz < 1000 or hz > 384000 or
        bits < 8 or bits > 32 or bits % 8 != 0 or stride != channels * (bits / 8) or data.len % stride != 0) return error.InvalidWave;
    const count = data.len / stride;
    if (count > max_frames) return error.FileTooBig;
    const frames = try a.alloc(Frame, count);
    for (frames) |*pair| {
        pair[0] = sample(data, bits);
        pair[1] = if (channels == 1) pair[0] else sample(data[bits / 8 ..], bits);
        data = data[stride..];
    }
    return .{ .frames = frames, .hz = hz };
}

pub const silence = "RIFF\x64\x06\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x40\x1f\x00\x00\x80\x3e\x00\x00\x02\x00\x10\x00data\x40\x06\x00\x00" ++ @as([1600]u8, @splat(0));

test "package sound mixer uses fractional rate, wraps loops, and rejects truncated WAV" {
    const a = std.testing.allocator;
    try std.testing.expectError(error.InvalidWave, wave(a, silence[0 .. silence.len - 1]));
    const clip = try wave(a, silence);
    defer a.free(clip.frames);
    var buffer: [480][2]i32 = @splat(@splat(0));
    var cursor: u64 = 0;
    var settings: Options = .{};
    settings.apply(&.{ "--rate=25", "--balance=-100", "--volume=10" });
    try std.testing.expectEqual([2]i32{ 1000, 0 }, settings.gains());
    try std.testing.expect(!clip.mix(&buffer, &cursor, settings, false));
    try std.testing.expectEqual(20 * ticks, cursor);
    settings.apply(&.{ "--rate=10000", "--balance=100", "--volume=101" });
    try std.testing.expectEqual([2]i32{ 0, 1000 }, settings.gains());
    try std.testing.expect(!clip.mix(&buffer, &cursor, settings, true));
    try std.testing.expectEqual(20 * ticks, cursor);
    try std.testing.expect(clip.mix(&buffer, &cursor, settings, false));
}
