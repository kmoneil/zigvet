//! What a function's error set, as written, says it can return. Two rules
//! ask: cancel of `error.Canceled`, lost of `error.OutOfMemory`. For
//! cancel, the function and the set may be declared in another file checked
//! in the same run (`Elsewhere`).

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const depth = @import("depth.zig");
const types = @import("types.zig");
const Types = types.Types;
const unrun = @import("unrun.zig");

/// An error a rule asks about, and the set std declares that is that error
/// alone.
pub const Known = enum {
    canceled,
    out_of_memory,

    fn name(k: Known) []const u8 {
        return switch (k) {
            .canceled => "Canceled",
            .out_of_memory => "OutOfMemory",
        };
    }

    fn set(k: Known) []const []const u8 {
        return switch (k) {
            .canceled => &.{ "std", "Io", "Cancelable" },
            .out_of_memory => &.{ "std", "mem", "Allocator", "Error" },
        };
    }
};

/// The error set `fn_decl` is declared to return, as written: `E` of
/// `E!T`. Null for an inferred set (`!T`) and for no error at all.
pub fn setOf(tree: *const Ast, fn_decl: Node.Index) ?Node.Index {
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(fn_decl).node_and_node[0]).?;
    const return_type = proto.ast.return_type.unwrap() orelse return null;
    if (tree.nodeTag(return_type) != .error_union) return null;
    return tree.nodeData(return_type).node_and_node[0];
}

/// Whether `set`, an error set as written, names `known`: in an
/// `error{...}`, as the set std declares (`Io.Cancelable`), by a name the
/// file declares as either (`InitError`, `Client.InitError`), or in a part
/// of a merge (`error{ TlsAlert, EndOfStream } || Io.Cancelable`).
pub fn holds(t: Types, set: Node.Index, known: Known) bool {
    return holdsWithin(t, set, known, 0);
}

fn holdsWithin(t: Types, set: Node.Index, known: Known, within: u8) bool {
    const tree = t.tree;
    if (within > 8) return false;
    switch (tree.nodeTag(set)) {
        .grouped_expression => return holdsWithin(t, tree.nodeData(set).node_and_token[0], known, within + 1),
        .error_set_decl => {
            for (tree.firstToken(set)..tree.lastToken(set) + 1) |token| {
                if (std.mem.eql(u8, tree.tokenSlice(@intCast(token)), known.name())) return true;
            }
            return false;
        },
        .merge_error_sets => {
            const lhs, const rhs = tree.nodeData(set).node_and_node;
            return holdsWithin(t, lhs, known, within + 1) or holdsWithin(t, rhs, known, within + 1);
        },
        .identifier => return holdsWithin(t, t.declaredValue(set) orelse return false, known, within + 1),
        .field_access => {
            if (t.namesStd(set, known.set(), 0)) return true;
            return holdsWithin(t, declaredSet(t, set) orelse return false, known, within + 1);
        },
        else => return false,
    }
}

/// What `name`, a set's name, is declared as in its file: `InitError`, or
/// `Client.InitError` of a type the file declares.
fn declaredSet(t: Types, name: Node.Index) ?Node.Index {
    const tree = t.tree;
    if (tree.nodeTag(name) == .identifier) return t.declaredValue(name);
    const of, const last = tree.nodeData(name).node_and_token;
    const container = t.containerOf(of, 0) orelse return null;
    const decl = t.member(container, .variable, tree.tokenSlice(last)) orelse return null;
    return tree.fullVarDecl(decl).?.ast.init_node.unwrap();
}

/// Whether `set`, an error set as written, is known whole and has no
/// `known`: an `error{...}`, a set std declares that is another error alone,
/// a name for such a set, declared in the same file or in another one
/// checked (`paths.PathError`), or a merge of these. A part that nothing
/// shows may hold it. One from a file that is not checked is taken not to
/// (`Found.unchecked`).
pub fn lacks(arena: Allocator, set: Declared, known: Known) Allocator.Error!bool {
    return lacksWithin(arena, set, known, 0);
}

fn lacksWithin(arena: Allocator, set: Declared, known: Known, within: u8) Allocator.Error!bool {
    const t = set.t;
    const tree = t.tree;
    if (within > 8) return false;
    switch (tree.nodeTag(set.node)) {
        .grouped_expression => return lacksWithin(arena, set.with(tree.nodeData(set.node).node_and_token[0]), known, within + 1),
        .error_set_decl => return !holds(t, set.node, known),
        .merge_error_sets => {
            const lhs, const rhs = tree.nodeData(set.node).node_and_node;
            return try lacksWithin(arena, set.with(lhs), known, within + 1) and try lacksWithin(arena, set.with(rhs), known, within + 1);
        },
        .identifier, .field_access => {
            for (std.enums.values(Known)) |one| if (t.namesStd(set.node, one.set(), 0)) return one != known;
            if (set.across) |across| if (try across.constant(arena, tree, set.node)) |found| return switch (found) {
                .declared => |there| lacksWithin(arena, there, known, within + 1),
                .unchecked => true,
            };
            return lacksWithin(arena, set.with(declaredSet(t, set.node) orelse return false), known, within + 1);
        },
        else => return false,
    }
}

/// A function or an error set of a file checked, with what reads the names
/// written in it.
pub const Declared = struct {
    t: Types,
    across: ?Elsewhere,
    node: Node.Index,

    /// `node` of the same file.
    pub fn with(d: Declared, node: Node.Index) Declared {
        return .{ .t = d.t, .across = d.across, .node = node };
    }
};

/// What a name written in one file leads to in another.
pub const Found = union(enum) {
    declared: Declared,
    /// Something of a file imported by path that is not among those
    /// checked, which cannot be read. A rule that asks takes it for what
    /// keeps a report out: it misses rather than reports.
    unchecked,
};

/// The files of a run, for what one of them declares and another names.
/// Each is parsed when it is first asked about, and kept: a run asks about
/// few of its files, or none, and to read the sets of every one before any
/// is checked would cost each run the types of them all.
pub const Files = struct {
    /// Holds what is parsed until the run ends.
    arena: Allocator,
    /// The text of each file, null for one that could not be read.
    texts: []const ?[:0]const u8,
    parsed: []Parsed,

    const Parsed = union(enum) { unasked, unreadable, types: Types };

    pub fn init(arena: Allocator, texts: []const ?[:0]const u8) Allocator.Error!Files {
        const parsed = try arena.alloc(Parsed, texts.len);
        @memset(parsed, .unasked);
        return .{ .arena = arena, .texts = texts, .parsed = parsed };
    }

    /// The types of `file`. Null for one that does not parse.
    fn typesOf(f: *Files, file: usize) Allocator.Error!?Types {
        const parsed = &f.parsed[file];
        if (parsed.* == .unasked) parsed.* = if (try f.parse(file)) |t| .{ .types = t } else .unreadable;
        return switch (parsed.*) {
            .types => |t| t,
            .unasked, .unreadable => null,
        };
    }

    fn parse(f: *Files, file: usize) Allocator.Error!?Types {
        const text = f.texts[file] orelse return null;
        const tree = try f.arena.create(Ast);
        tree.* = switch (try depth.parse(f.arena, text)) {
            .tree => |parsed| parsed,
            .too_deep => return null,
        };
        return if (tree.errors.len > 0) null else try .init(f.arena, tree);
    }
};

/// What the files checked declare, and how the names of one of them, `file`,
/// reach it.
pub const Elsewhere = struct {
    files: *Files,
    resolver: *unrun.Resolver,
    file: usize,

    /// The function that `fn_expr`, written in this file, calls, where
    /// another file checked declares it: one reached through the constants
    /// that import it (`paths.read(...)`), or a method of a type another
    /// file declares, the receiver's type as this file writes it
    /// (`store: *Store`). Null for one nothing shows.
    pub fn function(e: Elsewhere, arena: Allocator, t: Types, fn_expr: Node.Index) Allocator.Error!?Found {
        const tree = t.tree;
        if (try e.member(arena, tree, fn_expr, &.{}, .function)) |found| return found;
        if (tree.nodeTag(fn_expr) != .field_access) return null;
        const receiver, const name = tree.nodeData(fn_expr).node_and_token;
        const type_expr = t.typeOf(receiver, 0) orelse return null;
        return e.member(arena, tree, types.pointee(tree, type_expr) orelse type_expr, &.{tree.tokenSlice(name)}, .function);
    }

    /// What the constant that `node`, written in this file, names is set
    /// to, where another file checked declares it.
    fn constant(e: Elsewhere, arena: Allocator, tree: *const Ast, node: Node.Index) Allocator.Error!?Found {
        const found = try e.member(arena, tree, node, &.{}, .variable) orelse return null;
        const decl = switch (found) {
            .declared => |declared| declared,
            .unchecked => return .unchecked,
        };
        return .{ .declared = decl.with(decl.t.tree.fullVarDecl(decl.node).?.ast.init_node.unwrap() orelse return null) };
    }

    /// The member of `kind` that `node`, a name written in this file, and
    /// `then`, the names after it, lead to in another.
    fn member(e: Elsewhere, arena: Allocator, tree: *const Ast, node: Node.Index, then: []const []const u8, kind: types.Kind) Allocator.Error!?Found {
        const place = switch (try e.resolver.leadElsewhere(arena, e.file, tree, node) orelse return null) {
            .unchecked => return .unchecked,
            .place => |place| place,
        };
        const names = try std.mem.concat(arena, []const u8, &.{ place.names, then });
        if (names.len == 0) return null;
        const t = try e.files.typesOf(place.file) orelse return null;
        var container: Node.Index = .root;
        for (names[0 .. names.len - 1]) |name| container = typeNamed(t, container, name) orelse return null;
        return .{ .declared = .{
            .t = t,
            .across = .{ .files = e.files, .resolver = e.resolver, .file = place.file },
            .node = t.member(container, kind, names[names.len - 1]) orelse return null,
        } };
    }
};

/// The type `container` declares as `name`, or gives that name.
fn typeNamed(t: Types, container: Node.Index, name: []const u8) ?Node.Index {
    const decl = t.member(container, .variable, name) orelse return null;
    const value = t.tree.fullVarDecl(decl).?.ast.init_node.unwrap() orelse return null;
    var buffer: [2]Node.Index = undefined;
    return if (t.tree.fullContainerDecl(&buffer, value) != null) value else t.containerOf(value, 0);
}

test holds {
    const gpa = std.testing.allocator;
    const source =
        \\const std = @import("std");
        \\const Allocator = std.mem.Allocator;
        \\const Own = error{ Bad, OutOfMemory };
        \\const S = struct { const Error = Own || error{Worse}; };
        \\fn a() error{OutOfMemory}!void {}
        \\fn b() Allocator.Error!void {}
        \\fn c() (error{Bad} || std.mem.Allocator.Error)!void {}
        \\fn d() S.Error!void {}
        \\fn e() error{Bad}!void {}
        \\fn f() std.Io.Cancelable!void {}
        \\fn g() !void {}
        \\fn h() void {}
        \\fn i() other.Error!void {}
    ;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const t: Types = try .init(arena_state.allocator(), &tree);
    var memory: std.ArrayList(u8) = .empty;
    var canceled: std.ArrayList(u8) = .empty;
    for (tree.rootDecls()) |decl| {
        if (tree.nodeTag(decl) != .fn_decl) continue;
        const set = setOf(&tree, decl) orelse continue;
        const name = types.fnName(&tree, decl);
        if (holds(t, set, .out_of_memory)) try memory.appendSlice(arena_state.allocator(), name);
        if (holds(t, set, .canceled)) try canceled.appendSlice(arena_state.allocator(), name);
    }
    try std.testing.expectEqualStrings("abcd", memory.items);
    try std.testing.expectEqualStrings("f", canceled.items);
}
