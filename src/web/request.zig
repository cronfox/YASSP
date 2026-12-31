//! Validate the same command in the interpreter and the disposable worker.
//! The launch policy is supplied separately from the script's options.
const std = @import("std");
const mem = std.mem;
const Allocator = mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;
const charset = @import("../charset.zig");
const http = @import("../explorer/http.zig");
const Mode = @import("../permissions.zig").Mode;
const component = @import("../nar/types.zig").component;
const eql = std.ascii.eqlIgnoreCase;
const form_type = "application/x-www-form-urlencoded";
const boundary = "YASSP-form-7123b95ad857";

const methods = std.StaticStringMap(std.http.Method).initComptime(.{
    .{ "http-get", .GET },       .{ "http-post", .POST }, .{ "http-put", .PUT },
    .{ "http-delete", .DELETE }, .{ "http-head", .HEAD }, .{ "rss-get", .GET },
    .{ "rss-post", .POST },
});

pub fn handles(name: Bytes) bool {
    return methods.has(name);
}

pub const Request = struct {
    method: std.http.Method,
    rss: bool,
    url: Bytes,
    id: Bytes = "",
    sync: bool = true,
    timeout: u32 = 30,
    progress: bool = false,
    nodescript: bool = false,
    loopback_port: ?u16 = null,
    filename: ?Bytes = null,
    explicit_file: bool = false,
    encoding: Bytes = "UTF-8",
    body: []u8 = &.{},
    content_type: Bytes = form_type,
    headers: []const std.http.Header = &.{},

    pub fn limit(self: Request) usize {
        if (self.rss) return 2 << 20;
        return if (self.filename == null) 128 << 10 else 8 << 20;
    }

    // Only called for a validated target. Never persist paths, parameters or
    // credentials; nonstandard loopback ports identify different services.
    pub fn origin(self: Request, a: Allocator) !Bytes {
        const uri = try http.parse(self.url);
        const host = uri.host.?.percent_encoded;
        const key = if (self.loopback_port) |port|
            try a.print("{s}://{s}:{d}", .{ uri.scheme, host, port })
        else
            try a.print("{s}://{s}", .{ uri.scheme, host });
        for (key) |*c| c.* = std.ascii.toLower(c.*);
        return key;
    }

    pub fn describe(self: Request, a: Allocator, ghost: Bytes) !Bytes {
        var out: std.ArrayList(u8) = .empty;
        try out.print(a, "{t} {s}\nGhost: {f}\n", .{ self.method, self.url, std.zig.fmtString(ghost) });
        if (self.filename) |name| try out.print(a, "→ ghost/master/var/{f}\n", .{std.zig.fmtString(name)});
        if (self.rss) try out.appendSlice(a, "→ RSS/Atom\n");
        if (self.method == .POST or self.method == .PUT) try out.print(a, "Content-Type: {s}\n", .{self.content_type});
        for (self.headers) |h| try out.print(a, "{s}: {s}\n", .{ h.name, h.value });
        if (self.body.len != 0) try out.print(a, "\n{f}", .{std.zig.fmtString(self.body)});
        return out.items;
    }
};

fn printable(s: Bytes) bool {
    for (s) |c| if (c < 32 or c > 126) return false;
    return true;
}

fn oneOf(s: Bytes, list: []const Bytes) bool {
    for (list) |name| if (eql(name, s)) return true;
    return false;
}

fn safeName(s: Bytes) bool {
    return component(s) and s[0] != '.' and oneOf(std.fs.path.extension(s), &.{
        ".txt", ".csv", ".json", ".xml", ".rss", ".atom", ".html", ".htm", ".png", ".jpg", ".jpeg", ".gif", ".webp", ".dat", ".bin",
    });
}

pub fn sensitive(a: Allocator, value: Bytes) !bool {
    const raw = try (std.Uri.Component{ .percent_encoded = value }).toRawMaybeAlloc(a);
    var fields = mem.tokenizeAny(u8, raw, "&;?= \t\r\n'\":{},");
    while (fields.next()) |key| {
        if (oneOf(key, &.{ "password", "passwd", "access_token", "refresh_token", "api_key", "apikey", "token", "client_secret", "authorization", "cookie", "bearer", "x-api-key" })) return true;
    }
    return false;
}

// Desktop links retain the public-only policy, independent of Ghost HTTP.
pub fn target(a: Allocator, url: Bytes) !std.Uri {
    return (try commandTarget(a, url, .restricted)).uri;
}

const Destination = struct { uri: std.Uri, loopback_port: ?u16 = null };

pub fn commandTarget(a: Allocator, url: Bytes, policy: Mode) !Destination {
    const uri = try http.parse(url);
    const host = uri.host.?.percent_encoded;
    if (!printable(url) or uri.fragment != null) return error.InvalidUrl;
    if (uri.query) |query| if (try sensitive(a, query.percent_encoded)) return error.InvalidUrl;
    if (policy == .ssp and eql(uri.scheme, "http") and oneOf(host, &.{ "localhost", "127.0.0.1" })) {
        const port = uri.port orelse return error.InvalidUrl;
        // Uri.parse accepts Zig integer syntax; only admit explicit decimal ports.
        const digits = mem.sliceTo(url["http://".len + host.len + 1 ..], '/');
        for (mem.sliceTo(digits, '?')) |c| if (!std.ascii.isDigit(c)) return error.InvalidUrl;
        return .{ .uri = uri, .loopback_port = port };
    }
    if ((uri.port != null and uri.port.? != @as(u16, if (eql(uri.scheme, "https")) 443 else 80)) or
        mem.findScalar(u8, host, '.') == null or host[host.len - 1] == '.' or !std.ascii.isAlphabetic(host[host.len - 1])) return error.InvalidUrl;
    for ([_]Bytes{ ".localhost", ".local", ".internal", ".localdomain", ".lan", ".home.arpa", ".onion" }) |suffix| {
        if (std.ascii.endsWithIgnoreCase(host, suffix)) return error.InvalidUrl;
    }
    return .{ .uri = uri };
}

pub fn basic(args: []const Bytes) Request {
    var req: Request = .{
        .method = methods.get(args[0]).?,
        .rss = mem.startsWith(u8, args[0], "rss-"),
        .url = if (args.len > 1) args[1] else "",
    };
    // Keep the requested callback even for a rejected target or option.
    var options: @import("../sakura.zig").Options = .{ .remaining = args[@min(args.len, 2)..] };
    while (options.next()) |opt| {
        if (!eql(opt.name, "sync") and !eql(opt.name, "async")) continue;
        req.sync = eql(opt.name, "sync");
        const id = opt.value orelse "";
        if (id.len <= 256) {
            for (id) |c| {
                if (std.ascii.isControl(c)) break;
            } else req.id = id;
        }
    }
    return req;
}

fn encodeForm(a: Allocator, out: *std.ArrayList(u8), value: Bytes) !void {
    const hex = "0123456789ABCDEF";
    for (value, 0..) |c, i| {
        if (std.ascii.isAlphanumeric(c) or mem.findScalar(u8, "-._~=&+", c) != null or
            (c == '%' and i + 2 < value.len and std.ascii.isHex(value[i + 1]) and std.ascii.isHex(value[i + 2])))
        {
            try out.append(a, c);
        } else try out.appendSlice(a, &.{ '%', hex[c >> 4], hex[c & 15] });
    }
}

pub fn parse(a: Allocator, args: []const Bytes, policy: Mode) !Request {
    var req = basic(args);
    const destination = try commandTarget(a, req.url, policy);
    const uri = destination.uri;
    req.loopback_port = destination.loopback_port;
    var headers: std.ArrayList(std.http.Header) = .empty;
    var params: std.ArrayList(Bytes) = .empty;
    var encoding: Bytes = "UTF-8";
    var nofile = false;
    var all_pairs = true;
    var mode = false;
    for (args[2..], 0..) |arg, i| {
        const named = mem.startsWith(u8, arg, "--");
        const pair = if (named) mem.cutScalar(u8, arg[2..], '=') else null;
        const name = if (pair) |p| p[0] else if (named) arg[2..] else "param";
        const value = if (pair) |p| p[1] else if (named) "" else arg;
        if (eql(name, "param")) {
            if ((!named and i != 0) or (named and pair == null) or try sensitive(a, value)) return error.InvalidOption;
            all_pairs = all_pairs and mem.findScalar(u8, value, '=') != null;
            try params.append(a, value);
        } else if (eql(name, "sync") or eql(name, "async")) {
            if (mode or !mem.eql(u8, value, req.id)) return error.InvalidOption;
            mode = true;
        } else if (eql(name, "timeout")) {
            req.timeout = std.fmt.parseUnsigned(u32, value, 10) catch return error.InvalidOption;
            if (req.timeout == 0 or req.timeout > 300) return error.InvalidOption;
        } else if (eql(name, "progress-notify") and pair == null) {
            req.progress = true;
        } else if (eql(name, "nodescript") and pair == null) {
            req.nodescript = true;
        } else if (eql(name, "file")) {
            if (!safeName(value) or req.filename != null or nofile or req.rss or req.method == .HEAD) return error.InvalidOption;
            req.filename = value;
            req.explicit_file = true;
        } else if (eql(name, "nofile")) {
            if (req.filename != null) return error.InvalidOption;
            nofile = true;
            if (value.len != 0) req.encoding = value;
            charset.check("", req.encoding) catch return error.InvalidOption;
        } else if (eql(name, "param-charset")) {
            encoding = value;
            charset.check("", encoding) catch return error.InvalidOption;
        } else if (eql(name, "content-type")) {
            if ((req.method != .POST and req.method != .PUT) or !printable(value) or mem.findScalar(u8, value, '/') == null or
                (std.ascii.startsWithIgnoreCase(value, "multipart/") and !eql(value, "multipart/form-data"))) return error.InvalidOption;
            req.content_type = value;
        } else if (eql(name, "header")) {
            const parts = mem.cutScalar(u8, value, ':') orelse return error.InvalidOption;
            if (!printable(value) or !oneOf(parts[0], &.{ "Accept", "Accept-Language", "If-Modified-Since", "If-None-Match", "Cache-Control" }) or headers.items.len >= 8) return error.InvalidOption;
            try headers.append(a, .{ .name = parts[0], .value = mem.trim(u8, parts[1], " ") });
        } else return error.InvalidOption;
    }
    req.headers = headers.items;
    if (!req.rss and !nofile and req.method != .HEAD and req.filename == null) {
        const name = std.fs.path.basename(uri.path.percent_encoded);
        req.filename = if (safeName(name)) name else "index.html";
    }
    if (params.items.len == 0) return req;
    if (req.method != .GET and req.method != .POST and req.method != .PUT) return error.InvalidOption;
    const multipart = eql(req.content_type, "multipart/form-data");
    const form = eql(req.content_type, form_type) and all_pairs;
    var data: std.ArrayList(u8) = .empty;
    for (params.items, 0..) |param, i| {
        const bytes = try charset.encode(a, param, encoding);
        if (multipart) {
            const p = mem.cutScalar(u8, bytes, '=') orelse return error.InvalidOption;
            if (p[0].len == 0 or !printable(p[0]) or mem.findAny(u8, p[0], "\"\\") != null or mem.find(u8, bytes, boundary) != null) return error.InvalidOption;
            try data.print(a, "--" ++ boundary ++ "\r\nContent-Disposition: form-data; name=\"{s}\"\r\n\r\n{s}\r\n", .{ p[0], p[1] });
        } else {
            if (i != 0) try data.appendSlice(a, if (form) "&" else if (req.method == .GET) "%0D%0A" else "\r\n");
            if (form or req.method == .GET) try encodeForm(a, &data, bytes) else try data.appendSlice(a, bytes);
        }
        if (data.items.len > 128 << 10) return error.InvalidOption;
    }
    if (multipart) {
        try data.appendSlice(a, "--" ++ boundary ++ "--\r\n");
        req.content_type = "multipart/form-data; boundary=" ++ boundary;
    }
    if (req.method == .GET) {
        req.url = try mem.concat(a, u8, &.{ req.url, if (uri.query == null) "?" else "&", data.items });
        _ = try commandTarget(a, req.url, policy);
    } else req.body = data.items;
    return req;
}

test "web requests show exactly what will leave the Ghost and preserve parameter order" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const get = try parse(a, &.{ "http-get", "https://news.example/list?p=3", "--param=q=hello 日", "--param=x=2", "--sync=OnNews", "--nofile" }, .restricted);
    try testing.expectEqualStrings("https://news.example/list?p=3&q=hello%20%E6%97%A5&x=2", get.url);
    const post = try parse(a, &.{ "rss-post", "https://news.example/feed", "--param=q=red", "--param=q=blue", "--async=channel", "--header=Accept: application/xml" }, .restricted);
    try testing.expectEqualStrings("q=red&q=blue", post.body);
    const text = try post.describe(a, "Reader");
    for ([_]Bytes{ "POST https://news.example/feed", "Reader", "Accept: application/xml", "q=red&q=blue" }) |part| try testing.expect(mem.find(u8, text, part) != null);
    const put = try parse(a, &.{ "http-put", "https://news.example/post", "--content-type=text/plain", "--param=foo", "--param=bar" }, .restricted);
    try testing.expectEqualStrings("foo\r\nbar", put.body);
    const form = try parse(a, &.{ "http-post", "https://news.example/post", "--content-type=multipart/form-data", "--param=msg=hello" }, .restricted);
    try testing.expect(mem.find(u8, form.body, "name=\"msg\"\r\n\r\nhello\r\n") != null);
}

test "web SSP permits explicit localhost HTTP ports without relaxing option or URL validation" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const get = try parse(a, &.{ "http-get", "http://127.0.0.1:18080/test", "--param=q=hello world", "--nodescript", "--nofile" }, .ssp);
    try testing.expectEqualStrings("http://127.0.0.1:18080/test?q=hello%20world", get.url);
    try testing.expect(get.nodescript);
    const rss = try parse(a, &.{ "rss-get", "http://LOCALHOST:8080/feed" }, .ssp);
    try testing.expectEqual(@as(?u16, 8080), rss.loopback_port);
    try testing.expect(!rss.nodescript);
    for ([_]Bytes{ "http://localhost/", "http://localhost:0/", "http://localhost:8_080/", "http://localhost:+8080/", "http://127.0.0.2:8080/", "http://x.localhost:8080/", "http://news.example:8080/", "https://localhost:8080/", "http://user@localhost:8080/", "http://localhost:8080/#frag", "http://localhost:8080/?access_token=x" }) |url| {
        try testing.expectError(error.InvalidUrl, parse(a, &.{ "http-get", url }, .ssp));
    }
    for ([_]Bytes{ "--file=../other.txt", "--header=Authorization: no", "--param=password=x", "--nodescript=yes" }) |opt| {
        try testing.expectError(error.InvalidOption, parse(a, &.{ "http-post", "http://localhost:8080/", opt }, .ssp));
    }
}

test "web origin grants omit paths and queries but separate schemes, subdomains and loopback ports" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for ([_]Bytes{
        "HTTPS://News.Example:443/feed?topic=one", "https://news.example/other", "http://news.example/",
        "https://sub.news.example/",               "http://LOCALHOST:18080/",    "http://localhost:18081/",
    }, [_]Bytes{
        "https://news.example",     "https://news.example",   "http://news.example",
        "https://sub.news.example", "http://localhost:18080", "http://localhost:18081",
    }) |url, expected| {
        const req = try parse(a, &.{ "http-get", url }, .ssp);
        try testing.expectEqualStrings(expected, try req.origin(a));
    }
}

test "web restricted and desktop targets never admit localhost development URLs" {
    for ([_]Bytes{ "http://localhost:8080/", "http://127.0.0.1:8080/" }) |url| {
        try testing.expectError(error.InvalidUrl, parse(testing.allocator, &.{ "rss-get", url }, .restricted));
        try testing.expectError(error.InvalidUrl, target(testing.allocator, url));
    }
}

test "web permission rejects credential, upload, hidden service, header and path options before consent" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    for ([_]Bytes{ "--file=../outside", "--file=AUX", "--file=evil.dll", "--header=Host: other", "--header=Accept: x\r\nother: y", "--header=Authorization: no", "--cookie=x", "--param-input-file=local", "--authorization=x", "--log=log", "--header=Cookie: no", "--async=OnBad\nName", "--param=password=secret" }) |arg| {
        try testing.expectError(error.InvalidOption, parse(a, &.{ "http-post", "https://news.example/a", arg }, .restricted));
    }
    for ([_]Bytes{ "http://localhost/x", "http://127.0.0.1/", "https://service.local/", "https://secret@news.example/", "https://news.example:4433/", "file:///home", "https://a.example/path?access_token=secret" }) |url| {
        try testing.expectError(error.InvalidUrl, parse(a, &.{ "http-get", url }, .restricted));
    }
}
