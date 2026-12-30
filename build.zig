const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // stdx's `utf8` validates names in the decoder and the name section. It is
    // part of the module: a consumer resolves it through this import.
    const stdx_dep = b.dependency("stdx", .{ .target = target, .optimize = optimize });

    // The two exported modules are layered. `wasm` is the core and knows
    // nothing about `wasm-wasi`; `wasm-wasi` imports `wasm`.
    const mod = b.addModule("wasm", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "stdx", .module = stdx_dep.module("stdx") }},
    });

    const wasi = b.addModule("wasm-wasi", .{
        .root_source_file = b.path("src/wasi/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "wasm", .module = mod },
        },
    });

    // Everything below is developer-only. Returning early keeps testingx out
    // of a consumer's fetch graph.
    if (b.pkg_hash.len != 0) return;

    // testingx provides the test runner and the bench engine. It is lazy
    // because only the root build uses it; a consumer never fetches it. On the
    // first configure pass it is not fetched yet, `dependencyLazy` returns
    // null, and the build runner fetches it and reruns this script.
    const testingx_dep = b.dependencyLazy("testingx", .{ .target = target }) catch null;
    const test_runner: ?std.Build.Step.Compile.TestRunner = if (testingx_dep) |dep|
        .{ .path = dep.path("src/runner.zig"), .mode = .simple }
    else
        null;

    // `cli` is a lazy dev dependency for the same reason: only the developer
    // showcase CLI and the acceptance host import it, and a consumer returns
    // above. On the first configure pass it is not fetched yet,
    // `dependencyLazy` returns null, and the build runner fetches it and
    // reruns this script.
    const cli_dep = b.dependencyLazy("cli", .{ .target = target }) catch null;

    const test_step = b.step("test", "Run the unit tests");

    const mod_tests = b.addTest(.{ .root_module = mod, .test_runner = test_runner });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    // One filter is forwarded to both test binaries, so a filter that matches
    // none of one suite's tests passes it instead of failing the run.
    run_mod_tests.addArg("--allow-empty-filter");
    run_mod_tests.addPassthruArgs();
    test_step.dependOn(&run_mod_tests.step);

    const wasi_tests = b.addTest(.{ .root_module = wasi, .test_runner = test_runner });
    const run_wasi_tests = b.addRunArtifact(wasi_tests);
    run_wasi_tests.addArg("--allow-empty-filter");
    run_wasi_tests.addPassthruArgs();
    test_step.dependOn(&run_wasi_tests.step);

    // The WAST runner reads the spec files from the repository root and takes
    // paths as passthrough arguments.
    const wast_step = b.step("wast", "Run the WebAssembly spec testsuite through the WAST runner");
    const wast_mod = b.createModule(.{
        .root_source_file = b.path("test/wast/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "wasm", .module = mod }},
    });
    const wast_exe = b.addExecutable(.{ .name = "wast", .root_module = wast_mod });
    const run_wast = b.addRunArtifact(wast_exe);
    run_wast.setCwd(b.path("."));
    run_wast.addPassthruArgs();
    wast_step.dependOn(&run_wast.step);

    // The runner decides what counts as a pass, so its own tests run with the
    // unit tests.
    const wast_tests = b.addTest(.{ .root_module = wast_mod, .test_runner = test_runner });
    const run_wast_tests = b.addRunArtifact(wast_tests);
    run_wast_tests.addArg("--allow-empty-filter");
    run_wast_tests.addPassthruArgs();
    test_step.dependOn(&run_wast_tests.step);

    // The acceptance build cross-compiles Zig guests to wasm32-wasi and
    // wasm32-freestanding, builds the same WASI programs natively, and runs the
    // wasm artifacts under `wasm` plus `wasm-wasi` through the showcase CLI
    // (`examples/run.zig`). None of these artifacts are installed.
    const acceptance_step = b.step(
        "acceptance",
        "Build the acceptance guests and run them under wasm and wasm-wasi",
    );
    const demo_step = b.step(
        "demo",
        "Build the CLI showcase examples and run the demo driver",
    );

    // Zig's default CPU for wasm32 is lime1; naming it explicitly keeps the
    // guest builds pinned if the toolchain default changes.
    const wasm_cpu: std.Target.Query.CpuModel = .{ .explicit = &std.Target.wasm.cpu.lime1 };
    const wasi_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .wasi,
        .cpu_model = wasm_cpu,
    });
    const freestanding_target = b.resolveTargetQuery(.{
        .cpu_arch = .wasm32,
        .os_tag = .freestanding,
        .cpu_model = wasm_cpu,
    });

    const hello_wasm = b.addExecutable(.{
        .name = "hello",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/acceptance/src/hello.zig"),
            .target = wasi_target,
            .optimize = .ReleaseSmall,
        }),
    });
    const args_env_file_wasm = b.addExecutable(.{
        .name = "args_env_file",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/acceptance/src/args_env_file.zig"),
            .target = wasi_target,
            .optimize = .ReleaseSmall,
        }),
    });
    const stdio_wasm = b.addExecutable(.{
        .name = "stdio",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/acceptance/src/stdio.zig"),
            .target = wasi_target,
            .optimize = .ReleaseSmall,
        }),
    });
    const freestanding_wasm = b.addExecutable(.{
        .name = "freestanding",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/acceptance/src/freestanding.zig"),
            .target = freestanding_target,
            .optimize = .ReleaseSmall,
        }),
    });
    // A plugin module has no entry point, and -rdynamic exports its symbols.
    freestanding_wasm.entry = .disabled;
    freestanding_wasm.rdynamic = true;

    // Native builds of the WASI programs, for output comparison. They run on
    // the host, so they always target the host.
    const hello_native = b.addExecutable(.{
        .name = "hello_native",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/acceptance/src/hello.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSmall,
        }),
    });
    const args_env_file_native = b.addExecutable(.{
        .name = "args_env_file_native",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/acceptance/src/args_env_file.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSmall,
        }),
    });
    const stdio_native = b.addExecutable(.{
        .name = "stdio_native",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/acceptance/src/stdio.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSmall,
        }),
    });

    // Showcase guests: `escape` is a WASI command module, and `plugin` is a
    // freestanding module with no entry point whose exports `-rdynamic` keeps.
    const escape_wasm = b.addExecutable(.{
        .name = "escape",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/escape.zig"),
            .target = wasi_target,
            .optimize = .ReleaseSmall,
        }),
    });
    const plugin_wasm = b.addExecutable(.{
        .name = "plugin",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/plugin.zig"),
            .target = freestanding_target,
            .optimize = .ReleaseSmall,
        }),
    });
    plugin_wasm.entry = .disabled;
    plugin_wasm.rdynamic = true;

    const check_exe = b.addExecutable(.{
        .name = "check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("test/acceptance/check.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "wasm", .module = mod }},
        }),
    });
    const run_check = b.addRunArtifact(check_exe);
    run_check.setCwd(b.path("."));
    run_check.addFileArg(hello_native.getEmittedBin());
    run_check.addFileArg(args_env_file_native.getEmittedBin());
    run_check.addFileArg(stdio_native.getEmittedBin());
    run_check.addFileArg(hello_wasm.getEmittedBin());
    run_check.addFileArg(args_env_file_wasm.getEmittedBin());
    run_check.addFileArg(stdio_wasm.getEmittedBin());
    run_check.addFileArg(freestanding_wasm.getEmittedBin());

    // Everything that imports `cli` stays inside this block: on the first
    // configure pass the lazy dependency is null, the runner fetches it, and
    // reruns this script. The showcase CLI (`examples/run.zig`) is shared by
    // the acceptance driver and the demo.
    if (cli_dep) |dep| {
        const run_exe = b.addExecutable(.{
            .name = "run",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/run.zig"),
                .target = target,
                .optimize = optimize,
                .imports = &.{
                    .{ .name = "wasm", .module = mod },
                    .{ .name = "wasm-wasi", .module = wasi },
                    .{ .name = "cli", .module = dep.module("cli") },
                },
            }),
        });

        run_check.addFileArg(run_exe.getEmittedBin());
        acceptance_step.dependOn(&run_check.step);

        const demo_exe = b.addExecutable(.{
            .name = "demo",
            .root_module = b.createModule(.{
                .root_source_file = b.path("examples/demo.zig"),
                .target = target,
                .optimize = optimize,
            }),
        });
        const run_demo = b.addRunArtifact(demo_exe);
        run_demo.setCwd(b.path("."));
        run_demo.addFileArg(run_exe.getEmittedBin());
        run_demo.addFileArg(hello_wasm.getEmittedBin());
        run_demo.addFileArg(args_env_file_wasm.getEmittedBin());
        run_demo.addFileArg(escape_wasm.getEmittedBin());
        run_demo.addFileArg(plugin_wasm.getEmittedBin());
        // The driver prints sections and PASS lines, so inherit stdio to keep
        // the showcase output visible in `zig build demo`.
        run_demo.stdio = .inherit;
        run_demo.has_side_effects = true;
        demo_step.dependOn(&run_demo.step);
    }

    // The benchmarks run through testingx's Go-style benchmark engine. The
    // bench module is always `.fast`, whatever -Doptimize says: testingx keeps
    // each imported module's optimize mode, and the suite itself is built fast,
    // so sharing `mod` would measure safety-checked code against fast baselines.
    if (b.lazyImport(@This(), "testingx")) |testingx| {
        const dep = testingx_dep orelse unreachable;
        const bench_mod = b.createModule(.{
            .root_source_file = b.path("src/root.zig"),
            .target = target,
            .optimize = .fast,
            .imports = &.{.{ .name = "stdx", .module = stdx_dep.module("stdx") }},
        });
        const run_bench = testingx.addBench(b, .{
            .module = dep.module("testingx"),
            .root_source_file = b.path("bench/bench.zig"),
            .imports = &.{.{ .name = "wasm", .module = bench_mod }},
            .target = target,
        });
        run_bench.setCwd(b.path("."));
        run_bench.addPassthruArgs();
        const bench_step = b.step("bench", "Run the interpreter benchmarks (testingx)");
        bench_step.dependOn(&run_bench.step);
    }

    // The fuzz entry point mutates seed modules through decode, validate,
    // spawn, and call. It runs with the standard optimize option (Debug by
    // default) so the safety checks are on.
    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("test/fuzz/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "wasm", .module = mod }},
    });
    const fuzz_step = b.step("fuzz", "Fuzz the decoder, validator, and interpreter");
    const fuzz_exe = b.addExecutable(.{
        .name = "fuzz",
        .root_module = fuzz_mod,
    });
    const run_fuzz = b.addRunArtifact(fuzz_exe);
    run_fuzz.setCwd(b.path("."));
    run_fuzz.addPassthruArgs();
    fuzz_step.dependOn(&run_fuzz.step);

    // The fuzz helpers' unit tests run through the same simple runner as the
    // module suites. The allow-empty flag lets one filter pass to all three
    // binaries when it only matches one suite.
    const fuzz_tests = b.addTest(.{ .root_module = fuzz_mod, .test_runner = test_runner });
    const run_fuzz_tests = b.addRunArtifact(fuzz_tests);
    run_fuzz_tests.setCwd(b.path("."));
    run_fuzz_tests.addArg("--allow-empty-filter");
    run_fuzz_tests.addPassthruArgs();
    test_step.dependOn(&run_fuzz_tests.step);

    // A bounded smoke run of the fuzzer is part of `test`, so the mutation
    // harness cannot rot between full `zig build fuzz` runs.
    const run_fuzz_smoke = b.addRunArtifact(fuzz_exe);
    run_fuzz_smoke.setCwd(b.path("."));
    run_fuzz_smoke.addArgs(&.{ "--iterations", "300" });
    test_step.dependOn(&run_fuzz_smoke.step);
}
