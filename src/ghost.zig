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
    descriptor_sakura: Bytes = "",
    selfname2: Bytes = "",
    kero: Bytes,
    dll: Bytes,
    shell: Bytes,
    shell_name: Bytes = "default",
    default_surface: u32,
    partner_surface: ?u32 = null,
    preferred_balloon: ?Bytes = null,
    icon: ?Bytes = null,
    icon_minimize: ?Bytes = null,
    balloon_descriptor: Bytes = "",
    profile_descriptor: ?Bytes = null,
    legacy: ?Bytes = null,
    no_move: bool = false,
    always_translate: bool = false,
    charset: Bytes,
    encoding: ?charset.Fallback = .automatic,
    startup_default: ?Bytes = null,
    load_charset: Bytes = "UTF-8",
    // Ghost fallbacks only: renderWithOptions reads the current Shell on
    // every new picture, including when a replacement removes an override.
    alpha: ?Bytes,
    paint_black: ?bool = null,

    pub fn descriptorDir(self: *const Ghost) Bytes {
        const tail = std.mem.cutPrefix(u8, self.master, self.root) orelse return "";
        return std.mem.trimStart(u8, tail, path.sep_str);
    }

    pub fn acceptsEventLink(self: *const Ghost, name: Bytes) bool {
        return name.len != 0 and (std.mem.eql(u8, name, self.name) or std.mem.eql(u8, name, self.descriptor_sakura));
    }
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
    icon: ?Bytes = null,
    @"icon.minimize": ?Bytes = null,
    @"shiori.version": ?Bytes = null,
    @"shiori.cache": ?Bytes = null,
    makoto: ?Bytes = null,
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
        return parse(try charset.text(arena, try readBytes(io, arena, dir)));
    }

    fn readBytes(io: Io, arena: Allocator, dir: Bytes) !Bytes {
        const file = try child(io, arena, dir, "descript.txt", .file);
        return Io.Dir.cwd().readFileAlloc(io, file, arena, .limited(4 * 1024 * 1024));
    }

    const Master = struct {
        original: Bytes,
        display: Bytes,
        declared: bool,

        fn read(io: Io, a: Allocator, dir: Bytes, encoding: charset.Fallback) !Master {
            const bytes = try Descriptor.readBytes(io, a, dir);
            if (try charset.identified(a, bytes)) |value|
                return .{ .original = value, .display = value, .declared = true };
            // A preference changes display names, not the module, transport,
            // Shell or identity to which the user entrusted a profile.
            const display = try encoding.defaultText(a, bytes);
            const original = if (encoding == .automatic) display else charset.Fallback.automatic.defaultText(a, bytes) catch |err| switch (err) {
                error.InvalidEncoding => display,
                else => return err,
            };
            return .{ .original = original, .display = display, .declared = false };
        }

        fn profile(self: Master) ?Bytes {
            return if (std.mem.eql(u8, self.original, self.display)) null else self.original;
        }
    };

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

const LinkExecutable = struct {
    executable: Bytes,
    argv0: Bytes,
};

// Resolve an authorized bare command before changing the child's directory.
// Never let an empty or relative PATH entry select a Ghost-supplied helper.
pub fn searchPath(io: Io, arena: Allocator, program: Bytes, dirs: Bytes) !LinkExecutable {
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
        // Pin the executable, but keep the selected name for multi-call
        // interpreters that choose their applet from the basename of argv[0].
        if (stat.kind == .file) return .{
            .executable = try Io.Dir.cwd().realPathFileAlloc(io, candidate.items, arena),
            .argv0 = candidate.items,
        };
    }
    return error.FileNotFound;
}

fn linkExecutable(io: Io, arena: Allocator, master: Bytes, program: Bytes) !LinkExecutable {
    if (child(io, arena, master, program, .file)) |local| {
        return .{ .executable = local, .argv0 = local };
    } else |err| {
        if (err != error.FileNotFound or std.mem.findAny(u8, program, "/\\") != null) return err;
    }
    if (builtin.os.tag == .windows) {
        const name = if (path.extension(program).len == 0) blk: {
            const exe = try std.mem.concat(arena, u8, &.{ program, ".exe" });
            if (child(io, arena, master, exe, .file)) |local| {
                return .{ .executable = local, .argv0 = local };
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
    executable: Bytes = "",
    argv: []const Bytes = &.{},
    load_charset: Bytes = "UTF-8",
};

fn readShiolink(io: Io, arena: Allocator, master: Bytes, ini: Bytes) !LinkCommand {
    const bytes = try Io.Dir.cwd().readFileAlloc(io, ini, arena, .limited(1024 * 1024));
    var lines = std.mem.tokenizeAny(u8, try charset.strictText(arena, bytes), "\r\n");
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
    const selected = try linkExecutable(io, arena, master, program);
    try argv.append(arena, selected.argv0);
    while (it.next()) |arg| try argv.append(arena, arg);
    return .{ .executable = selected.executable, .argv = argv.items, .load_charset = encoding };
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

/// Only an explicit direct stdio transport may need a new executable bit
/// after a manifest download. No INI commands, PATH lookup or module loading.
pub fn stagedProgram(io: Io, arena: Allocator, root: Bytes) !?Bytes {
    const master = try child(io, arena, root, "ghost/master", .directory);
    const desc = try Descriptor.read(io, arena, master);
    const transport = desc.transport() catch return null;
    if (transport == .dll) return null;
    return shioriPath(io, arena, master, desc.shiori, transport) catch |err| switch (err) {
        // A partial overlay can refer to a program in the existing tree.
        error.FileNotFound => null,
        else => return err,
    };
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

/// Revalidate the pinned binary before a second load, including components
/// that might have been replaced by symlinks since the initial package scan.
pub fn checkBackend(io: Io, a: Allocator, g: *const Ghost) !void {
    if (std.mem.cutPrefix(u8, g.dll, g.root)) |tail| {
        if (tail.len > 1 and path.isSep(tail[0])) {
            const actual = try child(io, a, g.root, tail[1..], .file);
            if (!std.mem.eql(u8, actual, g.dll)) return error.UnsafePath;
            return;
        }
    }
    // An INI can resolve a bare interpreter name on the original PATH.
    // Never perform a new PATH lookup for a reload.
    if (g.transport != .shiolink or g.argv.len == 0) return error.UnsafePath;
    const stat = try Io.Dir.cwd().statFile(io, g.dll, .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.UnsafePath;
    const target = try Io.Dir.cwd().realPathFileAlloc(io, g.dll, a);
    if (!std.mem.eql(u8, target, g.dll)) return error.UnsafePath;
    if (builtin.os.tag != .windows) try Io.Dir.accessAbsolute(io, target, .{ .execute = true });
}

pub fn cacheEnabled(g: *const Ghost) bool {
    return eql(Descriptor.parse(g.balloon_descriptor).@"shiori.cache" orelse "0", "1");
}

/// A control names only the module class, never an executable or a path.
pub fn makotoPath(io: Io, a: Allocator, dir: Bytes, descriptor: Bytes) !?Bytes {
    if (dir.len == 0) return null;
    const parent = try Io.Dir.openDirAbsolute(io, dir, .{ .follow_symlinks = false });
    defer parent.close(io);
    const file = Descriptor.parse(descriptor).makoto orelse "makoto.dll";
    if (!eql(path.extension(file), ".dll") and !eql(path.extension(file), ".so")) return error.UnsafePath;
    return child(io, a, dir, file, .file) catch |err| switch (err) {
        error.FileNotFound => null,
        else => return err,
    };
}

/// Refresh presentation only. A changed descriptor must never redirect a live
/// engine to a new binary, transport, argument vector or protocol.
pub fn appearance(io: Io, a: Allocator, original: *const Ghost, master: ?Bytes, shell_text: Bytes) !Ghost {
    var result = original.*;
    if (master) |text| {
        result.balloon_descriptor = try a.dupe(u8, text);
        if (original.profile_descriptor) |profile| result.profile_descriptor = try a.dupe(u8, profile);
    } else {
        const decoded = try Descriptor.Master.read(io, a, original.master, original.encoding orelse .automatic);
        result.balloon_descriptor = decoded.display;
        result.profile_descriptor = decoded.profile();
    }
    const ghost = Descriptor.parse(result.balloon_descriptor);
    try applyDisplay(a, &result, ghost, Descriptor.parse(shell_text), if (master != null) .shell else .ghost);
    return result;
}

fn applyDisplay(a: Allocator, result: *Ghost, ghost: Descriptor, skin: Descriptor, source: enum { launch, ghost, shell }) !void {
    const override = !eql(ghost.@"name.allowoverride" orelse "1", "0");
    const no_move = ghost.@"disable.onmousemove" orelse ghost.@"don't need onmousemove" orelse "0";
    result.name = try displayName(a, ghost.name orelse return error.MissingGhostName);
    result.package_uuid = @import("ghost/uuid.zig").compute(.{
        .name = result.name,
        .metainfo = ghost.metainfo,
        .githubrepo = ghost.githubrepo,
        .homeurl = ghost.homeurl,
        .uuid_base = ghost.uuid_base,
    });
    result.descriptor_sakura = if (ghost.@"sakura.name") |value| try displayName(a, value) else result.name;
    // Only launch establishes a SHIORI identity from the default Shell.
    // Live Shell names and aliases belong to the outfit's Characters.
    const launch_override = source == .launch and override;
    if (source == .shell) {
        // The previous appearance arena is about to be retired.
        result.sakura = try a.dupe(u8, result.sakura);
        result.kero = try a.dupe(u8, result.kero);
    } else {
        result.sakura = if (launch_override and skin.@"sakura.name" != null) try displayName(a, skin.@"sakura.name".?) else result.descriptor_sakura;
        result.kero = try displayName(a, (if (launch_override) skin.@"kero.name" else null) orelse ghost.@"kero.name" orelse "");
    }
    const alias = (if (launch_override) skin.@"sakura.name2" else null) orelse ghost.@"sakura.name2";
    result.selfname2 = if (alias) |name| try displayName(a, name) else result.descriptor_sakura;
    result.default_surface = try std.fmt.parseInt(u32, skin.@"sakura.seriko.defaultsurface" orelse ghost.@"sakura.seriko.defaultsurface" orelse "0", 10);
    const second = skin.@"kero.seriko.defaultsurface" orelse ghost.@"kero.seriko.defaultsurface";
    const has_partner = ghost.@"kero.name" != null or (override and skin.@"kero.name" != null);
    result.partner_surface = if (second) |s| std.fmt.parseUnsigned(u32, s, 10) catch null else if (has_partner) 10 else null;
    result.alpha = ghost.@"seriko.use_self_alpha";
    result.paint_black = ghost.paintBlack();
    result.no_move = eql(no_move, "1") or eql(no_move, "true");
    const translate = ghost.@"sstp.alwaystranslate" orelse "0";
    result.always_translate = eql(translate, "1") or eql(translate, "true");
}

/// The remaining Shell descriptor fields affect layout or wardrobe, not
/// decoded images and their hit maps. Bind changes have their own scene key.
pub fn artworkChanged(before: Bytes, after: Bytes) bool {
    if (std.mem.eql(u8, before, after)) return false;
    const old = Descriptor.parse(before);
    const new = Descriptor.parse(after);
    inline for (.{ "seriko.use_self_alpha", "seriko.paint_transparent_region_black", "disable.onmousemove", "don't need onmousemove" }) |field| {
        if (!std.mem.eql(u8, @field(old, field) orelse "", @field(new, field) orelse "")) return true;
    }
    return false;
}

pub fn descriptorName(a: Allocator, text: Bytes) !?Bytes {
    const name = Descriptor.parse(text).name orelse return null;
    return try displayName(a, name);
}

/// Read a package without loading code. Paths are absolute; the returned
/// strings and SHIOLINK argument vector borrow the caller's arena.
pub fn load(io: Io, arena: Allocator, root: Bytes) !Ghost {
    return loadConfigured(io, arena, root, "");
}

pub fn loadConfigured(io: Io, arena: Allocator, root: Bytes, saved: Bytes) !Ghost {
    const dir = try absolute(io, arena, root);
    const master = try packageFolder(io, arena, dir);
    const encoding = charset.Fallback.parse(saved) orelse .automatic;
    const decoded = try Descriptor.Master.read(io, arena, master, encoding);
    const ghost = Descriptor.parse(decoded.original);
    try @import("library.zig").GhostFolder.checkType(master, ghost.type);
    const names = if (decoded.display.ptr == decoded.original.ptr) ghost else Descriptor.parse(decoded.display);
    const transport = try ghost.transport();
    const ini = if (transport == .dll) try shiolinkIni(io, arena, master, ghost.shiori) else null;
    const link: LinkCommand = if (ini) |file| try readShiolink(io, arena, master, file) else .{};
    const shells = try child(io, arena, dir, "shell", .directory);
    const shell = try child(io, arena, shells, ghost.@"seriko.defaultsurfacedirectoryname" orelse "master", .directory);
    const skin = Descriptor.read(io, arena, shell) catch |err| switch (err) {
        error.FileNotFound => Descriptor{},
        else => return err,
    };
    const version = ghost.@"shiori.version" orelse "3.0";
    const legacy = @import("shiori_wire").legacy(version);
    const dll = if (ini != null) link.executable else try shioriPath(io, arena, master, ghost.shiori, transport);
    const materia_first = ini == null and transport == .dll and try @import("wrapper/first.zig").matches(io, dll);
    const automatic: Bytes = if (legacy or materia_first) "Shift_JIS" else "UTF-8";
    const use_saved = ghost.@"shiori.encoding" == null and encoding != .automatic;
    var result: Ghost = .{
        .root = dir,
        .master = master,
        .transport = if (ini != null) .shiolink else transport,
        .argv = link.argv,
        .name = undefined,
        .sakura = undefined,
        .kero = undefined,
        .default_surface = undefined,
        .alpha = undefined,
        .preferred_balloon = ghost.balloon,
        .icon = ghost.icon,
        .icon_minimize = ghost.@"icon.minimize",
        .balloon_descriptor = decoded.display,
        .profile_descriptor = decoded.profile(),
        .legacy = if (legacy) version else null,
        .dll = dll,
        .shell = shell,
        .shell_name = try displayName(arena, skin.name orelse "default"),
        .charset = ghost.@"shiori.encoding" orelse if (use_saved) encoding.label() else automatic,
        .encoding = if (ghost.@"shiori.encoding" != null and decoded.declared) null else encoding,
        .startup_default = if (use_saved) automatic else null,
        .load_charset = link.load_charset,
    };
    try applyDisplay(arena, &result, names, skin, .launch);
    return result;
}

fn packageFolder(io: Io, arena: Allocator, root: Bytes) !Bytes {
    const dir = try Io.Dir.openDirAbsolute(io, root, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    const folder = try @import("library.zig").GhostFolder.open(io, arena, dir);
    defer folder.dir.close(io);
    return path.join(arena, &.{ root, folder.relative });
}

/// A module command accepts a library file or a module directory. A SHIORI
/// directory may be the package root or its descriptor folder, without a shell.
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
        const master = packageFolder(io, arena, dir) catch |err| switch (err) {
            error.FileNotFound => dir,
            else => return err,
        };
        const desc = try Descriptor.read(io, arena, master);
        if (master.len != dir.len) try @import("library.zig").GhostFolder.checkType(master, desc.type);
        if (try desc.transport() != .dll or try shiolinkIni(io, arena, master, desc.shiori) != null)
            return error.NotLibraryTransport;
        return shioriPath(io, arena, master, desc.shiori, .dll);
    }
    if (!eql(kind, "plugin") and !eql(kind, "headline")) return error.NoModule;
    const desc = try Descriptor.read(io, arena, dir);
    const file = if (eql(kind, "plugin")) desc.filename else if (eql(desc.type orelse "headline", "rss")) null else desc.dllname;
    return child(io, arena, dir, file orelse return error.NoModule, .file);
}

test "locale menu encoding survives reopening only its Ghost and never supersedes declarations or BOM" {
    const personal = @import("settings/personal.zig");
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.createDirPath(io, "shell/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/shiori.dll", .data = "" });
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const file = "ghost/master/descript.txt";
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "name,\xd6\xd0\xce\xc4\nshiori.version,2.6\n" });
    const owner = @import("settings/user_info.zig").Owner;
    const grant = try owner.current(io, &try load(io, a, root));
    _ = try personal.applyOptions(io, a, root, root, null, null, .{ .owner = grant, .info = .{ .nickname = "Pat" } });
    try personal.remember(io, a, root, root, .{ .encoding = .gbk }, .{});
    const saved = try personal.load(io, a, root, root, .{});
    try testing.expectEqualStrings("", (try personal.load(io, a, root, "another", .{})).encoding);
    const g = try loadConfigured(io, a, root, saved.encoding);
    try testing.expectEqualStrings("中文", g.name);
    try testing.expect(saved.user_info.?.authorized(try owner.current(io, &g)) != null);
    const refreshed = try appearance(io, a, &g, null, "");
    try testing.expectEqualStrings("中文", refreshed.name);
    try testing.expect(saved.user_info.?.authorized(try owner.current(io, &refreshed)) != null);
    try testing.expectEqualStrings("GBK", g.charset);
    try testing.expectEqualStrings("2.6", g.legacy.?);
    // A later release can include names that the automatic CP932 fallback
    // cannot decode at all. The saved choice still needs to work on reload.
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "name,\x90\x30\x81\x30\n" });
    try testing.expectEqualStrings("\u{10000}", (try loadConfigured(io, a, root, "GB18030")).name);
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "charset,Shift_JIS\nname,\x95\x5c\nshiori.encoding,CP932\n" });
    const declared = try loadConfigured(io, a, root, saved.encoding);
    try testing.expectEqualStrings("表", declared.name);
    try testing.expectEqualStrings("CP932", declared.charset);
    try testing.expect(declared.encoding == null);
    try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "\u{feff}name,表\n" });
    try testing.expectEqualStrings("表", (try loadConfigured(io, a, root, saved.encoding)).name);
    try personal.remember(io, a, root, root, .{ .encoding = .automatic }, .{});
    try testing.expectEqualStrings("", (try personal.load(io, a, root, root, .{})).encoding);
}

test "an unrelated first.dll with the same size keeps the default SHIORI charset" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.createDirPath(io, "shell/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/descript.txt", .data = "name,さくら\nshiori,first.dll\nkero.name,うにゅう\n" });
    const file = try tmp.dir.createFile(io, "ghost/master/first.dll", .{});
    try file.setLength(io, 890880);
    file.close(io);
    const g = try load(io, a, try tmp.dir.realPathFileAlloc(io, ".", a));
    try testing.expectEqualStrings("UTF-8", g.charset);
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
    if (windows) {
        try testing.expectEqualStrings("cscript.exe", path.basename(g.argv[0]));
    } else {
        try testing.expectEqualStrings("awk", path.basename(g.argv[0]));
        try testing.expectEqualStrings(try Io.Dir.cwd().realPathFileAlloc(io, g.argv[0], a), g.dll);
        try checkBackend(io, a, &g);
    }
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
    const selected = try searchPath(io, a, "awk", dirs);
    try testing.expectEqualStrings("/usr/bin/awk", selected.argv0);
    try testing.expectEqualStrings(try Io.Dir.cwd().realPathFileAlloc(io, "/usr/bin/awk", a), selected.executable);
}

test "resident reload pins a PATH interpreter behind a symlink, not the alias or a replacement symlink" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "package");
    try tmp.dir.createDirPath(io, "bin");
    const root = try tmp.dir.realPathFileAlloc(io, "package", a);
    const bin = try tmp.dir.realPathFileAlloc(io, "bin", a);
    for ([_]Bytes{ "bin/python3.13", "bin/other" }) |file|
        try tmp.dir.writeFile(io, .{ .sub_path = file, .data = "", .flags = .{ .permissions = .executable_file } });
    try tmp.dir.symLink(io, "python3.13", "bin/python3", .{});
    const pinned = try searchPath(io, a, "python3", bin);
    const g: Ghost = .{ .root = root, .master = root, .name = "test", .sakura = "A", .kero = "", .shell = root, .default_surface = 0, .charset = "UTF-8", .alpha = null, .transport = .shiolink, .dll = pinned.executable, .argv = &.{ pinned.argv0, "engine.py" } };
    try checkBackend(io, a, &g);
    try tmp.dir.deleteFile(io, "bin/python3");
    try tmp.dir.symLink(io, "other", "bin/python3", .{});
    try checkBackend(io, a, &g);
    try testing.expectEqualStrings(try path.join(a, &.{ bin, "python3.13" }), g.dll);
    try testing.expectEqualStrings(try path.join(a, &.{ bin, "python3" }), g.argv[0]);
    try tmp.dir.deleteFile(io, "bin/python3.13");
    try tmp.dir.symLink(io, "other", "bin/python3.13", .{});
    try testing.expectError(error.UnsafePath, checkBackend(io, a, &g));
}

test "resident reload launches the pinned SHIOLINK interpreter but preserves applet argv zero" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.symLink(io, "/bin/sh", "local-applet", .{});
    const selected = try searchPath(io, a, "local-applet", root);
    // Without an explicit command-name argument, sh -c exposes its real
    // argv[0] as $0. Like a multi-call binary it sees the caller's alias.
    const program =
        \\IFS= read -r load || exit 2
        \\printf '%s\n' "$0" >> invocations
        \\IFS= read -r stop || exit 3
    ;
    const g: Ghost = .{
        .root = root,
        .master = root,
        .name = "test",
        .sakura = "A",
        .kero = "",
        .shell = root,
        .default_surface = 0,
        .charset = "UTF-8",
        .alpha = null,
        .transport = .shiolink,
        .dll = selected.executable,
        .argv = &.{ selected.argv0, "-c", program },
    };
    var channel = @import("worker.zig").Channel.init(io, testing.allocator);
    defer channel.deinit();
    try channel.load(a, "", &g, null);
    try channel.unload(a, &g);
    try tmp.dir.deleteFile(io, "local-applet");
    try channel.load(a, "", &g, null);
    try channel.unload(a, &g);
    const invocation = try path.join(a, &.{ root, "local-applet" });
    try testing.expectEqualStrings(try std.fmt.allocPrint(a, "{s}\n{s}\n", .{ invocation, invocation }), try tmp.dir.readFileAlloc(io, "invocations", a, .limited(2 * Io.Dir.max_path_bytes + 2)));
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
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/descript.txt", .data = "name,\\%Pair\nsakura.name,\\%Moon\nshiori,bin\\%Moon.dll\nicon,images\\moon.ico\nICON.MINIMIZE,images\\night.ico\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "shell/master/descript.txt", .data = "name,Day\\\\Night\nkero.name,\\\\Sun\\%2\n" });
    const g = try load(io, a, try tmp.dir.realPathFileAlloc(io, ".", a));
    try testing.expectEqualStrings("%Pair", g.name);
    try testing.expectEqualStrings("%Moon", g.sakura);
    try testing.expectEqualStrings("\\Sun%2", g.kero);
    try testing.expectEqualStrings("Day\\Night", g.shell_name);
    try testing.expectEqualStrings("%Moon.dll", path.basename(g.dll));
    try testing.expectEqualStrings("images\\moon.ico", g.icon.?);
    try testing.expectEqualStrings("images\\night.ico", g.icon_minimize.?);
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
    try testing.expect(g.acceptsEventLink("Old"));
    try testing.expect(g.acceptsEventLink("あ"));
    try testing.expect(!g.acceptsEventLink("星"));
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
    try tmp.dir.createDirPath(io, "ghost/example");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/example/descript.txt", .data = "type,ghost\nname,Example\nshiori,other.so\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/example/other.so", .data = "" });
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
