const std = @import("std");

const Registry = struct { mutex: std.Io.Mutex = .init, hits: usize = 0 };

var registry: ?Registry = null;

fn started() bool {
    return registry != null;
}

// hint
//
// -    return registry != null;
// +    if (registry) |*it| {
// +        _ = it;
// +        return true;
// +    }
// +    return false;
