//! SSP restrictions belong to the resident Ghost, not a single talk. Only
//! user actions consult this policy; trusted script and supervisor actions do not.
const t = @import("../live_types.zig");

pub const Mode = enum {
    normal,
    passive,
    induction,

    pub fn status(self: Mode) t.Bytes {
        return if (self == .normal) "" else @tagName(self);
    }

    pub fn allowsUser(self: Mode, kind: @FieldType(t.Control, "kind")) bool {
        if (self == .normal) return true;
        return switch (kind) {
            // Containers, display preferences, and SSP's communicate box
            // remain usable. The latter is restricted only in Materia.
            .none, .topmost, .shell_scale, .balloon_scale, .reset, .settings, .ghost_options, .communicate => true,
            .close, .quit => self == .induction,
            .leave_dialogue, .force_break, .force_quit => true,
            else => false,
        };
    }

    pub fn deadline(self: Mode, now: u64, duration: ?u64) ?u64 {
        if (self == .passive) return null;
        return now +| (duration orelse return null);
    }
};
