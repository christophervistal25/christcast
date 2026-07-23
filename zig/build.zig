const std = @import("std");

// Every core source file, listed explicitly rather than discovered
// transitively through `src/core/root.zig`: `zig test` only extracts
// `test` blocks from files the compiler actually semantically analyzes,
// and functions that are never called (e.g. index.build, only invoked
// from the CLI, not from any test) don't pull their callees' files in.
// Listing each file as its own test root guarantees full coverage.
const core_test_files = [_][]const u8{
    "src/core/codepoints.zig",
    "src/core/normalize.zig",
    "src/core/score.zig",
    "src/core/store.zig",
    "src/core/trie.zig",
    "src/core/trigram.zig",
    "src/core/config.zig",
    "src/core/scanner.zig",
    "src/core/index.zig",
    "src/core/search.zig",
    "src/core/watcher.zig",
    "src/core/ipc.zig",
    "src/core/daemon.zig",
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const core_mod = b.addModule("core", .{
        .root_source_file = b.path("src/core/root.zig"),
        .target = target,
        .optimize = optimize,
    });

    const exe = b.addExecutable(.{
        .name = "chriscast-core",
        .root_source_file = b.path("src/cli/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    exe.root_module.addImport("core", core_mod);
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| run_cmd.addArgs(args);
    const run_step = b.step("run", "Run chriscast-core");
    run_step.dependOn(&run_cmd.step);

    const test_step = b.step("test", "Run core library tests");
    for (core_test_files) |f| {
        const t = b.addTest(.{
            .root_source_file = b.path(f),
            .target = target,
            .optimize = optimize,
        });
        const run_t = b.addRunArtifact(t);
        test_step.dependOn(&run_t.step);
    }
}
