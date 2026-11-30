// A local the function returns on one path and releases by hand on
// another, with a failure before both, or in the condition that picks
// between them (#292): when it fails, the local is neither released nor
// handed out.
const std = @import("std");
const Ast = std.zig.Ast;

fn other() error{OutOfMemory}!?u8 {
    return 1;
}

fn branchThenReturn(gpa: std.mem.Allocator, text: [:0]const u8) !Ast {
    var tree = try Ast.parse(gpa, text, .{});
    _ = try other();
    if (tree.errors.len > 0) {
        tree.deinit(gpa);
        return error.Bad;
    }
    return tree;
}

fn tryInConditionThenReturn(gpa: std.mem.Allocator, text: [:0]const u8) !Ast {
    var tree = try Ast.parse(gpa, text, .{});
    if (try other()) |_| {
        tree.deinit(gpa);
        tree = try Ast.parse(gpa, text, .{});
    }
    return tree;
}

// Not reported: the errdefer that covers both.
fn covered(gpa: std.mem.Allocator, text: [:0]const u8) !Ast {
    var tree = try Ast.parse(gpa, text, .{});
    errdefer tree.deinit(gpa);
    _ = try other();
    if (tree.errors.len > 0) return error.Bad;
    return tree;
}

comptime {
    _ = &branchThenReturn;
    _ = &tryInConditionThenReturn;
    _ = &covered;
}

// error
//
// :14:9: error: if other fails here, the function returns before `tree.deinit(gpa)` below, and 'tree' is never released
// :24:9: error: if other fails here, the function returns before `tree.deinit(gpa)` below, and 'tree' is never released
