//! Native drop data is untrusted, including text that looks like a filename.
//! The UI transfers one bounded payload; only the interpreter inspects paths
//! and only committed native file lists may reach the local installer.
const std = @import("std");
const t = @import("../live_types.zig");
const relay = @import("../relay.zig");
const nar = @import("../nar.zig");
const http = @import("../explorer/http.zig");
const requests = @import("../nar/requests.zig");
const Bytes = t.Bytes;
const Allocator = std.mem.Allocator;

/// Keep path provenance out of SHIORI event fields. Even a queued action
/// can only call selected after a native commit and local stat below.
pub const Recipient = struct {
    events: t.Dispatcher,
    selected: *const fn (*anyopaque, Allocator, t.Event, @import("../sound/access.zig").Kind) anyerror!t.Answer,
};

pub const max_bytes = 256 * 1024;
// Leave room in the interpreter's exchange budget for both legacy fallbacks.
pub const max_items = 60;

// Both native adapters assign IDs on the UI thread. Pointer values are
// recycled after drag-leave and are not suitable across the input queue.
threadlocal var next_id: u64 = 0;

pub fn newGesture() u64 {
    next_id = @max(1, next_id +% 1);
    return next_id;
}

fn validList(list: Bytes) bool {
    return list.len != 0 and list.len <= max_bytes and std.unicode.utf8ValidateSlice(list) and
        std.mem.findAny(u8, list, "\x00\r\n") == null and list[0] != 1 and list[list.len - 1] != 1 and
        std.mem.find(u8, list, "\x01\x01") == null and std.mem.countScalar(u8, list, 1) < max_items;
}

fn normalize(a: Allocator, text: Bytes) !Bytes {
    if (std.mem.findAny(u8, text, "\r\n") == null) return text;
    const out = try a.alloc(u8, text.len);
    var n: usize = 0;
    for (text, 0..) |byte, i| {
        if (byte == '\n' and i != 0 and text[i - 1] == '\r') continue;
        out[n] = if (byte == '\n' or byte == '\r') 1 else byte;
        n += 1;
    }
    return out[0..n];
}

fn web(text: Bytes) bool {
    return std.ascii.startsWithIgnoreCase(text, "https://") or std.ascii.startsWithIgnoreCase(text, "http://");
}

pub fn singlePath(input: t.Input) bool {
    return input.drop_kind == .paths and !input.drop_enter and validList(input.text) and
        std.mem.findScalar(u8, input.text, 1) == null and localPath(input.text, @import("builtin").os.tag == .windows);
}

fn localPath(path: Bytes, comptime windows: bool) bool {
    if (path.len >= std.Io.Dir.max_path_bytes) return false;
    if (!windows) return std.fs.path.isAbsolutePosix(path);
    return std.fs.path.parsePathWindows(u8, path).kind == .drive_absolute and
        std.mem.findScalar(u8, path[2..], ':') == null;
}

test "native drop rejects Windows network and device names before filesystem access" {
    try std.testing.expect(localPath("C:\\桜.nar", true));
    for ([_]Bytes{ "C:two.nar", "C:\\one:two.nar", "\\\\remote\\one.zip", "\\\\?\\C:\\one.nar", "\\\\.\\device", "https://example.org/one.zip" }) |path|
        try std.testing.expect(!localPath(path, true));
}

// A grouped file request falls back to one legacy request pair per path.
// A paused legacy list must never retry the modern handlers.
const Action = struct {
    kind: enum { url, text, directory, hovering, objects, files, legacy },
    value: Bytes,
    ids: Bytes = "",
    // Only one committed, regular local image is a candidate. Borrow the
    // original path from value, even when this Ghost cannot encode it.
    image: ?struct { at: u64, encodable: bool } = null,
};

pub const Pending = struct {
    memory: std.heap.ArenaAllocator,
    actions: []Action,
    commit: ?[]Action = null,
    gesture_id: u64,
    scope_id: u32,
    entering: bool,
    due: ?u64 = null,

    fn retain(memory: *std.heap.ArenaAllocator, remaining: []const Action) ![]Action {
        const owner = memory.allocator();
        const actions = try owner.dupe(Action, remaining);
        for (actions) |*action| {
            action.value = try owner.dupe(u8, action.value);
            action.ids = try owner.dupe(u8, action.ids);
        }
        return actions;
    }
};

pub fn cancel(slot: *?Pending) void {
    if (slot.*) |*pending| pending.memory.deinit();
    slot.* = null;
}

pub fn resumeDue(a: Allocator, bridge: *relay.Bridge, dispatcher: Recipient, slot: *?Pending, now: u64) !void {
    var pending = slot.* orelse return;
    if (now < (pending.due orelse return)) return;
    // Replacement playback cancels outstanding continuations. Detach the
    // current one until SHIORI has finished borrowing its references.
    slot.* = null;
    errdefer pending.memory.deinit();
    if (pending.actions.len == 0) {
        pending.actions = pending.commit orelse return pending.memory.deinit();
        pending.commit = null;
        pending.entering = false;
    }
    const receiver = try Receiver.init(a, bridge, dispatcher, pending.scope_id, pending.entering);
    if (try receiver.run(pending.actions)) |tail| {
        pending.actions = tail;
        pending.due = null;
    } else if (pending.commit != null) {
        // A long, silent hover tail and all legacy file fallbacks together
        // can exceed one pass's exchange budget. Continue on the next tick.
        pending.actions = &.{};
        pending.due = now;
    } else return pending.memory.deinit();
    slot.* = pending;
}

const Receiver = struct {
    a: Allocator,
    bridge: *relay.Bridge,
    dispatcher: Recipient,
    scope_id: u32,
    scope: Bytes,
    entering: bool,

    fn init(a: Allocator, bridge: *relay.Bridge, dispatcher: Recipient, scope_id: u32, entering: bool) !Receiver {
        return .{
            .a = a,
            .bridge = bridge,
            .dispatcher = dispatcher,
            .scope_id = scope_id,
            .scope = try a.print("{d}", .{scope_id}),
            .entering = entering,
        };
    }

    fn send(self: Receiver, id: Bytes, refs: []const ?Bytes, kind: ?@import("../sound/access.zig").Kind) !bool {
        const event: t.Event = .{ .id = id, .refs = refs, .external = true, .confidential = true };
        const reply = (if (kind) |k|
            self.dispatcher.selected(self.dispatcher.events.context, self.a, event, k)
        else
            self.dispatcher.events.send(self.a, event)) catch |err| switch (err) {
            error.UnrepresentableCharacter => return false,
            else => return err,
        };
        return if (reply.script) |script| script.len != 0 else false;
    }

    fn url(self: Receiver, value: Bytes) !bool {
        if (requests.association(value)) {
            if (!self.entering) try self.bridge.signal(self.a, .{ .kind = .ukagaka_link, .target = value });
            return false;
        }
        const uri = http.parse(value) catch return false;
        if (self.entering) return self.send("OnURLDragDropping", &.{ value, self.scope }, null);
        // No MIME probe before consent. A speaking reply consumes the drop.
        const kind = requests.guess(uri);
        const action = if (kind) |k| @tagName(k) else "unknown";
        if (try self.send("OnURLQuery", &.{ value, self.scope, "", action }, null)) return true;
        if (kind != null) try self.bridge.signal(self.a, .{ .kind = .request_install, .scope = self.scope_id, .others = &.{ "url", value, action } });
        return false;
    }

    fn deliver(self: Receiver, slot: *?Pending, gesture_id: u64, actions: []Action) !void {
        if (actions.len == 0) return;
        if (slot.*) |*pending| {
            if (!self.entering and pending.entering and pending.scope_id == self.scope_id and
                gesture_id != 0 and pending.gesture_id == gesture_id and pending.commit == null)
            {
                pending.commit = try Pending.retain(&pending.memory, actions);
                return;
            }
        }
        const remaining = try self.run(actions) orelse return;
        cancel(slot);
        var memory = std.heap.ArenaAllocator.init(self.bridge.gpa);
        errdefer memory.deinit();
        const tail = try Pending.retain(&memory, remaining);
        slot.* = .{ .memory = memory, .actions = tail, .scope_id = self.scope_id, .entering = self.entering, .gesture_id = gesture_id };
    }

    // null means silent. Even an empty speaking tail reserves the player
    // until its last reply has finished, so feedback cannot replace it.
    fn run(self: Receiver, actions: []Action) !?[]Action {
        for (actions, 0..) |*action, i| {
            const refs: []const ?Bytes = &.{ action.value, self.scope };
            const spoke = switch (action.kind) {
                .url => try self.url(action.value),
                .text => try self.send("OnTextDrop", refs, null),
                .directory => try self.send("OnDirectoryDrop", refs, .folder),
                .hovering => try self.send("OnFileDropping", &.{
                    if (self.dispatcher.events.wine_shiori) try @import("../wine/paths.zig").forWine(self.a, action.value, .file) else action.value,
                    self.scope,
                }, null),
                .objects => try self.send(if (self.entering) "OnOtherObjectDropping" else "OnOtherObjectDropped", &.{ self.scope, action.value, action.ids }, null),
                .files, .legacy => blk: {
                    if (action.image) |image| if (!image.encodable) break :blk false;
                    if (action.kind == .files and (try self.send("OnFileDropEx", refs, .file) or try self.send("OnFileDrop2", refs, .file))) break :blk true;
                    var names = std.mem.splitScalar(u8, action.value, 1);
                    while (names.next()) |name| {
                        if (try self.send("OnFileDrop", &.{ name, self.scope }, .file) or try self.send("OnFileDropped", &.{ name, self.scope }, .file)) {
                            const tail = names.rest();
                            if (tail.len == 0) break :blk true;
                            action.* = .{ .kind = .legacy, .value = tail };
                            return actions[i..];
                        }
                    }
                    break :blk false;
                },
            };
            if (spoke) return actions[i + 1 ..];
            if (action.image) |image| try self.bridge.signal(self.a, .{
                .kind = .wallpaper,
                .wallpaper = .{ .path = action.value, .drop = true, .at = image.at },
            });
        }
        return null;
    }
};

fn representable(value: Bytes, encoding: Bytes) !bool {
    @import("../charset.zig").check(value, encoding) catch |err| switch (err) {
        error.UnrepresentableCharacter => return false,
        else => return err,
    };
    return true;
}

fn objects(a: Allocator, names: Bytes, ids: Bytes, encoding: Bytes) !?Action {
    if (!validList(names) or !validList(ids) or std.mem.countScalar(u8, names, 1) != std.mem.countScalar(u8, ids, 1)) return null;
    if (try representable(names, encoding) and try representable(ids, encoding)) return .{ .kind = .objects, .value = names, .ids = ids };
    var display = std.mem.splitScalar(u8, names, 1);
    var parsing = std.mem.splitScalar(u8, ids, 1);
    var kept_names: std.ArrayList(Bytes) = .empty;
    var kept_ids: std.ArrayList(Bytes) = .empty;
    while (display.next()) |name| {
        const id = parsing.next().?;
        if (!try representable(name, encoding) or !try representable(id, encoding)) continue;
        try kept_names.append(a, name);
        try kept_ids.append(a, id);
    }
    if (kept_names.items.len == 0) return null;
    return .{ .kind = .objects, .value = try std.mem.join(a, "\x01", kept_names.items), .ids = try std.mem.join(a, "\x01", kept_ids.items) };
}

pub fn dispatch(a: Allocator, bridge: *relay.Bridge, dispatcher: Recipient, input: t.Input, encoding: Bytes, slot: *?Pending) !void {
    const text = input.text;
    if (text.len == 0 or (input.drop_kind != .archives and text.len > max_bytes)) return;
    // A new drag can start after a cancelled hover without an intervening
    // commit. Its text entry may be silent; retire the abandoned tail now.
    if (slot.*) |pending| {
        if (pending.entering and pending.commit == null and (input.drop_id == 0 or pending.gesture_id != input.drop_id))
            cancel(slot);
    }
    const receiver = try Receiver.init(a, bridge, dispatcher, input.window.scope, input.drop_enter);
    switch (input.drop_kind) {
        .text => {
            if (!std.unicode.utf8ValidateSlice(text) or std.mem.findAny(u8, text, "\x00\x01") != null) return;
            const value = std.mem.trim(u8, text, " \t\r\n");
            var action: [1]Action = .{if ((web(value) or requests.association(value)) and std.mem.findAny(u8, value, "\r\n \t") == null)
                .{ .kind = .url, .value = value }
            else if (!receiver.entering)
                .{ .kind = .text, .value = try normalize(a, text) }
            else
                return};
            try receiver.deliver(slot, input.drop_id, &action);
        },
        .archives, .paths, .objects => {
            const chosen = input.drop_kind == .archives;
            const list = if (input.drop_kind == .objects) input.drop_paths else text;
            if (!chosen and list.len != 0 and !validList(list)) return;
            var actions: std.ArrayList(Action) = .empty;
            var packages: std.ArrayList(Bytes) = .empty;
            var files: std.ArrayList(Bytes) = .empty;
            var paths = std.mem.tokenizeScalar(u8, list, 1);
            while (paths.next()) |path| {
                // The modal file picker validates each selection, including
                // explicitly chosen network shares. Never stat a dropped UNC.
                if (chosen) {
                    if (!receiver.entering and std.fs.path.isAbsolute(path) and nar.isArchive(path))
                        try packages.append(a, path);
                    continue;
                }
                if (web(path) or requests.association(path)) {
                    try actions.append(a, .{ .kind = .url, .value = path });
                    continue;
                }
                if (!localPath(path, @import("builtin").os.tag == .windows)) continue;
                if (receiver.entering) {
                    try actions.append(a, .{ .kind = .hovering, .value = path });
                    continue;
                }
                const stat = std.Io.Dir.cwd().statFile(bridge.io, path, .{ .follow_symlinks = false }) catch continue;
                switch (stat.kind) {
                    .directory => if (try representable(path, encoding)) try actions.append(a, .{ .kind = .directory, .value = path }),
                    .file => if (nar.isArchive(path)) try packages.append(a, path) else try files.append(a, path),
                    else => continue,
                }
            }
            // Installation is independent of the Ghost's wire encoding and
            // of how long any individual reply keeps the player occupied.
            if (packages.items.len != 0) try receiver.bridge.signal(a, .{ .kind = .install, .scope = receiver.scope_id, .others = packages.items });
            if (input.drop_kind == .objects) {
                if (try objects(a, text, input.key, encoding)) |action| try actions.append(a, action);
            }
            var kept: usize = 0;
            for (files.items) |file| {
                if (!try representable(file, encoding)) continue;
                files.items[kept] = file;
                kept += 1;
            }
            const image = if (!bridge.config.headless and files.items.len == 1 and singlePath(input))
                @import("../desktop/wallpaper.zig").Request.dropped(text, relay.time(bridge.io))
            else
                null;
            if (kept != 0 or image != null) {
                const names = if (kept <= 1) files.items[0] else try std.mem.join(a, "\x01", files.items[0..kept]);
                try actions.append(a, .{
                    .kind = .files,
                    .value = names,
                    .image = if (image) |request| .{ .at = request.at, .encodable = kept != 0 } else null,
                });
            }
            try receiver.deliver(slot, input.drop_id, actions.items);
        },
    }
}
