const std = @import("std");

const Pending = struct { start: usize, buf: []u8 };

const Editor = struct {
    gpa: std.mem.Allocator,
    pending: ?Pending = null,

    fn deinit(self: *Editor) void {
        if (self.pending) |p| self.gpa.free(p.buf);
    }

    fn begin(self: *Editor, n: usize) !void {
        self.pending = .{ .start = n, .buf = try self.gpa.alloc(u8, n) };
    }
};

// hint
//
// -        self.pending = .{ .start = n, .buf = try self.gpa.alloc(u8, n) };
// +        self.pending = Pending{ .start = n, .buf = try self.gpa.alloc(u8, n) };
