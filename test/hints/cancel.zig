const std = @import("std");

fn worker(io: std.Io) void {
    while (true) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
}

// hint
//
// -        io.sleep(.fromMilliseconds(1), .awake) catch {};
// +        io.sleep(.fromMilliseconds(1), .awake) catch return;
