// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! What a placeable resolves to, and what an application passes in.
//!
//! Fluent's type system is small on purpose. A translation can be given text,
//! a number or a moment in time, and that is all -- because everything a
//! translator can do with a value is print it or select on it, and richer
//! types would only be things they could not inspect. An application with
//! something more elaborate to show formats it first and passes the text.
//!
//! A number and a date each carry their formatting options along with them, so
//! that an application can hand in a value that already knows it is a currency
//! amount, and a translator can still adjust it:
//!
//! ```ftl
//! total = You paid { NUMBER($amount, maximumFractionDigits: 0) }.
//! ```
//!
//! The options in the call are layered over the ones the value arrived with,
//! rather than replacing them, so the amount stays a currency amount.

const std = @import("std");

const datetime_format = @import("datetime_format.zig");
const Decimal = @import("decimal.zig").Decimal;
const number_format = @import("number_format.zig");
const plural = @import("plural.zig");

pub const Value = union(enum) {
    string: []const u8,
    number: Number,
    datetime: DateTime,
    /// A value that could not be resolved.
    ///
    /// It is not an error state so much as a placeholder that prints as
    /// something recognizable: a missing `$name` shows as `{$name}`, so the
    /// sentence around it survives and the gap is obvious to whoever sees it.
    /// The text here is the label, without the braces.
    none: []const u8,

    /// A number from a float, with no formatting options of its own. `int`
    /// and `decimal` take a number that has to be kept exact.
    pub fn float(value: f64) Value {
        return .{ .number = .{ .value = .{ .float = value } } };
    }

    test float {
        const half = Value.float(3.5);
        try testing.expectEqual(@as(f64, 3.5), half.number.value.float);
        // No options, so the bundle's locale decides everything about how it
        // is written.
        try testing.expectEqual(@as(?u8, null), half.number.options.maximum_fraction_digits);
    }

    /// Deprecated: use `float`, or `int` for an integer.
    pub const num = float;

    /// A number from an integer of any type up to 128 bits signed, kept
    /// exactly: it is never rounded to what a float can hold.
    pub fn int(value: anytype) Value {
        const T = @TypeOf(value);
        switch (@typeInfo(T)) {
            .comptime_int => {},
            .int => |info| if (info.bits > @as(u16, if (info.signedness == .signed) 128 else 127))
                @compileError("Value.int holds an i128, which " ++ @typeName(T) ++ " does not fit; cast it first, or use Value.float to round it"),
            else => @compileError("Value.int takes an integer, not " ++ @typeName(T) ++ "; use Value.float for a float"),
        }
        return .{ .number = .{ .value = .{ .int = value } } };
    }

    test int {
        try testing.expectEqual(@as(i128, 3), Value.int(@as(usize, 3)).number.value.int);
        try testing.expectEqual(@as(i128, -7), Value.int(@as(i64, -7)).number.value.int);
        try testing.expectEqual(@as(i128, 42), Value.int(42).number.value.int);
        // One past the largest run of integers a float holds exactly, and the
        // largest a `u64` holds.
        try testing.expectEqual(@as(i128, 9007199254740993), Value.int(@as(i64, (1 << 53) + 1)).number.value.int);
        try testing.expectEqual(@as(i128, 18446744073709551615), Value.int(@as(u64, std.math.maxInt(u64))).number.value.int);
    }

    /// A number with a decimal point, kept exactly: `.decimal(try .parse("0.1"))`.
    pub fn decimal(value: Decimal) Value {
        return .{ .number = .{ .value = .{ .decimal = value } } };
    }

    test decimal {
        const tenth: Value = .decimal(try .parse("0.1"));
        try testing.expect(tenth.number.value.decimal.eql(.{ .coefficient = 1, .exponent = -1 }));
    }

    /// A moment, as milliseconds since the Unix epoch.
    pub fn time(epoch_ms: i64) Value {
        return .{ .datetime = .{ .epoch_ms = epoch_ms } };
    }

    test time {
        try testing.expectEqual(@as(i64, 0), Value.time(0).datetime.epoch_ms);
        // Before 1970 is ordinary, which is more than `std.time.epoch` can say.
        try testing.expectEqual(@as(i64, -1), Value.time(-1).datetime.epoch_ms);
    }
};

/// The number inside a `Number`: an integer, a decimal or a float, whichever
/// it was given as.
///
/// A translation cannot tell them apart. Fluent's syntax has one kind of
/// number, and `3` is written, selected on and pluralized the same way from
/// any of them. What differs is precision. A float holds every integer only up
/// to 2^53, and about 17 significant digits of anything else, so an
/// identifier, a nanosecond timestamp or a precise measurement would be shown
/// with digits it never had. An integer and a `Decimal` are exact.
pub const Numeric = union(enum) {
    int: i128,
    decimal: Decimal,
    float: f64,

    /// The nearest float, for arithmetic that can afford the rounding.
    pub fn toFloat(self: Numeric) f64 {
        return switch (self) {
            .int => |n| @floatFromInt(n),
            .decimal => |n| n.toFloat(),
            .float => |n| n,
        };
    }

    test toFloat {
        try testing.expectEqual(@as(f64, 3), (Numeric{ .int = 3 }).toFloat());
        try testing.expectEqual(@as(f64, 3.5), (Numeric{ .float = 3.5 }).toFloat());
        try testing.expectEqual(@as(f64, 9007199254740992), (Numeric{ .int = 9007199254740993 }).toFloat());
    }

    /// Write the number with `formatter`.
    pub fn write(self: Numeric, formatter: number_format.Formatter, w: *std.Io.Writer) std.Io.Writer.Error!void {
        return switch (self) {
            .int => |n| formatter.formatInt(n, w),
            .decimal => |n| formatter.formatDecimal(n, w),
            .float => |n| formatter.format(n, w),
        };
    }

    test write {
        var buffer: [64]u8 = undefined;
        var w = std.Io.Writer.fixed(&buffer);
        try (Numeric{ .int = 9007199254740993 }).write(.{}, &w);
        try testing.expectEqualStrings("9,007,199,254,740,993", w.buffered());

        w = std.Io.Writer.fixed(&buffer);
        try (Numeric{ .float = 1234.5 }).write(.{}, &w);
        try testing.expectEqualStrings("1,234.5", w.buffered());
    }
};

pub const Number = struct {
    value: Numeric,
    options: number_format.Options = .{},
    /// Whether a select expression on this number counts it or ranks it.
    ///
    /// Cardinal by default, which is what counting things means and what a
    /// translator writing `[one]` almost always intends. An application with
    /// a position rather than a quantity sets this to `.ordinal`, and the same
    /// `[one] [two] [few] *[other]` then means 1st, 2nd, 3rd and 4th.
    ///
    /// It is deliberately not reachable from FTL. `NUMBER()`'s option list is
    /// the reference implementation's, and it has no entry for this, so a
    /// translation file written here behaves identically under `fluent.js`.
    /// Whether a number is a count or a rank is a fact about the data, and the
    /// application is the one that knows it.
    plural_kind: plural.Kind = .cardinal,
};

pub const DateTime = struct {
    /// Milliseconds since 1970-01-01T00:00:00Z.
    epoch_ms: i64,
    options: datetime_format.Options = .{},
};

/// One named value passed to a message, or one named option passed to a call.
pub const Argument = struct {
    name: []const u8,
    value: Value,
};

/// The arguments a message is formatted with.
///
/// A slice rather than a map: a message takes a handful of arguments at most,
/// a linear scan over three entries beats hashing them, and a slice can be
/// written as a literal at the call site with no allocator involved.
pub const Args = []const Argument;

/// The argument called `name`, or null if it was not passed.
///
/// A linear scan, which is the right shape here: a message takes a handful of
/// arguments at most, and three comparisons beat hashing them.
pub fn find(args: Args, name: []const u8) ?Value {
    for (args) |argument| {
        if (std.mem.eql(u8, argument.name, name)) return argument.value;
    }
    return null;
}

test find {
    const args: Args = &.{
        .{ .name = "count", .value = .int(3) },
        .{ .name = "user", .value = .{ .string = "Ada" } },
    };
    try testing.expectEqual(@as(i128, 3), find(args, "count").?.number.value.int);
    try testing.expectEqualStrings("Ada", find(args, "user").?.string);
    try testing.expectEqual(@as(?Value, null), find(args, "missing"));
}

// -- tests -------------------------------------------------------------------

const testing = std.testing;

test "a number keeps the options it was built with" {
    const value: Value = .{ .number = .{
        .value = .{ .float = 12.5 },
        .options = .{ .style = .currency, .currency = "EUR" },
    } };
    try testing.expectEqual(number_format.Style.currency, value.number.options.style);
}
