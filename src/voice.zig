//! Spoken text is derived as the player executes, never by scraping balloons
//! (which can contain old dialogue, mirrored scopes and private input).
const std = @import("std");
const t = @import("live_types.zig");
const charset = @import("charset.zig");
const provider = @import("voice/provider.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;

pub const Recognition = @import("voice/recognition.zig").Job;

pub const Feature = enum { synthesis, recognition };

// Only the synchronous OFF dispatch collects replies. Each queued talk has
// already run through translation and owns the fields needed by observers.
// The arena is released together on completion, replacement or teardown.
pub const Replies = struct {
    pub const Talk = struct {
        event: t.Event,
        script: Bytes,
        external: bool,
        depth: u8,
        log_flow: u64 = 0,
        log_exchange: u64 = 0,
    };

    memory: std.heap.ArenaAllocator,
    generation: u64,
    collecting: bool = true,
    due: ?u64 = null,
    talks: std.ArrayList(Talk) = .empty,
    next: usize = 0,
    remaining: usize = @import("ipc.zig").max_payload,

    pub fn enqueue(self: *Replies, ev: t.Event, script: Bytes, external: bool, depth: u8, trace: @import("runtime_log.zig").Trace) !void {
        var size = script.len +| ev.id.len +| ev.sender_type.len;
        for (ev.refs) |ref| if (ref) |value| {
            size +|= value.len;
        };
        if (size > self.remaining) return error.EventChainLimit;
        self.remaining -= size;
        const a = self.memory.allocator();
        const refs = try a.alloc(?Bytes, ev.refs.len);
        for (refs, ev.refs) |*out, ref| out.* = if (ref) |value| try a.dupe(u8, value) else null;
        try self.talks.append(a, .{
            .event = .{
                .id = try a.dupe(u8, ev.id),
                .sender_type = try a.dupe(u8, ev.sender_type),
                .notranslate = ev.notranslate,
                .confidential = ev.confidential,
                .suppress_log = ev.suppress_log,
                .refs = refs,
            },
            .script = try a.dupe(u8, script),
            .external = external,
            .depth = depth,
            .log_flow = trace.flow,
            .log_exchange = trace.exchange,
        });
    }
};

pub fn status(feature: Feature, enabled: bool, startup: bool) t.Event {
    return .{
        .id = if (feature == .synthesis) "OnSpeechSynthesisStatus" else "OnVoiceRecognitionStatus",
        .notify = startup,
        .refs = if (enabled) &.{"1"} else &.{"0"},
    };
}

pub fn word(a: Allocator, scope: u32, text: Bytes, name: Bytes, encoding: Bytes) !?t.Event {
    if (text.len == 0 or text.len > 1024) return null;
    const value = if (std.ascii.eqlIgnoreCase(text, name)) name else text;
    for (value) |c| if (std.ascii.isControl(c)) return null;
    charset.check(value, encoding) catch return null;
    return .{
        .id = "OnVoiceRecognitionWord",
        .refs = try a.dupe(?Bytes, &.{ try std.fmt.allocPrint(a, "{d}", .{scope}), value }),
        .external = true,
        .confidential = true,
        .notranslate = true,
    };
}

pub const Reading = struct {
    enabled: bool = false,
    muted: bool = false,
    pending: std.ArrayList(u8) = .empty,

    pub fn discard(self: *Reading) void {
        self.pending.clearRetainingCapacity();
    }

    pub fn tag(self: *Reading, a: Allocator, args: []const Bytes) !void {
        if (args.len == 0) {
            self.muted = false;
        } else if (std.mem.eql(u8, args[0], "disable")) {
            self.muted = true;
        } else if (args.len == 2 and std.mem.eql(u8, args[0], "alternate")) {
            self.muted = false;
            try self.append(a, args[1]);
            self.muted = true;
        }
    }

    pub fn append(self: *Reading, a: Allocator, bytes: Bytes) !void {
        if (!self.enabled or self.muted) return;
        // Limit queued text independently from display limits, even when
        // scripts erase the page repeatedly during a single step.
        if (bytes.len > 64 * 1024 - self.pending.items.len) return;
        const start = self.pending.items.len;
        try self.pending.appendSlice(a, bytes);
        // eSpeak treats SOH as a command prefix even without SSML.
        for (self.pending.items[start..]) |*c| if (std.ascii.isControl(c.*) and c.* != '\n') {
            c.* = ' ';
        };
    }

    pub fn ready(self: *const Reading) bool {
        const text = self.pending.items;
        if (text.len >= 512) return true;
        if (text.len == 0) return false;
        for ([_]Bytes{ "\n", ".", "!", "?", "。", "！", "？" }) |suffix|
            if (std.mem.endsWith(u8, text, suffix)) return true;
        return false;
    }

    pub fn flush(self: *Reading, a: Allocator, output: anytype) !void {
        if (self.pending.items.len == 0) return;
        defer self.discard();
        try self.pending.append(a, 0);
        try output.speak(self.pending.items[0 .. self.pending.items.len - 1 :0]);
    }
};

// Each resident runs in its own process, so eSpeak's process-wide queue
// belongs to exactly one Ghost. Playback is asynchronous and cancellable.
pub const Synthesis = struct {
    library: provider.Library,
    api: Api,
    is_playing: *const fn () callconv(.c) c_int,
    submitted: bool = false,

    const Api = struct {
        InitializePath: *const fn (?[*:0]const u8) callconv(.c) void,
        Initialize: *const fn (*?*anyopaque) callconv(.c) c_int,
        ClearErrorContext: *const fn (*?*anyopaque) callconv(.c) void,
        InitializeOutput: *const fn (c_int, c_int, ?[*:0]const u8) callconv(.c) c_int,
        SetVoiceByName: *const fn ([*:0]const u8) callconv(.c) c_int,
        Synthesize: *const fn ([*:0]const u8, usize, c_uint, c_int, c_uint, c_uint, ?*c_uint, ?*anyopaque) callconv(.c) c_int,
        Cancel: *const fn () callconv(.c) c_int,
        Synchronize: *const fn () callconv(.c) c_int,
        Terminate: *const fn () callconv(.c) c_int,
    };

    pub fn open(a: Allocator, exe: Bytes, language: Bytes) !Synthesis {
        const lib = try provider.open(a, exe, "libespeak-ng.so.1", "libespeak-ng.dll");
        errdefer lib.close();
        const api = try provider.bind(lib, Api, "espeak_ng_");
        const is_playing = lib.lookup(@FieldType(Synthesis, "is_playing"), "espeak_IsPlaying") orelse return error.NoVoiceProvider;
        // The compatibility espeak_Initialize may exit or ignore errors.
        api.InitializePath(null);
        var context: ?*anyopaque = null;
        defer if (context != null) api.ClearErrorContext(&context);
        if (api.Initialize(&context) != 0) return error.NoVoiceProvider;
        errdefer _ = api.Terminate();
        if (api.InitializeOutput(2, 0, null) != 0) return error.NoVoiceProvider; // ENOUTPUT_MODE_SPEAK_AUDIO
        const voice: [*:0]const u8 = if (std.ascii.startsWithIgnoreCase(language, "ja")) "ja" else if (std.ascii.startsWithIgnoreCase(language, "zh")) "cmn" else "en";
        if (api.SetVoiceByName(voice) != 0) return error.NoVoiceProvider;
        return .{ .library = lib, .api = api, .is_playing = is_playing };
    }

    pub fn speak(self: *Synthesis, bytes: [:0]const u8) !void {
        // UTF-8 only: no SSML, audio URIs or phoneme markup.
        if (self.api.Synthesize(bytes.ptr, bytes.len + 1, 0, 1, 0, 1, null, null) != 0)
            return error.ProviderLost;
        self.submitted = true;
    }

    // Errors opening the audio device can arrive asynchronously. Only
    // collect them when the queue is idle; never wait for speech to finish.
    pub fn healthy(self: *Synthesis) bool {
        if (!self.submitted or self.is_playing() != 0) return true;
        self.submitted = false;
        return self.api.Synchronize() == 0;
    }

    pub fn cancel(self: Synthesis) void {
        _ = self.api.Cancel();
    }

    pub fn deinit(self: Synthesis) void {
        self.cancel();
        _ = self.api.Terminate();
        self.library.close();
    }
};

test {
    _ = Recognition;
}

test "offline voice rejects injected headers, unencodable or empty recognition and preserves name spelling" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const event = (try word(a, 1, "mike", "Mike", "UTF-8")).?;
    try std.testing.expectEqualStrings("Mike", event.refs[1].?);
    try std.testing.expectEqualStrings("1", event.refs[0].?);
    try std.testing.expect(event.external and event.confidential);
    for ([_]Bytes{ "\r\nID: bad", "", "one\x00two", "a\x01b", "日本", "\xff" }) |bad|
        try std.testing.expect(try word(a, 1, bad, "", "ASCII") == null);
}

test "offline voice never interprets embedded commands, drops queued audio on provider loss" {
    var reading = Reading{ .enabled = true };
    defer reading.pending.deinit(std.testing.allocator);
    const Sink = struct {
        fn speak(_: *@This(), bytes: [:0]const u8) !void {
            try std.testing.expectEqualStrings("A X B", bytes);
            return error.ProviderLost;
        }
    };
    var sink = Sink{};
    try reading.append(std.testing.allocator, "A\x01X\x00B");
    try std.testing.expectError(error.ProviderLost, reading.flush(std.testing.allocator, &sink));
    try std.testing.expectEqualStrings("", reading.pending.items);
}
