//! One read-only media worker per data directory. Neither OS calls nor
//! SHIORI calls run under the mailbox lock. Only the latest sample matters.
const std = @import("std");
const t = @import("live_types.zig");
const types = @import("media/types.zig");
const Settings = @import("settings.zig");
const charset = @import("charset.zig");
const Source = switch (@import("builtin").os.tag) {
    .linux => @import("media/linux.zig").Source,
    .windows => @import("media/windows.zig").Source,
    else => void,
};
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;
const Track = types.Track;
const testing = std.testing;

test "playback transitions ignore duplicates, pause and reordering, but not stop, replacement or late opt-in" {
    var history: History = .{};
    const song = Track{ .source = "org.mpris.MediaPlayer2.test", .title = "Test", .track_id = "/a" };
    var other = song;
    other.track_id = "/b";
    const clip = Track{ .source = "org.mpris.MediaPlayer2.firefox.instance123", .title = "Web" };
    const all = Settings{ .music = true, .video = true };
    var paused = song;
    paused.playing = false;
    try testing.expectEqual(0, history.changes(&.{ paused, clip }, .{ .music = true }));
    try testing.expectEqual(1, history.changes(&.{ song, song, clip }, .{ .music = true }));
    try testing.expectEqual(1, history.changes(&.{ clip, song }, all));
    try testing.expectEqual(0, history.changes(&.{ paused, clip }, all));
    try testing.expectEqual(0, history.changes(&.{ clip, song }, all));
    try testing.expectEqual(2, history.changes(&.{ clip, other }, all));
    try testing.expectEqual(0, history.changes(&.{ clip, .unavailable(other.source) }, all));
    try testing.expectEqual(0, history.changes(&.{ other, clip }, all));
    try testing.expectEqual(0, history.changes(&.{ .unavailable(""), clip }, all));
    try testing.expectEqual(0, history.changes(&.{ other, clip }, all));
    history.forget(.video);
    try testing.expectEqual(2, history.changes(&.{ other, clip }, all));
    try testing.expectEqual(0, history.changes(&.{}, all));
    try testing.expectEqual(1, history.changes(&.{other}, all));
}

test "metadata stays in numbered references and browser video never falls back to music" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const ev = try event(a, .{ .source = "Player", .title = "A\r\nID: OnClose", .album = "a\x01b", .duration = 123 });
    try testing.expectEqualStrings("OnMusicPlayEx", ev.id);
    try testing.expectEqualStrings("OnMusicPlay", ev.base.?);
    try testing.expect(!ev.external and ev.confine_reply and !ev.notify);
    try testing.expectEqualStrings("A  ID: OnClose", ev.refs[0].?);
    try testing.expectEqualStrings("", ev.refs[1].?);
    try testing.expectEqualStrings("album\x01a b", ev.refs[2].?);
    try testing.expectEqualStrings("source\x01Player", ev.refs[3].?);
    try testing.expectEqualStrings("duration\x01123", ev.refs[4].?);
    const clip = try event(a, .{ .source = "Microsoft.MicrosoftEdge_8wekyb3d8bbwe!MicrosoftEdge", .title = "Page" });
    try testing.expectEqualStrings("OnVideoPlayEx", clip.id);
    try testing.expect(clip.base == null);
}

test "an unrepresentable optional field does not block a legacy player's title or leave a reference gap" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const song = try event(a, .{ .source = "Player", .title = "Test", .album = "𠀀", .genre = "A" });
    const local = try forRecipient(a, song, "Shift_JIS");
    try testing.expect(local.confine_reply and !local.external);
    try testing.expectEqual(4, local.refs.len);
    try testing.expectEqualStrings("source\x01Player", local.refs[2].?);
    try testing.expectEqualStrings("genre\x01A", local.refs[3].?);
    try testing.expectEqualStrings("album\x01𠀀", song.refs[2].?);
}

fn video(track: Track) bool {
    if (track.video) return true;
    // MPRIS has no media type. Browsers also report music as video in SSP.
    for ([_]Bytes{ "firefox", "chromium", "chrome", "msedge", "microsoftedge", "brave", "vivaldi", "opera", "waterfox", "librewolf" }) |name| {
        if (std.ascii.findIgnoreCase(track.source, name) != null) return true;
    }
    return false;
}

fn key(track: Track) u64 {
    var h = std.hash.Wyhash.init(@intFromBool(track.video));
    for ([_]Bytes{ track.source, track.track_id, track.title, track.artist }) |s| {
        h.update(std.mem.asBytes(&s.len));
        h.update(s);
    }
    return h.final();
}

/// Each Ghost gets its own initial notification. Keep fingerprints rather
/// than private titles across samples. A stopped session leaves the set.
pub const History = struct {
    const Entry = struct { id: u64, source: u64, category: Settings.Key };
    entries: [types.max_sessions]Entry = undefined,
    count: usize = 0,

    fn has(self: *const History, id: u64) bool {
        for (self.entries[0..self.count]) |e| if (e.id == id) return true;
        return false;
    }

    pub fn forget(self: *History, category: Settings.Key) void {
        var kept: usize = 0;
        for (self.entries[0..self.count]) |e| {
            if (e.category == category) continue;
            self.entries[kept] = e;
            kept += 1;
        }
        self.count = kept;
    }

    pub fn changes(self: *History, tracks: []const Track, settings: Settings) u16 {
        var next: History = .{};
        var changed: u16 = 0;
        for (tracks, 0..) |track, i| {
            const playing = track.playing orelse continue;
            const clip = video(track);
            if (track.title.len == 0 or !(if (clip) settings.video else settings.music)) continue;
            const id = key(track);
            if (next.has(id)) continue;
            if (!self.has(id)) {
                if (!playing) continue;
                changed |= @as(u16, 1) << @intCast(i);
            }
            next.entries[next.count] = .{ .id = id, .source = std.hash.Wyhash.hash(0, track.source), .category = if (clip) .video else .music };
            next.count += 1;
        }
        // Preserve unresolved players only. Successful observations above
        // have priority, including when a GSMTC session vanished mid-read.
        for (tracks) |track| {
            if (track.playing != null) continue;
            const source = std.hash.Wyhash.hash(0, track.source);
            for (self.entries[0..self.count]) |e| {
                if (next.count == next.entries.len) break;
                if (track.source.len != 0 and e.source != source) continue;
                if (next.has(e.id)) continue;
                next.entries[next.count] = e;
                next.count += 1;
            }
        }
        self.* = next;
        return changed;
    }
};

fn field(a: Allocator, raw: Bytes) !Bytes {
    if (raw.len > types.max_field or !std.unicode.utf8ValidateSlice(raw)) return error.InvalidMediaField;
    for (raw) |c| if (std.ascii.isControl(c)) {
        const copy = try a.dupe(u8, raw);
        for (copy) |*byte| {
            if (std.ascii.isControl(byte.*)) byte.* = ' ';
        }
        return copy;
    };
    return raw;
}

pub fn event(a: Allocator, track: Track) !t.Event {
    const ext = .{ "album", "albumartist", "subtitle", "source", "duration", "genre" };
    const refs = try a.alloc(?Bytes, 2 + ext.len);
    refs[0] = try field(a, track.title);
    refs[1] = try field(a, track.artist);
    var n: usize = 2;
    inline for (ext) |name| {
        if (comptime std.mem.eql(u8, name, "duration")) {
            if (track.duration) |seconds| {
                refs[n] = try a.print("duration\x01{d}", .{seconds});
                n += 1;
            }
        } else {
            const value = @field(track, name);
            if (value.len != 0) {
                refs[n] = try std.mem.concat(a, u8, &.{ name ++ "\x01", try field(a, value) });
                n += 1;
            }
        }
    }
    const clip = video(track);
    return .{ .id = if (clip) "OnVideoPlayEx" else "OnMusicPlayEx", .base = if (clip) null else "OnMusicPlay", .refs = refs[0..n], .confine_reply = true };
}

/// The title and artist are mandatory. Drop only optional key/value pairs
/// outside the recipient's charset, without retrying a delivered request.
pub fn forRecipient(a: Allocator, ev: t.Event, label: Bytes) !t.Event {
    if (std.ascii.eqlIgnoreCase(label, "UTF-8")) return ev;
    var refs: ?[]?Bytes = null;
    var n: usize = 2;
    for (ev.refs[2..]) |value| {
        charset.check(value.?, label) catch |err| switch (err) {
            error.UnrepresentableCharacter => {
                if (refs == null) refs = try a.dupe(?Bytes, ev.refs);
                continue;
            },
            else => return err,
        };
        if (refs) |list| list[n] = value;
        n += 1;
    }
    var result = ev;
    if (refs) |list| result.refs = list[0..n];
    return result;
}

const Sample = struct {
    arena: std.heap.ArenaAllocator,
    tracks: []const Track = &.{},

    pub fn deinit(self: *Sample) void {
        self.arena.deinit();
    }
};

pub const Monitor = struct {
    stop: Io.Event = .unset,
    thread: ?std.Thread = null,
    mutex: Io.Mutex = .init,
    pending: ?Sample = null,

    pub fn configure(self: *Monitor, io: Io, gpa: Allocator, settings: Settings) !void {
        if (!settings.music and !settings.video) return self.close(io);
        if (self.thread == null and Source != void) {
            self.stop.reset();
            self.thread = try std.Thread.spawn(.{}, run, .{ self, io, gpa });
        }
    }

    pub fn close(self: *Monitor, io: Io) void {
        const thread = self.thread orelse return;
        self.stop.set(io);
        thread.join();
        self.thread = null;
        if (self.pending) |*sample| sample.deinit();
        self.pending = null;
    }

    pub fn take(self: *Monitor, io: Io) ?Sample {
        if (self.thread == null) return null;
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const result = self.pending;
        self.pending = null;
        return result;
    }

    fn run(self: *Monitor, io: Io, gpa: Allocator) void {
        var source = while (!self.stop.isSet()) {
            break Source.init(io) catch |err| {
                if (@as(anyerror, err) != error.Timeout) {
                    std.log.warn("media source unavailable: {t}", .{err});
                    return;
                }
                // WinRT can be slow to start at login. Retry only a timed-out
                // activation, never a missing API or denied permission.
                self.stop.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(5) } }) catch {};
                continue;
            };
        } else return;
        defer source.deinit();
        while (!self.stop.isSet()) {
            var sample = Sample{ .arena = .init(gpa) };
            if (source.snapshot(sample.arena.allocator())) |tracks| {
                sample.tracks = tracks[0..@min(tracks.len, types.max_sessions)];
                self.mutex.lockUncancelable(io);
                var old = self.pending;
                self.pending = sample;
                self.mutex.unlock(io);
                if (old) |*previous| previous.deinit();
            } else |_| sample.deinit();
            self.stop.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(800) } }) catch {};
        }
    }
};
