//! Rule forty, unset: a struct made by `create` and filled field by field,
//! a field with a default never set.
//!
//!     const t = try gpa.create(Thing);
//!     t.gpa = gpa;
//!     t.count = count;
//!     return t; // `extra: ?Extra = null` in Thing is never set
//!
//! `create` returns undefined memory, and only a struct literal applies a
//! field's `= default`, so a field the function never assigns is read as
//! undefined later. It compiles clean in every build mode, and Debug and
//! ReleaseSafe fill the memory with 0xaa, which in an optional's flag reads
//! as null: every test passes. ReleaseFast writes nothing, and the bytes the
//! allocator hands back decide (#376: in a real program, a ReleaseFast
//! build segfaulted in `deinit` on about 300 inputs, through two optionals
//! read as set, while Debug and ReleaseSafe passed everything). It is the
//! natural shape for building in place, where a struct holds something
//! that must not be copied, and a field added to the struct later, with a
//! default, is missed silently.
//!
//! What is reported is a local declared from a call of `create(T)` or
//! `alignedCreate(T, ...)` (under `try` or `catch` or neither), `T` a
//! struct the file declares, at its name, when the statements after it in
//! its block assign its fields through it (`t.count = n;`), every field of
//! `T` without a default among them, and hand it on (return it, store it,
//! or pass it to a call of a function the file does not declare), and some
//! field with a default other than `undefined`, not `comptime`, is never
//! assigned through it. A fill that leaves a field without a default is
//! not meant to be whole: whoever finishes it may use a literal.
//!
//! A function of the file it is handed to, by name, through its type or
//! as a method of the struct, is followed into: what it does with the
//! parameter is what is done with the local, each function once.
//!
//! Not reported, as something else may fill it: the whole struct assigned
//! (`t.* = .{ ... }`, but not `t.* = undefined`), here or in a function it
//! is followed into; the local passed to a builtin, a byte view of it
//! (`std.mem.asBytes(t)`), a method the struct does not declare called on
//! it, the local copied into another name or given to a labeled block's
//! result. A field counts as set when it is assigned anywhere after the
//! declaration, on any branch, or a part of it is (`t.list.items = ...`),
//! or its address is taken (`&t.list`), or a method is called on it
//! (`t.map.clear()`), which may set it whole. Uses in a `defer` or
//! `errdefer` are left out.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const types = @import("types.zig");
const unlock = @import("unlock.zig");

/// Appends a finding for every struct made by `create`, filled field by
/// field and handed on, with a field whose default is never set.
/// Everything is allocated with `arena`.
pub fn check(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    // Made at the first `create`, so a file with none pays nothing.
    var t: ?types.Types = null;
    for (0..tree.nodes.len) |i| {
        const block: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, block) orelse continue;
        for (statements, 0..) |statement, at| {
            const decl = tree.fullVarDecl(statement) orelse continue;
            const made = createdType(tree, decl.ast.init_node.unwrap() orelse continue) orelse continue;
            if (t == null) t = try .init(arena, tree);
            const container = t.?.containerOf(made, 0) orelse continue;
            const shared = try arena.create(Local.Shared);
            shared.* = .{};
            var local: Local = .{ .t = t.?, .name = tree.tokenSlice(decl.ast.mut_token + 1), .container = container, .shared = shared };
            if (!try local.follow(arena, statements[at + 1 ..])) continue;
            try local.add(arena, findings, decl.ast.mut_token + 1, made);
        }
    }
}

/// The type `init` makes with `create(T)` or `alignedCreate(T, ...)`,
/// through a `try` or the left of a `catch`.
fn createdType(tree: *const Ast, init: Node.Index) ?Node.Index {
    var call_node = init;
    while (true) switch (tree.nodeTag(call_node)) {
        .@"try" => call_node = tree.nodeData(call_node).node,
        .grouped_expression => call_node = tree.nodeData(call_node).node_and_token[0],
        .@"catch" => call_node = tree.nodeData(call_node).node_and_node[0],
        else => break,
    };
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, call_node) orelse return null;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    const method = tree.tokenSlice(tree.nodeData(call.ast.fn_expr).node_and_token[1]);
    const arity: usize = if (std.mem.eql(u8, method, "create")) 1 else if (std.mem.eql(u8, method, "alignedCreate")) 2 else return null;
    if (call.ast.params.len != arity) return null;
    return call.ast.params[0];
}

/// One local made by `create`, followed through the statements after it.
const Local = struct {
    t: types.Types,
    name: []const u8,
    /// The struct it points at.
    container: Node.Index,
    /// What it and the parameters it is followed into share.
    shared: *Shared,
    /// It is handed on: returned, stored, or passed to a call.
    leaves: bool = false,
    /// A field of it is assigned.
    assigned: bool = false,
    /// How many calls of functions of the file it was followed into to
    /// get here: `name` is then a parameter.
    depth: u8 = 0,

    const Shared = struct {
        /// The fields assigned through it, by name.
        set: std.StringHashMapUnmanaged(void) = .empty,
        /// What each function of the file it was handed to does with it,
        /// by the function and the parameter: each is followed once.
        followed: std.AutoHashMapUnmanaged(struct { Node.Index, usize }, Use) = .empty,
    };

    /// Notes what `later`, the statements of its block after its
    /// declaration, do with the local. False when something there may
    /// fill it some other way than field by field, or none of its fields
    /// is assigned through it, or it is not handed on.
    fn follow(l: *Local, arena: Allocator, later: []const Node.Index) Allocator.Error!bool {
        for (later) |statement| if (!try l.walk(arena, statement)) return false;
        return l.assigned and l.leaves;
    }

    /// Notes what the uses of the local under `node` do. False when one
    /// may fill it some other way.
    fn walk(l: *Local, arena: Allocator, node: Node.Index) Allocator.Error!bool {
        const tree = l.t.tree;
        var nodes: std.ArrayList(Node.Index) = .empty;
        try unlock.within(arena, tree, node, &nodes);
        for (nodes.items) |n| {
            if (tree.nodeTag(n) != .identifier) continue;
            if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(n)), l.name)) continue;
            switch (try l.use(arena, n)) {
                .other => return false,
                .assigned => l.assigned = true,
                .read => {},
                .leaves => l.leaves = true,
            }
        }
        return true;
    }

    /// What the function of the file `fn_decl` does with its parameter
    /// `index` (a method's receiver is 0), the local handed to it: its
    /// uses there are the local's. Each is followed once; one it is handed
    /// to again while being followed, as a recursive call is, adds nothing.
    fn into(l: *Local, arena: Allocator, fn_decl: Node.Index, index: usize) Allocator.Error!Use {
        const entry = try l.shared.followed.getOrPut(arena, .{ fn_decl, index });
        if (entry.found_existing) return entry.value_ptr.*;
        entry.value_ptr.* = .read;
        const found = try l.followInto(arena, fn_decl, index);
        // Put again: following may have grown the map.
        try l.shared.followed.put(arena, .{ fn_decl, index }, found);
        return found;
    }

    fn followInto(l: *Local, arena: Allocator, fn_decl: Node.Index, index: usize) Allocator.Error!Use {
        const tree = l.t.tree;
        if (l.depth >= 8) return .other;
        const proto_node, const body = tree.nodeData(fn_decl).node_and_node;
        var buffer: [1]Node.Index = undefined;
        var params = tree.fullFnProto(&buffer, proto_node).?.iterate(tree);
        var k: usize = 0;
        const name_token = while (params.next()) |param| : (k += 1) {
            if (k == index) break param.name_token orelse return .other;
        } else return .other;
        var callee: Local = .{ .t = l.t, .name = tree.tokenSlice(name_token), .container = l.container, .shared = l.shared, .depth = l.depth + 1 };
        if (!try callee.walk(arena, body)) return .other;
        if (callee.leaves) return .leaves;
        return if (callee.assigned) .assigned else .read;
    }

    const Use = enum {
        /// A field assigned, or a part of one, or its address taken.
        assigned,
        /// A field read, or the whole struct.
        read,
        /// Handed on: returned, stored, or passed to a call that keeps it.
        leaves,
        /// Something that may fill it otherwise, or that the rule does not
        /// follow: a function of the file it is passed to, a method, a
        /// copy into another name, the whole struct assigned.
        other,
    };

    /// What `node`, the local's name, does where it stands.
    fn use(l: *Local, arena: Allocator, node: Node.Index) Allocator.Error!Use {
        const tree = l.t.tree;
        const parents = l.t.parents;
        var base = node;
        var parent = parents[@backingInt(node)].unwrap() orelse return .other;
        // `t.*.field` is `t.field`; `t.* = ...` assigns the whole.
        if (tree.nodeTag(parent) == .deref) {
            const above = parents[@backingInt(parent)].unwrap() orelse return .other;
            if (tree.nodeTag(above) == .assign and tree.nodeData(above).node_and_node[0] == parent) {
                return if (isUndefined(tree, tree.nodeData(above).node_and_node[1])) .read else .other;
            }
            if (tree.nodeTag(above) != .field_access) return .read;
            base = parent;
            parent = above;
        }
        if (tree.nodeTag(parent) == .field_access) return l.fieldUse(arena, parent);
        return l.wholeUse(arena, base, parent);
    }

    /// What `parent` does with `base`, the local read whole (or
    /// `local.*`).
    fn wholeUse(l: *Local, arena: Allocator, base: Node.Index, parent: Node.Index) Allocator.Error!Use {
        const tree = l.t.tree;
        switch (tree.nodeTag(parent)) {
            .assign => {
                const lhs, const rhs = tree.nodeData(parent).node_and_node;
                if (rhs != base) return .other;
                if (tree.nodeTag(lhs) != .identifier) return .leaves;
                // Copied into another local, which the rule does not
                // follow; `_ = t;` only reads it.
                return if (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(lhs)), "_")) .read else .other;
            },
            .simple_var_decl, .local_var_decl, .aligned_var_decl, .global_var_decl => return .other,
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => return .other,
            // Out of a labeled block, to what the block gives a value.
            .@"break" => return .other,
            else => {},
        }
        var buffer: [1]Node.Index = undefined;
        if (tree.fullCall(&buffer, parent)) |call| return l.calledWith(arena, call, base);
        return .leaves;
    }

    /// What passing the local, `argument`, to `call` does: a function of
    /// the file is followed into; a byte view of it may fill it; any other
    /// call takes it on.
    fn calledWith(l: *Local, arena: Allocator, call: Ast.full.Call, argument: Node.Index) Allocator.Error!Use {
        const tree = l.t.tree;
        if (l.t.callee(call.ast.fn_expr)) |found| {
            const at = std.mem.findScalar(Node.Index, call.ast.params, argument) orelse return .other;
            return l.into(arena, found[0], at + found[1]);
        }
        const name = switch (tree.nodeTag(call.ast.fn_expr)) {
            .identifier => tree.tokenSlice(tree.nodeMainToken(call.ast.fn_expr)),
            .field_access => tree.tokenSlice(tree.nodeData(call.ast.fn_expr).node_and_token[1]),
            else => return .other,
        };
        if (std.mem.find(u8, name, "Bytes") != null) return .other;
        return .leaves;
    }

    /// What `access`, a field reached through the local, does where it
    /// stands.
    fn fieldUse(l: *Local, arena: Allocator, access: Node.Index) Allocator.Error!Use {
        const tree = l.t.tree;
        const field = tree.tokenSlice(tree.nodeData(access).node_and_token[1]);
        const is_field = types.fieldType(tree, l.container, field) != null;
        const reached = reachedFrom(l.t, access);
        const user = reached.user orelse return .read;
        switch (tree.nodeTag(user)) {
            .assign => if (tree.nodeData(user).node_and_node[0] == reached.top) {
                if (is_field) try l.shared.set.put(arena, field, {});
                return .assigned;
            },
            // Its address taken, through which it may be set.
            .address_of => if (is_field) try l.shared.set.put(arena, field, {}),
            else => {},
        }
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, user) orelse return .read;
        if (call.ast.fn_expr != reached.top) return .read;
        if (is_field) {
            // `t.map.clear()`, a method of the field, which may set it
            // whole; `t.callback()` only calls what the field holds.
            if (reached.top != access) try l.shared.set.put(arena, field, {});
            return .read;
        }
        // `t.method(...)`, a function of the struct, followed into as its
        // receiver.
        if (reached.top != access) return .read;
        return l.into(arena, types.memberFn(tree, l.container, field) orelse return .other, 0);
    }

    fn add(l: *const Local, arena: Allocator, findings: *std.ArrayList(Finding), name_token: Ast.TokenIndex, made: Node.Index) Allocator.Error!void {
        const tree = l.t.tree;
        var first: ?Ast.full.ContainerField = null;
        var more: usize = 0;
        var buffer: [2]Node.Index = undefined;
        for (tree.fullContainerDecl(&buffer, l.container).?.ast.members) |member| {
            const field = tree.fullContainerField(member) orelse continue;
            if (field.ast.tuple_like or field.comptime_token != null) continue;
            const set = l.shared.set.contains(tree.tokenSlice(field.ast.main_token));
            // A field with no default left unset: the fill is not meant
            // to be whole, and whoever finishes it may use a literal.
            const value = field.ast.value_expr.unwrap() orelse if (set) continue else return;
            if (set or isUndefined(tree, value)) continue;
            if (first == null) first = field else more += 1;
        }
        const field = first orelse return;
        const name = tree.tokenSlice(field.ast.main_token);
        try findings.append(arena, .{
            .offset = tree.tokenStart(name_token),
            .hint = try arena.print("fill it in place with a literal, `{s}.* = .{{ ... }}`, which applies every default and leaves no field out; or set `{s}.{s}` here too", .{ l.name, l.name, name }),
            .detail = .{ .unset = .{
                .local = l.name,
                .made = tree.getNodeSource(made),
                .field = name,
                .default = tree.getNodeSource(field.ast.value_expr.unwrap().?),
                .more = more,
            } },
        });
    }
};

/// The place reached from a field, and what uses it.
const Reached = struct {
    /// The outermost of what is reached from the field: `t.list.items`
    /// for `t.list` in `t.list.items[0] = x`, up to the index.
    top: Node.Index,
    /// What uses it, if anything is above it.
    user: ?Node.Index,
};

/// Up from `access`, through the fields, unwrapped optionals, dereferences
/// and indexes reached from it, to what uses that.
fn reachedFrom(t: types.Types, access: Node.Index) Reached {
    const tree = t.tree;
    var child = access;
    var up = t.parents[@backingInt(access)].unwrap();
    while (up) |above| : ({
        child = above;
        up = t.parents[@backingInt(above)].unwrap();
    }) switch (tree.nodeTag(above)) {
        .field_access, .unwrap_optional, .deref, .grouped_expression => {},
        .array_access => if (tree.nodeData(above).node_and_node[0] != child) break,
        else => break,
    };
    return .{ .top = child, .user = up };
}

fn isUndefined(tree: *const Ast, node: Node.Index) bool {
    return tree.nodeTag(node) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "undefined");
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col local.field = default (+more)`, in source order.
fn expectUnset(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), &tree, &findings);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const u = finding.detail.unset;
        try out.writer.print("{d}:{d} {s}.{s} = {s}", .{ loc.line + 1, loc.column + 1, u.local, u.field, u.default });
        if (u.more > 0) try out.writer.print(" +{d}", .{u.more});
        try out.writer.writeByte('\n');
    }
    try expect.findings(@src(), expected, out.written());
}

test "a struct from create filled field by field, a field with a default never set (#376)" {
    try expectUnset(
        \\const Thing = struct { gpa: Allocator, count: u32, extra: ?Extra = null };
        \\fn make(gpa: Allocator, count: u32) !*Thing { const t = try gpa.create(Thing); t.gpa = gpa; t.count = count; return t; }
        \\const Node = struct { value: u32, next: ?*Node = null, prev: ?*Node = null };
        \\fn stored(self: *S, gpa: Allocator) !void { const n = try gpa.create(Node); n.value = 1; n.prev = null; self.head = n; }
        \\fn appended(list: *List, gpa: Allocator) !void { const n = try gpa.create(Node); n.value = 1; try list.append(gpa, n); }
        \\fn aligned(gpa: Allocator) ?*Thing { const t = gpa.alignedCreate(Thing, null) catch return null; t.gpa = gpa; t.count = 0; return t; }
        \\const Counter = struct { name: []const u8, hits: u32 = 0, list: List = .empty };
        \\fn counted(gpa: Allocator, n: []const u8) !*Counter { const c = try gpa.create(Counter); c.name = n; c.hits += 1; try c.list.append(gpa, 1); return c; }
        \\fn undefinedFirst(gpa: Allocator) !*Thing { const t = try gpa.create(Thing); t.* = undefined; t.gpa = gpa; t.count = 0; return t; }
        \\const Pool = struct { const Self = @This(); free: ?*Self = null, size: usize, fn make(gpa: Allocator) !*Self { const p = try gpa.create(Self); p.size = 0; return .{ .pool = p }; } };
        \\fn derefed(gpa: Allocator) !*Thing { const t = try gpa.create(Thing); t.*.gpa = gpa; t.*.count = 0; return t; }
        \\fn grouped(gpa: Allocator) !*Thing { const t = (try gpa.create(Thing)); t.gpa = gpa; t.count = 0; return t; }
        \\fn logged(gpa: Allocator) !*Thing { const t = try gpa.create(Thing); t.gpa = gpa; log(t); t.count = 0; return t; }
        \\fn log(x: *const Thing) void { std.debug.print("{d}", .{x.count}); }
        \\const Box = struct { n: u32, cache: ?[]u8 = null, fn size(b: *const Box) u32 { return b.n; } fn setN(b: *Box, n: u32) void { b.n = n; } };
        \\fn boxed(gpa: Allocator) !*Box { const b = try gpa.create(Box); b.setN(4); _ = b.size(); return b; }
    ,
        \\2:53 t.extra = null
        \\4:51 n.next = null
        \\5:56 n.next = null +1
        \\6:44 t.extra = null
        \\8:61 c.hits = 0
        \\9:51 t.extra = null
        \\10:118 p.free = null
        \\11:44 t.extra = null
        \\12:44 t.extra = null
        \\13:43 t.extra = null
        \\16:40 b.cache = null
        \\
    );
}

test "not reported: a literal in place, every default set, a default of undefined, filled elsewhere or in part, kept local (#376)" {
    try expectUnset(
        \\const Thing = struct { gpa: Allocator, count: u32, extra: ?Extra = null, buf: [64]u8 = undefined, comptime kind: u8 = 1 };
        \\fn literal(gpa: Allocator) !*Thing { const t = try gpa.create(Thing); t.* = .{ .gpa = gpa, .count = 0 }; return t; }
        \\fn every(gpa: Allocator) !*Thing { const t = try gpa.create(Thing); t.gpa = gpa; t.count = 0; t.extra = null; return t; }
        \\fn derefSet(gpa: Allocator) !*Thing { const t = try gpa.create(Thing); t.gpa = gpa; t.count = 0; t.*.extra = null; return t; }
        \\fn partSet(gpa: Allocator) !*Thing { const t = try gpa.create(Thing); t.gpa = gpa; t.count = 0; t.extra.?.buf = &.{}; return t; }
        \\fn addressed(gpa: Allocator) !*Thing { const t = try gpa.create(Thing); t.gpa = gpa; t.count = 0; fill(&t.extra); return t; }
        \\fn byFile(gpa: Allocator) !*Thing { const t = try gpa.create(Thing); t.gpa = gpa; t.count = 0; setExtra(t); return t; }
        \\fn setExtra(x: *Thing) void { x.extra = null; }
        \\fn byWhole(gpa: Allocator) !*Thing { const t = try gpa.create(Thing); t.gpa = gpa; t.count = 0; reset(t); return t; }
        \\fn reset(x: *Thing) void { x.* = .{ .gpa = x.gpa, .count = 0 }; }
        \\const Box = struct { n: u32, cache: ?[]u8 = null, fn init(b: *Box) void { b.* = .{ .n = 0 }; } };
        \\fn boxInit(gpa: Allocator) !*Box { const b = try gpa.create(Box); b.n = 1; b.init(); return b; }
        \\fn byMethod(gpa: Allocator) !*Thing { const t = try gpa.create(Thing); t.gpa = gpa; t.count = 0; t.reset(); return t; }
        \\fn bytes(gpa: Allocator) !*Thing { const t = try gpa.create(Thing); t.gpa = gpa; t.count = 0; @memcpy(std.mem.asBytes(t), src); return t; }
        \\fn builtin(gpa: Allocator) !*Thing { const t = try gpa.create(Thing); t.gpa = gpa; t.count = 0; @field(t, "extra") = null; return t; }
        \\fn copied(gpa: Allocator) !*Thing { const t = try gpa.create(Thing); t.gpa = gpa; t.count = 0; const self = t; self.extra = null; return t; }
        \\fn assigned(gpa: Allocator) !*Thing { var keep: *Thing = undefined; const t = try gpa.create(Thing); t.gpa = gpa; t.count = 0; keep = t; keep.extra = null; return t; }
        \\fn kept(gpa: Allocator) !u32 { const t = try gpa.create(Thing); defer gpa.destroy(t); t.gpa = gpa; t.count = 1; return t.count; }
        \\fn nothing(gpa: Allocator) !*Thing { const t = try gpa.create(Thing); errdefer gpa.destroy(t); return t; }
        \\const Opts = struct { a: u32 = 0, b: ?u8 = null };
        \\fn opts(gpa: Allocator) !*Opts { const o = try gpa.create(Opts); return o; }
        \\fn other(gpa: Allocator) !*std.Thread { const t = try gpa.create(std.Thread); t.impl = undefined; return t; }
        \\fn fill(x: anytype) void { _ = x; }
        \\fn partial(gpa: Allocator) !*Thing { const t = try gpa.create(Thing); t.gpa = gpa; return t; }
        \\const Maps = struct { n: u32, map: Map = .{}, fn initInPlace(m: *Maps) void { m.n = 0; m.map.clear(); } };
        \\fn cleared(gpa: Allocator) !*Maps { const m = try gpa.create(Maps); m.initInPlace(); return m; }
        \\fn labeled(gpa: Allocator) !*Thing { const t = blk: { const made = try gpa.create(Thing); made.gpa = gpa; made.count = 0; break :blk made; }; t.* = .{ .gpa = gpa, .count = 0 }; return t; }
    , "");
}
