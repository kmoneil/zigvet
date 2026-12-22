//! Rule sixteen, flush: a buffered file or stream writer written to and
//! never flushed.
//!
//!     var buf: [256]u8 = undefined;
//!     var fw = std.Io.File.stdout().writerStreaming(io, &buf);
//!     try fw.interface.print("hello from greet\n", .{});
//!
//! The writer collects what it is given in `buf`, and only `flush` (or
//! `end`, for a file) sends it on. Here the function returns, `fw` goes
//! with it, and the line is never written. It compiles clean in every
//! build mode, prints nothing and reports nothing. Code in the shape of the
//! old API, where `std.io.getStdOut().writer()` wrote straight through,
//! reads the same.
//!
//! What is a writer is a `var` local made by a call to a method named
//! `writer` or `writerStreaming`, or by `File.Writer.init` or
//! `.initStreaming`, whose last argument, the buffer, is not `&.{}`, and
//! written through its `interface` later: a call on `fw.interface`, or on
//! a local made with `&fw.interface`, other than `flush`. It is reported at
//! the declaration when nothing after it in its block flushes it
//! (`fw.interface.flush()`, `w.flush()` through such a local, or the
//! writer's own `fw.flush()` or `fw.end()`, in a `defer` or not) or hands
//! it on: `&fw`, `&fw.interface` or such a local passed to a call, stored,
//! or returned.
//!
//! A writer the function does flush, on one way out and not on another, is
//! reported at the `return` that leaves without it (#424):
//!
//!     try w.print("ok    checked\n", .{});
//!     if (bad()) {
//!         try w.print("FAIL  this line is never written\n", .{});
//!         return 1;
//!     }
//!     try w.flush();
//!     return 0;
//!
//! That is a `return` of anything but an error, reached with something
//! written and nothing after it that flushes the writer or hands it on, in
//! a function that flushes it by hand somewhere and in no `defer`. What is
//! on the way to a `return` is what comes before it in its block and in the
//! blocks around it, whichever of their branches it is in: a flush in any
//! of them counts, so a path that may have flushed is left alone.
//!
//! Not reported: an unbuffered writer (`&.{}`), which writes straight
//! through; `Allocating` and `fixed` writers, whose buffer is the result; a
//! reader (`.init` of a type other than `File.Writer`); a writer handed
//! to a call, which only the callee can judge; and a `return` of an error,
//! after which what was written is seldom wanted.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");
const expect = @import("expect.zig");
const kept = @import("kept.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const types = @import("types.zig");
const unlock = @import("unlock.zig");

/// Appends a finding for every buffered writer written to and never
/// flushed or handed on, and for each `return` that leaves one unflushed
/// which another way out flushes. Everything is allocated with `arena`.
pub fn check(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    var parents: []const Node.OptionalIndex = &.{};
    for (0..tree.nodes.len) |i| {
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, @fromBackingInt(@intCast(i))) orelse continue;
        var block: Block = .{ .arena = arena, .tree = tree, .statements = statements };
        try block.declared();
        if (block.writers.items.len == 0) continue;
        try block.read();
        try block.report(findings, &parents);
    }
}

/// A writer by its name, the locals that point at its interface, and the
/// buffer it was given, as written.
const Writer = struct {
    name: []const u8,
    aliases: []const []const u8,
    buffer: []const u8,
};

/// A buffered writer a block declares, and what the block does with it
/// after.
const Made = struct {
    name: []const u8,
    /// Its name where it is declared.
    token: Ast.TokenIndex,
    /// The buffer it was given, as written.
    buffer: []const u8,
    /// Its statement's place in the block.
    at: usize,
    written: bool = false,
    /// Flushed or handed on somewhere.
    settled: bool = false,
    /// The first flush of it outside a `defer`.
    flushed: ?Node.Index = null,
    /// Whether a `defer` flushes it or hands it on, which covers every
    /// way out.
    deferred: bool = false,
};

/// A name one of a block's writers goes by: its own, or that of a local
/// made with `&fw.interface`, and where the name is declared.
const Named = struct {
    name: []const u8,
    token: Ast.TokenIndex,
    writer: u32,
    alias: bool,

    /// By name, then by where it is declared: two blocks inside the one
    /// read may each give a local the same name.
    fn before(_: void, a: Named, b: Named) bool {
        return switch (std.mem.order(u8, a.name, b.name)) {
            .lt => true,
            .gt => false,
            .eq => a.token < b.token,
        };
    }

    /// What `name` names where token `at` uses it: the last of that name
    /// declared before it. `names` is sorted, and searched by halves: the
    /// names are text from outside, so nothing is hashed.
    fn find(names: []const Named, name: []const u8, at: Ast.TokenIndex) ?Named {
        var low: usize = 0;
        var high = names.len;
        while (low < high) {
            const mid = low + (high - low) / 2;
            const sooner = switch (std.mem.order(u8, names[mid].name, name)) {
                .lt => true,
                .gt => false,
                .eq => names[mid].token <= at,
            };
            if (sooner) low = mid + 1 else high = mid;
        }
        if (low == 0 or !std.mem.eql(u8, names[low - 1].name, name)) return null;
        return names[low - 1];
    }
};

/// How many of one block's writers have their ways out walked (#424).
/// Each walk reads the rest of the block, and a block that declares
/// writers by the thousand is not one anybody wrote (#443).
const walked_writers = 16;

/// The buffered writers a block declares, read in one pass over what
/// follows the first of them, whatever their number (#443).
const Block = struct {
    arena: Allocator,
    tree: *const Ast,
    statements: []const Node.Index,
    writers: std.ArrayList(Made) = .empty,
    /// Every node of the statements after the first writer, in source
    /// order, `defer`s included, but not nested functions and types.
    nodes: std.ArrayList(Node.Index) = .empty,
    /// The names the writers go by, sorted.
    names: std.ArrayList(Named) = .empty,
    /// Whether a `return` is among `nodes`.
    returns: bool = false,

    /// Gathers the writers the block's own statements declare.
    fn declared(b: *Block) Allocator.Error!void {
        const tree = b.tree;
        for (b.statements, 0..) |statement, at| {
            const decl = tree.fullVarDecl(statement) orelse continue;
            if (tree.tokenTag(decl.ast.mut_token) != .keyword_var) continue;
            const init = decl.ast.init_node.unwrap() orelse continue;
            const buffer_arg = bufferOf(tree, init, decl.ast.type_node) orelse continue;
            try b.writers.append(b.arena, .{
                .name = tree.tokenSlice(decl.ast.mut_token + 1),
                .token = decl.ast.mut_token + 1,
                .buffer = tree.getNodeSource(buffer_arg),
                .at = at,
            });
        }
    }

    /// Reads what follows the first writer once, and notes for each
    /// writer what is done with it.
    fn read(b: *Block) Allocator.Error!void {
        const tree = b.tree;
        for (b.statements[b.writers.items[0].at + 1 ..]) |statement| try within(b.arena, tree, statement, &b.nodes);
        for (b.writers.items, 0..) |made, k| {
            try b.names.append(b.arena, .{ .name = made.name, .token = made.token, .writer = @intCast(k), .alias = false });
        }
        std.mem.sortUnstable(Named, b.names.items, {}, Named.before);
        const own = b.names.items.len;
        // `const w = &fw.interface;`: the writer by another name.
        for (b.nodes.items) |node| {
            const alias = tree.fullVarDecl(node) orelse continue;
            const of = interfacePointer(tree, alias.ast.init_node.unwrap() orelse continue) orelse continue;
            const named = Named.find(b.names.items[0..own], tree.tokenSlice(tree.nodeMainToken(of)), tree.nodeMainToken(of)) orelse continue;
            try b.names.append(b.arena, .{ .name = tree.tokenSlice(alias.ast.mut_token + 1), .token = alias.ast.mut_token + 1, .writer = named.writer, .alias = true });
        }
        std.mem.sortUnstable(Named, b.names.items, {}, Named.before);
        // The outermost `defer` a node is in, by its first and last token:
        // one inside another is still inside it when it ends.
        var first: Ast.TokenIndex = 1;
        var last: Ast.TokenIndex = 0;
        for (b.nodes.items) |node| {
            const main = tree.nodeMainToken(node);
            switch (tree.nodeTag(node)) {
                .@"return" => b.returns = true,
                .@"defer" => if (main > last) {
                    first = main;
                    last = tree.lastToken(node);
                },
                else => {},
            }
            b.touch(node, first <= main and main <= last);
        }
    }

    /// Notes what `node` does with a writer of the block, as `use` reads
    /// it for one writer: a write or a flush through its interface, its
    /// own `flush` or `end`, or handing it on.
    fn touch(b: *Block, node: Node.Index, in_defer: bool) void {
        const tree = b.tree;
        var buffer: [1]Node.Index = undefined;
        if (tree.fullCall(&buffer, node)) |call| return b.called(call, node, in_defer);
        switch (tree.nodeTag(node)) {
            .@"return" => if (tree.nodeData(node).opt_node.unwrap()) |value| {
                b.hand(value, node, in_defer);
                const named = b.nameOf(value) orelse return;
                if (!named.alias) b.mark(named.writer, .handed, node, in_defer);
            },
            .assign => b.hand(tree.nodeData(node).node_and_node[1], node, in_defer),
            else => {
                var init_buffer: [2]Node.Index = undefined;
                const init = tree.fullStructInit(&init_buffer, node) orelse return;
                for (init.ast.fields) |field| b.hand(field, node, in_defer);
            },
        }
    }

    /// For `touch`, a call: what it is handed, and what it is called on.
    fn called(b: *Block, call: Ast.full.Call, node: Node.Index, in_defer: bool) void {
        const tree = b.tree;
        for (call.ast.params) |param| b.hand(param, node, in_defer);
        if (tree.nodeTag(call.ast.fn_expr) != .field_access) return;
        const receiver, const method_token = tree.nodeData(call.ast.fn_expr).node_and_token;
        const method = tree.tokenSlice(method_token);
        const through: Use = if (std.mem.eql(u8, method, "flush")) .flush else .write;
        if (b.nameOf(receiver)) |named| {
            if (named.alias) return b.mark(named.writer, through, node, in_defer);
            // `fw.flush()`, a `File.Writer`'s own, and `fw.end()`.
            if (through == .flush or std.mem.eql(u8, method, "end")) b.mark(named.writer, .flush, node, in_defer);
            return;
        }
        const named = b.nameOf(interfaceOf(tree, receiver) orelse return) orelse return;
        if (!named.alias) b.mark(named.writer, through, node, in_defer);
    }

    /// Notes the writer `value` hands on, if it is one: `&fw`,
    /// `&fw.interface`, or a local that points at its interface.
    fn hand(b: *Block, value: Node.Index, node: Node.Index, in_defer: bool) void {
        const tree = b.tree;
        if (tree.nodeTag(value) == .address_of) {
            const operand = tree.nodeData(value).node;
            const named = b.nameOf(interfaceOf(tree, operand) orelse operand) orelse return;
            if (!named.alias) b.mark(named.writer, .handed, node, in_defer);
            return;
        }
        const named = b.nameOf(value) orelse return;
        if (named.alias) b.mark(named.writer, .handed, node, in_defer);
    }

    /// What `node`, a name, names among the block's writers and the
    /// locals that point at them.
    fn nameOf(b: *const Block, node: Node.Index) ?Named {
        const tree = b.tree;
        if (tree.nodeTag(node) != .identifier) return null;
        return Named.find(b.names.items, tree.tokenSlice(tree.nodeMainToken(node)), tree.nodeMainToken(node));
    }

    fn mark(b: *Block, writer: u32, what: Use, node: Node.Index, in_defer: bool) void {
        const made = &b.writers.items[writer];
        switch (what) {
            .none => {},
            .write => made.written = true,
            .flush, .handed => {
                made.settled = true;
                if (in_defer) made.deferred = true else if (what == .flush and made.flushed == null) made.flushed = node;
            },
        }
    }

    /// Appends the findings for the block's writers: one written to that
    /// nothing flushes or hands on, and each `return` that leaves one
    /// unflushed which the function flushes by hand elsewhere, and in no
    /// `defer` (#424).
    fn report(b: *Block, findings: *std.ArrayList(Finding), parents: *[]const Node.OptionalIndex) Allocator.Error!void {
        var walked: usize = 0;
        for (b.writers.items, 0..) |made, k| {
            if (!made.written) continue;
            var ways: Ways = .{ .arena = b.arena, .tree = b.tree, .writer = .{ .name = made.name, .aliases = &.{}, .buffer = made.buffer } };
            if (!made.settled) {
                try ways.never(findings, made.token);
                continue;
            }
            const flushed = made.flushed orelse continue;
            if (made.deferred or !b.returns or walked == walked_writers) continue;
            walked += 1;
            ways.writer.aliases = try b.aliasesOf(@intCast(k));
            try ways.report(findings, parents, b.statements[made.at + 1 ..], flushed);
        }
    }

    /// The locals that point at the interface of writer `writer`.
    fn aliasesOf(b: *const Block, writer: u32) Allocator.Error![]const []const u8 {
        var aliases: std.ArrayList([]const u8) = .empty;
        for (b.names.items) |named| {
            if (named.alias and named.writer == writer) try aliases.append(b.arena, named.name);
        }
        return aliases.items;
    }
};

/// What has happened to a writer on the way to a place: the last write
/// through it and the last flush of it, or handing on, by their tokens.
const Path = struct {
    wrote: ?Ast.TokenIndex = null,
    settled: ?Ast.TokenIndex = null,

    /// Whether something written is still in the buffer.
    fn pending(p: Path) bool {
        const wrote = p.wrote orelse return false;
        return if (p.settled) |settled| settled < wrote else true;
    }

    /// Either way has been taken: the later write, and the later flush.
    fn either(a: Path, b: Path) Path {
        return .{ .wrote = later(a.wrote, b.wrote), .settled = later(a.settled, b.settled) };
    }

    fn later(a: ?Ast.TokenIndex, b: ?Ast.TokenIndex) ?Ast.TokenIndex {
        return @max(a orelse return b, b orelse return a);
    }
};

/// A writer written to, and the ways out of its function that leave it
/// unflushed (#424).
const Ways = struct {
    arena: Allocator,
    tree: *const Ast,
    writer: Writer,
    /// Each `return` reached with something written and not flushed since.
    unflushed: std.ArrayList(Node.Index) = .empty,

    /// Walks `node` with `before`, what has happened to the writer on the
    /// way to it, and returns what has happened after it. A block's
    /// statements follow one another; the parts of anything else (the
    /// branches of an `if`, the prongs of a `switch`) each start from
    /// `before`, and after it any of them may have run, so a flush in one
    /// counts for what follows. Each node is read once. Not what a
    /// `defer` runs, nor nested functions and types. `handling` is the
    /// error `node` handles, if it is in a `catch` or an `else |err|`: a
    /// `return` there that hands the error on is the error's way out, and
    /// one after the writer itself failed has nothing it could flush.
    fn after(w: *Ways, node: Node.Index, before: Path, handling: Handling) Allocator.Error!Path {
        const tree = w.tree;
        const tag = tree.nodeTag(node);
        if (kept.isNested(tag) or tag == .@"defer" or tag == .@"errdefer") return before;
        var here = before;
        const token = tree.nodeMainToken(node);
        switch (use(tree, node, w.writer.name, w.writer.aliases)) {
            .none => {},
            .write => here.wrote = token,
            .flush, .handed => here.settled = token,
        }
        var nodes: std.ArrayList(Node.Index) = .empty;
        try children.append(w.arena, tree, node, &nodes);
        var buffer: [2]Node.Index = undefined;
        if (tree.blockStatements(&buffer, node) != null) {
            for (nodes.items) |statement| here = try w.after(statement, here, handling);
            return here;
        }
        const handler: ?Node.Index, const handled = w.handlerOf(node, handling);
        var all = here;
        for (nodes.items) |child| all = all.either(try w.after(child, here, if (child == handler) handled else handling));
        if (tag == .@"return" and all.pending() and !handling.leaves(tree, node)) try w.unflushed.append(w.arena, node);
        return all;
    }

    /// Appends the finding for a writer written to that nothing flushes
    /// or hands on, at `token`, its name where it is declared.
    fn never(w: *const Ways, findings: *std.ArrayList(Finding), token: Ast.TokenIndex) Allocator.Error!void {
        const name = w.writer.name;
        try findings.append(w.arena, .{
            .offset = w.tree.tokenStart(token),
            .hint = try w.arena.print("flush it after the last write: `try {s}.interface.flush();`, or `{s}.end()` for a file", .{ name, name }),
            .detail = .{ .flush = .{
                .writer = name,
                .buffer = w.writer.buffer,
            } },
        });
    }

    /// Appends a finding for each `return` among `later`, the statements
    /// after the writer is made, that leaves it unflushed, but one of an
    /// error. `flushed` is the flush another way out has. `parents` is
    /// made at the first such `return`.
    fn report(w: *Ways, findings: *std.ArrayList(Finding), parents: *[]const Node.OptionalIndex, later: []const Node.Index, flushed: Node.Index) Allocator.Error!void {
        const tree = w.tree;
        var state: Path = .{};
        for (later) |statement| state = try w.after(statement, state, .{});
        if (w.unflushed.items.len == 0) return;
        if (parents.len == 0) parents.* = try types.parentsOf(w.arena, tree);
        const flush_source = tree.getNodeSource(flushed);
        for (w.unflushed.items) |node| {
            if (unlock.returnsError(tree, parents.*, node)) continue;
            try findings.append(w.arena, .{
                .offset = tree.tokenStart(tree.nodeMainToken(node)),
                .hint = try w.arena.print("flush before this `return` too, or once for every way out in a `defer` right after the writer is made: `defer {s} catch {{}};`", .{flush_source}),
                .detail = .{ .flush = .{
                    .writer = w.writer.name,
                    .buffer = w.writer.buffer,
                    .flushed = flush_source,
                } },
            });
        }
    }

    /// The part of `node` that handles an error, and the error it
    /// handles: what follows a `catch`, or the `else |err|` of an `if` or
    /// a `while`, inside `outer`.
    fn handlerOf(w: *const Ways, node: Node.Index, outer: Handling) struct { ?Node.Index, Handling } {
        const tree = w.tree;
        if (tree.nodeTag(node) == .@"catch") {
            const tried, const handler = tree.nodeData(node).node_and_node;
            const token = tree.nodeMainToken(node);
            return .{
                handler,
                .{
                    .caught = if (tree.tokenTag(token + 1) == .pipe) tree.tokenSlice(token + 2) else outer.caught,
                    // `w.print(...) catch return;`: the write itself failed.
                    .broken = outer.broken or use(tree, tried, w.writer.name, w.writer.aliases) != .none,
                },
            };
        }
        const error_token = if (tree.fullIf(node)) |full| full.error_token else if (tree.fullWhile(node)) |full| full.error_token else null;
        const token = error_token orelse return .{ null, outer };
        const handler = if (tree.fullIf(node)) |full| full.ast.else_expr else tree.fullWhile(node).?.ast.else_expr;
        return .{ handler.unwrap(), .{ .caught = tree.tokenSlice(token), .broken = outer.broken } };
    }
};

/// The error being handled where a node is: the name it was caught by, if
/// it has one, and whether it came from the writer itself.
const Handling = struct {
    caught: ?[]const u8 = null,
    broken: bool = false,

    /// Whether the `return` at `node` is this error's way out: the writer
    /// is what failed, or the value returned names the error caught
    /// (`return err;`, `return fail(err, &diag);`).
    fn leaves(h: Handling, tree: *const Ast, node: Node.Index) bool {
        if (h.broken) return true;
        const name = h.caught orelse return false;
        for (tree.firstToken(node)..tree.lastToken(node) + 1) |token| {
            if (tree.tokenTag(@intCast(token)) == .identifier and std.mem.eql(u8, tree.tokenSlice(@intCast(token)), name)) return true;
        }
        return false;
    }
};

/// The buffer a writer's initializer is given, when it is a buffered file
/// or stream writer: `&buf` of `file.writer(io, &buf)`. `type_node` is the
/// local's type, if written.
fn bufferOf(tree: *const Ast, init: Node.Index, type_node: Node.OptionalIndex) ?Node.Index {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, init) orelse return null;
    const method = switch (tree.nodeTag(call.ast.fn_expr)) {
        .field_access => tree.tokenSlice(tree.nodeData(call.ast.fn_expr).node_and_token[1]),
        // `.init(file, io, &buf)` with the type written.
        .enum_literal => tree.tokenSlice(tree.nodeMainToken(call.ast.fn_expr)),
        else => return null,
    };
    const makes = for ([_][]const u8{ "writer", "writerStreaming", "init", "initStreaming" }) |m| {
        if (std.mem.eql(u8, method, m)) break true;
    } else false;
    if (!makes or call.ast.params.len == 0) return null;
    if (std.mem.startsWith(u8, method, "init")) {
        // `std.Io.File.Writer.init`, or `.init` for a local of that type.
        const of = if (tree.nodeTag(call.ast.fn_expr) == .field_access)
            tree.nodeData(call.ast.fn_expr).node_and_token[0]
        else
            type_node.unwrap() orelse return null;
        if (!std.mem.endsWith(u8, tree.getNodeSource(of), "File.Writer")) return null;
    }
    const last = call.ast.params[call.ast.params.len - 1];
    if (std.mem.eql(u8, tree.getNodeSource(last), "&.{}")) return null;
    return last;
}

/// The writer `node` points into, when it is `&fw.interface`: `fw`.
fn interfacePointer(tree: *const Ast, node: Node.Index) ?Node.Index {
    if (tree.nodeTag(node) != .address_of) return null;
    return interfaceOf(tree, tree.nodeData(node).node);
}

/// The writer `node` reaches the interface of, when it is `fw.interface`:
/// `fw`.
fn interfaceOf(tree: *const Ast, node: Node.Index) ?Node.Index {
    if (tree.nodeTag(node) != .field_access) return null;
    const of, const field = tree.nodeData(node).node_and_token;
    if (!std.mem.eql(u8, tree.tokenSlice(field), "interface")) return null;
    return if (tree.nodeTag(of) == .identifier) of else null;
}

const Use = enum { none, write, flush, handed };

/// What `node` does with the writer `name`, or one of `aliases`, the
/// locals that point at its interface.
fn use(tree: *const Ast, node: Node.Index, name: []const u8, aliases: []const []const u8) Use {
    var buffer: [1]Node.Index = undefined;
    if (tree.fullCall(&buffer, node)) |call| {
        for (call.ast.params) |param| if (isHandle(tree, param, name, aliases)) return .handed;
        if (tree.nodeTag(call.ast.fn_expr) != .field_access) return .none;
        const receiver, const method_token = tree.nodeData(call.ast.fn_expr).node_and_token;
        const method = tree.tokenSlice(method_token);
        // `fw.flush()`, a `File.Writer`'s own, and `fw.end()`, which
        // flushes and sets the file's length.
        if (isNamed(tree, receiver, name)) {
            return if (std.mem.eql(u8, method, "flush") or std.mem.eql(u8, method, "end")) .flush else .none;
        }
        if (!isInterface(tree, receiver, name, aliases)) return .none;
        return if (std.mem.eql(u8, method, "flush")) .flush else .write;
    }
    switch (tree.nodeTag(node)) {
        .@"return" => {
            const value = tree.nodeData(node).opt_node.unwrap() orelse return .none;
            if (isHandle(tree, value, name, aliases) or isNamed(tree, value, name)) return .handed;
        },
        .assign => if (isHandle(tree, tree.nodeData(node).node_and_node[1], name, aliases)) return .handed,
        else => {},
    }
    var init_buffer: [2]Node.Index = undefined;
    if (tree.fullStructInit(&init_buffer, node)) |init| {
        for (init.ast.fields) |field| if (isHandle(tree, field, name, aliases)) return .handed;
    }
    return .none;
}

/// Whether `node` reaches the writer's interface: `name.interface`, or one
/// of `aliases`.
fn isInterface(tree: *const Ast, node: Node.Index, name: []const u8, aliases: []const []const u8) bool {
    if (tree.nodeTag(node) == .field_access) {
        const of, const field = tree.nodeData(node).node_and_token;
        return std.mem.eql(u8, tree.tokenSlice(field), "interface") and isNamed(tree, of, name);
    }
    for (aliases) |alias| if (isNamed(tree, node, alias)) return true;
    return false;
}

/// Whether `node` hands the writer on: `&name`, `&name.interface`, or one
/// of `aliases`.
fn isHandle(tree: *const Ast, node: Node.Index, name: []const u8, aliases: []const []const u8) bool {
    if (tree.nodeTag(node) == .address_of) {
        const operand = tree.nodeData(node).node;
        return isNamed(tree, operand, name) or isInterface(tree, operand, name, &.{});
    }
    for (aliases) |alias| if (isNamed(tree, node, alias)) return true;
    return false;
}

fn isNamed(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    return tree.nodeTag(node) == .identifier and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(node)), name);
}

/// Appends `node` and every node under it, `defer`s included, but not what
/// nested functions and types hold.
fn within(arena: Allocator, tree: *const Ast, node: Node.Index, out: *std.ArrayList(Node.Index)) Allocator.Error!void {
    if (kept.isNested(tree.nodeTag(node))) return;
    try out.append(arena, node);
    var nodes: std.ArrayList(Node.Index) = .empty;
    try children.append(arena, tree, node, &nodes);
    for (nodes.items) |child| try within(arena, tree, child, out);
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col writer buffer`, in source order.
fn expectFlush(source: [:0]const u8, expected: []const u8) !void {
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
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const f = finding.detail.flush;
        try out.writer.print("{d}:{d} {s} {s}", .{ loc.line + 1, loc.column + 1, f.writer, f.buffer });
        if (f.flushed.len > 0) try out.writer.print(" returns without {s}", .{f.flushed});
        try out.writer.writeByte('\n');
    }
    try expect.findings(@src(), expected, out.written());
}

test "a buffered file or stream writer written to and never flushed (#58)" {
    try expectFlush(
        \\fn greet(io: Io) !void { var buf: [256]u8 = undefined; var fw = std.Io.File.stdout().writerStreaming(io, &buf); try fw.interface.print("hi\n", .{}); }
        \\fn aliased(io: Io, file: File) !void { var buf: [64]u8 = undefined; var file_writer = file.writer(io, &buf); const w = &file_writer.interface; try w.writeAll("HELLO!"); }
        \\fn typed(io: Io, file: File) !void { var buf: [64]u8 = undefined; var fw: File.Writer = .init(file, io, &buf); try fw.interface.writeByte('x'); }
        \\fn stream(io: Io, s: Stream) !void { var buf: [64]u8 = undefined; var sw = s.writer(io, &buf); try sw.interface.writeAll("GET / HTTP/1.1\r\n"); }
    ,
        \\1:60 fw &buf
        \\2:73 file_writer &buf
        \\3:71 fw &buf
        \\4:71 sw &buf
        \\
    );
}

test "a return that leaves a writer unflushed, which another way out flushes (#424)" {
    try expectFlush(
        \\fn doctor(io: Io) !u8 { var buf: [4096]u8 = undefined; var out = std.Io.File.stdout().writerStreaming(io, &buf); const w = &out.interface; try w.print("ok\n", .{}); if (bad()) { try w.print("FAIL\n", .{}); return 1; } try w.flush(); return 0; }
        // In a handler that returns a value, written to before or in it.
        \\fn handler(io: Io) !u8 { var buf: [64]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); const u = parse() catch { try fw.interface.print("FAIL\n", .{}); return 1; }; try fw.interface.print("{d}\n", .{u}); try fw.interface.flush(); return 0; }
        \\fn orElse(io: Io) !void { var buf: [64]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); try fw.interface.writeAll("a"); const n = next() orelse return; try fw.interface.print("{d}", .{n}); try fw.interface.flush(); }
        // Written again after a flush, and each of two returns.
        \\fn again(io: Io) !void { var buf: [64]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); try fw.interface.writeAll("a"); try fw.interface.flush(); try fw.interface.writeAll("b"); if (done()) return; try fw.interface.flush(); }
        \\fn both(io: Io, n: u8) !u8 { var buf: [64]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); try fw.interface.writeAll("a"); if (n == 1) return 1; if (n == 2) return 2; try fw.end(); return 0; }
    ,
        \\1:207 out &buf returns without w.flush()
        \\2:168 fw &buf returns without fw.interface.flush()
        \\3:160 fw &buf returns without fw.interface.flush()
        \\4:205 fw &buf returns without fw.interface.flush()
        \\5:151 fw &buf returns without fw.end()
        \\5:173 fw &buf returns without fw.end()
        \\
    );
}

test "not reported: a flush in a defer, nothing written yet, flushed or handed on its way, another branch's write, an error's way out (#424)" {
    try expectFlush(
        \\fn deferred(io: Io) !u8 { var buf: [64]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); defer fw.interface.flush() catch {}; try fw.interface.writeAll("x"); if (bad()) return 1; try fw.interface.flush(); return 0; }
        \\fn early(io: Io, n: u8) !u8 { var buf: [64]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); if (n == 0) return 0; try fw.interface.writeAll("x"); try fw.interface.flush(); return 1; }
        \\fn returned(io: Io) !void { var buf: [64]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); try fw.interface.writeAll("x"); if (bad()) return fw.interface.flush(); try fw.interface.flush(); }
        \\fn flushedFirst(io: Io) !u8 { var buf: [64]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); try fw.interface.writeAll("x"); try fw.interface.flush(); if (bad()) return 1; try fw.interface.writeAll("y"); try fw.interface.flush(); return 0; }
        \\fn given(io: Io) !u8 { var buf: [64]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); try fw.interface.writeAll("x"); try render(&fw.interface); if (bad()) return 1; try fw.interface.flush(); return 0; }
        \\fn sibling(io: Io, n: u8) !u8 { var buf: [64]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); switch (n) { 0 => try fw.interface.writeAll("x"), 1 => return 1, else => {} } try fw.interface.flush(); return 0; }
        \\fn inner(io: Io) !u8 { var buf: [64]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); try fw.interface.writeAll("x"); const S = struct { fn one() u8 { return 1; } }; _ = S.one(); try fw.interface.flush(); return 0; }
        // An error's way out: returned, handed on by the name it was caught with, or the writer's own.
        \\fn failed(io: Io) !void { var buf: [64]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); try fw.interface.writeAll("x"); if (bad()) return error.Bad; try fw.interface.flush(); }
        \\fn handedOn(io: Io) !void { var buf: [64]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); try fw.interface.writeAll("x"); step() catch |err| return fail(err); if (check()) |_| {} else |err| return fail(err); try fw.interface.flush(); }
        \\fn broken(io: Io) void { var buf: [64]u8 = undefined; var fw = std.Io.File.stderr().writer(io, &buf); const w = &fw.interface; w.writeAll("x") catch return; w.writeByte('\n') catch return; w.flush() catch return; }
    , "");
}

test "each of a block's writers is judged by itself, under whichever name it goes by (#443)" {
    try expectFlush(
        // Three in one block: flushed, never flushed, handed on.
        \\fn three(io: Io, f: File) !void { var buf: [64]u8 = undefined; var a = f.writer(io, &buf); var b = f.writer(io, &buf); var c = f.writer(io, &buf); try a.interface.writeAll("a"); try b.interface.writeAll("b"); try c.interface.writeAll("c"); try a.interface.flush(); try render(&c.interface); }
        // One name for two writers, each in a block of its own: the flush
        // through it is of the second, and the first is never flushed.
        \\fn renamed(io: Io, f: File) !void { var buf: [64]u8 = undefined; var a = f.writer(io, &buf); var b = f.writer(io, &buf); { const w = &a.interface; try w.writeAll("a"); } { const w = &b.interface; try w.writeAll("b"); try w.flush(); } }
        // The second's `return` is the one that leaves it unflushed.
        \\fn ways(io: Io, f: File, n: u8) !u8 { var buf: [64]u8 = undefined; var a = f.writer(io, &buf); var b = f.writer(io, &buf); try a.interface.writeAll("a"); try a.interface.flush(); try b.interface.writeAll("b"); if (n == 1) return 1; try b.interface.flush(); return 0; }
    ,
        \\1:96 b &buf
        \\2:70 a &buf
        \\3:223 b &buf returns without b.interface.flush()
        \\
    );
}

test "a block of many writers is read once, and the ways out of its first sixteen (#443)" {
    const gpa = std.testing.allocator;
    var source: std.Io.Writer.Allocating = .init(gpa);
    defer source.deinit();
    var expected: std.Io.Writer.Allocating = .init(gpa);
    defer expected.deinit();
    // Every other writer is never flushed.
    try source.writer.writeAll("fn many(io: Io, f: File) !void {\nvar buf: [64]u8 = undefined;\n");
    for (0..400) |i| {
        try source.writer.print("var w{d} = f.writer(io, &buf); try w{d}.interface.writeAll(\"x\");", .{ i, i });
        if (i % 2 == 0) try source.writer.print(" try w{d}.interface.flush();", .{i});
        try source.writer.writeByte('\n');
        if (i % 2 == 1) try expected.writer.print("{d}:5 w{d} &buf\n", .{ i + 3, i });
    }
    // Twenty flushed by hand after a `return`: sixteen are followed to it.
    try source.writer.writeAll("}\nfn early(io: Io, f: File, n: u32) !u32 {\nvar buf: [64]u8 = undefined;\n");
    for (0..20) |i| {
        try source.writer.print("var e{d} = f.writer(io, &buf); try e{d}.interface.writeAll(\"x\");\nif (n == {d}) return 1;\ntry e{d}.interface.flush();\n", .{ i, i, i, i });
        if (i < walked_writers) try expected.writer.print("{d}:{d} e{d} &buf returns without e{d}.interface.flush()\n", .{ 406 + 3 * i + 1, 12 + std.fmt.count("{d}", .{i}), i, i });
    }
    try source.writer.writeAll("return 0;\n}\n");
    const text = try gpa.dupeSentinel(u8, source.written(), 0);
    defer gpa.free(text);
    try expectFlush(text, expected.written());
}

test "not reported: a flush in a defer inside another (#443)" {
    try expectFlush(
        \\fn nested(io: Io, f: File) !u8 { var buf: [64]u8 = undefined; var fw = f.writer(io, &buf); defer { defer f.close(io); fw.interface.flush() catch {}; } try fw.interface.writeAll("x"); if (bad()) return 1; return 0; }
        \\fn inBlock(io: Io, f: File) !u8 { var buf: [64]u8 = undefined; var fw = f.writer(io, &buf); try fw.interface.writeAll("x"); { defer fw.interface.flush() catch {}; if (bad()) return 1; } return 0; }
    , "");
}

test "not reported: flushed, ended, handed on, unbuffered, never written, an Allocating writer" {
    try expectFlush(
        \\fn flushed(io: Io) !void { var buf: [256]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); try fw.interface.print("hi\n", .{}); try fw.interface.flush(); }
        \\fn aliased(io: Io) !void { var buf: [256]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); const out = &fw.interface; try out.print("hi\n", .{}); try out.flush(); }
        \\fn deferred(io: Io) !void { var buf: [256]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); defer fw.interface.flush() catch {}; try fw.interface.print("hi\n", .{}); }
        \\fn ended(io: Io, file: File) !void { var buf: [256]u8 = undefined; var fw = file.writer(io, &buf); try fw.interface.writeAll("x"); try fw.end(); }
        \\fn own(io: Io, file: File) !void { var buf: [256]u8 = undefined; var fw = file.writer(io, &buf); try fw.interface.writeAll("x"); try fw.flush(); }
        \\fn handed(io: Io) !void { var buf: [256]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); try fw.interface.writeAll("x"); try render(&fw.interface); }
        \\fn handedAlias(io: Io) !void { var buf: [256]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); const w = &fw.interface; try w.writeAll("x"); try finish(w); }
        \\fn stored(self: *Self, io: Io) !void { var buf: [256]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); try fw.interface.writeAll("x"); self.out = &fw.interface; }
        \\fn unbuffered(io: Io) !void { var fw = std.Io.File.stdout().writer(io, &.{}); try fw.interface.print("hi\n", .{}); }
        \\fn unused(io: Io) !void { var buf: [256]u8 = undefined; var fw = std.Io.File.stdout().writer(io, &buf); _ = &fw; }
        \\fn allocating(gpa: Allocator) !void { var aw = std.Io.Writer.Allocating.init(gpa); try aw.writer.print("hi", .{}); }
        \\fn reader(io: Io, file: File) !u8 { var buf: [64]u8 = undefined; var fr: File.Reader = .init(file, io, &buf); return fr.interface.takeByte(); }
        \\fn limited(r: *Reader) !u8 { var buf: [8]u8 = undefined; var l: std.Io.Reader.Limited = .init(r, .limited(4), &buf); return l.interface.takeByte(); }
    , "");
}
