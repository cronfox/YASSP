//! The install plan contains no user-supplied absolute destination paths.
const std = @import("std");
pub const Bytes = []const u8;
pub const Kind = enum {
    ghost,
    shell,
    balloon,
    supplement,
    plugin,
    headline,
    language,
    calendar_skin,
    calendar_plugin,

    pub fn name(self: Kind) Bytes {
        return switch (self) {
            .calendar_skin => "calendar skin",
            .calendar_plugin => "calendar plugin",
            else => @tagName(self),
        };
    }
};

/// Source is an absolute directory within private staging. Exclusions are
/// paths relative to that directory belonging to separately installed items.
pub const Item = struct {
    kind: Kind,
    name: Bytes,
    directory: Bytes = "",
    source: Bytes,
    exclude: []const Bytes = &.{},
    accept: ?Bytes = null,
    refresh: bool = false,
    masks: []const Bytes = &.{},
    balloon: ?Bytes = null,
    companion: bool = false,
};
pub const Plan = struct {
    items: []const Item,
    bootghost: ?Bytes = null,
    /// Plain UTF-8 with LF endings. Empty when no product requests consent.
    terms: Bytes = "",
};
pub const Target = struct {
    item: Item,
    /// Slash-separated and always relative to the selected profile root.
    dest: Bytes,
    exists: bool = false,
};
pub const Installed = struct { kind: Kind, name: Bytes, path: Bytes, replaced: bool, companion: bool = false };
pub const Result = struct { items: []const Installed, bootghost: ?Bytes = null };

/// A safe single path component on Linux and Windows. The same policy
/// applies to archive names, install.txt selectors and refresh masks.
pub fn component(s: Bytes) bool {
    if (s.len == 0 or s.len > 255 or !std.unicode.utf8ValidateSlice(s)) return false;
    if (s[s.len - 1] == '.' or s[s.len - 1] == ' ') return false;
    if (std.mem.findAny(u8, s, "/\\:*?\"<>|") != null) return false;
    for (s) |byte| if (std.ascii.isControl(byte)) return false;
    const stem = std.mem.trimEnd(u8, s[0 .. std.mem.findScalar(u8, s, '.') orelse s.len], " ");
    for ([_]Bytes{ "CON", "PRN", "AUX", "NUL", "CONIN$", "CONOUT$" }) |device| if (std.ascii.eqlIgnoreCase(stem, device)) return false;
    if (stem.len > 3 and (std.ascii.eqlIgnoreCase(stem[0..3], "COM") or std.ascii.eqlIgnoreCase(stem[0..3], "LPT"))) {
        if (stem.len == 4 and std.ascii.isDigit(stem[3])) return false;
        for ([_]Bytes{ "¹", "²", "³" }) |digit| if (std.mem.eql(u8, stem[3..], digit)) return false;
    }
    return true;
}

test "installation path components cannot change the destination root or Windows stream" {
    for ([_]Bytes{ "..", ".", "", "..\\else", "/file", "AUX", "nul.txt", "C:drive", "foo:other", "con .log", "file.", "COM¹.txt", "Lpt2", "line\n" }) |s|
        try std.testing.expect(!component(s));
    for ([_]Bytes{ "夏の空", "my.ghost", "compiled", "home directory" }) |s| try std.testing.expect(component(s));
}
