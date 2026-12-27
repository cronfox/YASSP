//! Installation is an explicit local action. The caller owns the profile
//! lock; neither archive inspection nor publication loads a Ghost or plugin.
const std = @import("std");
const n = @import("nar/types.zig");
const archive = @import("nar/archive.zig");
const manifest = @import("nar/manifest.zig");
const target = @import("nar/target.zig");
const transaction = @import("nar/commit.zig");
const library = @import("library.zig");
const Pack = @import("live_types.zig").Pack;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = n.Bytes;

pub const Result = n.Result;
pub const events = @import("nar/events.zig");
pub const preferredBalloon = manifest.preferredBalloon;

pub fn isArchive(path: Bytes) bool {
    return std.ascii.endsWithIgnoreCase(path, ".nar") or std.ascii.endsWithIgnoreCase(path, ".zip");
}

pub const Options = struct {
    // Canonical path of the selected installed Ghost or the drop receiver.
    preferred: ?Bytes = null,
    running: []const Bytes = &.{},
    reroute: bool = false,
    recipients: ?[]const Bytes = null,
    // Only set for a private archive built from a verified update manifest.
    homeurl: bool = false,
    accepted: ?TermsId = null,
    confirm: ?*const fn (Allocator, Bytes) anyerror!bool = null,
    review: ?*const fn (Allocator, Result) anyerror!bool = null,
    begin: ?struct { context: *anyopaque, notify: *const fn (*anyopaque, Allocator) void } = null,
};

pub const Feedback = struct {
    item: ?n.Item = null,
    recipient: ?Bytes = null,
    terms: Bytes = "",
};

pub const TermsId = [32]u8;

pub fn termsId(text: Bytes) TermsId {
    var id: TermsId = undefined;
    std.crypto.hash.sha2.Sha256.hash(text, &id, .{});
    return id;
}

fn authorize(a: Allocator, text: Bytes, opt: Options, feedback: *Feedback) !void {
    if (opt.accepted) |expected| {
        if (text.len == 0 or !std.mem.eql(u8, &expected, &termsId(text))) return error.TermsChanged;
        return;
    }
    if (text.len == 0) return;
    if (opt.confirm) |ask| {
        const accepted = ask(a, text) catch |err| switch (err) {
            error.DialogUnavailable => {
                feedback.terms = text;
                return error.TermsRequired;
            },
            else => return err,
        };
        if (!accepted) return error.TermsDeclined;
        return;
    }
    feedback.terms = text;
    return error.TermsRequired;
}

pub fn owner(io: Io, a: Allocator, base: Bytes, name: ?Bytes) !?Bytes {
    const selector = name orelse return null;
    const installed = try library.list(io, a, base, .ghost);
    return try selectOwner(installed, selector);
}

fn selectOwner(installed: []const Pack, selector: Bytes) !Bytes {
    if (selector.len == 0) return error.GhostNotFound;
    if (std.fs.path.isAbsolute(selector)) {
        for (installed) |pack| if (library.samePath(pack.path, selector)) return pack.path;
        return error.GhostNotFound;
    }
    // Preserve catalog precedence, but never resolve a tie by installation order.
    const tiers = .{
        .{ "folder", false },
        .{ "name", false },
        .{ "folder", true },
        .{ "name", true },
        .{ "sakura", false },
    };
    inline for (tiers) |tier| {
        const field, const folded = tier;
        var match: ?Bytes = null;
        for (installed) |pack| {
            const value = @field(pack, field);
            const matches = if (folded) std.ascii.eqlIgnoreCase(value, selector) else std.mem.eql(u8, value, selector);
            if (!matches) continue;
            if (match != null) return error.AmbiguousTarget;
            match = pack.path;
        }
        if (match) |path| return path;
    }
    return error.GhostNotFound;
}

fn destinations(io: Io, gpa: Allocator, a: Allocator, base: Bytes, plan: n.Plan, opt: Options, feedback: *Feedback) ![]const n.Target {
    const targeted = for (plan.items) |item| {
        if (item.kind == .shell or item.kind == .supplement or item.accept != null) break item;
    } else null;
    if (targeted) |item| feedback.item = item;
    // The drop recipient is not necessarily the owner of a bundled add-on.
    // Resolve the package as a whole, without forcing it onto the active Ghost.
    if (opt.reroute and targeted != null) for (plan.items) |item| {
        if (item.kind == .ghost) return target.resolve(io, gpa, a, base, plan, null);
    };
    const preferred = opt.preferred;
    return target.resolve(io, gpa, a, base, plan, preferred) catch |err| {
        if (err != error.InstallRefused or !opt.reroute or targeted == null or targeted.?.accept == null) return err;
        // An explicit CLI selector must not silently switch recipients. A
        // dropped package can be handed to another *running* named Ghost.
        var matches: ?[]const n.Target = null;
        var recipient: ?Bytes = null;
        for (opt.recipients orelse opt.running) |root| {
            if (preferred != null and std.mem.eql(u8, preferred.?, root)) continue;
            const result = target.resolve(io, gpa, a, base, plan, root) catch |other| switch (other) {
                error.InstallRefused, error.GhostNotFound => continue,
                else => return other,
            };
            if (matches != null) return error.AmbiguousTarget;
            matches = result;
            recipient = root;
        }
        feedback.recipient = recipient;
        return matches orelse err;
    };
}

fn replaces(folder: Bytes, active: Bytes) bool {
    // An explicitly opened Ghost can be nested inside a managed package.
    var current: ?Bytes = active;
    while (current) |dir| : (current = std.fs.path.dirname(dir)) {
        if (library.samePath(folder, dir)) return true;
    }
    return false;
}

pub fn install(io: Io, gpa: Allocator, a: Allocator, base: Bytes, path: Bytes, options: Options, feedback: *Feedback) !Result {
    feedback.* = .{};
    if (!isArchive(path)) return error.UnsupportedArchive;
    const root = try Io.Dir.openDirAbsolute(io, base, .{});
    defer root.close(io);
    var nonce: [16]u8 = undefined;
    io.random(&nonce);
    const name = ".yassp-stage-".* ++ std.fmt.bytesToHex(nonce, .lower);
    const permissions: Io.Dir.Permissions = if (@import("builtin").os.tag == .windows) .default_dir else .fromMode(0o700);
    try root.createDir(io, &name, permissions);
    var recover = false;
    defer if (!recover) root.deleteTree(io, &name) catch |err| std.log.warn("cleaning {s}: {t}", .{ name, err });
    const work = try std.fs.path.join(a, &.{ base, &name, "work" });
    const payload = try std.fs.path.join(a, &.{ base, &name, "payload" });
    try Io.Dir.createDirAbsolute(io, work, permissions);
    try Io.Dir.createDirAbsolute(io, payload, permissions);
    {
        const dir = try Io.Dir.openDirAbsolute(io, payload, .{ .follow_symlinks = false });
        defer dir.close(io);
        try archive.extract(io, gpa, path, dir);
    }
    const plan = try manifest.plan(io, gpa, a, payload);
    if (plan.items.len == 0) return error.InvalidPackage;
    const targets = try destinations(io, gpa, a, base, plan, options, feedback);
    if (targets.len == 0) return error.InvalidPackage;
    const items = try a.alloc(n.Installed, targets.len);
    for (targets, items) |entry, *out| {
        // Target paths use '/' even on Windows; base and running roots are
        // canonical native paths. A supplement swaps the whole Ghost tree too.
        const folder = try std.fs.path.resolveAlloc(a, &.{ base, entry.dest });
        if (entry.exists) for (options.running) |active| {
            if (replaces(folder, active)) return error.GhostRunning;
        };
        out.* = .{ .kind = entry.item.kind, .name = entry.item.name, .path = folder, .replaced = entry.exists, .companion = entry.item.companion };
    }
    if (options.review) |review| if (!try review(a, .{ .items = items })) return error.Canceled;
    try authorize(a, plan.terms, options, feedback);
    if (options.begin) |begin| begin.notify(begin.context, a);
    transaction.apply(io, gpa, base, work, targets, options.homeurl) catch |err| {
        if (err == error.RollbackFailed) {
            recover = true;
            std.log.err("retaining installation recovery files at {s}", .{work});
        }
        return err;
    };
    return .{ .items = items, .bootghost = plan.bootghost };
}

pub fn format(a: Allocator, result: Result) !Bytes {
    var text: std.ArrayList(u8) = .empty;
    for (result.items) |item| try text.print(a, "{s} {s}: {s}\n", .{ item.kind.name(), item.name, item.path });
    return text.items;
}

test "explicit install owner requires a unique match at the winning tier across groups" {
    const first = if (@import("builtin").os.tag == .windows) "C:\\ghost\\a\\fox" else "/ghost/a/fox";
    const second = if (@import("builtin").os.tag == .windows) "C:\\ghost\\b\\fox" else "/ghost/b/fox";
    const packs = [_]Pack{
        .{ .path = first, .folder = "fox", .name = "Fox Tales", .sakura = "Fennec" },
        .{ .path = second, .folder = "fox", .name = "Fox tales", .sakura = "Fennec" },
    };
    try std.testing.expectError(error.AmbiguousTarget, selectOwner(&packs, "fox"));
    try std.testing.expectError(error.AmbiguousTarget, selectOwner(&packs, "FOX TALES"));
    try std.testing.expectError(error.AmbiguousTarget, selectOwner(&packs, "Fennec"));
    try std.testing.expectEqualStrings(first, try selectOwner(&packs, "Fox Tales"));
    try std.testing.expectEqualStrings(second, try selectOwner(&packs, second));
}

test "a drop on another Ghost keeps the bundled Shell with its named owner" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    try tmp.dir.createDirPath(io, "ghost/current/ghost/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/current/ghost/master/descript.txt", .data = "name,A\nsakura.name,A\n" });
    try tmp.dir.createDirPath(io, "incoming/ghost/master");
    try tmp.dir.writeFile(io, .{ .sub_path = "incoming/ghost/master/descript.txt", .data = "name,B\nsakura.name,B\n" });
    const receiver = try tmp.dir.realPathFileAlloc(io, "ghost/current", a);
    const plan: n.Plan = .{ .items = &.{
        .{ .kind = .ghost, .name = "B", .directory = "bundled", .source = try tmp.dir.realPathFileAlloc(io, "incoming", a) },
        .{ .kind = .shell, .name = "Extra", .directory = "extra", .accept = "B", .source = "" },
    } };
    var feedback: Feedback = .{};
    const items = try destinations(io, std.testing.allocator, a, base, plan, .{ .reroute = true, .preferred = receiver, .running = &.{receiver} }, &feedback);
    try std.testing.expectEqualStrings("ghost/bundled/shell/extra", items[1].dest);
    try std.testing.expect(feedback.recipient == null);
}

test "script install reroutes only to an eligible resident and never leaks an ambiguous recipient" {
    const io = std.testing.io;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    var roots: [3]Bytes = undefined;
    for (&roots, [_]Bytes{ "one", "two", "three" }, 0..) |*root, folder, i| {
        const home = try a.print("ghost/{s}", .{folder});
        try tmp.dir.createDirPath(io, try a.print("{s}/ghost/master", .{home}));
        try tmp.dir.writeFile(io, .{ .sub_path = try a.print("{s}/ghost/master/descript.txt", .{home}), .data = if (i == 0) "name,X\nsakura.name,X\n" else "name,Y\nsakura.name,Y\n" });
        root.* = try tmp.dir.realPathFileAlloc(io, home, a);
    }
    const plan: n.Plan = .{ .items = &.{.{ .kind = .shell, .name = "Blue", .directory = "blue", .accept = "Y", .source = base }} };
    var opts: Options = .{ .running = &roots, .reroute = true, .preferred = roots[0] };
    var feedback: Feedback = .{};
    try std.testing.expectError(error.AmbiguousTarget, destinations(io, std.testing.allocator, a, base, plan, opts, &feedback));
    try std.testing.expect(feedback.recipient == null);
    opts.recipients = roots[0..1];
    try std.testing.expectError(error.InstallRefused, destinations(io, std.testing.allocator, a, base, plan, opts, &feedback));
    opts.recipients = roots[0..2];
    const targets = try destinations(io, std.testing.allocator, a, base, plan, opts, &feedback);
    try std.testing.expectEqualStrings(roots[1], feedback.recipient.?);
    try std.testing.expectEqualStrings("ghost/two/shell/blue", targets[0].dest);
}

test "publication protects running descendants but not similarly named packages or an active Shell" {
    const root = if (@import("builtin").os.tag == .windows) "C:\\ghost\\A" else "/ghost/A";
    const sep = std.fs.path.sep_str;
    try std.testing.expect(replaces(root, root));
    try std.testing.expect(replaces(root, root ++ sep ++ "child"));
    try std.testing.expect(!replaces(root, root ++ "2"));
    try std.testing.expect(!replaces(root ++ sep ++ "shell", root));
}

test "file association accepts only supported local archive extensions" {
    try std.testing.expect(isArchive("桜.NAR"));
    try std.testing.expect(isArchive("weather.Zip"));
    try std.testing.expect(!isArchive("weather.nar.exe"));
}
