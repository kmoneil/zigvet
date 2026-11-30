// std's containers by the names Zig 0.17 gives them in their namespace
// (#300), which `zigdep --fix` rewrites the old ones to: their `deinit`
// ends with `self.* = undefined`, as under the old names, so a read after
// it reads freed memory.
const std = @import("std");

fn count(gpa: std.mem.Allocator, key: u32) !usize {
    var map: std.array_hash_map.Auto(u32, u32) = .empty;
    try map.put(gpa, key, 1);
    map.deinit(gpa);
    return map.count();
}

fn lookup(gpa: std.mem.Allocator, names: *std.array_hash_map.String(u32)) ?u32 {
    names.deinit(gpa);
    return names.get("a");
}

fn length(gpa: std.mem.Allocator, first: u8) !usize {
    var list: std.array_list.Aligned(u8, null) = .empty;
    try list.append(gpa, first);
    list.deinit(gpa);
    return list.items.len;
}

// Not reported: a managed list, whose `deinit` takes it by value and
// leaves its fields as they were.
fn managed(gpa: std.mem.Allocator) !usize {
    var list: std.array_list.Managed(u8) = .init(gpa);
    try list.append(1);
    list.deinit();
    return list.items.len;
}

comptime {
    _ = &count;
    _ = &lookup;
    _ = &length;
    _ = &managed;
}

// error
//
// :11:12: error: `map.count` reads through `map` after `map.deinit(gpa)` on line 10 released it: Debug's allocator writes over freed memory or unmaps it, and a release build reads whatever was put there since
// :16:12: error: `names.get` reads through `names` after `names.deinit(gpa)` on line 15 released it: Debug's allocator writes over freed memory or unmaps it, and a release build reads whatever was put there since
// :23:12: error: `list.items` reads through `list` after `list.deinit(gpa)` on line 22 released it: Debug's allocator writes over freed memory or unmaps it, and a release build reads whatever was put there since
