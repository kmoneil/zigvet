//! Rule thirteen, freed: a function returns what its own `defer` frees.
//!
//!     var list: std.ArrayList(u8) = .empty;
//!     defer list.deinit(gpa);
//!     try list.appendSlice(gpa, a);
//!     return list.items;
//!
//! The `defer` runs after the return value is made and before the caller
//! gets it, so the caller always gets freed memory. It compiles clean in
//! every build mode. The debugging allocator writes over what it frees, so
//! the first test that reads the result fails; a function no test reads
//! hands freed memory on, and a release build reads whatever the allocator
//! put there next.
//!
//! What frees is `defer x.deinit(...)`, `defer a.free(x)`,
//! `defer a.destroy(x)`, `defer a.rawFree(x, ...)` or a type's own
//! `defer x.free(gpa)`, handed the allocator (#521), alone or as the one
//! statement of a block, where `x` is a name or a field of one
//! (`self.list`). It is reported at a `return` later in the same block,
//! before anything assigns to `x` or to what holds it, whose value is a
//! view of `x`: `x` itself, `x.items`, `.ptr` of a view, a slice or `&` of
//! an element of one, `x.written()`, `x.keys()`, `x.values()` or
//! `x.slice()`, a `std.mem` or `std.fmt` call that returns part of its
//! argument (`std.mem.trim(u8, x.items, " ")`), a cast of one, an
//! initializer with one as a field, either branch of an `if` or a
//! `switch` prong that gives one, either side of a `catch` or `orelse`,
//! what a `try` gives, or a `const` declared after the `defer` with one as
//! its value (`const items = x.items; return items;`).
//!
//! So is the value `std.json.parseFromSlice` or `parseFromSliceLeaky`
//! parses out of a view of `x` (#124). Their default,
//! `.allocate = .alloc_if_needed`, leaves a string with no escape in it as
//! a slice of the input, so the value reads right until the freed bytes
//! are used again, and an input whose strings each hold an escape is
//! copied and works. Not reported: options with `.allocate` set to
//! anything but `.alloc_if_needed`, options the function does not write
//! out (a parameter, a call; an initializer in a `const` it declares is
//! read), and a value of a number or `bool` type, which holds no string.
//!
//! So is a method's result that `x` holds, `x.m()` with `m` one of the
//! file's own (#266): its doc comment says the result is `x`'s (a promise
//! as `grow` reads one, `valid until deinit`, or `gone at`, `owned by`,
//! `freed by`), or it returns memory from an arena that is a field of its
//! receiver (`c.arena.allocator().dupe(...)`) and the type's `deinit`
//! frees that field. A local returned whole counts with what is stored into
//! a field of it before the `return` (`out.status = try call.finish();
//! return out;`), as it does with a `const` declared with a view.
//!
//! Not reported: a call that takes `x` and returns something else
//! (`return parse(x.items)`, `return gpa.dupe(u8, x.items)`), or hands it
//! over (`toOwnedSlice`); a length or an element read out of it; an
//! `errdefer`, or a `defer` behind an `if`, which may not free on this path;
//! a `return` after an assignment to `x`, not to an element of it, which
//! leaves it the same memory; and a method whose result can hold no
//! pointer, a number, `void` or a struct of these (#489).
//!
//! The same memory read on a loop's next turn (#356): `x.reset(mode)`, an
//! arena's reset, in the body of a `for` or a `while` that walks memory of
//! `x`:
//!
//!     const a = arena.allocator();
//!     for (try words(a)) |w| {
//!         use(w);
//!         _ = arena.reset(.retain_capacity);
//!     }
//!
//! The reset frees the slice the loop walks, so every turn after it reads
//! freed memory. What the loop walks is a `for` input, or a local a
//! `while`'s condition reads through (`it.next()`, `all.len`), that is a
//! call handed `x`'s allocator (`x.allocator()`, or a local declared with
//! it), a local made by one or built with one before the loop
//! (`try list.append(a, w)`), or a slice, field or view method of one.
//! Not reported: a reset of another arena; a loop over memory nothing here
//! ties to the arena; a reset followed in a block around it by a `return`
//! or a `break` out of the loop; one in the loop's `else`, or under an
//! `errdefer`; and a `reset` of no argument or several.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");
const escape = @import("escape.zig");
const expect = @import("expect.zig");
const grow = @import("grow.zig");
const refill = @import("refill.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");

/// Appends a finding for every `return` of what a `defer` before it in its
/// block frees, and for every reset of an arena in a loop over its memory.
/// Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: types.Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    try checkReturns(arena, t, findings);
    // Most files reset nothing: look before reading a node.
    if (std.mem.find(u8, tree.source, ".reset(") != null) try checkResets(arena, t, findings);
}

/// Appends a finding for every `return` of what a `defer` before it in its
/// block frees.
fn checkReturns(arena: Allocator, t: types.Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    for (0..tree.nodes.len) |i| {
        const block: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, block) orelse continue;
        var uses: std.StringHashMapUnmanaged(Uses) = .empty;
        for (statements, 0..) |statement, at| {
            if (tree.nodeTag(statement) != .@"defer") continue;
            var deferred = tree.nodeData(statement).node;
            // `defer { list.deinit(gpa); }` frees as well.
            var inner: [2]Node.Index = undefined;
            if (tree.blockStatements(&inner, deferred)) |one| {
                if (one.len != 1) continue;
                deferred = one[0];
            }
            const call, const operand = refill.releaseCall(t, deferred) orelse continue;
            if (!syntax.isPlace(tree, operand)) continue;
            const root = tree.tokenSlice(tree.firstToken(operand));
            const of = try uses.getOrPut(arena, root);
            if (!of.found_existing) of.value_ptr.* = try .in(arena, t, statements, root);
            const freeing: Freeing = .{ .t = t, .call = call, .operand = operand, .rest = statements[at + 1 ..], .uses = of.value_ptr };
            try freeing.check(arena, findings);
        }
    }
}

/// A `defer` that frees `operand`, `call`, and the statements after it in
/// its block.
const Freeing = struct {
    t: types.Types,
    call: Node.Index,
    operand: Node.Index,
    rest: []const Node.Index,
    /// What the block does with the name `operand` is reached through.
    uses: *const Uses,

    /// Appends a finding for every `return` of what the `defer` frees.
    fn check(f: Freeing, arena: Allocator, findings: *std.ArrayList(Finding)) Allocator.Error!void {
        const tree = f.t.tree;
        const name = tree.getNodeSource(f.operand);
        // A `return` after `x` is given something else frees that, not
        // what it returns.
        const until = f.renewedAt();
        for (try f.returns(arena)) |node| {
            if (tree.nodeMainToken(node) > until) continue;
            const value = tree.nodeData(node).opt_node.unwrap() orelse continue;
            var views: std.ArrayList(View) = .empty;
            const scope: Scope = .{ .rest = f.rest, .at = tree.nodeMainToken(node), .types = f.t };
            try viewsOf(arena, tree, value, name, scope, "", &views);
            for (views.items) |view| try findings.append(arena, try findingOf(arena, scope.types, view, name, f.call));
        }
    }

    /// Each `return` after the `defer` of something that names what is
    /// freed, or a local that something naming it is declared with or
    /// stored in a field of.
    fn returns(f: Freeing, arena: Allocator) Allocator.Error![]const Node.Index {
        const tree = f.t.tree;
        const armed = tree.nodeMainToken(f.call);
        var found: std.array_hash_map.Auto(Node.Index, void) = .empty;
        for (f.uses.returns) |node| if (tree.nodeMainToken(node) > armed) try found.put(arena, node, {});
        for (f.uses.holders) |holder| {
            if (holder.at < armed) continue;
            for (holder.returns) |node| if (tree.nodeMainToken(node) > armed) try found.put(arena, node, {});
        }
        return found.keys();
    }

    /// Where something after the `defer` first gives what it frees a new
    /// value, as `renews` reads one, or past every token when nothing does.
    fn renewedAt(f: Freeing) Ast.TokenIndex {
        const tree = f.t.tree;
        const by_deinit = refill.deinits(tree, f.call, f.operand);
        for (f.uses.stores) |store| {
            if (store.at > tree.nodeMainToken(f.call) and renews(tree, store.place, f.operand, by_deinit)) return store.at;
        }
        return std.math.maxInt(Ast.TokenIndex);
    }
};

/// What a block does with a name, outside a `defer`: read once for every
/// `defer` in the block that frees something reached through it.
const Uses = struct {
    /// Each `return` of something that names it.
    returns: []const Node.Index,
    /// The locals something that names it is declared with or stored in a
    /// field of, from the token `at` on, and what returns each.
    holders: []const Holder,
    /// The places stored to in a statement that names it, in source order.
    stores: []const Stored,

    const Holder = struct { at: Ast.TokenIndex, returns: []const Node.Index };

    const Stored = struct {
        place: Node.Index,
        at: Ast.TokenIndex,

        fn before(_: void, a: Stored, b: Stored) bool {
            return a.at < b.at;
        }
    };

    fn in(arena: Allocator, t: types.Types, statements: []const Node.Index, root: []const u8) Allocator.Error!Uses {
        const tree = t.tree;
        var returned: std.ArrayList(Node.Index) = .empty;
        var holding: std.array_hash_map.String(Ast.TokenIndex) = .empty;
        var stored: std.ArrayList(Stored) = .empty;
        var nodes = t.naming(statements, root, .no_defers);
        while (nodes.next()) |node| {
            const at = tree.nodeMainToken(node);
            if (tree.nodeTag(node) == .@"return") try returned.append(arena, node);
            if (tree.fullVarDecl(node)) |decl| {
                const init = decl.ast.init_node.unwrap() orelse continue;
                // The last: what it holds before a `defer` it may hold no
                // more after it.
                if (t.mentions(init, root)) try holding.put(arena, tree.tokenSlice(decl.ast.mut_token + 1), at);
            }
            var stores = syntax.stores(tree, node);
            while (stores.next()) |store| {
                try stored.append(arena, .{ .place = store.place, .at = at });
                if (tree.nodeTag(store.place) != .field_access) continue;
                if (t.mentions(store.value orelse continue, root)) try holding.put(arena, tree.tokenSlice(tree.firstToken(store.place)), at);
            }
        }
        std.mem.sortUnstable(Stored, stored.items, {}, Stored.before);
        return .{ .returns = returned.items, .holders = try holdersOf(arena, t, statements, holding), .stores = stored.items };
    }

    /// Those of `holding`, each a local and where it is given what it
    /// holds, that a `return` names.
    fn holdersOf(arena: Allocator, t: types.Types, statements: []const Node.Index, holding: std.array_hash_map.String(Ast.TokenIndex)) Allocator.Error![]const Holder {
        var holders: std.ArrayList(Holder) = .empty;
        for (holding.keys(), holding.values()) |local, at| {
            var of: std.ArrayList(Node.Index) = .empty;
            var nodes = t.naming(statements, local, .no_defers);
            while (nodes.next()) |node| if (t.tree.nodeTag(node) == .@"return") try of.append(arena, node);
            if (of.items.len > 0) try holders.append(arena, .{ .at = at, .returns = of.items });
        }
        return holders.items;
    }
};

/// Appends a finding for every `x.reset(mode)` in the body of a loop that
/// walks memory allocated from `x` (#356).
fn checkResets(arena: Allocator, t: types.Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    for (0..tree.nodes.len) |i| {
        const call: Node.Index = @fromBackingInt(@intCast(i));
        const place = resetOf(tree, call) orelse continue;
        const resets: Resets = .{ .tree = tree, .t = t, .place = tree.getNodeSource(place) };
        const operand = resets.walked(call) orelse continue;
        const at = report.location(tree.source, tree.tokenStart(tree.firstToken(operand)));
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.firstToken(resets.statementOf(call))),
            .hint = hint_reset,
            .detail = .{ .freed = .{
                .returned = tree.getNodeSource(operand),
                .release = tree.getNodeSource(call),
                .arena = resets.place,
                .line = at.line + 1,
            } },
        });
    }
}

/// The arena `node` resets, when it is `x.reset(mode)` with `x` a name or
/// a field of one: `ArenaAllocator.reset` takes the one argument.
fn resetOf(tree: *const Ast, node: Node.Index) ?Node.Index {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return null;
    if (call.ast.params.len != 1 or tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
    if (!std.mem.eql(u8, tree.tokenSlice(method), "reset") or !syntax.isPlace(tree, receiver)) return null;
    return receiver;
}

/// A reset of the arena `place`, as written, and what ties a loop around
/// it to that arena's memory (#356).
const Resets = struct {
    tree: *const Ast,
    t: types.Types,
    place: []const u8,

    /// What the innermost loop around `call` walks that is memory of the
    /// arena, when `call` is in its body and a path leads from it to the
    /// loop's next turn.
    fn walked(r: Resets, call: Node.Index) ?Node.Index {
        const tree = r.tree;
        var child = call;
        var up = r.t.parents[@backingInt(call)].unwrap();
        while (up) |parent| : ({
            child = parent;
            up = r.t.parents[@backingInt(parent)].unwrap();
        }) {
            if (children.isNested(tree.nodeTag(parent))) return null;
            switch (tree.nodeTag(parent)) {
                // An `errdefer` runs as the function leaves.
                .test_decl, .@"errdefer" => return null,
                .while_simple, .while_cont, .@"while", .for_simple, .@"for" => {
                    if (!grow.isBody(tree, parent, child)) continue;
                    const operand = r.operandOf(parent) orelse continue;
                    if (!r.leaves(call, parent)) return operand;
                },
                else => {},
            }
        }
        return null;
    }

    /// The statement to report `call` at: `_ = arena.reset(...)` whole.
    fn statementOf(r: Resets, call: Node.Index) Node.Index {
        const parent = r.t.parents[@backingInt(call)].unwrap() orelse return call;
        return if (r.tree.nodeTag(parent) == .assign) parent else call;
    }

    /// Whether every path from `call` leaves `loop` before its next turn:
    /// a `return`, or a `break` out of the loop, is a later statement of a
    /// block around the call.
    fn leaves(r: Resets, call: Node.Index, loop: Node.Index) bool {
        const tree = r.tree;
        var child = call;
        var up = r.t.parents[@backingInt(call)].unwrap();
        while (up) |parent| : ({
            child = parent;
            up = r.t.parents[@backingInt(parent)].unwrap();
        }) {
            if (parent == loop) return false;
            var buffer: [2]Node.Index = undefined;
            const statements = tree.blockStatements(&buffer, parent) orelse continue;
            const at = std.mem.findScalar(Node.Index, statements, child) orelse continue;
            for (statements[at + 1 ..]) |later| switch (tree.nodeTag(later)) {
                .@"return" => return true,
                .@"break" => {
                    const target = grow.jumpTarget(tree, r.t.parents, later) orelse continue;
                    if (grow.inside(r.t.parents, loop, target)) return true;
                },
                else => {},
            };
        }
        return false;
    }

    /// What `loop` walks that is memory of the arena: an input of a `for`,
    /// or a local a `while`'s condition reads through (`it.next()`,
    /// `words.len`, `words[i]`).
    fn operandOf(r: Resets, loop: Node.Index) ?Node.Index {
        const tree = r.tree;
        if (tree.fullFor(loop)) |full| {
            for (full.ast.inputs) |input| {
                if (r.fromArena(input, 0)) return input;
            }
            return null;
        }
        const condition = tree.fullWhile(loop).?.ast.cond_expr;
        const first = tree.firstToken(condition);
        const last = tree.lastToken(condition);
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            if (tree.nodeTag(node) != .identifier) continue;
            const token = tree.nodeMainToken(node);
            if (token < first or token > last or !r.readThrough(node)) continue;
            if (r.fromArena(node, 0)) return node;
        }
        return null;
    }

    /// Whether `name`, an identifier, is what a field or an element is
    /// read from, or a method called on: `name.len`, `name[i]`.
    fn readThrough(r: Resets, name: Node.Index) bool {
        const tree = r.tree;
        const parent = r.t.parents[@backingInt(name)].unwrap() orelse return false;
        return switch (tree.nodeTag(parent)) {
            .field_access => true,
            .array_access => tree.nodeData(parent).node_and_node[0] == name,
            else => false,
        };
    }

    /// Whether `node` is memory allocated from the arena, or a view of
    /// some: a call handed the arena's allocator (`try words(a)`,
    /// `a.alloc(u8, n)`), a local made by one or built with one before the
    /// loop (`try list.append(a, x)`), or a slice, a field or a view
    /// method (`map.keys()`) of one.
    fn fromArena(r: Resets, node: Node.Index, depth: u8) bool {
        const tree = r.tree;
        if (depth > 6) return false;
        switch (tree.nodeTag(node)) {
            .grouped_expression, .field_access => return r.fromArena(tree.nodeData(node).node_and_token[0], depth + 1),
            .@"try", .address_of => return r.fromArena(tree.nodeData(node).node, depth + 1),
            .@"catch", .@"orelse", .array_access => return r.fromArena(tree.nodeData(node).node_and_node[0], depth + 1),
            .slice_open, .slice, .slice_sentinel => return r.fromArena(tree.fullSlice(node).?.ast.sliced, depth + 1),
            .identifier => {
                const init = r.t.localInit(node) orelse return false;
                return r.fromArena(init, depth + 1) or r.builtWith(node, init);
            },
            else => {},
        }
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse return false;
        if (r.takesAllocator(call)) return true;
        if (call.ast.params.len != 0 or tree.nodeTag(call.ast.fn_expr) != .field_access) return false;
        return r.fromArena(tree.nodeData(call.ast.fn_expr).node_and_token[0], depth + 1);
    }

    /// Whether a method called on the local `use` names, between its
    /// declaration (with `init`) and `use`, is handed the arena's
    /// allocator: `try list.append(a, x)`.
    fn builtWith(r: Resets, use: Node.Index, init: Node.Index) bool {
        const tree = r.tree;
        const name = tree.tokenSlice(tree.nodeMainToken(use));
        const from = tree.firstToken(init);
        const to = tree.nodeMainToken(use);
        for (0..tree.nodes.len) |i| {
            var buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&buffer, @fromBackingInt(@intCast(i))) orelse continue;
            if (tree.nodeTag(call.ast.fn_expr) != .field_access) continue;
            const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
            if (method <= from or method >= to or !syntax.isName(tree, receiver, name)) continue;
            if (r.takesAllocator(call)) return true;
        }
        return false;
    }

    /// Whether `call` is a method of the arena's allocator (`a.dupe(...)`)
    /// or has it as an argument (`words(a)`).
    fn takesAllocator(r: Resets, call: Ast.full.Call) bool {
        const tree = r.tree;
        if (tree.nodeTag(call.ast.fn_expr) == .field_access and r.allocatorOf(tree.nodeData(call.ast.fn_expr).node_and_token[0], 0)) return true;
        for (call.ast.params) |param| {
            if (r.allocatorOf(param, 0)) return true;
        }
        return false;
    }

    /// Whether `node` is the arena's allocator: `arena.allocator()`, or a
    /// local declared with it (`const a = arena.allocator();`).
    fn allocatorOf(r: Resets, node: Node.Index, depth: u8) bool {
        const tree = r.tree;
        if (tree.nodeTag(node) == .identifier) {
            if (depth > 0) return false;
            return r.allocatorOf(r.t.localInit(node) orelse return false, depth + 1);
        }
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse return false;
        if (call.ast.params.len != 0 or tree.nodeTag(call.ast.fn_expr) != .field_access) return false;
        const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
        return std.mem.eql(u8, tree.tokenSlice(method), "allocator") and isName(tree, receiver, r.place);
    }
};

const hint_reset = "allocate what the loop walks from another arena, one that lives as long as the loop, and reset only the arena that holds what each turn makes";
const hint_deinit = "hand the memory over instead: return what `toOwnedSlice` gives, which empties it so the defer frees nothing, or make the defer an errdefer";
const hint_free = "make the defer an errdefer, so it frees only when the function fails and the caller owns what it returns";
const hint_borrow = "pass `.allocate = .alloc_always`, so every string is copied into the parsed value's own memory, or keep the input alive as long as the value";
const hint_owned = "copy it with the caller's allocator before the defer runs (`gpa.dupe`), or make the defer an errdefer and hand the value over";

/// A view `viewsOf` finds, the `const` or local that holds it until the
/// `return` when one does (`const parsed = ...; return parsed;`), and,
/// for a method's result, what ties it to the value freed.
const View = struct { node: Node.Index, through: []const u8, owner: []const u8 = "" };

/// Where a name a `return` gives is looked up: the nodes after the
/// `defer`, and the `return`'s token, which its `const` comes before; and
/// the file's types.
const Scope = struct { rest: []const Node.Index, at: Ast.TokenIndex, types: types.Types };

/// The finding for `view`, returned while `call` frees `name`.
fn findingOf(arena: Allocator, t: types.Types, view: View, name: []const u8, call: Node.Index) Allocator.Error!Finding {
    const tree = t.tree;
    const offset = tree.tokenStart(tree.firstToken(view.node));
    const release = tree.getNodeSource(call);
    if (borrows(t, view.node, name)) |input| {
        var buffer: [1]Node.Index = undefined;
        const parse = tree.fullCall(&buffer, view.node).?;
        return .{ .offset = offset, .hint = hint_borrow, .detail = .{ .freed = .{
            .returned = try arena.print("{s}(...)", .{tree.getNodeSource(parse.ast.fn_expr)}),
            .release = release,
            .through = view.through,
            .borrowed = tree.getNodeSource(input),
        } } };
    }
    const hint = if (view.owner.len != 0) hint_owned else if (refill.isDeinit(tree, call)) hint_deinit else hint_free;
    return .{ .offset = offset, .hint = hint, .detail = .{ .freed = .{
        .returned = tree.getNodeSource(view.node),
        .release = release,
        .through = view.through,
        .owner = view.owner,
    } } };
}

/// Appends the parts of `value`, a returned value, that are a view of the
/// memory `name` holds: `name` itself, `name.items`, a slice of either and
/// the rest the file comment lists. `through` is the `const` that holds
/// `value`, or empty.
fn viewsOf(arena: Allocator, tree: *const Ast, value: Node.Index, name: []const u8, scope: Scope, through: []const u8, out: *std.ArrayList(View)) Allocator.Error!void {
    if (isView(tree, value, name) or borrows(scope.types, value, name) != null) return out.append(arena, .{ .node = value, .through = through });
    if (try ownedResult(arena, tree, scope, value, name)) |owner| return out.append(arena, .{ .node = value, .through = through, .owner = owner });
    switch (tree.nodeTag(value)) {
        .grouped_expression => return viewsOf(arena, tree, tree.nodeData(value).node_and_token[0], name, scope, through, out),
        .@"try" => return viewsOf(arena, tree, tree.nodeData(value).node, name, scope, through, out),
        .@"catch", .@"orelse" => {
            const lhs, const rhs = tree.nodeData(value).node_and_node;
            try viewsOf(arena, tree, lhs, name, scope, through, out);
            return viewsOf(arena, tree, rhs, name, scope, through, out);
        },
        // One local deep, after the defer: a `const` declared with it
        // (`return parsed;`), or a store into a field of it
        // (`out.status = try call.finish(); return out;`, #266).
        .identifier => if (through.len == 0) try localViews(arena, tree, tree.tokenSlice(tree.nodeMainToken(value)), name, scope, out),
        .if_simple, .@"if" => {
            const full = tree.fullIf(value).?;
            try viewsOf(arena, tree, full.ast.then_expr, name, scope, through, out);
            if (full.ast.else_expr.unwrap()) |e| try viewsOf(arena, tree, e, name, scope, through, out);
            return;
        },
        .@"switch", .switch_comma => {
            const full = tree.fullSwitch(value).?;
            for (full.ast.cases) |case| try viewsOf(arena, tree, tree.fullSwitchCase(case).?.ast.target_expr, name, scope, through, out);
            return;
        },
        else => return partsOf(arena, tree, value, name, scope, through, out),
    }
}

/// For `viewsOf`, the views a `return` of the local `local` gives: what
/// the `const` declaring it after the defer holds, and what is stored into
/// a field of it before the `return`.
fn localViews(arena: Allocator, tree: *const Ast, local: []const u8, name: []const u8, scope: Scope, out: *std.ArrayList(View)) Allocator.Error!void {
    var nodes = scope.types.naming(scope.rest, local, .no_defers);
    if (lastConst(tree, nodes, local, scope.at)) |init| try viewsOf(arena, tree, init, name, scope, local, out);
    while (nodes.next()) |node| {
        if (tree.nodeMainToken(node) > scope.at) continue;
        var stores = syntax.stores(tree, node);
        while (stores.next()) |store| {
            if (tree.nodeTag(store.place) != .field_access) continue;
            if (!syntax.isName(tree, tree.nodeData(store.place).node_and_token[0], local)) continue;
            try viewsOf(arena, tree, store.value orelse continue, name, scope, local, out);
        }
    }
}

/// What ties `node`'s value to the memory `name` holds, when `node` is a
/// call of a method of the file's own on `name` whose result is the
/// receiver's (#266): its doc comment says so (`ownedDoc`), or it returns
/// memory from an arena that is a field of the receiver, which the
/// receiver's `deinit` frees. For the message.
fn ownedResult(arena: Allocator, tree: *const Ast, scope: Scope, node: Node.Index, name: []const u8) Allocator.Error!?[]const u8 {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return null;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    const receiver, const method_token = tree.nodeData(call.ast.fn_expr).node_and_token;
    if (!isName(tree, receiver, name)) return null;
    const t = scope.types;
    const fn_decl, const by_method = t.callee(call.ast.fn_expr) orelse return null;
    if (by_method != 1) return null;
    // A number or a bool is no part of it, whatever the doc comment says.
    if (types.returned(tree, fn_decl)) |of| if (t.holdsNoPointer(of, 0)) return null;
    const method = tree.tokenSlice(method_token);
    if (try grow.docComment(arena, tree, fn_decl)) |doc| {
        if (ownedDoc(doc)) return try arena.print("`{s}`'s doc comment ties to `{s}`", .{ method, name });
    }
    const field = arenaField(t, fn_decl) orelse return null;
    return try arena.print("`{s}` allocates from `{s}.{s}`", .{ method, name, field });
}

/// Whether a doc comment, lowercased, says what the function returns is
/// the value's own, gone when it is: as `grow` reads a promise
/// (`valid until deinit`, `for the life of`), or `gone at`, `owned by`,
/// `freed by`, `freed at` or `freed when`.
fn ownedDoc(doc: []const u8) bool {
    if (grow.promisesToKeep(doc)) return true;
    for ([_][]const u8{ "gone at", "owned by", "freed by", "freed at", "freed when" }) |phrase| {
        if (std.mem.find(u8, doc, phrase) != null) return true;
    }
    return false;
}

/// The field of its receiver that `fn_decl`, a method, returns memory
/// from: an allocator it makes of the field (`c.arena.allocator().dupe(u8,
/// s)`), when the type's own `deinit` releases that field
/// (`c.arena.deinit()`).
fn arenaField(t: types.Types, fn_decl: Node.Index) ?[]const u8 {
    const tree = t.tree;
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
    var params = proto.iterate(tree);
    const self = tree.tokenSlice((params.next() orelse return null).name_token orelse return null);
    const container = t.enclosingContainer(fn_decl) orelse return null;
    const deinit = types.memberFn(tree, container, "deinit") orelse return null;
    var nodes = t.within(tree.nodeData(fn_decl).node_and_node[1], .no_defers);
    while (nodes.next()) |node| {
        if (tree.nodeTag(node) != .@"return") continue;
        var value = tree.nodeData(node).opt_node.unwrap() orelse continue;
        if (tree.nodeTag(value) == .@"try") value = tree.nodeData(value).node;
        const field = allocatedFrom(tree, value, self) orelse continue;
        if (releasesField(t, deinit, field)) return field;
    }
    return null;
}

/// The field of `self` that `value` allocates from:
/// `self.field.allocator().method(...)`.
fn allocatedFrom(tree: *const Ast, value: Node.Index, self: []const u8) ?[]const u8 {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, value) orelse return null;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    const made = tree.nodeData(call.ast.fn_expr).node_and_token[0];
    var inner: [1]Node.Index = undefined;
    const get = tree.fullCall(&inner, made) orelse return null;
    if (get.ast.params.len != 0 or tree.nodeTag(get.ast.fn_expr) != .field_access) return null;
    const holder, const getter = tree.nodeData(get.ast.fn_expr).node_and_token;
    if (!std.mem.eql(u8, tree.tokenSlice(getter), "allocator") or tree.nodeTag(holder) != .field_access) return null;
    const root, const field = tree.nodeData(holder).node_and_token;
    if (!syntax.isName(tree, root, self)) return null;
    return tree.tokenSlice(field);
}

/// Whether `deinit`'s body releases `field` of its receiver: a statement,
/// or the one statement of a `defer`, `x.field.deinit()`.
fn releasesField(t: types.Types, deinit: Node.Index, field: []const u8) bool {
    const tree = t.tree;
    var block: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&block, tree.nodeData(deinit).node_and_node[1]) orelse return false;
    for (statements) |statement| {
        var s = statement;
        if (tree.nodeTag(s) == .@"defer") s = tree.nodeData(s).node;
        _, const operand = refill.releaseCall(t, s) orelse continue;
        if (tree.nodeTag(operand) != .field_access) continue;
        if (std.mem.eql(u8, tree.tokenSlice(tree.nodeData(operand).node_and_token[1]), field)) return true;
    }
    return false;
}

/// Appends the views among the fields or elements of `value`, an
/// initializer, as `viewsOf` does.
fn partsOf(arena: Allocator, tree: *const Ast, value: Node.Index, name: []const u8, scope: Scope, through: []const u8, out: *std.ArrayList(View)) Allocator.Error!void {
    var buffer: [2]Node.Index = undefined;
    if (tree.fullStructInit(&buffer, value)) |init| {
        for (init.ast.fields) |field| try viewsOf(arena, tree, field, name, scope, through, out);
    } else if (tree.fullArrayInit(&buffer, value)) |init| {
        for (init.ast.elements) |element| try viewsOf(arena, tree, element, name, scope, through, out);
    }
}

/// The input of `node` when it is a `std.json.parseFromSlice` or
/// `parseFromSliceLeaky` call on a view of `name` whose value can hold a
/// string, with options that leave its strings pointing into the input.
fn borrows(t: types.Types, node: Node.Index, name: []const u8) ?Node.Index {
    const tree = t.tree;
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return null;
    if (call.ast.params.len != 4 or tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
    const text = tree.tokenSlice(method);
    if (!std.mem.eql(u8, text, "parseFromSlice") and !std.mem.eql(u8, text, "parseFromSliceLeaky")) return null;
    const namespace = switch (tree.nodeTag(receiver)) {
        .identifier => tree.nodeMainToken(receiver),
        .field_access => tree.nodeData(receiver).node_and_token[1],
        else => return null,
    };
    if (!std.mem.eql(u8, tree.tokenSlice(namespace), "json")) return null;
    const of_type, _, const input, const options = call.ast.params[0..4].*;
    // `u32` or `bool` holds no string to point anywhere.
    if (tree.nodeTag(of_type) == .identifier and std.zig.primitives.isPrimitive(tree.tokenSlice(tree.nodeMainToken(of_type)))) return null;
    if (!isView(tree, input, name) or !borrowing(t, options)) return null;
    return input;
}

/// Whether `options`, a call's `std.json.ParseOptions`, are written
/// out with `.allocate` left at `.alloc_if_needed`: an initializer, or a
/// `const` the function declares with one.
fn borrowing(t: types.Types, options: Node.Index) bool {
    const tree = t.tree;
    const init = if (tree.nodeTag(options) == .identifier) t.localConst(options) orelse return false else options;
    var buffer: [2]Node.Index = undefined;
    const full = tree.fullStructInit(&buffer, init) orelse return false;
    for (full.ast.fields) |field| {
        if (!std.mem.eql(u8, tree.tokenSlice(tree.firstToken(field) - 2), "allocate")) continue;
        return tree.nodeTag(field) == .enum_literal and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(field)), "alloc_if_needed");
    }
    return true;
}

/// The value of the last `const name` declared among `nodes`, before the
/// token `to`.
fn lastConst(tree: *const Ast, nodes: types.Naming, name: []const u8, to: Ast.TokenIndex) ?Node.Index {
    var found: ?Node.Index = null;
    var found_at: Ast.TokenIndex = 0;
    var among = nodes;
    while (among.next()) |node| {
        const decl = tree.fullVarDecl(node) orelse continue;
        const at = decl.ast.mut_token;
        if (at <= found_at or at >= to) continue;
        if (!std.mem.eql(u8, tree.tokenSlice(at), "const") or !std.mem.eql(u8, tree.tokenSlice(at + 1), name)) continue;
        found = decl.ast.init_node.unwrap() orelse continue;
        found_at = at;
    }
    return found;
}

/// Whether `node` reaches the memory `name` holds, as `viewsOf` says.
fn isView(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    switch (tree.nodeTag(node)) {
        .identifier => return isName(tree, node, name),
        .grouped_expression => return isView(tree, tree.nodeData(node).node_and_token[0], name),
        .field_access => {
            if (isName(tree, node, name)) return true;
            const receiver, const field = tree.nodeData(node).node_and_token;
            const text = tree.tokenSlice(field);
            if (std.mem.eql(u8, text, "ptr")) return isView(tree, receiver, name);
            return std.mem.eql(u8, text, "items") and isName(tree, receiver, name);
        },
        .slice_open, .slice, .slice_sentinel => return isView(tree, tree.fullSlice(node).?.ast.sliced, name),
        // `&x.items[0]`, but not `&x`, a local's own address, which is
        // escape's to judge.
        .address_of => {
            const operand = tree.nodeData(node).node;
            if (tree.nodeTag(operand) != .array_access) return false;
            return isView(tree, tree.nodeData(operand).node_and_node[0], name);
        },
        .builtin_call_two, .builtin_call_two_comma => {
            const builtin = tree.tokenSlice(tree.nodeMainToken(node));
            var buffer: [2]Node.Index = undefined;
            const params = tree.builtinCallParams(&buffer, node).?;
            if (params.len != 1) return false;
            for ([_][]const u8{ "@ptrCast", "@alignCast", "@constCast" }) |cast| {
                if (std.mem.eql(u8, builtin, cast)) return isView(tree, params[0], name);
            }
            return false;
        },
        else => {},
    }
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return false;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return false;
    const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
    const text = tree.tokenSlice(method);
    // `aw.written()`, `map.keys()`: the memory itself, by a method.
    for ([_][]const u8{ "written", "getWritten", "keys", "values", "slice" }) |view| {
        if (std.mem.eql(u8, text, view) and call.ast.params.len == 0) return isName(tree, receiver, name);
    }
    // `std.mem.trim(u8, x.items, " ")`: part of an argument.
    const view = escape.std_view_fns.get(text) orelse return false;
    const namespace = switch (tree.nodeTag(receiver)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(receiver)),
        .field_access => tree.tokenSlice(tree.nodeData(receiver).node_and_token[1]),
        else => return false,
    };
    if (!std.mem.eql(u8, namespace, view.namespace) or view.argument >= call.ast.params.len) return false;
    return isView(tree, call.ast.params[view.argument], name);
}

/// Whether `node` is `name` as written, `name` being a name or a field of
/// one.
fn isName(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    return syntax.isPlace(tree, node) and std.mem.eql(u8, tree.getNodeSource(node), name);
}

/// Whether a store to `target` gives `operand`, what the `defer` frees,
/// something new: it is that, or what holds it (`self` for `self.buf`),
/// or, when a `deinit` frees it, a field of it, which that reads. Not an
/// element, nor what a pointer freed itself points at: `buf[0] = 'a'`
/// writes to the memory `buf` still is (#489).
fn renews(tree: *const Ast, target: Node.Index, operand: Node.Index, by_deinit: bool) bool {
    const first = tree.firstToken(target);
    const rest = first + tree.lastToken(operand) + 1 - tree.firstToken(operand);
    if (tree.lastToken(target) < rest) return syntax.covers(tree, target, operand);
    if (!by_deinit or !syntax.overlaps(tree, target, operand)) return false;
    for (rest..tree.lastToken(target) + 1) |token| if (tree.tokenTag(@intCast(token)) == .l_bracket) return false;
    return true;
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col returned <- release`, then `(errdefer)` for the hint that
/// says only to make the defer one, in source order. `as name` follows
/// what a `const` holds until the `return`, and `from input` a parse.
fn expectFreed(source: [:0]const u8, expected: []const u8) !void {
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
        const f = finding.detail.freed;
        if (f.arena.len != 0) {
            try out.writer.print("{d}:{d} {s} in a loop over {s} (line {d})\n", .{ loc.line + 1, loc.column + 1, f.release, f.returned, f.line });
            continue;
        }
        const errdefer_only = std.mem.eql(u8, finding.hint, hint_free);
        try out.writer.print("{d}:{d} {s}", .{ loc.line + 1, loc.column + 1, f.returned });
        if (f.through.len != 0) try out.writer.print(" as {s}", .{f.through});
        if (f.borrowed.len != 0) try out.writer.print(" from {s}", .{f.borrowed});
        try out.writer.print(" <- {s}{s}\n", .{ f.release, if (errdefer_only) " (errdefer)" else "" });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a function returns what its own defer frees (#54)" {
    try expectFreed(
        \\fn joined(gpa: Allocator, a: []const u8) ![]const u8 { var list: List = .empty; defer list.deinit(gpa); try list.appendSlice(gpa, a); return list.items; }
        \\fn freedBuf(gpa: Allocator) ![]u8 { const buf = try gpa.alloc(u8, 8); defer gpa.free(buf); fill(buf); return buf[0..4]; }
        \\fn whole(gpa: Allocator) !List { var list: List = .empty; defer list.deinit(gpa); try list.append(gpa, 1); return list; }
        \\fn trimmed(gpa: Allocator) ![]const u8 { var list: List = .empty; defer { list.deinit(gpa); } try fill(&list); return std.mem.trim(u8, list.items, " "); }
        \\fn written(gpa: Allocator) ![]const u8 { var aw: Allocating = .init(gpa); defer aw.deinit(); try aw.writer.writeAll("x"); return aw.written(); }
        \\fn held(gpa: Allocator) !Result { var list: List = .empty; defer list.deinit(gpa); try fill(&list); return .{ .rows = list.items, .count = list.items.len }; }
        \\fn branch(gpa: Allocator, ok: bool) ![]const u8 { var list: List = .empty; defer list.deinit(gpa); if (ok) { try fill(&list); return if (list.items.len > 0) list.items[1..] else &.{}; } return ""; }
        \\fn first(gpa: Allocator) !*u8 { var list: List = .empty; defer list.deinit(gpa); try fill(&list); return &list.items[0]; }
        \\fn raw(gpa: Allocator) ![*]u8 { const p = try gpa.create([4]u8); defer gpa.destroy(p); return @ptrCast(p); }
        \\fn field(self: *Self, gpa: Allocator) []u8 { defer self.list.deinit(gpa); return self.list.items; }
    ,
        \\1:142 list.items <- list.deinit(gpa)
        \\2:110 buf[0..4] <- gpa.free(buf) (errdefer)
        \\3:115 list <- list.deinit(gpa)
        \\4:119 std.mem.trim(u8, list.items, " ") <- list.deinit(gpa)
        \\5:130 aw.written() <- aw.deinit()
        \\6:119 list.items <- list.deinit(gpa)
        \\7:158 list.items[1..] <- list.deinit(gpa)
        \\8:106 &list.items[0] <- list.deinit(gpa)
        \\9:95 @ptrCast(p) <- gpa.destroy(p) (errdefer)
        \\10:82 self.list.items <- self.list.deinit(gpa)
        \\
    );
}

test "a value its own free frees, not the allocator that is handed (#521)" {
    try expectFreed(
        \\fn thing(gpa: Allocator) !Thing { const pair = try Pair.make(gpa); defer pair.free(gpa); try use(pair); return .{ .gpa = gpa }; }
        \\fn whole(gpa: Allocator) !Pair { const pair = try Pair.make(gpa); defer pair.free(gpa); try use(pair); return pair; }
    , "2:111 pair <- pair.free(gpa) (errdefer)\n");
}

test "not reported: handed over, copied, read, an errdefer, a guarded defer, assigned first" {
    try expectFreed(
        \\fn owned(gpa: Allocator) ![]u8 { var list: List = .empty; defer list.deinit(gpa); try fill(&list); return list.toOwnedSlice(gpa); }
        \\fn copied(gpa: Allocator) ![]u8 { var list: List = .empty; defer list.deinit(gpa); try fill(&list); return gpa.dupe(u8, list.items); }
        \\fn parsed(gpa: Allocator) !u32 { var list: List = .empty; defer list.deinit(gpa); try fill(&list); return parse(list.items); }
        \\fn counted(gpa: Allocator) !usize { var list: List = .empty; defer list.deinit(gpa); try fill(&list); return list.items.len; }
        \\fn element(gpa: Allocator) !u8 { var list: List = .empty; defer list.deinit(gpa); try fill(&list); return list.items[0]; }
        \\fn failing(gpa: Allocator) ![]u8 { var list: List = .empty; errdefer list.deinit(gpa); try fill(&list); return list.items; }
        \\fn guarded(gpa: Allocator) ![]u8 { var list: List = .empty; var ok = false; defer if (!ok) list.deinit(gpa); try fill(&list); ok = true; return list.items; }
        \\fn assigned(gpa: Allocator, other: []u8) ![]u8 { var buf = try gpa.alloc(u8, 4); defer gpa.free(buf); const kept_buf = buf; buf = other; return kept_buf; }
        \\fn later(gpa: Allocator) ![]u8 { var list: List = .empty; { defer list.deinit(gpa); try fill(&list); } return list.items; }
        \\fn reset(self: *Self, gpa: Allocator) []u8 { defer self.list.deinit(gpa); self.list = .empty; return self.list.items; }
        \\fn other(self: *Self, gpa: Allocator) []u8 { defer self.list.deinit(gpa); return self.lists.items; }
        \\fn nested(gpa: Allocator) void { var list: List = .empty; defer list.deinit(gpa); const S = struct { fn f(l: List) []u8 { return l.items; } }; _ = S; }
        \\fn kept_var(gpa: Allocator, other: []u8) ![]u8 { var list: List = .empty; defer list.deinit(gpa); var items = list.items; items = other; return items; }
    , "");
}

test "what a try, a catch or a const gives (#124)" {
    try expectFreed(
        \\fn printed(gpa: Allocator) ![]u8 { const buf = try gpa.alloc(u8, 8); defer gpa.free(buf); return try std.fmt.bufPrint(buf, "{d}", .{1}); }
        \\fn fallback(gpa: Allocator, ok: ?[]u8) ![]u8 { var list: List = .empty; defer list.deinit(gpa); return ok orelse list.items; }
        \\fn local(gpa: Allocator) ![]u8 { var list: List = .empty; defer list.deinit(gpa); try fill(&list); const items = list.items; return items; }
        \\fn wrapped(gpa: Allocator) !Result { var list: List = .empty; defer list.deinit(gpa); const rows = list.items[1..]; return .{ .rows = rows }; }
    ,
        \\1:102 std.fmt.bufPrint(buf, "{d}", .{1}) <- gpa.free(buf) (errdefer)
        \\2:114 list.items <- list.deinit(gpa)
        \\3:114 list.items as items <- list.deinit(gpa)
        \\4:100 list.items[1..] as rows <- list.deinit(gpa)
        \\
    );
}

test "a std.json value parsed out of what the defer frees (#124)" {
    try expectFreed(
        \\fn load(gpa: Allocator, text: []const u8) !std.json.Parsed(Config) { const json = try gpa.dupe(u8, text); defer gpa.free(json); return std.json.parseFromSlice(Config, gpa, json, .{}); }
        \\fn leaky(arena: Allocator, gpa: Allocator) !Config { const text = try read(gpa); defer gpa.free(text); return try std.json.parseFromSliceLeaky(Config, arena, text, .{ .ignore_unknown_fields = true }); }
        \\fn held(gpa: Allocator) !std.json.Parsed(Config) { var list: List = .empty; defer list.deinit(gpa); try fill(&list); const parsed = try json.parseFromSlice(Config, gpa, list.items, .{}); return parsed; }
        \\fn named(gpa: Allocator, text: []const u8) !std.json.Parsed(Config) { const options: std.json.ParseOptions = .{ .allocate = .alloc_if_needed }; const json = try gpa.dupe(u8, text); defer gpa.free(json); return std.json.parseFromSlice(Config, gpa, json, options) catch |err| return err; }
        \\fn value(gpa: Allocator, text: []const u8) !std.json.Parsed(std.json.Value) { const json = try gpa.dupe(u8, text); defer gpa.free(json); return std.json.parseFromSlice(std.json.Value, gpa, json[1..], .{}); }
    ,
        \\1:136 std.json.parseFromSlice(...) from json <- gpa.free(json)
        \\2:115 std.json.parseFromSliceLeaky(...) from text <- gpa.free(text)
        \\3:137 json.parseFromSlice(...) as parsed from list.items <- list.deinit(gpa)
        \\4:211 std.json.parseFromSlice(...) from json <- gpa.free(json)
        \\5:145 std.json.parseFromSlice(...) from json[1..] <- gpa.free(json)
        \\
    );
}

test "not reported: a json value that copies its strings, or can hold none" {
    try expectFreed(
        \\fn always(gpa: Allocator, text: []const u8) !std.json.Parsed(Config) { const json = try gpa.dupe(u8, text); defer gpa.free(json); return std.json.parseFromSlice(Config, gpa, json, .{ .allocate = .alloc_always }); }
        \\fn named(gpa: Allocator, text: []const u8) !std.json.Parsed(Config) { const options = std.json.ParseOptions{ .allocate = .alloc_always }; const json = try gpa.dupe(u8, text); defer gpa.free(json); return std.json.parseFromSlice(Config, gpa, json, options); }
        \\fn elsewhere(gpa: Allocator) !void { const options: std.json.ParseOptions = .{}; try use(gpa, options); }
        \\fn given(gpa: Allocator, text: []const u8, options: std.json.ParseOptions) !std.json.Parsed(Config) { const json = try gpa.dupe(u8, text); defer gpa.free(json); return std.json.parseFromSlice(Config, gpa, json, options); }
        \\fn number(gpa: Allocator, text: []const u8) !std.json.Parsed(u32) { const json = try gpa.dupe(u8, text); defer gpa.free(json); return std.json.parseFromSlice(u32, gpa, json, .{}); }
        \\fn other(gpa: Allocator, text: []const u8, kept_text: []const u8) !std.json.Parsed(Config) { const json = try gpa.dupe(u8, text); defer gpa.free(json); return std.json.parseFromSlice(Config, gpa, kept_text, .{}); }
        \\fn used(gpa: Allocator, text: []const u8) !u32 { const json = try gpa.dupe(u8, text); defer gpa.free(json); const parsed = try std.json.parseFromSlice(Config, gpa, json, .{}); defer parsed.deinit(); return parsed.value.port; }
        \\fn reader(gpa: Allocator, r: *std.json.Reader) !std.json.Parsed(Config) { var list: List = .empty; defer list.deinit(gpa); return std.json.parseFromTokenSource(Config, gpa, r, .{}); }
    , "");
}

test "a method's result its receiver holds, returned past the defer that frees the receiver (#266)" {
    try expectFreed(
        \\const Call = struct {
        \\    arena: std.heap.ArenaAllocator,
        \\    status: []const u8 = "",
        \\    /// How the call ended. The text is in the call's arena: gone at
        \\    /// `deinit`.
        \\    fn finish(c: *Call) ![]const u8 { return c.status; }
        \\    fn message(c: *Call) ![]const u8 { return c.arena.allocator().dupe(u8, "gone"); }
        \\    /// The headers, valid until `deinit`.
        \\    fn headers(c: *Call) []const u8 { return c.status; }
        \\    fn deinit(c: *Call) void { c.arena.deinit(); }
        \\};
        \\const Result = struct { status: []const u8, code: u32 = 0 };
        \\fn ending(gpa: Allocator) ![]const u8 { var call: Call = .{ .arena = .init(gpa) }; defer call.deinit(); return call.finish(); }
        \\fn arena(gpa: Allocator) ![]const u8 { var call: Call = .{ .arena = .init(gpa) }; defer call.deinit(); return try call.message(); }
        \\fn valid(gpa: Allocator) []const u8 { var call: Call = .{ .arena = .init(gpa) }; defer call.deinit(); return call.headers(); }
        \\fn stored(gpa: Allocator) !Result { var call: Call = .{ .arena = .init(gpa) }; defer call.deinit(); var out: Result = .{ .status = "" }; out.status = try call.finish(); return out; }
        \\fn wrapped(gpa: Allocator) !Result { var call: Call = .{ .arena = .init(gpa) }; defer call.deinit(); return .{ .status = try call.message() }; }
        \\fn items(gpa: Allocator) !Result { var list: std.ArrayList(u8) = .empty; defer list.deinit(gpa); var out: Result = .{ .status = "" }; out.status = list.items; return out; }
        \\fn early(gpa: Allocator, c: bool) !Result { var call: Call = .{ .arena = .init(gpa) }; defer call.deinit(); var out: Result = .{ .status = "" }; if (c) return out; out.status = try call.finish(); return out; }
    ,
        \\13:112 call.finish() <- call.deinit()
        \\14:115 call.message() <- call.deinit()
        \\15:110 call.headers() <- call.deinit()
        \\16:155 call.finish() as out <- call.deinit()
        \\17:126 call.message() <- call.deinit()
        \\18:148 list.items as out <- list.deinit(gpa)
        \\19:182 call.finish() as out <- call.deinit()
        \\
    );
}

test "not reported: a method's result copied, said nothing of, an errdefer, a receiver not freed, a field the deinit leaves" {
    try expectFreed(
        \\const Call = struct {
        \\    arena: std.heap.ArenaAllocator,
        \\    pool: std.heap.ArenaAllocator,
        \\    status: []const u8 = "",
        \\    /// The text is in the call's arena: gone at `deinit`.
        \\    fn finish(c: *Call) []const u8 { return c.status; }
        \\    /// The call's numeric code.
        \\    fn code(c: *Call) u32 { _ = c; return 3; }
        \\    /// The call's verb, in capitals.
        \\    fn verb(c: *Call) []const u8 { _ = c; return "GET"; }
        \\    fn message(c: *Call) ![]const u8 { return c.pool.allocator().dupe(u8, "kept"); }
        \\    fn deinit(c: *Call) void { c.arena.deinit(); }
        \\};
        \\fn copied(gpa: Allocator) ![]const u8 { var call: Call = .{ .arena = .init(gpa), .pool = .init(gpa) }; defer call.deinit(); return gpa.dupe(u8, call.finish()); }
        \\fn plain(gpa: Allocator) u32 { var call: Call = .{ .arena = .init(gpa), .pool = .init(gpa) }; defer call.deinit(); return call.code(); }
        \\fn onError(gpa: Allocator) []const u8 { var call: Call = .{ .arena = .init(gpa), .pool = .init(gpa) }; errdefer call.deinit(); return call.finish(); }
        \\fn other(gpa: Allocator, kept: *Call) []const u8 { var call: Call = .{ .arena = .init(gpa), .pool = .init(gpa) }; defer call.deinit(); return kept.finish(); }
        \\fn leftField(gpa: Allocator) ![]const u8 { var call: Call = .{ .arena = .init(gpa), .pool = .init(gpa) }; defer call.deinit(); return call.message(); }
        \\fn unknown(gpa: Allocator, s: *Session) []const u8 { defer s.deinit(); return s.name(); }
        \\const Result = struct { status: []const u8, code: u32 = 0 };
        \\fn another(gpa: Allocator) !Result { var call: Call = .{ .arena = .init(gpa), .pool = .init(gpa) }; defer call.deinit(); var out: Result = .{ .status = "" }; var scratch: Result = .{ .status = "" }; scratch.status = call.finish(); _ = scratch; return out; }
        \\fn whenEmpty(gpa: Allocator) !Result { var call: Call = .{ .arena = .init(gpa), .pool = .init(gpa) }; defer call.deinit(); var out: Result = .{ .status = "" }; var scratch: Result = .{ .status = "" }; out.code = call.code(); if (out.code == 3) scratch.status = call.finish(); _ = scratch; return out; }
        \\fn beside(gpa: Allocator, kept: *Call) Result { var call: Call = .{ .arena = .init(gpa), .pool = .init(gpa) }; defer call.deinit(); return .{ .status = kept.finish(), .code = call.code() }; }
        \\fn verb(gpa: Allocator) []const u8 { var call: Call = .{ .arena = .init(gpa), .pool = .init(gpa) }; defer call.deinit(); return call.verb(); }
    , "");
}

test "an arena reset in a loop over memory allocated from it (#356)" {
    try expectFreed(
        \\fn call(gpa: Allocator) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const a = arena.allocator(); for (try words(a)) |w| { use(w); _ = arena.reset(.retain_capacity); } }
        \\fn local(gpa: Allocator) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const a = arena.allocator(); const ws = try a.alloc(u32, 4); for (ws[1..]) |w| { use(w); _ = arena.reset(.free_all); } }
        \\fn built(gpa: Allocator) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const a = arena.allocator(); var list: List = .empty; try list.append(a, 1); for (list.items) |x| { use(x); _ = arena.reset(.retain_capacity); } }
        \\fn iterator(gpa: Allocator) !void { var arena: Arena = .init(gpa); defer arena.deinit(); var it = try Iter.init(arena.allocator()); while (it.next()) |x| { use(x); _ = arena.reset(.retain_capacity); } }
        \\fn indexed(gpa: Allocator) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const a = arena.allocator(); const ws = try words(a); var i: usize = 0; while (i < ws.len) : (i += 1) { use(ws[i]); _ = arena.reset(.free_all); } }
        \\fn deferred(gpa: Allocator) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const a = arena.allocator(); for (try words(a)) |w| { defer _ = arena.reset(.retain_capacity); use(w); } }
        \\fn field(self: *Self) !void { for (try words(self.arena.allocator())) |w| { use(w); if (!self.arena.reset(.{ .retain_with_limit = 64 })) return error.Reset; } }
        \\fn inner(gpa: Allocator, rows: []const Row) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const a = arena.allocator(); for (try words(a)) |w| { for (rows) |row| { if (row.skip) continue; use(w); _ = arena.reset(.retain_capacity); } } }
        \\fn keys(gpa: Allocator) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const a = arena.allocator(); var map: Map = .empty; try map.put(a, 1, 2); for (map.keys()) |k| { use(k); _ = arena.reset(.retain_capacity); } }
        \\fn outer(gpa: Allocator) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const a = arena.allocator(); for (try words(a)) |w| { for (w) |c| { if (c == 0) { _ = arena.reset(.free_all); break; } } } }
    ,
        \\1:148 arena.reset(.retain_capacity) in a loop over try words(a) (line 1)
        \\2:176 arena.reset(.free_all) in a loop over ws[1..] (line 2)
        \\3:195 arena.reset(.retain_capacity) in a loop over list.items (line 3)
        \\4:165 arena.reset(.retain_capacity) in a loop over it (line 4)
        \\5:205 arena.reset(.free_all) in a loop over ws (line 5)
        \\6:150 arena.reset(.retain_capacity) in a loop over try words(a) (line 6)
        \\7:90 self.arena.reset(.{ .retain_with_limit = 64 }) in a loop over try words(self.arena.allocator()) (line 7)
        \\8:211 arena.reset(.retain_capacity) in a loop over try words(a) (line 8)
        \\9:191 arena.reset(.retain_capacity) in a loop over map.keys() (line 9)
        \\10:169 arena.reset(.free_all) in a loop over try words(a) (line 10)
        \\
    );
}

test "not reported: another arena reset, memory of another allocator, a reset that leaves the loop, or one outside its body" {
    try expectFreed(
        \\fn scratch(gpa: Allocator) !void { var arena: Arena = .init(gpa); defer arena.deinit(); var turn: Arena = .init(gpa); defer turn.deinit(); const a = arena.allocator(); for (try words(a)) |w| { try use(turn.allocator(), w); _ = turn.reset(.retain_capacity); } }
        \\fn elsewhere(gpa: Allocator) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const ws = try words(gpa); defer gpa.free(ws); for (ws) |w| { try use(arena.allocator(), w); _ = arena.reset(.retain_capacity); } }
        \\fn given(gpa: Allocator, ws: []const []const u8) !void { var arena: Arena = .init(gpa); defer arena.deinit(); for (ws) |w| { try use(arena.allocator(), w); _ = arena.reset(.retain_capacity); } }
        \\fn breaks(gpa: Allocator) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const a = arena.allocator(); for (try words(a)) |w| { if (w.len == 0) { _ = arena.reset(.free_all); break; } use(w); } }
        \\fn returns(gpa: Allocator) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const a = arena.allocator(); for (try words(a)) |w| { if (w.len == 0) { _ = arena.reset(.free_all); return; } use(w); } }
        \\fn after(gpa: Allocator) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const a = arena.allocator(); for (try words(a)) |w| use(w); _ = arena.reset(.retain_capacity); }
        \\fn each(gpa: Allocator, names: []const []const u8) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const a = arena.allocator(); for (names) |name| { const ws = try split(a, name); for (ws) |w| use(w); _ = arena.reset(.retain_capacity); } }
        \\fn counted(gpa: Allocator) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const a = arena.allocator(); const n = try count(a); var i: usize = 0; while (i < n) : (i += 1) { _ = arena.reset(.retain_capacity); } }
        \\fn fixed(buf: []u8) !void { var fba: Fixed = .init(buf); const a = fba.allocator(); for (try words(a)) |w| { use(w); fba.reset(); } }
        \\fn failing(gpa: Allocator) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const a = arena.allocator(); for (try words(a)) |w| { errdefer _ = arena.reset(.free_all); try use(a, w); } }
        \\fn other(gpa: Allocator, parser: *Parser) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const a = arena.allocator(); for (try words(a)) |w| { use(w); parser.reset(w); } }
        \\fn orElse(gpa: Allocator) !void { var arena: Arena = .init(gpa); defer arena.deinit(); const a = arena.allocator(); var it = try Iter.init(a); while (it.next()) |x| use(x) else { _ = arena.reset(.free_all); } }
    , "");
}

test "not reported: a result that can hold no pointer, whatever the doc says, a new value by a destructuring (#489, #490)" {
    try expectFreed(
        \\const Mode = enum { idle, busy };
        \\const Size = struct { w: u32, h: u32, mode: ?Mode };
        \\const App = struct {
        \\    /// Runs the loop until the window is destroyed.
        \\    fn run(a: *App) !u32 { return a.n; }
        \\    /// Valid until deinit.
        \\    fn mode(a: *App) Mode { return a.mode; }
        \\    /// Valid until deinit.
        \\    fn size(a: *App) !?Size { return a.size; }
        \\    /// Runs until deinit.
        \\    fn wait(a: *App) !void { try a.loop(); }
        \\};
        \\fn number() !u32 { var app: App = .{}; defer app.deinit(); return app.run(); }
        \\fn state() !Mode { var app: App = .{}; defer app.deinit(); return app.mode(); }
        \\fn sized() !?Size { var app: App = .{}; defer app.deinit(); return try app.size(); }
        \\fn nothing() !void { var app: App = .{}; defer app.deinit(); return app.wait(); }
        \\fn renewed(gpa: Allocator, other: []u8) ![]u8 { var buf = try gpa.alloc(u8, 4); defer gpa.free(buf); const was = buf; buf, n = .{ other, 1 }; return was; }
        \\fn holder(t: *T, gpa: Allocator) []u8 { defer gpa.free(t.buf); t.* = .{}; return t.buf; }
        \\fn emptied(gpa: Allocator) ![]u8 { var list: List = .empty; defer list.deinit(gpa); const out = list.items; list.items = &.{}; return out; }
    , "");
}

test "a write through it leaves it the same memory, a struct that holds a slice (#489)" {
    try expectFreed(
        \\const Row = struct { n: u32, name: []const u8 };
        \\const App = struct {
        \\    /// Valid until deinit.
        \\    fn row(a: *App) Row { return a.row; }
        \\};
        \\fn element(gpa: Allocator) ![]u8 { const buf = try gpa.alloc(u8, 4); defer gpa.free(buf); buf[0] = 'a'; return buf; }
        \\fn part(gpa: Allocator) ![]u8 { const buf = try gpa.alloc(u8, 4); defer gpa.free(buf); buf[0..2].* = "ab".*; return buf; }
        \\fn item(gpa: Allocator) ![]u8 { var list: List = .empty; defer list.deinit(gpa); try fill(&list); list.items[0] = 1; return list.items; }
        \\fn pointee(gpa: Allocator) !*T { const p = try gpa.create(T); defer gpa.destroy(p); p.* = .{}; p.n = 1; return p; }
        \\fn row() Row { var app: App = .{}; defer app.deinit(); return app.row(); }
    ,
        \\6:112 buf <- gpa.free(buf) (errdefer)
        \\7:117 buf <- gpa.free(buf) (errdefer)
        \\8:125 list.items <- list.deinit(gpa)
        \\9:112 p <- gpa.destroy(p) (errdefer)
        \\10:63 app.row() <- app.deinit()
        \\
    );
}
