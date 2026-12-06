<!--
SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
SPDX-License-Identifier: MIT
-->

# Declaring the 1.0 ABI

The playbook for the release that makes the C ABI a promise. Until 1.0 any
minor release may break it; from 1.0, only a major release may, for as long as
1.x lasts. Everything here is done once, in order, and most of it can't be
undone after the tag is pushed. A mistake in `fluent.h` at 1.0 is either kept
until 2.0 or fixed by breaking every program built against it.

[Changing the C API](../CONTRIBUTING.md#changing-the-c-api) in
`CONTRIBUTING.md` is the policy this carries out. Read it first.

## 1. Freeze the header

Go through `include/fluent.h` declaration by declaration, as if it could never
change again, because it can't. For each one:

- **Would it be named this way today?** A rename after 1.0 means keeping the old
  name forever beside the new one.
- **Does every function that might grow an option take a sized struct?** A new
  parameter is a break, but a new member at the end of a sized struct isn't.
  If a function takes loose arguments that might one day want company, give it
  an options struct now.
- **Does zero mean the default in every member of every sized struct?** A
  member added in 1.1 is zero in a struct from a 1.0 caller, so a member added
  later can't have a non-zero default. That rule only binds members added from
  here on, but check the existing ones are documented as defaulting through
  `_init`, not through zero.
- **Is every enum typed with `FLUENT_ENUM_TYPED`, and does it end in its
  `_MAX_VALUE` sentinel?** The parity tests check that the sentinels exist.
  Read the values for gaps and leftovers they can't judge.
- **Is ownership stated for every pointer** that crosses the boundary: who
  frees it, with what, and how long a returned pointer stays valid?
- **Is thread safety stated** for every handle type?
- **Is there anything to remove?** Removing it now is free. After 1.0 it
  waits for 2.0.

Make the changes as ordinary commits on 0.x, each with its `update-abi`, before
going any further. The remaining steps assume the header is final.

**Decide whether the Zig API is frozen too.** The version in `build.zig.zon` is
also the Zig package's version, and Zig users read 1.0 as a promise as well.
Either hold the Zig API to semantic versioning from here too, or say plainly in
the README that the promise covers the C ABI only. Record the decision in
`CONTRIBUTING.md` either way.

## 2. Write the version script by hand

During 0.x, `build.zig` generates the linker version script from the version
number: every `fluent_*` function under one node, `FLUENT_0.N`, inheriting
nothing. From 1.0 the nodes accumulate, so the script has to be a file that
is kept, `src/fluent.map`:

```
FLUENT_1.0 {
    global:
        fluent_args_clear;
        fluent_args_free;
        /* ...every function in fluent.h, one per line, sorted... */
    local:
        *;
};
```

**List the functions; don't use `fluent_*`.** With a wildcard, a function added
in 1.1 would land in `FLUENT_1.0`. A program built against 1.1 would then load
against 1.0, find its `FLUENT_1.0` node, and fail only when it called the
missing function, which is exactly what the nodes are there to prevent. The
list is `abi/symbols.txt` with the `@FLUENT_0.N` suffixes stripped.

In `build.zig`, replace the generated script and the panic before it with
`c_shared.setVersionScript(b.path("src/fluent.map"))`. Keep the
`use_llvm`/`use_lld` lines: Zig's own ELF linker still ignores version
scripts. Rewrite the comment above it to describe 1.x rather than 0.x. Add
`src/fluent.map` to the layout table in `CONTRIBUTING.md`.

## 3. Test that the script matches the header

A hand-written script can drift in two ways that `test-abi` can't see:

- **A function in the header but not in the script** is made local. It's
  missing from the shared library, while the static library still has it. That
  makes it an addition `test-abi` never sees, rather than a removal it
  would flag.
- **A minor release that adds functions without adding a node.** They
  would go into an older node, with the consequence described in step 2.

Add a test that reads `src/fluent.map` and fails unless:

1. every function the header-parity test knows (the exports of `src/c.zig`) is
   listed under exactly one node, and nothing else is listed;
2. the nodes are `FLUENT_1.0`, `FLUENT_1.1`, … in order, each but the first
   inheriting the one before it (`} FLUENT_1.0;`);
3. the newest node is no newer than the version in `build.zig.zon`.

Sabotage each rule once and see the test fail before trusting it, as was done
for the parity tests and the goldens.

## 4. Bump the version

- `build.zig.zon` and `package.nix` go to `1.0.0`, and `build.zig.zon.nix` is
  regenerated if the dependencies changed.
- `zig build update-abi`, then check the diff on `abi/symbols.txt`. Every line
  should change from `@FLUENT_0.N` to `@FLUENT_1.0`, and nothing else should
  change. The `abi/*.json` layout goldens shouldn't change at all. If they do,
  step 1 isn't finished.
- `zig build test test-abi`, and the full check from `CONTRIBUTING.md`.

## 5. Check the library on each platform

- **Linux.** The SONAME follows the major version on its own, since the build
  system names it after `.version`. Check that `readelf -d` on the installed
  library shows `libfluent.so.1`. Check that `readelf --dyn-syms` shows every
  function at `@@FLUENT_1.0`, and nothing else global apart from the version
  definition itself.
- **macOS.** Read `otool -L` and `otool -l` (`LC_ID_DYLIB`) on the macOS CI
  runner. Check that the install name carries the major version, and that
  `compatibility_version` is `1.0.0`. The aarch64-macos library can't be
  cross-built from Linux, because `src/darwin.zig` needs the SDK. Find out what
  Zig writes rather than assuming. A loader on macOS refuses a library whose
  `compatibility_version` is older than the one a program was linked against,
  so that's the macOS form of the protection the version nodes give on ELF.
- **Windows.** The DLL is `fluent.dll`, with no version in its name and no
  symbol versions. Nothing at load time tells 1.x from 2.0. Accept that and
  say so in the README, or decide now that 2.0 will ship as `fluent-2.dll`.

## 6. Rewrite the documentation for 1.x

Describe the present, not the transition. A reader arriving after 1.0 doesn't
need to hear what 0.x did.

- **README, "Versions and the ABI".** Minor releases only add to the ABI. The
  SONAME is `libfluent.so.1`. Each function carries the node of the release that
  added it, such as `fluent_negotiate@FLUENT_1.0`, so a program built against
  1.2 is refused by 1.1 rather than failing at its first call. Add what step 5
  found for macOS and Windows, and the Zig API decision from step 1.
- **CONTRIBUTING.md, "Changing the C API".** Replace the 0.x policy. A new
  function goes into a new node for the next minor release, in `src/fluent.map`,
  and never into an old one. `update-abi` from now on should only ever add lines
  to `abi/symbols.txt`. A diff that changes or removes one is a break, and a
  break waits for 2.0. Remove the sentence saying that a minor bump changes
  every node.
- **Doc comments** in `build.zig` and `tools/abi_check.zig` that describe 0.x.
- Remove the link to this file from `CONTRIBUTING.md`, and say there that the
  playbook was carried out at 1.0. Keep the file as the record of how.

## 7. Release

- One commit, or a short series, ending in "Version 1.0.0".
- Let CI pass on every OS on GitHub and on Forgejo, including the Swift tests,
  before tagging.
- Tag `v1.0.0` and push the branch and the tag to `origin`, `github`, `tangled`
  and `rad`.

## After 1.0

**A minor release that adds functions** adds a node to `src/fluent.map`:

```
FLUENT_1.1 {
    global:
        fluent_new_thing;
} FLUENT_1.0;
```

Then `update-abi` adds lines and changes none.

**A minor release that adds nothing to the ABI** adds no node.

**A patch release** never touches `fluent.map` or `abi/`.

**2.0** starts the map again with a single `FLUENT_2.0` node. The SONAME follows
on its own. `update-abi` rewrites every golden, and that diff is the record of
what broke.

Worth adding once 1.0 is out: `abidiff` from libabigail in CI, comparing the
build against the last release's library. It covers the one thing nothing here
does. `test-abi` compares symbols by name, and the parity tests compare the
header against `src/c.zig`. So a parameter type changed in both places at once
passes everything, and `abidiff` reads the signatures out of the DWARF and
would see it.
