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
//! it on: `fw` itself, `&fw`, `&fw.interface` or such a local passed to a
//! call, stored, or returned (`return .{ .fw = fw };`, #484).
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
const paths = @import("paths.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const types = @import("types.zig");

/// Appends a finding for every buffered writer written to and never
/// flushed or handed on, and for each `return` that leaves one unflushed
/// which another way out flushes. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: types.Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    for (0..tree.nodes.len) |i| {
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, @fromBackingInt(@intCast(i))) orelse continue;
        var block: Block = .{ .arena = arena, .tree = tree, .types = t, .statements = statements };
        try block.declared();
        if (block.writers.items.len == 0) continue;
        try block.read();
        try block.report(findings);
    }
}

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
/// made with `&fw.interface`, where the name is declared, and the last
/// token of the block that declares it.
const Named = struct {
    name: []const u8,
    token: Ast.TokenIndex,
    end: Ast.TokenIndex,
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
    /// declared before it, unless its block has ended: the name is then
    /// something else's (#484). `names` is sorted, and searched by halves:
    /// the names are text from outside, so nothing is hashed.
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
        if (low == 0) return null;
        const named = names[low - 1];
        return if (at <= named.end and std.mem.eql(u8, named.name, name)) named else null;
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
    types: types.Types,
    statements: []const Node.Index,
    writers: std.ArrayList(Made) = .empty,
    /// The names the writers go by, sorted.
    names: std.ArrayList(Named) = .empty,
    /// Whether a `return` is in the statements after the first writer.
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
        const nodes = b.types.withinEach(b.statements[b.writers.items[0].at + 1 ..], .and_defers);
        for (b.writers.items, 0..) |made, k| {
            try b.names.append(b.arena, .{ .name = made.name, .token = made.token, .end = std.math.maxInt(Ast.TokenIndex), .writer = @intCast(k), .alias = false });
        }
        std.mem.sortUnstable(Named, b.names.items, {}, Named.before);
        const own = b.names.items.len;
        // `const w = &fw.interface;`: the writer by another name.
        var aliases = nodes;
        while (aliases.next()) |node| {
            const alias = tree.fullVarDecl(node) orelse continue;
            const of = interfacePointer(tree, alias.ast.init_node.unwrap() orelse continue) orelse continue;
            const named = Named.find(b.names.items[0..own], tree.tokenSlice(tree.nodeMainToken(of)), tree.nodeMainToken(of)) orelse continue;
            const around = b.types.parents[@backingInt(node)].unwrap() orelse continue;
            try b.names.append(b.arena, .{
                .name = tree.tokenSlice(alias.ast.mut_token + 1),
                .token = alias.ast.mut_token + 1,
                .end = tree.lastToken(around),
                .writer = named.writer,
                .alias = true,
            });
        }
        std.mem.sortUnstable(Named, b.names.items, {}, Named.before);
        // The outermost `defer` a node is in, by its first and last token:
        // one inside another is still inside it when it ends.
        var first: Ast.TokenIndex = 1;
        var last: Ast.TokenIndex = 0;
        var uses = nodes;
        while (uses.next()) |node| {
            const main = tree.nodeMainToken(node);
            switch (tree.nodeTag(node)) {
                .@"return" => b.returns = true,
                .@"defer" => if (main > last) {
                    first = main;
                    last = tree.lastToken(node);
                },
                else => {},
            }
            if (b.useOf(node)) |used| b.mark(used, first <= main and main <= last);
        }
    }

    /// What is done with a writer of the block where `node` is its name,
    /// or that of a local that points at its interface: a write or a flush
    /// through the interface, its own `flush` or `end`, which sets the
    /// file's length too, or handing it on, by value or by its address.
    fn useOf(b: *const Block, node: Node.Index) ?Used {
        const tree = b.tree;
        const named = b.nameOf(node) orelse return null;
        const parent = b.parentOf(node);
        if (tree.nodeTag(parent) == .assign and tree.nodeData(parent).node_and_node[0] == node) return null;
        var used: Used = .{ .writer = named.writer, .what = .handed, .node = node };
        if (tree.nodeTag(parent) != .field_access) return used;
        // `w.print`, `fw.interface` or `fw.end`.
        if (named.alias) return b.calledOn(used, node);
        if (std.mem.eql(u8, tree.tokenSlice(tree.nodeData(parent).node_and_token[1]), "interface")) {
            const around = b.parentOf(parent);
            if (tree.nodeTag(around) != .address_of) return b.calledOn(used, parent);
            // `const w = &fw.interface;`: the writer by another name.
            return if (tree.fullVarDecl(b.parentOf(around)) == null) used else null;
        }
        used = b.calledOn(used, node) orelse return null;
        if (used.what == .flush) return used;
        const method = tree.tokenSlice(tree.nodeData(parent).node_and_token[1]);
        if (!std.mem.eql(u8, method, "end")) return null;
        used.what = .flush;
        return used;
    }

    /// `used` as a call of a method on `receiver` makes it, a flush or a
    /// write. Null when `receiver` is not what a method is called on.
    fn calledOn(b: *const Block, used: Used, receiver: Node.Index) ?Used {
        const tree = b.tree;
        const access = b.parentOf(receiver);
        if (tree.nodeTag(access) != .field_access) return null;
        const node = b.parentOf(access);
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse return null;
        if (call.ast.fn_expr != access) return null;
        const flushes = std.mem.eql(u8, tree.tokenSlice(tree.nodeData(access).node_and_token[1]), "flush");
        return .{ .writer = used.writer, .what = if (flushes) .flush else .write, .node = node };
    }

    /// The node `node` is a part of. Every node of a block has one.
    fn parentOf(b: *const Block, node: Node.Index) Node.Index {
        return b.types.parents[@backingInt(node)].unwrap() orelse .root;
    }

    /// What `node`, a name, names among the block's writers and the
    /// locals that point at them.
    fn nameOf(b: *const Block, node: Node.Index) ?Named {
        const tree = b.tree;
        if (tree.nodeTag(node) != .identifier) return null;
        return Named.find(b.names.items, tree.tokenSlice(tree.nodeMainToken(node)), tree.nodeMainToken(node));
    }

    fn mark(b: *Block, used: Used, in_defer: bool) void {
        const made = &b.writers.items[used.writer];
        switch (used.what) {
            .write => made.written = true,
            .flush, .handed => {
                made.settled = true;
                if (in_defer) made.deferred = true else if (used.what == .flush and made.flushed == null) made.flushed = used.node;
            },
        }
    }

    /// Appends the findings for the block's writers: one written to that
    /// nothing flushes or hands on, and each `return` that leaves one
    /// unflushed which the function flushes by hand elsewhere, and in no
    /// `defer` (#424).
    fn report(b: *Block, findings: *std.ArrayList(Finding)) Allocator.Error!void {
        var walked: usize = 0;
        for (b.writers.items, 0..) |made, k| {
            if (!made.written) continue;
            var ways: Ways = .{ .arena = b.arena, .tree = b.tree, .block = b, .writer = @intCast(k), .made = made };
            if (!made.settled) {
                try ways.never(findings, made.token);
                continue;
            }
            const flushed = made.flushed orelse continue;
            if (made.deferred or !b.returns or walked == walked_writers) continue;
            walked += 1;
            try ways.report(findings, b.statements[made.at + 1 ..], flushed);
        }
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
    block: *const Block,
    /// Its place among the block's writers.
    writer: u32,
    made: Made,
    /// Each `return` reached with something written and not flushed since.
    unflushed: std.ArrayList(Node.Index) = .empty,

    /// Walks `node` with `before`, what has happened to the writer on the
    /// way to it, and returns what has happened after it. A block's
    /// statements follow one another; the parts of anything else (the
    /// branches of an `if`, the prongs of a `switch`) each start from
    /// `before`, and after it any of them may have run, so a flush in one
    /// counts for what follows. Each node is read once. Not what a
    /// `defer` runs, nor nested functions and types. `broken` is whether
    /// `node` handles an error of the writer itself, after which a
    /// `return` has nothing it could flush.
    fn after(w: *Ways, node: Node.Index, before: Path, broken: bool) Allocator.Error!Path {
        const tree = w.tree;
        const tag = tree.nodeTag(node);
        if (children.isNested(tag) or tag == .@"defer" or tag == .@"errdefer") return before;
        var here = w.used(node, before);
        var nodes: std.ArrayList(Node.Index) = .empty;
        try children.append(w.arena, tree, node, &nodes);
        var buffer: [2]Node.Index = undefined;
        if (tree.blockStatements(&buffer, node) != null) {
            for (nodes.items) |statement| here = try w.after(statement, here, broken);
            return here;
        }
        var all = here;
        for (nodes.items) |child| {
            // `w.print(...) catch return;`: the write itself failed.
            const failed = tag == .@"catch" and child == tree.nodeData(node).node_and_node[1] and !std.meta.eql(all, here);
            all = all.either(try w.after(child, here, broken or failed));
        }
        if (tag == .@"return" and all.pending() and !broken) try w.unflushed.append(w.arena, node);
        return all;
    }

    /// `before`, and what `node` itself does with the writer.
    fn used(w: *const Ways, node: Node.Index, before: Path) Path {
        const use = w.block.useOf(node) orelse return before;
        if (use.writer != w.writer) return before;
        const at = w.tree.nodeMainToken(node);
        return switch (use.what) {
            .write => .{ .wrote = at, .settled = before.settled },
            .flush, .handed => .{ .wrote = before.wrote, .settled = at },
        };
    }

    /// Appends the finding for a writer written to that nothing flushes
    /// or hands on, at `token`, its name where it is declared.
    fn never(w: *const Ways, findings: *std.ArrayList(Finding), token: Ast.TokenIndex) Allocator.Error!void {
        const name = w.made.name;
        try findings.append(w.arena, .{
            .offset = w.tree.tokenStart(token),
            .hint = try w.arena.print("flush it after the last write: `try {s}.interface.flush();`, or `{s}.end()` for a file", .{ name, name }),
            .detail = .{ .flush = .{
                .writer = name,
                .buffer = w.made.buffer,
            } },
        });
    }

    /// Appends a finding for each `return` among `later`, the statements
    /// after the writer is made, that leaves it unflushed, but one of an
    /// error or that hands on one caught (`return err;`, `return fail(err,
    /// &diag);`). `flushed` is the flush another way out has.
    fn report(w: *Ways, findings: *std.ArrayList(Finding), later: []const Node.Index, flushed: Node.Index) Allocator.Error!void {
        const tree = w.tree;
        var state: Path = .{};
        for (later) |statement| state = try w.after(statement, state, false);
        if (w.unflushed.items.len == 0) return;
        const flush_source = tree.getNodeSource(flushed);
        for (w.unflushed.items) |node| {
            if (paths.returnsError(w.block.types, node) or paths.handsOnError(w.block.types, node)) continue;
            try findings.append(w.arena, .{
                .offset = tree.tokenStart(tree.nodeMainToken(node)),
                .hint = try w.arena.print("flush before this `return` too, or once for every way out in a `defer` right after the writer is made: `defer {s} catch {{}};`", .{flush_source}),
                .detail = .{ .flush = .{
                    .writer = w.made.name,
                    .buffer = w.made.buffer,
                    .flushed = flush_source,
                } },
            });
        }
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

/// What is done with the block's writer `writer`, and the call that does
/// it, or the name where it is handed on.
const Used = struct {
    writer: u32,
    what: enum { write, flush, handed },
    node: Node.Index,
};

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
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    std.mem.sort(Finding, findings.items, {}, Finding.before);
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

test "not reported: moved by value, a name the next block uses again, an error a prong captured (#484)" {
    try expectFlush(
        \\fn moved(io: Io, file: File, buf: []u8) !Log { var fw = file.writerStreaming(io, buf); try fw.interface.writeAll("h"); return .{ .fw = fw }; }
        \\fn stored(log: *Log, io: Io, file: File, buf: []u8) !void { var fw = file.writerStreaming(io, buf); try fw.interface.writeAll("h"); log.fw = fw; }
        \\fn pointed(io: Io, file: File, buf: []u8) !void { var fw = file.writerStreaming(io, buf); try fw.interface.writeAll("h"); const p = &fw; try p.interface.flush(); }
        \\fn reused(io: Io, f: File, more: bool) !u8 { var buf: [64]u8 = undefined; var a = f.writer(io, &buf); { const w = &a.interface; try w.writeAll("one"); try w.flush(); } { const w = &text.writer; try w.writeAll("two"); if (more) return 1; } return 0; }
        \\fn prong(io: Io, f: File) !u8 { var buf: [64]u8 = undefined; var a = f.writer(io, &buf); try a.interface.writeAll("one"); step() catch |err| switch (err) { error.Two => {}, else => |e| return e }; try a.interface.flush(); return 0; }
        \\fn handedOn(io: Io, f: File) !u8 { var buf: [64]u8 = undefined; var a = f.writer(io, &buf); try a.interface.writeAll("one"); step() catch |err| switch (err) { error.Two => {}, else => |e| return fail(e) }; try a.interface.flush(); return 0; }
    , "");
}

test "a writer made again, one whose field is read, and a return that names no error caught (#484)" {
    try expectFlush(
        \\fn again(io: Io, f: File) !void { var buf: [64]u8 = undefined; var a = f.writer(io, &buf); try a.interface.writeAll("one"); a = f.writer(io, &buf); }
        \\fn field(io: Io, f: File) !void { var buf: [64]u8 = undefined; var a = f.writer(io, &buf); try a.interface.writeAll("one"); a.file.close(io); }
        \\fn code(io: Io, f: File) !u8 { var buf: [64]u8 = undefined; var a = f.writer(io, &buf); try a.interface.writeAll("one"); step() catch |err| { log(err); return 1; }; try a.interface.flush(); return 0; }
    ,
        \\1:68 a &buf
        \\2:68 a &buf
        \\3:153 a &buf returns without a.interface.flush()
        \\
    );
}
