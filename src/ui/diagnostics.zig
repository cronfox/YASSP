//! Supervisor-only. The menu supplies neither report data nor a destination.
const std = @import("std");
const lang = @import("../i18n.zig");
const wx = @import("wx.zig");
const report = @import("../settings/model.zig").diagnostics;
const Bytes = []const u8;

const Selection = struct {
    a: std.mem.Allocator,
    path: ?Bytes = null,

    fn receive(ctx: ?*anyopaque, data: [*c]const u8, len: usize) callconv(.c) c_int {
        const self: *Selection = @ptrCast(@alignCast(ctx.?));
        self.path = self.a.dupe(u8, data[0..len]) catch return 0;
        return 1;
    }
};

pub fn prompt(a: std.mem.Allocator, pulse: wx.Pulse) !?Bytes {
    const show = wx.diagnostics() orelse return error.DialogUnavailable;
    var selection: Selection = .{ .a = a };
    return switch (show(lang.text(.system_info), lang.text(.system_info_privacy), report, lang.text(.ex_close), lang.text(.system_info_export), pulse, &selection, Selection.receive)) {
        0 => null,
        1 => selection.path orelse error.InvalidSelection,
        else => error.DialogUnavailable,
    };
}

/// The native save dialog has already confirmed replacement. Replace the
/// directory entry atomically, never open a preexisting destination for writing.
pub fn save(io: std.Io, path: Bytes) !void {
    if (!std.unicode.utf8ValidateSlice(path) or !std.fs.path.isAbsolute(path) or
        !std.ascii.endsWithIgnoreCase(path, ".txt") or std.mem.startsWith(u8, path, "//")) return error.UnsafePath;
    if (@import("builtin").os.tag == .windows and
        (std.fs.path.parsePathWindows(u8, path).kind != .drive_absolute or std.mem.findScalar(u8, path[2..], ':') != null)) return error.UnsafePath;
    const name = std.fs.path.basename(path);
    if (!@import("../nar/types.zig").component(name)) return error.UnsafePath;
    const dir = try @import("../explorer/files.zig").openAbsolute(io, std.fs.path.dirname(path) orelse return error.UnsafePath, false);
    defer dir.close(io);
    var file = try dir.createFileAtomic(io, name, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, report);
    try file.replace(io);
}
