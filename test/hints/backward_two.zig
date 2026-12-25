/// How many times s turns from rising to falling.
pub fn peaks(s: []const u8) usize {
    if (s.len == 0) return 0;
    var n: usize = 0;
    for (2..s.len) |i| {
        if (s[i - 2] < s[i - 1] and s[i] < s[i - 1]) n += 1;
    }
    return n;
}

// hint
//
// -    if (s.len == 0) return 0;
// +    if (s.len < 2) return 0;
