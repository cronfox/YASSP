const std = @import("std");
const builtin = @import("builtin");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;

const windows = std.os.windows;

const FileInformation = extern struct {
    attributes: u32,
    creation_time: windows.FILETIME,
    last_access_time: windows.FILETIME,
    last_write_time: windows.FILETIME,
    volume_serial: u32,
    size_high: u32,
    size_low: u32,
    links: u32,
    index_high: u32,
    index_low: u32,
};

extern "kernel32" fn GetFileInformationByHandle(windows.HANDLE, *FileInformation) callconv(.winapi) i32;
extern "kernel32" fn CreateMutexA(?*const anyopaque, i32, [*:0]const u8) callconv(.winapi) ?windows.HANDLE;

/// Windows uses the existence of a non-inheritable named object, not mutex
/// ownership (which is recursive on the same thread) or NtLockFile. POSIX
/// locks the open file description, independently for each contender.
pub const Lease = struct {
    handle: if (builtin.os.tag == .windows) windows.HANDLE else void,

    pub fn acquire(io: std.Io, dir: std.Io.Dir, file: std.Io.File, role: enum { owner, install }) !?Lease {
        if (builtin.os.tag != .windows) {
            if (!try file.tryLock(io, .exclusive)) return null;
            return .{ .handle = {} };
        }

        // The opened profile directory's volume and file index identify it
        // independently of path casing, aliases and spelling.
        var info: FileInformation = undefined;
        if (GetFileInformationByHandle(dir.handle, &info) == 0) return windows.unexpectedError(windows.GetLastError());
        var buf: [64]u8 = undefined;
        // A second desktop session can open this same profile (e.g. RDP).
        const name = try std.mem.printSentinel(&buf, "Global\\YASSP.{s}.{x}.{x}.{x}", .{
            @tagName(role), info.volume_serial, info.index_high, info.index_low,
        }, 0);
        const handle = CreateMutexA(null, 0, name.ptr) orelse return windows.unexpectedError(windows.GetLastError());
        if (windows.GetLastError() == .ALREADY_EXISTS) {
            windows.CloseHandle(handle);
            return null;
        }
        return .{ .handle = handle };
    }

    pub fn release(self: Lease, io: std.Io, file: std.Io.File) void {
        if (builtin.os.tag == .windows) windows.CloseHandle(self.handle) else file.unlock(io);
    }
};

/// Resident ownership is the kernel lease, not the presence of the file.
/// Never unlink or replace it: openers must share the stamp and POSIX lock.
pub const Guard = struct {
    file: std.Io.File,
    lease: Lease,
    seen: Stamp,

    const filename = ".yassp.lock";
    const Stamp = [16]u8;
    // Preserve the on-disk layout: reserved byte, stamp, inbox session.
    const stamp_offset = 1;
    pub const inbox_offset = stamp_offset + @sizeOf(Stamp);

    fn checked(io: std.Io, file: std.Io.File) !std.Io.File {
        errdefer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file or stat.nlink != 1) return error.InvalidInstanceFile;
        return file;
    }

    pub fn openExisting(io: std.Io, dir: std.Io.Dir) !std.Io.File {
        return checked(io, try dir.openFile(io, filename, .{ .mode = .read_write, .follow_symlinks = false }));
    }

    pub fn acquire(io: std.Io, a: Allocator, base: Bytes) !?Guard {
        _ = a;
        return launch(io, base, false);
    }

    pub fn launch(io: std.Io, base: Bytes, explorer: bool) !?Guard {
        const dir = try std.Io.Dir.openDirAbsolute(io, base, .{});
        defer dir.close(io);

        // Both opens use CLOEXEC / non-inheritable handles. Only the creator
        // may make a new file; a contender opens the existing file as-is.
        const file = if (dir.createFile(io, filename, .{ .read = true, .exclusive = true })) |created|
            try checked(io, created)
        else |err| switch (err) {
            error.PathAlreadyExists => try openExisting(io, dir),
            else => return err,
        };
        errdefer file.close(io);

        // Sample before taking ownership: ignore requests from a previous run,
        // but never erase one arriving just after the lock succeeds.
        const seen = try readStamp(io, file);
        if (try Lease.acquire(io, dir, file, .owner)) |lease| {
            errdefer lease.release(io, file);
            // Invalidate a crashed resident's advertisement even when this
            // owner is a short-lived installer that never opens an inbox.
            if ((try file.stat(io)).size > inbox_offset) try file.setLength(io, inbox_offset);
            return .{ .file = file, .lease = lease, .seen = seen };
        }
        try signal(io, file, explorer);
        file.close(io);
        return null;
    }

    pub fn notify(io: std.Io, file: std.Io.File) !void {
        return signal(io, file, false);
    }

    fn signal(io: std.Io, file: std.Io.File, explorer: bool) !void {
        // Coalesce launches without a read-modify-write. The discriminator
        // can request a window, never an arbitrary package, script or action.
        var stamp: Stamp = undefined;
        io.random(stamp[1..]);
        stamp[0] = @intFromBool(explorer);
        try file.writePositionalAll(io, &stamp, stamp_offset);
    }

    fn readStamp(io: std.Io, file: std.Io.File) !Stamp {
        var stamp: Stamp = @splat(0);
        _ = try file.readPositionalAll(io, &stamp, stamp_offset);
        return stamp;
    }

    pub fn activated(self: *Guard, io: std.Io) !bool {
        const current = try readStamp(io, self.file);
        if (std.mem.eql(u8, &current, &self.seen)) return false;
        self.seen = current;
        return true;
    }

    pub fn wantsExplorer(self: *const Guard) bool {
        return self.seen[0] == 1;
    }

    pub fn close(self: *Guard, io: std.Io) void {
        self.lease.release(io, self.file);
        self.file.close(io);
    }
};

test "only the owner of the same base receives and consumes repeat launch requests" {
    const io = testing.io;
    const a = testing.allocator;
    var one = testing.tmpDir(.{});
    defer one.cleanup();
    var two = testing.tmpDir(.{});
    defer two.cleanup();
    const first = try one.dir.realPathFileAlloc(io, ".", a);
    defer a.free(first);
    const second = try two.dir.realPathFileAlloc(io, ".", a);
    defer a.free(second);

    var owner = (try Guard.acquire(io, a, first)) orelse return error.MissingOwner;
    defer owner.close(io);
    var other = (try Guard.acquire(io, a, second)) orelse return error.MissingOwner;
    defer other.close(io);
    try testing.expect(!try owner.activated(io));
    for (0..2) |_| {
        try testing.expect(try Guard.acquire(io, a, first) == null);
        try testing.expect(!try other.activated(io));
        try testing.expect(try owner.activated(io));
        try testing.expect(!owner.wantsExplorer());
        try testing.expect(!try owner.activated(io));
        try testing.expect(try Guard.launch(io, first, true) == null);
        try testing.expect(try owner.activated(io));
        try testing.expect(owner.wantsExplorer());
        try testing.expect(!try owner.activated(io));
    }
}

test "ownership is reacquired without replaying an unconsumed activation or leaking to children" {
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);

    for (0..2) |_| {
        var owner = (try Guard.acquire(io, a, base)) orelse return error.MissingOwner;
        defer owner.close(io);
        try testing.expect(!try owner.activated(io));
        if (builtin.os.tag == .linux) {
            const linux = std.os.linux;
            const flags = linux.fcntl(owner.file.handle, linux.F.GETFD, 0);
            try testing.expect(linux.errno(flags) == .SUCCESS and flags & linux.FD_CLOEXEC != 0);
        } else if (builtin.os.tag == .windows) {
            var flags: u32 = undefined;
            for ([_]std.os.windows.HANDLE{ owner.file.handle, owner.lease.handle }) |handle| {
                try testing.expect(GetHandleInformation(handle, &flags) != 0);
                try testing.expect(flags & 1 == 0); // HANDLE_FLAG_INHERIT
            }
        }
        try testing.expect(try Guard.acquire(io, a, base) == null);
    }
}

test "a new owner does not advertise a crashed resident's install inbox" {
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);

    var crashed = (try Guard.acquire(io, a, base)).?;
    try crashed.file.writePositionalAll(io, "0123456789abcdef0123456789abcdef", 17);
    crashed.close(io);

    var owner = (try Guard.acquire(io, a, base)).?;
    defer owner.close(io);
    try testing.expect((try owner.file.stat(io)).size <= 17);
    try testing.expect(try Guard.acquire(io, a, base) == null);
    try testing.expect(try owner.activated(io));
}

test "Windows profile aliases cannot acquire a second owner before release" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDir(io, "Profile", .default_dir);
    const base = try tmp.dir.realPathFileAlloc(io, "Profile", a);
    defer a.free(base);
    const alias = try std.fs.path.join(a, &.{ std.fs.path.dirname(base).?, "pROFILE", "." });
    defer a.free(alias);
    {
        var owner = (try Guard.acquire(io, a, base)).?;
        defer owner.close(io);
        try testing.expect(try Guard.acquire(io, a, alias) == null);
        try testing.expect(try owner.activated(io));
    }
    var next = (try Guard.acquire(io, a, alias)) orelse return error.MissingOwner;
    defer next.close(io);
    try testing.expect(!try next.activated(io));
}

test "a symlink cannot redirect the instance lock into another base" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    try tmp.dir.writeFile(io, .{ .sub_path = "other", .data = "data" });
    try tmp.dir.symLink(io, "other", ".yassp.lock", .{});
    try testing.expectError(error.SymLinkLoop, Guard.acquire(io, a, base));
}

extern "kernel32" fn GetHandleInformation(std.os.windows.HANDLE, *u32) callconv(.winapi) i32;
