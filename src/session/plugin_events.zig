const std = @import("std");
const t = @import("../live_types.zig");
const history = @import("../app/history.zig");
const protocol = @import("../protocol.zig");
const charset = @import("../charset.zig");
const ghost = @import("../ghost.zig");
const catalog = @import("../explorer/catalog.zig");
const live = @import("../explorer/live.zig");
const ipc = @import("../ipc.zig");
const wrapper = @import("../wrapper.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const testing = std.testing;
const messages = @import("../protocol/messages.zig");
const eql = std.ascii.eqlIgnoreCase;
const path = std.fs.path;

fn safeSelector(value: Bytes) bool {
    if (value.len == 0 or std.mem.findAny(u8, value, "/\\:") != null or
        value[value.len - 1] == '.' or value[value.len - 1] == ' ') return false;
    for (value) |c| if (std.ascii.isControl(c)) return false;
    return std.unicode.utf8ValidateSlice(value);
}

const Selector = union(enum) { script: Bytes, menu: Bytes };
const Module = struct { root: Bytes, dll: Bytes, sender: Bytes, name: Bytes, id: Bytes };
pub const Script = struct { text: Bytes, sender: Bytes, notranslate: bool, external: bool };
const Result = union(enum) {
    done,
    failure: struct {
        reason: Bytes,
        target: Bytes,
        name: Bytes = "",

        // A plugin descriptor need not use the calling Ghost's code page.
        // Omitting just Reference1 is preferable to losing the entire event.
        pub fn forRecipient(self: @This(), encoding: Bytes) !?Bytes {
            for ([_]Bytes{ self.target, self.name }) |value| {
                if (value.len == 0 or std.mem.findAny(u8, value, "\r\n\x00") != null) continue;
                charset.check(value, encoding) catch |err| switch (err) {
                    error.UnrepresentableCharacter => continue,
                    else => return err,
                };
                return value;
            }
            return null;
        }
    },
    script: Script,

    fn failed(reason: Bytes, target: Bytes) Result {
        return .{ .failure = .{ .reason = reason, .target = target } };
    }
};

// A wrapper/transport failure has no PLUGIN status. Keep diagnostics (paths,
// OS errors, etc.) out of SHIORI and retain native menu error reporting.
fn callFailure(err: anyerror, recipient: ?Bytes) anyerror!Result {
    const target = recipient orelse return err;
    return switch (err) {
        error.OutOfMemory, error.Canceled => err,
        error.Timeout, error.TimedOut => Result.failed("408", target),
        else => Result.failed("500", target),
    };
}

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
    const random = selector == .script and eql(selector.script, "random");
    const latest = selector == .script and eql(selector.script, "lastinstalled");
    var installed: i64 = 0;
    var choices: usize = 0;
    var generator: std.Random.DefaultPrng = undefined;
    var found: ?Module = null;
    for (try catalog.list(io, a, base, .plugin, "")) |entry| {
        const pack = entry.pack;
        switch (selector) {
            .script => |name| if (!random and !latest and !eql(name, entry.id) and !eql(name, pack.name) and !eql(name, pack.folder)) continue,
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
        if (random) {
            choices += 1;
            if (choices == 2) {
                var seed: u64 = undefined;
                io.random(std.mem.asBytes(&seed));
                generator = .init(seed);
            }
            if (choices > 1 and generator.random().uintLessThan(usize, choices) != 0) continue;
        } else if (latest) {
            if (found) |current| {
                if (entry.installed < installed or (entry.installed == installed and std.mem.lessThan(u8, pack.path, current.root))) continue;
            }
            installed = entry.installed;
        } else if (found != null) return null; // Ambiguous explicit name.
        found = .{
            .root = pack.path,
            .dll = dll,
            .name = pack.name,
            .id = entry.id,
            .sender = if (safeSelector(entry.id)) entry.id else if (pack.name.len > 0) try field(pack.name) else pack.folder,
        };
    }
    return found;
}

// Include the descriptor even when the resolved filename did not change:
// a new package may reuse both the directory and an existing binary.
fn snapshot(io: Io, a: Allocator, module: Module) !live.PluginImage {
    const dir = try Io.Dir.openDirAbsolute(io, module.root, .{ .iterate = true, .follow_symlinks = false });
    defer dir.close(io);
    const bytes = try @import("../library.zig").descriptor(io, a, dir);
    defer a.free(bytes);
    var descriptor: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &descriptor, .{});
    const stat = try Io.Dir.cwd().statFile(io, module.dll, .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.UnsafePath;
    return .{
        .dll = module.dll,
        .stamp = .{
            .directory = @bitCast((try dir.stat(io)).inode),
            .descriptor = descriptor,
            .inode = @bitCast(stat.inode),
            .size = stat.size,
            .mtime_ns = stat.mtime.nanoseconds,
        },
    };
}

pub fn menuImage(io: Io, a: Allocator, base: Bytes, root: Bytes, key: t.RecentKey) !?live.PluginImage {
    const module = try resolve(io, a, base, .{ .menu = root }) orelse return null;
    if (!key.matches(io, .{ .path = module.root, .name = module.name, .plugin_id = module.id })) return null;
    if (!(try live.pluginSettings(io, a, base, module.root)).enabled) return null;
    const image = try snapshot(io, a, module);
    return if (image.stamp.directory == key.inode) image else null;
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
    image: live.PluginImage,

    fn start(io: Io, gpa: Allocator, a: Allocator, exe: Bytes, image: live.PluginImage, wine: wrapper.Wine) !Instance {
        var client = try wrapper.spawn(io, gpa, a, exe, "plugin", image.dll, wine);
        errdefer client.close(io);
        const version = try client.call(io, a, .request, version_request);
        if (version.kind == .failure) return error.ChildRequestFailed;
        const label = try versionCharset(a, version.payload);
        var owned = image;
        owned.dll = try gpa.dupe(u8, image.dll);
        errdefer gpa.free(owned.dll);
        return .{ .client = client, .encoding = try gpa.dupe(u8, label), .image = owned };
    }

    fn close(self: *Instance, io: Io, gpa: Allocator) void {
        self.client.close(io);
        gpa.free(self.encoding);
        gpa.free(self.image.dll);
    }
};

/// Key by installed root so disabling still unloads the wrapper if its
/// descriptor changed or the package has already disappeared.
pub const Plugins = struct {
    activity: ?struct {
        context: *anyopaque,
        record: *const fn (*anyopaque, Allocator, history.Entry) anyerror!void,
    } = null,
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

    fn instance(self: *Plugins, io: Io, gpa: Allocator, a: Allocator, exe: Bytes, base: Bytes, module: Module, image: live.PluginImage) !*Instance {
        if (self.instances.getPtr(module.root)) |active| {
            if (active.image.same(image)) return active;
            self.unload(io, gpa, module.root);
        }
        const key = try gpa.dupe(u8, module.root);
        errdefer gpa.free(key);
        var active = try Instance.start(io, gpa, a, exe, image, .{ .prefix = self.wine_prefix, .profile = base });
        errdefer active.close(io, gpa);
        const entry = try self.instances.getOrPut(gpa, key);
        entry.value_ptr.* = active;
        return entry.value_ptr;
    }

    pub fn send(self: *Plugins, io: Io, gpa: Allocator, a: Allocator, exe: Bytes, base: Bytes, info: t.Identity, d: t.Directive) !Result {
        if (d.external or d.confidential or !d.plugin or (d.kind != .raise and d.kind != .notify) or d.id.len == 0) return .done;
        const selector = d.target orelse return .done;
        const module = (resolve(io, a, base, .{ .script = selector }) catch |err| return callFailure(err, selector)) orelse
            return Result.failed("notfound", selector);
        var result = try self.invoke(io, gpa, a, exe, base, info, module, d, null);
        if (result == .failure and !std.mem.eql(u8, module.sender, module.name)) result.failure.name = module.name;
        return result;
    }

    pub fn menu(self: *Plugins, io: Io, gpa: Allocator, a: Allocator, exe: Bytes, base: Bytes, info: t.Identity, root: Bytes, approved: live.PluginImage) !?Script {
        const module = try resolve(io, a, base, .{ .menu = root }) orelse return error.PluginNotFound;
        return switch (try self.invoke(io, gpa, a, exe, base, info, module, null, approved)) {
            .script => |script| script,
            else => null,
        };
    }

    fn invoke(self: *Plugins, io: Io, gpa: Allocator, a: Allocator, exe: Bytes, base: Bytes, info: t.Identity, module: Module, script: ?t.Directive, approved: ?live.PluginImage) !Result {
        const recipient = if (script != null) module.sender else null;
        const settings = live.pluginSettings(io, a, base, module.root) catch |err| return callFailure(err, recipient);
        if (!settings.enabled) {
            self.unload(io, gpa, module.root);
            if (script == null) return error.PluginDisabled;
            return Result.failed("disabled", module.sender);
        }
        const image = snapshot(io, a, module) catch |err| return callFailure(err, recipient);
        if (approved) |expected| if (!image.same(expected)) return error.StaleSelection;
        var d = script orelse try menuDirective(a, info, module.sender);
        // Use the resolved plugin identity, not a selector (possibly random)
        // or a slice into the interrupted program, as the response sender.
        d.target = module.sender;
        if (self.developer and settings.logging) {
            // IDs, references, sender names and replies can contain private data.
            const action: Bytes = if (script == null) "OnMenuExec" else if (d.kind == .notify) "NOTIFY" else "GET";
            std.debug.print("PLUGIN {s} {s}\n", .{ path.basename(module.root), action });
        }
        const active = self.instance(io, gpa, a, exe, base, module, image) catch |err| return callFailure(err, recipient);
        const wire = request(a, info.name, d, active.encoding) catch |err| return callFailure(err, recipient);
        const reply = active.client.call(io, a, .request, wire) catch |err| {
            self.unload(io, gpa, module.root);
            return callFailure(err, recipient);
        };
        if (reply.kind == .failure) return callFailure(error.ChildRequestFailed, recipient);
        return self.response(a, info, d, active.encoding, reply.payload, module) catch |err| switch (err) {
            error.InvalidPluginResponse => callFailure(err, recipient),
            else => err,
        };
    }

    fn response(self: *Plugins, a: Allocator, info: t.Identity, d: t.Directive, fallback: Bytes, raw: Bytes, module: Module) !Result {
        const msg = protocol.parse(a, raw) catch |err| {
            if (err == error.OutOfMemory) return err;
            return error.InvalidPluginResponse;
        };
        if (msg.protocol != .plugin or msg.status == null) return error.InvalidPluginResponse;
        // A valid 204 acknowledges the invocation even though the caller
        // still receives the non-200 status instead of a script.
        if (msg.status.? == 200 or msg.status.? == 204) {
            if (self.activity) |observer| try observer.record(observer.context, a, .{ .pack = .{ .path = module.root, .name = module.name }, .id = module.id });
        }
        if (msg.status.? != 200) return Result.failed(try a.print("{d}", .{msg.status.?}), d.target.?);
        if (d.kind != .raise) return .done;
        var encoding: ?Bytes = null;
        var target: ?Bytes = null;
        var external = d.external;
        for (msg.headers) |h| {
            if (eql(h.name, "Charset")) {
                if (encoding != null) return .done;
                encoding = h.value;
            } else if (eql(h.name, "Target")) {
                if (target != null) return .done;
                target = h.value;
            } else if (eql(h.name, "SecurityLevel") and !eql(h.value, "local")) {
                external = true;
            }
        }
        const label = encoding orelse fallback;
        if (target) |value| if (!forOrigin(info, try charset.decode(a, value, label))) return .done;
        const reply = (try messages.interpret(a, msg)).plugin_response;
        const event = reply.event orelse "";
        if (event.len != 0 and self.dispatcher != null) {
            const notify = for (reply.event_options) |option| {
                if (eql(option, "notify")) break true;
            } else false;
            const answer = try self.dispatcher.?.send(a, .{
                .sender = d.target.?,
                .sender_type = "external,plugin",
                .external = external,
                .id = try charset.decode(a, event, label),
                .refs = try eventRefs(a, reply.references, label),
                .notify = notify,
            });
            if (answer.script) |played| if (!notify and played.len != 0) return .done;
            external = external or answer.external;
        }
        const script = msg.get("Script") orelse return .done;
        if (script.len == 0) return .done;
        const notranslate = for (reply.script_options) |option| {
            if (eql(option, "notranslate")) break true;
        } else false;
        return .{ .script = .{ .text = try charset.decode(a, script, label), .sender = d.target.?, .notranslate = notranslate, .external = external } };
    }
};

const raised: t.Directive = .{ .kind = .raise, .id = "OnTest", .target = "stamps", .plugin = true };
const stamp: Module = .{ .name = "Stamps", .root = "/plugin/stamps", .dll = "/plugin/stamps/stamp.so", .sender = "stamps", .id = "stamps" };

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

test "resident plugin: both methods report PLUGIN status, not a script from a failed response" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var plugins: Plugins = .{};
    defer plugins.deinit(testing.io, testing.allocator);
    var d = raised;
    for ([_]bool{ false, true }) |notify| {
        d.kind = if (notify) .notify else .raise;
        const empty = try plugins.response(a, caller, d, "UTF-8", "PLUGIN/2.0 204 No Content\r\nScript: wrong\r\n\r\n", stamp);
        try testing.expectEqualStrings("204", empty.failure.reason);
        try testing.expectEqualStrings("stamps", empty.failure.target);
        const refused = try plugins.response(a, caller, d, "UTF-8", "PLUGIN/2.0 420 Refuse\r\nEvent: OnWrong\r\n\r\n", stamp);
        try testing.expectEqualStrings("420", refused.failure.reason);
    }
}

test "profile activity only records a successful plugin reply, by installed identity not request data" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    try fixture(tmp.dir, "plugin/stamps", "name,Labels\nid,urn:reader\nfilename,stamp.so\n");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "plugin/stamps/stamp.so", .data = "" });
    const base = try tmp.dir.realPathFileAlloc(testing.io, ".", a);
    const root = try tmp.dir.realPathFileAlloc(testing.io, "plugin/stamps", a);
    const module = (try resolve(testing.io, a, base, .{ .menu = root })).?;
    try testing.expect(try resolve(testing.io, a, base, .{ .script = "urn:reader" }) == null);
    try testing.expectEqualStrings("Labels", (try menuDirective(a, caller, module.sender)).target.?);
    var log: history.Store = .{};
    defer log.deinit(testing.allocator);
    var plugins: Plugins = .{ .activity = .{ .context = &log, .record = struct {
        fn record(ctx: *anyopaque, _: Allocator, entry: history.Entry) !void {
            const store: *history.Store = @ptrCast(@alignCast(ctx));
            _ = try store.use(testing.allocator, .plugin, entry);
        }
    }.record } };
    var d = raised;
    d.kind = .notify;
    d.refs = &.{"not an identity"};
    _ = try plugins.response(a, caller, d, "UTF-8", "PLUGIN/2.0 500 Error\r\n\r\n", module);
    try testing.expectEqual(0, log.view().plugin.len);
    _ = try plugins.response(a, caller, d, "UTF-8", "PLUGIN/2.0 204 No Content\r\n\r\n", module);
    const used = log.view().plugin[0];
    try testing.expectEqualStrings("Labels", used.pack.name);
    try testing.expectEqualStrings(root, used.pack.path);
    var props: @import("properties.zig").Properties = .{};
    defer props.deinit(testing.allocator);
    try props.activity.replace(testing.allocator, log.view());
    var player = @import("../player.zig").Player.init(testing.allocator, 0, 0);
    defer player.deinit();
    const vars = try props.variables(testing.io, a, caller, .{}, "", .{ .player = &player });
    try testing.expectEqualStrings("Labels", try @import("../sakura/translate.zig").expand(a, "%property[history.plugin(urn:reader).name]", vars));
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
    try testing.expectEqualStrings("\\0あ\\e", (try plugins.response(a, caller, raised, "UTF-8", raw, stamp)).script.text);
    try testing.expect(try plugins.response(a, caller, notified, "UTF-8", raw, stamp) == .done);
    const fallback = (try plugins.response(a, caller, raised, "UTF-8", "PLUGIN/2.0 200 OK\r\nScript: default\r\nScriptOption: notranslate\r\n\r\n", stamp)).script;
    try testing.expectEqualStrings("default", fallback.text);
    try testing.expect(fallback.notranslate);
    for ([_]Bytes{
        "PLUGIN/2.0 200 OK\r\nTarget: Other\r\nScript: wrong\r\n\r\n",
        "PLUGIN/2.0 200 OK\r\nTarget: ghost-id\r\nTarget: Other\r\nScript: wrong\r\n\r\n",
        "PLUGIN/2.0 200 OK\r\nValue: not script\r\n\r\n",
    }) |reply| try testing.expect(try plugins.response(a, caller, raised, "UTF-8", reply, stamp) == .done);
    try testing.expectError(error.InvalidPluginResponse, plugins.response(a, caller, raised, "UTF-8", "SHIORI/3.0 200 OK\r\nScript: wrong\r\n\r\n", stamp));
}

test "resident plugin: local events retain plugin attribution and can downgrade a fallback" {
    const Recipient = struct {
        got: ?t.Event = null,

        fn receive(ctx: *anyopaque, _: Allocator, event: t.Event) !t.Answer {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            self.got = event;
            if (event.notify) return .{};
            if (std.mem.eql(u8, event.id, "OnSilent")) return .{ .external = true };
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
    try testing.expect(try plugins.response(a, caller, raised, "Shift_JIS", response ++ "Target: Other\r\n\r\n", stamp) == .done);
    try testing.expect(recipient.got == null);
    try testing.expect(try plugins.response(a, caller, raised, "Shift_JIS", response ++ "Target: ghost-id\r\n\r\n", stamp) == .done);
    const event = recipient.got.?;
    try testing.expect(!event.external);
    try testing.expectEqualStrings("external,plugin", event.sender_type);
    try testing.expectEqualStrings("OnStamp", event.id);
    try testing.expectEqualStrings("", event.refs[0].?);
    try testing.expect(event.refs[1] == null);
    try testing.expectEqualStrings("あ", event.refs[2].?);
    try testing.expectEqualStrings("fallback", (try plugins.response(a, caller, raised, "Shift_JIS", response ++ "EventOption: notify\r\n\r\n", stamp)).script.text);
    try testing.expect(recipient.got.?.notify);
    const reply = try plugins.response(a, caller, raised, "UTF-8", "PLUGIN/2.0 200 OK\r\nEvent: OnSilent\r\nScript: after 204\r\n\r\n", stamp);
    try testing.expectEqualStrings("after 204", reply.script.text);
    try testing.expect(reply.script.external);
    try testing.expectEqualStrings("OnSilent", recipient.got.?.id);
    const limited = try plugins.response(a, caller, raised, "Shift_JIS", response ++ "SecurityLevel: external\r\nEventOption: notify\r\n\r\n", stamp);
    try testing.expect(recipient.got.?.external and limited.script.external);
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

test "recent menu plugin rejects descriptor and executable replacement between consent and dispatch" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const descriptor = "name,Tools\nid,stamps\nfilename,stamp.so\n";
    try fixture(tmp.dir, "plugin/stamps", descriptor);
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/stamps/stamp.so", .data = "not a module" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const root = try tmp.dir.realPathFileAlloc(io, "plugin/stamps", a);
    const key = t.RecentKey.capture(io, .{ .path = root, .name = "Tools", .plugin_id = "stamps" }).?;
    const image = (try menuImage(io, a, base, root, key)).?;
    var plugins: Plugins = .{};
    defer plugins.deinit(io, testing.allocator);
    try fixture(tmp.dir, "plugin/stamps", descriptor ++ "option,changed\n");
    try testing.expectError(error.StaleSelection, plugins.menu(io, testing.allocator, a, "", base, caller, root, image));
    try fixture(tmp.dir, "plugin/stamps", descriptor);
    try tmp.dir.rename("plugin/stamps/stamp.so", tmp.dir, "previous.so", io);
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/stamps/stamp.so", .data = "not a module" });
    try testing.expectError(error.StaleSelection, plugins.menu(io, testing.allocator, a, "", base, caller, root, image));
}

test "recent menu plugin evicts a cached wrapper on reinstall at the same path and ID" {
    const io = testing.io;
    const gpa = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(gpa);
    defer pool.deinit();
    const a = pool.allocator();
    const descriptor = "name,Tools\nid,stamps\nfilename,stamp.so\n";
    try fixture(tmp.dir, "plugin/stamps", descriptor);
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/stamps/stamp.so", .data = "not a module" });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const root = try tmp.dir.realPathFileAlloc(io, "plugin/stamps", a);
    var plugins: Plugins = .{};
    defer plugins.deinit(io, gpa);
    const pack = t.Pack{ .path = root, .name = "Tools", .plugin_id = "stamps" };
    var image = (try menuImage(io, a, base, root, t.RecentKey.capture(io, pack).?)).?;
    image.dll = try gpa.dupe(u8, image.dll);
    // A retired client makes erroneous reuse observable without ever
    // executing a plugin: sending to it would return ChildDisconnected.
    try plugins.instances.put(gpa, try gpa.dupe(u8, root), .{
        .image = image,
        .encoding = try gpa.dupe(u8, "UTF-8"),
        .client = .{ .child = undefined, .allocator = gpa, .ready = "", .ghost = false, .closing = true },
    });
    try tmp.dir.rename("plugin/stamps", tmp.dir, "previous", io);
    try fixture(tmp.dir, "plugin/stamps", descriptor);
    try tmp.dir.rename("previous/stamp.so", tmp.dir, "plugin/stamps/stamp.so", io);
    const replacement = (try menuImage(io, a, base, root, t.RecentKey.capture(io, pack).?)).?;
    try testing.expectError(error.InvalidModule, plugins.menu(io, gpa, a, "", base, caller, root, replacement));
    try testing.expectEqual(0, plugins.instances.count());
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
    try testing.expectEqualStrings("500", (try plugins.send(io, testing.allocator, a, "", base, caller, raised)).failure.reason);
    const stale = t.RecentKey.capture(io, .{ .name = "Tools", .path = selected, .plugin_id = "formerly" }).?;
    try testing.expect(try menuImage(io, a, base, selected, stale) == null);
    const key = t.RecentKey.capture(io, .{ .name = "Tools", .path = selected, .plugin_id = "stamps" }).?;
    const image = (try menuImage(io, a, base, selected, key)).?;
    try live.setPlugin(io, a, base, selected, false, false);
    try testing.expectEqualStrings("disabled", (try plugins.send(io, testing.allocator, a, "", base, caller, raised)).failure.reason);
    try testing.expectError(error.PluginDisabled, plugins.menu(io, testing.allocator, a, "", base, caller, selected, image));
    try fixture(tmp.dir, "plugin/stamps", descriptor);
    try tmp.dir.writeFile(io, .{ .sub_path = "plugin/stamps/stamp.so", .data = "other" });
    try testing.expectEqualStrings("notfound", (try plugins.send(io, testing.allocator, a, "", base, caller, raised)).failure.reason);
    try testing.expectError(error.PluginNotFound, plugins.menu(io, testing.allocator, a, "", base, caller, "stamps", image));
    const dll = try path.join(a, &.{ selected, "stamp.so" });
    try testing.expectError(error.PluginNotFound, plugins.menu(io, testing.allocator, a, "", base, caller, dll, image));
    const original = try tmp.dir.realPathFileAlloc(io, "plugin/stamps", a);
    const original_key = t.RecentKey.capture(io, .{ .name = "Tools", .path = original, .plugin_id = "stamps" }).?;
    const other = (try menuImage(io, a, base, original, original_key)).?;
    try testing.expectError(error.InvalidModule, plugins.menu(io, testing.allocator, a, "", base, caller, original, other));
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
    for ([_]Bytes{ "ABC-123", "あ", "stamps", "random", "lastinstalled" }) |selector| {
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
    try testing.expect(try plugins.send(io, testing.allocator, a, "", base, caller, d) == .done);
    d.kind = .notify;
    try testing.expect(try plugins.send(io, testing.allocator, a, "", base, caller, d) == .done);
    d.external = false;
    try testing.expectEqualStrings("500", (try plugins.send(io, testing.allocator, a, "", base, caller, d)).failure.reason);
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
