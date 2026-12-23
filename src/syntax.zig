//! What the rules ask of a node by itself, as the file writes it: whether
//! it is a name, the last name of a path, two nodes the same text. What
//! needs the nodes around it, or what a name stands for, is in types.zig.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;

/// Whether `node` is the name `name`.
pub fn isName(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    return tree.nodeTag(node) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), name);
}

/// Whether `node` is `null`.
pub fn isNull(tree: *const Ast, node: Node.Index) bool {
    return isName(tree, node, "null");
}

/// The last name of `node`: `free` of `gpa.free`, `fmt` of `fmt`. Null
/// when it is neither a name nor a field of something.
pub fn lastName(tree: *const Ast, node: Node.Index) ?[]const u8 {
    return switch (tree.nodeTag(node)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(node)),
        .field_access => tree.tokenSlice(tree.nodeData(node).node_and_token[1]),
        else => null,
    };
}

/// Whether the last name of `node` is `name`: `heap` of `std.heap`.
pub fn lastNameIs(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    return std.mem.eql(u8, lastName(tree, node) orelse return false, name);
}

/// Whether `node` is a name or a field of one: `list`, `self.list`.
pub fn isPlace(tree: *const Ast, node: Node.Index) bool {
    var n = node;
    while (tree.nodeTag(n) == .field_access) n = tree.nodeData(n).node_and_token[0];
    return tree.nodeTag(n) == .identifier;
}

/// `node` through `&`, `.*` and parentheses.
pub fn stripped(tree: *const Ast, node: Node.Index) Node.Index {
    var n = node;
    while (true) switch (tree.nodeTag(n)) {
        .address_of, .deref => n = tree.nodeData(n).node,
        .grouped_expression => n = tree.nodeData(n).node_and_token[0],
        else => return n,
    };
}

/// The value of `node` when it is an integer literal.
pub fn number(tree: *const Ast, node: Node.Index) ?u64 {
    if (tree.nodeTag(node) != .number_literal) return null;
    return std.fmt.parseInt(u64, tree.tokenSlice(tree.nodeMainToken(node)), 0) catch null;
}

/// Whether `a` and `b` are the same tokens.
pub fn sameTokens(tree: *const Ast, a: Node.Index, b: Node.Index) bool {
    const a_first = tree.firstToken(a);
    const b_first = tree.firstToken(b);
    const len = tree.lastToken(a) - a_first;
    if (tree.lastToken(b) - b_first != len) return false;
    for (0..len + 1) |k| {
        const x: Ast.TokenIndex = @intCast(a_first + k);
        const y: Ast.TokenIndex = @intCast(b_first + k);
        if (tree.tokenTag(x) != tree.tokenTag(y)) return false;
        if (!std.mem.eql(u8, tree.tokenSlice(x), tree.tokenSlice(y))) return false;
    }
    return true;
}
