//! The profile owner is the sole writer. Retained paths are hints only: never
//! open a resource by a persisted path without matching the current catalog.
const std = @import("std");
const library = @import("../library.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Arena = std.heap.ArenaAllocator;
const Bytes = []const u8;
const testing = std.testing;
const filename = ".yassp-explorer.json";
const limit = 4 * 1024 * 1024;

pub const Result = struct {
    path: Bytes,
    status: enum { checked, updated, failed },
    time: ?i64 = null,
    count: usize = 0,
    reason: Bytes = "",
};

pub const Data = struct {
    layout: Bytes = "",
    ghost: Bytes = "",
    balloon: Bytes = "",
    priority: Bytes = "",
    skin: Bytes = "",
    favorites: []const Bytes = &.{},
    results: []const Result = &.{},

    pub fn favorite(self: Data, key: Bytes) bool {
        return contains(self.favorites, key);
    }

    fn contains(keys: []const Bytes, key: Bytes) bool {
        for (keys) |item| if (library.samePath(item, key)) return true;
        return false;
    }

    pub fn toggle(self: *Data, a: Allocator, keys: []const Bytes) !void {
        // A mixed selection means add all; only a fully marked one is cleared.
        const remove = for (keys) |key| {
            if (!self.favorite(key)) break false;
        } else true;
        var list: std.ArrayList(Bytes) = .empty;
        for (self.favorites) |item| {
            if (!remove or !contains(keys, item)) try list.append(a, item);
        }
        if (!remove) for (keys) |key| {
            if (!self.favorite(key)) try list.append(a, key);
        };
        self.favorites = list.items;
    }

    pub fn rekey(self: *Data, a: Allocator, source: Bytes, destination: Bytes) !void {
        inline for (.{ "ghost", "balloon", "priority" }) |field| {
            if (library.samePath(@field(self, field), source)) @field(self, field) = destination;
        }
        const keys = try a.dupe(Bytes, self.favorites);
        for (keys) |*key| if (library.samePath(key.*, source)) {
            key.* = destination;
        };
        self.favorites = keys;
        const results = try a.dupe(Result, self.results);
        for (results) |*item| if (library.samePath(item.path, source)) {
            item.path = destination;
        };
        self.results = results;
    }

    pub fn forget(self: *Data, path: Bytes) void {
        // Keep the favorite so reinstalling at the same location restores it.
        inline for (.{ "ghost", "balloon", "priority", "skin" }) |field| {
            if (library.samePath(@field(self, field), path)) @field(self, field) = "";
        }
    }

    pub fn record(self: *Data, a: Allocator, results: []const Result) !void {
        var list: std.ArrayList(Result) = .empty;
        try list.appendSlice(a, results);
        for (self.results) |previous| {
            for (results) |item| {
                if (library.samePath(previous.path, item.path)) break;
            } else try list.append(a, previous);
        }
        self.results = list.items;
    }
};

test "a mixed favorite selection and group move keep the correct item on relaunch" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = Arena.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var profile = try Store.init(io, testing.allocator, base);
    defer profile.deinit();
    var draft = profile.data;
    draft.priority = "alpha";
    try draft.toggle(a, &.{"alpha"});
    try draft.toggle(a, &.{ "alpha", "beta" });
    try draft.rekey(a, "alpha", "grouped");
    try profile.save(draft);
    var restored = try Store.init(io, testing.allocator, base);
    defer restored.deinit();
    try testing.expectEqualStrings("grouped", restored.data.priority);
    try testing.expect(!restored.data.favorite("alpha"));
    try testing.expect(restored.data.favorite("beta") and restored.data.favorite("grouped"));
    draft = restored.data;
    try draft.toggle(a, &.{ "grouped", "beta" });
    try testing.expectEqual(0, draft.favorites.len);
    try testing.expect(restored.data.favorite("grouped"));
}

test "malformed explorer data does not select or launch anything" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(base);
    try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = "{\"ghost\":\"bad\",\"favorites\":[" });
    var profile = try Store.init(io, testing.allocator, base);
    defer profile.deinit();
    try testing.expectEqualStrings("", profile.data.ghost);
}

pub const Store = struct {
    io: Io,
    base: Bytes,
    memory: Arena,
    data: Data = .{},

    fn parse(a: Allocator, bytes: Bytes) !Data {
        return std.json.parseFromSliceLeaky(Data, a, bytes, .{ .ignore_unknown_fields = true });
    }

    pub fn init(io: Io, gpa: Allocator, base: Bytes) !Store {
        var self = Store{ .io = io, .base = base, .memory = .init(gpa) };
        errdefer self.deinit();
        const dir = try Io.Dir.openDirAbsolute(io, base, .{});
        defer dir.close(io);
        const stat = dir.statFile(io, filename, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => return self,
            else => return err,
        };
        if (stat.kind != .file or stat.size > limit) return self;
        const file = try dir.openFile(io, filename, .{ .follow_symlinks = false });
        defer file.close(io);
        const a = self.memory.allocator();
        const bytes = try a.alloc(u8, @intCast(stat.size));
        const len = try file.readPositionalAll(io, bytes, 0);
        self.data = parse(a, bytes[0..len]) catch |err| switch (err) {
            error.OutOfMemory => return err,
            else => .{},
        };
        return self;
    }

    pub fn deinit(self: *Store) void {
        self.memory.deinit();
    }

    // Parse into fresh memory before replacing the file. A failed write leaves
    // both the UI and the next launch pointing at the previous selection.
    pub fn save(self: *Store, draft: Data) !void {
        var next = Arena.init(self.memory.child_allocator);
        errdefer next.deinit();
        const a = next.allocator();
        const bytes = try std.json.Stringify.valueAlloc(a, draft, .{});
        if (bytes.len > limit) return error.FileTooBig;
        const data = try parse(a, bytes);
        const dir = try Io.Dir.openDirAbsolute(self.io, self.base, .{});
        defer dir.close(self.io);
        var file = try dir.createFileAtomic(self.io, filename, .{
            .replace = true,
            .permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file,
        });
        defer file.deinit(self.io);
        try file.file.writeStreamingAll(self.io, bytes);
        try file.replace(self.io);
        self.memory.deinit();
        self.memory = next;
        self.data = data;
    }
};
