pub fn trailing(line: []const u8) bool {
    var i = @min(line.len, 4);
    while (i < line.len) : (i += 1) if (line[i] != ' ') return true;
    return false;
}

// hint
//
// -    var i = @min(line.len, 4);
// +    var i: usize = @min(line.len, 4);
