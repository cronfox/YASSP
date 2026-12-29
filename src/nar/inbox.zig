const std = @import("std");
const builtin = @import("builtin");
const Guard = @import("../app/instance.zig").Guard;
const Lease = @import("../app/instance.zig").Lease;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;

const TermsId = @import("../nar.zig").TermsId;
pub const Request = struct { path: Bytes, preferred: ?Bytes = null, accepted: ?TermsId = null, show_readme: bool = false };
pub const Reply = struct { ok: bool, text: Bytes, terms: bool = false };

const Id = [32]u8;
const request_prefix = ".yassp-install-".*;
const reply_prefix = ".yassp-reply-".*;
const max_preferred = 4096;
const max_reply = 1024 * 1024;
const header_len = @sizeOf(Id) + 4 + 1;
// The digest has only two lengths (0 or 32). The high bit distinguishes
// a desktop open from --install; it never implies acceptance of terms.
const readme_flag: u8 = 0x80;

fn randomId(io: Io) Id {
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    return std.fmt.bytesToHex(nonce, .lower);
}

fn validId(id: Id) bool {
    for (id) |c| if (!std.ascii.isHex(c)) return false;
    return true;
}

fn requestName(id: Id) [request_prefix.len + @sizeOf(Id)]u8 {
    return request_prefix ++ id;
}

fn sessionId(io: Io, file: Io.File) !?Id {
    var id: Id = undefined;
    if (try file.readPositionalAll(io, &id, Guard.inbox_offset) != id.len) return null;
    if (!validId(id)) return error.InvalidInboxFile;
    return id;
}

fn validate(req: Request) !void {
    const path = req.path;
    if (@import("requests.zig").association(path)) {
        if (req.preferred != null or req.accepted != null or req.show_readme or path.len >= Io.Dir.max_path_bytes or std.mem.findAny(u8, path, "\x00\r\n") != null)
            return error.InvalidInstallRequest;
        return;
    }
    if (path.len >= Io.Dir.max_path_bytes or !std.fs.path.isAbsolute(path) or
        std.mem.indexOfScalar(u8, path, 0) != null or !@import("../nar.zig").isArchive(path))
        return error.InvalidInstallRequest;
    // Only local drive paths, never UNC, device paths or alternate streams.
    if (builtin.os.tag == .windows and
        (!std.ascii.isAlphabetic(path[0]) or path[1] != ':' or std.mem.indexOfScalar(u8, path[2..], ':') != null))
        return error.InvalidInstallRequest;
    if (req.preferred) |name| {
        if (name.len == 0 or name.len > max_preferred or std.mem.indexOfScalar(u8, name, 0) != null)
            return error.InvalidInstallRequest;
    }
}

fn publish(io: Io, dir: Io.Dir, name: Bytes, parts: []const Bytes) !void {
    const permissions: Io.File.Permissions = if (builtin.os.tag == .windows) .default_file else .fromMode(0o600);
    var tmp = try dir.createFileAtomic(io, name, .{ .replace = false, .permissions = permissions });
    defer tmp.deinit(io);
    var offset: u64 = 0;
    for (parts) |part| {
        try tmp.file.writePositionalAll(io, part, offset);
        offset += part.len;
    }
    try tmp.link(io);
}

// Header, optional agreement digest, then two unescaped strings. Neither
// path nor display name is ever used to construct a mailbox filename.
fn publishRequest(io: Io, dir: Io.Dir, session: Id, id: Id, req: Request) !void {
    const name = requestName(session);
    var len: [4]u8 = undefined;
    std.mem.writeInt(u32, &len, @intCast(req.path.len), .little);
    const digest: Bytes = if (req.accepted) |*id_bytes| id_bytes else "";
    const options = @as(u8, @intCast(digest.len)) | (if (req.show_readme) readme_flag else 0);
    publish(io, dir, &name, &.{ &id, &len, &.{options}, digest, req.path, req.preferred orelse "" }) catch |err| switch (err) {
        error.PathAlreadyExists => return error.InstallBusy,
        else => return err,
    };
}

const Packet = struct {
    file: Io.File,
    size: u64,

    fn open(io: Io, dir: Io.Dir, name: Bytes) !?Packet {
        // Reject special files (including blocking FIFOs) before opening.
        const before = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        if (before.kind != .file or before.nlink != 1) return error.InvalidInboxFile;
        const file = dir.openFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return null,
            else => return err,
        };
        errdefer file.close(io);
        const stat = try file.stat(io);
        if (stat.kind != .file or stat.nlink != 1 or stat.inode != before.inode) return error.InvalidInboxFile;
        return .{ .file = file, .size = stat.size };
    }

    fn read(self: Packet, io: Io, dest: []u8, offset: u64) !void {
        if (try self.file.readPositionalAll(io, dest, offset) != dest.len) return error.InvalidInboxFile;
    }

    fn bytes(self: Packet, io: Io, a: Allocator, offset: u64, len: usize) !Bytes {
        const buf = try a.alloc(u8, len);
        errdefer a.free(buf);
        try self.read(io, buf, offset);
        return buf;
    }
};

// Only the sender timing out and the owner responding compete to remove a
// published slot. Serialize cleanup and recheck the slot's identity: neither
// side may unlink a successor or post a late reply to a cancelled request.
fn finish(io: Io, dir: Io.Dir, session: Id, id: Id, reply: ?Reply) !void {
    const name = requestName(session);
    const packet = try Packet.open(io, dir, &name) orelse return error.NoInstallRequest;
    defer packet.file.close(io);
    const lease = try Lease.acquire(io, dir, packet.file, .install) orelse return error.InstallBusy;
    defer lease.release(io, packet.file);
    var current: Id = undefined;
    try packet.read(io, &current, 0);
    if (!std.mem.eql(u8, &id, &current) or (try packet.file.stat(io)).nlink != 1) return error.NoInstallRequest;
    try dir.deleteFile(io, &name);
    if (reply) |r| {
        if (r.text.len > max_reply) return error.InstallReplyTooLarge;
        const dest = reply_prefix ++ id;
        try publish(io, dir, &dest, &.{ &id, if (r.terms) "T" else if (r.ok) "1" else "0", r.text });
    }
}

pub const Inbox = struct {
    dir: Io.Dir,
    file: Io.File,
    session: Id,
    pending: ?Id = null,

    /// Open and close under the profile Guard, only in the resident owner.
    pub fn open(io: Io, a: Allocator, base: Bytes) !Inbox {
        _ = a;
        const dir = try Io.Dir.openDirAbsolute(io, base, .{ .follow_symlinks = false });
        errdefer dir.close(io);
        const file = try Guard.openExisting(io, dir);
        errdefer file.close(io);
        const session = randomId(io);
        try file.writePositionalAll(io, &session, Guard.inbox_offset);
        return .{ .dir = dir, .file = file, .session = session };
    }

    pub fn close(self: *Inbox, io: Io) void {
        self.file.setLength(io, Guard.inbox_offset) catch |err| std.log.warn("closing install inbox: {t}", .{err});
        self.file.close(io);
        self.dir.close(io);
    }

    /// The caller owns path and preferred (if present), independently.
    pub fn receive(self: *Inbox, io: Io, a: Allocator) !?Request {
        if (self.pending != null) return null;
        const name = requestName(self.session);
        const packet = try Packet.open(io, self.dir, &name) orelse return null;
        defer packet.file.close(io);
        if (packet.size <= header_len) return error.InvalidInstallRequest;
        var header: [header_len]u8 = undefined;
        try packet.read(io, &header, 0);
        const id = header[0..@sizeOf(Id)].*;
        const len = std.mem.readInt(u32, header[@sizeOf(Id)..][0..4], .little);
        const options = header[header_len - 1];
        const digest_len = options & ~readme_flag;
        if (digest_len != 0 and digest_len != @sizeOf(TermsId)) return error.InvalidInstallRequest;
        const offset: usize = header_len + digest_len;
        if (!validId(id) or len == 0 or len >= Io.Dir.max_path_bytes or packet.size < offset or
            len > packet.size - offset or packet.size - offset - len > max_preferred)
            return error.InvalidInstallRequest;

        var digest: TermsId = undefined;
        if (digest_len != 0) try packet.read(io, &digest, header_len);
        const path = try packet.bytes(io, a, offset, len);
        errdefer a.free(path);
        const rest: usize = @intCast(packet.size - offset - len);
        const preferred = if (rest == 0) null else try packet.bytes(io, a, offset + len, rest);
        errdefer if (preferred) |p| a.free(p);
        const req: Request = .{ .path = path, .preferred = preferred, .show_readme = options & readme_flag != 0, .accepted = if (digest_len != 0) digest else null };
        try validate(req);
        self.pending = id;
        return req;
    }

    pub fn respond(self: *Inbox, io: Io, a: Allocator, reply: Reply) !void {
        _ = a;
        const id = self.pending orelse return error.NoInstallRequest;
        self.pending = null;
        try finish(io, self.dir, self.session, id, reply);
    }
};

/// Called after Guard.acquire returned null. The caller owns the reply text.
pub fn submit(io: Io, a: Allocator, base: Bytes, request: Request) !Reply {
    try validate(request);
    const dir = try Io.Dir.openDirAbsolute(io, base, .{ .follow_symlinks = false });
    defer dir.close(io);
    const file = try Guard.openExisting(io, dir);
    defer file.close(io);

    // The active application may still be between Guard.acquire and Inbox.open.
    const start = Io.Clock.awake.now(io);
    const session = while (true) {
        if (try sessionId(io, file)) |id| break id;
        if (start.untilNow(io, .awake).toMilliseconds() >= 500) return error.NoInstallInbox;
        try io.sleep(.fromMilliseconds(20), .awake);
    };
    const id = randomId(io);
    try publishRequest(io, dir, session, id, request);
    errdefer finish(io, dir, session, id, null) catch {};
    // The earlier launch notification may have already been consumed.
    try Guard.notify(io, file);
    const name = reply_prefix ++ id;
    while (true) {
        const active = try sessionId(io, file);
        if (try Packet.open(io, dir, &name)) |packet| {
            defer packet.file.close(io);
            var header: [@sizeOf(Id) + 1]u8 = undefined;
            if (packet.size < header.len or packet.size > header.len + max_reply) return error.InvalidInstallReply;
            try packet.read(io, &header, 0);
            const status = header[id.len];
            if (!std.mem.eql(u8, &id, header[0..id.len]) or (status != '0' and status != '1' and status != 'T'))
                return error.InvalidInstallReply;
            const text = try packet.bytes(io, a, header.len, @intCast(packet.size - header.len));
            errdefer a.free(text);
            try dir.deleteFile(io, &name);
            return .{ .ok = status == '1', .text = text, .terms = status == 'T' };
        }
        if (active == null or !std.mem.eql(u8, &active.?, &session)) return error.NoInstallInbox;
        if (start.untilNow(io, .awake).toMilliseconds() >= 60_000) return error.InstallTimeout;
        try io.sleep(.fromMilliseconds(20), .awake);
    }
}

const archive = if (builtin.os.tag == .windows) "C:\\Downloads\\春.NAR" else "/tmp/春.NAR";

fn waitForActivation(io: Io, owner: *Guard) !void {
    const start = Io.Clock.awake.now(io);
    while (!try owner.activated(io)) {
        if (start.untilNow(io, .awake).toMilliseconds() > 2000) return error.ActivationMissing;
        try io.sleep(.fromMilliseconds(2), .awake);
    }
}

test "install inbox distinguishes a normal launch and retriggers activation for a complete request" {
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    var owner = (try Guard.acquire(io, a, base)).?;
    defer owner.close(io);
    var inbox = try Inbox.open(io, a, base);
    defer inbox.close(io);

    try testing.expect(try Guard.acquire(io, a, base) == null);
    try testing.expect(try owner.activated(io));
    try testing.expect(try inbox.receive(io, a) == null);
    for ([_]Reply{ .{ .ok = false, .text = "GhostRunning" }, .{ .ok = true, .text = "Installed 春\n" } }) |expected| {
        const request: Request = .{ .path = archive, .preferred = "雪の子", .show_readme = expected.ok };
        var job = try io.concurrent(submit, .{ io, a, base, request });
        defer _ = job.cancel(io) catch {};
        try waitForActivation(io, &owner);
        const received = (try inbox.receive(io, a)) orelse return error.RequestMissing;
        defer a.free(received.path);
        defer a.free(received.preferred.?);
        try testing.expectEqualStrings(archive, received.path);
        try testing.expectEqualStrings("雪の子", received.preferred.?);
        try testing.expectEqual(request.show_readme, received.show_readme);
        try testing.expect(try inbox.receive(io, a) == null);
        try testing.expectError(error.InstallBusy, submit(io, a, base, request));
        try inbox.respond(io, a, expected);
        try testing.expectError(error.NoInstallRequest, inbox.respond(io, a, expected));
        const reply = try job.await(io);
        defer a.free(reply.text);
        try testing.expectEqual(expected.ok, reply.ok);
        try testing.expectEqualStrings(expected.text, reply.text);
        try testing.expect(try inbox.receive(io, a) == null);
    }
    var it = tmp.dir.iterate();
    while (try it.next(io)) |entry| try testing.expectEqualStrings(".yassp.lock", entry.name);
}

test "install inbox rejects unsupported requests, busy paths and symlinks without modifying them" {
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    var owner = (try Guard.acquire(io, a, base)).?;
    defer owner.close(io);
    var inbox = try Inbox.open(io, a, base);
    defer inbox.close(io);
    for ([_]Bytes{ "ghost.nar", "/tmp/script.txt", "https://example.org/test.zip", archive ++ "\x00.zip" }) |bad|
        try testing.expectError(error.InvalidInstallRequest, submit(io, a, base, .{ .path = bad }));
    const name = requestName(inbox.session);
    try tmp.dir.writeFile(io, .{ .sub_path = &name, .data = "unrelated" });
    try testing.expectError(error.InstallBusy, submit(io, a, base, .{ .path = archive }));
    try testing.expectError(error.InvalidInstallRequest, inbox.receive(io, a));
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("unrelated", try tmp.dir.readFile(io, &name, &buf));
    if (builtin.os.tag == .linux) {
        try tmp.dir.rename(&name, tmp.dir, "other", io);
        try tmp.dir.symLink(io, "other", &name, .{});
        try testing.expectError(error.InvalidInboxFile, inbox.receive(io, a));
        try testing.expectError(error.InstallBusy, submit(io, a, base, .{ .path = archive }));
        try testing.expectEqualStrings("unrelated", try tmp.dir.readFile(io, "other", &buf));
    }
    try testing.expect(!try owner.activated(io));
}

test "install inbox late replies cannot consume a successor or overwrite a file" {
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    var owner = (try Guard.acquire(io, a, base)).?;
    defer owner.close(io);
    var inbox = try Inbox.open(io, a, base);
    defer inbox.close(io);
    const old = randomId(io);
    const next = randomId(io);
    try publishRequest(io, tmp.dir, inbox.session, old, .{ .path = archive });
    const first = (try inbox.receive(io, a)).?;
    defer a.free(first.path);
    try testing.expect(first.preferred == null);
    {
        const slot = try tmp.dir.openFile(io, &requestName(inbox.session), .{ .follow_symlinks = false });
        defer slot.close(io);
        const lease = (try Lease.acquire(io, tmp.dir, slot, .install)).?;
        defer lease.release(io, slot);
        try testing.expectError(error.InstallBusy, finish(io, inbox.dir, inbox.session, old, null));
    }
    try finish(io, tmp.dir, inbox.session, old, null);
    try publishRequest(io, tmp.dir, inbox.session, next, .{ .path = archive ++ ".zip" });
    try testing.expectError(error.NoInstallRequest, inbox.respond(io, a, .{ .ok = true, .text = "late" }));

    const second = (try inbox.receive(io, a)).?;
    defer a.free(second.path);
    try testing.expectEqualStrings(archive ++ ".zip", second.path);
    const dest = reply_prefix ++ next;
    try tmp.dir.writeFile(io, .{ .sub_path = &dest, .data = "untouched" });
    try testing.expectError(error.PathAlreadyExists, inbox.respond(io, a, .{ .ok = true, .text = "ok" }));
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("untouched", try tmp.dir.readFile(io, &dest, &buf));
    try testing.expect(try inbox.receive(io, a) == null);
}

test "install inbox does not consume a foreign reply as success" {
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    var owner = (try Guard.acquire(io, a, base)).?;
    defer owner.close(io);
    var inbox = try Inbox.open(io, a, base);
    defer inbox.close(io);
    var job = try io.concurrent(submit, .{ io, a, base, Request{ .path = archive } });
    defer _ = job.cancel(io) catch {};
    try waitForActivation(io, &owner);
    const req = (try inbox.receive(io, a)).?;
    defer a.free(req.path);
    const dest = reply_prefix ++ inbox.pending.?;
    try publish(io, tmp.dir, &dest, &.{"1unrelated"});
    if (job.await(io)) |reply| {
        defer a.free(reply.text);
        return error.AcceptedForeignReply;
    } else |err| try testing.expectEqual(error.InvalidInstallReply, err);
    var buf: [32]u8 = undefined;
    try testing.expectEqualStrings("1unrelated", try tmp.dir.readFile(io, &dest, &buf));
}

test "install inbox never replays a queued request after a crash or advertises a closed inbox" {
    const io = testing.io;
    const a = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    const request: Request = .{ .path = archive };
    {
        var owner = (try Guard.acquire(io, a, base)).?;
        defer owner.close(io);
        const crashed = try Inbox.open(io, a, base);
        defer crashed.dir.close(io);
        defer crashed.file.close(io);
        try publishRequest(io, crashed.dir, crashed.session, randomId(io), request);
    }
    var owner = (try Guard.acquire(io, a, base)).?;
    defer owner.close(io);
    var inbox = try Inbox.open(io, a, base);
    try testing.expect(try Guard.acquire(io, a, base) == null);
    try testing.expect(try owner.activated(io));
    try testing.expect(try inbox.receive(io, a) == null);
    inbox.close(io);
    try testing.expectError(error.NoInstallInbox, submit(io, a, base, request));
}
