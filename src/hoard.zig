//! Rule twenty, hoard: a fuzz target that keeps memory past one input.
//!
//!     var seen: std.ArrayList([]const u8) = .empty;
//!
//!     fn one(_: void, smith: *std.testing.Smith) anyerror!void {
//!         var buf: [256]u8 = undefined;
//!         const input = buf[0..smith.slice(&buf)];
//!         try seen.append(std.heap.page_allocator, try std.heap.page_allocator.dupe(u8, input));
//!         try std.testing.expect(parse(input) != null);
//!     }
//!
//! In fuzz mode, Zig 0.17's test runner calls the function passed to
//! `std.testing.fuzz` once for each input, each time with a fresh
//! `std.testing.allocator`, and exits 1 when an input leaks from it. Memory
//! taken from any other allocator is not checked, and what a target keeps
//! of it grows with every input: over a run of millions of inputs,
//! gigabytes, out of memory, or a fuzzer that slows to a crawl, while the
//! leak check passes. A global grown with `std.testing.allocator` fails
//! that check on the first input, which is how one comes to be grown with
//! another allocator.
//!
//! The target is the second argument of `std.testing.fuzz` or
//! `testing.fuzz`: a function of the file named alone, through a container
//! the file declares (`Context.testOne`), or written in place
//! (`struct { fn f(...) ... }.f`). In it, a call takes memory from an
//! allocator the runner does not check when that allocator is the call's
//! receiver for `alloc`, `create`, `dupe` and the like, or one of its
//! arguments (`list.append(gpa, x)`, `std.fmt.allocPrint(gpa, ...)`,
//! `ArenaAllocator.init(gpa)`). Such an allocator is written in the file:
//! `std.heap.page_allocator`, `smp_allocator`, `c_allocator` or
//! `raw_c_allocator`, a local or container-level constant set to one, or a
//! field of the context that the fuzz call writes as one
//! (`std.testing.fuzz(Context{ .gpa = std.heap.page_allocator }, ...)`).
//!
//! A function handed to a wrapper around the fuzz call is a target too
//! (#136): a function declared at the top of its file whose fuzz target
//! calls one of its parameters, as a runner that also replays seeded
//! inputs under a plain `zig build test` does:
//!
//!     pub fn run(context: anytype, comptime testOne: fn (@TypeOf(context), *Draw) anyerror!void, seeded: usize) anyerror!void {
//!         try std.testing.fuzz(context, struct {
//!             fn one(ctx: @TypeOf(context), smith: *Smith) anyerror!void {
//!                 var draw: Draw = .{ .smith = smith };
//!                 try testOne(ctx, &draw);
//!             }
//!         }.one, .{});
//!         ...
//!     }
//!
//! A call to it, by name in its own file or through the constants that
//! import it in another (`fuzzing.run({}, fuzzRender, 400)`,
//! `lib.fuzzing.run(...)`), has the argument in that parameter's place read
//! as a target, with the argument in the place of the parameter the
//! wrapper hands the fuzz call as its context as the target's context.
//! Across files this needs the wrapper's file checked in the same run.
//!
//! What holds the memory is the local or place the call's result is stored
//! in, a field of an initializer it is written in (`t.b`), the receiver it
//! is called on (`seen` of `seen.append`), or the container it is put into.
//! The call is reported unless the target gives that back (`held.zig`): a
//! call there, deferred or not (an `errdefer` runs only on failure), that
//! frees, destroys, deinits, resets or clears what holds it
//! (`gpa.free(copy)`, `list.deinit(gpa)`, `arena.reset(.retain_capacity)`,
//! or `list.clearRetainingCapacity()`, whose capacity stops growing at the
//! largest input), or each item of the container (`for (list.items) |x|
//! gpa.free(x);`), itself or in a function of the file it hands them to
//! (#492). A local that is stored in something, or put into it, is given
//! back with it. A call in the arguments of one that is reported is left
//! to that one.
//!
//! A call that hands the allocator to a function takes memory when that
//! function keeps what it takes with it: one of the file's own, or one of
//! another file checked in the same run (`Elsewhere`), read with the
//! parameter as the allocator (`try validate(std.heap.page_allocator, s)`,
//! with a `validate` that frees its copy, takes none), and one of the
//! standard library, or a method of that name on something whose type is
//! not shown (`ctx.seen.append(gpa, x)`). Nothing is said of a function
//! that cannot be read, nor of what is in `std.testing`:
//! `checkAllAllocationFailures` looks for leaks itself.
//!
//! Not reported: memory from `std.testing.allocator`, or from an arena or
//! other allocator made on it, which the runner checks after each input;
//! memory made once and kept for every later input, in the branch that
//! fills a container-level `var` the first time it is found empty and
//! stores into it (`keywords orelse made: { ...; keywords = parsed; ... }`,
//! `if (cache == null) { cache = ...; }` with `null` on either side, or the
//! `else` of `if (cache != null)`); the `test` block that calls `fuzz`,
//! which runs once; a function the target calls that takes from such an
//! allocator itself, rather than one it is handed; and a container that
//! carries its own allocator, grown without naming one.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");
const expect = @import("expect.zig");
const held = @import("held.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const unrun = @import("unrun.zig");

/// Appends a finding for every call in a fuzz target that takes memory from
/// an allocator the runner does not check and that the target never gives
/// back. Everything is allocated with `arena`.
/// `wrapped`, when the run checks other files with this one, says which
/// of them declare a wrapper around the fuzz call and how this file's
/// names reach them.
pub fn check(arena: Allocator, t: types.Types, findings: *std.ArrayList(Finding), wrapped: ?Wrapped, elsewhere: ?Elsewhere) Allocator.Error!void {
    const tree = t.tree;
    // Most files fuzz nothing: look for the call, which `zig fmt` writes
    // `.fuzz(`, and for a call to another file's wrapper around one,
    // before building anything.
    const fuzzed = fuzzes(tree.source);
    const across: []const Wrapped.Call = if (wrapped) |w| try w.callsIn(arena, tree) else &.{};
    if (!fuzzed and across.len == 0) return;
    var reader: held.Reader = .{ .arena = arena, .t = t };
    var known: Rule.Known = .empty;
    var rule: Rule = .{ .arena = arena, .tree = tree, .findings = findings, .types = t, .reader = &reader, .known = &known, .elsewhere = elsewhere };
    if (fuzzed) {
        const own = try rule.wrappersHere();
        for (0..tree.nodes.len) |i| try rule.fuzzedBy(@fromBackingInt(@intCast(i)), own);
    }
    for (across) |c| try rule.throughWrapper(c.call, c.wrapper);
}

/// The wrappers around a fuzz call that `tree` declares, each named by
/// its own copy: what the run knows of a file before any is checked.
pub fn wrappers(arena: Allocator, tree: *const Ast) Allocator.Error![]const Wrapper {
    // What a parse that failed leaves is not a whole tree.
    if (tree.errors.len > 0 or !fuzzes(tree.source)) return &.{};
    var none: std.ArrayList(Finding) = .empty;
    const t: types.Types = try .init(arena, tree);
    var reader: held.Reader = .{ .arena = arena, .t = t };
    var known: Rule.Known = .empty;
    const rule: Rule = .{ .arena = arena, .tree = tree, .findings = &none, .types = t, .reader = &reader, .known = &known, .elsewhere = null };
    return rule.wrappersHere();
}

/// Whether `source` calls `fuzz`, as a target or a wrapper around one
/// does: a run in which no file does has nothing for this rule.
pub fn fuzzes(source: []const u8) bool {
    return std.mem.find(u8, source, ".fuzz(") != null;
}

/// A function that keeps memory it takes from the allocator it is handed:
/// what a call to it in another file is asked for (#492).
pub const Keeper = struct {
    /// The type, declared at the top of its file, that it is a member of.
    /// Empty for a function of the file itself.
    container: []const u8,
    name: []const u8,
    /// The parameter the allocator is, a receiver first.
    param: usize,
};

/// The functions of `tree`, of the file itself and of each type it
/// declares at the top, that keep memory they take from an allocator they
/// are handed. `gpa` is for what it needs while it reads; what it returns
/// is allocated with `arena`, every name copied.
pub fn keepers(gpa: Allocator, arena: Allocator, tree: *const Ast) Allocator.Error![]const Keeper {
    if (tree.errors.len > 0) return &.{};
    var scratch: std.heap.ArenaAllocator = .init(gpa);
    defer scratch.deinit();
    const working = scratch.allocator();
    var none: std.ArrayList(Finding) = .empty;
    const t: types.Types = try .init(working, tree);
    var reader: held.Reader = .{ .arena = working, .t = t };
    var known: Rule.Known = .empty;
    const rule: Rule = .{ .arena = working, .tree = tree, .findings = &none, .types = t, .reader = &reader, .known = &known, .elsewhere = null };
    var found: std.ArrayList(Keeper) = .empty;
    for (tree.rootDecls()) |member| {
        try rule.keeperOf(arena, &found, "", member);
        const decl = tree.fullVarDecl(member) orelse continue;
        var buffer: [2]Node.Index = undefined;
        const container = tree.fullContainerDecl(&buffer, decl.ast.init_node.unwrap() orelse continue) orelse continue;
        const name = tree.tokenSlice(decl.ast.mut_token + 1);
        for (container.ast.members) |inner| try rule.keeperOf(arena, &found, name, inner);
    }
    return found.items;
}

/// What the run knows of the other files checked with this one: the
/// functions of each that keep what they take, which file a name written
/// in this one leads to, and this file's place among them.
pub const Elsewhere = struct {
    keepers: []const []const Keeper,
    resolver: *unrun.Resolver,
    file: usize,

    /// Whether the function `fn_expr` calls, of another file, keeps memory
    /// it takes from its argument `index`. Null when nothing leads to one,
    /// and false for one in a file that is not checked, which cannot be
    /// read.
    fn keeps(e: Elsewhere, arena: Allocator, t: types.Types, fn_expr: Node.Index, index: usize) Allocator.Error!?bool {
        const tree = t.tree;
        if (try e.resolver.leadElsewhere(arena, e.file, tree, fn_expr)) |lead| return switch (lead) {
            .unchecked => false,
            .place => |place| switch (place.names.len) {
                1 => e.find(place.file, "", place.names[0], index),
                2 => e.find(place.file, place.names[0], place.names[1], index),
                else => false,
            },
        };
        // A method of a type another file declares, as this one writes it.
        if (tree.nodeTag(fn_expr) != .field_access) return null;
        const receiver, const name = tree.nodeData(fn_expr).node_and_token;
        const type_expr = t.typeOf(receiver, 0) orelse return null;
        const lead = try e.resolver.leadElsewhere(arena, e.file, tree, types.pointee(tree, type_expr) orelse type_expr) orelse return null;
        const place = switch (lead) {
            .unchecked => return false,
            .place => |place| place,
        };
        return switch (place.names.len) {
            0 => e.find(place.file, "", tree.tokenSlice(name), index + 1),
            1 => e.find(place.file, place.names[0], tree.tokenSlice(name), index + 1),
            else => false,
        };
    }

    fn find(e: Elsewhere, file: usize, container: []const u8, name: []const u8, param: usize) bool {
        for (e.keepers[file]) |keeper| {
            if (keeper.param == param and std.mem.eql(u8, keeper.name, name) and std.mem.eql(u8, keeper.container, container)) return true;
        }
        return false;
    }
};

/// A function that hands a function it is given to the fuzz call as its
/// target's own: its fuzz target calls that parameter.
pub const Wrapper = struct {
    /// Its name, as its file declares it at the top.
    name: []const u8,
    /// The place of the parameter the target calls.
    target: usize,
    /// The place of the parameter it gives the fuzz call as its context,
    /// when it gives one.
    context: ?usize,
};

/// What the run knows of the other files checked with this one: each
/// file's wrappers, by its place among them, which file a name written in
/// this one leads to, and this file's place.
pub const Wrapped = struct {
    wrappers: []const []const Wrapper,
    resolver: *unrun.Resolver,
    file: usize,

    const Call = struct { call: Node.Index, wrapper: Wrapper };

    /// The calls in `tree`, this file, to a wrapper another file declares,
    /// through the constants that import it: `fuzzing.run(...)`.
    fn callsIn(w: Wrapped, arena: Allocator, tree: *const Ast) Allocator.Error![]const Call {
        var found: std.ArrayList(Call) = .empty;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            var buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&buffer, node) orelse continue;
            if (tree.nodeTag(call.ast.fn_expr) != .field_access) continue;
            const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
            const name = tree.tokenSlice(method);
            if (!w.named(name)) continue;
            const t = try w.fileOf(arena, tree, receiver) orelse continue;
            if (t == w.file) continue;
            for (w.wrappers[t]) |wrapper| {
                if (std.mem.eql(u8, wrapper.name, name)) try found.append(arena, .{ .call = node, .wrapper = wrapper });
            }
        }
        return found.items;
    }

    /// Whether a wrapper in any file has the name `name`.
    fn named(w: Wrapped, name: []const u8) bool {
        for (w.wrappers) |file| for (file) |wrapper| {
            if (std.mem.eql(u8, wrapper.name, name)) return true;
        };
        return false;
    }

    /// The file `node`, written in this file, names: a constant set to an
    /// `@import`, and the declarations after it (`lib.fuzzing`).
    fn fileOf(w: Wrapped, arena: Allocator, tree: *const Ast, node: Node.Index) Allocator.Error!?usize {
        return try w.resolver.fileOf(w.file, try unrun.Chain.of(arena, tree, node) orelse return null);
    }
};

const hint = "take it from std.testing.allocator, which the runner checks after each input, or give it back before the input ends (`defer`)";

/// What allocates through a receiver that is the allocator itself.
const allocating = [_][]const u8{ "alloc", "alignedAlloc", "allocSentinel", "allocWithOptions", "create", "dupe", "dupeZ", "realloc" };

/// The allocators the runner does not check, by their names in `std.heap`.
const unchecked_names = [_][]const u8{ "page_allocator", "smp_allocator", "c_allocator", "raw_c_allocator" };

const Rule = struct {
    arena: Allocator,
    tree: *const Ast,
    findings: *std.ArrayList(Finding),
    types: types.Types,
    reader: *held.Reader,
    /// What `keeps` has said of a function and a parameter of it.
    known: *Known,
    elsewhere: ?Elsewhere,

    const Known = std.AutoHashMapUnmanaged(struct { Node.Index, usize }, bool);

    /// How far calls that hand the allocator on are followed. Past it a
    /// function is not said to keep anything.
    const deepest = 8;

    /// What else names an allocator the runner does not check, in the
    /// function read: the target's first parameter and the context the
    /// fuzz call passes it, for a field of the context set to one; or, in a
    /// function the target calls, the parameter the target hands one.
    const Context = struct { name: ?[]const u8 = null, value: ?Node.Index = null, param: ?[]const u8 = null };

    /// A call that takes memory, what it takes it from, and whether the
    /// function it is in keeps it, never giving it back.
    const Taker = struct { call: Node.Index, from: Node.Index, kept: bool };

    /// The function `node`, a fuzz call's second argument, names: one of
    /// the file's by name, one in a container the file declares, or one in
    /// a container written in place.
    fn targetOf(r: *const Rule, node: Node.Index) ?Node.Index {
        const tree = r.tree;
        switch (tree.nodeTag(node)) {
            .identifier => return r.types.declaredFn(node, tree.tokenSlice(tree.nodeMainToken(node))),
            .field_access => {
                const receiver, const field = tree.nodeData(node).node_and_token;
                var buffer: [2]Node.Index = undefined;
                const container = if (tree.fullContainerDecl(&buffer, receiver) != null) receiver else r.types.containerOf(receiver, 0) orelse return null;
                return types.memberFn(tree, container, tree.tokenSlice(field));
            },
            else => return null,
        }
    }

    /// Reads the target of `node` when it is a fuzz call, or a call by name
    /// to one of `own`, the wrappers the file declares.
    fn fuzzedBy(r: *Rule, node: Node.Index, own: []const Wrapper) Allocator.Error!void {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse return;
        if (isFuzz(tree, call.ast.fn_expr)) {
            if (call.ast.params.len < 2) return;
            const fn_decl = r.targetOf(call.ast.params[1]) orelse return;
            return r.target(fn_decl, call.ast.params[0]);
        }
        if (tree.nodeTag(call.ast.fn_expr) != .identifier) return;
        const name = tree.tokenSlice(tree.nodeMainToken(call.ast.fn_expr));
        for (own) |w| if (std.mem.eql(u8, w.name, name)) return r.throughWrapper(node, w);
    }

    /// Reads the function `node`, a call to the wrapper `w`, hands it, as a
    /// target given the argument in the wrapper's context place.
    fn throughWrapper(r: *Rule, node: Node.Index, w: Wrapper) Allocator.Error!void {
        var buffer: [1]Node.Index = undefined;
        const args = r.tree.fullCall(&buffer, node).?.ast.params;
        if (w.target >= args.len) return;
        const fn_decl = r.targetOf(args[w.target]) orelse return;
        const context = if (w.context) |c| if (c < args.len) args[c] else null else null;
        try r.target(fn_decl, context);
    }

    /// The wrappers the file declares: see `wrapperOf`.
    fn wrappersHere(r: *const Rule) Allocator.Error![]const Wrapper {
        var found: std.ArrayList(Wrapper) = .empty;
        for (0..r.tree.nodes.len) |i| {
            if (try r.wrapperOf(@fromBackingInt(@intCast(i)))) |w| try found.append(r.arena, w);
        }
        return found.items;
    }

    /// The wrapper `node` makes of the function around it, when `node` is a
    /// fuzz call whose target calls a parameter of that function, and the
    /// function is declared at the top of the file.
    fn wrapperOf(r: *const Rule, node: Node.Index) Allocator.Error!?Wrapper {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse return null;
        if (!isFuzz(tree, call.ast.fn_expr) or call.ast.params.len < 2) return null;
        const fn_decl = r.types.enclosingFn(node) orelse return null;
        if (r.types.parents[@backingInt(fn_decl)].unwrap() != .root) return null;
        const target_fn = r.targetOf(call.ast.params[1]) orelse return null;
        var proto_buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&proto_buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
        var nodes = r.types.within(tree.nodeData(target_fn).node_and_node[1], .everything);
        const called = while (nodes.next()) |n| {
            var inner_buffer: [1]Node.Index = undefined;
            const inner = tree.fullCall(&inner_buffer, n) orelse continue;
            if (paramIndex(tree, proto, inner.ast.fn_expr)) |at| break at;
        } else return null;
        return .{
            .name = try r.arena.dupe(u8, tree.tokenSlice(proto.name_token orelse return null)),
            .target = called,
            .context = paramIndex(tree, proto, call.ast.params[0]),
        };
    }

    /// Reports the calls in `fn_decl`, a fuzz target given `context`, that
    /// take memory it never gives back.
    fn target(r: *Rule, fn_decl: Node.Index, context: ?Node.Index) Allocator.Error!void {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
        const target_name = tree.tokenSlice(proto.name_token orelse return);
        var params = proto.iterate(tree);
        const first = params.next();
        const ctx: Context = .{ .name = if (first) |p| if (p.name_token) |t| tree.tokenSlice(t) else null else null, .value = context };

        const takers = try r.takersOf(fn_decl, ctx, 0);
        outer: for (takers) |taker| {
            if (!taker.kept) continue;
            // In the arguments of another that keeps what it takes: left to it.
            for (takers) |other| {
                if (other.call != taker.call and other.kept and r.within(taker.call, other.call)) continue :outer;
            }
            const offset = tree.tokenStart(tree.firstToken(taker.call));
            // A target fuzzed more than once is reported once.
            for (r.findings.items) |finding| if (finding.offset == offset and finding.detail == .hoard) continue :outer;
            var call_buffer: [1]Node.Index = undefined;
            try r.findings.append(r.arena, .{
                .offset = offset,
                .hint = hint,
                .detail = .{ .hoard = .{
                    .call = tree.getNodeSource(tree.fullCall(&call_buffer, taker.call).?.ast.fn_expr),
                    .allocator = tree.getNodeSource(taker.from),
                    .target = target_name,
                } },
            });
        }
    }

    /// The calls in `fn_decl` that take memory from an allocator the runner
    /// does not check, given `ctx`, each with whether `fn_decl` keeps it:
    /// never gives it back, and takes it on every input rather than once.
    fn takersOf(r: *const Rule, fn_decl: Node.Index, ctx: Context, depth: u8) Allocator.Error![]const Taker {
        const tree = r.tree;
        var takers: std.ArrayList(Taker) = .empty;
        var nodes = r.types.within(tree.nodeData(fn_decl).node_and_node[1], .everything);
        while (nodes.next()) |node| {
            var call_buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&call_buffer, node) orelse continue;
            const from = r.takesFrom(call, ctx) orelse continue;
            if (std.mem.findScalar(Node.Index, call.ast.params, from)) |at| {
                if (!try r.takesWith(node, call, at, depth)) continue;
            }
            const kept = !try r.reader.givesBack(fn_decl, node, from) and !try r.once(node, fn_decl);
            try takers.append(r.arena, .{ .call = node, .from = from, .kept = kept });
        }
        return takers.items;
    }

    /// Whether `call`, handed an allocator as its argument `at`, is known
    /// to take memory with it that is there when it returns: one of the
    /// file's own functions that keeps some, one of another file checked
    /// that does, or the standard library's. Nothing is said of a function
    /// that cannot be read, nor of `std.testing.checkAllAllocationFailures`,
    /// which looks for leaks itself.
    fn takesWith(r: *const Rule, node: Node.Index, call: Ast.full.Call, at: usize, depth: u8) Allocator.Error!bool {
        const tree = r.tree;
        const fn_expr = call.ast.fn_expr;
        if (r.types.callee(fn_expr)) |found| {
            const fn_decl, const offset = found;
            return r.keeps(fn_decl, at + offset, depth + 1);
        }
        if (r.elsewhere) |e| if (try e.keeps(r.arena, r.types, fn_expr, at)) |keeps_it| return keeps_it;
        switch (tree.nodeTag(fn_expr)) {
            // `var arena: std.heap.ArenaAllocator = .init(gpa);`
            .enum_literal => {
                const decl = tree.fullVarDecl(r.types.parents[@backingInt(node)].unwrap() orelse return false) orelse return false;
                return held.fromStd(r.types, decl.ast.type_node.unwrap() orelse return false, 0) == .yes;
            },
            .field_access => {},
            else => return false,
        }
        switch (held.fromStd(r.types, fn_expr, 0)) {
            .yes => return true,
            .testing => return false,
            .no => {},
        }
        const receiver, const method = tree.nodeData(fn_expr).node_and_token;
        const type_expr = r.types.typeOf(receiver, 0) orelse return held.isGrowing(tree.tokenSlice(method));
        return held.fromStd(r.types, types.pointee(tree, type_expr) orelse type_expr, 0) == .yes;
    }

    /// Whether `fn_decl` keeps memory it takes from its parameter `param`.
    fn keeps(r: *const Rule, fn_decl: Node.Index, param: usize, depth: u8) Allocator.Error!bool {
        if (depth > deepest) return false;
        const known = try r.known.getOrPut(r.arena, .{ fn_decl, param });
        if (known.found_existing) return known.value_ptr.*;
        // One that calls itself keeps what the rest of it does.
        known.value_ptr.* = false;
        const name = held.paramName(r.tree, fn_decl, param) orelse return false;
        for (try r.takersOf(fn_decl, .{ .param = name }, depth)) |taker| if (taker.kept) {
            try r.known.put(r.arena, .{ fn_decl, param }, true);
            return true;
        };
        return false;
    }

    /// Appends to `found` the function `member` of `container`, once for
    /// each allocator it is handed and keeps memory from.
    fn keeperOf(r: *const Rule, arena: Allocator, found: *std.ArrayList(Keeper), container: []const u8, member: Node.Index) Allocator.Error!void {
        const tree = r.tree;
        if (tree.nodeTag(member) != .fn_decl) return;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, tree.nodeData(member).node_and_node[0]).?;
        const name = tree.tokenSlice(proto.name_token orelse return);
        var params = proto.iterate(tree);
        var at: usize = 0;
        while (params.next()) |param| : (at += 1) {
            const type_expr = param.type_expr orelse continue;
            if (!std.mem.endsWith(u8, tree.getNodeSource(type_expr), "Allocator") or !try r.keeps(member, at, 0)) continue;
            try found.append(arena, .{ .container = try arena.dupe(u8, container), .name = try arena.dupe(u8, name), .param = at });
        }
    }

    /// The allocator `call` takes memory from, when it is one the runner
    /// does not check: its receiver, for `alloc` and the like, or one of
    /// its arguments. A call that gives memory back with one
    /// (`list.deinit(gpa)`) gives back what it is called on, so it is never
    /// reported.
    fn takesFrom(r: *const Rule, call: Ast.full.Call, ctx: Context) ?Node.Index {
        const tree = r.tree;
        if (tree.nodeTag(call.ast.fn_expr) == .field_access) {
            const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
            if (oneOf(tree.tokenSlice(method), &allocating) and r.unchecked(receiver, ctx, 0)) return receiver;
        }
        for (call.ast.params) |param| if (r.unchecked(param, ctx, 0)) return param;
        return null;
    }

    /// Whether `node` is an allocator the runner does not check, as the
    /// file writes it: one of `std.heap`'s, a local or container-level
    /// constant set to one, or a field of the context set to one.
    fn unchecked(r: *const Rule, node: Node.Index, ctx: Context, depth: u8) bool {
        const tree = r.tree;
        if (depth > 4) return false;
        switch (tree.nodeTag(node)) {
            .grouped_expression => return r.unchecked(tree.nodeData(node).node_and_token[0], ctx, depth + 1),
            .field_access => {
                const receiver, const field = tree.nodeData(node).node_and_token;
                const name = tree.tokenSlice(field);
                if (oneOf(name, &unchecked_names)) return syntax.lastNameIs(tree, receiver, "heap");
                // `ctx.gpa`, with the fuzz call's context writing `.gpa`.
                const ctx_name = ctx.name orelse return false;
                if (tree.nodeTag(receiver) != .identifier or !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(receiver)), ctx_name)) return false;
                const value = r.fieldOf(ctx.value orelse return false, name) orelse return false;
                return r.unchecked(value, .{}, depth + 1);
            },
            .identifier => {
                const name = tree.tokenSlice(tree.nodeMainToken(node));
                if (ctx.param) |param| if (std.mem.eql(u8, name, param)) return true;
                if (r.types.localInit(node)) |init| return r.unchecked(init, ctx, depth + 1);
                var around = r.types.enclosingContainer(node);
                while (around) |container| : (around = r.types.enclosingContainer(container)) {
                    const decl = types.memberDecl(tree, container, name) orelse continue;
                    const init = tree.fullVarDecl(decl).?.ast.init_node.unwrap() orelse return false;
                    return r.unchecked(init, ctx, depth + 1);
                }
                return false;
            },
            else => return false,
        }
    }

    /// The value the struct initializer `node`, or a local made with one,
    /// gives its field `name`.
    fn fieldOf(r: *const Rule, node: Node.Index, name: []const u8) ?Node.Index {
        const tree = r.tree;
        const literal = if (tree.nodeTag(node) == .identifier) r.types.localInit(node) orelse return null else node;
        var buffer: [2]Node.Index = undefined;
        const init = tree.fullStructInit(&buffer, literal) orelse return null;
        for (init.ast.fields) |value| {
            // `.name = value`: the name is two tokens before the value.
            if (std.mem.eql(u8, tree.tokenSlice(tree.firstToken(value) - 2), name)) return value;
        }
        return null;
    }

    /// Whether `node`, in `fn_decl`, runs for one input only: in the branch
    /// that fills a container-level `var` the first time it is found
    /// empty, and stores into it (`g orelse made: { ...; g = x; ... }`,
    /// `if (g == null) { ...; g = x; }` with `null` on either side, or the
    /// `else` of `if (g != null)`), so later inputs reuse it.
    fn once(r: *const Rule, node: Node.Index, fn_decl: Node.Index) Allocator.Error!bool {
        const tree = r.tree;
        var child = node;
        var up = r.types.parents[@backingInt(node)].unwrap();
        while (up) |parent| : ({
            child = parent;
            up = r.types.parents[@backingInt(parent)].unwrap();
        }) {
            if (parent == fn_decl) return false;
            const empty: Node.Index, const branch: Node.Index = switch (tree.nodeTag(parent)) {
                .@"orelse" => tree.nodeData(parent).node_and_node,
                .if_simple, .@"if" => fill: {
                    const full = tree.fullIf(parent).?;
                    const tag = tree.nodeTag(full.ast.cond_expr);
                    if (tag != .equal_equal and tag != .bang_equal) continue;
                    const lhs, const rhs = tree.nodeData(full.ast.cond_expr).node_and_node;
                    // `g == null` or `null == g`.
                    const g = if (syntax.isNull(tree, rhs)) lhs else if (syntax.isNull(tree, lhs)) rhs else continue;
                    // For `g != null`, the fill is in the `else`.
                    break :fill .{ g, if (tag == .equal_equal) full.ast.then_expr else full.ast.else_expr.unwrap() orelse continue };
                },
                else => continue,
            };
            if (child != branch or !r.global(empty)) continue;
            if (r.fills(branch, tree.getNodeSource(empty))) return true;
        }
        return false;
    }

    /// Whether something in `branch` stores to `place`, as written.
    fn fills(r: *const Rule, branch: Node.Index, place: []const u8) bool {
        var nodes = r.types.within(branch, .everything);
        while (nodes.next()) |node| {
            var stores = syntax.stores(r.tree, node);
            while (stores.next()) |store| if (std.mem.eql(u8, r.tree.getNodeSource(store.place), place)) return true;
        }
        return false;
    }

    /// Whether `node` names a container-level `var`, which keeps its value
    /// from one input to the next.
    fn global(r: *const Rule, node: Node.Index) bool {
        const tree = r.tree;
        if (tree.nodeTag(node) != .identifier) return false;
        const name = tree.tokenSlice(tree.nodeMainToken(node));
        var around = r.types.enclosingContainer(node);
        while (around) |container| : (around = r.types.enclosingContainer(container)) {
            const decl = types.memberDecl(tree, container, name) orelse continue;
            return tree.tokenTag(tree.fullVarDecl(decl).?.ast.mut_token) == .keyword_var;
        }
        return false;
    }

    /// Whether `node` is under `ancestor`.
    fn within(r: *const Rule, node: Node.Index, ancestor: Node.Index) bool {
        var up = r.types.parents[@backingInt(node)].unwrap();
        while (up) |parent| : (up = r.types.parents[@backingInt(parent)].unwrap()) {
            if (parent == ancestor) return true;
        }
        return false;
    }
};

/// The place of the parameter of `proto` that `node` names, when it names
/// one.
fn paramIndex(tree: *const Ast, proto: Ast.full.FnProto, node: Node.Index) ?usize {
    if (tree.nodeTag(node) != .identifier) return null;
    const name = tree.tokenSlice(tree.nodeMainToken(node));
    var params = proto.iterate(tree);
    var i: usize = 0;
    while (params.next()) |param| : (i += 1) {
        const token = param.name_token orelse continue;
        if (std.mem.eql(u8, tree.tokenSlice(token), name)) return i;
    }
    return null;
}

/// Whether `fn_expr` names `std.testing.fuzz` or `testing.fuzz`.
fn isFuzz(tree: *const Ast, fn_expr: Node.Index) bool {
    if (tree.nodeTag(fn_expr) != .field_access) return false;
    const receiver, const field = tree.nodeData(fn_expr).node_and_token;
    return std.mem.eql(u8, tree.tokenSlice(field), "fuzz") and syntax.lastNameIs(tree, receiver, "testing");
}

fn oneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col call from allocator in target`, in source order.
fn expectHoard(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings, null, null);
    std.mem.sort(Finding, findings.items, {}, Finding.before);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const h = finding.detail.hoard;
        try out.writer.print("{d}:{d} {s} from {s} in {s}\n", .{ loc.line + 1, loc.column + 1, h.call, h.allocator, h.target });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a fuzz target that keeps memory past one input (#132)" {
    try expectHoard(
        \\const std = @import("std");
        \\const heap = std.heap;
        \\const shared = std.heap.page_allocator;
        \\var seen: std.ArrayList([]const u8) = .empty;
        \\fn one(_: void, smith: *std.testing.Smith) anyerror!void { var buf: [256]u8 = undefined; const input = buf[0..smith.slice(&buf)]; try seen.append(std.heap.page_allocator, try std.heap.page_allocator.dupe(u8, input)); }
        \\fn local(_: void, smith: *std.testing.Smith) anyerror!void { const gpa = std.heap.smp_allocator; const copy = try gpa.alloc(u8, smith.value(u8)); _ = copy; }
        \\fn global(_: void, _: *std.testing.Smith) anyerror!void { _ = try shared.create(u64); }
        \\fn printed(_: void, _: *std.testing.Smith) anyerror!void { try std.testing.expect((try std.fmt.allocPrint(heap.c_allocator, "{d}", .{1})).len == 1); }
        \\fn context(ctx: Ctx, _: *std.testing.Smith) anyerror!void { var list: std.ArrayList(u8) = .empty; try list.append(ctx.gpa, 1); }
        \\fn arena(_: void, _: *std.testing.Smith) anyerror!void { var a = std.heap.ArenaAllocator.init(std.heap.page_allocator); _ = try a.allocator().alloc(u8, 4); }
        \\fn onFailure(_: void, _: *std.testing.Smith) anyerror!void { const copy = try std.heap.page_allocator.dupe(u8, "x"); errdefer std.heap.page_allocator.free(copy); }
        \\fn elements(_: void, _: *std.testing.Smith) anyerror!void { var list: std.ArrayList([]u8) = .empty; defer list.deinit(shared); try list.append(shared, try shared.dupe(u8, "x")); }
        \\fn unbound(_: void, _: *std.testing.Smith) anyerror!void { const a = try shared.alloc(u8, 1); defer shared.free(a); try std.testing.expect((try shared.dupe(u8, "x")).len == 1); }
        \\fn memoLocal(_: void, _: *std.testing.Smith) anyerror!void { var cache: ?[]u8 = null; const c = cache orelse made: { const x = try shared.dupe(u8, "x"); cache = x; break :made x; }; _ = c; }
        \\var never: ?[]u8 = null;
        \\fn unfilled(_: void, _: *std.testing.Smith) anyerror!void { var last: []u8 = undefined; const c = never orelse made: { last = try shared.dupe(u8, "x"); break :made last; }; _ = c; }
        \\fn keep(gpa: std.mem.Allocator, s: []const u8) !void { try seen.append(gpa, try gpa.dupe(u8, s)); }
        \\fn keeping(_: void, _: *std.testing.Smith) anyerror!void { try keep(std.heap.page_allocator, "x"); }
        \\fn copyOf(gpa: std.mem.Allocator, s: []const u8) ![]u8 { return gpa.dupe(u8, s); }
        \\fn copied(_: void, _: *std.testing.Smith) anyerror!void { _ = try copyOf(shared, "x"); }
        \\const Bag = struct { items: std.ArrayList(u8) = .empty, fn put(b: *Bag, gpa: std.mem.Allocator) !void { try b.items.append(gpa, 1); } };
        \\var bag: Bag = .{};
        \\fn bagged(_: void, _: *std.testing.Smith) anyerror!void { try bag.put(std.heap.page_allocator); }
        \\const Ctx = struct { gpa: std.mem.Allocator };
        \\const Context = struct { fn testOne(_: Context, _: *std.testing.Smith) anyerror!void { _ = try std.heap.raw_c_allocator.alloc(u8, 1); } };
        \\test "fuzz" {
        \\    try std.testing.fuzz({}, one, .{});
        \\    try std.testing.fuzz({}, one, .{});
        \\    try std.testing.fuzz({}, local, .{});
        \\    try std.testing.fuzz({}, global, .{});
        \\    const testing = std.testing;
        \\    try testing.fuzz({}, printed, .{});
        \\    try std.testing.fuzz(Ctx{ .gpa = std.heap.page_allocator }, context, .{});
        \\    try std.testing.fuzz({}, arena, .{});
        \\    try std.testing.fuzz({}, onFailure, .{});
        \\    try std.testing.fuzz({}, elements, .{});
        \\    try std.testing.fuzz({}, unbound, .{});
        \\    try std.testing.fuzz({}, memoLocal, .{});
        \\    try std.testing.fuzz({}, unfilled, .{});
        \\    try std.testing.fuzz({}, keeping, .{});
        \\    try std.testing.fuzz({}, copied, .{});
        \\    try std.testing.fuzz({}, bagged, .{});
        \\    try std.testing.fuzz(Context{}, Context.testOne, .{});
        \\    try std.testing.fuzz({}, struct { fn f(_: void, _: *std.testing.Smith) anyerror!void { _ = try std.heap.page_allocator.alloc(u8, 1); } }.f, .{});
        \\}
    ,
        \\5:135 seen.append from std.heap.page_allocator in one
        \\6:115 gpa.alloc from gpa in local
        \\7:67 shared.create from shared in global
        \\8:88 std.fmt.allocPrint from heap.c_allocator in printed
        \\9:103 list.append from ctx.gpa in context
        \\10:66 std.heap.ArenaAllocator.init from std.heap.page_allocator in arena
        \\11:79 std.heap.page_allocator.dupe from std.heap.page_allocator in onFailure
        \\12:156 shared.dupe from shared in elements
        \\13:145 shared.dupe from shared in unbound
        \\14:132 shared.dupe from shared in memoLocal
        \\16:131 shared.dupe from shared in unfilled
        \\18:64 keep from std.heap.page_allocator in keeping
        \\20:67 copyOf from shared in copied
        \\23:63 bag.put from std.heap.page_allocator in bagged
        \\25:96 std.heap.raw_c_allocator.alloc from std.heap.raw_c_allocator in testOne
        \\44:100 std.heap.page_allocator.alloc from std.heap.page_allocator in f
        \\
    );
}

test "a function handed to a wrapper around the fuzz call, in the same file (#136)" {
    try expectHoard(
        \\const std = @import("std");
        \\const Smith = std.testing.Smith;
        \\pub fn run(context: anytype, comptime testOne: fn (@TypeOf(context), *Smith) anyerror!void, seeded: usize) anyerror!void { try std.testing.fuzz(context, struct { fn one(ctx: @TypeOf(context), smith: *Smith) anyerror!void { try testOne(ctx, smith); } }.one, .{}); _ = seeded; }
        \\fn leaky(_: void, _: *Smith) anyerror!void { _ = try std.heap.page_allocator.alloc(u8, 1); }
        \\fn withGpa(ctx: Ctx, _: *Smith) anyerror!void { var list: std.ArrayList(u8) = .empty; try list.append(ctx.gpa, 1); }
        \\fn freed(_: void, _: *Smith) anyerror!void { const a = try std.heap.page_allocator.alloc(u8, 1); std.heap.page_allocator.free(a); }
        \\fn checked(ctx: Ctx, _: *Smith) anyerror!void { var list: std.ArrayList(u8) = .empty; try list.append(ctx.gpa, 1); }
        \\fn fixed(comptime testOne: fn (void, *Smith) anyerror!void) anyerror!void { _ = testOne; try std.testing.fuzz({}, plain, .{}); }
        \\fn plain(_: void, _: *Smith) anyerror!void {}
        \\fn passedOnly(_: void, _: *Smith) anyerror!void { _ = try std.heap.page_allocator.alloc(u8, 1); }
        \\test "fuzz" {
        \\    try run({}, leaky, 10);
        \\    try run(Ctx{ .gpa = std.heap.page_allocator }, withGpa, 10);
        \\    try run({}, freed, 10);
        \\    try run(Ctx{ .gpa = std.testing.allocator }, checked, 10);
        \\    try fixed(passedOnly);
        \\}
    ,
        \\4:54 std.heap.page_allocator.alloc from std.heap.page_allocator in leaky
        \\5:91 list.append from ctx.gpa in withGpa
        \\
    );
}

test "a file that does not parse declares no wrapper" {
    const gpa = std.testing.allocator;
    var arena: std.heap.ArenaAllocator = .init(gpa);
    defer arena.deinit();
    const whole =
        \\pub fn run(context: anytype, comptime one: fn (@TypeOf(context), *Smith) anyerror!void) !void {
        \\    try std.testing.fuzz(context, struct { fn all(c: @TypeOf(context), s: *Smith) !void { try one(c, s); } }.all, .{});
        \\}
    ;
    // `@TypeOf(` is not closed.
    const broken =
        \\pub fn run(context: anytype, comptime one: fn (@TypeOf(context std.testing.Smith) anyerror!void,
        \\) ) anyerror!void {
        \\    try std.testing.fuzz(context, struct { fn all(c: @TypeOf(context), s: *Smith) !void { try one(c, s); } }.all, .{});
        \\}
    ;
    for ([_][:0]const u8{ whole, broken }, [_]usize{ 1, 0 }) |source, expected| {
        var tree: Ast = try .parse(gpa, source, .{});
        defer tree.deinit(gpa);
        try std.testing.expectEqual(expected == 0, tree.errors.len > 0);
        try std.testing.expectEqual(expected, (try wrappers(arena.allocator(), &tree)).len);
    }
}

test "given back, checked by the runner, or not a fuzz target: not reported" {
    try expectHoard(
        \\const std = @import("std");
        \\var seen: std.ArrayList(u8) = .empty;
        \\fn checked(_: void, _: *std.testing.Smith) anyerror!void { const copy = try std.testing.allocator.dupe(u8, "x"); _ = copy; }
        \\fn freed(_: void, _: *std.testing.Smith) anyerror!void { const copy = try std.heap.page_allocator.dupe(u8, "x"); defer std.heap.page_allocator.free(copy); }
        \\fn destroyed(_: void, _: *std.testing.Smith) anyerror!void { const n = try std.heap.page_allocator.create(u64); std.heap.page_allocator.destroy(n); }
        \\fn listed(_: void, _: *std.testing.Smith) anyerror!void { var list: std.ArrayList(u8) = .empty; defer list.deinit(std.heap.page_allocator); try list.append(std.heap.page_allocator, 1); }
        \\fn cleared(_: void, _: *std.testing.Smith) anyerror!void { defer seen.clearRetainingCapacity(); try seen.append(std.heap.page_allocator, 1); }
        \\fn arena(_: void, _: *std.testing.Smith) anyerror!void { var a = std.heap.ArenaAllocator.init(std.heap.page_allocator); defer a.deinit(); _ = try a.allocator().alloc(u8, 4); }
        \\fn onArena(_: void, _: *std.testing.Smith) anyerror!void { var a = std.heap.ArenaAllocator.init(std.testing.allocator); _ = try a.allocator().alloc(u8, 4); }
        \\fn context(ctx: Ctx, _: *std.testing.Smith) anyerror!void { var list: std.ArrayList(u8) = .empty; try list.append(ctx.gpa, 1); }
        \\fn helper() !void { _ = try std.heap.page_allocator.alloc(u8, 1); }
        \\fn calls(_: void, _: *std.testing.Smith) anyerror!void { try helper(); }
        \\fn notFuzzed(_: void, _: *std.testing.Smith) anyerror!void { _ = try std.heap.page_allocator.alloc(u8, 1); }
        \\fn other(_: void, _: *std.testing.Smith) anyerror!void { _ = try mine.page_allocator.alloc(u8, 1); }
        \\var keywords: ?[]u8 = null;
        \\var cached: ?[]u8 = null;
        \\fn memo(_: void, _: *std.testing.Smith) anyerror!void { const k = keywords orelse made: { const x = try std.heap.page_allocator.dupe(u8, "x"); keywords = x; break :made x; }; _ = k; }
        \\fn filled(_: void, _: *std.testing.Smith) anyerror!void { if (cached == null) { cached = try std.heap.page_allocator.dupe(u8, "y"); } }
        \\var first: ?[]u8 = null;
        \\var later: ?[]u8 = null;
        \\fn nullFirst(_: void, _: *std.testing.Smith) anyerror!void { if (null == first) { first = try std.heap.page_allocator.dupe(u8, "x"); } }
        \\fn notNull(_: void, _: *std.testing.Smith) anyerror!void { if (later != null) {} else { later = try std.heap.page_allocator.dupe(u8, "z"); } }
        \\var bare: ?[]u8 = null;
        \\fn noBlock(_: void, _: *std.testing.Smith) anyerror!void { if (bare == null) bare = try std.heap.page_allocator.dupe(u8, "x"); }
        \\fn validate(gpa: std.mem.Allocator, s: []const u8) !void { const copy = try gpa.dupe(u8, s); gpa.free(copy); }
        \\fn scratch(_: void, _: *std.testing.Smith) anyerror!void { try validate(std.heap.page_allocator, "x"); }
        \\const Box = struct { fn check(b: *Box, gpa: std.mem.Allocator) !void { _ = b; const c = try gpa.alloc(u8, 1); defer gpa.free(c); } };
        \\fn boxed(_: void, _: *std.testing.Smith) anyerror!void { var b: Box = .{}; try b.check(std.heap.page_allocator); }
        \\const Ctx = struct { gpa: std.mem.Allocator };
        \\const mine = struct { const page_allocator = std.testing.allocator; };
        \\test "fuzz" {
        \\    const once = try std.heap.page_allocator.alloc(u8, 1);
        \\    _ = once;
        \\    try std.testing.fuzz({}, checked, .{});
        \\    try std.testing.fuzz({}, freed, .{});
        \\    try std.testing.fuzz({}, destroyed, .{});
        \\    try std.testing.fuzz({}, noBlock, .{});
        \\    try std.testing.fuzz({}, listed, .{});
        \\    try std.testing.fuzz({}, cleared, .{});
        \\    try std.testing.fuzz({}, arena, .{});
        \\    try std.testing.fuzz({}, onArena, .{});
        \\    try std.testing.fuzz(Ctx{ .gpa = std.testing.allocator }, context, .{});
        \\    try std.testing.fuzz({}, calls, .{});
        \\    try std.testing.fuzz({}, other, .{});
        \\    try std.testing.fuzz({}, memo, .{});
        \\    try std.testing.fuzz({}, filled, .{});
        \\    try std.testing.fuzz({}, nullFirst, .{});
        \\    try std.testing.fuzz({}, notNull, .{});
        \\    try std.testing.fuzz({}, scratch, .{});
        \\    try std.testing.fuzz({}, boxed, .{});
        \\    try app_testing.fuzz({}, notFuzzed, .{});
        \\}
    , "");
}

test "given back through a field, a container's items, a helper or what holds it (#492)" {
    try expectHoard(
        \\const std = @import("std");
        \\const page = std.heap.page_allocator;
        \\const T = struct { b: []u8, c: ?[]u8 = null, fn close(t: *T, gpa: std.mem.Allocator) void { gpa.free(t.b); } };
        \\fn items(_: void, s: *std.testing.Smith) !void { var list: std.ArrayList([]u8) = .empty; defer { for (list.items) |x| page.free(x); list.deinit(page); } try list.append(page, try page.dupe(u8, name(s))); }
        \\fn popped(_: void, s: *std.testing.Smith) !void { var list: std.ArrayList(T) = .empty; defer { while (list.pop()) |x| page.free(x.b); list.deinit(page); } try list.append(page, .{ .b = try page.dupe(u8, name(s)) }); }
        \\fn mapped(_: void, s: *std.testing.Smith) !void { var map: std.StringHashMapUnmanaged(u8) = .empty; defer { var it = map.keyIterator(); while (it.next()) |k| page.free(k.*); map.deinit(page); } const key = try page.dupe(u8, name(s)); try map.put(page, key, 1); }
        \\fn slotted(_: void, s: *std.testing.Smith) !void { var list: std.ArrayList([]u8) = .empty; defer { for (0..list.items.len) |i| page.free(list.items[i]); list.deinit(page); } const slot = try list.addOne(page); slot.* = try page.dupe(u8, name(s)); }
        \\fn field(_: void, s: *std.testing.Smith) !void { const t: T = .{ .b = try page.dupe(u8, name(s)) }; defer page.free(t.b); }
        \\fn whole(_: void, s: *std.testing.Smith) !void { var t: T = .{ .b = try page.dupe(u8, name(s)) }; defer t.close(page); }
        \\fn made(_: void, s: *std.testing.Smith) !void { const t = try page.create(T); defer { page.free(t.b); page.destroy(t); } t.* = .{ .b = try page.dupe(u8, name(s)) }; }
        \\fn labelled(_: void, s: *std.testing.Smith) !void { const c = blk: { const x = try page.dupe(u8, name(s)); break :blk x; }; defer page.free(c); }
        \\fn drop(gpa: std.mem.Allocator, list: *std.ArrayList([]u8)) void { for (list.items) |x| gpa.free(x); list.deinit(gpa); }
        \\fn dropped(_: void, s: *std.testing.Smith) !void { var list: std.ArrayList([]u8) = .empty; defer drop(page, &list); try list.append(page, try page.dupe(u8, name(s))); }
        \\fn eat(gpa: std.mem.Allocator, s: []u8) void { gpa.free(s); }
        \\fn eaten(_: void, s: *std.testing.Smith) !void { eat(page, try page.dupe(u8, name(s))); }
        \\fn either(_: void, s: *std.testing.Smith) !void { const x = if (s.value(bool)) try page.dupe(u8, name(s)) else null; defer if (x) |v| page.free(v); }
        \\fn unread(_: void, s: *std.testing.Smith) !void { try other.check(page, name(s)); const x = try page.dupe(u8, name(s)); other.take(page, x); s.ctx.feed(try page.dupe(u8, name(s))); }
        \\fn failing(_: void, _: *std.testing.Smith) !void { try std.testing.checkAllAllocationFailures(page, eaten, .{}); }
        \\fn twoDeep(gpa: std.mem.Allocator, s: []const u8) !void { try inner(gpa, s); }
        \\fn inner(gpa: std.mem.Allocator, s: []const u8) !void { const c = try gpa.dupe(u8, s); defer gpa.free(c); }
        \\fn deep(_: void, s: *std.testing.Smith) !void { try twoDeep(page, name(s)); }
        \\fn within(_: void, s: *std.testing.Smith) !void { var o: other.Outer = .{}; defer o.inner.deinit(page); o.inner.name = try page.dupe(u8, name(s)); }
        \\test "fuzz" {
        \\    try std.testing.fuzz({}, items, .{});
        \\    try std.testing.fuzz({}, popped, .{});
        \\    try std.testing.fuzz({}, mapped, .{});
        \\    try std.testing.fuzz({}, slotted, .{});
        \\    try std.testing.fuzz({}, field, .{});
        \\    try std.testing.fuzz({}, whole, .{});
        \\    try std.testing.fuzz({}, made, .{});
        \\    try std.testing.fuzz({}, labelled, .{});
        \\    try std.testing.fuzz({}, dropped, .{});
        \\    try std.testing.fuzz({}, eaten, .{});
        \\    try std.testing.fuzz({}, either, .{});
        \\    try std.testing.fuzz({}, unread, .{});
        \\    try std.testing.fuzz({}, failing, .{});
        \\    try std.testing.fuzz({}, deep, .{});
        \\    try std.testing.fuzz({}, within, .{});
        \\}
    , "");
}

test "kept, though something near it is given back (#492)" {
    try expectHoard(
        \\const std = @import("std");
        \\const page = std.heap.page_allocator;
        \\const T = struct { b: []u8, c: []u8, fn close(t: *T, gpa: std.mem.Allocator) void { gpa.free(t.b); } };
        \\fn elements(_: void, s: *std.testing.Smith) !void { var list: std.ArrayList([]u8) = .empty; defer list.deinit(page); const x = try page.dupe(u8, name(s)); try list.append(page, x); }
        \\fn others(_: void, s: *std.testing.Smith) !void { var a: std.ArrayList([]u8) = .empty; var b: std.ArrayList([]u8) = .empty; defer { for (a.items) |x| page.free(x); a.deinit(page); b.deinit(page); } try b.append(page, try page.dupe(u8, name(s))); }
        \\fn field(_: void, s: *std.testing.Smith) !void { const t: T = .{ .b = &.{}, .c = try page.dupe(u8, name(s)) }; defer page.free(t.b); }
        \\fn closed(_: void, s: *std.testing.Smith) !void { var t: T = .{ .b = &.{}, .c = try page.dupe(u8, name(s)) }; defer t.close(page); }
        \\fn read(_: void, s: *std.testing.Smith) !void { const x = try page.dupe(u8, name(s)); try look(x); try other.look(x); _ = x; }
        \\fn look(s: []const u8) !void { if (s.len == 1) return error.One; }
        \\fn detached(_: void, s: *std.testing.Smith) !void { var list: std.ArrayList(u8) = .empty; defer list.deinit(page); try list.appendSlice(page, name(s)); const all = try list.toOwnedSlice(page); try look(all); }
        \\fn onError(_: void, s: *std.testing.Smith) !void { var list: std.ArrayList([]u8) = .empty; defer list.deinit(page); errdefer for (list.items) |x| page.free(x); try list.append(page, try page.dupe(u8, name(s))); }
        \\fn twoDeep(gpa: std.mem.Allocator, s: []const u8) !void { try inner(gpa, s); }
        \\fn inner(gpa: std.mem.Allocator, s: []const u8) !void { _ = try gpa.dupe(u8, s); }
        \\fn deep(_: void, s: *std.testing.Smith) !void { try twoDeep(page, name(s)); }
        \\fn begun(_: void, _: *std.testing.Smith) !void { var a: std.heap.ArenaAllocator = .init(page); _ = try a.allocator().alloc(u8, 4); }
        \\test "fuzz" {
        \\    try std.testing.fuzz({}, elements, .{});
        \\    try std.testing.fuzz({}, others, .{});
        \\    try std.testing.fuzz({}, field, .{});
        \\    try std.testing.fuzz({}, closed, .{});
        \\    try std.testing.fuzz({}, read, .{});
        \\    try std.testing.fuzz({}, detached, .{});
        \\    try std.testing.fuzz({}, onError, .{});
        \\    try std.testing.fuzz({}, deep, .{});
        \\    try std.testing.fuzz({}, begun, .{});
        \\}
    ,
        \\4:132 page.dupe from page in elements
        \\5:222 page.dupe from page in others
        \\6:86 page.dupe from page in field
        \\7:85 page.dupe from page in closed
        \\8:63 page.dupe from page in read
        \\10:169 list.toOwnedSlice from page in detached
        \\11:187 page.dupe from page in onError
        \\14:53 twoDeep from page in deep
        \\15:83 .init from page in begun
        \\
    );
}

/// Runs the rule over `sources`, each a path and its text, checked
/// together, and compares one line per finding.
fn expectHoardAcross(sources: []const [2][:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const trees = try arena.alloc(Ast, sources.len);
    const summaries = try arena.alloc(unrun.Summary, sources.len);
    const keeping = try arena.alloc([]const Keeper, sources.len);
    for (sources, trees, summaries, keeping) |source, *tree, *summary, *declared| {
        tree.* = try Ast.parse(arena, source[1], .{});
        try std.testing.expectEqual(0, tree.errors.len);
        summary.* = try unrun.summarize(gpa, arena, source[0], tree);
        declared.* = try keepers(gpa, arena, tree);
    }
    var resolver: unrun.Resolver = try .init(arena, summaries);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (sources, trees, 0..) |source, *tree, f| {
        var findings: std.ArrayList(Finding) = .empty;
        try check(arena, try .init(arena, tree), &findings, null, .{ .keepers = keeping, .resolver = &resolver, .file = f });
        for (findings.items) |finding| {
            const loc = report.location(source[1], finding.offset);
            try out.writer.print("{s}:{d}:{d} {s}\n", .{ source[0], loc.line + 1, loc.column + 1, finding.detail.hoard.call });
        }
    }
    try expect.findings(@src(), expected, out.written());
}

test "a function another file declares is read there (#492)" {
    try expectHoardAcross(&.{
        .{
            "lib.zig",
            \\const std = @import("std");
            \\pub fn roundTrip(gpa: std.mem.Allocator, input: []const u8) !void { const c = try gpa.dupe(u8, input); defer gpa.free(c); if (c.len != input.len) return error.Bad; }
            \\pub fn copy(gpa: std.mem.Allocator, input: []const u8) ![]u8 { return gpa.dupe(u8, input); }
            \\pub const Box = struct { all: std.ArrayList(u8) = .empty, pub fn add(b: *Box, gpa: std.mem.Allocator) !void { try b.all.append(gpa, 1); } pub fn check(_: *Box, gpa: std.mem.Allocator) !void { gpa.free(try gpa.alloc(u8, 1)); } };
        },
        .{
            "t.zig",
            \\const std = @import("std");
            \\const lib = @import("lib.zig");
            \\const gone = @import("gone.zig");
            \\const page = std.heap.page_allocator;
            \\var box: lib.Box = .{};
            \\fn one(_: void, _: *std.testing.Smith) !void { try lib.roundTrip(page, "x"); try gone.any(page); const c = try lib.copy(page, "x"); defer page.free(c); try box.check(page); }
            \\fn two(_: void, _: *std.testing.Smith) !void { _ = try lib.copy(page, "x"); }
            \\fn three(_: void, _: *std.testing.Smith) !void { try box.add(page); }
            \\fn four(_: void, _: *std.testing.Smith) !void { var b: lib.Box = .{}; defer b.deinit(page); try b.add(page); }
            \\test { try std.testing.fuzz({}, one, .{}); try std.testing.fuzz({}, two, .{}); try std.testing.fuzz({}, three, .{}); try std.testing.fuzz({}, four, .{}); }
        },
    },
        \\t.zig:7:56 lib.copy
        \\t.zig:8:54 box.add
        \\
    );
}
