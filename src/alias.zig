//! Rule two, alias: an anonymous initializer assigned to a place that one of
//! its own later elements reads.
//!
//! Zig writes an anonymous initializer straight into the place it is
//! assigned to, an element at a time in the order written, so
//! `d.rate = .{ new, d.rate[0] }` stores `new` into `d.rate[0]` and then
//! reads it back: `{ new, new }`. A typed one, `T{...}` or `[_]T{...}`, is
//! built aside and then copied, so it is read whole as one element (measured
//! on 0.17.0, in every build mode). Parentheses change nothing:
//! `p.* = (.{ .x = p.y, .y = p.x })` is written in place too (measured on
//! 0.17.1).
//!
//! A destructuring assignment of one, `lo, hi = .{ n - 1 - hi, n - 1 - lo }`,
//! is written the same way: the targets' addresses are taken, then each
//! element is evaluated and stored into its target before the next, so the
//! second element reads the new `lo` (measured on 0.17.1, in every build
//! mode). Each target is a place of its own, and a later element is checked
//! against all that the earlier ones stored. A target declared there
//! (`const t, x = ...`) is not in scope in the initializer, so nothing
//! reads it.
//!
//! Only what the syntax proves is reported: an element that reads, by the
//! same path, a field or literal index an earlier element stored, or reads
//! the whole place, or a part holding a stored slot, after an element has
//! stored into it. Reading the slot an element is about to store is fine
//! and common (`lo = .{ .x = @min(lo.x, q.x), .y = @min(lo.y, q.y) }`), and
//! an index that is not a literal could be either, so neither is reported.
//! Nor is what reads no memory of the place: its address (`&p.step`), the
//! pointer it is reached through (`.owner = b` in `b.* = .{...}`), and a
//! `return`, whose value is not stored. Two names for the same memory are
//! out of reach.
//!
//! What holds the place is read whole where it is handed on by value, and
//! what was stored goes with it (#573): `v.size = .{ .px = height(v.*) }`
//! gives `height` an axis whose size is `.px` already, its payload not
//! written (measured on 0.17.1, in Debug and ReleaseSafe). So is a `v` the
//! file shows to be no pointer, and a wider one, `b` for `b.axis.size`, as
//! far as no pointer is between. Handed on is a call's argument, an
//! initializer's element, and what a method of the file that takes its
//! receiver by value is called on (`v.height()`, #582); not one to a
//! function of the file that reads only other fields of it, nor a tag taken
//! for one from an initializer of one field, which may be a struct's. A
//! pointer to it, and any other method called on it, may read the place as
//! well, which only the callee shows.
//!
//! Two shapes read what was stored on purpose, and are not reported
//! either. A slot stored with what it holds already (`.superblock =
//! self.superblock`) reads the same afterwards. And a whole struct given its
//! fields by name, none of them read from what it held, is being made
//! afresh: `self.* = .{ .arena = .init(gpa), .allocator =
//! self.arena.allocator() }` reads back a field it has just set because
//! that is the field it means. Over fourteen public Zig projects these
//! were all 22 of alias's reports. A swap or a shift reads what the place
//! held, by position or into part of a struct, and is still reported. So is
//! a value read back from a variable declared with one, `pace = .{ .speed =
//! n, .ours = pace.speed }`: what was there is what it means, where a
//! pointer may be to memory just allocated (#582, every one of 33 such
//! places in public code being through a pointer). And so is a struct
//! handed to a function of the file that reads a field not stored yet.
//!
//! A union is given its tag, and an optional is marked not null, before
//! any element is evaluated, so the first element can read what was
//! stored too: `left = .{ .pair = try alloc(.{ .left = left, .right =
//! right }) }` stores `.pair` into `left`, then copies `left`, its payload
//! not yet written, into the new node (measured on 0.17.0, in every build
//! mode). A read of the whole place, or of a part holding it, is reported,
//! and for a union one of a field other than the one being given a value;
//! an optional's payload (`o.?`) and the union's own field are not. That
//! holds when the file declares the place a tagged union or an optional,
//! and for an initializer of one field into a place whose type the file
//! does not show, taken for a union, where only a read of the whole place
//! is reported. A struct given one field could be reported there, but of
//! the 3,050 such initializers in Zig 0.17.0's sources and twenty-six
//! projects, none was. A struct is given its omitted fields' defaults after
//! the fields named, so one the file declares is read as it was.
//!
//! A test of whether such an optional is null, made in its own initializer,
//! always finds a value: `label = .{ .text = t, .wrap = if (label) |l|
//! l.wrap else null }` with `label` null takes the branch and reads a
//! `wrap` nothing has written (measured on 0.17.1 for `== null`, `!=
//! null`, `if` and `while` with a capture, in every build mode). An error
//! union is marked not an error the same way, so a test of whether it holds
//! one never finds one (measured for `if` and `while` with `else |e|`,
//! `catch` and `try`), and a read of a declared one sees no error. A test
//! is reported whatever the file declares, since only an optional can be
//! tested for null (an error union's `if` needs `else |e|`) and only an
//! error union for an error, and named over any field stored before it,
//! as what the test reads.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

const children = @import("children.zig");
const escape = @import("escape.zig");
const expect = @import("expect.zig");
const ints = @import("ints.zig");
const quoted = @import("quoted.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const syntax = @import("syntax.zig");
const types = @import("types.zig");

/// Appends a finding for every element that reads what its initializer has
/// already stored. Everything is allocated with `arena`.
pub fn check(arena: Allocator, t: types.Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    var rule: Rule = .{ .arena = arena, .tree = tree, .types = t };
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        switch (tree.nodeTag(node)) {
            .assign => try rule.assign(node, findings),
            .assign_destructure => try rule.destructure(node, findings),
            else => {},
        }
    }
}

const hint = "copy the old value first and read the copy, or assign the fields one at a time, each read before it is overwritten";
const header_hint = "build the value in a local first, then assign it: the tag, or that the place is not null or not an error, is stored before the initializer's elements are evaluated";

/// A place named from a variable: `d.rate[0]` is `d`, then `.rate`, then
/// `[0]`. `.*` and `.?` are left out of the parts, as a field access derefs
/// by itself; only whether the path ends in `.*`, or in `.?`, is kept.
const Path = struct {
    root: []const u8,
    parts: []const Part,
    deref: bool = false,
    unwrap: bool = false,
    /// For a place assigned to, how many of its parts name what holds it in
    /// its own memory, at the fewest: none of `v.size` where `v` is a
    /// struct, or a pointer to one, read as `v.*` (`Rule.heldFrom`).
    held_from: ?usize = null,

    const Part = union(enum) {
        field: []const u8,
        /// As written: a literal, or any other expression.
        index: []const u8,

        fn eql(a: Part, b: Part) bool {
            return switch (a) {
                .field => |name| b == .field and std.mem.eql(u8, name, b.field),
                .index => |text| b == .index and std.mem.eql(u8, text, b.index),
            };
        }
    };

    fn eql(a: Path, b: Path) bool {
        if (!std.mem.eql(u8, a.root, b.root) or a.parts.len != b.parts.len or a.deref != b.deref) return false;
        for (a.parts, b.parts) |x, y| if (!x.eql(y)) return false;
        return true;
    }

    /// Whether reading `read` reads memory of `place`: a part of it, or
    /// all of it, not the pointer it is reached through.
    fn inside(read: Path, place: Path) bool {
        if (!std.mem.eql(u8, read.root, place.root) or read.parts.len < place.parts.len) return false;
        for (place.parts, read.parts[0..place.parts.len]) |x, y| if (!x.eql(y)) return false;
        if (read.parts.len > place.parts.len) return true;
        return read.deref or !place.deref;
    }

    fn with(p: Path, arena: Allocator, part: Part) Allocator.Error!Path {
        const parts = try arena.alloc(Part, p.parts.len + 1);
        @memcpy(parts[0..p.parts.len], p.parts);
        parts[p.parts.len] = part;
        return .{ .root = p.root, .parts = parts };
    }

    pub fn format(p: Path, w: *Writer) Writer.Error!void {
        try w.writeAll(p.root);
        for (p.parts) |part| switch (part) {
            .field => |name| try w.print(".{s}", .{name}),
            .index => |text| try w.print("[{s}]", .{text}),
        };
        if (p.deref) try w.writeAll(".*");
    }
};

/// What an initializer has stored by the time an element is evaluated.
const Stored = union(enum) {
    /// A field or index an earlier element stored.
    slot: Slot,
    /// A union's tag, an optional's mark that it is not null, or an error
    /// union's that it is not an error, stored into the place before any
    /// element is evaluated.
    header: Header,

    const Slot = struct {
        path: Path,
        /// The place assigned to that holds it: the assignment's left side,
        /// or a destructuring assignment's target that it was stored into.
        target: Path,

        /// Whether reading `read` reads the slot: `read` is it or inside
        /// it, or holds it and is its target or inside that. `p` read for
        /// `p.*, q.* = .{...}`, or `b` for `b.* = .{...}`, is the pointer,
        /// not the memory.
        fn hitBy(s: Slot, read: Path) bool {
            return read.inside(s.path) or (s.path.inside(read) and read.inside(s.target));
        }
    };

    const Header = struct {
        place: Path,
        /// The place assigned to that holds it, as for a slot.
        target: Path,
        /// The union's field being given a value; null for a mark.
        field: ?[]const u8,
        /// Which mark, when `field` is null.
        mark: Mark = .optional,
        /// Whether a read of another of the union's fields reads the tag:
        /// only when the file declares the place a tagged union.
        others: bool,
        /// For a mark, whether the file declares the place an optional, or
        /// an error union. One it does not is one only where a read tests
        /// the mark, which nothing else allows, and only that read is
        /// matched, in `Rule.reads`.
        declared: bool = true,

        /// Whether reading `read` reads the header: `read` is the place, or
        /// holds it and is its target or inside that, or, for a declared
        /// union, is inside a field other than the one being given a
        /// value. An optional's payload, `o.?`, is not its header.
        fn hitBy(h: Header, read: Path) bool {
            const place = h.place;
            const target = h.target;
            if (!h.declared) return false;
            if (!std.mem.eql(u8, read.root, place.root)) return false;
            const n = @min(read.parts.len, place.parts.len);
            for (read.parts[0..n], place.parts[0..n]) |x, y| if (!x.eql(y)) return false;
            if (read.parts.len > place.parts.len) {
                const field = h.field orelse return false;
                if (!h.others) return false;
                const next = read.parts[place.parts.len];
                return next != .field or !std.mem.eql(u8, next.field, field);
            }
            if (read.parts.len == place.parts.len and read.unwrap and h.field == null) return false;
            if (read.parts.len != target.parts.len) return read.parts.len > target.parts.len;
            // `b` read for `b.* = .{...}` is the pointer, not the memory.
            return read.deref or !target.deref;
        }
    };

    /// Whether it is a tag only as far as an initializer of one field shows.
    /// It may be a struct's, whose one field is read before it is stored.
    fn isGuess(s: Stored) bool {
        return s == .header and s.header.field != null and !s.header.others;
    }

    pub fn format(s: Stored, w: *Writer) Writer.Error!void {
        switch (s) {
            .slot => |slot| try slot.path.format(w),
            .header => |h| if (h.field) |field|
                try w.print("{f}'s tag, .{s}", .{ h.place, field })
            else switch (h.mark) {
                .optional => try w.print("{f} as not null", .{h.place}),
                .error_union => try w.print("{f} as not an error", .{h.place}),
            },
        }
    }
};

/// What a place is marked as before its initializer's elements are
/// evaluated: an optional not null, an error union not an error.
const Mark = enum { optional, error_union };

/// What an assignment has stored by the time an element is evaluated, in
/// order, and by the place stored to. Each element of an initializer reads
/// against all that those before it stored, so a read is followed to its
/// place a part at a time, not compared with every one of them (#465).
const Memory = struct {
    held: std.ArrayList(Held) = .empty,
    places: std.ArrayList(Place) = .empty,
    /// By a place and a part of it, that part's place in `places`. A
    /// variable is a part of `top`.
    parts: std.HashMapUnmanaged(Step, u32, Steps, std.hash_map.default_max_load_percentage) = .empty,

    const Kind = std.meta.Tag(Stored);

    /// Something stored, and what was stored next at the same place.
    const Held = struct { what: Stored, next: ?u32 = null };

    const Place = struct {
        /// The first and the last stored at the place itself.
        first: ?u32 = null,
        last: ?u32 = null,
        /// The first of each kind stored in a part of the place that
        /// reading the place reads.
        inside: std.EnumArray(Kind, Inside) = .initFill(.{}),
        /// The first of each kind stored in a place assigned to that this
        /// one holds: what reading all of this one reads (#573).
        held: std.EnumArray(Kind, ?u32) = .initFill(null),

        /// Where the first of `what`'s kind is kept here, at the place that
        /// the first `parts` of its path name, for `target`, the place
        /// assigned to: null where reading this one does not read it.
        fn firstOf(p: *Place, what: Stored, target: Path, parts: usize) ?*?u32 {
            if (parts < target.parts.len) {
                if (what.isGuess() or parts < target.held_from orelse return null) return null;
                return p.held.getPtr(what);
            }
            const inside = p.inside.getPtr(what);
            return if (parts == target.parts.len and target.deref) &inside.deref else &inside.any;
        }
    };

    /// `deref` is one stored into `b.*`, which a read of `b`, the pointer,
    /// does not reach, though one of `b.*` does.
    const Inside = struct { any: ?u32 = null, deref: ?u32 = null };

    const Step = struct { from: u32, part: Path.Part };
    const top = std.math.maxInt(u32);

    const Steps = struct {
        pub fn hash(_: Steps, step: Step) u64 {
            var hasher: std.hash.Wyhash = .init(step.from);
            hasher.update(switch (step.part) {
                .field => "f",
                .index => "i",
            });
            hasher.update(switch (step.part) {
                .field, .index => |text| text,
            });
            return hasher.final();
        }

        pub fn eql(_: Steps, a: Step, b: Step) bool {
            return a.from == b.from and a.part.eql(b.part);
        }
    };

    fn add(m: *Memory, arena: Allocator, what: Stored) Allocator.Error!void {
        const index: u32 = @intCast(m.held.items.len);
        try m.held.append(arena, .{ .what = what });
        const path, const target = switch (what) {
            .slot => |slot| .{ slot.path, slot.target },
            .header => |h| .{ h.place, h.target },
        };
        const hits = what == .slot or what.header.declared;
        var place = try m.partOf(arena, top, .{ .field = path.root });
        for (path.parts, 0..) |part, i| {
            if (hits) if (m.places.items[place].firstOf(what, target, i)) |first| {
                if (first.* == null) first.* = index;
            };
            place = try m.partOf(arena, place, part);
        }
        const at = &m.places.items[place];
        if (at.last) |last| m.held.items[last].next = index else at.first = index;
        at.last = index;
    }

    /// The part `part` of the place `from`, made if it is new.
    fn partOf(m: *Memory, arena: Allocator, from: u32, part: Path.Part) Allocator.Error!u32 {
        const entry = try m.parts.getOrPut(arena, .{ .from = from, .part = part });
        if (!entry.found_existing) {
            entry.value_ptr.* = @intCast(m.places.items.len);
            try m.places.append(arena, .{});
        }
        return entry.value_ptr.*;
    }

    /// The first of kind `kind` that reading `read` reads.
    fn hitBy(m: *const Memory, read: Path, kind: Kind) ?Stored {
        var place = m.parts.get(.{ .from = top, .part = .{ .field = read.root } }) orelse return null;
        var found: ?u32 = null;
        for (read.parts) |part| {
            found = earlier(found, m.hitAt(place, read, kind));
            place = m.parts.get(.{ .from = place, .part = part }) orelse break;
        } else {
            const inside = m.places.items[place].inside.get(kind);
            found = earlier(earlier(found, m.hitAt(place, read, kind)), inside.any);
            if (read.deref) found = earlier(found, inside.deref);
        }
        return m.held.items[found orelse return null].what;
    }

    /// The first of kind `kind` stored in a place assigned to that the
    /// place `read` names holds.
    fn heldBy(m: *const Memory, read: Path, kind: Kind) ?Stored {
        const place = m.placeOf(read) orelse return null;
        return m.held.items[m.places.items[place].held.get(kind) orelse return null].what;
    }

    /// Whether reading `read` reads anything stored.
    fn reaches(m: *const Memory, read: Path) bool {
        for (std.enums.values(Kind)) |kind| {
            if (m.hitBy(read, kind) != null or m.heldBy(read, kind) != null) return true;
        }
        return false;
    }

    /// The place `read` names, when something is stored at it or in it.
    fn placeOf(m: *const Memory, read: Path) ?u32 {
        var place = m.parts.get(.{ .from = top, .part = .{ .field = read.root } }) orelse return null;
        for (read.parts) |part| place = m.parts.get(.{ .from = place, .part = part }) orelse return null;
        return place;
    }

    /// The first of kind `kind` stored at `place` itself, which `read` is
    /// or is inside, that reading `read` reads.
    fn hitAt(m: *const Memory, place: u32, read: Path, kind: Kind) ?u32 {
        var next = m.places.items[place].first;
        while (next) |i| : (next = m.held.items[i].next) {
            const what = m.held.items[i].what;
            if (what == kind and switch (what) {
                .slot => |slot| slot.hitBy(read),
                .header => |h| h.hitBy(read),
            }) return i;
        }
        return null;
    }

    fn earlier(a: ?u32, b: ?u32) ?u32 {
        return @min(a orelse return b, b orelse return a);
    }

    /// The mark `mark` of the place `read` names, made by the initializer
    /// of `target`. An earlier destructuring target has been stored whole,
    /// so a test of it reads what was stored, not the mark.
    fn markOf(m: *const Memory, read: Path, mark: Mark, target: Path) ?Stored {
        const place = m.placeOf(read) orelse return null;
        var next = m.places.items[place].first;
        while (next) |i| : (next = m.held.items[i].next) {
            const s = m.held.items[i].what;
            if (s == .header and s.header.field == null and s.header.mark == mark and
                read.deref == s.header.place.deref and target.eql(s.header.target)) return s;
        }
        return null;
    }
};

/// A read of a mark: what is tested, and for which mark.
const Test = struct { operand: Node.Index, mark: Mark };

/// What `node` tests a mark of. Whether it is null: `x` of `x == null`,
/// `x != null`, `x orelse y`, and of `if (x) |v|` and `while (x) |v|` with
/// no `else |e|`. Whether it is an error: `x` of `if (x) |v| ... else |e|`
/// and its `while`, `x catch y` and `try x`. Of the places an anonymous
/// initializer is assigned to, only an optional allows the first, and only
/// an error union the second.
fn tested(tree: *const Ast, node: Node.Index) ?Test {
    switch (tree.nodeTag(node)) {
        .equal_equal, .bang_equal => {
            const lhs, const rhs = tree.nodeData(node).node_and_node;
            if (syntax.isNull(tree, rhs)) return .{ .operand = lhs, .mark = .optional };
            if (syntax.isNull(tree, lhs)) return .{ .operand = rhs, .mark = .optional };
            return null;
        },
        .@"orelse" => return .{ .operand = tree.nodeData(node).node_and_node[0], .mark = .optional },
        .@"catch" => return .{ .operand = tree.nodeData(node).node_and_node[0], .mark = .error_union },
        .@"try" => return .{ .operand = tree.nodeData(node).node, .mark = .error_union },
        .if_simple, .@"if" => {
            const full = tree.fullIf(node).?;
            if (full.payload_token == null) return null;
            return .{ .operand = full.ast.cond_expr, .mark = if (full.error_token == null) .optional else .error_union };
        },
        .while_simple, .while_cont, .@"while" => {
            const full = tree.fullWhile(node).?;
            if (full.payload_token == null) return null;
            return .{ .operand = full.ast.cond_expr, .mark = if (full.error_token == null) .optional else .error_union };
        },
        else => return null,
    }
}

const Rule = struct {
    arena: Allocator,
    tree: *const Ast,
    types: types.Types,
    /// The assignment's left side, as a path and as written.
    target: Path = .{ .root = "", .parts = &.{} },
    target_text: []const u8 = "",
    /// What the assignment has stored so far.
    memory: Memory = .{},
    /// What the assignment's initializer reads that it has already stored.
    found: std.ArrayList(Finding) = .empty,
    /// Whether the initializer reads any of what the place held before it
    /// stored to it.
    reads_old: bool = false,
    /// Whether it reads the value of something it has stored. A method
    /// called on it (`b.arena.allocator()`) is given its address, which
    /// only what is there now has.
    reads_back: bool = false,

    /// Checks `node`, an assignment, if it assigns an anonymous initializer.
    fn assign(r: *Rule, node: Node.Index, findings: *std.ArrayList(Finding)) Allocator.Error!void {
        const tree = r.tree;
        const lhs, const written = tree.nodeData(node).node_and_node;
        const rhs = ints.unparen(tree, written);
        if (!isAnonymousInit(tree.nodeTag(rhs))) return;
        const target = try r.assigned(lhs) orelse return;
        try r.begin(tree.getNodeSource(lhs));
        r.target = target;
        try r.initializer(target, r.placeType(lhs), rhs);
        // A whole struct given its fields by name, none of them read from
        // what it held, is being made afresh, and reading back a field it
        // has just set (`.allocator = self.arena.allocator()`) is how that
        // is written on purpose. A variable declared with a value is not,
        // and a value read back from it is the one it held (#582).
        const whole = target.parts.len == 0 and isStructInit(tree.nodeTag(rhs));
        const fresh = whole and !r.reads_old and !(r.reads_back and r.hadValue(lhs));
        if (!fresh) try findings.appendSlice(r.arena, r.found.items);
    }

    /// Whether `node`, a place assigned to, is a variable declared with a
    /// value, which it held until the assignment: not one through a
    /// pointer, which may be to memory just allocated, nor one declared
    /// `undefined`.
    fn hadValue(r: *Rule, node: Node.Index) bool {
        const tree = r.tree;
        var n = node;
        while (true) switch (tree.nodeTag(n)) {
            .grouped_expression, .unwrap_optional => n = tree.nodeData(n).node_and_token[0],
            .identifier => break,
            else => return false,
        };
        const name = tree.tokenSlice(tree.nodeMainToken(n));
        const decl = r.types.localDecl(n, name) orelse tree.fullVarDecl(r.types.declaredVariable(n, name) orelse return false).?;
        return !syntax.isName(tree, decl.ast.init_node.unwrap() orelse return false, "undefined");
    }

    /// Checks `node`, a destructuring assignment, if it assigns an
    /// anonymous initializer: each element is stored into its target
    /// before the next is evaluated.
    fn destructure(r: *Rule, node: Node.Index, findings: *std.ArrayList(Finding)) Allocator.Error!void {
        const tree = r.tree;
        const full = tree.assignDestructure(node);
        const rhs = ints.unparen(tree, full.ast.value_expr);
        var buffer: [2]Node.Index = undefined;
        if (!isAnonymousInit(tree.nodeTag(rhs))) return;
        const init = tree.fullArrayInit(&buffer, rhs) orelse return;
        const variables = full.ast.variables;
        if (init.ast.elements.len != variables.len) return;
        const last = tree.lastToken(variables[variables.len - 1]);
        const end = tree.tokenStart(last) + tree.tokenSlice(last).len;
        try r.begin(tree.source[tree.tokenStart(tree.firstToken(variables[0]))..end]);
        for (variables, init.ast.elements) |variable, value| {
            // A target declared here is not in scope, so nothing reads it.
            const target = if (tree.fullVarDecl(variable) == null) try r.assigned(variable) else null;
            if (target) |t| {
                r.target = t;
                try r.element(t, r.placeType(variable), value);
            } else {
                try r.reads(value);
            }
        }
        try findings.appendSlice(r.arena, r.found.items);
    }

    /// Starts on an assignment to `target_text`.
    fn begin(r: *Rule, target_text: []const u8) Allocator.Error!void {
        r.target_text = quoted.short(try r.arena.dupe(u8, target_text));
        r.reads_old = false;
        r.reads_back = false;
        r.memory = .{};
        r.found.clearRetainingCapacity();
    }

    /// Checks each element of `init`, an anonymous initializer stored into
    /// `target`, against what was stored before it, adding what each
    /// stores. `place_type` is `target`'s type, when the file shows it.
    fn initializer(r: *Rule, target: Path, place_type: ?Node.Index, init: Node.Index) Allocator.Error!void {
        const tree = r.tree;
        const of = try r.marks(target, place_type);
        const container = if (of) |t| r.containerOf(t) else null;
        var buffer: [2]Node.Index = undefined;
        if (tree.fullStructInit(&buffer, init)) |s| {
            // One field into a place whose type the file does not show is
            // taken for a union, its other fields left alone.
            if (s.ast.fields.len == 1) {
                const declared = if (container) |c| isTaggedUnion(tree, c) else false;
                if (declared or container == null) try r.memory.add(r.arena, .{ .header = .{
                    .place = target,
                    .target = r.target,
                    .field = fieldName(tree, s.ast.fields[0]),
                    .others = declared,
                } });
            }
            for (s.ast.fields) |value| {
                const name = fieldName(tree, value);
                const field_type = if (container) |c| r.types.fieldTypeOf(c, name) else null;
                try r.element(try target.with(r.arena, .{ .field = name }), field_type, value);
            }
        } else if (tree.fullArrayInit(&buffer, init)) |a| {
            const element_type = if (of) |t| types.elementOf(tree, t) else null;
            for (a.ast.elements, 0..) |value, i| {
                try r.element(try target.with(r.arena, .{ .index = try r.arena.print("{d}", .{i}) }), element_type, value);
            }
        }
    }

    /// Adds `target`'s marks to what is stored, and gives what its type holds
    /// past them, or the type itself. It is taken for an optional marked
    /// not null, and an error union marked not an error, whatever the file
    /// declares: one it does not declare is read only by a test of its
    /// mark, which proves it one.
    fn marks(r: *Rule, target: Path, place_type: ?Node.Index) Allocator.Error!?Node.Index {
        const optional = if (place_type) |t| optionalChild(r.tree, t) else null;
        const error_union = if (place_type) |t| errorPayload(r.tree, t) else null;
        try r.memory.add(r.arena, .{ .header = .{ .place = target, .target = r.target, .field = null, .mark = .optional, .others = false, .declared = optional != null } });
        try r.memory.add(r.arena, .{ .header = .{ .place = target, .target = r.target, .field = null, .mark = .error_union, .others = false, .declared = error_union != null } });
        return optional orelse error_union orelse place_type;
    }

    fn element(r: *Rule, slot: Path, slot_type: ?Node.Index, value: Node.Index) Allocator.Error!void {
        const new: Stored = .{ .slot = .{ .path = slot, .target = r.target } };
        // `.x = p.x` stores what the slot holds already, so a later read of
        // it reads the same, unless an index along it reads what was
        // stored: `j, a[j] = .{ 2, a[j] }` takes `a[j]`'s address with the
        // old `j` and reads `a[j]` with the new one.
        if (try r.path(value)) |same| if (same.eql(slot)) {
            const found = r.found.items.len;
            try r.indexReads(value);
            if (r.found.items.len > found) try r.memory.add(r.arena, new);
            return;
        };
        // A nested anonymous initializer is written in place too, a field at
        // a time; anything else is evaluated whole, then stored.
        const init = ints.unparen(r.tree, value);
        if (isAnonymousInit(r.tree.nodeTag(init))) {
            try r.initializer(slot, slot_type, init);
        } else {
            try r.reads(value);
        }
        try r.memory.add(r.arena, new);
    }

    /// Reports each read in `node` of a place that overlaps one stored,
    /// and notes a read of what the place held before it was stored to.
    fn reads(r: *Rule, node: Node.Index) Allocator.Error!void {
        const tree = r.tree;
        switch (tree.nodeTag(node)) {
            // Evaluated at compile time: reads no memory.
            .builtin_call_two, .builtin_call_two_comma, .builtin_call, .builtin_call_comma => {
                if (escape.comptime_builtins.has(tree.tokenSlice(tree.nodeMainToken(node)))) return;
            },
            // Its value leaves the function rather than being stored.
            .@"return" => return,
            // An address reads nothing of the place, though its indexes do.
            .address_of => {
                const operand = tree.nodeData(node).node;
                if (try r.path(operand) != null) return r.indexReads(operand);
            },
            else => {},
        }
        const tests = tested(tree, node);
        if (tests) |t| try r.markTest(t);
        // A method that takes its receiver by value reads all of it,
        // through a pointer to it too.
        if (r.receiver(node)) |given| if (try r.path(given)) |read| {
            return r.placeRead(given, .{ .root = read.root, .parts = read.parts, .deref = true, .unwrap = read.unwrap });
        };
        if (try r.path(node)) |read| return r.placeRead(node, read);
        var nodes: std.ArrayList(Node.Index) = .empty;
        try children.append(r.arena, tree, node, &nodes);
        for (nodes.items) |child| {
            if (tests != null and child == tests.?.operand) continue;
            try r.reads(child);
        }
    }

    /// Reports `node`, the path `read`, when it reads what was stored.
    fn placeRead(r: *Rule, node: Node.Index, read: Path) Allocator.Error!void {
        const hit = try r.hits(node, read);
        // A tag is never read back on purpose: the read means what the
        // place held, so the place is not being made afresh.
        if (hit.header != null) r.reads_old = true;
        if (hit.slot != null and !r.isCalled(node)) r.reads_back = true;
        // A slot is named over a header, as what the syntax proves.
        if (hit.slot orelse hit.header) |s| {
            try r.report(node, s);
        } else if (read.inside(r.target)) {
            r.reads_old = true;
        }
        return r.indexReads(node);
    }

    /// The first of each kind stored that `node`, the path `read`, reads:
    /// nothing, where all it does is hand it to a function of the file that
    /// reads only what is not stored yet.
    fn hits(r: *Rule, node: Node.Index, read: Path) Allocator.Error!struct { slot: ?Stored, header: ?Stored } {
        const slot = r.memory.hitBy(read, .slot) orelse r.held(node, read, .slot);
        const header = r.memory.hitBy(read, .header) orelse r.held(node, read, .header);
        if (slot != null or header != null) if (try r.useOf(node, read)) |use| {
            // That is what the place held, or what nothing has written, so
            // the place is not being made afresh.
            if (use.old) r.reads_old = true;
            if (!use.stored) return .{ .slot = null, .header = null };
        };
        return .{ .slot = slot, .header = header };
    }

    /// Reads the operand of `t`, a test of a mark. A place being
    /// initialized has been marked, and the test reads the mark, named over
    /// any slot stored into the place, as what it reads.
    fn markTest(r: *Rule, t: Test) Allocator.Error!void {
        if (try r.path(t.operand)) |read| if (r.memory.markOf(read, t.mark, r.target)) |mark| {
            // As for a tag: the test means what the place held.
            r.reads_old = true;
            try r.report(t.operand, mark);
            return r.indexReads(t.operand);
        };
        try r.reads(t.operand);
    }

    /// Adds a finding for `node`, which reads `s`.
    fn report(r: *Rule, node: Node.Index, s: Stored) Allocator.Error!void {
        const tree = r.tree;
        // What is read is in the file once for each finding, and the other
        // two may be as long as the file, for every `v.*` it has (#578).
        const whole = try r.arena.print("{f}", .{s});
        const stored = quoted.short(whole);
        if (stored.len < whole.len) _ = r.arena.resize(whole, stored.len);
        try r.found.append(r.arena, .{
            .offset = tree.tokenStart(tree.firstToken(node)),
            .hint = if (s == .header) header_hint else hint,
            .detail = .{ .alias = .{
                .read = tree.getNodeSource(node),
                .target = r.target_text,
                .stored = stored,
            } },
        });
    }

    /// The indexes along path `node`, which are reads of their own.
    fn indexReads(r: *Rule, node: Node.Index) Allocator.Error!void {
        const tree = r.tree;
        var n = node;
        while (true) switch (tree.nodeTag(n)) {
            .field_access, .unwrap_optional, .grouped_expression => n = tree.nodeData(n).node_and_token[0],
            .deref => n = tree.nodeData(n).node,
            .array_access => {
                const lhs, const index = tree.nodeData(n).node_and_node;
                try r.reads(index);
                n = lhs;
            },
            else => break,
        };
    }

    /// `node` as a place named from a variable, or null if it is not one.
    fn path(r: *Rule, node: Node.Index) Allocator.Error!?Path {
        const tree = r.tree;
        var parts: std.ArrayList(Path.Part) = .empty;
        // Set by the outermost access: whether the path ends in `.*`.
        var deref: ?bool = null;
        var n = node;
        while (true) switch (tree.nodeTag(n)) {
            .identifier => break,
            .field_access => {
                const lhs, const field = tree.nodeData(n).node_and_token;
                try parts.append(r.arena, .{ .field = tree.tokenSlice(field) });
                deref = deref orelse false;
                n = lhs;
            },
            .array_access => {
                const lhs, const index = tree.nodeData(n).node_and_node;
                try parts.append(r.arena, .{ .index = tree.getNodeSource(index) });
                deref = deref orelse false;
                n = lhs;
            },
            .unwrap_optional, .grouped_expression => n = tree.nodeData(n).node_and_token[0],
            .deref => {
                deref = deref orelse true;
                n = tree.nodeData(n).node;
            },
            else => return null,
        };
        std.mem.reverse(Path.Part, parts.items);
        return .{
            .root = tree.tokenSlice(tree.nodeMainToken(n)),
            .parts = parts.items,
            .deref = deref orelse false,
            .unwrap = endsInUnwrap(tree, node),
        };
    }

    /// `node`, a place assigned to, with what holds it.
    fn assigned(r: *Rule, node: Node.Index) Allocator.Error!?Path {
        var place = try r.path(node) orelse return null;
        place.held_from = r.heldFrom(node, place.parts.len);
        return place;
    }

    /// How many of the `parts` of `node`'s path name, at the fewest, what
    /// holds it in its own memory: each shorter path does as long as it is
    /// a value itself, and the first that may be a pointer does when it is
    /// read through (`v.*`).
    fn heldFrom(r: *Rule, node: Node.Index, parts: usize) usize {
        const tree = r.tree;
        var from = parts;
        var n = node;
        while (true) switch (tree.nodeTag(n)) {
            .grouped_expression, .unwrap_optional => n = tree.nodeData(n).node_and_token[0],
            .field_access, .array_access => |tag| {
                n = if (tag == .field_access) tree.nodeData(n).node_and_token[0] else tree.nodeData(n).node_and_node[0];
                from -= 1;
                if (!r.isValue(n)) return from;
            },
            else => return from,
        };
    }

    /// Whether the file shows that reading `node` reads all that it holds:
    /// its type is a struct, a union or an array, or an optional or an error
    /// union of one, and no pointer to it.
    fn isValue(r: *Rule, node: Node.Index) bool {
        const tree = r.tree;
        var type_expr = r.placeType(node) orelse return false;
        for (0..8) |_| type_expr = optionalChild(tree, type_expr) orelse errorPayload(tree, type_expr) orelse break;
        return tree.fullArrayType(type_expr) != null or r.containerOf(type_expr) != null;
    }

    /// The first of kind `kind` stored in a place assigned to that `node`,
    /// the path `read`, holds and hands on whole: `v.*`, or a `v` that is no
    /// pointer, for `v.size = .{...}`.
    fn held(r: *Rule, node: Node.Index, read: Path, kind: Memory.Kind) ?Stored {
        const stored = r.memory.heldBy(read, kind) orelse return null;
        if (!read.deref and !r.isValue(node)) return null;
        return if (r.handsOn(node)) stored else null;
    }

    /// Whether all that `node` names is given to something: it is an
    /// element of an initializer, an argument of a call, or what a method
    /// that takes it by value is called on. Anything else may read no more
    /// than a part (`if (b.maybe) |m| m.edge else 0`), or take an address
    /// (`sizes[0..2]`, of an array).
    fn handsOn(r: *Rule, node: Node.Index) bool {
        const tree = r.tree;
        const given, const around = r.ungrouped(node) orelse return false;
        if (r.receiver(around) != null) return true;
        var one: [1]Node.Index = undefined;
        if (tree.fullCall(&one, around)) |call| return std.mem.findScalar(Node.Index, call.ast.params, given) != null;
        var two: [2]Node.Index = undefined;
        return tree.fullStructInit(&two, around) != null or tree.fullArrayInit(&two, around) != null;
    }

    /// `node` with the parentheses around it, and the node they are in.
    fn ungrouped(r: *Rule, node: Node.Index) ?struct { Node.Index, Node.Index } {
        var given = node;
        var around = r.types.parents[@backingInt(node)].unwrap() orelse return null;
        while (r.tree.nodeTag(around) == .grouped_expression) {
            given = around;
            around = r.types.parents[@backingInt(around)].unwrap() orelse return null;
        }
        return .{ given, around };
    }

    /// Whether `node` is what a call calls: `b.arena.allocator` in
    /// `b.arena.allocator()`.
    fn isCalled(r: *Rule, node: Node.Index) bool {
        var one: [1]Node.Index = undefined;
        const call = r.tree.fullCall(&one, r.types.parents[@backingInt(node)].unwrap() orelse return false) orelse return false;
        return call.ast.fn_expr == node;
    }

    /// What `node` calls a method of the file on, when the method takes it
    /// by value: `v` of `v.height` in `v.height()`, with `fn height(a:
    /// Axis)`.
    fn receiver(r: *Rule, node: Node.Index) ?Node.Index {
        const tree = r.tree;
        if (tree.nodeTag(node) != .field_access or !r.isCalled(node)) return null;
        const fn_decl, _ = r.types.callee(node) orelse return null;
        const name = tree.tokenSlice(types.paramName(tree, fn_decl, 0) orelse return null);
        _ = r.containerOf((types.parameter(tree, fn_decl, name) orelse return null).type_expr orelse return null) orelse return null;
        return tree.nodeData(node).node_and_token[0];
    }

    /// The function of the file that `node` is handed to, and which of its
    /// parameters is given it.
    fn taker(r: *Rule, node: Node.Index) ?struct { Node.Index, usize } {
        const tree = r.tree;
        const given, const around = r.ungrouped(node) orelse return null;
        if (r.receiver(around) != null) {
            const method, _ = r.types.callee(around) orelse return null;
            return .{ method, 0 };
        }
        var one: [1]Node.Index = undefined;
        const call = tree.fullCall(&one, around) orelse return null;
        const index = std.mem.findScalar(Node.Index, call.ast.params, given) orelse return null;
        const fn_decl, const receivers = r.types.callee(call.ast.fn_expr) orelse return null;
        return .{ fn_decl, index + receivers };
    }

    /// The uses of a parameter that are looked at. A function with more is
    /// taken to read all of it.
    const most_uses = 64;

    /// What a function reads of a value it is handed: whether any of it is
    /// what the assignment has stored, and whether any is what it has not.
    const Use = struct { stored: bool = false, old: bool = false };

    /// What the function of the file that `node`, the path `read`, is handed
    /// to reads of it. Null where the file does not show the function, or it
    /// may read all of it: it hands it on, or calls a method on it.
    fn useOf(r: *Rule, node: Node.Index, read: Path) Allocator.Error!?Use {
        const tree = r.tree;
        const fn_decl, const index = r.taker(node) orelse return null;
        const name = tree.tokenSlice(types.paramName(tree, fn_decl, index) orelse return null);
        const container = r.containerOf((types.parameter(tree, fn_decl, name) orelse return null).type_expr orelse return null) orelse return null;
        // `_ = x` in its body is not a use of a parameter with no name.
        if (std.mem.eql(u8, name, "_")) return .{};
        const words = r.types.mentionsIn(tree.nodeData(fn_decl).node_and_node[1], name);
        if (words.len > most_uses) return null;
        const parts = try r.arena.alloc(Path.Part, read.parts.len + 1);
        @memcpy(parts[0..read.parts.len], read.parts);
        var use: Use = .{};
        for (words) |word| {
            // `a.edge`, and not `a` itself, nor a method called on it.
            if (tree.tokenTag(word.token + 1) != .period or tree.tokenTag(word.token + 2) != .identifier) return null;
            const field = tree.tokenSlice(word.token + 2);
            if (r.types.fieldTypeOf(container, field) == null) return null;
            parts[read.parts.len] = .{ .field = field };
            if (r.memory.reaches(.{ .root = read.root, .parts = parts })) use.stored = true else use.old = true;
        }
        return use;
    }

    /// The type the file declares for place `node`, or null if it does not
    /// show one.
    fn placeType(r: *Rule, node: Node.Index) ?Node.Index {
        const tree = r.tree;
        switch (tree.nodeTag(node)) {
            .identifier => return r.types.typeOf(node, 0),
            .grouped_expression => return r.placeType(tree.nodeData(node).node_and_token[0]),
            .field_access => {
                const lhs, const field = tree.nodeData(node).node_and_token;
                const outer = r.placeType(lhs) orelse return null;
                const container = r.containerOf(types.pointee(tree, outer) orelse outer) orelse return null;
                return r.types.fieldTypeOf(container, tree.tokenSlice(field));
            },
            .deref => return types.pointee(tree, r.placeType(tree.nodeData(node).node) orelse return null),
            .array_access => return types.elementOf(tree, r.placeType(tree.nodeData(node).node_and_node[0]) orelse return null),
            .unwrap_optional => return optionalChild(tree, r.placeType(tree.nodeData(node).node_and_token[0]) orelse return null),
            else => return null,
        }
    }

    /// The struct or union `type_expr` is or names, when the file shows it.
    fn containerOf(r: *Rule, type_expr: Node.Index) ?Node.Index {
        var buffer: [2]Node.Index = undefined;
        if (r.tree.fullContainerDecl(&buffer, type_expr) != null) return type_expr;
        return r.types.containerOf(type_expr, 0);
    }
};

/// The name `value` is given to in a struct initializer: `.name = value`.
fn fieldName(tree: *const Ast, value: Node.Index) []const u8 {
    return tree.tokenSlice(tree.firstToken(value) - 2);
}

/// Whether `node`'s outermost access, under any parentheses, is `.?`.
fn endsInUnwrap(tree: *const Ast, node: Node.Index) bool {
    return tree.nodeTag(ints.unparen(tree, node)) == .unwrap_optional;
}

/// What `?T` holds, or null for any other type.
fn optionalChild(tree: *const Ast, type_expr: Node.Index) ?Node.Index {
    if (tree.nodeTag(type_expr) != .optional_type) return null;
    return tree.nodeData(type_expr).node;
}

/// What `E!T` holds, or null for any other type.
fn errorPayload(tree: *const Ast, type_expr: Node.Index) ?Node.Index {
    if (tree.nodeTag(type_expr) != .error_union) return null;
    return tree.nodeData(type_expr).node_and_node[1];
}

/// Whether `container` is a union with a tag: `union(enum)` or `union(T)`.
fn isTaggedUnion(tree: *const Ast, container: Node.Index) bool {
    const main = tree.nodeMainToken(container);
    return tree.tokenTag(main) == .keyword_union and tree.tokenTag(main + 1) == .l_paren;
}

fn isStructInit(tag: Node.Tag) bool {
    return switch (tag) {
        .struct_init_dot_two, .struct_init_dot_two_comma, .struct_init_dot, .struct_init_dot_comma => true,
        else => false,
    };
}

fn isAnonymousInit(tag: Node.Tag) bool {
    return switch (tag) {
        .array_init_dot_two,
        .array_init_dot_two_comma,
        .array_init_dot,
        .array_init_dot_comma,
        .struct_init_dot_two,
        .struct_init_dot_two_comma,
        .struct_init_dot,
        .struct_init_dot_comma,
        => true,
        else => false,
    };
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col read -> target, stored`, in source order.
fn expectAliases(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    var out: Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const a = finding.detail.alias;
        try out.writer.print("{d}:{d} {s} -> {s}, {s}\n", .{ loc.line + 1, loc.column + 1, a.read, a.target, a.stored });
    }
    try expect.findings(@src(), expected, out.written());
}

test "the measured shapes that read what the initializer already stored" {
    try expectAliases(
        \\fn shift(d: *D, new: u32) void { d.rate = .{ new, d.rate[0] }; }
        \\fn swap(p: *P) void { p.* = .{ .x = p.y, .y = p.x }; }
        \\fn rotate(a: *[3]u8) void { a.* = .{ a[2], a[0], a[1] }; }
        \\fn order(u: *P) void { u.* = .{ .y = u.x, .x = u.y }; }
        \\fn shiftNamed(h: *H, cur: u32) void { h.hist = .{ .prev = cur, .prev2 = h.hist.prev }; }
        \\fn nested(n: *N) void { n.* = .{ .a = .{ .x = n.a.y, .y = n.a.x }, .b = n.b }; }
        \\fn swapBesideSame(p: *Q) void { p.* = .{ .z = p.z, .x = p.y, .y = p.x }; }
        \\fn rows(arr: *[2]P) void { arr.* = .{ .{ .x = 9, .y = 9 }, .{ .x = arr[0].x, .y = 2 } }; }
        \\fn sameIndex(a: [][2]u8, i: usize) void { a[i] = .{ 5, a[i][0] }; }
        \\fn local() void { var a: [2]u8 = .{ 1, 2 }; a = .{ 5, f(a) }; }
        \\fn swapLocal(ext: *[2]f32) void { var e = ext.*; if (e[1] < e[0]) e = .{ e[1], e[0] }; ext.* = e; }
    ,
        \\1:51 d.rate[0] -> d.rate, d.rate[0]
        \\2:47 p.x -> p.*, p.x
        \\3:44 a[0] -> a.*, a[0]
        \\3:50 a[1] -> a.*, a[1]
        \\4:48 u.y -> u.*, u.y
        \\5:73 h.hist.prev -> h.hist, h.hist.prev
        \\6:59 n.a.x -> n.*, n.a.x
        \\7:67 p.x -> p.*, p.x
        \\8:68 arr[0].x -> arr.*, arr[0].x
        \\9:56 a[i][0] -> a[i], a[i][0]
        \\10:57 a -> a, a[0]
        \\11:80 e[0] -> e, e[0]
        \\
    );
}

test "not reported: own slot, typed initializers, unknown indexes, compile-time reads" {
    try expectAliases(
        \\fn bounds(lo: *P, q: P) void { lo.* = .{ .x = @min(lo.x, q.x), .y = @min(lo.y, q.y) }; }
        \\fn step(at: *[2]i32, s: [2]i32) void { at.* = .{ at[0] + s[0], at[1] + s[1] }; }
        \\fn typed(q: *P) void { q.* = P{ .x = q.y, .y = q.x }; }
        \\fn typedArray(b: *[3]u8) void { b.* = [_]u8{ b[2], b[0], b[1] }; }
        \\fn typedOuter(t: *D) void { t.* = D{ .rate = .{ 7, t.rate[0] } }; }
        \\fn typedInnerFirst(n: *N) void { n.* = .{ .a = P{ .x = n.a.y, .y = n.a.x }, .b = n.b }; }
        \\fn unknown(w: *[2]u8, i: usize) void { w.* = .{ 5, w[i] }; }
        \\fn sized(p: *P) void { p.* = .{ .x = 1, .y = @sizeOf(@TypeOf(p.*)) }; }
        \\fn length(a: *[2]usize) void { a.* = .{ 1, a.len }; }
        \\fn other(p: *P, q: *P) void { p.* = .{ .x = q.y, .y = q.x }; }
        \\fn declared(p: P) P { const r: P = .{ .x = p.y, .y = p.x }; return r; }
        \\fn pointer(b: *B) void { b.* = .{ .graph = g, .owner = b }; }
        \\fn address(c: *C) void { c.* = .{ .step = .{}, .generated = add(&c.step) }; }
        \\fn returned(t: *T) !void { t.* = .{ .w = w0, .c = init() catch return t.w.err.? }; }
        \\fn shorter(d: *D, new: u32) void { d.rate = .{ new, g(d) }; }
    , "");
}

test "not reported: a slot stored with what it holds, and a whole struct made afresh" {
    try expectAliases(
        \\fn sameValue(t: *T) void { t.loc = .{ .start = t.loc.start, .end = t.loc.start + 1 }; }
        \\fn keepField(r: *R, o: O) void { r.* = .{ .superblock = r.superblock, .view = r.superblock.view, .opts = o }; }
        \\fn chain(self: *B, a: Allocator) void { self.* = .{ .arena = .init(a), .allocator = self.arena.allocator() }; }
        \\fn fresh(s: *P) void { s.* = .{ .x = 5, .y = id(s.*).x }; }
        \\fn freshTyped(m: *N) void { m.* = .{ .b = 7, .a = P{ .x = m.b, .y = 0 } }; }
        \\fn freshLocal(a: Allocator) B { var b: B = undefined; b = .{ .arena = .init(a), .allocator = b.arena.allocator() }; return b; }
    , "");
}

test "a union's tag and an optional's mark, stored before any element is evaluated" {
    try expectAliases(
        \\const Expr = union(enum) { lit: f64, pair: *Pair };
        \\const Pair = struct { left: Expr, right: Expr };
        \\const H = struct { e: Expr, n: u32 };
        \\fn local(right: Expr) !Expr { var left: Expr = .{ .lit = 1 }; left = .{ .pair = try alloc(.{ .left = left, .right = right }) }; return left; }
        \\fn through(e: *Expr) void { e.* = .{ .pair = make(e.*) }; }
        \\fn tag(e: *Expr) void { e.* = .{ .lit = switch (e.*) { .lit => |v| v, .pair => 0 } }; }
        \\fn other(e: *Expr) void { e.* = .{ .lit = e.pair.left.lit }; }
        \\fn inStruct(h: *H) !void { h.* = .{ .e = .{ .pair = try alloc(.{ .left = h.e, .right = h.e }) }, .n = 1 }; }
        \\fn unknown(s: *Sel, r: Sel) !void { s.* = .{ .complex = try alloc(.{ .left = s.*, .right = r }) }; }
        \\fn unknownLocal(p: *Parser) !Sel { var left = try p.next(); left = .{ .complex = try alloc(.{ .left = left }) }; return left; }
        \\fn optional(s: *?[2]u32, t: u32) void { s.* = .{ if (s.*) |v| v[0] else t, t }; }
        \\fn optionalLocal(t: u32) [2]u32 { var span: ?[2]u32 = null; span = .{ if (span) |v| v[0] else t, t }; return span.?; }
        \\fn afterSlot(t: *T) void { t.* = .{ .node = .{ .l = 5, .r = switch (t.*) { .leaf => |x| x, .node => 99 } } }; }
    ,
        \\4:102 left -> left, left's tag, .pair
        \\5:51 e.* -> e.*, e.*'s tag, .pair
        \\6:49 e.* -> e.*, e.*'s tag, .lit
        \\7:43 e.pair.left.lit -> e.*, e.*'s tag, .lit
        \\8:74 h.e -> h.*, h.e's tag, .pair
        \\8:88 h.e -> h.*, h.e's tag, .pair
        \\9:78 s.* -> s.*, s.*'s tag, .complex
        \\10:103 left -> left, left's tag, .complex
        \\11:54 s.* -> s.*, s.* as not null
        \\12:75 span -> span, span as not null
        \\13:69 t.* -> t.*, t.node.l
        \\
    );
}

test "not reported: a union's own field, a struct given one field, a typed union, an optional's payload" {
    try expectAliases(
        \\const Expr = union(enum) { lit: f64, pair: *Pair };
        \\const Bare = union { a: u32, b: u32 };
        \\const W = struct { a: u32, b: u32 = 0 };
        \\fn own(e: *Expr) !void { e.* = .{ .pair = try copy(e.pair) }; }
        \\fn typed(e: *Expr) !void { e.* = Expr{ .pair = try alloc(.{ .left = e.*, .right = e.* }) }; }
        \\fn structOne(w: *W) void { w.* = .{ .a = sum(w.*) }; }
        \\fn bare(u: *Bare) void { u.* = .{ .a = u.b }; }
        \\fn unknownOther(s: *Sel) void { s.* = .{ .inner = init(s.alloc) }; }
        \\fn payload(o: *?W) void { o.* = .{ .a = sum(o.*.?), .b = 0 }; }
        \\fn notOptional(s: *[2]u32, t: u32) void { s.* = .{ g(s.*), t }; }
        \\fn pointerOnly(e: *Expr) void { e.* = .{ .pair = make(e) }; }
    , "");
}

test "a test of whether the place is null, in its own initializer, reads the mark" {
    try expectAliases(
        \\const Label = struct { text: []const u8, wrap: ?bool = null };
        \\fn pick(first: ?Label, other: []const u8) ?Label { var label = first; if (label == null) label = .{ .text = other, .wrap = if (label) |l| l.wrap else null }; return label; }
        \\fn declared(first: ?Label, other: []const u8) ?Label { var label: ?Label = first; label = .{ .text = other, .wrap = if (label) |l| l.wrap else null }; return label; }
        \\fn neq(s: *S) void { s.o = .{ .a = 1, .seen = s.o != null }; }
        \\fn eqFirst(s: *S) void { s.o = .{ .seen = null == s.o, .a = 1 }; }
        \\fn orElse(o: *O, d: P) void { o.* = .{ .x = 1, .y = (o.* orelse d).y }; }
        \\fn loop(o: *O) void { o.* = .{ .x = 1, .y = while (o.*) |v| break v.y else 0 }; }
        \\fn nested(h: *H) void { h.* = .{ .n = 1, .inner = .{ .x = 1, .y = if (h.inner) |v| v.y else 0 } }; }
        \\fn array(t: u32) [2]u32 { var span = get(); span = .{ if (span) |v| v[0] else t, t }; return span.?; }
        \\fn index(a: []?P, i: usize) void { a[i] = .{ .x = f(i), .y = if (a[i]) |v| v.y else 0 }; }
    ,
        \\2:128 label -> label, label as not null
        \\3:121 label -> label, label as not null
        \\4:47 s.o -> s.o, s.o as not null
        \\5:51 s.o -> s.o, s.o as not null
        \\6:54 o.* -> o.*, o.* as not null
        \\7:52 o.* -> o.*, o.* as not null
        \\8:71 h.inner -> h.*, h.inner as not null
        \\9:59 span -> span, span as not null
        \\10:66 a[i] -> a[i], a[i] as not null
        \\
    );
}

test "not reported: a null test of what is not being initialized, or outside it" {
    try expectAliases(
        \\fn other(o: *?P, q: ?P) void { o.* = .{ .x = 1, .y = if (q) |v| v.y else 0 }; }
        \\fn field(s: *S) void { s.* = .{ .a = 1, .b = s.c == null }; }
        \\fn held(s: *S) void { s.p = .{ .a = 1, .b = s.p.c == null }; }
        \\fn noCapture(b: *B) void { b.* = .{ .x = 1, .y = if (b.ok) 1 else 0 }; }
        \\fn before(o: *?P) void { const was = o.* != null; o.* = .{ .x = 1, .y = was }; }
        \\fn returned(o: *?P) !void { o.* = .{ .x = 1, .y = f() catch return o.* == null }; }
        \\fn pointer(o: *?P) void { o.* = .{ .x = 1, .y = p(o) == null }; }
        \\fn typed(o: *?P) void { o.* = P{ .x = 1, .y = if (o.*) |v| v.y else 0 }; }
    , "");
}

test "a test of whether the place is an error, in its own initializer, reads the mark" {
    try expectAliases(
        \\const Reply = struct { code: u16, retried: bool };
        \\fn next(last: anyerror!Reply) anyerror!Reply { var reply = last; reply = .{ .code = 200, .retried = if (reply) |_| true else |_| false }; return reply; }
        \\fn caught(r: *R) void { r.* = .{ .a = 1, .ok = blk: { _ = r.* catch break :blk false; break :blk true; } }; }
        \\fn tried(r: *R) !void { r.* = .{ .a = 1, .ok = (try r.*).ok }; }
        \\fn loop(r: *R) void { r.* = .{ .a = 1, .ok = while (r.*) |_| break true else |_| false }; }
        \\fn nested(h: *H) void { h.* = .{ .n = 1, .r = .{ .a = 1, .ok = if (h.r) |_| true else |_| false } }; }
        \\fn whole(first: anyerror!Reply) anyerror!Reply { var r: anyerror!Reply = first; r = .{ .code = 1, .retried = isOk(r) }; return r; }
        \\fn wholeFirst(first: anyerror!Reply) anyerror!Reply { var r: anyerror!Reply = first; r = .{ .retried = isOk(r), .code = 1 }; return r; }
    ,
        \\2:105 reply -> reply, reply as not an error
        \\3:59 r.* -> r.*, r.* as not an error
        \\4:53 r.* -> r.*, r.* as not an error
        \\5:53 r.* -> r.*, r.* as not an error
        \\6:68 h.r -> h.*, h.r as not an error
        \\7:115 r -> r, r.code
        \\8:109 r -> r, r as not an error
        \\
    );
}

test "not reported: an error test of what is not being initialized, or outside it" {
    try expectAliases(
        \\fn other(r: *R, q: anyerror!P) void { r.* = .{ .a = 1, .ok = if (q) |_| true else |_| false }; }
        \\fn call(r: *R) !void { r.* = .{ .a = 1, .ok = try check(r) }; }
        \\fn caughtCall(r: *R) void { r.* = .{ .a = 1, .ok = check(r) catch false }; }
        \\fn before(r: *R) void { const ok = if (r.*) |_| true else |_| false; r.* = .{ .a = 1, .ok = ok }; }
        \\fn typed(r: *(anyerror!P)) void { r.* = P{ .a = 1, .ok = if (r.*) |_| true else |_| false }; }
        \\fn notError(s: *[2]u32, t: u32) void { s.* = .{ g(s.*) catch t, t }; }
    , "");
}

test "a destructuring assignment stores each element into its target before the next" {
    try expectAliases(
        \\const P = struct { x: u32, y: u32 };
        \\const E = union(enum) { lit: u32, pair: u32 };
        \\fn mirror(first: usize, last: usize, n: usize) [2]usize { var lo = first; var hi = last; lo, hi = .{ n - 1 - hi, n - 1 - lo }; return .{ lo, hi }; }
        \\fn swap(a: *u8, b: *u8) void { a.*, b.* = .{ b.*, a.* }; }
        \\fn fields(p: *P) void { p.x, p.y = .{ p.y, p.x }; }
        \\fn rotate(a: *[3]u8) void { a[0], a[1], a[2] = .{ a[2], a[0], a[1] }; }
        \\fn index(a: *[3]u8, i: usize) void { var j = i; j, a[j] = .{ 2, a[j] }; }
        \\fn nested(p: *P, q: *P) void { p.*, q.* = .{ .{ .x = p.y, .y = p.x }, p.* }; }
        \\fn inside(v: *[2]u8, w: *u8) void { v.*, w.* = .{ .{ 1, 2 }, v[0] }; }
        \\fn later(b: *u8, c: u8) u8 { b.*, const t = .{ c, b.* }; return t; }
        \\fn tag(e: *E, n: *u32) void { e.*, n.* = .{ .{ .lit = 1 }, f(e.*) }; }
        \\fn tested(o: *?[2]u32, n: *u32) void { o.*, n.* = .{ .{ 1, 2 }, if (o.*) |_| 1 else 0 }; }
        \\fn ownMark(o: *?[2]u32, n: *u32) void { n.*, o.* = .{ 3, .{ if (o.*) |v| v[0] else 9, 2 } }; }
    ,
        \\3:122 lo -> lo, hi, lo
        \\4:51 a.* -> a.*, b.*, a.*
        \\5:44 p.x -> p.x, p.y, p.x
        \\6:57 a[0] -> a[0], a[1], a[2], a[0]
        \\6:63 a[1] -> a[0], a[1], a[2], a[1]
        \\7:67 j -> j, a[j], j
        \\8:64 p.x -> p.*, q.*, p.x
        \\8:71 p.* -> p.*, q.*, p.x
        \\9:62 v[0] -> v.*, w.*, v[0]
        \\10:51 b.* -> b.*, const t, b.*
        \\11:62 e.* -> e.*, n.*, e.lit
        \\12:69 o.* -> o.*, n.*, o[0]
        \\13:65 o.* -> n.*, o.*, o.* as not null
        \\
    );
}

test "not reported in a destructuring assignment: own target, built aside, the pointer, declared targets" {
    try expectAliases(
        \\const P = struct { x: u32, y: u32 };
        \\fn own(a: *u8, b: *u8) void { a.*, b.* = .{ a.* + 1, b.* + 1 }; }
        \\fn typed(a: *u8, b: *u8) void { a.*, b.* = [2]u8{ b.*, a.* }; }
        \\fn inferred(a: *u8, b: *u8) void { a.*, b.* = [_]u8{ b.*, a.* }; }
        \\fn call(a: *u8, b: *u8) void { a.*, b.* = pair(b.*, a.*); }
        \\fn pointer(a: *u8, b: **u8) void { a.*, b.* = .{ 1, a }; }
        \\fn shorter(p: *P, n: *u32) void { p.x, n.* = .{ 1, sum(p) }; }
        \\fn unknown(a: *[2]u8, i: usize) void { a[0], a[1] = .{ 5, a[i] }; }
        \\fn same(a: *u8, b: *u8) void { a.*, b.* = .{ a.*, a.* }; }
        \\fn other(a: *u8, b: *u8, c: *u8) void { a.*, b.* = .{ c.*, c.* }; }
        \\fn declared(x: u8, y: u8) [2]u8 { const a, const b = .{ y, x }; return .{ a, b }; }
        \\fn first(b: *u8, c: u8) u8 { const t, b.* = .{ b.*, c }; return t; }
    , "");
}

test "what holds the place assigned to, read whole: all of it holds what was stored (#573)" {
    try expectAliases(
        \\const Size = union(enum) { auto, px: f64 };
        \\const Note = struct { n: u32, m: u32 = 0 };
        \\const Axis = struct { size: Size = .auto, note: ?Note = null, err: anyerror!Note, sizes: [2]Size, list: []Size, pair: Note, edge: f64 = 1 };
        \\const Box = struct { axis: Axis, maybe: ?Axis, far: *Axis };
        \\fn pointer(v: *Axis) void { v.size = .{ .px = height(v.*) }; }
        \\fn local() Axis { var v: Axis = .{}; v.size = .{ .px = height(v) }; return v; }
        \\fn wider(b: *Box) void { b.axis.size = .{ .px = f(b.*) + height(b.axis) }; }
        \\fn through(b: *Box) void { b.far.size = .{ .px = height(b.far.*) }; }
        \\fn written(b: *Box) void { b.far.*.size = .{ .px = height(b.far.*) }; }
        \\fn unwrapped(b: *Box) void { b.maybe.?.size = .{ .px = f(b.maybe) }; }
        \\fn optional(v: *Axis) void { v.note = .{ .n = noted(v.*) }; }
        \\fn failed(v: *Axis) void { v.err = .{ .n = noted(v.*) }; }
        \\fn array(v: *Axis, i: usize) void { v.sizes[i] = .{ .px = height(v.*) }; }
        \\fn slice(s: []Axis) void { s[0].size = .{ .px = height(s[0]) }; }
        \\fn later(v: *Axis) void { v.pair = .{ .n = 1, .m = noted(v.*) }; }
        \\fn imported(v: *other.Axis) void { v.pair = .{ .n = 1, .m = noted(v.*) }; }
        \\fn targets(v: *Axis) void { v.edge, v.size = .{ 2, .{ .px = height(v.*) } }; }
        \\fn earlier(v: *Axis, n: *f64) void { v.edge, n.* = .{ 2, height(v.*) }; }
        \\fn kept(v: *Axis) void { v.size = .{ .px = put(.{ .was = v.* }) + put(.{ 1, v.* }) + put(Was{ .was = (v.*) }) }; }
        \\fn called(v: *Axis) void { v.size = .{ .px = reads(v.*) + passes(1, v.*) + asks(v.*) + Axis.total(v.*) }; }
        \\fn reads(a: Axis) f64 { return switch (a.size) { .auto => a.edge, .px => |h| h }; }
        \\fn passes(n: f64, a: Axis) f64 { return n * a.edge + reads(a); }
        \\fn asks(a: Axis) f64 { return a.edge + a.total(); }
    ,
        \\5:54 v.* -> v.size, v.size's tag, .px
        \\6:63 v -> v.size, v.size's tag, .px
        \\7:51 b.* -> b.axis.size, b.axis.size's tag, .px
        \\7:65 b.axis -> b.axis.size, b.axis.size's tag, .px
        \\8:57 b.far.* -> b.far.size, b.far.size's tag, .px
        \\9:59 b.far.* -> b.far.*.size, b.far.size's tag, .px
        \\10:58 b.maybe -> b.maybe.?.size, b.maybe.size's tag, .px
        \\11:53 v.* -> v.note, v.note as not null
        \\12:50 v.* -> v.err, v.err as not an error
        \\13:66 v.* -> v.sizes[i], v.sizes[i]'s tag, .px
        \\14:56 s[0] -> s[0].size, s[0].size's tag, .px
        \\15:58 v.* -> v.pair, v.pair.n
        \\16:67 v.* -> v.pair, v.pair.n
        \\17:68 v.* -> v.edge, v.size, v.edge
        \\18:65 v.* -> v.edge, n.*, v.edge
        \\19:58 v.* -> v.size, v.size's tag, .px
        \\19:77 v.* -> v.size, v.size's tag, .px
        \\19:102 (v.*) -> v.size, v.size's tag, .px
        \\20:52 v.* -> v.size, v.size's tag, .px
        \\20:69 v.* -> v.size, v.size's tag, .px
        \\20:81 v.* -> v.size, v.size's tag, .px
        \\20:99 v.* -> v.size, v.size's tag, .px
        \\
    );
}

test "not reported: what holds no more than a pointer to the place, or may (#573)" {
    try expectAliases(
        \\const Size = union(enum) { auto, px: f64 };
        \\const Note = struct { n: u32, m: u32 = 0 };
        \\const Axis = struct { size: Size = .auto, list: []Size, pair: Note, edge: f64 = 1 };
        \\const Box = struct { axis: Axis, far: *Axis };
        \\const Ref = *Axis;
        \\fn pointer(v: *Axis) void { v.size = .{ .px = height(v) }; }
        \\fn address(v: *Axis) void { v.size = .{ .px = height(&v.*) }; }
        \\fn named(v: Ref) void { v.size = .{ .px = height(v) }; }
        \\fn method(v: *Axis) void { v.size = .{ .px = v.height() }; }
        \\fn through(b: *Box) void { b.far.size = .{ .px = f(b.*) + f(b.far) }; }
        \\fn written(b: *Box) void { b.far.*.size = .{ .px = f(b.*) }; }
        \\fn slice(v: *Axis) void { v.list[0] = .{ .px = f(v.*) + f(v.list) }; }
        \\fn first(v: *Axis) void { v.pair = .{ .n = noted(v.*), .m = 1 }; }
        \\fn one(v: *Axis) void { v.pair = .{ .n = noted(v.*) }; }
        \\fn beside(v: *Axis) void { v.size = .{ .px = v.edge }; }
        \\fn typed(v: *Axis) void { v.size = Size{ .px = height(v.*) }; }
        \\fn another(v: *Axis, w: *Axis) void { v.size = .{ .px = height(w.*) }; }
        \\fn captured(xs: []Axis) void { for (xs) |*v| v.size = .{ .px = height(v) }; }
        \\fn unknown(v: *other.Axis) void { v.size = .{ .px = height(v.*) }; }
        \\fn unknownLocal() void { var v = other.axis(); v.pair = .{ .n = 1, .m = noted(v) }; }
        \\fn sliced(sizes: *[3]Size) void { var s = sizes.*; s[0] = .{ .px = f(s[1..3]) + f(sizes.*[1..3]) }; }
        \\const Held = struct { maybe: ?Axis };
        \\fn captured2(h: *Held) void { h.maybe.?.size = .{ .px = if (h.maybe) |m| m.edge else 0 }; }
        \\fn orElse(h: *Held, d: Axis) void { h.maybe.?.size = .{ .px = (h.maybe orelse d).edge }; }
        \\fn called(v: *Axis) void { v.size = .{ .px = scaled(v.*) + second(1, v.*) + nothing(v.*) }; }
        \\fn scaled(a: Axis) f64 { return a.edge * 2; }
        \\fn second(n: f64, a: Axis) f64 { return n * a.edge; }
        \\fn nothing(a: Axis) f64 { _ = a.pair; return 1; }
    , "");
}

test "a function with more uses of its parameter than are looked at is taken to read all of it (#573)" {
    const start =
        \\const Axis = struct { size: union(enum) { auto, px: f64 }, edge: f64 };
        \\fn fix(v: *Axis) void { v.size = .{ .px = sum(v.*) }; }
        \\fn sum(a: Axis) f64 { return 0
    ;
    inline for (.{ Rule.most_uses, Rule.most_uses + 1 }, .{ "", "2:47 v.* -> v.size, v.size's tag, .px\n" }) |count, expected| {
        const uses: [count][9]u8 = @splat(" + a.edge".*);
        try expectAliases(start ++ @as(*const [count * 9]u8, @ptrCast(&uses)) ++ "; }", expected);
    }
}

/// A struct and its methods, for the tests of #582, on one line.
const pace_decl =
    \\const Pace = struct { speed: u32, ours: u64, fn at(pace: Pace) u64 { return pace.ours + pace.speed; } fn half(pace: Pace) u64 { return pace.ours / 2; } fn fast(pace: Pace) u64 { return pace.speed * 2; } fn one(_: Pace) u64 { _ = &shared; return 1; } fn live(pace: *const Pace) u64 { return pace.ours + pace.speed; } fn any(pace: anytype) u64 { return pace.ours + pace.speed; } };
    \\
;

test "a whole variable that held a value is not made afresh (#582)" {
    try expectAliases(pace_decl ++
        \\fn field(start: Pace, n: u32) void { var pace = start; pace = .{ .speed = n, .ours = pace.speed }; }
        \\fn passed(start: Pace, n: u32) void { var pace = start; pace = .{ .speed = n, .ours = Pace.at(pace) }; }
        \\fn method(start: Pace, n: u32) void { var pace = start; pace = .{ .speed = n, .ours = pace.at() }; }
        \\fn grouped(start: Pace, n: u32) void { var pace = start; (pace) = .{ .speed = n, .ours = (pace).at() }; }
        \\fn elsewhere(start: Pace, n: u32) void { var pace = start; pace = .{ .speed = n, .ours = other.at(pace) }; }
        \\fn untyped(n: u32) void { var pace = other.pace(); pace = .{ .speed = n, .ours = pace.speed }; }
        \\fn payload(start: ?Pace, n: u32) void { var pace = start; pace.? = .{ .speed = n, .ours = pace.?.speed }; }
        \\var shared: Pace = .{ .speed = 1, .ours = 1 };
        \\fn global(n: u32) void { shared = .{ .speed = n, .ours = shared.speed }; }
    ,
        \\2:86 pace.speed -> pace, pace.speed
        \\3:95 pace -> pace, pace.speed
        \\4:87 pace -> pace, pace.speed
        \\5:90 (pace) -> (pace), pace.speed
        \\6:99 pace -> pace, pace.speed
        \\7:82 pace.speed -> pace, pace.speed
        \\8:91 pace.?.speed -> pace.?, pace.speed
        \\10:58 shared.speed -> shared, shared.speed
        \\
    );
}

test "a method of the file that takes its receiver by value reads all of it (#582)" {
    try expectAliases(pace_decl ++
        \\const Size = union(enum) { auto, px: f64 };
        \\const Axis = struct { size: Size, edge: f64, fn height(a: Axis) f64 { return switch (a.size) { .auto => a.edge, .px => |h| h }; } };
        \\const Box = struct { pace: Pace, axis: Axis };
        \\fn inField(b: *Box, n: u32) void { b.pace = .{ .speed = n, .ours = b.pace.at() }; }
        \\fn holder(v: *Axis) void { v.size = .{ .px = v.height() }; }
        \\fn local(start: Axis) void { var v = start; v.size = .{ .px = v.height() }; }
        \\fn whole(p: *Pace, n: u32) void { p.* = .{ .speed = n, .ours = p.at() }; }
        \\fn argument(p: *Pace, n: u32) void { p.* = .{ .speed = n, .ours = Pace.at(p.*) }; }
    ,
        \\5:68 b.pace -> b.pace, b.pace.speed
        \\6:46 v -> v.size, v.size's tag, .px
        \\7:63 v -> v.size, v.size's tag, .px
        \\8:64 p -> p.*, p.speed
        \\9:75 p.* -> p.*, p.speed
        \\
    );
}

test "not reported: a variable made afresh, and a function that reads what is not stored yet (#582)" {
    try expectAliases(pace_decl ++
        \\const Box = struct { pace: Pace, edge: f64, fn wide(b: Box) u64 { return b.edge; } };
        \\const B = struct { arena: Arena, allocator: Allocator };
        \\fn old(start: Pace, n: u32) void { var pace = start; pace = .{ .speed = n, .ours = pace.half() + Pace.half(pace) }; }
        \\fn none(start: Pace, n: u32) void { var pace = start; pace = .{ .speed = n, .ours = pace.one() + Pace.one(pace) }; }
        \\fn oldInField(b: *Box, n: u32) void { b.pace = .{ .speed = n, .ours = b.pace.half() + Pace.half(b.pace) }; }
        \\fn beside(b: *Box, n: u32) void { b.pace = .{ .speed = n, .ours = b.wide() }; }
        \\fn stored(p: *Pace, n: u32) void { p.* = .{ .speed = n, .ours = p.fast() + Pace.fast(p.*) + p.speed }; }
        \\fn notYet(n: u32) void { var pace: Pace = undefined; pace = .{ .speed = n, .ours = pace.speed }; }
        \\fn arena(start: B, a: Allocator) void { var b = start; b = .{ .arena = .init(a), .allocator = b.arena.allocator() }; }
        \\fn pointer(start: Pace, n: u32) void { var pace = start; pace = .{ .speed = n, .ours = pace.live() + Pace.live(&pace) + pace.any() }; }
        \\fn sole(start: other.Pace) void { var pace = start; pace = .{ .speed = Pace.fast(pace) }; }
    , "");
}

test "a long target, and what is stored in it, are cut in their middle (#578)" {
    const name: [500]u8 = @splat('x');
    try expectAliases(
        "const S = union(enum) { a, b: u8 };\nfn f(v: *T) void { v." ++ name ++ " = S.a; v." ++ name ++ " = .{ .b = 1, .c = g(v.*) }; }",
        "2:1053 v.* -> v." ++ name[0..195] ++ " ... " ++ name[0..197] ++ ", v." ++ name[0..195] ++ " ... " ++ name[0..195] ++ ".b\n",
    );
}

test "an initializer in parentheses is written in place, as without them" {
    try expectAliases(
        \\fn swap(p: *P) void { p.* = (.{ .x = p.y, .y = p.x }); }
        \\fn double(p: *P) void { p.* = ((.{ .x = p.y, .y = p.x })); }
        \\fn nested(n: *N) void { n.* = .{ .a = (.{ .x = n.a.y, .y = n.a.x }), .b = n.b }; }
        \\fn pair(a: *u32, b: *u32) void { a.*, b.* = (.{ b.*, a.* }); }
        \\fn typed(p: *P) void { p.* = (P{ .x = p.y, .y = p.x }); }
        \\fn chain(self: *B, a: Allocator) void { self.* = (.{ .arena = .init(a), .allocator = self.arena.allocator() }); }
    ,
        \\1:48 p.x -> p.*, p.x
        \\2:51 p.x -> p.*, p.x
        \\3:60 n.a.x -> n.*, n.a.x
        \\4:54 a.* -> a.*, b.*, a.*
        \\
    );
}

test "Memory: a read finds what comparing it with everything stored finds (#465)" {
    const gpa = std.testing.allocator;
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    const arena = arena_state.allocator();
    const paths = try somePaths(arena);
    var random: std.Random.DefaultPrng = .init(465);
    var hits: usize = 0;
    for (0..2000) |_| {
        const stored, const memory = try someStored(arena, random.random(), paths);
        for (paths) |read| for ([_]Memory.Kind{ .slot, .header }) |kind| {
            const expected = for (stored, 0..) |what, i| {
                if (what == kind and switch (what) {
                    .slot => |slot| slot.hitBy(read),
                    .header => |h| h.hitBy(read),
                }) break memory.held.items[i].what;
            } else null;
            hits += @intFromBool(expected != null);
            try std.testing.expectEqualDeep(expected, memory.hitBy(read, kind));
        };
    }
    try std.testing.expect(hits > 1000);
}

/// Every path of `a` or `b` and up to three parts, with and without `.*`.
fn somePaths(arena: Allocator) ![]const Path {
    const parts = [_]Path.Part{ .{ .field = "x" }, .{ .field = "y" }, .{ .index = "0" } };
    var paths: std.ArrayList(Path) = .empty;
    for ([_][]const u8{ "a", "b" }) |root| try paths.append(arena, .{ .root = root, .parts = &.{} });
    var from: usize = 0;
    for (0..3) |_| {
        const end = paths.items.len;
        for (from..end) |i| for (parts) |part| {
            const longer = try paths.items[i].with(arena, part);
            try paths.append(arena, longer);
        };
        from = end;
    }
    for (0..paths.items.len) |i| {
        var path = paths.items[i];
        path.deref = true;
        try paths.append(arena, path);
    }
    return paths.items;
}

/// Four things an assignment to one or more of `paths` may store, in a
/// list and in a `Memory`.
fn someStored(arena: Allocator, random: std.Random, paths: []const Path) !struct { []const Stored, Memory } {
    const stored = try arena.alloc(Stored, 4);
    var memory: Memory = .{};
    for (stored) |*what| {
        const target = paths[random.uintLessThan(usize, paths.len)];
        var place = target;
        while (random.boolean()) place = try place.with(arena, if (random.boolean()) .{ .field = "x" } else .{ .index = "0" });
        what.* = if (random.boolean()) .{ .slot = .{ .path = place, .target = target } } else .{ .header = .{
            .place = place,
            .target = target,
            .field = if (random.boolean()) "x" else null,
            .others = random.boolean(),
            .declared = random.boolean(),
        } };
        try memory.add(arena, what.*);
    }
    return .{ stored, memory };
}
