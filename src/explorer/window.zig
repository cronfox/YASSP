//! Main-thread adapter. wx copies each page and borrows the window's thumbnail provider.
const std = @import("std");
const wx = @import("../ui/wx.zig");
const thumbnail = @import("../ui/thumbnail.zig");
const lang = @import("../i18n.zig");
const model = @import("model.zig");
const calendar = @import("calendar.zig");
const c = wx.c;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const Api = *const c.YasspExplorerApi;
const View = *c.YasspExplorer;
const String = [*:0]const u8;

fn api() !Api {
    return (try wx.get()).explorer;
}

fn z(a: Allocator, s: Bytes) !String {
    if (s.len == 0) return "";
    if (std.mem.findScalar(u8, s, 0) != null) return error.InvalidText;
    return (try a.dupeSentinel(u8, s, 0)).ptr;
}

const Target = enum { folder, web, ics };

pub fn openWeb(bridge: Api, a: Allocator, target: Bytes) !void {
    if (!model.webAddress(target)) return error.InvalidUrl;
    if (bridge.open.?(try z(a, target), @backingInt(Target.web)) == 0) return error.OpenFailed;
}

pub fn label(key: [*c]const u8) callconv(.c) [*c]const u8 {
    const name = std.mem.span(key);
    return lang.text(std.meta.stringToEnum(lang.Key, name) orelse return key).ptr;
}

// Window is passed by value. Keep the callback context at a stable address
// even when the controller discards its inventory before requesting a new page.
const Previews = struct {
    const gpa = std.heap.c_allocator;
    memory: std.heap.ArenaAllocator = .init(gpa),
    provider: ?thumbnail.Provider = null,

    fn bind(self: *Previews, io: std.Io, kind: model.Kind, entries: []const model.Row) !c.YasspThumbnails {
        var next: std.heap.ArenaAllocator = .init(gpa);
        errdefer next.deinit();
        const a = next.allocator();
        const sources = try a.alloc(thumbnail.Source, entries.len);
        var shell: Bytes = "";
        for (sources, entries) |*source, *row| {
            // Only package directories, never a language's display-only file path.
            const path = row.entry.pack.path;
            if (row.dress) |part| {
                if (part.thumbnail.len == 0) {
                    source.* = .{};
                    continue;
                }
                if (shell.len == 0) shell = try a.dupe(u8, path);
                source.* = .{ .path = shell, .filename = try a.dupe(u8, part.thumbnail) };
            } else {
                source.* = .{
                    .path = try a.dupe(u8, path),
                    .ghost_dir = if (kind == .ghost) try a.dupe(u8, row.entry.pack.ghost_dir) else "",
                    .balloon = kind == .balloon,
                };
            }
        }
        if (self.provider == null) self.provider = .init(io, gpa);
        const callbacks = self.provider.?.bind(sources);
        self.memory.deinit();
        self.memory = next;
        return callbacks;
    }

    fn deinit(self: *Previews) void {
        if (self.provider) |*provider| provider.deinit();
        self.memory.deinit();
        gpa.destroy(self);
    }
};

pub const Window = struct {
    bridge: Api,
    view: View,
    previews: *Previews,
    pulse: wx.Pulse = .{ .context = null, .stop = null },

    pub fn init(a: Allocator, layout: Bytes) !Window {
        const bridge = try api();
        const view = bridge.create.?(try z(a, layout)) orelse return error.DialogUnavailable;
        errdefer bridge.destroy.?(view);
        const previews = try Previews.gpa.create(Previews);
        previews.* = .{};
        return .{ .bridge = bridge, .view = view, .previews = previews };
    }

    pub fn deinit(self: Window) void {
        self.bridge.destroy.?(self.view);
        self.previews.deinit();
    }

    pub fn layoutState(self: Window) ?Bytes {
        const data = self.bridge.layout.?(self.view) orelse return null;
        return std.mem.span(data);
    }

    pub fn present(self: Window) void {
        self.bridge.present.?(self.view);
    }

    pub fn page(self: Window, a: Allocator, context: model.Context, kind: model.Kind, foreign: Bytes, generation: u64, entries: []const model.Row) !void {
        const rows = try a.alloc(c.YasspExplorerRow, entries.len);
        for (rows, entries) |*row, entry| {
            const p = entry.entry.pack;
            const visible_path = if (p.path.len == 0 and entry.locale != null) lang.choicePath(entry.locale.?) else p.path;
            row.* = .{
                .key = try z(a, entry.key),
                .name = try z(a, p.name),
                .author = try z(a, entry.entry.author),
                .path = try z(a, visible_path),
                .group = if (entry.entry.group.len == 0) lang.text(.ex_base_group).ptr else try z(a, entry.entry.group),
                .sakura = try z(a, p.sakura),
                .kero = try z(a, p.kero),
                .url = try z(a, entry.entry.url),
                .result = try z(a, entry.result),
                .status = try z(a, entry.status),
                .installed = entry.entry.installed,
                .updated = entry.entry.updated,
                .actions = entry.actions,
                .current = @intFromBool(entry.current),
                .favorite = @intFromBool(context.preferences.favorite(entry.key)),
                .disabled = @intFromBool(entry.disabled),
                .logging = @intFromBool(entry.logging),
                .rank = entry.rank,
            };
        }
        const title = if (context.startup) lang.text(.ex_start) else if (context.owner) |owner|
            try a.printSentinel("{s} - {s}", .{ lang.text(.ex_title), owner.name }, 0)
        else
            lang.text(.ex_title);
        if (self.bridge.page.?(self.view, &.{
            .label = label,
            .kind = @tagName(kind).ptr,
            .owner = try z(a, foreign),
            .title = title.ptr,
            .rows = rows.ptr,
            .count = rows.len,
            .generation = generation,
            .startup = @intFromBool(context.startup),
            .busy = @intFromBool(context.busy),
            .developer = @intFromBool(context.developer),
            .thumbnails = try self.previews.bind(context.io, kind, entries),
        }) == 0) return error.DialogUnavailable;
    }

    pub fn poll(self: Window) !?c.YasspExplorerEvent {
        var event: c.YasspExplorerEvent = undefined;
        return switch (self.bridge.poll.?(self.view, &event)) {
            0 => null,
            1 => event,
            else => error.DialogUnavailable,
        };
    }

    pub fn confirm(self: Window, a: Allocator, key: lang.Key, details: Bytes) !bool {
        const question = try a.printSentinel("{s}\n\n{s}", .{ lang.text(key), details }, 0);
        return self.bridge.confirm.?(self.view, lang.text(.ex_title).ptr, question.ptr, self.pulse) == 1;
    }

    pub fn text(self: Window, a: Allocator, title: Bytes, content: Bytes) !void {
        self.bridge.text.?(self.view, try z(a, title), try z(a, content), self.pulse);
    }

    pub fn prompt(self: Window, a: Allocator, title: lang.Key, message: Bytes, initial: Bytes, filter: [:0]const u8) !?Bytes {
        const value = self.bridge.prompt.?(self.view, lang.text(title).ptr, try z(a, message), try z(a, initial), filter.ptr, self.pulse) orelse return null;
        return try a.dupe(u8, std.mem.span(value));
    }

    pub fn open(self: Window, a: Allocator, target: Bytes, mode: Target) !void {
        if (mode == .web) return openWeb(self.bridge, a, target);
        if (self.bridge.open.?(try z(a, target), @backingInt(mode)) == 0) return error.OpenFailed;
    }

    pub fn shortcut(self: Window, a: Allocator, exe: Bytes, base: Bytes, title: Bytes, paths: []const Bytes, startup: bool) !void {
        const list = try a.alloc(String, paths.len);
        for (paths, list) |path, *item| item.* = try z(a, path);
        if (self.bridge.shortcut.?(try z(a, exe), try z(a, base), try z(a, title), list.ptr, list.len, @intFromBool(startup)) == 0) return error.ShortcutFailed;
    }
};

pub fn showCalendar(a: Allocator, schedule: calendar.View, skin: Bytes, service: *const calendar.Service) !void {
    const title = if (skin.len == 0) lang.text(.ex_calendar) else try a.printSentinel("{s} - {s}", .{ lang.text(.ex_calendar), skin }, 0);
    const days = try a.alloc(c.YasspCalendarDay, schedule.days.len);
    for (days, schedule.days) |*day, source| day.* = .{ .date = source.date, .text = try z(a, source.text) };
    if ((try api()).calendar.?(&.{
        .label = label,
        .title = title.ptr,
        .days = days.ptr,
        .count = days.len,
        .foreground = schedule.foreground,
        .background = schedule.background,
        .highlight = schedule.highlight,
        .first_weekday = schedule.first_weekday,
        .generation = service.generation,
        .can_post = @intFromBool(service.owner != null),
    }) == 0) return error.DialogUnavailable;
}

pub fn calendarVisible(pump: bool, service: *calendar.Service) !bool {
    const bridge = try api();
    if (pump) {
        var event: c.YasspExplorerEvent = undefined;
        if (bridge.poll.?(null, &event) < 0) return error.DialogUnavailable;
    }
    const status = bridge.calendar.?(null);
    if (status > 1) service.read(@intCast(status));
    return status > 0;
}

pub fn calendarPost() !?@import("calendar/post.zig") {
    var entry: c.YasspCalendarPost = undefined;
    switch ((try api()).calendar_post.?(&entry)) {
        0 => return null,
        1 => return .{
            .generation = entry.generation,
            .provider = std.mem.span(entry.provider),
            .inbox = std.mem.span(entry.inbox),
            .authorized = entry.authorized == 1,
            .date = entry.date,
            .title = std.mem.span(entry.title),
            .time = std.mem.span(entry.time),
        },
        else => return error.DialogUnavailable,
    }
}

pub fn calendarPosted() void {
    const bridge = api() catch return;
    _ = bridge.calendar_post.?(null);
}

pub fn closeCalendar() void {
    const bridge = api() catch return;
    bridge.close_calendar.?();
}
