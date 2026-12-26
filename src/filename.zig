const std = @import("std");

/// Windows ordinal case key, backed by `buffer`. Keep the original name for
/// opening files: uppercasing does not necessarily preserve the UTF-8 length.
pub fn fold(name: []const u8, buffer: []u16) error{ InvalidWtf8, NameTooLong }![]const u16 {
    if (name.len > buffer.len) return error.NameTooLong;
    const n = try std.unicode.wtf8ToWtf16Le(buffer, name);
    for (buffer[0..n]) |*c| c.* = std.os.windows.toUpperWtf16(std.mem.littleToNative(u16, c.*));
    return buffer[0..n];
}
