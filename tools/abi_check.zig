// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Hold the C library's ABI against the goldens committed in `abi/`, or
//! rewrite them.
//!
//! ```console
//! $ zig build test-abi      # fails on anything that is not an addition
//! $ zig build update-abi    # after a change made on purpose
//! ```
//!
//! Two things are compared:
//!
//!  - **The exported symbols** of the shared library, with their version
//!    nodes, against `abi/symbols.txt`. Read out of the ELF file, so only
//!    on a build for an ELF target; the list is the same on every platform,
//!    since every one exports the same `fluent_*` functions.
//!  - **The layout of every type** in `fluent.h`, for each target in
//!    `build.zig`'s list, against `abi/<target>.json`. Each comes from an
//!    object compiled for that target (`tools/abi_manifest.zig`), so a
//!    layout for macOS is checked on Linux without running anything.
//!
//! What passes is what a program compiled against the golden header still
//! works with: a new function, a new type, a new enum constant, a new member
//! at the end of a sized struct. Everything else -- a removed or renamed
//! function, a moved member, a renumbered constant, a symbol under a
//! different version node -- is one line each, and a failure.
//!
//! usage: abi_check check|update <abi-dir> <libfluent.so|-> <target>=<object>...

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const begin = "<<fluent-abi-manifest>>\n";
const end = "<<end-fluent-abi-manifest>>";

pub fn main(init: std.process.Init) !u8 {
    const arena = init.arena.allocator();
    const io = init.io;
    const args = try init.minimal.args.toSlice(arena);

    var stderr_buffer: [4096]u8 = undefined;
    var stderr_writer = Io.File.stderr().writer(io, &stderr_buffer);
    const stderr = &stderr_writer.interface;
    defer stderr.flush() catch {};

    if (args.len < 4) {
        try stderr.writeAll("usage: abi_check check|update <abi-dir> <libfluent.so|-> <target>=<object>...\n");
        return 2;
    }
    const update = std.mem.eql(u8, args[1], "update");
    var abi_dir = try Io.Dir.cwd().openDir(io, args[2], .{});
    defer abi_dir.close(io);

    var problems: usize = 0;

    if (!std.mem.eql(u8, args[3], "-")) {
        const library = try Io.Dir.cwd().readFileAlloc(io, args[3], arena, .limited(512 << 20));
        const now = try exportedSymbols(arena, library);
        if (update) {
            try abi_dir.writeFile(io, .{ .sub_path = "symbols.txt", .data = now });
        } else {
            const golden = try abi_dir.readFileAlloc(io, "symbols.txt", arena, .limited(1 << 20));
            problems += try compareSymbols(stderr, golden, now);
        }
    }

    for (args[4..]) |pair| {
        const eq = std.mem.findScalar(u8, pair, '=') orelse return error.BadArgument;
        const target = pair[0..eq];
        const object = try Io.Dir.cwd().readFileAlloc(io, pair[eq + 1 ..], arena, .limited(64 << 20));
        const now = manifestIn(object) orelse {
            try stderr.print("{s}: no manifest in {s}\n", .{ target, pair[eq + 1 ..] });
            problems += 1;
            continue;
        };
        const golden_name = try std.fmt.allocPrint(arena, "{s}.json", .{target});
        if (update) {
            try abi_dir.writeFile(io, .{ .sub_path = golden_name, .data = now });
        } else {
            const golden = abi_dir.readFileAlloc(io, golden_name, arena, .limited(1 << 20)) catch |err| {
                try stderr.print("{s}: no golden ({t}); run `zig build update-abi`\n", .{ golden_name, err });
                problems += 1;
                continue;
            };
            problems += try compareManifests(arena, stderr, target, golden, now);
        }
    }

    if (problems != 0) {
        try stderr.print(
            \\
            \\{d} incompatible change{s}. If {s} meant, run `zig build update-abi`
            \\and commit abi/ with the change, and see CONTRIBUTING.md on versions.
            \\
        , .{ problems, if (problems == 1) "" else "s", if (problems == 1) "it was" else "they were" });
        return 1;
    }
    return 0;
}

/// The JSON between the markers `tools/abi_manifest.zig` puts around it.
fn manifestIn(object: []const u8) ?[]const u8 {
    const start = std.mem.find(u8, object, begin) orelse return null;
    const stop = std.mem.findPos(u8, object, start, end) orelse return null;
    return object[start + begin.len .. stop];
}

// -- symbols ------------------------------------------------------------------

/// `name@NODE`, one per line, sorted: every defined dynamic `fluent_*`
/// symbol in a 64-bit little-endian ELF shared library, with the version
/// node it is exported under.
fn exportedSymbols(arena: Allocator, file: []const u8) ![]const u8 {
    const elf = std.elf;
    if (file.len < @sizeOf(elf.Elf64_Ehdr) or !std.mem.eql(u8, file[0..4], elf.MAGIC)) return error.NotElf;
    const header: *align(1) const elf.Elf64_Ehdr = @ptrCast(file.ptr);
    const sections: []align(1) const elf.Elf64_Shdr = @as([*]align(1) const elf.Elf64_Shdr, @ptrCast(file.ptr + header.e_shoff))[0..header.e_shnum];

    var dynsym: ?elf.Elf64_Shdr = null;
    var versym: ?elf.Elf64_Shdr = null;
    var verdef: ?elf.Elf64_Shdr = null;
    for (sections) |section| switch (section.sh_type) {
        elf.SHT_DYNSYM => dynsym = section,
        elf.SHT_GNU_VERSYM => versym = section,
        elf.SHT_GNU_VERDEF => verdef = section,
        else => {},
    };
    const symbols_section = dynsym orelse return error.NoDynamicSymbols;
    const strings = sections[symbols_section.sh_link];
    const strtab = file[strings.sh_offset..][0..strings.sh_size];

    // Version index to node name, from the version definitions.
    var nodes: std.AutoHashMapUnmanaged(u16, []const u8) = .empty;
    if (verdef) |section| {
        var offset: usize = section.sh_offset;
        var remaining = section.sh_info;
        while (remaining > 0) : (remaining -= 1) {
            const def: *align(1) const elf.Verdef = @ptrCast(file.ptr + offset);
            const aux: *align(1) const elf.Verdaux = @ptrCast(file.ptr + offset + def.aux);
            try nodes.put(arena, @backingInt(def.ndx), cString(strtab, aux.name));
            if (def.next == 0) break;
            offset += def.next;
        }
    }

    const count = symbols_section.sh_size / @sizeOf(elf.Elf64_Sym);
    const symbols: []align(1) const elf.Elf64_Sym = @as([*]align(1) const elf.Elf64_Sym, @ptrCast(file.ptr + symbols_section.sh_offset))[0..count];
    const versions: ?[]align(1) const u16 = if (versym) |section|
        @as([*]align(1) const u16, @ptrCast(file.ptr + section.sh_offset))[0..count]
    else
        null;

    var lines: std.ArrayList([]const u8) = .empty;
    for (symbols, 0..) |symbol, i| {
        if (symbol.st_shndx == elf.SHN_UNDEF) continue;
        const name = cString(strtab, symbol.st_name);
        if (!std.mem.startsWith(u8, name, "fluent_")) continue;
        const node = if (versions) |v| nodes.get(v[i] & 0x7fff) orelse "" else "";
        try lines.append(arena, try std.fmt.allocPrint(arena, "{s}@{s}\n", .{ name, node }));
    }
    std.mem.sort([]const u8, lines.items, {}, struct {
        fn lessThan(_: void, a: []const u8, b: []const u8) bool {
            return std.mem.order(u8, a, b) == .lt;
        }
    }.lessThan);
    return std.mem.concat(arena, u8, lines.items);
}

fn cString(table: []const u8, offset: usize) []const u8 {
    return std.mem.sliceTo(table[offset..], 0);
}

/// Every golden symbol must still be there under the same node; new ones
/// are additions and pass.
fn compareSymbols(out: *Io.Writer, golden: []const u8, now: []const u8) !usize {
    var problems: usize = 0;
    var it = std.mem.tokenizeScalar(u8, golden, '\n');
    while (it.next()) |line| {
        if (contains(now, line)) continue;
        const at = std.mem.findScalar(u8, line, '@') orelse line.len;
        const name = line[0..at];
        var now_it = std.mem.tokenizeScalar(u8, now, '\n');
        const moved = while (now_it.next()) |other| {
            if (std.mem.startsWith(u8, other, name) and other.len > name.len and other[name.len] == '@') break other;
        } else null;
        if (moved) |other| {
            try out.print("symbols: {s} is now {s}\n", .{ line, other });
        } else {
            try out.print("symbols: {s} is gone\n", .{line});
        }
        problems += 1;
    }
    return problems;
}

fn contains(list: []const u8, line: []const u8) bool {
    var it = std.mem.tokenizeScalar(u8, list, '\n');
    while (it.next()) |other| if (std.mem.eql(u8, other, line)) return true;
    return false;
}

// -- type layouts -------------------------------------------------------------

/// Every golden type must still be there and laid out compatibly. A sized
/// struct may grow at its end; nothing else may change size, move a member
/// or renumber a constant.
fn compareManifests(arena: Allocator, out: *Io.Writer, target: []const u8, golden_text: []const u8, now_text: []const u8) !usize {
    const golden = (try std.json.parseFromSlice(std.json.Value, arena, golden_text, .{})).value.object;
    const now = (try std.json.parseFromSlice(std.json.Value, arena, now_text, .{})).value.object;
    var problems: usize = 0;

    for ([_][]const u8{ "pointer_size", "endian" }) |key| {
        if (!jsonEqual(golden.get(key).?, now.get(key).?)) {
            try out.print("{s}: {s} differs from the golden; is this the same target?\n", .{ target, key });
            problems += 1;
        }
    }

    const golden_types = golden.get("types").?.object;
    const now_types = now.get("types").?.object;
    var it = golden_types.iterator();
    while (it.next()) |entry| {
        const name = entry.key_ptr.*;
        const was = entry.value_ptr.*.object;
        const is = (now_types.get(name) orelse {
            try out.print("{s}: {s} is gone\n", .{ target, name });
            problems += 1;
            continue;
        }).object;

        const kind = was.get("kind").?.string;
        if (!std.mem.eql(u8, kind, is.get("kind").?.string)) {
            try out.print("{s}: {s} was {s}, is now {s}\n", .{ target, name, kind, is.get("kind").?.string });
            problems += 1;
            continue;
        }

        if (std.mem.eql(u8, kind, "enum")) {
            problems += try compareNumber(out, target, name, "size", was, is);
            var values = was.get("values").?.object.iterator();
            const now_values = is.get("values").?.object;
            while (values.next()) |value| {
                const constant = value.key_ptr.*;
                const then = value.value_ptr.*.integer;
                const current = now_values.get(constant) orelse {
                    try out.print("{s}: {s} is gone\n", .{ target, constant });
                    problems += 1;
                    continue;
                };
                if (current.integer != then) {
                    try out.print("{s}: {s}: golden {d}, now {d}\n", .{ target, constant, then, current.integer });
                    problems += 1;
                }
            }
        } else if (std.mem.eql(u8, kind, "struct")) {
            const sized = was.get("sized").?.bool;
            if (sized) {
                if (is.get("size").?.integer < was.get("size").?.integer) {
                    try out.print("{s}: {s} shrank from {d} to {d}\n", .{ target, name, was.get("size").?.integer, is.get("size").?.integer });
                    problems += 1;
                }
                if (!is.get("sized").?.bool) {
                    try out.print("{s}: {s} is no longer sized\n", .{ target, name });
                    problems += 1;
                }
            } else {
                problems += try compareNumber(out, target, name, "size", was, is);
            }
            problems += try compareNumber(out, target, name, "align", was, is);

            // The golden members, in order, must be the first members now.
            const was_fields = was.get("fields").?.array.items;
            const is_fields = is.get("fields").?.array.items;
            for (was_fields, 0..) |field, i| {
                const field_name = field.object.get("name").?.string;
                if (i >= is_fields.len or !std.mem.eql(u8, field_name, is_fields[i].object.get("name").?.string)) {
                    try out.print("{s}: {s}.{s} is no longer member {d}\n", .{ target, name, field_name, i });
                    problems += 1;
                    continue;
                }
                for ([_][]const u8{ "offset", "size" }) |key| {
                    const then = field.object.get(key).?.integer;
                    const current = is_fields[i].object.get(key).?.integer;
                    if (then != current) {
                        try out.print("{s}: {s}.{s} {s}: golden {d}, now {d}\n", .{ target, name, field_name, key, then, current });
                        problems += 1;
                    }
                }
            }
            if (!sized and is_fields.len != was_fields.len) {
                try out.print("{s}: {s} gained members, and is not sized\n", .{ target, name });
                problems += 1;
            }
        }
    }
    return problems;
}

fn compareNumber(out: *Io.Writer, target: []const u8, name: []const u8, key: []const u8, was: std.json.ObjectMap, is: std.json.ObjectMap) !usize {
    const then = was.get(key).?.integer;
    const current = is.get(key).?.integer;
    if (then == current) return 0;
    try out.print("{s}: {s} {s}: golden {d}, now {d}\n", .{ target, name, key, then, current });
    return 1;
}

fn jsonEqual(a: std.json.Value, b: std.json.Value) bool {
    return switch (a) {
        .integer => |x| b == .integer and b.integer == x,
        .string => |x| b == .string and std.mem.eql(u8, x, b.string),
        else => false,
    };
}
