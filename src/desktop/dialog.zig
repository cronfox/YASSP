//! Private, local-only SakuraScript picker requests. The supervisor owns each
//! request independently of the resident, including during a modal pulse.
const std = @import("std");
const t = @import("../live_types.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const Owner = [32]u8;

fn is(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn safe(value: Bytes) bool {
    return std.mem.findAny(u8, value, "\x00\r\n") == null;
}

fn filterValid(filter: Bytes) bool {
    var fields = std.mem.splitScalar(u8, filter, '|');
    var pairs: usize = 0;
    while (fields.next()) |label| {
        const masks = fields.next() orelse return false;
        if (label.len == 0 or masks.len == 0) return false;
        pairs += 1;
        if (pairs > 64) return false;
    }
    return true;
}

fn rgb(value: Bytes) ?u24 {
    var fields = std.mem.tokenizeAny(u8, value, " \t");
    var result: u24 = 0;
    for (0..3) |_| {
        const field = fields.next() orelse return null;
        result = (result << 8) | (std.fmt.parseUnsigned(u8, field, 10) catch return null);
    }
    return if (fields.next() == null) result else null;
}

pub const Command = struct {
    kind: enum { open, save, folder, color, close },
    // Captured when opening: a later close may come from an unrelated talk.
    callback_depth: u8 = 0,
    // Private interpreter generation. Neither --id nor a script callback
    // can turn a stale dialog into a grant for a reloaded Ghost.
    selection_epoch: ?u64 = null,
    id: Bytes = "",
    title: Bytes = "",
    dir: Bytes = "",
    filter: Bytes = "",
    name: Bytes = "",
    ext: Bytes = "",
    color: ?u24 = null,

    pub fn parse(args: []const Bytes) ?Command {
        if (args.len < 3 or !is(args[1], "dialog")) return null;
        if (is(args[0], "close")) return if (safe(args[2])) .{ .kind = .close, .id = args[2] } else null;
        if (!is(args[0], "open")) return null;
        const kind = std.meta.stringToEnum(@FieldType(Command, "kind"), args[2]) orelse return null;
        var cmd: Command = .{ .kind = kind, .title = switch (kind) {
            .open => "Open File",
            .save => "Save File",
            .folder => "",
            .color => "色の設定",
            .close => return null,
        } };
        var options: @import("../sakura.zig").Options = .{ .remaining = args[3..] };
        while (options.next()) |opt| {
            const v = opt.value orelse continue;
            if (!safe(v)) return null;
            if (is(opt.name, "id")) {
                for (v) |c| if (std.ascii.isControl(c)) return null;
                cmd.id = v;
            } else if (is(opt.name, "title")) {
                cmd.title = v;
            } else if (kind == .color) {
                if (is(opt.name, "color")) cmd.color = rgb(v) orelse return null;
            } else if (is(opt.name, "dir")) {
                cmd.dir = v;
            } else if (kind != .folder and is(opt.name, "filter")) {
                if (filterValid(v)) cmd.filter = v;
            } else if (kind == .save and (is(opt.name, "name") or is(opt.name, "ext"))) {
                if (std.mem.findAny(u8, v, "/\\:") != null or is(v, "..") or is(v, ".")) return null;
                if (is(opt.name, "name")) cmd.name = v else cmd.ext = std.mem.trimStart(u8, v, ".");
            }
        }
        return cmd;
    }

    fn withExtension(cmd: Command, a: Allocator, path: Bytes) !Bytes {
        if (cmd.ext.len == 0 or path.len == 0 or std.fs.path.extension(path).len != 0) return path;
        return std.mem.concat(a, u8, &.{ path, ".", cmd.ext });
    }

    pub fn initialName(cmd: Command, a: Allocator) !Bytes {
        return cmd.withExtension(a, cmd.name);
    }
};

pub const Selection = union(enum) { cancel, path: Bytes, rgb: u24 };

pub const Entry = struct {
    arena: std.heap.ArenaAllocator,
    owner: Owner,
    command: Command,
    cancelled: bool = false,

    pub fn deinit(self: *Entry) void {
        self.arena.deinit();
    }

    fn close(self: *Entry, owner: Owner, id: Bytes) void {
        if (is(&self.owner, &owner) and (is(id, "__SYSTEM_ALL_DIALOG__") or is(id, self.command.id)))
            self.cancelled = true;
    }

    pub fn event(self: *const Entry, a: Allocator, selection: Selection) !t.Event {
        const cmd = self.command;
        const value: ?Bytes = if (self.cancelled) null else switch (selection) {
            .cancel => null,
            .path => |path| if (!safe(path) or !std.fs.path.isAbsolute(path))
                null
            else if (cmd.kind == .save)
                try cmd.withExtension(a, path)
            else
                path,
            .rgb => |c| try std.fmt.allocPrint(a, "{d},{d},{d}", .{ c >> 16, (c >> 8) & 255, c & 255 }),
        };
        const refs = try a.alloc(?Bytes, if (value != null) 3 else 2);
        refs[0] = @tagName(cmd.kind);
        refs[1] = cmd.id;
        if (value) |v| refs[2] = v;
        return .{
            .id = if (value == null) "OnSystemDialogCancel" else if (std.mem.startsWith(u8, cmd.id, "On")) cmd.id else "OnSystemDialog",
            .refs = refs,
            .confidential = value != null,
            .confine_reply = true,
        };
    }
};

/// Native common dialogs own a nested loop. Do not recursively enter another
/// picker from its timer; close requests still address active and queued IDs.
pub const Queue = struct {
    active: ?*Entry = null,
    waiting: [16]Entry = undefined,
    len: usize = 0,

    pub fn deinit(self: *Queue) void {
        for (self.waiting[0..self.len]) |*item| item.deinit();
    }

    pub fn submit(self: *Queue, gpa: Allocator, owner: Owner, command: Command) !void {
        if (command.kind == .close) {
            if (self.active) |item| item.close(owner, command.id);
            for (self.waiting[0..self.len]) |*item| item.close(owner, command.id);
            return;
        }
        if (self.len == self.waiting.len) return error.DialogQueueFull;
        const item = &self.waiting[self.len];
        item.* = .{ .arena = .init(gpa), .owner = owner, .command = command };
        errdefer item.deinit();
        inline for (.{ "id", "title", "dir", "filter", "name", "ext" }) |field|
            @field(item.command, field) = try item.arena.allocator().dupe(u8, @field(command, field));
        self.len += 1;
    }

    fn remove(self: *Queue, index: usize) Entry {
        const entry = self.waiting[index];
        self.len -= 1;
        std.mem.copyForwards(Entry, self.waiting[index..self.len], self.waiting[index + 1 .. self.len + 1]);
        return entry;
    }

    pub fn take(self: *Queue) ?Entry {
        return if (self.len == 0) null else self.remove(0);
    }

    pub fn takeCancelled(self: *Queue) ?Entry {
        for (self.waiting[0..self.len], 0..) |*item, i| if (item.cancelled) return self.remove(i);
        return null;
    }

    pub fn forget(self: *Queue, owner: Owner) void {
        if (self.active) |item| item.close(owner, "__SYSTEM_ALL_DIALOG__");
        var i: usize = 0;
        while (i < self.len) {
            if (is(&self.waiting[i].owner, &owner)) {
                var old = self.remove(i);
                old.deinit();
            } else i += 1;
        }
    }
};

test "system dialogs close by owner and id, including the active picker, without closing later requests" {
    const gpa = std.testing.allocator;
    const first: Owner = @splat('a');
    const second: Owner = @splat('b');
    var queue: Queue = .{};
    defer queue.deinit();
    try queue.submit(gpa, first, .{ .kind = .folder, .id = "OnPick" });
    var active = queue.take().?;
    defer active.deinit();
    queue.active = &active;
    defer queue.active = null;
    try queue.submit(gpa, first, .{ .kind = .open, .id = "next" });
    try queue.submit(gpa, second, .{ .kind = .color, .id = "OnPick" });
    try queue.submit(gpa, first, .{ .kind = .close, .id = "next" });
    try std.testing.expect(!active.cancelled);
    var cancelled = queue.takeCancelled().?;
    defer cancelled.deinit();
    try std.testing.expectEqualStrings("next", cancelled.command.id);
    try queue.submit(gpa, first, .{ .kind = .save, .id = "pending" });
    try queue.submit(gpa, first, .{ .kind = .close, .id = "__SYSTEM_ALL_DIALOG__" });
    try std.testing.expect(active.cancelled);
    try queue.submit(gpa, first, .{ .kind = .save, .id = "later" });
    var pending = queue.takeCancelled().?;
    defer pending.deinit();
    try std.testing.expectEqualStrings("pending", pending.command.id);
    try std.testing.expect(queue.takeCancelled() == null);
    queue.forget(first);
    var remaining = queue.take().?;
    defer remaining.deinit();
    try std.testing.expectEqual(second, remaining.owner);
    try std.testing.expect(queue.take() == null);
}

test "system dialogs save returns only a path and rejects unsafe SHIORI fields" {
    const gpa = std.testing.allocator;
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", a);
    const path = try std.fs.path.join(a, &.{ root, "new" });
    var queue: Queue = .{};
    defer queue.deinit();
    const owner: Owner = @splat('a');
    try queue.submit(gpa, owner, .{ .kind = .save, .ext = "txt" });
    var entry = queue.take().?;
    defer entry.deinit();
    const saved = try entry.event(a, .{ .path = path });
    try std.testing.expectEqualStrings(try std.mem.concat(a, u8, &.{ path, ".txt" }), saved.refs[2].?);
    try std.testing.expectError(error.FileNotFound, tmp.dir.access(std.testing.io, "new.txt", .{}));
    const explicit = try std.mem.concat(a, u8, &.{ path, ".dic" });
    try std.testing.expectEqualStrings(explicit, (try entry.event(a, .{ .path = explicit })).refs[2].?);
    const bad = try std.mem.concat(a, u8, &.{ path, "\nReference3: forged" });
    try std.testing.expectEqualStrings("OnSystemDialogCancel", (try entry.event(a, .{ .path = bad })).id);
    try std.testing.expectEqualStrings("OnSystemDialogCancel", (try entry.event(a, .cancel)).id);
    try std.testing.expect(Command.parse(&.{ "open", "dialog", "color", "--id=OnX\r\nFake: 1" }) == null);
    try std.testing.expect(Command.parse(&.{ "open", "dialog", "color", "--color=256 0 0" }) == null);
}
