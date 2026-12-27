//! Descriptor-only Explorer inventory. Results live in the caller's arena.
const std = @import("std");
const library = @import("../library.zig");
const n = @import("../nar/types.zig");
const Pack = @import("../live_types.zig").Pack;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = n.Bytes;
const path = std.fs.path;
const testing = std.testing;
const windows = std.os.windows;

extern "kernel32" fn GetFileTime(windows.HANDLE, *windows.FILETIME, ?*windows.FILETIME, ?*windows.FILETIME) callconv(.winapi) i32;

// Installation is the creation of the currently installed package directory.
// A filesystem without birth times can only report its status-change time.
fn directoryInfo(io: Io, dir: Io.Dir, pack: Pack, group: Bytes) !Entry {
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var st: linux.Statx = undefined;
        const mask = linux.STATX{ .INO = true, .BTIME = true, .CTIME = true, .MTIME = true };
        if (linux.statx(dir.handle, "", linux.AT.EMPTY_PATH, mask, &st) == 0 and
            st.mask.INO and st.mask.MTIME and (st.mask.BTIME or st.mask.CTIME))
        {
            return .{
                .pack = pack,
                .group = group,
                .inode = st.ino,
                .installed = if (st.mask.BTIME) st.btime.sec else st.ctime.sec,
                .installed_ns = if (st.mask.BTIME) st.btime.nsec else st.ctime.nsec,
                .updated = st.mtime.sec,
            };
        }
    }
    const stat = try dir.stat(io);
    var installed = stat.ctime;
    if (@import("builtin").os.tag == .windows) {
        var creation: windows.FILETIME = undefined;
        if (GetFileTime(dir.handle, &creation, null, null) != 0) {
            const ticks = @as(u64, creation.dwHighDateTime) << 32 | creation.dwLowDateTime;
            installed = windows.fromSysTime(@bitCast(ticks));
        }
    }
    return .{
        .pack = pack,
        .group = group,
        .inode = @bitCast(stat.inode),
        .installed = installed.toSeconds(),
        .installed_ns = @intCast(@mod(installed.nanoseconds, std.time.ns_per_s)),
        .updated = stat.mtime.toSeconds(),
    };
}

pub const Entry = struct {
    pack: Pack,
    group: Bytes = "",
    id: Bytes = "",
    author: Bytes = "",
    craftmanname: Bytes = "",
    url: Bytes = "",
    homeurl: Bytes = "",
    website: Bytes = "",
    installed: i64 = 0,
    installed_ns: u32 = 0,
    updated: i64 = 0,
    readme: Bytes = "",
    readme_charset: Bytes = "",
    inode: u64 = 0,

    // `text` belongs to the walker's per-package scratch arena. Keep only
    // selected fields, not entire (potentially transcoded) descriptors.
    pub fn fromDescriptor(io: Io, a: Allocator, scratch: Allocator, dir: Io.Dir, kind: n.Kind, pack: Pack, group: Bytes, text: Bytes) !Entry {
        var entry = try directoryInfo(io, dir, pack, group);
        entry.parseFields(kind, text);
        entry.readme = try findReadme(io, a, scratch, dir, pack.path, entry.readme, .explorer);
        inline for (.{ "id", "author", "craftmanname", "url", "homeurl", "website", "readme_charset" }) |key| {
            const value = &@field(entry, key);
            if (value.len != 0) value.* = try a.dupe(u8, value.*);
        }
        return entry;
    }

    fn parseFields(entry: *Entry, kind: n.Kind, text: Bytes) void {
        var author: Bytes = "";
        var author_w: Bytes = "";
        var source: Bytes = "";
        var lines = std.mem.tokenizeAny(u8, text, "\r\n");
        while (lines.next()) |line| {
            const key, const raw = std.mem.cutScalar(u8, line, ',') orelse continue;
            const field = std.mem.trim(u8, key, " \t");
            const value = std.mem.trim(u8, raw, " \t");
            if (value.len == 0) continue;
            const eql = std.ascii.eqlIgnoreCase;
            if (eql(field, "id")) entry.id = value;
            if (eql(field, "craftman")) author = value;
            if (eql(field, "craftmanw")) author_w = value;
            if (eql(field, "craftmanname")) entry.craftmanname = value;
            if (eql(field, "craftmanurl")) entry.url = value;
            if (eql(field, "homeurl")) entry.homeurl = value;
            if (eql(field, "readme")) entry.readme = value;
            if (eql(field, "readme.charset")) entry.readme_charset = value;
            if (kind == .headline) {
                if (eql(field, "url")) source = value;
                if (eql(field, "openurl")) entry.website = value;
            }
        }
        entry.author = if (author_w.len != 0) author_w else author;
        if (entry.website.len == 0) entry.website = source;
    }
};

pub fn scriptReadme(io: Io, a: Allocator, dir: Io.Dir, kind: n.Kind, pack: Pack, text: Bytes) !Bytes {
    var entry = Entry{ .pack = pack };
    entry.parseFields(kind, text);
    const filename = try findReadme(io, a, a, dir, pack.path, entry.readme, .script);
    if (filename.len == 0) return error.FileNotFound;
    return @import("files.zig").readme(io, a, pack.path, filename, entry.readme_charset);
}

fn readmePath(io: Io, a: Allocator, scratch: Allocator, dir: Io.Dir, root: Bytes, name: Bytes) !?Bytes {
    if (name.len == 0 or name.len > Io.Dir.max_path_bytes) return null;
    var subdir: ?Io.Dir = null;
    defer if (subdir) |d| d.close(io);
    var parts: std.ArrayList(Bytes) = .empty;
    try parts.append(scratch, root);
    var segments = std.mem.splitAny(u8, name, "/\\");
    while (segments.next()) |part| {
        if (!n.component(part)) return null;
        const parent = subdir orelse dir;
        const actual = try library.childName(io, scratch, parent, part);
        if (!n.component(actual)) return null;
        try parts.append(scratch, actual);
        if (segments.peek() == null) {
            const stat = try parent.statFile(io, actual, .{ .follow_symlinks = false });
            if (stat.kind != .file or stat.nlink > 1) return null;
            return try path.join(a, parts.items);
        }
        const child = try parent.openDir(io, actual, .{ .iterate = true, .follow_symlinks = false });
        if (subdir) |d| d.close(io);
        subdir = child;
    }
    return null;
}

fn findReadme(io: Io, a: Allocator, scratch: Allocator, dir: Io.Dir, root: Bytes, declared: Bytes, viewer: enum { explorer, script }) !Bytes {
    const names: [3]Bytes = switch (viewer) {
        .explorer => .{ declared, "readme.md", "readme.txt" },
        .script => .{ declared, "readme.txt", "readme.md" },
    };
    for (names) |name| {
        // The built-in viewer renders plain text, not RTF control words.
        if (std.ascii.endsWithIgnoreCase(name, ".rtf")) continue;
        const found = readmePath(io, a, scratch, dir, root, name) catch |err| switch (err) {
            error.FileNotFound,
            error.AmbiguousPath,
            error.UnsafePath,
            error.NotDir,
            error.SymLinkLoop,
            error.AccessDenied,
            error.PermissionDenied,
            error.NameTooLong,
            error.BadPathName,
            => continue,
            else => return err,
        };
        if (found) |file| return file;
    }
    return "";
}

pub fn list(io: Io, a: Allocator, base: Bytes, kind: n.Kind, owner: Bytes) ![]const Entry {
    return library.discover(Entry, io, a, base, kind, owner);
}

pub fn groups(io: Io, a: Allocator, base: Bytes) ![]const Bytes {
    return library.groups(io, a, base);
}

fn fixture(dir: Io.Dir, comptime root: Bytes, data: Bytes) !void {
    try dir.createDirPath(testing.io, root);
    try dir.writeFile(testing.io, .{ .sub_path = root ++ "/descript.txt", .data = data });
}

test "Explorer catalog decodes grouped metadata and validates bundled README files" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const initial = try groups(io, a, base);
    try testing.expectEqual(1, initial.len);
    try testing.expectEqualStrings("", initial[0]);
    try testing.expectError(error.FileNotFound, tmp.dir.access(io, "groups", .{}));
    const folder = "Groups/Shelf/Ghost/Book";
    try fixture(tmp.dir, folder ++ "/ghost/master", "charset,Shift_JIS\nname,Book\ncraftmanw,\x82\xa0\ncraftman,English\n" ++
        "craftmanurl,https://example.org/\nhomeurl,https://example.org/\x82\xa2/\nreadme,docs\\notes.txt\nreadme.charset,CP932\n");
    try tmp.dir.createDirPath(io, folder ++ "/Docs");
    try tmp.dir.writeFile(io, .{ .sub_path = folder ++ "/Docs/NOTES.txt", .data = "\x82\xa0" });
    try fixture(tmp.dir, folder ++ "/shell/Default", "name,Default\nreadme,../Docs/NOTES.txt");
    try tmp.dir.createDirPath(io, "Groups/Empty");
    const names = try groups(io, a, base);
    try testing.expectEqual(3, names.len);
    try testing.expectEqualStrings("", names[0]);
    try testing.expectEqualStrings("Empty", names[1]);
    try testing.expectEqualStrings("Shelf", names[2]);
    const rows = try list(io, a, base, .ghost, "");
    try testing.expectEqual(1, rows.len);
    const row = rows[0];
    try testing.expectEqualStrings("Shelf", row.group);
    try testing.expectEqualStrings("あ", row.author);
    try testing.expectEqualStrings("https://example.org/", row.url);
    try testing.expectEqualStrings("https://example.org/い/", row.homeurl);
    try testing.expectEqualStrings(try path.join(a, &.{ row.pack.path, "Docs", "NOTES.txt" }), row.readme);
    try testing.expectEqualStrings("CP932", row.readme_charset);
    const stat = try tmp.dir.statFile(io, folder, .{});
    try testing.expectEqual(@as(u64, @bitCast(stat.inode)), row.inode);
    try testing.expect(row.installed > 0);
    try testing.expectEqual(stat.mtime.toSeconds(), row.updated);
    const shells = try list(io, a, base, .shell, row.pack.path);
    try testing.expectEqual(1, shells.len);
    try testing.expectEqualStrings("Shelf", shells[0].group);
    try testing.expectEqualStrings("", shells[0].readme);
    if (@import("builtin").os.tag == .linux) {
        try tmp.dir.symLink(io, "Shelf", "Groups/Alias", .{ .is_directory = true });
        const alias = try path.join(a, &.{ base, "Groups", "Alias", "Ghost", "Book" });
        try testing.expectEqual(0, (try list(io, a, base, .shell, alias)).len);
        try tmp.dir.symLink(io, "../../Docs/NOTES.txt", folder ++ "/shell/Default/readme.md", .{});
        try testing.expectEqualStrings("", (try list(io, a, base, .shell, row.pack.path))[0].readme);
    }
}

test "Explorer catalog skips unsupported rich text in favor of a plain README" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "balloon/B", "name,B\nreadme,README.RTF");
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/B/readme.rtf", .data = "{\\rtf1 notes}" });
    try tmp.dir.writeFile(io, .{ .sub_path = "balloon/B/README.txt", .data = "Notes" });
    const plain = try list(io, a, base, .balloon, "");
    try testing.expectEqualStrings("README.txt", path.basename(plain[0].readme));
    try tmp.dir.deleteFile(io, "balloon/B/README.txt");
    try testing.expectEqualStrings("", (try list(io, a, base, .balloon, ""))[0].readme);
}

test "Explorer catalog keeps headline sites, plugin identities and separate calendar roots" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "groups/Reading/headline/news", "type,rss\nname,News\nopenurl,https://example.org/\nurl,https://example.org/archive");
    try fixture(tmp.dir, "groups/Reading/plugin/P", "id,Reader");
    try fixture(tmp.dir, "plugin/Q", "name,Other\ntype,ghost");
    try fixture(tmp.dir, "Calendar/Skin/desk", "name,Theme");
    try fixture(tmp.dir, "Calendar/Plugin/desk", "name,Schedule");
    try fixture(tmp.dir, "Data/Language/translation", "type,language\nname,Translation");
    try tmp.dir.writeFile(io, .{ .sub_path = "Calendar/Skin/desk/README.md", .data = "Notes" });
    const plugins = try list(io, a, base, .plugin, "");
    try testing.expectEqual(1, plugins.len);
    try testing.expectEqualStrings("P", plugins[0].pack.name);
    try testing.expectEqualStrings("Reader", plugins[0].id);
    const headlines = try list(io, a, base, .headline, "");
    try testing.expectEqualStrings("https://example.org/", headlines[0].website);
    try testing.expectEqualStrings("", headlines[0].url);
    const skins = try list(io, a, base, .calendar_skin, "");
    try testing.expectEqualStrings("Theme", skins[0].pack.name);
    try testing.expectEqualStrings("README.md", path.basename(skins[0].readme));
    const calendars = try list(io, a, base, .calendar_plugin, "");
    try testing.expectEqualStrings("Schedule", calendars[0].pack.name);
    const languages = try list(io, a, base, .language, "");
    try testing.expectEqual(1, languages.len);
    try testing.expectEqualStrings("Translation", languages[0].pack.name);
}
