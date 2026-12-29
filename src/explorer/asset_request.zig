//! Main-thread consent for developer operations. Modal pulses can retire a
//! resident or its catalog. Capture the source before opening any window and
//! leave only the job's owned copy alive beyond the dialog.
const std = @import("std");
const t = @import("../live_types.zig");
const assets = @import("../app/assets.zig");
const library = @import("../library.zig");
const model = @import("model.zig");
const Job = @import("jobs.zig").Job;
const Mode = @import("publish.zig").Mode;
const Window = @import("window.zig").Window;
const lang = @import("../i18n.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const Io = std.Io;
const path = std.fs.path;

pub const Queued = struct { slot: u32, depth: u8, payload: Bytes };

pub const Queue = struct {
    items: std.ArrayList(Queued) = .empty,

    pub fn deinit(self: *Queue, gpa: Allocator) void {
        for (self.items.items) |item| gpa.free(item.payload);
        self.items.deinit(gpa);
    }

    pub fn push(self: *Queue, gpa: Allocator, slot: u32, depth: u8, payload: Bytes) !void {
        if (self.items.items.len >= assets.max_pending or slot >= assets.max_pending) return error.PackageBusy;
        try self.items.ensureUnusedCapacity(gpa, 1);
        self.items.appendAssumeCapacity(.{ .slot = slot, .depth = depth, .payload = try gpa.dupe(u8, payload) });
    }

    pub fn take(self: *Queue) ?Queued {
        if (self.items.items.len == 0) return null;
        return self.items.orderedRemove(0);
    }
};

fn droppedMode(io: Io, root: Bytes) !Mode {
    const dir = try Io.Dir.openDirAbsolute(io, root, .{ .follow_symlinks = false, .iterate = true });
    defer dir.close(io);
    var entries = dir.iterate();
    while (try entries.next(io)) |entry| {
        if (!std.ascii.eqlIgnoreCase(entry.name, "install.txt")) continue;
        const stat = try dir.statFile(io, entry.name, .{ .follow_symlinks = false });
        if (stat.kind != .file or stat.nlink > 1) return error.UnsafePath;
        return .both;
    }
    return .manifests;
}

fn source(io: Io, a: Allocator, owner: t.Pack, installed: []const t.Pack, req: assets.Request) !model.Row {
    const pack = if (req == .dropped and !library.samePath(owner.path, req.dropped)) blk: {
        if (!path.isAbsolute(req.dropped)) return error.StaleSelection;
        break :blk library.match(installed, req.dropped) orelse return error.StaleSelection;
    } else owner;
    const stat = try Io.Dir.cwd().statFile(io, pack.path, .{ .follow_symlinks = false });
    const row: model.Row = .{ .key = pack.path, .entry = .{ .pack = pack, .inode = @bitCast(stat.inode) } };
    try row.verify(io, a);
    if (req == .dump) {
        const shell = req.dump.shell;
        if (!model.contains(pack.path, shell) or !library.samePath(shell, try Io.Dir.realPathFileAbsoluteAlloc(io, shell, a))) return error.UnsafePath;
    }
    return row;
}

pub fn confirm(manager: *@import("../explorer.zig").Manager, a: Allocator, id: model.Id, owner: t.Pack, installed: []const t.Pack, item: Queued, pulse: @import("../ui/wx.zig").Pulse, review: bool) !?*Job {
    const req = try @import("../relay.zig").decode(assets.Request, a, item.payload);
    const row = try source(manager.io, a, owner, installed, req);
    const job = try Job.prepare(manager.io, manager.gpa, manager.base, manager.exe, id, owner.name, .ghost, &.{&row});
    var accepted = false;
    defer if (!accepted) job.destroy();
    job.asset_slot = item.slot;
    job.asset_depth = item.depth;
    const root = job.packages[0].path;
    const memory = job.memory.allocator();
    const ask = review or req == .dropped;
    const temporary = manager.view == null;
    var view: ?Window = if (ask or req == .nar) manager.view orelse try Window.init(a, "") else null;
    defer if (temporary and view != null) view.?.deinit();
    if (view) |*v| v.pulse = pulse;
    if (req == .dump) {
        if (ask) {
            const dump = req.dump;
            const directory = try path.join(a, &.{ root, dump.directory });
            const details = try a.print("{s}\n{s}\n\n{s}{c}{s}<ID>.png\n\nScope: {d}\nSurface: {s}", .{ root, dump.shell, directory, path.sep, dump.prefix, dump.scope, dump.selector });
            if (!try view.?.confirm(a, .ex_confirm_publish, details)) return null;
        }
        const owned = try std.json.parseFromSliceLeaky(assets.Request, memory, item.payload, .{ .allocate = .alloc_always });
        job.action = .{ .dump = owned.dump };
    } else {
        const mode: Mode = switch (req) {
            .nar => .nar,
            .manifests => .manifests,
            .dropped => try droppedMode(manager.io, root),
            .dump => unreachable,
        };
        if (ask) {
            const label = lang.text(switch (mode) {
                .nar => .ex_nar,
                .manifests => .ex_manifests,
                .both => .ex_both,
                .zip => unreachable,
            });
            const details = try a.print("{s}\n{s}\n{s}{s}", .{ label, job.packages[0].name, root, if (mode == .nar) "" else "\n\nupdates2.dau, updates.txt\nghost/master/updates2.dau, ghost/master/updates.txt" });
            if (!try view.?.confirm(a, .ex_confirm_publish, details)) return null;
        }
        const output = if (mode == .manifests) "" else try view.?.prompt(memory, .ex_nar, "", try a.print("{s}.nar", .{path.basename(root)}), "NAR (*.nar)|*.nar") orelse return null;
        if (mode != .manifests and (!path.isAbsolute(output) or !std.ascii.eqlIgnoreCase(path.extension(output), ".nar") or std.mem.findAny(u8, output, "\r\n\x00") != null)) return error.UnsafePath;
        job.action = .{ .create = .{ .mode = mode, .output = output } };
    }
    accepted = true;
    return job;
}

test "asset folder drops require a managed Ghost and a regular install descriptor to offer a NAR" {
    const io = std.testing.io;
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "pack");
    const pack: t.Pack = .{ .name = "pack", .path = try tmp.dir.realPathFileAlloc(io, "pack", a) };
    const owner: t.Pack = .{ .name = "other", .path = try tmp.dir.realPathFileAlloc(io, ".", a) };
    try std.testing.expectError(error.StaleSelection, source(io, a, owner, &.{}, .{ .dropped = pack.path }));
    // A request can wait behind an Explorer job while the catalog changes.
    // Detect the stale selection before any dialog or write.
    var manager = try @import("../explorer.zig").Manager.init(io, std.testing.allocator, owner.path, "");
    defer manager.deinit();
    var queue: Queue = .{};
    defer queue.deinit(std.testing.allocator);
    const payload = try @import("../relay.zig").encode(a, assets.Request{ .dropped = pack.path });
    try queue.push(std.testing.allocator, 1, 0, payload);
    const item = queue.take().?;
    defer std.testing.allocator.free(item.payload);
    try std.testing.expectError(error.StaleSelection, confirm(&manager, a, @splat(0), owner, &.{}, item, .{ .context = null, .stop = null }, true));
    const row = try source(io, a, owner, &.{pack}, .{ .dropped = pack.path });
    try std.testing.expectEqualStrings(pack.path, row.entry.pack.path);
    try std.testing.expectEqual(.manifests, try droppedMode(io, pack.path));
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/Install.txt", .data = "name,Moon" });
    try std.testing.expectEqual(.both, try droppedMode(io, pack.path));
}
