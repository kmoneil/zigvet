const std = @import("std");

fn tests(b: *std.Build, step: *std.Build.Step) void {
    var dir = b.root.openDir(b.graph.io, "test", .{ .iterate = true }) catch return;
    defer dir.close(b.graph.io);
    var it = dir.iterate();
    while (it.next(b.graph.io) catch null) |entry| {
        const t = b.addTest(.{ .root_module = b.createModule(.{
            .root_source_file = b.path(b.fmt("test/{s}", .{entry.name})),
        }) });
        step.dependOn(&b.addRunArtifact(t).step);
    }
}

// hint
//
// -    var it = dir.iterate();
// +    b.dependOnDirectoryContents(b.path("test"));
// +    var it = dir.iterate();
