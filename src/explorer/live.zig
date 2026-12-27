const std = @import("std");
const t = @import("../live_types.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

/// The executable the user approved, not just the package containing it.
pub const PluginImage = struct {
    dll: Bytes,
    stamp: struct {
        directory: u64,
        descriptor: [32]u8,
        inode: u64,
        size: u64,
        mtime_ns: i128,
    },

    pub fn same(self: PluginImage, other: PluginImage) bool {
        return std.mem.eql(u8, self.dll, other.dll) and std.meta.eql(self.stamp, other.stamp);
    }
};

pub const Command = struct {
    kind: enum { query, reserve, shell, balloon, dress, plugin, unload_plugin, headline, update_query, query_dialogue_mode },
    paths: []const Bytes = &.{},
    path: Bytes = "",
    plugin_image: ?PluginImage = null,
    shell: Bytes = "",
    revision: u64 = 0,
    scope: u32 = 0,
    id: u32 = 0,
    /// The value observed when the row was displayed, not the desired value.
    enabled: bool = false,
    events: []const t.Event = &.{},
    headline_depth: u8 = 0,
    /// Only a completed read identifies a used sensor, not begin/failure events.
    headline_source: ?t.Pack = null,
    /// Already escaped by the headline reader; never a local program.
    fallback: Bytes = "",
};

pub const State = struct {
    shell: Bytes,
    balloon: Bytes,
    revision: u64 = 0,
    dress: []const Dress = &.{},
};

pub const Dress = struct { scope: u32, id: u32, name: Bytes, enabled: bool, thumbnail: Bytes = "" };

const Plugin = struct { enabled: bool, logging: bool };
const permissions: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file;

// Only the controller writes. A single atomic record per installation lets
// resident calls read both flags together without scanning the entire profile,
// and keeps plugin-controlled files separate from the user's permission.
fn filename(a: Allocator, path: Bytes) !Bytes {
    if (!std.fs.path.isAbsolute(path)) return error.InvalidPath;
    const Sha256 = std.crypto.hash.sha2.Sha256;
    var hash: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(path, &hash, .{});
    return a.print(".yassp-plugin-{x}.json", .{&hash});
}

pub fn pluginSettings(io: Io, a: Allocator, base: Bytes, path: Bytes) !Plugin {
    const name = try filename(a, path);
    defer a.free(name);
    const dir = try Io.Dir.openDirAbsolute(io, base, .{ .follow_symlinks = false });
    defer dir.close(io);
    const stat = dir.statFile(io, name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{ .enabled = true, .logging = false },
        else => return err,
    };
    var buffer: [128]u8 = undefined;
    if (stat.kind != .file or stat.size > buffer.len) return error.InvalidPluginSettings;
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false });
    defer file.close(io);
    const n = try file.readPositionalAll(io, &buffer, 0);
    const parsed = try std.json.parseFromSlice(Plugin, a, buffer[0..n], .{});
    defer parsed.deinit();
    return parsed.value;
}

pub fn setPlugin(io: Io, a: Allocator, base: Bytes, path: Bytes, enabled: bool, logging: bool) !void {
    const name = try filename(a, path);
    defer a.free(name);
    const dir = try Io.Dir.openDirAbsolute(io, base, .{ .follow_symlinks = false });
    defer dir.close(io);
    const json = try std.json.Stringify.valueAlloc(a, Plugin{ .enabled = enabled, .logging = logging }, .{});
    defer a.free(json);
    var file = try dir.createFileAtomic(io, name, .{ .replace = true, .permissions = permissions });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, json);
    try file.replace(io);
}

test "plugin controls persist independently for identically named plugins in different groups" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const first = try std.fs.path.join(a, &.{ base, "plugin", "test" });
    const second = try std.fs.path.join(a, &.{ base, "groups", "other", "plugin", "test" });
    try setPlugin(io, a, base, first, false, true);
    const initial = try pluginSettings(io, a, base, first);
    try std.testing.expect(!initial.enabled and initial.logging);
    const other = try pluginSettings(io, a, base, second);
    try std.testing.expect(other.enabled and !other.logging);
    try setPlugin(io, a, base, first, true, false);
    const enabled = try pluginSettings(io, a, base, first);
    try std.testing.expect(enabled.enabled and !enabled.logging);
}
