pub fn number(text: []const u8) error{TooBig}!usize {
    var n: usize = 0;
    for (text) |c| {
        if (c < '0' or c > '9') break;
        n = n * 10 + (c - '0');
    }
    return n;
}

// hint, in other words
//
// -        n = n * 10 + (c - '0');
// +        n = n * 10 + (c - '0');
// +        if (n > 4096) return error.TooBig;
