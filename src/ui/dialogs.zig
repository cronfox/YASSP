const std = @import("std");
const builtin = @import("builtin");
const lang = @import("../i18n.zig");
const wx = @import("wx.zig");

pub fn alert(message: []const u8) void {
    if (builtin.is_test) return;
    const api = wx.get() catch return;
    const text = std.heap.c_allocator.dupeSentinel(u8, message, 0) catch return;
    defer std.heap.c_allocator.free(text);
    api.alert.?("YASSP", text.ptr);
}

fn termsLabels(decline: [:0]const u8, accept: [:0]const u8) !wx.c.YasspWxTerms {
    if (std.mem.eql(u8, decline, accept)) return error.DialogUnavailable;
    return .{
        .title = lang.text(.terms_title).ptr,
        .heading = lang.text(.terms_heading).ptr,
        .decline = decline.ptr,
        .accept = accept.ptr,
        .missing_title = lang.text(.missing_font_title).ptr,
        .missing = lang.text(.missing_font).ptr,
    };
}

fn decision(result: c_int) !bool {
    return switch (result) {
        1 => true,
        0 => false,
        -2 => if (builtin.os.tag == .windows) error.TermsFontUnavailable else error.DialogUnavailable,
        else => error.DialogUnavailable,
    };
}

/// The read-only details view verifies the entire request is visible and
/// makes Decline the default. Permission is for this one request only.
pub fn confirmWeb(text: []const u8) !bool {
    return confirmOnce("YASSP - HTTP (×1)", .ex_confirm_network, text);
}

pub fn confirmWebOrigin(a: std.mem.Allocator, origin: []const u8, text: []const u8) !bool {
    const details = try a.print("{s}\n\n{s}", .{ origin, text });
    return confirmAction("YASSP - HTTP / RSS", .web_trust_origin, .web_allow_origin, details);
}

pub fn confirmSntp(text: []const u8, correction: bool) !bool {
    const prompt: lang.Key = if (!correction) .sntp_query else if (builtin.os.tag == .windows) .sntp_correct_windows else .sntp_correct_linux;
    return confirmOnce("YASSP - SNTP (×1)", prompt, text);
}

pub fn confirmOnce(title: [:0]const u8, heading: lang.Key, text: []const u8) !bool {
    return confirmAction(title, heading, .accept, text);
}

fn confirmAction(title: [:0]const u8, heading: lang.Key, positive: lang.Key, text: []const u8) !bool {
    if (text.len == 0 or std.mem.findScalar(u8, text, 0) != null or !std.unicode.utf8ValidateSlice(text)) return error.DialogUnavailable;
    var labels = try termsLabels(lang.text(.decline), lang.text(positive));
    labels.title = title.ptr;
    labels.heading = lang.text(heading).ptr;
    const api = try wx.get();
    return decision(api.confirm.?(&labels, text.ptr, text.len));
}

pub fn installQuestion(heading: lang.Key, text: []const u8) !bool {
    var labels = try termsLabels(lang.text(.cancel), lang.text(if (heading == .install_review) .accept else .ok));
    labels.title = lang.text(.archive_title).ptr;
    labels.heading = lang.text(heading).ptr;
    const api = try wx.get();
    return decision(api.confirm.?(&labels, text.ptr, text.len));
}

pub fn confirmRecycleBin(a: std.mem.Allocator, name: []const u8, snapshot: @import("../desktop/recycle_bin.zig").Snapshot) !bool {
    if (builtin.is_test or builtin.os.tag != .windows or name.len == 0 or name.len > 4096 or
        !std.unicode.utf8ValidateSlice(name)) return error.DialogUnavailable;
    var labels = try termsLabels(lang.bundledText(.decline), lang.bundledText(.bin_continue));
    labels.title = "YASSP - Windows (×1)";
    labels.heading = lang.bundledText(.bin_confirm).ptr;
    const body = try a.print("{s}\n\nGhost: {f}\n× {d}  /  {d} B", .{ lang.bundledText(.bin_warning), std.zig.fmtString(name), snapshot.count, snapshot.bytes });
    const api = try wx.get();
    return decision(api.confirm.?(&labels, body.ptr, body.len));
}

pub fn confirmWallpaper(text: []const u8, drop: bool, reset: bool) !bool {
    var labels = try termsLabels(lang.text(.decline), lang.text(.wallpaper_apply));
    labels.title = lang.text(.wallpaper_title).ptr;
    labels.heading = lang.text(if (drop) .wallpaper_drop else if (reset) .wallpaper_reset else .wallpaper_set).ptr;
    const api = try wx.get();
    return decision(api.confirm.?(&labels, text.ptr, text.len));
}

pub fn confirm(a: std.mem.Allocator, text: []const u8) !bool {
    _ = a; // The modal call borrows the complete byte slice, not a C string.
    const labels = try termsLabels(lang.text(.decline), lang.text(.accept));
    const api = try wx.get();
    return decision(api.confirm.?(&labels, text.ptr, text.len));
}

/// Reuse the read-only, full-text native prompt with Cancel as the default.
pub fn confirmVanish(text: []const u8) !bool {
    var labels = try termsLabels(lang.text(.cancel), lang.text(.vanish_accept));
    labels.title = "YASSP";
    labels.heading = lang.text(.vanish_question).ptr;
    const api = try wx.get();
    return decision(api.confirm.?(&labels, text.ptr, text.len));
}

test "NAR consent fails closed without a display" {
    if (builtin.os.tag != .linux or std.c.getenv("DISPLAY") != null or std.c.getenv("WAYLAND_DISPLAY") != null)
        return error.SkipZigTest;
    try std.testing.expectError(error.DialogUnavailable, confirm(std.testing.allocator, "synthetic terms"));
}

test "NAR consent preserves literal localized actions that differ only at the end and rejects identical actions" {
    const start = "Mit den Bedingungen für die Installation dieses Pakets _A&B <1> bin ich ";
    const decline = start ++ "nicht einverstanden";
    const agree = start ++ "einverstanden";
    try std.testing.expectError(error.DialogUnavailable, termsLabels(agree, agree));
    const labels = try termsLabels(decline, agree);
    try std.testing.expectEqualStrings(decline, std.mem.span(labels.decline));
    try std.testing.expectEqualStrings(agree, std.mem.span(labels.accept));
}

test "NAR consent distinguishes decline from a dialog that could not display the complete agreement" {
    try std.testing.expect(!try decision(0));
    try std.testing.expectError(error.DialogUnavailable, decision(-1));
    try std.testing.expectError(if (builtin.os.tag == .windows) error.TermsFontUnavailable else error.DialogUnavailable, decision(-2));
}
