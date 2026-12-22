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
/// flushed or handed on. Everything is allocated with `arena`.
pub fn check(arena: Allocator, tree: *const Ast, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    var parents: []const Node.OptionalIndex = &.{};
    for (0..tree.nodes.len) |i| {
        const block: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, block) orelse continue;
        for (statements, 0..) |statement, at| {
            const decl = tree.fullVarDecl(statement) orelse continue;
            if (tree.tokenTag(decl.ast.mut_token) != .keyword_var) continue;
            const init = decl.ast.init_node.unwrap() orelse continue;
            const buffer_arg = bufferOf(tree, init, decl.ast.type_node) orelse continue;
            const name = tree.tokenSlice(decl.ast.mut_token + 1);
            var nodes: std.ArrayList(Node.Index) = .empty;
            for (statements[at + 1 ..]) |next| try within(arena, tree, next, &nodes);
            // `const w = &fw.interface;`: the writer by another name.
            var aliases: std.ArrayList([]const u8) = .empty;
            for (nodes.items) |node| {
                const alias = tree.fullVarDecl(node) orelse continue;
                const value = alias.ast.init_node.unwrap() orelse continue;
                if (isInterfacePointer(tree, value, name)) try aliases.append(arena, tree.tokenSlice(alias.ast.mut_token + 1));
            }
            var ways: Ways = .{ .arena = arena, .tree = tree, .writer = .{
                .name = name,
                .aliases = aliases.items,
                .buffer = tree.getNodeSource(buffer_arg),
            } };
            var written = false;
            var settled = false;
            for (nodes.items) |node| {
                switch (use(tree, node, name, aliases.items)) {
                    .none => {},
                    .write => written = true,
                    .flush, .handed => settled = true,
                }
            }
            if (!written) continue;
            try ways.report(findings, &parents, .{ .settled = settled, .declared = decl.ast.mut_token + 1 }, statements[at + 1 ..], nodes.items);
        }
    }
}

/// A writer by its name, the locals that point at its interface, and the
/// buffer it was given, as written.
const Writer = struct {
    name: []const u8,
    aliases: []const []const u8,
    buffer: []const u8,
};

/// The first flush of `writer` by hand among `nodes`, the ones after it
/// is made, in source order. Null when there is none, or when a `defer`
/// flushes it or hands it on, which covers every way out.
fn flushedByHand(arena: Allocator, tree: *const Ast, nodes: []const Node.Index, writer: Writer) Allocator.Error!?Node.Index {
    var first: ?Node.Index = null;
    for (nodes) |node| {
        if (tree.nodeTag(node) == .@"defer") {
            var deferred: std.ArrayList(Node.Index) = .empty;
            try within(arena, tree, node, &deferred);
            for (deferred.items) |d| switch (use(tree, d, writer.name, writer.aliases)) {
                .flush, .handed => return null,
                .none, .write => {},
            };
        }
        if (first == null and use(tree, node, writer.name, writer.aliases) == .flush) first = node;
    }
    return first;
}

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

    /// Appends the finding for a writer that nothing flushes or hands on
    /// (`seen.settled` is false), at `seen.declared`, its name's token.
    /// Or else one for each `return` that leaves it unflushed, but one of
    /// an error, when the function flushes it by hand somewhere among
    /// `nodes`, all that `later`, the statements after the writer is made,
    /// hold. `parents` is made at the first such `return`.
    fn report(w: *Ways, findings: *std.ArrayList(Finding), parents: *[]const Node.OptionalIndex, seen: struct { settled: bool, declared: Ast.TokenIndex }, later: []const Node.Index, nodes: []const Node.Index) Allocator.Error!void {
        if (!seen.settled) return w.never(findings, seen.declared);
        const tree = w.tree;
        // Most functions have one way out, and nothing more to read.
        for (nodes) |node| {
            if (tree.nodeTag(node) == .@"return") break;
        } else return;
        const flushed = try flushedByHand(w.arena, tree, nodes, w.writer) orelse return;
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

/// Whether `node` is `&name.interface`.
fn isInterfacePointer(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    if (tree.nodeTag(node) != .address_of) return false;
    const operand = tree.nodeData(node).node;
    if (tree.nodeTag(operand) != .field_access) return false;
    const of, const field = tree.nodeData(operand).node_and_token;
    return std.mem.eql(u8, tree.tokenSlice(field), "interface") and isNamed(tree, of, name);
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
