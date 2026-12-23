//! Rule twenty-four, narrow: a narrow unsigned integer plus or times a
//! constant as a slice's bound, an index or a call's argument, or stored
//! where a wider type is written, computed in its own narrow type.
//!
//!     if (offset == 0 or @as(usize, offset) + 6 > sub.len) return null;
//!     if (std.mem.readInt(u16, sub[offset + 4 ..][0..2], .big) != 0x8000) return null;
//!
//! Zig computes `offset + 4` in `offset`'s type, `u16`, and widens only the
//! result to the `usize` the slice takes. The check above is widened and
//! passes for `offset` 0xFFFC to 0xFFFF in a slice of 64 KB or more; the
//! index is not, and overflows: a panic in Debug and ReleaseSafe, the
//! wrong bytes in ReleaseFast and ReleaseSmall.
//!
//! What is reported is `x + k`, `k + x`, `x * k` or `k * x`, with `k` a
//! number literal and `x` an unsigned integer narrower than 32 bits (`u8`,
//! `u16`), as declared (`ints.declaredType`) or as a read off the wire
//! makes it (`hsd.decode(u8)`, `try r.takeByte()`: `readOf`), with the
//! constants added or multiplied onto it after (`len + 2 + 1`: `chain`).
//! Anywhere in a slice's start or end or an index (`sub[x + 4 ..]`,
//! `points[start .. end + 1]`, `table[i * 2]`), or in a call's argument,
//! through the arithmetic around it but not into a call or a cast. Only in
//! a function that also treats `x` itself, the same tokens, as an offset
//! into a slice longer than its type counts: it widens it (`@as(usize,
//! x)`, or any wider unsigned type, or a local declared wider with `x` as
//! its initializer, `const end: usize = x;`), or compares it with or
//! subtracts it from a `.len` (`x > sub.len`, `sub.len - x`). And not when
//! the function compares `x` with a constant (`if (level > 6) return
//! null;`), a short array's `.len` among them, or `switch`es on it with a
//! range, which bounds it; nor when what makes `x` holds it under where the
//! sum overflows, `pkt[0] & 0x0f` and the like (`madeAtMost`, #497). A narrow index written alone is as
//! often bounded by a loop or a table's size: over the standard library,
//! eleven application repos and fourteen public projects, 29 of them, none
//! a bug. Not `+%`, which wraps on purpose.
//!
//! A call's argument (#368) is widened where the parameter it is given to
//! is declared wider (`ensure(len + 3)` with `fn ensure(amt: usize)`), or
//! may be where the file does not declare the call (`hsd.ensure(len + 3)`).
//! There `x` is a length or an offset also where the function slices with
//! it alone (`buf[0..len]`) or passes it alone to a call that is not
//! declared narrow (`hsd.slice(len)`): `argument`. A declared parameter
//! with no such use was five reports over the same code, none reachable.
//! Not a parameter declared no wider, a call generic over `x`'s type
//! (`intRangeLessThan(u8, x + 1, n)`), or a sum the function also gives a
//! narrow parameter, where it must fit anyway.
//!
//! A function another file checked in the same run declares is read there
//! (#395): `table.parse(data, held + 2)` with `count: u16` in table.zig is
//! narrow by design. One of a file imported by path that is not among
//! those checked cannot be read, and is left: the rule misses rather than
//! reports. Nor is `x` a length where a test's `expect...` takes it alone,
//! which only compares it.
//!
//! A sum stored where a wider unsigned type is written (#418) is reported
//! with nothing else asked of the function, since the wider type is what
//! says the sum can pass the narrow one's top:
//!
//!     const Base = struct { num: u32, den: u32 };
//!     return .{ .num = 1 + std.mem.readInt(u16, bytes[0..2], .little), ... };
//!
//! A declaration with its type written (`const sum: u32 = a + 1;`), an
//! assignment to a name or a field declared so (`self.num = a + 1;`), or a
//! field of a struct initializer, of a struct this file declares or
//! another file checked does: the struct the initializer names, or for
//! `.{ ... }` the one the function returns, a declaration or the place
//! assigned to is declared with, or a field of an initializer around it is
//! (`stored`). Over the same code that is one place, a COFF header's
//! `20 + optional_header_size` into a `usize`. Not an operand that is
//! itself a cast (`@as(u8, bits) + 3`), whose author chose the type. The
//! same sum returned from a function declared wider, or inside
//! `@as(u32, ...)`, was three places there, none a bug, and is left.
//!
//! So is a sum passed as the value of a call that names a wider type for
//! it (#442): `std.mem.writeInt(u32, out, 48000 * x, .little)`, a writer's
//! `writeInt(u32, x * 4, .little)`, or a function the run can read whose
//! parameter has the type an earlier one is given (`fn int(f: *File,
//! comptime T: type, value: T)` called as `f.int(u32, 48000 * x)`):
//! `named`. The `u32` on the same line reads as if it covered the product,
//! and covers only its result.
//!
//! Nowhere is an operand reported that the syntax shows is known at
//! compile time (`known`): Zig makes the sum then, and one that overflows
//! does not compile.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");
const expect = @import("expect.zig");
const ints = @import("ints.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const types = @import("types.zig");
const Types = types.Types;
const unrun = @import("unrun.zig");

/// Appends a finding for every narrow sum or product of a constant that
/// slices, indexes, is passed to a wider parameter or is stored in a wider
/// place, reading a function or a struct another file declares in
/// `elsewhere` when the run has one. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding), elsewhere: ?Elsewhere) Allocator.Error!void {
    const tree = t.tree;
    var r: Rule = .{ .arena = arena, .tree = tree, .findings = findings, .elsewhere = elsewhere, .types = t };
    var candidates: std.ArrayList(Node.Index) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        switch (tree.nodeTag(node)) {
            .slice_open, .slice, .slice_sentinel => {
                candidates.clearRetainingCapacity();
                const full = tree.fullSlice(node).?;
                try arithmetic(arena, tree, full.ast.start, &candidates);
                if (full.ast.end.unwrap()) |end| try arithmetic(arena, tree, end, &candidates);
                try r.consider(candidates.items, .index);
            },
            .array_access => {
                candidates.clearRetainingCapacity();
                try arithmetic(arena, tree, tree.nodeData(node).node_and_node[1], &candidates);
                try r.consider(candidates.items, .index);
            },
            .call_one, .call_one_comma, .call, .call_comma => {
                var buffer: [1]Node.Index = undefined;
                const call = tree.fullCall(&buffer, node).?;
                for (call.ast.params, 0..) |arg, index| {
                    candidates.clearRetainingCapacity();
                    try arithmetic(arena, tree, arg, &candidates);
                    try r.consider(candidates.items, .{ .argument = .{ .call = node, .index = index } });
                }
            },
            .simple_var_decl, .local_var_decl, .global_var_decl => {
                const decl = tree.fullVarDecl(node).?;
                // Only an unsigned integer can be the wider place.
                if (widthOf(tree, decl.ast.type_node.unwrap() orelse continue) == null) continue;
                candidates.clearRetainingCapacity();
                try arithmetic(arena, tree, decl.ast.init_node.unwrap() orelse continue, &candidates);
                try r.consider(candidates.items, .{ .local = node });
            },
            .assign => {
                candidates.clearRetainingCapacity();
                try arithmetic(arena, tree, tree.nodeData(node).node_and_node[1], &candidates);
                try r.consider(candidates.items, .{ .assigned = node });
            },
            .struct_init_one, .struct_init_one_comma, .struct_init_dot_two, .struct_init_dot_two_comma, .struct_init_dot, .struct_init_dot_comma, .struct_init, .struct_init_comma => {
                var buffer: [2]Node.Index = undefined;
                for (tree.fullStructInit(&buffer, node).?.ast.fields) |value| {
                    candidates.clearRetainingCapacity();
                    try arithmetic(arena, tree, value, &candidates);
                    try r.consider(candidates.items, .{ .field = .{ .init = node, .value = value } });
                }
            },
            else => {},
        }
    }
}

const Rule = struct {
    arena: Allocator,
    tree: *const Ast,
    findings: *std.ArrayList(Finding),
    elsewhere: ?Elsewhere,
    types: Types,
    /// What each function with a candidate says, read once (`Reading`).
    readings: std.AutoHashMapUnmanaged(Node.Index, Reading) = .empty,

    fn reading(r: *Rule, function: Node.Index) Allocator.Error!Reading {
        if (r.readings.get(function)) |read| return read;
        const read: Reading = try .of(r.arena, r.tree, function);
        try r.readings.put(r.arena, function, read);
        return read;
    }

    fn consider(r: *Rule, candidates: []const Node.Index, site: Site) Allocator.Error!void {
        const tree = r.tree;
        for (candidates) |candidate| {
            const x, const k = withConstant(tree, candidate) orelse continue;
            const t = r.types;
            const c: Calls = .{ .t = t, .arena = r.arena, .elsewhere = r.elsewhere };
            const narrow = narrowType(t, x) orelse continue;
            if (narrow.bits >= 32) continue;
            if (known(t, x)) continue;
            const function = t.enclosingFn(candidate) orelse continue;
            const top, const constant = chain(tree, t.parents, candidate, k);
            const overflows_at = overflowsAt(tree.nodeTag(top), constant, narrow.bits);
            if (madeAtMost(t, x, 0)) |most| if (most < overflows_at orelse std.math.maxInt(u64)) continue;
            const into, const target = try widened(r, c, site, function, top, x, narrow) orelse continue;
            try r.findings.append(r.arena, .{
                .offset = tree.tokenStart(tree.firstToken(top)),
                .hint = try hint(r.arena, tree, top, x, target),
                .detail = .{ .narrow = .{
                    .expression = tree.getNodeSource(top),
                    .operand = tree.getNodeSource(x),
                    .type = narrow.name,
                    .overflows_at = overflows_at,
                    .into = into,
                } },
            });
        }
    }
};

/// Where a candidate is written: a slice's bound or an index, argument
/// `index` of `call`, or a place whose type is written.
const Site = union(enum) {
    index,
    argument: struct { call: Node.Index, index: usize },
    /// The value of this declaration, which writes its type.
    local: Node.Index,
    /// The value of this assignment.
    assigned: Node.Index,
    /// The value `value` of a field of the struct initializer `init`.
    field: struct { init: Node.Index, value: Node.Index },
};

/// What a finding says of where a sum is widened, and the type it is
/// widened to.
const Widened = struct { Finding.Narrow.Into, []const u8 };

/// What widens `sum`, written at `site` in `function` with `x` its narrow
/// operand: an index, where the function says `x` is an offset
/// (`uses.offset`); a call (`argument`); or a place declared wider
/// (`stored`). Null where the function compares `x` with a number literal,
/// which bounds it.
fn widened(r: *Rule, c: Calls, site: Site, function: Node.Index, sum: Node.Index, x: Node.Index, narrow: Width) Allocator.Error!?Widened {
    switch (site) {
        .index, .argument => {
            const reading = try r.reading(function);
            const uses = try reading.uses(r.arena, r.types, x, narrow.bits);
            if (uses.bounded) return null;
            return switch (site) {
                .index => if (uses.offset != null) .{ .index, "usize" } else null,
                .argument => |a| argument(c, reading, a.call, a.index, sum, x, narrow, uses),
                .local, .assigned, .field => unreachable,
            };
        },
        .local, .assigned, .field => {
            // Before the function is read: few sums are stored wider.
            const place = try stored(c, site, x, narrow) orelse return null;
            return if ((try (try r.reading(function)).uses(r.arena, r.types, x, narrow.bits)).bounded) null else place;
        },
    }
}

/// The place `site` stores a sum of `x` in, where it is declared an
/// unsigned integer type wider than `x`'s: the wider type written there is
/// what says the sum can pass the narrow one's top (#418). A declaration
/// with its type written (`const sum: u32 = a + 1;`), an assignment to a
/// name or a field declared so (`self.num = a + 1;`), or a field of a
/// struct initializer (`.num = a + 1`: `fieldOf`). Null for a place
/// declared no wider, one whose type nothing shows, and an operand that is
/// itself a cast (`@as(u8, bits) + 3`), whose author chose the type the
/// sum is made in: the standard library's inflate adds 3 to a `u3` it
/// widens to a `u8` so.
fn stored(c: Calls, site: Site, x: Node.Index, narrow: Width) Allocator.Error!?Widened {
    const t = c.t;
    const tree = t.tree;
    if (isCast(tree, x)) return null;
    switch (site) {
        .index, .argument => unreachable,
        .local => |node| {
            const decl = tree.fullVarDecl(node).?;
            const type_expr = decl.ast.type_node.unwrap().?;
            if (!wider(tree, type_expr, narrow.bits)) return null;
            const written = tree.getNodeSource(type_expr);
            return .{ .{ .place = .{ .name = tree.tokenSlice(decl.ast.mut_token + 1), .type = written } }, written };
        },
        .assigned => |node| {
            const place = tree.nodeData(node).node_and_node[0];
            const type_expr = ints.declaredType(t, place, 0) orelse return null;
            if (!wider(tree, type_expr, narrow.bits)) return null;
            const written = tree.getNodeSource(type_expr);
            return .{ .{ .place = .{ .name = tree.getNodeSource(place), .type = written } }, written };
        },
        .field => |f| {
            const declared = try fieldOf(c, f.init, f.value) orelse return null;
            if (declared.bits <= narrow.bits) return null;
            return .{ .{ .field = .{ .name = declared.name, .type = declared.type } }, declared.type };
        },
    }
}

/// Whether `x` is `@as(T, ...)`.
fn isCast(tree: *const Ast, x: Node.Index) bool {
    return switch (tree.nodeTag(x)) {
        .builtin_call_two, .builtin_call_two_comma => std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(x)), "@as"),
        else => false,
    };
}

/// Whether the syntax shows `x` is known at compile time, where Zig makes
/// the sum too and one that overflows does not compile: a local `const`
/// set to a number, or a name, or a field of one, that is a `comptime`
/// parameter or a constant of a container (`const depth: u8 = 12;` at the
/// top of a file). The standard library's ML-KEM takes `2 * eta` of a
/// `comptime eta: u8` so.
pub fn known(t: Types, x: Node.Index) bool {
    const tree = t.tree;
    var root = x;
    while (tree.nodeTag(root) == .field_access) root = ints.unparen(tree, tree.nodeData(root).node_and_token[0]);
    if (tree.nodeTag(root) != .identifier) return false;
    // A parameter first: it is found without reading the block.
    if (comptimeParameter(t, root)) |is_comptime| return is_comptime;
    if (t.localInit(root)) |value| return root == x and constantNumber(t, value);
    return containerConstant(t, root);
}

/// The most `x` can be by what makes it, itself or as what a `const` is
/// given, through a cast (#497): `e & k`, `e % k` or `@min(e, k)` with `k` a
/// constant, or `e >> k` of an `e` whose width shows. Null when nothing
/// there holds it.
fn madeAtMost(t: Types, x: Node.Index, depth: u8) ?u64 {
    const tree = t.tree;
    if (depth > 4) return null;
    const n = ints.unparen(tree, x);
    switch (tree.nodeTag(n)) {
        .identifier => return madeAtMost(t, t.constInit(n) orelse return null, depth + 1),
        .bit_and => {
            const lhs, const rhs = tree.nodeData(n).node_and_node;
            return ints.constant(t, rhs, 0) orelse ints.constant(t, lhs, 0);
        },
        .mod => return (ints.constant(t, tree.nodeData(n).node_and_node[1], 0) orelse return null) -| 1,
        .shr => return shiftedAtMost(t, n),
        .builtin_call_two, .builtin_call_two_comma => {
            var buffer: [2]Node.Index = undefined;
            const params = tree.builtinCallParams(&buffer, n).?;
            const name = tree.tokenSlice(tree.nodeMainToken(n));
            if (std.mem.eql(u8, name, "@min")) {
                return for (params) |param| {
                    if (ints.constant(t, param, 0)) |k| break k;
                } else null;
            }
            return if (casts.has(name) and params.len > 0) madeAtMost(t, params[params.len - 1], depth + 1) else null;
        },
        else => return null,
    }
}

const casts: std.StaticStringMap(void) = .initComptime(.{ .{"@as"}, .{"@intCast"}, .{"@truncate"} });

/// The most `e >> k` can be, with `k` a constant and an `e` whose width
/// the file shows: 15 of `b >> 4` with `b: u8`.
fn shiftedAtMost(t: Types, node: Node.Index) ?u64 {
    const lhs, const rhs = t.tree.nodeData(node).node_and_node;
    const from = narrowType(t, ints.unparen(t.tree, lhs)) orelse return null;
    const shift = ints.constant(t, rhs, 0) orelse return null;
    if (shift >= from.bits or from.bits > 64) return null;
    return (@as(u64, std.math.maxInt(u64)) >> @intCast(64 - from.bits)) >> @intCast(shift);
}

/// Whether `value` is a number that initializes a `const`.
fn constantNumber(t: Types, value: Node.Index) bool {
    const tree = t.tree;
    if (tree.nodeTag(ints.unparen(tree, value)) != .number_literal) return false;
    const decl = tree.fullVarDecl(t.parents[@backingInt(value)].unwrap() orelse return false) orelse return false;
    return tree.tokenTag(decl.ast.mut_token) == .keyword_const;
}

/// Whether the parameter `use`, an identifier, names is a `comptime` one:
/// of the function around it, or of one around that, whose `comptime`
/// parameters a function declared inside it reads. Null when it names no
/// parameter.
fn comptimeParameter(t: Types, use: Node.Index) ?bool {
    const tree = t.tree;
    const name = tree.tokenSlice(tree.nodeMainToken(use));
    var function = t.enclosingFn(use);
    while (function) |fn_decl| : (function = t.enclosingFn(fn_decl)) {
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
        var params = proto.iterate(tree);
        while (params.next()) |param| {
            if (!std.mem.eql(u8, tree.tokenSlice(param.name_token orelse continue), name)) continue;
            return tree.tokenTag(param.comptime_noalias orelse return false) == .keyword_comptime;
        }
    }
    return null;
}

/// Whether `use`, an identifier, names a constant of a container around
/// it, which Zig knows at compile time. Not one declared a pointer, whose
/// fields are read when the program runs (`const live: *State = &state;`).
fn containerConstant(t: Types, use: Node.Index) bool {
    const tree = t.tree;
    const name = tree.tokenSlice(tree.nodeMainToken(use));
    var around = t.enclosingContainer(use);
    while (around) |container| : (around = t.enclosingContainer(container)) {
        const decl = tree.fullVarDecl(t.member(container, .variable, name) orelse continue).?;
        if (tree.tokenTag(decl.ast.mut_token) != .keyword_const or decl.ast.init_node == .none) return false;
        return tree.fullPtrType(decl.ast.type_node.unwrap() orelse return true) == null;
    }
    return false;
}

/// The field that `value` gives in the struct initializer `init`, where it
/// is declared an unsigned integer type: by a struct of the file, or by
/// one of another file checked (`Elsewhere.field`).
fn fieldOf(c: Calls, init: Node.Index, value: Node.Index) Allocator.Error!?Declared {
    const t = c.t;
    const tree = t.tree;
    const type_expr = madeBy(t, init, 0) orelse return null;
    const name = tree.tokenSlice(tree.firstToken(value) - 2);
    if (t.containerOf(type_expr, 0)) |container| {
        const declared = t.fieldTypeOf(container, name) orelse return null;
        return .{ .name = name, .type = tree.getNodeSource(declared), .bits = widthOf(tree, declared) orelse return null };
    }
    const e = c.elsewhere orelse return null;
    return e.field(c.arena, t, type_expr, name);
}

/// The type the file writes for what the struct initializer `init` makes:
/// the one it names (`Base{ ... }`), or for `.{ ... }` the one the place it
/// is written in is declared with (`placed`), through an optional.
fn madeBy(t: Types, init: Node.Index, depth: u8) ?Node.Index {
    const tree = t.tree;
    var buffer: [2]Node.Index = undefined;
    const full = tree.fullStructInit(&buffer, init) orelse return null;
    if (full.ast.type_expr.unwrap()) |type_expr| return type_expr;
    const type_expr = placed(t, init, depth) orelse return null;
    return if (tree.nodeTag(type_expr) == .optional_type) tree.nodeData(type_expr).node else type_expr;
}

/// The type the file writes for the place `.{ ... }` is written in: what
/// the function returns, a declaration's annotation, what it is assigned
/// to, or the field of a struct initializer around it, of a struct the
/// file declares.
fn placed(t: Types, init: Node.Index, depth: u8) ?Node.Index {
    const tree = t.tree;
    if (depth > 4) return null;
    const parent = t.parents[@backingInt(init)].unwrap() orelse return null;
    switch (tree.nodeTag(parent)) {
        .@"return" => return types.returned(tree, t.enclosingFn(parent) orelse return null),
        .simple_var_decl, .local_var_decl, .global_var_decl => return tree.fullVarDecl(parent).?.ast.type_node.unwrap(),
        .assign => {
            const place, const value = tree.nodeData(parent).node_and_node;
            return if (value == init) ints.declaredType(t, place, 0) else null;
        },
        .struct_init_one, .struct_init_one_comma, .struct_init_dot_two, .struct_init_dot_two_comma, .struct_init_dot, .struct_init_dot_comma, .struct_init, .struct_init_comma => {
            const container = t.containerOf(madeBy(t, parent, depth + 1) orelse return null, 0) orelse return null;
            return t.fieldTypeOf(container, tree.tokenSlice(tree.firstToken(init) - 2));
        },
        else => return null,
    }
}

/// What the rule reads a call's parameters with: the file's types, and
/// what the other files checked declare, when the run has them.
const Calls = struct {
    t: Types,
    arena: Allocator,
    elsewhere: ?Elsewhere,
};

/// Where `sum`, passed as argument `index` of `call` with `x` its narrow
/// operand, is widened, and the type it is widened to: a parameter of a
/// function the file or another file checked declares, declared wider than
/// `x`; or an argument of a call nothing shows. Either only where the
/// function also takes `x` itself for a length or an offset, which says it
/// ranges over its whole type (`uses.offset`, `Reading.lengthUse`). Null for a
/// parameter declared no wider, a function of a file that is not checked,
/// a call generic over `x`'s type (`intRangeLessThan(u8, x + 1, n)`), a sum
/// the function also passes to a parameter declared no wider, which keeps
/// it narrow by design (`indent + 4` to the function's own `indent: u8`),
/// or nothing that says `x` is a length.
fn argument(c: Calls, reading: Reading, call_node: Node.Index, index: usize, sum: Node.Index, x: Node.Index, narrow: Width, uses: Uses) Allocator.Error!?Widened {
    const tree = c.t.tree;
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, call_node).?;
    if (takesType(tree, call, narrow.name)) return null;
    const callee = tree.getNodeSource(call.ast.fn_expr);
    const parameter: ?Declared = switch (try parameterOf(c, call, index)) {
        .unknown => if (writeIntType(tree, call, index)) |type_arg| return named(tree, call, type_arg, x, narrow) else null,
        .other => return null,
        .declared => |declared| if (declared.bits > narrow.bits) declared else return null,
        .generic => |back| return if (back > index) null else named(tree, call, call.ast.params[index - back], x, narrow),
    };
    if (try reading.keptNarrow(c, sum, narrow.bits)) return null;
    const use = tree.getNodeSource(uses.offset orelse try reading.lengthUse(c, x, narrow) orelse return null);
    const p = parameter orelse return .{ .{ .argument = .{ .callee = callee, .use = use } }, "usize" };
    return .{ .{ .parameter = .{ .function = callee, .name = p.name, .type = p.type, .use = use } }, p.type };
}

/// What widens a sum of `x` that `call` is given as the value of the type
/// it names in `type_arg`, where that is an unsigned integer type wider
/// than `x`'s (#442): `std.mem.writeInt(u32, out, 48000 * x, .little)`
/// makes the product in `x`'s `u16` and widens the result. The wider type
/// written in the call is what says the value can pass the narrow one's
/// top, as one written on a declaration is (`stored`), and nothing else is
/// asked of the function. Null for a type no wider, where the sum is
/// narrow by design, and an operand that is itself a cast.
fn named(tree: *const Ast, call: Ast.full.Call, type_arg: Node.Index, x: Node.Index, narrow: Width) ?Widened {
    const wide = unsignedType(tree, type_arg) orelse return null;
    if (wide.bits <= narrow.bits or isCast(tree, x)) return null;
    return .{ .{ .named = .{ .callee = tree.getNodeSource(call.ast.fn_expr), .type = wide.name } }, wide.name };
}

/// The type `call` names for its argument `index`, when it is a
/// `writeInt` and `index` its value: `T` of
/// `std.mem.writeInt(T, buffer, value, endian)` and of a writer's
/// `w.writeInt(T, value, endian)`.
fn writeIntType(tree: *const Ast, call: Ast.full.Call, index: usize) ?Node.Index {
    if (!std.mem.eql(u8, calleeName(tree, call) orelse return null, "writeInt")) return null;
    const args = call.ast.params;
    if (args.len != 3 and args.len != 4) return null;
    return if (index == args.len - 2) args[0] else null;
}

/// Whether `call` is given the type `name` as an argument, as a generic
/// read or a range of `name`'s values is: `intRangeLessThan(u8, x + 1, n)`.
/// Not an allocation (a name with `alloc` or `Alloc` in it), whose type is
/// what it allocates and whose count is a `usize`: `gpa.alloc(u8, n + 1)`.
fn takesType(tree: *const Ast, call: Ast.full.Call, name: []const u8) bool {
    const callee = calleeName(tree, call) orelse "";
    if (std.mem.find(u8, callee, "alloc") != null or std.mem.find(u8, callee, "Alloc") != null) return false;
    for (call.ast.params) |arg| {
        const n = ints.unparen(tree, arg);
        if (tree.nodeTag(n) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(n)), name)) return true;
    }
    return false;
}

/// What takes an argument of a call, as far as the files show.
const Parameter = union(enum) {
    /// Nothing shows the function: one of the standard library, or a
    /// method of a type the file does not write.
    unknown,
    /// No parameter of an unsigned integer type: none at that place,
    /// `anytype` or another type, or a function of a file imported by
    /// path that is not checked, which cannot be read.
    other,
    /// A parameter declared an unsigned integer type.
    declared: Declared,
    /// A parameter declared with the type an earlier parameter is given
    /// (`fn int(f: *File, comptime T: type, value: T)`): how many
    /// parameters before it that `comptime T: type` is.
    generic: usize,
};

/// A parameter declared an unsigned integer type: its name and type as
/// written, and that type's bits, `usize` taken as 64.
const Declared = struct { name: []const u8, type: []const u8, bits: u16 };

/// The parameter argument `index` of `call` is given to, a method's
/// receiver counted: of a function the file declares (`Types.callee`), or
/// of one another file checked declares (`Elsewhere`).
fn parameterOf(c: Calls, call: Ast.full.Call, index: usize) Allocator.Error!Parameter {
    const t = c.t;
    const tree = t.tree;
    const fn_decl, const offset = t.callee(call.ast.fn_expr) orelse {
        const e = c.elsewhere orelse return .unknown;
        return e.parameter(c.arena, t, call.ast.fn_expr, index);
    };
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
    var params = proto.iterate(tree);
    var i: usize = 0;
    while (params.next()) |param| : (i += 1) {
        if (i == index + offset) return declaredAs(tree, proto, param, i);
    }
    return .other;
}

/// `param`, parameter `index` of `proto`, as `Parameter` reads it.
fn declaredAs(tree: *const Ast, proto: Ast.full.FnProto, param: Ast.full.FnProto.Param, index: usize) Parameter {
    const type_expr = param.type_expr orelse return .other;
    return .{ .declared = .{
        .name = if (param.name_token) |token| tree.tokenSlice(token) else "_",
        .type = tree.getNodeSource(type_expr),
        .bits = widthOf(tree, type_expr) orelse return typedBy(tree, proto, type_expr, index),
    } };
}

/// For `declaredAs`, a parameter whose type `type_expr` is a name: `generic`
/// where an earlier parameter of `proto` is that name, declared
/// `comptime T: type`.
fn typedBy(tree: *const Ast, proto: Ast.full.FnProto, type_expr: Node.Index, index: usize) Parameter {
    if (tree.nodeTag(type_expr) != .identifier) return .other;
    const name = tree.tokenSlice(tree.nodeMainToken(type_expr));
    var params = proto.iterate(tree);
    var i: usize = 0;
    while (params.next()) |param| : (i += 1) {
        if (i == index) break;
        const token = param.name_token orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(token), name)) continue;
        const type_of = param.type_expr orelse return .other;
        if (!std.mem.eql(u8, tree.getNodeSource(type_of), "type")) return .other;
        return .{ .generic = index - i };
    }
    return .other;
}

/// What the parameter argument `index` of `call` is given to does with a
/// value `bits` wide: `unknown` for a call nothing shows, `wider` for a
/// parameter declared wider, and `narrow` for one declared no wider, an
/// `anytype`, an argument past the last parameter, and a function of a
/// file that is not checked.
fn widens(c: Calls, call: Ast.full.Call, index: usize, bits: u16) Allocator.Error!enum { unknown, wider, narrow } {
    return switch (try parameterOf(c, call, index)) {
        .unknown => .unknown,
        .other, .generic => .narrow,
        .declared => |declared| if (declared.bits > bits) .wider else .narrow,
    };
}

/// What the run knows of the other files checked with this one: the
/// parameters of an unsigned integer type each file's functions declare
/// and the fields of one its structs declare, by the file's place among
/// them, where a name written in this one leads, and this file's place.
pub const Elsewhere = struct {
    params: []const []const Param,
    fields: []const []const Field,
    resolver: *unrun.Resolver,
    file: usize,

    /// The field `name` of the struct `type_expr` names, which is no
    /// struct of this file, where it is declared an unsigned integer
    /// type: as another file checked declares it at its top, reached
    /// through the constants that import it (`timing.Base`), or as a field
    /// of a file that is a struct itself. Null for anything else, a file
    /// that is not checked among them.
    fn field(e: Elsewhere, arena: Allocator, t: Types, type_expr: Node.Index, name: []const u8) Allocator.Error!?Declared {
        const place = switch (try e.resolver.leadElsewhere(arena, e.file, t.tree, type_expr) orelse return null) {
            .unchecked => return null,
            .place => |place| place,
        };
        const container = switch (place.names.len) {
            0 => "",
            1 => place.names[0],
            else => return null,
        };
        for (e.fields[place.file]) |f| {
            if (!std.mem.eql(u8, f.name, name) or !std.mem.eql(u8, f.container, container)) continue;
            return .{ .name = f.name, .type = f.type, .bits = f.bits };
        }
        return null;
    }

    /// The parameter argument `index` of the function `fn_expr` calls,
    /// which is no function of this file, takes: as another file checked
    /// declares it, reached through the constants that import it
    /// (`table.parse(...)`), or a method of a type another file declares,
    /// the receiver's type as this file writes it (`d: *Decoder`). `other`
    /// for one of a file imported by path that is not among those checked,
    /// which cannot be read: the rule misses rather than reports.
    fn parameter(e: Elsewhere, arena: Allocator, t: Types, fn_expr: Node.Index, index: usize) Allocator.Error!Parameter {
        const tree = t.tree;
        if (try e.resolver.leadElsewhere(arena, e.file, tree, fn_expr)) |lead| return switch (lead) {
            .unchecked => .other,
            .place => |place| switch (place.names.len) {
                1 => e.find(place.file, "", place.names[0], index),
                2 => e.find(place.file, place.names[0], place.names[1], index),
                else => .other,
            },
        };
        if (tree.nodeTag(fn_expr) != .field_access) return .unknown;
        const receiver, const name = tree.nodeData(fn_expr).node_and_token;
        const type_expr = t.typeOf(receiver, 0) orelse return .unknown;
        const lead = try e.resolver.leadElsewhere(arena, e.file, tree, types.pointee(tree, type_expr) orelse type_expr) orelse return .unknown;
        const place = switch (lead) {
            .unchecked => return .other,
            .place => |place| place,
        };
        // A method: the receiver is its first parameter.
        return switch (place.names.len) {
            0 => e.find(place.file, "", tree.tokenSlice(name), index + 1),
            1 => e.find(place.file, place.names[0], tree.tokenSlice(name), index + 1),
            else => .other,
        };
    }

    /// Parameter `index` of the function `name` that `file` declares in
    /// `container`, where it is of an unsigned integer type.
    fn find(e: Elsewhere, file: usize, container: []const u8, name: []const u8, index: usize) Parameter {
        for (e.params[file]) |p| {
            if (p.index != index or !std.mem.eql(u8, p.function, name) or !std.mem.eql(u8, p.container, container)) continue;
            if (p.back > 0) return .{ .generic = p.back };
            return .{ .declared = .{ .name = p.name, .type = p.type, .bits = p.bits } };
        }
        return .other;
    }
};

/// A parameter of an unsigned integer type that a function of a file
/// declares, for a call written in another file.
pub const Param = struct {
    /// The type, declared at the top of the file, that the function is a
    /// member of. Empty for a function of the file itself.
    container: []const u8,
    function: []const u8,
    /// Its place among the function's parameters, a receiver first.
    index: usize,
    name: []const u8,
    /// Its type as written, and that type's bits, `usize` taken as 64.
    type: []const u8,
    bits: u16,
    /// Not 0 for a parameter declared with the type an earlier one is
    /// given (`comptime T: type, value: T`): how many parameters before
    /// it that one is (`Parameter.generic`). Its `bits` are 0.
    back: usize = 0,
};

/// A field of an unsigned integer type that a struct of a file declares,
/// for an initializer written in another file.
pub const Field = struct {
    /// The type, declared at the top of the file, that it is a field of.
    /// Empty for a field of the file itself.
    container: []const u8,
    name: []const u8,
    /// Its type as written, and that type's bits, `usize` taken as 64.
    type: []const u8,
    bits: u16,
};

/// The fields of an unsigned integer type that `tree` declares at its top
/// and in the types it declares there, copied into `arena`, for
/// `Elsewhere`.
pub fn fields(arena: Allocator, tree: *const Ast) Allocator.Error![]const Field {
    if (tree.errors.len > 0) return &.{};
    var found: std.ArrayList(Field) = .empty;
    try fieldsOf(arena, tree, .root, "", &found);
    for (tree.rootDecls()) |member| {
        const decl = tree.fullVarDecl(member) orelse continue;
        const value = decl.ast.init_node.unwrap() orelse continue;
        var buffer: [2]Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, value) == null) continue;
        try fieldsOf(arena, tree, value, tree.tokenSlice(decl.ast.mut_token + 1), &found);
    }
    return found.items;
}

/// Appends to `found` the fields of an unsigned integer type of
/// `container`, named `container_name`.
fn fieldsOf(arena: Allocator, tree: *const Ast, container: Node.Index, container_name: []const u8, found: *std.ArrayList(Field)) Allocator.Error!void {
    var name: ?[]const u8 = null;
    var buffer: [2]Node.Index = undefined;
    for (tree.fullContainerDecl(&buffer, container).?.ast.members) |member| {
        const full = tree.fullContainerField(member) orelse continue;
        if (full.ast.tuple_like) continue;
        const type_expr = full.ast.type_expr.unwrap() orelse continue;
        const bits = widthOf(tree, type_expr) orelse continue;
        if (name == null) name = try arena.dupe(u8, container_name);
        try found.append(arena, .{
            .container = name.?,
            .name = try arena.dupe(u8, tree.tokenSlice(full.ast.main_token)),
            .type = try arena.dupe(u8, tree.getNodeSource(type_expr)),
            .bits = bits,
        });
    }
}

/// The parameters of an unsigned integer type of the functions `tree`
/// declares at its top and in the types it declares there, copied into
/// `arena`, for `Elsewhere`.
pub fn parameters(arena: Allocator, tree: *const Ast) Allocator.Error![]const Param {
    if (tree.errors.len > 0) return &.{};
    var found: std.ArrayList(Param) = .empty;
    try paramsOf(arena, tree, .root, "", &found);
    for (tree.rootDecls()) |member| {
        const decl = tree.fullVarDecl(member) orelse continue;
        const value = decl.ast.init_node.unwrap() orelse continue;
        var buffer: [2]Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, value) == null) continue;
        try paramsOf(arena, tree, value, tree.tokenSlice(decl.ast.mut_token + 1), &found);
    }
    return found.items;
}

/// Appends to `found` the parameters of an unsigned integer type of each
/// function of `container`, named `container_name`.
fn paramsOf(arena: Allocator, tree: *const Ast, container: Node.Index, container_name: []const u8, found: *std.ArrayList(Param)) Allocator.Error!void {
    var name: ?[]const u8 = null;
    var buffer: [2]Node.Index = undefined;
    for (tree.fullContainerDecl(&buffer, container).?.ast.members) |member| {
        if (tree.nodeTag(member) != .fn_decl) continue;
        var proto_buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&proto_buffer, tree.nodeData(member).node_and_node[0]).?;
        const function = tree.tokenSlice(proto.name_token orelse continue);
        var copied: ?[]const u8 = null;
        var iterator = proto.iterate(tree);
        var index: usize = 0;
        while (iterator.next()) |param| : (index += 1) {
            const declared: Declared, const back: usize = switch (declaredAs(tree, proto, param, index)) {
                .declared => |declared| .{ declared, 0 },
                .generic => |back| .{ .{ .name = "", .type = "", .bits = 0 }, back },
                .unknown, .other => continue,
            };
            if (name == null) name = try arena.dupe(u8, container_name);
            if (copied == null) copied = try arena.dupe(u8, function);
            try found.append(arena, .{
                .container = name.?,
                .function = copied.?,
                .index = index,
                .name = try arena.dupe(u8, declared.name),
                .type = try arena.dupe(u8, declared.type),
                .bits = declared.bits,
                .back = back,
            });
        }
    }
}

/// A narrow unsigned type: its bits, and its name as written.
const Width = struct { bits: u16, name: []const u8 };

/// The unsigned type `x` is declared with (`ints.declaredType`), or, for a
/// local with no type written, the one the read that makes it gives
/// (`readOf`). Null for anything else, or a type that is not an unsigned
/// integer of a fixed width.
fn narrowType(t: Types, x: Node.Index) ?Width {
    const tree = t.tree;
    if (tree.nodeTag(x) != .identifier) return unsignedType(tree, ints.declaredType(t, x, 0) orelse return null);
    // As `ints.declaredType` reads a name, the local looked up once.
    if (t.bindingType(x, 0)) |declared| return unsignedType(tree, declared);
    const value = t.localInit(x) orelse return null;
    if (ints.declaredType(t, value, 1)) |declared| return unsignedType(tree, declared);
    return readOf(tree, value);
}

/// `type_expr` as a `Width`, when it names an unsigned integer type.
fn unsignedType(tree: *const Ast, type_expr: Node.Index) ?Width {
    return .{ .bits = ints.unsignedBits(tree, type_expr) orelse return null, .name = tree.getNodeSource(type_expr) };
}

/// What a read of an integer off the wire gives, through a `try`: `T` of
/// `decode(u8)`, `takeInt(u16, .big)`, `peekInt`, `readInt`, `takeVarInt`
/// and `readVarInt` (a TLS decoder's and `std.Io.Reader`'s), and `u8` of
/// `takeByte()`, `peekByte()` and `readByte()`.
fn readOf(tree: *const Ast, value: Node.Index) ?Width {
    var n = ints.unparen(tree, value);
    if (tree.nodeTag(n) == .@"try") n = ints.unparen(tree, tree.nodeData(n).node);
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, n) orelse return null;
    const name = calleeName(tree, call) orelse return null;
    const bytes = [_][]const u8{ "takeByte", "peekByte", "readByte" };
    for (bytes) |byte| if (std.mem.eql(u8, name, byte) and call.ast.params.len == 0) return .{ .bits = 8, .name = "u8" };
    const typed = [_][]const u8{ "decode", "takeInt", "peekInt", "readInt", "takeVarInt", "readVarInt" };
    for (typed) |read| {
        if (!std.mem.eql(u8, name, read) or call.ast.params.len == 0) continue;
        const type_expr = call.ast.params[0];
        return .{ .bits = ints.unsignedBits(tree, type_expr) orelse return null, .name = tree.getNodeSource(type_expr) };
    }
    return null;
}

/// The name of the function `call` calls: `ensure` of `hsd.ensure(n)`.
fn calleeName(tree: *const Ast, call: Ast.full.Call) ?[]const u8 {
    const callee = call.ast.fn_expr;
    return switch (tree.nodeTag(callee)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(callee)),
        .field_access => tree.tokenSlice(tree.nodeData(callee).node_and_token[1]),
        else => null,
    };
}

/// The outermost arithmetic of `node`'s operator around it whose other
/// operands are number literals (`len + 2 + 1` for `len + 2`, through
/// parentheses), and its constants added or multiplied together: what is
/// computed in the narrow type before anything widens it. Null for the
/// constant when one of them does not read as a number.
fn chain(tree: *const Ast, parents: []const Node.OptionalIndex, node: Node.Index, k: Node.Index) struct { Node.Index, ?u64 } {
    const op = tree.nodeTag(node);
    var constant = literal(tree, k);
    var top = node;
    var child = node;
    while (parents[@backingInt(child)].unwrap()) |parent| {
        child = parent;
        if (tree.nodeTag(parent) == .grouped_expression) continue;
        if (tree.nodeTag(parent) != op) break;
        const lhs, const rhs = tree.nodeData(parent).node_and_node;
        const other = ints.unparen(tree, if (ints.unparen(tree, lhs) == top) rhs else lhs);
        if (tree.nodeTag(other) != .number_literal) break;
        const more = literal(tree, other);
        constant = if (constant != null and more != null) switch (op) {
            .add => std.math.add(u64, constant.?, more.?) catch null,
            else => std.math.mul(u64, constant.?, more.?) catch null,
        } else null;
        top = parent;
    }
    return .{ top, constant };
}

fn literal(tree: *const Ast, node: Node.Index) ?u64 {
    return std.fmt.parseInt(u64, tree.tokenSlice(tree.nodeMainToken(node)), 0) catch null;
}

/// The fix, written out: `@as(usize, offset) + 4` for `offset + 4`, with
/// `target` the type it is widened to.
fn hint(arena: Allocator, tree: *const Ast, top: Node.Index, x: Node.Index, target: []const u8) Allocator.Error![]const u8 {
    const source = tree.getNodeSource(top);
    const name = tree.getNodeSource(x);
    const from = tree.tokenStart(tree.firstToken(x)) - tree.tokenStart(tree.firstToken(top));
    const fixed = try arena.print("{s}@as({s}, {s}){s}", .{ source[0..from], target, name, source[from + name.len ..] });
    return switch (tree.nodeTag(x)) {
        .identifier, .field_access => arena.print("widen it before the arithmetic, `{s}`, or declare `{s}` a `{s}`", .{ fixed, name, target }),
        // A read or a cast has no declaration to widen.
        else => arena.print("widen it before the arithmetic, `{s}`", .{fixed}),
    };
}

/// Appends `node` and every operand under it, through `+`, `-`, `*` and
/// parentheses, that is itself a plain `+` or `*`: what is computed in the
/// operands' own type before the index takes it. Not into a call or a
/// cast, whose result has a type of its own.
fn arithmetic(arena: Allocator, tree: *const Ast, node: Node.Index, out: *std.ArrayList(Node.Index)) Allocator.Error!void {
    switch (tree.nodeTag(node)) {
        .grouped_expression => try arithmetic(arena, tree, tree.nodeData(node).node_and_token[0], out),
        .add, .mul => {
            try out.append(arena, node);
            const lhs, const rhs = tree.nodeData(node).node_and_node;
            try arithmetic(arena, tree, lhs, out);
            try arithmetic(arena, tree, rhs, out);
        },
        .sub => {
            const lhs, const rhs = tree.nodeData(node).node_and_node;
            try arithmetic(arena, tree, lhs, out);
            try arithmetic(arena, tree, rhs, out);
        },
        else => {},
    }
}

/// `x` and `k` of `x + k`, `k + x`, `x * k` or `k * x`, with `k` a number
/// literal and `x` anything else.
fn withConstant(tree: *const Ast, node: Node.Index) ?struct { Node.Index, Node.Index } {
    const lhs, const rhs = tree.nodeData(node).node_and_node;
    const l = ints.unparen(tree, lhs);
    const r = ints.unparen(tree, rhs);
    const l_literal = tree.nodeTag(l) == .number_literal;
    const r_literal = tree.nodeTag(r) == .number_literal;
    if (l_literal == r_literal) return null;
    return if (r_literal) .{ l, r } else .{ r, l };
}

/// The first value of the operand at which `x + constant` or
/// `x * constant` (`op`) in a type of `bits` bits overflows.
fn overflowsAt(op: Ast.Node.Tag, constant: ?u64, bits: u16) ?u64 {
    const c = constant orelse return null;
    const max = (@as(u64, 1) << @intCast(bits)) - 1;
    if (c == 0 or c > max) return null;
    return switch (op) {
        .add => max - c + 1,
        .mul => max / c + 1,
        else => null,
    };
}

/// What a function says of `x`, the same tokens.
const Uses = struct {
    /// Where it treats `x` as an offset into a slice longer than its type
    /// counts: it widens it, or compares it with or subtracts it from a
    /// `.len`.
    offset: ?Node.Index = null,
    /// Whether it compares `x` with a constant (`x > 6`), which bounds it.
    bounded: bool = false,
};

/// What a function says of the expressions written in it, gathered in one
/// walk of the function and sorted by each expression's tokens, so that
/// what it says of an operand is found by a search (#420). Read anew for
/// each operand, as it was, 20,000 sums of different operands in one
/// function took over a minute.
const Reading = struct {
    notes: []const Note,
    /// What the notes of one expression answered before. Generated code
    /// writes sums of one operand by the thousand, each of which asks the
    /// same of the same notes.
    answers: *std.AutoHashMapUnmanaged(Asked, Answer),

    /// A question: which, of the notes that start at `at`, for an operand
    /// `bits` wide, of the type written at `type` where the answer turns
    /// on its name.
    const Asked = struct { at: usize, what: enum { uses, length, kept }, bits: u16, type: usize = 0 };
    const Answer = struct { where: ?Node.Index = null, yes: bool = false };

    /// One thing said of an expression.
    const Note = struct {
        /// The expression's first token and how many it has, which the
        /// notes are sorted by; then by `by`, in the order of the file.
        first: Ast.TokenIndex,
        count: u32,
        /// What says it: a comparison, a subtraction, a cast, a
        /// declaration, a slice or a call.
        by: Node.Index,
        what: What,
    };

    const What = union(enum) {
        /// Asked of by a `switch` with a range among its prongs
        /// (`0...20 =>`), which keeps a small sum from overflowing.
        bounded,
        /// Compared with this: a constant (`x > 6`), which bounds it as a
        /// range does, or a `.len` or arithmetic on one (`x > sub.len`).
        compared: Node.Index,
        /// Subtracted from this `.len`, or arithmetic on one
        /// (`sub.len - x`), or the other way round.
        against_len: Node.Index,
        /// Made an unsigned type of this many bits, `usize` taken as 64:
        /// `@as(usize, x)`, or the initializer of a local declared so
        /// (`const end: usize = x;`).
        widened: u16,
        /// A slice's start or end: `buf[0..x]`.
        bound,
        /// This argument of the call `by`.
        argument: u32,
    };

    fn of(arena: Allocator, tree: *const Ast, function: Node.Index) Allocator.Error!Reading {
        var notes: std.ArrayList(Note) = .empty;
        var stack: std.ArrayList(Node.Index) = .empty;
        try stack.append(arena, function);
        while (stack.pop()) |node| {
            try note(arena, tree, node, &notes);
            try children.append(arena, tree, node, &stack);
        }
        std.mem.sortUnstable(Note, notes.items, tree, before);
        const answers = try arena.create(std.AutoHashMapUnmanaged(Asked, Answer));
        answers.* = .empty;
        return .{ .notes = notes.items, .answers = answers };
    }

    /// Appends what `node` says of its operands.
    fn note(arena: Allocator, tree: *const Ast, node: Node.Index, notes: *std.ArrayList(Note)) Allocator.Error!void {
        switch (tree.nodeTag(node)) {
            .less_than, .greater_than, .less_or_equal, .greater_or_equal, .sub => {
                const lhs, const rhs = tree.nodeData(node).node_and_node;
                const l = ints.unparen(tree, lhs);
                const r = ints.unparen(tree, rhs);
                try addAgainst(arena, tree, notes, l, r, node);
                try addAgainst(arena, tree, notes, r, l, node);
            },
            .builtin_call_two, .builtin_call_two_comma => {
                if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@as")) return;
                var buffer: [2]Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, node).?;
                if (params.len == 2) try addWidened(arena, tree, notes, params[0], params[1], node);
            },
            .simple_var_decl, .local_var_decl, .aligned_var_decl => {
                const decl = tree.fullVarDecl(node).?;
                const type_expr = decl.ast.type_node.unwrap() orelse return;
                try addWidened(arena, tree, notes, type_expr, decl.ast.init_node.unwrap() orelse return, node);
            },
            .@"switch", .switch_comma => {
                const full = tree.fullSwitch(node).?;
                if (hasRange(tree, full)) try add(arena, tree, notes, ints.unparen(tree, full.ast.condition), node, .bounded);
            },
            .slice_open, .slice, .slice_sentinel => {
                const full = tree.fullSlice(node).?;
                try add(arena, tree, notes, ints.unparen(tree, full.ast.start), node, .bound);
                if (full.ast.end.unwrap()) |end| try add(arena, tree, notes, ints.unparen(tree, end), node, .bound);
            },
            .call_one, .call_one_comma, .call, .call_comma => {
                var buffer: [1]Node.Index = undefined;
                for (tree.fullCall(&buffer, node).?.ast.params, 0..) |arg, index| {
                    try add(arena, tree, notes, ints.unparen(tree, arg), node, .{ .argument = @intCast(index) });
                }
            },
            else => {},
        }
    }

    /// Notes what `by`, a comparison or a subtraction, sets `side` against.
    /// What that says of it is asked only of an operand (`uses`).
    fn addAgainst(arena: Allocator, tree: *const Ast, notes: *std.ArrayList(Note), side: Node.Index, other: Node.Index, by: Node.Index) Allocator.Error!void {
        if (tree.nodeTag(by) != .sub) return add(arena, tree, notes, side, by, .{ .compared = other });
        if (ints.lenOf(tree, other)) |len| try add(arena, tree, notes, side, by, .{ .against_len = len });
    }

    /// Whether a prong of `full` is a range, `0...20`.
    fn hasRange(tree: *const Ast, full: Ast.full.Switch) bool {
        for (full.ast.cases) |case| {
            for (tree.fullSwitchCase(case).?.ast.values) |value| if (tree.nodeTag(value) == .switch_range) return true;
        }
        return false;
    }

    /// Notes that `by` makes `value` the type `to`, when that is an
    /// unsigned integer type.
    fn addWidened(arena: Allocator, tree: *const Ast, notes: *std.ArrayList(Note), to: Node.Index, value: Node.Index, by: Node.Index) Allocator.Error!void {
        const bits = widthOf(tree, to) orelse return;
        try add(arena, tree, notes, ints.unparen(tree, value), by, .{ .widened = bits });
    }

    fn add(arena: Allocator, tree: *const Ast, notes: *std.ArrayList(Note), expression: Node.Index, by: Node.Index, what: What) Allocator.Error!void {
        const first = tree.firstToken(expression);
        try notes.append(arena, .{ .first = first, .count = tree.lastToken(expression) - first + 1, .by = by, .what = what });
    }

    fn before(tree: *const Ast, a: Note, b: Note) bool {
        switch (order(tree, a.first, a.count, b.first, b.count)) {
            .lt => return true,
            .gt => return false,
            .eq => {},
        }
        if (a.by != b.by) return @backingInt(a.by) < @backingInt(b.by);
        // One call given the same tokens twice: `f(x, x)`.
        const a_index = if (a.what == .argument) a.what.argument else 0;
        const b_index = if (b.what == .argument) b.what.argument else 0;
        return a_index < b_index;
    }

    /// How `a_count` tokens from `a_first` sort against `b_count` from
    /// `b_first`: the fewer first, then token by token, by kind and then
    /// by text. Equal only for the same tokens.
    fn order(tree: *const Ast, a_first: Ast.TokenIndex, a_count: u32, b_first: Ast.TokenIndex, b_count: u32) std.math.Order {
        if (a_count != b_count) return std.math.order(a_count, b_count);
        for (0..a_count) |k| {
            const x: Ast.TokenIndex = @intCast(a_first + k);
            const y: Ast.TokenIndex = @intCast(b_first + k);
            if (x == y) continue;
            const by_kind = std.math.order(@backingInt(tree.tokenTag(x)), @backingInt(tree.tokenTag(y)));
            if (by_kind != .eq) return by_kind;
            // A kind with one spelling, `+` or `const`, has no text to tell apart.
            if (tree.tokenTag(x).lexeme() != null) continue;
            const by_text = std.mem.order(u8, tree.tokenSlice(x), tree.tokenSlice(y));
            if (by_text != .eq) return by_text;
        }
        return .eq;
    }

    /// The notes of `expression`, the same tokens, in the order of the
    /// file, and where they start among all the function's.
    fn about(reading: Reading, tree: *const Ast, expression: Node.Index) struct { usize, []const Note } {
        const first = tree.firstToken(expression);
        const count: u32 = tree.lastToken(expression) - first + 1;
        const start = reading.sortedBefore(tree, first, count, false);
        return .{ start, reading.notes[start..reading.sortedBefore(tree, first, count, true)] };
    }

    /// How many of the notes sort before `count` tokens from `first`, or
    /// with `through`, before them or with them. Found by halves both
    /// times, since one expression may have thousands of notes.
    fn sortedBefore(reading: Reading, tree: *const Ast, first: Ast.TokenIndex, count: u32, through: bool) usize {
        const notes = reading.notes;
        var low: usize = 0;
        var high: usize = notes.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            const below = switch (order(tree, notes[middle].first, notes[middle].count, first, count)) {
                .lt => true,
                .eq => through,
                .gt => false,
            };
            if (below) low = middle + 1 else high = middle;
        }
        return low;
    }

    /// What the function says of `x`, an operand `bits` wide: that it is
    /// an offset into a slice, where it is widened past `bits` or set
    /// against a `.len`, the first place that says so; and that a
    /// constant bounds it.
    fn uses(reading: Reading, arena: Allocator, t: Types, x: Node.Index, bits: u16) Allocator.Error!Uses {
        const at, const notes = reading.about(t.tree, x);
        if (notes.len == 0) return .{};
        const asked: Asked = .{ .at = at, .what = .uses, .bits = bits };
        if (reading.answers.get(asked)) |answer| return .{ .offset = answer.where, .bounded = answer.yes };
        var said: Uses = .{};
        for (notes) |n| {
            const one = says(t, n, bits);
            if (said.offset == null) said.offset = one.offset;
            said.bounded = said.bounded or one.bounded;
        }
        try reading.answers.put(arena, asked, .{ .where = said.offset, .yes = said.bounded });
        return said;
    }

    /// What the note `n` says of its operand, `bits` wide. A `.len` known
    /// where the code is written that the operand's type holds (`out.len`
    /// of `out: *[128]u8`) bounds it as a number does, and is no sign that
    /// the slice may be longer (#497).
    fn says(t: Types, n: Note, bits: u16) Uses {
        const max = (@as(u64, 1) << @intCast(bits)) - 1;
        return switch (n.what) {
            .bounded => .{ .bounded = true },
            .compared => |other| compared: {
                if (ints.lenOf(t.tree, other)) |len| {
                    break :compared if (ints.shortLen(t, len, max)) .{ .bounded = true } else .{ .offset = n.by };
                }
                break :compared .{ .bounded = t.tree.nodeTag(other) == .number_literal or ints.constant(t, other, 0) != null or known(t, other) };
            },
            .against_len => |len| if (ints.shortLen(t, len, max)) .{} else .{ .offset = n.by },
            .widened => |to| if (to <= bits) .{} else .{ .offset = n.by },
            .bound, .argument => .{},
        };
    }

    /// Where the function uses `x`, the same tokens, alone as a length or
    /// an offset: a slice's start or end (`buf[0..len]`), or an argument
    /// of a call, to a parameter declared wider, or to a call nothing
    /// shows (`hsd.slice(len)`) that is not generic over `x`'s type. Not a
    /// test's `expect...`, which only compares it
    /// (`try testing.expectEqual(held, glyph.id)`).
    fn lengthUse(reading: Reading, c: Calls, x: Node.Index, narrow: Width) Allocator.Error!?Node.Index {
        const tree = c.t.tree;
        const at, const notes = reading.about(tree, x);
        if (notes.len == 0) return null;
        const asked: Asked = .{ .at = at, .what = .length, .bits = narrow.bits, .type = @intFromPtr(narrow.name.ptr) };
        if (reading.answers.get(asked)) |answer| return answer.where;
        const where = try lengthAmong(c, notes, narrow);
        try reading.answers.put(c.arena, asked, .{ .where = where });
        return where;
    }

    fn lengthAmong(c: Calls, notes: []const Note, narrow: Width) Allocator.Error!?Node.Index {
        const tree = c.t.tree;
        for (notes) |use| switch (use.what) {
            .bound => return use.by,
            .argument => |index| {
                var buffer: [1]Node.Index = undefined;
                const call = tree.fullCall(&buffer, use.by).?;
                if (takesType(tree, call, narrow.name)) continue;
                if (std.mem.startsWith(u8, calleeName(tree, call) orelse "", "expect")) continue;
                if (try widens(c, call, index, narrow.bits) != .narrow) return use.by;
            },
            .bounded, .compared, .against_len, .widened => {},
        };
        return null;
    }

    /// Whether the function passes `sum`, the same tokens, to a parameter
    /// declared no wider than `bits`: there it must fit the narrow type
    /// anyway, so widening one use of it fixes nothing.
    fn keptNarrow(reading: Reading, c: Calls, sum: Node.Index, bits: u16) Allocator.Error!bool {
        const tree = c.t.tree;
        const at, const notes = reading.about(tree, sum);
        if (notes.len == 0) return false;
        const asked: Asked = .{ .at = at, .what = .kept, .bits = bits };
        if (reading.answers.get(asked)) |answer| return answer.yes;
        const kept = for (notes) |passed| {
            if (passed.what != .argument) continue;
            var buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&buffer, passed.by).?;
            if (try widens(c, call, passed.what.argument, bits) == .narrow) break true;
        } else false;
        try reading.answers.put(c.arena, asked, .{ .yes = kept });
        return kept;
    }
};

/// Whether `type_expr` is `usize` or an unsigned type of more than `bits`
/// bits.
fn wider(tree: *const Ast, type_expr: Node.Index, bits: u16) bool {
    return (widthOf(tree, type_expr) orelse return false) > bits;
}

/// The bits of `type_expr`, an unsigned integer type, `usize` taken as 64;
/// null for any other type.
fn widthOf(tree: *const Ast, type_expr: Node.Index) ?u16 {
    if (ints.unsignedBits(tree, type_expr)) |b| return b;
    const n = ints.unparen(tree, type_expr);
    if (tree.nodeTag(n) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(n)), "usize")) return 64;
    return null;
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col expression (operand type, overflows at n)`, in source order.
fn expectNarrows(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings, null);
    std.mem.sort(Finding, findings.items, {}, Finding.before);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const n = finding.detail.narrow;
        try out.writer.print("{d}:{d} {s} ({s} {s}, overflows at {?d})\n", .{ loc.line + 1, loc.column + 1, n.expression, n.operand, n.type, n.overflows_at });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a narrow sum or product as a bound or an index, widened elsewhere (#197)" {
    try expectNarrows(
        \\pub fn tagged(sub: []const u8, offset: u16) ?u32 {
        \\    if (offset == 0 or @as(usize, offset) + 6 > sub.len) return null;
        \\    if (std.mem.readInt(u16, sub[offset + 4 ..][0..2], .big) != 0x8000) return null;
        \\    return std.mem.readInt(u32, sub[offset..][0..4], .big);
        \\}
        \\pub fn contours(points: []const u8, ends: []const u16, out: []usize) void {
        \\    var start: usize = 0;
        \\    for (ends, 0..) |end, i| {
        \\        out[i] = points[start .. end + 1].len;
        \\        start = @as(usize, end) + 1;
        \\    }
        \\}
        \\fn product(t: []const u8, i: u8) u8 { const w: u32 = i; return t[w + i * 2]; }
        \\fn read(b: []const u8) u8 { const n = std.mem.readInt(u16, b[0..2], .little); _ = @as(u64, n); return b[2 + n]; }
        \\fn at(sub: []const u8, off: u16) ?u16 {
        \\    if (off > sub.len or sub.len - off < 4) return null;
        \\    return std.mem.readInt(u16, sub[off + 2 ..][0..2], .big);
        \\}
    ,
        \\3:34 offset + 4 (offset u16, overflows at 65532)
        \\9:34 end + 1 (end u16, overflows at 65535)
        \\13:70 i * 2 (i u8, overflows at 128)
        \\14:105 2 + n (n u16, overflows at 65534)
        \\17:37 off + 2 (off u16, overflows at 65534)
        \\
    );
}

test "not a narrow sum: widened, wide, wrapping, never widened, or not an index" {
    try expectNarrows(
        \\fn wide(sub: []const u8, offset: u16) u8 { return sub[@as(usize, offset) + 4]; }
        \\fn usizes(sub: []const u8, offset: usize) u8 { _ = @as(usize, offset); return sub[offset + 4]; }
        \\fn words(sub: []const u8, offset: u32) u8 { _ = @as(u64, offset); return sub[offset + 4]; }
        \\fn wrapping(sub: []const u8, i: u8) u8 { _ = @as(usize, i); return sub[i +% 1]; }
        \\fn alone(sub: []const u8, i: u8) u8 { return sub[i + 1]; }
        \\fn other(sub: []const u8, i: u8, j: u8) u8 { _ = @as(usize, j); return sub[i + 1]; }
        \\fn notIndex(i: u16) u16 { _ = @as(usize, i); return i + 1; }
        \\fn signed(sub: []const u8, i: i16) u8 { _ = @as(isize, i); return sub[@intCast(i + 1)]; }
        \\fn narrower(sub: []const u8, i: u16) u8 { _ = @as(u8, @truncate(i)); return sub[i + 1]; }
        \\fn called(sub: []const u8, i: u16) u8 { _ = @as(usize, i); return sub[f(i + 1)]; }
        \\fn f(n: u16) usize { return n; }
        \\fn bounded(t: []const u8, level: u8) u8 { if (level < t.len and level > 6) return 0; return t[level + 1]; }
        \\fn literalFirst(t: []const u8, level: u8) u8 { if (6 < level or level >= t.len) return 0; return t[level + 1]; }
        \\fn lenOfOther(t: []const u8, i: u8, j: u8) u8 { if (j > t.len) return 0; return t[i + 1]; }
        \\fn sameWidth(t: []const u8, i: u16) u8 { _ = @as(u16, i); return t[i + 1]; }
    , "");
}

test "a narrow sum a mask or a longer array leaves room to overflow in (#497)" {
    try expectNarrows(
        \\fn mask(pkt: []const u8) u8 { const n: u8 = pkt[0] & 0x7f; _ = @as(usize, n); return pkt[n * 4]; }
        \\fn later(pkt: []const u8, len: u8) u8 { var n: u8 = @min(len, 20); n += len; _ = @as(usize, n); return pkt[n + 1]; }
        \\fn long(n: u8, out: *[4096]u8) []u8 { if (n > out.len - 2) unreachable; return out[0 .. n + 2]; }
        \\fn prong(n: u8, out: []u8) []u8 { switch (n) { 0 => unreachable, else => {} } _ = @as(usize, n); return out[0 .. n + 2]; }
    ,
        \\1:90 n * 4 (n u8, overflows at 64)
        \\2:108 n + 1 (n u8, overflows at 255)
        \\3:89 n + 2 (n u8, overflows at 254)
        \\4:114 n + 2 (n u8, overflows at 254)
        \\
    );
}

test "not a narrow sum that overflows: a mask, a @min, a named or a computed bound, a range, a short array (#497)" {
    try expectNarrows(
        \\fn frame(n: u8, out: *[128]u8) []u8 { if (n > out.len - 2) unreachable; return out[0 .. n + 2]; }
        \\fn taken(n: u8, out: *[128]u8) []u8 { _ = out.len - n; return out[0 .. n + 2]; }
        \\fn ihl(pkt: []const u8) usize { const words: u8 = pkt[0] & 0x0f; const len: usize = words * 4; return len; }
        \\fn cast(pkt: []const u8) usize { const words: u8 = @intCast(pkt[0] & 0x0f); const len: usize = words * 4; return len; }
        \\fn high(b: u8) usize { const words: u8 = b >> 4; const len: usize = words * 4; return len; }
        \\fn rest(b: u8) usize { const words: u8 = b % 16; const len: usize = words * 4; return len; }
        \\fn least(b: u8) usize { const words: u8 = @min(b, 20); const len: usize = words * 4; return len; }
        \\fn named(n: u8, out: []u8) ?[]u8 { if (n > max_run) return null; _ = @as(usize, n); return out[0 .. n + 2]; }
        \\fn top(n: u8, out: []u8) ?[]u8 { if (n > std.math.maxInt(u8) - 2) return null; _ = @as(usize, n); return out[0 .. n + 2]; }
        \\fn letter(c: u8, out: []u8) ?u8 { if (c > 'z') return null; _ = @as(usize, c); return out[c + 2]; }
        \\fn range(n: u8, out: []u8) ?[]u8 { switch (n) { 0...20 => {}, else => return null } _ = @as(usize, n); return out[0 .. n + 2]; }
        \\fn elsewhere(n: u8, out: []u8) ?[]u8 { if (n > limits.run) return null; _ = @as(usize, n); return out[0 .. n + 2]; }
        \\const max_run = 200;
        \\const limits = @import("limits.zig");
    , "");
}

test "a narrow sum passed to a wider parameter or a call, where the operand is a length (#368)" {
    try expectNarrows(
        \\fn ensure(amt: usize) error{Short}!void { if (amt > 64) return error.Short; }
        \\fn check(buf: []const u8, len: u8) ![]const u8 { try ensure(len + 2 + 1); return buf[0..len]; }
        \\fn hello(hsd: *tls.Decoder) !void { const n = hsd.decode(u8); try hsd.ensure(n + 2 + 1); _ = hsd.slice(n); }
        \\fn table(gpa: Allocator, r: u30) ![]u32 { _ = @as(u64, r); return gpa.alloc(u32, 64 * r); }
        \\fn bytes(gpa: Allocator, r: *Reader) ![]u8 { const c = try r.takeByte(); try r.discardAll(c); return gpa.alloc(u8, c + 1); }
        \\fn skip(r: *Reader, buf: []u8) !void { const n = try r.takeInt(u16, .big); try r.discardAll(n * 4); _ = buf[n..]; }
        \\fn grouped(buf: []const u8, len: u8) !void { try ensure(1 + (len + 2)); _ = buf[0..len]; }
        \\fn wide(len: u8, w: *Writer) !void { try put(len + 1); try w.splatByteAll(' ', len); }
        \\fn put(n: u16) !void { _ = n; }
        \\fn mixed(buf: []const u8, len: u8, extra: u8) !void { try ensure(len * 2 + 1); try ensure(len + 1 + extra); _ = buf[0..len]; }
    ,
        \\2:61 len + 2 + 1 (len u8, overflows at 253)
        \\3:78 n + 2 + 1 (n u8, overflows at 253)
        \\4:82 64 * r (r u30, overflows at 16777216)
        \\5:116 c + 1 (c u8, overflows at 255)
        \\6:93 n * 4 (n u16, overflows at 16384)
        \\7:57 1 + (len + 2) (len u8, overflows at 253)
        \\8:46 len + 1 (len u8, overflows at 255)
        \\10:66 len * 2 (len u8, overflows at 128)
        \\10:91 len + 1 (len u8, overflows at 255)
        \\
    );
}

test "not a narrow sum to widen: a narrow parameter, a generic call, kept narrow, bounded, or no length" {
    try expectNarrows(
        \\fn ensure(amt: usize) error{Short}!void { if (amt > 64) return error.Short; }
        \\fn small(n: u8) void { _ = n; }
        \\fn any(n: anytype) void { _ = n; }
        \\fn bare(len: u8) !void { try ensure(len + 2 + 1); }
        \\fn narrowParam(buf: []const u8, len: u8) void { small(len + 1); any(len + 1); _ = buf[0..len]; }
        \\fn narrowParamPart(buf: []const u8, len: u8, n: u8) void { small(len + 1 - n); _ = buf[0..len]; }
        \\fn generic(r: *Random, buf: []const u8, i: u8, n: u8) u8 { _ = buf[0..i]; return r.intRangeLessThan(u8, i + 1, n); }
        \\fn printType(out: *List, gpa: Allocator, indent: u8) !void {
        \\    try out.appendNTimes(gpa, ' ', indent + 4);
        \\    try printType(out, gpa, indent + 4);
        \\    try out.appendNTimes(gpa, ' ', indent);
        \\}
        \\fn bounded(buf: []const u8, len: u8) !void { if (len > 200) return; try ensure(len + 3); _ = buf[0..len]; }
        \\fn wrapping(buf: []const u8, len: u8) !void { try ensure(len +% 3); try ensure(len - 1); _ = buf[0..len]; }
        \\fn wideOperand(buf: []const u8, len: u32) !void { try ensure(len + 3); _ = buf[0..len]; }
        \\fn tuple(buf: []const u8, len: u8) void { std.debug.print("{d}\n", .{len + 1}); _ = buf[0..len]; }
        \\fn narrowUse(len: u8) !void { small(len); try ensure(len + 1); }
        \\fn genericUse(r: *Random, len: u8) !void { _ = r.intRangeLessThan(u8, len, 9); try ensure(len + 1); }
        \\fn otherLength(buf: []const u8, len: u8, n: u8) !void { try ensure(len + 1); _ = buf[0..n]; }
    , "");
}

/// Runs the rule over `sources`, each a path and its source, checked
/// together as one run checks them, and compares one line per finding,
/// `path:line:col expression -> what widens it`, in their order.
fn expectNarrowsAcross(sources: []const [2][:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const trees = try arena.alloc(Ast, sources.len);
    const summaries = try arena.alloc(unrun.Summary, sources.len);
    const declared = try arena.alloc([]const Param, sources.len);
    const structs = try arena.alloc([]const Field, sources.len);
    var parsed: usize = 0;
    defer for (trees[0..parsed]) |*tree| tree.deinit(gpa);
    for (sources, trees, summaries, declared, structs) |file, *tree, *summary, *found, *held| {
        tree.* = try Ast.parse(gpa, file[1], .{});
        parsed += 1;
        try std.testing.expectEqual(0, tree.errors.len);
        summary.* = try unrun.summarize(gpa, arena, try std.Io.Dir.path.resolveAlloc(arena, &.{file[0]}), tree);
        found.* = try parameters(arena, tree);
        held.* = try fields(arena, tree);
    }
    var resolver: unrun.Resolver = try .init(arena, summaries);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (sources, trees, 0..) |file, *tree, f| {
        var findings: std.ArrayList(Finding) = .empty;
        try check(arena, try .init(arena, tree), &findings, .{ .params = declared, .fields = structs, .resolver = &resolver, .file = f });
        std.mem.sort(Finding, findings.items, {}, Finding.before);
        for (findings.items) |finding| {
            const loc = report.location(file[1], finding.offset);
            const n = finding.detail.narrow;
            try out.writer.print("{s}:{d}:{d} {s} -> ", .{ file[0], loc.line + 1, loc.column + 1, n.expression });
            switch (n.into) {
                .named => |d| try out.writer.print("{s} names {s}\n", .{ d.callee, d.type }),
                .index => try out.writer.writeAll("index\n"),
                .parameter => |p| try out.writer.print("{s}'s {s}: {s}\n", .{ p.function, p.name, p.type }),
                .argument => |a| try out.writer.print("{s}\n", .{a.callee}),
                .place => |p| try out.writer.print("{s}: {s}\n", .{ p.name, p.type }),
                .field => |d| try out.writer.print(".{s}: {s}\n", .{ d.name, d.type }),
            }
        }
    }
    try expect.findings(@src(), expected, out.written());
}

test "a parameter another file checked declares is read there, and one of a file not checked is left (#395)" {
    try expectNarrowsAcross(&.{
        .{
            "table.zig",
            \\pub fn parse(raw: []const u8, count: u16) error{Short}!usize { return raw.len + count; }
            \\pub fn ensure(buf: []const u8, amt: usize) error{Short}!void { if (amt > buf.len) return error.Short; }
            \\pub const Decoder = struct {
            \\    pub fn need(d: *Decoder, amt: usize) error{Short}!void { _ = d; _ = amt; }
            \\    pub fn small(d: *Decoder, n: u16) void { _ = d; _ = n; }
            \\};
            \\
        },
        .{
            "Reader.zig",
            \\const Reader = @This();
            \\pub fn skip(r: *Reader, n: usize) void { _ = r; _ = n; }
            \\
        },
        .{
            "use.zig",
            \\const table = @import("table.zig");
            \\const Decoder = @import("table.zig").Decoder;
            \\const Reader = @import("Reader.zig");
            \\const gone = @import("gone.zig");
            \\fn narrowParam(buf: []const u8, held: u16) !usize { _ = buf[0..held]; return table.parse(buf, held + 2); }
            \\fn wideParam(buf: []const u8, len: u8) !void { try table.ensure(buf, len + 1); _ = buf[0..len]; }
            \\fn method(d: *Decoder, buf: []const u8, len: u8) !void { try d.need(len + 1); _ = buf[0..len]; }
            \\fn fileType(r: *Reader, buf: []const u8, len: u8) void { r.skip(len + 1); _ = buf[0..len]; }
            \\fn narrowMethod(d: *Decoder, buf: []const u8, n: u16) void { d.small(n + 1); _ = buf[0..n]; }
            \\fn unread(buf: []const u8, len: u8) !void { try gone.ensure(buf, len + 1); _ = buf[0..len]; }
            \\fn unreadMethod(g: *gone.Gone, buf: []const u8, len: u8) void { g.skip(len + 1); _ = buf[0..len]; }
            \\fn narrowUse(len: u16) !void { try table.ensure("", len + 1); _ = try table.parse("", len); }
            \\fn wideUse(len: u8) !void { try table.ensure("", len + 1); _ = try table.parse("", len); }
            \\
        },
    },
        \\use.zig:6:70 len + 1 -> table.ensure's amt: usize
        \\use.zig:7:69 len + 1 -> d.need's amt: usize
        \\use.zig:8:65 len + 1 -> r.skip's n: usize
        \\use.zig:13:50 len + 1 -> table.ensure's amt: usize
        \\
    );
}

test "a test's expect is no length: it only compares the operand (#395)" {
    try expectNarrows(
        \\fn check(hsd: *Decoder, held: u16) !void { try testing.expectEqual(held, 5); try hsd.ensure(held + 2); }
        \\fn sliced(hsd: *Decoder, held: u16) !void { try std.testing.expectEqual(held, 5); try hsd.ensure(held + 2); _ = hsd.slice(held); }
    ,
        \\2:98 held + 2 (held u16, overflows at 65534)
        \\
    );
}

test "a narrow sum stored where a wider type is written: a declaration, an assignment, a struct's field (#418)" {
    try expectNarrows(
        \\const Base = struct { num: u32, den: u32, inner: Inner = .{ .n = 0 } };
        \\const Inner = struct { n: usize };
        \\const State = struct { level: u8 };
        \\var state: State = .{ .level = 0 };
        \\const live: *State = &state;
        \\var count: u16 = 0;
        \\fn baseOf(bytes: *const [6]u8) Base { return .{ .num = 1 + std.mem.readInt(u16, bytes[0..2], .little), .den = 1 + std.mem.readInt(u32, bytes[2..6], .little) % 100_000 }; }
        \\fn widened(a: u16) u32 { const sum: u32 = a + 1; return sum; }
        \\fn named(a: u8) Base { return Base{ .num = a * 2, .den = 1 }; }
        \\fn maybe(a: u16) ?Base { return .{ .num = a + 1, .den = 1 }; }
        \\fn failing(a: u16) !Base { return .{ .num = a + 1, .den = 1 }; }
        \\fn local(a: u16) Base { const b: Base = .{ .num = a + 1, .den = 1 }; return b; }
        \\fn nested(a: u16) Base { return .{ .num = 1, .den = 1, .inner = .{ .n = a + 1 } }; }
        \\fn set(b: *Base, a: u16) void { b.num = a + 1; b.* = .{ .num = 2 + a, .den = 1 }; }
        \\fn assigned(a: u8) usize { var total: usize = 0; total = a + 2 + 1; return total; }
        \\fn seconds(s: u16) u32 { const ms: u32 = s * 1000; return ms; }
        \\fn mutable() u32 { var k: u8 = 200; k += 1; const sum: u32 = k + 1; return sum; }
        \\fn global() u32 { const sum: u32 = count + 1; return sum; }
        \\fn pointed() u32 { const sum: u32 = live.level + 1; return sum; }
        \\fn part(a: u16, wide: u32) u32 { const sum: u32 = wide - (a + 1); return sum; }
        \\fn read(b: []const u8) u32 { const n = std.mem.readInt(u16, b[0..2], .little); const sum: u32 = 2 + n; return sum; }
        \\extern const limit: u16;
        \\fn external() u32 { const sum: u32 = limit + 1; return sum; }
    ,
        \\7:56 1 + std.mem.readInt(u16, bytes[0..2], .little) (std.mem.readInt(u16, bytes[0..2], .little) u16, overflows at 65535)
        \\8:43 a + 1 (a u16, overflows at 65535)
        \\9:44 a * 2 (a u8, overflows at 128)
        \\10:43 a + 1 (a u16, overflows at 65535)
        \\11:45 a + 1 (a u16, overflows at 65535)
        \\12:51 a + 1 (a u16, overflows at 65535)
        \\13:73 a + 1 (a u16, overflows at 65535)
        \\14:41 a + 1 (a u16, overflows at 65535)
        \\14:64 2 + a (a u16, overflows at 65534)
        \\15:58 a + 2 + 1 (a u8, overflows at 253)
        \\16:42 s * 1000 (s u16, overflows at 66)
        \\17:62 k + 1 (k u8, overflows at 255)
        \\18:36 count + 1 (count u16, overflows at 65535)
        \\19:37 live.level + 1 (live.level u8, overflows at 255)
        \\20:59 a + 1 (a u16, overflows at 65535)
        \\21:97 2 + n (n u16, overflows at 65534)
        \\23:38 limit + 1 (limit u16, overflows at 65535)
        \\
    );
}

test "not stored wider: no wider, no type written, a signed place, bounded, a cast, known at compile time" {
    try expectNarrows(
        \\const Base = struct { num: u32, small: u16, wide: i32 };
        \\const depth: u8 = 12;
        \\const Config = struct { depth: u8 };
        \\const config: Config = .{ .depth = 4 };
        \\fn same(a: u16) u16 { const sum: u16 = a + 1; return sum; }
        \\fn sameAssigned(a: u16) u16 { var sum: u16 = 0; sum = a + 1; return sum; }
        \\fn sameField(a: u16) Base { return .{ .num = 1, .small = a + 1, .wide = 0 }; }
        \\fn untyped(a: u16) u32 { const sum = a + 1; return sum; }
        \\fn untypedPlace(a: u16) void { var x = a; x = a + 1; }
        \\fn signedPlace(a: u16) Base { return .{ .num = 1, .small = 1, .wide = a + 1 }; }
        \\fn bounded(a: u16) u32 { if (a > 1000) return 0; const sum: u32 = a + 1; return sum; }
        \\fn cast(bits: u3) usize { const n: usize = @as(u8, bits) + 3; return n; }
        \\fn constant() u32 { const sum: u32 = depth + 1; return sum; }
        \\fn constantField() u32 { const sum: u32 = config.depth + 1; return sum; }
        \\fn generic(comptime eta: u8) usize { const n: usize = 2 * eta; return n; }
        \\fn literal() u32 { const k: u8 = 200; const sum: u32 = k + 1; return sum; }
        \\fn wrapping(a: u16) u32 { const sum: u32 = a +% 1; return sum; }
        \\fn wideOperand(a: u32) u64 { const sum: u64 = a + 1; return sum; }
        \\fn passed(a: u16) void { take(.{ .num = a + 1, .small = 0, .wide = 0 }); }
        \\fn take(b: Base) void { _ = b; }
        \\fn elsewhere(a: u16) other.Base { return .{ .num = a + 1 }; }
        \\fn returned(a: u16) u32 { return a + 1; }
        \\fn asCast(a: u16) u32 { return @as(u32, a + 1); }
    , "");
}

test "a field of a struct another file checked declares is read there (#418)" {
    try expectNarrowsAcross(&.{
        .{
            "timing.zig",
            \\pub const Base = struct { num: u32, den: u32, small: u16 };
            \\
        },
        .{
            "Rate.zig",
            \\num: u32,
            \\small: u16,
            \\
        },
        .{
            "use.zig",
            \\const timing = @import("timing.zig");
            \\const Base = @import("timing.zig").Base;
            \\const Rate = @import("Rate.zig");
            \\const gone = @import("gone.zig");
            \\fn through(a: u16) timing.Base { return .{ .num = a + 1, .den = 1, .small = 0 }; }
            \\fn alias(a: u16) Base { return Base{ .num = 1, .den = a * 2, .small = 0 }; }
            \\fn fileStruct(a: u16) Rate { return .{ .num = a + 1, .small = 0 }; }
            \\fn sameWidth(a: u16) Base { return .{ .num = 1, .den = 1, .small = a + 1 }; }
            \\fn noField(a: u16) Base { return .{ .other = a + 1 }; }
            \\fn unread(a: u16) gone.Base { return .{ .num = a + 1 }; }
            \\
        },
    },
        \\use.zig:5:51 a + 1 -> .num: u32
        \\use.zig:6:55 a * 2 -> .den: u32
        \\use.zig:7:47 a + 1 -> .num: u32
        \\
    );
}

test "a narrow sum passed as the value of a call that names a wider type (#442)" {
    try expectNarrows(
        \\const File = struct {
        \\    bytes: [64]u8 = undefined,
        \\    fn int(f: *File, comptime T: type, value: T) void { std.mem.writeInt(T, f.bytes[0..@sizeOf(T)], value, .little); }
        \\    pub fn header(f: *File, channels: u16, depth: u16) void { f.int(u32, 48000 * channels * (depth / 8)); }
        \\};
        \\fn put(comptime T: type, out: []u8, value: T) void { _ = out; _ = value; }
        \\fn rate(out: *[4]u8, block_align: u16) void { std.mem.writeInt(u32, out, 48000 * block_align, .little); }
        \\fn written(w: *std.Io.Writer, n: u16) !void { try w.writeInt(u32, n * 4, .little); }
        \\fn generic(out: []u8, n: u8) void { put(u16, out, n + 1); }
        \\fn static(f: *File, n: u8) void { File.int(f, u64, 2 + n + 3); }
        \\fn read(r: *std.Io.Reader, w: *std.Io.Writer) !void { const n = try r.takeByte(); try w.writeInt(u16, n + 200, .big); }
        \\fn field(h: *const Header, w: *std.Io.Writer) !void { try w.writeInt(u32, (h.count + 1) * 2, .big); }
        \\const Header = struct { count: u16 };
    ,
        \\4:74 48000 * channels (channels u16, overflows at 2)
        \\7:74 48000 * block_align (block_align u16, overflows at 2)
        \\8:67 n * 4 (n u16, overflows at 16384)
        \\9:51 n + 1 (n u8, overflows at 255)
        \\10:52 2 + n + 3 (n u8, overflows at 251)
        \\11:103 n + 200 (n u8, overflows at 56)
        \\12:76 h.count + 1 (h.count u16, overflows at 65535)
        \\
    );
}

test "not named wider: the operand's own type, a cast, bounded, another parameter, anytype, not a writeInt's value (#442)" {
    try expectNarrows(
        \\fn put(comptime T: type, out: []u8, value: T) void { _ = out; _ = value; }
        \\fn any(comptime T: type, value: anytype) T { return value; }
        \\fn sized(comptime T: type, n: usize, value: T) void { _ = n; _ = value; }
        \\fn typed(T: u8, value: u8) void { _ = T; _ = value; }
        \\fn tagged(comptime T: Kind, value: T) void { _ = value; }
        \\const Odd = struct { fn first(comptime T: type, value: T) void { _ = value; } };
        // The type named is the operand's own: narrow by design.
        \\fn own(out: *[2]u8, n: u16) void { std.mem.writeInt(u16, out, n * 2, .little); }
        \\fn ownGeneric(out: []u8, n: u16) void { put(u16, out, n + 1); }
        // The author chose the type the sum is made in, or widened it.
        \\fn cast(out: *[4]u8, bits: u3) void { std.mem.writeInt(u32, out, @as(u8, bits) + 3, .little); }
        \\fn wide(out: *[4]u8, n: u16) void { std.mem.writeInt(u32, out, @as(u32, n) * 48000, .little); }
        \\fn bounded(out: *[4]u8, n: u8) void { if (n > 6) return; std.mem.writeInt(u32, out, n * 2, .little); }
        \\fn known(out: *[4]u8, comptime n: u16) void { std.mem.writeInt(u32, out, n * 2, .little); }
        // Not the value: a parameter of a type of its own, an anytype, the
        // buffer's index, and a call that is no writeInt.
        \\fn other(n: u8, v: u32) void { sized(u32, n + 1, v); }
        \\fn untyped(n: u16) u32 { return any(u32, n * 2); }
        \\fn index(out: []u8, n: u8, v: u32) void { std.mem.writeInt(u32, out[n + 4 ..][0..4], v, .little); }
        \\fn elsewhere(w: *W, n: u16) void { w.writeAt(u32, n * 2, .little); w.writeInt(u32, n * 2, 0, .little); w.writeInt(u32, 0, 1, n * 2, .little); }
        \\fn notAType(n: u8) void { typed(1, n + 1); tagged(u32, n + 1); }
        // No argument is the type: the receiver stands where it would be.
        \\fn receiver(o: Odd, n: u8) void { o.first(n + 1); }
    , "");
}

test "a call that names a wider type, of a function another file checked declares (#442)" {
    try expectNarrowsAcross(&.{
        .{
            "wav.zig",
            \\pub fn int(comptime T: type, out: []u8, value: T) void { _ = out; _ = value; }
            \\pub const File = struct {
            \\    pub fn int(f: *File, comptime T: type, value: T) void { _ = f; _ = value; }
            \\    pub fn tag(f: *File, T: u8, value: u8) void { _ = f; _ = T; _ = value; }
            \\};
            \\
        },
        .{
            "use.zig",
            \\const wav = @import("wav.zig");
            \\const gone = @import("gone.zig");
            \\fn function(out: []u8, n: u16) void { wav.int(u32, out, 48000 * n); }
            \\fn method(f: *wav.File, n: u16) void { f.int(u32, n * 4); }
            \\fn own(f: *wav.File, out: []u8, n: u16) void { f.int(u16, n * 4); wav.int(u16, out, n + 1); }
            \\fn notGeneric(f: *wav.File, n: u8) void { f.tag(1, n + 1); }
            \\fn unread(out: []u8, n: u16) void { gone.int(u32, out, 48000 * n); }
            \\
        },
    },
        \\use.zig:3:57 48000 * n -> wav.int names u32
        \\use.zig:4:51 n * 4 -> f.int names u32
        \\
    );
}

test "what the function says of one operand is not taken for the next" {
    try expectNarrows(
        \\fn two(sub: []const u8, i: u8, j: u8) u8 { _ = @as(usize, j); return sub[j + 1] + sub[i + 1]; }
        \\fn stores(a: u16, b: u16) u32 { if (a > 9) return 0; const x: u32 = a + 1; const y: u32 = b + 1; return x + y; }
        // The same count of tokens, of other kinds: `a + b` is not `a.b`.
        \\fn kinds(sub: []const u8, a: P, b: u8) u8 { _ = @as(usize, a + b); return sub[a.b + 1]; }
        \\const P = struct { b: u8 };
    ,
        \\1:74 j + 1 (j u8, overflows at 255)
        \\2:91 b + 1 (b u16, overflows at 65535)
        \\
    );
}

test "a function is read once: each sum of an operand gets what it says of that operand, at its width (#420)" {
    try expectNarrows(
        // Asked of `off` three times, and of `at` between them, of which
        // the function says something else: that it is cast no wider.
        \\fn many(sub: []const u8, off: u8, at: u8) u8 {
        \\    _ = .{ @as(usize, off), @as(u8, at) };
        \\    return sub[off + 1] + sub[at + 1] + sub[off + 2] + sub[at + 2] + sub[off + 3];
        \\}
        // One name at two widths: a `u16` is wider than the first `n`, and no wider than the second.
        \\fn widths(sub: []const u8, r: *Reader) !u8 {
        \\    var sum: u8 = 0;
        \\    {
        \\        const n: u8 = try r.takeByte();
        \\        sum += sub[n + 1];
        \\        _ = @as(u16, n);
        \\    }
        \\    {
        \\        const n: u16 = try r.takeInt(u16, .big);
        \\        sum += sub[n + 1];
        \\    }
        \\    return sum;
        \\}
        // The second width asked first.
        \\fn widthsTurned(sub: []const u8, r: *Reader) !u8 {
        \\    var sum: u8 = 0;
        \\    {
        \\        const n: u16 = try r.takeInt(u16, .big);
        \\        sum += sub[n + 1];
        \\        _ = @as(u16, n);
        \\    }
        \\    {
        \\        const n: u8 = try r.takeByte();
        \\        sum += sub[n + 1];
        \\    }
        \\    return sum;
        \\}
        // A length asked for twice, and a sum kept narrow twice.
        \\fn lengths(w: *Writer, len: u8, pad: u8) !void {
        \\    try w.splatByteAll(' ', len + 1);
        \\    try w.splatByteAll(' ', len + 2);
        \\    try w.writeAll(w.buffer[0..len]);
        \\    try w.splatByteAll(' ', pad + 1);
        \\    try w.splatByteAll(' ', pad + 1);
        \\    narrowly(pad + 1);
        \\}
        \\fn narrowly(n: u8) void { _ = n; }
    ,
        \\3:16 off + 1 (off u8, overflows at 255)
        \\3:45 off + 2 (off u8, overflows at 254)
        \\3:74 off + 3 (off u8, overflows at 253)
        \\9:20 n + 1 (n u8, overflows at 255)
        \\27:20 n + 1 (n u8, overflows at 255)
        \\32:29 len + 1 (len u8, overflows at 255)
        \\33:29 len + 2 (len u8, overflows at 254)
        \\
    );
}
