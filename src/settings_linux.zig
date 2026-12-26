//! Modeless preferences. GTK owns the draft in its native controls; only
//! Apply and OK publish a snapshot to the supervisor's main loop.
const std = @import("std");
const Settings = @import("settings.zig");
const lang = @import("i18n.zig");
const gtk = @import("gtk.zig");
const W = gtk.Widget;
const Allocator = std.mem.Allocator;
const String = [*:0]const u8;
const Uris = [*]?[*:0]u8;

const Api = struct {
    gtk_key_snooper_install: *const fn (*const fn (?*W, *const State.KeyEvent, *State) callconv(.c) c_int, *State) callconv(.c) u32,
    gtk_key_snooper_remove: *const fn (u32) callconv(.c) void,
    gtk_list_box_select_row: *const fn (*W, *W) callconv(.c) void,
    gtk_stack_set_visible_child: *const fn (*W, *W) callconv(.c) void,
    gtk_toggle_button_set_active: *const fn (*W, c_int) callconv(.c) void,
    gtk_toggle_button_get_active: *const fn (*W) callconv(.c) c_int,
    gtk_combo_box_text_append: *const fn (*W, String, String) callconv(.c) void,
    gtk_combo_box_text_remove_all: *const fn (*W) callconv(.c) void,
    gtk_combo_box_text_get_active_text: *const fn (*W) callconv(.c) ?[*:0]u8,
    gtk_combo_box_set_active: *const fn (*W, c_int) callconv(.c) void,
    gtk_combo_box_get_active: *const fn (*W) callconv(.c) c_int,
    gtk_combo_box_get_active_id: *const fn (*W) callconv(.c) ?String,
    gtk_combo_box_set_active_id: *const fn (*W, String) callconv(.c) c_int,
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
};

const checks = .{ "ghost_menu", "music", "video" };

pub const Window = struct {
    // Window moves when returned from open; signal data and the asynchronous
    // file chooser must keep the same address until the widgets are destroyed.
    state: *State,
    a: Allocator,

    pub fn open(a: Allocator, initial: Settings) !Window {
        const api = try gtk.load(Api);
        const s = try a.create(State);
        errdefer a.destroy(s);
        s.* = .{
            .api = api,
            .ui = try gtk.Builder.init(@embedFile("settings.ui")),
        };
        const top = s.ui.get("settings");
        const combo = s.ui.get("languages");
        // GtkComboBoxText shares this text renderer with its popup. A very
        // long external name must not enlarge either the menu or the window.
        const cells = api.gtk_cell_layout_get_cells(combo);
        api.g_object_set(cells.data, "ellipsize", @as(c_int, 2), @as(String, "max-width-chars"), @as(c_int, 28), @as(?String, null));
        api.g_list_free(cells);
        inline for (checks) |name| {
            api.gtk_toggle_button_set_active(s.ui.get(name ++ "_check"), @intFromBool(@field(initial, name)));
        }
        gtk.connect(combo, "changed", State.languageChanged, s);
        s.translate(initial.language);
        gtk.connect(s.ui.get("categories"), "row-selected", State.category, s);
        inline for (.{ "ok", "cancel", "apply", "import" }) |name| {
            gtk.connect(s.ui.get(name ++ "_button"), "clicked", State.clicked, s);
        }
        gtk.connect(top, "delete-event", State.close, s);
        gtk.connect(top, "key-press-event", State.key, s);
        s.observer = api.gtk_key_snooper_install(State.observeKey, s);
        api.gtk_drag_dest_set(top, 7, null, 0, 2); // GTK_DEST_DEFAULT_ALL, GDK_ACTION_COPY
        api.gtk_drag_dest_add_uri_targets(top);
        gtk.connect(top, "drag-data-received", State.drop, s);

        gtk.api.gtk_widget_show_all(top);
        const general = s.ui.get("general_row");
        api.gtk_list_box_select_row(s.ui.get("categories"), general);
        gtk.api.gtk_widget_grab_focus(general);
        gtk.parent = top;
        return .{ .state = s, .a = a };
    }

    pub fn deinit(self: *Window) void {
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

    pub fn raise(self: *Window) void {
        if (self.state.chooser.dialog == null) gtk.api.gtk_window_present(self.state.ui.get("settings"));
    }

    pub fn closed(self: *const Window) bool {
        return self.state.done;
    }

    pub fn poll(self: *Window) !?Settings {
        const s = self.state;
        // Stop at a supervisor action, and bound the work under a flood of
        // events. Modal GTK dialogs may have already dispatched a signal.
        for (0..64) |_| {
            if (s.done or s.pending != null or s.pick or s.dropped != null or s.chooser.accepted != null) break;
            if (gtk.api.g_main_context_iteration(null, 0) == 0) break;
        }
        const pending = s.pending;
        s.pending = null;
        return pending;
    }

    pub fn takeImport(self: *Window, a: Allocator) !?[]const u8 {
        const s = self.state;
        if (s.dropped) |path| {
            s.dropped = null;
            defer gtk.api.g_free(path);
            return try a.dupe(u8, std.mem.span(path));
        }
        if (s.pick) {
            s.pick = false;
            try s.chooser.show(s.ui.get("settings"), .language);
        }
        return s.chooser.take(a);
    }

    pub fn imported(self: *Window, result: lang.ImportResult) !void {
        const s = self.state;
        s.status(switch (result) {
            .success => |code| blk: {
                s.languages(code);
                break :blk .import_ok;
            },
            .invalid => .import_invalid,
            .exists => .import_exists,
            .failed => .import_failed,
            .unavailable => .import_unavailable,
        });
    }
};

const State = struct {
    api: *const Api,
    ui: gtk.Builder,
    row_count: c_int = 0,
    observer: u32 = 0,
    popup_key: ?c_uint = null,
    chooser: gtk.Chooser = .{},
    pick: bool = false,
    dropped: ?[*:0]u8 = null,
    pending: ?Settings = null,
    done: bool = false,

    fn label(self: *const State, name: lang.Key) [:0]const u8 {
        // An import may override even the active language. Consult that new
        // catalog only while submitting Apply; otherwise use the live labels.
        if (self.pending) |next| return lang.inLanguage(next.language, name);
        return lang.text(name);
    }

    fn translate(self: *State, selected: lang.Code) void {
        gtk.api.gtk_window_set_title(self.ui.get("settings"), self.label(.settings_title));
        inline for (.{
            "general", "playback", "language",      "import_language", "ghost_menu", "media_help",
            "music",   "video",    "media_privacy", "ok",              "cancel",     "apply",
        }) |name| {
            gtk.api.gtk_label_set_text(self.ui.get(name), self.label(@field(lang.Key, name)));
        }
        self.languages(selected);
    }

    // IDs, unlike display names or list positions, survive duplicate labels
    // and the reordering of the catalog when a language is imported.
    fn languages(self: *State, selected: lang.Code) void {
        const combo = self.ui.get("languages");
        self.api.gtk_combo_box_text_remove_all(combo);
        self.api.gtk_combo_box_text_append(combo, "", self.label(.automatic));
        const choices = lang.choices();
        for (choices) |*choice| {
            self.api.gtk_combo_box_text_append(combo, @ptrCast(choice.code.slice().ptr), choice.name);
        }
        self.row_count = @intCast(choices.len + 1);
        // Code always reserves a trailing NUL, including for automatic ("").
        const id: String = @ptrCast(selected.slice().ptr);
        if (self.api.gtk_combo_box_set_active_id(combo, id) == 0) {
            // A removed language must still round-trip on an unrelated edit.
            self.api.gtk_combo_box_text_append(combo, id, id);
            self.api.gtk_combo_box_set_active(combo, self.row_count);
            self.row_count += 1;
        }
    }

    fn languageChanged(combo: *W, self: *State) callconv(.c) void {
        const text = self.api.gtk_combo_box_text_get_active_text(combo) orelse return;
        defer gtk.api.g_free(text);
        self.api.gtk_widget_set_tooltip_text(combo, text);
        self.status(null);
    }

    fn status(self: *State, message: ?lang.Key) void {
        const text = self.label(message orelse .language_help);
        gtk.api.gtk_label_set_text(self.ui.get("language_help"), text);
        // Ctrl+O and file drops also work from Playback. Keep the page and
        // keyboard focus there while making the import result visible.
        const notice = self.ui.get("playback_status");
        if (message != null) gtk.api.gtk_label_set_text(notice, text);
        gtk.api.gtk_widget_set_visible(notice, @intFromBool(message != null));
    }

    fn save(self: *State, finish: bool) void {
        const id = self.api.gtk_combo_box_get_active_id(self.ui.get("languages")).?;
        var next: Settings = .{ .language = lang.Code.parse(std.mem.span(id)).? };
        inline for (checks) |name| {
            @field(next, name) = self.api.gtk_toggle_button_get_active(self.ui.get(name ++ "_check")) != 0;
        }
        self.pending = next;
        self.done = finish;
        if (!finish) {
            if (lang.needsApply(next.language)) self.translate(next.language) else self.status(null);
        }
    }

    fn category(_: *W, selected: ?*W, self: *State) callconv(.c) void {
        const row = selected orelse return;
        const page = if (row == self.ui.get("general_row")) self.ui.get("general_page") else self.ui.get("playback_page");
        self.api.gtk_stack_set_visible_child(self.ui.get("pages"), page);
    }

    fn clicked(button: *W, self: *State) callconv(.c) void {
        if (button == self.ui.get("import_button")) {
            self.pick = true;
        } else if (button == self.ui.get("cancel_button")) {
            self.done = true;
        } else {
            self.save(button == self.ui.get("ok_button"));
        }
    }

    fn close(_: *W, _: *anyopaque, self: *State) callconv(.c) c_int {
        self.done = true;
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

    // Observe the grab before GTK closes its popup. Auto-repeat must never
    // turn an Enter selecting a language into permission to Apply the draft.
    fn observeKey(_: ?*W, event: *const KeyEvent, self: *State) callconv(.c) c_int {
        switch (event.keyval) {
            0xff0d, 0xff8d, 0xff1b, ' ' => {},
            else => return 0,
        }
        if (event.kind == 9) { // GDK_KEY_RELEASE
            if (self.popup_key == event.keyval) self.popup_key = null;
        } else if (self.popup_key == event.keyval) {
            return 1;
        } else if (self.comboOpen()) self.popup_key = event.keyval;
        return 0;
    }

    fn key(top: *W, event: *const KeyEvent, self: *State) callconv(.c) c_int {
        const combo = self.ui.get("languages");
        if (self.comboOpen()) return 0; // The popup owns Escape, Enter and navigation.
        const focus = self.api.gtk_window_get_focus(top);
        const ctrl = event.state & 4 != 0;
        switch (event.keyval) {
            'o', 'O' => {
                if (!ctrl) return 0;
                self.pick = true;
            },
            0xff09 => { // GtkListBox otherwise tabs through every category.
                if (event.state & 1 != 0) return 0;
                if (focus == self.ui.get("general_row")) {
                    gtk.api.gtk_widget_grab_focus(combo);
                } else if (focus == self.ui.get("playback_row")) {
                    gtk.api.gtk_widget_grab_focus(self.ui.get("music_check"));
                } else return 0;
            },
            0xff1b => self.done = true, // Escape
            0xff0d, 0xff8d => { // Return, keypad Enter
                if (!ctrl and (focus == self.ui.get("cancel_button") or focus == self.ui.get("apply_button") or
                    focus == self.ui.get("import_button"))) return 0;
                self.save(!ctrl);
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
        const uris = self.api.gtk_selection_data_get_uris(data) orelse return;
        defer self.api.g_strfreev(uris);
        const uri = uris[0] orelse return;
        if (uris[1] != null) return self.status(.import_invalid);
        var host: ?[*:0]u8 = null;
        defer if (host) |name| gtk.api.g_free(name);
        const path = self.api.g_filename_from_uri(uri, &host, null) orelse return self.status(.import_invalid);
        if (!localFile(if (host) |name| std.mem.span(name) else "", std.mem.span(path))) {
            gtk.api.g_free(path);
            return self.status(.import_invalid);
        }
        if (self.dropped) |previous| gtk.api.g_free(previous);
        self.dropped = path;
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
