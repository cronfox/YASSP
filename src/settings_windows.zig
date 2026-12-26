//! Supervisor-owned modeless dialog. USER32 owns the draft in the controls;
//! no window procedure holds a pointer to the movable Window value.
const std = @import("std");
const user = @import("direct_win32.zig");
const Chooser = @import("file_windows.zig").Chooser;
const Settings = @import("settings.zig");
const lang = @import("i18n.zig");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

const Id = enum(i32) {
    ok = 1, // IDOK and IDCANCEL are used by the dialog manager.
    cancel = 2,
    apply = 100,
    categories,
    general,
    language,
    selector,
    ghost_menu,
    language_help,
    playback,
    media_help,
    music,
    video,
    media_privacy,
    separator,
    import_language,
    import_status,
    _,
};

const Class = enum(u16) { button = 0x80, static = 0x82, list = 0x83, combo = 0x85 };

// DLGTEMPLATE and its DWORD-aligned DLGITEMTEMPLATEs. Empty titles are
// populated before showing the dialog. Coordinates are font-relative DLUs.
const Item = extern struct {
    style: u32,
    extended: u32 = 0,
    x: i16,
    y: i16,
    width: i16,
    height: i16,
    id: u16,
    ordinal: u16 = 0xffff,
    class: Class,
    title: u16 = 0,
    data_size: u16 = 0,
};

fn item(id: Id, class: Class, style: u32, x: i16, y: i16, width: i16, height: i16) Item {
    return .{
        .style = 0x50000000 | style, // WS_CHILD | WS_VISIBLE
        .x = x,
        .y = y,
        .width = width,
        .height = height,
        .id = @intCast(@backingInt(id)),
        .class = class,
    };
}

const tab = 0x00010000; // WS_TABSTOP
const group = 0x00020007; // WS_GROUP | BS_GROUPBOX
const check = tab | 3; // BS_AUTOCHECKBOX
const literal = 0x80; // SS_NOPREFIX
const selector_width = 138;
const items = [_]Item{
    item(.categories, .list, tab | 0x00800101, 10, 9, 84, 137), // WS_BORDER | LBS_NOINTEGRALHEIGHT | LBS_NOTIFY
    item(.general, .button, group, 102, 7, 278, 139),
    item(.language, .static, literal, 114, 25, 254, 12),
    item(.selector, .combo, tab | 0x00200003, 114, 40, selector_width, 110), // WS_VSCROLL | CBS_DROPDOWNLIST
    item(.import_language, .button, tab, 258, 39, 110, 16),
    item(.ghost_menu, .button, check, 114, 69, 254, 14),
    item(.language_help, .static, literal, 114, 98, 254, 16),
    item(.playback, .button, group, 102, 7, 278, 139),
    item(.media_help, .static, literal, 114, 25, 254, 23),
    item(.music, .button, check, 114, 53, 254, 14),
    item(.video, .button, check, 114, 76, 254, 14),
    item(.media_privacy, .static, literal, 114, 98, 254, 16),
    item(.import_status, .static, literal, 114, 119, 254, 18),
    item(.separator, .static, 0x10, 10, 155, 370, 1), // SS_ETCHEDHORZ
    item(.ok, .button, tab | 0x00020001, 196, 164, 58, 16), // WS_GROUP | BS_DEFPUSHBUTTON
    item(.cancel, .button, tab, 259, 164, 58, 16),
    item(.apply, .button, tab, 322, 164, 58, 16),
};

const Template = extern struct {
    // WS_POPUP | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX |
    // DS_CENTER | DS_MODALFRAME | DS_SETFONT
    style: u32 = 0x80ca08c0,
    extended: u32 = 0,
    count: u16 = items.len,
    x: i16 = 0,
    y: i16 = 0,
    width: i16 = 390,
    height: i16 = 190,
    menu: u16 = 0,
    class: u16 = 0,
    title: u16 = 0,
    points: u16 = 9,
    font: [9]u16 = wide("Segoe UI")[0..9].*,
    controls: [items.len]Item = items,
};
const template = Template{};
comptime {
    std.debug.assert(@offsetOf(Template, "controls") == 44);
    std.debug.assert(@sizeOf(Item) == 28);
}

const Action = enum(usize) { idle, apply, ok, cancel, import_language };
const dwlp_user = 2 * @sizeOf(usize);

fn request(hwnd: usize, action: Action) isize {
    _ = SetWindowLongPtrW(hwnd, dwlp_user, @backingInt(action));
    return 1;
}

fn showPage(hwnd: usize, playback: bool) void {
    const general_ids: []const Id = &.{ .general, .language, .selector, .import_language, .ghost_menu, .language_help };
    const playback_ids: []const Id = &.{ .playback, .media_help, .music, .video, .media_privacy };
    for (if (playback) general_ids else playback_ids) |id| _ = ShowWindow(GetDlgItem(hwnd, id), 0);
    for (if (playback) playback_ids else general_ids) |id| _ = ShowWindow(GetDlgItem(hwnd, id), 5);
}

fn dialogProc(hwnd: usize, msg: u32, wp: usize, _: isize) callconv(.winapi) isize {
    switch (msg) {
        0x0110 => return 1, // WM_INITDIALOG: first tab stop is the category list.
        user.wm_close => return request(hwnd, .cancel),
        0x0111 => { // WM_COMMAND
            if (IsWindowEnabled(hwnd) == 0) return 1;
            const id: Id = @fromBackingInt(@intCast(wp & 0xffff));
            const notification = wp >> 16;
            if (id == .categories and notification == 1) { // LBN_SELCHANGE
                showPage(hwnd, SendDlgItemMessageW(hwnd, .categories, 0x0188, 0, 0) == 1); // LB_GETCURSEL
                return 1;
            }
            if (notification == 0) return switch (id) { // BN_CLICKED
                .ok => request(hwnd, .ok),
                .cancel => request(hwnd, .cancel),
                .apply => request(hwnd, .apply),
                .import_language => request(hwnd, .import_language),
                else => 0,
            };
        },
        else => {},
    }
    return 0;
}

const cb_getcursel = 0x0147;
const cb_setcursel = 0x014e;
const cb_showdropdown = 0x014f;
const cb_getdroppedstate = 0x0157;

pub const Window = struct {
    a: std.mem.Allocator,
    hwnd: usize,
    unlisted: lang.Code = .{},
    chooser: Chooser = .{},
    modal_depth: usize = 0,
    focus_before_modal: usize = 0,

    pub fn open(a: std.mem.Allocator, initial: Settings) !Window {
        // A per-monitor-v2 dialog gets native font and control rescaling
        // when it moves. Restore the supervisor's context after creation.
        const previous = SetThreadDpiAwarenessContext(-4);
        defer if (previous != 0) {
            _ = SetThreadDpiAwarenessContext(previous);
        };
        const instance = GetModuleHandleW(null) orelse return error.ModuleHandleUnavailable;
        const hwnd = CreateDialogIndirectParamW(instance, &template, 0, dialogProc, 0);
        if (hwnd == 0) return error.SettingsDialogFailed;
        var self = Window{ .a = a, .hwnd = hwnd };
        errdefer self.deinit();
        try self.translate(0, initial.language, .committed);
        inline for (.{ Id.ghost_menu, Id.music, Id.video }) |id| {
            _ = SendDlgItemMessageW(hwnd, id, 0x00f1, @intFromBool(@field(initial, @tagName(id))), 0); // BM_SETCHECK
        }
        showPage(hwnd, false);
        self.raise();
        _ = SendMessageW(hwnd, 0x0028, GetDlgItem(hwnd, .categories), 1); // WM_NEXTDLGCTL
        return self;
    }

    pub fn raise(self: *Window) void {
        if (self.modal_depth != 0) return;
        _ = ShowWindow(self.hwnd, if (IsIconic(self.hwnd) != 0) 9 else 5);
        _ = SetForegroundWindow(self.hwnd);
    }

    pub fn suspendDialog(self: *Window) void {
        // A supervisor prompt can overlap the asynchronous language picker.
        self.modal_depth += 1;
        if (self.modal_depth != 1) return;
        const focus = GetFocus();
        self.focus_before_modal = if (IsChild(self.hwnd, focus) != 0) focus else 0;
        _ = SendDlgItemMessageW(self.hwnd, .selector, cb_showdropdown, 0, 0);
        _ = EnableWindow(self.hwnd, 0);
    }

    pub fn resumeDialog(self: *Window) void {
        self.modal_depth -= 1;
        if (self.modal_depth != 0) return;
        _ = EnableWindow(self.hwnd, 1);
        if (self.focus_before_modal != 0) {
            _ = SetForegroundWindow(self.hwnd);
            _ = SendMessageW(self.hwnd, 0x0028, self.focus_before_modal, 1); // WM_NEXTDLGCTL
            self.focus_before_modal = 0;
        }
    }

    pub fn takeImport(self: *Window, a: std.mem.Allocator) !?[]const u8 {
        if (user.getWindowLong(self.hwnd, dwlp_user) == @backingInt(Action.import_language)) {
            _ = request(self.hwnd, .idle);
            if (!self.chooser.active()) {
                self.suspendDialog();
                errdefer self.resumeDialog();
                try self.chooser.show(self.hwnd, .language);
            }
        }
        if (!self.chooser.active()) return null;
        defer if (!self.chooser.active()) self.resumeDialog();
        const path = try self.chooser.take(a) orelse return null;
        defer a.free(path);
        return try std.unicode.utf16LeToUtf8Alloc(a, path);
    }

    pub fn imported(self: *Window, result: lang.ImportResult) !void {
        var labels = try Labels.init(self.a, self.hwnd);
        defer labels.deinit();
        const key: lang.Key = switch (result) {
            .success => |code| blk: {
                // Refresh the choices only. The page, focus, checkboxes and
                // UI language stay as they were until the user applies.
                try self.populateLanguages(&labels, code);
                break :blk .import_ok;
            },
            .invalid => .import_invalid,
            .exists => .import_exists,
            .failed => .import_failed,
            .unavailable => .import_unavailable,
        };
        const status = try labels.make(lang.text(key), 254, false);
        if (SetWindowTextW(GetDlgItem(self.hwnd, .import_status), status) == 0) return error.SettingsDialogFailed;
    }

    pub fn closed(self: *const Window) bool {
        return self.hwnd == 0;
    }

    pub fn deinit(self: *Window) void {
        if (!self.closed()) {
            self.chooser.deinit();
            _ = user.DestroyWindow(self.hwnd);
            self.hwnd = 0;
        }
    }

    fn shortcut(self: *Window, msg: user.Message) bool {
        if (msg.message != 0x0100) return false; // WM_KEYDOWN
        if (msg.hwnd != self.hwnd and IsChild(self.hwnd, msg.hwnd) == 0) return false;
        const enter = msg.wparam == 0x0d;
        const escape = msg.wparam == 0x1b;
        const repeat = (msg.lparam & (1 << 30)) != 0;
        // Holding the key used to close a dropdown must not submit/cancel
        // the dialog on the first auto-repeat.
        if ((enter or escape) and repeat) return true;
        const selector = GetDlgItem(self.hwnd, .selector);
        if (msg.hwnd == selector and SendMessageW(selector, cb_getdroppedstate, 0, 0) != 0) {
            if (enter or escape) {
                // Let the native combo commit or roll back its own selection
                // without IsDialogMessage translating this into IDOK/IDCANCEL.
                _ = user.DispatchMessageW(&msg);
                return true;
            }
            if (msg.wparam != 'O') return false;
        }
        if ((enter or msg.wparam == 'O') and GetKeyState(0x11) < 0) {
            if (!repeat) {
                _ = SendMessageW(selector, cb_showdropdown, 0, 0);
                _ = request(self.hwnd, if (enter) .apply else .import_language);
            }
            return true;
        }
        if (msg.hwnd != selector) return false;
        switch (msg.wparam) {
            0x0d => _ = request(self.hwnd, .ok),
            0x1b => _ = request(self.hwnd, .cancel),
            0x25, 0x27 => { // VK_LEFT / VK_RIGHT
                const index = SendDlgItemMessageW(self.hwnd, .selector, cb_getcursel, 0, 0);
                const count = SendDlgItemMessageW(self.hwnd, .selector, 0x0146, 0, 0); // CB_GETCOUNT
                const next = if (msg.wparam == 0x25) index - 1 else index + 1;
                if (next >= 0 and next < count) _ = SendDlgItemMessageW(self.hwnd, .selector, cb_setcursel, @intCast(next), 0);
            },
            else => return false,
        }
        return true;
    }

    pub fn poll(self: *Window) !?Settings {
        if (self.closed()) return null;
        var msg: user.Message = undefined;
        // Bound each turn so sustained input cannot starve the supervisor.
        // IsDialogMessage handles Tab, default buttons and control mnemonics.
        for (0..128) |_| {
            if (user.getWindowLong(self.hwnd, dwlp_user) != 0) break;
            if (user.PeekMessageW(&msg, 0, 0, 0, user.pm_remove) == 0) break;
            if (msg.message == user.wm_quit) {
                user.PostQuitMessage(@bitCast(@as(u32, @truncate(msg.wparam))));
                self.deinit();
                return null;
            }
            if (self.modal_depth != 0) {
                // A key queued just before suspension must not edit the draft.
                if (msg.message >= 0x0100 and msg.message <= 0x0109 and
                    (msg.hwnd == self.hwnd or IsChild(self.hwnd, msg.hwnd) != 0)) continue;
            } else if (self.shortcut(msg) or IsDialogMessageW(self.hwnd, &msg) != 0) continue;
            _ = TranslateMessage(&msg);
            _ = user.DispatchMessageW(&msg);
        }
        const action: Action = @fromBackingInt(user.getWindowLong(self.hwnd, dwlp_user));
        if (action == .idle or action == .import_language) return null;
        _ = request(self.hwnd, .idle);
        defer if (action != .apply) self.deinit();
        if (action == .cancel) return null;

        const selection = SendDlgItemMessageW(self.hwnd, .selector, cb_getcursel, 0, 0);
        if (selection < 0) return error.SettingsDialogFailed;
        const index: usize = @intCast(selection);
        const choices = lang.choices();
        var after = Settings{
            .language = if (index == 0) .{} else if (index <= choices.len) choices[index - 1].code else self.unlisted,
        };
        inline for (.{ Id.ghost_menu, Id.music, Id.video }) |id| {
            @field(after, @tagName(id)) = SendDlgItemMessageW(self.hwnd, id, 0x00f0, 0, 0) == 1; // BM_GETCHECK
        }
        if (action == .apply) {
            if (lang.needsApply(after.language)) {
                const page = SendDlgItemMessageW(self.hwnd, .categories, 0x0188, 0, 0);
                try self.translate(@intCast(page), after.language, .draft);
            }
            if (SetWindowTextW(GetDlgItem(self.hwnd, .import_status), wide("")) == 0) return error.SettingsDialogFailed;
        }
        return after;
    }

    fn translate(self: *Window, page: usize, language: lang.Code, source: enum { committed, draft }) !void {
        const hwnd = self.hwnd;
        var labels = try Labels.init(self.a, hwnd);
        defer labels.deinit();
        if (source == .draft) labels.draft = language;

        const title = try labels.make(labels.lookup(.settings_title), 320, false);
        if (SetWindowTextW(hwnd, title) == 0) return error.SettingsDialogFailed;
        inline for (items) |entry| {
            const id: Id = @fromBackingInt(entry.id);
            if (id != .categories and id != .selector and id != .separator and id != .import_status) {
                const key: lang.Key = @field(lang.Key, @tagName(id));
                const button = entry.class == .button;
                const width = entry.width - @as(i16, if (button) 16 else 0);
                const caption = try labels.make(labels.lookup(key), width, button);
                if (SetWindowTextW(GetDlgItem(hwnd, id), caption) == 0) return error.SettingsDialogFailed;
            }
        }
        _ = SendDlgItemMessageW(hwnd, .categories, 0x0184, 0, 0); // LB_RESETCONTENT
        for ([_]lang.Key{ .general, .playback }) |key| {
            const text = try labels.make(labels.lookup(key), 80, false);
            if (SendDlgItemMessageW(hwnd, .categories, 0x0180, 0, @bitCast(@intFromPtr(text))) < 0) return error.SettingsDialogFailed;
        }
        if (SendDlgItemMessageW(hwnd, .categories, 0x0186, page, 0) < 0) return error.SettingsDialogFailed; // LB_SETCURSEL

        try self.populateLanguages(&labels, language);
    }

    fn populateLanguages(self: *Window, labels: *Labels, language: lang.Code) !void {
        const hwnd = self.hwnd;
        _ = SendDlgItemMessageW(hwnd, .selector, 0x014b, 0, 0); // CB_RESETCONTENT
        try labels.addLanguage(hwnd, labels.lookup(.automatic));
        var index: usize = 0;
        const choices = lang.choices();
        for (choices, 1..) |choice, i| {
            try labels.addLanguage(hwnd, choice.name);
            if (std.meta.eql(choice.code, language)) index = i;
        }
        // An external file may have disappeared since the last save. Do
        // not reset that preference when applying an unrelated checkbox.
        if (index == 0 and language.slice().len != 0) {
            try labels.addLanguage(hwnd, language.slice());
            self.unlisted = language;
            index = choices.len + 1;
        }
        if (SendDlgItemMessageW(hwnd, .selector, cb_setcursel, index, 0) < 0) return error.SettingsDialogFailed;
    }
};

const Labels = struct {
    a: std.mem.Allocator,
    hwnd: usize,
    dc: usize,
    previous_font: usize,
    unit: i32,
    scratch: std.ArrayList(u16) = .empty,
    draft: ?lang.Code = null,

    fn lookup(self: *const Labels, key: lang.Key) [:0]const u8 {
        return if (self.draft) |code| lang.inLanguage(code, key) else lang.text(key);
    }

    fn init(a: std.mem.Allocator, hwnd: usize) !Labels {
        var base = Rect{ .right = 4 };
        if (MapDialogRect(hwnd, &base) == 0) return error.SettingsDialogFailed;
        const dc = GetDC(hwnd);
        if (dc == 0) return error.DeviceContextFailed;
        errdefer _ = ReleaseDC(hwnd, dc);
        const old = SelectObject(dc, @bitCast(SendMessageW(hwnd, 0x0031, 0, 0))); // WM_GETFONT
        if (old == 0) return error.DeviceContextFailed;
        return .{ .a = a, .hwnd = hwnd, .dc = dc, .previous_font = old, .unit = base.right };
    }

    fn deinit(self: *Labels) void {
        self.scratch.deinit(self.a);
        _ = SelectObject(self.dc, self.previous_font);
        _ = ReleaseDC(self.hwnd, self.dc);
    }

    fn make(self: *Labels, text: []const u8, width: i32, button: bool) ![*:0]const u16 {
        // Controls copy their strings synchronously. Reuse storage for the
        // UTF-16 source and up to two output units per input unit plus …\0.
        try self.scratch.ensureTotalCapacity(self.a, 3 * text.len + 2);
        const buffer = self.scratch.unusedCapacitySlice();
        const n = try std.unicode.utf8ToUtf16Le(buffer, text);
        const pixels = @divTrunc((width - 10) * self.unit, 4); // reserve ellipsis
        var fit: i32 = undefined;
        var size: [2]i32 = undefined;
        if (GetTextExtentExPointW(self.dc, buffer.ptr, @intCast(n), pixels, &fit, null, &size) == 0) return error.SettingsDialogFailed;
        return label(buffer[n..], buffer[0..n], @intCast(fit), button).ptr;
    }

    fn addLanguage(self: *Labels, hwnd: usize, name: []const u8) !void {
        const text = try self.make(name, selector_width - 20, false);
        if (SendDlgItemMessageW(hwnd, .selector, 0x0143, 0, @bitCast(@intFromPtr(text))) < 0) return error.SettingsDialogFailed; // CB_ADDSTRING
    }
};

const Rect = extern struct { left: i32 = 0, top: i32 = 0, right: i32 = 0, bottom: i32 = 0 };
extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) ?std.os.windows.HANDLE;
extern "user32" fn CreateDialogIndirectParamW(std.os.windows.HANDLE, *const Template, usize, *const @TypeOf(dialogProc), isize) callconv(.winapi) usize;
extern "user32" fn SetThreadDpiAwarenessContext(isize) callconv(.winapi) isize;
extern "user32" fn IsDialogMessageW(usize, *user.Message) callconv(.winapi) i32;
extern "user32" fn TranslateMessage(*const user.Message) callconv(.winapi) i32;
extern "user32" fn SendMessageW(usize, u32, usize, isize) callconv(.winapi) isize;
extern "user32" fn SendDlgItemMessageW(usize, Id, u32, usize, isize) callconv(.winapi) isize;
extern "user32" fn GetDlgItem(usize, Id) callconv(.winapi) usize;
extern "user32" fn MapDialogRect(usize, *Rect) callconv(.winapi) i32;
extern "user32" fn SetWindowTextW(usize, [*:0]const u16) callconv(.winapi) i32;
extern "user32" fn SetWindowLongPtrW(usize, i32, usize) callconv(.winapi) usize;
extern "user32" fn ShowWindow(usize, i32) callconv(.winapi) i32;
extern "user32" fn IsIconic(usize) callconv(.winapi) i32;
extern "user32" fn IsChild(usize, usize) callconv(.winapi) i32;
extern "user32" fn GetFocus() callconv(.winapi) usize;
extern "user32" fn EnableWindow(usize, i32) callconv(.winapi) i32;
extern "user32" fn IsWindowEnabled(usize) callconv(.winapi) i32;
extern "user32" fn SetForegroundWindow(usize) callconv(.winapi) i32;
extern "user32" fn GetKeyState(i32) callconv(.winapi) i16;
extern "user32" fn GetDC(usize) callconv(.winapi) usize;
extern "user32" fn ReleaseDC(usize, usize) callconv(.winapi) i32;
extern "gdi32" fn SelectObject(usize, usize) callconv(.winapi) usize;
extern "gdi32" fn GetTextExtentExPointW(usize, [*]const u16, i32, i32, *i32, ?[*]i32, *[2]i32) callconv(.winapi) i32;

// GDI reports fit in UTF-16 units. Only buttons (including group boxes)
// treat ampersands as mnemonic markers; all translations are literal text.
fn label(out: []u16, text: []const u16, fit: usize, button: bool) [:0]const u16 {
    var end = fit;
    if (end > 0 and std.unicode.utf16IsHighSurrogate(text[end - 1])) end -= 1;
    var n: usize = 0;
    for (text[0..end]) |unit| {
        out[n] = unit;
        n += 1;
        if (button and unit == '&') {
            out[n] = '&';
            n += 1;
        }
    }
    if (end < text.len) {
        out[n] = '…';
        n += 1;
    }
    out[n] = 0;
    return out[0..n :0];
}

test "a clipped Windows button label neither splits a surrogate nor turns translated text into an accelerator" {
    var out: [32]u16 = undefined;
    const source = wide("R&D𠮷語");
    try std.testing.expectEqualSlices(u16, wide("R&&D…"), label(&out, source, 4, true));
    try std.testing.expectEqualSlices(u16, wide("R&D𠮷…"), label(&out, source, 5, false));
    try std.testing.expectEqualSlices(u16, source, label(&out, source, 6, false));
}
