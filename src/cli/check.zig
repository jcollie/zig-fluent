// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! `fluent check`: what would go wrong loading these files into a program.
//!
//! Loading a Fluent resource never fails -- that is Fluent's design -- so the
//! question is not whether the files load but what is quietly lost when they
//! do. An entry that does not parse is skipped. A name defined twice keeps
//! its first definition. A reference to something that is not there renders
//! as `{name}` in front of a user. Each of those is an error here, because
//! each changes what the program shows.

const std = @import("std");
const Allocator = std.mem.Allocator;

const fluent = @import("fluent");
const ast = fluent.syntax.ast;
const plural = fluent.plural;

const direction = @import("direction.zig");
const load = @import("load.zig");
const bundle_mod = @import("bundle.zig");
const Bundle = bundle_mod.Bundle;
const Definition = bundle_mod.Definition;
const locate = bundle_mod.locate;
const report_mod = @import("report.zig");
const Report = report_mod.Report;

pub const Options = struct {
    /// The language the files are written in, for the plural checks. Null
    /// skips them.
    locale: ?fluent.Locale = null,
    /// Functions the application adds to its bundle, beyond the builtins.
    functions: []const []const u8 = &.{},
    /// What to call the files in a note about the locale: the path named on
    /// the command line.
    name: []const u8 = "",
};

/// Check `files` as one bundle, adding what is found to `report`.
pub fn run(report: *Report, gpa: Allocator, files: []const *const load.File, options: Options) Allocator.Error!void {
    const arena = report.arena;

    for (files) |file| try report.addJunk(file.path, file.resource);

    const bundle = try Bundle.build(arena, files, report);

    var builtins = try fluent.Bundle.init(gpa, .root);
    defer builtins.deinit();

    var checker: Checker = .{
        .report = report,
        .arena = arena,
        .bundle = &bundle,
        .builtins = &builtins,
        .options = options,
    };

    for (bundle.messages.values()) |*d| try checker.definition(d);
    for (bundle.terms.values()) |*d| try checker.definition(d);

    try checker.cycles();

    for (bundle.terms.values()) |d| {
        if (checker.used_terms.contains(d.id.name)) continue;
        try report.add(d.at(), .{ .check = .@"unused-term" }, &.{}, "term -{s} is never used", .{d.id.name});
    }

    if (checker.plural_selects > 0 and options.locale == null) {
        try report.remark(.{ .path = options.name }, "plural categories not checked: no locale could be inferred from the path; pass --locale", .{});
    } else if (checker.plural_selects > 0 and checker.no_rules) {
        try report.remark(.{ .path = options.name }, "plural categories not checked: CLDR has no plural rules for {s}", .{options.locale.?.tag()});
    }
}

const Checker = struct {
    report: *Report,
    arena: Allocator,
    bundle: *const Bundle,
    builtins: *const fluent.Bundle,
    options: Options,
    /// Terms something refers to, whether or not that something is used.
    used_terms: std.StringHashMapUnmanaged(void) = .empty,
    /// How many select expressions looked like they choose a plural form.
    plural_selects: usize = 0,
    /// Whether the locale turned out to have no rules for a kind asked about.
    no_rules: bool = false,

    /// What is being checked, for the visitor.
    current: *const Definition = undefined,

    fn definition(self: *Checker, d: *const Definition) Allocator.Error!void {
        self.current = d;
        try self.commentsInPattern(d);
        if (d.value) |value| {
            try self.emptyValue(d, value, null);
            try self.directionControls(d, value, null);
            try self.baseDirection(d, value, null);
            try bundle_mod.walk(value, self);
        }
        for (d.attributes) |a| {
            try self.emptyValue(d, a.value, a.id);
            try self.directionControls(d, a.value, a.id);
            try self.baseDirection(d, a.value, a.id);
            try bundle_mod.walk(a.value, self);
        }
    }

    /// Where a pattern of `d` is, and what to call it.
    fn patternAt(d: *const Definition, attribute: ?ast.Identifier) report_mod.Location {
        return if (attribute) |a| locate(d.file, a.span.start) else d.at();
    }

    /// The name of a pattern of `d` in a sentence: `message m`, `attribute
    /// m.title`, `term -t`.
    fn patternName(self: *Checker, d: *const Definition, attribute: ?ast.Identifier) Allocator.Error![]const u8 {
        const sigil = if (d.kind == .term) "-" else "";
        if (attribute) |a| return std.fmt.allocPrint(self.arena, "attribute {s}{s}.{s}", .{ sigil, d.id.name, a.name });
        return std.fmt.allocPrint(self.arena, "{s} {s}{s}", .{ @tagName(d.kind), sigil, d.id.name });
    }

    /// Report a directional control that a pattern opens and never closes,
    /// or closes without having opened. Each variant of a select expression
    /// is checked on its own, since only one of them is ever shown.
    fn directionControls(self: *Checker, d: *const Definition, pattern: ast.Pattern, attribute: ?ast.Identifier) Allocator.Error!void {
        try self.balancePattern(d, pattern, attribute, null);
    }

    fn balancePattern(self: *Checker, d: *const Definition, pattern: ast.Pattern, attribute: ?ast.Identifier, variant: ?ast.VariantKey) Allocator.Error!void {
        var balance: direction.Balance = .{};
        for (pattern.elements) |element| switch (element) {
            .text => |t| try balance.scan(self.arena, t),
            .placeable => |e| try self.balanceExpression(d, e, attribute, &balance),
        };
        const problem = balance.finish() orelse return;

        const name = try self.patternName(d, attribute);
        var where: []const u8 = name;
        if (variant) |key| where = switch (key) {
            .identifier => |id| try std.fmt.allocPrint(self.arena, "variant [{s}] in {s}", .{ id.name, name }),
            .number => |n| try std.fmt.allocPrint(self.arena, "variant [{s}] in {s}", .{ n.value, name }),
        };
        const code: report_mod.Code = .{ .check = .@"unbalanced-direction-control" };
        // A variant's key, where it has a place of its own.
        const at = if (variant) |key| switch (key) {
            .identifier => |id| locate(d.file, id.span.start),
            .number => patternAt(d, attribute),
        } else patternAt(d, attribute);
        switch (problem) {
            .unclosed => |c| try self.report.add(at, code, &.{}, "{s} opens {s} and never closes it, so it carries on into whatever follows", .{ where, c.name() }),
            .stray => |c| try self.report.add(at, code, &.{}, "{s} has {s} closing nothing it opened, so it closes something around it instead", .{ where, c.name() }),
        }
    }

    fn balanceExpression(self: *Checker, d: *const Definition, e: *const ast.Expression, attribute: ?ast.Identifier, balance: *direction.Balance) Allocator.Error!void {
        switch (e.*) {
            .string_literal => |literal| {
                var out: std.Io.Writer.Allocating = .init(self.arena);
                literal.unescape(&out.writer) catch return error.OutOfMemory;
                try balance.scan(self.arena, out.written());
            },
            .placeable => |inner| try self.balanceExpression(d, inner, attribute, balance),
            .select_expression => |s| for (s.variants) |v| {
                try self.balancePattern(d, v.value, attribute, v.key);
            },
            else => {},
        }
    }

    /// Warn when a message's text starts in the direction opposite its
    /// locale's while having text in both. Only messages: a term is only
    /// ever interpolated, and so isolated.
    fn baseDirection(self: *Checker, d: *const Definition, pattern: ast.Pattern, attribute: ?ast.Identifier) Allocator.Error!void {
        if (d.kind != .message) return;
        const locale = self.options.locale orelse return;
        const expected = locale.direction();
        if (!try direction.wrongBase(self.arena, pattern, expected)) return;

        const name = try self.patternName(d, attribute);
        const mark, const runs, const other = switch (expected) {
            .rtl => .{ "U+200F RIGHT-TO-LEFT MARK", "right to left", "left to right" },
            .ltr => .{ "U+200E LEFT-TO-RIGHT MARK", "left to right", "right to left" },
        };
        try self.report.add(patternAt(d, attribute), .{ .check = .@"opposite-base-direction" }, &.{}, "{s} starts {s} though {s} runs {s}, so where direction is taken from the text it is laid out backwards; start it with {s}", .{ name, other, locale.tag(), runs, mark });
    }

    fn emptyValue(self: *Checker, d: *const Definition, pattern: ast.Pattern, attribute: ?ast.Identifier) Allocator.Error!void {
        if (d.kind != .message) return;
        for (pattern.elements) |element| switch (element) {
            .text => |t| if (!isBlank(t)) return,
            .placeable => |e| switch (e.*) {
                .string_literal => |l| if (!isBlank(l.value)) return,
                else => return,
            },
        };
        if (attribute) |a| {
            try self.report.add(locate(d.file, a.span.start), .{ .check = .@"empty-value" }, &.{}, "attribute {s}.{s} is empty", .{ d.id.name, a.name });
        } else {
            try self.report.add(d.at(), .{ .check = .@"empty-value" }, &.{}, "message {s} is empty", .{d.id.name});
        }
    }

    /// Warn about an indented line that starts with `#`.
    ///
    /// It looks like a comment, and the grammar says it is not: a comment
    /// starts in the first column, and an indented line inside an entry
    /// continues whatever pattern is open above it. So a `# note` between two
    /// attributes quietly becomes the last line of the first one's text,
    /// which loads without complaint and shows up in the program. Found in
    /// the source rather than the tree, because the tree has already made it
    /// text.
    fn commentsInPattern(self: *Checker, d: *const Definition) Allocator.Error!void {
        const source = d.file.resource.source;
        const entry = d.span.slice(source);
        var offset: usize = d.span.start;
        var lines = std.mem.splitScalar(u8, entry, '\n');
        while (lines.next()) |line| : (offset += line.len + 1) {
            if (line.len == 0 or line[0] != ' ') continue;
            const indent = std.mem.indexOfNone(u8, line, " ") orelse continue;
            if (line[indent] != '#') continue;

            const at = offset + indent;
            // Whose text it has become: the last attribute that starts before
            // it, or else the value.
            var owner: ?[]const u8 = null;
            for (d.attributes) |a| {
                if (a.span.start < at) owner = a.id.name;
            }
            const sigil = if (d.kind == .term) "-" else "";
            if (owner) |attribute| {
                try self.report.add(locate(d.file, at), .{ .check = .@"comment-in-pattern" }, &.{}, "this indented line is text in attribute {s}{s}.{s}, not a comment; a comment starts in the first column", .{ sigil, d.id.name, attribute });
            } else {
                try self.report.add(locate(d.file, at), .{ .check = .@"comment-in-pattern" }, &.{}, "this indented line is text in {s}{s}, not a comment; a comment starts in the first column", .{ sigil, d.id.name });
            }
        }
    }

    fn isBlank(text: []const u8) bool {
        for (text) |c| if (!std.ascii.isWhitespace(c)) return false;
        return true;
    }

    /// The visitor's one method: look at one expression.
    pub fn expression(self: *Checker, e: *const ast.Expression, in_term_call: bool) Allocator.Error!void {
        _ = in_term_call;
        const file = self.current.file;
        switch (e.*) {
            .message_reference => |r| {
                const target = self.bundle.messages.get(r.id.name) orelse {
                    return self.report.add(locate(file, r.id.span.start), .{ .check = .@"unknown-message" }, &.{}, "unknown message: {s}", .{r.id.name});
                };
                if (r.attribute) |a| {
                    if (target.attribute(a.name) == null) {
                        const there = try self.report.note(target.at(), "{s} is defined here", .{r.id.name});
                        try self.report.add(locate(file, a.span.start), .{ .check = .@"unknown-attribute" }, &.{there}, "message {s} has no attribute {s}", .{ r.id.name, a.name });
                    }
                } else if (target.value == null) {
                    const there = try self.report.note(target.at(), "{s} is defined here", .{r.id.name});
                    try self.report.add(locate(file, r.id.span.start), .{ .check = .@"no-value" }, &.{there}, "message {s} has attributes but no value to show", .{r.id.name});
                }
            },
            .term_reference => |r| {
                try self.used_terms.put(self.arena, r.id.name, {});
                const target = self.bundle.terms.get(r.id.name) orelse {
                    return self.report.add(locate(file, r.id.span.start), .{ .check = .@"unknown-term" }, &.{}, "unknown term: -{s}", .{r.id.name});
                };
                if (r.attribute) |a| {
                    if (target.attribute(a.name) == null) {
                        const there = try self.report.note(target.at(), "-{s} is defined here", .{r.id.name});
                        try self.report.add(locate(file, a.span.start), .{ .check = .@"unknown-attribute" }, &.{there}, "term -{s} has no attribute {s}", .{ r.id.name, a.name });
                    }
                }
            },
            .function_reference => |r| {
                if (self.builtins.getFunction(r.id.name) != null) return;
                for (self.options.functions) |name| {
                    if (std.mem.eql(u8, name, r.id.name)) return;
                }
                try self.report.add(locate(file, r.id.span.start), .{ .check = .@"unknown-function" }, &.{}, "unknown function: {s}() (declare one the application adds with --function {s})", .{ r.id.name, r.id.name });
            },
            .select_expression => |s| try self.pluralSelect(s),
            else => {},
        }
    }

    /// Check the keys of a select expression that chooses a plural form
    /// against the categories the language has.
    fn pluralSelect(self: *Checker, s: ast.SelectExpression) Allocator.Error!void {
        const kind = pluralKind(s.selector) orelse return;

        // Only a select whose every named key is a plural category is taken
        // to be choosing a plural form. `[masculine]` means it selects on
        // something else, and its keys are none of this check's business.
        var first_key: ?ast.Identifier = null;
        for (s.variants) |v| switch (v.key) {
            .identifier => |id| {
                if (plural.Category.fromName(id.name) == null) return;
                if (first_key == null) first_key = id;
            },
            .number => {},
        };
        const anchor = first_key orelse return;

        self.plural_selects += 1;
        const locale = self.options.locale orelse return;
        const available = plural.categories(&locale, kind) orelse {
            self.no_rules = true;
            return;
        };

        const file = self.current.file;
        var present: std.EnumSet(plural.Category) = .empty;
        for (s.variants) |v| {
            if (v.key != .identifier) continue;
            const category = plural.Category.fromName(v.key.identifier.name).?;
            present.insert(category);
            if (!available.contains(category)) {
                try self.report.add(
                    locate(file, v.key.identifier.span.start),
                    .{ .check = .@"invalid-plural-category" },
                    &.{},
                    "{s} has no {s} plural category {s}; this variant is never chosen for a number",
                    .{ locale.tag(), @tagName(kind), category.name() },
                );
            }
        }

        if (!self.report.pedantic) return;
        var it = available.iterator();
        while (it.next()) |category| {
            if (category == .other or present.contains(category)) continue;
            try self.report.add(
                locate(file, anchor.span.start),
                .{ .check = .@"missing-plural-category" },
                &.{},
                "no variant for the {s} plural category {s}, which {s} uses; the default variant is shown instead",
                .{ @tagName(kind), category.name(), locale.tag() },
            );
        }
    }

    // -- cycles -------------------------------------------------------------

    const Node = struct {
        definition: *const Definition,
        attribute: ?[]const u8,

        fn pattern(self: Node) ?ast.Pattern {
            if (self.attribute) |attribute_name| {
                const a = self.definition.attribute(attribute_name) orelse return null;
                return a.value;
            }
            return self.definition.value;
        }

        fn name(self: Node, arena: Allocator) Allocator.Error![]const u8 {
            const sigil: []const u8 = if (self.definition.kind == .term) "-" else "";
            if (self.attribute) |a| return std.fmt.allocPrint(arena, "{s}{s}.{s}", .{ sigil, self.definition.id.name, a });
            return std.fmt.allocPrint(arena, "{s}{s}", .{ sigil, self.definition.id.name });
        }
    };

    const State = enum { visiting, done };

    /// Find every pattern that refers back to itself, directly or through
    /// others, and report each loop once, at the reference that closes it.
    fn cycles(self: *Checker) Allocator.Error!void {
        var states: std.StringHashMapUnmanaged(State) = .empty;
        var path: std.ArrayList([]const u8) = .empty;
        for (self.bundle.messages.values()) |*d| try self.visitAll(d, &states, &path);
        for (self.bundle.terms.values()) |*d| try self.visitAll(d, &states, &path);
    }

    fn visitAll(self: *Checker, d: *const Definition, states: *std.StringHashMapUnmanaged(State), path: *std.ArrayList([]const u8)) Allocator.Error!void {
        try self.visit(.{ .definition = d, .attribute = null }, states, path);
        for (d.attributes) |a| try self.visit(.{ .definition = d, .attribute = a.id.name }, states, path);
    }

    fn visit(self: *Checker, node: Node, states: *std.StringHashMapUnmanaged(State), path: *std.ArrayList([]const u8)) Allocator.Error!void {
        const key = try node.name(self.arena);
        if (states.get(key) != null) return;
        const pattern = node.pattern() orelse return;

        try states.put(self.arena, key, .visiting);
        try path.append(self.arena, key);

        var collector: References = .{ .arena = self.arena };
        try bundle_mod.walk(pattern, &collector);

        for (collector.found.items) |reference| {
            const target_definition = switch (reference.kind) {
                .message => self.bundle.messages.getPtr(reference.id.name),
                .term => self.bundle.terms.getPtr(reference.id.name),
            } orelse continue;
            const target: Node = .{
                .definition = target_definition,
                .attribute = if (reference.attribute) |a| a.name else null,
            };
            const target_key = try target.name(self.arena);
            if (states.get(target_key)) |state| {
                if (state == .visiting) try self.reportCycle(node, reference.id, path.items, target_key);
                continue;
            }
            try self.visit(target, states, path);
        }

        _ = path.pop();
        try states.put(self.arena, key, .done);
    }

    fn reportCycle(self: *Checker, node: Node, at: ast.Identifier, path: []const []const u8, back_to: []const u8) Allocator.Error!void {
        var start: usize = 0;
        for (path, 0..) |p, i| {
            if (std.mem.eql(u8, p, back_to)) start = i;
        }
        var text: std.ArrayList(u8) = .empty;
        for (path[start..]) |p| {
            try text.appendSlice(self.arena, p);
            try text.appendSlice(self.arena, " -> ");
        }
        try text.appendSlice(self.arena, back_to);
        try self.report.add(locate(node.definition.file, at.span.start), .{ .check = .@"cyclic-reference" }, &.{}, "cyclic reference: {s}", .{text.items});
    }
};

/// The messages and terms a pattern refers to.
const References = struct {
    arena: Allocator,
    found: std.ArrayList(Reference) = .empty,

    const Reference = struct {
        kind: Definition.Kind,
        id: ast.Identifier,
        attribute: ?ast.Identifier,
    };

    pub fn expression(self: *References, e: *const ast.Expression, in_term_call: bool) Allocator.Error!void {
        _ = in_term_call;
        switch (e.*) {
            .message_reference => |r| try self.found.append(self.arena, .{ .kind = .message, .id = r.id, .attribute = r.attribute }),
            .term_reference => |r| try self.found.append(self.arena, .{ .kind = .term, .id = r.id, .attribute = r.attribute }),
            else => {},
        }
    }
};

/// Which plural rules a selector chooses by, if it chooses by number at all.
fn pluralKind(selector: *const ast.Expression) ?plural.Kind {
    return switch (selector.*) {
        .variable_reference, .number_literal => .cardinal,
        .function_reference => |f| {
            if (!std.mem.eql(u8, f.id.name, "NUMBER")) return null;
            for (f.arguments.named) |n| {
                if (!std.mem.eql(u8, n.name.name, "type")) continue;
                if (n.value == .string and std.mem.eql(u8, n.value.string.value, "ordinal")) return .ordinal;
            }
            return .cardinal;
        },
        .placeable => |inner| pluralKind(inner),
        else => null,
    };
}

// -- tests -------------------------------------------------------------------

fn expectFindings(source: []const u8, locale: ?[]const u8, pedantic: bool, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();

    var file: load.File = .{ .path = "t.ftl", .relative = "t.ftl", .resource = try fluent.syntax.parse(gpa, source) };
    defer file.resource.deinit();

    var report: Report = .{ .arena = arena.allocator(), .pedantic = pedantic };
    try run(&report, gpa, &.{&file}, .{
        .locale = if (locale) |l| try fluent.Locale.parse(l) else null,
        .name = "t.ftl",
    });
    report.sort();

    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    try report.writeText(&out.writer);
    try std.testing.expectEqualStrings(expected, out.written());
}

test "a clean file has nothing to say" {
    try expectFindings(
        \\-brand = Fototresor
        \\hello = Welcome to { -brand }, { $name }!
        \\photos = { $n ->
        \\    [one] One photo
        \\   *[other] { NUMBER($n) } photos
        \\ }
        \\
    , "en", true, "");
}

test "references to what is not there" {
    try expectFindings(
        \\a = { b } { -c } { d.e } { FOO() }
        \\d = D
        \\
    , null, false,
        \\t.ftl:1:7: error[unknown-message]: unknown message: b
        \\t.ftl:1:14: error[unknown-term]: unknown term: -c
        \\t.ftl:1:22: error[unknown-attribute]: message d has no attribute e
        \\t.ftl:2:1: note: d is defined here
        \\t.ftl:1:28: error[unknown-function]: unknown function: FOO() (declare one the application adds with --function FOO)
        \\4 errors, 0 warnings
        \\
    );
}

test "a loop of references is reported once" {
    try expectFindings(
        \\a = { b }
        \\b = { a }
        \\c = { c }
        \\
    , null, false,
        \\t.ftl:2:7: error[cyclic-reference]: cyclic reference: a -> b -> a
        \\t.ftl:3:7: error[cyclic-reference]: cyclic reference: c -> c
        \\2 errors, 0 warnings
        \\
    );
}

test "plural categories the language does not have" {
    const source =
        \\a = { $n ->
        \\    [one] One
        \\    [few] Few
        \\   *[other] Many
        \\ }
        \\g = { $g ->
        \\    [masculine] He
        \\   *[other] They
        \\ }
        \\
    ;
    try expectFindings(source, "en", false,
        \\t.ftl:3:6: error[invalid-plural-category]: en has no cardinal plural category few; this variant is never chosen for a number
        \\1 error, 0 warnings
        \\
    );
    // Polish has `few`, and `many` too, which only --pedantic asks about.
    try expectFindings(source, "pl", true,
        \\t.ftl:2:6: warning[missing-plural-category]: no variant for the cardinal plural category many, which pl uses; the default variant is shown instead
        \\0 errors, 1 warning
        \\
    );
    try expectFindings(source, null, false,
        \\t.ftl: note: plural categories not checked: no locale could be inferred from the path; pass --locale
        \\
    );
}

test "duplicates, empties and unused terms" {
    try expectFindings(
        \\-unused = Nobody
        \\a = A
        \\a = Again
        \\b = { "" }
        \\c =
        \\    .label = { "  " }
        \\d = { c }
        \\
    , null, false,
        \\t.ftl:1:2: warning[unused-term]: term -unused is never used
        \\t.ftl:3:1: error[duplicate-message]: message a is already defined; this one is ignored
        \\t.ftl:2:1: note: first defined here; this definition is the one that is used
        \\t.ftl:4:1: warning[empty-value]: message b is empty
        \\t.ftl:6:6: warning[empty-value]: attribute c.label is empty
        \\t.ftl:7:7: error[no-value]: message c has attributes but no value to show
        \\t.ftl:5:1: note: c is defined here
        \\2 errors, 3 warnings
        \\
    );
}

test "an indented # is text, not a comment" {
    try expectFindings(
        \\m = Value
        \\    .first = One
        \\    # a note about second
        \\    .second = Two
        \\n =
        \\    # not a comment either
        \\    Text
        \\# A real comment
        \\o = Fine
        \\
    , null, false,
        \\t.ftl:3:5: warning[comment-in-pattern]: this indented line is text in attribute m.first, not a comment; a comment starts in the first column
        \\t.ftl:6:5: warning[comment-in-pattern]: this indented line is text in n, not a comment; a comment starts in the first column
        \\0 errors, 2 warnings
        \\
    );
}

test "directional controls a pattern leaves unbalanced" {
    try expectFindings(
        \\balanced = a ‫b‬ c { "\\u2067" }x{ "\\u2069" }
        \\open = name: ⁧
        \\stray = done⁩
        \\m = ok
        \\    .title = ‮evil
        \\s = { $kind ->
        \\    [short] ‬
        \\   *[long] fine
        \\ }
        \\
    , null, false,
        \\t.ftl:2:1: error[unbalanced-direction-control]: message open opens U+2067 RIGHT-TO-LEFT ISOLATE and never closes it, so it carries on into whatever follows
        \\t.ftl:3:1: error[unbalanced-direction-control]: message stray has U+2069 POP DIRECTIONAL ISOLATE closing nothing it opened, so it closes something around it instead
        \\t.ftl:5:6: error[unbalanced-direction-control]: attribute m.title opens U+202E RIGHT-TO-LEFT OVERRIDE and never closes it, so it carries on into whatever follows
        \\t.ftl:7:6: error[unbalanced-direction-control]: variant [short] in message s has U+202C POP DIRECTIONAL FORMATTING closing nothing it opened, so it closes something around it instead
        \\4 errors, 0 warnings
        \\
    );
}

test "a message that starts against its locale's direction" {
    try expectFindings(
        \\-brand = Firefox
        \\wrong = Firefox הוא דפדפן
        \\right = הדפדפן Firefox
        \\term-first = { -brand } הוא דפדפן
        \\marked = ‏Firefox הוא דפדפן
        \\latin = Firefox
        \\
    , "he", false,
        \\t.ftl:2:1: warning[opposite-base-direction]: message wrong starts left to right though he runs right to left, so where direction is taken from the text it is laid out backwards; start it with U+200F RIGHT-TO-LEFT MARK
        \\0 errors, 1 warning
        \\
    );
}
