const std = @import("std");

noinline fn indexOf(found: u16) u16 {
    std.debug.assert(found != 0);
    return found -| 1;
}

// hint, in other words
//
// -    return found -| 1;
// +    return found - 1;
