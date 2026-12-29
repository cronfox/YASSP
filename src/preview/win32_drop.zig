//! OLE IDropTarget for the native layered windows. The STA can be re-entered
//! during a COM call: retain owned data here and let the outer pump post it.
const std = @import("std");
const t = @import("../live_types.zig");
const drops = @import("../input/drop.zig");
const Allocator = std.mem.Allocator;
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Point = extern struct { x: i32, y: i32 };
const Guid = extern struct { a: u32, b: u16, c: u16, d: [8]u8 };
const unknown: Guid = .{ .a = 0, .b = 0, .c = 0, .d = .{ 0xc0, 0, 0, 0, 0, 0, 0, 0x46 } };
const drop_target: Guid = .{ .a = 0x122, .b = 0, .c = 0, .d = unknown.d };
const item_array: Guid = .{ .a = 0xb63ea76d, .b = 0x1f85, .c = 0x456f, .d = .{ 0xa1, 0x9c, 0x48, 0x15, 0x9e, 0xfa, 0x85, 0x8b } };

pub extern "ole32" fn OleInitialize(?*anyopaque) callconv(.winapi) i32;
pub extern "ole32" fn OleUninitialize() callconv(.winapi) void;
extern "ole32" fn RegisterDragDrop(usize, *Target) callconv(.winapi) i32;
extern "ole32" fn RevokeDragDrop(usize) callconv(.winapi) i32;
extern "ole32" fn ReleaseStgMedium(*Medium) callconv(.winapi) void;
extern "ole32" fn CoTaskMemFree(*anyopaque) callconv(.winapi) void;
extern "user32" fn RegisterClipboardFormatW([*:0]const u16) callconv(.winapi) u32;
extern "user32" fn ScreenToClient(usize, *Point) callconv(.winapi) i32;
extern "kernel32" fn GlobalSize(usize) callconv(.winapi) usize;
extern "kernel32" fn GlobalLock(usize) callconv(.winapi) ?[*]const u16;
extern "kernel32" fn GlobalUnlock(usize) callconv(.winapi) i32;
extern "shell32" fn DragQueryFileW(usize, u32, ?[*]u16, u32) callconv(.winapi) u32;
extern "shell32" fn SHCreateShellItemArrayFromDataObject(*Data, *const Guid, **Items) callconv(.winapi) i32;

// Only the prefixes through the last method we use. DVASPECT_CONTENT,
// TYMED_HGLOBAL; never request a stream, virtual file contents or a move.
const Format = extern struct { format: u16, device: ?*anyopaque = null, aspect: u32 = 1, index: i32 = -1, medium: u32 = 1 };
const Medium = extern struct { kind: u32, handle: usize, owner: ?*anyopaque };
const Data = extern struct {
    v: *const extern struct {
        unknown: [3]usize,
        get: *const fn (*Data, *const Format, *Medium) callconv(.winapi) i32,
        get_here: usize,
        query: *const fn (*Data, *const Format) callconv(.winapi) i32,
    },

    fn offers(self: *Data, id: u16) bool {
        return id != 0 and self.v.query(self, &.{ .format = id }) == 0;
    }
};
const Items = extern struct {
    v: *const extern struct {
        unused: [2]usize,
        release: *const fn (*Items) callconv(.winapi) u32,
        properties: [4]usize,
        count: *const fn (*Items, *u32) callconv(.winapi) i32,
        at: *const fn (*Items, u32, **Item) callconv(.winapi) i32,
    },
};
const Item = extern struct {
    v: *const extern struct {
        unused: [2]usize,
        release: *const fn (*Item) callconv(.winapi) u32,
        bind_and_parent: [2]usize,
        name: *const fn (*Item, u32, *[*:0]u16) callconv(.winapi) i32,
    },
};

pub fn appendPath(a: Allocator, paths: *std.ArrayList(u8), path: []const u16) !bool {
    if (path.len == 0 or path.len > drops.max_bytes) return false;
    for (path) |unit| if (unit == 0 or unit == 1 or unit == '\r' or unit == '\n') return false;
    const sep: usize = @intFromBool(paths.items.len != 0);
    try paths.ensureUnusedCapacity(a, sep + path.len * 3);
    const dest = paths.unusedCapacitySlice();
    const written = std.unicode.utf16LeToUtf8(dest[sep..], path) catch return false;
    if (paths.items.len + sep + written > drops.max_bytes) return false;
    if (sep != 0) dest[0] = 1;
    paths.items.len += sep + written;
    return true;
}

pub fn files(a: Allocator, handle: usize) !?[]u8 {
    const count = DragQueryFileW(handle, 0xffffffff, null, 0);
    if (count == 0 or count > drops.max_items) return null;
    var paths: std.ArrayList(u8) = .empty;
    defer paths.deinit(a);
    var path: std.ArrayList(u16) = .empty;
    defer path.deinit(a);
    for (0..count) |i| {
        const n = DragQueryFileW(handle, @intCast(i), null, 0);
        if (n == 0 or n > 32767) return null;
        try path.resize(a, n + 1);
        if (DragQueryFileW(handle, @intCast(i), path.items.ptr, n + 1) != n) return null;
        if (!try appendPath(a, &paths, path.items[0..n])) return null;
    }
    return try paths.toOwnedSlice(a);
}

pub fn textFromBlock(a: Allocator, block: []const u16) !?[]u8 {
    const n = std.mem.findScalar(u16, block, 0) orelse return null;
    if (n == 0 or n > drops.max_bytes) return null;
    const text = std.unicode.utf16LeToUtf8Alloc(a, block[0..n]) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return null,
    };
    if (text.len > drops.max_bytes) {
        a.free(text);
        return null;
    }
    return text;
}

test "native drop separates mixed Shell filesystem paths from paired object names and IDs" {
    const a = std.testing.allocator;
    var items: ShellSelection = .{};
    defer items.deinit(a);
    try std.testing.expect(try items.add(a, .{ .path = wide("C:\\桜.txt") }));
    try std.testing.expect(try items.add(a, .{ .object = .{ .name = wide("PC"), .id = wide("::{a}") } }));
    try std.testing.expect(try items.add(a, .{ .path = wide("C:\\pack.nar") }));
    try std.testing.expect(try items.add(a, .{ .object = .{ .name = wide("ごみ箱"), .id = wide("::{b}") } }));
    const input = try items.finish(a);
    defer a.free(input.text);
    defer a.free(input.key);
    defer a.free(input.drop_paths);
    try std.testing.expectEqual(.objects, input.drop_kind);
    try std.testing.expectEqualStrings("C:\\桜.txt\x01C:\\pack.nar", input.drop_paths);
    try std.testing.expectEqualStrings("PC\x01ごみ箱", input.text);
    try std.testing.expectEqualStrings("::{a}\x01::{b}", input.key);
}

const ShellSelection = struct {
    paths: std.ArrayList(u8) = .empty,
    names: std.ArrayList(u8) = .empty,
    ids: std.ArrayList(u8) = .empty,

    const Entry = union(enum) {
        path: []const u16,
        object: struct { name: []const u16, id: []const u16 },
    };

    fn add(self: *ShellSelection, a: Allocator, item: Entry) !bool {
        switch (item) {
            .path => |path| if (!try appendPath(a, &self.paths, path)) return false,
            .object => |obj| {
                if (!try appendPath(a, &self.names, obj.name) or !try appendPath(a, &self.ids, obj.id)) return false;
            },
        }
        return self.paths.items.len + self.names.items.len + self.ids.items.len <= drops.max_bytes;
    }

    fn finish(self: *ShellSelection, a: Allocator) !t.Input {
        const paths = try self.paths.toOwnedSlice(a);
        errdefer a.free(paths);
        if (self.names.items.len == 0) return .{ .kind = .drop, .text = paths };
        const text = try self.names.toOwnedSlice(a);
        errdefer a.free(text);
        return .{ .kind = .drop, .drop_kind = .objects, .text = text, .key = try self.ids.toOwnedSlice(a), .drop_paths = paths };
    }

    fn deinit(self: *ShellSelection, a: Allocator) void {
        self.paths.deinit(a);
        self.names.deinit(a);
        self.ids.deinit(a);
    }
};

fn objects(a: Allocator, data: *Data) !?t.Input {
    var array: *Items = undefined;
    if (SHCreateShellItemArrayFromDataObject(data, &item_array, &array) < 0) return null;
    defer _ = array.v.release(array);
    var count: u32 = 0;
    if (array.v.count(array, &count) < 0 or count == 0 or count > drops.max_items) return null;
    var selection: ShellSelection = .{};
    defer selection.deinit(a);
    for (0..count) |i| {
        var item: *Item = undefined;
        if (array.v.at(array, @intCast(i), &item) < 0) return null;
        defer _ = item.v.release(item);
        var path: [*:0]u16 = undefined;
        if (item.v.name(item, 0x80058000, &path) >= 0) { // SIGDN_FILESYSPATH
            defer CoTaskMemFree(path);
            if (!try selection.add(a, .{ .path = std.mem.span(path) })) return null;
            continue;
        }
        var id: [*:0]u16 = undefined;
        if (item.v.name(item, 0x80028000, &id) < 0) return null; // SIGDN_DESKTOPABSOLUTEPARSING
        defer CoTaskMemFree(id);
        var name: [*:0]u16 = undefined;
        if (item.v.name(item, 0, &name) < 0) return null; // SIGDN_NORMALDISPLAY
        defer CoTaskMemFree(name);
        if (!try selection.add(a, .{ .object = .{ .id = std.mem.span(id), .name = std.mem.span(name) } })) return null;
    }
    return try selection.finish(a);
}

fn read(a: Allocator, data: *Data) !?t.Input {
    const hdrop = 15;
    const unicode = 13;
    const url: u16 = @intCast(RegisterClipboardFormatW(wide("UniformResourceLocatorW")));
    const format: u16 = if (data.offers(hdrop)) hdrop else if (data.offers(url)) url else if (data.offers(@intCast(RegisterClipboardFormatW(wide("Shell IDList Array")))))
        return objects(a, data)
    else if (data.offers(unicode)) unicode else return null;
    var medium: Medium = undefined;
    if (data.v.get(data, &.{ .format = format }, &medium) < 0) return null;
    defer ReleaseStgMedium(&medium);
    if (medium.kind != 1 or medium.handle == 0) return null;
    const bytes = GlobalSize(medium.handle);
    if (bytes < 2 or bytes > 2 * drops.max_bytes + 64) return null;
    if (format == hdrop) return .{ .kind = .drop, .text = try files(a, medium.handle) orelse return null };
    const units = GlobalLock(medium.handle) orelse return null;
    defer _ = GlobalUnlock(medium.handle);
    return .{ .kind = .drop, .drop_kind = .text, .text = try textFromBlock(a, units[0 .. bytes / 2]) orelse return null };
}

const VTable = extern struct {
    query: *const fn (*Target, *const Guid, *?*Target) callconv(.winapi) i32 = Target.query,
    retain: *const fn (*Target) callconv(.winapi) u32 = Target.retain,
    release: *const fn (*Target) callconv(.winapi) u32 = Target.release,
    enter: *const fn (*Target, *Data, u32, Point, *u32) callconv(.winapi) i32 = Target.enter,
    over: *const fn (*Target, u32, Point, *u32) callconv(.winapi) i32 = Target.over,
    leave: *const fn (*Target) callconv(.winapi) i32 = Target.leave,
    drop: *const fn (*Target, *Data, u32, Point, *u32) callconv(.winapi) i32 = Target.drop,
};

// The COM interface must be first, even if Zig reorders the state fields.
pub const Target = extern struct {
    v: *const VTable = &.{},
    state: *State,

    const State = struct {
        target: Target,
        a: Allocator,
        hwnd: usize,
        refs: u32 = 1,
        enabled: bool = true,
        accepted: bool = false,
        gesture_id: u64 = 0,
        pending: [2]?t.Input = .{ null, null },
    };

    pub fn register(a: Allocator, hwnd: usize) !?*Target {
        const state = try a.create(State);
        state.* = .{ .target = .{ .state = state }, .a = a, .hwnd = hwnd };
        if (RegisterDragDrop(hwnd, &state.target) < 0) {
            _ = release(&state.target);
            return null;
        }
        return &state.target;
    }

    pub fn unregister(self: *Target) void {
        self.enable(false);
        _ = RevokeDragDrop(self.state.hwnd);
        _ = release(self);
    }

    pub fn enable(self: *Target, enabled: bool) void {
        self.state.enabled = enabled;
    }

    fn query(self: *Target, id: *const Guid, out: *?*Target) callconv(.winapi) i32 {
        if (!std.meta.eql(id.*, unknown) and !std.meta.eql(id.*, drop_target)) {
            out.* = null;
            return -2147467262; // E_NOINTERFACE
        }
        out.* = self;
        _ = retain(self);
        return 0;
    }

    fn retain(self: *Target) callconv(.winapi) u32 {
        self.state.refs += 1;
        return self.state.refs;
    }

    fn release(self: *Target) callconv(.winapi) u32 {
        const state = self.state;
        state.refs -= 1;
        if (state.refs != 0) return state.refs;
        while (self.next()) |input| self.free(input);
        state.a.destroy(state);
        return 0;
    }

    pub fn next(self: *Target) ?t.Input {
        const pending = &self.state.pending;
        const input = pending[0] orelse return null;
        pending.* = .{ pending[1], null };
        return input;
    }

    pub fn free(self: *Target, input: t.Input) void {
        self.state.a.free(input.text);
        self.state.a.free(input.key);
        self.state.a.free(input.drop_paths);
    }

    fn receive(self: *Target, data: *Data, point: Point, entering: bool) bool {
        const state = self.state;
        if (!state.enabled or state.pending[1] != null) return false;
        var input = (read(state.a, data) catch return false) orelse return false;
        if (!state.enabled or state.pending[1] != null) {
            self.free(input);
            return false;
        }
        var local = point;
        if (ScreenToClient(state.hwnd, &local) != 0) input.point = .{ .x = local.x, .y = local.y };
        input.drop_enter = entering;
        input.drop_id = state.gesture_id;
        state.pending[@intFromBool(state.pending[0] != null)] = input;
        return true;
    }

    fn enter(self: *Target, data: *Data, _: u32, point: Point, effect: *u32) callconv(.winapi) i32 {
        self.state.gesture_id = drops.newGesture();
        self.state.accepted = effect.* & 1 != 0 and self.receive(data, point, true);
        effect.* = @intFromBool(self.state.accepted);
        return 0;
    }

    fn over(self: *Target, _: u32, _: Point, effect: *u32) callconv(.winapi) i32 {
        effect.* &= @intFromBool(self.state.enabled and self.state.accepted);
        return 0;
    }

    fn leave(self: *Target) callconv(.winapi) i32 {
        self.state.accepted = false;
        return 0;
    }

    fn drop(self: *Target, data: *Data, _: u32, point: Point, effect: *u32) callconv(.winapi) i32 {
        effect.* = @intFromBool(effect.* & 1 != 0 and self.state.accepted and self.receive(data, point, false));
        return leave(self);
    }
};
