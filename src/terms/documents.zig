//! Supervisor-owned script documents. Select packages by descriptor name
//! only: a name such as Emily/Phase4 is opaque, never interpreted as a path.
const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const t = @import("../live_types.zig");
const Pack = t.Pack;
const library = @import("../library.zig");
const charset = @import("../charset.zig");
const catalog = @import("../explorer/catalog.zig");
const files = @import("../explorer/files.zig");
const manifest = @import("../nar/manifest.zig");
const Kind = @import("../nar/types.zig").Kind;
const help = @import("../settings/help.zig");
const lang = @import("../i18n.zig");
const wx = @import("../ui/wx.zig");

fn select(io: Io, a: Allocator, base: Bytes, ghost: Pack, kind: Kind, name: Bytes) !Pack {
    if (kind == .ghost and (name.len == 0 or std.mem.eql(u8, ghost.name, name))) return ghost;
    if (name.len == 0) return error.InvalidSelection;
    const packs = try library.discover(Pack, io, a, if (kind == .shell) ghost.path else base, kind, null);
    for (packs) |pack| if (std.mem.eql(u8, pack.name, name)) return pack;
    for (packs) |pack| if (std.ascii.eqlIgnoreCase(pack.name, name)) return pack;
    return error.FileNotFound;
}

const Readme = struct { title: Bytes, body: Bytes };

fn readme(io: Io, a: Allocator, base: Bytes, ghost: Pack, requested: Bytes, name: Bytes, fallback: charset.Fallback) !Readme {
    const kind = if (requested.len == 0 and name.len == 0) Kind.ghost else std.meta.stringToEnum(Kind, requested) orelse return error.InvalidSelection;
    switch (kind) {
        .ghost, .shell, .balloon, .headline, .plugin => {},
        else => return error.InvalidSelection,
    }
    return packageReadme(io, a, kind, try select(io, a, base, ghost, kind, name), fallback);
}

fn packageReadme(io: Io, a: Allocator, kind: Kind, pack: Pack, fallback: charset.Fallback) !Readme {
    const dir = try files.openAbsolute(io, pack.path, true);
    defer dir.close(io);
    const raw = if (kind == .ghost) try library.ghostDescriptor(io, a, dir) else try library.descriptor(io, a, dir);
    const balloon = @import("../balloon/descriptor.zig");
    const fields = if (kind == .balloon) try balloon.cleanText(a, try balloon.decode(a, raw)) else try charset.text(a, raw);
    return .{ .title = pack.name, .body = try catalog.scriptReadme(io, a, dir, kind, pack, fields, fallback) };
}

fn terms(io: Io, a: Allocator, root: Bytes) !Bytes {
    const dir = try files.openAbsolute(io, root, true);
    defer dir.close(io);
    const body = try manifest.readTermsFile(io, a, dir, "terms.txt") orelse return error.FileNotFound;
    if (std.mem.findScalar(u8, body, '\r') == null) return body;
    const normalized = try std.mem.replaceOwned(u8, a, body, "\r\n", "\n");
    std.mem.replaceScalar(u8, normalized, '\r', '\n');
    return normalized;
}

/// The selection still reopens and validates the agreement; never reuse
/// bytes from the popup after a package update.
pub fn hasTerms(io: Io, a: Allocator, root: Bytes) bool {
    const dir = files.openAbsolute(io, root, true) catch return false;
    defer dir.close(io);
    return (manifest.readTermsFile(io, a, dir, "terms.txt") catch return false) != null;
}

pub fn hasBalloonReadme(io: Io, a: Allocator, pack: Pack) bool {
    if (pack.path.len == 0) return false;
    const dir = files.openAbsolute(io, pack.path, true) catch return false;
    defer dir.close(io);
    const balloon = @import("../balloon/descriptor.zig");
    const raw = library.descriptor(io, a, dir) catch return false;
    const text = balloon.cleanText(a, balloon.decode(a, raw) catch return false) catch return false;
    return catalog.hasBalloonReadme(io, a, dir, pack, text) catch false;
}

fn termsEvent(result: c_int) ?t.Event {
    return .{ .confidential = true, .id = switch (result) {
        1 => "OnGhostTermsAccept",
        0 => "OnGhostTermsDecline",
        else => return null,
    } };
}

fn title(a: Allocator, key: lang.Key, name: Bytes) ![:0]const u8 {
    if (!std.unicode.utf8ValidateSlice(name) or !manifest.displayable(name, false)) return error.InvalidText;
    return a.printSentinel("{s} — {s}", .{ lang.text(key), name }, 0);
}

pub fn prompt(io: Io, a: Allocator, ghost: Pack, pulse: wx.Pulse) !?t.Event {
    const api = try wx.get();
    const body = terms(io, a, ghost.path) catch |err| {
        api.bell.?();
        if (err == error.FileNotFound) return null;
        return err;
    };
    const heading = try title(a, .ghost_terms_title, ghost.name);
    const decline = lang.text(.decline);
    const accept = lang.text(.ghost_terms_accept);
    if (std.mem.eql(u8, decline, accept)) return error.DialogUnavailable;
    const labels = wx.c.YasspWxTerms{
        .title = lang.text(.ghost_terms_title).ptr,
        .heading = heading.ptr,
        .accept = accept.ptr,
        .decline = decline.ptr,
        .missing_title = lang.text(.ghost_terms_title).ptr,
        .missing = lang.text(.missing_font).ptr,
    };
    return termsEvent(api.ghost_terms.?(&labels, body.ptr, body.len, pulse));
}

pub const Windows = struct {
    const Reader = struct { api: wx.Api, view: *wx.c.YasspWxReader };
    // Bound both the number of native windows and the retained text.
    readers: [8]Reader = undefined,
    count: usize = 0,
    readme_fallback: charset.Fallback = .automatic,

    pub fn deinit(self: *Windows) void {
        for (self.readers[0..self.count]) |r| r.api.reader_destroy.?(r.view);
        self.count = 0;
    }

    pub fn reap(self: *Windows) void {
        var i: usize = 0;
        while (i < self.count) {
            const r = self.readers[i];
            if (r.api.reader_visible.?(r.view) != 0) {
                i += 1;
                continue;
            }
            r.api.reader_destroy.?(r.view);
            self.count -= 1;
            self.readers[i] = self.readers[self.count];
        }
    }

    fn show(self: *Windows, caption: [:0]const u8, pages: []const wx.c.YasspWxDocument, selected: usize, online: bool) !void {
        const api = try wx.get();
        const view = api.reader.?(caption.ptr, pages.ptr, pages.len, selected, if (online) lang.text(.ssp_online).ptr else null, lang.text(.ex_close).ptr) orelse return error.DialogUnavailable;
        self.readers[self.count] = .{ .api = api, .view = view };
        self.count += 1;
    }

    pub fn openReadme(self: *Windows, io: Io, a: Allocator, base: Bytes, ghost: Pack, requested: Bytes, name: Bytes) !void {
        if (self.count == self.readers.len) return error.TooManyWindows;
        try self.showReadme(a, try readme(io, a, base, ghost, requested, name, self.readme_fallback));
    }

    /// Install and menu selections already identify a specific package.
    /// A same-named Balloon in another group must not replace it.
    pub fn openBalloonReadme(self: *Windows, io: Io, a: Allocator, pack: Pack) !void {
        if (self.count == self.readers.len) return error.TooManyWindows;
        try self.showReadme(a, try packageReadme(io, a, .balloon, pack, self.readme_fallback));
    }

    pub fn installedBalloons(self: *Windows, io: Io, a: Allocator, result: @import("../nar/types.zig").Result) void {
        for (result.items) |item| {
            if (item.kind != .balloon or item.replaced) continue;
            self.openBalloonReadme(io, a, .{ .name = item.name, .path = item.path }) catch |err| switch (err) {
                error.FileNotFound => continue,
                error.TooManyWindows, error.DialogUnavailable => return,
                else => std.log.warn("Balloon README: {t}", .{err}),
            };
        }
    }

    fn showReadme(self: *Windows, a: Allocator, doc: Readme) !void {
        const caption = try title(a, .ex_readme, doc.title);
        try self.show(caption, &.{.{ .title = caption.ptr, .body = (try a.dupeSentinel(u8, doc.body, 0)).ptr, .url = null }}, 0, false);
    }

    pub fn openHelp(self: *Windows, a: Allocator, id: Bytes) !void {
        if (self.count == self.readers.len) return error.TooManyWindows;
        const topics = std.enums.values(help.Topic);
        var pages: [topics.len + 1]wx.c.YasspWxDocument = undefined;
        const caption = try a.printSentinel("SSP — {s}", .{lang.text(.help)}, 0);
        const requested = std.meta.stringToEnum(help.Topic, id);
        var selected: usize = 0;
        var index: std.ArrayList(u8) = .empty;
        try index.appendSlice(a, lang.text(.ssp_heading));
        for (topics, 1..) |topic, i| {
            if (topic == requested) selected = i;
            const name = lang.text(topic.title());
            try index.print(a, "\n\n{s}   ·   {s}", .{ name, @tagName(topic) });
            pages[i] = .{ .title = name.ptr, .body = (try topic.guide(a)).ptr, .url = topic.url().ptr };
        }
        pages[0] = .{ .title = caption.ptr, .body = (try index.toOwnedSliceSentinel(a, 0)).ptr, .url = help.urlFor("").ptr };
        try self.show(caption, &pages, selected, true);
    }
};

test "script README resolves a running Ghost outside the profile and grouped packages by descriptor name" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const ghost = Pack{ .name = "A", .path = try std.fs.path.join(a, &.{ root, "live" }) };
    try tmp.dir.createDirPath(io, "live/ghost/master");
    try tmp.dir.createDirPath(io, "live/Docs");
    try tmp.dir.writeFile(io, .{ .sub_path = "live/ghost/master/descript.txt", .data = "name,A\nreadme,docs\\info.txt\nreadme.charset,GBK" });
    try tmp.dir.writeFile(io, .{ .sub_path = "live/Docs/INFO.txt", .data = "\xd6\xd0" });
    try tmp.dir.writeFile(io, .{ .sub_path = "live/readme.txt", .data = "wrong" });
    try testing.expectEqualStrings("中", (try readme(io, a, root, ghost, "", "", .automatic)).body);
    const cases = [_]struct { Bytes, Bytes, Bytes }{
        .{ "ghost", "groups/g/ghost/B", "Emily/Phase4" }, .{ "shell", "live/shell/B", "B" },
        .{ "balloon", "balloon/B", "B" },                 .{ "headline", "headline/B", "B" },
        .{ "plugin", "plugin/B", "B" },
    };
    for (cases) |case| {
        const kind, const folder, const name = case;
        const dir = if (std.mem.eql(u8, kind, "ghost")) try std.fmt.allocPrint(a, "{s}/ghost/master", .{folder}) else folder;
        try tmp.dir.createDirPath(io, dir);
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/descript.txt", .{dir}), .data = try std.fmt.allocPrint(a, "name,{s}", .{name}) });
        try tmp.dir.writeFile(io, .{ .sub_path = try std.fmt.allocPrint(a, "{s}/README.TXT", .{folder}), .data = kind });
        try testing.expectEqualStrings(kind, (try readme(io, a, root, ghost, kind, name, .automatic)).body);
    }
    try testing.expectError(error.FileNotFound, readme(io, a, root, ghost, "ghost", ghost.path, .automatic));
    try testing.expectError(error.InvalidSelection, readme(io, a, root, ghost, "language", "B", .automatic));
}

test "script Balloon README cleans descriptor escapes and selects safe fallbacks in Explorer order" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const ghost = Pack{ .name = "A", .path = root };
    try tmp.dir.createDirPath(io, "balloon/B");
    const desc = "balloon/B/descript.txt";
    try tmp.dir.writeFile(io, .{ .sub_path = desc, .data = "name,B\nreadme,\\%notes.txt\nreadme.charset,GBK" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/B/%notes.txt", .data = "\xd6\xd0" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/B/readme.txt", .data = "Plain" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/B/readme.md", .data = "Markdown" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/B/README.RTF", .data = "{\\rtf1\\ansicpg932 \\'82\\'a0}" });
    try testing.expectEqualStrings("中", (try readme(io, a, root, ghost, "balloon", "B", .automatic)).body);
    try tmp.dir.writeFile(io, .{ .sub_path = desc, .data = "name,B\nreadme,missing" });
    try testing.expectEqualStrings("Markdown", (try readme(io, a, root, ghost, "balloon", "B", .automatic)).body);
    try tmp.dir.deleteFile(io, "balloon/B/readme.md");
    try tmp.dir.writeFile(io, .{ .sub_path = desc, .data = "name,B" });
    try testing.expectEqualStrings("あ", (try readme(io, a, root, ghost, "balloon", "B", .automatic)).body);
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/secret.rtf", .data = "{\\rtf1 private}" });
    try tmp.dir.writeFile(io, .{ .sub_path = desc, .data = "name,B\nreadme,../secret.rtf" });
    try tmp.dir.deleteFile(io, "balloon/B/README.RTF");
    if (@import("builtin").os.tag == .linux)
        try tmp.dir.symLink(io, "../secret.rtf", "balloon/B/README.RTF", .{});
    try testing.expectEqualStrings("Plain", (try readme(io, a, root, ghost, "balloon", "B", .automatic)).body);
    try tmp.dir.deleteFile(io, "balloon/B/readme.txt");
    var windows: Windows = .{};
    defer windows.deinit();
    try testing.expectError(error.FileNotFound, windows.openBalloonReadme(io, a, .{ .name = "B", .path = try tmp.dir.realPathFileAlloc(io, "balloon/B", a) }));
}

test "Balloon README uses the installed directory rather than a namesake and honors the reader fallback" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "balloon/B");
    try tmp.dir.createDirPath(io, "groups/Shelf/balloon/B");
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/B/descript.txt", .data = "name,B" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/B/readme.md", .data = "wrong" });
    try tmp.dir.writeFile(io, .{ .sub_path = "groups/Shelf/balloon/B/descript.txt", .data = "name,B" });
    try tmp.dir.writeFile(io, .{ .sub_path = "groups/Shelf/balloon/B/readme.txt", .data = "\xd6\xd0" });
    const installed = Pack{ .name = "B", .path = try tmp.dir.realPathFileAlloc(io, "groups/Shelf/balloon/B", a) };
    try testing.expectEqualStrings("中", (try packageReadme(io, a, .balloon, installed, .gbk)).body);
}

test "script viewer prefers the SSP text default unless the descriptor selects Markdown" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "ghost/master");
    const ghost = Pack{ .name = "A", .path = try tmp.dir.realPathFileAlloc(io, ".", a) };
    try tmp.dir.writeFile(io, .{ .sub_path = "readme.txt", .data = "default" });
    try tmp.dir.writeFile(io, .{ .sub_path = "readme.md", .data = "markdown" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/descript.txt", .data = "name,A" });
    try testing.expectEqualStrings("default", (try readme(io, a, "", ghost, "", "", .automatic)).body);
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/descript.txt", .data = "name,A\nreadme,readme.md" });
    try testing.expectEqualStrings("markdown", (try readme(io, a, "", ghost, "", "", .automatic)).body);
}

test "unavailable desktop cannot leave a reader alive or return a Ghost decision" {
    if (@import("builtin").os.tag != .linux or std.c.getenv("DISPLAY") != null or std.c.getenv("WAYLAND_DISPLAY") != null)
        return error.SkipZigTest;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var windows: Windows = .{};
    defer windows.deinit();
    try testing.expectError(error.DialogUnavailable, windows.openHelp(a, "talk"));
    windows.reap();
    try testing.expectEqual(0, windows.count);
    try testing.expectError(error.DialogUnavailable, prompt(testing.io, a, .{ .name = "A", .path = "" }, .{ .context = null, .stop = null }));
}

test "script documents reject linked and escaped files and only accept root terms.txt" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try tmp.dir.createDirPath(io, "pack/ghost/master");
    const ghost = Pack{ .name = "A", .path = try tmp.dir.realPathFileAlloc(io, "pack", a) };
    try tmp.dir.writeFile(io, .{ .sub_path = "hidden.txt", .data = "private" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/ghost/master/descript.txt", .data = "name,A\nreadme,../hidden.txt" });
    try testing.expectError(error.FileNotFound, readme(io, a, "", ghost, "", "", .automatic));
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/terms.md", .data = "not applicable" });
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/ghost/master/terms.txt", .data = "not applicable" });
    try testing.expectError(error.FileNotFound, terms(io, a, ghost.path));
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/Terms.TXT", .data = "charset,CP932\r\n\x82\xa0\r\ntwo\r" });
    try testing.expectEqualStrings("あ\ntwo\n", try terms(io, a, ghost.path));
    try tmp.dir.writeFile(io, .{ .sub_path = "pack/Terms.TXT", .data = "one\x00two" });
    try testing.expectError(error.InvalidPackage, terms(io, a, ghost.path));
    if (@import("builtin").os.tag == .linux) {
        try tmp.dir.deleteFile(io, "pack/Terms.TXT");
        try tmp.dir.symLink(io, "../hidden.txt", "pack/terms.txt", .{});
        try tmp.dir.symLink(io, "../hidden.txt", "pack/readme.txt", .{});
        try testing.expectError(error.UnsafePath, terms(io, a, ghost.path));
        try testing.expectError(error.FileNotFound, readme(io, a, "", ghost, "", "", .automatic));
    }
}

test "Ghost terms only send a private event for an explicit choice, never cancellation or failure" {
    const yes = termsEvent(1).?;
    try testing.expectEqualStrings("OnGhostTermsAccept", yes.id);
    const no = termsEvent(0).?;
    try testing.expectEqualStrings("OnGhostTermsDecline", no.id);
    try testing.expect(yes.confidential and no.confidential and !yes.notify and !no.notify);
    for ([_]c_int{ 2, -1, -2 }) |result| try testing.expect(termsEvent(result) == null);
}
