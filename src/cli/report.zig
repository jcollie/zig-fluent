// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Diagnostics: what the checker found, where, and how bad it is.
//!
//! A diagnostic is printed one of two ways. The default is the line a C
//! compiler prints, `path:line:col: error[code]: message`, which every editor
//! and CI annotator already knows how to turn into a link. `--format=json`
//! writes the same thing as one document, for a translation platform or a
//! script that wants the fields rather than the sentence.
//!
//! Columns count code points rather than bytes. A line of Finnish or Japanese
//! before the problem would otherwise put the caret several characters to the
//! right of it. The JSON carries the byte offset as well, for a consumer that
//! wants to slice the file.

const std = @import("std");
const Allocator = std.mem.Allocator;

const fluent = @import("fluent");
const syntax = fluent.syntax;

/// A kind of problem the checker itself finds, as opposed to one the parser
/// does. The names are what `--ignore` takes and what the output shows, so
/// they are part of the interface and must not change.
pub const Check = enum {
    // -- check ---------------------------------------------------------------
    @"duplicate-message",
    @"duplicate-term",
    @"unknown-message",
    @"unknown-term",
    @"unknown-attribute",
    @"unknown-function",
    @"cyclic-reference",
    @"no-value",
    @"invalid-plural-category",
    @"unused-term",
    @"empty-value",
    @"missing-plural-category",
    @"comment-in-pattern",
    @"unbalanced-direction-control",
    @"opposite-base-direction",

    // -- compare -------------------------------------------------------------
    @"missing-file",
    @"missing-message",
    @"missing-attribute",
    @"missing-value",
    @"unknown-variable",
    @"obsolete-file",
    @"obsolete-message",
    @"obsolete-attribute",
    @"obsolete-value",
    @"dropped-variable",

    pub fn severity(self: Check) Severity {
        return switch (self) {
            .@"unused-term",
            .@"empty-value",
            .@"missing-plural-category",
            .@"comment-in-pattern",
            .@"opposite-base-direction",
            .@"obsolete-file",
            .@"obsolete-message",
            .@"obsolete-attribute",
            .@"obsolete-value",
            .@"dropped-variable",
            => .warning,
            else => .@"error",
        };
    }
};

/// What a diagnostic is about: a syntax error by Fluent's own number, or one
/// of the checker's.
pub const Code = union(enum) {
    syntax: syntax.Code,
    check: Check,

    /// `E0003` or `missing-message`.
    pub fn name(self: Code) []const u8 {
        return switch (self) {
            .syntax => |c| c.name(),
            .check => |c| @tagName(c),
        };
    }

    pub fn severity(self: Code) Severity {
        return switch (self) {
            .syntax => .@"error",
            .check => |c| c.severity(),
        };
    }

    /// The code a name on the command line means, if any.
    pub fn parse(text: []const u8) ?Code {
        if (std.meta.stringToEnum(Check, text)) |c| return .{ .check = c };
        if (std.meta.stringToEnum(syntax.Code, text)) |c| return .{ .syntax = c };
        return null;
    }

    test parse {
        try std.testing.expectEqual(Code{ .check = .@"missing-message" }, Code.parse("missing-message").?);
        try std.testing.expectEqual(Code{ .syntax = .E0003 }, Code.parse("E0003").?);
        try std.testing.expectEqual(@as(?Code, null), Code.parse("E9999"));
    }
};

pub const Severity = enum {
    @"error",
    warning,
    note,
};

/// A place in a file. A diagnostic about a file as a whole -- one that is
/// missing, say -- has no offset.
pub const Location = struct {
    path: []const u8,
    /// The text of the file, for working out the line and column. Empty when
    /// there is no file to read, as for one that is missing.
    source: []const u8 = "",
    offset: ?usize = null,
};

/// A line and column, both counted from one.
pub const Position = struct {
    line: usize,
    column: usize,

    /// Where `offset` falls in `source`, counting columns in code points.
    pub fn of(source: []const u8, offset: usize) Position {
        const end = @min(offset, source.len);
        var line: usize = 1;
        var line_start: usize = 0;
        for (source[0..end], 0..) |c, i| {
            if (c == '\n') {
                line += 1;
                line_start = i + 1;
            }
        }
        var column: usize = 1;
        for (source[line_start..end]) |c| {
            // A continuation byte belongs to the character before it.
            if (c & 0xC0 != 0x80) column += 1;
        }
        return .{ .line = line, .column = column };
    }

    test of {
        try std.testing.expectEqual(Position{ .line = 1, .column = 1 }, Position.of("abc", 0));
        try std.testing.expectEqual(Position{ .line = 2, .column = 3 }, Position.of("abc\nde", 6));
        // `ä` is two bytes and one column.
        try std.testing.expectEqual(Position{ .line = 1, .column = 3 }, Position.of("äi", 3));
        // Past the end is the end.
        try std.testing.expectEqual(Position{ .line = 1, .column = 4 }, Position.of("abc", 99));
    }
};

/// More about a diagnostic, somewhere else: where the first definition was,
/// or the reference's version of what is missing.
pub const Note = struct {
    at: Location,
    message: []const u8,
};

pub const Diagnostic = struct {
    at: Location,
    /// Null for a note standing on its own, which says something about how
    /// the check was run rather than about the files.
    code: ?Code,
    message: []const u8,
    notes: []const Note = &.{},

    pub fn severity(self: Diagnostic) Severity {
        return if (self.code) |c| c.severity() else .note;
    }
};

/// Everything found in one run, and the settings that decide what counts.
pub const Report = struct {
    /// Every string and list a diagnostic holds lives here.
    arena: Allocator,
    items: std.ArrayList(Diagnostic) = .empty,
    ignored: std.ArrayList(Code) = .empty,
    /// Whether `missing-plural-category` is reported at all.
    pedantic: bool = false,
    /// Whether warnings fail the run.
    strict: bool = false,

    pub fn isIgnored(self: *const Report, code: Code) bool {
        for (self.ignored.items) |i| if (std.meta.eql(i, code)) return true;
        return false;
    }

    /// Record a diagnostic, unless its code has been silenced.
    pub fn add(
        self: *Report,
        at: Location,
        code: Code,
        notes: []const Note,
        comptime fmt: []const u8,
        args: anytype,
    ) Allocator.Error!void {
        if (self.isIgnored(code)) return;
        try self.items.append(self.arena, .{
            .at = at,
            .code = code,
            .message = try std.fmt.allocPrint(self.arena, fmt, args),
            .notes = try self.arena.dupe(Note, notes),
        });
    }

    /// Record a note that is about the run rather than about a problem.
    pub fn remark(self: *Report, at: Location, comptime fmt: []const u8, args: anytype) Allocator.Error!void {
        try self.items.append(self.arena, .{
            .at = at,
            .code = null,
            .message = try std.fmt.allocPrint(self.arena, fmt, args),
        });
    }

    /// A note to hang off a diagnostic.
    pub fn note(self: *Report, at: Location, comptime fmt: []const u8, args: anytype) Allocator.Error!Note {
        return .{ .at = at, .message = try std.fmt.allocPrint(self.arena, fmt, args) };
    }

    /// Record the parse errors in a resource, one per annotation.
    pub fn addJunk(self: *Report, path: []const u8, resource: syntax.Resource) Allocator.Error!void {
        for (resource.body) |entry| {
            if (entry != .junk) continue;
            for (entry.junk.annotations) |annotation| {
                const code: Code = .{ .syntax = annotation.code };
                if (self.isIgnored(code)) continue;
                var text: std.Io.Writer.Allocating = .init(self.arena);
                annotation.writeMessage(&text.writer) catch return error.OutOfMemory;
                try self.items.append(self.arena, .{
                    .at = .{ .path = path, .source = resource.source, .offset = annotation.position },
                    .code = code,
                    .message = text.written(),
                });
            }
        }
    }

    pub fn count(self: *const Report, severity: Severity) usize {
        var n: usize = 0;
        for (self.items.items) |d| {
            if (d.severity() == severity) n += 1;
        }
        return n;
    }

    /// Whether the run should fail: any error, or any warning under
    /// `--strict`.
    pub fn failed(self: *const Report) bool {
        if (self.count(.@"error") > 0) return true;
        return self.strict and self.count(.warning) > 0;
    }

    /// Put the diagnostics in file order, so that the output reads down each
    /// file rather than in the order the checks happened to run.
    pub fn sort(self: *Report) void {
        std.mem.sort(Diagnostic, self.items.items, {}, before);
    }

    fn before(_: void, a: Diagnostic, b: Diagnostic) bool {
        switch (std.mem.order(u8, a.at.path, b.at.path)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
        // A diagnostic about the whole file comes first.
        const ao = a.at.offset orelse return b.at.offset != null;
        const bo = b.at.offset orelse return false;
        return ao < bo;
    }

    /// Write every diagnostic, a line each, as a C compiler would.
    pub fn writeText(self: *const Report, w: *std.Io.Writer) std.Io.Writer.Error!void {
        for (self.items.items) |d| {
            try writeLocation(w, d.at);
            try w.print(" {t}", .{d.severity()});
            if (d.code) |c| try w.print("[{s}]", .{c.name()});
            try w.print(": {s}\n", .{d.message});
            for (d.notes) |n| {
                try writeLocation(w, n.at);
                try w.print(" note: {s}\n", .{n.message});
            }
        }
        const errors = self.count(.@"error");
        const warnings = self.count(.warning);
        if (errors + warnings > 0) {
            try w.print("{d} error{s}, {d} warning{s}\n", .{
                errors,   if (errors == 1) "" else "s",
                warnings, if (warnings == 1) "" else "s",
            });
        }
    }

    fn writeLocation(w: *std.Io.Writer, at: Location) std.Io.Writer.Error!void {
        try w.writeAll(at.path);
        if (at.offset) |offset| {
            const p = Position.of(at.source, offset);
            try w.print(":{d}:{d}", .{ p.line, p.column });
        }
        try w.writeByte(':');
    }

    /// Write the whole report as one JSON document.
    pub fn writeJson(self: *const Report, w: *std.Io.Writer) std.Io.Writer.Error!void {
        var s: std.json.Stringify = .{ .writer = w, .options = .{ .whitespace = .indent_2 } };
        try s.beginObject();
        try s.objectField("diagnostics");
        try s.beginArray();
        for (self.items.items) |d| {
            try s.beginObject();
            try jsonLocation(&s, d.at);
            try s.objectField("severity");
            try s.write(@tagName(d.severity()));
            try s.objectField("code");
            if (d.code) |c| try s.write(c.name()) else try s.write(null);
            try s.objectField("message");
            try jsonString(&s, d.message);
            try s.objectField("notes");
            try s.beginArray();
            for (d.notes) |n| {
                try s.beginObject();
                try jsonLocation(&s, n.at);
                try s.objectField("message");
                try jsonString(&s, n.message);
                try s.endObject();
            }
            try s.endArray();
            try s.endObject();
        }
        try s.endArray();
        try s.objectField("errors");
        try s.write(self.count(.@"error"));
        try s.objectField("warnings");
        try s.write(self.count(.warning));
        try s.endObject();
        try w.writeByte('\n');
    }

    fn jsonLocation(s: *std.json.Stringify, at: Location) std.Io.Writer.Error!void {
        try s.objectField("path");
        try jsonString(s, at.path);
        if (at.offset) |offset| {
            const p = Position.of(at.source, offset);
            try s.objectField("line");
            try s.write(p.line);
            try s.objectField("column");
            try s.write(p.column);
            try s.objectField("offset");
            try s.write(offset);
        } else {
            try s.objectField("line");
            try s.write(null);
            try s.objectField("column");
            try s.write(null);
            try s.objectField("offset");
            try s.write(null);
        }
    }
};

/// Write `bytes` as a JSON string, replacing anything that is not UTF-8.
///
/// A path is whatever bytes the file system holds, and a parse error quotes
/// the source it gave up on, so neither is necessarily text. `Stringify`
/// would write such a slice as an array of numbers, which no consumer
/// expecting a string would thank us for.
pub fn jsonString(s: *std.json.Stringify, bytes: []const u8) std.Io.Writer.Error!void {
    if (std.unicode.utf8ValidateSlice(bytes)) return s.write(bytes);
    try s.beginWriteRaw();
    try s.writer.writeByte('"');
    var i: usize = 0;
    while (i < bytes.len) {
        const length = std.unicode.utf8ByteSequenceLength(bytes[i]) catch 1;
        if (i + length > bytes.len or !std.unicode.utf8ValidateSlice(bytes[i..][0..length])) {
            try s.writer.writeAll("\u{FFFD}");
            i += 1;
            continue;
        }
        try std.json.Stringify.encodeJsonStringChars(bytes[i..][0..length], .{}, s.writer);
        i += length;
    }
    try s.writer.writeByte('"');
    s.endWriteRaw();
}

test "a report reads as a compiler's errors do" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var report: Report = .{ .arena = arena.allocator() };

    const source = "a = A\nb = { c }\n";
    const first = try report.note(.{ .path = "en.ftl", .source = source, .offset = 0 }, "defined here", .{});
    try report.add(.{ .path = "en.ftl", .source = source, .offset = 12 }, .{ .check = .@"unknown-message" }, &.{first}, "unknown message: {s}", .{"c"});
    try report.add(.{ .path = "en.ftl", .source = source, .offset = 0 }, .{ .check = .@"unused-term" }, &.{}, "unused", .{});
    report.sort();

    var out: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer out.deinit();
    try report.writeText(&out.writer);
    try std.testing.expectEqualStrings(
        \\en.ftl:1:1: warning[unused-term]: unused
        \\en.ftl:2:7: error[unknown-message]: unknown message: c
        \\en.ftl:1:1: note: defined here
        \\1 error, 1 warning
        \\
    , out.written());
}

test "an ignored code is not reported" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var report: Report = .{ .arena = arena.allocator() };
    try report.ignored.append(report.arena, .{ .check = .@"unused-term" });

    try report.add(.{ .path = "x" }, .{ .check = .@"unused-term" }, &.{}, "unused", .{});
    try std.testing.expectEqual(@as(usize, 0), report.items.items.len);
    try std.testing.expect(!report.failed());
}
