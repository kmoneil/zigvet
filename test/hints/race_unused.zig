const std = @import("std");

const Registry = struct { mutex: std.Io.Mutex = .init, hits: usize = 0 };

var registry: ?Registry = null;

fn started() bool {
    if (registry) |_| return true;
    return false;
}

// hint
//
// -    if (registry) |_| return true;
// +    if (registry) |*it| {
// +        _ = it;
// +        return true;
// +    }
