//! A Ghost can request its own removal, never authorize it. Only the supervisor
//! holds a ticket; neither a SHIORI event nor an ordinary exit can redeem it.
const std = @import("std");
const t = @import("../live_types.zig");
const relay = @import("../relay.zig");
const lang = @import("../i18n.zig");
const library = @import("../library.zig");
const files = @import("../explorer/files.zig");
const model = @import("../explorer/model.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;

pub fn parse(args: []const Bytes, scope: u32) ?t.Control {
    var target: Bytes = "";
    var query = false;
    for (args[1..], 1..) |arg, i| {
        if (std.mem.eql(u8, arg, "--option=query") and !query) {
            query = true;
        } else if (i == 1 and !std.mem.startsWith(u8, arg, "--")) {
            target = arg;
        } else return null;
    }
    // Even without --option=query, YASSP always asks the user.
    return .{ .kind = .vanish_ghost, .scope = scope, .value = target };
}

pub const Dialogue = struct {
    phase: enum { idle, selecting, asking, selected, finished } = .idle,
    id: u64 = 0,
    depth: u8 = 0,
    payload: Bytes = "",
    turn_due: ?u64 = null,

    pub fn reset(self: *Dialogue, gpa: Allocator) void {
        gpa.free(self.payload);
        self.* = .{ .id = self.id };
    }

    pub fn playing(self: Dialogue) bool {
        return self.phase == .selecting or self.phase == .selected;
    }

    /// Called only for the actual end of the event's script, never on a
    /// timeout, aborted playback, shutdown request or playback error.
    pub fn complete(self: *Dialogue, bridge: *relay.Bridge, a: Allocator) !bool {
        if (self.phase == .selected) {
            self.phase = .finished;
            return true;
        }
        std.debug.assert(self.phase == .selecting);
        errdefer self.reset(bridge.gpa);
        try bridge.signal(a, .{ .kind = .vanish_query, .vanish_id = self.id, .target = self.payload });
        self.phase = .asking;
        return false;
    }

    pub fn report(self: Dialogue, bridge: *relay.Bridge, a: Allocator) !void {
        if (self.phase != .finished) return;
        try bridge.signal(a, .{ .kind = .vanish_ready, .vanish_id = self.id, .reason = self.payload });
    }
};

pub fn references(old: t.Vanished, shell: Bytes, encoding: Bytes) ![8]?Bytes {
    var refs = [8]?Bytes{ old.sakura, old.script, old.name, null, null, null, null, shell };
    if (!std.ascii.eqlIgnoreCase(encoding, "UTF-8")) {
        for (&refs) |*ref| {
            @import("../charset.zig").check(ref.* orelse continue, encoding) catch |err| switch (err) {
                error.UnrepresentableCharacter => ref.* = null,
                else => return err,
            };
        }
    }
    return refs;
}

pub fn observe(a: Allocator, d: t.Dispatcher, old: t.Vanished, shell: Bytes) !void {
    const refs = try references(old, shell, d.charset);
    const reply = try d.send(a, .{ .id = "OnOtherGhostVanished", .base = "OnVanished", .refs = &refs });
    if (reply.status == 204) _ = try d.send(a, .{ .id = "OnVanished", .refs = &refs });
}

fn available(path: Bytes, source: Bytes, live: []const model.Active) bool {
    if (library.samePath(path, source)) return false;
    for (live) |peer| if (library.samePath(path, peer.root) or library.samePath(path, peer.replacement)) return false;
    return true;
}

pub fn replacement(packs: []const t.Pack, source: Bytes, target: Bytes, live: []const model.Active) ?t.Pack {
    if (target.len != 0) {
        for (packs) |pack| {
            if (std.mem.eql(u8, pack.name, target) and available(pack.path, source, live)) return pack;
        }
        for (packs) |pack| {
            if (std.ascii.eqlIgnoreCase(pack.name, target) and available(pack.path, source, live)) return pack;
        }
        if (library.match(packs, target)) |pack| {
            if (available(pack.path, source, live)) return pack;
        }
    }
    for (packs) |pack| if (available(pack.path, source, live)) return pack;
    return null;
}

fn inode(io: Io, path: Bytes) !u64 {
    const st = try Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    if (st.kind != .directory) return error.StaleSelection;
    return @bitCast(st.inode);
}

pub const Bound = struct {
    path: Bytes,
    inode: u64,

    pub fn capture(io: Io, packs: []const t.Pack, path: Bytes) !Bound {
        if (!std.fs.path.isAbsolute(path)) return error.StaleSelection;
        const pack = library.match(packs, path) orelse return error.StaleSelection;
        return .{ .path = path, .inode = try inode(io, pack.path) };
    }

    pub fn verify(self: Bound, io: Io, packs: []const t.Pack) !void {
        const current = try capture(io, packs, self.path);
        if (current.inode != self.inode) return error.StaleSelection;
    }

    fn copy(self: Bound, a: Allocator) !Bound {
        return .{ .path = try a.dupe(u8, self.path), .inode = self.inode };
    }
};

fn displayable(path: Bytes) bool {
    const text = std.unicode.Utf8View.init(path) catch return false;
    var it = text.iterator();
    while (it.nextCodepoint()) |c| switch (c) {
        0...31, 127...159, 0x2028...0x202e, 0x2066...0x2069 => return false,
        else => {},
    };
    return true;
}

pub const Ticket = struct {
    memory: std.heap.ArenaAllocator,
    id: u64,
    source: Bound,
    next: ?Bound,
    old: t.Vanished,
    completed: bool = false,

    pub fn ask(gpa: Allocator, scratch: Allocator, id: u64, source: Bound, next: ?Bound, name: Bytes, sakura: Bytes, confirm: *const fn (Bytes) anyerror!bool) !?Ticket {
        // No Ghost-controlled caption or script appears in the confirmation.
        if (!displayable(source.path)) return error.UnsafePath;
        const body = if (next) |dest| blk: {
            if (!displayable(dest.path)) return error.UnsafePath;
            break :blk try scratch.print("{s}\n\n{s}\n{s}", .{ source.path, lang.text(.vanish_next), dest.path });
        } else source.path;
        if (!try confirm(body)) return null;
        var memory = std.heap.ArenaAllocator.init(gpa);
        errdefer memory.deinit();
        const a = memory.allocator();
        const owned_source = try source.copy(a);
        const owned_next = if (next) |dest| try dest.copy(a) else null;
        const old: t.Vanished = .{ .name = try a.dupe(u8, name), .sakura = try a.dupe(u8, sakura), .script = "" };
        return .{ .memory = memory, .id = id, .source = owned_source, .next = owned_next, .old = old };
    }

    pub fn deinit(self: *Ticket) void {
        self.memory.deinit();
    }

    pub fn ready(self: *Ticket, id: u64, script: Bytes) !bool {
        if (self.id != id or self.completed) return false;
        self.old.script = try self.memory.allocator().dupe(u8, script);
        self.completed = true;
        return true;
    }

    pub fn recycle(self: Ticket, io: Io, a: Allocator, base: Bytes, bin: files.Trash, result: enum { stopped, failed, quit }, active: []const model.Active) !void {
        if (result != .stopped or !self.completed) return error.NotConfirmed;
        if (model.protected(active, self.source.path)) return error.PackageInUse;
        try self.source.verify(io, try library.list(io, a, base, .ghost));
        try bin.put(io, a, base, .ghost, self.source.path, self.source.inode);
    }

    pub fn record(self: Ticket, io: Io, a: Allocator, base: Bytes) !void {
        try library.recordVanish(io, a, base, self.source.path, self.old.name);
    }
};

test "vanish replacement prefers a declared Ghost name to another installation's folder" {
    const packs = [_]t.Pack{
        .{ .name = "Folder match only", .folder = "Next", .path = "/ghost/Next" },
        .{ .name = "Next", .folder = "preferred", .path = "/ghost/preferred" },
    };
    for ([_]Bytes{ "Next", "NEXT" }) |selector|
        try std.testing.expectEqualStrings("/ghost/preferred", replacement(&packs, "/ghost/source", selector, &.{}).?.path);
}

test "vanish only recycles the confirmed installation after a matching graceful stop, preserving a recoverable copy" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    for ([_]Bytes{ "a", "b", "c" }) |folder| {
        const path = try a.print("ghost/{s}/ghost/master", .{folder});
        try tmp.dir.createDirPath(io, path);
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/descript.txt", .{path}), .data = try a.print("charset,UTF-8\nname,Test-{s}\n", .{folder}) });
    }
    const packs = try library.list(io, a, base, .ghost);
    const src = library.match(packs, "a").?;
    const next = library.match(packs, "b").?;
    const live = library.match(packs, "c").?;
    const other = [_]model.Active{.{ .id = @splat(0), .root = live.path, .name = live.name, .state = .{ .shell = "", .balloon = "" } }};
    try testing.expectEqualStrings(next.path, replacement(packs, src.path, "Test-b", &other).?.path);
    try testing.expectEqualStrings(next.path, replacement(packs, src.path, "missing", &other).?.path);
    try testing.expectEqualStrings(next.path, replacement(packs, src.path, "Test-c", &other).?.path);
    try testing.expect(replacement(&.{src}, src.path, "", &.{}) == null);
    try testing.expectError(error.StaleSelection, Bound.capture(io, packs, base));
    const bound = try Bound.capture(io, packs, src.path);
    const dest = try Bound.capture(io, packs, next.path);
    const Details = struct {
        fn no(_: Bytes) !bool {
            return false;
        }
        fn yes(body: Bytes) !bool {
            try std.testing.expect(std.mem.find(u8, body, "/ghost/a") != null);
            try std.testing.expect(std.mem.find(u8, body, "/ghost/b") != null);
            return true;
        }
    };
    try testing.expect(try Ticket.ask(testing.allocator, a, 4, bound, dest, src.name, src.sakura, Details.no) == null);
    var ticket = (try Ticket.ask(testing.allocator, a, 5, bound, dest, src.name, src.sakura, Details.yes)).?;
    defer ticket.deinit();
    const home = try std.fs.path.join(a, &.{ base, "xdg" });
    try tmp.dir.createDirPath(io, "xdg");
    const bin: files.Trash = .{ .home = home };
    try library.remember(io, a, base, next.path);
    try library.remember(io, a, base, src.path);
    try testing.expectError(error.NotConfirmed, ticket.recycle(io, a, base, bin, .stopped, &other));
    try testing.expect(!try ticket.ready(4, "wrong"));
    try testing.expect(try ticket.ready(5, "Goodbye"));
    try testing.expect(!try ticket.ready(5, "late"));
    try testing.expectError(error.NotConfirmed, ticket.recycle(io, a, base, bin, .failed, &other));
    try testing.expectError(error.NotConfirmed, ticket.recycle(io, a, base, bin, .quit, &other));
    var using = other;
    using[0].replacement = src.path;
    try testing.expectError(error.PackageInUse, ticket.recycle(io, a, base, bin, .stopped, &using));
    try tmp.dir.rename("ghost/a", tmp.dir, "ghost/original", io);
    try tmp.dir.createDirPath(io, "ghost/a/ghost/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/a/ghost/master/descript.txt", .data = "name,Test-a\n" });
    try testing.expectError(error.StaleSelection, ticket.recycle(io, a, base, bin, .stopped, &other));
    try tmp.dir.rename("ghost/a", tmp.dir, "ghost/unrelated", io);
    try tmp.dir.rename("ghost/original", tmp.dir, "ghost/a", io);
    try tmp.dir.symLink(io, "..", "xdg/Trash", .{ .is_directory = true });
    try testing.expectError(error.UnsafePath, ticket.recycle(io, a, base, bin, .stopped, &other));
    try testing.expectEqual(bound.inode, try inode(io, src.path));
    try testing.expectEqual(0, try library.vanishCount(io, a, base, src.name));
    try tmp.dir.deleteFile(io, "xdg/Trash");
    try ticket.recycle(io, a, base, bin, .stopped, &other);
    try ticket.record(io, a, base);
    try testing.expectEqual(1, try library.vanishCount(io, a, base, src.name));
    try testing.expect(try library.first(io, a, base, src.path));
    try testing.expectEqualStrings(next.path, (try library.last(io, a, base)).?);
    try testing.expectEqualStrings("Goodbye", ticket.old.script);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "ghost/a", .{}));
    const recycled = try tmp.dir.openDir(io, "xdg/Trash/files", .{ .iterate = true });
    defer recycled.close(io);
    var it = recycled.iterate();
    const entry = (try it.next(io)).?;
    try testing.expectEqual(bound.inode, @as(u64, @bitCast((try recycled.statFile(io, entry.name, .{})).inode)));
    const info = try tmp.dir.readFileAlloc(io, try a.print("xdg/Trash/info/{s}.trashinfo", .{entry.name}), a, .limited(8192));
    try testing.expect(std.mem.find(u8, info, "/ghost/a\nDeletionDate=") != null);
}
