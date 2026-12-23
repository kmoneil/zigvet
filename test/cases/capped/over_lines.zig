// Code written over several lines is quoted on one (#507).

pub fn sized(small: u8, other: u8) usize {
    return @min(
        small, // the caller's
        200,
    ) * 4 + other;
}

comptime {
    _ = &sized;
}

// error
//
// :4:12: error: `@min(small, 200) * 4` is computed in u8, the narrowest type that holds the 200 `@min(small, 200)` can return, and overflows when the call returns 64 or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
