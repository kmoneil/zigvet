const std = @import("std");

const Set = struct {
    map: std.AutoHashMapUnmanaged(u32, void) = .empty,
    count: u32 = 0,

    fn add(s: *Set, gpa: std.mem.Allocator, k: u32) !void {
        if (s.map.capacity() <= s.count) try s.map.ensureTotalCapacity(gpa, 2 * s.count + 16);
        s.count += 1;
        s.map.putAssumeCapacity(k, {});
    }
};

// hint
//
// -        if (s.map.capacity() <= s.count) try s.map.ensureTotalCapacity(gpa, 2 * s.count + 16);
// +        try s.map.ensureUnusedCapacity(gpa, 1);
