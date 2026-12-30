//! One instance per resident. No native handler retains a Ghost, worker, or
//! mutable index into the supervisor's resident array.
const std = @import("std");
const builtin = @import("builtin");
const Ghost = @import("../ghost.zig").Ghost;
const relay = @import("../relay.zig");
const lang = @import("../i18n.zig");
const model = @import("../desktop/tray.zig");
const wx = @import("wx.zig");
const c = wx.c;
const Allocator = std.mem.Allocator;
const Tray = @This();

api: *const c.YasspWxTrayApi,
view: *c.YasspWxTray,
animation: model.Animation = .{},
notes: model.Notifications = .{},
serial: u64 = 0,
window: u64 = 0,
requests: u8 = 0,
next_check: u64 = 0,
installed: bool = false,

// The notification backend may exist without a tray. Avoid querying
// the desktop server for every animation or service pulse.
pub fn canRestore(self: *Tray, now: u64) bool {
    if (now >= self.next_check) {
        self.next_check = now +| 500;
        self.installed = self.api.available.?(self.view) != 0;
    }
    return self.installed;
}

fn label(action: c.YasspWxTrayAction) callconv(.c) [*c]const u8 {
    return lang.text(switch (action) {
        c.YWX_TRAY_EXPLORER => .menu_explorer,
        c.YWX_TRAY_CALENDAR => .menu_calendar,
        c.YWX_TRAY_SETTINGS => .menu_preferences,
        c.YWX_TRAY_GHOST => .menu_ghost_preferences,
        c.YWX_TRAY_CLOSE => .menu_close,
        c.YWX_TRAY_QUIT => .menu_quit,
        else => unreachable,
    }).ptr;
}

fn descriptorIcon(io: std.Io, a: Allocator, master: []const u8, path: ?[]const u8) ?c.YasspWxIcon {
    const file = path orelse return null;
    const images = model.frames(io, a, null, master, .{ .path = file }) catch |err| {
        std.log.warn("Ghost tray icon: {t}", .{err});
        return null;
    };
    return .{ .data = images[0].ptr, .length = images[0].len };
}

pub fn open(io: std.Io, gpa: Allocator, g: *const Ghost) ?Tray {
    const api: *const c.YasspWxTrayApi = (wx.get() catch return null).tray orelse return null;
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const caption = a.printSentinel("YASSP/{s}", .{g.name}, 0) catch return null;
    const normal = descriptorIcon(io, a, g.master, g.icon);
    const minimized = descriptorIcon(io, a, g.master, g.icon_minimize);
    const view = api.open.?(caption.ptr, label, if (normal) |*file| file else null, if (minimized) |*file| file else null) orelse return null;
    return .{ .api = api, .view = view };
}

pub fn deinit(self: *Tray) void {
    self.api.destroy.?(self.view);
    self.notes.clear();
}

fn setIcon(self: *Tray, io: std.Io, gpa: Allocator, g: *const Ghost, icon: model.Icon) !void {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const images = try model.frames(io, a, g.root, g.master, icon);
    var files: [model.max_frames]c.YasspWxIcon = undefined;
    for (images, files[0..images.len]) |data, *file| file.* = .{ .data = data.ptr, .length = data.len };
    const tip = if (icon.tip.len == 0) null else (try a.dupeSentinel(u8, icon.tip, 0)).ptr;
    switch (self.api.icons.?(self.view, &files, images.len, tip)) {
        c.YWX_ICON_SET => self.animation = .start(relay.time(io), images.len, icon.duration, icon.runs),
        c.YWX_ICON_NO_PROVIDER => {}, // Notification-only desktop; no icon to animate.
        c.YWX_ICON_INVALID => return error.InvalidIcon,
        else => return error.IconUnavailable,
    }
}

pub fn apply(self: *Tray, io: std.Io, gpa: Allocator, g: *const Ghost, cmd: model.Command, depth: u8) !void {
    const now = relay.time(io);
    // Throttle script commands, never an actual minimize or restore.
    if (cmd != .minimized) {
        if (now >= self.window) {
            self.window = now +| 1000;
            self.requests = 0;
        }
        if (self.requests == 8) return;
        self.requests += 1;
    }
    switch (cmd) {
        .minimized => |down| if (self.api.minimize.?(self.view, @intFromBool(down)) == 0) return error.IconUnavailable,
        .icon => |icon| try self.setIcon(io, gpa, g, icon),
        .balloon => |note| {
            if (self.notes.len == self.notes.ready.len) return error.NotificationQueueFull;
            self.capture(now);
            self.serial +%= 1;
            var pending = try model.Pending.init(gpa, note, depth, now, self.serial);
            errdefer pending.memory.deinit();
            const symbol: c.YasspWxTraySymbol = switch (note.icon) {
                .info => c.YWX_TRAY_INFO,
                .warning => c.YWX_TRAY_WARNING,
                .@"error" => c.YWX_TRAY_ERROR,
                .none => c.YWX_TRAY_NONE,
            };
            if (self.api.notify.?(self.view, pending.token, pending.title.ptr, pending.text.ptr, symbol, note.timeout) == 0)
                return error.NotificationUnavailable;
            // Windows ignores the timeout hint. Give its own close/click
            // events priority, but retire orphaned notifications eventually.
            if (builtin.os.tag == .windows) pending.expires = now +| 60_000;
            self.notes.replace(pending);
        },
    }
}

fn capture(self: *Tray, now: u64) void {
    if (self.notes.pending == null) return;
    var token: u64 = 0;
    const result: model.Result = switch (self.api.result.?(self.view, &token)) {
        c.YWX_TRAY_CLICK => .click,
        c.YWX_TRAY_DISMISS => .dismiss,
        else => .idle,
    };
    if (self.notes.capture(now, result, token)) self.api.hide.?(self.view);
}

pub fn tick(self: *Tray, io: std.Io, a: Allocator) !?relay.Notice {
    const now = relay.time(io);
    if (self.animation.advance(now)) |index| {
        if (self.api.frame.?(self.view, index) == 0) self.animation = .{};
    }
    if (self.notes.len < self.notes.ready.len) self.capture(now);
    const answer = try self.notes.finish(a) orelse return null;
    return .{ .kind = .event, .event = answer.event, .depth = answer.depth };
}

// Never access self after entering input: a modal pulse can remove the owner.
pub fn input(self: *Tray, pulse: wx.Pulse) ?relay.Notice {
    return switch (self.api.input.?(self.view, pulse)) {
        c.YWX_TRAY_ACTIVATE => .{ .kind = .activate },
        c.YWX_TRAY_EXPLORER => .{ .kind = .open_explorer },
        c.YWX_TRAY_CALENDAR => .{ .kind = .open_calendar },
        c.YWX_TRAY_SETTINGS => .{ .kind = .open_settings },
        c.YWX_TRAY_GHOST => .{ .kind = .open_ghost_options },
        c.YWX_TRAY_CLOSE => .{ .kind = .close },
        c.YWX_TRAY_QUIT => .{ .kind = .quit },
        else => null,
    };
}
