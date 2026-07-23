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

        // Own test root for the same reason as window_test above: nothing
        // calls settings.show() from a test, so without this Zig's lazy
        // analysis wouldn't compile-check its body at all via window_test
        // alone (window.zig only calls it from a GTK callback, never from
        // a test).
        const settings_test = b.addTest(.{
            .root_source_file = b.path("src/ui/settings.zig"),
            .target = target,
            .optimize = optimize,
        });
        settings_test.root_module.addImport("core", core_mod);
        linkGtk(b, &settings_test.root_module);
        const run_settings_test = b.addRunArtifact(settings_test);
        test_step.dependOn(&run_settings_test.step);
    }

    addInstallUserStep(b);
    addReleaseStep(b);
}

/// Copies the locally-built binaries plus desktop-integration files
/// (dist/chriscast.{service,desktop,svg}) into the standard XDG user
/// dirs — mirrors the Go Makefile's `install` target, with one
/// deliberate omission: it does NOT run `systemctl --user enable --now`
/// itself. Starting/enabling a background service is a user decision,
/// not something a build step should do silently; it prints the command
/// instead. Requires `zig build -Dui=true` to have been run first (or
/// run together, e.g. `zig build -Dui=true install-user`) since it
/// installs both binaries.
fn addInstallUserStep(b: *std.Build) void {
    const step = b.step("install-user", "Install chriscast(-core) to ~/.local/bin and desktop integration files to ~/.local/share (does not enable the systemd service)");
    const cmd = b.addSystemCommand(&.{
        "sh", "-c",
        \\set -e
        \\mkdir -p "$HOME/.local/bin" "$HOME/.config/systemd/user" "$HOME/.local/share/applications" "$HOME/.local/share/icons/hicolor/scalable/apps"
        \\install -m755 zig-out/bin/chriscast-core "$HOME/.local/bin/chriscast-core"
        \\if [ -f zig-out/bin/chriscast ]; then install -m755 zig-out/bin/chriscast "$HOME/.local/bin/chriscast"; fi
        \\cp ../dist/chriscast.service "$HOME/.config/systemd/user/chriscast.service"
        \\cp ../dist/chriscast.desktop "$HOME/.local/share/applications/chriscast.desktop"
        \\cp ../dist/chriscast.svg "$HOME/.local/share/icons/hicolor/scalable/apps/chriscast.svg"
        \\update-desktop-database "$HOME/.local/share/applications" 2>/dev/null || true
        \\gtk-update-icon-cache -f -t "$HOME/.local/share/icons/hicolor" 2>/dev/null || true
        \\echo "Installed to ~/.local/bin, desktop entry + systemd unit installed."
        \\echo "To enable the daemon: systemctl --user daemon-reload && systemctl --user enable --now chriscast.service"
        ,
    });
    cmd.step.dependOn(b.getInstallStep());
    step.dependOn(&cmd.step);
}

const ReleaseTarget = struct { triple: []const u8, archive_name: []const u8, exe_suffix: []const u8 = "" };
const release_targets = [_]ReleaseTarget{
    .{ .triple = "x86_64-linux-gnu", .archive_name = "linux_amd64" },
    .{ .triple = "aarch64-linux-gnu", .archive_name = "linux_arm64" },
    .{ .triple = "x86_64-windows-gnu", .archive_name = "windows_amd64", .exe_suffix = ".exe" },
};

/// Cross-compiles `chriscast-core` (CLI only — matches Go's existing
/// release precedent: the GTK UI needs GTK3/X11 dev headers present for
/// the *target* architecture, which pkg-config-based linking can't
/// satisfy from a single host without per-arch sysroots, so it isn't
/// cross-compiled here either. Users who want the UI build it locally
/// with -Dui=true, same as Go's "make build-ui" was always required for
/// that even in the old release process). Zig can cross-compile the
/// dependency-free core without any extra toolchain, unlike Go+cgo.
///
/// The Windows target is index/search/bench only — `daemon`/`query`
/// print a friendly "not supported on this platform" and exit(1) there
/// (see the comptime gate in cli/main.zig) rather than failing to
/// compile, since core.daemon/core.watcher use raw POSIX APIs (Sigaction,
/// Linux inotify syscalls) with no Windows equivalent implemented yet.
/// Confirmed via `file`: produces a real PE32+ executable; not
/// functionally run-tested on actual Windows/Wine in this environment
/// (neither was available) — compile-verified, not execution-verified.
fn addReleaseStep(b: *std.Build) void {
    const step = b.step("release", "Cross-compile chriscast-core for linux x86_64+aarch64 and windows x86_64, archive into zig-out/release/");
    for (release_targets) |rt| {
        const query = std.Target.Query.parse(.{ .arch_os_abi = rt.triple }) catch @panic("bad target triple");
        const rtarget = b.resolveTargetQuery(query);

        const rcore_mod = b.createModule(.{
            .root_source_file = b.path("src/core/root.zig"),
            .target = rtarget,
            .optimize = .ReleaseFast,
        });
        const rexe = b.addExecutable(.{
            .name = "chriscast-core",
            .root_source_file = b.path("src/cli/main.zig"),
            .target = rtarget,
            .optimize = .ReleaseFast,
        });
        rexe.root_module.addImport("core", rcore_mod);

        const dest_dir = b.fmt("release/{s}", .{rt.archive_name});
        const install = b.addInstallArtifact(rexe, .{
            .dest_dir = .{ .override = .{ .custom = dest_dir } },
        });

        const bin_name = b.fmt("chriscast-core{s}", .{rt.exe_suffix});
        const archive_name = b.fmt("chriscast-core_{s}.tar.gz", .{rt.archive_name});
        const tar = b.addSystemCommand(&.{
            "tar", "-czf",
        });
        tar.addArg(b.fmt("zig-out/{s}/{s}", .{ dest_dir, archive_name }));
        tar.addArg("-C");
        tar.addArg(b.fmt("zig-out/{s}", .{dest_dir}));
        tar.addArg(bin_name);
        tar.step.dependOn(&install.step);

        step.dependOn(&tar.step);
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
