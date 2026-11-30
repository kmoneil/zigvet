// A local the function returns, released by hand in a branch, with a
// failure in that branch before the release (#294): when it fails, the
// local is neither released nor handed out.
const std = @import("std");
const Ast = std.zig.Ast;

fn log() error{OutOfMemory}!void {}

fn failInBranch(gpa: std.mem.Allocator, text: [:0]const u8) !Ast {
    var tree = try Ast.parse(gpa, text, .{});
    if (tree.errors.len > 0) {
        try log();
        tree.deinit(gpa);
        return error.Bad;
    }
    return tree;
}

// Not reported: the failure after the release.
fn failAfterRelease(gpa: std.mem.Allocator, text: [:0]const u8) !Ast {
    var tree = try Ast.parse(gpa, text, .{});
    if (tree.errors.len > 0) {
        tree.deinit(gpa);
        try log();
        return error.Bad;
    }
    return tree;
}

comptime {
    _ = &failInBranch;
    _ = &failAfterRelease;
}

// error
//
// :12:9: error: if log fails here, the function returns before `tree.deinit(gpa)` below, and 'tree' is never released
