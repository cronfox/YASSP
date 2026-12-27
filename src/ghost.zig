const std = @import("std");
const builtin = @import("builtin");
const charset = @import("charset.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const path = std.fs.path;
const testing = std.testing;
const eql = std.ascii.eqlIgnoreCase;
const fold = @import("filename.zig").fold;
const Transport = enum { dll, shiolink, shiori_exe };

pub const Ghost = struct {
    root: Bytes,
    master: Bytes = "",
    transport: Transport = .dll,
    argv: []const Bytes = &.{},
    name: Bytes,
    package_uuid: ?[24]u8 = null,
    sakura: Bytes,
    selfname2: Bytes = "",
    kero: Bytes,
    dll: Bytes,
    shell: Bytes,
    shell_name: Bytes = "default",
    default_surface: u32,
    partner_surface: ?u32 = null,
    preferred_balloon: ?Bytes = null,
    balloon_descriptor: Bytes = "",
    legacy: ?Bytes = null,
    no_move: bool = false,
    always_translate: bool = false,
    charset: Bytes,
    load_charset: Bytes = "UTF-8",
    // Ghost fallbacks only: renderWithOptions reads the current Shell on
    // every new picture, including when a replacement removes an override.
    alpha: ?Bytes,
    paint_black: ?bool = null,
};

// Keep only settings consumed here. Values borrow the decoded descriptor.
const Descriptor = struct {
    name: ?Bytes = null,
    metainfo: ?Bytes = null,
    githubrepo: ?Bytes = null,
    homeurl: ?Bytes = null,
    uuid_base: ?Bytes = null,
    @"sakura.name": ?Bytes = null,
    @"sakura.name2": ?Bytes = null,
    @"kero.name": ?Bytes = null,
    @"name.allowoverride": ?Bytes = null,
    @"seriko.defaultsurfacedirectoryname": ?Bytes = null,
    @"sakura.seriko.defaultsurface": ?Bytes = null,
    @"kero.seriko.defaultsurface": ?Bytes = null,
    balloon: ?Bytes = null,
    @"shiori.version": ?Bytes = null,
    @"disable.onmousemove": ?Bytes = null,
    @"don't need onmousemove": ?Bytes = null,
    @"sstp.alwaystranslate": ?Bytes = null,
    @"seriko.use_self_alpha": ?Bytes = null,
    @"seriko.paint_transparent_region_black": ?Bytes = null,
    shiori: ?Bytes = null,
    @"shiori.transport": ?Bytes = null,
    @"shiori.encoding": ?Bytes = null,
    filename: ?Bytes = null,
    dllname: ?Bytes = null,
    type: ?Bytes = null,

    fn transport(self: Descriptor) !Transport {
        const kind = self.@"shiori.transport" orelse return .dll;
        if (eql(kind, "dll")) return .dll;
        if (eql(kind, "shiolink")) return .shiolink;
        if (eql(kind, "shiori-exe")) return .shiori_exe;
        return error.UnknownShioriTransport;
    }

    fn paintBlack(self: Descriptor) ?bool {
        const value = self.@"seriko.paint_transparent_region_black" orelse return null;
        if (eql(value, "1") or eql(value, "true")) return true;
        if (eql(value, "0") or eql(value, "false")) return false;
        return null;
    }

    fn read(io: Io, arena: Allocator, dir: Bytes) !Descriptor {
        return parse(try readText(io, arena, dir));
    }

    fn readText(io: Io, arena: Allocator, dir: Bytes) !Bytes {
        const file = try child(io, arena, dir, "descript.txt", .file);
        const bytes = try Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(4 * 1024 * 1024));
        return charset.text(arena, bytes);
    }

    fn parse(text: Bytes) Descriptor {
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        var result: Descriptor = .{};
        while (lines.next()) |line| {
            const comma = std.mem.findScalar(u8, line, ',') orelse continue;
            const key = std.mem.trim(u8, line[0..comma], " \t");
            const value = std.mem.trim(u8, line[comma + 1 ..], " \t");
            if (value.len == 0) continue;
            inline for (comptime std.meta.fieldNames(Descriptor)) |field| {
                if (eql(key, field)) {
                    @field(result, field) = value;
                    break;
                }
            }
        }
        return result;
    }
};

// Only display names have literal escapes. Backslashes in module and shell
// paths remain separators and no SakuraScript or variable is evaluated.
pub fn displayName(arena: Allocator, value: Bytes) !Bytes {
    const first = std.mem.findScalar(u8, value, '\\') orelse return value;
    const result = try arena.alloc(u8, value.len);
    @memcpy(result[0..first], value[0..first]);
    var n = first;
    var i = first;
    while (i < value.len) : (i += 1) {
        if (value[i] == '\\' and i + 1 < value.len and
            (value[i + 1] == '\\' or value[i + 1] == '%')) i += 1;
        result[n] = value[i];
        n += 1;
    }
    return result[0..n];
}

fn absolute(io: Io, arena: Allocator, input: Bytes) !Bytes {
    if (input.len == 0 or std.mem.findScalar(u8, input, 0) != null) return error.UnsafePath;
    const native = if (path.sep != '\\' and std.mem.findScalar(u8, input, '\\') != null) blk: {
        const normalized = try arena.dupe(u8, input);
        std.mem.replaceScalar(u8, normalized, '\\', path.sep);
        break :blk normalized;
    } else input;
    return Io.Dir.cwd().realPathFileAlloc(io, native, arena);
}

// On case-sensitive filesystems an exact match wins. Only accept a unique
// Windows ordinal match otherwise, retaining its actual spelling and length.
fn foldedChild(io: Io, parent: Bytes, name: Bytes, out: *[Io.Dir.max_name_bytes]u8) !Bytes {
    var needle: [Io.Dir.max_name_bytes]u16 = undefined;
    const key = try fold(name, &needle);
    const dir = try Io.Dir.openDirAbsolute(io, parent, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var found: ?Bytes = null;
    while (try it.next(io)) |entry| {
        var buf: [Io.Dir.max_name_bytes]u16 = undefined;
        const candidate = fold(entry.name, &buf) catch continue;
        if (!std.mem.eql(u16, candidate, key)) continue;
        if (found != null) return error.AmbiguousPath;
        @memcpy(out[0..entry.name.len], entry.name);
        found = out[0..entry.name.len];
    }
    return found orelse error.FileNotFound;
}

// Only the user-supplied root is unrestricted. Check every component below
// it, including intermediate links and Windows drive/stream syntax on Unix.
pub fn child(io: Io, arena: Allocator, base: Bytes, relative: Bytes, expected: Io.File.Kind) !Bytes {
    if (relative.len == 0 or relative[0] == '/' or relative[0] == '\\' or
        std.mem.findAny(u8, relative, ":\x00") != null) return error.UnsafePath;
    if (relative.len > Io.Dir.max_path_bytes) return error.NameTooLong;
    var buf = try std.ArrayList(u8).initCapacity(arena, base.len + 1 + relative.len);
    buf.appendSliceAssumeCapacity(base);
    const options: Io.Dir.StatFileOptions = .{ .follow_symlinks = false };
    var parts = std.mem.tokenizeAny(u8, relative, "/\\");
    var kind: Io.File.Kind = .directory;
    while (parts.next()) |part| {
        if (std.mem.eql(u8, part, ".")) continue;
        if (part[part.len - 1] == '.' or part[part.len - 1] == ' ') return error.UnsafePath;
        if (kind != .directory) return error.NotDir;
        const parent_end = buf.items.len;
        if (!path.isSep(buf.items[parent_end - 1])) try buf.append(arena, path.sep);
        const start = buf.items.len;
        try buf.appendSlice(arena, part);
        const stat = Io.Dir.cwd().statFile(io, buf.items, options) catch |err| blk: {
            if (builtin.os.tag == .windows or err != error.FileNotFound) return err;
            var actual: [Io.Dir.max_name_bytes]u8 = undefined;
            const match = try foldedChild(io, buf.items[0..parent_end], part, &actual);
            buf.shrinkRetainingCapacity(start);
            try buf.appendSlice(arena, match);
            break :blk try Io.Dir.cwd().statFile(io, buf.items, options);
        };
        kind = stat.kind;
        if (kind == .sym_link) return error.UnsafePath;
    }
    if (buf.items.len == base.len) return error.UnsafePath;
    if (kind != expected) return error.InvalidFileType;
    return buf.items;
}

// Legacy packages name the bridge DLL, but its sibling INI describes the
// actual stdio engine. No DLL is necessary to use that command directly.
fn shiolinkIni(io: Io, arena: Allocator, master: Bytes, shiori: ?Bytes) !?Bytes {
    const file = shiori orelse return null;
    const bridge = "SHIOLINK.dll";
    if (!std.ascii.endsWithIgnoreCase(file, bridge)) return null;
    const prefix = file[0 .. file.len - bridge.len];
    if (prefix.len != 0 and !path.PathType.windows.isSep(u8, prefix[prefix.len - 1])) return null;
    const ini = if (prefix.len == 0) "SHIOLINK.ini" else try std.mem.concat(arena, u8, &.{ prefix, "SHIOLINK.ini" });
    return child(io, arena, master, ini, .file) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

// Only a bare command from legacy SHIOLINK.ini may use PATH. Never let an
// empty or relative entry change meaning after the worker changes directory.
fn searchPath(io: Io, arena: Allocator, program: Bytes, dirs: Bytes) !Bytes {
    var candidate: std.ArrayList(u8) = .empty;
    var entries = std.mem.tokenizeScalar(u8, dirs, path.delimiter);
    while (entries.next()) |entry| {
        const dir = if (builtin.os.tag == .windows) std.mem.trim(u8, entry, "\"") else entry;
        if (builtin.os.tag == .windows) {
            switch (path.getWin32PathType(u8, dir)) {
                .drive_absolute, .unc_absolute => {},
                else => continue,
            }
        } else if (!path.isAbsolute(dir)) continue;
        candidate.clearRetainingCapacity();
        try candidate.appendSlice(arena, dir);
        if (!path.isSep(dir[dir.len - 1])) try candidate.append(arena, path.sep);
        try candidate.appendSlice(arena, program);
        if (builtin.os.tag != .windows) {
            Io.Dir.accessAbsolute(io, candidate.items, .{ .execute = true }) catch |err| switch (err) {
                error.FileNotFound, error.AccessDenied, error.PermissionDenied, error.SymLinkLoop, error.NameTooLong => continue,
                else => return err,
            };
        }
        const stat = Io.Dir.cwd().statFile(io, candidate.items, .{}) catch |err| switch (err) {
            error.FileNotFound, error.AccessDenied, error.PermissionDenied, error.NameTooLong, error.BadPathName => continue,
            else => return err,
        };
        if (stat.kind == .file) return candidate.items;
    }
    return error.FileNotFound;
}

fn linkExecutable(io: Io, arena: Allocator, master: Bytes, program: Bytes) !Bytes {
    if (child(io, arena, master, program, .file)) |local| {
        return local;
    } else |err| {
        if (err != error.FileNotFound or std.mem.findAny(u8, program, "/\\") != null) return err;
    }
    if (builtin.os.tag == .windows) {
        const name = if (path.extension(program).len == 0) blk: {
            const exe = try std.mem.concat(arena, u8, &.{ program, ".exe" });
            if (child(io, arena, master, exe, .file)) |local| {
                return local;
            } else |err| if (err != error.FileNotFound) return err;
            break :blk exe;
        } else program;
        const env: std.process.Environ = .{ .block = .global };
        const dirs = env.getWindows(std.unicode.utf8ToUtf16LeStringLiteral("PATH")) orelse return error.FileNotFound;
        return searchPath(io, arena, name, try std.unicode.wtf16LeToWtf8Alloc(arena, dirs));
    }
    const dirs = std.c.getenv("PATH") orelse return error.FileNotFound;
    return searchPath(io, arena, program, std.mem.span(dirs));
}

const LinkCommand = struct {
    argv: []const Bytes = &.{},
    load_charset: Bytes = "UTF-8",
};

fn readShiolink(io: Io, arena: Allocator, master: Bytes, ini: Bytes) !LinkCommand {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, ini, arena, .limited(1024 * 1024));
    var lines = std.mem.tokenizeAny(u8, try charset.text(arena, bytes), "\r\n");
    var active = false;
    var command: Bytes = "";
    var mode: Bytes = "";
    while (lines.next()) |raw| {
        const line = std.mem.trim(u8, raw, " \t");
        if (line.len == 0 or line[0] == ';') continue;
        if (line[0] == '[') {
            active = eql(line, "[SHIOLINK]");
            continue;
        }
        if (!active) continue;
        const eq = std.mem.findScalar(u8, line, '=') orelse continue;
        const key = std.mem.trimEnd(u8, line[0..eq], " \t");
        const value = std.mem.trimStart(u8, line[eq + 1 ..], " \t");
        if (eql(key, "commandline")) command = value;
        if (eql(key, "charmode")) mode = value;
    }
    // The legacy bridge's charmode encodes the LOAD directory only.
    const encoding: Bytes = if (mode.len == 0 or eql(mode, "ANSI"))
        "Shift_JIS"
    else if (eql(mode, "UTF-8"))
        "UTF-8"
    else
        return error.UnsupportedCharset;
    if (std.mem.findScalar(u8, command, 0) != null) return error.InvalidShiolinkCommand;
    const wide = try std.unicode.utf8ToUtf16LeAlloc(arena, command);
    if (wide.len >= 32768) return error.InvalidShiolinkCommand;
    // All argument slices borrow the iterator's arena-backed buffer. Never
    // send the command through a shell or expand its arguments.
    var it = try std.process.Args.Iterator.Windows.init(arena, wide);
    const program = it.next() orelse return error.InvalidShiolinkCommand;
    if (program.len == 0) return error.InvalidShiolinkCommand;
    var argv: std.ArrayList(Bytes) = .empty;
    try argv.append(arena, try linkExecutable(io, arena, master, program));
    while (it.next()) |arg| try argv.append(arena, arg);
    return .{ .argv = argv.items, .load_charset = encoding };
}

fn shioriPath(io: Io, arena: Allocator, master: Bytes, explicit: ?Bytes, transport: Transport) !Bytes {
    if (transport != .dll) return child(io, arena, master, explicit orelse "shiori.exe", .file);
    const selected = if (explicit) |file|
        try child(io, arena, master, file, .file)
    else
        try detectShiori(io, arena, master, builtin.os.tag);
    if (builtin.os.tag != .linux) return selected;
    return @import("wrapper.zig").preferNative(io, arena, selected);
}

fn detectShiori(io: Io, arena: Allocator, master: Bytes, comptime os: std.Target.Os.Tag) !Bytes {
    // SSP selects the newest known SHIORI, not an arbitrary neighboring SAORI.
    const dlls = [_]Bytes{ "shiori.dll", "satori.dll", "yaya.dll", "kawari.dll", "aya.dll", "misaka.dll", "aosora.dll", "minato.dll", "pasta.dll" };
    const native = [_]Bytes{
        "shiori.so",  "libshiori.so", "satori.so",    "yaya.so",    "kawari.so",
        "aosora.so",  "libaosora.so", "libsatori.so", "libyaya.so", "libkawari.so",
        "libaya5.so",
    };
    const names = if (os == .linux) dlls ++ native else dlls;
    const dir = try Io.Dir.openDirAbsolute(io, master, .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    var best: usize = names.len;
    var newest: i96 = std.math.minInt(i96);
    var selected: [Io.Dir.max_name_bytes]u8 = undefined;
    while (try it.next(io)) |entry| {
        const index = for (names, 0..) |candidate, i| {
            if (eql(candidate, entry.name)) break i;
        } else continue;
        const stat = try dir.statFile(io, entry.name, .{ .follow_symlinks = false });
        if (stat.kind != .file) continue;
        const time = stat.mtime.nanoseconds;
        if (time < newest or (time == newest and index > best)) continue;
        if (time == newest and index == best and std.mem.order(u8, entry.name, selected[0..entry.name.len]) != .lt) continue;
        newest = time;
        best = index;
        @memcpy(selected[0..entry.name.len], entry.name);
    }
    if (best == names.len) return error.NoModule;
    return path.join(arena, &.{ master, selected[0..names[best].len] });
}

/// Read a package without loading code. Paths are absolute; the returned
/// strings and SHIOLINK argument vector borrow the caller's arena.
pub fn load(io: Io, arena: Allocator, root: Bytes) !Ghost {
    const dir = try absolute(io, arena, root);
    const master = try child(io, arena, dir, "ghost/master", .directory);
    const descriptor = try Descriptor.readText(io, arena, master);
    const ghost = Descriptor.parse(descriptor);
    const name = try displayName(arena, ghost.name orelse return error.MissingGhostName);
    const transport = try ghost.transport();
    const ini = if (transport == .dll) try shiolinkIni(io, arena, master, ghost.shiori) else null;
    const link: LinkCommand = if (ini) |file| try readShiolink(io, arena, master, file) else .{};
    const shells = try child(io, arena, dir, "shell", .directory);
    const shell = try child(io, arena, shells, ghost.@"seriko.defaultsurfacedirectoryname" orelse "master", .directory);
    const skin = Descriptor.read(io, arena, shell) catch |err| switch (err) {
        error.FileNotFound => Descriptor{},
        else => return err,
    };
    const override = !eql(ghost.@"name.allowoverride" orelse "1", "0");
    const surface = skin.@"sakura.seriko.defaultsurface" orelse ghost.@"sakura.seriko.defaultsurface" orelse "0";
    const partner = (if (override) skin.@"kero.name" else null) orelse ghost.@"kero.name" orelse "";
    const second = skin.@"kero.seriko.defaultsurface" orelse ghost.@"kero.seriko.defaultsurface";
    const version = ghost.@"shiori.version" orelse "3.0";
    const legacy = @import("shiori_wire").legacy(version);
    const no_move = ghost.@"disable.onmousemove" orelse ghost.@"don't need onmousemove" orelse "0";
    const translate = ghost.@"sstp.alwaystranslate" orelse "0";
    return .{
        .root = dir,
        .master = master,
        .transport = if (ini != null) .shiolink else transport,
        .argv = link.argv,
        .name = name,
        .package_uuid = @import("ghost_uuid.zig").compute(.{
            .name = name,
            .metainfo = ghost.metainfo,
            .githubrepo = ghost.githubrepo,
            .homeurl = ghost.homeurl,
            .uuid_base = ghost.uuid_base,
        }),
        .sakura = if ((if (override) skin.@"sakura.name" else null) orelse ghost.@"sakura.name") |value|
            try displayName(arena, value)
        else
            name,
        .selfname2 = try displayName(arena, (if (override) skin.@"sakura.name2" else null) orelse ghost.@"sakura.name2" orelse ""),
        .kero = try displayName(arena, partner),
        .partner_surface = if (second) |s| std.fmt.parseUnsigned(u32, s, 10) catch null else if (partner.len > 0) 10 else null,
        .preferred_balloon = ghost.balloon,
        .balloon_descriptor = descriptor,
        .legacy = if (legacy) version else null,
        .no_move = eql(no_move, "1") or eql(no_move, "true"),
        .always_translate = eql(translate, "1") or eql(translate, "true"),
        .dll = if (ini != null) link.argv[0] else try shioriPath(io, arena, master, ghost.shiori, transport),
        .shell = shell,
        .shell_name = try displayName(arena, skin.name orelse "default"),
        .default_surface = try std.fmt.parseInt(u32, surface, 10),
        .charset = ghost.@"shiori.encoding" orelse if (legacy) "Shift_JIS" else "UTF-8",
        .load_charset = link.load_charset,
        .alpha = ghost.@"seriko.use_self_alpha",
        .paint_black = ghost.paintBlack(),
    };
}

/// A module command accepts a library file or a module directory. A SHIORI
/// directory may be the package root or ghost/master, without a shell.
pub fn findModule(io: Io, arena: Allocator, kind: Bytes, root: Bytes) !Bytes {
    const dir = try absolute(io, arena, root);
    switch ((try Io.Dir.cwd().statFile(io, dir, .{})).kind) {
        .file => {
            const ext = path.extension(dir);
            if (eql(ext, ".dll") or eql(ext, ".so") or eql(ext, ".dylib")) return dir;
            return error.InvalidFileType;
        },
        .directory => {},
        else => return error.InvalidFileType,
    }
    if (eql(kind, "shiori")) {
        const master = child(io, arena, dir, "ghost/master", .directory) catch |err| switch (err) {
            error.FileNotFound => dir,
            else => return err,
        };
        const desc = try Descriptor.read(io, arena, master);
        if (try desc.transport() != .dll or try shiolinkIni(io, arena, master, desc.shiori) != null)
            return error.NotLibraryTransport;
        return shioriPath(io, arena, master, desc.shiori, .dll);
    }
    if (!eql(kind, "plugin") and !eql(kind, "headline")) return error.NoModule;
    const desc = try Descriptor.read(io, arena, dir);
    const file = if (eql(kind, "plugin")) desc.filename else if (eql(desc.type orelse "headline", "rss")) null else desc.dllname;
    return child(io, arena, dir, file orelse return error.NoModule, .file);
}

test "ghost: only the Ghost descriptor's identity metadata determines its package UUID" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.createDirPath(io, "shell/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/shiori.exe", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/master/descript.txt", .data = "metainfo,https://example.org/shell/\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const file = "ghost/master/descript.txt";
    const text = "name,Taromati2\nshiori.transport,shiori-exe\nuuid,ignored\n";
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = text });
    try testing.expect((try load(io, a, root)).package_uuid == null);
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = text ++ "githubrepo,https://github.com/Taromati2/Taromati2\n" });
    const g = try load(io, a, root);
    try testing.expectEqualStrings("R5dVNluBvKjtQqjP0dAuoA==", &g.package_uuid.?);
}

test "ghost: original SHIOLINK INI selects direct stdio, preserving quoted argv and CP932 text" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/master/bin");
    try tmp.dir.createDirPath(io, "shell/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/descript.txt", .data = "name,Link\nshiori,SHIOLINK.dll\nshiori.encoding,UTF-8\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/SHIOLINK.dll", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/bin/my engine.exe", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const ini = "ghost/master/SHIOLINK.ini";
    try tmp.dir.writeFile(io, .{ .sub_path = ini, .data = "[SHIOLINK]\r\n;example\r\ncommandline = \"bin\\my engine.exe\" \"\x82\xa0 b\" \"\" \"a\\\"b\" %TEMP% | x=y\r\n" ++
        "charmode = ANSI\r\n[OTHER]\r\ncommandline = Wrong\r\n" });
    const g = try load(io, a, root);
    try testing.expect(g.transport == .shiolink);
    try testing.expectEqualStrings("Shift_JIS", g.load_charset);
    try testing.expectEqualStrings("UTF-8", g.charset);
    try testing.expectEqualStrings(try path.join(a, &.{ root, "ghost", "master", "bin", "my engine.exe" }), g.dll);
    const expected = [_]Bytes{ g.dll, "あ b", "", "a\"b", "%TEMP%", "|", "x=y" };
    try testing.expectEqual(expected.len, g.argv.len);
    for (expected, g.argv) |want, got| try testing.expectEqualStrings(want, got);
    try testing.expectError(error.NotLibraryTransport, findModule(io, a, "shiori", root));
}

test "ghost: sibling SHIOLINK INI uses master cwd or a bare interpreter, not arbitrary paths" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/master/link");
    try tmp.dir.createDirPath(io, "shell/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/descript.txt", .data = "name,Link\nshiori,link\\shiolink.dll\nshiori.encoding,Shift_JIS\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const ini = "ghost/master/link/shiolink.ini";
    const windows = builtin.os.tag == .windows;
    if (windows) try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/cscript.exe", .data = "" });
    const command = if (windows) "cscript /Nologo \"文 件.js\"" else "awk -f \"文 件.awk\"";
    try tmp.dir.writeFile(io, .{ .sub_path = ini, .data = "\u{feff}[shiolink]\nCommandLine=" ++ command ++ "\nCharMode=UTF-8\n" });
    const g = try load(io, a, root);
    try testing.expectEqualStrings("UTF-8", g.load_charset);
    try testing.expectEqualStrings("Shift_JIS", g.charset);
    try testing.expectEqual(@as(usize, 3), g.argv.len);
    try testing.expect(path.isAbsolute(g.argv[0]));
    try testing.expectEqualStrings(if (windows) "cscript.exe" else "awk", path.basename(g.argv[0]));
    if (!windows) try Io.Dir.accessAbsolute(io, g.argv[0], .{ .execute = true });
    try testing.expectEqualStrings(if (windows) "/Nologo" else "-f", g.argv[1]);
    try testing.expectEqualStrings(if (windows) "文 件.js" else "文 件.awk", g.argv[2]);
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/local", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = ini, .data = "[SHIOLINK]\ncommandline=local\n" });
    const local = try load(io, a, root);
    try testing.expectEqualStrings("Shift_JIS", local.load_charset);
    try testing.expectEqualStrings(try path.join(a, &.{ root, "ghost", "master", "local" }), local.argv[0]);
    try tmp.dir.writeFile(io, .{ .sub_path = ini, .data = "[SHIOLINK]\ncommandline=..\\outside.exe\n" });
    try testing.expectError(error.UnsafePath, load(io, a, root));
    try tmp.dir.writeFile(io, .{ .sub_path = ini, .data = "[SHIOLINK]\ncommandline=missing\\service\n" });
    try testing.expectError(error.FileNotFound, load(io, a, root));
    try tmp.dir.writeFile(io, .{ .sub_path = ini, .data = "[SHIOLINK]\ncommandline=\"\" invalid\n" });
    try testing.expectError(error.InvalidShiolinkCommand, load(io, a, root));
}

test "ghost: PATH ignores relative directories and non-executable interpreter files" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "relative");
    try tmp.dir.symLink(io, "/usr/bin/awk", "relative/awk", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "awk", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const rejected = try std.fmt.allocPrint(a, ":.zig-cache/tmp/{s}/relative:{s}", .{ tmp.sub_path, root });
    try testing.expectError(error.FileNotFound, searchPath(io, a, "awk", rejected));
    const dirs = try std.mem.concat(a, u8, &.{ rejected, ":/usr/bin" });
    try testing.expectEqualStrings("/usr/bin/awk", try searchPath(io, a, "awk", dirs));
}

test "ghost: external transports select executables and retain Ghost paint defaults across shell changes" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/master/bin");
    try tmp.dir.createDirPath(io, "shell/master");
    for ([_]Bytes{ "ghost/master/shiori.dll", "ghost/master/shiori.exe", "ghost/master/bin/service" }) |file| {
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "" });
    }
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const master = try path.join(a, &.{ root, "ghost", "master" });
    const file = "ghost/master/descript.txt";
    const settings = "name,External\nseriko.paint_transparent_region_black,1\n";
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = settings ++ "shiori.transport,shiolink\n" });
    const link = try load(io, a, root);
    try testing.expect(link.transport == .shiolink);
    try testing.expectEqualStrings(master, link.master);
    try testing.expectEqualStrings(try path.join(a, &.{ master, "shiori.exe" }), link.dll);
    try testing.expect(link.paint_black.?);
    try testing.expectError(error.NotLibraryTransport, findModule(io, a, "shiori", root));

    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = settings ++ "shiori.transport,shiori-exe\nshiori,bin\\service\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/master/descript.txt", .data = "shiori.transport,dll\nseriko.paint_transparent_region_black,0\n" });
    const exe = try load(io, a, root);
    try testing.expect(exe.transport == .shiori_exe);
    try testing.expectEqualStrings(try path.join(a, &.{ master, "bin", "service" }), exe.dll);
    try testing.expect(exe.paint_black.?);

    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = settings ++ "shiori.transport,shiolink\nshiori,../other\n" });
    try testing.expectError(error.UnsafePath, load(io, a, root));
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = settings ++ "shiori.transport,unknown\n" });
    try testing.expectError(error.UnknownShioriTransport, load(io, a, root));
}

test "ghost: AoSora fallback with master shell does not override an explicit SHIORI" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.createDirPath(io, "shell/master");
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const descriptor = "ghost/master/descript.txt";
    const engine = if (builtin.os.tag == .linux) "libaosora.so" else "aosora.dll";
    try tmp.dir.writeFile(io, .{ .sub_path = descriptor, .data = "name,Sky\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/custom.dll", .data = "" });
    try testing.expectError(error.NoModule, load(io, a, root));
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/" ++ engine, .data = "" });
    const g = try load(io, a, root);
    try testing.expectEqualStrings(engine, path.basename(g.dll));
    try testing.expectEqualStrings(try path.join(a, &.{ root, "shell", "master" }), g.shell);
    try tmp.dir.writeFile(io, .{ .sub_path = descriptor, .data = "name,Sky\nshiori,custom.dll\n" });
    try testing.expectEqualStrings("custom.dll", path.basename((try load(io, a, root)).dll));
}

test "ghost: Windows auto-detection ignores newer ELF libraries" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const master = try tmp.dir.realPathFileAlloc(io, ".", a);
    const dll = try tmp.dir.createFile(io, "shiori.dll", .{});
    defer dll.close(io);
    try dll.setTimestamps(io, .{ .modify_timestamp = .{ .new = .zero } });
    try tmp.dir.writeFile(io, .{ .sub_path = "shiori.so", .data = "" });
    try testing.expectEqualStrings("shiori.dll", path.basename(try detectShiori(io, a, master, .windows)));
    try testing.expectEqualStrings("shiori.so", path.basename(try detectShiori(io, a, master, .linux)));
}

test "ghost: escaped display names do not change path separators" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/master/bin");
    try tmp.dir.createDirPath(io, "shell/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/bin/%Moon.dll", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/descript.txt", .data = "name,\\%Pair\nsakura.name,\\%Moon\nshiori,bin\\%Moon.dll\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/master/descript.txt", .data = "name,Day\\\\Night\nkero.name,\\\\Sun\\%2\n" });
    const g = try load(io, a, try tmp.dir.realPathFileAlloc(io, ".", a));
    try testing.expectEqualStrings("%Pair", g.name);
    try testing.expectEqualStrings("%Moon", g.sakura);
    try testing.expectEqualStrings("\\Sun%2", g.kero);
    try testing.expectEqualStrings("Day\\Night", g.shell_name);
    try testing.expectEqualStrings("%Moon.dll", path.basename(g.dll));
}

test "ghost: Unicode case-folded paths prefer exact names and reject ambiguity" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.createDirPath(io, "shell/ÉTÉ");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/shiori.dll", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/descript.txt", .data = "name,Season\nseriko.defaultsurfacedirectoryname,été\n" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try testing.expectEqualStrings("ÉTÉ", path.basename((try load(io, a, root)).shell));
    try tmp.dir.createDirPath(io, "shell/Été");
    try testing.expectError(error.AmbiguousPath, load(io, a, root));
    try tmp.dir.createDirPath(io, "shell/été");
    try testing.expectEqualStrings("été", path.basename((try load(io, a, root)).shell));
}

test "ghost: Windows package paths and independent shell overrides survive charset conversion" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "my ghost/ghost/master/Bin");
    try tmp.dir.createDirPath(io, "my ghost/shell/night sky");
    try tmp.dir.writeFile(io, .{ .sub_path = "my ghost/ghost/master/Bin/Engine.dll", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "my ghost/ghost/master/descript.txt", .data = "charset,Shift_JIS\r\nname,\x82\xa0\r\nsakura.name,Old\r\nkero.name,Partner\r\n" ++
        "shiori , .\\Bin\\Engine.dll\r\nseriko.defaultsurfacedirectoryname,night sky\r\n" ++
        "seriko.use_self_alpha,0\r\nsakura.seriko.defaultsurface,2\r\nsakura.balloon.offsetxl,-14\r\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "my ghost/shell/night sky/descript.txt", .data = "\u{feff}charset,UTF-8\nname,夜\nsakura.name,星\nshiori,other.dll\n" ++
        "sakura.seriko.defaultsurface,31\nseriko.use_self_alpha,full\n" });
    const root = try tmp.dir.realPathFileAlloc(io, "my ghost", a);
    const g = try load(io, a, try path.join(a, &.{ root, "." }));
    try testing.expectEqualStrings(root, g.root);
    try testing.expectEqualStrings("あ", g.name);
    try testing.expectEqualStrings("星", g.sakura);
    try testing.expect(std.mem.find(u8, g.balloon_descriptor, "name,あ") != null);
    try testing.expect(std.mem.find(u8, g.balloon_descriptor, "sakura.balloon.offsetxl,-14") != null);
    try testing.expectEqualStrings("Partner", g.kero);
    try testing.expectEqualStrings("夜", g.shell_name);
    try testing.expectEqualStrings(try path.join(a, &.{ root, "shell", "night sky" }), g.shell);
    try testing.expectEqualStrings(try path.join(a, &.{ root, "ghost", "master", "Bin", "Engine.dll" }), g.dll);
    try testing.expectEqualStrings("UTF-8", g.charset);
    try testing.expectEqualStrings("0", g.alpha.?);
    try testing.expectEqual(@as(u32, 31), g.default_surface);
    try testing.expectEqualStrings(g.dll, try findModule(io, a, "shiori", root));
}

test "ghost: newest recognized SHIORI, name override lock and descriptorless shell" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.createDirPath(io, "shell/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/descript.txt", .data = "name,G\nname.allowoverride,0\nshiori.encoding,Shift_JIS\nseriko.use_self_alpha,true\n" });
    const old = try tmp.dir.createFile(io, "ghost/master/shiori.dll", .{});
    defer old.close(io);
    try old.setTimestamps(io, .{ .modify_timestamp = .{ .new = .zero } });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/YAYA.DLL", .data = "" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/saori.dll", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const initial = try load(io, a, root);
    try testing.expectEqualStrings("YAYA.DLL", path.basename(initial.dll));
    try testing.expectEqualStrings("Shift_JIS", initial.charset);
    try testing.expectEqualStrings("true", initial.alpha.?);
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/master/descript.txt", .data = "sakura.name,Wrong\nkero.name,Also Wrong\nsakura.seriko.defaultsurface,4\n" });
    const changed = try load(io, a, root);
    try testing.expectEqualStrings("G", changed.sakura);
    try testing.expectEqualStrings("", changed.kero);
    try testing.expectEqual(@as(u32, 4), changed.default_surface);
}

test "ghost: module commands select the protocol-specific key or an explicit file" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "lib");
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "filename,lib\\addon.dll\ndllname,news.dll\nshiori,custom.so\n" });
    for ([_]Bytes{ "lib/addon.dll", "news.dll", "custom.so" }) |file| {
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "" });
    }
    const addon = try path.join(a, &.{ root, "lib", "addon.dll" });
    try testing.expectEqualStrings(addon, try findModule(io, a, "plugin", root));
    try testing.expectEqualStrings(try path.join(a, &.{ root, "news.dll" }), try findModule(io, a, "headline", root));
    try testing.expectEqualStrings(try path.join(a, &.{ root, "custom.so" }), try findModule(io, a, "shiori", root));
    try testing.expectEqualStrings(addon, try findModule(io, a, "saori", addon));
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "type,rss\ndllname,news.dll\n" });
    try testing.expectError(error.NoModule, findModule(io, a, "headline", root));
    try testing.expectError(error.NoModule, findModule(io, a, "plugin", root));
}

test "ghost: descriptor paths cannot escape or silently substitute another module" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{ .sub_path = "shiori.dll", .data = "" });
    for ([_]Bytes{ "..\\bad.dll", "/bad.dll", "D:bad.dll", "\\\\server\\bad.dll", "shiori.dll:other", "bad\x00.dll" }) |value| {
        try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = try std.mem.concat(a, u8, &.{ "shiori,", value }) });
        try testing.expectError(error.UnsafePath, findModule(io, a, "shiori", root));
    }
    try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "shiori,missing.dll" });
    try testing.expectError(error.FileNotFound, findModule(io, a, "shiori", root));
    if (builtin.os.tag != .windows) {
        try tmp.dir.symLink(io, "..", "linked", .{ .is_directory = true });
        try tmp.dir.writeFile(io, .{ .sub_path = "descript.txt", .data = "shiori,linked/other.dll" });
        try testing.expectError(error.UnsafePath, findModule(io, a, "shiori", root));
    }
}
