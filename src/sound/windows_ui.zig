//! Main-thread ownership of optional wx seek windows. Serial numbers prevent
//! a stale close or seek gesture from changing a replacement sound.
const std = @import("std");
const Engine = @import("engine.zig");
const wx = @import("../ui/wx.zig");
const Windows = @This();
const Slot = struct { handle: ?*anyopaque = null, id: u64 = 0 };

slots: [Engine.capacity]Slot = @splat(.{}),
api: ?wx.SoundWindow = null,
active: bool = false,

pub fn deinit(self: *Windows) void {
    const api = self.api orelse return;
    for (&self.slots) |*slot| {
        if (slot.handle != null) _ = api(&slot.handle, null, 0, -1);
    }
    self.active = false;
}

pub fn tick(self: *Windows, sound: *Engine.Engine, io: std.Io, wake: *std.Io.Event, title: []const u8) void {
    if (!sound.visible.load(.acquire)) {
        if (self.active) self.deinit();
        return;
    }
    if (self.api == null) self.api = wx.soundWindow() orelse return;
    const api = self.api.?;
    self.active = true;
    const views = sound.windows(io);
    for (&self.slots, views) |*slot, item| {
        if (slot.handle != null and (item == null or item.?.id != slot.id)) _ = api(&slot.handle, null, 0, -1);
        const view = item orelse continue;
        slot.id = view.id;
        const command = api(&slot.handle, title.ptr, title.len, view.position);
        if (command == -1) sound.dismiss(io, view.id, wake);
        if (command >= 0 and command <= 1000) sound.seek(io, view.id, @intCast(command));
    }
}
