//! The other way round of rule overrun: many vectors, each with padding
//! after its numbers, taken for those numbers alone (#572).
//!
//!     const numbers: []const f32 = @ptrCast(points); // []const @Vector(2, f32)
//!
//! To Zig's own x86_64 backend, the Debug default on x86_64 Linux, the
//! vectors of a slice lie a multiple of 16 bytes apart, and `numbers` is
//! twice as long as there are any, each pair followed by 8 bytes of padding.
//! LLVM lays them 8 apart. It pads a vector whose numbers hold no power of
//! two, as `@Vector(3, f32)`, so that one is wrong in every build. Nothing
//! faults and no safety check sees it: the numbers are wrong (measured on
//! 0.17.1, each form below run under both backends).
//!
//! What is reported is a `@ptrCast` of a `[]V`, a `[*]V` or a `*[n]V` to a
//! pointer to numbers, or to arrays of them, and the bytes of some, or of
//! one, given straight to what writes, reads, hashes, compares or sends them
//! (`file.writeAll(std.mem.sliceAsBytes(points))`), or makes them numbers.
//!
//! Not reported: one vector's pointer cast to its own numbers, which come
//! first; `&points[i]`, which may be meant as one; arrays as long as the
//! vector is with its padding under every backend (`[4]f32` for three); a
//! `@memset`, which fills the padding as well; bytes given to anything
//! else, which may go back to the same type; and what overrun itself is
//! quiet about, a test of the backend or of a vector's `@sizeOf`.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const overrun = @import("overrun.zig");
const Memory = overrun.Memory;
const Vector = overrun.Vector;
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;

/// Vectors taken for their numbers.
pub const Taken = struct {
    vector: Vector,
    /// What their bytes are given to, `writeAll`; null for a pointer to
    /// their numbers.
    to: ?[]const u8,

    /// What `node` takes so, when it does.
    pub fn at(t: Types, node: Node.Index) ?Taken {
        const from = pointerTaken(t.tree, node) orelse return null;
        const whole = typed(t, node);
        const to = receiver(t, whole);
        const row = if (to == null) rowOf(t, node, whole) orelse return null else null;
        const memory = Memory.behind(t, from, 0) orelse return null;
        const vector = memory.vector orelse return null;
        if (!isPadded(vector)) return null;
        if (row) |r| if (memory.indexed or memory.count == 1 or !r.takesPadding(memory, vector)) return null;
        return .{ .vector = vector, .to = to };
    }

    pub fn detail(taken: Taken, tree: *const Ast, node: Node.Index) Finding.Overrun {
        const v = taken.vector;
        return .{ .numbers = .{
            .cast = tree.getNodeSource(node),
            .vector = tree.getNodeSource(v.written),
            .held = v.held,
            .apart = v.step(),
            .apart_own = v.moved(),
            .to = taken.to,
        } };
    }

    /// The same numbers in arrays, which have no padding.
    pub fn hint(taken: Taken, arena: Allocator, tree: *const Ast) Allocator.Error![]const u8 {
        const v = taken.vector;
        return arena.print("keep them as arrays, which lie {d} byte{s} apart under every backend: `{s}` for `{s}`; a vector is stored to one as it is, and one is loaded as a vector where that type is given", .{
            v.held, if (v.held == 1) "" else "s", try v.array(arena, tree), tree.getNodeSource(v.written),
        });
    }
};

/// The pointer that `node` takes the numbers or the bytes behind:
/// `points` of `@ptrCast(points)` and of `std.mem.sliceAsBytes(points)`.
fn pointerTaken(tree: *const Ast, node: Node.Index) ?Node.Index {
    var buffer: [2]Node.Index = undefined;
    if (syntax.isBuiltin(tree, node, "@ptrCast")) {
        const params = tree.builtinCallParams(&buffer, node).?;
        return if (params.len == 1) params[0] else null;
    }
    const call = tree.fullCall(buffer[0..1], node) orelse return null;
    if (call.ast.params.len != 1) return null;
    for ([_][]const u8{ "sliceAsBytes", "asBytes" }) |name| {
        if (syntax.lastNameIs(tree, call.ast.fn_expr, name)) return call.ast.params[0];
    }
    return null;
}

/// `node` with the parentheses, the casts and the types given to it, as
/// `@as([]const u8, @ptrCast(points))`.
fn typed(t: Types, node: Node.Index) Node.Index {
    var n = overrun.outermost(t, node);
    while (t.parents[@backingInt(n)].unwrap()) |parent| {
        if (!syntax.isBuiltin(t.tree, parent, "@as")) break;
        n = overrun.outermost(t, parent);
    }
    return n;
}

/// What takes bytes as they lie, and goes by all there are.
const receivers: std.StaticStringMap(void) = .initComptime(.{
    .{"write"},  .{"writeAll"},     .{"writeStreamingAll"}, .{"writePositionalAll"}, .{"pwrite"},  .{"pwriteAll"},
    .{"read"},   .{"readAll"},      .{"readNoEof"},         .{"readPositionalAll"},  .{"pread"},   .{"preadAll"},
    .{"update"}, .{"readSliceAll"}, .{"hash"},              .{"send"},               .{"sendAll"}, .{"eql"},
});

/// The name of the function that the bytes `whole` are given to, when it is
/// one of `receivers`, or `bytesAsSlice` for numbers.
fn receiver(t: Types, whole: Node.Index) ?[]const u8 {
    const tree = t.tree;
    const parent = t.parents[@backingInt(whole)].unwrap() orelse return null;
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, parent) orelse return null;
    if (call.ast.fn_expr == whole) return null;
    const name = syntax.lastName(tree, call.ast.fn_expr) orelse return null;
    if (receivers.has(name)) return name;
    if (!std.mem.eql(u8, name, "bytesAsSlice") or call.ast.params.len != 2) return null;
    const element = Memory.at(t, call.ast.params[0], 0) orelse return null;
    return if (element.vector == null) name else null;
}

/// What a pointer to numbers goes through them by.
const Row = struct {
    /// The bytes of one: 4 of `[]f32`, 8 of `[][2]f32`.
    size: u64,
    /// Those of the array a pointer to one points at.
    all: ?u64,

    /// Whether going through `memory`, of `v`s, by it meets their padding.
    /// A row as long as a vector with its padding, under every backend, has
    /// it where the vector has, and what ends within the first vector meets
    /// none. Who points at an array as long as the vectors are with LLVM's
    /// has counted it.
    fn takesPadding(row: Row, memory: Memory, v: Vector) bool {
        if (row.all) |all| {
            if (all <= v.held) return false;
            if (v.step() != v.held and all == memory.times(v.step())) return false;
        }
        if (row.size == 1 and v.held != v.lanes) return false;
        return v.step() != v.moved() or row.size % v.step() != 0;
    }
};

/// The row of the pointer that the `@ptrCast` `node` gives, `whole` with the
/// types around it, when it is one to numbers, and not for a `@memset`.
fn rowOf(t: Types, node: Node.Index, whole: Node.Index) ?Row {
    const tree = t.tree;
    if (!syntax.isBuiltin(tree, node, "@ptrCast")) return null;
    const pointer = tree.fullPtrType(t.aliased(overrun.destination(t, overrun.outermost(t, node)) orelse return null)) orelse return null;
    if (t.parents[@backingInt(whole)].unwrap()) |parent| {
        var buffer: [2]Node.Index = undefined;
        if (syntax.isBuiltin(tree, parent, "@memset") and tree.builtinCallParams(&buffer, parent).?[0] == whole) return null;
    }
    const child = pointer.ast.child_type;
    if (pointer.size != .one) return .{ .size = bytesOf(t, child) orelse return null, .all = null };
    const array = tree.fullArrayType(t.aliased(child)) orelse return null;
    return .{ .size = bytesOf(t, array.ast.elem_type) orelse return null, .all = bytesOf(t, child) orelse return null };
}

/// The bytes of a number of the type `type_expr`, or of an array of them.
fn bytesOf(t: Types, type_expr: Node.Index) ?u64 {
    const memory = Memory.at(t, type_expr, 0) orelse return null;
    if (memory.vector != null) return null;
    return std.math.mul(u64, memory.size orelse return null, memory.count orelse return null) catch null;
}

/// Whether there is padding after the numbers of `v`, under one backend at
/// the least. One of more than a page is none that anyone writes, and its
/// size need not fit.
fn isPadded(v: Vector) bool {
    if (v.held == 0 or v.held > 4096) return false;
    return v.held != v.moved() or v.held != v.step();
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col held, apart (own) cast [-> to]`, in source order.
fn expectApart(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try overrun.check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const o = finding.detail.overrun.numbers;
        try out.writer.print("{d}:{d} {d}, {d} ({d}) {s}", .{ loc.line + 1, loc.column + 1, o.held, o.apart, o.apart_own, o.cast });
        if (o.to) |to| try out.writer.print(" -> {s}", .{to});
        try out.writer.writeByte('\n');
    }
    try expect.findings(@src(), expected, out.written());
}

test "many vectors cast to a pointer to their numbers (#572)" {
    try expectApart(
        \\const V2 = @Vector(2, f32);
        \\const Mesh = struct { points: []V2, fixed: [3]V2 };
        \\fn slice(s: []const V2) []const f32 { return @ptrCast(s); }
        \\fn many(s: [*]const V2) [*]const f32 { return @ptrCast(s); }
        \\fn array(s: *const [3]V2) []const f32 { return @ptrCast(s); }
        \\fn toArray(s: *const [3]V2) *const [6]f32 { return @ptrCast(s); }
        \\fn rows(s: []const V2) []const [2]f32 { return @ptrCast(s); }
        \\fn wideRows(s: []const V2) []const [4]f32 { return @ptrCast(s); }
        \\fn others(s: []const V2) []const u32 { return @ptrCast(s); }
        \\fn pointer(s: []const V2) void { const p: [*]const f32 = @ptrCast(@alignCast(s.ptr)); use(p); }
        \\fn part(s: []const V2, n: usize) void { const p = @as([]const f32, @ptrCast(s[0..n])); use(p); }
        \\fn local() void { var all: [3]V2 = undefined; const p: [*]f32 = @ptrCast(&all); use(p); }
        \\fn named(s: []V2) void { const t = s; fill(@ptrCast(t)); }
        \\fn fill(numbers: []f32) void { for (numbers) |*n| n.* = 1; }
        \\fn field(m: *Mesh) void { fill(@ptrCast(m.points)); fill(@ptrCast(&m.fixed)); }
        \\fn three(s: []const @Vector(3, f32)) []const f32 { return @ptrCast(s); }
        \\fn five(s: []const @Vector(5, f64)) []const f64 { return @ptrCast(s); }
        \\fn six(s: []const @Vector(6, f64)) []const f64 { return @ptrCast(s); }
        \\fn tight(s: *const [2]@Vector(3, u8)) *const [6]u8 { return @ptrCast(s); }
        \\fn bytes(s: []const @Vector(4, u8)) []const u8 { return @ptrCast(s); }
        \\fn after(s: [*]const V2, i: usize) [*]const f32 { return @ptrCast(s + i); }
    ,
        \\3:46 8, 8 (16) @ptrCast(s)
        \\4:47 8, 8 (16) @ptrCast(s)
        \\5:48 8, 8 (16) @ptrCast(s)
        \\6:52 8, 8 (16) @ptrCast(s)
        \\7:48 8, 8 (16) @ptrCast(s)
        \\8:52 8, 8 (16) @ptrCast(s)
        \\9:47 8, 8 (16) @ptrCast(s)
        \\10:58 8, 8 (16) @ptrCast(@alignCast(s.ptr))
        \\11:68 8, 8 (16) @ptrCast(s[0..n])
        \\12:65 8, 8 (16) @ptrCast(&all)
        \\13:44 8, 8 (16) @ptrCast(t)
        \\15:32 8, 8 (16) @ptrCast(m.points)
        \\15:58 8, 8 (16) @ptrCast(&m.fixed)
        \\16:59 12, 16 (16) @ptrCast(s)
        \\17:58 40, 64 (48) @ptrCast(s)
        \\18:57 48, 64 (48) @ptrCast(s)
        \\19:61 3, 4 (16) @ptrCast(s)
        \\20:57 4, 4 (16) @ptrCast(s)
        \\21:58 8, 8 (16) @ptrCast(s + i)
        \\
    );
}

test "the bytes of vectors given to what writes, reads, hashes or sends them (#572)" {
    try expectApart(
        \\const V2 = @Vector(2, f32);
        \\fn write(w: *std.Io.Writer, s: []const V2) !void { try w.writeAll(std.mem.sliceAsBytes(s)); }
        \\fn cast(w: *std.Io.Writer, s: []const V2) !void { try w.writeAll(@ptrCast(s)); }
        \\fn typedCast(w: *std.Io.Writer, s: []const V2) !void { try w.writeAll(@as([]const u8, @ptrCast(s))); }
        \\fn file(f: std.Io.File, io: std.Io, s: []const V2) !void { try f.writeStreamingAll(io, std.mem.sliceAsBytes(s)); }
        \\fn read(r: *std.Io.Reader, s: []V2) !void { try r.readSliceAll(std.mem.sliceAsBytes(s)); }
        \\fn hash(s: []const V2) u64 { return std.hash.Wyhash.hash(0, std.mem.sliceAsBytes(s)); }
        \\fn one(h: *std.hash.Wyhash, v: V2) void { h.update(std.mem.asBytes(&v)); }
        \\fn three(h: *std.hash.Wyhash, v: @Vector(3, f32)) void { h.update(std.mem.asBytes(&v)); }
        \\fn numbers(s: []V2) []f32 { return std.mem.bytesAsSlice(f32, std.mem.sliceAsBytes(s)); }
        \\fn same(a: V2, b: V2) bool { return std.mem.eql(u8, std.mem.asBytes(&a), std.mem.asBytes(&b)); }
    ,
        \\2:67 8, 8 (16) std.mem.sliceAsBytes(s) -> writeAll
        \\3:66 8, 8 (16) @ptrCast(s) -> writeAll
        \\4:87 8, 8 (16) @ptrCast(s) -> writeAll
        \\5:88 8, 8 (16) std.mem.sliceAsBytes(s) -> writeStreamingAll
        \\6:64 8, 8 (16) std.mem.sliceAsBytes(s) -> readSliceAll
        \\7:61 8, 8 (16) std.mem.sliceAsBytes(s) -> hash
        \\8:52 8, 8 (16) std.mem.asBytes(&v) -> update
        \\9:67 12, 16 (16) std.mem.asBytes(&v) -> update
        \\10:62 8, 8 (16) std.mem.sliceAsBytes(s) -> bytesAsSlice
        \\11:53 8, 8 (16) std.mem.asBytes(&a) -> eql
        \\11:74 8, 8 (16) std.mem.asBytes(&b) -> eql
        \\
    );
}

test "not reported: what has no padding, or meets none (#572)" {
    try expectApart(
        \\const V2 = @Vector(2, f32);
        \\const V3 = @Vector(3, f32);
        \\fn four(s: []const @Vector(4, f32)) []const f32 { return @ptrCast(s); }
        \\fn eight(s: []const @Vector(8, f32)) []const f32 { return @ptrCast(s); }
        \\fn own(v: *const V2) *const [2]f32 { return @ptrCast(v); }
        \\fn ownMany(v: *const V2) [*]const f32 { return @ptrCast(v); }
        \\fn first(s: *const [3]V2) *const [2]f32 { return @ptrCast(s); }
        \\fn one(s: *const [1]V2) []const f32 { return @ptrCast(s); }
        \\fn element(s: []const V2, i: usize) [*]const f32 { return @ptrCast(&s[i]); }
        \\fn number(s: *const [3]V2) *const f32 { return @ptrCast(s); }
        \\fn slots(s: []const V3) []const [4]f32 { return @ptrCast(s); }
        \\fn twoSlots(s: []const V3) []const [2][4]f32 { return @ptrCast(s); }
        \\fn slotArray(s: *const [3]V3) *const [3][4]f32 { return @ptrCast(s); }
        \\fn counted(s: *const [2]@Vector(3, u8)) *const [8]u8 { return @ptrCast(s); }
        \\fn arrays(s: []const [2]f32) []const f32 { return @ptrCast(s); }
        \\fn vectors(s: []const V3) []const @Vector(4, f32) { return @ptrCast(s); }
        \\fn unknown(comptime T: type, s: []const @Vector(2, T)) []const T { return @ptrCast(s); }
        \\fn length(comptime n: usize, s: []const @Vector(n, f32)) []const f32 { return @ptrCast(s); }
        \\fn bools(s: []const @Vector(8, bool)) []const u8 { return @ptrCast(s); }
        \\fn other(s: []const V2) []const Point { return @ptrCast(s); }
        \\fn opaque1(s: []const V2) *const anyopaque { return @ptrCast(s.ptr); }
        \\fn zero(s: []V2) void { @memset(@as([]f32, @ptrCast(s)), 0); @memset((@as([]f32, @ptrCast(s))), 0); }
        \\fn huge(s: []const @Vector(18446744073709551615, u8)) []const u8 { return @ptrCast(s); }
        \\fn none(s: []const @Vector(0, f32)) []const f32 { return @ptrCast(s); }
    , "");
}

test "not reported: bytes that may go back to the same type, and a file that has thought of it (#572)" {
    try expectApart(
        \\const builtin = @import("builtin");
        \\const V2 = @Vector(2, f32);
        \\fn copy(to: []V2, from: []const V2) void { @memcpy(std.mem.sliceAsBytes(to), std.mem.sliceAsBytes(from)); }
        \\fn zero(s: []V2) void { @memset(std.mem.sliceAsBytes(s), 0); }
        \\fn back(s: []V2) []V2 { return @alignCast(std.mem.bytesAsSlice(V2, std.mem.sliceAsBytes(s))); }
        \\fn given(s: []const V2) []const u8 { return std.mem.sliceAsBytes(s); }
        \\fn castBytes(s: []const V2) []const u8 { return @ptrCast(s); }
        \\fn kept(s: []const V2) void { remember(std.mem.sliceAsBytes(s)); }
        \\fn arrays(w: *std.Io.Writer, s: []const [2]f32) !void { try w.writeAll(std.mem.sliceAsBytes(s)); }
        \\fn four(w: *std.Io.Writer, s: []const @Vector(4, f32)) !void { try w.writeAll(std.mem.sliceAsBytes(s)); }
        \\fn sized(s: []const V2) []const f32 { if (@sizeOf(V2) != 8) @panic("padded"); return @ptrCast(s); }
        \\fn backend(s: []const V2) ?[]const f32 { if (builtin.zig_backend != .stage2_llvm) return null; return @ptrCast(s); }
        \\comptime { const s: []const V2 = &.{}; const n: []const f32 = @ptrCast(s); _ = n; }
    , "");
}
