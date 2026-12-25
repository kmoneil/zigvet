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
// -    var n: usize = 0;
// +    if (s.len == 0) return 0;
// +    var n: usize = 0;
