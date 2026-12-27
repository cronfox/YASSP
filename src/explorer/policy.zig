//! Component and control-file policy shared by distribution and network updates.
const std = @import("std");
const ascii = std.ascii;

pub const max_delete_bytes = 8 * 1024 * 1024;

/// A single validated path component, at any depth.
pub fn private(part: []const u8) bool {
    if (part[0] == '.' or ascii.endsWithIgnoreCase(part, ".bak") or ascii.endsWithIgnoreCase(part, ".sav")) return true;
    for ([_][]const u8{ "profile", "profile.txt", "var", "save", "save.dat", "save.txt", "aya_variable.cfg", "yaya_variable.cfg", "kawarivariable.txt" }) |name|
        if (ascii.eqlIgnoreCase(part, name)) return true;
    return ascii.startsWithIgnoreCase(part, "savedata") or ascii.startsWithIgnoreCase(part, "satori_savedata");
}

/// Only delete.txt and delete<digits>.txt at the package root are commands.
pub fn isDeletionList(path: []const u8) bool {
    if (path.len < 10 or !ascii.startsWithIgnoreCase(path, "delete") or !ascii.endsWithIgnoreCase(path, ".txt")) return false;
    for (path[6 .. path.len - 4]) |c| if (!ascii.isDigit(c)) return false;
    return true;
}
