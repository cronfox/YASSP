//! Decode only during playback: token.raw and command arguments remain script
//! data for inspection and translation. A decoded backslash never starts a tag.
const std = @import("std");
const Token = @import("../sakura.zig").Token;
const Bytes = []const u8;
const Entity = struct { Bytes, Bytes };
const entities: []const Entity = @import("entities.zon");

fn order(name: Bytes, entity: Entity) std.math.Order {
    return std.mem.order(u8, name, entity[0]);
}

fn number(value: Bytes, hex: bool, ascii: bool, buf: *[4]u8) Bytes {
    // Do not accept Zig digit separators, signed values or other radix prefixes.
    if (std.mem.findScalar(u8, value, '_') != null) return "";
    const cp = std.fmt.parseUnsigned(u21, value, if (hex) 16 else 10) catch return "";
    if (cp == 0 or (ascii and cp > 0x7f)) return "";
    const n = std.unicode.utf8Encode(cp, buf) catch return "";
    return buf[0..n];
}

/// A null result is not a text token. Invalid references emit no characters.
/// The result borrows the token, static entity data or the caller's scratch.
pub fn text(token: *const Token, buf: *[4]u8) ?Bytes {
    if (token.kind == .text) return token.text;
    if (token.kind != .command or token.args.len != 1) return null;
    const value = token.args[0];
    if (std.mem.eql(u8, token.name, "&")) {
        if (std.mem.cutPrefix(u8, value, "#")) |digits| {
            const hex = digits.len > 0 and std.ascii.toLower(digits[0]) == 'x';
            return number(digits[@intFromBool(hex)..], hex, false, buf);
        }
        const index = std.sort.binarySearch(Entity, entities, value, order) orelse return "";
        return entities[index][1];
    }
    const ascii = std.mem.eql(u8, token.name, "_m");
    if (!ascii and !std.mem.eql(u8, token.name, "_u")) return null;
    const hex = value.len >= 2 and value[0] == '0' and std.ascii.toLower(value[1]) == 'x';
    return number(if (hex) value[2..] else value, hex, ascii, buf);
}
