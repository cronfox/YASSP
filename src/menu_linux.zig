//! GtkMenu owns the widgets. Activation only queues a command; the desktop
//! consumes it outside GTK dispatch, after the menu has released its grabs.
const std = @import("std");
const gtk = @import("gtk.zig");
const menu = @import("menu.zig");
const t = @import("live_types.zig");
const W = gtk.Widget;
const Allocator = std.mem.Allocator;
const Rect = extern struct { x: c_int, y: c_int, width: c_int = 1, height: c_int = 1 };

const Api = struct {
    gtk_menu_new: *const fn () callconv(.c) *W,
    gtk_menu_attach_to_widget: *const fn (*W, *W, ?*const fn (*W, *W) callconv(.c) void) callconv(.c) void,
    gtk_menu_popup_at_rect: *const fn (*W, *anyopaque, *const Rect, c_int, c_int, *const anyopaque) callconv(.c) void,
    gtk_menu_popdown: *const fn (*W) callconv(.c) void,
    gtk_menu_shell_append: *const fn (*W, *W) callconv(.c) void,
    gtk_separator_menu_item_new: *const fn () callconv(.c) *W,
    gtk_menu_item_new_with_mnemonic: *const fn ([*:0]const u8) callconv(.c) *W,
    gtk_check_menu_item_new_with_mnemonic: *const fn ([*:0]const u8) callconv(.c) *W,
    gtk_check_menu_item_set_active: *const fn (*W, c_int) callconv(.c) void,
    gtk_menu_item_set_submenu: *const fn (*W, *W) callconv(.c) void,
    gtk_bin_get_child: *const fn (*W) callconv(.c) *W,
    gtk_accel_label_set_accel: *const fn (*W, c_uint, c_uint) callconv(.c) void,
    gtk_get_current_event: *const fn () callconv(.c) ?*anyopaque,
    gdk_event_new: *const fn (c_int) callconv(.c) *anyopaque,
    gdk_event_free: *const fn (*anyopaque) callconv(.c) void,
    gdk_event_set_device: *const fn (*anyopaque, *anyopaque) callconv(.c) void,
    gdk_window_get_display: *const fn (*anyopaque) callconv(.c) *anyopaque,
    gdk_display_get_default_seat: *const fn (*anyopaque) callconv(.c) *anyopaque,
    gdk_seat_get_pointer: *const fn (*anyopaque) callconv(.c) *anyopaque,
};

pub const Popup = struct {
    api: *const Api = undefined,
    widget: ?*W = null,
    arena: ?std.heap.ArenaAllocator = null,
    scratch: std.ArrayList(u8) = .empty,
    selected: ?t.Control = null,

    pub fn show(self: *Popup, a: Allocator, parent: *W, model: menu.Popup) !void {
        self.deinit();
        var rows: menu.Rows = undefined;
        const root = model.root(&rows);
        if (root.len == 0) return;
        const api = try gtk.load(Api);
        const window = gtk.api.gtk_widget_get_window(parent) orelse return;
        const widget = api.gtk_menu_new();
        // Attachment sinks the floating reference and supplies the transient
        // parent, including on Wayland. Destroying the root detaches it.
        api.gtk_menu_attach_to_widget(widget, parent, null);
        self.* = .{ .api = api, .widget = widget, .arena = .init(a) };
        errdefer self.deinit();
        try self.populate(widget, root, true);

        // A SHIORI round trip (or a script) can open the menu outside an event
        // handler. Supply the seat's pointer at GDK_CURRENT_TIME in that case;
        // never retain the original event or reposition at a later cursor point.
        const event = api.gtk_get_current_event() orelse blk: {
            const seat = api.gdk_display_get_default_seat(api.gdk_window_get_display(window));
            const motion = api.gdk_event_new(3); // GDK_MOTION_NOTIFY
            api.gdk_event_set_device(motion, api.gdk_seat_get_pointer(seat));
            break :blk motion;
        };
        defer api.gdk_event_free(event);
        const rect: Rect = .{ .x = model.point.x, .y = model.point.y };
        api.gtk_menu_popup_at_rect(widget, window, &rect, 1, 1, event); // GDK_GRAVITY_NORTH_WEST
    }

    pub fn visible(self: *const Popup) bool {
        const widget = self.widget orelse return false;
        return gtk.api.gtk_widget_get_visible(widget) != 0;
    }

    pub fn take(self: *Popup) ?t.Control {
        // GTK can unmap the root *before* emitting activate on a child. Do
        // not free bindings from a hide/deactivate signal, even on cancel.
        if (self.widget == null or (self.selected == null and self.visible())) return null;
        var cmd = self.selected;
        self.selected = null;
        if (cmd) |*action| {
            if (action.value.len != 0) {
                // Keep just this path until show/deinit, not the entire catalog.
                self.scratch.clearRetainingCapacity();
                self.scratch.appendSliceAssumeCapacity(action.value);
                action.value = self.scratch.items;
                self.destroyMenu();
                _ = self.arena.?.reset(.free_all);
                return cmd;
            }
        }
        self.deinit();
        return cmd;
    }

    fn destroyMenu(self: *Popup) void {
        const widget = self.widget orelse return;
        if (self.visible()) self.api.gtk_menu_popdown(widget);
        self.widget = null;
        gtk.api.gtk_widget_destroy(widget);
    }

    pub fn deinit(self: *Popup) void {
        self.destroyMenu();
        if (self.arena) |arena| {
            self.scratch.deinit(arena.child_allocator);
            arena.deinit();
        }
        self.* = .{};
    }

    const Binding = struct {
        owner: *Popup,
        command: t.Control,

        fn activate(_: *W, data: *Binding) callconv(.c) void {
            data.owner.selected = data.command;
        }
    };

    fn populate(self: *Popup, widget: *W, list: menu.List, root: bool) Allocator.Error!void {
        const api = self.api;
        const arena = self.arena.?.allocator();
        const a = self.arena.?.child_allocator;
        for (0..list.len) |i| {
            const row = list.at(i);
            if (row.divider) {
                const separator = api.gtk_separator_menu_item_new();
                api.gtk_menu_shell_append(widget, separator);
                gtk.api.gtk_widget_show(separator);
            }
            const label = try caption(a, &self.scratch, row.label, root);
            const check = row.checked or row.action.kind == .topmost or (row.action.kind == .dress and !row.cascade);
            const item = if (check) api.gtk_check_menu_item_new_with_mnemonic(label) else api.gtk_menu_item_new_with_mnemonic(label);
            api.gtk_menu_shell_append(widget, item);
            if (row.checked) api.gtk_check_menu_item_set_active(item, 1);
            if (!row.enabled) gtk.api.gtk_widget_set_sensitive(item, 0);
            const hint = row.hint();
            if (hint.len != 0) {
                // All model hints are Ctrl plus a single ASCII key.
                const key = std.ascii.toLower(hint[hint.len - 1]);
                api.gtk_accel_label_set_accel(api.gtk_bin_get_child(item), key, 1 << 2); // GDK_CONTROL_MASK
            }
            gtk.api.gtk_widget_show_all(item);
            if (row.cascade) {
                const submenu = api.gtk_menu_new();
                api.gtk_menu_item_set_submenu(item, submenu);
                try self.populate(submenu, list.children(row.action.kind), false);
            } else if (row.enabled) {
                const binding = try arena.create(Binding);
                binding.* = .{ .owner = self, .command = row.action };
                // Package paths are the only borrowed payload on menu actions.
                std.debug.assert(row.action.args.len == 0);
                if (row.action.value.len != 0) {
                    binding.command.value = try arena.dupe(u8, row.action.value);
                    try self.scratch.ensureTotalCapacity(a, row.action.value.len);
                }
                gtk.connect(item, "activate", Binding.activate, binding);
            }
        }
    }
};

// GTK uses '_' as the mnemonic marker. Only root captions interpret '&';
// package and dress names always display both characters literally.
fn caption(a: Allocator, scratch: *std.ArrayList(u8), label: []const u8, root: bool) ![*:0]const u8 {
    try scratch.ensureTotalCapacity(a, label.len * 2 + 1);
    scratch.clearRetainingCapacity();
    var i: usize = 0;
    while (i < label.len) : (i += 1) {
        const c = label[i];
        if (root and c == '&' and i + 1 < label.len) {
            const next = label[i + 1];
            if (next == '&') {
                i += 1;
            } else if (next > ' ' and next != '_') {
                scratch.appendAssumeCapacity('_');
                continue;
            }
        }
        if (c == '_') scratch.appendAssumeCapacity('_');
        scratch.appendAssumeCapacity(if (c < ' ') ' ' else c);
    }
    scratch.appendAssumeCapacity(0);
    return scratch.items[0 .. scratch.items.len - 1 :0].ptr;
}

test "GTK mnemonics do not consume underscores or ampersands in package names" {
    const a = std.testing.allocator;
    var scratch: std.ArrayList(u8) = .empty;
    defer scratch.deinit(a);
    try std.testing.expectEqualStrings("A__B & 設定(_N)", std.mem.span(try caption(a, &scratch, "A_B && 設定(&N)", true)));
    try std.testing.expectEqualStrings("A__B && 設定(&N)", std.mem.span(try caption(a, &scratch, "A_B && 設定(&N)", false)));
}
