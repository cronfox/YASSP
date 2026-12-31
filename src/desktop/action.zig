//! The resident recognizes the request; only the supervisor resolves a target,
//! applies the Ghost's policy and hands it to a registered desktop handler.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const t = @import("../live_types.zig");
const library = @import("../library.zig");
const lang = @import("../i18n.zig");
const assets = @import("../balloon/inline/assets.zig");
const web_request = @import("../web/request.zig");
const open_file = @import("open_file.zig");
const wine_paths = @import("../wine/paths.zig");
const component = @import("../nar/types.zig").component;
const openChild = @import("../nar/archive.zig").openChild;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = t.Bytes;
const fs = std.fs.path;
const testing = std.testing;

fn is(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

// No newlines, invisible direction overrides or NUL-truncated consent text.
fn visible(s: Bytes) bool {
    if (s.len == 0 or s.len > 4096 or std.mem.trim(u8, s, " ").len == 0) return false;
    const view = std.unicode.Utf8View.init(s) catch return false;
    var it = view.iterator();
    while (it.nextCodepoint()) |cp| switch (cp) {
        0...31, 127...159, 0x061c, 0x200b...0x200f, 0x2028...0x202e, 0x2066...0x2069, 0xfeff => return false,
        else => {},
    };
    return true;
}

pub const Request = struct {
    kind: enum { browser, mailer, editor, explorer, file, file_uri, shortcut },
    package: ?enum { ghost, shell, balloon, headline, plugin } = null,
    value: Bytes = "",
    parameters: []const Bytes = &.{},

    pub fn jump(id: Bytes) ?Request {
        if (!visible(id)) return null;
        if (std.ascii.startsWithIgnoreCase(id, "https://") or std.ascii.startsWithIgnoreCase(id, "http://"))
            return .{ .kind = .browser, .value = id };
        if (std.ascii.startsWithIgnoreCase(id, "mailto:") and id.len > 7) return .{ .kind = .mailer, .value = id };
        if (std.ascii.startsWithIgnoreCase(id, "file:///") and id.len > 8) return .{ .kind = .file_uri, .value = id };
        return null;
    }

    pub fn parse(args: []const Bytes) ?Request {
        if (args.len == 2 and is(args[0], "create") and is(args[1], "shortcut")) return .{ .kind = .shortcut };
        if (args.len < 3 or !is(args[0], "open") or !visible(args[2])) return null;
        const kind = std.meta.stringToEnum(@FieldType(Request, "kind"), args[1]) orelse return null;
        if (kind == .shortcut or kind == .file_uri) return null;
        if (kind == .file) {
            if (args.len > 4 and !@import("../wine/wellknown_mapping.zig").splitExplorerTail(args[2], args[3..])) return null;
            for (args[3..]) |arg| if (arg.len != 0 and !visible(arg)) return null;
            return .{ .kind = kind, .value = args[2], .parameters = args[3..] };
        }
        if (args.len > 4) return null;
        if (args.len == 4) switch (kind) {
            .explorer => return .{
                .kind = kind,
                .package = std.meta.stringToEnum(std.meta.Child(@FieldType(Request, "package")), args[2]) orelse return null,
                .value = if (visible(args[3])) args[3] else return null,
            },
            // With no configured editor SSP ignores the optional line number.
            .editor => if (args[3].len != 0) {
                _ = std.fmt.parseUnsigned(u32, args[3], 10) catch return null;
            },
            else => return null,
        };
        return .{ .kind = kind, .value = args[2] };
    }
};

fn decode(a: Allocator, value: Bytes) !Bytes {
    var i: usize = 0;
    while (i < value.len) : (i += 1) {
        if (value[i] != '%') continue;
        if (value.len - i < 3 or !std.ascii.isHex(value[i + 1]) or !std.ascii.isHex(value[i + 2])) return error.InvalidUrl;
        i += 2;
    }
    const raw = try (std.Uri.Component{ .percent_encoded = value }).toRawMaybeAlloc(a);
    if (!visible(raw)) return error.InvalidUrl;
    return raw;
}

fn web(a: Allocator, url: Bytes) !Bytes {
    if (!visible(url) or std.mem.findAny(u8, url, "\"<>`") != null) return error.InvalidUrl;
    const raw = try decode(a, url);
    if (std.mem.findAny(u8, raw, "\"\\") != null) return error.InvalidUrl;
    const base = std.mem.sliceTo(url, '#');
    _ = try web_request.target(a, base);
    if (base.len < url.len and try web_request.sensitive(a, url[base.len + 1 ..])) return error.InvalidUrl;
    return url;
}

fn mail(a: Allocator, value: Bytes) !Bytes {
    const address = if (std.ascii.startsWithIgnoreCase(value, "mailto:")) value[7..] else value;
    if (address.len > 254) return error.InvalidAddress;
    const local, const host = std.mem.cutScalar(u8, address, '@') orelse return error.InvalidAddress;
    if (local.len == 0 or local.len > 64 or local[0] == '-' or local[0] == '.' or local[local.len - 1] == '.' or
        std.mem.find(u8, local, "..") != null or host.len == 0) return error.InvalidAddress;
    for (local) |c| if (!std.ascii.isAlphanumeric(c) and std.mem.findScalar(u8, "._+-", c) == null) return error.InvalidAddress;
    Io.net.HostName.validate(host) catch return error.InvalidAddress;
    return a.print("mailto:{s}", .{address});
}

// Values 0..2 are existing Explorer modes (folder, URL, calendar).
pub const Mode = enum(c_int) { folder = 0, browser = 1, mailer = 3, reveal, text, png, jpeg, gif, webp, shortcut };

pub const Target = struct {
    mode: Mode,
    value: Bytes,
    inode: Io.File.INode = 0,
    size: u64 = 0,
    modified: i128 = 0,

    fn local(mode: Mode, value: Bytes, st: Io.File.Stat) Target {
        return .{ .mode = mode, .value = value, .inode = st.inode, .size = st.size, .modified = st.mtime.nanoseconds };
    }

    fn heading(self: Target) lang.Key {
        return switch (self.mode) {
            .browser => .desktop_web,
            .mailer => .desktop_mail,
            .folder, .reveal => .desktop_folder,
            .shortcut => .ex_confirm_launch,
            else => .desktop_document,
        };
    }
};

fn document(io: Io, dir: Io.Dir, name: Bytes, before: Io.File.Stat, editor: bool) !Mode {
    if (before.kind != .file or before.nlink != 1 or before.size > 32 << 20 or
        (windows and @backingInt(before.permissions) & 0x400 != 0) or
        (Io.File.Permissions.has_executable_bit and before.permissions.toMode() & 0o111 != 0)) return error.UnsafePath;
    const ext = fs.extension(name);
    const eq = std.ascii.eqlIgnoreCase;
    const mode: Mode = if (eq(ext, ".txt")) .text else if (editor) return error.UnsafePath else if (eq(ext, ".png")) .png else if (eq(ext, ".jpg") or eq(ext, ".jpeg")) .jpeg else if (eq(ext, ".gif")) .gif else if (eq(ext, ".webp")) .webp else return error.UnsafePath;
    const file = try dir.openFile(io, name, .{ .follow_symlinks = false, .resolve_beneath = true });
    defer file.close(io);
    const st = try file.stat(io);
    if (st.kind != .file or st.inode != before.inode or st.nlink != 1 or st.size != before.size or st.mtime.nanoseconds != before.mtime.nanoseconds)
        return error.StaleSelection;
    var buf: [512]u8 = undefined;
    const bytes = buf[0..try file.readPositionalAll(io, &buf, 0)];
    const prefix = std.mem.startsWith;
    const valid = switch (mode) {
        .text => std.mem.findScalar(u8, bytes, 0) == null and !prefix(u8, bytes, "MZ") and !prefix(u8, bytes, "#!") and
            !prefix(u8, bytes, "\x7fELF") and !prefix(u8, bytes, "[Desktop Entry]"),
        inline .png, .jpeg, .gif, .webp => |image| open_file.imageFormat(bytes) == @field(open_file.Image, @tagName(image)),
        else => unreachable,
    };
    if (!valid) return error.UnsafePath;
    return mode;
}

fn directory(io: Io, path: Bytes, mode: Mode) !Target {
    if (!visible(path)) return error.UnsafePath;
    var opened = try assets.open(io, path);
    defer opened.close();
    return .local(mode, path, try opened.root.stat(io));
}

fn inside(root: Bytes, path: Bytes) bool {
    return path.len >= root.len and (path.len == root.len or path[root.len] == fs.sep) and
        std.unicode.utf8ValidateSlice(path[0..root.len]) and library.samePath(root, path[0..root.len]);
}

pub const Context = struct {
    io: Io,
    base: Bytes,
    root: Bytes,
    master: Bytes,
    name: Bytes,
    permission_mode: @import("../permissions.zig").Mode = .ssp,
    program_mode: @import("../permissions.zig").ProgramMode = .ghost_path,
    map_windows_programs: bool = true,
    wine_prefix: ?Bytes = null,
    env: *const std.process.Environ.Map,

    fn resource(self: Context, a: Allocator, req: Request) !Target {
        var value = req.value;
        if (req.kind == .file_uri) {
            if (!std.ascii.startsWithIgnoreCase(value, "file:///") or value.len <= 8 or std.mem.findAny(u8, value, "?#") != null)
                return error.UnsafePath;
            const raw = try decode(a, value[7..]);
            // SSP's file:///descript.txt is relative to ghost/master. Preserve
            // the slash on an absolute Unix path inside this package.
            value = if (!windows and inside(self.root, raw)) raw else raw[1..];
        }
        value = try wine_paths.host(self.io, a, self.wine_prefix, value);
        if (value.len == 0 or std.mem.findScalar(u8, value, '%') != null) return error.UnsafePath;
        const path = try a.dupe(u8, value);
        std.mem.replaceScalar(u8, path, if (windows) '/' else '\\', fs.sep);
        const absolute = fs.isAbsolute(path);
        if (absolute and !inside(self.root, path)) return error.UnsafePath;
        var relative: Bytes = if (absolute) path[@min(path.len, self.root.len + 1)..] else path;
        if (std.mem.startsWith(u8, relative, "." ++ fs.sep_str)) relative = relative[2..];
        if (req.kind == .explorer) relative = std.mem.trimEnd(u8, relative, fs.sep_str);
        const from_root = absolute or std.ascii.startsWithIgnoreCase(relative, "shell" ++ fs.sep_str) or
            std.ascii.startsWithIgnoreCase(relative, "ghost" ++ fs.sep_str);
        const base = if (from_root) self.root else self.master;
        if (!inside(self.root, base)) return error.UnsafePath;
        if (req.kind == .explorer and (is(relative, ".") or relative.len == 0)) return directory(self.io, base, .folder);
        var opened = try assets.open(self.io, base);
        defer opened.close();
        var parts = std.mem.splitScalar(u8, relative, fs.sep);
        var names: [33]Bytes = undefined;
        names[0] = base;
        var count: usize = 1;
        while (parts.next()) |part| {
            if (count == names.len or !component(part) or std.ascii.startsWithIgnoreCase(part, ".yassp-")) return error.UnsafePath;
            const actual = try library.childName(self.io, a, opened.root, part);
            if (!component(actual) or !visible(actual)) return error.UnsafePath;
            names[count] = actual;
            count += 1;
            if (parts.index == null) {
                const full = try fs.join(a, names[0..count]);
                const st = try opened.root.statFile(self.io, actual, .{ .follow_symlinks = false });
                if (st.kind == .directory and req.kind == .explorer) return directory(self.io, full, .folder);
                const mode = try document(self.io, opened.root, actual, st, req.kind == .editor);
                return .local(if (req.kind == .explorer) .reveal else mode, full, st);
            }
            const next = try openChild(self.io, opened.root, actual, true);
            opened.root.close(self.io);
            opened.root = next;
        }
        return error.UnsafePath;
    }

    fn resolve(self: Context, a: Allocator, req: Request) !Target {
        if (req.kind == .shortcut) {
            if (req.value.len != 0 or req.package != null) return error.UnsafePath;
            return directory(self.io, self.root, .shortcut);
        }
        if (!visible(req.value)) return error.UnsafePath;
        if (req.package) |kind| {
            if (req.kind != .explorer) return error.UnsafePath;
            const base = if (kind == .shell) self.root else self.base;
            const packs = try library.discover(t.Pack, self.io, a, base, switch (kind) {
                inline else => |k| @field(@import("../nar/types.zig").Kind, @tagName(k)),
            }, null);
            const pack = library.match(packs, req.value) orelse return error.PackageNotFound;
            return directory(self.io, pack.path, .folder);
        }
        return switch (req.kind) {
            .browser => .{ .mode = .browser, .value = try web(a, req.value) },
            .mailer => .{ .mode = .mailer, .value = try mail(a, req.value) },
            .shortcut, .file => unreachable,
            .file_uri, .editor, .explorer => self.resource(a, req),
        };
    }

    pub fn run(self: Context, a: Allocator, req: Request, host: anytype) !bool {
        if (!visible(self.name) or !visible(self.root)) return error.UnsafePath;
        if (req.kind == .file) {
            const tail = switch (req.parameters.len) {
                0 => "",
                1 => req.parameters[0],
                else => try std.mem.join(a, ",", req.parameters),
            };
            if (req.package != null or !visible(req.value) or (tail.len != 0 and !visible(tail))) return error.UnsafePath;
            const plan = try open_file.resolve(self.io, a, .{
                .mode = self.program_mode,
                .map_windows_programs = self.map_windows_programs,
                .prefix = self.wine_prefix,
                .env = self.env,
                .root = self.root,
                .master = self.master,
            }, req.value, tail);
            try host.openFile(a, plan);
            return true;
        }
        const target = try self.resolve(a, req);
        switch (self.permission_mode.decide(.desktop, .ghost)) {
            .deny => return false,
            .allow => {},
            .confirm => {
                const details = try a.print("{s}\n\nGhost: {s}\n{s}", .{ target.value, self.name, self.root });
                if (!try host.confirm(target.heading(), details)) return false;
                // No path, package lookup or user grant survives a modal dialog.
                if (target.mode != .browser and target.mode != .mailer) {
                    const fresh = self.resolve(a, req) catch return error.StaleSelection;
                    if (fresh.mode != target.mode or !is(fresh.value, target.value) or fresh.inode != target.inode or
                        fresh.size != target.size or fresh.modified != target.modified) return error.StaleSelection;
                }
            },
        }
        try host.launch(a, target);
        return true;
    }
};

test "desktop actions reject ambiguous requests, startup and unsafe URI authorities" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_][]const Bytes{
        &.{ "create", "shortcut", "startup" },        &.{ "create", "shortcut", "" },
        &.{ "open", "browser" },                      &.{ "open", "mailer", "" },
        &.{ "open", "file", "  " },                   &.{ "open", "explorer", "system", "name" },
        &.{ "open", "editor", "notes.txt", "--run" }, &.{ "open", "file", "tool.exe", "bad\narg" },
        &.{ "open", "explorer", "ghost", "" },        &.{ "open", "file", "program.exe", "/select", "file.txt" },
    }) |args| try testing.expect(Request.parse(args) == null);
    for ([_]Bytes{ "", "file:///", "file://host/path", "ftp://example.org", "javascript:alert(1)", "script:foo" }) |id|
        try testing.expect(Request.jump(id) == null);
    for ([_]Bytes{
        "https://user:pass@example.org/",    "https://example.org/?access%5Ftoken=x", "https://example.org/#password=test",
        "file:///notes.txt",                 "https://example.org/a%00b",             "http://example.org/\"",
        "https://example.org/a%0d%0aheader", "https://example.org/a%zz",              "https://example.org/\u{202e}txt",
        "https://example.org/\nnext",
    }) |url| try testing.expectError(error.InvalidUrl, web(a, url));
    try testing.expectEqualStrings("https://example.org/a%20b?q=1#section", try web(a, "https://example.org/a%20b?q=1#section"));
    for ([_]Bytes{ "-option@example.org", "x@a@b.net", "me@example.org?attach=/secret", "a%0a@host", "a@host\nBcc:b@host", "mailto:", "a@host,other@host" }) |address|
        try testing.expectError(error.InvalidAddress, mail(a, address));
    try testing.expectEqualStrings("mailto:news+tag@example.org", try mail(a, "news+tag@example.org"));
    try testing.expectEqualStrings("mailto:a@example.org", try mail(a, "mailto:a@example.org"));
}

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator,
    context: Context,
    env: std.process.Environ.Map,

    fn init(self: *Fixture) !void {
        const io = testing.io;
        self.tmp = testing.tmpDir(.{});
        self.arena = .init(testing.allocator);
        errdefer self.deinit();
        const a = self.arena.allocator();
        const dir = self.tmp.dir;
        try dir.createDirPath(io, "ghost/A/ghost/master/docs");
        try dir.createDirPath(io, "ghost/A/shell/day");
        try dir.writeFile(io, .{ .sub_path = "ghost/A/ghost/master/descript.txt", .data = "name,Emily/Phase4\nsakura.name,Em\n" });
        try dir.writeFile(io, .{ .sub_path = "ghost/A/ghost/master/docs/a b.txt", .data = "hello" });
        try dir.writeFile(io, .{ .sub_path = "ghost/A/shell/day/descript.txt", .data = "name,Daylight\n" });
        try dir.writeFile(io, .{ .sub_path = "ghost/A/shell/day/surface0.png", .data = "\x89PNG\r\n\x1a\n" });
        self.env = .init(a);
        self.context = .{
            .io = io,
            .env = &self.env,
            .base = try dir.realPathFileAlloc(io, ".", a),
            .root = try dir.realPathFileAlloc(io, "ghost/A", a),
            .master = try dir.realPathFileAlloc(io, "ghost/A/ghost/master", a),
            .name = "Emily/Phase4",
        };
    }

    fn deinit(self: *Fixture) void {
        self.arena.deinit();
        self.tmp.cleanup();
    }
};

test "desktop actions constrain documents to the active package and reveal only safe files" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const dir = f.tmp.dir;
    const a = f.arena.allocator();
    const io = testing.io;
    const path = try dir.realPathFileAlloc(io, "ghost/A/ghost/master/docs/a b.txt", a);
    for ([_]Request{
        Request.jump("file:///docs/a%20b.txt").?,      Request.parse(&.{ "open", "editor", "docs\\a b.txt", "5" }).?,
        Request.parse(&.{ "open", "editor", path }).?,
    }) |req| {
        const target = try f.context.resolve(a, req);
        try testing.expectEqualStrings(path, target.value);
        try testing.expectEqual(Mode.text, target.mode);
    }
    try testing.expectEqual(Mode.reveal, (try f.context.resolve(a, .{ .kind = .explorer, .value = "docs/a b.txt" })).mode);
    try testing.expectEqual(Mode.folder, (try f.context.resolve(a, .{ .kind = .explorer, .value = "docs" })).mode);
    try testing.expectEqual(Mode.png, (try f.context.resolve(a, Request.jump("file:///shell/day/surface0.png").?)).mode);
    try dir.writeFile(io, .{ .sub_path = "secret.txt", .data = "not in package" });
    try dir.writeFile(io, .{ .sub_path = "ghost/A/ghost/master/fake.txt", .data = "#!/bin/sh\n" });
    try dir.writeFile(io, .{ .sub_path = "ghost/A/ghost/master/fake.png", .data = "MZ" });
    try dir.writeFile(io, .{ .sub_path = "ghost/A/ghost/master/app.exe", .data = "program" });
    if (!windows) {
        try dir.symLink(io, "../../../secret.txt", "ghost/A/ghost/master/leak.txt", .{});
        try dir.symLink(io, "../../..", "ghost/A/ghost/master/escape", .{ .is_directory = true });
    }
    for ([_]Bytes{
        "../../../secret.txt", try dir.realPathFileAlloc(io, "secret.txt", a), "\\\\server\\file.txt",   "a.txt:stream",
        "fake.txt",            "fake.png",                                     "app.exe",                "%ComSpec%",
        "leak.txt",            "escape/secret.txt",                            "../master/descript.txt",
    }) |name| {
        if (f.context.resolve(a, .{ .kind = .editor, .value = name })) |_| return error.UnsafeDocument else |_| {}
    }
    try testing.expectError(error.UnsafePath, f.context.resolve(a, Request.jump("file:///%2e%2e/%2E%2E/secret.txt").?));
}

const TestHost = struct {
    dir: Io.Dir,
    choice: enum { refuse, replace, accept } = .refuse,
    launched: ?Target = null,
    opened: ?open_file.Plan = null,

    pub fn openFile(self: *@This(), _: Allocator, plan: open_file.Plan) !void {
        self.opened = plan;
    }

    pub fn confirm(self: *@This(), _: lang.Key, details: Bytes) !bool {
        try testing.expect(std.mem.find(u8, details, "Emily/Phase4") != null);
        if (self.choice == .replace) try self.dir.writeFile(testing.io, .{ .sub_path = "ghost/A/ghost/master/descript.txt", .data = "name,New\n" });
        return self.choice != .refuse;
    }

    pub fn launch(self: *@This(), _: Allocator, target: Target) !void {
        self.launched = target;
    }
};

test "desktop actions launch supported SSP targets without prompting and still reject disguised executables" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var host: TestHost = .{ .dir = f.tmp.dir };
    for ([_]Request{
        Request.jump("https://example.org/").?,
        Request.jump("mailto:news@example.org").?,
        Request.jump("file:///docs/a%20b.txt").?,
        Request.parse(&.{ "open", "editor", "descript.txt" }).?,
        Request.jump("file:///shell/day/surface0.png").?,
        Request.parse(&.{ "open", "explorer", "docs" }).?,
        Request.parse(&.{ "create", "shortcut" }).?,
    }, [_]Mode{ .browser, .mailer, .text, .text, .png, .folder, .shortcut }) |request, mode| {
        host.launched = null;
        try testing.expect(try f.context.run(a, request, &host));
        try testing.expectEqual(mode, host.launched.?.mode);
    }
    host.launched = null;
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = "ghost/A/ghost/master/fake.txt", .data = "MZ" });
    try testing.expectError(error.UnsafePath, f.context.run(a, Request.jump("file:///fake.txt").?, &host));
    try testing.expect(host.launched == null);
}

test "open,file sends ordinary files to the default app without a program confirmation" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var host: TestHost = .{ .dir = f.tmp.dir };
    f.context.permission_mode = .restricted;
    f.context.program_mode = .restricted;
    const req = Request.parse(&.{ "open", "file", "docs\\a b.txt" }).?;
    try testing.expect(try f.context.run(a, req, &host));
    try testing.expectEqual(.association, host.opened.?.kind);
    try testing.expectEqualStrings(try f.tmp.dir.realPathFileAlloc(testing.io, "ghost/A/ghost/master/docs/a b.txt", a), host.opened.?.path);
    const extra = Request.parse(&.{ "open", "file", "docs\\a b.txt", "--run" }).?;
    try testing.expectError(error.InvalidArguments, f.context.run(a, extra, &host));
}

test "open,file preserves Explorer switch commas across SakuraScript field quoting and IPC" {
    if (windows) return error.SkipZigTest;
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    const a = f.arena.allocator();
    var host: TestHost = .{ .dir = f.tmp.dir };
    const relay = @import("../relay.zig");
    const name = "ghost/A/ghost/master/docs/a, b.dic";
    try f.tmp.dir.writeFile(testing.io, .{ .sub_path = name, .data = "dictionary" });
    const real = try f.tmp.dir.realPathFileAlloc(testing.io, name, a);
    for ([_]Bytes{
        \\\![open,file,explorer.exe,"/select,""docs\a, b.dic"""]
        ,
        \\\![open,file,explorer.exe,/select,"docs\a, b.dic"]
        ,
        \\\![open,file,explorer.exe,/e,/select,"docs\a, b.dic"]
        ,
    }) |source| {
        const script = try @import("../sakura.zig").parse(a, source);
        const req = Request.parse(script[0].args) orelse return error.MissingRequest;
        const received = try relay.decode(Request, a, try relay.encode(a, req));
        try testing.expect(try f.context.run(a, received, &host));
        try testing.expectEqual(.reveal, host.opened.?.kind);
        try testing.expectEqualStrings(real, host.opened.?.path);
    }
}

test "desktop actions in restricted mode discard refused, stale and replaced targets instead of caching approval" {
    var f: Fixture = undefined;
    try f.init();
    defer f.deinit();
    f.context.permission_mode = .restricted;
    const a = f.arena.allocator();
    var host: TestHost = .{ .dir = f.tmp.dir };
    try testing.expect(!try f.context.run(a, Request.jump("https://example.org/").?, &host));
    const shortcut = Request.parse(&.{ "create", "shortcut" }).?;
    try testing.expect(!try f.context.run(a, shortcut, &host));
    try testing.expect(host.launched == null);
    host.choice = .accept;
    try testing.expect(try f.context.run(a, shortcut, &host));
    try testing.expectEqual(Mode.shortcut, host.launched.?.mode);
    try testing.expectEqualStrings(f.context.root, host.launched.?.value);
    const shell = Request.parse(&.{ "open", "explorer", "shell", "Daylight" }).?;
    try testing.expect(try f.context.run(a, shell, &host));
    try testing.expectEqualStrings(try f.tmp.dir.realPathFileAlloc(testing.io, "ghost/A/shell/day", a), host.launched.?.value);
    const named = Request.parse(&.{ "open", "explorer", "ghost", "Emily/Phase4" }).?;
    try testing.expect(try f.context.run(a, named, &host));
    try testing.expectEqualStrings(f.context.root, host.launched.?.value);
    host.launched = null;
    host.choice = .replace;
    try testing.expectError(error.StaleSelection, f.context.run(a, Request.jump("file:///descript.txt").?, &host));
    try testing.expect(host.launched == null);
    try testing.expectError(error.PackageNotFound, f.context.resolve(a, named));
}
