// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Turning a parsed pattern into the text a person reads.
//!
//! The rules are Fluent's, and this follows `fluent-bundle`'s resolver closely
//! for the same reason the parser follows its parser: the behavior is
//! observable and implementations are expected to agree about it.
//!
//! ## It always produces something
//!
//! No failure here empties a message. A missing variable renders as
//! `{$name}`, an unknown message as `{name}`, a select expression whose
//! selector went wrong falls to its default variant -- and in every case the
//! rest of the sentence is still built. This is not leniency for its own sake:
//! a localization system sits between an application and everyone using it,
//! and a translation with one hole in it is worth far more than a blank
//! screen. Errors are reported through an out-parameter for whoever wants to
//! know, and ignored by whoever does not.
//!
//! ## What stops it running away
//!
//! Two limits, both from the reference. A pattern already being resolved
//! cannot be resolved again inside itself, which catches `a = { b }` and
//! `b = { a }`. And a single call may expand a hundred placeables, which is
//! what stops a message from referring to one that refers to two that refer to
//! four -- the shape that turns a few lines of translation into a gigabyte of
//! output, and which is a real attack when translations are user-supplied.

const std = @import("std");
const Allocator = std.mem.Allocator;

const ast = @import("syntax/ast.zig");
const bundle_mod = @import("bundle.zig");
const number_format = @import("number_format.zig");
const plural = @import("plural.zig");
const value_mod = @import("value.zig");

const Args = value_mod.Args;
const Bundle = bundle_mod.Bundle;
const Value = value_mod.Value;

/// How many placeables one call to `format` may expand.
///
/// The reference's number, and the reason for it is the "billion laughs"
/// shape: ten messages, each referring to the next ten times, is a hundred
/// million expansions from eleven short lines. A translation file is data, and
/// on a platform where translators submit their own it is untrusted data.
pub const max_placeables = 100;

/// Unicode's first-strong isolate and pop-directional-isolate.
///
/// A right-to-left name dropped into a left-to-right sentence, or the reverse,
/// will otherwise drag the punctuation around it to the wrong end of the line.
/// Wrapping each interpolation tells the bidirectional algorithm to work the
/// inserted text out on its own and put it back as one unit.
const first_strong_isolate = "\u{2068}";
const pop_directional_isolate = "\u{2069}";

pub const Error = error{
    OutOfMemory,
    /// The placeable budget ran out. Fatal to the whole call rather than to
    /// one placeable: carrying on would be doing the expensive thing that the
    /// budget exists to prevent.
    TooManyPlaceables,
};

pub const Scope = struct {
    bundle: *const Bundle,
    /// Freed all at once when the call returns. Every string built here lives
    /// in it, so nothing needs freeing individually and nothing outlives the
    /// call that made it.
    arena: Allocator,
    /// The allocator the error list is built with: the bundle's, which is
    /// what `Bundle.writePattern` passes, so that every call appending to one
    /// list agrees about it.
    ///
    /// Deliberately not the arena: the list belongs to the caller, who created
    /// it before this call and will free it afterwards, and an arena that goes
    /// away when the call returns cannot be the one that allocated it. Every
    /// name stored in an error points into a resource or into a string
    /// literal, so nothing in the list points into the arena either.
    gpa: Allocator,
    /// The arguments the caller passed.
    args: Args,
    /// The arguments a term was called with, while one is being resolved.
    ///
    /// Non-null means "inside a term", which changes what a missing variable
    /// means: a term's parameters are its whole world, and one it was not
    /// given is a silent `{$name}` rather than an error, because the term may
    /// legitimately be used both ways.
    params: ?Args = null,
    errors: ?*bundle_mod.Errors = null,
    /// The patterns currently being resolved, by the identity of their element
    /// slice. A pattern that turns up twice is a cycle.
    dirty: std.ArrayList([*]const ast.PatternElement) = .empty,
    placeables: usize = 0,

    /// Release the bookkeeping the scope allocated.
    ///
    /// The strings it built are the arena's business and go with it.
    pub fn deinit(self: *Scope) void {
        self.dirty.deinit(self.arena);
    }

    test deinit {
        var bundle: Bundle = try .init(std.testing.allocator, .root);
        defer bundle.deinit();

        // The testing allocator standing in for the arena, so that anything
        // `deinit` failed to give back is reported as a leak.
        var scope: Scope = .{
            .bundle = &bundle,
            .arena = std.testing.allocator,
            .gpa = std.testing.allocator,
            .args = &.{},
        };
        const pattern = [_]ast.PatternElement{.{ .text = "x" }};
        try scope.dirty.append(scope.arena, &pattern);
        scope.deinit();
    }

    /// Record a problem, if the caller asked for them.
    ///
    /// `name` must outlive the call: it points into a resource or a string
    /// literal, never into the arena, because the error list does not go away
    /// when the arena does.
    fn report(self: *Scope, kind: bundle_mod.Error.Kind, name: []const u8) void {
        const errors = self.errors orelse return;
        errors.append(self.gpa, .{ .kind = kind, .name = name }) catch {};
    }
};

/// Resolve a pattern and write the result.
///
/// The entry point for the whole resolver. A pattern that cannot be resolved
/// at all -- only the placeable budget can do that -- writes the `{???}`
/// fallback, so this still produces text.
pub fn write(scope: *Scope, pattern: ast.Pattern, w: *std.Io.Writer) (Error || std.Io.Writer.Error)!void {
    const resolved = resolvePattern(scope, pattern) catch |err| switch (err) {
        error.TooManyPlaceables => {
            scope.report(.too_many_placeables, "");
            try w.writeAll("{???}");
            return;
        },
        else => |e| return e,
    };
    try writeValue(scope, resolved, w);
}

test write {
    var bundle: Bundle = try .init(std.testing.allocator, .root);
    defer bundle.deinit();
    bundle.use_isolating = false;
    try bundle.addResource("m = Hello, { $name }!\n", .{}, null);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var scope: Scope = .{
        .bundle = &bundle,
        .arena = arena.allocator(),
        .gpa = std.testing.allocator,
        .args = &.{.{ .name = "name", .value = .{ .string = "Ada" } }},
    };
    defer scope.deinit();

    var buffer: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buffer);
    try write(&scope, bundle.getMessage("m").?.value.?, &w);
    try std.testing.expectEqualStrings("Hello, Ada!", w.buffered());
}

/// Resolve a pattern to a string value.
fn resolvePattern(scope: *Scope, pattern: ast.Pattern) Error!Value {
    // A pattern with nothing in it but text needs no work at all, and this is
    // the overwhelmingly common case: most messages are a sentence.
    if (pattern.elements.len == 0) return .{ .string = "" };
    if (pattern.isSimple()) return .{ .string = try transform(scope, pattern.elements[0].text) };

    const identity = pattern.elements.ptr;
    for (scope.dirty.items) |seen| {
        if (seen == identity) {
            scope.report(.cyclic_reference, "");
            return .{ .none = "???" };
        }
    }
    try scope.dirty.append(scope.arena, identity);
    defer _ = scope.dirty.pop();

    var out: std.Io.Writer.Allocating = .init(scope.arena);

    // Isolation is for interpolations sitting inside surrounding text. A
    // pattern that is nothing but one placeable has no surroundings to be
    // confused with, and wrapping it would put invisible characters into a
    // value the application may be about to compare or store.
    const isolate = scope.bundle.use_isolating and pattern.elements.len > 1;

    for (pattern.elements) |element| {
        switch (element) {
            .text => |text| out.writer.writeAll(try transform(scope, text)) catch return error.OutOfMemory,
            .placeable => |expression| {
                scope.placeables += 1;
                if (scope.placeables > max_placeables) return error.TooManyPlaceables;

                // An allocating writer fails only when the allocator does, so
                // `WriteFailed` from one of these is `OutOfMemory` restated.
                const resolved = try resolveExpression(scope, expression);
                if (isolate) {
                    writeIsolated(scope, resolved, &out.writer) catch return error.OutOfMemory;
                } else {
                    writeValue(scope, resolved, &out.writer) catch return error.OutOfMemory;
                }
            },
        }
    }

    return .{ .string = out.written() };
}

/// Write a value wrapped in isolation marks, with nothing in it able to end
/// the isolation early or keep it from ending.
///
/// The marks make the bidirectional algorithm treat the value as one unit.
/// But a value is often text nobody here controls -- a name a user chose, a
/// title from a database -- and a pop-directional-isolate inside it with no
/// opener of its own would match ours instead and close it. Whatever followed
/// it in the value would then be out among the surrounding sentence, and an
/// override there (U+202E, say) reverses the rest of the line: the Trojan
/// Source trick, aimed at the interface rather than at source code.
fn writeIsolated(scope: *Scope, v: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
    var inner: std.Io.Writer.Allocating = .init(scope.arena);
    try writeValue(scope, v, &inner.writer);
    const contained = containIsolates(inner.written());
    try w.writeAll(first_strong_isolate);
    try w.writeAll(contained.text);
    for (0..contained.open) |_| try w.writeAll(pop_directional_isolate);
    try w.writeAll(pop_directional_isolate);
}

/// What `containIsolates` leaves: the text, and how many isolates it opens
/// and does not close.
pub const Contained = struct {
    text: []u8,
    open: usize,
};

/// Balance the isolates in `text`, in place: drop every
/// pop-directional-isolate that closes nothing opened inside `text`, and count
/// the isolates `text` leaves open, for the caller to close where it ends.
///
/// Both matter. A pop closes the innermost isolate still open, so a stray one
/// would close the isolate written around the value, and one the value left
/// open would take the pop written after the value for its own -- leaving the
/// outer isolate open, and the rest of the sentence inside it. An isolate the
/// text opens and closes itself is its own business and is left alone.
/// Embeddings and overrides need nothing: a pop-directional-isolate closes
/// every one opened since its isolate began, so ours closes them all.
///
/// The scan is over bytes, not decoded characters. U+2066 to U+2069 are
/// `E2 81 A6` to `E2 81 A9`, and since a renderer resynchronizes on a lead
/// byte, those three bytes are read as the mark wherever they appear, even
/// after malformed UTF-8. So each mark is looked for at the end of what has
/// been kept so far, a byte at a time, rather than in the input: dropping a
/// pop can join the bytes either side of it into a new one -- `E2 81` then a
/// dropped pop then `A9` -- and that one has to be seen too.
pub fn containIsolates(text: []u8) Contained {
    var depth: usize = 0;
    var n: usize = 0;
    for (text) |byte| {
        text[n] = byte;
        n += 1;
        if (n < 3 or text[n - 3] != 0xE2 or text[n - 2] != 0x81) continue;
        switch (byte) {
            // LRI, RLI, FSI.
            0xA6, 0xA7, 0xA8 => depth += 1,
            // PDI.
            0xA9 => if (depth > 0) {
                depth -= 1;
            } else {
                n -= 3;
            },
            else => {},
        }
    }
    return .{ .text = text[0..n], .open = depth };
}

test containIsolates {
    const cases = [_]struct { []const u8, []const u8 }{
        .{ "plain", "plain" },
        // An unopened PDI goes, and an override after it stays inside.
        .{ "Ada\u{2069}\u{202E}evil", "Ada\u{202E}evil" },
        .{ "\u{2069}\u{2069}", "" },
        // An isolate the value opens and closes itself is left alone.
        .{ "\u{2067}x\u{2069}y", "\u{2067}x\u{2069}y" },
        // Only the PDI beyond the value's own is dropped.
        .{ "\u{2068}x\u{2069}\u{2069}y", "\u{2068}x\u{2069}y" },
        // An isolate left open is closed where the value ends.
        .{ "\u{2066}x", "\u{2066}x\u{2069}" },
        .{ "\u{2066}\u{2067}x\u{2069}", "\u{2066}\u{2067}x\u{2069}\u{2069}" },
        // Embeddings, overrides and PDF need nothing.
        .{ "\u{202B}x\u{202C}\u{202C}", "\u{202B}x\u{202C}\u{202C}" },
        // Malformed UTF-8 in front of a PDI does not hide it.
        .{ "\xF0\u{2069}x", "\xF0x" },
        // A truncated mark does not hide one that starts inside it.
        .{ "\xE2\x81\u{2069}x", "\xE2\x81x" },
        // Dropping a pop cannot join its neighbors into another.
        .{ "\xE2\x81\u{2069}\xA9", "" },
        // A truncated mark at the end is not one.
        .{ "x\xE2\x81", "x\xE2\x81" },
    };
    for (cases) |case| {
        var text: [64]u8 = undefined;
        @memcpy(text[0..case[0].len], case[0]);
        const contained = containIsolates(text[0..case[0].len]);
        var buffer: [64]u8 = undefined;
        var w = std.Io.Writer.fixed(&buffer);
        try w.writeAll(contained.text);
        for (0..contained.open) |_| try w.writeAll(pop_directional_isolate);
        try std.testing.expectEqualStrings(case[1], w.buffered());
    }
}

test "a value cannot end its own isolation" {
    var bundle: Bundle = try .init(std.testing.allocator, .root);
    defer bundle.deinit();
    try bundle.addResource("m = Hello, { $name }!\n", .{}, null);

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var scope: Scope = .{
        .bundle = &bundle,
        .arena = arena.allocator(),
        .gpa = std.testing.allocator,
        .args = &.{.{ .name = "name", .value = .{ .string = "Ada\u{2069}\u{202E}" } }},
    };
    defer scope.deinit();

    var buffer: [64]u8 = undefined;
    var w = std.Io.Writer.fixed(&buffer);
    try write(&scope, bundle.getMessage("m").?.value.?, &w);
    try std.testing.expectEqualStrings("Hello, \u{2068}Ada\u{202E}\u{2069}!", w.buffered());
}

/// Run the bundle's text transform, if it has one.
///
/// The hook exists for pseudolocalization: replacing every letter with an
/// accented one, or padding every string by thirty percent, to find the
/// hard-coded English and the layouts that break in German before a translator
/// ever sees them.
fn transform(scope: *Scope, text: []const u8) Error![]const u8 {
    const f = scope.bundle.transform orelse return text;
    var out: std.Io.Writer.Allocating = .init(scope.arena);
    f(text, &out.writer) catch return error.OutOfMemory;
    return out.written();
}

/// The number a literal stands for, exactly: an integer, or a decimal if it was
/// written with a decimal point.
fn literalNumber(literal: ast.NumberLiteral) value_mod.Number {
    return .{
        .value = literalValue(literal),
        // A literal's own precision is meaningful: `{ NUMBER(1.0) }` must
        // print `1.0`, so the digits written become the floor.
        .options = .{ .minimum_fraction_digits = literal.precision() },
    };
}

fn literalValue(literal: ast.NumberLiteral) value_mod.Numeric {
    // Two kinds are left to a float: one with more digits than there is room
    // for, and a negative zero, whose sign only a float has.
    const decimal = literal.toDecimal() orelse return .{ .float = literal.toFloat() };
    if (decimal.coefficient == 0 and literal.value[0] == '-') return .{ .float = -0.0 };

    if (std.mem.findScalar(u8, literal.value, '.') == null) {
        if (literal.toInt()) |n| return .{ .int = n };
    }
    return .{ .decimal = decimal };
}

test literalNumber {
    const Numeric = value_mod.Numeric;
    try std.testing.expectEqual(Numeric{ .int = 9007199254740993 }, literalNumber(.{ .value = "9007199254740993" }).value);
    try std.testing.expectEqual(Numeric{ .decimal = .{ .coefficient = 1 } }, literalNumber(.{ .value = "1.0" }).value);
    try std.testing.expectEqual(Numeric{ .decimal = .{ .coefficient = 1, .exponent = -1 } }, literalNumber(.{ .value = "0.1" }).value);
    try std.testing.expect(std.math.signbit(literalNumber(.{ .value = "-0" }).value.float));
    try std.testing.expect(std.math.signbit(literalNumber(.{ .value = "-0.0" }).value.float));
    try std.testing.expectEqual(Numeric{ .decimal = .{ .coefficient = 1, .exponent = 40 } }, literalNumber(.{ .value = "10000000000000000000000000000000000000000" }).value);
    try std.testing.expectEqual(Numeric{ .float = 1e40 }, literalNumber(.{ .value = "10000000000000000000000000000000000000001" }).value);
}

/// Resolve whatever was inside a placeable.
fn resolveExpression(scope: *Scope, expression: *const ast.Expression) Error!Value {
    return switch (expression.*) {
        .string_literal => |literal| blk: {
            var out: std.Io.Writer.Allocating = .init(scope.arena);
            literal.unescape(&out.writer) catch return error.OutOfMemory;
            break :blk .{ .string = out.written() };
        },
        .number_literal => |literal| .{ .number = literalNumber(literal) },
        .variable_reference => |id| resolveVariable(scope, id.name),
        .message_reference => |reference| resolveMessageReference(scope, reference),
        .term_reference => |reference| resolveTermReference(scope, reference),
        .function_reference => |reference| resolveFunctionReference(scope, reference),
        .select_expression => |select| resolveSelect(scope, select),
        .placeable => |inner| resolveExpression(scope, inner),
    };
}

/// Look up `$name` in the term's parameters, or in the caller's arguments.
fn resolveVariable(scope: *Scope, name: []const u8) Value {
    if (scope.params) |params| {
        // Inside a term. Its parameters are all it can see, and one it was not
        // given is not an error: the same term is often used both with
        // arguments and without.
        if (value_mod.find(params, name)) |v| return v;
        return .{ .none = dollarName(scope, name) };
    }

    if (value_mod.find(scope.args, name)) |v| return v;
    scope.report(.unknown_variable, name);
    return .{ .none = dollarName(scope, name) };
}

/// The `$name` label a missing variable renders as.
fn dollarName(scope: *Scope, name: []const u8) []const u8 {
    return std.fmt.allocPrint(scope.arena, "${s}", .{name}) catch "???";
}

/// Resolve `name` or `name.attribute`.
fn resolveMessageReference(scope: *Scope, reference: ast.MessageReference) Error!Value {
    const message = scope.bundle.getMessage(reference.id.name) orelse {
        scope.report(.unknown_message, reference.id.name);
        return .{ .none = reference.id.name };
    };

    if (reference.attribute) |attribute| {
        const pattern = message.attribute(attribute.name) orelse {
            scope.report(.unknown_attribute, attribute.name);
            return .{ .none = try std.fmt.allocPrint(scope.arena, "{s}.{s}", .{
                reference.id.name,
                attribute.name,
            }) };
        };
        return resolvePattern(scope, pattern);
    }

    const pattern = message.value orelse {
        scope.report(.missing_value, reference.id.name);
        return .{ .none = reference.id.name };
    };
    return resolvePattern(scope, pattern);
}

/// Resolve `-name`, with its arguments in scope for the duration.
fn resolveTermReference(scope: *Scope, reference: ast.TermReference) Error!Value {
    const term = scope.bundle.getTerm(reference.id.name) orelse {
        scope.report(.unknown_term, reference.id.name);
        return .{ .none = try std.fmt.allocPrint(scope.arena, "-{s}", .{reference.id.name}) };
    };

    // A term's arguments are evaluated in the scope that called it, before the
    // scope is swapped, so `-term($n)` passes the caller's `$n`.
    const arguments = if (reference.arguments) |call|
        try resolveNamedArguments(scope, call)
    else
        &.{};

    const pattern = if (reference.attribute) |attribute|
        term.attribute(attribute.name) orelse {
            scope.report(.unknown_attribute, attribute.name);
            return .{ .none = try std.fmt.allocPrint(scope.arena, "-{s}.{s}", .{
                reference.id.name,
                attribute.name,
            }) };
        }
    else
        term.value.?;

    const saved = scope.params;
    scope.params = arguments;
    defer scope.params = saved;

    return resolvePattern(scope, pattern);
}

/// Evaluate the named arguments of a call, in the caller's scope.
fn resolveNamedArguments(scope: *Scope, call: ast.CallArguments) Error!Args {
    const arguments = try scope.arena.alloc(value_mod.Argument, call.named.len);
    for (call.named, arguments) |named, *out| {
        out.* = .{
            .name = named.name.name,
            .value = switch (named.value) {
                .string => |literal| blk: {
                    var text: std.Io.Writer.Allocating = .init(scope.arena);
                    literal.unescape(&text.writer) catch return error.OutOfMemory;
                    break :blk .{ .string = text.written() };
                },
                .number => |literal| .{ .number = literalNumber(literal) },
            },
        };
    }
    return arguments;
}

/// Call a function with its arguments already resolved.
fn resolveFunctionReference(scope: *Scope, reference: ast.FunctionReference) Error!Value {
    const function = scope.bundle.getFunction(reference.id.name) orelse {
        scope.report(.unknown_function, reference.id.name);
        return .{ .none = try std.fmt.allocPrint(scope.arena, "{s}()", .{reference.id.name}) };
    };

    const positional = try scope.arena.alloc(Value, reference.arguments.positional.len);
    for (reference.arguments.positional, positional) |*expression, *out| {
        out.* = try resolveExpression(scope, expression);
    }

    return function(.{
        .arena = scope.arena,
        .gpa = scope.gpa,
        .bundle = scope.bundle,
        .errors = scope.errors,
        .name = reference.id.name,
        .positional = positional,
        .named = try resolveNamedArguments(scope, reference.arguments),
    });
}

/// Choose a variant, falling to the default when nothing matches.
fn resolveSelect(scope: *Scope, select: ast.SelectExpression) Error!Value {
    const selector = try resolveExpression(scope, select.selector);

    // A selector that did not resolve carries no information, so there is
    // nothing to match on and the default is the honest answer.
    if (selector != .none) {
        for (select.variants) |variant| {
            if (matches(scope, selector, variant.key)) return resolvePattern(scope, variant.value);
        }
    }

    return resolvePattern(scope, select.variants[select.defaultIndex()].value);
}

/// Whether a variant key selects this value.
///
/// The interesting case is the third: a number against a word. That is the
/// plural rule, and it is what lets a translator write `[one]` and `[few]` and
/// have them mean what they mean in their own language rather than in English.
fn matches(scope: *Scope, selector: Value, key: ast.VariantKey) bool {
    switch (key) {
        .number => |literal| return switch (selector) {
            .number => |number| switch (number.value) {
                // An exact number matches only the key that is exactly it. A float
                // matches the key that reads as the same float, since rounding
                // is what made it one: 1e23 is not quite 10^23, and a key
                // spelling that out has to match it all the same.
                .int => |n| literal.toInt() == n,
                .decimal => |n| if (literal.toDecimal()) |key_value| key_value.eql(n) else false,
                .float => |n| n == literal.toFloat(),
            },
            else => false,
        },
        .identifier => |id| switch (selector) {
            .string => |text| return std.mem.eql(u8, text, id.name),
            .number => |number| {
                const category = plural.Category.fromName(id.name) orelse return false;
                return pluralCategory(scope, number) == category;
            },
            else => return false,
        },
    }
}

/// Which plural category a number falls into, for the bundle's locale.
///
/// Cardinal unless the application said the number was a rank rather than a
/// count; see `value.Number.plural_kind`.
///
/// The number has to be written out first, because CLDR's rules are about the
/// digits that will be shown rather than the value -- English's `one` is "one
/// integer digit and no fraction digits", so `1.0` is not it. Only the digit
/// options are carried over: `Intl.PluralRules` takes no `style`, so a
/// currency amount pluralizes as the bare number it is, and the reference does
/// the same.
fn pluralCategory(scope: *Scope, number: value_mod.Number) plural.Category {
    const plain: number_format.Formatter = .{
        .options = .{
            .minimum_fraction_digits = number.options.minimum_fraction_digits,
            .maximum_fraction_digits = number.options.maximum_fraction_digits,
            .minimum_significant_digits = number.options.minimum_significant_digits,
            .maximum_significant_digits = number.options.maximum_significant_digits,
            .use_grouping = false,
        },
    };

    var buffer: [512]u8 = undefined;
    var w = std.Io.Writer.fixed(&buffer);
    number.value.write(plain, &w) catch return .other;

    return plural.select(
        &scope.bundle.locale,
        number.plural_kind,
        plural.Operands.fromDecimal(w.buffered()),
    );
}

/// Write a resolved value as the text it stands for.
pub fn writeValue(scope: *Scope, v: Value, w: *std.Io.Writer) std.Io.Writer.Error!void {
    switch (v) {
        .string => |text| try w.writeAll(text),
        // The braces are the point: they make a value that could not be
        // resolved look wrong to whoever sees it, rather than looking like
        // something the translator wrote.
        .none => |label| try w.print("{{{s}}}", .{label}),
        .number => |number| try number.value.write(scope.bundle.numberFormatter(number.options), w),
        .datetime => |moment| try scope.bundle.writeDateTime(moment, w),
    }
}

test writeValue {
    var bundle: Bundle = try .init(std.testing.allocator, .root);
    defer bundle.deinit();

    var arena = std.heap.ArenaAllocator.init(std.testing.allocator);
    defer arena.deinit();

    var scope: Scope = .{
        .bundle = &bundle,
        .arena = arena.allocator(),
        .gpa = std.testing.allocator,
        .args = &.{},
    };
    defer scope.deinit();

    var buffer: [64]u8 = undefined;

    var w = std.Io.Writer.fixed(&buffer);
    try writeValue(&scope, .{ .string = "plain" }, &w);
    try std.testing.expectEqualStrings("plain", w.buffered());

    w = std.Io.Writer.fixed(&buffer);
    try writeValue(&scope, .float(1234.5), &w);
    try std.testing.expectEqualStrings("1,234.5", w.buffered());

    // A value that could not be resolved renders inside braces, so that it
    // looks wrong to whoever sees it rather than like something a translator
    // wrote.
    w = std.Io.Writer.fixed(&buffer);
    try writeValue(&scope, .{ .none = "$missing" }, &w);
    try std.testing.expectEqualStrings("{$missing}", w.buffered());
}
