// SPDX-FileCopyrightText: Yorhel <projects@yorhel.nl>
// SPDX-License-Identifier: MIT

const std = @import("std");

fn homebrewNcurses() ?[]const u8 {
    for ([_][]const u8{ "/opt/homebrew/opt/ncurses", "/usr/local/opt/ncurses" }) |p| {
        var dir = std.fs.openDirAbsolute(p, .{}) catch continue;
        defer dir.close();
        dir.access("include/curses.h", .{}) catch continue;
        return p;
    }
    return null;
}

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const pie = b.option(bool, "pie", "Build with PIE support (by default: target-dependant)");
    const strip = b.option(bool, "strip", "Strip debugging info (by default false)") orelse false;

    const main_mod = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .strip = strip,
        .link_libc = true,
    });
    // macOS ships an ncurses from 2008, prefer Homebrew's when it is installed.
    const ncurses_prefix = b.option([]const u8, "ncurses-prefix", "Prefix of the ncurses to link with (default on macOS: Homebrew's, if installed)") orelse
        if (target.result.os.tag.isDarwin()) homebrewNcurses() else null;
    if (ncurses_prefix) |p| {
        main_mod.addIncludePath(.{ .cwd_relative = b.pathJoin(&.{ p, "include" }) });
        main_mod.addLibraryPath(.{ .cwd_relative = b.pathJoin(&.{ p, "lib" }) });
        main_mod.addCMacro("_DARWIN_C_SOURCE", "1");
        main_mod.linkSystemLibrary("ncursesw", .{ .use_pkg_config = .no });
    } else main_mod.linkSystemLibrary("ncursesw", .{});
    main_mod.linkSystemLibrary("zstd", .{});

    const exe = b.addExecutable(.{
        .name = "ncdu",
        .root_module = main_mod,
    });
    exe.pie = pie;
    // https://github.com/ziglang/zig/blob/faccd79ca5debbe22fe168193b8de54393257604/build.zig#L745-L748
    if (target.result.os.tag.isDarwin()) {
        // useful for package maintainers
        exe.headerpad_max_install_names = true;
    }
    b.installArtifact(exe);

    const run_cmd = b.addRunArtifact(exe);
    run_cmd.step.dependOn(b.getInstallStep());
    if (b.args) |args| {
        run_cmd.addArgs(args);
    }

    const run_step = b.step("run", "Run the app");
    run_step.dependOn(&run_cmd.step);

    const unit_tests = b.addTest(.{
        .root_module = main_mod,
    });
    unit_tests.pie = pie;

    const run_unit_tests = b.addRunArtifact(unit_tests);

    const test_step = b.step("test", "Run unit tests");
    test_step.dependOn(&run_unit_tests.step);
}
