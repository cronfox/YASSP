const std = @import("std");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Environ = std.process.Environ.Map;
const Bytes = []const u8;
const testing = std.testing;

const eq = std.ascii.eqlIgnoreCase;
const Role = enum { volume, tasks, editor, paint, calculator, files, settings, recorder, magnifier };

/// Let the desktop choose its registered handlers, including applications
/// that have no directly invocable binary in /usr/bin.
pub const Target = union(enum) {
    file_manager: Bytes,
    text_editor,
    program: []const Bytes,
};

// A filename in a Ghost, on a network share or even in another drive's
// Windows directory isn't a Wine system tool. Don't search PATH or expand
// arbitrary environment variables to decide whether to grant this exception.
fn roleFor(name: Bytes) ?Role {
    var parts = std.mem.splitAny(u8, name, "/\\");
    const root = parts.next().?;
    var exe = root;
    if (parts.next()) |next| {
        exe = next;
        if (eq(root, "C:")) {
            if (!eq(exe, "Windows")) return null;
            exe = parts.next() orelse return null;
        } else if (!eq(root, "%SystemRoot%") and !eq(root, "%windir%") and !eq(root, "%system%")) return null;
        if (parts.next()) |file| {
            if (eq(root, "%system%") or (!eq(exe, "System32") and !eq(exe, "SysWOW64") and !eq(exe, "Sysnative"))) return null;
            if (parts.next() != null) return null;
            exe = file;
        }
    }
    if (std.ascii.endsWithIgnoreCase(exe, ".exe")) exe = exe[0 .. exe.len - 4];
    for ([_]struct { Bytes, Role }{
        .{ "sndvol", .volume },     .{ "sndvol32", .volume },
        .{ "taskmgr", .tasks },     .{ "notepad", .editor },
        .{ "mspaint", .paint },     .{ "calc", .calculator },
        .{ "explorer", .files },    .{ "control", .settings },
        .{ "sndrec32", .recorder }, .{ "soundrecorder", .recorder },
        .{ "magnify", .magnifier },
    }) |tool| if (eq(exe, tool[0])) return tool[1];
    return null;
}

const Desktop = enum {
    other,
    kde,
    gnome,
    xfce,
    cinnamon,
    mate,
    lxqt,

    fn current(env: *const Environ) Desktop {
        const session = env.get("XDG_CURRENT_DESKTOP") orelse env.get("XDG_SESSION_DESKTOP") orelse return .other;
        var names = std.mem.tokenizeScalar(u8, session, ':');
        while (names.next()) |name| {
            if (eq(name, "X-Cinnamon")) return .cinnamon;
            if (eq(name, "plasma")) return .kde;
            for (std.enums.values(Desktop)) |desktop| if (eq(name, @tagName(desktop))) return desktop;
        }
        return .other;
    }
};

const App = struct { desktop: Desktop, argv: []const Bytes };

fn app(desktop: Desktop, comptime exe: Bytes) App {
    return .{ .desktop = desktop, .argv = &.{"/usr/bin/" ++ exe} };
}

// Only tools without an XDG default have a candidate list. The default
// image viewer, for example, is not a replacement for a paint program.
fn candidates(comptime role: Role) []const App {
    return switch (role) {
        .volume => &.{
            app(.other, "pavucontrol"),
            app(.lxqt, "pavucontrol-qt"),
            app(.mate, "mate-volume-control"),
            app(.xfce, "xfce4-mixer"),
            app(.kde, "kmix"),
            .{ .desktop = .kde, .argv = &.{ "/usr/bin/systemsettings", "kcm_pulseaudio" } },
            .{ .desktop = .gnome, .argv = &.{ "/usr/bin/gnome-control-center", "sound" } },
            .{ .desktop = .cinnamon, .argv = &.{ "/usr/bin/cinnamon-settings", "sound" } },
        },
        .tasks => &.{
            app(.gnome, "gnome-system-monitor"), app(.kde, "plasma-systemmonitor"),
            app(.xfce, "xfce4-taskmanager"),     app(.mate, "mate-system-monitor"),
            app(.lxqt, "lxtask"),                app(.kde, "ksysguard"),
        },
        .editor, .files => &.{},
        .paint => &.{
            app(.kde, "kolourpaint"), app(.gnome, "drawing"),
            app(.other, "pinta"),     app(.other, "mtpaint"),
            app(.other, "gimp"),      app(.other, "krita"),
        },
        .calculator => &.{
            app(.gnome, "gnome-calculator"), app(.kde, "kcalc"),           app(.mate, "mate-calc"),
            app(.other, "galculator"),       app(.other, "qalculate-gtk"),
        },
        .settings => &.{
            app(.gnome, "gnome-control-center"),  app(.kde, "systemsettings"),         app(.kde, "systemsettings5"),
            app(.xfce, "xfce4-settings-manager"), app(.cinnamon, "cinnamon-settings"), app(.mate, "mate-control-center"),
            app(.lxqt, "lxqt-config"),
        },
        .recorder => &.{ app(.gnome, "gnome-sound-recorder"), app(.kde, "krecorder") },
        .magnifier => &.{ app(.kde, "kmag"), app(.other, "xmag"), app(.other, "xzoom") },
    };
}

fn unavailable(err: anyerror) bool {
    return switch (err) {
        error.FileNotFound, error.AccessDenied, error.PermissionDenied, error.NotDir, error.SymLinkLoop, error.NameTooLong, error.BadPathName => true,
        else => false,
    };
}

const Request = struct {
    role: Role,
    destination: ?Bytes = null,

    fn argv(self: Request, io: Io, env: *const Environ, bin: Dir) !?[]const Bytes {
        const desktop = Desktop.current(env);
        const apps = switch (self.role) {
            inline else => |role| comptime candidates(role),
        };
        for ([_]bool{ true, false }) |preferred| {
            for (apps) |candidate| {
                if ((desktop != .other and candidate.desktop == desktop) != preferred) continue;
                const exe = Dir.path.basename(candidate.argv[0]);
                bin.access(io, exe, .{ .execute = true }) catch |err| {
                    if (unavailable(err)) continue;
                    return err;
                };
                const stat = bin.statFile(io, exe, .{}) catch |err| {
                    if (unavailable(err)) continue;
                    return err;
                };
                if (stat.kind == .file) return candidate.argv;
            }
        }
        return null;
    }
};

fn absolute(path: Bytes) bool {
    return std.fs.path.isAbsolutePosix(path) and !std.mem.startsWith(u8, path, "//") and std.mem.findScalar(u8, path, 0) == null;
}

// Read the literal absolute or $HOME-relative XDG user directory without
// sourcing the file, running a helper or interpreting shell expressions.
fn documents(io: Io, a: Allocator, env: *const Environ) !?Bytes {
    const home = env.get("HOME") orelse return null;
    if (!absolute(home)) return null;
    const config = env.get("XDG_CONFIG_HOME") orelse "";
    const file = if (absolute(config))
        try Dir.path.join(a, &.{ config, "user-dirs.dirs" })
    else
        try Dir.path.join(a, &.{ home, ".config/user-dirs.dirs" });
    defer a.free(file);
    var buf: [8192]u8 = undefined;
    const data = Dir.cwd().readFile(io, file, &buf) catch |err| if (unavailable(err)) "" else return err;
    var lines = std.mem.tokenizeAny(u8, data, "\r\n");
    while (lines.next()) |line| {
        const value = std.mem.cutPrefix(u8, line, "XDG_DOCUMENTS_DIR=\"") orelse continue;
        const path = std.mem.cutSuffix(u8, value, "\"") orelse continue;
        if (absolute(path)) return try a.dupe(u8, path);
        if (std.mem.cutPrefix(u8, path, "$HOME/")) |sub| return try Dir.path.join(a, &.{ home, sub });
    }
    return try Dir.path.join(a, &.{ home, "Documents" });
}

fn request(io: Io, a: Allocator, env: *const Environ, prefix: ?Bytes, name: Bytes, args: []const Bytes) !?Request {
    const role = roleFor(name) orelse return null;
    if (args.len == 0) return .{ .role = role };
    if (role != .files) return error.InvalidArguments;

    // No arbitrary namespace, URI, file association or option forwarding.
    // Some Ghosts pass an unquoted folder path in the Windows command tail.
    for (args) |arg| if (arg.len == 0 or std.mem.findAny(u8, arg, "\x00\r\n") != null) return error.InvalidArguments;
    const target = if (args.len == 1) args[0] else try std.mem.join(a, " ", args);
    const pc = "::{20D04FE0-3AEA-1069-A2D8-08002B30309D}";
    const control = "::{21EC2020-3AEA-1069-A2DD-08002B30309D}";
    if (eq(target, pc)) return .{ .role = .files, .destination = "/" };
    if (eq(target, control) or eq(target, pc ++ "\\" ++ control)) return .{ .role = .settings };
    if (eq(target, "::{645FF040-5081-101B-9F08-00AA002F954E}")) return .{ .role = .files, .destination = "trash:///" };
    const docs = eq(target, "::{450D8FBA-AD25-11D0-98A8-0800361B1103}");
    var parts = std.mem.splitAny(u8, target, "/\\");
    while (parts.next()) |part| if (std.mem.eql(u8, part, "..")) return error.InvalidArguments;
    const path = if (docs)
        try documents(io, a, env) orelse return null
    else
        @import("paths.zig").host(io, a, prefix, target) catch |err| switch (err) {
            error.UnsafePath => return error.InvalidArguments,
            else => return err,
        };
    if (!absolute(path)) return error.InvalidArguments;
    const dir = Dir.openDirAbsolute(io, path, .{}) catch |err| {
        if (unavailable(err)) return if (docs) null else error.InvalidArguments;
        return err;
    };
    defer dir.close(io);
    var buf: [Dir.max_path_bytes]u8 = undefined;
    const resolved = buf[0..try dir.realPath(io, &buf)];
    return .{ .role = .files, .destination = if (std.mem.eql(u8, path, resolved)) path else try a.dupe(u8, resolved) };
}

/// The caller enforces launch policy and owns the request arena. Null allows
/// its normal fallback; malformed arguments to known tools must not fall back.
pub fn resolve(io: Io, a: Allocator, env: *const Environ, prefix: ?Bytes, name: Bytes, args: []const Bytes) !?Target {
    if (@import("builtin").os.tag != .linux) return null;
    const req = try request(io, a, env, prefix, name, args) orelse return null;
    switch (req.role) {
        .files => return .{ .file_manager = req.destination orelse "" },
        .editor => return .text_editor,
        else => {},
    }
    const bin = Dir.openDirAbsolute(io, "/usr/bin", .{}) catch |err| if (unavailable(err)) return null else return err;
    defer bin.close(io);
    return .{ .program = try req.argv(io, env, bin) orelse return null };
}

test "Windows tools map by exact basename and system directory, never a lookalike" {
    for ([_]struct { Bytes, Role }{
        .{ "SndVol", .volume },
        .{ "C:\\Windows\\system32\\Sndvol32.exe", .volume },
        .{ "c:/WINDOWS/SysWOW64/Taskmgr.EXE", .tasks },
        .{ "%windir%\\notepad.exe", .editor },
        .{ "%SYSTEMROOT%\\System32\\mspaint.exe", .paint },
        .{ "%system%\\calc", .calculator },
        .{ "C:\\Windows\\explorer.exe", .files },
        .{ "control.exe", .settings },
        .{ "SndRec32.exe", .recorder },
        .{ "SoundRecorder.exe", .recorder },
        .{ "Magnify.exe", .magnifier },
    }) |case| try testing.expectEqual(case[1], roleFor(case[0]).?);
    for ([_]Bytes{
        "..\\taskmgr.exe",                 "C:\\temp\\notepad.exe", "C:calc.exe",             "C:\\Windows.old\\explorer.exe",
        "D:\\Windows\\system32\\calc.exe", "%TEMP%\\mspaint.exe",   "%system%\\..\\calc.exe", "\\\\host\\Windows\\System32\\SndVol.exe",
        "/tmp/control",                    "Z:\\tmp\\taskmgr.exe",  "calc.exe.bat",           "cmd.exe",
        "powershell",                      "wscript.exe",           "shutdown",               "rundll32.exe",
        "taskkill",                        "regedit.exe",
    }) |name| try testing.expect(roleFor(name) == null);
}

test "Windows mappings reject switches, documents and unknown Explorer destinations before lookup" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const env = Environ.init(a);
    for ([_]struct { Bytes, Bytes }{
        .{ "calc", "--help" },                                       .{ "notepad", "/etc/passwd" },  .{ "mspaint", "Z:\\tmp\\image.png" },
        .{ "control", "evil.cpl" },                                  .{ "explorer", "" },            .{ "explorer", "--launch" },
        .{ "explorer", "::{208D2C60-3AEA-1069-A2D7-08002B30309D}" }, .{ "explorer", "file:///etc" }, .{ "explorer", "trash:///" },
        .{ "explorer", "\\\\host\\share" },                          .{ "explorer", "/tmp/.." },
    }) |case| try testing.expectError(error.InvalidArguments, resolve(testing.io, a, &env, null, case[0], &.{case[1]}));
    try testing.expect(try resolve(testing.io, a, &env, null, "cmd.exe", &.{"/c"}) == null);
}

test "Windows volume prefers the installed desktop panel, with fixed argv and no PATH search" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Environ.init(a);
    try env.put("XDG_CURRENT_DESKTOP", "ubuntu:GNOME");
    try env.put("PATH", "/tmp");
    const req = (try request(io, a, &env, null, "SndVol32.exe", &.{})).?;
    try tmp.dir.writeFile(io, .{ .sub_path = "gnome-control-center", .data = "" });
    try testing.expect(try req.argv(io, &env, tmp.dir) == null);
    try tmp.dir.writeFile(io, .{ .sub_path = "pavucontrol", .data = "", .flags = .{ .permissions = .executable_file } });
    const fallback = (try req.argv(io, &env, tmp.dir)).?;
    try testing.expectEqual(1, fallback.len);
    try testing.expectEqualStrings("/usr/bin/pavucontrol", fallback[0]);
    try tmp.dir.deleteFile(io, "gnome-control-center");
    try tmp.dir.writeFile(io, .{ .sub_path = "gnome-control-center", .data = "", .flags = .{ .permissions = .executable_file } });
    const panel = (try req.argv(io, &env, tmp.dir)).?;
    try testing.expectEqual(2, panel.len);
    try testing.expectEqualStrings("/usr/bin/gnome-control-center", panel[0]);
    try testing.expectEqualStrings("sound", panel[1]);
}

test "Paint can use GIMP or Krita alone but prefers a lightweight drawing tool" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    const env = Environ.init(testing.allocator);
    const req = (try request(io, testing.allocator, &env, null, "mspaint.exe", &.{})).?;
    for ([_]Bytes{ "gimp", "krita" }) |exe| {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(io, .{ .sub_path = exe, .data = "", .flags = .{ .permissions = .executable_file } });
        const fallback = (try req.argv(io, &env, tmp.dir)).?;
        try testing.expectEqualStrings(exe, Dir.path.basename(fallback[0]));
        try tmp.dir.writeFile(io, .{ .sub_path = "pinta", .data = "", .flags = .{ .permissions = .executable_file } });
        const preferred = (try req.argv(io, &env, tmp.dir)).?;
        try testing.expectEqualStrings("/usr/bin/pinta", preferred[0]);
    }
}

test "Explorer maps only local directories and the known Taromati2 namespace IDs" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var env = Environ.init(a);
    const home = try tmp.dir.realPathFileAlloc(io, ".", a);
    try env.put("HOME", home);
    try tmp.dir.createDirPath(io, "My 文档");
    try tmp.dir.createDirPath(io, ".config");
    try tmp.dir.writeFile(io, .{ .sub_path = ".config/user-dirs.dirs", .data = "XDG_DOCUMENTS_DIR=\"$HOME/My 文档\"\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "document.txt", .data = "not a folder" });
    const folder = try a.print("{s}/My 文档", .{home});
    const dos = try a.print("Z:{s}/My", .{home});
    std.mem.replaceScalar(u8, dos, '/', '\\');
    for ([_][]const Bytes{ &.{folder}, &.{ dos, "文档" }, &.{"::{450D8FBA-AD25-11D0-98A8-0800361B1103}"} }) |args| {
        const target = (try resolve(io, a, &env, null, "explorer", args)).?;
        try testing.expectEqualStrings(folder, target.file_manager);
    }
    try testing.expectError(error.InvalidArguments, resolve(io, a, &env, null, "explorer", &.{try a.print("{s}/document.txt", .{home})}));
    const pc = "::{20D04FE0-3AEA-1069-A2D8-08002B30309D}";
    const root = (try resolve(io, a, &env, null, "explorer", &.{pc})).?;
    try testing.expectEqualStrings("/", root.file_manager);
    const trash = (try resolve(io, a, &env, null, "explorer", &.{"::{645FF040-5081-101B-9F08-00AA002F954E}"})).?;
    try testing.expectEqualStrings("trash:///", trash.file_manager);
    const panel = (try request(io, a, &env, null, "explorer", &.{pc ++ "\\::{21EC2020-3AEA-1069-A2DD-08002B30309D}"})).?;
    try testing.expectEqual(Role.settings, panel.role);
}
