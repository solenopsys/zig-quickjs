const std = @import("std");
const build_utils = @import("build_utils.zig");

/// Core quickjs-ng C sources (cutils is header-only in 0.15.x).
const qjs_sources = [_][]const u8{
    "vendor/quickjs/dtoa.c",
    "vendor/quickjs/libregexp.c",
    "vendor/quickjs/libunicode.c",
    "vendor/quickjs/quickjs.c",
};

const qjs_cflags = [_][]const u8{
    "-std=c11",
    "-funsigned-char",
    "-fno-sanitize=undefined",
    "-D_GNU_SOURCE",
    "-DCONFIG_VERSION=\"0.15.1\"",
};

/// Attach quickjs C sources, include path and libc to a dynamic library.
fn addQuickjs(b: *std.Build, lib: *std.Build.Step.Compile) void {
    lib.root_module.link_libc = true;
    lib.root_module.addIncludePath(b.path("vendor/quickjs"));
    inline for (qjs_sources) |src| {
        lib.root_module.addCSourceFile(.{
            .file = b.path(src),
            .flags = &qjs_cflags,
        });
    }
}

fn buildLib(
    b: *std.Build,
    name: []const u8,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
) *std.Build.Step.Compile {
    const lib = b.addLibrary(.{
        .name = name,
        .linkage = .dynamic,
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
        }),
    });
    lib.root_module.strip = optimize != .Debug;
    addQuickjs(b, lib);
    return lib;
}

fn buildForTarget(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.builtin.OptimizeMode,
    artifacts_dir: []const u8,
    hashes: *std.StringHashMap([]const u8),
    json_step: *build_utils.WriteJsonStep,
) void {
    const target_str = build_utils.getTargetString(target);
    const lib_name = build_utils.getLibName(std.heap.page_allocator, "qjs", target_str);

    const lib = buildLib(b, lib_name, target, optimize);
    const install = b.addInstallArtifact(lib, .{});

    const hash_step = build_utils.HashAndMoveStep.create(
        b,
        lib_name,
        target_str,
        artifacts_dir,
        hashes,
    );
    hash_step.step.dependOn(&install.step);
    json_step.step.dependOn(&hash_step.step);
}

pub fn build(b: *std.Build) void {
    const optimize = b.option(std.builtin.OptimizeMode, "optimize", "Prioritize performance, safety, or binary size") orelse .ReleaseFast;
    const artifacts_dir = "../../artifacts/libs";
    const json_path = "current.json";

    const build_all = b.option(bool, "all", "Build for all supported targets") orelse false;
    const native_target = b.standardTargetOptions(.{});

    if (build_all) {
        const hashes = build_utils.createHashMap(b);
        const json_step = build_utils.WriteJsonStep.create(b, hashes, json_path);

        for (build_utils.supported_targets) |query| {
            const target = b.resolveTargetQuery(query);
            buildForTarget(b, target, optimize, artifacts_dir, hashes, json_step);
        }

        b.default_step.dependOn(&json_step.step);
    } else {
        const lib = buildLib(b, "qjs", native_target, optimize);
        b.installArtifact(lib);
    }

    // `zig build test`: build the native dynamic lib, then a small runner that
    // dlopen()s it and evaluates a script — proving the .so works end to end.
    {
        const lib = buildLib(b, "qjs", native_target, optimize);
        const install = b.addInstallArtifact(lib, .{});

        // The runner must link libc so std.DynLib uses the real dlopen/dlsym
        // loader (full ELF relocation), not Zig's ElfDynLib fallback. Pin the
        // glibc version to the host's so Zig supplies its own start files
        // instead of the system crt1.o (whose .sframe relocs the linker rejects).
        const host = b.graph.host.result;
        const runner_target = b.resolveTargetQuery(.{
            .cpu_arch = host.cpu.arch,
            .os_tag = .linux,
            .abi = .gnu,
            .glibc_version = host.os.version_range.linux.glibc,
        });

        const runner = b.addExecutable(.{
            .name = "qjs-runner",
            .root_module = b.createModule(.{
                .root_source_file = b.path("test/run_lib.zig"),
                .target = runner_target,
                .optimize = optimize,
            }),
        });
        runner.root_module.link_libc = true;

        const run = b.addRunArtifact(runner);
        run.step.dependOn(&install.step); // ensure zig-out/lib/libqjs.so exists
        if (b.args) |args| run.addArgs(args);

        const test_step = b.step("test", "Build the .so and run a script through it");
        test_step.dependOn(&run.step);
    }
}
