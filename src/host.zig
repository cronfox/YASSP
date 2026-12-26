const std = @import("std");
const builtin = @import("builtin");
const ghost = @import("ghost.zig");
const protocol = @import("protocol.zig");
const router = @import("router.zig");
const ipc = @import("ipc.zig");
const socket = @import("socket.zig");
const direct = @import("direct.zig");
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

/// Stable addresses are required by router callbacks. All metadata lives in
/// the caller's arena. Child pipes are closed by close(), not by arena reset.
pub const Supervisor = struct {
    io: Io,
    instances: []Instance,
    targets: []router.Target,
    names: []Bytes,
    failed: usize,

    pub fn start(io: Io, arena: Allocator, exe: Bytes, roots: []const Bytes) !Supervisor {
        if (roots.len == 0) return error.MissingGhost;
        const instances = try arena.alloc(Instance, roots.len);
        const targets = try arena.alloc(router.Target, roots.len);
        const names = try arena.alloc(Bytes, roots.len);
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
            names[n] = g.sakura;
            targets[n] = .{
                .name = g.name,
                .sakura = g.sakura,
                .kero = g.kero,
                .charset = g.charset,
                .context = &instances[n],
                .request = Instance.forward,
            };
            n += 1;
        }
        if (n == 0) return error.NoGhostStarted;
        return .{ .io = io, .instances = instances[0..n], .targets = targets[0..n], .names = names[0..n], .failed = roots.len - n };
    }

    pub fn close(self: *Supervisor) void {
        for (self.instances) |*instance| instance.client.close(self.io);
    }

    pub fn bootResponses(self: *const Supervisor, out: *Io.Writer) !void {
        for (self.instances) |*instance| try out.writeAll(instance.client.ready);
    }

    pub fn request(self: *Supervisor, arena: Allocator, index: usize, input: Bytes) !Bytes {
        if (index >= self.targets.len) return error.UnknownGhost;
        return Instance.forward(&self.instances[index], arena, input);
    }

    pub fn snapshot(self: *Supervisor, arena: Allocator, index: usize, surface_id: u32) !Bytes {
        if (index >= self.instances.len) return error.UnknownGhost;
        var buf: [10]u8 = undefined;
        const payload = try std.fmt.bufPrint(&buf, "{d}", .{surface_id});
        return response(try self.instances[index].client.call(self.io, arena, .render, payload));
    }

    fn viaSocket(context: *anyopaque, arena: Allocator, raw: Bytes) !Bytes {
        const self: *Supervisor = @ptrCast(@alignCast(context));
        return router.route(arena, self.targets, null, raw);
    }

    fn viaWindow(context: *anyopaque, arena: Allocator, index: usize, raw: Bytes) !Bytes {
        const self: *Supervisor = @ptrCast(@alignCast(context));
        return router.route(arena, self.targets, index, raw);
    }

    pub fn serve(self: *Supervisor, gpa: Allocator, port: ?u16, limit: ?usize) !void {
        if (port) |p| {
            return socket.serve(self.io, gpa, p, limit, .{ .context = self, .handle = viaSocket });
        }
        if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
        return direct.serve(self.io, gpa, self.names, limit, self, viaWindow);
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
    const argv = try wrapper.command(io, arena, exe, kind, dll);
    var client = try ipc.Client.spawn(io, arena, argv);
    defer client.close(io);
    const reply = try response(try client.call(io, arena, .request, input));
    try validate(arena, kind, reply, true);
    return reply;
}
