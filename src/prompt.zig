const std = @import("std");
const t = @import("live_types.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const Options = @import("sakura.zig").Options;
const values = @import("prompt/value.zig");
const charset = @import("charset.zig");
const lang = @import("i18n.zig");
const max_text = @import("balloon.zig").max_text;
const is = std.mem.eql;

fn millis(value: Bytes) u64 {
    return std.fmt.parseUnsigned(u64, value, 10) catch 0;
}

// The editor and renderer use LF; SHIORI fields represent each break with SOH.
fn copyLines(a: Allocator, text: Bytes, from: u8, to: u8) !Bytes {
    const result = try a.alloc(u8, text.len);
    for (text, result) |byte, *out| out.* = if (byte == from) to else byte;
    return result;
}

/// One live balloon editor. The script and each input event may
/// disappear between calls; submitted events and actors belong to the caller's
/// arena and survive closing or replacing the editor.
pub const Prompt = struct {
    mode: enum { closed, input, communicate, teach, awaiting_teach, address } = .closed,
    scope: u32 = 0,
    // Only a native developer entry may opt in, never a script option.
    mode_switch: bool = false,
    send_mode: bool = false,
    communicate_skin: u32 = 1,
    // A script can replace an editor without turning the page or changing ID.
    serial: u64 = 0,
    id: Bytes = "",
    placeholder: Bytes = "",
    text: std.ArrayList(u8) = .empty,
    count: usize = 0,
    limit: usize = std.math.maxInt(usize),
    // Additional references for an input box, accepted words for Teach.
    refs: std.ArrayList(Bytes) = .empty,
    kind: values.Kind = .inputbox,
    slider: values.Slider = .{},
    skin: u32 = 3,
    position: t.EditorPosition = .{},
    completions: Bytes = "",
    match: ?Bytes = null,
    replace: bool = false,
    invalid: bool = false,
    // The editor may survive a new talk. Its callbacks retain the authority
    // of the script that opened it, not that of the currently playing script.
    desktop_allowed: bool = false,
    // Borrowed from the engine configuration, which outlives the editor.
    encoding: Bytes = "UTF-8",
    noclose: bool = false,
    noclear: bool = false,
    timeout: u64 = 0,
    expires: ?u64 = null,

    pub fn deinit(self: *Prompt, gpa: Allocator) void {
        gpa.free(self.id);
        gpa.free(self.placeholder);
        gpa.free(self.completions);
        if (self.kind == .passwordinput) std.crypto.secureZero(u8, self.text.allocatedSlice());
        self.text.deinit(gpa);
        for (self.refs.items) |ref| gpa.free(ref);
        self.refs.deinit(gpa);
        self.* = .{ .serial = self.serial };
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

    pub fn open(self: *Prompt, gpa: Allocator, c: t.Control, now: u64, clock: t.Variables) !void {
        self.deinit(gpa);
        errdefer self.deinit(gpa);
        self.serial +%= 1;
        self.kind = .of(c);
        if (self.kind == .textareabox) self.scope = c.scope;
        self.skin = switch (self.kind) {
            .communicatebox => 1,
            .teachbox => 2,
            .textareabox => 5,
            else => 3,
        };
        self.mode = switch (c.kind) {
            .input => .input,
            .communicate => .communicate,
            .teach => .teach,
            else => unreachable,
        };

        const first: usize = if (c.kind == .input) 3 else 2;
        const args = c.args[@min(first, c.args.len)..];
        var initial: Bytes = "";
        var named: ?Bytes = null;
        var hint: Bytes = "";
        if (c.kind == .input) {
            for (c.value) |byte| if (std.ascii.isControl(byte)) return self.deinit(gpa);
            self.id = try gpa.dupe(u8, c.value);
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
                named = value;
            } else if (is(u8, opt.name, "balloon")) {
                self.skin = std.fmt.parseUnsigned(u32, value, 10) catch continue;
            } else if (is(u8, opt.name, "placeholder")) {
                hint = value;
            } else if (is(u8, opt.name, "limit")) {
                const limit = std.fmt.parseInt(isize, value, 10) catch continue;
                self.limit = if (limit > 0) @intCast(limit) else std.math.maxInt(usize);
            } else if (is(u8, opt.name, "option")) {
                // SSP's passwordinput examples also spell this --option==noclose.
                const option = std.mem.cutPrefix(u8, value, "=") orelse value;
                if (is(u8, option, "noclose")) self.noclose = true;
                if (is(u8, option, "noclear") and !self.kind.structured() and self.kind != .passwordinput) self.noclear = true;
            } else if (is(u8, opt.name, "reference") and c.kind == .input) {
                if (std.mem.findAny(u8, value, "\r\n\x00") != null) return self.deinit(gpa);
                try self.refs.ensureUnusedCapacity(gpa, 1);
                self.refs.appendAssumeCapacity(try gpa.dupe(u8, value));
            }
        }
        const multiline = self.kind == .textareabox;
        self.placeholder = if (multiline) try copyLines(gpa, hint, 1, '\n') else try gpa.dupe(u8, hint);
        if (self.kind.structured()) {
            const positional = if (args.len > 1 and !std.mem.startsWith(u8, args[0], "--")) args[1..] else &.{};
            var buf: [64]u8 = undefined;
            const draft = values.initial(self.kind, &self.slider, positional, named, clock, &buf) orelse return self.deinit(gpa);
            self.limit = buf.len;
            try self.insert(gpa, draft, null);
            self.replace = true;
        } else try self.insert(gpa, named orelse initial, if (multiline) 1 else null);
        self.arm(now);
    }

    pub fn openAddress(self: *Prompt, gpa: Allocator, scope: u32, position: t.EditorPosition) !void {
        self.deinit(gpa);
        self.serial +%= 1;
        self.mode = .address;
        self.scope = scope;
        self.skin = 4;
        self.position = position;
    }

    pub fn toggleSend(self: *Prompt) void {
        if (self.mode != .communicate or !self.mode_switch) return;
        if (!self.send_mode) self.communicate_skin = self.skin;
        self.send_mode = !self.send_mode;
        self.skin = if (self.send_mode) 0 else self.communicate_skin;
        self.match = null;
    }

    pub fn setCompletions(self: *Prompt, gpa: Allocator, list: Bytes) !void {
        if (self.mode == .address or self.mode_switch or !self.kind.completes() or list.len > max_text) return;
        const owned = try gpa.dupe(u8, list);
        gpa.free(self.completions);
        self.completions = owned;
        self.suggest(.first);
    }

    fn suggest(self: *Prompt, direction: enum { first, next, previous }) void {
        const old = self.match;
        self.match = null;
        if (self.mode_switch or self.completions.len == 0 or self.count == self.limit) return;
        var candidates = std.mem.tokenizeScalar(u8, self.completions, 1);
        var prior: ?Bytes = null;
        while (candidates.next()) |word| {
            if (word.len <= self.text.items.len or !std.ascii.startsWithIgnoreCase(word, self.text.items)) continue;
            for (word) |byte| {
                if (std.ascii.isControl(byte)) break;
            } else {
                if ((std.unicode.utf8CountCodepoints(word) catch continue) > self.limit) continue;
                if (self.match == null) self.match = word;
                if (direction == .first) return;
                if (old) |current| {
                    if (direction == .next and prior != null and prior.?.ptr == current.ptr) {
                        self.match = word;
                        return;
                    }
                    if (direction == .previous and current.ptr == word.ptr and prior != null) {
                        self.match = prior;
                        return;
                    }
                }
                prior = word;
            }
        }
        if (direction == .previous) self.match = prior;
    }

    pub fn closeBox(self: *Prompt, gpa: Allocator, c: t.Control) void {
        const subject = if (c.args.len > 1) c.args[1] else "inputbox";
        if (self.mode == .input) {
            const family: Bytes = if (self.kind == .textareabox) "textareabox" else "inputbox";
            if (!is(u8, subject, family)) return;
            if (!is(u8, c.value, self.id) and !is(u8, c.value, "__SYSTEM_ALL_INPUT__")) return;
        } else if (self.mode == .address or !is(u8, subject, @tagName(self.kind))) return;
        self.deinit(gpa);
    }

    fn insert(self: *Prompt, gpa: Allocator, text: Bytes, line_break: ?u8) !void {
        const view = std.unicode.Utf8View.init(text) catch return;
        var it = view.iterator();
        while (self.replace or self.count < self.limit) {
            const raw = it.nextCodepointSlice() orelse break;
            const scalar: Bytes = if (raw[0] == line_break) "\n" else if (std.ascii.isControl(raw[0])) continue else raw;
            if (self.replace) self.clear();
            if (self.text.items.len + scalar.len > max_text) break;
            self.invalid = false;
            try self.text.appendSlice(gpa, scalar);
            self.count += 1;
        }
    }

    fn clear(self: *Prompt) void {
        // Backspace can leave part of the previous secret past items.len.
        if (self.kind == .passwordinput) std.crypto.secureZero(u8, self.text.allocatedSlice());
        self.replace = false;
        self.invalid = false;
        self.text.clearRetainingCapacity();
        self.count = 0;
    }

    pub fn setSlider(self: *Prompt, gpa: Allocator, value: i32) !bool {
        var buf: [12]u8 = undefined;
        const draft = std.fmt.bufPrint(&buf, "{d}", .{value}) catch unreachable;
        if (!self.invalid and self.replace and is(u8, self.text.items, draft)) return false;
        self.clear();
        try self.insert(gpa, draft, null);
        self.replace = true;
        return true;
    }

    pub fn handle(self: *Prompt, gpa: Allocator, a: Allocator, input: t.Input, now: u64) !?t.Event {
        if (!self.active() or self.mode == .address) return null;
        if (self.expires) |at| if (now >= at) return try self.finish(gpa, a, "timeout");
        return switch (try self.edit(gpa, input)) {
            .pending => null,
            .cancel => try self.finish(gpa, a, "close"),
            .submit => try self.finish(gpa, a, null),
        };
    }

    /// Return the unvalidated address in the caller's arena, never as a SHIORI event.
    pub fn addressResult(self: *Prompt, gpa: Allocator, a: Allocator, input: t.Input) !?Bytes {
        if (self.mode != .address) return null;
        const result: ?Bytes = switch (try self.edit(gpa, input)) {
            .pending => return null,
            .cancel => null,
            .submit => try a.dupe(u8, self.text.items),
        };
        self.deinit(gpa);
        return result;
    }

    fn edit(self: *Prompt, gpa: Allocator, input: t.Input) !enum { pending, cancel, submit } {
        switch (input.kind) {
            .text => {
                // Native Return also emits a text event. Only the key inserts
                // its break, but keep embedded LF/CRLF from pasted text.
                const multiline = self.kind == .textareabox and input.text.len > 1 and !is(u8, input.text, "\r\n");
                try self.insert(gpa, input.text, if (multiline) '\n' else null);
                self.suggest(.first);
            },
            .key => {
                const vk = input.vk;
                if (vk == 27 or is(u8, input.key, "escape")) return .cancel;
                if (vk == 13 or is(u8, input.key, "return")) {
                    if (self.kind != .textareabox or input.ctrl) return .submit;
                    try self.insert(gpa, "\n", '\n');
                    return .pending;
                }
                if (vk == 'A' and input.ctrl) {
                    self.replace = true;
                } else if (vk == 8 or is(u8, input.key, "back")) {
                    self.replace = false;
                    self.invalid = false;
                    if (self.text.pop()) |last| {
                        var byte = last;
                        while (byte & 0xc0 == 0x80) byte = self.text.pop().?;
                        self.count -= 1;
                    }
                    self.suggest(.first);
                } else if (self.kind == .sliderinput) {
                    const n = self.slider.adjust(self.text.items, vk) orelse return .pending;
                    _ = try self.setSlider(gpa, n);
                } else if (vk == 38 or vk == 40) {
                    self.suggest(if (vk == 38) .previous else .next);
                } else if (vk == 9 or vk == 39 or is(u8, input.key, "tab")) {
                    const word = self.match orelse return .pending;
                    self.clear();
                    try self.insert(gpa, word, null);
                    self.suggest(.first);
                }
            },
            else => {},
        }
        return .pending;
    }

    fn finish(self: *Prompt, gpa: Allocator, a: Allocator, reason: ?Bytes) !?t.Event {
        var buf: [64]u8 = undefined;
        const text = reason orelse values.submitted(self.kind, self.slider, self.text.items, &buf) orelse {
            self.invalid = true;
            self.replace = true;
            return null;
        };
        if (reason == null) try charset.check(text, self.encoding);
        var event = try self.makeEvent(a, reason, text);
        // The callback may have an arbitrary On... name. Preserve its
        // origin even after deinit closes the editor or Teach retries.
        event.suppress_log = true;
        if (reason == null and self.mode == .teach) {
            self.mode = .awaiting_teach;
            self.expires = null;
        } else if (reason == null and self.noclose) {
            if (self.kind.structured()) {
                self.clear();
                try self.insert(gpa, text, null);
                self.replace = true;
            } else if (!self.noclear) {
                self.clear();
                self.suggest(.first);
            }
        } else self.deinit(gpa);
        return event;
    }

    fn makeEvent(self: *const Prompt, a: Allocator, reason: ?Bytes, submitted: Bytes) !t.Event {
        if (self.mode == .input) {
            const direct = reason == null and std.mem.startsWith(u8, self.id, "On");
            const start: usize = if (direct) 0 else 1;
            const refs = try a.alloc(?Bytes, start + 2 + self.refs.items.len);
            const id = try a.dupe(u8, self.id);
            if (!direct) refs[0] = id;
            const event_id: Bytes = if (self.kind == .textareabox) blk: {
                const draft = try copyLines(a, self.text.items, '\n', 1);
                refs[start] = reason orelse draft;
                refs[start + 1] = if (reason != null) draft else "";
                break :blk if (reason != null) "OnTextAreaInputCancel" else "OnTextAreaInput";
            } else blk: {
                refs[start] = reason orelse try a.dupe(u8, submitted);
                refs[start + 1] = if (self.kind == .sliderinput) try a.print("{d},{d}", .{ self.slider.min, self.slider.max }) else "";
                break :blk if (reason != null) "OnUserInputCancel" else "OnUserInput";
            };
            for (refs[start + 2 ..], self.refs.items) |*dest, ref| dest.* = try a.dupe(u8, ref);
            return .{ .id = if (direct) id else event_id, .refs = refs, .confidential = self.kind == .passwordinput };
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
        self.suggest(.first);
        self.mode = .teach;
        self.arm(now);
    }

    pub fn closeInput(self: *Prompt, gpa: Allocator, id: Bytes) void {
        self.closeBox(gpa, .{ .kind = .close_input, .value = id });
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

    /// An editor makes its host balloon visible without changing the
    /// script's selection, including an explicit hide restored on close.
    pub fn editorBalloon(self: *const Prompt, requested: i32) ?i32 {
        return if (self.active()) @max(0, requested) else null;
    }

    /// Keep the original question and clickable actions above the editor.
    pub fn appendEditor(self: *const Prompt, a: Allocator, target: *t.Actor) !void {
        const balloon = self.editorBalloon(target.balloon) orelse return;
        const heading: Bytes = switch (self.mode) {
            .input => lang.text(if (self.kind == .passwordinput) .password else .input),
            .communicate => lang.text(if (self.send_mode) .send_box else .communicate),
            .address => lang.text(.menu_address_bar),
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
        const multiline = self.kind == .textareabox;
        const hint = lang.text(if (multiline) .textarea_help else .input_help);
        const id = tail(self.id, 256);
        const divider: Bytes = if (id.len == 0) "" else ": ";
        var buf: [64]u8 = undefined;
        const range = if (self.kind == .sliderinput) std.fmt.bufPrint(&buf, "[{d} .. {d}]  ", .{ self.slider.min, self.slider.max }) catch unreachable else "";
        const suffix: Bytes = if (self.invalid) " !" else "";
        const word = self.match orelse "";
        var end = @min(word.len, 256);
        while (end < word.len and word[end] & 0xc0 == 0x80) end -= 1;
        const suggestion = word[0..end];
        const completion_len = if (suggestion.len == 0) 0 else "[Tab] ".len + suggestion.len + 1;
        const available = max_text - heading.len - divider.len - id.len - hint.len - range.len - suffix.len - completion_len - 4;
        const visible = tail(if (self.count == 0) self.placeholder else self.text.items, available);
        const mask = self.kind == .passwordinput and self.count != 0;
        const len = if (mask) @min(self.count, available) else visible.len;
        try trimDialogue(a, target, available - len);
        const separator: Bytes = if (target.text.len != 0 and !std.mem.endsWith(u8, target.text, "\n")) "\n" else "";
        var line = try std.ArrayList(u8).initCapacity(a, target.text.len + separator.len + heading.len + divider.len + id.len + hint.len + range.len + len + suffix.len + completion_len + 3);
        line.appendSliceAssumeCapacity(target.text);
        line.appendSliceAssumeCapacity(separator);
        line.appendSliceAssumeCapacity(heading);
        line.appendSliceAssumeCapacity(divider);
        line.appendSliceAssumeCapacity(id);
        line.appendAssumeCapacity('\n');
        line.appendSliceAssumeCapacity(hint);
        line.appendAssumeCapacity('\n');
        // Keep the draft last in a scrolling dialogue. A dedicated input
        // skin instead paints the preview beside the caret without reflow.
        const completion_start = line.items.len;
        if (suggestion.len != 0) {
            line.appendSliceAssumeCapacity("[Tab] ");
            line.appendSliceAssumeCapacity(suggestion);
            line.appendAssumeCapacity('\n');
        }
        target.editor = .{
            .serial = self.serial,
            .skin = self.skin,
            .position = self.position,
            .multiline = multiline,
            .mode_switch = self.mode_switch,
            .dialogue_end = target.text.len,
            .completion_start = completion_start,
            .field_start = line.items.len,
            .placeholder = self.count == 0 and self.match == null,
            .slider = if (self.kind == .sliderinput) self.slider.display(self.text.items) else null,
        };
        line.appendSliceAssumeCapacity(range);
        if (mask) line.appendNTimesAssumeCapacity('*', len) else line.appendSliceAssumeCapacity(visible);
        line.appendAssumeCapacity('|');
        line.appendSliceAssumeCapacity(suffix);
        target.text = line.items;
    }
};

const testing = std.testing;
const g = testing.allocator;
const enter: t.Input = .{ .kind = .key, .key = "return" };
const ctrl_enter: t.Input = .{ .kind = .key, .vk = 13, .ctrl = true };
const esc: t.Input = .{ .kind = .key, .vk = 27 };

fn expectEvent(result: ?t.Event, id: Bytes, refs: []const Bytes) !void {
    const event = result orelse return error.MissingEvent;
    try testing.expectEqualStrings(id, event.id);
    try testing.expectEqual(refs.len, event.refs.len);
    for (refs, event.refs) |want, got| try testing.expectEqualStrings(want, got orelse return error.MissingReference);
}

test "prompt textareabox counts Unicode and line breaks, suppresses native Return, and clears to a multiline hint" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .input, .scope = 2, .value = "memo", .args = &.{
        "open",              "textareabox",              "memo",             "0",
        "春\x01夏",
        "--limit=5",         "--placeholder=one\x01two", "--option=noclose", "--reference=",
        "--reference=extra",
    } }, 0, .{});
    try testing.expectEqual(2, p.scope);
    try testing.expect(try p.handle(g, a, enter, 1) == null);
    _ = try p.handle(g, a, .{ .kind = .text, .text = "\r\n" }, 2);
    _ = try p.handle(g, a, .{ .kind = .text, .text = "𠮟秋" }, 3);
    var actor: t.Actor = .{};
    try p.appendEditor(a, &actor);
    try testing.expect(actor.editor.?.multiline);
    try testing.expectEqual(5, actor.editor.?.skin);
    try testing.expectEqualStrings("春\n夏\n𠮟|", actor.text[actor.editor.?.field_start..]);
    try expectEvent(try p.handle(g, a, ctrl_enter, 4), "OnTextAreaInput", &.{ "memo", "春\x01夏\x01𠮟", "", "", "extra" });

    try p.setCompletions(g, "ghost");
    _ = try p.handle(g, a, .{ .kind = .key, .vk = 9 }, 5);
    actor = .{};
    try p.appendEditor(a, &actor);
    try testing.expect(actor.editor.?.placeholder);
    try testing.expectEqualStrings("one\ntwo|", actor.text[actor.editor.?.field_start..]);
    try expectEvent(try p.handle(g, a, esc, 6), "OnTextAreaInputCancel", &.{ "memo", "close", "", "", "extra" });
}

test "prompt textareabox retains direct drafts across submission but always cancels with ID, reason, and draft" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    const control: t.Control = .{ .kind = .input, .value = "OnMemo", .args = &.{
        "open",             "textareabox",      "OnMemo",        "--balloon=8", "--timeout=10",
        "--text=春\x01夏",
        "--option=noclose", "--option=noclear", "--reference=x",
    } };
    try p.open(g, control, 20, .{});
    var actor: t.Actor = .{};
    try p.appendEditor(a, &actor);
    try testing.expect(actor.editor.?.multiline);
    try testing.expectEqual(8, actor.editor.?.skin);
    const submitted = try p.handle(g, a, ctrl_enter, 21);
    _ = try p.handle(g, a, .{ .kind = .key, .vk = 8 }, 22);
    _ = try p.handle(g, a, .{ .kind = .text, .text = "冬" }, 23);
    try expectEvent(try p.handle(g, a, ctrl_enter, 30), "OnTextAreaInputCancel", &.{ "OnMemo", "timeout", "春\x01冬", "x" });
    try testing.expect(!p.active());
    try expectEvent(submitted, "OnMemo", &.{ "春\x01夏", "", "x" });
    try p.open(g, control, 40, .{});
    _ = try p.handle(g, a, enter, 41);
    try expectEvent(try p.handle(g, a, esc, 42), "OnTextAreaInputCancel", &.{ "OnMemo", "close", "春\x01夏\x01", "x" });
}

test "prompt textareabox and single-line IDs and wildcards close only the requested family" {
    var p: Prompt = .{};
    defer p.deinit(g);
    const area: t.Control = .{ .kind = .input, .scope = 3, .value = "same", .args = &.{ "open", "textareabox", "same" } };
    const close_area: t.Control = .{ .kind = .close_input, .value = "same", .args = &.{ "close", "textareabox", "same" } };
    const all_areas: t.Control = .{ .kind = .close_input, .value = "__SYSTEM_ALL_INPUT__", .args = &.{ "close", "textareabox", "__SYSTEM_ALL_INPUT__" } };
    try p.open(g, area, 0, .{});
    p.closeInput(g, "same");
    p.closeBox(g, .{ .kind = .close_input, .value = "__SYSTEM_ALL_INPUT__", .args = &.{ "close", "inputbox", "__SYSTEM_ALL_INPUT__" } });
    p.closeBox(g, .{ .kind = .close_input, .value = "other", .args = &.{ "close", "textareabox", "other" } });
    try testing.expect(p.active());
    p.closeBox(g, close_area);
    try testing.expect(!p.active());
    try p.open(g, area, 0, .{});
    p.closeBox(g, all_areas);
    try testing.expect(!p.active());
    try p.open(g, .{ .kind = .input, .scope = 3, .value = "same" }, 0, .{});
    p.closeBox(g, close_area);
    p.closeBox(g, all_areas);
    try testing.expect(p.active() and p.scope == 0);
}

test "prompt address delivers the owned raw URL once to the local caller and never to SHIORI" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.openAddress(g, 3, .{ .left = -5, .top = 20 });
    const url = "https://example.test/雨?q=x%20y";
    try testing.expect(try p.addressResult(g, a, .{ .kind = .text, .text = url ++ "a" }) == null);
    _ = try p.addressResult(g, a, .{ .kind = .key, .vk = 8 });
    var actor: t.Actor = .{};
    try p.appendEditor(a, &actor);
    try testing.expect(p.scope == 3 and actor.editor.?.skin == 4 and !actor.editor.?.multiline);
    try testing.expectEqual(@as(?i32, -5), actor.editor.?.position.left);
    try testing.expect(try p.handle(g, a, enter, 0) == null);
    const result = try p.addressResult(g, a, enter) orelse return error.MissingAddress;
    try testing.expect(!p.active());
    try testing.expect(try p.addressResult(g, a, enter) == null);
    try p.openAddress(g, 0, .{});
    _ = try p.addressResult(g, a, .{ .kind = .text, .text = "cancelled" });
    try testing.expect(try p.addressResult(g, a, esc) == null);
    try testing.expect(!p.active());
    try testing.expectEqualStrings(url, result);
}

test "prompt Send is a native-only mode and restores the communicate skin without changing the draft" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .communicate, .args = &.{ "open", "communicatebox", "script" } }, 0, .{});
    p.toggleSend();
    try testing.expect(!p.send_mode);
    try p.open(g, .{ .kind = .communicate, .args = &.{ "open", "communicatebox", "--balloon=7" } }, 0, .{});
    p.mode_switch = true;
    _ = try p.handle(g, a, .{ .kind = .text, .text = "draft" }, 1);
    p.toggleSend();
    var actor: t.Actor = .{};
    try p.appendEditor(a, &actor);
    try testing.expect(p.send_mode and actor.editor.?.mode_switch and actor.editor.?.skin == 0);
    try p.setCompletions(g, "draft-injected");
    _ = try p.handle(g, a, .{ .kind = .key, .vk = 9 }, 2);
    p.toggleSend();
    try testing.expect(!p.send_mode and p.skin == 7);
    p.toggleSend();
    try expectEvent(try p.handle(g, a, enter, 3), "OnCommunicate", &.{ "user", "draft" });
    try p.open(g, .{ .kind = .communicate }, 4, .{});
    p.toggleSend();
    try testing.expect(!p.mode_switch and !p.send_mode);
}

test "prompt edits UTF-8 scalars, owns script fields and submits one line with ordered extras" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    var id = "name".*;
    var extra = "--reference=city".*;
    try p.open(g, .{ .kind = .input, .value = &id, .args = &.{ "open", "inputbox", &id, "0", "東", "--limit=3", "--reference=", &extra } }, 100, .{});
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
    try p.open(g, .{ .kind = .communicate }, 106, .{});
    try expectEvent(submitted, "OnUserInput", &.{ "name", "東京都", "", "", "city" });
}

test "a password prompt keeps selectable text and closes only for its own ID or the wildcard" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .input, .value = "OnTest", .args = &.{ "open", "passwordinput", "OnTest", "-1", "private" } }, 0, .{});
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
    try p.open(g, .{ .kind = .input, .value = "Second" }, 10, .{});
    p.closeInput(g, "__SYSTEM_ALL_INPUT__");
    try testing.expect(!p.active());
}

test "input stays editable after failed legacy encoding and a private submission is never observed" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .input, .value = "OnTest", .args = &.{ "open", "passwordinput", "OnTest", "-1", "test𠀀" } }, 0, .{});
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
    try p.open(g, .{ .kind = .input, .value = "Test" }, 0, .{});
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
    try p.open(g, .{ .kind = .input, .value = "OnPass", .args = &.{ "open", "passwordinput", "OnPass", "--text=木星", "--timeout=-1", "--reference=login" } }, 50, .{});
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
    try p.open(g, .{ .kind = .input, .value = "OnName", .args = &.{ "open", "inputbox", "OnName", "--timeout=25", "--text=draft", "--reference=x" } }, 100, .{});
    try testing.expectEqual(@as(?u64, 125), p.deadline());
    try testing.expect(try p.handle(g, a, .{ .kind = .tick }, 124) == null);
    try expectEvent(try p.handle(g, a, .{ .kind = .tick }, 125), "OnUserInputCancel", &.{ "OnName", "timeout", "", "x" });
    try testing.expect(!p.active() and p.deadline() == null);
    try p.open(g, .{ .kind = .input, .value = "name", .args = &.{ "open", "inputbox", "name", "10" } }, 200, .{});
    try expectEvent(try p.handle(g, a, enter, 210), "OnUserInputCancel", &.{ "name", "timeout", "" });
    try p.open(g, .{ .kind = .input, .value = "OnName" }, 211, .{});
    try expectEvent(try p.handle(g, a, esc, 212), "OnUserInputCancel", &.{ "OnName", "close", "" });
}

test "prompt communicate preserves user origin, keeps or clears text only as requested" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .communicate, .args = &.{ "open", "communicatebox", "猫", "--option=noclose", "--option=noclear" } }, 0, .{});
    try expectEvent(try p.handle(g, a, enter, 1), "OnCommunicate", &.{ "user", "猫" });
    _ = try p.handle(g, a, .{ .kind = .text, .text = "舌" }, 2);
    try expectEvent(try p.handle(g, a, enter, 3), "OnCommunicate", &.{ "user", "猫舌" });
    try expectEvent(try p.handle(g, a, esc, 4), "OnCommunicateInputCancel", &.{ "", "cancel" });
    try p.open(g, .{ .kind = .input, .value = "x", .args = &.{ "open", "inputbox", "x", "--option=noclose", "--text=a", "--placeholder=hint" } }, 5, .{});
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
    try p.open(g, .{ .kind = .teach }, 0, .{});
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
    try p.open(g, .{ .kind = .teach }, 10, .{});
    try expectEvent(try p.handle(g, a, enter, 11), "OnTeach", &.{""});
}

test "prompt Teach cancellation and replacement cannot revive previous input" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .teach }, 0, .{});
    _ = try p.handle(g, a, .{ .kind = .text, .text = "old" }, 1);
    const old = try p.handle(g, a, enter, 2) orelse return error.MissingEvent;
    try p.answered(g, old, .{ .status = 311 }, 3);
    try expectEvent(try p.handle(g, a, esc, 4), "OnTeachInputCancel", &.{ "", "cancel" });
    try p.open(g, .{ .kind = .communicate }, 5, .{});
    try p.answered(g, old, .{ .status = 311 }, 6);
    try expectEvent(try p.handle(g, a, enter, 7), "OnCommunicate", &.{ "user", "" });
}

test "structured prompts validate leap years and normalized 24-hour and IPv4 submissions" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    const today: t.Variables = .{ .year = 2024, .month = 2, .day = 29, .hour = 20, .minute = 5, .second = 7 };
    try p.open(g, .{ .kind = .input, .value = "day", .args = &.{ "open", "dateinput", "day", "0", "1900", "2", "29" } }, 0, today);
    try testing.expect(try p.handle(g, a, enter, 1) == null);
    _ = try p.handle(g, a, .{ .kind = .key, .ctrl = true, .vk = 'A' }, 2);
    _ = try p.handle(g, a, .{ .kind = .text, .text = "2000-02-29" }, 3);
    try expectEvent(try p.handle(g, a, enter, 4), "OnUserInput", &.{ "day", "2000,2,29", "" });
    try p.open(g, .{ .kind = .input, .value = "day", .args = &.{ "open", "dateinput", "day" } }, 5, today);
    try expectEvent(try p.handle(g, a, enter, 6), "OnUserInput", &.{ "day", "2024,2,29", "" });
    try p.open(g, .{ .kind = .input, .value = "OnTime", .args = &.{ "open", "timeinput", "OnTime", "--text=24,0,0" } }, 7, today);
    try testing.expect(try p.handle(g, a, enter, 8) == null);
    try p.open(g, .{ .kind = .input, .value = "OnTime", .args = &.{ "open", "timeinput", "OnTime", "", "23", "--reference=s" } }, 9, today);
    try expectEvent(try p.handle(g, a, enter, 10), "OnTime", &.{ "23,5,7", "", "s" });
    try p.open(g, .{ .kind = .input, .value = "ip", .args = &.{ "open", "ipinput", "ip", "-1", "192", "168", "0", "256" } }, 11, today);
    try testing.expect(try p.handle(g, a, enter, 12) == null);
    _ = try p.handle(g, a, .{ .kind = .key, .vk = 8 }, 13);
    _ = try p.handle(g, a, .{ .kind = .text, .text = "5" }, 14);
    try expectEvent(try p.handle(g, a, enter, 15), "OnUserInput", &.{ "ip", "192.168.0.255", "" });
}

test "structured prompts saturate signed slider arrows and preserve bounds on direct, cancel and timeout" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .input, .value = "OnLevel", .args = &.{ "open", "sliderinput", "OnLevel", "0", "1", "-2147483648", "2147483647", "--reference=a", "--reference=b" } }, 0, .{});
    _ = try p.handle(g, a, .{ .kind = .key, .vk = 36 }, 1);
    _ = try p.handle(g, a, .{ .kind = .key, .vk = 37 }, 2);
    try expectEvent(try p.handle(g, a, enter, 3), "OnLevel", &.{ "-2147483648", "-2147483648,2147483647", "a", "b" });
    const control: t.Control = .{ .kind = .input, .value = "level", .args = &.{ "open", "sliderinput", "level", "--timeout=10", "--text=99,-5,10", "--reference=x" } };
    try p.open(g, control, 4, .{});
    _ = try p.handle(g, a, .{ .kind = .key, .vk = 39 }, 5);
    try expectEvent(try p.handle(g, a, enter, 6), "OnUserInput", &.{ "level", "10", "-5,10", "x" });
    try p.open(g, control, 7, .{});
    try expectEvent(try p.handle(g, a, esc, 8), "OnUserInputCancel", &.{ "level", "close", "-5,10", "x" });
    try p.open(g, control, 9, .{});
    try expectEvent(try p.handle(g, a, enter, 19), "OnUserInputCancel", &.{ "level", "timeout", "-5,10", "x" });
}

test "prompt autocomplete retains safe SOH entries across requests and refuses password completions" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .input, .value = "name", .args = &.{ "open", "inputbox", "name", "--limit=3", "--text=青" } }, 0, .{});
    var words = "青空と月\x01青\n\x01\x01青空\x01青海".*;
    try p.setCompletions(g, &words);
    @memset(&words, 0);
    var actor: t.Actor = .{};
    try p.appendEditor(a, &actor);
    try testing.expect(std.mem.find(u8, actor.text, "青空") != null);
    _ = try p.handle(g, a, .{ .kind = .key, .vk = 40 }, 1);
    _ = try p.handle(g, a, .{ .kind = .key, .vk = 9 }, 2);
    try expectEvent(try p.handle(g, a, enter, 3), "OnUserInput", &.{ "name", "青海", "" });
    try p.open(g, .{ .kind = .input, .value = "OnSecret", .args = &.{ "open", "passwordinput", "OnSecret", "-1", "draft", "--option==noclose" } }, 4, .{});
    try p.setCompletions(g, "draft-secret");
    _ = try p.handle(g, a, .{ .kind = .key, .vk = 9 }, 5);
    actor = .{};
    try p.appendEditor(a, &actor);
    try testing.expect(std.mem.find(u8, actor.text, "draft") == null);
    const submitted = (try p.handle(g, a, enter, 6)).?;
    try testing.expect(submitted.confidential and is(u8, "draft", submitted.refs[0].?));
    try testing.expect(p.active());
    try expectEvent(try p.handle(g, a, esc, 7), "OnUserInputCancel", &.{ "OnSecret", "close", "" });
}

test "password noclose ignores noclear and never resubmits an earlier secret" {
    var arena = std.heap.ArenaAllocator.init(g);
    defer arena.deinit();
    const a = arena.allocator();
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .input, .value = "lock", .args = &.{ "open", "passwordinput", "lock", "--text=first", "--option==noclose", "--option=noclear", "--reference=retry" } }, 0, .{});
    const first = (try p.handle(g, a, enter, 1)).?;
    try testing.expect(first.confidential and is(u8, "first", first.refs[1].?));
    var actor: t.Actor = .{};
    try p.appendEditor(a, &actor);
    try testing.expectEqualStrings("|", actor.text[actor.editor.?.field_start..]);
    const blank = (try p.handle(g, a, enter, 2)).?;
    try testing.expect(blank.confidential and blank.refs[1].?.len == 0);
    _ = try p.handle(g, a, .{ .kind = .text, .text = "next" }, 3);
    const next = (try p.handle(g, a, enter, 4)).?;
    try testing.expect(next.confidential and is(u8, "next", next.refs[1].?));
    try testing.expectEqualStrings("retry", next.refs[3].?);
    try testing.expect((try p.handle(g, a, esc, 5)).?.confidential);
}

test "prompt rejects injected identifiers and reference headers" {
    var p: Prompt = .{};
    defer p.deinit(g);
    try p.open(g, .{ .kind = .input, .value = "OnHello\r\nSender: X" }, 0, .{});
    try testing.expect(!p.active());
    try p.open(g, .{ .kind = .input, .value = "x", .args = &.{ "open", "inputbox", "x", "--reference=bad\x00stuff" } }, 1, .{});
    try testing.expect(!p.active());
}
