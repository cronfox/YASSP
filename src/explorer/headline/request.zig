const std = @import("std");
const headline = @import("../headline.zig");
const catalog = @import("../catalog.zig");
const jobs = @import("../jobs.zig");
const model = @import("../model.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Bytes = []const u8;
const testing = std.testing;

// Queue at most one selection, not a borrowed resident IPC packet. The
// controller services this outside its poll loop, which modal wx may re-enter.
pub const Pending = struct {
    owner: model.Id,
    depth: u8,
    bytes: [1024]u8 = undefined,
    len: usize,
    rss: bool = false,

    pub fn init(owner: model.Id, depth: u8, target: Bytes) ?Pending {
        if (target.len == 0 or target.len > 1024) return null;
        var pending: Pending = .{ .owner = owner, .depth = depth, .len = target.len };
        @memcpy(pending.bytes[0..target.len], target);
        return pending;
    }
};

fn select(io: Io, entries: []const catalog.Entry, target: Bytes) !catalog.Entry {
    if (entries.len == 0) return error.NoHeadline;
    if (std.mem.eql(u8, target, "random")) {
        var seed: u64 = undefined;
        io.random(std.mem.asBytes(&seed));
        var random = std.Random.DefaultPrng.init(seed);
        return entries[random.random().uintLessThan(usize, entries.len)];
    }
    if (std.mem.eql(u8, target, "lastinstalled")) {
        var latest = &entries[0];
        for (entries[1..]) |*item| {
            if (item.installed > latest.installed or
                (item.installed == latest.installed and item.installed_ns > latest.installed_ns)) latest = item;
        }
        return latest.*;
    }
    for (entries) |entry| if (std.mem.eql(u8, entry.pack.name, target)) return entry;
    return error.NoHeadline;
}

pub fn prepare(io: Io, gpa: Allocator, a: Allocator, base: Bytes, exe: Bytes, owner: model.Id, target: Bytes) !*jobs.Job {
    const entry = try select(io, try catalog.list(io, a, base, .headline, ""), target);
    const row: model.Row = .{ .entry = entry, .key = entry.pack.path };
    try row.verify(io, a);
    return jobs.Job.prepare(io, gpa, base, exe, owner, "", .headline, &.{&row});
}

// The existing Explorer button and script requests authorize exactly the same
// frozen descriptor, optional reader module and actual download address.
pub fn snapshot(job: *jobs.Job, prefix: ?Bytes) !headline.Sensor {
    const memory = job.memory.allocator();
    const pack = job.packages[0];
    var sensor = try headline.sensor(job.io, memory, pack.path);
    if (@as(u64, @bitCast(sensor.inode)) != pack.inode) return error.StaleSelection;
    if (sensor.module != null) {
        sensor.wine.profile = job.base;
        if (prefix) |path| sensor.wine.prefix = try memory.dupe(u8, path);
    }
    return sensor;
}

pub fn authorize(sensor: headline.Sensor, a: Allocator, view: anytype) !bool {
    if (sensor.module) |module| {
        if (!try view.confirm(a, .ex_confirm_plugin, module.path)) return false;
    }
    return view.confirm(a, .ex_confirm_network, sensor.address);
}

test "script headline selects only installed names and the most recent installation, not its last edit" {
    const entries = [_]catalog.Entry{
        .{ .pack = .{ .path = "/news/a", .name = "One" }, .installed = 50, .installed_ns = 33, .updated = 91 },
        .{ .pack = .{ .path = "/news/b", .name = "Two" }, .installed = 50, .installed_ns = 51, .updated = 53 },
        .{ .pack = .{ .path = "/news/c", .name = "Three" }, .installed = 49, .installed_ns = 77 },
    };
    try testing.expectEqualStrings("/news/b", (try select(testing.io, &entries, "lastinstalled")).pack.path);
    try testing.expectEqualStrings("/news/a", (try select(testing.io, &entries, "One")).pack.path);
    try testing.expectEqualStrings("/news/c", (try select(testing.io, entries[2..], "random")).pack.path);
    try testing.expectError(error.NoHeadline, select(testing.io, &entries, "/news/a"));
    try testing.expectError(error.NoHeadline, select(testing.io, &entries, "https://example.org/"));
    try testing.expectError(error.NoHeadline, select(testing.io, &.{}, "random"));
}

test "script headline pins the installed RSS feed across consent and refuses denied or stale selections" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const io = testing.io;
    const root = "groups/News/headline/reader";
    try tmp.dir.createDirPath(io, root);
    const desc = root ++ "/descript.txt";
    const text = "charset,UTF-8\ntype,rss\nname,Reader\nurl,https://example.org/\nfeed,https://example.org/rss";
    try tmp.dir.writeFile(io, .{ .sub_path = desc, .data = text });
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const Prompt = struct {
        allow: bool,
        fn confirm(self: @This(), _: Allocator, key: @import("../../i18n.zig").Key, details: Bytes) !bool {
            try testing.expectEqual(.ex_confirm_network, key);
            try testing.expectEqualStrings("https://example.org/rss", details);
            return self.allow;
        }
    };
    const job = try prepare(io, testing.allocator, a, base, "", @splat(0), "Reader");
    defer job.destroy();
    const sensor = try snapshot(job, null);
    try testing.expect(!try authorize(sensor, a, Prompt{ .allow = false }));
    try testing.expect(try authorize(sensor, a, Prompt{ .allow = true }));
    const begin = try headline.begin(a, sensor);
    try testing.expectEqualStrings("OnRSSBegin", begin[0].id);
    try testing.expectEqualStrings("OnHeadlinesenseBegin", begin[1].id);
    try tmp.dir.writeFile(io, .{ .sub_path = desc, .data = text ++ "-changed" });
    try testing.expectError(error.StaleSensor, headline.readSensor(io, a, "", sensor, null));
    const failure = try headline.failure(a, sensor.rss, error.StaleSensor);
    try testing.expectEqualStrings("OnRSSFailure", failure[0].id);
    try testing.expectEqualStrings("OnHeadlinesenseFailure", failure[1].id);
}
