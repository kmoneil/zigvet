//! Rule thirty-four, nameless: `@tagName`, or a `{t}` that prints with it,
//! on a value of an enum left open with `_`.
//!
//!     const Code = enum(u8) { ok = 0, cancel = 8, _ };
//!
//!     pub fn name(code: Code) []const u8 {
//!         return @tagName(code);
//!     }
//!
//! A non-exhaustive enum exists to hold a value it has no name for: a code
//! from a peer, a field from a file. `@tagName` on such a value panics with
//! `invalid enum value` in Debug and ReleaseSafe; measured on Zig 0.17.1,
//! ReleaseFast and ReleaseSmall stop with SIGTRAP there, and print another
//! tag's name for it through `{t}` (`cancel` for 200). The `{t}` format
//! specifier is `@tagName`, and nothing at the call says so. The code
//! passes every test that uses only named values, and fails the first time
//! the outside world sends a number the enum does not list, which is the
//! case the `_` was written for (#259). `{any}` and `{}` print such a value
//! as `@fromBackingInt(200)`, and `std.enums.tagName` returns null for it.
//!
//! What is reported: `@tagName(x)`, and a `{t}` in a format string whose
//! argument is `x` (`print("code {t}", .{code})`: a string literal followed
//! by a tuple, the shape of every std format call), where the file writes
//! the type of `x` (a parameter's, a local's annotation, a field of a
//! struct the file declares, or `@as(T, ...)`) as an enum it declares with
//! a `_` field. The report is on `@tagName`, or on the argument.
//!
//! Not reported: a use inside a prong of a `switch` on the same value that
//! holds only named values: one listing tags
//! (`.ok, .cancel =>`), or the `else` of a switch that has a `_` prong; one
//! after a statement that leaves with any other value, or under a test
//! that lets only named ones by (#472): `switch (code) { _ => return
//! error.Unknown, else => {} }`, `if (std.enums.tagName(Code, code) ==
//! null) return "unknown";`, `if (code == .ok)`; an
//! enum the file does not declare, or declares exhaustive; a value whose
//! type the file does not write; and what is named at compile time, where
//! an unnamed value fails the build: a `comptime` parameter (std's UEFI
//! `convertPointer(comptime disposition: DebugDisposition, ...)` names it
//! in its signature), a use under `comptime`, and `comptimePrint`.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const fit = @import("fit.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const paths = @import("paths.zig");
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const wrap = @import("wrap.zig");

/// Appends a finding for every `@tagName` or `{t}` on a value of an enum
/// the file declares open. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: types.Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    // An open enum needs its tag type written: look before reading a node.
    if (std.mem.find(u8, tree.source, "enum(") == null) return;
    if (std.mem.find(u8, tree.source, "@tagName") == null and std.mem.find(u8, tree.source, "t}") == null) return;
    var open: std.AutoHashMapUnmanaged(Node.Index, void) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        if (isOpenEnum(tree, node)) try open.put(arena, node, {});
    }
    if (open.count() == 0) return;
    var rule: Rule = .{ .arena = arena, .tree = tree, .findings = findings, .types = t, .open = open };
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        switch (tree.nodeTag(node)) {
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => try rule.tagName(node),
            .call_one, .call_one_comma, .call, .call_comma => try rule.formatted(node),
            else => {},
        }
    }
}

/// Whether `node` declares an enum with a `_` field.
fn isOpenEnum(tree: *const Ast, node: Node.Index) bool {
    var buffer: [2]Node.Index = undefined;
    const decl = tree.fullContainerDecl(&buffer, node) orelse return false;
    if (tree.tokenTag(decl.ast.main_token) != .keyword_enum) return false;
    for (decl.ast.members) |member| {
        const field = tree.fullContainerField(member) orelse continue;
        if (std.mem.eql(u8, tree.tokenSlice(field.ast.main_token), "_")) return true;
    }
    return false;
}

const Rule = struct {
    arena: Allocator,
    tree: *const Ast,
    findings: *std.ArrayList(Finding),
    types: types.Types,
    /// The enums the file declares with a `_` field.
    open: std.AutoHashMapUnmanaged(Node.Index, void),

    /// Checks `node`, a builtin call, when it is `@tagName(x)`.
    fn tagName(r: *Rule, node: Node.Index) Allocator.Error!void {
        const tree = r.tree;
        if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@tagName")) return;
        var buffer: [2]Node.Index = undefined;
        const params = tree.builtinCallParams(&buffer, node).?;
        if (params.len != 1) return;
        try r.add(node, params[0], .tag_name);
    }

    /// Checks `node`, a call, for a `{t}` whose argument is a value of an
    /// open enum: a string literal followed by a tuple among its arguments.
    fn formatted(r: *Rule, node: Node.Index) Allocator.Error!void {
        const tree = r.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        if (calleeNamed(tree, call.ast.fn_expr, "comptimePrint")) return;
        const params = call.ast.params;
        if (params.len < 2) return;
        for (params[0 .. params.len - 1], params[1..]) |format_node, tuple| {
            if (tree.nodeTag(format_node) != .string_literal) continue;
            const text = tree.tokenSlice(tree.nodeMainToken(format_node));
            if (std.mem.find(u8, text, "t}") == null and std.mem.find(u8, text, "t:") == null) continue;
            const format = std.zig.string_literal.parseAlloc(r.arena, text) catch continue;
            var it: fit.Placeholders = .{ .format = format };
            while (it.next()) |placeholder| {
                if (!std.mem.eql(u8, placeholder.specifier, "t")) continue;
                const arg = argumentOf(tree, tuple, placeholder) orelse continue;
                try r.add(arg, arg, .placeholder);
            }
        }
    }

    /// Reports `value`, read at `at`, when its type is an open enum and
    /// nothing around `at` has ruled its unnamed values out.
    fn add(r: *Rule, at: Node.Index, value: Node.Index, by: By) Allocator.Error!void {
        const tree = r.tree;
        const type_expr = r.typeOf(value) orelse return;
        const container = r.types.containerOf(type_expr, 0) orelse return;
        if (!r.open.contains(container)) return;
        if (r.ruledOut(value, at) or r.namedAbove(value, at) or r.atComptime(value, at)) return;
        const value_text = tree.getNodeSource(value);
        const type_text = tree.getNodeSource(type_expr);
        try r.findings.append(r.arena, .{
            .offset = tree.tokenStart(tree.firstToken(at)),
            .hint = try r.arena.print("name it with `std.enums.tagName({s}, {s}) orelse ...`, null for a value with no name, or print it with `{{any}}`, which writes one as `@fromBackingInt(n)`; or switch on `_` first", .{ type_text, value_text }),
            .detail = .{ .nameless = .{
                .value = value_text,
                .type = type_text,
                .placeholder = by == .placeholder,
            } },
        });
    }

    /// The type the file writes for `value`: a binding's or a field's, as
    /// `types.typeOf` reads it, or `T` of `@as(T, ...)`.
    fn typeOf(r: *Rule, value: Node.Index) ?Node.Index {
        const tree = r.tree;
        var v = value;
        while (tree.nodeTag(v) == .grouped_expression) v = tree.nodeData(v).node_and_token[0];
        switch (tree.nodeTag(v)) {
            .builtin_call_two, .builtin_call_two_comma => {
                if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(v)), "@as")) return null;
                var buffer: [2]Node.Index = undefined;
                const params = tree.builtinCallParams(&buffer, v).?;
                return if (params.len == 2) params[0] else null;
            },
            else => return r.types.typeOf(v, 0),
        }
    }

    /// Whether `value`, read at `at`, is named at compile time, where a
    /// value with no name fails the build: `at` is under `comptime`, or
    /// `value` is a `comptime` parameter of the function around it
    /// (`comptime disposition: DebugDisposition`).
    fn atComptime(r: *Rule, value: Node.Index, at: Node.Index) bool {
        const tree = r.tree;
        const name = if (tree.nodeTag(value) == .identifier) tree.tokenSlice(tree.nodeMainToken(value)) else null;
        var up = r.types.parents[@backingInt(at)].unwrap();
        while (up) |parent| : (up = r.types.parents[@backingInt(parent)].unwrap()) {
            switch (tree.nodeTag(parent)) {
                .@"comptime" => return true,
                .fn_decl => {
                    var buffer: [1]Node.Index = undefined;
                    const proto = tree.fullFnProto(&buffer, tree.nodeData(parent).node_and_node[0]).?;
                    var params = proto.iterate(tree);
                    while (params.next()) |param| {
                        const name_token = param.name_token orelse continue;
                        if (!std.mem.eql(u8, tree.tokenSlice(name_token), name orelse return false)) continue;
                        const keyword = param.comptime_noalias orelse return false;
                        return tree.tokenTag(keyword) == .keyword_comptime;
                    }
                    return false;
                },
                .test_decl => return false,
                else => {},
            }
        }
        return false;
    }

    /// Whether a test around `at`, or a statement before it, has left with
    /// a value that has no name, and `value` is the same since (#472).
    fn namedAbove(r: *Rule, value: Node.Index, at: Node.Index) bool {
        const tree = r.tree;
        var child = at;
        while (r.types.parents[@backingInt(child)].unwrap()) |parent| : (child = parent) {
            switch (tree.nodeTag(parent)) {
                .fn_decl, .test_decl => return false,
                else => {},
            }
            const named = r.namedBy(parent, child, value) orelse continue;
            // The same value as was tested, with nothing assigned to it since.
            if (!wrap.changedBetween(tree, r.types.parents, parent, named, at, value, null)) return true;
        }
        return false;
    }

    /// What in `parent` lets only a `value` with a name reach `child`: the
    /// condition of the `if` it is a branch of, or a statement before it in
    /// the block.
    fn namedBy(r: *Rule, parent: Node.Index, child: Node.Index, value: Node.Index) ?Node.Index {
        const tree = r.tree;
        if (tree.fullIf(parent)) |full| {
            const cond = full.ast.cond_expr;
            return if (child != cond and saysNamed(tree, cond, value, child == full.ast.then_expr)) cond else null;
        }
        var buffer: [2]Node.Index = undefined;
        for (tree.blockStatements(&buffer, parent) orelse return null) |statement| {
            if (statement == child) return null;
            if (r.leavesUnnamed(statement, value)) return statement;
        }
        return null;
    }

    /// Whether `statement` leaves when `value` has no name: a `switch` on
    /// it whose `_` prong does, an `if` on one, or the `orelse` of
    /// `std.enums.tagName`.
    fn leavesUnnamed(r: *Rule, statement: Node.Index, value: Node.Index) bool {
        const tree = r.tree;
        if (tree.fullIf(statement)) |full| {
            return saysNamed(tree, full.ast.cond_expr, value, false) and paths.ends(r.types, full.ast.then_expr);
        }
        if (tree.fullSwitch(statement)) |full| {
            if (!syntax.sameTokens(tree, full.ast.condition, value)) return false;
            for (full.ast.cases) |case_node| {
                const case = tree.fullSwitchCase(case_node).?;
                for (case.ast.values) |v| if (syntax.isName(tree, v, "_")) return paths.ends(r.types, case.ast.target_expr);
            }
            return false;
        }
        const made = if (tree.fullVarDecl(statement)) |decl|
            decl.ast.init_node.unwrap() orelse return false
        else if (tree.nodeTag(statement) == .assign)
            tree.nodeData(statement).node_and_node[1]
        else
            return false;
        if (tree.nodeTag(made) != .@"orelse") return false;
        const asked, const otherwise = tree.nodeData(made).node_and_node;
        return asksName(tree, asked, value) and paths.ends(r.types, otherwise);
    }

    /// Whether `at`, which reads `value`, is in a prong of a `switch` on
    /// `value`, written the same way, that holds only named values
    /// (`prongNamed`). A prong's capture is not typed (`types.bindingType`
    /// types one only of a union), so it is never reported.
    fn ruledOut(r: *Rule, value: Node.Index, at: Node.Index) bool {
        const tree = r.tree;
        var up = r.types.parents[@backingInt(at)].unwrap();
        while (up) |parent| : (up = r.types.parents[@backingInt(parent)].unwrap()) {
            switch (tree.nodeTag(parent)) {
                .switch_case_one, .switch_case_inline_one, .switch_case, .switch_case_inline => {},
                .fn_decl, .test_decl => return false,
                else => continue,
            }
            const case = tree.fullSwitchCase(parent).?;
            const switch_node = r.types.parents[@backingInt(parent)].unwrap() orelse return false;
            const condition = tree.fullSwitch(switch_node).?.ast.condition;
            if (!syntax.sameTokens(tree, condition, value)) continue;
            return prongNamed(tree, case, switch_node);
        }
        return false;
    }
};

/// Whether `cond`, when it is `when`, says that `value` has a name: it is
/// one of the enum's own (`code == .ok`), or `std.enums.tagName` found one.
fn saysNamed(tree: *const Ast, cond: Node.Index, value: Node.Index, when: bool) bool {
    switch (tree.nodeTag(cond)) {
        .grouped_expression => return saysNamed(tree, tree.nodeData(cond).node_and_token[0], value, when),
        .bool_not => return saysNamed(tree, tree.nodeData(cond).node, value, !when),
        .bool_and, .bool_or => |tag| {
            const lhs, const rhs = tree.nodeData(cond).node_and_node;
            const left = saysNamed(tree, lhs, value, when);
            const right = saysNamed(tree, rhs, value, when);
            // Each side of an `and` that holds does, as does each of an
            // `or` that does not.
            return if ((tag == .bool_and) == when) left or right else left and right;
        },
        .equal_equal, .bang_equal => |tag| {
            const equal = (tag == .equal_equal) == when;
            const lhs, const rhs = tree.nodeData(cond).node_and_node;
            for ([_][2]Node.Index{ .{ lhs, rhs }, .{ rhs, lhs } }) |sides| {
                if (equal and isTag(tree, sides[1]) and syntax.sameTokens(tree, sides[0], value)) return true;
                if (!equal and syntax.isNull(tree, sides[1]) and asksName(tree, sides[0], value)) return true;
            }
            return false;
        },
        else => return false,
    }
}

/// Whether `node` is `std.enums.tagName(T, value)`.
fn asksName(tree: *const Ast, node: Node.Index, value: Node.Index) bool {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return false;
    if (!calleeNamed(tree, call.ast.fn_expr, "tagName") or call.ast.params.len != 2) return false;
    return syntax.sameTokens(tree, call.ast.params[1], value);
}

/// Whether `node` is written as one of an enum's own values: `.ok`, or
/// `Code.ok`, by the capital of a type's name.
fn isTag(tree: *const Ast, node: Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .enum_literal => true,
        .field_access => std.ascii.isUpper((syntax.lastName(tree, tree.nodeData(node).node_and_token[0]) orelse return false)[0]),
        else => false,
    };
}

/// How a value is named: by `@tagName` itself, or by a `{t}` placeholder.
const By = enum { tag_name, placeholder };

/// Whether `case`, a prong of `switch_node`, holds only named values: it
/// lists tags (`.ok, .cancel =>`, `Code.ok =>`), or it is the `else` of a
/// switch that has a `_` prong.
fn prongNamed(tree: *const Ast, case: Ast.full.SwitchCase, switch_node: Node.Index) bool {
    if (case.ast.values.len == 0) {
        for (tree.fullSwitch(switch_node).?.ast.cases) |other| {
            for (tree.fullSwitchCase(other).?.ast.values) |v| if (syntax.isName(tree, v, "_")) return true;
        }
        return false;
    }
    for (case.ast.values) |v| switch (tree.nodeTag(v)) {
        .enum_literal, .field_access => {},
        else => return false,
    };
    return true;
}

/// What `tuple` passes for `placeholder`: the element at its position of
/// an anonymous list (`.{code}`), or the field it names of an anonymous
/// struct (`.{ .code = c }` for `{[code]t}`).
fn argumentOf(tree: *const Ast, tuple: Node.Index, placeholder: fit.Placeholders.Placeholder) ?Node.Index {
    var buffer: [2]Node.Index = undefined;
    if (placeholder.name) |name| {
        const init = tree.fullStructInit(&buffer, tuple) orelse return null;
        // A field's value follows its `.name =`.
        for (init.ast.fields) |value| if (std.mem.eql(u8, tree.tokenSlice(tree.firstToken(value) - 2), name)) return value;
        return null;
    }
    const index = placeholder.argument orelse return null;
    const init = tree.fullArrayInit(&buffer, tuple) orelse return null;
    if (init.ast.type_expr != .none or index >= init.ast.elements.len) return null;
    return init.ast.elements[index];
}

/// Whether `fn_expr` names a function `name`, alone or through a namespace.
fn calleeNamed(tree: *const Ast, fn_expr: Node.Index, name: []const u8) bool {
    const token = switch (tree.nodeTag(fn_expr)) {
        .identifier => tree.nodeMainToken(fn_expr),
        .field_access => tree.nodeData(fn_expr).node_and_token[1],
        else => return false,
    };
    return std.mem.eql(u8, tree.tokenSlice(token), name);
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col value: type`, with `{t}` after one a placeholder prints.
fn expectNameless(source: [:0]const u8, expected: []const u8) !void {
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
        const n = finding.detail.nameless;
        try out.writer.print("{d}:{d} {s}: {s}{s}\n", .{ loc.line + 1, loc.column + 1, n.value, n.type, if (n.placeholder) " {t}" else "" });
    }
    try expect.findings(@src(), expected, out.written());
}

test "@tagName or {t} on a value of an enum left open (#259)" {
    try expectNameless(
        \\const std = @import("std");
        \\const Code = enum(u8) { ok = 0, cancel = 8, _ };
        \\const Frame = struct { code: Code, len: u32 };
        \\pub fn describe(buf: []u8, code: Code) []const u8 {
        \\    return std.fmt.bufPrint(buf, "code {t}", .{code}) catch "";
        \\}
        \\pub fn name(code: Code) []const u8 { return @tagName(code); }
        \\fn field(f: Frame) []const u8 { return @tagName(f.code); }
        \\fn local(n: u8) []const u8 { const c: Code = @enumFromInt(n); return @tagName(c); }
        \\fn cast(n: u8) []const u8 { return @tagName(@as(Code, @enumFromInt(n))); }
        \\fn logged(code: Code) void { std.log.info("{d} {t:>8}", .{ 1, code }); }
        \\fn named(w: *std.Io.Writer, code: Code) !void { try w.print("{[c]t}", .{ .c = code }); }
        \\fn underscore(code: Code) []const u8 { return switch (code) { _ => @tagName(code), else => "named" }; }
        \\fn other(code: Code) []const u8 { return switch (code) { .ok => "ok", else => @tagName(code) }; }
        \\const Own = enum(u8) { a, b, _, fn label(self: Own) []const u8 { return @tagName(self); } };
        \\fn otherSwitch(code: Code, k: Kind) []const u8 { return switch (k) { .a => @tagName(code), else => "" }; }
    ,
        \\5:48 code: Code {t}
        \\7:45 code: Code
        \\8:40 f.code: Code
        \\9:70 c: Code
        \\10:36 @as(Code, @enumFromInt(n)): Code
        \\11:63 code: Code {t}
        \\12:79 code: Code {t}
        \\13:68 code: Code
        \\14:79 code: Code
        \\15:73 self: Own
        \\16:76 code: Code
        \\
    );
}

test "not reported: a prong of named values, an exhaustive enum or another file's, a type not written, comptimePrint" {
    try expectNameless(
        \\const std = @import("std");
        \\const Code = enum(u8) { ok = 0, cancel = 8, _ };
        \\const Shut = enum(u8) { ok, cancel };
        \\fn listed(code: Code) []const u8 { return switch (code) { .ok, .cancel => @tagName(code), _ => "unknown" }; }
        \\fn captured(code: Code) []const u8 { return switch (code) { _ => "unknown", else => |named| @tagName(named) }; }
        \\fn elsePrinted(w: *std.Io.Writer, code: Code) !void { switch (code) { _ => {}, else => try w.print("{t}", .{code}) } }
        \\fn typed(code: Code) []const u8 { return switch (code) { Code.ok => @tagName(code), else => "" }; }
        \\fn exhaustive(s: Shut) []const u8 { return @tagName(s); }
        \\fn elsewhere(e: other.Code) []const u8 { return @tagName(e); }
        \\fn untyped(n: u8) []const u8 { const c = std.enums.fromInt(Code, n) orelse return ""; return @tagName(c); }
        \\fn literal() []const u8 { return @tagName(Code.ok); }
        \\fn printed(code: Code) []const u8 { return std.fmt.bufPrint(&buf, "{d} {any}", .{ code, code }) catch ""; }
        \\fn atComptime() []const u8 { const c: Code = @enumFromInt(3); return std.fmt.comptimePrint("{t}", .{c}); }
        \\fn typedTuple(code: Code) void { std.log.info("{t}", T{code}); }
        \\fn convert(comptime d: Code, v: @FieldType(P, @tagName(d))) @FieldType(P, @tagName(d)) { return v; }
        \\fn inBlock(code: Code) void { comptime { _ = @tagName(code); } }
    , "");
}

test "not reported: under a test that lets named values by, or after a statement that leaves with any other (#472)" {
    try expectNameless(
        \\const Code = enum(u8) { ok = 0, cancel = 8, _ };
        \\fn first(code: Code) ![]const u8 { switch (code) { _ => return error.Unknown, else => {} } return @tagName(code); }
        \\fn asked(code: Code) []const u8 { if (std.enums.tagName(Code, code) == null) return "unknown"; return @tagName(code); }
        \\fn askedThen(code: Code) []const u8 { if (std.enums.tagName(Code, code) != null) return @tagName(code); return "unknown"; }
        \\fn one(code: Code) []const u8 { if (code == .ok) return @tagName(code); return "not ok"; }
        \\fn typed(code: Code) []const u8 { return if (Code.ok == code) @tagName(code) else "not ok"; }
        \\fn other(code: Code) []const u8 { return if (code != .ok) "not ok" else @tagName(code); }
        \\fn either(code: Code) []const u8 { if ((code == .ok or code == .cancel) and !quiet) return @tagName(code); return ""; }
        \\fn neither(code: Code) []const u8 { if (!(code == .ok) and code != .cancel) return ""; return @tagName(code); }
        \\fn looked(code: Code) []const u8 { _ = std.enums.tagName(Code, code) orelse return "unknown"; return @tagName(code); }
        \\fn within(code: Code) void { if (code != .ok) return; { log("{t}", .{code}); } }
        \\test "in a test" { const code: Code = f(); if (code != .ok) return error.SkipZigTest; log("{t}", .{code}); }
    , "");
}

test "a test that says nothing of the name, of another value, that does not leave, or with the value changed since (#472)" {
    try expectNameless(
        \\const Code = enum(u8) { ok = 0, cancel = 8, _ };
        \\fn wrong(code: Code) []const u8 { if (code != .ok) return @tagName(code); return "ok"; }
        \\fn oneOf(code: Code, b: bool) []const u8 { if (code == .ok or b) return @tagName(code); return ""; }
        \\fn another(code: Code, was: Code) []const u8 { if (was == .ok) return @tagName(code); return ""; }
        \\fn same(code: Code, was: Code) []const u8 { if (code == was) return @tagName(code); return ""; }
        \\fn stays(code: Code) []const u8 { switch (code) { _ => log(), else => {} } return @tagName(code); }
        \\fn elsewhere(code: Code, was: Code) []const u8 { switch (was) { _ => return "", else => {} } return @tagName(code); }
        \\fn goesOn(code: Code) []const u8 { if (code != .ok) log(); return @tagName(code); }
        \\fn changed(c: Code) []const u8 { var code: Code = c; if (code != .ok) return ""; code = next(); return @tagName(code); }
        \\fn later(code: Code) []const u8 { const s = @tagName(code); if (code != .ok) return ""; return s; }
        \\fn cond(code: Code) bool { return if (eql(@tagName(code), "ok") and code == .ok) true else false; }
        \\fn defaulted(code: Code) []const u8 { _ = std.enums.tagName(Code, code) orelse "unknown"; return @tagName(code); }
    ,
        \\2:59 code: Code
        \\3:73 code: Code
        \\4:71 code: Code
        \\5:69 code: Code
        \\6:83 code: Code
        \\7:101 code: Code
        \\8:67 code: Code
        \\9:104 code: Code
        \\10:45 code: Code
        \\11:43 code: Code
        \\12:98 code: Code
        \\
    );
}

test "the message and the hint" {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa,
        \\const Code = enum(u8) { ok = 0, cancel = 8, _ };
        \\pub fn name(code: Code) []const u8 { return @tagName(code); }
        \\pub fn log(code: Code) void { std.log.info("code {t}", .{code}); }
    , .{});
    defer tree.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        try report.writeMessage(&out.writer, finding);
        try out.writer.print("\n{s}\n", .{finding.hint});
    }
    try expect.findings(@src(),
        \\`@tagName(code)` on `Code`, an enum left open with `_`: a value it has no name for, which the `_` is there to hold, panics with `invalid enum value` in Debug and ReleaseSafe, and is undefined behavior in ReleaseFast
        \\name it with `std.enums.tagName(Code, code) orelse ...`, null for a value with no name, or print it with `{any}`, which writes one as `@fromBackingInt(n)`; or switch on `_` first
        \\`{t}` prints `code` with `@tagName`, and `Code` is an enum left open with `_`: a value it has no name for, which the `_` is there to hold, panics with `invalid enum value` in Debug and ReleaseSafe, and is undefined behavior in ReleaseFast
        \\name it with `std.enums.tagName(Code, code) orelse ...`, null for a value with no name, or print it with `{any}`, which writes one as `@fromBackingInt(n)`; or switch on `_` first
        \\
    , out.written());
}
