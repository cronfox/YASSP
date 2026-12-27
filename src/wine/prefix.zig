const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ.Map;
const testing = std.testing;

/// A missing, inaccessible or malformed entry doesn't invalidate its siblings.
/// Propagate cancellation, resource exhaustion and unexpected I/O errors.
fn unavailable(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound, error.AccessDenied, error.PermissionDenied, error.NotDir, error.IsDir, error.SymLinkLoop, error.NameTooLong, error.BadPathName, error.NoDevice => true,
        else => false,
    };
}

fn absolute(value: ?Bytes) ?Bytes {
    const path = value orelse return null;
    if (!Dir.path.isAbsolute(path) or std.mem.findScalar(u8, path, 0) != null) return null;
    return path;
}

// The picker receives JSON, and the terminal prints one unescaped path per line.
fn printable(path: Bytes) bool {
    const view = std.unicode.Utf8View.init(path) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return false;
    }
    return true;
}

/// Check and canonicalize the same open directory, including when an inventory
/// entry is an alias. Z: must expose host absolute paths for the DLL wrapper.
fn inspect(io: Io, parent: Dir, name: Bytes, buf: []u8) !?Bytes {
    const dir = try parent.openDir(io, name, .{});
    defer dir.close(io);
    var pending = false;
    for ([_]Bytes{ "system.reg", "user.reg" }) |reg| {
        const stat = dir.statFile(io, reg, .{ .follow_symlinks = false }) catch |err| switch (err) {
            error.FileNotFound => {
                pending = true;
                continue;
            },
            else => return err,
        };
        if (stat.kind != .file) return null;
        try dir.access(io, reg, .{ .read = true });
    }
    // On first boot the registry can still be in wineserver's memory when
    // the next module starts. Require Wine's installed runtime in that case.
    if (pending) {
        for ([_]Bytes{ ".update-timestamp", "drive_c/windows/system32/ntdll.dll" }) |file| {
            if ((try dir.statFile(io, file, .{ .follow_symlinks = false })).kind != .file) return null;
            try dir.access(io, file, .{ .read = true });
        }
    }
    if ((try dir.statFile(io, "drive_c/windows", .{})).kind != .directory) return null;
    const z = try dir.openDir(io, "dosdevices/z:", .{});
    defer z.close(io);
    if (!std.mem.eql(u8, buf[0..try z.realPath(io, buf)], "/")) return null;
    const path = buf[0..try dir.realPath(io, buf)];
    return if (printable(path)) path else null;
}

fn candidate(io: Io, parent: Dir, name: Bytes, buf: []u8) !?Bytes {
    if (!printable(name)) return null;
    return inspect(io, parent, name, buf) catch |err| if (unavailable(err)) null else err;
}

pub fn usable(io: Io, dir: Bytes) !bool {
    var buf: [Dir.max_path_bytes]u8 = undefined;
    return try candidate(io, .cwd(), absolute(dir) orelse return false, &buf) != null;
}

/// An alias may be explicitly selected, but a previously canonical path
/// pointing somewhere else is no longer the environment the user chose.
pub fn savedUsable(io: Io, dir: Bytes) !bool {
    var buf: [Dir.max_path_bytes]u8 = undefined;
    const real = try candidate(io, .cwd(), absolute(dir) orelse return false, &buf) orelse return false;
    return std.mem.eql(u8, dir, real);
}

/// Only Lutris' ordinary block-style game mapping is supported. Do not treat
/// a nested prefix, another runner's option or a duplicate key as game.prefix.
fn gamePrefix(text: Bytes) ?Bytes {
    var game = false;
    var seen_game = false;
    var indent: ?usize = null;
    var prefix: ?Bytes = null;
    var after_prefix = false;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |raw| {
        const line = std.mem.trimStart(u8, raw, " ");
        if (line.len == 0 or line[0] == '#' or line[0] == '\r') continue;
        const depth = raw.len - line.len;
        // A further indented line continues a plain YAML scalar. Never
        // substitute the first line alone for the configured directory.
        if (after_prefix and depth > indent.?) return null;
        after_prefix = false;
        if (depth == 0) {
            game = std.mem.startsWith(u8, line, "game:") and commentOrEnd(line["game:".len..]);
            if (game and seen_game) return null;
            seen_game = seen_game or game;
        } else if (game) {
            if (indent == null) indent = depth;
            if (depth < indent.?) return null;
            if (depth > indent.? or !std.mem.startsWith(u8, line, "prefix:")) continue;
            const tail = line["prefix:".len..];
            if (prefix != null or tail.len == 0 or !std.ascii.isWhitespace(tail[0])) return null;
            prefix = literal(std.mem.trim(u8, tail, " \t\r")) orelse return null;
            after_prefix = true;
        }
    }
    return prefix;
}

fn commentOrEnd(tail: Bytes) bool {
    const rest = std.mem.trimStart(u8, tail, " \t\r");
    return rest.len == 0 or (rest.len < tail.len and rest[0] == '#');
}

fn literal(value: Bytes) ?Bytes {
    if (value.len == 0) return null;
    var path = value;
    if (value[0] == '\'' or value[0] == '"') {
        const end = std.mem.findScalarPos(u8, value, 1, value[0]) orelse return null;
        if (!commentOrEnd(value[end + 1 ..])) return null;
        path = value[1..end];
    } else {
        for (value, 0..) |ch, i| {
            if (ch == '#' and i != 0 and std.ascii.isWhitespace(value[i - 1])) {
                path = std.mem.trimEnd(u8, value[0..i], " \t");
                break;
            }
        }
    }
    const body = if (std.mem.startsWith(u8, path, "$HOME/")) path["$HOME".len..] else path;
    if (!Dir.path.isAbsolute(body) and !std.mem.startsWith(u8, body, "~/")) return null;
    for (body) |ch| if (ch < ' ' or ch == 127 or ch == '$' or ch == '`' or ch == '\\') return null;
    return path;
}

const Layout = enum { prefixes, games, lutris };

const Inventory = struct {
    io: Io,
    arena: Allocator,
    home: ?Bytes,
    paths: std.array_hash_map.String(void) = .empty,
    config: std.ArrayList(u8) = .empty,

    fn add(self: *Inventory, parent: Dir, name: Bytes) !void {
        var buf: [Dir.max_path_bytes]u8 = undefined;
        const path = try candidate(self.io, parent, name, &buf) orelse return;
        const entry = try self.paths.getOrPut(self.arena, path);
        if (!entry.found_existing) entry.key_ptr.* = try self.arena.dupe(u8, path);
    }

    fn lutris(self: *Inventory, parent: Dir, name: Bytes) !void {
        if (!std.mem.endsWith(u8, name, ".yml") and !std.mem.endsWith(u8, name, ".yaml")) return;
        // Pin the inode before opening for read; never block on a FIFO or
        // follow a config symlink even if the entry changes during discovery.
        const io = self.io;
        const ref = try parent.openFile(io, name, .{ .path_only = true, .follow_symlinks = false });
        defer ref.close(io);
        const stat = try ref.stat(io);
        if (stat.kind != .file or stat.size == 0 or stat.size > 64 * 1024) return;
        var fd_path: [48]u8 = undefined;
        const pinned = std.fmt.bufPrint(&fd_path, "/proc/self/fd/{d}", .{ref.handle}) catch unreachable;
        const file = try Dir.openFileAbsolute(io, pinned, .{});
        defer file.close(io);
        try self.config.resize(self.arena, @intCast(stat.size + 1));
        const n = try file.readPositionalAll(io, self.config.items, 0);
        if (n != stat.size) return;
        const path = gamePrefix(self.config.items[0..n]) orelse return;
        if (Dir.path.isAbsolute(path)) return self.add(.cwd(), path);
        const home = self.home orelse return;
        const suffix = path[std.mem.findScalar(u8, path, '/').?..];
        var buf: [Dir.max_path_bytes]u8 = undefined;
        const full = std.fmt.bufPrint(&buf, "{s}{s}", .{ home, suffix }) catch return;
        try self.add(.cwd(), full);
    }

    fn scan(self: *Inventory, root: Bytes, sub: Bytes, layout: Layout) !void {
        var buf: [Dir.max_path_bytes]u8 = undefined;
        const path = std.fmt.bufPrint(&buf, "{s}/{s}", .{ root, sub }) catch return;
        const dir = Dir.openDirAbsolute(self.io, path, .{ .iterate = true }) catch |err| {
            if (unavailable(err)) return;
            return err;
        };
        defer dir.close(self.io);
        var it = dir.iterate();
        var count: usize = 0;
        while (it.next(self.io) catch |err| {
            if (unavailable(err)) return;
            return err;
        }) |entry| {
            // Never return a truncated inventory as a unique choice.
            if (count == 16384) return error.WineInventoryTooLarge;
            count += 1;
            if (layout == .lutris) {
                if (entry.kind == .file or entry.kind == .unknown) {
                    self.lutris(dir, entry.name) catch |err| {
                        if (!unavailable(err)) return err;
                    };
                }
                continue;
            }
            if (entry.kind != .directory and entry.kind != .sym_link and entry.kind != .unknown) continue;
            try self.add(dir, entry.name);
            if (layout == .games) {
                const nested = std.fmt.bufPrint(&buf, "{s}/prefix", .{entry.name}) catch continue;
                try self.add(dir, nested);
            }
        }
    }
};

fn xdg(a: Allocator, override: ?Bytes, home: ?Bytes, fallback: Bytes) !?Bytes {
    if (absolute(override)) |root| return root;
    return try Dir.path.join(a, &.{ home orelse return null, fallback });
}

/// Read-only, one level per known layout. The caller owns the arena and
/// handles WINEPREFIX precedence, selection and creation separately.
pub fn discover(io: Io, a: Allocator, base: Bytes, env: *const Environ) ![]const Bytes {
    const home = absolute(env.get("HOME"));
    var inventory: Inventory = .{ .io = io, .arena = a, .home = home };
    if (absolute(env.get("WINEPREFIX"))) |explicit| try inventory.add(.cwd(), explicit);
    try inventory.add(.cwd(), try Dir.path.join(a, &.{ base, "wineprefix" }));
    if (try xdg(a, env.get("XDG_DATA_HOME"), home, ".local/share")) |data| {
        try inventory.scan(data, "wineprefixes", .prefixes);
        try inventory.scan(data, "bottles/bottles", .prefixes);
        try inventory.scan(data, "lutris/games", .lutris);
    }
    if (try xdg(a, env.get("XDG_CONFIG_HOME"), home, ".config")) |config|
        try inventory.scan(config, "lutris/games", .lutris);
    if (home) |root| {
        for ([_]Bytes{ ".wine-yassp", ".wine" }) |name|
            try inventory.add(.cwd(), try Dir.path.join(a, &.{ root, name }));
        try inventory.scan(root, "Games", .games);
        try inventory.scan(root, ".var/app/com.usebottles.bottles/data/bottles/bottles", .prefixes);
        try inventory.scan(root, ".var/app/net.lutris.Lutris/config/lutris/games", .lutris);
        try inventory.scan(root, ".var/app/net.lutris.Lutris/data/lutris/games", .lutris);
    }
    const paths = inventory.paths.keys();
    std.mem.sortUnstable(Bytes, paths, {}, struct {
        fn before(_: void, lhs: Bytes, rhs: Bytes) bool {
            return std.mem.lessThan(u8, lhs, rhs);
        }
    }.before);
    return paths;
}

fn fixturePrefix(root: Dir, path: Bytes) !void {
    const io = testing.io;
    const dir = try root.createDirPathOpen(io, path, .{});
    defer dir.close(io);
    try dir.createDirPath(io, "drive_c/windows");
    try dir.createDirPath(io, "dosdevices");
    try dir.symLink(io, "/", "dosdevices/z:", .{});
    for ([_]Bytes{ "user.reg", "system.reg" }) |file|
        try dir.writeFile(io, .{ .sub_path = file, .data = "WINE REGISTRY Version 2\n" });
}

fn fixtureConfig(root: Dir, folder: Bytes, name: Bytes, contents: Bytes) !void {
    const dir = try root.createDirPathOpen(testing.io, folder, .{});
    defer dir.close(testing.io);
    try dir.writeFile(testing.io, .{ .sub_path = name, .data = contents });
}

fn expectInventory(a: Allocator, home: Bytes, base: Bytes, env: *const Environ, expected: []const Bytes) !void {
    const got = try discover(testing.io, a, base, env);
    try testing.expectEqual(expected.len, got.len);
    for (expected, got) |suffix, path| {
        try testing.expectEqualStrings(try Dir.path.join(a, &.{ home, suffix }), path);
    }
}

test "usable requires regular registries, Windows directory and a real mapping to root" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixturePrefix(tmp.dir, "wine");
    const path = try tmp.dir.realPathFileAlloc(io, "wine", testing.allocator);
    defer testing.allocator.free(path);
    try testing.expect(try usable(io, path));
    try tmp.dir.deleteFile(io, "wine/dosdevices/z:");
    try testing.expect(!try usable(io, path));
    try tmp.dir.symLink(io, "..", "wine/dosdevices/z:", .{});
    try testing.expect(!try usable(io, path));
    try tmp.dir.deleteFile(io, "wine/dosdevices/z:");
    try tmp.dir.symLink(io, "/.", "wine/dosdevices/z:", .{});
    try testing.expect(try usable(io, path));
    try tmp.dir.deleteDir(io, "wine/drive_c/windows");
    try tmp.dir.writeFile(io, .{ .sub_path = "wine/drive_c/windows", .data = "" });
    try testing.expect(!try usable(io, path));
    try tmp.dir.deleteFile(io, "wine/drive_c/windows");
    try tmp.dir.createDirPath(io, "wine/drive_c/windows");
    try tmp.dir.deleteFile(io, "wine/user.reg");
    try testing.expect(!try usable(io, path));
    try tmp.dir.createDirPath(io, "wine/user.reg");
    try testing.expect(!try usable(io, path));
}

test "a freshly booted Wine prefix is reusable before wineserver flushes its registries" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try fixturePrefix(tmp.dir, "new");
    const path = try tmp.dir.realPathFileAlloc(io, "new", testing.allocator);
    defer testing.allocator.free(path);
    try tmp.dir.deleteFile(io, "new/system.reg");
    try tmp.dir.deleteFile(io, "new/user.reg");
    try tmp.dir.writeFile(io, .{ .sub_path = "new/.update-timestamp", .data = "123456789\n" });
    try testing.expect(!try usable(io, path));
    try tmp.dir.createDirPath(io, "new/drive_c/windows/system32");
    try tmp.dir.writeFile(io, .{ .sub_path = "new/drive_c/windows/system32/ntdll.dll", .data = "MZ" });
    try testing.expect(try usable(io, path));
    try tmp.dir.symLink(io, "other", "new/user.reg", .{});
    try testing.expect(!try usable(io, path));
}

test "inventory canonicalizes aliases, ignores broken and incomplete entries and stays within known layouts" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = Environ.init(a);
    try env.put("HOME", home);
    try env.put("XDG_DATA_HOME", "relative");
    try env.put("XDG_CONFIG_HOME", "");
    const expected = [_]Bytes{
        ".local/share/bottles/bottles/Game",
        ".local/share/wineprefixes/beta",
        ".var/app/com.usebottles.bottles/data/bottles/bottles/First",
        ".wine",
        ".wine-yassp",
        "Games/A",
        "Games/B/prefix",
        "data/wineprefix",
        "explicit",
        "outside",
    };
    for (expected) |path| try fixturePrefix(tmp.dir, path);
    try fixtureConfig(tmp.dir, ".config/lutris/games", "game.yml", "game:\n  prefix: ~/outside\n");
    try fixturePrefix(tmp.dir, "Games/too/deep/prefix");
    try fixturePrefix(tmp.dir, "unrelated");
    try env.put("WINEPREFIX", try Dir.path.join(a, &.{ home, "explicit" }));
    try fixturePrefix(tmp.dir, "Games/partial");
    try tmp.dir.deleteFile(io, "Games/partial/system.reg");
    try tmp.dir.symLink(io, "../.wine", "Games/alias", .{});
    try tmp.dir.symLink(io, "missing", "Games/broken", .{});
    try tmp.dir.symLink(io, "loop", "Games/loop", .{});
    try expectInventory(a, home, try Dir.path.join(a, &.{ home, "data" }), &env, &expected);
}

test "Lutris native and Flatpak references honor XDG overrides and only literal direct game prefixes" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    const base = try Dir.path.join(a, &.{ home, "missing" });
    var env = Environ.init(a);
    try env.put("HOME", home);
    try env.put("XDG_DATA_HOME", try Dir.path.join(a, &.{ home, "data" }));
    try env.put("XDG_CONFIG_HOME", try Dir.path.join(a, &.{ home, "cfg" }));
    const expected = [_]Bytes{ "Custom #1", "Disk 2", "data/bottles/bottles/A", "data/wineprefixes/Z", "other", "second" };
    for (expected) |path| try fixturePrefix(tmp.dir, path);
    try fixturePrefix(tmp.dir, ".local/share/wineprefixes/old");
    try fixturePrefix(tmp.dir, "ignored");
    const cfg = "cfg/lutris/games";
    const flat = ".var/app/net.lutris.Lutris/";
    try fixtureConfig(tmp.dir, cfg, "one.yml", "game: # launcher\r\n  exe: file.exe\r\n  prefix: '$HOME/Custom #1' # local\r\nwine:\n  prefix: ~/ignored\n");
    try fixtureConfig(tmp.dir, "data/lutris/games", "two.yaml", try std.fmt.allocPrint(a, "game:\n    prefix: \"{s}/Disk 2\"", .{home}));
    try fixtureConfig(tmp.dir, flat ++ "config/lutris/games", "three.yml", "game:\n  prefix: ~/other # local\n");
    try fixtureConfig(tmp.dir, flat ++ "data/lutris/games", "four.yml", "system:\n  prefix: ~/ignored\ngame:\n  prefix: $HOME/second\n");
    try fixtureConfig(tmp.dir, cfg, "wrong.yml", "game:\n  options:\n    prefix: ~/ignored\n");
    try fixtureConfig(tmp.dir, cfg, "bad.yml", "game:\n  prefix: ~/ignored\x00suffix\n");
    try fixtureConfig(tmp.dir, cfg, "other.txt", "game:\n  prefix: ~/ignored\n");
    try fixtureConfig(tmp.dir, ".config/lutris/games", "old.yml", "game:\n  prefix: ~/ignored\n");
    try expectInventory(a, home, base, &env, &expected);
    try testing.expectError(error.FileNotFound, tmp.dir.statFile(io, "missing", .{}));
}

test "Lutris rejects ambiguous paths, substitutions, and multi-line scalars" {
    for ([_]Bytes{
        "game:\n  prefix: ~/one\n  prefix: ~/two",
        "game:\n  prefix: ~/one\ngame:\n  prefix: ~/two",
        "game:\n  prefix: ~/part\n    two",
        "game:\n  prefix: !custom /not-literal",
        "game:\n  prefix: 'relative'",
        "game:\n  prefix: \"$OTHER/name\"",
        "game:\n  prefix: ~/$(command)",
        "game:\n  prefix: /tmp/`command`",
        "game:\n  prefix: \"$HOME/bad\"tail",
    }) |text| try testing.expectEqual(null, gamePrefix(text));
}

test "without HOME, absolute XDG roots and base still work, but home substitutions do not" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = Environ.init(a);
    try env.put("XDG_DATA_HOME", root);
    const expected = [_]Bytes{ "linked", "wineprefix" };
    for (expected) |path| try fixturePrefix(tmp.dir, path);
    try tmp.dir.createDirPath(io, "wineprefixes");
    try tmp.dir.symLink(io, "../linked", "wineprefixes/alias", .{});
    try fixtureConfig(tmp.dir, "lutris/games", "one.yml", "game:\n  prefix: ~/path\n");
    try expectInventory(a, root, root, &env, &expected);
}

test "inventory and usable reject unprintable or non-UTF-8 paths, even behind valid aliases" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    var env = Environ.init(a);
    try env.put("HOME", home);
    try env.put("WINEPREFIX", try Dir.path.join(a, &.{ home, "incomplete" }));
    try tmp.dir.createDirPath(io, "incomplete");
    try fixturePrefix(tmp.dir, "Games/日本語");
    for ([_]Bytes{ "Games/a\nb", "Games/a\x1bb", "Games/a\x7fb", "Games/a\u{9b}b", "Games/a\xffb", "hidden\xfe" }) |name|
        try fixturePrefix(tmp.dir, name);
    try tmp.dir.symLink(io, "hidden\xfe", ".wine", .{});
    try expectInventory(a, home, home, &env, &.{"Games/日本語"});
    for ([_]Bytes{ "Games/a\nb", "Games/a\xffb", ".wine" }) |name|
        try testing.expect(!try usable(io, try Dir.path.join(a, &.{ home, name })));
}
