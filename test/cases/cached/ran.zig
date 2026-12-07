const std = @import("std");

// A build function that runs a program while it configures, and builds on
// what it printed (#344): Zig caches the configure phase, and `runFallible`
// neither poisons the cache nor tells it what git read, so after the next
// commit the build still says the old one.
fn commit(b: *std.Build, options: *std.Build.Step.Options) void {
    const hash = switch (b.runFallible(&.{ "git", "rev-parse", "--short", "HEAD" }, .{})) {
        .success => |out| std.mem.trimEnd(u8, out, "\n"),
        else => "",
    };
    options.addOption([]const u8, "commit", hash);
}

// `run` and the deprecated `runAllowFail` are the same: what pkg-config
// prints is kept until something else changes the build.
fn includes(b: *std.Build, module: *std.Build.Module, name: []const u8) void {
    const cflags = b.run(&.{ "pkg-config", "--cflags-only-I", name });
    var it = std.mem.tokenizeAny(u8, cflags, " \t\r\n");
    while (it.next()) |flag| {
        if (std.mem.startsWith(u8, flag, "-I")) module.addSystemIncludePath(.{ .cwd_relative = flag[2..] });
    }
}
fn describe(b: *std.Build) []const u8 {
    var code: u8 = 0;
    return b.runAllowFail(&.{ "git", "describe", "--tags" }, &code, .ignore) catch "unknown";
}

// Not reported: told of what git reads, the cache turned off, by hand or
// by findProgram, and the program run as a step, at make time, which runs
// on every build.
fn told(b: *std.Build) []const u8 {
    b.dependOnFileMetadata(b.path(".git/logs/HEAD"));
    return b.run(&.{ "git", "rev-parse", "HEAD" });
}
fn poisoned(b: *std.Build) []const u8 {
    b.graph.poisonCache();
    return b.run(&.{ "git", "rev-parse", "HEAD" });
}
fn found(b: *std.Build) []const u8 {
    const git = b.findProgram(.{ .names = &.{"git"} }) orelse return "";
    return b.run(&.{ git, "rev-parse", "HEAD" });
}
fn step(b: *std.Build, module: *std.Build.Module) void {
    const git = b.addSystemCommand(&.{ "git", "rev-parse", "--short", "HEAD" });
    git.has_side_effects = true;
    module.addAnonymousImport("commit", .{ .root_source_file = git.captureStdOut(.{}) });
}

comptime {
    _ = &commit;
    _ = &includes;
    _ = &describe;
    _ = &told;
    _ = &poisoned;
    _ = &found;
    _ = &step;
}

// error
//
// :8:26: error: runs `"git"` while the build configures, and nothing here tells Zig's configure cache, so later builds reuse what it printed and do not run it until something else changes the build
// :18:20: error: runs `"pkg-config"` while the build configures, and nothing here tells Zig's configure cache, so later builds reuse what it printed and do not run it until something else changes the build
// :26:12: error: runs `"git"` while the build configures, and nothing here tells Zig's configure cache, so later builds reuse what it printed and do not run it until something else changes the build
