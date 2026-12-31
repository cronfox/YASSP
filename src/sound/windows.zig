//! WinMM output and optional Media Foundation decoding. Every module comes
//! from System32; no named file, URL or command string reaches a media API.
const std = @import("std");
const pcm = @import("clip.zig");
const windows = std.os.windows;
const Guid = windows.GUID;
const Module = windows.HMODULE;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Handle = *anyopaque;
extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?windows.HANDLE, u32) callconv(.winapi) ?Module;
extern "kernel32" fn GetProcAddress(Module, [*:0]const u8) callconv(.winapi) ?windows.FARPROC;
extern "kernel32" fn FreeLibrary(Module) callconv(.winapi) i32;
extern "ole32" fn CoInitializeEx(?Handle, u32) callconv(.winapi) i32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;

fn bind(comptime T: type, dll: Module) !T {
    var api: T = undefined;
    inline for (comptime std.meta.fieldNames(T)) |name| {
        const proc = GetProcAddress(dll, name) orelse return error.CodecUnavailable;
        @field(api, name) = @ptrCast(@alignCast(proc));
    }
    return api;
}

const Format = extern struct {
    tag: u16 = 1,
    channels: u16 = 2,
    rate: u32 = pcm.rate,
    bytes: u32 = pcm.rate * 4,
    alignment: u16 = 4,
    bits: u16 = 16,
    extra: u16 = 0,
};
const Header = extern struct {
    data: *[pcm.block]pcm.Frame,
    length: u32 = pcm.block * 4,
    recorded: u32 = 0,
    user: usize = 0,
    flags: u32 = 0,
    loops: u32 = 0,
    next: ?*Header = null,
    reserved: usize = 0,
};
const HeaderOp = *const fn (Handle, *Header, u32) callconv(.winapi) u32;
const Wave = struct {
    waveOutOpen: *const fn (*Handle, u32, *const Format, usize, usize, u32) callconv(.winapi) u32,
    waveOutPrepareHeader: HeaderOp,
    waveOutUnprepareHeader: HeaderOp,
    waveOutWrite: HeaderOp,
    waveOutReset: *const fn (Handle) callconv(.winapi) u32,
    waveOutClose: *const fn (Handle) callconv(.winapi) u32,
};

pub const Output = struct {
    dll: Module,
    api: Wave,
    handle: Handle,
    buffers: [2][pcm.block]pcm.Frame = undefined,
    headers: [2]Header = undefined,
    prepared: [2]bool = @splat(false),

    pub const backend = "WinMM/WAVE_MAPPER";
    pub const pad_tail = false;

    pub fn open(_: @import("../runtime_log.zig").Trace, _: u64) !Output {
        if (@import("builtin").is_test) return error.OutputUnavailable;
        const dll = LoadLibraryExW(wide("winmm.dll"), null, 0x800) orelse return error.OutputUnavailable;
        errdefer _ = FreeLibrary(dll);
        const api = bind(Wave, dll) catch return error.OutputUnavailable;
        var handle: Handle = undefined;
        if (api.waveOutOpen(&handle, 0xffffffff, &.{}, 0, 0, 0) != 0) return error.OutputUnavailable;
        return .{ .dll = dll, .api = api, .handle = handle };
    }

    pub fn close(self: *Output) void {
        _ = self.api.waveOutReset(self.handle);
        for (&self.headers, self.prepared) |*header, prepared| {
            if (prepared) _ = self.api.waveOutUnprepareHeader(self.handle, header, @sizeOf(Header));
        }
        _ = self.api.waveOutClose(self.handle);
        _ = FreeLibrary(self.dll);
    }

    pub fn status(self: *Output) !pcm.Queue {
        var frames: u64 = 0;
        for (&self.headers, &self.prepared) |*header, *prepared| {
            if (!prepared.*) continue;
            if (@as(*volatile u32, &header.flags).* & 1 == 0) {
                frames += pcm.block;
                continue;
            }
            if (self.api.waveOutUnprepareHeader(self.handle, header, @sizeOf(Header)) != 0) return error.DeviceFailure;
            prepared.* = false;
        }
        const capacity = self.buffers.len * pcm.block;
        return .{ .queued = frames, .available = capacity - frames, .capacity = capacity };
    }

    pub fn write(self: *Output, _: std.Io, input: *const [pcm.block]pcm.Frame) !void {
        for (&self.headers, &self.prepared, &self.buffers) |*header, *prepared, *buffer| {
            if (prepared.*) continue;
            buffer.* = input.*;
            header.* = .{ .data = buffer };
            if (self.api.waveOutPrepareHeader(self.handle, header, @sizeOf(Header)) != 0) return error.DeviceFailure;
            prepared.* = true;
            if (self.api.waveOutWrite(self.handle, header, @sizeOf(Header)) != 0) return error.DeviceFailure;
            return;
        }
        return error.DeviceFailure;
    }
};

// Use typed MCI commands only. Opening by CD_AUDIO device type selects
// the default local drive, without enumerating drives or passing a filename.
const Mci = struct {
    mciSendCommandW: *const fn (u32, u32, usize, usize) callconv(.winapi) u32,
};
const Open = extern struct {
    callback: usize = 0,
    id: u32 = 0,
    // mmsystem.h packs the pointers directly after the 32-bit ID.
    device_type: usize align(1) = 516, // MCI_DEVTYPE_CD_AUDIO
    element: usize align(1) = 0,
    alias: usize align(1) = 0,
};
const Status = extern struct { callback: usize = 0, result: usize = 0, item: u32, track: u32 };
const Set = extern struct { callback: usize = 0, format: u32 = 10, audio: u32 = 0 }; // MCI_FORMAT_TMSF
const Play = extern struct { callback: usize = 0, from: u32, to: u32 };

pub const Disc = struct {
    dll: Module,
    api: Mci,
    id: u32,
    range: Play,

    fn status(self: *const Disc, item: u32, track: u32) !usize {
        var params: Status = .{ .item = item, .track = track };
        const flags: usize = if (track == 0) 0x100 else 0x110; // STATUS_ITEM [+ TRACK]
        if (self.api.mciSendCommandW(self.id, 0x814, flags, @intFromPtr(&params)) != 0) return error.DriveUnavailable;
        return params.result;
    }

    pub fn open(number: u8) !Disc {
        if (@import("builtin").is_test) return error.DriveUnavailable;
        const dll = LoadLibraryExW(wide("winmm.dll"), null, 0x800) orelse return error.DriveUnavailable;
        errdefer _ = FreeLibrary(dll);
        return prepare(try bind(Mci, dll), dll, number);
    }

    fn prepare(api: Mci, dll: Module, number: u8) !Disc {
        var params: Open = .{};
        if (api.mciSendCommandW(0, 0x803, 0x3000, @intFromPtr(&params)) != 0) return error.DriveUnavailable; // OPEN_TYPE | OPEN_TYPE_ID
        errdefer _ = api.mciSendCommandW(params.id, 0x804, 0, 0); // CLOSE
        var disc: Disc = .{ .dll = dll, .api = api, .id = params.id, .range = .{ .from = number, .to = 0 } };
        const count = try disc.status(3, 0); // NUMBER_OF_TRACKS
        if (number > count or try disc.status(0x4001, number) != 1088) return error.NoTrack; // CDA_STATUS_TYPE_TRACK == CDA_TRACK_AUDIO
        var format: Set = .{};
        if (api.mciSendCommandW(params.id, 0x80d, 0x400, @intFromPtr(&format)) != 0) return error.DriveUnavailable; // SET_TIME_FORMAT
        // In TMSF the low byte is the track. Omit TO for the last track.
        if (number < count) disc.range.to = number + 1;
        return disc;
    }

    pub fn play(self: *Disc) bool {
        const flags: usize = if (self.range.to == 0) 4 else 12; // FROM [+ TO], no WAIT
        return self.api.mciSendCommandW(self.id, 0x806, flags, @intFromPtr(&self.range)) == 0;
    }

    pub fn playing(self: *Disc) bool {
        const mode = self.status(4, 0) catch return false;
        return mode == 526 or mode == 528; // MODE_PLAY or MODE_SEEK
    }

    pub fn close(self: *Disc) void {
        _ = self.api.mciSendCommandW(self.id, 0x808, 0, 0); // STOP
        _ = self.api.mciSendCommandW(self.id, 0x804, 0, 0); // CLOSE
        _ = FreeLibrary(self.dll);
    }
};

test "audio CD MCI selects only an audio track and bounds playback at the following track" {
    const Offline = struct {
        fn command(id: u32, message: u32, flags: usize, param: usize) callconv(.winapi) u32 {
            switch (message) {
                0x803 => {
                    // WinMM uses byte-packed structures even on 64-bit Windows.
                    const device_type: *align(1) const usize = @ptrFromInt(param + @sizeOf(usize) + 4);
                    if (flags != 0x3000 or device_type.* != 516) return 1;
                    const params: *Open = @ptrFromInt(param);
                    params.id = 10;
                },
                0x814 => {
                    const params: *Status = @ptrFromInt(param);
                    if (id != 10) return 1;
                    if (params.item == 3 and flags == 0x100) {
                        params.result = 3;
                    } else if (params.item == 0x4001 and flags == 0x110) {
                        params.result = if (params.track == 1) 1089 else 1088;
                    } else return 1;
                },
                0x80d => if (flags != 0x400 or @as(*Set, @ptrFromInt(param)).format != 10) return 1,
                0x806 => {
                    const range: *Play = @ptrFromInt(param);
                    if (range.from == 2 and flags == 12 and range.to == 3) return 0;
                    if (range.from == 3 and flags == 4) return 0;
                    return 1;
                },
                0x804 => {},
                else => return 1,
            }
            return 0;
        }
    };
    const api: Mci = .{ .mciSendCommandW = Offline.command };
    try std.testing.expectError(error.NoTrack, Disc.prepare(api, undefined, 1));
    try std.testing.expectError(error.NoTrack, Disc.prepare(api, undefined, 4));
    var middle = try Disc.prepare(api, undefined, 2);
    try std.testing.expect(middle.play());
    var last = try Disc.prepare(api, undefined, 3);
    try std.testing.expect(last.play());
}

const adapter = @import("windows_stream.zig");
const Object = adapter.Object;
const Media = struct {
    MFStartup: *const fn (u32, u32) callconv(.winapi) i32,
    MFShutdown: *const fn () callconv(.winapi) i32,
    MFCreateMFByteStreamOnStream: *const fn (*Object, **Object) callconv(.winapi) i32,
    MFCreateAttributes: *const fn (**Object, u32) callconv(.winapi) i32,
    MFCreateMediaType: *const fn (**Object) callconv(.winapi) i32,
};
const Reader = struct {
    MFCreateSourceReaderFromByteStream: *const fn (*Object, ?*Object, **Object) callconv(.winapi) i32,
};
// PROPVARIANT's largest member occupies two pointers. The source reader
// reports duration as VT_UI8 and takes seek positions as VT_I8, both in hns.
const Variant = extern struct {
    vt: u16 = 0,
    reserved: [3]u16 = @splat(0),
    value: extern union { ticks: u64, storage: [2]usize } = .{ .ticks = 0 },
};
extern "ole32" fn PropVariantClear(*Variant) callconv(.winapi) i32;

const audio = 0xfffffffd; // MF_SOURCE_READER_FIRST_AUDIO_STREAM
const time_base = 10_000_000;
const channels_id = "{37e48bf5-645e-4c5b-89de-ada9e29b696a}";
const bits_id = "{f2deb57f-40fa-4764-aa33-ed4f2d1ff669}";
const subtype_id = Guid.parse("{f7e34c9a-42e8-4714-b74b-cb29d72c35e5}");
const pcm_id = Guid.parse("{00000001-0000-0010-8000-00aa00389b71}");

fn check(hr: i32) !void {
    if (hr < 0) return error.CodecFailure;
}

test "Media Foundation reads partial buffers and discards leftover PCM when seeking" {
    if (@import("builtin").os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var impulse = pcm.silence.*;
    std.mem.writeInt(i16, impulse[44..46], 1234, .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "sample", .data = &impulse });
    const file = try tmp.dir.openFile(io, "sample", .{});
    defer file.close(io);

    var stream = Stream.open(io, std.testing.allocator, file, impulse.len) catch |err| switch (err) {
        error.CodecUnavailable => return error.SkipZigTest,
        else => return err,
    };
    defer stream.close(io);
    try std.testing.expectEqual(8000, stream.hz);
    var frames: [17]pcm.Frame = undefined;
    // Simulate a tick five frames before the first real PCM buffer. Reading
    // past the end of the gap must not consume the impulse it precedes.
    stream.timeline.tick(stream.hz, -6250);
    try std.testing.expectEqual(4, try stream.read(io, frames[0..4]));
    for (frames[0..4]) |f| try std.testing.expectEqual(pcm.Frame{ 0, 0 }, f);
    try std.testing.expectEqual(1, try stream.read(io, &frames));
    try std.testing.expectEqual(pcm.Frame{ 0, 0 }, frames[0]);
    try std.testing.expectEqual(1, try stream.read(io, frames[0..1]));
    try std.testing.expectEqual(pcm.Frame{ 1234, 1234 }, frames[0]);
    try stream.seek(io, 0);
    var count: usize = 0;
    while (true) {
        const n = try stream.read(io, &frames);
        if (n == 0) break;
        if (count == 0) try std.testing.expectEqual(pcm.Frame{ 1234, 1234 }, frames[0]);
        count += n;
        try std.testing.expect(count <= 800);
    }
    try std.testing.expectEqual(800, count);
    try std.testing.expectEqual(800, stream.total_frames.?);
}

// Source resolvers look up byte-stream handlers by MIME type or extension.
// Supply hints for common formats, but let MF probe other binary streams.
fn hintType(stream: *Object, io: std.Io, file: std.Io.File) !void {
    var header: [16]u8 = undefined;
    const data = header[0..try file.readPositionalAll(io, &header, 0)];
    const starts = std.mem.startsWith;
    const mime: [*:0]const u16 = if (starts(u8, data, "ID3"))
        wide("audio/mpeg")
    else if (data.len >= 2 and data[0] == 0xff and data[1] & 0xe0 == 0xe0)
        if (data[1] & 0xf6 == 0xf0) wide("audio/aac") else wide("audio/mpeg")
    else if (starts(u8, data, "fLaC"))
        wide("audio/flac")
    else if (starts(u8, data, "OggS"))
        wide("audio/ogg")
    else if (starts(u8, data, "\x30\x26\xb2\x75\x8e\x66\xcf\x11\xa6\xd9\x00\xaa\x00\x62\xce\x6c"))
        wide("audio/x-ms-wma")
    else if (data.len >= 8 and std.mem.eql(u8, data[4..8], "ftyp"))
        wide("audio/mp4")
    else if (data.len >= 12 and starts(u8, data, "RIFF") and std.mem.eql(u8, data[8..12], "WAVE"))
        wide("audio/wav")
    else
        return;
    var attrs: *Object = undefined;
    const query = stream.method(0, fn (*Object, *const Guid, **Object) callconv(.winapi) i32);
    if (query(stream, &Guid.parse("{2cd2d921-c447-44a7-a13c-4adabfc247e3}"), &attrs) < 0) return;
    defer attrs.release();
    const set = attrs.method(25, fn (*Object, *const Guid, [*:0]const u16) callconv(.winapi) i32);
    _ = set(attrs, &Guid.parse("{fc358289-3cb6-460c-a424-b6681260375a}"), mime);
}

const AudioFormat = struct { hz: u32, channels: u32 };

fn currentFormat(reader: *Object) !AudioFormat {
    var current: *Object = undefined;
    try check(reader.method(6, fn (*Object, u32, **Object) callconv(.winapi) i32)(reader, audio, &current));
    defer current.release();
    var subtype: Guid = undefined;
    try check(current.method(10, fn (*Object, *const Guid, *Guid) callconv(.winapi) i32)(current, &subtype_id, &subtype));
    if (!std.meta.eql(subtype, pcm_id)) return error.InvalidAudio;
    const channels = try current.attribute(channels_id);
    const hz = try current.attribute("{5faeeae7-0290-4c31-9e8a-c534f68d9dba}");
    const bits = try current.attribute(bits_id);
    if (channels == 0 or bits != 16 or hz < 1000 or hz > 384000) return error.InvalidAudio;
    return .{ .channels = channels, .hz = hz };
}

fn selectAudio(mf: Media, reader: *Object) !AudioFormat {
    const select = reader.method(4, fn (*Object, u32, i32) callconv(.winapi) i32);
    try check(select(reader, 0xfffffffe, 0));
    try check(select(reader, audio, 1));
    var format: *Object = undefined;
    try check(mf.MFCreateMediaType(&format));
    defer format.release();
    const set = format.method(24, fn (*Object, *const Guid, *const Guid) callconv(.winapi) i32);
    try check(set(format, &Guid.parse("{48eba18e-f8c9-4687-bf11-0a74c9f96a8f}"), &Guid.parse("{73647561-0000-0010-8000-00aa00389b71}")));
    try check(set(format, &subtype_id, &pcm_id));
    const set_int = format.method(21, fn (*Object, *const Guid, u32) callconv(.winapi) i32);
    try check(set_int(format, &Guid.parse(bits_id), 16));
    const apply = reader.method(7, fn (*Object, u32, ?*u32, *Object) callconv(.winapi) i32);
    try check(apply(reader, audio, null, format));
    const native = try currentFormat(reader);
    if (native.channels <= 2) return native;
    // Use the system downmixer for surround; don't require it for mono.
    try check(set_int(format, &Guid.parse(channels_id), 2));
    try check(apply(reader, audio, null, format));
    const stereo = try currentFormat(reader);
    if (stereo.channels != 2) return error.InvalidAudio;
    return stereo;
}

fn duration(reader: *Object, hz: u32) ?u64 {
    const get = reader.method(12, fn (*Object, u32, *const Guid, *Variant) callconv(.winapi) i32);
    var value: Variant = .{};
    defer _ = PropVariantClear(&value);
    if (get(reader, 0xffffffff, &Guid.parse("{6c990d33-bb8e-477a-8598-0d5d96fcd88a}"), &value) < 0 or
        value.vt != 21 or value.value.ticks == 0 or value.value.ticks > std.math.maxInt(i64)) return null;
    return @intCast((@as(u128, value.value.ticks) * hz + time_base / 2) / time_base);
}

// A STREAMTICK marks a missing sample, not a duration. Only another tick,
// a sample or a timestamped end can establish how long the gap lasted.
const Timeline = struct {
    origin: ?i64 = null, // first timestamp, in 100 ns units
    next_frame: ?i64 = null, // absolute source frames, including any seek target
    gap_start: ?i64 = null,
    pending: u64 = 0,
    decoded: u64 = 0,
    from_start: bool = true,

    fn frameAt(hz: u32, timestamp: i64) i64 {
        return @intCast(@divFloor(@as(i128, timestamp) * hz + time_base / 2, time_base));
    }

    fn seekTime(self: Timeline, hz: u32, frame: u64) !u64 {
        if (frame == 0) return 0;
        const ticks = @divFloor(@as(i128, frame) * time_base, hz) + (self.origin orelse 0);
        if (ticks > std.math.maxInt(i64)) return error.Unseekable;
        return @intCast(@max(0, ticks));
    }

    fn reset(self: *Timeline, hz: u32, frame: u64) void {
        self.* = if (frame == 0) .{} else .{
            .origin = self.origin orelse 0,
            .next_frame = frameAt(hz, self.origin orelse 0) + @as(i64, @intCast(frame)),
            .from_start = false,
        };
    }

    fn advanceGap(self: *Timeline, at: i64) void {
        const start = self.gap_start orelse return;
        if (at > start) {
            self.pending += @intCast(at - start);
            self.gap_start = at;
        }
    }

    fn tick(self: *Timeline, hz: u32, timestamp: i64) void {
        if (self.origin == null) self.origin = timestamp;
        const at = frameAt(hz, timestamp);
        if (self.gap_start == null) self.gap_start = @max(at, self.next_frame orelse at);
        // Don't turn an empty stream made entirely of ticks into playable PCM.
        if (self.decoded != 0) self.advanceGap(at);
    }

    fn sample(self: *Timeline, hz: u32, timestamp: i64, count: u32) u32 {
        if (self.origin == null) self.origin = timestamp;
        const at = frameAt(hz, timestamp);
        self.advanceGap(at);
        self.gap_start = null;
        // MF may land on an earlier keyframe. Skip preroll up to the target.
        var skip: u32 = 0;
        if (!self.from_start and self.decoded == 0) {
            const preroll = self.next_frame.? - at;
            if (preroll >= count) return count;
            if (preroll > 0) skip = @intCast(preroll);
        }
        self.next_frame = at + count;
        self.decoded += count - skip;
        return skip;
    }

    fn end(self: *Timeline, hz: u32, timestamp: i64) void {
        if (self.decoded != 0) self.advanceGap(frameAt(hz, timestamp));
        self.gap_start = null;
    }

    fn silence(self: *Timeline, frames: []pcm.Frame) usize {
        const n: usize = @intCast(@min(self.pending, frames.len));
        @memset(frames[0..n], @splat(0));
        self.pending -= n;
        self.decoded += n;
        return n;
    }

    fn durationAtEnd(self: Timeline, estimate: ?u64) !?u64 {
        if (!self.from_start) return estimate;
        if (self.decoded == 0) return error.InvalidAudio;
        return self.decoded;
    }
};

test "Media Foundation only fills marked gaps and preserves the following sample" {
    var timeline: Timeline = .{};
    const hz = 1000;
    var frames: [3]pcm.Frame = @splat(.{ 10, 11 });
    // Neither a non-zero first timestamp nor unmarked drift is a gap.
    try std.testing.expectEqual(0, timeline.sample(hz, 20_000_000, 10));
    try std.testing.expectEqual(0, timeline.sample(hz, 20_200_000, 10));
    try std.testing.expectEqual(0, timeline.silence(&frames));
    // A tick overlapping the previous sample must not pad that sample twice.
    timeline.tick(hz, 20_290_000);
    timeline.tick(hz, 20_340_000);
    try std.testing.expectEqual(3, timeline.silence(&frames));
    for (frames) |f| try std.testing.expectEqual(pcm.Frame{ 0, 0 }, f);
    try std.testing.expectEqual(1, timeline.silence(&frames));
    try std.testing.expectEqual(0, timeline.sample(hz, 20_360_000, 4));
    try std.testing.expectEqual(2, timeline.silence(&frames));
    try std.testing.expectEqual(0, timeline.silence(&frames));
    // A bare terminal tick carries no duration; do not pad to an estimate.
    timeline.tick(hz, 20_400_000);
    timeline.end(hz, 0);
    try std.testing.expectEqual(0, timeline.silence(&frames));
    try std.testing.expectEqual(30, try timeline.durationAtEnd(500));
}

test "Media Foundation clips gaps and preroll on seek and clears pending silence on repeat" {
    var timeline: Timeline = .{};
    const hz = 1000;
    var frames: [4]pcm.Frame = undefined;
    timeline.tick(hz, 10_000_000);
    timeline.tick(hz, 10_020_000);
    try std.testing.expectEqual(0, timeline.silence(&frames));
    try std.testing.expectEqual(0, timeline.sample(hz, 10_050_000, 20));
    try std.testing.expectEqual(4, timeline.silence(&frames));
    try std.testing.expectEqual(10_200_000, try timeline.seekTime(hz, 20));
    timeline.reset(hz, 20);
    timeline.tick(hz, 10_150_000);
    try std.testing.expectEqual(0, timeline.sample(hz, 10_220_000, 4));
    try std.testing.expectEqual(2, timeline.silence(&frames));
    try std.testing.expectEqual(500, try timeline.durationAtEnd(500));
    timeline.reset(hz, 20);
    try std.testing.expectEqual(2, timeline.sample(hz, 10_180_000, 4));
    timeline.tick(hz, 10_220_000);
    timeline.end(hz, std.math.maxInt(i64));
    try std.testing.expectEqual(4, timeline.silence(&frames));
    timeline.reset(hz, 0);
    try std.testing.expectEqual(0, timeline.silence(&frames));
    try std.testing.expectError(error.InvalidAudio, timeline.durationAtEnd(500));
}

pub const Stream = struct {
    platform: Module,
    rw: Module,
    mf: Media,
    reader: *Object,
    callback: *adapter.Callback,
    hz: u32,
    channels: u32,
    total_frames: ?u64,
    timeline: Timeline = .{},
    eos: bool = false,
    buffer: ?*Object = null,
    samples: []align(1) const i16 = &.{},

    pub fn open(io: std.Io, a: std.mem.Allocator, file: std.Io.File, size: u64) !Stream {
        const platform = LoadLibraryExW(wide("mfplat.dll"), null, 0x800) orelse return error.CodecUnavailable;
        errdefer _ = FreeLibrary(platform);
        const rw = LoadLibraryExW(wide("mfreadwrite.dll"), null, 0x800) orelse return error.CodecUnavailable;
        errdefer _ = FreeLibrary(rw);
        const mf = try bind(Media, platform);
        const reader_api = try bind(Reader, rw);
        try check(CoInitializeEx(null, 0));
        errdefer CoUninitialize();
        try check(mf.MFStartup(0x20070, 1)); // MFSTARTUP_NOSOCKET
        errdefer _ = mf.MFShutdown();

        const input = try adapter.Input.open(io, a, file, size);
        defer input.release();
        var stream: *Object = undefined;
        try check(mf.MFCreateMFByteStreamOnStream(input, &stream));
        defer stream.release();
        try hintType(stream, io, file);

        const callback = try a.create(adapter.Callback);
        callback.* = .{ .allocator = a, .io = io };
        errdefer callback.iface.release();
        var attrs: *Object = undefined;
        try check(mf.MFCreateAttributes(&attrs, 1));
        defer attrs.release();
        const set = attrs.method(27, fn (*Object, *const Guid, *Object) callconv(.winapi) i32);
        try check(set(attrs, &Guid.parse("{1e3dbeac-bb43-4c35-b507-cd644464c965}"), &callback.iface));
        var reader: *Object = undefined;
        try check(reader_api.MFCreateSourceReaderFromByteStream(stream, attrs, &reader));
        errdefer reader.release();
        const format = try selectAudio(mf, reader);
        return .{
            .platform = platform,
            .rw = rw,
            .mf = mf,
            .reader = reader,
            .callback = callback,
            .hz = format.hz,
            .channels = format.channels,
            .total_frames = duration(reader, format.hz),
        };
    }

    pub fn close(self: *Stream, _: std.Io) void {
        self.dropBuffer();
        if (self.callback.pending) _ = self.reader.method(10, fn (*Object, u32) callconv(.winapi) i32)(self.reader, audio);
        self.reader.release();
        self.callback.iface.release();
        _ = self.mf.MFShutdown();
        CoUninitialize();
        _ = FreeLibrary(self.rw);
        _ = FreeLibrary(self.platform);
    }

    pub fn seek(self: *Stream, _: std.Io, frame: u64) !void {
        if (self.callback.pending) return error.Unseekable;
        const time: Variant = .{ .vt = 20, .value = .{ .ticks = try self.timeline.seekTime(self.hz, frame) } };
        const set = self.reader.method(8, fn (*Object, *const Guid, *const Variant) callconv(.winapi) i32);
        self.dropBuffer();
        if (set(self.reader, &std.mem.zeroes(Guid), &time) < 0) return error.Unseekable;
        self.timeline.reset(self.hz, frame);
        self.eos = false;
    }

    fn dropBuffer(self: *Stream) void {
        const buf = self.buffer orelse return;
        _ = buf.method(4, fn (*Object) callconv(.winapi) i32)(buf); // Unlock
        buf.release();
        self.buffer = null;
        self.samples = &.{};
    }

    // Keep just one locked PCM buffer, even if the caller reads a frame at
    // a time. Bound the possible copy inside ConvertToContiguousBuffer.
    fn takeSample(self: *Stream, sample: *Object, timestamp: i64) !void {
        var length: u32 = undefined;
        try check(sample.method(45, fn (*Object, *u32) callconv(.winapi) i32)(sample, &length));
        if (length == 0) return;
        if (length > 8 << 20 or length % (self.channels * 2) != 0) return error.InvalidAudio;
        const count = length / (self.channels * 2);
        const skip = self.timeline.sample(self.hz, timestamp, count);
        if (skip == count) return;
        var buf: *Object = undefined;
        try check(sample.method(41, fn (*Object, **Object) callconv(.winapi) i32)(sample, &buf));
        errdefer buf.release();
        var bytes: [*]align(1) const i16 = undefined;
        var actual: u32 = undefined;
        try check(buf.method(3, fn (*Object, *[*]align(1) const i16, ?*u32, *u32) callconv(.winapi) i32)(buf, &bytes, null, &actual));
        errdefer _ = buf.method(4, fn (*Object) callconv(.winapi) i32)(buf);
        if (actual != length) return error.InvalidAudio;
        self.buffer = buf;
        self.samples = bytes[skip * self.channels .. actual / 2];
    }

    pub fn read(self: *Stream, io: std.Io, frames: []pcm.Frame) !usize {
        if (self.buffer == null and self.timeline.pending == 0) {
            const deadline = std.Io.Clock.Timestamp.fromNow(io, .{ .clock = .awake, .raw = .fromSeconds(2) });
            while (!self.eos) {
                if (deadline.compare(.lte, .now(io, .awake))) return error.CodecTimeout;
                const next = try self.callback.next(self.reader, audio, deadline);
                defer if (next.sample) |s| s.release();
                try check(next.status);
                if (next.flags & 1 != 0) return error.InvalidAudio;
                if (next.flags & 0x20 != 0) { // CURRENTMEDIATYPECHANGED
                    const fmt = try currentFormat(self.reader);
                    if (fmt.hz != self.hz or fmt.channels > 2) return error.InvalidAudio;
                    self.channels = fmt.channels;
                }
                self.eos = next.flags & 2 != 0;
                if (next.flags & 0x100 != 0) self.timeline.tick(self.hz, next.timestamp);
                if (next.sample) |s| try self.takeSample(s, next.timestamp);
                if (self.eos) self.timeline.end(self.hz, next.timestamp);
                if (self.buffer != null or self.timeline.pending != 0) break;
            }
        }
        // Keep the sample which ended the gap locked until silence drains.
        if (self.timeline.pending != 0) return self.timeline.silence(frames);
        if (self.buffer == null) {
            self.total_frames = try self.timeline.durationAtEnd(self.total_frames);
            return 0;
        }

        const n = @min(frames.len, self.samples.len / self.channels);
        if (self.channels == 2) {
            @memcpy(std.mem.sliceAsBytes(frames[0..n]), std.mem.sliceAsBytes(self.samples[0 .. 2 * n]));
        } else {
            for (frames[0..n], self.samples[0..n]) |*frame, value| frame.* = @splat(value);
        }
        self.samples = self.samples[n * self.channels ..];
        if (self.samples.len == 0) self.dropBuffer();
        return n;
    }
};
