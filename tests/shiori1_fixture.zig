//! Original SHIORI/1.x fixture. No request export or dependency on the adapter.
const std = @import("std");
const builtin = @import("builtin");
const Bytes = []const u8;
const Handle = [*]u8;

comptime {
    if (builtin.os.tag != .windows or builtin.cpu.arch != .x86)
        @compileError("SHIORI/1.x fixture requires Win32 i386");
}

extern "kernel32" fn GlobalAlloc(u32, usize) callconv(.winapi) ?Handle;
extern "kernel32" fn GlobalSize(Handle) callconv(.winapi) usize;
extern "kernel32" fn GlobalFree(Handle) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetEnvironmentVariableA([*:0]const u8, [*]u8, u32) callconv(.winapi) u32;
extern "kernel32" fn WriteFile(*anyopaque, [*]const u8, u32, *u32, ?*anyopaque) callconv(.winapi) c_int;

var phase: enum { fresh, versioned, loaded } = .fresh;

// Deliberately noisy: these writes must never reach the SHIORI-EXE stream.
fn noise(data: Bytes) void {
    var written: u32 = 0;
    _ = WriteFile(std.Io.File.stdout().handle, data.ptr, @intCast(data.len), &written, null);
}

fn trace(comptime name: Bytes) void {
    noise("legacy-fixture:" ++ name ++ "\r\n");
}

fn take(h: Handle, size: c_long) Bytes {
    if (size <= 0 or size > GlobalSize(h)) return "";
    return h[0..@intCast(size)];
}

fn release(h: Handle) void {
    if (GlobalFree(h) != null) trace("badhandle");
}

fn result(size: *c_long, data: Bytes) ?Handle {
    const h = GlobalAlloc(0, data.len + 2) orelse return null;
    @memcpy(h[0..data.len], data);
    // A C-string read instead of the returned long must be observable.
    h[data.len] = '!';
    h[data.len + 1] = 0;
    size.* = @intCast(data.len);
    return h;
}

export fn getversion(size: *c_long) callconv(.c) ?Handle {
    trace("getversion");
    if (phase != .fresh) return null;
    phase = .versioned;
    var buf: [16]u8 = undefined;
    const n = GetEnvironmentVariableA("YASSP_SHIORI1_FIXTURE_VERSION", &buf, buf.len);
    if (n >= buf.len) return null;
    return result(size, if (n == 0) "SHIORI/1.1" else buf[0..n]);
}

export fn load(h: Handle, size: c_long) callconv(.c) c_int {
    defer release(h);
    trace("load");
    const dir = take(h, size);
    if (phase != .versioned or !std.Io.Dir.path.isAbsolute(dir) or !std.mem.endsWith(u8, dir, "\\")) return 0;
    noise(dir);
    noise("\r\n");
    phase = .loaded;
    return 1;
}

export fn unload() callconv(.c) c_int {
    trace("unload");
    if (phase != .loaded) return 0;
    phase = .fresh;
    return 1;
}

// CP932 bytes independent of the host's code page and the adapter's codec.
const snow = "\x90\xe1";
const wind = "\x95\x97";
const flower = "\x89\xd4";
const speech = "\\0" ++ snow ++ "\\e";
const sentence = speech ++ "\x01COMMUNICATE SHIORI/1.1\x01Sender: " ++ flower ++ "\x01Age: ";
const outgoing = sentence ++ "0\x01TargetHWnd: ";
const incoming = sentence ++ "3\x01TargetHWnd: ";

export fn getaistringrandom(size: *c_long) callconv(.c) ?Handle {
    if (phase != .loaded) return null;
    return result(size, speech);
}

fn decimal(text: Bytes) bool {
    return text.len > 0 and text.len <= 10 and std.mem.findNone(u8, text, "0123456789") == null;
}

export fn getaistringfromtargetword(h: Handle, size: *c_long) callconv(.c) ?Handle {
    defer release(h);
    if (phase != .loaded) return null;
    const word = take(h, size.*);
    if (std.mem.eql(u8, word, snow)) return result(size, "\\0" ++ wind ++ "\\e");
    const prefix = "footer:";
    if (!std.mem.startsWith(u8, word, prefix)) return null;
    const hwnd = word[prefix.len..];
    if (!decimal(hwnd)) return null;
    var buf: [outgoing.len + 10 + 1]u8 = undefined;
    return result(size, std.fmt.bufPrint(&buf, outgoing ++ "{s}\x01", .{hwnd}) catch unreachable);
}

export fn getdms(size: *c_long) callconv(.c) ?Handle {
    if (phase != .loaded) return null;
    return result(size, snow ++ "\x82\xc9\x95\x91\x82\xa4" ++ flower);
}

export fn getword(h: Handle, size: *c_long) callconv(.c) ?Handle {
    defer release(h);
    if (phase != .loaded) return null;
    const word = take(h, size.*);
    if (std.mem.eql(u8, word, "\\ms")) return result(size, snow);
    if (std.mem.eql(u8, word, "header")) return result(size, snow ++ "\r\nX-Injected: bad");
    return null;
}

export fn getmatchword(h: Handle, size: *c_long) callconv(.c) ?Handle {
    defer release(h);
    if (phase != .loaded) return null;
    const text = take(h, size.*);
    const tail = snow ++ "\x82\xc6" ++ wind;
    if (text.len != 8192 * flower.len + tail.len or !std.mem.endsWith(u8, text, tail)) return null;
    return result(size, snow ++ "\x01\\ms\r\n" ++ wind ++ "\x01\\mp\r\n");
}

export fn getaistate(size: *c_long) callconv(.c) ?Handle {
    if (phase != .loaded) return null;
    return result(size, "2,3,5,7,11,13");
}

// The Pascal declaration in the historical 1.1 document passes len by reference.
export fn getresponse(h: Handle, size: *c_long) callconv(.c) ?Handle {
    defer release(h);
    trace("response");
    if (phase != .loaded) return null;
    const text = take(h, size.*);
    if (std.mem.eql(u8, text, snow)) return result(size, "\\0" ++ flower ++ "\\e");
    if (!std.mem.startsWith(u8, text, incoming) or !std.mem.endsWith(u8, text, "\x01") or
        !decimal(text[incoming.len .. text.len - 1])) return null;
    return result(size, "\\0\x92\xa9\\e");
}
