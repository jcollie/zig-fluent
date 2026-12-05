// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! `fluent compare`: a translation against the reference it was made from.
//!
//! What is compared is what a program asks for -- messages and their
//! attributes -- and the variables each one is written to expect. Terms are
//! left out: a term is private to its translation, and one language needing
//! `-brand-genitive` where another does not is the point of having them.
//!
//! Given two directories, files are paired by their path inside each, because
//! a program usually loads particular files for particular screens: a message
//! that moved from `main.ftl` to `prefs.ftl` in the translation is missing
//! from wherever `main.ftl` is loaded alone. Given files, each side is taken
//! as one bundle and compared as a whole.

const std = @import("std");
const Allocator = std.mem.Allocator;

const fluent = @import("fluent");
const ast = fluent.syntax.ast;

const load = @import("load.zig");
const bundle_mod = @import("bundle.zig");
const Bundle = bundle_mod.Bundle;
const Definition = bundle_mod.Definition;
const locate = bundle_mod.locate;
const report_mod = @import("report.zig");
const Report = report_mod.Report;
const Location = report_mod.Location;
const Note = report_mod.Note;

/// How far a translation has got, in messages.
pub const Counts = struct {
    /// Messages in the reference.
    total: usize = 0,
    /// Of those, how many the translation lacks.
    missing: usize = 0,
    /// Messages in the translation that the reference does not have.
    obsolete: usize = 0,
    /// Messages the translation has, word for word as the reference has them.
    untranslated: usize = 0,

    pub fn translated(self: Counts) usize {
        return self.total - self.missing;
    }

    /// The share of the reference's messages present, as a percentage.
    pub fn complete(self: Counts) f64 {
        if (self.total == 0) return 100;
        return 100 * @as(f64, @floatFromInt(self.translated())) / @as(f64, @floatFromInt(self.total));
    }
};

/// Compare `translation` against `reference`. Diagnostics go to `report`;
/// the tally goes to the result.
pub fn run(report: *Report, gpa: Allocator, reference: load.Set, translation: load.Set) Allocator.Error!Counts {
    _ = gpa;
    const arena = report.arena;
    var counts: Counts = .{};

    const reference_files = try reference.files(arena);
    const translation_files = try translation.files(arena);
    var cmp: Comparison = .{
        .report = report,
        .arena = arena,
        .reference = try Bundle.build(arena, reference_files, null),
        .translation = try Bundle.build(arena, translation_files, null),
        .counts = &counts,
    };

    const by_directory = reference.inputs.len == 1 and reference.inputs[0].directory and
        translation.inputs.len == 1 and translation.inputs[0].directory;

    if (!by_directory) {
        const shown = if (translation_files.len > 0) translation_files[0].path else translation.inputs[0].path;
        try cmp.pair(reference_files, translation_files, shown, false);
        return counts;
    }

    const translation_dir = translation.inputs[0];
    for (reference.inputs[0].files) |*file| {
        const partner = find(translation_dir.files, file.relative) orelse {
            const path = try std.fs.path.join(arena, &.{ translation_dir.path, file.relative });
            const there = try report.note(.{ .path = file.path }, "the reference has it here", .{});
            try report.add(.{ .path = path }, .{ .check = .@"missing-file" }, &.{there}, "file is missing", .{});
            const alone = try Bundle.build(arena, &.{file}, null);
            counts.total += alone.messages.count();
            counts.missing += alone.messages.count();
            continue;
        };
        try cmp.pair(&.{file}, &.{partner}, partner.path, true);
    }
    for (translation_dir.files) |*file| {
        if (find(reference.inputs[0].files, file.relative) != null) continue;
        try report.add(.{ .path = file.path }, .{ .check = .@"obsolete-file" }, &.{}, "the reference has no file {s}", .{file.relative});
        const alone = try Bundle.build(arena, &.{file}, null);
        counts.obsolete += alone.messages.count();
    }
    return counts;
}

fn find(files: []const load.File, relative: []const u8) ?*const load.File {
    for (files) |*file| {
        if (std.mem.eql(u8, file.relative, relative)) return file;
    }
    return null;
}

const Comparison = struct {
    report: *Report,
    arena: Allocator,
    /// Each whole side, for following one message's references into another
    /// and for saying where a missing message went.
    reference: Bundle,
    translation: Bundle,
    counts: *Counts,

    /// Compare one set of reference files against the translation files
    /// paired with it. `shown` is the file a missing message is reported in.
    fn pair(
        self: *Comparison,
        reference_files: []const *const load.File,
        translation_files: []const *const load.File,
        shown: []const u8,
        paired: bool,
    ) Allocator.Error!void {
        const ref = try Bundle.build(self.arena, reference_files, null);
        const tr = try Bundle.build(self.arena, translation_files, null);

        for (ref.messages.values()) |*r| {
            self.counts.total += 1;
            const t = tr.messages.getPtr(r.id.name) orelse {
                self.counts.missing += 1;
                var notes: std.ArrayList(Note) = .empty;
                try notes.append(self.arena, try self.report.note(r.at(), "the reference defines it here", .{}));
                if (paired) {
                    if (self.translation.messages.get(r.id.name)) |elsewhere| {
                        try notes.append(self.arena, try self.report.note(elsewhere.at(), "the translation defines it in another file, which a program loading this one does not see", .{}));
                    }
                }
                try self.report.add(.{ .path = shown }, .{ .check = .@"missing-message" }, notes.items, "message {s} is missing", .{r.id.name});
                continue;
            };
            try self.message(r, t);
        }

        for (tr.messages.values()) |t| {
            if (ref.messages.contains(t.id.name)) continue;
            self.counts.obsolete += 1;
            try self.report.add(t.at(), .{ .check = .@"obsolete-message" }, &.{}, "message {s} is not in the reference", .{t.id.name});
        }
    }

    /// Compare one message the two sides both have.
    fn message(self: *Comparison, r: *const Definition, t: *const Definition) Allocator.Error!void {
        const there = try self.report.note(r.at(), "the reference defines it here", .{});

        if (r.value) |rv| {
            if (t.value) |tv| {
                try self.patterns(r, rv, t, tv, t.at(), t.id.name);
            } else {
                try self.report.add(t.at(), .{ .check = .@"missing-value" }, &.{there}, "message {s} has no value, but the reference's does", .{t.id.name});
            }
        } else if (t.value != null) {
            try self.report.add(t.at(), .{ .check = .@"obsolete-value" }, &.{there}, "message {s} has a value, but the reference's has only attributes", .{t.id.name});
        }

        for (r.attributes) |ra| {
            const ta = t.attribute(ra.id.name) orelse {
                const where = try self.report.note(locate(r.file, ra.id.span.start), "the reference defines it here", .{});
                try self.report.add(t.at(), .{ .check = .@"missing-attribute" }, &.{where}, "message {s} is missing attribute {s}", .{ t.id.name, ra.id.name });
                continue;
            };
            const name = try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ t.id.name, ta.id.name });
            try self.patterns(r, ra.value, t, ta.value, locate(t.file, ta.id.span.start), name);
        }
        for (t.attributes) |ta| {
            if (r.attribute(ta.id.name) != null) continue;
            try self.report.add(locate(t.file, ta.id.span.start), .{ .check = .@"obsolete-attribute" }, &.{there}, "attribute {s}.{s} is not in the reference", .{ t.id.name, ta.id.name });
        }

        if (sameText(r, t)) self.counts.untranslated += 1;
    }

    /// Compare the variables two versions of one pattern expect.
    fn patterns(
        self: *Comparison,
        r: *const Definition,
        rp: ast.Pattern,
        t: *const Definition,
        tp: ast.Pattern,
        at: Location,
        name: []const u8,
    ) Allocator.Error!void {
        var expected: Variables = .{ .arena = self.arena, .bundle = &self.reference, .file = r.file };
        try expected.collect(rp);
        var used: Variables = .{ .arena = self.arena, .bundle = &self.translation, .file = t.file };
        try used.collect(tp);

        const there = try self.report.note(r.at(), "the reference defines it here", .{});
        var it = used.found.iterator();
        while (it.next()) |kv| {
            if (expected.found.contains(kv.key_ptr.*)) continue;
            try self.report.add(kv.value_ptr.*, .{ .check = .@"unknown-variable" }, &.{there}, "{s} uses ${s}, which the reference never does, so the program will not pass it", .{ name, kv.key_ptr.* });
        }
        it = expected.found.iterator();
        while (it.next()) |kv| {
            if (used.found.contains(kv.key_ptr.*)) continue;
            try self.report.add(at, .{ .check = .@"dropped-variable" }, &.{there}, "{s} does not use ${s}, which the reference does", .{ name, kv.key_ptr.* });
        }
    }
};

/// Whether a message reads exactly as the reference's does.
fn sameText(r: *const Definition, t: *const Definition) bool {
    const rv = r.value orelse return false;
    const tv = t.value orelse return false;
    if (!bundle_mod.patternsEqual(rv, tv)) return false;
    if (r.attributes.len != t.attributes.len) return false;
    for (r.attributes) |ra| {
        const ta = t.attribute(ra.id.name) orelse return false;
        if (!bundle_mod.patternsEqual(ra.value, ta.value)) return false;
    }
    return true;
}

/// The variables a pattern uses, including through the messages it refers
/// to, each with where it is first used.
///
/// A message reference shares the caller's arguments, so `{ other }` expects
/// everything `other` does. A term does not: it sees only the named
/// arguments written at the call, which are literals, so nothing passes
/// through one.
const Variables = struct {
    arena: Allocator,
    bundle: *const Bundle,
    file: *const load.File,
    found: std.StringArrayHashMapUnmanaged(Location) = .empty,
    /// Messages already followed, so that a loop of references ends.
    seen: std.StringHashMapUnmanaged(void) = .empty,
    /// While following a reference, where in the original pattern it was.
    via: ?Location = null,

    fn collect(self: *Variables, pattern: ast.Pattern) Allocator.Error!void {
        try bundle_mod.walk(pattern, self);
    }

    pub fn expression(self: *Variables, e: *const ast.Expression, in_term_call: bool) Allocator.Error!void {
        switch (e.*) {
            .variable_reference => |id| {
                if (in_term_call) return;
                const slot = try self.found.getOrPut(self.arena, id.name);
                if (!slot.found_existing) slot.value_ptr.* = self.via orelse locate(self.file, id.span.start);
            },
            .message_reference => |ref| {
                const target = self.bundle.messages.get(ref.id.name) orelse return;
                const key = if (ref.attribute) |a|
                    try std.fmt.allocPrint(self.arena, "{s}.{s}", .{ ref.id.name, a.name })
                else
                    ref.id.name;
                if ((try self.seen.getOrPut(self.arena, key)).found_existing) return;
                const pattern = if (ref.attribute) |a|
                    (target.attribute(a.name) orelse return).value
                else
                    target.value orelse return;

                const outer = self.via;
                defer self.via = outer;
                if (self.via == null) self.via = locate(self.file, ref.id.span.start);
                try self.collect(pattern);
            },
            else => {},
        }
    }
};

// -- tests -------------------------------------------------------------------

fn parsedSet(arena: Allocator, path: []const u8, source: []const u8) !load.Set {
    const files = try arena.alloc(load.File, 1);
    files[0] = .{ .path = path, .relative = path, .resource = try fluent.syntax.parse(std.testing.allocator, source) };
    const inputs = try arena.alloc(load.Input, 1);
    inputs[0] = .{ .path = path, .directory = false, .files = files };
    return .{ .inputs = inputs };
}

fn expectComparison(reference: []const u8, translation: []const u8, expected: []const u8) !Counts {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var ref = try parsedSet(arena.allocator(), "en.ftl", reference);
    defer ref.deinit(gpa);
    var tr = try parsedSet(arena.allocator(), "fi.ftl", translation);
    defer tr.deinit(gpa);

    var report: Report = .{ .arena = arena.allocator() };
    const counts = try run(&report, gpa, ref, tr);
    report.sort();

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try report.writeText(&out.writer);
    try std.testing.expectEqualStrings(expected, out.written());
    return counts;
}

test "missing and obsolete messages" {
    const counts = try expectComparison(
        \\a = A
        \\b = B
        \\
    ,
        \\a = A
        \\c = C
        \\
    ,
        \\fi.ftl: error[missing-message]: message b is missing
        \\en.ftl:2:1: note: the reference defines it here
        \\fi.ftl:2:1: warning[obsolete-message]: message c is not in the reference
        \\1 error, 1 warning
        \\
    );
    _ = counts;
}

test "variables, values and attributes" {
    const counts = try expectComparison(
        \\a = { $n } and { $m }
        \\b = { a }
        \\c =
        \\    .label = L
        \\d = D
        \\    .title = T
        \\
    ,
        \\a = { $n } and { $x }
        \\b = { $n }
        \\c = C
        \\d = D
        \\    .tooltip = T
        \\
    ,
        \\fi.ftl:1:1: warning[dropped-variable]: a does not use $m, which the reference does
        \\en.ftl:1:1: note: the reference defines it here
        \\fi.ftl:1:19: error[unknown-variable]: a uses $x, which the reference never does, so the program will not pass it
        \\en.ftl:1:1: note: the reference defines it here
        \\fi.ftl:2:1: warning[dropped-variable]: b does not use $m, which the reference does
        \\en.ftl:2:1: note: the reference defines it here
        \\fi.ftl:3:1: warning[obsolete-value]: message c has a value, but the reference's has only attributes
        \\en.ftl:3:1: note: the reference defines it here
        \\fi.ftl:3:1: error[missing-attribute]: message c is missing attribute label
        \\en.ftl:4:6: note: the reference defines it here
        \\fi.ftl:4:1: error[missing-attribute]: message d is missing attribute title
        \\en.ftl:6:6: note: the reference defines it here
        \\fi.ftl:5:6: warning[obsolete-attribute]: attribute d.tooltip is not in the reference
        \\en.ftl:5:1: note: the reference defines it here
        \\3 errors, 4 warnings
        \\
    );
    try std.testing.expectEqual(@as(usize, 4), counts.total);
    try std.testing.expectEqual(@as(usize, 0), counts.untranslated);
}

test "untranslated messages are counted, not reported" {
    const counts = try expectComparison(
        \\brand = Fototresor
        \\hello = Hello
        \\
    ,
        \\brand = Fototresor
        \\hello = Hei
        \\
    , "");
    try std.testing.expectEqual(@as(usize, 1), counts.untranslated);
}
