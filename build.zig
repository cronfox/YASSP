const std = @import("std");
const Build = std.Build;

fn platform(mod: *Build.Module, target: Build.ResolvedTarget) void {
    mod.link_libc = true;
    if (target.result.os.tag == .windows) {
        for ([_][]const u8{ "kernel32", "user32", "gdi32", "advapi32", "ws2_32", "shell32", "ole32" }) |lib| mod.linkSystemLibrary(lib, .{});
    }
}

pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // The legacy-codec subset does not pull in utf's runtime dispatcher,
    // whose separate SIMD objects otherwise reference a missing panic export.
    const encoding = b.dependency("encoding", .{ .target = target, .optimize = optimize, .dispatch = false });
    // No target here: the same source is also built into the i386 helper.
    const wire = b.addModule("shiori_wire", .{ .root_source_file = b.path("src/shiori/wire.zig") });
    const transport = b.addModule("shiori_transport", .{
        .root_source_file = b.path("src/transport/root.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = if (target.result.os.tag == .linux) true else null,
        .imports = &.{.{ .name = "shiori_wire", .module = wire }},
    });
    const core = b.addModule("yassp", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "encoding", .module = encoding.module("encoding") },
            .{ .name = "shiori_transport", .module = transport },
            .{ .name = "shiori_wire", .module = wire },
        },
    });
    platform(core, target);
    const release = b.addOptions();
    if (target.result.os.tag == .windows) {
        core.linkSystemLibrary("comctl32", .{});
        core.linkSystemLibrary("dwmapi", .{});
    }

    // Optional native settings toolkit. Do not link C++ or a display server
    // into the supervisor, its headless tools, or either wrapper process.
    const bridge = b.option([]const u8, "wx-bridge", "Path to the wxWidgets settings bridge for this target");
    release.addOption(bool, "wx", bridge != null);
    if (bridge) |path| {
        const name = switch (target.result.os.tag) {
            .windows => "yassp-wx.dll",
            .linux => "libyassp-wx.so",
            else => @panic("wxWidgets settings require Windows or Linux"),
        };
        release.addOption([]const u8, "wx_name", name);
        core.addImport("wx_bridge", b.addTranslateC(.{
            .root_source_file = b.path("src/settings/wx/bridge.h"),
            .target = target,
            .optimize = optimize,
        }).createModule());
        b.getInstallStep().dependOn(&b.addInstallBinFile(.{ .cwd_relative = path }, name).step);
    }
    const version = @import("build.zig.zon").version;
    const semver = std.SemanticVersion.parse(version) catch @panic("invalid YASSP version");
    release.addOption([]const u8, "version", version);
    release.addOption([]const u8, "number", b.fmt("{d}", .{semver.major * 10000 + semver.minor * 100 + semver.patch}));
    core.addOptions("release", release);
    inline for (.{ "en.lang", "zh-CN.lang", "ja.lang" }) |name| {
        const source = "i18n/" ++ name;
        core.addAnonymousImport(name, .{ .root_source_file = b.path(source) });
        b.installBinFile(source, source);
    }
    // The public-domain LZMA SDK from 7-Zip. Keep ZIP metadata, output
    // paths, size limits and publication under the installer's control.
    const sdk = b.addTranslateC(.{
        .root_source_file = b.path("vendor/7zip/C/LzmaDec.h"),
        .target = target,
        .optimize = optimize,
    }).createModule();
    // Compile the decoder once per target. Compiling C inside a Smith
    // harness requests Clang comparison callbacks the Zig runner lacks.
    const decoder = b.createModule(.{ .target = target, .optimize = optimize, .link_libc = true });
    decoder.addCSourceFile(.{ .file = b.path("vendor/7zip/C/LzmaDec.c") });
    sdk.addObject(b.addObject(.{ .name = "LzmaDec", .root_module = decoder }));
    core.addImport("lzma_sdk", sdk);
    const main = b.addExecutable(.{
        .name = "yassp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "yassp", .module = core }},
        }),
    });
    if (target.result.os.tag == .windows) main.subsystem = .windows;
    b.installArtifact(main);
    const utf = encoding.builder.dependency("utf", .{ .target = target, .optimize = optimize, .dispatch = @as(?bool, false) });
    const arch = utf.builder.dependency("arch", .{ .target = target, .optimize = optimize });
    inline for (.{ encoding, utf, arch }, .{ "encoding", "utf", "arch" }) |dep, name| {
        b.getInstallStep().dependOn(&b.addInstallFile(dep.path("LICENSE"), "share/licenses/yassp/" ++ name ++ "/LICENSE").step);
    }
    b.installFile("vendor/encoding/vendor/whatwg-encoding/LICENSE", "share/licenses/yassp/whatwg-encoding/LICENSE");

    // The helper must be x86 even when the host is built for Windows ARM64.
    const x86 = b.resolveTargetQuery(.{ .cpu_arch = .x86, .os_tag = .windows, .abi = .gnu });
    // This obsolete, multi-export ABI is never linked into either normal
    // process. Even on a 64-bit host its sole artifact is a Win32 executable.
    if (b.option(bool, "shiori1", "Build the experimental Windows i386 SHIORI/1.x adapter") orelse false) {
        const legacy = b.createModule(.{
            .root_source_file = b.path("src/shiori1_main.zig"),
            .target = x86,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "shiori_wire", .module = wire },
                .{ .name = "encoding", .module = b.dependency("encoding", .{ .target = x86, .optimize = optimize, .dispatch = false }).module("encoding") },
            },
        });
        platform(legacy, x86);
        const adapter = b.addExecutable(.{ .name = "yassp-shiori1-i386", .root_module = legacy });
        b.installArtifact(adapter);
        const fixture = b.addLibrary(.{
            .name = "shiori1",
            .linkage = .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/shiori1_fixture.zig"),
                .target = x86,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        b.step("shiori1-fixtures", "Build the experimental 1.x ABI fixture").dependOn(&b.addInstallArtifact(fixture, .{
            .dest_dir = .{ .override = .{ .custom = "fixtures" } },
            .implib_dir = .disabled,
        }).step);
    }
    if (target.result.os.tag == .windows or target.result.os.tag == .linux) {
        const helper = b.addExecutable(.{
            .name = "yassp-wrapper-i386",
            .root_module = b.createModule(.{
                .root_source_file = b.path("src/wrapper_main.zig"),
                .target = x86,
                .imports = &.{.{ .name = "shiori_wire", .module = wire }},
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        const install = b.addInstallArtifact(helper, .{});
        if (target.result.os.tag == .windows) {
            b.getInstallStep().dependOn(&install.step);
        } else {
            const wine = b.step("wine", "Install the native Linux host with the x86 Windows DLL wrapper");
            wine.dependOn(b.getInstallStep());
            wine.dependOn(&install.step);
        }
    }

    const run = b.addRunArtifact(main);
    run.step.dependOn(b.getInstallStep());
    run.addPassthruArgs();
    b.step("run", "Run YASSP").dependOn(&run.step);

    // Draft provider interface only. Neither host nor wrapper imports this
    // module; there is no extension loader or runtime discovery.
    if (b.option(bool, "shell-extension", "Export the experimental third-party Shell provider interface") orelse false) {
        const header = b.path("draft/shell_extension.h");
        const draft = b.addTranslateC(.{ .root_source_file = header, .target = target, .optimize = optimize });
        _ = draft.addModule("yassp_shell_extension_draft");
        b.getInstallStep().dependOn(&b.addInstallFile(header, "include/yassp/draft/shell_extension.h").step);
        b.getInstallStep().dependOn(&b.addInstallFile(draft.getOutput(), "include/yassp/draft/shell_extension.zig").step);
    }

    // The normal test graph must work on machines without a graphics driver.
    const gpu_module = b.createModule(.{
        .root_source_file = b.path("src/gpu_test.zig"),
        .target = target,
        .optimize = optimize,
    });
    platform(gpu_module, target);
    const gpu_tests = b.addTest(.{ .root_module = gpu_module, .filters = &.{"GPU "} });
    b.step("test-gpu", "Compare GPU output with CPU scaling and layer composition").dependOn(&b.addRunArtifact(gpu_tests).step);

    const tests = b.step("test", "Run YASSP and SHIORI transport tests");
    const module_tests = b.createModule(.{
        .root_source_file = b.path("tests/module.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    const wire_tests = b.createModule(.{
        .root_source_file = wire.root_source_file,
        .target = target,
        .optimize = optimize,
    });
    for ([_]*Build.Module{ core, transport, wire_tests, module_tests }) |mod| {
        const suite = b.addTest(.{ .root_module = mod });
        tests.dependOn(&b.addRunArtifact(suite).step);
    }
    const fuzz = b.addExecutable(.{
        .name = "fuzz-input",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tests/fuzz.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "yassp", .module = core }},
        }),
    });
    const run_fuzz = b.addRunArtifact(fuzz);
    run_fuzz.addPassthruArgs();
    b.step("fuzz", "Exercise library inputs with a replayable seed").dependOn(&run_fuzz.step);
    // Zig 0.17's native x86 backend can run Smith without emitting the
    // sanitizer counter and PC sections that its coverage report reads.
    const smith = b.addTest(.{ .root_module = fuzz.root_module, .use_llvm = true, .use_lld = true });
    b.step("fuzz-test", "Run the Zig Smith corpus or add --fuzz for coverage guidance").dependOn(&b.addRunArtifact(smith).step);

    const fixtures = b.step("fixtures", "Build ABI fixtures separately from the runtime");
    for ([_]Build.ResolvedTarget{ target, x86 }, [_][]const u8{ "fixture", "fixture-i386" }) |t, name| {
        const dll = b.addLibrary(.{
            .name = name,
            .linkage = .dynamic,
            .root_module = b.createModule(.{
                .root_source_file = b.path("tests/module.zig"),
                .target = t,
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        fixtures.dependOn(&b.addInstallArtifact(dll, .{
            .dest_dir = .{ .override = .{ .custom = "fixtures" } },
            .implib_dir = .disabled,
        }).step);
    }
}
