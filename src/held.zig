//! What holds the memory a call takes, and whether the function it is in
//! gives that back, for hoard (#492).
//!
//! Memory is held by the local or the place the call's result is stored
//! in, by a field of the initializer it is written in (`t.b` of `const t:
//! T = .{ .b = try gpa.dupe(u8, s) };`), or by the container it is put
//! into (an item of `list` for `list.append(gpa, try gpa.dupe(u8, s))`).
//!
//! A function gives back a place it frees, destroys, deinits, resets or
//! clears, and what is in that place; and a container's items when what it
//! frees came out of the container: the capture of a loop over
//! `list.items`, `list.items[i]`, `list.pop()`. Not in an `errdefer`,
//! which runs only on failure. What a function of the file does with a
//! parameter, a call to it does with the argument, so `defer drop(&t);`
//! gives back what `drop` does.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const ints = @import("ints.zig");
const kept = @import("kept.zig");
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;

/// What gives memory back, called on what holds it or with it.
const releasing = [_][]const u8{ "free", "destroy", "deinit", "reset", "clearAndFree", "clearRetainingCapacity", "shrinkAndFree", "shrinkRetainingCapacity" };

/// The methods of std's containers that take memory with the allocator
/// they are given, for the container they are called on.
const growing = [_][]const u8{
    "addManyAsArray",      "addManyAsSlice",             "addOne",               "append",   "appendNTimes", "appendSlice",
    "ensureTotalCapacity", "ensureTotalCapacityPrecise", "ensureUnusedCapacity", "fetchPut", "getOrPut",     "getOrPutValue",
    "insert",              "insertSlice",                "print",                "put",      "putNoClobber", "replaceRange",
    "resize",              "setCapacity",
};

/// Those whose result is memory of its own, that a `deinit` of what they
/// are called on leaves.
const detaching = [_][]const u8{ "clone", "toOwnedSlice", "toOwnedSliceSentinel" };

pub fn isGrowing(name: []const u8) bool {
    return oneOf(name, &growing) or oneOf(name, &detaching);
}

/// How far calls to the file's own functions, and locals stored in other
/// places, are followed.
const deepest = 4;

/// Reads the functions of one file, each once.
pub const Reader = struct {
    arena: Allocator,
    t: Types,
    known: std.AutoHashMapUnmanaged(Node.Index, Released) = .empty,
    /// The names each function asked of by `movedOn` uses, and where.
    uses: std.AutoHashMapUnmanaged(Node.Index, Uses) = .empty,

    const Uses = std.StringHashMapUnmanaged(std.ArrayList(Node.Index));

    /// What `fn_decl` gives back.
    pub fn released(r: *Reader, fn_decl: Node.Index, depth: u8) Allocator.Error!Released {
        if (r.known.get(fn_decl)) |done| return done;
        if (depth > deepest) return .{};
        // One that calls itself gives back what the rest of it does.
        try r.known.put(r.arena, fn_decl, .{});
        var found: Released = .{};
        const tree = r.t.tree;
        var nodes = r.t.within(tree.nodeData(fn_decl).node_and_node[1], .everything);
        while (nodes.next()) |node| {
            if (tree.nodeTag(node) == .@"errdefer") {
                nodes.skip(node);
                continue;
            }
            var buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&buffer, node) orelse continue;
            if (releases(tree, call)) {
                try r.add(&found, tree.nodeData(call.ast.fn_expr).node_and_token[0]);
                for (call.ast.params) |param| try r.add(&found, param);
            } else try r.through(&found, call, depth);
        }
        try r.known.put(r.arena, fn_decl, found);
        return found;
    }

    /// Adds `node`, which a call gives back, to `found`, and the container
    /// it came out of.
    fn add(r: *Reader, found: *Released, node: Node.Index) Allocator.Error!void {
        const tree = r.t.tree;
        const n = place(tree, node);
        const name = try r.nameOf(n);
        try found.places.put(r.arena, name, {});
        // `gpa.free(list.items)` frees the list, not its items.
        if (tree.nodeTag(n) != .field_access) if (container(tree, n) orelse r.madeFrom(n)) |from| try r.addContainer(found, from);
        const root = kept.rootOf(tree, n) orelse return;
        const from = place(tree, source(r.t, root) orelse return);
        // `if (x) |v| gpa.free(v.name);` frees `x.name`.
        const rest = name[tree.tokenSlice(tree.nodeMainToken(root)).len..];
        try found.places.put(r.arena, try r.arena.print("{s}{s}", .{ try r.nameOf(from), rest }), {});
        try r.addContainer(found, from);
    }

    /// Adds to `found` the containers that `node` reads an item of, or all
    /// of them: `list` for `list.items[i]`, `list.items`, `list.pop()`, and
    /// for `it.next()` with `var it = list.iterator();`.
    fn addContainer(r: *Reader, found: *Released, node: Node.Index) Allocator.Error!void {
        const tree = r.t.tree;
        var n = place(tree, node);
        for (0..8) |_| {
            try found.items.put(r.arena, try r.nameOf(n), {});
            n = place(tree, container(tree, n) orelse r.madeFrom(n) orelse return);
        }
    }

    /// What the local `node` is made from, when that reads a container.
    fn madeFrom(r: *Reader, node: Node.Index) ?Node.Index {
        if (r.t.tree.nodeTag(node) != .identifier) return null;
        return container(r.t.tree, place(r.t.tree, r.t.localInit(node) orelse return null));
    }

    /// Adds to `found` what `call` gives back of its arguments, when it is
    /// to one of the file's functions.
    fn through(r: *Reader, found: *Released, call: Ast.full.Call, depth: u8) Allocator.Error!void {
        const tree = r.t.tree;
        const fn_decl, const offset = r.t.callee(call.ast.fn_expr) orelse return;
        const inside = try r.released(fn_decl, depth + 1);
        if (inside.places.count() == 0) return;
        if (offset == 1) try r.throughParam(found, inside, fn_decl, 0, tree.nodeData(call.ast.fn_expr).node_and_token[0]);
        for (call.ast.params, offset..) |param, at| try r.throughParam(found, inside, fn_decl, at, param);
    }

    /// Adds to `found` what a function that gives back `inside` does of its
    /// parameter `at`, given `argument`.
    fn throughParam(r: *Reader, found: *Released, inside: Released, fn_decl: Node.Index, at: usize, argument: Node.Index) Allocator.Error!void {
        const name = paramName(r.t.tree, fn_decl, at) orelse return;
        const given = place(r.t.tree, argument);
        // One that gives back more than this is taken to give back all.
        if (inside.places.count() > 64) return r.add(found, given);
        for ([_]*const Released.Names{ &inside.places, &inside.items }, [_]*Released.Names{ &found.places, &found.items }) |from, to| {
            var each = from.keyIterator();
            while (each.next()) |written| {
                const rest = std.mem.cutPrefix(u8, written.*, name) orelse continue;
                if (rest.len > 0 and rest[0] != '.' and rest[0] != '[') continue;
                try to.put(r.arena, try r.arena.print("{s}{s}", .{ try r.nameOf(given), rest }), {});
            }
        }
        if (inside.places.contains(name)) try r.add(found, given);
    }

    /// `node` as written, without what goes through a pointer or an
    /// optional: `c.name` for `c.*.name` and `c.?.name`.
    fn nameOf(r: *Reader, node: Node.Index) Allocator.Error![]const u8 {
        const text = r.t.tree.getNodeSource(node);
        if (std.mem.find(u8, text, ".*") == null and std.mem.find(u8, text, ".?") == null) return text;
        return std.mem.replaceOwned(u8, r.arena, try std.mem.replaceOwned(u8, r.arena, text, ".*", ""), ".?", "");
    }

    /// Whether `fn_decl` gives back the memory that `node` in it, a call,
    /// takes from the allocator `from`, or nothing says it does not: a
    /// function that cannot be read has it.
    pub fn givesBack(r: *Reader, fn_decl: Node.Index, node: Node.Index, from: Node.Index) Allocator.Error!bool {
        var moves: Moves = .{ .fn_decl = fn_decl, .all = try r.released(fn_decl, 0), .from = try r.nameOf(from) };
        if (receiverOf(r.t.tree, node)) |receiver| if (try r.holds(moves, receiver)) return true;
        return r.held(&moves, node, 0);
    }

    /// Whether the function gives back the place `node`, which is not the
    /// allocator: `list.deinit(gpa)` names that too.
    fn holds(r: *Reader, moves: Moves, node: Node.Index) Allocator.Error!bool {
        const name = try r.nameOf(place(r.t.tree, node));
        return !std.mem.eql(u8, name, moves.from) and moves.all.holds(name);
    }

    /// What is asked of one function for one call, and the locals already
    /// followed, each once.
    const Moves = struct { fn_decl: Node.Index, all: Released, from: []const u8, followed: Released.Names = .empty };

    /// Whether what holds the value of `node` is given back.
    fn held(r: *Reader, moves: *Moves, node: Node.Index, depth: u8) Allocator.Error!bool {
        return switch (try r.holderOf(node)) {
            .nothing => false,
            .place => |to| moves.all.holds(to.name) or try r.movedOn(moves, to.root, depth),
            .item => |of| r.itemGivenBack(moves.all, of),
            .handed => |to| r.handedOver(moves.*, to, depth),
        };
    }

    /// Whether `all` gives back an item of the container `of`: by itself,
    /// with what holds the container, or with a container that is not
    /// std's, whose `deinit` may give back its items too.
    fn itemGivenBack(r: *Reader, all: Released, of: Node.Index) Allocator.Error!bool {
        const name = try r.nameOf(of);
        if (all.items.contains(name)) return true;
        if (!all.holds(name)) return false;
        if (!all.places.contains(name)) return true;
        return if (r.t.typeOf(of, 0)) |type_expr| fromStd(r.t, type_expr, 0) == .no else false;
    }

    /// Whether the function gives back memory handed to a call as it is
    /// made, or, past the first `depth`, held by a local that is.
    fn handedOver(r: *Reader, moves: Moves, to: Handed, depth: u8) Allocator.Error!bool {
        const tree = r.t.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, to.call).?;
        const fn_decl, const offset = r.t.callee(call.ast.fn_expr) orelse {
            if (fromStd(r.t, call.ast.fn_expr, 0) != .no) return false;
            // A local that a function reads is still the caller's to free,
            // unless the function is handed an allocator to free it with.
            if (depth == 0) return true;
            for (call.ast.params) |param| if (std.mem.eql(u8, try r.nameOf(place(tree, param)), moves.from)) return true;
            return false;
        };
        const inside = try r.released(fn_decl, 1);
        if (paramName(tree, fn_decl, to.param + offset)) |name| if (inside.holds(name)) return true;
        // `bag.add(try gpa.dupe(u8, s))`, with `defer bag.deinit(gpa);`.
        if (depth > 0) return false;
        if (receiverOf(tree, to.call)) |receiver| if (try r.holds(moves, receiver)) return true;
        for (call.ast.params) |param| if (try r.holds(moves, param)) return true;
        return false;
    }

    /// Whether the local `name` is stored in a place or a container that
    /// the function gives back, or handed to a function that does.
    fn movedOn(r: *Reader, moves: *Moves, name: []const u8, depth: u8) Allocator.Error!bool {
        if (depth >= deepest or (try moves.followed.getOrPut(r.arena, name)).found_existing) return false;
        const uses = try r.usesIn(moves.fn_decl);
        for ((uses.get(name) orelse return false).items) |use| {
            if (try r.held(moves, use, depth + 1)) return true;
        }
        return false;
    }

    /// Every name `fn_decl` uses, gathered at the first question.
    fn usesIn(r: *Reader, fn_decl: Node.Index) Allocator.Error!Uses {
        if (r.uses.get(fn_decl)) |done| return done;
        const tree = r.t.tree;
        var found: Uses = .empty;
        var nodes = r.t.within(tree.nodeData(fn_decl).node_and_node[1], .everything);
        while (nodes.next()) |node| {
            if (tree.nodeTag(node) != .identifier) continue;
            const entry = try found.getOrPutValue(r.arena, tree.tokenSlice(tree.nodeMainToken(node)), .empty);
            try entry.value_ptr.append(r.arena, node);
        }
        try r.uses.put(r.arena, fn_decl, found);
        return found;
    }

    /// Memory handed to a function: the call, and the argument's place.
    const Handed = struct { call: Node.Index, param: usize };

    const Holder = union(enum) {
        nothing,
        /// A place, as `nameOf` writes it, and the name it starts with.
        place: struct { name: []const u8, root: []const u8 },
        /// The container it is an item of.
        item: Node.Index,
        handed: Handed,
    };

    /// What holds the value of `node`: see the top.
    fn holderOf(r: *Reader, node: Node.Index) Allocator.Error!Holder {
        const tree = r.t.tree;
        // The fields between the value and what holds it, the last first.
        var fields: std.ArrayList([]const u8) = .empty;
        var child = node;
        while (r.t.parents[@backingInt(child)].unwrap()) |parent| {
            switch (tree.nodeTag(parent)) {
                .assign => {
                    const lhs, const rhs = tree.nodeData(parent).node_and_node;
                    if (rhs != child or syntax.isName(tree, lhs, "_")) return .nothing;
                    return r.placed(place(tree, lhs), fields.items);
                },
                .@"break" => {
                    child = labelled(r.t, parent) orelse return .nothing;
                    continue;
                },
                else => {},
            }
            if (tree.fullVarDecl(parent)) |decl| {
                const name = tree.tokenSlice(decl.ast.mut_token + 1);
                return .{ .place = .{ .name = try r.path(name, fields.items), .root = name } };
            }
            if (argumentOf(tree, parent, child)) |param| return r.handed(parent, param);
            if (fieldOf(tree, parent, child)) |name| {
                if (name.len > 0) try fields.append(r.arena, name);
            } else if (!passes(tree, parent, child)) return .nothing;
            child = parent;
        }
        return .nothing;
    }

    /// The holder that `lhs`, assigned to, is: an item of a container for
    /// `list.items[i]` and for what `list.addOne(gpa)` gave.
    fn placed(r: *Reader, lhs: Node.Index, fields: []const []const u8) Allocator.Error!Holder {
        const tree = r.t.tree;
        const root = kept.rootOf(tree, lhs) orelse return .nothing;
        var at = lhs;
        while (at != root) : (at = inner(tree, at)) {
            if (tree.nodeTag(at) == .array_access) return .{ .item = place(tree, container(tree, at).?) };
        }
        if (r.t.localInit(root)) |init| {
            const made = place(tree, init);
            if (growsWith(tree, made)) |list| return .{ .item = list };
        }
        return .{ .place = .{ .name = try r.path(try r.nameOf(lhs), fields), .root = tree.tokenSlice(tree.nodeMainToken(root)) } };
    }

    /// The holder that the call `call` is of its argument `param`.
    fn handed(r: *Reader, call: Node.Index, param: usize) Holder {
        const tree = r.t.tree;
        var buffer: [1]Node.Index = undefined;
        const fn_expr = tree.fullCall(&buffer, call).?.ast.fn_expr;
        if (r.t.callee(fn_expr) == null) if (growsWith(tree, call)) |list| return .{ .item = list };
        return .{ .handed = .{ .call = call, .param = param } };
    }

    /// `name` and `fields`, the last first, as a place is written.
    fn path(r: *Reader, name: []const u8, fields: []const []const u8) Allocator.Error![]const u8 {
        var text: std.ArrayList(u8) = .empty;
        try text.appendSlice(r.arena, name);
        var i = fields.len;
        while (i > 0) {
            i -= 1;
            try text.append(r.arena, '.');
            try text.appendSlice(r.arena, fields[i]);
        }
        return text.items;
    }
};

/// What a function gives back: places, by name, and the containers whose
/// items it does.
pub const Released = struct {
    places: Names = .empty,
    items: Names = .empty,

    const Names = std.StringHashMapUnmanaged(void);

    /// Whether `name`, or a place it is in, is given back.
    fn holds(all: Released, name: []const u8) bool {
        for (name, 0..) |c, i| {
            if ((c == '.' or c == '[') and all.places.contains(name[0..i])) return true;
        }
        return all.places.contains(name);
    }
};

pub const Origin = enum { no, testing, yes };

/// Whether `node`, a function or a type as written, is the standard
/// library's: a path from `@import("std")` or a name set to one, with the
/// calls that make a type on the way (`std.ArrayList(u8)`). What is in
/// `std.testing` is told apart.
pub fn fromStd(t: Types, node: Node.Index, depth: u8) Origin {
    const tree = t.tree;
    if (depth > 8) return .no;
    var n = node;
    var testing = false;
    while (true) {
        var buffer: [1]Node.Index = undefined;
        if (tree.fullCall(&buffer, n)) |call| {
            n = call.ast.fn_expr;
            continue;
        }
        switch (tree.nodeTag(n)) {
            .grouped_expression => n = tree.nodeData(n).node_and_token[0],
            .field_access => {
                const lhs, const name = tree.nodeData(n).node_and_token;
                testing = testing or std.mem.eql(u8, tree.tokenSlice(name), "testing");
                n = lhs;
            },
            .identifier => {
                const of: Origin = if (syntax.isName(tree, n, "std")) .yes else fromStd(t, t.localInit(n) orelse t.declaredValue(n) orelse return .no, depth + 1);
                return if (of == .yes and testing) .testing else of;
            },
            .builtin_call_two, .builtin_call_two_comma => return if (std.mem.eql(u8, tree.getNodeSource(n), "@import(\"std\")")) .yes else .no,
            else => return .no,
        }
    }
}

/// The name of the parameter `at` of `fn_decl`.
pub fn paramName(tree: *const Ast, fn_decl: Node.Index, at: usize) ?[]const u8 {
    var buffer: [1]Node.Index = undefined;
    var params = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?.iterate(tree);
    var i: usize = 0;
    while (params.next()) |param| : (i += 1) {
        if (i == at) return tree.tokenSlice(param.name_token orelse return null);
    }
    return null;
}

fn releases(tree: *const Ast, call: Ast.full.Call) bool {
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return false;
    return oneOf(tree.tokenSlice(tree.nodeData(call.ast.fn_expr).node_and_token[1]), &releasing);
}

/// The container that `node`, a call, grows, when that is what its method
/// does.
fn growsWith(tree: *const Ast, node: Node.Index) ?Node.Index {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return null;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
    const name = tree.tokenSlice(method);
    if (!oneOf(name, &growing) and !std.mem.endsWith(u8, name, "AssumeCapacity")) return null;
    return place(tree, receiver);
}

/// What `node`, a call that takes memory, is called on, unless what it
/// takes is apart from that.
fn receiverOf(tree: *const Ast, node: Node.Index) ?Node.Index {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return null;
    if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
    return if (oneOf(tree.tokenSlice(method), &detaching)) null else receiver;
}

/// `node` without `&`, `try`, parentheses, `.*` and `.?` around it.
fn place(tree: *const Ast, node: Node.Index) Node.Index {
    var n = node;
    while (true) switch (tree.nodeTag(n)) {
        .grouped_expression => n = tree.nodeData(n).node_and_token[0],
        .unwrap_optional => n = tree.nodeData(n).node_and_token[0],
        .address_of, .@"try", .deref => n = tree.nodeData(n).node,
        else => return n,
    };
}

/// What the place `node` is a part of.
fn inner(tree: *const Ast, node: Node.Index) Node.Index {
    return switch (tree.nodeTag(node)) {
        .array_access => tree.nodeData(node).node_and_node[0],
        .deref => tree.nodeData(node).node,
        else => tree.nodeData(node).node_and_token[0],
    };
}

/// What `node` reads one item or all the items of: `list` of `list.items`,
/// `list.items[i]`, `list.items[a..b]` and `list.pop()`.
fn container(tree: *const Ast, node: Node.Index) ?Node.Index {
    if (tree.fullSlice(node)) |slice| return itemsOf(tree, slice.ast.sliced);
    var buffer: [1]Node.Index = undefined;
    if (tree.fullCall(&buffer, node)) |call| {
        if (tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
        return tree.nodeData(call.ast.fn_expr).node_and_token[0];
    }
    if (tree.nodeTag(node) == .array_access) return itemsOf(tree, tree.nodeData(node).node_and_node[0]);
    const list = itemsOf(tree, node);
    return if (list == node) null else list;
}

/// `list` of `list.items`, or `node` itself.
fn itemsOf(tree: *const Ast, node: Node.Index) Node.Index {
    if (tree.nodeTag(node) != .field_access) return node;
    const list, const field = tree.nodeData(node).node_and_token;
    return if (std.mem.eql(u8, tree.tokenSlice(field), "items")) list else node;
}

/// What the name `use` is an item of, or was taken out of, when a loop or
/// an `if` around it binds it: `list.items` for `for (list.items) |x|`.
fn source(t: Types, use: Node.Index) ?Node.Index {
    const tree = t.tree;
    const name = tree.tokenSlice(tree.nodeMainToken(use));
    var up = t.parents[@backingInt(use)].unwrap();
    while (up) |parent| : (up = t.parents[@backingInt(parent)].unwrap()) {
        switch (tree.nodeTag(parent)) {
            .fn_decl => return null,
            .for_simple, .@"for" => {
                const full = tree.fullFor(parent).?;
                const capture = types.captureAt(tree, full.payload_token, name) orelse continue;
                return if (capture.index < full.ast.inputs.len) full.ast.inputs[capture.index] else null;
            },
            .while_simple, .while_cont, .@"while" => {
                const full = tree.fullWhile(parent).?;
                if (types.captureAt(tree, full.payload_token orelse continue, name) != null) return full.ast.cond_expr;
            },
            .if_simple, .@"if" => {
                const full = tree.fullIf(parent).?;
                if (types.captureAt(tree, full.payload_token orelse continue, name) != null) return full.ast.cond_expr;
            },
            else => {},
        }
    }
    return null;
}

/// The block that `node`, a `break` with a label, ends.
fn labelled(t: Types, node: Node.Index) ?Node.Index {
    const tree = t.tree;
    const label = tree.nodeData(node).opt_token_and_opt_node[0].unwrap() orelse return null;
    var up = t.parents[@backingInt(node)].unwrap();
    while (up) |parent| : (up = t.parents[@backingInt(parent)].unwrap()) {
        const first = tree.firstToken(parent);
        switch (tree.nodeTag(parent)) {
            .fn_decl => return null,
            .block, .block_semicolon, .block_two, .block_two_semicolon => {},
            else => continue,
        }
        if (tree.tokenTag(first) == .identifier and std.mem.eql(u8, tree.tokenSlice(first), tree.tokenSlice(label))) return parent;
    }
    return null;
}

/// The place of `child` among the arguments of `parent`, a call.
fn argumentOf(tree: *const Ast, parent: Node.Index, child: Node.Index) ?usize {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, parent) orelse return null;
    return std.mem.findScalar(Node.Index, call.ast.params, child);
}

/// The field of `parent`, a struct initializer, that `child` is the value
/// of; empty for an element of an array's.
fn fieldOf(tree: *const Ast, parent: Node.Index, child: Node.Index) ?[]const u8 {
    var buffer: [2]Node.Index = undefined;
    if (tree.fullStructInit(&buffer, parent)) |init| {
        if (std.mem.findScalar(Node.Index, init.ast.fields, child) == null) return null;
        return tree.tokenSlice(tree.firstToken(child) - 2);
    }
    const init = tree.fullArrayInit(&buffer, parent) orelse return null;
    return if (std.mem.findScalar(Node.Index, init.ast.elements, child) == null) null else "";
}

/// Whether the value of `parent` is that of `child`, in it, or may be.
fn passes(tree: *const Ast, parent: Node.Index, child: Node.Index) bool {
    return switch (tree.nodeTag(parent)) {
        .@"try", .grouped_expression, .@"catch", .@"orelse" => true,
        .if_simple, .@"if" => tree.fullIf(parent).?.ast.cond_expr != child,
        .switch_case_one, .switch_case_inline_one, .switch_case, .switch_case_inline => tree.fullSwitchCase(parent).?.ast.target_expr == child,
        .@"switch", .switch_comma => true,
        else => false,
    };
}

fn oneOf(name: []const u8, names: []const []const u8) bool {
    for (names) |n| if (std.mem.eql(u8, name, n)) return true;
    return false;
}
