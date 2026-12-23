// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Turning a number into the digits a reader of a given language expects.
//!
//! Everything locale-specific arrives as data -- the separators, the digits
//! themselves, where the groups fall, what goes around a negative number or a
//! currency amount. What is here is the part that is the same everywhere:
//! rounding to a number of places or a number of significant figures, padding
//! to a minimum, and inserting the group separators.
//!
//! The option names and their defaults are ECMA-402's, because that is what
//! Fluent's `NUMBER()` builtin exposes to translators and what an application
//! passing a preconfigured value will expect:
//!
//! ```ftl
//! pi = π is about { NUMBER($pi, maximumFractionDigits: 2) }
//! ```
//!
//! ## Rounding
//!
//! A double almost never holds the number that was written down. `1.005` is
//! really 1.00499999999999989..., so there are two defensible answers when it
//! is rounded to two places, and they differ: round the value stored and the
//! answer is `1.00`; round its shortest printable form -- the decimal that
//! reads back as the same double, which is `1.005` -- and the answer is
//! `1.01`.
//!
//! This rounds the shortest form, which is what ICU does and therefore what
//! `Intl.NumberFormat` gives in a browser. It is also the answer a person
//! expects, since `1.005` is what they wrote. Note that it is *not* what
//! JavaScript's `toFixed` gives, which rounds the stored value and answers
//! `1.00`; the two disagree in exactly this corner and always have.
//!
//! The behavior comes for free from `std.fmt.float.render`, which works from
//! the shortest form the same way.

const std = @import("std");

const Decimal = @import("decimal.zig").Decimal;

const testing = std.testing;

/// The characters a locale writes numbers with.
///
/// The defaults are CLDR's root locale, which is what an unknown language
/// falls back to.
pub const Symbols = struct {
    decimal: []const u8 = ".",
    group: []const u8 = ",",
    minus_sign: []const u8 = "-",
    plus_sign: []const u8 = "+",
    percent_sign: []const u8 = "%",
    nan: []const u8 = "NaN",
    infinity: []const u8 = "∞",
    /// The ten digits of the locale's default numbering system, in order, as
    /// one UTF-8 string. Not always ASCII: Eastern Arabic numerals, Devanagari
    /// digits and a dozen others are the default for the languages that use
    /// them, and each digit may be several bytes.
    digits: []const u8 = "0123456789",
};

/// What a CLDR number pattern says, once compiled.
///
/// CLDR writes these as strings like `#,##0.###` or `¤ #,##0.00;¤ -#,##0.00`.
/// The interesting parts are the affixes -- everything that is not a digit
/// placeholder -- and where the group separators fall, which is not always
/// every three: several South Asian languages group the lowest three digits
/// and then every two, so 1234567 is written `12,34,567`.
pub const Pattern = struct {
    positive_prefix: []const u8 = "",
    positive_suffix: []const u8 = "",
    /// Empty means "the positive prefix with the minus sign in front", which
    /// is what CLDR means by a pattern with no negative subpattern.
    negative_prefix: ?[]const u8 = null,
    negative_suffix: ?[]const u8 = null,

    /// Digits in the lowest group, and in every group above it.
    primary_grouping: u8 = 3,
    secondary_grouping: u8 = 3,
    /// How many integer digits a number needs before it is grouped at all.
    ///
    /// CLDR's `minimumGroupingDigits`. Polish sets it to 2, so 1000 is written
    /// `1000` and only 10000 becomes `10 000`.
    minimum_grouping_digits: u8 = 1,

    minimum_integer_digits: u8 = 1,
    minimum_fraction_digits: u8 = 0,
    maximum_fraction_digits: u8 = 3,
};

pub const Style = enum { decimal, percent, currency };

pub const CurrencyDisplay = enum { symbol, narrow_symbol, code, name };

/// ECMA-402's number formatting options, restricted to what this implements.
///
/// A null means "whatever the pattern for this style says", which is how
/// ECMA-402 defines the defaults: they come from the locale rather than being
/// fixed numbers.
pub const Options = struct {
    style: Style = .decimal,

    minimum_integer_digits: ?u8 = null,
    minimum_fraction_digits: ?u8 = null,
    maximum_fraction_digits: ?u8 = null,
    minimum_significant_digits: ?u8 = null,
    maximum_significant_digits: ?u8 = null,

    use_grouping: bool = true,

    /// The ISO 4217 code, e.g. `"EUR"`. Required when the style is currency.
    currency: ?[]const u8 = null,
    currency_display: CurrencyDisplay = .symbol,

    /// The text to put where the pattern has its currency placeholder. The
    /// caller resolves `currency` and `currency_display` against the locale's
    /// data and passes the answer, because which of a currency's several names
    /// applies is a question about the locale and not about the number.
    currency_text: []const u8 = "",

    /// How many fraction digits this currency is normally written with, when
    /// the style is currency and the caller has not said otherwise. Two for
    /// most currencies, zero for the yen, three for the dinar.
    currency_digits: u8 = 2,

    /// Options to change on a value that already has some: every field is
    /// optional, and null leaves the value's own setting alone. What a
    /// `NUMBER()` call was written with, applied by `override`.
    ///
    /// A struct of its own rather than a second `Options`, because an option
    /// with a default cannot say whether it was set: `use_grouping = true`
    /// could be the default or a call asking for grouping back.
    pub const Changes = struct {
        style: ?Style = null,
        minimum_integer_digits: ?u8 = null,
        minimum_fraction_digits: ?u8 = null,
        maximum_fraction_digits: ?u8 = null,
        minimum_significant_digits: ?u8 = null,
        maximum_significant_digits: ?u8 = null,
        use_grouping: ?bool = null,
        currency: ?[]const u8 = null,
        currency_display: ?CurrencyDisplay = null,
        currency_text: ?[]const u8 = null,
        currency_digits: ?u8 = null,
    };

    /// These options with `changes` applied: every option `changes` sets
    /// replaces this one's, whatever it is set to, and every other is kept.
    ///
    /// This is how `NUMBER()` applies a call's options to a value that already
    /// carried some: `{ NUMBER($n, maximumFractionDigits: 2) }` where `$n`
    /// arrived as a currency amount has to stay a currency amount, and
    /// `useGrouping: "true"` turns grouping back on for one that arrived
    /// without it.
    pub fn override(self: Options, changes: Changes) Options {
        var merged = self;
        inline for (@typeInfo(Changes).@"struct".field_names) |name| {
            if (@field(changes, name)) |v| @field(merged, name) = v;
        }
        return merged;
    }

    test override {
        const base: Options = .{ .style = .currency, .currency = "EUR", .use_grouping = false };
        const merged = base.override(.{ .maximum_fraction_digits = 4, .use_grouping = true });

        // What the call asked for, a default included...
        try testing.expectEqual(@as(?u8, 4), merged.maximum_fraction_digits);
        try testing.expect(merged.use_grouping);
        // ...and what the value already was.
        try testing.expectEqual(Style.currency, merged.style);
        try testing.expectEqualStrings("EUR", merged.currency.?);
    }
};

/// Everything needed to format a number for one locale.
pub const Formatter = struct {
    symbols: Symbols = .{},
    pattern: Pattern = .{},
    options: Options = .{},

    /// The largest number of fraction digits that can be asked for.
    ///
    /// ECMA-402 allows up to 100, but a double carries at most 17 significant
    /// figures and everything past that is an artifact of the binary
    /// representation rather than information. Capping keeps the working
    /// buffers on the stack.
    const max_precision = 40;

    /// How many digits either side of the point the working buffers hold.
    ///
    /// The bound that matters is not the option but the number: `1e308` has
    /// 309 integer digits before anything is asked for, and the smallest
    /// subnormal has 323 leading zeros after the point. Add the largest
    /// padding a caller can request and 512 covers every case with room over.
    /// A fuzz target found this the hard way, against a 64-entry array.
    const max_digits = 512;

    /// How many digits the largest coefficient of a `Decimal` has.
    const max_coefficient_digits = 39;

    /// Write `value` as this locale writes numbers. `formatInt` and
    /// `formatDecimal` are the same for an exact number, without rounding it to
    /// a float first.
    pub fn format(self: Formatter, value: f64, w: *std.Io.Writer) std.Io.Writer.Error!void {
        if (std.math.isNan(value)) {
            try w.writeAll(self.symbols.nan);
            return;
        }

        // Signed zero counts as negative: a rounded-away -0.4 should still
        // read as a small negative quantity rather than flipping sign.
        const negative = std.math.signbit(value);
        var magnitude = @abs(value);
        if (self.options.style == .percent) magnitude *= 100;

        try self.writeOpening(w, negative);

        if (std.math.isInf(magnitude)) {
            try w.writeAll(self.symbols.infinity);
        } else {
            var integer_buffer: [max_digits]u8 = undefined;
            var fraction_buffer: [max_digits]u8 = undefined;
            try self.writeParts(w, self.round(magnitude, &integer_buffer, &fraction_buffer));
        }

        try self.writeAffix(w, self.suffix(negative));
    }

    test format {
        var buffer: [64]u8 = undefined;
        var w = std.Io.Writer.fixed(&buffer);

        // The root defaults: at most three decimal places, groups of three.
        try (Formatter{}).format(1234.5, &w);
        try testing.expectEqualStrings("1,234.5", w.buffered());

        // A German formatter is the same engine with different data.
        w = std.Io.Writer.fixed(&buffer);
        try (Formatter{ .symbols = .{ .decimal = ",", .group = "." } }).format(1234.5, &w);
        try testing.expectEqualStrings("1.234,5", w.buffered());

        // Options ride along with the value.
        w = std.Io.Writer.fixed(&buffer);
        try (Formatter{ .options = .{ .maximum_fraction_digits = 2 } }).format(1.23456, &w);
        try testing.expectEqualStrings("1.23", w.buffered());
    }

    /// Write an integer as this locale writes numbers, exactly: every digit
    /// of it is shown unless the options ask for fewer significant figures.
    pub fn formatInt(self: Formatter, value: i128, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try self.formatDecimal(.{ .coefficient = value }, w);
    }

    test formatInt {
        var buffer: [64]u8 = undefined;
        var w = std.Io.Writer.fixed(&buffer);

        // One more than a float can hold, which would come out as ...992.
        try (Formatter{}).formatInt(9007199254740993, &w);
        try testing.expectEqualStrings("9,007,199,254,740,993", w.buffered());

        w = std.Io.Writer.fixed(&buffer);
        try (Formatter{ .options = .{ .minimum_fraction_digits = 2 } }).formatInt(-3, &w);
        try testing.expectEqualStrings("-3.00", w.buffered());

        w = std.Io.Writer.fixed(&buffer);
        try (Formatter{ .options = .{ .maximum_significant_digits = 2 } }).formatInt(1250, &w);
        try testing.expectEqualStrings("1,300", w.buffered());
    }

    /// Write a decimal as this locale writes numbers. It is rounded as the
    /// options and the locale say, from the digits it has and not from the
    /// nearest float, and a half is rounded away from zero.
    pub fn formatDecimal(self: Formatter, value: Decimal, w: *std.Io.Writer) std.Io.Writer.Error!void {
        const negative = value.coefficient < 0;

        var text_buffer: [max_coefficient_digits]u8 = undefined;
        const text = std.fmt.bufPrint(&text_buffer, "{d}", .{@abs(value.coefficient)}) catch unreachable;
        var exponent: i32 = value.exponent;
        if (self.options.style == .percent) exponent += 2;

        var integer_buffer: [max_digits]u8 = undefined;
        var fraction_buffer: [max_digits]u8 = undefined;

        try self.writeOpening(w, negative);
        try self.writeParts(w, self.roundDecimal(text, exponent, &integer_buffer, &fraction_buffer));
        try self.writeAffix(w, self.suffix(negative));
    }

    test formatDecimal {
        var buffer: [64]u8 = undefined;
        var w = std.Io.Writer.fixed(&buffer);

        // More digits than a float has.
        const long: Decimal = try .parse("0.12345678901234567891");
        try (Formatter{ .options = .{ .maximum_fraction_digits = 20 } }).formatDecimal(long, &w);
        try testing.expectEqualStrings("0.12345678901234567891", w.buffered());

        // At most three decimal places unless asked, as for any number.
        w = std.Io.Writer.fixed(&buffer);
        try (Formatter{}).formatDecimal(long, &w);
        try testing.expectEqualStrings("0.123", w.buffered());
    }

    /// Write everything that goes before the digits, the sign included.
    ///
    /// A pattern with no negative form of its own means "the positive one with
    /// a minus sign in front", which is what CLDR says such a pattern means. A
    /// pattern that does have one has already put the sign wherever the locale
    /// puts it -- in brackets, or after the amount.
    fn writeOpening(self: Formatter, w: *std.Io.Writer, negative: bool) std.Io.Writer.Error!void {
        if (negative and !self.hasNegativePattern()) try w.writeAll(self.symbols.minus_sign);
        try self.writeAffix(w, self.prefix(negative));
    }

    /// Write rounded digits, grouped and in the locale's own numerals.
    fn writeParts(self: Formatter, w: *std.Io.Writer, parts: Parts) std.Io.Writer.Error!void {
        try self.writeInteger(w, parts.integer);
        if (parts.fraction.len != 0) {
            try w.writeAll(self.symbols.decimal);
            try self.writeDigits(w, parts.fraction);
        }
    }

    /// Whether the pattern says where a negative number's sign goes.
    fn hasNegativePattern(self: Formatter) bool {
        return self.pattern.negative_prefix != null or self.pattern.negative_suffix != null;
    }

    /// The text that goes before the digits.
    fn prefix(self: Formatter, negative: bool) []const u8 {
        if (!negative) return self.pattern.positive_prefix;
        return self.pattern.negative_prefix orelse self.pattern.positive_prefix;
    }

    /// The text that goes after the digits.
    fn suffix(self: Formatter, negative: bool) []const u8 {
        if (!negative) return self.pattern.positive_suffix;
        return self.pattern.negative_suffix orelse self.pattern.positive_suffix;
    }

    /// Write an affix, expanding the placeholders CLDR leaves in it.
    ///
    /// CLDR patterns carry `¤` where the currency goes and `%` where the
    /// percent sign goes, and both are stand-ins for text the locale supplies
    /// rather than the characters themselves.
    fn writeAffix(self: Formatter, w: *std.Io.Writer, affix: []const u8) std.Io.Writer.Error!void {
        // Walked a byte at a time, matching the currency placeholder as the
        // two-byte sequence it is.
        //
        // `indexOfAny(u8, rest, "%¤-+")` looks like the way to do this and is
        // wrong, because it searches for *bytes*: the `¤` in that needle is
        // 0xC2 0xA4, so it also matches a bare 0xC2 -- the first byte of every
        // character in U+0080..U+00BF. A non-breaking space is U+00A0, and
        // German, French, Russian and Czech all put one before the percent
        // sign, so their percentages were losing it. Affixes are a handful of
        // bytes; there is nothing here worth a cleverer scan.
        var i: usize = 0;
        while (i < affix.len) {
            if (std.mem.startsWith(u8, affix[i..], currency_placeholder)) {
                try w.writeAll(self.options.currency_text);
                i += currency_placeholder.len;
                continue;
            }
            switch (affix[i]) {
                '%' => try w.writeAll(self.symbols.percent_sign),
                '-' => try w.writeAll(self.symbols.minus_sign),
                '+' => try w.writeAll(self.symbols.plus_sign),
                else => |byte| try w.writeByte(byte),
            }
            i += 1;
        }
    }

    const Parts = struct {
        integer: []const u8,
        fraction: []const u8,
    };

    /// Round `magnitude` and return its digits, padded to the minima.
    fn round(
        self: Formatter,
        magnitude: f64,
        integer_buffer: []u8,
        fraction_buffer: []u8,
    ) Parts {
        if (self.options.maximum_significant_digits != null or
            self.options.minimum_significant_digits != null)
        {
            return self.roundSignificant(magnitude, integer_buffer, fraction_buffer);
        }
        return self.roundFractional(magnitude, integer_buffer, fraction_buffer);
    }

    /// `round` for an exact number, given as the digits of a whole one and the
    /// power of ten that goes with it.
    fn roundDecimal(self: Formatter, text: []const u8, exponent: i32, integer_buffer: []u8, fraction_buffer: []u8) Parts {
        const least = self.options.minimum_significant_digits;
        const most = self.options.maximum_significant_digits;
        const significant = least != null or most != null;
        // The same bounds as `roundSignificant`, and for the same reasons.
        const minimum: usize, const maximum: usize = if (significant) bounds: {
            const floor: usize = @min(max_precision, @max(1, least orelse 1));
            break :bounds .{ floor, @min(max_precision, @max(floor, most orelse 21)) };
        } else self.fractionDigits();

        // A digit more than `text`, for a carry out of the top: 99 to one
        // figure is 100.
        var buffer: [max_coefficient_digits + 1]u8 = undefined;
        buffer[0] = '0';
        @memcpy(buffer[1..][0..text.len], text);
        var start: usize = 1;
        var end: usize = 1 + text.len;

        // How many of the digits go before the decimal point. It is negative
        // when there are zeros between the point and the first of them.
        var point: i32 = @as(i32, @intCast(text.len)) + exponent;

        const wanted: i32 = @intCast(maximum);
        const keep = if (significant) wanted else point + wanted;
        if (keep < text.len) {
            const kept: usize = @intCast(@max(keep, 0));
            end = 1 + kept;
            if (keep >= 0 and text[kept] >= '5') {
                // The nines a carry goes through become zeros at the end,
                // which are dropped below in any case.
                while (buffer[end - 1] == '9') end -= 1;
                buffer[end - 1] += 1;
                if (end == 1) {
                    start = 0;
                    point += 1;
                }
            }
        }
        while (end > start and buffer[end - 1] == '0') end -= 1;
        const digits = buffer[start..end];
        // Zero has one digit, and it goes before the point.
        if (digits.len == 0) point = 1;

        const before: usize = @intCast(@max(point, 0));
        const split = @min(before, digits.len);

        var whole_buffer: [max_digits]u8 = undefined;
        @memcpy(whole_buffer[0..split], digits[0..split]);
        @memset(whole_buffer[split..before], '0');
        const whole: []const u8 = if (before == 0) "0" else whole_buffer[0..before];

        const leading: usize = @intCast(@max(-point, 0));
        @memset(fraction_buffer[0..leading], '0');
        const rest = digits[split..];
        @memcpy(fraction_buffer[leading..][0..rest.len], rest);
        var length = leading + rest.len;

        const padded: usize = if (significant)
            @intCast(@max(@as(i32, @intCast(minimum)) - point, 0))
        else
            minimum;
        if (padded > length) {
            @memset(fraction_buffer[length..padded], '0');
            length = padded;
        }

        return .{
            .integer = self.padInteger(whole, integer_buffer),
            .fraction = fraction_buffer[0..length],
        };
    }

    /// The default: round to a number of decimal places.
    fn roundFractional(self: Formatter, magnitude: f64, integer_buffer: []u8, fraction_buffer: []u8) Parts {
        const minimum, const maximum = self.fractionDigits();

        var render_buffer: [max_digits * 2]u8 = undefined;
        // `max_digits` is chosen so this cannot happen; falling back rather
        // than asserting means a future change to the bound is a wrong number
        // instead of a crash in whatever was rendering a page.
        const text = std.fmt.float.render(&render_buffer, magnitude, .{
            .mode = .decimal,
            .precision = maximum,
        }) catch "0";

        const dot = std.mem.indexOfScalar(u8, text, '.') orelse text.len;
        var fraction = if (dot < text.len) text[dot + 1 ..] else "";

        // Trailing zeros past the minimum are not shown: `maximumFractionDigits`
        // is a ceiling, not a width.
        while (fraction.len > minimum and fraction[fraction.len - 1] == '0') {
            fraction = fraction[0 .. fraction.len - 1];
        }

        return .{
            .integer = self.padInteger(text[0..dot], integer_buffer),
            .fraction = copy(fraction_buffer, fraction),
        };
    }

    /// Round to a number of significant figures, which ECMA-402 says takes
    /// precedence over the fraction-digit settings when either is given.
    fn roundSignificant(self: Formatter, magnitude: f64, integer_buffer: []u8, fraction_buffer: []u8) Parts {
        // At least one significant figure, whatever was asked for. ECMA-402
        // requires these to be between 1 and 21 and refuses anything else, but
        // they arrive from a translation file where any number at all can be
        // typed, and clamping prints a sensible number where refusing would
        // print a fallback in the middle of somebody's sentence. Zero is the
        // one that mattered: it made the scientific rendering below ask for a
        // precision of minus one, which a fuzz target found as an overflow.
        const minimum: usize = @min(max_precision, @max(1, self.options.minimum_significant_digits orelse 1));
        const maximum: usize = @max(
            minimum,
            self.options.maximum_significant_digits orelse 21,
        );

        if (magnitude == 0) {
            // Zero has no significant figures of its own, so it is written
            // with as many as were asked for at least.
            var fraction_length: usize = 0;
            if (minimum > 1) fraction_length = minimum - 1;
            @memset(fraction_buffer[0..fraction_length], '0');
            return .{
                .integer = self.padInteger("0", integer_buffer),
                .fraction = fraction_buffer[0..fraction_length],
            };
        }

        // Scientific notation at precision N-1 rounds to exactly N significant
        // figures, and hands back the digits and the exponent already split.
        var render_buffer: [max_digits * 2]u8 = undefined;
        const text = std.fmt.float.render(&render_buffer, magnitude, .{
            .mode = .scientific,
            .precision = @min(maximum, max_precision) - 1,
        }) catch "0e0";

        const e = std.mem.indexOfScalar(u8, text, 'e').?;
        const exponent = std.fmt.parseInt(i32, text[e + 1 ..], 10) catch 0;

        var digits: [max_precision + 2]u8 = undefined;
        var digit_count: usize = 0;
        for (text[0..e]) |c| {
            if (!std.ascii.isDigit(c)) continue;
            digits[digit_count] = c;
            digit_count += 1;
        }

        // Drop trailing zeros that are not needed to reach the minimum.
        while (digit_count > minimum and digits[digit_count - 1] == '0') digit_count -= 1;

        // `exponent` is the power of ten of the first digit, so there are
        // exponent + 1 digits before the point when it is not negative.
        var integer_length: usize = 0;
        var fraction_length: usize = 0;
        var integer_text: []const u8 = "0";

        if (exponent >= 0) {
            integer_length = @min(@as(usize, @intCast(exponent)) + 1, digit_count);
            @memcpy(integer_buffer[0..integer_length], digits[0..integer_length]);
            // A number bigger than the digits it was rounded to: pad with the
            // zeros that carry it up to its magnitude, as in 1200 from "12e3".
            const zeros = @as(usize, @intCast(exponent)) + 1 - integer_length;
            @memset(integer_buffer[integer_length..][0..zeros], '0');
            integer_length += zeros;
            integer_text = integer_buffer[0..integer_length];

            const rest = digits[@min(@as(usize, @intCast(exponent)) + 1, digit_count)..digit_count];
            fraction_length = copy(fraction_buffer, rest).len;
        } else {
            // Smaller than one: leading zeros after the point, then the digits.
            const leading = @as(usize, @intCast(-exponent)) - 1;
            @memset(fraction_buffer[0..leading], '0');
            @memcpy(fraction_buffer[leading..][0..digit_count], digits[0..digit_count]);
            fraction_length = leading + digit_count;
        }

        // The integer digits were built in `integer_buffer` already; padding it
        // to a minimum width has to shift them, so it is done into a copy.
        var padded_buffer: [max_digits]u8 = undefined;
        const padded = self.padInteger(integer_text, &padded_buffer);
        return .{
            .integer = copy(integer_buffer, padded),
            .fraction = fraction_buffer[0..fraction_length],
        };
    }

    /// The fraction-digit bounds in force, given the style and the pattern.
    fn fractionDigits(self: Formatter) struct { usize, usize } {
        var minimum: usize = self.pattern.minimum_fraction_digits;
        var maximum: usize = self.pattern.maximum_fraction_digits;

        switch (self.options.style) {
            .decimal => {},
            // ECMA-402: a percentage is a whole number of percent unless asked
            // otherwise, however the locale's decimal pattern is written.
            .percent => {
                minimum = 0;
                maximum = 0;
            },
            // And a currency amount is written to that currency's own number
            // of places: two for most, none for the yen, three for the dinar.
            .currency => {
                minimum = self.options.currency_digits;
                maximum = self.options.currency_digits;
            },
        }

        if (self.options.minimum_fraction_digits) |v| minimum = v;
        if (self.options.maximum_fraction_digits) |v| maximum = v;
        // Asking for more places at least than at most is a contradiction; the
        // floor wins, which is what ECMA-402 does.
        maximum = @max(minimum, maximum);

        return .{ @min(minimum, max_precision), @min(maximum, max_precision) };
    }

    /// Pad the integer digits out to the minimum the options or the pattern ask
    /// for.
    fn padInteger(self: Formatter, digits: []const u8, buffer: []u8) []const u8 {
        const requested: usize = self.options.minimum_integer_digits orelse
            self.pattern.minimum_integer_digits;
        const minimum = @min(requested, buffer.len);
        if (digits.len >= minimum) return copy(buffer, digits);

        const zeros = minimum - digits.len;
        @memset(buffer[0..zeros], '0');
        @memcpy(buffer[zeros..][0..digits.len], digits);
        return buffer[0 .. zeros + digits.len];
    }

    /// Write the integer digits with group separators in the right places.
    fn writeInteger(self: Formatter, w: *std.Io.Writer, digits: []const u8) std.Io.Writer.Error!void {
        const primary = self.pattern.primary_grouping;
        const secondary = self.pattern.secondary_grouping;

        const grouped = self.options.use_grouping and primary > 0 and
            digits.len >= @as(usize, primary) + self.pattern.minimum_grouping_digits;
        if (!grouped) return self.writeDigits(w, digits);

        // Work out where the separators fall by counting from the right, then
        // write left to right.
        if (digits.len > max_digits) return self.writeDigits(w, digits);
        var boundaries: [max_digits]bool = @splat(false);
        var position: usize = primary;
        while (position < digits.len) {
            boundaries[digits.len - position] = true;
            position += secondary;
            if (secondary == 0) break;
        }

        for (digits, 0..) |digit, i| {
            if (i != 0 and boundaries[i]) try w.writeAll(self.symbols.group);
            try self.writeDigit(w, digit);
        }
    }

    /// Write a run of ASCII digits in the locale's numbering system.
    fn writeDigits(self: Formatter, w: *std.Io.Writer, digits: []const u8) std.Io.Writer.Error!void {
        for (digits) |digit| try self.writeDigit(w, digit);
    }

    /// Write one ASCII digit in the locale's numbering system.
    fn writeDigit(self: Formatter, w: *std.Io.Writer, digit: u8) std.Io.Writer.Error!void {
        if (self.symbols.digits.ptr == default_digits.ptr) return w.writeByte(digit);

        // The digits are ten code points in a string, and outside Latin script
        // they are rarely one byte each, so the string is walked rather than
        // indexed.
        var it = std.unicode.Utf8Iterator{ .bytes = self.symbols.digits, .i = 0 };
        var wanted = digit - '0';
        while (it.nextCodepointSlice()) |slice| {
            if (wanted == 0) return w.writeAll(slice);
            wanted -= 1;
        }
        try w.writeByte(digit);
    }
};

const default_digits = "0123456789";

/// U+00A4 CURRENCY SIGN, which is where a CLDR pattern wants the currency.
const currency_placeholder = "\u{00A4}";

/// Copy `text` into `buffer` and return the part of it that was written.
fn copy(buffer: []u8, text: []const u8) []const u8 {
    @memcpy(buffer[0..text.len], text);
    return buffer[0..text.len];
}

// -- tests -------------------------------------------------------------------

/// Format `value` with `formatter` and check it against `expected`.
fn expectFormat(formatter: Formatter, value: f64, expected: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buffer);
    try formatter.format(value, &w);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "an integer is written as the float of the same value is" {
    // Everything a float holds exactly must come out the same from either.
    const values = [_]i128{ 0, 1, -1, 5, 9, 10, 99, 100, 995, 1000, 1250, -1250, 99999, 1234567, -1234567, 1 << 53 };
    const digit_counts = [_]?u8{ null, 0, 1, 2, 3, 5, 21, 40 };
    for (values) |value| for (std.enums.values(Style)) |style| {
        for (digit_counts) |least| for (digit_counts) |most| {
            for ([_]Options{
                .{ .style = style, .minimum_significant_digits = least, .maximum_significant_digits = most },
                .{ .style = style, .minimum_fraction_digits = least, .maximum_fraction_digits = most, .minimum_integer_digits = 3 },
            }) |options| {
                // A float percentage multiplies, which rounds past 2^53.
                if (style == .percent and value == 1 << 53) continue;
                const formatter: Formatter = .{ .options = options };
                var expected: [256]u8 = undefined;
                var w = std.Io.Writer.fixed(&expected);
                try formatter.format(@floatFromInt(value), &w);
                try expectFormatInt(formatter, value, w.buffered());
            }
        };
    };
}

test "zero is held to the same precision as every other number" {
    const f: Formatter = .{ .options = .{ .minimum_significant_digits = 100 } };
    const zeros: [39]u8 = @splat('0');
    try expectFormat(f, 0, "0." ++ zeros);
    try expectFormat(f, 1, "1." ++ zeros);
    try expectFormatInt(f, 0, "0." ++ zeros);
    try expectFormatInt(f, 1, "1." ++ zeros);
}

test "an integer keeps every digit" {
    try expectFormatInt(.{}, std.math.maxInt(u64), "18,446,744,073,709,551,615");
    try expectFormatInt(.{}, std.math.maxInt(i128), "170,141,183,460,469,231,731,687,303,715,884,105,727");
    try expectFormatInt(.{}, std.math.minInt(i128), "-170,141,183,460,469,231,731,687,303,715,884,105,728");
    try expectFormatInt(
        .{ .pattern = .{ .positive_suffix = "%" }, .options = .{ .style = .percent, .use_grouping = false } },
        std.math.minInt(i128),
        "-17014118346046923173168730371588410572800%",
    );
}

test "a decimal is rounded and written as Intl does" {
    // Every expectation is what `Intl.NumberFormat("en")` makes of the text.
    const cases = [_]struct { []const u8, Options, []const u8 }{
        .{ "0.12345678901234567890", .{}, "0.123" },
        .{ "0.12345678901234567890", .{ .maximum_fraction_digits = 20 }, "0.1234567890123456789" },
        .{ "1.50", .{}, "1.5" },
        .{ "-0.0004", .{}, "-0" },
        .{ "1.005", .{ .maximum_fraction_digits = 2 }, "1.01" },
        .{ "0.0999", .{ .maximum_significant_digits = 2 }, "0.1" },
        .{ "0.0999", .{ .minimum_significant_digits = 2, .maximum_significant_digits = 2 }, "0.10" },
        .{ "99.96", .{ .maximum_significant_digits = 3 }, "100" },
        .{ "6.02214076e23", .{}, "602,214,076,000,000,000,000,000" },
        .{ "1234567890123456789012345.678", .{ .minimum_significant_digits = 2 }, "1,234,567,890,123,456,789,010,000" },
        .{ "1e-30", .{ .maximum_significant_digits = 3 }, "0.000000000000000000000000000001" },
    };
    for (cases) |case| {
        const text, const options, const expected = case;
        var buffer: [256]u8 = undefined;
        var w = std.Io.Writer.fixed(&buffer);
        try (Formatter{ .options = options }).formatDecimal(try .parse(text), &w);
        try testing.expectEqualStrings(expected, w.buffered());
    }

    const percent: Pattern = .{ .positive_suffix = "%" };
    for ([_]struct { []const u8, ?u8, []const u8 }{
        .{ "0.12345678901234567", 20, "12.345678901234567%" },
        .{ "0.995", null, "100%" },
    }) |case| {
        const text, const most, const expected = case;
        var buffer: [256]u8 = undefined;
        var w = std.Io.Writer.fixed(&buffer);
        try (Formatter{ .pattern = percent, .options = .{ .style = .percent, .maximum_fraction_digits = most } }).formatDecimal(try .parse(text), &w);
        try testing.expectEqualStrings(expected, w.buffered());
    }
}

/// `expectFormat` for an integer.
fn expectFormatInt(formatter: Formatter, value: i128, expected: []const u8) !void {
    var buffer: [256]u8 = undefined;
    var w = std.Io.Writer.fixed(&buffer);
    try formatter.formatInt(value, &w);
    try testing.expectEqualStrings(expected, w.buffered());
}

test "the default is three places at most and none at least" {
    const f: Formatter = .{};
    try expectFormat(f, 1, "1");
    try expectFormat(f, 1.5, "1.5");
    try expectFormat(f, 1.23456, "1.235");
    try expectFormat(f, 0, "0");
}

test "groups every three digits, and not before there are four" {
    const f: Formatter = .{};
    try expectFormat(f, 999, "999");
    try expectFormat(f, 1000, "1,000");
    try expectFormat(f, 1234567, "1,234,567");
    try expectFormat(f, -1234567.5, "-1,234,567.5");
}

test "grouping can be switched off" {
    const f: Formatter = .{ .options = .{ .use_grouping = false } };
    try expectFormat(f, 1234567, "1234567");
}

test "a locale may need more digits before it groups at all" {
    // Polish writes 1000 without a separator and 10 000 with one.
    const f: Formatter = .{
        .symbols = .{ .group = "\u{00A0}" },
        .pattern = .{ .minimum_grouping_digits = 2 },
    };
    try expectFormat(f, 1000, "1000");
    try expectFormat(f, 10000, "10\u{00A0}000");
}

test "Indian grouping takes three digits and then two" {
    const f: Formatter = .{ .pattern = .{ .primary_grouping = 3, .secondary_grouping = 2 } };
    try expectFormat(f, 1234567, "12,34,567");
    try expectFormat(f, 100000, "1,00,000");
    try expectFormat(f, 1000, "1,000");
}

test "fraction digits are a floor and a ceiling" {
    try expectFormat(.{ .options = .{ .minimum_fraction_digits = 2 } }, 1, "1.00");
    try expectFormat(.{ .options = .{ .maximum_fraction_digits = 2 } }, 1.239, "1.24");
    try expectFormat(.{ .options = .{ .maximum_fraction_digits = 0 } }, 1.5, "2");
    // A floor above the ceiling: the floor wins.
    try expectFormat(
        .{ .options = .{ .minimum_fraction_digits = 3, .maximum_fraction_digits = 1 } },
        1.23456,
        "1.235",
    );
}

test "rounding matches Intl, which rounds the number as written" {
    // Each of these was checked against `Intl.NumberFormat` in V8. The value
    // stored for 1.005 is a shade under it, so rounding *that* would give
    // 1.00 -- but the shortest form that reads back as the same double is
    // "1.005", and rounding that is what ICU, and this, do.
    try expectFormat(.{ .options = .{ .maximum_fraction_digits = 2 } }, 1.005, "1.01");
    try expectFormat(.{ .options = .{ .maximum_fraction_digits = 2 } }, 2.675, "2.68");
    // 0.125 is exact in binary, and a half rounds away from zero.
    try expectFormat(.{ .options = .{ .maximum_fraction_digits = 2 } }, 0.125, "0.13");
}

test "integer digits can be padded to a minimum" {
    try expectFormat(.{ .options = .{ .minimum_integer_digits = 3 } }, 7, "007");
    try expectFormat(.{ .options = .{ .minimum_integer_digits = 2 } }, 1234, "1,234");
}

test "significant digits take over from fraction digits" {
    try expectFormat(.{ .options = .{ .maximum_significant_digits = 3 } }, 123456, "123,000");
    try expectFormat(.{ .options = .{ .maximum_significant_digits = 3 } }, 1.23456, "1.23");
    try expectFormat(.{ .options = .{ .maximum_significant_digits = 3 } }, 0.000123456, "0.000123");
    try expectFormat(.{ .options = .{ .minimum_significant_digits = 5 } }, 1.5, "1.5000");
    try expectFormat(.{ .options = .{ .minimum_significant_digits = 3 } }, 0, "0.00");
}

test "asking for no significant figures still gives a number" {
    // Not a legal request -- ECMA-402 wants 1 to 21 -- but a translator can
    // type it, so it has to mean something rather than crash.
    try expectFormat(.{ .options = .{ .minimum_significant_digits = 0 } }, 1234.5, "1,234.5");
    try expectFormat(.{ .options = .{ .maximum_significant_digits = 0 } }, 1234.5, "1,000");
    try expectFormat(.{ .options = .{
        .minimum_significant_digits = 0,
        .maximum_significant_digits = 0,
    } }, 1234.5, "1,000");
}

test "a percentage is scaled and given its sign" {
    const f: Formatter = .{
        .pattern = .{ .positive_suffix = "%" },
        .options = .{ .style = .percent },
    };
    try expectFormat(f, 0.25, "25%");
    try expectFormat(f, 1, "100%");
    // Whole percent by default, however many places the value has.
    try expectFormat(f, 0.1234, "12%");
}

test "an affix keeps the characters around its sign" {
    // Most of Europe writes a non-breaking space before the percent sign, and
    // it is part of the pattern rather than part of the number. Checked
    // against `Intl`, which gives "25 %" for each of these.
    const f: Formatter = .{
        .pattern = .{ .positive_suffix = "\u{00A0}%" },
        .options = .{ .style = .percent },
    };
    try expectFormat(f, 0.25, "25\u{00A0}%");

    // The same trap in the other direction: a currency symbol that happens to
    // begin with the same byte must not be eaten either.
    const pound: Formatter = .{
        .pattern = .{ .positive_prefix = "\u{00A4}" },
        .options = .{ .style = .currency, .currency_text = "£" },
    };
    try expectFormat(pound, 5, "£5.00");
}

test "a currency amount takes the currency's own number of places" {
    const euro: Formatter = .{
        .pattern = .{ .positive_prefix = "¤" },
        .options = .{ .style = .currency, .currency_text = "€", .currency_digits = 2 },
    };
    try expectFormat(euro, 1234.5, "€1,234.50");

    const yen: Formatter = .{
        .pattern = .{ .positive_prefix = "¤" },
        .options = .{ .style = .currency, .currency_text = "¥", .currency_digits = 0 },
    };
    try expectFormat(yen, 1234.5, "¥1,235");
}

test "a pattern with no negative form gets the minus sign in front" {
    const f: Formatter = .{ .pattern = .{ .positive_prefix = "¤" }, .options = .{
        .style = .currency,
        .currency_text = "$",
    } };
    try expectFormat(f, -5, "-$5.00");
}

test "a pattern may put the negative sign elsewhere" {
    // Several locales bracket a negative amount rather than signing it.
    const f: Formatter = .{ .pattern = .{
        .positive_prefix = "¤",
        .negative_prefix = "(¤",
        .negative_suffix = ")",
    }, .options = .{ .style = .currency, .currency_text = "$" } };
    try expectFormat(f, -5, "($5.00)");
    try expectFormat(f, 5, "$5.00");
}

test "the locale's own digits are used" {
    const f: Formatter = .{ .symbols = .{
        .digits = "٠١٢٣٤٥٦٧٨٩",
        .decimal = "٫",
        .group = "٬",
    } };
    try expectFormat(f, 1234.5, "١٬٢٣٤٫٥");
}

test "not a number, and the infinities" {
    const f: Formatter = .{};
    try expectFormat(f, std.math.nan(f64), "NaN");
    try expectFormat(f, std.math.inf(f64), "∞");
    try expectFormat(f, -std.math.inf(f64), "-∞");
}

test "negative zero keeps its sign" {
    try expectFormat(.{}, -0.0, "-0");
}
