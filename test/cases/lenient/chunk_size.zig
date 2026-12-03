// A chunk size read with `parseInt` in base 16, which takes `+5`, `0_5` and
// `-0` as well as hex digits (#332). RFC 9112 has a chunk size as
// 1*HEXDIG: a proxy in front that reads the same bytes otherwise frames a
// different body.
const std = @import("std");

/// The issue's own: a function named for it.
pub fn chunkSize(body: []const u8) !usize {
    const line_end = std.mem.findScalar(u8, body, '\r') orelse return error.Incomplete;
    return std.fmt.parseInt(usize, body[0..line_end], 16);
}

pub const Response = struct {
    fields: []const [2][]const u8,

    pub fn header(r: Response, name: []const u8) ?[]const u8 {
        for (r.fields) |f| if (std.ascii.eqlIgnoreCase(f[0], name)) return f[1];
        return null;
    }
};

/// Read inside a test for Transfer-Encoding.
pub fn chunkedBody(res: Response, lines: *std.mem.SplitIterator(u8, .sequence)) !usize {
    var total: usize = 0;
    if (res.header("transfer-encoding")) |_| {
        while (lines.next()) |line| {
            const n = try std.fmt.parseInt(usize, line, 16);
            if (n == 0) break;
            total += n;
            _ = lines.next();
        }
    }
    return total;
}

/// Stored in a name that says it.
pub fn next(line: []const u8) !usize {
    const chunk_size = try std.fmt.parseInt(usize, line, 16);
    return chunk_size;
}

// Not reported.

/// Hex digits checked first.
pub fn chunkSizeChecked(line: []const u8) error{Invalid}!usize {
    if (line.len == 0) return error.Invalid;
    for (line) |c| if (!std.ascii.isHex(c)) return error.Invalid;
    return std.fmt.parseInt(usize, line, 16) catch error.Invalid;
}

/// Checked with findNone and a set of hex digits.
pub fn chunkLength(line: []const u8) error{Invalid}!usize {
    if (line.len == 0 or std.mem.findNone(u8, line, "0123456789abcdefABCDEF") != null) return error.Invalid;
    return std.fmt.parseInt(usize, line, 16) catch error.Invalid;
}

/// Base 10 is not a chunk size's.
pub fn count(line: []const u8) !usize {
    const chunk_size = try std.fmt.parseInt(usize, line, 10);
    return chunk_size;
}

/// The else branch of a Transfer-Encoding test is not a chunked body.
pub fn other(res: Response, line: []const u8) !usize {
    if (res.header("transfer-encoding")) |_| return 0;
    return std.fmt.parseInt(usize, line, 16);
}

test "a sign and a separator are taken" {
    try std.testing.expectEqual(@as(usize, 5), try chunkSize("+5\r\nhello\r\n"));
    try std.testing.expectEqual(@as(usize, 5), try chunkSize("0_5\r\nhello\r\n"));
}

comptime {
    _ = &chunkSize;
    _ = &chunkedBody;
    _ = &next;
    _ = &chunkSizeChecked;
    _ = &chunkLength;
    _ = &count;
    _ = &other;
}

// error
//
// :10:12: error: `std.fmt.parseInt` reads `body[0..line_end]`, a chunk size, and takes `+5`, `0_5` and `-0` as well as hex digits, where it is hex digits alone (RFC 9112): a reader that refuses them or reads them otherwise, a proxy in front of an HTTP server, frames the same bytes as another message
// :27:27: error: `std.fmt.parseInt` reads `line`, a chunk size, and takes `+5`, `0_5` and `-0` as well as hex digits, where it is hex digits alone (RFC 9112): a reader that refuses them or reads them otherwise, a proxy in front of an HTTP server, frames the same bytes as another message
// :38:28: error: `std.fmt.parseInt` reads `line`, a chunk size, and takes `+5`, `0_5` and `-0` as well as hex digits, where it is hex digits alone (RFC 9112): a reader that refuses them or reads them otherwise, a proxy in front of an HTTP server, frames the same bytes as another message
