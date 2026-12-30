//! The two COM interfaces passed into Media Foundation. MF can hold a
//! reference and invoke them on a work queue, even when a read times out.
const std = @import("std");
const windows = std.os.windows;
const Guid = windows.GUID;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const not_implemented: i32 = @bitCast(@as(u32, 0x80004001));
const access_denied: i32 = @bitCast(@as(u32, 0x80030005));

pub const Object = extern struct {
    table: [*]const *const anyopaque,

    pub fn method(self: *Object, comptime index: usize, comptime T: type) *const T {
        return @ptrCast(@alignCast(self.table[index]));
    }

    pub fn release(self: *Object) void {
        _ = self.method(2, fn (*Object) callconv(.winapi) u32)(self);
    }

    pub fn attribute(self: *Object, comptime id: []const u8) !u32 {
        var result: u32 = undefined;
        if (self.method(7, fn (*Object, *const Guid, *u32) callconv(.winapi) i32)(self, &Guid.parse(id), &result) < 0)
            return error.CodecFailure;
        return result;
    }
};

fn Unknown(comptime T: type) type {
    return struct {
        fn owner(obj: *Object) *T {
            return @alignCast(@fieldParentPtr("iface", obj));
        }

        fn query(obj: *Object, id: *const Guid, out: *?*Object) callconv(.winapi) i32 {
            const unknown = Guid.parse("{00000000-0000-0000-c000-000000000046}");
            if (std.meta.eql(id.*, unknown) or T.supports(id.*)) {
                _ = retain(obj);
                out.* = obj;
                return 0;
            }
            out.* = null;
            return @bitCast(@as(u32, 0x80004002)); // E_NOINTERFACE
        }

        fn retain(obj: *Object) callconv(.winapi) u32 {
            return owner(obj).refs.fetchAdd(1, .monotonic) + 1;
        }

        fn release(obj: *Object) callconv(.winapi) u32 {
            const self = owner(obj);
            const refs = self.refs.fetchSub(1, .acq_rel) - 1;
            if (refs == 0) {
                self.deinit();
                self.allocator.destroy(self);
            }
            return refs;
        }
    };
}

extern "kernel32" fn DuplicateHandle(windows.HANDLE, windows.HANDLE, windows.HANDLE, *windows.HANDLE, u32, i32, u32) callconv(.winapi) i32;

/// A read-only IStream. Positional reads are confined to the approved file
/// and its original length. Never supply a path, even via STATSTG.pwcsName.
pub const Input = struct {
    iface: Object = .{ .table = &methods },
    refs: std.atomic.Value(u32) = .init(1),
    allocator: Allocator,
    io: Io,
    file: Io.File,
    size: u64,
    mutex: Io.Mutex = .init,
    pos: u64 = 0,

    const U = Unknown(Input);
    const methods = [_]*const anyopaque{
        &U.query, &U.retain, &U.release, &read, &write, &seek, &setSize,
        &copyTo,  &commit,   &revert,    &lock, &lock,  &stat, &clone,
    };

    pub fn open(io: Io, a: Allocator, file: Io.File, size: u64) !*Object {
        const self = try a.create(Input);
        errdefer a.destroy(self);
        self.* = .{ .io = io, .allocator = a, .file = file, .size = size };
        const process = windows.GetCurrentProcess();
        if (DuplicateHandle(process, file.handle, process, &self.file.handle, 0, 0, 2) == 0) // DUPLICATE_SAME_ACCESS
            return error.CodecFailure;
        return &self.iface;
    }

    fn deinit(self: *Input) void {
        self.file.close(self.io);
    }

    fn supports(id: Guid) bool {
        return std.meta.eql(id, Guid.parse("{0000000c-0000-0000-c000-000000000046}")) or
            std.meta.eql(id, Guid.parse("{0c733a30-2a1c-11ce-ade5-00aa0044773d}"));
    }

    fn read(obj: *Object, dest: [*]u8, bytes: u32, actual: ?*u32) callconv(.winapi) i32 {
        const self = U.owner(obj);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        if (actual) |n| n.* = 0;
        const len: usize = @intCast(@min(bytes, self.size -| self.pos));
        const n = self.file.readPositionalAll(self.io, dest[0..len], self.pos) catch
            return @bitCast(@as(u32, 0x8003001e)); // STG_E_READFAULT
        self.pos += n;
        if (actual) |result| result.* = @intCast(n);
        return if (n == bytes) 0 else 1; // S_FALSE on short read
    }

    fn seek(obj: *Object, delta: i64, origin: u32, out: ?*u64) callconv(.winapi) i32 {
        const self = U.owner(obj);
        self.mutex.lockUncancelable(self.io);
        defer self.mutex.unlock(self.io);
        const invalid: i32 = @bitCast(@as(u32, 0x80030001)); // STG_E_INVALIDFUNCTION
        const base: u64 = switch (origin) {
            0 => 0,
            1 => self.pos,
            2 => self.size,
            else => return invalid,
        };
        self.pos = std.math.cast(u64, @as(i128, base) + delta) orelse return invalid;
        if (out) |pos| pos.* = self.pos;
        return 0;
    }

    const Stat = extern struct {
        name: ?[*:0]u16,
        kind: u32,
        size: u64,
        times: [3]windows.FILETIME,
        mode: u32,
        locks: u32,
        class: Guid,
        state: u32,
        reserved: u32,
    };

    fn stat(obj: *Object, out: *Stat, _: u32) callconv(.winapi) i32 {
        out.* = std.mem.zeroes(Stat);
        out.kind = 2; // STGTY_STREAM, STGM_READ
        out.size = U.owner(obj).size;
        return 0;
    }

    fn write(_: *Object, _: ?*const anyopaque, _: u32, _: ?*u32) callconv(.winapi) i32 {
        return access_denied;
    }
    fn setSize(_: *Object, _: u64) callconv(.winapi) i32 {
        return access_denied;
    }
    fn copyTo(_: *Object, _: *Object, _: u64, _: ?*u64, _: ?*u64) callconv(.winapi) i32 {
        return not_implemented;
    }
    fn commit(_: *Object, _: u32) callconv(.winapi) i32 {
        return not_implemented;
    }
    fn revert(_: *Object) callconv(.winapi) i32 {
        return not_implemented;
    }
    fn lock(_: *Object, _: u64, _: u64, _: u32) callconv(.winapi) i32 {
        return not_implemented;
    }
    fn clone(_: *Object, out: *?*Object) callconv(.winapi) i32 {
        out.* = null;
        return not_implemented;
    }
};

/// IMFSourceReaderCallback. There is exactly one outstanding request. The
/// event publishes the result to the decoder thread, which takes the sample.
pub const Callback = struct {
    iface: Object = .{ .table = &methods },
    refs: std.atomic.Value(u32) = .init(1),
    allocator: Allocator,
    io: Io,
    ready: Io.Event = .unset,
    pending: bool = false,
    result: Result = .{},

    const U = Unknown(Callback);
    const methods = [_]*const anyopaque{ &U.query, &U.retain, &U.release, &onRead, &onFlush, &onEvent };
    const Result = struct {
        status: i32 = 0,
        flags: u32 = 0,
        timestamp: i64 = 0,
        sample: ?*Object = null,
    };

    fn supports(id: Guid) bool {
        return std.meta.eql(id, Guid.parse("{deec8d99-fa1d-4d82-84c2-2c8969944867}"));
    }

    fn deinit(self: *Callback) void {
        if (self.result.sample) |s| s.release();
    }

    fn onRead(obj: *Object, hr: i32, _: u32, flags: u32, timestamp: i64, sample: ?*Object) callconv(.winapi) i32 {
        const self = U.owner(obj);
        if (sample) |s| _ = s.method(1, fn (*Object) callconv(.winapi) u32)(s);
        self.result = .{ .status = hr, .flags = flags, .timestamp = timestamp, .sample = sample };
        self.ready.set(self.io);
        return 0;
    }

    fn onFlush(_: *Object, _: u32) callconv(.winapi) i32 {
        return 0;
    }
    fn onEvent(_: *Object, _: u32, _: *Object) callconv(.winapi) i32 {
        return 0;
    }

    pub fn next(self: *Callback, reader: *Object, index: u32, deadline: Io.Clock.Timestamp) !Result {
        if (!self.pending) {
            self.ready.reset();
            const request = reader.method(9, fn (*Object, u32, u32, ?*u32, ?*u32, ?*i64, ?*?*Object) callconv(.winapi) i32);
            if (request(reader, index, 0, null, null, null, null) < 0) return error.CodecFailure;
            self.pending = true;
        }
        self.ready.waitTimeout(self.io, .{ .deadline = deadline }) catch |err| switch (err) {
            error.Timeout => return error.CodecTimeout,
            error.Canceled => return err,
        };
        self.pending = false;
        const result = self.result;
        self.result.sample = null;
        return result;
    }
};

test "seekable IStream reads through the approved handle and reports short reads" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(io, .{ .sub_path = "input", .data = "abcdefghij" });
    const file = try tmp.dir.openFile(io, "input", .{});
    defer file.close(io);

    var input: Input = .{ .io = io, .file = file, .size = 8, .allocator = std.testing.allocator };
    const obj = &input.iface;
    var data: [4]u8 = undefined;
    var n: u32 = undefined;
    var pos: u64 = undefined;
    try std.testing.expectEqual(0, Input.seek(obj, -3, 2, &pos));
    try std.testing.expectEqual(5, pos);
    try std.testing.expect(Input.seek(obj, -6, 1, null) < 0);
    try std.testing.expectEqual(1, Input.read(obj, &data, data.len, &n));
    try std.testing.expectEqualStrings("fgh", data[0..n]);
    try std.testing.expectEqual(0, Input.seek(obj, 1, 0, null));
    try std.testing.expectEqual(0, Input.read(obj, &data, data.len, &n));
    try std.testing.expectEqualStrings("bcde", data[0..n]);
}
