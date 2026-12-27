//! Per-resident developer controls. Never retain raw events or input fields.
const std = @import("std");
const t = @import("../live_types.zig");
const sm = @import("../surface/model.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const is = std.ascii.eqlIgnoreCase;

pub const Engine = struct {
    version: Bytes = "",
    craftman: Bytes = "",
    craftmanw: Bytes = "",
    name: Bytes = "",

    pub fn load(a: Allocator, d: t.Dispatcher) !Engine {
        var engine: Engine = .{};
        inline for (comptime std.meta.fieldNames(Engine)) |id| {
            const reply = try d.send(a, .{ .id = id });
            @field(engine, id) = reply.value orelse "";
        }
        return engine;
    }

    /// The four replies borrow the startup arena. Retain only plain metadata,
    /// never raw response bytes, extra headers or a malformed narrow string.
    pub fn retain(self: Engine, lifetime: Allocator) !Engine {
        var result: Engine = .{};
        inline for (comptime std.meta.fieldNames(Engine)) |id| {
            const value = std.mem.trim(u8, @field(self, id), " \t");
            const narrow = comptime is(id, "name") or is(id, "craftman");
            if (value.len > 0 and value.len <= 4096 and std.unicode.utf8ValidateSlice(value)) {
                for (value) |ch| {
                    if (std.ascii.isControl(ch) or (narrow and ch > 127)) break;
                } else @field(result, id) = try lifetime.dupe(u8, value);
            }
        }
        return result;
    }
};

pub const Modes = struct { log: bool = false, debug: bool = false };
pub const View = struct {
    engine: Engine,
    modes: Modes,
    shell: t.Pack,
    current: i32,
    surfaces: Bytes,
};

pub fn reserved(id: Bytes) bool {
    const key = std.mem.trim(u8, id, " \t");
    return is(key, "enable_log") or is(key, "enable_debug") or is(key, "log_path");
}

pub const Kind = enum { snapshot, reset, enable_log, enable_debug, log_path, get, notify, script_log, clear_scripts };
pub const Command = struct {
    kind: Kind,
    enabled: bool = false,
    scope: u32 = 0,
    id: Bytes = "",
    refs: Bytes = "",

    fn event(self: Command, a: Allocator) !t.Event {
        const id = std.mem.trim(u8, self.id, " \t");
        if (id.len == 0 or id.len > 256 or reserved(id) or self.refs.len > 64 * 1024)
            return error.InvalidInspectorRequest;
        for (id) |ch| if (std.ascii.isControl(ch)) return error.InvalidInspectorRequest;
        var refs: std.ArrayList(?Bytes) = .empty;
        if (self.refs.len > 0) {
            var lines = std.mem.splitScalar(u8, self.refs, '\n');
            while (lines.next()) |line| {
                const text = std.mem.cutSuffix(u8, line, "\r") orelse line;
                if (refs.items.len == 128 or std.mem.findAny(u8, text, "\r\x00") != null) return error.InvalidInspectorRequest;
                try refs.append(a, text);
            }
        }
        return .{ .id = id, .refs = refs.items, .notify = self.kind == .notify, .confidential = true };
    }
};

pub const State = struct {
    unlocked: bool = false,
    engine: ?Engine = null,
    modes: Modes = .{},
    scripts: ?*ScriptLog = null,

    // Allocate only for an unlocked resident that receives an eligible
    // script. Keep whole entries; never expose a partial command or character.
    const ScriptLog = struct {
        gpa: Allocator,
        entries: [32]Bytes = @splat(""),
        next: usize = 0,

        fn text(self: *const ScriptLog, a: Allocator) !Bytes {
            var ordered: [32]Bytes = undefined;
            var count: usize = 0;
            for (0..self.entries.len) |i| {
                const script = self.entries[(self.next + i) % self.entries.len];
                if (script.len == 0) continue;
                ordered[count] = script;
                count += 1;
            }
            return std.mem.join(a, "\n\n", ordered[0..count]);
        }
    };

    pub fn record(self: *State, gpa: Allocator, script: Bytes) !void {
        if (!self.unlocked or script.len == 0 or script.len > 8192 or std.mem.findScalar(u8, script, 0) != null) return;
        if (self.scripts == null) {
            const log = try gpa.create(ScriptLog);
            log.* = .{ .gpa = gpa };
            self.scripts = log;
        }
        const log = self.scripts.?;
        const owned = try log.gpa.dupe(u8, script);
        log.gpa.free(log.entries[log.next]);
        log.entries[log.next] = owned;
        log.next = (log.next + 1) % log.entries.len;
    }

    pub fn clearScripts(self: *State) void {
        const log = self.scripts orelse return;
        for (log.entries) |entry| log.gpa.free(entry);
        log.gpa.destroy(log);
        self.scripts = null;
    }

    pub fn toggle(self: *State, a: Allocator, d: t.Dispatcher, kind: Kind, enabled: bool) !bool {
        const value = switch (kind) {
            .enable_log => &self.modes.log,
            .enable_debug => &self.modes.debug,
            else => unreachable,
        };
        if (enabled and !self.unlocked) return error.DeveloperDisabled;
        if (value.* == enabled) return false;
        const answer = try d.send(a, .{ .id = @tagName(kind), .notify = true, .refs = &.{if (enabled) "1" else "0"} });
        if (answer.status < 200 or answer.status >= 300) return error.InspectorModeRejected;
        value.* = enabled;
        return true;
    }

    pub fn reset(self: *State, a: Allocator, d: t.Dispatcher) void {
        self.clearScripts();
        // Only toggle clears acknowledged modes. A failed disable stays
        // visible on reopen and is still due at the next shutdown boundary.
        for ([_]Kind{ .enable_log, .enable_debug }) |kind| {
            _ = self.toggle(a, d, kind, false) catch |err| std.log.warn("{t}: {t}", .{ kind, err });
        }
    }

    pub fn execute(self: *State, a: Allocator, lifetime: Allocator, d: t.Dispatcher, cmd: Command, shell: t.Pack, definitions: *const sm.Shell, current: ?i32) !Bytes {
        if (!self.unlocked) return error.DeveloperDisabled;
        switch (cmd.kind) {
            .script_log => return if (self.scripts) |log| log.text(a) else "",
            .clear_scripts => {
                self.clearScripts();
                return "";
            },
            .reset => {
                self.reset(a, d);
                return "";
            },
            .snapshot => {
                // Legacy startup omits the 3.0 probes. Resolve GET String
                // through the negotiated protocol only on first inspection.
                if (self.engine == null) self.engine = try (try Engine.load(a, d)).retain(lifetime);
                const ids = try a.alloc(u32, definitions.surfaces.count());
                var it = definitions.surfaces.keyIterator();
                for (ids) |*id| id.* = it.next().?.*;
                std.mem.sortUnstable(u32, ids, {}, std.sort.asc(u32));
                var list: std.ArrayList(u8) = .empty;
                for (ids, 0..) |id, i| {
                    if (i != 0) try list.append(a, ',');
                    try list.print(a, "{d}", .{id});
                }
                return @import("../relay.zig").encode(a, View{
                    .modes = self.modes,
                    .engine = self.engine.?,
                    .shell = shell,
                    .current = current orelse -1,
                    .surfaces = list.items,
                });
            },
            .enable_log, .enable_debug => {
                _ = try self.toggle(a, d, cmd.kind, cmd.enabled);
                return "";
            },
            .log_path => return (try d.send(a, .{ .id = "log_path" })).value orelse error.NoLogPath,
            .get, .notify => {
                const answer = try d.send(a, try cmd.event(a));
                const text = answer.value orelse answer.script orelse "";
                if (text.len > 256 * 1024 or std.mem.findScalar(u8, text, 0) != null) return error.InvalidInspectorResponse;
                return a.print("{d}\n{s}", .{ answer.status, text });
            },
        }
    }
};

/// Wine is launched with the Ghost under Z:\. Do not resolve arbitrary drive
/// mappings, URLs, linked paths, device files or commands from log_path.
pub fn readLog(io: std.Io, a: Allocator, root: Bytes, path: Bytes, charset: Bytes) !Bytes {
    const filename = if (@import("builtin").os.tag == .linux and std.ascii.startsWithIgnoreCase(path, "Z:\\")) blk: {
        const native = try a.dupe(u8, path[2..]);
        std.mem.replaceScalar(u8, native, '\\', '/');
        break :blk native;
    } else path;
    return @import("../explorer/files.zig").readme(io, a, root, filename, charset);
}

const testing = std.testing;

test "inspector engine fields survive startup scratch and reject non-ASCII narrow resources" {
    var label = "漢字".*;
    const engine = try (Engine{ .name = "名前", .version = "1.2", .craftman = "作者", .craftmanw = &label }).retain(testing.allocator);
    defer testing.allocator.free(engine.version);
    defer testing.allocator.free(engine.craftmanw);
    @memset(&label, 0);
    try testing.expectEqualStrings("", engine.name);
    try testing.expectEqualStrings("", engine.craftman);
    try testing.expectEqualStrings("漢字", engine.craftmanw);
    try testing.expectEqualStrings("1.2", engine.version);
}

test "inspector log reader confines text to the Ghost and rejects links, binaries and relative paths" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try tmp.dir.createDirPath(io, "ghost");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/engine.log", .data = "\\![open,developer]\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/bad.log", .data = "a\x00b" });
    try tmp.dir.writeFile(io, .{ .sub_path = "outside", .data = "secret" });
    const root = try tmp.dir.realPathFileAlloc(io, "ghost", a);
    const full = try tmp.dir.realPathFileAlloc(io, "ghost/engine.log", a);
    try testing.expectEqualStrings("\\![open,developer]\n", try readLog(io, a, root, full, "UTF-8"));
    try testing.expectError(error.UnsafePath, readLog(io, a, root, "engine.log", "UTF-8"));
    try testing.expectError(error.UnsafePath, readLog(io, a, root, try tmp.dir.realPathFileAlloc(io, "outside", a), "UTF-8"));
    try testing.expectError(error.InvalidText, readLog(io, a, root, try tmp.dir.realPathFileAlloc(io, "ghost/bad.log", a), "UTF-8"));
    if (@import("builtin").os.tag == .linux) {
        const dos = try a.print("Z:{s}", .{full});
        std.mem.replaceScalar(u8, dos, '/', '\\');
        try testing.expectEqualStrings("\\![open,developer]\n", try readLog(io, a, root, dos, "UTF-8"));
        try tmp.dir.symLink(io, "../outside", "ghost/link.log", .{});
        try testing.expectError(error.UnsafePath, readLog(io, a, root, try std.fs.path.join(a, &.{ root, "link.log" }), "UTF-8"));
    }
}

test "inspector rejects reserved requests and injected fields, preserving empty references" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]Bytes{ "enable_log", " ENABLE_DEBUG ", "log_path", "OnPing\r\nSender: attacker" }) |id|
        try testing.expectError(error.InvalidInspectorRequest, (Command{ .kind = .get, .id = id }).event(a));
    const cmd: Command = .{ .kind = .notify, .id = "OnInspect", .refs = "a\r\n\r\nc" };
    const ev = try cmd.event(a);
    try testing.expect(ev.notify and ev.confidential);
    try testing.expectEqualDeep(@as([]const ?Bytes, &.{ "a", "", "c" }), ev.refs);
}
