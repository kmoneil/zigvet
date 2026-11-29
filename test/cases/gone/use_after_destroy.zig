// A value read through after a statement earlier in its block released it
// (#263). The memory is freed: Debug's allocator writes over it or unmaps
// it, and a release build reads whatever was put there since.
const std = @import("std");

const Stream = struct {
    gpa: std.mem.Allocator,
    id: u32,

    fn create(gpa: std.mem.Allocator, id: u32) !*Stream {
        const s = try gpa.create(Stream);
        s.* = .{ .gpa = gpa, .id = id };
        return s;
    }

    fn destroy(s: *Stream) void {
        s.gpa.destroy(s);
    }
};

fn close(gpa: std.mem.Allocator) !u32 {
    const s = try Stream.create(gpa, 3);
    s.destroy();
    return s.id;
}

// A std list's `deinit` sets it `undefined`, so the append after it works
// on undefined fields.
fn restart(gpa: std.mem.Allocator, first: u8) !usize {
    var list: std.ArrayList(u8) = .empty;
    try list.append(gpa, first);
    list.deinit(gpa);
    try list.append(gpa, first);
    return list.items.len;
}

// Not reported: read first, then released.
fn closeFixed(gpa: std.mem.Allocator) !u32 {
    const s = try Stream.create(gpa, 3);
    const id = s.id;
    s.destroy();
    return id;
}

// Not reported: the list emptied, not deinitialized.
fn restartFixed(gpa: std.mem.Allocator, first: u8) !usize {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.append(gpa, first);
    list.clearRetainingCapacity();
    try list.append(gpa, first);
    return list.items.len;
}

// Not reported: given something new before it is read.
fn renew(gpa: std.mem.Allocator, first: u8) !usize {
    var list: std.ArrayList(u8) = .empty;
    try list.append(gpa, first);
    list.deinit(gpa);
    list = .empty;
    return list.items.len;
}

comptime {
    _ = &close;
    _ = &restart;
    _ = &closeFixed;
    _ = &restartFixed;
    _ = &renew;
}

// error
//
// :24:12: error: `s.id` reads through `s` after `s.destroy()` on line 23 released it: Debug's allocator writes over freed memory or unmaps it, and a release build reads whatever was put there since
// :33:9: error: `list.append` reads through `list` after `list.deinit(gpa)` on line 32 released it: Debug's allocator writes over freed memory or unmaps it, and a release build reads whatever was put there since
