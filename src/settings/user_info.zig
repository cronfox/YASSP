//! User-entered data belongs to one installation, never a profile-wide default.
const std = @import("std");
const t = @import("../live_types.zig");
const Bytes = t.Bytes;
const charset = @import("../charset.zig");
const Allocator = std.mem.Allocator;

pub const Owner = struct {
    inode: std.Io.File.INode,
    descriptor: [32]u8,

    pub fn init(inode: std.Io.File.INode, descriptor: Bytes) Owner {
        var owner = Owner{ .inode = inode, .descriptor = undefined };
        std.crypto.hash.sha2.Sha256.hash(descriptor, &owner.descriptor, .{});
        return owner;
    }

    pub fn current(io: std.Io, ghost: *const @import("../ghost.zig").Ghost) !Owner {
        const stat = try std.Io.Dir.cwd().statFile(io, ghost.root, .{ .follow_symlinks = false });
        if (stat.kind != .directory) return error.StaleSelection;
        return init(stat.inode, ghost.profile_descriptor orelse ghost.balloon_descriptor);
    }
};

pub const Grant = struct {
    owner: Owner,
    // Keep only an empty marker after revocation. A Ghost may have cached
    // a name in its username resource; never republish it to the roster.
    info: ?Info = null,

    pub fn authorized(self: Grant, owner: Owner) ?Info {
        if (!std.meta.eql(self.owner, owner)) return null;
        const info = self.info orelse return null;
        info.validate() catch return null;
        return info;
    }

    pub fn changed(self: Grant, previous: ?Grant) bool {
        const old = previous orelse return self.info != null;
        const next = self.info orelse return old.info != null;
        const before = old.authorized(self.owner) orelse return true;
        return !std.mem.eql(u8, next.nickname, before.nickname) or
            !std.mem.eql(u8, next.full_name, before.full_name) or
            !std.mem.eql(u8, next.birthday, before.birthday) or next.gender != before.gender;
    }
};

pub const Info = struct {
    nickname: Bytes = "",
    full_name: Bytes = "",
    birthday: Bytes = "",
    gender: enum { undef, male, female } = .undef,

    pub fn validate(self: Info) !void {
        for ([_]Bytes{ self.nickname, self.full_name }) |name| {
            if (name.len > 256) return error.InvalidUserInfo;
            const view = std.unicode.Utf8View.init(name) catch return error.InvalidUserInfo;
            var it = view.iterator();
            while (it.nextCodepoint()) |cp| {
                if (cp < 0x20 or (cp >= 0x7f and cp <= 0x9f) or cp == 0x2028 or cp == 0x2029)
                    return error.InvalidUserInfo;
            }
        }
        _ = try self.date();
    }

    fn date(self: Info) !?struct { year: u16, month: u8, day: u8 } {
        const str = self.birthday;
        if (str.len == 0) return null;
        if (str.len != 10 or str[4] != '-' or str[7] != '-') return error.InvalidUserInfo;
        for (str, 0..) |c, i| if (i != 4 and i != 7 and !std.ascii.isDigit(c)) return error.InvalidUserInfo;
        const year = std.fmt.parseUnsigned(u16, str[0..4], 10) catch unreachable;
        const month = std.fmt.parseUnsigned(u8, str[5..7], 10) catch unreachable;
        const day = std.fmt.parseUnsigned(u8, str[8..], 10) catch unreachable;
        if (year == 0 or month == 0 or month > 12 or day == 0 or
            day > std.time.epoch.getDaysInMonth(year, @fromBackingInt(@intCast(month)))) return error.InvalidUserInfo;
        return .{ .year = year, .month = month, .day = day };
    }
};

fn representable(name: Bytes, encoding: Bytes) !Bytes {
    charset.check(name, encoding) catch |err| switch (err) {
        error.UnrepresentableCharacter => return "",
        else => return err,
    };
    return name;
}

pub fn notification(a: Allocator, info: Info, encoding: Bytes) !t.Event {
    const refs = try a.alloc(?Bytes, 4);
    refs[0] = try representable(info.nickname, encoding);
    refs[1] = try representable(info.full_name, encoding);
    refs[2] = if (try info.date()) |date| try a.print("{d},{d},{d}", .{ date.year, date.month, date.day }) else "";
    refs[3] = @tagName(info.gender);
    return .{ .id = "OnNotifyUserInfo", .notify = true, .refs = refs, .confidential = true };
}

const testing = std.testing;

test "user profile keeps positions of omitted and unencodable fields" {
    var arena = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const info = Info{ .nickname = "表", .full_name = "\u{20bb7}", .birthday = "2000-02-29" };
    const event = try notification(a, info, "Shift_JIS");
    try testing.expectEqualStrings("表", event.refs[0].?);
    try testing.expectEqualStrings("", event.refs[1].?);
    try testing.expectEqualStrings("2000,2,29", event.refs[2].?);
    try testing.expectEqualStrings("undef", event.refs[3].?);
    const utf8 = try notification(a, info, "UTF-8");
    try testing.expectEqualStrings("\u{20bb7}", utf8.refs[1].?);
    const partial = try notification(a, .{ .gender = .male }, "UTF-8");
    for (partial.refs[0..3]) |field| try testing.expectEqualStrings("", field.?);
    try testing.expectEqualStrings("male", partial.refs[3].?);
}

test "user profile rejects invalid calendar dates and unsafe names before saving" {
    for ([_]Bytes{ "1900-02-29", "2001-02-29", "2020-04-31", "2000-00-00", "0000-01-01", "2000-13-01", "2000-01-00", "2000-01-1_", "2000-01-01x" }) |bad| {
        const draft = Info{ .birthday = bad };
        try testing.expectError(error.InvalidUserInfo, draft.validate());
    }
    const long: [257]u8 = @splat('x');
    for ([_]Bytes{ "Bob\x00", "Jane\r\nID: OnBad", "\xff", "x\x01y", &long }) |bad| {
        const draft = Info{ .nickname = bad };
        try testing.expectError(error.InvalidUserInfo, draft.validate());
    }
}
