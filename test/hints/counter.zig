const std = @import("std");

fn headingLevel(line: []const u8) usize {
    var level: u8 = 0;
    while (level < line.len and line[level] == '#') level += 1;
    return level;
}

// hint
//
// -    while (level < line.len and line[level] == '#') level += 1;
// +    while (level < std.math.maxInt(u8) and level < line.len and line[level] == '#') level += 1;
