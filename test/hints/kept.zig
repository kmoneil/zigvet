const std = @import("std");

const Job = struct {
    buf: []u8,

    fn init(gpa: std.mem.Allocator) !Job {
        return .{ .buf = try gpa.alloc(u8, 8) };
    }
    fn deinit(job: *Job, gpa: std.mem.Allocator) void {
        gpa.free(job.buf);
    }
    fn run(job: *Job) !void {
        if (job.buf[0] == 0) return error.Empty;
    }
};

const Runner = struct {
    gpa: std.mem.Allocator,
    job: ?Job = null,

    fn deinit(self: *Runner) void {
        if (self.job) |*job| job.deinit(self.gpa);
    }

    fn start(self: *Runner) !void {
        self.job = try .init(self.gpa);
        const job = &self.job.?;
        errdefer job.deinit(self.gpa);
        try job.run();
    }
};

// hint
//
// -        errdefer job.deinit(self.gpa);
// +        errdefer {
// +            job.deinit(self.gpa);
// +            self.job = null;
// +        }
