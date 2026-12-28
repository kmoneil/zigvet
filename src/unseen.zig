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
//! and `std.meta.hasFn` and `hasMethod`, which ask it, where `T` is a type
//! the file declares: `@This()`, a name a container or a block around the
//! call declares as a struct, union, enum or opaque, or as another such
//! name (`const Self = @This();`), or the `@TypeOf` a value of one, or of
//! what a pointer to one points at; and that type declares `name`, a
//! constant, a variable or a function, without `pub`. The report is on the
//! `@hasDecl`.
//!
//! Where `T` is a parameter of a function around the call (`fn
//! Sized(comptime S: type) type`, or an `anytype` given a type), or the
//! `@TypeOf` an `anytype` one (`fn draw(shape: anytype)`, #545), what is
//! reported is a call of that function in the file whose argument for it is
//! such a type (`Sized(Shape)`), or a value of one (`draw(Shape{})`),
//! naming the `@hasDecl` it makes always false. A caller that gives on a
//! parameter of its own is followed to its calls. Each type is reported
//! once for each name asked of it, at the first call found.
//!
//! std asks too. `std.json` looks in a type for `jsonStringify`,
//! `jsonParse` and `jsonParseFromValue` with `std.meta.hasFn`, and goes on
//! as if there were none when it sees none: what one without `pub` was
//! there to mask is written in full (#550). Reported is the name of such a
//! function that is made for `std.json`: a type's own, with the parameters
//! and the result `std.json` calls for, which the file names nowhere else,
//! so that nothing can call it. Not one of an untagged union or an opaque,
//! which `std.json` refuses to compile without it.
//!
//! Not reported: a type that does not declare the name at all, which is
//! what `@hasDecl` is for; a type of another file; a `@hasDecl` that is an
//! argument of an `assert` or an `expect...`, with or without a `!`, which
//! may be checking that the declaration is kept private; and one whose `if`
//! has a `@compileError` in a branch: with it where the answer is false
//! (`if (!@hasDecl(T, "wd")) @compileError(...)`), the compiler reports it
//! itself, as it does for dvui's widget examples, written for 0.16, and
//! where it is true, the name is refused.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const Calls = @import("calls.zig").Calls;
const expect = @import("expect.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;

/// How many names, values and calls are followed to a type.
const deepest = 8;

/// How many types, and parameters of the callers, are looked at for what
/// the calls give one parameter.
const most_given = 128;

/// Appends a finding for every `@hasDecl` that names a declaration its
/// type does not make `pub`, and for a call of a generic function that
/// makes one so. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    var file: File = .{ .arena = arena, .t = t, .calls = .{ .arena = arena, .t = t, .tests = true } };
    var said: std.AutoHashMapUnmanaged(struct { Node.Index, Ast.TokenIndex }, void) = .empty;
    var hooks: Hooks = .{ .t = t };
    for (0..t.tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        if (try hooks.finding(arena, node)) |found| try findings.append(arena, found);
        const asked = Asked.of(t, node) orelse continue;
        if (isCheck(t, node, true)) continue;
        switch (typeNamed(t, asked.type, asked.reach, 0) orelse continue) {
            .container => |container| {
                const decl = asked.hidden(t, container) orelse continue;
                try findings.append(arena, try finding(arena, t, node, asked, decl, null));
            },
            .parameter => |parameter| {
                const given = try file.given(parameter);
                for (given.keys(), given.values()) |held, call| {
                    if (held != .container) continue;
                    const decl = asked.hidden(t, held.container) orelse continue;
                    if ((try said.getOrPut(arena, .{ call, decl })).found_existing) continue;
                    try findings.append(arena, try finding(arena, t, call, asked, decl, node));
                }
            },
        }
    }
}

/// A check for a declaration by its name.
const Asked = struct {
    /// What asks, as written: `@hasDecl`, `std.meta.hasFn`.
    by: []const u8,
    type: Node.Index,
    reach: Reach,
    /// The name asked for, unquoted.
    name: []const u8,

    /// `node` as `@hasDecl(T, "name")`, `std.meta.hasFn(T, "name")` or
    /// `std.meta.hasMethod(T, "name")`, the name a string literal with no
    /// escape in it.
    fn of(t: Types, node: Node.Index) ?Asked {
        const tree = t.tree;
        switch (tree.nodeTag(node)) {
            .builtin_call_two, .builtin_call_two_comma => {
                if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@hasDecl")) return null;
                var buffer: [2]Node.Index = undefined;
                return named(tree, "@hasDecl", tree.builtinCallParams(&buffer, node).?, .itself);
            },
            .call, .call_comma => {
                var buffer: [1]Node.Index = undefined;
                const call = tree.fullCall(&buffer, node).?;
                const name = syntax.lastName(tree, call.ast.fn_expr) orelse return null;
                const reach: Reach = if (std.mem.eql(u8, name, "hasFn")) .itself else if (std.mem.eql(u8, name, "hasMethod")) .either else return null;
                if (!t.namesStd(call.ast.fn_expr, &.{ "std", "meta", name }, 0)) return null;
                return named(tree, tree.getNodeSource(call.ast.fn_expr), call.ast.params, reach);
            },
            else => return null,
        }
    }

    fn named(tree: *const Ast, by: []const u8, params: []const Node.Index, reach: Reach) ?Asked {
        if (params.len != 2 or tree.nodeTag(params[1]) != .string_literal) return null;
        const literal = tree.tokenSlice(tree.nodeMainToken(params[1]));
        const name = literal[1 .. literal.len - 1];
        if (name.len == 0 or std.mem.findScalar(u8, name, '\\') != null) return null;
        return .{ .by = by, .type = params[0], .reach = reach, .name = name };
    }

    /// The name token of what `container` declares by the name asked for,
    /// a constant, a variable or a function, when it is without `pub`.
    fn hidden(asked: Asked, t: Types, container: Node.Index) ?Ast.TokenIndex {
        const tree = t.tree;
        if (t.member(container, .variable, asked.name)) |member| {
            const decl = tree.fullVarDecl(member).?;
            // `hasFn` may say no of a `pub` one too.
            return if (decl.visib_token == null and asked.by[0] == '@') decl.ast.mut_token + 1 else null;
        }
        const node = if (t.member(container, .function, asked.name)) |member| tree.nodeData(member).node_and_node[0] else t.member(container, .prototype, asked.name) orelse return null;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, node).?;
        return if (proto.visib_token == null) proto.name_token else null;
    }
};

/// What `std.json` asks a type for by its name, and calls when it is seen.
const Hook = enum { jsonStringify, jsonParse, jsonParseFromValue };

/// The functions of a file that are there for `std.json` to call, and that
/// it does not see.
const Hooks = struct {
    t: Types,
    /// Whether the file names each other than to declare it, once asked.
    named: std.EnumArray(Hook, ?bool) = .initFill(null),

    /// The finding for `node`, when it is one: with no `pub`, and named
    /// nowhere else in the file, which could call it or hand it on.
    fn finding(h: *Hooks, arena: Allocator, node: Node.Index) Allocator.Error!?Finding {
        const tree = h.t.tree;
        if (tree.nodeTag(node) != .fn_decl) return null;
        var buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&buffer, tree.nodeData(node).node_and_node[0]).?;
        if (proto.visib_token != null) return null;
        const name_token = proto.name_token orelse return null;
        const hook = std.meta.stringToEnum(Hook, tree.tokenSlice(name_token)) orelse return null;
        if (!h.isMeant(hook, node, proto)) return null;
        if (h.isNamed(hook)) return null;
        return .{
            .offset = tree.tokenStart(name_token),
            .hint = try hintFor(arena, "@hasDecl"),
            .detail = .{ .unseen = .{
                .call = @tagName(hook),
                .name = @tagName(hook),
                .line = try h.t.lineOf(name_token),
                .through = null,
                .hook = if (hook == .jsonStringify) .written else .read,
            } },
        };
    }

    /// Whether `fn_decl` is what `std.json` calls `hook`, for the type it
    /// is declared in: `fn (T, jws: anytype) !void`, or `fn (Allocator,
    /// source, options) !T`. A helper that shares its name is not.
    fn isMeant(h: *const Hooks, hook: Hook, fn_decl: Node.Index, proto: Ast.full.FnProto) bool {
        const t = h.t;
        const container = t.enclosingContainer(fn_decl) orelse return false;
        if (isRefused(t.tree, container)) return false;
        const takes: usize = if (hook == .jsonStringify) 2 else 3;
        var given: [3]?Node.Index = @splat(null);
        var count: usize = 0;
        var params = proto.iterate(t.tree);
        while (params.next()) |param| : (count += 1) {
            if (count == takes) return false;
            given[count] = param.type_expr;
        }
        if (count != takes) return false;
        const result = types.returned(t.tree, fn_decl) orelse return false;
        if (hook != .jsonStringify) return isType(t, result, .itself, container);
        if (!syntax.isName(t.tree, result, "void")) return false;
        return isType(t, given[0] orelse return false, .either, container) and isStringify(t.tree, given[1]);
    }

    /// Whether the file names `hook` other than to declare a function so.
    fn isNamed(h: *Hooks, hook: Hook) bool {
        if (h.named.get(hook)) |known| return known;
        const tree = h.t.tree;
        const found = for (h.t.mentionsBetween(0, @intCast(tree.tokens.len - 1), @tagName(hook))) |word| {
            if (word.token == 0 or tree.tokenTag(word.token - 1) != .keyword_fn) break true;
        } else false;
        h.named.set(hook, found);
        return found;
    }
};

/// Whether `type_expr` names `container`, or a pointer to it where `reach`
/// is `.either`.
fn isType(t: Types, type_expr: Node.Index, reach: Reach, container: Node.Index) bool {
    const held = typeNamed(t, type_expr, reach, 0) orelse return false;
    return held == .container and held.container == container;
}

/// Whether a parameter of type `type_expr` takes the `Stringify` that
/// `std.json` hands a `jsonStringify`: it is `anytype`, or a pointer to one.
fn isStringify(tree: *const Ast, type_expr: ?Node.Index) bool {
    const pointed = types.pointee(tree, type_expr orelse return true) orelse return false;
    return syntax.lastNameIs(tree, pointed, "Stringify");
}

/// Whether `std.json` does not compile for `container` without a hook of
/// its own: an opaque, or a union with no tag.
fn isRefused(tree: *const Ast, container: Node.Index) bool {
    if (tree.nodeTag(container) == .root) return false;
    var buffer: [2]Node.Index = undefined;
    const full = tree.fullContainerDecl(&buffer, container).?;
    return switch (tree.tokenTag(full.ast.main_token)) {
        .keyword_opaque => true,
        .keyword_union => full.ast.enum_token == null and full.ast.arg == .none,
        else => false,
    };
}

/// The hint for a declaration that `by`, as written, does not see.
fn hintFor(arena: Allocator, by: []const u8) Allocator.Error![]const u8 {
    return arena.print("declare it `pub`: `{s}` sees only `pub` declarations, in its own file too", .{by});
}

/// Whether `node`, through `!` and parentheses, is there to check what it
/// answers: given to an `assert` or an `expect...`, which may be meant to
/// find the declaration private, or what an `if` with a `@compileError` in
/// a branch tests. `asks` for a `@hasDecl`, and not a call that leads to
/// one.
fn isCheck(t: Types, node: Node.Index, asks: bool) bool {
    const tree = t.tree;
    var child = node;
    const parent = while (t.parents[@backingInt(child)].unwrap()) |parent| : (child = parent) switch (tree.nodeTag(parent)) {
        .grouped_expression, .bool_not => {},
        else => break parent,
    } else return false;
    if (tree.fullIf(parent)) |full| {
        if (full.ast.cond_expr != child) return false;
        return isCompileError(tree, full.ast.then_expr) or isCompileError(tree, full.ast.else_expr.unwrap() orelse return false);
    }
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, parent) orelse return false;
    return call.ast.fn_expr != child and isExpectation(tree, call, asks);
}

/// Whether `call` checks one of its arguments: an `assert` or an
/// `expect`, or another `expect...` of a `@hasDecl`. A call that leads to
/// one is given to an `expectEqual` for whatever it returns, so there only
/// a `true` or a `false` beside it tells.
fn isExpectation(tree: *const Ast, call: Ast.full.Call, asks: bool) bool {
    const name = syntax.lastName(tree, call.ast.fn_expr) orelse return false;
    if (std.mem.eql(u8, name, "assert") or std.mem.eql(u8, name, "expect")) return true;
    if (!std.mem.startsWith(u8, name, "expect")) return false;
    for (call.ast.params) |param| if (syntax.isName(tree, param, "true") or syntax.isName(tree, param, "false")) return true;
    return asks;
}

/// Whether `node` is a `@compileError`, alone or as the first statement
/// of a block.
fn isCompileError(tree: *const Ast, node: Node.Index) bool {
    var buffer: [2]Node.Index = undefined;
    const first = if (tree.blockStatements(&buffer, node)) |statements| (if (statements.len > 0) statements[0] else return false) else node;
    return switch (tree.nodeTag(first)) {
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(first)), "@compileError"),
        else => false,
    };
}

/// Which type is asked about, of a type or a value given: that one itself,
/// the one it is a pointer to, or either, as `std.meta.hasMethod` does.
const Reach = enum { itself, behind, either };

/// What a type is found to be.
const Held = union(enum) {
    /// A struct, a union, an enum or an opaque of the file.
    container: Node.Index,
    parameter: Parameter,
};

/// What a function is given, whichever call it is.
const Parameter = struct {
    function: Node.Index,
    index: usize,
    /// Whether it is a type, or a value whose type is asked about.
    holds: enum { type, value },
    reach: Reach,
};

/// What the type `type_expr` is, followed through the names the file has
/// for it. Null for a type of another file, and for one no name leads to.
fn typeNamed(t: Types, type_expr: Node.Index, reach: Reach, depth: u8) ?Held {
    const tree = t.tree;
    if (depth > deepest) return null;
    if (standsFor(t, type_expr, depth)) |other| return typeNamed(t, other, reach, depth + 1);
    if (tree.fullPtrType(type_expr) != null) {
        if (reach == .itself) return null;
        return typeNamed(t, types.pointee(tree, type_expr) orelse return null, .itself, depth + 1);
    }
    if (argumentOf(tree, type_expr, "@TypeOf")) |value| return typeOfValue(t, value, reach, depth + 1);
    if (tree.nodeTag(type_expr) == .identifier) {
        const given = parameterOf(t, type_expr) orelse return null;
        return .{ .parameter = .{ .function = given.function, .index = given.index, .holds = .type, .reach = reach } };
    }
    if (reach == .behind) return null;
    var buffer: [2]Node.Index = undefined;
    if (tree.fullContainerDecl(&buffer, type_expr) != null) return .{ .container = type_expr };
    return .{ .container = t.containerOf(type_expr, 0) orelse return null };
}

/// What the file writes for the type `type_expr`: what a `const`, one in
/// reach or another type's (`Shape.Inner`), is given, or what parentheses
/// hold.
fn standsFor(t: Types, type_expr: Node.Index, depth: u8) ?Node.Index {
    const tree = t.tree;
    switch (tree.nodeTag(type_expr)) {
        .grouped_expression => return tree.nodeData(type_expr).node_and_token[0],
        .identifier => return t.constInit(type_expr),
        .field_access => {
            const outer, const name = tree.nodeData(type_expr).node_and_token;
            const container = containerNamed(t, outer, depth + 1) orelse return null;
            const decl = t.member(container, .variable, tree.tokenSlice(name)) orelse return null;
            return tree.fullVarDecl(decl).?.ast.init_node.unwrap();
        },
        else => return null,
    }
}

/// The first argument of `node`, a call of the builtin `name`, which takes
/// one, or a type and a value.
fn argumentOf(tree: *const Ast, node: Node.Index, name: []const u8) ?Node.Index {
    switch (tree.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma => {},
        else => return null,
    }
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), name)) return null;
    return tree.nodeData(node).opt_node_and_opt_node[0].unwrap();
}

/// The type `type_expr` names, when it is one of the file's own.
fn containerNamed(t: Types, type_expr: Node.Index, depth: u8) ?Node.Index {
    const held = typeNamed(t, type_expr, .itself, depth) orelse return null;
    return if (held == .container) held.container else null;
}

/// What the type of `value` is, as the file writes it: the one a literal,
/// a declaration, a field or a function's return type names. Null for a
/// value that nothing in the file types.
fn typeOfValue(t: Types, value: Node.Index, reach: Reach, depth: u8) ?Held {
    const tree = t.tree;
    if (depth > deepest) return null;
    switch (tree.nodeTag(value)) {
        .grouped_expression => return typeOfValue(t, tree.nodeData(value).node_and_token[0], reach, depth + 1),
        .address_of => return if (reach == .itself) null else typeOfValue(t, tree.nodeData(value).node, .itself, depth + 1),
        .deref => return if (reach == .behind) null else typeOfValue(t, tree.nodeData(value).node, .behind, depth + 1),
        .identifier => return typeOfName(t, value, reach, depth),
        .field_access => {
            if (t.typeOf(value, 0)) |of| return typeNamed(t, of, reach, depth + 1);
            return typeOfMember(t, value, reach, depth);
        },
        .@"try" => return typeReturned(t, tree.nodeData(value).node, true, reach, depth),
        .@"catch" => return typeReturned(t, tree.nodeData(value).node_and_node[0], true, reach, depth),
        .call_one, .call_one_comma, .call, .call_comma => return typeReturned(t, value, false, reach, depth),
        .builtin_call_two, .builtin_call_two_comma => return typeNamed(t, argumentOf(tree, value, "@as") orelse return null, reach, depth + 1),
        else => {
            var buffer: [2]Node.Index = undefined;
            const made = tree.fullStructInit(&buffer, value) orelse return null;
            return typeNamed(t, made.ast.type_expr.unwrap() orelse return null, reach, depth + 1);
        },
    }
}

/// `typeOfValue` for a name: a parameter's, a capture's, or what a `const`
/// or a `var` is declared with or first given.
fn typeOfName(t: Types, name: Node.Index, reach: Reach, depth: u8) ?Held {
    const tree = t.tree;
    if (t.bindingType(name, 0)) |of| return typeNamed(t, of, reach, depth + 1);
    if (parameterOf(t, name)) |given| {
        if (given.type_expr) |of| return typeNamed(t, of, reach, depth + 1);
        return .{ .parameter = .{ .function = given.function, .index = given.index, .holds = .value, .reach = reach } };
    }
    const written = tree.tokenSlice(tree.nodeMainToken(name));
    const decl = t.localDecl(name, written) orelse tree.fullVarDecl(t.declaredVariable(name, written) orelse return null).?;
    return typeOfValue(t, decl.ast.init_node.unwrap() orelse return null, reach, depth + 1);
}

/// `typeOfValue` for what a type has: a constant (`Shape.unit`), or a value
/// of an enum (`Kind.round`).
fn typeOfMember(t: Types, value: Node.Index, reach: Reach, depth: u8) ?Held {
    const tree = t.tree;
    const outer, const name = tree.nodeData(value).node_and_token;
    const container = containerNamed(t, outer, depth + 1) orelse return null;
    if (t.member(container, .variable, tree.tokenSlice(name))) |member| {
        const decl = tree.fullVarDecl(member).?;
        if (decl.ast.type_node.unwrap()) |of| return typeNamed(t, of, reach, depth + 1);
        return typeOfValue(t, decl.ast.init_node.unwrap() orelse return null, reach, depth + 1);
    }
    var buffer: [2]Node.Index = undefined;
    const is_enum = tree.tokenTag(tree.fullContainerDecl(&buffer, container).?.ast.main_token) == .keyword_enum;
    if (!is_enum or reach == .behind or t.member(container, .function, tree.tokenSlice(name)) != null) return null;
    return .{ .container = container };
}

/// `typeOfValue` for a call, whose error is `handled` or not: the type
/// that a function of the file is declared to return, or the pointer that
/// `create(T)` gives. Not one that is the function's own parameter, which
/// says what this call gives it and no other.
fn typeReturned(t: Types, value: Node.Index, handled: bool, reach: Reach, depth: u8) ?Held {
    const tree = t.tree;
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, value) orelse return null;
    if (t.callee(call.ast.fn_expr)) |callee| {
        if (types.canFail(tree, callee[0]) != handled) return null;
        const held = typeNamed(t, types.returned(tree, callee[0]) orelse return null, reach, depth + 1) orelse return null;
        return if (held == .container) held else null;
    }
    if (!handled or reach == .itself or call.ast.params.len != 1 or !syntax.lastNameIs(tree, call.ast.fn_expr, "create")) return null;
    return typeNamed(t, call.ast.params[0], .itself, depth + 1);
}

/// The function around `use`, a name, that has it as a parameter, the
/// parameter's place among its own, and its type: null for `anytype`.
fn parameterOf(t: Types, use: Node.Index) ?struct { function: Node.Index, index: usize, type_expr: ?Node.Index } {
    const tree = t.tree;
    const name = tree.tokenSlice(tree.nodeMainToken(use));
    var up = t.parents[@backingInt(use)].unwrap();
    while (up) |parent| : (up = t.parents[@backingInt(parent)].unwrap()) {
        if (tree.nodeTag(parent) != .fn_decl) continue;
        const param = types.parameter(tree, parent, name) orelse continue;
        return .{ .function = parent, .index = param.index, .type_expr = param.type_expr };
    }
    return null;
}

/// What a file's calls give the parameters of its functions.
const File = struct {
    arena: Allocator,
    t: Types,
    calls: Calls,
    /// What the calls of a parameter's function give it, as far as each
    /// says.
    handed: std.AutoHashMapUnmanaged(Parameter, Given) = .empty,
    /// What `given` found last, kept for its room.
    found: Given = .empty,

    /// Each thing a parameter is given, by the first call that gives it.
    const Given = std.array_hash_map.Auto(Held, Node.Index);

    /// The types of the file that `parameter` is given, by its function's
    /// calls or, where a caller gives on a parameter of its own, by that
    /// one's: with the call that names the type. Good until asked again.
    fn given(f: *File, parameter: Parameter) Allocator.Error!*const Given {
        const found = &f.found;
        found.clearRetainingCapacity();
        // Its own call says nothing, and is never read.
        try found.put(f.arena, .{ .parameter = parameter }, parameter.function);
        var next: usize = 0;
        while (next < found.count()) : (next += 1) {
            const from = switch (found.keys()[next]) {
                .container => continue,
                .parameter => |from| from,
            };
            const handed = try f.handedTo(from);
            for (handed.keys(), handed.values()) |held, call| {
                if (found.count() == most_given) return found;
                const entry = try found.getOrPut(f.arena, held);
                if (!entry.found_existing) entry.value_ptr.* = call;
            }
        }
        return found;
    }

    fn handedTo(f: *File, parameter: Parameter) Allocator.Error!Given {
        const entry = try f.handed.getOrPut(f.arena, parameter);
        if (entry.found_existing) return entry.value_ptr.*;
        var handed: Given = .empty;
        for (try f.calls.of(parameter.function)) |call| {
            const argument = call.argument(f.t.tree, parameter.index) orelse continue;
            const held = switch (parameter.holds) {
                .type => typeNamed(f.t, argument, parameter.reach, 0),
                .value => typeOfValue(f.t, argument, parameter.reach, 0),
            } orelse continue;
            if (isCheck(f.t, call.node, false)) continue;
            const first = try handed.getOrPut(f.arena, held);
            if (!first.found_existing) first.value_ptr.* = call.node;
        }
        entry.value_ptr.* = handed;
        return handed;
    }
};

/// The finding for `at`, a `@hasDecl` or, when `through` is the
/// `@hasDecl`, a call that leads to it.
fn finding(arena: Allocator, t: Types, at: Node.Index, asked: Asked, decl: Ast.TokenIndex, through: ?Node.Index) Allocator.Error!Finding {
    const tree = t.tree;
    return .{
        .offset = tree.tokenStart(tree.firstToken(at)),
        .hint = try hintFor(arena, asked.by),
        .detail = .{ .unseen = .{
            .call = tree.getNodeSource(at),
            .by = asked.by,
            .name = asked.name,
            .line = try t.lineOf(decl),
            .through = if (through) |has| .{ .check = tree.getNodeSource(has), .line = try t.line(has) } else null,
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
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    std.mem.sort(Finding, findings.items, {}, Finding.before);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |f| {
        const loc = report.location(source, f.offset);
        const u = f.detail.unseen;
        try out.writer.print("{d}:{d} {s} {s} (line {d})", .{ loc.line + 1, loc.column + 1, u.call, u.name, u.line });
        if (u.through) |through| try out.writer.print(" via line {d}", .{through.line});
        if (u.hook) |hook| try out.writer.print(" as {t}", .{hook});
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

test "not reported: a pub declaration, none at all, a field, a type from elsewhere, or a check that it is private" {
    try expectUnseen(
        \\const other = @import("other.zig");
        \\const Shape = struct {
        \\    x: u32,
        \\    pub fn size() u32 { return 1; }
        \\    fn hiddenOne() void {}
        \\    pub const scale = 2;
        \\};
        \\fn a() bool { return @hasDecl(Shape, "size") and @hasDecl(Shape, "scale"); }
        \\fn b() bool { return @hasDecl(Shape, "neoSize"); }
        \\fn c() bool { return @hasDecl(Shape, "x"); }
        \\fn d() bool { return @hasDecl(other.Shape, "neoSize"); }
        \\fn e(shape: anytype) bool { return @hasDecl(@TypeOf(shape), "size"); }
        \\fn f() bool { return @hasDecl(Shape, name); }
        \\const name = "hiddenOne";
        \\test "private" { try std.testing.expect(!@hasDecl(Shape, "hiddenOne")); std.debug.assert(!(@hasDecl(Shape, "hiddenOne"))); }
        \\fn g() void { _ = e(Shape{ .x = 1 }); _ = other(Shape); }
        \\fn required(comptime T: type) void { if (!@hasDecl(T, "hiddenOne")) @compileError("T needs hiddenOne"); }
        \\fn requiredElse() void { if (@hasDecl(Shape, "hiddenOne")) {} else { @compileError("Shape needs hiddenOne"); } }
        \\fn refused(comptime T: type) void { if (@hasDecl(T, "hiddenOne")) @compileError("hiddenOne is ours"); }
        \\fn r() void { required(Shape); refused(Shape); }
        \\fn other(comptime T: type) u32 { return @sizeOf(T); }
        \\const c = struct { pub extern fn open() void; };
        \\fn opened() bool { return @hasDecl(c, "open"); }
    , "");
}

test "a declaration with no body, and one of a type in a block or in another type" {
    try expectUnseen(
        \\const c = struct { extern fn open() void; const Inner = struct { var count: u8 = 0; }; };
        \\fn a() bool { return @hasDecl(c, "open"); }
        \\fn b() bool { return @hasDecl(c.Inner, "count"); }
        \\fn d() bool { const Local = struct { fn size() void {} }; const Same = Local; return @hasDecl(Same, "size"); }
        \\fn e() bool { return @hasDecl(@TypeOf(shape), "size") or @hasDecl(@TypeOf(&shape), "size"); }
        \\const Shape = struct { fn size() void {} };
        \\const shape = Shape{};
        \\
    ,
        \\2:22 @hasDecl(c, "open") open (line 1)
        \\3:22 @hasDecl(c.Inner, "count") count (line 1)
        \\4:86 @hasDecl(Same, "size") size (line 4)
        \\5:22 @hasDecl(@TypeOf(shape), "size") size (line 6)
        \\
    );
}

/// The findings of `source`, which has to parse.
fn findingsOf(arena: Allocator, source: [:0]const u8) ![]const Finding {
    const tree = try arena.create(Ast);
    tree.* = try Ast.parse(arena, source, .{});
    try std.testing.expectEqual(0, tree.errors.len);
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena, try .init(arena, tree), &findings);
    return findings.items;
}

/// Checks that each of `bodies` gives a function that asks for `halves` a
/// value of a type that hides it, and is reported once, or that none is.
fn expectGiven(is_said: bool, comptime bodies: []const []const u8) !void {
    const start =
        \\const Kern = struct { n: i32 = 0, fn halves(k: Kern) i32 { return k.n; } fn init() Kern { return .{}; } fn open() !Kern { return .{}; } fn at() *Kern { return &one; } const unit: Kern = .{}; const two = Kern{}; };
        \\const Open = struct { pub fn halves(_: Open) i32 { return 1; } fn init() Open { return .{}; } };
        \\const Plain = struct { n: i32 = 0 };
        \\const Kind = enum { round, flat, fn halves() void {} fn first() Kind { return .round; } };
        \\const Pair = struct { left: Kern, right: *Kern };
        \\fn sum(src: anytype) i32 { return if (@hasDecl(@TypeOf(src), "halves")) src.halves() else 0; }
        \\fn behind(src: anytype) bool { return @hasDecl(@TypeOf(src.*), "halves"); }
        \\fn has(src: anytype) bool { return std.meta.hasFn(@TypeOf(src), "halves"); }
        \\fn either(src: anytype) bool { return std.meta.hasMethod(@TypeOf(src), "halves"); }
        \\fn splits(comptime Src: type) bool { return @hasDecl(Src, "halves"); }
        \\fn made(comptime T: type) T { return .{}; }
        \\
    ;
    inline for (bodies) |body| {
        var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
        defer arena.deinit();
        const findings = try findingsOf(arena.allocator(), start ++ body);
        if (findings.len != @intFromBool(is_said)) {
            std.debug.print("{d} findings: {s}\n", .{ findings.len, body });
            return error.TestUnexpectedResult;
        }
    }
}

test "a value given for an `anytype` has the type that the call, or what it names, writes (#545)" {
    try expectGiven(true, &.{
        "fn f() void { _ = sum(Kern{}); }",
        "fn f() void { const k = Kern{ .n = 1 }; _ = sum(k); }",
        "fn f() void { var k: Kern = .{}; k.n = 2; _ = sum((k)); }",
        "fn f(p: Pair) void { const k = p.left; const l = k; _ = sum(l); }",
        "fn f(k: Kern) void { _ = sum(k); }",
        "fn f() void { _ = sum(Kern.init()); }",
        "fn f() !void { const k = try Kern.open(); _ = sum(k); }",
        "fn f() void { _ = sum(Kern.open() catch return); }",
        "fn f() void { _ = sum(@as(Kern, .{})); }",
        "fn f() void { _ = sum(Kern.unit); }",
        "fn f() void { _ = sum(Kern.two); }",
        "const k = Kern{}; fn f() void { _ = sum(k); }",
        "fn f(ks: []const Kern) void { for (ks) |k| _ = sum(k); }",
        "fn f(m: ?Kern) void { if (m) |k| _ = sum(k); }",
        "fn f(p: Pair) void { _ = sum(p.right.*); }",
        "fn f() void { _ = sum(Kern.at().*); }",
        "fn f() void { _ = sum(Kind.round); }",
        "fn f() void { _ = sum(struct { fn halves() void {} }{}); }",
        "test sum { try expectEqual(1, sum(Kern{})); }",
        "fn f(comptime T: type, k: T) void { _ = sum(k); } fn g() void { f(Kern, .{}); }",
        "fn List(comptime T: type) type { return struct { item: T, fn f(l: @This()) void { _ = sum(l.item); } }; } const Kerns = List(Kern);",
        "fn List(comptime T: type, comptime none: T) type { return struct { fn f() void { _ = sum(none); } }; } const Kerns = List(Kern, .{});",
    });
}

test "a value given is of no type of the file that hides what is asked for" {
    try expectGiven(false, &.{
        "fn f() void { _ = sum(Open{}); _ = sum(Plain{}); _ = sum(3); _ = sum(.{}); _ = sum(other.kern); }",
        "fn f() void { _ = sum(Open.init()); }",
        // A pointer to one has no declarations: it does not compile, or is
        // told apart before.
        "fn f() void { const k = Kern{}; _ = sum(&k); }",
        "fn f(k: *const Kern) void { _ = sum(k); }",
        "fn f(p: Pair) void { _ = sum(p.right); }",
        "fn f() void { _ = sum(Kern.at()); }",
        // Nor has an error union.
        "fn f() void { _ = sum(Kern.open()); }",
        // What a function's own parameter is comes from this call, not from
        // any.
        "fn f() void { _ = made(Kern); _ = sum(made(Open)); }",
        // A function, not a value.
        "fn f() void { _ = sum(Kind.first); }",
    });
}

test "a pointer's value is asked about by `.*`, and by `std.meta.hasMethod`" {
    try expectGiven(true, &.{
        "fn f() void { const k = Kern{}; _ = behind(&k); }",
        "fn f(k: *const Kern) void { const same = k; _ = behind(same); }",
        "fn f(p: Pair) void { _ = behind(p.right); }",
        "fn f() void { _ = behind(Kern.at()); }",
        "fn f(gpa: Allocator) !void { const k = try gpa.create(Kern); _ = behind(k); }",
        "fn f() void { _ = has(Kern{}); }",
        "fn f() void { _ = either(Kern{}); }",
        "fn f(k: *Kern) void { _ = either(k); _ = either(k.*); }",
    });
    try expectGiven(false, &.{
        "fn f() void { _ = behind(Kern{}); _ = behind(Kind.round); }",
        "fn f(k: *Open) void { _ = behind(k); _ = either(k); _ = has(k.*); }",
        "fn f(k: *Kern) void { _ = has(k); }",
        "fn f(k: *[2]Kern) void { _ = behind(k); }",
        // Not a function, `pub` or not.
        "const Two = struct { const halves = 2; }; fn f() void { _ = has(Two{}); _ = either(Two{}); }",
        // Not std's.
        "fn hasFn(comptime T: type, name: []const u8) bool { return T == u8; } fn f() bool { return hasFn(Kern, \"halves\"); }",
    });
}

test "a caller that gives on what it is given is followed to its own calls (#545)" {
    try expectGiven(true, &.{
        "fn through(src: anytype) bool { return comptime splits(@TypeOf(src)); } fn f() void { _ = through(Kern{}); }",
        "fn through(src: anytype) bool { const Src = @TypeOf(src); return splits(Src); } fn f() void { _ = through(Kern{}); }",
        "fn a(src: anytype) i32 { const same = src; return sum(same); } fn b(src: anytype) i32 { return a(src); } fn f() void { _ = b(Kern{}); }",
        "fn a(comptime T: type) bool { return splits(T); } fn f() void { const K = Kern; _ = a(K); }",
        "fn a(p: anytype) bool { return behind(p); } fn f(k: *Kern) void { _ = a(k); }",
        "const P = struct { n: u8, fn add(p: P, i: u8, src: anytype) void { p.put(i, src); } fn put(p: P, i: u8, src: anytype) void { use(p.n + i, sum(src)); } }; fn f(p: P) void { p.add(1, Kern{}); }",
        // One calls the other, and back.
        "fn a(src: anytype, n: u8) i32 { return if (n == 0) sum(src) else b(src, n - 1); } fn b(src: anytype, n: u8) i32 { return a(src, n); } fn f() void { _ = b(Kern{}, 3); }",
    });
    try expectGiven(false, &.{
        "fn a(src: anytype) i32 { return sum(src); } fn f() void { _ = a(Open{}); }",
        "fn a(src: anytype, other: anytype) i32 { return sum(src) + other.n; } fn f() void { _ = a(Open{}, Kern{}); }",
        "fn a(src: anytype) i32 { return sum(src); }",
    });
}

test "a type is reported once for each name asked of it, by the first call that gives it" {
    try expectUnseen(
        \\const Shape = struct { fn area() u32 { return 1; } fn name() void {} };
        \\fn draw(shape: anytype) void {
        \\    if (@hasDecl(@TypeOf(shape), "area")) use(1);
        \\    if (@hasDecl(@TypeOf(shape), "area") and @hasDecl(@TypeOf(shape), "name")) use(2);
        \\}
        \\const Round = struct { fn area() u32 { return 3; } };
        \\fn first() void { draw(Shape{}); draw(Shape{}); }
        \\fn second() void { draw(Shape{}); draw(Round{}); }
        \\
    ,
        \\7:19 draw(Shape{}) area (line 1) via line 3
        \\7:19 draw(Shape{}) name (line 1) via line 4
        \\8:35 draw(Round{}) area (line 6) via line 3
        \\
    );
}

test "a call is no report where it is there to say what the check answers" {
    try expectGiven(false, &.{
        "test splits { try std.testing.expect(!splits(Kern)); std.debug.assert(!(splits(Kern))); }",
        "test splits { try std.testing.expectEqual(false, splits(Kern)); }",
        "fn f() void { if (!splits(Kern)) @compileError(\"no halves\"); }",
    });
    try expectGiven(true, &.{
        "test splits { try std.testing.expect(splits(Kern) == want); }",
        "fn f() void { if (!splits(Kern)) return; }",
    });
}

test "what a parameter is given is looked for among its first hundred or so types and callers" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    const a = arena.allocator();
    for ([_]usize{ most_given - 2, most_given - 1 }) |others| {
        var source: std.Io.Writer.Allocating = .init(a);
        const w = &source.writer;
        try w.writeAll("fn f(src: anytype) bool { return @hasDecl(@TypeOf(src), \"x\"); }\n");
        for (0..others) |i| try w.print("const S{d} = struct {{ pub fn x() void {{}} }};\ntest {{ f(S{d}{{}}); }}\n", .{ i, i });
        try w.writeAll("const Last = struct { fn x() void {} };\ntest { f(Last{}); }\n");
        const findings = try findingsOf(a, try a.dupeSentinel(u8, source.written(), 0));
        try std.testing.expectEqual(@intFromBool(others == most_given - 2), findings.len);
    }
}

test "a hook of std.json that is not pub, which it never sees (#550)" {
    try expectUnseen(
        \\const Secret = struct { text: []const u8, fn jsonStringify(_: Secret, jws: anytype) !void { try jws.write("***"); } };
        \\const Byte = struct { n: u8, const Self = @This(); fn jsonStringify(self: *const Self, jws: *std.json.Stringify) std.json.Stringify.Error!void { try jws.print("{x}", .{self.n}); } };
        \\const Kind = enum { a, b, fn jsonStringify(k: @This(), jws: anytype) @TypeOf(jws.*).Error!void { try jws.write(@backingInt(k)); } };
        \\const Either = union(enum) { a: u8, b: u8, inline fn jsonStringify(e: *Either, jws: anytype) !void { switch (e.*) { inline else => |v| try jws.write(v) } } };
        \\const Date = struct { days: i32, fn jsonParse(gpa: Allocator, source: anytype, options: std.json.ParseOptions) !Date { return read(try std.json.innerParse([]const u8, gpa, source, options)); } };
        \\const Time = struct { s: i64, fn jsonParseFromValue(_: Allocator, source: std.json.Value, _: std.json.ParseOptions) std.json.ParseFromValueError!@This() { return .{ .s = source.integer }; } };
        \\fn List(T: type) type { return struct { items: []T, const Self = @This(); fn jsonStringify(self: Self, jws: anytype) !void { try jws.write(self.items); } }; }
        \\test "in a block" { const T = struct { n: u8, fn jsonStringify(_: @This(), jws: anytype) !void { try jws.write(0); } }; _ = T; }
        \\const Tagged = union(Tag) { a: u8, b: u8, fn jsonStringify(u: Tagged, jws: anytype) !void { try jws.write(u.a); } };
    ,
        \\1:46 jsonStringify jsonStringify (line 1) as written
        \\2:55 jsonStringify jsonStringify (line 2) as written
        \\3:30 jsonStringify jsonStringify (line 3) as written
        \\4:54 jsonStringify jsonStringify (line 4) as written
        \\5:37 jsonParse jsonParse (line 5) as read
        \\6:34 jsonParseFromValue jsonParseFromValue (line 6) as read
        \\7:78 jsonStringify jsonStringify (line 7) as written
        \\8:50 jsonStringify jsonStringify (line 8) as written
        \\9:46 jsonStringify jsonStringify (line 9) as written
        \\
    );
}

test "a file that is a struct has a hook of its own (#550)" {
    try expectUnseen(
        \\text: []const u8,
        \\const Self = @This();
        \\fn jsonStringify(_: Self, jws: anytype) !void { try jws.write("***"); }
    ,
        \\3:4 jsonStringify jsonStringify (line 3) as written
        \\
    );
}

test "not reported: a pub hook, a helper that shares its name, and one of a type std.json refuses (#550)" {
    try expectUnseen(
        \\const Seen = struct { n: u8, pub fn jsonStringify(_: Seen, jws: anytype) !void { try jws.write(0); } };
        \\fn jsonStringify(gpa: Allocator, s: []const u8) ![]const u8 { return std.json.Stringify.valueAlloc(gpa, s, .{}); }
        \\fn jsonParse(gpa: Allocator, text: []const u8, options: Options) !Config { return read(gpa, text, options); }
        \\const Text = struct { s: []const u8, fn jsonStringify(t: Text, gpa: Allocator) !void { gpa.free(t.s); } };
        \\const Page = struct { s: []const u8, fn jsonStringify(p: *Page, w: *std.Io.Writer) !void { try w.writeAll(p.s); } };
        \\const Deep = struct { s: []const u8, fn jsonStringify(d: Deep, jws: anytype, depth: usize) !void { try jws.write(d.s[depth..]); } };
        \\const Alone = struct { s: []const u8, fn jsonStringify(a: Alone) !void { try out.write(a.s); } };
        \\const Count = struct { s: []const u8, fn jsonStringify(c: Count, w: anytype) !usize { return w.write(c.s); } };
        \\const json = struct { fn jsonStringify(value: anytype, jws: anytype) !void { try jws.write(value); } };
        \\const Other = struct { s: []const u8, fn jsonStringify(value: Seen, jws: anytype) !void { try jws.write(value); } };
        \\const Pair = struct { a: u8, fn jsonParse(gpa: Allocator, source: anytype) !Pair { return read(gpa, source); } };
        \\const Four = struct { a: u8, fn jsonParse(gpa: Allocator, source: anytype, options: Options, depth: usize) !Four { return read(gpa, source, options, depth); } };
        \\const Bare = union { a: u8, b: u8, fn jsonStringify(u: Bare, jws: anytype) !void { try jws.write(u.a); } };
        \\const Handle = opaque { fn jsonStringify(h: *Handle, jws: anytype) !void { try jws.write(@intFromPtr(h)); } };
    , "");
}

test "not reported: a hook the file names elsewhere, which may hand it on or call it (#550)" {
    try expectUnseen(
        \\fn Lenient(T: type) type { return struct { value: T, const Self = @This(); fn jsonParse(gpa: Allocator, source: anytype, options: Options) !Self { return read(T, gpa, source, options); } }; }
        \\const Config = struct { on: bool, pub const jsonParse = Lenient(Config).jsonParse; };
        \\const Inner = struct { n: u8, fn jsonStringify(i: Inner, jws: anytype) !void { try jws.write(i.n); } };
        \\const Outer = struct { inner: Inner, pub fn jsonStringify(o: Outer, jws: anytype) !void { try o.inner.jsonStringify(jws); } };
    , "");
    // The name is the file's first word.
    try expectUnseen(
        \\jsonStringify: u8,
        \\const Secret = struct { text: []const u8, fn jsonStringify(_: Secret, jws: anytype) !void { try jws.write("***"); } };
    , "");
}

test "each hook is asked about by itself: one named elsewhere leaves the others (#550)" {
    try expectUnseen(
        \\const Inner = struct {
        \\    n: u8,
        \\    fn jsonStringify(i: Inner, jws: anytype) !void { try jws.write(i.n); }
        \\    fn jsonParse(gpa: Allocator, source: anytype, options: Options) !Inner { return read(gpa, source, options); }
        \\};
        \\fn write(i: Inner, jws: *std.json.Stringify) !void { try i.jsonStringify(jws); }
    ,
        \\4:8 jsonParse jsonParse (line 4) as read
        \\
    );
}
