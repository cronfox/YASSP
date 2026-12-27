const std = @import("std");
const builtin = @import("builtin");
const lang = @import("../i18n.zig");
const wx = @import("wx.zig");

pub const Kind = enum { language, archive };

/// The caller owns the returned path or SOH-separated archive list.
pub fn choose(a: std.mem.Allocator, kind: Kind, owner: usize, pulse: wx.Pulse) !?[]u8 {
    const api = try wx.get();
    const archive = kind == .archive;
    var selection: Selection = .{ .allocator = a, .kind = kind };
    defer selection.paths.deinit(a);
    const result = api.files.?(
        owner,
        @intFromBool(archive),
        lang.text(if (archive) .archive_title else .import_title),
        lang.text(if (archive) .archive_filter else .import_filter),
        pulse,
        &selection,
        Selection.receive,
    );
    return selection.finish(result);
}

const Selection = struct {
    allocator: std.mem.Allocator,
    kind: Kind,
    paths: std.ArrayList(u8) = .empty,
    out_of_memory: bool = false,

    fn receive(context: ?*anyopaque, data: [*c]const u8, length: usize) callconv(.c) c_int {
        const self: *Selection = @ptrCast(@alignCast(context.?));
        self.add(data[0..length], builtin.os.tag == .windows) catch {
            self.out_of_memory = true;
            return 0;
        };
        return 1;
    }

    // Typed names can bypass native filters. Check each path before adding
    // delimiters, so a bad file cannot corrupt the rest of a multiple drop.
    fn add(self: *Selection, path: []const u8, comptime windows: bool) !void {
        if (!std.unicode.utf8ValidateSlice(path) or std.mem.findAny(u8, path, "\x00\x01\r\n") != null) return;
        if (windows) {
            const parsed = std.fs.path.parsePathWindows(u8, path);
            switch (parsed.kind) {
                .drive_absolute => if (std.mem.findScalar(u8, path[2..], ':') != null) return,
                .unc_absolute => if (self.kind != .archive or parsed.root.len == path.len or
                    path[2] == '\\' or path[2] == '/' or std.mem.findScalar(u8, path, ':') != null) return,
                else => return,
            }
        } else if (!std.fs.path.isAbsolutePosix(path)) return;

        switch (self.kind) {
            .language => if (self.paths.items.len != 0 or !std.ascii.endsWithIgnoreCase(path, ".lang")) return,
            .archive => if (!std.ascii.endsWithIgnoreCase(path, ".nar") and !std.ascii.endsWithIgnoreCase(path, ".zip")) return,
        }
        const separate = self.paths.items.len != 0;
        try self.paths.ensureUnusedCapacity(self.allocator, path.len + @as(usize, @intFromBool(separate)));
        if (separate) self.paths.appendAssumeCapacity(1);
        self.paths.appendSliceAssumeCapacity(path);
    }

    fn finish(self: *Selection, result: c_int) !?[]u8 {
        if (self.out_of_memory) return error.OutOfMemory;
        if (result == 0) return null;
        if (result != 1) return error.FileDialogFailed;
        if (self.paths.items.len == 0) return error.InvalidSelection;
        return try self.paths.toOwnedSlice(self.allocator);
    }
};

test "archive selection owns UTF-8 paths and cannot inject a second drop" {
    const a = std.testing.allocator;
    var selection: Selection = .{ .allocator = a, .kind = .archive };
    defer selection.paths.deinit(a);
    var first = "/あ.NaR".*;
    try selection.add(&first, false);
    first[1] = 'x';
    for ([_][]const u8{
        "/x\x01wrong.zip", "/bad\rID.nar", "/bad\nID.nar",            "/bad\x00.zip", "/\xff.zip",
        "/bad.txt",        "dir/a.zip",    "file:///tmp/package.nar", "/b.ZIP",
    }) |path| try selection.add(path, false);
    const paths = (try selection.finish(1)).?;
    defer a.free(paths);
    try std.testing.expectEqualStrings("/あ.NaR\x01/b.ZIP", paths);
}

test "installer dialog cancellation and typed non-archives do not become file drops" {
    const a = std.testing.allocator;
    var selection: Selection = .{ .allocator = a, .kind = .archive };
    defer selection.paths.deinit(a);
    try std.testing.expect(try selection.finish(0) == null);
    for ([_][]const u8{
        "C:\\pack.nar.txt",  "C:pack.nar",               "\\pack.nar",              "\\\\server\\share.zip",
        "C:\\a\x01next.zip", "C:\\bad\r\nID: Other.nar", "C:\\bad\xed\xa0\x80.zip",
    }) |path| try selection.add(path, true);
    try std.testing.expectError(error.InvalidSelection, selection.finish(1));
}

test "installer accepts mixed case archives, preserving Unicode and UNC paths" {
    const a = std.testing.allocator;
    var selection: Selection = .{ .allocator = a, .kind = .archive };
    defer selection.paths.deinit(a);
    try selection.add("C:\\私のフォルダ\\さくら.NaR", true);
    try selection.add("\\\\server\\share\\My Ghost.ZIP", true);
    const paths = (try selection.finish(1)).?;
    defer a.free(paths);
    try std.testing.expectEqualStrings("C:\\私のフォルダ\\さくら.NaR\x01\\\\server\\share\\My Ghost.ZIP", paths);
}

test "language import accepts only one absolute local language file" {
    const a = std.testing.allocator;
    var selection: Selection = .{ .allocator = a, .kind = .language };
    defer selection.paths.deinit(a);
    for ([_][]const u8{
        "\\\\server\\share\\fr.lang", "C:\\fr.lang:alt.lang", "C:\\fr.lang.txt", "C:\\fr.nar", "C:\\fr.LaNg", "C:\\it.lang",
    }) |path| try selection.add(path, true);
    const path = (try selection.finish(1)).?;
    defer a.free(path);
    try std.testing.expectEqualStrings("C:\\fr.LaNg", path);
}
