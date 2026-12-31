//! One modeless settings window per supervisor. Widget values are drafts
//! until Apply or OK, except for the separate developer-mode action.
const std = @import("std");
const Settings = @import("../settings.zig");
const lang = @import("../i18n.zig");
const Adapter = @import("wx.zig").Adapter;
const wx = @import("../ui/wx.zig");
const files = @import("../ui/files.zig");
const model = @import("model.zig");
const help = @import("help.zig");
const Allocator = std.mem.Allocator;
const checks = [_]lang.Key{ .choose_ghost, .ghost_menu, .music, .video, .audio_cd, .topmost, .show_taskbar, .trace_shiori } ++
    if (@import("builtin").os.tag == .linux) [_]lang.Key{.map_windows_programs} else [_]lang.Key{};
const choices = [_]lang.Key{ .balloon_encoding, .readme_encoding, .program_mode };
const project = @import("../app/update.zig").project;

pub const Window = struct {
    native: Adapter,
    state: model.State,
    list: model.Languages,
    draft: Settings,
    done: bool = false,
    import_requested: bool = false,
    wine_requested: bool = false,
    help_requested: bool = false,
    topic: ?help.Topic = null,
    inspector_requested: bool = false,

    pub fn open(initial: Settings, selected: help.Selection) !Window {
        var self = Window{
            .native = try Adapter.open(),
            .state = .{ .developer = initial.developer, .page = selected.page },
            .topic = selected.topic,
            .list = .init(lang.choices(), initial.language),
            .draft = initial,
        };
        errdefer self.deinit();
        inline for (checks) |key| self.native.check(key, @field(initial, @tagName(key)));
        inline for (std.enums.values(Settings.Numeric)) |key| {
            self.native.setNumber(@field(lang.Key, @tagName(key)), @field(initial, @tagName(key)));
        }
        try self.translate(.{});
        self.raise();
        return self;
    }

    pub fn deinit(self: *Window) void {
        self.native.deinit();
    }

    pub fn raise(self: *Window) void {
        self.native.raise();
    }

    pub fn closed(self: *const Window) bool {
        return self.done;
    }

    pub fn suspendDialog(self: *Window) void {
        self.native.suspendDialog();
    }

    pub fn resumeDialog(self: *Window) void {
        self.native.resumeDialog();
    }

    fn translate(self: *Window, labels: model.Labels) !void {
        try self.native.translate(labels);
        try self.native.languages(self.list, labels);
        if (self.native.choice != null) {
            inline for (choices) |key| try self.native.setChoice(key, @field(self.draft, @tagName(key)), labels);
        }
        try self.navigation(labels);
    }

    pub fn selection(self: *const Window) help.Selection {
        return .{ .page = self.state.page, .topic = self.topic };
    }

    pub fn navigate(self: *Window, selected: help.Selection) !void {
        self.state.navigate(selected.page);
        self.topic = selected.topic;
        try self.navigation(.{});
    }

    fn navigation(self: *Window, labels: model.Labels) !void {
        if (self.state.page == .ssp) try self.native.label("ssp_heading", self.selection().heading(labels));
        if (self.state.page == .general) try self.native.label("general_heading", self.selection().heading(labels));
        try self.native.categories(self.state.pages(), self.state.page, labels);
        self.native.showPage(self.state.page);
        try self.showMessage(labels);
    }

    fn showMessage(self: *Window, labels: model.Labels) !void {
        const key = self.state.message orelse return self.native.message("");
        const text = labels.text(key);
        if (key != .copied_info) return self.native.message(text);
        const prefix = model.backend ++ " — ";
        var buf: [prefix.len + lang.max_label_bytes + 1]u8 = undefined;
        const notice = std.fmt.bufPrintSentinel(&buf, prefix ++ "{s}", .{text}, 0) catch unreachable;
        try self.native.message(notice);
    }

    pub fn takeHelp(self: *Window, a: Allocator, has_owner: bool, pulse: wx.Pulse) !?help.Choice {
        if (!self.help_requested) return null;
        self.help_requested = false;
        if (has_owner) {
            const selected = self.selection();
            const items = try selected.items(a);
            const choice = try self.native.helpItem(a, items, pulse);
            if (choice == 0 or !std.meta.eql(selected, self.selection())) return null;
            if (choice > 1) return .{ .page = selected, .item = items[choice - 2] };
        }
        self.native.openUrl(project ++ "/blob/master/docs/usage.md") catch try self.native.importStatus(lang.text(.link_failed));
        return null;
    }

    pub fn takeWine(self: *Window) bool {
        const requested = self.wine_requested;
        self.wine_requested = false;
        return requested;
    }

    pub fn takeImport(self: *Window, a: Allocator, pulse: wx.Pulse) !?[]const u8 {
        if (!self.import_requested) return self.native.takeDrop(a);
        self.import_requested = false;
        self.suspendDialog();
        defer self.resumeDialog();
        return files.choose(a, .language, 0, pulse);
    }

    pub fn imported(self: *Window, result: lang.ImportResult) !void {
        const key: lang.Key = switch (result) {
            .success => |code| blk: {
                self.list = .init(lang.choices(), code);
                try self.native.languages(self.list, .{});
                break :blk .import_ok;
            },
            .invalid => .import_invalid,
            .exists => .import_exists,
            .failed => .import_failed,
            .unavailable => .import_unavailable,
        };
        try self.native.importStatus(lang.text(key));
    }

    fn apply(self: *Window, close: bool) !Settings.Change {
        const index = try self.native.selectedLanguage();
        if (index >= self.list.len()) return error.SettingsDialogFailed;
        const draft = &self.draft;
        draft.language = self.list.code(index);
        draft.developer = self.state.developer;
        inline for (checks) |key| @field(draft.*, @tagName(key)) = self.native.checked(key);
        inline for (std.enums.values(Settings.Numeric)) |key| {
            @field(draft.*, @tagName(key)) = self.native.number(@field(lang.Key, @tagName(key)));
        }
        // A bridge without choice rows leaves the profile's selections intact.
        if (self.native.choice != null) {
            inline for (choices) |key| @field(draft.*, @tagName(key)) = try self.native.selectedChoice(key);
        }
        self.done = close;
        if (!close) {
            if (lang.needsApply(draft.language) or (self.list.missing != null and index != self.list.selected)) {
                self.list = .init(lang.choices(), draft.language);
                try self.translate(.{ .applying = draft.language });
            }
            try self.native.importStatus("");
        }
        return .{ .apply = draft.* };
    }

    fn aboutAction(self: *Window, action: model.Action) !?Settings.Change {
        switch (action) {
            .version => if (self.state.pressVersion()) {
                try self.navigation(.{});
                return .{ .developer = true };
            },
            .copy_info => {
                self.state.message = if (self.native.copy(model.diagnostics)) |_| .copied_info else |_| .copy_failed;
            },
            .project_home, .latest_release, .third_party => {
                // Translations control captions, never a URL or a command.
                const url: [:0]const u8 = switch (action) {
                    .project_home => project,
                    .latest_release => project ++ "/releases/latest",
                    .third_party => project ++ "#third-party-licenses",
                    else => unreachable,
                };
                self.state.message = if (self.native.openUrl(url)) |_| null else |_| .link_failed;
            },
            else => unreachable,
        }
        try self.showMessage(.{});
        return null;
    }

    pub fn poll(self: *Window) !?Settings.Change {
        const action = try self.native.poll();
        switch (action) {
            .idle => {},
            .cancel => self.done = true,
            .apply, .ok => return try self.apply(action == .ok),
            .language_changed => try self.native.importStatus(""),
            .import_language => self.import_requested = true,
            .wine_settings => self.wine_requested = true,
            .invalid_drop => try self.imported(.invalid),
            .help => self.help_requested = true,
            .ssp => {},
            .ssp_online => if (self.state.page == .ssp) {
                self.native.openUrl(self.topic.?.url()) catch try self.native.importStatus(lang.text(.link_failed));
            },
            inline .general, .playback, .display, .dialogue, .developer, .about => |which| {
                const page = @field(model.Page, @tagName(which));
                if (page == self.state.page or (page == .developer and !self.state.developer)) return null;
                try self.navigate(.{ .page = page });
            },
            .version, .copy_info, .project_home, .latest_release, .third_party => {
                if (self.state.page == .about) return self.aboutAction(action);
            },
            .inspector_open => if (self.state.page == .developer and self.state.developer) {
                self.inspector_requested = true;
            },
            .disable_developer => if (self.state.page == .developer) {
                self.state.disable();
                self.topic = null;
                self.native.check(.trace_shiori, false);
                try self.navigation(.{});
                return .{ .developer = false };
            },
        }
        return null;
    }
};
