//! The index selects verified functions. Neither the index nor a diff header
//! specifies a destination path in the Ghost package.
const std = @import("std");
const mem = std.mem;
const Io = std.Io;
const Allocator = mem.Allocator;
const Bytes = []const u8;
const paragraph = @import("paragraph.zig");
const diff = @import("diff.zig");
pub const max_rules = 32;

pub const Rule = struct {
    function: Bytes,
    sha256: Bytes,
    patch: Bytes,

    pub fn match(self: Rule, a: Allocator, text: Bytes) !?Edit {
        const span = try paragraph.find(text, self.function, self.sha256) orelse return null;
        const original = text[span.start..span.end];
        const replacement = try diff.apply(a, original, self.patch);
        if (mem.eql(u8, original, replacement)) return error.InvalidPatch;
        return .{ .start = span.start, .end = span.end, .replacement = replacement };
    }
};

pub const Edit = struct {
    start: usize,
    end: usize,
    replacement: Bytes,

    fn before(_: void, lhs: Edit, rhs: Edit) bool {
        return lhs.start < rhs.start;
    }
};

/// Offsets always refer to the unmodified dictionary, even when several
/// functions share a file and the index lists them in a different order.
pub fn apply(a: Allocator, text: Bytes, edits: []Edit) !Bytes {
    if (edits.len == 1 and edits[0].start == 0 and edits[0].end == text.len) return edits[0].replacement;
    mem.sort(Edit, edits, {}, Edit.before);
    var parts: [max_rules * 2 + 1]Bytes = undefined;
    var at: usize = 0;
    for (edits, 0..) |edit, i| {
        if (edit.start < at) return error.AmbiguousParagraph;
        parts[i * 2] = text[at..edit.start];
        parts[i * 2 + 1] = edit.replacement;
        at = edit.end;
    }
    parts[edits.len * 2] = text[at..];
    return mem.concat(a, u8, parts[0 .. edits.len * 2 + 1]);
}

fn read(io: Io, a: Allocator, dir: Io.Dir, filename: Bytes, limit: usize) !Bytes {
    // Never block on a FIFO or read through a link substituted for a patch.
    const file: Io.File = .{
        .handle = try std.posix.openat(dir.handle, filename, .{ .CLOEXEC = true, .NOFOLLOW = true, .NONBLOCK = true, .NOCTTY = true }, 0),
        .flags = .{ .nonblocking = true },
    };
    defer file.close(io);
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size > limit) return error.InvalidPatchFile;
    const data = try a.alloc(u8, @intCast(stat.size));
    if (try file.readPositionalAll(io, data, 0) != data.len) return error.InvalidPatchFile;
    return data;
}

/// Name-only packages have no independent UUID. When one is present an
/// empty allowlist is not a wildcard, even if the fingerprint matches.
fn accepts(uuids: Bytes, uuid: ?[24]u8) !bool {
    if (uuids.len == 0) return uuid == null;
    var allowed = uuid == null;
    var ids = mem.splitScalar(u8, uuids, ',');
    while (ids.next()) |id| {
        var decoded: [16]u8 = undefined;
        const decoder = &std.base64.standard.Decoder;
        if (id.len != 24 or try decoder.calcSizeForSlice(id) != decoded.len) return error.InvalidUuid;
        try decoder.decode(&decoded, id);
        if (uuid) |value| allowed = allowed or mem.eql(u8, id, &value);
    }
    return allowed;
}

pub fn load(io: Io, a: Allocator, path: Bytes, name: Bytes, uuid: ?[24]u8) !?[]const Rule {
    if (!Io.Dir.path.isAbsolute(path)) return error.RelativeCatalogPath;
    const dir = try Io.Dir.openDirAbsolute(io, Io.Dir.path.dirname(path) orelse return error.InvalidPatchFile, .{ .follow_symlinks = false });
    defer dir.close(io);
    const index = try read(io, a, dir, Io.Dir.path.basename(path), 256 * 1024);
    if (!std.unicode.utf8ValidateSlice(index) or mem.findScalar(u8, index, 0) != null) return error.InvalidPatchIndex;
    var rules: std.ArrayList(Rule) = .empty;
    var left: usize = 32 * 1024 * 1024;
    var lines = mem.splitScalar(u8, mem.cutPrefix(u8, index, "\xef\xbb\xbf") orelse index, '\n');
    while (lines.next()) |raw| {
        const line = mem.cutSuffix(u8, raw, "\r") orelse raw;
        if (line.len == 0 or mem.startsWith(u8, line, "//")) continue;
        var fields = mem.splitScalar(u8, line, '\t');
        const ghost = fields.first();
        const ids = fields.next() orelse return error.InvalidPatchIndex;
        const function = fields.next() orelse return error.InvalidPatchIndex;
        const sha256 = fields.next() orelse return error.InvalidPatchIndex;
        const filename = fields.next() orelse return error.InvalidPatchIndex;
        _ = fields.next(); // Optional explanation for maintainers.
        if (fields.next() != null or ghost.len == 0 or function.len == 0 or
            mem.findAny(u8, function, "{}\r") != null) return error.InvalidPatchIndex;
        if (!mem.eql(u8, ghost, name)) continue;
        if (!try accepts(ids, uuid)) return null;
        if (sha256.len != 64) return error.InvalidFingerprint;
        for (sha256) |c| switch (c) {
            '0'...'9', 'a'...'f' => {},
            else => return error.InvalidFingerprint,
        };
        if (mem.findAny(u8, filename, "/\\\r") != null or !mem.endsWith(u8, filename, ".diff")) return error.InvalidPatchFile;
        if (rules.items.len == max_rules) return error.TooManyRules;
        for (rules.items) |other| if (mem.eql(u8, function, other.function)) return error.DuplicateFunction;
        const patch = try read(io, a, dir, filename, @min(left, 4 * 1024 * 1024));
        left -= patch.len;
        try rules.append(a, .{ .function = function, .sha256 = sha256, .patch = patch });
    }
    return if (rules.items.len == 0) null else rules.items;
}

test "Wine patch index rejects duplicates, invalid fingerprints and paths outside the table directory" {
    const testing = std.testing;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const row = "Demo\t\tOnBoot\t03026cdf2665a24c3766d6110fa43b5d868a857e5d9c04d2b97218faba95e1b9\t";
    try tmp.dir.writeFile(io, .{ .sub_path = "demo.diff", .data = "--- old\n+++ new\n@@ -1 +1 @@\n-old\n+new\n" });
    try tmp.dir.writeFile(io, .{ .sub_path = "rules.txt", .data = row ++ "demo.diff\n" ++ row ++ "demo.diff" });
    const path = try tmp.dir.realPathFileAlloc(io, "rules.txt", a);
    try testing.expectError(error.DuplicateFunction, load(io, a, path, "Demo", null));
    try testing.expectError(error.RelativeCatalogPath, load(io, a, "rules.txt", "Demo", null));
    try tmp.dir.writeFile(io, .{ .sub_path = "rules.txt", .data = row ++ "../demo.diff" });
    try testing.expectError(error.InvalidPatchFile, load(io, a, path, "Demo", null));
    try tmp.dir.writeFile(io, .{ .sub_path = "rules.txt", .data = "Demo\t\tOnBoot\tabcd\tdemo.diff" });
    try testing.expectError(error.InvalidFingerprint, load(io, a, path, "Demo", null));
}
