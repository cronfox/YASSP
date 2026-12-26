const std = @import("std");
const testing = std.testing;
const Io = std.Io;
const Bytes = []const u8;

pub const Engine = enum { yaya, satori, kawari };

const Invalid = error{InvalidMetadata};
const invalid = error.InvalidMetadata;

fn word(b: Bytes, offset: usize) u16 {
    return std.mem.readInt(u16, b[offset..][0..2], .little);
}

fn dword(b: Bytes, offset: usize) u32 {
    return std.mem.readInt(u32, b[offset..][0..4], .little);
}

/// Inspect a module without loading it or changing the file cursor. Non-PE
/// modules and unrecognized metadata leave the original selection intact.
pub fn identify(io: Io, file: Io.File) !?Engine {
    const image: Image = .{ .io = io, .file = file };
    return image.product() catch |err| switch (err) {
        error.InvalidMetadata => null,
        else => return err,
    };
}

const Image = struct {
    io: Io,
    file: Io.File,

    fn read(self: Image, offset: u64, dst: []u8) !void {
        if (try self.file.readPositionalAll(self.io, dst, offset) != dst.len) return invalid;
    }

    fn resources(self: Image) !Resources {
        var dos: [64]u8 = undefined;
        try self.read(0, &dos);
        if (!std.mem.eql(u8, dos[0..2], "MZ")) return invalid;
        const pe: u64 = dword(&dos, 60);
        if (pe < dos.len) return invalid;
        var coff: [24]u8 = undefined;
        try self.read(pe, &coff);
        if (!std.mem.eql(u8, coff[0..4], "PE\x00\x00")) return invalid;
        const count: usize = word(&coff, 6);
        const opt_size: usize = word(&coff, 20);
        // Windows limits PE images to 96 sections.
        if (count == 0 or count > 96 or opt_size < 120) return invalid;
        var opt: [136]u8 = undefined;
        try self.read(pe + 24, opt[0..@min(opt_size, opt.len)]);
        const directories: usize = switch (word(&opt, 0)) {
            0x10b => 96,
            0x20b => 112,
            else => return invalid,
        };
        const n = dword(&opt, directories - 4);
        if (n < 3 or n > (opt_size - directories) / 8) return invalid;
        const rva: u64 = dword(&opt, directories + 16);
        const size: u64 = dword(&opt, directories + 20);
        const image_size = dword(&opt, 56);
        const headers = dword(&opt, 60);
        const table = pe + 24 + opt_size;
        if (table + count * 40 > headers or rva < headers or size < 16 or
            rva + size > image_size) return invalid;

        var sections: [96 * 40]u8 = undefined;
        try self.read(table, sections[0 .. count * 40]);
        var base: ?u64 = null;
        for (0..count) |i| {
            const s = sections[i * 40 ..];
            const va: u64 = dword(s, 12);
            const virtual_size: u64 = dword(s, 8);
            const raw_size: u64 = dword(s, 16);
            const raw: u64 = dword(s, 20);
            if (va >= rva + size or va + virtual_size <= rva) continue;
            // The entire directory must map unambiguously into a single
            // section, in both its virtual and its file-backed extent.
            if (base != null or va > rva or raw < headers or va + virtual_size > image_size or
                rva + size > va + @min(virtual_size, raw_size) or
                raw + raw_size > (try self.file.stat(self.io)).size) return invalid;
            base = raw + (rva - va);
        }
        return .{ .image = self, .base = base orelse return invalid, .rva = rva, .size = size };
    }

    fn product(self: Image) !Engine {
        const tree = try self.resources();
        const name = try tree.entry(0, .type);
        const lang = try tree.entry(name, .name);
        const leaf = try tree.entry(lang, .language);
        var data: [16]u8 = undefined;
        try tree.read(leaf, &data);
        const rva: u64 = dword(&data, 0);
        const size = dword(&data, 4);
        // VS_VERSION_INFO.wLength is a WORD. Decode only this one block.
        var version: [std.math.maxInt(u16)]u8 = undefined;
        if (size > version.len or rva < tree.rva + leaf + 16 or dword(&data, 12) != 0) return invalid;
        try tree.read(rva - tree.rva, version[0..size]);
        return parseVersion(version[0..size]);
    }
};

const Resources = struct {
    image: Image,
    base: u64,
    rva: u64,
    size: u64,

    fn read(self: Resources, pos: u64, dst: []u8) !void {
        if (pos % 4 != 0 or pos + dst.len > self.size) return invalid;
        try self.image.read(self.base + pos, dst);
    }

    // Directory offsets are relative to the resource root; only the final
    // IMAGE_RESOURCE_DATA_ENTRY uses an image RVA. Do not pick a preferred
    // name or language when more than one version resource exists.
    fn entry(self: Resources, pos: u64, level: enum { type, name, language }) !u64 {
        var header: [16]u8 = undefined;
        try self.read(pos, &header);
        const named: usize = word(&header, 12);
        const count = named + word(&header, 14);
        if (count > 256 or (level != .type and (named != 0 or count != 1))) return invalid;
        var entries: [256 * 8]u8 = undefined;
        try self.read(pos + 16, entries[0 .. count * 8]);
        var found: ?u64 = null;
        for (0..count) |i| {
            const id = dword(&entries, i * 8);
            if (i < named) {
                if (id & 0x80000000 == 0) return invalid;
                continue;
            }
            if (id > 0xffff) return invalid;
            if (level == .type and id != 16) continue; // RT_VERSION
            const target = dword(&entries, i * 8 + 4);
            if (found != null or (target & 0x80000000 != 0) != (level != .language)) return invalid;
            const next = target & 0x7fffffff;
            if (next < pos + 16 + count * 8) return invalid;
            found = next;
        }
        return found orelse invalid;
    }
};

// Keys and values stay in UTF-16LE. Only the ASCII strings we recognize
// need comparing; high bytes must not be dropped or interpreted as ASCII.
fn equalWide(bytes: Bytes, ascii: Bytes) bool {
    if (bytes.len != ascii.len * 2) return false;
    for (ascii, 0..) |c, i| {
        if (bytes[2 * i + 1] != 0 or std.ascii.toLower(bytes[2 * i]) != std.ascii.toLower(c)) return false;
    }
    return true;
}

const Block = struct {
    key: Bytes,
    value: Bytes,
    children: Bytes,
    text: bool,

    // Consume one DWORD-aligned block strictly within the parent. wLength
    // counts bytes, whereas a text wValueLength counts UTF-16 code units.
    fn take(rest: *Bytes) Invalid!Block {
        if (rest.len < 8 or rest.len % 2 != 0) return invalid;
        const len: usize = word(rest.*, 0);
        if (len < 8 or len > rest.len or len % 2 != 0) return invalid;
        const b = rest.*[0..len];
        const kind = word(b, 4);
        if (kind > 1) return invalid;
        var end: usize = 6;
        while (end < len and word(b, end) != 0) : (end += 2) {}
        if (end == 6 or end == len) return invalid;
        const start = std.mem.alignForward(usize, end + 2, 4);
        const units: usize = word(b, 2);
        const stop = start + if (kind == 1) units * 2 else units;
        if (stop > len) return invalid;
        const next = std.mem.alignForward(usize, len, 4);
        rest.* = rest.*[@min(next, rest.len)..];
        return .{
            .key = b[6..end],
            .value = b[start..stop],
            .children = b[@min(std.mem.alignForward(usize, stop, 4), len)..],
            .text = kind == 1,
        };
    }

    fn container(self: Block) bool {
        return self.text and self.value.len == 0 and self.children.len != 0;
    }

    fn tableProduct(self: Block) Invalid!Engine {
        if (!self.container() or self.key.len != 16) return invalid;
        for (0..8) |i| {
            if (self.key[2 * i + 1] != 0 or !std.ascii.isHex(self.key[2 * i])) return invalid;
        }
        var fields = self.children;
        var result: ?Engine = null;
        while (fields.len != 0) {
            const field = try take(&fields);
            if (!field.text or field.children.len != 0) return invalid;
            const value = field.value;
            if (value.len != 0 and word(value, value.len - 2) != 0) return invalid;
            if (!equalWide(field.key, "ProductName")) continue;
            if (result != null) return invalid;
            result = if (equalWide(value, "Yet Another AYA5\x00"))
                .yaya
            else if (equalWide(value, "satori modified ver.\x00"))
                .satori
            else if (equalWide(value, "KAWARI\x00"))
                .kawari
            else
                return invalid;
        }
        return result orelse invalid;
    }
};

fn parseVersion(bytes: Bytes) Invalid!Engine {
    var rest = bytes;
    const root = try Block.take(&rest);
    if (rest.len != 0 or root.text or !equalWide(root.key, "VS_VERSION_INFO")) return invalid;
    if (root.value.len != 0 and (root.value.len != 52 or dword(root.value, 0) != 0xfeef04bd)) return invalid;
    var groups = root.children;
    var result: ?Engine = null;
    var seen_var = false;
    while (groups.len != 0) {
        const group = try Block.take(&groups);
        if (!group.container()) return invalid;
        var items = group.children;
        if (equalWide(group.key, "StringFileInfo")) {
            if (result != null) return invalid;
            while (items.len != 0) {
                const table = try Block.take(&items);
                const engine = try table.tableProduct();
                if (result != null and result != engine) return invalid;
                result = engine;
            }
        } else if (!seen_var and equalWide(group.key, "VarFileInfo")) {
            seen_var = true;
            const t = try Block.take(&items);
            if (items.len != 0 or t.text or !equalWide(t.key, "Translation") or
                t.value.len == 0 or t.value.len % 4 != 0 or t.children.len != 0) return invalid;
        } else return invalid;
    }
    return result orelse invalid;
}

const Fixture = struct {
    const opt = 0x98;
    const section = opt + 224;
    const resources = 0x220; // Deliberately not at the start of the section.
    const version = resources + 0x60;
    const string = version + 152;

    fn putWord(b: []u8, pos: usize, n: usize) void {
        std.mem.writeInt(u16, b[pos..][0..2], @intCast(n), .little);
    }

    fn putDword(b: []u8, pos: usize, n: u32) void {
        std.mem.writeInt(u32, b[pos..][0..4], n, .little);
    }

    fn wide(b: []u8, pos: usize, text: Bytes) void {
        for (text, 0..) |c, i| b[pos + 2 * i] = c;
    }

    fn field(b: []u8, pos: usize, key: Bytes, value: Bytes) usize {
        const start = std.mem.alignForward(usize, pos + 8 + key.len * 2, 4);
        const end = start + (value.len + 1) * 2;
        putWord(b, pos, end - pos);
        putWord(b, pos + 2, value.len + 1);
        putWord(b, pos + 4, 1);
        wide(b, pos + 6, key);
        wide(b, start, value);
        return end;
    }

    fn finish(b: []u8, end: usize) void {
        putDword(b, resources + 76, @intCast(end - version));
        for ([_]usize{ version, version + 92, version + 128 }) |pos| putWord(b, pos, end - pos);
    }

    fn image(plus: bool, key: Bytes, value: Bytes) [1024]u8 {
        var bytes: [1024]u8 = @splat(0);
        const b = &bytes;
        @memcpy(b[0..2], "MZ");
        putDword(b, 60, 0x80);
        @memcpy(b[0x80..0x84], "PE\x00\x00");
        putWord(b, 0x84, if (plus) 0x8664 else 0x14c);
        putWord(b, 0x86, 1);
        const shift: usize = if (plus) 16 else 0;
        putWord(b, 0x94, 224 + shift);
        putWord(b, opt, if (plus) 0x20b else 0x10b);
        putDword(b, opt + 56, 0x2000);
        putDword(b, opt + 60, 0x200);
        putDword(b, opt + 92 + shift, 16);
        putDword(b, opt + 112 + shift, 0x1020);
        putDword(b, opt + 116 + shift, 0x1e0);
        const s = section + shift;
        putDword(b, s + 8, 0x200);
        putDword(b, s + 12, 0x1000);
        putDword(b, s + 16, 0x200);
        putDword(b, s + 20, 0x200);
        for ([_]u32{ 16, 1, 1041 }, 0..) |id, i| {
            const pos = resources + 24 * i;
            putWord(b, pos + 14, 1);
            putDword(b, pos + 16, id);
            putDword(b, pos + 20, ([_]u32{ 0x80000018, 0x80000030, 72 })[i]);
        }
        putDword(b, resources + 72, 0x1080);
        putWord(b, version + 2, 52);
        wide(b, version + 6, "VS_VERSION_INFO");
        putDword(b, version + 40, 0xfeef04bd);
        putWord(b, version + 96, 1);
        wide(b, version + 98, "StringFileInfo");
        putWord(b, version + 132, 1);
        wide(b, version + 134, "041104b0");
        finish(b, field(b, string, key, value));
        return bytes;
    }

    fn check(want: ?Engine, bytes: Bytes) !void {
        var tmp = testing.tmpDir(.{});
        defer tmp.cleanup();
        try tmp.dir.writeFile(testing.io, .{ .sub_path = "yaya.dll", .data = bytes });
        const file = try tmp.dir.openFile(testing.io, "yaya.dll", .{});
        defer file.close(testing.io);
        try testing.expectEqual(want, try identify(testing.io, file));
    }
};

test "PE32 and PE32+ use the exact case-insensitive version product" {
    try Fixture.check(.yaya, &Fixture.image(false, "ProductName", "Yet Another AYA5"));
    try Fixture.check(.satori, &Fixture.image(true, "ProductName", "satori modified ver."));
    try Fixture.check(.kawari, &Fixture.image(false, "ProductName", "kAwARi"));
    try Fixture.check(null, &Fixture.image(false, "ProductName", "KAWARI SHIORI module"));
    try Fixture.check(null, &Fixture.image(false, "OriginalFilename", "yaya.dll"));
    try Fixture.check(null, &Fixture.image(false, "InternalName", "Yet Another AYA5"));
}

test "a native module or an invalid DOS or PE header cannot select a substitute" {
    const valid = Fixture.image(false, "ProductName", "Yet Another AYA5");
    try Fixture.check(null, "\x7fELF");
    var elf = valid;
    @memcpy(elf[0..4], "\x7fELF");
    try Fixture.check(null, &elf);
    var corrupt = valid;
    corrupt[0x83] = 'X';
    try Fixture.check(null, &corrupt);
    var misplaced = valid;
    @memcpy(misplaced[0x20..][0..288], valid[0x80..][0..288]);
    Fixture.putDword(&misplaced, 60, 0x20);
    try Fixture.check(null, &misplaced);
}

test "version bytes outside RT_VERSION, in an overlay, or beyond declared bounds do not identify a DLL" {
    const f = Fixture;
    const valid = f.image(false, "ProductName", "KAWARI");
    for ([_]struct { usize, u32 }{
        .{ f.opt + 92, 2 }, // no resource directory
        .{ f.resources + 16, 10 }, // RT_RCDATA
        .{ f.resources + 20, 24 }, // leaf instead of directory
        .{ f.resources + 44, 0x80000018 }, // cycle
        .{ f.resources + 68, 0x80000048 }, // directory instead of leaf
        .{ f.resources + 72, 0xfffffff0 },
        .{ f.resources + 76, 0xffffffff },
        .{ f.resources + 76, 196 }, // cuts off the string terminator
        .{ f.resources + 76, 199 }, // incomplete trailing padding
        .{ f.opt + 116, 0x80 }, // valid bytes past the resource extent
        .{ f.section + 8, 0x80 }, // outside mapped memory
        .{ f.section + 16, 0x80 }, // overlay
        .{ f.section + 16, 0xffffffff }, // raw extent exceeds file
        .{ f.section + 20, 0xfffffff0 },
    }) |patch| {
        var bytes = valid;
        f.putDword(&bytes, patch[0], patch[1]);
        try f.check(null, &bytes);
    }
    for ([_]usize{ 0, 63, f.opt, f.section + 10, f.resources + 40, f.version + 197 }) |end|
        try f.check(null, valid[0..end]);
    var overlap = valid;
    f.putWord(&overlap, 0x86, 2);
    @memcpy(overlap[f.section + 40 ..][0..40], valid[f.section..][0..40]);
    try f.check(null, &overlap);
}

test "malformed version blocks and conflicting ProductName values fail closed" {
    const f = Fixture;
    const valid = f.image(false, "ProductName", "KAWARI");
    for ([_]struct { usize, usize }{
        .{ 0x94, 115 },
        .{ 0x86, 65535 },
        .{ f.resources + 14, 65535 },
        .{ f.resources + 62, 2 },
        .{ f.version, 65535 },
        .{ f.version + 6, 'Z' },
        .{ f.version + 92, 36 },
        .{ f.version + 98, 'Z' },
        .{ f.version + 134, 'Z' },
        .{ f.string, 0 },
        .{ f.string + 2, 65535 },
        .{ f.string + 4, 0 },
        .{ f.string + 44, 'x' },
        .{ f.string + 32, 0x014b },
    }) |patch| {
        var bytes = valid;
        f.putWord(&bytes, patch[0], patch[1]);
        try f.check(null, &bytes);
    }
    var bytes = valid;
    f.finish(&bytes, f.field(&bytes, f.string + 48, "ProductName", "Yet Another AYA5"));
    try f.check(null, &bytes);
}

test "every language table must identify the same product" {
    const f = Fixture;
    const second = f.version + 200;
    for ([_]struct { Bytes, ?Engine }{ .{ "KAWARI", .kawari }, .{ "Yet Another AYA5", null }, .{ "other", null } }) |case| {
        var bytes = f.image(false, "ProductName", "KAWARI");
        const end = f.field(&bytes, second + 24, "ProductName", case[0]);
        f.finish(&bytes, end);
        f.putWord(&bytes, f.version + 128, 70);
        f.putWord(&bytes, second, end - second);
        f.putWord(&bytes, second + 4, 1);
        f.wide(&bytes, second + 6, "040904b0");
        try f.check(case[1], &bytes);
    }
}
