const std = @import("std");

fn count(gpa: std.mem.Allocator, key: u32) !usize {
    var map: std.array_hash_map.Auto(u32, u32) = .empty;
    try map.put(gpa, key, 1);
    map.deinit(gpa);
    return map.count();
}

// hint
//
// -    try map.put(gpa, key, 1);
// -    map.deinit(gpa);
// +    defer map.deinit(gpa);
// +    try map.put(gpa, key, 1);
