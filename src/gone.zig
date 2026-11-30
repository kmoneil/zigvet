//! Rule thirty-five, gone: a value read through after a statement earlier
//! in the same block released it.
//!
//!     const s = try Stream.create(gpa, 3);
//!     s.destroy();
//!     std.debug.print("{d}\n", .{s.id});
//!
//! The compiler accepts it, and a release build often prints the right
//! value, since nothing has reused the memory yet. In Debug the allocator
//! writes over what it frees, or unmaps it: a test that compared a
//! destroyed stream's `id` with what a peer had received failed with
//! `expected 1431655765, found 3` (0x55555555), and the issue's program
//! stops with a segmentation fault (#263).
//!
//! What releases is a statement of the block, alone, under `try` or as
//! `_ = ...`, of a place that is a name or a field of one (`s`,
//! `self.list`):
//!
//! - a call to one of the file's own functions that destroys a parameter
//!   itself, by freeing it (`fn destroy(s: *Stream) void
//!   { s.gpa.destroy(s); }`, called as `s.destroy()`, maybe under `defer`
//!   in the function) or by setting it `undefined` as its last statement;
//! - `a.free(x)`, `a.destroy(x)` or `a.rawFree(x, ...)` where `a` names an
//!   allocator (`gpa`, `arena`, `a`, a name with `alloc` or `factory` in
//!   it, `fba.allocator()`) and `x` does not;
//! - `x.deinit(...)` where the file writes `x`'s type as one of std's
//!   containers whose `deinit` sets it `undefined` (`std.ArrayList(T)`,
//!   the hash maps, `MultiArrayList`, `BufSet`), or as one of its own whose
//!   `deinit` destroys it.
//!
//! It is reported at the first read through `x` in a later statement of
//! the block: a field of it (`x.id`, `x.items`, a method called on it),
//! `x.*`, or an element of it. Not `x.len` or `x.ptr`, which a slice keeps
//! in the local, a slice of it, which makes a pointer and reads nothing
//! (`old_memory[0..0]`), nor `x` itself passed on or compared, which reads
//! only the address (`_ = map.remove(node)`).
//!
//! Not reported: a read after `x` is given something new (`x = .empty`,
//! `l.* = .empty`, `x = try Stream.create(...)`) or its address is taken
//! (`init(&x)`); a read in a `defer`, a nested function or a type; a second
//! release of `x`, the double free other rules report; a release on a
//! branch of its own (`if (bad) { s.destroy(); return; }`), which the read
//! after it is not on; a `deinit` of a type the file does not show, or of
//! its own that frees only what the value holds, which leaves the value
//! itself to read (`event.deinit(); const alloc = event.alloc;`); and a
//! `free` or `destroy` on what names no allocator, which may free what it
//! holds in what it is handed (`link.free(page)`) or take a handle by
//! value (`pool.destroy(handle)`, then `handle.index`).

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");
const expect = @import("expect.zig");
const kept = @import("kept.zig");
const refill = @import("refill.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const types = @import("types.zig");

/// Appends a finding for every read through a value a statement earlier in
/// its block released. Everything is allocated with `arena`.
pub fn check(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    // Most files release nothing: look before reading a node.
    for ([_][]const u8{ "destroy", "free", "deinit" }) |word| {
        if (std.mem.find(u8, tree.source, word) != null) break;
    } else return;
    var rule: Rule = .{ .arena = arena, .tree = tree, .findings = findings, .destroying = try destroyingNames(arena, tree) };
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        switch (tree.nodeTag(node)) {
            .block, .block_semicolon, .block_two, .block_two_semicolon => try rule.block(node),
            else => {},
        }
    }
}

/// A release: the call, and the place it frees, a name or a field of one.
const Release = struct { call: Node.Index, place: Node.Index };

/// What a later statement first does with a released place.
const Use = struct {
    at: Ast.TokenIndex,
    node: Node.Index,
    /// A read through it, or a store or a release that ends the search.
    read: bool,
};

const Rule = struct {
    arena: Allocator,
    tree: *const Ast,
    findings: *std.ArrayList(Finding),
    types: ?types.Types = null,
    /// The names of the file's functions that destroy a parameter
    /// (`destroyedParam`), so that a call to none of them, and no `free`,
    /// `destroy`, `rawFree` or `deinit`, is passed over at once.
    destroying: std.StringHashMapUnmanaged(void),

    fn typesOf(r: *Rule) Allocator.Error!types.Types {
        if (r.types == null) r.types = try .init(r.arena, r.tree);
        return r.types.?;
    }

    /// Checks each statement of `node`, a block, that releases a place,
    /// against the statements after it.
    fn block(r: *Rule, node: Node.Index) Allocator.Error!void {
        var buffer: [2]Node.Index = undefined;
        const statements = r.tree.blockStatements(&buffer, node).?;
        for (statements, 0..) |statement, i| {
            const release = try r.released(statement) orelse continue;
            try r.after(release, statements[i + 1 ..]);
        }
    }

    /// The release `statement` makes, alone, under `try` or as `_ = ...`:
    /// a call to one of the file's own functions that destroys a
    /// parameter, or else `releaseCall`'s, as `byStd` takes it.
    fn released(r: *Rule, statement: Node.Index) Allocator.Error!?Release {
        const tree = r.tree;
        const s = callOf(tree, statement) orelse return null;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, s).?;
        const name = calledName(tree, call.ast.fn_expr) orelse return null;
        const own = r.destroying.contains(name);
        if (!own and !isReleaseName(name)) return null;
        if (own) {
            if ((try r.typesOf()).callee(call.ast.fn_expr)) |found| {
                const fn_decl, const receiver = found;
                return ownRelease(tree, s, call, destroyedParam(tree, fn_decl) orelse return null, receiver);
            }
        }
        return r.byStd(s);
    }

    /// `releaseCall`'s release, when it is std's: `a.free(x)`,
    /// `a.destroy(x)` or `a.rawFree(x, ...)` on what names an allocator
    /// (`allocatorLike`), `x` not one itself; or `x.deinit(...)` where the
    /// file writes `x`'s type as a std container whose `deinit` sets it
    /// `undefined` (`std.ArrayList(u8)`).
    fn byStd(r: *Rule, node: Node.Index) Allocator.Error!?Release {
        const tree = r.tree;
        const call, const operand = refill.releaseCall(tree, node) orelse return null;
        const place = placeOf(tree, operand) orelse return null;
        if (isDeinit(tree, call)) {
            const type_expr = (try r.typesOf()).typeOf(place, 0) orelse return null;
            return if (isStdContainer(tree, type_expr)) .{ .call = call, .place = place } else null;
        }
        var buffer: [1]Node.Index = undefined;
        const receiver = tree.nodeData(tree.fullCall(&buffer, call).?.ast.fn_expr).node_and_token[0];
        if (!allocatorLike(tree, receiver) or allocatorLike(tree, place)) return null;
        return .{ .call = call, .place = place };
    }

    /// Reports the first read through `release`'s place in `rest`, the
    /// statements after it, when no store to the place or release of it
    /// comes first.
    fn after(r: *Rule, release: Release, rest: []const Node.Index) Allocator.Error!void {
        const tree = r.tree;
        const first = for (rest) |statement| {
            if (try r.firstUse(statement, release.place)) |use| break use;
        } else return;
        if (!first.read) return;
        const at = report.location(tree.source, tree.tokenStart(tree.firstToken(release.call)));
        try r.findings.append(r.arena, .{
            .offset = tree.tokenStart(first.at),
            .hint = "read what is needed before the release, or release it after the last read: a `defer` right after it is made keeps it there",
            .detail = .{ .gone = .{
                .read = tree.getNodeSource(first.node),
                .place = tree.getNodeSource(release.place),
                .release = tree.getNodeSource(release.call),
                .line = at.line + 1,
            } },
        });
    }

    /// What `statement` first does with `place`, in source order: reads
    /// through it, stores to it whole or takes its address, or releases it
    /// again. Not in a `defer`, a nested function or a type.
    fn firstUse(r: *Rule, statement: Node.Index, place: Node.Index) Allocator.Error!?Use {
        const tree = r.tree;
        var first: ?Use = null;
        var pending: std.ArrayList(Node.Index) = .empty;
        try pending.append(r.arena, statement);
        while (pending.pop()) |node| {
            if (kept.isNested(tree.nodeTag(node))) continue;
            if (tree.nodeTag(node) == .@"defer" or tree.nodeTag(node) == .@"errdefer") continue;
            try children.append(r.arena, tree, node, &pending);
            const use = useOf(tree, node, place) orelse continue;
            if (first == null or use.at < first.?.at) first = use;
        }
        return first;
    }
};

/// The call `statement` is, alone, under `try` or as `_ = ...`.
fn callOf(tree: *const Ast, statement: Node.Index) ?Node.Index {
    var s = statement;
    if (tree.nodeTag(s) == .assign) {
        const lhs, const rhs = tree.nodeData(s).node_and_node;
        if (!isName(tree, lhs, "_")) return null;
        s = rhs;
    }
    if (tree.nodeTag(s) == .@"try") s = tree.nodeData(s).node;
    return switch (tree.nodeTag(s)) {
        .call_one, .call_one_comma, .call, .call_comma => s,
        else => null,
    };
}

/// The release `node`, a call to a function that destroys its parameter
/// `param`, makes: the call, and the place passed for the parameter, the
/// receiver when `receiver` is 1 and `param` is 0.
fn ownRelease(tree: *const Ast, node: Node.Index, call: Ast.full.Call, param: usize, receiver: usize) ?Release {
    const argument = if (param < receiver)
        tree.nodeData(call.ast.fn_expr).node_and_token[0]
    else if (param - receiver < call.ast.params.len)
        call.ast.params[param - receiver]
    else
        return null;
    return .{ .call = node, .place = placeOf(tree, argument) orelse return null };
}

/// The names of the file's functions that destroy a parameter, as
/// `destroyedParam` finds them.
fn destroyingNames(arena: Allocator, tree: *const Ast) Allocator.Error!std.StringHashMapUnmanaged(void) {
    var names: std.StringHashMapUnmanaged(void) = .empty;
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .fn_decl) continue;
        const fn_decl: Node.Index = @fromBackingInt(@intCast(i));
        if (destroyedParam(tree, fn_decl) == null) continue;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
        try names.put(arena, tree.tokenSlice(proto.name_token orelse continue), {});
    }
    return names;
}

/// The name of the function `fn_expr` calls: `free` of `gpa.free`.
fn calledName(tree: *const Ast, fn_expr: Node.Index) ?[]const u8 {
    return switch (tree.nodeTag(fn_expr)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(fn_expr)),
        .field_access => tree.tokenSlice(tree.nodeData(fn_expr).node_and_token[1]),
        else => null,
    };
}

/// Whether `name` is one `releaseCall` takes.
fn isReleaseName(name: []const u8) bool {
    for ([_][]const u8{ "free", "destroy", "rawFree", "deinit" }) |release| {
        if (std.mem.eql(u8, name, release)) return true;
    }
    return false;
}

/// Whether `node` names an allocator, by its last name: one with `alloc`
/// or `factory` in it (`allocator`, `fba.allocator()`, `self._factory`),
/// `gpa`, `arena` or `a`. A receiver named otherwise may free what it
/// holds in what it is handed (`link.free(page)`), or take a handle by
/// value (`pool.destroy(handle)`), whose fields are the caller's own.
fn allocatorLike(tree: *const Ast, node: Node.Index) bool {
    const name = switch (tree.nodeTag(node)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(node)),
        .field_access => tree.tokenSlice(tree.nodeData(node).node_and_token[1]),
        .call_one, .call_one_comma, .call, .call_comma => name: {
            var buffer: [1]Node.Index = undefined;
            break :name calledName(tree, tree.fullCall(&buffer, node).?.ast.fn_expr) orelse return false;
        },
        else => return false,
    };
    var lower: [64]u8 = undefined;
    if (name.len > lower.len) return false;
    const folded = std.ascii.lowerString(&lower, name);
    if (std.mem.find(u8, folded, "alloc") != null or std.mem.find(u8, folded, "factory") != null) return true;
    for ([_][]const u8{ "gpa", "arena", "a" }) |short| if (std.mem.eql(u8, folded, short)) return true;
    return false;
}

/// Whether `type_expr`, maybe a pointer to one, is a std container whose
/// `deinit` sets it `undefined`, by the name it is made or declared with:
/// `std.ArrayList(u8)`, `*std.AutoHashMapUnmanaged(K, V)`, `std.BufSet`,
/// `std.array_hash_map.Auto(K, V)`.
fn isStdContainer(tree: *const Ast, type_expr: Node.Index) bool {
    const t = types.pointee(tree, type_expr) orelse type_expr;
    const named = switch (tree.nodeTag(t)) {
        .call_one, .call_one_comma, .call, .call_comma => named: {
            var buffer: [1]Node.Index = undefined;
            break :named tree.fullCall(&buffer, t).?.ast.fn_expr;
        },
        else => t,
    };
    const name = calledName(tree, named) orelse return false;
    if (std_containers.has(name)) return true;
    // `Auto` alone is anything's name; std's is `array_hash_map.Auto`.
    const namespace = namespaced_containers.get(name) orelse return false;
    if (tree.nodeTag(named) != .field_access) return false;
    const qualifier = calledName(tree, tree.nodeData(named).node_and_token[0]) orelse return false;
    return std.mem.eql(u8, qualifier, namespace);
}

/// std's containers whose `deinit` ends with `self.* = undefined` (Zig
/// 0.17.1), by the names they had before it too.
const std_containers: std.StaticStringMap(void) = .initComptime(.{
    .{"ArrayList"},        .{"ArrayListUnmanaged"},        .{"ArrayListAligned"},   .{"ArrayListAlignedUnmanaged"},
    .{"HashMap"},          .{"HashMapUnmanaged"},          .{"AutoHashMap"},        .{"AutoHashMapUnmanaged"},
    .{"StringHashMap"},    .{"StringHashMapUnmanaged"},    .{"ArrayHashMap"},       .{"ArrayHashMapUnmanaged"},
    .{"AutoArrayHashMap"}, .{"AutoArrayHashMapUnmanaged"}, .{"StringArrayHashMap"}, .{"StringArrayHashMapUnmanaged"},
    .{"MultiArrayList"},   .{"BufSet"},
});

/// The same, by the names Zig 0.17 gives them in their namespace, each
/// with that namespace (#300): `std.array_hash_map.Auto(K, V)` for
/// `std.AutoArrayHashMapUnmanaged(K, V)`, `std.array_list.Aligned(T, a)`
/// for `std.ArrayListAligned(T, a)`. Not `std.array_list.Managed`, whose
/// `deinit` takes it by value and leaves it as it was.
const namespaced_containers: std.StaticStringMap([]const u8) = .initComptime(.{
    .{ "Auto", "array_hash_map" }, .{ "String", "array_hash_map" }, .{ "Custom", "array_hash_map" },
    .{ "Aligned", "array_list" },
});

/// What `node` does with `place`, if anything: reads through it, or ends
/// the search (`ends`).
fn useOf(tree: *const Ast, node: Node.Index, place: Node.Index) ?Use {
    const read = if (readsThrough(tree, node, place)) true else if (ends(tree, node, place)) false else return null;
    return .{ .at = tree.firstToken(node), .node = node, .read = read };
}

/// Whether `node` reads through `place`: `p.id`, a method called on it,
/// `p.*` or `p[i]`. Not `p.len` or `p.ptr`, nor a slice of it, which makes
/// a pointer and reads nothing (`old_memory[0..0]`).
fn readsThrough(tree: *const Ast, node: Node.Index, place: Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .field_access => {
            const lhs, const field = tree.nodeData(node).node_and_token;
            const name = tree.tokenSlice(field);
            // A slice keeps these in the local, not in what it points at.
            return same(tree, lhs, place) and !std.mem.eql(u8, name, "len") and !std.mem.eql(u8, name, "ptr");
        },
        .deref => same(tree, tree.nodeData(node).node, place),
        .array_access => same(tree, tree.nodeData(node).node_and_node[0], place),
        else => false,
    };
}

/// Whether `node` gives `place` something new, a store to all of it or
/// the taking of its address (`covers`), or releases it again.
fn ends(tree: *const Ast, node: Node.Index, place: Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .assign => covers(tree, tree.nodeData(node).node_and_node[0], place),
        .address_of => covers(tree, tree.nodeData(node).node, place),
        .call_one, .call_one_comma, .call, .call_comma => {
            _, const operand = refill.releaseCall(tree, node) orelse return false;
            return same(tree, operand, place);
        },
        else => false,
    };
}

/// The parameter of `fn_decl` it destroys itself, as `Rule.destroyed`
/// describes.
fn destroyedParam(tree: *const Ast, fn_decl: Node.Index) ?usize {
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
    var block: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&block, tree.nodeData(fn_decl).node_and_node[1]) orelse return null;
    for (statements, 0..) |statement, i| {
        var s = statement;
        if (tree.nodeTag(s) == .@"defer") s = tree.nodeData(s).node;
        const name = freedName(tree, s, i + 1 == statements.len) orelse continue;
        var params = proto.iterate(tree);
        var index: usize = 0;
        while (params.next()) |param| : (index += 1) {
            if (std.mem.eql(u8, tree.tokenSlice(param.name_token orelse continue), name)) return index;
        }
    }
    return null;
}

/// The name `statement` frees whole: `p` of `a.destroy(p)` or
/// `a.free(p)` with `a` an allocator (`allocatorLike`), or of
/// `p.* = undefined` when it is the `last` statement, since a function
/// that starts so fills it in after (`initHeader`). Not `p` of
/// `p.deinit()`, which may free only what `p` holds.
fn freedName(tree: *const Ast, statement: Node.Index, last: bool) ?[]const u8 {
    if (tree.nodeTag(statement) == .assign) {
        const lhs, const rhs = tree.nodeData(statement).node_and_node;
        if (!last or tree.nodeTag(lhs) != .deref or !isName(tree, rhs, "undefined")) return null;
        const pointer = tree.nodeData(lhs).node;
        return if (tree.nodeTag(pointer) == .identifier) tree.tokenSlice(tree.nodeMainToken(pointer)) else null;
    }
    const call, const operand = refill.releaseCall(tree, statement) orelse return null;
    if (isDeinit(tree, call) or tree.nodeTag(operand) != .identifier or allocatorLike(tree, operand)) return null;
    var buffer: [1]Node.Index = undefined;
    if (!allocatorLike(tree, tree.nodeData(tree.fullCall(&buffer, call).?.ast.fn_expr).node_and_token[0])) return null;
    return tree.tokenSlice(tree.nodeMainToken(operand));
}

/// Whether `call` is `x.deinit(...)`.
fn isDeinit(tree: *const Ast, call: Node.Index) bool {
    var buffer: [1]Node.Index = undefined;
    const full = tree.fullCall(&buffer, call).?;
    if (tree.nodeTag(full.ast.fn_expr) != .field_access) return false;
    return std.mem.eql(u8, tree.tokenSlice(tree.nodeData(full.ast.fn_expr).node_and_token[1]), "deinit");
}

/// `node`, through parentheses, when it is a name or a field of one
/// (`s`, `self.list`).
fn placeOf(tree: *const Ast, node: Node.Index) ?Node.Index {
    var n = node;
    while (tree.nodeTag(n) == .grouped_expression) n = tree.nodeData(n).node_and_token[0];
    var part = n;
    while (true) switch (tree.nodeTag(part)) {
        .identifier => return if (isName(tree, part, "_")) null else n,
        .field_access => part = tree.nodeData(part).node_and_token[0],
        else => return null,
    };
}

/// Whether `a`, through parentheses, is written with the same tokens as
/// `place`.
fn same(tree: *const Ast, a: Node.Index, place: Node.Index) bool {
    var n = a;
    while (tree.nodeTag(n) == .grouped_expression) n = tree.nodeData(n).node_and_token[0];
    const first = tree.firstToken(n);
    const place_first = tree.firstToken(place);
    const len = tree.lastToken(n) - first;
    if (tree.lastToken(place) - place_first != len) return false;
    for (0..len + 1) |k| {
        if (!std.mem.eql(u8, tree.tokenSlice(@intCast(first + k)), tree.tokenSlice(@intCast(place_first + k)))) return false;
    }
    return true;
}

/// Whether `target`, what a store writes or `&` takes, holds all of
/// `place`: `place` itself or a name or field it is reached through, maybe
/// through `.*` (`l.* = .empty` for `l`, `self.* = .{}` for `self.list`).
fn covers(tree: *const Ast, target: Node.Index, place: Node.Index) bool {
    var n = target;
    while (true) switch (tree.nodeTag(n)) {
        .grouped_expression => n = tree.nodeData(n).node_and_token[0],
        .deref => n = tree.nodeData(n).node,
        else => break,
    };
    const first = tree.firstToken(n);
    const place_first = tree.firstToken(place);
    const len = tree.lastToken(n) - first + 1;
    const place_len = tree.lastToken(place) - place_first + 1;
    if (len > place_len) return false;
    for (0..len) |k| {
        if (!std.mem.eql(u8, tree.tokenSlice(@intCast(first + k)), tree.tokenSlice(@intCast(place_first + k)))) return false;
    }
    return len == place_len or tree.tokenTag(@intCast(place_first + len)) == .period;
}

/// Whether `node` is the identifier `name`.
fn isName(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    return tree.nodeTag(node) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), name);
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col read after release (line n)`, in source order.
fn expectGone(source: [:0]const u8, expected: []const u8) !void {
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
        const g = finding.detail.gone;
        try out.writer.print("{d}:{d} {s} after {s} (line {d})\n", .{ loc.line + 1, loc.column + 1, g.read, g.release, g.line });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a value read through after a statement before it in its block released it (#263)" {
    try expectGone(
        \\const Stream = struct {
        \\    gpa: Allocator,
        \\    id: u32,
        \\    fn create(gpa: Allocator, id: u32) !*Stream { const s = try gpa.create(Stream); s.* = .{ .gpa = gpa, .id = id }; return s; }
        \\    fn destroy(s: *Stream) void { s.gpa.destroy(s); }
        \\    fn close(s: *Stream) void { defer s.gpa.destroy(s); s.id = 0; }
        \\    fn wipe(s: *Stream) void { s.* = undefined; }
        \\};
        \\fn freeStream(gpa: Allocator, s: *Stream) void { gpa.destroy(s); }
        \\fn method(gpa: Allocator) !u32 { const s = try Stream.create(gpa, 3); s.destroy(); return s.id; }
        \\fn direct(gpa: Allocator, s: *Stream) u32 { gpa.destroy(s); return s.id; }
        \\fn deferred(s: *Stream) u32 { s.close(); return s.*.id; }
        \\fn wiped(s: *Stream) u32 { s.wipe(); return s.id; }
        \\fn byArgument(gpa: Allocator, s: *Stream) u32 { freeStream(gpa, s); return s.id; }
        \\fn slice(gpa: Allocator, buf: []u8) u8 { gpa.free(buf); return buf[0]; }
        \\fn list(gpa: Allocator, l: *std.ArrayList(u8)) usize { l.deinit(gpa); return l.items.len; }
        \\const Holder = struct { gpa: Allocator, list: std.ArrayList(u8) };
        \\fn field(self: *Holder) void { self.list.deinit(self.gpa); self.list.append(self.gpa, 1) catch {}; }
        \\fn later(gpa: Allocator, s: *Stream) void { gpa.destroy(s); if (s.id > 0) log(s.id); }
        \\fn tried(m: *std.AutoHashMapUnmanaged(u32, u32), gpa: Allocator) !void { m.deinit(gpa); try m.put(gpa, 1, 2); }
        \\fn written(gpa: Allocator, s: *Stream) void { gpa.destroy(s); s.id = 0; }
    ,
        \\10:91 s.id after s.destroy() (line 10)
        \\11:68 s.id after gpa.destroy(s) (line 11)
        \\12:49 s.* after s.close() (line 12)
        \\13:45 s.id after s.wipe() (line 13)
        \\14:76 s.id after freeStream(gpa, s) (line 14)
        \\15:64 buf[0] after gpa.free(buf) (line 15)
        \\16:78 l.items after l.deinit(gpa) (line 16)
        \\18:60 self.list.append after self.list.deinit(self.gpa) (line 18)
        \\19:65 s.id after gpa.destroy(s) (line 19)
        \\20:93 m.put after m.deinit(gpa) (line 20)
        \\21:63 s.id after gpa.destroy(s) (line 21)
        \\
    );
}

test "not reported: given something new, its address taken, a defer, a branch, the address alone, len, a deinit that frees inside" {
    try expectGone(
        \\const Conn = struct {
        \\    gpa: Allocator,
        \\    buf: []u8,
        \\    id: u32,
        \\    fn deinit(c: *Conn) void { c.gpa.free(c.buf); }
        \\    fn reset(c: *Conn) void { c.gpa.free(c.buf); c.buf = &.{}; }
        \\};
        \\fn renewed(gpa: Allocator, l: *std.ArrayList(u8)) usize { l.deinit(gpa); l.* = .empty; return l.items.len; }
        \\fn assigned(gpa: Allocator) !u32 { var s = try Stream.create(gpa, 1); s.destroy(); s = try Stream.create(gpa, 2); return s.id; }
        \\fn emptied(gpa: Allocator) usize { var l: std.ArrayList(u8) = .empty; l.deinit(gpa); l = .empty; return l.items.len; }
        \\fn rooted(self: *Self) void { self.list.deinit(self.gpa); self.* = .{}; _ = self.list.items; }
        \\fn address(gpa: Allocator) void { var l: std.ArrayList(u8) = .empty; l.deinit(gpa); init(&l); _ = l.items; }
        \\fn inDefer(gpa: Allocator, s: *Stream) void { defer log(s.id); gpa.destroy(s); }
        \\fn deferredRead(gpa: Allocator, s: *Stream) void { gpa.destroy(s); defer log(s.id); }
        \\fn branch(gpa: Allocator, s: *Stream, bad: bool) u32 { if (bad) { gpa.destroy(s); return 0; } return s.id; }
        \\fn identity(gpa: Allocator, set: *Set, node: *Node) void { gpa.destroy(node); _ = set.remove(node); }
        \\fn length(gpa: Allocator, buf: []u8) usize { gpa.free(buf); return buf.len; }
        \\fn inside(c: *Conn) u32 { c.deinit(); return c.id; }
        \\fn twice(gpa: Allocator, l: *std.ArrayList(u8)) void { l.deinit(gpa); l.deinit(gpa); }
        \\fn before(gpa: Allocator, s: *Stream) u32 { const id = s.id; gpa.destroy(s); return id; }
        \\fn sliced(a: Allocator, old_memory: []u8) []u8 { a.free(old_memory); return old_memory[0..0]; }
        \\fn byAllocator(self: *App, gpa: Allocator) void { self.window.destroy(gpa); gpa.destroy(self); }
        \\fn notAllocator(link: *Link, self: *PageList) void { link.free(self.page); _ = self.page.set; }
        \\fn handle(pool: *P, old: P.Handle) !void { try pool.destroy(old); _ = old.index; }
        \\fn otherDeinit(event: *Event) void { event.deinit(); const alloc = event.alloc; alloc.destroy(event); }
        \\fn byValue(frames: *Frames) u32 { var frame = frames.pop().?; frame.deinit(gpa); return frame.id; }
        \\const Reader = struct { a: u8, fn initHeader(self: *Reader, h: u8) void { self.* = undefined; self.a = h; } };
        \\fn initialized(r: *Reader) u8 { r.initHeader(1); return r.a; }
        \\const Holder = struct { gpa: Allocator, list: std.ArrayList(u8) };
        \\fn nested(self: *Holder) void { self.list.deinit(self.gpa); const S = struct { fn f(self: *Holder) usize { return self.list.items.len; } }; _ = S; }
    , "");
}

test "std's containers by the names Zig 0.17 gives them, in their namespace (#300)" {
    try expectGone(
        \\fn auto(gpa: Allocator) usize { var m: std.array_hash_map.Auto(u32, u32) = .empty; m.deinit(gpa); return m.count(); }
        \\fn string(gpa: Allocator, m: *std.array_hash_map.String(u32)) void { m.deinit(gpa); _ = m.get("a"); }
        \\fn custom(gpa: Allocator, m: *std.array_hash_map.Custom(u32, u32, Ctx, true)) usize { m.deinit(gpa); return m.count(); }
        \\fn aligned(gpa: Allocator, l: *std.array_list.Aligned(u8, null)) usize { l.deinit(gpa); return l.items.len; }
        \\fn imported(gpa: Allocator, m: *array_hash_map.Auto(u32, u32)) usize { m.deinit(gpa); return m.count(); }
    ,
        \\1:106 m.count after m.deinit(gpa) (line 1)
        \\2:89 m.get after m.deinit(gpa) (line 2)
        \\3:109 m.count after m.deinit(gpa) (line 3)
        \\4:96 l.items after l.deinit(gpa) (line 4)
        \\5:94 m.count after m.deinit(gpa) (line 5)
        \\
    );
}

test "not reported: those names in another namespace or none, and a managed list, whose deinit leaves it be (#300)" {
    try expectGone(
        \\fn other(gpa: Allocator, m: *cache.Auto(u32)) usize { m.deinit(gpa); return m.count(); }
        \\fn bare(gpa: Allocator, m: *Auto(u32, u32)) usize { m.deinit(gpa); return m.count(); }
        \\fn list(gpa: Allocator, l: *mine.array_list.Custom(u8)) usize { l.deinit(gpa); return l.items.len; }
        \\fn managed(l: *std.array_list.Managed(u8)) usize { l.deinit(); return l.items.len; }
    , "");
}
test "the message and the hint" {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa,
        \\fn main(gpa: Allocator) !void {
        \\    const s = try Stream.create(gpa, 3);
        \\    s.destroy();
        \\    std.debug.print("{d}\n", .{s.id});
        \\}
        \\const Stream = struct {
        \\    gpa: Allocator,
        \\    id: u32,
        \\    fn create(gpa: Allocator, id: u32) !*Stream { const s = try gpa.create(Stream); s.* = .{ .gpa = gpa, .id = id }; return s; }
        \\    fn destroy(s: *Stream) void { s.gpa.destroy(s); }
        \\};
    , .{});
    defer tree.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), &tree, &findings);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        try report.writeMessage(&out.writer, finding);
        try out.writer.print("\n{s}\n", .{finding.hint});
    }
    try expect.findings(@src(),
        \\`s.id` reads through `s` after `s.destroy()` on line 3 released it: Debug's allocator writes over freed memory or unmaps it, and a release build reads whatever was put there since
        \\read what is needed before the release, or release it after the last read: a `defer` right after it is made keeps it there
        \\
    , out.written());
}
