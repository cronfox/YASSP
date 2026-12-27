//! Linux Ninix shared-memory rendezvous. Only the socket path lives here.
const std = @import("std");
const builtin = @import("builtin");
const c = std.c;
const linux = std.os.linux;
const testing = std.testing;

pub const name: [:0]const u8 = "/ninix";
pub const Layout = enum { kagari, ninixw };

// musl's sem_t is an array of C ints. Zig's Linux bindings instead
// require pointer alignment, which is too strong for Kagari on LP64 musl.
const Sem = if (builtin.abi.isMusl()) extern struct {
    words: [4 * @sizeOf(c_long) / @sizeOf(c_int)]c_int,
} else c.sem_t;
const semaphore = if (builtin.abi.isMusl()) struct {
    extern "c" fn sem_init(*Sem, c_int, c_uint) c_int;
    extern "c" fn sem_trywait(*Sem) c_int;
    extern "c" fn sem_getvalue(*Sem, *c_int) c_int;
    extern "c" fn sem_post(*Sem) c_int;
} else c;

fn Record(comptime layout: Layout) type {
    return switch (layout) {
        .kagari => extern struct { size: u32, sem: Sem, path: [c.PATH_MAX]u8 },
        .ninixw => extern struct { sem: Sem, size: u32, path: [c.PATH_MAX]u8 },
    };
}

const shm_dir = "/dev/shm";
const ObjectPath = [shm_dir.len + 1 + c.NAME_MAX + 1]u8;

fn objectPath(buffer: *ObjectPath, object: [:0]const u8) ![:0]const u8 {
    if (object.len < 2 or object[0] != '/' or std.mem.findAny(u8, object[1..], "/\x00") != null or
        std.mem.eql(u8, object, "/.") or std.mem.eql(u8, object, "/..")) return error.InvalidLocator;
    return std.fmt.bufPrintSentinel(buffer, shm_dir ++ "{s}", .{object}, 0) catch error.NameTooLong;
}

fn check(rc: c_int) !c_int {
    return switch (c.errno(rc)) {
        .SUCCESS => rc,
        .EXIST => error.AddressInUse,
        .NOENT => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        .NAMETOOLONG => error.NameTooLong,
        .INVAL => error.InvalidLocator,
        .NOSPC => error.NoSpaceLeft,
        .OPNOTSUPP => error.OperationNotSupported,
        else => |e| std.posix.unexpectedErrno(e),
    };
}

fn metadata(fd: c.fd_t) !linux.Statx {
    var stat: linux.Statx = undefined;
    const result = linux.statx(fd, "", linux.AT.EMPTY_PATH, .BASIC_STATS, &stat);
    if (linux.errno(result) != .SUCCESS) return error.StatFailed;
    return stat;
}

fn requirePrivate(stat: *const linux.Statx) !void {
    if (stat.uid != c.geteuid() or stat.mode & 0o7777 != 0o600) return error.AccessDenied;
}

const Mapping = []align(std.heap.page_size_min) u8;
fn map(fd: c.fd_t, size: usize) !Mapping {
    return std.posix.mmap(null, size, .{ .READ = true, .WRITE = true }, .{ .TYPE = .SHARED }, fd, 0);
}

fn validateDirectory(directory: []const u8) !void {
    if (directory.len < 2 or directory[0] != '/' or
        std.mem.findScalar(u8, directory, 0) != null or
        !std.unicode.utf8ValidateSlice(directory)) return error.InvalidLocator;
    var parts = std.mem.splitScalar(u8, directory[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, ".."))
            return error.InvalidLocator;
    }
}

pub const Owner = struct {
    object: [:0]const u8,
    fd: c.fd_t,
    layout: Layout,

    fn writePath(record: anytype, dir: []const u8, suffix: []const u8) void {
        @memcpy(record.path[0..dir.len], dir);
        @memcpy(record.path[dir.len..][0..suffix.len], suffix);
        record.path[dir.len + suffix.len] = 0;
        @atomicStore(u32, &record.size, @intCast(dir.len + suffix.len), .release);
    }

    /// The object name must remain valid until close. Only a newly created
    /// object may be sized or initialized, even if the old one appears stale.
    pub fn publish(object: [:0]const u8, layout: Layout, directory: []const u8) !Owner {
        const dir = std.mem.trimEnd(u8, directory, "/");
        try validateDirectory(dir);
        const suffix: []const u8 = if (layout == .kagari) "/" else "/ninix";
        if (dir.len + suffix.len >= c.PATH_MAX) return error.NameTooLong;

        var path_buf: ObjectPath = undefined;
        const path = try objectPath(&path_buf, object);
        // A foreign peer may mmap and touch the semaphore as soon as the
        // name appears. Keep the inode anonymous until the record is ready.
        const fd = try check(c.open(shm_dir, .{
            .ACCMODE = .RDWR,
            .TMPFILE = true,
            .DIRECTORY = true,
            .CLOEXEC = true,
        }, @as(c_uint, 0o600)));
        errdefer _ = c.close(fd);
        if (c.fchmod(fd, 0o600) != 0) return error.AccessDenied;
        switch (layout) {
            inline else => |abi| {
                const size = @sizeOf(Record(abi));
                if (c.ftruncate(fd, size) != 0) return error.TruncateFailed;
                const data = try map(fd, size);
                defer std.posix.munmap(data);
                const record: *Record(abi) = @ptrCast(data.ptr);
                if (semaphore.sem_init(&record.sem, 1, 1) != 0) return error.SemaphoreFailed;
                writePath(record, dir, suffix);
            },
        }
        // linkat is atomic and cannot replace an existing destination.
        var source_buf: [32]u8 = undefined;
        const source = std.fmt.bufPrintSentinel(&source_buf, "/proc/self/fd/{d}", .{fd}, 0) catch unreachable;
        _ = try check(c.linkat(linux.AT.FDCWD, source.ptr, linux.AT.FDCWD, path.ptr, linux.AT.SYMLINK_FOLLOW));
        return .{ .object = object, .fd = fd, .layout = layout };
    }

    fn ownedFile(self: *const Owner, path: [:0]const u8) !?linux.Statx {
        const own = try metadata(self.fd);
        var now: linux.Statx = undefined;
        switch (linux.errno(linux.statx(linux.AT.FDCWD, path.ptr, linux.AT.SYMLINK_NOFOLLOW, .BASIC_STATS, &now))) {
            .NOENT => return null,
            .SUCCESS => {},
            else => return error.StatFailed,
        }
        if (own.ino != now.ino or own.dev_major != now.dev_major or own.dev_minor != now.dev_minor) return error.AddressInUse;
        return own;
    }

    pub fn republish(self: *Owner, directory: []const u8) !void {
        var path_buf: ObjectPath = undefined;
        const own = try self.ownedFile(try objectPath(&path_buf, self.object)) orelse {
            // Exclusive link, never unlink a competing publisher to retry.
            const replacement = try publish(self.object, self.layout, directory);
            _ = c.close(self.fd);
            self.* = replacement;
            return;
        };
        try requirePrivate(&own);
        const dir = std.mem.trimEnd(u8, directory, "/");
        try validateDirectory(dir);
        const suffix: []const u8 = if (self.layout == .kagari) "/" else "/ninix";
        if (dir.len + suffix.len >= c.PATH_MAX) return error.NameTooLong;
        switch (self.layout) {
            inline else => |abi| {
                const size = @sizeOf(Record(abi));
                if (own.size != size) return error.InvalidLocator;
                const data = try map(self.fd, size);
                defer std.posix.munmap(data);
                const record: *Record(abi) = @ptrCast(data.ptr);
                try acquire(&record.sem);
                defer _ = semaphore.sem_post(&record.sem);
                writePath(record, dir, suffix);
            },
        }
    }

    pub fn close(self: *Owner) void {
        defer _ = c.close(self.fd);
        // Cleanup must also work after hitting the descriptor limit.
        var path_buf: ObjectPath = undefined;
        const path = objectPath(&path_buf, self.object) catch return;
        _ = (self.ownedFile(path) catch return) orelse return;
        // Existing readers can still have the object mapped. Do not destroy
        // their semaphore; Linux reclaims it with the last mapping.
        _ = c.unlink(path.ptr);
    }
};

// Both C structs can have identical sizeof. Probe only length and the leading
// slash, never a semaphore operation: the other ABI's lock may be path data.
// A binary semaphore at byte zero (0 or 1) cannot be a directory length.
fn candidatePath(record: anytype) ?[]const u8 {
    const len = @atomicLoad(u32, &record.size, .acquire);
    if (len < 2 or len >= record.path.len or record.path[0] != '/') return null;
    return record.path[0..len];
}

fn probe(data: Mapping) !Layout {
    var match: ?Layout = null;
    inline for (.{ Layout.kagari, Layout.ninixw }) |abi| {
        if (data.len == @sizeOf(Record(abi)) and candidatePath(@as(*Record(abi), @ptrCast(data.ptr))) != null) {
            if (match != null) return error.InvalidLocator;
            match = abi;
        }
    }
    return match orelse error.InvalidLocator;
}

fn acquire(sem: *Sem) !void {
    var count: c_int = undefined;
    if (semaphore.sem_getvalue(sem, &count) != 0 or count < 0 or count > 1) return error.InvalidLocator;
    // Relative sleeps keep a dead peer's lock bounded even across wall-clock
    // changes. Never enter a blocking wait on a foreign semaphore.
    var remaining: usize = 25;
    while (true) : (remaining -= 1) {
        switch (c.errno(semaphore.sem_trywait(sem))) {
            .SUCCESS => return,
            .AGAIN => if (remaining == 0) return error.Timeout,
            else => return error.SemaphoreFailed,
        }
        _ = c.nanosleep(&.{ .sec = 0, .nsec = 4_000_000 }, null);
    }
}

fn isDirectory(path: []const u8) !bool {
    const pathname = try std.posix.toPosixPath(path);
    var stat: linux.Statx = undefined;
    return linux.statx(linux.AT.FDCWD, &pathname, 0, .{ .TYPE = true }, &stat) == 0 and linux.S.ISDIR(stat.mode);
}

pub fn discover(arena: std.mem.Allocator, object: [:0]const u8) ![]const u8 {
    if (std.mem.findScalar(u8, object, 0) != null) return error.InvalidLocator;
    const flags: c.O = .{ .ACCMODE = .RDWR, .CLOEXEC = true };
    const fd = try check(c.shm_open(object.ptr, @bitCast(flags), 0));
    defer _ = c.close(fd);
    const stat = try metadata(fd);
    try requirePrivate(&stat);
    if (!linux.S.ISREG(stat.mode) or
        (stat.size != @sizeOf(Record(.kagari)) and stat.size != @sizeOf(Record(.ninixw))))
        return error.InvalidLocator;

    const data = try map(fd, @intCast(stat.size));
    defer std.posix.munmap(data);
    switch (try probe(data)) {
        inline else => |abi| {
            const record: *Record(abi) = @ptrCast(data.ptr);
            try acquire(&record.sem);
            defer _ = semaphore.sem_post(&record.sem);
            const path = candidatePath(record) orelse return error.InvalidLocator;
            const dir = std.mem.trimEnd(u8, path, "/");
            try validateDirectory(dir);
            if (std.mem.endsWith(u8, path, "/ninix") and !try isDirectory(path)) {
                if (path.len == "/ninix".len) return error.InvalidLocator;
                return arena.dupe(u8, path[0 .. path.len - "/ninix".len]);
            }
            return arena.dupe(u8, dir);
        },
    }
}

fn testName(buffer: *[48]u8) [:0]const u8 {
    var nonce: [16]u8 = undefined;
    testing.io.random(&nonce);
    return std.fmt.bufPrintSentinel(buffer, "/yassp-test-{x}", .{&nonce}, 0) catch unreachable;
}

fn expectDirectory(object: [:0]const u8, directory: []const u8) !void {
    const actual = try discover(testing.allocator, object);
    defer testing.allocator.free(actual);
    try testing.expectEqualStrings(directory, actual);
}

test "publication is exclusive, private and removed on close" {
    var buffer: [48]u8 = undefined;
    const object = testName(&buffer);
    {
        var owner = try Owner.publish(object, .kagari, "/tmp/音");
        defer owner.close();
        try testing.expectEqual(0o600, (try metadata(owner.fd)).mode & 0o777);
        try testing.expectError(error.AddressInUse, Owner.publish(object, .ninixw, "/other"));
        try expectDirectory(object, "/tmp/音");
    }
    try testing.expectError(error.FileNotFound, discover(testing.allocator, object));
}

fn expectChildSuccess(pid: c.pid_t) !void {
    var status: c_int = undefined;
    while (c.waitpid(pid, &status, 0) == -1) {
        if (c.errno(@as(c_int, -1)) != .INTR) return error.WaitFailed;
    }
    try testing.expectEqual(0, status);
}

test "a publisher interrupted at ftruncate leaves no visible zero-length locator" {
    var buffer: [48]u8 = undefined;
    const object = testName(&buffer);
    const pid = c.fork();
    if (pid == -1) return error.ForkFailed;
    if (pid == 0) {
        // Stop inside ftruncate, without running any Zig cleanup.
        const handler = struct {
            fn stop(_: c.SIG) callconv(.c) void {
                c._exit(0);
            }
        };
        std.posix.sigaction(.XFSZ, &.{
            .handler = .{ .handler = handler.stop },
            .mask = std.mem.zeroes(c.sigset_t),
            .flags = 0,
        }, null);
        if (c.setrlimit(.FSIZE, &.{ .cur = 0, .max = 0 }) != 0) c._exit(1);
        _ = Owner.publish(object, .kagari, "/tmp/peer") catch c._exit(2);
        c._exit(3);
    }
    defer _ = c.shm_unlink(object.ptr);
    try expectChildSuccess(pid);
    try testing.expectError(error.FileNotFound, discover(testing.allocator, object));
}

test "cleanup works when no more descriptors can be opened" {
    var buffer: [48]u8 = undefined;
    const object = testName(&buffer);
    var owner = try Owner.publish(object, .kagari, "/tmp/peer");
    defer owner.close();
    const pid = c.fork();
    if (pid == -1) return error.ForkFailed;
    if (pid == 0) {
        if (c.setrlimit(.NOFILE, &.{ .cur = 0, .max = 0 }) != 0) c._exit(1);
        owner.close();
        c._exit(0);
    }
    try expectChildSuccess(pid);
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.FileNotFound, discover(arena.allocator(), object));
}

test "a real directory named ninix without trailing slash is not the control socket" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(testing.io, "ninix");
    const dir = try tmp.dir.realPathFileAlloc(testing.io, "ninix", testing.allocator);
    defer testing.allocator.free(dir);
    var buffer: [48]u8 = undefined;
    const object = testName(&buffer);
    var owner = try Owner.publish(object, .kagari, dir);
    defer owner.close();
    const data = try map(owner.fd, @intCast((try metadata(owner.fd)).size));
    defer std.posix.munmap(data);
    const size: *u32 = @ptrCast(data.ptr);
    size.* -= 1;
    try expectDirectory(object, dir);
}

test "FMO refresh repairs an owned locator without replacing another publisher" {
    var buffer: [48]u8 = undefined;
    const object = testName(&buffer);
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const live = try tmp.dir.realPathFileAlloc(testing.io, ".", testing.allocator);
    defer testing.allocator.free(live);
    const old = try std.fs.path.join(testing.allocator, &.{ live, "old" });
    defer testing.allocator.free(old);
    inline for (.{ Layout.kagari, Layout.ninixw }) |layout| {
        var owner = try Owner.publish(object, layout, old);
        defer owner.close();
        try owner.republish(live);
        try expectDirectory(object, live);
        try testing.expectEqual(0, c.shm_unlink(object.ptr));
        var foreign = try Owner.publish(object, layout, old);
        defer foreign.close();
        try testing.expectError(error.AddressInUse, owner.republish(live));
        try expectDirectory(object, old);
    }
}

test "closing an unlinked owner does not remove its replacement" {
    var buffer: [48]u8 = undefined;
    const object = testName(&buffer);
    var replacement = blk: {
        var old = try Owner.publish(object, .kagari, "/tmp/old");
        defer old.close();
        try testing.expectEqual(0, c.shm_unlink(object.ptr));
        break :blk try Owner.publish(object, .ninixw, "/tmp/new");
    };
    defer replacement.close();
    try expectDirectory(object, "/tmp/new");
}

test "native layouts publish distinct paths and accept directory or socket from either peer" {
    var buffer: [48]u8 = undefined;
    const object = testName(&buffer);
    inline for (.{ Layout.kagari, Layout.ninixw }) |layout| {
        var owner = try Owner.publish(object, layout, "/tmp/音/");
        defer owner.close();
        const data = try map(owner.fd, @intCast((try metadata(owner.fd)).size));
        defer std.posix.munmap(data);
        const len_offset = if (layout == .kagari) 0 else @sizeOf(c.sem_t);
        const alignment = if (builtin.abi.isMusl()) 4 else @alignOf(c_long);
        const path_offset = @sizeOf(c.sem_t) + (if (layout == .kagari) alignment else 4);
        try testing.expectEqual(c.PATH_MAX + @sizeOf(c.sem_t) + alignment, data.len);
        const len: *u32 = @ptrCast(&data[len_offset]);
        const path = data[path_offset..];
        const expected = if (layout == .kagari) "/tmp/音/" else "/tmp/音/ninix";
        try testing.expectEqualStrings(expected, path[0..len.*]);
        try expectDirectory(object, "/tmp/音");
        for ([_][]const u8{ "/peer", "/peer/", "/peer/ninix" }) |peer| {
            @memcpy(path[0..peer.len], peer);
            len.* = @intCast(peer.len);
            try expectDirectory(object, "/peer");
        }
    }
}

test "reject unsafe permissions, malformed lengths, invalid paths and truncated objects" {
    var buffer: [48]u8 = undefined;
    const object = testName(&buffer);
    var owner = try Owner.publish(object, .ninixw, "/tmp/ok");
    defer owner.close();
    try testing.expectEqual(0, c.fchmod(owner.fd, 0o666));
    try testing.expectError(error.AccessDenied, discover(testing.allocator, object));
    try testing.expectError(error.AccessDenied, owner.republish("/tmp/changed"));
    try testing.expectEqual(0o666, (try metadata(owner.fd)).mode & 0o7777);
    try testing.expectEqual(0, c.fchmod(owner.fd, 0o600));
    const size = (try metadata(owner.fd)).size;
    {
        const data = try map(owner.fd, @intCast(size));
        defer std.posix.munmap(data);
        const len: *u32 = @ptrCast(&data[@sizeOf(c.sem_t)]);
        const path = data[@sizeOf(c.sem_t) + 4 ..];
        try testing.expectEqualStrings("/tmp/ok/ninix", path[0..len.*]);
        for ([_][]const u8{ "", "/", "relative", "/tmp/../other", "/tmp/\x00suffix", "/tmp/\xff" }) |bad| {
            @memcpy(path[0..bad.len], bad);
            len.* = @intCast(bad.len);
            try testing.expectError(error.InvalidLocator, discover(testing.allocator, object));
        }
        len.* = std.math.maxInt(u32);
        try testing.expectError(error.InvalidLocator, discover(testing.allocator, object));
    }
    try testing.expectEqual(0, c.ftruncate(owner.fd, @intCast(size - 1)));
    try testing.expectError(error.InvalidLocator, discover(testing.allocator, object));
}

test "ambiguous headers are rejected without waiting on either candidate" {
    var buffer: [48]u8 = undefined;
    const object = testName(&buffer);
    var owner = try Owner.publish(object, .kagari, "/peer");
    defer owner.close();
    const data = try map(owner.fd, @intCast((try metadata(owner.fd)).size));
    defer std.posix.munmap(data);
    // The tail of Kagari's semaphore overlaps ninixw's length, and on
    // 8-byte aligned ABIs also the first four bytes of its path.
    const alternate_len: *u32 = @ptrCast(&data[@sizeOf(c.sem_t)]);
    alternate_len.* = if (@alignOf(Sem) == 8) 10 else 6;
    if (@alignOf(Sem) == 8) @memcpy(data[@sizeOf(c.sem_t) + 4 ..][0..4], "/abc");
    try testing.expectError(error.InvalidLocator, discover(testing.allocator, object));
}

test "a counting semaphore cannot provide exclusive locator access" {
    var buffer: [48]u8 = undefined;
    const object = testName(&buffer);
    var owner = try Owner.publish(object, .kagari, "/tmp/peer");
    defer owner.close();
    const data = try map(owner.fd, @intCast((try metadata(owner.fd)).size));
    defer std.posix.munmap(data);
    const sem: *Sem = @ptrCast(&data[@alignOf(Sem)]);
    try testing.expectEqual(0, semaphore.sem_post(sem));
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    try testing.expectError(error.InvalidLocator, discover(arena.allocator(), object));
}

test "held semaphore times out without claiming or releasing another holder's lock" {
    var buffer: [48]u8 = undefined;
    const object = testName(&buffer);
    var owner = try Owner.publish(object, .ninixw, "/tmp/busy");
    defer owner.close();
    const data = try map(owner.fd, @intCast((try metadata(owner.fd)).size));
    defer std.posix.munmap(data);
    const sem: *Sem = @ptrCast(data.ptr);
    try testing.expectEqual(0, semaphore.sem_trywait(sem));
    try testing.expectError(error.Timeout, discover(testing.allocator, object));
    try testing.expectEqual(-1, semaphore.sem_trywait(sem));
    try testing.expectEqual(0, semaphore.sem_post(sem));
    try expectDirectory(object, "/tmp/busy");
}
