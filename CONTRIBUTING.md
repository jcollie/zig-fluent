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
$ zig fmt --check --exclude zig-pkg --exclude cldr/zig-pkg --exclude conformance/zig-pkg .
$ zig build test --summary all
$ zig build conformance
$ zig build check
```

`zig build conformance` fetches three external corpora the first time it runs.
`zig build check` compiles what no test runs: the fuzz driver, the examples, the
C library and the command-line tool.

## How the project is laid out

| path | what it is |
|---|---|
| `src/syntax/` | the parser, serializer and JSON writer, a close port of `fluent-syntax` |
| `src/` | the bundle, resolver, builtins, plural rules and locale handling |
| `src/c.zig`, `include/fluent.h` | the C API, and its hand-written header |
| `src/cli/` | the `fluent` command-line tool |
| `src/cldr/` | tables generated from CLDR by `zig build gen-cldr`; never edit by hand |
| `tests/` | tests from outside the library, the fuzz targets, and the CLI fixtures |
| `conformance/`, `cldr/` | projects of their own, with their own manifests, for the heavy dependencies |
| `examples/` | the example programs and the translations they share |

`GLOSSARY.md` defines the words the project uses: *reference*, *translation*,
*missing*, *obsolete* and so on. Use them in code, comments and diagnostics
rather than synonyms.

## Conventions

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

## Tests

- **Unit tests** sit next to the code they test, as `test` blocks.
- **The command-line tool** is tested end to end by `tests/cli/cases.zon`. Each
  case gives the arguments, standard input, exit status, and the exact stdout
  and stderr, and runs from inside `tests/cli/`. When output changes on purpose,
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
