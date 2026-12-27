//! Convert only reminder times. The calendar itself retains the advertised
//! civil day and TZID, including for zones this host cannot resolve.
const std = @import("std");
const windows = @import("builtin").os.tag == .windows;
const epoch = std.time.epoch;
const Event = @import("ical.zig").Event;
const Bytes = []const u8;

const Tm = extern struct {
    sec: c_int,
    min: c_int,
    hour: c_int,
    mday: c_int,
    mon: c_int,
    year: c_int,
    wday: c_int = 0,
    yday: c_int = 0,
    isdst: c_int = -1,
    gmtoff: c_long = 0,
    zone: ?[*:0]const u8 = null,
};
extern "c" fn mktime(*Tm) std.c.time_t;
extern "c" fn _mktime64(*Tm) i64;

fn leaps(year: u32) u32 {
    return year / 4 - year / 100 + year / 400;
}

fn local(date: u32, time: u32) ?i64 {
    var tm: Tm = .{
        .year = @intCast(date / 10000 - 1900),
        .mon = @intCast(date / 100 % 100 - 1),
        .mday = @intCast(date % 100),
        .hour = @intCast(time / 10000),
        .min = @intCast(time / 100 % 100),
        .sec = @intCast(time % 100),
    };
    const before = tm;
    const result = if (windows) _mktime64(&tm) else mktime(&tm);
    // The CRT normalizes nonexistent times in a spring-forward gap.
    if (result < 0 or before.hour != tm.hour or before.min != tm.min or before.mday != tm.mday) return null;
    return result;
}

fn named(io: std.Io, a: std.mem.Allocator, zone: Bytes) !?std.Tz {
    if (windows or zone.len > 128 or zone[0] == '/' or std.mem.findScalar(u8, zone, '/') == null) return null;
    for (zone) |ch| if (!std.ascii.isAlphanumeric(ch) and std.mem.findScalar(u8, "_-/+", ch) == null) return null;
    // Never treat an arbitrary TZID as a path or modify process-wide TZ.
    const dir = std.Io.Dir.openDirAbsolute(io, "/usr/share/zoneinfo", .{}) catch return null;
    defer dir.close(io);
    const data = dir.readFileAlloc(io, zone, a, .limited(64 * 1024)) catch return null;
    var input: std.Io.Reader = .fixed(data);
    return std.Tz.parse(a, &input) catch null;
}

fn resolve(zone: std.Tz, civil: i64) ?i64 {
    // UTC intervals are half open. In an autumn fold prefer the first match.
    var from: i64 = std.math.minInt(i64);
    var offset = zone.timetypes[0].offset;
    for (zone.transitions) |transition| {
        const utc = civil - offset;
        if (utc >= from and utc < transition.ts) return utc;
        from = transition.ts;
        offset = transition.timetype.offset;
    }
    // A POSIX rule past the last transition isn't a constant UTC offset.
    if (zone.footer) |rule| if (std.mem.findScalar(u8, rule, ',') != null) return null;
    return if (civil - offset >= from) civil - offset else null;
}

pub const Zones = struct {
    io: std.Io,
    arena: std.mem.Allocator,
    zones: std.StringHashMapUnmanaged(?std.Tz) = .empty,

    pub fn start(self: *Zones, event: *const Event) !?i64 {
        if (event.time == 0 or event.date < 19700101) return null;
        const time = event.time - 1;
        const zone = event.zone;
        if (zone.len == 0) return local(event.date, time);
        const year = event.date / 10000;
        var days = (year - 1970) * 365 + leaps(year - 1) - leaps(1969) + event.date % 100 - 1;
        for (1..event.date / 100 % 100) |m| days += epoch.getDaysInMonth(@intCast(year), @fromBackingInt(@intCast(m)));
        const civil = @as(i64, days) * epoch.secs_per_day + time / 10000 * 3600 + time / 100 % 100 * 60 + time % 100;
        if (std.ascii.eqlIgnoreCase(zone, "UTC") or std.ascii.eqlIgnoreCase(zone, "Etc/UTC") or std.ascii.eqlIgnoreCase(zone, "GMT")) return civil;
        if (std.ascii.eqlIgnoreCase(zone, "Asia/Tokyo") or std.ascii.eqlIgnoreCase(zone, "JST")) return civil - 9 * 3600;
        if (!self.zones.contains(zone)) {
            if (self.zones.count() >= 64) return null;
            try self.zones.put(self.arena, zone, try named(self.io, self.arena, zone));
        }
        return resolve(self.zones.get(zone).? orelse return null, civil);
    }
};
