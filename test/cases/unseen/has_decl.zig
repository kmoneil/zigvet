// `@hasDecl` sees only `pub` declarations, in its own file and inside the
// type itself (#394). Each `@hasDecl` of `neoSize` below is false, so every
// branch it guards takes `size`, and `all` returns 2.
const std = @import("std");

const Shape = struct {
    fn neoSize() u32 {
        return 2;
    }
    pub fn size() u32 {
        return 1;
    }

    fn own() bool {
        return @hasDecl(@This(), "neoSize");
    }
};

fn pick() u32 {
    return if (@hasDecl(Shape, "neoSize")) Shape.neoSize() else Shape.size();
}

fn Sized(comptime S: type) type {
    return struct {
        const value = if (@hasDecl(S, "neoSize")) S.neoSize() else S.size();
    };
}

pub fn all() u32 {
    return pick() + Sized(Shape).value + @intFromBool(Shape.own());
}

// Not reported: a pub declaration, one not declared at all, and a check
// that one is kept private.
const Round = struct {
    pub fn neoSize() u32 {
        return 3;
    }
    pub fn size() u32 {
        return 3;
    }
    fn secret() void {}
};

pub fn round() u32 {
    comptime std.debug.assert(!@hasDecl(Round, "secret"));
    const scale: u32 = if (@hasDecl(Round, "scale")) 2 else 1;
    return Sized(Round).value * scale;
}

comptime {
    _ = &all;
    _ = &round;
}

// error
//
// :15:16: error: `@hasDecl(@This(), "neoSize")` is always false: `neoSize` on line 7 is not `pub`, and `@hasDecl` sees only `pub` declarations, in its own file too, so what it guards never runs
// :20:16: error: `@hasDecl(Shape, "neoSize")` is always false: `neoSize` on line 7 is not `pub`, and `@hasDecl` sees only `pub` declarations, in its own file too, so what it guards never runs
// :30:21: error: `Sized(Shape)` makes `@hasDecl(S, "neoSize")` on line 25 always false: `neoSize` on line 7 is not `pub`, and `@hasDecl` sees only `pub` declarations, in its own file too, so what it guards never runs
