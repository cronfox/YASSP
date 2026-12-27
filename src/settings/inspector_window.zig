//! Main-thread adapter. Requests are explicit, typed, and bound to the
//! resident that owns this window, never a Ghost selected by display name.
const std = @import("std");
const wx = @import("../ui/wx.zig");
const c = wx.c;
const lang = @import("../i18n.zig");
const relay = @import("../relay.zig");
const model = @import("inspector.zig");
const surface = @import("../surface.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Window = @This();

api: *const c.YasspInspectorApi,
view: *c.YasspInspector,
scope: u32 = 0,

pub fn create(a: Allocator, name: Bytes) !Window {
    const api: *const c.YasspInspectorApi = wx.scriptInspector() orelse (try wx.get()).inspector;
    const title = try a.printSentinel("{s} — {s}", .{ lang.text(.inspector_title), name }, 0);
    const view = api.create.?(@import("../explorer/window.zig").label, title.ptr) orelse return error.DialogUnavailable;
    return .{ .api = api, .view = view };
}

pub fn deinit(self: *Window) void {
    self.api.destroy.?(self.view);
}

pub fn show(self: *Window, a: Allocator, owner: anytype, target: Bytes, scope: u32) !void {
    self.scope = scope;
    const page: c_int = if (std.mem.eql(u8, target, "surfacetest")) 1 else if (std.mem.eql(u8, target, "shiorirequest")) 2 else if (std.mem.eql(u8, target, "scriptlog")) 3 else 0;
    if (page == 3 and wx.scriptInspector() == null) return error.DialogUnavailable;
    _ = try self.refresh(a, owner, page);
    if (page == 3) try self.act(a, owner, c.YINS_SCRIPT_LOG, std.mem.zeroes(c.YasspInspectorInput));
}

pub fn refresh(self: *Window, a: Allocator, owner: anytype, page: c_int) !model.View {
    const data = try owner.inspect(a, .{ .kind = .snapshot, .scope = self.scope });
    const state = try relay.decode(model.View, a, data);
    const e = state.engine;
    const info = try a.printSentinel("SHIORI/{s}  ·  {s}\n{s}: {s}\n{s}: {s}\n{s} (craftman): {s}\n{s} (craftmanw): {s}", .{
        owner.g.legacy orelse "3.0",   owner.g.charset,
        lang.text(.ex_name),           e.name,
        lang.text(.inspector_version), e.version,
        lang.text(.ex_author),         e.craftman,
        lang.text(.ex_author),         e.craftmanw,
    }, 0);
    const surfaces = try a.printSentinel("{s}: {s}  ·  {s} {d}  ·  {s} {d}\n{s}", .{
        lang.text(.ex_shell), state.shell.name, lang.text(.inspector_scope), self.scope, lang.text(.inspector_surface_id), state.current, state.surfaces,
    }, 0);
    self.api.present.?(self.view, page, &.{
        .info = info.ptr,
        .surfaces = surfaces.ptr,
        .current = state.current,
        .log = @intFromBool(state.modes.log),
        .debug = @intFromBool(state.modes.debug),
    });
    return state;
}

fn preview(self: *Window, a: Allocator, owner: anytype, text: Bytes) !void {
    const id = try std.fmt.parseUnsigned(u32, text, 10);
    const state = try self.refresh(a, owner, -1);
    var meta: surface.Metadata = .{};
    const canvas = try surface.renderWithOptions(owner.io, a, state.shell.path, id, .{ .scope = self.scope }, .{
        .alpha = owner.g.alpha,
        .paint_black = owner.g.paint_black,
        .metadata = &meta,
    });
    var details: std.ArrayList(u8) = .empty;
    try details.print(a, "{s} {d}: {d} × {d}  ({d}, {d})\n", .{ lang.text(.inspector_surface_id), id, meta.width, meta.height, meta.left, meta.top });
    if (meta.surface) |s| {
        if (s.name) |name| try details.print(a, "{s}\n", .{name});
        try details.print(a, "{s}: {d}\n", .{ lang.text(.inspector_elements), s.elements.len });
        for (s.collisions) |hit| try details.print(a, "{s} {d} ({s}): {s}\n", .{ lang.text(.inspector_collision), hit.id, @tagName(hit.shape), hit.name });
        for (s.animations) |anim| try details.print(a, "{s} {d}: {s} ({d})\n", .{ lang.text(.inspector_animation), anim.id, anim.interval, anim.patterns.len });
    }
    try details.append(a, 0);
    self.api.output.?(self.view, c.YINS_PREVIEW, details.items.ptr, &.{
        .rgba = @ptrCast(canvas.bitmap.pixels.ptr),
        .width = meta.width,
        .height = meta.height,
    });
}

fn act(self: *Window, a: Allocator, owner: anytype, action: c_int, input: c.YasspInspectorInput) !void {
    const text = switch (action) {
        c.YINS_REFRESH => {
            _ = try self.refresh(a, owner, -1);
            return;
        },
        c.YINS_LOG, c.YINS_DEBUG => {
            _ = try owner.inspect(a, .{ .kind = if (action == c.YINS_LOG) .enable_log else .enable_debug, .enabled = input.enabled != 0 });
            return;
        },
        c.YINS_SCRIPT_LOG, c.YINS_CLEAR_SCRIPTS => try owner.inspect(a, .{
            .kind = if (action == c.YINS_SCRIPT_LOG) .script_log else .clear_scripts,
        }),
        c.YINS_READ_LOG => blk: {
            const path = try owner.inspect(a, .{ .kind = .log_path });
            break :blk try model.readLog(owner.io, a, owner.g.root, path, owner.g.charset);
        },
        c.YINS_PREVIEW => return self.preview(a, owner, std.mem.span(input.id)),
        c.YINS_GET, c.YINS_NOTIFY => try owner.inspect(a, .{
            .kind = if (action == c.YINS_GET) .get else .notify,
            .id = std.mem.span(input.id),
            .refs = std.mem.span(input.refs),
        }),
        else => return error.DialogUnavailable,
    };
    self.api.output.?(self.view, action, (try a.dupeSentinel(u8, text, 0)).ptr, null);
}

pub fn poll(self: *Window, a: Allocator, owner: anytype) bool {
    var input = std.mem.zeroes(c.YasspInspectorInput);
    const action = self.api.poll.?(self.view, &input);
    if (action == c.YINS_IDLE) return true;
    if (action < 0 or action == c.YINS_CLOSE) return false;
    self.act(a, owner, action, input) catch |err| {
        if (action == c.YINS_LOG or action == c.YINS_DEBUG) _ = self.refresh(a, owner, -1) catch return false;
        const msg = a.printSentinel("{s} ({t})", .{ lang.text(.ex_unavailable), err }, 0) catch return false;
        self.api.output.?(self.view, action, msg.ptr, null);
    };
    return true;
}
