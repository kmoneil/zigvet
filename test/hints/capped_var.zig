pub fn sum(items: []const u32) u32 {
    var total: u32 = 0;
    var i = @min(4, items.len);
    while (i + 4 <= items.len) : (i += 4) total += items[i];
    return total;
}

// hint
//
// -    var i = @min(4, items.len);
// +    var i: usize = @min(4, items.len);
