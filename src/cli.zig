const std = @import("std");
const builtin = @import("builtin");
const model = @import("surface/model.zig");
const surface = @import("surface.zig");
const balloon = @import("balloon.zig");
const png = @import("surface/png.zig");
const compare = @import("surface/compare.zig");
const host = @import("host.zig");
const inspect = @import("cli/inspect.zig");
const ipc = @import("ipc.zig");
const socket = @import("sstp/socket.zig");
const direct = @import("sstp/direct.zig");
const Bytes = []const u8;
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Writer = Io.Writer;
const testing = std.testing;
const transport = @import("shiori_transport");

const help =
    \\YASSP | Yet Another SakuraScript Player
    \\
    \\  yassp [--profile ABSOLUTE_DIR] [--ghost NAME_OR_DIR ...] [--balloon NAME_OR_DIR] [--trace]
    \\        [--verbose]                   structured runtime traces on stderr, no raw packets
    \\        [--log-window]                open the developer runtime log at startup
    \\        [--log-shiori]                also capture eligible SHIORI wire pairs in memory
    \\        [--explorer]                  choose one or more Ghosts in the desktop Explorer
    \\        [--sstp-listen PORT|none] [--headless [--limit N]] [--direct]
    \\        Linux: --direct[=ninix-kagari|ninixw] publishes /ninix; headless Direct excludes TCP
    \\        [--media | --no-media]         override saved music and video sharing for this run
    \\        [--allow-empty-recycle-bin-once] Windows desktop: allow one prompt, then Windows confirmation
    \\  yassp FILE.nar [--ghost TARGET]     install a local package without running it
    \\  yassp --install [--accept-terms SHA256] FILE.nar [--ghost TARGET]
    \\  With no arguments, start the desktop using the last installed Ghost.
    \\  YASSP_HOME overrides .portable beside the executable and the user data folder.
    \\
    \\  render  SHELL ID [-o PNG] [--compare PNG] [selection...]
    \\  preview SHELL ID [selection...]
    \\  selection: --scope N, --base, --frame A:P, --bind A, --unbind A
    \\  balloon DIR ID [-o PNG] [--compare PNG] | --preview
    \\    [--scope N] [--input] [--text TEXT | --text-file FILE|-] [--scroll N]
    \\    [--choice TEXT]... [--anchor TEXT]... [--visited TEXT]... [--select N]
    \\    [--font NAME] [--font-height PX] [--disabled] [--placeholder] [--pressed ok|cancel|mode]
    \\    [--marker] [--wait] [--online N] [--sender TEXT] [--number TEXT] [--up] [--down]
    \\    [--shell SHELL [--surface ID]]     literal text, not SakuraScript
    \\  parse-script | parse-message | parse-fmo | parse-link | parse-updates [FILE|-]
    \\
    \\  boot GHOST...                       print OnBoot responses and close
    \\  request GHOST [FILE|-]              send a SHIORI/2.x or 3.0 request after OnBoot
    \\  snapshot GHOST ID -o PNG             render in the Ghost process
    \\  module TYPE PATH [FILE|-]           call an isolated shiori, plugin, headline or saori
    \\  biff-config GHOST PROVIDER ID ALIAS  print a mail grant as JSON without loading SHIORI
    \\  wine-prefixes                       list usable Linux Wine prefixes without running Wine
    \\  stdio MODE FILE PROGRAM [ARG]...    direct shiolink or shiori-exe exchange
    \\  send PORT [FILE|-]                  loopback SSTP or SSTP over HTTP
    \\  direct TARGET [FILE|-]              DirectSSTP by name, UUID (Linux) or HWND (Windows)
    \\
    \\SHELL is an unpacked shell directory. GHOST contains ghost/master and shell/.
    \\Only start trusted Ghosts, modules and programs. Isolation is not a sandbox.
    \\The default listener is 127.0.0.1:9801. Use - for stdin. Wire messages use CRLF.
    \\
;

const Command = enum {
    render,
    preview,
    balloon,
    @"parse-script",
    @"parse-message",
    @"parse-fmo",
    @"parse-link",
    @"parse-updates",
    boot,
    request,
    snapshot,
    module,
    @"biff-config",
    @"wine-prefixes",
    stdio,
    send,
    direct,
};

const Options = struct {
    output: ?Bytes = null,
    reference: ?Bytes = null,
    selection: model.Selection = .{},
};

fn is(a: Bytes, b: Bytes) bool {
    return std.mem.eql(u8, a, b);
}

fn number(comptime T: type, value: Bytes) !T {
    for (value) |c| if (!std.ascii.isDigit(c)) return error.InvalidNumber;
    return std.fmt.parseUnsigned(T, value, 10) catch error.InvalidNumber;
}

fn options(arena: Allocator, args: []const Bytes) !Options {
    var opt: Options = .{};
    var frames: std.ArrayList(model.Frame) = .empty;
    var binds: std.ArrayList(u32) = .empty;
    var unbinds: std.ArrayList(u32) = .empty;
    var i: usize = 0;
    while (i < args.len) {
        const flag = args[i];
        i += 1;
        if (is(flag, "--base")) {
            opt.selection.defaults = false;
            continue;
        }
        if (i == args.len) return error.MissingArgument;
        const value = args[i];
        i += 1;
        if (is(flag, "-o")) {
            if (opt.output != null) return error.DuplicateOutput;
            opt.output = value;
        } else if (is(flag, "--compare")) {
            if (opt.reference != null) return error.DuplicateReference;
            opt.reference = value;
        } else if (is(flag, "--frame")) {
            const colon = std.mem.findScalar(u8, value, ':') orelse return error.InvalidFrame;
            const id = try number(u32, value[0..colon]);
            const pattern = try number(u32, value[colon + 1 ..]);
            for (frames.items) |f| if (f.animation == id) return error.DuplicateFrame;
            try frames.append(arena, .{ .animation = id, .pattern = pattern });
        } else if (is(flag, "--scope")) {
            opt.selection.scope = try number(u32, value);
        } else if (is(flag, "--bind") or is(flag, "--unbind")) {
            const id = try number(u32, value);
            if (std.mem.findScalar(u32, binds.items, id) != null or
                std.mem.findScalar(u32, unbinds.items, id) != null) return error.DuplicateBind;
            const list = if (is(flag, "--bind")) &binds else &unbinds;
            try list.append(arena, id);
        } else return error.UnknownOption;
    }
    opt.selection.frames = frames.items;
    opt.selection.binds = binds.items;
    opt.selection.unbinds = unbinds.items;
    return opt;
}

fn input(io: Io, arena: Allocator, args: []const Bytes) !Bytes {
    if (args.len > 1) return error.UnexpectedArgument;
    const limit: Io.Limit = .limited(ipc.max_payload + 1);
    if (args.len == 1 and !is(args[0], "-")) return Io.Dir.cwd().readFileAlloc(io, args[0], arena, limit);
    var buffer: [8192]u8 = undefined;
    var stdin = Io.File.stdin().readerStreaming(io, &buffer);
    return stdin.interface.allocRemaining(arena, limit);
}

fn save(io: Io, path: Bytes, data: Bytes) !void {
    var file = try Io.Dir.cwd().createFileAtomic(io, path, .{ .replace = true });
    defer file.deinit(io);
    try file.file.writeStreamingAll(io, data);
    try file.replace(io);
}

fn show(io: Io, gpa: Allocator, bitmap: model.Bitmap) !u8 {
    defer gpa.free(bitmap.pixels);
    const ui = @import("platform.zig").Native;
    if (ui == void) return error.UnsupportedPlatform;
    try ui.preview.show(io, gpa, bitmap);
    return 0;
}

fn draw(io: Io, gpa: Allocator, arena: Allocator, cmd: Command, args: []const Bytes, out: *Writer) !u8 {
    if (args.len < 2) return error.MissingArgument;
    const id = try number(u32, args[1]);
    const opt = try options(arena, args[2..]);
    if (cmd == .render and opt.output == null and opt.reference == null) return error.MissingOutput;
    if (cmd == .preview and (opt.output != null or opt.reference != null)) return error.UnexpectedArgument;
    if (cmd == .preview) {
        const canvas = blk: {
            var scratch = std.heap.ArenaAllocator.init(gpa);
            defer scratch.deinit();
            break :blk try surface.renderWithOptions(io, scratch.allocator(), args[0], id, opt.selection, .{ .output = gpa });
        };
        return show(io, gpa, canvas.bitmap);
    }
    const canvas = try surface.render(io, arena, args[0], id, opt.selection, null);
    try out.print("surface={d}", .{id});
    return writeCanvas(io, arena, canvas, opt.output, opt.reference, out);
}

fn writeCanvas(io: Io, arena: Allocator, canvas: model.Canvas, destination: ?Bytes, reference_path: ?Bytes, out: *Writer) !u8 {
    const bitmap = canvas.bitmap;
    var mismatch = false;
    try out.print(" size={d}x{d} origin={d},{d}", .{ bitmap.width, bitmap.height, canvas.x, canvas.y });
    if (reference_path) |path| {
        const reference = try Io.Dir.cwd().readFileAlloc(io, path, arena, .limited(256 * 1024 * 1024));
        const expected = (try png.decode(arena, reference)).bitmap;
        if (destination) |output| {
            const cwd = Io.Dir.cwd();
            if (cwd.realPathFileAlloc(io, output, arena)) |dest| {
                if (is(dest, try cwd.realPathFileAlloc(io, path, arena))) return error.WouldOverwriteReference;
            } else |err| if (err != error.FileNotFound) return err;
        }
        if (compare.pixels(bitmap, expected)) |diff| {
            try out.print(" different={d} max_delta={d}", .{ diff.count, diff.max_delta });
            if (diff.first) |first| {
                mismatch = true;
                try out.print(" first={d},{d} actual={x} expected={x}", .{
                    first.x, first.y, std.mem.asBytes(&first.actual), std.mem.asBytes(&first.expected),
                });
            }
        } else |err| switch (err) {
            error.SizeMismatch => {
                mismatch = true;
                try out.print(" expected_size={d}x{d}", .{ expected.width, expected.height });
            },
        }
    }
    if (destination) |path| try save(io, path, try png.encode(arena, bitmap));
    try out.writeByte('\n');
    return if (mismatch) 2 else 0;
}

const BalloonArgs = struct {
    opt: balloon.Options = .{},
    shell: ?Bytes = null,
    surface_id: u32 = 0,
    output: ?Bytes = null,
    reference: ?Bytes = null,
    preview: bool = false,
};

fn balloonArgs(io: Io, arena: Allocator, args: []const Bytes) !BalloonArgs {
    const Flag = enum {
        output,
        compare,
        preview,
        scope,
        input,
        text,
        @"text-file",
        choice,
        anchor,
        visited,
        select,
        scroll,
        font,
        @"font-height",
        disabled,
        placeholder,
        pressed,
        marker,
        wait,
        online,
        sender,
        number,
        up,
        down,
        shell,
        surface,
    };
    var seen: std.enums.EnumSet(Flag) = .empty;
    var labels: std.ArrayList(balloon.model.Label) = .empty;
    var result: BalloonArgs = .{};
    var file: ?Bytes = null;
    var i: usize = 0;
    while (i < args.len) {
        const arg = args[i];
        i += 1;
        const flag = if (is(arg, "-o")) Flag.output else std.meta.stringToEnum(Flag, std.mem.cutPrefix(u8, arg, "--") orelse return error.UnknownOption) orelse return error.UnknownOption;
        if (seen.contains(flag) and flag != .choice and flag != .anchor and flag != .visited)
            return error.DuplicateOption;
        seen.insert(flag);
        switch (flag) {
            .preview => result.preview = true,
            inline .input, .disabled, .placeholder, .marker, .wait, .up, .down => |key| @field(result.opt, @tagName(key)) = true,
            else => {
                if (i == args.len) return error.MissingArgument;
                const value = args[i];
                i += 1;
                switch (flag) {
                    .output => result.output = value,
                    .compare => result.reference = value,
                    .scope => result.opt.scope = try number(u32, value),
                    .text => result.opt.text = value,
                    .@"text-file" => file = value,
                    .choice, .anchor, .visited => try labels.append(arena, .{
                        .text = value,
                        .kind = switch (flag) {
                            .choice => .choice,
                            .anchor => .anchor,
                            .visited => .visited,
                            else => unreachable,
                        },
                    }),
                    .select => result.opt.selected = try number(u32, value),
                    .scroll => result.opt.scroll = try number(u32, value),
                    .font => result.opt.font = value,
                    .@"font-height" => result.opt.font_height = try number(u16, value),
                    .pressed => result.opt.pressed = std.meta.stringToEnum(@typeInfo(@TypeOf(result.opt.pressed)).optional.child, value) orelse return error.InvalidButton,
                    .online => result.opt.online = try number(u32, value),
                    .sender => result.opt.sender = value,
                    .number => result.opt.number = value,
                    .shell => result.shell = value,
                    .surface => result.surface_id = try number(u32, value),
                    else => unreachable,
                }
            },
        }
    }
    if (result.output == null and result.reference == null) {
        if (!result.preview) return error.MissingOutput;
    } else if (result.preview) return error.UnexpectedArgument;
    if (seen.contains(.surface) and result.shell == null) return error.MissingShell;
    if (file) |path| {
        if (seen.contains(.text)) return error.DuplicateText;
        const bytes = try input(io, arena, &.{path});
        result.opt.text = std.mem.cutPrefix(u8, bytes, "\xef\xbb\xbf") orelse bytes;
    }
    result.opt.labels = labels.items;
    return result;
}

fn drawBalloon(io: Io, gpa: Allocator, args: []const Bytes, out: *Writer) !u8 {
    if (args.len < 2) return error.MissingArgument;
    const id = try number(u32, args[1]);
    const image = blk: {
        var scratch = std.heap.ArenaAllocator.init(gpa);
        defer scratch.deinit();
        const arena = scratch.allocator();
        const opts = try balloonArgs(io, arena, args[2..]);
        const result = try balloon.render(io, arena, args[0], id, opts.opt);
        const canvas = if (opts.shell) |dir|
            try balloon.beside(io, arena, if (opts.preview) gpa else arena, result, dir, opts.surface_id)
        else
            result.canvas;
        if (!opts.preview) {
            try out.print("balloon={d} asset={s} lines={d} first={d} visible={d}", .{
                id, result.asset, result.page.lines, result.page.first, result.page.visible,
            });
            return writeCanvas(io, arena, canvas, opts.output, opts.reference, out);
        }
        var bitmap = canvas.bitmap;
        if (opts.shell == null) bitmap.pixels = try gpa.dupe(model.Pixel, bitmap.pixels);
        break :blk bitmap;
    };
    return show(io, gpa, image);
}

fn stdioRequest(io: Io, gpa: Allocator, arena: Allocator, args: []const Bytes) !Bytes {
    if (args.len < 3) return error.MissingArgument;
    const mode: transport.Mode = if (is(args[0], "shiolink")) .shiolink else if (is(args[0], "shiori-exe")) .shiori_exe else return error.InvalidTransport;
    const req = try input(io, arena, args[1..2]);
    const argv = try arena.dupe(Bytes, args[2..]);
    argv[0] = try Io.Dir.cwd().realPathFileAlloc(io, argv[0], arena);
    const dir = Io.Dir.path.dirname(argv[0]) orelse return error.InvalidExecutablePath;
    var client = try transport.Client.spawn(io, gpa, mode, argv, dir);
    errdefer client.close(io);
    const reply = try client.request(io, arena, req);
    try client.shutdown(io);
    return reply;
}

pub fn run(io: Io, gpa: Allocator, arena: Allocator, argv: []const Bytes, out: *Writer) !u8 {
    if (argv.len == 0) return error.MissingCommand;
    if (is(argv[0], "--help") or is(argv[0], "-h")) {
        try out.writeAll(help);
        return 0;
    }
    const cmd = std.meta.stringToEnum(Command, argv[0]) orelse return error.UnknownCommand;
    const args = argv[1..];
    switch (cmd) {
        .render, .preview => return draw(io, gpa, arena, cmd, args, out),
        .balloon => return drawBalloon(io, gpa, args, out),
        .@"parse-script", .@"parse-message", .@"parse-fmo", .@"parse-link", .@"parse-updates" => {
            var format = argv[0];
            if (cmd == .@"parse-updates" and args.len == 1) {
                const name = Io.Dir.path.basename(args[0]);
                if (std.ascii.eqlIgnoreCase(name, "updates2.dau")) format = "parse-updates2.dau";
                if (std.ascii.eqlIgnoreCase(name, "updates.txt")) format = "parse-updates.txt";
            }
            try inspect.write(arena, format, try input(io, arena, args), out);
        },
        .@"biff-config" => {
            if (args.len < 4) return error.MissingArgument;
            if (args.len > 4) return error.UnexpectedArgument;
            const ghost = try @import("ghost.zig").load(io, arena, args[0]);
            try @import("session/biff.zig").writeConfig(io, &ghost, args[1], args[2], args[3], out);
        },
        .@"wine-prefixes" => {
            if (builtin.os.tag != .linux) return error.UnsupportedPlatform;
            if (args.len != 0) return error.UnexpectedArgument;
            const wine = @import("wine.zig");
            const env = try wine.environment(arena);
            const exe = try std.process.executablePathAlloc(io, arena);
            for (try wine.inventory(io, arena, exe, &env)) |dir| try out.print("{s}\n", .{dir});
        },
        .stdio => try out.writeAll(try stdioRequest(io, gpa, arena, args)),
        .send, .direct => {
            if (args.len == 0) return error.MissingArgument;
            const packet = try input(io, arena, args[1..]);
            const reply = if (cmd == .direct)
                try direct.exchange(io, arena, args[0], packet)
            else
                try socket.exchange(io, arena, try number(u16, args[0]), packet);
            try out.writeAll(reply);
        },
        .module => {
            if (args.len < 2) return error.MissingArgument;
            const exe = try std.process.executablePathAlloc(io, arena);
            try out.writeAll(try host.module(io, arena, exe, args[0], args[1], try input(io, arena, args[2..])));
        },
        .boot, .request, .snapshot => {
            if (args.len == 0) return error.MissingGhost;
            if (cmd == .snapshot and (args.len != 4 or !is(args[2], "-o"))) return error.InvalidSnapshotArguments;
            const id = if (cmd == .snapshot) try number(u32, args[1]) else 0;
            const req = if (cmd == .request) try input(io, arena, args[1..]) else "";
            const roots = if (cmd == .boot) args else args[0..1];
            const exe = try std.process.executablePathAlloc(io, arena);
            var supervisor = try host.Supervisor.start(io, arena, exe, roots);
            defer supervisor.close();
            switch (cmd) {
                .boot => try supervisor.bootResponses(out),
                .request => try out.writeAll(try supervisor.request(arena, 0, req)),
                .snapshot => try save(io, args[3], try supervisor.snapshot(arena, 0, id)),
                else => unreachable,
            }
            return @intFromBool(supervisor.failed != 0);
        },
    }
    return 0;
}

test "frame coordinates are explicit; bind and frame for the same id may coexist" {
    var pool = std.heap.ArenaAllocator.init(testing.allocator);
    defer pool.deinit();
    const a = pool.allocator();
    const opts = try options(a, &.{ "--frame", "15:42", "--bind", "15", "--frame", "9:0", "-o", "out.png" });
    try testing.expectEqualSlices(model.Frame, &.{ .{ .animation = 15, .pattern = 42 }, .{ .animation = 9, .pattern = 0 } }, opts.selection.frames);
    try testing.expectEqualSlices(u32, &.{15}, opts.selection.binds);
    try testing.expectError(error.DuplicateFrame, options(a, &.{ "--frame", "5:0", "--frame", "5:1" }));
    try testing.expectError(error.InvalidNumber, options(a, &.{ "--frame", "1:-1" }));
    try testing.expectError(error.MissingArgument, options(a, &.{"--bind"}));
    try testing.expectError(error.DuplicateOutput, options(a, &.{ "-o", "a", "-o", "b" }));
    try testing.expectError(error.DuplicateBind, options(a, &.{ "--bind", "2", "--unbind", "2" }));
    const base = try options(a, &.{ "--base", "--scope", "1", "--unbind", "7" });
    try testing.expect(!base.selection.defaults);
    try testing.expectEqual(1, base.selection.scope);
    try testing.expectEqualSlices(u32, &.{7}, base.selection.unbinds);
}
