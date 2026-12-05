// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! `fluent fmt`: rewrite files in Fluent's canonical layout.
//!
//! The layout is the serializer's, which is `fluent-syntax`'s, with one
//! difference: a blank line between two entries in the source is kept, since
//! that is how translators group related messages.
//!
//! A file with junk in it is refused rather than formatted. The serializer
//! can carry junk through verbatim, but reformatting a file around text it
//! could not read is how a translation gets quietly damaged: a comment above
//! the broken entry may end up attached to the one below, and nobody is
//! looking at the diff closely enough to notice. The junk is reported
//! instead, and the file is left exactly as it was.

const std = @import("std");
const Allocator = std.mem.Allocator;
const Io = std.Io;

const fluent = @import("fluent");
const syntax = fluent.syntax;

const load = @import("load.zig");
const Report = @import("report.zig").Report;

/// Write `resource` in canonical form.
pub fn format(gpa: Allocator, resource: syntax.Resource) Allocator.Error![]u8 {
    var out: Io.Writer.Allocating = .init(gpa);
    errdefer out.deinit();
    syntax.serialize(resource, &out.writer, .{ .blank_lines = true }) catch return error.OutOfMemory;
    return out.toOwnedSlice();
}

/// What happened to one file.
pub const Outcome = enum {
    /// Already formatted.
    unchanged,
    /// Formatted, or with `--check`, would have been.
    changed,
    /// Refused, because it has junk in it.
    junk,
};

/// Format one file in place, or with `check`, only say whether it would
/// change.
pub fn file(gpa: Allocator, io: Io, f: *const load.File, check: bool, report: *Report) !Outcome {
    if (f.resource.hasJunk()) {
        try report.addJunk(f.path, f.resource);
        return .junk;
    }
    const formatted = try format(gpa, f.resource);
    defer gpa.free(formatted);
    if (std.mem.eql(u8, formatted, f.resource.source)) return .unchanged;
    if (!check) try Io.Dir.cwd().writeFile(io, .{ .sub_path = f.path, .data = formatted });
    return .changed;
}

test format {
    var resource = try syntax.parse(std.testing.allocator, "hello   =    Hi\n\n\n\nbye = { $n ->\n *[other] Bye\n }\n");
    defer resource.deinit();
    const out = try format(std.testing.allocator, resource);
    defer std.testing.allocator.free(out);
    try std.testing.expectEqualStrings(
        \\hello = Hi
        \\
        \\bye =
        \\    { $n ->
        \\       *[other] Bye
        \\    }
        \\
    , out);
}
