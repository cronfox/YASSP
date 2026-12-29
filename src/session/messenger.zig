//! One confirmed user message, one SHIORI request. The reply is for the local
//! messenger, not the Stage, other Ghosts or the ordinary talk observer.
const std = @import("std");
const events = @import("../shiori/events.zig");
const sakura = @import("../sakura.zig");
const characters = @import("../sakura/characters.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;

pub const max_input = 4096;
pub const max_wait_ms: u64 = @import("../timeouts.zig").ghost_request_s * 1000;
pub const Request = struct { serial: u64, body: Bytes };
pub const Queued = struct { request: Request, expires: u64 };
/// Null means failure; an empty string is a successful silent response.
pub const Reply = struct { serial: u64, text: ?Bytes = null };
const max_script = 64 * 1024;

/// Private resident pipe backlog. Only encoded one-way notices are retained;
/// their original authority, nesting depth and all borrowed fields travel
/// together. The bridge mutex protects both ends of this FIFO.
pub const Backlog = struct {
    frames: [32]Bytes = undefined,
    head: usize = 0,
    len: usize = 0,
    bytes: usize = 0,
    running: bool = false,
    closing: bool = false,
    redraw: bool = false,
    release_packages: bool = false,
    reset_declined: bool = false,
    manager_proxy: ?bool = null,

    pub fn busy(self: *const Backlog) bool {
        return self.running or self.release_packages or self.reset_declined or self.manager_proxy != null or self.len != 0;
    }

    pub fn discard(self: *Backlog, gpa: Allocator) void {
        while (self.pop()) |raw| gpa.free(raw);
    }

    pub fn push(self: *Backlog, gpa: Allocator, raw: Bytes) !void {
        if (self.len == self.frames.len or raw.len > @import("../ipc.zig").max_payload - self.bytes)
            return error.PackageBusy;
        self.frames[(self.head + self.len) % self.frames.len] = try gpa.dupe(u8, raw);
        self.len += 1;
        self.bytes += raw.len;
    }

    pub fn pop(self: *Backlog) ?Bytes {
        if (self.len == 0) return null;
        const raw = self.frames[self.head];
        self.head = (self.head + 1) % self.frames.len;
        self.len -= 1;
        self.bytes -= raw.len;
        return raw;
    }
};

pub fn validate(body: Bytes) !void {
    if (body.len > max_input) return error.InvalidMessage;
    const view = std.unicode.Utf8View.init(body) catch return error.InvalidMessage;
    var chars = view.iterator();
    var visible = false;
    while (chars.nextCodepoint()) |cp| switch (cp) {
        0...31, 127...159, 0x2028, 0x2029 => return error.InvalidMessage,
        ' ', 0xa0, 0x1680, 0x2000...0x200f, 0x202f, 0x205f, 0x2060, 0x3000, 0xfeff => {},
        else => visible = true,
    };
    if (!visible) return error.InvalidMessage;
}

/// Use the resident's normal protocol and strict charset conversion. Bypass
/// talk dispatch deliberately: To, Reference0, ValueNotify and script actions
/// must never turn this private exchange into another request.
pub fn request(a: Allocator, client: *events.Client, body: Bytes, status: Bytes) !Bytes {
    const answer = try client.request(a, .{
        .id = "OnCommunicate",
        .sender_type = "external,communicate",
        .external = true,
        .confidential = true,
        .status = status,
        .refs = &.{ "user", body },
    });
    const script = answer.script orelse {
        if (answer.status >= 200 and answer.status < 300) return "";
        return error.InvalidShioriResponse;
    };
    if (script.len > max_script) return error.ScriptLimit;
    return script;
}

/// Flatten all spoken pages for the read-only reply pane. Never expose a
/// choice's action or interpret decoded characters a second time.
pub fn text(a: Allocator, script: Bytes) !Bytes {
    if (script.len > max_script) return error.ScriptLimit;
    if (std.mem.findAny(u8, script, "\\%") == null) return script;
    var out: std.ArrayList(u8) = .empty;
    for (try sakura.parse(a, script)) |*token| {
        var scratch: [4]u8 = undefined;
        if (characters.text(token, &scratch)) |value| {
            try out.appendSlice(a, value);
        } else if (token.kind == .command) {
            const tag = token.name;
            if (std.mem.eql(u8, tag, "e") or std.mem.eql(u8, tag, "z")) break;
            if (std.mem.eql(u8, tag, "n") or std.mem.eql(u8, tag, "x")) {
                try out.append(a, '\n');
            } else if (tag[0] == 'q' and token.args.len >= 2) {
                try out.appendSlice(a, token.args[@intFromBool(token.legacy_choice)]);
                if (token.legacy_choice) try out.append(a, '\n');
            }
        }
    }
    return out.items;
}
