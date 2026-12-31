//! Root-only UKADOC filters. Protected files cannot be re-enabled by a whitelist.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const mem = std.mem;
const eql = std.ascii.eqlIgnoreCase;
const component = @import("../../nar/types.zig").component;
const charset = @import("../../charset.zig");
const policy = @import("../policy.zig");

pub const Selection = struct {
    nar: bool,
    update: bool,
    nar_listed: bool = false,
    update_listed: bool = false,
};

pub fn protected(name: Bytes) bool {
    if (policy.private(name) or name[0] == '#' or name[name.len - 1] == '~') return true;
    for ([_]Bytes{
        "__MACOSX",     "XtraStuf.mac", "CVS",        "_darcs",       "_svn",         "zig-out",               "node_modules",
        "desktop.ini",  "thumbs.db",    "folder.htt", "mscreate.dir", "_CATALOG.VIX", "developer_options.txt", "updates_def.txt",
        "updates2.dau", "updates.txt",
    }) |item| if (eql(name, item)) return true;
    for ([_]Bytes{ ".nar", ".zip", ".tmp", ".swp", ".log", ".orig", ".old", ".lnk" }) |suffix|
        if (std.ascii.endsWithIgnoreCase(name, suffix)) return true;
    return false;
}

const Mode = enum { nar_ignore, nar_include, update_ignore, update_include, developer, legacy };
const Pattern = struct {
    glob: Bytes,
    directory: bool,
    anchored: bool,
    negate: bool = false,
    nonar: bool = false,
    noupdate: bool = false,

    fn matches(self: Pattern, relative: Bytes, name: Bytes, is_dir: bool) bool {
        if (self.directory and !is_dir) return false;
        return if (self.anchored) matchPath(self.glob, relative) else matchSegment(self.glob, name);
    }
};

// Both loops backtrack only to the most recent star. '?' and the retry step
// consume a UTF-8 scalar, not one byte of a Japanese filename.
fn next(s: Bytes, at: usize) usize {
    return at + (std.unicode.utf8ByteSequenceLength(s[at]) catch unreachable);
}

fn matchSegment(pattern: Bytes, name: Bytes) bool {
    var retry: ?usize = null;
    var start: usize = 0;
    var i: usize = 0;
    var j: usize = 0;
    while (j < name.len) {
        if (i < pattern.len and pattern[i] == '*') {
            i += 1;
            retry = i;
            start = j;
        } else if (i < pattern.len and (pattern[i] == '?' or eql(pattern[i..next(pattern, i)], name[j..next(name, j)]))) {
            i = next(pattern, i);
            j = next(name, j);
        } else {
            i = retry orelse return false;
            start = next(name, start);
            j = start;
        }
    }
    return mem.trim(u8, pattern[i..], "*").len == 0;
}

fn matchPath(pattern: Bytes, name: Bytes) bool {
    var p = pattern;
    var s = name;
    var retry: ?Bytes = null;
    var start: Bytes = undefined;
    while (s.len != 0) {
        const part, const tail = mem.cutScalar(u8, p, '/') orelse .{ p, "" };
        const name_part, const rest = mem.cutScalar(u8, s, '/') orelse .{ s, "" };
        if (mem.eql(u8, part, "**")) {
            if (tail.len == 0) return true;
            retry = tail;
            start = s;
            p = tail;
        } else if (matchSegment(part, name_part)) {
            s = rest;
            p = tail;
        } else {
            p = retry orelse return false;
            _, start = mem.cutScalar(u8, start, '/') orelse return false;
            s = start;
        }
    }
    return p.len == 0;
}

pub const Rules = struct {
    io: Io,
    a: Allocator,
    root: Io.Dir,
    lists: std.EnumArray(Mode, std.ArrayList(Pattern)) = .initFill(.empty),
    nar_list: bool = false,
    update_list: bool = false,
    controls: std.ArrayList(Bytes) = .empty,
    remaining: usize = 1024 * 1024,
    count: usize = 0,

    pub fn load(self: *Rules, selected: Selection) !void {
        var it = self.root.iterate();
        while (try it.next(self.io)) |entry| {
            const mode: Mode = if (selected.nar and eql(entry.name, ".narignore"))
                .nar_ignore
            else if (selected.nar and eql(entry.name, ".narinclude"))
                .nar_include
            else if (selected.update and eql(entry.name, ".updateignore"))
                .update_ignore
            else if (selected.update and eql(entry.name, ".updateinclude"))
                .update_include
            else if (eql(entry.name, "developer_options.txt"))
                .developer
            else if (selected.update and eql(entry.name, "updates_def.txt"))
                .legacy
            else
                continue;
            if (mode == .nar_include) self.nar_list = true;
            if (mode == .update_include) self.update_list = true;
            try self.read(try self.a.dupe(u8, entry.name), mode, 0);
        }
    }

    fn read(self: *Rules, relative: Bytes, mode: Mode, depth: usize) anyerror!void {
        if (depth > 3 or self.controls.items.len >= 128) return error.InvalidFilter;
        try self.controls.append(self.a, relative);
        var opened: ?Io.Dir = null;
        defer if (opened) |dir| dir.close(self.io);
        var parts = mem.splitScalar(u8, relative, '/');
        var dir = self.root;
        while (parts.next()) |part| {
            if (!component(part)) return error.UnsafePath;
            const stat = try dir.statFile(self.io, part, .{ .follow_symlinks = false });
            if (@import("builtin").os.tag == .windows and @backingInt(stat.permissions) & 0x400 != 0) return error.UnsafePath;
            if (parts.peek() != null) {
                if (stat.kind != .directory) return error.UnsafePath;
                dir = try dir.openDir(self.io, part, .{ .follow_symlinks = false });
                if (opened) |old| old.close(self.io);
                opened = dir;
                continue;
            }
            if (stat.kind != .file or stat.nlink > 1) return error.UnsafePath;
            const file = try dir.openFile(self.io, part, .{ .follow_symlinks = false });
            defer file.close(self.io);
            const actual = try file.stat(self.io);
            if (actual.inode != stat.inode or actual.kind != .file or actual.nlink > 1) return error.UnsafePath;
            if (actual.size > self.remaining) return error.InvalidFilter;
            const raw = try self.a.alloc(u8, @intCast(actual.size));
            self.remaining -= raw.len;
            if (try file.readPositionalAll(self.io, raw, 0) != raw.len) return error.InvalidFilter;
            const text = try charset.strictText(self.a, raw);
            if (mem.findScalar(u8, text, 0) != null) return error.InvalidFilter;
            var lines = mem.tokenizeAny(u8, text, "\r\n");
            while (lines.next()) |line| {
                if (mode == .developer or mode == .legacy) {
                    try self.option(mode, mem.trim(u8, line, " \t"));
                    continue;
                }
                const rule = mem.trimEnd(u8, line, " ");
                if (rule.len == 0 or rule[0] == '#') continue;
                if (mem.cutPrefix(u8, rule, "include:")) |value| {
                    const base = relative[0 .. relative.len - part.len];
                    const sub = try mem.concat(self.a, u8, &.{ base, mem.trim(u8, value, " \t") });
                    mem.replaceScalar(u8, sub, '\\', '/');
                    try self.read(sub, mode, depth + 1);
                } else {
                    const negated = rule[0] == '!';
                    var pat = try self.pattern(rule[@intFromBool(negated)..], false);
                    pat.negate = negated;
                    try self.lists.getPtr(mode).append(self.a, pat);
                }
            }
        }
    }

    fn pattern(self: *Rules, value: Bytes, anchored: bool) !Pattern {
        self.count += 1;
        if (self.count > 4096 or value.len > 4096) return error.InvalidFilter;
        const body = mem.cutSuffix(u8, value, "/") orelse value;
        const glob = mem.cutPrefix(u8, body, "/") orelse body;
        // Reject unsupported escapes and bracket expressions, never interpret
        // an unimplemented exclusion as a literal filename.
        if (glob.len == 0 or mem.findAny(u8, glob, "[]\\:\t") != null) return error.InvalidFilter;
        var parts = mem.splitScalar(u8, glob, '/');
        while (parts.next()) |part| {
            if (part.len == 0 or mem.eql(u8, part, ".") or mem.eql(u8, part, "..")) return error.InvalidFilter;
        }
        return .{ .glob = glob, .directory = body.len != value.len, .anchored = anchored or mem.findScalar(u8, body, '/') != null };
    }

    fn option(self: *Rules, mode: Mode, line: Bytes) !void {
        if (line.len == 0 or line[0] == '#' or mem.startsWith(u8, line, "//")) return;
        var items = mem.splitScalar(u8, line, ',');
        const value = mem.trim(u8, items.first(), " \t");
        if (eql(value, "charset")) return;
        var pat = try self.pattern(value, true);
        while (items.next()) |item| {
            const op = mem.trim(u8, item, " \t");
            if (mode == .legacy and eql(op, "ignore")) {
                pat.noupdate = true;
            } else if (mode == .developer and eql(op, "nonar")) {
                pat.nonar = true;
            } else if (mode == .developer and eql(op, "noupdate")) {
                pat.noupdate = true;
            } else return error.InvalidFilter;
        }
        if (!pat.nonar and !pat.noupdate) return error.InvalidFilter;
        const list = self.lists.getPtr(mode);
        for (list.items) |*existing| {
            if (existing.directory == pat.directory and eql(existing.glob, pat.glob)) {
                existing.* = pat;
                return;
            }
        }
        try list.append(self.a, pat);
    }

    fn matched(self: *const Rules, mode: Mode, relative: Bytes, name: Bytes, dir: bool, initial: bool) bool {
        var result = initial;
        for (self.lists.get(mode).items) |rule| {
            if (rule.matches(relative, name, dir)) result = !rule.negate;
        }
        return result;
    }

    pub fn select(self: *const Rules, parent: Selection, relative: Bytes, name: Bytes, dir: bool) Selection {
        var s = parent;
        for (self.controls.items) |control| if (eql(relative, control)) return .{ .nar = false, .update = false };
        for ([_]Mode{ .developer, .legacy }) |mode| {
            for (self.lists.get(mode).items) |rule| {
                if (rule.matches(relative, name, dir)) {
                    if (rule.nonar) s.nar = false;
                    if (rule.noupdate) s.update = false;
                }
            }
        }
        if (s.nar) {
            s.nar = !self.matched(.nar_ignore, relative, name, dir, false);
            s.nar_listed = self.matched(.nar_include, relative, name, dir, s.nar_listed);
            if (!dir and self.nar_list and !s.nar_listed) s.nar = false;
        }
        if (s.update) {
            s.update = !self.matched(.update_ignore, relative, name, dir, false);
            s.update_listed = self.matched(.update_include, relative, name, dir, s.update_listed);
            if (!dir and self.update_list and !s.update_listed) s.update = false;
        }
        return s;
    }
};
