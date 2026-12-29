const std = @import("std");
const t = @import("../live_types.zig");
const library = @import("../library.zig");
const Result = @import("../nar/types.zig").Result;

/// These selectors live only for this supervisor's lifetime. Carry them into
/// each replacement catalog, never keep slices of a transient install reply.
pub const Installed = struct {
    shell: t.Bytes = "",
    balloon: t.Bytes = "",

    pub fn updated(self: Installed, a: std.mem.Allocator, result: Result) !Installed {
        var next = self;
        for (result.items) |item| switch (item.kind) {
            .shell => next.shell = item.path,
            .balloon => next.balloon = item.path,
            else => {},
        };
        return .{ .shell = try a.dupe(u8, next.shell), .balloon = try a.dupe(u8, next.balloon) };
    }
};

pub fn select(io: std.Io, packs: []const t.Pack, selector: t.Bytes, current: t.Bytes, last: t.Bytes, reserved: []const t.Bytes) ?t.Pack {
    if (!std.ascii.eqlIgnoreCase(selector, "random")) {
        const key = if (std.ascii.eqlIgnoreCase(selector, "lastinstalled")) last else selector;
        return library.match(packs, key);
    }
    var choice: ?t.Pack = null;
    var count: usize = 0;
    var generator: std.Random.DefaultPrng = undefined;
    outer: for (packs) |pack| {
        if (library.samePath(pack.path, current)) continue;
        for (reserved) |path| if (library.samePath(pack.path, path)) continue :outer;
        count += 1;
        if (count == 2) {
            var seed: u64 = undefined;
            io.random(std.mem.asBytes(&seed));
            generator = .init(seed);
        }
        if (count == 1 or generator.random().uintLessThan(usize, count) == 0) choice = pack;
    }
    return choice;
}
