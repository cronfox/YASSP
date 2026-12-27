//! Only transparent character windows need different presentation adapters.
const os = @import("builtin").os.tag;

pub const Native = switch (os) {
    .linux, .windows => struct {
        pub const preview = if (os == .linux) @import("preview/gtk.zig") else @import("preview/win32.zig");
        pub const dialogs = @import("ui/dialogs.zig");
        pub const wx = @import("ui/wx.zig");
        pub const SettingsWindow = @import("settings/window.zig").Window;
    },
    else => void,
};
