// A Content-Length read where its name was found: the text is not the
// header's value but a slice of the head, bounded by the name's place and
// its length (#332). `parseInt` takes `+5`, `0_5` and `-0` there too.
const std = @import("std");

/// The issue's own: the name kept in a local, its place found, the value
/// sliced after it.
pub fn bodyLength(head: []const u8) !?usize {
    const cl = "Content-Length: ";
    const at = std.mem.find(u8, head, cl) orelse return null;
    const end = std.mem.findScalarPos(u8, head, at, '\r') orelse return error.Incomplete;
    return try std.fmt.parseInt(usize, head[at + cl.len .. end], 10);
}

/// A line tested for the name as a head writes it, then read after it.
pub fn lineLength(line: []const u8) !?u64 {
    if (std.ascii.startsWithIgnoreCase(line, "content-length:")) {
        return try std.fmt.parseInt(u64, std.mem.trim(u8, line["content-length:".len..], " "), 10);
    }
    return null;
}

// Not reported.

/// Another header found the same way.
pub fn maxForwards(head: []const u8) !?u32 {
    const mf = "Max-Forwards: ";
    const at = std.mem.find(u8, head, mf) orelse return null;
    const end = std.mem.findScalarPos(u8, head, at, '\r') orelse return error.Incomplete;
    return try std.fmt.parseInt(u32, head[at + mf.len .. end], 10);
}

/// Digits checked first.
pub fn bodyLengthChecked(head: []const u8) !?usize {
    const cl = "Content-Length: ";
    const at = std.mem.find(u8, head, cl) orelse return null;
    const end = std.mem.findScalarPos(u8, head, at, '\r') orelse return error.Incomplete;
    const value = head[at + cl.len .. end];
    if (value.len == 0) return error.Invalid;
    for (value) |c| if (!std.ascii.isDigit(c)) return error.Invalid;
    return try std.fmt.parseInt(usize, value, 10);
}

test "a sign and a separator are taken" {
    try std.testing.expectEqual(@as(?usize, 5), try bodyLength("POST / HTTP/1.1\r\nContent-Length: +5\r\n\r\n"));
    try std.testing.expectEqual(@as(?usize, 5), try bodyLength("POST / HTTP/1.1\r\nContent-Length: 0_5\r\n\r\n"));
}

comptime {
    _ = &bodyLength;
    _ = &lineLength;
    _ = &maxForwards;
    _ = &bodyLengthChecked;
}

// error
//
// :12:16: error: `std.fmt.parseInt` reads `head[at + cl.len .. end]`, a Content-Length, and takes `+5`, `0_5` and `-0` as well as digits, where it is digits alone (RFC 9110): a reader that refuses them or reads them otherwise, a proxy in front of an HTTP server, frames the same bytes as another message
// :18:20: error: `std.fmt.parseInt` reads `std.mem.trim(u8, line["content-length:".len..], " ")`, a Content-Length, and takes `+5`, `0_5` and `-0` as well as digits, where it is digits alone (RFC 9110): a reader that refuses them or reads them otherwise, a proxy in front of an HTTP server, frames the same bytes as another message
