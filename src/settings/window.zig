//! One modeless controller in the supervisor. Adapters own native control
//! values and event delivery, never profile commits or navigation policy.
const std = @import("std");
const Settings = @import("../settings.zig");
const lang = @import("../i18n.zig");
const Adapter = @import("../platform.zig").Native.Settings;
const model = @import("model.zig");
const Allocator = std.mem.Allocator;
const checks = [_]lang.Key{ .ghost_menu, .music, .video, .topmost, .trace_shiori };
const project = "https://github.com/cronfox/YASSP";

pub const Window = struct {
    native: Adapter,
    state: model.State,
    list: model.Languages,
    done: bool = false,

    pub fn open(a: Allocator, initial: Settings, exe: []const u8) !Window {
        var self = Window{
            .native = if (@import("release").wx) try Adapter.open(a, exe) else try Adapter.open(a),
            .state = .{ .developer = initial.developer },
            .list = .init(lang.choices(), initial.language),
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

    // GTK handles transient modality itself. USER32 needs explicit suspension
    // around a nested message pump, including while its chooser is open.
    pub fn suspendDialog(self: *Window) void {
        if (@hasDecl(Adapter, "suspendDialog")) self.native.suspendDialog();
    }

    pub fn resumeDialog(self: *Window) void {
        if (@hasDecl(Adapter, "resumeDialog")) self.native.resumeDialog();
    }

    fn translate(self: *Window, labels: model.Labels) !void {
        try self.native.translate(labels);
        try self.native.languages(self.list, labels);
        try self.navigation(labels);
    }

    fn navigation(self: *Window, labels: model.Labels) !void {
        try self.native.categories(self.state.pages(), self.state.page, labels);
        self.native.showPage(self.state.page);
        try self.native.message(if (self.state.message) |key| labels.text(key) else "");
    }

    pub fn takeImport(self: *Window, a: Allocator) !?[]const u8 {
        return self.native.takeImport(a);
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
        var draft = Settings{ .language = self.list.code(index), .developer = self.state.developer };
        inline for (checks) |key| @field(draft, @tagName(key)) = self.native.checked(key);
        inline for (std.enums.values(Settings.Numeric)) |key| {
            @field(draft, @tagName(key)) = self.native.number(@field(lang.Key, @tagName(key)));
        }
        self.done = close;
        if (!close) {
            if (lang.needsApply(draft.language) or (self.list.missing != null and index != self.list.selected)) {
                self.list = .init(lang.choices(), draft.language);
                try self.translate(.{ .applying = draft.language });
            }
            try self.native.importStatus("");
        }
        return .{ .apply = draft };
    }

    fn aboutAction(self: *Window, action: model.Action) !?Settings.Change {
        switch (action) {
            .version => if (self.state.pressVersion()) {
                try self.navigation(.{});
                return .{ .developer = true };
            },
            .copy_info => {
                // No profile paths, usernames, Ghost names, or playback data.
                const text: [:0]const u8 = switch (self.native.backend()) {
                    inline else => |backend| comptime model.version ++ "\n" ++ model.build ++ "\n" ++ backend.name(),
                };
                self.state.message = if (self.native.copy(text)) |_| .copied_info else |_| .copy_failed;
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
        try self.native.message(if (self.state.message) |key| lang.text(key) else "");
        return null;
    }

    pub fn poll(self: *Window) !?Settings.Change {
        const action = try self.native.poll();
        switch (action) {
            .idle => {},
            .cancel => self.done = true,
            .apply, .ok => return try self.apply(action == .ok),
            .language_changed => try self.native.importStatus(""),
            .import_language => self.native.chooseLanguage() catch try self.imported(.unavailable),
            .invalid_drop => try self.imported(.invalid),
            .help => self.native.openUrl(project ++ "/blob/master/docs/usage.md") catch try self.native.importStatus(lang.text(.link_failed)),
            inline .general, .playback, .display, .dialogue, .developer, .about => |which| {
                const page = @field(model.Page, @tagName(which));
                if (page == self.state.page or (page == .developer and !self.state.developer)) return null;
                self.state.navigate(page);
                self.native.showPage(page);
                try self.native.message("");
            },
            .version, .copy_info, .project_home, .latest_release, .third_party => {
                if (self.state.page == .about) return self.aboutAction(action);
            },
            .disable_developer => if (self.state.page == .developer) {
                self.state.disable();
                self.native.check(.trace_shiori, false);
                try self.navigation(.{});
                return .{ .developer = false };
            },
        }
        return null;
    }
};
