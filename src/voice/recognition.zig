//! One explicitly selected local utterance. No live source, conversion
//! process, model download, temporary file or transcript cache.
const std = @import("std");
const builtin = @import("builtin");
const provider = @import("provider.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const windows = builtin.os.tag == .windows;
const max_pcm = 10 * 16000 * 2;

fn localFile(path: Bytes, comptime win: bool) bool {
    if (!std.ascii.endsWithIgnoreCase(path, ".wav") or std.mem.findAny(u8, path, "\x00\r\n") != null or
        !std.unicode.utf8ValidateSlice(path)) return false;
    if (win) return std.fs.path.parsePathWindows(u8, path).kind == .drive_absolute and
        std.mem.findScalar(u8, path[2..], ':') == null;
    return std.fs.path.isAbsolutePosix(path) and !std.mem.startsWith(u8, path, "//");
}

extern "kernel32" fn GetDriveTypeW([*:0]const u16) callconv(.winapi) c_uint;

fn load(io: Io, a: Allocator, path: Bytes) ![]u8 {
    if (!localFile(path, windows)) return error.InvalidVoiceFile;
    if (windows) {
        const root = [_:0]u16{ path[0], ':', '\\' };
        switch (GetDriveTypeW(&root)) {
            2, 3, 5, 6 => {},
            else => return error.InvalidVoiceFile,
        }
    }
    const dir = Io.Dir.cwd();
    if ((try dir.statFile(io, path, .{ .follow_symlinks = false })).kind != .file) return error.InvalidVoiceFile;
    const file: Io.File = if (builtin.os.tag == .linux) .{
        .handle = try std.posix.openat(dir.handle, path, .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true }, 0),
        .flags = .{ .nonblocking = true },
    } else try dir.openFile(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size < 44 or stat.size > max_pcm + 65536) return error.InvalidVoiceFile;
    const data = try a.alloc(u8, @intCast(stat.size));
    errdefer a.free(data);
    if (try file.readPositionalAll(io, data, 0) != data.len) return error.InvalidVoiceFile;
    return data;
}

fn pcm(wav: Bytes) !Bytes {
    if (wav.len < 44 or !std.mem.eql(u8, wav[0..4], "RIFF") or
        std.mem.readInt(u32, wav[4..8], .little) != wav.len - 8 or
        !std.mem.eql(u8, wav[8..12], "WAVE")) return error.InvalidVoiceFile;
    var rest = wav[12..];
    var format = false;
    while (rest.len >= 8) {
        const len: usize = std.mem.readInt(u32, rest[4..8], .little);
        if (len > rest.len - 8 or len + (len & 1) > rest.len - 8) return error.InvalidVoiceFile;
        const body = rest[8..][0..len];
        if (std.mem.eql(u8, rest[0..4], "fmt ")) {
            // PCM, mono, 16 kHz, 32000 bytes/sec, block align 2, 16 bits.
            if (format or !std.mem.startsWith(u8, body, "\x01\x00\x01\x00\x80\x3e\x00\x00\x00\x7d\x00\x00\x02\x00\x10\x00"))
                return error.InvalidVoiceFile;
            format = true;
        } else if (std.mem.eql(u8, rest[0..4], "data")) {
            if (!format or len == 0 or len > max_pcm or len % 2 != 0) return error.InvalidVoiceFile;
            return body;
        }
        rest = rest[8 + len + (len & 1) ..];
    }
    return error.InvalidVoiceFile;
}

fn transcript(a: Allocator, json: Bytes) !Bytes {
    if (json.len > 8192) return error.NoWord;
    const result = try std.json.parseFromSliceLeaky(struct { text: Bytes = "" }, a, json, .{ .ignore_unknown_fields = true });
    const word = std.mem.trim(u8, result.text, " \t");
    if (word.len == 0 or word.len > 1024) return error.NoWord;
    for (word) |c| if (std.ascii.isControl(c)) return error.NoWord;
    return word;
}

const Api = struct {
    set_log_level: *const fn (c_int) callconv(.c) void,
    model_new: *const fn ([*:0]const u8) callconv(.c) ?*anyopaque,
    model_free: *const fn (*anyopaque) callconv(.c) void,
    recognizer_new: *const fn (*anyopaque, f32) callconv(.c) ?*anyopaque,
    recognizer_free: *const fn (*anyopaque) callconv(.c) void,
    recognizer_accept_waveform: *const fn (*anyopaque, [*]const u8, c_int) callconv(.c) c_int,
    recognizer_final_result: *const fn (*anyopaque) callconv(.c) ?[*:0]const u8,
};

pub const Job = struct {
    io: Io,
    gpa: Allocator,
    exe: Bytes,
    path: Bytes,
    owner: [32]u8,
    scope: u32,
    thread: std.Thread,
    announced: bool = false,
    ready: std.atomic.Value(bool) = .init(false),
    done: std.atomic.Value(bool) = .init(false),
    cancelled: std.atomic.Value(bool) = .init(false),
    result: anyerror!Bytes = error.NoWord,

    pub fn start(io: Io, gpa: Allocator, exe: Bytes, path: Bytes, owner: [32]u8, scope: u32) !*Job {
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.* = .{ .io = io, .gpa = gpa, .exe = exe, .path = try gpa.dupe(u8, path), .owner = owner, .scope = scope, .thread = undefined };
        errdefer gpa.free(job.path);
        job.thread = try std.Thread.spawn(.{}, run, .{job});
        return job;
    }

    pub fn deinit(self: *Job) void {
        self.cancelled.store(true, .release);
        self.thread.join();
        if (self.result) |text| self.gpa.free(text) else |_| {}
        self.gpa.free(self.path);
        self.gpa.destroy(self);
    }

    fn run(self: *Job) void {
        self.result = self.recognize();
        self.done.store(true, .release);
    }

    fn recognize(self: *Job) !Bytes {
        var arena = std.heap.ArenaAllocator.init(self.gpa);
        defer arena.deinit();
        const a = arena.allocator();
        const file = try load(self.io, a, self.path);
        defer @memset(file, 0);
        const samples = try pcm(file);
        if (self.cancelled.load(.acquire)) return error.Cancelled;
        const lib = try provider.open(a, self.exe, "libvosk.so", "libvosk.dll");
        defer lib.close();
        const api = try provider.bind(lib, Api, "vosk_");
        api.set_log_level(-1);
        const path: [*:0]const u8 = if (windows)
            (try std.fs.path.joinZ(a, &.{ std.fs.path.dirname(self.exe) orelse return error.NoVoiceProvider, "vosk-model" })).ptr
        else
            "/usr/share/vosk/model";
        const model = api.model_new(path) orelse return error.NoVoiceProvider;
        defer api.model_free(model);
        const recognizer = api.recognizer_new(model, 16000) orelse return error.NoVoiceProvider;
        defer api.recognizer_free(recognizer);
        self.ready.store(true, .release);
        var offset: usize = 0;
        while (offset < samples.len) {
            if (self.cancelled.load(.acquire)) return error.Cancelled;
            const chunk = samples[offset..][0..@min(samples.len - offset, 8000)];
            if (api.recognizer_accept_waveform(recognizer, chunk.ptr, @intCast(chunk.len)) < 0)
                return error.ProviderLost;
            offset += chunk.len;
        }
        const json = api.recognizer_final_result(recognizer) orelse return error.ProviderLost;
        // Result aliases provider storage until the recognizer is destroyed.
        return self.gpa.dupe(u8, try transcript(a, std.mem.span(json)));
    }
};

test "offline voice only accepts a bounded mono 16-bit PCM WAV with aligned chunks" {
    const header = "RIFF\x30\x00\x00\x00WAVEfmt \x10\x00\x00\x00\x01\x00\x01\x00\x80\x3e\x00\x00\x00\x7d\x00\x00\x02\x00\x10\x00";
    const samples = header ++ "JUNK\x01\x00\x00\x00x\x00data\x02\x00\x00\x00\x01\x02";
    try std.testing.expectEqualStrings("\x01\x02", try pcm(samples));
    try std.testing.expectError(error.InvalidVoiceFile, pcm(samples[0 .. samples.len - 1]));
    for ([_]usize{ 0, 4, 12, 20, 22, 24, 34, 40, 50 }) |index| {
        var corrupt = samples.*;
        corrupt[index] = 0xff;
        try std.testing.expectError(error.InvalidVoiceFile, pcm(&corrupt));
    }
    try std.testing.expect(!localFile("\\\\server\\share\\secret.wav", true));
    try std.testing.expect(!localFile("http://example.com/speech.wav", false));
    try std.testing.expect(!localFile("../secret.wav", false));
    try std.testing.expect(localFile("/home/test/word.wav", false));
}

test "offline voice does not turn a malformed local file into an active recognizer" {
    const a = std.testing.allocator;
    const io = std.testing.io;
    var temp = std.testing.tmpDir(.{});
    defer temp.cleanup();
    try temp.dir.writeFile(io, .{ .sub_path = "bad.wav", .data = "malformed" });
    const path = try temp.dir.realPathFileAlloc(io, "bad.wav", a);
    defer a.free(path);
    var job = Job{ .path = path, .gpa = a, .io = io, .owner = @splat('0'), .scope = 0, .exe = "", .thread = undefined };
    job.run();
    try std.testing.expectError(error.InvalidVoiceFile, job.result);
    try std.testing.expect(!job.ready.load(.acquire));
}

test "offline voice parses only a completed Vosk transcript and never a partial or silent result" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try std.testing.expectEqualStrings("こんにちは", try transcript(a, "{\"text\":\" こんにちは \"}"));
    try std.testing.expectError(error.NoWord, transcript(a, "{\"partial\":\"test\"}"));
    try std.testing.expectError(error.NoWord, transcript(a, "{\"text\":\" \"}"));
}
