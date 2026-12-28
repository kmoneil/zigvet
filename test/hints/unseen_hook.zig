const std = @import("std");

const Secret = struct {
    text: []const u8,

    fn jsonStringify(_: Secret, jws: anytype) !void {
        try jws.write("***");
    }
};

fn write(w: *std.Io.Writer) !void {
    try std.json.Stringify.value(Secret{ .text = "hunter2" }, .{}, w);
}

comptime {
    _ = &write;
}

// hint
//
// -    fn jsonStringify(_: Secret, jws: anytype) !void {
// +    pub fn jsonStringify(_: Secret, jws: anytype) !void {
