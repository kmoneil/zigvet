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
//!
//! And an array left partly unwritten (#435):
//!
//!     var errs: [3]ConnectError = undefined;
//!     return connectAny(&errs, deadline) catch {
//!         for (errs) |e| log.warn("{t}", .{e}); // every slot, written or not
//!         return error.CannotConnect;
//!     };
//!
//! `connectAny` writes a slot for each address it tries and returns at
//! the deadline, so the slots after it are as the caller made them:
//! undefined. Where the failure is handled they are read all the same,
//! and `{t}` of an error value no error has is `@errorName` of it, which
//! no build mode checks: an empty name in Debug and ReleaseSafe alike,
//! and a crash in a formatter that looks the name up.
//!
//! What fills is a function at the top of a file with a `for` over a
//! parameter, or a slice of it, by pointer (`|*e|`), whose body assigns
//! through the pointer and can leave with an error, a `try` or a `return
//! error.X` (`fillers`). It is read in the file that declares it, and in
//! another file checked that reaches it through the constants that
//! import it (`sys.connectAny`). Reported, at the read: a local array
//! declared `= undefined` in the function, with nothing naming it before
//! it is handed to such a function, as `&errs` or `errs[0..n]`, in the
//! place of the parameter filled, and read in that call's `catch` or
//! `else |err|`. Not a use there that assigns it, `@memset`s it or takes
//! its address, which may fill it again; not a read after the handler,
//! which may have left; not a function that `@memset`s the array before
//! the loop, or the rest of it on each way out (#483); and not a function
//! that cannot be read.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const unrun = @import("unrun.zig");

/// Appends a finding for every struct made by `create`, filled field by
/// field and handed on, with a field whose default is never set.
/// Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: types.Types, findings: *std.ArrayList(Finding), across: ?Elsewhere) Allocator.Error!void {
    const tree = t.tree;
    try unfilled(arena, tree, findings, across);
    for (0..tree.nodes.len) |i| {
        const block: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, block) orelse continue;
        for (statements, 0..) |statement, at| {
            const decl = tree.fullVarDecl(statement) orelse continue;
            const made = createdType(tree, decl.ast.init_node.unwrap() orelse continue) orelse continue;
            const container = t.containerOf(made, 0) orelse continue;
            const shared = try arena.create(Local.Shared);
            shared.* = .{};
            var local: Local = .{ .t = t, .name = tree.tokenSlice(decl.ast.mut_token + 1), .container = container, .shared = shared };
            if (!try local.follow(arena, statements[at + 1 ..])) continue;
            try local.add(arena, findings, decl.ast.mut_token + 1, made);
        }
    }
}

/// A function of a file that fills what a parameter points at a slot at
/// a time, in a loop an error can leave part way (#435).
pub const Filler = struct {
    /// The function, one at the top of its file.
    name: []const u8,
    /// The parameter it fills, by its place.
    param: usize,

    fn among(list: []const Filler, name: []const u8, param: usize) bool {
        for (list) |filler| {
            if (filler.param == param and std.mem.eql(u8, filler.name, name)) return true;
        }
        return false;
    }
};

/// The fillers the files checked declare, and how this file's names
/// reach them.
pub const Elsewhere = struct {
    fillers: []const []const Filler,
    resolver: *unrun.Resolver,
    file: usize,
};

/// The functions at the top of `tree` that fill what a parameter points
/// at so: a `for` over the parameter, or a slice of it, by pointer
/// (`|*e|`), whose body assigns through the pointer (`e.* = ...`) and
/// can leave with an error (`try`, `return error.X`) before the last
/// turn. The names are copied into `arena`: they outlive the tree.
pub fn fillers(arena: Allocator, tree: *const Ast) Allocator.Error![]const Filler {
    if (tree.errors.len > 0) return &.{};
    var found: std.ArrayList(Filler) = .empty;
    const roots = tree.rootDecls();
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        const loop = tree.fullFor(node) orelse continue;
        const function = functionAround(tree, roots, tree.firstToken(node)) orelse continue;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, function).?;
        const name = proto.name_token orelse continue;
        var capture = loop.payload_token;
        for (loop.ast.inputs) |input| {
            const by_pointer = tree.tokenTag(capture) == .asterisk;
            if (by_pointer) capture += 1;
            defer capture += 2;
            if (!by_pointer or !assignedThrough(tree, loop.ast.then_expr, tree.tokenSlice(capture))) continue;
            const filled = sliced(tree, input) orelse continue;
            const param = paramNamed(tree, proto, filled) orelse continue;
            if (!leavesPartWay(tree, loop.ast.then_expr, filled)) continue;
            if (setAbove(tree, tree.firstToken(node), tree.firstToken(function), filled)) continue;
            try found.append(arena, .{ .name = try arena.dupe(u8, tree.tokenSlice(name)), .param = param });
        }
    }
    return found.items;
}

/// Whether `body`, a loop's, can leave with an error, a `try` in it or a
/// `return error.X`, that does not set the rest of `name` on the way out.
fn leavesPartWay(tree: *const Ast, body: Node.Index, name: []const u8) bool {
    var token = tree.firstToken(body);
    const last = tree.lastToken(body);
    while (token <= last) : (token += 1) {
        const leaves = switch (tree.tokenTag(token)) {
            .keyword_try => true,
            .keyword_return => token + 2 <= last and tree.tokenTag(token + 1) == .keyword_error and tree.tokenTag(token + 2) == .period,
            else => false,
        };
        if (leaves and !setAbove(tree, token, tree.firstToken(body), name)) return true;
    }
    return false;
}

/// Whether, above the token `at` in a block it is in, down from the token
/// `from`, a `@memset` gives `name`, or a slice of it, a value
/// (`@memset(errs[i + 1 ..], error.NotTried);`, #483).
fn setAbove(tree: *const Ast, at: Ast.TokenIndex, from: Ast.TokenIndex, name: []const u8) bool {
    var token = at;
    // How many blocks written above `at`, and closed there, this is in.
    var closed: usize = 0;
    while (token > from) {
        token -= 1;
        switch (tree.tokenTag(token)) {
            .r_brace => closed += 1,
            .l_brace => closed -|= 1,
            .builtin => if (closed == 0 and setsAll(tree, token, name)) return true,
            else => {},
        }
    }
    return false;
}

/// Whether the builtin at `token` is a `@memset` of `name`, or of a slice
/// of it, with anything but `undefined`.
fn setsAll(tree: *const Ast, token: Ast.TokenIndex, name: []const u8) bool {
    if (!std.mem.eql(u8, tree.tokenSlice(token), "@memset") or !std.mem.eql(u8, tree.tokenSlice(token + 2), name)) return false;
    var end = token + 2;
    while (tree.tokenTag(end) != .semicolon and tree.tokenTag(end) != .eof) end += 1;
    return !std.mem.eql(u8, tree.tokenSlice(end - 2), "undefined");
}

/// Whether `body` assigns through the pointer `capture`: `e.* = ...`.
fn assignedThrough(tree: *const Ast, body: Node.Index, capture: []const u8) bool {
    var token = tree.firstToken(body);
    const last = tree.lastToken(body);
    while (token + 2 <= last) : (token += 1) {
        if (tree.tokenTag(token) != .identifier or tree.tokenTag(token + 1) != .period_asterisk or tree.tokenTag(token + 2) != .equal) continue;
        if (std.mem.eql(u8, tree.tokenSlice(token), capture)) return true;
    }
    return false;
}

/// The function among `roots`, the declarations at the top of the file
/// in their order, that the token `at` is in.
fn functionAround(tree: *const Ast, roots: []const Node.Index, at: Ast.TokenIndex) ?Node.Index {
    var low: usize = 0;
    var high = roots.len;
    while (low < high) {
        const mid = low + (high - low) / 2;
        if (tree.firstToken(roots[mid]) <= at) low = mid + 1 else high = mid;
    }
    if (low == 0) return null;
    const root = roots[low - 1];
    return if (tree.nodeTag(root) == .fn_decl and tree.lastToken(root) >= at) root else null;
}

/// The name `node` is, or is a slice of: `errs` of `errs[0..n]`.
fn sliced(tree: *const Ast, node: Node.Index) ?[]const u8 {
    var of = node;
    while (tree.fullSlice(of)) |slice| of = slice.ast.sliced;
    return if (tree.nodeTag(of) == .identifier) tree.tokenSlice(tree.nodeMainToken(of)) else null;
}

/// The place of `proto`'s parameter `name` among those it declares.
fn paramNamed(tree: *const Ast, proto: Ast.full.FnProto, name: []const u8) ?usize {
    var params = proto.iterate(tree);
    var index: usize = 0;
    while (params.next()) |param| : (index += 1) {
        const token = param.name_token orelse continue;
        if (std.mem.eql(u8, tree.tokenSlice(token), name)) return index;
    }
    return null;
}

/// How far above the call an array's declaration is looked for.
const declared_within = 512;

/// Appends a finding for each array made undefined, handed to a function
/// that can fail part way through filling it (`Filler`), and read where
/// that failure is handled, in the call's `catch` or its `else |err|`
/// (#435). The function is one of this file's, or one `across` shows.
fn unfilled(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding), across: ?Elsewhere) Allocator.Error!void {
    // The file's own fillers, made at the first array handed over so.
    var own: ?[]const Filler = null;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        const handled = handledCall(tree, node) orelse continue;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, handled.call) orelse continue;
        for (call.ast.params, 0..) |param, index| {
            const name = handedOver(tree, param) orelse continue;
            if (!madeUndefined(tree, name, tree.firstToken(node))) continue;
            const read = readIn(tree, handled.handler, name) orelse continue;
            if (own == null) own = try fillers(arena, tree);
            if (!try fills(arena, tree, own.?, across, call.ast.fn_expr, index)) continue;
            const filler = tree.getNodeSource(call.ast.fn_expr);
            try findings.append(arena, .{
                .offset = tree.tokenStart(read),
                .hint = try arena.print("have `{s}` write every slot before it returns an error (`@memset` of the rest), or return how many it wrote and read only those; or give `{s}` a value where it is declared", .{ filler, name }),
                .detail = .{ .unset = .{ .local = name, .filler = filler } },
            });
        }
    }
}

/// The call `node` handles the failure of, and what handles it: the left
/// and right of a `catch`, or the condition of an `if` and its
/// `else |err|`.
fn handledCall(tree: *const Ast, node: Node.Index) ?struct { call: Node.Index, handler: Node.Index } {
    if (tree.nodeTag(node) == .@"catch") {
        const call, const handler = tree.nodeData(node).node_and_node;
        return .{ .call = call, .handler = handler };
    }
    const full = tree.fullIf(node) orelse return null;
    if (full.error_token == null) return null;
    return .{ .call = full.ast.cond_expr, .handler = full.ast.else_expr.unwrap() orelse return null };
}

/// The local an argument hands a function to write into: `errs` of
/// `&errs` or of `errs[0..n]`. Not one passed as it is, by value.
fn handedOver(tree: *const Ast, param: Node.Index) ?[]const u8 {
    const whole = tree.nodeTag(param) == .address_of;
    const of = if (whole) tree.nodeData(param).node else param;
    if (!whole and tree.fullSlice(of) == null) return null;
    return sliced(tree, of);
}

/// Whether the local `name` is an array declared `= undefined` above the
/// token `before`, in the same function, with nothing naming it between:
/// what names it may have filled it.
fn madeUndefined(tree: *const Ast, name: []const u8, before: Ast.TokenIndex) bool {
    var token = before;
    var left: usize = declared_within;
    while (token > 1 and left > 0) : (left -= 1) {
        token -= 1;
        switch (tree.tokenTag(token)) {
            .keyword_fn => return false,
            .identifier => {},
            else => continue,
        }
        if (tree.tokenTag(token - 1) == .period or !std.mem.eql(u8, tree.tokenSlice(token), name)) continue;
        // The nearest use above the call, if it is not the declaration:
        // the array has been used since, and may be filled.
        if (tree.tokenTag(token - 1) != .keyword_var) return false;
        return declaresUndefined(tree, token, before);
    }
    return false;
}

/// Whether the name at `token`, after a `var`, is declared an array with
/// no value, `var name: [n]T = undefined;`, and not a slice.
fn declaresUndefined(tree: *const Ast, token: Ast.TokenIndex, before: Ast.TokenIndex) bool {
    if (tree.tokenTag(token + 1) != .colon) return false;
    if (tree.tokenTag(token + 2) != .l_bracket or tree.tokenTag(token + 3) == .r_bracket) return false;
    var at = token + 3;
    while (at < before and tree.tokenTag(at) != .equal and tree.tokenTag(at) != .semicolon) at += 1;
    return tree.tokenTag(at) == .equal and std.mem.eql(u8, tree.tokenSlice(at + 1), "undefined") and tree.tokenTag(at + 2) == .semicolon;
}

/// Where `handler` first reads the local `name`: a use of it that is not
/// an assignment to it or to part of it, a `@memset` or `@memcpy` into
/// it, or its address taken, which hands it to something that may fill
/// it again.
fn readIn(tree: *const Ast, handler: Node.Index, name: []const u8) ?Ast.TokenIndex {
    var token = tree.firstToken(handler);
    const last = tree.lastToken(handler);
    while (token <= last) : (token += 1) {
        if (tree.tokenTag(token) != .identifier or !std.mem.eql(u8, tree.tokenSlice(token), name)) continue;
        switch (tree.tokenTag(token - 1)) {
            .period, .ampersand => continue,
            .l_paren => if (tree.tokenTag(token - 2) == .builtin) {
                const builtin = tree.tokenSlice(token - 2);
                if (std.mem.eql(u8, builtin, "@memset") or std.mem.eql(u8, builtin, "@memcpy")) continue;
            },
            else => {},
        }
        if (!assigned(tree, token, last)) return token;
    }
    return null;
}

/// Whether the name at `token` is assigned to, whole or in part:
/// `buf = ...`, `buf[0..3].* = ...`, `buf[i] = ...`.
fn assigned(tree: *const Ast, token: Ast.TokenIndex, last: Ast.TokenIndex) bool {
    var at = token + 1;
    var depth: usize = 0;
    while (at <= last) : (at += 1) switch (tree.tokenTag(at)) {
        .l_bracket => depth += 1,
        .r_bracket => {
            if (depth == 0) return false;
            depth -= 1;
        },
        .period_asterisk => {},
        .equal => if (depth == 0) return true,
        else => if (depth == 0) return false,
    };
    return false;
}

/// Whether the function `fn_expr` calls fills its argument `index`: a
/// function of this file called by its name, or one of another file
/// checked, reached through the constants that import it
/// (`sys.connectAny`). One that cannot be read is taken not to.
fn fills(arena: Allocator, tree: *const Ast, own: []const Filler, across: ?Elsewhere, fn_expr: Node.Index, index: usize) Allocator.Error!bool {
    if (tree.nodeTag(fn_expr) == .identifier) return Filler.among(own, tree.tokenSlice(tree.nodeMainToken(fn_expr)), index);
    const e = across orelse return false;
    const lead = try e.resolver.leadElsewhere(arena, e.file, tree, fn_expr) orelse return false;
    return switch (lead) {
        .unchecked => false,
        .place => |place| place.names.len == 1 and Filler.among(e.fillers[place.file], place.names[0], index),
    };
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
        var naming = l.t.mentioning(later, l.name);
        while (naming.next()) |at| if (!try l.walk(arena, later[at])) return false;
        return l.assigned and l.leaves;
    }

    /// Notes what the uses of the local under `node` do. False when one
    /// may fill it some other way.
    fn walk(l: *Local, arena: Allocator, node: Node.Index) Allocator.Error!bool {
        const tree = l.t.tree;
        var nodes = l.t.within(node, .no_defers);
        while (nodes.next()) |n| {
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
            var stores = syntax.stores(tree, above);
            while (stores.next()) |store| {
                if (store.place != parent) continue;
                return if (isUndefined(tree, store.value orelse return .other)) .read else .other;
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
            .assign_destructure, .simple_var_decl, .local_var_decl, .aligned_var_decl, .global_var_decl => return .other,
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
        if (l.t.isStoredTo(reached.top)) {
            if (is_field) try l.shared.set.put(arena, field, {});
            return .assigned;
        }
        // Its address taken, through which it may be set.
        if (tree.nodeTag(user) == .address_of and is_field) try l.shared.set.put(arena, field, {});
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
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings, null);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const u = finding.detail.unset;
        if (u.filler.len > 0) {
            try out.writer.print("{d}:{d} {s} <- {s}\n", .{ loc.line + 1, loc.column + 1, u.local, u.filler });
            continue;
        }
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

/// A function that fills `errs` a slot at a time and leaves at a
/// deadline, and one that fills `out` with a `try` in the loop.
const fillers_source =
    \\const std = @import("std");
    \\pub const E = error{ Refused, TimedOut };
    \\pub fn connectAny(errs: []E, passed_at: usize) E!u32 {
    \\    for (errs, 0..) |*e, i| {
    \\        if (i == passed_at) {
    \\            e.* = error.TimedOut;
    \\            return error.TimedOut;
    \\        }
    \\        e.* = error.Refused;
    \\    }
    \\    return errs[errs.len - 1];
    \\}
    \\pub fn readAll(r: anytype, out: []u32) !void {
    \\    for (out) |*o| o.* = try r.takeInt(u32, .little);
    \\}
    \\
;

test "an array made undefined, read where the call that was to fill it failed (#435)" {
    // `{t}` of the slot the deadline left prints an empty name in Debug
    // and ReleaseSafe alike (Zig 0.17.1): no mode checks it.
    try expectUnset(fillers_source ++
        \\pub fn connect(passed_at: usize) error{CannotConnect}!u32 {
        \\    var errs: [3]E = undefined;
        \\    return connectAny(&errs, passed_at) catch {
        \\        for (errs) |e| std.log.warn("{t}", .{e});
        \\        return error.CannotConnect;
        \\    };
        \\}
        \\fn part(n: usize, passed_at: usize) !u32 {
        \\    var errs: [8]E = undefined;
        \\    return connectAny(errs[0..n], passed_at) catch |err| {
        \\        std.log.warn("{any}", .{errs[0..n]});
        \\        return err;
        \\    };
        \\}
        \\fn header(r: anytype) [4]u32 {
        \\    var words: [4]u32 = undefined;
        \\    if (readAll(r, &words)) |_| {} else |_| return words;
        \\    return words;
        \\}
        \\
    ,
        \\19:14 errs <- connectAny
        \\26:33 errs <- connectAny
        \\32:52 words <- readAll
        \\
    );
}

test "not reported: an array with a value, one written where the failure is handled, a call that fills nothing part way" {
    try expectUnset(fillers_source ++
        \\// Every slot written, with no way out of the loop but its end.
        \\fn refuseAll(errs: []E) E!u32 {
        \\    for (errs) |*e| e.* = error.Refused;
        \\    return error.Refused;
        \\}
        \\// A pointer taken to read through: nothing is assigned.
        \\fn check(items: []Item) !void {
        \\    for (items) |*item| try item.validate();
        \\}
        \\// Filled, but not the second parameter.
        \\fn copyInto(out: []E, from: []const E) E!void {
        \\    for (out, from) |*o, f| {
        \\        if (f == error.TimedOut) return error.TimedOut;
        \\        o.* = f;
        \\    }
        \\}
        \\// What the slots point at is set, not the slots.
        \\fn setAll(ptrs: []*u32, r: anytype) !void {
        \\    for (ptrs) |p| p.* = try r.takeInt(u32, .little);
        \\}
        \\fn valued(passed_at: usize) !u32 {
        \\    var errs: [3]E = @splat(error.Refused);
        \\    return connectAny(&errs, passed_at) catch |err| {
        \\        std.log.warn("{any}", .{errs});
        \\        return err;
        \\    };
        \\}
        \\// Named between its declaration and the call: that may fill it.
        \\fn filledFirst(passed_at: usize) !u32 {
        \\    var errs: [3]E = undefined;
        \\    @memset(&errs, error.Refused);
        \\    return connectAny(&errs, passed_at) catch |err| {
        \\        std.log.warn("{any}", .{errs});
        \\        return err;
        \\    };
        \\}
        \\// Where the failure is handled the array is written, handed on to
        \\// be filled again, or not named.
        \\fn refilled(passed_at: usize, r: anytype) !u32 {
        \\    var errs: [3]E = undefined;
        \\    const a = connectAny(&errs, passed_at) catch |err| {
        \\        errs[0] = err;
        \\        @memset(errs[1..], err);
        \\        errs = @splat(err);
        \\        return connectAny(&errs, 0);
        \\    };
        \\    var words: [4]u32 = undefined;
        \\    readAll(r, &words) catch return a;
        \\    return a + words[0];
        \\}
        \\// A function that fills nothing part way, one that is not this
        \\// file's, and a method.
        \\fn others(passed_at: usize, items: []Item, pool: anytype) !void {
        \\    var errs: [3]E = undefined;
        \\    _ = refuseAll(&errs) catch std.log.warn("{any}", .{errs});
        \\    var more: [3]E = undefined;
        \\    _ = far.connectAny(&more, passed_at) catch std.log.warn("{any}", .{more});
        \\    var third: [3]E = undefined;
        \\    _ = pool.connectAny(&third, passed_at) catch std.log.warn("{any}", .{third});
        \\    check(items) catch {};
        \\    var made: [2]Item = undefined;
        \\    check(&made) catch std.log.warn("{any}", .{made});
        \\    var ptrs: [2]*u32 = undefined;
        \\    setAll(&ptrs, pool) catch std.log.warn("{any}", .{ptrs});
        \\}
        \\// Handed over in the place of a parameter that is not filled, as
        \\// it is and not by its address, and as a slice with no memory.
        \\fn places(passed_at: usize) !void {
        \\    var from: [3]E = undefined;
        \\    var out: [3]E = @splat(error.Refused);
        \\    copyInto(&out, &from) catch std.log.warn("{any}", .{from});
        \\    var whole: [3]E = undefined;
        \\    _ = connectAny(whole, passed_at) catch std.log.warn("{any}", .{whole});
        \\    var none: []E = undefined;
        \\    _ = connectAny(none[0..], passed_at) catch std.log.warn("{any}", .{none});
        \\}
        \\// Declared outside the function: not looked for.
        \\var table: [3]E = undefined;
        \\fn shared(passed_at: usize) !u32 {
        \\    return connectAny(&table, passed_at) catch |err| {
        \\        std.log.warn("{any}", .{table});
        \\        return err;
        \\    };
        \\}
        \\
    , "");
}

test "an array's declaration is looked for a number of tokens above the call" {
    const gpa = std.testing.allocator;
    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    try source.writer.writeAll(fillers_source);
    try source.writer.writeAll("fn far(passed_at: usize) !u32 {\n    var errs: [3]E = undefined;\n");
    for (0..declared_within / 4) |_| try source.writer.writeAll("    _ = passed_at;\n");
    try source.writer.writeAll("    return connectAny(&errs, passed_at) catch |err| {\n        std.log.warn(\"{any}\", .{errs});\n        return err;\n    };\n}\n");
    const text = try gpa.dupeSentinel(u8, source.written(), 0);
    defer gpa.free(text);
    try expectUnset(text, "");
}

/// Runs the rule over `sources`, each a path and its source, checked
/// together as one run checks them, and compares one line per finding,
/// `path:line:col local <- filler`.
fn expectUnfilledAcross(sources: []const [2][:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const trees = try arena.alloc(Ast, sources.len);
    const summaries = try arena.alloc(unrun.Summary, sources.len);
    const filling = try arena.alloc([]const Filler, sources.len);
    var parsed: usize = 0;
    defer for (trees[0..parsed]) |*tree| tree.deinit(gpa);
    for (sources, trees, summaries, filling) |file, *tree, *summary, *found| {
        tree.* = try Ast.parse(gpa, file[1], .{});
        parsed += 1;
        try std.testing.expectEqual(0, tree.errors.len);
        summary.* = try unrun.summarize(gpa, arena, try std.Io.Dir.path.resolveAlloc(arena, &.{file[0]}), tree);
        found.* = try fillers(arena, tree);
    }
    var resolver: unrun.Resolver = try .init(arena, summaries);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (sources, trees, 0..) |file, *tree, f| {
        var findings: std.ArrayList(Finding) = .empty;
        try check(arena, try .init(arena, tree), &findings, .{ .fillers = filling, .resolver = &resolver, .file = f });
        for (findings.items) |finding| {
            const loc = report.location(file[1], finding.offset);
            const u = finding.detail.unset;
            try out.writer.print("{s}:{d}:{d} {s} <- {s}\n", .{ file[0], loc.line + 1, loc.column + 1, u.local, u.filler });
        }
    }
    try expect.findings(@src(), expected, out.written());
}

test "a function another file checked declares is read there, and one a file not checked declares is left (#435)" {
    try expectUnfilledAcross(&.{
        .{ "runtime/sys.zig", fillers_source },
        .{
            "db/postgres.zig",
            \\const std = @import("std");
            \\const sys = @import("../runtime/sys.zig");
            \\const far = @import("../vendor/far.zig");
            \\pub fn open(passed_at: usize, r: anytype) !u32 {
            \\    var errs: [3]sys.E = undefined;
            \\    const fd = sys.connectAny(&errs, passed_at) catch {
            \\        std.log.warn("cannot connect: {any}", .{errs[0..2]});
            \\        return error.CannotOpen;
            \\    };
            \\    // Not the parameter it fills, and a function it does not have.
            \\    var words: [4]u32 = undefined;
            \\    sys.readAll(&words, r) catch std.log.warn("{any}", .{words});
            \\    sys.close(&words) catch std.log.warn("{any}", .{words});
            \\    // A file that is not among those checked.
            \\    var more: [3]sys.E = undefined;
            \\    _ = far.connectAny(&more, passed_at) catch std.log.warn("{any}", .{more});
            \\    return fd;
            \\}
            \\
        },
    },
        \\db/postgres.zig:7:49 errs <- sys.connectAny
        \\
    );
}

test "not reported: the rest set on the way out, or all of it before the loop (#483)" {
    try expectUnset(
        \\fn attempt(errs: []E, stop: usize) E!u32 { for (errs, 0..) |*e, i| { if (i == stop) { e.* = error.TimedOut; @memset(errs[i + 1 ..], error.NotTried); return error.TimedOut; } e.* = work(i); } return 1; }
        \\fn before(errs: []E) E!u32 { @memset(errs, error.NotTried); for (errs) |*e| { try step(); e.* = work(1); } return 1; }
        \\fn run() void { var errs: [4]E = undefined; const n = attempt(&errs, 2) catch { for (errs) |e| log(e); return; }; use(n); }
        \\fn ran() void { var errs: [4]E = undefined; const n = before(&errs) catch { for (errs) |e| log(e); return; }; use(n); }
    , "");
}

test "set undefined, in a block that is over, or on one way out of two (#483)" {
    try expectUnset(
        \\fn empty(errs: []E) E!u32 { @memset(errs, undefined); for (errs) |*e| { try step(); e.* = work(1); } return 1; }
        \\fn over(errs: []E, some: bool) E!u32 { if (some) { @memset(errs, error.NotTried); } for (errs) |*e| { try step(); e.* = work(1); } return 1; }
        \\fn one(errs: []E, stop: usize) E!u32 { for (errs, 0..) |*e, i| { if (i == stop) { @memset(errs[i..], error.NotTried); return error.TimedOut; } try step(); e.* = work(i); } return 1; }
        \\fn a() void { var errs: [4]E = undefined; const n = empty(&errs) catch { for (errs) |e| log(e); return; }; use(n); }
        \\fn b() void { var errs: [4]E = undefined; const n = over(&errs, true) catch { for (errs) |e| log(e); return; }; use(n); }
        \\fn c() void { var errs: [4]E = undefined; const n = one(&errs, 2) catch { for (errs) |e| log(e); return; }; use(n); }
    ,
        \\4:79 errs <- empty
        \\5:84 errs <- over
        \\6:80 errs <- one
        \\
    );
}

test "not reported: fields, or the whole, set by a destructuring (#490)" {
    try expectUnset(
        \\const T = struct { a: u32, b: u32 = 0, c: u32 = 1 };
        \\fn fields(gpa: Allocator) !*T { const t = try gpa.create(T); t.a = 1; t.b, t.c = pair(); return t; }
        \\fn whole(gpa: Allocator) !*T { const t = try gpa.create(T); t.a = 1; t.*, const n = made(); use(n); return t; }
    , "");
}
