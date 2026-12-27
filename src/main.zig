const std = @import("std");
const yassp = @import("yassp");

pub fn main(init: std.process.Init) u8 {
    return run(init) catch |err| {
        std.log.err("{t}", .{err});
        return 1;
    };
}

fn run(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);
    const io = init.io;
    if (@import("builtin").os.tag == .windows and args.len == 2) {
        const startup = std.mem.eql(u8, args[1], "__statusboot");
        if (startup or std.mem.eql(u8, args[1], "__statusfeed")) {
            try yassp.statusfeed.worker(io, arena, startup);
            return 0;
        }
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "__web")) {
        try yassp.web_transport.worker(io, arena);
        return 0;
    }
    if (args.len == 2 and std.mem.eql(u8, args[1], "__http")) {
        try yassp.explorer_http.worker(io, arena);
        return 0;
    }
    if (args.len > 1 and std.mem.eql(u8, args[1], "__wrapper")) {
        if (args.len != 4) return error.ExpectedWrapperInvocation;
        try yassp.wrapper.run(io, init.gpa, args[2], args[3]);
        return 0;
    }
    if (args.len > 1 and std.mem.eql(u8, args[1], "__ghost")) {
        if (args.len != 3) return error.MissingGhost;
        try yassp.worker.run(io, init.gpa, try std.process.executablePathAlloc(io, arena), args[2]);
        return 0;
    }
    if (args.len > 1 and std.mem.eql(u8, args[1], "__live")) {
        if (args.len != 3) return error.MissingGhost;
        try yassp.resident.run(io, init.gpa, try std.process.executablePathAlloc(io, arena), args[2]);
        return 0;
    }
    if (args.len == 1 or yassp.nar.isArchive(args[1]) or std.ascii.startsWithIgnoreCase(args[1], "x-ukagaka-link:") or (std.mem.startsWith(u8, args[1], "--") and !std.mem.eql(u8, args[1], "--help"))) {
        return yassp.app.launch(io, init.gpa, arena, init.environ_map, try std.process.executablePathAlloc(io, arena), args[1..]);
    }
    if (std.mem.eql(u8, args[1], "preview") or (std.mem.eql(u8, args[1], "balloon") and
        for (args[2..]) |arg| {
            if (std.mem.eql(u8, arg, "--preview")) break true;
        } else false))
    {
        const exe = try std.process.executablePathAlloc(io, arena);
        // Read-only previews follow the same profile aliases as normal launch.
        // A missing home or profile must not prevent displaying a local image.
        const dir = yassp.library.dataLocation(io, arena, exe, init.environ_map) catch |err| switch (err) {
            error.InvalidDataRoot => "",
            else => return err,
        };
        const base = if (dir.len != 0) std.Io.Dir.realPathFileAbsoluteAlloc(io, dir, arena) catch |err| switch (err) {
            error.FileNotFound, error.NotDir, error.AccessDenied, error.PermissionDenied => "",
            else => return err,
        } else "";
        _ = try yassp.app.loadLanguage(io, arena, exe, base);
    }
    var buffer: [8192]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &buffer);
    const status = try yassp.cli.run(io, init.gpa, arena, args[1..], &out.interface);
    try out.interface.flush();
    return status;
}
