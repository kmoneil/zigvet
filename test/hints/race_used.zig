const std = @import("std");

const Registry = struct { mutex: std.Io.Mutex = .init, hits: usize = 0 };

var registry: ?Registry = null;

fn started() bool {
    if (registry) |r| return r.hits > 0;
    return false;
}

// hint
//
// -    if (registry) |r| return r.hits > 0;
// +    if (registry) |*r| return r.hits > 0;
