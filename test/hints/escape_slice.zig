const Topic = struct { name: [4]u8 };

fn last(topics: []const Topic) u8 {
    var name: []const u8 = "";
    for (topics) |topic| {
        name = topic.name[0..];
    }
    return name[0];
}

// hint
//
// -    for (topics) |topic| {
// +    for (topics) |*topic| {
