// What holds the place assigned to, handed on by value from its own
// initializer (#573): `v.size` has its tag before `height` is called, and
// the copy of `v.*` that `height` is given has it too, with no payload.
const std = @import("std");

const Size = union(enum) { auto, px: f64 };
const Axis = struct { size: Size = .auto, edge: f64 = 1, note: ?Note = null, pair: Note = .{} };
const Note = struct { n: u32 = 0, m: u32 = 0 };
const Box = struct { axis: Axis = .{}, far: *Axis };

noinline fn height(a: Axis) f64 {
    return switch (a.size) {
        .auto => 6 + a.edge,
        .px => |h| h,
    };
}

pub fn throughPointer(v: *Axis) void {
    v.size = .{ .px = height(v.*) };
}

pub fn local() Axis {
    var v: Axis = .{};
    v.size = .{ .px = height(v) };
    return v;
}

fn boxed(b: Box) f64 {
    return height(b.axis);
}

pub fn wider(b: *Box) void {
    b.axis.size = .{ .px = boxed(b.*) };
}

fn noted(a: Axis) u32 {
    return if (a.note == null) a.pair.n else 99;
}

/// Marked not null before `noted` is called.
pub fn optional(v: *Axis) void {
    v.note = .{ .n = noted(v.*) };
}

/// A struct's first element reads what was there, a later one does not.
pub fn later(v: *Axis) void {
    v.pair = .{ .n = 1, .m = noted(v.*) };
}

// Not reported.

pub fn first(v: *Axis) void {
    v.pair = .{ .n = noted(v.*), .m = 1 };
}

pub fn copied(v: *Axis) void {
    const h = height(v.*);
    v.size = .{ .px = h };
}

/// `doubled` reads the edge, and the size is not its business.
fn doubled(a: Axis) f64 {
    return a.edge * 2;
}

pub fn otherField(v: *Axis) void {
    v.size = .{ .px = doubled(v.*) };
}

/// The copy holds a pointer to the axis, not the axis.
fn edge(b: Box) f64 {
    return b.far.edge;
}

pub fn far(b: *Box) void {
    b.far.size = .{ .px = edge(b.*) };
}

/// Slicing an array takes its address and copies nothing.
const Filter = union(enum) { none, all: []const Filter };

pub fn nested(deep: *[4]Filter) void {
    var filters: [4]Filter = @splat(.none);
    var i: usize = filters.len - 1;
    while (i > 0) : (i -= 1) filters[i - 1] = .{ .all = filters[i .. i + 1] };
    deep.* = filters;
}

comptime {
    _ = &throughPointer;
    _ = &local;
    _ = &wider;
    _ = &optional;
    _ = &later;
    _ = &first;
    _ = &copied;
    _ = &otherField;
    _ = &far;
    _ = &nested;
}

// error
//
// :19:30: error: v.* read here, but the initializer is written straight into v.size and has already stored v.size's tag, .px
// :24:30: error: v read here, but the initializer is written straight into v.size and has already stored v.size's tag, .px
// :33:34: error: b.* read here, but the initializer is written straight into b.axis.size and has already stored b.axis.size's tag, .px
// :42:28: error: v.* read here, but the initializer is written straight into v.note and has already stored v.note as not null
// :47:36: error: v.* read here, but the initializer is written straight into v.pair and has already stored v.pair.n
