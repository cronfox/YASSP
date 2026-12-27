//! Use the Shell's recycle-only operation, not DeleteItem/SHFileOperation:
//! preserving undo information is not a guarantee against permanent deletion.
const std = @import("std");
const Guid = std.os.windows.GUID;
const item_id = Guid.parse("{43826d1e-e718-42ee-bc55-a1e261c37bfe}");
const transfer_id = Guid.parse("{00adb003-bde9-45c6-8e29-d09f9353e108}");
const transfer_handler = Guid.parse("{d5e346a1-f753-4932-b403-4574800e2498}");
const recycle_bin = Guid.parse("{b7534046-3ecb-4c18-be4e-64cd4cb7d6ac}");

extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) i32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "shell32" fn SHCreateItemFromParsingName([*:0]const u16, ?*anyopaque, *const Guid, *?*Item) callconv(.winapi) i32;
extern "shell32" fn SHGetKnownFolderItem(*const Guid, u32, ?*anyopaque, *const Guid, *?*Item) callconv(.winapi) i32;

const Item = extern struct {
    v: *const extern struct {
        query_addref: [2]*const anyopaque,
        Release: *const fn (*Item) callconv(.winapi) u32,
        BindToHandler: *const fn (*Item, ?*anyopaque, *const Guid, *const Guid, *?*Transfer) callconv(.winapi) i32,
        GetParent: *const fn (*Item, *?*Item) callconv(.winapi) i32,
    },
};

const Transfer = extern struct {
    v: *const extern struct {
        query_addref: [2]*const anyopaque,
        Release: *const fn (*Transfer) callconv(.winapi) u32,
        // Advise, Unadvise, SetProperties, OpenItem, MoveItem.
        before_recycle: [5]*const anyopaque,
        RecycleItem: *const fn (*Transfer, *Item, *Item, u32, *?*Item) callconv(.winapi) i32,
    },
};

pub fn recycle(io: std.Io, a: std.mem.Allocator, path: []const u8, inode: u64) !void {
    const wide = try std.unicode.utf8ToUtf16LeAllocZ(a, path);
    if (CoInitializeEx(null, 2) < 0) return error.TrashUnavailable; // COINIT_APARTMENTTHREADED
    defer CoUninitialize();

    var source: ?*Item = null;
    if (SHCreateItemFromParsingName(wide, null, &item_id, &source) < 0) return error.TrashUnavailable;
    const item = source orelse return error.TrashUnavailable;
    defer _ = item.v.Release(item);

    var owner: ?*Item = null;
    if (item.v.GetParent(item, &owner) < 0) return error.TrashUnavailable;
    const parent = owner orelse return error.TrashUnavailable;
    defer _ = parent.v.Release(parent);

    var handler: ?*Transfer = null;
    if (parent.v.BindToHandler(parent, null, &transfer_handler, &transfer_id, &handler) < 0) return error.TrashUnavailable;
    const transfer = handler orelse return error.TrashUnavailable;
    defer _ = transfer.v.Release(transfer);

    var folder: ?*Item = null;
    if (SHGetKnownFolderItem(&recycle_bin, 0, null, &item_id, &folder) < 0) return error.TrashUnavailable;
    const bin = folder orelse return error.TrashUnavailable;
    defer _ = bin.v.Release(bin);

    // Shell items resolve a path, not a directory handle. Revalidate the
    // isolated sibling after binding, immediately before the Shell call.
    const actual = try std.Io.Dir.realPathFileAbsoluteAlloc(io, path, a);
    if (!std.os.windows.eqlIgnoreCaseWtf8(actual, path)) return error.UnsafePath;
    const st = try std.Io.Dir.cwd().statFile(io, path, .{ .follow_symlinks = false });
    if (st.kind != .directory or @as(u64, @bitCast(st.inode)) != inode) return error.StaleEntry;

    var recycled: ?*Item = null;
    if (transfer.v.RecycleItem(transfer, item, bin, 0, &recycled) < 0) return error.TrashFailed;
    // A nonnegative HRESULT can mean skip or pending, not a completed recycle.
    const result = recycled orelse return error.TrashFailed;
    _ = result.v.Release(result);
}
