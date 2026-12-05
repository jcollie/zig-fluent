// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Reading the files named on the command line.
//!
//! A path may be a file or a directory. A directory is walked to the bottom
//! for every `.ftl` file in it, in sorted order so that the output does not
//! depend on the order the file system happens to list things in.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const fluent = @import("fluent");
const syntax = fluent.syntax;

/// The most a single `.ftl` file may be. Far past anything a translator
/// writes, and short of what would make reading one a problem.
const max_file_size = 64 << 20;

/// One parsed `.ftl` file.
pub const File = struct {
    /// The path as it is printed: what was named, joined with the path inside
    /// it for a file found by walking a directory.
    path: []const u8,
    /// The path inside the directory it was found in, or the base name of a
    /// file named on its own. Two sides of a comparison are paired by this.
    relative: []const u8,
    resource: syntax.Resource,
};

/// Every file one path on the command line stood for.
pub const Input = struct {
    /// What was named.
    path: []const u8,
    /// Whether it was a directory.
    directory: bool,
    files: []File,
};

/// The files of one or more inputs, which a check treats as one bundle.
pub const Set = struct {
    inputs: []Input,

    pub fn deinit(self: *Set, gpa: Allocator) void {
        for (self.inputs) |input| {
            for (input.files) |*file| file.resource.deinit();
        }
        self.* = undefined;
        _ = gpa;
    }

    /// Every file, in the order they were named and found.
    pub fn files(self: Set, gpa: Allocator) Allocator.Error![]const *const File {
        var list: std.ArrayList(*const File) = .empty;
        for (self.inputs) |input| {
            for (input.files) |*file| try list.append(gpa, file);
        }
        return list.toOwnedSlice(gpa);
    }
};

pub const Error = error{
    /// The problem has already been printed.
    Reported,
} || Allocator.Error;

/// Read and parse every file `paths` names. Strings live in `arena`; the
/// resources own their own memory and are freed by `Set.deinit`.
pub fn load(
    arena: Allocator,
    gpa: Allocator,
    io: Io,
    paths: []const []const u8,
    stderr: *Io.Writer,
) Error!Set {
    var inputs: std.ArrayList(Input) = .empty;
    for (paths) |path| try inputs.append(arena, try loadOne(arena, gpa, io, path, stderr));
    return .{ .inputs = inputs.items };
}

fn loadOne(arena: Allocator, gpa: Allocator, io: Io, path: []const u8, stderr: *Io.Writer) Error!Input {
    const cwd = Io.Dir.cwd();
    const stat = cwd.statFile(io, path, .{}) catch |err| return fail(stderr, path, err);

    if (stat.kind != .directory) {
        const files = try arena.alloc(File, 1);
        files[0] = .{
            .path = path,
            .relative = std.fs.path.basename(path),
            .resource = try parseFile(gpa, io, cwd, path, path, stderr),
        };
        return .{ .path = path, .directory = false, .files = files };
    }

    var dir = cwd.openDir(io, path, .{ .iterate = true }) catch |err| return fail(stderr, path, err);
    defer dir.close(io);

    var names: std.ArrayList([]const u8) = .empty;
    var walker = try dir.walk(gpa);
    defer walker.deinit();
    while (walker.next(io) catch |err| return fail(stderr, path, err)) |entry| {
        if (entry.kind != .file) continue;
        if (!std.mem.endsWith(u8, entry.basename, ".ftl")) continue;
        // Always `/` inside, whatever the platform walked with, so that two
        // directories pair by the same key and the output does not depend on
        // where it was produced.
        const name = try arena.dupe(u8, entry.path);
        std.mem.replaceScalar(u8, name, '\\', '/');
        try names.append(arena, name);
    }
    std.mem.sort([]const u8, names.items, {}, lessThan);

    const files = try arena.alloc(File, names.items.len);
    for (names.items, files) |name, *file| {
        const shown = try join(arena, path, name);
        file.* = .{
            .path = shown,
            .relative = name,
            .resource = try parseFile(gpa, io, dir, name, shown, stderr),
        };
    }
    return .{ .path = path, .directory = true, .files = files };
}

/// `directory` and a `/`-separated `relative` path inside it, as one path to
/// print.
///
/// The separator is whichever the user wrote `directory` with: `/` unless it
/// has a `\\` in it. Windows accepts either, and someone who typed
/// `locales/fi` should not be shown `locales/fi\\main.ftl`, which is what
/// joining with the platform's separator produces there.
pub fn join(arena: Allocator, directory: []const u8, relative: []const u8) Allocator.Error![]const u8 {
    const separator: u8 = if (std.mem.indexOfScalar(u8, directory, '\\') != null) '\\' else '/';
    const trimmed = std.mem.trimEnd(u8, directory, "/\\");
    const result = try std.fmt.allocPrint(arena, "{s}{c}{s}", .{ trimmed, separator, relative });
    if (separator == '\\') std.mem.replaceScalar(u8, result[trimmed.len + 1 ..], '/', '\\');
    return result;
}

test join {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    try std.testing.expectEqualStrings("locales/fi/main.ftl", try join(a, "locales/fi", "main.ftl"));
    try std.testing.expectEqualStrings("locales/fi/sub/x.ftl", try join(a, "locales/fi/", "sub/x.ftl"));
    try std.testing.expectEqualStrings("locales\\fi\\sub\\x.ftl", try join(a, "locales\\fi", "sub/x.ftl"));
}

fn lessThan(_: void, a: []const u8, b: []const u8) bool {
    return std.mem.order(u8, a, b) == .lt;
}

fn parseFile(gpa: Allocator, io: Io, dir: Io.Dir, sub_path: []const u8, shown: []const u8, stderr: *Io.Writer) Error!syntax.Resource {
    const source = dir.readFileAlloc(io, sub_path, gpa, .limited(max_file_size)) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return fail(stderr, shown, err),
    };
    defer gpa.free(source);
    return syntax.parse(gpa, source);
}

fn fail(stderr: *Io.Writer, path: []const u8, err: anyerror) Error {
    stderr.print("fluent: {s}: {s}\n", .{ path, describe(err) }) catch {};
    return error.Reported;
}

/// An error as a person would say it.
fn describe(err: anyerror) []const u8 {
    return switch (err) {
        error.FileNotFound => "no such file or directory",
        error.AccessDenied, error.PermissionDenied => "permission denied",
        error.IsDir => "is a directory",
        error.StreamTooLong => "file too large",
        else => @errorName(err),
    };
}

/// The locale a set of files is most likely to be for, judging by its name:
/// a directory called `fi`, or a file called `fi.ftl`.
///
/// Only a name CLDR has plural rules for is taken, so that `locales/` or
/// `main.ftl` -- both of which happen to be well-formed language tags -- are
/// not mistaken for a language.
pub fn guessLocale(input: Input) ?fluent.Locale {
    var candidates: [2][]const u8 = undefined;
    var n: usize = 0;
    if (input.directory) {
        candidates[n] = std.fs.path.basename(input.path);
        n += 1;
    } else {
        if (std.fs.path.dirname(input.path)) |parent| {
            candidates[n] = std.fs.path.basename(parent);
            n += 1;
        }
        candidates[n] = std.fs.path.stem(input.path);
        n += 1;
    }
    for (candidates[0..n]) |name| {
        const locale = fluent.Locale.parse(name) catch continue;
        if (fluent.plural.categories(&locale, .cardinal) != null) return locale;
    }
    return null;
}

test guessLocale {
    const dir: Input = .{ .path = "locales/fi", .directory = true, .files = &.{} };
    try std.testing.expectEqualStrings("fi", guessLocale(dir).?.tag());

    const in_dir: Input = .{ .path = "locales/pt-BR/main.ftl", .directory = false, .files = &.{} };
    try std.testing.expectEqualStrings("pt-BR", guessLocale(in_dir).?.tag());

    const by_stem: Input = .{ .path = "examples/locales/de.ftl", .directory = false, .files = &.{} };
    try std.testing.expectEqualStrings("de", guessLocale(by_stem).?.tag());

    const neither: Input = .{ .path = "strings.ftl", .directory = false, .files = &.{} };
    try std.testing.expectEqual(@as(?fluent.Locale, null), guessLocale(neither));
}
