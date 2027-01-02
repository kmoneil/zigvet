//! Rule fifty-two, overrun: a pointer to a few bytes cast to a pointer to a
//! vector of as many, which Zig's own x86_64 backend moves 16 through.
//!
//!     const to: *align(1) @Vector(8, u8) = @ptrCast(dst[0..8]);
//!     to.* = v;
//!
//! To that backend, the Debug default on x86_64 Linux, a vector is as long
//! as the registers that hold it: 16 bytes for one of fewer, 32 for one of
//! 24. LLVM moves the 8. So the store overwrites the 8 bytes after them,
//! and a load reads those, and faults where a mapping ends, in every Debug
//! build there and nowhere else: `@ptrCast` takes it, no safety check sees
//! it, and the tests pass on a Mac and in every release mode. An image
//! decoder overran each plane it decoded by 8 bytes so, and the first sign
//! was an allocator's "free of invalid memory" some calls later, in the
//! program that used it (#569).
//!
//! What is reported is a `@ptrCast` whose result is a pointer to a
//! `@Vector` of a length and a number the file shows, itself or by a name,
//! that holds under 16 bytes, or 17 to 31, from a pointer to numbers:
//! `x[i..][0..8]`, `&x[i]`, `p + i`, a `[*]const u8`. So is
//! `std.mem.bytesAsValue` and `bytesToValue` of one, and a cast to `[*]V`
//! or `[]V`, whose vectors lie 16 bytes apart there and 4 or 8 under LLVM.
//!
//! Not reported: a load from memory shown to be as long as what is moved;
//! memory that may be a vector's own, which is as long as the backend has
//! it, or that the file does not show, as an `*anyopaque`; a vector whose
//! size a parameter picks; a cast after a test in its function of
//! `builtin.zig_backend` or of the vector's `@sizeOf`, the lengths' own
//! sign, or the other places `backend.zig` finds one; and code for another
//! CPU, which names it (`.aarch64`), or is a GPU's.
//!
//! The cast the other way, of vectors to their numbers, is in `apart.zig`.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const Taken = @import("apart.zig").Taken;
const backend = @import("backend.zig");
const expect = @import("expect.zig");
const ints = @import("ints.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;

/// What the backend moves at the least, and in multiples of up to twice
/// that: with AVX a longer vector is moved in 32 or 64.
const register = 16;

/// How many names or casts are followed from one to the next.
const deepest = 6;

/// Appends a finding for every pointer to a vector that moves more than the
/// vector's lanes hold, and for vectors with padding taken for their
/// numbers. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    // Few files write a vector.
    if (std.mem.find(u8, tree.source, "@Vector") == null) return;
    var tests: ?backend.Tests = null;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        const found = Found.at(t, node) orelse continue;
        // At the top of a file it is comptime's, which moves what is there.
        if (t.bodyAround(node) == null) continue;
        if (tests == null) {
            if (isForGpu(tree)) return;
            tests = try .init(arena, t, try otherSigns(arena, t));
        }
        if (try tests.?.guard(arena, node, tree.lastToken(node))) continue;
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.firstToken(node)),
            .hint = switch (found) {
                inline else => |one| try one.hint(arena, tree),
            },
            .detail = .{ .overrun = switch (found) {
                inline else => |one| one.detail(tree, node),
            } },
        });
    }
}

/// What the rule reports of a node.
const Found = union(enum) {
    cast: Cast,
    taken: Taken,

    fn at(t: Types, node: Node.Index) ?Found {
        if (Cast.at(t, node)) |cast| if (cast.overruns(t)) return .{ .cast = cast };
        return .{ .taken = Taken.at(t, node) orelse return null };
    }
};

/// A vector's type, whose size the file shows.
pub const Vector = struct {
    /// `@Vector(8, u8)`.
    written: Node.Index,
    lanes: u64,
    /// The bytes its lanes hold together.
    held: u64,

    fn of(t: Types, type_expr: Node.Index) ?Vector {
        const tree = t.tree;
        const written = call(t, type_expr) orelse return null;
        var buffer: [2]Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, written).?;
        if (params.len != 2) return null;
        const lanes = ints.constant(t, params[0], 0) orelse return null;
        const size = numberSize(t, params[1]) orelse return null;
        return .{ .written = written, .lanes = lanes, .held = std.math.mul(u64, lanes, size) catch return null };
    }

    /// The `@Vector` that `type_expr` is or names, whatever its size.
    fn call(t: Types, type_expr: Node.Index) ?Node.Index {
        const named = meant(t, type_expr);
        return if (isBuiltin(t.tree, named, "@Vector")) named else null;
    }

    /// The bytes Zig's own backend moves for it.
    pub fn moved(v: Vector) u64 {
        return std.mem.alignForward(u64, v.held, register);
    }

    /// The bytes from one to the next in LLVM's array of them.
    pub fn step(v: Vector) u64 {
        return std.math.ceilPowerOfTwoAssert(u64, v.held);
    }

    /// The array of its numbers: `[8]u8`.
    pub fn array(v: Vector, arena: Allocator, tree: *const Ast) Allocator.Error![]const u8 {
        var buffer: [2]Node.Index = undefined;
        return arena.print("[{d}]{s}", .{ v.lanes, tree.getNodeSource(tree.builtinCallParams(&buffer, v.written).?[1]) });
    }
};

/// Memory that is not a vector's own, given to a pointer to one.
const Cast = struct {
    vector: Vector,
    /// The pointer that is cast.
    from: Node.Index,
    /// The type of the pointer it is cast to, where one is written:
    /// `*align(1) V`.
    pointer: ?Node.Index,
    use: Finding.ToVector.Use,

    /// The cast that `node` is, when it is to a pointer to a vector.
    fn at(t: Types, node: Node.Index) ?Cast {
        const tree = t.tree;
        var buffer: [1]Node.Index = undefined;
        if (tree.fullCall(&buffer, node)) |full| return byStd(t, node, full);
        if (!isBuiltin(tree, node, "@ptrCast")) return null;
        const whole = outermost(t, node);
        const pointer = t.aliased(destination(t, whole) orelse return null);
        const full = tree.fullPtrType(pointer) orelse return null;
        const loads = full.const_token != null or isOnlyLoaded(t, whole);
        var param_buffer: [2]Node.Index = undefined;
        const params = tree.builtinCallParams(&param_buffer, node).?;
        if (params.len != 1) return null;
        return .{
            .vector = Vector.of(t, full.ast.child_type) orelse return null,
            .from = params[0],
            .pointer = pointer,
            .use = if (full.size != .one) .steps else if (loads) .loads else .stores,
        };
    }

    /// The same made by std: `std.mem.bytesToValue(@Vector(4, u8), bytes)`.
    fn byStd(t: Types, node: Node.Index, full: Ast.full.Call) ?Cast {
        const tree = t.tree;
        if (full.ast.params.len != 2) return null;
        const value = syntax.lastNameIs(tree, full.ast.fn_expr, "bytesToValue");
        if (!value and !syntax.lastNameIs(tree, full.ast.fn_expr, "bytesAsValue")) return null;
        return .{
            .vector = Vector.of(t, full.ast.params[0]) orelse return null,
            .from = full.ast.params[1],
            .pointer = null,
            .use = if (value) .value else if (isOnlyLoaded(t, node)) .loads else .stores,
        };
    }

    /// Whether more is moved through the pointer than the vector's lanes
    /// hold, from or to memory that need not be there.
    fn overruns(c: Cast, t: Types) bool {
        const v = c.vector;
        if (v.held >= 2 * register or v.held == v.moved()) return false;
        if (c.use == .steps and v.step() == v.moved()) return false;
        const memory = Memory.behind(t, c.from, 0) orelse return false;
        if (memory.vector != null) return false;
        const long = memory.length(v) orelse return false;
        return switch (c.use) {
            .value, .loads => long.of < v.moved(),
            .stores, .steps => true,
        };
    }

    pub fn detail(c: Cast, tree: *const Ast, node: Node.Index) Finding.Overrun {
        return .{ .vector = .{
            .cast = tree.getNodeSource(node),
            .vector = tree.getNodeSource(c.vector.written),
            .held = c.vector.held,
            .moved = c.vector.moved(),
            .use = c.use,
        } };
    }

    /// The same pointer at an array, which is as long as it says.
    fn hint(c: Cast, arena: Allocator, tree: *const Ast) Allocator.Error![]const u8 {
        const held = c.vector.held;
        const bytes = try arena.print("{d} byte{s}", .{ held, if (held == 1) "" else "s" });
        const array = try c.vector.array(arena, tree);
        const loaded = "what is loaded is a vector where that type is given";
        const then = switch (c.use) {
            .value, .loads => loaded,
            .stores, .steps => "a vector is stored to it as it is, and " ++ loaded,
        };
        const pointer = c.pointer orelse
            return arena.print("ask for the array, which is {s} under every backend: `{s}` for the vector's type; {s}", .{ bytes, array, then });
        const child = tree.fullPtrType(pointer).?.ast.child_type;
        const before = tree.source[tree.tokenStart(tree.firstToken(pointer))..tree.tokenStart(tree.firstToken(child))];
        return arena.print("point at the array, which is {s} under every backend: `{s}{s}` for `{s}`; {s}", .{ bytes, before, array, tree.getNodeSource(pointer), then });
    }
};

/// What the file shows of the memory behind a pointer.
pub const Memory = struct {
    /// The bytes of one of its numbers; null when the file does not show
    /// what they are, or it is of vectors.
    size: ?u64,
    /// How many there are, where that is shown.
    count: ?u64,
    /// For memory that is vectors' own, what each is.
    vector: ?Vector = null,
    /// Whether it is that of an element, `&x[i]`, and `count` how many
    /// there are with those after it.
    indexed: bool = false,

    /// The memory `pointer` points at, null where the file does not show it.
    pub fn behind(t: Types, pointer: Node.Index, depth: u8) ?Memory {
        const tree = t.tree;
        if (depth > deepest) return null;
        const n = ints.unparen(tree, pointer);
        switch (tree.nodeTag(n)) {
            .slice, .slice_open, .slice_sentinel => return ofSlice(t, tree.fullSlice(n).?, depth),
            .address_of => return ofPlace(t, ints.unparen(tree, tree.nodeData(n).node), depth),
            // `p + i`: further into the same, with less of it left.
            .add, .sub => {
                const memory = behind(t, tree.nodeData(n).node_and_node[0], depth + 1) orelse return null;
                return memory.with(null);
            },
            .field_access => if (syntax.lastNameIs(tree, n, "ptr")) return behind(t, tree.nodeData(n).node_and_token[0], depth + 1),
            else => if (throughCast(tree, n)) |cast| return behind(t, cast, depth + 1),
        }
        if (valueType(t, n, depth)) |of| return pointedAt(t, of);
        if (tree.nodeTag(n) != .identifier) return null;
        return behind(t, t.localConst(n) orelse return null, depth + 1);
    }

    /// That of `x[a..b]`.
    fn ofSlice(t: Types, full: Ast.full.Slice, depth: u8) ?Memory {
        const count = widthOf(t, full);
        const of = elementOf(t, full.ast.sliced, depth) orelse return .{ .size = null, .count = count };
        const each = at(t, of, 0) orelse return null;
        return each.with(each.times(count));
    }

    /// That of `place`, whose address is taken: for `x[i]`, it and what
    /// comes after it.
    fn ofPlace(t: Types, place: Node.Index, depth: u8) ?Memory {
        const each = at(t, valueType(t, place, depth) orelse return null, 0) orelse return null;
        if (t.tree.nodeTag(place) != .array_access) return each;
        const indexed, const index = t.tree.nodeData(place).node_and_node;
        var memory = each.with(each.times(leftOf(t, indexed, index)));
        memory.indexed = true;
        return memory;
    }

    /// The memory behind a pointer of the type `type_expr`.
    fn pointedAt(t: Types, type_expr: Node.Index) ?Memory {
        const full = t.tree.fullPtrType(t.aliased(type_expr)) orelse return null;
        const each = at(t, full.ast.child_type, 0) orelse return null;
        return if (full.size == .one) each else each.with(null);
    }

    /// A value of the type `type_expr`: a number or a vector, or an array
    /// of them.
    pub fn at(t: Types, type_expr: Node.Index, depth: u8) ?Memory {
        if (depth > deepest) return null;
        const array = t.tree.fullArrayType(t.aliased(type_expr)) orelse {
            if (numberSize(t, type_expr)) |size| return .{ .size = size, .count = 1 };
            return .{ .size = null, .count = 1, .vector = Vector.of(t, type_expr) orelse return null };
        };
        const each = at(t, array.ast.elem_type, depth + 1) orelse return null;
        return each.with(each.times(ints.constant(t, array.ast.elem_count, 0)));
    }

    /// The same, `count` of them.
    fn with(m: Memory, count: ?u64) Memory {
        var memory = m;
        memory.count = count;
        return memory;
    }

    pub fn times(m: Memory, count: ?u64) ?u64 {
        return std.math.mul(u64, m.count orelse return null, count orelse return null) catch null;
    }

    /// How many bytes there are for a pointer to `v`, as far as is shown.
    /// Null when the file does not show what they are, and there are not as
    /// many of them as `v` has lanes or bytes, which would say.
    fn length(m: Memory, v: Vector) ?struct { of: u64 } {
        if (m.size) |size| return .{ .of = std.math.mul(u64, size, m.count orelse 1) catch std.math.maxInt(u64) };
        const count = m.count orelse return null;
        return if (count > 1 and (count == v.lanes or count == v.held)) .{ .of = v.held } else null;
    }
};

/// The type of `value` as the file shows it: that of a name or a field, or
/// an element's (`rows[i]`).
fn valueType(t: Types, value: Node.Index, depth: u8) ?Node.Index {
    const n = ints.unparen(t.tree, value);
    if (t.tree.nodeTag(n) != .array_access) return ints.declaredType(t, n, 0);
    return elementOf(t, t.tree.nodeData(n).node_and_node[0], depth);
}

/// The type of an element of `indexed`: `u8` of `x` and of `x[i..]` with
/// `x: []const u8`.
fn elementOf(t: Types, indexed: Node.Index, depth: u8) ?Node.Index {
    const tree = t.tree;
    if (depth > deepest) return null;
    const n = ints.unparen(tree, indexed);
    switch (tree.nodeTag(n)) {
        .slice, .slice_open, .slice_sentinel => return elementOf(t, tree.fullSlice(n).?.ast.sliced, depth + 1),
        else => {},
    }
    const of = t.aliased(valueType(t, n, depth + 1) orelse {
        if (tree.nodeTag(n) != .identifier) return null;
        return elementOf(t, t.localConst(n) orelse return null, depth + 1);
    });
    if (types.elementOf(tree, of)) |element| return element;
    return types.elementOf(tree, t.aliased(types.pointee(tree, of) orelse return null));
}

/// How many elements the slice `full` has, where that is shown: by its
/// bounds, as `syntax.width` reads them or by constants, or for one with no
/// end by the length of the array it is of.
fn widthOf(t: Types, full: Ast.full.Slice) ?u64 {
    if (syntax.width(t.tree, full)) |width| return width;
    const last = full.ast.end.unwrap() orelse return leftOf(t, full.ast.sliced, full.ast.start);
    const end = ints.constant(t, last, 0) orelse return null;
    return std.math.sub(u64, end, ints.constant(t, full.ast.start, 0) orelse return null) catch null;
}

/// How many elements of the array `indexed`, or of the one it points at,
/// there are from `index` on, where both are shown.
fn leftOf(t: Types, indexed: Node.Index, index: Node.Index) ?u64 {
    const tree = t.tree;
    const of = t.aliased(ints.declaredType(t, indexed, 0) orelse return null);
    const array = tree.fullArrayType(t.aliased(types.pointee(tree, of) orelse of)) orelse return null;
    const count = ints.constant(t, array.ast.elem_count, 0) orelse return null;
    return std.math.sub(u64, count, ints.constant(t, index, 0) orelse return null) catch null;
}

/// What `type_expr` is where it is a name for it: `@Vector(8, u8)` of `V8`
/// with `const V8 = @Vector(8, u8);`.
fn meant(t: Types, type_expr: Node.Index) Node.Index {
    const tree = t.tree;
    var n = ints.unparen(tree, type_expr);
    for (0..deepest) |_| {
        if (tree.nodeTag(n) != .identifier) break;
        n = ints.unparen(tree, t.constInit(n) orelse break);
    }
    return n;
}

/// The bytes of a number of the type `type_expr`, by its name.
fn numberSize(t: Types, type_expr: Node.Index) ?u64 {
    const n = meant(t, type_expr);
    if (t.tree.nodeTag(n) != .identifier) return null;
    return number_sizes.get(t.tree.tokenSlice(t.tree.nodeMainToken(n)));
}

/// Pointers' own are left out, and so are a `bool` and a `u4`, whose lanes
/// are bits.
const number_sizes: std.StaticStringMap(u64) = .initComptime(.{
    .{ "u8", 1 },  .{ "i8", 1 },    .{ "u16", 2 },   .{ "i16", 2 },   .{ "f16", 2 },
    .{ "u32", 4 }, .{ "i32", 4 },   .{ "f32", 4 },   .{ "u64", 8 },   .{ "i64", 8 },
    .{ "f64", 8 }, .{ "usize", 8 }, .{ "isize", 8 }, .{ "u128", 16 }, .{ "i128", 16 },
});

const isBuiltin = syntax.isBuiltin;

/// What `node` casts, when it is a cast that leaves where a pointer points
/// as it is, and what it points at: `p` of `@alignCast(p)`.
fn throughCast(tree: *const Ast, node: Node.Index) ?Node.Index {
    for ([_][]const u8{ "@alignCast", "@constCast", "@volatileCast" }) |name| {
        if (!isBuiltin(tree, node, name)) continue;
        var buffer: [2]Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, node).?;
        return if (params.len == 1) params[0] else null;
    }
    return null;
}

/// `node` with the parentheses and such casts around it.
pub fn outermost(t: Types, node: Node.Index) Node.Index {
    var n = node;
    while (t.parents[@backingInt(n)].unwrap()) |parent| {
        if (t.tree.nodeTag(parent) != .grouped_expression and throughCast(t.tree, parent) == null) break;
        n = parent;
    }
    return n;
}

/// The type the cast `node` is given by where it is: of an `@as`, a
/// declaration, what a function returns, or a parameter of one of the
/// file's own functions.
pub fn destination(t: Types, node: Node.Index) ?Node.Index {
    const tree = t.tree;
    const parent = t.parents[@backingInt(node)].unwrap() orelse return null;
    if (tree.fullVarDecl(parent)) |decl| return decl.ast.type_node.unwrap();
    if (tree.nodeTag(parent) == .@"return") return types.returned(tree, t.enclosingFn(parent) orelse return null);
    if (isBuiltin(tree, parent, "@as")) {
        var buffer: [2]Node.Index = undefined;
        return tree.builtinCallParams(&buffer, parent).?[0];
    }
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, parent) orelse return null;
    // As many as `types.parameter` looks among.
    const params = call.ast.params[0..@min(call.ast.params.len, 255)];
    const index = std.mem.findScalar(Node.Index, params, node) orelse return null;
    const function, const receiver = t.callee(call.ast.fn_expr) orelse return null;
    const name = types.paramName(tree, function, index + receiver) orelse return null;
    return (types.parameter(tree, function, tree.tokenSlice(name)) orelse return null).type_expr;
}

/// Whether the pointer `node` makes is read through at once and never
/// stored to: `@as(*V, @ptrCast(p)).*` where neither that nor a lane of it
/// is assigned to.
fn isOnlyLoaded(t: Types, node: Node.Index) bool {
    const tree = t.tree;
    var n = node;
    while (t.parents[@backingInt(n)].unwrap()) |parent| : (n = parent) {
        if (tree.nodeTag(parent) == .deref) return !isChanged(t, parent);
        if (tree.nodeTag(parent) != .grouped_expression and !isBuiltin(tree, parent, "@as")) return false;
    }
    return false;
}

/// Whether `place`, or a part of it, is assigned to or has its address
/// taken where it is written.
fn isChanged(t: Types, place: Node.Index) bool {
    const tree = t.tree;
    var n = place;
    while (t.parents[@backingInt(n)].unwrap()) |parent| : (n = parent) switch (tree.nodeTag(parent)) {
        .grouped_expression => {},
        .array_access => if (tree.nodeData(parent).node_and_node[0] != n) return false,
        else => {
            const operator = tree.nodeMainToken(parent);
            const changes = t.changes(operator, operator);
            return changes.len > 0 and (tree.nodeTag(parent) == .address_of or tree.firstToken(parent) == tree.firstToken(n));
        },
    };
    return false;
}

/// Whether the file is a GPU's code, which no backend for x86_64 compiles.
fn isForGpu(tree: *const Ast) bool {
    for (tree.tokens.items(.tag), 0..) |tag, i| switch (tag) {
        .keyword_addrspace => return true,
        .builtin => for ([_][]const u8{ "@workItemId", "@workGroupId", "@workGroupSize" }) |name| {
            if (std.mem.eql(u8, tree.tokenSlice(@intCast(i)), name)) return true;
        },
        else => {},
    };
    return false;
}

/// The tokens by which a file shows that it has thought of how long its
/// vectors are, other than `zig_backend`: `@sizeOf` of one, and the name of
/// a CPU that is not x86_64.
fn otherSigns(arena: Allocator, t: Types) Allocator.Error![]const Ast.TokenIndex {
    const tree = t.tree;
    var signs: std.ArrayList(Ast.TokenIndex) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        const token = switch (tree.nodeTag(node)) {
            .enum_literal => tree.nodeMainToken(node),
            .field_access => tree.nodeData(node).node_and_token[1],
            else => {
                if (isSizeOfVector(t, node)) try signs.append(arena, tree.nodeMainToken(node));
                continue;
            },
        };
        if (other_cpus.has(tree.tokenSlice(token))) try signs.append(arena, token);
    }
    return signs.items;
}

/// `@sizeOf` of a vector, or of what another value is, which may be one.
fn isSizeOfVector(t: Types, node: Node.Index) bool {
    if (!isBuiltin(t.tree, node, "@sizeOf")) return false;
    var buffer: [2]Node.Index = undefined;
    const params = t.tree.builtinCallParams(&buffer, node).?;
    if (params.len != 1) return false;
    return Vector.call(t, params[0]) != null or isBuiltin(t.tree, meant(t, params[0]), "@TypeOf");
}

/// As `std.Target.Cpu.Arch` names them, and what asks it.
const other_cpus: std.StaticStringMap(void) = .initComptime(.{
    .{"aarch64"}, .{"aarch64_be"}, .{"isAARCH64"}, .{"arm"},     .{"armeb"},   .{"isArm"},   .{"thumb"},       .{"isThumb"},
    .{"wasm32"},  .{"wasm64"},     .{"isWasm"},    .{"riscv32"}, .{"riscv64"}, .{"isRISCV"}, .{"nvptx"},       .{"nvptx64"},
    .{"isNvptx"}, .{"amdgcn"},     .{"spirv32"},   .{"spirv64"}, .{"isSpirV"}, .{"s390x"},   .{"powerpc64le"},
});

/// Runs the rule over `source` and compares one line per finding,
/// `line:col use held > moved cast`, in source order.
fn expectOverruns(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const o = finding.detail.overrun.vector;
        try out.writer.print("{d}:{d} {t} {d} > {d} {s}\n", .{ loc.line + 1, loc.column + 1, o.use, o.moved, o.held, o.cast });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a pointer to a few bytes cast to a pointer to a vector of as many (#569)" {
    try expectOverruns(
        \\fn store(dst: []u8, v: @Vector(8, u8)) void { const to: *align(1) @Vector(8, u8) = @ptrCast(dst[0..8]); to.* = v; }
        \\fn load(src: []const u8) @Vector(4, u8) { return @as(*align(1) const @Vector(4, u8), @ptrCast(src[0..4])).*; }
        \\fn at(src: []const u8, i: usize) @Vector(8, u8) { return @as(*align(1) const @Vector(8, u8), @ptrCast(src[i..][0..8])).*; }
        \\fn one(p: *const u8) @Vector(4, u8) { return @as(*align(1) const @Vector(4, u8), @ptrCast(p)).*; }
        \\fn many(p: [*]const u8) @Vector(4, u8) { return (@as(*align(1) const @Vector(4, u8), (@ptrCast(p)))).*; }
        \\fn after(s: []u8, i: usize) void { @as(*align(1) @Vector(8, u8), @ptrCast(s.ptr + i - 8)).* = @splat(0); }
        \\fn element(m: *const Table, i: usize) @Vector(8, u8) { return @as(*align(1) const @Vector(8, u8), @ptrCast(&m.rows[1][i])).*; }
        \\const Table = struct { rows: [3][256]u8 };
        \\fn number(x: *u64) void { const v: *@Vector(8, u8) = @ptrCast(x); v.* = @splat(0); }
        \\fn local(s: []u8) void { const part = s[4..]; const p = part.ptr; @as(*align(1) @Vector(2, u16), @ptrCast(@alignCast(p))).* = @splat(0); }
        \\fn pointers(planes: [3][*]u8) void { @as(*align(1) @Vector(8, u8), @ptrCast(planes[1])).* = @splat(0); }
        \\fn added(p: [*]f32) void { @as(*align(4) @Vector(2, f32), @ptrCast(p)).* += @splat(1); @as(*align(4) @Vector(2, f32), @ptrCast(p)).*[0] = 1; }
        \\fn unknown(img: anytype) void { @as(*align(1) @Vector(4, u8), @ptrCast(img.data[0..4])).* = @splat(0); @as(*align(1) @Vector(4, i16), @ptrCast(img.data[0..8])).* = @splat(0); }
        \\fn samples(track: anytype) @Vector(4, i16) { return @as(*const @Vector(4, i16), @ptrCast(track.samples[0..4])).*; }
        \\fn std1(b: []const u8) @Vector(4, u8) { return std.mem.bytesToValue(@Vector(4, u8), b); }
        \\fn std2(b: []u8) void { std.mem.bytesAsValue(@Vector(8, u8), b[0..8]).* = @splat(0); }
        \\fn std3(b: []u8) @Vector(8, u8) { return std.mem.bytesAsValue(@Vector(8, u8), b[0..8]).*; }
    ,
        \\1:84 stores 16 > 8 @ptrCast(dst[0..8])
        \\2:86 loads 16 > 4 @ptrCast(src[0..4])
        \\3:94 loads 16 > 8 @ptrCast(src[i..][0..8])
        \\4:82 loads 16 > 4 @ptrCast(p)
        \\5:87 loads 16 > 4 @ptrCast(p)
        \\6:66 stores 16 > 8 @ptrCast(s.ptr + i - 8)
        \\7:99 loads 16 > 8 @ptrCast(&m.rows[1][i])
        \\9:54 stores 16 > 8 @ptrCast(x)
        \\10:98 stores 16 > 4 @ptrCast(@alignCast(p))
        \\11:68 stores 16 > 8 @ptrCast(planes[1])
        \\12:59 stores 16 > 8 @ptrCast(p)
        \\12:119 stores 16 > 8 @ptrCast(p)
        \\13:63 stores 16 > 4 @ptrCast(img.data[0..4])
        \\13:135 stores 16 > 8 @ptrCast(img.data[0..8])
        \\14:81 loads 16 > 8 @ptrCast(track.samples[0..4])
        \\15:48 value 16 > 4 std.mem.bytesToValue(@Vector(4, u8), b)
        \\16:25 stores 16 > 8 std.mem.bytesAsValue(@Vector(8, u8), b[0..8])
        \\17:42 loads 16 > 8 std.mem.bytesAsValue(@Vector(8, u8), b[0..8])
        \\
    );
}

test "the vector and the pointer by a name, and the cast by where it is" {
    try expectOverruns(
        \\const lanes = 2 * 4;
        \\const Byte = u8;
        \\const Eight = @Vector(lanes, Byte);
        \\const V = Eight;
        \\const Ref = *align(1) const V;
        \\const Row = [4]f32;
        \\fn aliased(p: [*]const u8) V { return @as(*align(1) const V, @ptrCast(p)).*; }
        \\fn returns(p: [*]const u8) Ref { return @ptrCast(p); }
        \\fn fails(p: [*]const u8) !Ref { return @alignCast(@ptrCast(p)); }
        \\fn gives(s: []u8) void { zero(@ptrCast(s[0..8])); }
        \\fn zero(v: *align(1) V) void { v.* = @splat(0); }
        \\fn inside(rows: []Row, i: usize) void { const Three = @Vector(3, f32); const v: *align(4) Three = @ptrCast(&rows[i]); v.* = @splat(0); }
        \\fn counted(s: []Byte) void { const v: *align(1) V = @ptrCast(s[0..lanes]); v.* = @splat(0); }
        \\const Writer = struct { out: [*]u8, fn put(w: *Writer, v: V) void { @as(*align(1) V, @ptrCast(w.out)).* = v; } };
    ,
        \\7:62 loads 16 > 8 @ptrCast(p)
        \\8:41 loads 16 > 8 @ptrCast(p)
        \\9:51 loads 16 > 8 @ptrCast(p)
        \\10:31 stores 16 > 8 @ptrCast(s[0..8])
        \\12:99 stores 16 > 12 @ptrCast(&rows[i])
        \\13:53 stores 16 > 8 @ptrCast(s[0..lanes])
        \\14:86 stores 16 > 8 @ptrCast(w.out)
        \\
    );
}

test "a vector of 17 to 31 bytes, and vectors one after another" {
    try expectOverruns(
        \\fn three(x: *const [3]u64) @Vector(3, u64) { return @as(*const @Vector(3, u64), @ptrCast(x)).*; }
        \\fn bytes(p: [*]u8) void { @as(*align(1) @Vector(24, u8), @ptrCast(p)).* = @splat(0); }
        \\fn sixteen(p: [*]u8) void { @as(*align(1) @Vector(16, u8), @ptrCast(p)).* = @splat(0); }
        \\fn thirtyTwo(p: [*]u8) void { @as(*align(1) @Vector(32, u8), @ptrCast(p)).* = @splat(0); }
        \\fn long(p: [*]u8) void { @as(*align(1) @Vector(40, u8), @ptrCast(p)).* = @splat(0); }
        \\fn slices(s: []const u8) []align(1) const @Vector(4, u8) { return @ptrCast(s); }
        \\fn pointers(p: [*]u16) void { const v: [*]align(2) @Vector(4, u16) = @ptrCast(p); v[1] = @splat(0); }
        \\fn asLong(p: [*]f32) void { const v: [*]align(4) @Vector(3, f32) = @ptrCast(p); v[1] = @splat(0); }
        \\fn none(p: [*]u8) void { @as(*align(1) @Vector(0, u8), @ptrCast(p)).* = .{}; }
    ,
        \\1:81 loads 32 > 24 @ptrCast(x)
        \\2:58 stores 32 > 24 @ptrCast(p)
        \\6:67 steps 16 > 4 @ptrCast(s)
        \\7:70 steps 16 > 8 @ptrCast(p)
        \\
    );
}

test "not reported: memory as long as what is moved, a vector's own, or not shown" {
    try expectOverruns(
        \\const V = @Vector(8, u8);
        \\fn long(x: *const [16]u8) V { return @as(*align(1) const V, @ptrCast(x)).*; }
        \\fn longSlice(s: []const u8, i: usize) V { return @as(*align(1) const V, @ptrCast(s[i..][0..16])).*; }
        \\fn loaded(x: *[16]u8) V { return @as(*align(1) V, @ptrCast(x)).*; }
        \\fn given(x: *[16]u8, y: *V) void { y.* = @as(*align(1) V, @ptrCast(x)).*; y.* += @as(*align(1) V, @ptrCast(x)).*; y[0] = @as(*align(1) V, @ptrCast(x)).*[0]; y[@as(*align(1) V, @ptrCast(x)).*[0]] = 0; }
        \\fn first(x: *const [32]u8) V { return @as(*align(1) const V, @ptrCast(&x[8])).*; }
        \\fn rest(x: *const [32]u8) V { return @as(*align(1) const V, @ptrCast(x[8..])).*; }
        \\fn wide(x: *const u128) V { return @as(*const V, @ptrCast(x)).*; }
        \\fn own(x: *V) *const V { return @ptrCast(x); }
        \\fn ofMany(xs: []V, i: usize) *const V { return @ptrCast(&xs[i]); }
        \\fn part(xs: []V) *const V { return @ptrCast(xs[0..1]); }
        \\fn eight(xs: []V) *const V { return @ptrCast(xs[0..8]); }
        \\const Pixel = extern struct { rgba: [4]u8 };
        \\fn pixels(xs: []Pixel) *align(1) const V { return @ptrCast(xs[0..8]); }
        \\fn context(x: *anyopaque) V { return @as(*V, @ptrCast(@alignCast(x))).*; }
        \\fn notShown(img: anytype, i: usize) V { return @as(*align(1) const V, @ptrCast(&img.data[i])).*; }
        \\fn otherCount(img: anytype) V { return @as(*align(1) const V, @ptrCast(img.data[0..2])).*; }
        \\fn oneOf(img: anytype) @Vector(1, u8) { return @as(*const @Vector(1, u8), @ptrCast(img.data[0..1])).*; }
        \\fn picked(comptime n: usize, s: []u8) void { @as(*align(1) @Vector(n, u8), @ptrCast(s[0..n])).* = @splat(0); }
        \\fn typed(comptime T: type, s: []T) void { @as(*align(1) @Vector(4, T), @ptrCast(s[0..4])).* = @splat(0); }
        \\fn bits(p: [*]u8) void { @as(*align(1) @Vector(8, bool), @ptrCast(p)).* = @splat(false); }
        \\fn array(p: [*]u8, v: V) void { @as(*align(1) [8]u8, @ptrCast(p)).* = v; }
        \\fn notOurs(p: [*]u8) void { other.zero(@ptrCast(p)); _ = @ptrCast(p); other.fill(V, p[0..8]); }
        \\const top: *align(1) const V = @ptrCast(bytes[0..8]);
        \\const bytes: []const u8 = "eight ch";
    , "");
}

test "reported: a store to memory that is longer, and a load too near its end" {
    try expectOverruns(
        \\const V = @Vector(8, u8);
        \\fn stored(x: *[16]u8) void { @as(*align(1) V, @ptrCast(x)).* = @splat(0); }
        \\fn last(x: *const [32]u8) V { return @as(*align(1) const V, @ptrCast(&x[24])).*; }
        \\fn rest(x: *const [32]u8) V { return @as(*align(1) const V, @ptrCast(x[24..])).*; }
        \\fn somewhere(x: *const [32]u8, i: usize) V { return @as(*align(1) const V, @ptrCast(&x[i])).*; }
        \\fn further(x: *const [32]u8, i: usize) V { return @as(*align(1) const V, @ptrCast(x[0..].ptr + i)).*; }
    ,
        \\2:47 stores 16 > 8 @ptrCast(x)
        \\3:61 loads 16 > 8 @ptrCast(&x[24])
        \\4:61 loads 16 > 8 @ptrCast(x[24..])
        \\5:76 loads 16 > 8 @ptrCast(&x[i])
        \\6:74 loads 16 > 8 @ptrCast(x[0..].ptr + i)
        \\
    );
}

test "not reported: after a test of the backend, of the vector's size or of another CPU" {
    try expectOverruns(
        \\const V = @Vector(8, u8);
        \\const llvm = builtin.zig_backend == .stage2_llvm;
        \\fn byPointer(comptime n: usize) bool { return @sizeOf(@Vector(n, u8)) == n; }
        \\const neon = builtin.cpu.arch == .aarch64;
        \\fn backendIf(p: [*]u8, v: V) void { if (llvm) { @as(*align(1) V, @ptrCast(p)).* = v; } else p[0..8].* = v; }
        \\fn size(p: [*]u8, v: V) void { if (@sizeOf(V) == 8) { @as(*align(1) V, @ptrCast(p)).* = v; } else p[0..8].* = v; }
        \\fn function(p: [*]u8, v: V) void { if (comptime byPointer(8)) { @as(*align(1) V, @ptrCast(p)).* = v; } else p[0..8].* = v; }
        \\fn sized(s: []u8, v: V) void { @as(*align(1) V, @ptrCast(s[0..@sizeOf(V)])).* = v; }
        \\fn stepped(s: []u8, v: V) void { var i: usize = 0; while (i + @sizeOf(@TypeOf(v)) <= s.len) : (i += 16) @as(*align(1) V, @ptrCast(s.ptr + i)).* = v; }
        \\fn cpu(p: [*]u8, v: V) void { if (neon) { @as(*align(1) V, @ptrCast(p)).* = v; } else p[0..8].* = v; }
        \\fn asked(p: [*]u8, v: V) void { if (builtin.cpu.arch.isWasm()) @as(*align(1) V, @ptrCast(p)).* = v; }
        \\pub fn put(p: [*]u8, v: V) void { if (byPointer(8)) putFast(p, v) else p[0..8].* = v; }
        \\fn putFast(p: [*]u8, v: V) void { @as(*align(1) V, @ptrCast(p)).* = v; }
    , "");
    try expectOverruns(
        \\comptime { if (builtin.cpu.arch != .nvptx64) @compileError("a kernel"); }
        \\fn put(p: [*]u8) void { @as(*align(1) @Vector(8, u8), @ptrCast(p)).* = @splat(0); }
    , "");
    try expectOverruns(
        \\comptime { std.debug.assert(@sizeOf(@Vector(8, u8)) == 8); }
        \\fn put(p: [*]u8) void { @as(*align(1) @Vector(8, u8), @ptrCast(p)).* = @splat(0); }
    , "");
    try expectOverruns(
        \\var shared: [8]u32 addrspace(.shared) = undefined;
        \\fn put(p: [*]u32) void { @as(*align(8) @Vector(2, u32), @ptrCast(@alignCast(p))).* = @splat(0); }
    , "");
    try expectOverruns(
        \\export fn kernel(p: [*]u32) callconv(.kernel) void { @as(*align(8) @Vector(2, u32), @ptrCast(@alignCast(p + @workItemId(0)))).* = @splat(0); }
    , "");
}

test "reported: after what tests neither the backend nor the vector's size" {
    try expectOverruns(
        \\const V = @Vector(8, u8);
        \\fn other(p: [*]u8, v: V) void { if (@sizeOf(u32) == 4) @as(*align(1) V, @ptrCast(p)).* = v; }
        \\fn avx(p: [*]u8, v: V) void { if (builtin.cpu.has(.x86, .avx2)) @as(*align(1) V, @ptrCast(p)).* = v; }
        \\fn mode(p: [*]u8, v: V) void { if (builtin.mode != .Debug) @as(*align(1) V, @ptrCast(p)).* = v; }
        \\fn later(p: [*]u8, v: V) void { @as(*align(1) V, @ptrCast(p)).* = v; if (@sizeOf(V) == 8) return; }
        \\fn sizes(p: [*]u8, v: V) void { @memset(p[0..8], @workers(0)); @as(*align(1) V, @ptrCast(p)).* = v; }
    ,
        \\2:73 stores 16 > 8 @ptrCast(p)
        \\3:82 stores 16 > 8 @ptrCast(p)
        \\4:77 stores 16 > 8 @ptrCast(p)
        \\5:50 stores 16 > 8 @ptrCast(p)
        \\6:81 stores 16 > 8 @ptrCast(p)
        \\
    );
}

test "odd code: a cast with nothing to cast, a vector of too many, a name that is its own" {
    try expectOverruns(
        \\const Loop = Loop;
        \\const Large = @Vector(0xffff_ffff_ffff_ffff, u64);
        \\fn a(p: [*]u8) void { @as(*align(1) Large, @ptrCast(p)).* = 0; @as(*align(1) Loop, @ptrCast(p)).* = 0; }
        \\fn b(p: [*]u8) void { @as(*align(1) @Vector(8, u8), @ptrCast()).* = 0; @as(*align(1) @Vector(8), @ptrCast(p)).* = 0; @as(@ptrCast(p)).* = 0; }
        \\fn c() void { @as(*align(1) @Vector(8, u8), @ptrCast(@alignCast())).* = @sizeOf(); std.mem.bytesToValue(@Vector(8, u8)); }
        \\fn d(p: Loop) void { @as(*align(1) @Vector(8, u8), @ptrCast(p)).* = 0; }
    , "");
}

test "the message and the hint" {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa,
        \\fn store(dst: []u8, v: @Vector(8, u8)) void { const to: *align(1) @Vector(8, u8) = @ptrCast(dst[0..8]); to.* = v; }
        \\fn load(src: []const u8) @Vector(1, u8) { return @as(*align(1) const @Vector(1, u8), @ptrCast(src.ptr)).*; }
        \\fn value(src: []const u8) V { return std.mem.bytesToValue(V, src[0..8]); }
        \\const V = @Vector(4, i16);
        \\fn many(p: [*]u8) [*]align(1) V { return @ptrCast(p); }
    , .{});
    defer tree.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        try report.appendMessage(&out, finding);
        try out.writer.print("\n{s}\n", .{finding.hint});
    }
    try expect.findings(@src(),
        \\`@ptrCast(dst[0..8])` points at a vector of 8 bytes, `@Vector(8, u8)`, and Zig's own x86_64 backend, the Debug default on x86_64 Linux, moves 16 for it: a store overwrites the 8 after them, and a load faults where a mapping ends, while LLVM's, in every release mode and on aarch64, is right
        \\point at the array, which is 8 bytes under every backend: `*align(1) [8]u8` for `*align(1) @Vector(8, u8)`; a vector is stored to it as it is, and what is loaded is a vector where that type is given
        \\`@ptrCast(src.ptr)` points at a vector of 1 byte, `@Vector(1, u8)`, and Zig's own x86_64 backend, the Debug default on x86_64 Linux, moves 16 for it: the 15 after it are read too, which faults where a mapping ends, while LLVM's, in every release mode and on aarch64, is right
        \\point at the array, which is 1 byte under every backend: `*align(1) const [1]u8` for `*align(1) const @Vector(1, u8)`; what is loaded is a vector where that type is given
        \\`std.mem.bytesToValue(V, src[0..8])` loads a vector of 8 bytes, `@Vector(4, i16)`, and Zig's own x86_64 backend, the Debug default on x86_64 Linux, moves 16 for it: the 8 after them are read too, which faults where a mapping ends, while LLVM's, in every release mode and on aarch64, is right
        \\ask for the array, which is 8 bytes under every backend: `[4]i16` for the vector's type; what is loaded is a vector where that type is given
        \\`@ptrCast(p)` points at vectors of 8 bytes, `@Vector(4, i16)`, which lie 16 apart to Zig's own x86_64 backend, the Debug default on x86_64 Linux: each after the first is read from or stored to the wrong place there, while LLVM's, in every release mode and on aarch64, is right
        \\point at the array, which is 8 bytes under every backend: `[*]align(1) [4]i16` for `[*]align(1) V`; a vector is stored to it as it is, and what is loaded is a vector where that type is given
        \\
    , out.written());
}
