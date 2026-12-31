//! Linux DLL launcher policy. Discovery is read-only. Only the selected Wine
//! process may initialize a prefix; never change the supervisor's environment.
const std = @import("std");
const lang = @import("i18n.zig");
const library = @import("library.zig");
const personal = @import("settings/personal.zig");
const prefixes = @import("wine/prefix.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Env = std.process.Environ.Map;
const path = std.fs.path;
const testing = std.testing;

// Diagnostics and late-bound plugins may run outside a desktop session.
// Capture only inputs to the profile and prefix locators, never change environ.
pub fn environment(a: Allocator) !Env {
    var env = Env.init(a);
    errdefer env.deinit();
    inline for (.{ "HOME", "XDG_DATA_HOME", "XDG_CONFIG_HOME", "YASSP_HOME", "WINEPREFIX" }) |key| {
        if (std.c.getenv(key)) |value| try env.put(key, std.mem.span(value));
    }
    return env;
}

pub fn inventory(io: Io, a: Allocator, exe: Bytes, env: *const Env) ![]const Bytes {
    return prefixes.discover(io, a, try library.dataLocation(io, a, exe, env), env);
}

// Wine can initialize an explicitly requested new or empty directory. Do
// not attempt to repair or repurpose a partially configured environment.
fn destination(io: Io, dir: Bytes, explicit: bool) !Bytes {
    if (!path.isAbsolute(dir) or !std.unicode.utf8ValidateSlice(dir) or
        std.mem.findAny(u8, dir, "\x00\r\n\x1b") != null) return error.InvalidWinePrefix;
    const existing = Io.Dir.openDirAbsolute(io, dir, .{ .iterate = true, .follow_symlinks = explicit }) catch |err| switch (err) {
        error.FileNotFound => return dir,
        error.NotDir, error.SymLinkLoop => return error.InvalidWinePrefix,
        else => return err,
    };
    defer existing.close(io);
    var entries = existing.iterate();
    if (try entries.next(io) == null or try prefixes.usable(io, dir)) return dir;
    return error.InvalidWinePrefix;
}

fn dedicated(io: Io, a: Allocator, dir: Bytes, base: Bytes, env: *const Env) !bool {
    const name = path.basename(dir);
    const home = env.get("HOME") orelse "";
    const xdg = env.get("XDG_DATA_HOME") orelse "";
    const parent = if (std.mem.eql(u8, name, "wineprefix"))
        base
    else if (std.mem.eql(u8, name, ".wine-yassp") and path.isAbsolute(home))
        home
    else if (std.mem.eql(u8, name, "yassp")) blk: {
        if (path.isAbsolute(xdg)) break :blk try path.join(a, &.{ xdg, "wineprefixes" });
        if (!path.isAbsolute(home)) return false;
        break :blk try path.join(a, &.{ home, ".local/share/wineprefixes" });
    } else return false;
    // Resolve the owning directory, not the prefix itself: a redirected
    // prefix must not confer permission to modify a different environment.
    const owner = Io.Dir.realPathFileAbsoluteAlloc(io, parent, a) catch |err| switch (err) {
        error.FileNotFound, error.NotDir, error.AccessDenied, error.PermissionDenied => return false,
        else => return err,
    };
    return std.mem.eql(u8, path.dirname(dir) orelse return false, owner);
}

pub const Target = struct { base: Bytes, root: Bytes, name: Bytes = "" };

/// A path chosen in the GUI must be an existing usable prefix. Only the
/// explicit environment override and our dedicated default can create one.
pub fn canonical(io: Io, a: Allocator, path_name: Bytes) !Bytes {
    if (!try prefixes.usable(io, path_name)) return error.InvalidWinePrefix;
    return Io.Dir.realPathFileAbsoluteAlloc(io, path_name, a);
}

/// Capture the choice for a native Ghost without searching or initializing
/// Wine. A PE plugin or HEADLINE sensor can require it much later.
pub fn deferred(io: Io, a: Allocator, ghost: Target, env: *const Env) !?Bytes {
    if (env.get("WINEPREFIX")) |explicit| if (explicit.len != 0) return explicit;
    const saved = (try personal.prefixFor(io, a, ghost.base, ghost.root)).effective();
    return if (saved.len != 0) saved else null;
}

pub fn forModule(io: Io, a: Allocator, base: Bytes, saved: ?Bytes, env: *const Env) !Bytes {
    const explicit: Bytes = env.get("WINEPREFIX") orelse "";
    if (explicit.len != 0) return destination(io, explicit, true);
    const dir = saved orelse return select(io, a, .{ .profile = base }, env, false);
    if (!try prefixes.savedUsable(io, dir)) return error.StoredWinePrefixMissing;
    return dir;
}

/// Resolve each Ghost independently. Never infer permission for a different
/// prefix after a selected one disappears, even if just one candidate remains.
pub fn select(io: Io, a: Allocator, origin: union(enum) { executable: Bytes, profile: Bytes, ghost: Target }, env: *const Env, interactive: bool) !Bytes {
    if (env.get("WINEPREFIX")) |explicit| {
        if (explicit.len != 0) return destination(io, explicit, true);
    }
    const base = switch (origin) {
        .executable => |exe| try library.dataLocation(io, a, exe, env),
        .profile => |root| root,
        .ghost => |ghost| ghost.base,
    };
    const saved = if (origin == .ghost) try personal.prefixFor(io, a, base, origin.ghost.root) else personal.Prefix{};
    const preferred = saved.effective();
    const missing = preferred.len != 0;
    if (missing) {
        if (try prefixes.savedUsable(io, preferred)) return preferred;
        if (!interactive) return error.StoredWinePrefixMissing;
    }
    const paths = try prefixes.discover(io, a, base, env);
    if (paths.len == 0) {
        if (missing) return error.StoredWinePrefixMissing;
        const dir = try path.join(a, &.{ base, "wineprefix" });
        const parent = try Io.Dir.cwd().createDirPathOpen(io, base, .{});
        parent.close(io);
        return destination(io, dir, false);
    }
    if (!missing and paths.len == 1 and try dedicated(io, a, paths[0], base, env)) return paths[0];
    if (interactive and origin == .ghost) {
        const ghost = origin.ghost;
        const choice = @import("wine/picker.zig").choose(a, paths, ghost.name, missing) catch |err| switch (err) {
            error.DialogUnavailable => return requireChoice(paths),
            else => return err,
        } orelse return error.WinePrefixCancelled;
        const selected = try canonical(io, a, paths[choice.index]);
        if (choice.global)
            try personal.chooseGlobal(io, a, base, ghost.root, selected)
        else
            try personal.configure(io, a, base, ghost.root, null, selected);
        return selected;
    }
    return requireChoice(paths);
}

fn requireChoice(paths: []const Bytes) error{WinePrefixRequired} {
    std.debug.print("{s}\n", .{lang.text(.wine_required)});
    for (paths) |dir| std.debug.print("  {s}\n", .{dir});
    return error.WinePrefixRequired;
}

test "Wine resolution honors explicit selection over multiple candidates, never falls back on a bad override" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = Env.init(a);
    try env.put("HOME", root);
    try env.put("YASSP_HOME", root);
    const one = try path.join(a, &.{ root, "wineprefix" });
    const two = try path.join(a, &.{ root, ".wine" });
    for ([_]Bytes{ one, two }) |dir| {
        try tmp.dir.createDirPath(io, try path.join(a, &.{ dir, "drive_c/windows" }));
        try tmp.dir.createDirPath(io, try path.join(a, &.{ dir, "dosdevices" }));
        try tmp.dir.symLink(io, "/", try path.join(a, &.{ dir, "dosdevices/z:" }), .{ .is_directory = true });
        for ([_]Bytes{ "system.reg", "user.reg" }) |file| {
            try tmp.dir.writeFile(io, .{ .sub_path = try path.join(a, &.{ dir, file }), .data = "WINE REGISTRY Version 2\n" });
        }
    }
    try testing.expectError(error.WinePrefixRequired, select(io, a, .{ .executable = "/opt/yassp" }, &env, false));
    const ghost = Target{ .base = root, .root = try path.join(a, &.{ root, "ghost", "first" }) };
    const other = Target{ .base = root, .root = try path.join(a, &.{ root, "ghost", "second" }) };
    try personal.configure(io, a, root, "", null, two);
    try personal.configure(io, a, root, ghost.root, null, one);
    try testing.expectEqualStrings(one, try select(io, a, .{ .ghost = ghost }, &env, false));
    try testing.expectEqualStrings(two, try select(io, a, .{ .ghost = other }, &env, false));
    const launch = try deferred(io, a, ghost, &env);
    try personal.configure(io, a, root, ghost.root, null, two);
    try testing.expectEqualStrings(one, try forModule(io, a, root, launch, &env));
    try personal.configure(io, a, root, ghost.root, null, one);
    try tmp.dir.rename("wineprefix", tmp.dir, "old", io);
    try tmp.dir.symLink(io, ".wine", "wineprefix", .{ .is_directory = true });
    try testing.expectError(error.StoredWinePrefixMissing, select(io, a, .{ .ghost = ghost }, &env, false));
    try testing.expectError(error.StoredWinePrefixMissing, forModule(io, a, root, launch, &env));
    try tmp.dir.deleteFile(io, "wineprefix");
    try tmp.dir.rename("old", tmp.dir, "wineprefix", io);
    try env.put("WINEPREFIX", two);
    try testing.expectEqualStrings(two, try select(io, a, .{ .ghost = ghost }, &env, false));
    try testing.expectEqualStrings(two, (try deferred(io, a, ghost, &env)).?);
    try testing.expectEqualStrings(one, (try personal.prefixFor(io, a, root, ghost.root)).individual);
    try env.put("WINEPREFIX", "relative");
    try testing.expectError(error.InvalidWinePrefix, select(io, a, .{ .executable = "/opt/yassp" }, &env, false));
    try tmp.dir.deleteFile(io, ".wine/dosdevices/z:");
    try env.put("WINEPREFIX", two);
    try testing.expectError(error.InvalidWinePrefix, select(io, a, .{ .executable = "/opt/yassp" }, &env, false));
    try env.put("WINEPREFIX", "");
    try testing.expectError(error.StoredWinePrefixMissing, select(io, a, .{ .ghost = other }, &env, false));
    try testing.expectEqualStrings(one, try select(io, a, .{ .ghost = ghost }, &env, false));
    try personal.configure(io, a, root, "", null, "");
    try testing.expectEqualStrings(one, try select(io, a, .{ .ghost = other }, &env, false));
}

test "dedicated Wine locations resolve profile aliases and absolute XDG without HOME, but not redirected entries" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = Env.init(a);
    try env.put("XDG_DATA_HOME", root);
    try tmp.dir.createDirPath(io, "wineprefixes/yassp");
    try tmp.dir.createDirPath(io, "original/wineprefix");
    try tmp.dir.symLink(io, "original", "profile", .{ .is_directory = true });
    const alias = try path.join(a, &.{ root, "profile" });
    try testing.expect(try dedicated(io, a, try tmp.dir.realPathFileAlloc(io, "original/wineprefix", a), alias, &env));
    try testing.expect(try dedicated(io, a, try tmp.dir.realPathFileAlloc(io, "wineprefixes/yassp", a), alias, &env));
    try tmp.dir.createDirPath(io, "foreign");
    try tmp.dir.symLink(io, "foreign", "wineprefix", .{ .is_directory = true });
    try env.put("YASSP_HOME", root);
    try testing.expectError(error.InvalidWinePrefix, select(io, a, .{ .executable = "/opt/yassp" }, &env, false));
    try env.put("WINEPREFIX", try path.join(a, &.{ root, "wineprefix" }));
    try testing.expectEqualStrings(env.get("WINEPREFIX").?, try select(io, a, .{ .executable = "/opt/yassp" }, &env, false));
}

test "a clean Wine search never creates ~/.wine, never initializes an unrelated existing directory" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = Env.init(a);
    try env.put("HOME", root);
    const base = try path.join(a, &.{ root, "new home" });
    try env.put("YASSP_HOME", base);
    const exe = try path.join(a, &.{ root, "yassp" });
    try testing.expectEqual(0, (try inventory(io, a, exe, &env)).len);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "new home", .{}));
    const chosen = try path.join(a, &.{ root, "explicit" });
    try testing.expectEqualStrings(try path.join(a, &.{ chosen, "wineprefix" }), try select(io, a, .{ .profile = chosen }, &env, false));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "new home", .{}));
    try testing.expectEqualStrings(try path.join(a, &.{ base, "wineprefix" }), try select(io, a, .{ .executable = exe }, &env, false));
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, ".wine", .{}));
    try tmp.dir.createDirPath(io, "new home/wineprefix");
    try tmp.dir.writeFile(io, .{ .sub_path = "new home/wineprefix/other", .data = "unrelated" });
    try testing.expectError(error.InvalidWinePrefix, select(io, a, .{ .executable = exe }, &env, false));
}
