// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Every type `include/fluent.h` declares, as Zig sees it.
//!
//! Kept apart from `c.zig`, which holds the functions, for one reason: this
//! file needs nothing but `std`, so it can be compiled for any target on its
//! own. `zig build test-abi` does exactly that, for several targets at once,
//! to record each type's layout -- see `tools/abi_manifest.zig` -- and it
//! would be compiling the whole library for each of them otherwise.
//!
//! `type_decls` lists them all by their C names. The header parity test in
//! `c.zig` holds each one against what `translate-c` makes of the header, and
//! fails on any type the header has that the list does not; the manifest is
//! written from the same list.

const std = @import("std");

/// Room for a language tag and its NUL, matching `FLUENT_TAG_MAX`.
pub const tag_max = 13;

/// `fluent_tag`: a language tag and its NUL, laid out for C.
pub const Tag = extern struct {
    text: [tag_max]u8,

    /// The empty tag, which the header defines as "this was not set".
    pub const unset: Tag = .{ .text = @splat(0) };
};

/// `fluent_direction`: which way a locale's script runs.
pub const Direction = enum(c_int) { ltr = 0, rtl = 1, _ };

/// `fluent_categories`: one tag per formatting category.
pub const Categories = extern struct {
    messages: Tag,
    numeric: Tag,
    time: Tag,
    monetary: Tag,
};

// Every enum C hands in is non-exhaustive, because C's is an `int` and a
// caller may pass anything that fits in one. Whatever reads one names the
// values it knows and falls back to a default rather than trapping.

/// `fluent_error_kind`.
pub const ErrorKind = enum(c_int) {
    parse = 0,
    duplicate_message = 1,
    duplicate_term = 2,
    unknown_variable = 3,
    unknown_message = 4,
    unknown_term = 5,
    unknown_attribute = 6,
    unknown_function = 7,
    missing_value = 8,
    cyclic_reference = 9,
    too_many_placeables = 10,
    invalid_argument = 11,
    _,
};

pub const CErrors = opaque {};
pub const CArgs = opaque {};
pub const CBundle = opaque {};

pub const NumberStyle = enum(c_int) { decimal = 0, percent = 1, currency = 2, _ };
pub const CurrencyDisplay = enum(c_int) { symbol = 0, narrow_symbol = 1, code = 2, name = 3, _ };
pub const PluralKind = enum(c_int) { cardinal = 0, ordinal = 1, _ };

/// `fluent_number_options`, a sized struct; see "sized structs" in `c.zig`.
pub const NumberOptions = extern struct {
    size: usize,
    style: NumberStyle,
    minimum_integer_digits: i16,
    minimum_fraction_digits: i16,
    maximum_fraction_digits: i16,
    minimum_significant_digits: i16,
    maximum_significant_digits: i16,
    use_grouping: bool,
    currency: ?[*:0]const u8,
    currency_display: CurrencyDisplay,
    currency_text: ?[*:0]const u8,
    currency_digits: i16,
    plural_kind: PluralKind,

    /// Where the members of the first sized version end. A caller's `size`
    /// below this did not come from `fluent_number_options_init`. Members
    /// added later go after `plural_kind`, so this never moves.
    pub const base_size = @offsetOf(NumberOptions, "plural_kind") + @sizeOf(PluralKind);

    pub const default: NumberOptions = .{
        .size = @sizeOf(NumberOptions),
        .style = .decimal,
        .minimum_integer_digits = -1,
        .minimum_fraction_digits = -1,
        .maximum_fraction_digits = -1,
        .minimum_significant_digits = -1,
        .maximum_significant_digits = -1,
        .use_grouping = true,
        .currency = null,
        .currency_display = .symbol,
        .currency_text = null,
        .currency_digits = -1,
        .plural_kind = .cardinal,
    };
};

pub const DateStyle = enum(c_int) { unset = 0, full = 1, long = 2, medium = 3, short = 4, _ };
pub const Width = enum(c_int) { unset = 0, narrow = 1, short = 2, long = 3, _ };
pub const Numeric = enum(c_int) { unset = 0, numeric = 1, two_digit = 2, _ };
pub const MonthWidth = enum(c_int) { unset = 0, numeric = 1, two_digit = 2, narrow = 3, short = 4, long = 5, _ };
pub const ZoneName = enum(c_int) { unset = 0, short = 1, long = 2, short_offset = 3, long_offset = 4, _ };

/// `fluent_datetime_options`, a sized struct like `NumberOptions`.
pub const DateTimeOptions = extern struct {
    size: usize,
    date_style: DateStyle,
    time_style: DateStyle,
    weekday: Width,
    era: Width,
    year: Numeric,
    month: MonthWidth,
    day: Numeric,
    hour: Numeric,
    minute: Numeric,
    second: Numeric,
    fractional_second_digits: i16,
    day_period: Width,
    hour12: i8,
    time_zone_name: ZoneName,

    /// As `NumberOptions.base_size`.
    pub const base_size = @offsetOf(DateTimeOptions, "time_zone_name") + @sizeOf(ZoneName);

    pub const default: DateTimeOptions = .{
        .size = @sizeOf(DateTimeOptions),
        .date_style = .unset,
        .time_style = .unset,
        .weekday = .unset,
        .era = .unset,
        .year = .unset,
        .month = .unset,
        .day = .unset,
        .hour = .unset,
        .minute = .unset,
        .second = .unset,
        .fractional_second_digits = -1,
        .day_period = .unset,
        .hour12 = -1,
        .time_zone_name = .unset,
    };
};

/// One type the header declares.
pub const TypeDecl = struct {
    /// Its name in `fluent.h`.
    c: []const u8,
    zig: type,
    /// For an enum, what every constant's name starts with: `FLUENT_ERROR_`
    /// for `FLUENT_ERROR_PARSE`. The constant for a Zig tag is this followed
    /// by the tag in upper case, with `two_digit` spelled `2_DIGIT`.
    prefix: []const u8 = "",
    /// For an enum, its INT_MAX sentinel.
    sentinel: []const u8 = "",
    /// Whether the struct begins with `size_t size` and may grow at its end.
    sized: bool = false,
};

/// Every type in `fluent.h`. A new one goes here, or the parity test fails.
pub const type_decls = [_]TypeDecl{
    .{ .c = "fluent_tag", .zig = Tag },
    .{ .c = "fluent_direction", .zig = Direction, .prefix = "FLUENT_DIRECTION_", .sentinel = "FLUENT_DIRECTION_MAX_VALUE" },
    .{ .c = "fluent_categories", .zig = Categories },
    .{ .c = "fluent_error_kind", .zig = ErrorKind, .prefix = "FLUENT_ERROR_", .sentinel = "FLUENT_ERROR_MAX_VALUE" },
    .{ .c = "fluent_errors", .zig = CErrors },
    .{ .c = "fluent_number_style", .zig = NumberStyle, .prefix = "FLUENT_NUMBER_", .sentinel = "FLUENT_NUMBER_STYLE_MAX_VALUE" },
    .{ .c = "fluent_currency_display", .zig = CurrencyDisplay, .prefix = "FLUENT_CURRENCY_", .sentinel = "FLUENT_CURRENCY_MAX_VALUE" },
    .{ .c = "fluent_plural_kind", .zig = PluralKind, .prefix = "FLUENT_PLURAL_", .sentinel = "FLUENT_PLURAL_MAX_VALUE" },
    .{ .c = "fluent_number_options", .zig = NumberOptions, .sized = true },
    .{ .c = "fluent_date_style", .zig = DateStyle, .prefix = "FLUENT_DATE_STYLE_", .sentinel = "FLUENT_DATE_STYLE_MAX_VALUE" },
    .{ .c = "fluent_width", .zig = Width, .prefix = "FLUENT_WIDTH_", .sentinel = "FLUENT_WIDTH_MAX_VALUE" },
    .{ .c = "fluent_numeric", .zig = Numeric, .prefix = "FLUENT_NUMERIC_", .sentinel = "FLUENT_NUMERIC_MAX_VALUE" },
    .{ .c = "fluent_month_width", .zig = MonthWidth, .prefix = "FLUENT_MONTH_", .sentinel = "FLUENT_MONTH_MAX_VALUE" },
    .{ .c = "fluent_zone_name", .zig = ZoneName, .prefix = "FLUENT_ZONE_NAME_", .sentinel = "FLUENT_ZONE_NAME_MAX_VALUE" },
    .{ .c = "fluent_datetime_options", .zig = DateTimeOptions, .sized = true },
    .{ .c = "fluent_args", .zig = CArgs },
    .{ .c = "fluent_bundle", .zig = CBundle },
};

/// The header's name for an enum tag: `FLUENT_NUMERIC_` and `two_digit`
/// make `FLUENT_NUMERIC_2_DIGIT`. Written into `buffer`.
pub fn constantName(buffer: []u8, prefix: []const u8, tag: []const u8) []const u8 {
    const name = if (std.mem.eql(u8, tag, "two_digit")) "2_digit" else tag;
    @memcpy(buffer[0..prefix.len], prefix);
    for (name, buffer[prefix.len..][0..name.len]) |c, *out| out.* = std.ascii.toUpper(c);
    return buffer[0 .. prefix.len + name.len];
}

/// Describe every type in `type_decls` as JSON: the layout a program
/// compiled against `fluent.h` for the current target depends on. What
/// `zig build test-abi` compares between releases.
pub fn writeManifest(w: *std.Io.Writer) std.Io.Writer.Error!void {
    const target = @import("builtin").target;
    try w.print("{{\n  \"pointer_size\": {d},\n  \"endian\": \"{t}\",\n  \"types\": {{", .{ @sizeOf(usize), target.cpu.arch.endian() });
    inline for (type_decls, 0..) |decl, i| {
        if (i != 0) try w.writeAll(",");
        try w.print("\n    \"{s}\": {{", .{decl.c});
        switch (@typeInfo(decl.zig)) {
            .@"struct" => |info| {
                try w.print(" \"kind\": \"struct\", \"sized\": {}, \"size\": {d}, \"align\": {d}, \"fields\": [", .{ decl.sized, @sizeOf(decl.zig), @alignOf(decl.zig) });
                inline for (info.field_names, info.field_types, 0..) |name, Field, j| {
                    if (j != 0) try w.writeAll(",");
                    try w.print("\n      {{ \"name\": \"{s}\", \"offset\": {d}, \"size\": {d} }}", .{ name, @offsetOf(decl.zig, name), @sizeOf(Field) });
                }
                try w.writeAll(" ] }");
            },
            .@"enum" => |info| {
                try w.print(" \"kind\": \"enum\", \"size\": {d}, \"values\": {{", .{@sizeOf(decl.zig)});
                inline for (info.field_names, info.field_values, 0..) |name, value, j| {
                    if (j != 0) try w.writeAll(",");
                    var buffer: [64]u8 = undefined;
                    try w.print("\n      \"{s}\": {d}", .{ constantName(&buffer, decl.prefix, name), value });
                }
                try w.writeAll(" } }");
            },
            .@"opaque" => try w.writeAll(" \"kind\": \"opaque\" }"),
            else => @compileError(decl.c ++ ": not a struct, an enum or an opaque handle"),
        }
    }
    try w.writeAll("\n  }\n}\n");
}
