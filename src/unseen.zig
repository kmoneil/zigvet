//! Rule forty-three, unseen: `@hasDecl` naming a declaration of the type
//! that is not `pub`, which it never sees.
//!
//!     const Shape = struct {
//!         fn neoSize() u32 { return 2; }
//!         pub fn size() u32 { return 1; }
//!     };
//!
//!     fn pick() u32 {
//!         return if (@hasDecl(Shape, "neoSize")) Shape.neoSize() else Shape.size();
//!     }
//!
//! In Zig 0.17, `@hasDecl` sees only `pub` declarations: in the same file,
//! and inside the type itself (`@hasDecl(@This(), "neoSize")`), as much as
//! from anywhere else. So where the type declares the name without `pub`,
//! the test is always false, the branch it guards never runs, and nothing
//! says so: the code compiles, and the other branch does the work (#394).
//! It is most often met in generic code that asks a type argument for an
//! optional declaration, where one type of many leaves out the `pub`. Zig
//! 0.16 saw a type's declarations from its own file, `pub` or not, so code
//! written for it changes meaning on 0.17 without a word: libxev's
//! "Stream decls" tests, `if (!@hasDecl(Impl, "S")) return;` with `const
//! S` in each watcher, return at once on 0.17.
//!
//! What is reported is `@hasDecl(T, "name")`, the name a string literal,
//! where `T` is a type the file declares: `@This()`, or a name a container
//! around the call declares as a struct, union, enum or opaque, or as
//! another such name (`const Self = @This();`); and that type declares
//! `name`, a constant, a variable or a function, without `pub`. The report
//! is on the `@hasDecl`.
//!
//! Where `T` is a parameter of a function around the call (`fn
//! Sized(comptime S: type) type`, or an `anytype` given a type), what is
//! reported is a call of that
//! function in the file (`Sized(Shape)`) whose argument for it is such a
//! type, naming the `@hasDecl` it makes always false.
//!
//! Not reported: a type that does not declare the name at all, which is
//! what `@hasDecl` is for; a type of another file, or one passed through
//! `anytype` value (`@hasDecl(@TypeOf(shape), "neoSize")`); a `@hasDecl`
//! that is an argument of an `assert` or an `expect...`, with or without
//! a `!`, which may be checking that the declaration is kept private; and
//! one whose `if` answers false with a `@compileError` (`if (!@hasDecl(T,
//! "wd")) @compileError(...)`), which the compiler reports itself, as it
//! does for dvui's widget examples, written for 0.16.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const ints = @import("ints.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const types = @import("types.zig");
const Types = types.Types;

/// Appends a finding for every `@hasDecl` that names a declaration its
/// type does not make `pub`, and for every call of a generic function
/// that makes one so. Everything is allocated with `arena`.
pub fn check(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    var t: ?Types = null;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        const asked = hasDecl(tree, node) orelse continue;
        if (t == null) t = try .init(arena, tree);
        if (checked(t.?, node)) continue;
        if (t.?.containerOf(asked.type, 0)) |container| {
            const decl = hidden(tree, container, asked.name) orelse continue;
            try findings.append(arena, finding(tree, node, asked, decl, null));
            continue;
        }
        try generic(arena, t.?, node, asked, findings);
    }
}

/// A `@hasDecl`'s type, and the name it asks for, unquoted.
const Asked = struct { type: Node.Index, name: []const u8 };

/// `node` as `@hasDecl(T, "name")`, the name a string literal with no
/// escape in it.
fn hasDecl(tree: *const Ast, node: Node.Index) ?Asked {
    switch (tree.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma => {},
        else => return null,
    }
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@hasDecl")) return null;
    var buffer: [2]Node.Index = undefined;
    const params = tree.builtinCallParams(&buffer, node).?;
    if (params.len != 2 or tree.nodeTag(params[1]) != .string_literal) return null;
    const literal = tree.tokenSlice(tree.nodeMainToken(params[1]));
    const name = literal[1 .. literal.len - 1];
    if (name.len == 0 or std.mem.findScalar(u8, name, '\\') != null) return null;
    return .{ .type = params[0], .name = name };
}

/// Whether `node`, through `!` and parentheses, is an argument of a call
/// named `assert` or `expect...`, a check that may be meant to find the
/// declaration private; or the condition of an `if` whose branch for
/// false is a `@compileError`, which the compiler reports itself.
fn checked(t: Types, node: Node.Index) bool {
    const tree = t.tree;
    var child = node;
    var negated = false;
    var up = t.parents[@backingInt(node)].unwrap();
    while (up) |parent| : ({
        child = parent;
        up = t.parents[@backingInt(parent)].unwrap();
    }) switch (tree.nodeTag(parent)) {
        .grouped_expression => continue,
        .bool_not => negated = !negated,
        .if_simple, .@"if" => {
            const full = tree.fullIf(parent).?;
            if (full.ast.cond_expr != child) return false;
            const branch = if (negated) full.ast.then_expr else full.ast.else_expr.unwrap() orelse return false;
            return compileError(tree, branch);
        },
        .call_one, .call_one_comma, .call, .call_comma => {
            var buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&buffer, parent).?;
            if (call.ast.fn_expr == child) return false;
            const name = calleeName(tree, call.ast.fn_expr) orelse return false;
            return std.mem.eql(u8, name, "assert") or std.mem.startsWith(u8, name, "expect");
        },
        else => return false,
    };
    return false;
}

/// Whether `node` is a `@compileError`, alone or as the first statement
/// of a block.
fn compileError(tree: *const Ast, node: Node.Index) bool {
    var buffer: [2]Node.Index = undefined;
    const first = if (tree.blockStatements(&buffer, node)) |statements| (if (statements.len > 0) statements[0] else return false) else node;
    return switch (tree.nodeTag(first)) {
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(first)), "@compileError"),
        else => false,
    };
}

/// The name a call's `fn_expr` ends in: `assert` of `std.debug.assert`.
fn calleeName(tree: *const Ast, fn_expr: Node.Index) ?[]const u8 {
    return switch (tree.nodeTag(fn_expr)) {
        .identifier => tree.tokenSlice(tree.nodeMainToken(fn_expr)),
        .field_access => tree.tokenSlice(tree.nodeData(fn_expr).node_and_token[1]),
        else => null,
    };
}

/// The name token of `container`'s member `name`, a constant, a variable
/// or a function, when it is declared without `pub`.
fn hidden(tree: *const Ast, container: Node.Index, name: []const u8) ?Ast.TokenIndex {
    var buffer: [2]Node.Index = undefined;
    for (tree.fullContainerDecl(&buffer, container).?.ast.members) |member| {
        const name_token, const visib = declared(tree, member) orelse continue;
        if (!std.mem.eql(u8, tree.tokenSlice(name_token), name)) continue;
        return if (visib == null) name_token else null;
    }
    return null;
}

/// The name token of `member`, a declaration, and its `pub` if it has one.
fn declared(tree: *const Ast, member: Node.Index) ?struct { Ast.TokenIndex, ?Ast.TokenIndex } {
    if (tree.fullVarDecl(member)) |decl| return .{ decl.ast.mut_token + 1, decl.visib_token };
    const proto_node = switch (tree.nodeTag(member)) {
        .fn_decl => tree.nodeData(member).node_and_node[0],
        else => member,
    };
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, proto_node) orelse return null;
    return .{ proto.name_token orelse return null, proto.visib_token };
}

/// Appends a finding for each call, in the file, of the function around
/// `node` whose `comptime` parameter `asked.type` names, that gives it a
/// type the file declares with `asked.name` not `pub`.
fn generic(arena: Allocator, t: Types, node: Node.Index, asked: Asked, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    const fn_decl, const param = typeParam(t, asked.type) orelse return;
    for (0..tree.nodes.len) |i| {
        const call_node: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, call_node) orelse continue;
        const callee, const offset = t.callee(call.ast.fn_expr) orelse continue;
        if (callee != fn_decl or param < offset or param - offset >= call.ast.params.len) continue;
        const container = t.containerOf(call.ast.params[param - offset], 0) orelse continue;
        const decl = hidden(tree, container, asked.name) orelse continue;
        try findings.append(arena, finding(tree, call_node, asked, decl, node));
    }
}

/// The function around `type_expr`, a bare name, that declares it as a
/// parameter, and the parameter's place among its own. `@hasDecl` takes
/// only a type, so the parameter holds one: `comptime S: type`, or an
/// `anytype` given one.
fn typeParam(t: Types, type_expr: Node.Index) ?struct { Node.Index, usize } {
    const tree = t.tree;
    if (tree.nodeTag(type_expr) != .identifier) return null;
    const name = tree.tokenSlice(tree.nodeMainToken(type_expr));
    var up = t.parents[@backingInt(type_expr)].unwrap();
    while (up) |parent| : (up = t.parents[@backingInt(parent)].unwrap()) {
        if (tree.nodeTag(parent) != .fn_decl) continue;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, tree.nodeData(parent).node_and_node[0]).?;
        var params = proto.iterate(tree);
        var index: usize = 0;
        while (params.next()) |param| : (index += 1) {
            const name_token = param.name_token orelse continue;
            if (std.mem.eql(u8, tree.tokenSlice(name_token), name)) return .{ parent, index };
        }
    }
    return null;
}

/// The finding for `at`, a `@hasDecl` or, when `through` is the
/// `@hasDecl`, a call of the generic function it is in.
fn finding(tree: *const Ast, at: Node.Index, asked: Asked, decl: Ast.TokenIndex, through: ?Node.Index) Finding {
    const source = tree.source;
    return .{
        .offset = tree.tokenStart(tree.firstToken(at)),
        .hint = "declare it `pub`: `@hasDecl` sees only `pub` declarations, in its own file too",
        .detail = .{ .unseen = .{
            .call = tree.getNodeSource(at),
            .name = asked.name,
            .line = report.location(source, tree.tokenStart(decl)).line + 1,
            .through = if (through) |has| .{
                .check = tree.getNodeSource(has),
                .line = report.location(source, tree.tokenStart(tree.firstToken(has))).line + 1,
            } else null,
        } },
    };
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col call name (line n)`, with `via line m` for a generic's call.
fn expectUnseen(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), &tree, &findings);
    std.mem.sort(Finding, findings.items, {}, struct {
        fn before(_: void, a: Finding, b: Finding) bool {
            return a.offset < b.offset;
        }
    }.before);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |f| {
        const loc = report.location(source, f.offset);
        const u = f.detail.unseen;
        try out.writer.print("{d}:{d} {s} {s} (line {d})", .{ loc.line + 1, loc.column + 1, u.call, u.name, u.line });
        if (u.through) |through| try out.writer.print(" via line {d}", .{through.line});
        try out.writer.writeAll("\n");
    }
    try expect.findings(@src(), expected, out.written());
}

test "@hasDecl of a declaration that is not pub: the type itself, a type of the file, a generic's argument (#394)" {
    try expectUnseen(
        \\const Shape = struct {
        \\    fn neoSize() u32 { return 2; }
        \\    pub fn size() u32 { return 1; }
        \\    fn own() bool { return @hasDecl(@This(), "neoSize"); }
        \\    const Self = @This();
        \\    const scale = 2;
        \\    fn self() bool { return @hasDecl(Self, "scale"); }
        \\};
        \\fn pick() u32 { return if (@hasDecl(Shape, "neoSize")) Shape.neoSize() else Shape.size(); }
        \\fn Sized(comptime S: type) type {
        \\    return struct { const value = if (@hasDecl(S, "neoSize")) S.neoSize() else S.size(); };
        \\}
        \\fn sizeOf(S: anytype) u32 { return if (!@hasDecl(S, "neoSize")) S.size() else S.neoSize(); }
        \\const Round = struct { pub fn neoSize() u32 { return 3; } };
        \\var counter: u32 = 0;
        \\fn file() bool { return @hasDecl(@This(), "counter"); }
        \\test "uses" { _ = Sized(Shape).value; _ = Sized(Round).value; _ = sizeOf(Shape); }
        \\fn used() void { use(@hasDecl(Shape, "neoSize")); }
        \\fn returned() void { if (!@hasDecl(Shape, "neoSize")) return; }
    ,
        \\4:28 @hasDecl(@This(), "neoSize") neoSize (line 2)
        \\7:29 @hasDecl(Self, "scale") scale (line 6)
        \\9:28 @hasDecl(Shape, "neoSize") neoSize (line 2)
        \\16:25 @hasDecl(@This(), "counter") counter (line 15)
        \\17:19 Sized(Shape) neoSize (line 2) via line 11
        \\17:67 sizeOf(Shape) neoSize (line 2) via line 13
        \\18:22 @hasDecl(Shape, "neoSize") neoSize (line 2)
        \\19:27 @hasDecl(Shape, "neoSize") neoSize (line 2)
        \\
    );
}

test "not reported: a pub declaration, none at all, a field, a type from elsewhere, anytype, or a check that it is private" {
    try expectUnseen(
        \\const other = @import("other.zig");
        \\const Shape = struct {
        \\    x: u32,
        \\    pub fn size() u32 { return 1; }
        \\    fn hiddenOne() void {}
        \\};
        \\fn a() bool { return @hasDecl(Shape, "size"); }
        \\fn b() bool { return @hasDecl(Shape, "neoSize"); }
        \\fn c() bool { return @hasDecl(Shape, "x"); }
        \\fn d() bool { return @hasDecl(other.Shape, "neoSize"); }
        \\fn e(shape: anytype) bool { return @hasDecl(@TypeOf(shape), "hiddenOne"); }
        \\fn f() bool { return @hasDecl(Shape, name); }
        \\const name = "hiddenOne";
        \\test "private" { try std.testing.expect(!@hasDecl(Shape, "hiddenOne")); std.debug.assert(!(@hasDecl(Shape, "hiddenOne"))); }
        \\fn g() void { _ = e(Shape{ .x = 1 }); _ = other(Shape); }
        \\fn required(comptime T: type) void { if (!@hasDecl(T, "hiddenOne")) @compileError("T needs hiddenOne"); }
        \\fn requiredElse() void { if (@hasDecl(Shape, "hiddenOne")) {} else { @compileError("Shape needs hiddenOne"); } }
        \\fn r() void { required(Shape); }
        \\fn other(comptime T: type) u32 { return @sizeOf(T); }
    , "");
}
