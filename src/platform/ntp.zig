//! Request a fresh measurement from the operating system's configured sources.
//! Success means the service accepted the request, not that it stepped the clock.
const std = @import("std");
const builtin = @import("builtin");
const Client = @import("ntp_command.zig");
const Io = std.Io;

pub fn request(io: Io, expires: u64) Client.Error!bool {
    if (builtin.is_test) return false;
    const client: Client = .{ .io = io, .expires = expires };
    return switch (builtin.os.tag) {
        .windows => client.requestWindows(),
        .linux => requestLinux(client),
        else => false,
    };
}

const ctl = "/usr/bin/systemctl";
const unit = "systemd-timesyncd.service";

fn invocation(output: []const u8) ?u128 {
    var lines = std.mem.tokenizeScalar(u8, output, '\n');
    var loaded = false;
    var active = false;
    var id: ?u128 = null;
    while (lines.next()) |line| {
        if (std.mem.eql(u8, line, "LoadState=loaded")) loaded = true;
        if (std.mem.eql(u8, line, "ActiveState=active")) active = true;
        if (std.mem.cutPrefix(u8, line, "InvocationID=")) |value| {
            if (value.len == 32) id = std.fmt.parseInt(u128, value, 16) catch null;
        }
    }
    return if (loaded and active and id != 0) id else null;
}

fn requestLinux(client: anytype) Client.Error!bool {
    // Restrict chronyc to the local control socket. A burst leaves the normal
    // polling policy intact; makestep alone would apply an old measurement.
    var buf: [256]u8 = undefined;
    const burst = try client.run(&.{ "/usr/bin/chronyc", "-h", "/run/chrony/chronyd.sock", "burst", "1/2" }, &buf);
    if (burst.ok) return true;
    // A lost reply isn't a rejection: chronyd may already be synchronizing.
    if (std.mem.startsWith(u8, burst.text, "506 ")) return error.UnknownStatus;

    // set-ntp changes policy. try-restart leaves inactive units alone, but
    // also reports success for no-ops, including a unit masked mid-request.
    const show: []const []const u8 = &.{ ctl, "--no-ask-password", "--no-pager", "show", "--property=LoadState,ActiveState,InvocationID", unit };
    const before = try client.run(show, &buf);
    if (!before.ok) return false;
    const old = invocation(before.text) orelse return false;
    const restart = try client.run(&.{ ctl, "--no-ask-password", "try-restart", unit }, &buf);
    if (!restart.ok) return false;
    const after = try client.run(show, &buf);
    if (!after.ok) return error.UnknownStatus;
    const current = invocation(after.text) orelse return false;
    return current != old;
}

test "SNTP Linux distinguishes rejection, lost reply and a no-op restart" {
    const Services = struct {
        const running = "LoadState=loaded\nActiveState=active\nInvocationID=0f129013152949c5b1d62dd86c9aa94e\n";
        burst: Client.Reply = .{},
        state: []const u8 = running,
        restarted: []const u8 = running,
        attempted: bool = false,

        fn run(self: *@This(), argv: []const []const u8, _: []u8) Client.Error!Client.Reply {
            if (std.mem.eql(u8, argv[0], "/usr/bin/chronyc")) return self.burst;
            if (std.mem.eql(u8, argv[argv.len - 2], "try-restart")) {
                self.attempted = true;
                return .{ .ok = true };
            }
            return .{ .ok = true, .text = if (self.attempted) self.restarted else self.state };
        }
    };
    var services: Services = .{ .burst = .{ .ok = true } };
    try std.testing.expect(try requestLinux(&services));
    try std.testing.expect(!services.attempted);
    services = .{ .burst = .{ .text = "506 Cannot talk to daemon\n" } };
    try std.testing.expectError(error.UnknownStatus, requestLinux(&services));
    try std.testing.expect(!services.attempted);
    for ([_][]const u8{
        "LoadState=masked\nActiveState=active\nInvocationID=0f129013152949c5b1d62dd86c9aa94e\n",
        "LoadState=loaded\nActiveState=inactive\nInvocationID=0f129013152949c5b1d62dd86c9aa94e\n",
    }) |state| {
        services = .{ .state = state };
        try std.testing.expect(!try requestLinux(&services));
        try std.testing.expect(!services.attempted);
    }
    services = .{};
    try std.testing.expect(!try requestLinux(&services));
    services = .{
        .burst = .{ .text = "501 Not authorised\n" },
        .restarted = "InvocationID=2cc5e0162e8742a495be6a47504fefbf\nActiveState=active\nLoadState=loaded\n",
    };
    try std.testing.expect(try requestLinux(&services));
}
