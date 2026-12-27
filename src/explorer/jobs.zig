//! The worker owns a copy of the confirmed selection. No process, widget,
//! translation or inventory pointers enter the worker's lifetime.
const std = @import("std");
const model = @import("model.zig");
const profile = @import("profile.zig");
const publish = @import("publish.zig");
const update = @import("update.zig");
const headline = @import("headline.zig");
const calendar = @import("calendar.zig");
const live = @import("live.zig");
const n = @import("../nar/types.zig");
const t = @import("../live_types.zig");
const Bytes = t.Bytes;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const testing = std.testing;

const Package = struct {
    path: Bytes,
    inode: u64,
    address: Bytes,
};

pub const Action = union(enum) {
    check,
    update,
    create: struct { mode: publish.Mode, output: Bytes },
    headline: headline.Sensor,
    calendar: Bytes,
};

pub const Job = struct {
    io: Io,
    base: Bytes,
    exe: Bytes,
    owner: ?model.Id,
    kind: n.Kind,
    packages: []const Package,
    action: Action,
    memory: Arena,
    thread: std.Thread,
    done: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    results: []profile.Result,
    speech: ?live.Command = null,
    headline_result: ?headline.Result = null,
    failure: ?anyerror = null,

    pub fn prepare(io: Io, gpa: Allocator, base: Bytes, exe: Bytes, owner: ?model.Id, kind: n.Kind, rows: []const *const model.Row) !*Job {
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.memory = .init(gpa);
        errdefer job.memory.deinit();
        const a = job.memory.allocator();
        const packages = try a.alloc(Package, rows.len);
        for (rows, packages) |row, *p| {
            p.* = .{
                .path = try a.dupe(u8, row.entry.pack.path),
                .inode = row.entry.inode,
                .address = try a.dupe(u8, row.entry.homeurl),
            };
        }
        const results = try a.alloc(profile.Result, rows.len);
        job.* = .{
            .memory = job.memory,
            .io = io,
            .base = base,
            .exe = exe,
            .owner = owner,
            .kind = kind,
            .packages = packages,
            .action = undefined,
            .thread = undefined,
            .results = results,
        };
        return job;
    }

    pub fn start(self: *Job, action: Action) !void {
        self.action = action;
        self.thread = try std.Thread.spawn(.{}, run, .{self});
    }

    pub fn destroy(self: *Job) void {
        const gpa = self.memory.child_allocator;
        self.memory.deinit();
        gpa.destroy(self);
    }

    pub fn join(self: *Job) void {
        self.stop.store(true, .release);
        self.thread.join();
    }

    pub fn reserves(self: *const Job, path: Bytes) bool {
        if (self.action != .update) return false;
        for (self.packages) |p| {
            if (model.contains(p.path, path) or model.contains(path, p.path)) return true;
        }
        return false;
    }

    fn fetch(self: *Job, a: Allocator, p: Package) !usize {
        const stat = try Io.Dir.cwd().statFile(self.io, p.path, .{ .follow_symlinks = false });
        if (stat.kind != .directory or @as(u64, @bitCast(stat.inode)) != p.inode) return error.StaleSelection;
        switch (self.action) {
            .check, .update => return update.run(self.io, a, self.base, p.path, stat.inode, self.kind, p.address, self.action == .check),
            .create => |req| {
                try publish.create(self.io, a, p.path, self.kind, req.mode, req.output);
                return 1;
            },
            .calendar => |url| return calendar.fetchAddress(self.io, a, self.base, p.path, url),
            .headline => |sensor| {
                const result = try headline.readSensor(self.io, a, self.exe, sensor);
                self.headline_result = result;
                self.speech = .{ .kind = .headline, .events = try headline.events(a, result), .fallback = try headline.fallback(a, result) };
                return result.items.len;
            },
        }
    }

    fn run(self: *Job) void {
        defer self.done.store(true, .release);
        var scratch = Arena.init(self.memory.child_allocator);
        defer scratch.deinit();
        for (self.packages, self.results) |p, *result| {
            // Requests are bounded and serialized. Stop between items, never
            // tear down a thread halfway through a package publication.
            if (self.stop.load(.acquire)) break;
            defer _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
            const a = if (self.action == .headline) self.memory.allocator() else scratch.allocator();
            const count = self.fetch(a, p) catch |err| {
                result.* = .{ .path = p.path, .status = .failed, .reason = @errorName(err) };
                if (self.failure == null) self.failure = err;
                continue;
            };
            result.* = .{ .path = p.path, .status = if (self.action == .check) .checked else .updated, .count = count };
        }
    }
};

fn reason(name: Bytes) Bytes {
    for ([_]struct { Bytes, Bytes }{
        .{ "Timeout", "timeout" },       .{ "NotFound", "404" },         .{ "TooManyRedirects", "toomanyredirect" },
        .{ "HashMismatch", "md5 miss" }, .{ "Md5Mismatch", "md5 miss" }, .{ "ReadOnlyFileSystem", "readonly" },
        .{ "NoSpaceLeft", "fileio" },    .{ "AccessDenied", "fileio" },  .{ "PermissionDenied", "fileio" },
    }) |pair| if (std.mem.eql(u8, name, pair[0])) return pair[1];
    return "parse";
}

pub fn summary(a: Allocator, kind: n.Kind, results: []const profile.Result) !t.Event {
    const refs = try a.alloc(?Bytes, results.len);
    for (results, refs) |result, *ref| {
        ref.* = if (result.status == .failed)
            try std.fmt.allocPrint(a, "{s}\x01NG\x01{s}", .{ kind.name(), reason(result.reason) })
        else
            try std.fmt.allocPrint(a, "{s}\x01OK\x01{d}", .{ kind.name(), result.count });
    }
    return .{ .id = "OnUpdateResultExplorer", .refs = refs };
}

test "Explorer reports mixed update success and failure in selection order" {
    var memory = Arena.init(testing.allocator);
    defer memory.deinit();
    const event = try summary(memory.allocator(), .ghost, &.{
        .{ .path = "alpha", .status = .updated, .count = 7 },
        .{ .path = "beta", .status = .failed, .reason = "Timeout" },
        .{ .path = "gamma", .status = .updated },
    });
    try testing.expectEqualStrings("ghost\x01OK\x017", event.refs[0].?);
    try testing.expectEqualStrings("ghost\x01NG\x01timeout", event.refs[1].?);
    try testing.expectEqualStrings("ghost\x01OK\x010", event.refs[2].?);
}
