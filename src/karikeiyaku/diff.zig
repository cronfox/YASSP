const std = @import("std");
const mem = std.mem;
const Bytes = []const u8;

// Keep line breaks on source slices for copying, but compare LF and CRLF alike.
fn takeLine(rest: *Bytes) !Bytes {
    if (rest.len == 0) return error.InvalidPatch;
    const end = if (mem.findScalar(u8, rest.*, '\n')) |i| i + 1 else rest.len;
    const raw = rest.*[0..end];
    rest.* = rest.*[end..];
    return raw;
}

fn content(raw: Bytes) Bytes {
    return mem.cutSuffix(u8, raw, "\r\n") orelse mem.cutSuffix(u8, raw, "\n") orelse raw;
}

fn decimal(s: Bytes) !usize {
    for (s) |c| if (!std.ascii.isDigit(c)) return error.InvalidPatch;
    return std.fmt.parseInt(usize, s, 10) catch error.InvalidPatch;
}

const Range = struct {
    offset: usize,
    count: usize,

    fn parse(s: Bytes) !Range {
        var fields = mem.splitScalar(u8, s, ',');
        const start = try decimal(fields.first());
        const count = if (fields.next()) |n| try decimal(n) else 1;
        if (fields.next() != null or (start == 0 and count != 0)) return error.InvalidPatch;
        // A zero-length range names the line *before* the insertion point.
        return .{ .offset = if (count == 0) start else start - 1, .count = count };
    }
};

fn hunk(line: Bytes) !struct { Range, Range } {
    const ranges = mem.cutPrefix(u8, line, "@@ -") orelse return error.InvalidPatch;
    const old, const rest = mem.cut(u8, ranges, " +") orelse return error.InvalidPatch;
    const new, const description = mem.cut(u8, rest, " @@") orelse return error.InvalidPatch;
    if (description.len != 0 and description[0] != ' ') return error.InvalidPatch;
    return .{ try Range.parse(old), try Range.parse(new) };
}

/// Apply one GNU unified diff to a paragraph, without its terminal separator.
pub fn apply(a: std.mem.Allocator, original: []const u8, patch: []const u8) ![]const u8 {
    var diff = patch;
    for ([_]Bytes{ "--- ", "+++ " }) |prefix| {
        const header = content(try takeLine(&diff));
        if (!mem.startsWith(u8, header, prefix) or header.len == prefix.len) return error.InvalidPatch;
    }
    if (diff.len == 0 or mem.findScalar(u8, patch, 0) != null) return error.InvalidPatch;

    var source = original;
    const first = try takeLine(&source);
    const eol: Bytes = if (mem.endsWith(u8, first, "\r\n")) "\r\n" else "\n";
    source = original;
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(a);
    var consumed: usize = 0;
    var emitted: usize = 0;
    while (diff.len != 0) {
        var old, var new = try hunk(content(try takeLine(&diff)));
        if (old.offset < consumed or new.offset < emitted or
            old.offset - consumed != new.offset - emitted) return error.InvalidPatch;

        const gap = source;
        while (consumed < old.offset) : (consumed += 1) _ = try takeLine(&source);
        try out.appendSlice(a, gap[0 .. gap.len - source.len]);
        emitted = new.offset;

        // Decrement counts as lines are consumed: never add untrusted ranges
        // or reserve space based on their declared lengths.
        var changed = false;
        while (old.count != 0 or new.count != 0) {
            const line = content(try takeLine(&diff));
            if (line.len == 0) return error.InvalidPatch;
            const tag = line[0];
            if (tag != ' ' and tag != '-' and tag != '+') return error.InvalidPatch;
            if (tag != '+') {
                if (old.count == 0) return error.InvalidPatch;
                const raw = try takeLine(&source);
                if (!mem.eql(u8, content(raw), line[1..])) return error.InvalidPatch;
                if (tag == ' ') try out.appendSlice(a, raw);
                old.count -= 1;
                consumed += 1;
            }
            if (tag != '-') {
                if (new.count == 0) return error.InvalidPatch;
                if (tag == '+') {
                    // Inserting after the unterminated last source line.
                    if (out.items.len != 0 and out.items[out.items.len - 1] != '\n') try out.appendSlice(a, eol);
                    try out.appendSlice(a, line[1..]);
                    try out.appendSlice(a, eol);
                }
                new.count -= 1;
                emitted += 1;
            }
            if (tag != ' ') changed = true;
            if (diff.len != 0 and diff[0] == '\\') {
                if (!mem.eql(u8, content(try takeLine(&diff)), "\\ No newline at end of file") or
                    source.len != 0 or (tag != '-' and diff.len != 0)) return error.InvalidPatch;
            }
        }
        if (!changed) return error.InvalidPatch;
    }

    try out.appendSlice(a, source);
    out.items.len = content(out.items).len;
    return out.toOwnedSlice(a);
}

const headers = "--- before\t2026-01-01\n+++ after\t2026-01-02\n";

test "context matches across line endings without rewriting untouched dictionary bytes" {
    const a = std.testing.allocator;
    const result = try apply(a, "Demo.Walk{\r\n\tkeep  \nold\r\n}", headers ++
        "@@ -1,4 +1,5 @@ Demo.Walk\n Demo.Walk{\n \tkeep  \n-old\n+new\n+\n }\n" ++
        "\\ No newline at end of file\n");
    defer a.free(result);
    try std.testing.expectEqualStrings("Demo.Walk{\r\n\tkeep  \nnew\r\n\r\n}", result);
}

test "zero context insertions and deletions shift later target coordinates" {
    const a = std.testing.allocator;
    const result = try apply(a, "Demo{\na\nb\nc\r\nd\n}", headers ++
        "@@ -1,0 +2,2 @@\r\n+x\r\n+y\r\n" ++
        "@@ -3 +4,0 @@\r\n-b\r\n" ++
        "@@ -5 +6 @@\r\n-d\r\n+z\r\n");
    defer a.free(result);
    try std.testing.expectEqualStrings("Demo{\nx\ny\na\nc\r\nz\n}", result);
}

test "GNU markers can independently terminate the removed and added sides" {
    const a = std.testing.allocator;
    const result = try apply(a, "Demo{\r\n}", headers ++
        "@@ -2 +2,2 @@\n-}\n\\ No newline at end of file\n" ++
        "+\treturn 1\n+}\n\\ No newline at end of file\n");
    defer a.free(result);
    try std.testing.expectEqualStrings("Demo{\r\n\treturn 1\r\n}", result);
}

test "a malformed or conflicting diff cannot partially patch a function" {
    const change = "@@ -2 +2 @@\n-old\n+new\n";
    for ([_]Bytes{
        change,
        headers,
        headers ++ "@@ -1 +1 @@\n Demo{\n",
        headers ++ "@@ -1,2 +1,2 @@\n Other{\n-old\n+new\n",
        headers ++ "@@ -2 +2 @@\n- old\n+new\n",
        headers ++ "@@ -2 +3 @@\n-old\n+new\n",
        headers ++ "@@ -0 +1 @@\n-Demo{\n+Other{\n",
        headers ++ "@@ -4,0 +5 @@\n+beyond\n",
        headers ++ "@@ -2,2 +2 @@\n-old\n+new\n",
        headers ++ "@@ -2 +2,2 @@\n-old\n+new\n",
        headers ++ "@@ -2 +2,18446744073709551616 @@\n-old\n+new\n",
        headers ++ "@@ -2,18446744073709551615 +2 @@\n-old\n+new\n",
        headers ++ "@@ -2 +2 @@\n-old\n\\ No newline at end of file\n+new\n",
        headers ++ change ++ "\\ No newline at end of file\n",
        headers ++ change ++ change,
        headers ++ change ++ "trailing garbage\n",
        headers ++ change ++ headers ++ change,
    }) |patch| {
        try std.testing.expectError(error.InvalidPatch, apply(std.testing.allocator, "Demo{\nold\n}", patch));
    }
}
