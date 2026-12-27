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

    pub fn open() !Output {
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

    pub fn queued(self: *Output) !u64 {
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
        return frames;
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

const Object = extern struct {
    table: [*]const *const anyopaque,

    fn method(self: *Object, comptime index: usize, comptime T: type) *const T {
        return @ptrCast(@alignCast(self.table[index]));
    }

    fn release(self: *Object) void {
        _ = self.method(2, fn (*Object) callconv(.winapi) u32)(self);
    }

    fn attribute(self: *Object, comptime id: []const u8) !u32 {
        var result: u32 = undefined;
        try check(self.method(7, fn (*Object, *const Guid, *u32) callconv(.winapi) i32)(self, &Guid.parse(id), &result));
        return result;
    }
};
const Media = struct {
    MFStartup: *const fn (u32, u32) callconv(.winapi) i32,
    MFShutdown: *const fn () callconv(.winapi) i32,
    MFCreateMFByteStreamOnStream: *const fn (*Object, **Object) callconv(.winapi) i32,
    MFCreateMediaType: *const fn (**Object) callconv(.winapi) i32,
};
const Reader = struct {
    MFCreateSourceReaderFromByteStream: *const fn (*Object, ?*Object, **Object) callconv(.winapi) i32,
};
const Memory = struct {
    SHCreateMemStream: *const fn ([*]const u8, u32) callconv(.winapi) ?*Object,
};
fn check(hr: i32) !void {
    if (hr < 0) return error.CodecFailure;
}

pub fn decode(io: std.Io, a: std.mem.Allocator, data: []const u8, _: pcm.Container) !pcm.Clip {
    const platform = LoadLibraryExW(wide("mfplat.dll"), null, 0x800) orelse return error.CodecUnavailable;
    defer _ = FreeLibrary(platform);
    const rw = LoadLibraryExW(wide("mfreadwrite.dll"), null, 0x800) orelse return error.CodecUnavailable;
    defer _ = FreeLibrary(rw);
    const utils = LoadLibraryExW(wide("shlwapi.dll"), null, 0x800) orelse return error.CodecUnavailable;
    defer _ = FreeLibrary(utils);
    const mf = try bind(Media, platform);
    const reader_api = try bind(Reader, rw);
    const memory = try bind(Memory, utils);
    try check(CoInitializeEx(null, 0));
    defer CoUninitialize();
    try check(mf.MFStartup(0x20070, 1)); // MFSTARTUP_NOSOCKET
    defer _ = mf.MFShutdown();
    const input = memory.SHCreateMemStream(data.ptr, @intCast(data.len)) orelse return error.InvalidAudio;
    defer input.release();
    var stream: *Object = undefined;
    try check(mf.MFCreateMFByteStreamOnStream(input, &stream));
    defer stream.release();
    var reader: *Object = undefined;
    try check(reader_api.MFCreateSourceReaderFromByteStream(stream, null, &reader));
    defer reader.release();
    const audio = 0xfffffffd; // MF_SOURCE_READER_FIRST_AUDIO_STREAM
    const select = reader.method(4, fn (*Object, u32, i32) callconv(.winapi) i32);
    try check(select(reader, 0xfffffffe, 0));
    try check(select(reader, audio, 1));
    var format: *Object = undefined;
    try check(mf.MFCreateMediaType(&format));
    defer format.release();
    const set = format.method(24, fn (*Object, *const Guid, *const Guid) callconv(.winapi) i32);
    try check(set(format, &Guid.parse("{48eba18e-f8c9-4687-bf11-0a74c9f96a8f}"), &Guid.parse("{73647561-0000-0010-8000-00aa00389b71}")));
    try check(set(format, &Guid.parse("{f7e34c9a-42e8-4714-b74b-cb29d72c35e5}"), &Guid.parse("{00000001-0000-0010-8000-00aa00389b71}")));
    try check(reader.method(7, fn (*Object, u32, ?*u32, *Object) callconv(.winapi) i32)(reader, audio, null, format));
    var current: *Object = undefined;
    try check(reader.method(6, fn (*Object, u32, **Object) callconv(.winapi) i32)(reader, audio, &current));
    defer current.release();
    const channels = try current.attribute("{37e48bf5-645e-4c5b-89de-ada9e29b696a}");
    const hz = try current.attribute("{5faeeae7-0290-4c31-9e8a-c534f68d9dba}");
    const bits = try current.attribute("{f2deb57f-40fa-4764-aa33-ed4f2d1ff669}");
    if (channels < 1 or channels > 2 or bits != 16 or hz < 1000 or hz > 384000) return error.InvalidAudio;
    var frames: std.ArrayList(pcm.Frame) = .empty;
    errdefer frames.deinit(a);
    const read = reader.method(9, fn (*Object, u32, u32, ?*u32, *u32, ?*i64, *?*Object) callconv(.winapi) i32);
    const until = std.Io.Clock.awake.now(io).toMilliseconds() + 2000;
    while (std.Io.Clock.awake.now(io).toMilliseconds() < until) {
        var flags: u32 = 0;
        var sample: ?*Object = null;
        try check(read(reader, audio, 0, null, &flags, null, &sample));
        defer if (sample) |s| s.release();
        if (flags & 0x21 != 0) return error.InvalidAudio;
        if (sample) |s| {
            var buf: *Object = undefined;
            try check(s.method(41, fn (*Object, **Object) callconv(.winapi) i32)(s, &buf));
            defer buf.release();
            var bytes: [*]align(1) const i16 = undefined;
            var length: u32 = 0;
            try check(buf.method(3, fn (*Object, *[*]align(1) const i16, ?*u32, *u32) callconv(.winapi) i32)(buf, &bytes, null, &length));
            defer _ = buf.method(4, fn (*Object) callconv(.winapi) i32)(buf);
            const count = length / (channels * 2);
            if (count > pcm.max_frames - frames.items.len) return error.FileTooBig;
            for (try frames.addManyAsSlice(a, count)) |*pair| {
                pair.* = .{ bytes[0], bytes[channels - 1] };
                bytes += channels;
            }
        }
        if (flags & 2 != 0) {
            if (frames.items.len == 0) return error.InvalidAudio;
            return .{ .frames = try frames.toOwnedSlice(a), .hz = hz };
        }
    }
    return error.CodecTimeout;
}
