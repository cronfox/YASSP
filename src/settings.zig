//! Only the profile owner writes settings. Playback titles are private by
//! default; neither they nor command-line overrides appear in this file.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Settings = @This();
const lang = @import("i18n.zig");
const Fallback = @import("charset.zig").Fallback;
const Mode = @import("permissions.zig").Mode;
const ProgramMode = @import("permissions.zig").ProgramMode;
const filename = ".yassp-settings.json";
const permissions: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file;

music: bool = false,
video: bool = false,
audio_cd: bool = false,
permission_mode: Mode = .ssp,
program_mode: ProgramMode = .ghost_path,
map_windows_programs: bool = true,
ghost_menu: bool = true,
choose_ghost: bool = false,
language: lang.Code = .{},
balloon_encoding: Fallback = .automatic,
readme_encoding: Fallback = .automatic,
developer: bool = false,
trace_shiori: bool = false, // Live session only; never part of Stored.
topmost: bool = false,
show_taskbar: bool = false,
shell_scale: u16 = 100,
balloon_scale: u16 = 100,
text_speed: u16 = 40,
balloon_timeout: u16 = 15,
choice_timeout: u16 = 30,
display_revision: DisplayRevision = .{},

/// Persist the invalidation of individual overrides atomically with the new
/// defaults. An old menu packet can then never resurrect an earlier choice.
pub const DisplayRevision = struct {
    topmost: u64 = 0,
    shell_scale: u64 = 0,
    balloon_scale: u64 = 0,
};

pub const Numeric = enum { shell_scale, balloon_scale, text_speed, balloon_timeout, choice_timeout };
pub const Range = struct { min: u16, max: u16 };

/// Percentage, milliseconds per character, and seconds until dismissal.
/// A zero timeout means that only user or script input closes the balloon.
pub fn range(comptime key: Numeric) Range {
    return switch (key) {
        .shell_scale, .balloon_scale => .{ .min = 25, .max = 300 },
        .text_speed => .{ .min = 0, .max = 200 },
        .balloon_timeout, .choice_timeout => .{ .min = 0, .max = 120 },
    };
}

pub fn presentationChanged(before: Settings, after: Settings) bool {
    if (before.topmost != after.topmost or before.show_taskbar != after.show_taskbar) return true;
    inline for (std.enums.values(Numeric)) |key| {
        if (@field(before, @tagName(key)) != @field(after, @tagName(key))) return true;
    }
    return false;
}

pub const Key = enum { music, video };

const defaults = Settings{};
pub const invalid: Settings = .{ .permission_mode = .restricted, .program_mode = .restricted, .map_windows_programs = false };
const Stored = struct {
    music: bool = defaults.music,
    video: bool = defaults.video,
    audio_cd: bool = defaults.audio_cd,
    permission_mode: []const u8 = @tagName(defaults.permission_mode),
    program_mode: ProgramMode = defaults.program_mode,
    map_windows_programs: bool = defaults.map_windows_programs,
    ghost_menu: bool = defaults.ghost_menu,
    choose_ghost: bool = defaults.choose_ghost,
    language: []const u8 = "",
    // Only canonical string labels override automatic detection. Ignore a
    // malformed choice without discarding the other settings.
    balloon_encoding: std.json.Value = .null,
    readme_encoding: std.json.Value = .null,
    developer: bool = defaults.developer,
    topmost: bool = defaults.topmost,
    show_taskbar: bool = defaults.show_taskbar,
    display_revision: DisplayRevision = .{},
    // Only integer tokens in the slider's range override its default.
    // A fractional or oversized number must not invalidate other fields.
    shell_scale: std.json.Value = .null,
    balloon_scale: std.json.Value = .null,
    text_speed: std.json.Value = .null,
    balloon_timeout: std.json.Value = .null,
    choice_timeout: std.json.Value = .null,
};

/// An immediate mode change must not consent to anything still in the
/// dialog's draft, including playback permissions or a language import.
pub const Change = union(enum) {
    apply: Settings,
    developer: bool,

    pub fn resolve(self: Change, current: Settings) Settings {
        return switch (self) {
            .apply => |draft| blk: {
                var next = draft;
                // The program control does not change general permissions.
                next.permission_mode = current.permission_mode;
                next.display_revision = current.display_revision;
                inline for (comptime std.meta.fieldNames(DisplayRevision)) |field| {
                    if (@field(current, field) != @field(next, field)) @field(next.display_revision, field) +%= 1;
                }
                break :blk next;
            },
            .developer => |enabled| blk: {
                var next = current;
                next.developer = enabled;
                next.trace_shiori = false;
                break :blk next;
            },
        };
    }
};

test "Balloon and README encodings only persist on Apply and reopen as independent charset labels" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    try tmp.dir.writeFile(io, .{
        .sub_path = filename,
        .data = "{\"language\":\"ja\",\"audio_cd\":true}",
        .flags = .{ .permissions = permissions },
    });
    var saved = try load(io, a, base);
    const session = saved.forLaunch(true);
    try std.testing.expectEqual(.automatic, session.balloon_encoding);
    try std.testing.expectEqual(.automatic, session.readme_encoding);

    var draft = session;
    draft.balloon_encoding = .shift_jis;
    draft.readme_encoding = .euc_kr;
    const enable: Change = .{ .developer = true };
    const live = enable.resolve(session);
    saved.update(session, live);
    try saved.save(io, a, base);
    const unchanged = try load(io, a, base);
    try std.testing.expectEqual(.automatic, unchanged.balloon_encoding);
    try std.testing.expectEqual(.automatic, unchanged.readme_encoding);

    draft.developer = live.developer;
    const change: Change = .{ .apply = draft };
    const next = change.resolve(live);
    try std.testing.expect(!live.presentationChanged(next));
    saved.update(live, next);
    try saved.save(io, a, base);
    {
        const file = try tmp.dir.openFile(io, filename, .{});
        defer file.close(io);
        var bytes: [4096]u8 = undefined;
        const len = try file.readPositionalAll(io, &bytes, 0);
        const json = try std.json.parseFromSlice(std.json.Value, a, bytes[0..len], .{});
        defer json.deinit();
        try std.testing.expectEqualStrings("Shift_JIS", json.value.object.get("balloon_encoding").?.string);
        try std.testing.expectEqualStrings("EUC-KR", json.value.object.get("readme_encoding").?.string);
    }
    var reopened = try load(io, a, base);
    try std.testing.expectEqual(.shift_jis, reopened.balloon_encoding);
    try std.testing.expectEqual(.euc_kr, reopened.readme_encoding);
    try std.testing.expect(reopened.audio_cd and !reopened.music and !reopened.video);
    try std.testing.expectEqualStrings("ja", reopened.language.slice());

    reopened.balloon_encoding = .automatic;
    try reopened.save(io, a, base);
    const reset = try load(io, a, base);
    try std.testing.expectEqual(.automatic, reset.balloon_encoding);
    try std.testing.expectEqual(.euc_kr, reset.readme_encoding);
}

test "bad encoding values do not discard valid settings or select a noncanonical charset" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    try tmp.dir.writeFile(io, .{
        .sub_path = filename,
        .data =
        \\{"music":true,"balloon_encoding":932,"readme_encoding":"GB18030"}
        ,
        .flags = .{ .permissions = permissions },
    });
    const partial = try load(io, a, base);
    try std.testing.expect(partial.music and !partial.video);
    try std.testing.expectEqual(.automatic, partial.balloon_encoding);
    try std.testing.expectEqual(.gb18030, partial.readme_encoding);
    try tmp.dir.writeFile(io, .{
        .sub_path = filename,
        .data =
        \\{"topmost":true,"balloon_encoding":"Big5","readme_encoding":"cp932"}
        ,
        .flags = .{ .permissions = permissions },
    });
    const other = try load(io, a, base);
    try std.testing.expect(other.topmost);
    try std.testing.expectEqual(.big5, other.balloon_encoding);
    try std.testing.expectEqual(.automatic, other.readme_encoding);
}

test "permission mode defaults to SSP only for new or legacy profiles and survives unrelated Apply" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    try std.testing.expectEqual(.ssp, (try load(io, a, base)).permission_mode);

    for ([_][]const u8{
        "{\"language\":\"ja\"}",
        "{\"permission_mode\":\"ssp\"}",
        "{\"permission_mode\":\"restricted\"}",
    }, [_]Mode{ .ssp, .ssp, .restricted }) |json, expected| {
        try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = json, .flags = .{ .permissions = permissions } });
        var saved = try load(io, a, base);
        try std.testing.expectEqual(expected, saved.permission_mode);
        const live = saved.forLaunch(true);
        const change: Change = .{ .apply = .{ .topmost = true } };
        saved.update(live, change.resolve(live));
        try saved.save(io, a, base);
        const reopened = try load(io, a, base);
        try std.testing.expect(reopened.topmost);
        try std.testing.expectEqual(expected, reopened.permission_mode);
    }
}

test "program permissions default to GhostPath and only Apply saves a draft independently of permission mode" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    const fresh = try load(io, a, base);
    try std.testing.expectEqual(.ghost_path, fresh.program_mode);
    try std.testing.expect(fresh.map_windows_programs);

    try tmp.dir.writeFile(io, .{
        .sub_path = filename,
        .data = "{\"permission_mode\":\"restricted\"}",
        .flags = .{ .permissions = permissions },
    });
    var saved = try load(io, a, base);
    const live = saved.forLaunch(true);
    try std.testing.expectEqual(.ghost_path, live.program_mode);
    try std.testing.expect(live.map_windows_programs);
    var draft = live;
    draft.program_mode = .ssp;
    draft.map_windows_programs = false;

    // Cancel after an immediate developer change must not grant a pending launch permission.
    const enable: Change = .{ .developer = true };
    const current = enable.resolve(live);
    saved.update(live, current);
    try saved.save(io, a, base);
    const cancelled = try load(io, a, base);
    try std.testing.expectEqual(.ghost_path, cancelled.program_mode);
    try std.testing.expect(cancelled.map_windows_programs);

    draft.developer = current.developer;
    const change: Change = .{ .apply = draft };
    const next = change.resolve(current);
    try std.testing.expect(!current.presentationChanged(next));
    saved.update(current, next);
    try saved.save(io, a, base);
    const reopened = try load(io, a, base);
    try std.testing.expectEqual(.ssp, reopened.program_mode);
    try std.testing.expect(!reopened.map_windows_programs);
    try std.testing.expectEqual(.restricted, reopened.permission_mode);
    try std.testing.expect(!reopened.music and !reopened.video);
}

test "invalid program modes cannot grant launches or replace independent profile choices" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    inline for (.{ "\"unknown\"", "\"1\"", "1", "null", "true", "{}", "[]" }) |token| {
        try tmp.dir.writeFile(io, .{
            .sub_path = filename,
            .data = "{\"program_mode\":" ++ token ++ ",\"permission_mode\":\"ssp\",\"map_windows_programs\":false}",
            .flags = .{ .permissions = permissions },
        });
        const saved = try load(io, a, base);
        try std.testing.expectEqual(.restricted, saved.program_mode);
        try std.testing.expectEqual(.ssp, saved.permission_mode);
        try std.testing.expect(!saved.map_windows_programs);
        try saved.save(io, a, base);
        try std.testing.expectEqual(.restricted, (try load(io, a, base)).program_mode);
    }
}

test "invalid permission modes and ambiguous profile settings fail closed" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    for ([_][]const u8{
        "{\"permission_mode\":\"unknown\"}",
        "{\"permission_mode\":0}",
        "{\"permission_mode\":\"0\"}",
        "{\"permission_mode\":null}",
        "{\"permission_mode\":\"ssp\",\"permission_mode\":\"restricted\"}",
        "{\"permission_mode\":\"restricted\"",
        "{\"program_mode\":\"restricted\",\"program_mode\":\"ssp\"}",
        "{\"program_mode\":\"ssp\"",
        "{\"program_mode\":\"ssp\",\"map_windows_programs\":\"false\"}",
    }) |json| {
        try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = json, .flags = .{ .permissions = permissions } });
        const saved = try load(io, a, base);
        try std.testing.expectEqual(.restricted, saved.permission_mode);
        try std.testing.expectEqual(.restricted, saved.program_mode);
        try saved.save(io, a, base);
        try std.testing.expectEqual(.restricted, (try load(io, a, base)).permission_mode);
    }
}

test "invalid presentation parameters do not erase privacy choices or valid zero timeouts" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    try tmp.dir.writeFile(io, .{
        .sub_path = filename,
        .data =
        \\{"music":true,"topmost":true,"shell_scale":-1,"balloon_scale":65536,
        \\ "text_speed":201,"balloon_timeout":0,"choice_timeout":121}
        ,
        .flags = .{ .permissions = permissions },
    });
    var saved = try load(io, a, base);
    try std.testing.expect(saved.music and !saved.video and saved.topmost);
    try std.testing.expectEqual(100, saved.shell_scale);
    try std.testing.expectEqual(100, saved.balloon_scale);
    try std.testing.expectEqual(40, saved.text_speed);
    try std.testing.expectEqual(0, saved.balloon_timeout);
    try std.testing.expectEqual(30, saved.choice_timeout);

    try tmp.dir.writeFile(io, .{
        .sub_path = filename,
        .data =
        \\{"video":true,"language":"ja","shell_scale":300.5,
        \\ "balloon_scale":9223372036854775808,"choice_timeout":12}
        ,
        .flags = .{ .permissions = permissions },
    });
    const partial = try load(io, a, base);
    try std.testing.expect(partial.video);
    try std.testing.expectEqualStrings("ja", partial.language.slice());
    try std.testing.expectEqual(100, partial.shell_scale);
    try std.testing.expectEqual(100, partial.balloon_scale);
    try std.testing.expectEqual(12, partial.choice_timeout);

    const launched = saved.forLaunch(false);
    var draft = launched;
    draft.shell_scale = 300;
    draft.balloon_scale = 25;
    draft.text_speed = 0;
    draft.balloon_timeout = 120;
    draft.choice_timeout = 0;
    saved.update(launched, draft);
    try saved.save(io, a, base);
    const reopened = try load(io, a, base);
    try std.testing.expect(reopened.music and reopened.topmost);
    try std.testing.expectEqual(300, reopened.shell_scale);
    try std.testing.expectEqual(25, reopened.balloon_scale);
    try std.testing.expectEqual(0, reopened.text_speed);
    try std.testing.expectEqual(120, reopened.balloon_timeout);
    try std.testing.expectEqual(0, reopened.choice_timeout);
}

test "audio CD permission requires an explicit Apply and is independent of playback sharing" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    var saved = try load(io, a, base);
    const live = saved.forLaunch(true);
    try std.testing.expect(!live.audio_cd);
    var draft = live;
    draft.audio_cd = true;
    const change: Change = .{ .apply = draft };
    saved.update(live, change.resolve(live));
    try saved.save(io, a, base);
    const reopened = try load(io, a, base);
    try std.testing.expect(reopened.audio_cd and !reopened.music and !reopened.video);
    saved.update(draft, live);
    try saved.save(io, a, base);
    try std.testing.expect(!(try load(io, a, base)).audio_cd);
}

test "taskbar visibility is opt-in and persists on Apply without invalidating Ghost overrides" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    try tmp.dir.writeFile(io, .{
        .sub_path = filename,
        .data =
        \\{"topmost":true,"display_revision":{"topmost":2,"shell_scale":3,"balloon_scale":4}}
        ,
        .flags = .{ .permissions = permissions },
    });
    var saved = try load(io, a, base);
    try std.testing.expect(saved.topmost and !saved.show_taskbar);

    const session = saved.forLaunch(true);
    var draft = session;
    draft.show_taskbar = true;
    const enable: Change = .{ .developer = true };
    const live = enable.resolve(session);
    saved.update(session, live);
    try saved.save(io, a, base);
    try std.testing.expect(!(try load(io, a, base)).show_taskbar);

    draft.developer = live.developer;
    const change: Change = .{ .apply = draft };
    const next = change.resolve(live);
    try std.testing.expect(live.presentationChanged(next));
    saved.update(live, next);
    try saved.save(io, a, base);
    const reopened = try load(io, a, base);
    try std.testing.expect(reopened.show_taskbar and !reopened.music and !reopened.video);
    try std.testing.expectEqual(live.display_revision, reopened.display_revision);
}

test "choosing Ghosts at startup requires Apply and survives changes to session overrides" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    try tmp.dir.writeFile(io, .{
        .sub_path = filename,
        .data = "{\"language\":\"ja\"}",
        .flags = .{ .permissions = permissions },
    });
    var saved = try load(io, a, base);
    const session = saved.forLaunch(true);
    var draft = session;
    draft.choose_ghost = true;
    const enable: Change = .{ .developer = true };
    const live = enable.resolve(session);
    saved.update(session, live);
    try saved.save(io, a, base);
    try std.testing.expect(!(try load(io, a, base)).choose_ghost);

    draft.developer = live.developer;
    const change: Change = .{ .apply = draft };
    saved.update(live, change.resolve(live));
    try saved.save(io, a, base);
    const restarted = try load(io, a, base);
    try std.testing.expect(restarted.choose_ghost and !restarted.music and !restarted.video);
    try std.testing.expectEqualStrings("ja", restarted.language.slice());
}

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
        const untrusted = try load(io, a, base);
        try std.testing.expect(!untrusted.video);
        try std.testing.expectEqual(.restricted, untrusted.permission_mode);
        try std.testing.expectEqual(.restricted, untrusted.program_mode);
        try std.testing.expect(!untrusted.map_windows_programs);
        try tmp.dir.setFilePermissions(io, filename, .fromMode(0o600), .{});
    }
    try tmp.dir.writeFile(io, .{ .sub_path = filename, .data = "{\"music\": true," });
    const truncated = try load(io, a, base);
    try std.testing.expect(!truncated.music and !truncated.video);
    try std.testing.expectEqual(.restricted, truncated.program_mode);
    try std.testing.expect(!truncated.map_windows_programs);
}

test "developer visibility belongs to one profile, not to the session trace or media overrides" {
    const io = std.testing.io;
    const a = std.testing.allocator;
    var first = std.testing.tmpDir(.{});
    defer first.cleanup();
    var second = std.testing.tmpDir(.{});
    defer second.cleanup();
    const base = try first.dir.realPathFileAlloc(io, ".", a);
    defer a.free(base);
    const other = try second.dir.realPathFileAlloc(io, ".", a);
    defer a.free(other);
    try first.dir.writeFile(io, .{
        .sub_path = filename,
        .data = "{\"ghost_menu\":false,\"language\":\"ja\"}",
        .flags = .{ .permissions = permissions },
    });
    var saved = try load(io, a, base);
    try std.testing.expect(!saved.developer and !saved.ghost_menu);
    const session = saved.forLaunch(true);
    const enable: Change = .{ .developer = true };
    var live = enable.resolve(session);
    try std.testing.expect(live.developer and !live.trace_shiori and live.music);
    saved.update(session, live);
    live.trace_shiori = true;
    saved.update(session, live);
    try saved.save(io, a, base);
    const reopened = try load(io, a, base);
    try std.testing.expect(reopened.developer and !reopened.trace_shiori);
    try std.testing.expect(!reopened.video and !reopened.music and !reopened.ghost_menu);
    try std.testing.expectEqualStrings("ja", reopened.language.slice());
    try std.testing.expect(!(try load(io, a, other)).developer);

    const disable: Change = .{ .developer = false };
    const off = disable.resolve(live);
    try std.testing.expect(!off.developer and !off.trace_shiori and off.music);
    saved.update(live, off);
    try saved.save(io, a, base);
    try std.testing.expect(!(try load(io, a, base)).developer);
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
    inline for (comptime std.meta.fieldNames(Stored)) |field| {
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
    // Only a missing file or a valid legacy profile can imply default permissions.
    if (stat.kind != .file or stat.size > 4096) return invalid;
    const file = try dir.openFile(io, filename, .{ .follow_symlinks = false });
    defer file.close(io);
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var info: linux.Statx = undefined;
        const result = linux.statx(file.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &info);
        if (linux.errno(result) != .SUCCESS or !info.mask.UID or !info.mask.MODE or
            info.uid != linux.geteuid() or info.mode & 0o022 != 0) return invalid;
    }
    var buffer: [4096]u8 = undefined;
    const len = try file.readPositionalAll(io, &buffer, 0);
    const parsed = std.json.parseFromSlice(Stored, a, buffer[0..len], .{}) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return invalid,
    };
    defer parsed.deinit();
    const record = parsed.value;
    var result: Settings = .{
        .permission_mode = std.meta.stringToEnum(Mode, record.permission_mode) orelse return invalid,
        .program_mode = record.program_mode,
        .language = lang.Code.parse(record.language) orelse .{},
        .display_revision = record.display_revision,
    };
    inline for (comptime std.meta.fieldNames(Stored)) |field| {
        if (@FieldType(Settings, field) == bool) @field(result, field) = @field(record, field);
        if (@FieldType(Settings, field) == Fallback) {
            const token = @field(record, field);
            if (token == .string) @field(result, field) = Fallback.parse(token.string) orelse .automatic;
        }
    }
    inline for (std.enums.values(Numeric)) |key| {
        const bounds = range(key);
        const token = @field(record, @tagName(key));
        if (token == .integer and token.integer >= bounds.min and token.integer <= bounds.max)
            @field(result, @tagName(key)) = @intCast(token.integer);
    }
    return result;
}

pub fn save(self: Settings, io: Io, a: Allocator, base: []const u8) !void {
    const dir = try Io.Dir.openDirAbsolute(io, base, .{});
    defer dir.close(io);
    var data = Stored{};
    inline for (comptime std.meta.fieldNames(Stored)) |field| {
        @field(data, field) = switch (@FieldType(Settings, field)) {
            lang.Code => self.language.slice(),
            Mode => @tagName(self.permission_mode),
            bool, ProgramMode, DisplayRevision => @field(self, field),
            Fallback => .{ .string = @field(self, field).label() },
            u16 => .{ .integer = @field(self, field) },
            else => unreachable,
        };
    }
    const json = try std.json.Stringify.valueAlloc(a, data, .{});
    defer a.free(json);
    var file = try dir.createFileAtomic(io, filename, .{ .replace = true, .permissions = permissions });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, json);
    try file.file.writeStreamingAll(io, "\n");
    try file.replace(io);
}
