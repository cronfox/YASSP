const std = @import("std");
const t = @import("live_types.zig");
const protocol = @import("protocol.zig");
const charset = @import("charset.zig");
const ghost = @import("ghost.zig");
const catalog = @import("explorer/catalog.zig");
const live = @import("explorer/live.zig");
const ipc = @import("ipc.zig");
const wrapper = @import("wrapper.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const testing = std.testing;
const messages = @import("messages.zig");
const eql = std.ascii.eqlIgnoreCase;
const path = std.fs.path;

fn safeSelector(value: Bytes) bool {
    if (value.len == 0 or std.mem.findAny(u8, value, "/\\:") != null or
        value[value.len - 1] == '.' or value[value.len - 1] == ' ') return false;
    for (value) |c| if (std.ascii.isControl(c)) return false;
    return std.unicode.utf8ValidateSlice(value);
}

const Selector = union(enum) { script: Bytes, menu: Bytes };
const Module = struct { root: Bytes, dll: Bytes, sender: Bytes };

// Never treat a script selector as a path. Both routes start from the same
// no-follow inventory, including grouped installations. findModule checks the
// explicit filename and each of its child components.
fn resolve(io: Io, a: Allocator, base: Bytes, selector: Selector) !?Module {
    if (!path.isAbsolute(base)) return null;
    if (path.sep != '\\' and std.mem.findScalar(u8, base, '\\') != null) return null;
    switch (selector) {
        .script => |name| if (!safeSelector(name)) return null,
        .menu => |root| if (!path.isAbsolute(root)) return null,
    }
    var found: ?Module = null;
    for (try catalog.list(io, a, base, .plugin, "")) |entry| {
        const pack = entry.pack;
        switch (selector) {
            .script => |name| if (!eql(name, entry.id) and !eql(name, pack.name) and !eql(name, pack.folder)) continue,
            .menu => |root| if (!std.mem.eql(u8, root, pack.path)) continue,
        }
        if (!safeSelector(pack.folder)) continue;
        const dll = ghost.findModule(io, a, "plugin", pack.path) catch |err| switch (@as(anyerror, err)) {
            error.FileNotFound,
            error.NotDir,
            error.AccessDenied,
            error.PermissionDenied,
            error.SymLinkLoop,
            error.NoModule,
            error.UnsafePath,
            error.InvalidFileType,
            error.AmbiguousPath,
            error.NameTooLong,
            => continue,
            else => return err,
        };
        const ext = path.extension(dll);
        if (!eql(ext, ".so") and !eql(ext, ".dll") and !eql(ext, ".dylib")) continue;
        // Don't let enumeration order decide which code runs.
        if (found != null) return null;
        found = .{ .root = pack.path, .dll = dll, .sender = if (safeSelector(entry.id)) entry.id else pack.folder };
    }
    return found;
}

fn menuDirective(a: Allocator, info: t.Identity, sender: Bytes) !t.Directive {
    var handles: std.ArrayList(u8) = .empty;
    var scope: u32 = 0;
    // Windows are sorted by scope. Bound sparse, script-selected indices
    // just as for SHIORI hwnd, but use PLUGIN's zero for missing windows.
    for (info.handles) |pair| {
        if (pair.scope > std.math.maxInt(u16)) break;
        while (scope < pair.scope) : (scope += 1) try handles.appendSlice(a, "0\x01");
        try handles.print(a, "{d}\x01", .{pair.shell});
        scope += 1;
    }
    const windows = if (handles.items.len == 0) "0" else handles.items[0 .. handles.items.len - 1];
    return .{
        .kind = .raise,
        .plugin = true,
        .id = "OnMenuExec",
        .target = sender,
        .refs = try a.dupe(Bytes, &.{ windows, info.name, info.shell.name, info.id, info.root }),
    };
}

fn field(value: Bytes) !Bytes {
    if (std.mem.findAny(u8, value, "\r\n\x00") != null) return error.InvalidHeader;
    return value;
}

fn request(a: Allocator, sender: Bytes, d: t.Directive, encoding: Bytes) !Bytes {
    var buf: std.ArrayList(u8) = .empty;
    const method: Bytes = if (d.kind == .notify) "NOTIFY" else "GET";
    try buf.print(a, "{s} PLUGIN/2.0\r\nID: {s}\r\nCharset: {s}\r\nSender: {s}\r\n", .{
        method, try field(d.id), encoding, try field(sender),
    });
    for (d.refs, 0..) |ref, i| try buf.print(a, "Reference{d}: {s}\r\n", .{ i, try field(ref) });
    try buf.appendSlice(a, "\r\n");
    return charset.encode(a, buf.items, encoding);
}

const default_encoding = "Shift_JIS";
const version_request = "GET PLUGIN/2.0\r\nID: version\r\nCharset: " ++ default_encoding ++ "\r\n\r\n";

fn versionCharset(a: Allocator, raw: Bytes) !Bytes {
    const msg = try protocol.parse(a, raw);
    if (msg.protocol != .plugin or msg.status == null) return error.InvalidPluginResponse;
    const label = std.mem.trim(u8, msg.get("Charset") orelse default_encoding, " \t");
    _ = try charset.decode(a, "", label);
    return label;
}

fn eventRefs(a: Allocator, refs: []const messages.Indexed, encoding: Bytes) ![]const ?Bytes {
    var count: usize = 0;
    for (refs) |ref| {
        const index = ref.index orelse return error.ReferenceOutOfRange;
        if (index > std.math.maxInt(u16)) return error.ReferenceOutOfRange;
        count = @max(count, @as(usize, @intCast(index)) + 1);
    }
    const result = try a.alloc(?Bytes, count);
    @memset(result, null);
    for (refs) |ref| {
        const index: usize = @intCast(ref.index.?);
        if (result[index] == null) result[index] = try charset.decode(a, ref.value, encoding);
    }
    return result;
}

fn forOrigin(info: t.Identity, target: Bytes) bool {
    return target.len == 0 or eql(target, "__SYSTEM_ALL_GHOST__") or eql(target, "system_any") or
        eql(target, info.id) or std.mem.eql(u8, target, info.name) or std.mem.eql(u8, target, info.sakura);
}

const Instance = struct {
    client: ipc.Client,
    encoding: Bytes,
    dll: Bytes,

    fn start(io: Io, gpa: Allocator, a: Allocator, exe: Bytes, dll: Bytes, wine: wrapper.Wine) !Instance {
        var client = try wrapper.spawn(io, gpa, a, exe, "plugin", dll, wine);
        errdefer client.close(io);
        const version = try client.call(io, a, .request, version_request);
        if (version.kind == .failure) return error.ChildRequestFailed;
        const label = try versionCharset(a, version.payload);
        const owned = try gpa.dupe(u8, dll);
        errdefer gpa.free(owned);
        return .{ .client = client, .encoding = try gpa.dupe(u8, label), .dll = owned };
    }

    fn close(self: *Instance, io: Io, gpa: Allocator) void {
        self.client.close(io);
        gpa.free(self.encoding);
        gpa.free(self.dll);
    }
};

/// Key by installed root so disabling still unloads the wrapper if its
/// descriptor changed or the package has already disappeared.
pub const Plugins = struct {
    dispatcher: ?t.Dispatcher = null,
    wine_prefix: ?Bytes = null,
    developer: bool = false,
    instances: std.StringHashMapUnmanaged(Instance) = .empty,

    pub fn deinit(self: *Plugins, io: Io, gpa: Allocator) void {
        var it = self.instances.iterator();
        while (it.next()) |entry| {
            entry.value_ptr.close(io, gpa);
            gpa.free(entry.key_ptr.*);
        }
        self.instances.deinit(gpa);
        self.* = .{};
    }

    pub fn unload(self: *Plugins, io: Io, gpa: Allocator, root: Bytes) void {
        const dead = self.instances.fetchRemove(root) orelse return;
        var old = dead.value;
        old.close(io, gpa);
        gpa.free(dead.key);
    }

    fn instance(self: *Plugins, io: Io, gpa: Allocator, a: Allocator, exe: Bytes, base: Bytes, module: Module) !*Instance {
        if (self.instances.getPtr(module.root)) |active| {
            if (std.mem.eql(u8, active.dll, module.dll)) return active;
            self.unload(io, gpa, module.root);
        }
        const key = try gpa.dupe(u8, module.root);
        errdefer gpa.free(key);
        var active = try Instance.start(io, gpa, a, exe, module.dll, .{ .prefix = self.wine_prefix, .profile = base });
        errdefer active.close(io, gpa);
        const entry = try self.instances.getOrPut(gpa, key);
        entry.value_ptr.* = active;
        return entry.value_ptr;
    }

    pub fn send(self: *Plugins, io: Io, gpa: Allocator, a: Allocator, exe: Bytes, base: Bytes, info: t.Identity, d: t.Directive) !?Bytes {
        if (d.external or !d.plugin or (d.kind != .raise and d.kind != .notify) or d.id.len == 0) return null;
        const module = try resolve(io, a, base, .{ .script = d.target orelse return null }) orelse return null;
        return self.invoke(io, gpa, a, exe, base, info, module, d);
    }

    pub fn menu(self: *Plugins, io: Io, gpa: Allocator, a: Allocator, exe: Bytes, base: Bytes, info: t.Identity, root: Bytes) !?Bytes {
        const module = try resolve(io, a, base, .{ .menu = root }) orelse return error.PluginNotFound;
        return self.invoke(io, gpa, a, exe, base, info, module, null);
    }

    fn invoke(self: *Plugins, io: Io, gpa: Allocator, a: Allocator, exe: Bytes, base: Bytes, info: t.Identity, module: Module, script: ?t.Directive) !?Bytes {
        const settings = try live.pluginSettings(io, a, base, module.root);
        if (!settings.enabled) {
            self.unload(io, gpa, module.root);
            if (script == null) return error.PluginDisabled;
            return null;
        }
        const d = script orelse try menuDirective(a, info, module.sender);
        if (self.developer and settings.logging) {
            // IDs, references, sender names and replies can contain private data.
            const action: Bytes = if (script == null) "OnMenuExec" else if (d.kind == .notify) "NOTIFY" else "GET";
            std.debug.print("PLUGIN {s} {s}\n", .{ path.basename(module.root), action });
        }
        const active = try self.instance(io, gpa, a, exe, base, module);
        const wire = try request(a, info.name, d, active.encoding);
        const reply = active.client.call(io, a, .request, wire) catch |err| {
            self.unload(io, gpa, module.root);
            return err;
        };
        if (reply.kind == .failure) return error.ChildRequestFailed;
        return self.response(a, info, d, active.encoding, reply.payload);
    }

    fn response(self: *Plugins, a: Allocator, info: t.Identity, d: t.Directive, fallback: Bytes, raw: Bytes) !?Bytes {
        if (d.kind != .raise) return null;
        const msg = try protocol.parse(a, raw);
        if (msg.protocol != .plugin or msg.status != 200) return null;
        var encoding: ?Bytes = null;
        var target: ?Bytes = null;
        for (msg.headers) |h| {
            if (eql(h.name, "Charset")) {
                if (encoding != null) return null;
                encoding = h.value;
            } else if (eql(h.name, "Target")) {
                if (target != null) return null;
                target = h.value;
            }
        }
        const label = encoding orelse fallback;
        if (target) |value| if (!forOrigin(info, try charset.decode(a, value, label))) return null;
        const event = msg.get("Event") orelse "";
        if (event.len != 0 and self.dispatcher != null) {
            const reply = (try messages.interpret(a, msg)).plugin_response;
            const notify = for (reply.event_options) |option| {
                if (eql(option, "notify")) break true;
            } else false;
            const answer = try self.dispatcher.?.send(a, .{
                .sender = d.target.?,
                .sender_type = "external,plugin",
                .external = true,
                .id = try charset.decode(a, event, label),
                .refs = try eventRefs(a, reply.references, label),
                .notify = notify,
            });
            if (answer.script) |played| if (!notify and played.len != 0) return null;
        }
        const script = msg.get("Script") orelse return null;
        if (script.len == 0) return null;
        return try charset.decode(a, script, label);
    }
};

const raised: t.Directive = .{ .kind = .raise, .id = "OnTest", .target = "stamps", .plugin = true };

const caller: t.Identity = .{
    .name = "Ghostあ",
    .sakura = "Sakura",
    .id = "ghost-id",
    .shell = .{ .name = "", .path = "" },
    .balloon = .{ .name = "", .path = "" },
};

test "resident plugin: GET and NOTIFY identify the Ghost, preserve empty and late references and negotiate encoding" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var d: t.Directive = .{ .kind = .raise, .plugin = true, .target = "stamp", .id = "OnStamp", .refs = &.{ "あ", "", "2", "3", "4", "5", "6", "7", "8", "9", "a:b" } };
    const encoding = try versionCharset(a, "PLUGIN/2.0 200 OK\r\nValue: 1.0\r\nCharset: UTF-8\r\n\r\n");
    const get = try protocol.parse(a, try request(a, caller.name, d, encoding));
    try testing.expectEqual(.plugin, get.protocol);
    try testing.expectEqualStrings("GET", get.method.?);
    try testing.expectEqualStrings("OnStamp", get.get("ID").?);
    try testing.expectEqualStrings("Ghostあ", get.get("Sender").?);
    try testing.expectEqualStrings("UTF-8", get.get("Charset").?);
    try testing.expectEqualStrings("あ", get.get("Reference0").?);
    try testing.expectEqualStrings("", get.get("Reference1").?);
    try testing.expectEqualStrings("a:b", get.get("Reference10").?);
    d.kind = .notify;
    const legacy = try versionCharset(a, "PLUGIN/2.0 204 No Content\r\n\r\n");
    const notify = try protocol.parse(a, try request(a, caller.name, d, legacy));
    try testing.expectEqualStrings("NOTIFY", notify.method.?);
    try testing.expectEqualStrings("Shift_JIS", notify.get("Charset").?);
    try testing.expectEqualStrings("Ghost\x82\xa0", notify.get("Sender").?);
    try testing.expectEqualStrings("\x82\xa0", notify.get("Reference0").?);
    d.refs = &.{"x\r\nID: Injected"};
    try testing.expectError(error.InvalidHeader, request(a, caller.name, d, encoding));
}

test "resident plugin: only a successful GET for the caller can return a UTF-8 Script" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var plugins: Plugins = .{};
    defer plugins.deinit(testing.io, testing.allocator);
    const raw = "PLUGIN/2.0 200 OK\r\nCharset: Shift_JIS\r\nTarget: Ghost\x82\xa0\r\nScript: \\0\x82\xa0\\e\r\n\r\n";
    var notified = raised;
    notified.kind = .notify;
    try testing.expectEqualStrings("\\0あ\\e", (try plugins.response(a, caller, raised, "UTF-8", raw)).?);
    try testing.expect(try plugins.response(a, caller, notified, "UTF-8", raw) == null);
    try testing.expectEqualStrings("default", (try plugins.response(a, caller, raised, "UTF-8", "PLUGIN/2.0 200 OK\r\nScript: default\r\n\r\n")).?);
    for ([_]Bytes{
        "PLUGIN/2.0 200 OK\r\nTarget: Other\r\nScript: wrong\r\n\r\n",
        "PLUGIN/2.0 200 OK\r\nTarget: ghost-id\r\nTarget: Other\r\nScript: wrong\r\n\r\n",
        "PLUGIN/2.0 200 OK\r\nValue: not script\r\n\r\n",
        "PLUGIN/2.0 204 No Content\r\nScript: wrong\r\n\r\n",
        "SHIORI/3.0 200 OK\r\nScript: wrong\r\n\r\n",
    }) |reply| try testing.expect(try plugins.response(a, caller, raised, "UTF-8", reply) == null);
}

test "resident plugin: dispatch external events to the origin before using the fallback script" {
    const Recipient = struct {
        got: ?t.Event = null,

        fn receive(ctx: *anyopaque, _: Allocator, event: t.Event) !t.Answer {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.got = event;
            if (event.notify) return .{};
            return .{ .status = 200, .script = "\\0handled\\e", .external = event.external };
        }
    };
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var recipient: Recipient = .{};
    var plugins: Plugins = .{ .dispatcher = .{ .context = &recipient, .call = Recipient.receive } };
    defer plugins.deinit(testing.io, testing.allocator);
    const response = "PLUGIN/2.0 200 OK\r\nEvent: OnStamp\r\nReference2: \x82\xa0\r\nReference0: \r\nScript: fallback\r\n";
    try testing.expect(try plugins.response(a, caller, raised, "Shift_JIS", response ++ "Target: Other\r\n\r\n") == null);
    try testing.expect(recipient.got == null);
    try testing.expect(try plugins.response(a, caller, raised, "Shift_JIS", response ++ "Target: ghost-id\r\n\r\n") == null);
    const event = recipient.got.?;
    try testing.expect(event.external);
    try testing.expectEqualStrings("external,plugin", event.sender_type);
    try testing.expectEqualStrings("OnStamp", event.id);
    try testing.expectEqualStrings("", event.refs[0].?);
    try testing.expect(event.refs[1] == null);
    try testing.expectEqualStrings("あ", event.refs[2].?);
    try testing.expectEqualStrings("fallback", (try plugins.response(a, caller, raised, "Shift_JIS", response ++ "EventOption: notify\r\n\r\n")).?);
    try testing.expect(recipient.got.?.notify);
}

fn fixture(dir: Io.Dir, comptime folder: Bytes, descriptor: Bytes) !void {
    try dir.createDirPath(testing.io, folder);
    try dir.writeFile(testing.io, .{ .sub_path = folder ++ "/descript.txt", .data = descriptor });
}

test "resident plugin: menu identifies current shell and sparse native HWNDs without borrowing a temporary list" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var info = caller;
    info.root = "/profile/ghost/one";
    info.shell.name = "Summer";
    info.handles = &.{
        .{ .scope = 0, .shell = 42, .balloon = 77 },
        .{ .scope = 2, .shell = 21, .balloon = 88 },
    };
    const d = try menuDirective(a, info, "chosen");
    const get = try protocol.parse(a, try request(a, info.name, d, "UTF-8"));
    try testing.expectEqualStrings("GET", get.method.?);
    try testing.expectEqualStrings("OnMenuExec", get.get("ID").?);
    try testing.expectEqualStrings("42\x010\x0121", get.get("Reference0").?);
    try testing.expectEqualStrings("Ghostあ", get.get("Reference1").?);
    try testing.expectEqualStrings("Summer", get.get("Reference2").?);
    try testing.expectEqualStrings("ghost-id", get.get("Reference3").?);
    try testing.expectEqualStrings("/profile/ghost/one", get.get("Reference4").?);
}

test "resident plugin: grouped menu selection is exact; disabling stops script calls and ambiguous names never run" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const grouped = "groups/Other/plugin/stamps";
    const descriptor = "type,plugin\nname,Tools\nid,stamps\nfilename,stamp.so\n";
    try fixture(tmp.dir, grouped, descriptor);
    try tmp.dir.writeFile(io, .{ .sub_path = grouped ++ "/stamp.so", .data = "not an engine" });
    const selected = try tmp.dir.realPathFileAlloc(io, grouped, a);
    var plugins: Plugins = .{};
    defer plugins.deinit(io, testing.allocator);
    try testing.expectError(error.InvalidModule, plugins.send(io, testing.allocator, a, "", base, caller, raised));
    try live.setPlugin(io, a, base, selected, false, false);
    try testing.expect(try plugins.send(io, testing.allocator, a, "", base, caller, raised) == null);
    try testing.expectError(error.PluginDisabled, plugins.menu(io, testing.allocator, a, "", base, caller, selected));
    try fixture(tmp.dir, "plugin/stamps", descriptor);
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/stamps/stamp.so", .data = "other" });
    try testing.expect(try plugins.send(io, testing.allocator, a, "", base, caller, raised) == null);
    try testing.expectError(error.PluginNotFound, plugins.menu(io, testing.allocator, a, "", base, caller, "stamps"));
    const dll = try path.join(a, &.{ selected, "stamp.so" });
    try testing.expectError(error.PluginNotFound, plugins.menu(io, testing.allocator, a, "", base, caller, dll));
    const original = try tmp.dir.realPathFileAlloc(io, "plugin/stamps", a);
    try testing.expectError(error.InvalidModule, plugins.menu(io, testing.allocator, a, "", base, caller, original));
}

test "resident plugin: select installed id, name or folder only; refuse external directives before loading" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "plugin/stamps", "charset,Shift_JIS\nID,abc-123\nname,\x82\xa0\nfilename,bin\\stamp.dll\n");
    try tmp.dir.createDirPath(io, "plugin/stamps/bin");
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/stamps/bin/stamp.dll", .data = "not an engine" });
    const module = try std.fs.path.join(a, &.{ base, "plugin", "stamps", "bin", "stamp.dll" });
    for ([_]Bytes{ "ABC-123", "あ", "stamps" }) |selector| {
        try testing.expectEqualStrings(module, (try resolve(io, a, base, .{ .script = selector })).?.dll);
    }
    try fixture(tmp.dir, "plugin/notplugin", "type,ghost\nfilename,ghost.dll\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/notplugin/ghost.dll", .data = "" });
    try fixture(tmp.dir, "plugin/escape", "filename,../stamps/bin/stamp.dll\n");
    try fixture(tmp.dir, "plugin/missing", "name,missing\n");
    try fixture(tmp.dir, "plugin/evil", "name,../stamps\nid,file:stamps\nfilename,evil.so\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/evil/evil.so", .data = "" });
    for ([_]Bytes{ "", ".", "..", "../stamps", "file:stamps", "stamps/bin/stamp.dll", "stamps\\bin", "stamp.dll", module, "notplugin", "escape", "missing" }) |selector| {
        try testing.expect(try resolve(io, a, base, .{ .script = selector }) == null);
    }
    var plugins: Plugins = .{};
    defer plugins.deinit(io, testing.allocator);
    var d = raised;
    d.external = true;
    try testing.expect(try plugins.send(io, testing.allocator, a, "", base, caller, d) == null);
    d.kind = .notify;
    try testing.expect(try plugins.send(io, testing.allocator, a, "", base, caller, d) == null);
    d.external = false;
    try testing.expectError(error.InvalidModule, plugins.send(io, testing.allocator, a, "", base, caller, d));
}

test "resident plugin: resolve mixed-case installations and reject ambiguous profile components" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const descriptor = "id,stamp-id\nname,Stamps\nfilename,stamp.dll\n";
    try tmp.dir.createDirPath(io, "PLUGIN/Pack");
    try tmp.dir.writeFile(io, .{ .sub_path = "PLUGIN/Pack/DESCRIPT.TXT", .data = descriptor });
    try tmp.dir.writeFile(io, .{ .sub_path = "PLUGIN/Pack/Stamp.DLL", .data = "" });
    const expected = try path.join(a, &.{ base, "PLUGIN", "Pack", "Stamp.DLL" });
    const module = try resolve(io, a, base, .{ .script = "stamp-id" }) orelse return error.MissingPlugin;
    try testing.expectEqualStrings(expected, module.dll);

    // An exact lowercase match must not shadow a second folded spelling.
    try fixture(tmp.dir, "PLUGIN/Pack", descriptor);
    try testing.expect(try resolve(io, a, base, .{ .script = "stamp-id" }) == null);
    try fixture(tmp.dir, "plugin/Other", descriptor);
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/Other/stamp.dll", .data = "" });
    try testing.expect(try resolve(io, a, base, .{ .script = "Other" }) == null);
}

test "resident plugin: do not follow symlinks at any package boundary" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try fixture(tmp.dir, "outside/pack", "name,linked\nid,plugin-id\nfilename,test.so\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "outside/pack/test.so", .data = "" });
    try tmp.dir.symLink(io, "outside", "plugin", .{ .is_directory = true });
    try testing.expect(try resolve(io, a, base, .{ .script = "pack" }) == null);
    try tmp.dir.deleteFile(io, "plugin");
    try tmp.dir.createDirPath(io, "plugin/descriptor");
    try tmp.dir.symLink(io, "../outside/pack", "plugin/pack", .{ .is_directory = true });
    try tmp.dir.symLink(io, "../../outside/pack/descript.txt", "plugin/descriptor/descript.txt", .{});
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/descriptor/test.so", .data = "" });
    try fixture(tmp.dir, "plugin/library", "filename,test.so\n");
    try tmp.dir.symLink(io, "../../outside/pack/test.so", "plugin/library/test.so", .{});
    for ([_]Bytes{ "pack", "descriptor", "library" }) |selector| try testing.expect(try resolve(io, a, base, .{ .script = selector }) == null);
}

test "resident plugin: POSIX profile backslashes cannot redirect module resolution into a different installation" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try fixture(tmp.dir, "a\\b/plugin/example", "name,Example\nid,test-id\nfilename,local.so\n");
    try fixture(tmp.dir, "a/b/plugin/example", "filename,other.so\n");
    try tmp.dir.writeFile(io, .{ .sub_path = "a/b/plugin/example/other.so", .data = "" });
    const base = try tmp.dir.realPathFileAlloc(io, "a\\b", a);
    try testing.expect(try resolve(io, a, base, .{ .script = "test-id" }) == null);
}
