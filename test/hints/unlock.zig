const std = @import("std");

const Pool = struct {
    io: std.Io,
    gpa: std.mem.Allocator,
    mutex: std.Io.Mutex = .init,

    fn acquire(self: *Pool) !*u32 {
        try self.mutex.lock(self.io);
        const conn = try self.gpa.create(u32);
        self.mutex.unlock(self.io);
        return conn;
    }
};

// hint
//
// -        try self.mutex.lock(self.io);
// +        try self.mutex.lock(self.io);
// +        defer self.mutex.unlock(self.io);
//
// -        self.mutex.unlock(self.io);
