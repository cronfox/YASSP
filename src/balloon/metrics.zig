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
    width: u32,
    height: u32,
    valid: balloon.model.Rect,
    origin: balloon.model.Point,
    vertical: bool,
    step: u32,
    measured: bool,
    char_width: ?u32,

    fn probe(stage: *Stage, scope: u32, requested: u32, fallbacks: []const u32, facing: ?balloon.Facing, measure: bool) !Entry {
        var scratch = std.heap.ArenaAllocator.init(stage.bridge.gpa);
        defer scratch.deinit();
        const a = scratch.allocator();
        const body = try balloon.describeBody(stage.bridge.io, a, stage.info.balloon.path, scope, requested, fallbacks, facing);
        return .{
            .count = body.count,
            .id = body.id,
            .width = body.width,
            .height = body.height,
            .valid = body.geometry.valid,
            .origin = body.geometry.origin,
            .vertical = body.geometry.vertical,
            .step = flow.lineStep(body.font.height),
            .measured = measure,
            .char_width = if (measure) charWidth(a, body.font) catch null else null,
        };
    }

    fn value(self: *const Entry, field: Field, requested_zoom: u32) ?u32 {
        const viewport = flow.Viewport.init(self.valid, self.origin, self.vertical);
        const logical: u32 = switch (field) {
            .count => return self.count,
            .num => return self.id,
            .lines => return viewport.capacity(self.step, false),
            .@"lines.initial" => return viewport.capacity(self.step, true),
            .validwidth => @intCast(self.valid.width()),
            .validheight => @intCast(self.valid.height()),
            .@"validwidth.initial" => @intCast(if (self.vertical) self.origin.x - self.valid.left else self.valid.right - self.origin.x),
            .@"validheight.initial" => @intCast(self.valid.bottom - self.origin.y),
            .@"basepos.x" => @intCast(self.origin.x),
            .@"basepos.y" => @intCast(self.origin.y),
            .char_width => self.char_width orelse return null,
        };
        const zoom = @import("../scene.zig").displayScale(.{ .width = self.width, .height = self.height, .pixels = &.{} }, std.math.clamp(requested_zoom, 25, 400));
        return logical * zoom / 100;
    }
};

fn charWidth(a: std.mem.Allocator, spec: balloon.model.Font) !u32 {
    var face = try Face.init(a, spec);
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
            const editor = if (scope == 0) stage.prompt.editorBalloon(actor.balloon) else null;
            if (field == .num and editor == null and !player.balloonVisible(i)) return std.math.maxInt(u32);
            const requested: u32 = @intCast(editor orelse @max(0, actor.balloon));
            const right: ?bool = switch (stage.bridge.balloon_sides[i].load(.monotonic)) {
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
                        if (field != .char_width or entry.measured) return entry.value(field, stage.display.balloon_scale);
                    } else return if (field == .count) 0 else null;
                }
            }
            const facing = balloon.Facing.resolve(stage.outfit.descriptor, stage.g.balloon_descriptor, scope, policy, right);
            const entry = Entry.probe(stage, scope, requested, actor.balloon_fallbacks.items, facing, field == .char_width) catch |err| switch (err) {
                error.BalloonNotFound => null,
                else => return null,
            };
            self.slots[i] = .{ .requested = requested, .fallback_revision = actor.fallback_revision, .alignment = policy.alignment, .right = right, .entry = entry };
            return if (entry) |*e| e.value(field, stage.display.balloon_scale) else if (field == .count) 0 else null;
        }
        return null;
    }
};
