//! The optional toolkit only handles widgets. It receives a description of
//! the same pages as GTK and USER32, never a Settings object or profile path.
const std = @import("std");
const win = @import("builtin").os.tag == .windows;
const release = @import("release");
const c = @import("wx_bridge");
const Library = @import("../platform/library.zig");
const gtk = @import("../platform/gtk.zig");
const Chooser = if (win) @import("../platform/file_win32.zig").Chooser else gtk.Chooser;
const lang = @import("../i18n.zig");
const model = @import("model.zig");
const form = @import("form.zig");
const Allocator = std.mem.Allocator;
const String = [*:0]const u8;
const Api = *const c.YasspWxApi;

// wx registers native classes and callbacks for the life of the process.
// Load once from the installation, never the profile or working directory.
var loaded: ?Api = null;
fn load(a: Allocator, exe: []const u8) !Api {
    if (loaded) |api| return api;
    const dir = std.fs.path.dirname(exe) orelse return error.MissingExecutableDirectory;
    const path = try std.fs.path.joinZ(a, &.{ dir, release.wx_name });
    defer a.free(path);
    const lib = try Library.open(a, path);
    errdefer lib.close();
    const bind = lib.lookup(*const fn () callconv(.c) ?Api, "yassp_wx_api_v1") orelse return error.IncompatibleWxBridge;
    const api = bind() orelse return error.IncompatibleWxBridge;
    loaded = api;
    return api;
}

/// wxMSW's helper windows outlive the dialog. Clipboard clients can send
/// synchronous messages even after the data itself has been flushed.
pub fn idle() void {
    if (loaded == null) return;
    const user = @import("../platform/win32.zig");
    var msg: user.Message = undefined;
    for (0..8) |_| {
        if (user.PeekMessageW(&msg, 0, 0, 0, user.pm_remove) == 0) return;
        if (msg.message == user.wm_quit) {
            user.PostQuitMessage(@bitCast(@as(u32, @truncate(msg.wparam))));
            return;
        }
        _ = user.DispatchMessageW(&msg);
    }
}

fn kind(comptime k: form.Kind) c.YasspWxKind {
    return switch (k) {
        .language => c.YWX_LANGUAGE,
        .check => c.YWX_CHECK,
        .note => c.YWX_NOTE,
        .slider => c.YWX_SLIDER,
        .button => c.YWX_BUTTON,
        .pair => c.YWX_PAIR,
        .version => c.YWX_VERSION,
        .build => c.YWX_BUILD,
        .backend => c.YWX_BACKEND,
        .status => c.YWX_STATUS,
    };
}

pub const Adapter = struct {
    api: Api,
    view: *c.YasspWxView,
    chooser: Chooser = .{},
    modal_depth: usize = 0,

    pub fn open(a: Allocator, exe: []const u8) !Adapter {
        if (!win) try gtk.init();
        const api = try load(a, exe);
        const view = api.create.?() orelse return error.SettingsDialogFailed;
        errdefer api.destroy.?(view);
        inline for (std.enums.values(model.Page)) |page| {
            if (api.page.?(view, @tagName(page).ptr, @tagName(form.heading(page)).ptr) == 0) return error.SettingsDialogFailed;
            inline for (comptime form.sections(page)) |section| {
                if (api.section.?(view, @tagName(section.title).ptr) == 0) return error.SettingsDialogFailed;
                inline for (section.rows) |r| {
                    const row = c.YasspWxRow{
                        .kind = kind(r.kind),
                        .id = r.id.ptr,
                        .other = if (r.other) |id| id.ptr else null,
                        .min = r.min,
                        .max = r.max,
                    };
                    if (api.row.?(view, &row) == 0) return error.SettingsDialogFailed;
                }
            }
        }
        if (api.finish.?(view) == 0) return error.SettingsDialogFailed;
        if (!win) gtk.parent = @ptrFromInt(api.handle.?(view));
        return .{ .api = api, .view = view };
    }

    pub fn deinit(self: *Adapter) void {
        self.chooser.deinit();
        if (!win) gtk.parent = null;
        self.api.destroy.?(self.view);
    }

    pub fn raise(self: *Adapter) void {
        if (self.modal_depth == 0) self.api.present.?(self.view);
    }

    pub fn suspendDialog(self: *Adapter) void {
        self.modal_depth += 1;
        if (self.modal_depth == 1) self.api.enable.?(self.view, 0, 0);
    }

    pub fn resumeDialog(self: *Adapter) void {
        self.modal_depth -= 1;
        if (self.modal_depth == 0) {
            const code = if (win) 0 else if (gtk.heldActivation()) |key| key.code else 0;
            self.api.enable.?(self.view, 1, code);
        }
    }

    pub fn backend(_: *Adapter) model.Backend {
        return if (win) .wx_msw else .wx_gtk;
    }

    fn label(self: *Adapter, id: String, text: [:0]const u8) !void {
        if (self.api.label.?(self.view, id, text.ptr) == 0) return error.SettingsDialogFailed;
    }

    pub fn translate(self: *Adapter, labels: model.Labels) !void {
        inline for ([_]lang.Key{ .settings_title, .help, .ok, .cancel, .apply }) |key| try self.label(@tagName(key).ptr, labels.text(key));
        inline for (std.enums.values(model.Page)) |page| {
            const heading = comptime form.heading(page);
            try self.label(@tagName(heading).ptr, labels.text(heading));
            inline for (comptime form.sections(page)) |section| {
                try self.label(@tagName(section.title).ptr, labels.text(section.title));
                inline for (section.rows) |r| {
                    const text = switch (r.kind) {
                        .status => continue,
                        .version => model.version,
                        .build => model.build,
                        .backend => self.backend().name(),
                        else => labels.text(@field(lang.Key, r.id)),
                    };
                    try self.label(r.id.ptr, text);
                    if (r.other) |id| try self.label(id.ptr, labels.text(@field(lang.Key, id)));
                }
            }
        }
    }

    pub fn categories(self: *Adapter, pages: []const model.Page, selected: model.Page, labels: model.Labels) !void {
        var ids: [std.enums.values(model.Page).len]String = undefined;
        var captions: [ids.len]String = undefined;
        for (pages, 0..) |page, i| {
            ids[i] = @tagName(page).ptr;
            captions[i] = labels.text(page.key()).ptr;
        }
        if (self.api.categories.?(self.view, @ptrCast(&ids), @ptrCast(&captions), @intCast(pages.len), @tagName(selected).ptr) == 0)
            return error.SettingsDialogFailed;
    }

    pub fn showPage(self: *Adapter, page: model.Page) void {
        self.api.show_page.?(self.view, @tagName(page).ptr);
    }

    pub fn check(self: *Adapter, comptime key: lang.Key, value: bool) void {
        self.api.set_value.?(self.view, @tagName(key).ptr, @intFromBool(value));
    }

    pub fn checked(self: *Adapter, comptime key: lang.Key) bool {
        return self.api.get_value.?(self.view, @tagName(key).ptr) != 0;
    }

    pub fn setNumber(self: *Adapter, comptime key: lang.Key, value: u16) void {
        self.api.set_value.?(self.view, @tagName(key).ptr, value);
    }

    pub fn number(self: *Adapter, comptime key: lang.Key) u16 {
        return @intCast(self.api.get_value.?(self.view, @tagName(key).ptr));
    }

    pub fn languages(self: *Adapter, list: model.Languages, labels: model.Labels) !void {
        // In addition to the catalog there may be automatic and a missing ID.
        var names: [lang.max_choices + 2]String = undefined;
        for (0..list.len()) |i| names[i] = list.name(i, labels).ptr;
        if (self.api.languages.?(self.view, @ptrCast(&names), @intCast(list.len()), @intCast(list.selected)) == 0)
            return error.SettingsDialogFailed;
    }

    pub fn selectedLanguage(self: *Adapter) !usize {
        return std.math.cast(usize, self.api.selected_language.?(self.view)) orelse error.InvalidSelection;
    }

    pub fn message(self: *Adapter, text: [:0]const u8) !void {
        try self.label("message", text);
    }

    pub fn importStatus(self: *Adapter, text: [:0]const u8) !void {
        try self.label("import_status", text);
    }

    pub fn poll(self: *Adapter) !model.Action {
        if (!win and self.chooser.dialog != null) {
            // The chooser is a GtkNativeDialog, not a wx widget. Stop at its
            // response so the supervisor imports before the next draft action.
            for (0..64) |_| {
                if (self.chooser.accepted != null or gtk.api.g_main_context_iteration(null, 0) == 0) break;
            }
            return .idle;
        }
        const id = self.api.poll.?(self.view) orelse return .idle;
        return std.meta.stringToEnum(model.Action, std.mem.span(id)) orelse error.IncompatibleWxBridge;
    }

    fn choosing(self: *const Adapter) bool {
        return if (win) self.chooser.active() else self.chooser.dialog != null;
    }

    pub fn chooseLanguage(self: *Adapter) !void {
        if (self.choosing()) return;
        self.suspendDialog();
        errdefer self.resumeDialog();
        try self.chooser.show(if (win) self.api.handle.?(self.view) else gtk.parent.?, .language);
    }

    pub fn takeImport(self: *Adapter, a: Allocator) !?[]const u8 {
        if (!self.choosing()) {
            const path = self.api.take_drop.?(self.view) orelse return null;
            return try a.dupe(u8, std.mem.span(path));
        }
        defer if (!self.choosing()) self.resumeDialog();
        if (!win) return self.chooser.take(a);
        const path = try self.chooser.take(a) orelse return null;
        defer a.free(path);
        return try std.unicode.utf16LeToUtf8Alloc(a, path);
    }

    pub fn copy(self: *Adapter, text: [:0]const u8) !void {
        if (self.api.copy.?(self.view, text.ptr) == 0) return error.ClipboardFailed;
    }

    pub fn openUrl(self: *Adapter, url: [:0]const u8) !void {
        if (self.api.open_url.?(self.view, url.ptr) == 0) return error.OpenUrlFailed;
    }
};
