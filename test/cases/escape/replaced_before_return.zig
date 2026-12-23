const std = @import("std");
const Allocator = std.mem.Allocator;

/// `s` is the copy by the time it is returned (#477).
fn label(gpa: Allocator, n: u32) ![]const u8 {
    var buf: [16]u8 = undefined;
    var s: []const u8 = try std.fmt.bufPrint(&buf, "{d}", .{n});
    if (n == 0) s = "none";
    s = try gpa.dupe(u8, s);
    return s;
}

/// Returned before the store.
fn early(n: u32) usize {
    const S = struct {
        fn name(k: u32) []const u8 {
            var buf: [16]u8 = undefined;
            var s: []const u8 = "none";
            if (k == 0) return s;
            s = std.fmt.bufPrint(&buf, "{d}", .{k}) catch return "";
            return if (s.len > 3) "long" else "short";
        }
    };
    return S.name(n).len;
}

/// Copied on one path only.
fn sometimes(gpa: Allocator, n: u32) ![]const u8 {
    var buf: [16]u8 = undefined;
    var s: []const u8 = try std.fmt.bufPrint(&buf, "{d}", .{n});
    if (n > 9) s = try gpa.dupe(u8, s);
    return s;
}

/// The next turn returns what this one stores.
fn nextTurn(n: u32) []const u8 {
    var buf: [16]u8 = undefined;
    var s: []const u8 = "none";
    var i: u32 = 0;
    while (true) : (i += 1) {
        if (i > n) return s;
        s = std.fmt.bufPrint(&buf, "{d}", .{i}) catch return "";
    }
}

test {
    const gpa = std.testing.allocator;
    const s = try label(gpa, 7);
    defer gpa.free(s);
    try std.testing.expectEqualStrings("7", s);
    _ = early(1);
    _ = &sometimes;
    _ = &nextTurn;
}

// error
//
// :30:46: error: address of local 'buf' made here leaves sometimes through return
// :42:30: error: address of local 'buf' made here leaves nextTurn through return
