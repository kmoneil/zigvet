//! Rule forty-nine, backward: a `for` over a range from a number above 0
//! to a slice's `.len`, where the slice may be shorter than that number.
//!
//!     for (1..s.len) |i| {
//!         if (s[i] != s[i - 1]) n += 1;
//!     }
//!
//! It reads as if an empty `s` were no turns, as with `for (s)`, and a
//! test with one item passes, since `1..1` is empty. With no items it is
//! `1..0`, and Zig takes how many turns a range is from its end less its
//! start: `0 - 1`, a panic in Debug and ReleaseSafe, and about 2^64 turns
//! in ReleaseFast and ReleaseSmall, which read and often write past the
//! slice until something faults (#537).
//!
//! What is reported is `k..s.len` among a `for`'s inputs, with `k` a
//! number above 0, and `s` a slice that comes from outside the function: a
//! parameter, a field of one, or a `const` or a capture that is one of
//! these or as long as one. `k..n` with `const n = s.len;` is the same. Not
//! an item of a list, of which more is said where the list is made. A
//! function the file calls is judged by those calls (`Calls`): one of them
//! has to give it a slice that short. One it does not call has to be one
//! that other files can.
//!
//! The question is whether `s.len` may be 0, or `k - 1`, once the loop is
//! reached, and what the function says before is read with the length
//! taken to be that (`Supposed`). Not reported: a test of the length that
//! then leaves or an assert that fails (`if (s.len < 2) return;`), of the
//! length itself, a `const` set to it, or that of a slice a test holds to
//! the same; the loop in an `if`, a `while` or a `for` that such a length
//! does not get into; an index, a slice, `s.len - 1` or a range before the
//! loop that would have stopped the program first; and whatever may be a
//! test of the length and cannot be read as one: a call given the slice
//! whose result or error decides whether the function goes on, a `switch`
//! on the length, a number the function counted from the slice. Nor a
//! slice whose length is known, a `comptime` one, a command's arguments
//! from the second on, a loop in a test, or one run at comptime.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const calls = @import("calls.zig");
const Calls = calls.Calls;
const atComptime = @import("capped.zig").atComptime;
const parameterOf = @import("digits.zig").parameterOf;
const expect = @import("expect.zig");
const jumpTarget = @import("grow.zig").jumpTarget;
const ints = @import("ints.zig");
const paths = @import("paths.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;
const wrap = @import("wrap.zig");

/// How many names, fields and calls are followed to where a slice comes
/// from.
const deepest = 8;

/// How many nodes are read for what is before one loop. With more to
/// read, something there is taken to say that the slice is long enough.
const most_read = 4096;

/// How many names are looked for: the slice's, and those of what is made
/// from it. The same goes for more.
const most_names = 32;

/// How many calls of one function are looked at.
const most_calls = 64;

/// How many loops and calls of one function are asked about. Each reads
/// what is before it.
const most_asked = 64;

/// Appends a finding for every loop whose range may run backward.
/// Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    var file: File = .{ .arena = arena, .t = t, .calls = .{ .arena = arena, .t = t } };
    var reported: Node.OptionalIndex = .none;
    for (tree.nodes.items(.tag), 0..) |tag, i| {
        if (tag != .for_range) continue;
        const range = Range.of(t, @fromBackingInt(@intCast(i))) orelse continue;
        // One of a loop's ranges is enough to say.
        if (range.loop.toOptional() == reported) continue;
        const short = try file.shortest(range) orelse continue;
        reported = range.loop.toOptional();
        const end = tree.getNodeSource(range.end);
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.firstToken(range.node)),
            .hint = try arena.print("leave before the loop when `{s} {s} {d}`, end the range at `@max({d}, {s})`, or, where it is never that short, say so: `std.debug.assert({s} > {d})`", .{
                end,             if (range.start == 1) "==" else "<", if (range.start == 1) 0 else range.start,
                range.start,     end,                                 end,
                range.start - 1,
            }),
            .detail = .{ .backward = .{
                .range = tree.getNodeSource(range.node),
                .end = end,
                .slice = tree.getNodeSource(range.slice),
                .start = range.start,
                .len = short.len,
                .line = if (short.call.unwrap()) |call| try t.line(call) else null,
            } },
        });
    }
}

/// `k..s.len`, among the inputs of a `for`.
const Range = struct {
    node: Node.Index,
    loop: Node.Index,
    /// `k`, above 0.
    start: u64,
    /// `s.len`, or the `const` that is it.
    end: Node.Index,
    /// `s`.
    slice: Node.Index,

    fn of(t: Types, node: Node.Index) ?Range {
        const tree = t.tree;
        const first, const last = tree.nodeData(node).node_and_opt_node;
        const end = last.unwrap() orelse return null;
        const start = ints.constant(t, first, 0) orelse return null;
        if (start == 0) return null;
        const slice = measured(t, end, 0) orelse return null;
        const loop = t.parents[@backingInt(node)].unwrap() orelse return null;
        const full = tree.fullFor(loop) orelse return null;
        if (full.inline_token != null or atComptime(t, node)) return null;
        return .{ .node = node, .loop = loop, .start = start, .end = end, .slice = slice };
    }
};

/// How long a slice may be, and the call of the loop's function that gives
/// it, where the file has one.
const Short = struct { len: u64, call: Node.OptionalIndex };

/// What the calls a file has of a function say of a slice they give it.
const Given = union(enum) {
    /// Nothing: there are none.
    uncalled,
    /// Each keeps it from being that short, or may.
    long,
    /// This one does not.
    short: Node.Index,
};

/// What is gathered of a file, and what is known of its functions by now.
const File = struct {
    arena: Allocator,
    t: Types,
    calls: Calls,
    /// By token, the node that is that name and nothing more.
    names: ?[]const Node.OptionalIndex = null,
    /// How many times each function was asked about.
    asked: std.AutoHashMapUnmanaged(Node.Index, u8) = .empty,
    /// What the calls of a function give a parameter of it.
    handed: std.AutoHashMapUnmanaged(Handed, Given) = .empty,

    const Handed = struct { function: Node.Index, parameter: usize, len: u64 };

    /// How long the slice of `range` may be where that is less than where
    /// the range starts: nothing at all, or one less.
    fn shortest(f: *File, range: Range) Allocator.Error!?Short {
        const tree = f.t.tree;
        // The first of a command's arguments is its own name.
        const is_command = syntax.lastNameIs(tree, range.slice, "args") or syntax.lastNameIs(tree, range.slice, "argv");
        if (!is_command) if (try f.reaches(range.loop, range.slice, 0, 0)) |short| return short;
        return if (range.start > 1) f.reaches(range.loop, range.slice, range.start - 1, 0) else null;
    }

    /// Whether `at`, a loop or a call, may be reached with `slice` `len`
    /// long, as far as the file says.
    fn reaches(f: *File, at: Node.Index, slice: Node.Index, len: u64, depth: u8) Allocator.Error!?Short {
        const tree = f.t.tree;
        const function = f.t.enclosingFn(at) orelse return null;
        // One that makes a type runs at comptime.
        if (types.returned(tree, function)) |of| if (syntax.isName(tree, of, "type")) return null;
        const asked = try f.asked.getOrPutValue(f.arena, function, 0);
        if (depth > deepest or asked.value_ptr.* == most_asked) return null;
        asked.value_ptr.* += 1;
        if (f.names == null) f.names = try f.gatherNames();
        var supposed: Supposed = .{ .f = f, .t = f.t, .function = function, .at = at, .len = len };
        const origin = try supposed.trace(slice) orelse return null;
        if (!try supposed.isPossible()) return null;
        // How a file calls its own function says what that is meant for. Of
        // a field, or what is in a list, a call says nothing.
        const given: Given = if (origin == .parameter) try f.givenBy(.{ .function = function, .parameter = origin.parameter, .len = len }, depth) else .uncalled;
        return switch (given) {
            .uncalled => if (calls.isPublic(f.t, function)) .{ .len = len, .call = .none } else null,
            .long => null,
            .short => |call| .{ .len = len, .call = call.toOptional() },
        };
    }

    /// What the calls the file has give a parameter: one that may be that
    /// short is enough.
    fn givenBy(f: *File, handed: Handed, depth: u8) Allocator.Error!Given {
        if (f.handed.get(handed)) |known| return known;
        // Asked again by a function that calls this one in a circle, it
        // says nothing more.
        try f.handed.put(f.arena, handed, .long);
        const made = try f.calls.of(handed.function);
        if (made.len > most_calls) return .long;
        var given: Given = .uncalled;
        for (made) |call| {
            const slice = call.argument(f.t.tree, handed.parameter) orelse continue;
            // Nor does the function itself.
            if (f.t.isIn(call.node, handed.function)) continue;
            given = if (try f.reaches(call.node, slice, handed.len, depth + 1) == null) .long else .{ .short = call.node };
            if (given == .short) break;
        }
        try f.handed.put(f.arena, handed, given);
        return given;
    }

    fn gatherNames(f: *const File) Allocator.Error![]const Node.OptionalIndex {
        const tree = f.t.tree;
        const names = try f.arena.alloc(Node.OptionalIndex, tree.tokens.len);
        @memset(names, .none);
        for (tree.nodes.items(.tag), tree.nodes.items(.main_token), 0..) |tag, token, i| {
            if (tag != .identifier) continue;
            const node: Node.Index = @fromBackingInt(@intCast(i));
            names[token] = node.toOptional();
        }
        return names;
    }
};

/// Where a slice comes from, outside the function it is in.
const Origin = union(enum) {
    /// The parameter at this index is the slice.
    parameter: usize,
    /// It is in what a parameter holds.
    part,
};

/// What a condition comes to with the slice as long as it is taken to be.
const Answer = enum {
    yes,
    no,
    /// It asks of other things: either way.
    either,
    /// It may ask how long the slice is, and how is not shown.
    unclear,

    fn of(holds: bool) Answer {
        return if (holds) .yes else .no;
    }

    fn not(a: Answer) Answer {
        return switch (a) {
            .yes => .no,
            .no => .yes,
            .either, .unclear => a,
        };
    }

    fn both(a: Answer, b: Answer) Answer {
        if (a == .no or b == .no) return .no;
        if (a == .unclear or b == .unclear) return .unclear;
        return if (a == .yes) b else a;
    }
};

/// A slice taken to be `len` long, and whether what the function does
/// before `at`, a loop or a call, leaves room for that. Every mention of
/// the slice before `at` is looked at, then every one of what those make
/// from it: `n` of `const n = s.len;`, or of `for (s) |c| n += c;`.
const Supposed = struct {
    f: *File,
    t: Types,
    function: Node.Index,
    at: Node.Index,
    len: u64,
    /// The slice, as its parameter or field: what it is before any name
    /// the function gives it.
    slice: Node.Index = undefined,
    /// What is that long: the slice, each name of it, and what a test
    /// holds to its length.
    same: std.ArrayList(Text) = .empty,
    names: std.ArrayList(Name) = .empty,
    /// How many more nodes are read.
    left: usize = most_read,

    /// What the tokens from `first` to `last` write.
    const Text = struct { first: Ast.TokenIndex, last: Ast.TokenIndex };

    /// A name that is looked for from the token `from` on.
    const Name = struct {
        text: []const u8,
        from: Ast.TokenIndex,
        is: enum {
            /// The slice, or what it is reached from: `self` of
            /// `self.items`.
            slice,
            /// A local set to something made from it.
            made,
            /// Stored to where something of the slice decides whether.
            told,
        },
    };

    /// What a mention says once what it is in is read as far as a node.
    const Said = enum {
        /// Nothing yet.
        so_far,
        /// Nothing, whatever that is in.
        nothing,
        /// That the slice is not that long, or it may.
        otherwise,
    };

    /// Follows `slice` through the names the function gives it to where it
    /// comes from, and starts looking for each. Null for one that does not
    /// come from outside, or is not shown to be a slice.
    fn trace(s: *Supposed, slice: Node.Index) Allocator.Error!?Origin {
        const t = s.t;
        const body = t.tree.nodeData(s.function).node_and_node[1];
        const from = t.tree.firstToken(body);
        var place = slice;
        for (0..deepest) |_| {
            s.slice = sourceOf(t, place) orelse return null;
            try s.same.append(s.f.arena, textOf(t.tree, s.slice));
            const root = wrap.rootName(t.tree, s.slice) orelse return null;
            try s.look(root, if (captureOf(t, s.slice)) |capture| capture.token else from, .slice);
            place = standsFor(t, s.slice) orelse break;
        } else return null;
        if (!isSlice(t, s.slice) or !isOutside(t, s.slice, 0)) return null;
        if (t.tree.nodeTag(s.slice) != .identifier) return .part;
        return if (parameterOf(t, s.slice)) |parameter| .{ .parameter = parameter[1] } else .part;
    }

    /// Whether nothing before `at` says that the slice is not that long.
    fn isPossible(s: *Supposed) Allocator.Error!bool {
        const last = s.t.tree.firstToken(s.at) - 1;
        var i: usize = 0;
        while (i < s.names.items.len) : (i += 1) {
            if (i == most_names) return false;
            const name = s.names.items[i];
            for (s.t.mentionsBetween(name.from, last, name.text)) |word| {
                const use = s.f.names.?[word.token].unwrap() orelse continue;
                if (try s.isRuledOutBy(use, name)) return false;
            }
        }
        return true;
    }

    /// Whether `n` more nodes may be read. Once they may not, whatever is
    /// asked is answered as if the slice were ruled out.
    fn mayRead(s: *Supposed, n: usize) bool {
        s.left -|= n;
        return s.left > 0;
    }

    /// Looks for `text` from the token `from` on, unless it is already, or
    /// so many are that `isPossible` stops there.
    fn look(s: *Supposed, text: []const u8, from: Ast.TokenIndex, is: @FieldType(Name, "is")) Allocator.Error!void {
        if (s.names.items.len > most_names) return;
        for (s.names.items) |name| if (std.mem.eql(u8, name.text, text)) return;
        try s.names.append(s.f.arena, .{ .text = text, .from = from, .is = is });
    }

    /// Whether what is done with `use`, a mention of `name`, says that the
    /// slice is not that long, or may.
    fn isRuledOutBy(s: *Supposed, use: Node.Index, name: Name) Allocator.Error!bool {
        const place = s.placeOf(use);
        switch (name.is) {
            .slice => if (s.isSame(place)) {
                if (try s.isCutShort(place, false)) return true;
            } else if (s.isHolder(place)) return true,
            .made => if (try s.isCutShort(place, true)) return true,
            .told => {},
        }
        var child = place;
        var asking = name.is == .made;
        while (s.t.parents[@backingInt(child)].unwrap()) |parent| : (child = parent) {
            if (!s.mayRead(1)) return true;
            if (s.t.isIn(s.at, parent)) return s.isRuledOutAround(parent, child, asking);
            switch (try s.said(parent, child, &asking)) {
                .so_far => {},
                .nothing => return false,
                .otherwise => return true,
            }
        }
        return false;
    }

    /// The slice where `use` is what it is reached from, or the longest
    /// place that `use` starts: `self.count`.
    fn placeOf(s: *const Supposed, use: Node.Index) Node.Index {
        var place = use;
        while (!s.isSame(place)) {
            const parent = s.t.parents[@backingInt(place)].unwrap() orelse return place;
            switch (s.t.tree.nodeTag(parent)) {
                .field_access, .unwrap_optional, .deref, .grouped_expression => place = parent,
                else => return place,
            }
        }
        return place;
    }

    /// Whether `place` is one that holds the slice, or a method of one,
    /// either of which can change it: `self` or `self.refill` for
    /// `self.items`.
    fn isHolder(s: *const Supposed, place: Node.Index) bool {
        const tree = s.t.tree;
        if (syntax.covers(tree, place, s.slice)) return true;
        const parent = s.t.parents[@backingInt(place)].unwrap() orelse return false;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, parent) orelse return false;
        if (call.ast.fn_expr != place or tree.nodeTag(place) != .field_access) return false;
        return syntax.covers(tree, tree.nodeData(place).node_and_token[0], s.slice);
    }

    /// Whether `place`, as long as the slice, is indexed or sliced past
    /// that length before `at`, or may be; or indexed or sliced at all,
    /// for a local made from it, whose length is not shown.
    fn isCutShort(s: *Supposed, place: Node.Index, made: bool) Allocator.Error!bool {
        const tree = s.t.tree;
        const parent = s.t.parents[@backingInt(place)].unwrap() orelse return false;
        const needed = switch (tree.nodeTag(parent)) {
            .array_access => needed: {
                const sliced, const index = tree.nodeData(parent).node_and_node;
                if (sliced != place) return false;
                break :needed (s.value(index, 0) orelse std.math.maxInt(u64)) +| 1;
            },
            .slice_open, .slice, .slice_sentinel => needed: {
                const full = tree.fullSlice(parent).?;
                if (full.ast.sliced != place) return false;
                break :needed s.value(full.ast.end.unwrap() orelse full.ast.start, 0) orelse std.math.maxInt(u64);
            },
            else => return false,
        };
        return (made or needed > s.len) and try s.isRun(parent);
    }

    /// What `parent` says of the slice, with a mention of it in `child`.
    fn said(s: *Supposed, parent: Node.Index, child: Node.Index, asking: *bool) Allocator.Error!Said {
        const tree = s.t.tree;
        switch (tree.nodeTag(parent)) {
            .sub, .div, .mod, .for_range => return if (s.isStopped(parent) and try s.isRun(parent)) .otherwise else .so_far,
            // What is given `&s.items` may set it.
            .address_of => return if (s.isSame(child)) .otherwise else .so_far,
            .@"try", .@"catch", .@"orelse" => return if (asking.* and s.isLeftBy(parent, child)) .otherwise else .so_far,
            .call_one, .call_one_comma, .call, .call_comma => return s.given(parent, child, asking),
            .if_simple, .@"if", .while_simple, .while_cont, .@"while", .for_simple, .@"for", .@"switch", .switch_comma => return s.decided(parent, child),
            .global_var_decl, .local_var_decl, .simple_var_decl, .aligned_var_decl => {
                try s.declared(parent);
                return .nothing;
            },
            else => |tag| return if (std.mem.startsWith(u8, @tagName(tag), "assign")) s.stored(parent, child) else .so_far,
        }
    }

    /// Whether `node`, a `try`, a `catch` or an `orelse`, leaves for what
    /// `child` comes to.
    fn isLeftBy(s: *Supposed, node: Node.Index, child: Node.Index) bool {
        if (s.t.tree.nodeTag(node) == .@"try") return true;
        const lhs, const rhs = s.t.tree.nodeData(node).node_and_node;
        return child == lhs and s.leaves(rhs);
    }

    /// What `node`, an `if`, a loop or a `switch`, says with a mention of
    /// the slice in `child`: where it goes by that, whether it leaves for
    /// it, and what it stores to, which then says something of the slice.
    fn decided(s: *Supposed, node: Node.Index, child: Node.Index) Allocator.Error!Said {
        const tree = s.t.tree;
        if (!goesBy(tree, node, child)) return .so_far;
        if (try s.isLeftFor(node, child)) return .otherwise;
        const changes = s.t.changes(tree.firstToken(node), tree.lastToken(node));
        if (changes.len > most_names) return .otherwise;
        for (changes) |change| try s.lookForStored(change, .told);
        return .so_far;
    }

    /// Whether `node`, which goes by `condition`, leaves where the slice
    /// is that long, or may: going on past it says that it is not.
    fn isLeftFor(s: *Supposed, node: Node.Index, condition: Node.Index) Allocator.Error!bool {
        const tree = s.t.tree;
        switch (tree.nodeTag(node)) {
            .if_simple, .@"if" => {
                const full = tree.fullIf(node).?;
                if (s.leaves(full.ast.then_expr) and !try s.isAllowed(condition, false)) return true;
                return s.leaves(full.ast.else_expr.unwrap() orelse return false) and !try s.isAllowed(condition, true);
            },
            .while_simple, .while_cont, .@"while" => return s.leaves(tree.fullWhile(node).?.ast.then_expr) and !try s.isAllowed(condition, false),
            .@"switch", .switch_comma => {
                for (tree.fullSwitch(node).?.ast.cases) |case| if (s.leaves(tree.fullSwitchCase(case).?.ast.target_expr)) return true;
                return false;
            },
            else => return false,
        }
    }

    /// What a call says with a mention of the slice in `child`: an assert,
    /// what it asserts. Of another's result, that depends on what is then
    /// asked of it.
    fn given(s: *Supposed, node: Node.Index, child: Node.Index, asking: *bool) Allocator.Error!Said {
        const tree = s.t.tree;
        var buffer: [1]Node.Index = undefined;
        const name = syntax.lastName(tree, tree.fullCall(&buffer, node).?.ast.fn_expr) orelse "";
        if (std.mem.eql(u8, name, "assert") or std.mem.eql(u8, name, "expect")) {
            return if (try s.isAllowed(child, true)) .nothing else .otherwise;
        }
        if (s.len == 0 and stopsOnNone(name)) return if (try s.isRun(node)) .otherwise else .nothing;
        asking.* = !takesAnyLength(name);
        return .so_far;
    }

    /// Notes the local that `node` declares with something of the slice:
    /// as long as it is, or made from it.
    fn declared(s: *Supposed, node: Node.Index) Allocator.Error!void {
        const tree = s.t.tree;
        const decl = tree.fullVarDecl(node).?;
        const init = decl.ast.init_node.unwrap() orelse return;
        const token = decl.ast.mut_token + 1;
        const is_same = tree.tokenTag(decl.ast.mut_token) == .keyword_const and s.isAsLong(init);
        if (is_same) try s.same.append(s.f.arena, .{ .first = token, .last = token });
        try s.look(tree.tokenSlice(token), token + 1, if (is_same) .slice else .made);
    }

    /// What an assignment says with a mention of the slice in `child`:
    /// that it is another now, where the slice is what is stored to.
    fn stored(s: *Supposed, node: Node.Index, child: Node.Index) Allocator.Error!Said {
        const tree = s.t.tree;
        if (tree.nodeTag(node) != .assign_destructure) {
            const target = tree.nodeData(node).node_and_node[0];
            if (child == target) return if (syntax.covers(tree, target, s.slice)) .otherwise else .nothing;
        }
        try s.lookForStored(node, .made);
        return .nothing;
    }

    /// Looks for the names that `node` stores to or takes the address of.
    fn lookForStored(s: *Supposed, node: Node.Index, is: @FieldType(Name, "is")) Allocator.Error!void {
        const tree = s.t.tree;
        const from = tree.firstToken(node);
        if (tree.nodeTag(node) == .assign_destructure) {
            for (tree.assignDestructure(node).ast.variables) |variable| {
                if (tree.fullVarDecl(variable)) |decl| {
                    try s.look(tree.tokenSlice(decl.ast.mut_token + 1), from, is);
                } else if (wrap.rootName(tree, variable)) |root| try s.look(root, from, is);
            }
            return;
        }
        const target = if (tree.nodeTag(node) == .address_of) tree.nodeData(node).node else tree.nodeData(node).node_and_node[0];
        if (wrap.rootName(tree, target)) |root| try s.look(root, from, is);
    }

    /// Whether `parent`, which `at` is in, is not got to with the slice
    /// that long, or may not, for what `child`, before `at`, says of it.
    fn isRuledOutAround(s: *Supposed, parent: Node.Index, child: Node.Index, asking: bool) Allocator.Error!bool {
        const tree = s.t.tree;
        switch (tree.nodeTag(parent)) {
            .bool_and => return !try s.isAllowed(child, true),
            .bool_or => return !try s.isAllowed(child, false),
            .if_simple, .@"if" => return goesBy(tree, parent, child) and !try s.isAllowed(child, s.t.isIn(s.at, tree.fullIf(parent).?.ast.then_expr)),
            .while_simple, .while_cont, .@"while" => {
                const is_after = if (tree.fullWhile(parent).?.ast.else_expr.unwrap()) |other| s.t.isIn(s.at, other) else false;
                return goesBy(tree, parent, child) and !try s.isAllowed(child, !is_after);
            },
            .for_simple, .@"for" => return (s.turns(child) orelse 0) == 0,
            .@"switch", .switch_comma => return goesBy(tree, parent, child),
            .@"catch", .@"orelse" => return asking,
            else => return false,
        }
    }

    /// Whether `node`, before `at`, may run with the slice that long: no
    /// condition around it says otherwise.
    fn isRun(s: *Supposed, node: Node.Index) Allocator.Error!bool {
        var child = node;
        while (s.t.parents[@backingInt(child)].unwrap()) |parent| : (child = parent) {
            if (!s.mayRead(1) or s.t.isIn(s.at, parent)) return true;
            if (try s.isPassedOver(parent, child)) return false;
        }
        return true;
    }

    /// Whether `parent` does not run `child`, a part of it, with the slice
    /// that long.
    fn isPassedOver(s: *Supposed, parent: Node.Index, child: Node.Index) Allocator.Error!bool {
        const tree = s.t.tree;
        switch (tree.nodeTag(parent)) {
            // It runs once `at` has.
            .@"defer", .@"errdefer" => return true,
            .bool_and, .bool_or => |tag| {
                const lhs, const rhs = tree.nodeData(parent).node_and_node;
                return child == rhs and try s.answer(lhs, 0) == Answer.of(tag == .bool_or);
            },
            .if_simple, .@"if" => {
                const full = tree.fullIf(parent).?;
                return child != full.ast.cond_expr and try s.answer(full.ast.cond_expr, 0) == Answer.of(child != full.ast.then_expr);
            },
            .while_simple, .while_cont, .@"while" => {
                const full = tree.fullWhile(parent).?;
                return child != full.ast.cond_expr and full.ast.else_expr != child.toOptional() and try s.answer(full.ast.cond_expr, 0) == .no;
            },
            .for_simple, .@"for" => {
                const full = tree.fullFor(parent).?;
                if (child != full.ast.then_expr or !s.mayRead(full.ast.inputs.len)) return false;
                for (full.ast.inputs) |input| if (s.turns(input) == 0) return true;
                return false;
            },
            else => return false,
        }
    }

    /// Whether nothing after `branch` that leads to `at` runs once it has:
    /// it returns, or goes on with a loop or a block that `at` is in.
    fn leaves(s: *Supposed, branch: Node.Index) bool {
        const tree = s.t.tree;
        if (!s.mayRead(1)) return true;
        var buffer: [2]Node.Index = undefined;
        const statements = tree.blockStatements(&buffer, branch) orelse &.{branch};
        if (statements.len == 0) return false;
        const last = statements[statements.len - 1];
        switch (tree.nodeTag(last)) {
            .@"break", .@"continue" => return s.t.isIn(s.at, jumpTarget(tree, s.t.parents, last) orelse return true),
            .@"if" => {
                const full = tree.fullIf(last).?;
                return s.leaves(full.ast.then_expr) and s.leaves(full.ast.else_expr.unwrap() orelse return false);
            },
            .@"switch", .switch_comma => {
                const cases = tree.fullSwitch(last).?.ast.cases;
                if (!s.mayRead(cases.len)) return true;
                for (cases) |case| if (!s.leaves(tree.fullSwitchCase(case).?.ast.target_expr)) return false;
                return cases.len > 0;
            },
            else => return paths.ends(s.t, last),
        }
    }

    /// Whether `condition` may be `when` with the slice that long, and
    /// what it asks is shown.
    fn isAllowed(s: *Supposed, condition: Node.Index, when: bool) Allocator.Error!bool {
        return switch (try s.answer(condition, 0)) {
            .yes => when,
            .no => !when,
            .either => true,
            .unclear => false,
        };
    }

    /// What `condition` comes to with the slice that long.
    fn answer(s: *Supposed, condition: Node.Index, depth: u8) Allocator.Error!Answer {
        const tree = s.t.tree;
        if (depth > deepest or !s.mayRead(1)) return .unclear;
        const n = ints.unparen(tree, condition);
        switch (tree.nodeTag(n)) {
            .bool_not => return (try s.answer(tree.nodeData(n).node, depth)).not(),
            .bool_and, .bool_or => |tag| {
                const lhs, const rhs = tree.nodeData(n).node_and_node;
                const a = try s.answer(lhs, depth);
                const b = try s.answer(rhs, depth);
                return if (tag == .bool_and) a.both(b) else a.not().both(b.not()).not();
            },
            .identifier => {
                if (syntax.isName(tree, n, "true") or syntax.isName(tree, n, "false")) return .of(syntax.isName(tree, n, "true"));
                // `if (rows) |r|`: whether an optional is null is not how
                // long it is.
                if (s.isSame(n)) return .either;
                if (s.t.localConst(n)) |init| return s.answer(init, depth + 1);
            },
            else => |tag| if (syntax.Rel.of(tag)) |rel| {
                const lhs, const rhs = tree.nodeData(n).node_and_node;
                return s.compared(rel, lhs, rhs);
            },
        }
        return if (s.isTold(n)) .unclear else .either;
    }

    /// What `lhs` `rel` `rhs` comes to.
    fn compared(s: *Supposed, rel: syntax.Rel, lhs: Node.Index, rhs: Node.Index) Allocator.Error!Answer {
        const tree = s.t.tree;
        if (syntax.isNull(tree, lhs) or syntax.isNull(tree, rhs)) return .either;
        if (settled(rel, s.value(lhs, 0), s.value(rhs, 0))) |holds| return .of(holds);
        if ((rel == .eq or rel == .ne) and (try s.isHeldToSame(lhs, rhs) or try s.isHeldToSame(rhs, lhs))) return .of(rel == .eq);
        return if (s.isTold(lhs) or s.isTold(rhs)) .unclear else .either;
    }

    /// Whether `len` is the slice's length and `other` that of another
    /// from outside (`std.debug.assert(info.len == glyphs.len)`), which
    /// may be as short for all that says: it is taken to be from here on.
    fn isHeldToSame(s: *Supposed, len: Node.Index, other: Node.Index) Allocator.Error!bool {
        const t = s.t;
        if (!s.isSame(measured(t, len, 0) orelse return false)) return false;
        const slice = sourceOf(t, measured(t, other, 0) orelse return false) orelse return false;
        // How long a field is may be known to its type.
        const source = standsFor(t, slice) orelse slice;
        if (t.tree.nodeTag(slice) != .identifier or t.tree.nodeTag(source) == .field_access or !isOutside(t, slice, 0)) return false;
        try s.same.append(s.f.arena, textOf(t.tree, slice));
        try s.look(t.tree.getNodeSource(slice), t.tree.firstToken(t.tree.nodeData(s.function).node_and_node[1]), .slice);
        return true;
    }

    /// The number `node` is with the slice that long, where that shows.
    fn value(s: *Supposed, node: Node.Index, depth: u8) ?u64 {
        const t = s.t;
        const tree = t.tree;
        if (depth > deepest or !s.mayRead(1)) return null;
        const n = uncast(tree, node);
        if (measured(t, n, 0)) |slice| if (s.isAsLong(slice)) return s.len;
        if (ints.constant(t, n, 0)) |number| return number;
        switch (tree.nodeTag(n)) {
            .identifier => return s.value(t.localConst(n) orelse return null, depth + 1),
            .add, .sub, .mul, .div, .mod, .shl, .shr => |tag| {
                const lhs, const rhs = tree.nodeData(n).node_and_node;
                return ints.operate(tag, s.value(lhs, depth + 1) orelse return null, s.value(rhs, depth + 1) orelse return null);
            },
            .builtin_call_two, .builtin_call_two_comma => return s.extreme(n, depth),
            else => return null,
        }
    }

    /// The number `node`, `@min` or `@max` of two, is with the slice that
    /// long.
    fn extreme(s: *Supposed, node: Node.Index, depth: u8) ?u64 {
        const tree = s.t.tree;
        const name = tree.tokenSlice(tree.nodeMainToken(node));
        const is_least = std.mem.eql(u8, name, "@min");
        if (!is_least and !std.mem.eql(u8, name, "@max")) return null;
        const first, const second = tree.nodeData(node).opt_node_and_opt_node;
        const a = s.value(first.unwrap() orelse return null, depth + 1);
        const b = s.value(second.unwrap() orelse return null, depth + 1);
        // The least of 0 and anything is 0.
        if (is_least and (a == 0 or b == 0)) return 0;
        const x = a orelse return null;
        const y = b orelse return null;
        return if (is_least) @min(x, y) else @max(x, y);
    }

    /// How many turns `input`, a `for`'s, gives it with the slice that
    /// long, where that shows.
    fn turns(s: *Supposed, input: Node.Index) ?u64 {
        const tree = s.t.tree;
        if (tree.nodeTag(input) != .for_range) return if (s.isAsLong(input)) s.len else null;
        const start, const end = tree.nodeData(input).node_and_opt_node;
        const last = s.value(end.unwrap() orelse return null, 0) orelse return null;
        return last -| (s.value(start, 0) orelse return if (last == 0) 0 else null);
    }

    /// Whether `node`, arithmetic or a range, stops the program with the
    /// slice that long, or may: `s.len - 1`, `n / s.len`, `1..s.len`.
    fn isStopped(s: *Supposed, node: Node.Index) bool {
        const tree = s.t.tree;
        if (tree.nodeTag(node) == .for_range) {
            const start, const end = tree.nodeData(node).node_and_opt_node;
            const last = s.value(end.unwrap() orelse return false, 0) orelse return false;
            return (s.value(start, 0) orelse 0) > last;
        }
        const lhs, const rhs = tree.nodeData(node).node_and_node;
        const b = s.value(rhs, 0);
        if (tree.nodeTag(node) != .sub) return b == 0;
        return (b orelse std.math.maxInt(u64)) > s.value(lhs, 0) orelse return false;
    }

    /// Whether `value_node` is as long as the slice: it, a name of it, or
    /// what is allocated as long.
    fn isAsLong(s: *const Supposed, value_node: Node.Index) bool {
        return s.isSame(sourceOf(s.t, value_node) orelse return false);
    }

    fn isSame(s: *const Supposed, place: Node.Index) bool {
        const tree = s.t.tree;
        const text = textOf(tree, place);
        for (s.same.items) |same| {
            if (same.last - same.first != text.last - text.first) continue;
            for (0..text.last - text.first + 1) |k| {
                const offset: Ast.TokenIndex = @intCast(k);
                if (!std.mem.eql(u8, tree.tokenSlice(same.first + offset), tree.tokenSlice(text.first + offset))) break;
            } else return true;
        }
        return false;
    }

    /// Whether `node` mentions a name that is looked for.
    fn isTold(s: *Supposed, node: Node.Index) bool {
        const tree = s.t.tree;
        if (!s.mayRead(s.t.size(node))) return true;
        var nodes = s.t.within(node, .everything);
        while (nodes.next()) |use| {
            if (tree.nodeTag(use) != .identifier) continue;
            for (s.names.items) |name| if (syntax.isName(tree, use, name.text)) return true;
        }
        return false;
    }

    fn textOf(tree: *const Ast, node: Node.Index) Text {
        return .{ .first = tree.firstToken(node), .last = tree.lastToken(node) };
    }
};

/// What `a` `rel` `b` comes to, null for a number that is not known. One
/// is enough where it is 0, as nothing is below that.
fn settled(rel: syntax.Rel, a: ?u64, b: ?u64) ?bool {
    const x = a orelse return if (b == 0) settled(rel.flip(), b, null) else null;
    const y = b orelse return if (x > 0) null else switch (rel) {
        .gt => false,
        .le => true,
        else => null,
    };
    return switch (rel) {
        .eq => x == y,
        .ne => x != y,
        .lt => x < y,
        .le => x <= y,
        .gt => x > y,
        .ge => x >= y,
    };
}

/// Whether `node`, an `if`, a loop or a `switch`, goes by `child`: it is
/// its condition, or one of a `for`'s inputs.
fn goesBy(tree: *const Ast, node: Node.Index, child: Node.Index) bool {
    return switch (tree.nodeTag(node)) {
        .if_simple, .@"if" => child == tree.fullIf(node).?.ast.cond_expr,
        .while_simple, .while_cont, .@"while" => child == tree.fullWhile(node).?.ast.cond_expr,
        .for_simple, .@"for" => child != tree.fullFor(node).?.ast.then_expr and child.toOptional() != tree.fullFor(node).?.ast.else_expr,
        else => child == tree.fullSwitch(node).?.ast.condition,
    };
}

/// Whether a call of `name` can fail whatever the length of a slice it is
/// given: it allocates, or it writes.
fn takesAnyLength(name: []const u8) bool {
    const names = [_][]const u8{
        "alloc",                "allocPrint",                 "allocSentinel",       "append",       "appendNTimes",
        "appendSlice",          "clone",                      "concat",              "create",       "dupe",
        "dupeSentinel",         "dupeZ",                      "ensureTotalCapacity", "initCapacity", "insertSlice",
        "join",                 "ensureTotalCapacityPrecise", "print",               "realloc",      "resize",
        "ensureUnusedCapacity", "write",                      "writeAll",
    };
    for (names) |known| if (std.mem.eql(u8, name, known)) return true;
    return false;
}

/// Whether a call of `name`, a function of `std.mem`, asserts that the
/// slice it is given is not empty.
fn stopsOnNone(name: []const u8) bool {
    for ([_][]const u8{ "max", "min", "minMax", "findMax", "findMin", "findMinMax", "indexOfMax", "indexOfMin", "indexOfMinMax" }) |known| {
        if (std.mem.eql(u8, name, known)) return true;
    }
    return false;
}

/// The slice whose `.len` `node` is, itself or as a `const` set to it.
fn measured(t: Types, node: Node.Index, depth: u8) ?Node.Index {
    const tree = t.tree;
    if (depth > deepest) return null;
    const n = uncast(tree, node);
    switch (tree.nodeTag(n)) {
        .field_access => {
            const slice, const field = tree.nodeData(n).node_and_token;
            return if (std.mem.eql(u8, tree.tokenSlice(field), "len")) slice else null;
        },
        .identifier => return measured(t, t.localConst(n) orelse return null, depth + 1),
        else => return null,
    }
}

/// `node` without the parentheses, `@as` and `@intCast` around it.
fn uncast(tree: *const Ast, node: Node.Index) Node.Index {
    var n = node;
    while (true) switch (tree.nodeTag(n)) {
        .grouped_expression => n = tree.nodeData(n).node_and_token[0],
        .builtin_call_two, .builtin_call_two_comma => {
            const name = tree.tokenSlice(tree.nodeMainToken(n));
            const first, const second = tree.nodeData(n).opt_node_and_opt_node;
            const inner = if (std.mem.eql(u8, name, "@as")) second else if (std.mem.eql(u8, name, "@intCast")) first else return n;
            n = inner.unwrap() orelse return n;
        },
        else => return n,
    };
}

/// The place as long as what `node` gives: the place it is, through an
/// optional's or an error's unwrapping, all of one (`s[0..]`), or what an
/// allocation is as long as (`try gpa.alloc(u8, s.len)`).
fn sourceOf(t: Types, node: Node.Index) ?Node.Index {
    const tree = t.tree;
    var n = node;
    while (true) switch (tree.nodeTag(n)) {
        .identifier, .field_access, .deref => return n,
        .grouped_expression, .unwrap_optional => n = tree.nodeData(n).node_and_token[0],
        .@"try" => n = tree.nodeData(n).node,
        .@"catch", .@"orelse", .slice_open => {
            const value, const other = tree.nodeData(n).node_and_node;
            if (tree.nodeTag(n) == .slice_open and ints.constant(t, other, 0) != 0) return null;
            n = value;
        },
        .call, .call_comma => {
            const call = tree.callFull(n);
            if (call.ast.params.len != 2) return null;
            const is_copy = syntax.lastNameIs(tree, call.ast.fn_expr, "dupe");
            if (!is_copy and !syntax.lastNameIs(tree, call.ast.fn_expr, "alloc")) return null;
            n = if (is_copy) call.ast.params[1] else measured(t, call.ast.params[1], 0) orelse return null;
        },
        else => return null,
    };
}

/// What `place`, a name, is given, and is as long as: the value of a
/// `const` local, or what an `if` or a `while` captures it from.
fn standsFor(t: Types, place: Node.Index) ?Node.Index {
    if (t.tree.nodeTag(place) != .identifier) return null;
    return t.localConst(place) orelse if (captureOf(t, place)) |capture| capture.from else null;
}

/// The condition of an `if` or a `while` that captures a name, and the
/// token that does.
const Capture = struct { from: Node.Index, token: Ast.TokenIndex };

fn captureOf(t: Types, use: Node.Index) ?Capture {
    const tree = t.tree;
    if (tree.nodeTag(use) != .identifier) return null;
    const name = tree.tokenSlice(tree.nodeMainToken(use));
    var child = use;
    while (t.parents[@backingInt(child)].unwrap()) |parent| : (child = parent) {
        const from, const payload = switch (tree.nodeTag(parent)) {
            .fn_decl => return null,
            .if_simple, .@"if" => .{ tree.fullIf(parent).?.ast.cond_expr, tree.fullIf(parent).?.payload_token },
            .while_simple, .while_cont, .@"while" => .{ tree.fullWhile(parent).?.ast.cond_expr, tree.fullWhile(parent).?.payload_token },
            else => continue,
        };
        const token = payload orelse continue;
        if (types.captureAt(tree, token, name) != null) return .{ .from = from, .token = token };
    }
    return null;
}

/// Whether `place` comes from outside the function it is in: a parameter,
/// not a `comptime` one, what is reached from one through fields, or a
/// `const` or a capture of one of these. Not an item of a list: what holds
/// for each of those is said where the list is made, or in a loop of its
/// own.
fn isOutside(t: Types, place: Node.Index, depth: u8) bool {
    const tree = t.tree;
    if (depth > deepest) return false;
    switch (tree.nodeTag(place)) {
        .identifier => {
            if (standsFor(t, place)) |from| return isOutside(t, from, depth + 1);
            return parameterOf(t, place) != null;
        },
        .grouped_expression, .field_access, .unwrap_optional => return isOutside(t, tree.nodeData(place).node_and_token[0], depth + 1),
        .deref => return isOutside(t, tree.nodeData(place).node, depth + 1),
        else => return isOutside(t, sourceOf(t, place) orelse return false, depth + 1),
    }
}

/// Whether the file shows `place` to be a slice, or an optional one, and
/// so of any length: by its type, or as a list's `.items`.
fn isSlice(t: Types, place: Node.Index) bool {
    const tree = t.tree;
    const declared = t.typeOf(place, 0) orelse return tree.nodeTag(place) == .field_access and syntax.lastNameIs(tree, place, "items");
    const of = t.aliased(declared);
    const pointer = tree.fullPtrType(t.aliased(types.payload(tree, of) orelse of)) orelse return false;
    return pointer.size == .slice;
}

fn expectBackward(source: [:0]const u8, expected: []const u8) !void {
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
        const b = finding.detail.backward;
        try out.writer.print("{d}:{d} {s} ({s} of {d}", .{ loc.line + 1, loc.column + 1, b.range, b.slice, b.len });
        if (b.line) |line| try out.writer.print(", line {d}", .{line});
        try out.writer.writeAll(")\n");
    }
    try expect.findings(@src(), expected, out.written());
}

test "a range from a number above 0 to the length of a slice that may be shorter (#537)" {
    try expectBackward(
        \\pub fn plain(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\pub fn counted(x: []u8) void { const len: usize = x.len; for (1..len) |i| use(i); }
        \\pub fn aliased(x: []const u8) void { const s = x; for (1..s.len) |i| use(i); }
        \\pub fn paired(x: []const u8) void { for (1..x.len, 2..x.len, x) |i, j, c| use(i + j + c); }
        \\pub fn second(x: []const u8) void { for (0..x.len, 1..x.len) |i, j| use(i + j); }
        \\pub fn cast(x: []const u8) void { for (1..@as(usize, @intCast(x.len))) |i| use(i); }
        \\pub fn named(x: []const u8) void { const first = 1; for (first..x.len) |i| use(i); }
        \\pub fn twoOfNone(x: []const u8) void { for (2..x.len) |i| use(i); }
        \\pub fn twoOfOne(x: []const u8) void { if (x.len == 0) return; for (2..x.len) |i| use(i); }
        \\pub fn fourOfThree(x: []const u8) void { if (x.len < 3) return; for (4..x.len) |i| use(i); }
        \\pub fn fourOfTwo(x: []const u8) void { if (x.len < 2 or x.len == 3) return; for (4..x.len) |i| use(i); }
        \\
    ,
        \\1:41 1..x.len (x of 0)
        \\2:63 1..len (x of 0)
        \\3:56 1..s.len (s of 0)
        \\4:42 1..x.len (x of 0)
        \\5:52 1..x.len (x of 0)
        \\6:40 1..@as(usize, @intCast(x.len)) (x of 0)
        \\7:58 first..x.len (x of 0)
        \\8:45 2..x.len (x of 0)
        \\9:68 2..x.len (x of 1)
        \\10:70 4..x.len (x of 3)
        \\
    );
}

test "a slice that is a field, an optional's, a list's, or as long as one of these (#537)" {
    try expectBackward(
        \\pub const T = struct {
        \\    rows: []const []const u8,
        \\    four: [4]u8,
        \\    list: std.ArrayList(u8),
        \\    pub fn field(t: *const T) void { for (1..t.rows.len) |i| use(i); }
        \\    pub fn array(t: *const T) void { for (1..t.four.len) |i| use(i); }
        \\    pub fn items(t: *const T) void { for (1..t.list.items.len) |i| use(i); }
        \\    pub fn named(t: *const T) void { const rows = t.rows; for (1..rows.len) |i| use(i); }
        \\};
        \\pub fn captured(o: ?[]const u8) void { if (o) |s| { for (1..s.len) |i| use(i); } }
        \\pub fn unwrapped(o: ?[]const u8) void { const s = o orelse return; for (1..s.len) |i| use(i); }
        \\pub fn asserted(o: ?[]const u8) void { if (o == null) return; for (1..o.?.len) |i| use(i); }
        \\pub fn duped(x: []const u8) !void { const s = try gpa.dupe(u8, x); defer gpa.free(s); for (1..s.len) |i| use(i); }
        \\pub fn allocated(x: []const u8) !void { const s = try gpa.alloc(u8, x.len); defer gpa.free(s); for (1..s.len) |i| use(i); }
        \\pub fn whole(x: []const u8) void { const s = x[0..]; for (1..s.len) |i| use(i); }
        \\pub fn whiled(t: *const Node) void { while (t.next) |n| { for (1..n.items.len) |i| use(i); } }
        \\
    ,
        \\5:43 1..t.rows.len (t.rows of 0)
        \\7:43 1..t.list.items.len (t.list.items of 0)
        \\8:64 1..rows.len (rows of 0)
        \\10:58 1..s.len (s of 0)
        \\11:73 1..s.len (s of 0)
        \\12:68 1..o.?.len (o.? of 0)
        \\13:92 1..s.len (s of 0)
        \\14:101 1..s.len (s of 0)
        \\15:59 1..s.len (s of 0)
        \\16:64 1..n.items.len (n.items of 0)
        \\
    );
}

test "what is said before allows the slice to be that short (#537)" {
    try expectBackward(
        \\pub fn tooLong(x: []const u8) void { if (x.len > 3) return; for (1..x.len) |i| use(i); }
        \\pub fn odd(x: []const u8) void { if (x.len % 2 != 0) return; for (1..x.len) |i| use(i); }
        \\pub fn notOne(x: []const u8) void { if (x.len == 1) return; for (1..x.len) |i| use(i); }
        \\pub fn asked(x: []const u8) void { if (x.len == 0) use(1); for (1..x.len) |i| use(i); }
        \\pub fn maybe(x: []const u8, b: bool) void { if (b and x.len == 0) return; for (1..x.len) |i| use(i); }
        \\pub fn notMore(x: []const u8, n: usize) void { if (x.len > n) return; for (1..x.len) |i| use(i); }
        \\pub fn flipped(x: []const u8, n: usize) void { if (n < x.len) return; for (1..x.len) |i| use(i); }
        \\pub fn cappedBy(x: []const u8, n: usize) void { if (@min(x.len, n) > 3) return; for (1..x.len) |i| use(i); }
        \\pub fn nothing(x: []const u8) void { if (x.len == 0) {} for (1..x.len) |i| use(i); }
        \\pub fn atMost(x: []const u8, n: usize) void { assert(x.len <= 3 or n > 1); for (1..x.len) |i| use(i); }
        \\pub fn capped(x: []const u8) void { if (@min(x.len, 5) > 3) return; for (1..x.len) |i| use(i); }
        \\pub fn startsWith(x: []const u8) void { if (x.len > 0 and x[0] == 1) return; for (1..x.len) |i| use(i); }
        \\pub fn negated(x: []const u8) void { if (!(x.len < 4)) return; for (1..x.len) |i| use(i); }
        \\pub fn other(x: []const u8, y: []const u8) void { if (y.len == 0) return; for (1..x.len) |i| use(i); }
        \\pub fn count(x: []const u8, n: usize) void { if (n == 0) return; for (1..x.len) |i| use(i); }
        \\pub fn chosen(x: []const u8, n: usize) void { switch (n) { 0 => return, else => {} } for (1..x.len) |i| use(i); }
        \\pub fn inside(x: []const u8, b: bool) void { if (b) { for (1..x.len) |i| use(i); } else use(1); }
        \\pub fn elseOf(x: []const u8, b: bool) void { if (b) return else for (1..x.len) |i| use(i); }
        \\pub fn small(x: []const u8) void { if (x.len < 4) { for (1..x.len) |i| use(i); } }
        \\pub fn labelled(x: []const u8) void { use(blk: { if (x.len == 0) break :blk 0; break :blk 1; }); for (1..x.len) |i| use(i); }
        \\pub fn after(x: []const u8) void { for (1..x.len) |i| use(i); if (x.len == 0) return; }
        \\
    ,
        \\1:66 1..x.len (x of 0)
        \\2:67 1..x.len (x of 0)
        \\3:66 1..x.len (x of 0)
        \\4:65 1..x.len (x of 0)
        \\5:80 1..x.len (x of 0)
        \\6:76 1..x.len (x of 0)
        \\7:76 1..x.len (x of 0)
        \\8:86 1..x.len (x of 0)
        \\9:62 1..x.len (x of 0)
        \\10:81 1..x.len (x of 0)
        \\11:74 1..x.len (x of 0)
        \\12:83 1..x.len (x of 0)
        \\13:69 1..x.len (x of 0)
        \\14:80 1..x.len (x of 0)
        \\15:71 1..x.len (x of 0)
        \\16:91 1..x.len (x of 0)
        \\17:60 1..x.len (x of 0)
        \\18:70 1..x.len (x of 0)
        \\19:58 1..x.len (x of 0)
        \\20:103 1..x.len (x of 0)
        \\21:41 1..x.len (x of 0)
        \\
    );
}

test "what is done before with the slice does as well with none in it (#537)" {
    try expectBackward(
        \\pub fn over(x: []const u8) void { for (x) |c| use(c); for (1..x.len) |i| use(i); }
        \\pub fn indexes(x: []const u8) void { for (0..x.len) |i| use(x[i]); for (1..x.len) |i| use(i); }
        \\pub fn both(x: []const u8) void { for (x, 0..) |_, i| use(x[i]); for (1..x.len) |i| use(i); }
        \\pub fn whiled(x: []const u8) void { var i: usize = 0; while (i < x.len) : (i += 1) use(x[i]); for (1..x.len) |j| use(j); }
        \\pub fn skipped(x: []const u8) void { var i: usize = 0; while (i < x.len and x[i] == 1) i += 1; use(i); for (1..x.len) |j| use(j); }
        \\pub fn within(x: []const u8) void { if (x.len > 0) use(x[0]); for (1..x.len) |i| use(i); }
        \\pub fn valued(x: []const u8) void { use(if (x.len == 0) 0 else x[0]); for (1..x.len) |i| use(i); }
        \\pub fn orElse(x: []const u8) void { use(x.len == 0 or x[0] == 1); for (1..x.len) |i| use(i); }
        \\pub fn stops(x: []const u8, n: usize) void { for (0..n) |i| { if (i >= x.len) break; use(i); } for (1..x.len) |i| use(i); }
        \\pub fn goesOn(x: []const u8, n: usize) void { for (0..n) |i| { if (i >= x.len) continue; use(i); } for (1..x.len) |i| use(i); }
        \\pub fn deferred(x: []const u8) void { defer use(x[0]); for (1..x.len) |i| use(i); }
        \\pub fn none(x: []const u8) void { use(x[0..].len + x[0..@min(x.len, 2)].len); for (1..x.len) |i| use(i); }
        \\pub fn math(x: []const u8) void { use((x.len -| 1) + x.len / 2); for (1..x.len) |i| use(i); }
        \\pub fn given(x: []u8) void { log(x); std.mem.sort(u8, x, {}, less); for (1..x.len) |i| use(i); }
        \\pub fn copied(x: []const u8) !void { try out.appendSlice(gpa, x); for (1..x.len) |i| use(i); }
        \\pub fn split(x: []const u8) void { var it = tokens(x); while (it.next()) |word| use(word); for (1..x.len) |i| use(i); }
        \\pub fn from(x: []const u8, n: usize) void { for (n..x.len) |i| use(x[i]); for (1..x.len) |i| use(i); }
        \\pub fn printed(x: []const u8) !void { try out.print("{s}", .{x}); for (1..x.len) |i| use(i); }
        \\
    ,
        \\1:60 1..x.len (x of 0)
        \\2:73 1..x.len (x of 0)
        \\3:71 1..x.len (x of 0)
        \\4:100 1..x.len (x of 0)
        \\5:109 1..x.len (x of 0)
        \\6:68 1..x.len (x of 0)
        \\7:76 1..x.len (x of 0)
        \\8:72 1..x.len (x of 0)
        \\9:101 1..x.len (x of 0)
        \\10:105 1..x.len (x of 0)
        \\11:61 1..x.len (x of 0)
        \\12:84 1..x.len (x of 0)
        \\13:71 1..x.len (x of 0)
        \\14:74 1..x.len (x of 0)
        \\15:72 1..x.len (x of 0)
        \\16:97 1..x.len (x of 0)
        \\17:80 1..x.len (x of 0)
        \\18:72 1..x.len (x of 0)
        \\
    );
}

test "held to the length of another, of which nothing is said either (#537)" {
    try expectBackward(
        \\pub fn asserted(x: []const u8, y: []const u8) void { assert(x.len == y.len); for (1..x.len) |i| use(i); }
        \\pub fn flipped(x: []const u8, y: []const u8) void { assert(x.len == y.len); for (1..y.len) |i| use(i); }
        \\pub fn left(x: []const u8, y: []const u8) void { if (x.len != y.len) return; for (1..x.len) |i| use(i); }
        \\pub fn place(plan: Plan, glyphs: []Glyph, info: ?[]const Info) void {
        \\    if (!plan.fallback) return;
        \\    const in = info orelse return;
        \\    std.debug.assert(in.len == glyphs.len);
        \\    var p: Placer = .{ .glyphs = glyphs, .info = in, .cls = .of(in) };
        \\    for (1..glyphs.len) |i| p.at(i);
        \\}
        \\
    ,
        \\1:83 1..x.len (x of 0)
        \\2:82 1..y.len (y of 0)
        \\3:83 1..x.len (x of 0)
        \\9:10 1..glyphs.len (glyphs of 0)
        \\
    );
    try expectBackward(
        \\pub fn before(x: []const u8, y: []const u8) void { if (y.len == 0) return; if (x.len != y.len) return; for (1..x.len) |i| use(i); }
        \\pub fn after(x: []const u8, y: []const u8) void { assert(x.len == y.len); use(y[0]); for (1..x.len) |i| use(i); }
        \\pub fn atOnce(x: []const u8, y: []const u8) void { if (x.len != y.len or y.len == 0) return; for (1..x.len) |i| use(i); }
        \\pub fn field(x: []const u8, t: T) void { assert(x.len == t.y.len); for (1..x.len) |i| use(i); }
        \\pub fn named(x: []const u8, t: T) void { const y = t.y; assert(x.len == y.len); for (1..x.len) |i| use(i); }
        \\pub fn local(x: []const u8) void { const y = made(); assert(x.len == y.len); for (1..x.len) |i| use(i); }
        \\
    , "");
}

test "not where a test of the length leaves, or an assert would fail (#537)" {
    try expectBackward(
        \\pub fn none(x: []const u8) void { if (x.len == 0) return; for (1..x.len) |i| use(i); }
        \\pub fn flipped(x: []const u8) void { if (0 == x.len) return; for (1..x.len) |i| use(i); }
        \\pub fn less(x: []const u8) void { if (x.len < 2) return; for (1..x.len) |i| use(i); }
        \\pub fn two(x: []const u8) void { if (x.len < 2) return; for (2..x.len) |i| use(i); }
        \\pub fn more(x: []const u8) void { if (1 > x.len) return; for (1..x.len) |i| use(i); }
        \\pub fn atMost(x: []const u8) void { if (x.len <= 0) return; for (1..x.len) |i| use(i); }
        \\pub fn negated(x: []const u8) void { if (!(x.len > 0)) return; for (1..x.len) |i| use(i); }
        \\pub fn either(x: []const u8, b: bool) void { if (b or x.len == 0) return; for (1..x.len) |i| use(i); }
        \\pub fn orElse(x: []const u8) void { if (x.len > 0) use(1) else return; for (1..x.len) |i| use(i); }
        \\pub fn named(x: []const u8) void { const empty = x.len == 0; if (empty) return; for (1..x.len) |i| use(i); }
        \\pub fn given(x: []const u8) void { const least = 2; if (x.len < least) return; for (1..x.len) |i| use(i); }
        \\pub fn counted(x: []const u8) void { const len = x.len; if (len == 0) return; for (1..x.len) |i| use(i); }
        \\pub fn aliased(x: []const u8) void { const s = x; if (x.len == 0) return; for (1..s.len) |i| use(i); }
        \\pub fn source(x: []const u8) void { const s = x; if (s.len == 0) return; for (1..x.len) |i| use(i); }
        \\pub fn asserted(x: []const u8, n: usize) void { std.debug.assert(n < 9 and x.len > 0); for (1..x.len) |i| use(i); }
        \\pub fn unreached(x: []const u8) void { if (x.len == 0) unreachable; for (1..x.len) |i| use(i); }
        \\pub fn exits(x: []const u8) void { if (x.len == 0) { use(1); std.process.exit(1); } for (1..x.len) |i| use(i); }
        \\pub fn looped(x: []const u8) void { while (x.len == 0) return; for (1..x.len) |i| use(i); }
        \\pub fn nested(x: []const u8) void { { if (x.len == 0) return; use(1); } for (1..x.len) |i| use(i); }
        \\pub fn elseIf(x: []const u8, b: bool) void { if (x.len == 0) { if (b) return else return; } for (1..x.len) |i| use(i); }
        \\pub fn chosen(x: []const u8, b: bool) void { if (x.len == 0) { switch (b) { true => return, false => return } } for (1..x.len) |i| use(i); }
        \\pub fn goesOn(x: []const u8, n: usize) void { for (0..n) |_| { if (x.len == 0) continue; for (1..x.len) |i| use(i); } }
        \\pub fn outer(x: []const u8, n: usize) void { out: for (0..n) |_| { if (x.len == 0) break :out; for (1..x.len) |i| use(i); } }
        \\pub fn block(x: []const u8) void { out: { if (x.len == 0) break :out; for (1..x.len) |i| use(i); } }
        \\
    , "");
}

test "not where the slice that short does not get to the loop (#537)" {
    try expectBackward(
        \\pub fn within(x: []const u8) void { if (x.len > 0) { for (1..x.len) |i| use(i); } }
        \\pub fn both(x: []const u8, b: bool) void { if (b and x.len > 1) { for (1..x.len) |i| use(i); } }
        \\pub fn elseOf(x: []const u8) void { if (x.len == 0) use(1) else for (1..x.len) |i| use(i); }
        \\pub fn rows(x: []const u8) void { for (x) |c| { use(c); for (1..x.len) |i| use(i); } }
        \\pub fn range(x: []const u8) void { for (0..x.len) |c| { use(c); for (1..x.len) |i| use(i); } }
        \\pub fn whiled(x: []const u8) void { var n: usize = 0; while (n < x.len) : (n += 1) { for (1..x.len) |i| use(i); } }
        \\pub fn chosen(x: []const u8) void { switch (x.len) { 0 => {}, else => for (1..x.len) |i| use(i) } }
        \\pub fn anded(x: []const u8) void { use(x.len > 1 and blk: { for (1..x.len) |i| use(i); break :blk true; }); }
        \\pub fn ored(x: []const u8) void { use(x.len < 1 or blk: { for (1..x.len) |i| use(i); break :blk true; }); }
        \\
    , "");
}

test "not where the program has stopped by then with the slice that short (#537)" {
    try expectBackward(
        \\pub fn first(x: []const u8) void { use(x[0]); for (1..x.len) |i| use(i); }
        \\pub fn address(x: []const u8) void { const c = &x[0]; use(c.*); for (1..x.len) |i| use(i); }
        \\pub fn last(x: []const u8) void { use(x[x.len - 1]); for (1..x.len) |i| use(i); }
        \\pub fn less(x: []const u8) void { const end = x.len - 1; use(end); for (1..x.len) |i| use(i); }
        \\pub fn rest(x: []const u8) void { for (x[1..]) |c| use(c); for (1..x.len) |i| use(i); }
        \\pub fn start(x: []const u8) void { use(x[0..2]); for (1..x.len) |i| use(i); }
        \\pub fn upTo(x: []const u8, n: usize) void { use(x[0..n]); for (1..x.len) |i| use(i); }
        \\pub fn from(x: []const u8, n: usize) void { use(x[n..]); for (1..x.len) |i| use(i); }
        \\pub fn divided(x: []const u8) void { use(5 / x.len); for (1..x.len) |i| use(i); }
        \\pub fn left(x: []const u8) void { use(5 % x.len); for (1..x.len) |i| use(i); }
        \\pub fn most(x: []const u8) void { use(std.mem.max(u8, x)); for (1..x.len) |i| use(i); }
        \\pub fn lessN(x: []const u8, n: usize) void { use(x.len - n); for (1..x.len) |i| use(i); }
        \\pub fn sized(x: []const u8) !void { const s = try gpa.alloc(u8, x.len); s[0] = 1; for (1..x.len) |i| use(i); }
        \\pub fn unknown(x: []const u8, n: usize) void { use(x[n]); for (1..x.len) |i| use(i); }
        \\pub fn third(x: []const u8) void { if (x.len == 0) return; use(x[1]); for (2..x.len) |i| use(i); }
        \\pub fn after(x: []const u8) void { if (x.len == 0) return; const s = x[1..]; if (s.len == 0) return; for (2..x.len) |i| use(i); }
        \\
    , "");
    // One range before another is the one that is reported.
    try expectBackward(
        \\pub fn twice(x: []const u8) void { for (1..x.len) |i| use(i); for (1..x.len) |i| use(i); }
        \\pub fn third(x: []const u8) void { if (x.len == 0) return; use(x[0]); for (2..x.len) |i| use(i); }
        \\
    ,
        \\1:41 1..x.len (x of 0)
        \\2:76 2..x.len (x of 1)
        \\
    );
}

test "not where something before may be a test of the length (#537)" {
    try expectBackward(
        \\pub fn asked(x: []const u8) void { if (isEmpty(x)) return; for (1..x.len) |i| use(i); }
        \\pub fn checked(x: []const u8) !void { try checkFull(x); for (1..x.len) |i| use(i); }
        \\pub fn caught(x: []const u8) void { checkFull(x) catch return; for (1..x.len) |i| use(i); }
        \\pub fn orElse(x: []const u8) void { use(firstOf(x) orelse return); for (1..x.len) |i| use(i); }
        \\pub fn into(x: []const u8) void { if (firstOf(x)) |c| { use(c); for (1..x.len) |i| use(i); } }
        \\pub fn elseLeft(x: []const u8) void { if (firstOf(x)) |c| use(c) else return; for (1..x.len) |i| use(i); }
        \\pub fn compared(x: []const u8) void { if (std.mem.eql(u8, x, "")) return; for (1..x.len) |i| use(i); }
        \\pub fn chosen(x: []const u8) void { switch (x.len) { 0 => return, else => {} } for (1..x.len) |i| use(i); }
        \\pub fn found(x: []const u8) void { var full: usize = 0; for (x) |c| { if (c != 0) full += 1; } if (full == 0) return; for (1..x.len) |i| use(i); }
        \\pub fn given(x: []const u8, n: usize) void { if (x.len < n) return; for (1..x.len) |i| use(i); }
        \\pub fn longer(x: []const u8, y: []const u8) void { if (x.len <= y.len) return; for (1..x.len) |i| use(i); }
        \\pub fn made(x: []const u8) void { const n = x.len * 2; if (n < k) return; for (1..x.len) |i| use(i); }
        \\pub fn stored(x: []const u8) void { var n: usize = 0; n = x.len; if (n == 0) return; for (1..x.len) |i| use(i); }
        \\pub fn both(x: []const u8) void { var n: usize = 0; n, const m = .{ x.len, 1 }; use(m); if (n == 0) return; for (1..x.len) |i| use(i); }
        \\pub fn later(x: []const u8) void { var s = x; s = rest(s); if (s.len > 0) return; for (1..x.len) |i| use(i); }
        \\pub fn failed(x: []const u8) void { checkFull(x) catch { for (1..x.len) |i| use(i); }; }
        \\pub fn indexed(x: []const u8) void { const ends = endsOf(x); use(ends[0]); for (1..x.len) |i| use(i); }
        \\pub fn address(x: []const u8) void { var n: usize = 0; if (x.len > 0) count(&n); if (n == 0) return; for (1..x.len) |i| use(i); }
        \\pub const T = struct {
        \\    rows: []const u8,
        \\    n: usize,
        \\    pub fn holder(t: *T) void { fill(t); for (1..t.rows.len) |i| use(i); }
        \\    pub fn method(t: *T) void { t.fill(); for (1..t.rows.len) |i| use(i); }
        \\    pub fn address(t: *T) void { fill(&t.rows); for (1..t.rows.len) |i| use(i); }
        \\    pub fn field(t: *T) void { if (t.n == 0) return; for (1..t.rows.len) |i| use(i); }
        \\    pub fn set(t: *T) void { t.rows = made(); for (1..t.rows.len) |i| use(i); }
        \\    pub fn part(t: *T) !void { try t.n.check(); for (1..t.rows.len) |i| use(i); }
        \\};
        \\
    , "");
}

test "not an item of a list, as what holds for each is said where the list is made or checked (#537)" {
    try expectBackward(
        \\pub fn each(rows: []const []const u8) void { for (rows) |row| for (1..row.len) |i| use(i); }
        \\pub fn after(rows: []const []const u8) void { for (rows) |row| if (row.len == 0) return; for (rows) |row| for (1..row.len) |i| use(i); }
        \\pub fn fields(rows: []const Row) void { for (rows) |row| for (1..row.items.len) |i| use(i); }
        \\pub fn first(rows: []const []const u8) void { const row = rows[0]; for (1..row.len) |i| use(i); }
        \\pub fn direct(rows: []const Row) void { for (1..rows[0].items.len) |i| use(i); }
        \\pub fn each(t: *const T) void { while (t.next()) |row| for (1..row.items.len) |i| use(i); }
        \\
    , "");
}

test "a function in a type that is not pub is judged by its calls, as this file has them all (#537)" {
    try expectBackward(
        \\const Private = struct {
        \\    pub fn hidden(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\    pub fn called(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\    pub const Inner = struct {
        \\        pub fn inner(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\    };
        \\};
        \\pub fn raw(x: []const u8) void { Private.called(x); }
        \\pub const Public = struct {
        \\    pub fn seen(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\    fn unseen(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\};
        \\pub fn List(comptime T: type) type {
        \\    return struct { pub fn made(x: []const T) void { for (1..x.len) |i| use(i); } };
        \\}
        \\fn Hidden(comptime T: type) type {
        \\    return struct { pub fn made(x: []const T) void { for (1..x.len) |i| use(i); } };
        \\}
        \\
    ,
        \\3:46 1..x.len (x of 0, line 8)
        \\10:44 1..x.len (x of 0)
        \\14:59 1..x.len (x of 0)
        \\
    );
}

test "a private function by its calls: one that hands on a slice that short is enough (#537)" {
    try expectBackward(
        \\pub fn place(x: []const u8, y: []const u8, z: []const u8, n: usize) void {
        \\    raw(x);
        \\    if (x.len > 0) second(x);
        \\    second(z[0..n]);
        \\    second(y);
        \\    over(x);
        \\    if (x.len < 4) short(x);
        \\}
        \\fn raw(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\fn second(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\fn over(x: []const u8) void { last(1, x); }
        \\fn last(n: u8, x: []const u8) void { use(n); for (1..x.len) |i| use(i); }
        \\fn short(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\pub const T = struct {
        \\    fn method(t: T, x: []const u8) void { use(t); for (1..x.len) |i| use(i); }
        \\    pub fn call(t: T, x: []const u8) void { t.method(x); }
        \\};
        \\
    ,
        \\9:35 1..x.len (x of 0, line 2)
        \\10:38 1..x.len (x of 0, line 5)
        \\12:51 1..x.len (x of 0, line 11)
        \\13:37 1..x.len (x of 0, line 7)
        \\15:56 1..x.len (x of 0, line 16)
        \\
    );
}

test "not a private one that no call hands a slice that short, as far as the file shows (#537)" {
    try expectBackward(
        \\pub fn place(x: []const u8, n: usize) void {
        \\    if (x.len == 0) return;
        \\    full(x);
        \\    part(x[0..n]);
        \\    known("abc");
        \\    local();
        \\}
        \\fn full(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\fn part(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\fn known(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\fn never(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\fn local() void { const x = made(); for (1..x.len) |i| use(i); }
        \\fn tested(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\test "in a test" { tested(&.{}); }
        \\fn circle(x: []const u8) void { for (1..x.len) |i| use(i); round(x); }
        \\fn round(x: []const u8) void { circle(x); }
        \\pub const T = struct {
        \\    rows: []const u8,
        \\    fn field(t: T) void { for (1..t.rows.len) |i| use(i); }
        \\    pub fn call(t: T) void { t.field(); }
        \\};
        \\
    , "");
}

test "a function that the file calls is judged by those calls, and one it does not call by itself (#537)" {
    try expectBackward(
        \\pub fn place(x: []const u8, y: []const u8, z: []const u8, n: usize) void {
        \\    if (x.len < 2) return;
        \\    checked(x);
        \\    checked(z[0..n]);
        \\    given(x);
        \\    given(y);
        \\}
        \\pub fn checked(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\pub fn given(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\pub fn itself(x: []const u8) void { for (1..x.len) |i| use(i); if (x.len > 1) itself(x); }
        \\pub fn tested(x: []const u8) void { for (1..x.len) |i| use(i); }
        \\test tested { tested("abc"); expectTested("abc"); }
        \\fn expectTested(x: []const u8) void { const y = made(x); tested(y); }
        \\
    ,
        \\9:41 1..x.len (x of 0, line 6)
        \\10:42 1..x.len (x of 0)
        \\11:42 1..x.len (x of 0)
        \\
    );
}

test "not a length that is known, or a range that stays forward (#537)" {
    try expectBackward(
        \\pub fn array(x: *const [4]u8) void { for (1..x.len) |i| use(i); }
        \\pub fn any(x: anytype) void { for (1..x.len) |i| use(i); }
        \\pub fn known(comptime x: []const u8) void { for (1..x.len) |i| use(i); }
        \\pub fn unrolled(x: []const u8) void { inline for (1..x.len) |i| use(i); }
        \\pub fn Table(x: []const u8) type { for (1..x.len) |i| use(i); return u8; }
        \\pub fn early(x: []const u8) void { comptime { for (1..x.len) |i| use(i); } }
        \\pub fn zero(x: []const u8) void { for (0..x.len) |i| use(i); }
        \\pub fn open(x: []const u8) void { for (x, 1..) |c, i| use(c + i); }
        \\pub fn past(x: []const u8) void { for (1..x.len + 1) |i| use(i); }
        \\pub fn least(x: []const u8) void { for (1..@max(1, x.len)) |i| use(i); }
        \\pub fn given(x: []const u8, n: usize) void { use(x); for (n..x.len) |i| use(i); }
        \\pub fn local() void { const x = made(); for (1..x.len) |i| use(i); }
        \\pub fn changed(x: []const u8) void { var s = x; s = s[1..]; for (1..s.len) |i| use(i); }
        \\pub fn sliced(x: []const u8) void { const s = x[1..]; for (1..s.len) |i| use(i); }
        \\
    , "");
}

test "what is read before a loop is bounded, and with more to read it is taken to be kept from it (#537)" {
    // Every mention is read, and a condition once for each time it is named.
    try expectAfter(times("log(x); ", 200), true);
    try expectAfter(times("log(x); ", most_read), false);
    try expectAfter("if (x.len > 3" ++ times(" or b", 200) ++ ") return; ", true);
    try expectAfter("if (x.len > 3" ++ times(" or b", most_read) ++ ") return; ", false);
    const named = "const c = x.len > 3; const d = c" ++ times(" or c", 20) ++ "; const e = d" ++ times(" or d", 60) ++ "; ";
    try expectAfter(named ++ "if (d) return; ", true);
    try expectAfter(named ++ "if (e) return; ", false);
    // So are the names of what is made from the slice, up to so many.
    comptime var names: []const u8 = "";
    inline for (1..most_names) |i| names = names ++ std.fmt.comptimePrint("const n{d} = x.len * 2; ", .{i});
    try expectAfter(names, true);
    try expectAfter(names ++ "const n = x.len * 2; ", false);
    // And loops, up to so many of one function.
    try expectAfter(times("for (1..b.len) |i| use(i); ", most_asked - 1), true);
    try expectAfter(times("for (1..b.len) |i| use(i); ", most_asked), false);
}

test "a slice named and named again is followed so far (#537)" {
    comptime var names: []const u8 = "pub fn f(s0: []const u8) void { ";
    inline for (1..deepest) |i| names = names ++ std.fmt.comptimePrint("const s{d} = s{d}; ", .{ i, i - 1 });
    const last = std.fmt.comptimePrint("s{d}", .{deepest - 1});
    try expectBackward(names ++ "for (1.." ++ last ++ ".len) |i| use(i); }", std.fmt.comptimePrint("1:{d} 1..{s}.len ({s} of 0)\n", .{ names.len + 6, last, last }));
    try expectBackward(names ++ "const s = " ++ last ++ "; for (1..s.len) |i| use(i); }", "");
}

/// Whether a loop over the length of `x` is reported after `before`.
fn expectAfter(comptime before: []const u8, reported: bool) !void {
    const start = "pub fn f(x: []const u8, b: bool) void { " ++ before;
    const expected = std.fmt.comptimePrint("1:{d} 1..x.len (x of 0)\n", .{start.len + 6});
    try expectBackward(start ++ "for (1..x.len) |i| use(i); }", if (reported) expected else "");
}

test "calls are followed so far, and so many of one function (#537)" {
    const loop = "(x: []const u8) void { for (1..x.len) |i| use(i); }\n";
    const kept = "fn f" ++ loop ++ "pub fn g(x: []const u8) void { if (x.len > 0) { " ++ times("f(x); ", most_calls - 1) ++ "} }\n";
    try expectBackward(kept ++ "pub fn h(x: []const u8) void { f(x); }\n", "1:33 1..x.len (x of 0, line 3)\n");
    try expectBackward(kept ++ "pub fn h(x: []const u8) void { f(x); f(x); }\n", "");
    comptime var chain: []const u8 = "";
    inline for (1..deepest) |i| chain = chain ++ std.fmt.comptimePrint("fn f{d}(x: []const u8) void {{ f{d}(x); }}\n", .{ i, i + 1 });
    chain = chain ++ std.fmt.comptimePrint("fn f{d}", .{deepest}) ++ loop;
    try expectBackward("pub fn f0(x: []const u8) void { f1(x); }\n" ++ chain, "9:34 1..x.len (x of 0, line 8)\n");
    try expectBackward("pub fn f(x: []const u8) void { f0(x); }\nfn f0(x: []const u8) void { f1(x); }\n" ++ chain, "");
}

/// `text`, `n` times over.
inline fn times(comptime text: []const u8, comptime n: usize) *const [n * text.len]u8 {
    return comptime @ptrCast(&@as([n][text.len]u8, @splat(text[0..text.len].*)));
}

test "a command's arguments start with its name, and may be no more than that (#537)" {
    try expectBackward(
        \\pub fn all(args: []const []const u8) void { for (1..args.len) |i| use(args[i]); }
        \\pub fn of(c: *const Command) void { for (1..c.argv.len) |i| use(c.argv[i]); }
        \\pub fn rest(args: []const []const u8) void { for (2..args.len) |i| use(args[i]); }
        \\
    ,
        \\3:51 2..args.len (args of 1)
        \\
    );
}
