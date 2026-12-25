//! How a path through a function ends, as the rules that follow one ask it:
//! with an error, so its `errdefer`s run; or never, so nothing after it
//! does.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;

const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;

/// Whether `node`, a `return`, returns an error: `error.X`, or what a
/// capture around it caught. Every rule that asks this asks it here.
pub fn returnsError(t: Types, node: Node.Index) bool {
    const value = t.tree.nodeData(node).opt_node.unwrap() orelse return false;
    return t.tree.nodeTag(value) == .error_value or isCaught(t, value);
}

/// Whether `node`, a `return`, hands on an error that a capture around it
/// caught: what it returns names it (`return fail(err, &diag);`).
pub fn handsOnError(t: Types, node: Node.Index) bool {
    var nodes = t.within(t.tree.nodeData(node).opt_node.unwrap() orelse return false, .no_defers);
    while (nodes.next()) |use| if (isCaught(t, use)) return true;
    return false;
}

/// The statements that run before `node` once `statement`, which it is
/// in, does: those above it in each block on the way down to it, the
/// innermost block's first.
pub fn before(t: Types, node: Node.Index, statement: Node.Index) Before {
    return .{ .t = t, .child = node, .statement = statement };
}

pub const Before = struct {
    t: Types,
    child: Node.Index,
    statement: Node.Index,
    /// The next statement to give, by its place in the block around `child`.
    at: usize = 0,

    pub fn next(b: *Before) ?Node.Index {
        const tree = b.t.tree;
        while (b.child != b.statement) {
            const around = b.t.parents[@backingInt(b.child)].unwrap() orelse return null;
            var buffer: [2]Node.Index = undefined;
            const statements = tree.blockStatements(&buffer, around) orelse &.{};
            if (b.at < statements.len and statements[b.at] != b.child) {
                defer b.at += 1;
                return statements[b.at];
            }
            b.child = around;
            b.at = 0;
        }
        return null;
    }
};

/// Whether `use` is the name of an error that a capture around it caught:
/// a `catch |err|`'s, the `else |err|` of an `if` or a `while` on an error
/// union, when `use` is in that `else`, or a prong's of a `switch` on such
/// a name (`else => |e| return e`, #468).
fn isCaught(t: Types, use: Node.Index) bool {
    return caughtBy(t, use) != null;
}

/// The `catch`, `if` or `while` that caught the error `use` names.
pub fn caughtBy(t: Types, use: Node.Index) ?Node.Index {
    const name = switchedOn(t, use);
    return if (t.tree.nodeTag(name) == .identifier) capture(t, name) else null;
}

/// What `use` stands for outside the `switch` prongs that capture it, each
/// further out: `err` for the `e` of `switch (err) { else => |e| return e }`.
/// Itself for a name no prong captures.
pub fn switchedOn(t: Types, use: Node.Index) Node.Index {
    var at = use;
    while (t.tree.nodeTag(at) == .identifier) {
        const full = t.tree.fullSwitch(capture(t, at) orelse return at) orelse return at;
        at = syntax.stripped(t.tree, full.ast.condition);
    }
    return at;
}

/// What captures the error that `use`, a name, stands for: a `catch`, an
/// `if` or a `while`, or the `switch` whose prong captures it.
fn capture(t: Types, use: Node.Index) ?Node.Index {
    const tree = t.tree;
    const name = tree.tokenSlice(tree.nodeMainToken(use));
    var child = use;
    var up = t.parents[@backingInt(use)].unwrap();
    while (up) |parent| : ({
        child = parent;
        up = t.parents[@backingInt(parent)].unwrap();
    }) {
        const token = switch (tree.nodeTag(parent)) {
            .fn_decl, .test_decl => return null,
            .@"catch" => caught: {
                const token = tree.nodeMainToken(parent);
                break :caught if (tree.tokenTag(token + 1) == .pipe) token + 2 else null;
            },
            .@"if" => caught: {
                const full = tree.fullIf(parent).?;
                break :caught if (full.ast.else_expr == child.toOptional()) full.error_token else null;
            },
            .@"while" => caught: {
                const full = tree.fullWhile(parent).?;
                break :caught if (full.ast.else_expr == child.toOptional()) full.error_token else null;
            },
            .switch_case_one, .switch_case, .switch_case_inline_one, .switch_case_inline => tree.fullSwitchCase(parent).?.payload_token,
            else => null,
        } orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(token), name)) continue;
        return if (tree.fullSwitchCase(parent) != null) t.parents[@backingInt(parent)].unwrap() else parent;
    }
    return null;
}

/// Whether nothing after `statement` in its block runs once it has: a
/// `return`, a `break` or a `continue`, or one that never returns.
pub fn ends(t: Types, statement: Node.Index) bool {
    return switch (t.tree.nodeTag(statement)) {
        .@"return", .@"break", .@"continue" => true,
        else => neverReturns(t, statement),
    };
}

/// Whether `statement` never returns, so that no defer runs after it:
/// `unreachable`, `@panic`, a call of an `exit`, `abort`, `panic` or
/// `fatal` (`std.process.exit(1)`), or of a function of the file declared
/// `noreturn`.
pub fn neverReturns(t: Types, statement: Node.Index) bool {
    const tree = t.tree;
    switch (tree.nodeTag(statement)) {
        .unreachable_literal => return true,
        .builtin_call_two, .builtin_call_two_comma => return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(statement)), "@panic"),
        else => {},
    }
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, statement) orelse return false;
    const name = syntax.lastName(tree, call.ast.fn_expr) orelse return false;
    for ([_][]const u8{ "exit", "abort", "panic", "fatal" }) |word| {
        if (std.mem.eql(u8, name, word)) return true;
    }
    // Most files have no function that says so, and what a call calls takes
    // a search.
    if (!t.mentions(.root, "noreturn")) return false;
    const fn_decl = (t.callee(call.ast.fn_expr) orelse return false)[0];
    const return_type = types.returned(tree, fn_decl) orelse return false;
    return std.mem.eql(u8, tree.getNodeSource(return_type), "noreturn");
}

/// Whether `node`, further on, runs only where `condition` is `when`: in
/// the branch of an `if` it picks, after one it does not pick that leaves
/// (`if (text.len > 10) return error.Long;`), after an assert of it, or on
/// the right of an `and` or an `or` it is on the left of, or where a
/// `while` on it goes on: in its body or its continue expression.
pub fn holdsAt(t: Types, condition: Node.Index, when: bool, node: Node.Index) bool {
    const tree = t.tree;
    var child = condition;
    while (t.parents[@backingInt(child)].unwrap()) |parent| : (child = parent) {
        switch (tree.nodeTag(parent)) {
            .grouped_expression => {},
            // All of an `and` is true only where each side is, and all of
            // an `or` false only where each is.
            .bool_and, .bool_or => |tag| {
                if ((tag == .bool_and) != when) return false;
                if (inside(tree, tree.nodeData(parent).node_and_node[1], node)) return true;
            },
            .if_simple, .@"if" => return tree.fullIf(parent).?.ast.cond_expr == child and picksFor(t, parent, when, node),
            .while_simple, .while_cont, .@"while" => return when and turnsOn(tree, tree.fullWhile(parent).?, child, node),
            .call_one, .call_one_comma => {
                var buffer: [1]Node.Index = undefined;
                return when and syntax.lastNameIs(tree, tree.fullCall(&buffer, parent).?.ast.fn_expr, "assert");
            },
            else => return false,
        }
    }
    return false;
}

/// Whether `node` runs only where the condition of `chosen`, an `if`, is
/// `when`: it is in the branch that picks, or after an `if` whose other
/// branch leaves.
fn picksFor(t: Types, chosen: Node.Index, when: bool, node: Node.Index) bool {
    const full = t.tree.fullIf(chosen).?;
    const then: ?Node.Index = full.ast.then_expr;
    const picked, const other = if (when) .{ then, full.ast.else_expr.unwrap() } else .{ full.ast.else_expr.unwrap(), then };
    if (picked) |branch| if (inside(t.tree, branch, node)) return true;
    const passed = other orelse return false;
    return !inside(t.tree, passed, node) and leaves(t, passed);
}

/// Whether `node` runs only where `condition` lets `loop` take another
/// turn: in its body or its continue expression.
fn turnsOn(tree: *const Ast, loop: Ast.full.While, condition: Node.Index, node: Node.Index) bool {
    if (loop.ast.cond_expr != condition) return false;
    if (loop.ast.cont_expr.unwrap()) |step| if (inside(tree, step, node)) return true;
    return inside(tree, loop.ast.then_expr, node);
}

/// Whether `node` is in `outer`, by the tokens.
pub fn inside(tree: *const Ast, outer: Node.Index, node: Node.Index) bool {
    const at = tree.nodeMainToken(node);
    return at >= tree.firstToken(outer) and at <= tree.lastToken(outer);
}

/// Whether nothing after `branch` runs once it has: it is a `return` and
/// the like (`paths.ends`), or a block whose last statement is.
pub fn leaves(t: Types, branch: Node.Index) bool {
    var buffer: [2]Node.Index = undefined;
    const statements = t.tree.blockStatements(&buffer, branch) orelse return ends(t, branch);
    return statements.len > 0 and ends(t, statements[statements.len - 1]);
}
