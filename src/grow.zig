//! Rule fourteen, grow: a pointer into a list's items, kept across a call
//! that can move them.
//!
//!     const first = &list.items[0];
//!     try list.append(gpa, x);
//!     first.* = 7; // append moved the items when the list was full
//!
//! `append` reallocates when the list has no room, and `first` is left
//! pointing at freed memory. The same holds for `getPtr`, or `getOrPut`'s
//! `value_ptr`, kept across a `put` on the same map, and for a `for` over
//! `list.items` whose body appends to `list`: the loop took the slice once
//! and walks on through the old memory. It compiles clean in every build
//! mode, and it works whenever the list happened to have room, which is
//! most test runs.
//!
//! A `std.Io.Reader`'s buffer moves the same way (#188): a slice from
//! `in.buffered()`, `in.peek(n)` or `in.take(n)`, kept across a call that
//! reads more, such as `in.fill(n)`, shows other bytes once the reader
//! rebases, moving what it has not handed out yet to the start of its
//! buffer and reading new bytes in after.
//!
//! Across the methods of one type (#189): a method whose doc comment says
//! the slice it returns stays valid (until `deinit`, for the value's life,
//! never moves), while another method grows the list it is a slice of. See
//! `promised` for what it reads.
//!
//! In one statement (#540), with no local to see:
//!
//!     put(list.items, 1, try add(gpa, list));
//!     list.items[1] = try add(gpa, list);
//!
//! Zig works out what a call is called on and then its arguments, the
//! values of an initializer, and the place an assignment stores to before
//! the value, in the order they are written. `list.items` is the old slice
//! by the time `add` has grown the list. See `ordered`.
//!
//! What points in is a local made with `&x.items[...]`, `x.items` or a
//! slice of it, `x.addOne(...)` and its kind when the file shows `x` is an
//! `ArrayList`, or `x.getPtr(...)`, `x.getOrPut(...)`, `x.getEntry(...)`
//! and their kind when it shows `x` is a hash map, as escape finds types;
//! what an `if` captures from such a `getPtr`; a `for` over `x.items` or a
//! slice of it; and a local made with `x.buffered()`, `x.peek(...)`,
//! `x.take(...)` and their kind, or a slice of one, when the file shows `x`
//! is a reader (a type named `Reader` it does not declare itself, or the
//! `interface` of one, `&file_reader.interface`) not made with `fixed`,
//! whose buffer is the bytes it reads and never moves. What moves is a call
//! on the same `x`, as written, that can reallocate: `append`,
//! `appendSlice`, `insert`, `addOne`, `resize`, `ensureTotalCapacity` and
//! the rest for a list, `put`, `getOrPut`, `fetchPut`,
//! `ensureTotalCapacity` and the rest for a map, and for a reader any call
//! that can read more: `fill`, `fillMore`, `rebase`, and those named
//! `peek`, `take`, `discard`, `read`, `stream`, `append` or `alloc` and
//! more, but not `toss`, which only moves the reader on.
//!
//! Through the file's own functions (#273, #540): a list is moved by one
//! that is handed it, or what holds it, as an argument or as what it is
//! called on (`add(gpa, &list)`, `s.add(...)` for `s.items`), when that calls
//! one of the list's moving calls on it, or hands it on to one that does,
//! however many functions on that is; for the next turn of a `for`, one at
//! most, as `usedAfter` says. A local made by a method that returns, on
//! every path, a pointer to an element of a list field of its receiver,
//! into one, or a slice of its items (`s.itemAt(at)` with
//! `return &s.items.items[at];`) points into that field, as
//! `&s.items.items[at]` does, and so does `&x.items[i].field`, a pointer
//! into an element.
//!
//! It is reported when, on a path after the call, the local is used, or
//! the `for` goes on to its next turn: later in the same statement or
//! block, after the
//! loop or block a `break` leaves, or on the next turn of a loop around
//! the call that the local was declared outside of, with no `return`,
//! `break` or `continue` that leaves first.
//!
//! Not reported: the `AssumeCapacity` calls, which cannot move anything; a
//! pointer into what an element points at (`&workers.items[0].state` of an
//! `ArrayList(*Worker)`, #488), which stays where it is; a
//! use in another branch of the `if` or another prong of the `switch` the
//! call is in, or after a `continue` to a loop the local is declared in,
//! which takes it again; a call a `return` holds, after which nothing runs,
//! and a use in the condition of a loop a `break` after the call leaves
//! (#279); a call that comes, on every path from the
//! pointer, after the list or map, or what holds it, is stored again
//! (`s.list = saved;`, `list.* = .empty;`), which grows what was stored; a
//! pointer taken again before the use; a length, or `found_existing` or
//! `index`, read out of it, which are copies; a `getOrPut` that makes a new
//! entry only on a path that leaves at once, when a `getOrPut` made the
//! pointer and so left a free slot; a list handed on with room made in it
//! before the pointer is taken (`try list.ensureUnusedCapacity(gpa, 1);`),
//! as whoever wrote that knows what is added; a `for` that captures no item
//! (`|_|`), which reads their number once; a type's own `append` that moves nothing,
//! only filling a buffer (#540); a map or reader handed to a call, and, but
//! in one statement, a list handed to one the file does not declare, which
//! only the callee can judge; and a type the file does not show, such as
//! `std.SegmentedList`, whose elements never move.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");
const expect = @import("expect.zig");
const kept = @import("kept.zig");
const paths = @import("paths.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");

/// Appends a finding for every call that can move what a pointer kept
/// across it points into. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: types.Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    var rule: Rule = .{ .arena = arena, .tree = tree, .findings = findings, .t = t };
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        switch (tree.nodeTag(node)) {
            .for_simple, .@"for" => try rule.loop(node),
            .if_simple, .@"if" => try rule.captured(node),
            else => try rule.ordered(node),
        }
        var container_buffer: [2]Node.Index = undefined;
        if (tree.fullContainerDecl(&container_buffer, node)) |container| try rule.promised(node, container.ast.members);
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, node) orelse continue;
        for (statements, 0..) |statement, at| {
            const decl = tree.fullVarDecl(statement) orelse continue;
            const init = decl.ast.init_node.unwrap() orelse continue;
            var into = try rule.pointsInto(init) orelse continue;
            // Only when the pointer's own `getOrPut` found its key on the
            // path that goes on: a new entry may take the last free slot.
            if (into.slot_left) into.slot_left = try rule.insertsOnlyToLeave(if (tree.nodeTag(init) == .@"try") tree.nodeData(init).node else init);
            try rule.keeps(node, statements[at + 1 ..], into, tree.tokenSlice(decl.ast.mut_token + 1));
        }
    }
}

const hint_ordered = "call it first, in a statement of its own (`const value = ...;`), so that everything else here is worked out after it";
const hint_ordered_len = "keep the length it reads here in a constant, as the call may change it, then call it in a statement of its own, so that everything else here is worked out after it";
const hint_list = "keep the index and take the pointer again after it, or reserve first with `ensureUnusedCapacity` and grow with an `AssumeCapacity` call, which cannot move anything";
const hint_map = "look it up again after it, or reserve first with `ensureUnusedCapacity` and use `putAssumeCapacity` or `getOrPutAssumeCapacity`, which cannot move anything";
const hint_loop = "walk an index (`while (i < list.items.len)`) so each turn reads the items afresh, or reserve first with `ensureUnusedCapacity` and grow with an `AssumeCapacity` call";
const hint_reader = "take the slice again after it, or copy the bytes out before it (into an array, or with `gpa.dupe`) when they must outlive it";

/// What a pointer points into: the list or map, as written.
const Into = struct {
    /// The list, map or reader, as written: `s.items`.
    owner: []const u8,
    kind: Kind,
    /// Made by a `getOrPut` that found its key, which grows the map first
    /// if it has no free slot and takes none, so one is left after it.
    slot_left: bool = false,
};

const Kind = enum { list, map, reader };

/// What a path after a moving call is watched for: a use of `name`, the
/// pointer, unless it is empty, and what `scope` is to it.
const Watch = struct {
    name: []const u8 = "",
    scope: Node.Index,
    goal: Goal,

    const Goal = enum {
        /// A use before the end of `scope`, the block that declares `name`,
        /// or the `for` that captures it.
        use,
        /// The next turn of `scope`, a `for` over the items.
        turn,
        /// What is left to do of `scope`, which the call is a part of
        /// (#540).
        rest,
    };

    /// What the climb from the call says once it comes to `parent` from
    /// `child`; null while it goes on.
    fn at(watch: Watch, tree: *const Ast, parent: Node.Index, child: Node.Index) ?bool {
        if (parent != watch.scope) return null;
        return switch (watch.goal) {
            // The block's other statements are read first (`reached`).
            .use => if (isLoop(tree, parent)) false else null,
            // The end of the loop's body.
            .turn => child == tree.fullFor(parent).?.ast.then_expr,
            .rest => true,
        };
    }
};

/// What the statements after a moving call say of a pointer watched:
/// found or ruled out, a jump to a loop or block the path goes on after, or
/// nothing, the path going on after their block.
const Following = union(enum) { decided: bool, jump: Node.Index, on };

/// A method that grows a list field, and the call in it that does.
const Grower = struct { method: Node.Index, call: Node.Index };

/// A call of a method, `on.name(...)`.
const MethodCall = struct {
    name: []const u8,
    on: Node.Index,
    node: Node.Index,

    fn before(_: void, a: MethodCall, b: MethodCall) bool {
        return switch (std.mem.order(u8, a.name, b.name)) {
            .lt => true,
            .gt => false,
            .eq => @backingInt(a.node) < @backingInt(b.node),
        };
    }

    fn order(name: []const u8, call: MethodCall) std.math.Order {
        return std.mem.order(u8, name, call.name);
    }
};

/// A call that can move what a pointer points into.
const Move = struct {
    /// For a function of the file's own, the call that does, in it or in
    /// one it hands the list on to: `s.items.append` for `s.add(...)`.
    grows: ?Growth = null,
    /// The argument that says a function the file does not declare does.
    handed: ?Node.Index = null,
};

/// The call that grows a list a function is handed, the function it is in,
/// and how many functions further on that is.
const Growth = struct { call: Node.Index, function: Node.Index, away: usize };

/// A list that a function of the file's own is handed: its parameter
/// `index` is the list, or holds it at the fields `rest` (`.nodes`).
const Handed = struct {
    function: Node.Index,
    index: usize,
    rest: []const u8,

    const Context = struct {
        pub fn hash(_: Context, handed: Handed) u64 {
            var hasher: std.hash.Wyhash = .init(@backingInt(handed.function));
            hasher.update(std.mem.asBytes(&handed.index));
            hasher.update(handed.rest);
            return hasher.final();
        }
        pub fn eql(_: Context, a: Handed, b: Handed) bool {
            return a.function == b.function and a.index == b.index and std.mem.eql(u8, a.rest, b.rest);
        }
    };

    const Map = std.HashMapUnmanaged(Handed, Known, Context, std.hash_map.default_max_load_percentage);
};

/// What is known so far of a list handed to a function.
const Known = struct {
    /// What the function does with it, once it is read.
    passing: ?Passing = null,
    /// What grows it in the end, once that is asked.
    growth: union(enum) { unasked, never, by: Growth } = .unasked,
    /// The last search that came to it (`search`).
    search: u32 = 0,
};

/// A list that a search has come to, `away` functions on, from the one at
/// `from`.
const Reading = struct { handed: Handed, from: usize, away: usize };

/// What a function does with a list it is handed: the call in it that
/// grows the list, or else the functions it hands it on to.
const Passing = struct { grows: ?Node.Index = null, on: []const Handed = &.{} };

/// A function of the file's own, and 1 when it is called as a method, else 0
/// (`types.Types.callee`).
const Callee = struct { function: Node.Index, receivers: usize };

/// What `call` hands of the list `owner`, as written, to a function of the
/// file's own: the list or what holds it, as what it is called on or as an
/// argument. `t` of `t.add(x)` for `t.nodes`, `&out` of `add(gpa, &out)`
/// for `out`.
const Hands = struct {
    r: *Rule,
    call: Ast.full.Call,
    owner: []const u8,
    /// What it is called on, and then its arguments.
    at: usize = 0,

    fn next(hands: *Hands) Allocator.Error!?Handed {
        const tree = hands.r.tree;
        const function = hands.call.ast.fn_expr;
        while (hands.at <= hands.call.ast.params.len) {
            defer hands.at += 1;
            const argument = if (hands.at > 0) hands.call.ast.params[hands.at - 1] else calledOn(tree, function) orelse continue;
            const rest = restOf(tree, argument, hands.owner) orelse continue;
            const callee = try hands.r.calleeOf(function) orelse return null;
            // `Tree.add(&t, x)`: called through the type, on nothing.
            if (hands.at + callee.receivers == 0) continue;
            return .{ .function = callee.function, .index = hands.at + callee.receivers - 1, .rest = rest };
        }
        return null;
    }
};

/// Where a part of a statement points: into a list, map or reader, or to
/// what a local that points into one does.
const Points = union(enum) { into: Into, local };

/// What a call, an initializer or an assignment evaluates, in order: the
/// place an assignment stores to, or what a call is called on, and then
/// each value.
const Parts = struct {
    targets: []const Node.Index = &.{},
    /// What a call calls, or a call of a builtin itself.
    function: ?Node.Index = null,
    values: []const Node.Index,
    at: usize = 0,

    /// The parts of `node`, or null for a node of another kind. `buffer`
    /// holds what the tree does not.
    inline fn of(tree: *const Ast, node: Node.Index, buffer: *[2]Node.Index) ?Parts {
        // By its tag first: this is asked of every node there is.
        switch (tree.nodeTag(node)) {
            .call, .call_comma, .call_one, .call_one_comma => {
                const call = tree.fullCall(buffer[0..1], node).?;
                return .{ .function = call.ast.fn_expr, .values = call.ast.params };
            },
            .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => return .{ .function = node, .values = tree.builtinCallParams(buffer, node).? },
            .struct_init, .struct_init_comma, .struct_init_one, .struct_init_one_comma, .struct_init_dot, .struct_init_dot_comma, .struct_init_dot_two, .struct_init_dot_two_comma => return .{ .values = tree.fullStructInit(buffer, node).?.ast.fields },
            .array_init, .array_init_comma, .array_init_one, .array_init_one_comma, .array_init_dot, .array_init_dot_comma, .array_init_dot_two, .array_init_dot_two_comma => return .{ .values = tree.fullArrayInit(buffer, node).?.ast.elements },
            .assign, .assign_add, .assign_sub, .assign_mul, .assign_div, .assign_mod, .assign_bit_or, .assign_bit_and, .assign_bit_xor, .assign_shl, .assign_shr, .assign_add_wrap, .assign_sub_wrap, .assign_mul_wrap, .assign_add_sat, .assign_sub_sat, .assign_mul_sat, .assign_shl_sat => {
                buffer.* = tree.nodeData(node).node_and_node;
                return .{ .targets = buffer[0..1], .values = buffer[1..2] };
            },
            .assign_destructure => {
                const full = tree.assignDestructure(node);
                buffer[0] = full.ast.value_expr;
                return .{ .targets = full.ast.variables, .values = buffer[0..1] };
            },
            else => return null,
        }
    }

    /// The next part with a value after it, up to as many as anybody writes
    /// in one call: each is held against all that follow it.
    fn next(parts: *Parts, tree: *const Ast) ?Part {
        while (parts.at < 64) {
            defer parts.at += 1;
            if (parts.at < parts.targets.len) return .{ .node = parts.targets[parts.at], .role = .target, .after = parts.values };
            const at = parts.at - parts.targets.len;
            if (at >= @max(parts.values.len, 1)) return null;
            if (at > 0) return .{ .node = parts.values[at - 1], .role = if (parts.function == null) .value else .argument, .after = parts.values[at..] };
            const on = calledOn(tree, parts.function orelse continue) orelse continue;
            if (parts.values.len > 0) return .{ .node = on, .role = .receiver, .after = parts.values };
        }
        return null;
    }

    /// The name of what is called, `put` of `s.put(...)` or `@memcpy`, or
    /// nothing.
    fn called(parts: Parts, tree: *const Ast) []const u8 {
        const function = parts.function orelse return "";
        const token = tree.nodeMainToken(function);
        if (tree.tokenTag(token) == .builtin) return tree.tokenSlice(token);
        return syntax.lastName(tree, function) orelse tree.getNodeSource(function);
    }
};

/// A part of a statement, and the values evaluated after it.
const Part = struct { node: Node.Index, role: Finding.Grow.Early.Role, after: []const Node.Index };

/// Nodes that follow each other as written, by their places
/// (`types.Within`).
const Run = struct { from: u32 = 0, end: u32 = 0 };

/// Whether `node` is a name, a field of one or a literal, or the address of
/// one: nothing that calls a function.
fn isPlain(tree: *const Ast, node: Node.Index) bool {
    var n = node;
    while (true) switch (tree.nodeTag(n)) {
        .address_of, .deref, .negation => n = tree.nodeData(n).node,
        .field_access, .grouped_expression, .unwrap_optional => n = tree.nodeData(n).node_and_token[0],
        .identifier, .enum_literal, .number_literal, .char_literal, .string_literal, .multiline_string_literal => return true,
        else => return false,
    };
}

/// `x` of `x.f`, what a call of it is called on.
fn calledOn(tree: *const Ast, function: Node.Index) ?Node.Index {
    return if (tree.nodeTag(function) == .field_access) tree.nodeData(function).node_and_token[0] else null;
}

/// What is left of `owner`, as written, after `node`, when that is it or
/// holds it, or is the address of one that does: nothing for `&t.nodes`
/// and `t.nodes`, `.nodes` for `t`.
fn restOf(tree: *const Ast, node: Node.Index, owner: []const u8) ?[]const u8 {
    const place = syntax.stripped(tree, node);
    if (!syntax.isPlace(tree, place) or tree.source[tree.tokenStart(tree.firstToken(place))] != owner[0]) return null;
    const text = tree.getNodeSource(place);
    if (!std.mem.startsWith(u8, owner, text)) return null;
    const rest = owner[text.len..];
    return if (rest.len == 0 or rest[0] == '.') rest else null;
}

/// `owner`, a list, map or reader as written, as what a pointer points
/// into.
fn intoOf(tree: *const Ast, owner: Node.Index, kind: Kind) Into {
    return .{ .owner = tree.getNodeSource(owner), .kind = kind };
}

/// `F` of what `value`, returned from a method whose receiver is `self`,
/// points into: `&self.F.items[i]`, `&self.F.items[i].field`, or
/// `self.F.items` or a slice of it.
fn listFieldOf(t: types.Types, value: Node.Index, self: []const u8) ?[]const u8 {
    const tree = t.tree;
    var n = value;
    while (tree.fullSlice(n)) |slice| n = slice.ast.sliced;
    const items = elementOf(t, n) orelse n;
    return tree.tokenSlice(fieldOf(tree, itemsOf(tree, items) orelse return null, self) orelse return null);
}

/// `x.items` of `&x.items[i]` or of `&x.items[i].field`, a pointer to an
/// element or into one. Not into what an element, or a field of one,
/// points at, which stays where it is when the list moves
/// (`&workers.items[0].state` of an `ArrayList(*Worker)`, #488), where the
/// file shows the type.
fn elementOf(t: types.Types, node: Node.Index) ?Node.Index {
    const tree = t.tree;
    if (tree.nodeTag(node) != .address_of) return null;
    var operand = tree.nodeData(node).node;
    while (tree.nodeTag(operand) == .field_access) {
        operand = tree.nodeData(operand).node_and_token[0];
        if (pointsAway(t, partType(t, operand, 0) orelse continue)) return null;
    }
    if (tree.nodeTag(operand) != .array_access) return null;
    return tree.nodeData(operand).node_and_node[0];
}

/// Whether a field of a value of type `type_expr` is in what it points
/// at, not in the value.
fn pointsAway(t: types.Types, type_expr: Node.Index) bool {
    const ptr = t.tree.fullPtrType(t.aliased(type_expr)) orelse return false;
    return ptr.size == .one or ptr.size == .c;
}

/// The type of `node`, an element of a list, `x.items[i]`, or a field of
/// one, or what a pointer to one points at, where the file shows it.
fn partType(t: types.Types, node: Node.Index, depth: u8) ?Node.Index {
    const tree = t.tree;
    if (depth > 8) return null;
    switch (tree.nodeTag(node)) {
        .array_access => {
            const owner = itemsOf(tree, tree.nodeData(node).node_and_node[0]) orelse return null;
            const declared = t.typeOf(owner, 0) orelse return null;
            var list = types.pointee(tree, declared) orelse declared;
            // `const Workers = std.ArrayList(*Worker);`
            if (tree.nodeTag(list) == .identifier) list = t.declaredValue(list) orelse return null;
            var buffer: [1]Node.Index = undefined;
            const made = tree.fullCall(&buffer, list) orelse return null;
            return if (made.ast.params.len > 0) made.ast.params[0] else null;
        },
        .field_access => {
            const of, const field = tree.nodeData(node).node_and_token;
            const outer = partType(t, of, depth + 1) orelse return null;
            const container = t.containerOf(types.pointee(tree, outer) orelse outer, 0) orelse return null;
            return t.fieldTypeOf(container, tree.tokenSlice(field));
        },
        .deref => return partType(t, tree.nodeData(node).node, depth + 1),
        else => return pointedType(t, node, depth),
    }
}

/// The type of what `node` points at, a pointer to an element or into one,
/// where the file shows it: `p` of `const p = &x.items[i];`, or
/// `x.itemAt(i)`.
fn pointedType(t: types.Types, node: Node.Index, depth: u8) ?Node.Index {
    const tree = t.tree;
    if (tree.nodeTag(node) == .identifier) {
        const init = t.localInit(node) orelse return null;
        return if (tree.nodeTag(init) == .address_of) partType(t, tree.nodeData(init).node, depth + 1) else null;
    }
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return null;
    const callee, _ = t.callee(call.ast.fn_expr) orelse return null;
    return types.pointee(tree, types.returned(tree, callee) orelse return null);
}

const Rule = struct {
    arena: Allocator,
    tree: *const Ast,
    findings: *std.ArrayList(Finding),
    t: types.Types,
    /// By method of the file's own: the list field of its receiver every
    /// return points into, or null for none (`helperInto`).
    returns_into: std.AutoHashMapUnmanaged(Node.Index, ?[]const u8) = .empty,
    /// The names of the file's functions that return into a list field of
    /// their receiver, so a call to any other name is not resolved.
    helper_names: ?std.StringHashMapUnmanaged(void) = null,
    /// The lists handed to a function of the file's own that a call has
    /// come to, and how many searches there were.
    handed: Handed.Map = .empty,
    searches: u32 = 0,
    /// What the last search came to, in the order it did.
    reading: std.ArrayList(Reading) = .empty,
    /// By list, map or reader as written: the last run of nodes read where
    /// nothing moves it. The parts of a call are read after those of the
    /// calls in it, which then need not be read again.
    still: std.StringHashMapUnmanaged(Run) = .empty,
    /// By what a call calls: the file's own function it is (`calleeOf`).
    callees: std.AutoHashMapUnmanaged(Node.Index, ?Callee) = .empty,
    /// By method of the file's own: whether it moves its receiver's `items`
    /// (`movesItems`).
    own_moves: std.AutoHashMapUnmanaged(Node.Index, bool) = .empty,
    /// The names of the file's functions (`declaresFn`).
    fn_names: ?std.StringHashMapUnmanaged(void) = null,
    /// The calls reported for a part evaluated before them (`ordered`).
    ordered_calls: std.AutoHashMapUnmanaged(Node.Index, void) = .empty,
    /// By list field of a type: the first of its methods to grow it
    /// (`grower`), for the types looked at so far.
    growers: std.AutoHashMapUnmanaged(Node.Index, Grower) = .empty,
    /// The file's calls of a method, by the method's name (`callsOf`).
    method_calls: ?[]const MethodCall = null,
    /// By method a type grows a list with: the functions that call it from
    /// outside the type (`isOpen`).
    callers: std.AutoHashMapUnmanaged(Node.Index, std.AutoHashMapUnmanaged(Node.Index, void)) = .empty,

    /// The list, map or reader a local's initializer points into:
    /// `&x.items[i]`, `x.items[a..]`, `try x.addOne(gpa)`, `x.getPtr(k)` or
    /// `x.buffered()`.
    fn pointsInto(r: *Rule, init: Node.Index) Allocator.Error!?Into {
        const tree = r.tree;
        const n = unwrapped(tree, init);
        switch (tree.nodeTag(n)) {
            .address_of => {
                const owner = itemsOf(tree, elementOf(r.t, n) orelse return null) orelse return null;
                return intoOf(tree, owner, .list);
            },
            .field_access => return intoOf(tree, itemsOf(tree, n) orelse return null, .list),
            .slice_open, .slice, .slice_sentinel => {
                const sliced = tree.fullSlice(n).?.ast.sliced;
                if (itemsOf(tree, sliced)) |owner| return intoOf(tree, owner, .list);
                // `(try in.peek(8))[0..4]`: a slice of a reader's view.
                const into = try r.pointsInto(sliced) orelse return null;
                return if (into.kind == .reader) into else null;
            },
            else => return r.madeBy(n),
        }
    }

    /// What `n`, a call such as `list.addOne(gpa)`, `map.getPtr(k)` or
    /// `in.peek(4)`, makes a pointer into.
    fn madeBy(r: *Rule, n: Node.Index) Allocator.Error!?Into {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, n) orelse return null;
        if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
        const owner, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
        if (!syntax.isPlace(tree, owner)) return null;
        const name = tree.tokenSlice(method);
        if (in(name, &adds)) {
            if (!try r.declaredAs(owner, &.{ "ArrayList", "array_list" })) return null;
            return intoOf(tree, owner, .list);
        }
        if (in(name, &lookups)) {
            // `std.array_hash_map.Auto(K, V)`, as Zig 0.17 names one (#488).
            if (!try r.declaredAs(owner, &.{ "HashMap", "array_hash_map" })) return null;
            var into = intoOf(tree, owner, .map);
            into.slot_left = std.mem.startsWith(u8, name, "getOrPut") and !std.mem.endsWith(u8, name, "AssumeCapacity");
            return into;
        }
        if (in(name, &reader_views)) {
            if (!try r.isReader(owner, 0)) return null;
            return intoOf(tree, owner, .reader);
        }
        return r.helperInto(call.ast.fn_expr, owner);
    }

    /// What `on.method(...)` points into, when `method` is one of the
    /// file's own whose every return points into one list field of its
    /// receiver: a pointer to an element, or into one, or a slice of its
    /// items. `fn itemAt(s: *Store, at: usize) *Item { return
    /// &s.items.items[at]; }` makes `s.itemAt(at)` point into `s.items`
    /// (#273). A method that returns other memory on another path may
    /// return that to the caller, which the syntax cannot tell.
    fn helperInto(r: *Rule, fn_expr: Node.Index, on: Node.Index) Allocator.Error!?Into {
        const tree = r.tree;
        const t = r.t;
        if (r.helper_names == null) r.helper_names = try r.helperNames();
        if (!r.helper_names.?.contains(tree.tokenSlice(tree.nodeData(fn_expr).node_and_token[1]))) return null;
        const method, const is_method = t.callee(fn_expr) orelse return null;
        if (is_method != 1) return null;
        const gop = try r.returns_into.getOrPut(r.arena, method);
        if (!gop.found_existing) gop.value_ptr.* = try r.returnedField(method);
        const name = gop.value_ptr.* orelse return null;
        return .{ .owner = try r.arena.print("{s}.{s}", .{ tree.getNodeSource(on), name }), .kind = .list };
    }

    /// Whether `place` is a reader whose buffer can move: the file shows
    /// its type with `Reader` in the name and does not declare that type
    /// itself, or it is the `interface` of a reader (`&fr.interface`, with
    /// `fr` a `std.Io.File.Reader` or made by `file.reader(...)`), and it
    /// was not made with `fixed`, whose buffer is the bytes it reads.
    fn isReader(r: *Rule, place: Node.Index, depth: u8) Allocator.Error!bool {
        const tree = r.tree;
        if (depth > 4) return false;
        if (tree.nodeTag(place) == .identifier) if (r.t.localInit(place)) |init| {
            if (isFixed(tree, init)) return false;
            const made = if (tree.nodeTag(init) == .address_of) tree.nodeData(init).node else init;
            // `const in = &source.interface;`, or `&r` of a reader `r`.
            if (interfaceOf(tree, made)) |holder| return r.readerNamed(holder, &.{ "Reader", "reader" });
            if (tree.nodeTag(made) == .identifier) return r.isReader(made, depth + 1);
        };
        if (interfaceOf(tree, place)) |holder| return r.readerNamed(holder, &.{ "Reader", "reader" });
        return r.readerNamed(place, &.{"Reader"});
    }

    /// Whether the file shows `place`'s type with one of `words` in its
    /// name, and does not declare that type itself, as it would its own
    /// `Reader` whose `take` may keep what it returns.
    fn readerNamed(r: *Rule, place: Node.Index, words: []const []const u8) Allocator.Error!bool {
        const t = r.t;
        if (t.typeOf(place, 0)) |of| if (t.containerOf(types.pointee(r.tree, of) orelse of, 0) != null) return false;
        return r.declaredAs(place, words);
    }

    /// Whether the type the file shows for `place`, written or, for a
    /// local, made by its initializer, has one of `words` in its name.
    fn declaredAs(r: *Rule, place: Node.Index, words: []const []const u8) Allocator.Error!bool {
        const t = r.t;
        const text = if (t.typeOf(place, 0)) |of|
            r.tree.getNodeSource(of)
        else if (r.tree.nodeTag(place) == .identifier)
            r.tree.getNodeSource(t.localInit(place) orelse return false)
        else
            return false;
        // The type's own name, before its arguments: not `List(HashMap(..))`.
        const head = text[0 .. std.mem.findScalar(u8, text, '(') orelse text.len];
        for (words) |word| if (std.mem.find(u8, head, word) != null) return true;
        return false;
    }

    /// A pointer local `name`, declared in `block` before `after`, that
    /// points into `into`: reports the first call among `after` that can
    /// move it with a use of `name` after.
    fn keeps(r: *Rule, block: Node.Index, after: []const Node.Index, into: Into, name: []const u8) Allocator.Error!void {
        // A call after the last statement that names it reaches no use: a
        // loop around the call that uses it would be in that statement.
        const last = r.t.mentioning(after, name).last() orelse return;
        _ = try r.across(r.t.withinEach(after[0 .. last + 1], .no_defers), into, after, .{ .name = name, .scope = block, .goal = .use });
    }

    /// Reports the first call in `nodes` that can move what `into` holds with
    /// the pointer `watch` is of used after it. `after` are the statements
    /// after the one that takes the pointer, or the loop that does. Returns
    /// whether there was one.
    fn across(r: *Rule, nodes: types.Within, into: Into, after: []const Node.Index, watch: Watch) Allocator.Error!bool {
        var calls = nodes;
        while (calls.next()) |call| {
            const move = try r.moves(call, into) orelse continue;
            if (try r.replaced(call, watch.scope, after, into)) continue;
            if (into.slot_left and try r.insertsOnlyToLeave(call)) continue;
            if (!try r.usedAfter(call, move, watch)) continue;
            if (!r.hasRoom(after[0], into, call, move)) try r.add(call, into, watch.name, move);
            return true;
        }
        return false;
    }

    /// Whether `call` is a `getOrPut` whose new entry is made only on a
    /// path that leaves at once: `const g = try map.getOrPut(k);` then
    /// `if (!g.found_existing) { ...; return ...; }`. A key already there
    /// takes no slot, so, with a slot left by the `getOrPut` that made the
    /// pointer, the path that goes on moves nothing. Zig's own LLVM IR
    /// builder names its values this way. Asked of the pointer's own
    /// `getOrPut` as well, whose new entry may take the last free slot.
    fn insertsOnlyToLeave(r: *Rule, call: Node.Index) Allocator.Error!bool {
        const tree = r.tree;
        const parents = r.t.parents;
        var buffer: [1]Node.Index = undefined;
        const full = tree.fullCall(&buffer, call) orelse return false;
        if (!std.mem.startsWith(u8, tree.tokenSlice(tree.nodeData(full.ast.fn_expr).node_and_token[1]), "getOrPut")) return false;
        var decl = parents[@backingInt(call)].unwrap() orelse return false;
        if (tree.nodeTag(decl) == .@"try") decl = parents[@backingInt(decl)].unwrap() orelse return false;
        const var_decl = tree.fullVarDecl(decl) orelse return false;
        const result = tree.tokenSlice(var_decl.ast.mut_token + 1);
        const block = parents[@backingInt(decl)].unwrap() orelse return false;
        var statements_buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&statements_buffer, block) orelse return false;
        const at = std.mem.findScalar(Node.Index, statements, decl) orelse return false;
        if (at + 1 == statements.len) return false;
        const check_found = tree.fullIf(statements[at + 1]) orelse return false;
        if (check_found.ast.else_expr != .none) return false;
        // `!g.found_existing`.
        const cond = check_found.ast.cond_expr;
        if (tree.nodeTag(cond) != .bool_not) return false;
        const read = tree.nodeData(cond).node;
        if (tree.nodeTag(read) != .field_access) return false;
        const of, const field = tree.nodeData(read).node_and_token;
        if (!std.mem.eql(u8, tree.tokenSlice(field), "found_existing") or !syntax.isName(tree, of, result)) return false;
        var then_buffer: [2]Node.Index = undefined;
        const then = tree.blockStatements(&then_buffer, check_found.ast.then_expr) orelse (&check_found.ast.then_expr)[0..1];
        if (then.len == 0) return false;
        return switch (tree.nodeTag(then[then.len - 1])) {
            .@"return", .@"break", .@"continue" => true,
            else => false,
        };
    }

    /// `if (map.getPtr(k)) |p| { ... }`: `p` points into the map for the
    /// `if`'s body.
    fn captured(r: *Rule, node: Node.Index) Allocator.Error!void {
        const tree = r.tree;
        const full = tree.fullIf(node).?;
        const payload = full.payload_token orelse return;
        if (tree.tokenTag(payload) != .identifier) return;
        const into = try r.pointsInto(full.ast.cond_expr) orelse return;
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, full.ast.then_expr) orelse return;
        try r.keeps(full.ast.then_expr, statements, into, tree.tokenSlice(payload));
    }

    /// A `for` over `x.items`: reports the first call in its body that can
    /// move them with a path on to the next turn, or to a use of the pointer
    /// it captures.
    fn loop(r: *Rule, node: Node.Index) Allocator.Error!void {
        const tree = r.tree;
        const full = tree.fullFor(node).?;
        var capture = full.payload_token;
        for (full.ast.inputs) |input| {
            const by_pointer = tree.tokenTag(capture) == .asterisk;
            const name = tree.tokenSlice(if (by_pointer) capture + 1 else capture);
            capture += if (by_pointer) 3 else 2;
            // `for (list.items) |_|` reads how many there are, once, and none
            // of them (#540).
            if (std.mem.eql(u8, name, "_")) continue;
            const sliced = switch (tree.nodeTag(input)) {
                .slice_open, .slice, .slice_sentinel => tree.fullSlice(input).?.ast.sliced,
                else => input,
            };
            const into = intoOf(tree, itemsOf(tree, sliced) orelse continue, .list);
            const body = r.t.within(full.ast.then_expr, .no_defers);
            if (try r.across(body, into, (&node)[0..1], .{ .scope = node, .goal = .turn })) return;
            // A pointer capture, `|*item|`, is a pointer kept as well.
            if (by_pointer and try r.across(body, into, (&node)[0..1], .{ .name = name, .scope = node, .goal = .use })) return;
        }
    }

    /// Whether `node` is a call that can move what `into` holds: one on
    /// its owner, as written, or, for a list, one that hands it, or what
    /// holds it, to a function of the file's own that grows it (#273,
    /// #540). A map is not followed: what updates a program's whole state
    /// puts a new key into it only now and then.
    fn moves(r: *Rule, node: Node.Index, into: Into) Allocator.Error!?Move {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse return null;
        if (try r.movesOwner(call, into.owner, into.kind)) return .{};
        if (into.kind != .list) return null;
        var hands: Hands = .{ .r = r, .call = call, .owner = into.owner };
        while (try hands.next()) |handed| if (try r.growth(handed)) |grows| return .{ .grows = grows };
        return null;
    }

    /// Whether `call` is one on `owner`, a list, map or reader as written,
    /// that can move what it holds: by its name, or, for one the file itself
    /// declares, by what it does (#540).
    fn movesOwner(r: *Rule, call: Ast.full.Call, owner: []const u8, kind: Kind) Allocator.Error!bool {
        const tree = r.tree;
        if (tree.nodeTag(call.ast.fn_expr) != .field_access) return false;
        const on, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
        const name = tree.tokenSlice(method);
        const moving = switch (kind) {
            .list => in(name, &list_moves),
            .map => in(name, &map_moves),
            .reader => readerReads(name),
        };
        if (!moving or !std.mem.eql(u8, tree.getNodeSource(on), owner)) return false;
        const callee = try r.calleeOf(call.ast.fn_expr) orelse return true;
        return r.movesItems(callee.function, 0);
    }

    /// Whether `method`, one of the file's own, puts other memory in its
    /// receiver's `items`, or calls one on it that does: the `append` of a
    /// list the file writes itself, and not of a menu whose `items` are a
    /// buffer it fills.
    fn movesItems(r: *Rule, method: Node.Index, depth: u8) Allocator.Error!bool {
        if (depth > 8) return false;
        const known = try r.own_moves.getOrPut(r.arena, method);
        if (known.found_existing) return known.value_ptr.*;
        known.value_ptr.* = false;
        const tree = r.tree;
        const self = receiver(tree, method) orelse return false;
        var nodes = r.t.within(tree.nodeData(method).node_and_node[1], .no_defers);
        const does = while (nodes.next()) |node| {
            if (givesItems(tree, node, self)) break true;
            var buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&buffer, node) orelse continue;
            if (!syntax.isName(tree, calledOn(tree, call.ast.fn_expr) orelse continue, self)) continue;
            const callee = try r.calleeOf(call.ast.fn_expr) orelse continue;
            if (try r.movesItems(callee.function, depth + 1)) break true;
        } else false;
        try r.own_moves.put(r.arena, method, does);
        return does;
    }

    /// The call that grows a list a function is handed: in it, or in one of
    /// the file's own that it hands the list on to, however many functions
    /// on.
    fn growth(r: *Rule, handed: Handed) Allocator.Error!?Growth {
        if ((try r.handed.getOrPutValue(r.arena, handed, .{})).value_ptr.growth == .unasked) try r.search(handed);
        return switch (r.handed.get(handed).?.growth) {
            .by => |grows| grows,
            .never => null,
            .unasked => unreachable,
        };
    }

    /// Finds what grows the list that `first` is handed: the nearest, as
    /// those one function further on are read after. Each it passes on the
    /// way there is known from then on, and each it comes to when nothing
    /// does, so that a file's functions are read once.
    fn search(r: *Rule, first: Handed) Allocator.Error!void {
        r.searches += 1;
        r.reading.clearRetainingCapacity();
        try r.comeTo(first, 0, 0);
        // One that a search before found grown further on. Another as far as
        // it is may still grow it itself.
        var by: ?usize = null;
        var at: usize = 0;
        while (at < r.reading.items.len) : (at += 1) {
            const here = r.reading.items[at];
            if (by) |known| if (here.away > r.reading.items[known].away) break;
            const passing = try r.passingOf(here.handed);
            if (passing.grows) |call| return r.grownBy(at, .{ .call = call, .function = here.handed.function, .away = 0 });
            if (by == null) switch (r.handed.get(here.handed).?.growth) {
                .unasked => for (passing.on) |next| try r.comeTo(next, at, here.away + 1),
                .never => {},
                .by => by = at,
            };
        }
        if (by) |known| return r.grownBy(known, r.handed.get(r.reading.items[known].handed).?.growth.by);
        for (r.reading.items) |none| r.handed.getPtr(none.handed).?.growth = .never;
    }

    /// Has the search read `handed`, unless it has come to it before.
    fn comeTo(r: *Rule, handed: Handed, from: usize, away: usize) Allocator.Error!void {
        const known = (try r.handed.getOrPutValue(r.arena, handed, .{})).value_ptr;
        if (known.search == r.searches) return;
        known.search = r.searches;
        try r.reading.append(r.arena, .{ .handed = handed, .from = from, .away = away });
    }

    /// Notes what grows the list the search came to at `last`, for it and
    /// for each on the way there.
    fn grownBy(r: *Rule, last: usize, grows: Growth) void {
        var found = grows;
        var at = last;
        while (true) : (found.away += 1) {
            const here = r.reading.items[at];
            r.handed.getPtr(here.handed).?.growth = .{ .by = found };
            if (at == 0) return;
            at = here.from;
        }
    }

    /// What `handed.function` does with the list it is handed.
    fn passingOf(r: *Rule, handed: Handed) Allocator.Error!Passing {
        if (r.handed.get(handed).?.passing) |known| return known;
        const tree = r.tree;
        var passing: Passing = .{};
        if (types.paramName(tree, handed.function, handed.index)) |name| {
            const owner = try r.arena.print("{s}{s}", .{ tree.tokenSlice(name), handed.rest });
            var on: std.ArrayList(Handed) = .empty;
            var nodes = r.t.within(tree.nodeData(handed.function).node_and_node[1], .no_defers);
            passing.grows = while (nodes.next()) |node| {
                var buffer: [1]Node.Index = undefined;
                const call = tree.fullCall(&buffer, node) orelse continue;
                if (try r.movesOwner(call, owner, .list)) break node;
                var hands: Hands = .{ .r = r, .call = call, .owner = owner };
                while (try hands.next()) |next| try on.append(r.arena, next);
            } else null;
            passing.on = on.items;
        }
        r.handed.getPtr(handed).?.passing = passing;
        return passing;
    }

    /// The file's own function that `function`, what a call calls, names, or
    /// the constant of that name does (`const add = T.add;`). It is asked
    /// again for each pointer before the call.
    fn calleeOf(r: *Rule, function: Node.Index) Allocator.Error!?Callee {
        const tree = r.tree;
        const known = try r.callees.getOrPut(r.arena, function);
        if (!known.found_existing) {
            known.value_ptr.* = null;
            const named = if (tree.nodeTag(function) == .identifier) r.t.constInit(function) orelse function else function;
            if (r.t.callee(named)) |found| known.value_ptr.* = .{ .function = found[0], .receivers = found[1] };
        }
        return known.value_ptr.*;
    }

    /// Reports a call in a part of `node` that can move what an earlier
    /// part points into (#540). What a call is called on and its arguments,
    /// the values of an initializer, and the target and then the value of an
    /// assignment are evaluated as they are written, so the earlier part is
    /// of the old memory by the time it is used.
    fn ordered(r: *Rule, node: Node.Index) Allocator.Error!void {
        var buffer: [2]Node.Index = undefined;
        const tree = r.tree;
        var parts = Parts.of(tree, node, &buffer) orelse return;
        // Nearly all are names and numbers, after which nothing is called.
        while (parts.values.len > 0 and isPlain(tree, parts.values[parts.values.len - 1])) parts.values.len -= 1;
        if (parts.values.len == 0) return;
        // The lists looked for so far: what comes after a later part comes
        // after an earlier one too.
        var owners: [8][]const u8 = undefined;
        var len: usize = 0;
        while (parts.next(tree)) |part| {
            const into = switch (try r.pointsOf(parts, part, "") orelse continue) {
                .into => |into| into,
                .local => continue,
            };
            if (in(into.owner, owners[0..len])) continue;
            const call, const move = try r.movedIn(part.after, into, node) orelse {
                if (len == owners.len) return;
                owners[len] = into.owner;
                len += 1;
                continue;
            };
            const is_new = !(try r.ordered_calls.getOrPut(r.arena, call)).found_existing;
            return if (is_new and !r.hasRoom(node, into, call, move)) r.addOrdered(call, into, move, part, parts.called(tree));
        }
    }

    /// The first call in `values`, parts of `node`, that can move what
    /// `into` holds with a path on to the rest of `node`.
    fn movedIn(r: *Rule, values: []const Node.Index, into: Into, node: Node.Index) Allocator.Error!?struct { Node.Index, Move } {
        var nodes = r.t.withinEach(values, .no_defers);
        var run: Run = .{ .from = nodes.at, .end = nodes.end };
        const known = try r.still.getOrPutValue(r.arena, into.owner, .{});
        while (true) {
            if (nodes.at >= known.value_ptr.from and nodes.at < known.value_ptr.end) nodes.at = known.value_ptr.end;
            const call = nodes.next() orelse break;
            const move = try r.movesOrMay(call, into) orelse continue;
            if (try r.reached(call, .{ .scope = node, .goal = .rest })) return .{ call, move };
            run = .{};
        }
        if (run.end > 0) known.value_ptr.* = run;
        return null;
    }

    /// `moves`, or a call that hands the list to a function the file does not
    /// declare, to change: `&out`, or `out`, a pointer to one. That is sign
    /// enough where the fix is to call it a line above.
    fn movesOrMay(r: *Rule, node: Node.Index, into: Into) Allocator.Error!?Move {
        if (try r.moves(node, into)) |move| return move;
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse return null;
        for (call.ast.params) |param| {
            if (restOf(tree, param, into.owner) == null or !try r.isChangeable(param)) continue;
            // `moves` has read one of the file's own. A method of that name
            // may be it, on a value the file does not show the type of.
            if (try r.calleeOf(call.ast.fn_expr) != null or try r.declaresFn(syntax.lastName(tree, call.ast.fn_expr) orelse "")) return null;
            return .{ .handed = param };
        }
        return null;
    }

    /// Whether `argument` lets what it is handed to grow the list: `&out`
    /// of a `var`, or `out`, a pointer to one, neither through a pointer to
    /// `const`, where the file shows it is an `ArrayList`.
    fn isChangeable(r: *Rule, argument: Node.Index) Allocator.Error!bool {
        const tree = r.tree;
        const list = syntax.stripped(tree, argument);
        if (!try r.declaredAs(list, &.{ "ArrayList", "array_list" })) return false;
        const by_address = tree.nodeTag(argument) == .address_of;
        if (!by_address and (argument != list or !r.isPointer(list))) return false;
        var root = list;
        while (tree.nodeTag(root) == .field_access) root = tree.nodeData(root).node_and_token[0];
        if (r.t.typeOf(root, 0)) |of| if (tree.fullPtrType(of)) |pointer| return pointer.const_token == null;
        if (root != list) return true;
        // Not that of a parameter or a `const`.
        const name = tree.tokenSlice(tree.nodeMainToken(root));
        const decl = r.t.localDecl(root, name) orelse tree.fullVarDecl(r.t.declaredVariable(root, name) orelse return false).?;
        return tree.tokenTag(decl.ast.mut_token) == .keyword_var;
    }

    fn isPointer(r: *Rule, place: Node.Index) bool {
        return r.tree.fullPtrType(r.t.typeOf(place, 0) orelse return false) != null;
    }

    /// Whether the file declares a function `name`, in any of its types.
    fn declaresFn(r: *Rule, name: []const u8) Allocator.Error!bool {
        if (r.fn_names == null) {
            const tree = r.tree;
            var names: std.StringHashMapUnmanaged(void) = .empty;
            for (0..tree.nodes.len) |i| {
                const node: Node.Index = @fromBackingInt(@intCast(i));
                if (tree.nodeTag(node) == .fn_decl) try names.put(r.arena, types.fnName(tree, node), {});
            }
            r.fn_names = names;
        }
        return r.fn_names.?.contains(name);
    }

    /// Where `part` of `parts` points, for what it is to them. `local` is a
    /// local that points into a list, or empty.
    fn pointsOf(r: *Rule, parts: Parts, part: Part, local: []const u8) Allocator.Error!?Points {
        switch (part.role) {
            .target => return r.placedIn(part.node, local),
            .argument, .value => return r.pointedAt(part.node, local),
            .receiver => {
                const points = try r.placedIn(part.node, local) orelse try r.pointedAt(part.node, local) orelse return null;
                return if (r.takesPlace(parts.called(r.tree), part.node)) points else null;
            },
        }
    }

    /// Where `value` points: into what a local set to it would
    /// (`pointsInto`), or what a slice of a slice (`x.items[at..][0..4]`),
    /// its `.ptr` or a `getOrPut`'s `.value_ptr` is taken from.
    fn pointedAt(r: *Rule, value: Node.Index, local: []const u8) Allocator.Error!?Points {
        const tree = r.tree;
        const n = unwrapped(tree, value);
        switch (tree.nodeTag(n)) {
            .identifier => return if (syntax.isName(tree, n, local)) .local else null,
            .address_of => return r.placedIn(tree.nodeData(n).node, local),
            .slice_open, .slice, .slice_sentinel => return r.pointedAt(tree.fullSlice(n).?.ast.sliced, local),
            .field_access => {
                if (itemsOf(tree, n)) |owner| return .{ .into = intoOf(tree, owner, .list) };
                const of, const field = tree.nodeData(n).node_and_token;
                return if (in(tree.tokenSlice(field), &.{ "ptr", "value_ptr", "key_ptr" })) r.pointedAt(of, local) else null;
            },
            else => return .{ .into = try r.madeBy(n) orelse return null },
        }
    }

    /// What holds `place`, which a statement stores to or takes the address
    /// of: the list of `x.items[i]`, of a field of it that the element
    /// holds, or of `x.items[a..b].*`, or what a pointer points into, for
    /// `s.itemAt(i).next` or `map.getPtr(k).?.*`. Not what an element points
    /// at, which stays where it is.
    fn placedIn(r: *Rule, place: Node.Index, local: []const u8) Allocator.Error!?Points {
        const tree = r.tree;
        switch (tree.nodeTag(place)) {
            .grouped_expression => return r.placedIn(tree.nodeData(place).node_and_token[0], local),
            .deref => return r.pointedAt(tree.nodeData(place).node, local),
            .array_access => {
                const of = tree.nodeData(place).node_and_node[0];
                if (try r.pointedAt(of, local)) |points| return points;
                const points = try r.placedIn(of, local) orelse return null;
                // `x.items[i].row[j]`: in the element when it is an array.
                const held = partType(r.t, of, 0) orelse return null;
                return if (tree.fullArrayType(r.t.aliased(held)) != null) points else null;
            },
            .field_access => {
                const of = tree.nodeData(place).node_and_token[0];
                // `x.items.len` is in the list's own.
                if (itemsOf(tree, of) != null) return null;
                const points = try r.pointedAt(of, local) orelse try r.placedIn(of, local) orelse return null;
                return if (pointsAway(r.t, partType(r.t, of, 0) orelse return points)) null else points;
            },
            else => return null,
        }
    }

    /// Whether the method `name`, called on the place `on`, is handed that
    /// place, and not a copy of it or what it points at: one of the file's
    /// own that takes a pointer, or a call that changes a list or a map.
    fn takesPlace(r: *Rule, name: []const u8, on: Node.Index) bool {
        const tree = r.tree;
        const changes = in(name, &list_moves) or in(name, &map_moves) or std.mem.endsWith(u8, name, "AssumeCapacity");
        const held = partType(r.t, on, 0) orelse return changes;
        if (pointsAway(r.t, held)) return false;
        const method = r.t.member(r.t.containerOf(held, 0) orelse return changes, .function, name) orelse return false;
        var buffer: [1]Node.Index = undefined;
        var params = tree.fullFnProto(&buffer, tree.nodeData(method).node_and_node[0]).?.iterate(tree);
        const self = params.next() orelse return false;
        return tree.fullPtrType(self.type_expr orelse return false) != null;
    }

    /// Whether the pointer `watch` is of is used once `call`, which can move
    /// what it points into, has run. The next turn of a `for` says too little
    /// when the function called hands the list on more than once before it
    /// grows: it is run on each item, and may grow the list only for those of
    /// another kind (#273, #540).
    fn usedAfter(r: *Rule, call: Node.Index, move: Move, watch: Watch) Allocator.Error!bool {
        if (try r.isHeldFor(call, watch.name)) return true;
        if (move.grows) |grows| if (watch.goal == .turn and grows.away > 1) return false;
        return r.reached(call, watch);
    }

    /// Whether a part evaluated before `call`, in the statement it is in, is
    /// `name`, a pointer, or a place it points at (#540): `p.next` of
    /// `p.next = try list.add();`.
    fn isHeldFor(r: *Rule, call: Node.Index, name: []const u8) Allocator.Error!bool {
        if (name.len == 0) return false;
        const tree = r.tree;
        var child = call;
        while (r.t.parents[@backingInt(child)].unwrap()) |parent| : (child = parent) {
            if (children.isNested(tree.nodeTag(parent))) return false;
            var buffer: [2]Node.Index = undefined;
            var parts = Parts.of(tree, parent, &buffer) orelse continue;
            while (parts.next(tree)) |part| {
                if (tree.firstToken(part.node) >= tree.firstToken(child)) break;
                if (try r.pointsOf(parts, part, name)) |points| if (points == .local) return r.reached(call, .{ .scope = parent, .goal = .rest });
            }
        }
        return false;
    }

    /// Whether the function makes room for what `call` adds before `node`,
    /// where the pointer is taken: `try list.ensureUnusedCapacity(gpa, 1);`
    /// in a block around it, for one the list is handed to (#540). Whoever
    /// wrote it knows what that adds. A call on the list itself would say it
    /// cannot fail, by an `AssumeCapacity` call or `catch unreachable`: with
    /// a `try`, the room is a first guess at the size.
    fn hasRoom(r: *Rule, node: Node.Index, into: Into, call: Node.Index, move: Move) bool {
        const tree = r.tree;
        if (move.grows == null and move.handed == null) {
            const parent = r.t.parents[@backingInt(call)].unwrap() orelse return false;
            if (tree.nodeTag(parent) != .@"catch" or tree.nodeTag(tree.nodeData(parent).node_and_node[1]) != .unreachable_literal) return false;
        }
        var above = paths.before(r.t, node, r.t.bodyAround(node) orelse return false);
        while (above.next()) |statement| {
            const made = if (tree.nodeTag(statement) == .@"catch") tree.nodeData(statement).node_and_node[0] else unwrapped(tree, statement);
            var buffer: [1]Node.Index = undefined;
            const function = (tree.fullCall(&buffer, made) orelse continue).ast.fn_expr;
            if (!std.mem.startsWith(u8, syntax.lastName(tree, function) orelse continue, "ensure")) continue;
            if (std.mem.eql(u8, tree.getNodeSource(calledOn(tree, function) orelse continue), into.owner)) return true;
        }
        return false;
    }

    /// The names of the file's functions whose every return points into
    /// one list field of their receiver (`returnedField`), each noted for
    /// its node as well.
    fn helperNames(r: *Rule) Allocator.Error!std.StringHashMapUnmanaged(void) {
        const tree = r.tree;
        var names: std.StringHashMapUnmanaged(void) = .empty;
        // Nor does one that never writes `items`, as most do not.
        if (!r.t.mentions(.root, "items")) return names;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            if (tree.nodeTag(node) != .fn_decl or !r.t.mentions(node, "items")) continue;
            const field = try r.returnedField(node);
            try r.returns_into.put(r.arena, node, field);
            if (field != null) try names.put(r.arena, types.fnName(tree, node), {});
        }
        return names;
    }

    /// The list field of its receiver that every return of `method`, a
    /// method of the file's own, points into, when the type declares it an
    /// `ArrayList`.
    fn returnedField(r: *Rule, method: Node.Index) Allocator.Error!?[]const u8 {
        const tree = r.tree;
        const self = receiver(tree, method) orelse return null;
        var values: std.ArrayList(Node.Index) = .empty;
        try returned(r.arena, r.t, method, &values);
        var field: ?[]const u8 = null;
        for (values.items) |value| {
            const of = listFieldOf(r.t, value, self) orelse return null;
            if (field) |seen| if (!std.mem.eql(u8, seen, of)) return null;
            field = of;
        }
        const name = field orelse return null;
        const container = r.t.enclosingContainer(method) orelse return null;
        return if (r.listField(container, name) != null) name else null;
    }

    /// Whether `call`, a call that moves, comes after a statement that
    /// stores another list or map in `into`'s owner, or in what holds it
    /// (`s.list = saved;`), on every path to it from the pointer: before it
    /// in a block around it, inside `scope`, and in `scope` itself among
    /// `after`, the statements after the pointer was taken. The call then
    /// grows what was stored, and the pointer's memory stays where it is
    /// (#95). A copy stored back that holds the pointer's memory, taken
    /// after it, is missed.
    fn replaced(r: *Rule, call: Node.Index, scope: Node.Index, after: []const Node.Index, into: Into) Allocator.Error!bool {
        const tree = r.tree;
        const parents = r.t.parents;
        const owner = into.owner;
        var child = call;
        while (parents[@backingInt(child)].unwrap()) |parent| : (child = parent) {
            var buffer: [2]Node.Index = undefined;
            const statements = if (parent == scope) after else tree.blockStatements(&buffer, parent) orelse continue;
            const at = std.mem.findScalar(Node.Index, statements, child) orelse return false;
            for (statements[0..at]) |before| if (replaces(tree, before, owner)) return true;
            if (parent == scope) return false;
        }
        return false;
    }

    /// Whether a path from `call`, a call that moves, reaches what `watch`
    /// is watched for before it leaves.
    fn reached(r: *Rule, call: Node.Index, watch: Watch) Allocator.Error!bool {
        const tree = r.tree;
        const parents = r.t.parents;
        var child = call;
        var up = parents[@backingInt(call)].unwrap();
        // Where a `break` or `continue` goes on from: the loop or block it
        // leaves, whose parent the climb takes next (#279).
        var jumped: ?Node.Index = null;
        climb: while (up) |parent| : ({
            child = jumped orelse parent;
            up = parents[@backingInt(child)].unwrap();
            jumped = null;
        }) {
            if (watch.at(tree, parent, child)) |found| return found;
            if (children.isNested(tree.nodeTag(parent))) return false;
            switch (tree.nodeTag(parent)) {
                // The call is in the `return`: the function leaves (#279).
                .fn_decl, .test_decl, .@"return" => return false,
                else => if (r.usedIn(parent, child, watch)) return true,
            }
            var buffer: [2]Node.Index = undefined;
            const statements = tree.blockStatements(&buffer, parent) orelse continue;
            const at = std.mem.findScalar(Node.Index, statements, child) orelse return false;
            switch (try r.following(statements[at + 1 ..], watch)) {
                .decided => |found| return found,
                // On after the loop or block it leaves.
                .jump => |target| {
                    jumped = target;
                    continue :climb;
                },
                .on => {},
            }
            if (watch.goal == .use and parent == watch.scope) return false;
        }
        return false;
    }

    /// Whether `parent` uses the pointer once `child`, the part of it with
    /// the moving call, has run: on the next turn of a loop around the call,
    /// declared after the pointer, or in a part evaluated after `child`
    /// (#540).
    fn usedIn(r: *Rule, parent: Node.Index, child: Node.Index, watch: Watch) bool {
        const tree = r.tree;
        if (isLoop(tree, parent) and isBody(tree, parent, child)) return watch.goal == .use and uses(r.t, parent, watch.name);
        return usesBetween(r.t, tree.lastToken(child) + 1, lastAfter(tree, parent, child) orelse return false, watch.name);
    }

    /// What the statements after a moving call, in its block, say of
    /// `watch`: found or ruled out, a `break` or `continue` to a loop or
    /// block inside the pointer's scope that the path goes on after, or
    /// nothing, the path going on after the block.
    fn following(r: *Rule, statements: []const Node.Index, watch: Watch) Allocator.Error!Following {
        const tree = r.tree;
        for (statements) |next| {
            if (syntax.assigns(tree, next, watch.name)) return .{ .decided = false };
            if (uses(r.t, next, watch.name)) return .{ .decided = true };
            switch (tree.nodeTag(next)) {
                .@"return" => return .{ .decided = false },
                .@"break", .@"continue" => return r.afterJump(next, watch),
                else => {},
            }
        }
        return .on;
    }

    /// What `jump`, a `break` or `continue` after a moving call, says of
    /// `watch`: the next turn of the `for` watched, or of a loop around
    /// the call that uses the pointer, a path leaving the pointer's
    /// scope, or the loop or block the path goes on after.
    fn afterJump(r: *Rule, jump: Node.Index, watch: Watch) Allocator.Error!Following {
        const tree = r.tree;
        const parents = r.t.parents;
        const target = jumpTarget(tree, parents, jump) orelse return .{ .decided = false };
        const again = tree.nodeTag(jump) == .@"continue";
        // Of the `for` watched: its next turn, which captures anew.
        if (target == watch.scope) return .{ .decided = again and watch.goal == .turn };
        if (!inside(parents, target, watch.scope)) return .{ .decided = false };
        if (again and watch.goal == .use and uses(r.t, target, watch.name)) return .{ .decided = true };
        return .{ .jump = target };
    }

    /// Methods of `container` that hand out a slice of a list field's
    /// items, and say in their doc comment that it stays valid (until
    /// `deinit`, for the value's life), while another method of the type
    /// grows that list (#189). Each is right alone; the pair is the bug.
    fn promised(r: *Rule, container: Node.Index, members: []const Node.Index) Allocator.Error!void {
        const tree = r.tree;
        var growers_found = false;
        for (members) |member| {
            if (tree.nodeTag(member) != .fn_decl) continue;
            const doc = try docComment(r.arena, tree, member) orelse continue;
            if (!promisesToKeep(doc)) continue;
            var values: std.ArrayList(Node.Index) = .empty;
            try returned(r.arena, r.t, member, &values);
            for (values.items) |value| {
                const field = r.handsOut(container, member, value, 1) orelse continue;
                const declared = r.listField(container, tree.tokenSlice(field)) orelse continue;
                if (!growers_found) try r.findGrowers(container, members);
                growers_found = true;
                const grows = r.growers.get(declared) orelse continue;
                if (honest(doc, types.fnName(tree, grows.method))) continue;
                if (!try r.isOpen(container, member, grows.method)) continue;
                try r.addPromise(member, value, field, grows);
                break;
            }
        }
    }

    /// The list field whose items `value`, returned from `method`, is a
    /// slice of or points into: `self.names.items`, `self.bytes.items[a..]`,
    /// `&self.nodes.items[i]`, or, `depth` times, a call to another method
    /// of the type that returns one (`self.spanOf(span)`).
    fn handsOut(r: *Rule, container: Node.Index, method: Node.Index, value: Node.Index, depth: u8) ?Ast.TokenIndex {
        const tree = r.tree;
        const self = receiver(tree, method) orelse return null;
        var n = value;
        while (tree.fullSlice(n)) |slice| n = slice.ast.sliced;
        if (tree.nodeTag(n) == .address_of and tree.nodeTag(tree.nodeData(n).node) == .array_access) {
            n = tree.nodeData(tree.nodeData(n).node).node_and_node[0];
        }
        if (itemsOf(tree, n)) |owner| return fieldOf(tree, owner, self);
        if (depth == 0) return null;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, value) orelse return null;
        if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
        const on, const name = tree.nodeData(call.ast.fn_expr).node_and_token;
        if (!syntax.isName(tree, on, self)) return null;
        const helper = r.t.member(container, .function, tree.tokenSlice(name)) orelse return null;
        var values: std.ArrayList(Node.Index) = .empty;
        returned(r.arena, r.t, helper, &values) catch return null;
        for (values.items) |inner| if (r.handsOut(container, helper, inner, depth - 1)) |field| return field;
        return null;
    }

    /// The field `name` of the type, when it declares it an `ArrayList`.
    fn listField(r: *Rule, container: Node.Index, name: []const u8) ?Node.Index {
        const tree = r.tree;
        const field = r.t.member(container, .field, name) orelse return null;
        const text = tree.getNodeSource(tree.fullContainerField(field).?.ast.type_expr.unwrap() orelse return null);
        const head = text[0 .. std.mem.findScalar(u8, text, '(') orelse text.len];
        const is_list = std.mem.find(u8, head, "ArrayList") != null or std.mem.find(u8, head, "array_list") != null;
        return if (is_list) field else null;
    }

    /// Notes in `growers`, for each field of the type, the first method
    /// among `members` that calls a growing method on its receiver's
    /// field: `self.bytes.appendSlice(...)`.
    fn findGrowers(r: *Rule, container: Node.Index, members: []const Node.Index) Allocator.Error!void {
        const tree = r.tree;
        for (members) |member| {
            if (tree.nodeTag(member) != .fn_decl) continue;
            const self = receiver(tree, member) orelse continue;
            var nodes = r.t.within(tree.nodeData(member).node_and_node[1], .no_defers);
            while (nodes.next()) |node| {
                var buffer: [1]Node.Index = undefined;
                const call = tree.fullCall(&buffer, node) orelse continue;
                if (tree.nodeTag(call.ast.fn_expr) != .field_access) continue;
                const owner, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
                if (!in(tree.tokenSlice(method), &list_moves)) continue;
                const of = fieldOf(tree, owner, self) orelse continue;
                const field = r.t.member(container, .field, tree.tokenSlice(of)) orelse continue;
                const entry = try r.growers.getOrPut(r.arena, field);
                if (!entry.found_existing) entry.value_ptr.* = .{ .method = member, .call = node };
            }
        }
    }

    /// Whether whoever holds what `getter` returns can grow the list with
    /// `grower`: it is `pub`, or a function outside `container` calls both.
    /// A method only the type itself calls grows the list when the type
    /// decides (a phase it runs once, as a checker records what it found,
    /// or a table filled before it is handed on), and the doc's promise may
    /// rest on that phase being over, which the syntax does not show.
    fn isOpen(r: *Rule, container: Node.Index, getter: Node.Index, grower_fn: Node.Index) Allocator.Error!bool {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        if (tree.fullFnProto(&buffer, tree.nodeData(grower_fn).node_and_node[0]).?.visib_token != null) return true;
        const entry = try r.callers.getOrPut(r.arena, grower_fn);
        if (!entry.found_existing) {
            entry.value_ptr.* = .empty;
            for (try r.callsOf(types.fnName(tree, grower_fn))) |call| {
                if (!r.isOn(call, container) or inside(r.t.parents, call.node, container)) continue;
                try entry.value_ptr.put(r.arena, r.t.bodyAround(call.node) orelse continue, {});
            }
        }
        if (entry.value_ptr.count() == 0) return false;
        for (try r.callsOf(types.fnName(tree, getter))) |call| {
            const body = r.t.bodyAround(call.node) orelse continue;
            if (entry.value_ptr.contains(body) and r.isOn(call, container) and runsIn(r.t, call.node, body)) return true;
        }
        return false;
    }

    /// The file's calls of a method named `name`, `x.name(...)`.
    fn callsOf(r: *Rule, name: []const u8) Allocator.Error![]const MethodCall {
        const tree = r.tree;
        if (r.method_calls == null) {
            var calls: std.ArrayList(MethodCall) = .empty;
            for (0..tree.nodes.len) |i| {
                const node: Node.Index = @fromBackingInt(@intCast(i));
                var buffer: [1]Node.Index = undefined;
                const call = tree.fullCall(&buffer, node) orelse continue;
                if (tree.nodeTag(call.ast.fn_expr) != .field_access) continue;
                const on, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
                try calls.append(r.arena, .{ .name = tree.tokenSlice(method), .on = on, .node = node });
            }
            std.mem.sortUnstable(MethodCall, calls.items, {}, MethodCall.before);
            r.method_calls = calls.items;
        }
        const from, const end = std.sort.equalRange(MethodCall, r.method_calls.?, name, MethodCall.order);
        return r.method_calls.?[from..end];
    }

    /// Whether `call` is on a value the file does not show the type of, or
    /// shows is `container`.
    fn isOn(r: *Rule, call: MethodCall, container: Node.Index) bool {
        const t = r.t;
        const of = t.typeOf(call.on, 0) orelse return true;
        const named = t.containerOf(types.pointee(r.tree, of) orelse of, 0) orelse return true;
        return named == container;
    }

    fn addPromise(r: *Rule, method: Node.Index, value: Node.Index, field: Ast.TokenIndex, grows: Grower) Allocator.Error!void {
        const tree = r.tree;
        const grower_name = types.fnName(tree, grows.method);
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, grows.call).?;
        try r.findings.append(r.arena, .{
            .offset = tree.tokenStart(tree.firstToken(value)),
            .hint = try r.arena.print("keep what it returns where growing the list cannot move it (an arena, or each one allocated on its own), or say in its doc that it is valid until the next `{s}`", .{grower_name}),
            .detail = .{ .grow = .{
                .call = tree.getNodeSource(call.ast.fn_expr),
                .moved = try r.arena.print("`{s}.{s}.items`", .{ receiver(tree, method).?, tree.tokenSlice(field) }),
                .pointer = types.fnName(tree, method),
                .grower = grower_name,
            } },
        });
    }

    /// Reports `call` for `part`, evaluated before it, of what `called`
    /// names.
    fn addOrdered(r: *Rule, call: Node.Index, into: Into, move: Move, part: Part, called: []const u8) Allocator.Error!void {
        try r.add(call, into, "", move);
        const finding = &r.findings.items[r.findings.items.len - 1];
        finding.hint = if (into.kind == .reader) hint_reader else if (r.t.mentions(part.node, "len")) hint_ordered_len else hint_ordered;
        finding.detail.grow.early = .{ .text = r.tree.getNodeSource(part.node), .role = part.role, .called = called };
    }

    fn add(r: *Rule, call: Node.Index, into: Into, pointer: []const u8, move: Move) Allocator.Error!void {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const full = tree.fullCall(&buffer, call).?;
        const owner = into.owner;
        try r.findings.append(r.arena, .{
            .offset = tree.tokenStart(tree.firstToken(call)),
            .hint = if (pointer.len == 0) hint_loop else switch (into.kind) {
                .list => hint_list,
                .map => hint_map,
                .reader => hint_reader,
            },
            .detail = .{ .grow = .{
                .call = tree.getNodeSource(full.ast.fn_expr),
                .moved = switch (into.kind) {
                    .list => try r.arena.print("`{s}.items`", .{owner}),
                    .map => try r.arena.print("`{s}`'s entries", .{owner}),
                    .reader => try r.arena.print("`{s}`'s buffer", .{owner}),
                },
                .pointer = pointer,
                .rebased = into.kind == .reader,
                .through = if (move.grows) |grows| tree.getNodeSource(tree.fullCall(&buffer, grows.call).?.ast.fn_expr) else "",
                .function = if (move.grows) |grows| if (grows.away > 0) types.fnName(tree, grows.function) else "" else "",
                .handed = if (move.handed) |argument| tree.getNodeSource(argument) else "",
            } },
        });
    }
};

/// A list's calls that make a pointer into it.
const adds = [_][]const u8{
    "addOne",                       "addManyAsSlice",          "addManyAsArray",
    "addManyAt",                    "addOneAssumeCapacity",    "addManyAsSliceAssumeCapacity",
    "addManyAsArrayAssumeCapacity", "addManyAtAssumeCapacity",
};

/// A hash map's calls that make a pointer into it.
const lookups = [_][]const u8{
    "getPtr",        "getPtrAdapted",    "getPtrContext",          "getOrPut",        "getOrPutAdapted",
    "getOrPutValue", "getOrPutContext",  "getEntry",               "getEntryAdapted", "getEntryContext",
    "getKeyPtr",     "getKeyPtrAdapted", "getOrPutAssumeCapacity",
};

/// A list's calls that can reallocate its items.
const list_moves = [_][]const u8{
    "append",                     "appendSlice",          "appendNTimes", "appendUnalignedSlice",
    "insert",                     "insertSlice",          "addOne",       "addManyAsSlice",
    "addManyAsArray",             "addManyAt",            "resize",       "ensureTotalCapacity",
    "ensureTotalCapacityPrecise", "ensureUnusedCapacity", "replaceRange", "print",
};

/// A hash map's calls that can rehash or reallocate its entries.
const map_moves = [_][]const u8{
    "put",                 "putNoClobber",         "putContext",                 "putNoClobberContext",
    "getOrPut",            "getOrPutAdapted",      "getOrPutContext",            "getOrPutContextAdapted",
    "getOrPutValue",       "getOrPutValueContext", "fetchPut",                   "fetchPutContext",
    "ensureTotalCapacity", "ensureUnusedCapacity", "ensureTotalCapacityContext", "ensureUnusedCapacityContext",
};

/// `n` without the `try`, parentheses, `.?` or `orelse` around it:
/// `map.getPtr(k) orelse return`.
fn unwrapped(tree: *const Ast, n: Node.Index) Node.Index {
    var at = n;
    while (true) switch (tree.nodeTag(at)) {
        .@"try" => at = tree.nodeData(at).node,
        .grouped_expression, .unwrap_optional => at = tree.nodeData(at).node_and_token[0],
        .@"orelse" => at = tree.nodeData(at).node_and_node[0],
        else => return at,
    };
}

/// A reader's calls that return a slice of its buffer.
const reader_views = [_][]const u8{
    "buffered",               "peek",                   "peekGreedy",             "take",
    "peekArray",              "takeArray",              "peekSentinel",           "takeSentinel",
    "peekDelimiterInclusive", "takeDelimiterInclusive", "peekDelimiterExclusive", "takeDelimiterExclusive",
    "takeDelimiter",          "peekStructPointer",      "takeStructPointer",
};

/// Whether `method`, called on a reader, can read more into its buffer,
/// and so rebase it. `buffered` and `toss` only look or move the reader on.
fn readerReads(method: []const u8) bool {
    const reads = [_][]const u8{ "fill", "rebase", "peek", "take", "discard", "read", "stream", "append", "alloc" };
    for (reads) |prefix| if (std.mem.startsWith(u8, method, prefix)) return true;
    return false;
}

/// Whether `init` makes a reader with `fixed`, `.fixed(bytes)` or
/// `std.Io.Reader.fixed(bytes)`, which reads `bytes` in place.
fn isFixed(tree: *const Ast, init: Node.Index) bool {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, init) orelse return false;
    const last = tree.lastToken(call.ast.fn_expr);
    return tree.tokenTag(last) == .identifier and std.mem.eql(u8, tree.tokenSlice(last), "fixed");
}

/// `x` of `x.interface`, `x` a name or a field of one.
fn interfaceOf(tree: *const Ast, node: Node.Index) ?Node.Index {
    if (tree.nodeTag(node) != .field_access) return null;
    const holder, const field = tree.nodeData(node).node_and_token;
    if (!std.mem.eql(u8, tree.tokenSlice(field), "interface") or !syntax.isPlace(tree, holder)) return null;
    return holder;
}

/// The doc comment above `fn_decl`, its `///` lines joined and lowercased,
/// or null for none.
pub fn docComment(arena: Allocator, tree: *const Ast, fn_decl: Node.Index) Allocator.Error!?[]const u8 {
    var buffer: [1]Node.Index = undefined;
    const first = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?.firstToken();
    var top = first;
    while (top > 0 and tree.tokenTag(top - 1) == .doc_comment) top -= 1;
    if (top == first) return null;
    var text: std.ArrayList(u8) = .empty;
    for (top..first) |token| {
        for (tree.tokenSlice(@intCast(token))[3..]) |c| try text.append(arena, std.ascii.toLower(c));
        try text.append(arena, ' ');
    }
    return text.items;
}

/// Whether a doc comment, lowercased, says what the function returns
/// stays valid: until `deinit` (or the value is freed), for the value's
/// life, or that it never moves.
pub fn promisesToKeep(doc: []const u8) bool {
    if (std.mem.find(u8, doc, "until")) |at| {
        for ([_][]const u8{ "deinit", "freed", "destroy" }) |end| if (std.mem.find(u8, doc[at..], end) != null) return true;
    }
    for ([_][]const u8{ "lifetime", "for the life", "as long as", "never move" }) |phrase| {
        if (std.mem.find(u8, doc, phrase) != null) return true;
    }
    return false;
}

/// Whether a doc comment, lowercased, also says what ends the slice short
/// of that: the next call, a change to the value, or `grower` by name.
fn honest(doc: []const u8, grower: []const u8) bool {
    const ends = [_][]const u8{ "next", "modif", "mutat", "chang", "resiz", "grow", "append", "insert", "invalidat" };
    for (ends) |end| if (std.mem.find(u8, doc, end) != null) return true;
    var lower: [64]u8 = undefined;
    if (grower.len > lower.len) return false;
    return std.mem.find(u8, doc, std.ascii.lowerString(&lower, grower)) != null;
}

/// The values `fn_decl` can return: each `return`'s operand, through a
/// `try`, parentheses and the branches of an `if` or `switch`.
fn returned(arena: Allocator, t: types.Types, fn_decl: Node.Index, out: *std.ArrayList(Node.Index)) Allocator.Error!void {
    const tree = t.tree;
    var nodes = t.within(tree.nodeData(fn_decl).node_and_node[1], .no_defers);
    while (nodes.next()) |node| {
        if (tree.nodeTag(node) != .@"return") continue;
        try branches(arena, tree, tree.nodeData(node).opt_node.unwrap() orelse continue, out);
    }
}

fn branches(arena: Allocator, tree: *const Ast, node: Node.Index, out: *std.ArrayList(Node.Index)) Allocator.Error!void {
    switch (tree.nodeTag(node)) {
        .grouped_expression => return branches(arena, tree, tree.nodeData(node).node_and_token[0], out),
        .@"try" => return branches(arena, tree, tree.nodeData(node).node, out),
        .if_simple, .@"if" => {
            const full = tree.fullIf(node).?;
            try branches(arena, tree, full.ast.then_expr, out);
            if (full.ast.else_expr.unwrap()) |other| try branches(arena, tree, other, out);
        },
        .@"switch", .switch_comma => for (tree.fullSwitch(node).?.ast.cases) |case| {
            try branches(arena, tree, tree.fullSwitchCase(case).?.ast.target_expr, out);
        },
        else => try out.append(arena, node),
    }
}

/// The name of `fn_decl`'s first parameter, its receiver as a method.
fn receiver(tree: *const Ast, fn_decl: Node.Index) ?[]const u8 {
    var buffer: [1]Node.Index = undefined;
    var params = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?.iterate(tree);
    const first = params.next() orelse return null;
    return tree.tokenSlice(first.name_token orelse return null);
}

/// `F` of `self.F`, with `self` the name given.
fn fieldOf(tree: *const Ast, node: Node.Index, self: []const u8) ?Ast.TokenIndex {
    if (tree.nodeTag(node) != .field_access) return null;
    const on, const field = tree.nodeData(node).node_and_token;
    return if (syntax.isName(tree, on, self)) field else null;
}

/// Whether `node`, in `body`, runs where it is written: not in a `defer`,
/// nor in a type declared there.
fn runsIn(t: types.Types, node: Node.Index, body: Node.Index) bool {
    var up: ?Node.Index = node;
    while (up) |n| : (up = t.parents[@backingInt(n)].unwrap()) {
        if (n == body) return true;
        const tag = t.tree.nodeTag(n);
        if (children.isNested(tag) or tag == .@"defer" or tag == .@"errdefer") return false;
    }
    return false;
}

fn in(name: []const u8, set: []const []const u8) bool {
    for (set) |s| if (std.mem.eql(u8, name, s)) return true;
    return false;
}

/// `x` of `x.items`, `x` a name or a field of one.
fn itemsOf(tree: *const Ast, node: Node.Index) ?Node.Index {
    if (tree.nodeTag(node) != .field_access) return null;
    const owner, const field = tree.nodeData(node).node_and_token;
    if (!std.mem.eql(u8, tree.tokenSlice(field), "items") or !syntax.isPlace(tree, owner)) return null;
    return owner;
}

/// Whether `child` is the body of `loop`, or its continue expression,
/// both of which run again on the next turn.
pub fn isBody(tree: *const Ast, loop: Node.Index, child: Node.Index) bool {
    if (tree.fullWhile(loop)) |full| return child == full.ast.then_expr or child == full.ast.cont_expr.unwrap();
    return child == tree.fullFor(loop).?.ast.then_expr;
}

fn isLoop(tree: *const Ast, node: Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .while_simple, .while_cont, .@"while", .for_simple, .@"for" => true,
        else => false,
    };
}

/// The last token of what `parent` evaluates after `child`, a part of it,
/// in the order it is written. Null for none: another branch than `child`,
/// or one taken when `child` failed, and so moved nothing.
fn lastAfter(tree: *const Ast, parent: Node.Index, child: Node.Index) ?Ast.TokenIndex {
    switch (tree.nodeTag(parent)) {
        .@"catch", .block, .block_semicolon, .block_two, .block_two_semicolon => return null,
        .if_simple, .@"if" => {
            const full = tree.fullIf(parent).?;
            if (child != full.ast.cond_expr) return null;
            return tree.lastToken(if (full.error_token == null) parent else full.ast.then_expr);
        },
        .@"switch", .switch_comma => if (child != tree.fullSwitch(parent).?.ast.condition) return null,
        else => {},
    }
    return tree.lastToken(parent);
}

/// Whether `node` reads `name`: as a name, not a field's, and not for a
/// copy read out of it (`.len`, `.found_existing`, `.index`).
fn uses(t: types.Types, node: Node.Index, name: []const u8) bool {
    return usesBetween(t, t.tree.firstToken(node), t.tree.lastToken(node), name);
}

/// Whether what is written from the token `first` to `last` does.
fn usesBetween(t: types.Types, first: Ast.TokenIndex, last: Ast.TokenIndex, name: []const u8) bool {
    if (name.len == 0) return false;
    const tree = t.tree;
    // Up to here it is what a statement before has set it to (#540).
    var set_until: Ast.TokenIndex = 0;
    for (t.mentionsBetween(first, last, name)) |word| {
        const token = word.token;
        if (token < set_until) continue;
        if (token > 0 and tree.tokenTag(token - 1) == .period) continue;
        if (token > 0 and tree.tokenTag(token + 1) == .equal) {
            switch (tree.tokenTag(token - 1)) {
                .l_brace, .r_brace, .semicolon => set_until = blockEnd(tree, token),
                else => {},
            }
            continue;
        }
        if (token + 2 <= last and tree.tokenTag(token + 1) == .period) {
            const field = tree.tokenSlice(token + 2);
            if (in(field, &.{ "len", "found_existing", "index" })) continue;
        }
        return true;
    }
    return false;
}

/// The `}` that ends the block a statement at `token` is in.
fn blockEnd(tree: *const Ast, token: Ast.TokenIndex) Ast.TokenIndex {
    var depth: usize = 0;
    for (token..tree.tokens.len) |at| switch (tree.tokenTag(@intCast(at))) {
        .l_brace => depth += 1,
        .r_brace => if (depth == 0) return @intCast(at) else {
            depth -= 1;
        },
        else => {},
    };
    return @intCast(tree.tokens.len);
}

/// Whether `node` stores other memory in the `items` of `self`, or in their
/// `ptr`: not a slice of what they are, `self.items = self.items[0..n]`.
fn givesItems(tree: *const Ast, node: Node.Index, self: []const u8) bool {
    var stores = syntax.stores(tree, node);
    while (stores.next()) |store| {
        const place = if (syntax.lastNameIs(tree, store.place, "ptr")) calledOn(tree, store.place) orelse continue else store.place;
        if (!syntax.isName(tree, itemsOf(tree, place) orelse continue, self)) continue;
        const slice = tree.fullSlice(store.value orelse return true) orelse return true;
        if (!syntax.sameTokens(tree, slice.ast.sliced, place)) return true;
    }
    return false;
}

/// Whether `node` stores a new value in `place`, as written, or in what
/// holds it: `s.list = saved`, `s.* = .{}` or `s = other` for `s.list`.
fn replaces(tree: *const Ast, node: Node.Index, place: []const u8) bool {
    var stores = syntax.stores(tree, node);
    while (stores.next()) |store| {
        const target = if (tree.nodeTag(store.place) == .deref) tree.nodeData(store.place).node else store.place;
        const text = tree.getNodeSource(target);
        if (!std.mem.startsWith(u8, place, text)) continue;
        if (place.len == text.len or place[text.len] == '.') return true;
    }
    return false;
}

/// The loop a `break` or `continue` leaves or turns again, or the block a
/// labeled `break` leaves. Null for a labeled `continue` of a `switch`.
pub fn jumpTarget(tree: *const Ast, parents: []const Node.OptionalIndex, node: Node.Index) ?Node.Index {
    const label = if (tree.nodeData(node).opt_token_and_opt_node[0].unwrap()) |token| tree.tokenSlice(token) else null;
    var up = parents[@backingInt(node)].unwrap();
    while (up) |parent| : (up = parents[@backingInt(parent)].unwrap()) {
        if (children.isNested(tree.nodeTag(parent))) return null;
        const loop_label: ?Ast.TokenIndex = if (tree.fullWhile(parent)) |full|
            full.label_token
        else if (tree.fullFor(parent)) |full|
            full.label_token
        else {
            const wanted = label orelse continue;
            var buffer: [2]Node.Index = undefined;
            if (tree.blockStatements(&buffer, parent) == null) continue;
            const lbrace = tree.nodeMainToken(parent);
            if (lbrace >= 2 and tree.tokenTag(lbrace - 1) == .colon and std.mem.eql(u8, tree.tokenSlice(lbrace - 2), wanted)) return parent;
            continue;
        };
        const wanted = label orelse return parent;
        if (loop_label) |token| if (std.mem.eql(u8, tree.tokenSlice(token), wanted)) return parent;
    }
    return null;
}

/// Whether `node` is `scope` or inside it.
pub fn inside(parents: []const Node.OptionalIndex, node: Node.Index, scope: Node.Index) bool {
    var at: ?Node.Index = node;
    while (at) |n| : (at = parents[@backingInt(n)].unwrap()) {
        if (n == scope) return true;
    }
    return false;
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col call moved pointer`, in source order. For one in a statement
/// (#540), what the part before the call is to it, and that part, in place
/// of the pointer.
fn expectGrow(source: [:0]const u8, expected: []const u8) !void {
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
        const g = finding.detail.grow;
        try out.writer.print("{d}:{d} {s} {s} ", .{ loc.line + 1, loc.column + 1, g.call, g.moved });
        if (g.early) |early| {
            try out.writer.print("{s} {s}\n", .{ @tagName(early.role), early.text });
        } else try out.writer.print("{s}\n", .{if (g.pointer.len == 0) "(for)" else g.pointer});
    }
    try expect.findings(@src(), expected, out.written());
}

test "a pointer into a list's items kept across a call that can move them (#55)" {
    try expectGrow(
        \\fn first(gpa: Allocator, list: *List) !void { const p = &list.items[0]; try list.append(gpa, 1); p.* = 7; }
        \\fn slice(gpa: Allocator, self: *Self) !u8 { const s = self.list.items[1..]; try self.list.appendSlice(gpa, "ab"); return s[0]; }
        \\fn added(gpa: Allocator) !void { var list: std.ArrayList(u8) = .empty; const slot = try list.addOne(gpa); try list.ensureUnusedCapacity(gpa, 8); slot.* = 1; }
        \\fn looped(gpa: Allocator, list: *List) !void { const p = &list.items[0]; while (more()) { use(p.*); try list.append(gpa, 1); } }
        \\fn walked(gpa: Allocator, list: *List) !void { for (list.items) |x| { if (x == 0) try list.append(gpa, 1); } }
        \\fn pointed(gpa: Allocator, list: *List) !void { for (list.items[1..]) |*x| { try list.append(gpa, 1); x.* = 0; break; } }
        \\fn broke(gpa: Allocator, list: *List) !void { const p = &list.items[0]; blk: { try list.append(gpa, 1); break :blk; } p.* = 1; }
    ,
        \\1:77 list.append `list.items` p
        \\2:81 self.list.appendSlice `self.list.items` s
        \\3:111 list.ensureUnusedCapacity `list.items` slot
        \\4:105 list.append `list.items` p
        \\5:87 list.append `list.items` (for)
        \\6:82 list.append `list.items` x
        \\7:84 list.append `list.items` p
        \\
    );
}

test "a pointer into a hash map kept across a call that can rehash it (#55)" {
    try expectGrow(
        \\fn put(gpa: Allocator) !void { var map: std.AutoHashMapUnmanaged(u32, u32) = .empty; const gop = try map.getOrPut(gpa, 1); try map.put(gpa, 2, 2); gop.value_ptr.* = 1; }
        \\fn held(self: *Self) !void { const v = self.map.getPtr(1).?; try self.map.put(2, 2); v.* += 1; }
        \\fn made(gpa: Allocator) !void { var map = std.StringHashMap(u32).init(gpa); const e = map.getEntry("a").?; try map.ensureUnusedCapacity(4); e.value_ptr.* = 1; }
        \\fn caught(self: *Self) !void { if (self.map.getPtr(1)) |v| { try self.map.put(2, 2); v.* += 1; } }
        \\fn looked(map: *std.AutoHashMap(u32, u32), k: u32) !void { const v = map.getPtr(k) orelse return; const next = try map.getOrPut(k + 1); if (!next.found_existing) return; v.* += 1; }
        \\fn inserted(map: *std.AutoHashMap(u32, u32), k: u32) !void { const gop = try map.getOrPut(k); if (!gop.found_existing) gop.value_ptr.* = 0; const next = try map.getOrPut(k + 1); if (!next.found_existing) return; gop.value_ptr.* += 1; }
        \\const Self = struct { map: std.AutoHashMap(u32, u32) };
    ,
        \\1:128 map.put `map`'s entries gop
        \\2:66 self.map.put `self.map`'s entries v
        \\3:112 map.ensureUnusedCapacity `map`'s entries e
        \\4:66 self.map.put `self.map`'s entries v
        \\5:116 map.getOrPut `map`'s entries v
        \\6:158 map.getOrPut `map`'s entries gop
        \\
    );
}

test "not reported: AssumeCapacity, another branch, a continue, taken again, a copy, a type not shown" {
    try expectGrow(
        \\fn assumed(list: *List) void { const p = &list.items[0]; list.appendAssumeCapacity(1); p.* = 7; }
        \\fn branch(gpa: Allocator, list: *List, c: bool) !void { const p = &list.items[0]; if (c) { try list.append(gpa, 1); } else { p.* = 7; } }
        \\fn stack(gpa: Allocator, frames: *List) !void { while (frames.items.len != 0) { const frame = &frames.items[frames.items.len - 1]; if (frame.next < 4) { frame.next += 1; try frames.append(gpa, .{}); continue; } _ = frames.pop(); } }
        \\fn again(gpa: Allocator, list: *List) !void { var p = &list.items[0]; try list.append(gpa, 1); p = &list.items[0]; p.* = 7; }
        \\fn length(gpa: Allocator, list: *List) !usize { const s = list.items; try list.append(gpa, 1); return s.len; }
        \\fn found(gpa: Allocator, map: *std.AutoHashMap(u32, u32)) !bool { const gop = try map.getOrPut(1); try map.put(2, 2); return gop.found_existing; }
        \\fn segmented(gpa: Allocator, seg: *Segmented) !void { const p = try seg.addOne(gpa); try seg.append(gpa, 1); p.* = 7; }
        \\fn other(gpa: Allocator, a: *List, b: *List) !void { const p = &a.items[0]; try b.append(gpa, 1); p.* = 7; }
        \\fn after(gpa: Allocator, list: *List) !void { const p = &list.items[0]; p.* = 7; try list.append(gpa, 1); }
        \\fn exits(gpa: Allocator, list: *List) !void { for (list.items) |x| { if (x == 0) { try list.append(gpa, 1); break; } } }
        \\fn returns(gpa: Allocator, list: *List) !void { for (list.items) |x| { if (x == 0) { try list.append(gpa, 1); return; } } }
        \\fn index(gpa: Allocator, list: *List) !void { var i: usize = 0; while (i < list.items.len) : (i += 1) { if (list.items[i] == 0) try list.append(gpa, 1); } }
        \\fn notlist(gpa: Allocator, pool: *Pool) !void { const p = pool.getPtr(1); try pool.put(2); p.* = 1; }
        \\fn unique(map: *std.AutoHashMap(u32, u32), k: u32) !u32 { const gop = try map.getOrPut(k); if (!gop.found_existing) { gop.value_ptr.* = 0; return k; } while (true) { gop.value_ptr.* += 1; const next = try map.getOrPut(k + gop.value_ptr.*); if (!next.found_existing) { next.value_ptr.* = 0; return k + gop.value_ptr.*; } } }
    , "");
}

test "a slice of a reader's buffer kept across a call that can rebase it (#188)" {
    try expectGrow(
        \\fn kept(in: *std.Io.Reader) !u8 { const head = in.buffered(); try in.fill(4); return head[0]; }
        \\fn peeked(in: *Io.Reader) !u8 { const a = try in.peek(2); const b = try in.takeByte(); return a[0] + b; }
        \\fn taken(fr: *std.Io.File.Reader) ![]const u8 { const in = &fr.interface; const name = try in.take(4); _ = try in.discardShort(2); return name; }
        \\fn sliced(in: *std.Io.Reader) !u8 { const a = (try in.peekGreedy(1))[0..1]; try in.fillMore(); return a[0]; }
        \\fn made(file: File, io: Io, buf: []u8) !u8 { var fr = file.reader(io, buf); const line = (try fr.interface.takeDelimiter('\n')) orelse return 0; _ = try fr.interface.readSliceShort(buf); return line[0]; }
        \\fn chunks(buf: []u8) !void { var source: std.testing.Reader = .init(buf, &.{}); const in = &source.interface; const head = in.buffered(); try in.fill(8); try expect(head); }
    ,
        \\1:67 in.fill `in`'s buffer head
        \\2:73 in.takeByte `in`'s buffer a
        \\3:112 in.discardShort `in`'s buffer name
        \\4:81 in.fillMore `in`'s buffer a
        \\5:154 fr.interface.readSliceShort `fr.interface`'s buffer line
        \\6:143 in.fill `in`'s buffer head
        \\
    );
}

test "not reported: a fixed reader, toss, taken again, a length, another reader, a writer, a type the file declares" {
    try expectGrow(
        \\fn fixed(bytes: []const u8) !u8 { var in: std.Io.Reader = .fixed(bytes); const a = try in.take(2); const b = try in.take(2); return a[0] + b[0]; }
        \\fn pointed(bytes: []const u8) !u8 { var r = std.Io.Reader.fixed(bytes); const in = &r; const a = try in.take(2); _ = try in.take(2); return a[0]; }
        \\fn tossed(in: *std.Io.Reader) !u8 { const a = try in.peek(2); in.toss(2); return a[0]; }
        \\fn again(in: *std.Io.Reader) !u8 { var a = in.buffered(); try in.fill(4); a = in.buffered(); return a[0]; }
        \\fn length(in: *std.Io.Reader) !usize { const a = in.buffered(); try in.fill(4); return a.len; }
        \\fn other(a: *std.Io.Reader, b: *std.Io.Reader) !u8 { const s = a.buffered(); try b.fill(4); return s[0]; }
        \\fn passed(in: *std.Io.Reader) !u8 { const s = in.buffered(); try refill(in); return s[0]; }
        \\fn writer(w: *std.Io.Writer) !u8 { const a = w.buffered(); try w.writeAll("x"); return a[0]; }
        \\fn own(in: *Reader) !u8 { const a = try in.take(2); _ = try in.take(2); return a[0]; }
        \\const Reader = struct { fn take(r: *Reader, n: usize) ![]const u8 { _ = r; _ = n; return "ab"; } };
    , "");
}

test "a method whose doc says the slice it returns stays valid, and a method that grows the list (#189)" {
    try expectGrow(
        \\const Table = struct {
        \\    gpa: Allocator,
        \\    bytes: std.ArrayList(u8) = .empty,
        \\    spans: std.ArrayList(Span) = .empty,
        \\    pub fn intern(t: *Table, s: []const u8) !usize { try t.bytes.appendSlice(t.gpa, s); try t.spans.append(t.gpa, .{ .start = 0, .len = s.len }); return t.spans.items.len - 1; }
        \\    /// The string `id` names. Valid until `deinit`.
        \\    fn get(t: *const Table, id: usize) []const u8 { return t.spanOf(t.spans.items[id]); }
        \\    fn spanOf(t: *const Table, s: Span) []const u8 { return t.bytes.items[s.start..][0..s.len]; }
        \\    /// The URI of `ns`, for the life of the table.
        \\    pub fn uri(t: *const Table, ns: u32) []const u8 { return switch (ns) { 0 => "", else => |i| t.spanOf(t.spans.items[i]) }; }
        \\    /// Every span. Never moves.
        \\    pub fn all(t: *const Table) []const Span { return t.spans.items; }
        \\    /// The first span; lives until the table is deinit'd.
        \\    pub fn first(t: *Table) *Span { return &t.spans.items[0]; }
        \\};
    ,
        \\7:60 t.bytes.appendSlice `t.bytes.items` get
        \\10:97 t.bytes.appendSlice `t.bytes.items` uri
        \\12:55 t.spans.append `t.spans.items` all
        \\14:44 t.spans.append `t.spans.items` first
        \\
    );
}

test "not reported: a doc that names what ends it, no doc, no method that grows it, not a list" {
    try expectGrow(
        \\const Table = struct {
        \\    bytes: std.ArrayList(u8) = .empty,
        \\    fixed: std.ArrayList(u8) = .empty,
        \\    raw: []u8,
        \\    seg: std.SegmentedList(u8, 0) = .{},
        \\    pub fn intern(t: *Table, gpa: Allocator, s: []const u8) !void { try t.bytes.appendSlice(gpa, s); t.fixed.appendSliceAssumeCapacity(s); try t.seg.append(gpa, 1); }
        \\    fn init(gpa: Allocator, s: []const u8) !Table { var t: Table = .{ .raw = &.{} }; try t.fixed.appendSlice(gpa, s); return t; }
        \\    /// Valid until `deinit` or the next `intern`.
        \\    fn named(t: *const Table) []const u8 { return t.bytes.items; }
        \\    /// Valid until `deinit`; invalidated when the table changes.
        \\    fn changed(t: *const Table) []const u8 { return t.bytes.items; }
        \\    fn undocumented(t: *const Table) []const u8 { return t.bytes.items; }
        \\    /// Valid until `deinit`.
        \\    fn grownAtInit(t: *const Table) []const u8 { return t.fixed.items; }
        \\    /// Valid until `deinit`.
        \\    fn slice(t: *const Table) []u8 { return t.raw; }
        \\    /// Valid until `deinit`.
        \\    fn byte(t: *const Table, i: usize) u8 { return t.bytes.items[i]; }
        \\    /// Valid until `deinit`.
        \\    fn other(t: *const Table, o: *const Table) []const u8 { _ = t; return o.bytes.items; }
        \\};
        \\const Checker = struct {
        \\    found: std.ArrayList(u32) = .empty,
        \\    pub fn check(c: *Checker, gpa: Allocator) !void { try c.record(gpa); }
        \\    fn record(c: *Checker, gpa: Allocator) !void { try c.found.append(gpa, 1); }
        \\    /// What checking found, valid until `deinit`.
        \\    pub fn results(c: *const Checker) []const u32 { return c.found.items; }
        \\};
    , "");
}

test "a method that grows the list, not pub: reported when a function outside the type also calls the getter (#189)" {
    try expectGrow(
        \\const Rows = struct {
        \\    rows: std.ArrayList(u32) = .empty,
        \\    fn add(p: *Rows, gpa: Allocator) !void { try p.rows.append(gpa, 1); }
        \\    /// The rows, valid until `deinit`.
        \\    fn all(p: *const Rows) []const u32 { return p.rows.items; }
        \\};
        \\test { var p: Rows = .{}; try p.add(std.testing.allocator); _ = p.all(); }
        \\const Filled = struct {
        \\    rows: std.ArrayList(u32) = .empty,
        \\    fn add(f: *Filled, gpa: Allocator) !void { try f.rows.append(gpa, 1); }
        \\    /// The rows, valid until `deinit`.
        \\    pub fn all(f: *const Filled) []const u32 { return f.rows.items; }
        \\};
        \\fn fill(f: *Filled, gpa: Allocator) !void { try f.add(gpa); }
    ,
        \\5:49 p.rows.append `p.rows.items` all
        \\
    );
}

test "not reported: the list stored again before the call that grows it (#95)" {
    try expectGrow(
        \\fn swapped(gpa: Allocator, s: *S) ![]const u32 { const saved = s.list; s.list = .empty; try s.list.append(gpa, 1); const found = s.list.items; s.list = saved; try s.list.append(gpa, 2); return found; }
        \\fn reset(gpa: Allocator, list: *List) !void { const p = &list.items[0]; list.* = .empty; try list.append(gpa, 1); p.* = 7; }
        \\fn holder(gpa: Allocator, first: *S, other: *S) !void { var s = first; const p = &s.list.items[0]; s = other; try s.list.append(gpa, 1); p.* = 7; }
        \\fn nested(gpa: Allocator, s: *S, c: bool, other: List) !void { const p = &s.list.items[0]; s.list = other; if (c) { try s.list.append(gpa, 1); } p.* = 7; }
        \\fn turned(gpa: Allocator, s: *S, other: List) !void { for (s.list.items) |x| { s.list = other; try s.list.append(gpa, x); } }
    , "");
}

test "reported: the list stored again on some paths only, after the call, or another place (#95)" {
    try expectGrow(
        \\fn branch(gpa: Allocator, s: *S, c: bool, other: List) !void { const p = &s.list.items[0]; if (c) s.list = other; try s.list.append(gpa, 1); p.* = 7; }
        \\fn later(gpa: Allocator, s: *S, other: List) !void { const p = &s.list.items[0]; try s.list.append(gpa, 1); s.list = other; p.* = 7; }
        \\fn sibling(gpa: Allocator, s: *S, other: List) !void { const p = &s.list.items[0]; s.l = other; try s.list.append(gpa, 1); p.* = 7; }
        \\fn items(gpa: Allocator, s: *S) !void { const p = &s.list.items[0]; s.list.items.len = 0; try s.list.append(gpa, 1); p.* = 7; }
    ,
        \\1:119 s.list.append `s.list.items` p
        \\2:86 s.list.append `s.list.items` p
        \\3:101 s.list.append `s.list.items` p
        \\4:95 s.list.append `s.list.items` p
        \\
    );
}

test "not reported: a break that leaves the loop before the pointer is read again, a call a return holds (#279)" {
    try expectGrow(
        \\fn descend(gpa: Allocator, frames: *std.ArrayList(Frame)) !void { while (frames.items.len > 0) { const frame = &frames.items[frames.items.len - 1]; var down = false; while (frame.item < 4) { frame.item += 1; try frames.append(gpa, .{ .item = 0 }); down = true; break; } if (down) continue; _ = frames.pop(); } }
        \\fn find(gpa: Allocator, list: *std.ArrayList(u32), key: u32) !void { for (list.items) |e| { if (e == key) return try list.append(gpa, e); } }
    , "");
}

test "reported: a use after the loop a break leaves, a use in the return after the call (#279)" {
    try expectGrow(
        \\fn after(gpa: Allocator, list: *std.ArrayList(u32)) !void { const p = &list.items[0]; while (true) { try list.append(gpa, 1); break; } p.* = 1; }
        \\fn returned(gpa: Allocator, list: *std.ArrayList(u32)) !u32 { const p = &list.items[0]; try list.append(gpa, 1); return p.*; }
    ,
        \\1:106 list.append `list.items` p
        \\2:93 list.append `list.items` p
        \\
    );
}

test "a list field grown by a method of the file's own, and a pointer from one (#273, #540)" {
    try expectGrow(
        \\const Store = struct {
        \\    gpa: Allocator,
        \\    items: std.ArrayList(Item) = .empty,
        \\    other: std.ArrayList(u8) = .empty,
        \\    pool: fixed.Pool = .{},
        \\    const Item = struct { tree: u32, next: ?usize };
        \\    fn add(s: *Store) !usize { try s.items.append(s.gpa, .{ .tree = 0, .next = null }); return s.items.items.len - 1; }
        \\    fn addTwice(self: *Store) !usize { _ = try self.add(); return self.add(); }
        \\    fn addThrice(self: *Store) !usize { return self.addTwice(); }
        \\    fn note(s: *Store) !void { try s.other.append(s.gpa, 1); }
        \\    fn put(s: *Store) !void { try s.pool.append(1); }
        \\    fn itemAt(s: *Store, at: usize) *Item { return &s.items.items[at]; }
        \\    fn treeAt(s: *Store, at: usize) *u32 { return &s.items.items[at].tree; }
        \\    fn slotAt(s: *Store, at: usize) *u8 { return &s.pool.items[at]; }
        \\    fn link(s: *Store, at: usize) !void { const item = &s.items.items[at]; const next = try s.add(); item.next = next; }
        \\    fn helper(s: *Store, at: usize) !void { const item = s.itemAt(at); const next = try s.add(); item.next = next; }
        \\    fn intoElement(s: *Store, at: usize) !void { const t = s.treeAt(at); _ = try s.add(); t.* = 1; }
        \\    fn direct(s: *Store, at: usize) !void { const t = &s.items.items[at].tree; try s.items.append(s.gpa, .{ .tree = 0, .next = null }); t.* = 1; }
        \\    fn twoAway(s: *Store, at: usize) !void { const item = &s.items.items[at]; _ = try s.addTwice(); item.next = 0; }
        \\    fn walked(s: *Store) !void { for (s.items.items) |it| { if (it.next == null) _ = try s.add(); } }
        \\    fn threeAway(s: *Store, at: usize) !void { const item = &s.items.items[at]; _ = try s.addThrice(); item.next = 0; }
        \\    fn walkedOnce(s: *Store) !void { for (s.items.items) |*it| { it.next = 0; _ = try s.addThrice(); } for (s.other.items) |*it| it.* = 1; }
        \\    fn walkedUse(s: *Store) !void { for (s.items.items) |*it| { _ = try s.addThrice(); it.next = 0; } }
        \\    fn walkedNext(s: *Store) !void { for (s.items.items) |*it| { if (it.tree == 0) { _ = try s.addThrice(); continue; } it.next = 0; } }
        \\    fn otherList(s: *Store, at: usize) !void { const item = &s.items.items[at]; try s.note(); item.next = 0; }
        \\    fn notAList(s: *Store, at: usize) !void { const slot = s.slotAt(at); try s.put(); slot.* = 1; }
        \\    fn indexed(s: *Store, at: usize) !void { const next = try s.add(); s.items.items[at].next = next; }
        \\    fn notUsedAfter(s: *Store, at: usize) !void { const item = &s.items.items[at]; item.next = 0; _ = try s.add(); }
        \\    fn otherStore(s: *Store, o: *Store, at: usize) !void { const item = &s.items.items[at]; _ = try o.add(); item.next = 0; }
        \\    fn undeclared(s: *Store, at: usize) !void { const item = &s.items.items[at]; try s.flush(); item.next = 0; }
        \\    fn either(s: *Store, at: usize, fallback: *Item) *Item { if (at < s.items.items.len) return &s.items.items[at]; return fallback; }
        \\    fn mixed(s: *Store, at: usize, fallback: *Item) !void { const item = s.either(at, fallback); _ = try s.add(); item.next = 0; }
        \\};
    ,
        \\15:93 s.add `s.items.items` item
        \\16:89 s.add `s.items.items` item
        \\17:82 s.add `s.items.items` t
        \\18:84 s.items.append `s.items.items` t
        \\19:87 s.addTwice `s.items.items` item
        \\20:90 s.add `s.items.items` (for)
        \\21:89 s.addThrice `s.items.items` item
        \\23:73 s.addThrice `s.items.items` it
        \\
    );
}

test "not reported: a pointer into what an element points at, a pointer set anew by a destructuring (#488, #490)" {
    try expectGrow(
        \\const Worker = struct { state: u8, up: *Worker, inner: struct { n: u8 } };
        \\const Ref = *Worker;
        \\const Workers = std.ArrayList(*Worker);
        \\const S = struct { workers: std.ArrayList(*Worker), held: std.ArrayList(Worker),
        \\    fn field(s: *S, gpa: Allocator, w: *Worker) !void { const p = &s.workers.items[0].state; try s.workers.append(gpa, w); p.* = 7; }
        \\    fn through(s: *S, gpa: Allocator, w: Worker) !void { const p = &s.held.items[0].up.state; try s.held.append(gpa, w); p.* = 7; }
        \\    fn stateOf(s: *S, i: usize) *u8 { return &s.workers.items[i].state; }
        \\    fn helped(s: *S, gpa: Allocator, w: *Worker) !void { const p = s.stateOf(0); try s.workers.append(gpa, w); p.* = 7; }
        \\};
        \\fn param(gpa: Allocator, workers: *std.ArrayList(*Worker), w: *Worker) !void { const p = &workers.items[0].state; try workers.append(gpa, w); p.* = 7; }
        \\fn alias(gpa: Allocator, workers: *Workers, refs: *std.ArrayList(Ref), w: *Worker) !void { const p = &workers.items[0].state; try workers.append(gpa, w); p.* = 7; const q = &refs.items[0].inner.n; try refs.append(gpa, w); q.* = 7; }
        \\fn pair(gpa: Allocator, l: *std.ArrayList(u8)) !u8 { var p = &l.items[0]; try l.append(gpa, 1); p, n = both(l); return p.*; }
    , "");
}

test "a pointer to an element that is a pointer, into one held by value, and the array hash maps of Zig 0.17 (#488)" {
    try expectGrow(
        \\const Worker = struct { state: u8, up: *Worker, inner: struct { n: u8 } };
        \\fn slot(gpa: Allocator, workers: *std.ArrayList(*Worker), w: *Worker) !void { const p = &workers.items[0]; try workers.append(gpa, w); p.* = w; }
        \\fn value(gpa: Allocator, held: *std.ArrayList(Worker), w: Worker) !void { const p = &held.items[0].inner.n; try held.append(gpa, w); p.* = 7; }
        \\fn auto(gpa: Allocator, map: *std.array_hash_map.Auto(u32, u32)) !u32 { const p = map.getPtr(1).?; try map.put(gpa, 2, 2); return p.*; }
        \\fn string(gpa: Allocator, map: *std.array_hash_map.String(u32)) !u32 { const p = map.getPtr("a").?; try map.put(gpa, "b", 2); return p.*; }
    ,
        \\2:112 workers.append `workers.items` p
        \\3:113 held.append `held.items` p
        \\4:104 map.put `map`'s entries p
        \\5:105 map.put `map`'s entries p
        \\
    );
}

/// What the tests of #540 work on, after `source` so that its lines count
/// from 1.
fn expectOrdered(comptime source: [:0]const u8, expected: []const u8) !void {
    try expectGrow(source ++
        \\
        \\const Node = struct { x: u8 = 0, row: [4]u8 = @splat(0), kids: std.ArrayList(u8) = .empty, name: []u8 = &.{}, next: *Node,
        \\    fn set(n: *Node, v: u8) void { n.x = v; }
        \\    fn sum(n: Node, v: u8) u8 { return n.x + v; }
        \\};
        \\const T = struct { gpa: Allocator, nodes: std.ArrayList(Node) = .empty, refs: std.ArrayList(*Node) = .empty, other: std.ArrayList(u8) = .empty,
        \\    map: std.AutoHashMapUnmanaged(u8, u8) = .empty,
        \\    fn add(t: *T) !u8 { try t.nodes.append(t.gpa, .{ .next = undefined }); return 2; }
        \\    fn deep(t: *T) !u8 { return t.deeper(); }
        \\    fn deeper(t: *T) !u8 { return t.add(); }
        \\    fn note(t: *T) !u8 { try t.other.append(t.gpa, 1); return 2; }
        \\    fn link(t: *T) !u8 { try t.refs.append(t.gpa, undefined); return 2; }
        \\    fn sure(t: *T) u8 { t.nodes.appendAssumeCapacity(.{ .next = undefined }); return 2; }
        \\    fn update(t: *T, k: u8) !u8 { if (k > 9) { try t.map.ensureUnusedCapacity(t.gpa, 1); t.map.putAssumeCapacity(k, 1); } return 2; }
        \\    fn at(t: *T, i: usize) *Node { return &t.nodes.items[i]; }
        \\};
        \\fn put(nodes: []Node, v: u8) void { nodes[0].x = v; }
        \\fn after(v: u8, nodes: []Node) void { nodes[0].x = v; }
        \\fn count(nodes: *std.ArrayList(Node)) u8 { return @intCast(nodes.items.len); }
    , expected);
}

test "a part of a statement that points into a list a later part of it moves (#540)" {
    try expectOrdered(
        \\fn argument(t: *T) !void { put(t.nodes.items, try t.add()); }
        \\fn slice(t: *T) !void { put(t.nodes.items[0..][0..2], try t.add()); }
        \\fn pointer(t: *T) !void { use(&t.nodes.items[0], t.add() catch 0); }
        \\fn helper(t: *T) !void { use(t.at(0), try t.add()); }
        \\fn stored(t: *T) !void { t.nodes.items[1].x = try t.add(); }
        \\fn added(t: *T) !void { t.nodes.items[1].x += try t.add(); }
        \\fn array(t: *T) !void { t.nodes.items[0].row[2] = try t.add(); }
        \\fn whole(t: *T) !void { t.nodes.items[0..1].* = .{.{ .x = try t.add(), .next = undefined }}; }
        \\fn through(t: *T) !void { t.at(1).x = try t.add(); }
        \\fn branch(t: *T) !void { t.nodes.items[1].x = if (t.other.items.len > 1) try t.add() else 0; }
        \\fn destructured(t: *T) !void { var n: u8 = 0; n, t.nodes.items[1].x = .{ 3, try t.add() }; }
        \\fn fields(t: *T) !Pair { return .{ .nodes = t.nodes.items, .at = try t.add() }; }
        \\fn elements(t: *T) !void { use(.{ t.nodes.items, try t.add() }); }
        \\fn method(t: *T) !void { t.nodes.items[0].set(try t.add()); }
        \\fn list(t: *T) !void { try t.nodes.items[0].kids.append(t.gpa, try t.add()); }
        \\fn builtin(t: *T) !void { @memset(t.nodes.items[0..1], .{ .x = try t.add(), .next = undefined }); }
        \\fn further(t: *T) !void { put(t.nodes.items, try t.deep()); }
        \\fn direct(gpa: Allocator, out: *std.ArrayList(u8)) !void { out.items[1] = (try out.addOne(gpa)).*; }
        \\fn entry(gpa: Allocator, map: *std.AutoHashMapUnmanaged(u8, u8)) !void { map.getPtr(1).?.* = (try map.getOrPut(gpa, 2)).value_ptr.*; }
        \\fn reader(in: *std.Io.Reader) !void { use(in.buffered(), try in.takeByte()); }
        \\fn once(t: *T) !void { use(t.nodes.items, wrap(t.nodes.items, try t.add())); }
    ,
        \\1:51 t.add `t.nodes.items` argument t.nodes.items
        \\2:59 t.add `t.nodes.items` argument t.nodes.items[0..][0..2]
        \\3:50 t.add `t.nodes.items` argument &t.nodes.items[0]
        \\4:43 t.add `t.nodes.items` argument t.at(0)
        \\5:51 t.add `t.nodes.items` target t.nodes.items[1].x
        \\6:51 t.add `t.nodes.items` target t.nodes.items[1].x
        \\7:55 t.add `t.nodes.items` target t.nodes.items[0].row[2]
        \\8:63 t.add `t.nodes.items` target t.nodes.items[0..1].*
        \\9:43 t.add `t.nodes.items` target t.at(1).x
        \\10:78 t.add `t.nodes.items` target t.nodes.items[1].x
        \\11:81 t.add `t.nodes.items` target t.nodes.items[1].x
        \\12:70 t.add `t.nodes.items` value t.nodes.items
        \\13:54 t.add `t.nodes.items` value t.nodes.items
        \\14:51 t.add `t.nodes.items` receiver t.nodes.items[0]
        \\15:68 t.add `t.nodes.items` receiver t.nodes.items[0].kids
        \\16:68 t.add `t.nodes.items` argument t.nodes.items[0..1]
        \\17:50 t.deep `t.nodes.items` argument t.nodes.items
        \\18:80 out.addOne `out.items` target out.items[1]
        \\19:99 map.getOrPut `map`'s entries target map.getPtr(1).?.*
        \\20:62 in.takeByte `in`'s buffer argument in.buffered()
        \\21:67 t.add `t.nodes.items` argument t.nodes.items
        \\
    );
}

test "not reported: a part that is a copy, comes after the call or points at what stays, another list, room made (#540)" {
    try expectOrdered(
        \\fn copied(t: *T) !void { use(t.nodes.items[0].x, try t.add()); use(t.nodes.items.len, try t.add()); }
        \\fn copy(t: *T) !u8 { return t.nodes.items[0].sum(try t.add()); }
        \\fn later(t: *T) !void { after(try t.add(), t.nodes.items); }
        \\fn index(t: *T) !void { t.nodes.items[try t.add()].x = 9; }
        \\fn away(t: *T) !void { t.nodes.items[0].next.x = try t.add(); t.at(0).next.x = try t.add(); t.nodes.items[0].name[1] = try t.add(); }
        \\fn awayToo(t: *T) !void { t.refs.items[0].x = try t.link(); t.refs.items[0].set(try t.link()); }
        \\fn awayList(gpa: Allocator, l: *std.ArrayList(*std.ArrayList(u8))) !void { try l.items[0].append(gpa, (try l.addOne(gpa)).*.items[0]); }
        \\fn unknown(gpa: Allocator, l: *Other) !void { l.items[0].row[1] = (try l.addOne(gpa)).x; l.items[0].show((try l.addOne(gpa)).x); }
        \\fn length(t: *T) !void { t.nodes.items.len = try t.add(); }
        \\fn other(t: *T) !void { t.nodes.items[0].x = try t.note(); t.other.items[0] = try t.add(); }
        \\fn holder(t: *T, o: *T) !void { t.nodes.items[0].x = try o.add(); }
        \\fn reserved(t: *T) !void { t.nodes.items[0].x = t.sure(); }
        \\fn room(t: *T) !void { try t.nodes.ensureUnusedCapacity(t.gpa, 1); t.nodes.items[0].x = try t.add(); }
        \\fn roomElse(t: *T) !void { t.nodes.ensureUnusedCapacity(t.gpa, 1) catch return; if (t.other.items.len > 1) t.nodes.items[0].x = try t.add(); }
        \\fn leaves(t: *T, v: ?u8) !void { t.nodes.items[0].x = v orelse { _ = try t.add(); return; }; }
        \\fn counted(t: *T) !void { put(t.nodes.items, count(&t.nodes)); }
        \\fn entry(t: *T) !void { t.map.getPtr(1).?.* = try t.update(2); }
        \\fn global(gpa: Allocator) !void { G.list.items[0] = try G.add(gpa); }
        \\const G = struct { var list: std.ArrayList(u8) = .empty; fn add(gpa: Allocator) !u8 { try list.append(gpa, 1); return 2; } };
    , "");
}

test "a list handed to a function the file does not declare, in one statement (#540)" {
    try expectOrdered(
        \\fn address(gpa: Allocator) !void { var out: std.ArrayList(u8) = .empty; write(out.items, try code.encode(gpa, &out)); }
        \\fn passed(gpa: Allocator, out: *std.ArrayList(u8)) !void { out.items[0] = try code.encode(gpa, out); }
        \\fn field(t: *T) !void { put(t.nodes.items, try code.encode(t.gpa, &t.nodes)); }
        \\fn constant(gpa: Allocator, out: *const std.ArrayList(u8)) !void { write(out.items, try code.encode(gpa, out)); }
        \\fn readOnly(t: *const T) !void { put(t.nodes.items, try code.encode(t.gpa, &t.nodes)); }
        \\fn local(gpa: Allocator) !void { const out: std.ArrayList(u8) = .empty; write(out.items, try code.encode(gpa, &out)); }
        \\fn byValue(gpa: Allocator) !void { var out: std.ArrayList(u8) = .empty; write(out.items, try code.encode(gpa, out)); }
        \\fn unknown(gpa: Allocator, out: *Other) !void { write(out.items, try code.encode(gpa, out)); }
        \\fn declared(t: *T, x: anytype) !void { put(t.nodes.items, try x.sure(&t.nodes)); }
        \\const tally = count;
        \\fn alias(t: *T) void { put(t.nodes.items, tally(&t.nodes)); }
        \\fn holder(t: *T) !void { put(t.nodes.items, try code.encode(t.gpa, t)); }
        \\fn kept(gpa: Allocator, out: *std.ArrayList(u8)) !void { const p = &out.items[0]; _ = try code.encode(gpa, out); p.* = 1; }
    ,
        \\1:94 code.encode `out.items` argument out.items
        \\2:79 code.encode `out.items` target out.items[0]
        \\3:48 code.encode `t.nodes.items` argument t.nodes.items
        \\
    );
}

test "a pointer kept across a call, and used in the same statement (#540)" {
    try expectOrdered(
        \\fn stored(t: *T) !void { const p = &t.nodes.items[1]; p.x = try t.add(); }
        \\fn far(t: *T) !void { const p = &t.nodes.items[1]; p.x = try t.deep(); }
        \\fn argument(t: *T) !void { const s = t.nodes.items; put(s[0..2], try t.deep()); }
        \\fn method(t: *T) !void { const p = &t.nodes.items[1]; p.set(try t.add()); }
        \\fn after(t: *T) !void { const p = &t.nodes.items[1]; use(try t.add(), p); }
        \\fn body(t: *T) !void { const p = &t.nodes.items[1]; if (try t.add() == 2) p.x = 3; }
        \\fn prong(t: *T) !void { const p = &t.nodes.items[1]; switch (try t.add()) { 2 => p.x = 3, else => {} } }
        \\fn both(t: *T) !bool { const p = &t.nodes.items[1]; const v = try t.add() == 2 and p.x == 1; return v; }
        \\fn copied(t: *T) !void { const p = &t.nodes.items[1]; use(p.x, try t.add()); use(p.*, 1); }
        \\fn away(t: *T) !void { const p = &t.nodes.items[1]; p.next.x = try t.add(); }
        \\fn byValue(t: *T) !u8 { const p = &t.nodes.items[1]; return p.sum(try t.add()); }
        \\fn branch(t: *T, v: bool) !void { const p = &t.nodes.items[1]; if (v) { _ = try t.add(); } else { p.x = 3; } }
        \\fn arm(t: *T, v: u8) !void { const p = &t.nodes.items[1]; switch (v) { 1 => _ = try t.add(), else => p.x = 3 } }
        \\fn failed(t: *T) !void { const p = &t.nodes.items[1]; if (t.add()) |_| {} else |_| p.x = 3; }
        \\fn caught(t: *T) void { const p = &t.nodes.items[1]; _ = t.add() catch { p.x = 3; }; }
    ,
        \\1:65 t.add `t.nodes.items` p
        \\2:62 t.deep `t.nodes.items` p
        \\3:70 t.deep `t.nodes.items` s
        \\4:65 t.add `t.nodes.items` p
        \\5:62 t.add `t.nodes.items` p
        \\6:61 t.add `t.nodes.items` p
        \\7:66 t.add `t.nodes.items` p
        \\8:67 t.add `t.nodes.items` p
        \\9:68 t.add `t.nodes.items` p
        \\
    );
}

test "a list handed on through functions, as an argument or by what holds it, and one that calls itself (#540)" {
    try expectGrow(
        \\fn argument(gpa: Allocator, out: *std.ArrayList(u8)) !void { const p = &out.items[0]; try add(gpa, out); p.* = 1; }
        \\fn address(gpa: Allocator) !void { var out: std.ArrayList(u8) = .empty; const p = &out.items[0]; try add(gpa, &out); p.* = 1; }
        \\fn held(gpa: Allocator, b: *B) !void { const p = &b.in.out.items[0]; try flush(gpa, b); p.* = 1; }
        \\fn part(gpa: Allocator, b: *B) !void { const p = &b.in.out.items[0]; try b.in.more(gpa); p.* = 1; }
        \\fn static(gpa: Allocator, b: *B) !void { const p = &b.in.out.items[0]; try In.more(&b.in, gpa); p.* = 1; }
        \\fn turns(gpa: Allocator, b: *B) !void { b.in.out.items[0] = try visit(gpa, b, 3); }
        \\fn idle(gpa: Allocator, b: *B) !void { b.in.out.items[0] = try spin(gpa, b, 3); }
        \\fn otherList(gpa: Allocator, b: *B) !void { const p = &b.in.out.items[0]; try add(gpa, &b.log); p.* = 1; }
        \\fn otherHeld(gpa: Allocator, b: *B) !void { const p = &b.log.items[0]; try flush(gpa, b); p.* = 1; }
        \\const In = struct { out: std.ArrayList(u8), fn more(in: *In, gpa: Allocator) !void { try add(gpa, &in.out); } };
        \\const B = struct { in: In, log: std.ArrayList(u8) };
        \\fn add(gpa: Allocator, list: *std.ArrayList(u8)) !void { try list.append(gpa, 1); }
        \\fn flush(gpa: Allocator, b: *B) !void { try add(gpa, &b.in.out); }
        \\fn visit(gpa: Allocator, b: *B, n: u8) !u8 { if (n > 0) return visit(gpa, b, n - 1); try flush(gpa, b); return n; }
        \\fn spin(gpa: Allocator, b: *B, n: u8) !u8 { if (n > 0) return spin(gpa, b, n - 1); return n; }
    ,
        \\1:91 add `out.items` p
        \\2:102 add `out.items` p
        \\3:74 flush `b.in.out.items` p
        \\4:74 b.in.more `b.in.out.items` p
        \\5:76 In.more `b.in.out.items` p
        \\6:65 visit `b.in.out.items` target b.in.out.items[0]
        \\
    );
}

test "a type's own append is judged by what it does with its items (#540)" {
    try expectGrow(
        \\const Menu = struct { items: []Item, count: usize = 0,
        \\    fn append(m: *Menu, item: Item) void { m.items[m.count] = item; m.count += 1; }
        \\    fn add(m: *Menu) usize { m.append(.{}); return m.count - 1; }
        \\    fn shrink(m: *Menu) void { m.items = m.items[0..m.count]; }
        \\    fn insert(m: *Menu) usize { m.shrink(); return 0; }
        \\    fn build(m: *Menu) void { m.items[0].child = m.add(); const first = &m.items[0]; m.append(.{}); first.child = m.insert(); }
        \\};
        \\const Grown = struct { items: []Item = &.{}, len: usize = 0,
        \\    fn room(g: *Grown, gpa: Allocator) !void { g.items = try gpa.realloc(g.items, 2 * g.len + 1); }
        \\    fn append(g: *Grown, gpa: Allocator, item: Item) !void { try g.room(gpa); g.items[g.len] = item; g.len += 1; }
        \\    fn kept(g: *Grown, gpa: Allocator) !void { const first = &g.items[0]; try g.append(gpa, .{}); first.child = 9; }
        \\    fn stored(g: *Grown, gpa: Allocator) !void { g.items[0].child = try g.add(gpa); }
        \\    fn add(g: *Grown, gpa: Allocator) !usize { try g.append(gpa, .{}); return g.len - 1; }
        \\};
        \\const Raw = struct { items: []Item = &.{},
        \\    fn append(r: *Raw, gpa: Allocator) !void { r.items.ptr = (try gpa.alloc(Item, 9)).ptr; }
        \\    fn kept(r: *Raw, gpa: Allocator) !void { const first = &r.items[0]; try r.append(gpa); first.child = 9; }
        \\};
    ,
        \\11:79 g.append `g.items` first
        \\12:73 g.add `g.items` target g.items[0].child
        \\17:77 r.append `r.items` first
        \\
    );
}

test "not reported: a `for` that captures nothing, a pointer set again before it is read, a list with room made (#540)" {
    try expectGrow(
        \\fn times(gpa: Allocator, list: *std.ArrayList(u8)) !void { for (list.items) |_| try list.append(gpa, 0); for (list.items, 0..) |_, i| try list.append(gpa, i); }
        \\fn again(gpa: Allocator, list: *std.ArrayList(u8), n: usize) !u8 { var s = list.items; var sum = s[0]; for (0..n) |_| { try list.append(gpa, 1); s = list.items; sum += s[0]; } return sum; }
        \\fn turned(gpa: Allocator, list: *std.ArrayList(u8), n: usize) !void { var p = &list.items[0]; for (0..n) |i| { p = &list.items[i]; p.* = 1; try list.append(gpa, 1); } }
        \\fn kept(gpa: Allocator, list: *std.ArrayList(u8)) !void { try list.ensureUnusedCapacity(gpa, 1); const p = &list.items[0]; list.append(gpa, 1) catch unreachable; p.* = 1; }
        \\fn walked(gpa: Allocator, list: *std.ArrayList(u8)) !void { try list.ensureTotalCapacity(gpa, 9); for (list.items) |x| { if (x == 0) try add(gpa, list); } }
        \\fn add(gpa: Allocator, list: *std.ArrayList(u8)) !void { try list.append(gpa, 1); }
    , "");
}

test "reported: a pointer set again on some paths only, or after it is read, room made for another list, in another branch or as a guess (#540)" {
    try expectGrow(
        \\fn some(gpa: Allocator, list: *std.ArrayList(u8), n: usize) !u8 { var s = list.items; var sum = s[0]; for (0..n) |i| { try list.append(gpa, 1); if (i > 2) s = list.items; sum += s[0]; } return sum; }
        \\fn after(gpa: Allocator, list: *std.ArrayList(u8), n: usize) !u8 { var s = list.items; var sum: u8 = 0; for (0..n) |_| { sum += s[0]; s = list.items; try list.append(gpa, 1); } return sum; }
        \\fn other(gpa: Allocator, list: *std.ArrayList(u8), o: *std.ArrayList(u8)) !void { try o.ensureUnusedCapacity(gpa, 1); const p = &list.items[0]; try add(gpa, list); p.* = 1; }
        \\fn branch(gpa: Allocator, list: *std.ArrayList(u8), b: bool) !void { if (b) { try list.ensureUnusedCapacity(gpa, 1); } const p = &list.items[0]; try add(gpa, list); p.* = 1; }
        \\fn guess(gpa: Allocator, list: *std.ArrayList(u8)) !void { try list.ensureTotalCapacity(gpa, 9); const p = &list.items[0]; try list.append(gpa, 1); p.* = 1; }
        \\fn add(gpa: Allocator, list: *std.ArrayList(u8)) !void { try list.append(gpa, 1); }
    ,
        \\1:124 list.append `list.items` s
        \\2:155 list.append `list.items` s
        \\3:149 add `list.items` p
        \\4:150 add `list.items` p
        \\5:128 list.append `list.items` p
        \\
    );
}
