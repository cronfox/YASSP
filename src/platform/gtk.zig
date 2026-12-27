//! System GTK 3 is loaded only by graphical commands. All GTK calls, including
//! initialization and signal dispatch, belong to the process's UI thread.
const std = @import("std");
const lang = @import("../i18n.zig");
const Allocator = std.mem.Allocator;
const String = [*:0]const u8;
const gtk = @This();
pub const Widget = opaque {};
const W = Widget;

// GObject retains registered types for the life of the process. Never unload
// the toolkit when a user closes the last settings or installation window.
var library: ?std.DynLib = null;
var attempted = false;
pub var api: Common = undefined;
pub var parent: ?*W = null;

const Common = struct {
    gtk_disable_setlocale: *const fn () callconv(.c) void,
    gtk_init_check: *const fn (?*c_int, ?*anyopaque) callconv(.c) c_int,
    gtk_check_version: *const fn (c_uint, c_uint, c_uint) callconv(.c) ?String,
    g_signal_connect_data: *const fn (*anyopaque, String, *const anyopaque, ?*anyopaque, ?*anyopaque, c_uint) callconv(.c) c_ulong,
    g_object_unref: *const fn (*anyopaque) callconv(.c) void,
    g_free: *const fn (?*anyopaque) callconv(.c) void,
    g_main_context_iteration: *const fn (?*anyopaque, c_int) callconv(.c) c_int,
    gdk_display_get_default: *const fn () callconv(.c) *anyopaque,
    gdk_display_flush: *const fn (*anyopaque) callconv(.c) void,
    gtk_builder_new_from_string: *const fn (String, isize) callconv(.c) *W,
    gtk_builder_get_object: *const fn (*W, String) callconv(.c) ?*W,
    gtk_widget_show_all: *const fn (*W) callconv(.c) void,
    gtk_widget_destroy: *const fn (*W) callconv(.c) void,
    gtk_widget_hide: *const fn (*W) callconv(.c) void,
    gtk_widget_show: *const fn (*W) callconv(.c) void,
    gtk_widget_grab_focus: *const fn (*W) callconv(.c) void,
    gtk_widget_set_sensitive: *const fn (*W, c_int) callconv(.c) void,
    gtk_widget_set_visible: *const fn (*W, c_int) callconv(.c) void,
    gtk_widget_get_visible: *const fn (*W) callconv(.c) c_int,
    gtk_widget_get_window: *const fn (*W) callconv(.c) ?*anyopaque,
    gtk_window_present: *const fn (*W) callconv(.c) void,
    gtk_window_set_title: *const fn (*W, String) callconv(.c) void,
    gtk_label_set_text: *const fn (*W, String) callconv(.c) void,
    gtk_button_set_label: *const fn (*W, String) callconv(.c) void,
};

fn resolve(lib: *std.DynLib, comptime T: type) !T {
    var result: T = undefined;
    inline for (comptime std.meta.fieldNames(T)) |name| {
        @field(result, name) = lib.lookup(@FieldType(T, name), name) orelse return error.DialogUnavailable;
    }
    return result;
}

pub fn init() !void {
    if (library != null) return;
    // A failed gtk_init_check still performs global GDK initialization.
    if (attempted) return error.DialogUnavailable;
    attempted = true;
    var lib = std.DynLib.open("libgtk-3.so.0") catch return error.DialogUnavailable;
    api = try resolve(&lib, Common);
    if (api.gtk_check_version(3, 24, 0) != null) return error.DialogUnavailable;
    // GTK must not change the supervisor's locale or consume YASSP arguments.
    api.gtk_disable_setlocale();
    if (api.gtk_init_check(null, null) == 0) return error.DialogUnavailable;
    library = lib;
}

pub fn load(comptime T: type) !*const T {
    const Cache = struct {
        var table: ?T = null;
    };
    if (Cache.table == null) {
        try init();
        Cache.table = try resolve(&library.?, T);
    }
    return &Cache.table.?;
}

pub fn connect(obj: *anyopaque, signal: String, callback: anytype, data: ?*anyopaque) void {
    _ = api.g_signal_connect_data(obj, signal, @ptrCast(&callback), data, null, 0);
}

/// GTK owns clipboard selections after the settings window closes. Keep
/// servicing paste requests, without initializing GTK on headless launches.
pub fn idle() void {
    if (library == null) return;
    for (0..8) |_| {
        if (api.g_main_context_iteration(null, 0) == 0) break;
    }
}

/// An external XDG portal owns the initial key press in a different process.
/// X11 can deliver its repeats to the parent as soon as the chooser closes.
/// Sample only at that handoff; in-process grabs are covered by GTK signals.
pub fn heldActivation() ?struct { symbol: c_uint, code: u8 } {
    const X11 = struct {
        g_type_name_from_instance: *const fn (*anyopaque) callconv(.c) String,
        gdk_x11_display_get_xdisplay: *const fn (*anyopaque) callconv(.c) *anyopaque,
        XKeysymToKeycode: *const fn (*anyopaque, c_ulong) callconv(.c) u8,
        XQueryKeymap: *const fn (*anyopaque, *[32]u8) callconv(.c) c_int,
    };
    const x = load(X11) catch return null;
    const display = api.gdk_display_get_default();
    if (!std.mem.eql(u8, std.mem.span(x.g_type_name_from_instance(display)), "GdkX11Display")) return null;
    const connection = x.gdk_x11_display_get_xdisplay(display);
    var keys: [32]u8 = undefined;
    if (x.XQueryKeymap(connection, &keys) == 0) return null;
    for ([_]c_uint{ 0xff0d, 0xff8d, 0xff1b, ' ' }) |symbol| {
        const code = x.XKeysymToKeycode(connection, symbol);
        if (code != 0 and keys[code / 8] & (@as(u8, 1) << @truncate(code)) != 0)
            return .{ .symbol = symbol, .code = code };
    }
    return null;
}

pub fn closeWindow(window: *W) void {
    api.gtk_widget_destroy(window);
    api.gdk_display_flush(api.gdk_display_get_default());
}

pub const Builder = struct {
    handle: *W,

    pub fn init(xml: [:0]const u8) !Builder {
        try gtk.init();
        return .{ .handle = api.gtk_builder_new_from_string(xml, @intCast(xml.len)) };
    }

    pub fn get(self: Builder, id: String) *W {
        // Only compiled-in .ui files and IDs are used here.
        return api.gtk_builder_get_object(self.handle, id) orelse unreachable;
    }

    pub fn deinit(self: Builder) void {
        api.g_object_unref(self.handle);
    }
};

const List = extern struct { data: [*:0]u8, next: ?*List };
const Native = struct {
    gtk_file_chooser_native_new: *const fn (String, *W, c_int, ?String, ?String) callconv(.c) *W,
    gtk_file_chooser_set_select_multiple: *const fn (*W, c_int) callconv(.c) void,
    gtk_file_chooser_get_filenames: *const fn (*W) callconv(.c) ?*List,
    gtk_file_filter_new: *const fn () callconv(.c) *W,
    gtk_file_filter_set_name: *const fn (*W, String) callconv(.c) void,
    gtk_file_filter_add_pattern: *const fn (*W, String) callconv(.c) void,
    gtk_file_chooser_add_filter: *const fn (*W, *W) callconv(.c) void,
    gtk_native_dialog_set_modal: *const fn (*W, c_int) callconv(.c) void,
    gtk_native_dialog_show: *const fn (*W) callconv(.c) void,
    gtk_native_dialog_destroy: *const fn (*W) callconv(.c) void,
    g_slist_free: *const fn (?*List) callconv(.c) void,
};

// The chooser and its parent have stable addresses between show and deinit.
// GTK sends response on the same main context; never enter the driver from it.
pub const Chooser = struct {
    const Kind = enum { language, archive };
    native: *const Native = undefined,
    dialog: ?*W = null,
    kind: Kind = .language,
    accepted: ?bool = null,

    fn response(_: *W, id: c_int, self: *Chooser) callconv(.c) void {
        self.accepted = id == -3; // GTK_RESPONSE_ACCEPT
    }

    pub fn show(self: *Chooser, owner: *W, kind: Kind) !void {
        if (self.dialog != null) return;
        const n = try load(Native);
        const archive = kind == .archive;
        const title = lang.text(if (archive) .archive_title else .import_title);
        const dialog = n.gtk_file_chooser_native_new(title, owner, 0, null, null);
        self.* = .{ .native = n, .dialog = dialog, .kind = kind };
        n.gtk_native_dialog_set_modal(dialog, 1);
        n.gtk_file_chooser_set_select_multiple(dialog, @intFromBool(archive));
        const filter = n.gtk_file_filter_new();
        n.gtk_file_filter_set_name(filter, lang.text(if (archive) .archive_filter else .import_filter));
        // GtkFileFilter patterns are case-sensitive globs, without ranges.
        if (archive) {
            addExtension(n, filter, "nar");
            addExtension(n, filter, "zip");
        } else addExtension(n, filter, "lang");
        n.gtk_file_chooser_add_filter(dialog, filter);
        connect(dialog, "response", response, self);
        n.gtk_native_dialog_show(dialog);
    }

    fn addExtension(n: *const Native, filter: *W, comptime suffix: []const u8) void {
        var pattern = ("*." ++ suffix ++ "\x00").*;
        for (0..1 << suffix.len) |mask| {
            for (suffix, 0..) |c, i| pattern[2 + i] = if ((mask >> @intCast(i)) & 1 == 0) c else std.ascii.toUpper(c);
            n.gtk_file_filter_add_pattern(filter, @ptrCast(&pattern));
        }
    }

    pub fn deinit(self: *Chooser) void {
        if (self.dialog) |dialog| {
            self.native.gtk_native_dialog_destroy(dialog);
            api.g_object_unref(dialog);
            self.* = .{};
        }
    }

    pub fn take(self: *Chooser, a: Allocator) !?[]const u8 {
        const accepted = self.accepted orelse return null;
        defer self.deinit();
        if (!accepted) return null;
        const list = self.native.gtk_file_chooser_get_filenames(self.dialog.?);
        defer {
            var it = list;
            while (it) |item| : (it = item.next) api.g_free(item.data);
            self.native.g_slist_free(list);
        }
        return try collect(a, self.kind, list);
    }

    fn collect(a: Allocator, kind: Kind, list: ?*List) ![]const u8 {
        var paths: std.ArrayList(u8) = .empty;
        defer paths.deinit(a);
        var it = list;
        while (it) |item| : (it = item.next) {
            const path = std.mem.span(item.data);
            if (!std.fs.path.isAbsolutePosix(path) or std.mem.findAny(u8, path, "\r\n\x01") != null) continue;
            if (kind == .language) return a.dupe(u8, path);
            if (!std.ascii.endsWithIgnoreCase(path, ".nar") and !std.ascii.endsWithIgnoreCase(path, ".zip")) continue;
            if (paths.items.len != 0) try paths.append(a, 1);
            try paths.appendSlice(a, path);
        }
        if (paths.items.len == 0) return error.InvalidSelection;
        return paths.toOwnedSlice(a);
    }
};

test "GTK archive selection owns its paths and cannot inject a second drop" {
    const a = std.testing.allocator;
    var first = "/あ.NaR".*;
    var last = "/b.ZIP".*;
    var files: [5]List = undefined;
    const names = [_][*:0]u8{ &first, @constCast("/x\x01wrong.zip"), @constCast("/bad.txt"), @constCast("dir/a.zip"), &last };
    for (&files, names, 0..) |*node, name, i| node.* = .{ .data = name, .next = if (i + 1 < files.len) &files[i + 1] else null };
    const paths = try Chooser.collect(a, .archive, &files[0]);
    defer a.free(paths);
    first[1] = 'x';
    last[1] = 'z';
    try std.testing.expectEqualStrings("/あ.NaR\x01/b.ZIP", paths);
}
