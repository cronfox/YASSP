//! Pure conversions for the resident loop. Events borrow input, hit and link
//! strings; consume them before changing the current player or scene.
const std = @import("std");
const t = @import("../live_types.zig");
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;

/// Send fallback only when primary returned no script. A script: choice
/// instead supplies text for the caller to play with the link's provenance.
pub const Selection = struct {
    primary: ?t.Event = null,
    fallback: ?t.Event = null,
    script: ?struct { text: Bytes, external: bool, confidential: bool, suppress_log: bool } = null,
};

fn linkRefs(a: Allocator, link: t.Link, direct: bool) ![]const ?Bytes {
    const start: usize = if (direct) 0 else 2;
    const refs = try a.alloc(?Bytes, start + link.refs.len);
    if (!direct) {
        refs[0] = link.label;
        refs[1] = link.id;
    }
    for (refs[start..], link.refs) |*dest, arg| dest.* = arg;
    return refs;
}

pub fn select(a: Allocator, link: t.Link) !Selection {
    if (link.legacy or std.mem.startsWith(u8, link.id, "On")) {
        return .{ .primary = .{
            .id = link.id,
            .refs = try linkRefs(a, link, true),
            .external = link.external,
            .confidential = link.confidential,
            .suppress_log = link.suppress_log,
        } };
    }
    const prefix = "script:";
    if (!link.anchor and std.mem.startsWith(u8, link.id, prefix)) {
        const suffix = link.id[prefix.len..];
        if (suffix.len == 0 or std.mem.findScalar(u8, suffix, 0) != null) return .{};
        return .{ .script = .{ .text = suffix, .external = link.external, .confidential = link.confidential, .suppress_log = link.suppress_log } };
    }

    const refs = try linkRefs(a, link, false);
    return .{
        .primary = .{
            .id = if (link.anchor) "OnAnchorSelectEx" else "OnChoiceSelectEx",
            .refs = refs,
            .external = link.external,
            .confidential = link.confidential,
            .suppress_log = link.suppress_log,
        },
        .fallback = .{
            .id = if (link.anchor) "OnAnchorSelect" else "OnChoiceSelect",
            .refs = refs[1..2],
            .external = link.external,
            .confidential = link.confidential,
            .suppress_log = link.suppress_log,
        },
    };
}

/// On leave the old target may already have been discarded. Only its kind
/// is needed: send Enter with no references, never a stale Hover.
pub fn hover(a: Allocator, link: ?t.Link, anchor: bool, stationary: bool) !t.Event {
    const target = link orelse return .{ .id = if (anchor) "OnAnchorEnter" else "OnChoiceEnter" };
    return .{
        .id = if (stationary)
            (if (target.anchor) "OnAnchorHover" else "OnChoiceHover")
        else
            (if (target.anchor) "OnAnchorEnter" else "OnChoiceEnter"),
        .refs = try linkRefs(a, target, false),
        .external = target.external,
        .confidential = target.confidential,
        .suppress_log = target.suppress_log,
    };
}

// Native input and most pointer references fit in this range. In particular
// an unnamed Win32 key needs a stable decimal name even outside an event arena.
const decimals = blk: {
    @setEvalBranchQuota(100000);
    var names: [256]Bytes = undefined;
    for (&names, 0..) |*name, i| name.* = std.fmt.comptimePrint("{d}", .{i});
    break :blk names;
};

fn number(a: Allocator, n: anytype) !Bytes {
    if (std.math.cast(u8, n)) |small| return decimals[small];
    return std.fmt.allocPrint(a, "{d}", .{n});
}

/// SHIORI OnKeyPress names are based on Win32 VK and Japanese keycaps,
/// not the text produced by the active layout or input method.
pub fn keyName(vk: u32) Bytes {
    return switch (vk) {
        160, 161 => "shift",
        162, 163 => "control",
        164, 165 => "alt",
        else => namedKey(vk) orelse if (vk < decimals.len) decimals[vk] else "",
    };
}

/// Names accepted in key assignments. Unlike OnKeyPress these distinguish
/// left/right modifiers and do not turn unnamed keys into decimal names.
pub fn namedKey(vk: u32) ?Bytes {
    const alphabet = "abcdefghijklmnopqrstuvwxyz";
    return switch (vk) {
        8 => "back",
        9 => "tab",
        12 => "clear",
        13 => "return",
        16 => "shift",
        17 => "control",
        18 => "alt",
        19 => "pause",
        20 => "capslock",
        21 => "kana",
        25 => "kanji",
        27 => "escape",
        32 => "space",
        33 => "pageup",
        34 => "pagedown",
        35 => "end",
        36 => "home",
        37 => "left",
        38 => "up",
        39 => "right",
        40 => "down",
        44 => "printscreen",
        45 => "insert",
        46 => "delete",
        47 => "help",
        '0'...'9' => decimals[vk - '0'],
        'A'...'Z' => alphabet[vk - 'A' ..][0..1],
        96...105 => decimals[vk - 96],
        106 => "*",
        107 => "+",
        109, 189 => "-",
        110, 190 => ".",
        111, 191 => "/",
        inline 112...135 => |code| "f" ++ decimals[code - 111],
        144 => "numlock",
        145 => "scrolllock",
        146 => "=",
        160 => "shift-left",
        161 => "shift-right",
        162 => "control-left",
        163 => "control-right",
        164 => "alt-left",
        165 => "alt-right",
        186 => ":",
        187 => ";",
        188 => ",",
        192 => "@",
        219 => "[",
        220 => "\\",
        221 => "]",
        222 => "^",
        else => null,
    };
}

/// Window commands take precedence over both the input method and OnKeyPress.
pub fn shortcut(input: *const t.Input) ?t.Control {
    if (input.kind != .key or input.key_up or !input.ctrl) return null;
    if (input.vk == 188 or std.mem.eql(u8, input.key, ",")) return .{ .kind = .settings };
    if (input.shift and !input.alt) return switch (input.vk) {
        'Q' => .{ .kind = .force_quit, .scope = input.window.scope },
        'U' => .{ .kind = .address_bar, .scope = input.window.scope },
        46 => .{ .kind = .force_break, .scope = input.window.scope },
        else => null,
    };
    if (input.shift or input.alt) return null;
    return switch (input.vk) {
        'E' => .{ .kind = .explorer, .scope = input.window.scope },
        'D' => .{ .kind = .explorer, .scope = input.window.scope, .value = "calendar" },
        else => null,
    };
}

pub fn key(a: Allocator, input: t.Input, scope: u32) !t.Event {
    const vk = try number(a, input.vk);
    var name = input.key;
    if (name.len == 0) {
        name = if (input.vk < decimals.len) keyName(input.vk) else vk;
    } else {
        for (name) |c| if (std.ascii.isUpper(c)) {
            name = try std.ascii.allocLowerString(a, name);
            break;
        };
    }
    const modifiers = [_]Bytes{ "", "ctrl", "shift", "ctrl,shift", "alt", "ctrl,alt", "shift,alt", "ctrl,shift,alt" };
    const mask: usize = @as(usize, @intFromBool(input.ctrl)) |
        (@as(usize, @intFromBool(input.shift)) << 1) |
        (@as(usize, @intFromBool(input.alt)) << 2);
    const refs = try a.create([5]?Bytes);
    refs.* = .{ name, vk, try number(a, input.repeat), try number(a, scope), modifiers[mask] };
    return .{ .id = "OnKeyPress", .refs = refs };
}

const buttons = [_]Bytes{ "0", "1", "middle", "xbutton1", "xbutton2" };

pub fn tooltip(a: Allocator, hit: t.Hit) !t.Event {
    const refs = try a.create([6]?Bytes);
    refs.* = .{ try number(a, hit.point.x), try number(a, hit.point.y), "0", try number(a, hit.scope), hit.region.name, "0" };
    return .{ .id = "tooltip", .refs = refs };
}

pub fn choiceTooltip(a: Allocator, link: t.Link) !t.Event {
    return .{
        .id = "balloon_tooltip",
        .refs = try linkRefs(a, link, false),
        .external = link.external,
        .suppress_log = link.suppress_log,
    };
}

pub fn mouse(a: Allocator, id: Bytes, input: t.Input, hit: t.Hit) !t.Event {
    return mouseEvent(a, id, input, hit, null);
}

pub fn multiple(a: Allocator, input: t.Input, hit: t.Hit, count: u32) !t.Event {
    return mouseEvent(a, "OnMouseMultipleClick", input, hit, count);
}

fn mouseEvent(a: Allocator, id: Bytes, input: t.Input, hit: t.Hit, count: ?u32) !t.Event {
    var event_id = id;
    var button: Bytes = "0";
    inline for (.{ "OnMouseDown", "OnMouseUp", "OnMouseClick", "OnMouseDoubleClick", "OnMouseMultipleClick" }) |base| {
        if (std.mem.eql(u8, id, base)) {
            if (input.button < buttons.len) {
                button = buttons[input.button];
                if (input.button >= 2) event_id = base ++ "Ex";
            }
            break;
        }
    }
    if (input.button == 1 and (std.mem.eql(u8, id, "OnMouseDragStart") or std.mem.eql(u8, id, "OnMouseDragEnd"))) button = "1";

    const refs = try a.alloc(?Bytes, if (count == null) 7 else 8);
    refs[0..7].* = .{
        try number(a, hit.point.x),
        try number(a, hit.point.y),
        if (std.mem.eql(u8, id, "OnMouseWheel")) try number(a, input.wheel) else "0",
        try number(a, hit.scope),
        hit.region.name,
        button,
        if (input.touch) "touch" else "mouse",
    };
    if (count) |n| refs[7] = try number(a, n);
    return .{ .id = event_id, .refs = refs };
}

pub fn gesture(a: Allocator, origin: t.Hit, hit: t.Hit, direction: Bytes, angle: i32) !t.Event {
    const refs = try a.create([7]?Bytes);
    refs.* = .{
        try number(a, origin.scope),
        try a.print("{d}\x01{d}", .{ hit.point.x, hit.point.y }),
        hit.region.name,
        try a.print("{d}\x01{d}", .{ origin.point.x, origin.point.y }),
        origin.region.name,
        direction,
        try number(a, angle),
    };
    return .{ .id = "OnMouseGesture", .refs = refs };
}

pub fn release(a: Allocator, input: t.Input, hit: t.Hit) !Selection {
    const up = try mouse(a, "OnMouseUp", input, hit);
    return .{
        .primary = up,
        .fallback = .{
            .id = if (input.button >= 2 and input.button < buttons.len) "OnMouseClickEx" else "OnMouseClick",
            .refs = up.refs,
        },
    };
}

fn expectEvent(actual_event: ?t.Event, id: Bytes, refs: []const Bytes) !void {
    const event = actual_event orelse return error.MissingEvent;
    try std.testing.expectEqualStrings(id, event.id);
    try std.testing.expectEqual(refs.len, event.refs.len);
    for (refs, event.refs) |expected, actual| {
        try std.testing.expect(actual != null);
        try std.testing.expectEqualStrings(expected, actual.?);
    }
}

test "offline voice links preserve confidentiality through direct events, fallbacks and hover" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]bool{ false, true }) |anchor| {
        var link: t.Link = .{ .label = "private", .id = "yes", .confidential = true, .external = true, .anchor = anchor };
        const indirect = try select(a, link);
        try std.testing.expect(indirect.primary.?.confidential and indirect.fallback.?.confidential);
        try std.testing.expect((try hover(a, link, anchor, true)).confidential);
        try std.testing.expect((try hover(a, link, anchor, false)).confidential);
        link.id = "OnYes";
        try std.testing.expect((try select(a, link)).primary.?.confidential);
    }
}

test "direct targets preserve empty arguments and bypass both selection events" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    for ([_]bool{ false, true }) |anchor| {
        const picked = try select(arena.allocator(), .{
            .label = "春",
            .id = "OnLikeSeason",
            .refs = &.{ "", "桜,花見", "" },
            .anchor = anchor,
            .external = true,
        });
        try expectEvent(picked.primary, "OnLikeSeason", &.{ "", "桜,花見", "" });
        try std.testing.expect(picked.primary.?.external);
        try std.testing.expect(picked.fallback == null and picked.script == null);
    }
    const legacy = try select(arena.allocator(), .{ .label = "Next", .id = "42", .legacy = true });
    try expectEvent(legacy.primary, "42", &.{});
    try std.testing.expect(legacy.fallback == null);
}

test "indirect choices and anchors expose label and extra arguments only to Ex" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const choice = try select(a, .{ .label = "Talk", .id = "once", .refs = &.{ "", "2" }, .external = true });
    try expectEvent(choice.primary, "OnChoiceSelectEx", &.{ "Talk", "once", "", "2" });
    try expectEvent(choice.fallback, "OnChoiceSelect", &.{"once"});
    try std.testing.expect(choice.primary.?.external and choice.fallback.?.external);
    const anchor = try select(a, .{ .label = "See", .id = "script:info", .anchor = true });
    try expectEvent(anchor.primary, "OnAnchorSelectEx", &.{ "See", "script:info" });
    try expectEvent(anchor.fallback, "OnAnchorSelect", &.{"script:info"});
    try std.testing.expect(anchor.script == null);
}

test "script choice yields only the nested suffix and never dispatches it as a target" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const picked = try select(arena.allocator(), .{ .label = "more", .id = "script:\\q[next,script:last]" });
    try std.testing.expectEqualStrings("\\q[next,script:last]", (picked.script orelse return error.MissingScript).text);
    try std.testing.expect(picked.primary == null and picked.fallback == null);
    const empty = try select(arena.allocator(), .{ .label = "none", .id = "script:" });
    try std.testing.expect(empty.primary == null and empty.fallback == null and empty.script == null);
}

test "enter and stationary hover include the direct target, leave never reuses it" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    var link: t.Link = .{ .label = "Spring", .id = "OnLikeSeason", .refs = &.{ "", "桜" }, .external = true };
    const args: []const Bytes = &.{ "Spring", "OnLikeSeason", "", "桜" };
    const enter = try hover(a, link, false, false);
    try expectEvent(enter, "OnChoiceEnter", args);
    try std.testing.expect(enter.external);
    try expectEvent(try hover(a, link, false, true), "OnChoiceHover", args);
    try expectEvent(try hover(a, null, false, false), "OnChoiceEnter", &.{});
    link.anchor = true;
    try expectEvent(try hover(a, link, true, false), "OnAnchorEnter", args);
    try expectEvent(try hover(a, link, true, true), "OnAnchorHover", args);
    try expectEvent(try hover(a, null, true, false), "OnAnchorEnter", &.{});
}

test "key press uses the virtual key, not translated text, and preserves repeat, scope and modifiers" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const event = try key(a, .{ .kind = .key, .vk = 'A', .key = "A", .text = "á", .repeat = 5, .ctrl = true, .alt = true }, 2);
    try expectEvent(event, "OnKeyPress", &.{ "a", "65", "5", "2", "ctrl,alt" });
    try expectEvent(try key(a, .{ .kind = .key, .vk = 13 }, 0), "OnKeyPress", &.{ "return", "13", "1", "0", "" });
    try expectEvent(try key(a, .{ .kind = .key, .vk = 226, .shift = true }, 1), "OnKeyPress", &.{ "226", "226", "1", "1", "shift" });
}

test "resident shortcuts target the focused Balloon without consuming plain or AltGr keys" {
    var input: t.Input = .{ .kind = .key, .window = .{ .scope = 3, .part = .balloon }, .ctrl = true, .vk = 'E' };
    try std.testing.expectEqualDeep(t.Control{ .kind = .explorer, .scope = 3 }, shortcut(&input).?);
    input.vk = 'D';
    try std.testing.expectEqualDeep(t.Control{ .kind = .explorer, .scope = 3, .value = "calendar" }, shortcut(&input).?);
    input.alt = true;
    try std.testing.expect(shortcut(&input) == null);
    input.alt = false;
    input.shift = true;
    try std.testing.expect(shortcut(&input) == null);
    input.shift = false;
    input.ctrl = false;
    try std.testing.expect(shortcut(&input) == null);
    input.ctrl = true;
    input.vk = 188;
    try std.testing.expectEqual(.settings, shortcut(&input).?.kind);
    input.key_up = true;
    try std.testing.expect(shortcut(&input) == null);
}

test "UKADOC key names cover physical letters, keypad, function and Japanese OEM keys" {
    try std.testing.expectEqualStrings("z", keyName(90));
    try std.testing.expectEqualStrings("1", keyName(97));
    try std.testing.expectEqualStrings("f24", keyName(135));
    try std.testing.expectEqualStrings("control", keyName(163));
    try std.testing.expectEqualStrings("@", keyName(192));
    try std.testing.expectEqualStrings("91", keyName(91));
}

test "pointer crossing and wheel report logical hit coordinates, not native pixels or pressed buttons" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hit: t.Hit = .{ .part = .shell, .scope = 2, .point = .{ .x = -11, .y = 123 } };
    const input: t.Input = .{ .kind = .wheel, .point = .{ .x = 80, .y = 16 }, .wheel = -120, .button = 2 };
    try expectEvent(try mouse(a, "OnMouseWheel", input, hit), "OnMouseWheel", &.{ "-11", "123", "-120", "2", "", "0", "mouse" });
    try expectEvent(try mouse(a, "OnMouseLeaveAll", input, hit), "OnMouseLeaveAll", &.{ "-11", "123", "0", "2", "", "0", "mouse" });
}

test "release gives mouse up priority over click and uses Ex only for extra buttons" {
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const hit: t.Hit = .{ .part = .shell, .scope = 1, .region = .{ .name = "Head" } };
    const right = try release(a, .{ .kind = .up, .button = 1 }, hit);
    try expectEvent(right.primary, "OnMouseUp", &.{ "0", "0", "0", "1", "Head", "1", "mouse" });
    try expectEvent(right.fallback, "OnMouseClick", &.{ "0", "0", "0", "1", "Head", "1", "mouse" });
    const middle = try release(a, .{ .kind = .up, .button = 2 }, hit);
    try expectEvent(middle.primary, "OnMouseUpEx", &.{ "0", "0", "0", "1", "Head", "middle", "mouse" });
    try expectEvent(middle.fallback, "OnMouseClickEx", &.{ "0", "0", "0", "1", "Head", "middle", "mouse" });
    const back = try mouse(a, "OnMouseDown", .{ .kind = .down, .button = 3 }, hit);
    try expectEvent(back, "OnMouseDownEx", &.{ "0", "0", "0", "1", "Head", "xbutton1", "mouse" });
    const forward = try mouse(a, "OnMouseDoubleClick", .{ .kind = .double_click, .button = 4 }, hit);
    try expectEvent(forward, "OnMouseDoubleClickEx", &.{ "0", "0", "0", "1", "Head", "xbutton2", "mouse" });
}
