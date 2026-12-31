//! The ordered sections of each settings page. Identifiers are stable across
//! languages; only the native toolkit decides how big each control must be.
const builtin = @import("builtin");
const lang = @import("../i18n.zig");
const Settings = @import("../settings.zig");
const Page = @import("model.zig").Page;

pub const Kind = enum { language, choice, check, note, slider, button, pair, version, build, status };

pub const Row = struct {
    kind: Kind,
    id: [:0]const u8,
    other: ?[:0]const u8 = null,
    min: u16 = 0,
    max: u16 = 0,
};

pub const Section = struct {
    title: lang.Key,
    rows: []const Row,
};

pub fn heading(comptime page: Page) lang.Key {
    return @field(lang.Key, @tagName(page) ++ "_heading");
}

fn slider(comptime field: Settings.Numeric) Row {
    const bounds = Settings.range(field);
    return .{ .kind = .slider, .id = @tagName(field), .min = bounds.min, .max = bounds.max };
}

const startup = [_]Row{
    .{ .kind = .check, .id = "choose_ghost" },
    .{ .kind = .check, .id = "ghost_menu" },
} ++ if (builtin.os.tag == .linux) [_]Row{.{ .kind = .button, .id = "wine_settings" }} else [_]Row{};

const programs = [_]Row{
    .{ .kind = .choice, .id = "program_mode" },
    .{ .kind = .note, .id = "program_help" },
    .{ .kind = .note, .id = "program_ssp_warning" },
} ++ if (builtin.os.tag == .linux) [_]Row{
    .{ .kind = .check, .id = "map_windows_programs" },
    .{ .kind = .note, .id = "program_mapping_help" },
} else [_]Row{};

pub fn sections(comptime page: Page) []const Section {
    return switch (page) {
        .general => &.{
            .{ .title = .interface_group, .rows = &.{
                .{ .kind = .language, .id = "language", .other = "import_language" },
                .{ .kind = .note, .id = "language_help" },
                .{ .kind = .choice, .id = "balloon_encoding" },
                .{ .kind = .choice, .id = "readme_encoding" },
            } },
            .{ .title = .menu_group, .rows = &startup },
            .{ .title = .program_group, .rows = &programs },
        },
        .playback => &.{
            .{ .title = .media_group, .rows = &.{
                .{ .kind = .note, .id = "media_help" },
                .{ .kind = .check, .id = "music" },
                .{ .kind = .check, .id = "video" },
            } },
            .{ .title = .privacy_group, .rows = &.{
                .{ .kind = .note, .id = "media_privacy" },
            } },
            .{ .title = .audio_cd_group, .rows = &.{
                .{ .kind = .check, .id = "audio_cd" },
            } },
        },
        .display => &.{
            .{ .title = .window_group, .rows = &.{
                .{ .kind = .check, .id = "topmost" },
            } },
            .{ .title = .scale_group, .rows = &.{
                slider(.shell_scale),                   slider(.balloon_scale),
                .{ .kind = .note, .id = "scale_help" },
            } },
            .{ .title = .switcher_group, .rows = &.{
                .{ .kind = .check, .id = "show_taskbar" },
            } },
        },
        .dialogue => &.{
            .{ .title = .speed_group, .rows = &.{slider(.text_speed)} },
            .{ .title = .timeouts_group, .rows = &.{
                slider(.balloon_timeout),                 slider(.choice_timeout),
                .{ .kind = .note, .id = "timeout_help" },
            } },
        },
        .ssp => &.{
            .{ .title = .ssp, .rows = &.{
                .{ .kind = .note, .id = "ssp_note" },
                .{ .kind = .button, .id = "ssp_online" },
            } },
        },
        .developer => &.{
            .{ .title = .diagnostics_group, .rows = &.{
                .{ .kind = .check, .id = "trace_shiori" },
                .{ .kind = .note, .id = "trace_help" },
            } },
            .{ .title = .developer_group, .rows = &.{
                .{ .kind = .button, .id = "inspector_open" },
                .{ .kind = .button, .id = "disable_developer" },
            } },
        },
        .about => &.{
            .{ .title = .version_group, .rows = &.{
                .{ .kind = .version, .id = "version" },
                .{ .kind = .build, .id = "build" },
                .{ .kind = .status, .id = "message" },
            } },
            .{ .title = .links_group, .rows = &.{
                .{ .kind = .pair, .id = "project_home", .other = "latest_release" },
                .{ .kind = .pair, .id = "third_party", .other = "copy_info" },
            } },
        },
    };
}
