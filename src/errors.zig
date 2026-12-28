//! What a function's error set, as written, says it can return. Two rules
//! ask: cancel of `error.Canceled`, lost of `error.OutOfMemory`.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;

const types = @import("types.zig");
const Types = types.Types;

/// An error a rule asks about, and the set std declares that is that error
/// alone.
pub const Known = enum {
    canceled,
    out_of_memory,

    fn name(k: Known) []const u8 {
        return switch (k) {
            .canceled => "Canceled",
            .out_of_memory => "OutOfMemory",
        };
    }

    fn set(k: Known) []const []const u8 {
        return switch (k) {
            .canceled => &.{ "std", "Io", "Cancelable" },
            .out_of_memory => &.{ "std", "mem", "Allocator", "Error" },
        };
    }
};

/// The error set `fn_decl` is declared to return, as written: `E` of
/// `E!T`. Null for an inferred set (`!T`) and for no error at all.
pub fn setOf(tree: *const Ast, fn_decl: Node.Index) ?Node.Index {
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
    const return_type = proto.ast.return_type.unwrap() orelse return null;
    if (tree.nodeTag(return_type) != .error_union) return null;
    return tree.nodeData(return_type).node_and_node[0];
}

/// Whether `set`, an error set as written, names `known`: in an
/// `error{...}`, as the set std declares (`Io.Cancelable`), by a name the
/// file declares as either (`InitError`, `Client.InitError`), or in a part
/// of a merge (`error{ TlsAlert, EndOfStream } || Io.Cancelable`).
pub fn holds(t: Types, set: Node.Index, known: Known) bool {
    return holdsWithin(t, set, known, 0);
}

fn holdsWithin(t: Types, set: Node.Index, known: Known, depth: u8) bool {
    const tree = t.tree;
    if (depth > 8) return false;
    switch (tree.nodeTag(set)) {
        .grouped_expression => return holdsWithin(t, tree.nodeData(set).node_and_token[0], known, depth + 1),
        .error_set_decl => {
            for (tree.firstToken(set)..tree.lastToken(set) + 1) |token| {
                if (std.mem.eql(u8, tree.tokenSlice(@intCast(token)), known.name())) return true;
            }
            return false;
        },
        .merge_error_sets => {
            const lhs, const rhs = tree.nodeData(set).node_and_node;
            return holdsWithin(t, lhs, known, depth + 1) or holdsWithin(t, rhs, known, depth + 1);
        },
        .identifier => return holdsWithin(t, t.declaredValue(set) orelse return false, known, depth + 1),
        .field_access => {
            if (t.namesStd(set, known.set(), 0)) return true;
            // A set a type of the file declares: `Client.InitError`.
            const of, const name = tree.nodeData(set).node_and_token;
            const container = t.containerOf(of, 0) orelse return false;
            const decl = t.member(container, .variable, tree.tokenSlice(name)) orelse return false;
            return holdsWithin(t, tree.fullVarDecl(decl).?.ast.init_node.unwrap() orelse return false, known, depth + 1);
        },
        else => return false,
    }
}

test holds {
    const gpa = std.testing.allocator;
    const source =
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\const Own = error{ Bad, OutOfMemory };
        \\const S = struct { const Error = Own || error{Worse}; };
        \\fn a() error{OutOfMemory}!void {}
        \\fn b() Allocator.Error!void {}
        \\fn c() (error{Bad} || std.mem.Allocator.Error)!void {}
        \\fn d() S.Error!void {}
        \\fn e() error{Bad}!void {}
        \\fn f() std.Io.Cancelable!void {}
        \\fn g() !void {}
        \\fn h() void {}
        \\fn i() other.Error!void {}
    ;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const t: Types = try .init(arena_state.allocator(), &tree);
    var memory: std.ArrayList(u8) = .empty;
    var canceled: std.ArrayList(u8) = .empty;
    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) != .fn_decl) continue;
        const set = setOf(&tree, decl) orelse continue;
        const name = types.fnName(&tree, decl);
        if (holds(t, set, .out_of_memory)) try memory.appendSlice(arena_state.allocator(), name);
        if (holds(t, set, .canceled)) try canceled.appendSlice(arena_state.allocator(), name);
    }
    try std.testing.expectEqualStrings("abcd", memory.items);
    try std.testing.expectEqualStrings("f", canceled.items);
}
