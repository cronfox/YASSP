const std = @import("std");
const lang = @import("i18n.zig");
const gtk = @import("gtk.zig");
const W = gtk.Widget;
const Layout = opaque {};
const Buffer = opaque {};
const Event = opaque {};

const Api = struct {
    gtk_window_set_transient_for: *const fn (*W, *W) callconv(.c) void,
    gtk_dialog_set_default_response: *const fn (*W, c_int) callconv(.c) void,
    gtk_dialog_run: *const fn (*W) callconv(.c) c_int,
    gtk_message_dialog_new: *const fn (?*W, c_int, c_int, c_int, [*:0]const u8, ...) callconv(.c) *W,
    gtk_container_add: *const fn (*W, *W) callconv(.c) void,
    gtk_text_view_new: *const fn () callconv(.c) *W,
    gtk_text_view_set_editable: *const fn (*W, c_int) callconv(.c) void,
    gtk_text_view_set_wrap_mode: *const fn (*W, c_int) callconv(.c) void,
    gtk_text_view_set_left_margin: *const fn (*W, c_int) callconv(.c) void,
    gtk_text_view_set_right_margin: *const fn (*W, c_int) callconv(.c) void,
    gtk_text_view_get_buffer: *const fn (*W) callconv(.c) *Buffer,
    gtk_text_buffer_set_text: *const fn (*Buffer, [*]const u8, c_int) callconv(.c) void,
    gtk_widget_is_focus: *const fn (*W) callconv(.c) c_int,
    gtk_widget_get_preferred_width: *const fn (*W, ?*c_int, ?*c_int) callconv(.c) void,
    gtk_widget_get_preferred_height_for_width: *const fn (*W, c_int, ?*c_int, ?*c_int) callconv(.c) void,
    gtk_widget_set_size_request: *const fn (*W, c_int, c_int) callconv(.c) void,
    gtk_widget_create_pango_layout: *const fn (*W, ?[*:0]const u8) callconv(.c) *Layout,
    gtk_label_get_layout: *const fn (*W) callconv(.c) *Layout,
    pango_layout_set_text: *const fn (*Layout, [*]const u8, c_int) callconv(.c) void,
    pango_layout_get_unknown_glyphs_count: *const fn (*Layout) callconv(.c) c_int,
    gdk_event_get_keyval: *const fn (*const Event, *c_uint) callconv(.c) c_int,
    g_signal_emit_by_name: *const fn (*anyopaque, [*:0]const u8, ...) callconv(.c) void,
};

test "NAR consent fails closed without a display" {
    if (std.c.getenv("DISPLAY") != null or std.c.getenv("WAYLAND_DISPLAY") != null) return error.SkipZigTest;
    try std.testing.expectError(error.DialogUnavailable, confirm(std.testing.allocator, "synthetic terms"));
}

test "NAR consent rejects terms GTK would silently truncate or replace" {
    for ([_][]const u8{ "", "First\x00Last", "First\xffLast" }) |text| {
        try std.testing.expectError(error.DialogUnavailable, confirm(std.testing.allocator, text));
    }
}

test "NAR consent preflights missing glyphs even past a UTF-8 chunk boundary" {
    if (std.c.getenv("DISPLAY") == null and std.c.getenv("WAYLAND_DISPLAY") == null) return error.SkipZigTest;
    const api = try gtk.load(Api);
    const ui = try gtk.Builder.init(@embedFile("choice_dialog.ui"));
    defer ui.deinit();
    defer gtk.api.gtk_widget_destroy(ui.get("dialog"));
    const view = api.gtk_text_view_new();
    api.gtk_container_add(ui.get("scroll"), view);
    const lines: [4095]u8 = @splat('\n');
    try checkText(api, view, lines ++ "é\t<b>literal & text</b>");
    // Unifont includes the unassigned U+0378. Use a permanent noncharacter
    // and check the host font prerequisite separately from the chunk logic.
    const missing = api.gtk_widget_create_pango_layout(view, "\u{10ffff}");
    defer gtk.api.g_object_unref(missing);
    if (api.pango_layout_get_unknown_glyphs_count(missing) == 0) return error.SkipZigTest;
    try std.testing.expectError(error.FontUnavailable, checkText(api, view, lines ++ "é\n\u{10ffff}"));
}

test "NAR consent preserves long localized actions differing only at the end and rejects ambiguous labels" {
    if (std.c.getenv("DISPLAY") == null and std.c.getenv("WAYLAND_DISPLAY") == null) return error.SkipZigTest;
    const api = try gtk.load(Api);
    const ui = try gtk.Builder.init(@embedFile("choice_dialog.ui"));
    defer ui.deinit();
    defer gtk.api.gtk_widget_destroy(ui.get("dialog"));
    const prefix = "Mit den Bedingungen für die Installation dieses Pakets bin ich ";
    const decline = prefix ++ "nicht einverstanden";
    const agree = prefix ++ "einverstanden";
    try std.testing.expectError(error.DialogUnavailable, setActions(api, ui, agree, agree));
    try setActions(api, ui, decline, agree);
    const labels = try gtk.load(struct {
        gtk_label_get_text: *const fn (*W) callconv(.c) [*:0]const u8,
        gtk_widget_get_size_request: *const fn (*W, ?*c_int, ?*c_int) callconv(.c) void,
        pango_layout_get_pixel_size: *const fn (*Layout, ?*c_int, ?*c_int) callconv(.c) void,
    });
    for ([_]*W{ ui.get("cancel_label"), ui.get("accept_label") }, [_][]const u8{ decline, agree }) |label, text| {
        try std.testing.expectEqualStrings(text, std.mem.span(labels.gtk_label_get_text(label)));
        var height: c_int = undefined;
        labels.gtk_widget_get_size_request(label, null, &height);
        const line = api.gtk_widget_create_pango_layout(label, "A");
        defer gtk.api.g_object_unref(line);
        var one_line: c_int = undefined;
        labels.pango_layout_get_pixel_size(line, null, &one_line);
        try std.testing.expect(height > one_line);
    }
}

fn requireGlyphs(api: *const Api, layout: *Layout) !void {
    if (api.pango_layout_get_unknown_glyphs_count(layout) != 0) return error.FontUnavailable;
}

// Use the text view's font and fallback settings. Check even off-screen text
// before enabling a decision, bounding Pango's signed dimensions per layout.
fn checkText(api: *const Api, view: *W, text: []const u8) !void {
    const layout = api.gtk_widget_create_pango_layout(view, null);
    defer gtk.api.g_object_unref(layout);
    var rest = text;
    while (rest.len != 0) {
        var n = @min(rest.len, 4096);
        while (n < rest.len and rest[n] & 0xc0 == 0x80) n -= 1;
        api.pango_layout_set_text(layout, rest.ptr, @intCast(n));
        try requireGlyphs(api, layout);
        rest = rest[n..];
    }
}

fn setActions(api: *const Api, ui: gtk.Builder, decline: [:0]const u8, agree: [:0]const u8) !void {
    if (std.mem.eql(u8, decline, agree)) return error.DialogUnavailable;
    gtk.api.gtk_label_set_text(ui.get("cancel_label"), decline);
    gtk.api.gtk_label_set_text(ui.get("accept_label"), agree);
    // A GtkButtonBox can otherwise request only a single line for a wrapping
    // child. Reserve the full requisition, never ellipsize a common prefix.
    for ([_]*W{ ui.get("cancel_label"), ui.get("accept_label") }) |label| {
        gtk.api.gtk_widget_show(label);
        try requireGlyphs(api, api.gtk_label_get_layout(label));
        var width: c_int = undefined;
        var height: c_int = undefined;
        api.gtk_widget_get_preferred_width(label, null, &width);
        api.gtk_widget_get_preferred_height_for_width(label, width, null, &height);
        if (width <= 0 or height <= 0 or height > 200) return error.DialogUnavailable;
        api.gtk_widget_set_size_request(label, width, height);
    }
}

const Consent = struct {
    api: *const Api,
    scroll: *W,
    decline: *W,

    fn focusOut(_: *W, _: *const Event, self: *Consent) callconv(.c) c_int {
        gtk.api.gtk_widget_grab_focus(self.decline);
        return 0;
    }

    // Keep the decision focused while reading with the keyboard. Ask the
    // native scroller to handle increments, page size and the final page.
    fn keyPress(_: *W, event: *const Event, self: *Consent) callconv(.c) c_int {
        var key: c_uint = undefined;
        if (self.api.gdk_event_get_keyval(event, &key) == 0) return 0;
        const scroll_type: c_int = switch (key) {
            0xff52 => 2, // Up: GTK_SCROLL_STEP_BACKWARD
            0xff54 => 3, // Down: GTK_SCROLL_STEP_FORWARD
            0xff55 => 4, // Page Up
            0xff56 => 5, // Page Down
            0xff50 => 14, // Home
            0xff57 => 15, // End
            else => return 0,
        };
        var handled: c_int = 0;
        self.api.g_signal_emit_by_name(self.scroll, "scroll-child", scroll_type, @as(c_int, 0), &handled);
        return handled;
    }
};

fn run(api: *const Api, text: []const u8) !bool {
    const ui = try gtk.Builder.init(@embedFile("choice_dialog.ui"));
    defer ui.deinit();
    const dialog = ui.get("dialog");
    defer gtk.closeWindow(dialog);
    if (gtk.parent) |parent| api.gtk_window_set_transient_for(dialog, parent);
    gtk.api.gtk_window_set_title(dialog, lang.text(.terms_title));
    gtk.api.gtk_label_set_text(ui.get("heading"), lang.text(.terms_heading));
    try requireGlyphs(api, api.gtk_label_get_layout(ui.get("heading")));
    try setActions(api, ui, lang.text(.decline), lang.text(.accept));
    api.gtk_dialog_set_default_response(dialog, -6); // GTK_RESPONSE_CANCEL

    var consent: Consent = .{ .api = api, .scroll = ui.get("scroll"), .decline = ui.get("cancel") };
    const view = api.gtk_text_view_new();
    api.gtk_container_add(consent.scroll, view);
    api.gtk_text_view_set_editable(view, 0);
    api.gtk_text_view_set_wrap_mode(view, 3); // GTK_WRAP_WORD_CHAR
    api.gtk_text_view_set_left_margin(view, 8);
    api.gtk_text_view_set_right_margin(view, 8);
    try checkText(api, view, text);
    api.gtk_text_buffer_set_text(api.gtk_text_view_get_buffer(view), text.ptr, @intCast(text.len));
    gtk.connect(dialog, "focus-out-event", Consent.focusOut, &consent);
    gtk.connect(dialog, "key-press-event", Consent.keyPress, &consent);
    gtk.api.gtk_widget_show_all(dialog);
    gtk.api.gtk_widget_grab_focus(consent.decline);
    return api.gtk_dialog_run(dialog) == -3 and api.gtk_widget_is_focus(ui.get("accept")) != 0;
}

pub fn confirm(a: std.mem.Allocator, text: []const u8) !bool {
    _ = a;
    if (text.len == 0 or std.mem.findScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) return error.DialogUnavailable;
    const api = try gtk.load(Api);
    return run(api, text) catch |err| switch (err) {
        error.FontUnavailable => {
            // GTK_DIALOG_MODAL, GTK_MESSAGE_ERROR, GTK_BUTTONS_OK
            const message = api.gtk_message_dialog_new(gtk.parent, 1, 3, 1, "%s", lang.text(.missing_font).ptr);
            defer gtk.closeWindow(message);
            gtk.api.gtk_window_set_title(message, lang.text(.missing_font_title));
            _ = api.gtk_dialog_run(message);
            return error.DialogUnavailable;
        },
        else => return err,
    };
}
