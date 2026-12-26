//! Pure wire vocabulary shared by the protocol reader and standalone child
//! transports. Neither the framing transport nor a filename selects a dialect.
const std = @import("std");
const Bytes = []const u8;
const eql = std.ascii.eqlIgnoreCase;

pub const Method = enum {
    get,
    notify,
    version,
    sentence,
    word,
    status,
    string,
    owner_ghost,
    other_ghost,
    communicate,
    teach,
};

/// Materia calls its 2.3 revision 2.3b, with 2.3 in its wire examples.
pub fn legacy(version: Bytes) bool {
    if (!std.mem.startsWith(u8, version, "2.") or version.len == 2) return false;
    return std.mem.eql(u8, version, "2.3b") or std.mem.findNone(u8, version[2..], "0123456789") == null;
}

pub fn supported(version: Bytes) bool {
    return std.mem.eql(u8, version, "3.0") or legacy(version);
}

/// 2.x uses a command and often a noun; in 3.0 the ID header names the
/// event or resource. Retain spelling on the original Message, not here.
pub fn classify(version: Bytes, method: Bytes) ?Method {
    if (std.mem.eql(u8, version, "3.0")) {
        if (std.mem.eql(u8, method, "GET")) return .get;
        if (std.mem.eql(u8, method, "NOTIFY")) return .notify;
        return null;
    }
    if (!legacy(version)) return null;
    if (eql(method, "GET Version")) return .version;
    if (eql(method, "GET Sentence")) return .sentence;
    if (eql(method, "GET Word")) return .word;
    if (eql(method, "GET Status")) return .status;
    if (eql(method, "GET String")) return .string;
    if (eql(method, "NOTIFY OwnerGhostName")) return .owner_ghost;
    if (eql(method, "NOTIFY OtherGhostName")) return .other_ghost;
    if (eql(method, "COMMUNICATE Sentence")) return .communicate;
    if (eql(method, "TEACH")) return .teach;
    return null;
}

test "legacy nouns never change the meaning of a SHIORI/3 event" {
    const t = std.testing;
    try t.expectEqual(Method.sentence, classify("2.2", "Get Sentence").?);
    try t.expectEqual(Method.other_ghost, classify("2.3b", "NOTIFY OtherGhostName").?);
    try t.expectEqual(Method.teach, classify("2.4", "TEACH").?);
    try t.expectEqual(Method.get, classify("3.0", "GET").?);
    try t.expectEqual(null, classify("3.0", "GET Sentence"));
    try t.expectEqual(null, classify("2.5", "GET"));
    for ([_]Bytes{ "2", "2.", "2.-1", "2.3.1", "2.5beta", "3.999", "4.0" }) |version| {
        try t.expect(!supported(version));
    }
}
