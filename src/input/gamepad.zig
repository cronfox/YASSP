//! A keyboard-backed gamepad belongs to one SHIORI lifetime. It never polls
//! the keyboard: the caller supplies focused Ghost input and focus changes.
const std = @import("std");
const interaction = @import("interaction.zig");
const t = @import("../live_types.zig");
const Bytes = t.Bytes;

const Control = enum {
    A,
    B,
    X,
    Y,
    LB,
    RB,
    LSB,
    RSB,
    Start,
    Back,
    DPadUp,
    DPadDown,
    DPadLeft,
    DPadRight,
    LeftStickX,
    LeftStickY,
    RightStickX,
    RightStickY,
    LeftTrigger,
    RightTrigger,
};

const controls = std.enums.values(Control);

const Target = struct {
    control: Control,
    negative: bool,

    fn parse(text: Bytes) ?Target {
        if (text.len == 0) return null;
        const sign = text[text.len - 1];
        const sided = sign == '+' or sign == '-';
        const name = if (sided) text[0 .. text.len - 1] else text;
        for (controls) |control| {
            if (!std.ascii.eqlIgnoreCase(name, @tagName(control))) continue;
            switch (control) {
                .LeftStickX, .LeftStickY, .RightStickX, .RightStickY => if (!sided) return null,
                .LeftTrigger, .RightTrigger => if (sign == '-') return null,
                else => if (sided) return null,
            }
            return .{ .control = control, .negative = sign == '-' };
        }
        return null;
    }
};

fn assignable(vk: u8) ?Bytes {
    return switch (vk) {
        18, 44, 121, 122, 164, 165 => null, // Alt, Print Screen, F10, F11
        else => interaction.namedKey(vk),
    };
}

const Change = struct {
    control: ?Control = null, // null denotes a connection change
    value: i2,

    fn axis(comptime control: Control, comptime raw: Bytes, comptime normalized: Bytes) t.Event {
        return .{ .id = "OnGamepadAxisMove", .refs = &.{ "4", @tagName(control), raw, normalized, "keyboard" } };
    }

    fn event(self: Change) t.Event {
        const control = self.control orelse return .{
            .id = if (self.value == 0) "OnGamepadDisconnected" else "OnGamepadConnected",
            .refs = &.{ "4", "keyboard" },
        };
        return switch (control) {
            inline .LeftStickX, .LeftStickY, .RightStickX, .RightStickY => |stick| switch (self.value) {
                -1 => axis(stick, "-32767", "-1.0"),
                1 => axis(stick, "32767", "1.0"),
                else => axis(stick, "0", "0.0"),
            },
            inline .LeftTrigger, .RightTrigger => |trigger| if (self.value == 0) axis(trigger, "0", "0.0") else axis(trigger, "255", "1.0"),
            inline else => |button| .{
                .id = if (self.value == 0) "OnGamepadButtonUp" else "OnGamepadButtonDown",
                .refs = &.{ "4", @tagName(button), "keyboard" },
            },
        };
    }
};

pub const Pad = struct {
    bindings: [256]?Target = @splat(null),
    bound: usize = 0,
    held: std.StaticBitSet(256) = .empty,
    remote: std.StaticBitSet(256) = .empty,

    // Last state enqueued, including changes the Ghost has not yet seen.
    connected: bool = false,
    state: [controls.len]i2 = @splat(0),
    pending: [128]Change = undefined,
    head: usize = 0,
    count: usize = 0,
    dirty: bool = false,

    /// Does not retain script arguments or send events during tag execution.
    pub fn configure(self: *Pad, args: []const Bytes) void {
        if (args.len < 2) return;
        const command = args[1];
        if (std.ascii.eqlIgnoreCase(command, "keyassign")) {
            if (args.len == 4) {
                if (Target.parse(args[3])) |target| {
                    if (self.map(args[2], target)) return;
                }
            }
            std.log.warn("gamepad: invalid key assignment", .{});
        } else if (std.ascii.eqlIgnoreCase(command, "keyunassign")) {
            if (args.len == 3) _ = self.map(args[2], null);
        } else if (std.ascii.eqlIgnoreCase(command, "keyclear") and args.len == 2 and self.bound != 0) {
            self.bindings = @splat(null);
            self.bound = 0;
            self.held = .empty;
            self.remote = .empty;
            self.sync();
        }
    }

    fn map(self: *Pad, name: Bytes, target: ?Target) bool {
        if (std.ascii.startsWithIgnoreCase(name, "vk:")) {
            const digits = name[3..];
            for (digits) |c| if (!std.ascii.isDigit(c)) return false;
            const vk = std.fmt.parseInt(u8, digits, 10) catch return false;
            _ = assignable(vk) orelse return false;
            self.bind(vk, target);
        } else {
            // The printed name can address both a main key and a keypad
            // key. Change the whole group before reporting its new state.
            var found = false;
            for (0..self.bindings.len) |i| {
                const vk: u8 = @intCast(i);
                const candidate = assignable(vk) orelse continue;
                if (!std.ascii.eqlIgnoreCase(name, candidate)) continue;
                found = true;
                self.bind(vk, target);
            }
            if (!found) return false;
        }
        self.sync();
        return true;
    }

    fn bind(self: *Pad, vk: u8, target: ?Target) void {
        if (self.bindings[vk] != null) self.bound -= 1;
        self.bindings[vk] = target;
        if (target != null) self.bound += 1;
    }

    fn lookup(self: *const Pad, vk: u8) ?Target {
        return self.bindings[vk] orelse switch (vk) {
            160, 161 => self.bindings[16],
            162, 163 => self.bindings[17],
            else => null,
        };
    }

    /// Pass the physical VK when known. A side-specific binding overrides
    /// the generic modifier, never the other way around.
    pub fn assigned(self: *const Pad, vk: u32) bool {
        return vk < self.bindings.len and self.lookup(@intCast(vk)) != null;
    }

    pub fn key(self: *Pad, input: t.Input) bool {
        return self.edge(input, false);
    }

    pub fn edge(self: *Pad, input: t.Input, remote: bool) bool {
        if (input.kind != .key) return false;
        const vk = if (input.physical_vk != 0) input.physical_vk else input.vk;
        if (!self.assigned(vk)) return false;
        if (input.key_up) {
            if (!self.held.isSet(vk) or (remote and !self.remote.isSet(vk))) return true;
            self.held.unset(vk);
            self.remote.unset(vk);
        } else {
            if (input.repeat > 1) return true;
            if (self.held.isSet(vk)) {
                // A local press takes over the hold before the previous
                // resident's focus-loss notification can arrive over IPC.
                if (!remote) self.remote.unset(vk);
                return true;
            }
            self.held.set(vk);
            if (remote) self.remote.set(vk);
        }
        self.sync();
        return true;
    }

    /// Focus loss drops all keys together, not one direction at a time.
    pub fn release(self: *Pad) void {
        if (self.held.count() == 0) return;
        self.held = .empty;
        self.remote = .empty;
        self.sync();
    }

    pub fn releaseSource(self: *Pad, remote: bool) void {
        var changed = false;
        var keys = self.held.iterator(.{});
        while (keys.next()) |vk| {
            if (self.remote.isSet(vk) != remote) continue;
            self.held.unset(vk);
            self.remote.unset(vk);
            changed = true;
        }
        if (changed) self.sync();
    }

    fn push(self: *Pad, change: Change) void {
        self.pending[(self.head + self.count) % self.pending.len] = change;
        self.count += 1;
    }

    fn sync(self: *Pad) void {
        // Presence, not the number of keys, determines each direction.
        var positive: [controls.len]bool = @splat(false);
        var negative: [controls.len]bool = @splat(false);
        var keys = self.held.iterator(.{});
        while (keys.next()) |vk| {
            const target = self.lookup(@intCast(vk)) orelse {
                self.held.unset(vk);
                self.remote.unset(vk);
                continue;
            };
            const i = @backingInt(target.control);
            if (target.negative) negative[i] = true else positive[i] = true;
        }

        // Reserve room for a whole update. Under sustained backpressure
        // preserve the queued transitions, then reconcile the tail to the
        // latest physical state so releases can never be lost.
        if (self.pending.len - self.count < controls.len + 1) {
            self.dirty = true;
            return;
        }
        self.dirty = false;
        const connected = self.bound != 0;
        if (connected and !self.connected) self.push(.{ .value = 1 });
        // Release the old target before pressing a new one on reassignment.
        for (controls, self.state, positive, negative) |control, old, pos, neg| {
            if (old != 0 and pos == neg) self.push(.{ .control = control, .value = 0 });
        }
        for (controls, &self.state, positive, negative) |control, *old, pos, neg| {
            const value: i2 = @as(i2, @intFromBool(pos)) - @as(i2, @intFromBool(neg));
            if (value != 0 and value != old.*) self.push(.{ .control = control, .value = value });
            old.* = value;
        }
        if (!connected and self.connected) self.push(.{ .value = 0 });
        self.connected = connected;
    }

    pub fn connecting(self: *const Pad) bool {
        return self.count != 0 and self.pending[self.head].control == null and self.pending[self.head].value == 1;
    }

    /// Drain at a safe dispatch point. Event IDs and all references are
    /// static; neither subsequent calls nor unloading the Pad invalidate them.
    pub fn next(self: *Pad) ?t.Event {
        if (self.count == 0) return null;
        const change = self.pending[self.head];
        self.head = (self.head + 1) % self.pending.len;
        self.count -= 1;
        // The resident schedules work by count; a dirty but empty queue
        // would never receive another next() to flush the final release.
        if (self.count == 0 and self.dirty) self.sync();
        return change.event();
    }
};

fn expectEvent(pad: *Pad, id: Bytes, values: []const Bytes) !void {
    const event = pad.next() orelse return error.MissingGamepadEvent;
    try std.testing.expectEqualStrings(id, event.id);
    try std.testing.expectEqual(values.len + 2, event.refs.len);
    try std.testing.expectEqualStrings("4", event.refs[0].?);
    for (values, event.refs[1 .. event.refs.len - 1]) |want, actual| try std.testing.expectEqualStrings(want, actual.?);
    try std.testing.expectEqualStrings("keyboard", event.refs[event.refs.len - 1].?);
}

test "gamepad queues complete taps and connection changes and consumes repeats only for this Ghost" {
    var pad: Pad = .{};
    var other: Pad = .{};
    pad.configure(&.{ "gamepad", "keyassign", "UP", "dPadUp" });
    pad.configure(&.{ "gamepad", "keyassign", "W", "DPadUp" });
    const w: t.Input = .{ .kind = .key, .vk = 'W' };
    try std.testing.expect(!other.key(w));
    try std.testing.expect(!pad.key(.{ .kind = .key, .vk = 'Q' }));
    try std.testing.expect(pad.key(w));
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 'W', .repeat = 3 }));
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 38 }));
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 'W', .key_up = true }));
    try expectEvent(&pad, "OnGamepadConnected", &.{});
    try expectEvent(&pad, "OnGamepadButtonDown", &.{"DPadUp"});
    try std.testing.expect(pad.next() == null);
    pad.configure(&.{ "gamepad", "keyclear" });
    pad.configure(&.{ "gamepad", "keyassign", "return", "A" });
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 13 }));
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 13, .key_up = true }));
    try expectEvent(&pad, "OnGamepadButtonUp", &.{"DPadUp"});
    try expectEvent(&pad, "OnGamepadDisconnected", &.{});
    try expectEvent(&pad, "OnGamepadConnected", &.{});
    try expectEvent(&pad, "OnGamepadButtonDown", &.{"A"});
    try expectEvent(&pad, "OnGamepadButtonUp", &.{"A"});
    try std.testing.expect(pad.next() == null);
}

test "gamepad main and keypad aliases support single VK overrides and group unassignment" {
    var pad: Pad = .{};
    pad.configure(&.{ "gamepad", "keyassign", "0", "Start" });
    pad.configure(&.{ "gamepad", "keyassign", "VK:96", "Back" });
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = '0' }));
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 96 }));
    try expectEvent(&pad, "OnGamepadConnected", &.{});
    try expectEvent(&pad, "OnGamepadButtonDown", &.{"Start"});
    try expectEvent(&pad, "OnGamepadButtonDown", &.{"Back"});
    pad.configure(&.{ "gamepad", "keyunassign", "0" });
    try expectEvent(&pad, "OnGamepadButtonUp", &.{"Start"});
    try expectEvent(&pad, "OnGamepadButtonUp", &.{"Back"});
    try expectEvent(&pad, "OnGamepadDisconnected", &.{});
    try std.testing.expect(!pad.assigned('0') and !pad.assigned(96));

    pad.configure(&.{ "gamepad", "keyassign", "-", "lefttrigger+" });
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 189 }));
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 109 }));
    pad.configure(&.{ "gamepad", "keyunassign", "vk:189" });
    try expectEvent(&pad, "OnGamepadConnected", &.{});
    try expectEvent(&pad, "OnGamepadAxisMove", &.{ "LeftTrigger", "255", "1.0" });
    try std.testing.expect(pad.next() == null);
    pad.release();
    try expectEvent(&pad, "OnGamepadAxisMove", &.{ "LeftTrigger", "0", "0.0" });
    try std.testing.expect(!pad.assigned(189) and pad.assigned(109));
}

test "gamepad modifier sides override generic bindings even across held reassignment" {
    var pad: Pad = .{};
    pad.configure(&.{ "gamepad", "keyassign", "Shift", "X" });
    try std.testing.expect(pad.assigned(160) and pad.assigned(161));
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 16, .physical_vk = 160 }));
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 16, .physical_vk = 161 }));
    pad.configure(&.{ "gamepad", "keyassign", "shift-right", "LB" });
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 16, .physical_vk = 160, .key_up = true }));
    try expectEvent(&pad, "OnGamepadConnected", &.{});
    try expectEvent(&pad, "OnGamepadButtonDown", &.{"X"});
    try expectEvent(&pad, "OnGamepadButtonDown", &.{"LB"});
    try expectEvent(&pad, "OnGamepadButtonUp", &.{"X"});
    pad.configure(&.{ "gamepad", "keyunassign", "vk:161" });
    try expectEvent(&pad, "OnGamepadButtonUp", &.{"LB"});
    try expectEvent(&pad, "OnGamepadButtonDown", &.{"X"});
    pad.release();
    try expectEvent(&pad, "OnGamepadButtonUp", &.{"X"});
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 16, .physical_vk = 161, .repeat = 2 }));
    try std.testing.expect(pad.next() == null);
    pad.configure(&.{ "gamepad", "keyassign", "control-left", "RB" });
    try std.testing.expect(pad.assigned(162) and !pad.assigned(163) and !pad.assigned(17));
}

test "gamepad opposing directions cancel, aliases are not votes and focus releases atomically" {
    var pad: Pad = .{};
    pad.configure(&.{ "gamepad", "keyassign", "a", "LeftStickX-" });
    pad.configure(&.{ "gamepad", "keyassign", "left", "LeftStickX-" });
    pad.configure(&.{ "gamepad", "keyassign", "d", "LeftStickX+" });
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 'A' }));
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 37 }));
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 'D' }));
    try expectEvent(&pad, "OnGamepadConnected", &.{});
    try expectEvent(&pad, "OnGamepadAxisMove", &.{ "LeftStickX", "-32767", "-1.0" });
    try expectEvent(&pad, "OnGamepadAxisMove", &.{ "LeftStickX", "0", "0.0" });
    pad.release();
    try std.testing.expect(pad.next() == null);
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 'D' }));
    pad.configure(&.{ "gamepad", "keyassign", "d", "RightTrigger" });
    pad.configure(&.{ "gamepad", "keyclear" });
    try expectEvent(&pad, "OnGamepadAxisMove", &.{ "LeftStickX", "32767", "1.0" });
    try expectEvent(&pad, "OnGamepadAxisMove", &.{ "LeftStickX", "0", "0.0" });
    try expectEvent(&pad, "OnGamepadAxisMove", &.{ "RightTrigger", "255", "1.0" });
    try expectEvent(&pad, "OnGamepadAxisMove", &.{ "RightTrigger", "0", "0.0" });
    try expectEvent(&pad, "OnGamepadDisconnected", &.{});
}

test "gamepad rejects unnamed, reserved and malformed VKs and invalid replacements" {
    var pad: Pad = .{};
    for ([_]Bytes{ "alt", "alt-left", "vk:165", "printscreen", "F10", "vk:122", "vk:91", "vk:229", "vk:256", "vk:6_5", "vk:+65", "65" }) |name| {
        pad.configure(&.{ "gamepad", "keyassign", name, "Y" });
    }
    try std.testing.expect(pad.next() == null);
    pad.configure(&.{ "gamepad", "keyassign", "vk:135", "rsb" });
    for ([_]Bytes{ "LeftStickY", "RightTrigger-", "A+", "unknown", "" }) |target| {
        pad.configure(&.{ "gamepad", "keyassign", "F24", target });
    }
    try std.testing.expect(pad.key(.{ .kind = .key, .vk = 135 }));
    try expectEvent(&pad, "OnGamepadConnected", &.{});
    try expectEvent(&pad, "OnGamepadButtonDown", &.{"RSB"});
}

test "gamepad focus handoff preserves local presses across delayed peer releases" {
    var pad: Pad = .{};
    pad.configure(&.{ "gamepad", "keyassign", "w", "A" });
    pad.configure(&.{ "gamepad", "keyassign", "d", "B" });
    try expectEvent(&pad, "OnGamepadConnected", &.{});
    const w: t.Input = .{ .kind = .key, .vk = 'W' };
    try std.testing.expect(pad.edge(w, true));
    try std.testing.expect(pad.key(w));
    try std.testing.expect(pad.edge(.{ .kind = .key, .vk = 'W', .key_up = true }, true));
    try std.testing.expect(pad.edge(.{ .kind = .key, .vk = 'D' }, true));
    pad.releaseSource(true);
    try expectEvent(&pad, "OnGamepadButtonDown", &.{"A"});
    try expectEvent(&pad, "OnGamepadButtonDown", &.{"B"});
    try expectEvent(&pad, "OnGamepadButtonUp", &.{"B"});
    try std.testing.expect(pad.next() == null);
    pad.releaseSource(false);
    try expectEvent(&pad, "OnGamepadButtonUp", &.{"A"});
}

test "gamepad saturated pending input converges to released and disconnected" {
    var pad: Pad = .{};
    pad.configure(&.{ "gamepad", "keyassign", "space", "B" });
    for (0..500) |_| {
        try std.testing.expect(pad.key(.{ .kind = .key, .vk = 32 }));
        try std.testing.expect(pad.key(.{ .kind = .key, .vk = 32, .key_up = true }));
    }
    pad.configure(&.{ "gamepad", "keyclear" });
    try expectEvent(&pad, "OnGamepadConnected", &.{});
    var pressed = false;
    while (pad.count != 0) {
        const event = pad.next().?;
        if (std.mem.eql(u8, event.id, "OnGamepadDisconnected")) {
            try std.testing.expect(!pressed and pad.next() == null);
            return;
        }
        try std.testing.expectEqualStrings(if (pressed) "OnGamepadButtonUp" else "OnGamepadButtonDown", event.id);
        pressed = !pressed;
    }
    return error.MissingDisconnect;
}
