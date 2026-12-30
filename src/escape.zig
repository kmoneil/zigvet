//! Rule one, escape: a pointer or slice into stack memory that leaves the
//! function that made it.
//!
//! Each function is checked in two passes. The first walks the body with a
//! scope chain, resolving every identifier to the parameter, local or
//! capture it names, and collecting the sinks: `return`, a store through a
//! parameter, and a store to a container-level variable. The second follows
//! each sink's value back through `if`, `switch`, `orelse`, `catch`, labeled
//! blocks, locals, the elements and fields of a local made with an
//! initializer, what is stored into a field or element of a local that
//! leaves whole (`s.w = .fixed(&s.buf); return s;`), the `std` calls that
//! return a view of an argument (`std.fmt.bufPrint`, `std.mem.sliceTo`,
//! ...) or hold the buffer they are given (`std.Io.Writer.fixed`,
//! `file.writer(io, &buf)`), memory handed out by an allocator made over a
//! buffer (`std.heap.FixedBufferAllocator.init(&buf)`), what a reader or a
//! writer over a buffer returns of it (`w.buffered()`), and the file's own
//! functions that return part of what a pointer parameter points at, or of a
//! slice parameter (`return bytes[1..];`), or whose result holds a copy of an
//! argument or of the receiver (`ctx.render(.{ .errors = &errs })`,
//! `buffer.reader()`), and reports a
//! value that is the address or a slice of stack memory whose contents are
//! not comptime-known. What such a call is given is followed the same way,
//! back through a `catch`, an `if` and the like (#553).
//!
//! A struct's field is known to be an array when the file declares the
//! struct: a type is resolved by name through the containers around where it
//! is written (`Id`, `Self`, `@This()`), never across files. So
//! `id.bytes[0..n]` of an `id: Id` held by value is reported when `bytes` is
//! `[8]u8`, and not when it is a slice, which points elsewhere. Fields held
//! by value are followed as deep as the file's types show them
//! (`t.name.bytes`), and a `for` loop's capture held by value has the type
//! of an element of its input, when the file writes that input's type. An
//! `if` or `while` capture held by value has the payload of its condition's
//! type: the optional or error union a binding or field is declared with,
//! or that a function of the file's own returns, called in the condition or
//! in the initializer of a local declared without a type.
//!
//! Comptime-known memory is static, so `&.{"literal"}` is fine and
//! `&.{f()}` is not: a call is evaluated at run time unless it is under
//! `comptime`, or the callee is an `inline fn` (or returns a comptime-only
//! type) given comptime-known arguments. A function that only ever runs at
//! compile time is not checked: one returning a comptime-only type, one
//! with a `var` only comptime allows (`var count = 0;`), and one the file
//! uses at least once and only ever calls at compile time, under
//! `comptime`, in container-level code or from another such function. The
//! one accepted false positive is any other function only ever called at
//! compile time, such as one called from another file; it can say
//! `comptime`, or carry an allow comment.
//!
//! Returned, any stack address is reported. Stored through a parameter or
//! to a container-level variable, only a temporary (`&.{...}`, `&f()`) is:
//! a named local stored outward is usually deliberate and bounded by the
//! call, and a store a `defer` undoes is not reported at all. A capture held
//! by value in a loop or an `if` is the exception: it is a copy made for one
//! turn, or for the if's branch, so what points into it is reported stored
//! outward, and kept in a local that outlives it: one declared outside the
//! loop or the `if`, or one whose initializer is the `if` (`const text = if
//! (said) |g| g.buf[0..g.len] else "";`). A store through a pointer capture
//! is a store into what its loop or `if` walks. What a std list or map
//! reached through a parameter keeps (`out.append(gpa, &.{ y, y + 1 })`)
//! is reported as a store through it is (#411).
//!
//! A local declared in a block is gone at the block's `}` the same way
//! (#278): what points into its own memory, kept in a local of a block
//! around it, through a labeled block's `break` or a store, is reported
//! when that local is named after the statement that holds the block, in
//! the block that declares it. Named only inside, or only in another
//! branch of the `if` or `switch` the block is one of, it is not. A
//! temporary is gone with the block it is made in, and in a loop with the
//! turn, braces or not, and is reported kept so the same way (#410); one
//! a labeled block breaks with is what the block gives, not its own.
//!
//! An entry a directory walker or iterator hands out is lent for one turn
//! of its loop the same way, though not on the stack (#386): the next
//! `next()` writes over a `std.Io.Dir.Walker` entry's `path` and
//! `basename`, and its `deinit()` frees them, and the next `next()` of a
//! `Dir.Iterator` writes over an entry's `name`. One kept by a list or a
//! map declared outside the loop, through `append`, `put` and the like
//! (`std_keeping_methods`), is reported. So is stack memory of a turn
//! (a temporary made in it, a local declared in it, what points into a
//! capture held by value) kept by std's list or map, by its written type,
//! that outlives the turn (#410).

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");
const expect = @import("expect.zig");
const ints = @import("ints.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const Sink = report.Sink;
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;
const elementOf = types.elementOf;
const payload = types.payload;
const pointee = types.pointee;

/// Appends a finding for every escape in `tree`. Everything, findings
/// included, is allocated with `arena`, which must outlive the findings.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    return checkWalking(arena, t, findings, walked_scope);
}

/// How many bindings in scope a name is looked for among by walking them.
/// Past it, the file's names are numbered (`Numbered`). A function a
/// person wrote stays well under it, so only generated code, or a file
/// made to be slow, pays for the numbering.
const walked_scope = 128;

/// `check`, with a scope walked for a name up to `walked` bindings.
fn checkWalking(arena: Allocator, t: Types, findings: *std.ArrayList(Finding), walked: usize) Allocator.Error!void {
    const tree = t.tree;
    var rule: Rule = .{ .arena = arena, .tree = tree, .findings = findings, .types = t, .walked = walked };
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .fn_decl) continue;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, tree.nodeData(node).node_and_node[0]).?;
        const name = tree.tokenSlice(proto.name_token orelse continue);
        const gop = try rule.comptime_result_fns.getOrPut(arena, name);
        const evaluated = evaluatedAs(t, proto);
        if (!gop.found_existing or @backingInt(evaluated) < @backingInt(gop.value_ptr.*)) gop.value_ptr.* = evaluated;
    }
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) != .fn_decl) continue;
        const before = findings.items.len;
        try rule.function(node);
        // Asked only of a function that made a finding, as most make none.
        if (findings.items.len > before and try rule.compileTime(node)) findings.shrinkRetainingCapacity(before);
    }
}

/// Whether `fn_decl` is exported, and so may be called from anywhere.
fn isExported(tree: *const Ast, fn_decl: Node.Index) bool {
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
    return tree.tokenTag(proto.extern_export_inline_token orelse return false) == .keyword_export;
}

/// Whether `body` declares a `var` only comptime allows: an untyped number
/// (`var count = 0;`) is a comptime_int, which only comptime lets change.
fn countsAtComptime(arena: Allocator, tree: *const Ast, body: Node.Index) Allocator.Error!bool {
    var stack: std.ArrayList(Node.Index) = .empty;
    try stack.append(arena, body);
    while (stack.pop()) |node| {
        if (tree.nodeTag(node) == .fn_decl) continue;
        var buffer: [2]Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, node) != null) continue;
        if (tree.fullVarDecl(node)) |decl| {
            if (tree.tokenTag(decl.ast.mut_token) == .keyword_var and decl.comptime_token == null and decl.ast.type_node == .none) {
                if (decl.ast.init_node.unwrap()) |init| {
                    const literal = if (tree.nodeTag(init) == .negation) tree.nodeData(init).node else init;
                    if (tree.nodeTag(literal) == .number_literal) return true;
                }
            }
        }
        try children.append(arena, tree, node, &stack);
    }
    return false;
}

/// A set of a function's parameters, by index, of the first 32.
const Carried = std.bit_set.Integer(32);

const hint_literal = "make it comptime-known (`comptime` on the runtime elements) or a container-level const";
const hint_storage = "return the value itself, have the caller pass in the memory, or allocate it";
const hint_storage_comptime = hint_storage ++ "; if it only runs at compile time, say so with `return comptime blk: { ... }`";
const hint_turn = "copy what it points at, or use it only within the turn";
const hint_branch = "copy what it points at, or use it only within the if";
const hint_block = "declare it in the block of what points into it, or copy what it points at";
const hint_allocator = "allocate what leaves with the caller's allocator, and use this one only for what is dropped before returning";

const Rule = struct {
    arena: Allocator,
    tree: *const Ast,
    findings: *std.ArrayList(Finding),

    /// Every binding in the file; `scope` indexes the ones in scope.
    bindings: std.ArrayList(Binding) = .empty,
    scope: std.ArrayList(u32) = .empty,
    /// How long a scope is walked for a name, and the file's names
    /// numbered, once one has grown past that (#423).
    walked: usize,
    numbered: ?Numbered = null,
    /// Identifier node to the binding it names. Absent means a
    /// container-level declaration or a primitive, both comptime-known.
    resolved: std.AutoHashMapUnmanaged(Node.Index, u32) = .empty,
    /// What has been asked of the file's locals so far (`ask`), and of its
    /// calls (`callSource`).
    answers: std.HashMapUnmanaged(Question, Answer, Question.Context, std.hash_map.default_max_load_percentage) = .empty,
    calls: std.AutoHashMapUnmanaged(struct { Node.Index, u8 }, ?Source) = .empty,
    /// Function name to when a call of it is evaluated, the first of
    /// `Evaluated` that a function of that name in the file has.
    comptime_result_fns: std.StringHashMapUnmanaged(Evaluated) = .empty,
    /// The structs and unions the file declares, by where a type is named.
    types: Types,
    /// The file's functions that only ever run at compile time, found at
    /// the first question.
    compile_time: ?std.AutoHashMapUnmanaged(Node.Index, void) = null,
    /// The file's functions looked at so far, to which parameter their
    /// result points into (`viewOf`).
    views: std.AutoHashMapUnmanaged(Node.Index, ?u32) = .empty,
    /// The file's functions looked at so far, to which parameters their
    /// result holds a copy of (`carriedOf`).
    carried: std.AutoHashMapUnmanaged(Node.Index, Carried) = .empty,
    /// The file's methods looked at so far, to which parameters they keep
    /// in their receiver (`keptOf`).
    kept: std.AutoHashMapUnmanaged(Node.Index, Carried) = .empty,
    /// The field of a function's result that holds a parameter, for each
    /// asked about (`carriedField`).
    carried_fields: std.AutoHashMapUnmanaged(struct { Node.Index, usize }, ?[]const u8) = .empty,

    /// The function being checked.
    function_name: []const u8 = "",
    sinks: std.ArrayList(SinkSite) = .empty,
    /// What a `defer` in the function assigns to, as source text: a store
    /// to one of these is undone before the function returns.
    deferred_resets: std.StringHashMapUnmanaged(void) = .empty,
    reported: std.AutoHashMapUnmanaged(struct { Ast.TokenIndex, Sink }, void) = .empty,
    comptime_depth: u32 = 0,
    /// The blocks the walk is in, innermost last, for each local's `depth`
    /// and `block` (#278).
    blocks: std.ArrayList(Node.Index) = .empty,
    /// Whether the function has a comptime parameter, as one only ever run
    /// at compile time always does: its storage hint names that fix too.
    comptime_params: bool = false,

    /// Whether `fn_decl` only ever runs at compile time, so what it returns
    /// is comptime memory: it returns a type only comptime has, has a `var`
    /// only comptime allows (`var count = 0;`), or is used in the file at
    /// least once and only ever as the callee of a call made at compile
    /// time: under `comptime`, in container-level code (`pub const entries
    /// = entriesArray();`), or in a function that only runs then. One the
    /// file never calls, names without calling (`&f`), or exports may be
    /// called at run time from elsewhere.
    fn compileTime(r: *Rule, fn_decl: Node.Index) Allocator.Error!bool {
        if (r.compile_time == null) r.compile_time = try r.comptimeOnly();
        return r.compile_time.?.contains(fn_decl);
    }

    /// The file's functions of one name, and every node that names one.
    const Named = struct {
        fns: std.ArrayList(Node.Index) = .empty,
        uses: std.ArrayList(Node.Index) = .empty,
        /// How many uses are calls in a function not known yet to run only
        /// at compile time (`waitsFor`).
        waiting: usize = 0,
    };

    /// Every function that only ever runs at compile time (`compileTime`).
    /// From those that show it, to those that only they call, each function
    /// and each use looked at once: no call chain is too long (#459), and
    /// functions that only call one another show nothing.
    fn comptimeOnly(r: *Rule) Allocator.Error!std.AutoHashMapUnmanaged(Node.Index, void) {
        const named = try r.indexFunctions();
        var only: std.AutoHashMapUnmanaged(Node.Index, void) = .empty;
        // Found to run only then, and not looked at yet.
        var next: std.ArrayList(Node.Index) = .empty;
        // A function, to the names of those it calls.
        var calls: Calls = .empty;
        for (named.values(), 0..) |*each, n| {
            for (each.fns.items) |fn_decl| {
                if (try r.showsCompileTime(fn_decl)) try next.append(r.arena, fn_decl);
            }
            each.waiting = try r.waitsFor(each.*, n, &calls) orelse continue;
            if (each.waiting == 0) try next.appendSlice(r.arena, each.fns.items);
        }
        while (next.pop()) |fn_decl| {
            if (isExported(r.tree, fn_decl)) continue;
            if ((try only.getOrPut(r.arena, fn_decl)).found_existing) continue;
            const called = calls.get(fn_decl) orelse continue;
            for (called.items) |n| {
                const each = &named.values()[n];
                each.waiting -= 1;
                if (each.waiting == 0) try next.appendSlice(r.arena, each.fns.items);
            }
        }
        return only;
    }

    /// A function, to the functions it calls, by the place of their names.
    const Calls = std.AutoHashMapUnmanaged(Node.Index, std.ArrayList(usize));

    /// How many calls to `each`, the functions of the name at `n`, are made
    /// in a function that may yet show it only runs at compile time, each
    /// added to `calls`. Null when none can make them run only then: they
    /// are never named, or one use may run.
    fn waitsFor(r: *Rule, each: Named, n: usize, calls: *Calls) Allocator.Error!?usize {
        if (each.uses.items.len == 0) return null;
        for (each.uses.items) |use| if (r.calledIn(use) == .run_time) return null;
        const name = types.fnName(r.tree, each.fns.items[0]);
        var waiting: usize = 0;
        for (each.uses.items) |use| {
            const caller = switch (r.calledIn(use)) {
                .run_time => unreachable,
                .compile_time => continue,
                .function => |caller| caller,
            };
            // One in a function of the name runs when that does.
            if (std.mem.eql(u8, types.fnName(r.tree, caller), name)) continue;
            waiting += 1;
            const gop = try calls.getOrPut(r.arena, caller);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(r.arena, n);
        }
        return waiting;
    }

    /// Whether `fn_decl` shows by itself that it only runs at compile time:
    /// by what it returns, or by a `var` only comptime allows.
    fn showsCompileTime(r: *Rule, fn_decl: Node.Index) Allocator.Error!bool {
        const tree = r.tree;
        const proto_node, const body = tree.nodeData(fn_decl).node_and_node;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, proto_node).?;
        if (proto.ast.return_type.unwrap()) |type_expr| if (isComptimeType(r.types, type_expr, 0)) return true;
        return !isExported(tree, fn_decl) and try countsAtComptime(r.arena, tree, body);
    }

    /// The file's functions by name, each with every node that names one,
    /// called or not.
    fn indexFunctions(r: *Rule) Allocator.Error!std.array_hash_map.String(Named) {
        const tree = r.tree;
        var named: std.array_hash_map.String(Named) = .empty;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            if (tree.nodeTag(node) != .fn_decl) continue;
            const name = types.fnName(tree, node);
            if (name.len == 0) continue;
            const gop = try named.getOrPut(r.arena, name);
            if (!gop.found_existing) gop.value_ptr.* = .{};
            try gop.value_ptr.fns.append(r.arena, node);
        }
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            const name = switch (tree.nodeTag(node)) {
                .identifier => tree.tokenSlice(tree.nodeMainToken(node)),
                .field_access => tree.tokenSlice(tree.nodeData(node).node_and_token[1]),
                else => continue,
            };
            const each = named.getPtr(name) orelse continue;
            try each.uses.append(r.arena, node);
        }
        return named;
    }

    /// When the call that `use`, naming a function, is the callee of is
    /// made: at compile time, whenever the function around it runs, or, for
    /// one in a test or a use that is no call, maybe at run time.
    fn calledIn(r: *const Rule, use: Node.Index) union(enum) { run_time, compile_time, function: Node.Index } {
        const tree = r.tree;
        const parents = r.types.parents;
        const call_node = parents[@backingInt(use)].unwrap() orelse return .run_time;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, call_node) orelse return .run_time;
        if (call.ast.fn_expr != use) return .run_time;
        var up = parents[@backingInt(call_node)].unwrap();
        while (up) |node| : (up = parents[@backingInt(node)].unwrap()) {
            switch (tree.nodeTag(node)) {
                .@"comptime" => return .compile_time,
                .fn_decl => return .{ .function = node },
                .test_decl => return .run_time,
                else => {
                    // Container-level code, such as a declaration's value.
                    var container: [2]Node.Index = undefined;
                    if (tree.fullContainerDecl(&container, node) != null) return .compile_time;
                },
            }
        }
        return .compile_time;
    }

    fn function(r: *Rule, fn_decl: Node.Index) Allocator.Error!void {
        const tree = r.tree;
        const proto_node, const body = tree.nodeData(fn_decl).node_and_node;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, proto_node).?;

        r.function_name = if (proto.name_token) |t| tree.tokenSlice(t) else "function";
        r.leave(0);
        r.sinks.clearRetainingCapacity();
        r.deferred_resets.clearRetainingCapacity();
        r.reported.clearRetainingCapacity();
        r.comptime_depth = 0;
        r.blocks.clearRetainingCapacity();
        r.comptime_params = false;

        try r.parameters(proto);
        try r.walk(body);

        for (r.sinks.items) |site| {
            if (site.target) |target| {
                if (r.deferred_resets.contains(tree.getNodeSource(target))) continue;
            }
            var values: std.ArrayList(Node.Index) = .empty;
            try r.leaves(site.value, &values);
            for (values.items) |value| {
                const source = try r.stackSource(value, 0) orelse continue;
                const sink = r.reportedSink(site, source) orelse continue;
                const gop = try r.reported.getOrPut(r.arena, .{ source.token, sink });
                if (gop.found_existing) continue;
                try r.findings.append(r.arena, try r.finding(site, value, source, sink));
            }
        }
    }

    /// Declares the parameters of `proto`, the function being checked.
    fn parameters(r: *Rule, proto: Ast.full.FnProto) Allocator.Error!void {
        const tree = r.tree;
        var params = proto.iterate(tree);
        while (params.next()) |param| {
            const name_token = param.name_token orelse continue;
            const declared_comptime = if (param.comptime_noalias) |t| tree.tokenTag(t) == .keyword_comptime else false;
            const is_comptime = declared_comptime or (if (param.type_expr) |t| isComptimeType(r.types, t, 0) else false);
            r.comptime_params = r.comptime_params or is_comptime;
            const type_expr: ?Node.Index = if (param.type_expr) |t| r.types.aliased(t) else null;
            try r.declare(.{
                .name = tree.tokenSlice(name_token),
                .kind = .parameter,
                .mutable = false,
                .is_comptime = is_comptime,
                .storage = if (type_expr) |t| storageOfType(tree, t) else .unknown,
                .type_expr = .fromOptional(type_expr),
                .init = .none,
            });
        }
    }

    /// The report of `source`, found in `value`, which `site` stores, left
    /// through `sink`.
    fn finding(r: *Rule, site: SinkSite, value: Node.Index, source: Source, sink: Sink) Allocator.Error!Finding {
        const tree = r.tree;
        return .{
            .offset = tree.tokenStart(source.token),
            .hint = try r.hintOf(site, value, source, sink),
            .detail = .{ .escape = .{
                .what = source.what,
                .function = r.function_name,
                .sink = sink,
                .local = if (site.local) |local| r.bindings.items[local].name else "",
                .via = if (site.via) |via| tree.getNodeSource(via) else "",
                .lender = if (source.lent) |lent| lent.lender else "",
                .frees = if (source.lent) |lent| lent.walker else false,
            } },
        };
    }

    /// The hint for `source`, found in `value`, which `site` stores, left
    /// through `sink`.
    fn hintOf(r: *Rule, site: SinkSite, value: Node.Index, source: Source, sink: Sink) Allocator.Error![]const u8 {
        const tree = r.tree;
        const allocator = if (site.allocator) |a| tree.getNodeSource(a) else "gpa";
        if (source.lent != null) return r.arena.print("keep a copy: `const copy = try {s}.dupe(u8, {s});`, freed with what holds it", .{
            allocator, tree.getNodeSource(value),
        });
        const otherwise = switch (sink) {
            .outer_local => hint_turn,
            .block_local => hint_block,
            .turn_container => try r.arena.print("copy what it points at into memory that outlives the loop, such as with `{s}.dupe`, freed with what keeps it", .{allocator}),
            else => source.hint,
        };
        return if (source.capture) |capture| r.captureHint(capture, sink, otherwise) else otherwise;
    }

    /// The sink `source`, a value `site` stores, is reported through, if
    /// it is reported at all.
    fn reportedSink(r: *const Rule, site: SinkSite, source: Source) ?Sink {
        if (source.lent) |lent| return r.lentSink(site, lent);
        switch (site.sink) {
            .container => return r.containerSink(site, source),
            .@"return" => return .@"return",
            // Only a capture of a loop or an `if` is gone before the local
            // is, and only when it is declared after the local, in scope at
            // the store, or in the value stored.
            .outer_local => {
                if (source.capture) |capture| {
                    if (capture < site.since) return null;
                    return if (r.bindings.items[capture].copy == .@"if") .branch_local else .outer_local;
                }
                if (source.made) |made| return r.temporarySink(site.local.?, made);
                // A local of a block inside the one that declares the
                // local stored to, which is read after that block (#278).
                const local = source.local orelse return null;
                if (r.bindings.items[local].depth <= r.bindings.items[site.local.?].depth) return null;
                return if (r.namedAfter(site.local.?, r.bindings.items[local].block)) .block_local else null;
            },
            .branch_local, .block_local, .turn_container, .outward_container => unreachable,
            // A named local stored outward is often deliberate: a context
            // pointer for the length of a call, a thread's `current`, `argv`
            // just before `execve`. A temporary stored outward never is, nor
            // a capture of a loop or an `if`, gone with its turn or branch.
            // Returned, all are wrong.
            else => return if (!source.temporary and source.capture == null) null else site.sink,
        }
    }

    /// The sink an entry's name lent for one turn is reported through:
    /// kept by a list or a map that outlives the turn, one not declared in
    /// the loop's body.
    fn lentSink(r: *const Rule, site: SinkSite, lent: Lent) ?Sink {
        if (site.sink != .container) return null;
        const holder = site.holder orelse return .container;
        const binding = r.bindings.items[holder];
        return if (binding.kind == .local and holder > lent.entry) null else .container;
    }

    /// Whether binding `index`, a local, is named after the statement
    /// that holds `block` ends, within the block that declares it: the
    /// value stored in it is read once what it points into is gone. After
    /// the statement, not the block, so as not to count another branch of
    /// the `if` or `switch` the block is one of. Zig allows no shadowing,
    /// so its name there is it.
    fn namedAfter(r: *const Rule, index: u32, block: Node.OptionalIndex) bool {
        const tree = r.tree;
        const binding = r.bindings.items[index];
        const outer = binding.block.unwrap() orelse return true;
        const statement = r.statementIn(block.unwrap() orelse return true, outer) orelse return true;
        for (tree.lastToken(statement) + 1..tree.lastToken(outer)) |at| {
            const token: Ast.TokenIndex = @intCast(at);
            if (tree.tokenTag(token) != .identifier or tree.tokenTag(token - 1) == .period) continue;
            if (std.mem.eql(u8, tree.tokenSlice(token), binding.name)) return true;
        }
        return false;
    }

    /// The statement of `outer`, a block, that holds `node`, when `node` is
    /// inside `outer` and not `outer` itself.
    fn statementIn(r: *const Rule, node: Node.Index, outer: Node.Index) ?Node.Index {
        var statement = node;
        while (r.types.parents[@backingInt(statement)].unwrap()) |parent| : (statement = parent) {
            if (parent == outer) return statement;
        }
        return null;
    }

    /// The innermost block or body of a loop that `node` is in: what a
    /// temporary made there lives as long as (#410). A loop's body is gone
    /// at the end of each turn, written in braces or not. A temporary in
    /// the value of a labeled `break` is what that block gives
    /// (`break :blk &.{ a, b };`), so not one of the blocks or turns the
    /// break leaves.
    fn scopeOf(r: *const Rule, node: Node.Index) Node.Index {
        const tree = r.tree;
        var child = node;
        var leaving: ?[]const u8 = null;
        while (r.types.parents[@backingInt(child)].unwrap()) |parent| : (child = parent) {
            const tag = tree.nodeTag(parent);
            if (leaving) |label| {
                if (isBlock(tag) and std.mem.eql(u8, blockLabel(tree, parent) orelse "", label)) leaving = null;
                continue;
            }
            if (tag == .@"break") leaving = breakLabel(tree, parent);
            if (isBlock(tag)) return parent;
            if (loopBody(tree, parent) == child) return child;
        }
        return child;
    }

    /// The sink of a temporary made at `made`, stored to local `index`: its
    /// block, or its turn of a loop whose body has no braces, when that is
    /// inside the block that declares the local, and the local is named
    /// after the statement that holds it (#410), as for a block's own local
    /// (#278).
    fn temporarySink(r: *const Rule, index: u32, made: Node.Index) ?Sink {
        const scope = r.scopeOf(made);
        _ = r.statementIn(scope, r.bindings.items[index].block.unwrap() orelse return null) orelse return null;
        if (!r.namedAfter(index, scope.toOptional())) return null;
        return if (isBlock(r.tree.nodeTag(scope))) .block_local else .outer_local;
    }

    /// The sink of stack memory `source`, which `site`'s call keeps in a
    /// list or a map of std's: past its turn of the loop (`turnSink`), or
    /// out of the function, when the list or the map is reached through a
    /// parameter and `source` is a temporary or points into an `if`'s
    /// capture, as a store through a parameter reports (#411). A named
    /// local kept so is usually pushed for the length of a call, and popped
    /// by a `defer`.
    fn containerSink(r: *const Rule, site: SinkSite, source: Source) ?Sink {
        if (!site.std_container) return null;
        if (r.turnSink(site, source)) |sink| return sink;
        if (!source.temporary and source.capture == null) return null;
        const holder = site.holder orelse return null;
        return if (r.bindings.items[holder].kind == .parameter) .outward_container else null;
    }

    /// The sink of stack memory `source`, which `site`'s call keeps in a
    /// list or a map: past its turn of the loop, when it is made in a turn
    /// that the list or the map outlives (#410). A local one is declared
    /// outside the loop and named after the statement that holds it, as for
    /// a block's own local (#278); any other outlives the function.
    fn turnSink(r: *const Rule, site: SinkSite, source: Source) ?Sink {
        const made = r.madeIn(source) orelse return null;
        const local: ?u32 = if (site.holder) |h| (if (r.bindings.items[h].kind == .local) h else null) else null;
        const outer = if (local) |l| r.bindings.items[l].block.unwrap() else null;
        if (!r.turnWithin(made, outer)) return null;
        const holder = local orelse return .turn_container;
        return if (r.namedAfter(holder, made.toOptional())) .turn_container else null;
    }

    /// Where the stack memory `source` points into is gone: at the end of
    /// a temporary's block or turn, a local's block, or a capture's branch
    /// or turn.
    fn madeIn(r: *const Rule, source: Source) ?Node.Index {
        if (source.made) |made| return r.scopeOf(made);
        if (source.local) |local| return r.bindings.items[local].block.unwrap();
        const capture = source.capture orelse return null;
        const input = r.bindings.items[capture].init.unwrap() orelse return null;
        const captor = r.types.parents[@backingInt(input)].unwrap() orelse return null;
        if (loopBody(r.tree, captor)) |body| return body;
        return (r.tree.fullIf(captor) orelse return null).ast.then_expr;
    }

    /// Whether the body of a loop is `scope` or around it, inside `outer`,
    /// a block around `scope`, or, when `outer` is null, inside the
    /// function: memory gone with `scope` is gone with that loop's turn.
    fn turnWithin(r: *const Rule, scope: Node.Index, outer: ?Node.Index) bool {
        const tree = r.tree;
        var node = scope;
        var turn = false;
        while (r.types.parents[@backingInt(node)].unwrap()) |parent| : (node = parent) {
            turn = turn or loopBody(tree, parent) == node;
            const end = if (outer) |o| parent == o else tree.nodeTag(parent) == .fn_decl;
            if (end) return turn;
        }
        return false;
    }

    // Pass one: scopes, bindings and sinks.

    fn walk(r: *Rule, node: Node.Index) Allocator.Error!void {
        const tree = r.tree;
        switch (tree.nodeTag(node)) {
            // Nested functions are checked on their own, and a type's
            // declarations are container-level.
            .fn_decl,
            .fn_proto_simple,
            .fn_proto_multi,
            .fn_proto_one,
            .fn_proto,
            .container_decl,
            .container_decl_trailing,
            .container_decl_two,
            .container_decl_two_trailing,
            .container_decl_arg,
            .container_decl_arg_trailing,
            .tagged_union,
            .tagged_union_trailing,
            .tagged_union_two,
            .tagged_union_two_trailing,
            .tagged_union_enum_tag,
            .tagged_union_enum_tag_trailing,
            => {},

            .identifier => if (r.bound(tree.tokenSlice(tree.nodeMainToken(node)))) |index| try r.resolved.put(r.arena, node, index),

            .local_var_decl, .simple_var_decl, .aligned_var_decl => try r.localDecl(node),

            .block, .block_semicolon, .block_two, .block_two_semicolon => {
                const outer = r.scope.items.len;
                try r.blocks.append(r.arena, node);
                defer _ = r.blocks.pop();
                try r.walkChildren(node);
                r.leave(outer);
            },

            .if_simple, .@"if" => try r.walkIf(tree.fullIf(node).?),

            .while_simple, .while_cont, .@"while" => {
                const full = tree.fullWhile(node).?;
                try r.walk(full.ast.cond_expr);
                const outer = r.scope.items.len;
                if (full.payload_token) |t| try r.declareCaptures(t, .all(full.inline_token != null), &.{full.ast.cond_expr}, .@"while");
                if (full.ast.cont_expr.unwrap()) |cont| try r.walk(cont);
                try r.walk(full.ast.then_expr);
                r.leave(outer);
                try r.walkElse(full.ast.else_expr, full.error_token, false);
            },

            .for_simple, .@"for" => {
                const full = tree.fullFor(node).?;
                for (full.ast.inputs) |input| try r.walk(input);
                const outer = r.scope.items.len;
                try r.declareCaptures(full.payload_token, .all(full.inline_token != null), full.ast.inputs, .@"for");
                try r.walk(full.ast.then_expr);
                r.leave(outer);
                if (full.ast.else_expr.unwrap()) |else_expr| try r.walk(else_expr);
            },

            .switch_case_one, .switch_case_inline_one, .switch_case, .switch_case_inline => {
                const full = tree.fullSwitchCase(node).?;
                for (full.ast.values) |value| try r.walk(value);
                const outer = r.scope.items.len;
                if (full.payload_token) |t| try r.declareCaptures(t, r.prongKnown(node, full), &.{}, .other);
                try r.walk(full.ast.target_expr);
                r.leave(outer);
            },

            .@"catch" => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                try r.walk(lhs);
                const outer = r.scope.items.len;
                const catch_token = tree.nodeMainToken(node);
                if (tree.tokenTag(catch_token + 1) == .pipe) try r.declareCaptures(catch_token + 2, .all(r.isComptime(lhs)), &.{}, .other);
                try r.walk(rhs);
                r.leave(outer);
            },

            .@"comptime" => {
                r.comptime_depth += 1;
                defer r.comptime_depth -= 1;
                try r.walkChildren(node);
            },

            .@"defer" => {
                try r.deferredResets(tree.nodeData(node).node);
                try r.walkChildren(node);
            },

            .@"return" => {
                try r.walkChildren(node);
                if (r.comptime_depth > 0) return;
                if (tree.nodeData(node).opt_node.unwrap()) |value| {
                    try r.sinks.append(r.arena, .{ .value = value, .sink = .@"return", .target = null });
                }
            },

            .assign, .assign_destructure => {
                const from: u32 = @intCast(r.bindings.items.len);
                try r.walkChildren(node);
                if (r.comptime_depth == 0) try r.assignments(node, from);
            },

            .call_one, .call_one_comma, .call, .call_comma => {
                try r.walkChildren(node);
                try r.keepingCall(node);
                try r.keptCall(node);
            },

            else => try r.walkChildren(node),
        }
    }

    /// An `if`. What it captures is known when what it is captured from is
    /// (#478).
    fn walkIf(r: *Rule, full: Ast.full.If) Allocator.Error!void {
        try r.walk(full.ast.cond_expr);
        const outer = r.scope.items.len;
        const known = (full.payload_token != null or full.error_token != null) and r.isComptime(full.ast.cond_expr);
        if (full.payload_token) |t| try r.declareCaptures(t, .all(known), &.{full.ast.cond_expr}, .@"if");
        try r.walk(full.ast.then_expr);
        r.leave(outer);
        try r.walkElse(full.ast.else_expr, full.error_token, known);
    }

    /// Which captures of a `switch` prong are comptime-known: all, when
    /// what is switched on is. Of an `inline` prong the tag is, whatever is
    /// switched on, and so is what it captures of an enum or a number; the
    /// payload of a union is not (#479), when the file shows it is one.
    fn prongKnown(r: *Rule, case_node: Node.Index, case: Ast.full.SwitchCase) Known {
        const tree = r.tree;
        const switch_node = r.types.parents[@backingInt(case_node)].unwrap() orelse return .all(false);
        const on = tree.fullSwitch(switch_node).?.ast.condition;
        if (r.isComptime(on)) return .all(true);
        if (case.inline_token == null) return .all(false);
        const type_expr = if (tree.nodeTag(on) == .deref)
            pointee(tree, r.typeOf(tree.nodeData(on).node, 0) orelse return .all(true))
        else
            r.typeOf(on, 0);
        const container = r.types.containerOf(type_expr orelse return .all(true), 0) orelse return .all(true);
        return .{ .first = tree.tokenTag(tree.nodeMainToken(container)) != .keyword_union, .rest = true };
    }

    /// The `else` of an `if` or a `while`, with its error capture, which is
    /// comptime-known when `known`.
    fn walkElse(r: *Rule, else_expr: Node.OptionalIndex, error_token: ?Ast.TokenIndex, known: bool) Allocator.Error!void {
        const expr = else_expr.unwrap() orelse return;
        const outer = r.scope.items.len;
        if (error_token) |t| try r.declareCaptures(t, .all(known), &.{}, .other);
        try r.walk(expr);
        r.leave(outer);
    }

    /// Declares the local `node` declares, after walking its initializer,
    /// which cannot name it. A capture made in the initializer is gone
    /// before the local is, so a value pointing into one is a sink:
    /// `const text = if (said) |g| g.buf[0..g.len] else "";`.
    fn localDecl(r: *Rule, node: Node.Index) Allocator.Error!void {
        const tree = r.tree;
        const from: u32 = @intCast(r.bindings.items.len);
        try r.walkChildren(node);
        const decl = tree.fullVarDecl(node).?;
        if (decl.ast.init_node.unwrap()) |init| if (r.comptime_depth == 0 and r.copiedSince(from)) {
            try r.sinks.append(r.arena, .{
                .value = init,
                .sink = .outer_local,
                .target = null,
                .local = @intCast(r.bindings.items.len),
                .since = from,
            });
        };
        const type_expr, const storage = r.localType(decl);
        const mutable = tree.tokenTag(decl.ast.mut_token) == .keyword_var;
        try r.declare(.{
            .name = tree.tokenSlice(decl.ast.mut_token + 1),
            .kind = .local,
            .mutable = mutable,
            .is_comptime = decl.comptime_token != null or (if (decl.ast.type_node.unwrap()) |t| isComptimeType(r.types, t, 0) else false),
            // Decided here, once: what it names was declared before it, so
            // no chain of constants is followed (#459).
            .known = if (mutable) false else if (decl.ast.init_node.unwrap()) |init| r.isComptime(init) else false,
            .storage = storage,
            .type_expr = type_expr,
            .init = decl.ast.init_node,
        });
        if (decl.ast.init_node.unwrap()) |init| try r.give(@intCast(r.bindings.items.len - 1), init, node, .whole);
    }

    /// Records that statement or call `node` gives local `index`, or a
    /// part of it, `value`. They are met in the order they are written, so
    /// a local's are sorted by where they end.
    fn give(r: *Rule, index: u32, value: Node.Index, node: Node.Index, of: enum { whole, part }) Allocator.Error!void {
        const tree = r.tree;
        const block = r.types.parents[@backingInt(node)].unwrap();
        const always = of == .whole and block != null and isBlock(tree.nodeTag(block.?));
        try r.bindings.items[index].given.append(r.arena, .{
            .value = value,
            .part = of == .part,
            .at = tree.lastToken(node),
            .replaces_to = if (always) tree.lastToken(block.?) else 0,
        });
    }

    /// The type a local is declared with and how it holds its value: as
    /// written, or as its initializer writes it (`const o = Option{};`),
    /// or, with neither, the type of the name or field it copies
    /// (`var o = base;` with `base: Option`), a copy of its own (#337), or
    /// the type the call that makes it is declared to return (#430).
    fn localType(r: *Rule, decl: Ast.full.VarDecl) struct { Node.OptionalIndex, Storage } {
        const tree = r.tree;
        if (decl.ast.type_node.unwrap()) |written| {
            const type_expr = r.types.aliased(written);
            return .{ type_expr.toOptional(), storageOfType(tree, type_expr) };
        }
        const type_expr = typeOfLocal(tree, decl.ast.type_node, decl.ast.init_node);
        const storage = storageOfLocal(tree, decl.ast.type_node, decl.ast.init_node);
        if (type_expr != .none) return .{ type_expr, storage };
        const init = decl.ast.init_node.unwrap() orelse return .{ type_expr, storage };
        const copied = r.types.aliased(r.typeOf(init, 0) orelse r.returnedType(init) orelse return .{ type_expr, storage });
        return .{ copied.toOptional(), storageOfType(tree, copied) };
    }

    /// The type of what the call `init` gives a local, when it calls a
    /// function of the file's own (#430): `Client` for
    /// `var c = try run.connect();` with `run: *Server` and
    /// `fn connect(_: *Server) !Client`. Most locals are declared so, with
    /// no type written. Under a `try` or a `catch` for a function that can
    /// fail, and plainly for one that cannot: any other way, the local
    /// holds an error union. Not through a parameter that is `anytype`,
    /// whose methods no file shows.
    fn returnedType(r: *Rule, init: Node.Index) ?Node.Index {
        const tree = r.tree;
        const call_node, const unwrapped = switch (tree.nodeTag(init)) {
            .@"try" => .{ tree.nodeData(init).node, true },
            .@"catch" => .{ tree.nodeData(init).node_and_node[0], true },
            else => .{ init, false },
        };
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, call_node) orelse return null;
        const fn_decl = (r.types.callee(call.ast.fn_expr) orelse return null)[0];
        if (types.canFail(tree, fn_decl) != unwrapped) return null;
        return types.returned(tree, fn_decl);
    }

    /// Records the target of every assignment in a deferred expression,
    /// `defer x = prev;` or a `defer { ... }` block.
    fn deferredResets(r: *Rule, node: Node.Index) Allocator.Error!void {
        const tree = r.tree;
        var stores = syntax.stores(tree, node);
        while (stores.next()) |store| try r.deferred_resets.put(r.arena, tree.getNodeSource(store.place), {});
        var nodes: std.ArrayList(Node.Index) = .empty;
        try children.append(r.arena, tree, node, &nodes);
        for (nodes.items) |child| try r.deferredResets(child);
    }

    fn walkChildren(r: *Rule, node: Node.Index) Allocator.Error!void {
        var nodes: std.ArrayList(Node.Index) = .empty;
        try children.append(r.arena, r.tree, node, &nodes);
        for (nodes.items) |child| try r.walk(child);
    }

    fn declare(r: *Rule, binding: Binding) Allocator.Error!void {
        var b = binding;
        b.is_comptime = b.is_comptime or r.comptime_depth > 0;
        b.depth = @intCast(r.blocks.items.len);
        b.block = if (r.blocks.items.len > 0) r.blocks.items[r.blocks.items.len - 1].toOptional() else .none;
        const index: u32 = @intCast(r.bindings.items.len);
        try r.scope.append(r.arena, index);
        try r.bindings.append(r.arena, b);
        if (r.numbered) |numbered| return numbered.enter(r.bindings.items, index);
        if (r.scope.items.len <= r.walked) return;
        // The scope has outgrown a walk: number the names, and enter what
        // is in scope, in the order it was declared.
        const numbered: Numbered = try .init(r.arena, r.tree);
        for (r.scope.items) |in_scope| numbered.enter(r.bindings.items, in_scope);
        r.numbered = numbered;
    }

    /// The binding `name` names: the last declared of that name that is
    /// in scope.
    fn bound(r: *const Rule, name: []const u8) ?u32 {
        if (r.numbered) |numbered| return numbered.inScope(name);
        var i = r.scope.items.len;
        while (i > 0) {
            i -= 1;
            const index = r.scope.items[i];
            if (std.mem.eql(u8, r.bindings.items[index].name, name)) return index;
        }
        return null;
    }

    /// Ends the scopes entered since `outer` bindings were in scope: the
    /// last declared goes first, so that a name gets back the binding it
    /// had before.
    fn leave(r: *Rule, outer: usize) void {
        if (r.numbered) |numbered| {
            var i = r.scope.items.len;
            while (i > outer) {
                i -= 1;
                numbered.exit(r.bindings.items[r.scope.items[i]]);
            }
        }
        r.scope.shrinkRetainingCapacity(outer);
    }

    /// Declares `|a, *b|` starting at the token after the opening `|`.
    /// `inputs` are what the captures are taken from, in order: a `for`
    /// loop's inputs, or the condition of an `if` or `while`. A capture
    /// held by value in a loop is a copy made for each turn, and one of an
    /// `if` a copy made for its branch (#270). In a `for` loop it has the
    /// type of an element of its input, and in an `if` or `while` the
    /// payload of its condition's, when the file shows it.
    fn declareCaptures(r: *Rule, first: Ast.TokenIndex, known: Known, inputs: []const Node.Index, by: Captor) Allocator.Error!void {
        const tree = r.tree;
        var token = first;
        var i: usize = 0;
        while (true) : (i += 1) {
            const by_pointer = tree.tokenTag(token) == .asterisk;
            if (by_pointer) token += 1;
            if (tree.tokenTag(token) != .identifier) return;
            const name = tree.tokenSlice(token);
            const input: ?Node.Index = if (i < inputs.len) inputs[i] else null;
            const element: ?Node.Index = if (by_pointer) null else if (input) |n| r.capturedType(by, n) else null;
            if (!std.mem.eql(u8, name, "_")) try r.declare(.{
                .name = name,
                .kind = .capture,
                .mutable = false,
                .is_comptime = known.at(i),
                .storage = if (by_pointer) .pointer else if (element) |t| storageOfType(tree, t) else .unknown,
                .type_expr = .fromOptional(element),
                .init = .fromOptional(input),
                .copy = if (by_pointer) .other else by,
            });
            token += 1;
            if (tree.tokenTag(token) != .comma) return;
            token += 1;
        }
    }

    /// The type of a capture held by value of `input`, when the file
    /// shows it: an element of a `for` loop's input, or the payload of an
    /// `if` or `while` condition's.
    fn capturedType(r: *Rule, by: Captor, input: Node.Index) ?Node.Index {
        const type_expr = switch (by) {
            .@"for" => r.elementType(input),
            .@"if", .@"while" => r.payloadType(input),
            .other => null,
        };
        return r.types.aliased(type_expr orelse return null);
    }

    /// `assignment`, of each store `node` makes: `s, n = pair();` makes
    /// two. Where a destructuring does not show the value of each, that is
    /// what it takes apart.
    fn assignments(r: *Rule, node: Node.Index, from: u32) Allocator.Error!void {
        var stores = syntax.stores(r.tree, node);
        while (stores.next()) |store| {
            try r.assignment(node, store.place, store.value orelse r.tree.assignDestructure(node).ast.value_expr, from);
        }
    }

    /// Records `lhs = rhs` as a sink when `lhs` is memory outside the
    /// function or a local that outlives a capture in scope or made in
    /// `rhs`, and as a store to a local for following aliases. `from` is
    /// the first binding the assignment declares.
    fn assignment(r: *Rule, node: Node.Index, lhs: Node.Index, rhs: Node.Index, from: u32) Allocator.Error!void {
        const tree = r.tree;
        var root, const through_field = rootOf(tree, lhs);
        if (tree.nodeTag(root) != .identifier) return;
        const whole = root == lhs;
        // A pointer capture points into what its loop or `if` walks, so a
        // store through it is a store into that.
        var hops: u8 = 0;
        while (r.resolved.get(root)) |index| : (hops += 1) {
            const binding = r.bindings.items[index];
            if (binding.kind != .capture or binding.storage != .pointer or hops == 4) break;
            root = rootOf(tree, binding.init.unwrap() orelse return)[0];
            if (tree.nodeTag(root) != .identifier) return;
        }

        const index = r.resolved.get(root) orelse {
            // `_ = x` discards; any other name not in scope is a
            // container-level variable.
            if (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(root)), "_")) return;
            return r.sinks.append(r.arena, .{ .value = rhs, .sink = .global, .target = lhs });
        };
        switch (r.bindings.items[index].kind) {
            // Parameters are immutable, so a store through one goes through
            // a pointer the caller passed in.
            .parameter => if (!whole) try r.sinks.append(r.arena, .{
                .value = rhs,
                .sink = if (through_field) .field else .out_param,
                .target = lhs,
            }),
            .local => {
                if (whole) try r.give(index, rhs, node, .whole) else if (r.partOfLocal(lhs)) try r.give(index, rhs, node, .part);
                try r.fieldStore(index, root, lhs);
                if (r.capturedSince(index, from, node)) try r.sinks.append(r.arena, .{
                    .value = rhs,
                    .sink = .outer_local,
                    .target = lhs,
                    .local = index,
                    .since = index + 1,
                });
            },
            .capture => {},
        }
    }

    /// Records each argument of a call that keeps what it is given, a
    /// list's `append` or a map's `put` (`std_keeping_methods`), as kept by
    /// what it is called on (#386). Not a method of the file's own, nor
    /// one of a `std.BufMap` or `std.BufSet`, which keeps a copy.
    fn keepingCall(r: *Rule, node: Node.Index) Allocator.Error!void {
        if (r.comptime_depth > 0) return;
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        const callee = call.ast.fn_expr;
        if (tree.nodeTag(callee) != .field_access) return;
        const receiver, const name = tree.nodeData(callee).node_and_token;
        const given = std_keeping_methods.get(tree.tokenSlice(name)) orelse return;
        if (r.types.callee(callee) != null or r.keepsCopies(receiver)) return;
        const root = rootOf(tree, receiver)[0];
        const holder: ?u32 = if (tree.nodeTag(root) == .identifier) r.resolved.get(root) else null;
        const written = r.writtenType(receiver) orelse "";
        const arguments = call.ast.params;
        for (arguments) |argument| try r.sinks.append(r.arena, .{
            .value = argument,
            .sink = .container,
            .target = null,
            .via = callee,
            .holder = holder,
            .allocator = if (arguments.len == given) arguments[0] else null,
            .std_container = isStdContainer(written),
        });
    }

    /// Records each argument that a method of the file's own keeps in its
    /// receiver (`keptOf`) as stored into the local it is called on (#431),
    /// when the receiver is the local's own memory: the local, or a field
    /// of it held by value. `try res.headers.put("X-Count", s);`, with a
    /// `put` that appends its `value` to `h.list`, puts `s` in `res` as
    /// `res.body = s;` does, and `return res;` takes it out of the
    /// function. A local that is a pointer has no struct for its type
    /// here, so what it points at, which is not the function's, is left
    /// alone, as a store through it is.
    fn keptCall(r: *Rule, node: Node.Index) Allocator.Error!void {
        if (r.comptime_depth > 0) return;
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        const callee = call.ast.fn_expr;
        if (tree.nodeTag(callee) != .field_access) return;
        const receiver, const name = tree.nodeData(callee).node_and_token;
        const p = r.place(receiver, 0) orelse return;
        const container = r.types.containerOf(p.type_expr.unwrap() orelse return, 0) orelse return;
        const fn_decl = r.types.member(container, .function, tree.tokenSlice(name)) orelse return;
        const kept = try r.keptOf(fn_decl);
        for (call.ast.params, 1..) |argument, param| {
            if (param >= Carried.bit_length or !kept.isSet(param)) continue;
            if (r.bindings.items[p.binding].kind == .local) try r.give(p.binding, argument, node, .part);
        }
    }

    /// Which parameters of `fn_decl`, a method of the file's own, it keeps
    /// in its receiver, so that what points into the argument stays in
    /// what the method was called on (#431). The receiver is its first
    /// parameter (`h: *Headers`). A parameter is kept when it is stored to
    /// a field or an element reached from the receiver (`h.value =
    /// value;`), or given to a keeping method of a std list or map reached
    /// from it (`try h.list.append(h.arena, .{ name, value });`): by its
    /// name or as a slice of it, as in `carriedOf`. Not one copied first
    /// (`try h.arena.dupe(u8, value)`), nor what the method's own calls
    /// keep.
    fn keptOf(r: *Rule, fn_decl: Node.Index) Allocator.Error!Carried {
        if (r.kept.get(fn_decl)) |known| return known;
        const tree = r.tree;
        const proto_node, const body = tree.nodeData(fn_decl).node_and_node;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, proto_node).?;
        var kept: Carried = .empty;
        var given: std.ArrayList(Node.Index) = .empty;
        var params = proto.iterate(tree);
        if (params.next()) |first| if (first.name_token) |name| {
            const self = tree.tokenSlice(name);
            var whole: std.ArrayList(Node.Index) = .empty;
            try storedIn(r.arena, tree, body, &.{self}, &whole, &given);
            try r.givenToKeep(body, self, &given);
        };
        var values: std.ArrayList(Node.Index) = .empty;
        for (given.items) |value| try r.leaves(value, &values);
        for (values.items) |value| {
            if (slicedParam(tree, proto, value)) |param| {
                if (param < Carried.bit_length) kept.set(param);
                continue;
            }
            if (tree.nodeTag(value) != .identifier) continue;
            if (paramIndex(tree, proto, tree.tokenSlice(tree.nodeMainToken(value)))) |param| kept.set(param);
        }
        try r.kept.put(r.arena, fn_decl, kept);
        return kept;
    }

    /// Appends each argument that `body`, a method's, gives to a keeping
    /// method (`std_keeping_methods`) of a std list or map reached from
    /// its receiver `self`: `.{ name, value }` of `try
    /// h.list.append(h.arena, .{ name, value });`. Not in the functions
    /// and types declared in it, and not a `std.BufMap` or `std.BufSet`,
    /// which keeps a copy.
    fn givenToKeep(r: *Rule, body: Node.Index, self: []const u8, out: *std.ArrayList(Node.Index)) Allocator.Error!void {
        const tree = r.tree;
        var stack: std.ArrayList(Node.Index) = .empty;
        try children.append(r.arena, tree, body, &stack);
        while (stack.pop()) |node| {
            var buffer: [2]Node.Index = undefined;
            if (tree.nodeTag(node) == .fn_decl or tree.fullContainerDecl(&buffer, node) != null) continue;
            try children.append(r.arena, tree, node, &stack);
            var call_buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&call_buffer, node) orelse continue;
            const callee = call.ast.fn_expr;
            if (tree.nodeTag(callee) != .field_access) continue;
            const holder, const name = tree.nodeData(callee).node_and_token;
            if (!std_keeping_methods.has(tree.tokenSlice(name))) continue;
            const root, const through_field = rootOf(tree, holder);
            if (!through_field or tree.nodeTag(root) != .identifier or !std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(root)), self)) continue;
            const written = tree.getNodeSource(r.types.typeOf(holder, 0) orelse continue);
            if (!isStdContainer(written)) continue;
            try out.appendSlice(r.arena, call.ast.params);
        }
    }

    /// Whether `receiver` is a std container that copies what it is given
    /// (`types.copies`), as its type, or the initializer of the local it
    /// names, writes it.
    fn keepsCopies(r: *Rule, receiver: Node.Index) bool {
        return types.copies(r.writtenType(receiver) orelse return false);
    }

    /// The type of `receiver` as the file writes it: its own
    /// (`typeOf`), the initializer of the local it names
    /// (`std.StringHashMap(u32).init(gpa)`), or for a capture, the type of
    /// its input (`[]std.ArrayList(T)` of `for (lists) |*list|`).
    fn writtenType(r: *Rule, receiver: Node.Index) ?[]const u8 {
        const tree = r.tree;
        if (r.typeOf(receiver, 0)) |t| return tree.getNodeSource(t);
        if (tree.nodeTag(receiver) != .identifier) return null;
        const binding = r.bindings.items[r.resolved.get(receiver) orelse return null];
        const init = binding.init.unwrap() orelse return null;
        if (binding.kind == .capture) if (r.typeOf(init, 0)) |t| return tree.getNodeSource(t);
        return tree.getNodeSource(init);
    }

    /// Records a store to `target` as one to a field of local `index`,
    /// named by `root`, when it is: `out.headers = v`.
    fn fieldStore(r: *Rule, index: u32, root: Node.Index, target: Node.Index) Allocator.Error!void {
        const tree = r.tree;
        if (tree.nodeTag(target) != .field_access) return;
        const holder, const field = tree.nodeData(target).node_and_token;
        if (holder != root) return;
        try r.bindings.items[index].fields.append(r.arena, .{ .field = tree.tokenSlice(field), .at = field });
    }

    /// Whether `target`, what a store writes to, is in a local's own
    /// memory: a field of one held by value (`s.w` of `var s: Sink`),
    /// through as many fields held by value as the file's types show, or
    /// an element of a local array. Not what a local points at.
    fn partOfLocal(r: *Rule, target: Node.Index) bool {
        const tree = r.tree;
        const holder, const storage: Storage = switch (tree.nodeTag(target)) {
            .field_access => .{ tree.nodeData(target).node_and_token[0], .value },
            .array_access => .{ tree.nodeData(target).node_and_node[0], .array },
            else => return false,
        };
        const p = r.place(holder, 0) orelse return false;
        return p.storage == storage;
    }

    /// Whether something gone before binding `index` is in scope, or was
    /// declared at binding `from` or after: a capture held by value in a
    /// loop or an `if`, declared after `index`, or a local of a block inside
    /// the one that declares `index` (#278). Or whether `store` is in a
    /// block or a turn of a loop inside that one, where a temporary is gone
    /// before `index` is (#410). A store to `index` from there outlives it.
    fn capturedSince(r: *const Rule, index: u32, from: u32, store: Node.Index) bool {
        if (r.copiedSince(from)) return true;
        if (r.scopeOf(store).toOptional() != r.bindings.items[index].block) return true;
        const depth = r.bindings.items[index].depth;
        // Scope holds binding indices in the order they were declared.
        var i = r.scope.items.len;
        while (i > 0) {
            i -= 1;
            const later = r.bindings.items[r.scope.items[i]];
            if (r.scope.items[i] <= index) return false;
            if (later.copy != .other or (later.kind == .local and later.depth > depth)) return true;
        }
        return false;
    }

    /// Whether a capture held by value in a loop or an `if`, or a local,
    /// was declared at binding `from` or after: within an expression
    /// walked since, and out of scope again at its end.
    fn copiedSince(r: *const Rule, from: u32) bool {
        for (r.bindings.items[from..]) |binding| {
            if (binding.copy != .other or binding.kind == .local) return true;
        }
        return false;
    }

    /// What an `if` or `while` on `condition` captures, when the file
    /// shows it: the payload of the optional or error union a binding or a
    /// field is declared with, or that a function of the file's own
    /// returns, called in the condition or in the initializer of a local
    /// declared with no type (`const said = lastSaid(flag);`).
    fn payloadType(r: *Rule, condition: Node.Index) ?Node.Index {
        const tree = r.tree;
        if (r.typeOf(condition, 0)) |t| return payload(tree, t);
        var value = condition;
        if (tree.nodeTag(value) == .identifier) {
            const binding = r.bindings.items[r.resolved.get(value) orelse return null];
            if (binding.kind != .local) return null;
            value = binding.init.unwrap() orelse return null;
        }
        // Through a `try` or a `catch`, what the call returns has lost
        // its error set.
        const call_node, const unwrapped = switch (tree.nodeTag(value)) {
            .@"try" => .{ tree.nodeData(value).node, true },
            .@"catch" => .{ tree.nodeData(value).node_and_node[0], true },
            else => .{ value, false },
        };
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, call_node) orelse return null;
        if (tree.nodeTag(call.ast.fn_expr) == .identifier and r.resolved.contains(call.ast.fn_expr)) return null;
        const fn_decl = (r.types.callee(call.ast.fn_expr) orelse return null)[0];
        const returned = types.returned(tree, fn_decl) orelse return null;
        // An `if` on an error union captures what it holds: `T` of `!T`.
        if (!unwrapped and types.canFail(tree, fn_decl)) return returned;
        return payload(tree, returned);
    }

    /// The type of an element of a `for` loop's input, when the file shows
    /// it: `xs`, `&xs` or `xs[a..b]`, with `xs` an array, a slice or a
    /// pointer to an array, a binding or a field of a struct the file
    /// declares (`self.items`).
    fn elementType(r: *Rule, input: Node.Index) ?Node.Index {
        const tree = r.tree;
        return switch (tree.nodeTag(input)) {
            .grouped_expression => r.elementType(tree.nodeData(input).node_and_token[0]),
            .address_of => r.elementType(tree.nodeData(input).node),
            .slice_open, .slice, .slice_sentinel => r.elementType(tree.fullSlice(input).?.ast.sliced),
            else => elementOf(tree, r.typeOf(input, 0) orelse return null),
        };
    }

    /// The type of `node` as the file writes it: a binding's, or a field's
    /// reached from one through structs the file declares, held by value
    /// or through a pointer (`self.items`).
    fn typeOf(r: *Rule, node: Node.Index, depth: u8) ?Node.Index {
        const tree = r.tree;
        if (depth > 8) return null;
        switch (tree.nodeTag(node)) {
            .grouped_expression => return r.typeOf(tree.nodeData(node).node_and_token[0], depth + 1),
            .identifier => return r.bindings.items[r.resolved.get(node) orelse return null].type_expr.unwrap(),
            .field_access => {
                const lhs, const field = tree.nodeData(node).node_and_token;
                const outer = r.typeOf(lhs, depth + 1) orelse return null;
                const container = r.types.containerOf(pointee(tree, outer) orelse outer, 0) orelse return null;
                return r.types.aliased(r.types.fieldTypeOf(container, tree.tokenSlice(field)) orelse return null);
            },
            else => return null,
        }
    }

    /// A place in a binding's own memory.
    const Place = struct {
        binding: u32,
        /// The binding's name where the place starts, for a report.
        root: Node.Index,
        /// A field of the binding, not the binding itself.
        field: bool,
        storage: Storage,
        type_expr: Node.OptionalIndex,
    };

    /// `node` as a place in a binding's own memory, reached without going
    /// through a pointer: the binding, or a field of one held by value, as
    /// deep as the file's types show it (`t.name` with `t: Topic` and
    /// `name: Name` declared in `Topic`).
    fn place(r: *Rule, node: Node.Index, depth: u8) ?Place {
        const tree = r.tree;
        if (depth > 8) return null;
        switch (tree.nodeTag(node)) {
            .grouped_expression => return r.place(tree.nodeData(node).node_and_token[0], depth + 1),
            .identifier => {
                const index = r.resolved.get(node) orelse return null;
                const binding = r.bindings.items[index];
                return .{ .binding = index, .root = node, .field = false, .storage = binding.storage, .type_expr = binding.type_expr };
            },
            .field_access => {
                const lhs, const field = tree.nodeData(node).node_and_token;
                const outer = r.place(lhs, depth + 1) orelse return null;
                if (outer.storage != .value) return null;
                const container = r.types.containerOf(outer.type_expr.unwrap() orelse return null, 0) orelse return null;
                const field_type = r.types.aliased(r.types.fieldTypeOf(container, tree.tokenSlice(field)) orelse return null);
                return .{
                    .binding = outer.binding,
                    .root = outer.root,
                    .field = true,
                    .storage = storageOfType(tree, field_type),
                    .type_expr = field_type.toOptional(),
                };
            },
            else => return null,
        }
    }

    // Pass two: where a sink's value comes from.

    /// Appends the expressions `node` can evaluate to.
    fn leaves(r: *Rule, node: Node.Index, out: *std.ArrayList(Node.Index)) Allocator.Error!void {
        return r.leavesOf(node, .opened, out);
    }

    /// `leaves`, with a struct or array initializer appended whole when
    /// `inits` is `.kept`, rather than the values it holds.
    fn leavesOf(r: *Rule, node: Node.Index, inits: enum { opened, kept }, out: *std.ArrayList(Node.Index)) Allocator.Error!void {
        const tree = r.tree;
        switch (tree.nodeTag(node)) {
            .grouped_expression => try r.leavesOf(tree.nodeData(node).node_and_token[0], inits, out),
            .@"try" => try r.leavesOf(tree.nodeData(node).node, inits, out),
            .@"orelse", .@"catch" => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                try r.leavesOf(lhs, inits, out);
                try r.leavesOf(rhs, inits, out);
            },
            .if_simple, .@"if" => {
                const full = tree.fullIf(node).?;
                try r.leavesOf(full.ast.then_expr, inits, out);
                if (full.ast.else_expr.unwrap()) |else_expr| try r.leavesOf(else_expr, inits, out);
            },
            .@"switch", .switch_comma => for (tree.fullSwitch(node).?.ast.cases) |case| {
                try r.leavesOf(tree.fullSwitchCase(case).?.ast.target_expr, inits, out);
            },
            .block, .block_semicolon, .block_two, .block_two_semicolon => {
                const label = blockLabel(tree, node) orelse return;
                var breaks: std.ArrayList(Node.Index) = .empty;
                try r.breaksTo(node, label, &breaks);
                for (breaks.items) |value| try r.leavesOf(value, inits, out);
            },
            // A struct or array returned or stored by value carries its
            // fields out with it.
            .array_init_one,
            .array_init_one_comma,
            .array_init_dot_two,
            .array_init_dot_two_comma,
            .array_init_dot,
            .array_init_dot_comma,
            .array_init,
            .array_init_comma,
            .struct_init_one,
            .struct_init_one_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .struct_init,
            .struct_init_comma,
            => {
                if (inits == .kept) return out.append(r.arena, node);
                var buffer: [2]Node.Index = undefined;
                for (initValues(tree, &buffer, node)) |value| try r.leavesOf(value, inits, out);
            },
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                if (pointerPreservingOperand(tree, node)) |operand| try r.leavesOf(operand, inits, out) else try out.append(r.arena, node);
            },
            .@"comptime" => {},
            else => try out.append(r.arena, node),
        }
    }

    /// Appends the operand of each `break :label value` inside `node`.
    fn breaksTo(r: *Rule, node: Node.Index, label: []const u8, out: *std.ArrayList(Node.Index)) Allocator.Error!void {
        const tree = r.tree;
        var nodes: std.ArrayList(Node.Index) = .empty;
        try children.append(r.arena, tree, node, &nodes);
        for (nodes.items) |child| switch (tree.nodeTag(child)) {
            .fn_decl, .container_decl, .container_decl_trailing, .container_decl_two, .container_decl_two_trailing => {},
            .@"break" => {
                const label_token, const value = tree.nodeData(child).opt_token_and_opt_node;
                const target = label_token.unwrap() orelse continue;
                if (!std.mem.eql(u8, tree.tokenSlice(target), label)) continue;
                if (value.unwrap()) |v| try out.append(r.arena, v);
            },
            else => try r.breaksTo(child, label, out),
        };
    }

    const Source = struct {
        token: Ast.TokenIndex,
        what: []const u8,
        hint: []const u8,
        /// A temporary, `&.{...}` or `&f()`, which nothing else can name.
        /// Otherwise a named local, parameter or capture.
        temporary: bool,
        /// The initializer or call a temporary is made of: it lives as long
        /// as the block or the turn of a loop it is made in (#410).
        made: ?Node.Index = null,
        /// The capture held by value in a loop or an `if` that it points
        /// into: a copy gone with its turn or branch.
        capture: ?u32 = null,
        /// The local whose own memory it points into: gone at the end of
        /// its block, before a local of an outer block (#278).
        local: ?u32 = null,
        /// The field of the value that holds the pointer, when a call's
        /// result holds it in one (`carriedField`): `headers` of
        /// `parse(bytes, &buf)`, whose result holds `headers_buf[0..n]`
        /// there. A local holding the value then drops it when that field
        /// is stored to after (`out.headers = kept[0..n];`).
        field: ?[]const u8 = null,
        /// The walker or iterator that lends it for one turn of a loop,
        /// when it is an entry's name `next()` hands out (#386).
        lent: ?Lent = null,
    };

    const Lent = struct {
        /// The capture of the entry.
        entry: u32,
        /// The walker or iterator, as written.
        lender: []const u8,
        /// A walker, which frees the name on `deinit()` as well.
        walker: bool,
    };

    /// Whether `node` evaluates to the address of, or a slice of, stack
    /// memory: what it is and where it is made. `depth` bounds alias chains.
    fn stackSource(r: *Rule, node: Node.Index, depth: u8) Allocator.Error!?Source {
        const tree = r.tree;
        if (depth > 4) return null;
        return switch (tree.nodeTag(node)) {
            .grouped_expression => r.stackSource(tree.nodeData(node).node_and_token[0], depth),
            .address_of => r.addressSource(tree.nodeData(node).node, tree.nodeMainToken(node)),
            .slice_open, .slice, .slice_sentinel => r.sliceSource(tree.fullSlice(node).?.ast.sliced, depth),
            // `slice.ptr` points where the slice does; another field of a
            // local made with an initializer holds what it was given.
            .field_access => {
                const lhs, const field = tree.nodeData(node).node_and_token;
                const name = tree.tokenSlice(field);
                if (std.mem.eql(u8, name, "ptr")) return r.stackSource(lhs, depth);
                if (r.lentSource(node, lhs, name)) |source| return source;
                return r.heldSource(lhs, .{ .field = name }, depth);
            },
            // An element of a local array made with an initializer.
            .array_access => {
                const lhs, const index = tree.nodeData(node).node_and_node;
                const at: ?usize = if (tree.nodeTag(index) == .number_literal)
                    std.fmt.parseInt(usize, tree.tokenSlice(tree.nodeMainToken(index)), 0) catch null
                else
                    null;
                return r.heldSource(lhs, .{ .element = at }, depth);
            },
            // A local holding one: `const x = &.{f()}; return x;`,
            // `const s = try std.fmt.bufPrint(&buf, ...); return s;`, or,
            // in a field or element stored to after its declaration,
            // `s.w = .fixed(&s.buf); return s;`.
            .identifier => r.localSource(node, depth),
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                const operand = pointerPreservingOperand(tree, node) orelse return null;
                return r.stackSource(operand, depth);
            },
            .call_one, .call_one_comma, .call, .call_comma => r.callSource(node, depth),
            // What a call is given, or what is sliced, may be one of
            // several: `trim(u8, bufPrint(&buf, ...) catch "", " ")` (#553).
            .@"try",
            .@"catch",
            .@"orelse",
            .if_simple,
            .@"if",
            .@"switch",
            .switch_comma,
            .block_two,
            .block_two_semicolon,
            .block,
            .block_semicolon,
            => r.leafSource(node, depth),
            else => null,
        };
    }

    /// What the local `name` names holds that points into stack memory:
    /// what its initializer or a store gives it, or an allocator over the
    /// function's own memory.
    fn localSource(r: *Rule, name: Node.Index, depth: u8) Allocator.Error!?Source {
        const index = r.localIndex(name) orelse return null;
        const span = r.reaching(index, name);
        if (try r.ask(.{ .of = .points, .binding = index, .depth = depth, .from = span.from }, span.to)) |source| return source;
        // An allocator made over the function's own memory, itself
        // leaving: `var fba: FixedBufferAllocator = .init(&buf);`.
        return r.allocatorHeld(index, span, depth + 1);
    }

    /// Some of what a local is given, in order: those from `from` and
    /// before `to`.
    const Span = struct { from: u32, to: u32 };

    /// What local `index` may hold at `use`, which names it: what the last
    /// statement gave it that every way to `use` passes, one of a block
    /// around `use` that gives it whole, and what it is given on the way
    /// from there (#477). In a loop that starts after that statement the
    /// way passes all of the loop, and in a `defer` all of the function.
    fn reaching(r: *const Rule, index: u32, use: Node.Index) Span {
        const tree = r.tree;
        const given = r.bindings.items[index].given.items;
        if (given.len == 0) return .{ .from = 0, .to = 0 };
        const at = tree.nodeMainToken(use);
        var to = givenBefore(given, at);
        var from = to;
        while (from > 0) {
            from -= 1;
            if (given[from].replaces_to >= at) break;
        }
        var up = r.types.parents[@backingInt(use)].unwrap();
        while (up) |node| : (up = r.types.parents[@backingInt(node)].unwrap()) {
            const again = isLoop(tree, node);
            const last = !again and switch (tree.nodeTag(node)) {
                .@"defer", .@"errdefer" => true,
                else => false,
            };
            if (!again and !last) continue;
            if (tree.nodeMainToken(node) < given[from].at) break;
            to = if (last) given.len else givenBefore(given, tree.lastToken(node) + 1);
        }
        return .{ .from = @intCast(from), .to = @intCast(to) };
    }

    /// What is asked of a local's values, from the one numbered `from` on.
    const Question = struct {
        of: enum {
            /// What the local holds points into stack memory.
            points,
            /// What it holds is an `Allocator` over stack memory.
            allocator,
            /// It is the state of an allocator over stack memory.
            allocates,
            /// It is a reader or a writer over stack memory.
            buffer,
            /// What an element given in an initializer holds.
            element,
            /// What a field given in an initializer holds.
            field,
        },
        binding: u32,
        depth: u8,
        from: u32,
        /// Which element, when the syntax gives it.
        element: ?usize = null,
        field: []const u8 = "",

        const Context = struct {
            pub fn hash(_: Context, q: Question) u64 {
                var hasher: std.hash.Wyhash = .init(0);
                std.hash.autoHash(&hasher, .{ q.of, q.binding, q.depth, q.from, q.element });
                hasher.update(q.field);
                return hasher.final();
            }

            pub fn eql(_: Context, a: Question, b: Question) bool {
                return a.of == b.of and a.binding == b.binding and a.depth == b.depth and a.from == b.from and
                    std.meta.eql(a.element, b.element) and std.mem.eql(u8, a.field, b.field);
            }
        };
    };

    /// How many of a local's values have been looked at for a question,
    /// and what the last of them holds, if it holds anything.
    const Answer = struct { next: u32, source: ?Source = null };

    /// The first source `question` finds in what its local is given before
    /// value `to`. Each value is looked at once for a question, however
    /// often it is asked and wherever it ends: a value made from the local
    /// itself (`rest = rest[1..];`) was followed again from each other one,
    /// five deep (#457).
    fn ask(r: *Rule, question: Question, to: u32) Allocator.Error!?Source {
        const given = r.bindings.items[question.binding].given.items;
        var answer: Answer = r.answers.get(question) orelse .{ .next = question.from };
        while (answer.source == null and answer.next < to) : (answer.next += 1) {
            answer.source = try r.givenSource(question, given[answer.next]);
        }
        try r.answers.put(r.arena, question, answer);
        // One found in a value past the last that counts here is not it.
        return if (answer.next <= to) answer.source else null;
    }

    /// The answer to `question` in one thing its local is given.
    fn givenSource(r: *Rule, question: Question, given: Given) Allocator.Error!?Source {
        const depth = question.depth;
        if (question.of == .points) {
            var source = try r.leafSource(given.value, depth + 1) orelse return null;
            if (!given.part) return if (try r.overwritten(question.binding, source, given.value)) null else source;
            // Stored into a field, the value is then a part of the
            // local's, not the whole.
            source.field = null;
            return source;
        }
        if (given.part) return null;
        switch (question.of) {
            .points => unreachable,
            .element, .field => return r.memberSource(question, given.value),
            .allocator, .allocates, .buffer => {},
        }
        var values: std.ArrayList(Node.Index) = .empty;
        try r.leaves(given.value, &values);
        for (values.items) |value| {
            const source = switch (question.of) {
                .points, .element, .field => unreachable,
                .allocator => try r.allocatorSource(value, depth + 1),
                .allocates => try r.allocatesFrom(question.binding, value, depth),
                .buffer => try r.bufferSource(value, depth),
            };
            if (source) |found| return found;
        }
        return null;
    }

    /// Whether `source`, found in `value`, the initializer of local `index`
    /// or a store of the whole of it, is in a field of it stored to after:
    /// `out.headers = kept[0..n];` after `var out = h;`, with `h` holding
    /// the pointer in `headers` (#257). Not when `value` wraps what holds
    /// it in an initializer, which puts it in a field of its own.
    fn overwritten(r: *Rule, index: u32, source: Source, value: Node.Index) Allocator.Error!bool {
        const field = source.field orelse return false;
        const tree = r.tree;
        var wholes: std.ArrayList(Node.Index) = .empty;
        try r.leavesOf(value, .kept, &wholes);
        for (wholes.items) |whole| if (isInit(tree.nodeTag(whole))) return false;
        for (r.bindings.items[index].fields.items) |store| {
            if (store.at <= tree.lastToken(value)) continue;
            if (std.mem.eql(u8, store.field, field)) return true;
        }
        return false;
    }

    /// A call's result, when it points into stack memory: a `std` call
    /// that returns a view of an argument, holds the buffer it is given or
    /// allocates from an allocator over the function's own memory, or one
    /// of the file's own (`ownViewSource`).
    fn callSource(r: *Rule, node: Node.Index, depth: u8) Allocator.Error!?Source {
        // Kept, as an argument that is a call may be looked at twice for
        // each call around it: for what it points into, and what it holds.
        if (r.calls.get(.{ node, depth })) |known| return known;
        const source = try r.calledSource(node, depth);
        try r.calls.put(r.arena, .{ node, depth }, source);
        return source;
    }

    fn calledSource(r: *Rule, node: Node.Index, depth: u8) Allocator.Error!?Source {
        if (r.viewedArgument(node)) |argument| return r.stackSource(argument, depth);
        if (r.bufferArgument(node)) |argument| return r.stackSource(argument, depth);
        if (try r.allocatedSource(node, depth)) |source| return source;
        if (try r.bufferedSource(node, depth)) |source| return source;
        return r.ownViewSource(node, depth);
    }

    /// `w.buffered()` of a `std.Io.Writer` or `std.Io.Reader` made over a
    /// buffer, which returns a slice of that buffer (#257): where the
    /// buffer comes from. A reader or a writer the file makes itself is
    /// none of these (`bufferArgument`), so its own `buffered` is not
    /// taken.
    fn bufferedSource(r: *Rule, node: Node.Index, depth: u8) Allocator.Error!?Source {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        const callee = call.ast.fn_expr;
        if (tree.nodeTag(callee) != .field_access or call.ast.params.len != 0) return null;
        const receiver, const field = tree.nodeData(callee).node_and_token;
        if (!std.mem.eql(u8, tree.tokenSlice(field), "buffered")) return null;
        return r.bufferHeld(receiver, depth);
    }

    /// The buffer `holder`, a reader or a writer, was made over: a local
    /// made with one of `std_buffer_fns` (`var w: std.Io.Writer =
    /// .fixed(&buf);`), the `interface` of one (`fw.interface` of
    /// `var fw = file.writer(io, &buf);`), or a local that points at either
    /// (`const w = &fw.interface;`).
    fn bufferHeld(r: *Rule, holder: Node.Index, depth: u8) Allocator.Error!?Source {
        const tree = r.tree;
        if (depth > 4) return null;
        var h = holder;
        while (tree.nodeTag(h) == .grouped_expression) h = tree.nodeData(h).node_and_token[0];
        if (tree.nodeTag(h) == .field_access) {
            const lhs, const field = tree.nodeData(h).node_and_token;
            if (!std.mem.eql(u8, tree.tokenSlice(field), "interface")) return null;
            h = lhs;
        }
        const index = r.localIndex(h) orelse return null;
        const span = r.reaching(index, h);
        return r.ask(.{ .of = .buffer, .binding = index, .depth = depth, .from = span.from }, span.to);
    }

    /// The buffer of the reader or the writer `value`, given to a local,
    /// makes or points at.
    fn bufferSource(r: *Rule, value: Node.Index, depth: u8) Allocator.Error!?Source {
        return switch (r.tree.nodeTag(value)) {
            .call_one, .call_one_comma, .call, .call_comma => r.stackSource(r.bufferArgument(value) orelse return null, depth + 1),
            .address_of => r.bufferHeld(r.tree.nodeData(value).node, depth + 1),
            else => null,
        };
    }

    /// `node`, `holder.field`, when it is an entry's name lent for one
    /// turn of a `while` loop over a directory walker or iterator (#386):
    /// `entry.path` or `entry.basename` of `while (try walker.next(io))
    /// |entry|` over a walker, `entry.name` over an iterator. The next call
    /// to `next()` writes over it, and a walker's `deinit()` frees it.
    fn lentSource(r: *Rule, node: Node.Index, holder: Node.Index, field: []const u8) ?Source {
        const tree = r.tree;
        if (tree.nodeTag(holder) != .identifier) return null;
        const index = r.resolved.get(holder) orelse return null;
        const binding = r.bindings.items[index];
        if (binding.copy != .@"while") return null;
        const lender, const walker = r.lenderOf(binding.init.unwrap() orelse return null) orelse return null;
        const names: []const []const u8 = if (walker) &.{ "path", "basename" } else &.{"name"};
        for (names) |name| {
            if (std.mem.eql(u8, name, field)) break;
        } else return null;
        return .{
            .token = tree.firstToken(node),
            .what = tree.getNodeSource(node),
            .hint = "",
            .temporary = false,
            .lent = .{ .entry = index, .lender = tree.getNodeSource(lender), .walker = walker },
        };
    }

    /// The walker or iterator a `while` loop's condition calls `next()` on
    /// (`try walker.next(io)`, `it.next(io) catch null`), and whether it is
    /// a walker: a binding declared a `Walker` or `SelectiveWalker`, or a
    /// `Dir.Iterator`, or a local made by `walk(gpa)` or
    /// `walkSelectively(gpa)`, or by `iterate()` or
    /// `iterateAssumeFirstIteration()`, called on a directory or through
    /// `Dir`. Not a type or a function of the file's own.
    fn lenderOf(r: *Rule, condition: Node.Index) ?struct { Node.Index, bool } {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, unwrappedCall(tree, condition)) orelse return null;
        const callee = call.ast.fn_expr;
        if (call.ast.params.len > 1 or tree.nodeTag(callee) != .field_access) return null;
        const receiver, const name = tree.nodeData(callee).node_and_token;
        if (!std.mem.eql(u8, tree.tokenSlice(name), "next") or tree.nodeTag(receiver) != .identifier) return null;
        const binding = r.bindings.items[r.resolved.get(receiver) orelse return null];
        if (binding.type_expr.unwrap()) |type_expr| {
            const walked = pointee(tree, type_expr) orelse type_expr;
            if (r.types.containerOf(walked, 0) != null) return null;
            return .{ receiver, lenderType(tree, walked) orelse return null };
        }
        if (binding.kind != .local) return null;
        return .{ receiver, r.lenderMade(binding.init.unwrap() orelse return null) orelse return null };
    }

    /// Whether `init`, a local's initializer, makes a walker (true) or an
    /// iterator (false) of `std.Io.Dir`, or neither (null).
    fn lenderMade(r: *Rule, init: Node.Index) ?bool {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, unwrappedCall(tree, init)) orelse return null;
        const callee = call.ast.fn_expr;
        // A `walk` or an `iterate` of the file's own gives its local a
        // type (`returnedType`), and `lenderOf` does not come here.
        if (tree.nodeTag(callee) != .field_access) return null;
        const receiver, const name_token = tree.nodeData(callee).node_and_token;
        const name = tree.tokenSlice(name_token);
        // `Dir.walk(dir, gpa)` passes the directory the method form is
        // called on.
        const through_dir = std.mem.eql(u8, syntax.lastName(tree, receiver) orelse "", "Dir");
        if (through_dir and call.ast.params.len == 0) return null;
        const given = call.ast.params.len - @intFromBool(through_dir);
        if (std.mem.eql(u8, name, "walk") or std.mem.eql(u8, name, "walkSelectively")) return if (given == 1) true else null;
        if (std.mem.eql(u8, name, "iterate") or std.mem.eql(u8, name, "iterateAssumeFirstIteration")) return if (given == 0) false else null;
        return null;
    }

    /// What is read out of a local made with an initializer, an element
    /// (`whole[i]` of `const whole = [_][]const T{ &.{}, &.{.{ .end = n }} };`)
    /// or a field (`s.all` of `const s = .{ .all = &[_]T{...} };`): what
    /// that element or field was given, there or in a store of the whole
    /// local. An index the syntax does not give picks any element.
    fn heldSource(r: *Rule, holder: Node.Index, read: union(enum) { element: ?usize, field: []const u8 }, depth: u8) Allocator.Error!?Source {
        const h = ints.unparen(r.tree, holder);
        const index = r.localIndex(h) orelse return null;
        const span = r.reaching(index, h);
        return r.ask(switch (read) {
            .element => |at| .{ .of = .element, .element = at, .binding = index, .depth = depth, .from = span.from },
            .field => |name| .{ .of = .field, .field = name, .binding = index, .depth = depth, .from = span.from },
        }, span.to);
    }

    /// What the element or the field `question` names is given in
    /// `value`, when that is an initializer.
    fn memberSource(r: *Rule, question: Question, value: Node.Index) Allocator.Error!?Source {
        const tree = r.tree;
        const init = ints.unparen(tree, value);
        const depth = question.depth + 1;
        var buffer: [2]Node.Index = undefined;
        if (question.of == .element) {
            const elements = (tree.fullArrayInit(&buffer, init) orelse return null).ast.elements;
            if (question.element) |i| return if (i < elements.len) r.leafSource(elements[i], depth) else null;
            for (elements) |element| if (try r.leafSource(element, depth)) |source| return source;
            return null;
        }
        for ((tree.fullStructInit(&buffer, init) orelse return null).ast.fields) |field| {
            // A field's value follows its `.name =`.
            if (!std.mem.eql(u8, tree.tokenSlice(tree.firstToken(field) - 2), question.field)) continue;
            if (try r.leafSource(field, depth)) |source| return source;
        }
        return null;
    }

    /// A call to one of the file's own functions whose result points into
    /// what a pointer parameter points at (`viewOf`): where that pointer
    /// comes from. A method called on a binding is given the binding's
    /// address when it takes a pointer, so `id.slice()` points into `id`
    /// when `id` is held by value, and wherever `id` points when it is a
    /// pointer. Else, or when that finds nothing, what points into an
    /// argument the result holds a copy of (`carriedSource`).
    fn ownViewSource(r: *Rule, node: Node.Index, depth: u8) Allocator.Error!?Source {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        const callee = call.ast.fn_expr;
        const arguments = call.ast.params;
        switch (tree.nodeTag(callee)) {
            .identifier => {
                if (r.resolved.contains(callee)) return null;
                const fn_decl = r.types.declaredFn(callee, tree.tokenSlice(tree.nodeMainToken(callee))) orelse return null;
                if (try r.viewOf(fn_decl)) |view| if (view < arguments.len) {
                    if (try r.viewedSource(fn_decl, view, arguments[view], depth)) |source| return source;
                };
                return r.carriedSource(fn_decl, arguments, 0, depth);
            },
            .field_access => {
                const receiver, const name_token = tree.nodeData(callee).node_and_token;
                const name = tree.tokenSlice(name_token);
                // A method: the receiver, a binding or a field of one held
                // by value (`t.name.slice()`), is its first argument.
                const p = r.place(receiver, 0) orelse {
                    // `Id.slice(&id)`, through the type's namespace.
                    const container = r.types.containerOf(receiver, 0) orelse return null;
                    const fn_decl = r.types.member(container, .function, name) orelse return null;
                    if (try r.viewOf(fn_decl)) |view| if (view < arguments.len) {
                        if (try r.viewedSource(fn_decl, view, arguments[view], depth)) |source| return source;
                    };
                    return r.carriedSource(fn_decl, arguments, 0, depth);
                };
                const type_expr = p.type_expr.unwrap() orelse return null;
                const value_type = switch (p.storage) {
                    .value => type_expr,
                    .pointer => pointee(tree, type_expr) orelse return null,
                    .array, .unknown => return null,
                };
                const container = r.types.containerOf(value_type, 0) orelse return null;
                const fn_decl = r.types.member(container, .function, name) orelse return null;
                const viewed: ?Source = if (try r.viewOf(fn_decl)) |view| viewed: {
                    if (view > 0) break :viewed if (view - 1 < arguments.len) try r.viewedSource(fn_decl, view, arguments[view - 1], depth) else null;
                    // A pointer field points where nothing here shows.
                    if (p.storage == .pointer) break :viewed if (p.field) null else try r.stackSource(receiver, depth);
                    if (r.isComptimeBinding(p.binding)) break :viewed null;
                    break :viewed try r.storageSource(tree.nodeMainToken(p.root), if (p.field) "address of a field of" else "address of", p.binding);
                } else null;
                if (viewed) |source| return source;
                if (try r.carriedSource(fn_decl, arguments, 1, depth)) |source| return source;
                return r.receiverSource(fn_decl, p, receiver, depth);
            },
            else => return null,
        }
    }

    /// What points into `argument`, which a call to `fn_decl` passes for
    /// parameter `param`, the one its result points into (`viewOf`), with
    /// the field of the result that holds it (`carriedField`).
    fn viewedSource(r: *Rule, fn_decl: Node.Index, param: u32, argument: Node.Index, depth: u8) Allocator.Error!?Source {
        var source = try r.stackSource(argument, depth) orelse return null;
        source.field = try r.carriedField(fn_decl, param);
        return source;
    }

    /// A method of the file's own called on `receiver`, the place `p`, when
    /// its result holds a copy of its receiver (`carriedOf`, #100), as
    /// `buffer.reader()` with `fn reader(self: *const Buffer) Reader {
    /// return .{ .buffer = self }; }`. Taken by pointer, the receiver is the
    /// address of a binding held by value, or where a pointer binding
    /// points; taken by value, what its value holds leaves.
    fn receiverSource(r: *Rule, fn_decl: Node.Index, p: Place, receiver: Node.Index, depth: u8) Allocator.Error!?Source {
        if (!(try r.carriedOf(fn_decl)).isSet(0)) return null;
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
        var params = proto.iterate(tree);
        const self_type = (params.next() orelse return null).type_expr orelse return null;
        if (pointee(tree, self_type) == null) return if (p.storage == .value) r.leafSource(receiver, depth + 1) else null;
        // A pointer field points where nothing here shows.
        if (p.storage == .pointer) return if (p.field) null else r.stackSource(receiver, depth);
        if (r.isComptimeBinding(p.binding)) return null;
        return try r.storageSource(tree.nodeMainToken(p.root), if (p.field) "address of a field of" else "address of", p.binding);
    }

    /// What points into an argument of a call to `fn_decl`, one of the
    /// file's own, when its result holds a copy of that parameter
    /// (`carriedOf`): `&errs` of `ctx.render(.{ .errors = &errs })`.
    /// `skip` is 1 for a method called on a receiver, its first parameter,
    /// which `receiverSource` looks at.
    fn carriedSource(r: *Rule, fn_decl: Node.Index, arguments: []const Node.Index, skip: usize, depth: u8) Allocator.Error!?Source {
        const carried = try r.carriedOf(fn_decl);
        for (arguments, skip..) |argument, param| {
            if (param >= Carried.bit_length or !carried.isSet(param)) continue;
            var source = try r.leafSource(argument, depth + 1) orelse continue;
            source.field = try r.carriedField(fn_decl, param);
            return source;
        }
        return null;
    }

    /// The field of `fn_decl`'s result that holds parameter `param`, a
    /// field of an initializer it returns (`.headers = headers_buf[0..n]`)
    /// or a store to a field of a local it returns
    /// (`head.headers = headers_buf[0..n]; return head;`), with the value
    /// the parameter or a slice of it. Null when no field, or more than
    /// one, shows.
    fn carriedField(r: *Rule, fn_decl: Node.Index, param: usize) Allocator.Error!?[]const u8 {
        if (r.carried_fields.get(.{ fn_decl, param })) |known| return known;
        const field = try r.fieldHolding(fn_decl, param);
        try r.carried_fields.put(r.arena, .{ fn_decl, param }, field);
        return field;
    }

    fn fieldHolding(r: *Rule, fn_decl: Node.Index, param: usize) Allocator.Error!?[]const u8 {
        const tree = r.tree;
        const proto_node, const body = tree.nodeData(fn_decl).node_and_node;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, proto_node).?;
        var returned: std.ArrayList(Node.Index) = .empty;
        try returnValues(r.arena, tree, body, &returned);
        var wholes: std.ArrayList(Node.Index) = .empty;
        for (returned.items) |value| try r.leavesOf(value, .kept, &wholes);
        var fields: std.ArrayList(FieldValue) = .empty;
        var locals: std.ArrayList([]const u8) = .empty;
        for (wholes.items) |whole| {
            if (isInit(tree.nodeTag(whole))) {
                try initFields(r.arena, tree, whole, &fields);
            } else if (tree.nodeTag(whole) == .identifier) try locals.append(r.arena, tree.tokenSlice(tree.nodeMainToken(whole)));
        }
        if (locals.items.len > 0) try fieldsStored(r.arena, tree, body, locals.items, &fields);
        var found: ?[]const u8 = null;
        for (fields.items) |f| {
            if (!try r.holdsParam(proto, f.value, param)) continue;
            if (found) |name| if (!std.mem.eql(u8, name, f.name)) return null;
            found = f.name;
        }
        return found;
    }

    /// Whether `value` is parameter `param` of `proto`, or a slice of it,
    /// as `leaves` finds what it can be.
    fn holdsParam(r: *Rule, proto: Ast.full.FnProto, value: Node.Index, param: usize) Allocator.Error!bool {
        const tree = r.tree;
        var values: std.ArrayList(Node.Index) = .empty;
        try r.leaves(value, &values);
        for (values.items) |v| {
            if (slicedParam(tree, proto, v)) |p| if (p == param) return true;
            if (tree.nodeTag(v) != .identifier) continue;
            if (paramIndex(tree, proto, tree.tokenSlice(tree.nodeMainToken(v)))) |p| if (p == param) return true;
        }
        return false;
    }

    /// Which parameters of `fn_decl`, one of the file's own, its result
    /// holds a copy of, so that what points into the argument leaves with
    /// it (#96): one held in a field or element of what it returns
    /// (`return .{ .config = config };`), or of a local it returns or holds
    /// so, at the local's declaration or stored later, or stored into a
    /// field of the local or through it (`const p = try
    /// arena.create(Params); p.* = params; return .{ .state = p };`). Only
    /// the parameter as a name, or a slice of one that points where the
    /// argument does (`.{ .bytes = bytes[1..] }`, #257), is followed, not a
    /// field read out of it, nor the function's own calls. One returned whole, maybe through a cast,
    /// is not taken: the result is then the argument, which may be a
    /// function's address (`castPtr(T, &target)` for a `target` that is a
    /// function, in std's C translation helpers).
    fn carriedOf(r: *Rule, fn_decl: Node.Index) Allocator.Error!Carried {
        if (r.carried.get(fn_decl)) |known| return known;
        const tree = r.tree;
        const proto_node, const body = tree.nodeData(fn_decl).node_and_node;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, proto_node).?;
        var returned: std.ArrayList(Node.Index) = .empty;
        try returnValues(r.arena, tree, body, &returned);
        var carried: Carried = .empty;
        var locals: std.ArrayList([]const u8) = .empty;
        for (returned.items) |value| try r.heldIn(proto, value, &carried, &locals);
        if (locals.items.len > 0) {
            var whole: std.ArrayList(Node.Index) = .empty;
            var into: std.ArrayList(Node.Index) = .empty;
            try storedIn(r.arena, tree, body, locals.items, &whole, &into);
            for (whole.items) |value| try r.heldIn(proto, value, &carried, null);
            var values: std.ArrayList(Node.Index) = .empty;
            for (into.items) |value| try r.leaves(value, &values);
            for (values.items) |value| {
                if (slicedParam(tree, proto, value)) |param| {
                    if (param < Carried.bit_length) carried.set(param);
                    continue;
                }
                if (tree.nodeTag(value) != .identifier) continue;
                if (paramIndex(tree, proto, tree.tokenSlice(tree.nodeMainToken(value)))) |param| carried.set(param);
            }
        }
        try r.carried.put(r.arena, fn_decl, carried);
        return carried;
    }

    /// For `carriedOf`, what `value`, a function's result or a local's,
    /// holds: the parameters of `proto` in a field or element of it, into
    /// `carried`, and the locals it is, or holds so, into `locals`, when
    /// it is given.
    fn heldIn(r: *Rule, proto: Ast.full.FnProto, value: Node.Index, carried: *Carried, locals: ?*std.ArrayList([]const u8)) Allocator.Error!void {
        const tree = r.tree;
        var wholes: std.ArrayList(Node.Index) = .empty;
        try r.leavesOf(value, .kept, &wholes);
        for (wholes.items) |whole| {
            if (isInit(tree.nodeTag(whole))) {
                var parts: std.ArrayList(Node.Index) = .empty;
                try r.leaves(whole, &parts);
                for (parts.items) |part| try r.heldPart(proto, part, carried, locals);
            } else if (tree.nodeTag(whole) == .identifier) {
                const name = tree.tokenSlice(tree.nodeMainToken(whole));
                if (paramIndex(tree, proto, name) != null) continue;
                if (locals) |list| try list.append(r.arena, name);
            }
        }
    }

    /// For `heldIn`, what `part`, a field or element of an initializer,
    /// holds: a parameter of `proto` by name, or a slice of one that points
    /// where the argument does (`.{ .bytes = bytes[1..] }`, #257), into
    /// `carried`; or a local, into `locals`, when it is given.
    fn heldPart(r: *Rule, proto: Ast.full.FnProto, part: Node.Index, carried: *Carried, locals: ?*std.ArrayList([]const u8)) Allocator.Error!void {
        const tree = r.tree;
        if (slicedParam(tree, proto, part)) |param| {
            if (param < Carried.bit_length) carried.set(param);
            return;
        }
        if (tree.nodeTag(part) != .identifier) return;
        const name = tree.tokenSlice(tree.nodeMainToken(part));
        if (paramIndex(tree, proto, name)) |param| {
            carried.set(param);
        } else if (locals) |list| try list.append(r.arena, name);
    }

    /// Which parameter of `fn_decl`, one of the file's own, its result
    /// points into, if any: one that points at one value (`p: *const T`)
    /// and is returned sliced or with a field's address taken, as
    /// `return p.bytes[0..p.len];` with `bytes` an array of the file's `T`,
    /// `return &p.field;`, or `return p[0..n];` with `p: *const [N]u8`; or
    /// a slice or a many-item pointer, returned sliced or whole
    /// (`return bytes[1..];` with `bytes: []const u8`, #257). Only what it
    /// returns directly is looked at, through `if`, `switch`
    /// and the like, not through its locals or its own calls.
    fn viewOf(r: *Rule, fn_decl: Node.Index) Allocator.Error!?u32 {
        if (r.views.get(fn_decl)) |known| return known;
        const tree = r.tree;
        const proto_node, const body = tree.nodeData(fn_decl).node_and_node;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, proto_node).?;
        var returned: std.ArrayList(Node.Index) = .empty;
        try returnValues(r.arena, tree, body, &returned);
        var values: std.ArrayList(Node.Index) = .empty;
        for (returned.items) |value| try r.leaves(value, &values);
        const view = for (values.items) |value| {
            if (r.viewedParam(proto, value)) |param| break param;
        } else null;
        try r.views.put(r.arena, fn_decl, view);
        return view;
    }

    /// The parameter of `proto` that `value` points into, as `viewOf`
    /// describes.
    fn viewedParam(r: *Rule, proto: Ast.full.FnProto, value: Node.Index) ?u32 {
        const tree = r.tree;
        switch (tree.nodeTag(value)) {
            .slice_open, .slice, .slice_sentinel => {
                var sliced = tree.fullSlice(value).?.ast.sliced;
                while (tree.nodeTag(sliced) == .grouped_expression) sliced = tree.nodeData(sliced).node_and_token[0];
                return r.slicedView(proto, sliced);
            },
            // `&p.field`, whatever the field.
            .address_of => {
                const operand = tree.nodeData(value).node;
                if (tree.nodeTag(operand) != .field_access) return null;
                const param, _ = pointerParam(tree, proto, tree.nodeData(operand).node_and_token[0]) orelse return null;
                return param;
            },
            // `bytes` itself, a slice or a many-item pointer: unlike a
            // pointer to one value, it cannot be a function's address
            // (`castPtr(T, &target)`).
            .identifier => return sliceParam(tree, proto, value),
            else => return null,
        }
    }

    /// For `viewedParam`, the parameter of `proto` that `sliced`, sliced,
    /// points into.
    fn slicedView(r: *Rule, proto: Ast.full.FnProto, sliced: Node.Index) ?u32 {
        const tree = r.tree;
        // `bytes[a..b]`, with `bytes: []const u8` or `[*]const u8` (#257).
        if (sliceParam(tree, proto, sliced)) |param| return param;
        switch (tree.nodeTag(sliced)) {
            // `p[a..b]` and `p.*[a..b]`, with `p: *const [N]T`.
            .identifier, .deref => {
                const name = if (tree.nodeTag(sliced) == .deref) tree.nodeData(sliced).node else sliced;
                const param, const pointed = pointerParam(tree, proto, name) orelse return null;
                return switch (tree.nodeTag(pointed)) {
                    .array_type, .array_type_sentinel => param,
                    else => null,
                };
            },
            // `p.field[a..b]`, with `field` an array.
            .field_access => {
                const lhs, const field = tree.nodeData(sliced).node_and_token;
                const param, const pointed = pointerParam(tree, proto, lhs) orelse return null;
                const container = r.types.containerOf(pointed, 0) orelse return null;
                return switch (tree.nodeTag(r.types.fieldTypeOf(container, tree.tokenSlice(field)) orelse return null)) {
                    .array_type, .array_type_sentinel => param,
                    else => null,
                };
            },
            else => return null,
        }
    }

    /// The argument a call's result points into, when the callee is one of
    /// `std_view_fns`: named through its namespace (`std.fmt.bufPrint`,
    /// `fmt.bufPrint`), or, for most, alone (`bufPrint`) in a file that
    /// declares no function of that name.
    fn viewedArgument(r: *Rule, node: Node.Index) ?Node.Index {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        const callee = call.ast.fn_expr;
        const view = switch (tree.nodeTag(callee)) {
            .identifier => view: {
                const name = tree.tokenSlice(tree.nodeMainToken(callee));
                // Every function the file declares is a key.
                if (r.comptime_result_fns.contains(name)) return null;
                const view = std_view_fns.get(name) orelse return null;
                if (!view.alone) return null;
                break :view view;
            },
            .field_access => view: {
                const receiver, const field = tree.nodeData(callee).node_and_token;
                const view = std_view_fns.get(tree.tokenSlice(field)) orelse return null;
                const namespace = switch (tree.nodeTag(receiver)) {
                    .identifier => tree.tokenSlice(tree.nodeMainToken(receiver)),
                    .field_access => tree.tokenSlice(tree.nodeData(receiver).node_and_token[1]),
                    else => return null,
                };
                if (!std.mem.eql(u8, namespace, view.namespace)) return null;
                break :view view;
            },
            else => return null,
        };
        if (view.argument >= call.ast.params.len) return null;
        return call.ast.params[view.argument];
    }

    /// The buffer a call's result holds, its last argument, when the
    /// callee is one of `std_buffer_fns` and not a function of the file's
    /// own (#125): `Writer.fixed(&buf)` or `std.Io.File.Writer.init(file,
    /// io, &buf)` through the type made, `.fixed(&buf)`, or
    /// `file.writer(io, &buf)` and `File.writer(file, io, &buf)`.
    fn bufferArgument(r: *Rule, node: Node.Index) ?Node.Index {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        const callee = call.ast.fn_expr;
        const arguments = call.ast.params;
        if (arguments.len == 0) return null;
        switch (tree.nodeTag(callee)) {
            // A declaration of the result's type. Every function the file
            // declares is a key.
            .enum_literal => {
                const name = tree.tokenSlice(tree.nodeMainToken(callee));
                if (!std.mem.eql(u8, name, "fixed") or r.comptime_result_fns.contains(name)) return null;
            },
            .field_access => {
                if (r.types.callee(callee) != null) return null;
                const receiver, const field = tree.nodeData(callee).node_and_token;
                const kind = std_buffer_fns.get(tree.tokenSlice(field)) orelse return null;
                if (kind == .made) {
                    const namespace = switch (tree.nodeTag(receiver)) {
                        .identifier => tree.tokenSlice(tree.nodeMainToken(receiver)),
                        .field_access => tree.tokenSlice(tree.nodeData(receiver).node_and_token[1]),
                        else => return null,
                    };
                    if (!std.mem.eql(u8, namespace, "Writer") and !std.mem.eql(u8, namespace, "Reader")) return null;
                }
            },
            else => return null,
        }
        return arguments[arguments.len - 1];
    }

    /// The stack memory a call's result is allocated from (#196): an
    /// `Allocator` method that hands out memory (`a.alloc(u8, n)`,
    /// `a.dupe(u8, s)`) called on an allocator over the function's own
    /// memory (`allocatorSource`), or a `std` function that allocates its
    /// result with one it is given (`std.fmt.allocPrint(fba.allocator(),
    /// ...)`). Not a function of the file's own. The memory is reported
    /// stored outward as well as returned, as a temporary is: memory
    /// allocated is meant to outlive the call.
    fn allocatedSource(r: *Rule, node: Node.Index, depth: u8) Allocator.Error!?Source {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        const callee = call.ast.fn_expr;
        if (tree.nodeTag(callee) != .field_access) return null;
        const receiver, const field = tree.nodeData(callee).node_and_token;
        const name = tree.tokenSlice(field);
        const allocator = if (std_allocating_methods.has(name)) receiver else allocator: {
            const f = std_allocating_fns.get(name) orelse return null;
            if (f.namespaces.len > 0) {
                const namespace = syntax.lastName(tree, receiver) orelse return null;
                if (!isOneOf(namespace, f.namespaces)) return null;
            }
            if (f.argument >= call.ast.params.len) return null;
            break :allocator call.ast.params[f.argument];
        };
        // Asked last, as it looks the receiver's type up.
        if (r.types.callee(callee) != null) return null;
        const source = try r.allocatorSource(allocator, depth) orelse return null;
        return .{
            .token = source.token,
            .what = try r.arena.print("memory from an allocator over {s}", .{bufferNamed(source.what)}),
            .hint = hint_allocator,
            .temporary = true,
            .capture = source.capture,
        };
    }

    /// The stack memory an `Allocator` hands out, when `node` is one over
    /// the function's own memory: `fba.allocator()` of a local
    /// `FixedBufferAllocator` or `BufferFirstAllocator` made over it (both
    /// keep the buffer they are given), of a local `ArenaAllocator` made
    /// over such an allocator, whose first nodes come from that buffer, or
    /// a local holding one (`const a = fba.allocator();`).
    fn allocatorSource(r: *Rule, node: Node.Index, depth: u8) Allocator.Error!?Source {
        const tree = r.tree;
        if (depth > 4) return null;
        switch (tree.nodeTag(node)) {
            .grouped_expression => return r.allocatorSource(tree.nodeData(node).node_and_token[0], depth),
            .identifier => {
                const index = r.localIndex(node) orelse return null;
                const span = r.reaching(index, node);
                return r.ask(.{ .of = .allocator, .binding = index, .depth = depth, .from = span.from }, span.to);
            },
            .call_one, .call_one_comma, .call, .call_comma => {
                var buffer: [1]Node.Index = undefined;
                const call = tree.fullCall(&buffer, node).?;
                if (call.ast.params.len != 0 or tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
                const receiver, const field = tree.nodeData(call.ast.fn_expr).node_and_token;
                const name = tree.tokenSlice(field);
                if (!std.mem.eql(u8, name, "allocator") and !std.mem.eql(u8, name, "threadSafeAllocator")) return null;
                const index = r.localIndex(receiver) orelse return null;
                return r.allocatorHeld(index, r.reaching(index, receiver), depth + 1);
            },
            else => return null,
        }
    }

    /// The stack memory that local `index` allocates from, when what it is
    /// given in `span` is an allocator made over the function's own memory
    /// (`allocatesFrom`).
    fn allocatorHeld(r: *Rule, index: u32, span: Span, depth: u8) Allocator.Error!?Source {
        return r.ask(.{ .of = .allocates, .binding = index, .depth = depth, .from = span.from }, span.to);
    }

    /// The stack memory the allocator `value`, given to local `index`, is
    /// made over: `.init(&buf)` of a `FixedBufferAllocator` or
    /// `BufferFirstAllocator`, or `ArenaAllocator.init(child)` of a child
    /// that is one (`allocatorSource`).
    fn allocatesFrom(r: *Rule, index: u32, value: Node.Index, depth: u8) Allocator.Error!?Source {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, value) orelse return null;
        if (call.ast.params.len == 0) return null;
        return switch (allocatorMade(tree, call.ast.fn_expr, r.bindings.items[index].type_expr) orelse return null) {
            .buffer => r.stackSource(call.ast.params[0], depth),
            .arena => r.allocatorSource(call.ast.params[0], depth),
        };
    }

    /// The binding a name resolves to, when it is a local known only at
    /// run time.
    fn localIndex(r: *const Rule, node: Node.Index) ?u32 {
        const index = r.resolved.get(node) orelse return null;
        const binding = r.bindings.items[index];
        if (binding.kind != .local or binding.is_comptime) return null;
        return index;
    }

    /// The first stack source among the expressions `node` can evaluate to,
    /// as `leaves` finds them.
    fn leafSource(r: *Rule, node: Node.Index, depth: u8) Allocator.Error!?Source {
        var values: std.ArrayList(Node.Index) = .empty;
        try r.leaves(node, &values);
        for (values.items) |value| if (try r.stackSource(value, depth)) |source| return source;
        return null;
    }

    /// `&operand`, with `amp` the `&` token.
    fn addressSource(r: *Rule, operand: Node.Index, amp: Ast.TokenIndex) Allocator.Error!?Source {
        const tree = r.tree;
        switch (tree.nodeTag(operand)) {
            .grouped_expression => return r.addressSource(tree.nodeData(operand).node_and_token[0], amp),
            .call_one, .call_one_comma, .call, .call_comma => {
                if (r.isComptime(operand)) return null;
                return .{ .token = amp, .what = "result of a call", .hint = r.storageHint(), .temporary = true, .made = operand };
            },
            .identifier => {
                const index = r.resolved.get(operand) orelse return null;
                if (r.isComptimeBinding(index)) return null;
                return try r.storageSource(amp, "address of", index);
            },
            // `&s.field` of a struct held by value, `&arr[i]` of an array.
            // Deeper only where the file's types show every field on the
            // way is held by value (`&t.name.bytes`): in `&s.a.b`, `a` may
            // be a pointer, and `.b` would then reach through it to memory
            // that is not `s`'s.
            .field_access, .array_access => {
                const by_field = tree.nodeTag(operand) == .field_access;
                const root = if (by_field) tree.nodeData(operand).node_and_token[0] else tree.nodeData(operand).node_and_node[0];
                const p = r.place(root, 0) orelse return null;
                if (r.isComptimeBinding(p.binding)) return null;
                if (p.storage != if (by_field) Storage.value else Storage.array) return null;
                const access = if (by_field or p.field) "address of a field of" else "address of an element of";
                return try r.storageSource(amp, access, p.binding);
            },
            else => {
                if (!isInit(tree.nodeTag(operand)) or r.isComptime(operand)) return null;
                return .{ .token = amp, .what = initWhat(tree, operand), .hint = hint_literal, .temporary = true, .made = operand };
            },
        }
    }

    /// `sliced[a..b]`.
    fn sliceSource(r: *Rule, sliced: Node.Index, depth: u8) Allocator.Error!?Source {
        const tree = r.tree;
        switch (tree.nodeTag(sliced)) {
            .grouped_expression => return r.sliceSource(tree.nodeData(sliced).node_and_token[0], depth),
            .identifier => if (r.resolved.get(sliced)) |index| {
                const binding = r.bindings.items[index];
                if (binding.storage == .array and !r.isComptimeBinding(index)) {
                    return try r.storageSource(tree.nodeMainToken(sliced), "slice of", index);
                }
            },
            // `x.field[a..b]` of an `x` held by value, with `field` an
            // array, through as many fields held by value as the file's
            // types show (`t.name.bytes[0..]`).
            .field_access => if (r.place(sliced, 0)) |p| {
                if (p.storage == .array and !r.isComptimeBinding(p.binding)) {
                    return try r.storageSource(tree.nodeMainToken(p.root), "slice of a field of", p.binding);
                }
            },
            else => if (isInit(tree.nodeTag(sliced)) and !r.isComptime(sliced)) return .{
                .token = tree.firstToken(sliced),
                .what = initWhat(tree, sliced),
                .hint = hint_literal,
                .temporary = true,
                .made = sliced,
            },
        }
        // Slicing a pointer that is itself to the stack.
        return r.stackSource(sliced, depth);
    }

    fn storageSource(r: *Rule, token: Ast.TokenIndex, access: []const u8, index: u32) Allocator.Error!Source {
        const binding = r.bindings.items[index];
        const kind = switch (binding.kind) {
            .local => "local",
            .parameter => "parameter",
            .capture => "capture",
        };
        return .{
            .token = token,
            .what = try r.arena.print("{s} {s} '{s}'", .{ access, kind, binding.name }),
            .hint = r.storageHint(),
            .temporary = false,
            .capture = if (binding.copy != .other) index else null,
            .local = if (binding.kind == .local) index else null,
        };
    }

    fn storageHint(r: *const Rule) []const u8 {
        return if (r.comptime_params) hint_storage_comptime else hint_storage;
    }

    /// The hint for what points into `capture`, held by value in a loop or
    /// an `if` and stored to `sink`. In a `for` loop, capture by pointer,
    /// when the capture's type shows what the loop walks and that it
    /// outlives the turn: returned or stored outward from a loop over an
    /// array of the function's own, a pointer capture would still point
    /// into the function's frame. In an `if` on a place, capture by pointer
    /// for a local that outlives the branch, as a call's result is gone
    /// with the statement. A `while` on an optional moves it on each turn,
    /// so a pointer capture would point into what the next turn changes.
    fn captureHint(r: *Rule, capture: u32, sink: Sink, otherwise: []const u8) Allocator.Error![]const u8 {
        const binding = r.bindings.items[capture];
        const input = binding.init.unwrap() orelse return otherwise;
        switch (binding.copy) {
            .@"if" => {
                if (sink != .branch_local) return otherwise;
                if (!isPlace(r.tree, input)) return hint_branch;
                return r.arena.print("capture it by pointer, `|*{s}|`, to point into `{s}` rather than the if's own copy, if `{s}` outlives the use; else copy what it points at", .{
                    binding.name, r.tree.getNodeSource(input), r.tree.getNodeSource(input),
                });
            },
            .@"while" => return if (sink == .outer_local) hint_turn else otherwise,
            .@"for", .other => {},
        }
        if (binding.type_expr == .none or (sink != .outer_local and r.walksOwnArray(input))) {
            return if (sink == .outer_local) hint_turn else otherwise;
        }
        // A pointer capture needs what the loop walks to be a pointer or a
        // slice, which an array written alone is not (#471).
        if (r.walksOwnArray(input) and isPlace(r.tree, ints.unparen(r.tree, input))) {
            return r.arena.print("walk the array by its address, `&{s}`, and capture by pointer, `|*{s}|`, to point into it rather than a copy made for one turn", .{ r.tree.getNodeSource(input), binding.name });
        }
        return r.arena.print("capture it by pointer, `|*{s}|`, to point into what the loop walks rather than a copy made for one turn", .{binding.name});
    }

    /// Whether `input`, a loop's input, is an array in the function's own
    /// memory: `arr`, `&arr` or `arr[a..b]` with `arr: [N]T`, or such a
    /// field of a struct held by value.
    fn walksOwnArray(r: *Rule, input: Node.Index) bool {
        const tree = r.tree;
        var node = input;
        while (true) switch (tree.nodeTag(node)) {
            .grouped_expression => node = tree.nodeData(node).node_and_token[0],
            .address_of => node = tree.nodeData(node).node,
            .slice_open, .slice, .slice_sentinel => node = tree.fullSlice(node).?.ast.sliced,
            else => break,
        };
        const p = r.place(node, 0) orelse return false;
        return p.storage == .array;
    }

    fn isComptimeBinding(r: *Rule, index: u32) bool {
        const binding = r.bindings.items[index];
        return binding.is_comptime or binding.known;
    }

    /// Whether `node`'s value is known at compile time, from the syntax
    /// alone. Anything not shown comptime-known here counts as runtime.
    fn isComptime(r: *Rule, node: Node.Index) bool {
        const tree = r.tree;
        const data = tree.nodeData(node);
        return switch (tree.nodeTag(node)) {
            .number_literal,
            .char_literal,
            .string_literal,
            .multiline_string_literal,
            .enum_literal,
            .error_value,
            .error_set_decl,
            .unreachable_literal,
            .anyframe_literal,
            .@"comptime",
            .container_decl,
            .container_decl_trailing,
            .container_decl_two,
            .container_decl_two_trailing,
            .container_decl_arg,
            .container_decl_arg_trailing,
            .tagged_union,
            .tagged_union_trailing,
            .tagged_union_two,
            .tagged_union_two_trailing,
            .tagged_union_enum_tag,
            .tagged_union_enum_tag_trailing,
            .fn_proto_simple,
            .fn_proto_multi,
            .fn_proto_one,
            .fn_proto,
            .ptr_type_aligned,
            .ptr_type_sentinel,
            .ptr_type,
            .ptr_type_bit_range,
            .array_type,
            .array_type_sentinel,
            .optional_type,
            .error_union,
            .anyframe_type,
            .merge_error_sets,
            // `++` only accepts comptime-known operands.
            .array_cat,
            => true,

            .identifier => if (r.resolved.get(node)) |index| r.isComptimeBinding(index) else !r.namesVar(node),

            .field_access => r.isComptimeField(node),

            .unwrap_optional, .grouped_expression => r.isComptime(data.node_and_token[0]),

            .address_of => r.isComptimePlace(data.node),

            .bool_not, .negation, .bit_not, .negation_wrap, .@"try", .deref => r.isComptime(data.node),

            .@"catch",
            .equal_equal,
            .bang_equal,
            .less_than,
            .greater_than,
            .less_or_equal,
            .greater_or_equal,
            .mul,
            .div,
            .mod,
            .mul_wrap,
            .mul_sat,
            .add,
            .sub,
            .add_wrap,
            .sub_wrap,
            .add_sat,
            .sub_sat,
            .shl,
            .shl_sat,
            .shr,
            .bit_and,
            .bit_xor,
            .bit_or,
            .@"orelse",
            .bool_and,
            .bool_or,
            .array_access,
            => r.isComptime(data.node_and_node[0]) and r.isComptime(data.node_and_node[1]),

            .array_init_one,
            .array_init_one_comma,
            .array_init_dot_two,
            .array_init_dot_two_comma,
            .array_init_dot,
            .array_init_dot_comma,
            .array_init,
            .array_init_comma,
            .struct_init_one,
            .struct_init_one_comma,
            .struct_init_dot_two,
            .struct_init_dot_two_comma,
            .struct_init_dot,
            .struct_init_dot_comma,
            .struct_init,
            .struct_init_comma,
            => {
                var buffer: [2]Node.Index = undefined;
                for (initValues(tree, &buffer, node)) |value| if (!r.isComptime(value)) return false;
                return true;
            },

            .slice_open, .slice, .slice_sentinel => {
                const slice = tree.fullSlice(node).?;
                if (!r.isComptimePlace(slice.ast.sliced) or !r.isComptime(slice.ast.start)) return false;
                if (slice.ast.end.unwrap()) |end| if (!r.isComptime(end)) return false;
                if (slice.ast.sentinel.unwrap()) |sentinel| if (!r.isComptime(sentinel)) return false;
                return true;
            },

            .if_simple, .@"if" => {
                const full = tree.fullIf(node).?;
                if (!r.isComptime(full.ast.cond_expr) or !r.isComptime(full.ast.then_expr)) return false;
                return if (full.ast.else_expr.unwrap()) |e| r.isComptime(e) else true;
            },

            .@"switch", .switch_comma => r.isComptimeSwitch(tree.fullSwitch(node).?),

            .switch_range => r.isComptime(data.node_and_node[0]) and r.isComptime(data.node_and_node[1]),

            .call_one, .call_one_comma, .call, .call_comma => r.isComptimeCall(node),

            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                const name = tree.tokenSlice(tree.nodeMainToken(node));
                if (comptime_builtins.has(name)) return true;
                if (runtime_builtins.has(name)) return false;
                var buffer: [2]Node.Index = undefined;
                for (tree.builtinCallParams(&buffer, node).?) |param| if (!r.isComptime(param)) return false;
                return true;
            },

            else => false,
        };
    }

    fn isComptimeSwitch(r: *Rule, full: Ast.full.Switch) bool {
        const tree = r.tree;
        if (!r.isComptime(full.ast.condition)) return false;
        for (full.ast.cases) |case_node| {
            const case = tree.fullSwitchCase(case_node).?;
            for (case.ast.values) |value| if (!r.isComptime(value)) return false;
            if (!r.isComptime(case.ast.target_expr)) return false;
        }
        return true;
    }

    /// `holder.field`, known when `holder` is and the field is no
    /// container-level `var`. An array's length and address are known
    /// whatever it holds.
    fn isComptimeField(r: *Rule, node: Node.Index) bool {
        const tree = r.tree;
        const holder, const field = tree.nodeData(node).node_and_token;
        const name = tree.tokenSlice(field);
        const len = std.mem.eql(u8, name, "len");
        if (len) if (r.place(holder, 0)) |p| if (p.storage == .array) return true;
        if (len or std.mem.eql(u8, name, "ptr")) return r.isComptimePlace(holder);
        return r.isComptime(holder) and !r.namesVar(node);
    }

    /// Whether where `node` is, not what it holds, is known at compile
    /// time: a container-level `var` is static memory, so `&counter` is
    /// known and `counter` is not (#479).
    fn isComptimePlace(r: *Rule, node: Node.Index) bool {
        const tree = r.tree;
        return switch (tree.nodeTag(node)) {
            .identifier => if (r.resolved.get(node)) |index| r.isComptimeBinding(index) else true,
            .field_access, .grouped_expression => r.isComptimePlace(tree.nodeData(node).node_and_token[0]),
            .array_access => {
                const array, const index = tree.nodeData(node).node_and_node;
                return r.isComptimePlace(array) and r.isComptime(index);
            },
            else => r.isComptime(node),
        };
    }

    /// Whether `node`, a name that is no binding of the function, or a
    /// member of a type (`State.counter`), is a container-level `var` of
    /// the file.
    fn namesVar(r: *const Rule, node: Node.Index) bool {
        const tree = r.tree;
        const decl = if (tree.nodeTag(node) == .identifier)
            r.types.declaredVariable(node, tree.tokenSlice(tree.nodeMainToken(node)))
        else decl: {
            const holder, const field = tree.nodeData(node).node_and_token;
            const container = r.types.containerOf(holder, 0) orelse return false;
            break :decl r.types.member(container, .variable, tree.tokenSlice(field));
        };
        return tree.tokenTag(tree.fullVarDecl(decl orelse return false).?.ast.mut_token) == .keyword_var;
    }

    /// A call is evaluated at run time, so its result is runtime, unless
    /// the callee returns a comptime-only type, or is known to give a
    /// comptime-known result for comptime-known arguments (an `inline fn`)
    /// and every argument is comptime-known. The receiver has to be, for
    /// either. Callees are known by name: the file's own functions, and a
    /// few from `std`.
    fn isComptimeCall(r: *Rule, node: Node.Index) bool {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        const callee = call.ast.fn_expr;
        const name = switch (tree.nodeTag(callee)) {
            .identifier => tree.tokenSlice(tree.nodeMainToken(callee)),
            .field_access => name: {
                const receiver, const field = tree.nodeData(callee).node_and_token;
                if (!r.isComptime(receiver)) return false;
                break :name tree.tokenSlice(field);
            },
            else => return false,
        };
        const evaluated: Evaluated = if (std_comptime_result_fns.has(name)) .as_its_arguments else r.comptime_result_fns.get(name) orelse .at_run_time;
        switch (evaluated) {
            .at_run_time => return false,
            .as_its_arguments => {},
            // Nothing it is given can be a runtime value, whether or not
            // the syntax shows that: `arm(double(3))` (#561).
            .at_compile_time => return true,
        }
        for (call.ast.params) |param| if (!r.isComptime(param)) return false;
        return true;
    }
};

/// `std` functions whose result is comptime-known when their arguments are.
const std_comptime_result_fns: std.StaticStringMap(void) = .initComptime(.{
    .{"comptimePrint"}, .{"maxInt"}, .{"minInt"},
});

/// `std` functions whose result points into one of their arguments: the
/// namespace they are called through, and which argument.
pub const std_view_fns: std.StaticStringMap(ViewFn) = .initComptime(.{
    .{ "bufPrint", ViewFn{ .namespace = "fmt", .argument = 0 } },
    .{ "bufPrintSentinel", ViewFn{ .namespace = "fmt", .argument = 0 } },
    // What 0.17.0 deprecates bufPrint in favor of.
    .{ "print", ViewFn{ .namespace = "mem", .argument = 0, .alone = false } },
    .{ "printSentinel", ViewFn{ .namespace = "mem", .argument = 0, .alone = false } },
    .{ "sliceTo", ViewFn{ .namespace = "mem", .argument = 0 } },
    .{ "span", ViewFn{ .namespace = "mem", .argument = 0 } },
    .{ "trim", ViewFn{ .namespace = "mem", .argument = 1 } },
    .{ "trimStart", ViewFn{ .namespace = "mem", .argument = 1 } },
    .{ "trimEnd", ViewFn{ .namespace = "mem", .argument = 1 } },
    .{ "cutPrefix", ViewFn{ .namespace = "mem", .argument = 1 } },
    .{ "cutSuffix", ViewFn{ .namespace = "mem", .argument = 1 } },
    .{ "asBytes", ViewFn{ .namespace = "mem", .argument = 0 } },
    .{ "sliceAsBytes", ViewFn{ .namespace = "mem", .argument = 0 } },
    .{ "bytesAsSlice", ViewFn{ .namespace = "mem", .argument = 1 } },
    .{ "bytesAsValue", ViewFn{ .namespace = "mem", .argument = 1 } },
});

/// `std` functions whose result holds the buffer they are given, their last
/// argument: a reader or a writer over it.
const std_buffer_fns: std.StaticStringMap(BufferFn) = .initComptime(.{
    .{ "fixed", BufferFn.made },
    .{ "init", BufferFn.made },
    .{ "initStreaming", BufferFn.made },
    .{ "reader", BufferFn.method },
    .{ "readerStreaming", BufferFn.method },
    .{ "writer", BufferFn.method },
    .{ "writerStreaming", BufferFn.method },
});

/// `std.mem.Allocator`'s methods that hand out memory from it.
const std_allocating_methods: std.StaticStringMap(void) = .initComptime(.{
    .{"alignedAlloc"}, .{"alignedCreate"}, .{"alloc"},        .{"allocSentinel"}, .{"allocWithOptions"},
    .{"create"},       .{"dupe"},          .{"dupeSentinel"}, .{"print"},         .{"printSentinel"},
    .{"realloc"},      .{"remap"},
});

/// `std` functions whose result is allocated with the allocator they are
/// given: which argument it is, and the namespaces they are called
/// through, or none for a method of a list (`list.toOwnedSlice(gpa)`).
const std_allocating_fns: std.StaticStringMap(AllocatingFn) = .initComptime(.{
    .{ "allocPrint", AllocatingFn{ .namespaces = &.{"fmt"}, .argument = 0 } },
    .{ "allocPrintSentinel", AllocatingFn{ .namespaces = &.{"fmt"}, .argument = 0 } },
    .{ "concat", AllocatingFn{ .namespaces = &.{"mem"}, .argument = 0 } },
    .{ "concatWithSentinel", AllocatingFn{ .namespaces = &.{"mem"}, .argument = 0 } },
    .{ "join", AllocatingFn{ .namespaces = &.{ "mem", "path" }, .argument = 0 } },
    .{ "joinZ", AllocatingFn{ .namespaces = &.{ "mem", "path" }, .argument = 0 } },
    .{ "replaceOwned", AllocatingFn{ .namespaces = &.{"mem"}, .argument = 1 } },
    .{ "toOwnedSlice", AllocatingFn{ .namespaces = &.{}, .argument = 0 } },
    .{ "toOwnedSliceSentinel", AllocatingFn{ .namespaces = &.{}, .argument = 0 } },
});

const AllocatingFn = struct {
    namespaces: []const []const u8,
    argument: usize,
};

/// What a call made, when it is the `init` of one of `std.heap`'s
/// allocators that hand out memory of what they are given, through the
/// type's name (`FixedBufferAllocator.init(&buf)`) or a local's type
/// (`var fba: std.heap.FixedBufferAllocator = .init(&buf);`, the type
/// `type_expr`): of a buffer, their first argument, or, an arena, of the
/// child allocator.
fn allocatorMade(tree: *const Ast, fn_expr: Node.Index, type_expr: Node.OptionalIndex) ?enum { buffer, arena } {
    const type_name = switch (tree.nodeTag(fn_expr)) {
        .enum_literal => if (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(fn_expr)), "init"))
            syntax.lastName(tree, type_expr.unwrap() orelse return null) orelse return null
        else
            return null,
        .field_access => name: {
            const receiver, const field = tree.nodeData(fn_expr).node_and_token;
            if (!std.mem.eql(u8, tree.tokenSlice(field), "init")) return null;
            break :name syntax.lastName(tree, receiver) orelse return null;
        },
        else => return null,
    };
    if (std.mem.eql(u8, type_name, "FixedBufferAllocator") or std.mem.eql(u8, type_name, "BufferFirstAllocator")) return .buffer;
    if (std.mem.eql(u8, type_name, "ArenaAllocator")) return .arena;
    return null;
}

/// `node` without the parentheses, `try` or `catch` around the call in it:
/// `try walker.next(io)`, `it.next(io) catch null`.
fn unwrappedCall(tree: *const Ast, node: Node.Index) Node.Index {
    var at = node;
    while (true) switch (tree.nodeTag(at)) {
        .grouped_expression => at = tree.nodeData(at).node_and_token[0],
        .@"try" => at = tree.nodeData(at).node,
        .@"catch" => at = tree.nodeData(at).node_and_node[0],
        else => return at,
    };
}

/// Whether `type_expr`, a type written for a walker or an iterator, is a
/// `std.Io.Dir` walker (true) or iterator (false): `Walker` or
/// `SelectiveWalker` by any path, or `Dir.Iterator`.
fn lenderType(tree: *const Ast, type_expr: Node.Index) ?bool {
    const name = syntax.lastName(tree, type_expr) orelse return null;
    if (std.mem.eql(u8, name, "Walker") or std.mem.eql(u8, name, "SelectiveWalker")) return true;
    if (!std.mem.eql(u8, name, "Iterator") or tree.nodeTag(type_expr) != .field_access) return null;
    const namespace = syntax.lastName(tree, tree.nodeData(type_expr).node_and_token[0]) orelse return null;
    return if (std.mem.eql(u8, namespace, "Dir")) false else null;
}

/// `std` lists' and maps' methods that keep what they are given, and how
/// many arguments each takes when the first is an allocator (0: never).
const std_keeping_methods: std.StaticStringMap(usize) = .initComptime(.{
    .{ "append", 2 },                     .{ "appendAssumeCapacity", 0 }, .{ "appendBounded", 0 },
    .{ "insert", 3 },                     .{ "insertAssumeCapacity", 0 }, .{ "insertBounded", 0 },
    .{ "put", 3 },                        .{ "putAssumeCapacity", 0 },    .{ "putNoClobber", 3 },
    .{ "putAssumeCapacityNoClobber", 0 }, .{ "fetchPut", 3 },             .{ "fetchPutAssumeCapacity", 0 },
});

/// What a source names as the buffer itself: `local 'buf'` of
/// `address of local 'buf'`.
fn bufferNamed(what: []const u8) []const u8 {
    for ([_][]const u8{ "address of ", "slice of " }) |prefix| {
        if (std.mem.startsWith(u8, what, prefix)) return what[prefix.len..];
    }
    return what;
}

const BufferFn = enum {
    /// Called through the type it makes, a `Writer` or a `Reader`:
    /// `std.Io.Writer.fixed`, `std.Io.File.Reader.init`.
    made,
    /// A method of a file or a stream, called on one or through its type.
    method,
};

pub const ViewFn = struct {
    namespace: []const u8,
    argument: usize,
    /// Known by its name alone, `bufPrint(...)`, in a file that declares no
    /// function of that name. A `print` alone is more often something
    /// else, such as `std.debug.print` under another name.
    alone: bool = true,
};

/// When a call of a function is evaluated, the least that says of its
/// result first.
const Evaluated = enum {
    at_run_time,
    /// At compile time when its arguments are known then: an `inline fn`
    /// whose body allows it.
    as_its_arguments,
    /// Always at compile time: it returns a type only comptime has.
    at_compile_time,
};

fn evaluatedAs(t: Types, proto: Ast.full.FnProto) Evaluated {
    if (proto.ast.return_type.unwrap()) |return_type| if (isComptimeType(t, return_type, 0)) return .at_compile_time;
    const token = proto.extern_export_inline_token orelse return .at_run_time;
    return if (t.tree.tokenTag(token) == .keyword_inline) .as_its_arguments else .at_run_time;
}

const Binding = struct {
    name: []const u8,
    kind: Kind,
    /// A `var`; a `const` local is comptime-known when its initializer is.
    mutable: bool,
    /// Declared comptime: a `comptime` parameter or one whose type is only
    /// known at compile time, a `comptime var`, an `inline` capture, or
    /// anything declared under `comptime`.
    is_comptime: bool,
    /// A `const` local whose initializer is comptime-known.
    known: bool = false,
    storage: Storage,
    /// Its type as written: a parameter's, a local's annotation, `T` of a
    /// local's `T{...}`, or the element type of a `for` loop's input for a
    /// capture held by value. For a name the file gives a pointer or an
    /// array type (`const Ref = *Node;`), that type (`Types.aliased`).
    type_expr: Node.OptionalIndex,
    /// A local's initializer, or what a capture is taken from: its `for`
    /// loop's input, or the condition of its `if` or `while`.
    init: Node.OptionalIndex,
    /// What a local is given, its initializer first, in order.
    given: std.ArrayList(Given) = .empty,
    /// Stores to a field of a local (`out.headers = v`), for a field that
    /// held a pointer and no longer does (`overwritten`).
    fields: std.ArrayList(FieldStore) = .empty,
    /// What declared a capture held by value in a loop or an `if`: a copy
    /// made for one turn, or for the if's branch. `.other` for anything
    /// else.
    copy: Captor = .other,
    /// How many blocks deep in the function it is declared, and the
    /// innermost of them (#278).
    depth: u16 = 0,
    block: Node.OptionalIndex = .none,
    /// Its name's number and the binding that name had before it, where
    /// the file's names are numbered (`Numbered`).
    number: u32 = Numbered.none,
    hid: u32 = Numbered.none,

    const Kind = enum { local, parameter, capture };
};

/// Every name written in a file, numbered, so that the binding a name has
/// in scope is found by the name's number and not by walking the scope
/// (#423): walked, each use of a name in a function of 80,000 locals was
/// up to 80,000 compares, and the file's time grew with the square of its
/// length. Made only for a file with a scope past `walked_scope`. The
/// names are sorted and a number is found by halves: not hashed, since
/// they are text from outside.
const Numbered = struct {
    /// Each name once, sorted: a name's number is its place.
    names: []const []const u8,
    /// By number, the binding in scope that last declared the name.
    latest: []u32,

    const none = std.math.maxInt(u32);

    fn init(arena: Allocator, tree: *const Ast) Allocator.Error!Numbered {
        var names: std.ArrayList([]const u8) = .empty;
        for (tree.tokens.items(.tag), 0..) |tag, i| {
            if (tag == .identifier) try names.append(arena, tree.tokenSlice(@intCast(i)));
        }
        std.mem.sortUnstable([]const u8, names.items, {}, struct {
            fn before(_: void, a: []const u8, b: []const u8) bool {
                return std.mem.order(u8, a, b) == .lt;
            }
        }.before);
        var kept: usize = 0;
        for (names.items) |name| {
            if (kept > 0 and std.mem.eql(u8, names.items[kept - 1], name)) continue;
            names.items[kept] = name;
            kept += 1;
        }
        const latest = try arena.alloc(u32, kept);
        @memset(latest, none);
        return .{ .names = names.items[0..kept], .latest = latest };
    }

    fn number(n: Numbered, name: []const u8) ?u32 {
        var low: usize = 0;
        var high: usize = n.names.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            switch (std.mem.order(u8, n.names[middle], name)) {
                .lt => low = middle + 1,
                .gt => high = middle,
                .eq => return @intCast(middle),
            }
        }
        return null;
    }

    /// The binding in scope that `name` names.
    fn inScope(n: Numbered, name: []const u8) ?u32 {
        const index = n.latest[n.number(name) orelse return null];
        return if (index == none) null else index;
    }

    /// Brings binding `index` into scope: its name now names it.
    fn enter(n: Numbered, bindings: []Binding, index: u32) void {
        const b = &bindings[index];
        b.number = n.number(b.name) orelse return;
        b.hid = n.latest[b.number];
        n.latest[b.number] = index;
    }

    /// Takes `b`, the last brought into scope, out of it.
    fn exit(n: Numbered, b: Binding) void {
        if (b.number != none) n.latest[b.number] = b.hid;
    }
};

/// What declares a capture: a loop, an `if`, or anything else (a `switch`
/// prong, a `catch`, an `else |err|`), whose captures are not followed as
/// copies.
const Captor = enum { other, @"if", @"while", @"for" };

/// What a binding's own memory holds, as far as the syntax shows: whether
/// `&x.field` and `x[a..b]` point into the binding or through it.
const Storage = enum { pointer, array, value, unknown };

/// Which of the captures of one list are comptime-known: the first, and
/// those after it, an index or a tag.
const Known = struct {
    first: bool,
    rest: bool,

    fn all(known: bool) Known {
        return .{ .first = known, .rest = known };
    }

    fn at(known: Known, index: usize) bool {
        return if (index == 0) known.first else known.rest;
    }
};

/// What a local is given by its declaration, a store, or a method that
/// keeps an argument in it.
const Given = struct {
    value: Node.Index,
    /// Stored into a field or element of the local (`partOfLocal`), not
    /// to the whole.
    part: bool,
    /// The last token of what gives it: what is written after it comes
    /// after it, save in a loop.
    at: Ast.TokenIndex,
    /// The last token of the block it is a statement of, when it gives the
    /// local whole: up to there it takes the place of what came before.
    /// 0 for one made on some paths only (`if (n == 0) s = "none";`).
    replaces_to: Ast.TokenIndex,
};

/// How many of `given`, sorted by where they are, end before token `at`.
fn givenBefore(given: []const Given, at: Ast.TokenIndex) usize {
    return std.sort.lowerBound(Given, given, at, struct {
        fn order(token: Ast.TokenIndex, each: Given) std.math.Order {
            return std.math.order(token, each.at);
        }
    }.order);
}

/// A store to a field of a local, whatever the local's type: `headers` of
/// `out.headers = v`, and the field's token.
const FieldStore = struct { field: []const u8, at: Ast.TokenIndex };

const SinkSite = struct {
    value: Node.Index,
    sink: Sink,
    /// What a store writes to; null for `return`.
    target: ?Node.Index,
    /// The local stored to, for `.outer_local`.
    local: ?u32 = null,
    /// For `.outer_local`, the first binding whose capture is gone before
    /// the local is: one declared after the local and in scope at the
    /// store, or one declared in the value its initializer gives it.
    since: u32 = 0,
    /// For `.container`: the call's callee as written (`list.append`), the
    /// binding what it is called on is reached from (null for a
    /// container-level variable), and the allocator it is given, if any.
    via: ?Node.Index = null,
    holder: ?u32 = null,
    allocator: ?Node.Index = null,
    /// For `.container`: whether what it is called on is a list or a map of
    /// std's, by its written type (`isStdContainer`), the only one stack
    /// memory is followed into (#410). Another type's `insert` or `put` may
    /// keep nothing: a database's writes a row.
    std_container: bool = false,
};

/// Whether `node` names memory that outlives the statement it is in: a
/// binding, or a field, element or pointee reached from one, not a call's
/// result.
fn isPlace(tree: *const Ast, node: Node.Index) bool {
    var at = node;
    while (true) switch (tree.nodeTag(at)) {
        .identifier => return true,
        .grouped_expression => at = tree.nodeData(at).node_and_token[0],
        .field_access => at = tree.nodeData(at).node_and_token[0],
        .array_access => at = tree.nodeData(at).node_and_node[0],
        .deref => at = tree.nodeData(at).node,
        else => return false,
    };
}

/// Builtins whose result is always known at compile time.
pub const comptime_builtins: std.StaticStringMap(void) = .initComptime(.{
    .{"@alignOf"},  .{"@bitOffsetOf"}, .{"@bitSizeOf"},  .{"@compileError"}, .{"@embedFile"},
    .{"@Enum"},     .{"@EnumLiteral"}, .{"@FieldType"},  .{"@Fn"},           .{"@hasDecl"},
    .{"@hasField"}, .{"@import"},      .{"@inComptime"}, .{"@Int"},          .{"@offsetOf"},
    .{"@Pointer"},  .{"@sizeOf"},      .{"@src"},        .{"@Struct"},       .{"@This"},
    .{"@Tuple"},    .{"@TypeOf"},      .{"@typeInfo"},   .{"@typeName"},     .{"@Union"},
    .{"@Vector"},
});

/// Builtins whose result is never known at compile time.
const runtime_builtins: std.StaticStringMap(void) = .initComptime(.{
    .{"@atomicLoad"},    .{"@atomicRmw"},     .{"@call"},           .{"@cmpxchgStrong"},    .{"@cmpxchgWeak"},
    .{"@cVaArg"},        .{"@cVaCopy"},       .{"@cVaStart"},       .{"@errorReturnTrace"}, .{"@extern"},
    .{"@frameAddress"},  .{"@returnAddress"}, .{"@wasmMemoryGrow"}, .{"@wasmMemorySize"},   .{"@workGroupId"},
    .{"@workGroupSize"}, .{"@workItemId"},
});

/// The operand of a cast that keeps the pointer it is given.
fn pointerPreservingOperand(tree: *const Ast, node: Node.Index) ?Node.Index {
    const name = tree.tokenSlice(tree.nodeMainToken(node));
    const casts = [_][]const u8{ "@as", "@ptrCast", "@constCast", "@alignCast", "@volatileCast", "@addrSpaceCast" };
    for (casts) |cast| if (std.mem.eql(u8, name, cast)) {
        var buffer: [2]Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, node).?;
        return if (params.len == 0) null else params[params.len - 1];
    };
    return null;
}

fn isInit(tag: Node.Tag) bool {
    return switch (tag) {
        .array_init_one,
        .array_init_one_comma,
        .array_init_dot_two,
        .array_init_dot_two_comma,
        .array_init_dot,
        .array_init_dot_comma,
        .array_init,
        .array_init_comma,
        .struct_init_one,
        .struct_init_one_comma,
        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        .struct_init,
        .struct_init_comma,
        => true,
        else => false,
    };
}

/// The element or field values of an array or struct initializer. The
/// two-element forms are copied into `buffer`, so the result lives as long
/// as the caller's buffer does.
fn initValues(tree: *const Ast, buffer: *[2]Node.Index, node: Node.Index) []const Node.Index {
    if (tree.fullArrayInit(buffer, node)) |init| return init.ast.elements;
    if (tree.fullStructInit(buffer, node)) |init| return init.ast.fields;
    return &.{};
}

fn initWhat(tree: *const Ast, node: Node.Index) []const u8 {
    return switch (tree.nodeTag(node)) {
        .array_init_dot_two, .array_init_dot_two_comma, .array_init_dot, .array_init_dot_comma => "anonymous array",
        .struct_init_dot_two, .struct_init_dot_two_comma, .struct_init_dot, .struct_init_dot_comma => "anonymous struct",
        .array_init_one, .array_init_one_comma, .array_init, .array_init_comma => "array literal",
        else => "struct literal",
    };
}

fn isBlock(tag: Node.Tag) bool {
    return switch (tag) {
        .block, .block_semicolon, .block_two, .block_two_semicolon => true,
        else => false,
    };
}

/// The body of `node` when it is a `for` or a `while`: what runs once a
/// turn.
/// Whether `node` may run what is in it more than once: a loop, or a
/// `switch` with a label to continue at.
fn isLoop(tree: *const Ast, node: Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .while_simple, .while_cont, .@"while", .for_simple, .@"for" => true,
        .@"switch", .switch_comma => tree.fullSwitch(node).?.label_token != null,
        else => false,
    };
}

fn loopBody(tree: *const Ast, node: Node.Index) ?Node.Index {
    if (tree.fullFor(node)) |full| return full.ast.then_expr;
    if (tree.fullWhile(node)) |full| return full.ast.then_expr;
    return null;
}

/// Whether `written`, a type as the file writes it, is one of std's lists
/// or maps: an `ArrayList`, a `MultiArrayList`, a `HashMap` or an
/// `ArrayHashMap` of any kind, or one named through its namespace
/// (`std.array_list.Aligned`, `std.array_hash_map.Auto`).
fn isStdContainer(written: []const u8) bool {
    const names = [_][]const u8{ "ArrayList", "HashMap", "array_list", "hash_map" };
    for (names) |name| if (std.mem.find(u8, written, name) != null) return true;
    return false;
}

/// The label a `break` names, if any.
fn breakLabel(tree: *const Ast, node: Node.Index) ?[]const u8 {
    const label = tree.nodeData(node).opt_token_and_opt_node[0].unwrap() orelse return null;
    return tree.tokenSlice(label);
}

fn blockLabel(tree: *const Ast, block: Node.Index) ?[]const u8 {
    const lbrace = tree.nodeMainToken(block);
    if (lbrace < 2 or tree.tokenTag(lbrace - 1) != .colon or tree.tokenTag(lbrace - 2) != .identifier) return null;
    return tree.tokenSlice(lbrace - 2);
}

/// A type only comptime has: `type`, `comptime_int`, `comptime_float`, a
/// function's own type (`fn (u64) u64`, #561), or a pointer, slice, array,
/// optional or error union of one, by itself or by a name the file gives
/// it. A pointer to a function (`*const fn (u64) u64`) is not: it is an
/// address, which run time has. A parameter or local of one is comptime
/// whether or not it says so, and a function returning one runs only at
/// compile time.
fn isComptimeType(t: Types, type_expr: Node.Index, depth: u8) bool {
    const tree = t.tree;
    if (depth > 8) return false;
    return switch (tree.nodeTag(type_expr)) {
        .identifier => {
            const name = tree.tokenSlice(tree.nodeMainToken(type_expr));
            if (std.mem.eql(u8, name, "type") or std.mem.eql(u8, name, "comptime_int") or std.mem.eql(u8, name, "comptime_float")) return true;
            return isComptimeType(t, t.declaredValue(type_expr) orelse return false, depth + 1);
        },
        .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => true,
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => {
            const child = tree.fullPtrType(type_expr).?.ast.child_type;
            return !isFunctionType(t, child, depth + 1) and isComptimeType(t, child, depth + 1);
        },
        .array_type, .array_type_sentinel => isComptimeType(t, tree.fullArrayType(type_expr).?.ast.elem_type, depth + 1),
        .optional_type => isComptimeType(t, tree.nodeData(type_expr).node, depth + 1),
        .error_union => isComptimeType(t, tree.nodeData(type_expr).node_and_node[1], depth + 1),
        .grouped_expression => isComptimeType(t, tree.nodeData(type_expr).node_and_token[0], depth + 1),
        else => false,
    };
}

/// A function's own type, `fn (u64) u64`, or a name the file gives one.
fn isFunctionType(t: Types, type_expr: Node.Index, depth: u8) bool {
    if (depth > 8) return false;
    return switch (t.tree.nodeTag(type_expr)) {
        .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => true,
        .grouped_expression => isFunctionType(t, t.tree.nodeData(type_expr).node_and_token[0], depth + 1),
        .identifier => isFunctionType(t, t.declaredValue(type_expr) orelse return false, depth + 1),
        else => false,
    };
}

fn storageOfType(tree: *const Ast, type_expr: Node.Index) Storage {
    return switch (tree.nodeTag(type_expr)) {
        .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => .pointer,
        .optional_type => switch (tree.nodeTag(tree.nodeData(type_expr).node)) {
            .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range => .pointer,
            else => .value,
        },
        .array_type, .array_type_sentinel => .array,
        .identifier, .field_access, .call_one, .call_one_comma, .call, .call_comma => .value,
        .builtin_call_two, .builtin_call_two_comma => .value,
        else => .unknown,
    };
}

fn typeOfLocal(tree: *const Ast, type_node: Node.OptionalIndex, init_node: Node.OptionalIndex) Node.OptionalIndex {
    if (type_node != .none) return type_node;
    const init = init_node.unwrap() orelse return .none;
    var buffer: [2]Node.Index = undefined;
    if (tree.fullStructInit(&buffer, init)) |struct_init| return struct_init.ast.type_expr;
    if (tree.fullArrayInit(&buffer, init)) |array_init| return array_init.ast.type_expr;
    return .none;
}

/// The index of the parameter of `proto` that `node` names, when it points
/// at one value, and what it points at.
fn pointerParam(tree: *const Ast, proto: Ast.full.FnProto, node: Node.Index) ?struct { u32, Node.Index } {
    if (tree.nodeTag(node) != .identifier) return null;
    const name = tree.tokenSlice(tree.nodeMainToken(node));
    var params = proto.iterate(tree);
    var index: u32 = 0;
    while (params.next()) |param| : (index += 1) {
        const name_token = param.name_token orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(name_token), name)) continue;
        const pointed = pointee(tree, param.type_expr orelse return null) orelse return null;
        return .{ index, pointed };
    }
    return null;
}

/// The index of the parameter of `proto` that `node` names, when it is a
/// slice or a many-item pointer (`bytes: []const u8`, `p: [*]u8`), whose
/// slices point where the caller's argument does.
fn sliceParam(tree: *const Ast, proto: Ast.full.FnProto, node: Node.Index) ?u32 {
    if (tree.nodeTag(node) != .identifier) return null;
    const name = tree.tokenSlice(tree.nodeMainToken(node));
    var params = proto.iterate(tree);
    var index: u32 = 0;
    while (params.next()) |param| : (index += 1) {
        const name_token = param.name_token orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(name_token), name)) continue;
        const ptr = tree.fullPtrType(param.type_expr orelse return null) orelse return null;
        return switch (ptr.size) {
            .slice, .many => index,
            .one, .c => null,
        };
    }
    return null;
}

/// The parameter of `proto` that `value` is a slice of, when its slices
/// point where the caller's argument does: a slice or a many-item pointer
/// (`bytes[1..]`), or a pointer to one value (`p[0..n]` of
/// `p: *const [N]u8`). Not an array held by value, whose slices point into
/// the callee's own copy.
fn slicedParam(tree: *const Ast, proto: Ast.full.FnProto, value: Node.Index) ?u32 {
    var v = value;
    while (tree.nodeTag(v) == .grouped_expression) v = tree.nodeData(v).node_and_token[0];
    const full = tree.fullSlice(v) orelse return null;
    var sliced = full.ast.sliced;
    while (tree.nodeTag(sliced) == .grouped_expression) sliced = tree.nodeData(sliced).node_and_token[0];
    if (sliceParam(tree, proto, sliced)) |param| return param;
    const param, _ = pointerParam(tree, proto, sliced) orelse return null;
    return param;
}

/// The index of the parameter of `proto` named `name`, of the first
/// `Carried.bit_length`.
fn paramIndex(tree: *const Ast, proto: Ast.full.FnProto, name: []const u8) ?usize {
    var params = proto.iterate(tree);
    var index: usize = 0;
    while (params.next()) |param| : (index += 1) {
        if (index == Carried.bit_length) return null;
        const name_token = param.name_token orelse continue;
        if (std.mem.eql(u8, tree.tokenSlice(name_token), name)) return index;
    }
    return null;
}

/// Appends what `body`, a function's, stores in one of `locals`: to
/// `whole`, a declaration's initializer and the value of an assignment to
/// the local; to `into`, the value of an assignment to a field or element
/// of it, or to what it points at (`p.* = v`). Not in the functions and
/// types declared in it.
fn storedIn(gpa: Allocator, tree: *const Ast, body: Node.Index, locals: []const []const u8, whole: *std.ArrayList(Node.Index), into: *std.ArrayList(Node.Index)) Allocator.Error!void {
    var stack: std.ArrayList(Node.Index) = .empty;
    try children.append(gpa, tree, body, &stack);
    while (stack.pop()) |node| {
        var buffer: [2]Node.Index = undefined;
        if (tree.nodeTag(node) == .fn_decl or tree.fullContainerDecl(&buffer, node) != null) continue;
        if (tree.fullVarDecl(node)) |decl| {
            if (isOneOf(tree.tokenSlice(decl.ast.mut_token + 1), locals)) {
                if (decl.ast.init_node.unwrap()) |init| try whole.append(gpa, init);
            }
        } else if (tree.nodeTag(node) == .assign) {
            const target, const value = tree.nodeData(node).node_and_node;
            const root, _ = rootOf(tree, target);
            if (tree.nodeTag(root) == .identifier and isOneOf(tree.tokenSlice(tree.nodeMainToken(root)), locals)) {
                try (if (root == target) whole else into).append(gpa, value);
            }
        }
        try children.append(gpa, tree, node, &stack);
    }
}

/// A field of a struct initializer, or a store to one: its name and value.
const FieldValue = struct { name: []const u8, value: Node.Index };

/// Appends the fields `node`, a struct initializer, gives values.
fn initFields(gpa: Allocator, tree: *const Ast, node: Node.Index, out: *std.ArrayList(FieldValue)) Allocator.Error!void {
    var buffer: [2]Node.Index = undefined;
    const init = tree.fullStructInit(&buffer, node) orelse return;
    // A field's value follows its `.name =`.
    for (init.ast.fields) |value| try out.append(gpa, .{ .name = tree.tokenSlice(tree.firstToken(value) - 2), .value = value });
}

/// Appends the fields `body`, a function's, gives one of `locals`: in a
/// struct initializer it declares it with, or stores to
/// (`head.headers = v`). Not in the functions and types declared in it.
fn fieldsStored(gpa: Allocator, tree: *const Ast, body: Node.Index, locals: []const []const u8, out: *std.ArrayList(FieldValue)) Allocator.Error!void {
    var stack: std.ArrayList(Node.Index) = .empty;
    try children.append(gpa, tree, body, &stack);
    while (stack.pop()) |node| {
        var buffer: [2]Node.Index = undefined;
        if (tree.nodeTag(node) == .fn_decl or tree.fullContainerDecl(&buffer, node) != null) continue;
        if (tree.fullVarDecl(node)) |decl| {
            if (isOneOf(tree.tokenSlice(decl.ast.mut_token + 1), locals)) {
                if (decl.ast.init_node.unwrap()) |init| if (isInit(tree.nodeTag(init))) try initFields(gpa, tree, init, out);
            }
        } else if (tree.nodeTag(node) == .assign) {
            if (fieldAssigned(tree, node, locals)) |f| try out.append(gpa, f);
        }
        try children.append(gpa, tree, node, &stack);
    }
}

/// The field `node`, an assignment, stores to, when it is one of a local
/// among `locals` (`head.headers = v`).
fn fieldAssigned(tree: *const Ast, node: Node.Index, locals: []const []const u8) ?FieldValue {
    const target, const value = tree.nodeData(node).node_and_node;
    if (tree.nodeTag(target) != .field_access) return null;
    const holder, const field = tree.nodeData(target).node_and_token;
    if (tree.nodeTag(holder) != .identifier or !isOneOf(tree.tokenSlice(tree.nodeMainToken(holder)), locals)) return null;
    return .{ .name = tree.tokenSlice(field), .value = value };
}

fn isOneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, n, name)) return true;
    return false;
}

/// The name at the root of a place, `self` of `self.items[i].*`, or of a
/// loop's input, `self` of `&self.buf` or `self.items[1..]`, and whether a
/// field is reached on the way.
fn rootOf(tree: *const Ast, node: Node.Index) struct { Node.Index, bool } {
    var root = node;
    var through_field = false;
    while (true) switch (tree.nodeTag(root)) {
        .field_access => {
            through_field = true;
            root = tree.nodeData(root).node_and_token[0];
        },
        .array_access => root = tree.nodeData(root).node_and_node[0],
        .deref, .address_of => root = tree.nodeData(root).node,
        .unwrap_optional, .grouped_expression => root = tree.nodeData(root).node_and_token[0],
        .slice_open, .slice, .slice_sentinel => root = tree.fullSlice(root).?.ast.sliced,
        else => return .{ root, through_field },
    };
}

/// Appends the value of every `return` in `node`, a function's body, but
/// not of the functions and types declared in it.
fn returnValues(gpa: Allocator, tree: *const Ast, node: Node.Index, out: *std.ArrayList(Node.Index)) Allocator.Error!void {
    var nodes: std.ArrayList(Node.Index) = .empty;
    try children.append(gpa, tree, node, &nodes);
    for (nodes.items) |child| {
        var buffer: [2]Node.Index = undefined;
        if (tree.nodeTag(child) == .fn_decl or tree.fullContainerDecl(&buffer, child) != null) continue;
        if (tree.nodeTag(child) == .@"return") {
            if (tree.nodeData(child).opt_node.unwrap()) |value| try out.append(gpa, value);
        }
        try returnValues(gpa, tree, child, out);
    }
}

fn storageOfLocal(tree: *const Ast, type_node: Node.OptionalIndex, init_node: Node.OptionalIndex) Storage {
    if (type_node.unwrap()) |t| return storageOfType(tree, t);
    const init = init_node.unwrap() orelse return .unknown;
    return switch (tree.nodeTag(init)) {
        .array_init_one, .array_init_one_comma, .array_init, .array_init_comma => .array,
        .array_init_dot_two,
        .array_init_dot_two_comma,
        .array_init_dot,
        .array_init_dot_comma,
        .struct_init_one,
        .struct_init_one_comma,
        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        .struct_init,
        .struct_init_comma,
        => .value,
        .address_of, .slice_open, .slice, .slice_sentinel, .string_literal, .multiline_string_literal => .pointer,
        else => .unknown,
    };
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col what -> function through sink`, in source order.
fn expectEscapes(source: [:0]const u8, expected: []const u8) !void {
    // Twice: a name found by walking the scope, as in all code but the
    // longest, and by its number from the first binding on (#423).
    try expectEscapesWalking(source, expected, walked_scope);
    try expectEscapesWalking(source, expected, 0);
}

fn expectEscapesWalking(source: [:0]const u8, expected: []const u8, walked: usize) !void {
    const found = try escapesWalking(std.testing.allocator, source, walked);
    defer std.testing.allocator.free(found);
    try expect.findings(@src(), expected, found);
}

/// The findings of `source` as `expectEscapes` compares them, with a
/// scope walked for a name up to `walked` bindings.
fn escapesWalking(gpa: Allocator, source: [:0]const u8, walked: usize) ![]u8 {
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try checkWalking(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings, walked);
    std.mem.sort(Finding, findings.items, {}, Finding.before);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(tree.source, finding.offset);
        const e = finding.detail.escape;
        if (e.sink == .block_local) {
            try out.writer.print("{d}:{d} {s} -> a block in {s} through local '{s}'\n", .{ loc.line + 1, loc.column + 1, e.what, e.function, e.local });
        } else if (e.sink == .branch_local) {
            try out.writer.print("{d}:{d} {s} -> an if in {s} through local '{s}'\n", .{ loc.line + 1, loc.column + 1, e.what, e.function, e.local });
        } else if (e.sink == .outer_local) {
            try out.writer.print("{d}:{d} {s} -> a loop in {s} through local '{s}'\n", .{ loc.line + 1, loc.column + 1, e.what, e.function, e.local });
        } else if (e.sink == .container) {
            try out.writer.print("{d}:{d} {s} -> kept by {s}, lent by {s}{s}\n", .{ loc.line + 1, loc.column + 1, e.what, e.via, e.lender, if (e.frees) ", freed" else "" });
        } else {
            try out.writer.print("{d}:{d} {s} -> {s} through {s}\n", .{ loc.line + 1, loc.column + 1, e.what, e.function, e.sink.text() });
        }
    }
    return out.toOwnedSlice();
}

test "a scope too long to walk: a name found by its number names what the walk finds (#423)" {
    const gpa = std.testing.allocator;
    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    const w = &source.writer;
    // An escape while the scope is short, 300 locals that take it past
    // what is walked, a block that declares two of the names again (it
    // parses, which is all a file must do) and ends, a capture, and
    // escapes after each. Then a function whose scope starts anew.
    try w.writeAll("fn long(n: u8, items: []const [4]u8) []const u8 {\n");
    try w.writeAll("    var first: [4]u8 = .{ n, n, n, n };\n    if (n == 0) return &first;\n");
    for (0..300) |i| try w.print("    var s{d}: [1]u8 = .{{n}};\n", .{i});
    try w.writeAll("    {\n        var first: [2]u8 = .{ n, n };\n        var s7: [3]u8 = .{ n, n, n };\n");
    try w.writeAll("        if (n == 1) return &first;\n        if (n == 2) return &s7;\n    }\n");
    try w.writeAll("    for (items) |s8| if (n == 3) return &s8;\n");
    for (0..300) |i| try w.print("    if (n == {d}) return &s{d};\n", .{ i + 4, i });
    try w.writeAll("    return &first;\n}\n");
    try w.writeAll("fn short(n: u8) []const u8 { var s0: [1]u8 = .{n}; var first: u8 = n; _ = &first; return &s0; }\n");
    const text = try source.toOwnedSliceSentinel(0);
    defer gpa.free(text);

    const walked = try escapesWalking(gpa, text, std.math.maxInt(usize));
    defer gpa.free(walked);
    try std.testing.expectEqual(306, std.mem.count(u8, walked, "\n"));
    try std.testing.expect(std.mem.find(u8, walked, "address of local 's299' -> long through return") != null);
    // Numbered from the first binding, and from the 129th, in the middle
    // of the function.
    for ([_]usize{ 0, walked_scope }) |up_to| {
        const numbered = try escapesWalking(gpa, text, up_to);
        defer gpa.free(numbered);
        try std.testing.expectEqualStrings(walked, numbered);
    }
}

test "the measured shapes Zig 0.17.0 compiles without a diagnostic" {
    try expectEscapes(
        \\const Scope = enum { monitoring, fn url(s: Scope) []const u8 { _ = s; return "u"; } };
        \\fn a(scope: Scope) []const []const u8 { return &.{scope.url()}; }
        \\fn b() []const []const u8 { return &.{Scope.monitoring.url()}; }
        \\fn c(n: u8) []const u8 { var buf: [4]u8 = .{ 1, 2, 3, n }; return buf[0..2]; }
        \\fn d(n: u8) []const u8 { var x: u8 = n; return (&x)[0..1]; }
        \\fn e(n: u8) []const u8 { const arr = [_]u8{ n, n }; return &arr; }
        \\fn f(n: u8) []const u8 { return &[_]u8{ n, n }; }
        \\fn g(n: u8) []const u8 { return &.{ n, n }; }
        \\fn h(n: u8) []const u8 { return (&n)[0..1]; }
        \\fn i(n: u8) []const u8 { var buf: [4]u8 = .{ 1, 2, 3, n }; return &buf; }
    ,
        \\2:48 anonymous array -> a through return
        \\3:36 anonymous array -> b through return
        \\4:67 slice of local 'buf' -> c through return
        \\5:49 address of local 'x' -> d through return
        \\6:60 address of local 'arr' -> e through return
        \\7:33 array literal -> f through return
        \\8:33 anonymous array -> g through return
        \\9:34 address of parameter 'n' -> h through return
        \\10:67 address of local 'buf' -> i through return
        \\
    );
}

test "comptime-known memory is static and not reported" {
    try expectEscapes(
        \\const Scope = enum { monitoring, fn url(s: Scope) []const u8 { _ = s; return "u"; } };
        \\const kept = [_][]const u8{Scope.monitoring.url()};
        \\fn literal() []const []const u8 { return &.{"u"}; }
        \\fn constant() []const []const u8 { return &kept; }
        \\fn forced() []const []const u8 { return &.{comptime Scope.monitoring.url()}; }
        \\fn empty() []const u8 { return &.{}; }
        \\fn enums() []const Scope { return &.{ .monitoring, .monitoring }; }
        \\fn bytes() []const u8 { return &.{ 0x30, 'a', 1 + 2 }; }
        \\fn param(comptime n: u8) []const u8 { return &.{n}; }
        \\fn types(T: type) []const usize { return &.{ @sizeOf(T), @alignOf(T) }; }
        \\fn local() []const u8 { const n = 4; return &.{ n, n }; }
        \\fn sliced(comptime s: []const u8) []const u8 { const copy = s[0..s.len].*; return &copy; }
        \\fn chosen() []const u8 { return &.{switch (@import("builtin").os.tag) { .linux => 1, else => 2 }}; }
        \\inline fn twice(comptime n: u8) [2]u8 { return .{ n, n }; }
        \\fn inlined() []const u8 { return &twice(3); }
        \\fn printed(comptime n: u8) []const []const u8 { return &.{@import("std").fmt.comptimePrint("{d}", .{n})}; }
        \\fn max() []const u8 { return &.{@import("std").math.maxInt(u8)}; }
    , "");
}

test "the real bug, and the same escape through every expression that yields a value" {
    try expectEscapes(
        \\const Scope = enum { monitoring, logging, fn url(s: Scope) []const u8 { _ = s; return "u"; } };
        \\fn scopesFor(scope: Scope, asked: []const []const u8) []const []const u8 {
        \\    return if (scope == .monitoring) &.{Scope.monitoring.url()} else asked;
        \\}
        \\fn viaSwitch(s: Scope, asked: []const []const u8) []const []const u8 {
        \\    return switch (s) { .monitoring => &.{s.url()}, .logging => asked };
        \\}
        \\fn viaOrelse(o: ?[]const []const u8, s: Scope) []const []const u8 { return o orelse &.{s.url()}; }
        \\fn viaCatch(e: anyerror![]const []const u8, s: Scope) []const []const u8 { return e catch &.{s.url()}; }
        \\fn viaTry(e: anyerror![]const []const u8, s: Scope) ![]const []const u8 { _ = try e; return &.{s.url()}; }
        \\fn viaBlock(s: Scope) []const []const u8 { return blk: { if (s == .logging) break :blk &.{}; break :blk &.{s.url()}; }; }
        \\fn viaAlias(s: Scope) []const []const u8 { const x = &.{s.url()}; return x; }
        \\fn viaVar(s: Scope, asked: []const []const u8) []const []const u8 {
        \\    var result = asked;
        \\    if (s == .logging) result = &.{s.url()};
        \\    return result;
        \\}
        \\fn viaCast(s: Scope) []const []const u8 { return @as([]const []const u8, &.{s.url()}); }
        \\fn viaStruct(s: Scope) struct { items: []const []const u8 } { return .{ .items = &.{s.url()} }; }
    ,
        \\3:38 anonymous array -> scopesFor through return
        \\6:40 anonymous array -> viaSwitch through return
        \\8:85 anonymous array -> viaOrelse through return
        \\9:91 anonymous array -> viaCatch through return
        \\10:93 anonymous array -> viaTry through return
        \\11:105 anonymous array -> viaBlock through return
        \\12:54 anonymous array -> viaAlias through return
        \\15:33 anonymous array -> viaVar through return
        \\18:74 anonymous array -> viaCast through return
        \\19:82 anonymous array -> viaStruct through return
        \\
    );
}

test "an element or field of a local made with an initializer (#59)" {
    try expectEscapes(
        \\const C = struct { start: usize, end: usize };
        \\fn element(n: usize) []const C { const whole = [_][]const C{ &.{}, &.{.{ .start = 0, .end = n }} }; return whole[1]; }
        \\fn picked(n: usize, some: bool) struct { c: []const C } { const whole = [_][]const C{ &.{}, &.{.{ .start = 0, .end = n }} }; return .{ .c = whole[@intFromBool(some)] }; }
        \\fn field(n: usize) []const C { const s = .{ .all = &[_]C{.{ .start = 0, .end = n }}, .none = &[_]C{} }; return s.all; }
        \\fn aliased(n: usize) []const C { const whole = [_][]const C{ &.{}, &.{.{ .start = 0, .end = n }} }; const one = whole[1]; return one; }
        \\fn stored(n: usize, out: *[]const C) void { const whole = [_][]const C{&.{.{ .start = 0, .end = n }}}; out.* = whole[0]; }
        \\fn ofLocal(n: usize) *const usize { var x = n; const ptrs = [_]*const usize{&x}; return ptrs[0]; }
        \\fn static(n: usize) []const C { const whole = [_][]const C{ &.{}, &.{.{ .start = 0, .end = n }} }; return whole[0]; }
        \\fn values(n: usize) usize { const pair = [_]usize{ n, n + 1 }; return pair[1]; }
        \\fn fromParam(items: []const C) []const C { const whole = [_][]const C{ items, items[1..] }; return whole[1]; }
        \\fn literal() []const u8 { const names = [_][]const u8{ "a", "b" }; return names[1]; }
        \\fn otherField(n: usize, keep: []const C) []const C { const s = .{ .all = &[_]C{.{ .start = 0, .end = n }}, .kept = keep }; _ = s.all.len; return s.kept; }
    ,
        \\2:68 anonymous array -> element through return
        \\3:93 anonymous array -> picked through return
        \\4:52 array literal -> field through return
        \\5:68 anonymous array -> aliased through return
        \\6:72 anonymous array -> stored through out param
        \\7:77 address of local 'x' -> ofLocal through return
        \\
    );
}

test "stores: a temporary is reported, a named local or a store a defer undoes is not" {
    try expectEscapes(
        \\var global: []const u8 = &.{};
        \\const Holder = struct {
        \\    items: []const u8,
        \\    current: ?*const u8 = null,
        \\    fn set(self: *Holder, n: u8) void { self.items = &.{n}; }
        \\    fn out(dest: *[]const u8, n: u8) void { dest.* = &.{n}; }
        \\    fn named(self: *Holder, n: u8) void { self.current = &n; }
        \\    fn scoped(self: *Holder, n: u8) void { self.items = &.{n}; defer self.items = &.{}; }
        \\    fn scopedBlock(self: *Holder, n: u8) void { self.items = &.{n}; defer { self.items = &.{}; } }
        \\};
        \\fn toGlobal(n: u8) void { global = &.{n}; }
        \\fn discard(n: u8) void { _ = &.{n}; }
    ,
        \\5:54 anonymous array -> set through field
        \\6:54 anonymous array -> out through out param
        \\11:36 anonymous array -> toGlobal through global
        \\
    );
}

test "parameters, captures and fields" {
    try expectEscapes(
        \\const S = struct {
        \\    buf: [4]u8,
        \\    inner: *S,
        \\    fn byValue(self: S) []const u8 { return &self.buf; }
        \\    fn byPointer(self: *const S) []const u8 { return &self.buf; }
        \\    fn throughPointerField(self: S) []const u8 { return &self.inner.buf; }
        \\};
        \\fn capture(o: ?u8) []const u8 { if (o) |v| return (&v)[0..1]; return &.{}; }
        \\fn pointerCapture(o: *?[4]u8) []const u8 { if (o.*) |*v| return v; return &.{}; }
        \\fn inlined() []const u8 { inline for (.{ 1, 2 }) |v| return &.{v}; }
        \\fn element(n: u8) *const u8 { const arr = [_]u8{ n, n }; return &arr[0]; }
    ,
        \\4:45 address of a field of parameter 'self' -> byValue through return
        \\8:52 address of capture 'v' -> capture through return
        \\11:65 address of an element of local 'arr' -> element through return
        \\
    );
}

test "calls: a temporary result is reported, reading a slice in the same function is not" {
    try expectEscapes(
        \\const Key = struct { b: [4]u8, fn toBytes(k: Key) [4]u8 { return k.b; } };
        \\fn rawOf(k: *const Key) []const u8 { return &k.toBytes(); }
        \\fn readTopics(n: u8) bool { const s: []const u8 = &.{n}; return eql(s, "a"); }
        \\fn passed(n: u8) bool { return eql(&.{n}, "a"); }
        \\fn eql(a: []const u8, b: []const u8) bool { return a.len == b.len; }
    ,
        \\2:45 result of a call -> rawOf through return
        \\
    );
}

test "a function returning a type only comptime has runs only at compile time" {
    try expectEscapes(
        \\fn reversed(comptime ts: []const type) []const type { var a: [ts.len]type = ts[0..ts.len].*; const f = a; return &f; }
        \\fn widths(ts: []const type) []const comptime_int { var a: [ts.len]comptime_int = undefined; const f = a; return &f; }
        \\fn first(comptime n: usize) ?*const [n]type { var a: [n]type = undefined; return &a; }
        \\fn named(comptime n: usize) anyerror![n]type { var a: [n]type = undefined; return a; }
        \\fn sizes(comptime ts: []const type) []const usize { var a: [ts.len]usize = undefined; const f = a; return &f; }
    ,
        \\5:107 address of local 'f' -> sizes through return
        \\
    );
}

test "a function's own type is one only comptime has, and a pointer to a function is not (#561)" {
    try expectEscapes(
        \\var arms: [8]*const fn (u64) u64 = undefined;
        \\var one: *const fn (u64) u64 = undefined;
        \\const Fn = fn (u64) u64;
        \\const Named = Fn;
        \\fn arm(comptime k: u64) fn (u64) u64 { return struct { fn f(x: u64) u64 { return x +% k; } }.f; }
        \\fn named(comptime k: u64) Named { return arm(k); }
        \\fn tried(comptime k: u64) error{Zero}!fn (u64) callconv(.c) u64 { return if (k == 0) error.Zero else other(k); }
        \\fn double(k: u64) u64 { return k * 2; }
        \\fn set() void { inline for (0..8) |k| arms[k] = &arm(k); one = &named(4); one = &arm(double(3)); one = &(arm(3)); }
        \\fn local() *const fn (u64) u64 { const f = arm(double(3)); const g: Named = f; return if (one == &f) &f else &g; }
        \\fn pointerTo(f: fn (u64) u64) *const fn (u64) u64 { return &f; }
        \\fn namedTo(f: Named) *const Named { return &f; }
        // A pointer to a function is a value run time has: what is returned is a temporary, and so is where it is held.
        \\fn pick(k: u64) *const fn (u64) u64 { return arms[k]; }
        \\fn picked(k: u64) *const Named { return arms[k]; }
        \\const Pointer = *const (Fn);
        \\fn byName(k: u64) Pointer { return arms[k]; }
        \\var held: *const Pointer = undefined;
        \\fn keep(k: u64) void { held = &pick(k); held = &picked(k); held = &byName(k); }
        \\fn holds(f: Pointer) *const Pointer { return &f; }
        // One of two functions of a name, the other's result a value.
        \\const Other = struct { fn make(k: u64) u64 { return k; } };
        \\fn make(comptime k: u64) fn (u64) u64 { return arm(k); }
        \\var number: *const u64 = undefined;
        \\fn both(k: u64) void { number = &Other.make(k); }
        // Names that go round are no type.
        \\const Round = Around;
        \\const Around = Round;
        \\fn round(k: u64) Round { return k; }
        \\fn around() void { number = &round(1); }
    ,
        \\18:31 result of a call -> keep through global
        \\18:48 result of a call -> keep through global
        \\18:67 result of a call -> keep through global
        \\19:46 address of parameter 'f' -> holds through return
        \\23:33 result of a call -> both through global
        \\27:29 result of a call -> around through global
        \\
    );
}

test "a function the file only calls at compile time is not checked" {
    try expectEscapes(
        \\const entries: []const u8 = entriesArray();
        \\fn entriesArray() []const u8 { var a: [2]u8 = .{ 1, 2 }; a[0] = 3; const f = a; return &f; }
        \\fn fixture(n: u8) []const u8 { return &.{n}; }
        \\test { _ = comptime fixture(1); }
        \\fn describe(n: u8) []const u8 { var out: [1]u8 = .{n}; return out[0..1]; }
        \\fn generate() []const u8 { return describe(3); }
        \\pub const completions = comptimeGenerate();
        \\fn comptimeGenerate() []const u8 { comptime { return generate(); } }
        \\pub fn alphabet() []const u8 { var count = 0; count += 1; var a: [count]u8 = undefined; a[0] = 'a'; const r = a; return &r; }
        \\pub const sigs = blk: { var arr: [1][]const u8 = undefined; arr[0] = derive(7); break :blk arr; };
        \\fn derive(n: u8) []const u8 { return &.{n}; }
    , "");
}

test "a function called at run time, named, exported, or never called in the file is checked" {
    try expectEscapes(
        \\fn leak(n: u8) []const u8 { return &.{n}; }
        \\fn use(n: u8) usize { return leak(n).len; }
        \\fn mixed(n: u8) []const u8 { return &.{n}; }
        \\const m = mixed(1);
        \\fn run(n: u8) usize { return mixed(n).len; }
        \\fn pointed(n: u8) []const u8 { return &.{n}; }
        \\const fp = &pointed;
        \\pub fn api(n: u8) []const u8 { return &.{n}; }
        \\export fn exported(n: u8) [*]const u8 { return &[_]u8{n}; }
        \\const e = exported(1);
        \\fn counted(n: u8) []const u8 { comptime var count = 0; count += 1; return &.{n}; }
    ,
        \\1:36 anonymous array -> leak through return
        \\3:37 anonymous array -> mixed through return
        \\6:39 anonymous array -> pointed through return
        \\8:39 anonymous array -> api through return
        \\9:48 array literal -> exported through return
        \\11:75 anonymous array -> counted through return
        \\
    );
}

test "a parameter or local of a type only comptime has is comptime" {
    try expectEscapes(
        \\const other = @import("other.zig");
        \\fn fromParam(ts: []const type) []const usize { return &.{ts.len}; }
        \\fn fromLocal() []const usize { const ts: [2]type = other.pair(); return &.{ts.len}; }
        \\fn fromRuntime() []const usize { const n: usize = other.count(); return &.{n}; }
    ,
        \\4:73 anonymous array -> fromRuntime through return
        \\
    );
}

test "the storage hint names the comptime fix in a function with a comptime parameter" {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa,
        \\fn table(comptime T: type) []const usize { var a: [1]usize = undefined; a[0] = @sizeOf(T); const f = a; return &f; }
        \\fn typed(T: type, n: u8) []const u8 { _ = T; var a: [1]u8 = undefined; a[0] = n; const f = a; return &f; }
        \\fn runtime(n: usize) []const usize { var a: [1]usize = undefined; a[0] = n; const f = a; return &f; }
        \\fn literal(comptime n: u8, m: u8) []const u8 { return &.{ n, m }; }
    , .{});
    defer tree.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    std.mem.sort(Finding, findings.items, {}, Finding.before);
    const expected = [_][]const u8{ hint_storage_comptime, hint_storage_comptime, hint_storage, hint_literal };
    try std.testing.expectEqual(expected.len, findings.items.len);
    for (expected, findings.items) |hint, finding| try std.testing.expectEqualStrings(hint, finding.hint);
}

test "through a std call that returns a view of an argument" {
    try expectEscapes(
        \\const std = @import("std");
        \\const fmt = std.fmt;
        \\fn label(id: u32) []const u8 { var buf: [32]u8 = undefined; return std.fmt.bufPrint(&buf, "{d}", .{id}) catch unreachable; }
        \\fn aliased(id: u32) ![]const u8 { var buf: [32]u8 = undefined; return try fmt.bufPrint(&buf, "{d}", .{id}); }
        \\fn viaLocal(id: u32) []const u8 { var buf: [32]u8 = undefined; const s = std.fmt.bufPrint(&buf, "{d}", .{id}) catch unreachable; return s; }
        \\fn stored(h: *H, id: u32) void { var buf: [32]u8 = undefined; h.s = std.fmt.bufPrint(&buf, "{d}", .{id}) catch unreachable; }
        \\fn method(t: Text, n: u8) []const u8 { var buf: [4]u8 = .{ n, n, n, n }; return t.trim(u8, &buf, " "); }
        \\fn ofParameter(s: []const u8) []const u8 { return std.mem.trim(u8, s, " "); }
        \\fn memPrint(id: u32) []const u8 { var buf: [32]u8 = undefined; return std.mem.print(&buf, "{d}", .{id}) catch unreachable; }
        \\fn memSentinel(id: u32) [:0]const u8 { var buf: [32]u8 = undefined; return mem.printSentinel(&buf, "{d}", .{id}, 0) catch unreachable; }
        \\fn bare(id: u32) []const u8 { var buf: [32]u8 = undefined; return print(&buf, id); }
    ,
        \\3:85 address of local 'buf' -> label through return
        \\4:88 address of local 'buf' -> aliased through return
        \\5:91 address of local 'buf' -> viaLocal through return
        \\9:85 address of local 'buf' -> memPrint through return
        \\10:94 address of local 'buf' -> memSentinel through return
        \\
    );
}

test "memory from an allocator over a local buffer (#196)" {
    try expectEscapes(
        \\const std = @import("std");
        \\const heap = std.heap;
        \\fn printed(n: u32) ![]u8 { var buf: [64]u8 = undefined; var fba: heap.FixedBufferAllocator = .init(&buf); return std.fmt.allocPrint(fba.allocator(), "{d}", .{n}); }
        \\fn first(gpa: A, s: []const u8) ![]u8 { var buf: [64]u8 = undefined; var b = heap.BufferFirstAllocator.init(&buf, gpa); return b.allocator().dupe(u8, s); }
        \\fn stored(h: *H) !void { var buf: [64]u8 = undefined; var fba: heap.FixedBufferAllocator = .init(&buf); h.items = try fba.allocator().alloc(u32, 8); }
        \\fn local(s: []const u8) ![]u8 { var buf: [64]u8 = undefined; var fba: heap.FixedBufferAllocator = .init(&buf); const a = fba.allocator(); return a.dupe(u8, s); }
        \\fn arena(gpa: A) ![]u8 { var buf: [64]u8 = undefined; var b: heap.BufferFirstAllocator = .init(&buf, gpa); var ar = heap.ArenaAllocator.init(b.allocator()); return ar.allocator().alloc(u8, 4); }
        \\fn owned(list: *L) ![]u8 { var buf: [64]u8 = undefined; var fba: heap.FixedBufferAllocator = .init(&buf); return list.toOwnedSlice(fba.allocator()); }
        \\fn whole() heap.FixedBufferAllocator { var buf: [64]u8 = undefined; const fba: heap.FixedBufferAllocator = .init(&buf); return fba; }
        \\fn dropped(n: u32) !usize { var buf: [64]u8 = undefined; var fba: heap.FixedBufferAllocator = .init(&buf); return (try std.fmt.allocPrint(fba.allocator(), "{d}", .{n})).len; }
        \\fn callers(buf: []u8, s: []const u8) ![]u8 { var fba: heap.FixedBufferAllocator = .init(buf); return fba.allocator().dupe(u8, s); }
        \\fn other(s: []const u8) ![]u8 { var buf: [64]u8 = undefined; var p: Pool = .init(&buf); return p.allocator().dupe(u8, s); }
        \\fn notStd(s: []const u8) ![]u8 { var buf: [64]u8 = undefined; var fba: heap.FixedBufferAllocator = .init(&buf); return log.allocPrint(fba.allocator(), s); }
        \\const Own = struct { fn toOwnedSlice(o: *Own, a: A) []const u8 { _ = o; _ = a; return "x"; } };
        \\fn own() []const u8 { var buf: [64]u8 = undefined; var fba: heap.FixedBufferAllocator = .init(&buf); var o: Own = .{}; return o.toOwnedSlice(fba.allocator()); }
    ,
        \\3:100 memory from an allocator over local 'buf' -> printed through return
        \\4:109 memory from an allocator over local 'buf' -> first through return
        \\5:98 memory from an allocator over local 'buf' -> stored through field
        \\6:105 memory from an allocator over local 'buf' -> local through return
        \\7:96 memory from an allocator over local 'buf' -> arena through return
        \\8:100 memory from an allocator over local 'buf' -> owned through return
        \\9:114 address of local 'buf' -> whole through return
        \\
    );
}

test "a file's own function is not taken for the std one of the same name" {
    try expectEscapes(
        \\fn sliceTo(a: *const [4]u8, end: u8) []const u8 { _ = a; _ = end; return "fixed"; }
        \\fn own(n: u8) []const u8 { var buf: [4]u8 = .{ n, n, n, n }; return sliceTo(&buf, 0); }
    , "");
}

test "an array field of a struct held by value, sliced or through the file's own view of it (#28)" {
    try expectEscapes(
        \\const Id = struct {
        \\    bytes: [8]u8 = undefined,
        \\    name: []const u8 = "",
        \\    len: u8 = 0,
        \\    const Self = @This();
        \\    fn slice(self: *const Id) []const u8 { return self.bytes[0..self.len]; }
        \\    fn whole(self: *const Self) []const u8 { return &self.bytes; }
        \\    fn label(self: *const Id) []const u8 { return self.name; }
        \\    fn copied(self: Id) []const u8 { return self.bytes[0..self.len]; }
        \\};
        \\const Other = struct { b: [2]u8, fn slice(self: *const Other) []const u8 { _ = self; return "x"; } };
        \\fn name(id: Id) []const u8 { return id.slice(); }
        \\fn direct(id: Id) []const u8 { return id.bytes[0..id.len]; }
        \\fn borrowed(id: *const Id) []const u8 { return id.slice(); }
        \\fn viaSelf(id: Id) []const u8 { return id.whole(); }
        \\fn local() []const u8 { var id: Id = .{}; return id.slice(); }
        \\fn typed(n: u8) []const u8 { const id = Id{ .len = n }; return id.bytes[0..]; }
        \\fn namespaced(id: Id) []const u8 { return Id.slice(&id); }
        \\fn throughPointer() []const u8 { var id: Id = .{}; const p: *const Id = &id; return p.slice(); }
        \\fn free(buf: *const [4]u8, n: usize) []const u8 { return buf[0..n]; }
        \\fn freeCall(n: u8) []const u8 { var buf: [4]u8 = .{ n, n, n, n }; return free(&buf, 2); }
        \\fn sliceField(id: Id) []const u8 { return id.name[0..]; }
        \\fn labelled(id: Id) []const u8 { return id.label(); }
        \\fn sameName(o: Other) []const u8 { return o.slice(); }
        \\fn elsewhere(o: @import("o.zig").Id) []const u8 { return o.bytes[0..]; }
    ,
        \\9:45 slice of a field of parameter 'self' -> copied through return
        \\12:37 address of parameter 'id' -> name through return
        \\13:39 slice of a field of parameter 'id' -> direct through return
        \\15:40 address of parameter 'id' -> viaSelf through return
        \\16:50 address of local 'id' -> local through return
        \\17:64 slice of a field of local 'id' -> typed through return
        \\18:52 address of parameter 'id' -> namespaced through return
        \\19:73 address of local 'id' -> throughPointer through return
        \\21:79 address of local 'buf' -> freeCall through return
        \\
    );
}

test "through a file's own function whose result holds a copy of an argument (#96)" {
    try expectEscapes(
        \\const Errors = struct { n: u32 = 0 };
        \\const Params = struct { errors: ?*const Errors = null };
        \\const Response = struct { state: *const Params };
        \\const Ctx = struct {
        \\    arena: Allocator,
        \\    fn render(ctx: *Ctx, params: Params) !Response { const p = try ctx.arena.create(Params); p.* = params; return .{ .state = p }; }
        \\};
        \\const Holder = struct { params: Params, len: usize = 0 };
        \\fn wrap(params: Params) Holder { return .{ .params = params }; }
        \\fn local(params: Params) Holder { const h = Holder{ .params = params }; return h; }
        \\fn field(params: Params) Holder { var h: Holder = undefined; h.params = params; return h; }
        \\fn method(ctx: *Ctx) !Response { var errs: Errors = .{ .n = 1 }; return ctx.render(.{ .errors = &errs }); }
        \\fn tried(ctx: *Ctx) !Response { var errs: Errors = .{}; return try ctx.render(.{ .errors = &errs }); }
        \\fn namespaced(ctx: *Ctx) !Response { var errs: Errors = .{}; return Ctx.render(ctx, .{ .errors = &errs }); }
        \\fn free() Holder { var errs: Errors = .{}; return wrap(.{ .errors = &errs }); }
        \\fn viaLocal() Holder { var errs: Errors = .{}; return local(.{ .errors = &errs }); }
        \\fn viaField() Holder { var errs: Errors = .{}; return field(.{ .errors = &errs }); }
        \\fn stored(out: *Holder, n: u32) void { out.* = wrap(.{ .errors = &.{ .n = n } }); }
    ,
        \\12:97 address of local 'errs' -> method through return
        \\13:92 address of local 'errs' -> tried through return
        \\14:98 address of local 'errs' -> namespaced through return
        \\15:69 address of local 'errs' -> free through return
        \\16:74 address of local 'errs' -> viaLocal through return
        \\17:74 address of local 'errs' -> viaField through return
        \\18:66 anonymous struct -> stored through out param
        \\
    );
}

test "not reported: an argument returned whole, a field read out of it, a receiver, nothing on the stack (#96)" {
    try expectEscapes(
        \\const Errors = struct { n: u32 = 0 };
        \\const Params = struct { errors: ?*const Errors = null, n: u32 = 0 };
        \\const Holder = struct { params: Params, n: u32 = 0 };
        \\const Keeper = struct { errs: Errors = .{}, fn keep(self: *const Keeper) Holder { return .{ .params = .{ .errors = &self.errs } }; } };
        \\fn same(p: *const Errors) *const Errors { return p; }
        \\fn cast(p: *const Errors) *const anyopaque { return @ptrCast(p); }
        \\fn count(params: Params) Holder { return .{ .params = .{}, .n = params.n }; }
        \\fn wrap(params: Params) Holder { return .{ .params = params }; }
        \\fn whole() *const Errors { var errs: Errors = .{}; return same(&errs); }
        \\fn casted() *const anyopaque { var errs: Errors = .{}; return cast(&errs); }
        \\fn counted() Holder { var errs: Errors = .{}; return count(.{ .errors = &errs }); }
        \\fn constant() Holder { return wrap(.{ .errors = &.{} }); }
        \\fn named(out: *Holder) void { var errs: Errors = .{}; out.* = wrap(.{ .errors = &errs }); }
        \\fn unused() u32 { var errs: Errors = .{}; return wrap(.{ .errors = &errs }).n; }
    , "");
}

test "through a file's own function that returns a slice argument, part of one, or holds one (#257)" {
    try expectEscapes(
        \\const View = struct { bytes: []const u8 };
        \\const Frame = union(enum) { view: []const u8, none };
        \\fn part(bytes: []const u8) []const u8 { return bytes[1..]; }
        \\fn viewOf(bytes: []const u8) View { return .{ .bytes = bytes[1..] }; }
        \\fn frameOf(bytes: []const u8) Frame { return .{ .view = bytes[1..] }; }
        \\fn many(p: [*]const u8, n: usize) []const u8 { return p[0..n]; }
        \\fn later(bytes: []const u8) View { var v: View = undefined; v.bytes = bytes[1..]; return v; }
        \\fn orNone(bytes: []const u8) []const u8 { return if (bytes.len > 0) bytes else "none"; }
        \\fn a(first: u8) []const u8 { var buf: [8]u8 = @splat(first); return part(&buf); }
        \\fn b(first: u8) View { var buf: [8]u8 = @splat(first); return viewOf(&buf); }
        \\fn c(first: u8) Frame { var buf: [8]u8 = @splat(first); return frameOf(&buf); }
        \\fn d(first: u8) []const u8 { var buf: [8]u8 = @splat(first); return many(&buf, 4); }
        \\fn e(first: u8) View { var buf: [8]u8 = @splat(first); return later(buf[0..]); }
        \\fn f(first: u8) []const u8 { var buf: [8]u8 = @splat(first); return orNone(&buf); }
    ,
        \\9:74 address of local 'buf' -> a through return
        \\10:70 address of local 'buf' -> b through return
        \\11:72 address of local 'buf' -> c through return
        \\12:74 address of local 'buf' -> d through return
        \\13:69 slice of local 'buf' -> e through return
        \\14:76 address of local 'buf' -> f through return
        \\
    );
}

test "what a call is given or what is sliced, behind a catch, a try, an if and the like (#553)" {
    try expectEscapes(
        \\const std = @import("std");
        \\fn caught(n: u8) []const u8 { var buf: [9]u8 = undefined; return std.mem.trim(u8, std.fmt.bufPrint(&buf, " {d} ", .{n}) catch "", " "); }
        \\fn tried(n: u8) ![]const u8 { var buf: [9]u8 = undefined; return std.mem.trim(u8, try std.fmt.bufPrint(&buf, " {d} ", .{n}), " "); }
        \\fn own(n: u8) []const u8 { var buf: [9]u8 = undefined; return rest(std.fmt.bufPrint(&buf, " {d} ", .{n}) catch ""); }
        \\fn through(n: u8) []const u8 { var buf: [9]u8 = undefined; return Text.rest(std.fmt.bufPrint(&buf, " {d} ", .{n}) catch ""); }
        \\fn rest(s: []const u8) []const u8 { return s[1..]; }
        \\const Text = struct { fn rest(s: []const u8) []const u8 { return s[1..]; } };
        \\fn chosen(long: bool) []const u8 { var a: [9]u8 = undefined; var b: [4]u8 = undefined; return std.mem.trim(u8, if (long) &a else b[0..2], " "); }
        \\fn switched(n: u8) []const u8 { var buf: [9]u8 = undefined; return std.mem.trim(u8, switch (n) { 0 => "", else => buf[0..n] }, " "); }
        \\fn block(n: u8) []const u8 { return std.mem.trim(u8, blk: { var buf: [9]u8 = undefined; buf[0] = n; break :blk &buf; }, " "); }
        \\fn either(text: ?[]const u8) []const u8 { var buf: [9]u8 = undefined; return std.mem.trim(u8, text orelse &buf, " "); }
        \\fn sliced(n: u8) ![]const u8 { var buf: [9]u8 = undefined; return (try std.fmt.bufPrint(&buf, " {d} ", .{n}))[1..]; }
        \\fn twice(n: u8) []const u8 { var buf: [9]u8 = undefined; return std.mem.trimEnd(u8, std.mem.trimStart(u8, std.fmt.bufPrint(&buf, " {d} ", .{n}) catch "", " "), " "); }
        \\fn local(n: u8) []const u8 { var buf: [9]u8 = undefined; const text = std.mem.trim(u8, std.fmt.bufPrint(&buf, " {d} ", .{n}) catch "", " "); return text; }
        \\fn over(long: bool) std.Io.Writer { var a: [9]u8 = undefined; var b: [4]u8 = undefined; return .fixed(if (long) &a else &b); }
    ,
        \\2:100 address of local 'buf' -> caught through return
        \\3:104 address of local 'buf' -> tried through return
        \\4:85 address of local 'buf' -> own through return
        \\5:94 address of local 'buf' -> through through return
        \\8:122 address of local 'a' -> chosen through return
        \\9:115 slice of local 'buf' -> switched through return
        \\10:112 address of local 'buf' -> block through return
        \\11:107 address of local 'buf' -> either through return
        \\12:89 address of local 'buf' -> sliced through return
        \\13:124 address of local 'buf' -> twice through return
        \\14:105 address of local 'buf' -> local through return
        \\15:113 address of local 'a' -> over through return
        \\
    );
}

test "not reported behind a catch or an if: memory the caller gave, a literal, another argument, a length (#553)" {
    try expectEscapes(
        \\const std = @import("std");
        \\fn given(buf: []u8, n: u8) []const u8 { return std.mem.trim(u8, std.fmt.bufPrint(buf, " {d} ", .{n}) catch "", " "); }
        \\fn literals(on: bool) []const u8 { return std.mem.trim(u8, if (on) "on " else "off", " "); }
        \\fn default(text: ?[]const u8) []const u8 { return std.mem.trim(u8, text orelse "", " "); }
        \\fn cut(text: []const u8, n: u8) []const u8 { var buf: [9]u8 = undefined; return std.mem.trim(u8, text, std.fmt.bufPrint(&buf, "{d}", .{n}) catch ""); }
        \\fn length(n: u8) usize { var buf: [9]u8 = undefined; return std.mem.trim(u8, std.fmt.bufPrint(&buf, " {d} ", .{n}) catch "", " ").len; }
        \\fn allocated(gpa: std.mem.Allocator, n: u8) ![]const u8 { var buf: [9]u8 = undefined; return gpa.dupe(u8, std.mem.trim(u8, try std.fmt.bufPrint(&buf, " {d} ", .{n}), " ")); }
        \\fn asked(n: u8) []const u8 { var buf: [9]u8 = undefined; return std.mem.trim(u8, if (std.fmt.bufPrint(&buf, "{d}", .{n})) |_| "fits" else |_| "", " "); }
    , "");
}

test "not reported: a slice argument's length, another parameter, an array by value, memory the caller gave (#257)" {
    try expectEscapes(
        \\const View = struct { bytes: []const u8, n: usize = 0 };
        \\fn part(bytes: []const u8) []const u8 { return bytes[1..]; }
        \\fn other(bytes: []const u8, keep: []const u8) []const u8 { _ = bytes; return keep[1..]; }
        \\fn counted(bytes: []const u8) View { return .{ .bytes = "", .n = bytes[1..].len }; }
        \\fn copy(a: *const [8]u8) [8]u8 { return a.*; }
        \\fn g(first: u8, keep: []const u8) []const u8 { var buf: [8]u8 = @splat(first); return other(&buf, keep); }
        \\fn h(heap: []u8) []const u8 { return part(heap); }
        \\fn i(first: u8) usize { var buf: [8]u8 = @splat(first); return part(&buf).len; }
        \\fn j(first: u8) View { var buf: [8]u8 = @splat(first); return counted(&buf); }
        \\fn k(first: u8) [8]u8 { var buf: [8]u8 = @splat(first); return copy(&buf); }
        \\fn l() []const u8 { return part("static"); }
    , "");
}

test "a result's field that holds the pointer, stored to before it leaves (#257)" {
    try expectEscapes(
        \\const Head = struct { headers: []const u8, n: usize = 0 };
        \\fn parse(bytes: []const u8, buf: []u8) !Head { var head: Head = .{ .headers = &.{} }; head.headers = buf[0..bytes.len]; return head; }
        \\fn direct(bytes: []const u8, buf: []u8) Head { return .{ .headers = buf[0..bytes.len], .n = bytes.len }; }
        \\fn kept(bytes: []const u8) !Head { var buf: [32]u8 = undefined; return parse(bytes, &buf); }
        \\fn other(bytes: []const u8) !Head { var buf: [32]u8 = undefined; const h = try parse(bytes, &buf); var out = h; out.n = 1; return out; }
        \\fn before(bytes: []const u8, keep: []const u8) Head { var buf: [32]u8 = undefined; var out: Head = .{ .headers = keep }; out.headers = keep; out = direct(bytes, &buf); return out; }
        \\fn wrapped(bytes: []const u8) struct { head: Head, headers: []const u8 } { var buf: [32]u8 = undefined; var out = .{ .head = direct(bytes, &buf), .headers = "" }; out.headers = "x"; return out; }
        \\fn replaced(bytes: []const u8) !Head { var buf: [32]u8 = undefined; const h = try parse(bytes, &buf); var out = h; out.headers = "kept"; return out; }
        \\fn replacedDirect(bytes: []const u8) Head { var buf: [32]u8 = undefined; var out = direct(bytes, &buf); out.headers = "kept"; return out; }
        \\const Two = struct { a: []const u8, b: []const u8 };
        \\fn split(buf: []u8) Two { return .{ .a = buf[0..1], .b = buf[1..] }; }
        \\fn half() Two { var buf: [32]u8 = undefined; var out = split(&buf); out.a = "kept"; return out; }
        \\fn other_half() Two { var buf: [32]u8 = undefined; var out = split(&buf); out.b = "kept"; return out; }
    ,
        \\4:85 address of local 'buf' -> kept through return
        \\5:93 address of local 'buf' -> other through return
        \\6:162 address of local 'buf' -> before through return
        \\7:140 address of local 'buf' -> wrapped through return
        \\12:62 address of local 'buf' -> half through return
        \\13:68 address of local 'buf' -> other_half through return
        \\
    );
}

test "the buffer of a std reader or writer made over a local, through `buffered()` (#257)" {
    try expectEscapes(
        \\const std = @import("std");
        \\const View = struct { bytes: []const u8 };
        \\fn viewOf(bytes: []const u8) View { return .{ .bytes = bytes[1..] }; }
        \\fn written(first: u8) []const u8 { var buf: [8]u8 = undefined; var w: std.Io.Writer = .fixed(&buf); w.writeByte(first) catch {}; return w.buffered(); }
        \\fn read(first: u8) []const u8 { var copy: [8]u8 = @splat(first); var r: std.Io.Reader = .fixed(&copy); return r.buffered(); }
        \\fn file(f: std.Io.File, io: std.Io) []const u8 { var buf: [64]u8 = undefined; var fw = f.writer(io, &buf); return fw.interface.buffered(); }
        \\fn pointed(f: std.Io.File, io: std.Io) []const u8 { var buf: [64]u8 = undefined; var fw = f.writer(io, &buf); const w = &fw.interface; return w.buffered(); }
        \\fn both(first: u8) View { var buf: [8]u8 = undefined; var w: std.Io.Writer = .fixed(&buf); w.writeByte(first) catch {}; return viewOf(w.buffered()); }
    ,
        \\4:94 address of local 'buf' -> written through return
        \\5:96 address of local 'copy' -> read through return
        \\6:101 address of local 'buf' -> file through return
        \\7:104 address of local 'buf' -> pointed through return
        \\8:85 address of local 'buf' -> both through return
        \\
    );
}

test "not reported: `buffered()` over the caller's memory, a parameter, its length, the file's own method" {
    try expectEscapes(
        \\const std = @import("std");
        \\const Own = struct { fn buffered(o: *Own) []const u8 { _ = o; return "x"; } };
        \\fn callers(out: []u8) []const u8 { var w: std.Io.Writer = .fixed(out); return w.buffered(); }
        \\fn param(w: *std.Io.Writer) []const u8 { return w.buffered(); }
        \\fn length(first: u8) usize { var buf: [8]u8 = undefined; var w: std.Io.Writer = .fixed(&buf); w.writeByte(first) catch {}; return w.buffered().len; }
        \\fn own() []const u8 { var o: Own = .{}; return o.buffered(); }
        \\fn allocating(gpa: std.mem.Allocator) []const u8 { var aw: std.Io.Writer.Allocating = .init(gpa); return aw.writer.buffered(); }
        \\fn field(first: u8) []const u8 { var buf: [8]u8 = undefined; var w: std.Io.Writer = .fixed(&buf); w.writeByte(first) catch {}; return w.buffer; }
    , "");
}

test "a receiver held in what its method returns (#100)" {
    try expectEscapes(
        \\const Buffer = struct {
        \\    bytes: [64]u8 = undefined,
        \\    const Reader = struct { buffer: *const Buffer, at: usize = 0 };
        \\    fn reader(self: *const Buffer) Reader { return .{ .buffer = self }; }
        \\};
        \\const Config = struct { name: []const u8, fn held(self: Config) Holder { return .{ .config = self }; } };
        \\const Holder = struct { config: Config };
        \\const Pair = struct { buf: Buffer = .{}, n: u8 = 0 };
        \\fn local() Buffer.Reader { var buffer: Buffer = .{}; buffer.bytes[0] = 1; return buffer.reader(); }
        \\fn param(buffer: Buffer) Buffer.Reader { return buffer.reader(); }
        \\fn field() Buffer.Reader { var pair: Pair = .{}; pair.n = 1; return pair.buf.reader(); }
        \\fn pointed() Buffer.Reader { var buffer: Buffer = .{}; buffer.bytes[0] = 1; const p: *const Buffer = &buffer; return p.reader(); }
        \\fn byValue() Holder { var name: [4]u8 = undefined; name[0] = 'a'; const config: Config = .{ .name = &name }; return config.held(); }
    ,
        \\9:82 address of local 'buffer' -> local through return
        \\10:49 address of parameter 'buffer' -> param through return
        \\11:69 address of a field of local 'pair' -> field through return
        \\12:102 address of local 'buffer' -> pointed through return
        \\13:101 address of local 'name' -> byValue through return
        \\
    );
}

test "a local with no type written has the type the call that makes it returns (#430)" {
    try expectEscapes(
        \\const Client = struct {
        \\    store: [64]u8 = undefined,
        \\    fn init() Client { return .{}; }
        \\    fn response(c: *Client) !Response { return .{ .head = c.store[0..4] }; }
        \\};
        \\const Response = struct { head: []const u8 };
        \\const Server = struct { fn connect(_: *Server) !Client { return .{}; } };
        \\fn connect(run: *Server) !Client { return run.connect(); }
        \\fn tried(run: *Server) !Response { var c = try run.connect(); const res = try c.response(); return res; }
        \\fn caught(run: *Server) !Response { var c = run.connect() catch return error.Down; return c.response(); }
        \\fn plain() !Response { var c = Client.init(); return c.response(); }
        \\fn named(run: *Server) ![]const u8 { var c = try connect(run); c.store[0] = 1; return c.store[0..2]; }
        \\fn field(run: *Server) !*const [64]u8 { var c = try run.connect(); c.store[0] = 1; return &c.store; }
        // An error union held as it is has no fields: its payload is typed where it is captured.
        \\fn held(run: *Server) !Response { const made = run.connect(); if (made) |client| { var c = client; return c.response(); } else |err| return err; }
    ,
        \\9:79 address of local 'c' -> tried through return
        \\10:91 address of local 'c' -> caught through return
        \\11:54 address of local 'c' -> plain through return
        \\12:87 slice of a field of local 'c' -> named through return
        \\13:91 address of a field of local 'c' -> field through return
        \\14:107 address of local 'c' -> held through return
        \\
    );
}

test "not reported: a local made by a call the file does not show the type of, or one that returns a pointer (#430)" {
    try expectEscapes(
        \\const Client = struct {
        \\    store: [64]u8 = undefined,
        \\    fn response(c: *Client) !Response { return .{ .head = c.store[0..4] }; }
        \\};
        \\const Response = struct { head: []const u8 };
        \\const Server = struct { fn connect(_: *Server) !Client { return .{}; } fn open(_: *Server) !*Client { return error.Down; } };
        // `anytype`: no file shows its methods.
        \\fn any(run: anytype) !Response { var c = try run.connect(); return c.response(); }
        // A function from elsewhere, and one that returns a pointer to memory not the local's.
        \\fn elsewhere(run: *other.Server) !Response { var c = try run.connect(); return c.response(); }
        \\fn pointed(run: *Server) !Response { const c = try run.open(); return c.response(); }
    , "");
}

test "what a method of the file's own keeps in its receiver is in the local it is called on (#431)" {
    try expectEscapes(
        \\const std = @import("std");
        \\const Headers = struct {
        \\    list: std.ArrayList([2][]const u8) = .empty,
        \\    arena: std.mem.Allocator,
        \\    last: []const u8 = "",
        \\    fn put(h: *Headers, name: []const u8, value: []const u8) !void { try h.list.append(h.arena, .{ name, value }); }
        \\    fn set(h: *Headers, value: []const u8) void { h.last = value[1..]; }
        \\};
        \\const Response = struct { body: []const u8 = "", headers: Headers };
        \\fn make(arena: std.mem.Allocator) Response { return .{ .headers = .{ .arena = arena } }; }
        \\fn byList(arena: std.mem.Allocator, n: u8) !Response { var buf: [4]u8 = undefined; buf[0] = n; var res: Response = .{ .headers = .{ .arena = arena } }; try res.headers.put("X", &buf); return res; }
        \\fn byField(arena: std.mem.Allocator, n: u8) Headers { var buf: [4]u8 = undefined; buf[0] = n; var h: Headers = .{ .arena = arena }; h.set(&buf); return h; }
        \\fn inferred(arena: std.mem.Allocator, n: u8) !Response { var buf: [4]u8 = undefined; buf[0] = n; var res = make(arena); try res.headers.put("X", buf[0..2]); return res; }
    ,
        \\11:178 address of local 'buf' -> byList through return
        \\12:139 address of local 'buf' -> byField through return
        \\13:146 slice of local 'buf' -> inferred through return
        \\
    );
}

test "not reported: a method that keeps a copy, a length, or nothing; a list not std's; a pointer; the local not returned (#431)" {
    try expectEscapes(
        \\const std = @import("std");
        \\const Log = struct { count: usize = 0, fn append(l: *Log, line: []const u8) void { l.count += line.len; } };
        \\const Headers = struct {
        \\    list: std.ArrayList([]const u8) = .empty,
        \\    arena: std.mem.Allocator,
        \\    n: usize = 0,
        \\    log: Log = .{},
        \\    fn keep(h: *Headers, value: []const u8) !void { try h.list.append(h.arena, value); }
        \\    fn copy(h: *Headers, value: []const u8) !void { try h.list.append(h.arena, try h.arena.dupe(u8, value)); }
        \\    fn count(h: *Headers, value: []const u8) void { h.n = value.len; }
        \\    fn note(h: *Headers, value: []const u8) void { h.log.append(value); }
        \\    fn tally(h: *Headers, value: []const u8) !void { var mine: std.ArrayList([]const u8) = .empty; defer mine.deinit(h.arena); try mine.append(h.arena, value); h.n = mine.items.len; }
        \\    fn through(h: *Headers, value: []const u8) !void { try h.keep(value); }
        \\};
        \\fn copied(arena: std.mem.Allocator, n: u8) !Headers { var buf: [4]u8 = undefined; buf[0] = n; var h: Headers = .{ .arena = arena }; try h.copy(&buf); return h; }
        \\fn counted(arena: std.mem.Allocator, n: u8) Headers { var buf: [4]u8 = undefined; buf[0] = n; var h: Headers = .{ .arena = arena }; h.count(&buf); return h; }
        \\fn noted(arena: std.mem.Allocator, n: u8) Headers { var buf: [4]u8 = undefined; buf[0] = n; var h: Headers = .{ .arena = arena }; h.note(&buf); return h; }
        \\fn tallied(arena: std.mem.Allocator, n: u8) !Headers { var buf: [4]u8 = undefined; buf[0] = n; var h: Headers = .{ .arena = arena }; try h.tally(&buf); return h; }
        // What the method's own call keeps is not followed.
        \\fn deeper(arena: std.mem.Allocator, n: u8) !Headers { var buf: [4]u8 = undefined; buf[0] = n; var h: Headers = .{ .arena = arena }; try h.through(&buf); return h; }
        // The local is not what leaves, or points at memory not the function's.
        \\fn used(arena: std.mem.Allocator, n: u8) !usize { var buf: [4]u8 = undefined; buf[0] = n; var h: Headers = .{ .arena = arena }; try h.keep(&buf); return h.list.items.len; }
        \\fn pointed(h: *Headers, n: u8) !void { var buf: [4]u8 = undefined; buf[0] = n; try h.keep(&buf); }
        \\fn made(arena: std.mem.Allocator, n: u8) !*Headers { var buf: [4]u8 = undefined; buf[0] = n; const h = try arena.create(Headers); h.* = .{ .arena = arena }; try h.keep(&buf); return h; }
    , "");
}

test "not reported: a pointer receiver, the receiver returned whole, a field read out, nothing on the stack (#100)" {
    try expectEscapes(
        \\const Buffer = struct {
        \\    bytes: [64]u8 = undefined,
        \\    len: usize = 0,
        \\    const Reader = struct { buffer: *const Buffer, at: usize = 0 };
        \\    const Info = struct { len: usize };
        \\    fn reader(self: *const Buffer) Reader { return .{ .buffer = self }; }
        \\    fn same(self: *const Buffer) *const Buffer { return self; }
        \\    fn info(self: *const Buffer) Info { return .{ .len = self.len }; }
        \\};
        \\const Config = struct { name: []const u8, fn held(self: Config) Holder { return .{ .config = self }; } };
        \\const Holder = struct { config: Config };
        \\const Outer = struct { inner: *Buffer };
        \\fn borrowed(buffer: *const Buffer) Buffer.Reader { return buffer.reader(); }
        \\fn whole() *const Buffer { var buffer: Buffer = .{}; buffer.len = 1; return buffer.same(); }
        \\fn read() Buffer.Info { var buffer: Buffer = .{}; buffer.len = 1; return buffer.info(); }
        \\fn literal() Holder { const config: Config = .{ .name = "a" }; return config.held(); }
        \\fn through(outer: Outer) Buffer.Reader { return outer.inner.reader(); }
        \\fn used() usize { var buffer: Buffer = .{}; buffer.len = 1; return buffer.reader().at; }
        \\fn stored(out: *Buffer.Reader) void { var buffer: Buffer = .{}; buffer.len = 1; out.* = buffer.reader(); }
    , "");
}

test "a capture held by value in a loop is a copy made for one turn (#34)" {
    try expectEscapes(
        \\const Name = struct {
        \\    bytes: [16]u8 = undefined,
        \\    len: usize = 0,
        \\    fn slice(self: *const Name) []const u8 { return self.bytes[0..self.len]; }
        \\};
        \\const Topic = struct { name: Name, ref: *const Name, partitions: u32 };
        \\const Holder = struct { topics: []const Topic, last: []const u8, names: [2]Name };
        \\fn direct(topics: []const Topic, into: [][]const u8) void { for (topics, into) |topic, *out| out.* = topic.name.bytes[0..topic.name.len]; }
        \\fn method(topics: []const Topic, into: [][]const u8) void { for (topics, into) |topic, *out| out.* = topic.name.slice(); }
        \\fn local(topics: []const Topic) usize { var last: []const u8 = ""; for (topics) |topic| last = topic.name.slice(); return last.len; }
        \\fn returned(topics: []const Topic) []const u8 { for (topics) |topic| return topic.name.slice(); return ""; }
        \\fn field(h: *Holder) void { for (h.topics) |topic| h.last = topic.name.slice(); }
        \\fn outerArray(topics: []const Topic) usize { var names: [4][]const u8 = undefined; for (topics, &names) |topic, *n| n.* = topic.name.slice(); return names[0].len; }
        \\fn ownArray(h: Holder) []const u8 { for (h.names) |n| return n.slice(); return ""; }
        \\fn nested(t: Topic) []const u8 { return t.name.bytes[0..t.name.len]; }
        \\fn nestedMethod(t: Topic) []const u8 { return t.name.slice(); }
        \\fn nestedAddress(t: Topic) *const [16]u8 { return &t.name.bytes; }
        \\fn temporaryThroughCapture(into: [][]const u8, n: u8) void { for (into) |*b| b.* = &.{n}; }
        \\fn borrowed(topics: []const Topic, into: [][]const u8) void { for (topics, into) |*topic, *out| out.* = topic.name.slice(); }
        \\fn inside(topics: []const Topic) usize { var n: usize = 0; for (topics) |topic| { var name: []const u8 = ""; name = topic.name.slice(); n += name.len; } return n; }
        \\fn pointerField(topics: []const Topic, into: [][]const u8) void { for (topics, into) |topic, *out| out.* = topic.ref.slice(); }
        \\fn indices(topics: []const Topic, into: []usize) void { for (topics, into, 0..) |_, *out, i| out.* = i; }
        \\fn temporaryIntoLocal(n: u8) usize { var bufs: [2][]const u8 = undefined; for (&bufs) |*b| b.* = &.{n}; return bufs[0].len; }
        \\fn passed(topics: []const Topic) bool { for (topics) |topic| if (eql(topic.name.slice(), "a")) return true; return false; }
        \\fn eql(a: []const u8, b: []const u8) bool { return a.len == b.len; }
    ,
        \\8:102 slice of a field of capture 'topic' -> direct through out param
        \\9:102 address of a field of capture 'topic' -> method through out param
        \\10:96 address of a field of capture 'topic' -> a loop in local through local 'last'
        \\11:77 address of a field of capture 'topic' -> returned through return
        \\12:61 address of a field of capture 'topic' -> field through field
        \\13:123 address of a field of capture 'topic' -> a loop in outerArray through local 'names'
        \\14:62 address of capture 'n' -> ownArray through return
        \\15:41 slice of a field of parameter 't' -> nested through return
        \\16:47 address of a field of parameter 't' -> nestedMethod through return
        \\17:51 address of a field of parameter 't' -> nestedAddress through return
        \\18:84 anonymous array -> temporaryThroughCapture through out param
        \\23:98 anonymous array -> a loop in temporaryIntoLocal through local 'bufs'
        \\
    );
}

test "a capture held by value in an if or a while on an optional is a copy (#270)" {
    try expectEscapes(
        \\const Said = struct { buf: [128]u8 = undefined, len: u8 = 0 };
        \\const Info = struct { next: ?*const Said };
        \\fn lastSaid(flag: bool) ?Said { return if (flag) .{} else null; }
        \\fn maybe(flag: bool) !?Said { return if (flag) .{} else null; }
        \\fn failing(flag: bool) !Said { return if (flag) .{} else error.None; }
        \\fn initialized(flag: bool) usize { const said = lastSaid(flag); const text = if (said) |g| g.buf[0..g.len] else ""; return text.len; }
        \\fn drained(flag: bool) usize { var said = lastSaid(flag); var text: []const u8 = ""; while (said) |g| : (said = null) text = g.buf[0..g.len]; return text.len; }
        \\fn storedInBranch(said: ?Said) usize { var text: []const u8 = ""; if (said) |g| text = g.buf[0..g.len]; return text.len; }
        \\fn assigned(said: ?Said) usize { var text: []const u8 = ""; text = if (said) |g| g.buf[0..g.len] else ""; return text.len; }
        \\fn returned(said: ?Said) []const u8 { if (said) |g| return g.buf[0..g.len]; return ""; }
        \\fn outParam(said: ?Said, out: *[]const u8) void { if (said) |g| out.* = g.buf[0..g.len]; }
        \\fn called(flag: bool) usize { const text = if (lastSaid(flag)) |g| g.buf[0..g.len] else ""; return text.len; }
        \\fn errorUnion(flag: bool) usize { const text = if (failing(flag)) |g| g.buf[0..g.len] else |_| ""; return text.len; }
        \\fn tried(flag: bool) !usize { const said = try maybe(flag); const text = if (said) |g| g.buf[0..g.len] else ""; return text.len; }
        \\fn address(said: ?Said) usize { const info = Info{ .next = if (said) |s| &s else null }; return if (info.next) |n| n.len else 0; }
        \\fn byPointer(flag: bool) usize { const said = lastSaid(flag); const text = if (said) |*g| g.buf[0..g.len] else ""; return text.len; }
        \\fn inside(said: ?Said) usize { var n: usize = 0; if (said) |g| { const t = g.buf[0..g.len]; n += t.len; } return n; }
        \\fn passed(said: ?Said) usize { var n: usize = 0; if (said) |g| n += count(g.buf[0..g.len]); return n; }
        \\fn copied(said: ?Said) usize { const n = if (said) |g| g.len else 0; return n; }
        \\fn pointerPayload(p: ?*const Said) usize { const text = if (p) |g| g.buf[0..g.len] else ""; return text.len; }
        \\fn outerCapture(said: ?Said, more: ?Said) usize { var n: usize = 0; if (said) |g| { var text: []const u8 = ""; if (more) |m| text = g.buf[0..m.len]; n += text.len; } return n; }
        \\fn count(s: []const u8) usize { return s.len; }
    ,
        \\6:92 slice of a field of capture 'g' -> an if in initialized through local 'text'
        \\7:126 slice of a field of capture 'g' -> a loop in drained through local 'text'
        \\8:88 slice of a field of capture 'g' -> an if in storedInBranch through local 'text'
        \\9:82 slice of a field of capture 'g' -> an if in assigned through local 'text'
        \\10:60 slice of a field of capture 'g' -> returned through return
        \\11:73 slice of a field of capture 'g' -> outParam through out param
        \\12:68 slice of a field of capture 'g' -> an if in called through local 'text'
        \\13:71 slice of a field of capture 'g' -> an if in errorUnion through local 'text'
        \\14:88 slice of a field of capture 'g' -> an if in tried through local 'text'
        \\15:74 address of capture 's' -> an if in address through local 'info'
        \\
    );
}

test "a block's own local, kept past the block in a local of an outer one (#278)" {
    try expectEscapes(
        \\fn labeled(n: u8) usize { const s = blk: { var buf: [16]u8 = undefined; break :blk std.fmt.bufPrint(&buf, "{d}", .{n}) catch ""; }; return s.len; }
        \\fn plain(n: u8) usize { var s: []const u8 = ""; { var buf: [16]u8 = undefined; s = std.fmt.bufPrint(&buf, "{d}", .{n}) catch ""; } return s.len; }
        \\fn inIf(c: bool, n: u8) usize { var s: []const u8 = ""; if (c) { var buf: [4]u8 = .{ n, n, n, n }; s = buf[0..]; } return s.len; }
        \\fn perTurn(xs: []const u8) u8 { var last: *const u8 = &xs[0]; for (xs) |x| { var y: u8 = x; last = &y; } return last.*; }
        \\fn arrayInit(n: u8) usize { const s = blk: { const a = [_]u8{ n, n }; break :blk a[0..]; }; return s.len; }
        \\fn same(n: u8) usize { var buf: [16]u8 = undefined; const s = std.fmt.bufPrint(&buf, "{d}", .{n}) catch ""; return s.len; }
        \\fn inner(n: u8) usize { var total: usize = 0; { var buf: [4]u8 = .{ n, n, n, n }; const s = buf[0..]; total += s.len; } return total; }
        \\fn outerBuf(n: u8) usize { var buf: [4]u8 = .{ n, n, n, n }; const s = blk: { break :blk buf[0..]; }; return s.len; }
        \\fn copied(n: u8) u8 { const v = blk: { var buf: [4]u8 = .{ n, n, n, n }; break :blk buf[0]; }; return v; }
        \\fn literal() usize { const s = blk: { const a = [_]u8{ 1, 2 }; break :blk a[0..]; }; return s.len; }
        \\fn sameBlock(n: u8) usize { var s: []const u8 = ""; var buf: [4]u8 = .{ n, n, n, n }; s = buf[0..]; return s.len; }
        \\fn onlyInside(n: u8) usize { var s: []const u8 = ""; var total: usize = 0; { var buf: [4]u8 = .{ n, n, n, n }; s = buf[0..]; total += s.len; } return total; }
        \\fn otherLocal(n: u8) usize { var outer: [4]u8 = .{ n, n, n, n }; var s: []const u8 = ""; { var tmp: u8 = n; tmp += 1; s = outer[0..tmp]; } return s.len; }
        \\fn elseBranch(c: bool, n: u8) usize { var opts: Opts = .{}; const r = if (c) blk: { var m: u8 = n; opts.p = &m; break :blk use(opts); } else use(opts); return r; }
    ,
        \\1:101 address of local 'buf' -> a block in labeled through local 's'
        \\2:101 address of local 'buf' -> a block in plain through local 's'
        \\3:104 slice of local 'buf' -> a block in inIf through local 's'
        \\4:100 address of local 'y' -> a block in perTurn through local 'last'
        \\5:82 slice of local 'a' -> a block in arrayInit through local 's'
        \\
    );
}

test "a directory entry's name kept past its turn (#386)" {
    try expectEscapes(
        \\fn walked(gpa: Allocator, io: Io, dir: Dir, list: *List) !void { var w = try dir.walk(gpa); defer w.deinit(); while (try w.next(io)) |e| try list.append(gpa, e.path); }
        \\fn old(gpa: Allocator, dir: std.fs.Dir, list: *List) !void { var w = try dir.walk(gpa); while (try w.next()) |e| try list.append(gpa, e.basename); }
        \\fn iterated(gpa: Allocator, io: Io, dir: Dir, map: *Map) !void { var it = dir.iterate(); while (it.next(io) catch null) |e| try map.putNoClobber(gpa, e.name, 1); }
        \\fn managed(io: Io, dir: Dir, map: *std.StringHashMap(u8)) !void { var it = Dir.iterate(dir); while (try it.next(io)) |e| _ = try map.fetchPut(e.name, 1); }
        \\fn typed(gpa: Allocator, io: Io, w: *std.Io.Dir.SelectiveWalker, list: *List) !void { while (try w.next(io)) |e| { const p = e.path; if (p.len > 0) try list.insert(gpa, 0, p); } }
        \\fn through(gpa: Allocator, io: Io, it: *Dir.Iterator) !void { while (try it.next(io)) |e| try self_names.append(gpa, std.mem.trim(u8, e.name, " ")); }
        \\fn field(gpa: Allocator, io: Io, dir: Dir, s: *State) !void { var w = try dir.walk(gpa); while (try w.next(io)) |e| try s.files.append(gpa, .{ .path = e.path }); }
        \\fn copied(gpa: Allocator, io: Io, dir: Dir, list: *List) !void { var w = try dir.walk(gpa); while (try w.next(io)) |e| { const c = try gpa.dupe(u8, e.path); try list.append(gpa, c); } }
        \\fn kind(gpa: Allocator, io: Io, dir: Dir, list: *Kinds) !void { var w = try dir.walk(gpa); while (try w.next(io)) |e| try list.append(gpa, e.kind); }
        \\fn wrongField(gpa: Allocator, io: Io, dir: Dir, list: *List) !void { var it = dir.iterate(); while (try it.next(io)) |e| try list.append(gpa, e.path); }
        \\fn inTurn(gpa: Allocator, io: Io, dir: Dir) !usize { var w = try dir.walk(gpa); var n: usize = 0; while (try w.next(io)) |e| { var l: List = .empty; try l.append(gpa, e.path); n += l.items.len; } return n; }
        \\fn bufMap(gpa: Allocator, io: Io, dir: Dir, env: *std.BufMap) !void { var w = try dir.walk(gpa); while (try w.next(io)) |e| try env.put(e.basename, e.path); }
        \\fn notNext(gpa: Allocator, io: Io, dir: Dir, list: *List) !void { var w = try dir.walk(gpa); while (try w.peek(io)) |e| try list.append(gpa, e.path); }
        \\fn notDir(gpa: Allocator, it: *Tokens.Iterator, list: *List) !void { while (it.next()) |e| try list.append(gpa, e.name); }
        \\fn walkTwo(gpa: Allocator, io: Io, t: Tree, list: *List) !void { var w = t.walk(gpa, 2); while (try w.next(io)) |e| try list.append(gpa, e.path); }
        \\fn byFor(gpa: Allocator, entries: []const Entry, list: *List) !void { for (entries) |e| try list.append(gpa, e.path); }
    ,
        \\1:159 e.path -> kept by list.append, lent by w, freed
        \\2:135 e.basename -> kept by list.append, lent by w, freed
        \\3:151 e.name -> kept by map.putNoClobber, lent by it
        \\4:143 e.name -> kept by map.fetchPut, lent by it
        \\5:126 e.path -> kept by list.insert, lent by w, freed
        \\6:135 e.name -> kept by self_names.append, lent by it
        \\7:152 e.path -> kept by s.files.append, lent by w, freed
        \\
    );
}

test "an if capture's hint: by pointer when the if is on a place" {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa,
        \\const Said = struct { buf: [4]u8 = undefined };
        \\fn lastSaid() ?Said { return null; }
        \\fn place(said: ?Said) usize { const text = if (said) |g| g.buf[0..] else ""; return text.len; }
        \\fn temporary() usize { const text = if (lastSaid()) |g| g.buf[0..] else ""; return text.len; }
        \\fn leaving(said: ?Said) []const u8 { if (said) |g| return g.buf[0..]; return ""; }
    , .{});
    defer tree.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    std.mem.sort(Finding, findings.items, {}, Finding.before);
    const expected = [_][]const u8{
        "capture it by pointer, `|*g|`, to point into `said` rather than the if's own copy, if `said` outlives the use; else copy what it points at",
        hint_branch,
        hint_storage,
    };
    try std.testing.expectEqual(expected.len, findings.items.len);
    for (expected, findings.items) |hint, finding| try std.testing.expectEqualStrings(hint, finding.hint);
}

test "a loop capture's hint: by pointer when the loop walks memory that outlives it" {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa,
        \\const Name = struct { bytes: [4]u8, fn slice(self: *const Name) []const u8 { return &self.bytes; } };
        \\fn caller(names: []const Name) []const u8 { for (names) |n| return n.slice(); return ""; }
        \\fn own(n: u8) []const u8 { const names = [_]Name{.{ .bytes = .{ n, n, n, n } }}; for (names) |m| return m.slice(); return ""; }
        \\fn untyped(it: *Iterator) usize { var last: *const u8 = undefined; while (it.next()) |b| last = &b; return last.*; }
    , .{});
    defer tree.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    std.mem.sort(Finding, findings.items, {}, Finding.before);
    const expected = [_][]const u8{
        "capture it by pointer, `|*n|`, to point into what the loop walks rather than a copy made for one turn",
        hint_storage,
        hint_turn,
    };
    try std.testing.expectEqual(expected.len, findings.items.len);
    for (expected, findings.items) |hint, finding| try std.testing.expectEqualStrings(hint, finding.hint);
}

test "a local replaced whole before it leaves, or read before a store (#477)" {
    try expectEscapes(
        \\const std = @import("std");
        \\const Sink = struct { at: []const u8, n: usize };
        \\fn whole(gpa: std.mem.Allocator, n: u32) ![]const u8 { var buf: [16]u8 = undefined; var s: []const u8 = try std.fmt.bufPrint(&buf, "{d}", .{n}); s = try gpa.dupe(u8, s); if (n > 2) { return s; } return s[1..]; }
        \\fn before(n: u32) []const u8 { var buf: [16]u8 = undefined; var s: []const u8 = "none"; if (n == 0) return s; s = buf[0..n]; return "x"; }
        \\fn part(n: usize) Sink { var buf: [16]u8 = undefined; var w: Sink = undefined; w.at = buf[0..n]; w = .{ .at = "x", .n = n }; return w; }
        \\fn field(n: usize) []const u8 { var buf: [16]u8 = undefined; var w: Sink = .{ .at = buf[0..n], .n = n }; w = .{ .at = "x", .n = n }; return w.at; }
        \\fn element(n: usize) []const u8 { var buf: [16]u8 = undefined; var w = [_][]const u8{ buf[0..n], "y" }; w = .{ "x", "y" }; return w[0]; }
        \\fn turn(n: usize) []const u8 { var buf: [16]u8 = undefined; var s: []const u8 = "none"; var i: usize = 0; while (true) : (i += 1) { s = "a"; if (i > n) return s; s = buf[0..i]; } }
        \\fn other(gpa: std.mem.Allocator) ![]u8 { var buf: [16]u8 = undefined; var fba: std.heap.FixedBufferAllocator = .init(&buf); var a = fba.allocator(); a = gpa; return a.alloc(u8, 4); }
    , "");
    try expectEscapes(
        \\const std = @import("std");
        \\fn path(gpa: std.mem.Allocator, n: u32) ![]const u8 { var buf: [16]u8 = undefined; var s: []const u8 = buf[0..n]; if (n > 2) s = try gpa.dupe(u8, s); return s; }
        \\fn braces(gpa: std.mem.Allocator, n: u32) ![]const u8 { var buf: [16]u8 = undefined; var s: []const u8 = buf[0..n]; if (n > 2) { s = try gpa.dupe(u8, s); } return s; }
        \\fn next(n: usize) []const u8 { var buf: [16]u8 = undefined; var s: []const u8 = "none"; var i: usize = 0; while (true) : (i += 1) { if (i > n) return s; s = buf[0..i]; } }
        \\fn again(n: usize) []const u8 { var buf: [16]u8 = undefined; var s: []const u8 = "none"; sw: switch (n) { 0 => return s, else => { s = buf[0..n]; continue :sw 0; } } }
        \\fn last(gpa: std.mem.Allocator, list: *std.ArrayList([]const usize), n: usize) void { var s: []const usize = &.{}; defer list.append(gpa, s) catch {}; s = &.{ n, n + 1 }; }
        \\fn after(n: usize) []const u8 { var buf: [16]u8 = undefined; var s: []const u8 = "none"; s = "one"; if (n > 1) s = buf[0..n]; return s; }
    ,
        \\2:104 slice of local 'buf' -> path through return
        \\3:106 slice of local 'buf' -> braces through return
        \\4:158 slice of local 'buf' -> next through return
        \\5:136 slice of local 'buf' -> again through return
        \\6:156 anonymous array -> last through outward container
        \\7:116 slice of local 'buf' -> after through return
        \\
    );
}

test "each value a local is given is followed once, however many are made from it (#457)" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    try source.writer.writeAll("const std = @import(\"std\");\nfn parse(text: []const u8) []const u8 {\n    var rest = text;\n    while (rest.len > 0) {\n");
    for (0..12) |i| try source.writer.print("        if (rest[0] == {d}) {{\n            rest = rest[\"{d}\".len..];\n            continue;\n        }}\n", .{ i, i });
    try source.writer.writeAll("        break;\n    }\n    return rest;\n}\n");
    const text = try arena.dupeSentinel(u8, source.written(), 0);
    var tree = try Ast.parse(gpa, text, .{});
    defer tree.deinit(gpa);
    var findings: std.ArrayList(Finding) = .empty;
    // Followed again from each other, five deep, the twelve took 861 MB.
    var bytes: std.testing.FailingAllocator = .init(arena, .{});
    try check(bytes.allocator(), try .init(bytes.allocator(), &tree), &findings);
    try std.testing.expectEqual(0, findings.items.len);
    try std.testing.expect(bytes.allocated_bytes < 4 << 20);
}

test "a call whose result is part of its argument and holds it, in another as often as it is nested" {
    const gpa = std.testing.allocator;
    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    const w = &source.writer;
    try w.writeAll("fn next(b: []u8) []u8 { if (b.len > 9) return b[1..]; return .{b}; }\nfn all(b: []u8) []u8 { return ");
    for (0..60) |_| try w.writeAll("next(");
    try w.writeByte('b');
    for (0..60) |_| try w.writeByte(')');
    try w.writeAll("; }\n");
    const text = try gpa.dupeSentinel(u8, source.written(), 0);
    defer gpa.free(text);
    try expectEscapesWalking(text, "", walked_scope);
}

test "a chain of calls or of constants longer than a stack is deep (#459)" {
    const gpa = std.testing.allocator;
    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    const w = &source.writer;
    // A constant that names the one before twice is worked out once.
    try w.writeAll("fn made() []const u64 {\n    const a0 = 1;\n");
    for (1..6_000) |i| try w.print("    const a{d} = a{d} +% a{d};\n", .{ i, i - 1, i - 1 });
    try w.writeAll("    return &.{a5999};\n}\nfn get0(x: u8) []const u8 { return &.{x}; }\n");
    for (1..6_000) |i| try w.print("fn get{d}(x: u8) []const u8 {{ return get{d}(x); }}\n", .{ i, i - 1 });
    // All of them run at compile time when the last does.
    for ([_][]const u8{ "", "const known = get5999(1);\n" }, [_][]const u8{ "6004:36 anonymous array -> get0 through return\n", "" }) |use, expected| {
        const text = try std.mem.concatWithSentinel(gpa, u8, &.{ source.written(), use }, 0);
        defer gpa.free(text);
        try expectEscapesWalking(text, expected, walked_scope);
    }
}

test "what a capture of something comptime-known, or a type's other name, stands for (#478)" {
    try expectEscapes(
        \\const Node = struct { child: u32, id: Id, near: Ref };
        \\const Ref = *Node;
        \\const Again = Ref;
        \\const Id = [4]u8;
        \\const fallback: ?u32 = 3;
        \\fn shape(comptime T: type) []const usize { return switch (@typeInfo(T)) { .array => |a| &.{a.len}, .int => |i| &.{ i.bits, 1 }, else => &.{} }; }
        \\fn info(comptime T: type) []const usize { const n = switch (@typeInfo(T)) { .int => |i| i.bits, else => 0 }; const m = if (fallback) |f| f else n; return &.{ n, m }; }
        \\fn child(n: Ref) *u32 { return &n.child; }
        \\fn again(n: Again) *u32 { return &n.child; }
        \\fn near(n: Node) *u32 { return &n.near.child; }
        \\fn local(n: *Node) *u32 { const at: Ref = n; return &at.child; }
        \\fn count() []const usize { var id: Id = undefined; id[0] = 1; return &.{id.len}; }
    , "");
    try expectEscapes(
        \\const Node = struct { child: u32, id: Id };
        \\const Id = [4]u8;
        \\const Same = Node;
        \\fn text(id: Id) []const u8 { return id[0..]; }
        \\fn inner(n: Node) []const u8 { return n.id[0..2]; }
        \\fn child(n: Same) *const u32 { return &n.child; }
        \\fn found(v: ?u32) []const u32 { return if (v) |n| &.{n} else &.{}; }
        \\fn prong(v: union(enum) { a: u32 }) []const u32 { return switch (v) { .a => |n| &.{n} }; }
        \\fn length(xs: []const u8) []const usize { return &.{xs.len}; }
    ,
        \\4:37 slice of parameter 'id' -> text through return
        \\5:39 slice of a field of parameter 'n' -> inner through return
        \\6:39 address of a field of parameter 'n' -> child through return
        \\7:51 anonymous array -> found through return
        \\8:81 anonymous array -> prong through return
        \\9:50 anonymous array -> length through return
        \\
    );
}

test "a container-level var, or a union's payload in an inline prong, is not comptime-known (#479)" {
    const source =
        \\var counter: u32 = 7;
        \\var table: [4]u32 = undefined;
        \\const most: u32 = 9;
        \\const State = struct { var ticks: u32 = 0; const most: u32 = 9; threadlocal var id: u32 = 0; };
        \\const U = union(enum) { a: u32, b: u32 };
        \\const E = enum { x, y };
        \\
    ;
    try expectEscapes(source ++
        \\fn now() []const u32 { return &.{ counter, 1 }; }
        \\fn sum() []const u32 { const n = counter + 1; return &.{n}; }
        \\fn at() []const u32 { return &.{table[0]}; }
        \\fn ticks() []const u32 { return &.{State.ticks}; }
        \\fn id() []const u32 { return &.{State.id}; }
        \\fn val(u: U) []const u32 { return switch (u) { inline else => |v| &.{v} }; }
        \\fn through(u: *U) []const u32 { return switch (u.*) { inline .a, .b => |v| &.{v} }; }
    ,
        \\7:31 anonymous array -> now through return
        \\8:54 anonymous array -> sum through return
        \\9:30 anonymous array -> at through return
        \\10:33 anonymous array -> ticks through return
        \\11:30 anonymous array -> id through return
        \\12:67 anonymous array -> val through return
        \\13:76 anonymous array -> through through return
        \\
    );
    try expectEscapes(source ++
        \\fn address() []const *u32 { return &.{ &counter, &table[0], &State.ticks }; }
        \\fn slices() []const []u32 { return &.{ table[0..2], table[1..] }; }
        \\fn length() []const usize { return &.{ table.len, most, State.most }; }
        \\fn tag(u: U) []const u32 { return switch (u) { inline else => |_, t| &.{@intFromEnum(t)} }; }
        \\fn each(e: E) []const E { return switch (e) { inline else => |t| &.{t} }; }
        \\fn number(n: u2) []const u2 { return switch (n) { inline 0...3 => |k| &.{k} }; }
        \\fn unknown(v: anytype) []const u32 { return switch (v) { inline else => |k| &.{k} }; }
    , "");
}

test "comptime contexts and nested declarations" {
    try expectEscapes(
        \\fn f(n: u8) []const u8 {
        \\    const S = struct {
        \\        fn inner(m: u8) []const u8 { return &.{m}; }
        \\        const table = &.{ 1, 2 };
        \\    };
        \\    _ = S;
        \\    const c = comptime blk: { var x: u8 = 1; x += 1; break :blk &.{x}; };
        \\    _ = c;
        \\    return &.{n};
        \\}
    ,
        \\3:45 anonymous array -> inner through return
        \\9:12 anonymous array -> f through return
        \\
    );
}

test "not reported: a local given another value by a destructuring, a field reset by one in a defer (#490)" {
    try expectEscapes(
        \\fn pair() []u8 { var buf: [4]u8 = undefined; var s: []u8 = &buf; var n: usize = 0; s, n = both(); use(n); return s; }
        \\fn reset(self: *S) void { var buf: [4]u8 = undefined; self.buf = &buf; defer self.buf, self.n = .{ &.{}, 0 }; work(self); }
        \\const S = struct { buf: []u8, n: usize };
    , "");
}

test "a local handed out through one of the places a destructuring stores to (#490)" {
    try expectEscapes(
        \\fn into() []u8 { var buf: [4]u8 = undefined; var s: []u8 = undefined; var n: usize = 0; s, n = .{ &buf, 1 }; use(n); return s; }
        \\fn global(a: u8) void { saved, count = .{ &.{ a, 1 }, 2 }; }
        \\var saved: []u8 = &.{};
        \\var count: usize = 0;
    ,
        \\1:99 address of local 'buf' -> into through return
        \\2:43 anonymous array -> global through global
        \\
    );
}
