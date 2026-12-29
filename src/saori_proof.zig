//! Linux side of the opt-in Wine experiment. No installed Ghost rules.
const std = @import("std");
const ipc = @import("ipc.zig");
const Ghost = @import("ghost.zig").Ghost;
const library = @import("library.zig");
const View = @import("karikeiyaku/root.zig").View;
const system = @import("platform/system.zig");
const protocol = @import("protocol.zig");
const charset = @import("charset.zig");
const Io = std.Io;
const Dir = Io.Dir;
const Allocator = std.mem.Allocator;
const Bytes = []const u8;
const mem = std.mem;
const testing = std.testing;

const probe = "probe-shiori.dll";
const sample = "saori_cpuid.dll";
const sample_sha256 = "6087961fce0a79509d228ddde3907fed0540147855f519c8536728894417bbeb";
const dir_options: Dir.OpenOptions = .{ .iterate = true, .follow_symlinks = false };

pub const Prepared = struct { view: View, reverse: ipc.Reverse };

fn authorized(root: ?Bytes, g: *const Ghost) bool {
    const parent = root orelse return false;
    if (!Dir.path.isAbsolute(parent) or !mem.eql(u8, parent, Dir.path.dirname(g.root) orelse return false)) return false;
    const relative = mem.cutPrefix(u8, g.dll, g.root) orelse return false;
    return mem.eql(u8, g.name, "YASSP CPUID Proof") and mem.eql(u8, relative, "/ghost/master/" ++ probe);
}

// Reject even an exact match if Wine could resolve a case-folded sibling.
fn exact(io: Io, a: Allocator, dir: Dir, name: Bytes) !Bytes {
    const actual = try library.childName(io, a, dir, name);
    if (!mem.eql(u8, name, actual)) return error.FileNotFound;
    return actual;
}

fn candidate(io: Io, a: Allocator, root: Bytes) !?Io.File {
    const package = try Dir.openDirAbsolute(io, root, dir_options);
    defer package.close(io);
    const ghost = try package.openDir(io, try exact(io, a, package, "ghost"), dir_options);
    defer ghost.close(io);
    const master = try ghost.openDir(io, try exact(io, a, ghost, "master"), dir_options);
    defer master.close(io);
    const modules = try master.openDir(io, try exact(io, a, master, "modules"), dir_options);
    defer modules.close(io);
    const name = try exact(io, a, modules, sample);
    const stat = try modules.statFile(io, name, .{ .follow_symlinks = false });
    if (stat.kind != .file) return error.InvalidFileType;
    if (stat.size != 225280) return null;
    const bytes = try library.readRegular(io, a, modules, name);
    var digest: [32]u8 = undefined;
    std.crypto.hash.sha2.Sha256.hash(bytes, &digest, .{});
    if (!mem.eql(u8, &std.fmt.bytesToHex(digest, .lower), sample_sha256)) return null;

    const engine = try exact(io, a, master, probe);
    const info = try master.statFile(io, engine, .{ .follow_symlinks = false });
    if (info.kind != .file or info.nlink != 1) return null;
    return try master.openFile(io, engine, .{ .follow_symlinks = false });
}

fn sameFile(io: Io, file: Io.File, expected: Bytes) !bool {
    const stat = try file.stat(io);
    if (stat.kind != .file or stat.size != expected.len) return false;
    var buf: [16384]u8 = undefined;
    var pos: usize = 0;
    while (pos < expected.len) {
        const part = buf[0..@min(buf.len, expected.len - pos)];
        if (try file.readPositionalAll(io, part, pos) != part.len or !mem.eql(u8, part, expected[pos..][0..part.len])) return false;
        pos += part.len;
    }
    return true;
}

pub fn prepare(io: Io, arena: Allocator, exe: Bytes, g: *const Ghost) !?Prepared {
    const root = if (std.c.getenv("YASSP_CPUID_PROOF_ROOT")) |value| mem.span(value) else null;
    if (!authorized(root, g)) return null;
    var scratch = std.heap.ArenaAllocator.init(std.heap.page_allocator);
    defer scratch.deinit();
    const a = scratch.allocator();
    const engine = (candidate(io, a, g.root) catch |err| switch (err) {
        error.FileNotFound, error.AmbiguousPath, error.UnsafePath, error.InvalidFileType, error.SymLinkLoop, error.NotDir => return null,
        else => return err,
    }) orelse return null;
    defer engine.close(io);

    const bin = Dir.path.dirname(exe) orelse return error.InvalidExecutablePath;
    const dir = try Dir.path.join(a, &.{ bin, "..", "fixtures" });
    const fixtures = try Dir.openDirAbsolute(io, dir, .{ .follow_symlinks = false });
    defer fixtures.close(io);
    const original = try library.readRegular(io, a, fixtures, probe);
    if (!try sameFile(io, engine, original)) return null;
    const bridge = try library.readRegular(io, a, fixtures, "cpuid-bridge.dll");
    const provider = try arena.create(Provider);
    provider.* = .{};
    system.native.identify(io, &provider.machine);
    return .{
        .view = try View.create(io, arena, g.root, g.dll, &.{
            .{ .path = "ghost/master/modules/" ++ sample, .content = bridge },
            .{ .path = "ghost/master/" ++ probe, .content = original },
        }),
        .reverse = .{ .context = provider, .dispatch = dispatch },
    };
}

const Provider = struct {
    machine: system.Machine = .{},
    seq: u64 = 0,

    fn trace(self: *Provider, key: Bytes) void {
        self.seq += 1;
        std.debug.print("cpuid-proof pid={d} seq={d} key={s}\n", .{ std.os.linux.getpid(), self.seq, key });
    }
};

pub fn closed() void {
    std.debug.print("cpuid-proof pid={d} closed\n", .{std.os.linux.getpid()});
}

fn dispatch(context: *anyopaque, _: Io, arena: Allocator, input: Bytes) anyerror!Bytes {
    const self: *Provider = @ptrCast(@alignCast(context));
    const bad = "SAORI/1.0 400 Bad Request\r\n\r\n";
    const empty = "SAORI/1.0 204 No Content\r\n\r\n";
    const ok = "SAORI/1.0 200 OK\r\nCharset: {s}\r\n";
    const message = protocol.parse(arena, input) catch |err| switch (err) {
        error.OutOfMemory => return err,
        else => return bad,
    };
    if (message.protocol != .saori) return bad;
    const method = message.method orelse return bad;
    const encoding = message.get("Charset") orelse "UTF-8";
    if (!std.ascii.eqlIgnoreCase(encoding, "UTF-8") and !std.ascii.eqlIgnoreCase(encoding, "Shift_JIS")) return bad;
    if (mem.eql(u8, method, "GET Version")) {
        self.trace("version");
        return arena.print(ok ++ "\r\n", .{encoding});
    }
    if (!mem.eql(u8, method, "EXECUTE")) return bad;
    const key = message.get("Argument0") orelse return bad;
    const machine = &self.machine;
    var number: [10]u8 = undefined;
    const result: Bytes = if (mem.eql(u8, key, "cpu.num"))
        (if (machine.count) |n| try std.fmt.bufPrint(&number, "{d}", .{n}) else "")
    else if (mem.eql(u8, key, "cpu.vender"))
        machine.vendor.slice()
    else if (mem.eql(u8, key, "cpu.name"))
        machine.cpu_name.slice()
    else if (mem.eql(u8, key, "os.name"))
        machine.name.slice()
    else if (mem.eql(u8, key, "platform"))
        "yassp"
    else
        return empty;
    self.trace(key);
    if (result.len == 0) return empty;
    const encoded = charset.encode(arena, result, encoding) catch |err| switch (err) {
        error.UnrepresentableCharacter => return "SAORI/1.0 500 Internal Server Error\r\n\r\n",
        else => return err,
    };
    return arena.print(ok ++ "Result: {s}\r\n\r\n", .{ encoding, encoded });
}

test "CPUID responses preserve the requested encoding and recover after bad requests" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    var provider: Provider = .{ .machine = .{ .count = 12 } };
    provider.machine.vendor.set("GenuineIntel");
    provider.machine.name.set("日本");
    const execute = "EXECUTE SAORI/1.0\r\n";
    const ok = "SAORI/1.0 200 OK\r\nCharset: UTF-8\r\n";
    const bad = "SAORI/1.0 400 Bad Request\r\n\r\n";
    const empty = "SAORI/1.0 204 No Content\r\n\r\n";
    for ([_]struct { Bytes, Bytes }{
        .{ "GET Version SAORI/1.0\r\n\r\n", ok ++ "\r\n" },
        .{ "GET SHIORI/3.0\r\n\r\n", bad },
        .{ "GET Version SAORI/1.1\r\n\r\n", bad },
        .{ "SAORI/1.0 200 OK\r\n\r\n", bad },
        .{ execute ++ "Argument0: cpu.num\r\n", bad },
        .{ execute ++ "Argument1: platform\r\n\r\n", bad },
        .{ execute ++ "Argument0: \r\nArgument1: platform\r\n\r\n", empty },
        .{ execute ++ "Argument0: cpu.vendor\r\n\r\n", empty },
        .{ execute ++ "Argument0: cpu.name\r\n\r\n", empty },
        .{ execute ++ "Argument0: cpu.num\r\nCharset: GBK\r\n\r\n", bad },
        .{ execute ++ "Argument0: cpu.num\r\n\r\n", ok ++ "Result: 12\r\n\r\n" },
        .{ execute ++ "Argument0: cpu.vender\r\n\r\n", ok ++ "Result: GenuineIntel\r\n\r\n" },
        .{ execute ++ "Argument0: os.name\r\nCharset: Shift_JIS\r\n\r\n", "SAORI/1.0 200 OK\r\nCharset: Shift_JIS\r\nResult: \x93\xfa\x96\x7b\r\n\r\n" },
        .{ execute ++ "Argument0: os.name\r\n\r\n", ok ++ "Result: 日本\r\n\r\n" },
        .{ execute ++ "Argument0: platform\r\n\r\n", ok ++ "Result: yassp\r\n\r\n" },
    }) |case| {
        try testing.expectEqualStrings(case[1], try dispatch(&provider, testing.io, pool.allocator(), case[0]));
    }
    provider.machine.name.set("𐐷");
    try testing.expectEqualStrings("SAORI/1.0 500 Internal Server Error\r\n\r\n", try dispatch(&provider, testing.io, pool.allocator(), execute ++ "Argument0: os.name\r\nCharset: Shift_JIS\r\n\r\n"));
    provider.machine.count = null;
    try testing.expectEqualStrings(empty, try dispatch(&provider, testing.io, pool.allocator(), execute ++ "Argument0: cpu.num\r\n\r\n"));
}

test "CPUID authorization is for a named probe immediately under an explicit absolute test root" {
    var g: Ghost = .{
        .root = "/tmp/test/A",
        .name = "YASSP CPUID Proof",
        .dll = "/tmp/test/A/ghost/master/probe-shiori.dll",
        .sakura = "Alice",
        .kero = "Bob",
        .shell = "",
        .default_surface = 0,
        .charset = "UTF-8",
        .alpha = null,
    };
    try testing.expect(authorized("/tmp/test", &g));
    try testing.expect(!authorized(null, &g));
    try testing.expect(!authorized("/tmp", &g));
    try testing.expect(!authorized("test", &g));
    g.name = "Other";
    try testing.expect(!authorized("/tmp/test", &g));
    g.name = "YASSP CPUID Proof";
    g.dll = "/tmp/test/B/ghost/master/probe-shiori.dll";
    try testing.expect(!authorized("/tmp/test", &g));
}

test "CPUID rejects renamed, linked, non-regular, conflicting and same-size modified samples before staging" {
    const io = testing.io;
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    var tmp = testing.tmpDir(.{ .iterate = true });
    defer tmp.cleanup();
    try tmp.dir.createDirPath(io, "ghost/master/modules");
    const root = try tmp.dir.realPathFileAlloc(io, ".", a);
    const name = "ghost/master/modules/saori_cpuid.dll";
    const data = try a.alloc(u8, 225280);
    @memset(data, 0);
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/probe-shiori.dll", .data = "probe" });
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/modules/other.dll", .data = data });
    try testing.expectError(error.FileNotFound, candidate(io, a, root));
    try tmp.dir.symLink(io, "other.dll", name, .{});
    try testing.expectError(error.UnsafePath, candidate(io, a, root));
    try tmp.dir.deleteFile(io, name);
    try tmp.dir.createDirPath(io, name);
    try testing.expectError(error.InvalidFileType, candidate(io, a, root));
    try tmp.dir.deleteDir(io, name);
    try tmp.dir.writeFile(io, .{ .sub_path = name, .data = data });
    try testing.expect(try candidate(io, a, root) == null);
    try tmp.dir.writeFile(io, .{ .sub_path = "ghost/master/modules/SAORI_CPUID.DLL", .data = "conflict" });
    try testing.expectError(error.AmbiguousPath, candidate(io, a, root));
}
