/// How many times s changes from one item to the next.
pub fn changes(s: []const u8) usize {
    var n: usize = 0;
    for (1..s.len) |i| {
        if (s[i] != s[i - 1]) n += 1;
    }
    return n;
}

// hint
//
// -    for (1..s.len) |i| {
// +    for (1..@max(1, s.len)) |i| {
