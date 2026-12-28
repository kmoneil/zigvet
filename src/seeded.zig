//! Rule fifty-one, seeded: a function that makes its data from a seed, by
//! draws of a `usize`, which are other draws on a 32-bit target.
//!
//!     fn wordsText(buf: []u8, seed: u64) []u8 {
//!         var prng: std.Random.DefaultPrng = .init(seed);
//!         const random = prng.random();
//!         ... words[random.uintLessThan(usize, words.len)] ...
//!     }
//!
//! `Random.int(T)` reads as many bytes from the generator as a `T` has, so
//! with `usize` both what is drawn and where the generator is after it go
//! by the target's word. The seed that names one text on x86_64 names
//! another on wasm32: a digest of it differs there, and a seed that fails
//! in one place cannot be run again in the other (#506). std says so of
//! `enumValue` and `shuffle`, which draw an index as a `usize`.
//!
//! Nearly every draw of a `usize` picks an index or a length in a
//! randomized test, where another sequence is as good as any. What is
//! reported is a function for which the seed is the name of what it makes:
//! it makes a generator from a parameter, draws from it, and returns
//! something or stores what it drew through a parameter. The draws may be
//! in a function of the file that is handed the generator. Reported once,
//! at the first draw.
//!
//! Not reported: a function that checks as it goes, or hands the generator
//! to one that does, which calls an `expect` or a `check`, or returns an
//! error it names; one that returns nothing, or a `bool`, and `main`; a seed
//! taken from the clock or from another generator; a generator seeded with a
//! number, as a test's is; and `DefaultCsprng`, whose seed is a secret and
//! not a name.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const expect = @import("expect.zig");
const rootOf = @import("kept.zig").rootOf;
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;

/// std's generators for a sequence to have again.
const generators = [_][]const u8{ "DefaultPrng", "Xoshiro256", "Xoroshiro128", "Pcg", "Sfc64", "RomuTrio", "Isaac64", "SplitMix64" };

/// How many calls, each in the function the one before it calls, are
/// followed to the draws.
const deepest = 4;

/// How many names of the generator are followed in a function, and how many
/// generators it makes are asked about.
const most_names = 16;

/// How many nodes of a seed, and of the locals it is made of, are read.
const most_seed = 256;

/// How many nodes are read in all of a file's functions that are handed a
/// generator: many functions may hand one to the same long one.
const most_read = 1 << 20;

/// Appends a finding for every function that gives other data on a 32-bit
/// target for the same seed. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    // Most files draw nothing.
    if (std.mem.find(u8, tree.source, "Random") == null) return;
    var rule: Rule = .{ .arena = arena, .t = t, .findings = findings };
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        const decl = tree.fullVarDecl(node) orelse continue;
        if (seedOf(tree, decl) == null) continue;
        const function = t.enclosingFn(node) orelse continue;
        if ((try rule.asked.getOrPut(arena, function)).found_existing) continue;
        try rule.madeBy(function);
    }
}

/// What the generator that `decl` declares is seeded with: `seed` of
/// `var prng: std.Random.DefaultPrng = .init(seed);`.
fn seedOf(tree: *const Ast, decl: Ast.full.VarDecl) ?Node.Index {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, decl.ast.init_node.unwrap() orelse return null) orelse return null;
    if (call.ast.params.len != 1 or !syntax.lastNameIs(tree, call.ast.fn_expr, "init") and tree.nodeTag(call.ast.fn_expr) != .enum_literal) return null;
    const of = decl.ast.type_node.unwrap() orelse switch (tree.nodeTag(call.ast.fn_expr)) {
        .field_access => tree.nodeData(call.ast.fn_expr).node_and_token[0],
        else => return null,
    };
    const name = syntax.lastName(tree, of) orelse return null;
    for (generators) |generator| if (std.mem.eql(u8, name, generator)) return call.ast.params[0];
    return null;
}

/// What a seed is made of.
const Named = struct {
    t: Types,
    function: Node.Index,
    /// Whether some of it differs from run to run, or is not known.
    outside: bool = false,
    left: usize = most_seed,

    /// Whether `seed` is made of what the function is given, by itself or
    /// through a local.
    fn by(n: *Named, seed: Node.Index, depth: u8) bool {
        const tree = n.t.tree;
        var given = false;
        var nodes = n.t.within(seed, .everything);
        while (nodes.next()) |node| {
            if (n.left == 0 or depth > deepest) n.outside = true;
            if (n.outside) return false;
            n.left -= 1;
            if (tree.nodeTag(node) != .identifier) continue;
            const name = tree.tokenSlice(tree.nodeMainToken(node));
            if (types.parameter(tree, n.function, name)) |param| {
                n.outside = isOutside(tree, name, param);
                given = true;
            } else if (n.t.localInit(node)) |init| {
                given = n.by(init, depth + 1) or given;
            }
        }
        return given;
    }
};

/// Whether a parameter is a way to the clock, the system's randomness, or a
/// generator of the caller's.
fn isOutside(tree: *const Ast, name: []const u8, param: types.Parameter) bool {
    if (std.mem.eql(u8, name, "io")) return true;
    const written = tree.getNodeSource(param.type_expr orelse return false);
    return std.mem.endsWith(u8, written, "Random") or std.mem.endsWith(u8, written, "Io");
}

const Rule = struct {
    arena: Allocator,
    t: Types,
    findings: *std.ArrayList(Finding),
    /// The functions that make a generator, each once.
    asked: std.AutoHashMapUnmanaged(Node.Index, void) = .empty,
    /// The draws reported: one may be reached from several functions.
    reported: std.AutoHashMapUnmanaged(Node.Index, void) = .empty,
    /// How much of `most_read` is left.
    left: usize = most_read,

    /// Reports `function`, which makes a generator from a parameter, if it
    /// gives what it draws and draws a `usize` for it.
    fn madeBy(r: *Rule, function: Node.Index) Allocator.Error!void {
        const tree = r.t.tree;
        var draws: Draws = .{ .arena = r.arena, .t = r.t, .left = &r.left };
        try draws.in(function, null, 0);
        const first = draws.first orelse return;
        if (draws.checks) return;
        const gives: Gives = if (returnsData(tree, function)) .returns else if (draws.stored) .writes else return;
        if ((try r.reported.getOrPut(r.arena, first.call)).found_existing) return;
        try r.findings.append(r.arena, .{
            .offset = tree.tokenStart(tree.firstToken(first.call)),
            .hint = try r.arena.print("draw by a fixed width, which gives on every target what this gives on a 64-bit one: {s}", .{try first.fixed(r.arena, tree)}),
            .detail = .{ .seeded = .{
                .draw = tree.getNodeSource(first.call),
                .function = types.fnName(tree, function),
                .writes = gives == .writes,
                .index = first.kind == .choice or first.kind == .shuffle,
                .others = draws.count - 1,
            } },
        });
    }

    const Gives = enum { returns, writes };
};

/// Whether `function` returns something made from the draws: not nothing,
/// not a yes or no, and not how a program ended.
fn returnsData(tree: *const Ast, function: Node.Index) bool {
    if (std.mem.eql(u8, types.fnName(tree, function), "main")) return false;
    const of = types.returned(tree, function) orelse return false;
    for ([_][]const u8{ "void", "noreturn", "bool" }) |name| if (syntax.isName(tree, of, name)) return false;
    return true;
}

/// Whether `function` checks what it draws: it calls an `expect` or a
/// `check`, or returns an error it names, other than for want of memory. A
/// count of what it checked is no data.
fn isChecker(t: Types, function: Node.Index) bool {
    const tree = t.tree;
    var nodes = t.within(tree.nodeData(function).node_and_node[1], .and_defers);
    while (nodes.next()) |node| {
        if (tree.nodeTag(node) == .@"return") {
            const value = tree.nodeData(node).opt_node.unwrap() orelse continue;
            if (tree.nodeTag(value) == .error_value and !std.mem.eql(u8, tree.tokenSlice(tree.lastToken(value)), "OutOfMemory")) return true;
            continue;
        }
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        const name = syntax.lastName(tree, call.ast.fn_expr) orelse continue;
        for ([_][]const u8{ "expect", "check", "verify" }) |start| if (std.mem.startsWith(u8, name, start)) return true;
    }
    return false;
}

/// A draw whose bytes go by the size of a `usize`.
const Draw = struct {
    call: Node.Index,
    /// What it draws from: `random`, or `prng.random()`.
    from: Node.Index,
    kind: Kind,

    const Kind = enum {
        /// `random.int(usize)`: any there is.
        any,
        /// `random.uintLessThan(usize, n)`, or another within bounds.
        within,
        /// `random.enumValue(E)`
        choice,
        /// `random.shuffle(T, items)`
        shuffle,
    };

    fn by(tree: *const Ast, node: Node.Index) ?Draw {
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse return null;
        if (tree.nodeTag(call.ast.fn_expr) != .field_access or call.ast.params.len == 0) return null;
        const from, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
        const kind = kinds.get(tree.tokenSlice(method)) orelse return null;
        const sized = kind == .choice or kind == .shuffle or
            syntax.isName(tree, call.ast.params[0], "usize") or syntax.isName(tree, call.ast.params[0], "isize");
        return if (sized) .{ .call = node, .from = from, .kind = kind } else null;
    }

    const kinds: std.StaticStringMap(Kind) = .initComptime(.{
        .{ "int", .any },                     .{ "uintLessThan", .within },
        .{ "uintAtMost", .within },           .{ "intRangeLessThan", .within },
        .{ "intRangeAtMost", .within },       .{ "uintLessThanBiased", .within },
        .{ "uintAtMostBiased", .within },     .{ "intRangeLessThanBiased", .within },
        .{ "intRangeAtMostBiased", .within }, .{ "enumValue", .choice },
        .{ "shuffle", .shuffle },
    });

    /// The same draw by a fixed width, as it would be written.
    fn fixed(d: Draw, arena: Allocator, tree: *const Ast) Allocator.Error![]const u8 {
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, d.call).?;
        const from = tree.getNodeSource(d.from);
        const first = call.ast.params[0];
        const last = call.ast.params[call.ast.params.len - 1];
        const given = tree.source[tree.tokenStart(tree.firstToken(first))..endOf(tree, last)];
        switch (d.kind) {
            .choice => return arena.print("`{s}.enumValueWithIndex({s}, u64)`", .{ from, given }),
            .shuffle => return arena.print("`{s}.shuffleWithIndex({s}, u64)`", .{ from, given }),
            .any, .within => {},
        }
        const written = tree.getNodeSource(first);
        const wide = if (written[0] == 'u') "u64" else "i64";
        const rest = tree.source[endOf(tree, first)..endOf(tree, last)];
        const cast = if (d.kind == .any) "@truncate" else "@intCast";
        return arena.print("`@as({s}, {s}({s}({s}{s})))`", .{ written, cast, tree.getNodeSource(call.ast.fn_expr), wide, rest });
    }

    fn endOf(tree: *const Ast, node: Node.Index) usize {
        const last = tree.lastToken(node);
        return tree.tokenStart(last) + tree.tokenSlice(last).len;
    }
};

/// The draws of a `usize` from a generator, in the function that makes it
/// and in those of the file it hands it to.
const Draws = struct {
    arena: Allocator,
    t: Types,
    first: ?Draw = null,
    count: usize = 0,
    /// Whether one is stored through a parameter of the function that
    /// makes the generator.
    stored: bool = false,
    /// Whether one of the functions checks what it draws.
    checks: bool = false,
    left: *usize,
    seen: std.AutoHashMapUnmanaged(Node.Index, void) = .empty,

    /// Reads `function`, handed the generator as its parameter `given`, or
    /// making it.
    fn in(d: *Draws, function: Node.Index, given: ?[]const u8, depth: u8) Allocator.Error!void {
        const tree = d.t.tree;
        if (depth > deepest or (try d.seen.getOrPut(d.arena, function)).found_existing) return;
        if (depth > 0) {
            const size = d.t.size(function);
            if (size > d.left.*) return;
            d.left.* -= size;
        }
        d.checks = d.checks or isChecker(d.t, function);
        var names: Names = .{};
        if (given) |name| names.add(name);
        var nodes = d.t.within(tree.nodeData(function).node_and_node[1], .and_defers);
        while (nodes.next()) |node| {
            if (tree.fullVarDecl(node)) |decl| {
                if (names.reach(d.t, function, decl)) names.add(tree.tokenSlice(decl.ast.mut_token + 1));
            } else if (Draw.by(tree, node)) |draw| {
                if (!names.lead(tree, draw.from)) continue;
                if (d.first == null) d.first = draw;
                d.count += 1;
                if (depth == 0 and !d.stored) d.stored = isStoredOut(d.t, function, draw.call);
            } else try d.handed(node, &names, depth);
        }
    }

    /// Reads what `node` calls, if it is a function of the file that is
    /// handed the generator.
    fn handed(d: *Draws, node: Node.Index, names: *const Names, depth: u8) Allocator.Error!void {
        const tree = d.t.tree;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse return;
        for (call.ast.params, 0..) |param, i| {
            if (!names.lead(tree, param)) continue;
            const function, const receiver = d.t.callee(call.ast.fn_expr) orelse return;
            const token = types.paramName(tree, function, i + receiver) orelse return;
            return d.in(function, tree.tokenSlice(token), depth + 1);
        }
    }
};

/// The names a function has for a generator, or for what holds it.
const Names = struct {
    buffer: [most_names][]const u8 = undefined,
    len: usize = 0,
    /// How many generators were asked about.
    asked: usize = 0,

    fn add(n: *Names, name: []const u8) void {
        if (n.len == most_names) return;
        n.buffer[n.len] = name;
        n.len += 1;
    }

    /// Whether `node` is reached from one of them: `random`, `&prng`,
    /// `prng.random()`, `gen.random`.
    fn lead(n: *const Names, tree: *const Ast, node: Node.Index) bool {
        if (n.len == 0) return false;
        var buffer: [1]Node.Index = undefined;
        var at = node;
        while (true) {
            if (tree.nodeTag(at) == .address_of) {
                at = tree.nodeData(at).node;
            } else if (tree.fullCall(&buffer, at)) |call| {
                if (!syntax.lastNameIs(tree, call.ast.fn_expr, "random") or tree.nodeTag(call.ast.fn_expr) != .field_access) return false;
                at = tree.nodeData(call.ast.fn_expr).node_and_token[0];
            } else break;
        }
        const root = rootOf(tree, at) orelse return false;
        const name = tree.tokenSlice(tree.nodeMainToken(root));
        for (n.buffer[0..n.len]) |known| if (std.mem.eql(u8, known, name)) return true;
        return false;
    }

    /// Whether `decl` makes the generator from a parameter of `function`,
    /// is another name for it, or is a value it is put in
    /// (`Gen{ .random = prng.random() }`).
    fn reach(n: *Names, t: Types, function: Node.Index, decl: Ast.full.VarDecl) bool {
        const tree = t.tree;
        if (seedOf(tree, decl)) |seed| {
            if (n.asked == most_names) return false;
            n.asked += 1;
            var named: Named = .{ .t = t, .function = function };
            return named.by(seed, 0) and !named.outside;
        }
        const init = decl.ast.init_node.unwrap() orelse return false;
        if (n.lead(tree, init)) return true;
        var buffer: [2]Node.Index = undefined;
        const made = tree.fullStructInit(&buffer, init) orelse return false;
        for (made.ast.fields) |field| if (n.lead(tree, field)) return true;
        return false;
    }
};

/// Whether `draw` is part of what is stored to a place that `function` was
/// handed: `out[i] = ...`, or `n.*` in `for (out) |*n|` and, where what it
/// holds are pointers, in `for (out) |n|`.
fn isStoredOut(t: Types, function: Node.Index, draw: Node.Index) bool {
    const tree = t.tree;
    var child = draw;
    while (t.parents[@backingInt(child)].unwrap()) |parent| : (child = parent) switch (tree.nodeTag(parent)) {
        .assign => {
            const target, const value = tree.nodeData(parent).node_and_node;
            return value == child and isHanded(t, function, target);
        },
        .block, .block_semicolon, .block_two, .block_two_semicolon, .fn_decl => return false,
        else => {},
    };
    return false;
}

fn isHanded(t: Types, function: Node.Index, target: Node.Index) bool {
    const tree = t.tree;
    const root = rootOf(tree, target) orelse return false;
    const name = tree.tokenSlice(tree.nodeMainToken(root));
    if (types.parameter(tree, function, name) != null) return root != target;
    var up = target;
    while (t.parents[@backingInt(up)].unwrap()) |around| : (up = around) {
        if (around == function) return false;
        const loop = tree.fullFor(around) orelse continue;
        const at = types.captureAt(tree, loop.payload_token, name) orelse continue;
        if (at.index >= loop.ast.inputs.len) return false;
        const over = rootOf(tree, loop.ast.inputs[at.index]) orelse return false;
        return types.parameter(tree, function, tree.tokenSlice(tree.nodeMainToken(over))) != null;
    }
    return false;
}

/// Runs the rule over `source` and compares one line per finding, `line:col
/// draw (function returns)` or `writes`, with how many more draws there are,
/// in source order.
fn expectSeeded(source: [:0]const u8, expected: []const u8) !void {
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
        const s = finding.detail.seeded;
        try out.writer.print("{d}:{d} {s} ({s} {s}", .{ loc.line + 1, loc.column + 1, s.draw, s.function, if (s.writes) "writes" else "returns" });
        if (s.others > 0) try out.writer.print(", {d} more", .{s.others});
        try out.writer.writeAll(")\n");
    }
    try expect.findings(@src(), expected, out.written());
}

/// The hint of the one report of `return DRAW;`.
fn expectHint(draw: []const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    const source = try gpa.print("fn f(seed: u64, n: u8) T {{ var prng: std.Random.DefaultPrng = .init(seed); const r = prng.random(); return {s}; }}\x00", .{draw});
    defer gpa.free(source);
    var tree = try Ast.parse(gpa, source[0 .. source.len - 1 :0], .{});
    defer tree.deinit(gpa);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    try std.testing.expectEqual(1, findings.items.len);
    const hint = findings.items[0].hint;
    try std.testing.expectEqualStrings(expected, hint[std.mem.findScalar(u8, hint, '`').?..]);
}

test "a function that gives what it draws from its seed (#506)" {
    try expectSeeded(
        \\fn drawn(seed: u64, out: *[10]usize) void {
        \\    var prng: std.Random.DefaultPrng = .init(seed);
        \\    const random = prng.random();
        \\    for (out) |*n| n.* = random.uintLessThan(usize, 1000);
        \\}
        \\fn words(buf: []u8, seed: u64) []u8 {
        \\    var prng = std.Random.DefaultPrng.init(seed);
        \\    for (buf) |*c| c.* = text[prng.random().uintLessThan(usize, text.len)];
        \\    return buf[0..prng.random().uintAtMost(usize, buf.len)];
        \\}
        \\fn at(topic: []const u8, offset: i64) !Record {
        \\    const seed = hash(topic) ^ @as(u64, @bitCast(offset));
        \\    var prng: Xoshiro256 = .init(seed);
        \\    const r = prng.random();
        \\    return .{ .n = r.int(usize), .m = r.intRangeAtMost(isize, -1, 1), .e = r.enumValue(E) };
        \\}
        \\fn first(out: []usize, seed: u64) void { var p: std.Random.Pcg = .init(seed); out[0] = 1 + p.random().int(usize); }
        \\fn each(outs: []const *usize, seed: u64) void { var p: std.Random.Pcg = .init(seed); for (outs) |n| n.* = p.random().int(usize); }
        \\fn full(seed: u64) !usize { var p: std.Random.Pcg = .init(seed); if (p.random().int(usize) == 0) return error.OutOfMemory; return 1; }
        \\fn shuffled(items: []u8, seed: u64) []u8 { var p: std.Random.Sfc64 = .init(seed); p.random().shuffle(u8, items); return items; }
    ,
        \\4:26 random.uintLessThan(usize, 1000) (drawn writes)
        \\8:31 prng.random().uintLessThan(usize, text.len) (words returns, 1 more)
        \\15:20 r.int(usize) (at returns, 2 more)
        \\17:92 p.random().int(usize) (first writes)
        \\18:107 p.random().int(usize) (each writes)
        \\19:70 p.random().int(usize) (full returns)
        \\20:83 p.random().shuffle(u8, items) (shuffled returns)
        \\
    );
}

test "the draws in a function that is handed the generator" {
    try expectSeeded(
        \\const Gen = struct { random: std.Random, n: u8 = 0 };
        \\fn program(gpa: Allocator, seed: u64) ![]u8 {
        \\    var prng = std.Random.DefaultPrng.init(seed);
        \\    var gen: Gen = .{ .random = prng.random() };
        \\    const again = &gen;
        \\    try line(gpa, again);
        \\    return text(gpa, prng.random());
        \\}
        \\fn line(gpa: Allocator, g: *Gen) !void { use(gpa, g.random.uintLessThan(usize, 3)); }
        \\fn text(gpa: Allocator, r: std.Random) ![]u8 { return gpa.alloc(u8, r.uintLessThan(usize, 9)); }
        \\fn other(seed: u64) usize { var prng = std.Random.DefaultPrng.init(seed); return pick(prng.random()); }
        \\fn another(seed: u64) usize { var prng = std.Random.DefaultPrng.init(seed); return pick(prng.random()); }
        \\fn pick(r: std.Random) usize { return if (r.boolean()) r.uintLessThan(usize, 9) else pick(r); }
    ,
        \\9:51 g.random.uintLessThan(usize, 3) (program returns, 1 more)
        \\13:56 r.uintLessThan(usize, 9) (other returns)
        \\
    );
}

test "a draw of a width that is the same everywhere, or not from the seed: not reported" {
    try expectSeeded(
        \\fn fixed(seed: u64) u64 { var p: std.Random.DefaultPrng = .init(seed); return p.random().uintLessThan(u64, 9) + p.random().int(u8); }
        \\fn indexed(seed: u64) E { var p: std.Random.DefaultPrng = .init(seed); return p.random().enumValueWithIndex(E, u64); }
        \\fn literal() usize { var p: std.Random.DefaultPrng = .init(7); return p.random().int(usize); }
        \\fn clock(io: std.Io) usize { var p: std.Random.DefaultPrng = .init(now(io)); return p.random().int(usize); }
        \\fn anyClock(io: anytype) usize { var p: std.Random.DefaultPrng = .init(now(io)); return p.random().int(usize); }
        \\fn mixedIn(io: std.Io, seed: u64) usize { var p: std.Random.DefaultPrng = .init(seed ^ now(io)); return p.random().int(usize); }
        \\fn system(sys: std.Io, seed: u64) usize { const s = seed ^ now(sys); var p: std.Random.DefaultPrng = .init(s); return p.random().int(usize); }
        \\fn from(rand: std.Random) usize { var p: std.Random.DefaultPrng = .init(rand.int(u64)); return p.random().int(usize); }
        \\fn handed(r: std.Random) usize { return r.int(usize); }
        \\fn secret(seed: [32]u8) usize { var p: std.Random.DefaultCsprng = .init(seed); return p.random().int(usize); }
        \\fn elsewhere(seed: u64, r: std.Random) usize { var p: std.Random.DefaultPrng = .init(seed); _ = p.random().int(u8); return r.int(usize); }
        \\fn list(seed: u64, l: *List) usize { var p: std.Random.DefaultPrng = .init(seed); _ = &p; return l.int(usize); }
        \\fn held(seed: u64) usize { var p: std.Random.DefaultPrng = .init(seed); var q: Q = .{ .random = p.random() }; return q.list().int(usize); }
        \\fn made(seed: u64) usize { var p: Mine = .init(seed); return p.random().int(usize); }
        \\fn two(seed: u64) usize { var p: std.Random.DefaultPrng = .init(seed, 2); return p.random().int(usize); }
        \\var top: std.Random.DefaultPrng = .init(seed);
    , "");
}

test "nothing is given, or it is checked where it is drawn: not reported" {
    try expectSeeded(
        \\fn nothing(seed: u64) !void { var p: std.Random.DefaultPrng = .init(seed); use(p.random().int(usize)); }
        \\fn local(seed: u64) void { var p: std.Random.DefaultPrng = .init(seed); var a: [4]usize = undefined; for (&a) |*n| n.* = p.random().int(usize); a[0] = p.random().int(usize); }
        \\fn holds(seed: u64) bool { var p: std.Random.DefaultPrng = .init(seed); return isOdd(p.random().int(usize)); }
        \\pub fn main(init: std.process.Init) !u8 { var p: std.Random.DefaultPrng = .init(parse(init)); use(p.random().int(usize)); return 0; }
        \\fn never(seed: u64) noreturn { var p: std.Random.DefaultPrng = .init(seed); exit(p.random().int(usize)); }
        \\fn index(seed: u64, out: []u8) void { var p: std.Random.DefaultPrng = .init(seed); out[p.random().uintLessThan(usize, 4)] = 1; }
        \\fn copied(seed: u64, in: []const usize) void { var p: std.Random.DefaultPrng = .init(seed); for (in) |x| { var n = x; n = p.random().int(usize); use(n); } }
        \\fn parameter(seed: u64) !Stats { var p: std.Random.DefaultPrng = .init(seed); try expectEqual(p.random().int(usize), 1); return .{}; }
        \\fn method(seed: u64) !Stats { var p: std.Random.DefaultPrng = .init(seed); try testing.expect(p.random().int(usize) > 1); return .{}; }
        \\fn checked(seed: u64) !Stats { var p: std.Random.DefaultPrng = .init(seed); const w = made(p.random().int(usize)); try w.check(); return .{}; }
        \\fn returns(seed: u64) !Stats { var p: std.Random.DefaultPrng = .init(seed); if (p.random().int(usize) > 1) return error.Diverged; return .{}; }
        \\fn fuzz(seed: u64) !Stats { var p: std.Random.DefaultPrng = .init(seed); try once(p.random()); return .{}; }
        \\fn once(r: std.Random) !void { if (r.int(usize) > 1) return error.Diverged; }
    , "");
}

test "the draw as it would be written" {
    try expectHint("r.uintLessThan(usize, words.len)", "`@as(usize, @intCast(r.uintLessThan(u64, words.len)))`");
    try expectHint("r.intRangeAtMost(isize, -5, n)", "`@as(isize, @intCast(r.intRangeAtMost(i64, -5, n)))`");
    // A number above 2^32 is no usize there, and casting it would panic.
    try expectHint("prng.random().int(usize)", "`@as(usize, @truncate(prng.random().int(u64)))`");
    try expectHint("r.enumValue(E)", "`r.enumValueWithIndex(E, u64)`");
    try expectHint("r.shuffle(u8, items[0..n])", "`r.shuffleWithIndex(u8, items[0..n], u64)`");
}

test "a seed made of too much to read, and more generators than are asked about" {
    const gpa = std.testing.allocator;
    var source: std.ArrayList(u8) = .empty;
    defer source.deinit(gpa);
    try source.appendSlice(gpa, "fn f(seed: u64) usize { var p: std.Random.DefaultPrng = .init(seed");
    for (0..most_seed) |_| try source.appendSlice(gpa, " + 1");
    try source.appendSlice(gpa, "); return p.random().int(usize); }\n");
    try source.appendSlice(gpa, "fn g(seed: u64) usize {\n");
    for (0..most_names) |i| try source.print(gpa, "var p{d}: std.Random.DefaultPrng = .init(1);\n", .{i});
    try source.appendSlice(gpa, "var p: std.Random.DefaultPrng = .init(seed); return p.random().int(usize); }\n\x00");
    try expectSeeded(source.items[0 .. source.items.len - 1 :0], "");
}
