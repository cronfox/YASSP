const std = @import("std");
const ghost = @import("ghost.zig");
const protocol = @import("protocol.zig");
const ipc = @import("ipc.zig");
const wrapper = @import("wrapper.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const Instance = struct {
    io: Io,
    client: ipc.Client,

    fn forward(context: *anyopaque, arena: Allocator, input: Bytes) !Bytes {
        const self: *Instance = @ptrCast(@alignCast(context));
        return response(try self.client.call(self.io, arena, .request, input));
    }
};

fn response(frame: ipc.Frame) !Bytes {
    if (frame.kind == .failure) {
        std.log.err("child: {s}", .{frame.payload});
        if (std.mem.eql(u8, frame.payload, "InvalidShioriResponse")) return error.InvalidShioriResponse;
        if (std.mem.eql(u8, frame.payload, "Timeout")) return error.Timeout;
        return error.ChildRequestFailed;
    }
    return frame.payload;
}

/// Short-lived diagnostic sessions return raw replies. The resident application
/// owns its own roster, event loop and server lifetimes.
pub const Supervisor = struct {
    io: Io,
    instances: []Instance,
    failed: usize,

    pub fn start(io: Io, arena: Allocator, exe: Bytes, roots: []const Bytes) !Supervisor {
        if (roots.len == 0) return error.MissingGhost;
        const instances = try arena.alloc(Instance, roots.len);
        var n: usize = 0;
        for (roots) |root| {
            const g = ghost.load(io, arena, root) catch |err| {
                std.log.err("cannot load {s}: {t}", .{ root, err });
                continue;
            };
            const argv = [_]Bytes{ exe, "__ghost", g.root };
            const client = ipc.Client.spawnGhost(io, arena, &argv) catch |err| {
                std.log.err("cannot start {s}: {t}", .{ g.name, err });
                continue;
            };
            instances[n] = .{ .io = io, .client = client };
            n += 1;
        }
        if (n == 0) return error.NoGhostStarted;
        return .{ .io = io, .instances = instances[0..n], .failed = roots.len - n };
    }

    pub fn close(self: *Supervisor) void {
        for (self.instances) |*instance| instance.client.close(self.io);
    }

    pub fn bootResponses(self: *const Supervisor, out: *Io.Writer) !void {
        for (self.instances) |*instance| try out.writeAll(instance.client.ready);
    }

    pub fn request(self: *Supervisor, arena: Allocator, index: usize, input: Bytes) !Bytes {
        if (index >= self.instances.len) return error.UnknownGhost;
        return Instance.forward(&self.instances[index], arena, input);
    }

    pub fn snapshot(self: *Supervisor, arena: Allocator, index: usize, surface_id: u32) !Bytes {
        if (index >= self.instances.len) return error.UnknownGhost;
        var buf: [10]u8 = undefined;
        const payload = try std.fmt.bufPrint(&buf, "{d}", .{surface_id});
        return response(try self.instances[index].client.call(self.io, arena, .render, payload));
    }
};

test "a mismatched protocol or response cannot be dispatched as a module request" {
    var storage = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer storage.deinit();
    const a = storage.allocator();
    try std.testing.expectError(error.UnexpectedProtocol, validate(a, "plugin", "GET SHIORI/3.0\r\nID: OnBoot\r\n\r\n", false));
    try std.testing.expectError(error.UnexpectedDirection, validate(a, "headline", "HEADLINE/2.0 200 OK\r\n\r\n", false));
    try std.testing.expectError(error.UnexpectedDirection, validate(a, "shiori", "GET SHIORI/3.0\r\nID: OnBoot\r\n\r\n", true));
}

fn validate(arena: Allocator, kind: Bytes, raw: Bytes, is_response: bool) !void {
    const msg = try protocol.parse(arena, raw);
    if (msg.protocol == .sstp or !std.mem.eql(u8, @tagName(msg.protocol), kind)) return error.UnexpectedProtocol;
    if ((msg.status != null) != is_response) return error.UnexpectedDirection;
}

/// Run one trusted module in a separate process, including same-bitness DLLs.
pub fn module(io: Io, arena: Allocator, exe: Bytes, kind: Bytes, path: Bytes, input: Bytes) !Bytes {
    try validate(arena, kind, input, false);
    const dll = try ghost.findModule(io, arena, kind, path);
    var client = try wrapper.spawn(io, arena, arena, exe, kind, dll, null);
    defer client.close(io);
    const reply = try response(try client.call(io, arena, .request, input));
    try validate(arena, kind, reply, true);
    return reply;
}
