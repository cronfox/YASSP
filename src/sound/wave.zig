//! Dependency-free RIFF PCM. Scan chunk headers without reading the payload
//! and convert at most one bounded batch, even for a multi-hour recording.
const std = @import("std");
const pcm = @import("clip.zig");
const Io = std.Io;
const Wave = @This();

file: Io.File,
start: u64,
hz: u32,
stride: u16,
bits: u16,
total_frames: u64,
cursor: u64 = 0,

fn num(comptime T: type, b: []const u8) T {
    return std.mem.readInt(T, b[0..@sizeOf(T)], .little);
}

fn sample(b: []const u8, bits: u16) i16 {
    return switch (bits) {
        8 => (@as(i16, b[0]) - 128) * 256,
        16 => num(i16, b),
        24 => num(i16, b[1..]),
        32 => num(i16, b[2..]),
        else => unreachable,
    };
}

pub fn open(io: Io, file: Io.File, size: u64, header: *const [12]u8) !Wave {
    const end = 8 + @as(u64, num(u32, header[4..]));
    if (end < 12 or end > size) return error.InvalidWave;
    var offset: u64 = 12;
    var format: [16]u8 = undefined;
    var found_format = false;
    var start: u64 = 0;
    var length: u32 = 0;
    // Bound the work even for a file made entirely of empty chunks.
    for (0..4096) |_| {
        if (offset + 8 > end) break;
        var chunk: [8]u8 = undefined;
        if (try file.readPositionalAll(io, &chunk, offset) != chunk.len) return error.InvalidWave;
        const len = num(u32, chunk[4..]);
        offset += 8;
        if (offset + len > end) return error.InvalidWave;
        if (std.mem.eql(u8, chunk[0..4], "fmt ")) {
            if (len < format.len or try file.readPositionalAll(io, &format, offset) != format.len) return error.InvalidWave;
            found_format = true;
        } else if (std.mem.eql(u8, chunk[0..4], "data")) {
            start = offset;
            length = len;
        }
        if (found_format and length > 0) break;
        offset += @as(u64, len) + (len & 1);
    }
    if (!found_format or length == 0) return error.InvalidWave;
    const channels = num(u16, format[2..]);
    const hz = num(u32, format[4..]);
    const stride = num(u16, format[12..]);
    const bits = num(u16, format[14..]);
    if (num(u16, &format) != 1 or channels > 2 or bits > 32) return error.UnsupportedWave;
    if (channels == 0 or hz < 1000 or hz > 384000 or bits < 8 or bits % 8 != 0 or
        stride != channels * (bits / 8) or length % stride != 0) return error.InvalidWave;
    return .{ .file = file, .start = start, .hz = hz, .stride = stride, .bits = bits, .total_frames = length / stride };
}

pub fn seek(self: *Wave, _: Io, frame: u64) !void {
    if (frame > self.total_frames) return error.NotSeekable;
    self.cursor = frame;
}

pub fn read(self: *Wave, io: Io, frames: []pcm.Frame) !usize {
    var scratch: [32 * 1024]u8 = undefined;
    const n: usize = @intCast(@min(frames.len, self.total_frames - self.cursor, scratch.len / self.stride));
    if (n == 0) return 0;
    const direct = @import("builtin").cpu.arch.endian() == .little and self.bits == 16 and self.stride == 4;
    const bytes = if (direct) std.mem.sliceAsBytes(frames[0..n]) else scratch[0 .. n * self.stride];
    if (try self.file.readPositionalAll(io, bytes, self.start + self.cursor * self.stride) != bytes.len) return error.InvalidWave;
    if (!direct) {
        const width = self.bits / 8;
        for (frames[0..n], 0..) |*pair, i| {
            const b = bytes[i * self.stride ..];
            pair[0] = sample(b, self.bits);
            pair[1] = if (width == self.stride) pair[0] else sample(b[width..], self.bits);
        }
    }
    self.cursor += n;
    return n;
}

test "package sound rejects truncated WAV and skips odd padded chunks before mono samples" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = "RIFF\x30\x00\x00\x00WAVEJUNK\x01\x00\x00\x00x\x00fmt \x10\x00\x00\x00\x01\x00\x01\x00" ++
        "\x40\x1f\x00\x00\x40\x1f\x00\x00\x01\x00\x08\x00data\x02\x00\x00\x00\x00\xff";
    try tmp.dir.writeFile(io, .{ .sub_path = "test", .data = data });
    const file = try tmp.dir.openFile(io, "test", .{});
    defer file.close(io);
    try std.testing.expectError(error.InvalidWave, open(io, file, data.len - 1, data[0..12]));
    var wave = try open(io, file, data.len, data[0..12]);
    var result: [2]pcm.Frame = undefined;
    try std.testing.expectEqual(2, try wave.read(io, &result));
    try std.testing.expectEqual(pcm.Frame{ -32768, -32768 }, result[0]);
    try std.testing.expectEqual(pcm.Frame{ 32512, 32512 }, result[1]);
}
