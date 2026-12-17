// An anonymous initializer in parentheses is written straight into the
// place too, an element at a time (#407).
const P = struct { x: u32, y: u32 };
const N = struct { a: P, b: u32 };

fn swap(p: *P) void {
    p.* = (.{ .x = p.y, .y = p.x });
}
fn nested(n: *N) void {
    n.* = .{ .a = (.{ .x = n.a.y, .y = n.a.x }), .b = n.b };
}
fn swapPair(a: *u32, b: *u32) void {
    a.*, b.* = (.{ b.*, a.* });
}
// A typed initializer is built aside, in parentheses or not.
fn typed(p: *P) void {
    p.* = (P{ .x = p.y, .y = p.x });
}

comptime {
    _ = &swap;
    _ = &nested;
    _ = &swapPair;
    _ = &typed;
}

// error
//
// :7:30: error: p.x read here, but the initializer is written straight into p.* and has already stored p.x
// :10:40: error: n.a.x read here, but the initializer is written straight into n.* and has already stored n.a.x
// :13:25: error: a.* read here, but the initializer is written straight into a.*, b.* and has already stored a.*
