const std = @import("std");
const wrapper = @import("wrapper.zig");

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len != 4 or !std.mem.eql(u8, args[1], "__wrapper")) return error.ExpectedWrapperInvocation;
    try wrapper.run(init.io, init.gpa, args[2], args[3]);
}
