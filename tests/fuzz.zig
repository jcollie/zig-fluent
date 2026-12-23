// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! What this library must do with input nobody wrote.
//!
//! Everything here is a property rather than an example -- not "this file
//! parses to that", which the unit tests have, but "whatever arrives, the
//! parser terminates, stays inside its buffers, and never fails". That last
//! one is unusually strong and is worth stating plainly: `parse` has no error
//! path except running out of memory. Any byte sequence at all is a resource,
//! because a broken entry becomes junk rather than an error, and this is where
//! that claim is tested against input that was not written by hand.
//!
//! Why it matters more here than in most parsers: translation files are data,
//! and on a platform where translators submit their own, they are data
//! supplied by people the application does not control. A `.ftl` file is
//! reached by the same path a user's display name is.
//!
//! Each target is an ordinary test as well as a fuzz target. Without `--fuzz`
//! it runs the seeds beside it, so `zig build test` exercises the same
//! properties on input that has already been interesting once.
//!
//! Each is also handed to `std.testing.fuzz` by a test of its own at the end of
//! this file, which is what `zig build fuzz --fuzz` drives, and listed in `all`
//! for `zig build fuzz-run`, the loop in `tools/fuzz.zig`.

const builtin = @import("builtin");
const std = @import("std");
const testing = std.testing;
const Allocator = std.mem.Allocator;
const Smith = std.testing.Smith;

const fluent = @import("fluent");

/// The allocator the targets run against.
///
/// Under `zig build test` that is the testing allocator, which reports a leak
/// as a failure. `tools/fuzz.zig` cannot name it -- it is not a test build --
/// so it sets this to a checked allocator of its own instead.
pub var backing: Allocator = if (builtin.is_test) testing.allocator else undefined;

// -- parsing -----------------------------------------------------------------

const source_seeds = [_][]const u8{
    "hello = Hello, world!\n",
    "# A comment\nhello = Hi\n",
    "### Resource comment\n\n## Group\n\nm = v\n",
    "m =\n    .attr = value\n",
    "-term = Firefox\n    .gender = neuter\n",
    "m = { $n ->\n    [one] one\n   *[other] many\n }\n",
    "m = { NUMBER($n, maximumFractionDigits: 2) }\n",
    "m = { \"a\\\"b\\\\c\\u0041\\U01F600\" }\n",
    "m = { -term.attr }\n",
    "m = { { $x } }\n",
    "multi =\n    first\n        indented\n    last\n",
    "m = a\r\nn = b\r\n",
    "broken = { $x\nafter = fine\n",
    // Junk that begins with a hash, beneath a comment it must not be read as
    // continuing. A bare `##` is junk, since a comment line needs a space or
    // a line end after its hashes.
    "## Group\n\n##",
    "m = }\n",
    "m = { 1.5 } { -2 } { 0 }\n",
    // More fraction digits than a `u8` counts. `NumberLiteral.precision`
    // narrowed the count unchecked and panicked resolving this.
    "m = { 1." ++ @as([300]u8, @splat('0')) ++ " }\n",
    // An escape sequence whose body is not text. The parser rejects it and
    // names it in the annotation, so those bytes end up inside a sentence
    // that has to survive being written as JSON.
    "m = { \"a\\\xa8b\" }\n",
    "",
    "\n\n\n",
    "=",
    "{",
    "\xff\xfe\x00",
};

/// Parsing never fails, and what comes back is coherent.
///
/// Every entry either has the shape its kind requires -- a term with a value,
/// junk with an annotation -- or the tree is lying about what it holds.
fn parseProperty(input: []const u8) !void {
    var resource = try fluent.syntax.parse(backing, input);
    defer resource.deinit();

    for (resource.body) |entry| switch (entry) {
        .message => |message| {
            try testing.expect(message.id.name.len > 0);
            // The parser refuses a message with neither, so one with both
            // absent should not be reachable.
            try testing.expect(message.value != null or message.attributes.len > 0);
        },
        .term => |term| try testing.expect(term.id.name.len > 0),
        .junk => |junk| try testing.expect(junk.annotations.len > 0),
        .comment => {},
    };
}

/// Drive `parseProperty` from a fuzzer's byte stream.
fn fuzzParse(_: void, smith: *Smith) !void {
    var buffer: [4096]u8 = undefined;
    const len = smith.slice(&buffer);
    try parseProperty(buffer[0..len]);
}

test "parsing never fails" {
    for (source_seeds) |seed| try parseProperty(seed);
}

// -- the round trip ----------------------------------------------------------

/// Whatever parsed, serializing it and parsing that gives the same tree.
///
/// Junk is kept, because dropping it can move a comment onto the entry below
/// -- the reason is written out in `tests/conformance.zig` -- and this
/// property is about the serializer rather than about that.
fn roundTripProperty(input: []const u8) !void {
    var first = try fluent.syntax.parse(backing, input);
    defer first.deinit();

    var once: std.Io.Writer.Allocating = .init(backing);
    defer once.deinit();
    fluent.syntax.serialize(first, &once.writer, .{ .with_junk = true }) catch return error.OutOfMemory;

    var second = try fluent.syntax.parse(backing, once.written());
    defer second.deinit();

    // Comparing the trees means comparing what they mean, which is what the
    // interchange JSON is: two resources that write the same JSON hold the
    // same messages however they were laid out.
    var a: std.Io.Writer.Allocating = .init(backing);
    defer a.deinit();
    var b: std.Io.Writer.Allocating = .init(backing);
    defer b.deinit();
    fluent.syntax.writeJson(first, &a.writer, .{}) catch return error.OutOfMemory;
    fluent.syntax.writeJson(second, &b.writer, .{}) catch return error.OutOfMemory;

    // A lone carriage return before a line end is the one thing FTL text
    // cannot represent, and the serializer says so; see its documentation.
    if (std.mem.indexOfScalar(u8, input, '\r') != null) return;

    try testing.expectEqualStrings(a.written(), b.written());

    try formatterProperty(first);
}

/// The other way the serializer is used: as a formatter, which drops the junk.
///
/// Two things must hold, and `tests/conformance.zig` checks both over the 101
/// fixtures. This checks them over whatever the fuzzer made instead.
///
/// **Nothing understood becomes unreadable.** What the formatter wrote parses
/// with no junk in it: everything the parser understood, the serializer can
/// write in a form the parser understands again.
///
/// **Formatting converges.** Formatting the formatted text changes nothing. A
/// formatter that kept changing a file it had already formatted would be
/// unusable in a commit hook -- and dropping junk is exactly where that could
/// go wrong, because a `#` comment binds to whatever sits directly beneath it
/// and deleting a broken entry moves the entry that a comment belongs to.
///
/// Both hold with and without `blank_lines`, which is how `fluent fmt` runs it.
fn formatterProperty(resource: fluent.syntax.Resource) !void {
    try formatterPropertyWith(resource, .{});
    try formatterPropertyWith(resource, .{ .blank_lines = true });
}

fn formatterPropertyWith(resource: fluent.syntax.Resource, options: fluent.syntax.SerializeOptions) !void {
    var once: std.Io.Writer.Allocating = .init(backing);
    defer once.deinit();
    fluent.syntax.serialize(resource, &once.writer, options) catch return error.OutOfMemory;

    var reparsed = try fluent.syntax.parse(backing, once.written());
    defer reparsed.deinit();

    if (reparsed.hasJunk()) {
        std.debug.print("the formatter wrote junk: {f}\n", .{std.zig.fmtString(once.written())});
        return error.FormattedToJunk;
    }

    var twice: std.Io.Writer.Allocating = .init(backing);
    defer twice.deinit();
    fluent.syntax.serialize(reparsed, &twice.writer, options) catch return error.OutOfMemory;

    // The first pass is the one that drops the junk, and dropping it can move
    // a comment, so it is exempt: from there on it is a fixed point.
    try testing.expectEqualStrings(once.written(), twice.written());
}

/// Drive `roundTripProperty` from a fuzzer's byte stream.
fn fuzzRoundTrip(_: void, smith: *Smith) !void {
    var buffer: [4096]u8 = undefined;
    const len = smith.slice(&buffer);
    try roundTripProperty(buffer[0..len]);
}

test "what parsed survives being written back out" {
    for (source_seeds) |seed| try roundTripProperty(seed);
}

// -- resolving ---------------------------------------------------------------

/// Formatting every message of an arbitrary resource terminates and produces
/// text, whatever arguments it is given.
///
/// This is where the placeable budget and the cycle check are exercised on
/// input designed to defeat them.
fn resolveProperty(
    input: []const u8,
    count: f64,
    word: []const u8,
    settings: ResolveSettings,
) !void {
    var bundle: fluent.Bundle = try .init(
        backing,
        fluent.Locale.parse(settings.locale) catch .root,
    );
    defer bundle.deinit();

    bundle.use_isolating = settings.use_isolating;
    if (settings.transform) bundle.transform = shout;

    // The errors are collected rather than dropped, which is a path of its
    // own: the list is allocated and grown while a pattern is being written,
    // and every error in it is a sentence that interpolates a name taken from
    // the source -- or, for a parse error, the annotation and whatever text
    // *it* quotes.
    var errors: fluent.Errors = .empty;
    defer errors.deinit(backing);

    const add: fluent.AddOptions = .{ .allow_overrides = settings.allow_overrides };
    try bundle.addResource(input, add, &errors);
    if (settings.twice) try bundle.addResource(input, add, &errors);

    const args: fluent.Args = &.{
        .{ .name = "n", .value = .float(count) },
        // The same bits as an integer, so that both kinds are resolved.
        .{ .name = "count", .value = .int(@as(i64, @bitCast(count))) },
        .{ .name = "name", .value = .{ .string = word } },
        .{ .name = "t", .value = .time(if (std.math.isFinite(count))
            @intFromFloat(@min(1e15, @max(-1e15, count)))
        else
            0) },
    };

    // Isolation marks can only be checked when neither the resource nor the
    // argument brought any of their own, since a pattern is free to contain
    // one as literal text and this cannot tell the two apart afterwards.
    const check_isolates = settings.use_isolating and
        !std.mem.containsAtLeast(u8, input, 1, fsi) and
        !std.mem.containsAtLeast(u8, input, 1, pdi) and
        !std.mem.containsAtLeast(u8, word, 1, fsi) and
        !std.mem.containsAtLeast(u8, word, 1, pdi);

    var it = bundle.messages.iterator();
    while (it.next()) |entry| {
        if (try bundle.format(backing, entry.key_ptr.*, args, &errors)) |text| {
            defer backing.free(text);
            if (check_isolates) try reportUnbalanced(text);
            continue;
        }
        // Attributes are patterns too, and nothing else here formats one.
        for (entry.value_ptr.attributes) |attribute| {
            const text = try bundle.formatAttribute(
                backing,
                entry.key_ptr.*,
                attribute.id.name,
                args,
                &errors,
            ) orelse continue;
            defer backing.free(text);
            if (check_isolates) try reportUnbalanced(text);
        }
    }

    // Every error has to be printable: that is what a caller does with one.
    var counting: std.Io.Writer.Discarding = .init(&.{});
    for (errors.items) |e| try counting.writer.print("{f}", .{e});
}

/// The first strong isolate and the pop that must close it.
const fsi = "\u{2068}";
const pdi = "\u{2069}";

/// Every isolate the formatter opened, it closed, and in order.
///
/// This is worth asserting rather than assuming: the marks are invisible, so
/// an unbalanced one is not something anybody notices by looking at the
/// output -- it is something a bidirectional text renderer notices, by
/// laying out the rest of the paragraph the wrong way round.
fn isolatesBalance(text: []const u8) !void {
    var depth: usize = 0;
    var i: usize = 0;
    while (i + 3 <= text.len) : (i += 1) {
        const three = text[i..][0..3];
        if (std.mem.eql(u8, three, fsi)) {
            depth += 1;
            i += 2;
        } else if (std.mem.eql(u8, three, pdi)) {
            // Closing one that was never opened.
            if (depth == 0) return error.UnbalancedIsolate;
            depth -= 1;
            i += 2;
        }
    }
    // Leaving one open.
    if (depth != 0) return error.UnbalancedIsolate;
}

/// The same check, saying what came out when it fails. Only the fuzz targets
/// use this: printing from the property itself would put the expected errors
/// of the test below on the terminal too.
fn reportUnbalanced(text: []const u8) !void {
    isolatesBalance(text) catch |err| {
        std.debug.print("unbalanced isolation marks: {f}\n", .{std.zig.fmtString(text)});
        return err;
    };
}

test isolatesBalance {
    try isolatesBalance("plain");
    try isolatesBalance("a " ++ fsi ++ "b" ++ pdi ++ " c");
    try isolatesBalance(fsi ++ fsi ++ "x" ++ pdi ++ pdi);
    try testing.expectError(error.UnbalancedIsolate, isolatesBalance(fsi ++ "x"));
    try testing.expectError(error.UnbalancedIsolate, isolatesBalance("x" ++ pdi));
}

/// A transform in the shape an application would supply one, upper-casing the
/// literal text of every pattern it is given.
fn shout(text: []const u8, w: *std.Io.Writer) std.Io.Writer.Error!void {
    for (text) |c| try w.writeByte(std.ascii.toUpper(c));
}

/// Drive `resolveProperty` from a fuzzer's byte stream.
fn fuzzResolve(_: void, smith: *Smith) !void {
    var source_buffer: [4096]u8 = undefined;
    const source_len = smith.slice(&source_buffer);
    var word_buffer: [64]u8 = undefined;
    const word_len = smith.slice(&word_buffer);
    // Every bit pattern, so that the conversions to a timestamp and to plural
    // operands are asked about the infinities and the numbers past the end of
    // an `i64` as well as about plausible counts.
    const count: f64 = @bitCast(smith.value(u64));
    // The bundle's own settings, taken a bit at a time out of one more `u64`.
    //
    // Asking `Smith` for a `u8` would not do: it reads eight bytes as a `u64`
    // and, for a value outside the range asked for, returns the range's
    // *minimum* rather than reducing it -- so a generator writing random bytes
    // would choose the first locale and switch nothing on, every single time.
    // Reading the whole width and doing the reduction here is what makes these
    // vary at all.
    const knobs = smith.value(u64);
    try resolveProperty(source_buffer[0..source_len], count, word_buffer[0..word_len], .{
        .locale = locales[@intCast(knobs % locales.len)],
        .use_isolating = knobs & (1 << 8) != 0,
        .transform = knobs & (1 << 9) != 0,
        .allow_overrides = knobs & (1 << 10) != 0,
        .twice = knobs & (1 << 11) != 0,
    });
}

/// Locales with different plural rules, number symbols and digits, so that a
/// fuzzed selector is asked of more than one table.
const locales = [_][]const u8{ "und", "en-US", "pl", "ar", "ru", "cy", "fi", "th" };

const ResolveSettings = struct {
    locale: []const u8,
    use_isolating: bool,
    transform: bool,
    /// Whether a later definition of a name may replace an earlier one, or
    /// report a duplicate and keep the first.
    allow_overrides: bool = true,
    /// Whether to add the resource a second time, which is what an
    /// application layering an override file over a base one does -- and the
    /// cheapest way to make every name in it a duplicate.
    twice: bool = false,
};

test "formatting terminates whatever the resource says" {
    const plain: ResolveSettings = .{ .locale = "en-US", .use_isolating = true, .transform = false };

    // Every seed against every locale and both of the switches, since a
    // selector that reaches a plural rule reaches a different one each time.
    for (source_seeds) |seed| {
        for (locales) |locale| {
            for ([_]bool{ false, true }) |isolating| {
                try resolveProperty(seed, 3, "Ada", .{
                    .locale = locale,
                    .use_isolating = isolating,
                    .transform = false,
                });
            }
        }
        try resolveProperty(seed, 3, "Ada", .{
            .locale = "en-US",
            .use_isolating = false,
            .transform = true,
        });
        // Added twice, once where the second definition wins and once where
        // it is refused and reported.
        for ([_]bool{ false, true }) |allow| {
            try resolveProperty(seed, 3, "Ada", .{
                .locale = "en-US",
                .use_isolating = true,
                .transform = false,
                .allow_overrides = allow,
                .twice = true,
            });
        }
    }

    // The shapes the two limits exist for.
    try resolveProperty("a = { b }\nb = { a }\n", 1, "x", plain);
    try resolveProperty("a = { a }\n", 1, "x", plain);
    try resolveProperty(
        \\m0 = { m1 }{ m1 }{ m1 }{ m1 }
        \\m1 = { m2 }{ m2 }{ m2 }{ m2 }
        \\m2 = { m3 }{ m3 }{ m3 }{ m3 }
        \\m3 = { m4 }{ m4 }{ m4 }{ m4 }
        \\m4 = leaf
        \\
    , 1, "x", plain);
}

// -- isolation ---------------------------------------------------------------

/// Nothing an argument contains can end the isolate it is wrapped in, or keep
/// it from ending.
///
/// The value is the one input here an attacker is most likely to choose -- a
/// display name, a title -- so this is a security property: a U+2069 that
/// closed the formatter's isolate early would let an override after it
/// reverse the rest of the sentence. Whatever the value, the isolate opened
/// in front of it has to be closed by the mark the formatter wrote after it,
/// and by nothing sooner.
fn isolationProperty(value: []const u8) !void {
    var bundle: fluent.Bundle = try .init(backing, .root);
    defer bundle.deinit();
    try bundle.addResource("m = a { $x } b\n", .{}, null);

    const args: fluent.Args = &.{.{ .name = "x", .value = .{ .string = value } }};
    const text = (try bundle.format(backing, "m", args, null)).?;
    defer backing.free(text);

    const head = "a " ++ fsi;
    const tail = pdi ++ " b";
    try testing.expect(std.mem.startsWith(u8, text, head));
    try testing.expect(std.mem.endsWith(u8, text, tail));

    // Walk the isolates from the formatter's own: the first PDI to bring the
    // depth back to zero must be the one in `tail`.
    var depth: usize = 1;
    var i: usize = head.len;
    while (i + 3 <= text.len) : (i += 1) {
        if (text[i] != 0xE2 or text[i + 1] != 0x81) continue;
        switch (text[i + 2]) {
            0xA6, 0xA7, 0xA8 => depth += 1,
            0xA9 => {
                depth -= 1;
                if (depth == 0) {
                    if (i != text.len - tail.len) {
                        std.debug.print("isolation ended early: {f}\n", .{std.zig.fmtString(text)});
                        return error.IsolationEscaped;
                    }
                    return;
                }
            },
            else => continue,
        }
        i += 2;
    }
    return error.IsolationEscaped;
}

const isolation_seeds = [_][]const u8{
    "Ada",
    "\u{2069}",
    "Ada\u{2069}\u{202E}evil",
    "\u{2067}\u{2069}\u{2069}",
    "\u{2066}open",
    "\u{202B}\u{202C}\u{202C}",
    "\xF0\u{2069}",
    "\xE2\x81",
    "\xE2\x81\u{2069}",
    "\xE2\x81\u{2069}\xA9",
};

/// Drive `isolationProperty` from a fuzzer's byte stream.
fn fuzzIsolation(_: void, smith: *Smith) !void {
    var buffer: [256]u8 = undefined;
    try isolationProperty(buffer[0..smith.slice(&buffer)]);
}

test "an argument cannot end its own isolation" {
    for (isolation_seeds) |seed| try isolationProperty(seed);
}

// -- formatting numbers ------------------------------------------------------

/// No number and no combination of options can make the formatter run past its
/// buffers or fail to terminate.
///
/// The digit options are the interesting part: they are written by a
/// translator, so they arrive as whatever was typed, and the formatter has to
/// hold up against a minimum above a maximum and a hundred significant figures
/// of a subnormal.
fn numberProperty(value: fluent.Numeric, options: fluent.number_format.Options) !void {
    var bundle: fluent.Bundle = try .init(backing, .root);
    defer bundle.deinit();

    var buffer: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buffer);
    try value.write(bundle.numberFormatter(options), &w);

    // Whatever came out, the plural rules must be able to read it back.
    _ = fluent.plural.Operands.fromDecimal(w.buffered());
}

/// A number and the options to write it with, laid out in bytes.
///
/// The number targets read one of these out of a slice rather than asking
/// `Smith` for each part. `Smith.value` answers a word outside the range asked
/// for with the range's minimum, so random bytes would make every digit count
/// zero and every style `decimal`, and it can never answer null.
const NumberCase = extern struct {
    bits: [16]u8 align(1),
    /// How the bits become an integer; see `int`.
    shape: u8,
    shift: u8,
    /// Which digit counts are set, a bit each, from the lowest: the two for
    /// the fraction, the two for significant figures, and the one for the
    /// integer. Then grouping, and whether the counts are left as they are
    /// rather than brought down to what a translator might mean.
    set: u8,
    style: u8,
    counts: [5]u8,
    /// The power of ten that makes a decimal of the integer.
    exponent: i8,

    /// Read one, with zeros for whatever the input is too short to say.
    fn read(smith: *Smith) NumberCase {
        var bytes: [@sizeOf(NumberCase)]u8 = @splat(0);
        const len = smith.slice(&bytes);
        @memset(bytes[len..], 0);
        return std.mem.bytesToValue(NumberCase, &bytes);
    }

    /// The integer: any size of one, or one within a few of a power of ten or
    /// of half a power of ten, which is where digits carry and halves round.
    fn int(self: NumberCase) i128 {
        const whole: i128 = @bitCast(self.bits);
        const near: i128 = @as(i8, @bitCast(self.bits[0]));
        return switch (self.shape % 4) {
            0, 1 => whole >> @intCast(self.shift % 128),
            2 => (std.math.powi(i128, 10, self.shift % 39) catch unreachable) + near,
            3 => 5 * (std.math.powi(i128, 10, self.shift % 38) catch unreachable) + near,
            else => unreachable,
        };
    }

    /// The integer with its point moved, as far as a decimal allows for half
    /// of all cases and to within its own digits for the rest.
    fn decimal(self: NumberCase) fluent.Decimal {
        return .{
            .coefficient = self.int(),
            .exponent = if (self.set & (1 << 7) != 0) self.exponent else @rem(self.exponent, 39),
        };
    }

    /// The low half of the bits as a float: every bit pattern, so that the
    /// infinities, the NaNs and the subnormals all come up.
    fn float(self: NumberCase) f64 {
        return @bitCast(self.bits[0..8].*);
    }

    fn options(self: NumberCase) fluent.number_format.Options {
        return .{
            .minimum_fraction_digits = self.count(0),
            .maximum_fraction_digits = self.count(1),
            .minimum_significant_digits = self.count(2),
            .maximum_significant_digits = self.count(3),
            .minimum_integer_digits = self.count(4),
            .use_grouping = self.set & (1 << 5) != 0,
            .style = switch (self.style % 3) {
                0 => .decimal,
                1 => .percent,
                else => .currency,
            },
        };
    }

    fn count(self: NumberCase, comptime index: u3) ?u8 {
        if (self.set & (1 << index) == 0) return null;
        const any = self.counts[index];
        return if (self.set & (1 << 6) != 0) any else any % 45;
    }

    /// As the bytes `read` reads, for a corpus.
    fn seed(comptime self: NumberCase) []const u8 {
        const bytes = std.mem.toBytes(self);
        return &bytes;
    }

    fn of(value: i128) NumberCase {
        return .{ .bits = @bitCast(value), .shape = 0, .shift = 0, .set = 0, .style = 0, .counts = @splat(0), .exponent = 0 };
    }

    fn scaled(self: NumberCase, exponent: i8) NumberCase {
        var case = self;
        case.exponent = exponent;
        return case;
    }

    fn with(value: i128, set: u8, style: u8, counts: [5]u8) NumberCase {
        var case: NumberCase = .of(value);
        case.set = set;
        case.style = style;
        case.counts = counts;
        return case;
    }
};

const number_cases = [_]NumberCase{
    .of(0),
    .of(1),
    .of(-1),
    .of(1 << 53),
    .of((1 << 53) + 1),
    .of(std.math.maxInt(i64)),
    .of(std.math.minInt(i64)),
    .of(std.math.maxInt(u64)),
    .of(std.math.maxInt(i128)),
    .of(std.math.minInt(i128)),
    // The bits of 1.5, 1e300 and infinity, for the target that reads floats.
    .of(0x3FF8000000000000),
    .of(0x7E37E43C8800759C),
    .of(0x7FF0000000000000),
    // Rounding to significant figures, with a carry out of the top.
    .with(999_999, 0b0101000, 0, .{ 0, 0, 0, 2, 0 }),
    .with(1250, 0b0101100, 0, .{ 0, 0, 1, 2, 0 }),
    .with(std.math.minInt(i128), 0b0101000, 1, .{ 0, 0, 0, 40, 0 }),
    // Padding on both sides, and a floor above its ceiling.
    .with(-42, 0b0110011, 2, .{ 5, 1, 0, 0, 12 }),
    .with(7, 0b1111111, 1, .{ 255, 0, 255, 0, 255 }),
    // Decimals: the furthest either way, halves, and a carry past the point.
    .scaled(.with(std.math.minInt(i128), 0b1000_0010, 1, .{ 0, 40, 0, 0, 0 }), -128),
    .scaled(.with(std.math.maxInt(i128), 0b1000_1000, 1, .{ 0, 0, 0, 40, 0 }), 127),
    .scaled(.with(1005, 0b0000010, 0, .{ 0, 2, 0, 0, 0 }), -3),
    .scaled(.with(9996, 0b0001100, 0, .{ 0, 0, 3, 3, 0 }), -5),
    .scaled(.with(5, 0b0000010, 0, .{ 0, 0, 0, 0, 0 }), -1),
    .scaled(.with(1500, 0b0000001, 2, .{ 1, 0, 0, 0, 0 }), -3),
    // Zero as a float was written to more figures than anything else is.
    .with(0, 0b0000100, 0, .{ 0, 0, 42, 0, 0 }),
};

const number_seeds = seeds: {
    var seeds: [number_cases.len][]const u8 = undefined;
    for (number_cases, &seeds) |case, *seed| seed.* = case.seed();
    break :seeds seeds;
};

/// Drive `numberProperty` from a fuzzer's byte stream.
fn fuzzNumber(_: void, smith: *Smith) !void {
    const case: NumberCase = .read(smith);
    try numberProperty(.{ .float = case.float() }, case.options());
    try numberProperty(.{ .int = case.int() }, case.options());
    try numberProperty(.{ .decimal = case.decimal() }, case.options());
}

test "the number formatter holds up against any options" {
    const values = [_]fluent.Numeric{
        .{ .float = 0 },                      .{ .float = -0.0 },
        .{ .float = 1 },                      .{ .float = -1 },
        .{ .float = 0.5 },                    .{ .float = 1234567.891 },
        .{ .float = 1e300 },                  .{ .float = -1e300 },
        .{ .float = std.math.floatMin(f64) }, .{ .float = std.math.floatTrueMin(f64) },
        .{ .float = std.math.nan(f64) },      .{ .float = std.math.inf(f64) },
        .{ .float = -std.math.inf(f64) },     .{ .int = 0 },
        .{ .int = std.math.maxInt(i128) },    .{ .int = std.math.minInt(i128) },
    };
    for (values) |value| {
        try numberProperty(value, .{});
        try numberProperty(value, .{ .maximum_fraction_digits = 40 });
        try numberProperty(value, .{ .minimum_integer_digits = 40 });
        try numberProperty(value, .{ .minimum_fraction_digits = 40, .maximum_fraction_digits = 0 });
        try numberProperty(value, .{ .minimum_significant_digits = 40, .maximum_significant_digits = 1 });
        try numberProperty(value, .{ .maximum_significant_digits = 40 });
    }
}

// -- integers ----------------------------------------------------------------

/// An integer comes out exactly as arithmetic says it should, by every route a
/// translation can take it.
///
/// The number targets ask only that nothing breaks. This one knows the answer,
/// which it works out on the value where the library works on the digits, so
/// that a mistake in one is not repeated in the other.
fn integerProperty(value: i128, options: fluent.number_format.Options) !void {
    const formatter: fluent.number_format.Formatter = .{ .options = options };

    var expected_buffer: [1024]u8 = undefined;
    var expected = std.Io.Writer.fixed(&expected_buffer);
    try writeExpected(value, options, &expected);

    var buffer: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buffer);
    try formatter.formatInt(value, &w);
    try testing.expectEqualStrings(expected.buffered(), w.buffered());

    // Whatever a float holds exactly, it is written as the integer is. A
    // percentage is multiplied by a hundred first, and must still fit.
    const exact: u128 = if (options.style == .percent) (1 << 53) / 100 else 1 << 53;
    if (@abs(value) <= exact) {
        w = std.Io.Writer.fixed(&buffer);
        try formatter.format(@floatFromInt(value), &w);
        try testing.expectEqualStrings(expected.buffered(), w.buffered());
    }

    try pluralProperty(value);
    try translationProperty(value);
}

/// What `formatInt` should write for `value`, in the root locale.
fn writeExpected(value: i128, options: fluent.number_format.Options, w: *std.Io.Writer) !void {
    // Wide enough for the percentage of any `i128`.
    var magnitude: u256 = @abs(value);
    if (options.style == .percent) magnitude *= 100;

    var length: usize = 1;
    var rest = magnitude / 10;
    while (rest != 0) : (rest /= 10) length += 1;

    var fraction: usize = undefined;
    if (options.minimum_significant_digits != null or options.maximum_significant_digits != null) {
        const least: usize = @max(1, options.minimum_significant_digits orelse 1);
        const most: usize = @min(40, @max(least, options.maximum_significant_digits orelse 21));
        if (length > most) {
            const unit = try std.math.powi(u256, 10, @intCast(length - most));
            magnitude = (magnitude + unit / 2) / unit * unit;
        }
        fraction = @min(least, 40) -| length;
    } else {
        const usual: u8 = if (options.style == .currency) options.currency_digits else 0;
        fraction = @min(40, options.minimum_fraction_digits orelse usual);
    }

    var digits_buffer: [512]u8 = undefined;
    const digits = try std.fmt.bufPrint(&digits_buffer, "{[value]d:0>[width]}", .{
        .value = magnitude,
        .width = @as(usize, options.minimum_integer_digits orelse 1),
    });

    if (value < 0) try w.writeByte('-');
    for (digits, 0..) |digit, i| {
        if (options.use_grouping and i != 0 and (digits.len - i) % 3 == 0) try w.writeByte(',');
        try w.writeByte(digit);
    }
    if (fraction != 0) try w.writeByte('.');
    try w.splatByteAll('0', fraction);
}

/// A plural rule sees only the last six digits of a large number, so it puts
/// the number in the category of a small one that ends the same way.
fn pluralProperty(value: i128) !void {
    const magnitude = @abs(value);
    const small = if (magnitude < 10_000_000) magnitude else 1_000_000 + magnitude % 1_000_000;

    var buffer: [64]u8 = undefined;
    const operands: fluent.plural.Operands = .fromDecimal(try std.fmt.bufPrint(&buffer, "{d}", .{value}));
    try testing.expectEqual(magnitude, operands.i);
    try testing.expectEqual(@as(u32, 0), operands.v);
    const same: fluent.plural.Operands = .fromDecimal(try std.fmt.bufPrint(&buffer, "{d}", .{small}));

    for ([_][]const u8{ "en", "ru", "cy", "ar", "pl", "fr", "kw", "br", "lt", "it" }) |tag| {
        const locale = try fluent.Locale.parse(tag);
        for ([_]fluent.plural.Kind{ .cardinal, .ordinal }) |kind| {
            try testing.expectEqual(
                fluent.plural.select(&locale, kind, same),
                fluent.plural.select(&locale, kind, operands),
            );
        }
    }
}

/// Written into a translation, an integer is printed as it was written and is
/// the only integer its own variant key matches.
fn translationProperty(value: i128) !void {
    var bundle: fluent.Bundle = try .init(backing, .root);
    defer bundle.deinit();
    bundle.use_isolating = false;

    var source_buffer: [512]u8 = undefined;
    try bundle.addResource(try std.fmt.bufPrint(&source_buffer,
        \\literal = {{ NUMBER({[n]d}, useGrouping: "false") }}
        \\argument = {{ NUMBER($n, useGrouping: "false") }}
        \\whole = {{ $n ->
        \\    [{[n]d}] hit
        \\   *[other] miss
        \\ }}
        \\decimal = {{ $n ->
        \\    [{[n]d}.00] hit
        \\   *[other] miss
        \\ }}
        \\moment = {{ DATETIME($n, dateStyle: "short", timeStyle: "medium") }}
        \\
    , .{ .n = value }), .{}, null);

    var digits_buffer: [64]u8 = undefined;
    const digits = try std.fmt.bufPrint(&digits_buffer, "{d}", .{value});
    try expectText(&bundle, "literal", .int(value), digits);
    try expectText(&bundle, "argument", .int(value), digits);

    for ([_][]const u8{ "whole", "decimal" }) |id| {
        try expectText(&bundle, id, .int(value), "hit");
        // A float matches whatever rounds to it.
        try expectText(&bundle, id, .float(@floatFromInt(value)), "hit");
        if (value != std.math.maxInt(i128)) try expectText(&bundle, id, .int(value + 1), "miss");
        if (value != std.math.minInt(i128)) try expectText(&bundle, id, .int(value - 1), "miss");
    }

    // As a moment it is a count of seconds, held to what fits in the
    // milliseconds a moment is kept in.
    const milliseconds = std.math.clamp(
        @as(i256, value) * 1000,
        std.math.minInt(i64),
        std.math.maxInt(i64),
    );
    const moment = (try bundle.format(backing, "moment", &.{
        .{ .name = "n", .value = .time(@intCast(milliseconds)) },
    }, null)).?;
    defer backing.free(moment);
    try expectText(&bundle, "moment", .int(value), moment);
}

/// Check what message `id` says when `$n` is `value`.
fn expectText(bundle: *fluent.Bundle, id: []const u8, value: fluent.Value, expected: []const u8) !void {
    const text = (try bundle.format(backing, id, &.{.{ .name = "n", .value = value }}, null)).?;
    defer backing.free(text);
    try testing.expectEqualStrings(expected, text);
}

/// Drive `integerProperty` from a fuzzer's byte stream.
fn fuzzInteger(_: void, smith: *Smith) !void {
    const case: NumberCase = .read(smith);
    try integerProperty(case.int(), case.options());
}

test "an integer is exact by every route" {
    for (number_cases) |case| try integerProperty(case.int(), case.options());
    // Both sides of every power of ten, where a digit is gained and lost.
    for (0..39) |power| {
        const ten = try std.math.powi(i128, 10, @intCast(power));
        for ([_]i128{ ten - 1, ten, ten + 1, -ten }) |value| {
            try integerProperty(value, .{});
            try integerProperty(value, .{ .maximum_significant_digits = 3 });
        }
    }
}

// -- decimals ----------------------------------------------------------------

/// How many places after the point the expected answers are worked out to:
/// past the smallest exponent, and the most figures shown of such a number.
const places = 170;

/// Room for the percentage of the largest decimal, to that many places.
const Wide = u1216;

/// A decimal comes out exactly as arithmetic says it should, and is the same
/// number by every route.
fn decimalProperty(value: fluent.Decimal, options: fluent.number_format.Options) !void {
    var expected_buffer: [1024]u8 = undefined;
    var expected = std.Io.Writer.fixed(&expected_buffer);
    try writeExpectedDecimal(value, options, &expected);

    var buffer: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buffer);
    try (fluent.number_format.Formatter{ .options = options }).formatDecimal(value, &w);
    try testing.expectEqualStrings(expected.buffered(), w.buffered());

    // Written with an exponent and read back, it is the same number.
    var text_buffer: [64]u8 = undefined;
    const text = try std.fmt.bufPrint(&text_buffer, "{d}e{d}", .{ value.coefficient, value.exponent });
    try testing.expect(value.eql(try .parse(text)));

    if (value.exponent <= 0 and value.exponent >= -40) try decimalTranslationProperty(value);
}

/// What `formatDecimal` should write for `value`, in the root locale: worked
/// out in one integer, counting in units of 10^-`places`.
fn writeExpectedDecimal(value: fluent.Decimal, options: fluent.number_format.Options, w: *std.Io.Writer) !void {
    var power: u32 = @intCast(@as(i32, value.exponent) + places);
    if (options.style == .percent) power += 2;
    var magnitude = @as(Wide, @abs(value.coefficient)) * try std.math.powi(Wide, 10, power);

    var least: usize = undefined;
    if (options.minimum_significant_digits != null or options.maximum_significant_digits != null) {
        const floor: usize = @min(40, @max(1, options.minimum_significant_digits orelse 1));
        const most: usize = @min(40, @max(floor, options.maximum_significant_digits orelse 21));
        const length = countDigits(magnitude);
        if (length > most) magnitude = roundTo(magnitude, length - most);
        // Zero is one digit, before the point.
        const first = if (magnitude == 0) places + 1 else countDigits(magnitude);
        least = (floor + places) -| first;
    } else {
        const usual: struct { u8, u8 } = switch (options.style) {
            .decimal => .{ 0, 3 },
            .percent => .{ 0, 0 },
            .currency => .{ options.currency_digits, options.currency_digits },
        };
        const floor = options.minimum_fraction_digits orelse usual[0];
        least = @min(40, floor);
        const most: usize = @min(40, @max(floor, options.maximum_fraction_digits orelse usual[1]));
        magnitude = roundTo(magnitude, places - most);
    }

    var digits_buffer: [1024]u8 = undefined;
    const shown = try std.fmt.bufPrint(&digits_buffer, "{[value]d:0>[width]}", .{
        .value = magnitude,
        .width = places + @max(1, @as(usize, options.minimum_integer_digits orelse 1)),
    });
    const digits = shown[0 .. shown.len - places];
    var fraction = shown[digits.len..];
    while (fraction.len > least and fraction[fraction.len - 1] == '0') fraction.len -= 1;

    if (value.coefficient < 0) try w.writeByte('-');
    for (digits, 0..) |digit, i| {
        if (options.use_grouping and i != 0 and (digits.len - i) % 3 == 0) try w.writeByte(',');
        try w.writeByte(digit);
    }
    if (fraction.len != 0) try w.print(".{s}", .{fraction});
}

fn countDigits(value: Wide) usize {
    var buffer: [512]u8 = undefined;
    return (std.fmt.bufPrint(&buffer, "{d}", .{value}) catch unreachable).len;
}

/// Round away the last `count` digits, halves going up.
fn roundTo(value: Wide, count: usize) Wide {
    const unit = std.math.powi(Wide, 10, @intCast(count)) catch unreachable;
    return (value + unit / 2) / unit * unit;
}

/// Written into a translation, a decimal is printed as it was written and is
/// the only decimal its own variant key matches.
fn decimalTranslationProperty(value: fluent.Decimal) !void {
    const count: usize = @abs(value.exponent);
    var digits_buffer: [96]u8 = undefined;
    const digits = try std.fmt.bufPrint(&digits_buffer, "{[value]d:0>[width]}", .{
        .value = @abs(value.coefficient),
        .width = count + 1,
    });
    var literal_buffer: [96]u8 = undefined;
    const literal = try std.fmt.bufPrint(&literal_buffer, "{s}{s}{s}{s}", .{
        if (value.coefficient < 0) "-" else "",
        digits[0 .. digits.len - count],
        if (count == 0) "" else ".",
        digits[digits.len - count ..],
    });

    var bundle: fluent.Bundle = try .init(backing, .root);
    defer bundle.deinit();
    bundle.use_isolating = false;

    var source_buffer: [512]u8 = undefined;
    try bundle.addResource(try std.fmt.bufPrint(&source_buffer,
        \\literal = {{ NUMBER({[n]s}, useGrouping: "false") }}
        \\key = {{ $n ->
        \\    [{[n]s}] hit
        \\   *[other] miss
        \\ }}
        \\itself = {{ {[n]s} ->
        \\    [{[n]s}] hit
        \\   *[other] miss
        \\ }}
        \\
    , .{ .n = literal }), .{}, null);

    var printed_buffer: [96]u8 = undefined;
    const printed = try std.fmt.bufPrint(&printed_buffer, "{d}", .{value});
    try testing.expectEqualStrings(literal, printed);

    try expectText(&bundle, "literal", .decimal(value), literal);
    try expectText(&bundle, "key", .decimal(value), "hit");
    try expectText(&bundle, "key", .float(value.toFloat()), "hit");
    try expectText(&bundle, "itself", .decimal(value), "hit");
    for ([_]i2{ -1, 1 }) |step| {
        const next = std.math.add(i128, value.coefficient, step) catch continue;
        try expectText(&bundle, "key", .decimal(.{ .coefficient = next, .exponent = value.exponent }), "miss");
    }
}

/// Drive `decimalProperty` from a fuzzer's byte stream.
fn fuzzDecimal(_: void, smith: *Smith) !void {
    const case: NumberCase = .read(smith);
    try decimalProperty(case.decimal(), case.options());
}

test "a decimal is exact by every route" {
    for (number_cases) |case| try decimalProperty(case.decimal(), case.options());
}

/// Any text at all is either refused or read as the number it is.
fn decimalTextProperty(text: []const u8) !void {
    const value = fluent.Decimal.parse(text) catch return;
    // Whatever this accepts, the float parser does too, and they agree.
    try testing.expectEqual(@abs(try std.fmt.parseFloat(f64, text)), @abs(value.toFloat()));
}

test "a number case is laid out as its seed says" {
    var input: [4 + @sizeOf(NumberCase)]u8 = undefined;
    std.mem.writeInt(u32, input[0..4], @sizeOf(NumberCase), .little);
    @memcpy(input[4..], number_seeds[14]);
    var smith: Smith = .{ .in = &input };
    const case: NumberCase = .read(&smith);
    try testing.expectEqual(@as(i128, 1250), case.int());
    const options = case.options();
    try testing.expectEqual(@as(?u8, 1), options.minimum_significant_digits);
    try testing.expectEqual(@as(?u8, 2), options.maximum_significant_digits);
    try testing.expectEqual(@as(?u8, null), options.minimum_fraction_digits);
    try testing.expect(options.use_grouping);
}

// -- plural operands ---------------------------------------------------------

const decimal_seeds = [_][]const u8{
    "0",        "1",        "1.0",           "-1.230",    "1c6",     "1.0001c3", "999999999999999999999999",
    "",         ".",        "-",             "1.",        ".5",      "1e",       "1c",
    "+1,234.5", "0.000000", "6.02214076e23", "-1.5E-128", "12e+127", "0e999",
};

/// Deriving the operands from arbitrary text terminates and stays consistent:
/// the value cannot be negative, and the digit counts cannot exceed the text.
fn operandsProperty(text: []const u8) !void {
    const operands = fluent.plural.Operands.fromDecimal(text);
    try testing.expect(!(operands.n < 0));
    try testing.expect(operands.w <= operands.v);
    try testing.expect(operands.t <= operands.f);
    try testing.expect(operands.v <= text.len);

    // And every locale can be asked about it without failing.
    for ([_][]const u8{ "en", "ru", "cy", "ar", "pl", "und" }) |tag| {
        const locale = try fluent.Locale.parse(tag);
        _ = fluent.plural.select(&locale, .cardinal, operands);
        _ = fluent.plural.select(&locale, .ordinal, operands);
    }
}

/// Drive `operandsProperty` from a fuzzer's byte stream.
fn fuzzOperands(_: void, smith: *Smith) !void {
    var buffer: [64]u8 = undefined;
    const len = smith.slice(&buffer);
    try operandsProperty(buffer[0..len]);
    try decimalTextProperty(buffer[0..len]);
}

test "plural operands come out of any text" {
    for (decimal_seeds) |seed| {
        try operandsProperty(seed);
        try decimalTextProperty(seed);
    }
}

// -- locale tags -------------------------------------------------------------

const tag_seeds = [_][]const u8{
    "en",            "en-US",       "sr-Latn-RS",          "es-419",
    "PT_br",         "und",         "x",                   "toolongtag",
    "en-",           "-en",         "",                    "en-Latn",
    "e",             "123",         "en-US-u-ca-buddhist",
    // POSIX shapes, which `fluent.posix` has to reduce to the above.
    "de_DE.UTF-8",
    "de_DE@euro",    "sr_RS@latin", "uz@cyrillic",         "C",
    "POSIX",         "C.UTF-8",     "de:fr:en",            "de::C:fr",
    "@",             ".",           "a@b.c@d",             "x_Y.Z@w",
    ":::::::::::::",
};

/// A tag either parses to something canonical or is refused; nothing in
/// between, and nothing that walks off the end of the fixed buffer.
///
/// The POSIX reader is checked on the same input, because it takes text from
/// the environment -- or, on a server, from wherever the caller found a
/// language preference -- and reassembles a tag out of pieces of it.
fn localeProperty(text: []const u8, other: []const u8) !void {
    var chain: [8]fluent.Locale = undefined;
    for (fluent.posix.fromList(&chain, text)) |locale| {
        try testing.expect(locale.tag().len > 0);
        // Whatever came out is a tag that parses back to itself.
        const again = try fluent.Locale.parse(locale.tag());
        try testing.expectEqualStrings(locale.tag(), again.tag());
    }

    // Two strings over seven variables, so that one category's variable can
    // disagree with `LC_ALL` and with `LANG`.
    const variables: fluent.posix.Variables = .{
        .language = text,
        .lc_all = other,
        .lc_messages = text,
        .lc_numeric = other,
        .lc_time = text,
        .lc_monetary = other,
        .lang = text,
    };
    _ = fluent.posix.fromVariables(&chain, variables);
    _ = fluent.posix.saysUnlocalized(variables);

    // Every locale a category ends up with is a locale, whichever variable it
    // came from and whatever was in it.
    const categories = fluent.posix.categoriesFromVariables(variables);
    for ([_]?fluent.Locale{
        categories.messages,
        categories.numeric,
        categories.time,
        categories.monetary,
    }) |category| {
        const locale = category orelse continue;
        const again = try fluent.Locale.parse(locale.tag());
        try testing.expectEqualStrings(locale.tag(), again.tag());
    }

    _ = fluent.posix.isUnlocalized(text);
    if (fluent.posix.fromName(text)) |named| {
        try testing.expect(named.tag().len > 0);
    }

    const locale = fluent.Locale.parse(text) catch return;
    try testing.expect(locale.tag().len > 0);
    try testing.expect(locale.language().len >= 2 and locale.language().len <= 3);

    // Parsing what it printed gives the same locale back.
    const again = try fluent.Locale.parse(locale.tag());
    try testing.expectEqualStrings(locale.tag(), again.tag());

    var buffer: [3][]const u8 = undefined;
    _ = locale.fallbacks(&buffer);
}

/// Drive `localeProperty` from a fuzzer's byte stream.
fn fuzzLocale(_: void, smith: *Smith) !void {
    var buffer: [64]u8 = undefined;
    const len = smith.slice(&buffer);
    // A second, independent value for the environment: the precedence between
    // `LC_ALL`, a category's own variable and `LANG` is the whole of what
    // `fromVariables` and `categoriesFromVariables` do, and handing all of
    // them the same string never exercises it.
    var other_buffer: [64]u8 = undefined;
    const other_len = smith.slice(&other_buffer);
    try localeProperty(buffer[0..len], other_buffer[0..other_len]);
}

test "language tags parse or are refused, and nothing else" {
    // Every seed against every other, since the point of the second string is
    // that it can disagree with the first.
    for (tag_seeds) |seed| {
        for (tag_seeds) |other| try localeProperty(seed, other);
    }
}

// -- formatting dates --------------------------------------------------------

/// The locales the date targets draw from.
///
/// Real ones, because the interesting code is the skeleton matching, and a
/// locale with no `availableFormats` never reaches it. These five disagree
/// about enough to matter: the order of the fields, whether the month is a
/// name or a numeral, which clock the time is on, and what the digits are.
const date_locales = [_][]const u8{ "en", "de", "ja", "ar-EG", "fi" };

/// The zones they are read in, as POSIX rules: none, half an hour off, one
/// that changes its clocks, one with seconds in its offset, and the furthest
/// either way that a rule can say.
const date_zones = [_][]const u8{
    "UTC0",       "IST-5:30", "EST5EDT,M3.2.0,M11.1.0",
    "LMT4:56:02", "XXX-24",   "XXX24",
};

/// No moment and no combination of options can make the date formatter run
/// past its buffers or fail to terminate.
///
/// The options come from a translation file, so what arrives is whatever a
/// translator typed, and the field widths feed index arithmetic in the pattern
/// renderer and the skeleton matcher.
fn dateProperty(tag: []const u8, epoch_ms: i64, options: fluent.datetime_format.Options) !void {
    var bundle: fluent.Bundle = try .init(backing, fluent.Locale.parse(tag) catch .root);
    defer bundle.deinit();

    var buffer: [1024]u8 = undefined;
    var w = std.Io.Writer.fixed(&buffer);
    try bundle.dateTimeFormatter(options).format(epoch_ms, &w);

    // Something is always shown, and none of it is half a character.
    try testing.expect(w.buffered().len != 0);
    try testing.expect(std.unicode.utf8ValidateSlice(w.buffered()));
}

/// A moment and the options to write it with, laid out in bytes, for the
/// reason `NumberCase` is.
const DateCase = extern struct {
    bits: [8]u8 align(1),
    /// How far to shift the bits down. Most 64-bit numbers are moments
    /// hundreds of thousands of years away, and this brings some of them home.
    shift: u8,
    locale: u8,
    /// Whether the two styles are drawn, which is one time in four: either of
    /// them switches off every option after it.
    styled: u8,
    /// Which zone the clock is read in; see `date_zones`.
    zone: u8,
    /// A byte for each option, in the order `options` reads them. An even one
    /// leaves its option unset, and an odd one chooses the value.
    choices: [14]u8,

    /// Read one, with zeros for whatever the input is too short to say.
    fn read(smith: *Smith) DateCase {
        var bytes: [@sizeOf(DateCase)]u8 = @splat(0);
        const len = smith.slice(&bytes);
        @memset(bytes[len..], 0);
        return std.mem.bytesToValue(DateCase, &bytes);
    }

    fn epochMilli(self: DateCase) i64 {
        const whole: i64 = @bitCast(self.bits);
        return whole >> @intCast(self.shift % 64);
    }

    fn tag(self: DateCase) []const u8 {
        return date_locales[self.locale % date_locales.len];
    }

    fn options(self: DateCase) fluent.datetime_format.Options {
        const O = fluent.datetime_format.Options;
        const styled = self.styled % 4 == 1;
        return .{
            .date_style = if (styled) self.choice(0, O.Style) else null,
            .time_style = if (styled) self.choice(1, O.Style) else null,
            .weekday = self.choice(2, O.Width),
            .era = self.choice(3, O.Width),
            .year = self.choice(4, O.Numeric),
            .month = self.choice(5, O.MonthWidth),
            .day = self.choice(6, O.Numeric),
            .hour = self.choice(7, O.Numeric),
            .minute = self.choice(8, O.Numeric),
            .second = self.choice(9, O.Numeric),
            .fractional_second_digits = if (self.choices[10] & 1 != 0) self.choices[10] >> 1 else null,
            .day_period = self.choice(11, O.Width),
            .hour12 = if (self.choices[12] & 1 != 0) self.choices[12] & 2 != 0 else null,
            .time_zone_name = self.choice(13, O.TimeZoneName),
        };
    }

    fn choice(self: DateCase, comptime index: usize, comptime T: type) ?T {
        const byte = self.choices[index];
        if (byte & 1 == 0) return null;
        const values = comptime std.enums.values(T);
        return values[(byte >> 1) % values.len];
    }

    /// As the bytes `read` reads, for a corpus.
    fn seed(comptime self: DateCase) []const u8 {
        const bytes = std.mem.toBytes(self);
        return &bytes;
    }

    fn of(epoch_ms: i64, locale: u8, styled: u8, choices: [14]u8) DateCase {
        return .{ .bits = @bitCast(epoch_ms), .shift = 0, .locale = locale, .styled = styled, .zone = locale, .choices = choices };
    }
};

const date_seeds = seeds: {
    const cases = [_]DateCase{
        // Nothing asked for, at the epoch and at both ends of the range.
        .of(0, 0, 0, @splat(0)),
        .of(std.math.minInt(i64), 1, 0, @splat(0)),
        .of(std.math.maxInt(i64), 2, 0, @splat(0)),
        // Both styles, full.
        .of(1_771_061_400_000, 3, 1, .{ 1, 1 } ++ @as([12]u8, @splat(0))),
        // Every field at its first value, then at its second.
        .of(1_771_061_400_000, 4, 0, @splat(1)),
        .of(-62_135_596_800_000, 0, 0, @splat(3)),
        // A weekday, a day and a month by name.
        .of(-1, 1, 0, .{ 0, 0, 5, 0, 1, 9, 1, 0, 0, 0, 0, 0, 0, 0 }),
        // Every field at its widest: more letters than a skeleton may have.
        .of(2046, 3, 0, .{ 0, 0, 1, 1, 3, 5, 3, 3, 3, 3, 7, 1, 3, 7 }),
        // No fraction digits and nothing else, which asks for no field at all.
        .of(0, 3, 0, .{ 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 1, 0, 0, 0 }),
        // A 12-hour clock with its zone, and more fraction digits than exist.
        .of(std.time.ms_per_day - 1, 2, 0, .{ 0, 0, 0, 0, 0, 0, 0, 1, 3, 3, 255, 5, 3, 7 }),
    };
    var seeds: [cases.len][]const u8 = undefined;
    for (cases, &seeds) |case, *seed| seed.* = case.seed();
    break :seeds seeds;
};

/// Drive `dateProperty` from a fuzzer's byte stream.
fn fuzzDate(_: void, smith: *Smith) !void {
    const case: DateCase = .read(smith);
    var options = case.options();
    const zone: fluent.datetime_format.TimeZone = try .fromRule(date_zones[case.zone % date_zones.len]);
    options.time_zone = &zone;
    try dateProperty(case.tag(), case.epochMilli(), options);
}

test "random bytes set every date option to every value it has" {
    const O = fluent.datetime_format.Options;
    const info = @typeInfo(O).@"struct";
    // One bit for null and one for each value, as far as 63 of them.
    var seen: [info.field_names.len]u64 = @splat(0);

    var prng: std.Random.DefaultPrng = .init(0);
    for (0..4096) |_| {
        var input: [4 + @sizeOf(DateCase)]u8 = undefined;
        prng.random().bytes(&input);
        std.mem.writeInt(u32, input[0..4], @sizeOf(DateCase), .little);
        var smith: Smith = .{ .in = &input };
        const options = DateCase.read(&smith).options();
        inline for (info.field_names, &seen) |name, *bits| {
            const value = @field(options, name);
            const index: usize = if (value) |v| switch (@typeInfo(@TypeOf(v))) {
                .@"enum" => 1 + @as(usize, @backingInt(v)),
                .bool => 1 + @as(usize, @intFromBool(v)),
                .int => 1 + @as(usize, @min(v, 62)),
                else => 0,
            } else 0;
            bits.* |= @as(u64, 1) << @intCast(index);
        }
    }

    inline for (info.field_names, info.field_types, seen) |name, T, bits| {
        const values = switch (@typeInfo(@typeInfo(T).optional.child)) {
            .@"enum" => |e| e.field_names.len,
            .bool => 2,
            .int => 63,
            // The zone, which a fuzzer has nothing to point at.
            else => 0,
        };
        errdefer std.debug.print("{s} was not given every value\n", .{name});
        try testing.expectEqual(@as(usize, values + 1), @popCount(bits));
    }
}

test "the date formatter holds up against any options" {
    const moments = [_]i64{
        0,                    -1,                   1_771_061_400_000,
        std.math.minInt(i64), std.math.maxInt(i64), -62_135_596_800_000,
        std.time.ms_per_day,  -std.time.ms_per_day,
    };
    const O = fluent.datetime_format.Options;
    const option_sets = [_]O{
        .{},
        .{ .date_style = .full, .time_style = .full },
        .{ .date_style = .short },
        .{ .weekday = .long, .era = .long, .year = .@"2-digit", .month = .narrow, .day = .@"2-digit" },
        .{ .hour = .@"2-digit", .minute = .@"2-digit", .second = .@"2-digit", .fractional_second_digits = 3 },
        .{ .fractional_second_digits = 255 },
        .{ .time_zone_name = .long_offset, .hour = .numeric },
        .{ .hour12 = true, .hour = .numeric },
    };

    for (date_locales) |tag| {
        for (moments) |moment| {
            for (option_sets) |options| try dateProperty(tag, moment, options);
        }
    }
}

// -- rendering a pattern -----------------------------------------------------

const pattern_seeds = [_][]const u8{
    "y-MM-dd",
    "EEEE, d MMMM y",
    "y\u{5E74}M\u{6708}d\u{65E5}",
    "h:mm:ss a zzzz",
    "d. MMMM y 'um' HH:mm",
    "'quoted' d ''escaped'' M",
    "GGGGG yyyyy MMMMM dddd",
    "SSSSSSSSSS",
    "'unterminated",
    // A brace that begins no complete placeholder, which the glue parser has
    // to treat as literal text rather than read past the end of.
    "a{",
    "{1",
    "{1x{0}",
    "",
    "{}[]*",
    "\xff\xfe",
};

/// A pattern this library did not write is still only text.
///
/// CLDR's patterns arrive as data, and a consumer may supply its own `Names`
/// with patterns of its own. The renderer walks them a byte at a time, handles
/// quoting, and counts runs of repeated letters into field widths -- all of
/// which is index arithmetic over input it did not choose.
fn patternProperty(pattern: []const u8) !void {
    const names: fluent.datetime_format.Names = .{
        .date_formats = .{ pattern, pattern, pattern, pattern },
        .time_formats = .{ pattern, pattern, pattern, pattern },
        .datetime_formats = .{ pattern, pattern, pattern, pattern },
        .datetime_at_formats = .{ pattern, pattern, pattern, pattern },
        // A skeleton the matcher will reach for, whose pattern is the same
        // arbitrary text, so the field-width adjustment walks it too.
        .available_formats = &.{.{ .skeleton = "yMd", .pattern = pattern }},
    };

    var buffer: [4096]u8 = undefined;
    for ([_]fluent.datetime_format.Options{
        .{ .date_style = .short },
        .{ .date_style = .full, .time_style = .full },
        .{ .year = .numeric, .month = .@"2-digit", .day = .@"2-digit" },
        .{ .weekday = .long, .month = .long, .day = .numeric },
    }) |options| {
        var w = std.Io.Writer.fixed(&buffer);
        try (fluent.datetime_format.Formatter{ .names = names, .options = options }).format(0, &w);
    }
}

/// Drive `patternProperty` from a fuzzer's byte stream.
fn fuzzPattern(_: void, smith: *Smith) !void {
    var buffer: [256]u8 = undefined;
    const len = smith.slice(&buffer);
    try patternProperty(buffer[0..len]);
}

test "any text can be walked as a date pattern" {
    for (pattern_seeds) |seed| try patternProperty(seed);
}

// -- the interchange JSON ----------------------------------------------------

/// Whatever the parser produced, the JSON writer emits valid JSON for it.
///
/// The writer escapes text the parser took verbatim from the source, so the
/// input to it is arbitrary bytes -- quotes, backslashes, control characters
/// and invalid UTF-8 among them. A tool reading this on the other side parses
/// it as JSON, so producing something that is not JSON is a real failure.
fn jsonProperty(input: []const u8) !void {
    var resource = try fluent.syntax.parse(backing, input);
    defer resource.deinit();

    // Both shapes the writer offers. The second is the one worth fuzzing: an
    // annotation's message is printed through an escaping writer rather than
    // handed to `Stringify` as a finished slice, and it interpolates text the
    // input chose -- an escape sequence the parser rejected, say. A quote or a
    // backslash reaching the output unescaped would be a broken string, and
    // junk is exactly what a fuzzer produces most of.
    for ([_]fluent.syntax.JsonOptions{ .{}, .{ .annotations = true } }) |options| {
        var out: std.Io.Writer.Allocating = .init(backing);
        defer out.deinit();
        fluent.syntax.writeJson(resource, &out.writer, options) catch return error.OutOfMemory;

        var parsed = std.json.parseFromSlice(std.json.Value, backing, out.written(), .{}) catch |err| {
            std.debug.print("not valid JSON ({t}): {s}\n", .{ err, out.written() });
            return error.InvalidJson;
        };
        defer parsed.deinit();

        // And it is a resource, whatever else it is.
        try testing.expectEqualStrings("Resource", parsed.value.object.get("type").?.string);

        for (parsed.value.object.get("body").?.array.items) |entry| {
            const object = entry.object;
            if (!std.mem.eql(u8, object.get("type").?.string, "Junk")) continue;

            // A string, whatever the file held. `Stringify` writes a byte
            // slice that is not valid UTF-8 as an array of numbers instead,
            // which is a shape no consumer of the interchange format expects.
            try testing.expect(object.get("content").? == .string);

            if (!options.annotations) continue;
            for (object.get("annotations").?.array.items) |annotation| {
                // Every one carries the code it was blamed on, the sentence
                // for it, and a point in the source.
                const fields = annotation.object;
                try testing.expect(fields.get("code").?.string.len != 0);
                try testing.expect(fields.get("message").?.string.len != 0);
                const span = fields.get("span").?.object;
                try testing.expect(span.get("start").?.integer <= @as(i64, @intCast(input.len)));
            }
        }
    }
}

/// Drive `jsonProperty` from a fuzzer's byte stream.
fn fuzzJson(_: void, smith: *Smith) !void {
    var buffer: [4096]u8 = undefined;
    const len = smith.slice(&buffer);
    try jsonProperty(buffer[0..len]);
}

test "the interchange JSON is always valid JSON" {
    for (source_seeds) |seed| try jsonProperty(seed);
    // The characters JSON itself cares about, in the places the parser keeps
    // verbatim: a text element, a comment and a string literal.
    for ([_][]const u8{
        "m = a\"b\\c",
        "# a\"b\\c\nm = v",
        "m = { \"a\\\\b\" }",
        "m = \x01\x02\x1f",
        "m = \xff\xfe invalid utf-8",
        "broken = \"\x00\x01",
    }) |seed| try jsonProperty(seed);
}

// -- affixes and symbols -----------------------------------------------------

const affix_seeds = [_][]const u8{
    "%",
    "\u{00A0}%",
    "\u{00A4}",
    "\u{00A4}\u{00A0}",
    "(\u{00A4}",
    "R$",
    "kr.",
    "\u{00A0}\u{00A0}\u{00A0}",
    // A lone lead byte, and a lone continuation byte, which is the shape that
    // broke the affix walker: `¤` is 0xC2 0xA4 and a byte-wise search for it
    // also matches either half of any other Latin-1 character.
    "\xc2",
    "\xa4",
    "\xc2\xa0",
    "",
};

/// A pattern's affixes are data, and any bytes at all must walk safely.
///
/// This is where a real bug lived: the affix walker searched for the currency
/// placeholder with a byte-wise `indexOfAny`, so it also matched the first
/// byte of every character in U+0080..U+00BF -- a non-breaking space among
/// them, which most of Europe puts before its percent sign.
fn affixProperty(prefix: []const u8, suffix: []const u8) !void {
    const formatter: fluent.number_format.Formatter = .{
        .symbols = .{
            .decimal = prefix,
            .group = suffix,
            .minus_sign = prefix,
            .percent_sign = suffix,
            .infinity = prefix,
            .nan = suffix,
        },
        .pattern = .{
            .positive_prefix = prefix,
            .positive_suffix = suffix,
            .negative_prefix = suffix,
            .negative_suffix = prefix,
        },
        .options = .{ .style = .currency, .currency_text = suffix },
    };

    var buffer: [4096]u8 = undefined;
    for ([_]f64{ 0, 1, -1, 1234.5, -1e300, std.math.nan(f64), std.math.inf(f64) }) |value| {
        var w = std.Io.Writer.fixed(&buffer);
        formatter.format(value, &w) catch |err| switch (err) {
            // A tiny buffer against a long affix is the caller's problem, not
            // a fault; everything else would be.
            error.WriteFailed => {},
        };
    }
}

/// Drive `affixProperty` from a fuzzer's byte stream.
fn fuzzAffix(_: void, smith: *Smith) !void {
    var prefix_buffer: [128]u8 = undefined;
    const prefix_len = smith.slice(&prefix_buffer);
    var suffix_buffer: [128]u8 = undefined;
    const suffix_len = smith.slice(&suffix_buffer);
    try affixProperty(prefix_buffer[0..prefix_len], suffix_buffer[0..suffix_len]);
}

test "any bytes can be an affix" {
    for (affix_seeds) |prefix| {
        for (affix_seeds) |suffix| try affixProperty(prefix, suffix);
    }
}

// -- the table the standalone driver reads -----------------------------------

pub const Target = struct {
    name: []const u8,
    run: *const fn (input: []const u8) anyerror!void,
    /// Inputs worth mutating: the same seeds the tests above run, which are
    /// what stands in for the coverage feedback a real fuzzer would have.
    corpus: []const []const u8,
    /// The buffer this target reads its input into.
    ///
    /// `Smith.slice` yields an *empty* slice for a length larger than the
    /// buffer rather than a truncated one, so a generator that does not know
    /// this number hands the target nothing at all most of the time.
    content_max: usize,
};

/// Wraps one of the `fuzz*` functions above so that it takes raw bytes.
fn Driven(comptime one: fn (void, *Smith) anyerror!void) type {
    return struct {
        /// Hand the raw bytes to the wrapped target as a `Smith`.
        fn run(input: []const u8) anyerror!void {
            var smith: Smith = .{ .in = input };
            return one({}, &smith);
        }
    };
}

pub const all = [_]Target{
    .{ .name = "parse", .run = Driven(fuzzParse).run, .corpus = &source_seeds, .content_max = 4096 },
    .{ .name = "roundtrip", .run = Driven(fuzzRoundTrip).run, .corpus = &source_seeds, .content_max = 4096 },
    // The smaller of this target's two buffers, so that both slices are fed.
    .{ .name = "resolve", .run = Driven(fuzzResolve).run, .corpus = &source_seeds, .content_max = 64 },
    .{ .name = "numbers", .run = Driven(fuzzNumber).run, .corpus = &number_seeds, .content_max = @sizeOf(NumberCase) },
    .{ .name = "integers", .run = Driven(fuzzInteger).run, .corpus = &number_seeds, .content_max = @sizeOf(NumberCase) },
    .{ .name = "decimals", .run = Driven(fuzzDecimal).run, .corpus = &number_seeds, .content_max = @sizeOf(NumberCase) },
    .{ .name = "operands", .run = Driven(fuzzOperands).run, .corpus = &decimal_seeds, .content_max = 64 },
    .{ .name = "locales", .run = Driven(fuzzLocale).run, .corpus = &tag_seeds, .content_max = 64 },
    .{ .name = "dates", .run = Driven(fuzzDate).run, .corpus = &date_seeds, .content_max = @sizeOf(DateCase) },
    .{ .name = "patterns", .run = Driven(fuzzPattern).run, .corpus = &pattern_seeds, .content_max = 256 },
    .{ .name = "json", .run = Driven(fuzzJson).run, .corpus = &source_seeds, .content_max = 4096 },
    .{ .name = "affixes", .run = Driven(fuzzAffix).run, .corpus = &affix_seeds, .content_max = 128 },
    .{ .name = "isolation", .run = Driven(fuzzIsolation).run, .corpus = &isolation_seeds, .content_max = 256 },
};

// -- the entry points Zig's fuzzer drives ------------------------------------
//
// Zig's fuzzer takes a test at a time, so each target has one. Under `zig
// build test` each replays its corpus and an empty input; under `zig build
// fuzz --fuzz` it is what the fuzzer mutates from.

test "fuzz: parse" {
    try fuzzTarget("parse", fuzzParse);
}

test "fuzz: roundtrip" {
    try fuzzTarget("roundtrip", fuzzRoundTrip);
}

test "fuzz: resolve" {
    try fuzzTarget("resolve", fuzzResolve);
}

test "fuzz: numbers" {
    try fuzzTarget("numbers", fuzzNumber);
}

test "fuzz: integers" {
    try fuzzTarget("integers", fuzzInteger);
}

test "fuzz: decimals" {
    try fuzzTarget("decimals", fuzzDecimal);
}

test "fuzz: operands" {
    try fuzzTarget("operands", fuzzOperands);
}

test "fuzz: locales" {
    try fuzzTarget("locales", fuzzLocale);
}

test "fuzz: dates" {
    try fuzzTarget("dates", fuzzDate);
}

test "fuzz: patterns" {
    try fuzzTarget("patterns", fuzzPattern);
}

test "fuzz: json" {
    try fuzzTarget("json", fuzzJson);
}

test "fuzz: affixes" {
    try fuzzTarget("affixes", fuzzAffix);
}

test "fuzz: isolation" {
    try fuzzTarget("isolation", fuzzIsolation);
}

/// Hand `one` to Zig's fuzzer, seeded with the corpus of the target in `all`
/// named `name`.
fn fuzzTarget(comptime name: []const u8, comptime one: fn (void, *Smith) anyerror!void) !void {
    const target = comptime for (all) |t| {
        if (std.mem.eql(u8, t.name, name)) break t;
    } else @compileError("no fuzz target named " ++ name);
    try testing.fuzz({}, one, .{ .corpus = comptime encoded(target) });
}

/// A target's corpus in the encoding `Smith` reads, which is what the fuzzer
/// is seeded with.
///
/// The seeds are text, and handed over as they are they would be read as a
/// length -- almost always too long, so every target would be given an empty
/// slice. So each is written the way `tools/fuzz.zig` writes its inputs: as
/// both of the slices a target may ask for, each with its length in front and
/// cut to the target's buffer, then zeros for whatever it asks after them.
fn encoded(comptime target: Target) []const []const u8 {
    comptime {
        var inputs: [target.corpus.len][]const u8 = undefined;
        for (target.corpus, &inputs) |seed, *input| {
            const content = seed[0..@min(seed.len, target.content_max)];
            var length: [4]u8 = undefined;
            std.mem.writeInt(u32, &length, content.len, .little);
            const chunk = length ++ content[0..content.len].*;
            const tail: [16]u8 = @splat(0);
            input.* = &(chunk ++ chunk ++ tail);
        }
        const final = inputs;
        return &final;
    }
}

test encoded {
    var smith: Smith = .{ .in = comptime encoded(all[0])[0] };
    var buffer: [4096]u8 = undefined;
    try testing.expectEqualStrings(source_seeds[0], buffer[0..smith.slice(&buffer)]);
    try testing.expectEqualStrings(source_seeds[0], buffer[0..smith.slice(&buffer)]);
}
