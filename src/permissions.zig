//! Baseware permissions do not sandbox native SHIORI or SAORI modules.
//! The transport authenticates provenance; the Ghost cannot choose its mode.
const std = @import("std");

pub const Source = enum {
    ghost,
    local_sstp,
    peer,
    external,

    /// SenderType identifies a channel, not a grant. external=false for
    /// SSTP already requires a validated transport and an explicit level.
    pub fn event(parent: Source, sender: []const u8, external: bool) Source {
        if (external or parent == .external) return .external;
        if (parent == .peer) return .peer;
        if (std.mem.eql(u8, std.mem.sliceTo(sender, ','), "internal")) return parent;
        if (std.mem.eql(u8, sender, "external,sstp") or std.mem.eql(u8, sender, "external,sstp,communicate")) return .local_sstp;
        return .peer;
    }
};
pub const Action = enum {
    desktop,
    http,
    install,
    update,
    headline,
    wallpaper,
    sntp_query,
    sntp_correct,
    recycle_bin,
    upgrade,
    export_assets,
    plugin,
};
pub const Decision = enum { allow, confirm, deny };

test "policy: local compatibility never overrides an external downgrade or unreadable preferences" {
    const testing = std.testing;
    const ordinary = Mode.resolve(.ssp, null, false);
    const limited = Mode.resolve(.ssp, .restricted, false);
    try testing.expectEqual(.allow, ordinary.decide(.http, .ghost));
    for (std.enums.values(Source)) |source| {
        try testing.expectEqual(.deny, limited.decide(.http, source));
        try testing.expectEqual(.deny, ProgramMode.restricted.web(ordinary, source));
    }
    try testing.expectEqual(.confirm, ProgramMode.ghost_path.web(ordinary, .ghost));
    try testing.expectEqual(.deny, ProgramMode.ghost_path.web(ordinary, .external));
    try testing.expectEqual(.confirm, ProgramMode.ssp.web(ordinary, .peer));
    try testing.expectEqual(.allow, Mode.resolve(.restricted, .ssp, false).decide(.desktop, .ghost));
    try testing.expectEqual(.confirm, limited.decide(.wallpaper, .ghost));
    try testing.expectEqual(.confirm, Mode.resolve(.ssp, null, true).decide(.update, .ghost));
    try testing.expectEqual(.deny, limited.decide(.http, .local_sstp));
    try testing.expectEqual(.deny, ordinary.decide(.recycle_bin, .local_sstp));
    for (std.enums.values(Action)) |capability| {
        try testing.expectEqual(.deny, ordinary.decide(capability, .external));
        try testing.expectEqual(.deny, limited.decide(capability, .external));
    }
}

// An integer enum ordinal (including the string "0") is not consent.
fn parseMode(comptime T: type, a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !T {
    if (try source.peekNextTokenType() != .string) {
        try source.skipValue();
        return .restricted;
    }
    const name = try std.json.innerParse([]const u8, a, source, options);
    return std.meta.stringToEnum(T, name) orelse .restricted;
}

/// Shared limit on direct program launches and script HTTP/RSS.
pub const ProgramMode = enum {
    ghost_path,
    ssp,
    restricted,

    pub fn web(self: ProgramMode, policy: Mode, source: Source) Decision {
        const base = policy.decide(.http, source);
        if (base == .deny or self == .restricted) return .deny;
        return if (self == .ghost_path) .confirm else base;
    }

    pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !ProgramMode {
        return parseMode(ProgramMode, a, source, options);
    }
};

pub const Mode = enum {
    ssp,
    restricted,

    pub fn jsonParse(a: std.mem.Allocator, source: anytype, options: std.json.ParseOptions) !Mode {
        return parseMode(Mode, a, source, options);
    }

    pub fn resolve(profile: Mode, individual: ?Mode, unavailable: bool) Mode {
        return if (unavailable) .restricted else individual orelse profile;
    }

    /// Only applies to already-supported operations. Resource validation,
    /// terms, data sharing and OS permissions are independent prerequisites.
    pub fn decide(self: Mode, action: Action, source: Source) Decision {
        if (action == .http and self == .restricted) return .deny;
        switch (source) {
            .external => return .deny,
            .local_sstp => if (self == .restricted or action == .recycle_bin or action == .sntp_correct) return .deny,
            .peer => return if (action == .http or action == .install) .confirm else .deny,
            .ghost => {},
        }
        return switch (action) {
            .recycle_bin, .upgrade => .confirm,
            .plugin => .allow, // An explicitly disabled plugin is never loaded.
            .desktop, .http, .install, .update, .headline, .wallpaper, .sntp_query, .sntp_correct, .export_assets => if (self == .ssp) .allow else .confirm,
        };
    }
};
