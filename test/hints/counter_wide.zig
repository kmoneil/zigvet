fn headingLevel(line: []const u8) usize {
    var level: u8 = 0;
    while (level < line.len and line[level] == '#') level += 1;
    return level;
}

// hint, in other words
//
// -    var level: u8 = 0;
// +    var level: usize = 0;
