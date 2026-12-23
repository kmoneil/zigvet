const std = @import("std");

fn poll(io: std.Io) !void {
    while (true) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
}

// hint
//
// -        io.sleep(.fromMilliseconds(1), .awake) catch {};
// +        try io.sleep(.fromMilliseconds(1), .awake);
