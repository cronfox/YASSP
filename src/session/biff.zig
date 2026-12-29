const std = @import("std");
const t = @import("../live_types.zig");
const Bytes = t.Bytes;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const testing = std.testing;
const Ghost = @import("../ghost.zig").Ghost;
const Owner = @import("../settings/user_info.zig").Owner;

const max_accounts = 32;
const Config = struct {
    provider: Bytes,
    accounts: []const struct {
        ghost: Bytes,
        ghost_name: Bytes = "",
        package_uuid: ?Bytes = null,
        owner: ?Owner = null,
        name: Bytes,
        id: Bytes,
    },
};
const Account = struct { owner: Owner, name: Bytes, id: Bytes };
const Grants = struct { provider: Bytes, accounts: []const Account };
const Counts = struct { count: u32, bytes: u64, new: u32 };

fn safeId(key: Bytes) bool {
    if (key.len == 0 or key.len > 64) return false;
    for (key) |c| if (!std.ascii.isAlphanumeric(c) and c != '-' and c != '_') return false;
    return true;
}

fn alias(name: Bytes, encoding: Bytes) bool {
    if (name.len == 0 or name.len > 128 or std.mem.findAny(u8, name, "\\%") != null) return false;
    for (name) |c| if (std.ascii.isControl(c)) return false;
    @import("../charset.zig").check(name, encoding) catch return false;
    return true;
}

/// Generate a candidate grant without contacting the provider or authorizing it.
pub fn writeConfig(io: Io, g: *const Ghost, provider: Bytes, id: Bytes, name: Bytes, out: *Io.Writer) !void {
    if (!safeId(provider) or !safeId(id) or !alias(name, g.charset) or g.name.len == 0) return error.InvalidMailAccount;
    const config: Config = .{ .provider = provider, .accounts = &.{.{
        .ghost = g.root,
        .ghost_name = g.name,
        .package_uuid = if (g.package_uuid) |*uuid| uuid else null,
        .owner = try Owner.current(io, g),
        .name = name,
        .id = id,
    }} };
    var json: std.json.Stringify = .{ .writer = out };
    try json.write(config);
    try out.writeByte('\n');
}

// The provider is a local snapshot producer, not a command, mailbox or URL.
// Neither its identifier nor its per-account keys come from SakuraScript.
fn read(comptime T: type, io: Io, a: Allocator, dir: Io.Dir, file_name: Bytes, limit: usize) !T {
    const stat = try dir.statFile(io, file_name, .{ .follow_symlinks = false });
    if (stat.kind != .file or stat.nlink != 1 or stat.size > limit) return error.InvalidSnapshot;
    const file = try dir.openFile(io, file_name, .{ .follow_symlinks = false });
    defer file.close(io);
    const opened = try file.stat(io);
    if (opened.kind != .file or opened.nlink != 1 or opened.inode != stat.inode or opened.size != stat.size)
        return error.InvalidSnapshot;
    const data = try a.alloc(u8, @as(usize, @intCast(opened.size)) + 1);
    const n = try file.readPositionalAll(io, data, 0);
    if (n != opened.size) return error.InvalidSnapshot;
    return std.json.parseFromSliceLeaky(T, a, data[0..n], .{});
}

pub const sender_type = "external,biff";

pub fn privateEvent(event: t.Event) bool {
    return event.confidential and std.mem.eql(u8, event.sender_type, sender_type);
}

pub fn protect(event: t.Event, private: bool) t.Event {
    if (!private) return event;
    var ev = event;
    ev.sender_type = sender_type;
    ev.external = true;
    ev.confidential = true;
    ev.notranslate = true;
    return ev;
}

fn send(a: Allocator, d: t.Dispatcher, id: Bytes, refs: []const ?Bytes) !bool {
    const answer = try d.send(a, protect(.{
        .id = id,
        .refs = refs,
        .notify = std.mem.eql(u8, id, "configuredbiffname"),
    }, true));
    return answer.script != null and answer.script.?.len != 0;
}

/// Only unprocessed grants survive a speaking response. Never buffer summaries
/// or prefetch another account, and never substitute a new grant on resume.
pub const Pending = struct {
    provider: Bytes,
    remaining: []const Account,
    begun: bool = false,

    pub fn own(self: Pending, a: Allocator) !Pending {
        const accounts = try a.alloc(Account, self.remaining.len);
        for (accounts, self.remaining) |*copy, original| copy.* = .{
            .owner = original.owner,
            .name = try a.dupe(u8, original.name),
            .id = try a.dupe(u8, original.id),
        };
        return .{ .provider = try a.dupe(u8, self.provider), .remaining = accounts, .begun = self.begun };
    }
};

pub const Provider = struct {
    io: Io,
    base: Bytes,
    ghost: *const Ghost,
    encoding: Bytes,

    fn grants(self: Provider, a: Allocator) !?Grants {
        if (!std.fs.path.isAbsolute(self.ghost.root)) return null;
        const dir = Io.Dir.openDirAbsolute(self.io, self.base, .{ .follow_symlinks = false }) catch return null;
        defer dir.close(self.io);
        const config = read(Config, self.io, a, dir, ".yassp-biff.json", 64 * 1024) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => return null,
        };
        if (!safeId(config.provider)) return null;
        var accounts: std.ArrayList(Account) = .empty;
        var current: ?Owner = null;
        for (config.accounts) |account| {
            // A path-only entry cannot tell us who was originally authorized.
            const owner = account.owner orelse continue;
            if (!@import("../library.zig").samePath(self.ghost.root, account.ghost)) continue;
            if (account.ghost_name.len == 0 or !std.mem.eql(u8, self.ghost.name, account.ghost_name)) continue;
            if (self.ghost.package_uuid) |*uuid| {
                if (!std.mem.eql(u8, uuid, account.package_uuid orelse continue)) continue;
            } else if (account.package_uuid != null) continue;
            if (current == null) current = Owner.current(self.io, self.ghost) catch |err| switch (err) {
                error.Canceled => return err,
                else => return null,
            };
            if (!std.meta.eql(owner, current.?)) continue;
            if (!safeId(account.id) or !alias(account.name, self.encoding)) continue;
            if (accounts.items.len == max_accounts) return null;
            for (accounts.items) |prev| if (std.mem.eql(u8, prev.name, account.name)) return null;
            try accounts.append(a, .{ .owner = owner, .name = account.name, .id = account.id });
        }
        return .{ .provider = config.provider, .accounts = accounts.items };
    }

    pub fn notify(self: Provider, a: Allocator, d: t.Dispatcher) !void {
        var names: [max_accounts]?Bytes = undefined;
        const config = try self.grants(a);
        const accounts = if (config) |c| c.accounts else &.{};
        for (accounts, 0..) |account, i| names[i] = account.name;
        _ = try send(a, d, "configuredbiffname", names[0..accounts.len]);
    }

    fn counts(self: Provider, a: Allocator, provider: Bytes, id: Bytes) !Counts {
        const dir = try Io.Dir.openDirAbsolute(self.io, self.base, .{ .follow_symlinks = false });
        defer dir.close(self.io);
        const filename = try a.print(".yassp-biff-{s}.{s}.json", .{ provider, id });
        const summary = try read(Counts, self.io, a, dir, filename, 1024);
        if (summary.new > summary.count) return error.InvalidSnapshot;
        return summary;
    }

    fn complete(self: Provider, a: Allocator, d: t.Dispatcher, provider: Bytes, account: Account) !bool {
        const summary = self.counts(a, provider, account.id) catch |err| switch (err) {
            error.OutOfMemory, error.Canceled => return err,
            else => return send(a, d, "OnBIFFFailure", &.{ "unavailable", null, account.name }),
        };
        // No TopResult, LIST, UIDL, sender, subject or message body.
        const fields = [_]?Bytes{
            try a.print("{d}", .{summary.count}),
            try a.print("{d}", .{summary.bytes}),
            account.name,
            try a.print("{d}", .{summary.new}),
        };
        if (try send(a, d, "OnBIFFComplete", &fields)) return true;
        return summary.new != 0 and try send(a, d, "OnBIFF2Complete", fields[0..3]);
    }

    fn run(self: Provider, a: Allocator, d: t.Dispatcher, pending: Pending, current: ?Grants) !?Pending {
        for (pending.remaining, 0..) |account, i| {
            if (current) |config| {
                for (config.accounts) |grant| {
                    if (std.meta.eql(grant.owner, account.owner) and std.mem.eql(u8, grant.name, account.name) and std.mem.eql(u8, grant.id, account.id)) break;
                } else continue;
            }
            if (!(i == 0 and pending.begun) and try send(a, d, "OnBIFFBegin", &.{ null, null, account.name }))
                return .{ .provider = pending.provider, .remaining = pending.remaining[i..], .begun = true };
            if (try self.complete(a, d, pending.provider, account)) {
                const rest = pending.remaining[i + 1 ..];
                if (rest.len == 0) return null;
                return .{ .provider = pending.provider, .remaining = rest };
            }
        }
        return null;
    }

    pub fn resumeCheck(self: Provider, a: Allocator, d: t.Dispatcher, pending: Pending) !?Pending {
        const config = try self.grants(a) orelse return null;
        if (!std.mem.eql(u8, config.provider, pending.provider)) return null;
        return self.run(a, d, pending, config);
    }

    pub fn check(self: Provider, a: Allocator, d: t.Dispatcher, requested: Bytes) !?Pending {
        // Re-read permission for each command; startup notification is not a grant.
        if (try self.grants(a)) |config| {
            if (requested.len == 0 and config.accounts.len != 0)
                return self.run(a, d, .{ .provider = config.provider, .remaining = config.accounts }, null);
            for (config.accounts, 0..) |account, i| {
                // A speaking Begin may destroy the program that owns requested.
                if (std.mem.eql(u8, requested, account.name))
                    return self.run(a, d, .{ .provider = config.provider, .remaining = config.accounts[i..][0..1] }, null);
            }
        }
        const name = if (alias(requested, self.encoding)) requested else "";
        _ = try send(a, d, "OnBIFFFailure", &.{ "not configured", null, name });
        return null;
    }
};

/// Only display aliases cross the UI boundary. Keep the original grants on
/// the resident thread: a delayed click must not select a replacement account.
pub const Aliases = struct {
    names: []const Bytes = &.{},
    serial: u32 = 0,
};

pub const Menu = struct {
    const Selection = struct { memory: std.heap.ArenaAllocator, checks: Pending };

    serial: u32 = 0,
    scope: u32 = 0,
    active: ?Selection = null,

    pub fn deinit(self: *Menu) void {
        if (self.active) |*entry| entry.memory.deinit();
        self.active = null;
    }

    pub fn open(self: *Menu, gpa: Allocator, frame: Allocator, provider: Provider, scope: u32) !Aliases {
        self.deinit();
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const config = try provider.grants(scratch.allocator()) orelse return .{};
        if (config.accounts.len == 0) return .{};
        const names = try frame.alloc(Bytes, config.accounts.len);
        for (names, config.accounts) |*name, account| name.* = try frame.dupe(u8, account.name);

        var memory = std.heap.ArenaAllocator.init(gpa);
        errdefer memory.deinit();
        const pending = Pending{ .provider = config.provider, .remaining = config.accounts };
        const checks = try pending.own(memory.allocator());
        self.serial +%= 1;
        self.scope = scope;
        self.active = .{ .memory = memory, .checks = checks };
        return .{ .names = names, .serial = self.serial };
    }

    /// Transfer ownership once. Provider.resumeCheck intersects this selection
    /// with current grants before sending any event, including OnBIFFBegin.
    pub fn take(self: *Menu, cmd: t.Control) ?Selection {
        if (cmd.number != self.serial or cmd.scope != self.scope) return null;
        var entry = self.active orelse return null;
        if (cmd.value.len != 0) {
            const accounts = entry.checks.remaining;
            for (accounts, 0..) |account, i| {
                if (!std.mem.eql(u8, account.name, cmd.value)) continue;
                entry.checks.remaining = accounts[i..][0..1];
                break;
            } else return null;
        }
        self.active = null;
        return entry;
    }
};

const Log = struct {
    events: std.ArrayList(t.Event) = .empty,
    reply: ?Bytes = null,

    fn record(ctx: *anyopaque, a: Allocator, event: t.Event) !t.Answer {
        const self: *@This() = @ptrCast(@alignCast(ctx));
        var copy = event;
        copy.refs = try a.dupe(?Bytes, event.refs);
        try self.events.append(a, copy);
        return .{ .status = 200, .script = if (std.mem.eql(u8, event.id, "OnBIFFComplete")) self.reply else null };
    }

    fn dispatcher(self: *@This()) t.Dispatcher {
        return .{ .context = self, .call = record };
    }
};

fn fixtureConfig(a: Allocator, g: *const Ghost, second: Bytes) !Bytes {
    const owner = try Owner.current(testing.io, g);
    return std.json.Stringify.valueAlloc(a, .{ .provider = "desktop", .accounts = .{
        .{ .ghost = g.root, .ghost_name = "Owner", .package_uuid = "R5dVNluBvKjtQqjP0dAuoA==", .owner = owner, .name = "Main", .id = "in" },
        .{ .ghost = g.root, .ghost_name = "Owner", .package_uuid = "R5dVNluBvKjtQqjP0dAuoA==", .owner = owner, .name = second, .id = "out" },
    } }, .{});
}

fn fixture(dir: Io.Dir, a: Allocator) !Provider {
    try dir.createDirPath(testing.io, "ghost/owner");
    const base = try dir.realPathFileAlloc(testing.io, ".", a);
    const root = try std.fs.path.join(a, &.{ base, "ghost", "owner" });
    const g = try a.create(Ghost);
    g.* = .{
        .root = root,
        .name = "Owner",
        .package_uuid = "R5dVNluBvKjtQqjP0dAuoA==".*,
        .balloon_descriptor = "name,Owner\n",
        .sakura = "A",
        .kero = "",
        .dll = "",
        .shell = root,
        .default_surface = 0,
        .charset = "UTF-8",
        .alpha = null,
    };
    const config = try fixtureConfig(a, g, "Empty");
    try dir.writeFile(testing.io, .{ .sub_path = ".yassp-biff.json", .data = config });
    try dir.writeFile(testing.io, .{ .sub_path = ".yassp-biff-desktop.in.json", .data = "{\"count\":4,\"bytes\":202,\"new\":2}" });
    try dir.writeFile(testing.io, .{ .sub_path = ".yassp-biff-desktop.out.json", .data = "{\"count\":0,\"bytes\":0,\"new\":0}" });
    return .{ .io = testing.io, .base = base, .ghost = g, .encoding = "UTF-8" };
}

test "BIFF does not transfer grants or pending mail to a replacement installation" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const provider = try fixture(tmp.dir, a);
    var menu: Menu = .{};
    defer menu.deinit();
    const original = try menu.open(testing.allocator, a, provider, 0);
    try testing.expectEqualDeep(@as([]const Bytes, &.{ "Main", "Empty" }), original.names);
    var selection = menu.take(.{ .kind = .check_biff, .number = original.serial }) orelse return error.MissingSelection;
    defer selection.memory.deinit();

    try tmp.dir.rename("ghost/owner", tmp.dir, "moved", testing.io);
    try tmp.dir.createDirPath(testing.io, "ghost/owner");
    var log: Log = .{};
    try provider.notify(a, log.dispatcher());
    try testing.expectEqual(0, log.events.items[0].refs.len);
    try testing.expectEqual(0, (try menu.open(testing.allocator, a, provider, 0)).names.len);
    try testing.expect(try provider.check(a, log.dispatcher(), "Main") == null);
    try testing.expectEqual(2, log.events.items.len);
    try testing.expectEqualStrings("OnBIFFFailure", log.events.items[1].id);
    try testing.expectEqualStrings("not configured", log.events.items[1].refs[0].?);

    // Even a fresh grant to the same aliases cannot revive an old click.
    const replacement = try fixture(tmp.dir, a);
    try testing.expect(try replacement.resumeCheck(a, log.dispatcher(), selection.checks) == null);
    try testing.expectEqual(2, log.events.items.len);
    try replacement.notify(a, log.dispatcher());
    try testing.expectEqualDeep(@as([]const ?Bytes, &.{ "Main", "Empty" }), log.events.items[2].refs);
}

test "BIFF checks the explicit Ghost name, package UUID and profile descriptor independently" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var provider = try fixture(tmp.dir, a);
    const original = provider.ghost.*;
    for (0..4) |index| {
        var g = original;
        switch (index) {
            0 => g.name = "Replacement",
            1 => g.package_uuid = null,
            2 => g.package_uuid = "hSzfhPpfqXTMQSijWGoR7w==".*,
            3 => g.balloon_descriptor = "name,Owner\nshiori,other.dll\n",
            else => unreachable,
        }
        provider.ghost = &g;
        var log: Log = .{};
        try provider.notify(a, log.dispatcher());
        try testing.expectEqual(0, log.events.items[0].refs.len);
    }
}

test "BIFF menu drops empty, duplicate and replaced alias lists" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const provider = try fixture(tmp.dir, a);
    var menu: Menu = .{};
    defer menu.deinit();
    const old = try menu.open(testing.allocator, a, provider, 0);
    const latest = try menu.open(testing.allocator, a, provider, 0);
    try testing.expect(menu.take(.{ .kind = .check_biff, .number = old.serial }) == null);
    try testing.expectEqualDeep(@as([]const Bytes, &.{ "Main", "Empty" }), latest.names);
    const duplicates = try fixtureConfig(a, provider.ghost, "Main");
    for ([_]Bytes{ duplicates, "{\"provider\":\"desktop\",\"accounts\":[]}" }) |config| {
        try tmp.dir.writeFile(testing.io, .{ .sub_path = ".yassp-biff.json", .data = config });
        try testing.expectEqual(0, (try menu.open(testing.allocator, a, provider, 0)).names.len);
        try testing.expect(menu.take(.{ .kind = .check_biff, .number = latest.serial }) == null);
    }
}

test "BIFF lists only authorized aliases and sends counts without headers, identifiers or message content" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const provider = try fixture(tmp.dir, a);
    var log: Log = .{};
    try provider.notify(a, log.dispatcher());
    try testing.expect(try provider.check(a, log.dispatcher(), "") == null);
    const events = log.events.items;
    try testing.expectEqual(6, events.len);
    for (events, [_]Bytes{ "configuredbiffname", "OnBIFFBegin", "OnBIFFComplete", "OnBIFF2Complete", "OnBIFFBegin", "OnBIFFComplete" }) |ev, id| {
        try testing.expectEqualStrings(id, ev.id);
        try testing.expect(ev.external and ev.confidential);
    }
    try testing.expect(events[0].notify);
    try testing.expectEqualDeep(@as([]const ?Bytes, &.{ "Main", "Empty" }), events[0].refs);
    try testing.expectEqualDeep(@as([]const ?Bytes, &.{ null, null, "Main" }), events[1].refs);
    try testing.expectEqualDeep(@as([]const ?Bytes, &.{ "4", "202", "Main", "2" }), events[2].refs);
    try testing.expectEqualDeep(@as([]const ?Bytes, &.{ "4", "202", "Main" }), events[3].refs);
    try testing.expectEqualDeep(@as([]const ?Bytes, &.{ "0", "0", "Empty", "0" }), events[5].refs);

    log.events.clearRetainingCapacity();
    log.reply = "handled";
    try testing.expect(try provider.check(a, log.dispatcher(), "Main") == null);
    try testing.expectEqual(2, log.events.items.len);
    try testing.expectEqualStrings("OnBIFFComplete", log.events.items[1].id);
}

test "BIFF legacy wire keeps Reference2 sparse and falls back on an empty Sentence" {
    const Legacy = struct {
        step: usize = 0,
        fn exchange(ctx: *anyopaque, _: Allocator, frame: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            const events = [_]Bytes{
                "Event: OnBIFFBegin\r\nReference2: Main\r\n\r\n",
                "Event: OnBIFFComplete\r\nReference0: 4\r\nReference1: 202\r\nReference2: Main\r\nReference3: 2\r\n\r\n",
                "Event: OnBIFF2Complete\r\nReference0: 4\r\nReference1: 202\r\nReference2: Main\r\n\r\n",
            };
            try testing.expect(self.step < events.len);
            try testing.expect(std.mem.startsWith(u8, frame, "GET Sentence SHIORI/2.5\r\n"));
            try testing.expect(std.mem.endsWith(u8, frame, events[self.step]));
            self.step += 1;
            return "SHIORI/2.5 200 OK\r\nSentence: \r\n\r\n";
        }
        fn request(ctx: *anyopaque, a: Allocator, event: t.Event) !t.Answer {
            var client: @import("../shiori/events.zig").Client = .{ .context = ctx, .call = exchange, .legacy = "2.5", .charset = "UTF-8" };
            return client.request(a, event);
        }
    };
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const provider = try fixture(tmp.dir, a);
    var legacy: Legacy = .{};
    try testing.expect(try provider.check(a, .{ .context = &legacy, .call = Legacy.request }, "Main") == null);
    try testing.expectEqual(3, legacy.step);
}

test "BIFF denies other residents, unknown aliases and revoked grants without exposing configuration" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const provider = try fixture(tmp.dir, a);
    var other = provider;
    var resident = provider.ghost.*;
    resident.root = provider.base;
    other.ghost = &resident;
    var log: Log = .{};
    const d = log.dispatcher();
    try other.notify(a, d);
    try testing.expectEqual(0, log.events.items[0].refs.len);
    try testing.expect(try other.check(a, d, "Main") == null);
    try testing.expect(try provider.check(a, d, "../desktop.in") == null);
    try tmp.dir.deleteFile(testing.io, ".yassp-biff.json");
    try testing.expect(try provider.check(a, d, "Main") == null);
    try testing.expectEqual(4, log.events.items.len);
    for (log.events.items[1..]) |ev| {
        try testing.expectEqualStrings("OnBIFFFailure", ev.id);
        try testing.expectEqualStrings("not configured", ev.refs[0].?);
    }
}

test "BIFF rejects extra fields, inconsistent counts, missing files and symlink snapshots" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const provider = try fixture(tmp.dir, a);
    const snapshot = ".yassp-biff-desktop.in.json";
    for ([_]?Bytes{ "{\"count\":2,\"bytes\":90,\"new\":1,\"subject\":\"private\"}", "{\"count\":1,\"bytes\":0,\"new\":2}", null, "link" }) |data| {
        if (data) |payload| {
            if (std.mem.eql(u8, payload, "link")) {
                if (@import("builtin").os.tag == .windows) continue;
                try tmp.dir.symLink(testing.io, ".yassp-biff-desktop.out.json", snapshot, .{});
            } else try tmp.dir.writeFile(testing.io, .{ .sub_path = snapshot, .data = payload });
        } else try tmp.dir.deleteFile(testing.io, snapshot);
        var log: Log = .{};
        try testing.expect(try provider.check(a, log.dispatcher(), "Main") == null);
        try testing.expectEqual(2, log.events.items.len);
        try testing.expectEqualStrings("OnBIFFBegin", log.events.items[0].id);
        try testing.expectEqualStrings("OnBIFFFailure", log.events.items[1].id);
        try testing.expectEqualDeep(@as([]const ?Bytes, &.{ "unavailable", null, "Main" }), log.events.items[1].refs);
    }
}
