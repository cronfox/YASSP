//! Ninix DirectSSTP: a local rendezvous and one stream socket per Ghost.
//! No protocol or script dispatch lives here; the caller pins the roster.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const socket = @import("../sstp/socket.zig");
const Unix = socket.Unix;
const locator = @import("ninix_locator.zig");
const fmo = @import("ninix_fmo.zig");
const Stop = std.atomic.Value(bool);
const Dispatch = *const fn (*anyopaque, Allocator, usize, Bytes) anyerror!Bytes;

pub const Layout = locator.Layout;
pub const Ghost = fmo.Ghost;
const command = "GetFMO\r\n";
const max_ghosts = 32;
const poll_ms = 50;

fn sameUser(peer: Io.net.Stream) bool {
    var cred: extern struct { pid: linux.pid_t, uid: linux.uid_t, gid: linux.gid_t } = undefined;
    var size: linux.socklen_t = @sizeOf(@TypeOf(cred));
    return linux.getsockopt(peer.socket.handle, linux.SOL.SOCKET, linux.SO.PEERCRED, std.mem.asBytes(&cred), &size) == 0 and
        size == @sizeOf(@TypeOf(cred)) and cred.uid == linux.geteuid();
}

const Path = [Io.net.UnixAddress.max_len - 1]u8;

fn connect(io: Io, directory: Bytes, basename: Bytes) !Io.net.Stream {
    var buf: Path = undefined;
    const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ directory, basename }) catch return error.NameTooLong;
    const peer = try Unix.connect(io, path);
    errdefer peer.close(io);
    if (!sameUser(peer)) return error.AccessDenied;
    return peer;
}

fn lookup(io: Io, arena: Allocator, directory: Bytes, target: Bytes) ![36]u8 {
    const peer = try connect(io, directory, "ninix");
    defer peer.close(io);
    try Unix.send(io, peer, command);
    var header: [4]u8 = undefined;
    try Unix.readExact(io, peer, &header);
    const size = std.mem.readInt(u32, &header, .little);
    if (size > fmo.max_size) return error.FrameTooLarge;
    const records = try arena.alloc(u8, size);
    defer arena.free(records);
    // The optional trailing NUL isn't counted. Don't wait for EOF: ninixw
    // permits another query on this same control connection.
    try Unix.readExact(io, peer, records);
    return fmo.resolve(records, target);
}

pub fn exchange(io: Io, arena: Allocator, target: Bytes, request: Bytes) !Bytes {
    const dir = locator.discover(arena, locator.name) catch |err| switch (err) {
        error.FileNotFound => return error.GhostNotFound,
        else => return err,
    };
    defer arena.free(dir);
    const id = try lookup(io, arena, dir, target);
    const peer = try connect(io, dir, &id);
    defer peer.close(io);
    return Unix.exchange(io, arena, peer, request);
}

fn createDirectory(io: Io, buf: *Path) !Bytes {
    var nonce: [16]u8 = undefined;
    try io.randomSecure(&nonce);
    const tail = "/yassp-".* ++ std.fmt.bytesToHex(nonce, .lower);
    const root = if (std.c.getenv("XDG_RUNTIME_DIR")) |ptr| blk: {
        const xdg = std.mem.trimEnd(u8, std.mem.span(ptr), "/");
        if (std.fs.path.isAbsolute(xdg) and xdg.len + tail.len + 37 <= buf.len) break :blk xdg;
        break :blk "/tmp";
    } else "/tmp";
    const directory = std.fmt.bufPrint(buf, "{s}{s}", .{ root, &tail }) catch unreachable;
    try Dir.createDirAbsolute(io, directory, .fromMode(0o700));
    return directory;
}

const Listener = struct {
    socket: Io.net.Server,
    path: Path,
    len: usize,

    fn open(self: *Listener, io: Io, directory: Bytes, basename: Bytes) !void {
        const path = std.fmt.bufPrint(&self.path, "{s}/{s}", .{ directory, basename }) catch return error.NameTooLong;
        self.len = path.len;
        const addr = try Io.net.UnixAddress.init(path);
        self.socket = try addr.listen(io, .{});
        errdefer self.close(io);
        // A peer can disappear between poll and accept. Keep only the
        // listener nonblocking, never the deadline-aware client streams.
        const fd = self.socket.socket.handle;
        const flags = linux.fcntl(fd, linux.F.GETFL, 0);
        if (linux.errno(flags) != .SUCCESS or linux.fcntl(fd, linux.F.SETFL, flags | linux.SOCK.NONBLOCK) != 0)
            return error.SocketModeUnsupported;
    }

    fn close(self: *Listener, io: Io) void {
        self.socket.deinit(io);
        Dir.deleteFileAbsolute(io, self.path[0..self.len]) catch |err| std.log.warn("DirectSSTP unlink: {t}", .{err});
    }

    fn accept(self: *Listener) !?Io.net.Stream {
        const result = linux.accept4(self.socket.socket.handle, null, null, linux.SOCK.CLOEXEC);
        return switch (linux.errno(result)) {
            .SUCCESS => .{ .socket = .{ .handle = @intCast(result), .address = .{ .ip4 = .loopback(0) } } },
            .AGAIN, .CONNABORTED, .INTR => null,
            .MFILE => error.ProcessFdQuotaExceeded,
            .NFILE => error.SystemFdQuotaExceeded,
            else => |e| std.posix.unexpectedErrno(e),
        };
    }
};

const Server = struct {
    io: Io,
    gpa: Allocator,
    layout: Layout,
    records: Bytes,
    context: *anyopaque,
    dispatch: Dispatch,
    stop: *const Stop,
    quota: ?socket.RequestLimit,
    slots: Io.Semaphore = .{ .permits = 16 },

    const Binding = struct {
        server: *Server,
        index: usize,

        fn handle(ctx: *anyopaque, arena: Allocator, request: Bytes) !Bytes {
            const binding: *const Binding = @ptrCast(@alignCast(ctx));
            const server = binding.server;
            return server.dispatch(server.context, arena, binding.index, request);
        }
    };

    fn control(self: *Server, peer: Io.net.Stream) !void {
        var header: [4]u8 = undefined;
        std.mem.writeInt(u32, &header, @intCast(self.records.len), .little);
        while (!self.stop.load(.acquire)) {
            var input: [command.len]u8 = undefined;
            try Unix.readExact(self.io, peer, &input);
            if (!std.mem.eql(u8, &input, command)) return;
            try Unix.send(self.io, peer, &header);
            try Unix.send(self.io, peer, self.records);
            if (self.layout == .kagari) return Unix.send(self.io, peer, "\x00");
        }
    }

    fn client(self: *Server, peer: Io.net.Stream, slot: usize) Io.Cancelable!void {
        defer self.slots.post(self.io);
        defer peer.close(self.io);
        if (!sameUser(peer)) return;
        if (slot == 0) return self.control(peer) catch |err| switch (err) {
            error.Canceled => error.Canceled,
            else => return,
        };
        var binding: Binding = .{ .server = self, .index = slot - 1 };
        try Unix.serve(self.io, self.gpa, peer, .{ .context = &binding, .handle = Binding.handle }, self.stop, if (self.quota) |*q| q else null);
    }

    fn run(self: *Server, listeners: []Listener) !void {
        var polls: [max_ghosts + 1]std.posix.pollfd = undefined;
        for (listeners, 0..) |listener, i| {
            polls[i] = .{ .fd = listener.socket.socket.handle, .events = std.posix.POLL.IN, .revents = 0 };
        }
        var clients: Io.Group = .init;
        defer clients.cancel(self.io);
        while (!self.stop.load(.acquire)) {
            if (self.quota) |*q| if (q.left() == 0) return;
            if (try std.posix.poll(polls[0..listeners.len], poll_ms) == 0) continue;
            for (listeners, 0..) |*listener, slot| {
                if (polls[slot].revents == 0) continue;
                if (polls[slot].revents & std.posix.POLL.IN == 0) return error.SocketPollFailed;
                self.slots.waitTimeout(self.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(poll_ms) } }) catch |err| switch (err) {
                    error.Timeout => break,
                    error.Canceled => return err,
                };
                const peer = try listener.accept() orelse {
                    self.slots.post(self.io);
                    continue;
                };
                errdefer peer.close(self.io);
                try clients.concurrent(self.io, client, .{ self, peer, slot });
            }
        }
    }
};

/// The immutable GetFMO response already belongs to this roster. Restore its
/// rendezvous in place, without cancelling clients or reopening any sockets.
pub const Publisher = struct {
    object: [:0]const u8 = locator.name,
    mutex: Io.Mutex = .init,
    active: ?struct { owner: locator.Owner, directory: Bytes } = null,

    fn start(self: *Publisher, io: Io, layout: Layout, directory: Bytes) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.active = .{ .owner = try locator.Owner.publish(self.object, layout, directory), .directory = directory };
    }

    fn close(self: *Publisher, io: Io) void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        self.active.?.owner.close();
        self.active = null;
    }

    pub fn republish(self: *Publisher, io: Io) !void {
        self.mutex.lockUncancelable(io);
        defer self.mutex.unlock(io);
        const current = if (self.active) |*value| value else return error.NotPublished;
        try current.owner.republish(current.directory);
    }
};

/// Publish only after every endpoint is listening. Withdrawing the locator and
/// draining the clients precedes any release of the borrowed roster contexts.
pub fn serveUntil(io: Io, gpa: Allocator, layout: Layout, ghosts: []const Ghost, remaining: *?usize, context: *anyopaque, dispatch: Dispatch, stop: *const Stop, publisher: *Publisher) !void {
    if (ghosts.len == 0 or ghosts.len > max_ghosts) return error.InvalidRoster;
    if (remaining.* == 0 or stop.load(.acquire)) return;
    const records = try fmo.encode(gpa, ghosts);
    defer gpa.free(records);
    var buf: Path = undefined;
    const directory = try createDirectory(io, &buf);
    defer Dir.deleteDirAbsolute(io, directory) catch |err| std.log.warn("DirectSSTP directory: {t}", .{err});
    var listeners: [max_ghosts + 1]Listener = undefined;
    var opened: usize = 0;
    defer for (listeners[0..opened]) |*listener| listener.close(io);
    for (listeners[0 .. ghosts.len + 1], 0..) |*listener, i| {
        try listener.open(io, directory, if (i == 0) "ninix" else &ghosts[i - 1].id);
        opened += 1;
    }
    try publisher.start(io, layout, directory);
    defer publisher.close(io);
    var server: Server = .{
        .io = io,
        .gpa = gpa,
        .layout = layout,
        .records = records,
        .context = context,
        .dispatch = dispatch,
        .stop = stop,
        .quota = if (remaining.*) |n| .init(n) else null,
    };
    defer if (server.quota) |*q| {
        remaining.* = q.left();
    };
    try server.run(listeners[0..opened]);
}
