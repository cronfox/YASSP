const std = @import("std");
const builtin = @import("builtin");
const Bytes = []const u8;
const windows = builtin.os.tag == .windows;

extern "kernel32" fn GlobalAlloc(u32, usize) callconv(.winapi) ?[*]u8;
extern "kernel32" fn GlobalFree([*]u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn WriteFile(*anyopaque, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;

fn allocate(data: Bytes) ?[*]u8 {
    const ptr: [*]u8 = if (windows)
        GlobalAlloc(0, data.len + 1) orelse return null
    else
        @ptrCast(std.c.malloc(data.len + 1) orelse return null);
    @memcpy(ptr[0..data.len], data);
    ptr[data.len] = 0;
    return ptr;
}

fn release(ptr: [*]u8) void {
    if (windows) _ = GlobalFree(ptr) else std.c.free(@ptrCast(ptr));
}

var state: enum { unloaded, loaded, saori } = .unloaded;

fn initialize(ptr: [*]u8, size: c_long, utf8: bool) c_int {
    defer release(ptr);
    if (size <= 0 or state != .unloaded) return 0;
    const path = ptr[0..@intCast(size)];
    if (!std.Io.Dir.path.isAbsolute(path) or path[path.len - 1] != std.Io.Dir.path.sep) return 0;
    if (utf8 and !std.unicode.utf8ValidateSlice(path)) return 0;
    state = .loaded;
    return 1;
}

export fn loadu(ptr: [*]u8, size: c_long) callconv(.c) c_int {
    return initialize(ptr, size, true);
}

export fn load(ptr: [*]u8, size: c_long) callconv(.c) c_int {
    return initialize(ptr, size, false);
}

export fn unload() callconv(.c) c_int {
    state = .unloaded;
    return 1;
}

const ok = "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nSender: YASSPFixture\r\n";
const empty = "SHIORI/3.0 204 No Content\r\nCharset: UTF-8\r\nSender: YASSPFixture\r\n\r\n";
const bad = "SHIORI/3.0 400 Bad Request\r\nCharset: UTF-8\r\nSender: YASSPFixture\r\n\r\n";
const headline = "HEADLINE/2.0 200 OK\r\nCharset: UTF-8\r\n";

fn answer(data: Bytes, via_execute: bool) Bytes {
    const end = std.mem.find(u8, data, "\r\n\r\n") orelse return bad;
    var lines = std.mem.splitSequence(u8, data[0..end], "\r\n");
    const command = lines.first();
    if (std.mem.eql(u8, command, "GET Version HEADLINE/2.0")) {
        return if (via_execute)
            headline ++ "Value: YASSPFixture execute 1.0\r\n\r\n"
        else
            headline ++ "Value: YASSPFixture request 1.0\r\n\r\n";
    }
    if (std.mem.eql(u8, command, "GET Headline HEADLINE/2.0"))
        return headline ++ "Headline: Fixture first\r\nHeadline: Fixture second\r\n\r\n";
    if (std.mem.eql(u8, command, "GET PLUGIN/2.0"))
        return "PLUGIN/2.0 200 OK\r\nCharset: UTF-8\r\nEvent: OnFixture\r\nReference0: plugin\r\n\r\n";
    if (std.mem.eql(u8, command, "NOTIFY PLUGIN/2.0"))
        return "PLUGIN/2.0 204 No Content\r\nCharset: UTF-8\r\n\r\n";
    const saori_ok = "SAORI/1.0 200 OK\r\nCharset: UTF-8\r\nResult: fixture\r\n\r\n";
    if (std.mem.eql(u8, command, "GET Version SAORI/1.0")) {
        state = .saori;
        return saori_ok;
    }
    if (std.mem.eql(u8, command, "EXECUTE SAORI/1.0"))
        return if (state == .saori) saori_ok else "SAORI/1.0 400 Bad Request\r\nCharset: UTF-8\r\n\r\n";
    if (std.mem.eql(u8, command, "NOTIFY SHIORI/3.0")) return empty;
    if (!std.mem.eql(u8, command, "GET SHIORI/3.0")) return bad;

    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, "ID: ")) continue;
        const id = line[4..];
        if (std.mem.eql(u8, id, "OnFixtureExit")) std.process.exit(73);
        if (std.mem.eql(u8, id, "OnBoot")) return ok ++ "Value: \\0Fixture boot\\e\r\n\r\n";
        if (std.mem.eql(u8, id, "OnFixture")) return ok ++ "Value: \\0Fixture event\\e\r\nX-SSTP-PassThru-Fixture: ok\r\n\r\n";
        if (std.mem.eql(u8, id, "OnFixtureError"))
            return "SHIORI/3.0 500 Internal Server Error\r\nCharset: UTF-8\r\nSender: YASSPFixture\r\n\r\n";
        if (std.mem.eql(u8, id, "OnFixtureNoise")) {
            const text = "module diagnostic\n";
            if (windows) {
                var written: u32 = 0;
                _ = WriteFile(std.Io.File.stdout().handle, text, text.len, &written, null);
            } else {
                _ = std.c.write(1, text, text.len);
            }
            return ok ++ "Value: \\0Fixture noise\\e\r\n\r\n";
        }
        return empty;
    }
    return bad;
}

fn respond(ptr: [*]u8, size: *c_long, via_execute: bool) ?[*]u8 {
    defer release(ptr);
    if (state == .unloaded or size.* < 0) return null;
    const reply = answer(ptr[0..@intCast(size.*)], via_execute);
    size.* = @intCast(reply.len);
    return allocate(reply);
}

export fn request(ptr: [*]u8, size: *c_long) callconv(.c) ?[*]u8 {
    return respond(ptr, size, false);
}

export fn execute(ptr: [*]u8, size: *c_long) callconv(.c) ?[*]u8 {
    return respond(ptr, size, true);
}

test "fixture respects explicit byte lengths, exact event names and unload" {
    const directory = if (builtin.os.tag == .windows) "C:\\fixture\\" else "/fixture/";
    try std.testing.expectEqual(@as(c_int, 1), loadu(allocate(directory) orelse return error.OutOfMemory, directory.len));
    const input = "GET SHIORI/3.0\r\nReference0: OnFixtureExit\r\nID: OnBoot\r\n\r\n";
    var size: c_long = input.len;
    const result = request(allocate(input) orelse return error.OutOfMemory, &size) orelse return error.NoResult;
    defer release(result);
    try std.testing.expectEqualStrings("SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nSender: YASSPFixture\r\nValue: \\0Fixture boot\\e\r\n\r\n", result[0..@intCast(size)]);
    try std.testing.expectEqual(@as(c_int, 1), unload());
    size = input.len;
    try std.testing.expect(request(allocate(input) orelse return error.OutOfMemory, &size) == null);
}

test "SAORI requires version negotiation per load and handles explicit version queries" {
    const dir = if (windows) "C:\\fixture\\" else "/fixture/";
    const execute_request = "EXECUTE SAORI/1.0\r\nArgument0: test\r\n\r\n";
    const version = "GET Version SAORI/1.0\r\n\r\n";
    const success = "SAORI/1.0 200 OK\r\nCharset: UTF-8\r\nResult: fixture\r\n\r\n";
    for (0..2) |_| {
        try std.testing.expectEqual(@as(c_int, 1), loadu(allocate(dir) orelse return error.OutOfMemory, dir.len));
        defer _ = unload();
        for ([_]struct { Bytes, Bytes }{
            .{ execute_request, "SAORI/1.0 400 Bad Request\r\nCharset: UTF-8\r\n\r\n" },
            .{ version, success },
            .{ version, success },
            .{ execute_request, success },
        }) |case| {
            var size: c_long = @intCast(case[0].len);
            const result = request(allocate(case[0]) orelse return error.OutOfMemory, &size) orelse return error.NoResult;
            defer release(result);
            try std.testing.expectEqualStrings(case[1], result[0..@intCast(size)]);
        }
    }
}
