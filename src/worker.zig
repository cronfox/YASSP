const std = @import("std");
const charset = @import("charset.zig");
const ghost = @import("ghost.zig");
const image = @import("surface/image.zig");
const ipc = @import("ipc.zig");
const protocol = @import("protocol.zig");
const sakura = @import("sakura.zig");
const surface = @import("surface.zig");
const stdio = @import("shiori_transport");
const wire = @import("shiori_wire");
const Request = @import("shiori/reply.zig").Request;
const wrapper = @import("wrapper.zig");
const karikeiyaku = @import("karikeiyaku/root.zig");
const linux = @import("builtin").os.tag == .linux;
const proof: ?type = if (linux and @import("release").saori_proof) @import("saori_proof.zig") else null;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Io = std.Io;
const Bytes = []const u8;
const testing = std.testing;

const capacity = 4;

const Job = struct {
    arena: Arena,
    request: Bytes = undefined,
    reply: ?ipc.Frame = null,
};

// A slot owns its input and output until the reply has been written. Only the
// thread completing the oldest slot may drain replies. Later completions park
// their results and return immediately, even while SHIORI is busy.
const Replies = struct {
    output: Io.File,
    jobs: [capacity]Job,
    mutex: Io.Mutex = .init,
    space: Io.Condition = .init,
    first: usize = 0,
    count: usize = 0,
    failed: bool = false,

    fn init(allocator: Allocator, output: Io.File) Replies {
        return .{ .output = output, .jobs = @splat(.{ .arena = .init(allocator) }) };
    }

    fn deinit(self: *Replies) void {
        for (&self.jobs) |*job| job.arena.deinit();
    }

    fn reserve(self: *Replies, io: Io) !*Job {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        while (self.count == capacity) self.space.waitUncancelable(io, &self.mutex);
        if (self.failed) return error.OutputClosed;
        const index = (self.first + self.count) % capacity;
        self.count += 1;
        return &self.jobs[index];
    }

    fn finish(self: *Replies, io: Io, job: *Job, reply: ipc.Frame) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        job.reply = reply;
        if (job != &self.jobs[self.first]) return;

        while (self.jobs[self.first].reply) |frame| {
            const head = &self.jobs[self.first];
            const send = !self.failed;
            self.mutex.unlock(io);
            const result = if (send) ipc.send(io, self.output, frame.kind, frame.payload) else {};
            _ = head.arena.reset(.free_all);
            self.mutex.lockUncancelable(io);
            result catch {
                self.failed = true;
            };
            head.reply = null;
            self.first = (self.first + 1) % capacity;
            self.count -= 1;
            self.space.signal(io);
        }
    }
};

fn failure(err: anyerror) ipc.Frame {
    return .{ .kind = .failure, .payload = @errorName(err) };
}

fn surfaceId(bytes: Bytes) !u32 {
    for (bytes) |byte| if (!std.ascii.isDigit(byte)) return error.InvalidSurfaceId;
    return std.fmt.parseUnsigned(u32, bytes, 10) catch error.InvalidSurfaceId;
}

fn lifecycle(arena: Allocator, encoding: Bytes, legacy: ?Bytes, comptime event: Bytes, reference: Bytes) !Bytes {
    if (std.mem.findAny(u8, reference, "\r\n\x00") != null) return error.InvalidReference;
    const encoded = try charset.encode(arena, reference, encoding);
    if (legacy) |version| {
        if (!wire.legacy(version)) return error.UnsupportedVersion;
        return std.fmt.allocPrint(arena, "GET Sentence SHIORI/{s}\r\nCharset: {s}\r\nSender: YASSP\r\n" ++
            "SecurityLevel: local\r\nEvent: " ++ event ++ "\r\nReference0: {s}\r\n\r\n", .{ version, encoding, encoded });
    }
    return std.fmt.allocPrint(arena, "GET SHIORI/3.0\r\nCharset: {s}\r\nSender: YASSP\r\n" ++
        "SenderType: internal\r\nSecurityLevel: local\r\nID: " ++ event ++ "\r\nReference0: {s}\r\n\r\n", .{ encoding, encoded });
}

fn parseScripts(arena: Allocator, req: Request, raw: Bytes, fallback: Bytes) !void {
    // The parent distinguishes bad replies from a disconnected engine.
    validateResponse(arena, req, raw, fallback) catch |err| return switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.InvalidShioriResponse,
    };
}

fn validateResponse(arena: Allocator, req: Request, raw: Bytes, fallback: Bytes) !void {
    const response = try protocol.parse(arena, raw);
    if (response.protocol != .shiori) return error.InvalidShioriResponse;
    const status = response.status orelse return error.InvalidShioriResponse;
    const script = req.scriptHeader(response, status) orelse return;
    const encoding = response.get("Charset") orelse fallback;
    for (response.headers) |header| {
        if (!std.ascii.eqlIgnoreCase(header.name, script)) continue;
        const source = try charset.decode(arena, header.value, encoding);
        _ = try sakura.parse(arena, source);
    }
}

test "existing mixed-case save directory is reused, never shadowed by profile" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "Profile");
    try tmp.dir.writeFile(io, .{ .sub_path = "Profile/state", .data = "saved" });
    // Open the master after installation, as in Backend.spawn. A directory
    // opened before population can represent a stale snapshot on FUSE.
    const master = try tmp.dir.openDir(io, ".", .{ .iterate = true });
    defer master.close(io);
    try prepareProfile(io, testing.allocator, master);
    const found = try @import("library.zig").childName(io, testing.allocator, master, "profile");
    defer testing.allocator.free(found);
    try testing.expectEqualStrings("Profile", found);
    try tmp.dir.access(io, "Profile/state", .{});
}

fn prepareProfile(io: Io, a: Allocator, master: Io.Dir) !void {
    const name = @import("library.zig").childName(io, a, master, "profile") catch |err| switch (err) {
        error.FileNotFound => {
            const perms: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o700) else .default_dir;
            _ = try master.createDirPathStatus(io, "profile", perms);
            return;
        },
        else => return err,
    };
    defer a.free(name);
    const dir = try master.openDir(io, name, .{ .follow_symlinks = false });
    dir.close(io);
}

pub const Backend = union(enum) {
    dll: struct {
        client: ipc.Client,
        view: if (linux) ?karikeiyaku.View else void,
    },
    direct: stdio.Client,

    pub fn spawn(io: Io, arena: Allocator, self_exe: Bytes, g: *const ghost.Ghost, wine_prefix: ?Bytes) !Backend {
        // A distributed Ghost normally excludes its save directory. It must
        // exist before load(), even when the engine lives under a subdirectory.
        const master = try Io.Dir.openDirAbsolute(io, g.master, .{ .iterate = true, .follow_symlinks = false });
        defer master.close(io);
        try prepareProfile(io, arena, master);
        switch (g.transport) {
            .dll => {
                if (proof) |experiment| {
                    if (try experiment.prepare(io, arena, self_exe, g)) |prepared| {
                        // Unlike a dictionary patch, this view must survive a late LoadLibrary.
                        var view = prepared.view;
                        errdefer view.close(io);
                        const client = try wrapper.spawn(io, arena, arena, self_exe, wrapper.proof_kind, view.dll, .{
                            .prefix = wine_prefix,
                            .reverse = prepared.reverse,
                        });
                        return .{ .dll = .{ .client = client, .view = view } };
                    }
                }
                // Only package launches get a compatibility view. Direct
                // module probes, native engines and plugins use the real path.
                var view: ?karikeiyaku.View = if (linux) try karikeiyaku.prepare(io, arena, self_exe, g) else null;
                errdefer if (view) |*v| v.close(io);
                const dll = if (view) |v| v.dll else g.dll;
                var client = try wrapper.spawn(io, arena, arena, self_exe, "shiori", dll, .{ .prefix = wine_prefix });
                errdefer client.close(io);
                if (linux) if (view) |*v| try v.loaded(io);
                return .{ .dll = .{ .client = client, .view = if (linux) view else {} } };
            },
            .shiolink, .shiori_exe => {
                try ipc.protectPipes();
                const argv: []const Bytes = if (g.argv.len != 0) g.argv else &.{g.dll};
                const client = if (g.transport == .shiolink) blk: {
                    // *U: ends the stream. Validate the pinned image here on
                    // the initial launch and every subsequent explicit load.
                    try ghost.checkBackend(io, arena, g);
                    const pinned = if (std.mem.eql(u8, g.dll, argv[0])) null else g.dll;
                    break :blk try stdio.Client.spawnWithLoadDir(io, arena, .shiolink, pinned, argv, g.master, try charset.encode(arena, g.master, g.load_charset));
                } else try stdio.Client.spawn(io, arena, .shiori_exe, argv, g.master);
                return .{ .direct = client };
            },
        }
    }

    pub fn call(self: *Backend, io: Io, arena: Allocator, input: Bytes) !ipc.Frame {
        return switch (self.*) {
            .dll => |*module| try module.client.call(io, arena, .request, input),
            .direct => |*client| .{ .kind = .response, .payload = try client.request(io, arena, input) },
        };
    }

    pub fn disconnected(self: *const Backend) bool {
        return switch (self.*) {
            .dll => |*module| module.client.child.id == null,
            .direct => |*client| client.child.id == null,
        };
    }

    pub fn close(self: *Backend, io: Io) void {
        self.shutdown(io) catch |err| std.log.warn("SHIORI shutdown: {t}", .{err});
    }

    pub fn shutdown(self: *Backend, io: Io) !void {
        switch (self.*) {
            .dll => |*module| {
                defer if (linux) {
                    if (module.view) |*v| v.close(io);
                };
                try module.client.shutdown(io);
                if (proof) |experiment| {
                    if (module.client.reverse != null) experiment.closed();
                }
            },
            .direct => |*client| {
                if (client.child.id == null) return error.ChildDisconnected;
                try client.shutdown(io);
            },
        }
    }
};

/// Resident transport. Keep the allocator pinned for the entire child lifetime;
/// it owns the pipe reader, any Wine view and launch arguments, not event data.
pub const Channel = struct {
    io: Io,
    pool: Arena,
    backend: ?Backend = null,
    loaded: bool = false,
    disconnection: ?anyerror = null,

    pub fn init(io: Io, gpa: Allocator) Channel {
        return .{ .io = io, .pool = .init(gpa) };
    }

    pub fn deinit(self: *Channel) void {
        if (self.backend) |*backend| backend.close(self.io);
        self.backend = null;
        self.loaded = false;
        self.disconnection = null;
        _ = self.pool.reset(.free_all);
    }

    pub fn load(self: *Channel, a: Allocator, exe: Bytes, g: *const ghost.Ghost, prefix: ?Bytes) !void {
        if (self.loaded) return;
        if (self.backend) |*backend| switch (backend.*) {
            .dll => |*module| {
                const reply = module.client.call(self.io, a, .module_load, "") catch |err| {
                    self.deinit();
                    return err;
                };
                if (reply.kind != .response) return error.ModuleLoadFailed;
            },
            .direct => |*client| client.resumeExe(self.io, g.master) catch |err| {
                if (err == error.LoadFailed) return err;
                self.deinit();
                // Single-use EXE servers exit after acknowledging unload.
                // Only an explicit load may open their successor.
                if (err != error.ChildDisconnected) return err;
            },
        };
        if (self.backend == null) {
            errdefer self.deinit();
            self.backend = try Backend.spawn(self.io, self.pool.allocator(), exe, g, prefix);
        }
        self.loaded = true;
    }

    pub fn unload(self: *Channel, a: Allocator, g: *const ghost.Ghost) !void {
        if (!self.loaded) return;
        self.loaded = false;
        errdefer self.deinit();
        switch (self.backend.?) {
            .dll => |*module| {
                // A patched Wine launch needs a fresh temporary view at load.
                if (linux and module.view != null) return self.deinit();
                const reply = try module.client.call(self.io, a, .module_unload, "");
                if (reply.kind != .response) return error.ModuleUnloadFailed;
            },
            .direct => |*client| {
                if (g.transport == .shiolink) {
                    try client.shutdown(self.io);
                    self.deinit();
                } else try client.pauseExe(self.io);
            },
        }
    }

    pub fn exchange(context: *anyopaque, a: Allocator, input: Bytes) !Bytes {
        const self: *Channel = @ptrCast(@alignCast(context));
        if (!self.loaded) return error.ShioriUnloaded;
        if (self.disconnection) |err| return err;
        const backend = &self.backend.?;
        const reply = backend.call(self.io, a, input) catch |err| {
            if (backend.disconnected()) self.disconnection = err;
            return err;
        };
        if (reply.kind != .response) return error.ChildRequestFailed;
        return reply.payload;
    }
};

const Shiori = struct {
    requests: Io.Queue(*Job),
    replies: *Replies,
    booted: Io.Event = .unset,
    boot: ipc.Frame = undefined,

    fn publish(self: *Shiori, io: Io, frame: ipc.Frame) void {
        self.boot = frame;
        self.booted.set(io);
    }

    fn request(io: Io, allocator: Allocator, arena: Allocator, client: *Backend, encoding: Bytes, input: Bytes) !ipc.Frame {
        var scratch = Arena.init(allocator);
        defer scratch.deinit();
        const msg = try protocol.parse(scratch.allocator(), input);
        if (msg.protocol != .shiori) return error.InvalidShioriRequest;
        const verb = msg.method orelse return error.InvalidShioriRequest;
        const method = wire.classify(msg.version, verb) orelse return error.InvalidShioriRequest;
        const frame = try client.call(io, arena, input);
        if (frame.kind == .response) {
            const req = Request{ .method = method, .id = msg.get("ID") orelse "" };
            try parseScripts(scratch.allocator(), req, frame.payload, msg.get("Charset") orelse encoding);
        }
        return frame;
    }

    fn main(self: *Shiori, io: Io, allocator: Allocator, startup: Allocator, self_exe: Bytes, g: *const ghost.Ghost) void {
        var pool = Arena.init(allocator);
        defer pool.deinit();
        var client = Backend.spawn(io, pool.allocator(), self_exe, g, null) catch |err| return self.publish(io, failure(err));
        defer client.close(io);

        const boot = lifecycle(startup, g.charset, g.legacy, "OnBoot", g.shell_name) catch |err| return self.publish(io, failure(err));
        const hello = request(io, allocator, startup, &client, g.charset, boot) catch |err| return self.publish(io, failure(err));
        self.publish(io, hello);
        if (hello.kind == .failure) return;

        // Closing the queue drains requests already accepted, including on EOF.
        while (self.requests.getOneUncancelable(io)) |job| {
            const frame = request(io, allocator, job.arena.allocator(), &client, g.charset, job.request) catch |err| failure(err);
            self.replies.finish(io, job, frame);
        } else |_| {}

        const close = lifecycle(pool.allocator(), g.charset, g.legacy, "OnClose", "user") catch |err| return std.log.warn("OnClose: {t}", .{err});
        const result = request(io, allocator, pool.allocator(), &client, g.charset, close) catch |err| return std.log.warn("OnClose: {t}", .{err});
        if (result.kind == .failure) std.log.warn("OnClose: {s}", .{result.payload});
    }
};

fn renderGhost(io: Io, arena: Allocator, g: *const ghost.Ghost, id: u32) !@import("surface/model.zig").Canvas {
    return surface.renderWithOptions(io, arena, g.shell, id, .{}, .{ .alpha = g.alpha, .paint_black = g.paint_black });
}

fn local(io: Io, allocator: Allocator, arena: Allocator, g: *const ghost.Ghost, frame: ipc.Frame) !ipc.Frame {
    var scratch = Arena.init(allocator);
    defer scratch.deinit();
    switch (frame.kind) {
        .render => {
            const id = try surfaceId(frame.payload);
            const canvas = try renderGhost(io, scratch.allocator(), g, id);
            const png = try image.encode(arena, canvas.bitmap);
            if (png.len > ipc.max_payload) return error.FrameTooLarge;
            return .{ .kind = .response, .payload = png };
        },
        .script => {
            _ = try sakura.parse(scratch.allocator(), frame.payload);
            return .{ .kind = .response, .payload = "" };
        },
        else => return error.InvalidWorkerCommand,
    }
}

fn serve(io: Io, allocator: Allocator, self_exe: Bytes, root: Bytes, input: Io.File, output: Io.File) !void {
    var config = Arena.init(allocator);
    defer config.deinit();
    const g = try ghost.load(io, config.allocator(), root);
    var startup = Arena.init(allocator);
    defer startup.deinit();
    var replies = Replies.init(allocator, output);
    defer replies.deinit();
    var buffer: [capacity]*Job = undefined;
    var shiori = Shiori{ .requests = .init(&buffer), .replies = &replies };
    const thread = try std.Thread.spawn(.{}, Shiori.main, .{ &shiori, io, allocator, startup.allocator(), self_exe, &g });
    defer {
        shiori.requests.close(io);
        thread.join();
    }

    // Render the configured starting surface in parallel with OnBoot. Script
    // tokens never select or change the rendered surface.
    {
        var scratch = Arena.init(allocator);
        defer scratch.deinit();
        _ = try renderGhost(io, scratch.allocator(), &g, g.default_surface);
    }
    shiori.booted.waitUncancelable(io);
    const kind: ipc.Kind = if (shiori.boot.kind == .failure) .failure else .ready;
    ipc.send(io, replies.output, kind, shiori.boot.payload) catch return error.OutputClosed;
    if (kind == .failure) return;
    _ = startup.reset(.free_all);

    while (true) {
        const job = try replies.reserve(io);
        const frame = try ipc.receive(io, job.arena.allocator(), input) orelse return;
        switch (frame.kind) {
            .shutdown => return,
            .request => {
                job.request = frame.payload;
                shiori.requests.putOneUncancelable(io, job) catch unreachable;
            },
            else => replies.finish(io, job, local(io, allocator, job.arena.allocator(), &g, frame) catch |err| failure(err)),
        }
    }
}

pub fn run(io: Io, allocator: Allocator, self_exe: Bytes, root: Bytes) !void {
    serve(io, allocator, self_exe, root, .stdin(), .stdout()) catch |err| {
        if (err == error.OutputClosed) return err;
        try ipc.send(io, .stdout(), .failure, @errorName(err));
    };
}

test "worker honors SHIORI-EXE load refusal without routing the executable through a wrapper" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/master/bin");
    try tmp.dir.createDirPath(io, "shell/master");
    try tmp.dir.writeFile(io, .{
        .sub_path = "ghost/master/descript.txt",
        .data = "name,Worker\nshiori.transport,shiori-exe\nshiori,bin/refuse\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "ghost/master/bin/refuse",
        .flags = .{ .permissions = .executable_file },
        .data =
        \\#!/bin/sh
        \\[ -f descript.txt ] && [ "$#" = 0 ] || exit 1
        \\IFS= read -r verb && IFS= read -r dir && IFS= read -r end || exit 2
        \\case "$verb" in load:*) ;; *) exit 3 ;; esac
        \\[ "$dir" = "$PWD/$(printf '\r')" ] || exit 4
        \\printf 'load:5\r\n0\r\n\r\n'
        \\
        ,
    });
    const g = try ghost.load(io, a, try tmp.dir.realPathFileAlloc(io, ".", a));
    try testing.expectError(error.LoadFailed, Backend.spawn(io, a, "nonexistent-wrapper", &g, null));
}

test "resident reload supports single-use EXE servers that exit after unload" {
    if (!linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{
        .sub_path = "single",
        .flags = .{ .permissions = .executable_file },
        .data =
        \\#!/bin/sh
        \\IFS= read -r verb && IFS= read -r dir && IFS= read -r end || exit 2
        \\case "$verb" in load:*) ;; *) exit 3 ;; esac
        \\echo load >> events
        \\printf 'load:5\r\n1\r\n\r\n'
        \\IFS= read -r verb && IFS= read -r end || exit 4
        \\case "$verb" in unload:*) ;; *) exit 5 ;; esac
        \\echo unload >> events
        \\printf 'unload:5\r\n1\r\n\r\n'
        \\
        ,
    });
    const g: ghost.Ghost = .{ .root = root, .master = root, .transport = .shiori_exe, .name = "Test", .sakura = "A", .kero = "", .dll = try std.fs.path.join(a, &.{ root, "single" }), .shell = root, .default_surface = 0, .charset = "UTF-8", .alpha = null };
    var channel = Channel.init(io, testing.allocator);
    defer channel.deinit();
    try channel.load(a, "", &g, null);
    try channel.unload(a, &g);
    try channel.load(a, "", &g, null);
    channel.deinit();
    try testing.expectEqualStrings("load\nunload\nload\nunload\n", try tmp.dir.readFileAlloc(io, "events", a, .limited(128)));
}

test "worker launches SHIOLINK in master directly, orders render replies and closes after a malformed script" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "表/ghost/master/bin");
    try tmp.dir.createDirPath(io, "表/shell/master");
    const root = try tmp.dir.realPathFileAlloc(io, "表", a);
    try tmp.dir.writeFile(io, .{
        .sub_path = "表/ghost/master/descript.txt",
        .data = "name,Worker\nshiori,SHIOLINK.dll\nshiori.encoding,UTF-8\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "表/shell/master/descript.txt",
        .data = "charset,UTF-8\nname,雪\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "表/ghost/master/SHIOLINK.ini",
        .data = "[SHIOLINK]\ncommandline = \"bin\\engine\" \"two words\" explicit\ncharmode = ANSI\n",
    });
    try tmp.dir.writeFile(io, .{
        .sub_path = "表/ghost/master/bin/engine",
        .flags = .{ .permissions = .executable_file },
        .data =
        \\#!/bin/sh
        \\[ -f descript.txt ] && [ "$#" = 2 ] && [ "$1" = "two words" ] && [ "$2" = explicit ] || exit 1
        \\printf 'saved' > profile/engine.dat || exit 8
        \\cr=$(printf '\r')
        \\IFS= read -r line || exit 2
        \\case "$line" in '*L:'*"/$(printf '\225\134')/ghost/master$cr") ;; *) exit 3 ;; esac
        \\while IFS= read -r serial; do
        \\  case "$serial" in '*U:'*) exit 0 ;; '*S:'*) ;; *) exit 4 ;; esac
        \\  printf '%s\r\n' "${serial%"$cr"}"
        \\  id= encoding= shell=
        \\  IFS= read -r start || exit 6
        \\  case "$start" in
        \\    "Get Sentence SHIORI/2.2$cr") id=legacy ;;
        \\    "GET SHIORI/3.0$cr") ;;
        \\    *) exit 7 ;;
        \\  esac
        \\  while IFS= read -r line && [ -n "$line" ] && [ "$line" != "$cr" ]; do
        \\    case "$line" in
        \\      'ID: '*) id=${line#ID: }; id=${id%"$cr"} ;;
        \\      "Charset: UTF-8$cr") encoding=utf8 ;;
        \\      "Reference0: 雪$cr") shell=snow ;;
        \\    esac
        \\  done
        \\  if [ "$id" = OnBoot ]; then [ "$encoding:$shell" = utf8:snow ] || exit 5; fi
        \\  printf '%s\n' "$id" >> events
        \\  case "$id" in
        \\    OnBad) value='\s[1' ;;
        \\    OnExtension) value='\future[abc]' ;;
        \\    log_path) value='C:\w0\ghost.log' ;;
        \\    legacy) printf 'SHIORI/2.2 200 OK\r\nSentence: \225\134s[1\r\n\r\n'; continue ;;
        \\    *) value=$id ;;
        \\  esac
        \\  printf 'SHIORI/3.0 200 OK\r\nValue: %s\r\n\r\n' "$value"
        \\done
        \\
        ,
    });
    var pixel = [_]@import("surface/model.zig").Pixel{.{ .r = 11, .g = 23, .b = 49, .a = 255 }};
    const png = try image.encode(a, .{ .width = 1, .height = 1, .pixels = &pixel });
    try tmp.dir.writeFile(io, .{ .sub_path = "表/shell/master/surface0.png", .data = png });
    {
        const file = try tmp.dir.createFile(io, "requests", .{});
        defer file.close(io);
        try ipc.send(io, file, .request, "GET SHIORI/3.0\r\nID: OnBad\r\n\r\n");
        try ipc.send(io, file, .render, "0");
        try ipc.send(io, file, .request, "GET SHIORI/3.0\r\nID: OnExtension\r\n\r\n");
        try ipc.send(io, file, .request, "GET SHIORI/3.0\r\nID: log_path\r\n\r\n");
        try ipc.send(io, file, .request, "TEACH SHIORI/3.0\r\nWord: invalid\r\n\r\n");
        try ipc.send(io, file, .request, "Get Sentence SHIORI/2.2\r\nEvent: OnTalk\r\nCharset: Shift_JIS\r\n\r\n");
        try ipc.send(io, file, .shutdown, "");
    }
    {
        const input = try tmp.dir.openFile(io, "requests", .{});
        defer input.close(io);
        const out = try tmp.dir.createFile(io, "frames", .{});
        defer out.close(io);
        try serve(io, testing.allocator, "nonexistent-wrapper", root, input, out);
    }
    const frames = try tmp.dir.openFile(io, "frames", .{});
    defer frames.close(io);
    const first = (try ipc.receive(io, a, frames)).?;
    try testing.expectEqual(.ready, first.kind);
    try testing.expectEqualStrings("SHIORI/3.0 200 OK\r\nValue: OnBoot\r\n\r\n", first.payload);
    const rejected = (try ipc.receive(io, a, frames)).?;
    try testing.expectEqual(.failure, rejected.kind);
    try testing.expectEqualStrings("InvalidShioriResponse", rejected.payload);
    const rendered = (try ipc.receive(io, a, frames)).?;
    try testing.expectEqual(.response, rendered.kind);
    const bitmap = (try @import("surface/png.zig").decode(a, rendered.payload)).bitmap;
    try testing.expectEqual(1, bitmap.width);
    const extension = (try ipc.receive(io, a, frames)).?;
    try testing.expectEqual(.response, extension.kind);
    try testing.expectEqualStrings("SHIORI/3.0 200 OK\r\nValue: \\future[abc]\r\n\r\n", extension.payload);
    const resource = (try ipc.receive(io, a, frames)).?;
    try testing.expectEqual(.response, resource.kind);
    try testing.expectEqualStrings("SHIORI/3.0 200 OK\r\nValue: C:\\w0\\ghost.log\r\n\r\n", resource.payload);
    const invalid = (try ipc.receive(io, a, frames)).?;
    try testing.expectEqual(.failure, invalid.kind);
    try testing.expectEqualStrings("InvalidShioriRequest", invalid.payload);
    const legacy = (try ipc.receive(io, a, frames)).?;
    try testing.expectEqual(.response, legacy.kind);
    try testing.expectEqualStrings("SHIORI/2.2 200 OK\r\nSentence: \x95\x5cs[1\r\n\r\n", legacy.payload);
    try testing.expect(try ipc.receive(io, a, frames) == null);
    try testing.expectEqualStrings("OnBoot\nOnBad\nOnExtension\nlog_path\nlegacy\nOnClose\n", try tmp.dir.readFileAlloc(io, "表/ghost/master/events", a, .limited(1024)));
}

test "worker reports a bad SHIORI module instead of hanging at the startup barrier" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.createDirPath(io, "shell/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/descript.txt", .data = "name,Worker\nshiori,shiori.dll\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/shiori.dll", .data = "" });
    var pixel = [_]@import("surface/model.zig").Pixel{.{ .r = 0, .g = 0, .b = 0, .a = 255 }};
    const png = try image.encode(a, .{ .width = 1, .height = 1, .pixels = &pixel });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/master/surface0.png", .data = png });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    {
        const out = try tmp.dir.createFile(io, "frames", .{});
        defer out.close(io);
        const input = try tmp.dir.openFile(io, "ghost/master/shiori.dll", .{});
        defer input.close(io);
        try serve(io, testing.allocator, "yassp", root, input, out);
    }
    const frames = try tmp.dir.openFile(io, "frames", .{});
    defer frames.close(io);
    const first = (try ipc.receive(io, a, frames)).?;
    try testing.expectEqual(.failure, first.kind);
    try testing.expectEqualStrings("InvalidModule", first.payload);
    try testing.expect(try ipc.receive(io, a, frames) == null);
}

test "worker script changes do not load surfaces or override an explicit render" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const g = ghost.Ghost{
        .name = "Worker",
        .sakura = "Worker",
        .kero = "",
        .root = root,
        .shell = root,
        .dll = "",
        .charset = "UTF-8",
        .alpha = null,
        .paint_black = false,
        .default_surface = 0,
    };

    // There are no surfaces yet; even an explicit script command is only parsed.
    const ack = try local(io, testing.allocator, a, &g, .{ .kind = .script, .payload = "\\s[999]\\e" });
    try testing.expectEqual(.response, ack.kind);
    try testing.expectEqualStrings("", ack.payload);
    try testing.expectError(error.UnclosedArguments, local(io, testing.allocator, a, &g, .{ .kind = .script, .payload = "\\s[7" }));

    // By default the key color would be painted black before applying the mask.
    var pixel = [_]@import("surface/model.zig").Pixel{.{ .r = 255, .g = 0, .b = 0, .a = 255 }};
    var white = [_]@import("surface/model.zig").Pixel{.{ .r = 255, .g = 255, .b = 255, .a = 255 }};
    const png = try image.encode(a, .{ .width = 1, .height = 1, .pixels = &pixel });
    const mask = try image.encode(a, .{ .width = 1, .height = 1, .pixels = &white });
    try tmp.dir.writeFile(io, .{ .sub_path = "surface7.png", .data = png });
    try tmp.dir.writeFile(io, .{ .sub_path = "surface7.pna", .data = mask });
    const frame = try local(io, testing.allocator, a, &g, .{ .kind = .render, .payload = "7" });
    try testing.expectEqual(.response, frame.kind);
    const decoded = try @import("surface/png.zig").decode(a, frame.payload);
    try testing.expectEqual(pixel[0], decoded.bitmap.at(0, 0).*);
}

test "worker preserves wire order when rendering finishes before an earlier SHIORI request" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    {
        const out = try tmp.dir.createFile(io, "frames", .{});
        defer out.close(io);
        var replies = Replies.init(testing.allocator, out);
        defer replies.deinit();
        for (0..3) |_| {
            const request = try replies.reserve(io);
            const render = try replies.reserve(io);
            const later = try replies.reserve(io);
            const bytes = try render.arena.allocator().dupe(u8, "png\x00");
            replies.finish(io, render, .{ .kind = .response, .payload = bytes });
            replies.finish(io, later, .{ .kind = .failure, .payload = "InvalidSurfaceId" });
            replies.finish(io, request, .{ .kind = .response, .payload = "first" });
        }
    }
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const input = try tmp.dir.openFile(io, "frames", .{});
    defer input.close(io);
    for (0..3) |_| {
        const first = (try ipc.receive(io, pool.allocator(), input)).?;
        const rendered = (try ipc.receive(io, pool.allocator(), input)).?;
        const rejected = (try ipc.receive(io, pool.allocator(), input)).?;
        try testing.expectEqualStrings("first", first.payload);
        try testing.expectEqualStrings("png\x00", rendered.payload);
        try testing.expectEqual(.failure, rejected.kind);
        try testing.expectEqualStrings("InvalidSurfaceId", rejected.payload);
    }
    try testing.expect(try ipc.receive(io, pool.allocator(), input) == null);
}

test "worker validates legacy Sentence and interactive continuations, not raw data" {
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const malformed = "Charset: UTF-8\r\nSentence: 桜\\s[1\r\n\r\n";
    const sentence = Request{ .method = .sentence };
    const communicate = Request{ .method = .communicate };
    const teach = Request{ .method = .teach };
    for ([_]Request{ sentence, communicate, teach }) |req| {
        try testing.expectError(error.InvalidShioriResponse, parseScripts(a, req, "SHIORI/2.3b 200 OK\r\n" ++ malformed, "CP932"));
        try testing.expectError(error.InvalidShioriResponse, parseScripts(a, req, "SHIORI/3.0 200 OK\r\n" ++ malformed, "CP932"));
        try parseScripts(a, req, "SHIORI/2.0 204 No Content\r\n" ++ malformed, "UTF-8");
        try parseScripts(a, req, "SHIORI/2.0 500 Error\r\n" ++ malformed, "UTF-8");
    }
    try testing.expectError(error.InvalidShioriResponse, parseScripts(a, sentence, "SHIORI/2.1 310 Communicate\r\n" ++ malformed, "UTF-8"));
    try testing.expectError(error.InvalidShioriResponse, parseScripts(a, communicate, "SHIORI/2.1 310 Communicate\r\n" ++ malformed, "UTF-8"));
    try testing.expectError(error.InvalidShioriResponse, parseScripts(a, teach, "SHIORI/2.4 311 Not Enough\r\n" ++ malformed, "UTF-8"));
    try testing.expectError(error.InvalidShioriResponse, parseScripts(a, teach, "SHIORI/2.4 312 Advice\r\n" ++ malformed, "UTF-8"));
    try parseScripts(a, sentence, "SHIORI/2.4 311 Not Enough\r\n" ++ malformed, "UTF-8");
    try parseScripts(a, teach, "SHIORI/2.1 310 Communicate\r\n" ++ malformed, "UTF-8");

    const data = "SHIORI/2.5 200 OK\r\nString: C:\\w0\\ghost.log\r\nWord: \\s[1\r\nStatus: \\s[1\r\nValue: \\s[1\r\n" ++ malformed;
    for ([_]wire.Method{ .version, .status, .word, .string, .owner_ghost, .other_ghost }) |method| {
        try parseScripts(a, .{ .method = method }, data, "UTF-8");
    }
}

test "worker validates continuation scripts only for compatible events and replies" {
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const teach = Request{ .method = .get, .id = "OnTeach" };
    const event = Request{ .method = .get, .id = "OnTalk" };
    const notify = Request{ .method = .notify, .id = "OnTeach" };
    for ([_]Bytes{
        "SHIORI/3.0 311 Not Enough\r\nValue: \\s[1\r\n\r\n",
        "SHIORI/3.0 312 Advice\r\nValue: \\s[1\r\n\r\n",
        "SHIORI/2.4 311 Not Enough\r\nSentence: \\s[1\r\n\r\n",
    }) |reply| {
        try testing.expectError(error.InvalidShioriResponse, parseScripts(a, teach, reply, "UTF-8"));
        try parseScripts(a, event, reply, "UTF-8");
        try parseScripts(a, notify, reply, "UTF-8");
    }
    const legacy = "SHIORI/2.1 310 Communicate\r\nSentence: \\s[1\r\n\r\n";
    try testing.expectError(error.InvalidShioriResponse, parseScripts(a, event, legacy, "UTF-8"));
    try parseScripts(a, .{ .method = .get, .id = "log_path" }, legacy, "UTF-8");
    try parseScripts(a, event, "SHIORI/3.0 310 Communicate\r\nValue: \\s[1\r\n\r\n", "UTF-8");
}

test "worker treats SHIORI resources as text without exempting lowercase custom events" {
    const raw = "SHIORI/3.0 200 OK\r\nValue: C:\\w0\\ghost.log\r\n\r\n";
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for ([_]Bytes{ "inputbox.autocomplete", "property.get", "log_path", "version", "sakura.portalsites", "char21.defaulty", "inputbox.defaulttop", "menu.sidebar.bitmap.filename", "closebutton.caption", "balloon_tooltip" }) |id| {
        try parseScripts(a, .{ .method = .get, .id = id }, raw, "UTF-8");
    }
    for ([_]Bytes{ "OnBoot", "custom", "char1.other", "OnSomething.caption", "property.get.more", "custom.autocomplete" }) |id| {
        try testing.expectError(error.InvalidShioriResponse, parseScripts(a, .{ .method = .get, .id = id }, raw, "UTF-8"));
    }
}

test "worker distinguishes owner-draw resource names from custom events with similar suffixes" {
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const raw = "SHIORI/3.0 200 OK\r\nValue: \\s[1\r\n\r\n";
    for ([_]Bytes{ "closebutton.caption", "closebutton.visible", "switchforcealignlimitbutton.visible", "char12.recommendsites.caption", "char12.recommendsites.visible" }) |id| {
        try parseScripts(pool.allocator(), .{ .method = .get, .id = id }, raw, "UTF-8");
    }
    for ([_]Bytes{ "vendor.closebutton.caption", "vendor.closebutton.visible", "newbutton.caption", "switchdontserikomovebutton.visible", "closebutton.extra.caption" }) |id| {
        try testing.expectError(error.InvalidShioriResponse, parseScripts(pool.allocator(), .{ .method = .get, .id = id }, raw, "UTF-8"));
    }
}

test "worker distinguishes SakuraScript from NOTIFY, ValueNotify and non-content responses" {
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const value = "Charset: Shift_JIS\r\nValue: \x82\xa0\\s[1\r\n\r\n";
    const ok = "SHIORI/3.0 200 OK\r\n";
    // The first occurrence of 0x5c is the second byte of 表, not a backslash.
    const pair = "Value: \x95\x5cs[1\r\nValue: \\s[2\r\n\r\n";
    const get = Request{ .method = .get, .id = "OnBoot" };
    try testing.expectError(error.InvalidShioriResponse, parseScripts(a, get, ok ++ value, "UTF-8"));
    try testing.expectError(error.InvalidShioriResponse, parseScripts(a, get, ok ++ pair, "CP932"));
    try parseScripts(a, get, ok ++ "Value: \x95\x5cs[1\r\n\r\n", "CP932");
    try parseScripts(a, .{ .method = .notify, .id = "OnBoot" }, ok ++ value, "UTF-8");
    try parseScripts(a, get, ok ++ "ValueNotify: \\s[1\r\n\r\n", "UTF-8");
    try parseScripts(a, get, "SHIORI/3.0 204 No Content\r\n" ++ value, "UTF-8");
    try parseScripts(a, get, "SHIORI/3.0 500 Internal Server Error\r\n" ++ value, "UTF-8");
    try testing.expectError(error.InvalidShioriResponse, parseScripts(a, get, ok ++ "Charset: UTF-8\r\nValue: \xff\r\n\r\n", "CP932"));
    try testing.expectError(error.InvalidShioriResponse, parseScripts(a, get, ok ++ "Value: unterminated", "UTF-8"));
    var empty = std.heap.FixedBufferAllocator.init(&.{});
    try testing.expectError(error.OutOfMemory, parseScripts(empty.allocator(), get, ok ++ value, "UTF-8"));
}

test "worker encodes shell display name for OnBoot without allowing extra headers" {
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const boot = try protocol.parse(a, try lifecycle(a, "CP932", null, "OnBoot", "あ"));
    try testing.expectEqualStrings("\x82\xa0", boot.get("Reference0").?);
    try testing.expectEqualStrings("CP932", boot.get("Charset").?);
    try testing.expectError(error.InvalidReference, lifecycle(a, "UTF-8", null, "OnBoot", "s\r\nReference1: fake"));
    const close = try protocol.parse(a, try lifecycle(a, "CP932", "2.5", "OnClose", "user"));
    try testing.expectEqualStrings("2.5", close.version);
    try testing.expectEqualStrings("GET Sentence", close.method.?);
    try testing.expectEqualStrings("OnClose", close.get("Event").?);
    try testing.expect(close.get("ID") == null);
}

test "worker accepts only unsigned decimal render IDs in range" {
    try testing.expectEqual(@as(u32, 42), try surfaceId("0042"));
    try testing.expectEqual(std.math.maxInt(u32), try surfaceId("4294967295"));
    for ([_]Bytes{ "", "+1", "-1", "1_0", "0x10", "1\n", "4294967296" }) |id| {
        try testing.expectError(error.InvalidSurfaceId, surfaceId(id));
    }
}
