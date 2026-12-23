// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! A number with a decimal point, kept exactly.

const std = @import("std");

/// `coefficient` × 10^`exponent`: 12.34 is 1234 × 10^-2.
///
/// A float is binary, so it holds 0.1 only approximately and no more than
/// about 17 significant digits of anything. This holds every number of up to
/// 38 digits exactly, which is what a price, a measurement or a physical
/// constant is.
///
/// The same number can be held in more than one way, 1.5 as 15 × 10^-1 or as
/// 150 × 10^-2, and nothing in a translation tells them apart; `eql` compares
/// what they are worth. There is no negative zero.
pub const Decimal = struct {
    coefficient: i128,
    exponent: i8 = 0,

    pub const ParseError = error{
        /// The text is not a number.
        InvalidCharacter,
        /// The number has more digits than a coefficient holds, or is too
        /// large or too small for the exponent. It is never rounded to fit.
        Overflow,
    };

    /// Read a number written in ASCII digits, such as `-12.50` or
    /// `6.02214076e23`. A sign, a decimal point and an exponent are each
    /// optional; spaces and group separators are not allowed.
    pub fn parse(text: []const u8) ParseError!Decimal {
        var rest = text;
        const negative = rest.len != 0 and rest[0] == '-';
        if (rest.len != 0 and (rest[0] == '-' or rest[0] == '+')) rest = rest[1..];

        const end = std.mem.findAny(u8, rest, "eE") orelse rest.len;
        // Wide enough for the length of any text and the exponent beside it.
        var exponent: i128 = if (end == rest.len) 0 else try parseExponent(rest[end + 1 ..]);

        var coefficient: i128 = 0;
        // Zeros not yet known to have a digit after them. They are counted
        // rather than multiplied in, so that a long run of them at the end
        // does not take up digits.
        var zeros: usize = 0;
        var seen_digit = false;
        var seen_point = false;
        for (rest[0..end]) |c| {
            switch (c) {
                '0'...'9' => {},
                '.' => {
                    if (seen_point) return error.InvalidCharacter;
                    seen_point = true;
                    continue;
                },
                else => return error.InvalidCharacter,
            }
            seen_digit = true;
            if (seen_point) exponent -= 1;
            zeros += 1;
            if (c == '0') continue;
            coefficient = try shift(coefficient, zeros);
            const digit: i128 = c - '0';
            coefficient = if (negative)
                try std.math.sub(i128, coefficient, digit)
            else
                try std.math.add(i128, coefficient, digit);
            zeros = 0;
        }
        if (!seen_digit) return error.InvalidCharacter;
        if (coefficient == 0) return .{ .coefficient = 0 };

        exponent += zeros;
        const most = std.math.maxInt(i8);
        if (exponent > most) {
            coefficient = try shift(coefficient, @intCast(@min(exponent - most, std.math.maxInt(u32))));
            exponent = most;
        }
        return .{
            .coefficient = coefficient,
            .exponent = std.math.cast(i8, exponent) orelse return error.Overflow,
        };
    }

    test parse {
        try testing.expectEqual(Decimal{ .coefficient = -125, .exponent = -1 }, try parse("-12.50"));
        try testing.expectEqual(Decimal{ .coefficient = 602214076, .exponent = 15 }, try parse("6.02214076e23"));
        try testing.expectEqual(Decimal{ .coefficient = 5, .exponent = -1 }, try parse("+.5"));
        try testing.expectEqual(Decimal{ .coefficient = 0 }, try parse("-0.000e99999999999999999999"));
        try testing.expectEqual(Decimal{ .coefficient = 1, .exponent = 40 }, try parse("10000000000000000000000000000000000000000"));

        // The ends of what a coefficient and an exponent hold.
        try testing.expectEqual(
            Decimal{ .coefficient = std.math.minInt(i128) },
            try parse("-170141183460469231731687303715884105728"),
        );
        try testing.expectError(error.Overflow, parse("170141183460469231731687303715884105728"));
        try testing.expectEqual(Decimal{ .coefficient = 1, .exponent = -128 }, try parse("1e-128"));
        try testing.expectError(error.Overflow, parse("1e-129"));
        try testing.expectEqual(Decimal{ .coefficient = 100, .exponent = 127 }, try parse("1e129"));
        try testing.expectError(error.Overflow, parse("1e99999999999999999999999999999999999999999"));
        try testing.expectError(error.Overflow, parse("1e-99999999999999999999999999999999999999999"));

        for ([_][]const u8{ "", "-", ".", "e5", "1e", "1e+", "1.2.3", "1,234", " 1", "1 ", "0x10", "1_000", "nan", "--1", "1e5.0" }) |text| {
            try testing.expectError(error.InvalidCharacter, parse(text));
        }
    }

    /// An exponent as written, held to a size nothing fits in long before it
    /// could overflow.
    fn parseExponent(text: []const u8) ParseError!i128 {
        const signed = text.len != 0 and (text[0] == '-' or text[0] == '+');
        const digits = text[@intFromBool(signed)..];
        if (digits.len == 0) return error.InvalidCharacter;
        var value: i128 = 0;
        for (digits) |c| {
            if (!std.ascii.isDigit(c)) return error.InvalidCharacter;
            value = @min(value * 10 + (c - '0'), 1 << 100);
        }
        return if (text[0] == '-') -value else value;
    }

    /// `value` × 10^`places`.
    fn shift(value: i128, places: usize) error{Overflow}!i128 {
        if (value == 0) return 0;
        var shifted = value;
        for (0..places) |_| shifted = try std.math.mul(i128, shifted, 10);
        return shifted;
    }

    /// Whether two decimals are the same number, however each is held.
    pub fn eql(a: Decimal, b: Decimal) bool {
        return std.meta.eql(a.normalize(), b.normalize());
    }

    test eql {
        const half: Decimal = .{ .coefficient = 5, .exponent = -1 };
        try testing.expect(half.eql(.{ .coefficient = 500, .exponent = -3 }));
        try testing.expect(!half.eql(.{ .coefficient = 5 }));
        try testing.expect((Decimal{ .coefficient = 0, .exponent = 9 }).eql(.{ .coefficient = 0 }));
        try testing.expect((Decimal{ .coefficient = 100, .exponent = 126 }).eql(.{ .coefficient = 10, .exponent = 127 }));
    }

    /// The one way of holding this number that has no zeros to spare.
    fn normalize(self: Decimal) Decimal {
        if (self.coefficient == 0) return .{ .coefficient = 0 };
        var result = self;
        while (result.exponent < std.math.maxInt(i8) and @rem(result.coefficient, 10) == 0) {
            result.coefficient = @divExact(result.coefficient, 10);
            result.exponent += 1;
        }
        return result;
    }

    /// Write the number in plain digits, for `{d}`: every digit it is held
    /// with, and never an exponent. A width in the format string is ignored.
    /// `number_format.Formatter` is what writes one for a person to read.
    pub fn formatNumber(self: Decimal, w: *std.Io.Writer, _: std.fmt.Number) std.Io.Writer.Error!void {
        var buffer: [40]u8 = undefined;
        const digits = std.fmt.bufPrint(&buffer, "{d}", .{@abs(self.coefficient)}) catch unreachable;
        if (self.coefficient < 0) try w.writeByte('-');
        if (self.exponent >= 0) {
            try w.writeAll(digits);
            if (self.coefficient != 0) try w.splatByteAll('0', @intCast(self.exponent));
            return;
        }
        const places: usize = @abs(self.exponent);
        const whole = digits.len -| places;
        try w.writeAll(if (whole == 0) "0" else digits[0..whole]);
        try w.writeByte('.');
        try w.splatByteAll('0', places -| digits.len);
        try w.writeAll(digits[whole..]);
    }

    test formatNumber {
        try testing.expectFmt("-12.50", "{d}", .{Decimal{ .coefficient = -1250, .exponent = -2 }});
        try testing.expectFmt("0.005", "{d}", .{Decimal{ .coefficient = 5, .exponent = -3 }});
        try testing.expectFmt("1200", "{d}", .{Decimal{ .coefficient = 12, .exponent = 2 }});
        try testing.expectFmt("0", "{d}", .{Decimal{ .coefficient = 0, .exponent = 2 }});
    }

    /// The nearest float.
    pub fn toFloat(self: Decimal) f64 {
        // By way of text, since the parser is what rounds correctly.
        var buffer: [48]u8 = undefined;
        const text = std.fmt.bufPrint(&buffer, "{d}e{d}", .{ self.coefficient, self.exponent }) catch unreachable;
        return std.fmt.parseFloat(f64, text) catch unreachable;
    }

    test toFloat {
        try testing.expectEqual(@as(f64, 0.1), (Decimal{ .coefficient = 1, .exponent = -1 }).toFloat());
        // The longest there is.
        try testing.expectEqual(@as(f64, -0x1p127), (Decimal{ .coefficient = std.math.minInt(i128) }).toFloat());
        try testing.expectEqual(@as(f64, -1.70141183460469231731687303715884105728e-90), (Decimal{ .coefficient = std.math.minInt(i128), .exponent = -128 }).toFloat());
    }

    /// The number × 10^`places` with any fraction dropped, held to the range
    /// of an `i64`.
    pub fn scaledToInt(self: Decimal, places: u7) i64 {
        const exponent = @as(i32, self.exponent) + places;
        var value = self.coefficient;
        // Forty tens are more than an `i128` holds, either way.
        for (0..@min(@abs(exponent), 40)) |_| {
            value = if (exponent < 0) @divTrunc(value, 10) else value *| 10;
        }
        return std.math.lossyCast(i64, value);
    }

    test scaledToInt {
        try testing.expectEqual(@as(i64, 1500), (Decimal{ .coefficient = 15, .exponent = -1 }).scaledToInt(3));
        try testing.expectEqual(@as(i64, -1), (Decimal{ .coefficient = -19, .exponent = -4 }).scaledToInt(3));
        try testing.expectEqual(@as(i64, 0), (Decimal{ .coefficient = 1, .exponent = -128 }).scaledToInt(3));
        try testing.expectEqual(@as(i64, std.math.maxInt(i64)), (Decimal{ .coefficient = 1, .exponent = 127 }).scaledToInt(3));
        try testing.expectEqual(@as(i64, std.math.minInt(i64)), (Decimal{ .coefficient = -1, .exponent = 127 }).scaledToInt(3));
    }
};

const testing = std.testing;
