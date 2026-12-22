const std = @import("std");

const ConnectError = error{ Refused, TimedOut };

// Writes errs[i] for each address tried, and returns at the deadline: the
// slots after it are left as the caller made them (#435).
fn connectAny(errs: []ConnectError, passed_at: usize) ConnectError!u32 {
    for (errs, 0..) |*e, i| {
        if (i == passed_at) {
            e.* = error.TimedOut;
            return error.TimedOut;
        }
        e.* = error.Refused;
    }
    return errs[errs.len - 1];
}

// Every slot is read where the failure is handled, written or not: `{t}`
// of the ones the deadline left is `@errorName` of a value no error has.
pub fn connect(passed_at: usize) error{CannotConnect}!u32 {
    var errs: [3]ConnectError = undefined;
    return connectAny(&errs, passed_at) catch {
        for (errs) |e| std.log.warn("{t}", .{e});
        return error.CannotConnect;
    };
}

// Not reported: the array given a value where it is declared, and the
// failure handled without reading it.
pub fn valued(passed_at: usize) error{CannotConnect}!u32 {
    var errs: [3]ConnectError = @splat(error.Refused);
    return connectAny(&errs, passed_at) catch {
        for (errs) |e| std.log.warn("{t}", .{e});
        return error.CannotConnect;
    };
}

pub fn unread(passed_at: usize) error{CannotConnect}!u32 {
    var errs: [3]ConnectError = undefined;
    return connectAny(&errs, passed_at) catch return error.CannotConnect;
}

comptime {
    _ = &connect;
    _ = &valued;
    _ = &unread;
}

// error
//
// :23:14: error: `errs` is read here after `connectAny` failed: it was handed over undefined to be filled, and that function can return an error part way through the loop that fills it, so the slots it did not reach are still undefined
