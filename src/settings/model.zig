const std = @import("std");
const builtin = @import("builtin");
const lang = @import("../i18n.zig");
const testing = std.testing;

const release = @import("release");

test "About distinguishes a prerelease from a release without changing the SemVer core" {
    const hash = "ae253fbb84313cfb35cdeaa8d1dfd907d41da1a8";
    try testing.expectEqualStrings("YASSP v0.2.1+ae253fbb", versionLabel("0.2.1", false, hash));
    try testing.expectEqualStrings("YASSP v0.2.1-dev+ae253fbb", versionLabel("0.2.1", true, hash));
    try testing.expectEqualStrings("YASSP v1.2.3-dev+unknown", versionLabel("1.2.3", true, ""));
}

fn versionLabel(comptime base: []const u8, comptime dev: bool, comptime hash: []const u8) [:0]const u8 {
    const channel = if (dev) "-dev" else "";
    const revision = if (hash.len == 0) "unknown" else hash[0..8];
    return "YASSP v" ++ base ++ channel ++ "+" ++ revision ++ "";
}

pub const version = versionLabel(release.version, builtin.mode == .debug, release.commit);
pub const build: [:0]const u8 = @tagName(builtin.cpu.arch) ++ "-" ++ @tagName(builtin.os.tag) ++ "-" ++ @tagName(builtin.abi) ++
    "-" ++ @tagName(builtin.mode) ++ "-Zig " ++ builtin.zig_version_string;
pub const backend: [:0]const u8 = if (builtin.os.tag == .windows) "wxWidgets · Win32" else "wxWidgets · GTK 3";

// Keep profile paths, usernames, Ghost names and playback data out of reports.
pub const diagnostics: [:0]const u8 = version ++ "\n" ++ build ++ "\n" ++ backend ++
    if (release.commit.len == 0) "" else "\nGit: " ++ release.commit ++ "";

pub const Action = enum(usize) {
    idle,
    general,
    playback,
    display,
    dialogue,
    ssp,
    ssp_online,
    developer,
    about,
    language_changed,
    import_language,
    wine_settings,
    invalid_drop,
    version,
    inspector_open,
    disable_developer,
    project_home,
    latest_release,
    third_party,
    copy_info,
    help,
    apply,
    ok,
    cancel,
};

pub const Page = enum {
    general,
    playback,
    display,
    dialogue,
    ssp,
    developer,
    about,

    pub fn key(self: Page) lang.Key {
        return switch (self) {
            inline else => |page| @field(lang.Key, @tagName(page)),
        };
    }

    pub fn action(self: Page) Action {
        return switch (self) {
            inline else => |page| @field(Action, @tagName(page)),
        };
    }
};

/// No time threshold: only leaving About or closing the window loses progress.
pub const State = struct {
    page: Page = .general,
    developer: bool = false,
    presses: u3 = 0,
    message: ?lang.Key = null,

    pub fn pages(self: State) []const Page {
        if (self.page == .ssp) return if (self.developer) std.enums.values(Page) else &.{ .general, .playback, .display, .dialogue, .ssp, .about };
        return if (self.developer) &.{ .general, .playback, .display, .dialogue, .developer, .about } else &.{ .general, .playback, .display, .dialogue, .about };
    }

    pub fn navigate(self: *State, page: Page) void {
        if (self.page == page) return;
        self.page = page;
        self.presses = 0;
        self.message = null;
    }

    /// True only when the set of visible pages changes.
    pub fn pressVersion(self: *State) bool {
        if (self.developer) {
            self.message = .developer_already;
            return false;
        }
        self.presses += 1;
        self.message = switch (self.presses) {
            0...3 => null,
            4 => .developer_three,
            5 => .developer_two,
            6 => .developer_one,
            7 => .developer_enabled,
        };
        self.developer = self.presses == 7;
        return self.developer;
    }

    pub fn disable(self: *State) void {
        self.developer = false;
        self.navigate(.about);
        self.message = .developer_disabled;
    }
};

/// Imported catalogs are staged. Use them for relabeling on Apply, never
/// for an unrelated interaction while the language is still a draft.
pub const Labels = struct {
    applying: ?lang.Code = null,

    pub fn text(self: Labels, key: lang.Key) [:0]const u8 {
        return if (self.applying) |code| lang.inLanguage(code, key) else lang.text(key);
    }
};

/// Index zero is automatic. Keep a missing language selectable until the
/// user explicitly changes it, even if multiple choices share a display name.
pub const Languages = struct {
    choices: []const lang.Choice,
    selected: usize,
    missing: ?lang.Code = null,

    pub fn init(choices: []const lang.Choice, current: lang.Code) Languages {
        if (current.slice().len == 0) return .{ .choices = choices, .selected = 0 };
        for (choices, 1..) |choice, i| {
            if (std.meta.eql(choice.code, current)) return .{ .choices = choices, .selected = i };
        }
        return .{ .choices = choices, .selected = choices.len + 1, .missing = current };
    }

    pub fn len(self: *const Languages) usize {
        return self.choices.len + 1 + @as(usize, @intFromBool(self.missing != null));
    }

    pub fn name(self: *const Languages, index: usize, labels: Labels) [:0]const u8 {
        if (index == 0) return labels.text(.automatic);
        if (index <= self.choices.len) return self.choices[index - 1].name;
        const missing = &self.missing.?;
        return missing.buf[0..missing.slice().len :0];
    }

    pub fn code(self: *const Languages, index: usize) lang.Code {
        if (index == 0) return .{};
        return if (index <= self.choices.len) self.choices[index - 1].code else self.missing.?;
    }
};

test "only the seventh version press reveals Developer, without changing the active page" {
    var state: State = .{};
    state.navigate(.about);
    const hints = [_]?lang.Key{ null, null, null, .developer_three, .developer_two, .developer_one };
    for (hints) |hint| {
        try testing.expect(!state.pressVersion());
        try testing.expectEqual(hint, state.message);
        try testing.expect(std.mem.findScalar(Page, state.pages(), .developer) == null);
    }
    try testing.expect(state.pressVersion());
    try testing.expectEqual(.about, state.page);
    try testing.expectEqual(.developer_enabled, state.message.?);
    const visible = state.pages();
    try testing.expectEqualSlices(Page, &.{ .developer, .about }, visible[visible.len - 2 ..]);
    try testing.expect(!state.pressVersion());
    try testing.expectEqual(.developer_already, state.message.?);
    state.navigate(.developer);
    state.disable();
    try testing.expectEqual(.about, state.page);
    try testing.expect(!state.developer);
    try testing.expect(!state.pressVersion());
    try testing.expectEqual(null, state.message);
}

test "reselecting About preserves the countdown but changing pages discards it" {
    var state: State = .{};
    state.navigate(.about);
    for (0..5) |_| _ = state.pressVersion();
    state.navigate(.about);
    _ = state.pressVersion();
    try testing.expectEqual(.developer_one, state.message.?);
    state.navigate(.playback);
    state.navigate(.about);
    try testing.expectEqual(null, state.message);
    for (0..6) |_| try testing.expect(!state.pressVersion());
    try testing.expect(state.pressVersion());
}

test "a missing language survives Apply and an imported language with a duplicate display name retains its ID" {
    const choices = [_]lang.Choice{
        .{ .name = "Example", .code = lang.Code.parse("xx").? },
        .{ .name = "Example", .code = lang.Code.parse("yy").? },
    };
    const absent = Languages.init(&choices, lang.Code.parse("missing").?);
    try testing.expectEqualStrings("missing", absent.name(absent.selected, .{}));
    try testing.expectEqualStrings("missing", absent.code(absent.selected).slice());
    const chosen = Languages.init(&choices, choices[1].code);
    try testing.expectEqual(2, chosen.selected);
    try testing.expectEqualStrings("yy", chosen.code(chosen.selected).slice());
    try testing.expectEqualStrings("", chosen.code(0).slice());
}
