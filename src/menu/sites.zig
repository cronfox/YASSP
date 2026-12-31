//! Site records stay intact in Control.value. Both the popup and the input
//! queue already own that slice, even if the Ghost changes its next list.
const std = @import("std");
const t = @import("../live_types.zig");
const webAddress = @import("../explorer/model.zig").webAddress;
const Bytes = t.Bytes;

pub const max_bytes = 256 * 1024;
// Headings and separators occupy a Reference5 slot but have no command.
pub const Entries = [512]struct { raw: ?Bytes = null, label: Bytes };
const Record = union(enum) { link: Site, heading: Bytes, separator };

pub const Site = struct {
    name: Bytes,
    target: Bytes,
    banner: Bytes,
    talk: Bytes,

    /// Only actionable records may reach a thumbnail, SHIORI or the browser.
    pub fn parse(raw: Bytes) ?Site {
        const row = record(raw) orelse return null;
        return if (row == .link) row.link else null;
    }

    fn record(raw: Bytes) ?Record {
        if (raw.len > max_bytes or std.mem.findAny(u8, raw, "\r\n\x00\x02") != null) return null;
        var fields = std.mem.splitScalar(u8, raw, 1);
        const site = Site{
            .name = std.mem.trim(u8, fields.next().?, " \t"),
            .target = fields.next() orelse "",
            .banner = fields.next() orelse "",
            .talk = fields.next() orelse "",
        };
        if (fields.next() != null or std.mem.findScalar(u8, site.name, '\t') != null) return null;
        if (site.name.len == 0 or std.mem.eql(u8, site.name, "-")) return .separator;
        if (std.mem.trim(u8, site.target, " \t").len == 0) return .{ .heading = site.name };
        if (site.script()) |text| {
            if (std.mem.trim(u8, text, " \t").len == 0) return null;
        } else if (!webAddress(site.target)) return null;
        return .{ .link = site };
    }

    pub fn script(self: Site) ?Bytes {
        const prefix = "script:";
        return if (std.mem.startsWith(u8, self.target, prefix)) self.target[prefix.len..] else null;
    }

    pub fn choice(self: Site, a: std.mem.Allocator, cmd: t.Control) !t.Event {
        // Reference4 is the side (0/1), not the dress-up owner or menu type.
        const refs = try a.create([6]?Bytes);
        refs.* = .{ self.name, self.target, self.banner, @tagName(cmd.kind), if (cmd.scope == 0) "0" else "1", try std.fmt.allocPrint(a, "{d}", .{cmd.number}) };
        return .{ .id = "OnRecommendsiteChoice", .refs = refs };
    }
};

pub fn collect(out: *Entries, value: Bytes) usize {
    var records = std.mem.tokenizeScalar(u8, value, 2);
    var len: usize = 0;
    while (records.next()) |raw| {
        out[len] = switch (Site.record(raw) orelse continue) {
            .link => |site| .{ .raw = raw, .label = site.name },
            .heading => |label| .{ .label = label },
            .separator => .{ .label = "" },
        };
        len += 1;
        if (len == out.len) break;
    }
    return len;
}
