//! WinZip AE-1/AE-2 adapter. ZIP's little-endian counter starts at one;
//! authenticate the entire encrypted member before exposing it to a decoder.
const std = @import("std");
const crypto = std.crypto;
const aes = crypto.core.aes;
const Hmac = crypto.auth.hmac.HmacSha1;
const Bytes = []const u8;

pub const method: std.zip.CompressionMethod = @fromBackingInt(99);
pub const extra = "\x01\x99\x07\x00\x02\x00AE\x03\x00\x00"; // AE-2, AES-256, stored
pub const overhead = 16 + 2 + 10;

pub const Format = struct {
    version: u16,
    strength: u8,
    compression: std.zip.CompressionMethod,

    pub fn parse(data: Bytes) !Format {
        if (data.len != 7 or !std.mem.eql(u8, data[2..4], "AE")) return error.ZipInvalid;
        const version = std.mem.readInt(u16, data[0..2], .little);
        if (version != 1 and version != 2) return error.UnsupportedCompressionMethod;
        if (data[4] != 1 and data[4] != 3) return error.UnsupportedCompressionMethod;
        return .{ .version = version, .strength = data[4], .compression = @fromBackingInt(std.mem.readInt(u16, data[5..7], .little)) };
    }

    pub fn size(f: Format) u64 {
        return if (f.strength == 3) overhead else 8 + 2 + 10;
    }
};

fn transform(comptime Cipher: type, key: [Cipher.key_bits / 8]u8, data: []u8) void {
    var ctx = Cipher.initEnc(key);
    defer crypto.secureZero(u8, std.mem.asBytes(&ctx));
    var counter: [16]u8 = @splat(0);
    counter[0] = 1;
    crypto.core.modes.ctr(@TypeOf(ctx), ctx, data, data, counter, .little);
}

pub fn encrypt(io: std.Io, w: *std.Io.Writer, data: []u8, password: Bytes) !void {
    var salt: [16]u8 = undefined;
    try io.randomSecure(&salt);
    var key: [66]u8 = undefined;
    defer crypto.secureZero(u8, &key);
    try crypto.pwhash.pbkdf2(&key, password, &salt, 1000, Hmac);
    try w.writeAll(&salt);
    try w.writeAll(key[64..]);
    transform(aes.Aes256, key[0..32].*, data);
    var mac: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&mac, data, key[32..64]);
    try w.writeAll(data);
    try w.writeAll(mac[0..10]);
}

pub fn decrypt(f: Format, member: []u8, password: Bytes) ![]u8 {
    if (member.len < f.size()) return error.ZipInvalid;
    const n: usize = if (f.strength == 3) 32 else 16;
    const salt = member[0 .. n / 2];
    const verifier = member[salt.len..][0..2];
    const data = member[salt.len + 2 .. member.len - 10];
    var key: [66]u8 = undefined;
    defer crypto.secureZero(u8, &key);
    try crypto.pwhash.pbkdf2(key[0 .. 2 * n + 2], password, salt, 1000, Hmac);
    if (!crypto.timing_safe.eql([2]u8, verifier.*, key[2 * n ..][0..2].*)) return error.PasswordMismatch;
    var mac: [Hmac.mac_length]u8 = undefined;
    Hmac.create(&mac, data, key[n .. 2 * n]);
    if (!crypto.timing_safe.eql([10]u8, mac[0..10].*, member[member.len - 10 ..][0..10].*)) return error.ZipMismatchCrc32;
    if (n == 32) transform(aes.Aes256, key[0..32].*, data) else transform(aes.Aes128, key[0..16].*, data);
    return data;
}
