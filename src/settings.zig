//! Only the profile owner writes settings. Playback titles are private by
//! default; neither they nor command-line overrides appear in this file.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Settings = @This();
const lang = @import("i18n.zig");
const filename = ".yassp-settings.json";

music: bool = false,
video: bool = false,
ghost_menu: bool = true,
language: lang.Code = .{},

pub const Key = enum { music, video };

const Stored = struct {
    music: bool = false,
    video: bool = false,
    ghost_menu: bool = true,
    language: []const u8 = "",
};

test "one profile's video opt-in survives a restart without saving temporary music sharing" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    var saved = try load(io, a, base);
    const session = saved.forLaunch(true);
    var changed = session;
    changed.language = lang.Code.parse("ja").?;
    changed.ghost_menu = false;
    saved.update(session, changed);
    try std.testing.expect(!saved.music and !saved.video);
    saved.video = true;
    try saved.save(io, a, base);
    const persisted = try load(io, a, base);
    try std.testing.expect(!persisted.music and persisted.video);
    try std.testing.expect(!persisted.ghost_menu);
    try std.testing.expectEqualStrings("ja", persisted.language.slice());
    try std.testing.expect(!persisted.forLaunch(false).video);
    if (@import("builtin").os.tag == .linux) {
        const stat = try tmp.dir.statFile(io, filename, .{});
        try std.testing.expectEqual(0, stat.permissions.toMode() & 0o077);
        try tmp.dir.setFilePermissions(io, filename, .fromMode(0o660), .{});
        try std.testing.expect(!(try load(io, a, base)).video);
        try tmp.dir.setFilePermissions(io, filename, .fromMode(0o600), .{});
    }
    try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = "{\"music\": true," });
    const invalid = try load(io, a, base);
    try std.testing.expect(!invalid.music and !invalid.video);
}

pub fn forLaunch(self: Settings, override: ?bool) Settings {
    const enabled = override orelse return self;
    var current = self;
    current.music = enabled;
    current.video = enabled;
    return current;
}

/// An untouched checkbox may reflect a command-line override; never persist
/// that override while saving an unrelated edit.
pub fn update(self: *Settings, before: Settings, after: Settings) void {
    inline for (comptime std.meta.fieldNames(Settings)) |field| {
        if (!std.meta.eql(@field(before, field), @field(after, field))) @field(self, field) = @field(after, field);
    }
}

pub fn load(io: Io, a: Allocator, base: []const u8) !Settings {
    const dir = try Io.Dir.openDirAbsolute(io, base, .{});
    defer dir.close(io);
    const stat = dir.statFile(io, filename, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return .{},
        else => return err,
    };
    if (stat.kind != .file or stat.size > 4096) return .{};
    const file = try dir.openFile(io, filename, .{ .follow_symlinks = false });
    defer file.close(io);
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var info: linux.Statx = undefined;
        const result = linux.statx(file.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &info);
        if (linux.errno(result) != .SUCCESS or !info.mask.UID or !info.mask.MODE or
            info.uid != linux.geteuid() or info.mode & 0o022 != 0) return .{};
    }
    var buffer: [4096]u8 = undefined;
    const len = try file.readPositionalAll(io, &buffer, 0);
    const parsed = std.json.parseFromSlice(Stored, a, buffer[0..len], .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return .{},
    };
    defer parsed.deinit();
    const record = parsed.value;
    return .{
        .music = record.music,
        .video = record.video,
        .ghost_menu = record.ghost_menu,
        .language = lang.Code.parse(record.language) orelse .{},
    };
}

pub fn save(self: Settings, io: Io, a: Allocator, base: []const u8) !void {
    const dir = try Io.Dir.openDirAbsolute(io, base, .{});
    defer dir.close(io);
    const data = Stored{ .music = self.music, .video = self.video, .ghost_menu = self.ghost_menu, .language = self.language.slice() };
    const json = try std.json.Stringify.valueAlloc(a, data, .{});
    defer a.free(json);
    const permissions: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file;
    var file = try dir.createFileAtomic(io, filename, .{ .replace = true, .permissions = permissions });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, json);
    try file.file.writeStreamingAll(io, "\n");
    try file.replace(io);
}
