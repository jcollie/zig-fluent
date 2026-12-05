// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! The layout of every type in `fluent.h`, for one target, as bytes in an
//! object file.
//!
//! `zig build test-abi` compiles this for each target in its list and
//! `tools/abi_check.zig` reads the result. Nothing here is ever run, which
//! is the point: a layout for macOS or 32-bit x86 is found by compiling for
//! it, not by having one to hand. The JSON is written at compile time by
//! `c_types.writeManifest` and exported between two markers, which the
//! checker finds by searching the object's bytes, so it never has to
//! understand ELF, Mach-O or COFF to read it.

const std = @import("std");
const types = @import("c_types");

const begin = "<<fluent-abi-manifest>>\n";
const end = "<<end-fluent-abi-manifest>>";

const manifest = blk: {
    @setEvalBranchQuota(1_000_000);
    var buffer: [32 * 1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buffer);
    types.writeManifest(&w) catch unreachable;
    const text = begin ++ w.buffered() ++ end;
    break :blk text[0..text.len].*;
};

export const fluent_abi_manifest: [manifest.len]u8 = manifest;
