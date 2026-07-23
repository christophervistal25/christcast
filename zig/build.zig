const std = @import("std");

// Every core source file, listed explicitly rather than discovered
// transitively through `src/core/root.zig`: `zig test` only extracts
// `test` blocks from files the compiler actually semantically analyzes,
// and functions that are never called (e.g. index.build, only invoked
// from the CLI, not from any test) don't pull their callees' files in.
// Listing each file as its own test root guarantees full coverage.
const core_test_files = [_][]const u8{
    "src/core/codepoints.zig",
    "src/core/apps.zig",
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

// UI-only test files (GTK3/X11-dependent) — separate from core_test_files
// since they need linkLibC + linkSystemLibrary, matching Go's `-tags gtk`
// build separation (the pure core library builds without any GTK/X11 dev
// headers installed; the UI is opt-in via -Dui=true, matching Go's
// `make build` vs `make build-ui`).
const ui_test_files = [_][]const u8{
    "src/ui/hotkey.zig",
    "src/ui/launch.zig",
};

// pkg-config package names whose --cflags/--libs get applied to any
// Compile step that needs GTK3 (the window + CSS loading, not the
// X11-only hotkey listener, which links directly against -lX11 with no
// pkg-config file needed on this system).
const gtk_pkgs = [_][]const u8{"gtk+-3.0"};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});
    const with_ui = b.option(bool, "ui", "Build the GTK3 overlay + X11 hotkey (requires gtk3/X11 dev headers)") orelse false;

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

    if (with_ui) {
        const ui_mod = b.addModule("ui", .{
            .root_source_file = b.path("src/ui/root.zig"),
            .target = target,
            .optimize = optimize,
        });
        ui_mod.addImport("core", core_mod);
        linkX11(b, ui_mod);
        linkGtk(b, ui_mod);

        const ui_exe = b.addExecutable(.{
            .name = "chriscast",
            .root_source_file = b.path("src/ui/main.zig"),
            .target = target,
            .optimize = optimize,
        });
        ui_exe.root_module.addImport("core", core_mod);
        ui_exe.root_module.addImport("ui", ui_mod);
        linkX11(b, &ui_exe.root_module);
        linkGtk(b, &ui_exe.root_module);
        b.installArtifact(ui_exe);

        const run_ui_cmd = b.addRunArtifact(ui_exe);
        run_ui_cmd.step.dependOn(b.getInstallStep());
        if (b.args) |args| run_ui_cmd.addArgs(args);
        const run_ui_step = b.step("run-ui", "Run chriscast (GTK overlay + daemon)");
        run_ui_step.dependOn(&run_ui_cmd.step);

        for (ui_test_files) |f| {
            const t = b.addTest(.{
                .root_source_file = b.path(f),
                .target = target,
                .optimize = optimize,
            });
            linkX11(b, &t.root_module);
            const run_t = b.addRunArtifact(t);
            test_step.dependOn(&run_t.step);
        }

        const window_test = b.addTest(.{
            .root_source_file = b.path("src/ui/window.zig"),
            .target = target,
            .optimize = optimize,
        });
        window_test.root_module.addImport("core", core_mod);
        linkGtk(b, &window_test.root_module);
        const run_window_test = b.addRunArtifact(window_test);
        test_step.dependOn(&run_window_test.step);
    }
}

fn linkX11(b: *std.Build, mod: *std.Build.Module) void {
    _ = b;
    mod.link_libc = true;
    mod.linkSystemLibrary("X11", .{});
}

/// Applies gtk+-3.0's pkg-config cflags/libs to `mod`. Shells out to
/// pkg-config at configure time rather than hardcoding paths, since
/// GTK3's include path list is long and distro-dependent (confirmed
/// working against this system's pkg-config output during design).
fn linkGtk(b: *std.Build, mod: *std.Build.Module) void {
    mod.link_libc = true;

    for (gtk_pkgs) |pkg| {
        const cflags = b.run(&.{ "pkg-config", "--cflags-only-I", pkg });
        var it = std.mem.tokenizeScalar(u8, cflags, ' ');
        while (it.next()) |flag| {
            const trimmed = std.mem.trim(u8, flag, " \n\r\t");
            if (std.mem.startsWith(u8, trimmed, "-I")) {
                mod.addIncludePath(.{ .cwd_relative = trimmed[2..] });
            }
        }

        const libs = b.run(&.{ "pkg-config", "--libs-only-l", pkg });
        var lit = std.mem.tokenizeScalar(u8, libs, ' ');
        while (lit.next()) |flag| {
            const trimmed = std.mem.trim(u8, flag, " \n\r\t");
            if (std.mem.startsWith(u8, trimmed, "-l")) {
                mod.linkSystemLibrary(trimmed[2..], .{});
            }
        }
    }
}
