const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const zip = std.zip;
const n = @import("types.zig");
const Bytes = n.Bytes;
const charset = @import("../charset.zig");
const filename = @import("../filename.zig");
const flate = std.compress.flate;
const sdk = @import("lzma_sdk");
const method_lzma: zip.CompressionMethod = @fromBackingInt(14);

const max_entries = 65536;
const max_file = 256 << 20;
const max_total = 1 << 30;
const max_path = 4096;
const sentinel = std.math.maxInt(u32);
const Entry = zip.Iterator.Entry;
const aes = @import("zip_aes.zig");

pub const Stats = struct { files: usize = 0, bytes: u64 = 0, archive: u64 = 0 };

/// Script operations are smaller than package installs, cancellable, and must
/// never grant executable permissions, even for a Unix ZIP carrying mode bits.
pub const Runtime = struct {
    password: Bytes,
    cancel: *const Io.Event,

    pub const entry_limit = 4096;
    pub const file_limit = 16 << 20;
    pub const total_limit = 64 << 20;
    pub const archive_limit = 80 << 20;

    fn check(self: Runtime) !void {
        if (self.cancel.isSet()) return error.Canceled;
    }
};

const Record = struct {
    entry: Entry,
    attributes: u32,
    unix: bool,
    zip64_sizes: bool,
    encryption: ?aes.Format = null,

    fn before(_: void, a: Record, b: Record) bool {
        return a.entry.file_offset < b.entry.file_offset;
    }
};

/// `dest` is private to the caller, empty and discarded on any error. Only
/// create new objects, never open an existing path for writing or execution.
pub fn extract(io: Io, gpa: Allocator, path: Bytes, dest: Io.Dir) !void {
    const cwd = Io.Dir.cwd();
    if ((try cwd.statFile(io, path, .{ .follow_symlinks = false })).kind != .file)
        return error.ZipSpecialFile;
    const input = try cwd.openFile(io, path, .{ .follow_symlinks = false });
    defer input.close(io);
    _ = try extractOpened(io, gpa, input, dest, null);
}

pub fn extractOpened(io: Io, gpa: Allocator, input: Io.File, dest: Io.Dir, runtime: ?Runtime) !Stats {
    const stat = try input.stat(io);
    if (runtime != null and stat.size > Runtime.archive_limit) return error.ZipTooLarge;
    if (stat.kind != .file) return error.ZipSpecialFile;
    if (stat.size > max_total) return error.ZipTooLarge;
    if (stat.size == 0) return error.ZipEmpty;

    var index_buf: [max_path]u8 = undefined;
    var index = Io.File.Reader.initSize(input, io, &index_buf, stat.size);
    var it = try iterator(&index, stat.size);
    const records = try directory(gpa, &it, runtime);
    defer gpa.free(records);

    var arena = std.heap.ArenaAllocator.init(gpa);
    defer arena.deinit();
    var tree: Tree = .{ .gpa = gpa, .names = arena.allocator(), .limit = if (runtime != null) Runtime.entry_limit * 2 else max_entries * 2 };
    defer tree.nodes.deinit(gpa);

    var buf: [max_path]u8 = undefined;
    var local = Io.File.Reader.initSize(input, io, &buf, stat.size);
    var result: Stats = .{ .archive = stat.size };
    // Decoder tables cost work even for zero-length LZMA entries.
    var model_budget: usize = if (runtime != null) Runtime.total_limit else max_total;
    for (records, 0..) |record, i| {
        if (runtime) |rt| try rt.check();
        const entry = record.entry;
        const end = if (i + 1 == records.len) it.cd_zip_offset else records[i + 1].entry.file_offset;
        try index.seekTo(entry.header_zip_offset + @sizeOf(zip.CentralDirectoryFileHeader));
        const raw = try index.interface.take(entry.filename_len);
        try checkLocal(&local, record, raw, end);

        // A 0x5c trail byte (e.g. 表) isn't a separator until after CP932 decoding.
        var decoded_buf: [max_path * 5]u8 align(2) = undefined;
        var scratch = std.heap.FixedBufferAllocator.init(&decoded_buf);
        const name = if (std.unicode.utf8ValidateSlice(raw)) raw else blk: {
            if (@as(u16, @bitCast(entry.flags)) & 0x800 != 0) return error.ZipBadFilename;
            const decoded = charset.decode(scratch.allocator(), raw, "CP932") catch |err| switch (err) {
                error.InvalidEncoding => return error.ZipBadFilename,
                else => return err,
            };
            if (decoded.len > max_path) return error.ZipBadFilename;
            break :blk @constCast(decoded);
        };
        std.mem.replaceScalar(u8, name, '\\', '/');
        const slash = name[name.len - 1] == '/';
        const attr = record.attributes;
        const kind = (attr >> 16) & 0o170000;
        if ((kind != 0 and kind != 0o040000 and kind != 0o100000) or attr & 0x408 != 0)
            return error.ZipSpecialFile; // Unix special, DOS volume or reparse point
        const is_dir = slash or kind == 0o040000 or attr & 0x10 != 0;
        if (is_dir and (kind == 0o100000 or entry.uncompressed_size != 0)) return error.ZipInvalid;

        const relative = name[0 .. name.len - @intFromBool(slash)];
        const parent = try tree.register(io, dest, relative, is_dir, runtime != null);
        defer if (parent) |dir| dir.close(io);
        const file = if (is_dir) null else try (parent orelse dest).createFile(io, if (parent != null) std.fs.path.basename(relative) else relative, .{
            .exclusive = true,
            .permissions = if (Io.File.Permissions.has_executable_bit)
                .fromMode(if (runtime == null and record.unix and (attr >> 16) & 0o100 != 0) 0o700 else 0o600)
            else
                .default_file,
        });
        defer if (file) |f| f.close(io);
        try payload(gpa, &local, record, file, &model_budget, runtime);
        if (!is_dir) result.files += 1;
        result.bytes += entry.uncompressed_size;
    }
    if (result.files == 0) return error.ZipEmpty;
    return result;
}

// Check the ZIP64 locator before Iterator.init follows an untrusted u64
// offset. Only single-volume ZIPs are supported by std.zip.
fn iterator(reader: *Io.File.Reader, size: u64) !zip.Iterator {
    const tail = try zip.EndRecord.findFile(reader);
    var end = size - tail.comment_len - @sizeOf(zip.EndRecord);
    if (tail.need_zip64()) {
        if (end < @sizeOf(zip.EndLocator64) + @sizeOf(zip.EndRecord64)) return error.ZipTruncated;
        end -= @sizeOf(zip.EndLocator64);
        try reader.seekTo(end);
        const locator = try reader.interface.takeStruct(zip.EndLocator64, .little);
        end -= @sizeOf(zip.EndRecord64);
        if (locator.record_file_offset != end) return error.ZipInvalid;
    }
    const it = try zip.Iterator.init(reader);
    if (it.cd_record_count == 0) return error.ZipEmpty;
    if (it.cd_record_count > max_entries) return error.ZipTooLarge;
    if (it.cd_zip_offset > end or it.cd_size > end - it.cd_zip_offset) return error.ZipInvalid;
    return it;
}

// std.zip.Iterator refuses all encrypted members. Only opt in to WinZip
// AES for a runtime request with a password, never for a package install.
fn encryptedEntry(it: *zip.Iterator, h: zip.CentralDirectoryFileHeader, len: u64, encryption: *?aes.Format) !Entry {
    if (!std.mem.eql(u8, &h.signature, &zip.central_file_header_sig) or h.disk_number != 0) return error.ZipInvalid;
    if (h.compression_method != aes.method) return error.UnsupportedCompressionMethod;
    if (h.compressed_size == sentinel or h.uncompressed_size == sentinel or h.local_file_header_offset == sentinel)
        return error.ZipTooLarge;
    const offset = it.cd_zip_offset + it.cd_record_offset;
    const reader = it.input;
    try reader.seekTo(offset + @sizeOf(@TypeOf(h)) + h.filename_len);
    const end = reader.logicalPos() + h.extra_len;
    while (reader.logicalPos() < end) {
        if (end - reader.logicalPos() < 4) return error.ZipInvalid;
        const id = try reader.interface.takeInt(u16, .little);
        const size = try reader.interface.takeInt(u16, .little);
        const next = reader.logicalPos() + size;
        if (next > end) return error.ZipInvalid;
        if (id == 0x9901) {
            if (size != 7 or encryption.* != null) return error.ZipInvalid;
            encryption.* = try aes.Format.parse(try reader.interface.take(7));
        }
        try reader.seekTo(next);
    }
    const format = encryption.* orelse return error.ZipInvalid;
    if (h.compressed_size < format.size() or (format.version == 2 and h.crc32 != 0)) return error.ZipInvalid;
    if (h.compressed_size > Runtime.file_limit + (1 << 20)) return error.ZipTooLarge;
    it.cd_record_offset += len;
    it.cd_record_index += 1;
    return .{
        .version_needed_to_extract = h.version_needed_to_extract,
        .flags = h.flags,
        .compression_method = h.compression_method,
        .last_modification_time = h.last_modification_time,
        .last_modification_date = h.last_modification_date,
        .header_zip_offset = offset,
        .crc32 = h.crc32,
        .filename_len = h.filename_len,
        .compressed_size = h.compressed_size,
        .uncompressed_size = h.uncompressed_size,
        .file_offset = h.local_file_header_offset,
    };
}

fn directory(gpa: Allocator, it: *zip.Iterator, runtime: ?Runtime) ![]Record {
    if (runtime != null and it.cd_record_count > Runtime.entry_limit) return error.ZipTooLarge;
    const records = try gpa.alloc(Record, @intCast(it.cd_record_count));
    errdefer gpa.free(records);
    var total: u64 = 0;
    for (records) |*record| {
        if (runtime) |rt| try rt.check();
        // Iterator.Entry omits external attributes. Peek before next() and
        // check the record extent before std.zip adds its three u16 lengths.
        try it.input.seekTo(it.cd_zip_offset + it.cd_record_offset);
        const h = try it.input.interface.peekStruct(zip.CentralDirectoryFileHeader, .little);
        const len = @as(u64, @sizeOf(@TypeOf(h))) + h.filename_len + h.extra_len + h.comment_len;
        if (len > it.cd_size - it.cd_record_offset) return error.ZipTruncated;
        if (len > std.math.maxInt(u16)) return error.ZipTooLarge;
        if (h.filename_len == 0 or h.filename_len > max_path) return error.ZipBadFilename;
        var encryption: ?aes.Format = null;
        const entry = if (h.flags.encrypted) blk: {
            if (runtime == null or runtime.?.password.len == 0) return error.ZipEncryptionUnsupported;
            break :blk try encryptedEntry(it, h, len, &encryption);
        } else try it.next() orelse return error.ZipTruncated;
        const flags: u16 = @bitCast(entry.flags);
        if (flags & 0x2040 != 0) return error.ZipEncryptionUnsupported;
        if (flags & ~@as(u16, 0x80f) != 0) return error.ZipUnsupportedFlags;
        if (runtime != null and (entry.uncompressed_size > Runtime.file_limit or entry.uncompressed_size > Runtime.total_limit - total))
            return error.ZipTooLarge;
        if (entry.uncompressed_size > max_file or entry.uncompressed_size > max_total - total)
            return error.ZipTooLarge;
        total += entry.uncompressed_size;
        if (entry.file_offset >= it.cd_zip_offset or entry.compressed_size > it.cd_zip_offset - entry.file_offset)
            return error.ZipInvalid;
        const overhead = if (encryption) |f| f.size() else 0;
        switch (if (encryption) |f| f.compression else entry.compression_method) {
            .store => if (entry.compressed_size - overhead != entry.uncompressed_size) return error.ZipInvalid,
            .deflate, method_lzma => {},
            else => return error.UnsupportedCompressionMethod,
        }
        const os = h.version_made_by >> 8;
        record.* = .{
            .entry = entry,
            .encryption = encryption,
            .attributes = h.external_file_attributes,
            .unix = os == 3 or os == 19,
            .zip64_sizes = h.compressed_size == sentinel or h.uncompressed_size == sentinel,
        };
    }
    _ = try it.next(); // Iterator checks the exact central directory size at EOF.
    // The directory isn't required to list entries in physical order. Using
    // the next header as a boundary prevents overlapping/repeated payloads.
    std.mem.sort(Record, records, {}, Record.before);
    return records;
}

fn checkLocal(reader: *Io.File.Reader, record: Record, raw: Bytes, end: u64) !void {
    const e = record.entry;
    try reader.seekTo(e.file_offset);
    const r = &reader.interface;
    const h = try r.takeStruct(zip.LocalFileHeader, .little);
    if (!std.mem.eql(u8, &h.signature, &zip.local_file_header_sig) or
        h.version_needed_to_extract != e.version_needed_to_extract or
        h.last_modification_time != e.last_modification_time or
        h.last_modification_date != e.last_modification_date or
        h.compression_method != e.compression_method or
        @as(u16, @bitCast(h.flags)) != @as(u16, @bitCast(e.flags)) or
        h.filename_len != raw.len or !std.mem.eql(u8, raw, try r.take(h.filename_len)))
        return error.ZipInvalid;

    const start = reader.logicalPos() + h.extra_len;
    if (start > end or e.compressed_size > end - start) return error.ZipInvalid;
    var compressed: u64 = h.compressed_size;
    var uncompressed: u64 = h.uncompressed_size;
    const wide = h.compressed_size == sentinel or h.uncompressed_size == sentinel;
    var has_sizes = false;
    var encryption: ?aes.Format = null;
    while (reader.logicalPos() < start) {
        if (start - reader.logicalPos() < 4) return error.ZipInvalid;
        const id = try r.takeInt(u16, .little);
        const len = try r.takeInt(u16, .little);
        const next = reader.logicalPos() + len;
        if (next > start) return error.ZipInvalid;
        if (id == 0x9901 and record.encryption != null) {
            if (len != 7 or encryption != null) return error.ZipInvalid;
            encryption = try aes.Format.parse(try r.take(7));
        }
        if (id == 1 and wide) {
            if (has_sizes) return error.ZipInvalid;
            has_sizes = true;
            if (h.uncompressed_size == sentinel) uncompressed = try r.takeInt(u64, .little);
            if (h.compressed_size == sentinel) compressed = try r.takeInt(u64, .little);
            if (reader.logicalPos() > next) return error.ZipInvalid;
        }
        try reader.seekTo(next);
    }
    if (!std.meta.eql(encryption, record.encryption)) return error.ZipInvalid;
    const streamed = @as(u16, @bitCast(e.flags)) & 8 != 0;
    if ((wide and !has_sizes) or
        (h.crc32 != e.crc32 and !(streamed and h.crc32 == 0)) or
        (compressed != e.compressed_size and !(streamed and compressed == 0)) or
        (uncompressed != e.uncompressed_size and !(streamed and uncompressed == 0)))
        return error.ZipInvalid;
    if (streamed) {
        const offset = start + e.compressed_size;
        try reader.seekTo(offset);
        const is64 = wide or record.zip64_sizes;
        const len: usize = if (is64) 20 else 12;
        if (end - offset < len) return error.ZipTruncated;
        // The signature is optional, and may itself be a legitimate CRC.
        if (!matchesDescriptor(try r.peek(len), e, is64)) {
            if (end - offset < len + 4 or try r.takeInt(u32, .little) != 0x08074b50 or
                !matchesDescriptor(try r.peek(len), e, is64)) return error.ZipInvalid;
        }
        try reader.seekTo(start);
    }
}

fn matchesDescriptor(bytes: Bytes, e: Entry, wide: bool) bool {
    if (std.mem.readInt(u32, bytes[0..4], .little) != e.crc32) return false;
    return if (wide)
        std.mem.readInt(u64, bytes[4..12], .little) == e.compressed_size and
            std.mem.readInt(u64, bytes[12..20], .little) == e.uncompressed_size
    else
        std.mem.readInt(u32, bytes[4..8], .little) == e.compressed_size and
            std.mem.readInt(u32, bytes[8..12], .little) == e.uncompressed_size;
}

const Output = struct {
    file: ?Io.File,
    io: Io,
    remaining: u64,
    crc: std.hash.Crc32 = .init(),

    fn write(self: *Output, bytes: Bytes) !void {
        if (bytes.len > self.remaining) return error.ZipInvalid;
        self.remaining -= bytes.len;
        self.crc.update(bytes);
        if (self.file) |file| try file.writeStreamingAll(self.io, bytes);
    }

    fn copy(self: *Output, source: *Io.Reader) !void {
        while (true) {
            const chunk = source.peekGreedy(1) catch |err| switch (err) {
                error.EndOfStream => return,
                error.ReadFailed => return err,
            };
            try self.write(chunk);
            source.toss(chunk.len);
        }
    }
};

const sdk_allocator: sdk.ISzAlloc = .{ .Alloc = allocateProbs, .Free = freeProbs };

fn allocateProbs(_: sdk.ISzAllocPtr, size: usize) callconv(.c) ?*anyopaque {
    return std.c.malloc(size);
}

fn freeProbs(_: sdk.ISzAllocPtr, ptr: ?*anyopaque) callconv(.c) void {
    std.c.free(ptr);
}

// The SDK decodes only the current bounded member. It never sees a filename,
// and even a 4 GiB dictionary request is capped at this entry's output size.
fn zipLzma(gpa: Allocator, source: *Io.Reader, out: *Output, eos: bool, model_budget: *usize) !void {
    _ = try source.takeInt(u16, .little); // Encoder SDK version.
    if (try source.takeInt(u16, .little) != sdk.LZMA_PROPS_SIZE) return error.ZipInvalid;
    const props = try source.take(sdk.LZMA_PROPS_SIZE);
    var dec: sdk.CLzmaDec = .{};
    switch (sdk.LzmaDec_AllocateProbs(&dec, props.ptr, sdk.LZMA_PROPS_SIZE, &sdk_allocator)) {
        sdk.SZ_OK => {},
        sdk.SZ_ERROR_MEM => return error.OutOfMemory,
        else => return error.ZipInvalid,
    }
    defer sdk.LzmaDec_FreeProbs(&dec, &sdk_allocator);
    // AllocateProbs reports the actual count before the first decode
    // initializes the probabilities. Do not duplicate the SDK's formula.
    const model_bytes = dec.numProbs * @sizeOf(sdk.CLzmaProb);
    if (model_bytes > model_budget.*) return error.ZipTooLarge;
    model_budget.* -= model_bytes;
    const dictionary = try gpa.alloc(u8, @intCast(@max(1, @min(out.remaining, dec.prop.dicSize))));
    defer gpa.free(dictionary);
    dec.dic = dictionary.ptr;
    dec.dicBufSize = dictionary.len;
    sdk.LzmaDec_Init(&dec);

    while (true) {
        if (dec.dicPos == dictionary.len) dec.dicPos = 0;
        const start = dec.dicPos;
        const available = dictionary.len - start;
        const last = out.remaining <= available;
        const limit = start + @as(usize, @intCast(@min(out.remaining, available)));
        // A pending match can finish after all compressed bytes were read.
        const input = source.peekGreedy(1) catch |err| switch (err) {
            error.EndOfStream => source.buffered(),
            else => return err,
        };
        var consumed = input.len;
        var status: sdk.ELzmaStatus = undefined;
        const finish: sdk.ELzmaFinishMode = if (last) sdk.LZMA_FINISH_END else sdk.LZMA_FINISH_ANY;
        if (sdk.LzmaDec_DecodeToDic(&dec, limit, input.ptr, &consumed, finish, &status) != sdk.SZ_OK)
            return error.ZipInvalid;
        source.toss(consumed);
        if (dec.dicPos != start) try out.write(dictionary[start..dec.dicPos]);

        // PKWARE APPNOTE 4.4.4: bit 1 specifies whether the stream has
        // an end marker. An input-buffer boundary can split that marker.
        if (status == sdk.LZMA_STATUS_FINISHED_WITH_MARK)
            return if (eos and out.remaining == 0) {} else error.ZipInvalid;
        if (out.remaining == 0 and status == sdk.LZMA_STATUS_MAYBE_FINISHED_WITHOUT_MARK)
            return if (!eos) {} else error.ZipInvalid;
        if (consumed == 0 and dec.dicPos == start) return error.ZipInvalid;
    }
}

fn payload(gpa: Allocator, reader: *Io.File.Reader, record: Record, file: ?Io.File, model_budget: *usize, runtime: ?Runtime) !void {
    const e = record.entry;
    var input: [16384]u8 = undefined;
    var decrypted: Io.Reader = undefined;
    var member: ?[]u8 = null;
    defer if (member) |bytes| {
        std.crypto.secureZero(u8, bytes);
        gpa.free(bytes);
    };
    var method = e.compression_method;
    var size = e.compressed_size;
    var source = &reader.interface;
    if (record.encryption) |f| {
        const bytes = try gpa.alloc(u8, @intCast(size));
        member = bytes;
        try source.readSliceAll(bytes);
        const data = try aes.decrypt(f, bytes, runtime.?.password);
        try runtime.?.check();
        method = f.compression;
        size = data.len;
        decrypted = .fixed(data);
        source = &decrypted;
    }
    var limited = source.limited(.limited64(size), &input);
    var out: Output = .{ .file = file, .io = reader.io, .remaining = e.uncompressed_size };
    const result = switch (method) {
        .store => out.copy(&limited.interface),
        .deflate => blk: {
            var window: [flate.max_window_len]u8 = undefined;
            var decoder = flate.Decompress.init(&limited.interface, .raw, &window);
            break :blk out.copy(&decoder.reader);
        },
        method_lzma => zipLzma(gpa, &limited.interface, &out, @as(u16, @bitCast(e.flags)) & 2 != 0, model_budget),
        else => unreachable, // directory() validated every method.
    };
    result catch |err| switch (err) {
        error.ReadFailed => return reader.err orelse error.ZipInvalid,
        error.EndOfStream => return error.ZipInvalid,
        else => return err,
    };
    if (out.remaining != 0 or limited.remaining != .nothing or limited.interface.bufferedLen() != 0)
        return error.ZipInvalid;
    if (record.encryption) |f| if (f.version == 2) return;
    if (out.crc.final() != e.crc32) return error.ZipMismatchCrc32;
}

// A folded component under its parent identifies a path on Windows, even
// when staging on Linux. Keep the original spelling to catch parent aliases.
const Tree = struct {
    const Kind = enum { implicit, directory, file };
    const Node = struct { id: u32, spelling: Bytes, kind: Kind };
    nodes: std.StringHashMapUnmanaged(Node) = .empty,
    gpa: Allocator,
    names: Allocator,
    limit: usize,

    fn register(tree: *Tree, io: Io, dest: Io.Dir, path: Bytes, is_dir: bool, runtime: bool) !?Io.Dir {
        var parent: u32 = 0;
        var held: ?Io.Dir = null;
        errdefer if (held) |dir| dir.close(io);
        var start: usize = 0;
        var depth: usize = 0;
        while (true) {
            const end = std.mem.findScalarPos(u8, path, start, '/') orelse path.len;
            const part = path[start..end];
            if (!n.component(part)) return error.ZipBadFilename;
            depth += 1;
            if (depth > 64) return error.ZipTooLarge;
            const kind: Kind = if (end != path.len) .implicit else if (is_dir) .directory else .file;
            var key_buf: [257]u16 = undefined;
            const folded = try filename.fold(part, key_buf[2..]);
            const key = std.mem.sliceAsBytes(key_buf[0 .. 2 + folded.len]);
            std.mem.writeInt(u32, key[0..4], parent, .little);
            const slot = try tree.nodes.getOrPut(tree.gpa, key);
            const node = slot.value_ptr;
            if (slot.found_existing) {
                if (!std.mem.eql(u8, node.spelling, part) or kind == .file or node.kind == .file or
                    (kind == .directory and node.kind == .directory)) return error.ZipPathCollision;
                if (kind == .directory) node.kind = .directory;
            } else {
                // Implicit directories count too: long paths must not expand a
                // small ZIP into millions of directories or retained names.
                if (tree.nodes.count() > tree.limit) return error.ZipTooLarge;
                slot.key_ptr.* = try tree.names.dupe(u8, key);
                node.* = .{ .id = tree.nodes.count(), .kind = kind, .spelling = try tree.names.dupe(u8, part) };
                if (kind != .file) try (held orelse dest).createDir(io, if (runtime) part else path[0..end], if (Io.File.Permissions.has_executable_bit) .fromMode(0o700) else .default_dir);
            }
            if (end == path.len) return held;
            // A Ghost can continue writing to its own data directory during
            // extraction. Do not resolve a previously created parent by path.
            if (runtime) {
                const next = try openChild(io, held orelse dest, part, false);
                if (held) |dir| dir.close(io);
                held = next;
            }
            parent = node.id;
            start = end + 1;
        }
    }
};

pub fn openChild(io: Io, parent: Io.Dir, name: Bytes, iterate: bool) !Io.Dir {
    const stat = try parent.statFile(io, name, .{ .follow_symlinks = false });
    if (stat.kind != .directory or (@import("builtin").os.tag == .windows and @backingInt(stat.permissions) & 0x400 != 0)) return error.UnsafePath;
    const dir = try parent.openDir(io, name, .{ .follow_symlinks = false, .iterate = iterate });
    errdefer dir.close(io);
    if ((try dir.stat(io)).inode != stat.inode) return error.UnsafePath;
    return dir;
}

const testing = std.testing;

// A tiny writer so tests can represent non-UTF8 names, data descriptors and
// mutually inconsistent headers without relying on a system ZIP utility.
const TestFile = struct {
    name: Bytes,
    data: Bytes = "hello",
    crc: u32 = 0x3610a686,
    size: u32 = 5,
    flags: u16 = 0,
    method: zip.CompressionMethod = .store,
    mode: u32 = 0o100644,
    local_name: ?Bytes = null,
    local_size: ?u32 = null,
    descriptor_signature: bool = true,
    descriptor_size: ?u32 = null,
    zip64: bool = false,
};

fn unpackTest(tmp: Io.Dir, files: []const TestFile) !void {
    var body: [8192]u8 = undefined;
    var index: [4096]u8 = undefined;
    var w = Io.Writer.fixed(&body);
    var cd = Io.Writer.fixed(&index);
    for (files) |f| {
        const descriptor = f.flags & 8 != 0;
        const address = w.end;
        const local_name = f.local_name orelse f.name;
        const compressed: u32 = @intCast(f.data.len);
        const version: u16 = if (f.zip64) 45 else 20;
        try w.writeStruct(zip.LocalFileHeader{
            .signature = zip.local_file_header_sig,
            .version_needed_to_extract = version,
            .flags = @bitCast(f.flags),
            .compression_method = f.method,
            .last_modification_time = 0,
            .last_modification_date = 0,
            .crc32 = if (descriptor) 0 else f.crc,
            .compressed_size = if (f.zip64) 0xffffffff else if (descriptor) 0 else compressed,
            .uncompressed_size = f.local_size orelse if (f.zip64) 0xffffffff else if (descriptor) 0 else f.size,
            .filename_len = @intCast(local_name.len),
            .extra_len = if (f.zip64) 20 else 0,
        }, .little);
        try w.writeAll(local_name);
        if (f.zip64) {
            try w.writeAll("\x01\x00\x10\x00");
            try w.writeInt(u64, if (descriptor) 0 else f.size, .little);
            try w.writeInt(u64, if (descriptor) 0 else compressed, .little);
        }
        try w.writeAll(f.data);
        if (descriptor) {
            if (f.descriptor_signature) try w.writeAll("PK\x07\x08");
            try w.writeInt(u32, f.crc, .little);
            if (f.zip64) {
                try w.writeInt(u64, compressed, .little);
                try w.writeInt(u64, f.descriptor_size orelse f.size, .little);
            } else {
                try w.writeInt(u32, compressed, .little);
                try w.writeInt(u32, f.descriptor_size orelse f.size, .little);
            }
        }
        try cd.writeStruct(zip.CentralDirectoryFileHeader{
            .signature = zip.central_file_header_sig,
            .version_made_by = 0x0314,
            .version_needed_to_extract = version,
            .flags = @bitCast(f.flags),
            .compression_method = f.method,
            .last_modification_time = 0,
            .last_modification_date = 0,
            .crc32 = f.crc,
            .compressed_size = compressed,
            .uncompressed_size = f.size,
            .filename_len = @intCast(f.name.len),
            .extra_len = 0,
            .comment_len = 0,
            .disk_number = 0,
            .internal_file_attributes = 0,
            .external_file_attributes = f.mode << 16,
            .local_file_header_offset = @intCast(address),
        }, .little);
        try cd.writeAll(f.name);
    }
    const offset = w.end;
    try w.writeAll(cd.buffered());
    try w.writeStruct(zip.EndRecord{
        .signature = zip.end_record_sig,
        .disk_number = 0,
        .central_directory_disk_number = 0,
        .record_count_disk = @intCast(files.len),
        .record_count_total = @intCast(files.len),
        .central_directory_size = @intCast(cd.end),
        .central_directory_offset = @intCast(offset),
        .comment_len = 0,
    }, .little);
    const io = testing.io;
    try tmp.writeFile(io, .{ .sub_path = "test.nar", .data = w.buffered() });
    const path = try tmp.realPathFileAlloc(io, "test.nar", testing.allocator);
    defer testing.allocator.free(path);
    try tmp.createDir(io, "stage", .default_dir);
    const stage = try tmp.openDir(io, "stage", .{});
    defer stage.close(io);
    try extract(io, testing.allocator, path, stage);
}

test "stored and deflated NAR: decode CP932 before separators, honor UTF-8, directories and only owner execute" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try unpackTest(tmp.dir, &.{
        .{ .name = "ghost\\\x95\x5c.txt", .flags = 8, .descriptor_signature = false },
        .{ .name = "ghost/", .mode = 0o40755, .data = "", .crc = 0, .size = 0 },
        .{ .name = "ghost/実行", .flags = 0x808, .mode = 0o107777, .method = .deflate, .data = "\xcb\x48\xcd\xc9\xc9\x07\x00" },
        .{ .name = "夏", .flags = 8, .zip64 = true },
        .{ .name = "zero", .method = .deflate, .data = "\x03\x00", .crc = 0, .size = 0 },
    });
    var buf: [16]u8 = undefined;
    for ([_]Bytes{ "stage/ghost/表.txt", "stage/ghost/実行", "stage/夏" }) |path|
        try testing.expectEqualStrings("hello", try tmp.dir.readFile(testing.io, path, &buf));
    try testing.expectEqualStrings("", try tmp.dir.readFile(testing.io, "stage/zero", &buf));
    if (Io.File.Permissions.has_executable_bit) {
        const stat = try tmp.dir.statFile(testing.io, "stage/ghost/実行", .{});
        try testing.expectEqual(0o100, stat.permissions.toMode() & 0o7133);
    }
}

test "NAR streams dynamic DEFLATE across history window boundaries" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // zlib raw DEFLATE of 80,000 'a' bytes.
    try unpackTest(tmp.dir, &.{.{
        .name = "large",
        .method = .deflate,
        .data = "\xed\xc1\x81\x00\x00\x00\x00\xc3\x20\xd6\xf9\x4b\x1c\xe0\x0a\x55\x01" ++ @as([76]u8, @splat(0)) ++ "\xc0\x1b",
        .size = 80000,
        .crc = 0x2043a09f,
    }});
    const bytes = try tmp.dir.readFileAlloc(testing.io, "stage/large", testing.allocator, .limited(80001));
    defer testing.allocator.free(bytes);
    try testing.expectEqual(80000, bytes.len);
    try testing.expect(std.mem.allEqual(u8, bytes, 'a'));
}

fn reject(expected: anyerror, files: []const TestFile) !void {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try testing.expectError(expected, unpackTest(tmp.dir, files));
}

test "ZIP-LZMA supports EOS and size termination, a wrapping dictionary, empty entries and data descriptors" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Independent LZMA1 and LZMA1EXT encodings; 4096-byte dictionaries.
    try unpackTest(tmp.dir, &.{
        .{ .name = "a", .method = method_lzma, .flags = 2, .data = "\x09\x04\x05\x00\x5d\x00\x10\x00\x00\x00\x34\x19\x49\xee\x8e\x68\x21\xff\xff\xff\xb9\xe0\x00\x00" },
        .{ .name = "b", .method = method_lzma, .flags = 8, .data = "\x10\x02\x05\x00\x5d\x00\x10\x00\x00\x00\x34\x19\x49\xee\x8d\xd7\x80\x00" },
        .{ .name = "empty", .method = method_lzma, .size = 0, .crc = 0, .data = "\x10\x02\x05\x00\x5d\x00\x10\x00\x00\x00\x00\x00\x00\x00" },
        .{ .name = "large", .method = method_lzma, .flags = 2, .size = 10000, .crc = 0x0d55a4a3, .data = "\x09\x04\x05\x00\x5d\x00\x10\x00\x00\x00\x3c\x6f\xfb\xbf\xfe\xa3\xb1\x5e\xe5\xf8\x3f\xb2\xaa\x26\x55\xf8\x68\x70\x41\x70\x15\x0f\x8d\xfd\x1e\x4c\x1b\x8a\x42\xb7\x19\xf4\x69\x18\x71\xae\x66\x23\x86\xbe\x01\x4b\x9f\xff\xff\xb6\x22\x00\x00" },
    });
    var buf: [10001]u8 = undefined;
    for ([_]Bytes{ "stage/a", "stage/b" }) |name|
        try testing.expectEqualStrings("hello", try tmp.dir.readFile(testing.io, name, &buf));
    try testing.expectEqualStrings("", try tmp.dir.readFile(testing.io, "stage/empty", &buf));
    const large = try tmp.dir.readFile(testing.io, "stage/large", &buf);
    try testing.expectEqual(10000, large.len);
    try testing.expect(std.mem.allEqual(u8, large, 'x'));
}

test "ZIP-LZMA charges probability initialization across empty entries" {
    const zero = "\x10\x02\x05\x00\x5d\x00\x10\x00\x00\x00\x00\x00\x00\x00";
    var budget: usize = 24 * 1024;
    var out: Output = .{ .io = testing.io, .file = null, .remaining = 0 };
    var first = Io.Reader.fixed(zero);
    try zipLzma(testing.allocator, &first, &out, false, &budget);
    var next = Io.Reader.fixed(zero);
    try testing.expectError(error.ZipTooLarge, zipLzma(testing.allocator, &next, &out, false, &budget));
}

test "ZIP-LZMA rejects truncated, malformed, overlong, wrong-size and wrong-termination members" {
    const encoded = "\x10\x02\x05\x00\x5d\x00\x10\x00\x00\x00\x34\x19\x49\xee\x8d\xd7\x80\x00";
    for ([_]Bytes{
        encoded[0..2],
        encoded[0..8],
        encoded[0 .. encoded.len - 1],
        encoded ++ "!",
        "\x10\x02\x04\x00" ++ encoded[4..],
        encoded[0..4] ++ "\xff" ++ encoded[5..],
        encoded[0..9] ++ "\x01" ++ encoded[10..],
        encoded[0 .. encoded.len - 1] ++ "\x01",
    }) |stream| try reject(error.ZipInvalid, &.{.{ .name = "bad", .method = method_lzma, .data = stream }});
    for ([_]u32{ 0, 4, 6 }) |size|
        try reject(error.ZipInvalid, &.{.{ .name = "bad", .method = method_lzma, .data = encoded, .size = size }});
    try reject(error.ZipInvalid, &.{.{ .name = "bad", .method = method_lzma, .data = encoded, .flags = 2 }});
    try reject(error.ZipMismatchCrc32, &.{.{ .name = "bad", .method = method_lzma, .data = encoded, .crc = 0 }});
}

test "NAR rejects traversal, aliases, special files and conflicting parent paths" {
    for ([_]Bytes{ "", "\\absolute", "/absolute", "../outside", "nested\\..\\escape", "foo//bar", "a/./b", "C:drive", "nul.txt", "bad\x00name", "trailing. ", "fork:ads" }) |name|
        try reject(error.ZipBadFilename, &.{.{ .name = name }});
    try reject(error.ZipBadFilename, &.{.{ .name = "\x95\x5c", .flags = 0x800 }});
    for ([_]u32{ 0o120777, 0o010644, 0o060644 }) |mode|
        try reject(error.ZipSpecialFile, &.{.{ .name = "link", .mode = mode }});
    for ([_][2]Bytes{ .{ "d/a", "d\\a" }, .{ "ä", "Ä" }, .{ "f", "f/child" }, .{ "foo/a", "Foo/b" }, .{ "d/a", "d" } }) |pair|
        try reject(error.ZipPathCollision, &.{ .{ .name = pair[0] }, .{ .name = pair[1] } });
}

test "NAR rejects corrupt payloads, truncated or overlong streams and inconsistent metadata" {
    try reject(error.ZipEmpty, &.{});
    try reject(error.ZipEncryptionUnsupported, &.{.{ .name = "a", .flags = 1 }});
    try reject(error.UnsupportedCompressionMethod, &.{.{ .name = "a", .method = @fromBackingInt(12) }});
    try reject(error.ZipMismatchCrc32, &.{.{ .name = "a", .data = "jello" }});
    try reject(error.ZipInvalid, &.{.{ .name = "a", .local_name = "b" }});
    try reject(error.ZipInvalid, &.{.{ .name = "a", .local_size = 0 }});
    try reject(error.ZipInvalid, &.{.{ .name = "a", .flags = 8, .descriptor_size = 0 }});
    try reject(error.ZipInvalid, &.{.{ .name = "a", .size = 4 }});
    const deflated = "\xcb\x48\xcd\xc9\xc9\x07\x00";
    try reject(error.ZipInvalid, &.{.{ .name = "a", .method = .deflate, .data = deflated ++ "!" }});
    try reject(error.ZipInvalid, &.{.{ .name = "a", .method = .deflate, .data = deflated[0..6] }});
    try reject(error.ZipInvalid, &.{.{ .name = "a", .method = .deflate, .data = deflated, .size = 4 }});
    try reject(error.ZipInvalid, &.{.{ .name = "a", .method = .deflate, .data = deflated, .size = 6 }});
    try reject(error.ZipTooLarge, &.{.{ .name = "a", .method = .deflate, .size = 0x10000001 }});
    try reject(error.ZipTooLarge, &@as([5]TestFile, @splat(.{ .name = "a", .method = .deflate, .size = 0x10000000 })));
}
