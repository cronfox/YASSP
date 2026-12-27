//! Script selectors never name a filesystem destination or a URL. Resolve
//! them in the requester's installed catalog, then freeze the selection and
//! effective resource URLs before entering the supervisor's modal loop.
const std = @import("std");
const t = @import("../../live_types.zig");
const lang = @import("../../i18n.zig");
const library = @import("../../library.zig");
const Kind = @import("../../nar/types.zig").Kind;
const Guard = @import("../../explorer.zig").Guard;
const jobs = @import("../jobs.zig");
const catalog = @import("../catalog.zig");
const model = @import("../model.zig");
const http = @import("../http.zig");
const events = @import("events.zig");
const Io = std.Io;
const Allocator = std.mem.Allocator;
const Bytes = t.Bytes;
const testing = std.testing;
const max_targets = 16;
const Target = struct { kind: Kind, name: Bytes = "" };

fn eq(left: Bytes, right: Bytes) bool {
    return std.mem.eql(u8, left, right);
}

fn safeText(value: Bytes) bool {
    if (!std.unicode.utf8ValidateSlice(value)) return false;
    for (value) |byte| if (std.ascii.isControl(byte)) return false;
    return true;
}

pub const Request = struct {
    targets: [max_targets]Target = undefined,
    count: usize = 0,
    options: events.Options = .{ .source = .script },
    check: bool = false,
    invalid: bool = false,

    fn add(self: *Request, kind: Kind, name: Bytes) void {
        if (self.count == max_targets or name.len > 512 or !safeText(name)) {
            self.invalid = true;
            return;
        }
        for (self.targets[0..self.count]) |prior| {
            if (prior.kind == kind and eq(prior.name, name)) {
                self.invalid = true;
                return;
            }
        }
        self.targets[self.count] = .{ .kind = kind, .name = name };
        self.count += 1;
    }

    fn option(self: *Request, value: Bytes) void {
        if (eq(value, "checkonly")) {
            self.check = true;
        } else if (eq(value, "testonly")) {
            self.options.test_only = true;
        } else if (eq(value, "recovery")) {
            self.options.recovery = true;
        } else self.invalid = true;
    }

    pub fn parse(args: []const Bytes) Request {
        var req: Request = .{};
        if (args.len == 0) return .{ .invalid = true };
        const named = eq(args[0], "updateother");
        if (named) req.options.source = .other;
        if (args.len > max_targets + 4) {
            // Reject as one request, without building a partial batch. Even
            // the final option can determine which result the caller awaits.
            const check = if (named) "--option=checkonly" else "checkonly";
            for (args[1..]) |arg| {
                if (eq(arg, check)) {
                    req.check = true;
                    break;
                }
            }
            req.invalid = true;
        } else if (named) {
            for (args[1..]) |arg| {
                const key, const name = std.mem.cutScalar(u8, arg, '=') orelse {
                    req.invalid = true;
                    continue;
                };
                if (eq(key, "--option")) {
                    req.option(name);
                    continue;
                }
                for ([_]Kind{ .shell, .balloon, .plugin, .headline, .language }) |kind| {
                    if (name.len != 0 and std.mem.startsWith(u8, key, "--") and eq(key[2..], kind.name())) {
                        req.add(kind, name);
                        break;
                    }
                } else req.invalid = true;
            }
        } else if (eq(args[0], "updatebymyself") or (eq(args[0], "update") and args.len >= 2)) {
            const myself = eq(args[0], "updatebymyself");
            // The default subscription is the Ghost itself; the explicit
            // compound form also requests the active Shell and/or Balloon.
            const selector = if (myself or eq(args[1], "all")) "ghost" else args[1];
            var parts = std.mem.splitScalar(u8, selector, '+');
            while (parts.next()) |part| {
                for ([_]Kind{ .ghost, .shell, .balloon }) |kind| {
                    if (eq(part, kind.name())) {
                        req.add(kind, "");
                        break;
                    }
                } else req.invalid = true;
            }
            const first: usize = if (myself) 1 else 2;
            for (args[first..]) |arg| req.option(arg);
        } else req.invalid = true;
        if (req.count == 0 or (req.check and req.options.test_only)) req.invalid = true;
        return req;
    }

    pub fn failures(self: *const Request, a: Allocator, err: anyerror) ![]const t.Event {
        const out = try a.alloc(t.Event, @max(self.count, 1) + 1);
        var batch: jobs.Batch = .{};
        if (self.count == 0) {
            // A malformed selector has no target to identify in Reference3
            // or in a result record. Do not invent a package on its behalf.
            const refs = try a.create([5]?Bytes);
            refs.* = .{ "paramerror", null, null, null, "script" };
            out[0] = .{
                .id = if (self.check) "OnUpdateCheckFailure" else if (self.options.source == .other) "OnUpdateOtherFailure" else "OnUpdateFailure",
                .external = true,
                .refs = refs,
            };
        }
        for (self.targets[0..self.count], out[0..self.count]) |target, *event| {
            var progress: events.Progress = .{ .kind = target.kind, .options = self.options, .check = self.check };
            var buf: [20]u8 = undefined;
            const reason = progress.reason(err, &buf);
            event.* = progress.failed(reason, try a.create([5]?Bytes));
            try batch.add(a, target.kind, target.name, .{ .failure = .{ .reason = reason } });
        }
        out[out.len - 1] = batch.event(self.check, self.options.source == .other);
        return out;
    }
};

pub const Pending = struct {
    owner: model.Id,
    request: Request,
    memory: std.heap.ArenaAllocator,

    pub fn init(gpa: Allocator, owner: model.Id, req: Request) !Pending {
        var pending = Pending{ .owner = owner, .request = req, .memory = .init(gpa) };
        errdefer pending.memory.deinit();
        for (pending.request.targets[0..req.count]) |*target| {
            if (target.name.len != 0) target.name = try pending.memory.allocator().dupe(u8, target.name);
        }
        return pending;
    }
};

pub fn origin1(a: Allocator, owner: ?model.Id, guard: Guard) !bool {
    const id = owner orelse return false;
    return eq(try guard.update_query(guard.context, a, id, .{ .id = "useorigin1" }), "1");
}

pub fn address(a: Allocator, job: *jobs.Job, index: usize, row: *const model.Row, guard: Guard) !void {
    const pkg = &job.packages[index];
    const entry = row.entry;
    if (!safeText(pkg.name) or !safeText(pkg.path)) return error.InvalidDescriptor;
    if (entry.homeurl.len != 0) {
        _ = try http.parse(entry.homeurl);
        if (std.mem.findAny(u8, entry.homeurl, "?#") != null) return error.InvalidUrl;
    }
    const override = if (job.owner) |owner| blk: {
        if (pkg.kind == .ghost) {
            if (!row.current or (job.options.source == .explorer and entry.homeurl.len != 0)) break :blk "";
            break :blk try guard.update_query(guard.context, a, owner, .{ .id = "homeurl" });
        }
        const author = if (entry.craftmanname.len == 0) entry.author else entry.craftmanname;
        break :blk try guard.update_query(guard.context, a, owner, .{
            .id = "other_homeurl_override",
            .refs = &.{ pkg.kind.name(), pkg.name, author, entry.pack.folder, entry.homeurl },
        });
    } else "";
    if (override.len != 0) {
        const uri = try http.parse(override);
        if (std.mem.findAny(u8, override, "?#") != null) return error.InvalidUrl;
        if (std.ascii.startsWithIgnoreCase(entry.homeurl, "https:") and !eq(uri.scheme, "https")) return error.InsecureRedirect;
        pkg.address = try job.memory.allocator().dupe(u8, override);
    } else if (entry.homeurl.len == 0) return error.InvalidUrl;
}

fn select(entries: []const catalog.Entry, target: Target, owner: model.Active) ?catalog.Entry {
    const path = switch (target.kind) {
        .ghost => owner.root,
        .shell => if (owner.state) |s| s.shell else "",
        .balloon => if (owner.state) |s| s.balloon else "",
        else => "",
    };
    var found: ?catalog.Entry = null;
    for (entries) |entry| {
        if (target.name.len != 0) {
            if (!eq(entry.pack.name, target.name)) continue;
        } else if (path.len == 0 or !library.samePath(path, entry.pack.path)) continue;
        if (found != null) return null;
        found = entry;
    }
    return found;
}

pub const Plan = struct {
    job: *jobs.Job,
    rows: []const *const model.Row,
    check: bool,

    pub fn confirm(self: Plan, a: Allocator, view: anytype) !void {
        const job = self.job;
        if (!safeText(job.owner_name)) return error.InvalidDescriptor;
        var details: std.ArrayList(u8) = .empty;
        try details.print(a, "{s}\n", .{job.owner_name});
        if (job.options.recovery) try details.print(a, "{s}\n", .{lang.text(.ex_update_recovery)});
        try details.append(a, '\n');
        var valid = false;
        for (job.packages) |pkg| {
            if (pkg.rejected != null) continue;
            valid = true;
            try details.print(a, "[{s}] {s}\n{s}\n{s}\n\n", .{ pkg.kind.name(), pkg.name, pkg.path, pkg.address });
        }
        if (!valid) return error.InvalidSelection;
        // Do not let wx truncate the confirmation or hide a later target.
        if (details.items.len > 8192) return error.InvalidSelection;
        const key: lang.Key = if (self.check) .ex_confirm_network else if (job.options.test_only) .ex_confirm_update_test else .ex_confirm_script_update;
        if (!try view.confirm(a, key, details.items)) return error.TermsDeclined;
    }

    pub fn start(self: Plan, a: Allocator, guard: Guard) !void {
        const job = self.job;
        var holds: std.ArrayList(Bytes) = .empty;
        for (self.rows, job.packages) |row, *pkg| {
            if (pkg.rejected != null) continue;
            row.verify(job.io, a) catch |err| {
                pkg.rejected = err;
                continue;
            };
            if (!self.check and !job.options.test_only and !pkg.occupied and (pkg.kind == .shell or pkg.kind == .balloon))
                try holds.append(job.memory.allocator(), pkg.path);
        }
        if (holds.items.len != 0) try guard.reserve(guard.context, a, holds.items);
        errdefer if (holds.items.len != 0) guard.reserve(guard.context, a, &.{}) catch |err| std.log.warn("release packages: {t}", .{err});
        job.action = if (self.check) .check else .update;
        try job.start();
    }
};

pub fn prepare(io: Io, gpa: Allocator, a: Allocator, base: Bytes, exe: Bytes, owner: model.Active, req: *const Request, guard: Guard) !Plan {
    if (req.invalid) return error.InvalidSelection;
    var lists = std.EnumArray(Kind, ?[]const catalog.Entry).initFill(null);
    const rows = try a.alloc(*const model.Row, req.count);
    const entries = try a.alloc(model.Row, req.count);
    const targets = req.targets[0..req.count];
    for (targets, rows, entries) |target, *slot, *row| {
        const list = lists.getPtr(target.kind);
        if (list.* == null) list.* = try catalog.list(io, a, base, target.kind, owner.root);
        const entry = select(list.*.?, target, owner) orelse catalog.Entry{ .pack = .{ .path = "", .name = target.name } };
        row.* = .{ .entry = entry, .key = entry.pack.path, .current = target.name.len == 0 };
        slot.* = row;
    }
    const job = try jobs.Job.prepare(io, gpa, base, exe, owner.id, owner.name, targets[0].kind, rows);
    errdefer job.destroy();
    job.options = req.options;
    if (!req.check) job.options.origin1 = try origin1(a, owner.id, guard);
    for (targets, rows, job.packages, 0..) |target, row, *pkg, i| {
        pkg.kind = target.kind;
        if (pkg.path.len == 0) {
            pkg.rejected = error.InvalidSelection;
            continue;
        }
        try row.verify(io, a);
        address(a, job, i, row, guard) catch |err| switch (err) {
            error.InvalidDescriptor, error.InvalidUrl, error.InsecureRedirect => pkg.rejected = err,
            else => return err,
        };
    }
    return .{ .job = job, .rows = rows, .check = req.check };
}

test "script update grammar preserves explicit order and repeated kinds but rejects contradictory options and platform" {
    const explicit = Request.parse(&.{ "update", "balloon+ghost+shell", "recovery", "testonly" });
    try testing.expect(!explicit.invalid and explicit.options.recovery and explicit.options.test_only);
    try testing.expectEqual(3, explicit.count);
    try testing.expectEqual(.balloon, explicit.targets[0].kind);
    try testing.expectEqual(.ghost, explicit.targets[1].kind);
    try testing.expectEqual(.shell, explicit.targets[2].kind);
    const named = Request.parse(&.{ "updateother", "--shell=A", "--shell=B", "--plugin=One", "--headline=News", "--language=ja", "--balloon=Rain", "--option=checkonly" });
    try testing.expect(!named.invalid and named.check);
    try testing.expectEqualStrings("B", named.targets[1].name);
    try testing.expectEqual(.language, named.targets[4].kind);
    try testing.expectEqual(.balloon, named.targets[5].kind);
    try testing.expect(Request.parse(&.{ "update", "platform" }).invalid);
    try testing.expect(Request.parse(&.{ "updateother", "--ghost=foreign" }).invalid);
    try testing.expect(Request.parse(&.{ "update", "ghost+ghost" }).invalid);
    try testing.expect(Request.parse(&.{ "updatebymyself", "checkonly", "testonly" }).invalid);
    try testing.expect(Request.parse(&.{ "updateother", "--plugin=One\x01OK", "--option=checkonly" }).invalid);
    try testing.expect(Request.parse(&.{ "update", "all", "unknown" }).invalid);
}

test "script update oversized named checks retain the check failure and extended summary family" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var args: [21]Bytes = undefined;
    args[0] = "updateother";
    for (args[1..20], 1..) |*arg, i| arg.* = try a.print("--plugin=Plugin{d}", .{i});
    args[20] = "--option=checkonly";
    const req = Request.parse(&args);
    try testing.expect(req.invalid);
    const replies = try req.failures(a, error.InvalidSelection);
    try testing.expectEqualStrings("OnUpdateCheckFailure", replies[0].id);
    try testing.expectEqualStrings("paramerror", replies[0].refs[0].?);
    try testing.expectEqualStrings("OnUpdateCheckResultEx", replies[replies.len - 1].id);
    args[20] = "--option=recovery";
    const full = Request.parse(&args);
    try testing.expect(full.invalid);
    const rejected = try full.failures(a, error.InvalidSelection);
    try testing.expectEqualStrings("OnUpdateOtherFailure", rejected[0].id);
    try testing.expectEqualStrings("OnUpdateResultEx", rejected[rejected.len - 1].id);
}

test "script update rejection reports ordered named failures without a forged begin" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const req = Request.parse(&.{ "updateother", "--shell=Rain", "--balloon=Cloud", "--option=checkonly" });
    const replies = try req.failures(pool.allocator(), error.TermsDeclined);
    try testing.expectEqual(3, replies.len);
    try testing.expectEqualStrings("OnUpdateCheckFailure", replies[0].id);
    try testing.expectEqualStrings("artificial", replies[0].refs[0].?);
    try testing.expectEqualStrings("script", replies[1].refs[4].?);
    try testing.expectEqualStrings("OnUpdateCheckResultEx", replies[2].id);
    try testing.expectEqualStrings("Rain\x01shell\x01NG\x01artificial", replies[2].refs[0].?);
    try testing.expectEqualStrings("Cloud\x01balloon\x01NG\x01artificial", replies[2].refs[1].?);
    for (replies) |reply| try testing.expect(!reply.update_started and reply.external);
    const invalid = Request.parse(&.{ "updateother", "--option=checkonly", "--folder=/tmp/plugin" });
    const rejected = try invalid.failures(pool.allocator(), error.InvalidSelection);
    try testing.expectEqualStrings("paramerror", rejected[0].refs[0].?);
    try testing.expect(rejected[0].refs[3] == null);
    try testing.expectEqualStrings("OnUpdateCheckResultEx", rejected[1].id);
    try testing.expectEqual(0, rejected[1].refs.len);
}

test "script update prefers the resident homeurl, pins effective URLs at consent and rejects ambiguous names" {
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const io = testing.io;
    inline for (.{ "ghost/demo/ghost/master", "ghost/demo/shell/rain", "balloon/a", "groups/g/balloon/b" }, .{ "Demo", "Rain", "Cloud", "Cloud" }) |root, name| {
        try tmp.dir.createDirPath(io, root);
        try tmp.dir.writeFile(io, .{ .sub_path = root ++ "/descript.txt", .data = "charset,UTF-8\nname," ++ name ++ "\nsakura.name,S\ncraftmanname,Maker\nhomeurl,https://old.example/\n" });
    }
    const base = try tmp.dir.realPathFileAlloc(io, ".", a);
    const owner: model.Active = .{
        .id = @splat(1),
        .name = "Demo",
        .root = try tmp.dir.realPathFileAlloc(io, "ghost/demo", a),
        .state = .{ .shell = try tmp.dir.realPathFileAlloc(io, "ghost/demo/shell/rain", a), .balloon = "" },
    };
    const Fixture = struct {
        fn query(_: *anyopaque, _: Allocator, _: model.Id, event: t.Event) !Bytes {
            if (eq(event.id, "homeurl")) return "https://owner.example/";
            if (eq(event.id, "useorigin1")) return "1";
            try testing.expectEqualStrings("other_homeurl_override", event.id);
            for (event.refs, [_]Bytes{ "shell", "Rain", "Maker", "rain", "https://old.example/" }) |got, want| try testing.expectEqualStrings(want, got.?);
            return "https://shell.example/";
        }
        fn confirm(_: @This(), _: Allocator, key: lang.Key, text: Bytes) !bool {
            try testing.expectEqual(.ex_confirm_update_test, key);
            try testing.expect(std.mem.find(u8, text, "https://owner.example/") != null);
            try testing.expect(std.mem.find(u8, text, "https://shell.example/") != null);
            try testing.expect(std.mem.find(u8, text, "old.example") == null);
            return false;
        }
    };
    var fixture = Fixture{};
    const guard: Guard = .{ .context = &fixture, .owner_name = owner.name, .update_query = Fixture.query, .reserve = undefined, .check = undefined, .check_dialogue = undefined, .creating = undefined, .moved = undefined };
    const req = Request.parse(&.{ "update", "ghost+shell", "testonly" });
    const plan = try prepare(io, testing.allocator, a, base, "", owner, &req, guard);
    defer plan.job.destroy();
    try testing.expect(plan.job.options.origin1);
    try testing.expectError(error.TermsDeclined, plan.confirm(a, fixture));
    const other = Request.parse(&.{ "updateother", "--balloon=Cloud", "--plugin=Missing" });
    const missing = try prepare(io, testing.allocator, a, base, "", owner, &other, guard);
    defer missing.job.destroy();
    try testing.expectEqual(error.InvalidSelection, missing.job.packages[0].rejected.?);
    try testing.expectEqual(error.InvalidSelection, missing.job.packages[1].rejected.?);
}
