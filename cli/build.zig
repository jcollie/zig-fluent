// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! `fluent`, the command-line tool: check, compare, tabulate and format
//! translation files.
//!
//! Its own project, because it needs zig-bidi and the library does not. A
//! dependency declared in the library's manifest, even a lazy one, is written
//! into the Nix expression of every package downstream of the library, so the
//! tool's dependencies are declared here instead. `zig build run` and
//! `zig build cli` in the parent run this. The library comes from the
//! checkout this sits inside, by path, so the two are always the same code.

const std = @import("std");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    const fluent = b.dependency("fluent", .{
        .target = target,
        .optimize = optimize,
    }).module("fluent");
    const bidi = b.dependency("bidi", .{
        .target = target,
        .optimize = optimize,
    }).module("bidi");

    const exe = b.addExecutable(.{
        .name = "fluent",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "fluent", .module = fluent },
                .{ .name = "bidi", .module = bidi },
            },
        }),
    });
    b.installArtifact(exe);

    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run the fluent command-line tool; pass its arguments after --")
        .dependOn(&run.step);

    const test_step = b.step("test", "Run the unit tests and the end-to-end cases");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = exe.root_module })).step);
    addCases(b, exe, test_step);

    const check_step = b.step("check", "Compile everything without running it");
    check_step.dependOn(&exe.step);
}

/// One run of the command-line tool and what it must print.
const Case = struct {
    name: []const u8,
    args: []const []const u8,
    stdin: ?[]const u8 = null,
    exit: u8,
    stdout: []const u8,
    stderr: []const u8 = "",
};

/// Every case in `tests/cases.zon`, run from inside `tests` so that the paths
/// it prints are the short ones written there.
fn addCases(b: *std.Build, exe: *std.Build.Step.Compile, test_step: *std.Build.Step) void {
    const cases: []const Case = @import("tests/cases.zon");
    for (cases) |case| {
        const run = b.addRunArtifact(exe);
        run.setName(b.fmt("fluent {s}", .{case.name}));
        run.setCwd(b.path("tests"));
        run.addArgs(case.args);
        if (case.stdin) |bytes| run.setStdIn(.{ .bytes = bytes });
        run.expectExitCode(case.exit);
        run.expectStdOutEqual(case.stdout);
        run.expectStdErrEqual(case.stderr);
        // The fixtures are named as plain arguments rather than as inputs, so
        // nothing would tell the cache that one of them changed.
        run.has_side_effects = true;
        test_step.dependOn(&run.step);
    }
}
