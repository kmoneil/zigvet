// A whole struct variable that held a value, read back by its own
// initializer (#582): `pace.speed` is `speed` by then, not what it was.
// And a method that takes its receiver by value, which reads all of it.
const std = @import("std");

const Pace = struct {
    speed: u32,
    ours: u64,

    fn at(pace: Pace) u64 {
        return pace.ours + pace.speed;
    }

    fn half(pace: Pace) u64 {
        return pace.ours / 2;
    }
};

pub fn field(start: Pace, speed: u32) Pace {
    var pace = start;
    pace = .{ .speed = speed, .ours = pace.speed };
    return pace;
}

pub fn passed(start: Pace, speed: u32) Pace {
    var pace = start;
    pace = .{ .speed = speed, .ours = Pace.at(pace) };
    return pace;
}

pub fn method(start: Pace, speed: u32) Pace {
    var pace = start;
    pace = .{ .speed = speed, .ours = pace.at() };
    return pace;
}

var shared: Pace = .{ .speed = 1, .ours = 1 };

pub fn global(speed: u32) void {
    shared = .{ .speed = speed, .ours = shared.speed };
}

/// `at` reads `ours`, which is not stored yet: what `p.*` held is meant.
pub fn through(p: *Pace, speed: u32) void {
    p.* = .{ .speed = speed, .ours = p.at() };
}

const Size = union(enum) { auto, px: u64 };
const Axis = struct {
    size: Size = .auto,
    edge: u64 = 1,

    fn height(a: Axis) u64 {
        return switch (a.size) {
            .auto => a.edge,
            .px => |h| h,
        };
    }
};

pub fn fix(v: *Axis) void {
    v.size = .{ .px = v.height() };
}

// Not reported.

/// `half` reads only `ours`, which nothing has stored yet.
pub fn notStored(start: Pace, speed: u32) Pace {
    var pace = start;
    pace = .{ .speed = speed, .ours = pace.half() };
    return pace;
}

pub fn copied(start: Pace, speed: u32) Pace {
    var pace = start;
    const ours = pace.at();
    pace = .{ .speed = speed, .ours = ours };
    return pace;
}

/// A variable that held nothing is made here, and so may what a pointer
/// points to be.
pub fn made(speed: u32) Pace {
    var pace: Pace = undefined;
    pace = .{ .speed = speed, .ours = pace.speed };
    return pace;
}

pub fn init(p: *Pace, speed: u32) void {
    p.* = .{ .speed = speed, .ours = p.speed };
}

/// A method called on what was just stored is given its address.
const Buffer = struct { arena: std.heap.ArenaAllocator, allocator: std.mem.Allocator };

pub fn reset(start: Buffer, gpa: std.mem.Allocator) Buffer {
    var b = start;
    b = .{ .arena = .init(gpa), .allocator = b.arena.allocator() };
    return b;
}

comptime {
    _ = &field;
    _ = &passed;
    _ = &method;
    _ = &global;
    _ = &through;
    _ = &fix;
    _ = &notStored;
    _ = &copied;
    _ = &made;
    _ = &init;
    _ = &reset;
}

// error
//
// :21:39: error: pace.speed read here, but the initializer is written straight into pace and has already stored pace.speed
// :27:47: error: pace read here, but the initializer is written straight into pace and has already stored pace.speed
// :33:39: error: pace read here, but the initializer is written straight into pace and has already stored pace.speed
// :40:41: error: shared.speed read here, but the initializer is written straight into shared and has already stored shared.speed
// :45:38: error: p read here, but the initializer is written straight into p.* and has already stored p.speed
// :62:23: error: v read here, but the initializer is written straight into v.size and has already stored v.size's tag, .px
