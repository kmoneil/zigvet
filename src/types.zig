//! What one file's syntax shows about types: the structs and unions it
//! declares, found by name through the containers around where a type is
//! written (`Id`, `Self`, an alias, `@This()`), their fields and functions,
//! what a pointer, array or slice type holds, and the type a name or a field
//! reached from one is declared with. Never across files: a type from
//! another file, or one a function returns, is not known.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");

pub const Types = struct {
    tree: *const Ast,
    /// Every node's parent, for the containers around a type's name.
    parents: []const Node.OptionalIndex,
    /// What the file's blocks and containers declare, by name, for
    /// `member` and `localBefore`. Null in a value made from `parents`
    /// alone, which reads the block or the container from the top.
    names: ?*Names = null,

    pub fn init(arena: Allocator, tree: *const Ast) Allocator.Error!Types {
        return .{ .tree = tree, .parents = try parentsOf(arena, tree), .names = try Names.create(arena, tree) };
    }

    /// The member `name` of `container`, of `kind`: the first so named, as
    /// `memberDecl`, `memberFn` and a field's scan find it.
    pub fn member(t: Types, container: Node.Index, kind: Kind, name: []const u8) ?Node.Index {
        if (t.names) |names| return names.find(t, container, kind, name);
        return switch (kind) {
            .variable => memberDecl(t.tree, container, name),
            .function => memberFn(t.tree, container, name),
            .field => memberField(t.tree, container, name),
        };
    }

    /// The type `container`'s field `name` is declared with.
    pub fn fieldTypeOf(t: Types, container: Node.Index, name: []const u8) ?Node.Index {
        return t.tree.fullContainerField(t.member(container, .field, name) orelse return null).?.ast.type_expr.unwrap();
    }

    /// The struct or union that `type_expr` names, when the file declares
    /// it: a name declared in a container around where it is written
    /// (`Id`, `Self`), possibly through another name, or `@This()`. Null for
    /// anything else, such as a type from another file.
    pub fn containerOf(t: Types, type_expr: Node.Index, depth: u8) ?Node.Index {
        const tree = t.tree;
        if (depth > 4) return null;
        switch (tree.nodeTag(type_expr)) {
            .grouped_expression => return t.containerOf(tree.nodeData(type_expr).node_and_token[0], depth),
            .builtin_call_two, .builtin_call_two_comma => {
                if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(type_expr)), "@This")) return null;
                return t.enclosingContainer(type_expr);
            },
            .identifier => {
                const name = tree.tokenSlice(tree.nodeMainToken(type_expr));
                var around = t.enclosingContainer(type_expr);
                while (around) |container| : (around = t.enclosingContainer(container)) {
                    const decl = t.member(container, .variable, name) orelse continue;
                    const value = tree.fullVarDecl(decl).?.ast.init_node.unwrap() orelse return null;
                    var buffer: [2]Node.Index = undefined;
                    if (tree.fullContainerDecl(&buffer, value) != null) return value;
                    return t.containerOf(value, depth + 1);
                }
                return null;
            },
            else => return null,
        }
    }

    /// The innermost container around `node`: a struct, union, enum or
    /// opaque, or the file.
    pub fn enclosingContainer(t: Types, node: Node.Index) ?Node.Index {
        var up = t.parents[@backingInt(node)].unwrap();
        while (up) |parent| : (up = t.parents[@backingInt(parent)].unwrap()) {
            var buffer: [2]Node.Index = undefined;
            if (t.tree.fullContainerDecl(&buffer, parent) != null) return parent;
        }
        return null;
    }

    /// The function `name` declared in a container around `node`.
    pub fn declaredFn(t: Types, node: Node.Index, name: []const u8) ?Node.Index {
        var around = t.enclosingContainer(node);
        while (around) |container| : (around = t.enclosingContainer(container)) {
            if (t.member(container, .function, name)) |fn_decl| return fn_decl;
        }
        return null;
    }

    /// The file's own function a call's `fn_expr` names, and 1 when it is
    /// called as a method, whose receiver is its first argument, else 0:
    /// by name (`keep(b)`), through its type (`Store.keep(s, b)`), or as a
    /// method of a binding whose type the file declares (`self.keep(b)`).
    pub fn callee(t: Types, fn_expr: Node.Index) ?struct { Node.Index, usize } {
        const tree = t.tree;
        switch (tree.nodeTag(fn_expr)) {
            .identifier => {
                const fn_decl = t.declaredFn(fn_expr, tree.tokenSlice(tree.nodeMainToken(fn_expr))) orelse return null;
                return .{ fn_decl, 0 };
            },
            .field_access => {
                const receiver, const name_token = tree.nodeData(fn_expr).node_and_token;
                const name = tree.tokenSlice(name_token);
                // `Store.keep(s, b)`, through the type.
                if (t.containerOf(receiver, 0)) |container| {
                    return .{ t.member(container, .function, name) orelse return null, 0 };
                }
                if (t.typeOf(receiver, 0)) |of| {
                    const container = t.containerOf(pointee(tree, of) orelse of, 0) orelse return null;
                    return .{ t.member(container, .function, name) orelse return null, 1 };
                }
                return t.untypedLocal(receiver, name);
            },
            else => return null,
        }
    }

    /// The function `name` called through `receiver`, a local with no
    /// type written: one that names a type (`const S = struct { ... };`),
    /// called through it, or a value of the type the call that made it
    /// gives, called as a method.
    fn untypedLocal(t: Types, receiver: Node.Index, name: []const u8) ?struct { Node.Index, usize } {
        const tree = t.tree;
        if (tree.nodeTag(receiver) != .identifier) return null;
        const value = t.localInit(receiver) orelse return null;
        var buffer: [2]Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, value) != null) return .{ t.member(value, .function, name) orelse return null, 0 };
        const container = t.madeType(value) orelse return null;
        return .{ t.member(container, .function, name) orelse return null, 1 };
    }

    /// The struct or union of the file whose value, or a pointer to one,
    /// the call `value` makes, through a `try` or a `catch`: `T` of
    /// `gpa.create(T)`, or what a function of the file is declared to
    /// return (`T.init(...)`, `Store.open(...)`, with `!T` or `!*T`).
    pub fn madeType(t: Types, value: Node.Index) ?Node.Index {
        const tree = t.tree;
        const made = switch (tree.nodeTag(value)) {
            .@"try" => tree.nodeData(value).node,
            .@"catch" => tree.nodeData(value).node_and_node[0],
            else => value,
        };
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, made) orelse return null;
        if (tree.nodeTag(call.ast.fn_expr) == .field_access and call.ast.params.len == 1 and
            std.mem.eql(u8, tree.tokenSlice(tree.nodeData(call.ast.fn_expr).node_and_token[1]), "create"))
        {
            if (t.containerOf(call.ast.params[0], 0)) |container| return container;
        }
        const fn_decl = (t.callee(call.ast.fn_expr) orelse return null)[0];
        const type_expr = returned(tree, fn_decl) orelse return null;
        return t.containerOf(pointee(tree, type_expr) orelse type_expr, 0);
    }

    /// The type of `node` as the file writes it: a binding's, or a field's
    /// reached from one through structs the file declares.
    pub fn typeOf(t: Types, node: Node.Index, depth: u8) ?Node.Index {
        const tree = t.tree;
        if (depth > 8) return null;
        switch (tree.nodeTag(node)) {
            .grouped_expression => return t.typeOf(tree.nodeData(node).node_and_token[0], depth + 1),
            .identifier => return t.bindingType(node, depth),
            .field_access => {
                const lhs, const field = tree.nodeData(node).node_and_token;
                const outer = t.typeOf(lhs, depth + 1) orelse return null;
                const container = t.containerOf(pointee(tree, outer) orelse outer, 0) orelse return null;
                return t.fieldTypeOf(container, tree.tokenSlice(field));
            },
            else => return null,
        }
    }

    /// The type the file writes for what `use`, an identifier, names: found
    /// by walking out from it, as Zig allows no shadowing. A local's
    /// annotation, or with none the type its initializer writes
    /// (`const img = Image{ ... };`) or copies (`var reply = last;`), a
    /// parameter's type, a container-level variable's annotation, or what a
    /// capture is taken from: an element of a `for` loop's input, the
    /// payload of an `if` or `while` on an optional or error union, or a
    /// union's field for a `switch` prong on one tag.
    pub fn bindingType(t: Types, use: Node.Index, depth: u8) ?Node.Index {
        const tree = t.tree;
        const name = tree.tokenSlice(tree.nodeMainToken(use));
        var child = use;
        var up = t.parents[@backingInt(use)].unwrap();
        while (up) |parent| : ({
            child = parent;
            up = t.parents[@backingInt(parent)].unwrap();
        }) {
            switch (tree.nodeTag(parent)) {
                .block, .block_semicolon, .block_two, .block_two_semicolon => {
                    if (t.localBefore(parent, child, name)) |decl| return decl.ast.type_node.unwrap() orelse t.initType(decl, depth);
                },
                .for_simple, .@"for" => {
                    const full = tree.fullFor(parent).?;
                    if (child != full.ast.then_expr) continue;
                    const index = captureIndex(tree, full.payload_token, name) orelse continue;
                    if (index >= full.ast.inputs.len) return null;
                    return t.elementType(full.ast.inputs[index], depth);
                },
                .if_simple, .@"if" => {
                    const full = tree.fullIf(parent).?;
                    if (child != full.ast.then_expr) continue;
                    if (captureIndex(tree, full.payload_token orelse continue, name) != 0) continue;
                    return payload(tree, t.typeOf(full.ast.cond_expr, depth + 1) orelse return null);
                },
                .while_simple, .while_cont, .@"while" => {
                    const full = tree.fullWhile(parent).?;
                    if (child != full.ast.then_expr) continue;
                    if (captureIndex(tree, full.payload_token orelse continue, name) != 0) continue;
                    return payload(tree, t.typeOf(full.ast.cond_expr, depth + 1) orelse return null);
                },
                .switch_case_one, .switch_case => {
                    const case = tree.fullSwitchCase(parent).?;
                    if (captureIndex(tree, case.payload_token orelse continue, name) != 0) continue;
                    // One prong per tag: `.number => |v|`.
                    if (case.ast.values.len != 1 or tree.nodeTag(case.ast.values[0]) != .enum_literal) return null;
                    const switch_node = t.parents[@backingInt(parent)].unwrap() orelse return null;
                    const condition = tree.fullSwitch(switch_node).?.ast.condition;
                    const of = t.typeOf(condition, depth + 1) orelse return null;
                    const container = t.containerOf(pointee(tree, of) orelse of, 0) orelse return null;
                    return t.fieldTypeOf(container, tree.tokenSlice(tree.nodeMainToken(case.ast.values[0])));
                },
                .fn_decl => {
                    var buffer: [1]Node.Index = undefined;
                    const proto = tree.fullFnProto(&buffer, tree.nodeData(parent).node_and_node[0]).?;
                    var params = proto.iterate(tree);
                    while (params.next()) |param| {
                        const name_token = param.name_token orelse continue;
                        if (std.mem.eql(u8, tree.tokenSlice(name_token), name)) return param.type_expr;
                    }
                    return t.containerVariable(parent, name);
                },
                .test_decl => return t.containerVariable(parent, name),
                else => {},
            }
        }
        return null;
    }

    /// The type of what `use`, an identifier, points at when it names a
    /// `for` loop's capture by pointer: `u32` for `h` of
    /// `for (histogram) |*h|` with `histogram: *[256]u32`, an element of
    /// the loop's input. `bindingType` leaves such a capture out, as no
    /// type the file writes is the pointer's.
    pub fn pointedElement(t: Types, use: Node.Index, depth: u8) ?Node.Index {
        const tree = t.tree;
        const name = tree.tokenSlice(tree.nodeMainToken(use));
        var child = use;
        var up = t.parents[@backingInt(use)].unwrap();
        while (up) |parent| : ({
            child = parent;
            up = t.parents[@backingInt(parent)].unwrap();
        }) {
            switch (tree.nodeTag(parent)) {
                .for_simple, .@"for" => {
                    const full = tree.fullFor(parent).?;
                    if (child != full.ast.then_expr) continue;
                    const capture = captureAt(tree, full.payload_token, name) orelse continue;
                    if (!capture.by_pointer or capture.index >= full.ast.inputs.len) return null;
                    return t.elementType(full.ast.inputs[capture.index], depth);
                },
                .fn_decl, .test_decl => return null,
                else => {},
            }
        }
        return null;
    }

    /// The initializer of the local `use`, an identifier, names, when it
    /// has one: found by walking out from it, as `bindingType` does.
    pub fn localInit(t: Types, use: Node.Index) ?Node.Index {
        const tree = t.tree;
        const name = tree.tokenSlice(tree.nodeMainToken(use));
        var child = use;
        var up = t.parents[@backingInt(use)].unwrap();
        while (up) |parent| : ({
            child = parent;
            up = t.parents[@backingInt(parent)].unwrap();
        }) {
            switch (tree.nodeTag(parent)) {
                .block, .block_semicolon, .block_two, .block_two_semicolon => {
                    if (t.localBefore(parent, child, name)) |decl| return decl.ast.init_node.unwrap();
                },
                .fn_decl, .test_decl => return null,
                else => {},
            }
        }
        return null;
    }

    /// The declared type of the container-level variable `name` in a
    /// container around `node`.
    fn containerVariable(t: Types, node: Node.Index, name: []const u8) ?Node.Index {
        const decl = t.declaredVariable(node, name) orelse return null;
        return t.tree.fullVarDecl(decl).?.ast.type_node.unwrap();
    }

    /// The container-level `const` or `var` `name` declared in a container
    /// around `node`.
    pub fn declaredVariable(t: Types, node: Node.Index, name: []const u8) ?Node.Index {
        var around = t.enclosingContainer(node);
        while (around) |container| : (around = t.enclosingContainer(container)) {
            if (t.member(container, .variable, name)) |decl| return decl;
        }
        return null;
    }

    /// The type `type_expr` stands for, when it is a name the file gives a
    /// pointer, an array or an optional type, itself or through other
    /// names: `*Node` for `Ref` with `const Ref = *Node;`. Else
    /// `type_expr` as it is.
    pub fn aliased(t: Types, type_expr: Node.Index) Node.Index {
        const tree = t.tree;
        var at = type_expr;
        for (0..8) |_| switch (tree.nodeTag(at)) {
            .grouped_expression => at = tree.nodeData(at).node_and_token[0],
            .identifier => {
                const decl = t.declaredVariable(at, tree.tokenSlice(tree.nodeMainToken(at))) orelse return type_expr;
                at = tree.fullVarDecl(decl).?.ast.init_node.unwrap() orelse return type_expr;
            },
            .ptr_type_aligned, .ptr_type_sentinel, .ptr_type, .ptr_type_bit_range, .array_type, .array_type_sentinel, .optional_type => return at,
            else => return type_expr,
        };
        return type_expr;
    }

    /// The type a local's initializer writes, for a declaration that writes
    /// none: `Image` of `const img = Image{ .pixels = pixels };`, or the
    /// type of the name or field it copies, `anyerror!Reply` of
    /// `var reply = last;` with `last: anyerror!Reply`.
    fn initType(t: Types, decl: Ast.full.VarDecl, depth: u8) ?Node.Index {
        const tree = t.tree;
        const value = decl.ast.init_node.unwrap() orelse return null;
        var buffer: [2]Node.Index = undefined;
        if (tree.fullStructInit(&buffer, value)) |struct_init| return struct_init.ast.type_expr.unwrap();
        return t.typeOf(value, depth + 1);
    }

    /// The local `name` declared in `block` before its statement `child`:
    /// the first of the block so named (`Names`), or with no names
    /// gathered, the first found reading the block down to `child`.
    fn localBefore(t: Types, block: Node.Index, child: Node.Index, name: []const u8) ?Ast.full.VarDecl {
        const tree = t.tree;
        if (t.names) |names| {
            const decl = names.find(t, block, .variable, name) orelse return null;
            // A statement before `child` ends before `child` starts.
            if (tree.nodeMainToken(decl) >= tree.firstToken(child)) return null;
            return tree.fullVarDecl(decl).?;
        }
        var buffer: [2]Node.Index = undefined;
        for (tree.blockStatements(&buffer, block).?) |statement| {
            if (statement == child) return null;
            const decl = tree.fullVarDecl(statement) orelse continue;
            if (std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token + 1), name)) return decl;
        }
        return null;
    }

    /// The type of an element of a `for` loop's input: `xs`, `&xs` or
    /// `xs[a..b]`, with `xs` an array, a slice or a pointer to an array.
    fn elementType(t: Types, input: Node.Index, depth: u8) ?Node.Index {
        const tree = t.tree;
        return switch (tree.nodeTag(input)) {
            .grouped_expression => t.elementType(tree.nodeData(input).node_and_token[0], depth),
            .address_of => t.elementType(tree.nodeData(input).node, depth),
            .slice_open, .slice, .slice_sentinel => t.elementType(tree.fullSlice(input).?.ast.sliced, depth),
            else => elementOf(tree, t.typeOf(input, depth + 1) orelse return null),
        };
    }
};

/// Every node's parent in `tree`, by the node's place.
pub fn parentsOf(arena: Allocator, tree: *const Ast) Allocator.Error![]const Node.OptionalIndex {
    const parents = try arena.alloc(Node.OptionalIndex, tree.nodes.len);
    @memset(parents, .none);
    var nodes: std.ArrayList(Node.Index) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        nodes.clearRetainingCapacity();
        try children.append(arena, tree, node, &nodes);
        for (nodes.items) |child| parents[@backingInt(child)] = node.toOptional();
    }
    return parents;
}

/// What a block or a container declares under a name.
pub const Kind = enum(u8) {
    /// A `const` or a `var`: a block's local, or a container's
    /// declaration.
    variable,
    /// A container's function with a body.
    function,
    /// A container's field with a name, which a tuple's has not.
    field,

    fn of(tag: Node.Tag) ?Kind {
        return switch (tag) {
            .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => .variable,
            .fn_decl => .function,
            .container_field_init, .container_field_align, .container_field => .field,
            else => null,
        };
    }
};

/// Every name the blocks and the containers of a file declare, sorted by
/// what declares it, by kind and by name, so that a name is found by a
/// search and not by reading its block or its container from the top
/// (#420). Read from the top, each lookup in a function of 20,000
/// statements, or in a file of 20,000 functions, was up to 20,000 steps,
/// and the file's time grew with the square of its length. Sorted, and not
/// hashed, since the names are text from outside. Room for them is made
/// with the `Types`, which can fail; they are gathered and sorted at the
/// first lookup, which cannot.
const Names = struct {
    /// Room for every declaration of the file; `found[0..len]` are those
    /// of its blocks and containers, sorted, once `ready`.
    found: []Named,
    len: usize = 0,
    ready: bool = false,

    const Named = struct {
        /// The block or the container that declares it.
        scope: Node.Index,
        kind: Kind,
        node: Node.Index,
        /// Where its name starts in the source, and how long it is.
        start: u32,
        length: u32,

        fn name(n: Named, tree: *const Ast) []const u8 {
            return tree.source[n.start..][0..n.length];
        }
    };

    fn create(arena: Allocator, tree: *const Ast) Allocator.Error!*Names {
        var count: usize = 0;
        for (tree.nodes.items(.tag)) |tag| count += @intFromBool(Kind.of(tag) != null);
        const names = try arena.create(Names);
        names.* = .{ .found = try arena.alloc(Named, count) };
        return names;
    }

    /// The first declaration of `name`, of `kind`, in `scope`.
    fn find(n: *Names, t: Types, scope: Node.Index, kind: Kind, name: []const u8) ?Node.Index {
        const tree = t.tree;
        if (!n.ready) n.gather(t);
        const found = n.found[0..n.len];
        var low: usize = 0;
        var high: usize = found.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (order(tree, found[middle], scope, kind, name) == .lt) low = middle + 1 else high = middle;
        }
        if (low == found.len or order(tree, found[low], scope, kind, name) != .eq) return null;
        return found[low].node;
    }

    /// Gathers each declaration a block or a container holds, and sorts
    /// them: for one name declared twice, which Zig refuses and a file
    /// that only parses may hold, by place.
    fn gather(n: *Names, t: Types) void {
        const tree = t.tree;
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            const kind = Kind.of(tag) orelse continue;
            const scope = t.parents[i].unwrap() orelse continue;
            const node: Node.Index = @fromBackingInt(@intCast(i));
            const name_token = nameToken(tree, scope, kind, node) orelse continue;
            n.found[n.len] = .{ .scope = scope, .kind = kind, .node = node, .start = tree.tokenStart(name_token), .length = @intCast(tree.tokenSlice(name_token).len) };
            n.len += 1;
        }
        std.mem.sortUnstable(Named, n.found[0..n.len], tree, struct {
            fn before(source: *const Ast, a: Named, b: Named) bool {
                return switch (order(source, a, b.scope, b.kind, b.name(source))) {
                    .lt => true,
                    .gt => false,
                    .eq => source.nodeMainToken(a.node) < source.nodeMainToken(b.node),
                };
            }
        }.before);
        n.ready = true;
    }

    /// The token that names `node`, of `kind`, where `scope` declares it.
    /// Null where it does not: a declaration that is no statement of a
    /// block and no member of a container (`const a, const b = pair;`),
    /// a function with no name, a tuple's field.
    fn nameToken(tree: *const Ast, scope: Node.Index, kind: Kind, node: Node.Index) ?Ast.TokenIndex {
        const in_block = switch (tree.nodeTag(scope)) {
            .block, .block_semicolon, .block_two, .block_two_semicolon => true,
            else => false,
        };
        var buffer: [2]Node.Index = undefined;
        if (!in_block and tree.fullContainerDecl(&buffer, scope) == null) return null;
        switch (kind) {
            .variable => return tree.nodeMainToken(node) + 1,
            .function => {
                var proto: [1]Node.Index = undefined;
                return tree.fullFnProto(&proto, tree.nodeData(node).node_and_node[0]).?.name_token;
            },
            .field => {
                const field = tree.fullContainerField(node).?;
                return if (field.ast.tuple_like) null else field.ast.main_token;
            },
        }
    }

    /// How `named` sorts against `name`, of `kind`, in `scope`.
    fn order(tree: *const Ast, named: Named, scope: Node.Index, kind: Kind, name: []const u8) std.math.Order {
        const by_scope = std.math.order(@backingInt(named.scope), @backingInt(scope));
        if (by_scope != .eq) return by_scope;
        const by_kind = std.math.order(@backingInt(named.kind), @backingInt(kind));
        return if (by_kind != .eq) by_kind else std.mem.order(u8, named.name(tree), name);
    }
};

/// The name of `fn_decl`, empty for one declared with none
/// (`fn (x: u8) void {}`), which parses and which only the compiler
/// refuses.
pub fn fnName(tree: *const Ast, fn_decl: Node.Index) []const u8 {
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
    return if (proto.name_token) |token| tree.tokenSlice(token) else "";
}

/// The type `fn_decl` is declared to return, without the error set of an
/// error union: `Store` of `!Store` and of `Allocator.Error!Store`.
pub fn returned(tree: *const Ast, fn_decl: Node.Index) ?Node.Index {
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
    const return_type = proto.ast.return_type.unwrap() orelse return null;
    if (tree.nodeTag(return_type) == .error_union) return tree.nodeData(return_type).node_and_node[1];
    return return_type;
}

/// Whether `fn_decl` can return an error: its return type is `E!T` or
/// `!T`.
pub fn canFail(tree: *const Ast, fn_decl: Node.Index) bool {
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
    const return_type = proto.ast.return_type.unwrap() orelse return false;
    if (tree.nodeTag(return_type) == .error_union) return true;
    return tree.tokenTag(tree.firstToken(return_type) - 1) == .bang;
}

/// What a pointer to one value, `*T` or `*const T`, points at.
pub fn pointee(tree: *const Ast, type_expr: Node.Index) ?Node.Index {
    const ptr = tree.fullPtrType(type_expr) orelse return null;
    if (ptr.size != .one) return null;
    return ptr.ast.child_type;
}

/// The declaration `name` among `container`'s members, read from the top:
/// `Types.member` finds it by a search.
pub fn memberDecl(tree: *const Ast, container: Node.Index, name: []const u8) ?Node.Index {
    var buffer: [2]Node.Index = undefined;
    for (tree.fullContainerDecl(&buffer, container).?.ast.members) |member| {
        const decl = tree.fullVarDecl(member) orelse continue;
        if (std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token + 1), name)) return member;
    }
    return null;
}

/// The function `name` among `container`'s members, read from the top:
/// `Types.member` finds it by a search.
pub fn memberFn(tree: *const Ast, container: Node.Index, name: []const u8) ?Node.Index {
    var buffer: [2]Node.Index = undefined;
    for (tree.fullContainerDecl(&buffer, container).?.ast.members) |member| {
        if (tree.nodeTag(member) != .fn_decl) continue;
        var proto_buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&proto_buffer, tree.nodeData(member).node_and_node[0]).?;
        const name_token = proto.name_token orelse continue;
        if (std.mem.eql(u8, tree.tokenSlice(name_token), name)) return member;
    }
    return null;
}

/// The type `container`'s field `name` is declared with, read from the
/// top: `Types.fieldTypeOf` finds it by a search.
pub fn fieldType(tree: *const Ast, container: Node.Index, name: []const u8) ?Node.Index {
    return tree.fullContainerField(memberField(tree, container, name) orelse return null).?.ast.type_expr.unwrap();
}

/// The field `name` among `container`'s members.
fn memberField(tree: *const Ast, container: Node.Index, name: []const u8) ?Node.Index {
    var buffer: [2]Node.Index = undefined;
    for (tree.fullContainerDecl(&buffer, container).?.ast.members) |member| {
        const field = tree.fullContainerField(member) orelse continue;
        if (field.ast.tuple_like or !std.mem.eql(u8, tree.tokenSlice(field.ast.main_token), name)) continue;
        return member;
    }
    return null;
}

/// What an array, a slice or a pointer to an array holds: `T` of `[N]T`,
/// `[]const T`, `[*]T` or `*const [N]T`.
pub fn elementOf(tree: *const Ast, type_expr: Node.Index) ?Node.Index {
    switch (tree.nodeTag(type_expr)) {
        .grouped_expression => return elementOf(tree, tree.nodeData(type_expr).node_and_token[0]),
        .array_type, .array_type_sentinel => return tree.fullArrayType(type_expr).?.ast.elem_type,
        else => {
            const ptr = tree.fullPtrType(type_expr) orelse return null;
            if (ptr.size != .one) return ptr.ast.child_type;
            return switch (tree.nodeTag(ptr.ast.child_type)) {
                .array_type, .array_type_sentinel => tree.fullArrayType(ptr.ast.child_type).?.ast.elem_type,
                else => null,
            };
        },
    }
}

/// Which of `|a, *b|`, starting at `first`, is `name` and held by value.
pub fn captureIndex(tree: *const Ast, first: Ast.TokenIndex, name: []const u8) ?usize {
    const capture = captureAt(tree, first, name) orelse return null;
    return if (capture.by_pointer) null else capture.index;
}

/// Which of `|a, *b|`, starting at `first`, is `name`, and whether it is
/// held by pointer.
fn captureAt(tree: *const Ast, first: Ast.TokenIndex, name: []const u8) ?struct { index: usize, by_pointer: bool } {
    var token = first;
    var index: usize = 0;
    while (true) : (index += 1) {
        const by_pointer = tree.tokenTag(token) == .asterisk;
        if (by_pointer) token += 1;
        if (tree.tokenTag(token) != .identifier) return null;
        if (std.mem.eql(u8, tree.tokenSlice(token), name)) return .{ .index = index, .by_pointer = by_pointer };
        token += 1;
        if (tree.tokenTag(token) != .comma) return null;
        token += 1;
    }
}

/// `T` of `?T` or `E!T`: what an `if` or `while` captures.
pub fn payload(tree: *const Ast, type_expr: Node.Index) ?Node.Index {
    return switch (tree.nodeTag(type_expr)) {
        .optional_type => tree.nodeData(type_expr).node,
        .error_union => tree.nodeData(type_expr).node_and_node[1],
        else => null,
    };
}

/// Checks that a `Types` with its names gathered finds, for every name
/// written in `source`, the member of each container and the local at each
/// use that one without them finds by reading from the top. Returns how
/// many of each it found.
fn expectSameLookups(source: [:0]const u8) !struct { members: usize, locals: usize } {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const searched: Types = try .init(arena, &tree);
    const read: Types = .{ .tree = &tree, .parents = searched.parents };

    var seen: std.array_hash_map.String(void) = .empty;
    for (tree.tokens.items(.tag), 0..) |tag, i| {
        if (tag == .identifier) try seen.put(arena, tree.tokenSlice(@intCast(i)), {});
    }
    var members: usize = 0;
    var locals: usize = 0;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [2]Node.Index = undefined;
        if (tree.fullContainerDecl(&buffer, node) != null) {
            for (seen.keys()) |name| for (std.enums.values(Kind)) |kind| {
                const found = read.member(node, kind, name);
                try std.testing.expectEqual(found, searched.member(node, kind, name));
                members += @intFromBool(found != null);
            };
            for (seen.keys()) |name| try std.testing.expectEqual(fieldType(&tree, node, name), searched.fieldTypeOf(node, name));
        }
        if (tree.nodeTag(node) != .identifier) continue;
        const init_node = read.localInit(node);
        try std.testing.expectEqual(init_node, searched.localInit(node));
        try std.testing.expectEqual(read.bindingType(node, 0), searched.bindingType(node, 0));
        locals += @intFromBool(init_node != null);
    }
    try std.testing.expect(searched.names.?.ready);
    return .{ .members = members, .locals = locals };
}

test "a name found by a search is the one found reading from the top: this file's own (#420)" {
    const found = try expectSameLookups(@embedFile("types.zig"));
    try std.testing.expect(found.members > 40);
    try std.testing.expect(found.locals > 200);
}

test "a name found by a search is the one found reading from the top: names declared twice, and what is no name" {
    // It parses, which is all a file has to do to be read: one name
    // declared twice in a container, in a block and in a block inside it,
    // a field and a declaration of one name, a tuple's and an enum's
    // fields, a function with no body, locals that are destructured, and
    // one used in its own initializer.
    const found = try expectSameLookups(
        \\const A = 1;
        \\const A = 2;
        \\fn f() void {}
        \\fn f() u8 { return A; }
        \\extern fn g() void;
        \\const T = struct { u8, u16 };
        \\const E = enum { a, b };
        \\const S = struct {
        \\    a: u8,
        \\    a: u16,
        \\    b: T = .{ 1, 2 },
        \\    const a = 3;
        \\    const a = 4;
        \\    fn a() void {}
        \\    fn b(s: S) u16 { return s.a; }
        \\    pub var c: u8 align(4) = 0;
        \\    const Inner = struct { a: u32, fn f() void {} };
        \\};
        \\fn h(pair: struct { u8, u8 }, s: S) void {
        \\    const x: u8 = 1;
        \\    const x: u16 = 2;
        \\    const y, const z = pair;
        \\    {
        \\        const w = x + y;
        \\        _ = w;
        \\        const x: u32 = w;
        \\        _ = x;
        \\        const f = s.a;
        \\        _ = f;
        \\    }
        \\    var q: u8 align(1) = x;
        \\    const self = self;
        \\    _ = .{ z, q, self, f(), S.a, s.b, E.a, g };
        \\}
        \\
    );
    try std.testing.expect(found.members >= 14);
    try std.testing.expect(found.locals >= 6);
}
