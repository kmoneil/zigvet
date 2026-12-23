const std = @import("std");

fn template(io: std.Io) !void {
    var buffer: [1024]u8 = undefined;
    var file_writer: std.Io.File.Writer = .init(.stdout(), io, &buffer);
    try file_writer.interface.print("result line 1\n", .{});
    try file_writer.interface.flush();
}

// hint
//
// -    var file_writer: std.Io.File.Writer = .init(.stdout(), io, &buffer);
// +    var file_writer: std.Io.File.Writer = .initStreaming(.stdout(), io, &buffer);
