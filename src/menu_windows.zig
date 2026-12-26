//! USER32 owns navigation, grabs and rendering. No command is dispatched
//! from the nested window procedure while the driver's snapshot is borrowed.
const std = @import("std");
const menu = @import("menu.zig");
const t = @import("live_types.zig");
const Allocator = std.mem.Allocator;
const Point = extern struct { x: i32, y: i32 };
const TimerProc = *const fn (usize, u32, usize, u32) callconv(.winapi) void;

extern "user32" fn ClientToScreen(usize, *Point) callconv(.winapi) i32;
extern "user32" fn SetForegroundWindow(usize) callconv(.winapi) i32;
extern "user32" fn GetSystemMetrics(i32) callconv(.winapi) i32;
extern "user32" fn CreatePopupMenu() callconv(.winapi) usize;
extern "user32" fn DestroyMenu(usize) callconv(.winapi) i32;
extern "user32" fn AppendMenuW(usize, u32, usize, ?[*:0]const u16) callconv(.winapi) i32;
extern "user32" fn TrackPopupMenuEx(usize, u32, i32, i32, usize, ?*const anyopaque) callconv(.winapi) u32;
extern "user32" fn EndMenu() callconv(.winapi) i32;
extern "user32" fn SetTimer(usize, usize, u32, TimerProc) callconv(.winapi) usize;
extern "user32" fn KillTimer(usize, usize) callconv(.winapi) i32;

// KillTimer doesn't remove already queued WM_TIMER messages. Never use a
// pointer to a stack-local context as a timer ID or dereference it later.
threadlocal var tracking: ?t.Driver = null;

fn checkStop(_: usize, _: u32, _: usize, _: u32) callconv(.winapi) void {
    const driver = tracking orelse return;
    if (driver.stopping()) _ = EndMenu();
}

pub fn choose(a: Allocator, hwnd: usize, model: menu.Popup, driver: t.Driver) !?t.Control {
    var rows: menu.Rows = undefined;
    const root = model.root(&rows);
    if (root.len == 0 or driver.stopping()) return null;
    var builder = Builder{ .a = a };
    defer builder.actions.deinit(a);
    defer builder.scratch.deinit(a);
    const popup = try builder.build(root, true);
    defer _ = DestroyMenu(popup);

    var point = Point{ .x = model.point.x, .y = model.point.y };
    if (ClientToScreen(hwnd, &point) == 0) return error.WindowPositionFailed;
    _ = SetForegroundWindow(hwnd);
    const timer = SetTimer(0, 0, 50, checkStop);
    if (timer == 0) return error.MenuTimerFailed;
    defer _ = KillTimer(0, timer);
    tracking = driver;
    defer tracking = null;
    var flags: u32 = 0x0100 | 0x0080 | 0x0002; // TPM_RETURNCMD | TPM_NONOTIFY | TPM_RIGHTBUTTON
    if (GetSystemMetrics(40) != 0) flags |= 0x0008; // SM_MENUDROPALIGNMENT, TPM_RIGHTALIGN
    const id = TrackPopupMenuEx(popup, flags, point.x, point.y, hwnd, null);
    if (id == 0 or driver.stopping()) return null;
    return builder.actions.items[id - 1];
}

const Builder = struct {
    a: Allocator,
    actions: std.ArrayList(t.Control) = .empty,
    scratch: std.ArrayList(u16) = .empty,

    fn build(self: *Builder, list: menu.List, root: bool) error{ OutOfMemory, MenuCreationFailed }!usize {
        const popup = CreatePopupMenu();
        if (popup == 0) return error.MenuCreationFailed;
        errdefer _ = DestroyMenu(popup);
        for (0..list.len) |i| {
            const row = list.at(i);
            if (row.divider and AppendMenuW(popup, 0x0800, 0, null) == 0) return error.MenuCreationFailed; // MF_SEPARATOR
            var flags: u32 = 0;
            if (!row.enabled) flags |= 0x0001; // MF_GRAYED
            if (row.checked) flags |= 0x0008; // MF_CHECKED
            const id = if (row.cascade) blk: {
                flags |= 0x0010; // MF_POPUP
                break :blk try self.build(list.children(row.action.kind), false);
            } else blk: {
                try self.actions.append(self.a, row.action);
                break :blk self.actions.items.len; // zero means cancelled
            };
            // A successful append transfers the submenu to its parent.
            errdefer if (row.cascade) {
                _ = DestroyMenu(id);
            };
            const label = try self.caption(row.label, row.hint(), root);
            if (AppendMenuW(popup, flags, id, label) == 0) return error.MenuCreationFailed;
        }
        return popup;
    }

    // USER32 copies the string. Reuse one conversion buffer for the whole
    // hierarchy; only root labels contain Windows mnemonic markers.
    fn caption(self: *Builder, label: []const u8, hint: []const u8, root: bool) ![*:0]const u16 {
        try self.scratch.ensureTotalCapacity(self.a, label.len * 2 + hint.len + 2);
        const buf = self.scratch.allocatedSlice();
        var n: usize = 0;
        var rest = label;
        while (true) {
            const end = if (root) rest.len else std.mem.findScalar(u8, rest, '&') orelse rest.len;
            n += std.unicode.utf8ToUtf16Le(buf[n..], rest[0..end]) catch return std.unicode.utf8ToUtf16LeStringLiteral("?");
            if (end == rest.len) break;
            buf[n..][0..2].* = .{ '&', '&' };
            n += 2;
            rest = rest[end + 1 ..];
        }
        // Prevent package text from introducing its own shortcut column.
        for (buf[0..n]) |*unit| if (unit.* < ' ') {
            unit.* = ' ';
        };
        if (hint.len != 0) {
            buf[n] = '\t';
            n += 1;
            n += std.unicode.utf8ToUtf16Le(buf[n..], hint) catch unreachable;
        }
        buf[n] = 0;
        return buf[0..n :0].ptr;
    }
};

test "USER32 escapes package ampersands without escaping language mnemonics or hint columns" {
    const wide = std.unicode.utf8ToUtf16LeStringLiteral;
    var builder = Builder{ .a = std.testing.allocator };
    defer builder.scratch.deinit(builder.a);
    try std.testing.expectEqualSlices(u16, wide("A_B && 設定(&N)\tCtrl+,"), std.mem.span(try builder.caption("A_B && 設定(&N)", "Ctrl+,", true)));
    try std.testing.expectEqualSlices(u16, wide("A_B &&&& 設定(&&N)"), std.mem.span(try builder.caption("A_B && 設定(&N)", "", false)));
}
