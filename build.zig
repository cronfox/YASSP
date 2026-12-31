const std = @import("std");
const Build = std.Build;

fn platform(mod: *Build.Module, target: Build.ResolvedTarget) void {
    mod.link_libc = true;
    if (target.result.os.tag == .windows) {
        for ([_][]const u8{ "kernel32", "user32", "gdi32", "advapi32", "ws2_32", "shell32", "ole32" }) |lib| mod.linkSystemLibrary(lib, .{});
    }
}

// Only desktop installs need a C++ toolchain or a target wxWidgets runtime.
// Keep CMake's incremental build tree separate from the files we distribute.
fn installDesktop(b: *Build, target: std.Target, name: []const u8) void {
    const bridge = b.option([]const u8, "wx-bridge", "Prebuilt wxWidgets bridge for the target (required when cross-compiling)");
    const runtime = b.option([]const u8, "wx-runtime-dir", "Directory containing the target wxMSW release DLLs");
    const wx_static = b.option(bool, "wx-static", "Sync the pinned wxWidgets submodules and statically link wxGTK on Linux") orelse false;
    if (wx_static and (target.os.tag != .linux or bridge != null)) {
        b.getInstallStep().dependOn(&b.addFail("-Dwx-static builds wxGTK from source on Linux; do not combine it with -Dwx-bridge").step);
        return;
    }
    const native = b.graph.host.result;
    if (target.os.tag != .linux and target.os.tag != .windows) {
        b.getInstallStep().dependOn(&b.addFail("The desktop requires Windows or Linux").step);
        return;
    }
    if (bridge == null and (target.os.tag != native.os.tag or target.cpu.arch != native.cpu.arch or
        (target.os.tag == .linux and target.abi != native.abi)))
    {
        b.getInstallStep().dependOn(&b.addFail("Cross-compiling the desktop requires -Dwx-bridge=<target library>; use 'zig build host' for headless use").step);
        return;
    }

    // Give the packager the expected PE/ELF machine bytes in file order.
    const machine: u16 = if (target.os.tag == .windows) @backingInt(target.toCoffMachine()) else @backingInt(target.toElfMachine());
    const package = b.addSystemCommand(&.{
        "cmake",
        b.fmt("-DYASSP_OS={t}", .{target.os.tag}),
        b.fmt("-DYASSP_ARCH={t}", .{target.cpu.arch}),
        b.fmt("-DYASSP_MACHINE={x:0>4}", .{if (target.cpu.arch.endian() == .little) @byteSwap(machine) else machine}),
        b.fmt("-DYASSP_NAME={s}", .{name}),
        if (wx_static) "-DYASSP_WX_STATIC=ON" else "-DYASSP_WX_STATIC=OFF",
    });
    // Re-evaluate the SDK and toolchain environment on each invocation. CMake
    // tracks the compiler's actual header dependencies and reuses its objects.
    package.has_side_effects = true;
    if (bridge) |path| {
        package.addFileArg2(b.graph.cwdRelativePath(path), .{ .prefix = "-DYASSP_BRIDGE=", .make_absolute = true });
    } else {
        package.addDirectoryArg2(Build.LazyPath.cache_root, .{ .prefix = "-DYASSP_CACHE=", .make_absolute = true });
        for ([_][]const u8{
            "settings.cpp", "files.cpp",       "dialogs.cpp",   "menu.cpp",      "menu_gtk.hpp",   "menu_msw.hpp",
            "explorer.cpp", "calendar.cpp",    "shortcuts.cpp", "ghost.cpp",     "thumbnail.cpp",  "thumbnail.hpp",
            "bridge.h",     "explorer.h",      "ghost.h",       "private.hpp",   "statistics.cpp", "statistics.h",
            "sound.cpp",    "inspector.cpp",   "inspector.h",   "messenger.cpp", "wallpaper.cpp",  "tray.cpp",
            "tray_gtk.hpp", "runtime_log.cpp", "runtime_log.h",
        }) |file| {
            package.addFileInput(b.path(b.pathJoin(&.{ "src/ui", file })));
        }
    }
    if (runtime) |path| {
        package.addDirectoryArg2(b.graph.cwdRelativePath(path), .{ .prefix = "-DYASSP_RUNTIME_DIR=", .make_absolute = true });
    }
    // Never merge runtimes from a previous toolchain into a new package.
    const files = b.tmpPath();
    package.addDirectoryArg2(files, .{ .prefix = "-DYASSP_DEST=", .make_absolute = true });
    package.addArg("-P");
    package.addFileArg2(b.path("src/ui/CMakeLists.txt"), .{});
    const install = b.addInstallDirectory(.{ .source_dir = files, .install_dir = .bin, .install_subdir = "" });
    install.step.dependOn(&package.step);
    b.getInstallStep().dependOn(&install.step);
    if (target.os.tag == .linux) {
        b.installFile("assets/app-symbolic.svg", "share/icons/hicolor/scalable/apps/yassp.svg");
        b.installFile("assets/app_ja_JP-symbolic.svg", "share/icons/hicolor/scalable/apps/yassp-ja.svg");
        b.installFile(".github/appimage/yassp.desktop", "share/applications/yassp.desktop");
    }
    if (!wx_static) {
        b.installFile("src/ui/wxWidgets.LICENSE", "share/licenses/yassp/wxWidgets/LICENSE");
        return;
    }
    package.addFileInput(b.path("src/ui/wx_static.cmake"));
    // CMake populates the SDK at build time. Don't race its checkout by
    // trying to install notices from an empty or out-of-date submodule.
    for ([_][]const u8{ "docs/licence.txt", "src/jpeg/README", "3rdparty/pcre/LICENCE.md", "3rdparty/nanosvg/LICENSE.txt" }) |notice| {
        const dest = if (std.mem.eql(u8, notice, "docs/licence.txt")) "LICENSE" else notice;
        const copy = b.addInstallFile(b.path(b.pathJoin(&.{ "vendor/wxWidgets", notice })), b.pathJoin(&.{ "share/licenses/yassp/wxWidgets", dest }));
        copy.step.dependOn(&package.step);
        b.getInstallStep().dependOn(&copy.step);
    }
}

// Resolve the source checkout, never a parent repository containing an
// unpacked source archive. A .git file also works for linked worktrees.
fn buildCommit(b: *Build) []const u8 {
    // Git can advance a branch without changing .git/HEAD. Reconfigure to
    // observe rev-parse on each invocation; compiled artifacts remain cached.
    b.graph.poisonCache();
    const dir = b.root.joinString(b.allocator, ".git") catch @panic("OOM");
    const output = switch (b.runFallible(&.{
        "git", b.fmt("--git-dir={s}", .{dir}), "rev-parse", "--verify", "HEAD",
    }, .{ .stderr_behavior = .ignore })) {
        .success => |stdout| stdout,
        else => return "",
    };
    const hash = std.mem.trimEnd(u8, output, "\r\n");
    if (hash.len != 40 and hash.len != 64) return "";
    for (hash) |c| if (!std.ascii.isHex(c)) return "";
    return hash;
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
    if (target.result.os.tag == .windows) {
        core.addCSourceFile(.{ .file = b.path("src/platform/status_windows.c") });
        core.linkSystemLibrary("oleaut32", .{});
        core.linkSystemLibrary("bcrypt", .{});
    }
    const release = b.addOptions();
    const saori_proof = b.option(bool, "saori-proof", "Enable the isolated Wine CPUID experiment") orelse false;
    if (saori_proof and target.result.os.tag != .linux) {
        std.log.err("-Dsaori-proof requires a Linux host target", .{});
        b.invalid_user_input = true;
        return;
    }
    release.addOption(bool, "saori_proof", saori_proof);
    const host = b.step("host", "Install the headless host without the desktop toolkit");
    b.getInstallStep().dependOn(host);
    const wx_name = if (target.result.os.tag == .windows) "yassp-wx.dll" else "libyassp-wx.so";
    release.addOption([]const u8, "wx_name", wx_name);
    core.addImport("wx_bridge", b.addTranslateC(.{
        .root_source_file = b.path("src/ui/bridge.h"),
        .target = target,
        .optimize = optimize,
    }).createModule());
    installDesktop(b, target.result, wx_name);
    const version = @import("build.zig.zon").version;
    const semver = std.SemanticVersion.parse(version) catch @panic("invalid YASSP version");
    release.addOption([]const u8, "version", version);
    release.addOption([]const u8, "commit", buildCommit(b));
    release.addOption([]const u8, "number", b.fmt("{d}", .{semver.major * 10000 + semver.minor * 100 + semver.patch}));
    core.addOptions("release", release);
    inline for (.{ "", "_ja_JP" }) |locale| {
        inline for (.{
            "app_16" ++ locale ++ ".png",
            "app" ++ locale ++ ".svg",
            "app" ++ locale ++ ".ico",
            "app_16" ++ locale ++ "-symbolic.svg",
            "app" ++ locale ++ "-symbolic.svg",
        }) |name| {
            core.addAnonymousImport(name, .{ .root_source_file = b.path("assets/" ++ name) });
        }
    }
    host.dependOn(&b.addInstallFile(b.path("assets/Unifont.LICENSE"), "share/licenses/yassp/Unifont/LICENSE").step);
    inline for (.{ "en.lang", "zh-CN.lang", "ja.lang" }) |name| {
        const source = "i18n/" ++ name;
        core.addAnonymousImport(name, .{ .root_source_file = b.path(source) });
        host.dependOn(&b.addInstallBinFile(b.path(source), source).step);
    }
    if (target.result.os.tag == .linux) {
        host.dependOn(&b.addInstallDirectory(.{
            .source_dir = b.path("src/karikeiyaku/data"),
            .install_dir = .bin,
            .install_subdir = "data",
            .include_extensions = &.{ ".txt", ".diff" },
        }).step);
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
    if (target.result.os.tag == .windows) {
        main.subsystem = .windows;
        // OnBasewareUpdating/Updated Reference1 is the file version shown by
        // Explorer. YASSP has no separate build counter, so revision is zero.
        const resources = b.fmt(
            \\1 ICON "app.ico"
            \\2 ICON "app_ja_JP.ico"
            \\3 ICON "app_white.ico"
            \\4 ICON "app_ja_JP_white.ico"
            \\1 VERSIONINFO
            \\FILEVERSION {0d},{1d},{2d},0
            \\PRODUCTVERSION {0d},{1d},{2d},0
            \\FILEOS 0x40004
            \\FILETYPE 1
            \\BEGIN
            \\    BLOCK "StringFileInfo"
            \\    BEGIN
            \\        BLOCK "040904B0"
            \\        BEGIN
            \\            VALUE "FileVersion", "{0d}.{1d}.{2d}.0"
            \\            VALUE "ProductVersion", "{3s}"
            \\            VALUE "ProductName", "YASSP"
            \\        END
            \\    END
            \\    BLOCK "VarFileInfo"
            \\    BEGIN
            \\        VALUE "Translation", 0x409, 1200
            \\    END
            \\END
            \\
        , .{ semver.major, semver.minor, semver.patch, version });
        main.root_module.addWin32ResourceFile(.{
            .file = b.addWriteFiles().add("yassp.rc", resources),
            .include_paths = &.{b.path("assets")},
        });
    }
    host.dependOn(&b.addInstallArtifact(main, .{}).step);
    const utf = encoding.builder.dependency("utf", .{ .target = target, .optimize = optimize, .dispatch = @as(?bool, false) });
    const arch = utf.builder.dependency("arch", .{ .target = target, .optimize = optimize });
    inline for (.{ encoding, utf, arch }, .{ "encoding", "utf", "arch" }) |dep, name| {
        host.dependOn(&b.addInstallFile(dep.path("LICENSE"), "share/licenses/yassp/" ++ name ++ "/LICENSE").step);
    }
    host.dependOn(&b.addInstallFile(b.path("vendor/encoding/vendor/whatwg-encoding/LICENSE"), "share/licenses/yassp/whatwg-encoding/LICENSE").step);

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
        host.dependOn(&b.addInstallArtifact(adapter, .{}).step);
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
                .root_source_file = b.path(if (saori_proof) "src/saori_proof_wrapper_main.zig" else "src/wrapper_main.zig"),
                .target = x86,
                .imports = &.{.{ .name = "shiori_wire", .module = wire }},
                .optimize = optimize,
                .link_libc = true,
            }),
        });
        // Unlike a DLL, an EXE does not publish Zig exports by default.
        if (saori_proof) helper.dll_export_fns = true;
        const install = b.addInstallArtifact(helper, .{});
        if (target.result.os.tag == .windows) {
            host.dependOn(&install.step);
        } else {
            const wrapper = b.step("wine-wrapper", "Install the x86 Windows DLL wrapper for Wine");
            wrapper.dependOn(&install.step);
            if (saori_proof) {
                const proof = b.step("saori-proof", "Install the Wine CPUID experiment and its Win32 fixtures");
                proof.dependOn(host);
                proof.dependOn(wrapper);
                inline for (.{ "probe-shiori", "cpuid-bridge" }, .{ "saori_probe", "saori_bridge" }) |name, source| {
                    const mod = b.createModule(.{
                        .root_source_file = b.path("tests/" ++ source ++ ".zig"),
                        .target = x86,
                        .optimize = optimize,
                    });
                    platform(mod, x86);
                    if (comptime std.mem.eql(u8, source, "saori_probe")) {
                        mod.addAnonymousImport("proof_library", .{ .root_source_file = b.path("src/platform/library.zig") });
                        mod.addAnonymousImport("proof_protocol", .{
                            .root_source_file = b.path("src/protocol.zig"),
                            .imports = &.{.{ .name = "shiori_wire", .module = wire }},
                        });
                    }
                    const dll = b.addLibrary(.{ .name = name, .linkage = .dynamic, .root_module = mod });
                    proof.dependOn(&b.addInstallArtifact(dll, .{
                        .dest_dir = .{ .override = .{ .custom = "fixtures" } },
                        .implib_dir = .disabled,
                    }).step);
                }
                const suite = b.addTest(.{
                    .root_module = core,
                    .filters = &.{ "ipc.test.", "wrapper.test.", "worker.test.", "saori_proof.test.", "karikeiyaku.view.test." },
                });
                b.step("saori-proof-test", "Test the Wine CPUID experiment").dependOn(&b.addRunArtifact(suite).step);
            }
            const wine = b.step("wine", "Install the Linux desktop with the x86 Windows DLL wrapper");
            wine.dependOn(b.getInstallStep());
            wine.dependOn(wrapper);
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
    b.step("test-gpu", "Compare independent Shell and Balloon scaling on GPU and CPU").dependOn(&b.addRunArtifact(gpu_tests).step);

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
