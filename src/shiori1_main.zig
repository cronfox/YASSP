//! Optional i386 Windows SHIORI-EXE child. The host never loads a SHIORI/1.x DLL.
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;
const builtin = @import("builtin");
const abi = @import("shiori1/abi.zig");
const talk = @import("shiori1/communicate.zig");
const charset = @import("charset.zig");
const protocol = @import("protocol.zig");
const mem = std.mem;
const max_payload = @import("transport/common.zig").max_payload;

const Frame = struct {
    verb: enum { load, request, unload },
    body: Bytes,
};

fn readFrame(r: *Io.Reader, a: Allocator) !Frame {
    const digits = comptime std.fmt.count("{d}", .{max_payload});
    var buf: ["request:".len + digits]u8 = undefined;
    var n: usize = 0;
    while (true) : (n += 1) {
        const c = try r.takeByte();
        if (c == '\r') break;
        if (n == buf.len or c == '\n') return error.InvalidFrame;
        buf[n] = c;
    }
    if (try r.takeByte() != '\n') return error.InvalidFrame;
    const parts = mem.cutScalar(u8, buf[0..n], ':') orelse return error.InvalidFrame;
    const verb = std.meta.stringToEnum(@FieldType(Frame, "verb"), parts[0]) orelse return error.InvalidFrame;
    if (parts[1].len > digits or mem.findNone(u8, parts[1], "0123456789") != null) return error.InvalidFrame;
    const size = std.fmt.parseUnsigned(usize, parts[1], 10) catch return error.InvalidFrame;
    if (size == 0 or size > max_payload) return error.InvalidFrame;
    return .{ .verb = verb, .body = try r.readAllocAll(a, size) };
}

fn loadDirectory(frame: Frame) !Bytes {
    if (frame.verb != .load) return error.InvalidFrame;
    const dir = mem.cutSuffix(u8, frame.body, "\r\n\r\n") orelse return error.InvalidDirectory;
    if (dir.len == 0 or !Io.Dir.path.isAbsoluteWindows(dir) or
        !Io.Dir.path.PathType.windows.isSep(u8, dir[dir.len - 1]) or
        mem.findAny(u8, dir, "\r\n\x00") != null or !std.unicode.utf8ValidateSlice(dir))
        return error.InvalidDirectory;
    return dir;
}

fn parseAbi(bytes: Bytes) !abi.ResponseAbi {
    for (bytes) |c| if (!std.ascii.isAscii(c) or c == 0) return error.InvalidConfig;
    var lines = mem.tokenizeAny(u8, bytes, "\r\n");
    var selected: ?abi.ResponseAbi = null;
    while (lines.next()) |raw| {
        const line = mem.trim(u8, raw, " \t");
        if (line.len == 0 or line[0] == ';' or line[0] == '#') continue;
        const parts = mem.cutScalar(u8, line, '=') orelse return error.InvalidConfig;
        if (selected != null or !std.ascii.eqlIgnoreCase(mem.trimEnd(u8, parts[0], " \t"), "getresponse"))
            return error.InvalidConfig;
        selected = std.meta.stringToEnum(abi.ResponseAbi, mem.trimStart(u8, parts[1], " \t")) orelse
            return error.InvalidConfig;
    }
    return selected orelse .disabled;
}

fn load(io: Io, a: Allocator, frame: Frame) !abi.Engine {
    const dir = try loadDirectory(frame);
    // The launcher sets cwd to ghost/master. Never redirect the config or
    // the DLL search to a different directory named by a pipe message.
    const cwd = Io.Dir.cwd();
    const actual = try std.process.currentPathAlloc(io, a);
    if (!std.ascii.eqlIgnoreCase(mem.trimEnd(u8, actual, "/\\"), mem.trimEnd(u8, dir, "/\\")))
        return error.InvalidDirectory;
    const config = cwd.readFileAlloc(io, "shiori1.ini", a, .limited(4096)) catch |err| switch (err) {
        error.FileNotFound => "",
        else => return err,
    };
    const mode = try parseAbi(config);
    if ((try cwd.statFile(io, "shiori.dll", .{ .follow_symlinks = false })).kind != .file)
        return error.InvalidModulePath;
    const dll = try Io.Dir.path.join(a, &.{ actual, "shiori.dll" });
    return abi.Engine.open(a, dll, dll[0 .. dll.len - "shiori.dll".len], mode);
}

const Call = struct {
    op: abi.Operation,
    input: Bytes = "",
    fallback: bool = false,
};

const Route = union(enum) {
    ignore,
    version,
    deliver: Bytes,
    call: Call,
};

const operations = std.StaticStringMap(abi.Operation).initComptime(.{
    .{ "OnShiori1Random", .random },
    .{ "OnShiori1Target", .target },
    .{ "OnShiori1Dms", .dms },
    .{ "OnShiori1Word", .word },
    .{ "OnShiori1Match", .match },
    .{ "OnShiori1State", .state },
    .{ "OnShiori1Response", .response },
});

const deliver_id = "OnShiori1Deliver";

fn unique(msg: protocol.Message, name: Bytes) !?Bytes {
    var result: ?Bytes = null;
    for (msg.headers) |h| {
        if (!std.ascii.eqlIgnoreCase(h.name, name)) continue;
        if (result != null) return error.InvalidRequest;
        result = h.value;
    }
    return result;
}

fn route(a: Allocator, bytes: Bytes) !Route {
    if (!std.unicode.utf8ValidateSlice(bytes)) return error.InvalidRequest;
    const msg = try protocol.parse(a, bytes);
    if (msg.protocol != .shiori or !mem.eql(u8, msg.version, "3.0")) return error.InvalidRequest;
    const method = msg.method orelse return error.InvalidRequest;
    const encoding = try unique(msg, "Charset") orelse "UTF-8";
    if (!std.ascii.eqlIgnoreCase(encoding, "UTF-8") and !std.ascii.eqlIgnoreCase(encoding, "UTF8"))
        return error.InvalidRequest;
    const id = try unique(msg, "ID") orelse return .ignore;
    if (mem.eql(u8, method, "NOTIFY")) {
        if (!mem.eql(u8, id, deliver_id)) return .ignore;
        return .{ .deliver = try unique(msg, "Reference0") orelse return .ignore };
    }
    if (!mem.eql(u8, method, "GET")) return error.InvalidRequest;
    if (mem.eql(u8, id, "version")) return .version;
    if (mem.eql(u8, id, "OnBoot") or mem.eql(u8, id, "OnTalk") or mem.eql(u8, id, "OnMouseDoubleClick"))
        return .{ .call = .{ .op = .random } };
    if (mem.eql(u8, id, "OnCommunicate")) return .{ .call = .{
        .op = .response,
        .input = try unique(msg, "Reference1") orelse return .ignore,
        .fallback = true,
    } };
    const op = operations.get(id) orelse return .ignore;
    return .{ .call = .{ .op = op, .input = try unique(msg, "Reference0") orelse "" } };
}

const Job = struct {
    pool: std.heap.ArenaAllocator,
    item: talk.Delivery,
};

// A nonce authorizes exactly one already prepared packet, never a sender,
// script, or target supplied by the callback. Replacing a talk retires it.
const Pending = struct {
    token: [32]u8 = undefined,
    job: ?Job = null,

    fn clear(self: *Pending) void {
        if (self.job) |*job| job.pool.deinit();
        self.job = null;
    }

    fn take(self: *Pending, nonce: Bytes) ?Job {
        if (self.job == null or !mem.eql(u8, nonce, &self.token)) return null;
        const job = self.job;
        self.job = null;
        return job;
    }

    fn script(self: *Pending, io: Io, a: Allocator, raw: Bytes, age: ?u32) !Bytes {
        self.clear();
        var pool = std.heap.ArenaAllocator.init(std.heap.page_allocator);
        var keep = false;
        defer if (!keep) pool.deinit();
        const item = (talk.prepare(pool.allocator(), raw, age) catch |err| switch (err) {
            error.GenerationLimit => return (try talk.parse(raw)).?.script,
            else => return err,
        }) orelse return raw;
        if (item.packet.len > max_payload) return item.script;

        // Ignore escaped \\e and occurrences inside argument lists or literal
        // sections. The player stops at the first actual end command.
        var at = item.script.len;
        for (try @import("sakura.zig").parse(a, item.script)) |token| {
            if (token.kind == .command and (mem.eql(u8, token.name, "e") or mem.eql(u8, token.name, "z"))) {
                at = token.offset;
                break;
            }
        }
        var nonce: [16]u8 = undefined;
        io.random(&nonce);
        const token = std.fmt.bytesToHex(nonce, .lower);
        const value = try a.print("{s}\\![notify," ++ deliver_id ++ ",{s}]{s}", .{ item.script[0..at], &token, item.script[at..] });
        self.token = token;
        self.job = .{ .pool = pool, .item = .{ .script = "", .hwnd = item.hwnd, .packet = item.packet } };
        keep = true;
        return value;
    }
};

// SHIORI-EXE allows 5s per request and 2s to exit. Direct can wait 41s
// (even on this same ghost). After flushing the callback's 204, hand off
// to one process-owned thread with independent storage and no DLL access.
// A slow peer can retain at most one further, latest confirmed send.
const Outbox = struct {
    const win = @import("platform/win32.zig");
    var lock: usize = 0;
    var running = false;
    var next: ?Job = null;
    var sender: ?std.Thread = null;

    // Only the protocol thread owns the handle. Give a last notification a
    // chance to reach the peer even if the very next frame is unload.
    fn finish() void {
        const thread = sender orelse return;
        if (win.WaitForSingleObject(thread.getHandle(), 500) == 0) thread.join() else thread.detach();
    }

    fn submit(job: Job) void {
        win.AcquireSRWLockExclusive(&lock);
        defer win.ReleaseSRWLockExclusive(&lock);
        if (running) {
            if (next) |*old| old.pool.deinit();
            next = job;
            return;
        }
        if (sender) |previous| previous.detach();
        sender = null;
        sender = std.Thread.spawn(.{}, worker, .{job}) catch |err| {
            job.pool.deinit();
            std.log.warn("SHIORI/1 delivery thread: {t}", .{err});
            return;
        };
        running = true;
    }

    fn worker(first: Job) void {
        var threaded = Io.Threaded.init(std.heap.page_allocator, .{});
        defer threaded.deinit();
        var job = first;
        while (true) {
            talk.send(threaded.io(), job.pool.allocator(), job.item) catch |err|
                std.log.warn("SHIORI/1 delivery: {t}", .{err});
            job.pool.deinit();
            win.AcquireSRWLockExclusive(&lock);
            defer win.ReleaseSRWLockExclusive(&lock);
            job = next orelse {
                running = false;
                return;
            };
            next = null;
        }
    }
};

fn matchValue(a: Allocator, words: Bytes) !Bytes {
    // Preserve SOH between word and category. Each legacy row terminator
    // becomes the two literal SakuraScript bytes \n, not another header.
    if (mem.find(u8, words, "\r\n") == null) return words;
    return mem.replaceOwned(u8, a, words, "\r\n", "\\n");
}

fn invoke(io: Io, a: Allocator, engine: *abi.Engine, pending: *Pending, call: Call) !Bytes {
    const incoming = if (call.op == .response) try talk.parse(call.input) else null;
    const input = try charset.encode(a, call.input, "CP932");
    const raw = engine.call(a, call.op, input) catch |err| switch (err) {
        error.UnsupportedResponse => if (call.fallback) try engine.call(a, .target, input) else return "",
        else => return err,
    };
    const text = try charset.decode(a, raw, "CP932");
    return switch (call.op) {
        .random, .target, .response => pending.script(io, a, text, if (incoming) |footer| footer.age else null),
        .match => matchValue(a, text),
        .dms, .word, .state => text,
    };
}

fn reply(w: *Io.Writer, comptime verb: Bytes, body: Bytes) !void {
    try w.print(verb ++ ":{d}\r\n{s}", .{ body.len, body });
    try w.flush();
}

fn writeResponse(w: *Io.Writer, value: Bytes) !void {
    const head = "SHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: ";
    const end = "\r\n\r\n";
    if (value.len == 0 or value.len > max_payload - head.len - end.len or mem.findAny(u8, value, "\r\n\x00") != null)
        return reply(w, "request", "SHIORI/3.0 204 No Content\r\nCharset: UTF-8\r\n\r\n");
    try w.print("request:{d}\r\n" ++ head ++ "{s}" ++ end, .{ head.len + value.len + end.len, value });
    try w.flush();
}

fn request(io: Io, a: Allocator, w: *Io.Writer, engine: *abi.Engine, pending: *Pending, bytes: Bytes) !void {
    const action = route(a, bytes) catch return reply(w, "request", "SHIORI/3.0 400 Bad Request\r\nCharset: UTF-8\r\n\r\n");
    const value = switch (action) {
        .ignore => "",
        .version => engine.version(),
        .deliver => |nonce| {
            try writeResponse(w, "");
            if (pending.take(nonce)) |job| Outbox.submit(job);
            return;
        },
        .call => |call| invoke(io, a, engine, pending, call) catch |err| blk: {
            std.log.warn("SHIORI/1 {t}: {t}", .{ call.op, err });
            break :blk "";
        },
    };
    try writeResponse(w, value);
}

pub fn main(init: std.process.Init) !void {
    if (builtin.os.tag != .windows or builtin.cpu.arch != .x86)
        @compileError("SHIORI/1.x is only available on i386 Windows");
    const io = init.io;
    const output = try @import("wrapper.zig").protocolOutput(io);
    defer output.close(io);
    var read_buf: [4096]u8 = undefined;
    var write_buf: [4096]u8 = undefined;
    var input = Io.File.stdin().readerStreaming(io, &read_buf);
    var writer = output.writerStreaming(io, &write_buf);
    const w = &writer.interface;

    defer Outbox.finish();
    var engine: ?abi.Engine = null;
    defer if (engine) |*active| {
        _ = active.close();
    };
    var pending: Pending = .{};
    defer pending.clear();
    while (true) {
        var pool = std.heap.ArenaAllocator.init(init.gpa);
        defer pool.deinit();
        const a = pool.allocator();
        const frame = try readFrame(&input.interface, a);
        switch (frame.verb) {
            .load => {
                if (engine != null) return error.InvalidFrame;
                engine = load(io, a, frame) catch |err| {
                    std.log.warn("SHIORI/1 load: {t}", .{err});
                    return reply(w, "load", "0\r\n\r\n");
                };
                try reply(w, "load", "1\r\n\r\n");
            },
            .request => try request(io, a, w, &(engine orelse return error.InvalidFrame), &pending, frame.body),
            .unload => {
                if (engine == null or !mem.eql(u8, frame.body, "\r\n")) return error.InvalidFrame;
                const ok = engine.?.close();
                engine = null;
                return reply(w, "unload", if (ok) "1\r\n\r\n" else "0\r\n\r\n");
            },
        }
    }
}

test "SHIORI1 framing is byte counted, bounded and leaves the next frame intact" {
    var stream = Io.Reader.fixed("load:11\r\nC:\\雪\\\r\n\r\nunload:2\r\n\r\n");
    const dir = try readFrame(&stream, testing.allocator);
    defer testing.allocator.free(dir.body);
    try testing.expectEqualStrings("C:\\雪\\", try loadDirectory(dir));
    const last = try readFrame(&stream, testing.allocator);
    defer testing.allocator.free(last.body);
    try testing.expectEqual(.unload, last.verb);
    try testing.expectEqualStrings("\r\n", last.body);

    for ([_]Bytes{ "load:-2\r\n", "unload:2\n", "request:0\r\n", "load:1_2\r\n", "load:16777217\r\n", "request:000000009\r\n", "other:2\r\n" }) |header| {
        var bad = Io.Reader.fixed(header);
        try testing.expectError(error.InvalidFrame, readFrame(&bad, testing.allocator));
    }
    var short = Io.Reader.fixed("request:5\r\nabc");
    try testing.expectError(error.EndOfStream, readFrame(&short, testing.allocator));
    for ([_]Bytes{ "C:\\ghost\r\n\r\n", "C:\\a\r\nX:\\\r\n\r\n", "C:\\x\x00\\\r\n\r\n", "C:\\x\\\r\n", "relative\\\r\n\r\n" }) |body| {
        try testing.expectError(error.InvalidDirectory, loadDirectory(.{ .verb = .load, .body = body }));
    }
}

test "SHIORI1 refuses ambiguous or misspelled getresponse ABIs" {
    try testing.expectEqual(.disabled, try parseAbi("; getresponse=pointer\n"));
    try testing.expectEqual(.pointer, try parseAbi("getresponse = pointer\r\n"));
    try testing.expectEqual(.value, try parseAbi("getresponse=value\n"));
    for ([_]Bytes{ "getresponse=auto", "getresponse=pointer\ngetresponse=value", "getresponse=value\x00", "getresponse=\xff" }) |bad| {
        try testing.expectError(error.InvalidConfig, parseAbi(bad));
    }
}

test "SHIORI1 request selection preserves Reference1 and cannot replay a notification as a GET" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const sentence = "\\0雪\\e\x01COMMUNICATE SHIORI/1.1\x01Sender: 花\x01Age: 3\x01TargetHWnd: 1234\x01";
    const op = (try route(a, "GET SHIORI/3.0\r\nID: OnCommunicate\r\nReference0: 花\r\nReference1: " ++ sentence ++ "\r\n\r\n")).call;
    try testing.expectEqual(.response, op.op);
    try testing.expect(op.fallback);
    try testing.expectEqualStrings(sentence, op.input);
    const explicit = (try route(a, "GET SHIORI/3.0\r\nID: OnShiori1Response\r\nReference0: 雪\r\n\r\n")).call;
    try testing.expect(!explicit.fallback);
    try testing.expectEqualStrings("雪", explicit.input);
    for ([_]Bytes{ "NOTIFY SHIORI/3.0\r\nID: OnBoot\r\n\r\n", "GET SHIORI/3.0\r\nID: OnShiori1Deliver\r\nReference0: abc\r\n\r\n", "GET SHIORI/3.0\r\nID: OnSecondChange\r\n\r\n" }) |ignored| {
        try testing.expect((try route(a, ignored)) == .ignore);
    }
    for ([_]Bytes{ "GET SHIORI/3.0\r\nID: OnBoot\r\nid: OnTalk\r\n\r\n", "GET SHIORI/3.0\r\nID: OnTalk\r\nCharset: CP932\r\n\r\n", "NOTIFY SHIORI/3.0\r\nID: OnShiori1Deliver\r\nReference0: abc\r\nreference0: def\r\n\r\n" }) |bad| {
        try testing.expectError(error.InvalidRequest, route(a, bad));
    }
}

test "SHIORI1 match rows stay inside a single Value and empty or injected replies are silent" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const words = try matchValue(a, "雪\x01\\ms\r\n風\x01\\mp\r\n");
    var buf: [256]u8 = undefined;
    var out = Io.Writer.fixed(&buf);
    try writeResponse(&out, words);
    try testing.expectEqualStrings("request:64\r\nSHIORI/3.0 200 OK\r\nCharset: UTF-8\r\nValue: 雪\x01\\ms\\n風\x01\\mp\\n\r\n\r\n", out.buffered());
    for ([_]Bytes{ "", "hi\r\nValue: other", "\x00", "abc\r", "\n" }) |value| {
        out = Io.Writer.fixed(&buf);
        try writeResponse(&out, value);
        try testing.expectEqualStrings("request:45\r\nSHIORI/3.0 204 No Content\r\nCharset: UTF-8\r\n\r\n", out.buffered());
    }
}

test "SHIORI1 delivers only the newest owned packet once, after the last spoken token" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var pending: Pending = .{};
    defer pending.clear();
    const footer = "\x01COMMUNICATE SHIORI/1.1\x01Sender: 花\x01Age: 0\x01TargetHWnd: 1234\x01";
    const first = try pending.script(testing.io, a, "\\0old\\e" ++ footer, null);
    const start = "\\0old\\![notify,OnShiori1Deliver,".len;
    const prev = first[start..][0..32].*;
    const second = try pending.script(testing.io, a, "\\0new\\e" ++ footer, 3);
    try testing.expect(std.mem.startsWith(u8, second, "\\0new\\![notify,OnShiori1Deliver,"));
    try testing.expectEqualStrings("]\\e", second[start + 32 ..]);
    const token = second[start..][0..32].*;
    _ = pool.reset(.free_all);
    try testing.expect(pending.take(&prev) == null);
    try testing.expect(pending.take("1234") == null);
    var job = pending.take(&token).?;
    defer job.pool.deinit();
    try testing.expect(std.mem.find(u8, job.item.packet, "Sentence: \\0new\\e\x01COMMUNICATE SHIORI/1.1\x01Sender: 花\x01Age: 4\x01TargetHWnd: 1234\x01") != null);
    try testing.expect(pending.take(&token) == null);
}

test "SHIORI1 a new ordinary talk retires an interrupted callback and escaped ends are text" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var pending: Pending = .{};
    defer pending.clear();
    const text = "literal \\\\e now";
    const raw = text ++ "\x01COMMUNICATE SHIORI/1.1\x01Sender: A\x01Age: 0\x01TargetHWnd: 1234\x01";
    const prefix = text ++ "\\![notify,OnShiori1Deliver,";
    const talk_value = try pending.script(testing.io, a, raw, null);
    try testing.expect(mem.startsWith(u8, talk_value, prefix));
    const token = talk_value[prefix.len..][0..32];
    try testing.expectEqualStrings("other\\e", try pending.script(testing.io, a, "other\\e", null));
    try testing.expect(pending.take(token) == null);
    try testing.expectEqualStrings(text, try pending.script(testing.io, a, raw, 64));
}
