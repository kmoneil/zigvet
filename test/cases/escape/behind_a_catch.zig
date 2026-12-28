// What a call returns part of, written behind a `catch`, a `try`, an `if`
// or a `switch` in its argument (#553): it is one of the things the
// argument can be, as it is in a `return` or a local's initializer.
const std = @import("std");

fn caught(n: u8) []const u8 {
    var buf: [9]u8 = undefined;
    return std.mem.trim(u8, std.fmt.bufPrint(&buf, " {d} ", .{n}) catch "", " ");
}

fn tried(n: u8) ![]const u8 {
    var buf: [9]u8 = undefined;
    return std.mem.trim(u8, try std.fmt.bufPrint(&buf, " {d} ", .{n}), " ");
}

fn own(n: u8) []const u8 {
    var buf: [9]u8 = undefined;
    return rest(std.fmt.bufPrint(&buf, " {d} ", .{n}) catch " ");
}

fn rest(s: []const u8) []const u8 {
    return s[1..];
}

fn switched(n: u8) []const u8 {
    var buf: [9]u8 = @splat(n);
    return std.mem.trim(u8, switch (n) {
        0 => "",
        else => buf[0..4],
    }, " ");
}

fn sliced(n: u8) ![]const u8 {
    var buf: [9]u8 = undefined;
    return (try std.fmt.bufPrint(&buf, " {d} ", .{n}))[1..];
}

// Not reported: the caller's buffer, what is only cut away, and a copy.
fn given(buf: []u8, n: u8) []const u8 {
    return std.mem.trim(u8, std.fmt.bufPrint(buf, " {d} ", .{n}) catch "", " ");
}
fn cut(text: []const u8, n: u8) []const u8 {
    var buf: [9]u8 = undefined;
    return std.mem.trim(u8, text, std.fmt.bufPrint(&buf, "{d}", .{n}) catch "");
}
fn copied(gpa: std.mem.Allocator, n: u8) ![]const u8 {
    var buf: [9]u8 = undefined;
    return gpa.dupe(u8, std.mem.trim(u8, try std.fmt.bufPrint(&buf, " {d} ", .{n}), " "));
}

comptime {
    _ = &caught;
    _ = &tried;
    _ = &own;
    _ = &switched;
    _ = &sliced;
    _ = &given;
    _ = &cut;
    _ = &copied;
}

// error
//
// :8:46: error: address of local 'buf' made here leaves caught through return
// :13:50: error: address of local 'buf' made here leaves tried through return
// :18:34: error: address of local 'buf' made here leaves own through return
// :29:17: error: slice of local 'buf' made here leaves switched through return
// :35:34: error: address of local 'buf' made here leaves sliced through return
