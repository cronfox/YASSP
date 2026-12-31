//! Map the form schema and widget actions to wxWidgets. Profile changes
//! and page navigation stay in the supervisor's settings controller.
const std = @import("std");
const win = @import("builtin").os.tag == .windows;
const wx = @import("../ui/wx.zig");
const c = wx.c;
const gtk = @import("../platform/gtk.zig");
const lang = @import("../i18n.zig");
const Settings = @import("../settings.zig");
const model = @import("model.zig");
const form = @import("form.zig");
const Allocator = std.mem.Allocator;
const String = [*:0]const u8;

fn kind(comptime k: form.Kind) c.YasspWxKind {
    return switch (k) {
        .language => c.YWX_LANGUAGE,
        .choice => c.YWX_CHOICE,
        .check => c.YWX_CHECK,
        .note => c.YWX_NOTE,
        .slider => c.YWX_SLIDER,
        .button => c.YWX_BUTTON,
        .pair => c.YWX_PAIR,
        .version => c.YWX_VERSION,
        .build => c.YWX_BUILD,
        .status => c.YWX_STATUS,
    };
}

pub const Adapter = struct {
    api: wx.Api,
    view: *c.YasspWxView,
    choice: ?wx.Choice,
    modal_depth: usize = 0,

    pub fn open() !Adapter {
        const api = try wx.get();
        const choice = wx.choice();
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
                    if ((r.kind != .choice or choice != null) and api.row.?(view, &row) == 0)
                        return error.SettingsDialogFailed;
                }
            }
        }
        if (api.finish.?(view) == 0) return error.SettingsDialogFailed;
        return .{ .api = api, .view = view, .choice = choice };
    }

    pub fn deinit(self: *Adapter) void {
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

    pub fn label(self: *Adapter, id: String, text: [:0]const u8) !void {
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
                        else => labels.text(@field(lang.Key, r.id)),
                    };
                    if (r.kind != .choice or self.choice != null) try self.label(r.id.ptr, text);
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

    fn ChoiceType(comptime key: lang.Key) type {
        return @FieldType(Settings, @tagName(key));
    }

    pub fn setChoice(self: *Adapter, comptime key: lang.Key, value: ChoiceType(key), labels: model.Labels) !void {
        const choices = std.enums.values(ChoiceType(key));
        var names: [choices.len]String = undefined;
        inline for (choices, 0..) |item, i| {
            const name: [:0]const u8 = if (key == .program_mode)
                labels.text(@field(lang.Key, "program_" ++ @tagName(item)))
            else if (item == .automatic)
                labels.text(.automatic)
            else
                comptime item.label() ++ "";
            names[i] = name.ptr;
        }
        if (self.choice.?(self.view, @tagName(key).ptr, @ptrCast(&names), names.len, @backingInt(value)) == 0)
            return error.SettingsDialogFailed;
    }

    pub fn selectedChoice(self: *Adapter, comptime key: lang.Key) !ChoiceType(key) {
        const selected = self.api.get_value.?(self.view, @tagName(key).ptr);
        const choices = std.enums.values(ChoiceType(key));
        if (selected < 0 or selected >= choices.len) return error.InvalidSelection;
        return choices[@intCast(selected)];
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

    pub fn helpItem(self: *Adapter, a: Allocator, items: []const @import("help.zig").Item, pulse: wx.Pulse) !usize {
        const labels = try a.alloc(String, items.len + 1);
        labels[0] = "YASSP".ptr;
        for (items, labels[1..]) |item, *slot| slot.* = lang.text(item.caption).ptr;
        const choice = self.api.help_item.?(self.view, labels.ptr, labels.len, pulse);
        if (choice < 0 or choice > labels.len) return error.SettingsDialogFailed;
        return @intCast(choice);
    }

    pub fn message(self: *Adapter, text: [:0]const u8) !void {
        try self.label("message", text);
    }

    pub fn importStatus(self: *Adapter, text: [:0]const u8) !void {
        try self.label("import_status", text);
    }

    pub fn poll(self: *Adapter) !model.Action {
        const id = self.api.poll.?(self.view) orelse return .idle;
        return std.meta.stringToEnum(model.Action, std.mem.span(id)) orelse error.IncompatibleWxBridge;
    }

    pub fn takeDrop(self: *Adapter, a: Allocator) !?[]const u8 {
        const path = self.api.take_drop.?(self.view) orelse return null;
        return try a.dupe(u8, std.mem.span(path));
    }

    pub fn copy(self: *Adapter, text: [:0]const u8) !void {
        if (self.api.copy.?(self.view, text.ptr) == 0) return error.ClipboardFailed;
    }

    pub fn openUrl(self: *Adapter, url: [:0]const u8) !void {
        if (self.api.open_url.?(self.view, url.ptr) == 0) return error.OpenUrlFailed;
    }
};
