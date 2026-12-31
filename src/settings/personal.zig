//! Per-Ghost choices are distinct from defaults, scripts and launch flags.
const std = @import("std");
const t = @import("../live_types.zig");
const Bytes = t.Bytes;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const library = @import("../library.zig");
const same = library.samePath;
const Settings = @import("../settings.zig");
const user = @import("user_info.zig");
const Fallback = @import("../charset.zig").Fallback;
const testing = std.testing;

pub const Position = struct { scope: u32, anchor: ?t.Point = null, drag: ?t.Point = null };
pub const ShellMovement = struct { shell: Bytes, mode: t.Movement };
pub const Dress = struct { shell: Bytes, scope: u32, id: u32, category: Bytes, name: Bytes, selected: bool, clear_category: bool = false };
pub const ShellRender = struct {
    shell: Bytes,
    policy: @import("../surface/model.zig").RenderPolicy,

    pub fn findIn(entries: []const ShellRender, path: Bytes) ?@FieldType(ShellRender, "policy") {
        for (entries) |entry| if (same(entry.shell, path)) return entry.policy;
        return null;
    }
};
pub const Pins = struct {
    topmost: bool = false,
    shell_scale: bool = false,
    balloon_scale: bool = false,
};

pub const Overrides = struct {
    topmost: ?bool = null,
    shell_scale: ?u16 = null,
    balloon_scale: ?u16 = null,

    pub fn pins(self: Overrides) Pins {
        var result: Pins = .{};
        inline for (comptime std.meta.fieldNames(Pins)) |field| {
            @field(result, field) = @field(self, field) != null;
        }
        return result;
    }
};

// The modeless window can outlive menu edits. Commit only the fields the
// user changed; an explicit Reset additionally clears every quick adjustment.
pub const DisplayEdit = struct {
    values: Overrides = .{},
    fields: Pins = .{ .topmost = true, .shell_scale = true, .balloon_scale = true },

    pub fn between(old: Overrides, draft: Overrides, reset: bool) ?DisplayEdit {
        var edit = DisplayEdit{ .values = draft };
        if (reset) return edit;
        inline for (comptime std.meta.fieldNames(Pins)) |field| {
            @field(edit.fields, field) = @field(old, field) != @field(draft, field);
        }
        return if (std.meta.eql(edit.fields, Pins{})) null else edit;
    }

    pub fn updatePins(self: DisplayEdit, pins: *Pins) void {
        inline for (comptime std.meta.fieldNames(Pins)) |field| {
            if (@field(self.fields, field)) @field(pins, field) = @field(self.values, field) != null;
        }
    }

    pub fn advance(self: DisplayEdit, epoch: Revision) Revision {
        var next = epoch;
        inline for (comptime std.meta.fieldNames(Pins)) |field| {
            if (@field(self.fields, field)) @field(next, field) +%= 1;
        }
        return next;
    }
};

pub const Prefix = struct {
    global: Bytes = "",
    individual: Bytes = "",

    pub fn effective(self: Prefix) Bytes {
        return if (self.individual.len != 0) self.individual else self.global;
    }
};

pub const Personal = struct {
    revision: Settings.DisplayRevision = .{},
    shell: Bytes = "",
    balloon: Bytes = "",
    quiet: bool = false,
    talk_window: t.TalkWindow = .{},
    topmost: ?bool = null,
    shell_scale: ?u16 = null,
    balloon_scale: ?u16 = null,
    positions: []const Position = &.{},
    movements: []const ShellMovement = &.{},
    balloon_correction: bool = true,
    dress: []const Dress = &.{},
    shell_render: []const ShellRender = &.{},
    pinned: Pins = .{},
    wine_prefix: Bytes = "",
    baseware_version: Bytes = "",
    talk: t.TalkOptions = .{},
    user_info: ?user.Grant = null,
    web_origins: ?struct { owner: user.Owner, origins: []const Bytes } = null,
    permission_mode: ?@import("../permissions.zig").Mode = null,
    encoding: Bytes = "",

    fn webOriginsFor(self: *const Personal, owner: user.Owner) []const Bytes {
        const grant = self.web_origins orelse return &.{};
        return if (std.meta.eql(grant.owner, owner)) grant.origins else &.{};
    }

    pub fn allowsWebOrigin(self: *const Personal, owner: user.Owner, origin: Bytes) bool {
        for (self.webOriginsFor(owner)) |saved| if (std.mem.eql(u8, saved, origin)) return true;
        return false;
    }

    pub fn movementFor(self: *const Personal, shell: Bytes) t.Movement {
        for (self.movements) |entry| if (same(entry.shell, shell)) return entry.mode;
        return .ghost;
    }

    pub fn overrides(self: Personal) Overrides {
        var result: Overrides = .{};
        inline for (comptime std.meta.fieldNames(Pins)) |field| {
            if (@field(self.pinned, field)) @field(result, field) = @field(self, field);
        }
        return result;
    }

    // A dangling pin must not turn a later quick adjustment into an override.
    fn filterDisplay(self: *Personal) void {
        inline for (.{ "shell_scale", "balloon_scale" }) |field| {
            if (@field(self, field)) |value| {
                const range = Settings.range(@field(Settings.Numeric, field));
                if (value < range.min or value > range.max) @field(self, field) = null;
            }
        }
        self.pinned = self.overrides().pins();
    }

    fn present(self: Personal, comptime field: Bytes) bool {
        const value = @field(self, field);
        return switch (@typeInfo(@TypeOf(value))) {
            .pointer => value.len != 0,
            .optional => value != null,
            else => !std.meta.eql(value, @field(Personal{}, field)),
        };
    }

    fn empty(self: Personal) bool {
        inline for (comptime std.meta.fieldNames(Personal)) |field| {
            if (self.present(field)) return false;
        }
        return true;
    }

    // Keep legacy and menu-only records free of empty overrides.
    pub fn jsonStringify(self: Personal, writer: *std.json.Stringify) !void {
        try writer.beginObject();
        inline for (comptime std.meta.fieldNames(Personal)) |field| {
            if (self.present(field)) {
                try writer.objectField(field);
                try writer.write(@field(self, field));
            }
        }
        try writer.endObject();
    }
};

pub const Change = union(enum) {
    encoding: Fallback,
    shell: Bytes,
    balloon: Bytes,
    quiet: bool,
    talk_window: t.TalkWindow,
    topmost: bool,
    shell_scale: u16,
    balloon_scale: u16,
    position: Position, // null fields are unchanged
    shell_movement: ShellMovement,
    balloon_correction: bool,
    reset_positions,
    reset_shell_positions,
    reset_balloon_positions,
    dress: Dress, // explicit user choice, not dependencies
    talk: t.TalkOptions,
    shell_render: ShellRender,
};

const file_name = ".yassp-ghosts.json";
const permissions: Io.File.Permissions = if (Io.File.Permissions.has_executable_bit) .fromMode(0o600) else .default_file;
const limit = 4 * 1024 * 1024;
const Record = struct { root: Bytes, choices: Personal };
const Revision = Settings.DisplayRevision;

test "permission mode overrides are isolated by Ghost root and survive unrelated edits and moves" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{
        .sub_path = file_name,
        .data =
        \\[{"root":"/ghost/one","choices":{"permission_mode":"restricted","topmost":true}},
        \\ {"root":"/other/ghost/one","choices":{"permission_mode":"ssp"}},
        \\ {"root":"/ghost/two","choices":{"quiet":true}},
        \\ {"root":"/ghost/three","choices":{"permission_mode":null}}]
        ,
        .flags = .{ .permissions = permissions },
    });
    try configure(io, a, base, "/ghost/one", .{}, null);
    try recordBaseware(io, a, base, "/other/ghost/one", "1.0");
    try remember(io, a, base, "/ghost/two", .{ .shell_scale = 125 }, .{});
    const restricted = try load(io, a, base, "/ghost/one", .{});
    try testing.expectEqual(null, restricted.topmost);
    try testing.expectEqual(.restricted, restricted.permission_mode.?);
    try testing.expectEqual(.ssp, (try load(io, a, base, "/other/ghost/one", .{})).permission_mode.?);
    for ([_]Bytes{ "/ghost/two", "/ghost/three", "/ghost/one/sub", "one", "" }) |root|
        try testing.expectEqual(null, (try load(io, a, base, root, .{})).permission_mode);
    try moved(io, a, base, "/ghost/one", "/other/ghost/one", true);
    try testing.expectEqual(.restricted, (try load(io, a, base, "/other/ghost/one", .{})).permission_mode.?);
    try testing.expectEqual(null, (try load(io, a, base, "/ghost/one", .{})).permission_mode);
}

test "invalid Ghost permission modes never become explicit or inherited SSP" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{
        .sub_path = file_name,
        .data =
        \\[{"root":"unknown","choices":{"permission_mode":"unknown"}},
        \\ {"root":"number","choices":{"permission_mode":0}},
        \\ {"root":"ordinal","choices":{"permission_mode":"0"}},
        \\ {"root":"object","choices":{"permission_mode":{"name":"ssp"}}},
        \\ {"root":"duplicate","choices":{"permission_mode":"ssp"}},
        \\ {"root":"duplicate","choices":{"permission_mode":"restricted"}}]
        ,
        .flags = .{ .permissions = permissions },
    });
    try remember(io, a, base, "unknown", .{ .quiet = true }, .{});
    for ([_]Bytes{ "unknown", "number", "ordinal", "object" }) |root|
        try testing.expectEqual(.restricted, (try load(io, a, base, root, .{})).permission_mode.?);
    try testing.expectError(error.InvalidGhostPreferences, load(io, a, base, "duplicate", .{}));
    try testing.expectError(error.InvalidGhostPreferences, recordBaseware(io, a, base, "duplicate", "1.0"));
}

test "web origin grants persist only for the same root and owner without overwriting other choices" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const owner = user.Owner.init(10, "name,One");
    const replacement = user.Owner.init(11, "name,One");
    const first = "https://example.test";
    const second = "http://localhost:8181";
    try testing.expectError(error.InvalidGhostPreferences, grantWebOrigin(io, a, base, "", owner, first));
    try grantWebOrigin(io, a, base, "one", owner, first);
    try grantWebOrigin(io, a, base, "two", owner, second);
    _ = try applyOptions(io, a, base, "one", null, "/wine/one", .{ .owner = owner, .info = .{ .nickname = "Pat" } });
    try grantWebOrigin(io, a, base, "one", owner, second);
    try grantWebOrigin(io, a, base, "one", owner, first);
    try remember(io, a, base, "one", .{ .quiet = true }, .{});

    const one = try load(io, a, base, "one", .{});
    try testing.expect(one.quiet);
    try testing.expectEqualStrings("/wine/one", one.wine_prefix);
    try testing.expectEqualStrings("Pat", one.user_info.?.authorized(owner).?.nickname);
    try testing.expectEqual(2, one.web_origins.?.origins.len);
    try testing.expect(one.allowsWebOrigin(owner, first));
    try testing.expect(one.allowsWebOrigin(owner, second));
    for ([_]Bytes{ "http://example.test", "https://example.test:8443", "https://sub.example.test", "http://localhost" }) |other|
        try testing.expect(!one.allowsWebOrigin(owner, other));
    try testing.expect(!one.allowsWebOrigin(replacement, first));
    try testing.expect(!one.allowsWebOrigin(.init(10, "name,Two"), first));
    const two = try load(io, a, base, "two", .{});
    try testing.expect(!two.allowsWebOrigin(owner, first));
    try testing.expect(two.allowsWebOrigin(owner, second));

    try grantWebOrigin(io, a, base, "one", replacement, second);
    const new = try load(io, a, base, "one", .{});
    try testing.expect(new.allowsWebOrigin(replacement, second));
    try testing.expect(!new.allowsWebOrigin(replacement, first));
}

test "user profile grants stay bound to the selected Ghost and revocation erases the saved fields" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const owner = user.Owner.init(10, "name,One");
    const grant = user.Grant{ .owner = owner, .info = .{ .nickname = "Pat", .full_name = "Private", .birthday = "2000-02-29", .gender = .female } };
    try testing.expectError(error.InvalidGhostPreferences, applyOptions(io, a, base, "", null, null, grant));
    try testing.expect(try applyOptions(io, a, base, "one", null, null, grant));
    try testing.expect(!try applyOptions(io, a, base, "one", .{ .values = .{ .topmost = true } }, null, grant));
    try remember(io, a, base, "one", .{ .shell_scale = 150 }, .{});
    try testing.expect((try load(io, a, base, "two", .{})).user_info == null);
    const saved = (try load(io, a, base, "one", .{})).user_info.?;
    try testing.expectEqualStrings("Pat", saved.authorized(owner).?.nickname);
    try testing.expect(saved.authorized(.init(11, "name,One")) == null);
    try testing.expect(saved.authorized(.init(10, "name,Two")) == null);
    try testing.expect(try applyOptions(io, a, base, "one", null, null, .{ .owner = owner }));
    const revoked = try load(io, a, base, "one", .{});
    try testing.expect(revoked.user_info.?.info == null);
    try testing.expectEqual(true, revoked.topmost);
    try testing.expectEqual(150, revoked.shell_scale);
    const raw = try tmp.dir.readFileAlloc(io, file_name, a, .limited(limit));
    for ([_]Bytes{ "Pat", "Private", "2000-02-29", "female" }) |value| try testing.expect(std.mem.find(u8, raw, value) == null);
}

test "per-Ghost choices survive restart without replacing defaults or other scopes" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const base = try tmp.dir.realPathFileAlloc(io, ".", testing.allocator);
    defer testing.allocator.free(base);
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    for ([_]Change{
        .{ .shell = "shell/red" },
        .{ .balloon = "balloon/blue" },
        .{ .shell_scale = 125 },
        .{ .topmost = false },
        .{ .position = .{ .scope = 9, .anchor = .{ .x = -200, .y = 7 } } },
        .{ .position = .{ .scope = 9, .drag = .{ .x = 50, .y = 15 } } },
        .{ .position = .{ .scope = 1, .anchor = .{ .x = 40 } } },
    }) |edit| try remember(io, a, base, "one", edit, .{});
    try remember(io, a, base, "two", .{ .shell_scale = 75 }, .{});
    _ = memory.reset(.free_all);
    const data = try load(io, a, base, "one", .{});
    try testing.expectEqualStrings("shell/red", data.shell);
    try testing.expectEqualStrings("balloon/blue", data.balloon);
    try testing.expectEqual(125, data.shell_scale.?);
    try testing.expect(!data.topmost.?);
    try testing.expectEqual(-200, data.positions[0].anchor.?.x);
    try testing.expectEqual(15, data.positions[0].drag.?.y);
    try testing.expectEqual(40, data.positions[1].anchor.?.x);
    try testing.expectEqual(75, (try load(io, a, base, "two", .{})).shell_scale.?);
    try testing.expectEqual(null, (try load(io, a, base, "other", .{})).shell_scale);
    const change: Settings.Change = .{ .apply = .{ .music = true, .shell_scale = 110 } };
    const next = change.resolve(.{});
    // A failed global save leaves the previous defaults and overrides intact.
    try testing.expectEqual(75, (try load(io, a, base, "two", (try Settings.load(io, a, base)).display_revision)).shell_scale.?);
    try next.save(io, a, base);
    const revision = (try Settings.load(io, a, base)).display_revision;
    try testing.expectEqual(null, (try load(io, a, base, "two", revision)).shell_scale);
    try testing.expect(!current(.{ .shell_scale = 125 }, .{}, revision));
    try testing.expect(current(.{ .topmost = true }, .{}, revision));
    try remember(io, a, base, "one", .reset_shell_positions, revision);
    const shell_reset = try load(io, a, base, "one", revision);
    try testing.expectEqual(1, shell_reset.positions.len);
    try testing.expectEqual(null, shell_reset.positions[0].anchor);
    try testing.expectEqual(15, shell_reset.positions[0].drag.?.y);
    try remember(io, a, base, "one", .reset_positions, revision);
    const reset = try load(io, a, base, "one", revision);
    try testing.expectEqual(null, reset.shell_scale);
    try testing.expect(!reset.topmost.?);
    try testing.expectEqual(0, reset.positions.len);
}

test "only explicit Ghost overrides survive a change of display defaults" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{
        .sub_path = file_name,
        .data =
        \\[{"root":"old","choices":{"topmost":true,"shell_scale":125}},
        \\ {"root":"one","choices":{"topmost":false,"shell_scale":150,"balloon_scale":95,
        \\ "pinned":{"topmost":true,"shell_scale":true}}}]
        ,
        .flags = .{ .permissions = permissions },
    });
    const changed: Revision = .{ .topmost = 1, .shell_scale = 1, .balloon_scale = 1 };
    const one = try load(io, a, base, "one", changed);
    try testing.expectEqual(false, one.topmost);
    try testing.expectEqual(150, one.shell_scale);
    try testing.expectEqual(null, one.balloon_scale);
    try testing.expectEqual(125, (try load(io, a, base, "old", .{})).shell_scale);
    try testing.expectEqual(null, (try load(io, a, base, "old", changed)).shell_scale);
}

test "stale pins without usable values cannot pin subsequent menu adjustments" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.writeFile(io, .{
        .sub_path = file_name,
        .data =
        \\[{"root":"one","choices":{"shell_scale":301,"balloon_scale":75,
        \\ "pinned":{"topmost":true,"shell_scale":true,"balloon_scale":true}}}]
        ,
        .flags = .{ .permissions = permissions },
    });
    try remember(io, a, base, "one", .{ .topmost = false }, .{});
    try remember(io, a, base, "one", .{ .shell_scale = 100 }, .{});
    const changed = try load(io, a, base, "one", .{ .topmost = 1, .shell_scale = 1, .balloon_scale = 1 });
    try testing.expectEqual(null, changed.topmost);
    try testing.expectEqual(null, changed.shell_scale);
    try testing.expectEqual(75, changed.overrides().balloon_scale);
}

test "Ghost overrides replace quick adjustments and reset without losing unrelated choices" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try remember(io, a, base, "one", .{ .shell = "shell/red" }, .{});
    try remember(io, a, base, "one", .{ .shell_scale = 120 }, .{});
    try configure(io, a, base, "one", .{ .values = .{ .topmost = false, .balloon_scale = 75 } }, "/wine/one");
    const configured = try load(io, a, base, "one", .{});
    try testing.expectEqual(null, configured.shell_scale);
    try testing.expectEqual(false, configured.overrides().topmost);
    try remember(io, a, base, "one", .{ .balloon_scale = 85 }, .{});
    try remember(io, a, base, "one", .{ .shell_scale = 90 }, .{});
    try configure(io, a, base, "one", null, "/wine/new");
    const menu = try load(io, a, base, "one", .{});
    try testing.expectEqual(90, menu.shell_scale);
    try testing.expectEqual(null, menu.overrides().shell_scale);
    const changed = try load(io, a, base, "one", .{ .balloon_scale = 2, .shell_scale = 1 });
    try testing.expectEqual(85, changed.overrides().balloon_scale);
    try testing.expectEqual(null, changed.shell_scale);
    try configure(io, a, base, "one", .{}, null);
    const reset = try load(io, a, base, "one", .{});
    try testing.expectEqual(null, reset.topmost);
    try testing.expectEqual(null, reset.shell_scale);
    try testing.expectEqual(null, reset.balloon_scale);
    try testing.expectEqual(Pins{}, reset.pinned);
    try testing.expectEqualStrings("/wine/new", reset.wine_prefix);
    try testing.expectEqualStrings("shell/red", reset.shell);
}

test "a modeless edit preserves later menu changes and Reset clears unpinned values too" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const original = Overrides{ .shell_scale = 125 };
    try configure(io, a, base, "one", .{ .values = original }, null);
    try remember(io, a, base, "one", .{ .shell_scale = 150 }, .{});
    const revision = Revision{ .topmost = 3 };
    try remember(io, a, base, "one", .{ .topmost = true }, revision);
    const draft = Overrides{ .shell_scale = 125, .balloon_scale = 75 };
    try configure(io, a, base, "one", DisplayEdit.between(original, draft, false), null);
    const merged = try load(io, a, base, "one", revision);
    try testing.expectEqual(true, merged.topmost);
    try testing.expectEqual(150, merged.overrides().shell_scale);
    try testing.expectEqual(75, merged.overrides().balloon_scale);
    try remember(io, a, base, "two", .{ .shell_scale = 160 }, .{});
    try configure(io, a, base, "two", DisplayEdit.between(.{}, .{}, false), null);
    try testing.expectEqual(160, (try load(io, a, base, "two", .{})).shell_scale);
    try configure(io, a, base, "two", DisplayEdit.between(.{}, .{}, true), null);
    try testing.expectEqual(null, (try load(io, a, base, "two", .{})).shell_scale);
}

test "Wine choices follow exact Ghost roots and profile defaults independently" {
    const io = testing.io;
    var first = testing.tmpDir(.{});
    defer first.cleanup();
    var second = testing.tmpDir(.{});
    defer second.cleanup();
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const base = try first.dir.realPathFileAlloc(io, ".", a);
    const other = try second.dir.realPathFileAlloc(io, ".", a);
    try configure(io, a, base, "", null, "/wine/共通");
    try configure(io, a, base, "/ghost/one", null, "/wine/first choice");
    try configure(io, a, base, "/ghost/two", null, "/wine/two");
    try configure(io, a, other, "", null, "/wine/other");
    _ = memory.reset(.retain_capacity);
    const profile = try first.dir.realPathFileAlloc(io, ".", a);
    const alternate = try second.dir.realPathFileAlloc(io, ".", a);
    const one = try prefixFor(io, a, profile, "/ghost/one");
    try testing.expectEqualStrings("/wine/共通", one.global);
    try testing.expectEqualStrings("/wine/first choice", one.effective());
    try testing.expectEqualStrings("", (try prefixFor(io, a, profile, "")).individual);
    for ([_]Bytes{ "", "one", "/ghost/One", "/ghost/one/sub", "/group/ghost/one" }) |root|
        try testing.expectEqualStrings("/wine/共通", (try prefixFor(io, a, profile, root)).effective());
    try testing.expectEqualStrings("/wine/other", (try prefixFor(io, a, alternate, "/ghost/one")).effective());
    try configure(io, a, profile, "/ghost/one", null, "");
    try testing.expectEqualStrings("/wine/共通", (try prefixFor(io, a, profile, "/ghost/one")).effective());
    try configure(io, a, profile, "", null, "");
    try testing.expectEqualStrings("", (try prefixFor(io, a, profile, "/ghost/one")).effective());
    try testing.expectEqualStrings("/wine/two", (try prefixFor(io, a, profile, "/ghost/two")).effective());
}

test "an invalid Wine choice does not commit a partial display edit or change another scope" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try configure(io, a, base, "one", .{ .values = .{ .shell_scale = 110 } }, "/wine/old");
    try configure(io, a, base, "", null, "/wine/global");
    for ([_]Bytes{ "relative", "/wine/../other", "/wine/./a", "/wine//a", "/wine/\x00", "/wine/\n", "/wine/\xff" }) |bad| {
        try testing.expectError(error.InvalidWinePrefix, configure(io, a, base, "one", .{ .values = .{ .shell_scale = 75 } }, bad));
        try testing.expectError(error.InvalidWinePrefix, chooseGlobal(io, a, base, "one", bad));
    }
    try testing.expectEqualStrings("/wine/global", (try prefixFor(io, a, base, "two")).effective());
    const unchanged = try load(io, a, base, "one", .{});
    try testing.expectEqual(110, unchanged.overrides().shell_scale);
    try testing.expectEqualStrings("/wine/old", unchanged.wine_prefix);
    try chooseGlobal(io, a, base, "one", "/wine/replacement");
    try testing.expectEqualStrings("", (try prefixFor(io, a, base, "one")).individual);
    try testing.expectEqualStrings("/wine/replacement", (try prefixFor(io, a, base, "two")).effective());
    try testing.expectEqual(110, (try load(io, a, base, "one", .{})).overrides().shell_scale);
    try tmp.dir.writeFile(io, .{
        .sub_path = file_name,
        .data =
        \\[{"root":"","choices":{"wine_prefix":"/wine/default"}},{"root":"one","choices":{"wine_prefix":"relative"}}]
        ,
        .flags = .{ .permissions = permissions },
    });
    try testing.expectError(error.InvalidWinePrefix, prefixFor(io, a, base, "one"));
    try testing.expectEqualStrings("/wine/default", (try prefixFor(io, a, base, "two")).effective());
}

test "untrusted Ghost preferences cannot provide or re-save Wine paths" {
    if (@import("builtin").os.tag != .linux) return error.SkipZigTest;
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try configure(io, a, base, "", null, "/wine/shared");
    const stat = try tmp.dir.statFile(io, file_name, .{});
    try testing.expectEqual(0, stat.permissions.toMode() & 0o077);
    try tmp.dir.setFilePermissions(io, file_name, .fromMode(0o660), .{});
    try testing.expectError(error.InvalidGhostPreferences, prefixFor(io, a, base, "one"));
    try testing.expectError(error.InvalidGhostPreferences, remember(io, a, base, "one", .{ .topmost = true }, .{}));
    try tmp.dir.setFilePermissions(io, file_name, .fromMode(0o600), .{});
    try tmp.dir.rename(file_name, tmp.dir, "saved", io);
    try tmp.dir.symLink(io, "saved", file_name, .{});
    try testing.expectError(error.InvalidGhostPreferences, prefixFor(io, a, base, ""));
}

test "a new dress choice replays last and another Shell with identical bind IDs stays independent" {
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    var choices: Personal = .{};
    const a = memory.allocator();
    for ([_]Bytes{ "red", "blue", "red", "red" }, [_]u32{ 3, 3, 4, 3 }) |shell, id| {
        try update(a, &choices, .{ .dress = .{ .shell = shell, .scope = 0, .id = id, .category = "hat", .name = "item", .selected = true } });
    }
    try testing.expectEqual(3, choices.dress.len);
    try testing.expectEqualStrings("blue", choices.dress[0].shell);
    try testing.expectEqual(4, choices.dress[1].id);
    try testing.expectEqual(3, choices.dress[2].id);
}

fn records(io: Io, a: Allocator, base: Bytes) ![]Record {
    const dir = try Io.Dir.openDirAbsolute(io, base, .{});
    defer dir.close(io);
    const stat = dir.statFile(io, file_name, .{ .follow_symlinks = false }) catch |err| switch (err) {
        error.FileNotFound => return &.{},
        else => return err,
    };
    if (stat.kind != .file or stat.size > limit) return error.InvalidGhostPreferences;
    const file = try dir.openFile(io, file_name, .{ .follow_symlinks = false });
    defer file.close(io);
    // Check the opened file, not just the directory entry. A menu edit must
    // not make untrusted Wine paths appear trusted by re-saving them as 0600.
    if (@import("builtin").os.tag == .linux) {
        const linux = std.os.linux;
        var info: linux.Statx = undefined;
        const result = linux.statx(file.handle, "", linux.AT.EMPTY_PATH, .{ .UID = true, .MODE = true }, &info);
        if (linux.errno(result) != .SUCCESS or !info.mask.UID or !info.mask.MODE or
            info.uid != linux.geteuid() or info.mode & 0o022 != 0) return error.InvalidGhostPreferences;
    }
    const bytes = try a.alloc(u8, @intCast(stat.size));
    const length = try file.readPositionalAll(io, bytes, 0);
    return std.json.parseFromSliceLeaky([]Record, a, bytes[0..length], .{ .ignore_unknown_fields = true });
}

// The picker supplies canonical POSIX paths. Do not resolve or open anything
// while reading preferences; a missing prefix still identifies the user's choice.
fn validatePrefix(path: Bytes) !void {
    if (path.len == 0) return;
    if (path[0] != '/' or path.len > Io.Dir.max_path_bytes) return error.InvalidWinePrefix;
    const view = std.unicode.Utf8View.init(path) catch return error.InvalidWinePrefix;
    var chars = view.iterator();
    while (chars.nextCodepoint()) |cp| {
        if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f)) return error.InvalidWinePrefix;
    }
    var parts = std.mem.splitScalar(u8, path[1..], '/');
    while (parts.next()) |part| {
        if (part.len == 0 or std.mem.eql(u8, part, ".") or std.mem.eql(u8, part, "..")) return error.InvalidWinePrefix;
    }
}

pub fn prefixFor(io: Io, a: Allocator, base: Bytes, root: Bytes) !Prefix {
    var result: Prefix = .{};
    for (try records(io, a, base)) |record| {
        if (record.root.len == 0) {
            result.global = record.choices.wine_prefix;
        } else if (std.mem.eql(u8, root, record.root)) {
            result.individual = record.choices.wine_prefix;
        }
    }
    try validatePrefix(result.global);
    try validatePrefix(result.individual);
    return result;
}

fn save(io: Io, a: Allocator, base: Bytes, data: []const Record) !void {
    for (data) |record| try validatePrefix(record.choices.wine_prefix);
    const bytes = try std.json.Stringify.valueAlloc(a, data, .{ .emit_null_optional_fields = false });
    if (bytes.len > limit) return error.FileTooBig;
    const dir = try Io.Dir.openDirAbsolute(io, base, .{});
    defer dir.close(io);
    var file = try dir.createFileAtomic(io, file_name, .{
        .replace = true,
        .permissions = permissions,
    });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, bytes);
    try file.replace(io);
}

fn find(data: []const Record, root: Bytes) !?usize {
    var index: ?usize = null;
    for (data, 0..) |record, i| {
        if (!std.mem.eql(u8, record.root, root)) continue;
        // Record order must never decide which permission mode wins.
        if (index != null) return error.InvalidGhostPreferences;
        index = i;
    }
    return index;
}

/// Borrow one profile snapshot for an entire catalog walk, including groups.
pub const Encodings = std.StringHashMapUnmanaged(Fallback);

pub fn encodings(io: Io, scratch: Allocator, base: Bytes) !Encodings {
    const data = records(io, scratch, base) catch |err| switch (err) {
        error.OutOfMemory, error.Canceled => return err,
        // As at launch, unusable or untrusted preferences are not authority
        // to hide otherwise readable packages or change their encoding.
        else => return .empty,
    };
    var result: Encodings = .empty;
    for (data) |record| {
        if (record.root.len == 0 or record.choices.encoding.len == 0) continue;
        const encoding = Fallback.parse(record.choices.encoding) orelse continue;
        try result.put(scratch, record.root, encoding);
    }
    return result;
}

pub fn load(io: Io, a: Allocator, base: Bytes, root: Bytes, revision: Revision) !Personal {
    if (root.len == 0) return .{};
    const data = try records(io, a, base);
    var result = data[try find(data, root) orelse return .{}].choices;
    try validatePrefix(result.wine_prefix);
    inline for (comptime std.meta.fieldNames(Revision)) |field| {
        if (!@field(result.pinned, field) and @field(result.revision, field) != @field(revision, field)) @field(result, field) = null;
    }
    result.filterDisplay();
    if (result.positions.len > t.max_scopes) result.positions = &.{};
    return result;
}

fn update(a: Allocator, choices: *Personal, change: Change) !void {
    switch (change) {
        .encoding => |value| choices.encoding = value.label(),
        inline .shell, .balloon, .quiet, .talk_window, .topmost, .shell_scale, .balloon_scale, .talk, .balloon_correction => |value, tag| @field(choices, @tagName(tag)) = value,
        .shell_movement => |value| {
            var list: std.ArrayList(ShellMovement) = .empty;
            for (choices.movements) |old| {
                if (!same(old.shell, value.shell)) try list.append(a, old);
            }
            if (value.mode != .ghost) try list.append(a, value);
            choices.movements = list.items;
        },
        .reset_positions => choices.positions = &.{},
        .reset_shell_positions, .reset_balloon_positions => {
            var kept: std.ArrayList(Position) = .empty;
            for (choices.positions) |position| {
                const remaining: Position = if (change == .reset_shell_positions)
                    .{ .scope = position.scope, .drag = position.drag orelse continue }
                else
                    .{ .scope = position.scope, .anchor = position.anchor orelse continue };
                try kept.append(a, remaining);
            }
            choices.positions = kept.items;
        },
        .position => |value| {
            const old = choices.positions;
            const idx = for (old, 0..) |part, i| {
                if (part.scope == value.scope) break i;
            } else old.len;
            if (idx >= t.max_scopes) return error.TooManyScopes;
            const positions = try a.alloc(Position, @max(idx + 1, old.len));
            @memcpy(positions[0..old.len], old);
            if (idx == old.len) positions[idx] = .{ .scope = value.scope };
            if (value.anchor) |point| positions[idx].anchor = point;
            if (value.drag) |point| positions[idx].drag = point;
            choices.positions = positions;
        },
        .shell_render => |value| {
            var list: std.ArrayList(ShellRender) = .empty;
            for (choices.shell_render) |existing| {
                if (!same(existing.shell, value.shell)) try list.append(a, existing);
            }
            if (value.policy.defined_only or value.policy.ignore_seriko_move) try list.append(a, value);
            choices.shell_render = list.items;
        },
        .dress => |value| {
            // Replaying in selection order preserves exclusive groups. Values
            // pulled in implicitly by addid are never recorded as user choices.
            var list: std.ArrayList(Dress) = .empty;
            for (choices.dress) |existing| {
                if (existing.scope == value.scope and existing.id == value.id and same(existing.shell, value.shell)) continue;
                try list.append(a, existing);
            }
            try list.append(a, value);
            choices.dress = list.items;
        },
    }
}

fn store(io: Io, a: Allocator, base: Bytes, data: []Record, index: ?usize, record: Record) !void {
    var list = std.ArrayList(Record).fromOwnedSlice(data);
    if (record.choices.empty()) {
        _ = list.orderedRemove(index orelse return);
    } else if (index) |i| {
        data[i] = record;
    } else {
        try list.append(a, record);
    }
    try save(io, a, base, list.items);
}

/// Calls are serialized with settings and Ghost switches by the supervisor.
/// The caller's arena lives only for this command, not the rest of the session.
pub fn remember(io: Io, a: Allocator, base: Bytes, root: Bytes, change: Change, revision: Revision) !void {
    if (root.len == 0) return error.InvalidGhostPreferences;
    const data = try records(io, a, base);
    const index = try find(data, root);
    var choices: Personal = if (index) |i| data[i].choices else .{};
    choices.filterDisplay();
    try update(a, &choices, change);
    switch (change) {
        inline .topmost, .shell_scale, .balloon_scale => |_, tag| @field(choices.revision, @tagName(tag)) = @field(revision, @tagName(tag)),
        else => {},
    }
    try store(io, a, base, data, index, .{ .root = root, .choices = choices });
}

/// Supervisor only, after a successful boot. Re-read the record so a Wine
/// prefix chosen during startup is not replaced by the earlier snapshot.
pub fn recordBaseware(io: Io, a: Allocator, base: Bytes, root: Bytes, version: Bytes) !void {
    if (root.len == 0) return error.InvalidGhostPreferences;
    const data = try records(io, a, base);
    const index = try find(data, root);
    var choices: Personal = if (index) |i| data[i].choices else .{};
    choices.baseware_version = version;
    try store(io, a, base, data, index, .{ .root = root, .choices = choices });
}

/// A supervisor confirmation grants just this canonical origin. Re-read
/// after the dialog so another choice made while it was open survives.
pub fn grantWebOrigin(io: Io, a: Allocator, base: Bytes, root: Bytes, owner: user.Owner, origin: Bytes) !void {
    if (root.len == 0 or origin.len == 0) return error.InvalidGhostPreferences;
    const data = try records(io, a, base);
    const index = try find(data, root);
    var choices: Personal = if (index) |i| data[i].choices else .{};
    if (choices.allowsWebOrigin(owner, origin)) return;
    const old = choices.webOriginsFor(owner);
    const origins = try a.alloc(Bytes, old.len + 1);
    @memcpy(origins[0..old.len], old);
    origins[old.len] = origin;
    choices.web_origins = .{ .owner = owner, .origins = origins };
    try store(io, a, base, data, index, .{ .root = root, .choices = choices });
}

/// Null leaves a section untouched. Only Wine has a global key.
pub fn configure(io: Io, a: Allocator, base: Bytes, root: Bytes, display: ?DisplayEdit, prefix: ?Bytes) !void {
    _ = try applyOptions(io, a, base, root, display, prefix, null);
}

/// Only the supervisor's Ghost settings window can replace a grant. Commit
/// all sections atomically before sending a change to the selected resident.
pub fn applyOptions(io: Io, a: Allocator, base: Bytes, root: Bytes, display: ?DisplayEdit, prefix: ?Bytes, grant: ?user.Grant) !bool {
    if (display == null and prefix == null and grant == null) return false;
    if ((display != null or grant != null) and root.len == 0) return error.InvalidGhostPreferences;
    const data = try records(io, a, base);
    const index = try find(data, root);
    var choices: Personal = if (index) |i| data[i].choices else .{};
    const changed = if (grant) |draft| draft.changed(choices.user_info) else false;
    if (changed) {
        if (grant.?.info) |info| try info.validate();
        choices.user_info = grant;
    } else if (display == null and prefix == null) return false;
    if (display) |edit| {
        edit.updatePins(&choices.pinned);
        inline for (comptime std.meta.fieldNames(Overrides)) |field| {
            if (@field(edit.fields, field)) {
                @field(choices, field) = @field(edit.values, field);
                @field(choices.revision, field) = 0;
            }
        }
    }
    if (prefix) |path| choices.wine_prefix = path;
    try store(io, a, base, data, index, .{ .root = root, .choices = choices });
    return changed;
}

/// One startup decision, one file replacement. A Ghost with a missing
/// override must inherit the chosen default without affecting other Ghosts.
pub fn chooseGlobal(io: Io, a: Allocator, base: Bytes, root: Bytes, path: Bytes) !void {
    var data = std.ArrayList(Record).fromOwnedSlice(try records(io, a, base));
    if (try find(data.items, root)) |i| {
        const choices = &data.items[i].choices;
        choices.wine_prefix = "";
        if (choices.empty()) _ = data.orderedRemove(i);
    }
    try store(io, a, base, data.items, try find(data.items, ""), .{ .root = "", .choices = .{ .wine_prefix = path } });
}

/// A group move changes the installed identity but not the user's choices.
/// Never reattach settings that once belonged to a reused destination.
pub fn moved(io: Io, a: Allocator, base: Bytes, source: Bytes, destination: Bytes, ghost: bool) !void {
    if (source.len == 0 or destination.len == 0) return error.InvalidGhostPreferences;
    const data = try records(io, a, base);
    var changed = false;
    var count: usize = 0;
    for (data) |record| {
        var next = record;
        if (ghost) {
            if (std.mem.eql(u8, record.root, destination)) {
                changed = true;
                continue;
            }
            if (std.mem.eql(u8, record.root, source)) {
                changed = true;
                next.root = destination;
                const balloon = record.choices.balloon;
                if (library.balloonRoot(balloon)) |root| {
                    if (same(root, source)) next.choices.balloon = try std.mem.concat(a, u8, &.{ destination, balloon[root.len..] });
                }
                next.choices.shell = try movedShell(a, source, destination, record.choices.shell);
                const choices = try a.dupe(Dress, record.choices.dress);
                for (choices) |*item| item.shell = try movedShell(a, source, destination, item.shell);
                next.choices.dress = choices;
                const movements = try a.dupe(ShellMovement, record.choices.movements);
                for (movements) |*item| item.shell = try movedShell(a, source, destination, item.shell);
                next.choices.movements = movements;
                const rendering = try a.dupe(ShellRender, record.choices.shell_render);
                for (rendering) |*item| item.shell = try movedShell(a, source, destination, item.shell);
                next.choices.shell_render = rendering;
            }
        } else if (same(record.choices.balloon, source)) {
            next.choices.balloon = destination;
            changed = true;
        } else if (same(record.choices.balloon, destination)) {
            next.choices.balloon = "";
            changed = true;
        }
        data[count] = next;
        count += 1;
    }
    if (changed) try save(io, a, base, data[0..count]);
}

fn movedShell(a: Allocator, source: Bytes, destination: Bytes, shell: Bytes) !Bytes {
    const parent = std.fs.path.dirname(shell) orelse return shell;
    if (!same(std.fs.path.dirname(parent) orelse return shell, source)) return shell;
    return std.fs.path.join(a, &.{ destination, std.fs.path.basename(parent), std.fs.path.basename(shell) });
}

test "moving a Ghost carries its per-Shell selections and forgets a previous occupant" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const from = try std.fs.path.join(a, &.{ base, "ghost", "one" });
    const to = try std.fs.path.join(a, &.{ base, "groups", "A", "ghost", "one" });
    const red = try std.fs.path.join(a, &.{ from, "shell", "red" });
    try remember(io, a, base, to, .{ .topmost = true }, .{});
    try configure(io, a, base, "", null, "/wine/global");
    try configure(io, a, base, to, null, "/wine/previous");
    try configure(io, a, base, from, .{ .values = .{ .balloon_scale = 150 } }, "/wine/source");
    try remember(io, a, base, from, .{ .shell = red }, .{});
    try remember(io, a, base, from, .{ .shell_movement = .{ .shell = red, .mode = .free } }, .{});
    try remember(io, a, base, from, .{ .shell_render = .{ .shell = red, .policy = .{ .defined_only = true } } }, .{});
    try remember(io, a, base, from, .{ .dress = .{ .shell = red, .scope = 0, .id = 1, .category = "cap", .name = "red", .selected = true } }, .{});
    try moved(io, a, base, from, to, true);
    const saved = try load(io, a, base, to, .{});
    try testing.expectEqual(null, saved.topmost);
    try testing.expectEqual(150, saved.overrides().balloon_scale);
    try testing.expectEqualStrings("/wine/source", (try prefixFor(io, a, base, to)).effective());
    try testing.expectEqualStrings("/wine/global", (try prefixFor(io, a, base, from)).effective());
    try testing.expectEqualStrings(try std.fs.path.join(a, &.{ to, "shell", "red" }), saved.shell);
    try testing.expectEqualStrings(saved.shell, saved.dress[0].shell);
    try testing.expectEqual(.free, saved.movementFor(saved.shell));
    try testing.expectEqual(.ghost, saved.movementFor(red));
    try testing.expect(ShellRender.findIn(saved.shell_render, saved.shell).?.defined_only);
    try testing.expectEqualStrings("", (try load(io, a, base, from, .{})).shell);
}

test "a Ghost group move keeps its second private Balloon choice and leaves shared choices alone" {
    const io = testing.io;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var memory = std.heap.ArenaAllocator.init(testing.allocator);
    defer memory.deinit();
    const a = memory.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const join = std.fs.path.join;
    const from = try join(a, &.{ base, "ghost", "one" });
    const to = try join(a, &.{ base, "groups", "A", "ghost", "one" });
    const other = try join(a, &.{ base, "ghost", "two" });
    const shared = try join(a, &.{ base, "balloon", "second" });
    try remember(io, a, base, to, .{ .balloon = try join(a, &.{ to, "Balloon", "first" }) }, .{});
    try remember(io, a, base, from, .{ .balloon = try join(a, &.{ from, "Balloon", "second" }) }, .{});
    try remember(io, a, base, other, .{ .balloon = shared }, .{});
    try moved(io, a, base, from, to, true);
    try testing.expectEqualStrings(try join(a, &.{ to, "Balloon", "second" }), (try load(io, a, base, to, .{})).balloon);
    try testing.expectEqualStrings("", (try load(io, a, base, from, .{})).balloon);
    try testing.expectEqualStrings(shared, (try load(io, a, base, other, .{})).balloon);

    try remember(io, a, base, to, .{ .balloon = shared }, .{});
    try moved(io, a, base, to, from, true);
    try testing.expectEqualStrings(shared, (try load(io, a, base, from, .{})).balloon);
    const grouped = try join(a, &.{ base, "groups", "A", "balloon", "second" });
    try moved(io, a, base, shared, grouped, false);
    try testing.expectEqualStrings(grouped, (try load(io, a, base, from, .{})).balloon);
    try testing.expectEqualStrings(grouped, (try load(io, a, base, other, .{})).balloon);
}

pub fn current(change: Change, sent: Revision, now: Revision) bool {
    return switch (change) {
        inline .topmost, .shell_scale, .balloon_scale => |_, tag| @field(sent, @tagName(tag)) == @field(now, @tagName(tag)),
        else => true,
    };
}
