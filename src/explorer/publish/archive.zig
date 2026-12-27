//! Single-pass UTF-8, stored ZIP32 entries. Bound the finished archive as well
//! as its payload to the limits enforced by nar/archive.zig.
const std = @import("std");
const zip = std.zip;
const Bytes = []const u8;
const Archive = @This();
const aes = @import("../../nar/zip_aes.zig");
const Entry = struct {
    path: Bytes,
    size: u32,
    crc: u32,
    offset: u32,
    executable: bool,
    encrypted: bool,

    fn compressed(e: Entry) u32 {
        return e.size + if (e.encrypted) @as(u32, aes.overhead) else 0;
    }
};
const flags: u16 = 0x0808; // UTF-8, data descriptor
const date = 0x21; // 1980-01-01 (minimum DOS date)

writer: std.Io.File.Writer,
a: std.mem.Allocator,
entries: std.ArrayList(Entry) = .empty,
size: u64 = @sizeOf(zip.EndRecord),
crc: std.hash.Crc32 = .init(),

pub fn begin(self: *Archive, path: Bytes, len: u64, executable: bool) !void {
    try self.header(path, len, executable, false);
}

fn header(self: *Archive, path: Bytes, len: u64, executable: bool, encrypted: bool) !void {
    self.size += @sizeOf(zip.LocalFileHeader) + @sizeOf(zip.CentralDirectoryFileHeader) + 16 + path.len * 2 + len;
    if (encrypted) self.size += aes.overhead + 2 * aes.extra.len;
    if (self.entries.items.len >= 65534 or self.size > 1 << 30 or len > 256 << 20) return error.PackageTooLarge;
    self.crc = .init();
    try self.entries.append(self.a, .{
        .path = path,
        .size = @intCast(len),
        .crc = 0,
        .offset = @intCast(self.writer.logicalPos()),
        .executable = executable,
        .encrypted = encrypted,
    });
    const entry = self.entries.items[self.entries.items.len - 1];
    const w = &self.writer.interface;
    try w.writeStruct(zip.LocalFileHeader{
        .signature = zip.local_file_header_sig,
        .version_needed_to_extract = if (encrypted) 51 else 20,
        .flags = @bitCast(flags | @as(u16, @intFromBool(encrypted))),
        .compression_method = if (encrypted) aes.method else .store,
        .last_modification_time = 0,
        .last_modification_date = date,
        .crc32 = 0,
        .compressed_size = entry.compressed(),
        .uncompressed_size = entry.size,
        .filename_len = @intCast(path.len),
        .extra_len = if (encrypted) aes.extra.len else 0,
    }, .little);
    try w.writeAll(path);
    if (encrypted) try w.writeAll(aes.extra);
}

pub fn write(self: *Archive, data: Bytes) !void {
    self.crc.update(data);
    try self.writer.interface.writeAll(data);
}

pub fn end(self: *Archive) !void {
    const entry = &self.entries.items[self.entries.items.len - 1];
    if (!entry.encrypted) entry.crc = self.crc.final();
    const w = &self.writer.interface;
    try w.writeAll("PK\x07\x08");
    try w.writeInt(u32, entry.crc, .little);
    try w.writeInt(u32, entry.compressed(), .little);
    try w.writeInt(u32, entry.size, .little);
}

pub fn add(self: *Archive, path: Bytes, data: Bytes) !void {
    try self.begin(path, data.len, false);
    try self.write(data);
    try self.end();
}

/// Consumes the mutable member buffer in place; never writes plaintext.
pub fn addEncrypted(self: *Archive, io: std.Io, path: Bytes, data: []u8, password: Bytes) !void {
    try self.header(path, data.len, false, true);
    try aes.encrypt(io, &self.writer.interface, data, password);
    try self.end();
}

pub fn finish(self: *Archive) !void {
    const offset = self.writer.logicalPos();
    const w = &self.writer.interface;
    if (self.entries.items.len == 0) return error.EmptyPackage;
    for (self.entries.items) |e| {
        try w.writeStruct(zip.CentralDirectoryFileHeader{
            .signature = zip.central_file_header_sig,
            .version_made_by = 0x0314,
            .version_needed_to_extract = if (e.encrypted) 51 else 20,
            .flags = @bitCast(flags | @as(u16, @intFromBool(e.encrypted))),
            .compression_method = if (e.encrypted) aes.method else .store,
            .last_modification_time = 0,
            .last_modification_date = date,
            .crc32 = e.crc,
            .compressed_size = e.compressed(),
            .uncompressed_size = e.size,
            .filename_len = @intCast(e.path.len),
            .extra_len = if (e.encrypted) aes.extra.len else 0,
            .comment_len = 0,
            .disk_number = 0,
            .internal_file_attributes = 0,
            .external_file_attributes = if (e.executable) 0o100755 << 16 else 0o100644 << 16,
            .local_file_header_offset = e.offset,
        }, .little);
        try w.writeAll(e.path);
        if (e.encrypted) try w.writeAll(aes.extra);
    }
    try w.writeStruct(zip.EndRecord{
        .signature = zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = @intCast(self.entries.items.len),
        .record_count_total = @intCast(self.entries.items.len),
        .central_directory_size = @intCast(self.writer.logicalPos() - offset),
        .central_directory_offset = @intCast(offset),
        .comment_len = 0,
    }, .little);
    try w.flush();
}
