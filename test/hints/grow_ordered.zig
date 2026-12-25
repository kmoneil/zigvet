const std = @import("std");

/// Appends `blob`, and gives where it starts.
fn append(gpa: std.mem.Allocator, out: *std.ArrayList(u8), blob: []const u8) !usize {
    const at = out.items.len;
    try out.appendSlice(gpa, blob);
    return at;
}

fn note(gpa: std.mem.Allocator, out: *std.ArrayList(u8), blob: []const u8) !void {
    out.items[0] = @intCast(try append(gpa, out, blob));
}

// hint
//
// -    out.items[0] = @intCast(try append(gpa, out, blob));
// +    const value = try append(gpa, out, blob);
// +    out.items[0] = @intCast(value);
