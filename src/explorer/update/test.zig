const std = @import("std");
const testing = std.testing;
const io = testing.io;
const Bytes = []const u8;
const run = @import("../update.zig").run;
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
            const route = std.mem.cutPrefix(u8, request, "GET /demo/") orelse break null;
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
        return run(io, a, base, root, inode, .ghost, url, check);
    }
};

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
    try testing.expectError(error.InstallConflict, run(io, a, base, root, inode ^ 1, .ghost, "http://127.0.0.1/", false));
    try testing.expectError(error.UnsafePath, run(io, a, base, root, inode, .balloon, "http://127.0.0.1/", false));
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
