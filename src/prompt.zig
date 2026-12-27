const std = @import("std");
const t = @import("live_types.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const Options = @import("sakura.zig").Options;
const charset = @import("charset.zig");
const lang = @import("i18n.zig");
const max_text = @import("balloon.zig").max_text;
const is = std.mem.eql;

fn millis(value: Bytes) u64 {
    return std.fmt.parseUnsigned(u64, value, 10) catch 0;
}

/// One live, single-line balloon editor. The script and each input event may
/// disappear between calls; submitted events and actors belong to the caller's
/// arena and survive closing or replacing the editor.
pub const Prompt = struct {
    mode: enum { closed, input, communicate, teach, awaiting_teach } = .closed,
    id: Bytes = "",
    placeholder: Bytes = "",
    text: std.ArrayList(u8) = .empty,
    count: usize = 0,
    limit: usize = std.math.maxInt(usize),
    // Additional references for an input box, accepted words for Teach.
    refs: std.ArrayList(Bytes) = .empty,
    masked: bool = false,
    // Borrowed from the engine configuration, which outlives the editor.
    encoding: Bytes = "UTF-8",
    noclose: bool = false,
    noclear: bool = false,
    timeout: u64 = 0,
    expires: ?u64 = null,

    pub fn deinit(self: *Prompt, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.placeholder);
        self.text.deinit(gpa);
        for (self.refs.items) |ref| gpa.free(ref);
        self.refs.deinit(gpa);
        self.* = .{};
    }

    pub fn active(self: *const Prompt) bool {
        return self.mode != .closed and self.mode != .awaiting_teach;
    }

    pub fn deadline(self: *const Prompt) ?u64 {
        return self.expires;
    }

    fn arm(self: *Prompt, now: u64) void {
        self.expires = if (self.timeout == 0) null else now +| self.timeout;
    }

    pub fn open(self: *Prompt, gpa: Allocator, c: t.Control, now: u64) !void {
        self.deinit(gpa);
        errdefer self.deinit(gpa);
        self.mode = switch (c.kind) {
            .input => .input,
            .communicate => .communicate,
            .teach => .teach,
            else => unreachable,
        };

        const first: usize = if (c.kind == .input) 3 else 2;
        const args = c.args[@min(first, c.args.len)..];
        var initial: Bytes = "";
        var hint: Bytes = "";
        if (c.kind == .input) {
            for (c.value) |byte| if (std.ascii.isControl(byte)) return self.deinit(gpa);
            self.id = try gpa.dupe(u8, c.value);
            self.masked = c.args.len >= 2 and is(u8, c.args[1], "passwordinput");
            if (args.len > 0) self.timeout = millis(args[0]);
            if (args.len > 1 and !std.mem.startsWith(u8, args[1], "--")) initial = args[1];
        } else if (c.kind == .communicate and args.len > 0 and !std.mem.startsWith(u8, args[0], "--")) {
            initial = args[0];
        }

        var options: Options = .{ .remaining = args };
        while (options.next()) |opt| {
            const value = opt.value orelse continue;
            if (is(u8, opt.name, "timeout")) {
                self.timeout = millis(value);
            } else if (is(u8, opt.name, "text")) {
                initial = value;
            } else if (is(u8, opt.name, "placeholder")) {
                hint = value;
            } else if (is(u8, opt.name, "limit")) {
                const limit = std.fmt.parseInt(isize, value, 10) catch continue;
                self.limit = if (limit > 0) @intCast(limit) else std.math.maxInt(usize);
            } else if (is(u8, opt.name, "option")) {
                if (is(u8, value, "noclose")) self.noclose = true;
                if (is(u8, value, "noclear")) self.noclear = true;
            } else if (is(u8, opt.name, "reference") and c.kind == .input) {
                if (std.mem.findAny(u8, value, "\r\n\x00") != null) return self.deinit(gpa);
                try self.refs.ensureUnusedCapacity(gpa, 1);
                self.refs.appendAssumeCapacity(try gpa.dupe(u8, value));
            }
        }
        self.placeholder = try gpa.dupe(u8, hint);
        try self.insert(gpa, initial);
        self.arm(now);
    }

    fn insert(self: *Prompt, gpa: Allocator, text: Bytes) !void {
        const view = std.unicode.Utf8View.init(text) catch return;
        var it = view.iterator();
        while (self.count < self.limit) {
            const scalar = it.nextCodepointSlice() orelse break;
            // Native text input can include Return/Backspace as well as the
            // corresponding key. Never put those or wire delimiters in a field.
            if (std.ascii.isControl(scalar[0])) continue;
            try self.text.appendSlice(gpa, scalar);
            self.count += 1;
        }
    }

    fn clear(self: *Prompt) void {
        self.text.clearRetainingCapacity();
        self.count = 0;
    }

    pub fn handle(self: *Prompt, gpa: Allocator, a: Allocator, input: t.Input, now: u64) !?t.Event {
        if (!self.active()) return null;
        if (self.expires) |at| if (now >= at) return try self.finish(gpa, a, "timeout");
        switch (input.kind) {
            .text => try self.insert(gpa, input.text),
            .key => {
                if (input.vk == 27 or is(u8, input.key, "escape")) return try self.finish(gpa, a, "close");
                if (input.vk == 13 or is(u8, input.key, "return")) return try self.finish(gpa, a, null);
                if (input.vk == 8 or is(u8, input.key, "back")) {
                    if (self.text.pop()) |last| {
                        var byte = last;
                        while (byte & 0xc0 == 0x80) byte = self.text.pop().?;
                        self.count -= 1;
                    }
                }
            },
            else => {},
        }
        return null;
    }

    fn finish(self: *Prompt, gpa: Allocator, a: Allocator, reason: ?Bytes) !t.Event {
        if (reason == null) try charset.check(self.text.items, self.encoding);
        const event = try self.makeEvent(a, reason);
        if (reason == null and self.mode == .teach) {
            self.mode = .awaiting_teach;
            self.expires = null;
        } else if (reason == null and self.noclose) {
            if (!self.noclear) self.clear();
        } else self.deinit(gpa);
        return event;
    }

    fn makeEvent(self: *const Prompt, a: Allocator, reason: ?Bytes) !t.Event {
        if (self.mode == .input) {
            const direct = reason == null and std.mem.startsWith(u8, self.id, "On");
            const start: usize = if (direct) 0 else 1;
            const refs = try a.alloc(?Bytes, start + 2 + self.refs.items.len);
            const id = try a.dupe(u8, self.id);
            if (!direct) refs[0] = id;
            refs[start] = reason orelse try a.dupe(u8, self.text.items);
            refs[start + 1] = ""; // Supplemental slot (used by sliders).
            for (refs[start + 2 ..], self.refs.items) |*dest, ref| dest.* = try a.dupe(u8, ref);
            return .{ .id = if (direct) id else if (reason != null) "OnUserInputCancel" else "OnUserInput", .refs = refs, .confidential = self.masked };
        }
        if (reason != null) return .{
            .id = if (self.mode == .teach) "OnTeachInputCancel" else "OnCommunicateInputCancel",
            .refs = &.{ "", "cancel" },
        };
        const text = try a.dupe(u8, self.text.items);
        if (self.mode == .communicate) {
            return .{ .id = "OnCommunicate", .refs = try a.dupe(?Bytes, &.{ "user", text }) };
        }
        const refs = try a.alloc(?Bytes, self.refs.items.len + 1);
        for (self.refs.items, 0..) |word, i| refs[i] = try a.dupe(u8, word);
        refs[self.refs.items.len] = text;
        return .{ .id = "OnTeach", .refs = refs };
    }

    /// Both SHIORI versions use OnTeach here. The wire encoder moves the first
    /// word to the Word header for legacy TEACH. Only 311 accepts the draft.
    pub fn answered(self: *Prompt, gpa: Allocator, ev: t.Event, answer: t.Answer, now: u64) !void {
        if (self.mode != .awaiting_teach or ev.external or ev.notify or !is(u8, ev.id, "OnTeach")) return;
        switch (answer.status) {
            311 => {
                try self.refs.ensureUnusedCapacity(gpa, 1);
                self.refs.appendAssumeCapacity(try self.text.toOwnedSlice(gpa));
            },
            312 => {},
            else => return self.deinit(gpa),
        }
        self.clear();
        self.mode = .teach;
        self.arm(now);
    }

    pub fn closeInput(self: *Prompt, gpa: Allocator, id: Bytes) void {
        if (self.mode == .input and (is(u8, id, self.id) or is(u8, id, "__SYSTEM_ALL_INPUT__"))) self.deinit(gpa);
    }

    fn tail(text: Bytes, limit: usize) Bytes {
        var start = text.len -| limit;
        while (start < text.len and text[start] & 0xc0 == 0x80) start += 1;
        return text[start..];
    }

    // The balloon scrolls to the newest lines. Only when it would exceed
    // the byte limit trim old text, not the editable draft or link IDs.
    fn trimDialogue(a: Allocator, target: *t.Actor, limit: usize) !void {
        if (target.text.len <= limit) return;
        const text = tail(target.text, limit);
        const skipped = target.text.len - text.len;
        target.text = text;
        var spans = target.spans;
        while (spans.len > 0 and spans[0].end <= skipped) spans = spans[1..];
        const kept = try a.dupe(t.Span, spans);
        for (kept) |*span| {
            span.start -|= skipped;
            span.end -= skipped;
        }
        target.spans = kept;
        if (kept.len == 0) target.links = &.{};
    }

    /// An editor makes the primary balloon visible without changing the
    /// script's selection, including an explicit hide restored on close.
    pub fn editorBalloon(self: *const Prompt, requested: i32) ?i32 {
        return if (self.active()) @max(0, requested) else null;
    }

    /// Keep the original question and clickable actions above the editor.
    pub fn appendEditor(self: *const Prompt, a: Allocator, target: *t.Actor) !void {
        const balloon = self.editorBalloon(target.balloon) orelse return;
        const heading: Bytes = switch (self.mode) {
            .input => lang.text(if (self.masked) .password else .input),
            .communicate => lang.text(.communicate),
            .teach => lang.text(.teach),
            else => unreachable,
        };
        if (target.balloon != balloon) {
            target.text = "";
            target.links = &.{};
            target.spans = &.{};
            target.balloon = balloon;
        }
        target.wait = false;
        const hint = lang.text(.input_help);
        const id = tail(self.id, 256);
        const divider: Bytes = if (id.len == 0) "" else ": ";
        const available = max_text - heading.len - divider.len - id.len - hint.len - 4;
        const visible = tail(if (self.count == 0) self.placeholder else self.text.items, available);
        const mask = self.masked and self.count != 0;
        const len = if (mask) @min(self.count, available) else visible.len;
        try trimDialogue(a, target, available - len);
        const separator: Bytes = if (target.text.len != 0 and !std.mem.endsWith(u8, target.text, "\n")) "\n" else "";
        var line = try std.ArrayList(u8).initCapacity(a, target.text.len + separator.len + heading.len + divider.len + id.len + hint.len + len + 3);
        line.appendSliceAssumeCapacity(target.text);
        line.appendSliceAssumeCapacity(separator);
        line.appendSliceAssumeCapacity(heading);
        line.appendSliceAssumeCapacity(divider);
        line.appendSliceAssumeCapacity(id);
        line.appendAssumeCapacity('\n');
        line.appendSliceAssumeCapacity(hint);
        line.appendAssumeCapacity('\n');
        if (mask) line.appendNTimesAssumeCapacity('*', len) else line.appendSliceAssumeCapacity(visible);
        line.appendAssumeCapacity('|');
        target.text = line.items;
    }
};

const testing = std.testing;
const g = testing.allocator;
const enter: t.Input = .{ .kind = .key, .key = "return" };
const esc: t.Input = .{ .kind = .key, .vk = 27 };

fn expectEvent(result: ?t.Event, id: Bytes, refs: []const Bytes) !void {
    const event = result orelse return error.MissingEvent;
    try testing.expectEqualStrings(id, event.id);
    try testing.expectEqual(refs.len, event.refs.len);
    for (refs, event.refs) |want, got| try testing.expectEqualStrings(want, got orelse return error.MissingReference);
}

test "prompt edits UTF-8 scalars, owns script fields and submits one line with ordered extras" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    var id = "name".*;
    var extra = "--reference=city".*;
    try p.open(g, .{ .kind = .input, .value = &id, .args = &.{ "open", "inputbox", &id, "0", "東", "--limit=3", "--reference=", &extra } }, 100);
    @memset(&id, 'z');
    @memset(&extra, 'z');
    _ = try p.handle(g, a, .{ .kind = .text, .text = "京𠮟余" }, 101);
    _ = try p.handle(g, a, .{ .kind = .key, .key = "back" }, 102);
    _ = try p.handle(g, a, .{ .kind = .text, .text = "\r\n\x00都" }, 103);
    var actor: t.Actor = .{};
    try p.appendEditor(a, &actor);
    try testing.expect(std.mem.find(u8, actor.text, "東京都") != null);
    const submitted = try p.handle(g, a, enter, 104);
    try testing.expect(!p.active());
    try testing.expect(try p.handle(g, a, enter, 105) == null);
    try p.open(g, .{ .kind = .communicate }, 106);
    try expectEvent(submitted, "OnUserInput", &.{ "name", "東京都", "", "", "city" });
}

test "a password prompt keeps selectable text and closes only for its own ID or the wildcard" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .input, .value = "OnTest", .args = &.{ "open", "passwordinput", "OnTest", "-1", "private" } }, 0);
    var actor_view: t.Actor = .{
        .text = "skip",
        .spans = &.{.{ .start = 0, .end = 4, .label = 0 }},
        .links = &.{.{ .label = "skip", .id = "Cancel" }},
    };
    try p.appendEditor(a, &actor_view);
    try testing.expect(std.mem.startsWith(u8, actor_view.text, "skip\n"));
    try testing.expect(std.mem.find(u8, actor_view.text, "private") == null);
    try testing.expectEqualStrings("Cancel", actor_view.links[actor_view.spans[0].label.?].id);
    p.closeInput(g, "OnOther");
    try testing.expect(p.active());
    p.closeInput(g, "OnTest");
    try testing.expect(!p.active());
    try p.open(g, .{ .kind = .input, .value = "Second" }, 10);
    p.closeInput(g, "__SYSTEM_ALL_INPUT__");
    try testing.expect(!p.active());
}

test "input stays editable after failed legacy encoding and a private submission is never observed" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .input, .value = "OnTest", .args = &.{ "open", "passwordinput", "OnTest", "-1", "test𠀀" } }, 0);
    p.encoding = "CP932";
    try testing.expectError(error.UnrepresentableCharacter, p.handle(g, a, enter, 1));
    try testing.expect(p.active());
    _ = try p.handle(g, a, .{ .kind = .key, .vk = 8 }, 2);
    const event = (try p.handle(g, a, enter, 3)) orelse return error.MissingEvent;
    try testing.expect(event.confidential);
    try testing.expectEqualStrings("test", event.refs[0].?);
}

test "a full balloon retains the clickable suffix beside its editor without splitting UTF-8" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .input, .value = "Test" }, 0);
    const snow: [max_text / 3 - 1][3]u8 = @splat("雪".*);
    const full = std.mem.asBytes(&snow) ++ "skip";
    var view: t.Actor = .{ .text = full, .links = &.{.{ .label = "skip", .id = "go" }}, .spans = &.{
        .{ .start = full.len - 4, .end = full.len, .label = 0 },
    } };
    try p.appendEditor(a, &view);
    try testing.expect(view.text.len <= max_text and std.unicode.utf8ValidateSlice(view.text));
    const span = view.spans[0];
    try testing.expectEqualStrings("skip", view.text[span.start..span.end]);
    try testing.expectEqualStrings("go", view.links[span.label.?].id);
}

test "prompt direct password events hide typed text and keep the supplemental reference slot" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .input, .value = "OnPass", .args = &.{ "open", "passwordinput", "OnPass", "--text=木星", "--timeout=-1", "--reference=login" } }, 50);
    try testing.expect(p.deadline() == null);
    var actor: t.Actor = .{};
    try p.appendEditor(a, &actor);
    try testing.expect(std.mem.find(u8, actor.text, "木星") == null);
    try expectEvent(try p.handle(g, a, .{ .kind = .key, .vk = 13 }, 52), "OnPass", &.{ "木星", "", "login" });
}

test "prompt timeout wins at the deadline; escape closes, neither submits the draft" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .input, .value = "OnName", .args = &.{ "open", "inputbox", "OnName", "--timeout=25", "--text=draft", "--reference=x" } }, 100);
    try testing.expectEqual(@as(?u64, 125), p.deadline());
    try testing.expect(try p.handle(g, a, .{ .kind = .tick }, 124) == null);
    try expectEvent(try p.handle(g, a, .{ .kind = .tick }, 125), "OnUserInputCancel", &.{ "OnName", "timeout", "", "x" });
    try testing.expect(!p.active() and p.deadline() == null);
    try p.open(g, .{ .kind = .input, .value = "name", .args = &.{ "open", "inputbox", "name", "10" } }, 200);
    try expectEvent(try p.handle(g, a, enter, 210), "OnUserInputCancel", &.{ "name", "timeout", "" });
    try p.open(g, .{ .kind = .input, .value = "OnName" }, 211);
    try expectEvent(try p.handle(g, a, esc, 212), "OnUserInputCancel", &.{ "OnName", "close", "" });
}

test "prompt communicate preserves user origin, keeps or clears text only as requested" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .communicate, .args = &.{ "open", "communicatebox", "猫", "--option=noclose", "--option=noclear" } }, 0);
    try expectEvent(try p.handle(g, a, enter, 1), "OnCommunicate", &.{ "user", "猫" });
    _ = try p.handle(g, a, .{ .kind = .text, .text = "舌" }, 2);
    try expectEvent(try p.handle(g, a, enter, 3), "OnCommunicate", &.{ "user", "猫舌" });
    try expectEvent(try p.handle(g, a, esc, 4), "OnCommunicateInputCancel", &.{ "", "cancel" });
    try p.open(g, .{ .kind = .input, .value = "x", .args = &.{ "open", "inputbox", "x", "--option=noclose", "--text=a", "--placeholder=hint" } }, 5);
    try expectEvent(try p.handle(g, a, enter, 6), "OnUserInput", &.{ "x", "a", "" });
    var actor: t.Actor = .{};
    try p.appendEditor(a, &actor);
    try testing.expect(std.mem.find(u8, actor.text, "hint") != null);
    try expectEvent(try p.handle(g, a, enter, 7), "OnUserInput", &.{ "x", "", "" });
}

test "prompt Teach 311 appends, 312 retries only the last word, successful replies end the chain" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .teach }, 0);
    _ = try p.handle(g, a, .{ .kind = .text, .text = "春" }, 1);
    const first = try p.handle(g, a, enter, 2) orelse return error.MissingEvent;
    try expectEvent(first, "OnTeach", &.{"春"});
    try testing.expect(!p.active());
    try p.answered(g, first, .{ .status = 311 }, 3);
    _ = arena.reset(.free_all);
    _ = try p.handle(g, a, .{ .kind = .text, .text = "冬" }, 4);
    const second = try p.handle(g, a, enter, 5) orelse return error.MissingEvent;
    try expectEvent(second, "OnTeach", &.{ "春", "冬" });
    try p.answered(g, second, .{ .status = 312 }, 6);
    _ = arena.reset(.free_all);
    _ = try p.handle(g, a, .{ .kind = .text, .text = "夏" }, 7);
    const third = try p.handle(g, a, enter, 8) orelse return error.MissingEvent;
    try expectEvent(third, "OnTeach", &.{ "春", "夏" });
    try p.answered(g, third, .{ .status = 200 }, 9);
    try testing.expect(!p.active());
    try p.open(g, .{ .kind = .teach }, 10);
    try expectEvent(try p.handle(g, a, enter, 11), "OnTeach", &.{""});
}

test "prompt Teach cancellation and replacement cannot revive previous input" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .teach }, 0);
    _ = try p.handle(g, a, .{ .kind = .text, .text = "old" }, 1);
    const old = try p.handle(g, a, enter, 2) orelse return error.MissingEvent;
    try p.answered(g, old, .{ .status = 311 }, 3);
    try expectEvent(try p.handle(g, a, esc, 4), "OnTeachInputCancel", &.{ "", "cancel" });
    try p.open(g, .{ .kind = .communicate }, 5);
    try p.answered(g, old, .{ .status = 311 }, 6);
    try expectEvent(try p.handle(g, a, enter, 7), "OnCommunicate", &.{ "user", "" });
}

test "prompt rejects injected identifiers and reference headers" {
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .input, .value = "OnHello\r\nSender: X" }, 0);
    try testing.expect(!p.active());
    try p.open(g, .{ .kind = .input, .value = "x", .args = &.{ "open", "inputbox", "x", "--reference=bad\x00stuff" } }, 1);
    try testing.expect(!p.active());
}
