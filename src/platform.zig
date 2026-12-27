//! The toolkit boundary for desktop commands. Neither the supervisor nor
//! the resident Ghost chooses a different settings or preview workflow.
const wx = @import("release").wx;
pub const Native = switch (@import("builtin").os.tag) {
    .linux => struct {
        pub const idle: ?*const fn () void = @import("platform/gtk.zig").idle;
        pub const preview = @import("preview/gtk.zig");
        pub const Settings = if (wx) @import("settings/wx.zig").Adapter else @import("settings/gtk.zig").Adapter;
        pub const terms = @import("terms/gtk.zig");
    },
    .windows => struct {
        pub const idle: ?*const fn () void = if (wx) @import("settings/wx.zig").idle else null;
        pub const preview = @import("preview/win32.zig");
        pub const Settings = if (wx) @import("settings/wx.zig").Adapter else @import("settings/win32.zig").Adapter;
        pub const terms = @import("terms/win32.zig");
    },
    else => void,
};
