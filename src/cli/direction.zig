// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! The two checks about which way text runs.
//!
//! **Unbalanced directional controls.** A translator may type the Unicode
//! controls that set direction by hand, and Fluent allows it. One opened and
//! never closed carries on past the end of the message into whatever the
//! application puts after it; one that closes nothing it opened closes
//! something of the application's instead, such as the isolate a message is
//! wrapped in when it is interpolated into another. Either way the damage is
//! outside the message, where nobody reading the translation will look.
//!
//! **A base direction against the locale's.** Where a paragraph's direction is
//! taken from its text -- Pango's default, HTML's `dir="auto"`, Android's
//! `firstStrong` -- it is the direction of the first strong character. A
//! Hebrew sentence that opens with a Latin product name is then laid out left
//! to right, and the Hebrew around the name lands in the wrong places.
//! Interpolated values are skipped the way their isolation makes the
//! algorithm skip them, so `{ -brand } ...` is fine and `Firefox ...` is not.

const std = @import("std");
const Allocator = std.mem.Allocator;

const bidi = @import("bidi");
const fluent = @import("fluent");
const ast = fluent.syntax.ast;

/// One of the nine controls that open or close a directional run.
pub const Control = enum {
    lre,
    rle,
    pdf,
    lro,
    rlo,
    lri,
    rli,
    fsi,
    pdi,

    /// How the Unicode Standard names it.
    pub fn name(self: Control) []const u8 {
        return switch (self) {
            .lre => "U+202A LEFT-TO-RIGHT EMBEDDING",
            .rle => "U+202B RIGHT-TO-LEFT EMBEDDING",
            .pdf => "U+202C POP DIRECTIONAL FORMATTING",
            .lro => "U+202D LEFT-TO-RIGHT OVERRIDE",
            .rlo => "U+202E RIGHT-TO-LEFT OVERRIDE",
            .lri => "U+2066 LEFT-TO-RIGHT ISOLATE",
            .rli => "U+2067 RIGHT-TO-LEFT ISOLATE",
            .fsi => "U+2068 FIRST STRONG ISOLATE",
            .pdi => "U+2069 POP DIRECTIONAL ISOLATE",
        };
    }

    fn isIsolate(self: Control) bool {
        return switch (self) {
            .lri, .rli, .fsi => true,
            else => false,
        };
    }

    /// The control encoded at `text[i..]`, if there is one. U+202A to U+202E
    /// are `E2 80 AA` to `E2 80 AE`, and U+2066 to U+2069 are `E2 81 A6` to
    /// `E2 81 A9`.
    fn at(text: []const u8, i: usize) ?Control {
        if (i + 3 > text.len or text[i] != 0xE2) return null;
        return switch (text[i + 1]) {
            0x80 => switch (text[i + 2]) {
                0xAA => .lre,
                0xAB => .rle,
                0xAC => .pdf,
                0xAD => .lro,
                0xAE => .rlo,
                else => null,
            },
            0x81 => switch (text[i + 2]) {
                0xA6 => .lri,
                0xA7 => .rli,
                0xA8 => .fsi,
                0xA9 => .pdi,
                else => null,
            },
            else => null,
        };
    }
};

/// What is wrong with the controls in one pattern: the first of them.
pub const Problem = union(enum) {
    /// A control that opens a run the pattern never closes.
    unclosed: Control,
    /// A pop that closes nothing the pattern opened.
    stray: Control,
};

/// The controls one pattern has opened and not yet closed, innermost last.
pub const Balance = struct {
    open: std.ArrayList(Control) = .empty,
    problem: ?Problem = null,

    /// Account for every control in `text`.
    ///
    /// The rules are UAX #9's X1 to X7, less the depth limit: a PDF closes
    /// the innermost embedding or override, but never reaches past an
    /// isolate; a PDI closes the innermost isolate and every embedding opened
    /// inside it.
    pub fn scan(self: *Balance, gpa: Allocator, text: []const u8) Allocator.Error!void {
        var i: usize = 0;
        while (i < text.len) {
            const control = Control.at(text, i) orelse {
                i += 1;
                continue;
            };
            i += 3;
            if (self.problem != null) continue;
            switch (control) {
                .lre, .rle, .lro, .rlo, .lri, .rli, .fsi => try self.open.append(gpa, control),
                .pdf => {
                    const last = self.open.getLastOrNull();
                    if (last == null or last.?.isIsolate()) {
                        self.problem = .{ .stray = .pdf };
                    } else {
                        _ = self.open.pop();
                    }
                },
                .pdi => {
                    const isolate = for (0..self.open.items.len) |k| {
                        const index = self.open.items.len - 1 - k;
                        if (self.open.items[index].isIsolate()) break index;
                    } else null;
                    if (isolate) |index| {
                        self.open.shrinkRetainingCapacity(index);
                    } else {
                        self.problem = .{ .stray = .pdi };
                    }
                },
            }
        }
    }

    /// The first problem, counting anything still open at the end.
    pub fn finish(self: *const Balance) ?Problem {
        if (self.problem) |p| return p;
        if (self.open.items.len > 0) return .{ .unclosed = self.open.items[0] };
        return null;
    }
};

test Balance {
    const cases = [_]struct { []const u8, ?Problem }{
        .{ "plain", null },
        .{ "a \u{202B}b\u{202C} c", null },
        .{ "\u{2067}x\u{2069}", null },
        // A PDI closes the embeddings opened inside its isolate.
        .{ "\u{2068}\u{202E}x\u{2069}", null },
        .{ "\u{202B}x", .{ .unclosed = .rle } },
        .{ "\u{2066}x", .{ .unclosed = .lri } },
        .{ "x\u{202C}", .{ .stray = .pdf } },
        .{ "x\u{2069}", .{ .stray = .pdi } },
        // A PDF cannot reach past an isolate to the embedding outside it.
        .{ "\u{202B}\u{2068}\u{202C}\u{2069}\u{202C}", .{ .stray = .pdf } },
        // The marks, which pair with nothing, are not controls.
        .{ "\u{200E}\u{200F}\u{061C}", null },
    };
    for (cases) |case| {
        var balance: Balance = .{};
        defer balance.open.deinit(std.testing.allocator);
        try balance.scan(std.testing.allocator, case[0]);
        try std.testing.expectEqual(case[1], balance.finish());
    }
}

/// Which way a paragraph of `pattern` starts, when that is not `expected`
/// and the pattern has strong text in both directions. Null when there is
/// nothing to say.
///
/// Each placeable is replaced by an empty isolate, which is what the
/// resolver's isolation makes of it as far as rule P2 is concerned. A
/// pattern that is a single placeable is not isolated at run time and has no
/// text of its own, so it is never reported.
pub fn wrongBase(
    arena: Allocator,
    pattern: ast.Pattern,
    expected: fluent.Direction,
) Allocator.Error!bool {
    if (pattern.elements.len == 0) return false;
    if (pattern.elements.len == 1 and pattern.elements[0] == .placeable) return false;

    var shape: std.ArrayList(u8) = .empty;
    for (pattern.elements) |element| switch (element) {
        .text => |t| try shape.appendSlice(arena, t),
        .placeable => if (pattern.elements.len > 1) try shape.appendSlice(arena, "\u{2068}\u{2069}"),
    };
    if (!std.unicode.utf8ValidateSlice(shape.items)) return false;

    // Rule P1: each paragraph has a direction of its own.
    var start: usize = 0;
    var it = std.unicode.Utf8View.initUnchecked(shape.items).iterator();
    while (true) {
        const here = it.i;
        const cp = it.nextCodepoint();
        if (cp != null and bidi.classOf(cp.?) != .B) continue;
        if (try paragraphIsWrong(arena, shape.items[start..here], expected)) return true;
        if (cp == null) return false;
        start = it.i;
    }
}

fn paragraphIsWrong(arena: Allocator, text: []const u8, expected: fluent.Direction) Allocator.Error!bool {
    var ltr = false;
    var rtl = false;
    var it = std.unicode.Utf8View.initUnchecked(text).iterator();
    while (it.nextCodepoint()) |cp| switch (bidi.classOf(cp)) {
        .L => ltr = true,
        .R, .AL => rtl = true,
        else => {},
    };
    if (!ltr or !rtl) return false;

    var paragraph: bidi.Paragraph = try .init(arena, text, .auto);
    defer paragraph.deinit();
    const want: bidi.Direction = switch (expected) {
        .ltr => .ltr,
        .rtl => .rtl,
    };
    return paragraph.direction() != want;
}

test wrongBase {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();

    const cases = [_]struct { []const u8, fluent.Direction, bool }{
        // A Latin name first: the paragraph runs left to right.
        .{ "m = Firefox הוא דפדפן\n", .rtl, true },
        .{ "m = הדפדפן Firefox\n", .rtl, false },
        // A placeable first is isolated and skipped.
        .{ "m = { -brand } הוא דפדפן\n", .rtl, false },
        // All Latin, or all Hebrew, is not a mixture.
        .{ "m = Firefox\n", .rtl, false },
        .{ "m = שלום\n", .ltr, false },
        // The same in the other direction.
        .{ "m = שלום means peace\n", .ltr, true },
        .{ "m = Arabic: مرحبا\n", .ltr, false },
        // A mark at the start is the fix.
        .{ "m = \u{200F}Firefox הוא דפדפן\n", .rtl, false },
        // Each paragraph is its own.
        .{ "m =\n    הדפדפן Firefox\n    Firefox הוא דפדפן\n", .rtl, true },
    };
    for (cases) |case| {
        var resource = try fluent.syntax.parse(std.testing.allocator, case[0]);
        defer resource.deinit();
        const pattern = resource.body[0].message.value.?;
        try std.testing.expectEqual(case[2], try wrongBase(a, pattern, case[1]));
    }
}
