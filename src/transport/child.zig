//! Linux subprocesses with private pipes. Zig 0.17.1's Threaded POSIX spawn
//! loses both parent ends and the PID on exec failure. posix_spawn owns the
//! child until successful exec; we own all pipe descriptors until then.
const std = @import("std");
const builtin = @import("builtin");
const Io = std.Io;
const Bytes = []const u8;
const Argv = [*:null]const ?[*:0]const u8;

pub const EnvOverride = struct { key: Bytes, value: Bytes };

pub const Options = struct {
    /// Pinned image for an argv[0] alias. Never resolved via PATH.
    executable: ?Bytes = null,
    cwd: ?Bytes = null,
    env_override: ?EnvOverride = null,
    search_path: bool = false,
    new_process_group: bool = false,
    inherit_stderr: bool = false,
    /// Borrow a seekable file as stdin instead of creating an input pipe.
    stdin_file: ?Io.File = null,
};

// Linux <spawn.h>, not the Darwin ABI exposed by std.c. glibc and musl
// reserve 64 trailing bytes in both records. Only libc accesses the fields.
const Actions = extern struct { reserved: [2]c_int, actions: ?*anyopaque, pad: [16]c_int };
const Attributes = extern struct {
    flags: if (builtin.target.isGnuLibC()) c_short else c_int,
    pgroup: std.posix.pid_t,
    sigdefault: std.c.sigset_t,
    sigmask: std.c.sigset_t,
    priority: c_int,
    policy: c_int,
    reserved: [16]c_int,
};
const set_pgroup = 0x02;

extern "c" fn posix_spawn_file_actions_init(*Actions) c_int;
extern "c" fn posix_spawn_file_actions_destroy(*Actions) c_int;
extern "c" fn posix_spawn_file_actions_addchdir_np(*Actions, [*:0]const u8) c_int;
extern "c" fn posix_spawn_file_actions_adddup2(*Actions, c_int, c_int) c_int;
extern "c" fn posix_spawn_file_actions_addopen(*Actions, c_int, [*:0]const u8, c_int, std.posix.mode_t) c_int;
extern "c" fn posix_spawnattr_init(*Attributes) c_int;
extern "c" fn posix_spawnattr_destroy(*Attributes) c_int;
extern "c" fn posix_spawnattr_setpgroup(*Attributes, std.posix.pid_t) c_int;
extern "c" fn posix_spawnattr_setflags(*Attributes, c_short) c_int;
extern "c" fn posix_spawn(*std.posix.pid_t, [*:0]const u8, *const Actions, ?*const Attributes, Argv, Argv) c_int;
extern "c" fn posix_spawnp(*std.posix.pid_t, [*:0]const u8, *const Actions, ?*const Attributes, Argv, Argv) c_int;

fn check(rc: c_int) !void {
    const e: std.posix.E = @fromBackingInt(@intCast(rc));
    return switch (e) {
        .SUCCESS => {},
        .NOENT => error.FileNotFound,
        .ACCES, .PERM => error.AccessDenied,
        .NOEXEC, .LIBBAD => error.InvalidExe,
        .NOTDIR => error.NotDir,
        .TXTBSY => error.FileBusy,
        .LOOP => error.SymLinkLoop,
        .NAMETOOLONG => error.NameTooLong,
        .@"2BIG" => error.ArgumentListTooLong,
        .AGAIN, .NOMEM => error.SystemResources,
        .MFILE => error.ProcessFdQuotaExceeded,
        .NFILE => error.SystemFdQuotaExceeded,
        else => std.posix.unexpectedErrno(e),
    };
}

// posix_spawn borrows envp until it returns. Only the pointer table and the
// replacement entry belong to the spawn arena; all other strings are shared.
fn environment(arena: std.mem.Allocator, override: ?EnvOverride) !Argv {
    const inherited: Argv = @ptrCast(std.c.environ);
    const change = override orelse return inherited;
    if (change.key.len == 0 or std.mem.findAny(u8, change.key, "=\x00") != null or
        std.mem.findScalar(u8, change.value, 0) != null) return error.InvalidArgument;

    const entry = try std.mem.concatWithSentinel(arena, u8, &.{ change.key, "=", change.value }, 0);
    const prefix = entry[0 .. change.key.len + 1];
    const source = std.mem.span(inherited);
    const envp = try arena.alloc(?[*:0]const u8, source.len + 2);
    var n: usize = 0;
    for (source) |item| {
        if (std.mem.startsWith(u8, std.mem.span(item.?), prefix)) continue;
        envp[n] = item;
        n += 1;
    }
    envp[n] = entry.ptr;
    envp[n + 1] = null;
    return envp[0 .. n + 1 :null].ptr;
}

pub fn spawn(allocator: std.mem.Allocator, argv: []const Bytes, options: Options) !std.process.Child {
    if (argv.len == 0 or argv[0].len == 0) return error.InvalidArgument;
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const args = try a.allocSentinel(?[*:0]const u8, argv.len, null);
    for (args, argv) |*z, arg| {
        if (std.mem.findScalar(u8, arg, 0) != null) return error.InvalidArgument;
        z.* = (try a.dupeSentinel(u8, arg, 0)).ptr;
    }

    const executable = if (options.executable) |image| blk: {
        if (options.search_path or !std.fs.path.isAbsolute(image) or std.mem.findScalar(u8, image, 0) != null) return error.InvalidArgument;
        break :blk (try a.dupeSentinel(u8, image, 0)).ptr;
    } else args[0].?;
    const envp = try environment(a, options.env_override);
    var attrs: Attributes = undefined;
    if (options.new_process_group) try check(posix_spawnattr_init(&attrs));
    defer if (options.new_process_group) {
        _ = posix_spawnattr_destroy(&attrs);
    };
    if (options.new_process_group) {
        try check(posix_spawnattr_setpgroup(&attrs, 0));
        try check(posix_spawnattr_setflags(&attrs, set_pgroup));
    }
    var actions: Actions = undefined;
    try check(posix_spawn_file_actions_init(&actions));
    defer _ = posix_spawn_file_actions_destroy(&actions);
    if (options.cwd) |cwd| {
        if (std.mem.findScalar(u8, cwd, 0) != null) return error.InvalidDirectory;
        // Generic GNU targets can link against headers predating glibc 2.29.
        const chdir: *const @TypeOf(posix_spawn_file_actions_addchdir_np) = if (builtin.target.isGnuLibC())
            @ptrCast(@alignCast(std.c.dlsym(null, "posix_spawn_file_actions_addchdir_np") orelse return error.OperationUnsupported))
        else
            &posix_spawn_file_actions_addchdir_np;
        try check(chdir(&actions, (try a.dupeSentinel(u8, cwd, 0)).ptr));
    }

    const input = if (options.stdin_file == null) try Io.Threaded.pipe2(.{ .CLOEXEC = true }) else null;
    defer if (input) |fds| Io.Threaded.closeFd(fds[0]);
    errdefer if (input) |fds| Io.Threaded.closeFd(fds[1]);
    const output = try Io.Threaded.pipe2(.{ .CLOEXEC = true });
    defer Io.Threaded.closeFd(output[1]);
    errdefer Io.Threaded.closeFd(output[0]);
    const stdin = if (input) |fds| fds[0] else options.stdin_file.?.handle;
    try check(posix_spawn_file_actions_adddup2(&actions, stdin, 0));
    try check(posix_spawn_file_actions_adddup2(&actions, output[1], 1));
    if (!options.inherit_stderr)
        try check(posix_spawn_file_actions_addopen(&actions, 2, "/dev/null", @bitCast(std.posix.O{ .ACCMODE = .WRONLY }), 0));

    const launch = if (options.search_path) &posix_spawnp else &posix_spawn;
    var pid: std.posix.pid_t = undefined;
    try check(launch(&pid, executable, &actions, if (options.new_process_group) &attrs else null, args.ptr, envp));
    return .{
        .id = pid,
        .thread_handle = {},
        .stdin = if (input) |fds| .{ .handle = fds[1], .flags = .{ .nonblocking = false } } else null,
        .stdout = .{ .handle = output[0], .flags = .{ .nonblocking = false } },
        .stderr = null,
        .request_resource_usage_statistics = false,
    };
}
