const std = @import("std");

const Queue = struct {
    ready: std.Io.Event = .unset,
    items: usize = 0,

    fn any(q: *Queue, io: std.Io) !bool {
        q.ready.waitTimeout(io, .none) catch return false;
        return q.items > 0;
    }
};

// hint
//
// -        q.ready.waitTimeout(io, .none) catch return false;
// +        q.ready.waitTimeout(io, .none) catch |err| switch (err) { error.Canceled => |e| return e, else => return false };
