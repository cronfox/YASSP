//! Modeless GTK preferences. Signals deliver actions to the shared controller.
const std = @import("std");
const model = @import("model.zig");
const form = @import("form.zig");
const lang = @import("../i18n.zig");
const gtk = @import("../platform/gtk.zig");
const W = gtk.Widget;
const Allocator = std.mem.Allocator;
const String = [*:0]const u8;
const Uris = [*]?[*:0]u8;

const Api = struct {
    gtk_key_snooper_install: *const fn (*const fn (?*W, *const State.KeyEvent, *State) callconv(.c) c_int, *State) callconv(.c) u32,
    gtk_key_snooper_remove: *const fn (u32) callconv(.c) void,
    gtk_list_box_select_row: *const fn (*W, *W) callconv(.c) void,
    gtk_list_box_get_selected_row: *const fn (*W) callconv(.c) ?*W,
    gtk_stack_set_visible_child: *const fn (*W, *W) callconv(.c) void,
    gtk_toggle_button_set_active: *const fn (*W, c_int) callconv(.c) void,
    gtk_toggle_button_get_active: *const fn (*W) callconv(.c) c_int,
    gtk_range_set_value: *const fn (*W, f64) callconv(.c) void,
    gtk_range_get_value: *const fn (*W) callconv(.c) f64,
    gtk_combo_box_text_append_text: *const fn (*W, String) callconv(.c) void,
    gtk_combo_box_text_remove_all: *const fn (*W) callconv(.c) void,
    gtk_combo_box_text_get_active_text: *const fn (*W) callconv(.c) ?[*:0]u8,
    gtk_combo_box_set_active: *const fn (*W, c_int) callconv(.c) void,
    gtk_combo_box_get_active: *const fn (*W) callconv(.c) c_int,
    gtk_combo_box_popup: *const fn (*W) callconv(.c) void,
    gtk_combo_box_popdown: *const fn (*W) callconv(.c) void,
    gtk_cell_layout_get_cells: *const fn (*W) callconv(.c) *const extern struct { data: *anyopaque },
    g_list_free: *const fn (*const anyopaque) callconv(.c) void,
    g_object_set: *const fn (*anyopaque, String, ...) callconv(.c) void,
    g_object_get: *const fn (*anyopaque, String, ...) callconv(.c) void,
    gtk_widget_set_tooltip_text: *const fn (*W, String) callconv(.c) void,
    gtk_window_get_focus: *const fn (*W) callconv(.c) ?*W,
    gtk_widget_is_ancestor: *const fn (*W, *W) callconv(.c) c_int,
    gtk_drag_dest_set: *const fn (*W, c_uint, ?*const anyopaque, c_int, c_uint) callconv(.c) void,
    gtk_drag_dest_add_uri_targets: *const fn (*W) callconv(.c) void,
    gtk_selection_data_get_uris: *const fn (*anyopaque) callconv(.c) ?Uris,
    g_strfreev: *const fn (Uris) callconv(.c) void,
    g_filename_from_uri: *const fn (String, *?[*:0]u8, ?*anyopaque) callconv(.c) ?[*:0]u8,
    g_type_name_from_instance: *const fn (*anyopaque) callconv(.c) String,
    gdk_atom_intern_static_string: *const fn (String) callconv(.c) *anyopaque,
    gtk_clipboard_get: *const fn (*anyopaque) callconv(.c) *anyopaque,
    gtk_clipboard_set_text: *const fn (*anyopaque, String, c_int) callconv(.c) void,
    gtk_show_uri_on_window: *const fn (*W, String, u32, ?*anyopaque) callconv(.c) c_int,
};

const footer = [_]model.Action{ .help, .ok, .cancel, .apply };

// Only schema IDs and integer limits go into GtkBuilder markup. All displayed
// text, including external translations, is assigned as plain text afterward.
const left = "<property name='xalign'>0</property>";
const wrap = left ++ "<property name='wrap'>True</property><property name='wrap-mode'>word-char</property><property name='lines'>3</property>";
const start = "<property name='halign'>start</property>";
const bold = "<attributes><attribute name='weight' value='bold'/></attributes>";

fn label(comptime id: []const u8, comptime width: []const u8, comptime props: []const u8) []const u8 {
    return "<object class='GtkLabel' id='" ++ id ++ "'>" ++
        "<property name='max-width-chars'>" ++ width ++ "</property>" ++
        "<property name='ellipsize'>end</property>" ++ props ++ "</object>";
}

fn button(comptime id: []const u8, comptime props: []const u8) []const u8 {
    return "<child><object class='GtkButton' id='" ++ id ++ "_button'>" ++ props ++
        "<child>" ++ label(id, "32", "") ++ "</child></object></child>";
}

fn rowXml(comptime row: form.Row) []const u8 {
    const id = row.id;
    const horizontal = "<child><object class='GtkBox'><property name='spacing'>6</property>";
    const end = "</object></child>";
    return switch (row.kind) {
        .language => "<child>" ++ label(id, "48", left ++ "<property name='mnemonic-widget'>languages</property>") ++ "</child>" ++
            horizontal ++ "<child><object class='GtkComboBoxText' id='languages'>" ++
            "<property name='hexpand'>True</property><property name='width-request'>176</property>" ++ end ++
            button(row.other.?, "") ++ end,
        .check => "<child><object class='GtkCheckButton' id='" ++ id ++ "_check'>" ++
            "<child>" ++ label(id, "52", wrap) ++ "</child>" ++ end,
        .slider => horizontal ++
            "<child>" ++ label(id, "30", wrap ++ "<property name='mnemonic-widget'>" ++ id ++ "_scale</property>") ++ "</child>" ++
            "<child><object class='GtkScale' id='" ++ id ++ "_scale'>" ++
            "<property name='adjustment'>" ++ id ++ "_adjustment</property>" ++
            "<property name='can-focus'>True</property><property name='hexpand'>True</property>" ++
            "<property name='width-request'>160</property><property name='digits'>0</property>" ++
            "<property name='draw-value'>True</property><property name='value-pos'>right</property>" ++ end ++ end,
        .button, .version => button(id, start),
        .pair => horizontal ++ "<property name='homogeneous'>True</property>" ++ button(id, "") ++ button(row.other.?, "") ++ end,
        .note, .status, .build, .backend => "<child>" ++ label(id, "52", wrap) ++ "</child>",
    };
}

const layout = blk: {
    @setEvalBranchQuota(200_000);
    const header, const body = std.mem.cut(u8, @embedFile("gtk.ui"), "<!-- adjustments -->").?;
    const chrome, const panels = std.mem.cut(u8, body, "<!-- categories -->").?;
    const stack, const groups = std.mem.cut(u8, panels, "<!-- pages -->").?;
    const sizes, const tail = std.mem.cut(u8, groups, "<!-- scale captions -->").?;

    var adjustments: []const u8 = "";
    var captions: []const u8 = "";
    var categories: []const u8 = "";
    var pages: []const u8 = "";
    var buttons: []const model.Action = &footer;
    for (std.enums.values(model.Page)) |page| {
        const name = @tagName(page);
        categories = categories ++ "<child><object class='GtkListBoxRow' id='" ++ name ++ "_row'><child>" ++
            label(name, "18", left ++ "<property name='width-chars'>14</property>" ++
                "<property name='margin-start'>6</property><property name='margin-end'>6</property>" ++
                "<property name='margin-top'>3</property><property name='margin-bottom'>3</property>") ++
            "</child></object></child>";
        pages = pages ++ "<child><object class='GtkBox' id='" ++ name ++ "_page'>" ++
            "<property name='orientation'>vertical</property><property name='spacing'>8</property>" ++
            "<child>" ++ label(@tagName(form.heading(page)), "56", left ++ "<property name='width-chars'>48</property>" ++ bold) ++ "</child>";
        for (form.sections(page)) |section| {
            pages = pages ++ "<child><object class='GtkFrame'>" ++
                "<child type='label'>" ++ label(@tagName(section.title), "48", left) ++ "</child>" ++
                "<child><object class='GtkBox'><property name='orientation'>vertical</property>" ++
                "<property name='margin'>9</property><property name='spacing'>5</property>";
            for (section.rows) |row| {
                pages = pages ++ rowXml(row);
                switch (row.kind) {
                    .slider => {
                        adjustments = adjustments ++ std.fmt.comptimePrint(
                            \\<object class='GtkAdjustment' id='{s}_adjustment'>
                            \\  <property name='lower'>{d}</property><property name='upper'>{d}</property>
                            \\  <property name='step-increment'>1</property><property name='page-increment'>10</property>
                            \\</object>
                        , .{ row.id, row.min, row.max });
                        captions = captions ++ "<widget name='" ++ row.id ++ "'/>";
                    },
                    .button, .pair, .version => buttons = buttons ++ [_]model.Action{@field(model.Action, row.id)},
                    else => {},
                }
                if (row.other) |id| buttons = buttons ++ [_]model.Action{@field(model.Action, id)};
            }
            pages = pages ++ "</object></child></object></child>";
        }
        pages = pages ++ "</object></child>";
    }
    break :blk .{
        .xml = header ++ adjustments ++ chrome ++ categories ++ stack ++ pages ++ sizes ++ captions ++ tail ++ "",
        .buttons = buttons,
    };
};

fn firstControl(comptime page: model.Page) [:0]const u8 {
    for (form.sections(page)) |section| {
        for (section.rows) |row| switch (row.kind) {
            .language => return "languages",
            .check => return row.id ++ "_check",
            .slider => return row.id ++ "_scale",
            .button, .pair, .version => return row.id ++ "_button",
            .note, .build, .backend, .status => {},
        };
    }
    unreachable;
}

pub const Adapter = struct {
    // Adapter moves when returned from open; signal data and the asynchronous
    // file chooser must keep the same address until the widgets are destroyed.
    state: *State,
    a: Allocator,

    pub fn open(a: Allocator) !Adapter {
        const api = try gtk.load(Api);
        const s = try a.create(State);
        errdefer a.destroy(s);
        s.* = .{
            .api = api,
            .ui = try gtk.Builder.init(layout.xml),
        };
        const top = s.ui.get("settings");
        const combo = s.ui.get("languages");
        // GtkComboBoxText shares this text renderer with its popup. A very
        // long external name must not enlarge either the menu or the window.
        const cells = api.gtk_cell_layout_get_cells(combo);
        api.g_object_set(cells.data, "ellipsize", @as(c_int, 2), @as(String, "max-width-chars"), @as(c_int, 28), @as(?String, null));
        api.g_list_free(cells);
        // Show only the contents. categories() can then hide individual rows
        // before the window is presented, without hiding their child labels.
        gtk.api.gtk_widget_show_all(s.ui.get("content"));
        gtk.connect(combo, "changed", State.languageChanged, s);
        gtk.connect(s.ui.get("categories"), "row-selected", State.category, s);
        inline for (layout.buttons) |action| {
            gtk.connect(s.ui.get(@tagName(action) ++ "_button"), "clicked", State.clicked, s);
        }
        gtk.connect(top, "delete-event", State.close, s);
        gtk.connect(top, "key-press-event", State.key, s);
        s.observer = api.gtk_key_snooper_install(State.observeKey, s);
        api.gtk_drag_dest_set(top, 7, null, 0, 2); // GTK_DEST_DEFAULT_ALL, GDK_ACTION_COPY
        api.gtk_drag_dest_add_uri_targets(top);
        gtk.connect(top, "drag-data-received", State.drop, s);

        gtk.parent = top;
        return .{ .state = s, .a = a };
    }

    pub fn deinit(self: *Adapter) void {
        const s = self.state;
        gtk.parent = null;
        s.api.gtk_key_snooper_remove(s.observer);
        s.chooser.deinit();
        s.api.gtk_combo_box_popdown(s.ui.get("languages"));
        gtk.closeWindow(s.ui.get("settings"));
        s.ui.deinit();
        if (s.dropped) |path| gtk.api.g_free(path);
        self.a.destroy(s);
    }

    pub fn raise(self: *Adapter) void {
        if (self.state.chooser.dialog == null) gtk.api.gtk_window_present(self.state.ui.get("settings"));
    }

    pub fn backend(self: *Adapter) model.Backend {
        const name = self.state.api.g_type_name_from_instance(gtk.api.gdk_display_get_default());
        return if (std.mem.eql(u8, std.mem.span(name), "GdkWaylandDisplay")) .wayland else .x11;
    }

    pub fn translate(self: *Adapter, labels: model.Labels) !void {
        const ui = self.state.ui;
        gtk.api.gtk_window_set_title(ui.get("settings"), labels.text(.settings_title));
        inline for (std.enums.values(model.Page)) |page| {
            const heading = comptime form.heading(page);
            gtk.api.gtk_label_set_text(ui.get(@tagName(heading)), labels.text(heading));
            inline for (comptime form.sections(page)) |section| {
                gtk.api.gtk_label_set_text(ui.get(@tagName(section.title)), labels.text(section.title));
                inline for (section.rows) |row| {
                    const text = switch (row.kind) {
                        .version => model.version,
                        .build => model.build,
                        .backend => self.backend().name(),
                        .status => continue,
                        else => labels.text(@field(lang.Key, row.id)),
                    };
                    gtk.api.gtk_label_set_text(ui.get(row.id), text);
                    if (row.other) |id| gtk.api.gtk_label_set_text(ui.get(id), labels.text(@field(lang.Key, id)));
                }
            }
        }
        inline for (footer) |action| {
            const id = @tagName(action);
            gtk.api.gtk_label_set_text(ui.get(id), labels.text(@field(lang.Key, id)));
        }
    }

    pub fn categories(self: *Adapter, pages: []const model.Page, selected: model.Page, labels: model.Labels) !void {
        const s = self.state;
        s.updating = true;
        defer s.updating = false;
        inline for (comptime std.meta.fieldNames(model.Page)) |name| {
            const page = @field(model.Page, name);
            const visible = std.mem.findScalar(model.Page, pages, page) != null;
            if (visible) gtk.api.gtk_label_set_text(s.ui.get(name), labels.text(page.key()));
            gtk.api.gtk_widget_set_visible(s.ui.get(name ++ "_row"), @intFromBool(visible));
        }
        const row = s.pageWidget(selected, "_row");
        s.api.gtk_list_box_select_row(s.ui.get("categories"), row);
        if (s.api.gtk_window_get_focus(s.ui.get("settings")) == null) gtk.api.gtk_widget_grab_focus(row);
    }

    pub fn showPage(self: *Adapter, page: model.Page) void {
        const s = self.state;
        const stack = s.ui.get("pages");
        const panel = s.pageWidget(page, "_page");
        if (s.api.gtk_window_get_focus(s.ui.get("settings"))) |focus| {
            // Disabling developer mode removes the very page holding focus.
            if (s.api.gtk_widget_is_ancestor(focus, stack) != 0 and s.api.gtk_widget_is_ancestor(focus, panel) == 0)
                gtk.api.gtk_widget_grab_focus(s.pageWidget(page, "_row"));
        }
        s.api.gtk_stack_set_visible_child(stack, panel);
    }

    pub fn check(self: *Adapter, comptime key: lang.Key, value: bool) void {
        const s = self.state;
        s.api.gtk_toggle_button_set_active(s.ui.get(@tagName(key) ++ "_check"), @intFromBool(value));
    }

    pub fn checked(self: *Adapter, comptime key: lang.Key) bool {
        const s = self.state;
        return s.api.gtk_toggle_button_get_active(s.ui.get(@tagName(key) ++ "_check")) != 0;
    }

    pub fn setNumber(self: *Adapter, comptime key: lang.Key, value: u16) void {
        const s = self.state;
        s.api.gtk_range_set_value(s.ui.get(@tagName(key) ++ "_scale"), @floatFromInt(value));
    }

    pub fn number(self: *Adapter, comptime key: lang.Key) u16 {
        const s = self.state;
        return @intFromFloat(@round(s.api.gtk_range_get_value(s.ui.get(@tagName(key) ++ "_scale"))));
    }

    pub fn languages(self: *Adapter, list: model.Languages, labels: model.Labels) !void {
        const s = self.state;
        s.updating = true;
        defer s.updating = false;
        const combo = s.ui.get("languages");
        s.api.gtk_combo_box_text_remove_all(combo);
        for (0..list.len()) |index| {
            s.api.gtk_combo_box_text_append_text(combo, list.name(index, labels));
        }
        s.row_count = @intCast(list.len());
        s.api.gtk_combo_box_set_active(combo, @intCast(list.selected));
    }

    pub fn selectedLanguage(self: *Adapter) !usize {
        const s = self.state;
        const index = s.api.gtk_combo_box_get_active(s.ui.get("languages"));
        if (index < 0) return error.InvalidSelection;
        return @intCast(index);
    }

    pub fn message(self: *Adapter, text: [:0]const u8) !void {
        gtk.api.gtk_label_set_text(self.state.ui.get("message"), text);
    }

    pub fn importStatus(self: *Adapter, text: [:0]const u8) !void {
        gtk.api.gtk_label_set_text(self.state.ui.get("import_status"), text);
    }

    pub fn copy(self: *Adapter, text: [:0]const u8) !void {
        const api = self.state.api;
        const clipboard = api.gtk_clipboard_get(api.gdk_atom_intern_static_string("CLIPBOARD"));
        api.gtk_clipboard_set_text(clipboard, text, @intCast(text.len));
    }

    pub fn openUrl(self: *Adapter, url: [:0]const u8) !void {
        const s = self.state;
        if (s.api.gtk_show_uri_on_window(s.ui.get("settings"), url, 0, null) == 0) return error.OpenUrlFailed;
    }

    pub fn poll(self: *Adapter) !model.Action {
        const s = self.state;
        // Stop at a supervisor action, and bound the work under a flood of
        // events. Modal GTK dialogs may have already dispatched a signal.
        for (0..64) |_| {
            if (s.pending != .idle or s.dropped != null or s.chooser.accepted != null) break;
            if (gtk.api.g_main_context_iteration(null, 0) == 0) break;
        }
        const pending = s.pending;
        s.pending = .idle;
        return pending;
    }

    pub fn chooseLanguage(self: *Adapter) !void {
        const s = self.state;
        try s.chooser.show(s.ui.get("settings"), .language);
    }

    pub fn takeImport(self: *Adapter, a: Allocator) !?[]const u8 {
        const s = self.state;
        if (s.dropped) |path| {
            s.dropped = null;
            defer gtk.api.g_free(path);
            return try a.dupe(u8, std.mem.span(path));
        }
        if (s.chooser.accepted != null) {
            if (gtk.heldActivation()) |key| s.activation_key = key.symbol;
        }
        return s.chooser.take(a);
    }
};

const State = struct {
    api: *const Api,
    ui: gtk.Builder,
    row_count: c_int = 0,
    observer: u32 = 0,
    activation_key: ?c_uint = null,
    chooser: gtk.Chooser = .{},
    dropped: ?[*:0]u8 = null,
    pending: model.Action = .idle,
    updating: bool = false,

    fn pageWidget(self: *State, page: model.Page, comptime suffix: [:0]const u8) *W {
        return switch (page) {
            inline else => |p| self.ui.get(@tagName(p) ++ suffix),
        };
    }

    fn languageChanged(combo: *W, self: *State) callconv(.c) void {
        const text = self.api.gtk_combo_box_text_get_active_text(combo) orelse return;
        defer gtk.api.g_free(text);
        self.api.gtk_widget_set_tooltip_text(combo, text);
        if (!self.updating) self.pending = .language_changed;
    }

    fn category(_: *W, selected: ?*W, self: *State) callconv(.c) void {
        if (self.updating) return;
        const row = selected orelse return;
        inline for (comptime std.meta.fieldNames(model.Page)) |name| {
            if (row == self.ui.get(name ++ "_row")) {
                self.pending = @field(model.Page, name).action();
                return;
            }
        }
    }

    fn buttonAction(self: *State, widget: ?*W) ?model.Action {
        inline for (layout.buttons) |action| {
            if (widget == self.ui.get(@tagName(action) ++ "_button")) return action;
        }
        return null;
    }

    fn clicked(widget: *W, self: *State) callconv(.c) void {
        self.pending = self.buttonAction(widget).?;
    }

    fn close(_: *W, _: *anyopaque, self: *State) callconv(.c) c_int {
        self.pending = .cancel;
        return 1; // The supervisor destroys the chooser before the parent.
    }

    const KeyEvent = extern struct {
        kind: c_int,
        window: *anyopaque,
        send_event: i8,
        time: u32,
        state: c_uint,
        keyval: c_uint,
    };

    fn comboOpen(self: *State) bool {
        var shown: c_int = 0;
        self.api.g_object_get(self.ui.get("languages"), "popup-shown", &shown, @as(?String, null));
        return shown != 0;
    }

    // Watch releases across native grabs and focus changes. Auto-repeat must
    // not submit the draft after a popup closes or a button hides its page.
    fn observeKey(_: ?*W, event: *const KeyEvent, self: *State) callconv(.c) c_int {
        switch (event.keyval) {
            0xff0d, 0xff8d, 0xff1b, ' ' => {},
            else => return 0,
        }
        if (event.kind == 9) { // GDK_KEY_RELEASE
            if (self.activation_key == event.keyval) self.activation_key = null;
        } else if (self.chooser.dialog != null) {
            // Do not consume chooser input. Ignore repeats only after focus
            // returns to the parent and before the physical release.
            self.activation_key = event.keyval;
        } else if (self.activation_key == event.keyval) {
            return 1;
        } else if (self.comboOpen()) self.activation_key = event.keyval;
        return 0;
    }

    fn key(top: *W, event: *const KeyEvent, self: *State) callconv(.c) c_int {
        const combo = self.ui.get("languages");
        if (self.comboOpen()) return 0; // The popup owns Escape, Enter and navigation.
        const focus = self.api.gtk_window_get_focus(top);
        const ctrl = event.state & 4 != 0;
        switch (event.keyval) {
            0xff0d, 0xff8d, ' ' => self.activation_key = event.keyval,
            else => {},
        }
        switch (event.keyval) {
            'o', 'O' => {
                if (!ctrl) return 0;
                self.pending = .import_language;
            },
            0xff09, 0xfe20 => { // Tab, ISO_Left_Tab: treat the sidebar as one tab stop.
                const widget = focus orelse return 0;
                const back = event.keyval == 0xfe20 or event.state & 1 != 0;
                // Ctrl+Up/Down moves the sidebar cursor without selecting.
                const sidebar = self.ui.get("categories");
                const selected = if (!back and self.api.gtk_widget_is_ancestor(widget, sidebar) != 0)
                    self.api.gtk_list_box_get_selected_row(sidebar)
                else
                    null;
                inline for (comptime std.meta.fieldNames(model.Page)) |name| {
                    const first = self.ui.get(comptime firstControl(@field(model.Page, name)));
                    const row = self.ui.get(name ++ "_row");
                    if (selected == row) {
                        gtk.api.gtk_widget_grab_focus(first);
                        return 1;
                    }
                    if (back and (widget == first or self.api.gtk_widget_is_ancestor(widget, first) != 0)) {
                        gtk.api.gtk_widget_grab_focus(row);
                        return 1;
                    }
                }
                return 0;
            },
            0xff1b => self.pending = .cancel, // Escape
            0xff0d, 0xff8d => { // Return, keypad Enter
                if (!ctrl and self.buttonAction(focus) != null) return 0;
                self.pending = if (ctrl) .apply else .ok;
            },
            0xff51, 0xff53, 0xff54, ' ' => {
                const widget = focus orelse return 0;
                if (widget != combo and self.api.gtk_widget_is_ancestor(widget, combo) == 0) return 0;
                if (event.keyval == ' ' or (event.keyval == 0xff54 and event.state & 8 != 0)) {
                    self.api.gtk_combo_box_popup(combo);
                } else if (event.keyval == 0xff54) {
                    return 0; // Unmodified Down uses the native combo binding.
                } else {
                    const step: c_int = if (event.keyval == 0xff51) -1 else 1;
                    self.api.gtk_combo_box_set_active(combo, @mod(self.api.gtk_combo_box_get_active(combo) + step, self.row_count));
                }
            },
            else => return 0,
        }
        return 1;
    }

    fn drop(_: *W, _: *anyopaque, _: c_int, _: c_int, data: *anyopaque, _: c_uint, _: u32, self: *State) callconv(.c) void {
        const path = self.dropPath(data) orelse {
            self.pending = .invalid_drop;
            return;
        };
        if (self.dropped) |previous| gtk.api.g_free(previous);
        self.dropped = path;
    }

    fn dropPath(self: *State, data: *anyopaque) ?[*:0]u8 {
        const uris = self.api.gtk_selection_data_get_uris(data) orelse return null;
        defer self.api.g_strfreev(uris);
        const uri = uris[0] orelse return null;
        if (uris[1] != null) return null;
        var host: ?[*:0]u8 = null;
        defer if (host) |name| gtk.api.g_free(name);
        const path = self.api.g_filename_from_uri(uri, &host, null) orelse return null;
        if (localFile(if (host) |name| std.mem.span(name) else "", std.mem.span(path))) return path;
        gtk.api.g_free(path);
        return null;
    }
};

fn localFile(host: []const u8, path: []const u8) bool {
    return (host.len == 0 or std.ascii.eqlIgnoreCase(host, "localhost")) and
        std.fs.path.isAbsolutePosix(path) and std.mem.findAny(u8, path, "\r\n\x01") == null;
}

test "language drops never interpret a remote URI's path as a local import" {
    try std.testing.expect(!localFile("other-host", "/tmp/profile.lang"));
    try std.testing.expect(!localFile("", "relative.lang"));
    try std.testing.expect(!localFile("", "/tmp/foo.lang\n/another.lang"));
    try std.testing.expect(localFile("LOCALHOST", "/tmp/日本語/ja.LANG"));
}
