//! Stereo signed PCM. Keep the fractional cursor in output-rate hundredths
//! so a rate of 1% never rounds down to a zero increment, even at 8 kHz.
const std = @import("std");
const sakura = @import("../sakura.zig");
const Bytes = []const u8;
pub const rate = 48000;
pub const Frame = [2]i16;
pub const block = 480;

// Playback latency can include a downstream server or device. Only the
// free space in the application's ring determines whether we can refill it.
pub const Queue = struct {
    queued: u64 = 0,
    available: u64 = block,
    capacity: u64 = block,

    pub fn writable(self: Queue) bool {
        // A small ALSA ring may underrun before a whole block is free.
        // WinMM has two full-block headers and never takes partial writes.
        return self.available >= block or (self.capacity < 2 * block and self.available != 0);
    }
};

pub fn refillDelay(capacity: u64, max_ms: u32) std.Io.Duration {
    const quarter_ns = @as(u96, capacity) * std.time.ns_per_s / (4 * rate);
    const limit_ns = @as(u64, max_ms) * std.time.ns_per_ms;
    return .fromNanoseconds(@intCast(@min(quarter_ns, limit_ns)));
}

test "small PCM rings refill before empty while WinMM waits for a full header" {
    try std.testing.expect((Queue{ .capacity = 240, .available = 60 }).writable());
    try std.testing.expect((Queue{ .capacity = 480, .available = 120 }).writable());
    try std.testing.expect((Queue{ .capacity = 512, .available = 128 }).writable());
    try std.testing.expect(!(Queue{ .capacity = 240, .available = 0 }).writable());
    try std.testing.expect(!(Queue{ .capacity = 960, .available = 479 }).writable());
    try std.testing.expect((Queue{ .capacity = 960, .available = 480 }).writable());
}

test "PCM refill waits fit a quarter of tiny rings and respect the normal poll limit" {
    try std.testing.expectEqual(500_000, refillDelay(96, 3).toNanoseconds());
    try std.testing.expectEqual(2_000_000, refillDelay(2880, 2).toNanoseconds());
    try std.testing.expectEqual(3_000_000, refillDelay(2880, 3).toNanoseconds());
}

const ticks = rate * 100;
const max_speed = 10000;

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
            if (std.mem.eql(u8, opt.name, "rate") and n >= 1 and n <= max_speed) self.speed = @intCast(n);
        }
    }

    fn gains(self: Options) [2]i32 {
        return .{ self.volume * (100 - @max(0, self.balance)), self.volume * (100 + @min(0, self.balance)) };
    }
};

/// Absolute frame numbers identify the readable interval [first, end).
/// Only the decoder writes the unused interval, publishing it under the
/// engine lock. A short effect fits entirely and never evicts its beginning.
pub const Clip = struct {
    frames: []Frame,
    hz: u32,
    total_frames: ?u64,
    first: u64 = 0,
    end: u64 = 0,
    eof: bool = false,
    cursor: u64 = 0,
    fraction: u64 = 0,

    pub fn capacity(hz: u32) usize {
        // Two blocks at maximum speed plus the interpolation lookahead.
        const per_block = std.math.divCeil(u64, @as(u64, hz) * max_speed * block, ticks) catch unreachable;
        return @intCast(@max(16384, 2 * per_block) + 2);
    }

    pub fn cached(self: *const Clip) bool {
        return self.eof and self.first == 0;
    }

    pub fn writable(self: *Clip) []Frame {
        if (self.eof) return &.{};
        if (self.end - self.first == self.frames.len) self.first = self.cursor;
        const left = self.frames.len - @as(usize, @intCast(self.end - self.first));
        const dest = self.frames[@intCast(self.end % self.frames.len)..];
        return dest[0..@min(left, dest.len)];
    }

    pub fn position(self: *const Clip, loop: bool) u16 {
        const count = self.total_frames orelse return 0;
        if (count == 0) return 0;
        const frame = if (loop) self.cursor % count else @min(self.cursor, count);
        return @intCast(@as(u128, frame) * 1000 / count);
    }

    /// Seek within the ring synchronously. Otherwise invalidate the old
    /// interval before the decoder unlocks and repositions the source.
    pub fn reposition(self: *Clip, permille: u16) ?u64 {
        const count = self.total_frames orelse if (permille == 0) @as(u64, 0) else return null;
        const at: u64 = @intCast(@as(u128, count) * permille / 1000);
        self.cursor = at;
        self.fraction = 0;
        if (at >= self.first and (at < self.end or (at == self.end and !self.eof))) return null;
        self.first = at;
        self.end = at;
        self.eof = false;
        return at;
    }

    pub fn ready(self: *const Clip, opts: Options) bool {
        if (self.eof) return self.end > self.cursor;
        const advance = @as(u64, self.hz) * opts.speed * block;
        return self.end - self.cursor > (advance + self.fraction) / ticks + 1;
    }

    pub fn mix(self: *Clip, samples: [][2]i32, opts: Options, loop: bool) bool {
        const gain = opts.gains();
        const increment = @as(u64, self.hz) * opts.speed;
        for (samples) |*output| {
            const i = self.cursor;
            const next = if (i + 1 < self.end) i + 1 else if (loop) 0 else i;
            const first_frame = self.frames[@intCast(i % self.frames.len)];
            const second_frame = self.frames[@intCast(next % self.frames.len)];
            const fraction: i64 = @intCast(self.fraction);
            inline for (0..2) |ch| {
                const first: i64 = first_frame[ch];
                const second: i64 = second_frame[ch];
                const level = first + @divTrunc((second - first) * fraction, ticks);
                output[ch] += @intCast(@divTrunc(level * gain[ch], 10000));
            }
            self.fraction += increment;
            self.cursor += self.fraction / ticks;
            self.fraction %= ticks;
            if (self.cursor >= self.end) {
                if (!loop) return true;
                // Only a fully cached loop wraps here. The decoder appends
                // the next pass of a longer loop before the mixer reaches it.
                std.debug.assert(self.eof and self.first == 0);
                self.cursor %= self.end;
            }
        }
        return false;
    }
};

pub const silence = "RIFF\x64\x06\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x40\x1f\x00\x00\x80\x3e\x00\x00\x02\x00\x10\x00data\x40\x06\x00\x00" ++ @as([1600]u8, @splat(0));

test "package sound mixer uses fractional rate and wraps short loops without reloading" {
    var frames: [800]Frame = @splat(@splat(0));
    var clip: Clip = .{ .frames = &frames, .hz = 8000, .end = frames.len, .total_frames = frames.len, .eof = true };
    var buffer: [480][2]i32 = @splat(@splat(0));
    var settings: Options = .{};
    settings.apply(&.{ "--rate=25", "--balance=-100", "--volume=10" });
    try std.testing.expectEqual([2]i32{ 1000, 0 }, settings.gains());
    try std.testing.expect(!clip.mix(&buffer, settings, false));
    try std.testing.expectEqual(20, clip.cursor);
    settings.apply(&.{ "--rate=10000", "--balance=100", "--volume=101" });
    try std.testing.expectEqual([2]i32{ 0, 1000 }, settings.gains());
    try std.testing.expect(!clip.mix(&buffer, settings, true));
    try std.testing.expectEqual(20, clip.cursor);
    try std.testing.expect(clip.mix(&buffer, settings, false));
}

test "streaming mixer interpolates across the ring and never consumes unpublished samples" {
    var frames: [4]Frame = .{ .{ 400, -400 }, .{ 500, -500 }, .{ 200, -200 }, .{ 300, -300 } };
    var clip: Clip = .{ .frames = &frames, .hz = 24000, .first = 2, .cursor = 3, .end = 6, .total_frames = 6 };
    var mix: [6][2]i32 = @splat(@splat(0));
    try std.testing.expect(!clip.ready(.{}));
    clip.eof = true;
    try std.testing.expect(clip.ready(.{}));
    try std.testing.expect(clip.mix(&mix, .{}, false));
    const want = [_][2]i32{ .{ 300, -300 }, .{ 350, -350 }, .{ 400, -400 }, .{ 450, -450 }, .{ 500, -500 }, .{ 500, -500 } };
    try std.testing.expectEqualSlices([2]i32, &want, &mix);
    try std.testing.expectEqual(0, clip.reposition(0).?);
    try std.testing.expect(!clip.ready(.{}));
}
