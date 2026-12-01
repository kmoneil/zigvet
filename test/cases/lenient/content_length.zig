// A Content-Length read with `parseInt`, which takes `+5`, `0_5` and `-0`
// as well as digits (#312). RFC 9110 has Content-Length as 1*DIGIT, and
// RFC 9112 makes a recipient refuse any other: a proxy in front that
// reads the same bytes otherwise frames a different message.
const std = @import("std");

/// The issue's own: a function named for it.
pub fn contentLength(value: []const u8) ?u64 {
    return std.fmt.parseInt(u64, value, 10) catch null;
}

pub const Head = struct {
    content_length: ?u64 = null,
    content_type: ?[]const u8 = null,
};

/// std.http.Server's shape: a header name compared, then its value read.
pub fn parseHeader(head: *Head, name: []const u8, value: []const u8) error{InvalidContentLength}!void {
    if (std.ascii.eqlIgnoreCase(name, "content-type")) {
        head.content_type = value;
    } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
        head.content_length = std.fmt.parseInt(u64, value, 10) catch return error.InvalidContentLength;
    }
}

pub const Response = struct {
    fields: []const [2][]const u8,

    pub fn header(r: Response, name: []const u8) ?[]const u8 {
        for (r.fields) |f| if (std.ascii.eqlIgnoreCase(f[0], name)) return f[1];
        return null;
    }
};

/// The header asked for by name.
pub fn bodyLength(r: Response) !usize {
    return std.fmt.parseUnsigned(usize, r.header("Content-Length") orelse return 0, 10);
}

/// Stored in a field named for it.
pub fn framing(r: Response) !Head {
    const text = r.header("x-length") orelse "0";
    return .{ .content_length = try std.fmt.parseInt(u64, text, 10) };
}

// Not reported.

/// Digits checked first.
pub fn checked(value: []const u8) error{Invalid}!u64 {
    if (value.len == 0) return error.Invalid;
    for (value) |c| if (!std.ascii.isDigit(c)) return error.Invalid;
    return std.fmt.parseInt(u64, value, 10) catch error.Invalid;
}

/// Checked with findNone.
pub fn checkedNone(r: Response) ?u64 {
    const v = r.header("content-length") orelse return null;
    if (v.len == 0 or std.mem.findNone(u8, v, "0123456789") != null) return null;
    return std.fmt.parseInt(u64, v, 10) catch null;
}

/// Checked by a helper whose name says so.
fn allDigits(s: []const u8) bool {
    for (s) |c| if (c < '0' or c > '9') return false;
    return s.len > 0;
}

pub fn contentLengthChecked(value: []const u8) ?u64 {
    if (!allDigits(value)) return null;
    return std.fmt.parseInt(u64, value, 10) catch null;
}

/// Another header.
pub fn maxForwards(r: Response) !u32 {
    return std.fmt.parseInt(u32, r.header("Max-Forwards") orelse "0", 10);
}

/// The else branch of a Content-Length test is another header's.
pub fn other(name: []const u8, value: []const u8) !u64 {
    if (std.ascii.eqlIgnoreCase(name, "content-length")) return 0;
    return std.fmt.parseInt(u64, value, 10);
}

test "a test's own parse" {
    const r: Response = .{ .fields = &.{.{ "content-length", "5" }} };
    try std.testing.expectEqual(5, try std.fmt.parseInt(u64, r.header("content-length").?, 10));
}

comptime {
    _ = &contentLength;
    _ = &parseHeader;
    _ = &bodyLength;
    _ = &framing;
    _ = &checked;
    _ = &checkedNone;
    _ = &contentLengthChecked;
    _ = &maxForwards;
    _ = &other;
}

// error
//
// :9:12: error: `std.fmt.parseInt` reads `value`, a Content-Length, and takes `+5`, `0_5` and `-0` as well as digits, where it is digits alone (RFC 9110): a reader that refuses them or reads them otherwise, a proxy in front of an HTTP server, frames the same bytes as another message
// :22:31: error: `std.fmt.parseInt` reads `value`, a Content-Length, and takes `+5`, `0_5` and `-0` as well as digits, where it is digits alone (RFC 9110): a reader that refuses them or reads them otherwise, a proxy in front of an HTTP server, frames the same bytes as another message
// :37:12: error: `std.fmt.parseUnsigned` reads `r.header("Content-Length") orelse return 0`, a Content-Length, and takes `+5`, `0_5` and `-0` as well as digits, where it is digits alone (RFC 9110): a reader that refuses them or reads them otherwise, a proxy in front of an HTTP server, frames the same bytes as another message
// :43:37: error: `std.fmt.parseInt` reads `text`, a Content-Length, and takes `+5`, `0_5` and `-0` as well as digits, where it is digits alone (RFC 9110): a reader that refuses them or reads them otherwise, a proxy in front of an HTTP server, frames the same bytes as another message
