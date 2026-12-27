//! Per-scope SakuraScript marker settings. A span retains the settings from
//! when it was emitted; the active Balloon supplies the actual defaults later.
const std = @import("std");
const colors = @import("font_color.zig");
const paint = @import("../balloon/paint.zig");
const Bytes = []const u8;
const eq = std.mem.eql;

pub const Marker = struct {
    shape: enum { default, none, square, underline, @"square+underline" } = .default,
    brush: colors.Color = .default,
    pen: colors.Color = .default,
    ink: colors.Color = .default,
    // Only canonical, static ROP names are retained, never token bytes.
    method: ?Bytes = null,

    fn set(self: *Marker, attribute: Bytes, args: []const Bytes) bool {
        if (eq(u8, attribute, "style")) {
            if (args.len != 1) return false;
            self.shape = std.meta.stringToEnum(@TypeOf(self.shape), args[0]) orelse return false;
        } else if (eq(u8, attribute, "method")) {
            if (args.len != 1) return false;
            self.method = if (eq(u8, args[0], "default")) null else paint.blendName(args[0]) orelse return false;
        } else {
            const value = colors.parse(args) orelse return false;
            if (eq(u8, attribute, "fontcolor")) {
                self.ink = value;
                return true;
            }
            // These palette references are defined only for link text.
            switch (value) {
                .@"default.cursor", .@"default.cursornotselect", .@"default.plain" => return false,
                else => {},
            }
            if (eq(u8, attribute, "pencolor")) {
                self.pen = value;
            } else if (eq(u8, attribute, "brushcolor") or eq(u8, attribute, "color")) {
                self.brush = value;
            } else return false;
        }
        return true;
    }
};

pub const Palette = struct {
    cursor: Marker = .{},
    cursornotselect: Marker = .{},
    anchor: Marker = .{},
    anchornotselect: Marker = .{},
    anchorvisited: Marker = .{},
    anchor_ink: colors.Color = .default,

    fn set(self: *Palette, key: Bytes, args: []const Bytes) bool {
        if (eq(u8, key, "anchor.font.color")) {
            self.anchor_ink = colors.parse(args) orelse return false;
            return true;
        }
        inline for (.{ "cursornotselect", "anchornotselect", "anchorvisited", "cursor", "anchor" }) |prefix| {
            if (std.mem.cutPrefix(u8, key, prefix)) |attribute| return @field(self, prefix).set(attribute, args);
        }
        return false;
    }
};

pub const State = struct {
    current: Palette = .{},
    frozen: ?*const Palette = null,
    changed: bool = false,

    pub fn set(self: *State, key: Bytes, args: []const Bytes) void {
        if (self.current.set(key, args)) self.changed = true;
    }

    /// Multiple commands before a label cost one snapshot, shared by all
    /// subsequent link runs until an actual style change.
    pub fn snapshot(self: *State, arena: *std.heap.ArenaAllocator, limit: usize) !?*const Palette {
        if (!self.changed) return self.frozen;
        if (std.meta.eql(self.current, Palette{})) {
            self.frozen = null;
        } else if (self.frozen == null or !std.meta.eql(self.current, self.frozen.?.*)) {
            if (arena.queryCapacity() > limit) return error.ScriptLimit;
            const owned = try arena.allocator().create(Palette);
            owned.* = self.current;
            self.frozen = owned;
        }
        self.changed = false;
        return self.frozen;
    }
};
