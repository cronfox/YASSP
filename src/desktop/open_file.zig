//! Resolve SakuraScript open,file in the supervisor. Associations receive
//! one absolute filename; program arguments never become a shell command.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const wine = @import("../wine/paths.zig");
const mapping = @import("../wine/wellknown_mapping.zig");
const library = @import("../library.zig");
const Mode = @import("../permissions.zig").ProgramMode;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const path = std.fs.path;
const eq = std.ascii.eqlIgnoreCase;
const testing = std.testing;

pub const Plan = struct {
    kind: enum { association, native, wine, mapped, file_manager, text_editor },
    path: Bytes,
    argv0: ?Bytes = null,
    args: []const Bytes = &.{},
};

pub const Options = struct {
    mode: Mode = .ghost_path,
    map_windows_programs: bool = true,
    prefix: ?Bytes = null,
    env: *const std.process.Environ.Map,
    root: Bytes,
    master: Bytes,
};

test "open,file uses file associations for ordinary paths in every program mode, including Wine paths" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = std.process.Environ.Map.init(a);
    try tmp.dir.createDirPath(io, "ghost/master");
    try tmp.dir.createDirPath(io, "音乐/Disc 1");
    try tmp.dir.writeFile(io, .{ .sub_path = "音乐/Disc 1/list, 2.m3u8", .data = "#EXTM3U\n" });
    const root = try tmp.dir.realPathFileAlloc(io, "ghost", a);
    const master = try tmp.dir.realPathFileAlloc(io, "ghost/master", a);
    const dir = try tmp.dir.realPathFileAlloc(io, "音乐/Disc 1", a);
    const file = try tmp.dir.realPathFileAlloc(io, "音乐/Disc 1/list, 2.m3u8", a);
    for (std.enums.values(Mode)) |mode| {
        const options: Options = .{ .root = root, .master = master, .mode = mode, .env = &env };
        for ([_]Bytes{ dir, file }) |real| {
            const alias = try wine.forWine(a, real, .file);
            for ([_]Bytes{ real, alias }) |name| {
                const result = try resolve(io, a, options, name, "");
                try testing.expectEqual(.association, result.kind);
                try testing.expectEqualStrings(real, result.path);
            }
        }
        try testing.expectError(error.InvalidArguments, resolve(io, a, options, file, "--run"));
    }
}

test "open,file gates physical programs, rejects disguised launchers, and keeps arguments separate" {
    if (windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = std.process.Environ.Map.init(a);
    try tmp.dir.createDirPath(io, "pkg/ghost/master");
    try tmp.dir.createDirPath(io, "pkg2/bin");
    const root = try tmp.dir.realPathFileAlloc(io, "pkg", a);
    const master = try tmp.dir.realPathFileAlloc(io, "pkg/ghost/master", a);
    const tools = try tmp.dir.realPathFileAlloc(io, "pkg2/bin", a);
    try env.put("PATH", tools);
    var options: Options = .{ .root = root, .master = master, .env = &env };
    for ([_]Bytes{ "pkg/ghost/master/tool", "pkg2/bin/test-viewer" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = name, .data = "#!/bin/sh\nexit 0\n", .flags = .{ .permissions = .executable_file } });
    }
    try tmp.dir.createDirPath(io, "pkg/ghost/master/Docs");
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/ghost/master/Docs/ReadMe.txt", .data = "notes" });
    const doc = try resolve(io, a, options, "DOCS\\readme.txt", "");
    try testing.expectEqual(.association, doc.kind);
    try testing.expectEqualStrings(try path.join(a, &.{ master, "Docs/ReadMe.txt" }), doc.path);
    try tmp.dir.writeFile(io, .{ .sub_path = "pkg/ghost/master/Notepad.EXE", .data = "MZ" });
    const bundled = try resolve(io, a, options, "notepad", "");
    try testing.expectEqual(.wine, bundled.kind);
    try testing.expectEqualStrings(try wine.forWine(a, try path.join(a, &.{ master, "Notepad.EXE" }), .file), bundled.path);
    const system_editor = "C:\\Windows\\notepad.exe";
    try testing.expectEqual(.text_editor, (try resolve(io, a, options, system_editor, "")).kind);
    const files = try resolve(io, a, options, "explorer.exe", "");
    try testing.expectEqual(.file_manager, files.kind);
    try testing.expectEqualStrings("", files.path);
    try testing.expectEqualStrings(master, (try resolve(io, a, options, "explorer.exe", master)).path);
    const outside = try tmp.dir.realPathFileAlloc(io, "pkg2/bin/test-viewer", a);
    try tmp.dir.symLink(io, outside, "pkg/ghost/master/alias", .{});
    const local = try resolve(io, a, options, "tool", "\"a b\" --literal \";$(test)\"");
    try testing.expectEqual(.native, local.kind);
    try testing.expectEqual(3, local.args.len);
    try testing.expectEqualStrings("a b", local.args[0]);
    try testing.expectEqualStrings(";$(test)", local.args[2]);
    for ([_]Bytes{ outside, "alias", "../../../pkg2/bin/test-viewer" }) |name|
        try testing.expectError(error.AccessDenied, resolve(io, a, options, name, ""));
    try testing.expectError(error.FileNotFound, resolve(io, a, options, "test-viewer", ""));
    options.mode = .ssp;
    try testing.expectEqualStrings(outside, (try resolve(io, a, options, "test-viewer", "")).path);
    try tmp.dir.symLink(io, "test-viewer", "pkg2/bin/view", .{});
    const view = try resolve(io, a, options, "view", "");
    try testing.expectEqualStrings(outside, view.path);
    try testing.expectEqualStrings(try path.join(a, &.{ tools, "view" }), view.argv0.?);
    try testing.expectEqual(.native, (try resolve(io, a, options, outside, "")).kind);
    options.mode = .restricted;
    for ([_]Bytes{ "tool", outside }) |name| try testing.expectError(error.AccessDenied, resolve(io, a, options, name, ""));
    try testing.expectError(error.FileNotFound, resolve(io, a, options, "explorer.exe", master));
    for ([_]Bytes{ "MZ", "\x7fELF", "#!/bin/sh\n", "[Desktop Entry]\nType=Application\n" }) |data| {
        try tmp.dir.writeFile(io, .{ .sub_path = "pkg/ghost/master/renamed.txt", .data = data });
        try testing.expectError(error.AccessDenied, resolve(io, a, options, "renamed.txt", ""));
    }
    for ([_]Bytes{ "tool.exe", "task.cmd", "run.desktop", "link.lnk", "script.vbs" }) |name| {
        try tmp.dir.writeFile(io, .{ .sub_path = try path.join(a, &.{ "pkg/ghost/master", name }), .data = "payload" });
        try testing.expectError(error.AccessDenied, resolve(io, a, options, name, ""));
    }
    options.mode = .ghost_path;
    options.map_windows_programs = false;
    try testing.expectError(error.FileNotFound, resolve(io, a, options, "explorer.exe", ""));
    try testing.expectError(error.UnsafePath, resolve(io, a, options, system_editor, ""));
    try testing.expectError(error.FileNotFound, resolve(io, a, options, "calc.exe", ""));
    try testing.expectError(error.UnsafePath, resolve(io, a, options, "\\\\server\\tool.exe", ""));
    try testing.expectError(error.UnsafePath, resolve(io, a, options, "https://example.org/file.txt", ""));
}

// The fourth field is one Windows command tail, not a POSIX shell string.
// Supply a dummy argv[0] so even the first parameter follows CRT quoting.
fn arguments(a: Allocator, text: Bytes) ![]const Bytes {
    if (text.len == 0) return &.{};
    if (text.len > 32767 or std.mem.findAny(u8, text, "\x00\r\n") != null) return error.InvalidArguments;
    const wide = try std.unicode.utf8ToUtf16LeAlloc(a, try std.mem.concat(a, u8, &.{ "x ", text }));
    var it = try std.process.Args.Iterator.Windows.init(a, wide);
    _ = it.skip();
    var args: std.ArrayList(Bytes) = .empty;
    while (it.next()) |arg| try args.append(a, arg);
    return args.items;
}

fn expanded(a: Allocator, opts: Options, name: Bytes) !Bytes {
    if (name.len < 3 or name[0] != '%') return name;
    const end = std.mem.findScalarPos(u8, name, 1, '%') orelse return name;
    const key = name[1..end];
    const tail = name[end + 1 ..];
    const system = if (windows) opts.env.get("SystemRoot") orelse "C:\\Windows" else "C:\\Windows";
    const base: Bytes = if (eq(key, "windir") or eq(key, "systemroot")) system else if (eq(key, "system"))
        try std.mem.concat(a, u8, &.{ system, "\\System32" })
    else if (eq(key, "ComSpec"))
        if (windows) opts.env.get("ComSpec") orelse return error.FileNotFound else "C:\\Windows\\System32\\cmd.exe"
    else if (eq(key, "TEMP") or eq(key, "TMP"))
        if (windows) opts.env.get(key) orelse return error.FileNotFound else opts.env.get("TMPDIR") orelse "/tmp"
    else if (eq(key, "USERPROFILE"))
        opts.env.get(if (windows) "USERPROFILE" else "HOME") orelse return error.FileNotFound
    else if (windows and opts.mode == .ssp)
        opts.env.get(key) orelse return error.FileNotFound
    else
        return error.UnsafePath;
    if (tail.len == 0) return base;
    if (tail[0] != '/' and tail[0] != '\\') return error.UnsafePath;
    const result = try std.mem.concat(a, u8, &.{ base, tail });
    if (!windows and path.isAbsolutePosix(base)) std.mem.replaceScalar(u8, result[base.len..], '\\', '/');
    return result;
}

fn localPath(io: Io, a: Allocator, opts: Options, name: Bytes) !Bytes {
    const native = try wine.host(io, a, opts.prefix, name);
    if (windows) {
        const parsed = path.parsePathWindows(u8, native);
        if (parsed.kind != .drive_absolute and parsed.kind != .relative) return error.UnsafePath;
        if (std.mem.findScalar(u8, if (parsed.kind == .drive_absolute) native[2..] else native, ':') != null) return error.UnsafePath;
    } else if (!path.isAbsolute(native) and std.mem.findScalar(u8, native, ':') != null) return error.UnsafePath;
    const other = if (windows) '/' else '\\';
    const normalized = if (std.mem.findScalar(u8, native, other) != null) blk: {
        const copy = try a.dupe(u8, native);
        std.mem.replaceScalar(u8, copy, other, path.sep);
        break :blk copy;
    } else native;
    if (path.isAbsolute(normalized)) return normalized;
    const root_relative = std.ascii.startsWithIgnoreCase(normalized, "shell" ++ path.sep_str) or
        std.ascii.startsWithIgnoreCase(normalized, "ghost" ++ path.sep_str);
    return path.join(a, &.{ if (root_relative) opts.root else opts.master, normalized });
}

// Windows names are case-insensitive even on a case-sensitive Wine drive.
// Only walk directories on a miss; a literal absolute POSIX path stays exact.
fn actualPath(io: Io, a: Allocator, requested: Bytes, fold: bool) !Bytes {
    if (Io.Dir.realPathFileAbsoluteAlloc(io, requested, a)) |real| return real else |err| {
        if (windows or !fold or err != error.FileNotFound) return err;
    }
    var parent = path.dirname(requested) orelse return error.FileNotFound;
    var dir = while (true) {
        if (Io.Dir.openDirAbsolute(io, parent, .{ .iterate = true })) |opened| break opened else |err| {
            if (err != error.FileNotFound) return err;
            parent = path.dirname(parent) orelse return err;
        }
    };
    defer dir.close(io);
    var parts = std.mem.tokenizeScalar(u8, requested[parent.len..], path.sep);
    while (parts.next()) |part| {
        const actual = try library.childName(io, a, dir, part);
        if (parts.peek() == null) return dir.realPathFileAlloc(io, actual, a);
        const next = try dir.openDir(io, actual, .{ .iterate = true, .follow_symlinks = false });
        dir.close(io);
        dir = next;
    }
    return error.FileNotFound;
}

const FileKind = enum { association, native, windows_program, launcher };

fn classify(io: Io, file: Io.File, st: Io.File.Stat, filename: Bytes) !FileKind {
    // The executable bit alone misses Wine PE files, scripts and desktop
    // launchers. Conversely, a document suffix never overrides the header.
    var buffer: [4096]u8 = undefined;
    const bytes = buffer[0..try file.readPositionalAll(io, &buffer, 0)];
    const ext = path.extension(filename);
    const executable = !windows and st.permissions.toMode() & 0o111 != 0;
    if (std.mem.startsWith(u8, bytes, "MZ")) {
        if (eq(ext, ".exe") or eq(ext, ".com")) return .windows_program;
        return .launcher;
    }
    if (std.mem.startsWith(u8, bytes, "\x7fELF") or std.mem.startsWith(u8, bytes, "#!")) return if (executable) .native else .launcher;
    if (std.mem.find(u8, bytes, "[Desktop Entry]") != null or std.mem.find(u8, bytes, "[InternetShortcut]") != null) return .launcher;
    if (eq(ext, ".bat") or eq(ext, ".cmd")) return .windows_program;
    for ([_]Bytes{ ".exe", ".com", ".desktop", ".lnk", ".url", ".scr", ".pif", ".msi", ".msp", ".cpl", ".hta", ".reg", ".jar", ".ps1", ".js", ".jse", ".vbs", ".vbe", ".wsf", ".wsh", ".sh", ".run", ".appimage" }) |suffix|
        if (eq(ext, suffix)) return .launcher;
    return if (executable) .launcher else .association;
}

fn mapped(io: Io, a: Allocator, opts: Options, name: Bytes, params: Bytes) !?Plan {
    if (windows or !opts.map_windows_programs or opts.mode == .restricted) return null;
    const target = try mapping.resolve(io, a, opts.env, opts.prefix, name, try arguments(a, params)) orelse return null;
    return switch (target) {
        .file_manager => |folder| .{ .kind = .file_manager, .path = folder },
        .text_editor => .{ .kind = .text_editor, .path = "" },
        .program => |argv| .{ .kind = .mapped, .path = argv[0], .args = argv[1..] },
    };
}

fn inside(root: Bytes, file: Bytes) bool {
    return file.len > root.len and file[root.len] == path.sep and library.samePath(root, file[0..root.len]);
}

/// All returned slices borrow the request arena or the launch environment.
pub fn resolve(io: Io, a: Allocator, opts: Options, name: Bytes, params: Bytes) !Plan {
    const value = try expanded(a, opts, name);
    const bare = std.mem.findAny(u8, value, "/\\:") == null;
    const requested = localPath(io, a, opts, value) catch |err| {
        // A system tool can be mapped even without a Wine installation.
        if (err == error.UnsafePath) if (try mapped(io, a, opts, name, params)) |plan| return plan;
        return err;
    };
    const fold = !path.isAbsolutePosix(value);
    var argv0: ?Bytes = null;
    var real = actualPath(io, a, requested, fold) catch |err| blk: {
        if (err != error.FileNotFound) return err;
        const implicit_exe = fold and path.extension(value).len == 0;
        if (implicit_exe) {
            const exe = try std.mem.concat(a, u8, &.{ requested, ".exe" });
            if (actualPath(io, a, exe, true)) |local| break :blk local else |failure| {
                if (failure != error.FileNotFound) return failure;
            }
        }
        if (try mapped(io, a, opts, name, params)) |plan| return plan;
        if (!bare or opts.mode != .ssp) return err;
        if (!windows and (std.ascii.endsWithIgnoreCase(value, ".exe") or std.ascii.endsWithIgnoreCase(value, ".com")))
            return .{ .kind = .wine, .path = value, .args = try arguments(a, params) };
        const leaf = if (windows and implicit_exe) try std.mem.concat(a, u8, &.{ value, ".exe" }) else value;
        const found = try @import("../ghost.zig").searchPath(io, a, leaf, opts.env.get("PATH") orelse return err);
        if (!windows and !std.mem.eql(u8, found.executable, found.argv0)) argv0 = found.argv0;
        break :blk found.executable;
    };
    if (real.len == 0) return error.UnsafePath;
    const st = try Io.Dir.cwd().statFile(io, real, .{ .follow_symlinks = false });
    const kind: FileKind = switch (st.kind) {
        .directory => .association,
        .file => blk: {
            const file = try Io.Dir.openFileAbsolute(io, real, .{ .follow_symlinks = false });
            defer file.close(io);
            const opened = try file.stat(io);
            if (opened.kind != .file or opened.inode != st.inode) return error.StaleSelection;
            break :blk try classify(io, file, opened, real);
        },
        else => return error.UnsafePath,
    };
    if (kind == .association) {
        if (params.len != 0) return error.InvalidArguments;
        return .{ .kind = .association, .path = real };
    }
    if (!bare and kind == .windows_program) if (try mapped(io, a, opts, name, params)) |plan| return plan;
    switch (opts.mode) {
        .restricted => return error.AccessDenied,
        .ghost_path => if (!inside(opts.root, real) or st.nlink > 1) return error.AccessDenied,
        .ssp => {},
    }
    if (kind == .launcher) return error.InvalidExe;
    const pe = kind == .windows_program and !windows;
    if (pe) real = try wine.forWine(a, real, .file);
    return .{ .kind = if (pe) .wine else .native, .path = real, .argv0 = if (pe) null else argv0, .args = try arguments(a, params) };
}
