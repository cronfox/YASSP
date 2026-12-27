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

pub const Progress = struct {
    kind: Kind,
    check: bool = false,
    channel: ?*Channel = null,
    files: Bytes = "",
    file: Bytes = "",
    status: u16 = 0,

    fn emit(self: *Progress, io: Io, id: Bytes, refs: []const ?Bytes, started: bool) void {
        const channel = self.channel orelse return;
        // References include untrusted manifest names and downloaded data.
        channel.send(io, .{ .id = id, .refs = refs, .external = true, .update_started = started });
    }

    fn update(self: *Progress, io: Io, comptime suffix: Bytes, first: ?Bytes, second: Bytes, third: ?Bytes) void {
        if (self.check) return;
        const id = if (self.kind == .ghost) "OnUpdate" ++ suffix else "OnUpdateOther" ++ suffix;
        self.emit(io, id, &.{ first, second, third, self.kind.name(), "manual" }, comptime std.mem.eql(u8, suffix, "Begin"));
    }

    pub fn begin(self: *Progress, io: Io, name: Bytes, root: Bytes) void {
        self.update(io, "Begin", name, root, null);
    }

    pub fn ready(self: *Progress, io: Io, count: usize) void {
        if (self.check or count == 0) return;
        var last: [20]u8 = undefined;
        self.update(io, "Ready", number(&last, count - 1), self.files, null);
    }

    pub fn download(self: *Progress, io: Io, index: usize, count: usize) void {
        if (self.check or self.channel == null) return;
        var current: [20]u8 = undefined;
        var last: [20]u8 = undefined;
        self.update(io, ".OnDownloadBegin", self.file, number(&current, index), number(&last, count - 1));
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

    pub fn failure(self: *Progress, io: Io, why: Bytes) void {
        if (self.check) {
            self.emit(io, "OnUpdateCheckFailure", &.{ why, null, null, null, "script" }, false);
        } else {
            // OtherFailure lists published files. The private tree was not swapped.
            self.update(io, "Failure", why, if (self.kind == .ghost) self.file else "", null);
        }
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
            error.InvalidUrl, error.InsecureRedirect => "paramerror",
            error.Canceled => "artificial",
            error.PackageBusy => "executing",
            else => "parse",
        };
    }
};

fn number(buf: *[20]u8, value: usize) Bytes {
    return std.fmt.bufPrint(buf, "{d}", .{value}) catch unreachable;
}
