const std = @import("std");
const mem = std.mem;
const Sha256 = std.crypto.hash.sha2.Sha256;

pub const Error = error{ AmbiguousParagraph, ChangedParagraph };
pub const Span = struct { start: usize, end: usize };

/// Only return null for an absent heading. A modified definition rules out
/// applying an older matching definition found in another dictionary.
pub fn find(text: []const u8, name: []const u8, sha256: []const u8) Error!?Span {
    if (mem.find(u8, text, name) == null) return null;

    var scan: Scanner = .{};
    var start: ?usize = null;
    var end: ?usize = null;
    var offset: usize = if (mem.startsWith(u8, text, "\xef\xbb\xbf")) 3 else 0;
    var lines = mem.splitScalar(u8, text[offset..], '\n');
    while (lines.next()) |raw| {
        const line = if (offset + raw.len == text.len) raw else mem.cutSuffix(u8, raw, "\r") orelse raw;
        if (scan.depth == 0 and scan.until == null and line.len == name.len + 1 and
            line[name.len] == '{' and mem.startsWith(u8, line, name))
        {
            if (start != null) return error.AmbiguousParagraph;
            start = offset;
        }
        scan.consume(line);
        if (start != null and end == null and scan.depth == 0) end = offset + line.len;
        offset += raw.len + 1;
    }

    const begin = start orelse return null;
    const block = text[begin .. end orelse return error.ChangedParagraph];
    if (!mem.endsWith(u8, block, "\n}")) return error.ChangedParagraph;
    var hash = Sha256.init(.{});
    var parts = mem.splitSequence(u8, block, "\r\n");
    hash.update(parts.first());
    while (parts.next()) |part| {
        hash.update("\n");
        hash.update(part);
    }
    const digest = std.fmt.bytesToHex(hash.finalResult(), .lower);
    if (!mem.eql(u8, &digest, sha256)) return error.ChangedParagraph;
    return .{ .start = begin, .end = begin + block.len };
}

const Scanner = struct {
    depth: usize = 0,
    until: ?[]const u8 = null,

    fn consume(self: *Scanner, line: []const u8) void {
        var i: usize = 0;
        while (i < line.len) {
            if (self.until) |delimiter| {
                const close = mem.findPos(u8, line, i, delimiter) orelse return;
                i = close + delimiter.len;
                self.until = null;
                continue;
            }
            switch (line[i]) {
                '/' => {
                    if (mem.startsWith(u8, line[i..], "//")) return;
                    if (mem.startsWith(u8, line[i..], "/*")) {
                        self.until = "*/";
                        i += 2;
                        continue;
                    }
                },
                // YAYA doubles quotes rather than escaping them with a
                // backslash. Adjacent closing/opening quotes have that effect.
                '\'', '"' => {
                    const heredoc = i >= 2 and mem.eql(u8, line[i - 2 .. i], "<<");
                    self.until = if (heredoc)
                        (if (line[i] == '"') "\">>" else "'>>")
                    else
                        line[i..][0..1];
                },
                '{' => self.depth += 1,
                '}' => self.depth -|= 1,
                else => {},
            }
            i += 1;
        }
    }
};

const example = "Example{\n\treturn 0\n}";

fn findExample(text: []const u8) Error!?usize {
    var digest: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(example, &digest, .{});
    const span = try find(text, "Example", &std.fmt.bytesToHex(digest, .lower)) orelse return null;
    return span.start;
}

test "inactive headings cannot select a paragraph or hide the active one" {
    inline for ([_][]const u8{
        "// Example{ /*\n",
        "/*\n" ++ example ++ "\n*/\n",
        "Other{\n" ++ example ++ "\n}\n",
        "Other{\n\t'Example{ /*'\n\t\"//\"\"{\"\n}\n",
        "<<\"\n\"\n" ++ example ++ "\n\">>\n",
        "Other." ++ example ++ "\n",
        " " ++ example ++ "\n",
    }) |inactive| {
        try std.testing.expect(try findExample(inactive) == null);
        try std.testing.expectEqual(@as(?usize, inactive.len), try findExample(inactive ++ example ++ "\n" ++ inactive));
    }
}

test "duplicate active headings are ambiguous regardless of content" {
    const changed = "Example{\n\treturn 1\n}";
    try std.testing.expectError(error.AmbiguousParagraph, findExample(example ++ "\n" ++ example));
    try std.testing.expectError(error.AmbiguousParagraph, findExample(changed ++ "\n" ++ example));
    try std.testing.expectError(error.AmbiguousParagraph, findExample(example ++ "\n" ++ changed));
}

test "only CRLF is normalized and the offset addresses original bytes" {
    const prefix = "\xef\xbb\xbf// x\r\n";
    try std.testing.expectEqual(@as(?usize, prefix.len), try findExample(prefix ++ "Example{\r\n\treturn 0\n}\r\n"));
    try std.testing.expectEqual(@as(?usize, 3), try findExample("\xef\xbb\xbf" ++ example));
    try std.testing.expectError(error.ChangedParagraph, findExample(example ++ "\r"));
    try std.testing.expectError(error.ChangedParagraph, findExample(example ++ " // note"));
    try std.testing.expectError(error.ChangedParagraph, findExample("Example{\n return 0\n}"));
}
