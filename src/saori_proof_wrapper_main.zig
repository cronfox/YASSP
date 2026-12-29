//! Private entry point for the Win32 CPUID proof, never used in release builds.
const std = @import("std");
const ipc = @import("ipc.zig");
const wrapper = @import("wrapper.zig");

const Channel = struct {
    io: std.Io,
    input: std.Io.File,
    output: std.Io.File,
    allocator: std.mem.Allocator,
    busy: bool = false,

    fn query(self: *Channel, input: []const u8, len: *c_long) ![*]u8 {
        try ipc.send(self.io, self.output, .saori_request, input);
        const reply = try ipc.receive(self.io, self.allocator, self.input) orelse return error.ChildDisconnected;
        defer self.allocator.free(reply.payload);
        if (reply.kind != .saori_response) return error.InvalidFrame;
        const ptr = try wrapper.transfer(reply.payload);
        len.* = @intCast(reply.payload.len);
        return ptr;
    }
};

// TLS makes the binding invisible to any other thread created by a DLL.
threadlocal var bound: ?*Channel = null;

export fn yassp_cpuid_request(input: [*]const u8, len: *c_long) callconv(.c) ?[*]u8 {
    const channel = bound orelse return null;
    if (channel.busy or len.* <= 0 or len.* > ipc.max_payload) return null;
    channel.busy = true;
    defer channel.busy = false;
    // A broken nested exchange cannot resume at another outer frame.
    return channel.query(input[0..@intCast(len.*)], len) catch std.process.exit(1);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4 or !std.mem.eql(u8, args[1], "__wrapper")) return error.ExpectedWrapperInvocation;
    if (!std.mem.eql(u8, args[2], "shiori-cpuid-proof")) return wrapper.run(init.io, init.gpa, args[2], args[3]);

    const output = wrapper.protocolOutput(init.io) catch |err| return ipc.send(init.io, .stdout(), .failure, @errorName(err));
    defer output.close(init.io);
    var channel: Channel = .{ .io = init.io, .allocator = init.gpa, .input = .stdin(), .output = output };
    bound = &channel;
    defer bound = null;
    const end = try wrapper.serve(init.io, init.gpa, "shiori", args[3], channel.input, output);
    if (end == .shutdown) try ipc.send(init.io, output, .response, "");
}
