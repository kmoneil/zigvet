const Size = union(enum) { auto, px: f64 };
const Axis = struct { size: Size = .auto, edge: f64 = 1 };

fn height(a: Axis) f64 {
    return switch (a.size) {
        .auto => 6 + a.edge,
        .px => |h| h,
    };
}

pub fn fix(v: *Axis) void {
    v.size = .{ .px = height(v.*) };
}

// hint
//
// -    v.size = .{ .px = height(v.*) };
// +    const px = height(v.*);
// +    v.size = .{ .px = px };
