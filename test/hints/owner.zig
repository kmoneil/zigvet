const std = @import("std");

const Store = struct {
    gpa: std.mem.Allocator,
    kept: std.ArrayList([]u8) = .empty,

    /// Takes `bytes`, even when it fails.
    fn keep(self: *Store, bytes: []u8) !void {
        errdefer self.gpa.free(bytes);
        try self.kept.append(self.gpa, bytes);
    }

    fn save(self: *Store, text: []const u8) !void {
        const bytes = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(bytes);
        try self.keep(bytes);
    }
};

// hint
//
// -        const bytes = try self.gpa.dupe(u8, text);
// -        errdefer self.gpa.free(bytes);
// +        const bytes = try self.gpa.dupe(u8, text);
// +
