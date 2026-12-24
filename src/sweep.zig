//! Rule ten, sweep: a loop frees what a list holds, can fail part way, and
//! empties the list only after it.
//!
//!     for (self.queue.items) |m| {
//!         try self.send(m); // fails on a later turn: earlier turns' are freed and still held
//!         self.gpa.free(m);
//!     }
//!     self.queue.clearRetainingCapacity();
//!
//! When `send` fails on the third message, the first two are freed, the
//! `clearRetainingCapacity` never runs, and the queue still holds them: the
//! next flush sends freed memory and frees it again, and `deinit` frees it
//! once more. It compiles clean in every build mode and reads as tidy code,
//! free each, then clear. It is refill's mistake in a loop: freed, then a
//! failure before the place is reset.
//!
//! What frees is `x.free(e)`, `x.destroy(e)`, `x.rawFree(e, ...)`,
//! `e.deinit(...)` or a type's own `e.free(gpa)`, handed the allocator
//! (#521), where `e` is the loop's capture or reached through it,
//! or captured from it by a `switch` or an `if` (`.texture => |t|
//! t.deinit()`). The loop walks `p.items`, or a slice of it, where `p` is
//! reached as kept's stores are (through a parameter, a local pointer made
//! from one, or what an `if` or `while` captures from one, or a
//! container-level `var`). It is reported when the loop's body can fail,
//! with a `try`, or a `catch` or `orelse` that returns, so a later turn
//! fails after an earlier turn's free, and `p` is emptied after the loop
//! (`clearRetainingCapacity`, `clearAndFree`, `shrinkRetainingCapacity`,
//! `shrinkAndFree`, or `p.items.len = ...`).
//!
//! Not reported: a list taken apart as it is freed (`swapRemove`,
//! `orderedRemove` or `pop` on it in the loop); a list a local holds; and a
//! list an `errdefer` before the loop resets.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const kept = @import("kept.zig");
const refill = @import("refill.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const torn = @import("torn.zig");
const syntax = @import("syntax.zig");
const types = @import("types.zig");

/// Appends a finding for every loop that frees what a list holds, can
/// fail part way, and empties the list only after it. Everything is
/// allocated with `arena`.
pub fn check(arena: Allocator, t: types.Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    const parents = t.parents;
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        switch (tag) {
            .for_simple, .@"for" => {},
            else => continue,
        }
        const loop: Node.Index = @fromBackingInt(@intCast(i));
        const full = tree.fullFor(loop).?;
        if (full.ast.inputs.len != 1) continue;
        const list = listOf(tree, full.ast.inputs[0]) orelse continue;
        const capture = captureName(tree, full.payload_token) orelse continue;
        const body = t.within(full.ast.then_expr, .no_defers);
        const free = try freeOf(arena, t, body, capture) orelse continue;
        const point = failure(tree, body) orelse continue;
        const list_text = tree.getNodeSource(list);
        if (takesApart(tree, body, list_text)) continue;
        if (!kept.callersKeep(tree, parents, list)) continue;
        const reset = emptiedAfter(tree, parents, loop, list_text) orelse continue;
        if (torn.resetOnError(t, loop, list_text)) continue;
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.firstToken(free)),
            .hint = hint,
            .detail = .{ .sweep = .{
                .list = list_text,
                .fails = torn.what(tree, point),
                .reset = tree.getNodeSource(reset),
            } },
        });
    }
}

const hint = "take each out of the list as it is freed, or empty the list before the loop and free what it held";

/// `p` of a loop over `p.items` or a slice of it.
fn listOf(tree: *const Ast, input: Node.Index) ?Node.Index {
    var n = input;
    while (true) switch (tree.nodeTag(n)) {
        .grouped_expression => n = tree.nodeData(n).node_and_token[0],
        .slice_open, .slice, .slice_sentinel => n = tree.fullSlice(n).?.ast.sliced,
        .field_access => {
            const lhs, const field = tree.nodeData(n).node_and_token;
            if (!std.mem.eql(u8, tree.tokenSlice(field), "items")) return null;
            return lhs;
        },
        else => return null,
    };
}

/// The name a `for` captures its element as, `m` of `|m|` or `|*m|`.
fn captureName(tree: *const Ast, payload: Ast.TokenIndex) ?[]const u8 {
    const token = if (tree.tokenTag(payload) == .asterisk) payload + 1 else payload;
    if (tree.tokenTag(token) != .identifier) return null;
    return tree.tokenSlice(token);
}

/// The first release in `body` of what the capture `name` holds: the
/// capture itself, what is reached through it, or what a `switch` or an
/// `if` captures from it.
fn freeOf(arena: Allocator, t: types.Types, body: types.Within, name: []const u8) Allocator.Error!?Node.Index {
    const tree = t.tree;
    var names: std.ArrayList([]const u8) = .empty;
    try names.append(arena, name);
    // Captures taken from it: `switch (freed.space) { .texture => |t| ... }`.
    var prongs = body;
    while (prongs.next()) |node| {
        const condition, const payload = switch (tree.nodeTag(node)) {
            .switch_case_one, .switch_case, .switch_case_inline_one, .switch_case_inline => blk: {
                const prong = tree.fullSwitchCase(node).?;
                const payload = prong.payload_token orelse continue;
                const held_by = t.parents[@backingInt(node)].unwrap() orelse continue;
                const switch_node = (tree.fullSwitch(held_by) orelse continue).ast.condition;
                break :blk .{ switch_node, payload };
            },
            .if_simple, .@"if" => blk: {
                const full = tree.fullIf(node).?;
                break :blk .{ full.ast.cond_expr, full.payload_token orelse continue };
            },
            else => continue,
        };
        const root = kept.rootOf(tree, condition) orelse continue;
        const root_name = tree.tokenSlice(tree.nodeMainToken(root));
        const captured = captureName(tree, payload) orelse continue;
        for (names.items) |n| if (std.mem.eql(u8, n, root_name)) {
            try names.append(arena, captured);
            break;
        };
    }
    var nodes = body;
    while (nodes.next()) |node| {
        _, const operand = refill.releaseCall(t, node) orelse continue;
        const root = kept.rootOf(tree, operand) orelse continue;
        const root_name = tree.tokenSlice(tree.nodeMainToken(root));
        for (names.items) |n| if (std.mem.eql(u8, n, root_name)) return node;
    }
    return null;
}

/// The first `try`, or `catch` or `orelse` that returns, in `body`.
fn failure(tree: *const Ast, body: types.Within) ?Node.Index {
    var first: ?Node.Index = null;
    var nodes = body;
    while (nodes.next()) |node| {
        const fails = switch (tree.nodeTag(node)) {
            .@"try" => true,
            .@"catch", .@"orelse" => torn.returns(tree, tree.nodeData(node).node_and_node[1]),
            else => false,
        };
        if (fails and (first == null or tree.nodeMainToken(node) < tree.nodeMainToken(first.?))) first = node;
    }
    return first;
}

/// Whether `body` takes an element out of the list as it goes:
/// `swapRemove`, `orderedRemove` or `pop` called on it.
fn takesApart(tree: *const Ast, body: types.Within, list: []const u8) bool {
    var nodes = body;
    while (nodes.next()) |node| {
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        if (tree.nodeTag(call.ast.fn_expr) != .field_access) continue;
        const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
        const name = tree.tokenSlice(method);
        if (!std.mem.eql(u8, name, "swapRemove") and !std.mem.eql(u8, name, "orderedRemove") and !std.mem.eql(u8, name, "pop")) continue;
        if (std.mem.eql(u8, tree.getNodeSource(receiver), list)) return true;
    }
    return false;
}

/// The statement after `loop`, in its block, that empties the list:
/// `clearRetainingCapacity`, `clearAndFree`, `shrinkRetainingCapacity` or
/// `shrinkAndFree` on it, or a store to its `items.len`.
fn emptiedAfter(tree: *const Ast, parents: []const Node.OptionalIndex, loop: Node.Index, list: []const u8) ?Node.Index {
    const block = parents[@backingInt(loop)].unwrap() orelse return null;
    var buffer: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, block) orelse return null;
    const at = std.mem.findScalar(Node.Index, statements, loop) orelse return null;
    for (statements[at + 1 ..]) |statement| {
        var call_buffer: [1]Node.Index = undefined;
        if (tree.fullCall(&call_buffer, statement)) |call| {
            if (tree.nodeTag(call.ast.fn_expr) == .field_access) {
                const receiver, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
                const name = tree.tokenSlice(method);
                const empties = std.mem.eql(u8, name, "clearRetainingCapacity") or std.mem.eql(u8, name, "clearAndFree") or
                    std.mem.eql(u8, name, "shrinkRetainingCapacity") or std.mem.eql(u8, name, "shrinkAndFree");
                if (empties and std.mem.eql(u8, tree.getNodeSource(receiver), list)) return statement;
            }
        }
        var stores = syntax.stores(tree, statement);
        while (stores.next()) |store| {
            const text = tree.getNodeSource(store.place);
            if (std.mem.startsWith(u8, text, list) and std.mem.eql(u8, text[list.len..], ".items.len")) return statement;
        }
    }
    return null;
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col list <- what fails ; reset`, in source order.
fn expectSweep(source: [:0]const u8, expected: []const u8) !void {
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
        const s = finding.detail.sweep;
        try out.writer.print("{d}:{d} {s} <- {s} ; {s}\n", .{ loc.line + 1, loc.column + 1, s.list, s.fails, s.reset });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a loop frees what a list holds, can fail part way, and empties the list only after it (#65)" {
    try expectSweep(
        \\fn flush(self: *Queue) !void { for (self.queue.items) |m| { try self.send(m); self.gpa.free(m); } self.queue.clearRetainingCapacity(); }
        \\fn frame(self: *Images, gpa: Allocator) !void { var kept: usize = 0; for (self.quarantine.items) |freed| { if (freed.old) { switch (freed.space) { .span => |s| try self.free(gpa, s), .texture => |t| { t.deinit(); gpa.destroy(t); } } } else { self.quarantine.items[kept] = freed; kept += 1; } } self.quarantine.shrinkRetainingCapacity(kept); }
        \\fn lengths(q: *Queue) !void { for (q.items.items) |*it| { it.deinit(q.gpa); _ = q.next() orelse return error.Empty; } q.items.items.len = 0; }
        \\fn otherTaken(self: *Queue) !void { for (self.queue.items) |m| { try self.send(m); self.gpa.free(m); _ = self.sent.pop(); } self.queue.clearRetainingCapacity(); }
    ,
        \\1:79 self.queue <- self.send ; self.queue.clearRetainingCapacity()
        \\2:202 self.quarantine <- self.free ; self.quarantine.shrinkRetainingCapacity(kept)
        \\3:59 q.items <- q.next ; q.items.items.len = 0
        \\4:84 self.queue <- self.send ; self.queue.clearRetainingCapacity()
        \\
    );
}

test "a loop frees each by its own free, handed the allocator (#521)" {
    try expectSweep(
        \\fn flush(self: *Queue) !void { for (self.queue.items) |m| { try self.send(m); m.free(self.gpa); } self.queue.clearRetainingCapacity(); }
    , "1:79 self.queue <- self.send ; self.queue.clearRetainingCapacity()\n");
}

test "not reported: taken apart, a local, no failure, not emptied after, reset on error" {
    try expectSweep(
        \\fn apart(self: *Queue) !void { for (self.queue.items) |m| { try self.send(m); self.gpa.free(m); _ = self.queue.pop(); } self.queue.clearRetainingCapacity(); }
        \\fn local(gpa: Allocator) !void { var q: List = .empty; for (q.items) |m| { try send(m); gpa.free(m); } q.clearRetainingCapacity(); }
        \\fn sure(self: *Queue) void { for (self.queue.items) |m| self.gpa.free(m); self.queue.clearRetainingCapacity(); }
        \\fn caught(self: *Queue) void { for (self.queue.items) |m| { self.send(m) catch {}; self.gpa.free(m); } self.queue.clearRetainingCapacity(); }
        \\fn kept(self: *Queue) !void { for (self.queue.items) |m| { try self.send(m); self.gpa.free(m); } }
        \\fn notItems(self: *Queue) !void { for (self.queue.nodes) |m| { try self.send(m); self.gpa.free(m); } self.queue.clearRetainingCapacity(); }
        \\fn otherEmptied(self: *Queue) !void { for (self.queue.items) |m| { try self.send(m); self.gpa.free(m); } self.sent.clearRetainingCapacity(); }
        \\fn otherLength(self: *Queue) !void { for (self.queue.items) |m| { try self.send(m); self.gpa.free(m); } self.sent.items.len = 0; }
        \\fn otherFreed(self: *Queue) !void { for (self.queue.items) |m| { try self.send(m); self.gpa.free(self.scratch); } self.queue.clearRetainingCapacity(); }
        \\fn otherCapture(self: *Queue) !void { for (self.queue.items) |m| { try self.send(m); if (self.extra) |x| self.gpa.free(x); } self.queue.clearRetainingCapacity(); }
        \\fn reset(self: *Queue) !void { errdefer self.queue.clearRetainingCapacity(); for (self.queue.items) |m| { try self.send(m); self.gpa.free(m); } self.queue.clearRetainingCapacity(); }
    , "");
}
