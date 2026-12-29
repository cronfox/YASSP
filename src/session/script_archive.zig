//! One serial worker per Ghost. Only the session thread calls SHIORI; queued
//! requests own their arguments, independent of the player's program arena.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const t = @import("../live_types.zig");
const Bytes = t.Bytes;
const Writer = @import("../explorer/publish/archive.zig");
const Stats = @import("../nar/archive.zig").Stats;
const execute = @import("../nar/script_io.zig").execute;

pub const Request = struct {
    kind: enum { compress, extract },
    zip: Bytes,
    dir: Bytes,
    password: Bytes = "",
    event: Bytes = "",
    invalid: bool = false,

    pub fn parse(args: []const Bytes) ?Request {
        if (args.len < 2 or !std.mem.eql(u8, args[0], "execute")) return null;
        var r: Request = .{
            .kind = if (std.mem.eql(u8, args[1], "compressarchive")) .compress else if (std.mem.eql(u8, args[1], "extractarchive")) .extract else return null,
            .zip = if (args.len >= 3) args[2] else "",
            .dir = if (args.len >= 4) args[3] else "",
        };
        var options: @import("../sakura.zig").Options = .{ .remaining = args[@min(4, args.len)..] };
        while (options.next()) |opt| {
            const value = opt.value orelse "";
            if (std.mem.eql(u8, opt.name, "event")) {
                if (value.len > 1024) return null;
                for (value) |c| if (std.ascii.isControl(c)) return null;
                r.event = value;
            } else if (std.mem.eql(u8, opt.name, "password")) {
                if (value.len == 0 or value.len > 1024 or r.password.len != 0) r.invalid = true;
                r.password = value;
            } else r.invalid = true;
        }
        if (r.zip.len == 0 or r.dir.len == 0 or r.zip.len > 4096 or r.dir.len > 4096) r.invalid = true;
        return r;
    }

    fn code(kind: @FieldType(Request, "kind"), err: anyerror) Bytes {
        return switch (err) {
            error.UnsafePath, error.ZipTooLarge, error.EmptyPackage, error.InvalidParameter => "invalid parameter",
            error.FileNotFound => "file not found",
            error.DirectoryNotFound => "directory not found",
            error.PathAlreadyExists => if (kind == .extract) "create directory failed" else "file open failed",
            error.AccessDenied, error.PermissionDenied, error.ReadOnlyFileSystem => "open failed",
            error.SourceChanged => "getfileinfo failed",
            error.WriteFailed, error.ReadFailed, error.NoSpaceLeft, error.QueueFull, error.ThreadQuotaExceeded, error.SystemResources => "stream",
            error.ZipMismatchCrc32 => "crc",
            error.ZipEncryptionUnsupported => "password required",
            error.PasswordMismatch => "password mismatch",
            error.UnsupportedCompressionMethod => "unknown method",
            else => "corrupted",
        };
    }

    pub fn callback(r: Request, a: Allocator, result: anyerror!Stats) !t.Event {
        const id = try a.dupe(u8, r.event);
        const custom = std.mem.startsWith(u8, id, "On");
        const stats = result catch |err| return .{
            .id = if (custom) try std.mem.concat(a, u8, &.{ id, "Failure" }) else if (r.kind == .compress) "OnCompressArchiveFailure" else "OnExtractArchiveFailure",
            .refs = try a.dupe(?Bytes, &.{ id, code(r.kind, err) }),
            .confidential = true,
        };
        return .{
            .id = if (custom) id else if (r.kind == .compress) "OnCompressArchiveComplete" else "OnExtractArchiveComplete",
            .refs = try a.dupe(?Bytes, &.{
                id, try std.fmt.allocPrint(a, "{d}", .{stats.files}), try std.fmt.allocPrint(a, "{d}", .{stats.archive}), try std.fmt.allocPrint(a, "{d}", .{stats.bytes}),
            }),
            .confidential = true,
        };
    }
};

const Job = struct {
    io: Io,
    gpa: Allocator,
    wake: *Io.Event,
    root: Bytes,
    master: Bytes,
    request: Request,
    generation: u64,
    depth: u8,
    thread: ?std.Thread = null,
    done: Io.Event = .unset,
    cancelled: Io.Event = .unset,
    result: anyerror!Stats = undefined,

    fn launch(self: *Job) void {
        self.thread = std.Thread.spawn(.{}, work, .{self}) catch |err| {
            self.finish(err);
            return;
        };
    }

    fn work(self: *Job) void {
        self.finish(execute(self.io, self.gpa, self.root, self.master, self.request, &self.cancelled));
    }

    fn finish(self: *Job, result: anyerror!Stats) void {
        self.result = result;
        self.done.set(self.io);
        self.wake.set(self.io);
    }

    fn destroy(self: *Job) void {
        if (self.thread) |thread| thread.join();
        const a = self.gpa;
        std.crypto.secureZero(u8, @constCast(self.request.password));
        a.free(self.request.password);
        a.free(self.request.event);
        a.free(self.request.zip);
        a.free(self.request.dir);
        a.destroy(self);
    }
};

pub const Queue = struct {
    // Playback stops at its first synchronous request. Keep a dedicated
    // slot for it even when the entire asynchronous budget is in use.
    const async_limit = 8;
    jobs: [async_limit + 1]*Job = undefined,
    count: usize = 0,

    pub fn pending(self: *const Queue) bool {
        return self.count != 0;
    }

    pub fn submit(self: *Queue, io: Io, gpa: Allocator, wake: *Io.Event, root: Bytes, master: Bytes, r: Request, generation: u64, depth: u8) !void {
        if (r.invalid) return error.InvalidParameter;
        if (self.count == self.jobs.len or (r.event.len != 0 and self.count >= async_limit)) return error.QueueFull;
        const job = try gpa.create(Job);
        errdefer gpa.destroy(job);
        const zip = try gpa.dupe(u8, r.zip);
        errdefer gpa.free(zip);
        const dir = try gpa.dupe(u8, r.dir);
        errdefer gpa.free(dir);
        const event = try gpa.dupe(u8, r.event);
        errdefer gpa.free(event);
        // root, master and the bridge wake event live for the entire session.
        job.* = .{
            .io = io,
            .gpa = gpa,
            .wake = wake,
            .root = root,
            .master = master,
            .generation = generation,
            .depth = depth,
            .request = .{ .kind = r.kind, .zip = zip, .dir = dir, .event = event, .password = try gpa.dupe(u8, r.password) },
        };
        self.jobs[self.count] = job;
        self.count += 1;
        if (self.count == 1) job.launch();
    }

    pub fn blocked(self: *const Queue, generation: u64) bool {
        for (self.jobs[0..self.count]) |job| if (job.request.event.len == 0 and job.generation == generation and !job.cancelled.isSet()) return true;
        return false;
    }

    pub fn cancel(self: *Queue) void {
        if (!self.pending()) return;
        self.jobs[0].cancelled.set(self.jobs[0].io);
        for (self.jobs[1..self.count]) |job| job.destroy();
        self.count = 1;
    }

    pub fn deinit(self: *Queue) void {
        self.cancel();
        if (self.pending()) self.jobs[0].destroy();
        self.count = 0;
    }

    const Completion = struct { event: ?t.Event, depth: u8 };

    pub fn take(self: *Queue, a: Allocator, generation: u64) !?Completion {
        if (!self.pending()) return null;
        // Interrupted synchronous programs no longer own a wait or a result.
        // Asynchronous operations, on the other hand, outlive the talk.
        var n: usize = 0;
        for (self.jobs[0..self.count], 0..) |job, index| {
            if (job.request.event.len == 0 and job.generation != generation) {
                if (index != 0) {
                    job.destroy();
                    continue;
                }
                job.cancelled.set(job.io);
            }
            self.jobs[n] = job;
            n += 1;
        }
        self.count = n;
        const job = self.jobs[0];
        if (!job.done.isSet()) return null;
        self.count -= 1;
        std.mem.copyForwards(*Job, self.jobs[0..self.count], self.jobs[1 .. self.count + 1]);
        defer if (self.pending()) self.jobs[0].launch();
        defer job.destroy();
        if (job.cancelled.isSet()) return null;
        return .{
            .event = if (job.request.event.len == 0) null else try job.request.callback(a, job.result),
            .depth = job.depth,
        };
    }
};

const testing = std.testing;

test "script archive cancelled queue drops unstarted work and callbacks" {
    var f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    var queue: Queue = .{};
    defer queue.deinit();
    var wake: Io.Event = .unset;
    const first: Request = .{ .kind = .compress, .zip = "data/first.zip", .dir = "data/from", .event = "OnFirst" };
    try queue.submit(io, testing.allocator, &wake, f.root, f.master, first, 1, 2);
    try queue.submit(io, testing.allocator, &wake, f.root, f.master, .{ .kind = .compress, .zip = "data/second.zip", .dir = "data/from" }, 1, 2);
    try testing.expect(queue.blocked(1));
    queue.cancel();
    try wake.wait(io);
    try testing.expect(try queue.take(f.arena.allocator(), 1) == null);
    try testing.expect(!queue.pending());
    try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(io, "ghost/master/data/second.zip", .{}));
}

test "script archive custom failures append Failure and default callbacks retain the operation ID" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const r: Request = .{ .kind = .extract, .zip = "data/in", .dir = "data/out", .event = "OnRead" };
    const failure = try r.callback(a, error.PasswordMismatch);
    try testing.expectEqualStrings("OnReadFailure", failure.id);
    try testing.expectEqualStrings("OnRead", failure.refs[0].?);
    try testing.expectEqualStrings("password mismatch", failure.refs[1].?);
    var named = r;
    named.event = "myID";
    const success = try named.callback(a, .{ .files = 2, .archive = 140, .bytes = 21 });
    try testing.expectEqualStrings("OnExtractArchiveComplete", success.id);
    try testing.expectEqualStrings("myID", success.refs[0].?);
    try testing.expectEqualStrings("2", success.refs[1].?);
    try testing.expectEqualStrings("140", success.refs[2].?);
    try testing.expectEqualStrings("21", success.refs[3].?);
}

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    root: Bytes,
    master: Bytes,
    cancel: std.Io.Event = .unset,

    fn init() !Fixture {
        const io = testing.io;
        var f: Fixture = .{ .tmp = testing.tmpDir(.{}), .arena = .init(testing.allocator), .root = undefined, .master = undefined };
        errdefer f.deinit();
        try f.tmp.dir.createDirPath(io, "ghost/master/data/from/sub");
        f.root = try f.tmp.dir.realPathFileAlloc(io, ".", f.arena.allocator());
        f.master = try f.tmp.dir.realPathFileAlloc(io, "ghost/master", f.arena.allocator());
        try f.tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/data/from/sub/あ", .data = "abc\x00def" });
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.tmp.cleanup();
        f.arena.deinit();
    }

    fn run(f: *Fixture, r: Request) !Stats {
        return execute(testing.io, testing.allocator, f.root, f.master, r, &f.cancel);
    }

    fn expectClean(f: *Fixture) !void {
        const dir = try f.tmp.dir.openDir(testing.io, "ghost/master/data", .{ .iterate = true });
        defer dir.close(testing.io);
        var it = dir.iterate();
        while (try it.next(testing.io)) |entry| try testing.expect(!std.mem.startsWith(u8, entry.name, ".yassp-"));
    }
};

test "script archive round trips UTF-8 binary contents and never replaces a destination" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const io = testing.io;
    for ([_]Bytes{ "", "password" }, 0..) |password, i| {
        const zip = try std.fmt.allocPrint(a, "{s}/data/file{d}.zip", .{ f.master, i });
        const dir = try std.fmt.allocPrint(a, "data/out{d}/nested", .{i});
        const pack: Request = .{ .kind = .compress, .zip = zip, .dir = "data\\from", .password = password };
        const stats = try f.run(pack);
        try testing.expectEqual(1, stats.files);
        try testing.expectEqual(7, stats.bytes);
        try testing.expectEqual((try Io.Dir.cwd().statFile(io, zip, .{})).size, stats.archive);
        try testing.expectError(error.PathAlreadyExists, f.run(pack));
        var unpack: Request = .{ .kind = .extract, .zip = zip, .dir = dir };
        if (password.len != 0) {
            try testing.expectError(error.ZipEncryptionUnsupported, f.run(unpack));
            unpack.password = password;
        }
        try testing.expectEqualDeep(stats, try f.run(unpack));
        const path = try std.fs.path.join(a, &.{ f.master, dir, "sub", "あ" });
        try testing.expectEqualStrings("abc\x00def", try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(8)));
        try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = "keep" });
        try testing.expectError(error.PathAlreadyExists, f.run(unpack));
        try testing.expectEqualStrings("keep", try Io.Dir.cwd().readFileAlloc(io, path, a, .limited(8)));
        try f.expectClean();
    }
}

test "script archive validates independent 7-Zip AES deflate and authentication before publishing" {
    var f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    // 7z -mem=AES256 -ptest -sihello; mark stdin as a regular executable
    // rather than a FIFO in the central directory, leaving AE-2 data intact.
    var bytes: [232]u8 = undefined;
    _ = try std.fmt.hexToBytes(&bytes, "504b03043300010063006c1b9c5d0000" ++
        "0000ffffffffffffffff05001f0068656c6c6f010010000d000000000000002e" ++
        "000000000000000199070002004145030800ad2a633843a462577d621f1b7054" ++
        "d331598f26f0b1795007b1baab56c5d7c053fc4a17de370af3904447209596f0" ++
        "504b01023f033300010063006c1b9c5d000000002e0000000d00000005002f00" ++
        "0000000000002080ed810000000068656c6c6f0a0020000000000001001800ed" ++
        "7fff4b3896dd0100000000000000000000000000000000019907000200414503" ++
        "0800504b0506000000000100010062000000700000000000");
    const r: Request = .{ .kind = .extract, .zip = "data/in.zip", .dir = "data/out", .password = "test" };
    bytes[111] ^= 1;
    try f.tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/data/in.zip", .data = &bytes });
    try testing.expectError(error.ZipMismatchCrc32, f.run(r));
    bytes[111] ^= 1;
    try f.tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/data/in.zip", .data = &bytes });
    var wrong = r;
    wrong.password = "wrong";
    try testing.expectError(error.PasswordMismatch, f.run(wrong));
    _ = try f.run(r);
    try testing.expectEqualStrings("archive test ", try f.tmp.dir.readFileAlloc(io, "ghost/master/data/out/hello", f.arena.allocator(), .limited(32)));
    if (Io.File.Permissions.has_executable_bit) {
        const stat = try f.tmp.dir.statFile(io, "ghost/master/data/out/hello", .{});
        try testing.expectEqual(0, stat.permissions.toMode() & 0o111);
    }
}

test "script archive rejects escapes, aliases, special sources and cancelled output" {
    var f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const pack: Request = .{ .kind = .compress, .zip = "data/out.zip", .dir = "data/from" };
    for ([_]Bytes{ "../out.zip", "data/../out.zip", "data//out.zip", "data/CON", "data/other:stream", "C:/out.zip", "data2/out.zip", "out.zip", "data/from/sub/out.zip" }) |path| {
        var bad = pack;
        bad.zip = path;
        try testing.expectError(error.UnsafePath, f.run(bad));
    }
    if (@import("builtin").os.tag != .windows) {
        try f.tmp.dir.symLink(io, "../..", "ghost/master/data/escape", .{ .is_directory = true });
        try testing.expectError(error.UnsafePath, f.run(.{ .kind = .compress, .zip = "data/escape/out.zip", .dir = pack.dir }));
        try f.tmp.dir.symLink(io, "../../..", "ghost/master/data/from/link", .{ .is_directory = true });
        try testing.expectError(error.UnsafePath, f.run(pack));
    }
    try f.tmp.dir.createDirPath(io, "ghost/master/data/large");
    const large = try f.tmp.dir.createFile(io, "ghost/master/data/large/huge", .{});
    defer large.close(io);
    try large.setLength(io, 16 * 1024 * 1024 + 1);
    try testing.expectError(error.ZipTooLarge, f.run(.{ .kind = .compress, .zip = pack.zip, .dir = "data/large" }));
    f.cancel.set(io);
    try testing.expectError(error.Canceled, f.run(pack));
    try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(io, "ghost/master/data/out.zip", .{}));
    try f.expectClean();
}

test "script archive discards already extracted files on duplicate names and traversal" {
    var f = try Fixture.init();
    defer f.deinit();
    const io = testing.io;
    const r: Request = .{ .kind = .extract, .zip = "data/bad.zip", .dir = "data/out" };
    for ([_]Bytes{ "Dir/test", "../escaped" }, [_]anyerror{ error.ZipPathCollision, error.ZipBadFilename }) |bad, err| {
        {
            const file = try f.tmp.dir.createFile(io, "ghost/master/data/bad.zip", .{});
            defer file.close(io);
            var buf: [256]u8 = undefined;
            var zip: Writer = .{ .writer = file.writer(io, &buf), .a = f.arena.allocator() };
            try zip.add("dir/test", "first");
            try zip.add(bad, "second");
            try zip.finish();
        }
        try testing.expectError(err, f.run(r));
        try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(io, "ghost/master/data/out", .{}));
        try testing.expectError(error.FileNotFound, f.tmp.dir.statFile(io, "ghost/master/data/escaped", .{}));
        try f.expectClean();
    }
}
