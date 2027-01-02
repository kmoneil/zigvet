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

/// Whether `node` is a call of the builtin `name`, its `@` included.
pub fn isBuiltin(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    return switch (tree.nodeTag(node)) {
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), name),
        else => false,
    };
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

/// A place a statement stores to, and the value it is given: null when
/// none is written for it alone (`a, b = pair();`).
pub const Store = struct { place: Node.Index, value: ?Node.Index };

/// What `node` stores to: `a` of `a = v`, and each of `a, b.c = v`, with
/// its own element for a value when `v` is a literal. Not a `const x` or
/// `var x` among them, which declares; nothing when `node` is no
/// assignment. Every rule that looks for a store asks it here, so that
/// both forms are read (#490).
pub fn stores(tree: *const Ast, node: Node.Index) Stores {
    return .{ .tree = tree, .node = node };
}

pub const Stores = struct {
    tree: *const Ast,
    node: Node.Index,
    at: usize = 0,

    pub fn next(s: *Stores) ?Store {
        const tree = s.tree;
        switch (tree.nodeTag(s.node)) {
            .assign => {
                if (s.at > 0) return null;
                s.at = 1;
                const place, const value = tree.nodeData(s.node).node_and_node;
                return .{ .place = place, .value = value };
            },
            .assign_destructure => {
                const full = tree.assignDestructure(s.node);
                while (s.at < full.ast.variables.len) {
                    const place = full.ast.variables[s.at];
                    defer s.at += 1;
                    if (tree.fullVarDecl(place) != null) continue;
                    var buffer: [2]Node.Index = undefined;
                    const values: []const Node.Index = if (tree.fullArrayInit(&buffer, full.ast.value_expr)) |init| init.ast.elements else &.{};
                    return .{ .place = place, .value = if (s.at < values.len) values[s.at] else null };
                }
                return null;
            },
            else => return null,
        }
    }
};

/// Whether `node` gives the name `name` a new value whole.
pub fn assigns(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    var places = stores(tree, node);
    while (places.next()) |store| if (isName(tree, store.place, name)) return true;
    return false;
}

/// Whether the places `a` and `b` are the same, or one holds the other:
/// `self` or `self.*` and `self.list`, `list` and `list[0]`.
pub fn overlaps(tree: *const Ast, a: Node.Index, b: Node.Index) bool {
    const short, const long = if (tokenCount(tree, whole(tree, a)) <= tokenCount(tree, whole(tree, b))) .{ whole(tree, a), whole(tree, b) } else .{ whole(tree, b), whole(tree, a) };
    const count = tokenCount(tree, short);
    for (0..count) |i| {
        const at: Ast.TokenIndex = @intCast(i);
        if (!std.mem.eql(u8, tree.tokenSlice(tree.firstToken(short) + at), tree.tokenSlice(tree.firstToken(long) + at))) return false;
    }
    if (count == tokenCount(tree, long)) return true;
    return switch (tree.tokenTag(tree.firstToken(long) + count)) {
        .period, .period_asterisk, .l_bracket => true,
        else => false,
    };
}

/// The place `node` points at all of: `self` of `self.*`.
fn whole(tree: *const Ast, node: Node.Index) Node.Index {
    return if (tree.nodeTag(node) == .deref) tree.nodeData(node).node else node;
}

fn tokenCount(tree: *const Ast, node: Node.Index) Ast.TokenIndex {
    return tree.lastToken(node) + 1 - tree.firstToken(node);
}

/// Whether `target`, what a store writes or `&` takes, holds all of
/// `place`: `place` itself or a name or field it is reached through, maybe
/// through `.*` (`l.* = .empty` for `l`, `self.* = .{}` for `self.list`).
pub fn covers(tree: *const Ast, target: Node.Index, place: Node.Index) bool {
    var n = target;
    while (true) switch (tree.nodeTag(n)) {
        .grouped_expression => n = tree.nodeData(n).node_and_token[0],
        .deref => n = tree.nodeData(n).node,
        else => break,
    };
    const first = tree.firstToken(n);
    const place_first = tree.firstToken(place);
    const len = tree.lastToken(n) - first + 1;
    const place_len = tree.lastToken(place) - place_first + 1;
    if (len > place_len) return false;
    for (0..len) |k| {
        if (!std.mem.eql(u8, tree.tokenSlice(@intCast(first + k)), tree.tokenSlice(@intCast(place_first + k)))) return false;
    }
    return len == place_len or tree.tokenTag(@intCast(place_first + len)) == .period;
}

/// A comparison's operator, with what it is asked about on its left.
pub const Rel = enum {
    eq,
    ne,
    lt,
    le,
    gt,
    ge,

    pub fn of(tag: Node.Tag) ?Rel {
        return switch (tag) {
            .equal_equal => .eq,
            .bang_equal => .ne,
            .less_than => .lt,
            .less_or_equal => .le,
            .greater_than => .gt,
            .greater_or_equal => .ge,
            else => null,
        };
    }

    /// What holds when the comparison does not.
    pub fn negate(r: Rel) Rel {
        return switch (r) {
            .eq => .ne,
            .ne => .eq,
            .lt => .ge,
            .ge => .lt,
            .le => .gt,
            .gt => .le,
        };
    }

    /// The same comparison with its sides swapped.
    pub fn flip(r: Rel) Rel {
        return switch (r) {
            .eq, .ne => r,
            .lt => .gt,
            .gt => .lt,
            .le => .ge,
            .ge => .le,
        };
    }
};

/// The value of `node` when it is an integer literal.
pub fn number(tree: *const Ast, node: Node.Index) ?u64 {
    if (tree.nodeTag(node) != .number_literal) return null;
    return std.fmt.parseInt(u64, tree.tokenSlice(tree.nodeMainToken(node)), 0) catch null;
}

/// How wide the slice `slice` is where its bounds show it: both numbers
/// (`text[0..4]`), or the end so far past the start (`text[i .. i + 4]`).
pub fn width(tree: *const Ast, slice: Ast.full.Slice) ?u64 {
    const from, const start = offset(tree, slice.ast.start);
    const to, const end = offset(tree, slice.ast.end.unwrap() orelse return null);
    if ((from == null) != (to == null)) return null;
    if (from) |base| if (!isPlace(tree, base) or !sameTokens(tree, base, to.?)) return null;
    return std.math.sub(u64, end, start) catch null;
}

/// `node` as a place and a number added to it, either of which may not be
/// there: `i` and 4 of `i + 4`, `i` and 0 of `i`, and 4 alone of `4`.
fn offset(tree: *const Ast, node: Node.Index) struct { ?Node.Index, u64 } {
    if (number(tree, node)) |n| return .{ null, n };
    if (tree.nodeTag(node) != .add) return .{ node, 0 };
    const lhs, const rhs = tree.nodeData(node).node_and_node;
    if (number(tree, rhs)) |n| return .{ lhs, n };
    if (number(tree, lhs)) |n| return .{ rhs, n };
    return .{ node, 0 };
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
