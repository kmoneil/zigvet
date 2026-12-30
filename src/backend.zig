//! Where a file tests which of the compiler's backends builds it, for the
//! rules about code that LLVM builds right and Zig's own x86_64 backend,
//! the Debug default on x86_64 Linux, does not: tail and overrun. A file
//! that asks has thought of it, and what it does then is its own choice.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;

/// How many names, each read by the declaration of the next, are followed
/// to a test: `const quick = llvm and small;` is one through `llvm`.
const deepest = 8;

/// What a file says of its backend, read once for a file that has
/// something to ask it about.
pub const Tests = struct {
    t: Types,
    /// The tokens that test the backend, in source order: `zig_backend`,
    /// those the rule adds, and each use of a name that stands for a test
    /// (`Reader`).
    marks: []const Ast.TokenIndex,
    /// Whether a `comptime` block at the top of a container tests the
    /// backend and calls `@compileError` or `assert`: the file refuses a
    /// backend.
    refuses: bool = false,
    /// The tokens of each `if` and `switch` whose condition tests the
    /// backend, first and last, in source order, those within another left
    /// out.
    branches: []const Span = &.{},
    /// Of each function asked about, whether it is one that only branches
    /// on the backend name.
    chosen: std.AutoHashMapUnmanaged(Node.Index, bool) = .empty,

    /// Reads the file. `also` are tokens that test the backend by another
    /// sign than its name, as `@sizeOf` of a vector does.
    pub fn init(arena: Allocator, t: Types, also: []const Ast.TokenIndex) Allocator.Error!Tests {
        const tree = t.tree;
        var tests: Tests = .{ .t = t, .marks = try marked(arena, t, also) };
        if (tests.marks.len == 0) return tests;
        var branches: std.ArrayList(Span) = .empty;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            if (tests.onBackend(node)) try branches.append(arena, .of(tree, node));
            if (tests.refusesIn(node)) tests.refuses = true;
        }
        std.mem.sort(Span, branches.items, {}, Span.isBefore);
        var outer: std.ArrayList(Span) = .empty;
        for (branches.items) |branch| {
            if (outer.items.len > 0 and branch.last <= outer.items[outer.items.len - 1].last) continue;
            try outer.append(arena, branch);
        }
        tests.branches = outer.items;
        return tests;
    }

    /// Whether the file tests the backend for `node`: in its function
    /// before the token `end`, at the top of a container that refuses one,
    /// or in every place its function, not `pub`, is named.
    pub fn guard(tests: *Tests, arena: Allocator, node: Node.Index, end: Ast.TokenIndex) Allocator.Error!bool {
        if (tests.refuses) return true;
        if (tests.marks.len == 0) return false;
        const body = tests.t.bodyAround(node) orelse return false;
        if (tests.in(.{ .first = tests.t.tree.firstToken(body), .last = end })) return true;
        const function = tests.t.enclosingFn(node) orelse return false;
        const asked = try tests.chosen.getOrPut(arena, function);
        if (!asked.found_existing) asked.value_ptr.* = tests.onlyInBranches(function);
        return asked.value_ptr.*;
    }

    /// Whether one of the tokens of `span` tests the backend.
    fn in(tests: Tests, span: Span) bool {
        return span.holdsOneOf(tests.marks);
    }

    /// Whether `node` is an `if` or a `switch` whose condition tests the
    /// backend.
    fn onBackend(tests: Tests, node: Node.Index) bool {
        const tree = tests.t.tree;
        const tested = if (tree.fullIf(node)) |full| full.ast.cond_expr else if (tree.fullSwitch(node)) |full| full.ast.condition else return false;
        return tests.in(.of(tree, tested));
    }

    /// Whether `node` is a `comptime` block at the top of a container that
    /// tests the backend, and compiles for some alone.
    fn refusesIn(tests: Tests, node: Node.Index) bool {
        const tree = tests.t.tree;
        if (tree.nodeTag(node) != .@"comptime") return false;
        const parent = tests.t.parents[@backingInt(node)].unwrap() orelse return false;
        var buffer: [2]Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, parent) == null) return false;
        const span: Span = .of(tree, node);
        if (!tests.in(span)) return false;
        for (span.first..span.last + 1) |token| {
            const refusal = switch (tree.tokenTag(@intCast(token))) {
                .builtin => "@compileError",
                .identifier => "assert",
                else => continue,
            };
            if (std.mem.eql(u8, tree.tokenSlice(@intCast(token)), refusal)) return true;
        }
        return false;
    }

    /// Whether `function`, one that is not `pub`, is named outside itself,
    /// and each time in a branch on the backend.
    fn onlyInBranches(tests: Tests, function: Node.Index) bool {
        const tree = tests.t.tree;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, function).?;
        if (proto.visib_token != null) return false;
        const own: Span = .of(tree, function);
        var named = false;
        for (tests.t.mentionsIn(.root, types.fnName(tree, function))) |word| {
            if (word.token >= own.first and word.token <= own.last) continue;
            const after = std.sort.partitionPoint(Span, tests.branches, word.token, Span.startsBy);
            if (after == 0 or word.token > tests.branches[after - 1].last) return false;
            named = true;
        }
        return named;
    }
};

/// The tokens of a node, the first and the last.
const Span = struct {
    first: Ast.TokenIndex,
    last: Ast.TokenIndex,

    fn of(tree: *const Ast, node: Node.Index) Span {
        return .{ .first = tree.firstToken(node), .last = tree.lastToken(node) };
    }

    fn isBefore(_: void, a: Span, b: Span) bool {
        return a.first < b.first or a.first == b.first and a.last > b.last;
    }

    fn startsBy(token: Ast.TokenIndex, span: Span) bool {
        return span.first <= token;
    }

    /// Whether one of `tokens`, in source order, is in it.
    fn holdsOneOf(span: Span, tokens: []const Ast.TokenIndex) bool {
        const at = std.sort.partitionPoint(Ast.TokenIndex, tokens, span.first, precedes);
        return at < tokens.len and tokens[at] <= span.last;
    }

    fn precedes(first: Ast.TokenIndex, token: Ast.TokenIndex) bool {
        return token < first;
    }
};

/// A name that stands for a test where what it is declared as holds one: a
/// variable's value (`const llvm = builtin.zig_backend == .stage2_llvm;`),
/// or the body of a function that returns a `bool`.
const Reader = struct {
    name: []const u8,
    span: Span,

    fn of(tree: *const Ast, node: Node.Index) ?Reader {
        if (tree.fullVarDecl(node)) |decl| {
            const value = decl.ast.init_node.unwrap() orelse return null;
            // A type says nothing by what is somewhere in it.
            var buffer: [2]Node.Index = undefined;
            if (tree.fullContainerDecl(&buffer, value) != null) return null;
            return .{ .name = tree.tokenSlice(decl.ast.mut_token + 1), .span = .of(tree, value) };
        }
        if (tree.nodeTag(node) != .fn_decl) return null;
        if (!syntax.isName(tree, types.returned(tree, node) orelse return null, "bool")) return null;
        return .{ .name = types.fnName(tree, node), .span = .of(tree, tree.nodeData(node).node_and_node[1]) };
    }
};

/// The tokens of `Tests.marks`: `zig_backend`, `also`, and the uses of each
/// `Reader`, found from those.
fn marked(arena: Allocator, t: Types, also: []const Ast.TokenIndex) Allocator.Error![]const Ast.TokenIndex {
    const tree = t.tree;
    var marks: std.ArrayList(Ast.TokenIndex) = .empty;
    try marks.appendSlice(arena, also);
    for (t.mentionsIn(.root, "zig_backend")) |word| try marks.append(arena, word.token);
    if (marks.items.len == 0) return &.{};
    var readers: std.ArrayList(Reader) = .empty;
    for (0..tree.nodes.len) |i| if (Reader.of(tree, @fromBackingInt(@intCast(i)))) |reader| try readers.append(arena, reader);
    var followed: std.StringHashMapUnmanaged(void) = .empty;
    for (0..deepest) |_| {
        const before = marks.items.len;
        std.mem.sort(Ast.TokenIndex, marks.items, {}, std.sort.asc(Ast.TokenIndex));
        var found: std.ArrayList(Ast.TokenIndex) = .empty;
        for (readers.items) |reader| {
            if (!reader.span.holdsOneOf(marks.items) or (try followed.getOrPut(arena, reader.name)).found_existing) continue;
            for (t.mentionsIn(.root, reader.name)) |word| try found.append(arena, word.token);
        }
        try marks.appendSlice(arena, found.items);
        if (marks.items.len == before) break;
    }
    std.mem.sort(Ast.TokenIndex, marks.items, {}, std.sort.asc(Ast.TokenIndex));
    return marks.items;
}
