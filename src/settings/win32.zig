//! Modeless USER32 settings dialog. The window stores a pending action,
//! never the address of the movable adapter or controller.
const std = @import("std");
const user = @import("../platform/win32.zig");
const Chooser = @import("../platform/file_win32.zig").Chooser;
const model = @import("model.zig");
const form = @import("form.zig");
const lang = @import("../i18n.zig");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

const Id = enum(i32) {
    ok = 1, // IDOK and IDCANCEL are used by the dialog manager.
    cancel = 2,
    categories = 100,
    selector,
    version,
    build,
    backend,
    message,
    separator,
    import_status,
    _,

    // Each translated control owns a caption ID and, for sliders, two
    // adjacent IDs for the native trackbar and its numeric readout.
    fn caption(key: lang.Key) Id {
        return switch (key) {
            .ok => .ok,
            .cancel => .cancel,
            else => @fromBackingInt(256 + 3 * @as(i32, @backingInt(key))),
        };
    }

    fn track(key: lang.Key) Id {
        return @fromBackingInt(@backingInt(caption(key)) + 1);
    }

    fn value(key: lang.Key) Id {
        return @fromBackingInt(@backingInt(caption(key)) + 2);
    }
};

const Class = enum(u16) { button = 0x80, static = 0x82, list = 0x83, combo = 0x85, slider };

// Font-relative dialog units. Keep the metadata out of USER32's template:
// its variable-length class is either an ordinal or a UTF-16 class name.
const Item = struct {
    id: Id,
    class: Class,
    style: u32,
    x: i16,
    y: i16,
    width: i16,
    height: i16,
    key: ?lang.Key = null,

    fn encode(comptime self: Item) [if (self.class == .slider) 30 else 14]u16 {
        const class = if (self.class == .slider)
            wide("msctls_trackbar32")[0..18].*
        else
            [_]u16{ 0xffff, @backingInt(self.class) };
        return [_]u16{
            @truncate(self.style),          @truncate(self.style >> 16), 0,                    0,
            @bitCast(self.x),               @bitCast(self.y),            @bitCast(self.width), @bitCast(self.height),
            @intCast(@backingInt(self.id)),
        } ++ class ++ [_]u16{ 0, 0, 0 }; // Empty title, no creation data, DWORD alignment.
    }
};

fn item(id: Id, class: Class, style: u32, x: i16, y: i16, width: i16, height: i16) Item {
    return .{
        .style = 0x50000000 | style, // WS_CHILD | WS_VISIBLE
        .x = x,
        .y = y,
        .width = width,
        .height = height,
        .id = id,
        .class = class,
    };
}

fn named(key: lang.Key, class: Class, style: u32, x: i16, y: i16, width: i16, height: i16) Item {
    var control = item(.caption(key), class, style, x, y, width, height);
    control.key = key;
    return control;
}

const tab = 0x00010000; // WS_TABSTOP
const group = 0x00020007; // WS_GROUP | BS_GROUPBOX
const checkbox = tab | 3; // BS_AUTOCHECKBOX
const literal = 0x80; // SS_NOPREFIX
const left = 102;
const full = 261;
const column = 127;
const right = left + full - column;
const pages = std.enums.values(model.Page);

fn rowHeight(kind: form.Kind) i16 {
    return switch (kind) {
        .language => 33,
        .check => 16,
        .note, .status => 23,
        .slider => 25,
        .button, .pair, .version => 19,
        .build, .backend => 12,
    };
}

fn rowControls(comptime row: form.Row, comptime y: i16) []const Item {
    return switch (row.kind) {
        .language => &.{
            named(@field(lang.Key, row.id), .static, literal, left, y, full, 11),
            item(.selector, .combo, tab | 0x00200003, left, y + 12, column, 110), // WS_VSCROLL | CBS_DROPDOWNLIST
            named(@field(lang.Key, row.other.?), .button, tab, right, y + 11, column, 15),
        },
        .check => &.{named(@field(lang.Key, row.id), .button, checkbox, left, y, full, 12)},
        .note => &.{named(@field(lang.Key, row.id), .static, literal, left, y + 1, full, 20)},
        .slider => blk: {
            const key = @field(lang.Key, row.id);
            var track = item(.track(key), .slider, tab | 1, left + 108, y, 130, 21); // TBS_AUTOTICKS
            track.key = key;
            break :blk &.{
                named(key, .static, literal, left, y + 3, 106, 20),
                track,
                item(.value(key), .static, literal | 2, left + 239, y + 3, 22, 12), // SS_RIGHT
            };
        },
        .button => &.{named(@field(lang.Key, row.id), .button, tab, left, y, full, 15)},
        .pair => &.{
            named(@field(lang.Key, row.id), .button, tab, left, y, column, 15),
            named(@field(lang.Key, row.other.?), .button, tab, right, y, column, 15),
        },
        .version => &.{item(.version, .button, tab, left, y, full, 15)},
        .build, .backend => &.{item(@field(Id, row.id), .static, literal, left, y, full, 11)},
        .status => &.{item(.message, .static, literal, left, y, full, 20)},
    };
}

// The schema order is also the dialog manager's native Tab order.
const panels = blk: {
    @setEvalBranchQuota(20_000);
    var result: [pages.len][]const Item = undefined;
    for (pages, &result) |page, *panel| {
        var controls: []const Item = &.{named(form.heading(page), .static, literal, 94, 6, 277, 12)};
        var y: i16 = 21;
        for (form.sections(page)) |section| {
            var height: i16 = 17;
            for (section.rows) |row| height += rowHeight(row.kind);
            controls = controls ++ [_]Item{named(section.title, .button, group, 94, y, 277, height)};
            y += 13;
            for (section.rows) |row| {
                controls = controls ++ rowControls(row, y);
                y += rowHeight(row.kind);
            }
            y += 4 + 6; // Lower inset and gap to the next section.
        }
        std.debug.assert(y - 6 <= 184);
        panel.* = controls;
    }
    break :blk result;
};

const items = blk: {
    var controls: []const Item = &.{
        item(.categories, .list, tab | 0x00820101, 5, 4, 84, 191), // WS_BORDER | WS_GROUP | LBS_NOINTEGRALHEIGHT | LBS_NOTIFY
    };
    for (panels) |panel| controls = controls ++ panel;
    break :blk controls ++ [_]Item{
        item(.import_status, .static, literal, 94, 184, 277, 12),
        item(.separator, .static, 0x10, 5, 197, 366, 1), // SS_ETCHEDHORZ
        named(.help, .button, tab | 0x00020000, 5, 201, 58, 15), // WS_GROUP
        named(.ok, .button, tab | 1, 187, 201, 58, 15), // BS_DEFPUSHBUTTON
        named(.cancel, .button, tab, 250, 201, 58, 15),
        named(.apply, .button, tab, 313, 201, 58, 15),
    };
};

const records = blk: {
    @setEvalBranchQuota(20_000);
    var words: []const u16 = &.{};
    for (items) |control| words = words ++ control.encode();
    break :blk words[0..words.len].*;
};

const Template = extern struct {
    // WS_POPUP | WS_CAPTION | WS_SYSMENU | WS_MINIMIZEBOX |
    // DS_CENTER | DS_MODALFRAME | DS_SETFONT
    style: u32 = 0x80ca08c0,
    extended: u32 = 0,
    count: u16 = items.len,
    x: i16 = 0,
    y: i16 = 0,
    width: i16 = 376,
    height: i16 = 220,
    menu: u16 = 0,
    class: u16 = 0,
    title: u16 = 0,
    points: u16 = 9,
    font: [9]u16 = wide("Segoe UI")[0..9].*,
    controls: @TypeOf(records) align(4) = records,
};
const template = Template{};
comptime {
    std.debug.assert(@offsetOf(Template, "controls") == 44);
    std.debug.assert(@sizeOf(@TypeOf(records)) % 4 == 0);
}

const dwlp_user = 2 * @sizeOf(usize);

fn request(hwnd: usize, action: model.Action) isize {
    _ = SetWindowLongPtrW(hwnd, dwlp_user, @backingInt(action));
    return 1;
}

fn updateNumber(hwnd: usize, key: lang.Key) void {
    const position = SendDlgItemMessageW(hwnd, .track(key), 0x0400, 0, 0); // TBM_GETPOS
    _ = SetDlgItemInt(hwnd, .value(key), @intCast(position), 0);
}

const heading_property = wide("YASSP.Settings.HeadingFont");
const refresh_heading = 0x8001; // WM_APP + 1

fn updateHeading(hwnd: usize) void {
    // Derive the weight from the realized dialog font, including its DPI.
    var font: LogFont = undefined;
    const base: usize = @bitCast(SendMessageW(hwnd, 0x0031, 0, 0)); // WM_GETFONT
    if (GetObjectW(base, @sizeOf(LogFont), &font) == 0) return;
    font.weight = 700;
    const bold = CreateFontIndirectW(&font);
    if (bold == 0) return;
    const previous = GetPropW(hwnd, heading_property);
    if (SetPropW(hwnd, heading_property, bold) == 0) {
        _ = DeleteObject(bold);
        return;
    }
    inline for (pages) |page| {
        _ = SendDlgItemMessageW(hwnd, .caption(form.heading(page)), 0x0030, bold, 1); // WM_SETFONT
    }
    if (previous != 0) _ = DeleteObject(previous);
}

fn brightness(rgb: u32) u32 {
    return (rgb & 0xff) + 2 * ((rgb >> 8) & 0xff) + ((rgb >> 16) & 0xff);
}

fn updateFrame(hwnd: usize) void {
    // Match the native dialog palette, not an application-specific theme.
    // DWMWA_USE_IMMERSIVE_DARK_MODE is optional on older Windows and Wine.
    const dark: i32 = @intFromBool(brightness(GetSysColor(15)) < brightness(GetSysColor(18))); // COLOR_BTNFACE / COLOR_BTNTEXT
    _ = DwmSetWindowAttribute(hwnd, 20, &dark, @sizeOf(i32));
}

fn dialogProc(hwnd: usize, msg: u32, wp: usize, lp: isize) callconv(.winapi) isize {
    switch (msg) {
        0x0110 => { // WM_INITDIALOG: first tab stop is the category list.
            updateHeading(hwnd);
            updateFrame(hwnd);
            return 1;
        },
        0x031a, 0x0015, 0x001a => updateFrame(hwnd), // WM_THEMECHANGED, WM_SYSCOLORCHANGE, WM_SETTINGCHANGE
        0x02e0 => { // WM_DPICHANGED: let USER32 rescale the dialog before deriving a fresh heading font.
            _ = PostMessageW(hwnd, refresh_heading, 0, 0);
        },
        refresh_heading => {
            updateHeading(hwnd);
            return 1;
        },
        0x0082 => { // WM_NCDESTROY, after the children have released the font.
            const bold = RemovePropW(hwnd, heading_property);
            if (bold != 0) _ = DeleteObject(bold);
        },
        0x0114 => { // WM_HSCROLL: read the actual trackbar position for keyboard and pointer changes.
            if (lp == 0) return 0;
            const source = GetDlgCtrlID(@bitCast(lp));
            inline for (items) |entry| {
                if (entry.class == .slider and entry.id == source) {
                    updateNumber(hwnd, entry.key.?);
                    return 1;
                }
            }
        },
        user.wm_close => return request(hwnd, .cancel),
        0x0111 => { // WM_COMMAND
            if (IsWindowEnabled(hwnd) == 0) return 1;
            const id: Id = @fromBackingInt(@intCast(wp & 0xffff));
            const notification = wp >> 16;
            if (id == .selector and notification == 1) return request(hwnd, .language_changed); // CBN_SELCHANGE
            if (id == .categories and notification == 1) { // LBN_SELCHANGE
                const row = SendDlgItemMessageW(hwnd, id, 0x0188, 0, 0); // LB_GETCURSEL
                if (row < 0) return 1;
                const action = SendDlgItemMessageW(hwnd, id, 0x0199, @intCast(row), 0); // LB_GETITEMDATA
                if (action < 0) return 1;
                return request(hwnd, @fromBackingInt(@as(usize, @intCast(action))));
            }
            if (notification == 0) { // BN_CLICKED
                if (id == .version) return request(hwnd, .version);
                inline for (items) |entry| {
                    if (entry.class == .button and entry.style & 0xf <= 1 and entry.id != .version) {
                        if (id == entry.id) return request(hwnd, @field(model.Action, @tagName(entry.key.?)));
                    }
                }
            }
        },
        else => {},
    }
    return 0;
}

const cb_getcursel = 0x0147;
const cb_setcursel = 0x014e;
const cb_showdropdown = 0x014f;
const cb_getdroppedstate = 0x0157;

pub const Adapter = struct {
    a: std.mem.Allocator,
    hwnd: usize,
    chooser: Chooser = .{},
    modal_depth: usize = 0,
    focus_before_modal: usize = 0,

    pub fn open(a: std.mem.Allocator) !Adapter {
        // A per-monitor-v2 dialog gets native font and control rescaling
        // when it moves. Restore the supervisor's context after creation.
        const previous = SetThreadDpiAwarenessContext(-4);
        defer if (previous != 0) {
            _ = SetThreadDpiAwarenessContext(previous);
        };
        const instance = GetModuleHandleW(null) orelse return error.ModuleHandleUnavailable;
        if (InitCommonControlsEx(&.{}) == 0) return error.SettingsDialogFailed;
        const hwnd = CreateDialogIndirectParamW(instance, &template, 0, dialogProc, 0);
        if (hwnd == 0) return error.SettingsDialogFailed;
        inline for (pages) |page| {
            inline for (comptime form.sections(page)) |section| {
                inline for (section.rows) |row| {
                    if (row.kind != .slider) continue;
                    const id = Id.track(@field(lang.Key, row.id));
                    const range = @as(isize, row.min) | (@as(isize, row.max) << 16);
                    _ = SendDlgItemMessageW(hwnd, id, 0x0406, 0, range); // TBM_SETRANGE
                    _ = SendDlgItemMessageW(hwnd, id, 0x0414, @max(1, (row.max - row.min) / 10), 0); // TBM_SETTICFREQ
                }
            }
        }
        return .{ .a = a, .hwnd = hwnd };
    }

    pub fn backend(_: *Adapter) model.Backend {
        return .win32;
    }

    pub fn raise(self: *Adapter) void {
        if (self.modal_depth != 0) return;
        const was_visible = ShowWindow(self.hwnd, if (IsIconic(self.hwnd) != 0) 9 else 5);
        _ = SetForegroundWindow(self.hwnd);
        if (was_visible == 0) self.focusCategories();
    }

    fn focusCategories(self: *Adapter) void {
        _ = SendMessageW(self.hwnd, 0x0028, GetDlgItem(self.hwnd, .categories), 1); // WM_NEXTDLGCTL
    }

    pub fn showPage(self: *Adapter, page: model.Page) void {
        const focus = GetFocus();
        for (pages, panels) |p, panel| {
            for (panel) |entry| {
                const control = GetDlgItem(self.hwnd, entry.id);
                if (p != page and control == focus) self.focusCategories();
                _ = ShowWindow(control, if (p == page) 5 else 0);
            }
        }
    }

    pub fn check(self: *Adapter, comptime key: lang.Key, value: bool) void {
        _ = SendDlgItemMessageW(self.hwnd, .caption(key), 0x00f1, @intFromBool(value), 0); // BM_SETCHECK
    }

    pub fn checked(self: *Adapter, comptime key: lang.Key) bool {
        return SendDlgItemMessageW(self.hwnd, .caption(key), 0x00f0, 0, 0) == 1; // BM_GETCHECK
    }

    pub fn setNumber(self: *Adapter, comptime key: lang.Key, value: u16) void {
        _ = SendDlgItemMessageW(self.hwnd, .track(key), 0x0405, 1, value); // TBM_SETPOS
        updateNumber(self.hwnd, key);
    }

    pub fn number(self: *Adapter, comptime key: lang.Key) u16 {
        return @intCast(SendDlgItemMessageW(self.hwnd, .track(key), 0x0400, 0, 0)); // TBM_GETPOS
    }

    pub fn suspendDialog(self: *Adapter) void {
        // A supervisor prompt can overlap the asynchronous language picker.
        self.modal_depth += 1;
        if (self.modal_depth != 1) return;
        const focus = GetFocus();
        self.focus_before_modal = if (IsChild(self.hwnd, focus) != 0) focus else 0;
        _ = SendDlgItemMessageW(self.hwnd, .selector, cb_showdropdown, 0, 0);
        _ = EnableWindow(self.hwnd, 0);
    }

    pub fn resumeDialog(self: *Adapter) void {
        self.modal_depth -= 1;
        if (self.modal_depth != 0) return;
        _ = EnableWindow(self.hwnd, 1);
        if (self.focus_before_modal != 0) {
            _ = SetForegroundWindow(self.hwnd);
            _ = SendMessageW(self.hwnd, 0x0028, self.focus_before_modal, 1); // WM_NEXTDLGCTL
            self.focus_before_modal = 0;
        }
    }

    pub fn chooseLanguage(self: *Adapter) !void {
        if (self.chooser.active()) return;
        self.suspendDialog();
        errdefer self.resumeDialog();
        try self.chooser.show(self.hwnd, .language);
    }

    pub fn takeImport(self: *Adapter, a: std.mem.Allocator) !?[]const u8 {
        if (!self.chooser.active()) return null;
        defer if (!self.chooser.active()) self.resumeDialog();
        const path = try self.chooser.take(a) orelse return null;
        defer a.free(path);
        return try std.unicode.utf16LeToUtf8Alloc(a, path);
    }

    pub fn deinit(self: *Adapter) void {
        self.chooser.deinit();
        _ = user.DestroyWindow(self.hwnd);
    }

    pub fn openUrl(self: *Adapter, url: [:0]const u8) !void {
        const target = try std.unicode.utf8ToUtf16LeAllocZ(self.a, url);
        defer self.a.free(target);
        if (ShellExecuteW(self.hwnd, wide("open"), target.ptr, null, null, 1) <= 32) return error.OpenUrlFailed;
    }

    pub fn copy(self: *Adapter, text: [:0]const u8) !void {
        // Convert straight into the movable block. Ownership transfers to
        // USER32 only when SetClipboardData succeeds.
        const capacity = user.lineCapacity(text);
        const block = GlobalAlloc(2, capacity * @sizeOf(u16)); // GMEM_MOVEABLE
        if (block == 0) return error.OutOfMemory;
        errdefer _ = GlobalFree(block);
        {
            const buffer = GlobalLock(block) orelse return error.ClipboardFailed;
            defer _ = GlobalUnlock(block);
            _ = try user.wideLines(buffer[0..capacity], text);
        }
        if (OpenClipboard(self.hwnd) == 0) return error.ClipboardFailed;
        defer _ = CloseClipboard();
        if (EmptyClipboard() == 0 or SetClipboardData(13, block) == 0) return error.ClipboardFailed; // CF_UNICODETEXT
    }

    fn shortcut(self: *Adapter, msg: user.Message) bool {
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
        // Don't let the dialog manager turn a version press into IDOK.
        if (enter and msg.hwnd == GetDlgItem(self.hwnd, .version)) {
            _ = request(self.hwnd, .version);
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
                if (next >= 0 and next < count and SendMessageW(selector, cb_setcursel, @intCast(next), 0) >= 0) {
                    _ = request(self.hwnd, .language_changed);
                }
            },
            else => return false,
        }
        return true;
    }

    pub fn poll(self: *Adapter) !model.Action {
        var msg: user.Message = undefined;
        // Bound each turn so sustained input cannot starve the supervisor.
        // IsDialogMessage handles Tab, default buttons and control mnemonics.
        for (0..128) |_| {
            if (user.getWindowLong(self.hwnd, dwlp_user) != 0) break;
            if (user.PeekMessageW(&msg, 0, 0, 0, user.pm_remove) == 0) break;
            if (msg.message == user.wm_quit) {
                user.PostQuitMessage(@bitCast(@as(u32, @truncate(msg.wparam))));
                return .cancel;
            }
            if (self.modal_depth != 0) {
                // A key queued just before suspension must not edit the draft.
                if (msg.message >= 0x0100 and msg.message <= 0x0109 and
                    (msg.hwnd == self.hwnd or IsChild(self.hwnd, msg.hwnd) != 0)) continue;
            } else if (self.shortcut(msg) or IsDialogMessageW(self.hwnd, &msg) != 0) continue;
            _ = TranslateMessage(&msg);
            _ = user.DispatchMessageW(&msg);
        }
        const action: model.Action = @fromBackingInt(user.getWindowLong(self.hwnd, dwlp_user));
        if (action != .idle) _ = request(self.hwnd, .idle);
        return action;
    }

    pub fn translate(self: *Adapter, labels: model.Labels) !void {
        var captions = try Labels.init(self.a, self.hwnd);
        defer captions.deinit();
        const title = try captions.make(labels.text(.settings_title), 320, false);
        if (SetWindowTextW(self.hwnd, title) == 0) return error.SettingsDialogFailed;
        inline for (items) |entry| {
            if (entry.class == .slider) continue;
            const text = switch (entry.id) {
                .version => model.version,
                .build => model.build,
                .backend => self.backend().name(),
                else => labels.text(entry.key orelse continue),
            };
            const button = entry.class == .button;
            // SS_LEFT wraps notes and slider captions into the second line.
            const width = if (button) entry.width - 16 else if (entry.height >= 20) entry.width * 2 else entry.width;
            const caption = try captions.make(text, width, button);
            if (SetWindowTextW(GetDlgItem(self.hwnd, entry.id), caption) == 0) return error.SettingsDialogFailed;
        }
    }

    pub fn categories(self: *Adapter, visible: []const model.Page, selected: model.Page, labels: model.Labels) !void {
        var captions = try Labels.init(self.a, self.hwnd);
        defer captions.deinit();
        _ = SendDlgItemMessageW(self.hwnd, .categories, 0x0184, 0, 0); // LB_RESETCONTENT
        for (visible) |page| {
            const text = try captions.make(labels.text(page.key()), 80, false);
            const row = SendDlgItemMessageW(self.hwnd, .categories, 0x0180, 0, @bitCast(@intFromPtr(text))); // LB_ADDSTRING
            if (row < 0) return error.SettingsDialogFailed;
            const index: usize = @intCast(row);
            if (SendDlgItemMessageW(self.hwnd, .categories, 0x019a, index, @intCast(@backingInt(page.action()))) < 0) return error.SettingsDialogFailed; // LB_SETITEMDATA
            if (page == selected and SendDlgItemMessageW(self.hwnd, .categories, 0x0186, index, 0) < 0) return error.SettingsDialogFailed; // LB_SETCURSEL
        }
    }

    pub fn languages(self: *Adapter, list: model.Languages, labels: model.Labels) !void {
        var captions = try Labels.init(self.a, self.hwnd);
        defer captions.deinit();
        _ = SendDlgItemMessageW(self.hwnd, .selector, 0x014b, 0, 0); // CB_RESETCONTENT
        for (0..list.len()) |index| {
            const text = try captions.make(list.name(index, labels), column - 20, false);
            if (SendDlgItemMessageW(self.hwnd, .selector, 0x0143, 0, @bitCast(@intFromPtr(text))) < 0) return error.SettingsDialogFailed; // CB_ADDSTRING
        }
        if (SendDlgItemMessageW(self.hwnd, .selector, cb_setcursel, list.selected, 0) < 0) return error.SettingsDialogFailed;
    }

    pub fn selectedLanguage(self: *Adapter) !usize {
        const index = SendDlgItemMessageW(self.hwnd, .selector, cb_getcursel, 0, 0);
        if (index < 0) return error.SettingsDialogFailed;
        return @intCast(index);
    }

    pub fn message(self: *Adapter, text: [:0]const u8) !void {
        try self.status(.message, text);
    }

    pub fn importStatus(self: *Adapter, text: [:0]const u8) !void {
        try self.status(.import_status, text);
    }

    fn status(self: *Adapter, id: Id, text: [:0]const u8) !void {
        var captions = try Labels.init(self.a, self.hwnd);
        defer captions.deinit();
        const value = try captions.make(text, if (id == .message) full * 2 else 277, false);
        if (SetWindowTextW(GetDlgItem(self.hwnd, id), value) == 0) return error.SettingsDialogFailed;
    }
};

const Labels = struct {
    a: std.mem.Allocator,
    hwnd: usize,
    dc: usize,
    previous_font: usize,
    unit: i32,
    scratch: std.ArrayList(u16) = .empty,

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
        if (text.len == 0) return wide("");
        // Controls copy their strings synchronously. Reuse storage for the
        // UTF-16 source and up to two output units per input unit plus …\0.
        try self.scratch.ensureTotalCapacity(self.a, 3 * text.len + 2);
        const buffer = self.scratch.unusedCapacitySlice();
        const n = try std.unicode.utf8ToUtf16Le(buffer, text);
        const pixels = @divTrunc(width * self.unit, 4);
        var fit: i32 = undefined;
        var size: [2]i32 = undefined;
        if (GetTextExtentExPointW(self.dc, buffer.ptr, @intCast(n), pixels, &fit, null, &size) == 0) return error.SettingsDialogFailed;
        // Reserve room for an ellipsis only when the full caption won't fit.
        if (size[0] > pixels) {
            const clipped = @divTrunc((width - 10) * self.unit, 4);
            if (GetTextExtentExPointW(self.dc, buffer.ptr, @intCast(n), clipped, &fit, null, &size) == 0) return error.SettingsDialogFailed;
        }
        return label(buffer[n..], buffer[0..n], @intCast(fit), button).ptr;
    }
};

const Rect = extern struct { left: i32 = 0, top: i32 = 0, right: i32 = 0, bottom: i32 = 0 };
const CommonControls = extern struct {
    size: u32 = @sizeOf(CommonControls),
    classes: u32 = 4, // ICC_BAR_CLASSES
};
const LogFont = extern struct {
    height: i32,
    width: i32,
    escapement: i32,
    orientation: i32,
    weight: i32,
    attributes: [8]u8,
    face: [32]u16,
};
extern "comctl32" fn InitCommonControlsEx(*const CommonControls) callconv(.winapi) i32;
extern "dwmapi" fn DwmSetWindowAttribute(usize, u32, *const i32, u32) callconv(.winapi) i32;
extern "user32" fn GetSysColor(i32) callconv(.winapi) u32;
extern "user32" fn GetPropW(usize, [*:0]const u16) callconv(.winapi) usize;
extern "user32" fn SetPropW(usize, [*:0]const u16, usize) callconv(.winapi) i32;
extern "user32" fn RemovePropW(usize, [*:0]const u16) callconv(.winapi) usize;
extern "user32" fn PostMessageW(usize, u32, usize, isize) callconv(.winapi) i32;
extern "user32" fn GetDlgCtrlID(usize) callconv(.winapi) Id;
extern "user32" fn SetDlgItemInt(usize, Id, u32, i32) callconv(.winapi) i32;
extern "gdi32" fn GetObjectW(usize, i32, *LogFont) callconv(.winapi) i32;
extern "gdi32" fn CreateFontIndirectW(*const LogFont) callconv(.winapi) usize;
extern "gdi32" fn DeleteObject(usize) callconv(.winapi) i32;
extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) ?std.os.windows.HANDLE;
extern "kernel32" fn GlobalAlloc(u32, usize) callconv(.winapi) usize;
extern "kernel32" fn GlobalLock(usize) callconv(.winapi) ?[*]u16;
extern "kernel32" fn GlobalUnlock(usize) callconv(.winapi) i32;
extern "kernel32" fn GlobalFree(usize) callconv(.winapi) usize;
extern "user32" fn OpenClipboard(usize) callconv(.winapi) i32;
extern "user32" fn CloseClipboard() callconv(.winapi) i32;
extern "user32" fn EmptyClipboard() callconv(.winapi) i32;
extern "user32" fn SetClipboardData(u32, usize) callconv(.winapi) usize;
extern "shell32" fn ShellExecuteW(usize, [*:0]const u16, [*:0]const u16, ?[*:0]const u16, ?[*:0]const u16, i32) callconv(.winapi) isize;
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
