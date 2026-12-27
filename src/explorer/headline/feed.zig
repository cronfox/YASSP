//! A bounded, forward-only reader for RSS 1.0/2.0 and Atom. No DTDs,
//! external entities, stylesheets, media enclosures or secondary requests.
const std = @import("std");
const http = @import("../http.zig");
const mem = std.mem;
const Allocator = mem.Allocator;
const Bytes = []const u8;
const eql = std.ascii.eqlIgnoreCase;
const space = " \t\r\n";

pub const Item = struct {
    title: Bytes,
    url: Bytes = "",
    date: Bytes = "",
    author: Bytes = "",
    summary: Bytes = "",
};

fn trim(raw: Bytes) Bytes {
    return mem.trim(u8, raw, space);
}

fn local(name: Bytes) Bytes {
    return if (mem.findScalarLast(u8, name, ':')) |at| name[at + 1 ..] else name;
}

const Tag = struct {
    name: Bytes,
    href: Bytes = "",
    rel: Bytes = "",
    base: Bytes = "",
    kind: Bytes = "",
    encoding: Bytes = "",

    fn parse(raw: Bytes) !Tag {
        const n = mem.findAny(u8, raw, space) orelse raw.len;
        if (n == 0) return error.InvalidFeed;
        var tag: Tag = .{ .name = raw[0..n] };
        var rest = mem.trimStart(u8, raw[n..], space);
        while (rest.len != 0) {
            const pair = mem.cutScalar(u8, rest, '=') orelse return error.InvalidFeed;
            const key = mem.trimEnd(u8, pair[0], space);
            const quoted = mem.trimStart(u8, pair[1], space);
            if (key.len == 0 or mem.findAny(u8, key, space) != null or quoted.len == 0 or
                (quoted[0] != '\'' and quoted[0] != '"')) return error.InvalidFeed;
            const end = mem.findScalarPos(u8, quoted, 1, quoted[0]) orelse return error.InvalidFeed;
            const value = quoted[1..end];
            if (eql(key, "href")) tag.href = value;
            if (eql(key, "rel")) tag.rel = value;
            if (eql(key, "xml:base")) tag.base = value;
            if (eql(key, "type")) tag.kind = value;
            if (eql(key, "encoding")) tag.encoding = value;
            rest = mem.trimStart(u8, quoted[end + 1 ..], space);
        }
        return tag;
    }
};

pub fn encoding(raw: Bytes) !Bytes {
    const xml = mem.trimStart(u8, raw, space);
    if (mem.startsWith(u8, xml, "<?xml") and xml.len > 5 and std.ascii.isWhitespace(xml[5])) {
        const n = mem.find(u8, xml, "?>") orelse return error.InvalidFeed;
        const tag = try Tag.parse(xml[2..n]);
        if (tag.encoding.len != 0) return tag.encoding;
    }
    return "UTF-8";
}

const Token = union(enum) { open: Tag, close: Bytes, text: Bytes, cdata: Bytes };
const Xml = struct {
    rest: Bytes,
    empty: ?Bytes = null,

    fn take(self: *Xml, start: usize, end: Bytes) !Bytes {
        const n = mem.findPos(u8, self.rest, start, end) orelse return error.InvalidFeed;
        const data = self.rest[start..n];
        self.rest = self.rest[n + end.len ..];
        return data;
    }

    fn next(self: *Xml) !?Token {
        if (self.empty) |name| {
            self.empty = null;
            return .{ .close = name };
        }
        while (self.rest.len != 0) {
            const s = self.rest;
            if (s[0] != '<') {
                const n = mem.findScalar(u8, s, '<') orelse s.len;
                self.rest = s[n..];
                return .{ .text = s[0..n] };
            }
            if (mem.startsWith(u8, s, "<!--")) {
                _ = try self.take(4, "-->");
                continue;
            }
            if (mem.startsWith(u8, s, "<?")) {
                _ = try self.take(2, "?>");
                continue;
            }
            if (mem.startsWith(u8, s, "<![CDATA[")) return .{ .cdata = try self.take(9, "]]>") };
            if (mem.startsWith(u8, s, "<!")) return error.InvalidFeed;
            if (mem.startsWith(u8, s, "</")) return .{ .close = trim(try self.take(2, ">")) };
            var quote: u8 = 0;
            for (s[1..], 1..) |c, i| {
                if (c == '<') return error.InvalidFeed;
                if (quote != 0) {
                    if (c == quote) quote = 0;
                } else if (c == '"' or c == '\'') {
                    quote = c;
                } else if (c == '>') {
                    const empty = s[i - 1] == '/';
                    const tag = try Tag.parse(s[1 .. i - @as(usize, @intFromBool(empty))]);
                    if (empty) self.empty = tag.name;
                    self.rest = s[i + 1 ..];
                    return .{ .open = tag };
                }
            }
            return error.InvalidFeed;
        }
        return null;
    }
};

fn codepoint(name: Bytes) ?u21 {
    if (mem.eql(u8, name, "amp")) return '&';
    if (mem.eql(u8, name, "quot")) return '"';
    if (mem.eql(u8, name, "apos")) return '\'';
    if (mem.eql(u8, name, "lt")) return '<';
    if (mem.eql(u8, name, "gt")) return '>';
    if (mem.eql(u8, name, "nbsp")) return ' ';
    if (name.len < 2 or name[0] != '#') return null;
    const hex = name[1] == 'x' or name[1] == 'X';
    const cp = std.fmt.parseUnsigned(u21, name[if (hex) @as(usize, 2) else 1..], if (hex) 16 else 10) catch return null;
    if (cp > 0x10ffff or (cp < 32 and cp != 9 and cp != 10 and cp != 13)) return null;
    return cp;
}

// HTML is only interpreted for fields declared to contain it; CDATA and
// plain Atom titles must not undergo an extra round of entity expansion.
fn decoded(a: Allocator, raw: Bytes, html: bool) !Bytes {
    if (mem.findAny(u8, raw, if (html) "<&" else "&") == null) return raw;
    const out = try a.alloc(u8, raw.len);
    var i: usize = 0;
    var n: usize = 0;
    while (i < raw.len) {
        if (raw[i] == '&') {
            const window = raw[i..@min(raw.len, i + 16)];
            if (mem.findScalar(u8, window, ';')) |semi| {
                if (codepoint(window[1..semi])) |cp| {
                    n += std.unicode.utf8Encode(cp, out[n..]) catch return error.InvalidFeed;
                    i += semi + 1;
                    continue;
                }
            }
            if (!html) return error.InvalidFeed;
        } else if (html and raw[i] == '<' and i + 1 < raw.len and (std.ascii.isAlphabetic(raw[i + 1]) or raw[i + 1] == '/')) {
            if (mem.findScalarPos(u8, raw, i + 1, '>')) |end| {
                i = end + 1;
                out[n] = ' ';
                n += 1;
                continue;
            }
        }
        out[n] = raw[i];
        n += 1;
        i += 1;
    }
    return out[0..n];
}

pub fn text(a: Allocator, raw: Bytes) !Bytes {
    const value = trim(raw);
    for (value, 0..) |c, i| {
        if (c > 32 and c != 127) continue;
        if (c == ' ' and i + 1 < value.len and value[i + 1] > 32) continue;
        const out = try a.alloc(u8, value.len);
        @memcpy(out[0..i], value[0..i]);
        var n = i;
        for (value[i..]) |byte| {
            if (byte <= 32 or byte == 127) {
                if (n == 0 or out[n - 1] == ' ') continue;
                out[n] = ' ';
            } else out[n] = byte;
            n += 1;
        }
        return trim(out[0..n]);
    }
    return value;
}

pub fn link(a: Allocator, base: std.Uri, raw: Bytes) !Bytes {
    return http.resolve(a, base, trim(raw)) catch |err| switch (err) {
        error.InvalidUrl => "",
        else => return err,
    };
}

fn date(a: Allocator, value: Bytes) !Bytes {
    // RFC 3339 (Atom/DC) or RFC 822 (RSS). Preserve the source's wall time.
    var fields = mem.tokenizeAny(u8, value, " ,:-Tt.+Z");
    var numbers: [6]u16 = @splat(0);
    if (value.len > 4 and value[4] == '-') {
        for (numbers[0..3]) |*v| v.* = std.fmt.parseUnsigned(u16, fields.next() orelse return "", 10) catch return "";
    } else {
        const start = if (mem.findScalar(u8, value, ',')) |at| value[at + 1 ..] else value;
        fields = mem.tokenizeAny(u8, start, " :");
        numbers[2] = std.fmt.parseUnsigned(u16, fields.next() orelse return "", 10) catch return "";
        const month = fields.next() orelse return "";
        for ([_]Bytes{ "Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec" }, 1..) |name, i| {
            if (eql(month, name)) numbers[1] = @intCast(i);
        }
        numbers[0] = std.fmt.parseUnsigned(u16, fields.next() orelse return "", 10) catch return "";
        if (numbers[0] < 100) numbers[0] += if (numbers[0] < 50) @as(u16, 2000) else 1900;
    }
    for (numbers[3..]) |*v| v.* = std.fmt.parseUnsigned(u16, fields.next() orelse break, 10) catch break;
    const year, const month, const day, const hour, const minute, const second = numbers;
    if (month < 1 or month > 12 or day < 1 or day > 31 or hour > 23 or minute > 59 or second > 60) return "";
    return a.print("{d},{d},{d},{d},{d},{d}", .{ year, month, day, hour, minute, second });
}

const Field = enum { title, link, date, author, summary };
const Frame = struct { name: Bytes, base: std.Uri };
const Capture = struct {
    depth: usize,
    field: Field,
    html: bool,
    data: std.ArrayList(u8) = .empty,

    fn append(self: *Capture, a: Allocator, bytes: Bytes) !void {
        if (bytes.len + self.data.items.len > 64 * 1024) return error.InvalidFeed;
        try self.data.appendSlice(a, bytes);
    }

    fn finish(self: Capture, a: Allocator, item: *Item, base: std.Uri) !void {
        const raw = self.data.items;
        const value = try text(a, if (self.html) try decoded(a, raw, true) else raw);
        if (value.len == 0) return;
        switch (self.field) {
            .title => item.title = value,
            .link => item.url = try link(a, base, value),
            .date => item.date = try date(a, value),
            .author => item.author = value,
            .summary => item.summary = value,
        }
    }
};

fn fieldFor(name: Bytes, atom: bool, item: Item) ?Field {
    if (eql(name, "title")) return .title;
    if (eql(name, "link") and item.url.len == 0) return .link;
    if (eql(name, "updated") or eql(name, "pubDate") or eql(name, "date") or (eql(name, "published") and item.date.len == 0)) return .date;
    if ((!atom and eql(name, "author")) or eql(name, "creator")) return .author;
    if (eql(name, "description") or eql(name, "summary") or (item.summary.len == 0 and (eql(name, "content") or eql(name, "encoded")))) return .summary;
    return null;
}

pub fn parse(a: Allocator, xml: Bytes, base: std.Uri, limit: usize) ![]const Item {
    return scan(a, xml, base, limit, null);
}

/// Validate the feed as for a one-item read, but keep looking for channel
/// metadata even when the document puts entries before its publishing link.
pub fn publishingSite(a: Allocator, xml: Bytes, base: std.Uri) !?Bytes {
    var site: Bytes = "";
    _ = try scan(a, xml, base, 1, &site);
    return if (site.len == 0) null else site;
}

fn scan(a: Allocator, xml: Bytes, base: std.Uri, limit: usize, site: ?*Bytes) ![]const Item {
    for (xml) |c| if (c < 32 and c != '\r' and c != '\n' and c != '\t') return error.InvalidFeed;
    var reader: Xml = .{ .rest = xml };
    var stack: [64]Frame = undefined;
    var depth: usize = 0;
    var root: ?enum { rss, rdf, atom } = null;
    var seen_channel = false;
    var entry: usize = 0;
    var item: Item = .{ .title = "" };
    var capture: ?Capture = null;
    var items: std.ArrayList(Item) = .empty;
    var base_count: usize = 0;
    var site_links: usize = 0;
    while (try reader.next()) |token| switch (token) {
        .open => |tag| {
            if (depth == stack.len) return error.InvalidFeed;
            const name = local(tag.name);
            const parent = if (depth == 0) "" else local(stack[depth - 1].name);
            const channel = depth == 1 and eql(name, "channel");
            const seeking = site != null and site.?.len == 0 and entry == 0 and capture == null and site_links < 512;
            const site_link = seeking and eql(name, "link") and
                (tag.rel.len == 0 or eql(tag.rel, "alternate")) and
                (if (root == .atom) depth == 1 and tag.href.len != 0 else depth == 2 and eql(parent, "channel") and tag.href.len == 0);
            var here = if (depth == 0) base else stack[depth - 1].base;
            if (tag.base.len != 0 and capture == null and (items.items.len < limit or site_link or (seeking and channel))) {
                base_count += 1;
                if (base_count > 512) return error.InvalidFeed;
                const url = try link(a, here, try decoded(a, tag.base, false));
                here = http.parse(url) catch return error.InvalidFeed;
            }
            stack[depth] = .{ .name = tag.name, .base = here };
            depth += 1;
            if (depth == 1) {
                if (root != null) return error.InvalidFeed;
                root = if (eql(name, "feed")) .atom else if (eql(name, "rss")) .rss else if (eql(name, "RDF")) .rdf else return error.InvalidFeed;
                continue;
            }
            if (site_link) {
                site_links += 1;
                if (root == .atom) {
                    site.?.* = try link(a, here, try decoded(a, tag.href, false));
                } else {
                    capture = .{ .depth = depth, .field = .link, .html = false };
                }
                continue;
            }
            if (items.items.len >= limit or capture != null) continue;
            if (channel) seen_channel = true;
            if (entry == 0) {
                const is_item = switch (root.?) {
                    .atom => depth == 2 and eql(name, "entry"),
                    .rss => depth == 3 and eql(parent, "channel") and eql(name, "item"),
                    .rdf => depth == 2 and eql(name, "item"),
                };
                if (is_item) {
                    item = .{ .title = "" };
                    entry = depth;
                }
                continue;
            }
            const field = if (depth == entry + 1)
                fieldFor(name, root == .atom, item) orelse continue
            else if (depth == entry + 2 and eql(parent, "author") and eql(name, "name"))
                Field.author
            else
                continue;
            if (field == .link and tag.href.len > 0) {
                if (tag.rel.len == 0 or eql(tag.rel, "alternate")) item.url = try link(a, here, try decoded(a, tag.href, false));
                continue;
            }
            capture = .{ .depth = depth, .field = field, .html = eql(tag.kind, "html") or (root != .atom and field == .summary) };
        },
        .close => |name| {
            if (depth == 0 or !mem.eql(u8, stack[depth - 1].name, name)) return error.InvalidFeed;
            if (capture) |field| if (depth == field.depth) {
                const here = stack[depth - 1].base;
                if (entry == 0) {
                    site.?.* = try link(a, here, field.data.items);
                } else {
                    try field.finish(a, &item, here);
                }
                capture = null;
            };
            if (entry == depth) {
                if (item.title.len == 0) item.title = item.summary;
                if (item.title.len != 0) try items.append(a, item);
                entry = 0;
            }
            depth -= 1;
        },
        .text, .cdata => |bytes| {
            if (depth == 0 and trim(bytes).len != 0) return error.InvalidFeed;
            if (capture) |*field| try field.append(a, if (token == .text) try decoded(a, bytes, false) else bytes);
        },
    };
    if (depth != 0 or root == null or (root == .rss and !seen_channel)) return error.InvalidFeed;
    return items.items;
}
