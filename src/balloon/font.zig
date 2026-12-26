//! Only a text-bearing snapshot initializes the host font stack.
pub const Face = switch (@import("builtin").os.tag) {
    .linux => @import("linux_font.zig").Face,
    .windows => @import("windows_font.zig").Face,
    else => @compileError("Balloon text requires Linux PangoCairo or Windows GDI"),
};
