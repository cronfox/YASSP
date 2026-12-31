const std = @import("std");
const model = @import("model.zig");
const collision = @import("collision.zig");
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const testing = std.testing;
const eq = std.ascii.eqlIgnoreCase;

/// Files are already decoded and in filename order. The model borrows their
/// strings and shares immutable slices between surfaces with identical blocks.
/// Allocate the model in the caller's shell arena.
pub fn parse(allocator: Allocator, files: []const model.File, image_ids: []const u32) !model.Shell {
    var scratch = std.heap.ArenaAllocator.init(allocator);
    defer scratch.deinit();
    const temp = scratch.allocator();
    var index: Index = .{ .temp = temp };
    var shell: model.Shell = .{};
    var aliases: std.ArrayList(model.Shell.Alias) = .empty;
    for (image_ids) |id| try index.ids.put(temp, id, &index.root);

    for (files) |file| {
        const text = std.mem.cutPrefix(u8, file.text, "\xef\xbb\xbf") orelse file.text;
        var blocks: Blocks = .{ .text = text };
        var settings: Settings = .{};
        while (blocks.next()) |block| {
            if (eq(block.header, "descript")) {
                try settings.read(block.body);
            } else if (std.mem.cutScalar(u8, block.header, '.')) |parts| {
                const scope = scopeOf(parts[0]) orelse continue;
                if (eq(parts[1], "tooltips") or eq(parts[1], "cursor")) {
                    try shell.pointer.read(allocator, scope, eq(parts[1], "tooltips"), block.body);
                } else if (eq(parts[1], "collisionoption")) {
                    try readOptions(allocator, &shell, scope, block.body);
                } else if (eq(parts[1], "surface.alias")) {
                    var lines = std.mem.tokenizeAny(u8, block.body, "\r\n");
                    while (lines.next()) |line| {
                        const key, const value = std.mem.cutScalar(u8, line, ',') orelse continue;
                        const list = trim(value);
                        if (list.len < 3 or list[0] != '[' or list[list.len - 1] != ']') continue;
                        try aliases.append(allocator, .{ .scope = scope, .name = trim(key), .candidates = list[1 .. list.len - 1] });
                    }
                }
            }
        }
        blocks = .{ .text = text };
        while (blocks.next()) |block| {
            const suffix = cutKeyword(block.header, "surface") orelse continue;
            const append = cutKeyword(suffix, ".append");
            const selector = trim(append orelse suffix);
            if (selector.len == 0 or (!std.ascii.isDigit(selector[0]) and selector[0] != '!')) continue;
            const patch = try temp.create(Patch);
            patch.* = .{
                .body = block.body,
                .settings = settings,
                // Charge both long lines and many short record-producing lines.
                .work = @sizeOf(*Patch) + block.body.len + block.lines * @sizeOf(model.Element),
            };
            try index.select(selector, append != null, patch);
        }
    }

    // Preflight every distinct *final* history before allocating any of its
    // records. Identical histories compile only once, even over a large range.
    var histories = index.ids.valueIterator();
    while (histories.next()) |slot| {
        try index.charge(slot.*.work);
        slot.*.work = 0;
    }

    shell.aliases = aliases.items;
    try shell.surfaces.ensureTotalCapacity(allocator, index.ids.count());
    var draft: Draft = .{ .temp = temp, .allocator = allocator };
    var it = index.ids.iterator();
    while (it.next()) |entry| {
        const group = entry.value_ptr.*;
        if (group.result == null) group.result = try draft.compile(group);
        var surface = group.result.?;
        surface.id = entry.key_ptr.*;
        surface.defined = group.patch != null;
        shell.surfaces.putAssumeCapacityNoClobber(surface.id, surface);
        if (surface.name) |name| {
            const named = try shell.names.getOrPut(allocator, name);
            if (named.found_existing) return error.DuplicateSurfaceName;
            named.value_ptr.* = surface.id;
        }
    }
    return shell;
}

/// Apply the same selector grammar as a surface block, restricted to the
/// installed shell's IDs. An explicit empty selection never implies "all".
pub fn exportIds(a: Allocator, shell: *const model.Shell, selector: Bytes) ![]u32 {
    const all = std.mem.eql(u8, selector, "__system_surface_all__");
    const defined = std.mem.eql(u8, selector, "__system_surface_defined__");
    var ids: std.ArrayList(u32) = .empty;
    var surfaces = shell.surfaces.valueIterator();
    if (all or defined) {
        while (surfaces.next()) |s| if (all or s.defined) {
            try ids.append(a, s.id);
        };
    } else {
        var index: Index = .{ .temp = a };
        while (surfaces.next()) |s| try index.ids.put(a, s.id, &index.root);
        const patch: Patch = .{ .body = "", .settings = .{}, .work = 0 };
        try index.select(selector, true, &patch);
        var it = index.ids.iterator();
        while (it.next()) |entry| if (entry.value_ptr.*.patch != null) {
            try ids.append(a, entry.key_ptr.*);
        };
    }
    std.mem.sortUnstable(u32, ids.items, {}, std.sort.asc(u32));
    return ids.items;
}

fn scopeOf(prefix: Bytes) ?u32 {
    if (eq(prefix, "sakura")) return 0;
    if (eq(prefix, "kero")) return 1;
    const digits = cutKeyword(prefix, "char") orelse return null;
    for (digits) |digit| if (!std.ascii.isDigit(digit)) return null;
    return number(u32, digits) catch null;
}

fn readOptions(arena: Allocator, shell: *model.Shell, scope: u32, body: Bytes) !void {
    var lines = std.mem.tokenizeAny(u8, body, "\r\n");
    while (lines.next()) |line| {
        const key, const value = std.mem.cutScalar(u8, line, ',') orelse continue;
        const field = trim(key);
        const name = trim(value);
        if (name.len == 0) continue;
        const drag = cutKeyword(field, "nodrag");
        const digits = drag orelse cutKeyword(field, "nocontextmenu") orelse continue;
        try shell.collision_options.put(arena, .{
            .scope = scope,
            .id = number(u32, digits) catch continue,
            .kind = if (drag != null) .nodrag else .nocontextmenu,
        }, name);
    }
}

// Shell keywords are ASCII case-insensitive. Keep names, paths and other
// data as borrowed slices of the original spelling.
fn cutKeyword(text: Bytes, keyword: Bytes) ?Bytes {
    if (!std.ascii.startsWithIgnoreCase(text, keyword)) return null;
    return text[keyword.len..];
}

fn trim(text: Bytes) Bytes {
    return std.mem.trim(u8, text, " \t\r");
}

fn number(comptime T: type, text: Bytes) !T {
    if (std.mem.findScalar(u8, text, '_') != null) return error.InvalidNumber;
    return std.fmt.parseInt(T, text, 10) catch return error.InvalidNumber;
}

const Blocks = struct {
    text: Bytes,
    const Block = struct { header: Bytes, body: Bytes, lines: u64 };

    fn next(self: *Blocks) ?Block {
        var lines = std.mem.tokenizeAny(u8, self.text, "\r\n");
        var header: Bytes = "";
        while (lines.next()) |raw| {
            const line = trim(raw);
            if (line.len == 0 or std.mem.startsWith(u8, line, "//")) continue;
            if (!eq(line, "{")) {
                header = line;
                continue;
            }
            const start = lines.index;
            var count: u64 = 0;
            while (lines.next()) |inner| : (count += 1) {
                if (!eq(trim(inner), "}")) continue;
                const body = self.text[start .. lines.index - inner.len];
                self.text = self.text[lines.index..];
                return .{ .header = header, .body = body, .lines = count };
            }
        }
        return null;
    }
};

const Settings = struct {
    modern: bool = false,
    ascend: bool = false,
    collision_order: model.Collision.Order = .none,

    fn read(self: *Settings, body: Bytes) !void {
        var lines = std.mem.tokenizeAny(u8, body, "\r\n");
        while (lines.next()) |line| {
            const key, const value = std.mem.cutScalar(u8, line, ',') orelse continue;
            if (eq(trim(key), "version")) {
                self.modern = switch (try number(u32, trim(value))) {
                    0 => false,
                    1 => true,
                    else => return error.UnsupportedSerikoVersion,
                };
            } else if (eq(trim(key), "animation-sort")) {
                self.ascend = eq(trim(value), "ascend");
            } else if (eq(trim(key), "collision-sort")) {
                const Order = std.StaticStringMapWithEql(model.Collision.Order, eq);
                self.collision_order = Order.initEnum().get(trim(value)) orelse .none;
            }
        }
    }
};

const Patch = struct {
    body: Bytes,
    settings: Settings,
    work: u64,
};

// A selector can assign one definition to many IDs. Keep the history shared
// until all appends are known; a later append to a subset forks that history.
const Group = struct {
    prev: ?*Group = null,
    patch: ?*const Patch = null,
    next: ?*Group = null,
    result: ?model.Surface = null,
    work: u64 = 0,

    fn extend(self: *Group, index: *Index, patch: *const Patch) !*Group {
        if (self.next) |child| {
            if (child.patch == patch) return child;
        }
        try index.charge(@sizeOf(Group));
        const child = try index.temp.create(Group);
        child.* = .{ .prev = self, .patch = patch, .work = self.work +| patch.work };
        self.next = child;
        return child;
    }
};

const Index = struct {
    temp: Allocator,
    root: Group = .{},
    ids: std.AutoHashMapUnmanaged(u32, *Group) = .empty,
    events: std.ArrayList(Event) = .empty,

    // Aggregate work in byte-equivalents: selector visits, new histories,
    // and the bytes and records replayed when compiling unique surfaces.
    remaining: u64 = 128 * 1024 * 1024,

    fn charge(self: *Index, work: u64) !void {
        if (work > self.remaining) return error.SurfaceExpansionLimit;
        self.remaining -= work;
    }

    // Bound materialized IDs, not their numeric values. Append does not
    // materialize anything and can safely span the entire u32 domain.
    const limit = 1 << 18;
    const Event = struct {
        pos: u64,
        include: isize,
        exclude: isize,

        fn before(_: void, a: Event, b: Event) bool {
            return a.pos < b.pos;
        }
    };

    fn select(self: *Index, selector: Bytes, append: bool, patch: *const Patch) !void {
        self.events.clearRetainingCapacity();
        // Shell authors also use a final comma as a list terminator.
        var tokens = std.mem.tokenizeScalar(u8, selector, ',');
        while (tokens.next()) |token| {
            const negative = std.mem.cutPrefix(u8, trim(token), "!");
            const value = trim(negative orelse token);
            const ids = cutKeyword(value, "surface") orelse value;
            const range = std.mem.cutScalar(u8, ids, '-');
            const lo = try number(u32, trim(if (range) |r| r[0] else ids));
            const hi = if (range) |r| try number(u32, trim(r[1])) else lo;
            if (hi < lo) return error.InvalidSurfaceRange;
            const incl: isize = @intFromBool(negative == null);
            const excl: isize = 1 - incl;
            try self.events.append(self.temp, .{ .pos = lo, .include = incl, .exclude = excl });
            try self.events.append(self.temp, .{ .pos = @as(u64, hi) + 1, .include = -incl, .exclude = -excl });
        }
        // Sweep half-open ranges so ! wins even over later inclusions, and
        // neither overlaps nor large excluded gaps cost per-ID work.
        std.mem.sortUnstable(Event, self.events.items, {}, Event.before);
        var include: isize = 0;
        var exclude: isize = 0;
        var start: u64 = 0;
        for (self.events.items) |event| {
            if (start < event.pos and include > 0 and exclude == 0)
                try self.apply(start, event.pos, append, patch);
            include += event.include;
            exclude += event.exclude;
            start = event.pos;
        }
    }

    fn apply(self: *Index, start: u64, end: u64, append: bool, patch: *const Patch) !void {
        const visits = if (append) @min(end - start, self.ids.count()) else end - start;
        if (visits > limit) return error.TooManySurfaces;
        try self.charge(visits * @sizeOf(*Group));
        if (append and end - start > self.ids.count()) {
            var it = self.ids.iterator();
            while (it.next()) |entry| {
                if (entry.key_ptr.* >= start and entry.key_ptr.* < end)
                    entry.value_ptr.* = try entry.value_ptr.*.extend(self, patch);
            }
            return;
        }
        var cursor = start;
        while (cursor < end) : (cursor += 1) {
            const id: u32 = @intCast(cursor);
            const slot = if (append)
                self.ids.getPtr(id) orelse continue
            else
                (try self.ids.getOrPutValue(self.temp, id, &self.root)).value_ptr;
            if (self.ids.count() > limit) return error.TooManySurfaces;
            slot.* = try slot.*.extend(self, patch);
        }
    }
};

// Reserve both final slices once per distinct history. Ordered definitions
// stream straight into them, without an ID index or per-animation allocation.
const Animations = struct {
    records: std.ArrayList(model.Animation),
    patterns: []model.Pattern,
    current: Slot = .{},
    slots: ?*Slots = null,

    const Slot = struct {
        animation: ?*model.Animation = null,
        next: usize = 0,
    };
    const Slots = std.AutoHashMapUnmanaged(u32, Slot);

    fn init(draft: *Draft) !Animations {
        var count: usize = 0;
        var patterns: usize = 0;
        var last: ?u32 = null;
        var grouped = true;
        for (draft.patches.items) |patch| {
            var lines = std.mem.tokenizeAny(u8, patch.body, "\r\n");
            while (lines.next()) |line| {
                const key, _ = std.mem.cutScalar(u8, line, ',') orelse continue;
                const anim = animationKey(trim(key)) orelse continue;
                if (eq(anim.field, "interval")) {
                    if (last != null and last.? >= anim.id) grouped = false;
                    last = anim.id;
                    count += 1;
                } else if (!std.ascii.startsWithIgnoreCase(anim.field, "collision")) {
                    if (last != anim.id) grouped = false;
                    if (anim.pattern_id != null) patterns += 1;
                }
            }
        }
        var result: Animations = .{
            .records = .initBuffer(try draft.allocator.alloc(model.Animation, count)),
            .patterns = try draft.allocator.alloc(model.Pattern, patterns),
        };
        if (grouped) return result;

        // An append can resume any earlier animation. Count its complete
        // run up front, but expose the interval only when replay reaches it.
        const slots = &draft.slots;
        slots.clearRetainingCapacity();
        try slots.ensureTotalCapacity(draft.temp, @intCast(count));
        for (draft.patches.items) |patch| {
            var lines = std.mem.tokenizeAny(u8, patch.body, "\r\n");
            while (lines.next()) |line| {
                const key, _ = std.mem.cutScalar(u8, line, ',') orelse continue;
                const anim = animationKey(trim(key)) orelse continue;
                if (eq(anim.field, "interval")) {
                    const entry = slots.getOrPutAssumeCapacity(anim.id);
                    if (!entry.found_existing) entry.value_ptr.* = .{};
                } else if (anim.pattern_id != null) {
                    if (slots.getPtr(anim.id)) |slot| slot.next += 1;
                }
            }
        }
        result.slots = slots;
        return result;
    }

    fn add(self: *Animations, anim: AnimationKey, value: Bytes, ascend: bool) !void {
        const slot = if (self.slots) |slots| slots.getPtr(anim.id) orelse return error.MissingInterval else &self.current;
        if (eq(anim.field, "interval")) {
            if (value.len == 0) return error.MissingInterval;
            if (self.slots != null) {
                if (slot.animation != null) return error.DuplicateAnimation;
                // Turn the pre-count into a write cursor in declaration order.
                const count = slot.next;
                slot.next = self.current.next;
                self.current.next += count;
            }
            const animation = self.records.addOneAssumeCapacity();
            animation.* = .{ .id = anim.id, .interval = value, .ascend = ascend };
            slot.animation = animation;
            return;
        }
        const animation = slot.animation orelse return error.MissingInterval;
        if (eq(anim.field, "name")) {
            animation.name = value;
        } else if (eq(anim.field, "option")) {
            const options = if (std.mem.cutScalar(u8, value, ',')) |pair| pair[0] else value;
            var parts = std.mem.tokenizeScalar(u8, options, '+');
            while (parts.next()) |option| {
                if (eq(trim(option), "background")) animation.background = true;
            }
        } else {
            const start = slot.next - animation.patterns.len;
            self.patterns[slot.next] = try pattern(anim.pattern_id.?, value, anim.modern);
            slot.next += 1;
            animation.patterns = self.patterns[start..slot.next];
        }
    }
};

const Draft = struct {
    allocator: Allocator,
    temp: Allocator,
    patches: std.ArrayList(*const Patch) = .empty,
    slots: Animations.Slots = .empty,
    animation_hits: std.AutoHashMapUnmanaged(u32, collision.Draft) = .empty,

    fn compile(self: *Draft, group: *const Group) !model.Surface {
        self.animation_hits.clearRetainingCapacity();
        var hits: collision.Draft = .{};
        self.patches.clearRetainingCapacity();
        var part = group;
        while (part.patch) |patch| {
            try self.patches.append(self.temp, patch);
            part = part.prev.?;
        }
        std.mem.reverse(*const Patch, self.patches.items);
        var animations = try Animations.init(self);
        var surface: model.Surface = .{ .id = 0 };
        var elements: std.ArrayList(model.Element) = .empty;
        var offsets: std.ArrayList(model.BalloonOffset) = .empty;
        for (self.patches.items) |patch| {
            var lines = std.mem.tokenizeAny(u8, patch.body, "\r\n");
            while (lines.next()) |line| {
                const left, const right = std.mem.cutScalar(u8, line, ',') orelse continue;
                const key = trim(left);
                const value = trim(right);
                if (eq(key, "name")) {
                    if (value.len != 0) surface.name = value;
                } else if (eq(key, "point.basepos.x")) {
                    surface.base_x = number(i32, value) catch continue;
                } else if (eq(key, "point.basepos.y")) {
                    surface.base_y = number(i32, value) catch continue;
                } else if (cutKeyword(key, "element")) |suffix| {
                    const id = number(u32, suffix) catch continue;
                    try elements.append(self.allocator, try element(id, value));
                } else if (cutKeyword(key, "collision")) |suffix| {
                    try hits.addSuffix(self.allocator, self.temp, suffix, value, patch.settings.collision_order);
                } else if (animationKey(key)) |anim| {
                    // Collision extensions can precede the interval or arrive
                    // in a separate append; never invent an animation for one.
                    if (cutKeyword(anim.field, "collision")) |suffix| {
                        const draft = (try self.animation_hits.getOrPutValue(self.temp, anim.id, .{})).value_ptr;
                        try draft.addSuffix(self.allocator, self.temp, suffix, value, patch.settings.collision_order);
                        continue;
                    }
                    if (anim.modern != patch.settings.modern) return error.SerikoVersionMismatch;
                    try animations.add(anim, value, patch.settings.ascend);
                } else if (BalloonField.parse(key)) |field| {
                    if (field.offset(value)) |offset| try offsets.append(self.allocator, offset);
                }
            }
        }

        surface.balloon_offsets = offsets.items;
        surface.collisions = hits.finish();
        if (!orderedUnique(model.Element, elements.items)) return error.DuplicateElement;
        surface.elements = elements.items;
        const items = animations.records.items;
        if (items.len != 0) surface.ascend = items[0].ascend.?;
        var patterns = animations.patterns;
        for (items) |*animation| {
            const len = animation.patterns.len;
            if (len == 0) return error.MissingPattern;
            if (!orderedUnique(model.Pattern, patterns[0..len])) return error.DuplicatePattern;
            patterns = patterns[len..];
            if (self.animation_hits.count() != 0) {
                if (self.animation_hits.getPtr(animation.id)) |draft| animation.collisions = draft.finish();
            }
        }
        if (animations.slots != null and !orderedUnique(model.Animation, items)) return error.DuplicateAnimation;
        surface.animations = items;
        return surface;
    }
};

fn byId(comptime T: type) fn (void, T, T) bool {
    return struct {
        fn less(_: void, a: T, b: T) bool {
            return a.id < b.id;
        }
    }.less;
}

fn orderedUnique(comptime T: type, items: []T) bool {
    if (items.len < 2) return true;
    for (items[1..], 0..) |item, i| {
        if (item.id == items[i].id) return false;
        if (item.id < items[i].id) break;
    } else return true;
    std.mem.sortUnstable(T, items, {}, byId(T));
    for (items[1..], 0..) |item, i| {
        if (item.id == items[i].id) return false;
    }
    return true;
}

const AnimationKey = struct { id: u32, field: Bytes, modern: bool, pattern_id: ?u32 = null };

fn animationKey(key: Bytes) ?AnimationKey {
    const modern = cutKeyword(key, "animation");
    const rest = modern orelse key;
    var n: usize = 0;
    while (n < rest.len and std.ascii.isDigit(rest[n])) n += 1;
    if (n == 0) return null;
    const field = if (modern != null) std.mem.cutPrefix(u8, rest[n..], ".") orelse return null else rest[n..];
    var result: AnimationKey = .{
        .id = number(u32, rest[0..n]) catch return null,
        .field = field,
        .modern = modern != null,
    };
    if (cutKeyword(field, "pattern")) |suffix| {
        result.pattern_id = number(u32, suffix) catch return null;
    } else if (!eq(field, "name") and !eq(field, "option") and !eq(field, "interval") and
        !std.ascii.startsWithIgnoreCase(field, "collision"))
    {
        return null;
    }
    return result;
}

/// Shared grammar for shell descript.txt and surface blocks. A bare
/// balloon.offsetx (also written offset.x) applies across scopes.
pub const BalloonField = struct {
    scope: ?u32,
    name: Bytes,

    pub fn parse(key: Bytes) ?BalloonField {
        const prefix, const rest = std.mem.cutScalar(u8, key, '.') orelse return null;
        if (eq(prefix, "balloon")) return .{ .scope = null, .name = rest };
        if (eq(prefix, "offset")) return .{ .scope = null, .name = key };
        const name = cutKeyword(rest, "balloon.") orelse return null;
        return .{ .scope = scopeOf(prefix) orelse return null, .name = name };
    }

    pub fn offset(self: BalloonField, value: Bytes) ?model.BalloonOffset {
        const rest = cutKeyword(self.name, "offset") orelse return null;
        const suffix = std.mem.cutPrefix(u8, rest, ".") orelse rest;
        if (suffix.len == 0 or suffix.len > 2) return null;
        return .{
            .scope = self.scope,
            .axis = switch (std.ascii.toLower(suffix[0])) {
                'x' => .x,
                'y' => .y,
                else => return null,
            },
            .direction = if (suffix.len == 1) .any else switch (std.ascii.toLower(suffix[1])) {
                'l' => .left,
                'r' => .right,
                'c' => .center,
                'b' => .bottom,
                else => return null,
            },
            .value = coordinate(value),
        };
    }

    fn coordinate(value: Bytes) model.BalloonOffset.Value {
        const n = number(i32, value) catch return error.InvalidBalloonOffset;
        if (@abs(n) > 1 << 20) return error.InvalidBalloonOffset;
        return n;
    }
};

const Fields = struct {
    rest: Bytes,

    fn next(self: *Fields) Bytes {
        const text = self.rest;
        if (std.mem.cutScalar(u8, text, ',')) |pair| {
            self.rest = trim(pair[1]);
            return trim(pair[0]);
        }
        self.rest = "";
        return text;
    }

    fn coordinate(self: *Fields) !i32 {
        if (std.mem.startsWith(u8, self.rest, "--")) return 0;
        const field = self.next();
        return if (field.len == 0) 0 else try number(i32, field);
    }

    fn percentage(self: *Fields) !Bytes {
        const text = self.next();
        const value = std.fmt.parseFloat(f64, text) catch return error.InvalidScale;
        if (!std.math.isFinite(value)) return error.InvalidScale;
        return text;
    }
};

fn element(id: u32, value: Bytes) !model.Element {
    var fields: Fields = .{ .rest = value };
    const method = fields.next();
    const file = fields.next();
    if (method.len == 0 or file.len == 0) return error.InvalidElement;
    var result: model.Element = .{ .id = id, .method = method, .file = file };
    result.x = try fields.coordinate();
    result.y = try fields.coordinate();
    while (fields.rest.len != 0) {
        const option = fields.next();
        if (eq(option, "--alpha")) {
            result.alpha = try number(u8, fields.next());
        } else if (eq(option, "--source")) {
            result.source = fields.next();
        } else if (eq(option, "--clipping")) {
            const left = try number(i32, fields.next());
            const top = try number(i32, fields.next());
            const right = try number(i32, fields.next());
            const bottom = try number(i32, fields.next());
            result.clip = .{ .left = left, .top = top, .right = right, .bottom = bottom };
        } else if (eq(option, "--scaling")) {
            const x = fields.next();
            const y = fields.next();
            if (x.len == 0 or y.len == 0) return error.InvalidScale;
            result.scale = .{ .x = x, .y = y };
        }
    }
    return result;
}

fn milliseconds(value: Bytes, modern: bool) !u32 {
    const ticks = number(u32, trim(value)) catch return error.InvalidWait;
    return if (modern) ticks else std.math.mul(u32, ticks, 10) catch return error.InvalidWait;
}

fn pattern(id: u32, value: Bytes, modern: bool) !model.Pattern {
    var fields: Fields = .{ .rest = value };
    // SERIKO/1.x puts two (sometimes dummy) fields before the method.
    const legacy_target = if (modern) "" else fields.next();
    const legacy_wait = if (modern) "" else fields.next();
    const method = fields.next();
    if (method.len == 0) return error.InvalidPattern;
    for ([_]Bytes{ "start", "stop", "insert", "alternativestart", "alternativestop", "parallelstart", "parallelstop" }) |control| {
        if (eq(method, control)) {
            const target = fields.rest;
            if (target.len == 0) return error.InvalidPattern;
            // SSP also accepts start,[a.b.c] for an alternative start.
            // Preserve repetitions: each occurrence gets a chance to win.
            const alternatives = eq(method, "start") and target[0] == '[' and target[target.len - 1] == ']' and
                std.mem.findAny(u8, target, ".,") != null;
            return .{ .id = id, .method = if (alternatives) "alternativestart" else method, .target = target };
        }
    }
    const target = if (modern) fields.next() else legacy_target;
    const wait = if (modern) fields.next() else legacy_wait;
    if (target.len == 0) return error.InvalidPattern;
    var result: model.Pattern = .{ .id = id, .method = method, .target = target };
    if (wait.len != 0) {
        const range = std.mem.cutScalar(u8, wait, '-');
        result.wait_min_ms = try milliseconds(if (range) |r| r[0] else wait, modern);
        result.wait_max_ms = if (range) |r| try milliseconds(r[1], modern) else result.wait_min_ms;
        if (result.wait_max_ms < result.wait_min_ms) return error.InvalidWait;
    }
    if (eq(method, "scaling")) {
        const x = try fields.percentage();
        const y = try fields.percentage();
        result.scale = .{ .x = x, .y = y };
    } else {
        result.x = try fields.coordinate();
        result.y = try fields.coordinate();
    }
    while (fields.rest.len != 0) {
        if (eq(fields.next(), "--alpha")) result.alpha = try number(u8, fields.next());
    }
    return result;
}

test "selectors exclude before expansion, coalesce overlaps and only append to existing surfaces" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const shell = try parse(arena.allocator(), &.{.{ .name = "surfaces.txt", .text =
        \\surface.append0-4294967295
        \\{
        \\element9,overlay,image-only.png,0,1
        \\}
        \\surface0-4294967295,!4-4294967294,!1,1,2-3,surface2
        \\{
        \\element2,overlay,piece.png,0,0
        \\}
        \\surface.append0-4294967295,!2,!7-10,8
        \\{
        \\element4,overlay,shared.png,0,0
        \\}
        \\surface3,surface5,surface8
        \\{
        \\element0,base,body.png,0,0
        \\}
    }}, &.{ 8, 12, 12 });
    try testing.expectEqual(7, shell.surfaces.count());
    try testing.expect(!shell.surfaces.contains(1));
    try testing.expectEqual(2, shell.surfaces.get(0).?.elements.len);
    try testing.expectEqual(1, shell.surfaces.get(2).?.elements.len);
    try testing.expectEqual(3, shell.surfaces.get(3).?.elements.len);
    try testing.expectEqual(1, shell.surfaces.get(5).?.elements.len);
    try testing.expectEqual(2, shell.surfaces.get(8).?.elements.len);
    try testing.expectEqual(9, shell.surfaces.get(8).?.elements[1].id);
    try testing.expectEqual(4, shell.surfaces.get(12).?.elements[0].id);
    try testing.expectEqual(4, shell.surfaces.get(4294967295).?.elements[1].id);
}

test "a terminal selector comma does not add surface zero or drop the last append target" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const shell = try parse(arena.allocator(), &.{.{ .name = "surfaces.txt", .text =
        \\surface11,17-19,!18,
        \\{
        \\element0,base,coat.png,0,0
        \\}
        \\surface.append11,18,19,
        \\{
        \\element3,overlay,pin.png,5,6
        \\}
    }}, &.{});
    try testing.expectEqual(3, shell.surfaces.count());
    try testing.expect(!shell.surfaces.contains(0));
    try testing.expect(!shell.surfaces.contains(18));
    try testing.expectEqual(1, shell.surfaces.get(17).?.elements.len);
    try testing.expectEqualStrings("pin.png", shell.surfaces.get(19).?.elements[1].file);
}

test "sparse element IDs preserve UTF-8 paths, signed offsets and chained image options" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const shell = try parse(arena.allocator(), &.{.{ .name = "surfaces.txt", .text = "\xef\xbb\xbfsurface77\r\n {\r\n" ++
        "  element4000000000, overlay, 顔\\目.png, -12, 8, --alpha,50,--source,顔::目,--clipping,1,2,3,4,--scaling,-120px,shortmin\r\n" ++
        "  // element2,overlay,ignored.png,0,0\r\n" ++
        "  element0,overlay,body.png,0,0\r\n  }\r\n" }}, &.{});
    const elements = shell.surfaces.get(77).?.elements;
    try testing.expectEqual(2, elements.len);
    try testing.expectEqual(0, elements[0].id);
    const eye = elements[1];
    try testing.expectEqual(4000000000, eye.id);
    try testing.expectEqualStrings("顔\\目.png", eye.file);
    try testing.expectEqual(-12, eye.x);
    try testing.expectEqual(8, eye.y);
    try testing.expectEqual(50, eye.alpha);
    try testing.expectEqualStrings("顔::目", eye.source.?);
    try testing.expectEqual(model.Clip{ .left = 1, .top = 2, .right = 3, .bottom = 4 }, eye.clip.?);
    try testing.expectEqualStrings("-120px", eye.scale.?.x);
    try testing.expectEqualStrings("shortmin", eye.scale.?.y);
}

test "SERIKO version and front-to-back order are local to each file, names can point forward" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const shell = try parse(arena.allocator(), &.{
        .{ .name = "surfaces.txt", .text =
        \\descript
        \\{
        \\version,1
        \\animation-sort,ascend
        \\}
        \\surface0
        \\{
        \\animation87.interval,bind+random,5
        \\animation87.name,blink
        \\animation87.option,exclusive+background,(1,3)
        \\animation87.pattern99,overlay,-1,400
        \\animation2.interval,bind
        \\animation2.pattern0,insert,blink
        \\animation87.pattern7,overlay,閉じ,17-53,-2,3,--alpha,128
        \\}
        },
        .{ .name = "surfaces2.txt", .text =
        \\surface14
        \\{
        \\name,閉じ
        \\31interval,rarely
        \\31option,background
        \\31pattern12,-2,6,overlay,0,0
        \\31pattern1,0,5-17,overlay,-1,2
        \\31pattern7,0,0,alternativestart,[2,12]
        \\}
        \\surface.append0
        \\{
        \\element8,overlay,final.png,1,2
        \\}
        },
    }, &.{});
    const modern = shell.surfaces.get(0).?;
    try testing.expect(modern.ascend);
    try testing.expectEqual(2, modern.animations[0].id);
    try testing.expectEqualStrings("blink", modern.animations[0].patterns[0].target);
    const blink = modern.animations[1];
    try testing.expectEqual(87, blink.id);
    try testing.expectEqualStrings("blink", blink.name.?);
    try testing.expectEqualStrings("bind+random,5", blink.interval);
    try testing.expect(blink.background);
    const first = blink.patterns[0];
    try testing.expectEqual(7, first.id);
    try testing.expectEqual(17, first.wait_min_ms);
    try testing.expectEqual(53, first.wait_max_ms);
    try testing.expectEqual(-2, first.x);
    try testing.expectEqual(128, first.alpha);
    try testing.expectEqualStrings("-1", blink.patterns[1].target);
    try testing.expectEqual(14, shell.names.get(first.target).?);
    const old = shell.surfaces.get(14).?;
    try testing.expect(!old.ascend);
    const legacy = old.animations[0];
    try testing.expectEqual(31, legacy.id);
    try testing.expect(legacy.background);
    try testing.expectEqualStrings("overlay", legacy.patterns[0].method);
    try testing.expectEqualStrings("0", legacy.patterns[0].target);
    try testing.expectEqual(50, legacy.patterns[0].wait_min_ms);
    try testing.expectEqual(170, legacy.patterns[0].wait_max_ms);
    try testing.expectEqualStrings("[2,12]", legacy.patterns[1].target);
    try testing.expectEqualStrings("-2", legacy.patterns[2].target);
    try testing.expectEqual(60, legacy.patterns[2].wait_max_ms);
}

test "repeated surface blocks can extend earlier animations but cannot redefine their IDs" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const body = "surface1-2\n{\n6interval,never\n6pattern4,1,10,overlay,0,0\n}\n";
    const shell = try parse(arena.allocator(), &.{.{ .name = "surfaces.txt", .text = body ++
        "surface.append2\n{\n6pattern1,2,2,overlay,0,0\n}\n" }}, &.{});
    try testing.expectEqual(4, shell.surfaces.get(1).?.animations[0].patterns[0].id);
    try testing.expectEqual(1, shell.surfaces.get(2).?.animations[0].patterns[0].id);
    try testing.expectError(error.DuplicateAnimation, parse(arena.allocator(), &.{.{ .name = "surfaces.txt", .text = body ++ body }}, &.{}));
    try testing.expectError(error.DuplicatePattern, parse(arena.allocator(), &.{.{ .name = "surfaces.txt", .text = body ++
        "surface.append2\n{\n6pattern4,2,2,overlay,0,0\n}\n" }}, &.{}));
}

test "many ordered animations fit once in a bounded arena across a shared range" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    try source.appendSlice(testing.allocator, "descript\n{\nversion,1\n}\nsurface10-109\n{\n");
    for (0..1024) |i| {
        const id = i * 1000;
        try source.print(testing.allocator, "animation{d}.interval,never\nanimation{d}.pattern0,overlay,{d},0\nanimation{d}.pattern4,overlay,-1,60\n", .{ id, id, i, id });
    }
    try source.appendSlice(testing.allocator, "}\n");

    const storage = try testing.allocator.alloc(u8, 384 * 1024);
    defer testing.allocator.free(storage);
    var bounded = std.heap.FixedBufferAllocator.init(storage);
    const shell = try parse(bounded.allocator(), &.{.{ .name = "surfaces.txt", .text = source.items }}, &.{});
    const first = shell.surfaces.get(10).?.animations;
    const last = shell.surfaces.get(109).?.animations;
    try testing.expectEqual(1024, first.len);
    try testing.expectEqual(1023000, last[1023].id);
    try testing.expectEqualStrings("1023", last[1023].patterns[0].target);
    try testing.expectEqual(60, first[0].patterns[1].wait_min_ms);
}

test "interleaved appends order sparse animations and preserve each fork's patterns" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const base =
        \\surface1-3
        \\{
        \\5interval,never
        \\5pattern9,3,1,overlay
        \\4294967295interval,bind
        \\4294967295pattern3,4,2,overlay
        \\}
        \\
    ;
    const append =
        \\surface.append2-3
        \\{
        \\5pattern4,6,8,overlay
        \\1interval,never
        \\4294967295pattern5,8,1,overlay
        \\5name,hat
        \\1pattern2,7,3,overlay
        \\5pattern7,9,4,overlay
        \\}
        \\
    ;
    const shell = try parse(arena.allocator(), &.{.{ .name = "surfaces.txt", .text = base ++ append }}, &.{});
    const original = shell.surfaces.get(1).?.animations;
    try testing.expectEqual(2, original.len);
    try testing.expectEqual(9, original[0].patterns[0].id);
    try testing.expectEqual(null, original[0].name);
    const extended = shell.surfaces.get(2).?.animations;
    try testing.expectEqual(1, extended[0].id);
    try testing.expectEqualStrings("7", extended[0].patterns[0].target);
    try testing.expectEqualStrings("hat", extended[1].name.?);
    try testing.expectEqual(3, extended[1].patterns.len);
    try testing.expectEqual(4, extended[1].patterns[0].id);
    try testing.expectEqualStrings("9", extended[1].patterns[1].target);
    try testing.expectEqual(9, extended[1].patterns[2].id);
    try testing.expectEqual(4294967295, extended[2].id);
    try testing.expectEqualStrings("8", extended[2].patterns[1].target);
    try testing.expectError(error.DuplicatePattern, parse(arena.allocator(), &.{.{ .name = "surfaces.txt", .text = base ++ append ++
        "surface.append3\n{\n5pattern7,2,1,overlay\n}\n" }}, &.{}));
}

test "distinct appends cannot expand a shared range into millions of element records" {
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(testing.allocator);
    try source.appendSlice(testing.allocator, "surface0-2047\n{\n");
    for (0..1024) |id| try source.print(testing.allocator, "element{d},overlay,part.png,0,0\n", .{id});
    try source.appendSlice(testing.allocator, "}\n");
    for (0..2048) |id| try source.print(testing.allocator, "surface.append{d}\n{{\nname,pose{d}\n}}\n", .{ id, id });

    // The limit must be enforced before allocating the expanded records.
    const storage = try testing.allocator.alloc(u8, 4 * 1024 * 1024);
    defer testing.allocator.free(storage);
    var bounded = std.heap.FixedBufferAllocator.init(storage);
    try testing.expectError(error.SurfaceExpansionLimit, parse(bounded.allocator(), &.{.{
        .name = "surfaces.txt",
        .text = source.items,
    }}, &.{}));
}

test "an inactive fractional scaling pattern leaves the base surface loadable" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const shell = try parse(arena.allocator(), &.{.{ .name = "surfaces.txt", .text =
        \\descript
        \\{
        \\version,1
        \\}
        \\surface0
        \\{
        \\element0,base,body.png,0,0
        \\animation0.interval,never
        \\animation0.pattern0,scaling,0,100,92.5,105.25
        \\}
    }}, &.{});
    const surface = shell.surfaces.get(0).?;
    try testing.expectEqualStrings("body.png", surface.elements[0].file);
    const scaling = surface.animations[0].patterns[0];
    try testing.expectEqualStrings("scaling", scaling.method);
    try testing.expectEqual(100, scaling.wait_min_ms);
    try testing.expectEqualStrings("92.5", scaling.scale.?.x);
    try testing.expectEqualStrings("105.25", scaling.scale.?.y);
}

test "appended animations retain their file's sort direction, even behind an inactive animation" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const shell = try parse(arena.allocator(), &.{
        .{ .name = "surfaces.txt", .text = "surface10\n{\n0interval,never\n0pattern0,-1,0,overlay,0,0\n}\n" },
        .{ .name = "surfaces2.txt", .text =
        \\descript
        \\{
        \\animation-sort,ascend
        \\}
        \\surface.append10
        \\{
        \\8interval,bind
        \\8pattern0,21,0,add,0,0
        \\3interval,bind
        \\3pattern0,22,0,add,0,0
        \\}
        },
    }, &.{});
    const animations = shell.surfaces.get(10).?.animations;
    try testing.expectEqual(false, animations[0].ascend);
    try testing.expectEqual(3, animations[1].id);
    try testing.expectEqual(true, animations[1].ascend);
    try testing.expectEqual(8, animations[2].id);
    try testing.expectEqual(true, animations[2].ascend);
}

test "invalid definitions do not wrap, explode ranges or mix SERIKO grammars" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    for ([_]struct { text: Bytes, err: anyerror }{
        .{ .text = "surface0-4294967295\n{\n}", .err = error.TooManySurfaces },
        .{ .text = "surface0\n{\nelement1,overlay,a.png,0,0\nelement1,overlay,b.png,0,0\n}", .err = error.DuplicateElement },
        .{ .text = "surface1\n{\n2pattern0,1,1,overlay,0,0\n}", .err = error.MissingInterval },
        .{ .text = "surface1\n{\n2pattern0,1,1,overlay\n2interval,bind\n}", .err = error.MissingInterval },
        .{ .text = "surface1\n{\n2interval,never\n}", .err = error.MissingPattern },
        .{ .text = "surface1\n{\n2interval,never\n3interval,never\n2interval,bind\n}", .err = error.DuplicateAnimation },
        .{ .text = "surface1\n{\n2interval,bind\n2pattern0,1,429496730,overlay,0,0\n}", .err = error.InvalidWait },
        .{ .text = "surface1\n{\nanimation2.interval,bind\n}", .err = error.SerikoVersionMismatch },
        .{ .text = "descript\n{\nversion,1\n}\nsurface1\n{\n2interval,bind\n}", .err = error.SerikoVersionMismatch },
    }) |case| {
        try testing.expectError(case.err, parse(arena.allocator(), &.{.{ .name = "surfaces.txt", .text = case.text }}, &.{}));
    }
}
