const std = @import("std");
const builtin = @import("builtin");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const discovery = @import("discovery.zig");
const api = @import("../platform/win32.zig");
const win = std.os.windows;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;

pub const Handler = struct {
    context: *anyopaque,
    handle: *const fn (*anyopaque, Allocator, Bytes) anyerror!Bytes,
};
const Dispatch = *const fn (*anyopaque, Allocator, usize, Bytes) anyerror!Bytes;
const Stop = std.atomic.Value(bool);
const poll_ms = 100;
pub const Published = struct { id: [32]u8, hwnd: usize, name: Bytes };

var registry_lock: usize = 0;
const Registration = struct {
    entries: []const Published,
    context: *anyopaque,
    unicode: Table,
    legacy: Table,
};
var registry: ?Registration = null;

/// Owned snapshot for the local socket router. Never include other basewares'
/// entries from the shared FMO; readers can outlive the Direct server thread.
pub fn published(arena: Allocator) ![]const Published {
    if (builtin.os.tag != .windows) return &.{};
    api.AcquireSRWLockExclusive(&registry_lock);
    defer api.ReleaseSRWLockExclusive(&registry_lock);
    const live = registry orelse return &.{};
    const entries = try arena.dupe(Published, live.entries);
    for (entries) |*entry| entry.name = try arena.dupe(u8, entry.name);
    return entries;
}

fn setRegistry(registration: ?Registration) !void {
    api.AcquireSRWLockExclusive(&registry_lock);
    defer api.ReleaseSRWLockExclusive(&registry_lock);
    if (registration != null and registry != null) return error.AlreadyServing;
    registry = registration;
}

/// Pin the message windows and both views until the refresh is committed.
pub fn republish(gpa: Allocator, context: *anyopaque) !void {
    if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
    api.AcquireSRWLockExclusive(&registry_lock);
    defer api.ReleaseSRWLockExclusive(&registry_lock);
    const live = registry orelse return error.NotPublished;
    if (live.context != context) return error.NotPublished;
    try lock(live.unicode.mutex);
    defer _ = api.ReleaseMutex(live.unicode.mutex);
    try lock(live.legacy.mutex);
    defer _ = api.ReleaseMutex(live.legacy.mutex);
    try refreshMappings(gpa, live.entries, live.unicode.view, live.legacy.view);
}

/// Keep the existing compact identity inside the supervisor. Ninix inserts
/// the UUID separators only when publishing this same instance on the wire.
pub fn instanceId(io: Io) [32]u8 {
    var random: [16]u8 = undefined;
    io.random(&random);
    random[6] = (random[6] & 0x0f) | 0x40;
    random[8] = (random[8] & 0x3f) | 0x80;
    return std.fmt.bytesToHex(random, .lower);
}

pub fn serve(io: Io, allocator: Allocator, names: []const Bytes, max_requests: ?usize, context: *anyopaque, handle: Dispatch) !void {
    return serveUntil(io, allocator, names, max_requests, context, handle, &.init(false));
}

/// All registrations belong to this call. The names-only API uses the
/// documented Kagari layout on Linux. The supervisor also has full metadata.
pub fn serveUntil(io: Io, gpa: Allocator, names: []const Bytes, limit: ?usize, context: *anyopaque, handle: Dispatch, stop: *const Stop) !void {
    if (builtin.os.tag != .windows and builtin.os.tag != .linux) return error.UnsupportedPlatform;
    if (names.len == 0) return error.InvalidGhostName;
    for (names) |name| try validateName(name);
    if (limit == 0 or stop.load(.acquire)) return;
    if (builtin.os.tag == .linux) {
        const ninix = @import("../transport/ninix.zig");
        var ghosts: [32]ninix.Ghost = undefined;
        if (names.len > ghosts.len) return error.TooManyGhosts;
        for (names, ghosts[0..names.len]) |name, *ghost| {
            ghost.* = .{ .id = @import("../transport/ninix_fmo.zig").uuid(instanceId(io)), .name = name, .fullname = name };
        }
        var remaining = limit;
        var publisher: ninix.Publisher = .{};
        return ninix.serveUntil(io, gpa, .kagari, ghosts[0..names.len], &remaining, context, handle, stop, &publisher);
    }

    var server = Server{ .io = io, .allocator = gpa, .context = context, .handle = handle, .remaining = limit, .stop = stop };
    const entries = try gpa.alloc(Published, names.len);
    defer gpa.free(entries);
    const endpoints = try gpa.alloc(Endpoint, names.len);
    defer gpa.free(endpoints);
    var opened: usize = 0;
    defer for (entries[0..opened]) |entry| {
        _ = api.DestroyWindow(entry.hwnd);
    };
    for (names, entries, endpoints, 0..) |name, *entry, *endpoint, i| {
        endpoint.* = .{ .ghost = .{ .server = &server, .index = i } };
        const hwnd = try api.createWindow(windowProc, endpoint);
        entry.* = .{ .id = undefined, .hwnd = hwnd, .name = name };
        _ = std.fmt.bufPrint(&entry.id, "yassp_{x:0>8}__{x:0>16}", .{ win.GetCurrentProcessId(), hwnd }) catch unreachable;
        opened += 1;
    }

    const presence = api.CreateMutexW(null, 0, wide("sakura")) orelse return error.MutexUnavailable;
    defer win.CloseHandle(presence);
    const unicode = try Table.publish(gpa, entries, .utf8);
    defer unicode.close(entries);
    const legacy = try Table.publish(gpa, entries, .ansi);
    defer legacy.close(entries);
    try setRegistry(.{ .entries = entries, .context = context, .unicode = unicode, .legacy = legacy });
    defer setRegistry(null) catch unreachable;

    try server.pump();
}

pub fn exchange(io: Io, arena: Allocator, target: Bytes, request: Bytes) !Bytes {
    if (builtin.os.tag == .linux) {
        try validateName(target);
        return @import("../transport/ninix.zig").exchange(io, arena, target, request);
    }
    if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
    if (request.len > max_payload) return error.PayloadTooLarge;
    const destination = try resolve(arena, target);
    var endpoint = Endpoint{ .client = .{ .arena = arena, .peer = destination } };
    const hwnd = try api.createWindow(windowProc, &endpoint);
    defer _ = api.DestroyWindow(hwnd);

    // An existing HWnd must refer to this exchange's temporary reply window.
    // Otherwise leave the request unchanged and use wParam.
    const packet = if (windowHeader(request)) |field| blk: {
        const offset = @intFromPtr(field.ptr) - @intFromPtr(request.ptr);
        break :blk try arena.printSentinel("{s}{d}{s}", .{ request[0..offset], hwnd, request[offset + field.len ..] }, 0);
    } else try arena.dupeSentinel(u8, request, 0);
    defer arena.free(packet);
    const started = api.GetTickCount64();
    try send(destination, hwnd, packet, false);

    // SendMessage dispatches nested synchronous replies itself. Some basewares
    // return first and send later, so pump sent messages up to the same deadline.
    while (endpoint.client.result == null) {
        const elapsed = api.GetTickCount64() - started;
        const remaining = remainingBudget(timeout_ms, elapsed) orelse return error.ResponseTimeout;
        switch (api.MsgWaitForMultipleObjectsEx(0, null, remaining, api.qs_sendmessage, api.mwmo_inputavailable)) {
            0 => {
                var message: api.Message = undefined;
                _ = api.PeekMessageW(&message, hwnd, 0, 0, 0);
            },
            api.wait_timeout => return error.ResponseTimeout,
            else => return error.MessagePumpFailed,
        }
    }
    return endpoint.client.result.?;
}

// Allow Ghost IPC to report a timeout before canceling its dispatch, then
// leave room for the synchronous WM_COPYDATA reply and transport overhead.
const ghost_request_s = @import("../timeouts.zig").ghost_request_s;
const dispatch_ms = (ghost_request_s + 3) * 1000;
const timeout_ms = (ghost_request_s + 6) * 1000;
const reply_ms = 2000;

fn remainingBudget(limit_ms: u32, elapsed_ms: u64) ?u32 {
    if (elapsed_ms >= limit_ms) return null;
    return @intCast(limit_ms - elapsed_ms);
}

const max_payload = 16 * 1024 * 1024;
const CopyData = extern struct {
    tag: usize = 9801,
    size: u32,
    data: ?[*]const u8,

    fn payload(self: CopyData) ?Bytes {
        if (self.tag != 9801 or self.size == 0 or self.size > max_payload + 1) return null;
        const raw = (self.data orelse return null)[0..self.size];
        const bytes = std.mem.cutSuffix(u8, raw, "\x00") orelse raw;
        if (bytes.len == 0 or bytes.len > max_payload) return null;
        return bytes;
    }
};

fn send(destination: usize, source: usize, bytes: [:0]const u8, response: bool) !void {
    if (bytes.len > max_payload) return error.PayloadTooLarge;
    if (api.IsWindow(destination) == 0) return error.InvalidWindow;
    const packet = CopyData{ .size = @intCast(bytes.len + 1), .data = bytes.ptr };
    // The requesting thread must allow reentrant WM_COPYDATA responses. The
    // server must not process a second ghost's request while sending its reply.
    const flags: u32 = if (response) api.smto_abortifhung | api.smto_block else 0;
    if (api.SendMessageTimeoutW(destination, api.wm_copydata, source, @bitCast(@intFromPtr(&packet)), flags, if (response) reply_ms else timeout_ms, null) == 0)
        return error.SendFailed;
}

const Endpoint = union(enum) {
    ghost: struct { server: *Server, index: usize },
    client: struct { arena: Allocator, peer: usize, result: ?Allocator.Error!Bytes = null },
};

// Only the router's Direct SAORI path can run while SHIORI owns the Ghost
// IPC mutex. Do not enqueue another SSTP request behind the blocked callback.
fn nestedReply(handle: Dispatch, context: *anyopaque, arena: Allocator, index: usize, request: Bytes) !Bytes {
    const line = request[0 .. std.mem.findAny(u8, request, "\r\n") orelse request.len];
    if (!std.mem.endsWith(u8, line, " SAORI/1.0")) return "SSTP/1.4 409 Conflict\r\n\r\n";
    return handle(context, arena, index, request);
}

const Server = struct {
    io: Io,
    allocator: Allocator,
    context: *anyopaque,
    handle: Dispatch,
    remaining: ?usize,
    stop: *const Stop = &.init(false),
    accepting: bool = false,
    dispatching: bool = false,

    fn pump(self: *Server) !void {
        self.accepting = true;
        defer self.accepting = false;
        while (self.accepting and !self.stop.load(.acquire)) {
            try self.io.checkCancel();
            switch (api.MsgWaitForMultipleObjectsEx(0, null, poll_ms, api.qs_allinput, api.mwmo_inputavailable)) {
                0 => {
                    var message: api.Message = undefined;
                    // Peek also dispatches synchronous sends, even if no
                    // posted message remains when it returns.
                    if (api.PeekMessageW(&message, 0, 0, 0, api.pm_remove) == 0) continue;
                    if (message.message == api.wm_quit) return;
                    _ = api.DispatchMessageW(&message);
                },
                api.wait_timeout => continue,
                else => return error.MessagePumpFailed,
            }
        }
    }

    fn run(self: *Server, arena: Allocator, index: usize, request: Bytes, done: *Io.Event) anyerror!Bytes {
        defer done.set(self.io);
        return self.handle(self.context, arena, index, request);
    }

    // Cancel and join off the window thread: a callback may synchronously
    // probe this HWND even while unwinding cancellation. Keep COPYDATA and
    // its arena borrowed until that callback has actually returned.
    fn supervise(self: *Server, arena: Allocator, index: usize, request: Bytes, joined: win.HANDLE) anyerror!Bytes {
        defer _ = api.SetEvent(joined);
        var done: Io.Event = .unset;
        var work = try self.io.concurrent(run, .{ self, arena, index, request, &done });
        errdefer _ = work.cancel(self.io) catch {};
        const started = api.GetTickCount64();
        while (!self.stop.load(.acquire)) {
            const remaining = remainingBudget(dispatch_ms, api.GetTickCount64() - started) orelse return error.Timeout;
            done.waitTimeout(self.io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(@min(poll_ms, remaining)) } }) catch |err| switch (err) {
                error.Timeout => continue,
                error.Canceled => return err,
            };
            return work.await(self.io);
        }
        return error.Canceled;
    }

    fn dispatch(self: *Server, arena: Allocator, index: usize, request: Bytes) !Bytes {
        const done = api.CreateEventW(null, 1, 0, null) orelse return error.EventUnavailable;
        defer win.CloseHandle(done);
        var work = try self.io.concurrent(supervise, .{ self, arena, index, request, done });
        errdefer _ = work.cancel(self.io) catch {};
        while (true) {
            switch (api.MsgWaitForMultipleObjectsEx(1, &.{done}, poll_ms, api.qs_sendmessage, api.mwmo_inputavailable)) {
                0 => return work.await(self.io),
                1 => {
                    // PeekMessage dispatches sent messages, including a
                    // SHIORI's SendMessage back to this very same HWND.
                    var message: api.Message = undefined;
                    _ = api.PeekMessageW(&message, 0, 0, 0, 0);
                },
                api.wait_timeout => continue,
                else => return error.MessagePumpFailed,
            }
        }
    }

    fn receive(self: *Server, index: usize, hwnd: usize, sender: usize, request: Bytes) isize {
        const nested = self.dispatching;
        if (!nested and (!self.accepting or self.stop.load(.acquire))) return 0;
        self.dispatching = true;
        // A nested exchange is part of its outer transaction. Only the outer
        // call owns its request slot and may terminate the message loop.
        defer if (!nested) {
            self.dispatching = false;
            if (self.remaining) |*n| n.* -= 1;
            if (self.remaining == 0) self.accepting = false;
        };
        var message = std.heap.ArenaAllocator.init(if (nested) std.heap.page_allocator else self.allocator);
        defer message.deinit();
        const a = message.allocator();
        const failed = "SSTP/1.4 500 Internal Server Error\r\n\r\n";
        const result = (if (nested) nestedReply(self.handle, self.context, a, index, request) else self.dispatch(a, index, request)) catch |err| switch (err) {
            error.Timeout => "SSTP/1.4 408 Request Timeout\r\n\r\n",
            error.Canceled => "SSTP/1.4 503 Service Unavailable\r\n\r\n",
            else => failed,
        };
        const destination = replyWindow(request, sender) catch return 1;
        if (destination == hwnd) return 1;
        const bytes = if (result.len > max_payload) failed else result;
        const reply = a.dupeSentinel(u8, bytes, 0) catch return 0;
        send(destination, hwnd, reply, true) catch return 0;
        return 1;
    }
};

fn windowProc(hwnd: usize, message: u32, wparam: usize, lparam: isize) callconv(.winapi) isize {
    if (message != api.wm_copydata and message != api.wm_close)
        return api.DefWindowProcW(hwnd, message, wparam, lparam);
    const state = api.getWindowLong(hwnd, 0);
    if (state == 0) return 0;
    const endpoint: *Endpoint = @ptrFromInt(state);
    if (message == api.wm_close) {
        if (endpoint.* == .ghost) endpoint.ghost.server.accepting = false;
        return 0;
    }
    if (lparam == 0) return 0;
    const packet: *align(1) const CopyData = @ptrFromInt(@as(usize, @bitCast(lparam)));
    const bytes = packet.payload() orelse return 0;
    const response = std.mem.startsWith(u8, bytes, "SSTP/") or std.mem.startsWith(u8, bytes, "SAORI/");
    switch (endpoint.*) {
        .client => |*client| {
            if (!response or client.result != null or (wparam != 0 and wparam != client.peer)) return 0;
            client.result = client.arena.dupe(u8, bytes);
            return 1;
        },
        .ghost => |ghost| {
            if (response) return 0;
            return ghost.server.receive(ghost.index, hwnd, wparam, bytes);
        },
    }
}

fn decimalWindow(bytes: Bytes) !usize {
    for (bytes) |c| if (!std.ascii.isDigit(c)) return error.InvalidWindow;
    const hwnd = std.fmt.parseUnsigned(usize, bytes, 10) catch return error.InvalidWindow;
    return checkedWindow(hwnd);
}

fn checkedWindow(hwnd: usize) !usize {
    // HWND_BROADCAST makes a per-window timeout unbounded in aggregate.
    if (hwnd == 0 or hwnd == 0xffff or hwnd == std.math.maxInt(usize)) return error.InvalidWindow;
    return hwnd;
}

fn windowHeader(request: Bytes) ?Bytes {
    var lines = std.mem.splitSequence(u8, request, "\r\n");
    _ = lines.next();
    while (lines.next()) |line| {
        if (line.len == 0) break;
        const field = std.mem.cutScalar(u8, line, ':') orelse continue;
        if (std.ascii.eqlIgnoreCase(field[0], "HWnd")) return std.mem.trim(u8, field[1], " \t");
    }
    return null;
}

fn replyWindow(request: Bytes, sender: usize) !usize {
    if (windowHeader(request)) |value| return decimalWindow(value);
    return checkedWindow(sender);
}

const Mapping = [discovery.fmo_size]u8;
const Encoding = enum {
    utf8,
    ansi,

    fn name(self: Encoding) [*:0]const u16 {
        return if (self == .utf8) wide("SakuraUnicode") else wide("Sakura");
    }

    fn mutexName(self: Encoding) [*:0]const u16 {
        return if (self == .utf8) wide("SakuraUnicodeFMO") else wide("SakuraFMO");
    }

    fn encode(self: Encoding, arena: Allocator, text: Bytes, lookup: bool) !Bytes {
        if (builtin.os.tag != .windows or self == .utf8 or api.GetACP() == 65001) return text;
        const utf16 = try std.unicode.utf8ToUtf16LeAlloc(arena, text);
        const units: i32 = @intCast(utf16.len);
        // CP_ACP is locale-specific, not necessarily CP932. A substituted '?'
        // is acceptable for legacy display, never for choosing a destination.
        const unicode = api.GetACP() == 54936;
        const flags: u32 = if (unicode) 0 else 0x400; // WC_NO_BEST_FIT_CHARS
        var replaced: i32 = 0;
        const check = if (unicode) null else &replaced;
        const size = api.WideCharToMultiByte(0, flags, utf16.ptr, units, null, 0, null, check);
        if (size == 0 or (lookup and replaced != 0)) return error.UnrepresentableName;
        const encoded = try arena.alloc(u8, @intCast(size));
        if (api.WideCharToMultiByte(0, flags, utf16.ptr, units, encoded.ptr, size, null, check) != size)
            return error.UnrepresentableName;
        return encoded;
    }
};

fn validateName(name: Bytes) !void {
    if (name.len == 0 or name.len > discovery.fmo_size or std.mem.findAny(u8, name, "\x00\x01\r\n") != null or !std.unicode.utf8ValidateSlice(name))
        return error.InvalidGhostName;
}

fn serialize(arena: Allocator, entries: []const Published, encoding: Encoding) !Bytes {
    var writer = Io.Writer.fixed(try arena.alloc(u8, discovery.fmo_size - 5));
    for (entries) |entry| {
        const name = try encoding.encode(arena, entry.name, false);
        writer.print("{s}.hwnd\x01{d}\r\n{s}.name\x01{s}\r\n", .{ entry.id, entry.hwnd, entry.id, name }) catch return error.MappingFull;
    }
    return writer.buffered();
}

fn bodyEnd(mapping: *const Mapping) !usize {
    if (std.mem.readInt(u32, mapping[0..4], .little) != mapping.len) return error.InvalidFmoSize;
    const end = std.mem.findScalarPos(u8, mapping, 4, 0) orelse return error.MissingFmoTerminator;
    if (end != 4 and !std.mem.endsWith(u8, mapping[4..end], "\r\n")) return error.InvalidFmoRecord;
    return end;
}

fn appendGroup(mapping: *Mapping, records: Bytes) !void {
    const end = try bodyEnd(mapping);
    if (records.len >= mapping.len - end) return error.MappingFull;
    @memcpy(mapping[end..][0..records.len], records);
    mapping[end + records.len] = 0;
}

fn removeEntries(mapping: *Mapping, entries: []const Published) !void {
    const end = try bodyEnd(mapping);
    var read: usize = 4;
    var write: usize = 4;
    lines: while (read < end) {
        const start = read;
        read = (std.mem.findScalarPos(u8, mapping[0..end], start, '\n') orelse unreachable) + 1;
        const line = mapping[start..read];
        if (line.len > 32 and line[32] == '.') {
            for (entries) |entry| {
                if (std.mem.eql(u8, line[0..32], &entry.id)) continue :lines;
            }
        }
        if (write != start) std.mem.copyForwards(u8, mapping[write..], line);
        write += line.len;
    }
    mapping[write] = 0;
}

// Prepare both encodings before writing either shared view. A full or
// malformed peer table must not cost us the last good registration.
fn refreshMappings(gpa: Allocator, entries: []const Published, unicode: *Mapping, legacy: *Mapping) !void {
    var scratch = std.heap.ArenaAllocator.init(gpa);
    defer scratch.deinit();
    const a = scratch.allocator();
    const views = [_]*Mapping{ unicode, legacy };
    var replacements: [2]Bytes = undefined;
    for (views, [_]Encoding{ .utf8, .ansi }, &replacements) |view, encoding, *replacement| {
        const copy = try a.create(Mapping);
        @memcpy(copy, view);
        try removeEntries(copy, entries);
        try appendGroup(copy, try serialize(a, entries, encoding));
        replacement.* = copy[4 .. try bodyEnd(copy) + 1];
    }
    for (views, replacements) |view, body| @memcpy(view[4..][0..body.len], body);
}

fn lock(mutex: win.HANDLE) !void {
    switch (api.WaitForSingleObject(mutex, 1000)) {
        0, api.wait_abandoned => {},
        api.wait_timeout => return error.MutexTimeout,
        else => return error.MutexUnavailable,
    }
}

const Table = struct {
    mutex: win.HANDLE,
    handle: win.HANDLE,
    view: *Mapping,

    fn publish(allocator: Allocator, entries: []const Published, encoding: Encoding) !Table {
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const records = try serialize(scratch.allocator(), entries, encoding);
        const mutex = api.CreateMutexW(null, 0, encoding.mutexName()) orelse return error.MutexUnavailable;
        errdefer win.CloseHandle(mutex);
        try lock(mutex);
        defer _ = api.ReleaseMutex(mutex);
        const handle = api.CreateFileMappingW(win.INVALID_HANDLE_VALUE, null, api.page_readwrite, 0, discovery.fmo_size, encoding.name()) orelse return error.MappingUnavailable;
        const created = win.GetLastError() != .ALREADY_EXISTS;
        errdefer win.CloseHandle(handle);
        const view: *Mapping = @ptrCast(api.MapViewOfFile(handle, api.file_map_write, 0, 0, discovery.fmo_size) orelse return error.MappingUnavailable);
        errdefer _ = api.UnmapViewOfFile(view);
        if (created) std.mem.writeInt(u32, view[0..4], view.len, .little);
        try appendGroup(view, records);
        return .{ .mutex = mutex, .handle = handle, .view = view };
    }

    fn close(self: Table, entries: []const Published) void {
        defer win.CloseHandle(self.mutex);
        defer win.CloseHandle(self.handle);
        defer _ = api.UnmapViewOfFile(self.view);
        lock(self.mutex) catch return;
        defer _ = api.ReleaseMutex(self.mutex);
        removeEntries(self.view, entries) catch return;
    }
};

fn snapshot(encoding: Encoding, output: *Mapping) !bool {
    // Older basewares may not have a mutex. Still copy exactly one bounded
    // view, then validate the private snapshot before trusting its records.
    const mutex = api.OpenMutexW(api.synchronize | api.mutex_modify_state, 0, encoding.mutexName());
    defer if (mutex) |handle| win.CloseHandle(handle);
    if (mutex) |handle| try lock(handle);
    defer if (mutex) |handle| {
        _ = api.ReleaseMutex(handle);
    };
    const handle = api.OpenFileMappingW(api.file_map_read, 0, encoding.name()) orelse return false;
    defer win.CloseHandle(handle);
    const view: *const Mapping = @ptrCast(api.MapViewOfFile(handle, api.file_map_read, 0, 0, output.len) orelse return error.MappingUnavailable);
    defer _ = api.UnmapViewOfFile(view);
    @memcpy(output, view);
    return true;
}

/// Only an endpoint advertised by a running baseware is eligible for
/// automated delivery. Explicit diagnostic sends may still name a raw HWND.
pub fn registeredWindow(allocator: Allocator, hwnd: usize) !bool {
    if (builtin.os.tag != .windows) return error.UnsupportedPlatform;
    if (hwnd == 0 or hwnd == 0xffff or api.IsWindow(hwnd) == 0) return false;
    var copy: Mapping = undefined;
    for ([_]Encoding{ .utf8, .ansi }) |encoding| {
        if (!try snapshot(encoding, &copy)) continue;
        const records = try discovery.parseFmo(allocator, &copy);
        defer allocator.free(records);
        for (records) |record| {
            if (!std.mem.eql(u8, record.key, "hwnd")) continue;
            if ((decimalWindow(record.value) catch continue) == hwnd) return true;
        }
    }
    return false;
}

const Match = struct { hwnd: usize, next: usize };

fn nextWindow(records: []const discovery.Record, target: Bytes, start: usize) ?Match {
    for (records[start..], start..) |name, index| {
        if (!std.mem.eql(u8, name.key, "name") and !std.mem.eql(u8, name.key, "fullname")) continue;
        if (!std.mem.eql(u8, name.value, target)) continue;
        for (records) |entry| {
            if (!std.mem.eql(u8, entry.key, "hwnd") or !std.mem.eql(u8, entry.id, name.id)) continue;
            return .{ .hwnd = decimalWindow(entry.value) catch continue, .next = index + 1 };
        }
    }
    return null;
}

fn resolve(allocator: Allocator, target: Bytes) !usize {
    for (target) |c| {
        if (!std.ascii.isDigit(c)) break;
    } else return decimalWindow(target);
    try validateName(target);
    var copy: Mapping = undefined;
    for ([_]Encoding{ .utf8, .ansi }) |encoding| {
        if (!try snapshot(encoding, &copy)) continue;
        var scratch = std.heap.ArenaAllocator.init(allocator);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const records = try discovery.parseFmo(arena, &copy);
        const name = encoding.encode(arena, target, true) catch |err| switch (err) {
            error.UnrepresentableName => continue,
            else => return err,
        };
        var start: usize = 0;
        while (nextWindow(records, name, start)) |match| {
            if (api.IsWindow(match.hwnd) != 0) return match.hwnd;
            start = match.next;
        }
    }
    return error.GhostNotFound;
}

test "Direct: an IPC timeout can still be dispatched and its synchronous reply delivered" {
    const ghost_ms = @import("../timeouts.zig").ghost_request_s * 1000;
    try std.testing.expect(remainingBudget(dispatch_ms, ghost_ms) != null);
    try std.testing.expect(remainingBudget(timeout_ms, dispatch_ms + reply_ms) != null);
    try std.testing.expect(remainingBudget(dispatch_ms, dispatch_ms) == null);
    try std.testing.expect(remainingBudget(timeout_ms, std.math.maxInt(u64)) == null);
}

test "Direct: an explicit reply window takes precedence, never a body field or broadcast" {
    const request = "NOTIFY SSTP/1.1\r\nhWnD:  456\r\n\r\nHWnd: 900\r\n";
    try std.testing.expectEqual(456, try replyWindow(request, 123));
    try std.testing.expectEqual(123, try replyWindow("GIVE SSTP/1.1\r\n\r\nHWnd: 900\r\n", 123));
    try std.testing.expectError(error.InvalidWindow, replyWindow("SEND SSTP/1.1\r\nHWnd: 65535\r\n\r\n", 123));
    try std.testing.expectError(error.InvalidWindow, replyWindow("SEND SSTP/1.1\r\nHWnd: 1_2\r\n\r\n", 123));
    try std.testing.expectError(error.InvalidWindow, replyWindow("SEND SSTP/1.1\r\n\r\n", 65535));
}

test "Direct: COPYDATA honors bounded cbData with or without its trailing terminator" {
    const wire = "SSTP/1.4 204 No Content\r\n\r\n";
    var packet = CopyData{ .tag = 9801, .size = wire.len, .data = wire.ptr };
    try std.testing.expectEqualStrings(wire, packet.payload().?);
    packet.size += 1;
    try std.testing.expectEqualStrings(wire, packet.payload().?);
    packet.size = 4;
    try std.testing.expectEqualStrings("SSTP", packet.payload().?);
    packet.tag = 12;
    try std.testing.expect(packet.payload() == null);
    packet.tag = 9801;
    packet.size = std.math.maxInt(u32);
    try std.testing.expect(packet.payload() == null);
}

test "Direct: coexistence keeps foreign records before and after multiple ghost registrations" {
    const before = "ssp_fmo_header_00004468_000f0dea.name\x01Emily\r\n";
    const after = "ssp_fmo_header_00004468_000f0dea.hwnd\x01986602\r\n";
    const ours = [_]Published{
        .{ .id = "00000000000000000000000000000001".*, .hwnd = 431, .name = "一" },
        .{ .id = "00000000000000000000000000000002".*, .hwnd = 432, .name = "二" },
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var mapping: Mapping = @splat(0);
    mapping[2] = 1;
    try appendGroup(&mapping, before);
    try appendGroup(&mapping, try serialize(a, &ours, .utf8));
    try appendGroup(&mapping, after);
    const records = try discovery.parseFmo(a, &mapping);
    try std.testing.expectEqual(432, nextWindow(records, "二", 0).?.hwnd);
    try std.testing.expectEqual(986602, nextWindow(records, "Emily", 0).?.hwnd);
    try removeEntries(&mapping, &ours);
    try std.testing.expectEqualStrings(before ++ after, std.mem.sliceTo(mapping[4..], 0));
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 1, 0 }, mapping[0..4]);
}

test "FMO refresh restores only owned Windows entries and leaves both tables intact on failure" {
    const peer = "ssp_fmo_header_00004468_000f0dea.name\x01Emily\r\n";
    const id = "yassp_01234567__0000000000001234";
    const ours = [_]Published{.{ .id = id.*, .hwnd = 4660, .name = "Live" }};
    const wanted = peer ++ id ++ ".hwnd\x014660\r\n" ++ id ++ ".name\x01Live\r\n";
    var unicode: Mapping = @splat(0);
    unicode[2] = 1;
    var legacy = unicode;
    try appendGroup(&unicode, id ++ ".name\x01old\r\n" ++ peer ++ id ++ ".hwnd\x011\r\n");
    try appendGroup(&legacy, peer);
    for (0..2) |_| try refreshMappings(std.testing.allocator, &ours, &unicode, &legacy);
    try std.testing.expectEqualStrings(wanted, std.mem.sliceTo(unicode[4..], 0));
    try std.testing.expectEqualStrings(wanted, std.mem.sliceTo(legacy[4..], 0));
    try removeEntries(&unicode, &ours);
    @memset(legacy[4..], 'x');
    legacy[legacy.len - 3 ..].* = .{ '\r', '\n', 0 };
    try std.testing.expectError(error.MappingFull, refreshMappings(std.testing.allocator, &ours, &unicode, &legacy));
    try std.testing.expectEqualStrings(peer, std.mem.sliceTo(unicode[4..], 0));
    try std.testing.expectEqual(legacy.len - 1, try bodyEnd(&legacy));
    legacy[2] = 0;
    try std.testing.expectError(error.InvalidFmoSize, refreshMappings(std.testing.allocator, &ours, &unicode, &legacy));
    try std.testing.expectEqualStrings(peer, std.mem.sliceTo(unicode[4..], 0));
}

test "Direct: overflow and malformed names cannot publish partial groups or inject another record" {
    var mapping: Mapping = @splat('a');
    mapping[0..4].* = .{ 0, 0, 1, 0 };
    mapping[mapping.len - 5 ..].* = .{ '\r', '\n', 0, 0, 0 };
    try std.testing.expectError(error.MappingFull, appendGroup(&mapping, "ssp_fmo_header_00004468_000f0dea.hwnd\x01986602\r\n"));
    try std.testing.expectEqualSlices(u8, &.{ '\r', '\n', 0, 0, 0 }, mapping[mapping.len - 5 ..]);
    try std.testing.expectError(error.InvalidGhostName, validateName("a\r\nb"));
    try std.testing.expectError(error.InvalidGhostName, validateName("a\x00b"));
}

test "Direct: platform boundary and preflight reject invalid targets without opening a window" {
    const HandlerFn = struct {
        fn run(_: *anyopaque, _: Allocator, _: usize, _: Bytes) anyerror!Bytes {
            return error.UnexpectedRequest;
        }
    };
    var context: u8 = 0;
    const windows = builtin.os.tag == .windows;
    const supported = windows or builtin.os.tag == .linux;
    try std.testing.expectError(if (supported) error.InvalidGhostName else error.UnsupportedPlatform, serve(std.testing.io, std.testing.allocator, &.{""}, null, &context, HandlerFn.run));
    if (builtin.os.tag == .linux) {
        try std.testing.expectError(error.InvalidGhostName, exchange(std.testing.io, std.testing.allocator, "", "SEND SSTP/1.0\r\n\r\n"));
    } else {
        try std.testing.expectError(if (windows) error.InvalidWindow else error.UnsupportedPlatform, exchange(std.testing.io, std.testing.allocator, "0", "SEND SSTP/1.0\r\n\r\n"));
    }
    try std.testing.expectEqual(0, (try published(std.testing.allocator)).len);
}

test "Direct: only SAORI probes bypass an occupied SHIORI dispatch slot" {
    const Probe = struct {
        fn handle(_: *anyopaque, arena: Allocator, index: usize, _: Bytes) !Bytes {
            return arena.print("SAORI/1.0 200 OK\r\nResult: {d}\r\n\r\n", .{index});
        }
    };
    var context: u8 = 0;
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("SAORI/1.0 200 OK\r\nResult: 7\r\n\r\n", try nestedReply(Probe.handle, &context, a, 7, "GET Version SAORI/1.0\r\nModule: internal_text\r\n\r\n"));
    const blocked = try nestedReply(Probe.handle, &context, a, 7, "SEND SSTP/1.4\r\nSender: GET Version SAORI/1.0\r\n\r\n");
    try std.testing.expect(std.mem.startsWith(u8, blocked, "SSTP/1.4 409 "));
}

test "Direct: stop wakes an idle message pump without publishing any windows" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const io = std.testing.io;
    const Session = struct {
        stop: std.atomic.Value(bool) = .init(false),
        done: Io.Event = .unset,

        fn handle(_: *anyopaque, _: Allocator, _: usize, _: Bytes) !Bytes {
            return error.UnexpectedRequest;
        }

        fn run(self: *@This()) !void {
            defer self.done.set(io);
            var server = Server{
                .io = io,
                .allocator = std.testing.allocator,
                .context = self,
                .handle = handle,
                .remaining = null,
                .stop = &self.stop,
            };
            try server.pump();
        }
    };
    var session: Session = .{};
    var server = try io.concurrent(Session.run, .{&session});
    defer server.cancel(io) catch {};
    try std.testing.expectError(error.Timeout, session.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromMilliseconds(30) } }));
    session.stop.store(true, .release);
    try session.done.waitTimeout(io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(1) } });
    try server.await(io);
}

test "Direct: stop joins a callback while continuing to pump its synchronous SAORI cleanup" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const Request = struct {
        target: Bytes = "",
        stop: std.atomic.Value(bool) = .init(false),
        cleaned: bool = false,
        const probe = "GET Version SAORI/1.0\r\nModule: internal_text\r\n\r\n";
        const result = "SAORI/1.0 200 OK\r\n\r\n";

        fn handle(raw: *anyopaque, arena: Allocator, _: usize, input: Bytes) !Bytes {
            const self: *@This() = @ptrCast(@alignCast(raw));
            if (std.mem.eql(u8, input, probe)) return result;
            self.stop.store(true, .release);
            var pending: Io.Event = .unset;
            pending.waitTimeout(std.testing.io, .{ .duration = .{ .clock = .awake, .raw = .fromSeconds(2) } }) catch |err| {
                if (err != error.Canceled) return err;
                const response = try exchange(std.testing.io, arena, self.target, probe);
                self.cleaned = std.mem.eql(u8, result, response);
                return err;
            };
            return error.UnexpectedSignal;
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var request: Request = .{};
    var server = Server{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .context = &request,
        .handle = Request.handle,
        .remaining = 1,
        .stop = &request.stop,
        .accepting = true,
    };
    var endpoint = Endpoint{ .ghost = .{ .server = &server, .index = 0 } };
    const hwnd = try api.createWindow(windowProc, &endpoint);
    defer _ = api.DestroyWindow(hwnd);
    request.target = try a.print("{d}", .{hwnd});
    const response = try exchange(std.testing.io, a, request.target, "NOTIFY SSTP/1.4\r\nEvent: OnStop\r\n\r\n");
    try std.testing.expect(std.mem.startsWith(u8, response, "SSTP/1.4 503 "));
    try std.testing.expect(request.cleaned);
    try std.testing.expect(!server.accepting);
}

test "Direct: a blocking callback can synchronously probe SAORI through its own HWND" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const Request = struct {
        target: Bytes = "",
        const probe = "GET Version SAORI/1.0\r\nCharset: UTF-8\r\nModule: internal_text\r\n\r\n";
        const rejection = "SAORI/1.0 400 Bad Request\r\nErrorDescription: unknown module\r\n\r\n";
        const reentry = "SEND SSTP/1.4\r\nSender: nested\r\n\r\n";

        fn handle(context: *anyopaque, arena: Allocator, _: usize, input: Bytes) !Bytes {
            const self: *const @This() = @ptrCast(@alignCast(context));
            if (std.mem.eql(u8, input, probe)) return rejection;
            if (std.mem.eql(u8, input, reentry)) return error.RecursiveShiori;
            const reply = try exchange(std.testing.io, arena, self.target, probe);
            if (!std.mem.eql(u8, reply, rejection)) return error.MissingProbeReply;
            const conflict = try exchange(std.testing.io, arena, self.target, reentry);
            if (!std.mem.startsWith(u8, conflict, "SSTP/1.4 409 ")) return error.RecursiveShiori;
            return "SSTP/1.4 204 No Content\r\n\r\n";
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var context = Request{};
    var server = Server{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .context = &context,
        .handle = Request.handle,
        .remaining = 2,
        .accepting = true,
    };
    var endpoint = Endpoint{ .ghost = .{ .server = &server, .index = 0 } };
    const hwnd = try api.createWindow(windowProc, &endpoint);
    defer _ = api.DestroyWindow(hwnd);
    context.target = try a.print("{d}", .{hwnd});
    const response = try exchange(std.testing.io, a, context.target, "NOTIFY SSTP/1.4\r\nEvent: OnProbe\r\n\r\n");
    try std.testing.expectEqualStrings("SSTP/1.4 204 No Content\r\n\r\n", response);
    try std.testing.expectEqual(1, server.remaining.?);
}

test "Direct: a real message-only window routes a nested reply to the exchange without touching shared discovery" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const Request = struct {
        fn handle(_: *anyopaque, arena: Allocator, index: usize, input: Bytes) !Bytes {
            if (!std.mem.endsWith(u8, input, "\r\n\r\nHWnd: 99\r\n")) return error.ChangedBody;
            return arena.print("SSTP/1.4 200 OK\r\nResult: {d}\r\n\r\n", .{index});
        }
    };
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var context: u8 = 0;
    var server = Server{
        .io = std.testing.io,
        .allocator = std.testing.allocator,
        .context = &context,
        .handle = Request.handle,
        .remaining = null,
        .accepting = true,
    };
    var endpoint = Endpoint{ .ghost = .{ .server = &server, .index = 3 } };
    const hwnd = try api.createWindow(windowProc, &endpoint);
    defer _ = api.DestroyWindow(hwnd);
    const target = try a.print("{d}", .{hwnd});
    for ([_]Bytes{ "", "HWnd: 0\r\n" }) |header| {
        const request = try a.print("GIVE SSTP/1.1\r\nCharset: UTF-8\r\n{s}\r\nHWnd: 99\r\n", .{header});
        const response = try exchange(std.testing.io, a, target, request);
        try std.testing.expectEqualStrings("SSTP/1.4 200 OK\r\nResult: 3\r\n\r\n", response);
    }
}
