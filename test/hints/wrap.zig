const std = @import("std");

fn take(src: []const u8, off: *usize, n: u32) ?[]const u8 {
    const end = off.* + n;
    if (end < off.* or end > src.len) return null;
    const s = src[off.*..end];
    off.* = end;
    return s;
}

// hint
//
// -    const end = off.* + n;
// -    if (end < off.* or end > src.len) return null;
// +    const end = std.math.add(usize, off.*, n) catch return null;
// +    if (end > src.len) return null;
