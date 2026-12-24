const std = @import("std");

const sqlite_flags = &.{
    "-DSQLITE_THREADSAFE=1",
    "-DSQLITE_OMIT_LOAD_EXTENSION=1",
    "-DSQLITE_ENABLE_FTS5",
    "-DSQLITE_DEFAULT_CACHE_SIZE=-16384",
    "-O2",
};

fn configureModule(b: *std.Build, mod: *std.Build.Module) void {
    const bindings = b.addTranslateC(.{
        .root_source_file = b.path("src/c_imports.h"),
        .target = mod.resolved_target.?,
        .optimize = mod.optimize.?,
    });
    bindings.addIncludePath(b.path("vendor"));
    bindings.addIncludePath(b.path("include"));
    bindings.addIncludePath(b.path("src"));
    mod.addImport("c", bindings.createModule());

    mod.addIncludePath(b.path("vendor"));
    mod.addIncludePath(b.path("include"));
    mod.addIncludePath(b.path("src"));
    mod.addCSourceFile(.{ .file = b.path("vendor/sqlite3.c"), .flags = sqlite_flags });
    mod.addCSourceFile(.{ .file = b.path("src/sqlite_helpers.c"), .flags = &.{ "-I", "vendor" } });
    mod.addCSourceFile(.{ .file = b.path("src/filesystem_helpers.c"), .flags = &.{} });
    mod.addCSourceFile(.{ .file = b.path("src/onnx_bridge.c"), .flags = &.{"-std=c11"} });
    if (mod.resolved_target.?.result.os.tag == .linux) {
        mod.linkSystemLibrary("m", .{});
        mod.linkSystemLibrary("dl", .{});
    }
}

fn macLibrary(b: *std.Build, optimize: std.builtin.OptimizeMode, arch: std.Target.Cpu.Arch) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .root_source_file = b.path("src/main_c.zig"),
        .target = b.resolveTargetQuery(.{
            .cpu_arch = arch,
            .os_tag = .macos,
            .os_version_min = .{ .semver = .{ .major = 14, .minor = 0, .patch = 0 } },
        }),
        .optimize = optimize,
        .link_libc = true,
    });
    configureModule(b, mod);
    const lib = b.addLibrary(.{
        .name = if (arch == .aarch64) "wavesearch-arm64" else "wavesearch-x86_64",
        .root_module = mod,
        .linkage = .static,
    });
    // Non-Zig linkers (Xcode ld64) need Zig's compiler_rt helpers such as ___zig_probe_stack on x86_64.
    lib.bundle_compiler_rt = true;
    return lib;
}

fn addTool(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    name: []const u8,
    source: []const u8,
    step_name: []const u8,
    description: []const u8,
    with_core_c: bool,
) *std.Build.Step.Compile {
    const mod = b.createModule(.{
        .root_source_file = b.path(source),
        .target = target,
        .optimize = .safe,
        .link_libc = true,
    });
    if (with_core_c) configureModule(b, mod);
    const exe = b.addExecutable(.{ .name = name, .root_module = mod });
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step(step_name, description).dependOn(&run.step);
    return exe;
}

pub fn build(b: *std.Build) void {
    const optimize = b.standardOptimizeOption(.{});
    const target = b.standardTargetOptions(.{});

    const native_mod = b.createModule(.{
        .root_source_file = b.path("src/main_c.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureModule(b, native_mod);
    const native_lib = b.addLibrary(.{ .name = "wavesearch", .root_module = native_mod, .linkage = .static });
    native_lib.bundle_compiler_rt = true;
    const install_native = b.addInstallArtifact(native_lib, .{});
    const install_header = b.addInstallHeaderFile(b.path("include/wavesearch.h"), "wavesearch.h");
    const pkgconfig_files = b.addWriteFiles();
    const libs_private: []const u8 = switch (target.result.os.tag) {
        .linux => "-lm -ldl -lpthread",
        .macos => "-lc",
        else => "",
    };
    const pc_content = b.fmt(
        \\prefix=/usr/local
        \\exec_prefix=${{prefix}}
        \\libdir=${{exec_prefix}}/lib
        \\includedir=${{prefix}}/include
        \\
        \\Name: wavesearch
        \\Description: Portable sound-effects catalog, search, fingerprint, and waveform core
        \\Version: 0.0.1
        \\Libs: -L${{libdir}} -lwavesearch
        \\Libs.private: {s}
        \\Cflags: -I${{includedir}}
        \\
    , .{libs_private});
    const install_pc = b.addInstallFile(pkgconfig_files.add("wavesearch.pc", pc_content), "lib/pkgconfig/wavesearch.pc");
    const lib_step = b.step("lib", "Build and install the portable native static library, C header, and pkg-config file");
    lib_step.dependOn(&install_native.step);
    lib_step.dependOn(&install_header.step);
    lib_step.dependOn(&install_pc.step);
    if (b.graph.host.result.os.tag == .macos and target.result.os.tag == .macos) {
        const ranlib = b.addSystemCommand(&.{"ranlib"});
        ranlib.addFileArg(b.graph.path(.install_lib, "libwavesearch.a"));
        ranlib.step.dependOn(&install_native.step);
        lib_step.dependOn(&ranlib.step);
    }

    const shared_mod = b.createModule(.{
        .root_source_file = b.path("src/main_c.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    configureModule(b, shared_mod);
    const shared_lib = b.addLibrary(.{ .name = "wavesearch", .root_module = shared_mod, .linkage = .dynamic });
    const install_shared = b.addInstallArtifact(shared_lib, .{});
    const shared_step = b.step("shared-lib", "Build and install the shared library (.so/.dylib/.dll) and C header");
    shared_step.dependOn(&install_shared.step);
    shared_step.dependOn(&install_header.step);
    shared_step.dependOn(&install_pc.step);

    const test_mod = b.createModule(.{
        .root_source_file = b.path("src/tests.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .error_tracing = true, // Failures in safe builds name the error and line.
    });
    configureModule(b, test_mod);
    const filter = b.option([]const u8, "test-filter", "Only run Zig tests whose name contains this text");
    // The first test imports the files that contain the others.
    const tests = b.addTest(.{ .root_module = test_mod, .filters = if (filter) |text| &.{ "module tests are included", text } else &.{} });
    const run_tests = b.addRunArtifact(tests);
    const test_step = b.step("test", "Run native Zig tests with vendored SQLite");
    test_step.dependOn(&run_tests.step);

    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("src/audio_fuzz.zig"),
        .target = target,
        .optimize = .safe,
        .link_libc = true,
    });
    configureModule(b, fuzz_mod);
    const fuzz_exe = b.addExecutable(.{ .name = "audio-fuzz", .root_module = fuzz_mod });
    const run_fuzz = b.addRunArtifact(fuzz_exe);
    run_fuzz.addPassthruArgs();
    b.step("audio-fuzz", "Bounded model-free audio mutation fuzzing; run [iterations seed artifact] or replay path").dependOn(&run_fuzz.step);
    const short_fuzz = b.addRunArtifact(fuzz_exe);
    test_step.dependOn(&short_fuzz.step);
    // Replay must cover the campaign's full 8 KiB input contract, while still
    // rejecting one byte more before any parser work.
    const replay_inputs = b.addWriteFiles();
    const max_replay_bytes: [8192]u8 = @splat(0);
    const oversized_replay_bytes: [8193]u8 = @splat(0);
    const replay_max = b.addRunArtifact(fuzz_exe);
    replay_max.addArg("replay");
    replay_max.addFileArg(replay_inputs.add("fuzz-replay-max.bin", &max_replay_bytes));
    replay_max.expectExitCode(0);
    replay_max.expectStdErrMatch("PASS: replay ");
    test_step.dependOn(&replay_max.step);
    const replay_oversized = b.addRunArtifact(fuzz_exe);
    replay_oversized.addArg("replay");
    replay_oversized.addFileArg(replay_inputs.add("fuzz-replay-oversized.bin", &oversized_replay_bytes));
    replay_oversized.expectExitCode(1);
    replay_oversized.expectStdErrMatch("error: StreamTooLong");
    test_step.dependOn(&replay_oversized.step);

    const waveform_abi_mod = b.createModule(.{
        .target = target,
        .optimize = .safe,
        .link_libc = true,
    });
    waveform_abi_mod.addIncludePath(b.path("include"));
    waveform_abi_mod.addCSourceFile(.{ .file = b.path("src/waveform_abi_test.c"), .flags = &.{"-std=c11"} });
    waveform_abi_mod.linkLibrary(native_lib);
    const waveform_abi_exe = b.addExecutable(.{ .name = "waveform-abi-test", .root_module = waveform_abi_mod });
    const run_waveform_abi = b.addRunArtifact(waveform_abi_exe);
    const waveform_abi_step = b.step("waveform-abi", "Compile and run the public C ABI and waveform contract");
    waveform_abi_step.dependOn(&run_waveform_abi.step);
    test_step.dependOn(&run_waveform_abi.step);

    _ = addTool(b, target, "vector-bench", "src/bench.zig", "bench", "Exact top-20 over synthetic normalized 512-D vectors (default 10k)", false);
    const semantic_bench_exe = addTool(b, target, "semantic-bench", "src/semantic_bench.zig", "semantic-bench", "Compare SQLite exact retrieval and SQ8 plus exact reranking", true);
    // Compile the opt-in benchmark without generating a corpus during checks.
    test_step.dependOn(&semantic_bench_exe.step);

    _ = addTool(b, target, "optimization-bench", "src/optimization_bench.zig", "optimization-bench", "Disposable catalog, waveform, acoustic, fingerprint and filesystem benchmarks", true);
    _ = addTool(b, target, "waveform-bench", "src/waveform_bench.zig", "waveform-bench", "Portable streaming PCM waveform throughput gate", false);
    _ = addTool(b, target, "relevance", "src/relevance.zig", "relevance", "Run the opt-in real-audio CLAP relevance acceptance set", true);
    const coverage_exe = addTool(b, target, "coverage-relevance", "src/coverage_relevance.zig", "coverage-relevance", "Opt-in mean/segment CLAP coverage comparison with held-out judgments", true);
    // Compile the optional harness in ordinary checks; never load/download models.
    test_step.dependOn(&coverage_exe.step);
    _ = addTool(b, target, "acoustic-acceptance", "src/acoustic_acceptance.zig", "acoustic-acceptance", "Run the opt-in transformed-codec acoustic acceptance set", true);
    const perf_exe = addTool(b, target, "perf", "src/perf.zig", "perf", "Generate and benchmark an opt-in large synthetic metadata corpus", true);
    const check_compile = b.step("check-compile", "Compile core check executables without running them");
    for ([_]*std.Build.Step.Compile{ tests, fuzz_exe, waveform_abi_exe, coverage_exe, semantic_bench_exe, perf_exe }) |artifact| {
        check_compile.dependOn(&artifact.step);
    }

    const xc_step = b.step("xcframework", "Build the macOS universal WaveSearchKit.xcframework");
    if (b.graph.host.result.os.tag != .macos) {
        xc_step.dependOn(&b.addFail("xcframework requires a macOS host with ranlib, lipo, and xcodebuild").step);
        return;
    }

    const arm64 = macLibrary(b, optimize, .aarch64);
    const x86_64 = macLibrary(b, optimize, .x86_64);
    const ranlib_arm64 = b.addSystemCommand(&.{"ranlib"});
    ranlib_arm64.addFileArg(arm64.getEmittedBin());
    const ranlib_x86 = b.addSystemCommand(&.{"ranlib"});
    ranlib_x86.addFileArg(x86_64.getEmittedBin());

    const lipo = b.addSystemCommand(&.{"lipo"});
    lipo.step.dependOn(&ranlib_arm64.step);
    lipo.step.dependOn(&ranlib_x86.step);
    lipo.addArg("-create");
    lipo.addArg("-output");
    const universal = lipo.addOutputFileArg("libwavesearch.a");
    lipo.addFileArg(arm64.getEmittedBin());
    lipo.addFileArg(x86_64.getEmittedBin());

    const rm = b.addSystemCommand(&.{ "rm", "-rf", "WaveSearchKit.xcframework" });
    const xc = b.addSystemCommand(&.{"xcodebuild"});
    xc.step.dependOn(&rm.step);
    xc.step.dependOn(&lipo.step);
    xc.addArgs(&.{ "-create-xcframework", "-library" });
    xc.addFileArg(universal);
    xc.addArgs(&.{ "-headers", "include", "-output", "WaveSearchKit.xcframework" });
    xc_step.dependOn(&xc.step);
}
