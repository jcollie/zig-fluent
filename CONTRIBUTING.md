<!--
SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
SPDX-License-Identifier: MIT
-->

# Contributing to zig-fluent

Issues and pull requests go to the Tangled mirror,
<https://tangled.org/jcollie.dev/zig-fluent>.

## Setting up

Everything is done inside the Nix devshell, which provides Zig 0.17, `reuse`,
`zon2nix` and the rest of the tools CI uses:

```console
$ nix develop
```

## Before sending a change

CI runs these, and a change should pass all of them:

```console
$ reuse lint
$ zig fmt --check --exclude zig-pkg --exclude cldr/zig-pkg --exclude conformance/zig-pkg --exclude cli/zig-pkg .
$ zig build test --summary all
$ zig build conformance
$ zig build cli
$ zig build check
$ zig build test-abi
```

`zig build conformance` fetches three external corpora the first time it runs.
`zig build check` compiles what no test runs: the fuzz driver, the examples and
the C library. `zig build cli` builds and tests the command-line tool, in
`cli/`.

## How the project is laid out

| path | what it is |
|---|---|
| `src/syntax/` | the parser, serializer and JSON writer, a close port of `fluent-syntax` |
| `src/` | the bundle, resolver, builtins, plural rules and locale handling |
| `src/c.zig`, `src/c_types.zig`, `include/fluent.h` | the C API: its functions, its types, and the hand-written header |
| `docs/` | longer documents for contributors, such as the playbook for the 1.0 ABI |
| `abi/` | the C ABI goldens `zig build test-abi` checks against; rewritten only by `zig build update-abi` |
| `cli/` | the `fluent` command-line tool, a project of its own so that zig-bidi stays out of the library's manifest |
| `src/cldr/` | tables generated from CLDR by `zig build gen-cldr`; never edit by hand |
| `tests/` | tests from outside the library, and the fuzz targets |
| `conformance/`, `cldr/` | projects of their own, with their own manifests, for the heavy dependencies |
| `examples/` | the example programs and the translations they share |

`GLOSSARY.md` defines the words the project uses: *reference*, *translation*,
*missing*, *obsolete* and so on. Use them in code, comments and diagnostics
rather than synonyms.

## Conventions

- **The library's manifest declares only what the library needs.** A
  dependency there, even a lazy one, is written by zon2nix into the Nix
  expression of every package downstream. Something only the tool, the
  conformance suites or the CLDR generator needs goes in `cli/`,
  `conformance/` or `cldr/`'s manifest instead.
- **Licensing.** Everything is MIT and follows [REUSE](https://reuse.software/).
  A new source file starts with the two SPDX lines the others have. A file that
  cannot hold a header gets an annotation in `REUSE.toml` instead.
- **Doc comments carry the explanation.** The API documentation is generated
  from them, so say *why* there, not only what.
- **Agree with the reference implementations.** The parser follows
  `fluent-syntax`, and the formatting follows ICU and V8. Where this library
  departs from them on purpose, the code says so and a test pins it.
- **Parse errors keep Fluent's codes.** `E0001`–`E0029` and their wording match
  `fluent-syntax`, because other tools key off them.
- **No bindings packages.** Win32 and CoreFoundation functions are declared by
  hand in `src/windows.zig` and `src/darwin.zig`, so that nothing using this
  library inherits a bindings package. Copy a Win32 declaration from
  [zigwin32](https://github.com/marlersoft/zigwin32)'s generated source rather
  than retyping it, and note the commit. A mistake is memory corruption on
  Windows, and only the Windows CI job on the GitHub mirror will catch it.
- **Nothing a translation does is an error.** Only running out of memory makes a
  library call fail. Problems in a translation are reported through
  `fluent.Errors` and rendered as fallbacks.

## Changing the C API

The C library's ABI is promised by version number, so a change to `fluent.h`
is a change to what a release promises.

**The policy.** Semantic versioning. Until 1.0, a minor release may break the
ABI and a patch release may not. The SONAME is `libfluent.so.0` for all of 0.x,
because Zig's build system names it after the major version alone, so `build.zig`
generates a linker version script that exports every `fluent_*` function under
one node for the minor release, `FLUENT_0.3`, inheriting nothing. A program
linked against one 0.x release is refused by the next one at load time, rather
than run against an ABI that may have changed. From 1.0, only a major release
breaks the ABI, the SONAME is `libfluent.so.1`, and the version script becomes a
hand-written `src/fluent.map` whose nodes are kept and inherited: `FLUENT_1.1`
lists only the functions 1.1 added and inherits `FLUENT_1.0`. `build.zig` panics
at 1.0 until that file exists. [`docs/abi-1.0.md`](docs/abi-1.0.md) is the
playbook for that release, step by step.

**What is compatible.** A new function. A new type. A new enum constant with a
new name and a new number. A new member at the end of a *sized* struct, one
whose first member is `size_t size`. Nothing else is: not a removed or renamed
function, a changed parameter, a renumbered constant, or a member added to,
moved within or removed from any other struct.

**The rules that keep it so.**

- Every enum is typed `FLUENT_ENUM_TYPED` and ends in a `_MAX_VALUE` sentinel at
  `FLUENT_ENUM_MAX_VALUE`, which keeps it the size of an `int` on every
  compiler. Its Zig side is `enum(c_int)` and non-exhaustive, because C may pass
  any `int`.
- A struct that might grow is sized, and is filled in by an `_init` function
  that takes `sizeof` the caller's struct. A member added to one goes at the
  end, and **its zero must mean its default**: an older caller's struct either
  lacks the member or has zeroed padding where it now sits. `readSized` in
  `src/c.zig` refuses a struct whose `size` is too small to be genuine, or that
  sets a member this library does not know, rather than silently ignore what
  was asked for.
- Every type in the header is registered in `type_decls` in `src/c_types.zig`.
  The header parity tests in `src/c.zig` fail on one that is not.

**What checks it.**

- `zig build test` holds the header, through `translate-c`, against the Zig
  side: sizes, alignments, member offsets, enum values and function signatures,
  in both directions.
- `zig build test-abi` holds the build against the goldens in `abi/`: the
  layout of every type on five targets, compiled for each without being run,
  and the exported symbols with their version nodes, read from the shared
  library on an ELF build. It accepts additions and fails on anything else, one
  line per problem.

**When the ABI changes on purpose**, run `zig build update-abi` and commit `abi/`
in the same change, so that the break shows in the diff. A version bump to a new
minor release changes every node in `abi/symbols.txt`, and needs the same.

## Tests

- **Unit tests** sit next to the code they test, as `test` blocks.
- **The command-line tool** is tested end to end by `cli/tests/cases.zon`. Each
  case gives the arguments, standard input, exit status, and the exact stdout
  and stderr, and runs from inside `cli/tests/`. When output changes on purpose,
  run the command there, read what it prints, and paste it in. Don't paste
  output you haven't read.
- **Conformance.** `zig build conformance` checks against Fluent's reference
  fixtures, the fluent.js structure fixtures (spans and error codes included)
  and the fluent-rs bundle fixtures.
- **Fuzzing.** See the README's fuzzing section. A failing input found by
  either fuzzer belongs in the corpus in `tests/fuzz.zig`, as a test.

## Dependencies

Zig dependencies are fetched by the Zig build system and listed in
`build.zig.zon`. After changing them, regenerate the file Nix builds from, and
commit it:

```console
$ zon2nix --17 --nix=build.zig.zon.nix build.zig.zon
```
