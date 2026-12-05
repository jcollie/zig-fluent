// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Choosing among the translations an application ships, given the languages
//! a user asked for.
//!
//! This is the "filtering" strategy of `fluent-langneg`, the negotiation
//! library fluent.js uses. It returns every available locale that serves
//! some requested one, best first, so the result is a fallback chain: format
//! with the first bundle, and ask the next when a message is missing there.
//!
//! For each requested locale in turn, the available ones are taken in four
//! passes, each looser than the last:
//!
//!  1. **The same tag.** `pt-BR` for `pt-BR`.
//!  2. **A broader tag in the same script.** `en` for `en-GB`. But not `sr`
//!     for `sr-Latn-RS`, because plain `sr` is Cyrillic, and not `zh` for
//!     `zh-TW`, because plain `zh` is Simplified.
//!  3. **The same locale once both are filled in from CLDR's likely
//!     subtags.** `ko-KR` for `ko`, `zh-CN` for `zh`, `zh-TW` for
//!     `zh-Hant`.
//!  4. **The same language and script, any region.** `pt-BR` for `pt-PT`,
//!     `en-US` for `en-GB`, `zh-TW` for `zh-HK`.
//!
//! A different script is never a match: someone who reads Serbian in Latin
//! is not served by Cyrillic, and the application's source language is a
//! better fallback than a script they may not read. Everything a requested
//! locale matches comes before anything the next one matches, so a user who
//! asked for French before German gets French even when the German match is
//! exact and the French one is only a sibling region.

const std = @import("std");

const Locale = @import("locale.zig").Locale;

pub const Options = struct {
    /// An index into `available` to end the chain with if nothing has put it
    /// there already: the application's source language, whose translation
    /// is complete and so is the fallback of last resort.
    default: ?usize = null,
};

/// The indices of the `available` locales that serve the `requested` ones,
/// best first and each at most once, written into `out`.
///
/// `out` needs `available.len` entries to hold every match; a shorter one
/// keeps the best of them, so a one-entry `out` is the single best choice.
/// The default goes in after the matches when there is room, and so is the
/// answer when nothing matched. Nothing is allocated.
pub fn negotiate(
    requested: []const Locale,
    available: []const Locale,
    options: Options,
    out: []usize,
) []usize {
    var n: usize = 0;
    outer: for (requested) |*want| {
        const want_max = want.maximize();
        for (passes) |pass| {
            for (available, 0..) |*have, index| {
                if (n == out.len) break :outer;
                if (std.mem.findScalar(usize, out[0..n], index) != null) continue;
                if (!pass(want, &want_max, have)) continue;
                out[n] = index;
                n += 1;
            }
        }
    }

    if (options.default) |default| {
        if (n < out.len and std.mem.findScalar(usize, out[0..n], default) == null) {
            out[n] = default;
            n += 1;
        }
    }
    return out[0..n];
}

test negotiate {
    // The translations an application ships, its source language first.
    const shipped = [_]Locale{ try .parse("en-US"), try .parse("de"), try .parse("pt-BR"), try .parse("zh-TW") };
    // What a user asked for, best first: Portuguese from Portugal, then Hong
    // Kong Chinese.
    const wanted = [_]Locale{ try .parse("pt-PT"), try .parse("zh-HK") };

    // The whole chain: Brazilian Portuguese for the sibling region, Taiwan's
    // Traditional Chinese for Hong Kong's, and the source language last.
    var order: [shipped.len]usize = undefined;
    try std.testing.expectEqualSlices(usize, &.{ 2, 3, 0 }, negotiate(&wanted, &shipped, .{ .default = 0 }, &order));

    // Room for one is the single best choice...
    try std.testing.expectEqualSlices(usize, &.{2}, negotiate(&wanted, &shipped, .{ .default = 0 }, order[0..1]));
    // ...and the default when nothing matches.
    const japanese = [_]Locale{try .parse("ja")};
    try std.testing.expectEqualSlices(usize, &.{0}, negotiate(&japanese, &shipped, .{ .default = 0 }, order[0..1]));
}

const Pass = *const fn (want: *const Locale, want_max: *const Locale, have: *const Locale) bool;

const passes = [_]Pass{ exact, broader, sameMaximized, sameScript };

fn exact(want: *const Locale, _: *const Locale, have: *const Locale) bool {
    return want.eql(have);
}

/// `have` is one of `want`'s truncations, and means the same script.
fn broader(want: *const Locale, want_max: *const Locale, have: *const Locale) bool {
    var buffer: [3][]const u8 = undefined;
    const chain = want.fallbacks(&buffer);
    for (chain[1..]) |shorter| {
        if (std.mem.eql(u8, shorter, have.tag())) return sameScriptOf(want_max, &have.maximize());
    }
    return false;
}

fn sameMaximized(_: *const Locale, want_max: *const Locale, have: *const Locale) bool {
    return want_max.eql(&have.maximize());
}

fn sameScript(_: *const Locale, want_max: *const Locale, have: *const Locale) bool {
    const have_max = have.maximize();
    return std.mem.eql(u8, want_max.language(), have_max.language()) and sameScriptOf(want_max, &have_max);
}

/// Whether two maximized locales name the same script. A locale CLDR could
/// not fill in has none, and agrees with anything.
fn sameScriptOf(a: *const Locale, b: *const Locale) bool {
    const left = a.script() orelse return true;
    const right = b.script() orelse return true;
    return std.mem.eql(u8, left, right);
}

// -- tests -------------------------------------------------------------------

const testing = std.testing;

fn expectNegotiated(
    requested: []const []const u8,
    available: []const []const u8,
    options: Options,
    expected: []const []const u8,
) !void {
    var want_buffer: [8]Locale = undefined;
    for (requested, 0..) |tag, i| want_buffer[i] = try .parse(tag);
    var have_buffer: [16]Locale = undefined;
    for (available, 0..) |tag, i| have_buffer[i] = try .parse(tag);

    var out: [16]usize = undefined;
    const got = negotiate(want_buffer[0..requested.len], have_buffer[0..available.len], options, out[0..available.len]);

    var tags: [16][]const u8 = undefined;
    for (got, 0..) |index, i| tags[i] = available[index];
    testing.expectEqualDeep(expected, tags[0..got.len]) catch |err| {
        std.debug.print("got:", .{});
        for (tags[0..got.len]) |t| std.debug.print(" {s}", .{t});
        std.debug.print("\n", .{});
        return err;
    };
}

test "an exact match comes first, then broader, then siblings" {
    try expectNegotiated(
        &.{"en-GB"},
        &.{ "en-US", "en", "en-GB", "de" },
        .{},
        &.{ "en-GB", "en", "en-US" },
    );
}

test "a bare language finds the region it most likely means" {
    try expectNegotiated(&.{"ko"}, &.{ "de", "ko-KR" }, .{}, &.{"ko-KR"});
    // `zh-CN` is what `zh` means; `zh-TW` is Traditional and never matches.
    try expectNegotiated(&.{"zh"}, &.{ "zh-TW", "zh-CN" }, .{}, &.{"zh-CN"});
    try expectNegotiated(&.{"zh-Hant"}, &.{ "zh-CN", "zh-TW" }, .{}, &.{"zh-TW"});
}

test "a sibling region is better than nothing" {
    try expectNegotiated(&.{"pt-PT"}, &.{ "de", "pt-BR" }, .{}, &.{"pt-BR"});
    // Hong Kong and Taiwan share a script, and so a translation.
    try expectNegotiated(&.{"zh-HK"}, &.{ "zh-CN", "zh-TW" }, .{}, &.{"zh-TW"});
}

test "scripts are kept apart" {
    try expectNegotiated(&.{"sr-Latn-RS"}, &.{ "sr", "sr-Latn" }, .{}, &.{"sr-Latn"});
    try expectNegotiated(&.{"sr-ME"}, &.{ "sr", "sr-Latn" }, .{}, &.{"sr-Latn"});
    try expectNegotiated(&.{"sr"}, &.{ "sr-Latn", "sr-Cyrl" }, .{}, &.{"sr-Cyrl"});
    try expectNegotiated(&.{"zh-TW"}, &.{"zh"}, .{}, &.{});
}

test "the user's order wins over the quality of the match" {
    try expectNegotiated(&.{ "fr-CA", "de" }, &.{ "de", "fr" }, .{}, &.{ "fr", "de" });
}

test "the default ends the chain once" {
    try expectNegotiated(&.{"fi"}, &.{ "en-US", "fi", "de" }, .{ .default = 0 }, &.{ "fi", "en-US" });
    try expectNegotiated(&.{"en"}, &.{ "en-US", "fi" }, .{ .default = 0 }, &.{"en-US"});
    try expectNegotiated(&.{}, &.{ "en-US", "fi" }, .{ .default = 0 }, &.{"en-US"});
}

test "a short buffer keeps the best, and the default only if there is room" {
    const want = [_]Locale{try .parse("en-GB")};
    const have = [_]Locale{ try .parse("fi"), try .parse("en"), try .parse("en-GB"), try .parse("en-US") };
    var out: [2]usize = undefined;
    try testing.expectEqualSlices(usize, &.{ 2, 1 }, negotiate(&want, &have, .{ .default = 0 }, &out));
    // One entry is the single best choice, which is how most callers use it.
    try testing.expectEqualSlices(usize, &.{2}, negotiate(&want, &have, .{ .default = 0 }, out[0..1]));
    // And with nothing matched, the default.
    const nobody = [_]Locale{try .parse("ja")};
    try testing.expectEqualSlices(usize, &.{0}, negotiate(&nobody, &have, .{ .default = 0 }, out[0..1]));
    try testing.expectEqualSlices(usize, &.{}, negotiate(&want, &have, .{}, &[0]usize{}));
}
