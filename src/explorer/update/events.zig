//! The updater only borrows the current record until the supervisor has
//! forwarded it. Backpressure bounds memory independently of manifest size.
const std = @import("std");
const t = @import("../../live_types.zig");
const Kind = @import("../../nar/types.zig").Kind;
const Bytes = t.Bytes;
const Io = std.Io;

pub const Channel = struct {
    const State = enum(u8) { empty, ready, closed };
    state: std.atomic.Value(State) = .init(.empty),
    consumed: Io.Event = .unset,
    event: t.Event = undefined,

    pub fn send(self: *Channel, io: Io, event: t.Event) void {
        self.consumed.reset();
        self.event = event;
        // Includes progress, checks and batch summaries. An arbitrary
        // SHIORI or SSTP event with the same ID isn't updater traffic.
        self.event.update_talk = true;
        if (self.state.cmpxchgStrong(.empty, .ready, .release, .monotonic) != null) return;
        self.consumed.waitUncancelable(io);
    }

    /// Supervisor only. The worker owns all slices until release or close.
    pub fn peek(self: *Channel) ?t.Event {
        if (self.state.load(.acquire) != .ready) return null;
        return self.event;
    }

    pub fn release(self: *Channel, io: Io) void {
        self.state.store(.empty, .release);
        self.consumed.set(io);
    }

    pub fn close(self: *Channel, io: Io) void {
        self.state.store(.closed, .release);
        self.consumed.set(io);
    }
};

pub const Options = struct {
    source: enum { explorer, script, other } = .explorer,
    origin1: bool = false,
    test_only: bool = false,
    recovery: bool = false,
};

pub const Progress = struct {
    trace: @import("../../runtime_log.zig").Trace = .{},
    kind: Kind,
    check: bool = false,
    channel: ?*Channel = null,
    files: Bytes = "",
    file: Bytes = "",
    status: u16 = 0,
    options: Options = .{},
    occupied: bool = false,
    deadline: ?u64 = null,

    pub fn checkpoint(self: *const Progress, io: Io) !void {
        if (self.deadline) |limit| {
            if (self.channel) |channel| if (channel.state.load(.acquire) == .closed) return error.Canceled;
            if (@import("../../relay.zig").time(io) >= limit) return error.Timeout;
        }
    }

    fn source(self: *const Progress) Bytes {
        return if (self.options.source == .explorer) "manual" else "script";
    }

    fn emit(self: *Progress, io: Io, id: Bytes, refs: []const ?Bytes, started: bool) void {
        const channel = self.channel orelse return;
        // Manifest names are data for the local handler, not script text.
        channel.send(io, .{ .id = id, .refs = refs, .suppress_log = true, .update_started = started });
    }

    fn update(self: *Progress, io: Io, comptime suffix: Bytes, first: ?Bytes, second: Bytes, third: ?Bytes) void {
        if (self.check) return;
        const id = if (self.kind == .ghost) "OnUpdate" ++ suffix else "OnUpdateOther" ++ suffix;
        self.emit(io, id, &.{ first, second, third, self.kind.name(), self.source() }, comptime std.mem.eql(u8, suffix, "Begin"));
    }

    pub fn begin(self: *Progress, io: Io, name: Bytes, root: Bytes) void {
        self.update(io, "Begin", name, root, null);
    }

    pub fn ready(self: *Progress, io: Io, count: usize) void {
        if (self.check or count == 0) return;
        var last: [20]u8 = undefined;
        self.update(io, "Ready", number(&last, count - 1 + @intFromBool(self.options.origin1)), self.files, null);
    }

    pub fn download(self: *Progress, io: Io, index: usize, count: usize) void {
        if (self.check or self.channel == null) return;
        var current: [20]u8 = undefined;
        var last: [20]u8 = undefined;
        const base: usize = @intFromBool(self.options.origin1);
        self.update(io, ".OnDownloadBegin", self.file, number(&current, index + base), number(&last, count - 1 + base));
    }

    pub fn compare(self: *Progress, io: Io, expected: Bytes, actual: Bytes) bool {
        self.update(io, ".OnMD5CompareBegin", self.file, expected, actual);
        const equal = std.ascii.eqlIgnoreCase(expected, actual);
        // The two Other result events start at Reference1 (UKADOC).
        const file = if (self.kind == .ghost) self.file else null;
        if (equal) self.update(io, ".OnMD5CompareComplete", file, expected, actual) else self.update(io, ".OnMD5CompareFailure", file, expected, actual);
        return equal;
    }

    pub fn complete(self: *Progress, io: Io, count: usize) void {
        const result: Bytes = if (count == 0) "none" else "changed";
        if (self.check) {
            // UKADOC specifies only "script" in Reference4 for Check events.
            self.emit(io, "OnUpdateCheckComplete", &.{ result, self.files, null, self.kind.name(), "script" }, false);
        } else self.update(io, "Complete", result, self.files, null);
    }

    pub fn failed(self: *const Progress, why: Bytes, refs: *[5]?Bytes) t.Event {
        const ghost = self.kind == .ghost;
        // OtherFailure lists published files. The private tree was not swapped.
        refs.* = if (self.check)
            .{ why, null, null, null, "script" }
        else
            .{ why, if (ghost) self.file else "", null, self.kind.name(), self.source() };
        return .{
            .id = if (self.check) "OnUpdateCheckFailure" else if (ghost) "OnUpdateFailure" else "OnUpdateOtherFailure",
            .suppress_log = true,
            .refs = refs,
        };
    }

    pub fn failure(self: *Progress, io: Io, why: Bytes) void {
        var refs: [5]?Bytes = undefined;
        if (self.channel) |channel| channel.send(io, self.failed(why, &refs));
    }

    pub fn reason(self: *Progress, err: anyerror, buffer: *[20]u8) Bytes {
        return switch (err) {
            error.Timeout => "timeout",
            error.NotFound => "404",
            error.HttpFailure => if (self.status != 0) number(buffer, self.status) else "parse",
            error.TooManyRedirects => "toomanyredirect",
            error.HashMismatch, error.Md5Mismatch => "md5 miss",
            error.ReadOnlyFileSystem => "readonly",
            error.NoSpaceLeft, error.AccessDenied, error.PermissionDenied, error.DiskQuota, error.InputOutput => "fileio",
            error.InvalidUrl, error.InsecureRedirect, error.InvalidSelection, error.StaleSelection => "paramerror",
            error.Canceled, error.TermsDeclined, error.Headless, error.DialogUnavailable => "artificial",
            error.PackageBusy, error.PackageInUse => "executing",
            else => "parse",
        };
    }
};

fn number(buf: *[20]u8, value: usize) Bytes {
    return std.fmt.bufPrint(buf, "{d}", .{value}) catch unreachable;
}
