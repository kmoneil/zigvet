// One release under two defers and written out by hand as well (#526): the
// place by hand is reported once, not once for each defer above it. `longest`
// has a defer in the loop and one around it, `greet` one pasted twice, and
// `count` an errdefer kept when the defer was added.
const std = @import("std");
const Allocator = std.mem.Allocator;

fn longest(gpa: Allocator, names: []const []const u8) !usize {
    const line = try gpa.alloc(u8, 16);
    defer gpa.free(line);
    var most: usize = 0;
    for (names) |name| {
        defer gpa.free(line);
        if (name.len > line.len) {
            gpa.free(line);
            return error.NameTooLong;
        }
        most = @max(most, name.len);
    }
    return most;
}

fn greet(gpa: Allocator, name: []const u8) !usize {
    const line = try std.mem.concat(gpa, u8, &.{ "hello ", name });
    defer gpa.free(line);
    defer gpa.free(line);
    const len = line.len;
    gpa.free(line);
    return len;
}

fn count(gpa: Allocator, names: []const []const u8) !usize {
    const line = try std.mem.join(gpa, ", ", names);
    errdefer gpa.free(line);
    defer gpa.free(line);
    if (names.len > 8) {
        gpa.free(line);
        return error.TooManyNames;
    }
    return line.len;
}

// Not reported: the later defer runs first and gives `line` something new,
// which is what the one above it then frees.
fn swap(gpa: Allocator, name: []const u8) !usize {
    var line = try gpa.dupe(u8, name);
    defer gpa.free(line);
    const next = try gpa.dupe(u8, "next");
    gpa.free(line);
    defer line = next;
    return next.len;
}

pub fn main() void {
    _ = &longest;
    _ = &greet;
    _ = &count;
    _ = &swap;
}

// error
//
// :15:13: error: `gpa.free(line)` here, and the defer above it does the same again when its block ends
// :28:5: error: `gpa.free(line)` here, and the defer above it does the same again when its block ends
// :37:9: error: `gpa.free(line)` here, and the errdefer above it does the same again if it returns error.TooManyNames
