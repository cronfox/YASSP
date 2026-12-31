//! Dialog identifiers are protocol values, never file names or URL fragments.
const std = @import("std");
const lang = @import("../i18n.zig");
const model = @import("model.zig");
const form = @import("form.zig");
const Event = @import("../live_types.zig").Event;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;
const base = "https://ukatech.shillest.net/ukadoc-ssp/";

pub const Topic = enum {
    setup,
    ghost,
    ghost2,
    folder,
    display,
    dictation,
    talk,
    network,
    network2,
    biff,
    application,
    messenger,
    ipmessenger,
    international,
    developer,

    pub fn title(self: Topic) lang.Key {
        return switch (self) {
            .setup => .general,
            .talk => .dialogue,
            .developer => .developer,
            .display => .display,
            inline else => |id| @field(lang.Key, "ssp_" ++ @tagName(id)),
        };
    }

    pub fn url(self: Topic) [:0]const u8 {
        return switch (self) {
            .setup => base ++ "config-ippan.html",
            .ghost => base ++ "config-ghost.html",
            .ghost2 => base ++ "config-ghost2.html",
            .folder => base ++ "config-folder.html",
            .display => base ++ "config-disp.html",
            .dictation => base ++ "config-dictation.html",
            .talk => base ++ "config-talk.html",
            .network => base ++ "config-conn1.html",
            .network2 => base ++ "config-conn2.html",
            .biff => base ++ "config-pop.html",
            .application => base ++ "config-extprog.html",
            .messenger, .ipmessenger => base ++ "config-im.html",
            .international => base ++ "config-i18n.html",
            .developer => base ++ "config-dev.html",
        };
    }

    fn page(self: Topic, developer: bool) model.Page {
        return switch (self) {
            .setup, .international, .ghost, .ghost2, .application => .general,
            .display => .display,
            .talk => .dialogue,
            .developer => if (developer) .developer else .ssp,
            else => .ssp,
        };
    }

    pub fn guide(self: Topic, a: Allocator) ![:0]const u8 {
        const selection = Selection{ .page = self.page(true), .topic = self };
        var body: std.ArrayList(u8) = .empty;
        const summary: lang.Key = switch (self) {
            .ghost2 => .guide_ghost,
            .network2 => .guide_network,
            .ipmessenger => .guide_messenger,
            inline else => |id| @field(lang.Key, "guide_" ++ @tagName(id)),
        };
        try body.appendSlice(a, selection.heading(.{}));
        try body.appendSlice(a, "\n\n");
        try body.appendSlice(a, lang.text(summary));
        try body.appendSlice(a, "\n");
        for (try selection.items(a)) |item| {
            try body.appendSlice(a, "\n");
            try body.appendSlice(a, lang.text(item.caption));
        }
        return body.toOwnedSliceSentinel(a, 0);
    }
};

pub fn urlFor(id: Bytes) [:0]const u8 {
    const topic = std.meta.stringToEnum(Topic, id) orelse return base;
    return topic.url();
}

pub const Item = struct {
    key: Bytes,
    caption: lang.Key,
};

pub const Choice = struct { page: Selection, item: Item };

// A translation may contain characters that cannot round-trip through a
// legacy recipient's charset. Try English, then the stable ASCII identifier
// (even the installed English catalog can be customized).
fn captionFor(encoding: Bytes, localized: Bytes, english: Bytes, identifier: Bytes) !Bytes {
    const charset = @import("../charset.zig");
    for ([_]Bytes{ localized, english }) |candidate| {
        charset.check(candidate, encoding) catch |err| switch (err) {
            error.UnrepresentableCharacter => continue,
            else => return err,
        };
        return candidate;
    }
    return identifier;
}

pub const Selection = struct {
    page: model.Page = .general,
    topic: ?Topic = null,

    pub fn request(self: Selection, id: Bytes, developer: bool) Selection {
        if (std.mem.eql(u8, id, "about")) return .{ .page = .about };
        const topic = std.meta.stringToEnum(Topic, id) orelse self.topic;
        if (topic) |selected| return .{ .topic = selected, .page = selected.page(developer) };
        if (self.page == .developer and !developer) return .{};
        return self;
    }

    pub fn heading(self: Selection, labels: model.Labels) [:0]const u8 {
        if (self.page == .ssp) return labels.text(self.topic.?.title());
        if (self.page == .general) if (self.topic) |topic| {
            if (topic != .setup) return labels.text(topic.title());
        };
        return switch (self.page) {
            inline else => |page| labels.text(form.heading(page)),
        };
    }

    pub fn items(self: Selection, a: Allocator) ![]const Item {
        var list: std.ArrayList(Item) = .empty;
        switch (self.page) {
            inline else => |page| {
                inline for (comptime form.sections(page)) |section| {
                    inline for (section.rows) |r| {
                        const kind = switch (r.kind) {
                            .status, .build, .version => continue,
                            .check => "CheckBox",
                            .language, .choice => "Choice",
                            .note => "StaticText",
                            .slider => "Slider",
                            .button, .pair => "Button",
                        };
                        try list.append(a, .{ .key = kind ++ ":" ++ r.id, .caption = @field(lang.Key, r.id) });
                        if (r.other) |other| try list.append(a, .{ .key = "Button:" ++ other, .caption = @field(lang.Key, other) });
                    }
                }
            },
        }
        return list.items;
    }

    pub fn event(self: Selection, a: Allocator, item: Item, labels: model.Labels, encoding: Bytes) !Event {
        const topic = self.topic orelse switch (self.page) {
            .dialogue => Topic.talk,
            .display => Topic.display,
            .developer => Topic.developer,
            .playback => Topic.application,
            .general, .about => Topic.setup,
            .ssp => unreachable,
        };
        const en = model.Labels{ .applying = lang.Code.parse("en").? };
        const heading_text = try captionFor(encoding, self.heading(labels), self.heading(en), @tagName(topic));
        const caption = try captionFor(encoding, labels.text(item.caption), en.text(item.caption), @tagName(item.caption));
        // Never include draft values, file paths, or diagnostic reports.
        return .{
            .id = "OnConfigurationDialogHelp",
            .refs = try a.dupe(?Bytes, &.{ @tagName(topic), heading_text, item.key, caption }),
            .confidential = true,
        };
    }
};

test "SSP settings target preserves the last native page without unlocking Developer" {
    var last = Selection{};
    last = last.request("talk", false);
    try testing.expectEqual(.dialogue, last.page);
    try testing.expectEqual(last, last.request("", false));
    try testing.expectEqual(last, last.request("../../other", true));
    const about = last.request("about", false);
    try testing.expectEqual(.about, about.page);
    try testing.expect(about.topic == null);
    try testing.expectEqual(.display, last.request("display", false).page);
    try testing.expectEqual(.developer, last.request("developer", true).page);
    try testing.expect(last.request("developer", false).page != .developer);
    try testing.expectEqual(.general, last.request("international", false).page);
    const second = last.request("network2", false);
    try testing.expectEqual(.network2, second.topic.?);
    try testing.expectEqualStrings("https://ukatech.shillest.net/ukadoc-ssp/config-conn2.html", second.topic.?.url());
    try testing.expectEqualStrings("https://ukatech.shillest.net/ukadoc-ssp/", urlFor("https://untrusted.invalid"));
}

test "application help addresses program permissions without disclosing the selected mode" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const current = (Selection{}).request("application", false);
    const items = try current.items(a);
    const labels = model.Labels{ .applying = lang.Code.parse("zh-CN").? };
    var mapping = false;
    var mode = false;
    for (items) |item| {
        if (std.mem.eql(u8, item.key, "CheckBox:map_windows_programs")) mapping = true;
        if (!std.mem.eql(u8, item.key, "Choice:program_mode")) continue;
        const event = try current.event(a, item, labels, "UTF-8");
        try testing.expectEqualStrings("application", event.refs[0].?);
        try testing.expectEqualStrings(labels.text(.program_mode), event.refs[3].?);
        try testing.expectEqual(4, event.refs.len);
        mode = true;
    }
    try testing.expect(mode);
    try testing.expectEqual(@import("builtin").os.tag == .linux, mapping);
}

test "Internationalization help addresses both encoding choices without sharing their values" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const current = (Selection{}).request("international", false);
    const items = try current.items(a);
    const labels = model.Labels{ .applying = lang.Code.parse("ja").? };
    inline for (.{ "balloon_encoding", "readme_encoding" }) |id| {
        for (items) |item| {
            if (!std.mem.eql(u8, item.key, "Choice:" ++ id)) continue;
            const event = try current.event(a, item, labels, "UTF-8");
            try testing.expectEqualStrings("international", event.refs[0].?);
            try testing.expectEqualStrings("Choice:" ++ id, event.refs[2].?);
            try testing.expectEqualStrings(labels.text(@field(lang.Key, id)), event.refs[3].?);
            break;
        } else return error.MissingEncodingChoice;
    }
}

test "context help preserves stable dialog and item IDs across recipient charsets" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const current = (Selection{}).request("talk", false);
    const items = try current.items(a);
    const zh = model.Labels{ .applying = lang.Code.parse("zh-CN").? };
    const legacy = try current.event(a, items[0], zh, "Shift_JIS");
    try testing.expectEqualStrings("talk", legacy.refs[0].?);
    try testing.expectEqualStrings("Slider:text_speed", legacy.refs[2].?);
    for (legacy.refs) |ref| {
        try testing.expect(ref.?.len > 0);
        _ = try @import("../charset.zig").encode(a, ref.?, "Shift_JIS");
    }
    try testing.expect(!std.mem.eql(u8, zh.text(.dialogue_heading), legacy.refs[1].?));
    const local = try current.event(a, items[0], zh, "GBK");
    try testing.expectEqualStrings(zh.text(.dialogue_heading), local.refs[1].?);
    try testing.expectEqualStrings(zh.text(.text_speed), local.refs[3].?);
}

test "settings context item carries the actual localized caption without the draft value" {
    var pool = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const current = (Selection{}).request("talk", false);
    const items = try current.items(a);
    const event = try current.event(a, items[0], .{}, "UTF-8");
    try testing.expectEqualStrings("OnConfigurationDialogHelp", event.id);
    try testing.expectEqualStrings("talk", event.refs[0].?);
    try testing.expectEqualStrings(lang.text(.dialogue_heading), event.refs[1].?);
    try testing.expectEqualStrings("Slider:text_speed", event.refs[2].?);
    try testing.expectEqualStrings(lang.text(.text_speed), event.refs[3].?);
    try testing.expect(event.confidential);
}
