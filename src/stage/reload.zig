const std = @import("std");
const t = @import("../live_types.zig");
const testing = std.testing;
const ghost = @import("../ghost.zig");
const wrapper = @import("../wrapper.zig");
const ipc = @import("../ipc.zig");
const charset = @import("../charset.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;

pub const Selection = struct {
    ghost: bool = false,
    shell: bool = false,
    balloon: bool = false,
    headline: bool = false,
    plugin: bool = false,

    pub const all: Selection = .{ .ghost = true, .shell = true, .balloon = true, .headline = true, .plugin = true };

    fn parse(list: Bytes) ?Selection {
        var it = std.mem.tokenizeScalar(u8, list, ' ');
        var selection: Selection = .{};
        var found = false;
        while (it.next()) |word| {
            inline for (comptime std.meta.fieldNames(Selection)) |field| {
                if (is(word, field)) {
                    @field(selection, field) = true;
                    found = true;
                    break;
                }
            } else return null;
        }
        return if (found) selection else null;
    }
};

fn is(left: Bytes, right: Bytes) bool {
    return std.mem.eql(u8, left, right);
}

pub const Operation = enum { load, unload, reload };
pub const Command = union(enum) {
    descript: Selection,
    shiori: Operation,
    makoto: Operation,
    shell,
    balloon,
    ghost,

    pub fn parse(args: []const Bytes) ?Command {
        if (args.len == 1 and is(args[0], "reloadsurface")) return .shell;
        if (args.len < 2 or args.len > 3) return null;
        const op = std.meta.stringToEnum(Operation, args[0]) orelse return null;
        if (op == .reload and is(args[1], "descript"))
            return .{ .descript = if (args.len == 2) .all else Selection.parse(args[2]) orelse return null };
        if (args.len != 2) return null;
        if (is(args[1], "shiori")) return .{ .shiori = op };
        if (is(args[1], "makoto")) return .{ .makoto = op };
        if (op != .reload) return null;
        if (is(args[1], "shell")) return .shell;
        if (is(args[1], "balloon")) return .balloon;
        if (is(args[1], "ghost")) return .ghost;
        return null;
    }
};

// MAKOTO/2.0 is a string filter, not a SHIORI event. Never interpret any
// extra response fields as commands, notification scripts or peer routing.
fn translated(a: Allocator, raw: Bytes, original: Bytes) !Bytes {
    if (std.mem.findScalar(u8, raw, 0) != null or !std.mem.endsWith(u8, raw, "\r\n\r\n")) return error.InvalidMakotoResponse;
    var lines = std.mem.splitSequence(u8, raw[0 .. raw.len - 4], "\r\n");
    const status = lines.next() orelse return error.InvalidMakotoResponse;
    if (std.mem.startsWith(u8, status, "MAKOTO/2.0 204 ")) return original;
    if (!std.mem.startsWith(u8, status, "MAKOTO/2.0 200 ")) return error.InvalidMakotoResponse;
    var text: ?Bytes = null;
    var encoding: ?Bytes = null;
    while (lines.next()) |line| {
        if (std.mem.findAny(u8, line, "\r\n") != null) return error.InvalidMakotoResponse;
        const name, const rest = std.mem.cutScalar(u8, line, ':') orelse return error.InvalidMakotoResponse;
        const value = if (rest.len > 0 and rest[0] == ' ') rest[1..] else rest;
        if (std.ascii.eqlIgnoreCase(name, "String")) {
            if (text != null) return error.InvalidMakotoResponse;
            text = value;
        } else if (std.ascii.eqlIgnoreCase(name, "Charset")) {
            if (encoding != null) return error.InvalidMakotoResponse;
            encoding = value;
        }
    }
    return charset.decode(a, text orelse return error.InvalidMakotoResponse, encoding orelse "Shift_JIS");
}

pub const Translators = struct {
    clients: [2]?ipc.Client = .{ null, null },

    pub fn closeShell(self: *Translators, io: Io) void {
        if (self.clients[1]) |*client| client.close(io);
        self.clients[1] = null;
    }

    pub fn close(self: *Translators, io: Io) void {
        for (&self.clients) |*slot| {
            if (slot.*) |*client| client.close(io);
            slot.* = null;
        }
    }

    pub fn active(self: *const Translators) bool {
        return self.clients[0] != null or self.clients[1] != null;
    }

    // Only a local, explicit control may load translators. The descriptor
    // selects a regular package file, never a script argument or external URL.
    pub fn change(self: *Translators, op: Operation, a: Allocator, stage: anytype, exe: Bytes) !bool {
        const bridge = stage.bridge;
        const io = bridge.io;
        if (op == .unload) {
            if (!self.active()) return false;
            self.close(io);
            return true;
        }
        if (op == .load and self.active()) return false;
        const paths = [_]?Bytes{
            try ghost.makotoPath(io, a, stage.g.master, stage.g.balloon_descriptor),
            try ghost.makotoPath(io, a, stage.info.shell.path, ""),
        };
        self.close(io);
        errdefer self.close(io);
        for (&self.clients, paths) |*slot, path| {
            const dll = path orelse continue;
            slot.* = try wrapper.spawn(io, bridge.gpa, a, exe, "makoto", dll, .{ .prefix = bridge.config.wine_prefix, .profile = bridge.config.base });
        }
        return self.active();
    }

    pub fn filter(self: *Translators, io: Io, a: Allocator, input: Bytes, budget: *usize) !Bytes {
        var script = input;
        for (&self.clients) |*slot| {
            const client = if (slot.*) |*c| c else continue;
            if (std.mem.findAny(u8, script, "\r\n\x00") != null) break;
            const request = try std.fmt.allocPrint(a, "EXECUTE MAKOTO/2.0\r\nSender: YASSP\r\nString: {s}\r\nCharset: UTF-8\r\n\r\n", .{script});
            const result = client.call(io, a, .request, request) catch |err| {
                client.close(io);
                slot.* = null;
                if (err == error.Canceled or err == error.OutOfMemory) return err;
                continue;
            };
            if (result.kind != .response) continue;
            if (result.payload.len > budget.*) return error.EventChainLimit;
            budget.* -= result.payload.len;
            script = translated(a, result.payload, script) catch |err| switch (err) {
                error.OutOfMemory => return err,
                else => continue,
            };
            if (script.len > @import("../player.zig").scriptLimit(false)) return error.ScriptLimit;
        }
        return script;
    }
};

test "resident reload does not follow replaced engines or translators outside the Ghost" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.dll", .data = "" });
    try tmp.dir.symLink(io, "../../outside.dll", "ghost/master/makoto.dll", .{});
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const master = try tmp.dir.realPathFileAlloc(io, "ghost/master", a);
    const dll = try std.fs.path.join(a, &.{ master, "makoto.dll" });
    const g: ghost.Ghost = .{ .root = root, .master = master, .name = "Test", .sakura = "A", .kero = "", .dll = dll, .shell = root, .default_surface = 0, .charset = "UTF-8", .alpha = null };
    try testing.expectError(error.UnsafePath, ghost.checkBackend(io, a, &g));
    try testing.expectError(error.UnsafePath, ghost.makotoPath(io, a, master, ""));
    try testing.expectError(error.UnsafePath, ghost.makotoPath(io, a, master, "makoto,../../outside.dll"));
}

test "resident reload translator decodes MAKOTO records, not SHIORI scripts or malformed strings" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try testing.expectEqualStrings("あ", try translated(a, "MAKOTO/2.0 200 OK\r\nString: \x82\xa0\r\nCharset: Shift_JIS\r\n\r\n", "old"));
    try testing.expectEqualStrings("old", try translated(a, "MAKOTO/2.0 204 No Content\r\nString: nope\r\n\r\n", "old"));
    try testing.expectError(error.InvalidMakotoResponse, translated(a, "SHIORI/3.0 200 OK\r\nString: bad\r\n\r\n", "old"));
    try testing.expectError(error.InvalidMakotoResponse, translated(a, "MAKOTO/2.0 200 OK\r\nString: one\r\nString: two\r\n\r\n", "old"));
}
