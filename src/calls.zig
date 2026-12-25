//! The calls a file makes of its own functions, by the function called. A
//! function that is not `pub` is given what one of these gives it, and
//! nothing else, so a rule that would ask what a parameter may be reads
//! them. Those in tests are left out unless asked for, as a test picks what
//! it gives, and so are those in a function that only tests call, which
//! gives on what they picked.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const types = @import("types.zig");
const Types = types.Types;

pub const Calls = struct {
    arena: Allocator,
    t: Types,
    /// Whether the calls in tests, and in what only tests call, are among
    /// them.
    tests: bool = false,
    /// Gathered at the first question: what a call calls takes a search,
    /// and most files are never asked.
    found: ?std.AutoHashMapUnmanaged(Node.Index, std.ArrayList(Call)) = null,

    /// The calls of `function`, one the file declares, in no order that
    /// says anything.
    pub fn of(c: *Calls, function: Node.Index) Allocator.Error![]const Call {
        if (c.found == null) try c.gather();
        return if (c.found.?.get(function)) |calls| calls.items else &.{};
    }

    fn gather(c: *Calls) Allocator.Error!void {
        const tree = c.t.tree;
        var made: std.ArrayList(Made) = .empty;
        var called: std.AutoHashMapUnmanaged(Node.Index, void) = .empty;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            var buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&buffer, node) orelse continue;
            const function, const receiver = c.t.callee(call.ast.fn_expr) orelse continue;
            try called.put(c.arena, function, {});
            if (!c.tests and c.t.inTest(node)) continue;
            const by: Node.OptionalIndex = if (c.t.enclosingFn(node)) |caller| caller.toOptional() else .none;
            try made.append(c.arena, .{ .by = by, .function = function, .call = .{ .node = node, .receiver = receiver } });
        }
        const used = if (c.tests) null else try c.usedBy(made.items, &called);
        var all: std.AutoHashMapUnmanaged(Node.Index, std.ArrayList(Call)) = .empty;
        for (made.items) |m| {
            if (used) |by| if (!by.contains(m.by)) continue;
            const entry = try all.getOrPutValue(c.arena, m.function, .empty);
            try entry.value_ptr.append(c.arena, m.call);
        }
        c.found = all;
    }

    /// A call outside the tests, of `function`, and the function it is in:
    /// none for one at the top of a file or a type.
    const Made = struct { by: Node.OptionalIndex, function: Node.Index, call: Call };

    /// The functions with a call among `made` that run outside the tests:
    /// those other files can call, those nothing in the file calls, which
    /// are handed on by name, and all that these call.
    fn usedBy(c: *const Calls, made: []const Made, called: *const std.AutoHashMapUnmanaged(Node.Index, void)) Allocator.Error!std.AutoHashMapUnmanaged(Node.OptionalIndex, void) {
        var callees: std.array_hash_map.Auto(Node.OptionalIndex, std.ArrayList(Node.Index)) = .empty;
        for (made) |m| {
            const entry = try callees.getOrPutValue(c.arena, m.by, .empty);
            try entry.value_ptr.append(c.arena, m.function);
        }
        var next: std.ArrayList(Node.OptionalIndex) = .empty;
        for (callees.keys()) |by| {
            const function = by.unwrap();
            if (function == null or isPublic(c.t, function.?) or !called.contains(function.?)) try next.append(c.arena, by);
        }
        var used: std.AutoHashMapUnmanaged(Node.OptionalIndex, void) = .empty;
        while (next.pop()) |by| {
            if ((try used.getOrPut(c.arena, by)).found_existing) continue;
            const functions = callees.get(by) orelse continue;
            for (functions.items) |function| try next.append(c.arena, function.toOptional());
        }
        return used;
    }
};

/// Whether other files can call `function`: it is `pub`, and so is every
/// type and function it is in.
pub fn isPublic(t: Types, function: Node.Index) bool {
    const tree = t.tree;
    var node = function;
    while (t.parents[@backingInt(node)].unwrap()) |parent| : (node = parent) {
        var buffer: [1]Node.Index = undefined;
        const marker = if (tree.nodeTag(node) == .fn_decl)
            tree.fullFnProto(&buffer, node).?.visib_token
        else if (tree.fullVarDecl(node)) |decl| decl.visib_token else continue;
        if (marker == null) return false;
    }
    return true;
}

/// A call, and how many of the function's parameters come before its first
/// argument: 1 for a method's receiver.
pub const Call = struct {
    node: Node.Index,
    receiver: usize,

    /// What the call gives the function's parameter at `index`, counting
    /// its receiver. Null for the receiver itself, and for one that the
    /// call does not give.
    pub fn argument(call: Call, tree: *const Ast, index: usize) ?Node.Index {
        var buffer: [1]Node.Index = undefined;
        const params = tree.fullCall(&buffer, call.node).?.ast.params;
        if (index < call.receiver or index - call.receiver >= params.len) return null;
        return params[index - call.receiver];
    }
};

test Calls {
    const source =
        \\const S = struct {
        \\    fn keep(s: *S, n: u8) void { _ = s; _ = n; }
        \\    fn twice(s: *S) void { s.keep(1); S.keep(s, 2); }
        \\};
        \\fn once(a: u8, b: u8) void { _ = a; _ = b; }
        \\fn never() void {}
        \\fn main() void { once(3, 4); }
        \\test once { once(5, 6); expectOnce(7); }
        \\fn expectOnce(a: u8) void { both(a); }
        \\fn both(a: u8) void { once(a, 8); if (a > 0) both(a - 1); }
        \\const top = once(9, 10);
        \\fn handler(a: u8) void { deep(a); }
        \\fn deep(a: u8) void { once(a, 11); }
        \\const handlers = .{handler};
        \\
    ;
    var tree = try Ast.parse(std.testing.allocator, source, .{});
    defer tree.deinit(std.testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t: Types = try .init(arena.allocator(), &tree);
    var calls: Calls = .{ .arena = arena.allocator(), .t = t };
    var given: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer given.deinit();
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .fn_decl) continue;
        const function: Node.Index = @fromBackingInt(@intCast(i));
        try given.writer.print("{s}:", .{types.fnName(&tree, function)});
        for (try calls.of(function)) |call| {
            for (0..3) |index| try given.writer.print(" {s}", .{if (call.argument(&tree, index)) |node| tree.getNodeSource(node) else "-"});
            try given.writer.writeAll(";");
        }
        try given.writer.writeAll("\n");
    }
    // The receiver of `s.keep(1)` is no argument, and neither the test's
    // call nor those of what only it calls are among `once`'s.
    try std.testing.expectEqualStrings(
        \\keep: - 1 -; s 2 -;
        \\twice:
        \\once: 3 4 -; 9 10 -; a 11 -;
        \\never:
        \\main:
        \\expectOnce:
        \\both:
        \\handler:
        \\deep: a - -;
        \\
    , given.written());
}
