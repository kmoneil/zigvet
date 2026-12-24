//! Rule nineteen, leak: a local released by hand later in its block, or by
//! a `defer` or `errdefer` written there, with something between that can
//! fail and no `defer` before it to release it.
//!
//!     var stmt = try prepare(gpa);
//!     try stmt.bind(v); // fails: the function returns without finalizing stmt
//!     stmt.finalize();
//!
//! When `bind` fails, the error leaves the function before the `finalize`,
//! and what `prepare` made is never released. It compiles clean in every
//! build mode and goes wrong only when the step between fails, the path
//! tests seldom take; the debugging allocator says "leaked" only in a test
//! that makes it fail. It is unlock's shape, with a resource for the lock.
//!
//! What is made is a local whose initializer is a call that can fail,
//! under `try` or `catch` (`try prepare(gpa)`, `try gpa.alloc(u8, n)`),
//! or an empty value (`.empty`, `.{}`, an `init` that cannot fail), which
//! holds nothing until something is put in it. What releases it is a
//! statement later in the same block, not under `try`: a call on it whose
//! name is a release word (`stmt.finalize()`, `file.close(io)`), or one
//! handed it, as its only argument or one after the first, whose name is
//! or has one, an allocator's (`gpa.free(buf)`), a namespace's
//! (`posix.close(fd)`, `c.sqlite3_finalize(stmt)`) or a function's. The
//! words are `deinit`, `finalize`, `close`, `destroy`, `free`, `release`
//! and `unmap`, each a word of the name. What an allocator's `create(T)`
//! made only `destroy` releases, and what its `alloc` made only `free`.
//! The release may be in each branch of a statement there, an `if` with an
//! `else` or a `switch`, when every branch releases it. Or, when the
//! function returns or stores the local on some path, on any path of a
//! statement there (#292):
//!
//!     var tree = try Ast.parse(gpa, text, .{});
//!     _ = try other(); // fails: tree is neither released nor returned
//!     if (tree.errors.len > 0) {
//!         tree.deinit(gpa);
//!         return error.Bad;
//!     }
//!     return tree;
//!
//! What is not released is handed out, so it is the function's own until
//! then. When the release is in a branch, what comes before it on the way
//! there counts too: the condition that picks the branch, which runs
//! before any (`if (try other()) |_|`), and a statement before the release
//! in the branch (`if (bad) { try log(); tree.deinit(gpa); ... }`, #294).
//!
//! The release may also be a `defer` or `errdefer` written after the step
//! that can fail, which has not run when that step returns the error
//! (#339):
//!
//!     const p = try gpa.create(u32);
//!     p.* = try mayFail(x); // fails: the defer below has not run
//!     defer gpa.destroy(p);
//!
//! It is reported at the first statement between that can fail with an
//! error, a `try`, a `return error.X`, or a `return` of what a `catch` or
//! an `else |err|` caught, on a path that does not release it first; for
//! an empty value, after the first statement that uses it, other than one
//! that sets a field of it to a value with no call in it.
//!
//! A first use that hands the empty value's address to a call under `try`
//! is itself a failure that leaks (#437): the call fills it through the
//! pointer, and one that fails part way leaves what it had put in.
//!
//!     var list: std.ArrayList([]u8) = .empty;
//!     try addAll(gpa, &list, names); // fails on the second name
//!     defer freeAll(gpa, &list);
//!
//! Not reported: a local a `defer` or `errdefer` names before the failure,
//! in its block or a block around the failure (#183); one released before
//! the failure on a path that goes on to it (`if (!work.begun)
//! work.destroy();`); a failure in an `if` taken only when it is empty
//! (`if (versions.len == 0)`); one assigned to between, or stored on the
//! failing path; a failure in a `return` that hands it on; one made from a
//! name, a field, a call that cannot fail or one under `orelse`, a view
//! more often than something new; one made with an arena or released into one, which frees it with
//! the rest; a value's method with a release word in a longer name
//! (`self.codegen.freeGeneral(reg)`), which releases what the value keeps;
//! a failed `expect`, which ends the test it is in; and code in a `test`
//! block, where a failure ends the test.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const kept = @import("kept.zig");
const paths = @import("paths.zig");
const refill = @import("refill.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const torn = @import("torn.zig");
const types = @import("types.zig");
const unlock = @import("unlock.zig");

/// Appends a finding for every local left unreleased by an error between
/// it and its release by hand. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: types.Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    var rule: Rule = .{ .arena = arena, .tree = tree, .types = t };
    for (0..tree.nodes.len) |i| {
        const block: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, block) orelse continue;
        for (statements, 0..) |statement, at| {
            const decl = tree.fullVarDecl(statement) orelse continue;
            const made = making(tree, decl.ast.init_node.unwrap() orelse continue) orelse continue;
            const name = tree.tokenSlice(decl.ast.mut_token + 1);
            rule.paired = made.release;
            const release = try rule.released(statements, at, name) orelse continue;
            const point = try rule.leakedAt(statements[at + 1 .. release.at + 1], name, made.empty, release) orelse continue;
            if (t.inTest(statement)) continue;
            const release_source = tree.getNodeSource(release.call);
            try findings.append(arena, .{
                .offset = tree.tokenStart(tree.firstToken(point)),
                .hint = try hintFor(arena, t, statements[at + 1 ..], name, release),
                .detail = .{ .leak = .{
                    .local = name,
                    .release = if (release.deferred) |keyword| try arena.print("{s} {s}", .{ keyword, release_source }) else release_source,
                    .fails = unlock.what(tree, point),
                } },
            });
        }
    }
}

/// `call`, a release, as a `defer` can run it: with the `_ =` or the
/// `catch` it is written with, which a result needs there too, and a
/// `catch {}` for the `try` that a `defer` cannot hold (#471).
fn deferrable(arena: Allocator, t: types.Types, call: Node.Index) Allocator.Error![]const u8 {
    const tree = t.tree;
    const text = tree.getNodeSource(call);
    const parent = t.parents[@backingInt(call)].unwrap() orelse return text;
    return switch (tree.nodeTag(parent)) {
        .assign => if (syntax.isName(tree, tree.nodeData(parent).node_and_node[0], "_")) tree.getNodeSource(parent) else text,
        .@"catch" => if (tree.nodeData(parent).node_and_node[0] != call) text else if (torn.returns(tree, parent)) try arena.print("{s} catch {{}}", .{text}) else tree.getNodeSource(parent),
        .@"try" => try arena.print("{s} catch {{}}", .{text}),
        else => text,
    };
}

/// What to do about a local left unreleased by its `release`, with
/// `later` the statements after it is made: move a `defer` or `errdefer`
/// written too late up, or release it in a `defer` written right after it
/// is made, an `errdefer` when the function hands it out or stores it.
fn hintFor(arena: Allocator, t: types.Types, later: []const Node.Index, name: []const u8, release: Release) Allocator.Error![]const u8 {
    const release_source = try deferrable(arena, t, release.call);
    if (release.deferred) |keyword| {
        return arena.print("move the `{s}` up to right after it is made (`{s} {s};`), so a failure cannot skip it", .{ keyword, keyword, release_source });
    }
    if (handedOut(t, later, name) or storedIn(t, later, name)) {
        return arena.print("release it in an `errdefer` right after it is made (`errdefer {s};`), so a failure cannot skip it", .{release_source});
    }
    return arena.print("release it in a `defer` right after it is made (`defer {s};`, in place of the {s} below), so a failure cannot skip it", .{ release_source, if (release.branched) "ones" else "one" });
}

/// What a local's initializer makes: what a call that can fail returns
/// (`try prepare(gpa)`, `open(path) catch ...`), or an empty value that
/// holds nothing until something is put in it. Null for anything else: a
/// call that cannot fail, or one under `orelse`, returns a view of what
/// something else owns more often than something new
/// (`self.allocatedSlice()`, `map.get(key) orelse ...`), and a name or a
/// field is a copy. So is anything made with an arena
/// (`ArenaAllocator.init(ctx.arena)`), which frees it with the rest.
const Made = struct {
    empty: bool,
    /// The release its maker pairs with, if it says: `destroy` for an
    /// allocator's `create`, `free` for its `alloc` and the like.
    release: ?[]const u8 = null,
};

/// Where a local is released by hand: the statement of its block that
/// does, at `at`, the release itself, whether it is in a branch, and,
/// when that statement is a `defer` or `errdefer` written after a step
/// that can fail, which of the two (#339).
const Release = struct { at: usize, call: Node.Index, branched: bool, deferred: ?[]const u8 = null };

fn making(tree: *const Ast, init: Node.Index) ?Made {
    var node = init;
    var fallible = false;
    while (true) switch (tree.nodeTag(node)) {
        .@"try" => {
            fallible = true;
            node = tree.nodeData(node).node;
        },
        .@"catch" => {
            fallible = true;
            node = tree.nodeData(node).node_and_node[0];
        },
        .grouped_expression => node = tree.nodeData(node).node_and_token[0],
        else => break,
    };
    switch (tree.nodeTag(node)) {
        // `.empty`, `.init`.
        .enum_literal => return .{ .empty = true },
        .field_access => {
            const field = tree.tokenSlice(tree.nodeData(node).node_and_token[1]);
            return if (std.mem.eql(u8, field, "empty")) .{ .empty = true } else null;
        },
        else => {},
    }
    var init_buffer: [2]Node.Index = undefined;
    if (tree.fullStructInit(&init_buffer, node)) |struct_init| return if (struct_init.ast.fields.len == 0) .{ .empty = true } else null;
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return null;
    if (madeInArena(tree, call)) return null;
    const callee = syntax.lastName(tree, call.ast.fn_expr) orelse return if (fallible) .{ .empty = false } else null;
    // `ArenaAllocator.init(gpa)`: an `init` that cannot fail has made
    // nothing it could fail to make.
    if (!fallible) return if (std.mem.eql(u8, callee, "init")) .{ .empty = true } else null;
    const release = pairedRelease(callee) orelse return .{ .empty = false };
    // An allocator's `create(T)`, not an API's `schema.create(.{ ... })`.
    if (std.mem.eql(u8, callee, "create") and (call.ast.params.len != 1 or !isType(tree, call.ast.params[0]))) return .{ .empty = false };
    return .{ .empty = false, .release = release };
}

/// Whether `node` is written as a type is: a primitive (`u8`), a name or
/// a field written with a capital (`Shot`, `sim.Sim`), a call of one
/// (`List(u8)`), or a builtin (`@This()`).
fn isType(tree: *const Ast, node: Node.Index) bool {
    switch (tree.nodeTag(node)) {
        .identifier => {
            const name = tree.tokenSlice(tree.nodeMainToken(node));
            return std.ascii.isUpper(name[0]) or std.zig.primitives.isPrimitive(name);
        },
        .field_access => return std.ascii.isUpper(tree.tokenSlice(tree.nodeData(node).node_and_token[1])[0]),
        .builtin_call, .builtin_call_comma, .builtin_call_two, .builtin_call_two_comma => return true,
        else => {},
    }
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return false;
    return isType(tree, call.ast.fn_expr);
}

const Rule = struct {
    arena: Allocator,
    tree: *const Ast,
    types: types.Types,
    /// The names the file declares at its top level, which a call through
    /// is a call through a namespace (`posix.close(fd)`), and `std`.
    namespaces: ?std.StringHashMapUnmanaged(void) = null,
    /// The one release the local at hand pairs with, if its maker says:
    /// what `create` made is released by `destroy`, not by its `deinit`,
    /// which releases what its `init` made.
    paired: ?[]const u8 = null,

    /// Where the local `name`, made by `statements[at]`, is released by
    /// hand: a later statement that releases it, or one each branch of
    /// which does (#117). Or, when the function returns or stores it, the
    /// first later statement that releases it on any path (#292), as
    /// `if (bad) { tree.deinit(gpa); return error.Bad; }` before
    /// `return tree;`: what is not released is handed out, so it is the
    /// function's own until then.
    fn released(r: *Rule, statements: []const Node.Index, at: usize, name: []const u8) Allocator.Error!?Release {
        const later = statements[at + 1 ..];
        const naming = r.types.mentioning(later, name);
        var whole = naming;
        while (whole.next()) |k| {
            const statement = later[k];
            const place = at + 1 + k;
            if (try r.releaseIn(statement, name)) |call| return .{ .at = place, .call = call, .branched = false };
            if (try r.releasedInEach(statement, name)) |call| return .{ .at = place, .call = call, .branched = true };
            if (try r.deferredRelease(statement, name)) |call| return .{ .at = place, .call = call, .branched = false, .deferred = r.tree.tokenSlice(r.tree.nodeMainToken(statement)) };
        }
        var parts = naming;
        while (parts.next()) |k| {
            const call = try r.releasedWithin(later[k], name) orelse continue;
            if (!handedOut(r.types, later, name) and !storedIn(r.types, later, name)) return null;
            return .{ .at = at + 1 + k, .call = call, .branched = true };
        }
        return null;
    }

    /// The release of the local `name` that `statement` makes when it is a
    /// `defer` or an `errdefer`: `defer gpa.destroy(p);`, or a statement of
    /// its block that releases it. Written after a step that can fail, it
    /// has not run when that step returns the error, so it is a release
    /// that comes too late, as one by hand is (#339).
    fn deferredRelease(r: *Rule, statement: Node.Index, name: []const u8) Allocator.Error!?Node.Index {
        switch (r.tree.nodeTag(statement)) {
            .@"defer", .@"errdefer" => return r.releasedInBranch(r.tree.nodeData(statement).node, name),
            else => return null,
        }
    }

    /// The first release of the local `name` anywhere in `statement`, on
    /// whatever path, outside a `defer` and not under `try`.
    fn releasedWithin(r: *Rule, statement: Node.Index, name: []const u8) Allocator.Error!?Node.Index {
        const tree = r.tree;
        if (!mentionsWithRelease(tree, statement, name)) return null;
        var nodes = r.types.within(statement, .no_defers);
        // Each `try` comes before what it tries.
        var tried: std.ArrayList(Node.Index) = .empty;
        while (nodes.next()) |node| {
            if (tree.nodeTag(node) == .@"try") try tried.append(r.arena, tree.nodeData(node).node);
            if (std.mem.findScalar(Node.Index, tried.items, node) != null) continue;
            if (try r.releases(node, name)) return node;
        }
        return null;
    }

    /// The first failure that leaks the local `name`, in `statements`, the
    /// ones after it is made up to the one that holds its release,
    /// `release`: in those between, or, when the release is in a branch,
    /// in that statement on a path that has not released or stored it
    /// first: the condition that picks the branch (#292), a statement before
    /// the release in it (`if (bad) { try log(); tree.deinit(gpa); ... }`),
    /// or one in another branch, or later in a loop's body (#294). Nothing
    /// after a `defer` that names it, or once it is assigned to; and for one
    /// made `empty`, nothing before the first statement that uses it.
    fn leakedAt(r: *Rule, statements: []const Node.Index, name: []const u8, empty: bool, release: Release) Allocator.Error!?Node.Index {
        const tree = r.tree;
        const end = statements[statements.len - 1];
        const between = statements[0 .. statements.len - 1];
        // How many of them come before it holds anything.
        var held: usize = 0;
        if (assigns(r.types, between, name)) return null;
        // Made empty, it holds nothing until the first statement that uses
        // it, so a failure there leaks nothing.
        if (empty) {
            var using = r.types.mentioning(between, name);
            const first = while (using.next()) |k| {
                if (!setsField(tree, between[k], name)) break k;
            } else return null;
            // A call handed its address fills it, and one that fails part
            // way leaves what it had put in (#437).
            held = if (try r.filledBy(between[first], name)) first else first + 1;
        }
        // One that settles it, a `defer` or `errdefer` that names it among
        // them, settles it for all that follow (#470).
        for (between, 0..) |statement, k| {
            if (k >= held) if (try r.failureIn(statement, statement, name)) |point| return point;
            if (r.types.mentions(statement, name) and try r.settles(statement, name)) return null;
        }
        // A release that is the statement itself has no way to it.
        return if (release.branched) try r.failureIn(end, end, name) else null;
    }

    /// Whether `statement` hands the address of the local `name` to a call
    /// under `try` (`try addAll(gpa, &list, names);`): the call fills it
    /// through the pointer, and when it fails part way, what it had put in
    /// is the caller's to release (#437).
    fn filledBy(r: *Rule, statement: Node.Index, name: []const u8) Allocator.Error!bool {
        const tree = r.tree;
        var nodes = r.types.within(statement, .no_defers);
        while (nodes.next()) |node| {
            if (tree.nodeTag(node) != .@"try") continue;
            var buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&buffer, syntax.stripped(tree, tree.nodeData(node).node)) orelse continue;
            for (call.ast.params) |param| {
                if (tree.nodeTag(param) == .address_of and syntax.isName(tree, tree.nodeData(param).node, name)) return true;
            }
        }
        return false;
    }

    /// The call `statement` is, if it releases the local `name`: as
    /// written alone, with a `catch`, or assigned to `_`. One under `try`
    /// is a step that can fail, as a builder's `try scope.finalize()`,
    /// rather than a release, which in Zig does not.
    fn releaseIn(r: *Rule, statement: Node.Index, name: []const u8) Allocator.Error!?Node.Index {
        const tree = r.tree;
        var node = statement;
        while (true) switch (tree.nodeTag(node)) {
            .@"catch" => node = tree.nodeData(node).node_and_node[0],
            .assign => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                if (!syntax.isName(tree, lhs, "_")) return null;
                node = rhs;
            },
            else => break,
        };
        return if (try r.releases(node, name)) node else null;
    }

    /// The first release of the local `name` in `statement`, when it is an
    /// `if` with an `else`, or a `switch`, every branch of which releases
    /// it: `if (keep) file.close(io) else { file.close(io); try remove(); }`.
    /// A branch that does not is a path where the function may mean to
    /// keep it.
    fn releasedInEach(r: *Rule, statement: Node.Index, name: []const u8) Allocator.Error!?Node.Index {
        const tree = r.tree;
        switch (tree.nodeTag(statement)) {
            .@"if" => {
                const full = tree.fullIf(statement).?;
                const first = try r.releasedInBranch(full.ast.then_expr, name) orelse return null;
                _ = try r.releasedInBranch(full.ast.else_expr.unwrap() orelse return null, name) orelse return null;
                return first;
            },
            .@"switch", .switch_comma => {
                var first: ?Node.Index = null;
                for (tree.fullSwitch(statement).?.ast.cases) |case| {
                    const found = try r.releasedInBranch(tree.fullSwitchCase(case).?.ast.target_expr, name) orelse return null;
                    if (first == null) first = found;
                }
                return first;
            },
            else => return null,
        }
    }

    /// The first release of the local `name` in `branch`: the branch
    /// itself, or a statement of its block, or one in each branch of
    /// either (`else if`).
    fn releasedInBranch(r: *Rule, branch: Node.Index, name: []const u8) Allocator.Error!?Node.Index {
        var buffer: [2]Node.Index = undefined;
        const statements = r.tree.blockStatements(&buffer, branch) orelse (&branch)[0..1];
        for (statements) |statement| {
            if (try r.releaseIn(statement, name)) |call| return call;
            if (try r.releasedInEach(statement, name)) |call| return call;
        }
        return null;
    }

    /// Whether `node` is a call that releases the local `name`: one whose
    /// name is a release word called on it (`stmt.finalize()`), or one
    /// whose name is or has a release word, handed it as its only argument
    /// or one after the first, the first being most often what it releases
    /// into: an allocator's (`gpa.free(buf)`), a namespace's
    /// (`posix.close(fd)`, `c.sqlite3_finalize(stmt)`), or a function's
    /// (`release(ctx, &frame)`). A value's method with a release word in a
    /// longer name releases what the value keeps more often than what it
    /// is handed (`self.codegen.freeGeneral(reg)` hands a register back to
    /// a pool), and is not one.
    fn releases(r: *Rule, node: Node.Index, name: []const u8) Allocator.Error!bool {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse return false;
        const callee = syntax.lastName(tree, call.ast.fn_expr) orelse return false;
        const word = releaseWord(callee) orelse return false;
        if (r.paired) |paired| if (!std.mem.eql(u8, callee, paired)) return false;
        if (intoArena(tree, call)) return false;
        // `a.free(x)`, `a.destroy(x)`, `a.rawFree(x, ...)` and `x.deinit()`.
        if (refill.releaseCall(r.types, node)) |found| return syntax.isName(tree, syntax.stripped(tree, found[1]), name);
        if (tree.nodeTag(call.ast.fn_expr) == .field_access) {
            const receiver = tree.nodeData(call.ast.fn_expr).node_and_token[0];
            if (word == .whole and syntax.isName(tree, syntax.stripped(tree, receiver), name)) return true;
            if (!try r.isNamespace(receiver)) return false;
        }
        const params = if (call.ast.params.len > 1) call.ast.params[1..] else call.ast.params;
        for (params) |param| if (syntax.isName(tree, syntax.stripped(tree, param), name)) return true;
        return false;
    }

    /// Whether `receiver` is reached from a name the file declares at its
    /// top level, or `std`: a namespace rather than a value.
    fn isNamespace(r: *Rule, receiver: Node.Index) Allocator.Error!bool {
        const tree = r.tree;
        const root = kept.rootOf(tree, receiver) orelse return false;
        const name = tree.tokenSlice(tree.nodeMainToken(root));
        if (std.mem.eql(u8, name, "std")) return true;
        if (r.namespaces == null) {
            var names: std.StringHashMapUnmanaged(void) = .empty;
            for (tree.rootDecls()) |decl_node| {
                const decl = tree.fullVarDecl(decl_node) orelse continue;
                try names.put(r.arena, tree.tokenSlice(decl.ast.mut_token + 1), {});
            }
            r.namespaces = names;
        }
        return r.namespaces.?.contains(name);
    }

    /// The first error exit in `root`, which is `statement` or a part of
    /// it, on a path that does not release the local `name` first: a
    /// `try`, a `return error.X`, or a `return` of what a capture caught.
    /// A failed `expect` ends the test it is in, and is not one.
    fn failureIn(r: *Rule, root: Node.Index, statement: Node.Index, name: []const u8) Allocator.Error!?Node.Index {
        const tree = r.tree;
        var nodes = r.types.within(root, .no_defers);
        var first: ?Node.Index = null;
        while (nodes.next()) |node| {
            const fails = switch (tree.nodeTag(node)) {
                .@"try" => !std.mem.startsWith(u8, unlock.what(tree, node), "expect") and
                    std.mem.find(u8, unlock.what(tree, node), ".expect") == null,
                .@"return" => paths.returnsError(r.types, node),
                else => false,
            };
            if (!fails or try r.handledBefore(node, statement, name)) continue;
            // `return try self.makeDeferred(face, ...)` hands it on.
            if (r.returned(node) and r.types.mentions(node, name)) continue;
            if (first == null or tree.nodeMainToken(node) < tree.nodeMainToken(first.?)) first = node;
        }
        return first;
    }

    /// Whether `node` is what a `return` returns, or under it.
    fn returned(r: *Rule, node: Node.Index) bool {
        var up: ?Node.Index = node;
        while (up) |n| : (up = r.types.parents[@backingInt(n)].unwrap()) {
            switch (r.tree.nodeTag(n)) {
                .@"return" => return true,
                .fn_decl, .test_decl => return false,
                else => {},
            }
        }
        return false;
    }

    /// Whether, on the way from `statement` down to `node`, something
    /// settles the local `name` before `node` is reached (`settledBy`).
    fn handledBefore(r: *Rule, node: Node.Index, statement: Node.Index, name: []const u8) Allocator.Error!bool {
        var child = node;
        while (child != statement) {
            const parent = r.types.parents[@backingInt(child)].unwrap() orelse return false;
            if (try r.settledBy(parent, child, name)) return true;
            child = parent;
        }
        return false;
    }

    /// Whether `parent`, on the way down to its part `child`, settles the
    /// local `name`: a block whose statement before `child` releases it
    /// (`else => { stmt.finalize(); return err; }`), or does on some path
    /// that goes on to `child`, with no `return`, `break` or `continue`
    /// (`if (!work.begun) work.destroy();`, a path its author settled),
    /// stores it, or is a `defer` or `errdefer` that names it, which runs
    /// when the error leaves that block (`{ errdefer close(fd); try
    /// write(fd); }`, #183); or an `if` that takes the way only when it is
    /// empty (`if (versions.len == 0) return error.None;`), with nothing in
    /// it to release.
    fn settledBy(r: *Rule, parent: Node.Index, child: Node.Index, name: []const u8) Allocator.Error!bool {
        const tree = r.tree;
        if (tree.fullIf(parent)) |full| return child == full.ast.then_expr and isEmptyTest(tree, full.ast.cond_expr, name);
        var buffer: [2]Node.Index = undefined;
        const inner = tree.blockStatements(&buffer, parent) orelse return false;
        for (inner) |s| {
            if (s == child) return false;
            if (try r.settles(s, name)) return true;
        }
        return false;
    }

    /// Whether `statement` settles the local `name` for what follows it in
    /// its block, as `settledBy` says.
    fn settles(r: *Rule, statement: Node.Index, name: []const u8) Allocator.Error!bool {
        const tree = r.tree;
        if (try r.releaseIn(statement, name) != null or stores(r.types, statement, name)) return true;
        if (isDeferred(tree, statement) and r.types.mentions(statement, name)) return true;
        return !exits(tree, statement) and try r.releasedWithin(statement, name) != null;
    }
};

/// Whether `statement` is a `defer` or an `errdefer`. One that names a
/// local covers what follows it in its block, whether it releases it or
/// hands it back (`errdefer self.definitions.restore(gpa, &snapshot);`).
fn isDeferred(tree: *const Ast, statement: Node.Index) bool {
    return switch (tree.nodeTag(statement)) {
        .@"defer", .@"errdefer" => true,
        else => false,
    };
}

/// Whether a release word is all of `name` (`finalize`) or one word of it,
/// split at `_` and where a capital follows a small letter
/// (`sqlite3_finalize`, `destroyWindow`): not `closest` or `freeze`.
const Word = enum { whole, part };

fn releaseWord(name: []const u8) ?Word {
    const words = [_][]const u8{ "deinit", "finalize", "close", "destroy", "free", "release", "unmap", "munmap" };
    var start: usize = 0;
    while (start < name.len) {
        var stop = start + 1;
        while (stop < name.len and name[stop] != '_' and !(std.ascii.isUpper(name[stop]) and std.ascii.isLower(name[stop - 1]))) stop += 1;
        for (words) |word| {
            if (std.ascii.eqlIgnoreCase(name[start..stop], word)) return if (start == 0 and stop == name.len) .whole else .part;
        }
        start = if (stop < name.len and name[stop] == '_') stop + 1 else stop;
    }
    return null;
}

/// Whether `call` releases into an arena (`cells.deinit(p.arena)`,
/// `arena.free(buf)`), which frees nothing the arena will not.
fn intoArena(tree: *const Ast, call: Ast.full.Call) bool {
    for (call.ast.params) |param| if (namesArena(tree, param)) return true;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return false;
    const callee = syntax.lastName(tree, call.ast.fn_expr).?;
    if (!std.mem.eql(u8, callee, "free") and !std.mem.eql(u8, callee, "destroy") and !std.mem.eql(u8, callee, "rawFree")) return false;
    return namesArena(tree, tree.nodeData(call.ast.fn_expr).node_and_token[0]);
}

/// Whether `call` makes what it makes with an arena: one is handed to it
/// (`ArenaAllocator.init(ctx.arena)`), or it is an arena's own allocation
/// (`arena.alloc(u8, n)`).
fn madeInArena(tree: *const Ast, call: Ast.full.Call) bool {
    for (call.ast.params) |param| if (namesArena(tree, param)) return true;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return false;
    const callee = syntax.lastName(tree, call.ast.fn_expr).?;
    if (pairedRelease(callee) == null) return false;
    return namesArena(tree, tree.nodeData(call.ast.fn_expr).node_and_token[0]);
}

/// The release an allocator's maker pairs with: `destroy` for `create`,
/// `free` for `alloc` and the like.
fn pairedRelease(maker: []const u8) ?[]const u8 {
    if (std.mem.eql(u8, maker, "create")) return "destroy";
    const freed = [_][]const u8{ "alloc", "alignedAlloc", "allocSentinel", "dupe", "dupeZ", "allocPrint", "allocPrintSentinel", "realloc", "toOwnedSlice", "toOwnedSliceSentinel" };
    for (freed) |made| if (std.mem.eql(u8, maker, made)) return "free";
    return null;
}

fn namesArena(tree: *const Ast, node: Node.Index) bool {
    return std.ascii.findIgnoreCase(tree.getNodeSource(node), "arena") != null;
}

/// Whether `statement` stores the local `name` somewhere else, an
/// assignment whose value names it: `self.stmt = stmt;`,
/// `out.* = .{ .stmt = stmt };`.
fn stores(t: types.Types, statement: Node.Index, name: []const u8) bool {
    const tree = t.tree;
    var nodes = t.within(statement, .no_defers);
    while (nodes.next()) |node| {
        var places = syntax.stores(tree, node);
        while (places.next()) |store| {
            const root = kept.rootOf(tree, store.place) orelse continue;
            if (syntax.isName(tree, root, name) or syntax.isName(tree, root, "_")) continue;
            if (t.mentions(store.value orelse tree.assignDestructure(node).ast.value_expr, name)) return true;
        }
    }
    return false;
}

/// Whether a `return` in `statements` returns the local `name` or what
/// holds it, so that a `defer` releasing it would free what the caller
/// gets.
fn handedOut(t: types.Types, statements: []const Node.Index, name: []const u8) bool {
    const tree = t.tree;
    var naming = t.mentioning(statements, name);
    while (naming.next()) |k| {
        var nodes = t.within(statements[k], .no_defers);
        while (nodes.next()) |node| {
            if (tree.nodeTag(node) != .@"return") continue;
            const value = tree.nodeData(node).opt_node.unwrap() orelse continue;
            if (t.mentions(value, name)) return true;
        }
    }
    return false;
}

/// Whether one of `statements` keeps the local `name` somewhere else, an
/// assignment of it whole (`outer = simple;`, `self.buf = buf;`,
/// `out.* = .{ .stmt = stmt };`): not one that only reads it
/// (`blade_ran = try bladeRunning(mower);`).
fn storedIn(t: types.Types, statements: []const Node.Index, name: []const u8) bool {
    const tree = t.tree;
    var naming = t.mentioning(statements, name);
    while (naming.next()) |k| {
        var nodes = t.within(statements[k], .no_defers);
        while (nodes.next()) |node| {
            var places = syntax.stores(tree, node);
            while (places.next()) |store| {
                const root = kept.rootOf(tree, store.place) orelse continue;
                if (syntax.isName(tree, root, name) or syntax.isName(tree, root, "_")) continue;
                if (isWhole(tree, store.value orelse continue, name)) return true;
            }
        }
    }
    return false;
}

/// Whether `node` is the local `name` itself, through `&` and parentheses,
/// or a struct or array literal that holds it as a field or an element.
fn isWhole(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    const n = syntax.stripped(tree, node);
    if (syntax.isName(tree, n, name)) return true;
    var buffer: [2]Node.Index = undefined;
    if (tree.fullStructInit(&buffer, n)) |init| {
        for (init.ast.fields) |field| if (isWhole(tree, field, name)) return true;
    }
    if (tree.fullArrayInit(&buffer, n)) |init| {
        for (init.ast.elements) |element| if (isWhole(tree, element, name)) return true;
    }
    return false;
}

/// Whether `statement` only sets a field of the local `name` to a value
/// that makes nothing, with no call in it (`codegen.layouts = m.layouts;`):
/// an empty value it sets so still holds nothing of its own.
fn setsField(tree: *const Ast, statement: Node.Index, name: []const u8) bool {
    if (tree.nodeTag(statement) != .assign) return false;
    const lhs, const rhs = tree.nodeData(statement).node_and_node;
    if (tree.nodeTag(lhs) != .field_access or !syntax.isName(tree, tree.nodeData(lhs).node_and_token[0], name)) return false;
    for (tree.firstToken(rhs)..tree.lastToken(rhs) + 1) |token| {
        switch (tree.tokenTag(@intCast(token))) {
            .l_paren, .keyword_try => return false,
            else => {},
        }
    }
    return true;
}

/// Whether `node` holds a `return`, `break` or `continue`: a way out of
/// it, so a release in it may be on that way only.
fn exits(tree: *const Ast, node: Node.Index) bool {
    for (tree.firstToken(node)..tree.lastToken(node) + 1) |token| {
        switch (tree.tokenTag(@intCast(token))) {
            .keyword_return, .keyword_break, .keyword_continue => return true,
            else => {},
        }
    }
    return false;
}

/// Whether `cond` tests that the local `name` is empty, `name.len == 0`:
/// a slice with no items holds no memory to release.
fn isEmptyTest(tree: *const Ast, cond: Node.Index, name: []const u8) bool {
    if (tree.nodeTag(cond) != .equal_equal) return false;
    const lhs, const rhs = tree.nodeData(cond).node_and_node;
    return (isLen(tree, lhs, name) and isZero(tree, rhs)) or (isZero(tree, lhs) and isLen(tree, rhs, name));
}

fn isLen(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    if (tree.nodeTag(node) != .field_access) return false;
    const holder, const field = tree.nodeData(node).node_and_token;
    return std.mem.eql(u8, tree.tokenSlice(field), "len") and syntax.isName(tree, holder, name);
}

fn isZero(tree: *const Ast, node: Node.Index) bool {
    return tree.nodeTag(node) == .number_literal and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "0");
}

/// Whether one of `statements` assigns to the local `name` whole, which
/// leaves it something else to release.
fn assigns(t: types.Types, statements: []const Node.Index, name: []const u8) bool {
    const tree = t.tree;
    var naming = t.mentioning(statements, name);
    while (naming.next()) |k| {
        var nodes = t.within(statements[k], .no_defers);
        while (nodes.next()) |node| {
            if (syntax.assigns(tree, node, name)) return true;
        }
    }
    return false;
}

/// Whether the tokens of `node` hold the name `name` and a name with a
/// release word, which any release of it needs: a cheap look before a
/// walk.
fn mentionsWithRelease(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    var named = false;
    var word = false;
    for (tree.firstToken(node)..tree.lastToken(node) + 1) |token| {
        if (tree.tokenTag(@intCast(token)) != .identifier) continue;
        const text = tree.tokenSlice(@intCast(token));
        named = named or std.mem.eql(u8, text, name);
        word = word or releaseWord(text) != null;
        if (named and word) return true;
    }
    return false;
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col local <- what fails, release`, in source order, with `errdefer`
/// after it when the hint says one.
fn expectLeaks(source: [:0]const u8, expected: []const u8) !void {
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
        const l = finding.detail.leak;
        const errdefer_hint = std.mem.find(u8, finding.hint, "`errdefer") != null;
        try out.writer.print("{d}:{d} {s} <- {s}, {s}{s}\n", .{ loc.line + 1, loc.column + 1, l.local, l.fails, l.release, if (errdefer_hint) " errdefer" else "" });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a local released by hand after something that can fail (#112)" {
    try expectLeaks(
        \\const posix = std.posix;
        \\const c = @cImport({});
        \\fn insert(gpa: Allocator, v: u8) !void { var stmt = try prepare(gpa); try stmt.bind(v); stmt.finalize(); }
        \\fn write(gpa: Allocator, file: File, n: usize) !void { const buf = try gpa.alloc(u8, n); try file.writeAll(buf); gpa.free(buf); }
        \\fn sync(path: []const u8) !void { const fd = try posix.open(path, .{}, 0); try posix.fsync(fd); posix.close(fd); }
        \\fn read(dir: Dir, io: Io, bad: bool) !void { var file = try dir.openFile(io, "a", .{}); if (bad) return error.Bad; file.close(io); }
        \\fn caught(gpa: Allocator) !void { var x = try make(gpa); flush() catch |err| { log(err); return err; }; x.deinit(); }
        \\fn rows(r: Self, rs: []const Row) !void { var stmt = try r.conn.prepare(sql); for (rs) |row| try bindRow(&stmt, row); stmt.finalize(); }
        \\fn two(gpa: Allocator) !void { var list: List = .empty; try list.append(gpa, 1); try list.append(gpa, 2); list.deinit(gpa); }
        \\fn arena(gpa: Allocator) !void { var state = std.heap.ArenaAllocator.init(gpa); const a = state.allocator(); try build(a); state.deinit(); }
        \\fn made(gpa: Allocator, io: Io) !void { const link = try gpa.create(Link); try link.init(io); gpa.destroy(link); }
        \\fn sqlite(db: *Db) !void { const stmt = try prepare(db); try step(stmt); _ = c.sqlite3_finalize(stmt); }
        \\fn api(schema: Schema) !void { var stored = try schema.create(.{ .avro = true }); try more(); stored.deinit(); }
        \\fn handed(gpa: Allocator, ok: bool) !Thing { var x = try make(gpa); if (ok) return x; try more(); x.deinit(); return error.No; }
    ,
        \\3:71 stmt <- stmt.bind, stmt.finalize()
        \\4:90 buf <- file.writeAll, gpa.free(buf)
        \\5:76 fd <- posix.fsync, posix.close(fd)
        \\6:98 file <- error.Bad, file.close(io)
        \\7:90 x <- err, x.deinit()
        \\8:94 stmt <- bindRow, stmt.finalize()
        \\9:82 list <- list.append, list.deinit(gpa)
        \\10:110 state <- build, state.deinit()
        \\11:76 link <- link.init, gpa.destroy(link)
        \\12:58 stmt <- step, c.sqlite3_finalize(stmt)
        \\13:83 stored <- more, stored.deinit()
        \\14:87 x <- more, x.deinit() errdefer
        \\
    );
}

test "a local released by its own free, handed the allocator (#521)" {
    try expectLeaks(
        \\fn used(gpa: Allocator) !void { const pair = try Pair.make(gpa); try use(pair); pair.free(gpa); }
        \\fn created(gpa: Allocator) !void { const pair = try gpa.create(Pair); try fill(pair); pair.destroy(gpa); }
        \\fn covered(gpa: Allocator) !void { const pair = try Pair.make(gpa); defer pair.free(gpa); try use(pair); }
    ,
        \\1:66 pair <- use, pair.free(gpa)
        \\2:71 pair <- fill, pair.destroy(gpa)
        \\
    );
}

test "not reported: covered, released on the way out, after, not made here, moved, an arena, a check" {
    try expectLeaks(
        \\fn deferred(gpa: Allocator, v: u8) !void { var stmt = try prepare(gpa); errdefer stmt.finalize(); try stmt.bind(v); stmt.finalize(); }
        \\fn restored(self: *S) !void { var snap = try self.defs.snapshot(); errdefer self.defs.restore(&snap); try self.add(); snap.deinit(); }
        \\fn onTheWayOut(gpa: Allocator, bad: bool) !void { var stmt = try prepare(gpa); if (bad) { stmt.finalize(); return error.Bad; } stmt.finalize(); }
        \\fn plainReturn(gpa: Allocator, done: bool) !void { var stmt = try prepare(gpa); if (done) return; stmt.finalize(); }
        \\fn after(gpa: Allocator) !void { var stmt = try prepare(gpa); stmt.finalize(); try more(); }
        \\fn lookup(map: *Map, k: u32) !void { const slot = map.get(k) orelse return error.Missing; try more(); slot.deinit(); }
        \\fn view(self: *L, gpa: Allocator, n: usize) !void { const old = self.allocatedSlice(); const new = try gpa.alloc(u8, n); gpa.free(old); self.items = new; }
        \\fn reassigned(gpa: Allocator) !void { var buf = try gpa.alloc(u8, 4); buf = try gpa.realloc(buf, 8); try more(); gpa.free(buf); }
        \\fn stored(self: *S, gpa: Allocator, keep: bool) !void { var stmt = try prepare(gpa); if (keep) { self.stmt = stmt; try more(); return; } stmt.finalize(); }
        \\fn returned(p: []const u8, match: bool) !?Deferred { var face = try Face.init(p); if (match) return try wrap(face); face.deinit(); return null; }
        \\fn arenaList(p: *P) !void { var cells: List = .empty; try cells.append(p.arena, 1); try more(); cells.deinit(p.arena); }
        \\fn arenaMade(ctx: Ctx) !void { var layout = std.heap.ArenaAllocator.init(ctx.arena); const a = layout.allocator(); try draw(a); layout.deinit(); }
        \\fn checked(gpa: Allocator) !void { var x = try make(gpa); try std.testing.expect(x.ok); try expectEqual(1, x.n); x.deinit(); }
        \\fn firstUse(gpa: Allocator) !void { var list: List = .empty; try list.append(gpa, 1); use(list); list.deinit(gpa); }
        \\fn pool(self: *G) !void { const reg = try self.allocReg(); try self.emit(reg); self.codegen.freeGeneral(reg); }
        \\fn builder(ctx: *Ctx) !void { var scope = try push(ctx); try scope.add(1); try scope.finalize(); }
        \\fn initOnly(gpa: Allocator, io: Io) !void { const link = try gpa.create(Link); try link.init(io); link.deinit(); }
        \\fn words(gpa: Allocator) !void { var x = try make(gpa); try more(); x.closest(); x.freeze(); }
        \\fn handedIo(file: File) !void { const io = try makeIo(); try more(); file.close(io); }
        \\test "held" { var x = try make(std.testing.allocator); try more(); x.deinit(); }
    , "");
}

test "an errdefer in an inner block covers a failure in that block, not one after it (#183)" {
    try expectLeaks(
        \\fn save(fail: bool) !void { const fd = try open(); { errdefer close(fd); try write(fd, fail); } close(fd); }
        \\fn nested(gpa: Allocator) !void { var stmt = try prepare(gpa); { errdefer stmt.finalize(); if (more()) { try stmt.bind(1); } } stmt.finalize(); }
        \\fn looped(gpa: Allocator, rs: []const Row) !void { var stmt = try prepare(gpa); for (rs) |row| { defer stmt.reset(); try bindRow(&stmt, row); } stmt.finalize(); }
        \\fn outside(fail: bool) !void { const fd = try open(); { errdefer close(fd); try write(fd, fail); } try sync(fd); close(fd); }
        \\fn sibling(fail: bool) !void { const fd = try open(); { errdefer close(fd); } { try write(fd, fail); } close(fd); }
    ,
        \\4:100 fd <- sync, close(fd)
        \\5:81 fd <- write, close(fd)
        \\
    );
}

test "an error an else capture returns before the release (#118)" {
    try expectLeaks(
        \\fn run(gpa: Allocator, v: u8) !bool { var stmt = try prepare(gpa, v); const done = if (stmt.step()) |d| d else |err| return err; stmt.finalize(); return done; }
    ,
        \\1:118 stmt <- err, stmt.finalize()
        \\
    );
}

test "a release in each branch after the failure (#117)" {
    try expectLeaks(
        \\fn both(gpa: Allocator, v: u8, keep: bool) !void { const buf = try gpa.alloc(u8, 4); try fill(buf, v); if (keep) { gpa.free(buf); } else { gpa.free(buf); } }
        \\fn chain(dir: Dir, io: Io, mode: u8) !void { var file = try dir.createFile(io, "out", .{}); try write(file); if (mode == 0) file.close(io) else if (mode == 1) { file.close(io); try publish(); } else { file.close(io); try dir.deleteFile(io, "out"); } }
        \\fn prongs(gpa: Allocator, kind: Kind) !void { const buf = try gpa.alloc(u8, 4); try fill(buf, 1); switch (kind) { .a => gpa.free(buf), .b => { log(); gpa.free(buf); } } }
    ,
        \\1:86 buf <- fill, gpa.free(buf)
        \\2:93 file <- write, file.close(io)
        \\3:81 buf <- fill, gpa.free(buf)
        \\
    );
}

test "not reported: a branch that neither releases it nor keeps it, an if with no else" {
    try expectLeaks(
        \\fn skipped(gpa: Allocator, skip: bool) !void { const buf = try gpa.alloc(u8, 4); try fill(buf, 1); if (skip) { log(); } else { gpa.free(buf); } }
        \\fn skippedElse(gpa: Allocator, drop: bool) !void { const buf = try gpa.alloc(u8, 4); try fill(buf, 1); if (drop) { gpa.free(buf); } else { log(); } }
        \\fn prongSkipped(gpa: Allocator, kind: Kind) !void { const buf = try gpa.alloc(u8, 4); try fill(buf, 1); switch (kind) { .a => gpa.free(buf), .b => log() } }
        \\fn noElse(gpa: Allocator, drop: bool) !void { const buf = try gpa.alloc(u8, 4); try fill(buf, 1); if (drop) gpa.free(buf); }
    , "");
}

test "a local the function returns or stores, released on another path, after a failure or in the condition before it (#292)" {
    try expectLeaks(
        \\fn branched(gpa: Allocator, text: [:0]const u8) !Ast { var tree = try Ast.parse(gpa, text, .{}); _ = try other(); if (tree.errors.len > 0) { tree.deinit(gpa); return error.Bad; } return tree; }
        \\fn picked(gpa: Allocator, text: [:0]const u8) !Ast { var tree = try Ast.parse(gpa, text, .{}); if (try other()) |_| { tree.deinit(gpa); tree = try Ast.parse(gpa, text, .{}); } return tree; }
        \\fn prongKept(gpa: Allocator, kind: Kind) ![]u8 { const buf = try gpa.alloc(u8, 4); try fill(buf, 1); switch (kind) { .a => gpa.free(buf), .b => return buf } return &.{}; }
        \\fn switched(gpa: Allocator) ![]u8 { const buf = try gpa.alloc(u8, 4); switch (try kind()) { .a => { gpa.free(buf); return error.A; }, .b => {} } return buf; }
        \\fn each(gpa: Allocator) !void { const buf = try gpa.alloc(u8, 4); if (try check()) gpa.free(buf) else gpa.free(buf); }
        \\fn kept(self: *S, gpa: Allocator, keep: bool) !void { const buf = try gpa.alloc(u8, 4); try fill(buf, 1); if (keep) { self.buf = buf; } else { gpa.free(buf); } }
        \\fn keptElse(self: *S, gpa: Allocator, keep: bool) !void { const buf = try gpa.alloc(u8, 4); try fill(buf, 1); if (!keep) { gpa.free(buf); } else { self.buf = buf; } }
    ,
        \\1:102 tree <- other, tree.deinit(gpa) errdefer
        \\2:100 tree <- other, tree.deinit(gpa) errdefer
        \\3:84 buf <- fill, gpa.free(buf) errdefer
        \\4:79 buf <- kind, gpa.free(buf) errdefer
        \\5:71 buf <- check, gpa.free(buf)
        \\6:89 buf <- fill, gpa.free(buf) errdefer
        \\7:93 buf <- fill, gpa.free(buf) errdefer
        \\
    );
}

test "a failure in the statement that releases it, on a path that has not (#294)" {
    try expectLeaks(
        \\fn inBranch(gpa: Allocator, text: [:0]const u8) !Ast { var tree = try Ast.parse(gpa, text, .{}); if (tree.errors.len > 0) { try log(); tree.deinit(gpa); return error.Bad; } return tree; }
        \\fn early(gpa: Allocator, bad: bool, worse: bool) ![]u8 { const buf = try gpa.alloc(u8, 4); if (bad) { if (worse) return error.Worse; gpa.free(buf); return error.Bad; } return buf; }
        \\fn inner(gpa: Allocator, bad: bool) ![]u8 { const buf = try gpa.alloc(u8, 4); if (bad) { if (try check()) |_| { gpa.free(buf); return error.A; } } return buf; }
        \\fn looped(gpa: Allocator) ![]u8 { const buf = try gpa.alloc(u8, 4); while (try next()) |x| { if (x == 0) { gpa.free(buf); return error.Z; } } return buf; }
        \\fn each(gpa: Allocator, keep: bool) !void { const buf = try gpa.alloc(u8, 4); if (keep) { try fill(buf); gpa.free(buf); } else gpa.free(buf); }
        \\fn two(gpa: Allocator) ![]u8 { const buf = try gpa.alloc(u8, 4); if (try check()) |_| { try log(); gpa.free(buf); return error.A; } return buf; }
        \\fn other(gpa: Allocator, bad: bool) ![]u8 { const buf = try gpa.alloc(u8, 4); if (bad) { gpa.free(buf); return error.Bad; } else { try log(); } return buf; }
        \\fn later(gpa: Allocator, items: []const u8) ![]u8 { const buf = try gpa.alloc(u8, 4); for (items) |it| { if (it == 0) { gpa.free(buf); return error.Z; } try log(); } return buf; }
    ,
        \\1:125 tree <- log, tree.deinit(gpa) errdefer
        \\2:114 buf <- error.Worse, gpa.free(buf) errdefer
        \\3:94 buf <- check, gpa.free(buf) errdefer
        \\4:76 buf <- next, gpa.free(buf) errdefer
        \\5:91 buf <- fill, gpa.free(buf)
        \\6:70 buf <- check, gpa.free(buf) errdefer
        \\7:132 buf <- log, gpa.free(buf) errdefer
        \\8:154 buf <- log, gpa.free(buf) errdefer
        \\
    );
}

test "kept is stored whole, not read by an assignment: the errdefer hint or the defer one (#294)" {
    try expectLeaks(
        \\fn readThenFree(gpa: Allocator) !void { const buf = try gpa.alloc(u8, 4); try fill(buf); n = count(buf); gpa.free(buf); }
        \\fn wrapped(out: *Out, gpa: Allocator, keep: bool) !void { const buf = try gpa.alloc(u8, 4); try fill(buf); if (keep) { out.* = .{ .buf = buf }; } else { gpa.free(buf); } }
    ,
        \\1:75 buf <- fill, gpa.free(buf)
        \\2:93 buf <- fill, gpa.free(buf) errdefer
        \\
    );
}

test "not reported: an errdefer in the branch before the failure, a failure after the release (#294)" {
    try expectLeaks(
        \\fn covered(gpa: Allocator, bad: bool) ![]u8 { const buf = try gpa.alloc(u8, 4); if (bad) { errdefer gpa.free(buf); try log(); gpa.free(buf); return error.Bad; } return buf; }
        \\fn after(gpa: Allocator, bad: bool) ![]u8 { const buf = try gpa.alloc(u8, 4); if (bad) { gpa.free(buf); try log(); return error.Bad; } return buf; }
    , "");
}

test "not reported: covered before it, released under try, neither returned nor stored, a test (#292)" {
    try expectLeaks(
        \\fn covered(gpa: Allocator, text: [:0]const u8) !Ast { var tree = try Ast.parse(gpa, text, .{}); errdefer tree.deinit(gpa); _ = try other(); if (bad()) { tree.deinit(gpa); return error.Bad; } return tree; }
        \\fn coveredPick(gpa: Allocator, text: [:0]const u8) !Ast { var tree = try Ast.parse(gpa, text, .{}); errdefer tree.deinit(gpa); if (try other()) |_| { tree.deinit(gpa); return error.Bad; } return tree; }
        \\fn keptPick(gpa: Allocator, text: [:0]const u8) !Ast { var tree = try Ast.parse(gpa, text, .{}); errdefer keep(&tree); if (try other()) |_| { tree.deinit(gpa); return error.Bad; } return tree; }
        \\fn keptInto(self: *S) !void { var snap = try self.defs.snapshot(); errdefer self.defs.restore(&snap); const n = try self.add(); snap.deinit(); use(n); }
        \\fn stepped(gpa: Allocator) !Scope { var scope = try push(gpa); _ = try other(); if (bad()) { try scope.finalize(); return error.Bad; } return scope; }
        \\fn used(gpa: Allocator, text: [:0]const u8) !void { var tree = try Ast.parse(gpa, text, .{}); if (try other()) |_| { tree.deinit(gpa); return; } use(tree); }
        \\fn readOnly(self: *S, gpa: Allocator) !void { const buf = try gpa.alloc(u8, 4); try fill(buf); self.n = count(buf); if (bad()) { gpa.free(buf); return error.Bad; } }
        \\test "parsed" { var tree = try Ast.parse(std.testing.allocator, "", .{}); _ = try other(); if (bad()) { tree.deinit(std.testing.allocator); return error.Bad; } keep(tree); return; }
    , "");
}

test "a defer or errdefer written after a step that can fail (#339)" {
    try expectLeaks(
        \\fn simple(gpa: Allocator, x: u32) !u32 { const p = try gpa.create(u32); p.* = try mayFail(x); defer gpa.destroy(p); return p.*; }
        \\fn made(gpa: Allocator, x: u32) !*u32 { const p = try gpa.create(u32); p.* = try mayFail(x); errdefer gpa.destroy(p); try check(p.*); return p; }
        \\fn block(gpa: Allocator) !void { const env = try gpa.create(Env); env.* = try Env.init(gpa); defer { env.deinit(); gpa.destroy(env); } try use(env); }
        \\fn second(gpa: Allocator) !void { var a = try List.initCapacity(gpa, 4); var b = try List.initCapacity(gpa, 4); defer { a.deinit(gpa); b.deinit(gpa); } try fill(&a, &b); }
        \\fn emptied(gpa: Allocator) !void { var list: List = .empty; try list.append(gpa, 1); try log(); defer list.deinit(gpa); }
        // What is assigned to it once it is covered changes nothing before.
        \\fn grown(gpa: Allocator, x: u32) !void { var buf = try gpa.alloc(u8, 4); try check(x); defer gpa.free(buf); buf = try gpa.realloc(buf, 8); try use(buf); }
        \\fn field(gpa: Allocator) !void { const buf = try gpa.alloc(u8, 4); var ctx: Ctx = .{ .cache = try Cache.init(gpa), .buf = buf }; defer ctx.cache.deinit(); defer gpa.free(buf); try run(&ctx); }
    ,
        \\1:79 p <- mayFail, defer gpa.destroy(p)
        \\2:78 p <- mayFail, errdefer gpa.destroy(p) errdefer
        \\3:75 env <- Env.init, defer gpa.destroy(env)
        \\4:82 a <- List.initCapacity, defer a.deinit(gpa)
        \\5:86 list <- log, defer list.deinit(gpa)
        \\6:74 buf <- check, defer gpa.free(buf)
        \\7:95 buf <- Cache.init, defer gpa.free(buf)
        \\
    );
}

test "an empty local filled through a pointer by a call that can fail, released only after it (#437)" {
    try expectLeaks(
        \\fn count(gpa: Allocator, names: []const []const u8) !usize { var list: std.ArrayList([]u8) = .empty; try addAll(gpa, &list, names); defer freeAll(gpa, &list); return list.items.len; }
        \\fn method(self: *B, gpa: Allocator, alt: Id) !void { var binders: List = .empty; try self.appendIds(alt, &binders); defer binders.deinit(gpa); use(binders.items); }
        \\fn byHand(tree: *Tree, gpa: Allocator, w: *Writer) !void { var html = Html.init(w, gpa); try tree.render(&html, 0); html.deinit(); }
        \\fn assigned(gpa: Allocator, names: []const []const u8) !usize { var list: List = .empty; const n = try fill(gpa, &list, names); defer list.deinit(gpa); return n; }
    ,
        \\1:102 list <- addAll, defer freeAll(gpa, &list)
        \\2:82 binders <- self.appendIds, defer binders.deinit(gpa)
        \\3:90 html <- tree.render, html.deinit()
        \\4:100 list <- fill, defer list.deinit(gpa)
        \\
    );
}

test "not reported: a method on it, a call handed its value or one that cannot fail, a defer before the fill, a fill returned (#437)" {
    try expectLeaks(
        \\fn appended(gpa: Allocator) !void { var list: List = .empty; try list.append(gpa, 1); defer list.deinit(gpa); }
        \\fn byValue(gpa: Allocator) !void { var list: List = .empty; try check(list); defer list.deinit(gpa); }
        \\fn plain(gpa: Allocator) void { var list: List = .empty; fillSome(&list); defer list.deinit(gpa); use(list.items); }
        \\fn before(gpa: Allocator, names: []const []const u8) !usize { var list: List = .empty; defer list.deinit(gpa); try addAll(gpa, &list, names); return list.items.len; }
        \\fn handedOn(gpa: Allocator, names: []const []const u8) !List { var list: List = .empty; return try filled(gpa, &list, names); }
    , "");
}

test "not reported: a defer right after, a step that cannot fail, nothing in it yet, an empty slice, a path that releases it (#339)" {
    try expectLeaks(
        \\fn right(gpa: Allocator, x: u32) !u32 { const p = try gpa.create(u32); defer gpa.destroy(p); p.* = try mayFail(x); return p.*; }
        \\fn rightErr(gpa: Allocator, x: u32) !*u32 { const p = try gpa.create(u32); errdefer gpa.destroy(p); p.* = try mayFail(x); return p; }
        \\fn plain(gpa: Allocator, x: u32) !u32 { const p = try gpa.create(u32); p.* = x; defer gpa.destroy(p); return try mayFail(p.*); }
        \\fn other(gpa: Allocator) !void { const p = try gpa.create(u32); try log(); defer gpa.free(p); }
        \\fn notYet(gpa: Allocator, m: Module) !void { var gen = Gen.init(gpa); gen.layouts = m.layouts; gen.prefix = m.prefix; const name = try std.fmt.allocPrint(gpa, "{d}", .{1}); defer gpa.free(name); defer gen.deinit(); try gen.run(name); }
        \\fn none(gpa: Allocator, it: *Iterator) ![]const u8 { const versions = try collect(gpa, it); if (versions.len == 0) return error.NotFound; defer gpa.free(versions); return pick(versions); }
        \\fn settled(gpa: Allocator, ui: *Ui) !void { const work = try gpa.create(Work); ui.post(work) catch { if (!work.begun) gpa.destroy(work); return error.Stopped; }; defer gpa.destroy(work); try wait(work); }
    , "");
}

test "not reported: stored before the failure, whose result is kept (#470)" {
    try expectLeaks(
        \\fn fill(h: *H) !void { const buf = try h.gpa.alloc(u8, 10); h.buf = buf; const n = try h.read(); if (n < 4) { h.buf = &.{}; h.gpa.free(buf); return error.Short; } }
        \\fn bare(h: *H) !void { const buf = try h.gpa.alloc(u8, 10); h.buf = buf; try h.read(); if (h.n < 4) { h.buf = &.{}; h.gpa.free(buf); return error.Short; } }
    , "");
}

test "a failure before the store, and one a switch prong's capture returns (#470, #468)" {
    try expectLeaks(
        \\fn before(h: *H) !void { const buf = try h.gpa.alloc(u8, 10); const n = try h.read(); h.buf = buf; if (n < 4) { h.buf = &.{}; h.gpa.free(buf); return error.Short; } }
        \\fn prong(gpa: Allocator) !void { const buf = try gpa.alloc(u8, 10); step() catch |err| switch (err) { error.Two => {}, else => |e| return e }; gpa.free(buf); }
    ,
        \\1:73 buf <- h.read, h.gpa.free(buf) errdefer
        \\2:132 buf <- e, gpa.free(buf)
        \\
    );
}
