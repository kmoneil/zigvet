//! Rule fifty, lost: what a call was to add to a list or a map its caller
//! keeps, dropped with the call's failure where a caller could be told.
//!
//!     fn link(r: *Renderer, url: []const u8) Allocator.Error!void {
//!         r.noteAttachment(url);
//!     }
//!     fn noteAttachment(r: *Renderer, url: []const u8) void {
//!         const id = parseId(url) orelse return;
//!         r.refs.attachments.append(r.arena, id) catch {};
//!     }
//!
//! With no memory left the item is not added and nothing says so: what the
//! render hands back looks complete, and whoever deletes the attachments no
//! post uses deletes one that is used (#140). No test takes the path.
//!
//! By its shape alone, most such code is meant: a cache, a log, a callback
//! whose signature has no error. So the question is whether the error had a
//! way out. Reported is `catch {}` or `catch return;` on a call that adds
//! to a container with an allocator (`append`, `put`, `getOrPut`), the
//! container reached from a parameter or a container-level `var`, in a
//! function that can return error.OutOfMemory itself, or in one that no
//! other file calls and that is called, outside the tests, only where that
//! error can be returned, by that caller or by all of its own.
//!
//! Not reported: a `catch` that does anything; one in a `defer`, where
//! there is no `try`, or on the way out with another error; a container of
//! the function's own; room made ahead (`ensureTotalCapacity`) under
//! `catch {}`, which loses nothing; a cache, by its name, or where the
//! function returns what it adds; a comment at the call that says what comes
//! of it (`// No room is a node kept longer.`); and code in a test.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const Calls = @import("calls.zig").Calls;
const errors = @import("errors.zig");
const expect = @import("expect.zig");
const held = @import("held.zig");
const rootOf = @import("kept.zig").rootOf;
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;

/// How many calls, each in the function the next one calls, are followed up
/// to one that can fail.
const deepest = 32;

/// How many places a name is written are read. A function's written more
/// often is taken to be used in some other way than a call.
const most_uses = 1024;

/// How many bytes before a call, and after it, are read for a comment. Each
/// of many calls on one long line would read all of it.
const most_comment = 1024;

/// Appends a finding for every item lost with a failure that a caller could
/// have been told of. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    var rule: Rule = .{ .arena = arena, .t = t, .calls = .{ .arena = arena, .t = t, .tests = true } };
    for (0..t.tree.nodes.len) |i| {
        const loss = Loss.at(t, @fromBackingInt(@intCast(i))) orelse continue;
        const way = try rule.wayOut(loss.function, 0) orelse continue;
        try findings.append(arena, try rule.finding(loss, way));
    }
}

/// An item that is not added when memory runs out, with nothing said.
const Loss = struct {
    call: Node.Index,
    added: Added,
    dropped: Dropped,
    /// The function it is in.
    function: Node.Index,

    /// The one `node`, a `catch`, makes. Null where nothing is lost that is
    /// there after the function returns, where the error has another place
    /// to go or none, and where the loss is meant.
    fn at(t: Types, node: Node.Index) ?Loss {
        const tree = t.tree;
        if (tree.nodeTag(node) != .@"catch") return null;
        const call, const handler = tree.nodeData(node).node_and_node;
        const dropped = Dropped.by(tree, handler) orelse return null;
        const added = Added.by(t, call) orelse return null;
        if (dropped == .empty and makesRoom(added.method)) return null;
        const function = t.enclosingFn(node) orelse return null;
        if (!outlives(t, function, added.place) or isCache(tree, function, added.place)) return null;
        if (added.value) |value| if (isReturned(t, function, value)) return null;
        if (!canTry(t, node) or inAnyTest(t, node) or isExplained(tree, node)) return null;
        return .{ .call = call, .added = added, .dropped = dropped, .function = function };
    }
};

/// How a `catch` drops the error.
const Dropped = enum {
    /// `catch {}`: the function goes on.
    empty,
    /// `catch return;`
    returned,

    fn by(tree: *const Ast, handler: Node.Index) ?Dropped {
        return switch (tree.nodeTag(handler)) {
            .block_two, .block_two_semicolon => if (tree.nodeData(handler).opt_node_and_opt_node[0] == .none) .empty else null,
            .@"return" => if (tree.nodeData(handler).opt_node == .none) .returned else null,
            else => null,
        };
    }
};

/// A call that adds to a container with an allocator.
const Added = struct {
    /// `r.refs.attachments.append`
    callee: Node.Index,
    /// `r.refs.attachments`
    place: Node.Index,
    method: []const u8,
    /// The last thing it is given, where that is a name.
    value: ?[]const u8,

    fn by(t: Types, node: Node.Index) ?Added {
        const tree = t.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse return null;
        if (tree.nodeTag(call.ast.fn_expr) != .field_access or call.ast.params.len == 0) return null;
        const place, const token = tree.nodeData(call.ast.fn_expr).node_and_token;
        const method = tree.tokenSlice(token);
        if (!held.isAdding(method) or !isAllocator(t, call.ast.params[0])) return null;
        const last = call.ast.params[call.ast.params.len - 1];
        return .{
            .callee = call.ast.fn_expr,
            .place = place,
            .method = method,
            .value = if (tree.nodeTag(last) == .identifier) tree.tokenSlice(tree.nodeMainToken(last)) else null,
        };
    }
};

/// Whether `method` makes room for items to come and adds none.
fn makesRoom(method: []const u8) bool {
    return std.mem.startsWith(u8, method, "ensure") or std.mem.eql(u8, method, "setCapacity");
}

/// Whether `node`, a call's first argument, is an allocator, by its type or
/// else its name. A database's `tx.insert(User, row)` and a queue's
/// `put(io, item)` take none, and fail for other reasons.
fn isAllocator(t: Types, node: Node.Index) bool {
    const tree = t.tree;
    if (t.typeOf(node, 0)) |of| return std.mem.endsWith(u8, tree.getNodeSource(of), "Allocator");
    var buffer: [1]Node.Index = undefined;
    const named = if (tree.fullCall(&buffer, node)) |call| call.ast.fn_expr else node;
    const name = syntax.lastName(tree, named) orelse return false;
    if (std.mem.eql(u8, name, "a")) return true;
    return hasAny(name, &.{ "alloc", "gpa", "arena", "ally" });
}

/// Whether what `place` names is there after `function` returns: it is
/// reached from a parameter or a container-level `var`.
fn outlives(t: Types, function: Node.Index, place: Node.Index) bool {
    const tree = t.tree;
    const root = rootOf(tree, place) orelse return false;
    const name = tree.tokenSlice(tree.nodeMainToken(root));
    if (types.parameter(tree, function, name) != null) return true;
    const decl = t.declaredVariable(root, name) orelse return false;
    return t.enclosingFn(decl) == null and tree.tokenTag(tree.fullVarDecl(decl).?.ast.mut_token) == .keyword_var;
}

/// Whether `place` is named as something that only saves work, and that
/// may miss an item, or is part of a parameter whose type is:
/// `self.glyph_cache`, `self.map` with `self: *RouteCache`.
fn isCache(tree: *const Ast, function: Node.Index, place: Node.Index) bool {
    const names: []const []const u8 = &.{ "cache", "memo", "lru", "mru", "recent" };
    if (hasAny(tree.getNodeSource(place), names)) return true;
    const root = rootOf(tree, place) orelse return false;
    const param = types.parameter(tree, function, tree.tokenSlice(tree.nodeMainToken(root))) orelse return false;
    return hasAny(tree.getNodeSource(param.type_expr orelse return false), names);
}

/// Whether `function` returns `value`, which it also adds: the caller has
/// it, and what was to hold it only saves making it again, as in a lookup
/// that makes what it does not find.
fn isReturned(t: Types, function: Node.Index, value: []const u8) bool {
    const tree = t.tree;
    const uses = t.mentionsIn(function, value);
    if (uses.len > most_uses) return false;
    for (uses) |use| {
        if (tree.tokenTag(use.token - 1) == .keyword_return and tree.tokenTag(use.token + 1) == .semicolon) return true;
    }
    return false;
}

/// Whether `node` can be a `try`, and no other error is on its way: it is
/// in no `defer`, and in nothing a `catch` or an `else |err|` runs.
fn canTry(t: Types, node: Node.Index) bool {
    const tree = t.tree;
    var child = node;
    while (t.parents[@backingInt(child)].unwrap()) |parent| : (child = parent) switch (tree.nodeTag(parent)) {
        .fn_decl, .test_decl => return true,
        .@"defer", .@"errdefer" => return false,
        .@"catch" => if (tree.nodeData(parent).node_and_node[1] == child) return false,
        .@"if" => {
            const full = tree.fullIf(parent).?;
            if (full.error_token != null and full.ast.else_expr == child.toOptional()) return false;
        },
        else => {},
    };
    return true;
}

/// Whether `node` is in a test, or in a function of a type a test declares.
fn inAnyTest(t: Types, node: Node.Index) bool {
    var child = node;
    while (t.parents[@backingInt(child)].unwrap()) |parent| : (child = parent) {
        if (t.tree.nodeTag(parent) == .test_decl) return true;
    }
    return false;
}

/// Whether a comment at `node`, on the lines right above its own or at the
/// end of its last, speaks of the failure.
fn isExplained(tree: *const Ast, node: Node.Index) bool {
    const source = tree.source;
    const last = tree.lastToken(node);
    const after = source[tree.tokenStart(last) + tree.tokenSlice(last).len ..];
    const rest = std.mem.sliceTo(after[0..@min(after.len, most_comment)], '\n');
    if (std.mem.find(u8, rest, "//")) |at| if (saysSo(rest[at..])) return true;
    const start = tree.tokenStart(tree.firstToken(node));
    var above = std.mem.splitBackwardsScalar(u8, source[start -| most_comment..start], '\n');
    _ = above.first();
    while (above.next()) |line| {
        const text = std.mem.trimStart(u8, line, " \t");
        if (!std.mem.startsWith(u8, text, "//")) return false;
        if (saysSo(text)) return true;
    }
    return false;
}

fn saysSo(comment: []const u8) bool {
    return hasAny(comment, &.{ "memory", "room", "grow", "oom", "best effort", "best-effort", "fail", "drop", "lost", "lose", "miss", "ignore" });
}

fn hasAny(text: []const u8, parts: []const []const u8) bool {
    for (parts) |part| if (std.ascii.findIgnoreCase(text, part) != null) return true;
    return false;
}

/// How the error could have got out.
const Way = union(enum) {
    /// The function around the call can return it.
    itself,
    /// This one of its callers, and every other, can.
    caller: struct { function: Node.Index, call: Node.Index },
};

const Rule = struct {
    arena: Allocator,
    t: Types,
    calls: Calls,
    /// What is known of each function asked about. One whose callers are
    /// being asked has no way out by itself.
    known: std.AutoHashMapUnmanaged(Node.Index, ?Way) = .empty,

    fn wayOut(r: *Rule, function: Node.Index, depth: u8) Allocator.Error!?Way {
        if (r.known.get(function)) |way| return way;
        try r.known.put(r.arena, function, null);
        const way: ?Way = if (types.canFail(r.t.tree, function))
            (if (canRunOut(r.t, function)) .itself else null)
        else
            try r.byCallers(function, depth);
        try r.known.put(r.arena, function, way);
        return way;
    }

    /// The first caller of `function`, which cannot fail, when each can
    /// hand the error on in its place: all of them are in the file, and
    /// `function` is used for nothing but calls.
    fn byCallers(r: *Rule, function: Node.Index, depth: u8) Allocator.Error!?Way {
        const tree = r.t.tree;
        if (depth == deepest or isDeclaredForOthers(tree, function)) return null;
        const made = try r.calls.of(function);
        if (!r.onlyCalled(function, made.len)) return null;
        var first: ?Way = null;
        for (made) |call| {
            if (r.t.inTest(call.node)) continue;
            const caller = r.t.enclosingFn(call.node) orelse return null;
            if (caller == function) continue;
            if (!canTry(r.t, call.node) or try r.wayOut(caller, depth + 1) == null) return null;
            if (first == null) first = .{ .caller = .{ .function = caller, .call = call.node } };
        }
        return first;
    }

    /// Whether the name of `function` is written `calls` times, and where
    /// functions of that name are declared: a use that is not one of its
    /// calls may hand it to something that takes it as it is.
    fn onlyCalled(r: *Rule, function: Node.Index, made: usize) bool {
        const tree = r.t.tree;
        const uses = r.t.mentionsBetween(0, @intCast(tree.tokens.len - 1), types.fnName(tree, function));
        if (uses.len > most_uses) return false;
        var others: usize = 0;
        for (uses) |use| {
            if (use.token == 0 or tree.tokenTag(use.token - 1) != .keyword_fn) others += 1;
        }
        return others == made;
    }

    fn finding(r: *Rule, loss: Loss, way: Way) Allocator.Error!Finding {
        const tree = r.t.tree;
        return .{
            .offset = tree.tokenStart(tree.firstToken(loss.call)),
            .hint = try r.hint(way, loss.function, loss.call),
            .detail = .{ .lost = .{
                .callee = tree.getNodeSource(loss.added.callee),
                .handler = switch (loss.dropped) {
                    .empty => "catch {}",
                    .returned => "catch return",
                },
                .place = tree.getNodeSource(loss.added.place),
                .function = types.fnName(tree, loss.function),
                .caller = switch (way) {
                    .itself => null,
                    .caller => |by| .{ .name = types.fnName(tree, by.function), .line = try r.t.line(by.call) },
                },
            } },
        };
    }

    /// What to write, where `call` is the one whose failure is dropped.
    fn hint(r: *Rule, way: Way, function: Node.Index, call: Node.Index) Allocator.Error![]const u8 {
        const tree = r.t.tree;
        const written = tree.getNodeSource(call);
        const by = switch (way) {
            .itself => return r.arena.print("let the caller know: `try {s}`", .{written}),
            .caller => |by| by,
        };
        const set = if (r.t.member(.root, .variable, "Allocator") != null) "Allocator.Error" else "std.mem.Allocator.Error";
        return r.arena.print("let the caller know: `try {s}`, `{s}!{s}` for what `{s}` returns, and a `try` where it is called, as in `{s}` on line {d}", .{ written, set, tree.getNodeSource(types.returned(tree, function).?), types.fnName(tree, function), types.fnName(tree, by.function), try r.t.line(by.call) });
    }
};

/// Whether something outside the file may call `function`, or hold it to
/// its signature: it is `pub`, `export`, or has a calling convention.
fn isDeclaredForOthers(tree: *const Ast, function: Node.Index) bool {
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, function).?;
    if (proto.visib_token != null or proto.ast.callconv_expr != .none) return true;
    const before = proto.extern_export_inline_token orelse return false;
    return tree.tokenTag(before) == .keyword_export;
}

/// Whether `function`, which can fail, can return error.OutOfMemory: its
/// error set is inferred, is `anyerror`, or names it.
fn canRunOut(t: Types, function: Node.Index) bool {
    const set = errors.setOf(t.tree, function) orelse return true;
    return syntax.isName(t.tree, set, "anyerror") or errors.holds(t, set, .out_of_memory);
}

/// Runs the rule over `source` and compares one line per finding, `line:col
/// callee: handler (function)`, with the caller and its line where it is one
/// that can return the error, in source order.
fn expectLost(source: [:0]const u8, expected: []const u8) !void {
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
        const l = finding.detail.lost;
        try out.writer.print("{d}:{d} {s}: {s} ({s}", .{ loc.line + 1, loc.column + 1, l.callee, l.handler, l.function });
        if (l.caller) |caller| try out.writer.print(", {s} on {d}", .{ caller.name, caller.line });
        try out.writer.writeAll(")\n");
    }
    try expect.findings(@src(), expected, out.written());
}

test "an item dropped by a helper whose callers can all fail (#140)" {
    try expectLost(
        \\const Allocator = @import("std").mem.Allocator;
        \\const Renderer = struct {
        \\    arena: Allocator,
        \\    fn link(r: *Renderer, url: []const u8) Allocator.Error!void {
        \\        r.noteAttachment(url);
        \\    }
        \\    fn image(r: *Renderer, url: []const u8) !void { r.noteAttachment(url); }
        \\    fn noteAttachment(r: *Renderer, url: []const u8) void {
        \\        const id = parseId(url) orelse return;
        \\        r.refs.attachments.append(r.arena, id) catch {};
        \\    }
        \\};
        \\test "t" { var r: Renderer = undefined; r.noteAttachment("1"); }
    ,
        \\10:9 r.refs.attachments.append: catch {} (noteAttachment, link on 5)
        \\
    );
}

test "an item dropped in a function that can return the error itself" {
    try expectLost(
        \\pub fn inferred(s: *S, x: u8) !void { s.items.append(s.gpa, x) catch {}; }
        \\pub fn written(s: *S, x: u8) std.mem.Allocator.Error!void { s.items.append(s.gpa, x) catch {}; }
        \\pub fn any(s: *S, x: u8) anyerror!void { s.items.append(s.gpa, x) catch {}; }
        \\pub fn back(s: *S, x: u8) !void { const e = s.map.getOrPut(s.gpa, x) catch return; e.value_ptr.* = x; }
        \\pub fn roomBack(s: *S, x: u8) !void { s.items.ensureUnusedCapacity(s.gpa, 1) catch return; s.items.appendAssumeCapacity(x); }
        \\pub fn typed(list: *std.ArrayList(u8), mem: std.mem.Allocator) !void { list.append(mem, 1) catch {}; }
        \\pub fn called(s: *S) !void { s.items.append(s.state.allocator(), 1) catch {}; }
        \\var seen: std.ArrayList(u8) = .empty;
        \\pub fn global(gpa: Allocator) !void { seen.append(gpa, 1) catch {}; }
        \\pub fn more(s: *S, x: u8) !u8 { s.items.append(s.gpa, x) catch {}; return x + 1; }
        \\pub fn taken(s: *S, r: anyerror!u8) !void { if (r) |x| { s.items.append(s.gpa, x) catch {}; } else |err| return err; }
    ,
        \\1:39 s.items.append: catch {} (inferred)
        \\2:61 s.items.append: catch {} (written)
        \\3:42 s.items.append: catch {} (any)
        \\4:45 s.map.getOrPut: catch return (back)
        \\5:39 s.items.ensureUnusedCapacity: catch return (roomBack)
        \\6:72 list.append: catch {} (typed)
        \\7:30 s.items.append: catch {} (called)
        \\9:39 seen.append: catch {} (global)
        \\10:33 s.items.append: catch {} (more)
        \\11:58 s.items.append: catch {} (taken)
        \\
    );
}

test "a caller further up can return it, and a function that calls itself" {
    try expectLost(
        \\fn deep(s: *S, n: u8) void { s.items.append(s.gpa, n) catch {}; if (n > 0) deep(s, n - 1); }
        \\fn middle(s: *S) void { deep(s, 3); }
        \\pub fn top(s: *S) !void { middle(s); }
        \\fn one(s: *S) *S { s.items.append(s.gpa, 1) catch {}; return s; }
        \\pub fn usesOne(s: *S) !void { _ = one(s); }
    ,
        \\1:30 s.items.append: catch {} (deep, middle on 2)
        \\4:20 s.items.append: catch {} (one, usesOne on 5)
        \\
    );
}

test "no way out for the error: not reported" {
    try expectLost(
        \\pub fn callback(s: *S, x: u8) void { s.items.append(s.gpa, x) catch {}; }
        \\pub fn asks(s: *S) !void { callback(s, 1); }
        \\fn mixed(s: *S) void { s.items.append(s.gpa, 1) catch {}; }
        \\pub fn can(s: *S) !void { mixed(s); }
        \\pub fn cannot(s: *S) void { mixed(s); }
        \\fn handler(s: *S) void { s.items.append(s.gpa, 1) catch {}; }
        \\pub fn hands(s: *S) !void { handler(s); s.on(handler); }
        \\fn uncalled(s: *S) void { s.items.append(s.gpa, 1) catch {}; }
        \\pub fn canceled(s: *S) std.Io.Cancelable!void { s.items.append(s.gpa, 1) catch {}; }
        \\pub fn other(s: *S) error{Bad}!void { s.items.append(s.gpa, 1) catch {}; }
        \\pub fn unknown(s: *S) Theirs!void { s.items.append(s.gpa, 1) catch {}; }
        \\export fn exported(s: *S) void { s.items.append(s.gpa, 1) catch {}; }
        \\pub fn callsExported(s: *S) !void { exported(s); }
        \\fn byC(s: *S) callconv(.c) void { s.items.append(s.gpa, 1) catch {}; }
        \\pub fn callsC(s: *S) !void { byC(s); }
        \\fn cleans(s: *S) void { s.items.append(s.gpa, 1) catch {}; }
        \\pub fn defers(s: *S) !void { defer cleans(s); try s.run(); }
        \\fn ping(s: *S) void { s.items.append(s.gpa, 1) catch {}; pong(s); }
        \\fn pong(s: *S) void { ping(s); }
        \\fn tested(s: *S) void { s.items.append(s.gpa, 1) catch {}; }
        \\test "t" { tested(&s); }
        \\const top = made(&s);
        \\fn made(s: *S) u8 { s.items.append(s.gpa, 1) catch {}; return 1; }
        \\pub fn makes(s: *S) !u8 { return made(s); }
    , "");
}

test "nothing the caller keeps is lost, or it is meant: not reported" {
    try expectLost(
        \\pub fn local(gpa: Allocator) !void { var list: std.ArrayList(u8) = .empty; list.append(gpa, 1) catch {}; }
        \\pub fn flagged(s: *S) !void { s.items.append(s.gpa, 1) catch { s.failed = true; }; }
        \\pub fn answers(s: *S) !bool { s.items.append(s.gpa, 1) catch return false; return true; }
        \\pub fn room(s: *S) !void { s.items.ensureTotalCapacity(s.gpa, 9) catch {}; try s.items.append(s.gpa, 1); }
        \\pub fn exact(s: *S) !void { s.items.setCapacity(s.gpa, 9) catch {}; try s.items.append(s.gpa, 1); }
        \\pub fn cached(s: *S) !void { s.glyph_cache.put(s.gpa, 1, 2) catch {}; }
        \\pub fn route(self: *RouteCache) !void { self.map.put(self.gpa, 1, 2) catch {}; }
        \\pub fn recent(s: *S) !void { s.mru.insert(s.gpa, 0, 2) catch {}; }
        \\pub fn memo(s: *S, k: u8) !u8 { if (s.map.get(k)) |v| return v; const v = try make(k); s.map.put(s.gpa, k, v) catch {}; return v; }
        \\pub fn row(tx: *Tx) !void { tx.insert(User, .{ .name = "a" }) catch {}; }
        \\pub fn queued(s: *S, io: std.Io) !void { s.queue.put(io, 1) catch return; }
        \\pub fn printed(s: *S) !void { s.log.print("x", .{}) catch {}; }
        \\pub fn copied(s: *S) !void { const own = s.items.clone(s.gpa) catch return; s.use(own); }
        \\pub fn late(s: *S) !void { defer s.items.append(s.gpa, 1) catch {}; try s.run(); }
        \\pub fn undone(s: *S) !void { errdefer s.items.append(s.gpa, 1) catch {}; try s.run(); }
        \\pub fn failing(s: *S) !void { s.run() catch |err| { s.errors.append(s.gpa, 1) catch {}; return err; }; }
        \\pub fn failed(s: *S) !void { if (s.run()) |_| {} else |err| { s.errors.append(s.gpa, 1) catch {}; return err; } }
        \\test "t" { s.items.append(gpa, 1) catch {}; }
        \\test "u" { const D = struct { fn on(s: *S) !void { s.items.append(s.gpa, 1) catch {}; } }; try D.on(&s); }
        \\pub fn free(s: *S) !void { free(1, 2) catch {}; s.f() catch {}; }
        \\const fixed: std.ArrayList(u8) = .empty;
        \\pub fn constant(gpa: Allocator) !void { fixed.append(gpa, 1) catch {}; }
        \\pub fn made(s: *S) !void { s.list().append(s.gpa, 1) catch {}; }
    , "");
}

test "a comment at the call that says what comes of it" {
    try expectLost(
        \\pub fn above(s: *S, n: *Node) !void {
        \\    // No room is a subtree not freed,
        \\    // never one freed early.
        \\    s.candidates.put(s.gpa, n, {}) catch {};
        \\}
        \\pub fn beside(s: *S, n: *Node) !void {
        \\    s.candidates.put(s.gpa, n, {}) catch {}; // best effort
        \\}
        \\pub fn elsewhere(s: *S, n: *Node) !void {
        \\    // Never fails.
        \\    s.other();
        \\    s.candidates.put(s.gpa, n, {}) catch {};
        \\}
        \\pub fn of_something_else(s: *S, n: *Node) !void {
        \\    // The node may be freed.
        \\    s.candidates.put(s.gpa, n, {}) catch {}; // later
        \\}
    ,
        \\12:5 s.candidates.put: catch {} (elsewhere)
        \\16:5 s.candidates.put: catch {} (of_something_else)
        \\
    );
}

test "a function on the file's first line, and one called more often than is read" {
    try expectLost("pub fn f(s: *S) !void { s.l.append(s.gpa, 1) catch {}; }",
        \\1:25 s.l.append: catch {} (f)
        \\
    );
    const gpa = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    try source.appendSlice(gpa, "fn f(s: *S) void { s.l.append(s.gpa, 1) catch {}; }\npub fn g(s: *S) !void {\n");
    for (0..most_uses) |_| try source.appendSlice(gpa, "    f(s);\n");
    try source.appendSlice(gpa, "}\n\x00");
    try expectLost(source.items[0 .. source.items.len - 1 :0], "");
}
