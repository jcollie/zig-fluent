// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

const std = @import("std");

/// The manifest, read for the one thing the C API has to agree with it about:
/// `fluent_version()` returns this rather than a second copy kept in a header.
const manifest = @import("build.zig.zon");

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // One module. The parser and the runtime live together because splitting
    // them would cost every consumer a dependency edge to save nothing: Zig
    // only analyses what is referenced, so a linter that imports the parser
    // never compiles the resolver, and an application that formats messages
    // never compiles the serializer.
    // Dates, the proleptic Gregorian calendar and the IANA timezone database
    // come from zig-datetime rather than being written again here. Not a lazy
    // dependency: formatting a date is part of what this library does, so a
    // consumer needs it.
    const datetime = b.dependency("datetime", .{
        .target = target,
        .optimize = optimize,
    });

    const mod = b.addModule("fluent", .{
        .root_source_file = b.path("src/root.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{
            .{ .name = "datetime", .module = datetime.module("datetime") },
        },
    });

    // macOS keeps the user's language in its preferences rather than in the
    // environment, and `src/darwin.zig` asks CoreFoundation for it. The
    // declarations are written by hand, as `src/windows.zig`'s are, and this
    // links the framework they need. Only for that target: the
    // framework does not exist elsewhere, and on a host without the macOS SDK
    // even a cross build cannot find it.
    if (target.result.os.tag.isDarwin()) {
        mod.linkFramework("CoreFoundation", .{});
    }

    // Passed straight through to `cldr/`, so that `zig build gen-cldr -Dcldr`
    // still means what it always did from here.
    const with_cldr = b.option(
        bool,
        "cldr",
        "With `gen-cldr`: fetch the CLDR data packages (132 MB) rather than being given three directories",
    ) orelse false;

    // Regenerate the CLDR tables under src/cldr/, which is `cldr/`'s errand
    // rather than this build's: the three data packages it reads unpack to
    // 132 MB, and a project that mentioned them would hand them to everything
    // generated from its manifest -- `build.zig.zon.nix`, and so every Nix
    // build of this library. They live in `cldr/build.zig.zon` instead, and
    // nothing here knows their names.
    //
    // What it writes is committed, so an ordinary build reads the tables and
    // fetches nothing. See the comment at the top of cldr/src/gen_cldr.zig.
    const gen_cldr_step = b.step(
        "gen-cldr",
        "Regenerate src/cldr/, in cldr/ -- `-Dcldr` to fetch the data, or name three directories after `--`",
    );
    const gen_cldr_run = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "run" });
    gen_cldr_run.setCwd(b.path("cldr"));
    gen_cldr_run.stdio = .inherit;
    gen_cldr_run.has_side_effects = true;
    if (with_cldr) gen_cldr_run.addArg("-Dcldr");
    // Always the `--`, since whether anything follows it is not known until
    // the step runs; with nothing after it that project sees no arguments.
    gen_cldr_run.addArg("--");
    gen_cldr_run.addPassthruArgs();
    gen_cldr_step.dependOn(&gen_cldr_run.step);

    // A worked example: read the user's language out of the environment, pick
    // the closest of the translations shipped with it, and print in that one.
    // It is built and tested like everything else, so it cannot rot.
    const example = b.addExecutable(.{
        .name = "greeting",
        .root_module = b.createModule(.{
            .root_source_file = b.path("examples/greeting.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{.{ .name = "fluent", .module = mod }},
        }),
    });

    const run_example = b.addRunArtifact(example);
    run_example.stdio = .inherit;
    run_example.addPassthruArgs();
    const example_step = b.step("example", "Run the worked example; pass a locale to override the environment");
    example_step.dependOn(&run_example.step);

    const test_step = b.step("test", "Run tests");
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = example.root_module })).step);
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = mod })).step);

    // The library from the outside: real `.ftl` text through a real bundle.
    // A module of its own so that `zig build test` runs it while a consumer of
    // the library never compiles it.
    const bundle_tests = b.createModule(.{
        .root_source_file = b.path("tests/bundle.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "fluent", .module = mod }},
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = bundle_tests })).step);

    // `fluent`, the command-line tool: check, compare, tabulate and format
    // translation files. Installed alongside the C library, since anyone
    // shipping translations wants it whatever language their program is in,
    // and so available to a package that depends on this one as
    // `artifact("fluent")`. zig-bidi is the tool's alone; the library never
    // imports it.
    const bidi = b.dependency("bidi", .{
        .target = target,
        .optimize = optimize,
    });
    const cli = b.addExecutable(.{
        .name = "fluent",
        .root_module = b.createModule(.{
            .root_source_file = b.path("src/cli/main.zig"),
            .target = target,
            .optimize = optimize,
            .imports = &.{
                .{ .name = "fluent", .module = mod },
                .{ .name = "bidi", .module = bidi.module("bidi") },
            },
        }),
    });
    b.installArtifact(cli);

    const run_cli = b.addRunArtifact(cli);
    run_cli.addPassthruArgs();
    const run_cli_step = b.step("run", "Run the fluent command-line tool; pass its arguments after --");
    run_cli_step.dependOn(&run_cli.step);

    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = cli.root_module })).step);
    addCliCases(b, cli, test_step);

    // The three corpora this library is measured against live in
    // `conformance/`, which is a project of its own so that two monorepos and
    // a spec repository stay out of this manifest. They are not part of
    // `zig build test`: this step is what runs them, and it fetches when it
    // is asked for and not before.
    const conformance_step = b.step("conformance", "Run the conformance suites, in conformance/");
    const conformance_run = b.addSystemCommand(&.{ b.graph.zig_exe, "build", "test" });
    conformance_run.setCwd(b.path("conformance"));
    conformance_run.stdio = .inherit;
    // Its inputs are a corpus fetched into the package cache rather than
    // anything this build declares, so there is nothing here for the build
    // runner to decide it is up to date against.
    conformance_run.has_side_effects = true;
    // Straight through with no `--` in front of them, unlike `gen-cldr`
    // below, because what anyone wants to pass here is a build flag for that
    // project rather than an argument for a program it runs:
    // `zig build conformance -- --summary all`.
    conformance_run.addPassthruArgs();
    conformance_step.dependOn(&conformance_run.step);

    // -- fuzzing -------------------------------------------------------------
    //
    // What the parser and the formatters must do with input nobody wrote. The
    // targets are ordinary tests as well, so `zig build test` exercises the
    // same properties on the seeds checked in beside them.
    const fuzz_mod = b.createModule(.{
        .root_source_file = b.path("tests/fuzz.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "fluent", .module = mod }},
    });

    // Every target shares one binary and so one run, so naming a target is
    // what you want when a finding is being chased:
    // `zig build fuzz --fuzz -Dfuzz-filter=parse`.
    const fuzz_filter = b.option(
        []const u8,
        "fuzz-filter",
        "Fuzz or test only the targets whose name contains this",
    );
    const fuzz_tests = b.addTest(.{
        .root_module = fuzz_mod,
        .filters = if (fuzz_filter) |f| &.{f} else &.{},
        // The self-hosted backend, which is what Debug uses otherwise, emits
        // no coverage instrumentation, and without it the fuzzer has nothing
        // to steer by: a run ends with "corrupted coverage file: pcs_len was
        // zero". `build.zig` cannot see whether `--fuzz` was passed, so this
        // is always on, at a few seconds' extra compile.
        .use_llvm = true,
    });
    test_step.dependOn(&b.addRunArtifact(fuzz_tests).step);

    // A step of its own for `zig build fuzz --fuzz`, holding nothing else: the
    // fuzzer takes over the terminal and runs until it is stopped, so it must
    // not be reached by `zig build test`.
    const fuzz_step = b.step("fuzz", "The fuzz targets: add --fuzz to fuzz them");
    fuzz_step.dependOn(&b.addRunArtifact(fuzz_tests).step);

    // The loop that drives those same targets without Zig's fuzzer: no
    // coverage, but a run that a seed reproduces exactly, and a way to replay
    // any one input, the fuzzer's findings included. Optimised, because a
    // fuzzer's whole job is how many inputs it gets through, and ReleaseSafe
    // keeps every check that makes a failure a failure.
    const fuzz_run = b.addExecutable(.{
        .name = "zig-fluent-fuzz",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/fuzz.zig"),
            .target = b.graph.host,
            .optimize = .ReleaseSafe,
            .imports = &.{.{ .name = "fuzz_targets", .module = fuzz_mod }},
        }),
    });
    const run_fuzz = b.addRunArtifact(fuzz_run);
    run_fuzz.stdio = .inherit;
    run_fuzz.addPassthruArgs();
    const fuzz_run_step = b.step("fuzz-run", "Fuzz the targets with a loop of our own");
    fuzz_run_step.dependOn(&run_fuzz.step);

    // The driver has a doctest of its own, and nothing else would run it.
    test_step.dependOn(&b.addRunArtifact(
        b.addTest(.{ .root_module = fuzz_run.root_module }),
    ).step);

    // Nothing else builds these, so without this they could stop compiling and
    // `zig build test` would not notice.
    const check_step = b.step("check", "Compile everything without running it");
    check_step.dependOn(&fuzz_run.step);
    check_step.dependOn(&example.step);
    check_step.dependOn(&cli.step);

    // -- the C library -------------------------------------------------------
    //
    // What a non-Zig project consumes: `libfluent.a`, `libfluent.so` and
    // `include/fluent.h`, plus a pkg-config file so that a Makefile or a
    // meson build can find them without being told where they are.
    //
    // `src/c.zig` is a wrapper and nothing else -- opaque handles, C strings
    // and the errors turned into return values the header documents. The
    // header is written by hand rather than generated, because it is the
    // documentation a C programmer reads and `zig translate-c` in reverse
    // would produce something nobody would want to read.
    const c_options = b.addOptions();
    c_options.addOption([]const u8, "version", manifest.version);

    const c_mod = b.createModule(.{
        .root_source_file = b.path("src/c.zig"),
        .target = target,
        .optimize = optimize,
        // libc's allocator, because a C program's memory is libc's memory,
        // and `std.c.environ` is where the environment is read from.
        .link_libc = true,
        .imports = &.{
            .{ .name = "fluent", .module = mod },
            .{ .name = "build_options", .module = c_options.createModule() },
        },
    });

    // Both linkages, because which one a consumer wants is theirs to decide:
    // a static library is the simpler thing to ship, and a shared one is what
    // a distribution packages.
    const c_static = b.addLibrary(.{
        .name = "fluent",
        .linkage = .static,
        .root_module = c_mod,
    });
    const c_shared = b.addLibrary(.{
        .name = "fluent",
        .linkage = .dynamic,
        .version = parseVersion(manifest.version),
        .root_module = c_mod,
    });
    c_static.installHeader(b.path("include/fluent.h"), "fluent.h");

    // Only `fluent_*` leaves the shared library, each tagged with a symbol
    // version; everything else -- the sanitizer runtime, compiler-rt, the
    // Zig standard library -- is local, so it cannot clash with another copy
    // in the same process. ELF only: it is the format with symbol versions.
    //
    // During 0.x every minor release may break the ABI, and Zig's build
    // system can only name the SONAME after the major version, so the SONAME
    // is `libfluent.so.0` throughout. The version node is what tells 0.x
    // releases apart instead: each exports everything under its own node
    // alone, `FLUENT_0.3`, inheriting nothing, so a program linked against
    // 0.2 is refused by the loader -- "version `FLUENT_0.2' not found" --
    // rather than run against an ABI that changed under it. Generated from
    // the manifest, so it cannot fall out of step with the version.
    //
    // At 1.0 this stops being right: nodes must then be kept and inherited,
    // `FLUENT_1.1` adding to `FLUENT_1.0`, and the script becomes a file
    // written by hand. The panic is there so that 1.0 cannot be tagged
    // without noticing.
    if (target.result.ofmt == .elf) {
        const version = parseVersion(manifest.version);
        if (version.major != 0) @panic("1.0: replace the generated version script with src/fluent.map; see docs/abi-1.0.md");
        const script = b.addWriteFiles().add("fluent.map", b.fmt(
            \\FLUENT_{d}.{d} {{
            \\    global:
            \\        fluent_*;
            \\    local:
            \\        *;
            \\}};
            \\
        , .{ version.major, version.minor }));
        c_shared.setVersionScript(script);
        // Zig's own ELF linker, which a Debug build uses, accepts a version
        // script and then ignores it: every symbol comes out global and
        // unversioned. LLD honours it, and needs LLVM to feed it.
        c_shared.use_llvm = true;
        c_shared.use_lld = true;
    }

    // Zig's own runtime helpers, put inside the library rather than left for
    // the linker to find. Zig links `compiler_rt` for you and `cc` does not,
    // so without this a static library built at anything but `-ODebug` fails
    // to link from a Makefile with `undefined reference to
    // __zig_probe_stack` -- and fails there and nowhere else, because
    // everything in this build links it with Zig. `examples/c` is what caught
    // it.
    c_shared.bundle_compiler_rt = true;

    // Not into the archive on Darwin, though, where it trades one link error
    // for another: Zig does not pad archive members to eight bytes and
    // Apple's linker insists on it, so `ld` refuses the whole file with
    // "64-bit mach-o member 'compiler_rt.o' not 8-byte aligned". Nothing here
    // needs those helpers on the targets Darwin runs on -- the stack probe
    // that provoked this is x86 -- so the archive is left without them and
    // the CI step that builds `examples/c` is what will say if that stops
    // being true.
    c_static.bundle_compiler_rt = !target.result.os.tag.isDarwin();

    const install_c = b.step("c", "Build and install the C library and its header");

    // On every Unix the two linkages have different file names and can sit in
    // one directory without noticing each other: `libfluent.a` beside
    // `libfluent.so`. On Windows they do not. Zig names a static library
    // `fluent.lib` there whatever the ABI, and names the import library that
    // goes with `fluent.dll` the same thing -- so installing both wrote one
    // path twice, the archive won, and `fluent.dll` was shipped with no way
    // to link against it at all. Nothing noticed because every Windows
    // consumer this repository has links the static one.
    //
    // `libfluent.lib` for the static library is what zlib and libpng settled
    // on for exactly this collision, and it reads as the name the Unixes
    // already use. `examples/win32/build.bat` asks for it by that name.
    install_c.dependOn(&b.addInstallArtifact(c_static, .{
        .dest_sub_path = if (target.result.os.tag == .windows)
            "libfluent.lib"
        else
            null,
    }).step);
    install_c.dependOn(&b.addInstallArtifact(c_shared, .{}).step);

    // The pkg-config file names the install prefix, which this script cannot
    // see: it is decided when the build runs rather than when it is
    // configured. So everything but that line is formatted here and a small
    // program writes the file, handed the prefix as a path the build runner
    // resolves at that point.
    const pkg_config_writer = b.addExecutable(.{
        .name = "pkg-config-writer",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/pkg_config.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    const write_pkg_config = b.addRunArtifact(pkg_config_writer);
    const pkg_config_file = write_pkg_config.addOutputFileArg("fluent.pc");
    write_pkg_config.addDirectoryArg(b.graph.path(.install_prefix, ""));
    write_pkg_config.addArg(pkgConfigBody(b, target));
    install_c.dependOn(&b.addInstallFileWithDir(
        pkg_config_file,
        .{ .custom = "share/pkgconfig" },
        "fluent.pc",
    ).step);
    b.getInstallStep().dependOn(install_c);

    // Ownership is the whole of what `src/c.zig` does, and a C program cannot
    // check its own for leaks. These can, because in a test build that file's
    // allocator is `std.testing.allocator` rather than libc's.
    // The C API's tests, which include holding the header against the Zig
    // side: `fluent_h` is translate-c's reading of `include/fluent.h`, and is
    // imported by this build alone so that the library never translates it.
    const fluent_h = b.addTranslateC(.{
        .root_source_file = b.path("include/fluent.h"),
        .target = target,
        .optimize = optimize,
    });
    const c_test_mod = b.createModule(.{
        .root_source_file = b.path("src/c.zig"),
        .target = target,
        .optimize = optimize,
        .link_libc = true,
        .imports = &.{
            .{ .name = "fluent", .module = mod },
            .{ .name = "build_options", .module = c_options.createModule() },
            .{ .name = "fluent_h", .module = fluent_h.createModule() },
        },
    });
    test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = c_test_mod })).step);

    // -- the C ABI, against the goldens in abi/ -----------------------------
    //
    // `zig build test-abi` fails on any change to the C library a program
    // compiled against the committed goldens would notice; `zig build
    // update-abi` rewrites them after one made on purpose. The type layouts
    // come from a small object compiled for each target below -- never run,
    // only read -- and the symbols from the shared library just built, when
    // that is an ELF file. See tools/abi_check.zig and CONTRIBUTING.md.
    const abi_targets = [_][]const u8{
        "x86_64-linux-gnu",
        "aarch64-linux-gnu",
        "x86-linux-gnu",
        "x86_64-windows-gnu",
        "aarch64-macos",
    };
    const abi_checker = b.addExecutable(.{
        .name = "abi-check",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/abi_check.zig"),
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });
    check_step.dependOn(&abi_checker.step);

    const test_abi_step = b.step("test-abi", "Check the C library's ABI against the goldens in abi/");
    const update_abi_step = b.step("update-abi", "Rewrite the goldens in abi/ from this build");
    for ([_]struct { mode: []const u8, step: *std.Build.Step }{
        .{ .mode = "check", .step = test_abi_step },
        .{ .mode = "update", .step = update_abi_step },
    }) |job| {
        const run = b.addRunArtifact(abi_checker);
        run.has_side_effects = true;
        run.addArg(job.mode);
        run.addDirectoryArg(b.path("abi"));
        if (target.result.ofmt == .elf) run.addFileArg(c_shared.getEmittedBin()) else run.addArg("-");
        for (abi_targets) |name| {
            const abi_target = b.resolveTargetQuery(std.Target.Query.parse(.{ .arch_os_abi = name }) catch unreachable);
            const manifest_object = b.addObject(.{
                .name = b.fmt("abi-manifest-{s}", .{name}),
                .root_module = b.createModule(.{
                    .root_source_file = b.path("tools/abi_manifest.zig"),
                    .target = abi_target,
                    .optimize = .ReleaseSmall,
                    .imports = &.{.{
                        .name = "c_types",
                        .module = b.createModule(.{
                            .root_source_file = b.path("src/c_types.zig"),
                            .target = abi_target,
                            .optimize = .ReleaseSmall,
                        }),
                    }},
                }),
            });
            run.addPrefixedFileArg(b.fmt("{s}=", .{name}), manifest_object.getEmittedBin());
        }
        job.step.dependOn(&run.step);
    }
    test_step.dependOn(&b.addRunArtifact(
        b.addTest(.{ .root_module = pkg_config_writer.root_module }),
    ).step);

    // And the header from the outside: a C program that includes it, links the
    // static library and exercises the API the way a consumer would. It is the
    // only thing that can catch the header and an `export fn` drifting apart,
    // since nothing else in this build reads `include/fluent.h`.
    const c_api_test_mod = b.createModule(.{
        .target = target,
        .optimize = optimize,
        .link_libc = true,
    });
    c_api_test_mod.addCSourceFile(.{
        .file = b.path("tests/c_api.c"),
        .flags = &.{ "-std=c11", "-Wall", "-Wextra", "-Werror" },
    });
    c_api_test_mod.addIncludePath(b.path("include"));
    c_api_test_mod.linkLibrary(c_static);

    const c_api_test = b.addExecutable(.{
        .name = "c-api-test",
        .root_module = c_api_test_mod,
    });

    const run_c_api_test = b.addRunArtifact(c_api_test);
    run_c_api_test.expectExitCode(0);
    test_step.dependOn(&run_c_api_test.step);
    check_step.dependOn(&c_api_test.step);
    check_step.dependOn(&c_shared.step);

    // -- documentation -------------------------------------------------------
    //
    // Zig emits the API documentation as a side effect of compiling, so the
    // module is built as a library purely to get at it. What comes out is not
    // a page but a program: a WebAssembly viewer, its javascript, and a tar of
    // the sources it reads from.
    const library = b.addLibrary(.{ .name = "fluent", .root_module = mod });
    const install_docs = b.addInstallDirectory(.{
        .source_dir = library.getEmittedDocs(),
        .install_dir = .prefix,
        .install_subdir = "docs",
    });
    const docs_step = b.step("docs", "Build the API documentation into zig-out/docs");
    docs_step.dependOn(&install_docs.step);

    // The documentation is also what a plain `zig build` installs, because it
    // is the only artifact this project has: a Zig library is consumed as
    // source through the package manager, so there is no `.a` worth producing
    // and an install step with nothing in it makes a Nix build fail for want
    // of an output. It costs one extra compile of the module and nothing to
    // anyone depending on this library, who never runs this build script's
    // install step.
    b.getInstallStep().dependOn(&install_docs.step);

    // That viewer fetches `sources.tar` and `main.wasm` at runtime, which a
    // browser refuses to do from a `file://` page, so reading the docs locally
    // means serving them. It is the same reason `zig std` runs a server rather
    // than opening a file.
    const docs_port = b.option(u16, "docs-port", "Port for `zig build docs-serve` (default 8000)") orelse 8000;

    const docs_server = b.addExecutable(.{
        .name = "docs-server",
        .root_module = b.createModule(.{
            .root_source_file = b.path("tools/docs_server.zig"),
            // Always built for the machine running the build, never for
            // whatever -Dtarget the library is being built for.
            .target = b.graph.host,
            .optimize = .Debug,
        }),
    });

    const run_docs_server = b.addRunArtifact(docs_server);
    // The emitted directory rather than the installed one: an install path
    // cannot be asked for while the build is being configured.
    run_docs_server.addDirectoryArg(library.getEmittedDocs());
    run_docs_server.addArg(b.fmt("{d}", .{docs_port}));
    // The server runs until interrupted, so its output has to reach the
    // terminal rather than being captured by the build runner.
    run_docs_server.stdio = .inherit;

    const docs_serve_step = b.step("docs-serve", "Serve the API documentation over HTTP");
    docs_serve_step.dependOn(&run_docs_server.step);

    // The server has tests of its own; without this they would never run.
    test_step.dependOn(&b.addRunArtifact(
        b.addTest(.{ .root_module = docs_server.root_module }),
    ).step);
    check_step.dependOn(&docs_server.step);
}

/// The manifest's version as a `std.SemanticVersion`, for the shared library's
/// soname.
///
/// A version that does not parse is a mistake in `build.zig.zon` rather than
/// something to work around, so this stops the build rather than guessing.
fn parseVersion(text: []const u8) std.SemanticVersion {
    return std.SemanticVersion.parse(text) catch |err| std.debug.panic(
        "build.zig.zon has version \"{s}\", which is not a semantic version: {t}",
        .{ text, err },
    );
}

/// The pkg-config file, so that `pkg-config --cflags --libs fluent` answers --
/// all of it but the first line, `prefix=`, which `tools/pkg_config.zig` writes
/// once the prefix is known.
///
/// Only `prefix` is a literal path; `libdir` and `includedir` are written in
/// terms of it, which is the convention every consumer of a `.pc` file expects
/// -- it is what lets `pkg-config --define-variable=prefix=...` relocate the
/// whole thing, and what lets a packaging tool rewrite one line rather than
/// three. Nix already relies on that: it moves the header into a separate
/// output and rewrites `includedir` to match.
fn pkgConfigBody(b: *std.Build, target: std.Build.ResolvedTarget) []const u8 {
    return b.fmt(
        \\exec_prefix=${{prefix}}
        \\libdir=${{prefix}}/lib
        \\includedir=${{prefix}}/include
        \\
        \\Name: fluent
        \\Description: An implementation of Project Fluent, for C
        \\URL: https://git.jcollie.dev/jeff/zig-fluent
        \\Version: {s}
        \\Libs: -L${{libdir}} -lfluent
        \\Libs.private:{s}
        \\Cflags: -I${{includedir}}
        \\
    , .{ manifest.version, privateLibs(target) });
}

/// What a **static** link additionally needs, for `Libs.private`.
///
/// A shared library carries its own dependencies and a static one cannot: an
/// archive records that it calls `CFPreferencesCopyAppValue` and nothing about
/// where that lives, so the framework has to be named again at the final link
/// or `ld` reports every symbol of it as missing. `pkg-config --libs --static`
/// is how a consumer finds that out without being told.
fn privateLibs(target: std.Build.ResolvedTarget) []const u8 {
    return switch (target.result.os.tag) {
        // Where `src/darwin.zig` reads the user's language from.
        .macos, .ios, .tvos, .watchos, .visionos => " -framework CoreFoundation",
        // Zig's standard library wants both underneath. Windows needs nothing
        // named: the two calls `src/windows.zig` makes are in kernel32, which
        // every Windows link already has.
        .windows => "",
        else => " -lm -lpthread",
    };
}

/// One run of the command-line tool and what it must print.
const CliCase = struct {
    name: []const u8,
    args: []const []const u8,
    stdin: ?[]const u8 = null,
    exit: u8,
    stdout: []const u8,
    stderr: []const u8 = "",
};

/// Every case in `tests/cli/cases.zon`, run from inside `tests/cli` so that
/// the paths it prints are the short ones written there.
fn addCliCases(b: *std.Build, cli: *std.Build.Step.Compile, test_step: *std.Build.Step) void {
    const cases: []const CliCase = @import("tests/cli/cases.zon");
    for (cases) |case| {
        const run = b.addRunArtifact(cli);
        run.setName(b.fmt("fluent {s}", .{case.name}));
        run.setCwd(b.path("tests/cli"));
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
