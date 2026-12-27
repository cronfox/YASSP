//! The worker owns a copy of the confirmed selection. No process, widget,
//! translation or inventory pointers enter the worker's lifetime.
const std = @import("std");
const model = @import("model.zig");
const profile = @import("profile.zig");
const publish = @import("publish.zig");
const update = @import("update.zig");
const events = @import("update/events.zig");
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
    name: Bytes,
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
    owner_name: Bytes,
    kind: n.Kind,
    packages: []Package,
    progress: events.Channel = .{},
    action: Action,
    memory: Arena,
    thread: std.Thread,
    done: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    results: []profile.Result,
    speech: ?live.Command = null,
    headline_result: ?headline.Result = null,
    failure: ?anyerror = null,

    pub fn prepare(io: Io, gpa: Allocator, base: Bytes, exe: Bytes, owner: ?model.Id, owner_name: Bytes, kind: n.Kind, rows: []const *const model.Row) !*Job {
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.memory = .init(gpa);
        errdefer job.memory.deinit();
        const a = job.memory.allocator();
        const packages = try a.alloc(Package, rows.len);
        for (rows, packages) |row, *p| {
            p.* = .{
                .name = try a.dupe(u8, row.entry.pack.name),
                .path = try a.dupe(u8, row.entry.pack.path),
                .inode = row.entry.inode,
                .address = try a.dupe(u8, row.entry.homeurl),
            };
        }
        const results = try a.alloc(profile.Result, rows.len);
        const ghost_name = if (kind == .ghost) "" else try a.dupe(u8, owner_name);
        job.* = .{
            .memory = job.memory,
            .io = io,
            .base = base,
            .exe = exe,
            .owner = owner,
            .owner_name = ghost_name,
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
        self.progress.close(self.io);
        self.thread.join();
    }

    pub fn reserves(self: *const Job, path: Bytes) bool {
        if (self.action != .update) return false;
        for (self.packages) |p| {
            if (model.contains(p.path, path) or model.contains(path, p.path)) return true;
        }
        return false;
    }

    fn fetch(self: *Job, a: Allocator, p: Package, progress: *events.Progress) !usize {
        const stat = try Io.Dir.cwd().statFile(self.io, p.path, .{ .follow_symlinks = false });
        if (stat.kind != .directory or @as(u64, @bitCast(stat.inode)) != p.inode) return error.StaleSelection;
        switch (self.action) {
            .check, .update => return update.run(self.io, a, self.base, p.path, stat.inode, p.address, progress),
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
        const report = self.owner != null and (self.action == .update or self.action == .check);
        const memory = self.memory.allocator();
        var batch: Batch = .{};
        for (self.packages, self.results) |p, *result| {
            // Requests are bounded and serialized. Stop between items, never
            // tear down a thread halfway through a package publication.
            if (self.stop.load(.acquire)) break;
            defer _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
            const a = if (self.action == .headline) self.memory.allocator() else scratch.allocator();
            var progress: events.Progress = .{
                .kind = self.kind,
                .check = self.action == .check,
                .channel = if (report) &self.progress else null,
            };
            if (report) progress.begin(self.io, if (self.kind == .ghost) p.name else self.owner_name, p.path);
            if (self.fetch(a, p, &progress)) |count| {
                result.* = .{ .path = p.path, .status = if (self.action == .check) .checked else .updated, .count = count };
                if (report) {
                    progress.complete(self.io, count);
                    batch.add(memory, self.kind, p.name, .{ .count = count }) catch |err| std.log.warn("update result: {t}", .{err});
                }
            } else |err| {
                result.* = .{ .path = p.path, .status = .failed, .reason = @errorName(err) };
                if (self.failure == null) self.failure = err;
                if (report) {
                    var code: [20]u8 = undefined;
                    const reason = progress.reason(err, &code);
                    progress.failure(self.io, reason);
                    batch.add(memory, self.kind, p.name, .{ .failure = .{ .reason = reason, .file = progress.file } }) catch |e| std.log.warn("update result: {t}", .{e});
                }
            }
        }
        if (report and batch.full.items.len == self.results.len) batch.send(self.io, &self.progress, self.action == .check);
    }
};

const Batch = struct {
    full: std.ArrayList(?Bytes) = .empty,
    short: std.ArrayList(?Bytes) = .empty,

    const Outcome = union(enum) {
        count: usize,
        failure: struct { reason: Bytes, file: Bytes = "" },
    };

    // The two formats share the same bytes after the name and SOH. Copy
    // before the next package resets the worker's manifest arena.
    fn add(self: *Batch, a: Allocator, kind: n.Kind, name: Bytes, outcome: Outcome) !void {
        try self.full.ensureUnusedCapacity(a, 1);
        try self.short.ensureUnusedCapacity(a, 1);
        const entry = switch (outcome) {
            .count => |count| try a.print("{s}\x01{s}\x01OK\x01{d}", .{ name, kind.name(), count }),
            .failure => |failure| try a.print("{s}\x01{s}\x01NG\x01{s}{s}{s}", .{
                name, kind.name(), failure.reason, if (failure.file.len == 0) "" else "\x01", failure.file,
            }),
        };
        self.full.appendAssumeCapacity(entry);
        self.short.appendAssumeCapacity(entry[name.len + 1 ..]);
    }

    fn send(self: Batch, io: Io, channel: *events.Channel, check: bool) void {
        channel.send(io, .{ .id = if (check) "OnUpdateCheckResult" else "OnUpdateResult", .refs = self.short.items, .external = true });
        channel.send(io, .{ .id = if (check) "OnUpdateCheckResultEx" else "OnUpdateResultEx", .refs = self.full.items, .external = true });
        if (!check) channel.send(io, .{ .id = "OnUpdateResultExplorer", .refs = self.short.items, .external = true });
    }
};

test "Explorer reports mixed update success and failure in selection order" {
    var memory = Arena.init(testing.allocator);
    defer memory.deinit();
    var batch: Batch = .{};
    try batch.add(memory.allocator(), .ghost, "alpha", .{ .count = 7 });
    try batch.add(memory.allocator(), .ghost, "beta", .{ .failure = .{ .reason = "timeout" } });
    try batch.add(memory.allocator(), .ghost, "gamma", .{ .count = 0 });
    try testing.expectEqualStrings("ghost\x01OK\x017", batch.short.items[0].?);
    try testing.expectEqualStrings("ghost\x01NG\x01timeout", batch.short.items[1].?);
    try testing.expectEqualStrings("gamma\x01ghost\x01OK\x010", batch.full.items[2].?);
}
