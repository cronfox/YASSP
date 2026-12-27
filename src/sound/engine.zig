//! Resident-local effects. Package decoding, output and optional CD playback
//! each own their devices on a worker. None holds the lock across I/O.
const std = @import("std");
const pcm = @import("clip.zig");
const Assets = @import("../balloon/inline/assets.zig");
const sakura = @import("../sakura.zig");
const Event = @import("../live_types.zig").Event;
const platform = if (@import("builtin").os.tag == .windows) @import("windows.zig") else @import("linux.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const eql = std.mem.eql;
pub const capacity = 8;
// Once a full batch awaits dispatch, reserve the other batch for every
// existing track to finish, even during a synchronous SHIORI request.
pub const max_events = 2 * capacity;
const Paths = struct { master: Bytes, root: Bytes };
const Context = struct {
    io: Io,
    gpa: Allocator,
    wake: *Io.Event,
    paths: Paths,
    depth: u8 = 0,
    confidential: bool = false,
};

fn load(io: Io, a: Allocator, paths: Paths, name: Bytes, legacy: bool) !pcm.Clip {
    var base = if (legacy) paths.root else paths.master;
    var relative = name;
    if (std.fs.path.isAbsolute(name)) {
        // Absolute paths are acceptable only within the enrolled package.
        // Strip a complete path component; never open the absolute input.
        base = paths.root;
        if (base.len == 0 or name.len <= base.len or !std.fs.path.isSep(name[base.len]) or
            !eql(u8, name[0..base.len], base)) return error.UnsafePath;
        relative = name[base.len + 1 ..];
    }
    if (base.len == 0) return error.UnsafePath;
    var assets = try Assets.open(io, base);
    defer assets.close();
    const data = try assets.readSound(a, relative);
    defer a.free(data);
    if (std.ascii.endsWithIgnoreCase(name, ".wav") or std.ascii.endsWithIgnoreCase(name, ".wave"))
        return pcm.wave(a, data);
    if (legacy) return error.UnsafePath;
    // Both adapters consume only a selected audio stream (--sound-only);
    // never delegate a playlist, URL, or file probe to the platform.
    const container: pcm.Container = if (std.mem.startsWith(u8, data, "ID3") or (data.len >= 2 and data[0] == 0xff and data[1] & 0xe0 == 0xe0))
        .mp3
    else if (std.mem.startsWith(u8, data, "\x30\x26\xb2\x75\x8e\x66\xcf\x11\xa6\xd9\x00\xaa\x00\x62\xce\x6c"))
        .asf
    else if (data.len >= 12 and eql(u8, data[4..8], "ftyp"))
        .mp4
    else
        return error.InvalidAudio;
    return platform.decode(io, a, data, container);
}

const Result = union(enum) { end, close, missing, failure: anyerror };
const Completion = struct { event: Event, depth: u8 };
const Notification = struct { result: Result, name: Bytes, depth: u8, confidential: bool };
const Track = struct {
    id: u64,
    asset: u64,
    name: Bytes,
    legacy: bool,
    depth: u8,
    confidential: bool,
    playing: bool,
    loop: bool,
    options: pcm.Options = .{},
    paused: bool = false,
    cursor: u64 = 0,
    seek_to: u16 = 0,
    clip: ?pcm.Clip = null,
    final_frame: ?u64 = null,
    // A load during playback reserves this same clip for the next play.
    preload: ?struct { name: Bytes, options: pcm.Options = .{} } = null,

    fn release(self: Track, a: Allocator) void {
        a.free(self.name);
        if (self.preload) |next| a.free(next.name);
        if (self.clip) |clip| a.free(clip.frames);
    }

    fn active(self: Track) bool {
        return self.playing and !self.paused and self.clip != null;
    }
};

pub fn failureEvent(a: Allocator, name: Bytes, err: anyerror, confidential: bool) !Event {
    const code: Bytes = switch (err) {
        error.UnsafePath, error.FileTooBig => "1",
        error.OutputUnavailable, error.DeviceFailure => "3",
        error.SoundLimit => "4",
        else => "2",
    };
    return .{
        .id = "OnSoundError",
        .refs = try a.dupe(?Bytes, &.{ "play", code, try a.dupe(u8, name), @errorName(err) }),
        .confidential = confidential,
    };
}

pub const View = struct { id: u64, position: u16 };
pub const Engine = struct {
    mutex: Io.Mutex = .init,
    decode_wake: Io.Event = .unset,
    mix_wake: Io.Event = .unset,
    stopping: Io.Event = .unset,
    decoder: ?std.Thread = null,
    output: ?std.Thread = null,
    disc_worker: ?std.Thread = null,
    disc_wake: Io.Event = .unset,
    disc_allowed: bool = false,
    disc_track: u8 = 0,
    disc_id: u64 = 0,
    serial: u64 = 0,
    tracks: [capacity]?Track = @splat(null),
    allocator: Allocator = undefined,
    events: [max_events]Notification = undefined,
    first: usize = 0,
    queued_events: usize = 0,
    visible: std.atomic.Value(bool) = .init(false),

    pub fn deinit(self: *Engine, io: Io, a: Allocator) void {
        self.stopping.set(io);
        self.decode_wake.set(io);
        self.mix_wake.set(io);
        self.disc_wake.set(io);
        if (self.disc_worker) |thread| thread.join();
        if (self.decoder) |thread| thread.join();
        if (self.output) |thread| thread.join();
        for (self.tracks) |item| if (item) |track| track.release(a);
        while (self.pop()) |event| a.free(event.name);
    }

    // Called under the same lock as stop, replay and window gestures. Transfer
    // only the name and event metadata; don't keep the whole PCM clip queued.
    fn finish(self: *Engine, io: Io, wake: *Io.Event, item: *?Track, result: Result) void {
        var track = item.*.?;
        item.* = null;
        defer self.updateVisible();
        defer wake.set(io);
        if (result == .missing) return track.release(self.allocator);
        std.debug.assert(self.queued_events < self.events.len);
        self.events[(self.first + self.queued_events) % self.events.len] = .{
            .name = track.name,
            .depth = track.depth,
            .confidential = track.confidential,
            .result = result,
        };
        self.queued_events += 1;
        if (result == .end and track.preload != null) {
            const next = track.preload.?;
            track.name = next.name;
            track.options = next.options;
            track.preload = null;
            track.playing = false;
            track.final_frame = null;
            item.* = track;
        } else {
            track.name = "";
            track.release(self.allocator);
        }
    }

    fn pop(self: *Engine) ?Notification {
        if (self.queued_events == 0) return null;
        const event = self.events[self.first];
        self.first = (self.first + 1) % self.events.len;
        self.queued_events -= 1;
        return event;
    }

    fn updateVisible(self: *Engine) void {
        for (self.tracks) |item| {
            const t = item orelse continue;
            if (t.options.window and t.playing and !t.confidential)
                return self.visible.store(true, .release);
        }
        self.visible.store(false, .release);
    }

    pub fn windows(self: *Engine, io: Io) [capacity]?View {
        var views: [capacity]?View = @splat(null);
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (self.tracks, &views) |item, *view| {
            const t = item orelse continue;
            if (!t.options.window or !t.playing or t.confidential) continue;
            view.* = .{ .id = t.id, .position = if (t.clip) |clip| @intCast(@min(1000, t.cursor * 1000 / clip.duration())) else t.seek_to };
        }
        return views;
    }

    pub fn seek(self: *Engine, io: Io, id: u64, position: u16) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (&self.tracks) |*item| {
            const t = if (item.*) |*entry| entry else continue;
            if (t.id != id or !t.playing) continue;
            t.seek_to = @min(999, position);
            if (t.clip) |clip| t.cursor = clip.duration() * t.seek_to / 1000;
            t.final_frame = null;
            self.mix_wake.set(io);
        }
    }

    pub fn dismiss(self: *Engine, io: Io, id: u64, wake: *Io.Event) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        for (&self.tracks) |*item| {
            const t = if (item.*) |*entry| entry else continue;
            if (t.id != id or !t.playing) continue;
            self.finish(io, wake, item, .close);
            self.mix_wake.set(io);
        }
    }

    /// Discard the previous talk's backlog before OnClose can start a new
    /// program. Ordinary stop preserves completions that already occurred.
    pub fn beginShutdown(self: *Engine, io: Io, a: Allocator) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.stopLocked(io, a);
        while (self.pop()) |event| a.free(event.name);
    }

    pub fn stop(self: *Engine, io: Io, a: Allocator) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.stopLocked(io, a);
    }

    fn stopLocked(self: *Engine, io: Io, a: Allocator) void {
        self.stopDiscLocked(io);
        for (&self.tracks) |*item| if (item.*) |t| {
            t.release(a);
            item.* = null;
        };
        self.updateVisible();
        self.mix_wake.set(io);
    }

    pub fn allowDisc(self: *Engine, io: Io, allowed: bool) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.disc_allowed = allowed;
        if (!allowed) self.stopDiscLocked(io);
    }

    fn stopDiscLocked(self: *Engine, io: Io) void {
        if (self.disc_track == 0) return;
        self.disc_track = 0;
        self.disc_wake.set(io);
    }

    fn discWorker(self: *Engine, io: Io) void {
        self.drive(io, platform.Disc);
    }

    // A request reserves the drive even while the tray is opening. Stop
    // releases that reservation synchronously, but only this worker closes
    // the device, before touching a replacement (even the same track).
    fn drive(self: *Engine, io: Io, provider: anytype) void {
        while (true) {
            self.mutex.lockUncancelable(io);
            self.disc_wake.reset();
            const number = self.disc_track;
            const id = self.disc_id;
            self.mutex.unlock(io);
            if (self.stopping.isSet()) return;
            if (number == 0) {
                self.disc_wake.waitUncancelable(io);
                continue;
            }
            self.playDisc(io, provider, number, id);
        }
    }

    fn playDisc(self: *Engine, io: Io, provider: anytype, number: u8, id: u64) void {
        defer {
            self.mutex.lockUncancelable(io);
            if (self.disc_id == id) self.disc_track = 0;
            self.mutex.unlock(io);
        }
        var device = provider.open(number) catch return;
        defer device.close();
        if (self.disc_wake.isSet() or !device.play()) return;
        while (!self.disc_wake.isSet() and device.playing()) {
            self.disc_wake.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(50) } }) catch {};
        }
    }

    pub fn waiting(self: *Engine, io: Io, serial: u64) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.pending(serial);
    }

    fn pending(self: *Engine, serial: u64) bool {
        for (&self.tracks) |*item| if (item.*) |*t| {
            if (t.id <= serial and t.playing and !t.loop) return true;
        };
        return false;
    }

    /// Only trusted script and ValueNotify reach this boundary. A wait is a
    /// snapshot: a later independent play cannot prolong this program's wait.
    pub fn command(self: *Engine, ctx: Context, token: *const sakura.Token) !?u64 {
        const bang = eql(u8, token.name, "!");
        const args = token.args;
        if (bang and args.len < 2) return null;
        const cmd = if (bang) args[1] else if (eql(u8, token.name, "_V")) "wait" else "play";
        const index: usize = if (bang) 2 else 0;
        const name = if (index < args.len) args[index] else "";
        if (name.len > 4096 or std.mem.findAny(u8, name, "\x00\r\n") != null) return null;
        self.mutex.lockUncancelable(ctx.io);
        defer self.mutex.unlock(ctx.io);
        if (eql(u8, cmd, "wait")) return if (self.pending(self.serial)) self.serial else null;
        if (eql(u8, cmd, "cdplay")) {
            if (!self.disc_allowed or self.disc_track != 0 or args.len != 3) return null;
            if (std.mem.findNone(u8, name, "0123456789") != null) return null;
            const number = std.fmt.parseUnsigned(u8, name, 10) catch return null;
            if (number == 0 or number > 99) return null;
            if (self.disc_worker == null)
                self.disc_worker = std.Thread.spawn(.{}, discWorker, .{ self, ctx.io }) catch return null;
            self.disc_id +%= 1;
            self.disc_track = number;
            self.disc_wake.set(ctx.io);
            return null;
        }
        if (name.len == 0 and eql(u8, cmd, "stop")) {
            self.stopLocked(ctx.io, ctx.gpa);
            return null;
        }
        const loop = eql(u8, cmd, "loop");
        const preload = eql(u8, cmd, "load");
        const start = loop or preload or eql(u8, cmd, "play");
        const legacy = eql(u8, token.name, "8");
        if (start and name.len == 0) return null;
        var slot: ?*?Track = null;
        defer self.updateVisible();
        defer self.mix_wake.set(ctx.io);
        for (&self.tracks) |*item| {
            const t = if (item.*) |*entry| entry else {
                if (slot == null) slot = item;
                continue;
            };
            if (name.len != 0 and !std.ascii.eqlIgnoreCase(t.name, name)) continue;
            if (start) {
                if (legacy != t.legacy) continue;
                if (preload and t.playing) {
                    if (t.preload == null) t.preload = .{ .name = try ctx.gpa.dupe(u8, name) };
                    if (args.len > 3) t.preload.?.options.apply(args[3..]);
                    return null;
                }
                slot = item;
                break;
            }
            if (eql(u8, cmd, "stop")) {
                t.release(ctx.gpa);
                item.* = null;
            } else if (eql(u8, cmd, "pause") or eql(u8, cmd, "resume")) {
                if (t.playing) t.paused = eql(u8, cmd, "pause");
            } else if (eql(u8, cmd, "option") and name.len != 0) {
                t.options.apply(args[3..]);
            }
        }
        if (!start) return null;
        const dst = slot orelse return error.SoundLimit;
        if (self.queued_events >= capacity) return error.SoundLimit;
        if (self.decoder == null) {
            self.allocator = ctx.gpa;
            self.decoder = try std.Thread.spawn(.{}, decodeWorker, .{ self, ctx });
        }
        if (!preload and self.output == null) self.output = try std.Thread.spawn(.{}, outputWorker, .{ self, ctx });
        self.serial += 1;
        var track: Track = .{
            .name = try ctx.gpa.dupe(u8, name),
            .id = self.serial,
            .asset = self.serial,
            .playing = !preload,
            .loop = loop,
            .legacy = legacy,
            .confidential = ctx.confidential,
            .depth = ctx.depth,
        };
        if (dst.*) |old| {
            ctx.gpa.free(old.name);
            track.clip = old.clip;
            track.asset = old.asset;
            if (old.preload) |next| {
                ctx.gpa.free(next.name);
                track.options = next.options;
            } else track.options = old.options;
        }
        if (args.len > 3) track.options.apply(args[3..]);
        dst.* = track;
        if (track.clip == null) self.decode_wake.set(ctx.io);
        return null;
    }

    /// Detach event data before dispatch: SHIORI may synchronously issue
    /// another command or replace the program from which the name originated.
    pub fn take(self: *Engine, io: Io, gpa: Allocator, a: Allocator) !?Completion {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const note = self.pop() orelse return null;
        defer gpa.free(note.name);
        const event: Event = if (note.result == .failure)
            try failureEvent(a, note.name, note.result.failure, note.confidential)
        else
            .{
                .id = "OnSoundStop",
                .refs = try a.dupe(?Bytes, &.{ try a.dupe(u8, note.name), if (note.result == .end) "end" else "close" }),
                .confidential = note.confidential,
            };
        return .{ .event = event, .depth = note.depth };
    }

    fn decodeWorker(self: *Engine, ctx: Context) void {
        var buffer: [4096]u8 = undefined;
        while (!self.stopping.isSet()) {
            self.decode_wake.reset();
            if (self.stopping.isSet()) return;
            self.mutex.lockUncancelable(ctx.io);
            const request = for (self.tracks) |item| {
                const t = item orelse continue;
                if (t.clip != null) continue;
                @memcpy(buffer[0..t.name.len], t.name);
                break t;
            } else {
                self.mutex.unlock(ctx.io);
                self.decode_wake.waitUncancelable(ctx.io);
                continue;
            };
            self.mutex.unlock(ctx.io);
            const decoded = load(ctx.io, ctx.gpa, ctx.paths, buffer[0..request.name.len], request.legacy);
            self.mutex.lockUncancelable(ctx.io);
            defer self.mutex.unlock(ctx.io);
            for (&self.tracks) |*item| {
                const t = if (item.*) |*entry| entry else continue;
                if (t.asset != request.asset) continue;
                if (decoded) |clip| {
                    t.clip = clip;
                    t.cursor = clip.duration() * t.seek_to / 1000;
                    if (t.playing) self.mix_wake.set(ctx.io);
                } else |err| self.finish(ctx.io, ctx.wake, item, if (err == error.FileNotFound) .missing else .{ .failure = err });
                break;
            } else if (decoded) |clip| ctx.gpa.free(clip.frames) else |_| {}
        }
    }

    fn outputWorker(self: *Engine, ctx: Context) void {
        while (!self.stopping.isSet()) {
            self.mix_wake.reset();
            if (self.stopping.isSet()) return;
            self.mutex.lockUncancelable(ctx.io);
            const active = for (self.tracks) |item| {
                if (item) |t| if (t.active()) break true;
            } else false;
            self.mutex.unlock(ctx.io);
            if (!active) {
                self.mix_wake.waitUncancelable(ctx.io);
                continue;
            }
            self.stream(ctx) catch |err| {
                self.mutex.lockUncancelable(ctx.io);
                defer self.mutex.unlock(ctx.io);
                for (&self.tracks) |*item| if (item.*) |*t| {
                    if (t.active()) self.finish(ctx.io, ctx.wake, item, .{ .failure = err });
                };
            };
        }
    }

    fn stream(self: *Engine, ctx: Context) !void {
        var device = try platform.Output.open();
        defer device.close();
        var submitted: u64 = 0;
        var last_heard: u64 = 0;
        var progress = Io.Clock.awake.now(ctx.io).toMilliseconds();
        while (!self.stopping.isSet()) {
            self.mix_wake.reset();
            const queued = try device.queued();
            const heard = submitted -| queued;
            const now = Io.Clock.awake.now(ctx.io).toMilliseconds();
            if (heard > last_heard) {
                last_heard = heard;
                progress = now;
            } else if (now - progress > 2000) return error.DeviceFailure;
            var mix: [pcm.block][2]i32 = @splat(@splat(0));
            var writing = false;
            var draining = false;
            {
                self.mutex.lockUncancelable(ctx.io);
                defer self.mutex.unlock(ctx.io);
                for (&self.tracks) |*item| {
                    const t = if (item.*) |*entry| entry else continue;
                    if (t.final_frame) |end| {
                        if (end <= heard) self.finish(ctx.io, ctx.wake, item, .end) else draining = true;
                    } else if (t.active()) {
                        if (queued > pcm.block) {
                            draining = true;
                            continue;
                        }
                        writing = true;
                        if (t.clip.?.mix(&mix, &t.cursor, t.options, t.loop)) t.final_frame = submitted + pcm.block;
                    }
                }
            }
            if (writing) {
                var out: [pcm.block]pcm.Frame = undefined;
                for (&out, mix) |*pair, level| {
                    inline for (0..2) |ch| pair[ch] = std.math.lossyCast(i16, level[ch]);
                }
                try device.write(ctx.io, &out);
                submitted += pcm.block;
            } else if (!draining) return;
            // A configured null PCM consumes every write immediately.
            if (!writing or (submitted > pcm.block and queued == 0))
                self.mix_wake.waitTimeout(ctx.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(if (writing) 10 else 3) } }) catch {};
        }
    }
};

test {
    _ = @import("windows.zig");
}

test "audio CD ignores overlapping play and both waits, stops the device and accepts immediate replay" {
    const Drive = struct {
        started: Io.Event = .unset,
        stopped: Io.Event = .unset,
        track: u8 = 0,

        fn run(self: *@This(), engine: *Engine) void {
            engine.drive(std.testing.io, self);
        }

        fn open(self: *@This(), number: u8) !*@This() {
            self.track = number;
            return self;
        }

        fn play(self: *@This()) bool {
            self.started.set(std.testing.io);
            return true;
        }

        fn playing(_: *@This()) bool {
            return true;
        }

        fn close(self: *@This()) void {
            self.stopped.set(std.testing.io);
        }
    };
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var wake: Io.Event = .unset;
    const ctx: Context = .{ .io = io, .gpa = gpa, .paths = .{ .master = "", .root = "" }, .wake = &wake };
    var device: Drive = .{};
    var engine: Engine = .{};
    defer engine.deinit(io, gpa);
    engine.allowDisc(io, true);
    engine.disc_worker = try std.Thread.spawn(.{}, Drive.run, .{ &device, &engine });
    const timeout: Io.Timeout = .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } };
    var token: sakura.Token = .{ .offset = 0, .raw = "", .kind = .command, .name = "!", .args = &.{ "sound", "cdplay", "03" } };
    try std.testing.expect(try engine.command(ctx, &token) == null);
    try device.started.waitTimeout(io, timeout);
    try std.testing.expectEqual(3, device.track);
    device.started.reset();

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    for (try sakura.parse(arena.allocator(), "\\![sound,cdplay,9]\\![sound,stop,3]\\_V\\![sound,wait]")) |cmd| {
        try std.testing.expect(try engine.command(ctx, &cmd) == null);
    }
    try std.testing.expect(!device.stopped.isSet());
    try std.testing.expectEqual(1, engine.disc_id);
    token.args = &.{ "sound", "stop" };
    _ = try engine.command(ctx, &token);
    token.args = &.{ "sound", "cdplay", "99" };
    _ = try engine.command(ctx, &token);
    try device.started.waitTimeout(io, timeout);
    try std.testing.expect(device.stopped.isSet());
    try std.testing.expectEqual(99, device.track);
    device.stopped.reset();
    engine.allowDisc(io, false);
    try device.stopped.waitTimeout(io, timeout);
    engine.allowDisc(io, true);
    for ([_]bool{ false, true }) |shutdown| {
        device.started.reset();
        device.stopped.reset();
        _ = try engine.command(ctx, &token);
        try device.started.waitTimeout(io, timeout);
        if (shutdown) engine.beginShutdown(io, gpa) else engine.stop(io, gpa);
        try device.stopped.waitTimeout(io, timeout);
    }
    try std.testing.expect(try engine.take(io, gpa, arena.allocator()) == null);
}

test "audio CD empty tray and natural end release the reservation without events or retries" {
    const Drive = struct {
        present: bool = false,
        closed: bool = false,

        fn open(self: *@This(), _: u8) !*@This() {
            if (!self.present) return error.NoTrack;
            return self;
        }

        fn play(_: *@This()) bool {
            return true;
        }

        fn playing(_: *@This()) bool {
            return false;
        }

        fn close(self: *@This()) void {
            self.closed = true;
        }
    };
    const io = std.testing.io;
    const gpa = std.testing.allocator;
    var engine: Engine = .{};
    defer engine.deinit(io, gpa);
    var drive: Drive = .{};
    for ([_]bool{ false, true }) |present| {
        drive.present = present;
        engine.disc_track = 3;
        engine.playDisc(io, &drive, 3, engine.disc_id);
        try std.testing.expectEqual(0, engine.disc_track);
        try std.testing.expectEqual(present, drive.closed);
        try std.testing.expect(try engine.take(io, gpa, gpa) == null);
    }
}

test "package sound confines both absolute and relative playback and handles close independently of stop" {
    const gpa = std.testing.allocator;
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/file.wav", .data = pcm.silence });
    const root = try tmp.dir.realPathFileAlloc(io, ".", gpa);
    defer gpa.free(root);
    const master = try tmp.dir.realPathFileAlloc(io, "ghost/master", gpa);
    defer gpa.free(master);
    const inside = try tmp.dir.realPathFileAlloc(io, "ghost/master/file.wav", gpa);
    defer gpa.free(inside);
    const outside = try std.mem.concat(gpa, u8, &.{ root, "-elsewhere/track.wav" });
    defer gpa.free(outside);
    const paths: Paths = .{ .master = master, .root = root };
    for ([_]Bytes{ outside, "../escape.wav", "file:///file.wav", "https://host/a.mp3", "\\\\host\\a.wav", "C:track.wav", "song.m3u" }) |path| {
        try std.testing.expectError(error.UnsafePath, load(io, gpa, paths, path, false));
    }
    const clip = try load(io, gpa, paths, inside, false);
    defer gpa.free(clip.frames);
    var wake: Io.Event = .unset;
    var engine: Engine = .{};
    defer engine.deinit(io, gpa);
    const ctx: Context = .{ .io = io, .gpa = gpa, .paths = paths, .wake = &wake };
    if (@import("builtin").os.tag != .linux) return;
    var alsa = std.DynLib.open("libasound.so.2") catch return;
    defer alsa.close();
    const play: sakura.Token = .{ .offset = 0, .raw = "", .kind = .command, .name = "!", .args = &.{ "sound", "loop", "file.wav", "--window=true" } };
    _ = try engine.command(ctx, &play);
    const view = engine.windows(io)[0].?;
    _ = try engine.command(ctx, &play);
    engine.dismiss(io, view.id, &wake);
    const replacement = engine.windows(io)[0].?;
    try std.testing.expect(replacement.id != view.id);
    engine.seek(io, replacement.id, 500);
    engine.dismiss(io, replacement.id, &wake);
    _ = try engine.command(ctx, &.{ .offset = 0, .raw = "", .kind = .command, .name = "!", .args = &.{ "sound", "stop", "file.wav" } });
    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    const end = (try engine.take(io, gpa, arena.allocator())).?;
    try std.testing.expectEqualStrings("OnSoundStop", end.event.id);
    try std.testing.expectEqualStrings("close", end.event.refs[1].?);
    try std.testing.expect(!engine.waiting(io, view.id));
    try std.testing.expect(try engine.take(io, gpa, arena.allocator()) == null);
}
