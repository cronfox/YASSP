const std = @import("std");
const builtin = @import("builtin");
const transport = @import("shiori_transport");
const Io = std.Io;
const testing = std.testing;
const win = std.os.windows;
const poll_interval: Io.Duration = .fromMilliseconds(10);
const Client = @This();

io: Io,
expires: u64,

pub const Error = Io.Cancelable || Io.Timeout.Error || error{UnknownStatus};

// The interpreter may be waiting on SHIORI. Enforce the same monotonic
// deadline here before each command and while the process is running.
fn check(self: Client) Error!void {
    try self.io.checkCancel();
    if (Io.Clock.awake.now(self.io).toMilliseconds() >= self.expires) return error.Timeout;
}

pub const Reply = struct { ok: bool = false, text: []const u8 = "" };

/// Linux: use the transport's posix_spawn, which retains ownership on exec failure.
pub fn run(self: Client, argv: []const []const u8, buffer: []u8) Error!Reply {
    try self.check();
    if (argv.len == 0 or !std.fs.path.isAbsolute(argv[0])) return .{};
    const child = transport.process.spawn(std.heap.c_allocator, argv, .{}) catch return .{};
    return self.waitLinux(child, buffer);
}

fn terminateLinux(io: Io, pid: std.posix.pid_t) void {
    const linux = std.os.linux;
    const old = io.swapCancelProtection(.blocked);
    defer _ = io.swapCancelProtection(old);
    var status: i32 = undefined;
    // Give chronyc a chance to unlink its private Unix socket on SIGTERM.
    if (linux.errno(linux.kill(pid, .TERM)) == .SUCCESS) {
        for (0..4) |_| {
            io.sleep(poll_interval, .awake) catch unreachable;
            const rc = linux.waitpid(pid, &status, linux.W.NOHANG);
            if (rc == @as(usize, @intCast(pid)) or linux.errno(rc) == .CHILD) return;
        }
    }
    _ = linux.kill(pid, .KILL);
    while (linux.errno(linux.waitpid(pid, &status, 0)) == .INTR) {}
}

fn waitLinux(self: Client, child: std.process.Child, buffer: []u8) Error!Reply {
    const io = self.io;
    const linux = std.os.linux;
    const pid = child.id.?;
    child.stdin.?.close(io);
    defer child.stdout.?.close(io);

    // Threaded.Child.wait releases the PID even when interrupted by cancellation.
    // Only this worker consumes the status, and it never signals a reaped PID.
    var owned = true;
    var status: i32 = undefined;
    defer if (owned) terminateLinux(io, pid);
    while (true) {
        try self.check();
        const rc = linux.waitpid(pid, &status, linux.W.NOHANG);
        switch (linux.errno(rc)) {
            .SUCCESS => if (rc != 0) {
                owned = false;
                if (!linux.W.IFEXITED(@bitCast(status))) return error.UnknownStatus;
                break;
            },
            .INTR => continue,
            .CHILD => {
                owned = false;
                return error.UnknownStatus;
            },
            else => return error.UnknownStatus,
        }
        try io.sleep(poll_interval, .awake);
    }

    // The fixed commands print at most a status line or three properties.
    // Never wait for EOF from a descendant or interpret truncated output.
    var fds = [_]linux.pollfd{.{ .fd = child.stdout.?.handle, .events = linux.POLL.IN }};
    if (linux.poll(&fds, 1, 0) != 1) return error.UnknownStatus;
    const n = if (fds[0].revents & linux.POLL.IN != 0) linux.read(fds[0].fd, buffer.ptr, buffer.len) else 0;
    if (n >= buffer.len) return error.UnknownStatus;
    return .{ .ok = status == 0, .text = buffer[0..n] };
}

extern "kernel32" fn GetSystemDirectoryW([*]u16, u32) callconv(.winapi) u32;

pub fn requestWindows(self: Client) Error!bool {
    try self.check();
    // Use the public API rather than reading the CSRSS mapping under Wine.
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    const suffix = wide("\\w32tm.exe");
    var image: [win.MAX_PATH]u16 = undefined;
    const n = GetSystemDirectoryW(&image, image.len);
    if (n == 0 or n >= image.len - suffix.len) return false;
    @memcpy(image[n..][0..suffix.len], suffix);
    image[n + suffix.len] = 0;

    // Pin lpApplicationName: Zig's Windows spawn can try PATHEXT siblings.
    var cmd = wide("w32tm.exe /resync").*;
    var startup = std.mem.zeroes(win.STARTUPINFOW);
    startup.cb = @sizeOf(win.STARTUPINFOW);
    var proc: win.PROCESS.INFORMATION = undefined;
    if (!win.kernel32.CreateProcessW(image[0 .. n + suffix.len :0].ptr, &cmd, null, null, .FALSE, .{
        .create_no_window = true,
    }, null, null, &startup, &proc).toBool()) return false;
    win.CloseHandle(proc.hThread);
    defer win.CloseHandle(proc.hProcess);
    return self.waitWindows(proc.hProcess);
}

fn waitWindows(self: Client, handle: win.HANDLE) Error!bool {
    var running = true;
    defer if (running) {
        _ = win.ntdll.NtTerminateProcess(handle, .UNSUCCESSFUL);
        _ = win.ntdll.NtWaitForSingleObject(handle, .FALSE, null);
    };

    const zero: win.LARGE_INTEGER = 0;
    while (true) {
        try self.check();
        switch (win.ntdll.NtWaitForSingleObject(handle, .FALSE, &zero)) {
            .SUCCESS => break,
            .TIMEOUT => try self.io.sleep(poll_interval, .awake),
            else => return error.UnknownStatus,
        }
    }
    running = false;
    // Child.Term.exited truncates the 32-bit Windows status to u8.
    var info: win.PROCESS.BASIC_INFORMATION = undefined;
    if (win.ntdll.NtQueryInformationProcess(handle, .BasicInformation, &info, @sizeOf(@TypeOf(info)), null) != .SUCCESS)
        return error.UnknownStatus;
    // An exception after submission is not a rejection by W32Time.
    if (@backingInt(info.ExitStatus) >= 0xc0000000 or info.ExitStatus == .BREAKPOINT or info.ExitStatus == .SINGLE_STEP)
        return error.UnknownStatus;
    return info.ExitStatus == .SUCCESS;
}

test "SNTP Windows command distinguishes exit 256 from success" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    // Start this test image suspended; no application code or time utility runs.
    const client: Client = .{ .io = testing.io, .expires = std.math.maxInt(u64) };
    const image = win.peb().ProcessParameters.ImagePathName.sliceZ();
    for ([_]u32{ 0, 256, 0xc0000005 }) |code| {
        var startup = std.mem.zeroes(win.STARTUPINFOW);
        startup.cb = @sizeOf(win.STARTUPINFOW);
        var proc: win.PROCESS.INFORMATION = undefined;
        try testing.expect(win.kernel32.CreateProcessW(image.ptr, null, null, null, .FALSE, .{
            .create_no_window = true,
            .create_suspended = true,
        }, null, null, &startup, &proc).toBool());
        defer win.CloseHandle(proc.hThread);
        defer win.CloseHandle(proc.hProcess);
        try testing.expect(win.ntdll.NtTerminateProcess(proc.hProcess, @fromBackingInt(code)) == .SUCCESS);
        if (code == 0xc0000005) {
            try testing.expectError(error.UnknownStatus, client.waitWindows(proc.hProcess));
        } else try testing.expectEqual(code == 0, try client.waitWindows(proc.hProcess));
    }
}

test "SNTP command requires a successful exit and never searches PATH" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const client: Client = .{ .io = testing.io, .expires = std.math.maxInt(u64) };
    var buf: [128]u8 = undefined;
    const success = try client.run(&.{ "/bin/echo", "200 OK" }, &buf);
    try testing.expect(success.ok);
    try testing.expectEqualStrings("200 OK\n", success.text);
    try testing.expect(!(try client.run(&.{"/bin/false"}, &buf)).ok);
    try testing.expect(!(try client.run(&.{"/dev/null/unavailable"}, &buf)).ok);
    try testing.expect(!(try client.run(&.{"true"}, &buf)).ok);
    const expired: Client = .{ .io = testing.io, .expires = 0 };
    try testing.expectError(error.Timeout, expired.run(&.{"/dev/null/unavailable"}, &buf));
}

test "SNTP cancellation reaps the running command before returning" {
    if (builtin.os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var child = try transport.process.spawn(testing.allocator, &.{ "/bin/sleep", "5" }, .{});
    const pid = child.id.?;
    const client: Client = .{ .io = io, .expires = std.math.maxInt(u64) };
    var buf: [128]u8 = undefined;
    var work = io.concurrent(waitLinux, .{ client, child, &buf }) catch |err| {
        child.kill(io);
        return err;
    };
    try testing.expectError(error.Canceled, work.cancel(io));
    var status: i32 = undefined;
    const linux = std.os.linux;
    try testing.expectEqual(linux.E.CHILD, linux.errno(linux.waitpid(pid, &status, linux.W.NOHANG)));
}
