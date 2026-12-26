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
    var buffer: [8192]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &buffer);
    const status = try yassp.cli.run(io, init.gpa, arena, args[1..], &out.interface);
    try out.interface.flush();
    return status;
}
