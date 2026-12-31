//! Walk one directory component without following redirects. Only the walk
//! leading to an approved absolute location may cross a Wine volume boundary.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const Io = std.Io;
const Dir = Io.Dir;

const Options = struct {
    iterate: bool = false,
    absolute_walk: bool = false,
    verify_identity: bool = false,
};

pub fn open(io: Io, parent: Dir, name: []const u8, options: Options) !Dir {
    const before = if (options.verify_identity) try parent.statFile(io, name, .{ .follow_symlinks = false }) else null;
    if (before) |old| if (old.kind != .directory and !(windows and old.kind == .sym_link)) return error.UnsafePath;
    const dir = try parent.openDir(io, name, .{ .iterate = options.iterate, .follow_symlinks = false });
    errdefer dir.close(io);
    if (windows or before != null) {
        const st = try dir.stat(io);
        if (before) |old| if (st.inode != old.inode or st.kind != old.kind) return error.UnsafePath;
        if (st.kind != .directory and !(windows and options.absolute_walk and st.kind == .sym_link and try wineMount(io, dir)))
            return error.UnsafePath;
    }
    return dir;
}

// Wine marks Unix mount roots as IO_REPARSE_TAG_MOUNT_POINT, just like
// junctions. Only the former report NOT_A_REPARSE_POINT on the same handle.
// A real payload, a short buffer or any other error must still reject it.
fn wineMount(io: Io, dir: Dir) !bool {
    if (@import("win32.zig").wineNtdll() == null) return false;
    const w = std.os.windows;
    var status: w.IO_STATUS_BLOCK = undefined;
    var info: w.FILE.ATTRIBUTE_TAG_INFO = undefined;
    if (w.ntdll.NtQueryInformationFile(dir.handle, &status, &info, @sizeOf(@TypeOf(info)), .AttributeTag) != .SUCCESS) return false;
    const attrs: w.FILE.ATTRIBUTE = @bitCast(info.FileAttributes);
    if (!attrs.DIRECTORY or !attrs.REPARSE_POINT or !std.meta.eql(info.ReparseTag, w.IO_REPARSE_TAG.MOUNT_POINT)) return false;
    var header: [@offsetOf(w.REPARSE_DATA_BUFFER, "DataBuffer")]u8 align(@alignOf(w.REPARSE_DATA_BUFFER)) = undefined;
    const result = try io.operate(.{ .device_io_control = .{
        .file = .{ .handle = dir.handle, .flags = .{ .nonblocking = false } },
        .code = .GET_REPARSE_POINT,
        .out = &header,
    } });
    return result.device_io_control.u.Status == .NOT_A_REPARSE_POINT;
}
