//! Wine can advertise image/bmp for a CF_BITMAP without being able to
//! synthesize its DIB. Preserve the original capture; add only the missing
//! representation, synchronously at the end of the user's key event.
const std = @import("std");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Handle = *anyopaque;
const cf_bitmap = 2;
const cf_dib = 8;

pub fn wine() bool {
    const module = GetModuleHandleW(wide("ntdll.dll")) orelse return false;
    return GetProcAddress(module, "wine_get_version") != null;
}

pub fn keyEvent(frame: []const u8) bool {
    return std.mem.startsWith(u8, frame, "GET SHIORI/3.0\r\n") and
        std.mem.find(u8, frame, "\r\nID: OnKeyPress\r\n") != null and
        std.mem.find(u8, frame, "\r\nSenderType: internal\r\n") != null and
        std.mem.find(u8, frame, "\r\nSecurityLevel: local\r\n") != null;
}

// Match the loaded SAORI, not the Ghost's name or a particular key binding.
fn knownModule(io: std.Io, a: std.mem.Allocator) !bool {
    const module = GetModuleHandleW(wide("screencatch.dll")) orelse return false;
    var buf: [32768]u16 = undefined;
    const n = GetModuleFileNameW(module, &buf, buf.len);
    if (n == 0 or n >= buf.len) return false;
    const path = try std.unicode.utf16LeToUtf8Alloc(a, buf[0..n]);
    defer a.free(path);
    const file = try std.Io.Dir.openFileAbsolute(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    const stat = try file.stat(io);
    var bytes: [26112]u8 = undefined;
    if (stat.kind != .file or stat.size != bytes.len) return false;
    if (try file.readPositionalAll(io, &bytes, 0) != bytes.len) return false;
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(&bytes, &digest, .{});
    return std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), "bc7480b3f840eaaa7a5eafda285b1c7758bb8e69402812a5e328f1e0ee888595");
}

pub fn finish(io: std.Io, a: std.mem.Allocator, before: u32) void {
    const after = GetClipboardSequenceNumber();
    if (after == before or !(knownModule(io, a) catch return)) return;
    if (OpenClipboard(null) == 0) return;
    defer _ = CloseClipboard();
    // This SAORI finishes with an ownerless bitmap. Never replace another
    // application's selection, a later copy or an existing DIB.
    if (GetClipboardSequenceNumber() != after or GetClipboardOwner() != null or EnumClipboardFormats(0) != cf_bitmap) return;
    const bitmap = GetClipboardData(cf_bitmap) orelse return;
    if (GetClipboardData(cf_dib) != null) return;
    var info: Bitmap = undefined;
    if (GetObjectW(bitmap, @sizeOf(Bitmap), &info) != @sizeOf(Bitmap)) return;
    if (info.width <= 0 or info.height <= 0) return;
    const pixels = @as(u64, @intCast(info.width)) * @as(u64, @intCast(info.height));
    if (pixels > 32 * 1024 * 1024) return;
    const dc = CreateCompatibleDC(null) orelse return;
    defer _ = DeleteDC(dc);
    const mem = GlobalAlloc(0x42, @sizeOf(Header) + 4 * @as(usize, @intCast(pixels))) orelse return; // movable, zeroed
    var transferred = false;
    defer if (!transferred) {
        _ = GlobalFree(mem);
    };
    {
        const data = GlobalLock(mem) orelse return;
        defer _ = GlobalUnlock(mem);
        const header: *Header = @ptrCast(@alignCast(data));
        header.* = .{ .width = info.width, .height = info.height };
        if (GetDIBits(dc, bitmap, 0, @intCast(info.height), data + @sizeOf(Header), header, 0) != info.height) return;
    }
    transferred = SetClipboardData(cf_dib, mem) != null;
}

const Bitmap = extern struct {
    kind: i32,
    width: i32,
    height: i32,
    stride: i32,
    planes: u16,
    bits: u16,
    pixels: ?Handle,
};
const Header = extern struct {
    size: u32 = @sizeOf(Header),
    width: i32,
    height: i32,
    planes: u16 = 1,
    bits: u16 = 32,
    compression: u32 = 0,
    image_size: u32 = 0,
    resolution: [2]i32 = .{ 0, 0 },
    colors: [2]u32 = .{ 0, 0 },
};

extern "kernel32" fn GetModuleHandleW([*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn GetProcAddress(Handle, [*:0]const u8) callconv(.winapi) ?Handle;
extern "kernel32" fn GetModuleFileNameW(Handle, [*]u16, u32) callconv(.winapi) u32;
extern "kernel32" fn GlobalAlloc(u32, usize) callconv(.winapi) ?Handle;
extern "kernel32" fn GlobalFree(Handle) callconv(.winapi) ?Handle;
extern "kernel32" fn GlobalLock(Handle) callconv(.winapi) ?[*]u8;
extern "kernel32" fn GlobalUnlock(Handle) callconv(.winapi) c_int;
pub extern "user32" fn GetClipboardSequenceNumber() callconv(.winapi) u32;
extern "user32" fn GetClipboardOwner() callconv(.winapi) ?Handle;
extern "user32" fn EnumClipboardFormats(u32) callconv(.winapi) u32;
extern "user32" fn OpenClipboard(?Handle) callconv(.winapi) c_int;
extern "user32" fn CloseClipboard() callconv(.winapi) c_int;
extern "user32" fn GetClipboardData(u32) callconv(.winapi) ?Handle;
extern "user32" fn SetClipboardData(u32, Handle) callconv(.winapi) ?Handle;
extern "gdi32" fn GetObjectW(Handle, c_int, *Bitmap) callconv(.winapi) c_int;
extern "gdi32" fn CreateCompatibleDC(?Handle) callconv(.winapi) ?Handle;
extern "gdi32" fn DeleteDC(Handle) callconv(.winapi) c_int;
extern "gdi32" fn GetDIBits(Handle, Handle, u32, u32, [*]u8, *Header, u32) callconv(.winapi) c_int;
