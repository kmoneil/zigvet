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
//! One call away (#273): a list that is a field, `s.items`, is moved by a
//! method of the file's own called on what holds it, `s.add(...)`, when
//! that method calls one of the list's moving calls on its receiver's
//! field (`s.items.append(...)`), or calls another method of the type
//! that does. A local made by such a method that returns, on every path, a
//! pointer to an element of a list field of its receiver, into one, or a
//! slice of its items (`s.itemAt(at)` with `return &s.items.items[at];`)
//! points into that field, as `&s.items.items[at]` does, and so does
//! `&x.items[i].field`, a pointer into an element.
//!
//! It is reported when, on a path after the call, the local is used, or
//! the `for` goes on to its next turn: later in the same block, after the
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
//! pointer and so left a free slot; a list or map handed to a call
//! (`try fill(&list)`), which only the callee can judge; and a type the
//! file does not show, such as `std.SegmentedList`, whose elements never
//! move.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");
const expect = @import("expect.zig");
const kept = @import("kept.zig");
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
            else => {},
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
            try rule.across(node, statements[at + 1 ..], into, tree.tokenSlice(decl.ast.mut_token + 1));
        }
    }
}

const hint_list = "keep the index and take the pointer again after it, or reserve first with `ensureUnusedCapacity` and grow with an `AssumeCapacity` call, which cannot move anything";
const hint_map = "look it up again after it, or reserve first with `ensureUnusedCapacity` and use `putAssumeCapacity` or `getOrPutAssumeCapacity`, which cannot move anything";
const hint_loop = "walk an index (`while (i < list.items.len)`) so each turn reads the items afresh, or reserve first with `ensureUnusedCapacity` and grow with an `AssumeCapacity` call";
const hint_reader = "take the slice again after it, or copy the bytes out before it (into an array, or with `gpa.dupe`) when they must outlive it";

/// What a pointer points into: the list or map, as written.
const Into = struct {
    /// The list, map or reader, as written: `s.items`.
    owner: []const u8,
    /// What holds it and the field it is, when it is a field: `s` and
    /// `items` of `s.items`. A method of the file's own called on the
    /// holder can grow it (#273).
    holder: []const u8 = "",
    field: []const u8 = "",
    kind: Kind,
    /// Made by a `getOrPut` that found its key, which grows the map first
    /// if it has no free slot and takes none, so one is left after it.
    slot_left: bool = false,
};

const Kind = enum { list, map, reader };

/// What a path after a moving call is watched for: a use of `name`, the
/// pointer, unless it is empty, before the end of `scope`, the block that
/// declares it; or, with `loop`, the next turn of `scope`, a `for` over the
/// items.
const Watch = struct {
    name: []const u8,
    scope: Node.Index,
    loop: bool,
};

/// What a method calls on its receiver: each moving call of a list on one
/// of its fields (`self.items.append(...)`), and each method of the file's
/// own (`self.add(...)`).
const ReceiverCalls = struct {
    moving: []const Moving = &.{},
    methods: []const Node.Index = &.{},

    const Moving = struct { field: []const u8, call: Node.Index };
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

/// A call that can move what a pointer points into, and, for a method of
/// the file's own, the call in it that does (`s.items.append` for
/// `s.add(...)`), or empty.
const Move = struct { through: []const u8 = "" };

/// `owner`, a list, map or reader as written, as what a pointer points
/// into.
fn intoOf(tree: *const Ast, owner: Node.Index, kind: Kind) Into {
    var into: Into = .{ .owner = tree.getNodeSource(owner), .kind = kind };
    if (tree.nodeTag(owner) == .field_access) {
        const holder, const field = tree.nodeData(owner).node_and_token;
        into.holder = tree.getNodeSource(holder);
        into.field = tree.tokenSlice(field);
    }
    return into;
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
/// one, where the file shows it.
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
        else => return null,
    }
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
    /// By method of the file's own: what it calls on its receiver
    /// (`growsField`).
    receiver_calls: std.AutoHashMapUnmanaged(Node.Index, ReceiverCalls) = .empty,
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
        const holder = tree.getNodeSource(on);
        return .{
            .owner = try r.arena.print("{s}.{s}", .{ holder, name }),
            .holder = holder,
            .field = name,
            .kind = .list,
        };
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
    fn across(r: *Rule, block: Node.Index, after: []const Node.Index, into: Into, name: []const u8) Allocator.Error!void {
        // A call after the last statement that names it reaches no use: a
        // loop around the call that uses it would be in that statement.
        const last = r.t.mentioning(after, name).last() orelse return;
        var nodes = r.t.withinEach(after[0 .. last + 1], .no_defers);
        while (nodes.next()) |node| {
            const move = try r.moves(node, into) orelse continue;
            if (try r.replaced(node, block, after, into)) continue;
            if (into.slot_left and try r.insertsOnlyToLeave(node)) continue;
            if (!try r.reached(node, .{ .name = name, .scope = block, .loop = false })) continue;
            return r.add(node, into, name, move);
        }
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
        try r.across(full.ast.then_expr, statements, into, tree.tokenSlice(payload));
    }

    /// A `for` over `x.items`: reports the first call in its body that can
    /// move them with a path on to the next turn.
    fn loop(r: *Rule, node: Node.Index) Allocator.Error!void {
        const tree = r.tree;
        const full = tree.fullFor(node).?;
        var capture = full.payload_token;
        for (full.ast.inputs) |input| {
            const by_pointer = tree.tokenTag(capture) == .asterisk;
            const capture_name = tree.tokenSlice(if (by_pointer) capture + 1 else capture);
            capture += if (by_pointer) 3 else 2;
            const sliced = switch (tree.nodeTag(input)) {
                .slice_open, .slice, .slice_sentinel => tree.fullSlice(input).?.ast.sliced,
                else => input,
            };
            const into = intoOf(tree, itemsOf(tree, sliced) orelse continue, .list);
            var nodes = r.t.within(full.ast.then_expr, .no_defers);
            while (nodes.next()) |inner| {
                const move = try r.moves(inner, into) orelse continue;
                if (try r.replaced(inner, node, &.{}, into)) continue;
                // A pointer capture, `|*item|`, is a pointer kept as well.
                const watch: Watch = .{ .name = if (by_pointer) capture_name else "", .scope = node, .loop = true };
                if (!try r.reached(inner, watch)) continue;
                return r.add(inner, into, "", move);
            }
        }
    }

    /// Whether `node` is a call that can move what `into` holds: one on
    /// its owner, as written, or, for a list field, a method of the file's
    /// own called on what holds it that grows that field (#273).
    fn moves(r: *Rule, node: Node.Index, into: Into) Allocator.Error!?Move {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse return null;
        if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
        const owner, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
        const on = tree.getNodeSource(owner);
        if (into.kind == .list and into.holder.len > 0 and std.mem.eql(u8, on, into.holder)) {
            const callee, const is_method = r.t.callee(call.ast.fn_expr) orelse return null;
            if (is_method != 1) return null;
            const grows = try r.growsField(callee, into.field, 1) orelse return null;
            return .{ .through = tree.getNodeSource(tree.fullCall(&buffer, grows).?.ast.fn_expr) };
        }
        if (!std.mem.eql(u8, on, into.owner)) return null;
        const moving = switch (into.kind) {
            .list => in(tree.tokenSlice(method), &list_moves),
            .map => in(tree.tokenSlice(method), &map_moves),
            .reader => readerReads(tree.tokenSlice(method)),
        };
        return if (moving) .{} else null;
    }

    /// The names of the file's functions whose every return points into
    /// one list field of their receiver (`returnedField`), each noted for
    /// its node as well.
    fn helperNames(r: *Rule) Allocator.Error!std.StringHashMapUnmanaged(void) {
        const tree = r.tree;
        var names: std.StringHashMapUnmanaged(void) = .empty;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            if (tree.nodeTag(node) != .fn_decl) continue;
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

    /// The call in `method`, a method of the file's own, that grows its
    /// receiver's list `field` (`self.items.append(...)`), or, `depth`
    /// times, one in another method of the type it calls on its receiver.
    fn growsField(r: *Rule, method: Node.Index, field: []const u8, depth: u8) Allocator.Error!?Node.Index {
        const gop = try r.receiver_calls.getOrPut(r.arena, method);
        if (!gop.found_existing) gop.value_ptr.* = try r.receiverCalls(method);
        const calls = gop.value_ptr.*;
        for (calls.moving) |moving| {
            if (std.mem.eql(u8, moving.field, field)) return moving.call;
        }
        if (depth == 0) return null;
        for (calls.methods) |helper| {
            if (helper == method) continue;
            if (try r.growsField(helper, field, depth - 1)) |call| return call;
        }
        return null;
    }

    /// What `method` calls on its receiver: the moving calls of a list on
    /// one of its fields, and the methods of the file's own.
    fn receiverCalls(r: *Rule, method: Node.Index) Allocator.Error!ReceiverCalls {
        const tree = r.tree;
        const self = receiver(tree, method) orelse return .{};
        const t = r.t;
        var nodes = r.t.within(tree.nodeData(method).node_and_node[1], .no_defers);
        var moving: std.ArrayList(ReceiverCalls.Moving) = .empty;
        var methods: std.ArrayList(Node.Index) = .empty;
        while (nodes.next()) |node| {
            var buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&buffer, node) orelse continue;
            if (tree.nodeTag(call.ast.fn_expr) != .field_access) continue;
            const owner, const name = tree.nodeData(call.ast.fn_expr).node_and_token;
            if (syntax.isName(tree, owner, self)) {
                const helper, const is_method = t.callee(call.ast.fn_expr) orelse continue;
                if (is_method == 1) try methods.append(r.arena, helper);
                continue;
            }
            const of = fieldOf(tree, owner, self) orelse continue;
            if (in(tree.tokenSlice(name), &list_moves)) try moving.append(r.arena, .{ .field = tree.tokenSlice(of), .call = node });
        }
        return .{ .moving = moving.items, .methods = methods.items };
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
            // The end of the loop's body: the next turn.
            if (watch.loop and parent == watch.scope) return child == tree.fullFor(parent).?.ast.then_expr;
            if (children.isNested(tree.nodeTag(parent))) return false;
            switch (tree.nodeTag(parent)) {
                // The call is in the `return`: the function leaves (#279).
                .fn_decl, .test_decl, .@"return" => return false,
                .while_simple, .while_cont, .@"while", .for_simple, .@"for" => {
                    // The next turn of a loop around the call, declared
                    // after the pointer: it may read it again.
                    if (!watch.loop and isBody(tree, parent, child) and uses(r.t, parent, watch.name)) return true;
                    continue;
                },
                else => {},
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
            if (!watch.loop and parent == watch.scope) return false;
        }
        return false;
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
        if (watch.loop and target == watch.scope) return .{ .decided = again };
        if (!inside(parents, target, watch.scope)) return .{ .decided = false };
        if (again and !watch.loop and uses(r.t, target, watch.name)) return .{ .decided = true };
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
                .through = move.through,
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

/// Whether `node` reads `name`: as a name, not a field's, and not for a
/// copy read out of it (`.len`, `.found_existing`, `.index`).
fn uses(t: types.Types, node: Node.Index, name: []const u8) bool {
    if (name.len == 0) return false;
    const tree = t.tree;
    const last = tree.lastToken(node);
    for (t.mentionsIn(node, name)) |word| {
        const token = word.token;
        if (token > 0 and tree.tokenTag(token - 1) == .period) continue;
        if (token + 2 <= last and tree.tokenTag(token + 1) == .period) {
            const field = tree.tokenSlice(token + 2);
            if (in(field, &.{ "len", "found_existing", "index" })) continue;
        }
        return true;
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
/// `line:col call moved pointer`, in source order.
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
        try out.writer.print("{d}:{d} {s} {s} {s}\n", .{ loc.line + 1, loc.column + 1, g.call, g.moved, if (g.pointer.len == 0) "(for)" else g.pointer });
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
        \\6:82 list.append `list.items` (for)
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

test "a list field grown by a method of the file's own, one call away, and a pointer from one (#273)" {
    try expectGrow(
        \\const Store = struct {
        \\    gpa: Allocator,
        \\    items: std.ArrayList(Item) = .empty,
        \\    other: std.ArrayList(u8) = .empty,
        \\    pool: Pool = .{},
        \\    const Item = struct { tree: u32, next: ?usize };
        \\    const Pool = struct { items: [8]u8 = @splat(0), fn append(p: *Pool, b: u8) !void { p.items[0] = b; } };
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
        \\16:93 s.add `s.items.items` item
        \\17:89 s.add `s.items.items` item
        \\18:82 s.add `s.items.items` t
        \\19:84 s.items.append `s.items.items` t
        \\20:87 s.addTwice `s.items.items` item
        \\21:90 s.add `s.items.items` (for)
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
