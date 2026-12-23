const std = @import("std");

const Queue = struct {
    gpa: std.mem.Allocator,
    held: std.ArrayList([]u8) = .empty,
    sent: usize = 0,

    fn send(q: *Queue, m: []const u8) !void {
        if (m.len == 0) return error.Empty;
        q.sent += 1;
    }

    fn flush(q: *Queue) !void {
        for (q.held.items) |m| {
            try q.send(m);
            q.gpa.free(m);
        }
        q.held.clearRetainingCapacity();
    }
};

// hint
//
// -        for (q.held.items) |m| {
// -            try q.send(m);
// -            q.gpa.free(m);
// -        }
// -        q.held.clearRetainingCapacity();
// +        while (q.held.pop()) |m| {
// +            defer q.gpa.free(m);
// +            try q.send(m);
// +        }
