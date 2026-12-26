//! Read-only GSMTC snapshots on the media worker's WinRT apartment.
const std = @import("std");
const types = @import("media_types.zig");
const Track = types.Track;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Guid = std.os.windows.GUID;
const Module = std.os.windows.HMODULE;
const HString = ?*opaque {};
const class_name = wide("Windows.Media.Control.GlobalSystemMediaTransportControlsSessionManager");
const manager_statics = Guid.parse("{2050c4ee-11a0-57de-aed7-c97c70338245}");
const async_info = Guid.parse("{00000036-0000-0000-c000-000000000046}");

pub const Source = struct {
    io: std.Io,
    dll: Module,
    rt: Runtime,
    manager: *Manager,

    pub fn init(io: std.Io) !Source {
        // LOAD_LIBRARY_SEARCH_SYSTEM32. Probe the factory, not the reported OS
        // version: Windows 10 1809 added GSMTC, which may also be absent on Wine.
        const dll = LoadLibraryExW(wide("combase.dll"), null, 0x800) orelse return error.Unavailable;
        errdefer _ = FreeLibrary(dll);
        var rt: Runtime = undefined;
        inline for (@typeInfo(Runtime).@"struct".field_names) |name| {
            const proc = GetProcAddress(dll, name) orelse return error.Unavailable;
            @field(rt, name) = @ptrCast(@alignCast(proc));
        }
        try check(rt.RoInitialize(1)); // RO_INIT_MULTITHREADED
        errdefer rt.RoUninitialize();

        var name: HString = null;
        try check(rt.WindowsCreateString(class_name, class_name.len, &name));
        defer _ = rt.WindowsDeleteString(name);
        var factory: ?*Statics = null;
        try check(rt.RoGetActivationFactory(name, &manager_statics, &factory));
        const statics = factory orelse return error.Unavailable;
        defer statics.release();
        const request = try object(Operation(Manager), statics, statics.v.RequestAsync);
        defer request.release();
        const manager = try result(Manager, request, io, deadline(io, 500));
        return .{ .io = io, .dll = dll, .rt = rt, .manager = manager };
    }

    pub fn deinit(self: *Source) void {
        self.manager.release();
        self.rt.RoUninitialize();
        _ = FreeLibrary(self.dll);
    }

    pub fn snapshot(self: *Source, a: Allocator) ![]const Track {
        const sessions = try object(Sessions, self.manager, self.manager.v.GetSessions);
        defer sessions.release();
        const count = @min(types.max_sessions, try get(u32, sessions, sessions.v.Size));
        if (count == 0) return &.{};

        // Launch requests together so one unresponsive player cannot consume
        // the other players' time budget, or multiply the shutdown delay.
        var pending: [types.max_sessions]Pending = undefined;
        var n: usize = 0;
        defer for (pending[0..n]) |p| {
            p.request.release();
            p.session.release();
        };
        const until = deadline(self.io, 150);
        const tracks = try a.alloc(Track, count);
        var used: usize = 0;
        for (0..count) |i| {
            var app: Bytes = "";
            const request = Pending.start(self, a, sessions, @intCast(i), &app) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => {
                    tracks[used] = .unavailable(app);
                    used += 1;
                    continue;
                },
            };
            pending[n] = request orelse continue;
            n += 1;
        }
        for (pending[0..n]) |p| {
            const track = p.finish(self, a, until) catch |err| switch (err) {
                error.OutOfMemory, error.Canceled => return err,
                else => Track.unavailable(p.app),
            };
            tracks[used] = track orelse continue;
            used += 1;
        }
        return tracks[0..used];
    }
};

const Pending = struct {
    session: *Session,
    request: *Operation(Properties),
    playing: bool,
    playback_type: MediaType,

    app: Bytes,

    fn start(source: *Source, a: Allocator, sessions: *Sessions, index: u32, app: *Bytes) !?Pending {
        var item: ?*Session = null;
        try check(sessions.v.GetAt(sessions, index, &item));
        const session = item orelse return error.Unavailable;
        errdefer session.release();
        app.* = try source.rt.text(a, session, session.v.SourceAppUserModelId);
        if (app.*.len == 0) return error.Unavailable;
        const info = try object(PlaybackInfo, session, session.v.GetPlaybackInfo);
        defer info.release();
        const playing = switch (try get(Status, info, info.v.PlaybackStatus)) {
            .playing => true,
            .paused => false,
            else => {
                session.release();
                return null;
            },
        };
        return .{
            .session = session,
            .app = app.*,
            .playing = playing,
            .playback_type = mediaType(info, info.v.PlaybackType),
            .request = try object(Operation(Properties), session, session.v.TryGetMediaPropertiesAsync),
        };
    }

    fn finish(p: Pending, source: *Source, a: Allocator, until: std.Io.Timestamp) !?Track {
        const props = try result(Properties, p.request, source.io, until);
        defer props.release();
        const kind = switch (mediaType(props, props.v.PlaybackType)) {
            .unknown => p.playback_type,
            else => |kind| kind,
        };
        if (kind == .image) return null;

        const rt = &source.rt;
        const title = try rt.text(a, props, props.v.Title);
        if (title.len == 0) return null;
        return .{
            .source = p.app,
            .title = title,
            .playing = p.playing,
            .video = kind == .video,
            .artist = try rt.text(a, props, props.v.Artist),
            .album = try rt.text(a, props, props.v.AlbumTitle),
            .albumartist = try rt.text(a, props, props.v.AlbumArtist),
            .subtitle = try rt.text(a, props, props.v.Subtitle),
            .genre = try rt.genres(a, props),
            .duration = duration(p.session),
        };
    }
};

fn mediaType(owner: *anyopaque, getter: Getter(?*PlaybackType)) MediaType {
    const ref = object(PlaybackType, owner, getter) catch return .unknown;
    defer ref.release();
    return get(MediaType, ref, ref.v.Value) catch .unknown;
}

fn duration(session: *Session) ?u64 {
    const timeline = object(Timeline, session, session.v.GetTimelineProperties) catch return null;
    defer timeline.release();
    const start = get(i64, timeline, timeline.v.StartTime) catch return null;
    const end = get(i64, timeline, timeline.v.EndTime) catch return null;
    return seconds(start, end);
}

fn seconds(start: i64, end: i64) ?u64 {
    const ticks, const overflow = @subWithOverflow(end, start);
    if (overflow != 0 or ticks < 10_000_000) return null;
    return @intCast(@divTrunc(ticks, 10_000_000)); // WinRT TimeSpan: 100 ns
}

fn deadline(io: std.Io, ms: i64) std.Io.Timestamp {
    return std.Io.Timestamp.now(io, .awake).addDuration(.fromMilliseconds(ms));
}

// Poll IAsyncInfo on the worker rather than handing WinRT callbacks a pointer
// into a snapshot that may already have been discarded after a timeout.
fn result(comptime T: type, op: *Operation(T), io: std.Io, until: std.Io.Timestamp) !*T {
    var ptr: ?*AsyncInfo = null;
    try check(op.v.base.QueryInterface(op, &async_info, &ptr));
    const info = ptr orelse return error.Unavailable;
    defer info.release();
    while (true) {
        const status = try get(AsyncStatus, info, info.v.Status);
        if (status != .started) {
            defer _ = info.v.Close(info);
            if (status != .completed) return error.Unavailable;
            return object(T, op, op.v.GetResults);
        }
        if (std.Io.Timestamp.now(io, .awake).compare(.gte, until)) {
            _ = info.v.Cancel(info);
            return error.Timeout;
        }
        io.sleep(.fromMilliseconds(5), .awake) catch |err| {
            _ = info.v.Cancel(info);
            return err;
        };
    }
}

const TextBuffer = [3 * types.max_field]u8;

fn decode(buffer: *TextBuffer, units: []const u16) Bytes {
    if (units.len > types.max_field) return "";
    const n = std.unicode.utf16LeToUtf8(buffer, units) catch return "";
    return if (n <= types.max_field) buffer[0..n] else "";
}

const Runtime = struct {
    RoInitialize: *const fn (i32) callconv(.winapi) i32,
    RoUninitialize: *const fn () callconv(.winapi) void,
    RoGetActivationFactory: *const fn (HString, *const Guid, *?*Statics) callconv(.winapi) i32,
    WindowsCreateString: *const fn ([*]const u16, u32, *HString) callconv(.winapi) i32,
    WindowsDeleteString: *const fn (HString) callconv(.winapi) i32,
    WindowsGetStringRawBuffer: *const fn (HString, *u32) callconv(.winapi) [*]const u16,

    fn take(rt: *const Runtime, string: HString, buffer: *TextBuffer) Bytes {
        defer _ = rt.WindowsDeleteString(string);
        var len: u32 = undefined;
        const data = rt.WindowsGetStringRawBuffer(string, &len);
        return decode(buffer, data[0..len]);
    }

    fn text(rt: *const Runtime, a: Allocator, owner: *anyopaque, getter: Getter(HString)) !Bytes {
        const string = get(HString, owner, getter) catch return "";
        var buffer: TextBuffer = undefined;
        return a.dupe(u8, rt.take(string, &buffer));
    }

    fn genres(rt: *const Runtime, a: Allocator, props: *Properties) !Bytes {
        const list = object(Genres, props, props.v.Genres) catch return "";
        defer list.release();
        const count = get(u32, list, list.v.Size) catch return "";
        var storage: [types.max_field]u8 = undefined;
        var joined = std.Io.Writer.fixed(&storage);
        for (0..@min(count, 32)) |i| {
            var string: HString = null;
            if (list.v.GetAt(list, @intCast(i), &string) < 0) continue;
            var buffer: TextBuffer = undefined;
            const value = rt.take(string, &buffer);
            if (value.len == 0) continue;
            const sep: Bytes = if (joined.end == 0) "" else ", ";
            if (value.len + sep.len > joined.unusedCapacityLen()) break;
            joined.writeAll(sep) catch unreachable;
            joined.writeAll(value) catch unreachable;
        }
        return a.dupe(u8, joined.buffered());
    }
};

fn check(hr: i32) !void {
    if (hr < 0) return error.Unavailable;
}

fn get(comptime T: type, owner: *anyopaque, getter: Getter(T)) !T {
    var value: T = undefined;
    try check(getter(owner, &value));
    return value;
}

fn object(comptime T: type, owner: *anyopaque, getter: Getter(?*T)) !*T {
    return (try get(?*T, owner, getter)) orelse error.Unavailable;
}

// Only the vtable prefixes consumed here, in Windows SDK metadata order
// (windows.media.control.h, windows.foundation.h, asyncinfo.h). Unused
// slots are pointer-sized. No control methods, artwork or event handlers.
fn Getter(comptime T: type) type {
    return *const fn (*anyopaque, *T) callconv(.winapi) i32;
}

fn Interface(comptime VTable: type) type {
    return extern struct {
        v: *const VTable,

        fn release(self: *@This()) void {
            _ = self.v.base.Release(self);
        }
    };
}

const Inspectable = extern struct {
    QueryInterface: *const fn (*anyopaque, *const Guid, *?*AsyncInfo) callconv(.winapi) i32,
    AddRef: usize,
    Release: *const fn (*anyopaque) callconv(.winapi) u32,
    GetIids: usize,
    GetRuntimeClassName: usize,
    GetTrustLevel: usize,
};
const AsyncStatus = enum(i32) { started = 0, completed = 1, canceled = 2, failed = 3, _ };
const AsyncInfo = Interface(extern struct {
    base: Inspectable,
    Id: usize,
    Status: Getter(AsyncStatus),
    ErrorCode: usize,
    Cancel: *const fn (*anyopaque) callconv(.winapi) i32,
    Close: *const fn (*anyopaque) callconv(.winapi) i32,
});

fn Operation(comptime T: type) type {
    return Interface(extern struct {
        base: Inspectable,
        put_Completed: usize,
        get_Completed: usize,
        GetResults: Getter(?*T),
    });
}

const Statics = Interface(extern struct {
    base: Inspectable,
    RequestAsync: Getter(?*Operation(Manager)),
});
const Manager = Interface(extern struct {
    base: Inspectable,
    GetCurrentSession: usize,
    GetSessions: Getter(?*Sessions),
});
const Sessions = Interface(extern struct {
    base: Inspectable,
    GetAt: *const fn (*anyopaque, u32, *?*Session) callconv(.winapi) i32,
    Size: Getter(u32),
});
const Session = Interface(extern struct {
    base: Inspectable,
    SourceAppUserModelId: Getter(HString),
    TryGetMediaPropertiesAsync: Getter(?*Operation(Properties)),
    GetTimelineProperties: Getter(?*Timeline),
    GetPlaybackInfo: Getter(?*PlaybackInfo),
});
const Status = enum(i32) { playing = 4, paused = 5, _ };
const MediaType = enum(i32) { unknown = 0, music = 1, video = 2, image = 3, _ };
const PlaybackInfo = Interface(extern struct {
    base: Inspectable,
    Controls: usize,
    PlaybackStatus: Getter(Status),
    PlaybackType: Getter(?*PlaybackType),
});
const PlaybackType = Interface(extern struct {
    base: Inspectable,
    Value: Getter(MediaType),
});
const Timeline = Interface(extern struct {
    base: Inspectable,
    StartTime: Getter(i64),
    EndTime: Getter(i64),
});
const Properties = Interface(extern struct {
    base: Inspectable,
    Title: Getter(HString),
    Subtitle: Getter(HString),
    AlbumArtist: Getter(HString),
    Artist: Getter(HString),
    AlbumTitle: Getter(HString),
    TrackNumber: usize,
    Genres: Getter(?*Genres),
    AlbumTrackCount: usize,
    PlaybackType: Getter(?*PlaybackType),
});
const Genres = Interface(extern struct {
    base: Inspectable,
    GetAt: *const fn (*anyopaque, u32, *HString) callconv(.winapi) i32,
    Size: Getter(u32),
});

extern "kernel32" fn LoadLibraryExW([*:0]const u16, ?std.os.windows.HANDLE, u32) callconv(.winapi) ?Module;
extern "kernel32" fn GetProcAddress(Module, [*:0]const u8) callconv(.winapi) ?std.os.windows.FARPROC;
extern "kernel32" fn FreeLibrary(Module) callconv(.winapi) i32;

test "GSMTC duration uses the timeline span and omits invalid or subsecond ranges" {
    comptime {
        if (seconds(3_000_000, 22_000_000) != 1) @compileError("nonzero start or fractional second");
        if (seconds(1, 10_000_000) != null) @compileError("subsecond duration");
        if (seconds(10_000_000, 0) != null) @compileError("backwards timeline");
        if (seconds(std.math.minInt(i64), std.math.maxInt(i64)) != null) @compileError("overflowing timeline");
    }
}

test "GSMTC preserves supplementary characters and limits UTF-8 bytes, not UTF-16 units" {
    var buffer: TextBuffer = undefined;
    try std.testing.expectEqualStrings("曲𠀀", decode(&buffer, wide("曲𠀀")));
    try std.testing.expectEqualStrings("", decode(&buffer, &.{0xd800}));
    const too_large: [types.max_field / 3 + 1]u16 = @splat(0x66f2);
    try std.testing.expectEqualStrings("", decode(&buffer, &too_large));
}
