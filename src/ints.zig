//! What one file's syntax shows of an integer expression's type, for the
//! rules about arithmetic: the type a name or a place is declared with (a
//! parameter, a local's annotation, a capture of a slice whose type the
//! function writes, by value or by pointer (`h.*` of `|*h|`), a field of a
//! struct the file declares, through a pointer), what `@as(T, x)` and `std.mem.readInt(T, ...)` make, a local's
//! initializer when it writes no type, and whether that is signed. Never
//! across files, nor through a call's result otherwise.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;

const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;

/// What the syntax shows of a number's sign.
pub const Sign = enum {
    unknown,
    unsigned,
    /// A signed integer or a float.
    signed,

    /// What two operands of one arithmetic show together: one signed
    /// makes it signed, else one unsigned makes it unsigned.
    pub fn with(a: Sign, b: Sign) Sign {
        if (a == .signed or b == .signed) return .signed;
        if (a == .unsigned or b == .unsigned) return .unsigned;
        return .unknown;
    }
};

/// The type `node` is declared or made with, as written, when the syntax
/// shows it: a name's (`Types.bindingType`, else what a local is
/// initialized with), a field's of a struct the file declares, what a
/// pointer it is read through points at (`off.*` of `off: *usize`, `h.*`
/// of a `for` loop's `|*h|`: `Types.pointedElement`), `T` of
/// `@as(T, x)` and of `std.mem.readInt(T, ...)`.
pub fn declaredType(t: Types, node: Node.Index, depth: u8) ?Node.Index {
    const tree = t.tree;
    if (depth > 6) return null;
    const n = unparen(tree, node);
    switch (tree.nodeTag(n)) {
        .identifier => {
            if (t.bindingType(n, 0)) |declared| return declared;
            return declaredType(t, t.localInit(n) orelse return null, depth + 1);
        },
        .field_access => return t.typeOf(n, 0),
        .deref => {
            const pointer = unparen(tree, tree.nodeData(n).node);
            if (tree.nodeTag(pointer) == .identifier) {
                if (t.pointedElement(pointer, 0)) |element| return element;
            }
            return types.pointee(tree, declaredType(t, pointer, depth + 1) orelse return null);
        },
        .builtin_call_two, .builtin_call_two_comma => {
            if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(n)), "@as")) return null;
            var buffer: [2]Node.Index = undefined;
            const params = tree.builtinCallParams(&buffer, n).?;
            return if (params.len == 2) params[0] else null;
        },
        .call_one, .call_one_comma, .call, .call_comma => return readType(tree, n),
        else => return null,
    }
}

/// `T` of `std.mem.readInt(T, ...)` or `readVarInt(T, ...)`, called
/// through any namespace.
fn readType(tree: *const Ast, node: Node.Index) ?Node.Index {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node).?;
    const callee = call.ast.fn_expr;
    const name = switch (tree.nodeTag(callee)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(callee)),
        .field_access => tree.tokenSlice(tree.nodeData(callee).node_and_token[1]),
        else => return null,
    };
    if (!std.mem.eql(u8, name, "readInt") and !std.mem.eql(u8, name, "readVarInt")) return null;
    if (call.ast.params.len < 2) return null;
    return call.ast.params[0];
}

/// What the syntax shows of `node`'s sign: its declared type's
/// (`declaredType`), `.len`'s and `@intFromPtr`'s (`usize`), a float
/// builtin's (`makesFloat`), or its operands' together for arithmetic. A
/// literal shows nothing, as it takes the other operand's type.
pub fn signOf(t: Types, node: Node.Index, depth: u8) Sign {
    const tree = t.tree;
    if (depth > 6) return .unknown;
    const n = unparen(tree, node);
    switch (tree.nodeTag(n)) {
        .number_literal, .char_literal => return .unknown,
        // A slice's, but where the file declares a field of that name, whose
        // type says (#498).
        .field_access => if (std.mem.eql(u8, tree.tokenSlice(tree.nodeData(n).node_and_token[1]), "len")) {
            return signOfType(tree, declaredType(t, n, depth) orelse return .unsigned);
        },
        .builtin_call_two, .builtin_call_two_comma => {
            const name = tree.tokenSlice(tree.nodeMainToken(n));
            if (std.mem.eql(u8, name, "@intFromPtr")) return .unsigned;
            if (makesFloat(name)) return .signed;
        },
        .add, .sub, .mul, .div, .mod, .bit_and, .bit_or, .bit_xor, .add_wrap, .sub_wrap, .mul_wrap, .add_sat, .sub_sat, .mul_sat => {
            const lhs, const rhs = tree.nodeData(n).node_and_node;
            return signOf(t, lhs, depth + 1).with(signOf(t, rhs, depth + 1));
        },
        .shl, .shr, .shl_sat => return signOf(t, tree.nodeData(n).node_and_node[0], depth + 1),
        .identifier => if (t.bindingType(n, 0) == null) {
            return signOf(t, t.localInit(n) orelse return .unknown, depth + 1);
        },
        else => {},
    }
    return signOfType(tree, declaredType(t, n, depth) orelse return .unknown);
}

/// Whether the builtin `name` makes a float whatever it is given: the math
/// builtins, which Zig 0.17.1 refuses an integer (`@sqrt` of a `u32` is
/// "expected vector of floats or float type"), and the casts to a float.
/// Not `@abs`, whose result for an `i32` is a `u32` (#345).
fn makesFloat(name: []const u8) bool {
    const floats = [_][]const u8{ "@sqrt", "@sin", "@cos", "@tan", "@exp", "@exp2", "@log", "@log2", "@log10", "@floor", "@ceil", "@trunc", "@round", "@floatFromInt", "@floatCast" };
    for (floats) |float| if (std.mem.eql(u8, name, float)) return true;
    return false;
}

/// What the type `type_expr` is, by its name: `usize`, `u32` and C's
/// unsigned types are unsigned; `isize`, `i32`, the floats and C's signed
/// types signed.
pub fn signOfType(tree: *const Ast, type_expr: Node.Index) Sign {
    const n = unparen(tree, type_expr);
    if (tree.nodeTag(n) != .identifier) return .unknown;
    const name = tree.tokenSlice(tree.nodeMainToken(n));
    if (std.mem.eql(u8, name, "usize")) return .unsigned;
    if (std.mem.eql(u8, name, "isize") or std.mem.eql(u8, name, "comptime_float")) return .signed;
    if (name.len > 1 and (name[0] == 'u' or name[0] == 'i' or name[0] == 'f') and allDigits(name[1..])) {
        return if (name[0] == 'u') .unsigned else .signed;
    }
    if (std.mem.startsWith(u8, name, "c_u")) return .unsigned;
    const c_signed = [_][]const u8{ "c_char", "c_short", "c_int", "c_long", "c_longlong", "c_longdouble" };
    for (c_signed) |c| if (std.mem.eql(u8, name, c)) return .signed;
    return .unknown;
}

/// Whether `type_expr` names a signed integer type: `isize`, `i64`, or one
/// of C's. Not a float, which `signOfType` calls signed too.
pub fn isSignedInt(tree: *const Ast, type_expr: Node.Index) bool {
    const n = unparen(tree, type_expr);
    if (tree.nodeTag(n) != .identifier) return false;
    const name = tree.tokenSlice(tree.nodeMainToken(n));
    if (std.mem.eql(u8, name, "isize")) return true;
    if (name.len > 1 and name[0] == 'i' and allDigits(name[1..])) return true;
    const c_signed = [_][]const u8{ "c_short", "c_int", "c_long", "c_longlong" };
    for (c_signed) |c| if (std.mem.eql(u8, name, c)) return true;
    return false;
}

/// The bits of the unsigned integer type `type_expr` names (`u16`), when
/// it names one; not `usize`, whose width is the target's.
pub fn unsignedBits(tree: *const Ast, type_expr: Node.Index) ?u16 {
    return bitsAfter(tree, type_expr, 'u');
}

/// The bits of the signed integer type `type_expr` names (`i64`), when it
/// names one; not `isize` or C's, whose width is the target's.
pub fn signedBits(tree: *const Ast, type_expr: Node.Index) ?u16 {
    return bitsAfter(tree, type_expr, 'i');
}

/// The bits of the integer type `type_expr` names with the letter `sign`
/// (`i` or `u`) and digits: 64 of `i64`.
fn bitsAfter(tree: *const Ast, type_expr: Node.Index, sign: u8) ?u16 {
    const n = unparen(tree, type_expr);
    if (tree.nodeTag(n) != .identifier) return null;
    const name = tree.tokenSlice(tree.nodeMainToken(n));
    if (name.len < 2 or name[0] != sign or !allDigits(name[1..])) return null;
    return std.fmt.parseInt(u16, name[1..], 10) catch null;
}

/// Whether the integer type `type_expr` is shown to hold no more than
/// `other` does: the same name, or a signed one of no more bits. `false`
/// for a name whose width the syntax does not show.
pub fn noWider(tree: *const Ast, type_expr: Node.Index, other: Node.Index) bool {
    if (std.mem.eql(u8, tree.getNodeSource(unparen(tree, type_expr)), tree.getNodeSource(unparen(tree, other)))) return true;
    const bits = bitsAfter(tree, type_expr, 'i') orelse return false;
    return bits <= bitsAfter(tree, other, 'i') orelse return false;
}

/// The value of `node` where the file writes it out: a number or a
/// character, the `std.math.maxInt(T)` of an integer type with a width in
/// its name, a `const` given one of these, or arithmetic on two
/// (`operate`).
pub fn constant(t: Types, node: Node.Index, depth: u8) ?u64 {
    const tree = t.tree;
    if (depth > 4) return null;
    const n = unparen(tree, node);
    switch (tree.nodeTag(n)) {
        .number_literal => return syntax.number(tree, n),
        .char_literal => return switch (std.zig.parseCharLiteral(tree.tokenSlice(tree.nodeMainToken(n)))) {
            .success => |character| character,
            .failure => null,
        },
        .identifier => return constant(t, t.constInit(n) orelse return null, depth + 1),
        .add, .sub, .mul, .div, .shl, .shr => |tag| {
            const lhs, const rhs = tree.nodeData(n).node_and_node;
            return operate(tag, constant(t, lhs, depth + 1) orelse return null, constant(t, rhs, depth + 1) orelse return null);
        },
        .call_one, .call_one_comma => return maxInt(tree, n),
        else => return null,
    }
}

/// `x` and `y` under the arithmetic `tag`, null when the result is below
/// zero or past 64 bits, or `y` divides by zero or shifts by 64 or more.
pub fn operate(tag: Node.Tag, x: u64, y: u64) ?u64 {
    return switch (tag) {
        .add => std.math.add(u64, x, y) catch null,
        .sub => std.math.sub(u64, x, y) catch null,
        .mul => std.math.mul(u64, x, y) catch null,
        .mod => if (y == 0) null else x % y,
        .div => std.math.divTrunc(u64, x, y) catch null,
        .shl => std.math.shlExact(u64, x, std.math.cast(u6, y) orelse return null) catch null,
        .shr => x >> (std.math.cast(u6, y) orelse return null),
        else => unreachable,
    };
}

/// The value of `call` when it is a `maxInt` of an integer type whose name
/// holds its width, of 64 bits at most.
fn maxInt(tree: *const Ast, call: Node.Index) ?u64 {
    var buffer: [1]Node.Index = undefined;
    const full = tree.fullCall(&buffer, call).?;
    if (full.ast.params.len != 1 or !syntax.lastNameIs(tree, full.ast.fn_expr, "maxInt")) return null;
    const type_expr = full.ast.params[0];
    const bits = bitsAfter(tree, type_expr, 'u') orelse (bitsAfter(tree, type_expr, 'i') orelse return null) -| 1;
    return if (bits > 64) null else if (bits == 0) 0 else @as(u64, std.math.maxInt(u64)) >> @intCast(64 - bits);
}

/// The `.len` that `node` is, or that arithmetic on one starts from
/// (`s.len - 1`).
pub fn lenOf(tree: *const Ast, node: Node.Index) ?Node.Index {
    var n = unparen(tree, node);
    while (true) switch (tree.nodeTag(n)) {
        .add, .sub, .mul, .div => n = unparen(tree, tree.nodeData(n).node_and_node[0]),
        .field_access => return if (std.mem.eql(u8, tree.tokenSlice(tree.nodeData(n).node_and_token[1]), "len")) n else null,
        else => return null,
    };
}

/// Whether `len`, `a.len`, is known where the code is written (`fixedLen`)
/// and is no more than `max`, so that a number of that type set against it
/// is the author's choice and not an accident.
pub fn shortLen(t: Types, len: Node.Index, max: u64) bool {
    return switch (fixedLen(t, t.tree.nodeData(len).node_and_token[0], 0) orelse return false) {
        .known => |n| n <= max,
        .unread => true,
    };
}

/// How long `sliced`, what a `.len` is read of, is, where that is known
/// where the code is written: an array whose type the file writes
/// (`[16]u8`, `*const [N]u8`), a string, an array written out, a slice
/// between fixed bounds (`data[0..8]`), or a `const` given one. Null for
/// one that may be any length; `.unread` for a length that is fixed, and
/// that the syntax does not show.
fn fixedLen(t: Types, sliced: Node.Index, depth: u8) ?Length {
    const tree = t.tree;
    if (depth > 4) return null;
    const n = unparen(tree, sliced);
    if (t.typeOf(n, 0)) |of| {
        const array = unparen(tree, types.pointee(tree, of) orelse of);
        if (tree.fullArrayType(array)) |full| return .of(constant(t, full.ast.elem_count, 0));
    }
    switch (tree.nodeTag(n)) {
        .string_literal, .multiline_string_literal => return .unread,
        .address_of => return fixedLen(t, tree.nodeData(n).node, depth + 1),
        .slice, .slice_sentinel => return .of(syntax.width(tree, tree.fullSlice(n).?) orelse return null),
        .identifier => return fixedLen(t, t.constInit(n) orelse return null, depth + 1),
        else => {},
    }
    var buffer: [2]Node.Index = undefined;
    const written = tree.fullArrayInit(&buffer, n) orelse return null;
    if (written.ast.type_expr == .none) return null;
    return .of(written.ast.elements.len);
}

const Length = union(enum) {
    known: u64,
    unread,

    fn of(count: ?u64) Length {
        return if (count) |n| .{ .known = n } else .unread;
    }
};

fn allDigits(s: []const u8) bool {
    for (s) |c| if (!std.ascii.isDigit(c)) return false;
    return true;
}

pub fn unparen(tree: *const Ast, node: Node.Index) Node.Index {
    var n = node;
    while (tree.nodeTag(n) == .grouped_expression) n = tree.nodeData(n).node_and_token[0];
    return n;
}

test signOfType {
    const source = "const a: usize = 0; const b: u32 = 0; const c: i64 = 0; const d: f32 = 0; const e: c_uint = 0; const f: Foo = 0; const g: u = 0; const h: u8x = 0;";
    var tree = try Ast.parse(std.testing.allocator, source, .{});
    defer tree.deinit(std.testing.allocator);
    const want = [_]Sign{ .unsigned, .unsigned, .signed, .signed, .unsigned, .unknown, .unknown, .unknown };
    for (tree.rootDecls(), want) |decl, sign| {
        try std.testing.expectEqual(sign, signOfType(&tree, tree.fullVarDecl(decl).?.ast.type_node.unwrap().?));
    }
}

test signOf {
    const source =
        \\fn f(off: *usize, n: u32, d: isize, s: []const u8, p: Point) void {
        \\    const a = off.* + n;
        \\    const b = s.len - 1;
        \\    const c = std.mem.readInt(u16, s[0..2], .big);
        \\    const e = @as(u64, c) * 2;
        \\    const g = 1 + 2;
        \\    const h = d + 1;
        \\    const i = p.x;
        \\    const j = @sqrt(@as(f64, @floatFromInt(n)));
        \\    const k = @floor(j) * 2;
        \\    const l = @floatFromInt(n);
        \\    const m = @abs(d);
        \\    const o = p.len;
        \\    const q = p.at.len;
        \\    _ = .{ a, b, c, e, g, h, i, j, k, l, m, o, q };
        \\}
        \\const Point = struct { x: i32, len: i32, at: []const u8 };
    ;
    var tree = try Ast.parse(std.testing.allocator, source, .{});
    defer tree.deinit(std.testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t: Types = try .init(arena.allocator(), &tree);
    const want = [_]struct { []const u8, Sign }{
        .{ "a", .unsigned }, .{ "b", .unsigned }, .{ "c", .unsigned }, .{ "e", .unsigned },
        .{ "g", .unknown },  .{ "h", .signed },   .{ "i", .signed },   .{ "j", .signed },
        .{ "k", .signed },   .{ "l", .signed },   .{ "m", .unknown },  .{ "o", .signed },
        .{ "q", .unsigned },
    };
    // Each name's last use is in the tuple.
    for (want) |w| {
        var last: ?Node.Index = null;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            if (tree.nodeTag(node) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), w[0])) last = node;
        }
        errdefer std.debug.print("{s}\n", .{w[0]});
        try std.testing.expectEqual(w[1], signOf(t, last.?, 0));
    }
}

test "signOf what a pointer points at: a parameter's, a for loop's capture by pointer" {
    const source =
        \\fn f(s: []u8, fs: []f32, p: *usize, any: anytype) void {
        \\    for (s) |*a| _ = a.*;
        \\    for (fs, s) |*b, *c| _ = .{ b.*, c.* };
        \\    for (fs, s) |_, *d| _ = d.*;
        \\    _ = p.*;
        \\    for (any) |*e| _ = e.*;
        \\}
    ;
    var tree = try Ast.parse(std.testing.allocator, source, .{});
    defer tree.deinit(std.testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t: Types = try .init(arena.allocator(), &tree);
    const want = [_]struct { []const u8, Sign }{
        .{ "a", .unsigned }, .{ "b", .signed },   .{ "c", .unsigned },
        .{ "d", .unsigned }, .{ "p", .unsigned }, .{ "e", .unknown },
    };
    for (want) |w| {
        var found: ?Node.Index = null;
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            if (tree.nodeTag(node) != .deref) continue;
            const pointer = tree.nodeData(node).node;
            if (std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(pointer)), w[0])) found = node;
        }
        errdefer std.debug.print("{s}.*\n", .{w[0]});
        try std.testing.expectEqual(w[1], signOf(t, found.?, 0));
    }
}

test constant {
    const source =
        \\const a = 0x10;
        \\const b = 'z';
        \\const c = std.math.maxInt(u8);
        \\const d = maxInt(i16);
        \\const e = a * 2 - 1;
        \\const f = 1 << 4;
        \\const g = (std.math.maxInt(u64));
        \\const h = 1 - 2;
        \\const i = g + 1;
        \\const j = std.math.maxInt(u128);
        \\const k = std.math.maxInt(usize);
        \\const l = std.math.minInt(u8);
        \\var m = 4;
        \\const n = m;
        \\const o = o;
        \\const p = 1.5;
        \\const q = '\u{1F600}';
        \\const r = maxInt(i0);
    ;
    var tree = try Ast.parse(std.testing.allocator, source, .{});
    defer tree.deinit(std.testing.allocator);
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const t: Types = try .init(arena.allocator(), &tree);
    const want = [_]?u64{ 16, 'z', 255, 32767, 31, 16, std.math.maxInt(u64), null, null, null, null, null, 4, null, null, null, 0x1F600, 0 };
    for (tree.rootDecls(), want) |decl, value| {
        const init = tree.fullVarDecl(decl).?.ast.init_node.unwrap().?;
        errdefer std.debug.print("{s}\n", .{tree.getNodeSource(decl)});
        try std.testing.expectEqual(value, constant(t, init, 0));
    }
}
