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
const calendarEvent = @import("calendar/ical.zig").buildEvent;
const live = @import("live.zig");
const n = @import("../nar/types.zig");
const t = @import("../live_types.zig");
const Bytes = t.Bytes;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const testing = std.testing;

const Package = struct {
    kind: n.Kind,
    rejected: ?anyerror = null,
    occupied: bool = false,
    name: Bytes,
    path: Bytes,
    inode: u64,
    address: Bytes,
};

pub const Action = union(enum) {
    check,
    update,
    create: struct { mode: publish.Mode, output: Bytes },
    dump: @import("../app/assets.zig").Dump,
    headline: headline.Sensor,
    calendar: struct { url: Bytes, name: Bytes },
};

pub const Job = struct {
    trace: @import("../runtime_log.zig").Trace = .{},
    io: Io,
    base: Bytes,
    exe: Bytes,
    owner: ?model.Id,
    owner_name: Bytes,
    kind: n.Kind,
    packages: []Package,
    progress: events.Channel = .{},
    options: events.Options = .{},
    action: Action,
    // Immutable launch-environment storage outlives every job. Only a
    // confirmed Explorer selection may supply this snapshot.
    proxy: ?@import("http.zig").Proxy = null,
    memory: Arena,
    thread: std.Thread,
    done: std.atomic.Value(bool) = .init(false),
    stop: std.atomic.Value(bool) = .init(false),
    results: []profile.Result,
    speech: ?live.Command = null,
    headline_result: ?headline.Result = null,
    headline_depth: u8 = 0,
    failure: ?anyerror = null,
    asset_slot: ?u32 = null,
    asset_depth: u8 = 0,

    pub fn prepare(io: Io, gpa: Allocator, base: Bytes, exe: Bytes, owner: ?model.Id, owner_name: Bytes, kind: n.Kind, rows: []const *const model.Row) !*Job {
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        job.memory = .init(gpa);
        errdefer job.memory.deinit();
        const a = job.memory.allocator();
        const packages = try a.alloc(Package, rows.len);
        for (rows, packages) |row, *p| {
            p.* = .{
                .kind = kind,
                .name = try a.dupe(u8, row.entry.pack.name),
                .path = try a.dupe(u8, row.entry.pack.path),
                .inode = row.entry.inode,
                .address = try a.dupe(u8, row.entry.homeurl),
            };
        }
        const results = try a.alloc(profile.Result, rows.len);
        const ghost_name = try a.dupe(u8, owner_name);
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

    // Never substitute a lossy path that might refer to a different file.
    // Preserve the field position and the actual publication destination.
    fn publicationField(value: Bytes, encoding: Bytes) !Bytes {
        if (std.mem.findAny(u8, value, "\x00\r\n") != null) return "";
        @import("../charset.zig").check(value, encoding) catch |err| switch (err) {
            error.UnrepresentableCharacter => return "",
            else => return err,
        };
        return value;
    }

    /// Only actual NAR/updates2.dau publications have corresponding events.
    /// A ZIP sidecar alone isn't a manifest pair. Never relay output paths
    /// to other Ghosts through the talk observer.
    pub fn publicationEvents(self: *const Job, a: Allocator, created: bool, encoding: Bytes) ![]const t.Event {
        if (self.action != .create or self.failure != null) return &.{};
        const req = self.action.create;
        if (req.mode == .zip) return &.{};
        const notices = try a.alloc(t.Event, if (req.mode == .both) 2 else 1);
        if (req.mode != .nar) notices[0] = .{ .id = if (created) "OnUpdatedataCreated" else "OnUpdatedataCreating", .confidential = true };
        if (req.mode != .manifests) notices[notices.len - 1] = .{
            .id = if (created) "OnNarCreated" else "OnNarCreating",
            .refs = try a.dupe(?Bytes, &.{ try publicationField(self.packages[0].name, encoding), try publicationField(req.output, encoding), self.kind.name() }),
            .confidential = true,
        };
        return notices;
    }

    pub fn start(self: *Job) !void {
        self.trace.log(.info, .update, "job.start", "action={s} source={t} packages={d} test_only={} recovery={} proxy={}", .{ @tagName(self.action), self.options.source, self.packages.len, self.options.test_only, self.options.recovery, self.proxy != null });
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch |err| {
            self.trace.log(.warning, .update, "job.spawn_failed", "error={t}", .{err});
            return err;
        };
    }

    pub fn startCalendar(self: *Job, a: Allocator, name: Bytes, url: Bytes) !t.Event {
        const saved = try self.memory.allocator().dupe(u8, name);
        const begin = try calendarEvent(a, "OnSchedulesenseBegin", &.{saved});
        self.action = .{ .calendar = .{ .url = url, .name = saved } };
        try self.start();
        return begin;
    }

    pub fn calendarResult(self: *const Job, a: Allocator) !t.Event {
        if (self.failure) |failure| {
            const reason_text: Bytes = switch (failure) {
                error.InvalidCalendar, error.CalendarTooLarge => "can't analyze",
                else => "can't download",
            };
            return calendarEvent(a, "OnSchedulesenseFailure", &.{reason_text});
        }
        return calendarEvent(a, "OnSchedulesenseComplete", &.{ self.action.calendar.name, try a.print("{d}", .{self.results[0].count}) });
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
        if (self.action != .update or self.options.test_only) return false;
        for (self.packages) |p| {
            if (p.rejected != null or p.occupied) continue;
            if (model.contains(p.path, path) or model.contains(path, p.path)) return true;
        }
        return false;
    }

    fn fetch(self: *Job, a: Allocator, p: Package, progress: *events.Progress) !usize {
        if (p.rejected) |err| return err;
        try progress.checkpoint(self.io);
        const stat = try Io.Dir.cwd().statFile(self.io, p.path, .{ .follow_symlinks = false });
        if (stat.kind != .directory or @as(u64, @bitCast(stat.inode)) != p.inode) return error.StaleSelection;
        switch (self.action) {
            .check, .update => {
                if (progress.channel != null) progress.begin(self.io, if (p.kind == .ghost) p.name else self.owner_name, p.path);
                return update.run(self.io, a, self.base, p.path, stat.inode, p.address, progress, self.proxy);
            },
            .create => |req| {
                self.trace.log(.verbose, .update, "archive.begin", "mode={t}", .{req.mode});
                try publish.create(self.io, a, p.path, self.kind, req.mode, req.output);
                self.trace.log(.verbose, .update, "archive.published", "mode={t}", .{req.mode});
                return 1;
            },
            .dump => |req| return req.run(self.io, a, self.memory.child_allocator, p.path, &self.stop),
            .calendar => |sensor| return calendar.fetchAddress(self.io, a, self.base, p.path, sensor.url, self.proxy),
            .headline => |sensor| {
                const result = try headline.readSensor(self.io, a, self.exe, sensor, self.proxy);
                self.headline_result = result;
                self.speech = .{ .kind = .headline, .headline_depth = self.headline_depth, .events = try headline.events(a, result), .fallback = try headline.fallback(a, result) };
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
        const clock = @import("../relay.zig").time;
        const started = if (self.options.source != .explorer or self.trace.enabled()) clock(self.io) else 0;
        const deadline = if (self.options.source == .explorer) null else started +| 300_000;
        var recorded: usize = 0;
        var succeeded: usize = 0;
        var total: usize = 0;
        for (self.packages, 1..) |p, index| {
            // Requests are bounded and serialized. Stop between items, never
            // tear down a thread halfway through a package publication.
            if (self.stop.load(.acquire)) {
                self.failure = error.Canceled;
                break;
            }
            defer _ = scratch.reset(.{ .retain_with_limit = 64 * 1024 });
            const a = if (self.action == .headline) self.memory.allocator() else scratch.allocator();
            const result = &self.results[recorded];
            // Rejected selectors belong in the SHIORI batch, never in the
            // profile's persistent list of checked installations.
            if (p.rejected == null) recorded += 1;
            self.trace.log(.verbose, .update, "package.begin", "index={d} occupied={} rejected={}", .{ index, p.occupied, p.rejected != null });
            var progress: events.Progress = .{
                .trace = self.trace,
                .kind = p.kind,
                .check = self.action == .check,
                .options = self.options,
                .occupied = p.occupied,
                .deadline = deadline,
                .channel = if (report) &self.progress else null,
            };
            if (self.fetch(a, p, &progress)) |count| {
                succeeded += 1;
                total += count;
                self.trace.log(.verbose, .update, "package.complete", "index={d} count={d}", .{ index, count });
                result.* = .{ .path = p.path, .status = if (self.action == .check or self.options.test_only or p.occupied) .checked else .updated, .count = count };
                if (report) {
                    progress.complete(self.io, count);
                    batch.add(memory, p.kind, p.name, .{ .count = count }) catch |err| std.log.warn("update result: {t}", .{err});
                }
            } else |err| {
                self.trace.log(.verbose, .update, "package.failed", "index={d} error={t}", .{ index, err });
                result.* = .{ .path = p.path, .status = .failed, .reason = @errorName(err) };
                if (self.failure == null) self.failure = err;
                if (report) {
                    var code: [20]u8 = undefined;
                    const reason = progress.reason(err, &code);
                    progress.failure(self.io, reason);
                    batch.add(memory, p.kind, p.name, .{ .failure = .{ .reason = reason, .file = progress.file } }) catch |e| std.log.warn("update result: {t}", .{e});
                }
            }
        }
        self.results = self.results[0..recorded];
        if (report and batch.full.items.len == self.packages.len) {
            const check = self.action == .check;
            if (self.options.source != .other) self.progress.send(self.io, batch.event(check, false));
            if (self.options.source != .script) self.progress.send(self.io, batch.event(check, true));
            if (!check and self.options.source == .explorer)
                self.progress.send(self.io, .{ .id = "OnUpdateResultExplorer", .refs = batch.short.items, .suppress_log = true });
        }
        if (self.trace.enabled()) {
            const elapsed = if (started != 0) clock(self.io) -| started else 0;
            self.trace.log(if (self.failure == null) .info else .warning, .update, if (self.failure == null) "job.complete" else "job.failed", "action={s} succeeded={d} packages={d} count={d} elapsed_ms={d} result={s}", .{
                @tagName(self.action), succeeded, self.packages.len, total, elapsed, if (self.failure) |err| @errorName(err) else "ok",
            });
        }
    }
};

pub const Batch = struct {
    full: std.ArrayList(?Bytes) = .empty,
    short: std.ArrayList(?Bytes) = .empty,

    const Outcome = union(enum) {
        count: usize,
        failure: struct { reason: Bytes, file: Bytes = "" },
    };

    // The two formats share the same bytes after the name and SOH. Copy
    // before the next package resets the worker's manifest arena.
    pub fn add(self: *Batch, a: Allocator, kind: n.Kind, name: Bytes, outcome: Outcome) !void {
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

    pub fn event(self: Batch, check: bool, extended: bool) t.Event {
        return if (extended)
            .{ .id = if (check) "OnUpdateCheckResultEx" else "OnUpdateResultEx", .refs = self.full.items, .suppress_log = true }
        else
            .{ .id = if (check) "OnUpdateCheckResult" else "OnUpdateResult", .refs = self.short.items, .suppress_log = true };
    }
};

test "calendar sensor job reports the confirmed name, accepted count and download versus parse failures" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = Arena.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const path = "calendar/plugin/dates";
    try tmp.dir.createDirPath(io, path);
    const root = try tmp.dir.realPathFileAlloc(io, path, a);
    const row: model.Row = .{
        .key = "dates",
        .entry = .{ .pack = .{ .name = "Dates", .path = root }, .inode = @bitCast((try tmp.dir.statFile(io, path, .{})).inode) },
    };
    const addr: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try addr.listen(io, .{});
    defer server.deinit(io);
    const url = try a.print("http://127.0.0.1:{d}/data?private", .{server.socket.address.getPort()});
    try tmp.dir.writeFile(io, .{ .sub_path = path ++ "/descript.txt", .data = try a.print("name,Dates\nurl,{s}", .{url}) });
    const Fixture = struct {
        fn serve(s: *Io.net.Server) !void {
            for ([_]Bytes{
                "200 OK\r\n\r\nBEGIN:VCALENDAR\nBEGIN:VEVENT\nDTSTART:20250101\nDTEND:20250103\nSUMMARY:Trip\nEND:VEVENT\nBEGIN:VEVENT\nSTATUS:CANCELLED\nEND:VEVENT\nEND:VCALENDAR\n",
                "200 OK\r\n\r\nnot a calendar",
                "404 Not Found\r\n\r\n",
                "200 OK\r\n\r\nBEGIN:VCALENDAR\nEND:VCALENDAR\n",
            }) |reply| {
                const stream = try s.accept(testing.io);
                defer stream.close(testing.io);
                var buf: [1024]u8 = undefined;
                var reader = stream.reader(testing.io, &buf);
                while ((try reader.interface.takeDelimiterExclusive('\n')).len > 1) {}
                var writer = stream.writer(testing.io, &.{});
                try writer.interface.writeAll("HTTP/1.1 ");
                try writer.interface.writeAll(reply);
            }
        }
    };
    var fixture = try io.concurrent(Fixture.serve, .{&server});
    errdefer _ = fixture.cancel(io) catch {};
    var manager = try @import("../explorer.zig").Manager.init(io, testing.allocator, base, "");
    defer manager.deinit();
    const owner: model.Id = @splat(1);
    for ([_]Bytes{ "1", "can't analyze", "can't download", "0" }, 0..) |expected, i| {
        const job = try Job.prepare(io, testing.allocator, base, "", owner, "Owner", .calendar_plugin, &.{&row});
        defer job.destroy();
        const begin = try job.startCalendar(a, row.entry.pack.name, try calendar.address(io, job.memory.allocator(), root));
        job.thread.join();
        try testing.expectEqualStrings("OnSchedulesenseBegin", begin.id);
        try testing.expectEqual(1, begin.refs.len);
        try testing.expectEqualStrings("Dates", begin.refs[0].?);
        const result = try job.calendarResult(a);
        try testing.expect(!begin.external and !result.external and result.confine_reply);
        if (i == 1 or i == 2) {
            try testing.expectEqualStrings("OnSchedulesenseFailure", result.id);
            try testing.expectEqual(1, result.refs.len);
            try testing.expectEqualStrings(expected, result.refs[0].?);
            try testing.expectError(if (i == 1) error.InvalidCalendar else error.NotFound, manager.finish(a, job));
        } else {
            try testing.expectEqualStrings("OnSchedulesenseComplete", result.id);
            try testing.expectEqualStrings("Dates", result.refs[0].?);
            try testing.expectEqualStrings(expected, result.refs[1].?);
            try manager.finish(a, job);
            try manager.schedules.finish();
        }
        // Explorer can close before networking finishes. The old cache still
        // supplies the owner's schedule after either failure, but not after
        // a successful empty response.
        try testing.expectEqual(owner, manager.schedules.owner.?);
        manager.schedules.read(20250102);
        const read = try manager.schedules.next(a, 1735689600);
        if (i == 3) try testing.expect(read == null) else try testing.expectEqualStrings("Trip", read.?.refs[1].?);
    }
    try fixture.await(io);
}

test "asset publication reports install identifiers and absolute outputs only after successful commit" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const io = testing.io;
    try tmp.dir.createDirPath(io, "pack/ghost/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/ghost/master/descript.txt", .data = "charset,UTF-8\ntype,ghost\nname,Moon" });
    const root = try tmp.dir.realPathFileAlloc(io, "pack", a);
    const file = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "Moon.nar" });
    const stat = try tmp.dir.statFile(io, "pack", .{});
    const row: model.Row = .{ .key = root, .entry = .{ .pack = .{ .name = "Moon", .path = root }, .inode = @bitCast(stat.inode) } };
    for (0..2) |i| {
        const job = try Job.prepare(io, testing.allocator, root, "", null, "", .ghost, &.{&row});
        defer job.destroy();
        job.action = .{ .create = .{ .mode = .both, .output = file } };
        const before = try job.publicationEvents(a, false, "UTF-8");
        try testing.expectEqual(2, before.len);
        try testing.expectEqualStrings("OnUpdatedataCreating", before[0].id);
        try testing.expectEqual(0, before[0].refs.len);
        try testing.expectEqualStrings("OnNarCreating", before[1].id);
        try testing.expectEqualStrings("Moon", before[1].refs[0].?);
        try testing.expectEqualStrings(file, before[1].refs[1].?);
        try testing.expectEqualStrings("ghost", before[1].refs[2].?);
        job.run();
        const after = try job.publicationEvents(a, true, "UTF-8");
        if (i == 0) {
            try tmp.dir.access(io, "Moon.nar", .{});
            try tmp.dir.access(io, "pack/ghost/master/updates2.dau", .{});
            try testing.expectEqual(2, after.len);
            try testing.expectEqualStrings("OnUpdatedataCreated", after[0].id);
            try testing.expectEqualStrings("OnNarCreated", after[1].id);
            try testing.expectEqualStrings(file, after[1].refs[1].?);
            try testing.expect(after[1].confidential);
        } else {
            try testing.expectEqual(error.PathAlreadyExists, job.failure.?);
            try testing.expectEqual(0, after.len);
        }
    }
}

test "asset publication keeps the selected Unicode NAR path when a legacy resident cannot represent it" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "pack/ghost/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/ghost/master/descript.txt", .data = "charset,UTF-8\ntype,ghost\nname,Moon" });
    const root = try tmp.dir.realPathFileAlloc(io, "pack", a);
    const output = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "Moon\u{10000}.nar" });
    const stat = try tmp.dir.statFile(io, "pack", .{});
    const row: model.Row = .{ .key = root, .entry = .{ .pack = .{ .name = "Moon", .path = root }, .inode = @bitCast(stat.inode) } };
    const job = try Job.prepare(io, testing.allocator, root, "", null, "", .ghost, &.{&row});
    defer job.destroy();
    job.action = .{ .create = .{ .mode = .nar, .output = output } };
    var sent: usize = 0;
    var recipient: @import("../shiori/events.zig").Client = .{ .charset = "Shift_JIS", .legacy = "2.5", .context = &sent, .call = struct {
        fn receive(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const count: *usize = @ptrCast(@alignCast(ctx));
            try testing.expect(std.mem.find(u8, frame, if (count.* == 0) "Event: OnNarCreating\r\n" else "Event: OnNarCreated\r\n") != null);
            try testing.expect(std.mem.find(u8, frame, "Reference0: Moon\r\nReference1: \r\nReference2: ghost\r\n") != null);
            count.* += 1;
            return "SHIORI/2.5 204 No Content\r\n\r\n";
        }
    }.receive };
    for (try job.publicationEvents(a, false, recipient.charset)) |event| _ = try recipient.request(a, event);
    job.run();
    try tmp.dir.access(io, "Moon\u{10000}.nar", .{});
    for (try job.publicationEvents(a, true, recipient.charset)) |event| _ = try recipient.request(a, event);
    try testing.expectEqual(2, sent);
    try testing.expectEqualStrings(output, (try job.publicationEvents(a, true, "UTF-8"))[0].refs[1].?);
}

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
