// Destructuring assignments that read nothing an earlier element stored
// (#405).
const P = struct { x: u32, y: u32 };

fn pair(a: u8, b: u8) [2]u8 {
    return .{ a, b };
}
fn sum(p: *const P) u32 {
    return p.x + p.y;
}

// Each element reads only the target it is about to store.
fn ownTarget(lo: *u32, hi: *u32) void {
    lo.*, hi.* = .{ lo.* + 1, hi.* + 1 };
}
// A typed initializer, a vector or a call is built aside, then stored.
fn typed(a: *u8, b: *u8) void {
    a.*, b.* = [2]u8{ b.*, a.* };
}
fn inferred(a: *u8, b: *u8) void {
    a.*, b.* = [_]u8{ b.*, a.* };
}
fn vector(a: *u8, b: *u8) void {
    a.*, b.* = @Vector(2, u8){ b.*, a.* };
}
fn call(a: *u8, b: *u8) void {
    a.*, b.* = pair(b.*, a.*);
}
// The pointer a target is reached through, and what is shorter than a
// target, which may be such a pointer.
fn pointer(a: *u8, b: **u8) void {
    a.*, b.* = .{ 1, a };
}
fn shorter(p: *P, n: *u32) void {
    p.x, n.* = .{ 1, sum(p) };
}
// An index that is not the same could be either.
fn unknownIndex(a: *[2]u8, i: usize) void {
    a[0], a[1] = .{ 5, a[i] };
}
// A target stored with what it holds reads the same.
fn sameValue(a: *u8, b: *u8) void {
    a.*, b.* = .{ a.*, a.* };
}
// A target declared here is not in scope in the initializer.
fn declared(x: u8, y: u8) [2]u8 {
    const a, const b = .{ y, x };
    return .{ a, b };
}
fn declaredFirst(b: *u8, c: u8) u8 {
    const t, b.* = .{ b.*, c };
    return t;
}

comptime {
    _ = &ownTarget;
    _ = &typed;
    _ = &inferred;
    _ = &vector;
    _ = &call;
    _ = &pointer;
    _ = &shorter;
    _ = &unknownIndex;
    _ = &sameValue;
    _ = &declared;
    _ = &declaredFirst;
}

// compile
