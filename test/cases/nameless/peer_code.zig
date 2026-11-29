// An enum left open with `_` holds a code a peer sends that it has no name
// for, and `@tagName` of that code panics with `invalid enum value` (#259).
// `{t}` is `@tagName`.
const std = @import("std");

const Code = enum(u8) { ok = 0, cancel = 8, _ };

fn describe(buf: []u8, code: Code) []const u8 {
    return std.fmt.bufPrint(buf, "code {t}", .{code}) catch "";
}

fn name(code: Code) []const u8 {
    return @tagName(code);
}

// Not reported: named with `std.enums.tagName`, which is null for a value
// with no name, or printed with `{any}`.
fn describeFixed(buf: []u8, code: Code) []const u8 {
    const tag = std.enums.tagName(Code, code) orelse "unknown";
    return std.fmt.bufPrint(buf, "code {s} {any}", .{ tag, code }) catch "";
}

// Not reported: the unnamed values switched aside first.
fn nameFixed(code: Code) []const u8 {
    return switch (code) {
        _ => "unknown",
        else => @tagName(code),
    };
}

// Not reported: an exhaustive enum names every value it can hold.
const Shut = enum(u8) { ok, cancel };

fn shutName(s: Shut) []const u8 {
    return @tagName(s);
}

comptime {
    _ = &describe;
    _ = &name;
    _ = &describeFixed;
    _ = &nameFixed;
    _ = &shutName;
}

// error
//
// :9:48: error: `{t}` prints `code` with `@tagName`, and `Code` is an enum left open with `_`: a value it has no name for, which the `_` is there to hold, panics with `invalid enum value` in Debug and ReleaseSafe, and is undefined behavior in ReleaseFast
// :13:12: error: `@tagName(code)` on `Code`, an enum left open with `_`: a value it has no name for, which the `_` is there to hold, panics with `invalid enum value` in Debug and ReleaseSafe, and is undefined behavior in ReleaseFast
