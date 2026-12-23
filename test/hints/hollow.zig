const std = @import("std");

fn copySlice(a: std.mem.Allocator, src: *const []const u8, dst: *[]const u8) !void {
    dst.* = try a.dupe(u8, src.*);
}

fn copyOptional(a: std.mem.Allocator, src: *const ?[]const u8, dst: *?[]const u8) !void {
    if (src.*) |*payload| {
        dst.* = @as([]const u8, undefined);
        try copySlice(a, payload, &dst.*.?);
    } else dst.* = null;
}

// hint
//
// -        dst.* = @as([]const u8, undefined);
// +        dst.* = payload.*;
