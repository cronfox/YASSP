//! Native modal agreement for an interactive Windows installation.
const std = @import("std");
const lang = @import("i18n.zig");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Handle = std.os.windows.HANDLE;
const DC = std.os.windows.HDC;
const Wide = [*:0]const u16;

const cancel = 2; // IDCANCEL: also delivered for Escape
const terms = 100;
const accept = 101; // Deliberately not IDOK.

// Standard DLGITEMTEMPLATE with an empty title until WM_INITDIALOG.
// The u32 fields align each following control to a DWORD.
const Control = extern struct {
    style: u32 = 0x50010000, // WS_CHILD | WS_VISIBLE | WS_TABSTOP
    extended_style: u32 = 0,
    x: i16,
    y: i16,
    width: i16,
    height: i16,
    id: u16,
    ordinal: u16 = 0xffff,
    class: u16 = 0x80, // BUTTON
    title: u16 = 0,
    extra: u16 = 0,
};

// DLGTEMPLATE in dialog units. The first tab stop and default button are
// both Cancel; Windows handles focus, tab navigation and the modal loop.
const font = wide("Segoe UI");
const Template = extern struct {
    style: u32 = 0x80c808c0, // WS_POPUP | WS_CAPTION | WS_SYSMENU | DS_CENTER | DS_MODALFRAME | DS_SETFONT
    extended_style: u32 = 0,
    count: u16 = 3,
    x: i16 = 0,
    y: i16 = 0,
    width: i16 = 320,
    height: i16 = 220,
    menu: u16 = 0,
    class: u16 = 0,
    caption: u16 = 0,
    points: u16 = 9,
    face: @TypeOf(font.*) = font.*,
    decline: Control = .{
        .style = 0x50010001, // BS_DEFPUSHBUTTON
        .x = 163,
        .y = 194,
        .width = 149,
        .height = 18,
        .id = cancel,
    },
    text: Control = .{
        // WS_BORDER | WS_VSCROLL | ES_MULTILINE | ES_AUTOVSCROLL | ES_READONLY
        .style = 0x50a10844,
        .x = 8,
        .y = 8,
        .width = 304,
        .height = 178,
        .id = terms,
        .class = 0x81, // EDIT
    },
    agree: Control = .{
        .x = 8,
        .y = 194,
        .width = 149,
        .height = 18,
        .id = accept,
    },
};

const Dialog = struct {
    content: [:0]const u16,
    typeface: Handle,
    caption: [:0]const u16,
    decline: []const u16,
    agree: []const u16,
};

pub fn confirm(a: std.mem.Allocator, text: []const u8) !bool {
    // UTF-8 byte length bounds UTF-16 code units, plus one CR for each LF.
    const buf = try a.alloc(u16, text.len + std.mem.countScalar(u8, text, '\n') + 1);
    defer a.free(buf);
    const content = try editText(buf, text);
    const caption = try std.unicode.utf8ToUtf16LeAllocZ(a, lang.text(.terms_title));
    defer a.free(caption);
    const decline = try std.unicode.utf8ToUtf16LeAllocZ(a, lang.text(.decline));
    defer a.free(decline);
    const agree = try std.unicode.utf8ToUtf16LeAllocZ(a, lang.text(.accept));
    defer a.free(agree);
    const state = Dialog{
        .content = content,
        .typeface = try termsFont(a, content, decline, agree),
        .caption = caption,
        .decline = decline,
        .agree = agree,
    };
    defer _ = DeleteObject(state.typeface);
    const instance = GetModuleHandleW(null) orelse return error.ModuleHandleUnavailable;
    const template = Template{};
    return switch (DialogBoxIndirectParamW(instance, &template, 0, procedure, @intFromPtr(&state))) {
        accept => true,
        cancel => false,
        else => error.TermsDialogFailed,
    };
}

fn editText(buf: []u16, text: []const u8) ![:0]u16 {
    var lines = std.mem.splitScalar(u8, text, '\n');
    var n: usize = 0;
    while (lines.next()) |line| {
        n += try std.unicode.utf8ToUtf16Le(buf[n..], line);
        if (lines.index != null) {
            buf[n..][0..2].* = .{ '\r', '\n' };
            n += 2;
        }
    }
    buf[n] = 0;
    return buf[0..n :0];
}

// A successful SetWindowTextW says nothing about missing-glyph boxes. Test
// the realized GDI font, not its requested name: Windows can substitute it.
fn termsFont(a: std.mem.Allocator, text: []const u16, decline: []const u16, agree: []const u16) !Handle {
    @setEvalBranchQuota(5000); // UTF-16 literals for the font families
    const dc = CreateCompatibleDC(null) orelse return error.DeviceContextFailed;
    defer _ = DeleteDC(dc);
    const height = -@divTrunc(10 * GetDeviceCaps(dc, 90) + 36, 72); // 10 pt, LOGPIXELSY
    const families = [_]Wide{
        font,                      wide("Microsoft YaHei UI"), wide("Microsoft YaHei"),
        wide("Noto Sans CJK SC"),  wide("Noto Sans CJK JP"),   wide("Noto Sans CJK TC"),
        wide("Yu Gothic UI"),      wide("Meiryo"),             wide("Microsoft JhengHei"),
        wide("SimSun"),            wide("MS Gothic"),          wide("Malgun Gothic"),
        wide("WenQuanYi Zen Hei"), wide("Source Han Sans SC"), wide("Arial Unicode MS"),
    };
    for (families) |family| {
        // DEFAULT_CHARSET, OUT_TT_ONLY_PRECIS
        const candidate = CreateFontW(height, 0, 0, 0, 400, 0, 0, 0, 1, 7, 0, 0, 0, family) orelse continue;
        if (SelectObject(dc, candidate)) |previous| {
            const complete = covers(dc, decline) and covers(dc, agree) and covers(dc, text);
            _ = SelectObject(dc, previous);
            if (complete) return candidate;
        }
        _ = DeleteObject(candidate);
    }
    const why = try std.unicode.utf8ToUtf16LeAllocZ(a, lang.text(.missing_font));
    defer a.free(why);
    const title = try std.unicode.utf8ToUtf16LeAllocZ(a, lang.text(.missing_font_title));
    defer a.free(title);
    _ = MessageBoxW(0, why, title, 0x10);
    return error.TermsFontUnavailable;
}

fn covers(dc: DC, text: []const u16) bool {
    var glyphs: [1024]u16 = undefined;
    var remaining = text;
    while (remaining.len != 0) {
        const n = @min(remaining.len, glyphs.len);
        // GGI_MARK_NONEXISTING_GLYPHS: don't silently use the default glyph.
        if (GetGlyphIndicesW(dc, remaining.ptr, @intCast(n), &glyphs, 1) != n) return false;
        if (!glyphsPresent(remaining[0..n], glyphs[0..n])) return false;
        remaining = remaining[n..];
    }
    return true;
}

fn glyphsPresent(text: []const u16, glyphs: []const u16) bool {
    for (text, glyphs) |ch, glyph| {
        if (ch == '\r' or ch == '\n' or ch == '\t') continue;
        if (glyph == 0xffff or glyph == 0) return false;
    }
    return true;
}

const max_button_units = 128;
const ButtonBuffer = [max_button_units * 2 + 1]u16;

// A final suffix can reverse the meaning. Never elide consent text.
// Escape literal '&' only after measuring what the user will see.
fn buttonCaption(buf: *ButtonBuffer, text: []const u16, fit: usize) ?[:0]const u16 {
    if (text.len > fit or text.len > max_button_units) return null;
    var n: usize = 0;
    for (text) |ch| {
        buf[n] = ch;
        n += 1;
        if (ch == '&') {
            buf[n] = '&';
            n += 1;
        }
    }
    buf[n] = 0;
    return buf[0..n :0];
}

fn setButton(control: usize, dc: DC, text: []const u16) bool {
    var rect: [4]i32 = undefined;
    if (GetClientRect(control, &rect) == 0) return false;
    var fit: i32 = undefined;
    var size: [2]i32 = undefined;
    // Leave room for the native border, focus rectangle and padding.
    if (GetTextExtentExPointW(dc, text.ptr, @intCast(text.len), rect[2] - 24, &fit, null, &size) == 0 or fit <= 0) return false;
    var buf: ButtonBuffer = undefined;
    const label = buttonCaption(&buf, text, @intCast(fit)) orelse return false;
    return SetWindowTextW(control, label.ptr) != 0 and GetWindowTextLengthW(control) == label.len;
}

fn procedure(dialog: usize, msg: u32, wp: usize, lp: isize) callconv(.winapi) isize {
    switch (msg) {
        0x0110 => { // WM_INITDIALOG
            const state: *const Dialog = @ptrFromInt(@as(usize, @bitCast(lp)));
            const content = state.content;
            const edit = GetDlgItem(dialog, terms);
            const decline = GetDlgItem(dialog, cancel);
            const agree = GetDlgItem(dialog, accept);
            const face = @intFromPtr(state.typeface);
            for ([_]usize{ edit, decline, agree }) |control| {
                if (control == 0) return EndDialog(dialog, -1);
                _ = SendMessageW(control, 0x0030, face, 0); // WM_SETFONT
                if (SendMessageW(control, 0x0031, 0, 0) != face) return EndDialog(dialog, -1); // WM_GETFONT
            }
            const dc = CreateCompatibleDC(null) orelse return EndDialog(dialog, -1);
            defer _ = DeleteDC(dc);
            const previous = SelectObject(dc, state.typeface) orelse return EndDialog(dialog, -1);
            defer _ = SelectObject(dc, previous);
            if (SetWindowTextW(dialog, state.caption.ptr) == 0) return EndDialog(dialog, -1);
            if (std.mem.eql(u16, state.decline, state.agree) or
                !setButton(decline, dc, state.decline) or !setButton(agree, dc, state.agree))
            {
                // Replace both as a pair; never mix one translation with a
                // fallback that could coincide with the opposite choice.
                const no = wide("Decline");
                const yes = wide("Accept");
                if (!covers(dc, no) or !covers(dc, yes) or !setButton(decline, dc, no) or !setButton(agree, dc, yes))
                    return EndDialog(dialog, -1);
            }
            _ = SendMessageW(edit, 0x00c5, content.len, 0); // EM_SETLIMITTEXT
            if (SetWindowTextW(edit, content.ptr) == 0 or GetWindowTextLengthW(edit) != content.len)
                return EndDialog(dialog, -1);
            return 1;
        },
        0x0111 => switch (wp) { // WM_COMMAND; BN_CLICKED has a zero high word.
            cancel => return EndDialog(dialog, cancel),
            accept => if (lp != 0 and @as(usize, @bitCast(lp)) == GetDlgItem(dialog, accept))
                return EndDialog(dialog, accept),
            (0x0500 << 16) | terms, (0x0501 << 16) | terms => return EndDialog(dialog, -1), // EN_ERRSPACE / EN_MAXTEXT
            else => {},
        },
        0x0010 => return EndDialog(dialog, cancel), // WM_CLOSE
        else => {},
    }
    return 0;
}

const Proc = *const fn (usize, u32, usize, isize) callconv(.winapi) isize;
extern "kernel32" fn GetModuleHandleW(?[*:0]const u16) callconv(.winapi) ?Handle;
extern "user32" fn DialogBoxIndirectParamW(Handle, *const Template, usize, Proc, usize) callconv(.winapi) isize;
extern "user32" fn GetDlgItem(usize, i32) callconv(.winapi) usize;
extern "user32" fn GetClientRect(usize, *[4]i32) callconv(.winapi) i32;
extern "user32" fn SendMessageW(usize, u32, usize, isize) callconv(.winapi) isize;
extern "user32" fn SetWindowTextW(usize, [*:0]const u16) callconv(.winapi) i32;
extern "user32" fn GetWindowTextLengthW(usize) callconv(.winapi) i32;
extern "user32" fn EndDialog(usize, isize) callconv(.winapi) i32;

extern "user32" fn MessageBoxW(usize, Wide, Wide, u32) callconv(.winapi) i32;
extern "gdi32" fn CreateCompatibleDC(?DC) callconv(.winapi) ?DC;
extern "gdi32" fn GetDeviceCaps(DC, i32) callconv(.winapi) i32;
extern "gdi32" fn GetTextExtentExPointW(DC, [*]const u16, i32, i32, *i32, ?[*]i32, *[2]i32) callconv(.winapi) i32;
extern "gdi32" fn CreateFontW(i32, i32, i32, i32, i32, u32, u32, u32, u32, u32, u32, u32, u32, Wide) callconv(.winapi) ?Handle;
extern "gdi32" fn SelectObject(DC, Handle) callconv(.winapi) ?Handle;
extern "gdi32" fn GetGlyphIndicesW(DC, [*]const u16, i32, [*]u16, u32) callconv(.winapi) u32;
extern "gdi32" fn DeleteObject(Handle) callconv(.winapi) i32;
extern "gdi32" fn DeleteDC(DC) callconv(.winapi) i32;

test "missing printable glyphs block consent even when the edit accepted every code unit" {
    comptime {
        const text = wide("A\r\n\t条");
        if (!glyphsPresent(text, &.{ 31, 0xffff, 0, 0xffff, 48 })) @compileError("line breaks and tabs are layout");
        if (glyphsPresent(text, &.{ 31, 0, 0, 0, 0xffff })) @compileError("missing CJK glyph");
        if (glyphsPresent(text, &.{ 0, 0, 0, 0, 48 })) @compileError("missing Latin glyph");
    }
}

test "Windows terms allocation failure cannot reach the dialog or grant consent" {
    if (@import("builtin").os.tag == .windows)
        try std.testing.expectError(error.OutOfMemory, confirm(std.testing.failing_allocator, "条款"));
}

test "Windows terms buttons require complete captions, even if only the final characters differ" {
    var buf: ButtonBuffer = undefined;
    try std.testing.expectEqualSlices(u16, wide("拒绝 && {s}"), buttonCaption(&buf, wide("拒绝 & {s}"), 8).?);
    try std.testing.expect(buttonCaption(&buf, wide("Нет𠀀 &&"), 4) == null);
    try std.testing.expect(buttonCaption(&buf, wide("利用規約に同意する"), 7) == null);
    try std.testing.expect(buttonCaption(&buf, wide("利用規約に同意しない"), 7) == null);
}

test "Windows terms retain blank lines, tabs and supplementary characters in the multiline edit" {
    comptime {
        var buf: [32]u16 = undefined;
        const actual = editText(&buf, "约款\n\n文\t𠀀\n") catch unreachable;
        if (!std.mem.eql(u16, actual, wide("约款\r\n\r\n文\t𠀀\r\n"))) @compileError("incorrect Windows terms text");
    }
}
