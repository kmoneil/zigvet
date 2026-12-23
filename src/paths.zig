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
    const tree = t.tree;
    // Each prong's name leads to the name its `switch` is on, further out.
    var caught = use;
    while (true) {
        if (tree.nodeTag(caught) != .identifier) return false;
        const by = capture(t, caught) orelse return false;
        caught = switch (tree.nodeTag(by)) {
            .@"switch", .switch_comma => syntax.stripped(tree, tree.fullSwitch(by).?.ast.condition),
            else => return true,
        };
    }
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
