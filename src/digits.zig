//! Rule forty-eight, digits: a number read out of text a digit at a time,
//! with nothing that bounds how many digits there are.
//!
//!     while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) n = n * 10 + (text[i] - '0');
//!
//! Enough digits overflow `n`: a panic in Debug and ReleaseSafe, a wrong
//! number in ReleaseFast. Whoever writes the text picks how many there are,
//! so where it is a format, a request or a file, one line of twenty digits
//! stops the process (#515). `std.fmt.parseInt` returns `error.Overflow`
//! for the same text, and the loop written by hand loses that. A check
//! after the loop (`if (n > 64) return 64;`) comes too late.
//!
//! What is reported is `n = n * 10 + digit` in a loop, with `n` a local of
//! an integer type declared before it, and `digit` a character less `'0'`,
//! a local set to that, or `charToDigit`'s. The loop runs over the text to
//! its end, or for as long as there are digits: a `for` over it, or a
//! `while` whose condition asks only for the text's `.len` and what the
//! character is. The text comes from outside the function: a parameter, a
//! field of one, what is left of either from some place on
//! (`text[start..]`), or a character a method of one gives
//! (`self.peek()`).
//!
//! Not reported, as something bounds the digits or may: any other
//! comparison in the loop, of `n`, a count or an index
//! (`if (n > max) return error.TooBig;`, `i < start + 10`), or `n` used
//! there for anything but the step and what is returned; the text's `.len`
//! held low enough before the loop; a function that is not `pub` whose
//! every call in the file gives it a text of a fixed width
//! (`digits(s[0..4])`) or held so; `*|`, `+|`, `*%`, `+%` and
//! `std.math.mul`, which say what happens; a float, which does not
//! overflow so; and a `comptime` parameter.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const ints = @import("ints.zig");
const paths = @import("paths.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;

/// How many names, fields and slices are followed to one text.
const deepest = 8;

/// How many numbers of one loop are looked at. Each is a walk of the loop,
/// and a loop that reads more was not written by hand.
const most_numbers = 8;

/// How many comparisons of a function's texts' lengths are looked at for
/// one loop. One with more before it is taken to be held by them.
const most_lengths = 64;

/// Appends a finding for every number read a digit at a time with nothing
/// to bound the digits. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    var file: File = .{ .arena = arena, .t = t };
    var numbers: std.AutoHashMapUnmanaged(Node.Index, u8) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        const step = Step.of(t, node) orelse continue;
        const loop = loopOf(t, step) orelse continue;
        const seen = try numbers.getOrPutValue(arena, loop.node, 0);
        if (seen.value_ptr.* == most_numbers) continue;
        seen.value_ptr.* += 1;
        const source = Source.of(t, loop) orelse continue;
        if (boundedIn(t, step, loop, source)) continue;
        if (source.text) |text| if (try file.short(loop.node, text, step.held(tree), 0)) continue;
        const name = tree.getNodeSource(step.number);
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.firstToken(node)),
            .hint = try arena.print("saturate, `{s} = {s} *| 10 +| {s}`, stop inside the loop once `{s}` is past the most it may be, or use `std.fmt.parseInt`, which returns `error.Overflow`", .{ name, name, try step.digitText(arena, tree), name }),
            .detail = .{ .digits = .{
                .step = tree.getNodeSource(node),
                .number = name,
                .type = tree.getNodeSource(step.type),
                .text = if (source.text) |text| tree.getNodeSource(text) else null,
                .from = if (step.held(tree)) |held| held + 1 else null,
            } },
        });
    }
}

/// `n = n * 10 + digit`.
const Step = struct {
    node: Node.Index,
    /// `n`, as it is stored to.
    number: Node.Index,
    /// The `var` that declares it.
    decl: Ast.full.VarDecl,
    /// The type it is declared with.
    type: Node.Index,
    /// The digit, as written: `(c - '0')`. For `n * 10 + c - '0'`, `c`.
    digit: Node.Index,
    split: bool,

    fn of(t: Types, node: Node.Index) ?Step {
        const tree = t.tree;
        if (tree.nodeTag(node) != .assign) return null;
        const number, const value = tree.nodeData(node).node_and_node;
        if (tree.nodeTag(number) != .identifier) return null;
        const digit, const split = added(t, ints.unparen(tree, value), number) orelse return null;
        const decl = t.localDecl(number, tree.tokenSlice(tree.nodeMainToken(number))) orelse return null;
        const declared = ints.declaredType(t, number, 0) orelse return null;
        // `signOfType` calls a float signed too.
        if (ints.signOfType(tree, declared) == .signed and !ints.isSignedInt(tree, declared)) return null;
        return .{ .node = node, .number = number, .decl = decl, .type = declared, .digit = digit, .split = split };
    }

    /// How many digits the number's type holds whatever they are: 19 for a
    /// `u64`, and for a `usize`. Null for a type whose width the file does
    /// not show, a parameter `T`.
    fn held(s: Step, tree: *const Ast) ?u64 {
        const name = tree.getNodeSource(ints.unparen(tree, s.type));
        const bits: u64 = if (std.mem.eql(u8, name, "usize"))
            64
        else if (std.mem.eql(u8, name, "isize"))
            63
        else if (name.len < 2 or (name[0] != 'u' and name[0] != 'i'))
            return null
        else
            (std.fmt.parseInt(u16, name[1..], 10) catch return null) -| @intFromBool(name[0] == 'i');
        // The digits of 2^bits - 1, less one: the last is not whole.
        return bits * 30103 / 100_000;
    }

    /// The digit as an operand on its own.
    fn digitText(s: Step, arena: Allocator, tree: *const Ast) Allocator.Error![]const u8 {
        const source = tree.getNodeSource(s.digit);
        return if (s.split) arena.print("({s} - '0')", .{source}) else source;
    }
};

/// The digit that `value` adds to ten times `number`, and whether the
/// `'0'` is taken off after (`n * 10 + c - '0'`), and not from the digit.
fn added(t: Types, value: Node.Index, number: Node.Index) ?struct { Node.Index, bool } {
    const tree = t.tree;
    const tag = tree.nodeTag(value);
    if (tag != .add and tag != .sub) return null;
    const lhs, const rhs = tree.nodeData(value).node_and_node;
    if (tag == .sub) {
        const sum = ints.unparen(tree, lhs);
        if (tree.nodeTag(sum) != .add or !isZero(t, rhs)) return null;
        const tens, const character = tree.nodeData(sum).node_and_node;
        return if (isTens(t, tens, number)) .{ character, true } else null;
    }
    const digit = if (isTens(t, lhs, number)) rhs else if (isTens(t, rhs, number)) lhs else return null;
    return if (isDigit(t, digit, 0)) .{ digit, false } else null;
}

/// Whether `node` is `number * 10`, either way round.
fn isTens(t: Types, node: Node.Index, number: Node.Index) bool {
    const tree = t.tree;
    const n = ints.unparen(tree, node);
    if (tree.nodeTag(n) != .mul) return false;
    const lhs, const rhs = tree.nodeData(n).node_and_node;
    const other = if (syntax.sameTokens(tree, ints.unparen(tree, lhs), number)) rhs else if (syntax.sameTokens(tree, ints.unparen(tree, rhs), number)) lhs else return false;
    return ints.constant(t, other, 0) == 10;
}

/// Whether `node` is `'0'`, or the number it is.
fn isZero(t: Types, node: Node.Index) bool {
    return ints.constant(t, node, 0) == '0';
}

/// Whether `node` is the digit a character stands for: `c - '0'`,
/// `charToDigit(c, 10)`, one of these cast, or a local set to one.
fn isDigit(t: Types, node: Node.Index, depth: u8) bool {
    const tree = t.tree;
    if (depth > deepest) return false;
    const n = ints.unparen(tree, node);
    switch (tree.nodeTag(n)) {
        .sub, .sub_wrap => return isZero(t, tree.nodeData(n).node_and_node[1]),
        .@"try" => return isDigit(t, tree.nodeData(n).node, depth + 1),
        .@"catch" => return isDigit(t, tree.nodeData(n).node_and_node[0], depth + 1),
        .identifier => return isDigit(t, t.localInit(n) orelse return false, depth + 1),
        .builtin_call_two, .builtin_call_two_comma => {
            const name = tree.tokenSlice(tree.nodeMainToken(n));
            if (!std.mem.eql(u8, name, "@as") and !std.mem.eql(u8, name, "@intCast")) return false;
            var buffer: [2]Node.Index = undefined;
            const params = tree.builtinCallParams(&buffer, n).?;
            return params.len > 0 and isDigit(t, params[params.len - 1], depth + 1);
        },
        else => {},
    }
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, n) orelse return false;
    return syntax.lastNameIs(tree, call.ast.fn_expr, "charToDigit");
}

/// The loop that takes the step: its node, and what runs each turn.
const Loop = struct { node: Node.Index, body: Node.Index, step: ?Node.Index };

/// The innermost loop around `step`, when the number is declared before it.
/// Null for an `inline` one, which Zig runs as it compiles.
fn loopOf(t: Types, step: Step) ?Loop {
    const tree = t.tree;
    var child = step.node;
    while (t.parents[@backingInt(child)].unwrap()) |parent| : (child = parent) {
        if (tree.nodeTag(parent) == .fn_decl) return null;
        const loop: Loop, const inline_token = if (tree.fullWhile(parent)) |full|
            .{ .{ .node = parent, .body = full.ast.then_expr, .step = full.ast.cont_expr.unwrap() }, full.inline_token }
        else if (tree.fullFor(parent)) |full|
            .{ .{ .node = parent, .body = full.ast.then_expr, .step = null }, full.inline_token }
        else
            continue;
        if (inline_token != null or step.decl.ast.mut_token > tree.firstToken(parent)) return null;
        return loop;
    }
    return null;
}

/// Where a loop's digits come from.
const Source = struct {
    /// The text it runs over. Null for characters that a call gives.
    text: ?Node.Index = null,
    peeked: bool = false,

    /// The source of `loop`, when it comes from outside the function and
    /// the loop ends only where it does, or where the digits do.
    fn of(t: Types, loop: Loop) ?Source {
        const tree = t.tree;
        var source: Source = .{};
        if (tree.fullFor(loop.node)) |full| {
            for (full.ast.inputs) |input| {
                if (tree.nodeTag(input) == .for_range) {
                    if (tree.nodeData(input).node_and_opt_node[1] != .none) return null;
                } else if (source.text != null) return null else source.text = input;
            }
        } else {
            const full = tree.fullWhile(loop.node).?;
            if (full.payload_token != null) {
                source.peeked = isPeeked(t, full.ast.cond_expr);
            } else if (!source.readsOn(t, full.ast.cond_expr)) return null;
        }
        if (source.text) |text| return if (isOutside(t, text, 0)) source else null;
        return if (source.peeked) source else null;
    }

    /// Whether `condition`, a loop's, says only that the text goes on and
    /// what the character is. Notes the text it names.
    fn readsOn(s: *Source, t: Types, condition: Node.Index) bool {
        const tree = t.tree;
        const n = ints.unparen(tree, condition);
        if (tree.nodeTag(n) == .bool_and) {
            const lhs, const rhs = tree.nodeData(n).node_and_node;
            return s.readsOn(t, lhs) and s.readsOn(t, rhs);
        }
        if (withinText(t, n)) |text| {
            s.text = text;
            return true;
        }
        const character = ints.unparen(tree, characterAsked(t, n) orelse return false);
        if (tree.nodeTag(character) == .array_access) {
            s.text = s.text orelse tree.nodeData(character).node_and_node[0];
        } else s.peeked = s.peeked or isPeeked(t, character);
        return true;
    }
};

/// The text that `node`, a comparison, sets an index against the end of:
/// `text` of `i < text.len`. Null when what it sets there is a constant,
/// or when it says the text is short.
fn withinText(t: Types, node: Node.Index) ?Node.Index {
    const tree = t.tree;
    if (syntax.Rel.of(tree.nodeTag(node)) == null) return null;
    const lhs, const rhs = tree.nodeData(node).node_and_node;
    const len, const index = if (ints.lenOf(tree, rhs)) |len| .{ len, lhs } else .{ ints.lenOf(tree, lhs) orelse return null, rhs };
    if (ints.constant(t, index, 0) != null or !isIndex(tree, index)) return null;
    return tree.nodeData(len).node_and_token[0];
}

/// Whether `node` is a place, or one a constant on (`i + 1`).
fn isIndex(tree: *const Ast, node: Node.Index) bool {
    const n = ints.unparen(tree, node);
    if (tree.nodeTag(n) != .add) return syntax.isPlace(tree, n);
    const lhs, const rhs = tree.nodeData(n).node_and_node;
    return syntax.isPlace(tree, ints.unparen(tree, lhs)) and tree.nodeTag(ints.unparen(tree, rhs)) == .number_literal;
}

/// The character that `node`, a test, asks what it is: `c` of
/// `std.ascii.isDigit(c)`, of `c >= '0'` or of an `or` of such.
fn characterAsked(t: Types, node: Node.Index) ?Node.Index {
    const tree = t.tree;
    const n = ints.unparen(tree, node);
    switch (tree.nodeTag(n)) {
        .bool_or, .bool_and => {
            const lhs, const rhs = tree.nodeData(n).node_and_node;
            _ = characterAsked(t, rhs) orelse return null;
            return characterAsked(t, lhs);
        },
        .bool_not => return characterAsked(t, tree.nodeData(n).node),
        else => {},
    }
    if (syntax.Rel.of(tree.nodeTag(n)) != null) {
        const lhs, const rhs = tree.nodeData(n).node_and_node;
        if (isCharacter(tree, rhs)) return lhs;
        return if (isCharacter(tree, lhs)) rhs else null;
    }
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, n) orelse return null;
    if (call.ast.params.len != 1 or !syntax.lastNameIs(tree, call.ast.fn_expr, "isDigit")) return null;
    return call.ast.params[0];
}

fn isCharacter(tree: *const Ast, node: Node.Index) bool {
    return tree.nodeTag(ints.unparen(tree, node)) == .char_literal;
}

/// Whether `node` is a character a method of something from outside gives:
/// `self.peek()`, or a local first set to that.
fn isPeeked(t: Types, node: Node.Index) bool {
    const tree = t.tree;
    const n = ints.unparen(tree, node);
    if (tree.nodeTag(n) == .identifier) {
        const init = ints.unparen(tree, t.localInit(n) orelse return false);
        return tree.nodeTag(init) != .identifier and isPeeked(t, init);
    }
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, n) orelse return false;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return false;
    return isOutside(t, tree.nodeData(call.ast.fn_expr).node_and_token[0], 0);
}

/// Whether `text` comes from outside the function it is in: a parameter,
/// not a `comptime` one, a field of one, what is left of either from some
/// place on, or a `const` set to one of these. Not an array, whose length
/// is known.
fn isOutside(t: Types, text: Node.Index, depth: u8) bool {
    const tree = t.tree;
    if (depth > deepest) return false;
    const n = ints.unparen(tree, text);
    if (t.typeOf(n, 0)) |of| {
        const pointed = ints.unparen(tree, types.pointee(tree, of) orelse of);
        if (tree.fullArrayType(pointed) != null) return false;
    }
    switch (tree.nodeTag(n)) {
        .identifier => {
            if (t.isLocal(n)) return isOutside(t, t.localConst(n) orelse return false, depth + 1);
            return parameterOf(t, n) != null;
        },
        .field_access => return isOutside(t, tree.nodeData(n).node_and_token[0], depth + 1),
        .deref => return isOutside(t, tree.nodeData(n).node, depth + 1),
        .slice_open => return isOutside(t, tree.nodeData(n).node_and_node[0], depth + 1),
        else => return false,
    }
}

/// The function `use`, a name, is a parameter of, and which: not a
/// `comptime` one.
fn parameterOf(t: Types, use: Node.Index) ?struct { Node.Index, usize } {
    const tree = t.tree;
    const function = t.enclosingFn(use) orelse return null;
    var buffer: [1]Node.Index = undefined;
    var params = tree.fullFnProto(&buffer, function).?.iterate(tree);
    var index: usize = 0;
    while (params.next()) |param| : (index += 1) {
        const token = param.name_token orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(token), tree.tokenSlice(tree.nodeMainToken(use)))) continue;
        if (param.comptime_noalias) |marker| if (tree.tokenTag(marker) == .keyword_comptime) return null;
        return .{ function, index };
    }
    return null;
}

/// Whether something in `loop` bounds the digits, or may: a comparison of
/// anything but the character, or an index with the end of the text, or a
/// use of the number that is not the step nor what is returned.
fn boundedIn(t: Types, step: Step, loop: Loop, source: Source) bool {
    if (boundedUnder(t, step, loop.body, source)) return true;
    return boundedUnder(t, step, loop.step orelse return false, source);
}

fn boundedUnder(t: Types, step: Step, part: Node.Index, source: Source) bool {
    const tree = t.tree;
    const name = tree.getNodeSource(step.number);
    var nodes = t.within(part, .everything);
    while (nodes.next()) |node| {
        if (node == step.node) {
            nodes.skip(node);
        } else if (syntax.Rel.of(tree.nodeTag(node)) != null) {
            if (asksOfDigit(t, node) or (source.text != null and withinText(t, node) != null)) continue;
            if (!isOnLastTurn(t, step, node, part)) return true;
        } else if (syntax.isName(tree, node, name) and !isOnLastTurn(t, step, node, part)) return true;
    }
    return false;
}

/// Whether `node`, a comparison, asks what the character is, or its digit:
/// `c < '0'`, `digit > 9`.
fn asksOfDigit(t: Types, node: Node.Index) bool {
    if (characterAsked(t, node) != null) return true;
    const lhs, const rhs = t.tree.nodeData(node).node_and_node;
    return (isDigit(t, lhs, 0) and ints.constant(t, rhs, 0) != null) or (isDigit(t, rhs, 0) and ints.constant(t, lhs, 0) != null);
}

/// Whether `node`, under `part` of the loop, runs only on its last turn, so
/// that it bounds nothing: it is in a `return`, or in a block that ends
/// with one or with a `break`, and that the step is not in.
fn isOnLastTurn(t: Types, step: Step, node: Node.Index, part: Node.Index) bool {
    const tree = t.tree;
    var child = node;
    while (true) : (child = t.parents[@backingInt(child)].unwrap() orelse return false) {
        if (tree.nodeTag(child) == .@"return") return true;
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, child) orelse &.{};
        if (statements.len > 0 and !paths.inside(tree, child, step.node)) switch (tree.nodeTag(statements[statements.len - 1])) {
            .@"return", .@"break" => return true,
            else => {},
        };
        if (child == part) return false;
    }
}

/// What the file says of how long a text is, gathered at the first
/// question.
const File = struct {
    arena: Allocator,
    t: Types,
    /// By the function they are in, in source order.
    lengths: ?std.AutoHashMapUnmanaged(Node.Index, std.ArrayList(Length)) = null,
    /// By the function they call, those in tests left out.
    calls: ?std.AutoHashMapUnmanaged(Node.Index, std.ArrayList(Call)) = null,
    /// By parameter and digits: whether every call gives it a short text.
    asked: std.AutoHashMapUnmanaged(struct { Node.Index, usize, ?u64 }, bool) = .empty,

    /// A comparison of a text's `.len`, on its left, with `other`.
    const Length = struct { node: Node.Index, rel: syntax.Rel, text: Node.Index, other: Node.Index };

    /// A call, and how many of the function's parameters come before its
    /// first argument: 1 for a method's receiver.
    const Call = struct { node: Node.Index, receiver: usize };

    /// Whether `text` is shown to have no more characters at `at` than
    /// `held`, any number where that is null: by its own bounds, by what
    /// the function has compared its `.len` with, or as a parameter of a
    /// function that is not `pub`, by every call the file has of it.
    fn short(f: *File, at: Node.Index, text: Node.Index, held: ?u64, depth: u8) Allocator.Error!bool {
        const t = f.t;
        const tree = t.tree;
        if (depth > deepest) return false;
        const n = ints.unparen(tree, text);
        if (try f.isHeld(at, n, held)) return true;
        switch (tree.nodeTag(n)) {
            .string_literal => return true,
            .slice_open => return f.short(at, tree.nodeData(n).node_and_node[0], held, depth + 1),
            .slice, .slice_sentinel => {
                const slice = tree.fullSlice(n).?;
                if (syntax.width(tree, slice)) |width| return width <= held orelse width;
                return endsPast(t, slice);
            },
            .identifier => {
                if (t.isLocal(n)) return f.short(at, t.localConst(n) orelse return false, held, depth + 1);
                const function, const index = parameterOf(t, n) orelse return false;
                return f.everyCall(function, index, held, depth);
            },
            else => return false,
        }
    }

    /// Whether every call the file has of `function`, one that is not
    /// `pub`, gives a short text for its parameter `index`. Those in tests
    /// are not counted.
    fn everyCall(f: *File, function: Node.Index, index: usize, held: ?u64, depth: u8) Allocator.Error!bool {
        const t = f.t;
        const tree = t.tree;
        var buffer: [1]Node.Index = undefined;
        if (tree.fullFnProto(&buffer, function).?.visib_token != null) return false;
        const known = try f.asked.getOrPut(f.arena, .{ function, index, held });
        // One that calls itself says nothing new.
        if (known.found_existing) return known.value_ptr.*;
        known.value_ptr.* = true;
        const answer = try f.eachShort(function, index, held, depth);
        try f.asked.put(f.arena, .{ function, index, held }, answer);
        return answer;
    }

    fn eachShort(f: *File, function: Node.Index, index: usize, held: ?u64, depth: u8) Allocator.Error!bool {
        if (f.calls == null) f.calls = try f.gatherCalls();
        const calls = f.calls.?.get(function) orelse return false;
        for (calls.items) |call| {
            var buffer: [1]Node.Index = undefined;
            const params = f.t.tree.fullCall(&buffer, call.node).?.ast.params;
            if (index < call.receiver or index - call.receiver >= params.len) return false;
            if (!try f.short(call.node, params[index - call.receiver], held, depth + 1)) return false;
        }
        return true;
    }

    /// Whether the function `at` is in has compared `text`'s `.len` before,
    /// and it is no more than `held` at `at`.
    fn isHeld(f: *File, at: Node.Index, text: Node.Index, held: ?u64) Allocator.Error!bool {
        const t = f.t;
        const tree = t.tree;
        const function = t.enclosingFn(at) orelse return false;
        if (f.lengths == null) f.lengths = try f.gatherLengths();
        const lengths = f.lengths.?.get(function) orelse return false;
        var asked: usize = 0;
        for (lengths.items) |length| {
            if (tree.nodeMainToken(length.node) >= tree.firstToken(at)) continue;
            if (asked == most_lengths) return true;
            asked += 1;
            if (!syntax.sameTokens(tree, length.text, text)) continue;
            for ([_]bool{ true, false }) |when| {
                const most = atMost(t, length, when) orelse continue;
                if (most <= held orelse most and paths.holdsAt(t, length.node, when, at)) return true;
            }
        }
        return false;
    }

    /// The most the text's `.len` is where `length` is `when`: 0 for a
    /// limit the file does not show the value of, which is taken to do.
    fn atMost(t: Types, length: Length, when: bool) ?u64 {
        const rel = if (when) length.rel else length.rel.negate();
        const k = ints.constant(t, length.other, 0) orelse 0;
        return switch (rel) {
            .lt => k -| 1,
            .le, .eq => k,
            .ne, .gt, .ge => null,
        };
    }

    fn gatherLengths(f: *File) Allocator.Error!std.AutoHashMapUnmanaged(Node.Index, std.ArrayList(Length)) {
        const tree = f.t.tree;
        var all: std.AutoHashMapUnmanaged(Node.Index, std.ArrayList(Length)) = .empty;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            const rel = syntax.Rel.of(tree.nodeTag(node)) orelse continue;
            // A loop's own end, which says that the text goes on.
            if (withinText(f.t, node) != null and isLoopTest(f.t, node)) continue;
            const lhs, const rhs = tree.nodeData(node).node_and_node;
            const len, const other, const turned = if (ints.lenOf(tree, lhs)) |len| .{ len, rhs, rel } else .{ ints.lenOf(tree, rhs) orelse continue, lhs, rel.flip() };
            const entry = try all.getOrPutValue(f.arena, f.t.enclosingFn(node) orelse continue, .empty);
            try entry.value_ptr.append(f.arena, .{ .node = node, .rel = turned, .text = tree.nodeData(len).node_and_token[0], .other = other });
        }
        return all;
    }

    fn gatherCalls(f: *File) Allocator.Error!std.AutoHashMapUnmanaged(Node.Index, std.ArrayList(Call)) {
        const tree = f.t.tree;
        var all: std.AutoHashMapUnmanaged(Node.Index, std.ArrayList(Call)) = .empty;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            var buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&buffer, node) orelse continue;
            const function, const receiver = f.t.callee(call.ast.fn_expr) orelse continue;
            if (f.t.inTest(node)) continue;
            const entry = try all.getOrPutValue(f.arena, function, .empty);
            try entry.value_ptr.append(f.arena, .{ .node = node, .receiver = receiver });
        }
        return all;
    }
};

/// Whether `node` is a `while`'s condition, or one of the terms of an `and`
/// in it.
fn isLoopTest(t: Types, node: Node.Index) bool {
    var child = node;
    while (t.parents[@backingInt(child)].unwrap()) |parent| : (child = parent) switch (t.tree.nodeTag(parent)) {
        .grouped_expression, .bool_and => {},
        .while_simple, .while_cont, .@"while" => return t.tree.fullWhile(parent).?.ast.cond_expr == child,
        else => return false,
    };
    return false;
}

/// Whether `slice` ends at a `const` that is its start and so many more
/// (`const end = pos + size;`), a width the author chose.
fn endsPast(t: Types, slice: Ast.full.Slice) bool {
    const tree = t.tree;
    const end = ints.unparen(tree, slice.ast.end.unwrap() orelse return false);
    const sum = if (tree.nodeTag(end) == .identifier) ints.unparen(tree, t.localConst(end) orelse return false) else end;
    if (tree.nodeTag(sum) != .add) return false;
    return syntax.sameTokens(tree, ints.unparen(tree, tree.nodeData(sum).node_and_node[0]), ints.unparen(tree, slice.ast.start));
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col step (type, text, from)`, in source order.
fn expectDigits(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    std.mem.sort(Finding, findings.items, {}, Finding.before);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const d = finding.detail.digits;
        try out.writer.print("{d}:{d} {s} ({s}, {s}, ", .{ loc.line + 1, loc.column + 1, d.step, d.type, d.text orelse "peeked" });
        if (d.from) |from| try out.writer.print("{d})\n", .{from}) else try out.writer.writeAll("T)\n");
    }
    try expect.findings(@src(), expected, out.written());
}

test "a number read a digit at a time with nothing to bound the digits (#515)" {
    try expectDigits(
        \\pub fn width(s: []const u8) usize { var n: usize = 0; var i: usize = 0; while (i < s.len and std.ascii.isDigit(s[i])) : (i += 1) n = n * 10 + (s[i] - '0'); return n; }
        \\pub fn all(s: []const u8) ?u32 { var n: u32 = 0; for (s) |c| { if (c < '0' or c > '9') return null; n = 10 * n + (c - '0'); } return n; }
        \\pub fn after(s: []const u8) u8 { var n: u8 = 0; for (s) |c| n = (n * 10) + @as(u8, @intCast(c - 48)); if (n > 64) return 64; return n; }
        \\pub fn split(s: []const u8) i64 { var n: i64 = 0; for (s, 0..) |c, _| { n = n * 10 + c - '0'; } return n; }
        \\pub fn called(s: []const u8) ?u16 { var n: u16 = 0; for (s) |c| n = n * 10 + (std.fmt.charToDigit(c, 10) catch return null); return n; }
        \\pub fn local(s: []const u8) ?u64 { const rest = s[2..]; var n: u64 = 0; for (rest) |b| { const d = b -% '0'; if (d > 9) break; n = n * 10 + d; } return n; }
        \\pub fn compared(s: []const u8) u128 { var n: u128 = 0; var i: usize = 1; while (i + 1 < s.len and s[i] >= '0' and '9' >= s[i]) { n = n * 10 + (s[i] - '0'); i += 1; } return n; }
        \\pub fn sentinel(s: [:0]const u8) usize { var n: usize = 0; var i: usize = 0; while (std.ascii.isDigit(s[i])) : (i += 1) n = n * 10 + (s[i] - '0'); return n; }
    ,
        \\1:130 n = n * 10 + (s[i] - '0') (usize, s, 20)
        \\2:101 n = 10 * n + (c - '0') (u32, s, 10)
        \\3:61 n = (n * 10) + @as(u8, @intCast(c - 48)) (u8, s, 3)
        \\4:73 n = n * 10 + c - '0' (i64, s, 19)
        \\5:65 n = n * 10 + (std.fmt.charToDigit(c, 10) catch return null) (u16, s, 5)
        \\6:128 n = n * 10 + d (u64, rest, 20)
        \\7:130 n = n * 10 + (s[i] - '0') (u128, s, 39)
        \\8:121 n = n * 10 + (s[i] - '0') (usize, s, 20)
        \\
    );
}

test "digits of a field of a parameter, or that one of its methods gives (#515)" {
    try expectDigits(
        \\fn Params(comptime T: type) type {
        \\    return struct {
        \\        bytes: []const u8,
        \\        idx: usize = 0,
        \\        empty: bool = false,
        \\        fn next(self: *@This()) ?T {
        \\            const start = self.idx;
        \\            var val: T = 0;
        \\            while (self.idx < self.bytes.len) {
        \\                defer self.idx += 1;
        \\                const b = self.bytes[self.idx];
        \\                switch (b) {
        \\                    0x30...0x39 => {
        \\                        val = (val * 10) + (b - 0x30);
        \\                        if (self.idx == self.bytes.len - 1) return val;
        \\                    },
        \\                    ';' => {
        \\                        self.empty = self.idx == start;
        \\                        return val;
        \\                    },
        \\                    else => return null,
        \\                }
        \\            }
        \\            return null;
        \\        }
        \\    };
        \\}
        \\const Parser = struct {
        \\    text: []const u8,
        \\    fn peek(p: *Parser) u8 { return p.text[0]; }
        \\    fn next(p: *Parser) ?u8 { return p.text[0]; }
        \\    fn number(p: *Parser) i32 { var n: i32 = 0; var c = p.peek(); while (std.ascii.isDigit(c)) { n = n * 10 + @as(i32, c - '0'); c = p.peek(); } return n; }
        \\    fn direct(p: *Parser) usize { var n: usize = 0; while (std.ascii.isDigit(p.peek())) n = n * 10 + (p.next().? - '0'); return n; }
        \\    fn taken(p: *Parser) usize { var n: usize = 0; while (p.next()) |c| { if (c == ' ') break; n = n * 10 + (c - '0'); } return n; }
        \\    fn rest(p: *Parser) usize { const text = p.text[1..]; var n: usize = 0; for (text) |c| n = n * 10 + (c - '0'); return n; }
        \\};
    ,
        \\14:25 val = (val * 10) + (b - 0x30) (T, self.bytes, T)
        \\32:98 n = n * 10 + @as(i32, c - '0') (i32, peeked, 10)
        \\33:89 n = n * 10 + (p.next().? - '0') (usize, peeked, 20)
        \\34:96 n = n * 10 + (c - '0') (usize, peeked, 20)
        \\35:92 n = n * 10 + (c - '0') (usize, text, 20)
        \\
    );
}

test "a length held too high, and a private function that some call gives any text (#515)" {
    try expectDigits(
        \\pub fn high(s: []const u8) u64 { if (s.len > 30) return 0; var n: u64 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn low(s: []const u8) u64 { if (s.len < 3) return 0; var n: u64 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn empty(s: []const u8) u64 { if (s.len > 0 and s[0] == '-') return 0; var n: u64 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\fn one(s: []const u8) u8 { var n: u8 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn date(s: []const u8) u8 { return one(s[0..2]) + one(s[3..]); }
        \\fn wide(s: []const u8) u8 { var n: u8 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn code(s: []const u8) u8 { return wide(s[0..3]); }
        \\fn tested(s: []const u8) u8 { var n: u8 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\test tested { _ = tested("12"); }
        \\fn through(s: []const u8) u8 { var n: u8 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\fn between(s: []const u8) u8 { return through(s); }
        \\pub fn outer(s: []const u8) u8 { return between(s); }
        \\pub fn other(s: []const u8, u: []const u8) u8 { if (u.len > 1) return 0; var n: u8 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn shared(s: []const u8) u8 { var n: u8 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn sharer(s: []const u8) u8 { return shared(s[0..2]); }
    ,
        \\1:88 n = n * 10 + (c - '0') (u64, s, 20)
        \\2:86 n = n * 10 + (c - '0') (u64, s, 20)
        \\3:104 n = n * 10 + (c - '0') (u64, s, 20)
        \\4:55 n = n * 10 + (c - '0') (u8, s, 3)
        \\6:56 n = n * 10 + (c - '0') (u8, s, 3)
        \\8:58 n = n * 10 + (c - '0') (u8, s, 3)
        \\10:59 n = n * 10 + (c - '0') (u8, s, 3)
        \\13:101 n = n * 10 + (c - '0') (u8, s, 3)
        \\14:62 n = n * 10 + (c - '0') (u8, s, 3)
        \\
    );
}

test "a loop's first eight numbers, and no more, as each is a walk of it (#515)" {
    comptime var vars: []const u8 = "";
    comptime var steps: []const u8 = "";
    comptime var expected: []const u8 = "";
    inline for ("defghijklm", 0..) |name, i| {
        vars = vars ++ "var " ++ .{name} ++ ": u8 = 0;\n";
        steps = steps ++ .{name} ++ " = " ++ .{name} ++ " * 10 + (c - '0');\n";
        if (i < most_numbers) expected = expected ++ std.fmt.comptimePrint("{d}:1 {c} = {c} * 10 + (c - '0') (u8, s, 3)\n", .{ i + 13, name, name });
    }
    try expectDigits("pub fn many(s: []const u8) void {\n" ++ vars ++ "for (s) |c| {\n" ++ steps ++ "}\n}", expected);
}

test "a text whose length is compared more often than is looked at is taken as held (#515)" {
    const start = "pub fn f(s: []const u8) u8 { ";
    const loop = "var n: u8 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }";
    const one = "if (s.len < 3) return 0; ";
    comptime var asked: []const u8 = "";
    inline for (0..most_lengths) |_| asked = asked ++ one;
    try expectDigits(start ++ asked ++ loop, std.fmt.comptimePrint("1:{d} n = n * 10 + (c - '0') (u8, s, 3)\n", .{start.len + asked.len + 28}));
    try expectDigits(start ++ asked ++ one ++ loop, "");
}

test "bounded in the loop: the number, a count or an index compared, or the number used (#515)" {
    try expectDigits(
        \\pub fn after(s: []const u8) u64 { var n: u64 = 0; for (s) |c| { n = n * 10 + (c - '0'); if (n > 86_400) return 0; } return n; }
        \\pub fn before(s: []const u8) u128 { var n: u128 = 0; for (s) |c| { if (n <= 1 << 60) n = n * 10 + (c - '0'); } return n; }
        \\pub fn counted(s: []const u8) u32 { var n: u32 = 0; var count: usize = 0; for (s) |c| { count += 1; if (count > 6) return 0; n = n * 10 + (c - '0'); } return n; }
        \\pub fn indexed(s: []const u8) u32 { var n: u32 = 0; for (s, 0..) |c, i| { if (i == 9) break; n = n * 10 + (c - '0'); } return n; }
        \\pub fn inTest(s: []const u8) u32 { var n: u32 = 0; var i: usize = 0; while (i < s.len and i < 9) : (i += 1) n = n * 10 + (s[i] - '0'); return n; }
        \\pub fn first(s: []const u8) u32 { var n: u32 = 0; var i: usize = 0; while (i < 4 and std.ascii.isDigit(s[i])) : (i += 1) n = n * 10 + (s[i] - '0'); return n; }
        \\pub fn skips(s: []const u8) u32 { var n: u32 = 0; for (s, 0..) |c, i| { if (i > 8) return 0; if (std.ascii.isDigit(c)) { n = n * 10 + (c - '0'); continue; } break; } return n; }
        \\pub fn asked(s: []const u8) u32 { var n: u32 = 0; for (s) |c| { if (tooBig(n)) return 0; n = n * 10 + (c - '0'); } return n; }
        \\pub fn held(s: []const u8) u32 { var n: u32 = 0; for (s) |c| { n = n * 10 + (c - '0'); n = @min(n, 1000); } return n; }
        \\pub fn reset(s: []const u8) u8 { var n: u8 = 0; for (s) |c| { if (c == '.') n = 0 else n = n * 10 + (c - '0'); } return n; }
        \\const most = 9;
        \\pub fn length(s: []const u8) u32 { var n: u32 = 0; for (s) |c| { if (most < s.len) return 0; n = n * 10 + (c - '0'); } return n; }
        \\pub fn stepped(s: []const u8) u32 { var n: u32 = 0; var i: usize = 0; while (i < s.len) : ({ i += 1; if (i > 8) break; }) n = n * 10 + (s[i] - '0'); return n; }
    , "");
}

test "bounded before the loop: the text's length held, or its width fixed where it is made (#515)" {
    try expectDigits(
        \\pub fn count(s: []const u8) ?u32 { if (s.len == 0 or s.len > 9) return null; var n: u32 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn exact(s: []const u8, w: usize) ?u32 { if (s.len != w) return null; var n: u32 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn under(s: []const u8) u32 { if (10 > s.len) { var n: u32 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; } return 0; }
        \\pub fn asserted(s: []const u8) u32 { std.debug.assert(s.len > 0 and s.len <= most); var n: u32 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn derived(s: []const u8) u32 { if (s.len > 7) return 0; const rest = s[1..]; var n: u32 = 0; for (rest) |c| n = n * 10 + (c - '0'); return n; }
        \\fn digits(s: []const u8) i64 { var v: i64 = 0; for (s) |c| v = v * 10 + (c - '0'); return v; }
        \\pub fn date(s: []const u8, i: usize) i64 { const day = s[8..10]; return digits(s[0..4]) + digits(s[i + 1 .. i + 3]) + digits(day) + digits(s[i + 4 ..][0..2]) + digits("12"); }
        \\pub fn sized(s: []const u8, at: usize, w: u8) i64 { const end = at + w; return digits(s[at..end]); }
        \\pub fn checked(s: []const u8) i64 { if (s.len > 10) return 0; return digits(s); }
        \\fn between(s: []const u8) i64 { return digits(s); }
        \\pub fn outer(s: []const u8) i64 { return between(s[0..3]); }
        \\const Reader = struct {
        \\    fn number(r: *Reader, s: []const u8, _: []const u8) u16 { _ = r; var v: u16 = 0; for (s) |c| v = v * 10 + (c - '0'); return v; }
        \\    pub fn year(r: *Reader, s: []const u8) u16 { return r.number(s[0..4], s); }
        \\};
    , "");
}

test "not read from outside, or not a digit's step (#515)" {
    try expectDigits(
        \\pub fn fixed(s: []const u8) u32 { var n: u32 = 0; for (s[0..4]) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn between(s: []const u8, a: usize, b: usize) u32 { var n: u32 = 0; for (s[a..b]) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn range(s: []const u8) u32 { var n: u32 = 0; for (s, 0..3) |c, _| n = n * 10 + (c - '0'); return n; }
        \\pub fn printed(x: u32) u32 { var buf: [16]u8 = undefined; const s = std.fmt.bufPrint(&buf, "{d}", .{x}) catch return 0; var n: u32 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn array(s: [4]u8) u32 { var n: u32 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn pointer(s: *const [4]u8) u32 { var n: u32 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn moved(s: []const u8) u32 { var rest = s; rest = rest[0..2]; var n: u32 = 0; for (rest) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn atComptime(comptime s: []const u8) u32 { var n: u32 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn unrolled(s: []const u8) u32 { var n: u32 = 0; inline for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn float(s: []const u8) f64 { var n: f64 = 0; for (s) |c| n = n * 10 + (c - '0'); return n; }
        \\pub fn saturating(s: []const u8) u32 { var n: u32 = 0; for (s) |c| n = n *| 10 +| (c - '0'); return n; }
        \\pub fn wrapping(s: []const u8) u32 { var n: u32 = 0; for (s) |c| n = n *% 10 +% (c - '0'); return n; }
        \\pub fn hash(s: []const u8) u32 { var n: u32 = 0; for (s) |c| n = n * 31 + (c - '0'); return n; }
        \\pub fn bytes(s: []const u8) u32 { var n: u32 = 0; for (s) |c| n = n * 10 + c; return n; }
        \\pub fn letters(s: []const u8) u32 { var n: u32 = 0; for (s) |c| n = n * 10 + (c - 'a'); return n; }
        \\pub fn other(s: []const u8) u32 { var n: u32 = 0; const m: u32 = 1; for (s) |c| n = m * 10 + (c - '0'); return n; }
        \\pub fn inside(s: []const u8) u32 { for (s) |c| { var n: u32 = 0; n = n * 10 + (c - '0'); if (c == ' ') return n; } }
        \\pub fn once(s: []const u8) u32 { var n: u32 = 0; n = n * 10 + (s[0] - '0'); return n; }
        \\pub fn local(n0: usize) u32 { var n: u32 = 0; var c = first(n0); while (std.ascii.isDigit(c)) { n = n * 10 + (c - '0'); c = first(n0); } return n; }
        \\pub fn method(b: *const [4]u8) u32 { var n: u32 = 0; var r = Reader.init(b); while (std.ascii.isDigit(r.peek())) n = n * 10 + (r.next() - '0'); return n; }
        \\pub fn until(s: []const u8, done: *bool) u32 { var n: u32 = 0; var i: usize = 0; while (!done.*) : (i += 1) n = n * 10 + (s[i] - '0'); return n; }
    , "");
}
