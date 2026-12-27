//! Only the profile owns the cache. Never write inside the installed provider.
const std = @import("std");
const ical = @import("ical.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;

const Sha256 = std.crypto.hash.sha2.Sha256;
pub const Key = [Sha256.digest_length]u8;

// The same installation directory can be reused for a different subscription.
// Keep the full URL (including private query parameters) out of the filename.
pub fn key(root: Bytes, url: Bytes) !Key {
    if (!std.fs.path.isAbsolute(root)) return error.InvalidPath;
    var hash = Sha256.init(.{});
    hash.update(root);
    hash.update("\x00");
    hash.update(url);
    return hash.finalResult();
}

fn filename(id: Key) [84]u8 {
    return ".yassp-calendar-".* ++ std.fmt.bytesToHex(id, .lower) ++ ".ics".*;
}

pub fn cachePath(a: Allocator, base: Bytes, id: Key) !Bytes {
    if (!std.fs.path.isAbsolute(base)) return error.InvalidPath;
    return std.fs.path.join(a, &.{ base, &filename(id) });
}

pub fn store(io: Io, a: Allocator, base: Bytes, id: Key, input: Bytes) !usize {
    const events = try ical.parse(a, input);
    const dir = try Io.Dir.openDirAbsolute(io, base, .{ .follow_symlinks = false });
    defer dir.close(io);
    const name = filename(id);
    var file = try dir.createFileAtomic(io, &name, .{
        .replace = true,
        .permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file,
    });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, input);
    try file.replace(io);
    return events.len;
}

// Missing or invalid individual caches don't hide schedules from other sensors.
pub fn load(io: Io, a: Allocator, dir: Io.Dir, id: Key, budget: *usize) ![]const ical.Event {
    const name = filename(id);
    const stat = dir.statFile(io, &name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    if (stat.kind != .file or stat.size > ical.max_bytes) return &.{};
    if (stat.size > budget.*) return error.CalendarTooLarge;
    budget.* -= @intCast(stat.size);
    const file = try dir.openFile(io, &name, .{ .follow_symlinks = false });
    defer file.close(io);
    const bytes = try a.alloc(u8, @intCast(stat.size));
    if (try file.readPositionalAll(io, bytes, 0) != bytes.len) return &.{};
    return ical.parse(a, bytes) catch |err| switch (err) {
        error.InvalidCalendar, error.CalendarTooLarge => &.{},
        else => return err,
    };
}

const example = "BEGIN:VCALENDAR\r\nVERSION:2.0\r\nBEGIN:VEVENT\r\nDTSTART:20260201\r\nSUMMARY:Demo\r\nEND:VEVENT\r\nEND:VCALENDAR\r\n";

test "calendar invalid responses preserve the previous handoff, empty responses replace only their sensor" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const one = try key(try std.fs.path.join(a, &.{ base, "one", "sensor" }), "https://example.org/dates");
    const two = try key(try std.fs.path.join(a, &.{ base, "two", "sensor" }), "https://example.org/dates");
    try testing.expectEqual(1, try store(io, a, base, one, example));
    _ = try store(io, a, base, two, example);
    try testing.expectError(error.InvalidCalendar, store(io, a, base, one, example ++ "trailer"));
    const file = try cachePath(a, base, one);
    try testing.expect(std.fs.path.isAbsolute(file) and std.mem.endsWith(u8, file, ".ics"));
    try testing.expectEqualStrings(example, try Io.Dir.cwd().readFileAlloc(io, file, a, .limited(4096)));
    try testing.expectEqual(0, try store(io, a, base, one, "BEGIN:VCALENDAR\nVERSION:2.0\nEND:VCALENDAR\n"));
    var budget: usize = 1024;
    try testing.expectEqual(0, (try load(io, a, tmp.dir, one, &budget)).len);
    try testing.expectEqualStrings("Demo", (try load(io, a, tmp.dir, two, &budget))[0].text);
}

test "calendar handoff and schedule miss a different subscription in the same directory" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const root = try std.fs.path.join(a, &.{ base, "sensor" });
    const old = try key(root, "https://example.org/calendar?list=old");
    const new = try key(root, "https://example.org/calendar?list=new");
    _ = try store(io, a, base, old, example);
    var budget: usize = 1024;
    try testing.expectEqual(0, (try load(io, a, tmp.dir, new, &budget)).len);
    try testing.expectError(error.FileNotFound, Io.Dir.cwd().access(io, try cachePath(a, base, new), .{}));
}

test "calendar does not read or write through a substituted cache symlink" {
    if (@import("builtin").os.tag == .windows) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const id = try key(try std.fs.path.join(a, &.{ base, "sensor" }), "https://example.org/dates");
    const name = std.fs.path.basename(try cachePath(a, base, id));
    try tmp.dir.writeFile(io, .{ .sub_path = "outside.ics", .data = example });
    try tmp.dir.symLink(io, "outside.ics", name, .{});
    var budget: usize = 1024;
    try testing.expectEqual(0, (try load(io, a, tmp.dir, id, &budget)).len);
    _ = try store(io, a, base, id, "BEGIN:VCALENDAR\nVERSION:2.0\nEND:VCALENDAR\n");
    try testing.expectEqualStrings(example, try tmp.dir.readFileAlloc(io, "outside.ics", a, .limited(4096)));
    try testing.expectEqual(Io.File.Kind.file, (try tmp.dir.statFile(io, name, .{ .follow_symlinks = false })).kind);
}
