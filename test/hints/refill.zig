const std = @import("std");

const Rows = struct {
    gpa: std.mem.Allocator,
    items: []u32 = &.{},

    fn deinit(self: *Rows) void {
        self.gpa.free(self.items);
    }

    fn restart(self: *Rows, n: usize) !void {
        self.gpa.free(self.items);
        self.items = try self.gpa.alloc(u32, n);
    }
};

// hint
//
// -        self.gpa.free(self.items);
// -        self.items = try self.gpa.alloc(u32, n);
// +        const new = try self.gpa.alloc(u32, n);
// +        self.gpa.free(self.items);
// +        self.items = new;
