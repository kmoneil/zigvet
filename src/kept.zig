//! Rule seven, kept: an `errdefer` frees what the function has already
//! stored where its caller keeps it.
//!
//!     fn put(self: *Store, name: []const u8) !void {
//!         const owned = try self.gpa.dupe(u8, name);
//!         errdefer self.gpa.free(owned);
//!         try self.names.append(self.gpa, owned);
//!         try self.sizes.append(self.gpa, name.len);
//!     }
//!
//! When the second `append` fails, the errdefer frees `owned`, but
//! `self.names` already holds it, and `self` goes back to a caller that
//! still owns it: its `deinit` frees `owned` again, and anything that reads
//! `names` first reads freed memory. It compiles clean in every build mode
//! and goes wrong only when the step after the store fails, the path tests
//! seldom take. It is the third shape of one mistake, after refill and
//! owner: a failure that leaves what the caller owns holding freed memory.
//!
//! What frees is an `errdefer` of `x.free(name)`, `x.destroy(name)`,
//! `x.rawFree(name, ...)`, `name.deinit(...)` or a type's own
//! `name.free(gpa)`, handed the allocator (#521), alone or in a block. A
//! store is `name` itself handed to `append`, `appendAssumeCapacity`,
//! `insert`, `put`, `putAssumeCapacity` or `putNoClobber`, as an argument
//! or a field of one (`.{ .name = name }`), or assigned to a field, what a
//! pointer points at or a variable (`self.pty = name`, or in a field
//! initializer), where what holds it is reached through a parameter, a local pointer made
//! from one (`const self: *T = @ptrCast(@alignCast(ctx));`), or what an
//! `if` or `while` captures from one, or is a container-level `var`.
//! It is reported when, after the store and on its path, before the
//! errdefer's block ends, something makes the function fail with the
//! errdefer armed: a `try`, a `return error.X`, a handler that returns
//! the error it caught, or a `return` of a call that can fail, the file's
//! own function declared `!T` or one of std's that allocate
//! (`return self.gpa.dupe(u8, name);`).
//!
//! The same goes for a field of a local, when the local is what is stored
//! (#429):
//!
//!     const it: Item = .{ .name = try b.gpa.dupe(u8, name) };
//!     errdefer b.gpa.free(it.name);
//!     try b.items.append(b.gpa, it);
//!     return arena.dupe(u8, name);
//!
//! The struct in the list holds the name the errdefer frees. A store of
//! the field itself counts too. Not a field of a parameter, which was the
//! caller's before the call.
//!
//! The same goes for what an optional holds, freed through it:
//!
//!     self.search = .{ .state = try .init(self.alloc), .thread = undefined };
//!     const s: *Search = &self.search.?;
//!     errdefer s.state.deinit();
//!     s.thread = try .spawn(.{}, run, .{&s.state});
//!
//! When `spawn` fails, the errdefer deinits `s.state`, but `self.search`
//! is still set, so whatever reads it next takes the search as running,
//! and the `deinit` that checks it deinits the state again. That is an
//! errdefer releasing a place reached through `.?` of an optional, written
//! there or through a local pointer made from it, where the optional is a
//! field reached as a store's holder is, the function assigns it before the
//! errdefer, a function of the file named `deinit` names it, and the
//! errdefer does not assign it too.
//!
//! Not reported: a store into a local, which the failing function throws
//! away; a value made from `name` (`name.toOwnedSlice(...)`, `name.len`),
//! which is not what the errdefer frees; a `put` that copies what it is
//! given, a `std.BufMap`'s or a `std.process.Environ.Map`'s, or that is
//! the file's own, which may (#469); a local emptied after the store
//! and before the failure (`procs = .empty;`), which leaves the errdefer
//! freeing that, not what the holder keeps; a store in a function that makes
//! what holds it, one named `init...` or one that writes it whole
//! (`self.* = .{ ... }`), whose caller holds nothing of it if it fails; a
//! store a `defer` or `errdefer` armed before the failure can undo, one
//! that names what holds it (`errdefer _ = self.names.pop();`,
//! `defer self.pending = null;`) or, declared after the store, hands
//! `name` to a call that does not free it (`errdefer self.disown(conn);`);
//! and a failure on a branch the store is not on, or after a `return`,
//! `break` or `continue` that ends its path.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const paths = @import("paths.zig");
const refill = @import("refill.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const torn = @import("torn.zig");
const types = @import("types.zig");

/// Appends a finding for every errdefer that frees what its function has
/// stored where the caller keeps it before something fails. Everything is
/// allocated with `arena`.
pub fn check(arena: Allocator, t: types.Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    var rule: Rule = .{ .arena = arena, .tree = tree, .findings = findings, .types = t };
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .@"errdefer") continue;
        const node: Node.Index = @fromBackingInt(@intCast(i));
        const deferred = tree.nodeData(node).node;
        if (freedName(t, deferred)) |name| {
            if (try rule.errdeferred(node, .{ .root = name, .place = name })) continue;
        } else if (try rule.freedField(deferred)) |freed| {
            if (try rule.errdeferred(node, freed)) continue;
        }
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, deferred) orelse (&deferred)[0..1];
        for (statements) |statement| {
            _, const operand = refill.releaseCall(t, statement) orelse continue;
            if (try rule.unwrapped(node, operand)) break;
        }
    }
}

const hint = "make the store the last step that can fail (reserve with `ensureUnusedCapacity`, then `appendAssumeCapacity`), or undo it in an errdefer after it";

/// The methods that keep what they are handed.
const keeping: std.StaticStringMap(void) = .initComptime(.{
    .{"append"},
    .{"appendAssumeCapacity"},
    .{"insert"},
    .{"put"},
    .{"putAssumeCapacity"},
    .{"putNoClobber"},
});

/// std's functions that allocate, so can fail with `error.OutOfMemory`:
/// `std.mem.Allocator`'s, `std.fmt.allocPrint` and a list's
/// `toOwnedSlice`.
const allocating: std.StaticStringMap(void) = .initComptime(.{
    .{"alignedAlloc"},     .{"alloc"},        .{"allocPrint"},           .{"allocPrintSentinel"}, .{"allocSentinel"},
    .{"allocWithOptions"}, .{"create"},       .{"dupe"},                 .{"dupeSentinel"},       .{"dupeZ"},
    .{"realloc"},          .{"toOwnedSlice"}, .{"toOwnedSliceSentinel"},
});

/// A store of a name: the call or assignment, and what it hands the name
/// to (`self.names`, `self.pty`).
const Store = struct {
    node: Node.Index,
    holder: Node.Index,
};

/// A store of what a block's errdefers free, where the caller keeps it.
const Exposed = struct {
    store: Store,
    /// What fails after it, once asked for; the inner null for nothing.
    fails: ??Node.Index = null,
};

/// What an errdefer frees, as written (`copy`, `it.name`), and the
/// variable that is or holds it (`copy`, `it`): a store of either keeps
/// what is freed.
const Freed = struct {
    root: []const u8,
    place: []const u8,
};

const Rule = struct {
    arena: Allocator,
    tree: *const Ast,
    findings: *std.ArrayList(Finding),
    types: types.Types,
    deinit_fields: torn.DeinitFields = .{},
    /// By a function's body, each name it writes the whole of what it
    /// points at through: `initializes`.
    whole: std.AutoHashMapUnmanaged(Node.Index, std.StringHashMapUnmanaged(void)) = .empty,
    /// What `defersIn` found in each body it was asked of.
    defers: std.AutoHashMapUnmanaged(Node.Index, []const Node.Index) = .empty,
    /// What `allNaming` found in each, by where it first mentions the name.
    naming: std.AutoHashMapUnmanaged(struct { Node.Index, Ast.TokenIndex }, []const Node.Index) = .empty,
    /// What `storesIn` found in each block, by what is freed, as written.
    stored: std.AutoHashMapUnmanaged(Node.Index, std.StringHashMapUnmanaged([]Exposed)) = .empty,

    /// The field of a local that an errdefer's `deferred` frees, when it
    /// frees no name (#429): `it.name` of `errdefer gpa.free(it.name);`
    /// with `it` a local of the function. The struct that goes into a list
    /// takes the field's memory with it, as the field itself would. Not a
    /// field of a parameter, which was the caller's before the call.
    fn freedField(r: *Rule, deferred: Node.Index) Allocator.Error!?Freed {
        const tree = r.tree;
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, deferred) orelse (&deferred)[0..1];
        for (statements) |statement| {
            _, const operand = refill.releaseCall(r.types, statement) orelse continue;
            if (tree.nodeTag(operand) != .field_access) continue;
            const root = fieldRoot(tree, operand) orelse continue;
            if (r.types.localInit(root) == null) continue;
            return .{ .root = tree.tokenSlice(tree.nodeMainToken(root)), .place = tree.getNodeSource(operand) };
        }
        return null;
    }

    /// Reports `errdefer_node`, which frees `freed`, if it is stored
    /// where the caller keeps it and something fails after the store with
    /// the errdefer armed. Whether it reported.
    fn errdeferred(r: *Rule, errdefer_node: Node.Index, freed: Freed) Allocator.Error!bool {
        const tree = r.tree;
        const block = r.types.parents[@backingInt(errdefer_node)].unwrap() orelse return false;
        const stores = try r.storesIn(block, freed);
        // A store before the errdefer may be of another binding of the
        // name, a capture of a loop that ended before it was declared.
        const armed: Place = .{ .tree = tree, .token = tree.nodeMainToken(errdefer_node) };
        const after = std.sort.lowerBound(Exposed, stores, armed, Place.orderStore);
        for (stores[after..]) |*exposed| {
            const store = exposed.store;
            if (exposed.fails == null) exposed.fails = r.failsAfter(store.node, block, freed);
            const point = exposed.fails.? orelse continue;
            if (try r.undone(errdefer_node, store.node, freed.root, store.holder, point)) continue;
            try r.findings.append(r.arena, .{
                .offset = tree.tokenStart(armed.token),
                .hint = hint,
                .detail = .{ .kept = .{
                    .name = freed.place,
                    .holder = tree.getNodeSource(store.holder),
                    .fails = try r.what(point),
                } },
            });
            return true;
        }
        return false;
    }

    /// Where `block` stores `freed` for its caller to keep, in source order.
    /// The same for each errdefer in it that frees this, so read once: there
    /// may be thousands of them.
    fn storesIn(r: *Rule, block: Node.Index, freed: Freed) Allocator.Error![]Exposed {
        const tree = r.tree;
        const in_block = try r.stored.getOrPut(r.arena, block);
        if (!in_block.found_existing) in_block.value_ptr.* = .empty;
        const known = try in_block.value_ptr.getOrPut(r.arena, freed.place);
        if (known.found_existing) return known.value_ptr.*;
        var found: std.ArrayList(Exposed) = .empty;
        var buffer: [2]Node.Index = undefined;
        var nodes = r.types.naming(tree.blockStatements(&buffer, block) orelse &.{}, freed.root, .no_defers);
        while (nodes.next()) |node| {
            const store = r.storeOf(node, freed) orelse continue;
            if (!callersKeep(tree, r.types.parents, store.holder)) continue;
            if (try r.initializes(block, store.holder)) continue;
            try found.append(r.arena, .{ .store = store });
        }
        known.value_ptr.* = found.items;
        return found.items;
    }

    /// Reports `errdefer_node`, which frees `operand`, if `operand` is
    /// reached through an optional the function has set where its caller
    /// keeps it (`s.state`, with `s` made from `&self.search.?`), the
    /// errdefer leaves the optional set, and something fails after it.
    /// Whether it reported.
    fn unwrapped(r: *Rule, errdefer_node: Node.Index, operand: Node.Index) Allocator.Error!bool {
        const tree = r.tree;
        const optional = r.optionalOf(operand) orelse return false;
        if (!callersKeep(tree, r.types.parents, optional) or !try r.deinit_fields.has(r.arena, tree, optional)) return false;
        const holder = tree.getNodeSource(optional);
        const armed = tree.nodeMainToken(errdefer_node);
        const body = r.types.bodyAround(errdefer_node) orelse return false;
        if (!r.assigned(body, holder, armed)) return false;
        if (r.assigned(tree.nodeData(errdefer_node).node, holder, null)) return false;
        if (try r.initializes(errdefer_node, optional)) return false;
        const block = r.types.parents[@backingInt(errdefer_node)].unwrap() orelse return false;
        const point = r.failsAfter(errdefer_node, block, null) orelse return false;
        if (try r.undone(errdefer_node, errdefer_node, "", optional, point)) return false;
        try r.findings.append(r.arena, .{
            .offset = tree.tokenStart(armed),
            .hint = try r.arena.print("set it back in the same errdefer (`{s} = null;`), so a failure leaves it unset", .{holder}),
            .detail = .{ .kept = .{
                .name = tree.getNodeSource(operand),
                .holder = holder,
                .fails = try r.what(point),
            } },
        });
        return true;
    }

    /// The optional `place` is reached through, as written where it is
    /// unwrapped: `self.search` of `self.search.?.state`, or of `s.state`
    /// when `s` is a local pointer made from `&self.search.?`.
    fn optionalOf(r: *Rule, place: Node.Index) ?Node.Index {
        const tree = r.tree;
        var n = place;
        var through_local = false;
        while (true) switch (tree.nodeTag(n)) {
            .unwrap_optional => return tree.nodeData(n).node_and_token[0],
            .field_access, .grouped_expression => n = tree.nodeData(n).node_and_token[0],
            .array_access => n = tree.nodeData(n).node_and_node[0],
            .deref => n = tree.nodeData(n).node,
            .identifier => {
                if (through_local) return null;
                through_local = true;
                n = pointerFrom(tree, r.types.localInit(n) orelse return null) orelse return null;
            },
            else => return null,
        };
    }

    /// Whether `node` holds an assignment to `place`, as written, before
    /// token `before` when there is one.
    fn assigned(r: *Rule, node: Node.Index, place: []const u8, before: ?Ast.TokenIndex) bool {
        const tree = r.tree;
        var nodes = r.types.within(node, .no_defers);
        while (nodes.next()) |n| {
            if (before) |token| if (tree.nodeMainToken(n) >= token) continue;
            var stores = syntax.stores(tree, n);
            while (stores.next()) |store| if (std.mem.eql(u8, tree.getNodeSource(store.place), place)) return true;
        }
        return false;
    }

    /// `node` as a store of what is freed: it, the variable that holds
    /// it, or a field initializer holding either, handed to one of
    /// `keeping` called on something, or assigned to a place.
    fn storeOf(r: *Rule, node: Node.Index, name: Freed) ?Store {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        if (tree.fullCall(&buffer, node)) |call| {
            if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
            const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
            if (!keeping.has(tree.tokenSlice(method)) or r.keepsNothing(call.ast.fn_expr, receiver)) return null;
            for (call.ast.params) |param| {
                if (holds(tree, param, name)) return .{ .node = node, .holder = receiver };
            }
            return null;
        }
        var stores = syntax.stores(tree, node);
        while (stores.next()) |store| {
            if (holds(tree, store.value orelse continue, name)) return .{ .node = node, .holder = store.place };
        }
        return null;
    }

    /// Whether `method`, one of `keeping` called on `receiver`, may keep a
    /// copy of what it is given, or nothing: one of the file's own, or a
    /// std container's that copies, a `std.BufMap`'s or an `Environ.Map`'s
    /// (#469).
    fn keepsNothing(r: *Rule, method: Node.Index, receiver: Node.Index) bool {
        if (r.types.callee(method) != null) return true;
        const written = r.types.typeOf(receiver, 0) orelse r.types.localInit(receiver) orelse return false;
        return types.copies(r.tree.getNodeSource(written));
    }

    /// Whether the function around `node` makes what `holder` is reached
    /// through: it is named `init...`, or writes it whole
    /// (`self.* = .{ ... }`). Its caller holds nothing of it until it
    /// returns, and the errdefers are what free it when it fails.
    fn initializes(r: *Rule, node: Node.Index, holder: Node.Index) Allocator.Error!bool {
        const tree = r.tree;
        const root = tree.tokenSlice(tree.nodeMainToken(rootOf(tree, holder).?));
        var function = node;
        while (r.types.parents[@backingInt(function)].unwrap()) |parent| {
            function = parent;
            if (tree.nodeTag(function) == .fn_decl or tree.nodeTag(function) == .test_decl) break;
        }
        const body = switch (tree.nodeTag(function)) {
            .fn_decl => tree.nodeData(function).node_and_node[1],
            .test_decl => tree.nodeData(function).opt_token_and_node[1],
            else => return false,
        };
        // An `init` that fails leaves its caller nothing to deinit, so the
        // errdefers free what it made, whatever holds it.
        if (tree.nodeTag(function) == .fn_decl) {
            var buffer: [1]Node.Index = undefined;
            const proto = tree.fullFnProto(&buffer, tree.nodeData(function).node_and_node[0]).?;
            if (proto.name_token) |token| if (std.mem.startsWith(u8, tree.tokenSlice(token), "init")) return true;
        }
        const written = try r.whole.getOrPut(r.arena, body);
        if (written.found_existing) return written.value_ptr.contains(root);
        written.value_ptr.* = .empty;
        var nodes = r.types.within(body, .no_defers);
        while (nodes.next()) |n| {
            var stores = syntax.stores(tree, n);
            while (stores.next()) |store| {
                if (tree.nodeTag(store.place) != .deref) continue;
                const pointer = tree.nodeData(store.place).node;
                if (tree.nodeTag(pointer) == .identifier) try written.value_ptr.put(r.arena, tree.tokenSlice(tree.nodeMainToken(pointer)), {});
            }
        }
        return written.value_ptr.contains(root);
    }

    /// The first thing after `store`, on its path, that makes the function
    /// fail before `block`, the errdefer's, ends. Null if the path leaves first, or a statement on
    /// it assigns what is freed anew, leaving the errdefer to free that.
    fn failsAfter(r: *Rule, store: Node.Index, block: Node.Index, name: ?Freed) ?Node.Index {
        const tree = r.tree;
        var child = store;
        var up = r.types.parents[@backingInt(store)].unwrap();
        while (up) |parent| : ({
            child = parent;
            up = r.types.parents[@backingInt(parent)].unwrap();
        }) {
            switch (tree.nodeTag(parent)) {
                .fn_decl, .test_decl => return null,
                else => {},
            }
            var buffer: [2]Node.Index = undefined;
            const statements = tree.blockStatements(&buffer, parent) orelse continue;
            const at = std.mem.findScalar(Node.Index, statements, child) orelse return null;
            for (statements[at + 1 ..]) |statement| {
                if (name) |freed| if (renews(tree, statement, freed)) return null;
                if (r.failing(statement)) |point| return point;
                if (paths.ends(r.types, statement)) return null;
            }
            if (parent == block) return null;
        }
        return null;
    }

    /// The last name in `place`: what does not mention it is another place.
    fn lastIdentifier(tree: *const Ast, place: Node.Index) []const u8 {
        var token = tree.lastToken(place);
        while (token > tree.firstToken(place) and tree.tokenTag(token) != .identifier) token -= 1;
        return tree.tokenSlice(token);
    }

    /// Whether a `defer` or `errdefer` of the function, other than
    /// `errdefer_node` and armed before `point`, can undo `store`: one that
    /// names `holder` (`errdefer _ = self.names.pop();`,
    /// `defer self.pending = null;`), or one after the store that hands
    /// `name` to a call that does not free it (`errdefer self.disown(conn);`).
    fn undone(r: *Rule, errdefer_node: Node.Index, store: Node.Index, name: []const u8, holder: Node.Index, point: Node.Index) Allocator.Error!bool {
        const tree = r.tree;
        const text = tree.getNodeSource(holder);
        const body = r.types.bodyAround(errdefer_node) orelse .root;
        for (try r.defersNaming(body, lastIdentifier(tree, holder), point)) |node| {
            if (node == errdefer_node) continue;
            if (std.mem.find(u8, tree.getNodeSource(node), text) != null) return true;
        }
        const naming = try r.defersNaming(body, name, point);
        const after = std.sort.lowerBound(Node.Index, naming, Place{ .tree = tree, .token = tree.nodeMainToken(store) }, Place.order);
        for (naming[after..]) |node| {
            if (node != errdefer_node and r.handsOn(tree.nodeData(node).node, name)) return true;
        }
        return false;
    }

    const Place = struct {
        tree: *const Ast,
        token: Ast.TokenIndex,

        fn order(p: Place, node: Node.Index) std.math.Order {
            return std.math.order(p.token, p.tree.nodeMainToken(node));
        }

        fn orderStore(p: Place, exposed: Exposed) std.math.Order {
            return p.order(exposed.store.node);
        }
    };

    /// Those of `defersIn` that mention `name` and are armed before `point`.
    fn defersNaming(r: *Rule, body: Node.Index, name: []const u8, point: Node.Index) Allocator.Error![]const Node.Index {
        const all = try r.allNaming(body, name);
        return all[0..std.sort.upperBound(Node.Index, all, Place{ .tree = r.tree, .token = r.tree.nodeMainToken(point) }, Place.order)];
    }

    fn allNaming(r: *Rule, body: Node.Index, name: []const u8) Allocator.Error![]const Node.Index {
        const words = r.types.mentionsIn(body, name);
        if (words.len == 0) return &.{};
        // Where the body first mentions the name stands for the name.
        const entry = try r.naming.getOrPut(r.arena, .{ body, words[0].token });
        if (entry.found_existing) return entry.value_ptr.*;
        var found: std.ArrayList(Node.Index) = .empty;
        const defers = try r.defersIn(body);
        for (words) |word| {
            // The last armed above the mention, if it holds it.
            const armed = std.sort.upperBound(Node.Index, defers, Place{ .tree = r.tree, .token = word.token }, Place.order);
            if (armed == 0 or r.tree.lastToken(defers[armed - 1]) < word.token) continue;
            if (found.last() != defers[armed - 1]) try found.append(r.arena, defers[armed - 1]);
        }
        entry.value_ptr.* = found.items;
        return found.items;
    }

    /// Whether `deferred`, what a `defer` runs, hands `name` to a call that
    /// does not free it.
    fn handsOn(r: *const Rule, deferred: Node.Index, name: []const u8) bool {
        const tree = r.tree;
        var nodes = r.types.within(deferred, .and_defers);
        while (nodes.next()) |node| {
            var buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&buffer, node) orelse continue;
            if (refill.isRelease(tree, node)) continue;
            for (call.ast.params) |param| if (syntax.isName(tree, param, name)) return true;
        }
        return false;
    }

    /// Each `defer` and `errdefer` in `body`, in source order, read once.
    fn defersIn(r: *Rule, body: Node.Index) Allocator.Error![]const Node.Index {
        if (r.defers.get(body)) |known| return known;
        var found: std.ArrayList(Node.Index) = .empty;
        var nodes = r.types.within(body, .and_defers);
        while (nodes.next()) |node| switch (r.tree.nodeTag(node)) {
            .@"defer", .@"errdefer" => {
                try found.append(r.arena, node);
                nodes.skip(node);
            },
            else => {},
        };
        try r.defers.put(r.arena, body, found.items);
        return found.items;
    }

    /// The first node of `statement` that makes the function fail: a `try`, a `return error.X`, or a `return` of what a
    /// capture around it caught.
    fn failing(r: *Rule, statement: Node.Index) ?Node.Index {
        const tree = r.tree;
        var nodes = r.types.within(statement, .no_defers);
        var first: ?Node.Index = null;
        while (nodes.next()) |node| {
            if (!r.isFailure(node)) continue;
            if (first == null or tree.nodeMainToken(node) < tree.nodeMainToken(first.?)) first = node;
        }
        return first;
    }

    /// Whether `node` is a `try`, a `return` of an error, or one of a call
    /// that can fail.
    fn isFailure(r: *Rule, node: Node.Index) bool {
        return switch (r.tree.nodeTag(node)) {
            .@"try" => true,
            .@"return" => paths.returnsError(r.types, node) or r.returnedCall(node) != null,
            else => false,
        };
    }

    /// The call `node`, a `return`, returns as it is, when that call can
    /// fail: the file's own function declared `!T`, or one of std's that
    /// allocate (`return self.gpa.dupe(u8, name);`). Its error is the
    /// function's, as a `try` of it would make it.
    fn returnedCall(r: *Rule, node: Node.Index) ?Ast.full.Call {
        const tree = r.tree;
        var value = tree.nodeData(node).opt_node.unwrap() orelse return null;
        while (tree.nodeTag(value) == .grouped_expression) value = tree.nodeData(value).node_and_token[0];
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, value) orelse return null;
        if (r.types.callee(call.ast.fn_expr)) |found| return if (types.canFail(tree, found[0])) call else null;
        if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
        const method = tree.tokenSlice(tree.nodeData(call.ast.fn_expr).node_and_token[1]);
        return if (allocating.has(method)) call else null;
    }

    /// What fails at `point`, as the message says it: `gpa.alloc fails`,
    /// or `it returns error.Busy`.
    fn what(r: *Rule, point: Node.Index) Allocator.Error![]const u8 {
        const tree = r.tree;
        if (tree.nodeTag(point) == .@"return") {
            if (r.returnedCall(point)) |call| return r.arena.print("{s} fails", .{tree.getNodeSource(call.ast.fn_expr)});
            return r.arena.print("it returns {s}", .{tree.getNodeSource(tree.nodeData(point).opt_node.unwrap().?)});
        }
        var operand = tree.nodeData(point).node;
        while (tree.nodeTag(operand) == .grouped_expression) operand = tree.nodeData(operand).node_and_token[0];
        var buffer: [1]Node.Index = undefined;
        const failing_expr = if (tree.fullCall(&buffer, operand)) |call| call.ast.fn_expr else operand;
        return r.arena.print("{s} fails", .{tree.getNodeSource(failing_expr)});
    }
};

/// The first node of `statement` that makes the function fail, as kept reads one: a `try`, a `return error.X`, a
/// `return` of what a capture caught, or of a call that can fail.
pub fn failure(t: types.Types, statement: Node.Index) ?Node.Index {
    var r: Rule = .{ .arena = undefined, .tree = t.tree, .findings = undefined, .types = t };
    return r.failing(statement);
}

/// Whether `node` makes the function it is in fail, as `failure` reads one.
pub fn fails(t: types.Types, node: Node.Index) bool {
    var r: Rule = .{ .arena = undefined, .tree = t.tree, .findings = undefined, .types = t };
    return r.isFailure(node);
}

/// What fails at `point`, which `failure` found, as a message says it:
/// `gpa.alloc fails`, or `it returns error.Busy`.
pub fn failureText(arena: Allocator, t: types.Types, point: Node.Index) Allocator.Error![]const u8 {
    var r: Rule = .{ .arena = arena, .tree = t.tree, .findings = undefined, .types = t };
    return r.what(point);
}

/// The name an errdefer's `deferred` frees: `x.free(name)`,
/// `x.destroy(name)`, `x.rawFree(name, ...)`, `name.deinit(...)` or
/// `name.free(gpa)`, alone or as a statement of a block.
pub fn freedName(t: types.Types, deferred: Node.Index) ?[]const u8 {
    const tree = t.tree;
    var buffer: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, deferred) orelse (&deferred)[0..1];
    for (statements) |statement| {
        _, const operand = refill.releaseCall(t, statement) orelse continue;
        if (tree.nodeTag(operand) == .identifier) return tree.tokenSlice(tree.nodeMainToken(operand));
    }
    return null;
}

/// Whether `value` is what is freed or the variable that holds it, or an
/// initializer with either as a field.
fn holds(tree: *const Ast, value: Node.Index, freed: Freed) bool {
    if (names(tree, value, freed)) return true;
    var buffer: [2]Node.Index = undefined;
    const init = tree.fullStructInit(&buffer, value) orelse return false;
    for (init.ast.fields) |field| if (names(tree, field, freed)) return true;
    return false;
}

/// Whether `statement` assigns what is freed anew.
fn renews(tree: *const Ast, statement: Node.Index, name: Freed) bool {
    var stores = syntax.stores(tree, statement);
    while (stores.next()) |store| if (names(tree, store.place, name)) return true;
    return false;
}

/// Whether `node` is the variable that is or holds what is freed (`copy`,
/// `it`), or the freed field as written (`it.name`).
fn names(tree: *const Ast, node: Node.Index, freed: Freed) bool {
    if (syntax.isName(tree, node, freed.root)) return true;
    return tree.nodeTag(node) == .field_access and std.mem.eql(u8, tree.getNodeSource(node), freed.place);
}

/// The variable a chain of fields starts at, `it` of `it.name` and of
/// `it.key.bytes`: null when anything but a field is on the way.
fn fieldRoot(tree: *const Ast, place: Node.Index) ?Node.Index {
    var n = place;
    while (tree.nodeTag(n) == .field_access) n = tree.nodeData(n).node_and_token[0];
    return if (tree.nodeTag(n) == .identifier) n else null;
}

/// The variable `node` is reached from: `self` of `self.names.items`.
pub fn rootOf(tree: *const Ast, node: Node.Index) ?Node.Index {
    var n = node;
    while (true) switch (tree.nodeTag(n)) {
        .identifier => return n,
        .field_access, .unwrap_optional, .grouped_expression => n = tree.nodeData(n).node_and_token[0],
        .array_access => n = tree.nodeData(n).node_and_node[0],
        .deref => n = tree.nodeData(n).node,
        else => return null,
    };
}

/// What a local pointer's initializer points into: `ctx` of
/// `@ptrCast(@alignCast(ctx))`, or `self.items` of `&self.items`. Null for
/// anything else, such as a call's result or a copy.
fn pointerFrom(tree: *const Ast, init: Node.Index) ?Node.Index {
    var n = init;
    var pointer = false;
    while (true) switch (tree.nodeTag(n)) {
        .grouped_expression => n = tree.nodeData(n).node_and_token[0],
        .address_of => {
            pointer = true;
            n = tree.nodeData(n).node;
        },
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
            const builtin = tree.tokenSlice(tree.nodeMainToken(n));
            var buffer: [2]Node.Index = undefined;
            const params = tree.builtinCallParams(&buffer, n).?;
            if (std.mem.eql(u8, builtin, "@ptrCast") or std.mem.eql(u8, builtin, "@alignCast") or std.mem.eql(u8, builtin, "@constCast")) {
                if (params.len != 1) return null;
                pointer = true;
                n = params[0];
            } else if (std.mem.eql(u8, builtin, "@fieldParentPtr")) {
                if (params.len != 2) return null;
                pointer = true;
                n = params[1];
            } else return null;
        },
        .identifier, .field_access, .unwrap_optional, .deref, .array_access => return if (pointer) n else null,
        else => return null,
    };
}

/// Whether `place` is memory the caller of the function around it keeps:
/// reached through a parameter, a local pointer made from one
/// (`const self: *T = @ptrCast(@alignCast(ctx));`), what an `if` or
/// `while` captures from one (`if (req.head_out) |out| out.* = ...`), or a
/// container-level `var`. `parents` gives every node's parent.
pub fn callersKeep(tree: *const Ast, parents: []const Node.OptionalIndex, place: Node.Index) bool {
    const root = rootOf(tree, place) orelse return false;
    const name = tree.tokenSlice(tree.nodeMainToken(root));
    var child = root;
    var up = parents[@backingInt(root)].unwrap();
    while (up) |parent| : ({
        child = parent;
        up = parents[@backingInt(parent)].unwrap();
    }) {
        switch (tree.nodeTag(parent)) {
            .fn_decl => return isParam(tree, parent, name) or containerVar(tree, parents, parent, name),
            .test_decl => return false,
            .if_simple, .@"if" => {
                const full = tree.fullIf(parent).?;
                if (child == full.ast.then_expr and captures(tree, full.payload_token, name)) return callersKeep(tree, parents, full.ast.cond_expr);
                continue;
            },
            .while_simple, .while_cont, .@"while" => {
                const full = tree.fullWhile(parent).?;
                if (child == full.ast.then_expr and captures(tree, full.payload_token, name)) return callersKeep(tree, parents, full.ast.cond_expr);
                continue;
            },
            else => {},
        }
        // A local declared before it, in a block around it.
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, parent) orelse continue;
        for (statements) |statement| {
            if (statement == child) break;
            const decl = tree.fullVarDecl(statement) orelse continue;
            if (!std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token + 1), name)) continue;
            const init = decl.ast.init_node.unwrap() orelse return false;
            return callersKeep(tree, parents, pointerFrom(tree, init) orelse return false);
        }
    }
    return false;
}

/// Whether `|name|` or `|*name|` is the capture at `payload`.
fn captures(tree: *const Ast, payload: ?Ast.TokenIndex, name: []const u8) bool {
    const token = payload orelse return false;
    const captured = if (tree.tokenTag(token) == .asterisk) token + 1 else token;
    return std.mem.eql(u8, tree.tokenSlice(captured), name);
}

/// Whether `name` is a `var` declared in a container around `fn_decl`.
fn containerVar(tree: *const Ast, parents: []const Node.OptionalIndex, fn_decl: Node.Index, name: []const u8) bool {
    var up = parents[@backingInt(fn_decl)].unwrap();
    while (up) |parent| : (up = parents[@backingInt(parent)].unwrap()) {
        var buffer: [2]Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, parent) == null) continue;
        const decl = types.memberDecl(tree, parent, name) orelse continue;
        return tree.tokenTag(tree.fullVarDecl(decl).?.ast.mut_token) == .keyword_var;
    }
    return false;
}

fn isParam(tree: *const Ast, fn_decl: Node.Index, name: []const u8) bool {
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
    var params = proto.iterate(tree);
    while (params.next()) |param| {
        const token = param.name_token orelse continue;
        if (std.mem.eql(u8, tree.tokenSlice(token), name)) return true;
    }
    return false;
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col name holder <- what fails`, in source order.
fn expectKept(source: [:0]const u8, expected: []const u8) !void {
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
        const k = finding.detail.kept;
        try out.writer.print("{d}:{d} {s} {s} <- {s}\n", .{ loc.line + 1, loc.column + 1, k.name, k.holder, k.fails });
    }
    try expect.findings(@src(), expected, out.written());
}

test "an errdefer frees what the function stored where its caller keeps it (#63)" {
    try expectKept(
        \\fn put(self: *Store, name: []const u8) !void { const owned = try self.gpa.dupe(u8, name); errdefer self.gpa.free(owned); try self.names.append(self.gpa, owned); try self.sizes.append(self.gpa, name.len); }
        \\fn named(self: *Gen, prefix: []const u8, id: u64) !Sym { const name = try std.fmt.allocPrint(self.allocator, "{s}.{d}", .{ prefix, id }); errdefer self.allocator.free(name); try self.names.append(self.allocator, name); return try self.addSymbol(name); }
        \\fn restart(self: *Term) !void { var pty = try Pty.init(); errdefer pty.deinit(self.io); self.pty = pty; self.mode = .{}; try self.spawn(); }
        \\fn open(self: *Popup, menu: *const Menu) !void { const level = try self.allocator.create(Level); errdefer self.allocator.destroy(level); try self.levels.ensureUnusedCapacity(self.allocator, 1); self.levels.appendAssumeCapacity(level); if (menu.on_open) |*cmd| try cmd.send(); }
        \\fn write(ctx: ?*anyopaque, path: []const u8) !void { const self: *Rec = @ptrCast(@alignCast(ctx.?)); const recorded = try self.allocator.dupe(u8, path); errdefer self.allocator.free(recorded); try self.written.append(self.allocator, recorded); try self.put(path); }
        \\fn keyed(self: *Map, k: u32, v: []const u8) !void { const owned = try self.gpa.dupe(u8, v); errdefer self.gpa.free(owned); try self.map.put(self.gpa, k, .{ .text = owned, .at = 0 }); if (k == 0) return error.Zero; }
        \\fn caught(self: *Store, v: []const u8) !void { const owned = try self.gpa.dupe(u8, v); errdefer self.gpa.free(owned); self.last = owned; self.flush() catch |err| return err; }
        \\fn elseCaught(self: *Store, v: []const u8) !void { const owned = try self.gpa.dupe(u8, v); errdefer self.gpa.free(owned); self.last = owned; if (self.flush()) |_| {} else |err| return err; }
    ,
        \\1:91 owned self.names <- self.sizes.append fails
        \\2:139 name self.names <- self.addSymbol fails
        \\3:59 pty self.pty <- self.spawn fails
        \\4:98 level self.levels <- cmd.send fails
        \\5:154 recorded self.written <- self.put fails
        \\6:93 owned self.map <- it returns error.Zero
        \\7:88 owned self.last <- it returns err
        \\8:92 owned self.last <- it returns err
        \\
    );
}

test "an errdefer frees a value by its own free, not the allocator that is handed (#521)" {
    try expectKept(
        \\fn open(self: *Store, gpa: Allocator) !void { const pair = try Pair.make(gpa); errdefer pair.free(gpa); self.gpa = gpa; try more(); self.pair = pair; }
        \\fn put(self: *Store, gpa: Allocator) !void { const pair = try Pair.make(gpa); errdefer pair.free(gpa); try self.pairs.append(gpa, pair); try more(); }
    , "2:79 pair self.pairs <- more fails\n");
}

test "each of a block's errdefers by the stores after it, which are read once for them all (#521)" {
    try expectKept(
        \\fn three(self: *S, gpa: Allocator, v: []u8) !void { errdefer gpa.free(v); self.a = v; errdefer gpa.free(v); self.b = v; errdefer gpa.free(v); try work(); }
        \\fn two(self: *S, gpa: Allocator, v: It) !void { errdefer gpa.free(v.a); const it: It = .{ .a = v.a }; errdefer gpa.free(it.a); self.it = it; errdefer gpa.free(it.b); try work(); }
    ,
        \\1:53 v self.a <- work fails
        \\1:87 v self.b <- work fails
        \\2:103 it.a self.it <- work fails
        \\
    );
}

test "an errdefer frees a field of a local after the local went where the caller keeps it (#429)" {
    try expectKept(
        \\fn add(b: *Box, arena: Allocator, name: []const u8) ![]const u8 { const it: Item = .{ .name = try b.gpa.dupe(u8, name) }; errdefer b.gpa.free(it.name); try b.items.append(b.gpa, it); return arena.dupe(u8, name); }
        // The field itself stored, the local inside an initializer, a field of a field, and a field released by its own deinit.
        \\fn itself(b: *Box, name: []const u8) !void { const it: Item = .{ .name = try b.gpa.dupe(u8, name) }; errdefer b.gpa.free(it.name); try b.names.append(b.gpa, it.name); try b.sizes.append(b.gpa, name.len); }
        \\fn wrapped(b: *Box, name: []const u8) !void { const it: Item = .{ .name = try b.gpa.dupe(u8, name) }; errdefer b.gpa.free(it.name); try b.rows.append(b.gpa, .{ .item = it }); try b.sizes.append(b.gpa, name.len); }
        \\fn deep(b: *Box, name: []const u8) !void { const it: Row = .{ .key = .{ .bytes = try b.gpa.dupe(u8, name) } }; errdefer b.gpa.free(it.key.bytes); try b.rows.append(b.gpa, it); try b.sizes.append(b.gpa, name.len); }
        \\fn listed(b: *Box) !void { var it: Entry = .{ .list = .empty }; errdefer it.list.deinit(b.gpa); try b.entries.append(b.gpa, it); try b.sizes.append(b.gpa, 1); }
        \\fn pointed(b: *Box) !void { const level = try b.gpa.create(Level); level.* = .{}; errdefer level.items.deinit(b.gpa); try b.levels.append(b.gpa, level); try b.sizes.append(b.gpa, 1); }
    ,
        \\1:123 it.name b.items <- arena.dupe fails
        \\2:102 it.name b.names <- b.sizes.append fails
        \\3:103 it.name b.rows <- b.sizes.append fails
        \\4:112 it.key.bytes b.rows <- b.sizes.append fails
        \\5:65 it.list b.entries <- b.sizes.append fails
        \\6:83 level.items b.levels <- b.sizes.append fails
        \\
    );
}

test "not reported: a field of a parameter, another field stored, the field set anew, the store undone, or nothing after (#429)" {
    try expectKept(
        \\fn param(b: *Box, it: *Item) !void { errdefer b.gpa.free(it.name); try b.ptrs.append(b.gpa, it); try b.sizes.append(b.gpa, 1); }
        \\fn other(b: *Box, name: []const u8) !void { const it: Item = .{ .name = try b.gpa.dupe(u8, name) }; errdefer b.gpa.free(it.name); try b.sizes.append(b.gpa, it.len); try b.sizes.append(b.gpa, 1); }
        \\fn anew(b: *Box, name: []const u8) !void { var it: Item = .{ .name = try b.gpa.dupe(u8, name) }; errdefer b.gpa.free(it.name); try b.items.append(b.gpa, it); it.name = try b.gpa.dupe(u8, name); try b.sizes.append(b.gpa, 1); }
        \\fn emptied(b: *Box, name: []const u8) !void { var it: Item = .{ .name = try b.gpa.dupe(u8, name) }; errdefer b.gpa.free(it.name); try b.items.append(b.gpa, it); it = .{ .name = &.{} }; try b.sizes.append(b.gpa, 1); }
        \\fn undone(b: *Box, name: []const u8) !void { const it: Item = .{ .name = try b.gpa.dupe(u8, name) }; errdefer b.gpa.free(it.name); try b.items.append(b.gpa, it); errdefer _ = b.items.pop(); try b.sizes.append(b.gpa, 1); }
        \\fn last(b: *Box, name: []const u8) !void { const it: Item = .{ .name = try b.gpa.dupe(u8, name) }; errdefer b.gpa.free(it.name); try b.items.append(b.gpa, it); }
        \\fn local(b: *Box, name: []const u8) !void { const it: Item = .{ .name = try b.gpa.dupe(u8, name) }; errdefer b.gpa.free(it.name); var mine: std.ArrayList(Item) = .empty; defer mine.deinit(b.gpa); try mine.append(b.gpa, it); try b.sizes.append(b.gpa, 1); }
    , "");
}

test "an undoing that comes too late or too early, or only frees again, and a file's own variable" {
    try expectKept(
        \\fn late(self: *Store, v: []const u8) !void { const owned = try self.gpa.dupe(u8, v); errdefer self.gpa.free(owned); try self.names.append(self.gpa, owned); try more(); errdefer _ = self.names.pop(); }
        \\fn early(self: *Pool) !void { const conn = try self.pool.create(self.gpa); errdefer self.pool.destroy(conn); errdefer note(conn); self.last = conn; try more(); }
        \\fn again(self: *Store, v: []const u8) !void { const owned = try self.gpa.dupe(u8, v); errdefer self.gpa.free(owned); self.last = owned; errdefer self.gpa.free(owned); try more(); }
        \\fn global(gpa: Allocator) !void { const c = try gpa.create(Conn); errdefer gpa.destroy(c); current = c; try more(); }
        \\var current: ?*Conn = null;
    ,
        \\1:86 owned self.names <- more fails
        \\2:76 conn self.last <- more fails
        \\3:87 owned self.last <- more fails
        \\4:67 c current <- more fails
        \\
    );
}

test "a store, then a return of a call that can fail (#223)" {
    try expectKept(
        \\fn put(self: *Names, name: []const u8) ![]u8 { const owned = try self.gpa.dupe(u8, name); errdefer self.gpa.free(owned); try self.names.append(self.gpa, owned); return self.gpa.dupe(u8, name); }
        \\fn printed(self: *Names, name: []const u8) ![]u8 { const owned = try self.gpa.dupe(u8, name); errdefer self.gpa.free(owned); self.last = owned; return (std.fmt.allocPrint(self.gpa, "{s}", .{name})); }
        \\const Names = struct {
        \\    fn own(self: *Names, name: []const u8) !usize { const owned = try self.gpa.dupe(u8, name); errdefer self.gpa.free(owned); try self.names.append(self.gpa, owned); return self.index(name); }
        \\    fn index(self: *Names, name: []const u8) !usize { _ = self; if (name.len == 0) return error.Empty; return 0; }
        \\};
        \\fn byName(self: *Names, name: []const u8) !usize { const owned = try self.gpa.dupe(u8, name); errdefer self.gpa.free(owned); self.last = owned; return find(name); }
        \\fn find(name: []const u8) error{Empty}!usize { if (name.len == 0) return error.Empty; return 0; }
    ,
        \\1:91 owned self.names <- self.gpa.dupe fails
        \\2:95 owned self.last <- std.fmt.allocPrint fails
        \\4:96 owned self.names <- self.index fails
        \\7:95 owned self.last <- find fails
        \\
    );
}

test "not reported: a return of a call that cannot fail, of one not known, or of the store itself (#223)" {
    try expectKept(
        \\const Names = struct {
        \\    fn counted(self: *Names, name: []const u8) !usize { const owned = try self.gpa.dupe(u8, name); errdefer self.gpa.free(owned); try self.names.append(self.gpa, owned); return self.count(); }
        \\    fn count(self: *Names) usize { return self.names.items.len; }
        \\};
        \\fn looked(self: *Names, name: []const u8) !usize { const owned = try self.gpa.dupe(u8, name); errdefer self.gpa.free(owned); try self.names.append(self.gpa, owned); return self.table.lookup(name); }
        \\fn stored(self: *Names, name: []const u8) !void { const owned = try self.gpa.dupe(u8, name); errdefer self.gpa.free(owned); return self.names.append(self.gpa, owned); }
    , "");
}

test "not reported: a local, a value made from it, undone, or a failure off the store's path" {
    try expectKept(
        \\fn local(gpa: Allocator, v: []const u8) !List { var list: List = .empty; const owned = try gpa.dupe(u8, v); errdefer gpa.free(owned); try list.append(gpa, owned); try more(); return list; }
        \\fn made(self: *S) !void { var refs: List = .empty; errdefer refs.deinit(self.gpa); try refs.append(self.gpa, 1); self.refs = try refs.toOwnedSlice(self.gpa); try more(); }
        \\fn popped(self: *Store, v: []const u8) !void { const owned = try self.gpa.dupe(u8, v); errdefer self.gpa.free(owned); try self.names.append(self.gpa, owned); errdefer _ = self.names.pop(); try more(); }
        \\fn shrunk(self: *Store, v: []const u8) !void { const n = self.names.items.len; errdefer self.names.shrinkRetainingCapacity(n); const owned = try self.gpa.dupe(u8, v); errdefer self.gpa.free(owned); try self.names.append(self.gpa, owned); try more(); }
        \\fn last(self: *Store, v: []const u8) !void { try more(); const owned = try self.gpa.dupe(u8, v); errdefer self.gpa.free(owned); try self.names.append(self.gpa, owned); }
        \\fn branch(self: *Store, v: []const u8, found: bool) !void { const owned = try self.gpa.dupe(u8, v); errdefer self.gpa.free(owned); if (found) { self.names.items[0] = owned; return; } try more(); }
        \\fn other(self: *Store, v: []const u8, found: bool) !void { const owned = try self.gpa.dupe(u8, v); errdefer self.gpa.free(owned); if (found) self.last = owned else try more(); }
        \\fn fresh(gpa: Allocator, v: []const u8) !*Node { const node = try gpa.create(Node); errdefer gpa.destroy(node); const name = try gpa.dupe(u8, v); errdefer gpa.free(name); node.name = name; try more(); return node; }
        \\fn copy(self: *Store, v: []const u8) !void { var names = self.names; const owned = try self.gpa.dupe(u8, v); errdefer self.gpa.free(owned); try names.append(self.gpa, owned); try more(); }
        \\fn handled(self: *Store, v: []const u8) !void { const owned = try self.gpa.dupe(u8, v); errdefer self.gpa.free(owned); try self.names.append(self.gpa, owned); self.flush() catch {}; }
        \\fn init(self: *Term, gpa: Allocator) !void { const buf = try gpa.alloc(u8, 4); errdefer gpa.free(buf); self.* = .{ .buf = buf }; try self.spawn(); }
        \\fn initFields(self: *Term, gpa: Allocator) !void { self.* = .{}; const buf = try gpa.alloc(u8, 4); errdefer gpa.free(buf); self.buf = buf; try self.spawn(); }
        \\fn initOwned(self: *Term, gpa: Allocator) !void { const buf = try gpa.alloc(u8, 4); errdefer gpa.free(buf); self.buf = buf; try self.spawn(); }
        \\fn deferred(self: *Store, v: []const u8) !void { const staging = try self.gpa.dupe(u8, v); errdefer self.gpa.free(staging); self.pending = staging; defer self.pending = null; try more(); }
        \\fn disowned(self: *Pool) !void { const conn = try self.pool.create(self.gpa); errdefer self.pool.destroy(conn); self.list.insert(conn); errdefer self.disown(conn); try more(); }
        \\fn setup(self: *Term, gpa: Allocator) !void { self.* = .{}; const buf = try gpa.alloc(u8, 4); errdefer gpa.free(buf); self.buf = buf; try self.spawn(); }
        \\fn inner(self: *Store, v: []const u8) !void { { const owned = try self.gpa.dupe(u8, v); errdefer self.gpa.free(owned); self.last = owned; } try more(); }
        \\fn Pooled(comptime T: type) type { return struct { fn add(gpa: Allocator) !void { const c = try gpa.create(T); errdefer gpa.destroy(c); try T.all.append(gpa, c); try more(); } }; }
        \\fn inIf(self: *Store, gpa: Allocator) !void { var mine: List = .empty; if (self.job) |j| { const c = try gpa.create(Conn); errdefer gpa.destroy(c); try mine.append(gpa, c); try j.run(); } mine.deinit(gpa); }
        \\fn inWhile(self: *Store, gpa: Allocator) !void { var mine: List = .empty; while (self.head) |j| { const c = try gpa.create(Conn); errdefer gpa.destroy(c); try mine.append(gpa, c); try j.run(); } mine.deinit(gpa); }
        \\fn elsewhere(gpa: Allocator) !void { const c = try gpa.create(Conn); errdefer gpa.destroy(c); try registry.all.append(gpa, c); try more(); }
        \\const registry = @import("registry.zig");
        \\var shared: List = .empty;
        \\test "kept" { const c = try gpa.create(Conn); errdefer gpa.destroy(c); try shared.append(gpa, c); try more(); }
        \\fn shadowed(self: *Pool, items: []*Entry) !void { for (items) |entry| self.kept.appendAssumeCapacity(entry); const entry = try self.gpa.create(Entry); errdefer self.gpa.destroy(entry); try more(); return; }
    , "");
}

test "a local emptied after the store leaves the errdefer freeing that, one emptied after the failure does not (#86)" {
    try expectKept(
        \\fn retain(gpa: Allocator, result: *Lowered, n: usize, fail: bool) !void { var procs = try List.initCapacity(gpa, n); errdefer procs.deinit(gpa); result.procs.deinit(gpa); result.procs = procs; procs = .empty; if (fail) return error.Failed; }
        \\fn late(gpa: Allocator, result: *Lowered, fail: bool) !void { var procs = try List.initCapacity(gpa, 4); errdefer procs.deinit(gpa); result.procs = procs; if (fail) return error.Failed; procs = .empty; }
    ,
        \\2:106 procs result.procs <- it returns error.Failed
        \\
    );
}

test "an errdefer frees what an optional the function set holds, and leaves it set" {
    try expectKept(
        \\const Surface = struct {
        \\    search: ?Search = null,
        \\    job: ?Job = null,
        \\    other: ?Job = null,
        \\    fn deinit(self: *Surface) void { if (self.search) |*s| s.deinit(); if (self.job) |*j| j.deinit(); }
        \\    fn start(self: *Surface) !void { self.search = .{ .state = try .init(self.alloc), .thread = undefined }; const s: *Search = &self.search.?; errdefer s.state.deinit(); s.thread = try .spawn(.{}, run, .{&s.state}); }
        \\    fn direct(self: *Surface, gpa: Allocator) !void { self.job = try .init(gpa); errdefer self.job.?.deinit(gpa); try self.job.?.run(); }
        \\    fn aliased(self: *Surface, gpa: Allocator) !void { self.job = try .init(gpa); const j = &self.job.?; errdefer j.deinit(gpa); try j.run(); }
        \\};
    ,
        \\6:145 s.state self.search <- .spawn fails
        \\7:82 self.job.? self.job <- self.job.?.run fails
        \\8:106 j self.job <- j.run fails
        \\
    );
}

test "not reported: the optional reset, not set here, not deinit'd, made by an init, a copy, or nothing after" {
    try expectKept(
        \\const Surface = struct {
        \\    job: ?Job = null,
        \\    other: ?Job = null,
        \\    fn deinit(self: *Surface) void { if (self.job) |*j| j.deinit(); }
        \\    fn reset(self: *Surface, gpa: Allocator) !void { self.job = try .init(gpa); errdefer { self.job.?.deinit(gpa); self.job = null; } try self.job.?.run(); }
        \\    fn resetFirst(self: *Surface, gpa: Allocator) !void { self.job = try .init(gpa); errdefer self.job = null; errdefer self.job.?.deinit(gpa); try self.job.?.run(); }
        \\    fn notSet(self: *Surface, gpa: Allocator) !void { errdefer self.job.?.deinit(gpa); try self.job.?.run(); }
        \\    fn unnamed(self: *Surface, gpa: Allocator) !void { self.other = try .init(gpa); errdefer self.other.?.deinit(gpa); try self.other.?.run(); }
        \\    fn initJob(self: *Surface, gpa: Allocator) !void { self.job = try .init(gpa); errdefer self.job.?.deinit(gpa); try self.job.?.run(); }
        \\    fn copied(self: *Surface, gpa: Allocator) !void { self.job = try .init(gpa); var j = self.job.?; errdefer j.deinit(gpa); try j.run(); }
        \\    fn setAfter(self: *Surface, gpa: Allocator) !void { errdefer self.job.?.deinit(gpa); self.job = try .init(gpa); try self.job.?.run(); }
        \\    fn ofLocal(gpa: Allocator) !void { var s: Surface = .{}; s.job = try .init(gpa); errdefer s.job.?.deinit(gpa); try s.job.?.run(); }
        \\    fn last(self: *Surface, gpa: Allocator) !void { self.job = try .init(gpa); errdefer self.job.?.deinit(gpa); self.job.?.go(); }
        \\};
        \\fn local(gpa: Allocator) !void { var job: ?Job = try .init(gpa); errdefer job.?.deinit(gpa); try job.?.run(); }
    , "");
}

test "a failure after a store: an error a switch prong captured (#468), not past a path that never returns (#475)" {
    try expectKept(
        \\fn prong(self: *S, gpa: Allocator) !?*Conn { const c = try gpa.create(Conn); errdefer gpa.destroy(c); try self.list.append(gpa, c); step() catch |err| switch (err) { error.Two => return null, else => |e| return e }; return c; }
        \\fn exits(self: *S, gpa: Allocator, bad: bool) !void { const c = try gpa.create(Conn); errdefer gpa.destroy(c); if (bad) { self.conn = c; self.run(); std.process.exit(0); } try work(); }
    ,
        \\1:78 c self.list <- it returns e
        \\
    );
}

test "not reported: a map that copies what it is given, or a put of the file's own (#469)" {
    try expectKept(
        \\const Store = struct {
        \\    fn put(s: *Store, k: []const u8) !void { try s.list.append(s.gpa, try s.gpa.dupe(u8, k)); }
        \\};
        \\fn env(gpa: Allocator, map: *std.process.Environ.Map, name: []const u8) ![]u8 { const v = try gpa.dupe(u8, name); errdefer gpa.free(v); try map.put("NAME", v); try work(); return v; }
        \\fn buf(gpa: Allocator, name: []const u8) ![]u8 { var map = std.BufMap.init(gpa); defer map.deinit(); const v = try gpa.dupe(u8, name); errdefer gpa.free(v); try map.put("NAME", v); try work(); return v; }
        \\fn own(gpa: Allocator, store: *Store, name: []const u8) ![]u8 { const v = try gpa.dupe(u8, name); errdefer gpa.free(v); try store.put(v); try work(); return v; }
        \\fn emptied(gpa: Allocator, self: *S) !void { var list = try make(gpa); errdefer list.deinit(gpa); self.list = list; list, self.n = .{ .empty, 1 }; try work(); }
    , "");
}

test "kept in one of the places a destructuring stores to, and a map that keeps it (#469, #490)" {
    try expectKept(
        \\fn pair(gpa: Allocator, self: *S) !void { const v = try gpa.dupe(u8, "a"); errdefer gpa.free(v); self.n, self.name = .{ 1, v }; try work(); }
        \\fn map(gpa: Allocator, all: *std.StringHashMap([]u8)) !void { const v = try gpa.dupe(u8, "a"); errdefer gpa.free(v); try all.put("NAME", v); try work(); }
    ,
        \\1:76 v self.name <- work fails
        \\2:96 v all <- work fails
        \\
    );
}
