//! Resident-local sound. File decoding, output and optional CD playback
//! each own their devices on a worker. None holds the lock across I/O.
const std = @import("std");
const pcm = @import("clip.zig");
const Access = @import("access.zig");
const wine = @import("../wine/paths.zig");
const Source = @import("source.zig");
const sakura = @import("../sakura.zig");
const Event = @import("../live_types.zig").Event;
const AudioReceipt = @import("../live_types.zig").AudioReceipt;
const Trace = @import("../runtime_log.zig").Trace;
const platform = if (@import("builtin").os.tag == .windows) @import("windows.zig") else @import("linux.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const eql = std.mem.eql;
pub const capacity = 8;
// Once a batch awaits dispatch, each live track may still finish and its
// deferred preload may fail while the interpreter is inside SHIORI.
pub const max_events = 3 * capacity;
const Paths = Source.Paths;
const Context = struct {
    io: Io,
    gpa: Allocator,
    wake: *Io.Event,
    paths: Paths,
    depth: u8 = 0,
    confidential: bool = false,
    access: ?*const Access = null,
    continuation: ?AudioReceipt = null,
    local_files: bool = false,
    wine_prefix: ?Bytes = null,
    trace: Trace = .{},
    suppress_log: bool = false,

    fn reject(self: Context, reason: Bytes) ?Wait {
        self.trace.log(.warning, .sound, "command.rejected", "reason={s}", .{reason});
        return null;
    }

    fn scope(self: Context) Scope {
        if (self.access == null) return .package;
        if (self.continuation != null) return if (self.local_files) .private else .selected;
        return if (self.local_files) .all else .restricted;
    }
};

// The selection table is interpreter-owned. Workers only receive the
// authorization decision for the exact track and a copy of its name.
const Worker = struct { io: Io, gpa: Allocator, wake: *Io.Event, paths: Paths };
const Scope = enum {
    package,
    selected,
    private,
    restricted,
    all,

    fn includes(self: Scope, route: Access.Route) bool {
        return switch (self) {
            .package => route == .package,
            .selected => route == .selected,
            .private => route != .package,
            .restricted => route != .local,
            .all => true,
        };
    }
};

pub const Wait = struct { serial: u64, scope: Scope };
const Result = union(enum) { end, close, missing, failure: anyerror };
const Completion = struct { event: Event, depth: u8, receipt: ?AudioReceipt, trace: Trace = .{} };
const Notification = struct { result: Result, name: Bytes, depth: u8, confidential: bool, suppress_log: bool, receipt: ?AudioReceipt, trace: Trace };
const Track = struct {
    id: u64,
    asset: u64,
    name: Bytes, // original command spelling for SHIORI
    mapped: ?Bytes = null, // owned non-Z drive resolution, never exposed
    legacy: bool,
    route: Access.Route = .package,
    receipt: ?AudioReceipt = null,
    depth: u8,
    confidential: bool,
    playing: bool,
    loop: bool,
    trace: Trace = .{},
    private: bool = false,
    options: pcm.Options = .{},
    paused: bool = false,
    seek_to: ?u16 = null,
    clip: ?*pcm.Clip = null, // borrowed from the decoder worker under the lock
    final_frame: ?u64 = null,
    // A load during playback reserves this same clip for the next play.
    preload: ?struct { name: Bytes, mapped: ?Bytes, depth: u8, confidential: bool, trace: Trace, private: bool, route: Access.Route, receipt: ?AudioReceipt, options: pcm.Options = .{} } = null,

    fn logOptions(self: *const Track, trace: Trace, action: Bytes) void {
        if (self.private) return;
        trace.log(.verbose, .sound, "track.options", "track={d} action={s} volume={d} balance={d} speed={d}% window={} paused={}", .{
            self.id, action, self.options.volume, self.options.balance, self.options.speed, self.options.window, self.paused,
        });
    }

    fn interrupt(self: *const Track, reason: Bytes) void {
        self.trace.log(.info, .sound, "track.interrupt", "track={d} reason={s}", .{ self.id, reason });
        if (self.preload) |next| next.trace.log(.verbose, .sound, "preload.cancel", "track={d} reason={s}", .{ self.id, reason });
    }

    fn release(self: Track, a: Allocator) void {
        a.free(self.name);
        if (self.mapped) |path| a.free(path);
        if (self.preload) |next| {
            a.free(next.name);
            if (next.mapped) |path| a.free(path);
        }
    }

    fn active(self: *const Track) bool {
        const clip = self.clip orelse return false;
        return self.playing and !self.paused and self.final_frame == null and self.seek_to == null and clip.ready(self.options);
    }

    fn matches(self: *const Track, path: Bytes) bool {
        const file = self.mapped orelse self.name;
        if (self.route == .package) {
            if (std.ascii.eqlIgnoreCase(file, path)) return true;
            if (!Access.absolute(file) or !Access.absolute(path)) return false;
        }
        return Access.sameFile(file, path);
    }
};

// The decoder owns both allocations until the track is detached. Stopping,
// changing a track, or closing a window never waits for a read or a device.
const Decoder = struct {
    asset: u64,
    source: ?Source,
    clip: pcm.Clip,

    fn init(ctx: Worker, asset: u64, name: Bytes, origin: Source.Origin) !Decoder {
        var source = try Source.open(ctx.io, ctx.gpa, ctx.paths, name, origin);
        errdefer source.close(ctx.io);
        const clip = try source.newClip(ctx.gpa);
        origin.trace.log(.verbose, .sound, "codec.ready", "track={d} asset={d} codec={s} hz={d} frames={?d} buffer={d}", .{
            origin.track, asset, source.codec(), clip.hz, clip.total_frames, clip.frames.len,
        });
        return .{ .asset = asset, .clip = clip, .source = source };
    }

    fn deinit(self: *Decoder, ctx: Worker) void {
        if (self.source) |*source| source.close(ctx.io);
        ctx.gpa.free(self.clip.frames);
    }

    const Request = struct {
        seek: ?u64,
        frames: []pcm.Frame,
        repeat: bool,

        fn read(self: Request, source: *Source, io: Io) !usize {
            if (self.seek) |frame| try source.seek(io, frame);
            const n = try source.read(io, self.frames);
            if (n != 0 or !self.repeat) return n;
            try source.seek(io, 0);
            const first = try source.read(io, self.frames);
            if (first == 0) return error.InvalidAudio;
            return first;
        }
    };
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

// Capture contributors before unlocking for a device call. A replacement
// may occupy the same slot before a failed open, write or drain returns.
const Pending = [capacity]struct { id: u64 = 0, through: u64 = 0, trace: Trace = .{} };
const MixState = enum { write, wait, drain, idle };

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
    disc_trace: Trace = .{},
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
        for (self.tracks) |item| if (item) |track| {
            track.interrupt("shutdown");
            track.release(a);
        };
        while (self.pop()) |event| a.free(event.name);
    }

    // Called under the same lock as stop, replay and window gestures. Transfer
    // only the name and event metadata; don't keep the whole PCM clip queued.
    fn finish(self: *Engine, io: Io, wake: *Io.Event, item: *?Track, result: Result) void {
        var track = item.*.?;
        item.* = null;
        defer self.updateVisible();
        defer wake.set(io);
        defer self.decode_wake.set(io);
        switch (result) {
            .missing => {
                track.trace.log(.notice, .sound, "track.skip", "track={d} reason=FileNotFound event=none", .{track.id});
                return track.release(self.allocator);
            },
            .failure => |err| track.trace.log(.err, .sound, "OnSoundError", "track={d} reason={s}", .{ track.id, @errorName(err) }),
            .close, .end => track.trace.log(.info, .sound, "OnSoundStop", "track={d} reason={s}", .{ track.id, @tagName(result) }),
        }
        std.debug.assert(self.queued_events < self.events.len);
        self.events[(self.first + self.queued_events) % self.events.len] = .{
            .name = track.name,
            .depth = track.depth,
            .confidential = track.confidential,
            .suppress_log = track.private,
            .receipt = track.receipt,
            .result = result,
            .trace = track.trace,
        };
        self.queued_events += 1;
        if (result == .end and track.preload != null) {
            const next = track.preload.?;
            if (track.mapped) |path| self.allocator.free(path);
            track.name = next.name;
            track.mapped = next.mapped;
            track.depth = next.depth;
            track.confidential = next.confidential;
            track.route = next.route;
            track.receipt = next.receipt;
            track.trace = next.trace;
            track.private = next.private;
            track.trace.log(.verbose, .sound, "preload.resume", "track={d} asset={d}", .{ track.id, track.asset });
            track.options = next.options;
            track.preload = null;
            track.playing = false;
            track.seek_to = 0;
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
            view.* = .{ .id = t.id, .position = t.seek_to orelse if (t.clip) |clip| clip.position(t.loop) else 0 };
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
            t.trace.log(.verbose, .sound, "track.seek", "track={d}", .{t.id});
            t.final_frame = null;
            self.decode_wake.set(io);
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
            t.interrupt("stop-all");
            t.release(a);
            item.* = null;
        };
        self.updateVisible();
        self.decode_wake.set(io);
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
        self.disc_trace.log(.info, .sound, "disc.stop", "id={d}", .{self.disc_id});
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
            const trace = self.disc_trace;
            self.mutex.unlock(io);
            if (self.stopping.isSet()) return;
            if (number == 0) {
                self.disc_wake.waitUncancelable(io);
                continue;
            }
            self.playDisc(io, provider, number, id, trace);
        }
    }

    fn playDisc(self: *Engine, io: Io, provider: anytype, number: u8, id: u64, trace: Trace) void {
        defer {
            self.mutex.lockUncancelable(io);
            if (self.disc_id == id) self.disc_track = 0;
            self.mutex.unlock(io);
        }
        var device = provider.open(number) catch |err| {
            trace.log(.warning, .sound, "disc.open", "id={d} reason={s}", .{ id, @errorName(err) });
            return;
        };
        defer device.close();
        if (self.disc_wake.isSet()) return;
        if (!device.play()) return trace.log(.warning, .sound, "disc.error", "id={d} op=play", .{id});
        trace.log(.info, .sound, "disc.play", "id={d}", .{id});
        while (!self.disc_wake.isSet() and device.playing()) {
            self.disc_wake.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(50) } }) catch {};
        }
    }

    pub fn waiting(self: *Engine, io: Io, wait: Wait) bool {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        return self.pending(wait);
    }

    fn pending(self: *Engine, wait: Wait) bool {
        for (&self.tracks) |*item| if (item.*) |*t| {
            if (t.id <= wait.serial and t.playing and !t.loop and wait.scope.includes(t.route)) return true;
        };
        return false;
    }

    /// A wait snapshots both the caller's scope and the last started track.
    /// A later independent play cannot prolong this program's wait.
    pub fn command(self: *Engine, ctx: Context, token: *const sakura.Token) !?Wait {
        return self.accept(ctx, token) catch |err| {
            ctx.trace.log(.err, .sound, "command.rejected", "reason={s}", .{@errorName(err)});
            return err;
        };
    }

    fn accept(self: *Engine, ctx: Context, token: *const sakura.Token) !?Wait {
        const bang = eql(u8, token.name, "!");
        const args = token.args;
        if (bang and args.len < 2) return ctx.reject("missing-command");
        const cmd = if (bang) args[1] else if (eql(u8, token.name, "_V")) "wait" else "play";
        const index: usize = if (bang) 2 else 0;
        const name = if (index < args.len) args[index] else "";
        if (name.len > 4096 or std.mem.findAny(u8, name, "\x00\r\n") != null) return ctx.reject("invalid-name");
        for ([_]Bytes{ "play", "loop", "load", "stop", "pause", "resume", "option", "wait", "cdplay" }) |known| {
            if (eql(u8, cmd, known)) break;
        } else return ctx.reject("unknown-command");
        const legacy = eql(u8, token.name, "8");
        // Resolve only trusted filename arguments, before taking the mixer
        // lock. Relative, native and Z: names need no persistent second copy.
        var mapped = if (ctx.access != null and !eql(u8, cmd, "wait") and !eql(u8, cmd, "cdplay"))
            try Access.mappedDrive(ctx.io, ctx.gpa, ctx.wine_prefix, name)
        else
            null;
        defer if (mapped) |path| ctx.gpa.free(path);
        const file = mapped orelse name;
        const route: Access.Route = if (!legacy and name.len != 0 and ctx.access != null)
            ctx.access.?.route(file, if (ctx.local_files) ctx.paths.root else null)
        else
            .package;
        if (ctx.continuation != null and (ctx.access == null or (name.len != 0 and route == .package))) return ctx.reject("selection-required");
        const scope = ctx.scope();
        const confidential = ctx.confidential or route != .package;
        const private = confidential or ctx.suppress_log or Access.absolute(name);
        ctx.trace.log(.verbose, .sound, "command", "op={s} scope={s} legacy={} private={}", .{ cmd, @tagName(scope), legacy, private });
        self.mutex.lockUncancelable(ctx.io);
        defer self.mutex.unlock(ctx.io);
        if (eql(u8, cmd, "wait")) {
            const wait: Wait = .{ .serial = self.serial, .scope = scope };
            const blocked = self.pending(wait);
            ctx.trace.log(.verbose, .sound, "wait", "through={d} pending={}", .{ wait.serial, blocked });
            return if (blocked) wait else null;
        }
        if (eql(u8, cmd, "cdplay")) {
            if (ctx.continuation != null or !self.disc_allowed) return ctx.reject("disc-disabled");
            if (self.disc_track != 0) return ctx.reject("disc-busy");
            if (args.len != 3 or std.mem.findNone(u8, name, "0123456789") != null) return ctx.reject("invalid-track");
            const number = std.fmt.parseUnsigned(u8, name, 10) catch return ctx.reject("invalid-track");
            if (number == 0 or number > 99) return ctx.reject("invalid-track");
            if (self.disc_worker == null)
                self.disc_worker = std.Thread.spawn(.{}, discWorker, .{ self, ctx.io }) catch return ctx.reject("disc-worker");
            self.disc_id +%= 1;
            self.disc_trace = ctx.trace;
            self.disc_track = number;
            self.disc_wake.set(ctx.io);
            return null;
        }
        if (name.len == 0 and eql(u8, cmd, "stop") and ctx.continuation == null) self.stopDiscLocked(ctx.io);
        const loop = eql(u8, cmd, "loop");
        const preload = eql(u8, cmd, "load");
        const start = loop or preload or eql(u8, cmd, "play");
        if (start and name.len == 0) return ctx.reject("missing-name");
        const receipt: ?AudioReceipt = if (route == .package) null else .{
            .epoch = ctx.access.?.epoch,
            .local_origin = if (ctx.continuation) |caller| caller.local_origin else true,
            .local_files = ctx.local_files,
        };
        var matches: usize = 0;
        var slot: ?*?Track = null;
        defer self.updateVisible();
        defer self.mix_wake.set(ctx.io);
        defer self.decode_wake.set(ctx.io);
        for (&self.tracks) |*item| {
            const t = if (item.*) |*entry| entry else {
                if (slot == null) slot = item;
                continue;
            };
            if (!scope.includes(t.route)) continue;
            if (name.len != 0 and ((t.route == .package) != (route == .package) or !t.matches(file))) continue;
            if (start) {
                if (legacy != t.legacy) continue;
                if (preload and t.playing) {
                    if (t.preload == null) {
                        t.preload = .{
                            .name = try ctx.gpa.dupe(u8, name),
                            .mapped = mapped,
                            .depth = ctx.depth,
                            .confidential = confidential,
                            .route = route,
                            .receipt = receipt,
                            .trace = ctx.trace,
                            .private = private,
                        };
                        mapped = null;
                    }
                    const next = &t.preload.?;
                    next.private = next.private or private;
                    if (args.len > 3) next.options.apply(args[3..]);
                    ctx.trace.log(.verbose, .sound, "preload.queued", "track={d} asset={d}", .{ t.id, t.asset });
                    return null;
                }
                slot = item;
                break;
            }
            matches += 1;
            ctx.trace.log(.verbose, .sound, "track.control", "track={d} op={s}", .{ t.id, cmd });
            if (eql(u8, cmd, "stop")) {
                t.interrupt("stop");
                t.release(ctx.gpa);
                item.* = null;
            } else if (eql(u8, cmd, "pause") or eql(u8, cmd, "resume")) {
                if (t.playing) t.paused = eql(u8, cmd, "pause");
            } else if (eql(u8, cmd, "option") and name.len != 0) {
                t.options.apply(args[3..]);
                t.private = t.private or private;
                t.logOptions(ctx.trace, cmd);
            }
        }
        if (!start) {
            if (matches == 0) ctx.trace.log(.verbose, .sound, "command.unmatched", "op={s}", .{cmd});
            return null;
        }
        const dst = slot orelse return error.SoundLimit;
        if (self.queued_events >= capacity) return error.SoundLimit;
        const worker: Worker = .{ .io = ctx.io, .gpa = ctx.gpa, .wake = ctx.wake, .paths = ctx.paths };
        if (self.decoder == null) {
            self.allocator = ctx.gpa;
            self.decoder = try std.Thread.spawn(.{}, decodeWorker, .{ self, worker });
        }
        if (!preload and self.output == null) self.output = try std.Thread.spawn(.{}, outputWorker, .{ self, worker });
        self.serial += 1;
        var track: Track = .{
            .name = try ctx.gpa.dupe(u8, name),
            .mapped = mapped,
            .id = self.serial,
            .asset = self.serial,
            .playing = !preload,
            .loop = loop,
            .legacy = legacy,
            .route = route,
            .receipt = receipt,
            .confidential = confidential,
            .depth = ctx.depth,
            .trace = ctx.trace,
            .private = private,
        };
        mapped = null;
        if (dst.*) |old| {
            defer old.release(ctx.gpa);
            old.trace.log(.verbose, .sound, "track.replace", "track={d} by={d} playing={}", .{ old.id, track.id, old.playing });
            // A live stream may have read ahead into another loop. Only a
            // preload or a complete, immutable cache can be reused as-is.
            if (!old.playing or (old.clip != null and old.clip.?.cached())) {
                track.clip = old.clip;
                track.asset = old.asset;
                track.seek_to = 0;
            }
            if (old.preload) |next| {
                track.options = next.options;
                track.private = track.private or next.private;
            } else {
                track.options = old.options;
                track.private = track.private or old.private;
            }
        }
        if (args.len > 3) track.options.apply(args[3..]);
        dst.* = track;
        track.trace.log(.info, .sound, "track.accept", "track={d} asset={d} op={s} cached={}", .{
            track.id, track.asset, cmd, track.clip != null and track.clip.?.cached(),
        });
        track.logOptions(ctx.trace, cmd);
        return null;
    }

    /// Detach event data before dispatch: SHIORI may synchronously issue
    /// another command or replace the program from which the name originated.
    pub fn take(self: *Engine, io: Io, gpa: Allocator, a: Allocator) !?Completion {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const note = self.pop() orelse return null;
        defer gpa.free(note.name);
        var event: Event = if (note.result == .failure)
            try failureEvent(a, note.name, note.result.failure, note.confidential)
        else
            .{
                .id = "OnSoundStop",
                .refs = try a.dupe(?Bytes, &.{ try a.dupe(u8, note.name), if (note.result == .end) "end" else "close" }),
                .confidential = note.confidential,
            };
        event.suppress_log = note.suppress_log;
        return .{ .event = event, .depth = note.depth, .receipt = note.receipt, .trace = note.trace };
    }

    fn decodeWorker(self: *Engine, ctx: Worker) void {
        var slots: [capacity]?Decoder = @splat(null);
        defer {
            self.mutex.lockUncancelable(ctx.io);
            for (&self.tracks) |*item| if (item.*) |*t| {
                t.clip = null;
            };
            self.mutex.unlock(ctx.io);
            for (&slots) |*slot| if (slot.*) |*d| d.deinit(ctx);
        }
        var next: usize = 0;
        while (true) {
            self.decode_wake.reset();
            if (self.stopping.isSet()) return;
            // One bounded read per turn. Even a fast or looping song cannot
            // starve another track that is opening, seeking or stopping.
            for (0..capacity) |_| {
                const i = next;
                next = (next + 1) % capacity;
                if (self.pump(ctx, &slots[i], &self.tracks[i])) break;
            } else self.decode_wake.waitUncancelable(ctx.io);
        }
    }

    fn pump(self: *Engine, ctx: Worker, slot: *?Decoder, item: *?Track) bool {
        self.mutex.lockUncancelable(ctx.io);
        if (slot.*) |*d| {
            if (item.* == null or item.*.?.asset != d.asset) {
                self.mutex.unlock(ctx.io);
                d.deinit(ctx);
                slot.* = null;
                return true;
            }
        }
        const t = if (item.*) |*entry| entry else {
            self.mutex.unlock(ctx.io);
            return false;
        };
        if (slot.* == null) {
            var buffer: [4096]u8 = undefined;
            const file = t.mapped orelse t.name;
            const name = buffer[0..file.len];
            @memcpy(name, file);
            const asset = t.asset;
            const id = t.id;
            const origin: Source.Origin = .{ .trace = t.trace, .track = id, .legacy = t.legacy, .route = t.route, .private = t.private };
            self.mutex.unlock(ctx.io);
            const opened = Decoder.init(ctx, asset, name, origin);
            self.mutex.lockUncancelable(ctx.io);
            defer self.mutex.unlock(ctx.io);
            if (opened) |decoder| {
                slot.* = decoder;
                if (item.* != null and item.*.?.asset == asset) item.*.?.clip = &slot.*.?.clip;
            } else |err| {
                if (item.* != null and item.*.?.id == id)
                    self.finish(ctx.io, ctx.wake, item, if (err == error.FileNotFound and origin.route != .selected) .missing else .{ .failure = err });
            }
            return true;
        }
        const decoder = &slot.*.?;
        const clip = &decoder.clip;
        // A seek can supersede the rewind of a deferred preload. Keep a
        // retained tail readable, but append the next pass before it runs out.
        if (t.loop and clip.first != 0) clip.eof = false;
        var target: ?u64 = null;
        if (t.seek_to) |pos| {
            // The smaller PCM allocation holds the complete track, not a
            // streaming window. Fill it from zero even on an early seek.
            const priming = !clip.eof and clip.first == 0 and clip.end < clip.frames.len and
                clip.total_frames != null and clip.total_frames.? < clip.frames.len;
            if (pos == 0 or !priming) {
                t.seek_to = null;
                target = clip.reposition(pos);
                if (t.active()) self.mix_wake.set(ctx.io);
            }
        }
        const dest = clip.writable();
        if (dest.len == 0) {
            self.mutex.unlock(ctx.io);
            return false;
        }
        const id = t.id;
        const requested = t.seek_to;
        const request: Decoder.Request = .{
            .seek = target,
            .frames = dest[0..@min(dest.len, 8192)],
            .repeat = t.loop and clip.first != 0,
        };
        self.mutex.unlock(ctx.io);
        self.publish(ctx, slot, item, id, requested, request.read(&decoder.source.?, ctx.io));
        return true;
    }

    fn publish(self: *Engine, ctx: Worker, slot: *?Decoder, item: *?Track, id: u64, requested: ?u16, result: anyerror!usize) void {
        const decoder = &slot.*.?;
        const clip = &decoder.clip;
        const source = &decoder.source.?;
        self.mutex.lockUncancelable(ctx.io);
        if (item.* == null or item.*.?.asset != decoder.asset) {
            self.mutex.unlock(ctx.io);
            return;
        }
        const current = &item.*.?;
        const was_active = current.active();
        const n = result catch |err| {
            if (current.id != id or current.seek_to != requested) {
                // A failed operation can leave the codec unusable. Discard
                // the obsolete result and reopen for the newer request.
                current.clip = null;
                self.mutex.unlock(ctx.io);
                decoder.deinit(ctx);
                slot.* = null;
            } else {
                self.finish(ctx.io, ctx.wake, item, .{ .failure = err });
                self.mutex.unlock(ctx.io);
            }
            return;
        };
        const first = clip.end == clip.first;
        clip.end += n;
        clip.eof = n == 0;
        if (first or clip.eof) current.trace.log(.verbose, .sound, "decode.frames", "track={d} asset={d} frames={d} end={d} hz={d} eof={}", .{
            current.id, decoder.asset, n, clip.end, clip.hz, clip.eof,
        });
        const cached = clip.cached();
        clip.total_frames = if (cached) clip.end else source.totalFrames() orelse clip.total_frames;
        if (clip.eof and clip.end == clip.cursor and current.seek_to == null) {
            self.finish(ctx.io, ctx.wake, item, .{ .failure = error.InvalidAudio });
        } else if (!was_active and current.active()) self.mix_wake.set(ctx.io);
        self.mutex.unlock(ctx.io);
        if (cached) {
            source.close(ctx.io);
            decoder.source = null;
        }
    }

    fn outputWorker(self: *Engine, ctx: Worker) void {
        var stream_id: u64 = 0;
        while (!self.stopping.isSet()) {
            self.mix_wake.reset();
            if (self.stopping.isSet()) return;
            self.mutex.lockUncancelable(ctx.io);
            var pending_output: Pending = @splat(.{});
            var owner: ?Trace = null;
            for (&self.tracks, &pending_output) |*item, *part| if (item.*) |*t| {
                if (t.active()) {
                    part.id = t.id;
                    part.trace = t.trace;
                    if (owner == null) owner = t.trace;
                }
            };
            self.mutex.unlock(ctx.io);
            const trace = owner orelse {
                self.mix_wake.waitUncancelable(ctx.io);
                continue;
            };
            stream_id += 1;
            self.stream(ctx, &pending_output, stream_id, trace) catch |err| {
                trace.log(.err, .sound, "pcm.error", "stream={d} backend={s} reason={s}", .{ stream_id, platform.Output.backend, @errorName(err) });
                self.outputFailure(ctx, pending_output, err);
            };
        }
    }

    fn outputFailure(self: *Engine, ctx: Worker, participants: Pending, err: anyerror) void {
        self.mutex.lockUncancelable(ctx.io);
        defer self.mutex.unlock(ctx.io);
        for (&self.tracks, participants) |*item, part| if (item.*) |*t| {
            if (part.id == t.id) self.finish(ctx.io, ctx.wake, item, .{ .failure = err });
        };
    }

    fn mixBlock(self: *Engine, ctx: Worker, participants: *Pending, mix: *[pcm.block][2]i32, submitted: u64, queue: pcm.Queue) MixState {
        const heard = submitted -| queue.queued;
        self.mutex.lockUncancelable(ctx.io);
        defer self.mutex.unlock(ctx.io);
        var state: MixState = .idle;
        for (&self.tracks, participants) |*item, *part| {
            const t = if (item.*) |*entry| entry else {
                part.* = .{};
                continue;
            };
            if (part.id != t.id or part.through <= heard) part.* = .{};
            // Drain what was submitted before pause. Closing WinMM here
            // would drop the queue even though the cursor already advanced.
            if (part.id != 0 and state == .idle) state = .drain;
            if (t.final_frame) |end| {
                if (end <= heard) self.finish(ctx.io, ctx.wake, item, .end);
            } else if (t.active()) {
                if (!queue.writable()) {
                    state = .wait;
                    part.id = t.id;
                    continue;
                }
                state = .write;
                part.* = .{ .id = t.id, .through = submitted + pcm.block, .trace = t.trace };
                const clip = t.clip.?;
                if (clip.mix(mix, t.options, t.loop)) t.final_frame = part.through;
                if (!clip.eof and clip.end - clip.cursor <= clip.frames.len / 2) self.decode_wake.set(ctx.io);
            }
        }
        return state;
    }

    fn stream(self: *Engine, ctx: Worker, participants: *Pending, id: u64, trace: Trace) !void {
        trace.log(.verbose, .sound, "pcm.open", "stream={d} backend={s} format=S16 stereo hz={d}", .{ id, platform.Output.backend, pcm.rate });
        var device = try platform.Output.open(trace, id);
        defer device.close();
        var joined: [capacity]u64 = @splat(0);
        var submitted: u64 = 0;
        var mixed: u64 = 0;
        var peak: u16 = 0;
        var max_queued: u64 = 0;
        var played: u64 = 0;
        const start = Io.Clock.awake.now(ctx.io).toMilliseconds();
        var progress = start;
        var draining: ?struct { since: i64, offset: u64 } = null;
        defer trace.log(.verbose, .sound, "pcm.close", "stream={d} mixed={d} written={d} peak={d} max_queued={d} played={d} elapsed_ms={d}", .{
            id, mixed, submitted, peak, max_queued, played, Io.Clock.awake.now(ctx.io).toMilliseconds() - start,
        });
        while (!self.stopping.isSet()) {
            self.mix_wake.reset();
            const queue = try device.status();
            const now = Io.Clock.awake.now(ctx.io).toMilliseconds();
            max_queued = @max(max_queued, queue.queued);
            // An immediate (e.g. null) sink has no playback clock. Pace its
            // accepted frames, including the initial prefill, in real time.
            if (queue.queued == 0 and submitted != 0) {
                const ahead = @as(i64, @intCast(mixed * 1000 / pcm.rate)) - (now - start);
                if (ahead > 0) {
                    self.mix_wake.waitTimeout(ctx.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(ahead) } }) catch {};
                    continue;
                }
            }
            const heard = submitted -| queue.queued;
            if (heard > played) {
                played = heard;
                progress = now;
            }
            var mix: [pcm.block][2]i32 = @splat(@splat(0));
            const state = self.mixBlock(ctx, participants, &mix, submitted, queue);
            if (state == .idle) return;
            if (state == .drain) {
                if (draining == null) {
                    draining = .{ .since = now, .offset = submitted };
                    trace.log(.verbose, .sound, "pcm.drain", "stream={d} written={d} queued={d} played={d}", .{ id, submitted, queue.queued, played });
                }
            } else draining = null;
            const expired = if (draining) |tail| now - tail.since > 2000 or submitted - tail.offset >= 2 * pcm.rate else false;
            if (now - progress > 2000 or expired) {
                trace.log(.err, .sound, "pcm.timeout", "stream={d} op={s} written={d} queued={d} available={d}", .{
                    id, @tagName(state), submitted, queue.queued, queue.available,
                });
                return error.DeviceFailure;
            }
            // ALSA delay may include server latency even after the ring is
            // empty. Keep the clock running with silence until the last real
            // frame has passed, not until delay == 0. Some PCM plugins block
            // in snd_pcm_drain even in nonblocking mode. WinMM instead owns
            // its outstanding headers and needs no silent tail.
            if (state == .write or (platform.Output.pad_tail and state == .drain and queue.writable())) {
                const verbose = trace.verbose();
                var out: [pcm.block]pcm.Frame = undefined;
                var block_peak: u16 = 0;
                if (state == .write) {
                    for (participants, &joined) |part, *last| {
                        if (part.through == submitted + pcm.block and part.id != last.*) {
                            last.* = part.id;
                            part.trace.log(.verbose, .sound, "mix.join", "track={d} stream={d} offset={d}", .{ part.id, id, submitted });
                        }
                    }
                    for (&out, mix) |*pair, level| {
                        inline for (0..2) |ch| {
                            pair[ch] = std.math.lossyCast(i16, level[ch]);
                            if (verbose) block_peak = @max(block_peak, @abs(pair[ch]));
                        }
                    }
                    mixed += pcm.block;
                } else @memset(&out, @splat(0));
                const first_signal = peak == 0 and block_peak != 0;
                peak = @max(peak, block_peak);
                try device.write(ctx.io, &out);
                submitted += pcm.block;
                if (verbose and (submitted == pcm.block or first_signal or submitted % (5 * pcm.rate) == 0))
                    trace.log(.verbose, .sound, "pcm.write", "stream={d} frames={d} written={d} peak={d} queued={d} available={d}", .{
                        id, pcm.block, submitted, block_peak, queue.queued, queue.available,
                    });
            } else {
                self.mix_wake.waitTimeout(ctx.io, .{ .duration = .{ .clock = .awake, .raw = pcm.refillDelay(queue.capacity, 3) } }) catch {};
            }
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
        engine.playDisc(io, &drive, 3, engine.disc_id, .{});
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
    for ([_]Bytes{ outside, "../../../escape.wav", "file:///file.wav", "https://host/a.mp3", "\\\\host\\a.wav", "C:track.wav", "song.m3u" }) |path| {
        try std.testing.expectError(error.UnsafePath, Source.open(io, gpa, paths, path, .{}));
    }
    var source = try Source.open(io, gpa, paths, inside, .{});
    defer source.close(io);
    try std.testing.expectEqual(800, source.totalFrames().?);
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
    try std.testing.expect(!engine.waiting(io, .{ .serial = view.id, .scope = .all }));
    try std.testing.expect(try engine.take(io, gpa, arena.allocator()) == null);
}

test "streamed sound seeks past both old size limits and finishes only the replacement track" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var alsa = std.DynLib.open("libasound.so.2") catch return error.SkipZigTest;
    defer alsa.close();
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const frames = 5 * 1024 * 1024;
    {
        const file = try tmp.dir.createFile(io, "long.bin", .{});
        defer file.close(io);
        var header = pcm.silence[0..44].*;
        std.mem.writeInt(u32, header[4..8], 36 + frames * 2, .little);
        std.mem.writeInt(u32, header[40..44], frames * 2, .little);
        try file.writePositionalAll(io, &header, 0);
        try file.writePositionalAll(io, "\x12\x34", 44 + 2 * (frames - 1));
    }
    var wake: Io.Event = .unset;
    var engine: Engine = .{};
    defer engine.deinit(io, a);
    const ctx: Context = .{ .io = io, .gpa = a, .paths = .{ .master = root, .root = root }, .wake = &wake };
    var source = try Source.open(io, a, ctx.paths, "long.bin", .{});
    defer source.close(io);
    try source.seek(io, frames - 1);
    var pair: [2]pcm.Frame = undefined;
    try std.testing.expectEqual(1, try source.read(io, &pair));
    try std.testing.expectEqual(pcm.Frame{ 0x3412, 0x3412 }, pair[0]);
    try std.testing.expectEqual(0, try source.read(io, &pair));
    var cmd: sakura.Token = .{ .offset = 0, .raw = "", .kind = .command, .name = "!", .args = &.{ "sound", "play", "long.bin", "--window=true", "--rate=1" } };
    _ = try engine.command(ctx, &cmd);
    const first = engine.windows(io)[0].?;
    cmd.args = &.{ "sound", "wait" };
    const first_wait = (try engine.command(ctx, &cmd)).?;
    cmd.args = &.{ "sound", "play", "long.bin", "--rate=10000" };
    _ = try engine.command(ctx, &cmd);
    try std.testing.expect(!engine.waiting(io, first_wait));
    const second = engine.windows(io)[0].?;
    cmd.args = &.{ "sound", "pause" };
    _ = try engine.command(ctx, &cmd);
    engine.seek(io, second.id, 950);
    engine.seek(io, first.id, 0);
    try std.testing.expectEqual(950, engine.windows(io)[0].?.position);
    cmd.args = &.{ "sound", "resume" };
    _ = try engine.command(ctx, &cmd);
    try wake.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(3) } });
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const note = (try engine.take(io, a, arena.allocator())).?;
    try std.testing.expectEqualStrings("OnSoundStop", note.event.id);
    try std.testing.expectEqualStrings("long.bin", note.event.refs[0].?);
    try std.testing.expectEqualStrings("end", note.event.refs[1].?);
    try std.testing.expect(try engine.take(io, a, arena.allocator()) == null);
}

test "early seek into a short loop primes its beginning even at maximum speed" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    var data = pcm.silence.*;
    std.mem.writeInt(i16, data[44..46], 300, .little);
    std.mem.writeInt(i16, data[844..846], 700, .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "loop.wav", .data = &data });
    var wake: Io.Event = .unset;
    const worker: Worker = .{ .io = io, .gpa = a, .wake = &wake, .paths = .{ .root = root, .master = root } };
    var engine: Engine = .{ .allocator = a };
    defer engine.deinit(io, a);
    var slot: ?Decoder = null;
    defer if (slot) |*decoder| decoder.deinit(worker);
    const item = &engine.tracks[0];
    item.* = .{
        .id = 1,
        .asset = 1,
        .name = try a.dupe(u8, "loop.wav"),
        .legacy = false,
        .confidential = false,
        .depth = 0,
        .playing = true,
        .loop = true,
        .options = .{ .speed = 10000 },
    };
    engine.seek(io, 1, 500);
    while (engine.pump(worker, &slot, item)) {}
    var samples: [pcm.block][2]i32 = @splat(@splat(0));
    var pending: Pending = @splat(.{});
    try std.testing.expectEqual(.write, engine.mixBlock(worker, &pending, &samples, 0, .{}));
    try std.testing.expectEqual([2]i32{ 700, 700 }, samples[0]);
    try std.testing.expectEqual([2]i32{ 300, 300 }, samples[24]);
    item.*.?.paused = true;
    try std.testing.expectEqual(.drain, engine.mixBlock(worker, &pending, &samples, pcm.block, .{ .queued = pcm.block }));
    try std.testing.expectEqual(.idle, engine.mixBlock(worker, &pending, &samples, pcm.block, .{}));
}

test "a retained streamed tail rewinds for preload and refills across an early loop seek" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    const n = 32000;
    {
        const file = try tmp.dir.createFile(io, "long.wav", .{});
        defer file.close(io);
        var header = pcm.silence[0..46].*;
        std.mem.writeInt(u32, header[4..8], 36 + n * 2, .little);
        std.mem.writeInt(u32, header[40..44], n * 2, .little);
        std.mem.writeInt(i16, header[44..46], 123, .little);
        try file.writePositionalAll(io, &header, 0);
        try file.writePositionalAll(io, "\x00\x00", 44 + n * 2 - 2);
    }
    var wake: Io.Event = .unset;
    const worker: Worker = .{ .io = io, .gpa = a, .wake = &wake, .paths = .{ .root = root, .master = root } };
    for ([_]bool{ false, true }) |early_replay| {
        var engine: Engine = .{ .allocator = a };
        defer engine.deinit(io, a);
        var slot: ?Decoder = null;
        defer if (slot) |*decoder| decoder.deinit(worker);
        const item = &engine.tracks[0];
        item.* = .{
            .id = 1,
            .asset = 1,
            .name = try a.dupe(u8, "long.wav"),
            .legacy = false,
            .confidential = false,
            .depth = 0,
            .playing = true,
            .loop = false,
        };
        const ctx: Context = .{ .io = io, .gpa = a, .wake = &wake, .paths = worker.paths };
        _ = try engine.command(ctx, &.{ .offset = 0, .raw = "", .kind = .command, .name = "!", .args = &.{ "sound", "load", "long.wav" } });
        engine.seek(io, 1, 950);
        while (engine.pump(worker, &slot, item)) {}
        const clip = item.*.?.clip.?;
        var samples: [pcm.block][2]i32 = @splat(@splat(0));
        try std.testing.expect(clip.mix(&samples, .{ .speed = 10000 }, false));
        engine.finish(io, &wake, item, .end);
        if (early_replay) {
            item.*.?.playing = true;
            item.*.?.loop = true;
            engine.seek(io, 1, 990);
        }
        while (engine.pump(worker, &slot, item)) {}
        samples = @splat(@splat(0));
        try std.testing.expect(!clip.mix(&samples, .{}, early_replay));
        if (early_replay) {
            for (0..4) |_| {
                samples = @splat(@splat(0));
                try std.testing.expect(!clip.mix(&samples, .{}, true));
            }
        }
        try std.testing.expectEqual([2]i32{ 123, 123 }, samples[0]);
    }
}

test "a failed read cannot end playback after a newer seek" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(root);
    try tmp.dir.writeFile(io, .{ .sub_path = "sample", .data = pcm.silence });
    var wake: Io.Event = .unset;
    const worker: Worker = .{ .io = io, .gpa = a, .wake = &wake, .paths = .{ .root = root, .master = root } };
    var engine: Engine = .{ .allocator = a };
    defer engine.deinit(io, a);
    var slot: ?Decoder = null;
    defer if (slot) |*decoder| decoder.deinit(worker);
    const item = &engine.tracks[0];
    item.* = .{
        .id = 1,
        .asset = 1,
        .name = try a.dupe(u8, "sample"),
        .legacy = false,
        .confidential = false,
        .depth = 0,
        .playing = true,
        .loop = false,
    };
    try std.testing.expect(engine.pump(worker, &slot, item));
    try tmp.dir.writeFile(io, .{ .sub_path = "sample", .data = "" });
    const result = slot.?.source.?.read(io, slot.?.clip.writable());
    try std.testing.expectError(error.InvalidWave, result);
    // Interleave the user's seek between the read and its publication.
    var signal = pcm.silence.*;
    std.mem.writeInt(i16, signal[844..846], -200, .little);
    try tmp.dir.writeFile(io, .{ .sub_path = "sample", .data = &signal });
    engine.seek(io, 1, 500);
    engine.publish(worker, &slot, item, 1, null, result);
    while (engine.pump(worker, &slot, item)) {}
    try std.testing.expect(try engine.take(io, a, a) == null);
    var samples: [pcm.block][2]i32 = @splat(@splat(0));
    var pending: Pending = @splat(.{});
    try std.testing.expectEqual(.write, engine.mixBlock(worker, &pending, &samples, 0, .{}));
    try std.testing.expectEqual([2]i32{ -200, -200 }, samples[0]);
}

test "pause drains submitted audio and resume starts at the next unmixed sample" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var wake: Io.Event = .unset;
    const worker: Worker = .{ .io = io, .gpa = a, .wake = &wake, .paths = .{ .master = "", .root = "" } };
    const ctx: Context = .{ .io = io, .gpa = a, .wake = &wake, .paths = worker.paths };
    var engine: Engine = .{ .allocator = a };
    defer engine.deinit(io, a);
    var frames: [2 * pcm.block]pcm.Frame = @splat(@splat(0));
    frames[0] = .{ 100, -100 };
    frames[pcm.block] = .{ 300, -300 };
    var clip: pcm.Clip = .{ .frames = &frames, .hz = pcm.rate, .end = frames.len, .total_frames = frames.len, .eof = true };
    engine.tracks[0] = .{
        .id = 1,
        .asset = 1,
        .name = try a.dupe(u8, "voice.wav"),
        .legacy = false,
        .confidential = false,
        .depth = 0,
        .playing = true,
        .loop = false,
        .clip = &clip,
        .options = .{ .window = true },
    };
    var samples: [pcm.block][2]i32 = @splat(@splat(0));
    var pending: Pending = @splat(.{});
    try std.testing.expectEqual(.write, engine.mixBlock(worker, &pending, &samples, 0, .{}));
    try std.testing.expectEqual([2]i32{ 100, -100 }, samples[0]);
    var token: sakura.Token = .{ .offset = 0, .raw = "", .kind = .command, .name = "!", .args = &.{ "sound", "pause", "voice.wav" } };
    _ = try engine.command(ctx, &token);
    try std.testing.expectEqual(500, engine.windows(io)[0].?.position);
    samples = @splat(@splat(0));
    try std.testing.expectEqual(.drain, engine.mixBlock(worker, &pending, &samples, pcm.block, .{ .queued = 1 }));
    try std.testing.expectEqual(.idle, engine.mixBlock(worker, &pending, &samples, pcm.block, .{}));
    try std.testing.expectEqual(500, engine.windows(io)[0].?.position);
    token.args = &.{ "sound", "resume" };
    _ = try engine.command(ctx, &token);
    try std.testing.expectEqual(.write, engine.mixBlock(worker, &pending, &samples, 0, .{}));
    try std.testing.expectEqual([2]i32{ 300, -300 }, samples[0]);
}

test "downstream latency does not stop mixing or complete a track before its last frame" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var engine: Engine = .{ .allocator = a };
    defer engine.deinit(io, a);
    var wake: Io.Event = .unset;
    const worker: Worker = .{ .io = io, .gpa = a, .wake = &wake, .paths = .{ .master = "", .root = "" } };
    var frames: [1]pcm.Frame = .{.{ 300, -300 }};
    var clip: pcm.Clip = .{ .frames = &frames, .hz = pcm.rate, .end = 1, .total_frames = 1, .eof = true };
    const item = &engine.tracks[0];
    item.* = .{
        .id = 1,
        .asset = 1,
        .name = try a.dupe(u8, "voice/Effect.wav"),
        .legacy = false,
        .confidential = false,
        .depth = 0,
        .playing = true,
        .loop = false,
        .clip = &clip,
        .trace = .{ .flow = 4, .exchange = 6 },
    };
    const ctx: Context = .{ .io = io, .gpa = a, .wake = &wake, .paths = worker.paths, .trace = .{ .flow = 7 }, .suppress_log = true };
    _ = try engine.command(ctx, &.{ .offset = 0, .raw = "", .kind = .command, .name = "!", .args = &.{ "sound", "load", "voice/effect.wav" } });
    var samples: [pcm.block][2]i32 = @splat(@splat(0));
    var pending: Pending = @splat(.{});
    try std.testing.expectEqual(.wait, engine.mixBlock(worker, &pending, &samples, 2400, .{ .queued = 2048, .available = 0 }));
    try std.testing.expectEqual(.write, engine.mixBlock(worker, &pending, &samples, 2400, .{ .queued = 2048, .available = 1024 }));
    try std.testing.expectEqual([2]i32{ 300, -300 }, samples[0]);
    try std.testing.expectEqual(.drain, engine.mixBlock(worker, &pending, &samples, 3360, .{ .queued = 481, .available = 1024 }));
    try std.testing.expect(try engine.take(io, a, a) == null);
    try std.testing.expectEqual(.idle, engine.mixBlock(worker, &pending, &samples, 3360, .{ .queued = 480, .available = 1024 }));
    var pool = std.heap.ArenaAllocator.init(a);
    defer pool.deinit();
    const end = (try engine.take(io, a, pool.allocator())).?;
    try std.testing.expectEqualStrings("voice/Effect.wav", end.event.refs[0].?);
    try std.testing.expect(!end.event.suppress_log);
    try std.testing.expectEqual(4, end.trace.flow);
    try std.testing.expectEqual(6, end.trace.exchange);
    engine.finish(io, &wake, item, .{ .failure = error.InvalidAudio });
    const note = (try engine.take(io, a, pool.allocator())).?;
    try std.testing.expectEqualStrings("voice/effect.wav", note.event.refs[2].?);
    try std.testing.expect(note.event.suppress_log and !note.event.confidential);
    try std.testing.expectEqual(7, note.trace.flow);
}

test "failed writes belong to submitted tracks, not their replacements or the next ready track" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var engine: Engine = .{ .allocator = a };
    defer engine.deinit(io, a);
    var wake: Io.Event = .unset;
    const ctx: Worker = .{ .io = io, .gpa = a, .wake = &wake, .paths = .{ .master = "", .root = "" } };
    var frames: [600]pcm.Frame = @splat(@splat(0));
    var clips: [2]pcm.Clip = @splat(.{ .frames = &frames, .hz = pcm.rate, .end = 600, .total_frames = null });
    for (&clips, 0..) |*clip, i| engine.tracks[i] = .{
        .id = 1 + i,
        .asset = 1 + i,
        .name = try a.dupe(u8, if (i == 0) "first" else "second"),
        .legacy = false,
        .confidential = false,
        .depth = 0,
        .playing = true,
        .loop = false,
        .clip = clip,
    };
    var samples: [pcm.block][2]i32 = @splat(@splat(0));
    var pending: Pending = @splat(.{});
    try std.testing.expectEqual(.write, engine.mixBlock(ctx, &pending, &samples, 0, .{}));
    engine.tracks[1].?.id = 3;
    clips[1].cursor = 0;
    engine.outputFailure(ctx, pending, error.DeviceFailure);
    var pool = std.heap.ArenaAllocator.init(a);
    defer pool.deinit();
    const note = (try engine.take(io, a, pool.allocator())).?;
    try std.testing.expectEqualStrings("OnSoundError", note.event.id);
    try std.testing.expectEqualStrings("first", note.event.refs[2].?);
    try std.testing.expect(try engine.take(io, a, pool.allocator()) == null);
    try std.testing.expect(engine.tracks[1].?.active());
}

test "mapped sound preloads retain the selected file and each command's callback spelling" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = std.testing.io;
    const a = std.testing.allocator;
    var pool = std.heap.ArenaAllocator.init(a);
    defer pool.deinit();
    const arena = pool.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "prefix/dosdevices");
    try tmp.dir.createDirPath(io, "album/音乐");
    try tmp.dir.createDirPath(io, "pkg");
    try tmp.dir.writeFile(io, .{ .sub_path = "album/音乐/a.wav", .data = pcm.silence });
    for ([_]Bytes{ "prefix/dosdevices/c:", "prefix/dosdevices/d:" }) |link|
        try tmp.dir.symLink(io, "../../album", link, .{ .is_directory = true });
    const prefix = try tmp.dir.realPathFileAlloc(io, "prefix", arena);
    const root = try tmp.dir.realPathFileAlloc(io, "pkg", arena);
    const native = try tmp.dir.realPathFileAlloc(io, "album/音乐/a.wav", arena);
    const alias = try wine.forWine(arena, native, .file);
    const load = "D:\\音乐\\a.wav";
    var access: Access = .{};
    defer access.revoke(a);
    try std.testing.expectEqual(.package, try access.routeFor(io, arena, prefix, load, null));
    try std.testing.expectEqual(.local, try access.routeFor(io, arena, prefix, load, root));
    try std.testing.expect(try access.grant(a, native, .file));
    try std.testing.expectEqual(.selected, try access.routeFor(io, arena, prefix, load, null));
    for ([_]Bytes{ "D:\\音乐\\b.wav", "D:\\音乐\\..\\音乐\\a.wav", "E:\\音乐\\a.wav" }) |other|
        try std.testing.expectEqual(.package, try access.routeFor(io, arena, prefix, other, null));

    var wake: Io.Event = .unset;
    const ctx: Context = .{
        .io = io,
        .gpa = a,
        .wake = &wake,
        .paths = .{ .root = root, .master = root },
        .wine_prefix = prefix,
        .access = &access,
        .continuation = .{ .epoch = access.epoch, .local_origin = true },
    };
    var engine: Engine = .{ .allocator = a };
    defer engine.deinit(io, a);
    const item = &engine.tracks[0];
    item.* = .{
        .id = 1,
        .asset = 1,
        .name = try a.dupe(u8, alias[2..]),
        .route = .selected,
        .legacy = false,
        .depth = 0,
        .confidential = true,
        .playing = true,
        .loop = false,
    };
    var cmd: sakura.Token = .{ .offset = 0, .raw = "", .kind = .command, .name = "!", .args = &.{ "sound", "pause", "c:/音乐/a.wav" } };
    _ = try engine.command(ctx, &cmd);
    try std.testing.expect(item.*.?.paused);
    cmd.args = &.{ "sound", "resume", alias };
    _ = try engine.command(ctx, &cmd);
    try std.testing.expect(!item.*.?.paused);
    cmd.args = &.{ "sound", "load", load };
    _ = try engine.command(ctx, &cmd);
    engine.finish(io, &wake, item, .end);
    const end = (try engine.take(io, a, arena)).?;
    try std.testing.expectEqualStrings("OnSoundStop", end.event.id);
    try std.testing.expectEqualStrings(alias[2..], end.event.refs[0].?);

    // A remap cannot redirect the decoder after the permission check.
    try tmp.dir.deleteFile(io, "prefix/dosdevices/d:");
    const worker: Worker = .{ .io = io, .gpa = a, .wake = &wake, .paths = ctx.paths };
    var slot: ?Decoder = null;
    defer if (slot) |*decoder| decoder.deinit(worker);
    try std.testing.expect(engine.pump(worker, &slot, item));
    try std.testing.expectEqual(800, slot.?.clip.total_frames.?);
    engine.finish(io, &wake, item, .{ .failure = error.InvalidAudio });
    const failure = (try engine.take(io, a, arena)).?;
    try std.testing.expectEqualStrings("OnSoundError", failure.event.id);
    try std.testing.expectEqualStrings(load, failure.event.refs[2].?);
    try std.testing.expect(failure.event.confidential and failure.event.suppress_log);
}

test "selected playback and global controls do not cross private and package scopes" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var alsa = std.DynLib.open("libasound.so.2") catch return error.SkipZigTest;
    defer alsa.close();
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "pkg");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/test", .data = pcm.silence });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.wav", .data = pcm.silence });
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const root = try tmp.dir.realPathFileAlloc(io, "pkg", arena.allocator());
    const path = try tmp.dir.realPathFileAlloc(io, "outside.wav", arena.allocator());
    const alias = try wine.forWine(arena.allocator(), path, .file);
    var access: Access = .{};
    defer access.revoke(a);
    try std.testing.expect(try access.grant(a, path, .file));
    var wake: Io.Event = .unset;
    var engine: Engine = .{};
    defer engine.deinit(io, a);
    const local: Context = .{ .io = io, .gpa = a, .paths = .{ .master = root, .root = root }, .wake = &wake };
    var selected = local;
    selected.access = &access;
    selected.continuation = .{ .epoch = access.epoch, .local_origin = false };
    var cmd: sakura.Token = .{ .offset = 0, .raw = "", .kind = .command, .name = "!", .args = &.{ "sound", "play", "test", "--rate=1", "--window=true" } };
    _ = try engine.command(local, &cmd);
    cmd.args = &.{ "sound", "play", alias, "--rate=1", "--window=true" };
    _ = try engine.command(selected, &cmd);
    cmd.args = &.{ "sound", "pause" };
    _ = try engine.command(selected, &cmd);
    cmd.args = &.{ "sound", "wait" };
    const wait_private = (try engine.command(selected, &cmd)).?;
    const wait_public = (try engine.command(local, &cmd)).?;
    cmd.args = &.{ "sound", "stop" };
    _ = try engine.command(local, &cmd);
    try std.testing.expect(!engine.visible.load(.acquire));
    try std.testing.expect(!engine.waiting(io, wait_public));
    try std.testing.expect(engine.waiting(io, wait_private));
    cmd.args = &.{ "sound", "option", path, "--rate=100" };
    _ = try engine.command(selected, &cmd);
    cmd.args = &.{ "sound", "resume", path };
    _ = try engine.command(selected, &cmd);
    try wake.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
    const note = (try engine.take(io, a, arena.allocator())).?;
    try std.testing.expect(note.receipt != null and !note.receipt.?.local_files and note.event.confidential);
    try std.testing.expectEqualStrings("OnSoundStop", note.event.id);
    try std.testing.expectEqualStrings(alias, note.event.refs[0].?);
    try std.testing.expect(!engine.waiting(io, wait_private));

    var restored = local;
    restored.access = &access;
    restored.local_files = true;
    cmd.args = &.{ "sound", "play", alias, "--rate=1" };
    _ = try engine.command(selected, &cmd);
    cmd.args = &.{ "sound", "wait" };
    const dropped = (try engine.command(selected, &cmd)).?;
    cmd.args = &.{ "sound", "stop", alias[2..] };
    _ = try engine.command(restored, &cmd);
    try std.testing.expect(!engine.waiting(io, dropped));

    // Without a grant, a private drop callback must neither start nor
    // stop a restored SSP track, even via the nameless control forms.
    access.revoke(a);
    cmd.args = &.{ "sound", "play", alias, "--rate=1" };
    _ = try engine.command(selected, &cmd);
    cmd.args = &.{ "sound", "wait" };
    try std.testing.expect(try engine.command(restored, &cmd) == null);
    cmd.args = &.{ "sound", "play", alias, "--rate=1" };
    _ = try engine.command(restored, &cmd);
    cmd.args = &.{ "sound", "pause", path };
    _ = try engine.command(restored, &cmd);
    cmd.args = &.{ "sound", "stop" };
    _ = try engine.command(selected, &cmd);
    _ = try engine.command(local, &cmd);
    cmd.args = &.{ "sound", "wait" };
    try std.testing.expect(try engine.command(selected, &cmd) == null);
    const pending_local = (try engine.command(restored, &cmd)).?;
    cmd.args = &.{ "sound", "stop", path };
    _ = try engine.command(restored, &cmd);
    try std.testing.expect(!engine.waiting(io, pending_local));

    // A picker receipt preserves the callback for a file removed after
    // selection, even when ordinary SSP playback is available too.
    try std.testing.expect(try access.grant(a, path, .file));
    try tmp.dir.deleteFile(io, "outside.wav");
    wake.reset();
    cmd.args = &.{ "sound", "load", alias };
    _ = try engine.command(restored, &cmd);
    try wake.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
    const failure = (try engine.take(io, a, arena.allocator())).?;
    try std.testing.expectEqualStrings("OnSoundError", failure.event.id);
    try std.testing.expectEqualStrings("FileNotFound", failure.event.refs[3].?);
}
