//! Runtime queries in displayed pixels. The page is laid out before scaling,
//! so zoom changes coordinates and character widths, not the number of rows.
const std = @import("std");
const t = @import("../live_types.zig");
const balloon = @import("../balloon.zig");
const flow = @import("flow.zig");
const Face = @import("font.zig").Face;
const Stage = @import("../stage.zig").Stage;

const Field = enum {
    count,
    num,
    vertical,
    scaling,
    validwidth,
    @"validwidth.initial",
    validheight,
    @"validheight.initial",
    lines,
    @"lines.initial",
    @"basepos.x",
    @"basepos.y",
    char_width,
};

// Keep only numbers. No font handles, descriptors or catalog strings survive
// the scratch arena, and a missing font cannot disable geometry queries.
const Entry = struct {
    count: u32,
    id: u32,
    extent: u32,
    valid: balloon.model.Rect,
    origin: balloon.model.Point,
    vertical: bool,
    dpi: u32,
    step: u32,
    measured: bool,
    char_width: ?u32,

    fn probe(stage: *Stage, scope: u32, requested: u32, fallbacks: []const u32, facing: ?balloon.Facing, measure: bool) !Entry {
        var scratch = std.heap.ArenaAllocator.init(stage.bridge.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const body = try balloon.describeBody(stage.bridge.io, a, stage.info.balloon.path, scope, requested, fallbacks, facing);
        // Both vertical backends use fixed, font-height cells (including
        // sideways Latin). No file or native font lookup is needed for them.
        const char_width: ?u32 = if (body.geometry.vertical)
            body.font.height / 2
        else if (measure)
            charWidth(stage.bridge.io, a, stage.info.balloon.path, body.font) catch null
        else
            null;
        return .{
            .count = body.count,
            .id = body.id,
            .extent = @max(body.width, body.height),
            .valid = body.geometry.valid,
            .origin = body.geometry.origin,
            .vertical = body.geometry.vertical,
            .dpi = body.geometry.dpi,
            .step = flow.lineStep(body.font.height),
            .measured = measure or body.geometry.vertical,
            .char_width = char_width,
        };
    }

    fn zoom(self: *const Entry, stage: *const Stage, displayed: u32) u32 {
        // Cache layout, not the display scale: a monitor change need not
        // invalidate the selected image, its sidecar or its measured font.
        const user = std.math.clamp(stage.display.balloon_scale, 25, 400);
        const requested = balloon.geometry.displayPercent(user, stage.bridge.display_dpi.load(.monotonic), self.dpi);
        const extent = if (displayed == 0) self.extent else displayed;
        return @import("../scene.zig").displayScale(.{ .width = extent, .height = extent, .pixels = &.{} }, requested);
    }

    fn value(self: *const Entry, field: Field, stage: *const Stage, displayed: u32) ?u32 {
        const logical: u32 = switch (field) {
            .count => return self.count,
            .num => return self.id,
            .vertical => return @intFromBool(self.vertical),
            .scaling => return self.zoom(stage, displayed),
            .lines, .@"lines.initial" => {
                const viewport = flow.Viewport.init(self.valid, self.origin, self.vertical);
                return viewport.capacity(self.step, field == .@"lines.initial");
            },
            .validwidth => @intCast(self.valid.width()),
            .validheight => @intCast(self.valid.height()),
            .@"validwidth.initial" => @intCast(if (self.vertical) self.origin.x - self.valid.left else self.valid.right - self.origin.x),
            .@"validheight.initial" => @intCast(self.valid.bottom - self.origin.y),
            .@"basepos.x" => @intCast(self.origin.x),
            .@"basepos.y" => @intCast(self.origin.y),
            .char_width => self.char_width orelse return null,
        };
        return logical * self.zoom(stage, displayed) / 100;
    }
};

fn charWidth(io: std.Io, a: std.mem.Allocator, dir: t.Bytes, spec: balloon.model.Font) !u32 {
    var files: @import("font_files.zig") = .{};
    defer files.deinit();
    try files.loadBalloon(io, a, dir, &.{spec.name});
    var font = spec;
    font.name = try files.families(a, spec.name);
    if (font.name.len == 0) font.name = (balloon.model.Font{}).name;
    if (files.len != 0) font.files = &files;
    var face = try Face.init(a, font);
    defer face.deinit();
    // Measure separately: kerning in a shaped alphabet would skew the mean.
    const alphabet = "ABCDEFGHIJKLMNOPQRSTUVWXYZ";
    var total: u32 = 0;
    var fixed = true;
    for (0..alphabet.len) |i| {
        const width = try face.measure(alphabet[i..][0..1]);
        if (total != i * width) fixed = false;
        total += width;
    }
    const count: u32 = alphabet.len;
    return if (fixed) spec.height / 2 else (total + count / 2) / count;
}

const Slot = struct {
    requested: u32,
    fallback_revision: u64,
    alignment: @FieldType(t.BalloonPosition, "alignment"),
    right: ?bool,
    entry: ?Entry,
};

pub const Cache = struct {
    slots: [t.max_scopes]?Slot = @splat(null),

    pub fn read(self: *Cache, stage: *Stage, scope: u32, name: t.Bytes) ?u32 {
        const field = std.meta.stringToEnum(Field, name) orelse return null;
        const player = &stage.player;
        for (player.scopes[0..player.count], 0..) |*actor, i| {
            if (actor.id != scope) continue;
            const editor = if (scope == stage.prompt.scope) stage.prompt.editorBalloon(actor.balloon) else null;
            if (field == .num and editor == null and !player.balloonVisible(i)) return std.math.maxInt(u32);
            const requested: u32 = @intCast(editor orelse @max(0, actor.balloon));
            // Outside decorations and stacked editors can reach the 4096px
            // cap before the background alone. Do not reuse an older frame.
            const view = stage.bridge.balloon_views[i].load(.monotonic);
            // ValueNotify can publish while playback (and its revision) is idle.
            const displayed = if (view.frame == stage.balloon_frame and !stage.dirty) view.extent else 0;
            const right: ?bool = switch (view.side) {
                .auto => null,
                .left => false,
                .right => true,
            };
            const policy = actor.balloon_position;
            if (self.slots[i]) |*slot| {
                if (slot.requested == requested and slot.fallback_revision == actor.fallback_revision and
                    slot.alignment == policy.alignment and slot.right == right)
                {
                    if (slot.entry) |*entry| {
                        if (field != .char_width or entry.measured) return entry.value(field, stage, displayed);
                    } else return if (field == .count) 0 else null;
                }
            }
            const facing = balloon.Facing.resolve(stage.outfit.descriptor, stage.g.balloon_descriptor, scope, policy, right);
            const entry = Entry.probe(stage, scope, requested, actor.balloon_fallbacks.items, facing, field == .char_width) catch |err| switch (err) {
                error.BalloonNotFound => null,
                else => return null,
            };
            self.slots[i] = .{ .requested = requested, .fallback_revision = actor.fallback_revision, .alignment = policy.alignment, .right = right, .entry = entry };
            return if (entry) |*e| e.value(field, stage, displayed) else if (field == .count) 0 else null;
        }
        return null;
    }
};
