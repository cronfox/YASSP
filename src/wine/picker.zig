const std = @import("std");
const lang = @import("../i18n.zig");
const gtk = @import("../platform/gtk.zig");
const W = gtk.Widget;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;

const accept = -3; // GTK_RESPONSE_ACCEPT
const Api = struct {
    gtk_window_set_transient_for: *const fn (*W, *W) callconv(.c) void,
    gtk_dialog_set_default_response: *const fn (*W, c_int) callconv(.c) void,
    gtk_dialog_response: *const fn (*W, c_int) callconv(.c) void,
    gtk_dialog_run: *const fn (*W) callconv(.c) c_int,
    gtk_container_add: *const fn (*W, *W) callconv(.c) void,
    gtk_container_set_border_width: *const fn (*W, c_uint) callconv(.c) void,
    gtk_label_new: *const fn ([*:0]const u8) callconv(.c) *W,
    gtk_label_set_xalign: *const fn (*W, f32) callconv(.c) void,
    gtk_label_set_line_wrap: *const fn (*W, c_int) callconv(.c) void,
    gtk_label_set_line_wrap_mode: *const fn (*W, c_int) callconv(.c) void,
    gtk_label_set_max_width_chars: *const fn (*W, c_int) callconv(.c) void,
    gtk_list_box_new: *const fn () callconv(.c) *W,
    gtk_list_box_set_selection_mode: *const fn (*W, c_int) callconv(.c) void,
    gtk_list_box_set_activate_on_single_click: *const fn (*W, c_int) callconv(.c) void,
    gtk_list_box_get_row_at_index: *const fn (*W, c_int) callconv(.c) ?*W,
    gtk_list_box_select_row: *const fn (*W, *W) callconv(.c) void,
    gtk_list_box_get_selected_row: *const fn (*W) callconv(.c) ?*W,
    gtk_list_box_row_get_index: *const fn (*W) callconv(.c) c_int,
};

const Picker = struct {
    api: *const Api,
    dialog: *W,

    fn activate(list: *W, row: *W, self: *Picker) callconv(.c) void {
        self.api.gtk_list_box_select_row(list, row);
        self.api.gtk_dialog_response(self.dialog, accept);
    }
};

test "a headless chooser cannot silently use the first prefix" {
    if (std.c.getenv("DISPLAY") != null or std.c.getenv("WAYLAND_DISPLAY") != null) return error.SkipZigTest;
    try std.testing.expectError(error.DialogUnavailable, choose(std.testing.allocator, &.{ "/a", "/b" }));
}

test "a path cannot inject extra lines, bidi overrides or invalid UTF-8 into a row" {
    const a = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    const label = try displayPath(a, &buf, "/<b>测试</b>\n\x1b\x00\xff\u{202e}\\x0a");
    try std.testing.expectEqualStrings("/<b>测试</b>\\x0a\\x1b\\x00\\xff\\xe2\\x80\\xae\\x5cx0a", label);
    try std.testing.expectEqualStrings("/a\\xe2\\x80\\x8bb", try displayPath(a, &buf, "/a\u{200b}b"));
    try std.testing.expectEqualStrings("/a\\x5cxff", try displayPath(a, &buf, "/a\\xff"));
    try std.testing.expectEqualStrings("/a\\xff", try displayPath(a, &buf, "/a\xff"));
}

test "prefix labels keep the distinguishing suffix of long literal UTF-8 paths" {
    const a = std.testing.allocator;
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    const component = "/测试/ab";
    const repeated: [128][component.len]u8 = @splat(component.*);
    const root = std.mem.asBytes(&repeated);
    const path = try std.fmt.allocPrint(a, "{s}/_A&B <1>", .{root});
    defer a.free(path);
    try std.testing.expectEqualStrings(path, try displayPath(a, &buf, path));
}

// Linux filenames are byte strings. Keep ordinary text (including markup)
// literal, and give unsafe bytes distinct, reversible labels. GTK copies the
// label, so one buffer suffices for the whole list.
fn displayPath(a: Allocator, out: *std.ArrayList(u8), path: Bytes) ![:0]const u8 {
    out.clearRetainingCapacity();
    var start: usize = 0;
    var i: usize = 0;
    while (i < path.len) {
        const n = std.unicode.utf8ByteSequenceLength(path[i]) catch 0;
        const cp = if (n != 0 and n <= path.len - i) std.unicode.utf8Decode(path[i..][0..n]) catch null else null;
        const end = i + if (cp != null) n else 1;
        switch (cp orelse 0) {
            0...31, '\\', 127...159, 0xad, 0x61c, 0x200b...0x200f, 0x2028...0x202e, 0x2060...0x206f, 0xfeff => {
                try out.appendSlice(a, path[start..i]);
                for (path[i..end]) |byte| try out.print(a, "\\x{x:0>2}", .{byte});
                start = end;
            },
            else => {},
        }
        i = end;
    }
    try out.appendSlice(a, path[start..]);
    try out.append(a, 0);
    return out.items[0 .. out.items.len - 1 :0];
}

/// Standalone, before the supervisor starts a child or enters an IPC loop.
pub fn choose(a: Allocator, paths: []const []const u8) !?usize {
    if (paths.len == 0) return null;
    const api = try gtk.load(Api);
    const ui = try gtk.Builder.init(@embedFile("../platform/choice_dialog.ui"));
    defer ui.deinit();
    const dialog = ui.get("dialog");
    defer gtk.closeWindow(dialog);
    if (gtk.parent) |parent| api.gtk_window_set_transient_for(dialog, parent);
    gtk.api.gtk_window_set_title(dialog, lang.text(.wine_title));
    gtk.api.gtk_label_set_text(ui.get("heading"), lang.text(.wine_heading));
    gtk.api.gtk_label_set_text(ui.get("cancel_label"), lang.text(.cancel));
    gtk.api.gtk_label_set_text(ui.get("accept_label"), lang.text(.ok));
    api.gtk_dialog_set_default_response(dialog, accept);

    const list = api.gtk_list_box_new();
    api.gtk_container_add(ui.get("scroll"), list);
    api.gtk_list_box_set_selection_mode(list, 2); // GTK_SELECTION_BROWSE
    api.gtk_list_box_set_activate_on_single_click(list, 0);
    var buf: std.ArrayList(u8) = .empty;
    defer buf.deinit(a);
    for (paths, 0..) |path, i| {
        const label = api.gtk_label_new(try displayPath(a, &buf, path));
        api.gtk_label_set_xalign(label, 0);
        api.gtk_label_set_line_wrap(label, 1);
        api.gtk_label_set_line_wrap_mode(label, 2); // PANGO_WRAP_WORD_CHAR
        api.gtk_label_set_max_width_chars(label, 60);
        api.gtk_container_add(list, label);
        const row = api.gtk_list_box_get_row_at_index(list, @intCast(i)) orelse return error.DialogUnavailable;
        api.gtk_container_set_border_width(row, 6);
    }
    var picker: Picker = .{ .api = api, .dialog = dialog };
    gtk.connect(list, "row-activated", Picker.activate, &picker);
    gtk.api.gtk_widget_show_all(dialog);
    const first = api.gtk_list_box_get_row_at_index(list, 0) orelse return error.DialogUnavailable;
    api.gtk_list_box_select_row(list, first);
    gtk.api.gtk_widget_grab_focus(first);
    if (api.gtk_dialog_run(dialog) != accept) return null;
    const selected = api.gtk_list_box_get_selected_row(list) orelse return null;
    return std.math.cast(usize, api.gtk_list_box_row_get_index(selected));
}
