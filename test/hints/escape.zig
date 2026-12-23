fn pair(a: u8, b: u8) []const u8 {
    const both = [_]u8{ a, b };
    return &both;
}

// hint
//
// -fn pair(a: u8, b: u8) []const u8 {
// +fn pair(a: u8, b: u8) [2]u8 {
//
// -    return &both;
// +    return both;
