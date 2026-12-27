//! Supervisor side. Only a native menu gesture queues a prompt. Its owner
//! is the exact resident UUID, not a reusable package name or roster index.
const std = @import("std");
const voice = @import("../voice.zig");
const relay = @import("../relay.zig");
const lang = @import("../i18n.zig");
const wx = @import("../ui/wx.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Id = [32]u8;
const Desktop = @This();

pending: ?Prompt = null,
active: ?Prompt = null,
job: ?*voice.Recognition = null,
warning: ?lang.Key = null,

test "offline voice reserves consent across nested native service calls" {
    var state: Desktop = .{};
    const first: Id = @splat('1');
    const next: Id = @splat('2');
    state.request(first, .{ .kind = .open_voice_recognition, .scope = 4 });
    const request_one = state.begin().?;
    // While the first modal is displayed, its pulse services the second Ghost.
    state.request(next, .{ .kind = .open_voice_recognition, .scope = 1 });
    try std.testing.expect(state.begin() == null);
    try std.testing.expect(!state.reserved(.{ .owner = next, .scope = 1, .recognize = true }));
    try std.testing.expect(state.reserved(request_one));
    state.end();
    try std.testing.expect(state.begin() == null);
    state.request(next, .{ .kind = .open_voice_recognition, .scope = 1 });
    try std.testing.expectEqual(next, state.begin().?.owner);
    try std.testing.expect(!state.reserved(request_one));
    state.end();
}

pub fn deinit(self: *Desktop) void {
    if (self.job) |job| job.deinit();
}

pub fn request(self: *Desktop, owner: Id, msg: relay.Notice) void {
    if (msg.kind == .voice_unavailable) {
        self.warning = .voice_synthesis_failed;
        return;
    }
    const recognize = msg.kind == .open_voice_recognition;
    if (recognize) if (self.job) |job| {
        if (std.mem.eql(u8, &owner, &job.owner)) job.cancelled.store(true, .release) else self.warning = .voice_busy;
        return;
    };
    if (self.active != null or self.pending != null) return;
    self.pending = .{ .owner = owner, .scope = msg.scope, .recognize = recognize };
}

// Modal.stop services other residents while consent is pending. Keep the
// reservation through the final ownership check and worker handoff.
pub fn begin(self: *Desktop) ?Prompt {
    const pending = self.pending orelse return null;
    self.active = pending;
    self.pending = null;
    return pending;
}

pub fn reserved(self: *const Desktop, prompt: Prompt) bool {
    return std.meta.eql(self.active orelse return false, prompt) and (!prompt.recognize or self.job == null);
}

pub fn end(self: *Desktop) void {
    self.active = null;
}

pub const Prompt = struct {
    owner: Id,
    scope: u32,
    recognize: bool,

    const Selection = struct {
        a: Allocator,
        path: Bytes = "",

        fn receive(ctx: ?*anyopaque, data: [*c]const u8, len: usize) callconv(.c) c_int {
            const self: *Selection = @ptrCast(@alignCast(ctx.?));
            self.path = self.a.dupe(u8, data[0..len]) catch return 0;
            return 1;
        }
    };

    pub fn consent(self: Prompt, a: Allocator, name: Bytes, pulse: wx.Pulse) !?Bytes {
        const title = if (self.recognize) "YASSP — Vosk" else "YASSP — eSpeak NG";
        const heading = try a.printSentinel("{s}\n\n{s}: {s} (#{d})", .{
            lang.text(if (self.recognize) .voice_recognition_consent else .voice_synthesis_consent), lang.text(.ex_ghost), name, self.scope,
        }, 0);
        var selection = Selection{ .a = a };
        const api = try wx.get();
        const result = api.voice.?(title, heading, lang.text(.cancel), lang.text(.ok), pulse, &selection, if (self.recognize) Selection.receive else null);
        return switch (result) {
            0 => null,
            1 => selection.path,
            else => error.DialogUnavailable,
        };
    }
};

/// Poll on the supervisor thread. Acquire completion before readiness so a
/// fast provider still emits ON before its final word. Cancelled results are
/// never sent, even if decoding won a race with the cancellation request.
pub fn poll(self: *Desktop, a: Allocator, live: bool) !?relay.Notice {
    const job = self.job orelse return null;
    if (!live) job.cancelled.store(true, .release);
    const done = job.done.load(.acquire);
    const cancelled = job.cancelled.load(.acquire);
    if (!cancelled and !job.announced and job.ready.load(.acquire)) {
        job.announced = true;
        return .{ .kind = .voice_begin, .scope = job.scope };
    }
    if (!done) return null;
    defer {
        job.deinit();
        self.job = null;
    }
    if (!live) return null;
    const text = if (cancelled) "" else job.result catch blk: {
        self.warning = .voice_recognition_failed;
        break :blk "";
    };
    if (!job.announced) return null;
    return .{ .kind = .voice_result, .scope = job.scope, .target = try a.dupe(u8, text) };
}
