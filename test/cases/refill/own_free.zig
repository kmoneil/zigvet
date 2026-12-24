// A value freed by its type's own `free`, handed the allocator, is freed as
// a `deinit` frees one (#521). `moved` is a text editor's undo history: when
// the copy fails, `top.after` still holds what was freed, and the
// history's own cleanup frees it again.
const std = @import("std");
const Allocator = std.mem.Allocator;

const State = struct {
    text: []const u8,

    fn copy(gpa: Allocator, text: []const u8) !State {
        return .{ .text = try gpa.dupe(u8, text) };
    }

    fn free(self: *State, gpa: Allocator) void {
        gpa.free(self.text);
    }
};

const Step = struct { before: State, after: State };

fn moved(gpa: Allocator, top: *Step, text: []const u8) !void {
    top.after.free(gpa);
    top.after = try State.copy(gpa, text);
}

// Not reported: the new one made first.
fn movedSafely(gpa: Allocator, top: *Step, text: []const u8) !void {
    const after = try State.copy(gpa, text);
    top.after.free(gpa);
    top.after = after;
}

comptime {
    _ = &moved;
    _ = &movedSafely;
}

// error
//
// :23:5: error: `top.after` freed here still holds the freed memory if State.copy fails before it is refilled
