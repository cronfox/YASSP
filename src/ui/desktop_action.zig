//! Main-thread handoff of resolved targets. Launch without a shell and never
//! wait for a GUI program to exit on the supervisor's event loop.
const std = @import("std");
const wx = @import("wx.zig");
const action = @import("../desktop/action.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Plan = @import("../desktop/open_file.zig").Plan;
const Environ = std.process.Environ.Map;

const Linux = struct {
    const Strings = [*:null]const ?[*:0]const u8;
    const Api = struct {
        g_get_environ: *const fn () callconv(.c) Strings,
        g_environ_setenv: *const fn (Strings, [*:0]const u8, [*:0]const u8, c_int) callconv(.c) Strings,
        g_strfreev: *const fn (Strings) callconv(.c) void,
        g_spawn_async: *const fn (?[*:0]const u8, Strings, ?Strings, c_uint, ?*anyopaque, ?*anyopaque, ?*c_int, ?*anyopaque) callconv(.c) c_int,
    };

    fn launchFile(io: std.Io, a: Allocator, env: *const Environ, plan: Plan, master: Bytes, prefix: ?Bytes) !void {
        const explorer: *const wx.c.YasspExplorerApi = (try wx.get()).explorer;
        const helper: ?Bytes = switch (plan.kind) {
            .file_manager, .reveal, .text_editor => {
                const mode: action.Mode = switch (plan.kind) {
                    .file_manager => .folder,
                    .reveal => .reveal,
                    .text_editor => .text,
                    else => unreachable,
                };
                const path: [*:0]const u8 = if (plan.path.len == 0) "" else try z(a, plan.path);
                if (explorer.open.?(path, @backingInt(mode)) != 1) return error.OpenFailed;
                return;
            },
            .association => "xdg-open",
            .wine => "wine",
            .native, .mapped => null,
        };
        const api = try @import("../platform/gtk.zig").load(Api);
        const batch = plan.kind == .wine and (std.ascii.endsWithIgnoreCase(plan.path, ".bat") or std.ascii.endsWithIgnoreCase(plan.path, ".cmd"));
        const extra: usize = @as(usize, @intFromBool(helper != null or plan.argv0 != null)) + @intFromBool(batch);
        const argv = try a.allocSentinel(?[*:0]const u8, 1 + extra + plan.args.len, null);
        if (helper) |name| {
            const program = try @import("../ghost.zig").searchPath(io, a, name, env.get("PATH") orelse "/usr/bin:/bin");
            argv[0] = try z(a, program.argv0);
            if (batch) argv[1] = "start";
        }
        if (plan.argv0 != null) argv[0] = try z(a, plan.path);
        argv[extra] = try z(a, plan.argv0 orelse plan.path);
        for (argv[extra + 1 ..], plan.args) |*slot, arg| slot.* = (try a.dupeSentinel(u8, arg, 0)).ptr;
        const cwd = if (plan.kind == .native or plan.kind == .wine) try z(a, master) else null;
        const child_env = if (prefix) |dir| blk: {
            const value = try z(a, dir);
            break :blk api.g_environ_setenv(api.g_get_environ(), "WINEPREFIX", value, 1);
        } else null;
        defer if (child_env) |vars| api.g_strfreev(vars);
        // GLib reaps asynchronous children. Do not let a launched helper
        // retain the supervisor's logs, terminal or private IPC streams.
        const discard_output = (1 << 3) | (1 << 4);
        const file_and_argv_zero: c_uint = if (plan.argv0 != null) 1 << 6 else 0;
        if (api.g_spawn_async(cwd, argv.ptr, child_env, discard_output | file_and_argv_zero, null, null, null, null) == 0) return error.OpenFailed;
    }
};

extern "shell32" fn ShellExecuteW(?*anyopaque, ?[*:0]const u16, [*:0]const u16, ?[*:0]const u16, ?[*:0]const u16, c_int) callconv(.winapi) isize;

pub fn openFile(io: std.Io, a: Allocator, env: *const Environ, plan: Plan, master: Bytes, prefix: ?Bytes) !void {
    if (@import("builtin").os.tag == .linux) return Linux.launchFile(io, a, env, plan, master, prefix);
    if (plan.kind == .association) {
        const file = try std.unicode.utf8ToUtf16LeAllocZ(a, plan.path);
        if (ShellExecuteW(null, std.unicode.utf8ToUtf16LeStringLiteral("open"), file.ptr, null, null, 1) <= 32)
            return error.OpenFailed;
        return;
    }
    const argv = try a.alloc(Bytes, plan.args.len + 1);
    argv[0] = plan.path;
    @memcpy(argv[1..], plan.args);
    const child = try std.process.spawn(io, .{
        .argv = argv,
        .cwd = .{ .path = master },
        .stdin = .ignore,
        .stdout = .ignore,
        .stderr = .ignore,
    });
    std.os.windows.CloseHandle(child.thread_handle);
    std.os.windows.CloseHandle(child.id.?);
}

fn z(a: Allocator, value: Bytes) ![*:0]const u8 {
    if (value.len == 0 or std.mem.findScalar(u8, value, 0) != null) return error.InvalidText;
    return (try a.dupeSentinel(u8, value, 0)).ptr;
}

pub fn launch(a: Allocator, target: action.Target, exe: Bytes, profile: Bytes, name: Bytes) !void {
    const api: *const wx.c.YasspExplorerApi = (try wx.get()).explorer;
    const value = try z(a, target.value);
    if (target.mode == .shortcut) {
        const paths = [_][*:0]const u8{value};
        if (api.shortcut.?(try z(a, exe), try z(a, profile), try z(a, name), &paths, 1, 0) != 1) return error.ShortcutFailed;
    } else if (api.open.?(value, @backingInt(target.mode)) != 1) return error.OpenFailed;
}
