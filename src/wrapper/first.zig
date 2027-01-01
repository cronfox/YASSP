//! F.I.R.S.T. 3.0.661, bundled with Materia 583. Never select this ABI
//! from a Ghost name, product string or filename alone.
const std = @import("std");
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub fn matches(io: Io, path: []const u8) !bool {
    if (!std.ascii.eqlIgnoreCase(Io.Dir.path.basename(path), "first.dll")) return false;
    const file = try Io.Dir.openFileAbsolute(io, path, .{ .follow_symlinks = false });
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size != 890880) return false;
    var hash = Sha256.init(.{});
    var buf: [16384]u8 = undefined;
    var offset: u64 = 0;
    while (offset < stat.size) {
        const chunk = buf[0..@min(buf.len, stat.size - offset)];
        if (try file.readPositionalAll(io, chunk, offset) != chunk.len) return false;
        hash.update(chunk);
        offset += chunk.len;
    }
    const digest = hash.finalResult();
    return std.mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), "0110437c9d1830ced7144f008c1d123bcc50e27bc2dd841288e0a77c1f8dbcb8");
}

const Handle = *anyopaque;
const NameFn = *const fn (?Handle, [*]u8, u32) callconv(.winapi) u32;
extern "kernel32" fn GetModuleFileNameA(?Handle, [*]u8, u32) callconv(.winapi) u32;
extern "kernel32" fn GetModuleHandleW([*:0]const u16) callconv(.winapi) ?Handle;
extern "kernel32" fn GetProcAddress(Handle, [*:0]const u8) callconv(.winapi) ?*anyopaque;
extern "kernel32" fn VirtualProtect(Handle, usize, u32, *u32) callconv(.winapi) i32;

fn moduleName(module: ?Handle, buf: [*]u8, capacity: u32) callconv(.winapi) u32 {
    if (module != null) return GetModuleFileNameA(module, buf, capacity);
    // The clock and CPU forms also cache ParamStr(0)'s directory at load.
    // Their profile belongs beside the DLL, never in a read-only AppImage.
    const engine = GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("first.dll")) orelse return 0;
    const n = GetModuleFileNameA(engine, buf, capacity);
    if (n == 0 or n >= capacity) return n;
    const name = "materia.exe";
    const start = n - std.fs.path.basenameWindows(buf[0..n]).len;
    if (start + name.len >= capacity) return n;
    buf[start..][0 .. name.len + 1].* = (name ++ "\x00").*;
    return @intCast(start + name.len);
}

/// The DLL terminates its host inside load() unless Delphi's ParamStr(0)
/// ends in materia.exe. Only its RTL import is involved, not its other two
/// GetModuleFileNameA imports, the wrapper's own API, or any executable code.
pub const LoadHook = struct {
    slot: *NameFn,
    previous: NameFn,
    protection: u32,

    pub fn install(module: Handle, load: *const anyopaque) !LoadHook {
        const base = @intFromPtr(module);
        if (@intFromPtr(load) != base + 0xaa374) return error.UnexpectedFirstModule;
        const kernel = GetModuleHandleW(std.unicode.utf8ToUtf16LeStringLiteral("kernel32.dll")) orelse return error.ModuleHandleUnavailable;
        const original = GetProcAddress(kernel, "GetModuleFileNameA") orelse return error.UnexpectedFirstModule;
        const slot: *NameFn = @ptrFromInt(base + 0xb31e8);
        const previous = slot.*;
        if (@intFromPtr(previous) != @intFromPtr(original)) return error.UnexpectedFirstModule;
        var protection: u32 = undefined;
        if (VirtualProtect(@ptrCast(slot), @sizeOf(NameFn), @import("../platform/win32.zig").page_readwrite, &protection) == 0)
            return error.FirstImportProtectionFailed;
        slot.* = &moduleName;
        return .{ .slot = slot, .previous = previous, .protection = protection };
    }

    pub fn restore(self: LoadHook) void {
        self.slot.* = self.previous;
        var old: u32 = undefined;
        if (VirtualProtect(@ptrCast(self.slot), @sizeOf(NameFn), self.protection, &old) == 0)
            std.log.err("could not restore F.I.R.S.T. import protection", .{});
    }
};
