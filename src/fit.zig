//! Rule four, fit: a number printed in decimal by `std.mem.print` or
//! `std.fmt.bufPrint` into a buffer too small for it, with the error
//! asserted away by `catch unreachable`.
//!
//! `{d}` (and `{}` or `{any}`) on a float never switches to scientific
//! notation, so an f64 can print as 327 bytes (310 for the largest, 327 for
//! the smallest subnormal), an f32 as 48 and an f16 as 11, and a precision
//! only adds to it. Into a buffer smaller than that, a large or tiny value
//! makes the call return error.NoSpaceLeft, which `catch unreachable` turns
//! into a panic in Debug and ReleaseSafe and into undefined behavior in
//! ReleaseFast and ReleaseSmall. The buffer size reads as a fair guess
//! because it is one for the integers most code prints: a u64 is at most
//! 20 digits. But a u128 is 39 and an i128 40, and generic code that takes
//! its integer from the caller does not know which it gets.
//!
//! What the buffer must hold is the whole line, not the number alone: the
//! format string's literal text and every number in it at its longest, so
//! `"user-{d}"` of a u64 needs 25 bytes (#149). A placeholder fit cannot
//! size (`{s}`, `{x}`, a value it does not type) counts nothing, so a line
//! it reports is too long whatever that prints.
//!
//! Everything is read from the syntax: the format string, the buffer's
//! length (`var buf: [48]u8`, a container-level constant, or
//! `std.fmt.float.min_buffer_size`), and the value's type as the file
//! writes it: a parameter, local, capture or container-level variable
//! declared `f16`, `f32`, `f64` or an integer type (`u128`, `i32`,
//! `usize`, taken as 64 bits), or such a field of a struct the file
//! declares. f80 and f128 are not looked at.
//!
//! A value whose type the caller picks is taken to be as long as an i128,
//! the widest integer in common use: an anytype parameter, or a field of
//! one, what an `if`, `while`, `for` or `switch` captures from one, or a
//! local made from one with no type written. Its callers pick its type
//! when the function is pub, is named other than to call it, or is passed
//! there, by a call in the file, a value whose type that call's own caller
//! picks; a private function whose every call passes a type the file
//! decides is not looked at. A value of any other type the
//! file does not write (an untyped local, a type from another file, a
//! `comptime T: type` parameter's) is not looked at either.
//!
//! A value bounded before it is printed is fine, and the bound can take
//! many shapes, so any will do: the call is not reported when, earlier in
//! the function, the value, or a local made from it, is compared with `<`,
//! `<=`, `>` or `>=`, or passed to `@min`, `@max` or `clamp`. Nor is a
//! value made from an integer with `@floatFromInt`, which is as short as
//! the integer, a local made with a remainder (`@mod`, `@rem` or `%`),
//! which is less than what it divides by, one cut down by a mask or a
//! shift to the right (`x & 0xff`, `x >> 24`), a constant whose value is a
//! literal, in the function or in a container around it, or a value
//! printed in a prong of a `switch` on it that names its values
//! (`0...99 => ...`) (#485).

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

/// Appends a finding for every number that can overflow the buffer a
/// `print ... catch unreachable` prints it into. Everything is allocated
/// with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    var rule: Rule = .{ .arena = arena, .tree = tree, .findings = findings, .types = t };
    var any = false;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) == .@"catch" and rule.assertsAway(node)) any = true;
    }
    if (!any) return;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        if (tree.nodeTag(node) == .@"catch" and rule.assertsAway(node)) try rule.call(node);
    }
}

const Rule = struct {
    arena: Allocator,
    tree: *const Ast,
    findings: *std.ArrayList(Finding),
    types: Types,
    /// Who calls the file's functions, made at the first question.
    callers: ?Callers = null,
    /// The parameters asked about, to whether callers pick their type.
    picked: std.AutoHashMapUnmanaged(Param, bool) = .empty,
    /// The functions and tests read for what bounds a value there.
    bounds: std.AutoHashMapUnmanaged(Node.Index, Bounds) = .empty,

    /// Whether `node`, a `catch`, is `catch unreachable` on a call.
    fn assertsAway(r: *const Rule, node: Node.Index) bool {
        const tree = r.tree;
        const lhs, const rhs = tree.nodeData(node).node_and_node;
        if (tree.nodeTag(rhs) != .unreachable_literal) return false;
        return switch (tree.nodeTag(lhs)) {
            .call_one, .call_one_comma, .call, .call_comma => true,
            else => false,
        };
    }

    /// Checks `call(...) catch unreachable` when the call prints into a
    /// buffer: the most its whole line prints, against what the buffer
    /// holds, reported once, at the number that prints the most.
    fn call(r: *Rule, catch_node: Node.Index) Allocator.Error!void {
        const tree = r.tree;
        const call_node = tree.nodeData(catch_node).node_and_node[0];
        var buffer: [1]Node.Index = undefined;
        const full = tree.fullCall(&buffer, call_node).?;
        const sentinel = r.printCallee(full.ast.fn_expr) orelse return;
        const params = full.ast.params;
        if (params.len < 3) return;
        const length = r.bufferLength(params[0]) orelse return;
        const capacity = if (sentinel) length -| 1 else length;
        if (tree.nodeTag(params[1]) != .string_literal) return;
        const format = std.zig.string_literal.parseAlloc(r.arena, tree.tokenSlice(tree.nodeMainToken(params[1]))) catch return;
        var init_buffer: [2]Node.Index = undefined;
        const args = (tree.fullArrayInit(&init_buffer, params[2]) orelse return).ast.elements;

        const line = try r.lineOf(format, args) orelse return;
        // The cheap test first: what is bounded is looked for only when the
        // line can be too long without its bound.
        if (line.most() <= capacity) return;
        const need, const widest = try r.unbounded(line, call_node) orelse return;
        if (need <= capacity) return;
        const handle = "handle error.NoSpaceLeft (return it, or `catch \"?\"`)";
        try r.findings.append(r.arena, .{
            .offset = tree.tokenStart(tree.firstToken(widest.arg)),
            .hint = switch (widest.number) {
                .float => |float| try r.arena.print("print it with {{e}}, which needs at most {d} bytes, make the buffer {d}, or " ++ handle, .{ float.scientific(), need }),
                .int => try r.arena.print("make the buffer {d}, or " ++ handle, .{need}),
                .chosen => try r.arena.print("make the buffer {d} and check at comptime that its type is an integer of at most 128 bits, or " ++ handle, .{need}),
            },
            .detail = .{ .fit = .{
                .callee = tree.getNodeSource(full.ast.fn_expr),
                .placeholder = widest.placeholder.text,
                .number = switch (widest.number) {
                    .float => |float| @tagName(float),
                    .int => |int| int.name,
                    .chosen => null,
                },
                .value = tree.getNodeSource(widest.arg),
                .need = widest.worst,
                .line = need,
                .buffer = tree.getNodeSource(params[0]),
                .capacity = capacity,
            } },
        });
    }

    /// What `format` prints with `args`, as far as fit can size it: its
    /// literal text, and each decimal placeholder of a number whose type
    /// the file writes or the caller picks. A placeholder it cannot size
    /// (`{s}`, `{x}`, a value of a type it does not know) counts nothing,
    /// so a line too long without it is too long whatever it prints. Null
    /// when a placeholder names its argument (`{[n]d}`).
    fn lineOf(r: *Rule, format: []const u8, args: []const Node.Index) Allocator.Error!?Line {
        var numbers: std.ArrayList(Line.Printed) = .empty;
        var it: Placeholders = .{ .format = format };
        while (it.next()) |placeholder| {
            const index = placeholder.argument orelse return null;
            if (index >= args.len or !placeholder.decimal) continue;
            const number = try r.numberOf(args[index], placeholder.optional) orelse continue;
            try numbers.append(r.arena, .{ .placeholder = placeholder, .arg = args[index], .number = number, .worst = number.worst(placeholder) });
        }
        return .{ .literal = it.literal, .numbers = numbers.items };
    }

    /// The most `line` prints when a number bounded before `call_node`
    /// counts nothing, as fit does not read what the bound is, and the
    /// number that prints the most, the first of equals. Null when every
    /// number is bounded.
    fn unbounded(r: *Rule, line: Line, call_node: Node.Index) Allocator.Error!?struct { u64, Line.Printed } {
        var need = line.literal;
        var widest: ?Line.Printed = null;
        for (line.numbers) |printed| {
            if (try r.bounded(printed.arg, call_node)) continue;
            need +|= printed.worst;
            if (widest == null or printed.worst > widest.?.worst) widest = printed;
        }
        return .{ need, widest orelse return null };
    }

    /// Whether `callee` prints into a buffer: `std.mem`'s print and
    /// printSentinel, named through their namespace (`std.mem.print`,
    /// `mem.print`), or `std.fmt`'s bufPrint and bufPrintSentinel, which
    /// 0.17.0 keeps for them, named the same way or alone in a file that
    /// declares no function of that name. True for the sentinel forms,
    /// whose sentinel takes a byte; null for anything else.
    fn printCallee(r: *const Rule, callee: Node.Index) ?bool {
        const tree = r.tree;
        switch (tree.nodeTag(callee)) {
            .identifier => {
                const name = tree.tokenSlice(tree.nodeMainToken(callee));
                if (r.types.declaredFn(callee, name) != null) return null;
                return sentinelOf(name, "bufPrint");
            },
            .field_access => {
                const receiver, const field = tree.nodeData(callee).node_and_token;
                const namespace = switch (tree.nodeTag(receiver)) {
                    .identifier => tree.tokenSlice(tree.nodeMainToken(receiver)),
                    .field_access => tree.tokenSlice(tree.nodeData(receiver).node_and_token[1]),
                    else => return null,
                };
                const name = tree.tokenSlice(field);
                if (std.mem.eql(u8, namespace, "mem")) return sentinelOf(name, "print");
                if (std.mem.eql(u8, namespace, "fmt")) return sentinelOf(name, "bufPrint");
                return null;
            },
            else => return null,
        }
    }

    /// How many bytes `node`, bufPrint's buffer, holds, when the file
    /// writes it: `&buf` or `buf[0..]` with `buf: [N]u8`, or `buf` with
    /// `buf: *[N]u8`.
    fn bufferLength(r: *Rule, node: Node.Index) ?u64 {
        const tree = r.tree;
        switch (tree.nodeTag(node)) {
            .grouped_expression => return r.bufferLength(tree.nodeData(node).node_and_token[0]),
            .address_of => return r.arrayLength(r.types.typeOf(tree.nodeData(node).node, 0) orelse return null),
            .slice_open => {
                const slice = tree.fullSlice(node).?;
                if (!std.mem.eql(u8, tree.getNodeSource(slice.ast.start), "0")) return null;
                const sliced = r.types.typeOf(slice.ast.sliced, 0) orelse return null;
                return r.arrayLength(types.pointee(tree, sliced) orelse sliced);
            },
            else => return r.arrayLength(types.pointee(tree, r.types.typeOf(node, 0) orelse return null) orelse return null),
        }
    }

    /// N of `[N]u8` or `[N:0]u8`, when N is an integer literal, a
    /// container-level constant the file sets to one, or
    /// `std.fmt.float.min_buffer_size`.
    fn arrayLength(r: *Rule, type_expr: Node.Index) ?u64 {
        const tree = r.tree;
        const array = tree.fullArrayType(type_expr) orelse return null;
        if (!std.mem.eql(u8, tree.getNodeSource(array.ast.elem_type), "u8")) return null;
        return r.integer(array.ast.elem_count, 0);
    }

    fn integer(r: *Rule, node: Node.Index, depth: u8) ?u64 {
        const tree = r.tree;
        if (depth > 4) return null;
        switch (tree.nodeTag(node)) {
            .number_literal => return switch (std.zig.parseNumberLiteral(tree.tokenSlice(tree.nodeMainToken(node)))) {
                .int => |n| n,
                else => null,
            },
            .identifier => {
                const name = tree.tokenSlice(tree.nodeMainToken(node));
                var around = r.types.enclosingContainer(node);
                while (around) |container| : (around = r.types.enclosingContainer(container)) {
                    const decl = types.memberDecl(tree, container, name) orelse continue;
                    const var_decl = tree.fullVarDecl(decl).?;
                    if (tree.tokenTag(var_decl.ast.mut_token) != .keyword_const) return null;
                    return r.integer(var_decl.ast.init_node.unwrap() orelse return null, depth + 1);
                }
                return null;
            },
            // The one std constant a float's buffer is often sized by, and
            // too small for an f64 printed in full.
            .field_access => return if (std.mem.eql(u8, tree.getNodeSource(node), "std.fmt.float.min_buffer_size")) 53 else null,
            else => return null,
        }
    }

    /// What `node` prints as: a float or integer type as the file writes
    /// it, unwrapped from an optional for `{?d}`, or with no type written,
    /// the caller's choice when `chosen` says it is.
    fn numberOf(r: *Rule, node: Node.Index, optional: bool) Allocator.Error!?Number {
        const tree = r.tree;
        var type_expr = r.types.typeOf(node, 0) orelse {
            const param = r.typedBy(node, 0) orelse return null;
            return if (try r.callerPicks(param)) .chosen else null;
        };
        if (optional) {
            if (tree.nodeTag(type_expr) != .optional_type) return null;
            type_expr = tree.nodeData(type_expr).node;
        }
        if (tree.nodeTag(type_expr) != .identifier) return null;
        const name = tree.tokenSlice(tree.nodeMainToken(type_expr));
        if (std.meta.stringToEnum(Float, name)) |float| return .{ .float = float };
        return .{ .int = Int.parse(name) orelse return null };
    }

    /// The anytype parameter the type of `node` comes from: `node` itself,
    /// or what it is reached from, by a field (`user.id`, `args.@"0"`), by what an `if`, `while`, `for`
    /// or `switch` captures from it (`if (ctx.user) |u|`), or by a local
    /// made from it with no type written (`const id = user.id;`). Found by
    /// walking out from it, as Zig allows no shadowing.
    fn typedBy(r: *const Rule, node: Node.Index, depth: u8) ?Param {
        const tree = r.tree;
        if (depth > 8) return null;
        var root = node;
        while (tree.nodeTag(root) != .identifier) switch (tree.nodeTag(root)) {
            .field_access, .grouped_expression, .unwrap_optional => root = tree.nodeData(root).node_and_token[0],
            .deref, .address_of => root = tree.nodeData(root).node,
            else => return null,
        };
        const name = tree.tokenSlice(tree.nodeMainToken(root));
        var child = root;
        var up = r.types.parents[@backingInt(root)].unwrap();
        while (up) |parent| : ({
            child = parent;
            up = r.types.parents[@backingInt(parent)].unwrap();
        }) {
            switch (tree.nodeTag(parent)) {
                .fn_decl => {
                    var buffer: [1]Node.Index = undefined;
                    var params = tree.fullFnProto(&buffer, tree.nodeData(parent).node_and_node[0]).?.iterate(tree);
                    var index: usize = 0;
                    while (params.next()) |param| : (index += 1) {
                        const name_token = param.name_token orelse continue;
                        if (!std.mem.eql(u8, tree.tokenSlice(name_token), name)) continue;
                        // `anytype`: `...` has no name.
                        if (param.anytype_ellipsis3 == null) return null;
                        return .{ .function = parent, .index = index };
                    }
                    return null;
                },
                .test_decl => return null,
                .if_simple, .@"if" => {
                    const full = tree.fullIf(parent).?;
                    if (child != full.ast.then_expr) continue;
                    if (types.captureIndex(tree, full.payload_token orelse continue, name) != 0) continue;
                    return r.typedBy(full.ast.cond_expr, depth + 1);
                },
                .while_simple, .while_cont, .@"while" => {
                    const full = tree.fullWhile(parent).?;
                    if (child != full.ast.then_expr) continue;
                    if (types.captureIndex(tree, full.payload_token orelse continue, name) != 0) continue;
                    return r.typedBy(full.ast.cond_expr, depth + 1);
                },
                .for_simple, .@"for" => {
                    const full = tree.fullFor(parent).?;
                    if (child != full.ast.then_expr) continue;
                    const index = types.captureIndex(tree, full.payload_token, name) orelse continue;
                    if (index >= full.ast.inputs.len) return null;
                    return r.typedBy(full.ast.inputs[index], depth + 1);
                },
                .switch_case_one, .switch_case => {
                    const case = tree.fullSwitchCase(parent).?;
                    if (types.captureIndex(tree, case.payload_token orelse continue, name) != 0) continue;
                    const switch_node = r.types.parents[@backingInt(parent)].unwrap() orelse return null;
                    return r.typedBy(tree.fullSwitch(switch_node).?.ast.condition, depth + 1);
                },
                else => {},
            }
            // A local declared before it, in a block around it.
            var buffer: [2]Node.Index = undefined;
            const statements = tree.blockStatements(&buffer, parent) orelse continue;
            for (statements) |statement| {
                if (statement == child) break;
                const decl = tree.fullVarDecl(statement) orelse continue;
                if (!std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token + 1), name)) continue;
                if (decl.ast.type_node != .none) return null;
                return r.typedBy(decl.ast.init_node.unwrap() orelse return null, depth + 1);
            }
        }
        return null;
    }

    /// Whether the callers of `first`'s function pick its type: the
    /// function is pub, or named other than to call it, or a call to it in
    /// the file passes there a value whose type that call's own caller
    /// picks. A private function every call to which passes a type the
    /// file decides prints only what the file decides.
    ///
    /// Every parameter that leads to `first` is asked once, and the answer
    /// for each is kept, so a function that calls itself, or many that call
    /// one another, cost what is written and no more (#462).
    fn callerPicks(r: *Rule, first: Param) Allocator.Error!bool {
        if (r.picked.get(first)) |known| return known;
        const callers = try r.callersOf();
        // Each parameter asked, to those its type is passed on to.
        var asked: std.array_hash_map.Auto(Param, std.ArrayList(Param)) = .empty;
        try asked.put(r.arena, first, .empty);
        var picked: std.ArrayList(Param) = .empty;
        var next: usize = 0;
        while (next < asked.count()) : (next += 1) {
            const param = asked.keys()[next];
            if (callers.anyone.contains(param.function)) {
                try picked.append(r.arena, param);
                continue;
            }
            const sites = callers.sites.get(param.function) orelse continue;
            for (sites.items) |site| {
                const from = r.typedBy(site.argument(r.tree, param.index) orelse continue, 0) orelse continue;
                if (r.picked.get(from)) |known| {
                    if (known) try picked.append(r.arena, param);
                    continue;
                }
                const gop = try asked.getOrPut(r.arena, from);
                if (!gop.found_existing) gop.value_ptr.* = .empty;
                try gop.value_ptr.append(r.arena, param);
            }
        }
        for (asked.keys()) |param| try r.picked.put(r.arena, param, false);
        while (picked.pop()) |param| {
            const known = r.picked.getPtr(param).?;
            if (known.*) continue;
            known.* = true;
            try picked.appendSlice(r.arena, asked.get(param).?.items);
        }
        return r.picked.get(first).?;
    }

    /// The callers of each of the file's functions, found at the first
    /// question.
    fn callersOf(r: *Rule) Allocator.Error!*const Callers {
        if (r.callers == null) r.callers = try .init(r.arena, r.types);
        return &r.callers.?;
    }

    /// Whether `arg` is bounded before `call_node` prints it, in the
    /// function around it: a constant whose value is a literal, there or in
    /// a container around it; made from an integer, clamped, masked,
    /// shifted right or with a remainder; compared or clamped itself,
    /// directly or through a local made from it; or printed in a prong of a
    /// `switch` on it that names its values.
    fn bounded(r: *Rule, arg: Node.Index, call_node: Node.Index) Allocator.Error!bool {
        const tree = r.tree;
        const text = tree.getNodeSource(arg);
        if (r.literalConst(arg) or r.inProng(text, call_node)) return true;
        var scope = call_node;
        while (r.types.parents[@backingInt(scope)].unwrap()) |parent| {
            scope = parent;
            if (tree.nodeTag(scope) == .fn_decl or tree.nodeTag(scope) == .test_decl) break;
        }
        const gop = try r.bounds.getOrPut(r.arena, scope);
        if (!gop.found_existing) gop.value_ptr.* = try .init(r.arena, r.types, scope);
        return try gop.value_ptr.from(r.arena, text) < tree.firstToken(call_node);
    }

    /// Whether `arg` is a `const` of a container around it that is set to a
    /// number literal (`const port: u16 = 80;`).
    fn literalConst(r: *const Rule, arg: Node.Index) bool {
        const tree = r.tree;
        const n = ints.unparen(tree, arg);
        if (tree.nodeTag(n) != .identifier) return false;
        const name = tree.tokenSlice(tree.nodeMainToken(n));
        var around = r.types.enclosingContainer(n);
        while (around) |container| : (around = r.types.enclosingContainer(container)) {
            const decl = tree.fullVarDecl(r.types.member(container, .variable, name) orelse continue).?;
            if (tree.tokenTag(decl.ast.mut_token) != .keyword_const) return false;
            return isLiteral(tree, decl.ast.init_node.unwrap() orelse return false);
        }
        return false;
    }

    /// Whether `call_node` is in a prong of a `switch` on the expression
    /// written `text` that names the values it is for
    /// (`0...99 => print(...)`), not in its `else`.
    fn inProng(r: *const Rule, text: []const u8, call_node: Node.Index) bool {
        const tree = r.tree;
        var up = r.types.parents[@backingInt(call_node)].unwrap();
        while (up) |node| : (up = r.types.parents[@backingInt(node)].unwrap()) {
            switch (tree.nodeTag(node)) {
                .fn_decl, .test_decl => return false,
                .switch_case_one, .switch_case => {},
                else => continue,
            }
            if (tree.fullSwitchCase(node).?.ast.values.len == 0) continue;
            const on = tree.fullSwitch(r.types.parents[@backingInt(node)].unwrap() orelse return false).?.ast.condition;
            if (std.mem.eql(u8, tree.getNodeSource(ints.unparen(tree, on)), text)) return true;
        }
        return false;
    }
};

/// A parameter of one of the file's functions.
const Param = struct { function: Node.Index, index: usize };

/// What the file does with each function it declares.
const Callers = struct {
    /// Those anyone may call: pub, with no name, or named other than to
    /// call them, as a value.
    anyone: std.AutoHashMapUnmanaged(Node.Index, void) = .empty,
    /// The calls to each of the others, by name or as a method.
    sites: std.AutoHashMapUnmanaged(Node.Index, std.ArrayList(Site)) = .empty,

    const Site = struct {
        call: Node.Index,
        /// 1 for a method, whose receiver is its first argument, else 0.
        offset: usize,

        /// What the call passes as parameter `index`; null for a
        /// receiver, or when it passes too few.
        fn argument(site: Site, tree: *const Ast, index: usize) ?Node.Index {
            var buffer: [1]Node.Index = undefined;
            const args = tree.fullCall(&buffer, site.call).?.ast.params;
            if (index < site.offset or index - site.offset >= args.len) return null;
            return args[index - site.offset];
        }
    };

    fn init(arena: Allocator, t: Types) Allocator.Error!Callers {
        const tree = t.tree;
        var callers: Callers = .{};
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            switch (tree.nodeTag(node)) {
                .fn_decl => {
                    var buffer: [1]Node.Index = undefined;
                    const proto = tree.fullFnProto(&buffer, tree.nodeData(node).node_and_node[0]).?;
                    if (proto.visib_token != null or proto.name_token == null) try callers.anyone.put(arena, node, {});
                },
                .identifier, .field_access => try callers.use(arena, t, node),
                else => {},
            }
        }
        return callers;
    }

    /// Takes in `node`, a name or a field: the callee of a call, or, for a
    /// name, which no local can shadow, a function named as a value.
    /// `x.name` can be anything of that name.
    fn use(callers: *Callers, arena: Allocator, t: Types, node: Node.Index) Allocator.Error!void {
        const tree = t.tree;
        const parent = t.parents[@backingInt(node)].unwrap() orelse return;
        var buffer: [1]Node.Index = undefined;
        const full = tree.fullCall(&buffer, parent);
        if (full != null and full.?.ast.fn_expr == node) {
            const called, const offset = t.callee(node) orelse return;
            const gop = try callers.sites.getOrPut(arena, called);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            return gop.value_ptr.append(arena, .{ .call = parent, .offset = offset });
        }
        if (tree.nodeTag(node) != .identifier) return;
        const named = t.declaredFn(node, tree.tokenSlice(tree.nodeMainToken(node))) orelse return;
        try callers.anyone.put(arena, named, {});
    }
};

/// Where in one function each value it names is first bounded, read once
/// for every print in it (#465).
const Bounds = struct {
    /// Each name and field (`v`, `params.percent`), to the first comparison
    /// or clamp that holds it.
    tested: std.StringHashMapUnmanaged(Ast.TokenIndex) = .empty,
    /// Each local given a value that is short whatever it is made of, to
    /// its declaration.
    short: std.StringHashMapUnmanaged(Ast.TokenIndex) = .empty,
    /// Each name and field, to the locals whose initializers hold it.
    made: std.StringHashMapUnmanaged(std.ArrayList(Local)) = .empty,
    /// The answers given so far.
    known: std.StringHashMapUnmanaged(Ast.TokenIndex) = .empty,

    const Local = struct { name: []const u8, at: Ast.TokenIndex };

    /// Later than any token: a value with no bound.
    const never = std.math.maxInt(Ast.TokenIndex);

    fn init(arena: Allocator, t: Types, scope: Node.Index) Allocator.Error!Bounds {
        const tree = t.tree;
        var bounds: Bounds = .{};
        var nodes: std.ArrayList(Node.Index) = .empty;
        try descendants(arena, tree, scope, &nodes);
        for (nodes.items) |node| {
            if (tree.fullVarDecl(node)) |decl| {
                const value = decl.ast.init_node.unwrap() orelse continue;
                if (isLiteral(tree, value) or cutDown(tree, value) or try holdsCall(arena, tree, value, &.{ "@floatFromInt", "@min", "@max", "clamp", "@mod", "@rem", "%" }))
                    try least(arena, &bounds.short, tree.tokenSlice(decl.ast.mut_token + 1), tree.firstToken(node));
                continue;
            }
            switch (tree.nodeTag(node)) {
                .identifier, .field_access => try bounds.name(arena, t, scope, node),
                else => {},
            }
        }
        return bounds;
    }

    /// Takes in `node`, a name or a field, by what holds it in `scope`:
    /// comparisons and clamps, and the initializers of locals.
    fn name(bounds: *Bounds, arena: Allocator, t: Types, scope: Node.Index, node: Node.Index) Allocator.Error!void {
        const tree = t.tree;
        const text = tree.getNodeSource(node);
        var child = node;
        var up = t.parents[@backingInt(node)].unwrap();
        while (up) |parent| : ({
            child = parent;
            up = t.parents[@backingInt(parent)].unwrap();
        }) {
            if (parent == scope) return;
            const tests = switch (tree.nodeTag(parent)) {
                .less_than, .greater_than, .less_or_equal, .greater_or_equal => true,
                else => callsOneOf(tree, parent, &.{ "@min", "@max", "clamp" }),
            };
            if (tests) try least(arena, &bounds.tested, text, tree.firstToken(parent));
            const decl = tree.fullVarDecl(parent) orelse continue;
            if (decl.ast.init_node.unwrap() != child) continue;
            const local: Local = .{ .name = tree.tokenSlice(decl.ast.mut_token + 1), .at = tree.firstToken(parent) };
            if (std.mem.eql(u8, local.name, text)) continue;
            const gop = try bounds.made.getOrPut(arena, text);
            if (!gop.found_existing) gop.value_ptr.* = .empty;
            try gop.value_ptr.append(arena, local);
        }
    }

    /// The first token from which the value written `text` is bounded:
    /// itself, or a local made from it, once both are there.
    fn from(bounds: *Bounds, arena: Allocator, text: []const u8) Allocator.Error!Ast.TokenIndex {
        if (bounds.known.get(text)) |known| return known;
        var first = @min(bounds.short.get(text) orelse never, bounds.tested.get(text) orelse never);
        if (bounds.made.get(text)) |locals| for (locals.items) |local| {
            first = @min(first, @max(local.at, bounds.tested.get(local.name) orelse never));
        };
        try bounds.known.put(arena, text, first);
        return first;
    }

    /// Keeps the lesser of `token` and what `map` has for `text`.
    fn least(arena: Allocator, map: *std.StringHashMapUnmanaged(Ast.TokenIndex), text: []const u8, token: Ast.TokenIndex) Allocator.Error!void {
        const gop = try map.getOrPut(arena, text);
        gop.value_ptr.* = if (gop.found_existing) @min(gop.value_ptr.*, token) else token;
    }
};

/// Whether `node` is a value a mask or a shift to the right cut down
/// (`x & 0xff`, `x >> 24`): that itself, through parentheses and casts, or
/// arithmetic on such values and literals (`(x >> 4 & 0xf) + 1`). Not one
/// that is an index or an argument there (`table[x & 0xff]`), which says
/// nothing of the value.
fn cutDown(tree: *const Ast, node: Node.Index) bool {
    const n = ints.unparen(tree, node);
    switch (tree.nodeTag(n)) {
        .bit_and, .shr => return true,
        .add, .sub, .mul, .div, .bit_or, .bit_xor => {
            const lhs, const rhs = tree.nodeData(n).node_and_node;
            if (!cutDown(tree, lhs) and !isLiteral(tree, lhs)) return false;
            return (cutDown(tree, rhs) or isLiteral(tree, rhs)) and !(isLiteral(tree, lhs) and isLiteral(tree, rhs));
        },
        .builtin_call_two, .builtin_call_two_comma => {
            var buffer: [2]Node.Index = undefined;
            const params = tree.builtinCallParams(&buffer, n).?;
            const name = tree.tokenSlice(tree.nodeMainToken(n));
            if (params.len == 2 and std.mem.eql(u8, name, "@as")) return cutDown(tree, params[1]);
            if (params.len != 1) return false;
            for ([_][]const u8{ "@intCast", "@truncate", "@bitCast" }) |cast| if (std.mem.eql(u8, name, cast)) return cutDown(tree, params[0]);
            return false;
        },
        else => return false,
    }
}

/// False when `name` is `base`, true when it is `base` with `Sentinel`
/// after it, and null otherwise.
fn sentinelOf(name: []const u8, base: []const u8) ?bool {
    const rest = std.mem.cutPrefix(u8, name, base) orelse return null;
    if (rest.len == 0) return false;
    if (std.mem.eql(u8, rest, "Sentinel")) return true;
    return null;
}

/// What a decimal placeholder prints, as far as how long it can be.
const Number = union(enum) {
    float: Float,
    int: Int,
    /// A value whose type the caller picks, through an anytype parameter.
    /// Taken as the longest i128, 40 bytes: the widest integer in common
    /// use, which a buffer sized for an i64 cannot hold.
    chosen,

    /// The most bytes `placeholder` can print it in.
    fn worst(number: Number, placeholder: Placeholders.Placeholder) u64 {
        return switch (number) {
            .float => |float| float.worst(placeholder.precision, placeholder.width),
            // An optional's null prints as `null`.
            .int => |int| @max(int.longest(), placeholder.width, @as(u64, if (placeholder.optional) 4 else 0)),
            .chosen => @max(40, placeholder.width),
        };
    }
};

/// What a format string prints, as far as fit can size it.
const Line = struct {
    /// Its literal text, in bytes: `{{` and `}}` print one brace each.
    literal: u64,
    /// Each decimal placeholder of a number fit can size, in order.
    numbers: []const Printed,

    const Printed = struct {
        placeholder: Placeholders.Placeholder,
        arg: Node.Index,
        number: Number,
        /// The most bytes it prints in.
        worst: u64,
    };

    /// The most bytes the line prints, every number at its longest.
    fn most(line: Line) u64 {
        var need = line.literal;
        for (line.numbers) |printed| need +|= printed.worst;
        return need;
    }
};

/// An integer type as the file writes it: `u128`, `i32`, `usize`.
const Int = struct {
    name: []const u8,
    bits: u16,
    signed: bool,

    fn parse(name: []const u8) ?Int {
        // The widest a usize or isize is on any target Zig builds for.
        if (std.mem.eql(u8, name, "usize")) return .{ .name = name, .bits = 64, .signed = false };
        if (std.mem.eql(u8, name, "isize")) return .{ .name = name, .bits = 64, .signed = true };
        if (name.len < 2 or (name[0] != 'u' and name[0] != 'i')) return null;
        // `u08` is not a type: Zig refuses the leading zero.
        if (name[1] == '0' and name.len > 2) return null;
        for (name[1..]) |c| if (!std.ascii.isDigit(c)) return null;
        const bits = std.fmt.parseInt(u16, name[1..], 10) catch return null;
        const signed = name[0] == 'i';
        if (signed and bits == 0) return null;
        return .{ .name = name, .bits = bits, .signed = signed };
    }

    /// The most bytes `{d}` prints a value of it in: the digits of its
    /// largest magnitude, 2^k - 1 unsigned or 2^k signed, and a sign for a
    /// signed one. 2^k - 1 has as many digits as 2^k, since no power of two
    /// above 1 is a power of ten.
    fn longest(int: Int) u64 {
        if (int.bits == 0) return 1;
        const k: f64 = @floatFromInt(if (int.signed) int.bits - 1 else int.bits);
        const digits: u64 = @trunc(@floor(k * @log10(2.0)) + 1);
        return digits + @intFromBool(int.signed);
    }
};

/// The float types whose longest printed form is known.
const Float = enum {
    f16,
    f32,
    f64,

    /// The most bytes `{d}` can print a value of this type in: the sign
    /// and digits of the largest, then a point and `precision` digits, or
    /// with no precision the smallest subnormal's shortest form, the
    /// longest of all. At least `width`. A precision near 2^64 is as long
    /// as 64 bits count.
    fn worst(float: Float, precision: ?Precision, width: u64) u64 {
        const whole: u64, const full: u64 = switch (float) {
            .f16 => .{ 6, 11 },
            .f32 => .{ 40, 48 },
            .f64 => .{ 310, 327 },
        };
        const p = precision orelse return @max(full, width);
        const need = switch (p) {
            // A precision given at run time is at least 0.
            .unknown => whole,
            .digits => |n| if (n == 0) whole else whole +| 1 +| n,
        };
        return @max(need, width);
    }

    /// The most bytes `{e}` can print a value of this type in.
    fn scientific(float: Float) u64 {
        return switch (float) {
            .f16 => 9,
            .f32 => 14,
            .f64 => 24,
        };
    }
};

const Precision = union(enum) { digits: u64, unknown };

/// The replacement fields of a format string, in order, with the argument
/// each prints: `{d}`, `{0d:>8.2}`, `{[name]d}` and so on.
pub const Placeholders = struct {
    format: []const u8,
    at: usize = 0,
    next_argument: usize = 0,
    /// The bytes of literal text passed so far: all of it once `next`
    /// returns null.
    literal: u64 = 0,

    pub const Placeholder = struct {
        /// As written, braces included.
        text: []const u8,
        /// Which argument it prints; null when it is named.
        argument: ?usize,
        /// The argument's name, `name` of `{[name]d}`.
        name: ?[]const u8 = null,
        /// What it prints the argument as, without a `?`: `d` of `{?d:>8}`.
        specifier: []const u8 = "",
        /// Printed in decimal if a float: `{}`, `{d}` or `{any}`.
        decimal: bool,
        /// `{?d}`: the argument is optional.
        optional: bool,
        width: u64,
        precision: ?Precision,
    };

    pub fn next(it: *Placeholders) ?Placeholder {
        const format = it.format;
        while (it.at < format.len) {
            const c = format[it.at];
            // `{{` and `}}` print one brace.
            const escaped = (c == '{' or c == '}') and it.at + 1 < format.len and format[it.at + 1] == c;
            if (escaped or c != '{') {
                it.literal += 1;
                it.at += if (escaped) 2 else 1;
                continue;
            }
            const close = std.mem.findScalarPos(u8, format, it.at, '}') orelse return null;
            const text = format[it.at .. close + 1];
            it.at = close + 1;
            return it.parse(text);
        }
        return null;
    }

    fn parse(it: *Placeholders, text: []const u8) Placeholder {
        var inner = text[1 .. text.len - 1];
        var placeholder: Placeholder = .{ .text = text, .argument = null, .decimal = false, .optional = false, .width = 0, .precision = null };
        // The argument: `[name]`, a position, or the next one.
        if (inner.len > 0 and inner[0] == '[') {
            const close = std.mem.findScalar(u8, inner, ']') orelse inner.len - 1;
            placeholder.name = inner[@min(1, close)..close];
            inner = inner[close + 1 ..];
        } else {
            var digits: usize = 0;
            while (digits < inner.len and std.ascii.isDigit(inner[digits])) digits += 1;
            if (digits > 0) {
                placeholder.argument = std.fmt.parseInt(usize, inner[0..digits], 10) catch null;
                inner = inner[digits..];
            } else {
                placeholder.argument = it.next_argument;
                it.next_argument += 1;
            }
        }
        const colon = std.mem.findScalar(u8, inner, ':') orelse inner.len;
        var specifier = inner[0..colon];
        if (std.mem.startsWith(u8, specifier, "?")) {
            placeholder.optional = true;
            specifier = specifier[1..];
        }
        placeholder.specifier = specifier;
        placeholder.decimal = specifier.len == 0 or std.mem.eql(u8, specifier, "d") or std.mem.eql(u8, specifier, "any");
        if (colon == inner.len) return placeholder;

        // The options: fill and alignment, width, precision.
        var options = inner[colon + 1 ..];
        if (options.len >= 2 and std.mem.findScalar(u8, "<^>", options[1]) != null) {
            options = options[2..];
        } else if (options.len >= 1 and std.mem.findScalar(u8, "<^>", options[0]) != null) {
            options = options[1..];
        }
        var digits: usize = 0;
        while (digits < options.len and std.ascii.isDigit(options[digits])) digits += 1;
        placeholder.width = std.fmt.parseInt(u64, options[0..digits], 10) catch 0;
        options = options[digits..];
        if (std.mem.startsWith(u8, options, "[")) options = options[(std.mem.findScalar(u8, options, ']') orelse options.len - 1) + 1 ..];
        if (std.mem.startsWith(u8, options, ".")) {
            const precision = options[1..];
            placeholder.precision = if (std.fmt.parseInt(u64, precision, 10)) |n| .{ .digits = n } else |_| .unknown;
        }
        return placeholder;
    }
};

/// Appends every node under `node`, not counting `node` itself.
fn descendants(arena: Allocator, tree: *const Ast, node: Node.Index, out: *std.ArrayList(Node.Index)) Allocator.Error!void {
    const start = out.items.len;
    try children.append(arena, tree, node, out);
    const end = out.items.len;
    for (start..end) |i| try descendants(arena, tree, out.items[i], out);
}

/// Whether `node` is a number literal, negated or not.
fn isLiteral(tree: *const Ast, node: Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .number_literal => true,
        .negation => isLiteral(tree, tree.nodeData(node).node),
        .grouped_expression => isLiteral(tree, tree.nodeData(node).node_and_token[0]),
        else => false,
    };
}

/// Whether `node` holds, anywhere in it, a call to one of `names`.
fn holdsCall(arena: Allocator, tree: *const Ast, node: Node.Index, names: []const []const u8) Allocator.Error!bool {
    if (callsOneOf(tree, node, names)) return true;
    var nodes: std.ArrayList(Node.Index) = .empty;
    try descendants(arena, tree, node, &nodes);
    for (nodes.items) |n| if (callsOneOf(tree, n, names)) return true;
    return false;
}

/// Whether `node` is a call to one of `names`: a builtin (`@min`), a
/// function by its last name (`clamp`, `std.math.clamp`), or the `%`
/// operator, named `%`.
fn callsOneOf(tree: *const Ast, node: Node.Index, names: []const []const u8) bool {
    const name = switch (tree.nodeTag(node)) {
        .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => tree.tokenSlice(tree.nodeMainToken(node)),
        .call_one, .call_one_comma, .call, .call_comma => name: {
            var buffer: [1]Node.Index = undefined;
            const callee = tree.fullCall(&buffer, node).?.ast.fn_expr;
            break :name switch (tree.nodeTag(callee)) {
                .identifier => tree.tokenSlice(tree.nodeMainToken(callee)),
                .field_access => tree.tokenSlice(tree.nodeData(callee).node_and_token[1]),
                else => "",
            };
        },
        .mod => "%",
        else => "",
    };
    for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col placeholder of type value: need > capacity`, in source order,
/// with `anytype` for a type the caller picks, and the whole line's need
/// after the number's own when the rest of the format adds to it
/// (`20, line 25 > 20`).
fn expectFits(source: [:0]const u8, expected: []const u8) !void {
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
        const loc = report.location(tree.source, finding.offset);
        const f = finding.detail.fit;
        try out.writer.print("{d}:{d} {s} of {s} {s}: {d}", .{ loc.line + 1, loc.column + 1, f.placeholder, f.number orelse "anytype", f.value, f.need });
        if (f.line != f.need) try out.writer.print(", line {d}", .{f.line});
        try out.writer.print(" > {d}\n", .{f.capacity});
    }
    try expect.findings(@src(), expected, out.written());
}

test "a float printed in full into a buffer too small for it (#35)" {
    try expectFits(
        \\const std = @import("std");
        \\const len = 32;
        \\const Params = struct { percent: f64 };
        \\const Cell = union(enum) { number: f64, text: []const u8 };
        \\const Gauge = struct { value: f32, buf: [16]u8 };
        \\fn param(v: f64) usize { var buf: [48]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable).len; }
        \\fn precision(p: Params) usize { var buf: [48]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d:.2}", .{p.percent}) catch unreachable).len; }
        \\fn prong(c: Cell) usize { switch (c) { .number => |v| { var buf: [32]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable).len; }, .text => |t| return t.len } }
        \\fn loop(vs: []const f64) usize { var n: usize = 0; for (vs) |v| { var buf: [len]u8 = undefined; n += (std.fmt.bufPrint(&buf, "{}", .{v}) catch unreachable).len; } return n; }
        \\fn floor(v: f64) usize { var buf: [std.fmt.float.min_buffer_size]u8 = undefined; return (std.fmt.bufPrint(&buf, "{any}", .{v}) catch unreachable).len; }
        \\fn field(g: *Gauge) usize { return (std.fmt.bufPrint(&g.buf, "{d}", .{g.value}) catch unreachable).len; }
        \\fn second(s: []const u8, v: f32) usize { var buf: [40]u8 = undefined; return (std.fmt.bufPrint(&buf, "{s}={d}", .{ s, v }) catch unreachable).len; }
        \\fn optional(v: ?f64) usize { var buf: [64]u8 = undefined; return (std.fmt.bufPrint(&buf, "{?d}", .{v}) catch unreachable).len; }
        \\fn sentinel(v: f16) usize { var buf: [11]u8 = undefined; return (std.fmt.bufPrintSentinel(&buf, "{d}", .{v}, 0) catch unreachable).len; }
        \\fn width(buf: *[20]u8, v: f16) usize { return (std.fmt.bufPrint(buf, "{d:>30}", .{v}) catch unreachable).len; }
        \\fn mem(v: f64) usize { var buf: [32]u8 = undefined; return (std.mem.print(&buf, "{d}", .{v}) catch unreachable).len; }
        \\fn memSentinel(v: f32) usize { var buf: [48]u8 = undefined; return (std.mem.printSentinel(&buf, "{d}", .{v}, 0) catch unreachable).len; }
    ,
        \\6:95 {d} of f64 v: 327 > 48
        \\7:105 {d:.2} of f64 p.percent: 313 > 48
        \\8:126 {d} of f64 v: 327 > 32
        \\9:134 {} of f64 v: 327 > 32
        \\10:124 {any} of f64 v: 327 > 53
        \\11:71 {d} of f32 g.value: 48 > 16
        \\12:119 {d} of f32 v: 48, line 49 > 40
        \\13:100 {?d} of f64 v: 327 > 64
        \\14:106 {d} of f16 v: 11 > 10
        \\15:83 {d:>30} of f16 v: 30 > 20
        \\16:90 {d} of f64 v: 327 > 32
        \\17:106 {d} of f32 v: 48 > 47
        \\
    );
}

test "a width or a precision near 2^64, which only hostile code writes (#460)" {
    try expectFits(
        \\const std = @import("std");
        \\fn precision(v: f64) void { var buf: [48]u8 = undefined; _ = std.fmt.bufPrint(&buf, "{d:.18446744073709551615}", .{v}) catch unreachable; }
        \\fn widths(v: u64, w: u64) void { var buf: [48]u8 = undefined; _ = std.fmt.bufPrint(&buf, "{d:18446744073709551615}{d}", .{ v, w }) catch unreachable; }
        \\fn past(v: u64) void { var buf: [48]u8 = undefined; _ = std.fmt.bufPrint(&buf, "{d:18446744073709551616}", .{v}) catch unreachable; }
    ,
        \\2:116 {d:.18446744073709551615} of f64 v: 18446744073709551615 > 48
        \\3:124 {d:18446744073709551615} of u64 v: 18446744073709551615 > 48
        \\
    );
}

test "bounded, big enough, handled, or not a float the file types: not reported" {
    try expectFits(
        \\const std = @import("std");
        \\fn big(v: f64) usize { var buf: [327]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable).len; }
        \\fn sci(v: f64) usize { var buf: [24]u8 = undefined; return (std.fmt.bufPrint(&buf, "{e}", .{v}) catch unreachable).len; }
        \\fn handled(v: f64) usize { var buf: [48]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{v}) catch "?").len; }
        \\fn returned(v: f64) !usize { var buf: [48]u8 = undefined; return (try std.fmt.bufPrint(&buf, "{d}", .{v})).len; }
        \\fn integer(n: u64) usize { var buf: [20]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable).len; }
        \\fn compared(x: f64) usize { var buf: [64]u8 = undefined; const size = @abs(x); if (size >= 1e21) return 0; return (std.fmt.bufPrint(&buf, "{d}", .{x}) catch unreachable).len; }
        \\fn clamped(v: f64) usize { const c: f64 = std.math.clamp(v, -1e9, 1e9); var buf: [32]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d:.2}", .{c}) catch unreachable).len; }
        \\fn fromInt(n: u32) usize { const v: f64 = @floatFromInt(n); var buf: [32]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable).len; }
        \\fn literal() usize { const v: f64 = 1.5; var buf: [8]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable).len; }
        \\fn slice(buf: []u8, v: f64) usize { return (std.fmt.bufPrint(buf, "{d}", .{v}) catch unreachable).len; }
        \\fn named(v: f64) usize { var buf: [32]u8 = undefined; return (std.fmt.bufPrint(&buf, "{[v]d}", .{ .v = v }) catch unreachable).len; }
        \\fn wide(v: f80) usize { var buf: [32]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable).len; }
        \\fn bufPrint(buf: []u8, comptime f: []const u8, args: anytype) ![]u8 { _ = f; _ = args; return buf; }
        \\fn own(v: f64) usize { var buf: [8]u8 = undefined; return (bufPrint(&buf, "{d}", .{v}) catch unreachable).len; }
        \\fn writer(w: *std.Io.Writer, v: f64) void { w.print("{d}", .{v}) catch unreachable; }
        \\fn debug(v: f64) void { std.debug.print("{d}", .{v}); }
    , "");
}

test "an integer wider than the buffer, or of a type the caller picks (#128)" {
    try expectFits(
        \\const std = @import("std");
        \\const User = struct { id: u128 };
        \\pub fn key(user: anytype, buf: *[24]u8) []const u8 { return std.fmt.bufPrint(buf, "u{d}", .{user.id}) catch unreachable; }
        \\pub fn whole(v: anytype) usize { var buf: [32]u8 = undefined; return (std.fmt.bufPrint(&buf, "{}", .{v}) catch unreachable).len; }
        \\pub fn tuple(args: anytype) usize { var buf: [16]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{args.@"0"}) catch unreachable).len; }
        \\pub fn chosenWidth(v: anytype) usize { var buf: [48]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d:>50}", .{v}) catch unreachable).len; }
        \\pub fn current(ctx: anytype) usize { if (ctx.user) |u| { var buf: [24]u8 = undefined; return (std.fmt.bufPrint(&buf, "u{d}", .{u.id}) catch unreachable).len; } return 0; }
        \\pub fn each(ids: anytype) void { for (ids) |id| { var buf: [24]u8 = undefined; _ = std.fmt.bufPrint(&buf, "{d}", .{id}) catch unreachable; } }
        \\pub fn untypedLocal(user: anytype) usize { const id = user.id; var buf: [8]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{id}) catch unreachable).len; }
        \\pub fn call(ctx: anytype) usize { var buf: [24]u8 = undefined; return keyOf(ctx.*, &buf).len; }
        \\fn keyOf(ctx: anytype, buf: *[24]u8) []const u8 { return std.fmt.bufPrint(buf, "u{d}", .{ctx.id}) catch unreachable; }
        \\pub const show = shown;
        \\fn shown(v: anytype) usize { var buf: [24]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable).len; }
        \\const Box = struct { fn put(b: *Box, v: anytype) usize { _ = b; var buf: [24]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable).len; } pub fn putAll(b: *Box, x: anytype) usize { return b.put(x); } };
        \\fn wide(id: u128) usize { var buf: [24]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{id}) catch unreachable).len; }
        \\fn signed(n: i64) usize { var buf: [19]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable).len; }
        \\fn size(n: usize) usize { var buf: [16]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable).len; }
        \\fn field(u: User) usize { var buf: [32]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{u.id}) catch unreachable).len; }
        \\fn optional(n: ?u8) usize { var buf: [3]u8 = undefined; return (std.fmt.bufPrint(&buf, "{?d}", .{n}) catch unreachable).len; }
        \\fn padded(n: u8) usize { var buf: [4]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d:>8}", .{n}) catch unreachable).len; }
        \\fn huge(n: u256) usize { var buf: [64]u8 = undefined; return (std.mem.print(&buf, "{d}", .{n}) catch unreachable).len; }
    ,
        \\3:93 {d} of anytype user.id: 40, line 41 > 24
        \\4:102 {} of anytype v: 40 > 32
        \\5:106 {d} of anytype args.@"0": 40 > 16
        \\6:113 {d:>50} of anytype v: 50 > 48
        \\7:128 {d} of anytype u.id: 40, line 41 > 24
        \\8:116 {d} of anytype id: 40 > 24
        \\9:132 {d} of anytype id: 40 > 8
        \\11:90 {d} of anytype ctx.id: 40, line 41 > 24
        \\13:99 {d} of anytype v: 40 > 24
        \\14:134 {d} of anytype v: 40 > 24
        \\15:96 {d} of u128 id: 39 > 24
        \\16:96 {d} of i64 n: 20 > 19
        \\17:96 {d} of usize n: 20 > 16
        \\18:96 {d} of u128 u.id: 39 > 32
        \\19:98 {?d} of u8 n: 4 > 3
        \\20:97 {d:>8} of u8 n: 8 > 4
        \\21:92 {d} of u256 n: 78 > 64
        \\
    );
}

test "a number that fits alone, but not with the rest of the format (#149)" {
    try expectFits(
        \\const std = @import("std");
        \\pub fn key(buf: *[20]u8, id: u64) []const u8 { return std.fmt.bufPrint(buf, "user-{d}", .{id}) catch unreachable; }
        \\pub fn pair(buf: *[24]u8, a: u64, b: u64) []const u8 { return std.fmt.bufPrint(buf, "{d}-{d}", .{ a, b }) catch unreachable; }
        \\fn index(i: usize) usize { var buf: [8]u8 = undefined; return (std.fmt.bufPrint(&buf, "a{d}", .{i}) catch unreachable).len; }
        \\fn wider(a: u8, b: u64) usize { var buf: [21]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}{d}", .{ a, b }) catch unreachable).len; }
        \\fn both(x: f64, y: f64) usize { var buf: [400]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d},{d}", .{ x, y }) catch unreachable).len; }
        \\fn braces(n: u64) usize { var buf: [21]u8 = undefined; return (std.fmt.bufPrint(&buf, "{{{d}}}", .{n}) catch unreachable).len; }
        \\fn sentinel(n: u32) usize { var buf: [11]u8 = undefined; return (std.fmt.bufPrintSentinel(&buf, "#{d}", .{n}, 0) catch unreachable).len; }
    ,
        \\2:91 {d} of u64 id: 20, line 25 > 20
        \\3:99 {d} of u64 a: 20, line 41 > 24
        \\4:97 {d} of usize i: 20, line 21 > 8
        \\5:109 {d} of u64 b: 20, line 23 > 21
        \\6:108 {d} of f64 x: 327, line 655 > 400
        \\7:100 {d} of u64 n: 20, line 22 > 21
        \\8:107 {d} of u32 n: 10, line 11 > 10
        \\
    );
}

test "the rest of the format fits too, or counts nothing fit cannot size: not reported" {
    try expectFits(
        \\const std = @import("std");
        \\fn exact(id: u64) usize { var buf: [25]u8 = undefined; return (std.fmt.bufPrint(&buf, "user-{d}", .{id}) catch unreachable).len; }
        \\fn braces(n: u64) usize { var buf: [22]u8 = undefined; return (std.fmt.bufPrint(&buf, "{{{d}}}", .{n}) catch unreachable).len; }
        \\fn label(s: []const u8, n: u64) usize { var buf: [21]u8 = undefined; return (std.fmt.bufPrint(&buf, "{s}:{d}", .{ s, n }) catch unreachable).len; }
        \\fn hex(a: u64, b: u64) usize { var buf: [21]u8 = undefined; return (std.fmt.bufPrint(&buf, "{x}-{d}", .{ a, b }) catch unreachable).len; }
        \\fn boundedPair(a: u64, b: u64) usize { if (a > 9) return 0; var buf: [21]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}-{d}", .{ a, b }) catch unreachable).len; }
        \\fn allBounded(a: u64) usize { if (a > 99) return 0; var buf: [4]u8 = undefined; return (std.fmt.bufPrint(&buf, "id{d}", .{a}) catch unreachable).len; }
        \\fn words() usize { var buf: [4]u8 = undefined; return (std.fmt.bufPrint(&buf, "too long", .{}) catch unreachable).len; }
        \\fn modulo(ms: i64, buf: *[8]u8) []const u8 { const millis: u64 = @intCast(@divFloor(@mod(ms, 1000), 10)); return std.fmt.bufPrint(buf, "t+{d}ms", .{millis}) catch unreachable; }
        \\fn rem(n: i64) usize { const r: i64 = @rem(n, 60); var buf: [4]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}s", .{r}) catch unreachable).len; }
        \\fn percent(n: u64) usize { const r: u64 = n % 100; var buf: [4]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}%", .{r}) catch unreachable).len; }
    , "");
}

test "an integer that fits, bounded, or of a type neither the file nor the caller picks: not reported" {
    try expectFits(
        \\const std = @import("std");
        \\fn fits(id: u128) usize { var buf: [39]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{id}) catch unreachable).len; }
        \\fn small(n: u32) usize { var buf: [10]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable).len; }
        \\pub fn roomy(user: anytype) usize { var buf: [41]u8 = undefined; return (std.fmt.bufPrint(&buf, "u{d}", .{user.id}) catch unreachable).len - 1; }
        \\fn compared(n: u64) usize { if (n > 9999) return 0; var buf: [4]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable).len; }
        \\pub fn hex(user: anytype) usize { var buf: [24]u8 = undefined; return (std.fmt.bufPrint(&buf, "{x}", .{user.id}) catch unreachable).len; }
        \\pub fn handled(user: anytype) usize { var buf: [24]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{user.id}) catch "?").len; }
        \\pub fn generic(comptime T: type, v: T) usize { var buf: [8]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable).len; }
        \\const other = @import("other.zig");
        \\pub fn typedLocal(ctx: anytype) usize { const u: other.User = ctx.user; var buf: [8]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{u.id}) catch unreachable).len; }
        \\pub fn imported(u: other.User) usize { var buf: [8]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{u.id}) catch unreachable).len; }
        \\fn notAnInt(v: u8x) usize { var buf: [1]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable).len; }
        \\const u8x = u16;
        \\fn writeInt(n: anytype) usize { var buf: [24]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{n}) catch unreachable).len; }
        \\pub fn writeCount(count: u64) usize { return writeInt(count); }
        \\pub fn writeEach(v: ?i64, ns: []const u32) usize { var total: usize = 0; for (ns) |n| total += writeInt(n); if (v) |n| total += writeInt(n); return total; }
        \\pub fn writeSelf(ctx: anytype) usize { return ctx.writeInt(ctx.big); }
        \\const Other = struct { fn writeInt(n: anytype) usize { return n; } };
        \\pub fn other(x: anytype) usize { return Other.writeInt(x); }
        \\fn unused(v: anytype) usize { var buf: [8]u8 = undefined; return (std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable).len; }
    , "");
}

test "bounded by a container's constant, a mask, a shift or a switch's range (#485)" {
    try expectFits(
        \\const std = @import("std");
        \\const port: u16 = 80;
        \\const cold: f64 = -40;
        \\const Limits = struct { const most: u32 = 99; fn show() void { var buf: [2]u8 = undefined; _ = std.fmt.bufPrint(&buf, "{d}", .{most}) catch unreachable; } };
        \\fn constant() void { var buf: [4]u8 = undefined; _ = std.fmt.bufPrint(&buf, "{d}", .{port}) catch unreachable; _ = std.fmt.bufPrint(&buf, "{d}", .{(cold)}) catch unreachable; }
        \\fn masked(x: u32) void { var buf: [3]u8 = undefined; const low: u32 = x & 0xff; _ = std.fmt.bufPrint(&buf, "{d}", .{low}) catch unreachable; }
        \\fn shifted(x: u32) void { var buf: [3]u8 = undefined; const top: u32 = (x >> 24); _ = std.fmt.bufPrint(&buf, "{d}", .{top}) catch unreachable; }
        \\fn both(x: u64) void { var buf: [3]u8 = undefined; const mid: u64 = @as(u64, @intCast(x >> 8 & 0xf)) + 1; _ = std.fmt.bufPrint(&buf, "{d}", .{mid}) catch unreachable; }
        \\fn ranged(x: u32) void { var buf: [2]u8 = undefined; switch (x) { 0...99 => _ = std.fmt.bufPrint(&buf, "{d}", .{x}) catch unreachable, else => {} } }
        \\fn listed(p: P) void { var buf: [2]u8 = undefined; switch (p.kind) { 7, 8 => { if (p.on) _ = std.fmt.bufPrint(&buf, "{d}", .{p.kind}) catch unreachable; }, else => {} } }
        \\const P = struct { kind: u32, on: bool };
    , "");
}

test "not bounded so: a constant made at run time, a masked index, a switch's else or another value (#485)" {
    try expectFits(
        \\const std = @import("std");
        \\const table: [256]u32 = undefined;
        \\const start: u32 = now();
        \\var port: u16 = 80;
        \\fn constant() void { var buf: [4]u8 = undefined; _ = std.fmt.bufPrint(&buf, "{d}", .{start}) catch unreachable; _ = std.fmt.bufPrint(&buf, "{d}", .{port}) catch unreachable; }
        \\fn index(x: u32) void { var buf: [3]u8 = undefined; const v: u32 = table[x & 0xff]; _ = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable; }
        \\fn sum(x: u32, y: u32) void { var buf: [3]u8 = undefined; const v: u32 = (x & 0xff) + y; _ = std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable; }
        \\fn rest(x: u32) void { var buf: [2]u8 = undefined; switch (x) { 0...99 => {}, else => _ = std.fmt.bufPrint(&buf, "{d}", .{x}) catch unreachable } }
        \\fn other(x: u32, y: u32) void { var buf: [2]u8 = undefined; switch (y) { 0...99 => _ = std.fmt.bufPrint(&buf, "{d}", .{x}) catch unreachable, else => {} } }
    ,
        \\5:86 {d} of u32 start: 10 > 4
        \\5:149 {d} of u16 port: 5 > 4
        \\6:121 {d} of u32 v: 10 > 3
        \\7:126 {d} of u32 v: 10 > 3
        \\8:123 {d} of u32 x: 10 > 2
        \\9:120 {d} of u32 x: 10 > 2
        \\
    );
}

test "who picks an anytype's type: asked once for each parameter, however they call one another (#462)" {
    try expectFits(
        \\const std = @import("std");
        \\fn itself(x: anytype) void { var buf: [8]u8 = undefined; _ = std.fmt.bufPrint(&buf, "{d}", .{x}) catch unreachable; itself(x); itself(x); itself(x); itself(x); itself(x); itself(x); itself(x); itself(x); itself(x); itself(x); }
        \\fn even(x: anytype, n: u8) void { var buf: [8]u8 = undefined; _ = std.fmt.bufPrint(&buf, "{d}", .{x}) catch unreachable; if (n > 0) odd(n - 1, x); }
        \\fn odd(n: u8, x: anytype) void { if (n > 0) even(x, n - 1); }
        \\fn start() void { even(@as(u8, 1), 4); itself(@as(u8, 1)); }
        \\pub fn walk(x: anytype) void { a1(x); }
        \\fn a1(x: anytype) void { a2(x); }
        \\fn a2(x: anytype) void { a3(x); }
        \\fn a3(x: anytype) void { a4(x); a1(x); }
        \\fn a4(x: anytype) void { a5(x); }
        \\fn a5(x: anytype) void { a6(x); }
        \\fn a6(x: anytype) void { a7(x); }
        \\fn a7(x: anytype) void { a8(x); }
        \\fn a8(x: anytype) void { a9(x); }
        \\fn a9(x: anytype) void { var buf: [8]u8 = undefined; _ = std.fmt.bufPrint(&buf, "{d}", .{x}) catch unreachable; }
        \\fn shown(x: anytype) void { var buf: [8]u8 = undefined; _ = std.fmt.bufPrint(&buf, "{d}", .{x}) catch unreachable; }
        \\const S = struct { fn show(s: S, x: anytype) void { _ = s; shown(x); } };
        \\pub fn method(s: S, x: anytype) void { s.show(x); }
        \\fn named(x: anytype) void { var buf: [3]u8 = undefined; _ = std.fmt.bufPrint(&buf, "{d}", .{x}) catch unreachable; }
        \\pub fn byte(x: u8, s: S) void { named(x); _ = s.named; }
    ,
        \\15:90 {d} of anytype x: 40 > 8
        \\16:93 {d} of anytype x: 40 > 8
        \\
    );
}

test "Int.longest is the most std.fmt prints" {
    inline for (.{ 1, 2, 7, 8, 10, 16, 31, 32, 33, 63, 64, 65, 100, 127, 128, 129, 200, 255, 256, 1000 }) |bits| {
        var buf: [400]u8 = undefined;
        const U = @Int(.unsigned, bits);
        const I = @Int(.signed, bits);
        const unsigned = (try std.mem.print(&buf, "{d}", .{std.math.maxInt(U)})).len;
        const signed = (try std.mem.print(&buf, "{d}", .{@as(I, std.math.minInt(I))})).len;
        try std.testing.expectEqual(unsigned, Int.parse(@typeName(U)).?.longest());
        try std.testing.expectEqual(signed, Int.parse(@typeName(I)).?.longest());
    }
    try std.testing.expectEqual(1, Int.parse("u0").?.longest());
    try std.testing.expectEqual(20, Int.parse("usize").?.longest());
    try std.testing.expectEqual(20, Int.parse("isize").?.longest());
    for ([_][]const u8{ "u", "i", "i0", "u08", "u1_0", "f64", "uint", "u65536" }) |name| try std.testing.expectEqual(null, Int.parse(name));
}

test "placeholders: arguments, specifiers and options" {
    var it: Placeholders = .{ .format = "a {{b}} {d} {s:>8} {1d:.3} {[n]d} {?d:0<12.[p]} {t} {[} {[" };
    const want = [_]Placeholders.Placeholder{
        .{ .text = "{d}", .argument = 0, .specifier = "d", .decimal = true, .optional = false, .width = 0, .precision = null },
        .{ .text = "{s:>8}", .argument = 1, .specifier = "s", .decimal = false, .optional = false, .width = 8, .precision = null },
        .{ .text = "{1d:.3}", .argument = 1, .specifier = "d", .decimal = true, .optional = false, .width = 0, .precision = .{ .digits = 3 } },
        .{ .text = "{[n]d}", .argument = null, .name = "n", .specifier = "d", .decimal = true, .optional = false, .width = 0, .precision = null },
        .{ .text = "{?d:0<12.[p]}", .argument = 2, .specifier = "d", .decimal = true, .optional = true, .width = 12, .precision = .unknown },
        .{ .text = "{t}", .argument = 3, .specifier = "t", .decimal = false, .optional = false, .width = 0, .precision = null },
        // Not a format std takes, but any string can be read as one.
        .{ .text = "{[}", .argument = null, .name = "", .specifier = "", .decimal = true, .optional = false, .width = 0, .precision = null },
    };
    for (want) |w| try std.testing.expectEqualDeep(w, it.next().?);
    try std.testing.expectEqual(null, it.next());
}

test "placeholders: the literal text is what std.fmt prints besides the arguments" {
    inline for (.{
        .{ "{d}", .{0} },
        .{ "user-{d}", .{0} },
        .{ "{{{d}}}", .{0} },
        .{ "{d}-{d}", .{ 0, 0 } },
        .{ "a {{b}} {d}}}c", .{0} },
        .{ "none", .{} },
    }) |case| {
        var buf: [64]u8 = undefined;
        // Each argument, a 0, prints one byte.
        const printed = try std.mem.print(&buf, case[0], case[1]);
        var it: Placeholders = .{ .format = case[0] };
        while (it.next()) |_| {}
        try std.testing.expectEqual(printed.len - case[1].len, it.literal);
    }
}

test "Float.worst and Float.scientific are the most std.fmt prints" {
    const m = std.math;
    inline for (.{ f16, f32, f64 }, .{ Float.f16, Float.f32, Float.f64 }) |T, float| {
        var buf: [400]u8 = undefined;
        var full: usize = 0;
        var whole: usize = 0;
        var two: usize = 0;
        var scientific: usize = 0;
        for ([_]T{ m.floatMax(T), -m.floatMax(T), -m.floatMax(T) / 3, m.floatTrueMin(T), -m.floatTrueMin(T), -m.floatTrueMin(T) * 3, -m.floatMin(T) }) |v| {
            full = @max(full, (try std.mem.print(&buf, "{d}", .{v})).len);
            whole = @max(whole, (try std.mem.print(&buf, "{d:.0}", .{v})).len);
            two = @max(two, (try std.mem.print(&buf, "{d:.2}", .{v})).len);
            scientific = @max(scientific, (try std.mem.print(&buf, "{e}", .{v})).len);
        }
        try std.testing.expectEqual(full, float.worst(null, 0));
        try std.testing.expectEqual(whole, float.worst(.{ .digits = 0 }, 0));
        try std.testing.expectEqual(two, float.worst(.{ .digits = 2 }, 0));
        try std.testing.expectEqual(scientific, float.scientific());
    }
}
