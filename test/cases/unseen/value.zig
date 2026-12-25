// `@hasDecl` of an `anytype` value's type, or of a type made of one a call
// further on, is as blind to a declaration that is not `pub` (#545): each
// value of a `Kerning` below is 3, where 1 was meant.
const std = @import("std");

const Kerning = struct {
    fn value(_: Kerning) i32 {
        return 3;
    }
    fn halves(_: Kerning) [2]i32 {
        return .{ 1, 2 };
    }
};

fn direct(src: anytype) i32 {
    return if (@hasDecl(@TypeOf(src), "halves")) src.halves()[0] else src.value();
}

fn splits(comptime Src: type) bool {
    return @hasDecl(Src, "halves");
}

fn through(src: anytype) i32 {
    return if (comptime splits(@TypeOf(src))) src.halves()[0] else src.value();
}

fn behind(src: anytype) i32 {
    return if (std.meta.hasMethod(@TypeOf(src), "halves")) src.halves()[0] else src.value();
}

test "none takes the halves" {
    const kerning: Kerning = .{};
    try std.testing.expectEqual(3, direct(Kerning{}));
    try std.testing.expectEqual(3, through(kerning));
    try std.testing.expectEqual(3, behind(&kerning));
    // The same again: said once for each name.
    try std.testing.expectEqual(3, direct(kerning));
}

// Not reported: a type that has no `halves`, which is what the check is
// for, one whose `halves` is `pub`, and a check of what is answered.
const Plain = struct {
    fn value(_: Plain) i32 {
        return 3;
    }
};

const Split = struct {
    pub fn halves(_: Split) [2]i32 {
        return .{ 1, 2 };
    }
};

test direct {
    try std.testing.expectEqual(3, direct(Plain{}));
    try std.testing.expectEqual(3, through(Plain{}));
    try std.testing.expect(splits(Split) and !splits(Plain));
    try std.testing.expect(!splits(Kerning));
}

// error
//
// :33:36: error: `direct(Kerning{})` makes `@hasDecl(@TypeOf(src), "halves")` on line 16 always false: `halves` on line 10 is not `pub`, and `@hasDecl` sees only `pub` declarations, in its own file too, so what it guards never runs
// :34:36: error: `through(kerning)` makes `@hasDecl(Src, "halves")` on line 20 always false: `halves` on line 10 is not `pub`, and `@hasDecl` sees only `pub` declarations, in its own file too, so what it guards never runs
// :35:36: error: `behind(&kerning)` makes `std.meta.hasMethod(@TypeOf(src), "halves")` on line 28 always false: `halves` on line 10 is not `pub`, and `std.meta.hasMethod` sees only `pub` declarations, in its own file too, so what it guards never runs
