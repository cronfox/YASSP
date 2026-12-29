//! The supervisor parses every request before any disk, network or UI access.
const std = @import("std");
const builtin = @import("builtin");
const testing = std.testing;
const t = @import("../live_types.zig");
const n = @import("types.zig");
const http = @import("../explorer/http.zig");
const nar = @import("../nar.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;

pub const Kind = enum { path, nar, feed, homeurl };
const Progress = union(enum) { starting, received: Bytes, failed: anyerror };

pub const Request = struct {
    kind: Kind,
    value: Bytes,
    status: u16 = 0,
    partial_path: Bytes = "",

    pub fn notePartial(self: *Request, io: std.Io, file: std.Io.File, path: Bytes) void {
        const stat = file.stat(io) catch return;
        if (stat.size != 0) self.partial_path = path;
    }

    pub fn event(self: Request, a: Allocator, scope: u32, progress: Progress) !?t.Event {
        if (self.kind != .nar) return null;
        const id = try a.print("{d}", .{scope});
        const refs: []const ?Bytes = switch (progress) {
            .starting => &.{ self.value, id },
            .received => |path| &.{ path, self.value, id },
            .failed => |err| &.{ self.partial_path, if (err == error.HttpFailure and self.status != 0) try a.print("{d}", .{self.status}) else reason(err), self.value, id },
        };
        return .{
            .id = switch (progress) {
                .starting => "OnURLDropping",
                .received => "OnURLDropped",
                .failed => "OnURLDropFailure",
            },
            .external = true,
            .confidential = true,
            .refs = try a.dupe(?Bytes, refs),
        };
    }
};

/// Do not retry a delivered event or invent a lossy filename. Keep all
/// reference numbers and SOH column boundaries on a legacy wire.
pub fn forRecipient(a: Allocator, event: t.Event, encoding: Bytes) !t.Event {
    if (std.ascii.eqlIgnoreCase(encoding, "UTF-8")) return event;
    var copy: ?[]?Bytes = null;
    for (event.refs, 0..) |ref, index| {
        const value = ref orelse continue;
        var parts = std.mem.splitScalar(u8, value, 1);
        var out: std.ArrayList(u8) = .empty;
        var start: usize = 0;
        while (parts.next()) |part| {
            @import("../charset.zig").check(part, encoding) catch |err| switch (err) {
                error.UnrepresentableCharacter => {
                    const offset = @intFromPtr(part.ptr) - @intFromPtr(value.ptr);
                    try out.appendSlice(a, value[start..offset]);
                    start = offset + part.len;
                },
                else => return err,
            };
        }
        if (start == 0) continue;
        try out.appendSlice(a, value[start..]);
        if (copy == null) copy = try a.dupe(?Bytes, event.refs);
        copy.?[index] = out.items;
    }
    var result = event;
    if (copy) |refs| result.refs = refs;
    return result;
}

fn reason(err: anyerror) Bytes {
    return switch (err) {
        error.Canceled, error.DialogUnavailable => "artificial",
        error.NotFound => "404",
        error.TooManyRedirects => "toomanyredirect",
        error.PackageBusy => "executing",
        error.InvalidUrl, error.InsecureRedirect, error.InvalidRedirect => "paramerror",
        error.NoSpaceLeft, error.WriteFailed, error.AccessDenied => "fileio",
        error.ReadOnlyFileSystem => "readonly",
        else => "timeout",
    };
}

pub fn displayable(value: Bytes) bool {
    return @import("manifest.zig").displayable(value, false);
}

pub fn guess(uri: std.Uri) ?Kind {
    const path = switch (uri.path) {
        .raw => |raw| raw,
        .percent_encoded => |encoded| encoded,
    };
    if (nar.isArchive(path)) return .nar;
    for ([_]Bytes{ ".rss", ".xml", ".atom", ".rdf" }) |ext| if (std.ascii.endsWithIgnoreCase(path, ext)) return .feed;
    if (uri.query == null and uri.fragment == null and
        (std.mem.endsWith(u8, path, "/") or std.mem.endsWith(u8, path, "/updates2.dau") or std.mem.endsWith(u8, path, "/updates.txt"))) return .homeurl;
    return null;
}

pub fn parse(args: []const Bytes) error{InvalidInstallRequest}!Request {
    if (args.len < 2 or args.len > 3) return error.InvalidInstallRequest;
    const value = args[1];
    if (value.len == 0 or !displayable(value)) return error.InvalidInstallRequest;
    if (std.mem.eql(u8, args[0], "path")) {
        if (args.len != 2 or value.len >= std.Io.Dir.max_path_bytes or !std.fs.path.isAbsolute(value) or
            !nar.isArchive(value)) return error.InvalidInstallRequest;
        if (builtin.os.tag == .windows) {
            if (std.fs.path.parsePathWindows(u8, value).kind != .drive_absolute) return error.InvalidInstallRequest;
            var parts = std.mem.tokenizeAny(u8, value[2..], "/\\");
            while (parts.next()) |part| if (!n.component(part)) return error.InvalidInstallRequest;
        }
        return .{ .kind = .path, .value = value };
    }
    if (!std.mem.eql(u8, args[0], "url")) return error.InvalidInstallRequest;
    const uri = http.parse(value) catch return error.InvalidInstallRequest;
    const kind = if (args.len == 2 or args[2].len == 0) guess(uri) orelse Kind.nar else std.meta.stringToEnum(Kind, args[2]) orelse return error.InvalidInstallRequest;
    if (kind == .path or (kind == .homeurl and (uri.query != null or uri.fragment != null))) return error.InvalidInstallRequest;
    return .{ .kind = kind, .value = value };
}

pub fn association(raw: Bytes) bool {
    return std.ascii.startsWithIgnoreCase(raw, "x-ukagaka-link:");
}

pub fn eventLink(a: Allocator, raw: Bytes) !@FieldType(@import("../sstp/discovery.zig").Link, "event") {
    if (raw.len >= std.Io.Dir.max_path_bytes) return error.InvalidLink;
    const link = try @import("../sstp/discovery.zig").parseLink(a, raw);
    if (link != .event or !displayable(link.event.ghost) or !displayable(link.event.info)) return error.InvalidLink;
    return link.event;
}

/// Own only the two values that outlive the IPC packet, not the whole batch.
pub const Names = struct {
    ghost: Bytes = "",
    object: Bytes = "",

    pub fn deinit(self: Names, gpa: Allocator) void {
        gpa.free(self.ghost);
        gpa.free(self.object);
    }

    pub fn remember(self: *Names, gpa: Allocator, ghost: ?Bytes, object: Bytes) !void {
        const last = try gpa.dupe(u8, object);
        errdefer gpa.free(last);
        if (ghost) |name| {
            const next = try gpa.dupe(u8, name);
            gpa.free(self.ghost);
            self.ghost = next;
        }
        gpa.free(self.object);
        self.object = last;
    }

    pub fn complete(self: *Names, gpa: Allocator, items: []const n.Installed) !void {
        if (items.len == 0) return error.InvalidInstallResult;
        var ghost: ?Bytes = null;
        for (items) |item| if (item.kind == .ghost) {
            ghost = item.name;
        };
        try self.remember(gpa, ghost, items[items.len - 1].name);
    }
};

test "script install rejects ambiguous targets before consent and never treats a URL like a local path" {
    const path = if (builtin.os.tag == .windows) "C:/庭/私の.NAR" else "/庭/私の.NAR";
    try testing.expectEqual(.path, (try parse(&.{ "path", path })).kind);
    try testing.expectEqual(.nar, (try parse(&.{ "url", "https://example.org/fetch?id=1" })).kind);
    try testing.expectEqual(.feed, (try parse(&.{ "url", "https://example.org/News.ATOM?q=.nar" })).kind);
    try testing.expectEqual(.homeurl, (try parse(&.{ "url", "https://example.org/ghost/" })).kind);
    try testing.expectEqual(.nar, (try parse(&.{ "url", "https://example.org/", "nar" })).kind);
    for ([_][]const Bytes{
        &.{ "path", "" },                               &.{ "path", "pkg.nar" },                             &.{ "path", "https://example.org/pkg.nar" },
        &.{ "path", path, "nar" },                      &.{ "path", path ++ "\x01x.zip" },                   &.{ "path", path ++ ".exe" },
        &.{ "url", "file:///tmp/pkg.nar" },             &.{ "url", "https://user@example.org/pkg.nar" },     &.{ "url", "https://example.org/\u{202e}evil.nar" },
        &.{ "url", "https://example.org/", "unknown" }, &.{ "url", "https://example.org/?id=1", "homeurl" }, &.{ "url", "https://example.org/", "feed", "nar" },
    }) |args| try testing.expectError(error.InvalidInstallRequest, parse(args));
}

test "script install event links cannot inject headers, target an empty ghost or smuggle a different operation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const link = try eventLink(a, "x-ukagaka-link:type=event&ghost=%E6%A1%9C&info=a%26b%2Bc");
    try testing.expectEqualStrings("桜", link.ghost);
    try testing.expectEqualStrings("a&b+c", link.info);
    for ([_]Bytes{
        "x-ukagaka-link:type=event&ghost=&info=one",                "x-ukagaka-link:type=event&ghost=A%01B&info=two",
        "x-ukagaka-link:type=event&ghost=A&info=bad%0AID%3AOnBoot", "x-ukagaka-link:type=install&url=https%3A%2F%2Fexample.org",
    }) |bad| try testing.expectError(error.InvalidLink, eventLink(a, bad));
}

test "script install reports only the actual partial file on a failed write" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const file = try tmp.dir.createFile(io, "part.nar", .{ .exclusive = true });
    defer file.close(io);
    const path = try tmp.dir.realPathFileAlloc(io, "part.nar", a);
    var req = try parse(&.{ "url", "https://example.org/pkg.nar" });
    req.notePartial(io, file, path);
    const empty = (try req.event(a, 2, .{ .failed = error.NoSpaceLeft })).?;
    try testing.expectEqualStrings("", empty.refs[0].?);
    try file.writeStreamingAll(io, "PK");
    req.notePartial(io, file, path);
    const event = (try req.event(a, 2, .{ .failed = error.NoSpaceLeft })).?;
    try testing.expectEqualDeep(@as([]const ?Bytes, &.{ path, "fileio", "https://example.org/pkg.nar", "2" }), event.refs);
}

test "script install cancellation reports the original URL and scope, never announces a nonexistent download" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const url = "https://example.org/package.nar";
    const request = try parse(&.{ "url", url });
    const failed = (try request.event(arena.allocator(), 17, .{ .failed = error.Canceled })).?;
    try testing.expect(failed.external and failed.confidential);
    try testing.expectEqualStrings("OnURLDropFailure", failed.id);
    try testing.expectEqualDeep(@as([]const ?Bytes, &.{ "", "artificial", url, "17" }), failed.refs);
    var forbidden = request;
    forbidden.status = 403;
    const denied = (try forbidden.event(arena.allocator(), 2, .{ .failed = error.HttpFailure })).?;
    try testing.expectEqualStrings("403", denied.refs[1].?);
    const path = "/tmp/download.nar";
    try testing.expectEqualDeep(@as([]const ?Bytes, &.{ path, url, "17" }), (try request.event(arena.allocator(), 17, .{ .received = path })).?.refs);
    const feed = try parse(&.{ "url", url, "feed" });
    try testing.expect(try feed.event(arena.allocator(), 0, .starting) == null);
}
