pub const surface = @import("surface.zig");
pub const balloon = @import("balloon.zig");
pub const model = @import("surface/model.zig");
pub const shell = @import("surface/shell.zig");
pub const png = @import("surface/png.zig");
pub const compare = @import("compare.zig");
pub const sakura = @import("sakura.zig");
pub const catalog = @import("sakura/catalog.zig");
pub const protocol = @import("protocol.zig");
pub const shiori = @import("shiori_wire");
pub const transport = @import("shiori_transport");
pub const messages = @import("messages.zig");
pub const discovery = @import("discovery.zig");
pub const updates = @import("updates.zig");
pub const charset = @import("charset.zig");
pub const ghost = @import("ghost.zig");
pub const ipc = @import("ipc.zig");
pub const wrapper = @import("wrapper.zig");
pub const worker = @import("worker.zig");
pub const direct = @import("direct.zig");
pub const socket = @import("socket.zig");
pub const router = @import("router.zig");
pub const host = @import("host.zig");
pub const app = @import("app.zig");
pub const i18n = @import("i18n.zig");
pub const resident = @import("resident.zig");
pub const live = @import("live_types.zig");
pub const events = @import("events.zig");
pub const player = @import("player.zig");
pub const library = @import("library.zig");
pub const nar = @import("nar.zig");
pub const cli = @import("cli.zig");

test {
    @import("std").testing.refAllDecls(@This());
    _ = @import("inspect.zig");
    _ = @import("preview/gtk.zig");
    _ = @import("preview/win32.zig");
    _ = @import("relay.zig");
    _ = @import("session.zig");
    _ = @import("stage.zig");
    _ = @import("roster_net.zig");
    _ = @import("instance.zig");
    _ = @import("nar/inbox.zig");
    _ = @import("nar/archive.zig");
    _ = @import("nar/manifest.zig");
    _ = @import("nar/target.zig");
    _ = @import("nar/commit.zig");
    _ = @import("nar/events.zig");
    _ = @import("lifecycle.zig");
    _ = @import("interaction.zig");
    _ = @import("translate.zig");
    _ = @import("prompt.zig");
    _ = @import("wardrobe.zig");
    _ = @import("motion.zig");
    _ = @import("scene.zig");
    _ = @import("menu.zig");
    _ = @import("media.zig");
    _ = @import("settings.zig");
    _ = @import("settings/model.zig");
    _ = @import("platform/win32.zig");
    _ = @import("i18n.zig");
    _ = @import("runtime_properties.zig");
    _ = @import("plugin_events.zig");
    switch (@import("builtin").os.tag) {
        .linux => {
            _ = @import("wine.zig");
            _ = @import("platform/gtk.zig");
            _ = @import("menu/gtk.zig");
            _ = @import("terms/gtk.zig");
            _ = @import("settings/gtk.zig");
        },
        .windows => {
            _ = @import("terms/win32.zig");
            _ = @import("menu/win32.zig");
            _ = @import("settings/win32.zig");
        },
        else => {},
    }
}
