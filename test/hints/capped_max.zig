pub fn room(len: i64) i64 {
    return @max(len, 1) - 16;
}

// hint
//
// -    return @max(len, 1) - 16;
// +    return @as(i64, @max(len, 1)) - 16;
