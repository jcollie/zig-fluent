// SPDX-FileCopyrightText: © 2026 Jeffrey C. Ollie <jeff@ocjtech.us>
// SPDX-License-Identifier: MIT

//! A set of files seen the way a running program would see them once loaded:
//! one namespace of messages and one of terms, the first definition of a name
//! winning, as `Bundle.addResource` has it.
//!
//! The checks need this rather than the files one at a time, because a
//! message in one file may refer to a term in another, and a name defined in
//! two files is a problem neither file has on its own.

const std = @import("std");
const Allocator = std.mem.Allocator;

const fluent = @import("fluent");
const ast = fluent.syntax.ast;

const load = @import("load.zig");
const report_mod = @import("report.zig");
const Report = report_mod.Report;
const Location = report_mod.Location;

/// A message or a term, and where it came from.
pub const Definition = struct {
    file: *const load.File,
    kind: Kind,
    id: ast.Identifier,
    value: ?ast.Pattern,
    attributes: []const ast.Attribute,
    /// The whole entry in its file, from any comment attached to it to the
    /// end of its last attribute.
    span: ast.Span,

    pub const Kind = enum { message, term };

    pub fn attribute(self: Definition, name: []const u8) ?ast.Attribute {
        for (self.attributes) |a| {
            if (std.mem.eql(u8, a.id.name, name)) return a;
        }
        return null;
    }

    /// Where the definition's name is.
    pub fn at(self: Definition) Location {
        return locate(self.file, self.id.span.start);
    }
};

pub fn locate(file: *const load.File, offset: usize) Location {
    return .{ .path = file.path, .source = file.resource.source, .offset = offset };
}

pub const Bundle = struct {
    messages: std.StringArrayHashMapUnmanaged(Definition) = .empty,
    terms: std.StringArrayHashMapUnmanaged(Definition) = .empty,

    /// Gather the definitions in `files`, reporting a name defined twice if
    /// `report` is given.
    pub fn build(arena: Allocator, files: []const *const load.File, report: ?*Report) Allocator.Error!Bundle {
        var self: Bundle = .{};
        for (files) |file| {
            for (file.resource.body) |entry| switch (entry) {
                .message => |m| try self.define(arena, &self.messages, .{
                    .file = file,
                    .kind = .message,
                    .id = m.id,
                    .value = m.value,
                    .attributes = m.attributes,
                    .span = m.span,
                }, report),
                .term => |t| try self.define(arena, &self.terms, .{
                    .file = file,
                    .kind = .term,
                    .id = t.id,
                    .value = t.value,
                    .attributes = t.attributes,
                    .span = t.span,
                }, report),
                .comment, .junk => {},
            };
        }
        return self;
    }

    fn define(
        self: *Bundle,
        arena: Allocator,
        into: *std.StringArrayHashMapUnmanaged(Definition),
        definition: Definition,
        report: ?*Report,
    ) Allocator.Error!void {
        _ = self;
        const slot = try into.getOrPut(arena, definition.id.name);
        if (!slot.found_existing) {
            slot.value_ptr.* = definition;
            return;
        }
        const r = report orelse return;
        const first = try r.note(slot.value_ptr.at(), "first defined here; this definition is the one that is used", .{});
        switch (definition.kind) {
            .message => try r.add(definition.at(), .{ .check = .@"duplicate-message" }, &.{first}, "message {s} is already defined; this one is ignored", .{definition.id.name}),
            .term => try r.add(definition.at(), .{ .check = .@"duplicate-term" }, &.{first}, "term -{s} is already defined; this one is ignored", .{definition.id.name}),
        }
    }
};

/// Call `visitor.expression(expr, in_term_call)` for every expression in
/// `pattern`, however deeply nested.
///
/// `in_term_call` is true for the positional arguments of a term reference,
/// which Fluent evaluates nothing of: a term sees only its named arguments,
/// and those are literals.
pub fn walk(pattern: ast.Pattern, visitor: anytype) Allocator.Error!void {
    for (pattern.elements) |element| switch (element) {
        .text => {},
        .placeable => |e| try walkExpression(e, visitor, false),
    };
}

fn walkExpression(expression: *const ast.Expression, visitor: anytype, in_term_call: bool) Allocator.Error!void {
    try visitor.expression(expression, in_term_call);
    switch (expression.*) {
        .string_literal, .number_literal, .variable_reference, .message_reference => {},
        .term_reference => |r| if (r.arguments) |args| {
            for (args.positional) |*a| try walkExpression(a, visitor, true);
        },
        .function_reference => |r| {
            for (r.arguments.positional) |*a| try walkExpression(a, visitor, in_term_call);
        },
        .select_expression => |s| {
            try walkExpression(s.selector, visitor, in_term_call);
            for (s.variants) |v| try walk(v.value, visitor);
        },
        .placeable => |inner| try walkExpression(inner, visitor, in_term_call),
    }
}

/// Whether two patterns say the same thing, however they were laid out.
pub fn patternsEqual(a: ast.Pattern, b: ast.Pattern) bool {
    if (a.elements.len != b.elements.len) return false;
    for (a.elements, b.elements) |x, y| {
        switch (x) {
            .text => |t| if (y != .text or !std.mem.eql(u8, t, y.text)) return false,
            .placeable => |e| if (y != .placeable or !expressionsEqual(e, y.placeable)) return false,
        }
    }
    return true;
}

fn expressionsEqual(a: *const ast.Expression, b: *const ast.Expression) bool {
    if (std.meta.activeTag(a.*) != std.meta.activeTag(b.*)) return false;
    return switch (a.*) {
        .string_literal => |l| std.mem.eql(u8, l.value, b.string_literal.value),
        .number_literal => |l| std.mem.eql(u8, l.value, b.number_literal.value),
        .variable_reference => |id| std.mem.eql(u8, id.name, b.variable_reference.name),
        .message_reference => |r| std.mem.eql(u8, r.id.name, b.message_reference.id.name) and
            optionalNamesEqual(r.attribute, b.message_reference.attribute),
        .term_reference => |r| std.mem.eql(u8, r.id.name, b.term_reference.id.name) and
            optionalNamesEqual(r.attribute, b.term_reference.attribute) and
            optionalArgumentsEqual(r.arguments, b.term_reference.arguments),
        .function_reference => |r| std.mem.eql(u8, r.id.name, b.function_reference.id.name) and
            argumentsEqual(r.arguments, b.function_reference.arguments),
        .select_expression => |s| blk: {
            const t = b.select_expression;
            if (!expressionsEqual(s.selector, t.selector)) break :blk false;
            if (s.variants.len != t.variants.len) break :blk false;
            for (s.variants, t.variants) |v, w| {
                if (v.default != w.default) break :blk false;
                if (!keysEqual(v.key, w.key)) break :blk false;
                if (!patternsEqual(v.value, w.value)) break :blk false;
            }
            break :blk true;
        },
        .placeable => |inner| expressionsEqual(inner, b.placeable),
    };
}

fn optionalNamesEqual(a: ?ast.Identifier, b: ?ast.Identifier) bool {
    if (a == null or b == null) return a == null and b == null;
    return std.mem.eql(u8, a.?.name, b.?.name);
}

fn optionalArgumentsEqual(a: ?ast.CallArguments, b: ?ast.CallArguments) bool {
    if (a == null or b == null) return a == null and b == null;
    return argumentsEqual(a.?, b.?);
}

fn argumentsEqual(a: ast.CallArguments, b: ast.CallArguments) bool {
    if (a.positional.len != b.positional.len or a.named.len != b.named.len) return false;
    for (a.positional, b.positional) |*x, *y| if (!expressionsEqual(x, y)) return false;
    for (a.named, b.named) |x, y| {
        if (!std.mem.eql(u8, x.name.name, y.name.name)) return false;
        if (std.meta.activeTag(x.value) != std.meta.activeTag(y.value)) return false;
        const xv = switch (x.value) {
            inline else => |l| l.value,
        };
        const yv = switch (y.value) {
            inline else => |l| l.value,
        };
        if (!std.mem.eql(u8, xv, yv)) return false;
    }
    return true;
}

fn keysEqual(a: ast.VariantKey, b: ast.VariantKey) bool {
    if (std.meta.activeTag(a) != std.meta.activeTag(b)) return false;
    return switch (a) {
        .identifier => |id| std.mem.eql(u8, id.name, b.identifier.name),
        .number => |n| std.mem.eql(u8, n.value, b.number.value),
    };
}

test patternsEqual {
    var a = try fluent.syntax.parse(std.testing.allocator,
        \\m = { $n ->
        \\    [one] One { -brand }
        \\   *[other] { NUMBER($n) } things
        \\ }
        \\
    );
    defer a.deinit();
    // The same message laid out differently.
    var b = try fluent.syntax.parse(std.testing.allocator, "m = { $n ->\n [one] One {-brand}\n *[other] {NUMBER($n)} things\n }\n");
    defer b.deinit();
    var c = try fluent.syntax.parse(std.testing.allocator, "m = { $n -> \n *[other] things\n }\n");
    defer c.deinit();

    try std.testing.expect(patternsEqual(a.body[0].message.value.?, b.body[0].message.value.?));
    try std.testing.expect(!patternsEqual(a.body[0].message.value.?, c.body[0].message.value.?));
}
