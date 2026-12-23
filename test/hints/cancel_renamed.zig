const std = @import("std");

fn nap(io: std.Io) !void {
    io.sleep(.fromMilliseconds(1), .awake) catch return error.Timeout;
}

// hint
//
// -    io.sleep(.fromMilliseconds(1), .awake) catch return error.Timeout;
// +    try io.sleep(.fromMilliseconds(1), .awake);
