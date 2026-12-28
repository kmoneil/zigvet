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
const syntax = @import("syntax.zig");

pub const Types = struct {
    tree: *const Ast,
    /// Every node's parent, for the containers around a type's name.
    parents: []const Node.OptionalIndex,
    /// What the file's blocks and containers declare, by name, for
    /// `member` and `localBefore`. Null in a value made from `parents`
    /// alone, which reads the block or the container from the top.
    names: ?*Names = null,
    /// The file's nodes in the order they are written, for `within`. Empty
    /// in a value made from `parents` alone, which cannot be asked it.
    written: Written = .{},
    /// Every name the file writes, for `mentions`. Null where `names` is.
    words: ?*Words = null,
    /// What the file changes, for `changes`. Null where `names` is.
    changing: ?*Changing = null,
    /// Where the file's lines end, for `line`. Null where `names` is.
    lines: ?*Lines = null,

    pub fn init(arena: Allocator, tree: *const Ast) Allocator.Error!Types {
        const parents = try arena.alloc(Node.OptionalIndex, tree.nodes.len);
        const written: Written = try .read(arena, tree, parents);
        return .{ .tree = tree, .parents = parents, .names = try .create(arena, tree), .written = written, .words = try .create(arena, tree), .changing = try .create(arena, tree), .lines = try .create(arena) };
    }

    /// The line `node` starts on, counted from 1, for a message that
    /// names it.
    pub fn line(t: Types, node: Node.Index) Allocator.Error!usize {
        return t.lineOf(t.tree.firstToken(node));
    }

    /// The line `token` is on.
    pub fn lineOf(t: Types, token: Ast.TokenIndex) Allocator.Error!usize {
        return t.lines.?.at(t.tree.source, t.tree.tokenStart(token));
    }

    /// Whether `node` writes the name `name` anywhere, as a use, a
    /// declaration, a field or a capture. Not in a string or a comment.
    pub fn mentions(t: Types, node: Node.Index, name: []const u8) bool {
        return t.mentionsIn(node, name).len > 0;
    }

    /// Where `node` writes the name `name`, in source order.
    pub fn mentionsIn(t: Types, node: Node.Index, name: []const u8) []const Word {
        return t.mentionsBetween(t.tree.firstToken(node), t.tree.lastToken(node), name);
    }

    /// Those from the token `first` to the token `last`.
    pub fn mentionsBetween(t: Types, first: Ast.TokenIndex, last: Ast.TokenIndex, name: []const u8) []const Word {
        return t.words.?.between(t.tree, name, first, last);
    }

    /// What assigns to a place or takes the address of one with its
    /// operator between the tokens `first` and `last`, in source order.
    pub fn changes(t: Types, first: Ast.TokenIndex, last: Ast.TokenIndex) []const Node.Index {
        return t.changing.?.between(t.tree, first, last);
    }

    /// Those of `statements`, which follow each other in a block, that
    /// write the name `name`, by their place in it. A rule that follows a
    /// local through the statements after it reads only those that can say
    /// anything of it, however many there are (#458).
    pub fn mentioning(t: Types, statements: []const Node.Index, name: []const u8) Mentioning {
        if (statements.len == 0) return .{ .tree = t.tree, .statements = statements, .words = &.{} };
        const words = t.words.?.between(t.tree, name, t.tree.firstToken(statements[0]), t.tree.lastToken(statements[statements.len - 1]));
        return .{ .tree = t.tree, .statements = statements, .words = words };
    }

    /// `node` and every node under it, each before what is in it, as
    /// written, up to what `reach` passes over. Nothing is allocated, and
    /// a copy of what this gives reads the same nodes again.
    pub fn within(t: Types, node: Node.Index, reach: Within.Reach) Within {
        return t.withinEach((&node)[0..1], reach);
    }

    /// `within` each of `statements`, which follow each other in a block.
    pub fn withinEach(t: Types, statements: []const Node.Index, reach: Within.Reach) Within {
        var within_all: Within = .{ .tags = t.tree.nodes.items(.tag), .written = t.written, .at = 0, .end = 0, .reach = reach };
        if (statements.len == 0) return within_all;
        within_all.at = t.written.spans[@backingInt(statements[0])].from;
        within_all.end = t.written.spans[@backingInt(statements[statements.len - 1])].end;
        return within_all;
    }

    /// The nodes, as `withinEach` gives them, of those of `statements` that
    /// write the name `name`: all that can do anything with what it names,
    /// without a walk over the rest.
    pub fn naming(t: Types, statements: []const Node.Index, name: []const u8, reach: Within.Reach) Naming {
        return .{ .t = t, .statements = statements, .mentioning = t.mentioning(statements, name), .reach = reach };
    }

    /// Whether `node` is `outer`, or under it.
    pub fn isIn(t: Types, node: Node.Index, outer: Node.Index) bool {
        const at = t.written.spans[@backingInt(node)].from;
        const span = t.written.spans[@backingInt(outer)];
        return at >= span.from and at < span.end;
    }

    /// How many nodes `node` is, those under it counted.
    pub fn size(t: Types, node: Node.Index) usize {
        const span = t.written.spans[@backingInt(node)];
        return span.end - span.from;
    }

    /// Whether `node` is a place the statement it is in stores to.
    pub fn isStoredTo(t: Types, node: Node.Index) bool {
        var stores = syntax.stores(t.tree, t.parents[@backingInt(node)].unwrap() orelse return false);
        while (stores.next()) |store| if (store.place == node) return true;
        return false;
    }

    /// Whether a value of type `type_expr` can hold no pointer, as the
    /// file shows it: a number, a bool, `void`, an enum, or an array, an
    /// optional or a struct of these.
    pub fn holdsNoPointer(t: Types, type_expr: Node.Index, depth: u8) bool {
        const tree = t.tree;
        if (depth > 4) return false;
        const of = t.aliased(type_expr);
        switch (tree.nodeTag(of)) {
            .optional_type => return t.holdsNoPointer(tree.nodeData(of).node, depth + 1),
            .array_type, .array_type_sentinel => return t.holdsNoPointer(tree.fullArrayType(of).?.ast.elem_type, depth + 1),
            .identifier => if (std.zig.primitives.isPrimitive(tree.tokenSlice(tree.nodeMainToken(of)))) return true,
            else => {},
        }
        const container = t.containerOf(of, 0) orelse return false;
        var buffer: [2]Node.Index = undefined;
        const full = tree.fullContainerDecl(&buffer, container).?;
        if (tree.tokenTag(full.ast.main_token) == .keyword_enum) return true;
        for (full.ast.members) |declared| {
            const field = tree.fullContainerField(declared) orelse continue;
            if (!t.holdsNoPointer(field.ast.type_expr.unwrap() orelse return false, depth + 1)) return false;
        }
        return true;
    }

    /// The body of the function or the test `node` is in. Null for one at
    /// the file's top level or among a type's members there.
    pub fn bodyAround(t: Types, node: Node.Index) ?Node.Index {
        var up = t.parents[@backingInt(node)].unwrap();
        while (up) |parent| : (up = t.parents[@backingInt(parent)].unwrap()) {
            switch (t.tree.nodeTag(parent)) {
                .fn_decl => return t.tree.nodeData(parent).node_and_node[1],
                .test_decl => return t.tree.nodeData(parent).opt_token_and_node[1],
                else => {},
            }
        }
        return null;
    }

    /// The function `node` is in; null in a `test` block.
    pub fn enclosingFn(t: Types, node: Node.Index) ?Node.Index {
        var up = t.parents[@backingInt(node)].unwrap();
        while (up) |parent| : (up = t.parents[@backingInt(parent)].unwrap()) {
            switch (t.tree.nodeTag(parent)) {
                .fn_decl => return parent,
                .test_decl => return null,
                else => {},
            }
        }
        return null;
    }

    /// Whether `node` is in a `test` block, where a failure ends the test,
    /// and not in a function declared there.
    pub fn inTest(t: Types, node: Node.Index) bool {
        var up = t.parents[@backingInt(node)].unwrap();
        while (up) |parent| : (up = t.parents[@backingInt(parent)].unwrap()) {
            switch (t.tree.nodeTag(parent)) {
                .test_decl => return true,
                .fn_decl => return false,
                else => {},
            }
        }
        return false;
    }

    /// The member `name` of `container`, of `kind`: the first so named, as
    /// `memberDecl`, `memberFn` and a field's scan find it.
    pub fn member(t: Types, container: Node.Index, kind: Kind, name: []const u8) ?Node.Index {
        if (t.names) |names| return names.find(t, container, kind, name);
        return switch (kind) {
            .variable => memberDecl(t.tree, container, name),
            .function => memberFn(t.tree, container, name),
            .prototype => memberProto(t.tree, container, name),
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
                .switch_case_one, .switch_case, .switch_case_inline_one, .switch_case_inline => {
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
                .fn_decl => return if (parameter(tree, parent, name)) |param| param.type_expr else t.containerVariable(parent, name),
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
        const decl = t.localDecl(use, t.tree.tokenSlice(t.tree.nodeMainToken(use))) orelse return null;
        return decl.ast.init_node.unwrap();
    }

    /// What the `const` local that `use`, an identifier, names is given.
    /// Null for a `var`, whose value may be another by then.
    pub fn localConst(t: Types, use: Node.Index) ?Node.Index {
        const decl = t.localDecl(use, t.tree.tokenSlice(t.tree.nodeMainToken(use))) orelse return null;
        return if (t.tree.tokenTag(decl.ast.mut_token) == .keyword_const) decl.ast.init_node.unwrap() else null;
    }

    /// The local `name` declared before `use` in a block around it.
    pub fn localDecl(t: Types, use: Node.Index, name: []const u8) ?Ast.full.VarDecl {
        const tree = t.tree;
        var child = use;
        var up = t.parents[@backingInt(use)].unwrap();
        while (up) |parent| : ({
            child = parent;
            up = t.parents[@backingInt(parent)].unwrap();
        }) {
            switch (tree.nodeTag(parent)) {
                .block, .block_semicolon, .block_two, .block_two_semicolon => {
                    if (t.localBefore(parent, child, name)) |decl| return decl;
                },
                .fn_decl, .test_decl => return null,
                else => {},
            }
        }
        return null;
    }

    /// The `const` declaration of the name `use`: a local before it in a
    /// block around it, or a member of a container around it. Null for a
    /// `var`, whose value may be another by then.
    pub fn constDecl(t: Types, use: Node.Index) ?Ast.full.VarDecl {
        const tree = t.tree;
        const name = tree.tokenSlice(tree.nodeMainToken(use));
        const decl = t.localDecl(use, name) orelse tree.fullVarDecl(t.declaredVariable(use, name) orelse return null).?;
        return if (tree.tokenTag(decl.ast.mut_token) == .keyword_const) decl else null;
    }

    /// What that `const` is given.
    pub fn constInit(t: Types, use: Node.Index) ?Node.Index {
        return (t.constDecl(use) orelse return null).ast.init_node.unwrap();
    }

    /// The declared type of the container-level variable `name` in a
    /// container around `node`.
    fn containerVariable(t: Types, node: Node.Index, name: []const u8) ?Node.Index {
        const decl = t.declaredVariable(node, name) orelse return null;
        return t.tree.fullVarDecl(decl).?.ast.type_node.unwrap();
    }

    /// Whether the name `use` is a local's: declared in a block around it,
    /// before it.
    pub fn isLocal(t: Types, use: Node.Index) bool {
        return t.localDecl(use, t.tree.tokenSlice(t.tree.nodeMainToken(use))) != null;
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

    /// What the name `use` is declared as in a container around it: `X` of
    /// `const Name = X;`.
    pub fn declaredValue(t: Types, use: Node.Index) ?Node.Index {
        const decl = t.declaredVariable(use, t.tree.tokenSlice(t.tree.nodeMainToken(use))) orelse return null;
        return t.tree.fullVarDecl(decl).?.ast.init_node.unwrap();
    }

    /// Whether `node` writes the declaration of std at `path` (`std`, `http`,
    /// `Client`): `std.http.Client`, `@import("std").http.Client`, or a
    /// `const` that is it or a part of it (`const Client = std.http.Client;`,
    /// `const http = std.http;`).
    pub fn namesStd(t: Types, node: Node.Index, path: []const []const u8, depth: u8) bool {
        const tree = t.tree;
        if (depth > 8) return false;
        switch (tree.nodeTag(node)) {
            .field_access => {
                const lhs, const field = tree.nodeData(node).node_and_token;
                if (path.len < 2 or !std.mem.eql(u8, tree.tokenSlice(field), path[path.len - 1])) return false;
                return t.namesStd(lhs, path[0 .. path.len - 1], depth + 1);
            },
            .identifier => {
                if (path.len == 1 and syntax.isName(tree, node, "std")) return true;
                return t.namesStd(t.constInit(node) orelse return false, path, depth + 1);
            },
            .builtin_call_two, .builtin_call_two_comma => return path.len == 1 and importsStd(tree, node),
            else => return false,
        }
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
    pub fn localBefore(t: Types, block: Node.Index, child: Node.Index, name: []const u8) ?Ast.full.VarDecl {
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

/// The nodes under one, or under some statements of a block, read from the
/// file's nodes as written: `Types.within`.
pub const Within = struct {
    tags: []const Node.Tag,
    written: Written,
    at: u32,
    end: u32,
    reach: Reach,

    pub const Reach = enum {
        /// Not what nested functions and types hold, and no `defer` or
        /// `errdefer`, which run elsewhere: what runs where it is written.
        no_defers,
        /// Not what nested functions and types hold.
        and_defers,
        everything,
    };

    pub fn next(w: *Within) ?Node.Index {
        while (w.at < w.end) {
            const node = w.written.nodes[w.at];
            if (w.passes(w.tags[@backingInt(node)])) {
                w.at = w.written.spans[@backingInt(node)].end;
                continue;
            }
            w.at += 1;
            return node;
        }
        return null;
    }

    /// Goes on after `node`, one of those there are, with none of what is
    /// under it.
    pub fn skip(w: *Within, node: Node.Index) void {
        w.at = w.written.spans[@backingInt(node)].end;
    }

    fn passes(w: *const Within, tag: Node.Tag) bool {
        return switch (w.reach) {
            .everything => false,
            .and_defers => children.isNested(tag),
            .no_defers => children.isNested(tag) or tag == .@"defer" or tag == .@"errdefer",
        };
    }
};

/// A file's nodes in the order they are written, each before what is in
/// it. What is under a node is then one run of them, which a rule reads as
/// often as it likes and allocates nothing for. Gathered into a list for
/// each release or each pointer, as the rules did, a function of 2,000
/// releases took gigabytes (#458).
const Written = struct {
    nodes: []const Node.Index = &.{},
    /// By node: where it is in `nodes`, and where what is under it ends.
    spans: []const Span = &.{},

    const Span = struct { from: u32, end: u32 };

    /// Reads `tree`, and sets each node's parent in `parents`.
    fn read(arena: Allocator, tree: *const Ast, parents: []Node.OptionalIndex) Allocator.Error!Written {
        @memset(parents, .none);
        const nodes = try arena.alloc(Node.Index, tree.nodes.len);
        const spans = try arena.alloc(Span, tree.nodes.len);
        // A node that has its place ends after it, so never at 0.
        @memset(spans, .{ .from = 0, .end = 0 });
        var order: Order = .{ .arena = arena, .tree = tree, .parents = parents, .nodes = nodes, .spans = spans };
        try order.from(.root);
        // What the parser made and let go of is under no other node: its
        // parents first, then each of its tops.
        if (order.len < nodes.len) {
            for (spans, 0..) |span, i| {
                if (span.end == 0) {
                    _ = try order.adopt(@fromBackingInt(@intCast(i)));
                    order.pending.clearRetainingCapacity();
                }
            }
            for (0..nodes.len) |i| if (spans[i].end == 0 and parents[i] == .none) try order.from(@fromBackingInt(@intCast(i)));
        }
        // What is under a node ends where its last child's does.
        var at = order.len;
        while (at > 0) {
            at -= 1;
            const node = nodes[at];
            const parent = parents[@backingInt(node)].unwrap() orelse continue;
            const span = &spans[@backingInt(parent)];
            span.end = @max(span.end, spans[@backingInt(node)].end);
        }
        return .{ .nodes = nodes[0..order.len], .spans = spans };
    }

    const Order = struct {
        arena: Allocator,
        tree: *const Ast,
        parents: []Node.OptionalIndex,
        nodes: []Node.Index,
        spans: []Span,
        len: u32 = 0,
        /// One list for every node's children, and no recursion: a file
        /// can nest as deep as it is long.
        pending: std.ArrayList(Node.Index) = .empty,

        /// Gives `top` and every node under it its place.
        fn from(o: *Order, top: Node.Index) Allocator.Error!void {
            try o.pending.append(o.arena, top);
            while (o.pending.pop()) |node| {
                const span = &o.spans[@backingInt(node)];
                if (span.end != 0) continue;
                o.nodes[o.len] = node;
                span.* = .{ .from = o.len, .end = o.len + 1 };
                o.len += 1;
                std.mem.reverse(Node.Index, try o.adopt(node));
            }
        }

        /// Appends the children of `node` to `pending`, and makes it their
        /// parent.
        fn adopt(o: *Order, node: Node.Index) Allocator.Error![]Node.Index {
            const before = o.pending.items.len;
            try children.append(o.arena, o.tree, node, &o.pending);
            const found = o.pending.items[before..];
            for (found) |child| o.parents[@backingInt(child)] = node.toOptional();
            return found;
        }
    };
};

/// What a block or a container declares under a name.
pub const Kind = enum(u8) {
    /// A `const` or a `var`: a block's local, or a container's
    /// declaration.
    variable,
    /// A container's function with a body.
    function,
    /// A container's function with none: `extern fn f() void;`.
    prototype,
    /// A container's field with a name, which a tuple's has not.
    field,

    fn of(tag: Node.Tag) ?Kind {
        return switch (tag) {
            .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => .variable,
            .fn_decl => .function,
            .fn_proto_simple, .fn_proto_multi, .fn_proto_one, .fn_proto => .prototype,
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
            .function, .prototype => {
                var proto: [1]Node.Index = undefined;
                return tree.fullFnProto(&proto, if (kind == .function) tree.nodeData(node).node_and_node[0] else node).?.name_token;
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

/// The nodes of the statements that write a name: `Types.naming`.
pub const Naming = struct {
    t: Types,
    statements: []const Node.Index,
    mentioning: Mentioning,
    reach: Within.Reach,
    within: ?Within = null,

    pub fn next(n: *Naming) ?Node.Index {
        while (true) {
            if (n.within) |*within| if (within.next()) |node| return node;
            const at = n.mentioning.next() orelse return null;
            n.within = n.t.withinEach(n.statements[at..][0..1], n.reach);
        }
    }
};

/// The statements that mention a name: `Types.mentioning`.
pub const Mentioning = struct {
    tree: *const Ast,
    statements: []const Node.Index,
    /// The mentions of the name not yet passed, in source order.
    words: []const Word,
    /// The first statement not yet passed.
    from: usize = 0,

    /// The last of them, or null for none.
    pub fn last(m: Mentioning) ?usize {
        if (m.words.len == 0) return null;
        var end = m;
        end.words = m.words[m.words.len - 1 ..];
        return end.next();
    }

    pub fn next(m: *Mentioning) ?usize {
        if (m.words.len == 0) return null;
        // The last statement that starts at the mention or before it.
        var low = m.from;
        var high = m.statements.len;
        while (high - low > 1) {
            const middle = low + (high - low) / 2;
            if (m.tree.firstToken(m.statements[middle]) <= m.words[0].token) low = middle else high = middle;
        }
        m.from = low + 1;
        const end = m.tree.lastToken(m.statements[low]);
        while (m.words.len > 0 and m.words[0].token <= end) m.words = m.words[1..];
        return low;
    }
};

/// A name written at `token`.
pub const Word = struct { start: u32, length: u32, token: Ast.TokenIndex };

/// Every name a file writes and where, sorted by the name and then by
/// place, and found by a search. As in `Names`, nothing is hashed, room is
/// made with the `Types`, and they are sorted at the first lookup.
const Words = struct {
    found: []Word,
    ready: bool = false,

    fn create(arena: Allocator, tree: *const Ast) Allocator.Error!*Words {
        var count: usize = 0;
        for (tree.tokens.items(.tag)) |tag| count += @intFromBool(tag == .identifier);
        const words = try arena.create(Words);
        words.* = .{ .found = try arena.alloc(Word, count) };
        return words;
    }

    /// The mentions of `name` from the token `first` to the token `last`.
    fn between(w: *Words, tree: *const Ast, name: []const u8, first: Ast.TokenIndex, last: Ast.TokenIndex) []const Word {
        if (!w.ready) w.gather(tree);
        const from = w.before(tree, name, first);
        return w.found[from..@max(from, w.before(tree, name, last + 1))];
    }

    /// How many sort before a mention of `name` at the token `token`.
    fn before(w: *const Words, tree: *const Ast, name: []const u8, token: Ast.TokenIndex) usize {
        var low: usize = 0;
        var high = w.found.len;
        while (low < high) {
            const middle = low + (high - low) / 2;
            if (order(tree, w.found[middle], name, token) == .lt) low = middle + 1 else high = middle;
        }
        return low;
    }

    fn gather(w: *Words, tree: *const Ast) void {
        var len: usize = 0;
        for (tree.tokens.items(.tag), 0..) |tag, i| {
            if (tag != .identifier) continue;
            const token: Ast.TokenIndex = @intCast(i);
            w.found[len] = .{ .start = tree.tokenStart(token), .length = @intCast(tree.tokenSlice(token).len), .token = token };
            len += 1;
        }
        std.mem.sortUnstable(Word, w.found, tree, struct {
            fn less(source: *const Ast, a: Word, b: Word) bool {
                return order(source, a, source.source[b.start..][0..b.length], b.token) == .lt;
            }
        }.less);
        w.ready = true;
    }

    /// How `word` sorts against a mention of `name` at `token`: the
    /// shorter name first, which most often settles it.
    fn order(tree: *const Ast, word: Word, name: []const u8, token: Ast.TokenIndex) std.math.Order {
        const by_length = std.math.order(word.length, name.len);
        if (by_length != .eq) return by_length;
        const by_name = std.mem.order(u8, tree.source[word.start..][0..word.length], name);
        return if (by_name != .eq) by_name else std.math.order(word.token, token);
    }
};

/// Every node of a file that assigns to a place or takes the address of
/// one, sorted at the first question by its operator, its main token. A
/// rule asks what changes between two tokens for each sum or quotient of a
/// file: read from the file's nodes each time, thousands took minutes.
const Changing = struct {
    found: []Node.Index,
    ready: bool = false,

    fn create(arena: Allocator, tree: *const Ast) Allocator.Error!*Changing {
        var count: usize = 0;
        for (tree.nodes.items(.tag)) |tag| count += @intFromBool(isChange(tag));
        const changing = try arena.create(Changing);
        changing.* = .{ .found = try arena.alloc(Node.Index, count) };
        return changing;
    }

    fn isChange(tag: Node.Tag) bool {
        return tag == .address_of or std.mem.startsWith(u8, @tagName(tag), "assign");
    }

    fn between(c: *Changing, tree: *const Ast, first: Ast.TokenIndex, last: Ast.TokenIndex) []const Node.Index {
        if (!c.ready) c.gather(tree);
        const from = std.sort.partitionPoint(Node.Index, c.found, .{ tree, first }, isBefore);
        const to = std.sort.partitionPoint(Node.Index, c.found, .{ tree, last +| 1 }, isBefore);
        return c.found[from..@max(from, to)];
    }

    fn isBefore(at: struct { *const Ast, Ast.TokenIndex }, node: Node.Index) bool {
        return at[0].nodeMainToken(node) < at[1];
    }

    fn gather(c: *Changing, tree: *const Ast) void {
        var len: usize = 0;
        for (tree.nodes.items(.tag), 0..) |tag, i| {
            if (!isChange(tag)) continue;
            c.found[len] = @fromBackingInt(@intCast(i));
            len += 1;
        }
        std.mem.sortUnstable(Node.Index, c.found, tree, struct {
            fn less(source: *const Ast, a: Node.Index, b: Node.Index) bool {
                return source.nodeMainToken(a) < source.nodeMainToken(b);
            }
        }.less);
        c.ready = true;
    }
};

/// Where a file's lines end, gathered at the first question and found by a
/// search. Counted from the top for each finding that names a line, 20,000
/// of them in one file were seven times the work of reading it (#537).
const Lines = struct {
    arena: Allocator,
    ends: ?[]const Ast.ByteOffset = null,

    fn create(arena: Allocator) Allocator.Error!*Lines {
        const lines = try arena.create(Lines);
        lines.* = .{ .arena = arena };
        return lines;
    }

    /// The line byte `offset` is on, counted from 1.
    fn at(l: *Lines, source: []const u8, offset: Ast.ByteOffset) Allocator.Error!usize {
        const ends = l.ends orelse try l.gather(source);
        return std.sort.partitionPoint(Ast.ByteOffset, ends, offset, isBefore) + 1;
    }

    fn isBefore(offset: Ast.ByteOffset, end: Ast.ByteOffset) bool {
        return end < offset;
    }

    fn gather(l: *Lines, source: []const u8) Allocator.Error![]const Ast.ByteOffset {
        const ends = try l.arena.alloc(Ast.ByteOffset, std.mem.countScalar(u8, source, '\n'));
        var from: usize = 0;
        for (ends) |*end| {
            const newline = std.mem.findScalarPos(u8, source, from, '\n').?;
            end.* = @intCast(newline);
            from = newline + 1;
        }
        l.ends = ends;
        return ends;
    }
};

/// Whether the builtin call `node` is `@import("std")`.
fn importsStd(tree: *const Ast, node: Node.Index) bool {
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), "@import")) return false;
    const arg = tree.nodeData(node).opt_node_and_opt_node[0].unwrap() orelse return false;
    return tree.nodeTag(arg) == .string_literal and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(arg)), "\"std\"");
}

/// The name of `fn_decl`, empty for one declared with none
/// (`fn (x: u8) void {}`), which parses and which only the compiler
/// refuses.
pub fn fnName(tree: *const Ast, fn_decl: Node.Index) []const u8 {
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
    return if (proto.name_token) |token| tree.tokenSlice(token) else "";
}

/// A parameter, by its place among its function's, its receiver counted.
pub const Parameter = struct {
    index: usize,
    /// Null for an `anytype` one.
    type_expr: ?Node.Index,
    at_comptime: bool,
};

/// The parameter `name` of `fn_decl`. Looked for among its first 255, more
/// than anyone writes: a file made to be slow, with a function of 10,000
/// and a use of each, took 40 G instructions.
pub fn parameter(tree: *const Ast, fn_decl: Node.Index, name: []const u8) ?Parameter {
    var buffer: [1]Node.Index = undefined;
    var params = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?.iterate(tree);
    for (0..255) |index| {
        const param = params.next() orelse return null;
        if (!std.mem.eql(u8, tree.tokenSlice(param.name_token orelse continue), name)) continue;
        const marked = param.comptime_noalias;
        return .{ .index = index, .type_expr = param.type_expr, .at_comptime = marked != null and tree.tokenTag(marked.?) == .keyword_comptime };
    }
    return null;
}

/// The name of `fn_decl`'s parameter at `index`, counting its receiver.
/// Null for one with no name (`anytype` alone, `...`), or past the last.
pub fn paramName(tree: *const Ast, fn_decl: Node.Index, index: usize) ?Ast.TokenIndex {
    var buffer: [1]Node.Index = undefined;
    var params = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?.iterate(tree);
    for (0..index) |_| _ = params.next() orelse return null;
    return (params.next() orelse return null).name_token;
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

/// Whether a container whose type is written `written` copies what it is
/// given, keeping nothing of the caller's: a `std.BufMap` or `BufSet`, or
/// a `std.process.Environ.Map`.
pub fn copies(written: []const u8) bool {
    for ([_][]const u8{ "BufMap", "BufSet", "Environ.Map", "EnvMap" }) |name| {
        if (std.mem.find(u8, written, name) != null) return true;
    }
    return false;
}

/// What a pointer to one value, `*T` or `*const T`, points at.
pub fn pointee(tree: *const Ast, type_expr: Node.Index) ?Node.Index {
    const ptr = tree.fullPtrType(type_expr) orelse return null;
    if (ptr.size != .one) return null;
    return ptr.ast.child_type;
}

/// The declaration `name` among `container`'s members, read from the top:
/// `Types.member` finds it by a search.
fn memberDecl(tree: *const Ast, container: Node.Index, name: []const u8) ?Node.Index {
    var buffer: [2]Node.Index = undefined;
    for (tree.fullContainerDecl(&buffer, container).?.ast.members) |member| {
        const decl = tree.fullVarDecl(member) orelse continue;
        if (std.mem.eql(u8, tree.tokenSlice(decl.ast.mut_token + 1), name)) return member;
    }
    return null;
}

/// The function `name` among `container`'s members, read from the top:
/// `Types.member` finds it by a search.
fn memberFn(tree: *const Ast, container: Node.Index, name: []const u8) ?Node.Index {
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

/// The function `name` with no body among `container`'s members.
fn memberProto(tree: *const Ast, container: Node.Index, name: []const u8) ?Node.Index {
    var buffer: [2]Node.Index = undefined;
    for (tree.fullContainerDecl(&buffer, container).?.ast.members) |member| {
        if (tree.nodeTag(member) == .fn_decl) continue;
        var proto_buffer: [1]Node.Index = undefined;
        const proto = tree.fullFnProto(&proto_buffer, member) orelse continue;
        if (std.mem.eql(u8, tree.tokenSlice(proto.name_token orelse continue), name)) return member;
    }
    return null;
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
pub fn captureAt(tree: *const Ast, first: Ast.TokenIndex, name: []const u8) ?struct { index: usize, by_pointer: bool } {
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

/// The nodes `Types.within` gives, by the walk it stands for: `node`, then
/// each child in turn, but what `reach` passes over.
fn gather(arena: Allocator, tree: *const Ast, node: Node.Index, reach: Within.Reach, out: *std.ArrayList(Node.Index)) Allocator.Error!void {
    const tag = tree.nodeTag(node);
    if (reach != .everything and children.isNested(tag)) return;
    if (reach == .no_defers and (tag == .@"defer" or tag == .@"errdefer")) return;
    try out.append(arena, node);
    var nodes: std.ArrayList(Node.Index) = .empty;
    try children.append(arena, tree, node, &nodes);
    for (nodes.items) |child| try gather(arena, tree, child, reach, out);
}

/// Checks that `t.within` and `t.withinEach` give what `gather` does for
/// `node`, and for the statements it holds if it is a block.
fn expectSameWalk(arena: Allocator, t: Types, node: Node.Index) !void {
    var walked: std.ArrayList(Node.Index) = .empty;
    for (std.enums.values(Within.Reach)) |reach| {
        walked.clearRetainingCapacity();
        try gather(arena, t.tree, node, reach, &walked);
        try expectNodes(walked.items, t.within(node, reach));
    }
    var buffer: [2]Node.Index = undefined;
    const statements = t.tree.blockStatements(&buffer, node) orelse return;
    walked.clearRetainingCapacity();
    for (statements) |statement| try gather(arena, t.tree, statement, .no_defers, &walked);
    try expectNodes(walked.items, t.withinEach(statements, .no_defers));
}

fn expectNodes(expected: []const Node.Index, found: Within) !void {
    var nodes = found;
    for (expected) |node| try std.testing.expectEqual(node, nodes.next());
    try std.testing.expectEqual(null, nodes.next());
}

/// Checks that `t.mentions` and `t.mentioning` find the statements of
/// `node`, if it is a block, that a reading of their tokens finds `name`
/// in.
fn expectSameMentions(t: Types, node: Node.Index, name: []const u8) !void {
    const tree = t.tree;
    var buffer: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, node) orelse return;
    var mentioning = t.mentioning(statements, name);
    for (statements, 0..) |statement, k| {
        const written = for (tree.firstToken(statement)..tree.lastToken(statement) + 1) |token| {
            if (tree.tokenTag(@intCast(token)) == .identifier and std.mem.eql(u8, tree.tokenSlice(@intCast(token)), name)) break true;
        } else false;
        try std.testing.expectEqual(written, t.mentions(statement, name));
        if (written) try std.testing.expectEqual(k, mentioning.next());
    }
    try std.testing.expectEqual(null, mentioning.next());
}

test "what is under a node, and the statements that mention a name, are what a walk of the tree finds (#458)" {
    const gpa = std.testing.allocator;
    const sources = [_][:0]const u8{
        @embedFile("types.zig"),
        \\fn f(gpa: Allocator, u: U) !void {
        \\    errdefer { gpa.free(u.a); defer done(); }
        \\    const Kind = union(enum) { a: u8, fn g() !void { try h(); } };
        \\    const Tag = enum(u8) { a, fn g() !void { try h(); } };
        \\    while (next()) |n| : (i += 1) { defer free(n); try use(struct { fn g() void {} }.g, n); }
        \\    defer gpa.destroy(u);
        \\    return try h(Kind, Tag);
        \\}
        \\test { const x = 1; _ = x; }
        \\
        ,
    };
    for (sources) |source| {
        var tree = try Ast.parse(gpa, source, .{});
        defer tree.deinit(gpa);
        try std.testing.expectEqual(0, tree.errors.len);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const arena = arena_state.allocator();
        const t: Types = try .init(arena, &tree);
        try std.testing.expectEqual(tree.nodes.len, t.written.nodes.len);
        for (0..tree.nodes.len) |i| {
            const node: Node.Index = @fromBackingInt(@intCast(i));
            var held: std.ArrayList(Node.Index) = .empty;
            try children.append(arena, &tree, node, &held);
            for (held.items) |child| try std.testing.expectEqual(node.toOptional(), t.parents[@backingInt(child)]);
            try expectSameWalk(arena, t, node);
            for ([_][]const u8{ "t", "tree", "n", "u", "free", "i", "none so named" }) |name| try expectSameMentions(t, node, name);
        }
    }
}

test "the line a node is on is the one counted from the top, whatever order they are asked in (#537)" {
    const gpa = std.testing.allocator;
    const sources = [_][:0]const u8{
        "\n\nconst a = 1; const b = f(\n    a,\n\n    2,\n);\n// the last\nfn f(x: u8, y: u8) u8 {\n    return x +\n        y;\n}",
        "const only = 1;",
        "\nconst last = 1;\n",
    };
    for (sources) |source| {
        var tree = try Ast.parse(gpa, source, .{});
        defer tree.deinit(gpa);
        try std.testing.expectEqual(0, tree.errors.len);
        var arena_state: std.heap.ArenaAllocator = .init(gpa);
        defer arena_state.deinit();
        const t: Types = try .init(arena_state.allocator(), &tree);
        // The last node first, and each of the others after one far from it.
        for (0..tree.nodes.len) |i| for ([_]usize{ tree.nodes.len - 1 - i, i }) |at| {
            const node: Node.Index = @fromBackingInt(@intCast(at));
            const start = tree.tokenStart(tree.firstToken(node));
            try std.testing.expectEqual(std.mem.countScalar(u8, source[0..start], '\n') + 1, try t.line(node));
        };
    }
}

test "a parameter is found by its name, among its function's first 255" {
    const gpa = std.testing.allocator;
    var written: std.ArrayList(u8) = .empty;
    defer written.deinit(gpa);
    try written.appendSlice(gpa, "fn f(self: *S, comptime n: usize, noalias v: anytype, _: u8, fn (inner: u8) void");
    for (5..300) |i| try written.print(gpa, ", p{d}: u8", .{i});
    try written.appendSlice(gpa, ") void {}");
    const source = try written.toOwnedSliceSentinel(gpa, 0);
    defer gpa.free(source);
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    const fn_decl = tree.rootDecls()[0];
    for ([_][]const u8{ "self", "n", "v", "p5", "p254" }, [_]usize{ 0, 1, 2, 5, 254 }) |name, index| {
        const found = parameter(&tree, fn_decl, name).?;
        try std.testing.expectEqual(index, found.index);
        try std.testing.expectEqual(index == 1, found.at_comptime);
        try std.testing.expectEqual(index == 2, found.type_expr == null);
    }
    for ([_][]const u8{ "inner", "S", "p255", "p299" }) |name| try std.testing.expectEqual(null, parameter(&tree, fn_decl, name));
}

test "a prong's capture has the type of the one field the prong is for, inline or not (#551)" {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa,
        \\const U = union(enum) { a: u8, b: u16, c: u32, d: u64 };
        \\fn f(u: U) void {
        \\    switch (u) {
        \\        .a => |plain| use(plain),
        \\        inline .b => |one, tag| use(one, tag),
        \\        inline .c, .d => |either| use(either),
        \\        inline else => |rest| use(rest),
        \\    }
        \\}
    , .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const t: Types = try .init(arena_state.allocator(), &tree);
    const names = [_][]const u8{ "plain", "one", "tag", "either", "rest" };
    const written = [_]?[]const u8{ "u8", "u16", null, null, null };
    var asked: usize = 0;
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .identifier) continue;
        const use: Node.Index = @fromBackingInt(@intCast(i));
        for (names, written) |name, expected| {
            if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(use)), name)) continue;
            asked += 1;
            const found = t.bindingType(use, 0) orelse {
                try std.testing.expectEqual(null, expected);
                continue;
            };
            try std.testing.expectEqualStrings(expected orelse "no type", tree.getNodeSource(found));
        }
    }
    try std.testing.expectEqual(names.len, asked);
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
            for (seen.keys()) |name| try std.testing.expectEqual(read.fieldTypeOf(node, name), searched.fieldTypeOf(node, name));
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
