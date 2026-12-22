// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! `fluent`: check, compare, tabulate and format Fluent translation files.
//!
//! Exit status: 0 when nothing is wrong, 1 when something is (an error, or a
//! warning under `--strict`; a file `fmt --check` would change), and 2 when
//! the tool could not do what it was asked -- a bad option, a file that could
//! not be read.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const fluent = @import("fluent");

const load = @import("load.zig");
const check = @import("check.zig");
const compare = @import("compare.zig");
const fmt = @import("fmt.zig");
const report_mod = @import("report.zig");
const Report = report_mod.Report;
const Code = report_mod.Code;

const usage =
    \\Usage: fluent <command> [options] <path>...
    \\
    \\Commands:
    \\  check <path>...                      Check files as one bundle: what would
    \\                                       go wrong loading them into a program
    \\  compare --reference <ref> <path>...  Check a translation against the
    \\                                       reference it was made from
    \\  stats --reference <ref> <path>...    Tabulate how complete each translation is
    \\  fmt [--check] <path>... | -          Rewrite files in canonical layout
    \\
    \\A <path> may be a file or a directory, which is searched for .ftl files.
    \\
    \\Options:
    \\  --format=gcc|json   How to write diagnostics (default: gcc)
    \\  --strict            Fail on warnings as well as errors
    \\  --pedantic          Also warn about plural categories with no variant
    \\  --ignore <code>     Do not report <code>, e.g. unused-term or E0003;
    \\                      may be repeated
    \\  --function <name>   A function the application adds to its bundles;
    \\                      may be repeated
    \\  --locale <tag>      The translation's language, for the plural checks
    \\                      (default: guessed from the path)
    \\  --reference <path>  The reference, for compare and stats
    \\  --check             With fmt: list files that would change, change none
    \\  -h, --help          Show this help
    \\
;

const Command = enum { check, compare, stats, fmt };

const Format = enum { gcc, json };

const Options = struct {
    command: Command,
    format: Format = .gcc,
    strict: bool = false,
    pedantic: bool = false,
    check: bool = false,
    locale: ?fluent.Locale = null,
    reference: ?[]const u8 = null,
    functions: std.ArrayList([]const u8) = .empty,
    ignored: std.ArrayList(Code) = .empty,
    paths: std.ArrayList([]const u8) = .empty,
};

/// What the tool could not do, already explained on stderr.
const Failure = error{Reported};

pub fn main(init: std.process.Init) !u8 {
    const io = init.io;
    const gpa = init.gpa;
    const arena = init.arena.allocator();

    var stdout_buffer: [4096]u8 = undefined;
    var stdout_writer = Io.File.stdout().writer(io, &stdout_buffer);
    const stdout = &stdout_writer.interface;
    var stderr_buffer: [1024]u8 = undefined;
    var stderr_writer = Io.File.stderr().writer(io, &stderr_buffer);
    const stderr = &stderr_writer.interface;

    const args = try init.minimal.args.toSlice(arena);
    const status = execute(gpa, arena, io, args[1..], stdout, stderr) catch |err| switch (err) {
        error.Reported => 2,
        else => |e| return e,
    };
    try stdout.flush();
    try stderr.flush();
    return status;
}

/// Run the command `args` describe and return the exit status.
pub fn execute(
    gpa: Allocator,
    arena: Allocator,
    io: Io,
    args: []const []const u8,
    stdout: *Io.Writer,
    stderr: *Io.Writer,
) !u8 {
    var options = parseArgs(arena, args, stdout, stderr) catch |err| switch (err) {
        error.Help => return 0,
        else => |e| return e,
    };

    var report: Report = .{
        .arena = arena,
        .ignored = options.ignored,
        .pedantic = options.pedantic,
        .strict = options.strict,
    };

    // The diagnostics point into the files' text, so the files are kept
    // until the report has been written.
    var sets: std.ArrayList(load.Set) = .empty;
    defer for (sets.items) |*set| set.deinit(gpa);

    switch (options.command) {
        .check => {
            const set = try load.load(arena, gpa, io, options.paths.items, stderr);
            try sets.append(arena, set);
            try checkSet(&report, gpa, set, options.locale, &options);
        },
        .compare => {
            const reference = try load.load(arena, gpa, io, &.{options.reference.?}, stderr);
            try sets.append(arena, reference);
            const translation = try load.load(arena, gpa, io, options.paths.items, stderr);
            try sets.append(arena, translation);

            // Both sides are checked first, so that a reference with a broken
            // entry in it shows up as that rather than as a list of messages
            // the translation is supposedly missing.
            try checkSet(&report, gpa, reference, null, &options);
            try checkSet(&report, gpa, translation, options.locale, &options);
            _ = try compare.run(&report, gpa, reference, translation);
        },
        .stats => return stats(gpa, arena, io, &options, stdout, stderr),
        .fmt => return format(gpa, arena, io, &options, &report, stdout, stderr),
    }

    report.sort();
    try writeReport(&report, options.format, stdout);
    return if (report.failed()) 1 else 0;
}

fn writeReport(report: *const Report, format_: Format, w: *Io.Writer) !void {
    switch (format_) {
        .gcc => try report.writeText(w),
        .json => try report.writeJson(w),
    }
}

/// Run `check` over one side, with its locale given or guessed.
fn checkSet(report: *Report, gpa: Allocator, set: load.Set, locale: ?fluent.Locale, options: *const Options) !void {
    const files = try set.files(report.arena);
    try check.run(report, gpa, files, .{
        .locale = locale orelse load.guessLocale(set.inputs[0]),
        .functions = options.functions.items,
        .name = set.inputs[0].path,
    });
}

fn stats(gpa: Allocator, arena: Allocator, io: Io, options: *const Options, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    var reference = try load.load(arena, gpa, io, &.{options.reference.?}, stderr);
    defer reference.deinit(gpa);

    const Row = struct {
        path: []const u8,
        locale: ?[]const u8,
        counts: compare.Counts,

        fn before(_: void, a: @This(), b: @This()) bool {
            const ac = a.counts.complete();
            const bc = b.counts.complete();
            if (ac != bc) return ac > bc;
            return std.mem.order(u8, a.path, b.path) == .lt;
        }
    };
    var rows: std.ArrayList(Row) = .empty;
    for (options.paths.items) |path| {
        var translation = try load.load(arena, gpa, io, &.{path}, stderr);
        defer translation.deinit(gpa);
        // The diagnostics are thrown away: this is a tally, and `compare` is
        // the command that says what is wrong.
        var quiet: Report = .{ .arena = arena };
        const counts = try compare.run(&quiet, gpa, reference, translation);
        const locale = load.guessLocale(translation.inputs[0]);
        try rows.append(arena, .{
            .path = path,
            .locale = if (locale) |l| try arena.dupe(u8, l.tag()) else null,
            .counts = counts,
        });
    }
    std.mem.sort(Row, rows.items, {}, Row.before);

    const total = if (rows.items.len > 0) rows.items[0].counts.total else 0;
    switch (options.format) {
        .gcc => {
            var width: usize = "translation".len;
            for (rows.items) |r| width = @max(width, r.path.len);
            try stdout.print("{s}", .{"translation"});
            try stdout.splatByteAll(' ', width - "translation".len);
            try stdout.writeAll("  translated  missing  obsolete  untranslated  complete\n");
            for (rows.items) |r| {
                try stdout.writeAll(r.path);
                try stdout.splatByteAll(' ', width - r.path.len);
                try stdout.print("  {d:>10}  {d:>7}  {d:>8}  {d:>12}  {d:>7.1}%\n", .{
                    r.counts.translated(),
                    r.counts.missing,
                    r.counts.obsolete,
                    r.counts.untranslated,
                    r.counts.complete(),
                });
            }
            try stdout.print("{d} messages in the reference\n", .{total});
        },
        .json => {
            var s: std.json.Stringify = .{ .writer = stdout, .options = .{ .whitespace = .indent_2 } };
            try s.beginObject();
            try s.objectField("reference");
            try report_mod.jsonString(&s, options.reference.?);
            try s.objectField("total");
            try s.write(total);
            try s.objectField("translations");
            try s.beginArray();
            for (rows.items) |r| {
                try s.beginObject();
                try s.objectField("path");
                try report_mod.jsonString(&s, r.path);
                try s.objectField("locale");
                try s.write(r.locale);
                try s.objectField("translated");
                try s.write(r.counts.translated());
                try s.objectField("missing");
                try s.write(r.counts.missing);
                try s.objectField("obsolete");
                try s.write(r.counts.obsolete);
                try s.objectField("untranslated");
                try s.write(r.counts.untranslated);
                try s.objectField("complete");
                // One decimal place, as the table shows it, rather than
                // whatever digits a division happened to produce.
                try s.write(@round(r.counts.complete() * 10) / 10);
                try s.endObject();
            }
            try s.endArray();
            try s.endObject();
            try stdout.writeByte('\n');
        },
    }
    return 0;
}

fn format(gpa: Allocator, arena: Allocator, io: Io, options: *const Options, report: *Report, stdout: *Io.Writer, stderr: *Io.Writer) !u8 {
    // Diagnostics go to stderr here, because stdout may be the formatted
    // text itself.
    if (options.paths.items.len == 1 and std.mem.eql(u8, options.paths.items[0], "-")) {
        var buffer: [4096]u8 = undefined;
        var stdin = Io.File.stdin().reader(io, &buffer);
        const source = stdin.interface.allocRemaining(gpa, .limited(64 << 20)) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try stderr.print("fluent: <stdin>: {t}\n", .{err});
                return 2;
            },
        };
        defer gpa.free(source);
        var resource = try fluent.syntax.parse(gpa, source);
        defer resource.deinit();
        if (resource.hasJunk()) {
            try report.addJunk("<stdin>", resource);
            try writeReport(report, options.format, stderr);
            return 1;
        }
        const formatted = try fmt.format(gpa, resource);
        defer gpa.free(formatted);
        try stdout.writeAll(formatted);
        return 0;
    }

    var set = try load.load(arena, gpa, io, options.paths.items, stderr);
    defer set.deinit(gpa);

    var failed = false;
    for (try set.files(arena)) |f| {
        const outcome = fmt.file(gpa, io, f, options.check, report) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                try stderr.print("fluent: {s}: {t}\n", .{ f.path, err });
                return 2;
            },
        };
        switch (outcome) {
            .unchanged => {},
            .changed => if (options.check) {
                try stdout.print("{s}\n", .{f.path});
                failed = true;
            },
            .junk => failed = true,
        }
    }
    report.sort();
    if (report.items.items.len > 0) try writeReport(report, options.format, stderr);
    return if (failed) 1 else 0;
}

// -- arguments ---------------------------------------------------------------

const ArgsError = Failure || Allocator.Error || Io.Writer.Error || error{Help};

fn parseArgs(arena: Allocator, args: []const []const u8, stdout: *Io.Writer, stderr: *Io.Writer) ArgsError!Options {
    if (args.len == 0) return usageError(stderr, "no command given", .{});
    if (isHelp(args[0])) {
        try stdout.writeAll(usage);
        return error.Help;
    }
    const command = std.meta.stringToEnum(Command, args[0]) orelse
        return usageError(stderr, "unknown command: {s}", .{args[0]});

    var options: Options = .{ .command = command };
    var i: usize = 1;
    var only_paths = false;
    while (i < args.len) : (i += 1) {
        const arg = args[i];
        if (only_paths or arg.len < 2 or arg[0] != '-') {
            try options.paths.append(arena, arg);
            continue;
        }
        if (std.mem.eql(u8, arg, "--")) {
            only_paths = true;
            continue;
        }
        if (isHelp(arg)) {
            try stdout.writeAll(usage);
            return error.Help;
        }

        // `--name=value` or `--name value`.
        const eq = std.mem.indexOfScalar(u8, arg, '=');
        const name = arg[0 .. eq orelse arg.len];
        const Value = struct {
            fn get(a: []const []const u8, index: *usize, inline_value: ?[]const u8, flag: []const u8, err: *Io.Writer) ArgsError![]const u8 {
                if (inline_value) |v| return v;
                index.* += 1;
                if (index.* >= a.len) return usageError(err, "{s} needs a value", .{flag});
                return a[index.*];
            }
        };
        const inline_value = if (eq) |e| arg[e + 1 ..] else null;

        if (std.mem.eql(u8, name, "--strict")) {
            options.strict = true;
        } else if (std.mem.eql(u8, name, "--pedantic")) {
            options.pedantic = true;
        } else if (std.mem.eql(u8, name, "--check")) {
            options.check = true;
        } else if (std.mem.eql(u8, name, "--format")) {
            const v = try Value.get(args, &i, inline_value, name, stderr);
            options.format = std.meta.stringToEnum(Format, v) orelse
                return usageError(stderr, "unknown format: {s} (gcc or json)", .{v});
        } else if (std.mem.eql(u8, name, "--ignore")) {
            const v = try Value.get(args, &i, inline_value, name, stderr);
            const code = Code.parse(v) orelse return usageError(stderr, "unknown code: {s}", .{v});
            try options.ignored.append(arena, code);
        } else if (std.mem.eql(u8, name, "--function")) {
            try options.functions.append(arena, try Value.get(args, &i, inline_value, name, stderr));
        } else if (std.mem.eql(u8, name, "--locale")) {
            const v = try Value.get(args, &i, inline_value, name, stderr);
            options.locale = fluent.Locale.parse(v) catch return usageError(stderr, "not a language tag: {s}", .{v});
        } else if (std.mem.eql(u8, name, "--reference")) {
            options.reference = try Value.get(args, &i, inline_value, name, stderr);
        } else {
            return usageError(stderr, "unknown option: {s}", .{arg});
        }
    }

    switch (command) {
        .compare, .stats => if (options.reference == null)
            return usageError(stderr, "{t} needs --reference", .{command}),
        .check, .fmt => if (options.reference != null)
            return usageError(stderr, "--reference is only for compare and stats", .{}),
    }
    if (options.check and command != .fmt) return usageError(stderr, "--check is only for fmt", .{});
    if (options.paths.items.len == 0) return usageError(stderr, "no files given", .{});
    for (options.paths.items) |p| {
        if (std.mem.eql(u8, p, "-") and (command != .fmt or options.paths.items.len != 1 or options.check))
            return usageError(stderr, "- (standard input) is only for fmt, on its own", .{});
    }
    return options;
}

fn isHelp(arg: []const u8) bool {
    return std.mem.eql(u8, arg, "-h") or std.mem.eql(u8, arg, "--help") or std.mem.eql(u8, arg, "help");
}

fn usageError(stderr: *Io.Writer, comptime message: []const u8, args: anytype) ArgsError {
    try stderr.print("fluent: " ++ message ++ "\n", args);
    try stderr.writeAll("Run `fluent --help` for usage.\n");
    return error.Reported;
}

test {
    _ = load;
    _ = check;
    _ = compare;
    _ = fmt;
    _ = report_mod;
    _ = @import("bundle.zig");
    _ = @import("direction.zig");
}
