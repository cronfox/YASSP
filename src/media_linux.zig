//! Read-only MPRIS 2 client. The worker owns a private session-bus connection.
//! Queue GetAll for every player before waiting: a suspended player must not
//! consume the time available to the others, or multiply the shutdown delay.
const std = @import("std");
const media = @import("media_types.zig");
const Track = media.Track;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Z = [*:0]const u8;
const Bus = opaque {};
const Message = opaque {};
const player_prefix = "org.mpris.MediaPlayer2.";

const Deadline = struct {
    io: std.Io,
    end: std.Io.Clock.Timestamp,

    fn remaining(self: *const Deadline) u64 {
        return @intCast(@max(0, self.end.durationFromNow(self.io).raw.toMicroseconds()));
    }
};

// sd-bus public ABI (LIBSYSTEMD_221). No headers or target-specific import
// libraries needed when cross-compiling; absent at runtime means no monitor.
const Api = struct {
    open_user: *const fn (**Bus) callconv(.c) c_int,
    close: *const fn (*Bus) callconv(.c) void,
    unref: *const fn (*Bus) callconv(.c) ?*Bus,
    send: *const fn (*Bus, *Message, *u64) callconv(.c) c_int,
    process: *const fn (*Bus, *?*Message) callconv(.c) c_int,
    wait: *const fn (*Bus, u64) callconv(.c) c_int,
    message_new_method_call: *const fn (*Bus, **Message, Z, Z, Z, Z) callconv(.c) c_int,
    message_set_auto_start: *const fn (*Message, c_int) callconv(.c) c_int,
    message_append_basic: *const fn (*Message, u8, *const anyopaque) callconv(.c) c_int,
    message_unref: *const fn (*Message) callconv(.c) ?*Message,
    message_get_reply_cookie: *const fn (*Message, *u64) callconv(.c) c_int,
    message_is_method_error: *const fn (*Message, ?Z) callconv(.c) c_int,
    message_enter_container: *const fn (*Message, u8, Z) callconv(.c) c_int,
    message_exit_container: *const fn (*Message) callconv(.c) c_int,
    message_peek_type: *const fn (*Message, *u8, *Z) callconv(.c) c_int,
    message_read_basic: *const fn (*Message, u8, *anyopaque) callconv(.c) c_int,
    message_skip: *const fn (*Message, Z) callconv(.c) c_int,

    fn load(lib: *std.DynLib) !Api {
        var api: Api = undefined;
        inline for (comptime std.meta.fieldNames(Api)) |name| {
            @field(api, name) = lib.lookup(@FieldType(Api, name), "sd_bus_" ++ name) orelse return error.MissingLibrarySymbol;
        }
        return api;
    }
};

pub const Source = struct {
    io: std.Io,
    lib: std.DynLib,
    api: Api,
    bus: ?*Bus = null,

    pub fn init(io: std.Io) !Source {
        var lib = try std.DynLib.open("libsystemd.so.0");
        errdefer lib.close();
        const api = try Api.load(&lib);
        return .{ .io = io, .lib = lib, .api = api };
    }

    pub fn deinit(self: *Source) void {
        self.disconnect();
        self.lib.close();
    }

    fn disconnect(self: *Source) void {
        if (self.bus) |bus| {
            // Do not flush: unsent requests are useless after the deadline.
            self.api.close(bus);
            _ = self.api.unref(bus);
            self.bus = null;
        }
    }

    fn connect(self: *Source) !void {
        // Never follow a TCP or unixexec transport, including fallback addresses.
        if (std.c.getenv("DBUS_SESSION_BUS_ADDRESS")) |address| {
            var transports = std.mem.tokenizeScalar(u8, std.mem.span(address), ';');
            while (transports.next()) |transport| {
                if (!std.mem.startsWith(u8, transport, "unix:")) return error.NoSessionBus;
            }
        }
        var bus: *Bus = undefined;
        if (self.api.open_user(&bus) < 0) return error.NoSessionBus;
        self.bus = bus;
    }

    const Pending = struct { cookie: u64, name: Bytes };
    const Reply = struct { index: usize, msg: *Message };

    fn send(self: *Source, dest: Z, path: Z, iface: Z, method: Z, arg: ?Z) !u64 {
        var msg: *Message = undefined;
        if (self.api.message_new_method_call(self.bus.?, &msg, dest, path, iface, method) < 0) return error.BusFailed;
        defer _ = self.api.message_unref(msg);
        if (self.api.message_set_auto_start(msg, 0) < 0) return error.BusFailed;
        if (arg) |s| {
            if (self.api.message_append_basic(msg, 's', s) < 0) return error.BusFailed;
        }
        var cookie: u64 = undefined;
        if (self.api.send(self.bus.?, msg, &cookie) < 0) return error.BusFailed;
        return cookie;
    }

    // Drive authentication and the Hello exchange under the same deadline as
    // the requests. A synchronous sd_bus_call can wait for bus setup first.
    fn receive(self: *Source, pending: []const Pending, deadline: *const Deadline) !?Reply {
        while (deadline.remaining() != 0) {
            var message: ?*Message = null;
            const rc = self.api.process(self.bus.?, &message);
            if (rc < 0) return error.BusFailed;
            if (rc == 0) {
                if (self.api.wait(self.bus.?, deadline.remaining()) < 0) return error.BusFailed;
            } else if (message) |msg| {
                var cookie: u64 = undefined;
                if (self.api.message_get_reply_cookie(msg, &cookie) >= 0) {
                    for (pending, 0..) |request, i| {
                        if (request.cookie == cookie) return .{ .index = i, .msg = msg };
                    }
                }
                _ = self.api.message_unref(msg);
            }
        }
        return null;
    }

    pub fn snapshot(self: *Source, a: Allocator) ![]const Track {
        const deadline: Deadline = .{
            .io = self.io,
            .end = .fromNow(self.io, .{ .clock = .awake, .raw = .fromMilliseconds(200) }),
        };
        if (self.bus == null) try self.connect();
        errdefer self.disconnect();
        const dbus = "org.freedesktop.DBus";
        const cookie = try self.send(dbus, "/org/freedesktop/DBus", dbus, "ListNames", null);
        const names = try self.receive(&.{.{ .cookie = cookie, .name = dbus }}, &deadline) orelse return error.BusTimeout;
        defer _ = self.api.message_unref(names.msg);
        if (self.api.message_is_method_error(names.msg, null) != 0) return error.BusFailed;
        const list: Reader = .{ .api = &self.api, .msg = names.msg, .deadline = &deadline };
        try list.enter('a', "s");
        var pending: [media.max_sessions]Pending = undefined;
        var count: usize = 0;
        while (count < pending.len) {
            const name = try list.nextString('s') orelse break;
            if (!std.mem.startsWith(u8, name, player_prefix) or name.len <= player_prefix.len) continue;
            pending[count] = .{
                .name = name,
                .cookie = try self.send(name.ptr, "/org/mpris/MediaPlayer2", "org.freedesktop.DBus.Properties", "GetAll", player_prefix ++ "Player"),
            };
            count += 1;
        }
        if (count == 0) return &.{};

        const tracks = try a.alloc(Track, count);
        var n: usize = 0;
        while (count != 0) {
            const reply = try self.receive(pending[0..count], &deadline) orelse {
                // Drop outstanding calls rather than accumulating them on the bus.
                self.disconnect();
                for (pending[0..count]) |request| {
                    tracks[n] = .unavailable(try a.dupe(u8, request.name));
                    n += 1;
                }
                break;
            };
            defer _ = self.api.message_unref(reply.msg);
            const name = pending[reply.index].name;
            count -= 1;
            pending[reply.index] = pending[count];
            const properties: Reader = .{ .api = &self.api, .msg = reply.msg, .deadline = &deadline };
            const track = if (self.api.message_is_method_error(reply.msg, null) != 0)
                Track.unavailable(try a.dupe(u8, name))
            else
                properties.readTrack(a, name) catch |err| switch (err) {
                    error.InvalidReply, error.BusTimeout => Track.unavailable(try a.dupe(u8, name)),
                    else => return err,
                };
            tracks[n] = track orelse continue;
            n += 1;
        }
        return tracks[0..n];
    }
};

const Entry = struct {
    key: Bytes,
    signature: [:0]const u8,

    fn is(self: Entry, key: Bytes, signature: Bytes) bool {
        return std.mem.eql(u8, self.key, key) and std.mem.eql(u8, self.signature, signature);
    }
};

const Reader = struct {
    api: *const Api,
    msg: *Message,
    deadline: *const Deadline,

    fn enter(self: Reader, kind: u8, contents: Z) !void {
        if (self.api.message_enter_container(self.msg, kind, contents) <= 0) return error.InvalidReply;
    }

    fn leave(self: Reader) !void {
        if (self.api.message_exit_container(self.msg) < 0) return error.InvalidReply;
    }

    fn nextString(self: Reader, kind: u8) !?[:0]const u8 {
        // ListNames, both dictionaries and every text array all pass here.
        if (self.deadline.remaining() == 0) return error.BusTimeout;
        var value: Z = undefined;
        const rc = self.api.message_read_basic(self.msg, kind, @ptrCast(&value));
        if (rc < 0) return error.InvalidReply;
        return if (rc == 0) null else std.mem.span(value);
    }

    fn string(self: Reader, kind: u8) !Bytes {
        const value = try self.nextString(kind) orelse return error.InvalidReply;
        return if (value.len <= media.max_field) value else "";
    }

    fn nextEntry(self: Reader) !?Entry {
        const rc = self.api.message_enter_container(self.msg, 'e', "sv");
        if (rc < 0) return error.InvalidReply;
        if (rc == 0) return null;
        const key = try self.string('s');
        var kind: u8 = undefined;
        var contents: Z = undefined;
        if (self.api.message_peek_type(self.msg, &kind, &contents) <= 0 or kind != 'v') return error.InvalidReply;
        try self.enter('v', contents);
        return .{ .key = key, .signature = std.mem.span(contents) };
    }

    fn finishEntry(self: Reader) !void {
        try self.leave(); // variant
        try self.leave(); // dictionary entry
    }

    fn skip(self: Reader, entry: Entry) !void {
        if (self.api.message_skip(self.msg, entry.signature.ptr) < 0) return error.InvalidReply;
    }

    fn strings(self: Reader, buffer: *[media.max_field]u8) !Bytes {
        try self.enter('a', "s");
        var used: usize = 0;
        while (try self.nextString('s')) |part| {
            if (part.len == 0) continue;
            const sep: Bytes = if (used == 0) "" else ", ";
            if (sep.len + part.len > buffer.len - used) continue;
            @memcpy(buffer[used..][0..sep.len], sep);
            used += sep.len;
            @memcpy(buffer[used..][0..part.len], part);
            used += part.len;
        }
        try self.leave();
        return buffer[0..used];
    }

    fn readTrack(self: Reader, a: Allocator, source: Bytes) !?Track {
        var track: Track = .{ .source = source, .title = "" };
        var playing: ?bool = null;
        var lists: [3][media.max_field]u8 = undefined;
        try self.enter('a', "{sv}");
        while (try self.nextEntry()) |property| {
            if (property.is("PlaybackStatus", "s")) {
                const status = try self.string('s');
                if (std.mem.eql(u8, status, "Playing")) {
                    playing = true;
                } else if (std.mem.eql(u8, status, "Paused")) {
                    playing = false;
                } else return null;
            } else if (property.is("Metadata", "a{sv}")) {
                try self.enter('a', "{sv}");
                while (try self.nextEntry()) |entry| {
                    if (entry.is("xesam:title", "s")) {
                        track.title = try self.string('s');
                    } else if (entry.is("xesam:album", "s")) {
                        track.album = try self.string('s');
                    } else if (entry.is("xesam:subtitle", "s")) {
                        track.subtitle = try self.string('s');
                    } else if (entry.is("xesam:artist", "as")) {
                        track.artist = try self.strings(&lists[0]);
                    } else if (entry.is("xesam:albumArtist", "as")) {
                        track.albumartist = try self.strings(&lists[1]);
                    } else if (entry.is("xesam:genre", "as")) {
                        track.genre = try self.strings(&lists[2]);
                    } else if (entry.is("mpris:trackid", "o") or entry.is("mpris:trackid", "s")) {
                        track.track_id = try self.string(entry.signature[0]);
                    } else if (entry.is("mpris:length", "x")) {
                        var us: i64 = undefined;
                        if (self.api.message_read_basic(self.msg, 'x', &us) <= 0) return error.InvalidReply;
                        if (us >= 1_000_000) track.duration = @intCast(@divTrunc(us, 1_000_000));
                    } else try self.skip(entry);
                    try self.finishEntry();
                }
                try self.leave();
            } else try self.skip(property);
            try self.finishEntry();
        }
        try self.leave();
        track.playing = playing orelse return null;
        if (track.title.len == 0) return null;
        // All slices above borrow the ListNames/GetAll messages or local buffers.
        inline for (.{ "source", "title", "artist", "album", "albumartist", "subtitle", "genre", "track_id" }) |field| {
            @field(track, field) = try a.dupe(u8, @field(track, field));
        }
        return track;
    }
};
