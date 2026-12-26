const std = @import("std");
const Build = std.Build;

fn platform(mod: *Build.Module, target: Build.ResolvedTarget) void {
    mod.link_libc = true;
    if (target.result.os.tag == .windows) {
        for ([_][]const u8{ "kernel32", "user32", "gdi32", "advapi32", "ws2_32" }) |lib| mod.linkSystemLibrary(lib, .{});
    }
}

pub fn build(b: *Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    // No target here: the same source is also built into the i386 helper.
    const wire = b.addModule("shiori_wire", .{ .root_source_file = b.path("src/shiori_wire.zig") });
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
            .{ .name = "shiori_transport", .module = transport },
            .{ .name = "shiori_wire", .module = wire },
        },
    });
    platform(core, target);
    const main = b.addExecutable(.{
        .name = "yassp",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "yassp", .module = core }},
        }),
    });
    b.installArtifact(main);

    // The helper must be x86 even when the host is built for Windows ARM64.
    const x86 = b.resolveTargetQuery(.{ .cpu_arch = .x86, .os_tag = .windows, .abi = .gnu });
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
