const Vec2 = @Vector(2, f32);

pub fn sum(points: []const Vec2) f32 {
    const numbers: []const f32 = @ptrCast(points);
    var total: f32 = 0;
    for (numbers) |n| total += n;
    return total;
}

pub fn middle(a: Vec2, b: Vec2, c: Vec2) f32 {
    return sum(&.{ a, b, c }) / 6;
}

// hint
//
// -pub fn sum(points: []const Vec2) f32 {
// +pub fn sum(points: []const [2]f32) f32 {
