// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! Language tags, and the order in which to look things up under them.
//!
//! A locale here is a BCP 47 tag reduced to the three subtags CLDR keys its
//! data by -- language, script and region. Extensions, variants and private
//! use are parsed and then discarded, because no table in this library is
//! keyed by them: `de-DE-u-co-phonebk` sorts differently from `de-DE` but
//! pluralizes and formats numbers identically.
//!
//! ## Why a fixed buffer
//!
//! A `Locale` owns its text in an array inside itself, so it can be copied,
//! stored and compared without an allocator anywhere in sight. The cost is 40
//! bytes; the alternative is making every lookup take an allocator, or making
//! locales borrow from a string the caller has to keep alive, and both are
//! worse deals for something usually created once at start-up.

const std = @import("std");

pub const Locale = struct {
    /// The longest a canonical tag can be: three characters of language, four
    /// of script, three of region, and the two hyphens between them.
    pub const max_tag_len = 3 + 1 + 4 + 1 + 3;

    /// The canonical tag: language, then script, then region, joined by `-`.
    text: [max_tag_len]u8 = undefined,
    len: u8 = 0,
    language_len: u8 = 0,
    script_len: u8 = 0,
    region_len: u8 = 0,

    pub const Error = error{InvalidLanguageTag};

    /// The locale to fall back on when nothing else matches.
    ///
    /// CLDR calls it `root`; it is the data every other locale inherits from,
    /// and it behaves like English without being English -- one plural
    /// category, a dot for the decimal separator, ISO-8601-ish dates.
    pub const root: Locale = parse("und") catch unreachable;

    /// Parse a BCP 47 language tag.
    ///
    /// Case is normalized as BCP 47 specifies -- language lower, script
    /// title, region upper -- so `EN-latn-us` and `en-Latn-US` are the same
    /// locale and compare equal byte for byte. `_` separates subtags as well
    /// as `-`, since that is how POSIX writes them.
    ///
    /// Only the language is checked: `error.InvalidLanguageTag` means it is
    /// not two or three letters. A script or region that is missing or
    /// malformed is simply absent, and everything after them -- variants,
    /// extensions, private use -- is dropped without being checked.
    pub fn parse(text: []const u8) Error!Locale {
        var self: Locale = .{};

        var it = std.mem.splitAny(u8, text, "-_");
        const lang = it.next() orelse return error.InvalidLanguageTag;

        // `und` is BCP 47's "undetermined", and is how root is spelled in a
        // tag. Everything else must be a two- or three-letter language code.
        if (lang.len < 2 or lang.len > 3) return error.InvalidLanguageTag;
        for (lang) |c| if (!std.ascii.isAlphabetic(c)) return error.InvalidLanguageTag;
        self.appendLower(lang);
        self.language_len = @intCast(lang.len);

        var subtag = it.next();

        if (subtag) |s| if (s.len == 4 and isAllAlphabetic(s)) {
            self.appendSeparator();
            self.text[self.len] = std.ascii.toUpper(s[0]);
            self.len += 1;
            self.appendLower(s[1..]);
            self.script_len = 4;
            subtag = it.next();
        };

        if (subtag) |s| {
            const alpha_region = s.len == 2 and isAllAlphabetic(s);
            // A numeric region is a UN M.49 area code, like `419` for Latin
            // America, which CLDR uses for locales that span countries.
            const numeric_region = s.len == 3 and isAllDigits(s);
            if (alpha_region or numeric_region) {
                self.appendSeparator();
                for (s) |c| {
                    self.text[self.len] = std.ascii.toUpper(c);
                    self.len += 1;
                }
                self.region_len = @intCast(s.len);
            }
        }

        // Whatever follows is a variant, an extension or private use. None of
        // it keys any table here, so it is dropped rather than carried around.
        return self;
    }

    test parse {
        // Case is normalized as BCP 47 says: language lower, script title,
        // region upper.
        try testing.expectEqualStrings("en-Latn-US", (try Locale.parse("EN-latn-us")).tag());
        // Underscores separate subtags too, since that is how POSIX spells them.
        try testing.expectEqualStrings("pt-BR", (try Locale.parse("pt_BR")).tag());
        // Anything that keys no table here is dropped.
        try testing.expectEqualStrings("de-DE", (try Locale.parse("de-DE-u-co-phonebk")).tag());

        try testing.expectError(error.InvalidLanguageTag, Locale.parse("e"));
        try testing.expectError(error.InvalidLanguageTag, Locale.parse("123"));
    }

    /// Append `s` to the tag, lower-cased.
    fn appendLower(self: *Locale, s: []const u8) void {
        for (s) |c| {
            self.text[self.len] = std.ascii.toLower(c);
            self.len += 1;
        }
    }

    /// Append the `-` between two subtags.
    fn appendSeparator(self: *Locale) void {
        self.text[self.len] = '-';
        self.len += 1;
    }

    /// Whether every byte of `s` is a letter.
    fn isAllAlphabetic(s: []const u8) bool {
        for (s) |c| if (!std.ascii.isAlphabetic(c)) return false;
        return true;
    }

    /// Whether every byte of `s` is a digit, which is how an M.49 region reads.
    fn isAllDigits(s: []const u8) bool {
        for (s) |c| if (!std.ascii.isDigit(c)) return false;
        return true;
    }

    /// The canonical tag, e.g. `"sr-Latn-RS"`.
    pub fn tag(self: *const Locale) []const u8 {
        return self.text[0..self.len];
    }

    test tag {
        try testing.expectEqualStrings("sr-Latn-RS", (try Locale.parse("SR-latn-rs")).tag());
        try testing.expectEqualStrings("und", Locale.root.tag());
    }

    /// The language subtag, e.g. `"en"` or `"fil"`. Always present.
    pub fn language(self: *const Locale) []const u8 {
        return self.text[0..self.language_len];
    }

    test language {
        try testing.expectEqualStrings("en", (try Locale.parse("en-Latn-US")).language());
        // Three letters is a language, not a script.
        try testing.expectEqualStrings("fil", (try Locale.parse("fil-PH")).language());
    }

    /// The script subtag in title case, e.g. `"Latn"`, or null if there is none.
    pub fn script(self: *const Locale) ?[]const u8 {
        if (self.script_len == 0) return null;
        const start = self.language_len + 1;
        return self.text[start..][0..self.script_len];
    }

    test script {
        try testing.expectEqualStrings("Latn", (try Locale.parse("sr-latn-RS")).script().?);
        try testing.expectEqual(@as(?[]const u8, null), (try Locale.parse("sr-RS")).script());
    }

    /// The region subtag in upper case, or null if there is none.
    ///
    /// Two letters is a country; three digits is a UN M.49 area, which CLDR
    /// uses for the locales that span several -- `es-419` is Latin America.
    pub fn region(self: *const Locale) ?[]const u8 {
        if (self.region_len == 0) return null;
        const start = self.len - self.region_len;
        return self.text[start..self.len];
    }

    test region {
        try testing.expectEqualStrings("US", (try Locale.parse("en-us")).region().?);
        try testing.expectEqualStrings("419", (try Locale.parse("es-419")).region().?);
        try testing.expectEqual(@as(?[]const u8, null), (try Locale.parse("en")).region());
    }

    /// Whether two locales are the same, once both have been canonicalized.
    pub fn eql(self: *const Locale, other: *const Locale) bool {
        return std.mem.eql(u8, self.tag(), other.tag());
    }

    test eql {
        const a = try Locale.parse("EN-latn-us");
        const b = try Locale.parse("en_Latn_US");
        try testing.expect(a.eql(&b));

        const c = try Locale.parse("en-GB");
        try testing.expect(!a.eql(&c));
    }

    /// `{f}` prints the canonical tag.
    pub fn format(self: Locale, w: *std.Io.Writer) std.Io.Writer.Error!void {
        try w.writeAll(self.tag());
    }

    test format {
        var buffer: [32]u8 = undefined;
        var w = std.Io.Writer.fixed(&buffer);
        try w.print("{f}", .{try Locale.parse("pt_br")});
        try testing.expectEqualStrings("pt-BR", w.buffered());
    }

    /// The tags to try, most specific first.
    ///
    /// CLDR data is inherited: a table may hold an entry for `pt-PT` and
    /// nothing for `pt-BR`, and the right answer for `pt-BR` is the one filed
    /// under `pt`. So a lookup walks this chain and takes the first hit.
    ///
    /// The chain drops one subtag at a time from the right, which is CLDR's
    /// truncation fallback. It stops short of `und`: a caller that wants to
    /// end at root does so by looking there when the chain runs out, and one
    /// that wants to try another locale in the bundle's list does that
    /// instead. Returns slices of `self`, so it borrows for as long as the
    /// locale lives.
    pub fn fallbacks(self: *const Locale, buffer: *[3][]const u8) []const []const u8 {
        var n: usize = 0;
        buffer[n] = self.tag();
        n += 1;

        if (self.region_len != 0 and self.script_len != 0) {
            // language-Script, having dropped the region.
            buffer[n] = self.text[0 .. self.language_len + 1 + self.script_len];
            n += 1;
        }
        if (self.region_len != 0 or self.script_len != 0) {
            buffer[n] = self.language();
            n += 1;
        }
        return buffer[0..n];
    }

    test fallbacks {
        var buffer: [3][]const u8 = undefined;

        const full = try Locale.parse("sr-Latn-RS");
        try expectChain(&.{ "sr-Latn-RS", "sr-Latn", "sr" }, full.fallbacks(&buffer));

        const bare = try Locale.parse("en");
        try expectChain(&.{"en"}, bare.fallbacks(&buffer));
    }

    /// Find `self` in a sorted table of tags, trying each fallback in turn.
    ///
    /// The table is the `keys` of a generated CLDR table, which the generator
    /// writes in sorted order precisely so this can be a binary search.
    pub fn lookup(self: *const Locale, keys: []const []const u8) ?usize {
        var buffer: [3][]const u8 = undefined;
        for (self.fallbacks(&buffer)) |candidate| {
            if (binarySearch(keys, candidate)) |index| return index;
        }
        return null;
    }

    test lookup {
        const keys: []const []const u8 = &.{ "en", "pt", "pt-PT", "sr" };

        // The most specific entry that exists wins...
        try testing.expectEqual(@as(?usize, 2), (try Locale.parse("pt-PT")).lookup(keys));
        // ...and a locale with no entry of its own inherits its language's.
        try testing.expectEqual(@as(?usize, 1), (try Locale.parse("pt-BR")).lookup(keys));
        try testing.expectEqual(@as(?usize, null), (try Locale.parse("zz")).lookup(keys));
    }

    /// The locale with its script and region filled in from CLDR's likely
    /// subtags, which is UTS #35's "Add Likely Subtags": `zh` is
    /// `zh-Hans-CN`, `zh-TW` is `zh-Hant-TW`, `sr-ME` is `sr-Latn-ME`.
    ///
    /// A subtag the locale already has is kept, so `en-GB` stays British
    /// however American the likely `en` is. A language CLDR has no locale
    /// data for comes back as it went in, with nothing filled in.
    pub fn maximize(self: *const Locale) Locale {
        if (self.script_len != 0 and self.region_len != 0) return self.*;

        const likely = @import("cldr/likely.zig");
        const expanded = self.lookup(likely.keys) orelse return self.*;
        const found = parse(likely.values[expanded]) catch return self.*;

        var buffer: [max_tag_len]u8 = undefined;
        var w = std.Io.Writer.fixed(&buffer);
        w.writeAll(self.language()) catch unreachable;
        if (self.script() orelse found.script()) |s| w.print("-{s}", .{s}) catch unreachable;
        if (self.region() orelse found.region()) |r| w.print("-{s}", .{r}) catch unreachable;
        return parse(w.buffered()) catch self.*;
    }

    /// Which way text in this locale runs, from the script it is written in:
    /// its own script subtag, or the one CLDR's likely subtags give it.
    ///
    /// This is what an application sets its window's direction from --
    /// `gtk_widget_set_default_direction`, `WS_EX_LAYOUTRTL`, SwiftUI's
    /// `layoutDirection` -- so that the whole interface mirrors, and not only
    /// the text inside it. It is a property of the script rather than of the
    /// language: Azerbaijani is left to right, and `az-Arab` is not. A locale
    /// whose script cannot be worked out is taken to be left to right.
    pub fn direction(self: *const Locale) Direction {
        const scripts = @import("cldr/scripts.zig");
        const code = self.maximize().script() orelse return .ltr;
        const found = std.sort.binarySearch([]const u8, scripts.rtl, code, struct {
            fn order(key: []const u8, item: []const u8) std.math.Order {
                return std.mem.order(u8, key, item);
            }
        }.order);
        return if (found != null) .rtl else .ltr;
    }

    test direction {
        const cases = [_]struct { []const u8, Direction }{
            .{ "ar", .rtl },
            .{ "ar-EG", .rtl },
            .{ "he", .rtl },
            .{ "fa-IR", .rtl },
            .{ "ur", .rtl },
            .{ "en", .ltr },
            .{ "fi", .ltr },
            .{ "zh-TW", .ltr },
            // The script decides, not the language.
            .{ "az", .ltr },
            .{ "az-Arab", .rtl },
            .{ "pa-Arab", .rtl },
            .{ "pa", .ltr },
            // Nothing known about it at all.
            .{ "qaa", .ltr },
        };
        for (cases) |case| {
            const locale = try Locale.parse(case[0]);
            try testing.expectEqual(case[1], locale.direction());
        }
        try testing.expectEqual(Direction.ltr, Locale.root.direction());
    }

    test maximize {
        const cases = [_]struct { in: []const u8, out: []const u8 }{
            .{ .in = "zh", .out = "zh-Hans-CN" },
            .{ .in = "zh-TW", .out = "zh-Hant-TW" },
            .{ .in = "zh-Hant", .out = "zh-Hant-TW" },
            .{ .in = "sr", .out = "sr-Cyrl-RS" },
            .{ .in = "sr-ME", .out = "sr-Latn-ME" },
            .{ .in = "sr-Latn", .out = "sr-Latn-RS" },
            .{ .in = "ko", .out = "ko-Kore-KR" },
            .{ .in = "en-GB", .out = "en-Latn-GB" },
            .{ .in = "pt", .out = "pt-Latn-BR" },
            .{ .in = "es-419", .out = "es-Latn-419" },
            // Already whole, and a language CLDR knows nothing of.
            .{ .in = "en-Shaw-US", .out = "en-Shaw-US" },
            .{ .in = "qaa", .out = "qaa" },
        };
        for (cases) |case| {
            const locale = try Locale.parse(case.in);
            try testing.expectEqualStrings(case.out, locale.maximize().tag());
        }
    }
};

/// Which way a locale's script runs.
pub const Direction = enum {
    /// Left to right, as Latin, Cyrillic and most scripts are.
    ltr,
    /// Right to left, as Arabic and Hebrew are.
    rtl,
};

/// One locale per formatting category.
///
/// A user need not answer "what language do you read" and "how do you write
/// numbers" the same way, and both POSIX and Windows let them answer
/// separately: `LANG=en_US.UTF-8 LC_TIME=en_GB.UTF-8` on one, a display
/// language distinct from a regional format on the other. `fluent.posix` and
/// `fluent.windows` each fill one of these in from their own platform, and
/// `fluent.system` picks whichever applies.
///
/// Null means the category was not set, or was set to something meaning "no
/// preference" -- `C` on POSIX, the invariant locale on Windows -- so the
/// caller's own default applies.
pub const Categories = struct {
    /// Which language to speak, and therefore which plural rules apply:
    /// `[one]` and `[few]` are keys the translator wrote, so they are chosen
    /// in the language of the text and not in the reader's number-formatting
    /// preference.
    messages: ?Locale = null,
    /// The separators, the digits and the grouping.
    numeric: ?Locale = null,
    /// The month names, the field order, the clock.
    time: ?Locale = null,
    /// Where the currency sign goes.
    monetary: ?Locale = null,

    /// The same locale for every category, which is what a caller with only
    /// one has.
    pub fn all(locale: Locale) Categories {
        return .{
            .messages = locale,
            .numeric = locale,
            .time = locale,
            .monetary = locale,
        };
    }

    test all {
        const every = Categories.all(try Locale.parse("de-DE"));
        try testing.expectEqualStrings("de-DE", every.messages.?.tag());
        try testing.expectEqualStrings("de-DE", every.time.?.tag());
    }
};

/// Find `needle` in a sorted table of tags.
///
/// The generated CLDR tables are written in sorted order precisely so that
/// this can be a binary search rather than a scan of several hundred entries.
fn binarySearch(keys: []const []const u8, needle: []const u8) ?usize {
    var low: usize = 0;
    var high: usize = keys.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        switch (std.mem.order(u8, keys[mid], needle)) {
            .lt => low = mid + 1,
            .gt => high = mid,
            .eq => return mid,
        }
    }
    return null;
}

// -- tests -------------------------------------------------------------------

const testing = std.testing;

/// Compare a fallback chain by content.
///
/// `expectEqualSlices` would compare the `[]const u8` elements themselves,
/// which for slices means comparing pointers -- and these point into the
/// locale, so it would fail on strings that are equal.
fn expectChain(expected: []const []const u8, actual: []const []const u8) !void {
    try testing.expectEqual(expected.len, actual.len);
    for (expected, actual) |want, got| try testing.expectEqualStrings(want, got);
}
