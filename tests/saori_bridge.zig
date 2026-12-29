//! Only our experimental EXE offers this synchronous, borrowed-input ABI.
const Callback = *const fn ([*]const u8, *c_long) callconv(.c) ?[*]u8;

extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn GetProcAddress(*anyopaque, [*:0]const u8) callconv(.winapi) ?Callback;
extern "kernel32" fn GlobalSize([*]u8) callconv(.winapi) usize;
extern "kernel32" fn GlobalFree([*]u8) callconv(.winapi) ?*anyopaque;

export fn request(ptr: [*]u8, len: *c_long) callconv(.c) ?[*]u8 {
    defer _ = GlobalFree(ptr);
    if (len.* <= 0 or len.* > GlobalSize(ptr)) return null;
    const exe = GetModuleHandleW(null) orelse return null;
    const callback = GetProcAddress(exe, "yassp_cpuid_request") orelse return null;
    return callback(ptr, len);
}
