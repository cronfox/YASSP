const std = @import("std");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Io = std.Io;

pub const Footer = struct { script: Bytes, sender: Bytes, age: u32, hwnd: u32 };
pub const Delivery = struct { script: Bytes, packet: Bytes, hwnd: u32 };

fn decimal(value: Bytes) !u32 {
    if (std.mem.findNone(u8, value, "0123456789") != null) return error.InvalidFooter;
    return std.fmt.parseUnsigned(u32, value, 10) catch return error.InvalidFooter;
}

const Parsed = struct { footer: Footer, age_text: Bytes };

fn split(raw: Bytes) !?Parsed {
    if (std.mem.findAny(u8, raw, "\r\n\x00") != null or !std.unicode.utf8ValidateSlice(raw))
        return error.InvalidFooter;
    const parts = std.mem.cutScalar(u8, raw, 1) orelse return null;
    if (parts[0].len == 0) return error.InvalidFooter;
    const body = std.mem.cutSuffix(u8, parts[1], "\x01") orelse return error.InvalidFooter;
    var lines = std.mem.splitScalar(u8, body, 1);
    if (!std.mem.eql(u8, lines.next().?, "COMMUNICATE SHIORI/1.1")) return error.InvalidFooter;

    var sender: ?Bytes = null;
    var age: ?Bytes = null;
    var hwnd: ?u32 = null;
    while (lines.next()) |line| {
        if (std.mem.cutPrefix(u8, line, "Sender: ")) |name| {
            if (sender != null or std.mem.trim(u8, name, " \t").len == 0) return error.InvalidFooter;
            for (name) |c| if (std.ascii.isControl(c)) return error.InvalidFooter;
            sender = name;
        } else if (std.mem.cutPrefix(u8, line, "Age: ")) |value| {
            if (age != null) return error.InvalidFooter;
            age = value;
        } else if (std.mem.cutPrefix(u8, line, "TargetHWnd: ")) |value| {
            if (hwnd != null) return error.InvalidFooter;
            hwnd = switch (try decimal(value)) {
                0, 0xffff, std.math.maxInt(u32) => return error.InvalidFooter,
                else => |n| n,
            };
        } else return error.InvalidFooter;
    }
    const text = age orelse return error.InvalidFooter;
    return .{
        .footer = .{
            .script = parts[0],
            .sender = sender orelse return error.InvalidFooter,
            .age = try decimal(text),
            .hwnd = hwnd orelse return error.InvalidFooter,
        },
        .age_text = text,
    };
}

/// Borrows from the decoded DLL output or incoming OnCommunicate Reference1.
pub fn parse(raw: Bytes) !?Footer {
    return (try split(raw) orelse return null).footer;
}

/// Only script borrows raw. The callback owns packet independently of the DLL.
pub fn prepare(a: Allocator, raw: Bytes, reply_to: ?u32) !?Delivery {
    const parsed = try split(raw) orelse return null;
    const age = if (reply_to) |n| blk: {
        if (n >= 64) return error.GenerationLimit;
        break :blk n + 1;
    } else 0;

    // The receiver gets the complete sentence, not just the displayed script.
    // Replace only the generation so a DLL cannot restart the conversation.
    const offset = @intFromPtr(parsed.age_text.ptr) - @intFromPtr(raw.ptr);
    const packet = try a.print("COMMUNICATE SSTP/1.1\r\nCharset: UTF-8\r\nSender: {s}\r\nSentence: {s}{d}{s}\r\n\r\n", .{
        parsed.footer.sender, raw[0..offset], age, raw[offset + parsed.age_text.len ..],
    });
    return .{ .script = parsed.footer.script, .packet = packet, .hwnd = parsed.footer.hwnd };
}

/// Call only from the isolated delivery callback, never during DLL dispatch.
pub fn send(io: Io, a: Allocator, item: Delivery) !void {
    const direct = @import("../sstp/direct.zig");
    const protocol = @import("../protocol.zig");
    // Decimal destinations bypass Direct's name lookup. Check live FMO state
    // here, not before playback when the target can still disappear.
    if (!try direct.registeredWindow(a, item.hwnd)) return error.GhostNotFound;
    var buf: [10]u8 = undefined;
    const target = std.fmt.bufPrint(&buf, "{d}", .{item.hwnd}) catch unreachable;
    const raw = try direct.exchange(io, a, target, item.packet);
    defer a.free(raw);
    const reply = try protocol.parse(a, raw);
    defer a.free(reply.headers);
    const status = reply.status orelse return error.InvalidResponse;
    if (reply.protocol != .sstp or status < 200 or status >= 300) return error.DeliveryFailed;
}

const testing = std.testing;

test "COMMUNICATE/1.1 distinguishes dialogue from ordinary script and does not play its footer" {
    try testing.expect(try prepare(testing.allocator, "\\0COMMUNICATE SHIORI/1.1\\e", null) == null);
    const raw = "\\h\\s0楽しい？\\e\x01COMMUNICATE SHIORI/1.1\x01Sender: さくら\x01Age: 0\x01TargetHWnd: 1024\x01";
    const item = (try prepare(testing.allocator, raw, null)).?;
    defer testing.allocator.free(item.packet);
    try testing.expectEqualStrings("\\h\\s0楽しい？\\e", item.script);
    try testing.expectEqual(1024, item.hwnd);
    try testing.expectEqualStrings("COMMUNICATE SSTP/1.1\r\nCharset: UTF-8\r\nSender: さくら\r\nSentence: " ++ raw ++ "\r\n\r\n", item.packet);
}

test "COMMUNICATE/1.1 uses received generation, not the DLL's counter, and bounds replies" {
    const before = "hi\\e\x01COMMUNICATE SHIORI/1.1\x01TargetHWnd: 000123\x01Age: ";
    const after = "\x01Sender: A B\x01";
    const raw = before ++ "9" ++ after;
    const packet = "COMMUNICATE SSTP/1.1\r\nCharset: UTF-8\r\nSender: A B\r\nSentence: " ++ before;
    const first = (try prepare(testing.allocator, raw, null)).?;
    defer testing.allocator.free(first.packet);
    try testing.expectEqualStrings(packet ++ "0" ++ after ++ "\r\n\r\n", first.packet);
    const received = (try parse(before ++ "63" ++ after)).?;
    const reply = (try prepare(testing.allocator, raw, received.age)).?;
    defer testing.allocator.free(reply.packet);
    try testing.expectEqual(123, reply.hwnd);
    try testing.expectEqualStrings(packet ++ "64" ++ after ++ "\r\n\r\n", reply.packet);
    try testing.expectError(error.GenerationLimit, prepare(testing.allocator, raw, 64));
    try testing.expectError(error.GenerationLimit, prepare(testing.allocator, raw, std.math.maxInt(u32)));
}

test "COMMUNICATE/1.1 rejects malformed, ambiguous and injected headers and unsafe handles" {
    const head = "\\0hi\\e\x01COMMUNICATE SHIORI/1.1\x01";
    const target = "TargetHWnd: 123\x01";
    const fields = "Sender: A\x01Age: 0\x01" ++ target;
    const to = head ++ "Sender: A\x01Age: 0\x01TargetHWnd: ";
    for ([_][]const u8{
        "\x01COMMUNICATE SHIORI/1.1\x01" ++ fields,
        "hi\\e\x01COMMUNICATE SHIORI/1.2\x01" ++ fields,
        "bad\r\nHWnd: 5" ++ head ++ fields,
        "bad\x00" ++ head ++ fields,
        head ++ "Sender: \x01Age: 0\x01" ++ target,
        head ++ "Sender:   \x01Age: 0\x01" ++ target,
        head ++ "Sender: A\r\nHWnd: 5\x01Age: 0\x01" ++ target,
        head ++ "Sender: \xff\x01Age: 0\x01" ++ target,
        head ++ "Sender: A\x01" ++ target,
        head ++ "Sender: A\x01Age: 4294967296\x01" ++ target,
        head ++ "Sender: A\x01Age: -1\x01" ++ target,
        head ++ fields ++ "Sender: B\x01",
        head ++ fields ++ "Age: 0\x01",
        head ++ fields ++ target,
        head ++ fields ++ "HWnd: 1\x01",
        head ++ fields ++ "\x01",
        head ++ fields ++ "trailing",
        to ++ "123",
        to ++ "\x01",
        to ++ "1_0\x01",
        to ++ "+1\x01",
        to ++ "0x10\x01",
        to ++ "0\x01",
        to ++ "65535\x01",
        to ++ "4294967295\x01",
        to ++ "4294967296\x01",
    }) |raw| try testing.expectError(error.InvalidFooter, parse(raw));
}
