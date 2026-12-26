//! Only the shell's modal Show runs on a private STA. The owner keeps its
//! message pump and consumes the result on its normal supervisor/desktop tick.
const std = @import("std");
const win = std.os.windows;
const user = @import("direct_win32.zig");
const lang = @import("i18n.zig");
const wide = std.unicode.utf8ToUtf16LeStringLiteral;
const Kind = enum { language, archive };
const Result = error{ FileDialogFailed, InvalidUtf8, OutOfMemory }!?[*:0]u16;

pub const Chooser = struct {
    pending: ?*Job = null,

    pub fn active(self: *const Chooser) bool {
        return self.pending != null;
    }

    pub fn show(self: *Chooser, hwnd: usize, kind: Kind) !void {
        if (self.active()) return;
        // Neither the movable owner nor its per-tick arena is worker storage.
        const job = try std.heap.c_allocator.create(Job);
        errdefer std.heap.c_allocator.destroy(job);
        job.* = .{ .owner = hwnd, .restore_owner = EnableWindow(hwnd, 0) == 0 };
        errdefer if (job.restore_owner) {
            _ = EnableWindow(hwnd, 1);
        };
        job.thread = try std.Thread.spawn(.{}, Job.run, .{ job, kind });
        self.pending = job;
    }

    pub fn take(self: *Chooser, a: std.mem.Allocator) !?[]const u16 {
        const job = self.pending orelse return null;
        if (user.WaitForSingleObject(job.thread.getHandle(), 0) == user.wait_timeout) return null;
        const path = try self.finish(job) orelse return null;
        defer CoTaskMemFree(path);
        return try a.dupe(u16, std.mem.span(path));
    }

    pub fn deinit(self: *Chooser) void {
        const job = self.pending orelse return;
        job.cancel.store(true, .release);
        const handle = job.thread.getHandle();
        // Show may still be creating the window, or a validation prompt may
        // currently disable it. Close the enabled dialog in each modal layer.
        // Drain only synchronous sends: USER32 can be waiting on the owner.
        const thread_id = GetThreadId(handle);
        while (user.WaitForSingleObject(handle, 0) == user.wait_timeout) {
            _ = EnumThreadWindows(thread_id, closeDialog, job.owner);
            if (user.MsgWaitForMultipleObjectsEx(1, &.{handle}, 20, user.qs_sendmessage, user.mwmo_inputavailable) == 1) {
                var msg: user.Message = undefined;
                _ = user.PeekMessageW(&msg, 0, 0, 0, 0);
            }
        }
        if (self.finish(job) catch null) |path| CoTaskMemFree(path);
    }

    fn finish(self: *Chooser, job: *Job) Result {
        job.thread.join();
        self.pending = null;
        defer std.heap.c_allocator.destroy(job);
        if (job.restore_owner) {
            _ = EnableWindow(job.owner, 1);
            if (!job.cancel.load(.acquire)) _ = SetForegroundWindow(job.owner);
        }
        return job.result;
    }

    fn closeDialog(hwnd: usize, owner: usize) callconv(.winapi) i32 {
        if (GetAncestor(hwnd, 3) == owner and IsWindowEnabled(hwnd) != 0) { // GA_ROOTOWNER
            _ = PostMessageW(hwnd, 0x001f, 0, 0); // WM_CANCELMODE (e.g. a context menu)
            _ = PostMessageW(hwnd, user.wm_close, 0, 0);
        }
        return 1;
    }
};

const Job = struct {
    thread: std.Thread = undefined,
    owner: usize,
    restore_owner: bool,
    cancel: std.atomic.Value(bool) = .init(false),
    result: Result = undefined,

    fn run(self: *Job, kind: Kind) void {
        self.result = self.pick(kind);
    }

    fn pick(self: *Job, kind: Kind) Result {
        if (self.cancel.load(.acquire)) return null;
        if (CoInitializeEx(null, 2) < 0) return error.FileDialogFailed; // COINIT_APARTMENTTHREADED
        defer CoUninitialize();
        var dialog: *FileDialog = undefined;
        if (CoCreateInstance(&file_open_dialog, null, 1, &iid_file_open_dialog, &dialog) < 0) return error.FileDialogFailed;
        defer _ = dialog.vt.release(dialog);

        const archive = kind == .archive;
        const a = std.heap.c_allocator;
        const title = try std.unicode.utf8ToUtf16LeAllocZ(a, lang.text(if (archive) .archive_title else .import_title));
        defer a.free(title);
        const description = try std.unicode.utf8ToUtf16LeAllocZ(a, lang.text(if (archive) .archive_filter else .import_filter));
        defer a.free(description);
        const filter = Filter{ .name = description.ptr, .pattern = if (archive) wide("*.nar;*.zip") else wide("*.lang") };
        // FOS_NOCHANGEDIR | FORCEFILESYSTEM | PATHMUSTEXIST | FILEMUSTEXIST.
        // Never snapshot/restore a process-global cwd across an async dialog.
        var options: u32 = undefined;
        if (dialog.vt.getOptions(dialog, &options) < 0 or
            dialog.vt.setOptions(dialog, options | 0x8 | 0x40 | 0x800 | 0x1000) < 0 or
            dialog.vt.setTitle(dialog, title.ptr) < 0 or
            dialog.vt.setFileTypes(dialog, 1, &filter) < 0) return error.FileDialogFailed;
        if (self.cancel.load(.acquire)) return null;
        const hr = dialog.vt.show(dialog, self.owner);
        if (hr == @as(i32, @bitCast(@as(u32, 0x800704c7)))) return null; // HRESULT_FROM_WIN32(ERROR_CANCELLED)
        if (hr < 0) return error.FileDialogFailed;

        var item: *ShellItem = undefined;
        if (dialog.vt.getResult(dialog, &item) < 0) return error.FileDialogFailed;
        defer _ = item.vt.release(item);
        var path: [*:0]u16 = undefined;
        if (item.vt.getDisplayName(item, 0x80058000, &path) < 0) return error.FileDialogFailed; // SIGDN_FILESYSPATH
        return path;
    }
};

// shobjidl.h: only interface prefixes through GetResult / GetDisplayName.
const file_open_dialog = win.GUID.parse("{DC1C5A9C-E88A-4DDE-A5A1-60F82A20AEF7}");
const iid_file_open_dialog = win.GUID.parse("{D57C7288-D4AD-4768-BE02-9D969532D960}");
const Filter = extern struct { name: win.LPCWSTR, pattern: win.LPCWSTR };
const FileDialog = extern struct {
    vt: *const extern struct {
        query_add_ref: [2]usize,
        release: *const fn (*FileDialog) callconv(.winapi) u32,
        show: *const fn (*FileDialog, usize) callconv(.winapi) i32,
        setFileTypes: *const fn (*FileDialog, u32, *const Filter) callconv(.winapi) i32,
        type_index_and_advise: [4]usize,
        setOptions: *const fn (*FileDialog, u32) callconv(.winapi) i32,
        getOptions: *const fn (*FileDialog, *u32) callconv(.winapi) i32,
        folder_selection_and_name: [6]usize,
        setTitle: *const fn (*FileDialog, win.LPCWSTR) callconv(.winapi) i32,
        button_labels: [2]usize,
        getResult: *const fn (*FileDialog, **ShellItem) callconv(.winapi) i32,
    },
};
const ShellItem = extern struct {
    vt: *const extern struct {
        query_add_ref: [2]usize,
        release: *const fn (*ShellItem) callconv(.winapi) u32,
        bind_and_parent: [2]usize,
        getDisplayName: *const fn (*ShellItem, u32, *[*:0]u16) callconv(.winapi) i32,
    },
};

extern "ole32" fn CoInitializeEx(?*anyopaque, u32) callconv(.winapi) i32;
extern "ole32" fn CoUninitialize() callconv(.winapi) void;
extern "ole32" fn CoCreateInstance(*const win.GUID, ?*anyopaque, u32, *const win.GUID, **FileDialog) callconv(.winapi) i32;
extern "ole32" fn CoTaskMemFree(*anyopaque) callconv(.winapi) void;
extern "kernel32" fn GetThreadId(win.HANDLE) callconv(.winapi) u32;
extern "user32" fn EnableWindow(usize, i32) callconv(.winapi) i32;
extern "user32" fn IsWindowEnabled(usize) callconv(.winapi) i32;
extern "user32" fn SetForegroundWindow(usize) callconv(.winapi) i32;
extern "user32" fn EnumThreadWindows(u32, *const @TypeOf(Chooser.closeDialog), usize) callconv(.winapi) i32;
extern "user32" fn GetAncestor(usize, u32) callconv(.winapi) usize;
extern "user32" fn PostMessageW(usize, u32, usize, isize) callconv(.winapi) i32;
