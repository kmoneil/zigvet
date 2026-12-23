const Pair = struct { a: u32, b: u32 };

fn swap(p: *Pair) void {
    p.* = .{ .a = p.b, .b = p.a };
}

// hint
//
// -    p.* = .{ .a = p.b, .b = p.a };
// +    const old = p.*;
// +    p.* = .{ .a = old.b, .b = old.a };
