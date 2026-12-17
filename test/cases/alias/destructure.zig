// A destructuring assignment of an anonymous initializer takes its
// targets' addresses, then stores each element into its target before the
// next is evaluated, so a later element reads what an earlier one stored
// (#405).
const P = struct { x: u32, y: u32 };

// A column range mirrored for a right-to-left table: 0..1 of 4 gives
// { 2, 1 }, not { 2, 3 }.
fn mirror(first: usize, last: usize, n: usize) [2]usize {
    var lo = first;
    var hi = last;
    lo, hi = .{ n - 1 - hi, n - 1 - lo };
    return .{ lo, hi };
}
fn swap(a: *u8, b: *u8) void {
    a.*, b.* = .{ b.*, a.* };
}
fn fields(p: *P) void {
    p.x, p.y = .{ p.y, p.x };
}
fn rotate(a: *[3]u8) void {
    a[0], a[1], a[2] = .{ a[2], a[0], a[1] };
}
// `a[j]` is written with the old `j` and read with the new one.
fn index(a: *[3]u8, i: usize) void {
    var j = i;
    j, a[j] = .{ 2, a[j] };
}
// A nested anonymous initializer is written into its target a field at a
// time, as for `=`.
fn nested(p: *P, q: *P) void {
    p.*, q.* = .{ .{ .x = p.y, .y = p.x }, p.* };
}
fn declaredLater(b: *u8, c: u8) u8 {
    b.*, const t = .{ c, b.* };
    return t;
}

comptime {
    _ = &mirror;
    _ = &swap;
    _ = &fields;
    _ = &rotate;
    _ = &index;
    _ = &nested;
    _ = &declaredLater;
}

// error
//
// :12:37: error: lo read here, but the initializer is written straight into lo, hi and has already stored lo
// :16:24: error: a.* read here, but the initializer is written straight into a.*, b.* and has already stored a.*
// :19:24: error: p.x read here, but the initializer is written straight into p.x, p.y and has already stored p.x
// :22:33: error: a[0] read here, but the initializer is written straight into a[0], a[1], a[2] and has already stored a[0]
// :22:39: error: a[1] read here, but the initializer is written straight into a[0], a[1], a[2] and has already stored a[1]
// :27:23: error: j read here, but the initializer is written straight into j, a[j] and has already stored j
// :32:37: error: p.x read here, but the initializer is written straight into p.*, q.* and has already stored p.x
// :32:44: error: p.* read here, but the initializer is written straight into p.*, q.* and has already stored p.x
// :35:26: error: b.* read here, but the initializer is written straight into b.*, const t and has already stored b.*
