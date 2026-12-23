//! Rule thirty-three, orphan: an allocation made in the arguments of a call
//! that can fail, which nothing frees when it does.
//!
//!     try list.append(gpa, try gpa.dupe(u8, s));
//!
//! The copy is made before `append` runs. When `append` then fails, the
//! error leaves the function and the copy has no name an errdefer could
//! free it by: it leaks. It compiles clean in every build mode and goes
//! wrong only when the outer call fails, the path tests seldom take; the
//! debugging allocator says "leaked" only in a test that makes that one
//! allocation fail. With a thread for the copy, `try threads.append(gpa,
//! try std.Thread.spawn(.{}, run, .{}))`, the thread is left neither joined
//! nor detached.
//!
//! What is made is an argument written `try <call>`, the call one of std's
//! that hand back what the caller releases, by name: an allocator's
//! (`alloc`, `dupe`, `create` and their variants), `allocPrint`, a list's
//! `toOwnedSlice`, `Thread.spawn`, and a directory's `openFile`, `openDir`
//! and `createFile`. It is reported when the call it is an argument of can
//! fail where it stands: it is under `try`, or what a `catch` handles.
//!
//! Memory is reported only from an allocator named for the general-purpose
//! one, `gpa` in its name (`gpa`, `self.gpa`). An arena frees it with the
//! rest, and most of these calls pass one: under any other name
//! (`allocator`, `a`) the syntax cannot tell which it is.
//!
//! The same goes for an initializer (#237):
//!
//!     var p: Pair = .{ .a = try gpa.dupe(u8, x), .b = try gpa.dupe(u8, y) };
//!     errdefer p.close();
//!
//! When the second `dupe` fails the first is never freed: the errdefer is
//! armed only after the initializer, and never runs for a failure inside
//! it. What is reported is the first element of a struct, tuple or array
//! initializer that is made as above, or is an initializer holding one,
//! when a later element has a `try` in it, or the initializer is itself an
//! argument of a call that can fail (`try list.append(gpa, .{ .name = try
//! gpa.dupe(u8, s) })`). One report an initializer.
//!
//! Not reported: an allocator with `arena` in its name, or a local made
//! from one (`const gpa = arena_state.allocator();`); a call that cannot
//! fail (`appendAssumeCapacity`), or whose `catch` is `unreachable`; a call
//! to a function that takes that parameter whatever happens (#308), of the
//! file or of another checked with it (#371); a `dupe` of a slice known to
//! be empty (`""`, `&.{}`,
//! `&[_]u8{}`), which allocates nothing and cannot fail, so it is neither
//! reported nor taken as what fails after one; and code in a `test` block,
//! where a failure ends the test.
//!
//! A callee takes its parameter when it frees it on failing, with an
//! `errdefer` naming it, a `defer` guarded by a flag it sets once it has
//! kept it (`defer if (!kept) gpa.free(url);`) or a plain `defer` that
//! releases it (`defer gpa.free(s);`, #491), or when it keeps it, or the
//! field of it the allocation is in, in a place reached from another
//! parameter (`img.current = req;`) before anything in it can fail: a
//! statement of its body with no `try`, `catch` or `return` before it. Its
//! failure leaves the caller nothing to release, and the hint's errdefer
//! would free it twice.
//!
//! A callee in another file is read there when the run checks that file
//! too (#371): a function reached through the constants that import it
//! (`text.upper(...)`), or a method of a type another file declares, the
//! receiver's type as this file writes it (`book: *Book`). One in a file
//! imported by path that is not among those checked cannot be read, and is
//! not reported: the rule misses rather than reports, so a run over the
//! files a change touched says no more than one over the project. Not
//! followed: a module imported by name, which only the build maps to a
//! file, and a receiver whose type is not written; a call to one of those
//! is reported, as a call to std's is.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const ints = @import("ints.zig");
const refill = @import("refill.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;
const unrun = @import("unrun.zig");

/// Appends a finding for every allocation made in the arguments of a call
/// that can fail. Everything is allocated with `arena`. `elsewhere`, when
/// the run checks other files with this one, says which of their
/// functions take an argument whatever happens.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding), elsewhere: ?Elsewhere) Allocator.Error!void {
    try inArguments(arena, t, elsewhere, findings);
    try inInitializers(arena, t, elsewhere, findings);
}

/// Appends a finding for each thing made as an argument of a call that
/// can fail.
fn inArguments(arena: Allocator, t: Types, elsewhere: ?Elsewhere, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        for (call.ast.params, 0..) |param, index| {
            const made = making(tree, param) orelse continue;
            if (!try orphaned(arena, t, elsewhere, node, call, index, made)) continue;
            try findings.append(arena, .{
                .offset = tree.tokenStart(tree.firstToken(param)),
                .hint = hint,
                .detail = .{ .orphan = .{
                    .made = tree.getNodeSource(made.callee),
                    .fails = tree.getNodeSource(call.ast.fn_expr),
                } },
            });
        }
    }
}

/// Appends a finding for the first thing made in each initializer that a
/// failure after it leaves with nothing to release it.
fn inInitializers(arena: Allocator, t: Types, elsewhere: ?Elsewhere, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [2]Node.Index = undefined;
        const elements = elementsOf(tree, &buffer, node) orelse continue;
        for (elements, 0..) |element, index| {
            const at, const made = holding(tree, element, 0) orelse continue;
            const fails = try failureAfter(arena, t, elsewhere, node, elements[index..], made) orelse continue;
            // An initializer inside this one may have reported it already.
            if (reported(findings.items, tree.tokenStart(tree.firstToken(at)))) break;
            try findings.append(arena, .{
                .offset = tree.tokenStart(tree.firstToken(at)),
                .hint = initializer_hint,
                .detail = .{ .orphan = .{
                    .made = tree.getNodeSource(made.callee),
                    .fails = tree.getNodeSource(fails),
                    .initializer = true,
                } },
            });
            break;
        }
    }
}

const hint = "give it a name and arm its release before the call (`const copy = try gpa.dupe(u8, s); errdefer gpa.free(copy);`), or make the call unable to fail first (`ensureUnusedCapacity`, then `appendAssumeCapacity`)";

const initializer_hint = "make each first, with its release armed (`const a = try gpa.dupe(u8, x); errdefer gpa.free(a);`), then build the value from the names: an errdefer after the initializer does not run for a failure inside it";

/// Whether a finding of this rule is already at `offset`.
fn reported(findings: []const Finding, offset: usize) bool {
    for (findings) |finding| {
        if (finding.detail == .orphan and finding.offset == offset) return true;
    }
    return false;
}

/// What fails after `made`, in `from[0]`, an element of the initializer
/// `node` with the rest of `from` after it, leaving it with nothing to
/// release it: a `try` in a later element, or the call the initializer is
/// an argument of. Null in a test, and for memory from an allocator not
/// named for the general-purpose one.
fn failureAfter(arena: Allocator, t: Types, elsewhere: ?Elsewhere, node: Node.Index, from: []const Node.Index, made: Made) Allocator.Error!?Node.Index {
    if (inTest(t, node)) return null;
    if (made.allocator) |allocator| {
        if (!generalPurpose(t, allocator)) return null;
    }
    return laterFailure(t.tree, from[1..]) orelse try failingCall(arena, t, elsewhere, node, fieldOf(t.tree, from[0]));
}

/// The elements of `node` when it is a struct, tuple or array initializer.
fn elementsOf(tree: *const Ast, buffer: *[2]Node.Index, node: Node.Index) ?[]const Node.Index {
    if (tree.fullStructInit(buffer, node)) |full| return full.ast.fields;
    if (tree.fullArrayInit(buffer, node)) |full| return full.ast.elements;
    return null;
}

/// What `element` holds that was made in place, and where: itself
/// (`try gpa.dupe(u8, s)`), or the first such element of an initializer
/// it is.
fn holding(tree: *const Ast, element: Node.Index, depth: u8) ?struct { Node.Index, Made } {
    if (making(tree, element)) |made| return .{ element, made };
    if (depth > 3) return null;
    var buffer: [2]Node.Index = undefined;
    const inner = elementsOf(tree, &buffer, ints.unparen(tree, element)) orelse return null;
    for (inner) |each| if (holding(tree, each, depth + 1)) |found| return found;
    return null;
}

/// What can fail in `later`, the elements after one: the callee of the
/// first `try` among them, or what it tries when that is no call. Not a
/// dupe of nothing, which cannot fail.
fn laterFailure(tree: *const Ast, later: []const Node.Index) ?Node.Index {
    if (later.len == 0) return null;
    const first = tree.firstToken(later[0]);
    const last = tree.lastToken(later[later.len - 1]);
    var found: ?Node.Index = null;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .@"try") continue;
        const at = tree.nodeMainToken(node);
        if (at < first or at > last) continue;
        if (refill.knownEmpty(tree, node)) continue;
        if (found) |earlier| if (tree.nodeMainToken(earlier) < at) continue;
        found = node;
    }
    const tried = ints.unparen(tree, tree.nodeData(found orelse return null).node);
    var buffer: [1]Node.Index = undefined;
    return if (tree.fullCall(&buffer, tried)) |call| call.ast.fn_expr else tried;
}

/// The callee of the call the initializer `node` is an argument of, when
/// that call can fail where it stands and does not take the argument, or
/// its `field` that holds what was made, whatever happens.
fn failingCall(arena: Allocator, t: Types, elsewhere: ?Elsewhere, node: Node.Index, field: ?[]const u8) Allocator.Error!?Node.Index {
    const tree = t.tree;
    const parent = t.parents[@backingInt(node)].unwrap() orelse return null;
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, parent) orelse return null;
    const index = std.mem.findScalar(Node.Index, call.ast.params, node) orelse return null;
    if (!canFail(t, parent) or try takenOnFailure(arena, t, elsewhere, call, index, field)) return null;
    return call.ast.fn_expr;
}

/// Whether what `made` makes, argument `index` of the call `node`, is left
/// with nothing to release it when that call fails.
fn orphaned(arena: Allocator, t: Types, elsewhere: ?Elsewhere, node: Node.Index, call: Ast.full.Call, index: usize, made: Made) Allocator.Error!bool {
    if (!canFail(t, node)) return false;
    if (inTest(t, node)) return false;
    if (made.allocator) |allocator| {
        if (!generalPurpose(t, allocator)) return false;
    }
    return !try takenOnFailure(arena, t, elsewhere, call, index, null);
}

/// What an argument makes under `try`: the call that makes it, and the
/// allocator it is made with; none for a thread or an open file.
const Made = struct {
    callee: Node.Index,
    allocator: ?Node.Index,
};

/// Where one of std's makers takes its allocator: `receiver` for
/// `gpa.dupe(...)`, `first` for `std.fmt.allocPrint(gpa, ...)` and
/// `list.toOwnedSlice(gpa)`, `none` for what is no memory.
const From = enum { receiver, first, none };

/// Std's functions that hand back what the caller releases, by name. An
/// allocator's `print` is `std.fmt.allocPrint` as Zig 0.17 names it
/// (#300); a writer's is never reported, since memory is only from a
/// receiver named for `gpa`.
const makers: std.StaticStringMap(From) = .initComptime(.{
    .{ "alloc", .receiver },            .{ "alignedAlloc", .receiver },      .{ "allocSentinel", .receiver },
    .{ "allocWithOptions", .receiver }, .{ "create", .receiver },            .{ "dupe", .receiver },
    .{ "dupeZ", .receiver },            .{ "dupeSentinel", .receiver },      .{ "print", .receiver },
    .{ "printSentinel", .receiver },    .{ "allocPrint", .first },           .{ "allocPrintSentinel", .first },
    .{ "toOwnedSlice", .first },        .{ "toOwnedSliceSentinel", .first }, .{ "spawn", .none },
    .{ "openFile", .none },             .{ "openDir", .none },               .{ "createFile", .none },
});

/// `argument` as something made in place: `try gpa.dupe(u8, s)`.
fn making(tree: *const Ast, argument: Node.Index) ?Made {
    const tried = ints.unparen(tree, argument);
    if (tree.nodeTag(tried) != .@"try") return null;
    const made = ints.unparen(tree, tree.nodeData(tried).node);
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, made) orelse return null;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    const receiver, const name_token = tree.nodeData(call.ast.fn_expr).node_and_token;
    const name = tree.tokenSlice(name_token);
    const allocator: ?Node.Index = switch (makers.get(name) orelse return null) {
        .receiver => receiver,
        .first => if (call.ast.params.len > 0) call.ast.params[0] else return null,
        .none => null,
    };
    // `spawn` is many things' name; a thread's is `Thread.spawn`.
    if (std.mem.eql(u8, name, "spawn") and !std.mem.endsWith(u8, tree.getNodeSource(receiver), "Thread")) return null;
    // A dupe of nothing makes nothing to release (#251).
    if (refill.knownEmpty(tree, made)) return null;
    return .{ .callee = call.ast.fn_expr, .allocator = allocator };
}

/// Whether the call `node` can fail where it stands: it is under `try`, or
/// what a `catch` handles with something other than `unreachable`.
fn canFail(t: Types, node: Node.Index) bool {
    const tree = t.tree;
    var child = node;
    var up = t.parents[@backingInt(node)].unwrap();
    while (up) |parent| : ({
        child = parent;
        up = t.parents[@backingInt(parent)].unwrap();
    }) switch (tree.nodeTag(parent)) {
        .grouped_expression => {},
        .@"try" => return true,
        .@"catch" => {
            const lhs, const handler = tree.nodeData(parent).node_and_node;
            return lhs == child and tree.nodeTag(handler) != .unreachable_literal;
        },
        else => return false,
    };
    return false;
}

/// Whether `node` is in a `test` block, where a failure ends the test.
fn inTest(t: Types, node: Node.Index) bool {
    var up = t.parents[@backingInt(node)].unwrap();
    while (up) |parent| : (up = t.parents[@backingInt(parent)].unwrap()) {
        if (t.tree.nodeTag(parent) == .test_decl) return true;
    }
    return false;
}

/// Whether `allocator` is named for one whose memory someone has to free,
/// `gpa` in its name. Not one with `arena` in its name too, nor a local
/// made from one.
fn generalPurpose(t: Types, allocator: Node.Index) bool {
    const tree = t.tree;
    const text = tree.getNodeSource(allocator);
    if (std.ascii.findIgnoreCase(text, "arena") != null) return false;
    if (tree.nodeTag(allocator) == .identifier) {
        if (t.localInit(allocator)) |init| {
            if (std.ascii.findIgnoreCase(tree.getNodeSource(init), "arena") != null) return false;
        }
    }
    return std.ascii.findIgnoreCase(text, "gpa") != null;
}

/// Whether `call` is to a function that takes its argument `index`
/// whatever happens, so its failure leaves the caller nothing to release:
/// it releases the parameter when it fails (`releasedOnFailure`), or
/// keeps it, or its `field` that holds what was made, before anything in
/// it can fail (`keptFirst`, #308). A function of the file is read here;
/// one of another file checked with it, where `elsewhere` leads (#371).
fn takenOnFailure(arena: Allocator, t: Types, elsewhere: ?Elsewhere, call: Ast.full.Call, index: usize, field: ?[]const u8) Allocator.Error!bool {
    const tree = t.tree;
    const fn_decl, const offset = t.callee(call.ast.fn_expr) orelse {
        const e = elsewhere orelse return false;
        return e.takes(arena, t, call.ast.fn_expr, index, field);
    };
    const proto_node, const body = tree.nodeData(fn_decl).node_and_node;
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, proto_node).?;
    var params = proto.iterate(tree);
    var at: usize = 0;
    const name = while (params.next()) |param| : (at += 1) {
        if (at == index + offset) break tree.tokenSlice(param.name_token orelse return false);
    } else return false;
    return releasedOnFailure(t, body, name) or keptFirst(tree, proto, body, name, field);
}

/// Whether `body` releases the parameter `name` when it fails: an
/// `errdefer` names it, or a `defer` guarded by a flag the function sets
/// once it has kept it (`defer if (!kept) gpa.free(url);`, #308) names it
/// in what it runs.
fn releasedOnFailure(t: Types, body: Node.Index, name: []const u8) bool {
    var nodes = t.within(body, .everything);
    while (nodes.next()) |node| {
        const runs = armed(t.tree, node) orelse continue;
        if (t.mentions(runs, name)) return true;
    }
    return false;
}

/// What `node` runs when the function it is in fails, when it is a
/// release armed for that: all an `errdefer` runs, what a `defer` guarded
/// by a flag runs once the flag says so (`if (!kept) ...`), or the
/// releases a plain `defer` makes however the function leaves
/// (`defer gpa.free(s);`, #491).
fn armed(tree: *const Ast, node: Node.Index) ?Node.Index {
    switch (tree.nodeTag(node)) {
        .@"errdefer" => return node,
        .@"defer" => {
            const runs = tree.nodeData(node).node;
            if (tree.fullIf(runs)) |full| return full.ast.then_expr;
            return if (onlyReleases(tree, runs)) runs else null;
        },
        else => return null,
    }
}

/// Whether `node` is a call that releases something, or a block of them.
fn onlyReleases(tree: *const Ast, node: Node.Index) bool {
    var buffer: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, node) orelse return refill.releaseCall(tree, node) != null;
    for (statements) |statement| if (refill.releaseCall(tree, statement) == null) return false;
    return true;
}

/// Whether `body` keeps the parameter `name`, or its `field`, in a place
/// reached from another parameter (`img.current = req;`) in a statement
/// of its own, with no `try`, `catch` or `return` before it: from then on
/// the place holds it, whatever fails.
fn keptFirst(tree: *const Ast, proto: Ast.full.FnProto, body: Node.Index, name: []const u8, field: ?[]const u8) bool {
    var buffer: [2]Node.Index = undefined;
    return keptIn(tree, proto, beforeFailure(tree, &buffer, body), name, field);
}

/// `keptFirst`, over the statements before anything can fail.
fn keptIn(tree: *const Ast, proto: Ast.full.FnProto, statements: []const Node.Index, name: []const u8, field: ?[]const u8) bool {
    for (statements) |statement| {
        var stores = syntax.stores(tree, statement);
        while (stores.next()) |store| {
            const value = store.value orelse continue;
            if (holdsParam(tree, value, name, field) and outlives(tree, proto, store.place, name)) return true;
        }
    }
    return false;
}

/// The statements of `body` before anything in it can fail: those before
/// the first with a `try`, `catch` or `return` in it.
fn beforeFailure(tree: *const Ast, buffer: *[2]Node.Index, body: Node.Index) []const Node.Index {
    const statements = tree.blockStatements(buffer, body) orelse return &.{};
    for (statements, 0..) |statement, i| {
        for (tree.firstToken(statement)..tree.lastToken(statement) + 1) |token| switch (tree.tokenTag(@intCast(token))) {
            .keyword_try, .keyword_catch, .keyword_return => return statements[0..i],
            else => {},
        };
    }
    return statements;
}

/// Whether `value` is the parameter `name` whole, or its `field`:
/// `req`, or `req.url` when `field` is `url`.
fn holdsParam(tree: *const Ast, value: Node.Index, name: []const u8, field: ?[]const u8) bool {
    const held = ints.unparen(tree, value);
    if (tree.nodeTag(held) == .identifier) return std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(held)), name);
    if (tree.nodeTag(held) != .field_access) return false;
    const lhs, const token = tree.nodeData(held).node_and_token;
    const wanted = field orelse return false;
    return std.mem.eql(u8, tree.tokenSlice(token), wanted) and holdsParam(tree, lhs, name, null);
}

/// Whether `place` is reached from a parameter other than `name`, through
/// fields, pointers or indexes (`img.current`, `self.slots[i]`): memory
/// the caller holds after the call.
fn outlives(tree: *const Ast, proto: Ast.full.FnProto, place: Node.Index, name: []const u8) bool {
    var root = place;
    while (true) root = switch (tree.nodeTag(root)) {
        .field_access => tree.nodeData(root).node_and_token[0],
        .deref => tree.nodeData(root).node,
        .array_access => tree.nodeData(root).node_and_node[0],
        else => break,
    };
    if (root == place or tree.nodeTag(root) != .identifier) return false;
    const root_name = tree.tokenSlice(tree.nodeMainToken(root));
    if (std.mem.eql(u8, root_name, name)) return false;
    var params = proto.iterate(tree);
    while (params.next()) |param| {
        if (std.mem.eql(u8, tree.tokenSlice(param.name_token orelse continue), root_name)) return true;
    }
    return false;
}

/// The name `element` is given in a struct initializer: `url` of
/// `.url = value`. Null for a tuple's or an array's element.
fn fieldOf(tree: *const Ast, element: Node.Index) ?[]const u8 {
    const first = tree.firstToken(element);
    if (first < 3 or tree.tokenTag(first - 1) != .equal or tree.tokenTag(first - 3) != .period) return null;
    return tree.tokenSlice(first - 2);
}

/// A parameter a function takes whatever happens, as `takenOnFailure`
/// reads one, for a call written in another file: what the run reads of
/// each file before any is checked.
pub const Taker = struct {
    /// The type, declared at the top of the file, that the function is a
    /// member of. Empty for a function of the file itself.
    container: []const u8,
    name: []const u8,
    /// The parameter, by its place among those declared, a receiver first.
    param: usize,
    /// The field of it that the function keeps (`url` of `req.url`); null
    /// when it takes it whole.
    field: ?[]const u8,
};

/// What the functions of `tree`, of the file itself and of each type it
/// declares at the top, take whatever happens: a `Taker` for each
/// parameter one takes, and for each field of one it keeps. `gpa` is for
/// what it needs while it reads; what it returns is allocated with
/// `arena`, every name copied.
pub fn takers(gpa: Allocator, arena: Allocator, tree: *const Ast) Allocator.Error![]const Taker {
    if (tree.errors.len > 0) return &.{};
    // The file's releases armed for a failure, found once and put in
    // source order: a function's are those in its body.
    var releases: std.ArrayList(Release) = .empty;
    defer releases.deinit(gpa);
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        const runs = armed(tree, node) orelse continue;
        try releases.append(gpa, .{ .at = tree.firstToken(node), .runs = runs });
    }
    std.mem.sort(Release, releases.items, {}, Release.lessThan);
    var found: std.ArrayList(Taker) = .empty;
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    var reader: Reader = .{ .arena = arena, .scratch = &scratch, .tree = tree, .releases = releases.items, .found = &found };
    try reader.read(.root, "");
    for (tree.rootDecls()) |member| {
        const decl = tree.fullVarDecl(member) orelse continue;
        const value = decl.ast.init_node.unwrap() orelse continue;
        var buffer: [2]Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, value) == null) continue;
        try reader.read(value, tree.tokenSlice(decl.ast.mut_token + 1));
    }
    return found.items;
}

/// A release armed for a failure: where it is, and what it runs.
const Release = struct {
    at: Ast.TokenIndex,
    runs: Node.Index,

    fn lessThan(_: void, a: Release, b: Release) bool {
        return a.at < b.at;
    }

    /// Whether `r` is before the token `at`.
    fn before(at: Ast.TokenIndex, r: Release) bool {
        return r.at < at;
    }
};

/// Reads a file's functions for `takers`.
const Reader = struct {
    arena: Allocator,
    /// Holds what is read of one function.
    scratch: *std.heap.ArenaAllocator,
    tree: *const Ast,
    /// The file's releases, in source order.
    releases: []const Release,
    found: *std.ArrayList(Taker),

    /// Appends what each function of `container`, named `container_name`,
    /// takes.
    fn read(r: Reader, container: Node.Index, container_name: []const u8) Allocator.Error!void {
        const tree = r.tree;
        var buffer: [2]Node.Index = undefined;
        for (tree.fullContainerDecl(&buffer, container).?.ast.members) |member| {
            if (tree.nodeTag(member) != .fn_decl) continue;
            const proto_node, const body = tree.nodeData(member).node_and_node;
            var proto_buffer: [1]Node.Index = undefined;
            const proto = tree.fullFnProto(&proto_buffer, proto_node).?;
            const name = tree.tokenSlice(proto.name_token orelse continue);
            const f = try r.readFn(proto, body);
            var params = proto.iterate(tree);
            var at: usize = 0;
            while (params.next()) |param| : (at += 1) {
                const taker: Taker = .{ .container = container_name, .name = name, .param = at, .field = null };
                try r.readParam(f, tree.tokenSlice(param.name_token orelse continue), taker);
            }
        }
    }

    /// What `readParam` asks of a function, read once for all its
    /// parameters.
    const Fn = struct {
        proto: Ast.full.FnProto,
        /// Every name in what its releases run.
        released: std.StringHashMapUnmanaged(void) = .empty,
        /// Its assignments before anything in it can fail, by the name
        /// that each one's value is, or is a field of.
        kept: std.StringHashMapUnmanaged(std.ArrayList(Node.Index)) = .empty,
    };

    /// Reads the function of `proto` and `body`, until the next is read.
    fn readFn(r: Reader, proto: Ast.full.FnProto, body: Node.Index) Allocator.Error!Fn {
        const tree = r.tree;
        _ = r.scratch.reset(.retain_capacity);
        const scratch = r.scratch.allocator();
        var f: Fn = .{ .proto = proto };
        for (r.releasesIn(body)) |release| {
            for (tree.firstToken(release.runs)..tree.lastToken(release.runs) + 1) |i| {
                const token: Ast.TokenIndex = @intCast(i);
                if (tree.tokenTag(token) == .identifier) try f.released.put(scratch, tree.tokenSlice(token), {});
            }
        }
        var buffer: [2]Node.Index = undefined;
        for (beforeFailure(tree, &buffer, body)) |statement| {
            var stores = syntax.stores(tree, statement);
            while (stores.next()) |store| {
                var value = ints.unparen(tree, store.value orelse continue);
                if (tree.nodeTag(value) == .field_access) value = ints.unparen(tree, tree.nodeData(value).node_and_token[0]);
                if (tree.nodeTag(value) != .identifier) continue;
                const entry = try f.kept.getOrPutValue(scratch, tree.tokenSlice(tree.nodeMainToken(value)), .empty);
                try entry.value_ptr.append(scratch, statement);
            }
        }
        return f;
    }

    /// The releases in `body`.
    fn releasesIn(r: Reader, body: Node.Index) []const Release {
        const from = std.sort.partitionPoint(Release, r.releases, r.tree.firstToken(body), Release.before);
        const to = std.sort.partitionPoint(Release, r.releases, r.tree.lastToken(body) + 1, Release.before);
        return r.releases[from..to];
    }

    /// Appends `taker` when the function `f` takes its parameter `name`
    /// whole, or else one for each field of it it keeps.
    fn readParam(r: Reader, f: Fn, name: []const u8, taker: Taker) Allocator.Error!void {
        const tree = r.tree;
        if (f.released.contains(name)) return r.append(taker);
        const statements = (f.kept.get(name) orelse return).items;
        if (keptIn(tree, f.proto, statements, name, null)) return r.append(taker);
        for (statements) |statement| {
            var stores = syntax.stores(tree, statement);
            while (stores.next()) |store| {
                const field = paramField(tree, store.value orelse continue, name) orelse continue;
                if (!outlives(tree, f.proto, store.place, name)) continue;
                var kept = taker;
                kept.field = field;
                try r.append(kept);
            }
        }
    }

    /// Appends `taker`, its names copied.
    fn append(r: Reader, taker: Taker) Allocator.Error!void {
        try r.found.append(r.arena, .{
            .container = try r.arena.dupe(u8, taker.container),
            .name = try r.arena.dupe(u8, taker.name),
            .param = taker.param,
            .field = if (taker.field) |field| try r.arena.dupe(u8, field) else null,
        });
    }
};

/// The field of the parameter `name` that `value` is: `url` of `req.url`.
fn paramField(tree: *const Ast, value: Node.Index, name: []const u8) ?[]const u8 {
    const held = ints.unparen(tree, value);
    if (tree.nodeTag(held) != .field_access) return null;
    const lhs, const token = tree.nodeData(held).node_and_token;
    if (!holdsParam(tree, lhs, name, null)) return null;
    return tree.tokenSlice(token);
}

/// What the run knows of the other files checked with this one: what each
/// file's functions take, by its place among them, where a name written in
/// this one leads, and this file's place.
pub const Elsewhere = struct {
    takers: []const []const Taker,
    resolver: *unrun.Resolver,
    file: usize,

    /// Whether the function `fn_expr` calls, which is no function of this
    /// file, takes its argument `index`, or that argument's `field`,
    /// whatever happens, as another file checked declares it: a function
    /// reached through the constants that import it (`text.upper(...)`),
    /// or a method of a type another file declares, the receiver's type as
    /// this file writes it (`store: *Store`). One that leads to a file
    /// imported by path that is not among those checked cannot be read,
    /// and is taken to take it: the rule misses rather than reports.
    fn takes(e: Elsewhere, arena: Allocator, t: Types, fn_expr: Node.Index, index: usize, field: ?[]const u8) Allocator.Error!bool {
        const tree = t.tree;
        if (try e.resolver.leadElsewhere(arena, e.file, tree, fn_expr)) |lead| return switch (lead) {
            .unchecked => true,
            .place => |place| switch (place.names.len) {
                1 => e.find(place.file, "", place.names[0], index, field),
                2 => e.find(place.file, place.names[0], place.names[1], index, field),
                else => false,
            },
        };
        if (tree.nodeTag(fn_expr) != .field_access) return false;
        const receiver, const name = tree.nodeData(fn_expr).node_and_token;
        const type_expr = t.typeOf(receiver, 0) orelse return false;
        const lead = try e.resolver.leadElsewhere(arena, e.file, tree, types.pointee(tree, type_expr) orelse type_expr) orelse return false;
        const place = switch (lead) {
            .unchecked => return true,
            .place => |place| place,
        };
        // A method: the receiver is its first parameter.
        return switch (place.names.len) {
            0 => e.find(place.file, "", tree.tokenSlice(name), index + 1, field),
            1 => e.find(place.file, place.names[0], tree.tokenSlice(name), index + 1, field),
            else => false,
        };
    }

    /// Whether the function `name` that `file` declares in `container`
    /// takes its parameter `param` whole, or its `field`.
    fn find(e: Elsewhere, file: usize, container: []const u8, name: []const u8, param: usize, field: ?[]const u8) bool {
        for (e.takers[file]) |taker| {
            if (taker.param != param or !std.mem.eql(u8, taker.name, name) or !std.mem.eql(u8, taker.container, container)) continue;
            const kept = taker.field orelse return true;
            if (field) |wanted| if (std.mem.eql(u8, kept, wanted)) return true;
        }
        return false;
    }
};

/// Runs the rule over `source` and compares one line per finding,
/// `line:col made <- fails`, in source order.
fn expectOrphans(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings, null);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const o = finding.detail.orphan;
        try out.writer.print("{d}:{d} {s} <- {s}{s}\n", .{ loc.line + 1, loc.column + 1, o.made, o.fails, if (o.initializer) " in an initializer" else "" });
    }
    try expect.findings(@src(), expected, out.written());
}

test "an allocation in the arguments of a call that can fail (#236)" {
    try expectOrphans(
        \\fn keep(gpa: Allocator, list: *List, s: []const u8) !void { try list.append(gpa, try gpa.dupe(u8, s)); }
        \\fn put(self: *Store, k: []const u8, v: u32) !void { try self.names.put(self.gpa, (try self.gpa.dupe(u8, k)), v); }
        \\fn note(self: *App, n: u32) !void { try self.push(try std.fmt.allocPrint(self.gpa, "{d}", .{n})); }
        \\fn lines(gpa: Allocator, out: *Lines, line: *Line) !void { try out.append(gpa, try line.toOwnedSlice(gpa)); }
        \\fn node(m: *Model) !void { try m.nodes.append(m.gpa, try m.gpa.create(Node)); }
        \\fn start(r: *Runner, arena: Allocator) !void { try r.threads.append(arena, try std.Thread.spawn(.{}, run, .{r})); }
        \\fn opened(files: *Files, arena: Allocator, dir: Dir, io: Io) !void { try files.append(arena, try dir.openFile(io, "a", .{})); }
        \\fn undone(self: *Store, s: []const u8) !void { self.list.append(self.gpa, try self.gpa.dupe(u8, s)) catch |err| { self.undo(); return err; }; }
        \\const App = struct { fn push(self: *App, text: []u8) !void { try self.entries.append(self.gpa, text); } };
    ,
        \\1:82 gpa.dupe <- list.append
        \\2:82 self.gpa.dupe <- self.names.put
        \\3:51 std.fmt.allocPrint <- self.push
        \\4:80 line.toOwnedSlice <- out.append
        \\5:54 m.gpa.create <- m.nodes.append
        \\6:76 std.Thread.spawn <- r.threads.append
        \\7:94 dir.openFile <- files.append
        \\8:75 self.gpa.dupe <- self.list.append
        \\
    );
}

test "an allocation in an initializer, with a failure after it (#237)" {
    try expectOrphans(
        \\fn open(gpa: Allocator) !Pair { var p: Pair = .{ .gpa = gpa, .a = try gpa.dupe(u8, "a"), .b = try gpa.dupe(u8, "b") }; errdefer p.close(); return p; }
        \\fn returned(self: *Client, o: Options) !Client { return .{ .key = try self.gpa.dupe(u8, o.key), .port = o.port, .host = try resolve(o.host) }; }
        \\fn tuple(gpa: Allocator, a: []const u8) ![2][]u8 { return .{ try gpa.dupe(u8, a), try std.fmt.allocPrint(gpa, "{s}!", .{a}) }; }
        \\fn typed(gpa: Allocator, n: usize) !Grid { return Grid{ .cells = try gpa.alloc(Cell, n), .marks = try gpa.alloc(bool, n) }; }
        \\fn nested(gpa: Allocator, s: []const u8) !Entry { return .{ .name = .{ .text = try gpa.dupe(u8, s) }, .id = try nextId() }; }
        \\fn appended(gpa: Allocator, list: *Entries, s: []const u8) !void { try list.append(gpa, .{ .name = try gpa.dupe(u8, s), .n = 1 }); }
        \\fn threads(gpa: Allocator) !Pool { return .{ .reader = try std.Thread.spawn(.{}, read, .{}), .buf = try gpa.alloc(u8, 64) }; }
        \\fn once(self: *App, b: Begin) !void { try self.entries.append(self.gpa, .{ .tool = .{ .name = try self.gpa.dupe(u8, b.name), .title = try self.gpa.dupe(u8, b.title) } }); }
    ,
        \\1:67 gpa.dupe <- gpa.dupe in an initializer
        \\2:67 self.gpa.dupe <- resolve in an initializer
        \\3:62 gpa.dupe <- std.fmt.allocPrint in an initializer
        \\4:66 gpa.alloc <- gpa.alloc in an initializer
        \\5:80 gpa.dupe <- nextId in an initializer
        \\6:100 gpa.dupe <- list.append in an initializer
        \\7:56 std.Thread.spawn <- gpa.alloc in an initializer
        \\8:95 self.gpa.dupe <- self.gpa.dupe in an initializer
        \\
    );
}

test "not reported: one allocation and nothing after it, an arena, a name that says neither, a call that takes it, a test (#237)" {
    try expectOrphans(
        \\fn last(gpa: Allocator, o: Options) !Client { return .{ .port = try parsePort(o.port), .key = try gpa.dupe(u8, o.key) }; }
        \\fn only(gpa: Allocator, o: Options) !Client { return .{ .key = try gpa.dupe(u8, o.key), .port = o.port }; }
        \\fn inArena(arena: Allocator) !Pair { return .{ .a = try arena.dupe(u8, "a"), .b = try arena.dupe(u8, "b") }; }
        \\fn generic(allocator: Allocator) !Pair { return .{ .a = try allocator.dupe(u8, "a"), .b = try allocator.dupe(u8, "b") }; }
        \\fn assumed(gpa: Allocator, list: *Entries, s: []const u8) !void { list.appendAssumeCapacity(.{ .name = try gpa.dupe(u8, s), .n = 1 }); }
        \\fn taken(self: *Book, gpa: Allocator, s: []const u8) !void { try self.add(gpa, .{ .name = try gpa.dupe(u8, s) }); }
        \\const Book = struct { fn add(self: *Book, gpa: Allocator, entry: Entry) !void { errdefer gpa.free(entry.name); try self.entries.append(gpa, entry); } };
        \\fn named(gpa: Allocator) !Pair { const a = try gpa.dupe(u8, "a"); errdefer gpa.free(a); const b = try gpa.dupe(u8, "b"); return .{ .gpa = gpa, .a = a, .b = b }; }
        \\test "a failure ends the test" { const p: Pair = .{ .a = try gpa.dupe(u8, "a"), .b = try gpa.dupe(u8, "b") }; _ = p; }
    , "");
}

test "not reported: an arena, a name that says neither, a call that cannot fail, one that frees it, a test (#236)" {
    try expectOrphans(
        \\fn arena(a: Allocator, list: *List, s: []const u8) !void { try list.append(a, try a.dupe(u8, s)); }
        \\fn named(arena_gpa: Allocator, list: *List, s: []const u8) !void { try list.append(arena_gpa, try arena_gpa.dupe(u8, s)); }
        \\fn field(self: *Doc, s: []const u8) !void { try self.parts.append(self.arena, try self.arena.dupe(u8, s)); }
        \\fn alias(arena_state: *std.heap.ArenaAllocator, list: *List, s: []const u8) !void { const gpa = arena_state.allocator(); try list.append(gpa, try gpa.dupe(u8, s)); }
        \\fn generic(allocator: Allocator, list: *List, s: []const u8) !void { try list.append(allocator, try allocator.dupe(u8, s)); }
        \\fn paged(list: *List, s: []const u8) !void { try list.append(std.heap.page_allocator, try std.heap.page_allocator.dupe(u8, s)); }
        \\fn assumed(gpa: Allocator, list: *List, s: []const u8) !void { try list.ensureUnusedCapacity(gpa, 1); list.appendAssumeCapacity(try gpa.dupe(u8, s)); }
        \\fn asserted(gpa: Allocator, list: *List, s: []const u8) !void { list.append(gpa, try gpa.dupe(u8, s)) catch unreachable; }
        \\fn bound(gpa: Allocator, list: *List, s: []const u8) !void { const copy = try gpa.dupe(u8, s); errdefer gpa.free(copy); try list.append(gpa, copy); }
        \\fn other(gpa: Allocator, list: *List, s: []const u8) !void { try list.append(gpa, try parse(s)); }
        \\fn spawned(gpa: Allocator, kids: *Kids, argv: []const []const u8) !void { try kids.append(gpa, try process.spawn(argv)); }
        \\fn taken(self: *Nav, gpa: Allocator, view: []const u8) !void { try self.addPane(gpa, try gpa.dupe(u8, view)); }
        \\const Nav = struct { fn addPane(self: *Nav, gpa: Allocator, view: []u8) !void { errdefer gpa.free(view); try self.panes.append(gpa, view); } };
        \\test "a failure ends the test" { try list.append(gpa, try gpa.dupe(u8, "a")); }
    , "");
}

test "an allocator's print, std.fmt.allocPrint as Zig 0.17 names it (#300)" {
    try expectOrphans(
        \\fn note(self: *App, n: u32) !void { try self.push(try self.gpa.print("{d}", .{n})); }
        \\fn keep(gpa: Allocator, list: *List, n: u32) !void { try list.append(gpa, try gpa.print("{d}", .{n})); }
        \\fn zero(gpa: Allocator, list: *ZList, n: u32) !void { try list.append(gpa, try gpa.printSentinel("{d}", .{n}, 0)); }
        \\fn pair(gpa: Allocator, a: []const u8) ![2][]u8 { return .{ try gpa.print("{s}!", .{a}), try gpa.dupe(u8, a) }; }
        \\const App = struct { fn push(self: *App, text: []u8) !void { try self.entries.append(self.gpa, text); } };
    ,
        \\1:51 self.gpa.print <- self.push
        \\2:75 gpa.print <- list.append
        \\3:76 gpa.printSentinel <- list.append
        \\4:61 gpa.print <- gpa.dupe in an initializer
        \\
    );
}

test "not reported: a print by a writer, an arena or a name that says neither (#300)" {
    try expectOrphans(
        \\fn written(gpa: Allocator, w: *Writer, list: *Lens) !void { try list.append(gpa, try w.print("{d}", .{1})); }
        \\fn arena(arena: Allocator, list: *List, n: u32) !void { try list.append(arena, try arena.print("{d}", .{n})); }
        \\fn generic(allocator: Allocator, list: *List, n: u32) !void { try list.append(allocator, try allocator.print("{d}", .{n})); }
        \\fn bound(gpa: Allocator, list: *List, n: u32) !void { const s = try gpa.print("{d}", .{n}); errdefer gpa.free(s); try list.append(gpa, s); }
    , "");
}
test "a dupe of an empty slice makes nothing, and cannot fail (#251)" {
    try expectOrphans(
        \\fn seed(gpa: Allocator, queue: *List) !void { try queue.append(gpa, try gpa.dupe(u8, "")); }
        \\fn none(gpa: Allocator, list: *List) !void { try list.append(gpa, try gpa.dupe(u8, &.{})); }
        \\fn array(self: *Store) !void { try self.list.append(self.gpa, (try self.gpa.dupe(u8, &[_]u8{}))); }
        \\fn sized(gpa: Allocator, list: *List) !void { try list.append(gpa, try gpa.dupe(u8, &[0]u8{})); }
        \\fn first(gpa: Allocator, s: []const u8) !Pair { return .{ .a = try gpa.dupe(u8, ""), .b = try gpa.dupe(u8, s) }; }
        \\fn after(gpa: Allocator, s: []const u8) !Pair { return .{ .a = try gpa.dupe(u8, s), .b = try gpa.dupe(u8, "") }; }
        \\fn inside(gpa: Allocator, list: *Entries) !void { try list.append(gpa, .{ .name = try gpa.dupe(u8, ""), .n = 1 }); }
        \\fn sentinel(gpa: Allocator, list: *List) !void { try list.append(gpa, try gpa.dupeZ(u8, "")); }
        \\fn one(gpa: Allocator, list: *List) !void { try list.append(gpa, try gpa.dupe(u8, " ")); }
        \\fn then(gpa: Allocator, s: []const u8) !Pair { return .{ .a = try gpa.dupe(u8, ""), .b = try gpa.dupe(u8, s), .c = try gpa.dupe(u8, s) }; }
        \\fn zeroed(gpa: Allocator, list: *List) !void { try list.append(gpa, try gpa.dupe(u8, &[_:0]u8{})); }
    ,
        \\8:71 gpa.dupeZ <- list.append
        \\9:66 gpa.dupe <- list.append
        \\10:90 gpa.dupe <- gpa.dupe in an initializer
        \\
    );
}

/// Runs the rule over `sources`, each a path and its source, checked
/// together as one run checks them, and compares one line per finding,
/// `path:line:col made <- fails`, in their order.
fn expectOrphansAcross(sources: []const [2][:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const trees = try arena.alloc(Ast, sources.len);
    const summaries = try arena.alloc(unrun.Summary, sources.len);
    const taking = try arena.alloc([]const Taker, sources.len);
    var parsed: usize = 0;
    defer for (trees[0..parsed]) |*tree| tree.deinit(gpa);
    for (sources, trees, summaries, taking) |file, *tree, *summary, *found| {
        tree.* = try Ast.parse(gpa, file[1], .{});
        parsed += 1;
        try std.testing.expectEqual(0, tree.errors.len);
        summary.* = try unrun.summarize(gpa, arena, try std.Io.Dir.path.resolveAlloc(arena, &.{file[0]}), tree);
        found.* = try takers(gpa, arena, tree);
    }
    var resolver: unrun.Resolver = try .init(arena, summaries);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (sources, trees, 0..) |file, *tree, f| {
        var findings: std.ArrayList(Finding) = .empty;
        try check(arena, try .init(arena, tree), &findings, .{ .takers = taking, .resolver = &resolver, .file = f });
        std.mem.sort(Finding, findings.items, {}, Finding.before);
        for (findings.items) |finding| {
            const loc = report.location(file[1], finding.offset);
            const o = finding.detail.orphan;
            try out.writer.print("{s}:{d}:{d} {s} <- {s}{s}\n", .{ file[0], loc.line + 1, loc.column + 1, o.made, o.fails, if (o.initializer) " in an initializer" else "" });
        }
    }
    try expect.findings(@src(), expected, out.written());
}

test "a callee another file checked declares is read there, and one a file not checked declares is left (#371)" {
    try expectOrphansAcross(&.{
        .{
            "text.zig",
            \\pub fn upper(gpa: Allocator, s: []const u8) ![]const u8 { errdefer gpa.free(s); const out = try gpa.alloc(u8, s.len); gpa.free(s); return out; }
            \\pub fn keeps(gpa: Allocator, list: *List, s: []u8) !void { list.last = s; try list.append(gpa, s); }
            \\pub fn navigate(gpa: Allocator, nav: *Nav, url: []u8) !void { var kept = false; defer if (!kept) gpa.free(url); try nav.go(url); kept = true; }
            \\pub fn copies(gpa: Allocator, s: []const u8) ![]u8 { return gpa.dupe(u8, s); }
            \\pub fn late(gpa: Allocator, list: *List, s: []u8) !void { try list.ensure(gpa); list.last = s; }
            \\pub fn second(gpa: Allocator, a: []u8, b: []u8) !void { errdefer gpa.free(b); try use(a, b); }
            \\pub const Book = struct {
            \\    pub fn add(self: *Book, gpa: Allocator, entry: Entry) !void { errdefer gpa.free(entry.name); try self.entries.append(gpa, entry); }
            \\    pub fn put(self: *Book, s: []u8, gpa: Allocator) !void { errdefer gpa.free(s); try self.list.append(gpa, s); }
            \\    pub fn open(self: *Book, gpa: Allocator, req: Req) !void { self.url = req.url; try self.load(gpa); }
            \\    pub fn both(self: *Book, gpa: Allocator, req: Req) !void { self.url, self.n = .{ req.url, 1 }; try self.load(gpa); }
            \\    pub fn peek(self: *Book, gpa: Allocator, req: Req) !void { var url: []u8 = undefined; url = req.url; try self.load(gpa, url); }
            \\};
            \\
        },
        .{
            "Conn.zig",
            \\const Conn = @This();
            \\pub fn push(c: *Conn, s: []u8, gpa: Allocator) !void { errdefer gpa.free(s); try c.lines.append(gpa, s); }
            \\
        },
        .{ "lib.zig", "pub const text = @import(\"text.zig\");\n" },
        .{
            "use.zig",
            \\const text = @import("text.zig");
            \\const Book = @import("text.zig").Book;
            \\const lib = @import("lib.zig");
            \\const Conn = @import("Conn.zig");
            \\const gone = @import("gone.zig");
            \\const upper = text.upper;
            \\fn tried(gpa: Allocator, s: []const u8) ![]const u8 { return try text.upper(gpa, try gpa.dupe(u8, s)); }
            \\fn wrapped(gpa: Allocator, s: []const u8) !Pair { return .{ .a = try text.upper(gpa, try gpa.dupe(u8, s)) }; }
            \\fn through(gpa: Allocator, s: []const u8) ![]const u8 { return try lib.text.upper(gpa, try gpa.dupe(u8, s)); }
            \\fn alias(gpa: Allocator, s: []const u8) ![]const u8 { return try upper(gpa, try gpa.dupe(u8, s)); }
            \\fn kept(gpa: Allocator, list: *List, s: []const u8) !void { try text.keeps(gpa, list, try gpa.dupe(u8, s)); }
            \\fn guarded(gpa: Allocator, nav: *Nav, s: []const u8) !void { try text.navigate(gpa, nav, try gpa.dupe(u8, s)); }
            \\fn typed(gpa: Allocator, book: *Book, s: []const u8) !void { try Book.add(book, gpa, .{ .name = try gpa.dupe(u8, s) }); }
            \\fn method(gpa: Allocator, book: *Book, s: []const u8) !void { try book.put(try gpa.dupe(u8, s), gpa); }
            \\fn field(gpa: Allocator, book: *Book, s: []const u8) !void { try book.open(gpa, .{ .url = try gpa.dupe(u8, s), .n = 1 }); }
            \\fn fields(gpa: Allocator, book: *Book, s: []const u8) !void { try book.both(gpa, .{ .url = try gpa.dupe(u8, s), .n = 1 }); }
            \\fn conn(gpa: Allocator, c: *Conn, s: []const u8) !void { try c.push(try gpa.dupe(u8, s), gpa); }
            \\const App = struct { book: Book, fn add(self: *App, gpa: Allocator, s: []const u8) !void { try self.book.put(try gpa.dupe(u8, s), gpa); } };
            \\fn unread(gpa: Allocator, s: []const u8) ![]const u8 { return try gone.upper(gpa, try gpa.dupe(u8, s)); }
            \\fn unreadMethod(gpa: Allocator, g: *gone.Gone, s: []const u8) !void { try g.push(gpa, try gpa.dupe(u8, s)); }
            \\fn copied(gpa: Allocator, s: []const u8) ![]u8 { return try text.copies(gpa, try gpa.dupe(u8, s)); }
            \\fn later(gpa: Allocator, list: *List, s: []const u8) !void { try text.late(gpa, list, try gpa.dupe(u8, s)); }
            \\fn first(gpa: Allocator, s: []const u8) !void { try text.second(gpa, try gpa.dupe(u8, s), try gpa.dupe(u8, s)); }
            \\fn other(gpa: Allocator, book: *Book, s: []const u8) !void { try book.open(gpa, .{ .body = try gpa.dupe(u8, s) }); }
            \\fn standard(gpa: Allocator, list: *std.ArrayList([]u8), s: []const u8) !void { try list.append(gpa, try gpa.dupe(u8, s)); }
            \\fn local(gpa: Allocator, book: *Book, s: []const u8) !void { try book.peek(gpa, .{ .url = try gpa.dupe(u8, s) }); }
            \\
        },
    },
        \\use.zig:21:78 gpa.dupe <- text.copies
        \\use.zig:22:87 gpa.dupe <- text.late
        \\use.zig:23:70 gpa.dupe <- text.second
        \\use.zig:24:92 gpa.dupe <- book.open in an initializer
        \\use.zig:25:101 gpa.dupe <- list.append
        \\use.zig:26:91 gpa.dupe <- book.peek in an initializer
        \\
    );
}

test "not reported: a callee whose plain defer releases it (#491)" {
    try expectOrphans(
        \\fn lend(gpa: Allocator, list: *List, s: []u8) !void { defer gpa.free(s); try list.appendSlice(gpa, s); }
        \\fn both(gpa: Allocator, list: *List, s: []u8) !void { defer { list.deinit(gpa); gpa.free(s); } try list.appendSlice(gpa, s); }
        \\fn lent(gpa: Allocator, list: *List, name: []const u8) !void { try lend(gpa, list, try gpa.dupe(u8, name)); try both(gpa, list, try gpa.dupe(u8, name)); }
    , "");
}

test "a callee whose defer only reads it (#491)" {
    try expectOrphans(
        \\fn lend(gpa: Allocator, list: *List, s: []u8) !void { defer log(s); try list.appendSlice(gpa, s); }
        \\fn lent(gpa: Allocator, list: *List, name: []const u8) !void { try lend(gpa, list, try gpa.dupe(u8, name)); }
    ,
        \\2:84 gpa.dupe <- lend
        \\
    );
}
