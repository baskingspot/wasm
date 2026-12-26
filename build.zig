const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // The two exported modules are layered. `wasm` is the core and knows
    // nothing about `wasm-wasi`; `wasm-wasi` imports `wasm`.
    const mod = b.addModule("wasm", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const wasi = b.addModule("wasm-wasi", .{
        .root_source_file = b.path("src/wasi/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "wasm", .module = mod },
        },
    });

    // Everything below is developer-only. Returning early keeps dependencies
    // out of a consumer's fetch graph.
    if (b.pkg_hash.len != 0) return;

    const test_step = b.step("test", "Run the unit tests");

    const mod_tests = b.addTest(.{ .root_module = mod });
    const run_mod_tests = b.addRunArtifact(mod_tests);
    run_mod_tests.addPassthruArgs();
    test_step.dependOn(&run_mod_tests.step);

    const wasi_tests = b.addTest(.{ .root_module = wasi });
    const run_wasi_tests = b.addRunArtifact(wasi_tests);
    run_wasi_tests.addPassthruArgs();
    test_step.dependOn(&run_wasi_tests.step);
}
