const std = @import("std");
const testing = std.testing;
const io = testing.io;
const Bytes = []const u8;
const run = @import("../update.zig").run;
const Progress = @import("events.zig").Progress;
const jobs = @import("../jobs.zig");
const model = @import("../model.zig");
const relay = @import("../../relay.zig");
const Event = @import("../../live_types.zig").Event;
const location = "groups/demos/ghost/demo";
const descriptor = "charset,UTF-8\r\nname,Demo\r\nsakura.name,Demo\r\n";
const old = "\x01149603e6c03516362a8da23f624db945\x01size=3\x01\r\n";
const new = "\x0122AF645D1859CB5CA6DA0C484F1F37EA\x01size=3\x01\r\n";
const Page = struct { Bytes, Bytes };

fn serve(server: *std.Io.net.Server, pages: []const Page) !void {
    while (true) {
        const stream = try server.accept(io);
        defer stream.close(io);
        var buf: [2048]u8 = undefined;
        var reader = stream.reader(io, &buf);
        const request = try reader.interface.takeDelimiterExclusive('\n');
        const body = for (pages) |page| {
            const prefix = if (std.mem.startsWith(u8, page[0], "http://")) "GET " else "GET /demo/";
            const route = std.mem.cutPrefix(u8, request, prefix) orelse continue;
            const relative = std.mem.cutSuffix(u8, route, " HTTP/1.1\r") orelse break null;
            if (std.mem.eql(u8, relative, page[0])) break page[1];
        } else null;
        while ((try reader.interface.takeDelimiterExclusive('\n')).len > 1) {}
        var writer = stream.writer(io, &.{});
        if (body) |data| {
            try writer.interface.print("HTTP/1.1 200 OK\r\nContent-Length: {d}\r\n\r\n{s}", .{ data.len, data });
        } else try writer.interface.writeAll("HTTP/1.1 404 Missing\r\nContent-Length: 0\r\n\r\n");
    }
}

const Fixture = struct {
    tmp: testing.TmpDir,
    arena: std.heap.ArenaAllocator = .init(testing.allocator),

    fn init() !Fixture {
        var f = Fixture{ .tmp = testing.tmpDir(.{}) };
        errdefer f.deinit();
        try f.put("read me.txt", "old");
        try f.put("ghost/master/descript.txt", descriptor);
        return f;
    }

    fn deinit(f: *Fixture) void {
        f.arena.deinit();
        f.tmp.cleanup();
    }

    fn put(f: *Fixture, comptime name: Bytes, data: Bytes) !void {
        const path = location ++ "/" ++ name;
        try f.tmp.dir.createDirPath(io, std.fs.path.dirname(path).?);
        try f.tmp.dir.writeFile(io, .{ .sub_path = path, .data = data });
    }

    fn expect(f: *Fixture, comptime name: Bytes, data: Bytes) !void {
        var buf: [64]u8 = undefined;
        try testing.expectEqualStrings(data, try f.tmp.dir.readFile(io, location ++ "/" ++ name, &buf));
    }

    fn update(f: *Fixture, check: bool, pages: []const Page) !usize {
        const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(io, .{});
        defer listener.deinit(io);
        const a = f.arena.allocator();
        const url = try a.print("http://127.0.0.1:{d}/demo", .{listener.socket.address.getPort()});
        const base = try f.tmp.dir.realPathFileAlloc(io, ".", a);
        const root = try f.tmp.dir.realPathFileAlloc(io, location, a);
        const inode = (try f.tmp.dir.statFile(io, location, .{})).inode;
        var task = try io.concurrent(serve, .{ &listener, pages });
        defer _ = task.cancel(io) catch {};
        var progress: Progress = .{ .kind = .ghost, .check = check };
        return run(io, a, base, root, inode, url, &progress, null);
    }

    fn events(f: *Fixture, action: jobs.Action, pages: []const Page, kind: @import("../../nar/types.zig").Kind) ![]const Event {
        return f.eventsWithOptions(action, pages, kind, .{});
    }

    fn eventsWithOptions(f: *Fixture, action: jobs.Action, pages: []const Page, kind: @import("../../nar/types.zig").Kind, options: @import("events.zig").Options) ![]const Event {
        const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
        var listener = try addr.listen(io, .{});
        defer listener.deinit(io);
        var task = try io.concurrent(serve, .{ &listener, pages });
        defer _ = task.cancel(io) catch {};
        const a = f.arena.allocator();
        const path = if (kind == .ghost) location else "balloon/demo";
        try f.tmp.dir.createDirPath(io, path);
        const root = try f.tmp.dir.realPathFileAlloc(io, path, a);
        const row: model.Row = .{
            .entry = .{
                .pack = .{ .path = root, .name = "Demo" },
                .inode = @bitCast((try f.tmp.dir.statFile(io, path, .{})).inode),
                .homeurl = try a.print("http://127.0.0.1:{d}/demo", .{listener.socket.address.getPort()}),
            },
            .key = root,
        };
        var owner = "Owner".*;
        const job = try jobs.Job.prepare(io, testing.allocator, try f.tmp.dir.realPathFileAlloc(io, ".", a), "", @splat(1), &owner, kind, &.{&row});
        defer job.destroy();
        @memset(&owner, 'x');
        job.options = options;
        return capture(a, job, action);
    }

    fn capture(a: std.mem.Allocator, job: *jobs.Job, action: jobs.Action) ![]const Event {
        job.action = action;
        try job.start();
        return collect(a, job);
    }

    fn collect(a: std.mem.Allocator, job: *jobs.Job) ![]const Event {
        defer job.join();
        var result: std.ArrayList(Event) = .empty;
        const start = relay.time(io);
        while (!job.done.load(.acquire)) {
            if (relay.time(io) - start > 5000) return error.Timeout;
            const event = job.progress.peek() orelse {
                try io.sleep(.fromMilliseconds(1), .awake);
                continue;
            };
            defer job.progress.release(io);
            const msg = try relay.decode(relay.Notice, a, try relay.encode(a, relay.Notice{ .kind = .event, .event = event }));
            try result.append(a, msg.event.?);
        }
        return result.items;
    }
};

test "script update full check compares real bytes, applies one-based numbering only to ordinals and never publishes" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const manifest = "read%20me.txt" ++ new ++ "extra" ++ old;
    var task = try io.concurrent(serve, .{ &listener, &[_]Page{ .{ "updates2.dau", manifest }, .{ "read%20me.txt", "new" }, .{ "extra", "old" } } });
    defer _ = task.cancel(io) catch {};
    const base = try f.tmp.dir.realPathFileAlloc(io, ".", a);
    const root = try f.tmp.dir.realPathFileAlloc(io, location, a);
    const row: model.Row = .{ .key = root, .entry = .{
        .pack = .{ .name = "Demo", .path = root },
        .inode = @bitCast((try f.tmp.dir.statFile(io, location, .{})).inode),
        .homeurl = try a.print("http://127.0.0.1:{d}/demo", .{listener.socket.address.getPort()}),
    } };
    const job = try jobs.Job.prepare(io, testing.allocator, base, "", @splat(1), "Demo", .ghost, &.{&row});
    defer job.destroy();
    job.options = .{ .source = .script, .test_only = true, .origin1 = true };
    const ev = try Fixture.capture(a, job, .update);
    try testing.expectEqual(10, ev.len);
    for (ev, 0..) |event, index| {
        try testing.expect(event.external);
        try testing.expectEqual(index == 0, event.update_started);
        if (index < 9) try testing.expectEqualStrings("script", event.refs[4].?);
    }
    try testing.expectEqualStrings("OnUpdateBegin", ev[0].id);
    try testing.expectEqualStrings("2", ev[1].refs[0].?);
    try testing.expectEqualStrings("1", ev[2].refs[1].?);
    try testing.expectEqualStrings("2", ev[2].refs[2].?);
    try testing.expectEqualStrings("22af645d1859cb5ca6da0c484f1f37ea", ev[4].refs[2].?);
    try testing.expectEqualStrings("2", ev[5].refs[1].?);
    try testing.expectEqualStrings("OnUpdateResult", ev[9].id);
    try testing.expectEqualStrings("ghost\x01OK\x012", ev[9].refs[0].?);
    try testing.expectEqual(.checked, job.results[0].status);
    try f.expect("read me.txt", "old");
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, location ++ "/extra", .{}));
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, location ++ "/updates2.dau", .{}));

    const live = try jobs.Job.prepare(io, testing.allocator, base, "", @splat(1), "Demo", .ghost, &.{&row});
    defer live.destroy();
    live.options.source = .script;
    live.packages[0].occupied = true;
    const locked = try Fixture.capture(a, live, .update);
    try testing.expectEqualStrings("OnUpdateFailure", locked[locked.len - 2].id);
    try testing.expectEqualStrings("ghost\x01NG\x01executing", locked[locked.len - 1].refs[0].?);
    try f.expect("read me.txt", "old");
}

test "script update named batch checks mixed installed packages without fetching payloads or recording unresolved selectors" {
    const script = @import("request.zig");
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    // Even the changed deletion list is intentionally not served.
    const pages = [_]Page{.{ "updates2.dau", "delete.txt" ++ old }};
    var task = try io.concurrent(serve, .{ &listener, &pages });
    defer _ = task.cancel(io) catch {};
    const base = try f.tmp.dir.realPathFileAlloc(io, ".", a);
    const url = try a.print("http://127.0.0.1:{d}/demo", .{listener.socket.address.getPort()});
    inline for (.{ "balloon/cloud", location ++ "/shell/rain" }, .{ "Cloud", "Rain" }) |path, name| {
        try f.tmp.dir.createDirPath(io, path);
        try f.tmp.dir.writeFile(io, .{ .sub_path = path ++ "/descript.txt", .data = try a.print("name,{s}\nhomeurl,{s}\n", .{ name, url }) });
    }
    const owner: model.Active = .{ .root = try f.tmp.dir.realPathFileAlloc(io, location, a), .id = @splat(5), .name = "Demo", .state = null };
    const FixtureView = struct {
        fn query(_: *anyopaque, _: std.mem.Allocator, _: model.Id, event: Event) !Bytes {
            try testing.expectEqualStrings("other_homeurl_override", event.id);
            return "";
        }
        pub fn confirm(_: @This(), _: std.mem.Allocator, key: @import("../../i18n.zig").Key, text: Bytes) !bool {
            try testing.expectEqual(.ex_confirm_network, key);
            try testing.expect(std.mem.find(u8, text, "[balloon] Cloud") != null);
            try testing.expect(std.mem.find(u8, text, "[shell] Rain") != null);
            return true;
        }
    };
    var view: FixtureView = .{};
    const guard: @import("../../explorer.zig").Guard = .{ .context = &view, .owner_name = owner.name, .check = undefined, .check_dialogue = undefined, .creating = undefined, .moved = undefined, .reserve = undefined, .update_query = FixtureView.query };
    var name = "--shell=Rain".*;
    const req = script.Request.parse(&.{ "updateother", "--balloon=Cloud", "--plugin=Missing", &name, "--option=checkonly" });
    var pending = try script.Pending.init(testing.allocator, owner.id, req);
    defer pending.memory.deinit();
    @memset(&name, 'x');
    const plan = try script.prepare(io, testing.allocator, a, base, "", owner, &pending.request, guard);
    defer plan.job.destroy();
    try plan.confirm(a, view);
    try plan.start(a, guard);
    const ev = try Fixture.collect(a, plan.job);
    try testing.expectEqual(4, ev.len);
    try testing.expectEqualStrings("OnUpdateCheckComplete", ev[0].id);
    try testing.expectEqualStrings("delete.txt", ev[0].refs[1].?);
    try testing.expectEqualStrings("OnUpdateCheckFailure", ev[1].id);
    try testing.expectEqualStrings("OnUpdateCheckComplete", ev[2].id);
    try testing.expectEqualStrings("OnUpdateCheckResultEx", ev[3].id);
    try testing.expectEqualStrings("Cloud\x01balloon\x01OK\x011", ev[3].refs[0].?);
    try testing.expectEqualStrings("Missing\x01plugin\x01NG\x01paramerror", ev[3].refs[1].?);
    try testing.expectEqualStrings("Rain\x01shell\x01OK\x011", ev[3].refs[2].?);
    try testing.expectEqual(2, plan.job.results.len);
    try testing.expectEqualStrings(try f.tmp.dir.realPathFileAlloc(io, location ++ "/shell/rain", a), plan.job.results[1].path);
    // The missing plugin was reported to SHIORI, not a second Explorer error.
    var manager = try @import("../../explorer.zig").Manager.init(io, testing.allocator, base, "");
    defer manager.deinit();
    try manager.finish(a, plan.job);
    try testing.expectEqual(2, manager.store.data.results.len);
    for (manager.store.data.results) |result| try testing.expectEqual(.checked, result.status);
}

test "script update publishes a named inactive shell only after reservation and does not follow a replaced installation" {
    const script = @import("request.zig");
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    const pages = [_]Page{ .{ "updates2.dau", "art" ++ new }, .{ "art", "new" } };
    var task = try io.concurrent(serve, .{ &listener, &pages });
    defer _ = task.cancel(io) catch {};
    const base = try f.tmp.dir.realPathFileAlloc(io, ".", a);
    const path = location ++ "/shell/rain";
    try f.put("shell/rain/descript.txt", try a.print("name,Rain\nhomeurl,http://127.0.0.1:{d}/demo", .{listener.socket.address.getPort()}));
    try f.put("shell/rain/art", "old");
    const owner: model.Active = .{ .root = try f.tmp.dir.realPathFileAlloc(io, location, a), .id = @splat(5), .name = "Demo", .state = null };
    const FixtureView = struct {
        root: Bytes,
        in_use: bool = true,

        fn reserve(ctx: *anyopaque, _: std.mem.Allocator, paths: []const Bytes) !void {
            const self: *@This() = @ptrCast(@alignCast(ctx));
            try testing.expectEqual(1, paths.len);
            try testing.expectEqualStrings(self.root, paths[0]);
            if (self.in_use) return error.PackageInUse;
        }

        fn query(_: *anyopaque, _: std.mem.Allocator, _: model.Id, _: Event) !Bytes {
            return "";
        }

        pub fn confirm(_: @This(), _: std.mem.Allocator, key: @import("../../i18n.zig").Key, _: Bytes) !bool {
            try testing.expectEqual(.ex_confirm_script_update, key);
            return true;
        }
    };
    var view: FixtureView = .{ .root = try f.tmp.dir.realPathFileAlloc(io, path, a) };
    const guard: @import("../../explorer.zig").Guard = .{ .context = &view, .owner_name = owner.name, .check = undefined, .check_dialogue = undefined, .creating = undefined, .moved = undefined, .reserve = FixtureView.reserve, .update_query = FixtureView.query };
    const req = script.Request.parse(&.{ "updateother", "--shell=Rain" });
    const plan = try script.prepare(io, testing.allocator, a, base, "", owner, &req, guard);
    defer plan.job.destroy();
    try plan.confirm(a, view);
    try testing.expectError(error.PackageInUse, plan.start(a, guard));
    try f.expect("shell/rain/art", "old");
    view.in_use = false;
    try plan.start(a, guard);
    const ev = try Fixture.collect(a, plan.job);
    try testing.expectEqualStrings("OnUpdateOtherBegin", ev[0].id);
    try testing.expect(ev[0].update_started);
    try testing.expectEqualStrings("Demo", ev[0].refs[0].?);
    try testing.expectEqualStrings("OnUpdateResultEx", ev[ev.len - 1].id);
    try testing.expectEqualStrings("Rain\x01shell\x01OK\x011", ev[ev.len - 1].refs[0].?);
    try f.expect("shell/rain/art", "new");

    const stale = try script.prepare(io, testing.allocator, a, base, "", owner, &req, guard);
    defer stale.job.destroy();
    try stale.confirm(a, view);
    try f.tmp.dir.rename(path, f.tmp.dir, path ++ "-old", io);
    try f.put("shell/rain/art", "other");
    try stale.start(a, guard);
    const denied = try Fixture.collect(a, stale.job);
    try testing.expectEqual(2, denied.len);
    try testing.expectEqualStrings("OnUpdateOtherFailure", denied[0].id);
    try testing.expect(!denied[0].update_started);
    try testing.expectEqualStrings("Rain\x01shell\x01NG\x01paramerror", denied[1].refs[0].?);
    try f.expect("shell/rain/art", "other");
}

test "script update recovery ignores obsolete local manifests even when a remote deletion list exists" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("updates2.dau", "corrupt local manifest");
    try f.put("delete.txt", "old.txt");
    try f.put("old.txt", "old");
    const pages = [_]Page{
        .{ "updates2.dau", "delete.txt\x0105bef20a8f26b8f57160876836f53388\r\nread%20me.txt" ++ new },
        .{ "read%20me.txt", "new" },
    };
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var listener = try addr.listen(io, .{});
    defer listener.deinit(io);
    var task = try io.concurrent(serve, .{ &listener, &pages });
    defer _ = task.cancel(io) catch {};
    const a = f.arena.allocator();
    var progress: Progress = .{ .kind = .ghost, .options = .{ .source = .script, .recovery = true } };
    const count = try run(io, a, try f.tmp.dir.realPathFileAlloc(io, ".", a), try f.tmp.dir.realPathFileAlloc(io, location, a), (try f.tmp.dir.statFile(io, location, .{})).inode, try a.print("http://127.0.0.1:{d}/demo", .{listener.socket.address.getPort()}), &progress, null);
    try testing.expectEqual(1, count);
    try f.expect("read me.txt", "new");
    try f.expect("old.txt", "old");
}

test "Explorer lifecycle reports real downloads, both MD5 operands, applied files and a subsequent no-op" {
    var f = try Fixture.init();
    defer f.deinit();
    const pages = [_]Page{ .{ "updates2.dau", "read%20me.txt" ++ new ++ "sub/%E6%98%A5" ++ old }, .{ "read%20me.txt", "new" }, .{ "sub/%E6%98%A5", "old" } };
    const ev = try f.events(.update, &pages, .ghost);
    const ids = [_]Bytes{
        "OnUpdateBegin",                 "OnUpdateReady",
        "OnUpdate.OnDownloadBegin",      "OnUpdate.OnMD5CompareBegin",
        "OnUpdate.OnMD5CompareComplete", "OnUpdate.OnDownloadBegin",
        "OnUpdate.OnMD5CompareBegin",    "OnUpdate.OnMD5CompareComplete",
        "OnUpdateComplete",              "OnUpdateResult",
        "OnUpdateResultEx",              "OnUpdateResultExplorer",
    };
    try testing.expectEqual(ids.len, ev.len);
    for (ids, ev, 0..) |id, event, idx| {
        try testing.expectEqualStrings(id, event.id);
        try testing.expectEqual(idx == 0, event.update_started);
    }
    try testing.expect(ev[0].external);
    try testing.expectEqualStrings("Demo", ev[0].refs[0].?);
    try testing.expectEqualStrings(try f.tmp.dir.realPathFileAlloc(io, location, f.arena.allocator()), ev[0].refs[1].?);
    try testing.expectEqualStrings("1", ev[1].refs[0].?);
    try testing.expectEqualStrings("read me.txt,sub/春", ev[1].refs[1].?);
    try testing.expectEqualStrings("0", ev[2].refs[1].?);
    try testing.expectEqualStrings("1", ev[2].refs[2].?);
    try testing.expectEqualStrings("22AF645D1859CB5CA6DA0C484F1F37EA", ev[3].refs[1].?);
    try testing.expectEqualStrings("22af645d1859cb5ca6da0c484f1f37ea", ev[4].refs[2].?);
    try testing.expectEqualStrings("sub/春", ev[5].refs[0].?);
    try testing.expectEqualStrings("1", ev[5].refs[1].?);
    try testing.expectEqualStrings("1", ev[5].refs[2].?);
    try testing.expectEqualStrings("ghost", ev[5].refs[3].?);
    try testing.expectEqualStrings("manual", ev[5].refs[4].?);
    try testing.expect(ev[5].external);
    try testing.expectEqualStrings("changed", ev[8].refs[0].?);
    try testing.expectEqualStrings("read me.txt,sub/春", ev[8].refs[1].?);
    try testing.expectEqualStrings("ghost\x01OK\x012", ev[9].refs[0].?);
    try testing.expectEqualStrings("Demo\x01ghost\x01OK\x012", ev[10].refs[0].?);
    try f.expect("read me.txt", "new");
    const none = try f.events(.update, pages[0..1], .ghost);
    try testing.expectEqual(5, none.len);
    try testing.expectEqualStrings("OnUpdateComplete", none[1].id);
    try testing.expectEqualStrings("none", none[1].refs[0].?);
    try testing.expectEqualStrings("ghost\x01OK\x010", none[4].refs[0].?);
}

test "Explorer lifecycle preserves the failing filename, including MD5 failures without publication" {
    var f = try Fixture.init();
    defer f.deinit();
    const pages = [_]Page{ .{ "updates2.dau", "read%20me.txt" ++ new }, .{ "read%20me.txt", "bad" } };
    const ev = try f.events(.update, &pages, .ghost);
    try testing.expectEqual(9, ev.len);
    try testing.expectEqualStrings("OnUpdate.OnMD5CompareFailure", ev[4].id);
    try testing.expectEqualStrings("bae60998ffe4923b131e3d6e4c19993e", ev[4].refs[2].?);
    try testing.expectEqualStrings("OnUpdateFailure", ev[5].id);
    try testing.expectEqualStrings("md5 miss", ev[5].refs[0].?);
    try testing.expectEqualStrings("read me.txt", ev[5].refs[1].?);
    try testing.expectEqualStrings("ghost\x01NG\x01md5 miss\x01read me.txt", ev[8].refs[0].?);
    try f.expect("read me.txt", "old");
    const other = try f.events(.update, pages[0..1], .balloon);
    try testing.expectEqual(7, other.len);
    try testing.expectEqualStrings("OnUpdateOtherBegin", other[0].id);
    try testing.expect(other[0].external and other[0].update_started);
    try testing.expectEqualStrings("Owner", other[0].refs[0].?);
    try testing.expectEqualStrings(try f.tmp.dir.realPathFileAlloc(io, "balloon/demo", f.arena.allocator()), other[0].refs[1].?);
    try testing.expectEqualStrings("OnUpdateOtherReady", other[1].id);
    try testing.expectEqualStrings("0", other[1].refs[0].?);
    try testing.expectEqualStrings("OnUpdateOther.OnDownloadBegin", other[2].id);
    try testing.expectEqualStrings("OnUpdateOtherFailure", other[3].id);
    try testing.expectEqualStrings("Demo\x01balloon\x01NG\x01404\x01read me.txt", other[5].refs[0].?);
}

test "script update checks include locally verified removals alongside new files without fetching changed controls" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("old.txt", "old");
    try f.put("updates2.dau", "old.txt" ++ old);
    try f.put("delete.txt", "old.txt");
    const manifest = "delete.txt\x0105bef20a8f26b8f57160876836f53388\r\nnew.txt" ++ new;
    const checked = try f.eventsWithOptions(.check, &.{.{ "updates2.dau", manifest }}, .ghost, .{ .source = .script });
    try testing.expectEqual(2, checked.len);
    try testing.expectEqualStrings("OnUpdateCheckComplete", checked[0].id);
    try testing.expectEqualStrings("new.txt,old.txt", checked[0].refs[1].?);
    try testing.expectEqualStrings("OnUpdateCheckResult", checked[1].id);
    try testing.expectEqualStrings("ghost\x01OK\x012", checked[1].refs[0].?);
    const mixed = try f.eventsWithOptions(.check, &.{.{ "updates2.dau", manifest ++ "delete2.txt" ++ new }}, .ghost, .{ .source = .script });
    try testing.expectEqualStrings("delete2.txt,new.txt,old.txt", mixed[0].refs[1].?);
    try testing.expectEqualStrings("ghost\x01OK\x013", mixed[1].refs[0].?);
    try f.expect("old.txt", "old");
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, location ++ "/new.txt", .{}));
}

test "Explorer lifecycle Ready counts verified removals without pretending to download them" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("old.txt", "old");
    try f.put("updates2.dau", "old.txt" ++ old);
    try f.put("delete.txt", "old.txt");
    const manifest = "delete.txt\x0105bef20a8f26b8f57160876836f53388\r\nnew.txt" ++ new;
    const ev = try f.events(.update, &.{ .{ "updates2.dau", manifest }, .{ "new.txt", "new" } }, .ghost);
    try testing.expectEqual(9, ev.len);
    try testing.expectEqualStrings("OnUpdateReady", ev[1].id);
    try testing.expectEqualStrings("1", ev[1].refs[0].?);
    try testing.expectEqualStrings("new.txt,old.txt", ev[1].refs[1].?);
    try testing.expectEqualStrings("OnUpdate.OnDownloadBegin", ev[2].id);
    try testing.expectEqualStrings("new.txt", ev[2].refs[0].?);
    try testing.expectEqualStrings("0", ev[2].refs[2].?);
    try testing.expectEqualStrings("OnUpdateComplete", ev[5].id);
    try testing.expectEqualStrings("new.txt,old.txt", ev[5].refs[1].?);
    try testing.expectEqualStrings("ghost\x01OK\x012", ev[8].refs[0].?);
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, location ++ "/old.txt", .{}));
    try f.expect("new.txt", "new");
}

test "Explorer lifecycle control and payload downloads share a stable total when the control authorizes a removal" {
    const manifest = "new.txt" ++ new ++ "delete.txt\x0105bef20a8f26b8f57160876836f53388\r\n";
    const pages = [_]Page{ .{ "updates2.dau", manifest }, .{ "delete.txt", "old.txt" }, .{ "new.txt", "new" } };
    inline for (.{ .ghost, .balloon }) |kind| {
        var f = try Fixture.init();
        defer f.deinit();
        const root = if (kind == .ghost) location else "balloon/demo";
        if (kind == .balloon) {
            try f.tmp.dir.createDirPath(io, root);
            try f.tmp.dir.writeFile(io, .{ .sub_path = root ++ "/descript.txt", .data = "name,Rain\n" });
        }
        try f.tmp.dir.writeFile(io, .{ .sub_path = root ++ "/old.txt", .data = "old" });
        try f.tmp.dir.writeFile(io, .{ .sub_path = root ++ "/updates2.dau", .data = "old.txt" ++ old });
        const ev = try f.events(.update, &pages, kind);
        const prefix = if (kind == .ghost) "OnUpdate" else "OnUpdateOther";
        try testing.expectEqual(12, ev.len);
        for ([_]usize{ 1, 5 }, [_]Bytes{ "delete.txt", "new.txt" }, [_]Bytes{ "0", "1" }) |index, name, number| {
            try testing.expectEqualStrings(prefix ++ ".OnDownloadBegin", ev[index].id);
            try testing.expectEqualStrings(name, ev[index].refs[0].?);
            try testing.expectEqualStrings(number, ev[index].refs[1].?);
            try testing.expectEqualStrings("1", ev[index].refs[2].?);
        }
        try testing.expectEqualStrings(prefix ++ "Ready", ev[4].id);
        try testing.expectEqualStrings("2", ev[4].refs[0].?);
        try testing.expectEqualStrings("delete.txt,new.txt,old.txt", ev[4].refs[1].?);
        try testing.expectEqualStrings(prefix ++ "Complete", ev[8].id);
        try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, root ++ "/old.txt", .{}));
    }
}

test "Explorer lifecycle failed merged descriptor is named in failure and both result formats" {
    var f = try Fixture.init();
    defer f.deinit();
    const path = "ghost/master/descript.txt";
    const ev = try f.events(.update, &.{
        .{ "updates2.dau", path ++ "\x01be7732c77ea38039f840c2cad41cf76d" },
        .{ path, "not valid" },
    }, .ghost);
    try testing.expectEqual(9, ev.len);
    try testing.expectEqualStrings("OnUpdateFailure", ev[5].id);
    try testing.expectEqualStrings(path, ev[5].refs[1].?);
    try testing.expectEqualStrings("ghost\x01NG\x01parse\x01" ++ path, ev[6].refs[0].?);
    try testing.expectEqualStrings("Demo\x01ghost\x01NG\x01parse\x01" ++ path, ev[7].refs[0].?);
    try f.expect(path, descriptor);
}

test "Explorer lifecycle check-only never announces payload transfers and reports missing fallback manifest" {
    var f = try Fixture.init();
    defer f.deinit();
    const ev = try f.events(.check, &.{.{ "updates2.dau", "read%20me.txt" ++ new }}, .ghost);
    try testing.expectEqual(3, ev.len);
    try testing.expectEqualStrings("OnUpdateCheckComplete", ev[0].id);
    try testing.expectEqualStrings("changed", ev[0].refs[0].?);
    try testing.expectEqualStrings("read me.txt", ev[0].refs[1].?);
    try testing.expectEqualStrings("OnUpdateCheckResult", ev[1].id);
    try testing.expectEqualStrings("ghost\x01OK\x011", ev[1].refs[0].?);
    try testing.expectEqualStrings("OnUpdateCheckResultEx", ev[2].id);
    try f.expect("read me.txt", "old");
    const fail = try f.events(.check, &.{}, .ghost);
    try testing.expectEqual(3, fail.len);
    try testing.expectEqualStrings("OnUpdateCheckFailure", fail[0].id);
    try testing.expectEqualStrings("404", fail[0].refs[0].?);
    try testing.expectEqualStrings("Demo\x01ghost\x01NG\x01404\x01updates.txt", fail[2].refs[0].?);
}

test "manager proxy update job uses the confirmed route for both manifest formats and hashed payloads" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const addr: std.Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var origin = try addr.listen(io, .{});
    defer origin.deinit(io);
    var gateway = try addr.listen(io, .{});
    defer gateway.deinit(io);
    const url = try a.print("http://127.0.0.1:{d}/demo", .{origin.socket.address.getPort()});
    const root = try f.tmp.dir.realPathFileAlloc(io, location, a);
    const row: model.Row = .{
        .key = root,
        .entry = .{ .pack = .{ .name = "Demo", .path = root }, .inode = @bitCast((try f.tmp.dir.statFile(io, location, .{})).inode), .homeurl = url },
    };
    var direct = try io.concurrent(serve, .{ &origin, &[_]Page{.{ "updates2.dau", "wrong route" }} });
    defer _ = direct.cancel(io) catch {};
    const pages = [_]Page{
        .{ try a.print("{s}/updates.txt", .{url}), "charset,UTF-8\r\nfile,read%20me.txt" ++ new },
        .{ try a.print("{s}/read%20me.txt", .{url}), "new" },
    };
    var proxy = try io.concurrent(serve, .{ &gateway, &pages });
    defer _ = proxy.cancel(io) catch {};
    const base = try f.tmp.dir.realPathFileAlloc(io, ".", a);
    var env = std.process.Environ.Map.init(a);
    try env.put("YASSP_HTTP_PROXY", try a.print("http://127.0.0.1:{d}", .{gateway.socket.address.getPort()}));
    const job = try jobs.Job.prepare(io, testing.allocator, base, "", null, "", .ghost, &.{&row});
    defer job.destroy();
    job.action = .update;
    job.proxy = @import("../http.zig").Proxy.fromEnvironment(&env);
    try job.start();
    job.thread.join();
    if (job.failure) |err| return err;
    try f.expect("read me.txt", "new");
}

test "manual update checks without payload downloads or writes; fallback and encoded paths round trip" {
    var f = try Fixture.init();
    defer f.deinit();
    if (std.Io.File.Permissions.has_executable_bit)
        try f.tmp.dir.setFilePermissions(io, location ++ "/read me.txt", .executable_file, .{});
    const manifest = "charset,UTF-8\r\nfile,read%20me.txt" ++ new ++ "file,sub/%E6%98%A5" ++ old;
    const pages = [_]Page{ .{ "updates.txt", manifest }, .{ "read%20me.txt", "new" }, .{ "sub/%E6%98%A5", "old" } };
    const inode = (try f.tmp.dir.statFile(io, location, .{})).inode;
    try testing.expectEqual(2, try f.update(true, pages[0..1]));
    try f.expect("read me.txt", "old");
    try testing.expectEqual(inode, (try f.tmp.dir.statFile(io, location, .{})).inode);
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, ".yassp-backups", .{}));
    try testing.expectEqual(2, try f.update(false, &pages));
    try f.expect("read me.txt", "new");
    try f.expect("sub/春", "old");
    if (std.Io.File.Permissions.has_executable_bit) {
        const st = try f.tmp.dir.statFile(io, location ++ "/read me.txt", .{});
        try testing.expect(st.permissions.toMode() & 0o100 != 0);
    }
    try f.tmp.dir.access(io, ".yassp-backups", .{});
    try testing.expectEqual(0, try f.update(false, pages[0..1]));
}

test "manual update never partially installs corrupt, truncated or missing payloads" {
    var f = try Fixture.init();
    defer f.deinit();
    const manifest = "read%20me.txt" ++ new ++ "another" ++ old;
    const pages = [_]Page{ .{ "updates2.dau", manifest }, .{ "read%20me.txt", "new" }, .{ "another", "bad" } };
    try testing.expectError(error.HashMismatch, f.update(false, &pages));
    try testing.expectError(error.NotFound, f.update(false, pages[0..2]));
    try testing.expectError(error.SizeMismatch, f.update(false, &.{ pages[0], pages[1], .{ "another", "ab" } }));
    try f.expect("read me.txt", "old");
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, location ++ "/another", .{}));
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, ".yassp-backups", .{}));
}

test "manual update does not fall back after a malformed manifest or accept unverified deletion paths" {
    var f = try Fixture.init();
    defer f.deinit();
    try testing.expectError(error.InvalidMd5, f.update(false, &.{
        .{ "updates2.dau", "broken" },
        .{ "updates.txt", "file,read%20me.txt" ++ new },
        .{ "read%20me.txt", "new" },
    }));
    try testing.expectError(error.FileTooBig, f.update(true, &.{.{
        "updates2.dau", "read%20me.txt\x0122af645d1859cb5ca6da0c484f1f37ea\x01size=67108865",
    }}));
    try testing.expectError(error.UnsafePath, f.update(false, &.{
        .{ "updates2.dau", "delete.txt\x016336ab54054eb98a1afbd17a56a0f825" },
        .{ "delete.txt", "../outside" },
    }));
    try f.expect("read me.txt", "old");
}

test "manual update rejects stale or wrong kind targets, traversal, aliases, private data and links" {
    var f = try Fixture.init();
    defer f.deinit();
    const a = f.arena.allocator();
    const base = try f.tmp.dir.realPathFileAlloc(io, ".", a);
    const root = try f.tmp.dir.realPathFileAlloc(io, location, a);
    const inode = (try f.tmp.dir.statFile(io, location, .{})).inode;
    var progress: Progress = .{ .kind = .ghost };
    try testing.expectError(error.InstallConflict, run(io, a, base, root, inode ^ 1, "http://127.0.0.1/", &progress, null));
    progress.kind = .balloon;
    try testing.expectError(error.UnsafePath, run(io, a, base, root, inode, "http://127.0.0.1/", &progress, null));
    for ([_]Bytes{ "../escape", "ghost/master/PrOfIlE/save", "ghost/master/yaya_variable.cfg", "shell/.git/config", "AUX.txt", "Read%20Me.txt", "a" ++ old ++ "A/b", "dup" ++ old ++ "dup" }) |path| {
        const manifest = try std.mem.concat(a, u8, &.{ path, new });
        try testing.expectError(error.UnsafePath, f.update(false, &.{.{ "updates2.dau", manifest }}));
    }
    if (@import("builtin").os.tag != .windows) {
        try f.tmp.dir.symLink(io, "../../..", location ++ "/link", .{ .is_directory = true });
        try testing.expectError(error.UnsafePath, f.update(true, &.{.{ "updates2.dau", "link/file" ++ new }}));
        try f.tmp.dir.deleteFile(io, location ++ "/link");
        try f.tmp.dir.hardLink(location ++ "/read me.txt", f.tmp.dir, "other", io, .{});
        try testing.expectError(error.UnsafePath, f.update(false, &.{.{ "updates2.dau", "read%20me.txt" ++ new }}));
    }
    try f.expect("read me.txt", "old");
}

test "manual update refuses an empty or malformed merged Ghost descriptor without swapping" {
    var f = try Fixture.init();
    defer f.deinit();
    const path = "ghost/master/descript.txt";
    for ([_]Page{ .{ "d41d8cd98f00b204e9800998ecf8427e", "" }, .{ "be7732c77ea38039f840c2cad41cf76d", "not valid" } }) |bad| {
        const manifest = try std.mem.concat(f.arena.allocator(), u8, &.{ path ++ "\x01", bad[0] });
        try testing.expectError(error.InvalidDescriptor, f.update(false, &.{ .{ "updates2.dau", manifest }, .{ path, bad[1] } }));
        try f.expect(path, descriptor);
        try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, ".yassp-backups", .{}));
    }
}

test "manual update never publishes or prunes private var content and bounds delete control files" {
    var f = try Fixture.init();
    defer f.deinit();
    const path = "ghost/master/VaR/state";
    try f.put(path, "old");
    try f.put("updates2.dau", path ++ old);
    try testing.expectError(error.UnsafePath, f.update(true, &.{.{ "updates2.dau", path ++ new }}));
    try testing.expectError(error.FileTooBig, f.update(true, &.{.{
        "updates2.dau", "delete3.txt\x01bc606ca69d042d3824eb4e1c3e8a6f4b\x01size=8388609",
    }}));
    try testing.expectEqual(1, try f.update(false, &.{
        .{ "updates2.dau", "delete3.txt\x01bc606ca69d042d3824eb4e1c3e8a6f4b" },
        .{ "delete3.txt", "ghost\\master\\VaR\\" },
    }));
    try f.expect(path, "old");
}

test "manual update deletion uses the last installed inventory across either format switch" {
    inline for (.{ false, true }) |dau_first| {
        var f = try Fixture.init();
        defer f.deinit();
        try f.put("old.txt", "old");
        try f.put("updates2.dau", "old.txt" ++ old);
        try f.put("updates.txt", "file,old.txt" ++ old);
        const dau = "updates2.dau";
        const txt = "updates.txt";
        const remove = "delete.txt\x0105bef20a8f26b8f57160876836f53388";
        try testing.expectEqual(1, try f.update(false, &.{
            if (dau_first) .{ dau, "old.txt" ++ new } else .{ txt, "file,old.txt" ++ new },
            .{ "old.txt", "new" },
        }));
        const next = [_]Page{
            if (dau_first) .{ txt, "file," ++ remove } else .{ dau, remove },
            .{ "delete.txt", "old.txt" },
        };
        try testing.expectEqual(2, try f.update(true, &next));
        try f.expect("old.txt", "new");
        try testing.expectEqual(2, try f.update(false, &next));
        try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, location ++ "/old.txt", .{}));
    }
}

test "manual update delete lists remove only unchanged formerly distributed files after successful publication" {
    var f = try Fixture.init();
    defer f.deinit();
    try f.put("updates2.dau", "res/obsolete" ++ old ++ "res/edited" ++ old ++ "save.dat" ++ old ++ "profile/mine.txt" ++ old);
    try f.put("res/obsolete", "old");
    try f.put("res/edited", "new");
    try f.put("res/untracked", "old");
    try f.put("save.dat", "old");
    try f.put("profile/mine.txt", "old");
    const pages = [_]Page{
        .{ "updates2.dau", "delete1.txt\x01db0132a1f2b8749a2b2a3271519eb05c\x01size=34\x01\r\n" },
        .{ "delete1.txt", "res\\\r\nprofile\\mine.txt\r\nsave.dat\r\n" },
    };
    try testing.expectEqual(2, try f.update(true, &pages));
    try f.expect("res/obsolete", "old");
    try f.tmp.dir.writeFile(io, .{ .sub_path = ".yassp-backups", .data = "block publication" });
    if (f.update(false, &pages)) |_| return error.ExpectedFailure else |_| {}
    try f.expect("res/obsolete", "old");
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, location ++ "/delete1.txt", .{}));
    try f.tmp.dir.deleteFile(io, ".yassp-backups");
    try testing.expectEqual(2, try f.update(false, &pages));
    try testing.expectError(error.FileNotFound, f.tmp.dir.access(io, location ++ "/res/obsolete", .{}));
    try f.expect("res/edited", "new");
    try f.expect("res/untracked", "old");
    try f.expect("profile/mine.txt", "old");
    try f.expect("save.dat", "old");
}
