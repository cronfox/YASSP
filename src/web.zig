//! Session admits only local requests. Workers never invoke SHIORI.
//! Intermediate replies borrow their arena until the interpreter
//! acknowledges them; terminal delivery owns the entire job.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const mem = std.mem;
const testing = std.testing;
const Arena = std.heap.ArenaAllocator;
const Allocator = mem.Allocator;
const Bytes = []const u8;
const t = @import("live_types.zig");
const Traffic = @import("balloon/traffic.zig");
const relay = @import("relay.zig");
const request = @import("web/request.zig");
const transport = @import("web/transport.zig");
const charset = @import("charset.zig");
const feed = @import("explorer/headline/feed.zig");
const http = @import("explorer/http.zig");
const Ghost = @import("ghost.zig").Ghost;

fn save(io: Io, root: Bytes, master: Bytes, name: Bytes, body: Bytes, refresh: bool) !void {
    const options: Io.Dir.OpenOptions = .{ .follow_symlinks = false };
    const package = try Io.Dir.openDirAbsolute(io, root, options);
    defer package.close(io);
    const ghost = try package.openDir(io, std.fs.path.basename(std.fs.path.dirname(master) orelse return error.UnsafePath), options);
    defer ghost.close(io);
    const dir = try ghost.openDir(io, std.fs.path.basename(master), options);
    defer dir.close(io);
    dir.createDir(io, "var", .default_dir) catch |err| if (err != error.PathAlreadyExists) return err;
    const dest = try dir.openDir(io, "var", options);
    defer dest.close(io);
    const permissions: Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
    var tmp = try dest.createFileAtomic(io, name, .{ .replace = refresh, .permissions = permissions });
    defer tmp.deinit(io);
    try tmp.file.writePositionalAll(io, body, 0);
    if (!refresh) return tmp.link(io);
    // Only a Ghost's explicit --file can refresh an existing cache entry.
    // Rename the completed download, never truncate or follow the old path.
    const old = dest.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return tmp.link(io),
        else => return err,
    };
    if (old.kind != .file or old.nlink != 1 or
        (builtin.os.tag == .windows and @backingInt(old.permissions) & 0x400 != 0)) return error.UnsafePath;
    try tmp.replace(io);
}

fn inlineText(a: Allocator, raw: Bytes, encoding: Bytes) !Bytes {
    const decoded = try charset.decode(a, raw, encoding);
    if (mem.findScalar(u8, decoded, 0) != null) return error.InvalidEncoding;
    if (mem.findAny(u8, decoded, "\r\n") == null) return decoded;
    const text = try a.alloc(u8, decoded.len);
    var n: usize = 0;
    for (decoded, 0..) |c, i| {
        if (c == '\n' and i != 0 and decoded[i - 1] == '\r') continue;
        text[n] = if (c == '\n' or c == '\r') 1 else c;
        n += 1;
    }
    return text[0..n];
}

fn event(a: Allocator, id: Bytes, refs: []const ?Bytes) !t.Event {
    // The script chooses the callback. Downloaded content is private
    // reference data, never the event ID or a fallback script.
    return .{ .id = id, .refs = try a.dupe(?Bytes, refs), .confidential = true };
}

fn rssRefs(a: Allocator, url: Bytes, raw: Bytes) ![]const ?Bytes {
    const data = if (mem.startsWith(u8, raw, "\u{feff}")) raw[3..] else raw;
    const xml = try charset.decode(a, data, try feed.encoding(data));
    const items = try feed.parse(a, xml, try http.parse(url), 128);
    const refs = try a.alloc(?Bytes, items.len);
    for (items, refs) |item, *ref| {
        ref.* = try mem.join(a, "\x01", &.{ item.title, item.url, item.date, item.author, item.summary });
    }
    return refs;
}

const Kind = enum { success, failure, progress };

fn callback(a: Allocator, req: request.Request, kind: Kind) !Bytes {
    if (mem.startsWith(u8, req.id, "On")) return switch (kind) {
        .success => req.id,
        .failure => mem.concat(a, u8, &.{ req.id, "Failure" }),
        .progress => mem.concat(a, u8, &.{ req.id, "Progress" }),
    };
    return switch (kind) {
        .success => if (req.rss) "OnExecuteRSSComplete" else "OnExecuteHTTPComplete",
        .failure => if (req.rss) "OnExecuteRSSFailure" else "OnExecuteHTTPFailure",
        .progress => "OnExecuteHTTPProgress",
    };
}

fn httpEvent(a: Allocator, req: request.Request, kind: Kind, code: Bytes, content: Bytes, headers: Bytes) !t.Event {
    const method: Bytes = switch (req.method) {
        .GET => "get",
        .POST => "post",
        .HEAD => "head",
        .PUT => "put",
        .DELETE => "delete",
        else => unreachable,
    };
    return event(a, try callback(a, req, kind), &.{ method, req.id, req.url, content, code, "", headers });
}

fn representable(ev: t.Event, encoding: Bytes) bool {
    for (ev.refs) |ref| if (ref) |text| {
        if (mem.findAny(u8, text, "\r\n\x00") != null) return false;
        charset.check(text, encoding) catch return false;
    };
    return true;
}

const Transfer = *const fn (*Job, Bytes) anyerror!void;

pub const Job = struct {
    trace: @import("runtime_log.zig").Trace = .{},
    memory: Arena,
    request: request.Request,
    command: Bytes = "",
    scope: u32 = 0,
    total: std.atomic.Value(u32) = .init(0),
    received: std.atomic.Value(u32) = .init(0),
    response: transport.Response = .{},
    path: Bytes = "",
    id: u32 = 0,
    depth: u8 = 0,
    web_depth: u8 = 0,
    generation: u64 = 0,
    bridge: *relay.Bridge = undefined,
    // These strings belong to the resident launch, not the replaceable
    // presentation descriptor that supplied them.
    root: Bytes = "",
    master: Bytes = "",
    encoding: Bytes = "UTF-8",
    future: ?Io.Future(anyerror!t.Event) = null,
    started: u64 = 0,
    last: std.atomic.Value(u64) = .init(0),
    reason: ?Bytes = null,
    // Worker-side processing errors can turn a 2xx response into a failure.
    // The interpreter reads this only after joining the worker.
    response_failure: ?Bytes = null,
    reported_timeout: bool = false,
    done: Io.Event = .unset,
    pending: Io.Event = .unset,
    ack: Io.Event = .unset,
    interim: t.Event = undefined,
    bytes: std.ArrayList(u8) = .empty,
    next_progress: usize = 1,

    fn destroy(self: *Job) void {
        const bridge = self.bridge;
        if (self.future) |*task| _ = task.cancel(bridge.io) catch {};
        self.bytes.deinit(bridge.gpa);
        self.memory.deinit();
        bridge.gpa.destroy(self);
    }

    fn ssl(self: *const Job, a: Allocator) !t.Event {
        const r = self.response;
        // Keep the certificate slots empty rather than misrepresenting the
        // request's host as the peer's subject or issuer.
        return event(a, if (self.request.rss) "OnExecuteRSS_SSLInfo" else "OnExecuteHTTPSSLInfo", &.{ self.request.id, self.request.url, try a.print("{d}", .{r.status}), r.version, r.cipher, "", "", "", "", "" });
    }

    fn failed(self: *Job, a: Allocator, reason: Bytes) !t.Event {
        self.response_failure = reason;
        return httpEvent(a, self.request, .failure, reason, "", "");
    }

    fn traceDelivery(self: *const Job, now: u64) void {
        const token = self.trace.token();
        if (token == 0) return;
        const status = self.response.status;
        const success = self.response_failure == null and status >= 200 and status < 300;
        var buf: [128]u8 = undefined;
        const detail = std.fmt.bufPrint(&buf, "job={d} method={t} rss={} result={s}", .{
            self.id, self.request.method, self.request.rss, self.response_failure orelse if (success) "ok" else "http",
        }) catch return;
        self.trace.write(token, .{
            .category = .network,
            .level = if (success) .info else .warning,
            .event = if (success) "request.complete" else "request.failed",
            .detail = detail,
            .status = status,
            .request_bytes = if (status != 0) @intCast(self.request.body.len) else 0,
            .response_bytes = self.received.load(.monotonic),
            .elapsed_us = if (self.started != 0) (now -| self.started) *| 1000 else 0,
        });
    }

    fn progress(self: *const Job, a: Allocator, body: Bytes) !t.Event {
        const content = if (self.request.filename != null) self.path else if (self.request.rss) "" else inlineText(a, body, self.request.encoding) catch "";
        return httpEvent(a, self.request, .progress, try a.print("{d}", .{self.response.status}), content, self.response.headers);
    }

    fn complete(self: *Job, a: Allocator, body: Bytes, encoding: Bytes) !t.Event {
        const status = self.response.status;
        const success = status >= 200 and status < 300;
        const req = self.request;
        const code = try a.print("{d}", .{status});
        const headers = self.response.headers;
        if (req.rss and success) {
            const refs = rssRefs(a, req.url, body) catch return self.failed(a, "parse");
            const ev = try event(a, try callback(a, req, .success), refs);
            if (!representable(ev, encoding)) return self.failed(a, "parse");
            self.trace.log(.verbose, .network, "rss.parsed", "job={d} items={d}", .{ self.id, refs.len });
            return ev;
        }
        var content: Bytes = "";
        if (req.filename) |name| {
            if (success) {
                charset.check(self.path, encoding) catch return self.failed(a, "fileio");
                save(self.bridge.io, self.root, self.master, name, body, req.explicit_file) catch |err| {
                    self.trace.log(.verbose, .network, "file.failed", "job={d} error={t}", .{ self.id, err });
                    return self.failed(a, "fileio");
                };
                self.trace.log(.verbose, .network, "file.saved", "job={d} bytes={d}", .{ self.id, body.len });
                content = self.path;
            }
        } else if (!req.rss) {
            content = inlineText(a, body, req.encoding) catch {
                if (success) return self.failed(a, "parse");
                return httpEvent(a, req, .failure, code, "", "");
            };
        }
        const ev = try httpEvent(a, req, if (success) .success else .failure, code, content, headers);
        if (!representable(ev, encoding)) return self.failed(a, if (success) "parse" else code);
        return ev;
    }

    fn publish(self: *Job, ev: t.Event) !void {
        if (!representable(ev, self.encoding)) {
            self.trace.log(.verbose, .network, "interim.skipped", "job={d} reason=encoding", .{self.id});
            return;
        }
        const io = self.bridge.io;
        self.interim = ev;
        self.ack.reset();
        self.pending.set(io);
        self.bridge.wake.set(io);
        try self.ack.wait(io);
        self.last.store(relay.time(io), .release);
    }

    pub fn head(self: *Job, response: transport.Response) !void {
        self.response = response;
        self.total.store(std.math.cast(u32, response.content_length orelse 0) orelse 0, .monotonic);
        const now = relay.time(self.bridge.io);
        self.last.store(now, .release);
        self.trace.log(.verbose, .network, "response.head", "job={d} status={d} tls={} length={?d} elapsed_ms={d}", .{ self.id, response.status, response.version.len != 0, response.content_length, now -| self.started });
        switch (response.status) {
            300...303, 305, 307, 308 => self.trace.log(.verbose, .network, "redirect.blocked", "job={d} status={d}", .{ self.id, response.status }),
            else => {},
        }
        if (response.version.len != 0) try self.publish(try self.ssl(self.memory.allocator()));
    }

    pub fn data(self: *Job, bytes: Bytes) !void {
        self.last.store(relay.time(self.bridge.io), .release);
        if (self.bytes.items.len + bytes.len > self.request.limit()) return error.StreamTooLong;
        try self.bytes.appendSlice(self.bridge.gpa, bytes);
        self.received.store(@intCast(self.bytes.items.len), .monotonic);
        if (self.bytes.items.len >= self.next_progress) {
            self.next_progress = self.bytes.items.len + self.request.limit() / 16;
            self.trace.log(.verbose, .network, "response.progress", "job={d} received={d} total={?d} notify={}", .{ self.id, self.bytes.items.len, self.response.content_length, self.request.progress });
            if (!self.request.progress) return;
            var scratch = Arena.init(self.bridge.gpa);
            defer scratch.deinit();
            try self.publish(try self.progress(scratch.allocator(), self.bytes.items));
        }
    }

    fn launch(self: *Job, exe: Bytes, transfer: Transfer) void {
        const io = self.bridge.io;
        self.started = relay.time(io);
        self.last.store(self.started, .release);
        self.trace.log(.info, .network, "request.start", "job={d} method={t} rss={} sync={} timeout_s={d} body_bytes={d} limit={d}", .{ self.id, self.request.method, self.request.rss, self.request.sync, self.request.timeout, self.request.body.len, self.request.limit() });
        self.future = io.concurrent(Job.run, .{ self, exe, transfer }) catch |err| {
            self.trace.log(.verbose, .network, "worker.failed", "job={d} error={t}", .{ self.id, err });
            self.reason = "network";
            return;
        };
    }

    fn worker(self: *Job, exe: Bytes) anyerror!void {
        try transport.run(self.bridge.io, self.memory.allocator(), exe, self.command, self);
    }

    fn run(self: *Job, exe: Bytes, transfer: Transfer) anyerror!t.Event {
        defer {
            self.done.set(self.bridge.io);
            self.bridge.wake.set(self.bridge.io);
        }
        transfer(self, exe) catch |err| {
            self.trace.log(.verbose, .network, "worker.failed", "job={d} error={t}", .{ self.id, err });
            return err;
        };
        if (self.trace.verbose()) self.trace.log(.verbose, .network, "transfer.end", "job={d} bytes={d} elapsed_ms={d}", .{ self.id, self.bytes.items.len, relay.time(self.bridge.io) -| self.started });
        return self.complete(self.memory.allocator(), self.bytes.items, self.encoding);
    }

    // A callback can itself wait for a synchronous request. Other jobs
    // must not interrupt its presentation, even if they finish first.
    fn canDeliver(self: *const Job, playback: Playback) bool {
        if (!self.request.sync) return playback.depth == 0 and !playback.defer_async;
        return playback.depth == 0 or self.web_depth == playback.depth;
    }

    fn deadline(self: *const Job) u64 {
        return self.last.load(.acquire) +| @as(u64, self.request.timeout) * 1000;
    }
};

pub const Playback = struct {
    generation: u64,
    depth: u8 = 0,
    defer_async: bool = false,
};

pub const Delivery = struct {
    job: *Job,
    event: t.Event,
    terminal: bool,
    depth: u8,
    sync: bool,

    pub fn finish(self: Delivery) void {
        if (self.terminal) return self.job.destroy();
        if (self.job.reported_timeout) return;
        self.job.pending.reset();
        self.job.ack.set(self.job.bridge.io);
    }
};

test "Balloon web counters follow only active jobs, respect nodescript and stop on completion" {
    var job = Job{ .memory = Arena.init(testing.allocator), .request = .{ .method = .GET, .rss = false, .url = "http://example.org/" }, .scope = 5 };
    defer job.memory.deinit();
    var manager: Manager = .{};
    manager.jobs[2] = &job;
    try testing.expect(manager.downloads()[2] == null);
    job.started = 1;
    job.received.store(12, .monotonic);
    job.total.store(48, .monotonic);
    const progress = manager.downloads()[2].?;
    try testing.expectEqual(5, progress.scope);
    try testing.expectEqual(12, progress.current.?);
    try testing.expectEqual(48, progress.total);
    job.request.nodescript = true;
    try testing.expect(manager.downloads()[2] == null);
    job.request.nodescript = false;
    job.done.set(testing.io);
    try testing.expect(manager.downloads()[2] == null);
}

pub const Manager = struct {
    trace: @import("runtime_log.zig").Trace = .{},
    transfer: Transfer = Job.worker,
    jobs: [@typeInfo(Traffic.Downloads).array.len]?*Job = @splat(null),
    serial: u32 = 0,

    pub fn deinit(self: *Manager) void {
        for (&self.jobs) |*slot| if (slot.*) |job| {
            job.trace.log(.notice, .network, "request.discarded", "job={d} received={d}", .{ job.id, job.received.load(.monotonic) });
            job.destroy();
            slot.* = null;
        };
    }

    pub fn turnPage(self: *Manager, previous: u64, current: u64) void {
        for (self.jobs) |slot| if (slot) |job| {
            if (job.request.sync and job.generation == previous) job.generation = current;
        };
    }

    pub fn waiting(self: *const Manager, generation: u64, web_depth: u8) bool {
        for (self.jobs) |slot| if (slot) |job| {
            if (job.request.sync and job.generation == generation and job.web_depth == web_depth) return true;
        };
        return false;
    }

    pub fn next(self: *const Manager, playback: Playback) ?u64 {
        var due: ?u64 = null;
        for (self.jobs) |slot| if (slot) |job| {
            if (job.reason == null and job.request.sync and playback.generation != job.generation) return 0;
            if (job.reason != null or job.pending.isSet() or job.done.isSet()) {
                if (job.canDeliver(playback)) return 0;
                continue;
            }
            due = @min(due orelse std.math.maxInt(u64), job.deadline());
        };
        return due;
    }

    pub fn downloads(self: *const Manager) Traffic.Downloads {
        var status: Traffic.Downloads = @splat(null);
        for (self.jobs, &status) |entry, *out| {
            const job = entry orelse continue;
            if (job.started == 0 or job.request.nodescript or job.reason != null or job.done.isSet()) continue;
            out.* = .{ .scope = job.scope, .current = job.received.load(.monotonic), .total = job.total.load(.monotonic) };
        }
        return status;
    }

    pub fn start(self: *Manager, a: Allocator, bridge: *relay.Bridge, ghost: *const Ghost, generation: u64, scope: u32, depth: u8, args: []const Bytes, exe: Bytes, web_depth: u8) !?t.Event {
        var memory = Arena.init(bridge.gpa);
        var moved = false;
        defer if (!moved) memory.deinit();
        const owner = memory.allocator();
        const command = try relay.encode(owner, args);
        const req = transport.decode(owner, command) catch |err| {
            var invalid = request.basic(args);
            self.trace.log(.warning, .network, "request.invalid", "method={t} rss={} error={t}", .{ invalid.method, invalid.rss, err });
            if (request.commandTarget(owner, invalid.url)) |_| {} else |_| invalid.url = "";
            return try httpEvent(a, invalid, .failure, "paramerror", "", "");
        };
        const slot = for (&self.jobs) |*slot| {
            if (slot.* == null) break slot;
        } else {
            self.trace.log(.warning, .network, "request.busy", "method={t} rss={}", .{ req.method, req.rss });
            var busy = request.basic(args);
            busy.url = try a.dupe(u8, req.url);
            return try httpEvent(a, busy, .failure, "executing", "", "");
        };
        const path = if (req.filename) |name| try std.fs.path.join(owner, &.{ ghost.master, "var", name }) else "";
        const job = try bridge.gpa.create(Job);
        self.serial +%= 1;
        job.* = .{
            .memory = memory,
            .trace = self.trace,
            .request = req,
            .command = command,
            .scope = scope,
            .path = path,
            .id = self.serial,
            .generation = generation,
            .depth = depth,
            .web_depth = web_depth,
            .bridge = bridge,
            .root = ghost.root,
            .master = ghost.master,
            .encoding = ghost.charset,
        };
        moved = true;
        slot.* = job;
        job.launch(exe, self.transfer);
        return null;
    }

    pub fn poll(self: *Manager, a: Allocator, now: u64, playback: Playback) !?Delivery {
        for (&self.jobs) |*slot| {
            const job = slot.* orelse continue;
            const playing = !job.canDeliver(playback);
            const io = job.bridge.io;
            const stale = job.request.sync and job.generation != playback.generation;
            if (stale) {
                if (job.reason == null) job.trace.log(.verbose, .network, "request.stale", "job={d}", .{job.id});
                job.reason = "artificial";
            }
            if (job.reason == null and job.pending.isSet()) {
                if (playing) continue;
                return .{ .job = job, .event = job.interim, .terminal = false, .depth = job.depth, .sync = job.request.sync };
            }
            if (job.reason == null and !job.done.isSet()) {
                if (now < job.deadline()) continue;
                job.reason = "timeout";
                job.trace.log(.verbose, .network, "request.deadline", "job={d} timeout_s={d}", .{ job.id, job.request.timeout });
            }
            // A previous reply can still be displaying. Keep this event in
            // its owning job but enforce cancellation and deadlines even then.
            if (playing) {
                if (job.reason != null) {
                    if (job.future) |*task| _ = task.cancel(io) catch {};
                    job.future = null;
                }
                continue;
            }
            var answer: ?t.Event = null;
            if (job.future) |*task| {
                if (job.reason != null) {
                    _ = task.cancel(io) catch {};
                } else {
                    answer = task.await(io) catch |err| blk: {
                        job.reason = switch (err) {
                            error.Timeout => "timeout",
                            error.AccessDenied => "artificial",
                            error.StreamTooLong => "toolarge",
                            else => "network",
                        };
                        break :blk null;
                    };
                }
                job.future = null;
            }
            if (!job.reported_timeout and job.reason != null and mem.eql(u8, job.reason.?, "timeout")) {
                const heavy = try event(a, "OnNetworkHeavy", &.{ try a.print("{d}", .{job.request.timeout}), try a.print("{d}", .{(now -| job.started) / 1000}) });
                job.reported_timeout = true;
                job.trace.log(.verbose, .network, "request.timeout", "job={d} elapsed_ms={d} received={d}", .{ job.id, now -| job.started, job.received.load(.monotonic) });
                return .{ .job = job, .event = heavy, .terminal = false, .depth = job.depth, .sync = job.request.sync };
            }
            slot.* = null;
            errdefer job.destroy();
            var ev = answer orelse try job.failed(a, job.reason.?);
            ev.notify = stale;
            job.traceDelivery(now);
            return .{ .job = job, .event = ev, .terminal = true, .depth = job.depth, .sync = job.request.sync and !stale };
        }
        return null;
    }
};

fn expectLocalPrivate(ev: t.Event) !void {
    try testing.expect(!ev.external and ev.confidential);
    try testing.expectEqualStrings("internal", ev.sender_type);
}

test "web HTTP and RSS deliver safe complete failure progress and SSL references" {
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var job: Job = .{ .memory = Arena.init(testing.allocator), .request = try request.parse(a, &.{ "http-get", "https://news.example/", "--sync=OnRead", "--nofile", "--progress-notify" }) };
    defer job.memory.deinit();
    job.response = .{ .status = 200, .headers = "X-Info: ok\x01Content-Type: text/plain", .version = "TLSv1.3", .cipher = "AES_256_GCM_SHA384" };
    const body = "line\r\nID: OnClose\rnext\nlast";
    const completed = try job.complete(a, body, "UTF-8");
    try testing.expectEqualStrings("OnRead", completed.id);
    try expectLocalPrivate(completed);
    try testing.expectEqualStrings("line\x01ID: OnClose\x01next\x01last", completed.refs[3].?);
    try testing.expectEqualStrings("200", completed.refs[4].?);
    try testing.expectEqualStrings("", completed.refs[5].?);
    try testing.expectEqualStrings(job.response.headers, completed.refs[6].?);
    const progress = try job.progress(a, body);
    try expectLocalPrivate(progress);
    try testing.expectEqualStrings("OnReadProgress", progress.id);
    job.response.status = 404;
    const ssl = try job.ssl(a);
    try expectLocalPrivate(ssl);
    try testing.expectEqualStrings("OnExecuteHTTPSSLInfo", ssl.id);
    try testing.expectEqualStrings("404", ssl.refs[2].?);
    try testing.expectEqualStrings("TLSv1.3", ssl.refs[3].?);
    try testing.expectEqualStrings("OnReadFailure", (try job.complete(a, "not found", "UTF-8")).id);
    job.request = try request.parse(a, &.{ "rss-get", "https://news.example/feed" });
    try testing.expectEqualStrings("OnExecuteRSS_SSLInfo", (try job.ssl(a)).id);
    try expectLocalPrivate(try job.progress(a, "<feed>"));
    job.response.status = 200;
    const feed_event = try job.complete(a, "<feed><entry><title>A</title><link href='/1'/><updated>2025-04-05T06:07:08Z</updated><author><name>Me</name></author><summary>Hi</summary></entry></feed>", "UTF-8");
    try testing.expectEqualStrings("OnExecuteRSSComplete", feed_event.id);
    try expectLocalPrivate(feed_event);
    try testing.expectEqualStrings("A\x01https://news.example/1\x012025,4,5,6,7,8\x01Me\x01Hi", feed_event.refs[0].?);
    const failure = try job.complete(a, "<!DOCTYPE rss><rss/>", "UTF-8");
    try testing.expectEqualStrings("OnExecuteRSSFailure", failure.id);
    try expectLocalPrivate(failure);
    try testing.expectEqualStrings("parse", failure.refs[4].?);
}

test "web cancellation while an interpreter progress callback borrows a partial response frees it without a late completion" {
    const Download = struct {
        fn run(job: *Job, _: Bytes) anyerror!void {
            try job.head(.{ .status = 200 });
            try job.data("a\r\nb");
        }
    };
    const io = testing.io;
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var bridge: relay.Bridge = .{ .io = io, .gpa = testing.allocator, .jobs = undefined, .config = undefined };
    var manager: Manager = .{ .transfer = Download.run };
    defer manager.deinit();
    try testing.expect(try manager.start(a, &bridge, &test_ghost, 0, 0, 1, &.{ "http-get", "https://news.example/", "--progress-notify", "--nofile" }, "", 0) == null);
    const job = manager.jobs[0].?;
    try job.pending.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
    const progress = (try manager.poll(a, relay.time(io), .{ .generation = 0 })).?;
    try testing.expectEqualStrings("OnExecuteHTTPProgress", progress.event.id);
    try testing.expectEqualStrings("a\x01b", progress.event.refs[3].?);
    // A replacement generation invalidates the sync wait before the next tick.
    progress.finish();
    const result = (try manager.poll(a, relay.time(io), .{ .generation = 1 })).?;
    defer result.finish();
    try testing.expectEqualStrings("OnExecuteHTTPFailure", result.event.id);
    try testing.expectEqualStrings("artificial", result.event.refs[4].?);
    try testing.expect(result.event.notify and !result.sync);
    try expectLocalPrivate(result.event);
    try testing.expect(try manager.poll(a, relay.time(io), .{ .generation = 1 }) == null);
}

test "web idle timeout cancels the stalled job and reports elapsed seconds before releasing its script" {
    const Stall = struct {
        fn run(io: Io, gate: *Io.Event) anyerror!t.Event {
            try gate.wait(io);
            return error.Unexpected;
        }
    };
    const io = testing.io;
    var gate: Io.Event = .unset;
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var bridge: relay.Bridge = .{ .io = io, .gpa = testing.allocator, .jobs = undefined, .config = undefined };
    var manager: Manager = .{};
    defer manager.deinit();
    const job = try testing.allocator.create(Job);
    job.* = .{ .bridge = &bridge, .memory = Arena.init(testing.allocator), .request = try request.parse(a, &.{ "http-get", "https://news.example/", "--sync=OnSlow", "--timeout=2" }), .started = 10 };
    manager.jobs[0] = job;
    job.future = try io.concurrent(Stall.run, .{ io, &gate });
    job.last.store(1010, .release);
    try testing.expect(try manager.poll(a, 2010, .{ .generation = 0 }) == null);
    try testing.expect(manager.waiting(0, 0));
    const heavy = (try manager.poll(a, 3010, .{ .generation = 0 })).?;
    try testing.expectEqualStrings("OnNetworkHeavy", heavy.event.id);
    try expectLocalPrivate(heavy.event);
    try testing.expectEqualStrings("2", heavy.event.refs[0].?);
    try testing.expectEqualStrings("3", heavy.event.refs[1].?);
    heavy.finish();
    try testing.expect(try manager.poll(a, 3010, .{ .generation = 0, .depth = 1 }) == null);
    const result = (try manager.poll(a, 3010, .{ .generation = 0 })).?;
    defer result.finish();
    try testing.expectEqualStrings("OnSlowFailure", result.event.id);
    try expectLocalPrivate(result.event);
    try testing.expectEqualStrings("timeout", result.event.refs[4].?);
    try testing.expect(!manager.waiting(0, 0));
}

const test_ghost: Ghost = .{
    .root = "",
    .master = "",
    .name = "First",
    .sakura = "A",
    .kero = "",
    .dll = "",
    .shell = "",
    .default_surface = 0,
    .charset = "UTF-8",
    .alpha = null,
};

test "web starts HTTP and RSS without publishing request details even when headless" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    // A missing executable exercises real launch failure without contacting any server.
    const exe = try std.fs.path.join(a, &.{ try tmp.dir.realPathFileAlloc(io, ".", a), "missing.exe" });
    var journal = @import("runtime_log.zig").Journal.init(io, testing.allocator, .{ .enabled = true, .verbose = true });
    defer journal.deinit();
    var bridge: relay.Bridge = .{ .io = io, .gpa = testing.allocator, .jobs = .empty, .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false } };
    defer bridge.deinit();
    var manager: Manager = .{};
    defer manager.deinit();
    for ([_]Bytes{ "http-get", "rss-get" }, [_]bool{ false, true }) |method, headless| {
        bridge.config.headless = headless;
        const initiating = journal.begin();
        manager.trace = initiating;
        try testing.expect(try manager.start(a, &bridge, &test_ghost, 1, 0, 1, &.{ method, "http://localhost:18080/feed", "--sync=OnRead", "--nofile", "--param=q=privateQuery", "--header=Accept: privateHeader" }, exe, 0) == null);
        manager.trace = journal.begin();
        try testing.expectEqualStrings("", bridge.outbox.items);
        try testing.expect(manager.waiting(1, 0));
        try manager.jobs[0].?.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
        const result = (try manager.poll(a, relay.time(io), .{ .generation = 1 })).?;
        defer result.finish();
        try testing.expectEqualStrings("OnReadFailure", result.event.id);
        try testing.expectEqualStrings("network", result.event.refs[4].?);
        try expectLocalPrivate(result.event);
        const report = journal.report(a, "");
        for ([_]Bytes{ "localhost", "/feed", "OnRead", "privateQuery", "privateHeader" }) |secret|
            try testing.expect(mem.find(u8, report, secret) == null);
        var lines = mem.tokenizeScalar(u8, report, '\n');
        var failure = false;
        while (lines.next()) |line| {
            const row = (try relay.decode(relay.Notice, a, line)).log_entry.?;
            try testing.expectEqual(initiating.flow, row.flow);
            if (row.category == .network and row.level == .warning) failure = true;
        }
        try testing.expect(failure);
    }
}

test "web rejects unsafe URLs before launch without echoing secrets in the failure" {
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    var bridge: relay.Bridge = .{ .io = testing.io, .gpa = testing.allocator, .jobs = undefined, .config = undefined };
    var manager: Manager = .{};
    defer manager.deinit();
    const result = (try manager.start(pool.allocator(), &bridge, &test_ghost, 1, 0, 1, &.{ "rss-get", "https://news.example/feed?token=private", "--sync=OnFeed" }, "", 0)).?;
    try expectLocalPrivate(result);
    try testing.expectEqualStrings("OnFeedFailure", result.id);
    try testing.expectEqualStrings("", result.refs[2].?);
    try testing.expectEqualStrings("paramerror", result.refs[4].?);
    try testing.expect(!manager.waiting(1, 0));
}

test "web only delivers matching synchronous work inside a callback" {
    const Download = struct {
        fn run(job: *Job, _: Bytes) anyerror!void {
            try job.head(.{ .status = 200 });
            try job.data("response");
        }
    };
    const io = testing.io;
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var bridge: relay.Bridge = .{ .io = io, .gpa = testing.allocator, .jobs = undefined, .config = undefined };
    var manager: Manager = .{ .transfer = Download.run };
    defer manager.deinit();
    for ([_]Bytes{ "--sync=OnParent", "--async=OnLater", "--sync=OnChild" }, 0..) |callback_arg, i| {
        const depth: u8 = if (i == 0) 0 else 1;
        try testing.expect(try manager.start(a, &bridge, &test_ghost, 1, 0, depth + 1, &.{ "http-get", "https://news.example/", callback_arg, "--nofile" }, "", depth) == null);
        try manager.jobs[i].?.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
    }
    try testing.expect(manager.waiting(1, 1));
    try testing.expect(manager.next(.{ .generation = 1, .depth = 2 }) == null);
    try testing.expectEqual(0, manager.next(.{ .generation = 1, .depth = 1 }).?);
    const child = (try manager.poll(a, relay.time(io), .{ .generation = 1, .depth = 1 })).?;
    defer child.finish();
    try testing.expectEqualStrings("OnChild", child.event.id);
    try testing.expect(!manager.waiting(1, 1));
    try testing.expect(manager.waiting(1, 0));
    try testing.expect(try manager.poll(a, relay.time(io), .{ .generation = 1, .depth = 1 }) == null);
    for ([_]Bytes{ "OnParent", "OnLater" }) |id| {
        const result = (try manager.poll(a, relay.time(io), .{ .generation = 1 })).?;
        defer result.finish();
        try testing.expectEqualStrings(id, result.event.id);
    }
}

test "web output stays in the requesting package after descriptor replacement" {
    const Download = struct {
        fn run(job: *Job, _: Bytes) anyerror!void {
            try job.head(.{ .status = 200 });
            try job.data("received");
        }
    };
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "first/ghost/master");
    try tmp.dir.createDirPath(io, "other/ghost/master");
    var ghost = test_ghost;
    ghost.root = try tmp.dir.realPathFileAlloc(io, "first", a);
    ghost.master = try tmp.dir.realPathFileAlloc(io, "first/ghost/master", a);
    var bridge: relay.Bridge = .{ .io = io, .gpa = testing.allocator, .jobs = .empty, .config = .{ .base = "", .identity = undefined, .headless = false, .trace = false } };
    defer bridge.deinit();
    var manager: Manager = .{ .transfer = Download.run };
    defer manager.deinit();
    try testing.expect(try manager.start(a, &bridge, &ghost, 1, 0, 1, &.{ "http-get", "https://news.example/news.txt", "--async=OnNews", "--progress-notify" }, "", 0) == null);
    const job = manager.jobs[0].?;
    try job.pending.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
    // Reusing the descriptor's storage must not redirect an in-flight save.
    ghost.root = try tmp.dir.realPathFileAlloc(io, "other", a);
    ghost.master = try tmp.dir.realPathFileAlloc(io, "other/ghost/master", a);
    const progress = (try manager.poll(a, relay.time(io), .{ .generation = 2 })).?;
    try testing.expectEqualStrings("OnNewsProgress", progress.event.id);
    try expectLocalPrivate(progress.event);
    progress.finish();
    try job.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } });
    const result = (try manager.poll(a, relay.time(io), .{ .generation = 2 })).?;
    defer result.finish();
    try testing.expect(!result.sync and !result.event.notify);
    try expectLocalPrivate(result.event);
    try testing.expectEqualStrings("OnNews", result.event.id);
    try testing.expectEqualStrings("received", try tmp.dir.readFileAlloc(io, "first/ghost/master/var/news.txt", a, .limited(16)));
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "other/ghost/master/var", .{}));
}

test "web output refreshes only ordinary explicit files and never follows links" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const io = testing.io;
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const master = try std.fs.path.join(a, &.{ root, "ghost", "master" });
    try tmp.dir.createDirPath(io, "ghost/master");
    try save(io, root, master, "news.txt", "safe", false);
    try testing.expectError(error.PathAlreadyExists, save(io, root, master, "news.txt", "replace", false));
    try testing.expectEqualStrings("safe", try tmp.dir.readFileAlloc(io, "ghost/master/var/news.txt", a, .limited(16)));
    try save(io, root, master, "news.txt", "updated", true);
    try testing.expectEqualStrings("updated", try tmp.dir.readFileAlloc(io, "ghost/master/var/news.txt", a, .limited(16)));
    if (builtin.os.tag == .linux) {
        try tmp.dir.symLink(io, "news.txt", "ghost/master/var/alias.txt", .{});
        try testing.expectError(error.UnsafePath, save(io, root, master, "alias.txt", "unsafe", true));
        try tmp.dir.hardLink("ghost/master/var/news.txt", tmp.dir, "ghost/master/var/shared.txt", io, .{});
        try testing.expectError(error.UnsafePath, save(io, root, master, "shared.txt", "unsafe", true));
        try testing.expectEqualStrings("updated", try tmp.dir.readFileAlloc(io, "ghost/master/var/news.txt", a, .limited(16)));
        try tmp.dir.rename("ghost/master/var", tmp.dir, "moved", io);
        try tmp.dir.symLink(io, "../../moved", "ghost/master/var", .{ .is_directory = true });
        if (save(io, root, master, "link.txt", "not safe", true)) |_| return error.FollowedLink else |_| {}
        try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "moved/link.txt", .{}));
    }
}
