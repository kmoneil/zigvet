const std = @import("std");

const Kerning = struct {
    fn value(_: Kerning) i32 {
        return 3;
    }
    fn halves(_: Kerning) [2]i32 {
        return .{ 1, 2 };
    }
};

fn left(src: anytype) i32 {
    return if (std.meta.hasFn(@TypeOf(src), "halves")) src.halves()[0] else src.value();
}

pub fn kern() i32 {
    return left(Kerning{});
}

// hint
//
// -    fn halves(_: Kerning) [2]i32 {
// +    pub fn halves(_: Kerning) [2]i32 {
