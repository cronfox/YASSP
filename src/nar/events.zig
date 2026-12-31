const std = @import("std");
const n = @import("types.zig");
const t = @import("../live_types.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;

/// UKADOC defines no references for OnInstallBegin, even for a local file.
pub fn begin(_: Allocator, _: Bytes) !t.Event {
    return .{ .id = "OnInstallBegin" };
}

fn identifier(kind: n.Kind, companion: bool) Bytes {
    if (companion) switch (kind) {
        .calendar_skin => return "calendar.skin",
        .calendar_plugin => return "calendar.plugin",
        else => {},
    };
    return kind.name();
}

fn columns(item: n.Installed) [3]Bytes {
    return .{ identifier(item.kind, item.companion), item.name, item.path };
}

// Only Ex and All use three parallel SOH-delimited lists. The dispatcher
// borrows them synchronously; the common one-item case needs no allocation.
fn dispatchResult(a: Allocator, d: t.Dispatcher, items: []const n.Installed, id: Bytes) !u16 {
    const paths = @import("../wine/paths.zig");
    var one: [1]Bytes = undefined;
    const parts: []Bytes = if (items.len == 1) &one else try a.alloc(Bytes, items.len);
    defer if (items.len != 1) a.free(parts);
    var refs: [3]?Bytes = @splat(null);
    defer if (items.len > 1) {
        for (refs) |ref| if (ref) |value| a.free(value);
    };
    var converted: usize = 0;
    defer for (parts[0..converted], items[0..converted]) |path, item| {
        if (path.ptr != item.path.ptr) a.free(path);
    };
    inline for (0..3) |i| {
        for (items, parts) |item, *part| {
            part.* = columns(item)[i];
            if (i == 2 and d.wine_shiori) {
                part.* = try paths.forWine(a, item.path, .folder);
                converted += 1;
            }
        }
        refs[i] = if (items.len == 1) parts[0] else try std.mem.join(a, "\x01", parts);
    }
    return (try d.send(a, .{ .id = id, .refs = &refs })).status;
}

pub fn success(a: Allocator, d: t.Dispatcher, result: n.Result) !void {
    const items = result.items;
    // SSP 2.9.53 omits BaseID on Ex but still asks the legacy handler
    // after either No Content or Bad Request.
    const status = try dispatchResult(a, d, items, "OnInstallCompleteEx");
    if (status != 204 and status != 400) return;
    const first = items[0];
    const refs = [_]?Bytes{
        identifier(first.kind, first.companion),
        first.name,
        if (items.len > 1) items[1].name else null,
    };
    _ = try d.send(a, .{ .id = "OnInstallComplete", .refs = refs[0..@min(3, items.len + 1)] });
}

/// The caller supplies the successful batch, even for a single dropped NAR.
pub fn completeAll(a: Allocator, d: t.Dispatcher, result: n.Result) !void {
    if (result.items.len == 0) return;
    _ = try dispatchResult(a, d, result.items, "OnInstallCompleteAll");
}

fn target(a: Allocator, d: t.Dispatcher, id: Bytes, item: n.Item) !void {
    _ = try d.send(a, .{ .id = id, .refs = &.{ item.accept, identifier(item.kind, item.companion), item.name } });
}

pub fn refuse(a: Allocator, d: t.Dispatcher, item: n.Item) !void {
    try target(a, d, "OnInstallRefuse", item);
}

pub fn reroute(a: Allocator, d: t.Dispatcher, item: n.Item) !void {
    try target(a, d, "OnInstallReroute", item);
}

/// SHIORI failure codes, also used across the installer IPC boundary.
pub fn reason(err: anyerror) Bytes {
    return switch (err) {
        error.MissingInstallTxt, error.InvalidInstallTxt, error.UnknownInstallType, error.InvalidPackage, error.UnsafePath => "invalid type",
        error.Canceled, error.TermsDeclined => "artificial",
        error.ZipEncryptionUnsupported => "password",
        error.ZipUnsupportedFlags,
        error.ZipMultiDiskUnsupported,
        error.ZipTooLarge,
        error.ZipSpecialFile,
        error.ZipBadFilename,
        error.ZipPathCollision,
        error.UnsupportedCompressionMethod,
        => "unsupported",
        // Include malformed central/local headers reported directly by std.zip.
        else => if (std.mem.startsWith(u8, @errorName(err), "Zip")) "extraction" else "unsupported",
    };
}

pub fn failed(a: Allocator, d: t.Dispatcher, why: Bytes) !void {
    _ = try d.send(a, .{ .id = "OnInstallFailure", .refs = &.{why} });
}

pub fn failure(a: Allocator, d: t.Dispatcher, err: anyerror, expected: ?Bytes) !void {
    if (err == error.InstallRefused) {
        _ = try d.send(a, .{ .id = "OnInstallRefuse", .refs = &.{expected} });
        return;
    }
    try failed(a, d, reason(err));
}

// Check borrowed references at dispatch time, before the call returns.
const Trace = struct {
    expected: []const t.Event,
    status: u16 = 204,

    fn dispatcher(self: *Trace) t.Dispatcher {
        return .{ .context = self, .call = capture };
    }

    fn capture(ctx: *anyopaque, _: Allocator, event: t.Event) !t.Answer {
        const self: *Trace = @ptrCast(@alignCast(ctx));
        if (self.expected.len == 0) return error.UnexpectedEvent;
        try std.testing.expectEqualDeep(self.expected[0], event);
        self.expected = self.expected[1..];
        return .{ .status = self.status };
    }

    fn end(self: Trace) !void {
        try std.testing.expectEqual(0, self.expected.len);
    }
};

const single: n.Result = .{ .items = &.{
    .{ .kind = .shell, .name = "夏服", .path = "/ghost/g/shell/summer", .replaced = true },
} };
const single_ex: t.Event = .{
    .id = "OnInstallCompleteEx",
    .refs = &.{ "shell", "夏服", "/ghost/g/shell/summer" },
};

test "install begin omits the private source path; handled completion and server errors do not fall back" {
    const a = std.testing.allocator;
    try std.testing.expectEqualDeep(t.Event{ .id = "OnInstallBegin" }, try begin(a, "/private/home/test.nar"));
    for ([_]u16{ 200, 500 }) |status| {
        var trace = Trace{ .status = status, .expected = &.{single_ex} };
        try success(a, trace.dispatcher(), single);
        try trace.end();
    }
}

test "a single drop falls back from Ex on 204 or 400 before the separate final completion" {
    const drop: n.Result = .{ .items = &.{
        .{ .kind = .supplement, .name = "Extra data", .path = "/ghost/g/ghost/master", .replaced = false },
    } };
    const refs = &.{ "supplement", "Extra data", "/ghost/g/ghost/master" };
    for ([_]u16{ 204, 400 }) |status| {
        var trace = Trace{ .status = status, .expected = &.{
            .{ .id = "OnInstallCompleteEx", .refs = refs },
            .{ .id = "OnInstallComplete", .refs = &.{ "supplement", "Extra data" } },
        } };
        try success(std.testing.allocator, trace.dispatcher(), drop);
        try trace.end();
        trace.expected = &.{.{ .id = "OnInstallCompleteAll", .refs = refs }};
        try completeAll(std.testing.allocator, trace.dispatcher(), drop);
        try trace.end();
    }
}

test "one bundled archive reports aligned SOH columns and at most two legacy names, never CompleteAll" {
    const bundle: n.Result = .{ .items = &.{
        .{ .kind = .ghost, .name = "Moon", .path = "/ghost/m", .replaced = false },
        .{ .kind = .balloon, .companion = true, .name = "Cloud", .path = "/balloon/c", .replaced = false },
        .{ .kind = .calendar_plugin, .companion = true, .name = "Week", .path = "/calendar/plugin/w", .replaced = true },
        .{ .kind = .calendar_skin, .companion = true, .name = "Sky", .path = "/calendar/skin/s", .replaced = false },
    } };
    var trace = Trace{ .expected = &.{
        .{ .id = "OnInstallCompleteEx", .refs = &.{
            "ghost\x01balloon\x01calendar.plugin\x01calendar.skin",
            "Moon\x01Cloud\x01Week\x01Sky",
            "/ghost/m\x01/balloon/c\x01/calendar/plugin/w\x01/calendar/skin/s",
        } },
        .{ .id = "OnInstallComplete", .refs = &.{ "ghost", "Moon", "Cloud" } },
    } };
    try success(std.testing.allocator, trace.dispatcher(), bundle);
    try trace.end();
}

test "multiple successful drops have one separate final completion retaining main calendar identifiers" {
    const drops: n.Result = .{ .items = &.{
        .{ .kind = .calendar_skin, .name = "Grey", .path = "/calendar/skin/g", .replaced = false },
        .{ .kind = .calendar_plugin, .name = "Work", .path = "/calendar/plugin/w", .replaced = false },
    } };
    var trace = Trace{ .expected = &.{.{ .id = "OnInstallCompleteAll", .refs = &.{
        "calendar skin\x01calendar plugin", "Grey\x01Work", "/calendar/skin/g\x01/calendar/plugin/w",
    } }} };
    try completeAll(std.testing.allocator, trace.dispatcher(), drops);
    try trace.end();
}

test "refusal and rerouting name the requested Ghost and item, without a failure fallback" {
    const item: n.Item = .{ .accept = "Sun", .kind = .supplement, .name = "Songs", .source = "/staging" };
    var trace = Trace{ .expected = &.{
        .{ .id = "OnInstallRefuse", .refs = &.{ "Sun", "supplement", "Songs" } },
        .{ .id = "OnInstallReroute", .refs = &.{ "Sun", "supplement", "Songs" } },
        .{ .id = "OnInstallRefuse", .refs = &.{"Sun"} },
    } };
    const a = std.testing.allocator;
    const d = trace.dispatcher();
    try refuse(a, d, item);
    try reroute(a, d, item);
    try failure(a, d, error.InstallRefused, "Sun");
    try trace.end();
}

test "failure reports the SHIORI reason, not an internal error name or a guessed rejection" {
    const cases = [_]struct { err: anyerror, why: Bytes }{
        .{ .err = error.MissingInstallTxt, .why = "invalid type" },
        .{ .err = error.InvalidInstallTxt, .why = "invalid type" },
        .{ .err = error.UnknownInstallType, .why = "invalid type" },
        .{ .err = error.InvalidPackage, .why = "invalid type" },
        .{ .err = error.ZipMismatchCrc32, .why = "extraction" },
        .{ .err = error.ZipNoEndRecord, .why = "extraction" },
        .{ .err = error.ZipEncryptionUnsupported, .why = "password" },
        .{ .err = error.UnsupportedCompressionMethod, .why = "unsupported" },
        .{ .err = error.Canceled, .why = "artificial" },
        .{ .err = error.AmbiguousTarget, .why = "unsupported" },
    };
    for (cases) |case| {
        var trace = Trace{ .expected = &.{.{ .id = "OnInstallFailure", .refs = &.{case.why} }} };
        try failure(std.testing.allocator, trace.dispatcher(), case.err, null);
        try trace.end();
    }
}
