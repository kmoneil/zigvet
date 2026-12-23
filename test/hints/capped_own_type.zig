pub fn sized(small: u8, other: u8) usize {
    return @min(small, 200) * 4 + other;
}

// hint
//
// -    return @min(small, 200) * 4 + other;
// +    return @as(u16, @min(small, 200)) * 4 + other;
