//! One local snapshot per SHIORI startup. Native names may belong to a
//! temporary font configuration or to a single GDI callback.
const std = @import("std");
const t = @import("../live_types.zig");
const charset = @import("../charset.zig");
const Bytes = t.Bytes;
const Catalog = @This();

arena: std.mem.Allocator,
encoding: Bytes,
names: std.array_hash_map.String(void) = .empty,
remaining: usize = @import("../ipc.zig").max_payload - 4096,

pub fn add(self: *Catalog, name: Bytes) !void {
    // Reserve header space and up to two wire bytes per UTF-8 byte (GB18030).
    const header = "Reference65535: \r\n".len;
    if (self.names.count() > std.math.maxInt(u16) or name.len > (self.remaining -| header) / 2) return;
    if (std.mem.trim(u8, name, " ").len == 0) return;
    for (name) |c| if (std.ascii.isControl(c)) return;
    charset.check(name, self.encoding) catch return;
    const slot = try self.names.getOrPut(self.arena, name);
    if (slot.found_existing) return;
    slot.key_ptr.* = try self.arena.dupe(u8, name);
    self.remaining -= header + name.len * 2;
}

fn notification(self: *const Catalog) !?t.Event {
    if (self.names.count() == 0) return null;
    const refs = try self.arena.alloc(?Bytes, self.names.count());
    for (refs, self.names.keys()) |*ref, name| ref.* = name;
    return .{ .id = "OnNotifyFontInfo", .notify = true, .refs = refs };
}

pub fn event(arena: std.mem.Allocator, encoding: Bytes) !?t.Event {
    var catalog: Catalog = .{ .arena = arena, .encoding = encoding };
    defer catalog.names.deinit(arena);
    switch (@import("builtin").os.tag) {
        .linux => try @import("linux_font.zig").families(&catalog),
        .windows => try @import("windows_font.zig").families(&catalog),
        else => return null,
    }
    return catalog.notification();
}

test "font notification owns unique, wire-safe names representable in the Ghost charset" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    var catalog: Catalog = .{ .arena = pool.allocator(), .encoding = "CP932" };
    try catalog.add("");
    try catalog.add(" ");
    try catalog.add("bad\r\nReference1: injected");
    try catalog.add("bad\x00tail");
    try catalog.add("\xff");
    try catalog.add("\u{20000}");
    try std.testing.expect(try catalog.notification() == null);
    var transient = "明朝".*;
    try catalog.add(&transient);
    @memset(&transient, 'x');
    try catalog.add("明朝");
    try catalog.add("Example Sans");
    const ev = (try catalog.notification()).?;
    try std.testing.expectEqualDeep(@as([]const ?Bytes, &.{ "明朝", "Example Sans" }), ev.refs);
}
