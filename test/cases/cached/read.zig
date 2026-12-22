const std = @import("std");

// A build function that reads the environment while it configures (#433):
// Zig caches the configure phase and does not go by the environment, so a
// build after CHROMIUM changes still runs the browser the first one saw.
fn browserTest(b: *std.Build) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{"node"});
    run.addFileArg(b.path("browser_test.mjs"));
    run.addArg(b.graph.environ_map.get("CHROMIUM") orelse "chromium");
    return run;
}

// The same through a local declared from the environment, and asked only
// whether a variable is set.
fn options(b: *std.Build, config: *std.Build.Step.Options) void {
    const env = &b.graph.environ_map;
    config.addOption(?[]const u8, "postgres_url", env.get("TEST_POSTGRES_URL"));
    config.addOption(bool, "ci", env.contains("CI"));
}

// And in a function handed the build inside a struct.
const App = struct { b: *std.Build, dir: []const u8 };
fn special(app: App) *std.Build.Step.Run {
    const b = app.b;
    const run = b.addSystemCommand(&.{"node"});
    run.addArg(b.graph.environ_map.get("CHROMIUM") orelse "chromium");
    return run;
}

// Not reported: the cache turned off; the variable taken as an option,
// which the configure cache does go by; and a program left to read the
// variable itself, which has the environment of the build that runs it.
fn poisoned(b: *std.Build) []const u8 {
    b.graph.poisonCache();
    return b.graph.environ_map.get("CHROMIUM") orelse "chromium";
}
fn option(b: *std.Build) []const u8 {
    return b.option([]const u8, "chromium", "The browser the test drives") orelse "chromium";
}
fn child(b: *std.Build) *std.Build.Step.Run {
    const run = b.addSystemCommand(&.{ "sh", "-c", "exec node browser_test.mjs \"${CHROMIUM:-chromium}\"" });
    run.has_side_effects = true;
    return run;
}

comptime {
    _ = &browserTest;
    _ = &options;
    _ = &special;
    _ = &poisoned;
    _ = &option;
    _ = &child;
}

// error
//
// :9:16: error: reads `"CHROMIUM"` from the environment while the build configures, and Zig's configure cache does not go by the environment, so later builds go on with the value this one saw until something else changes the build
// :17:51: error: reads `"TEST_POSTGRES_URL"` from the environment while the build configures, and Zig's configure cache does not go by the environment, so later builds go on with the value this one saw until something else changes the build
// :18:34: error: reads `"CI"` from the environment while the build configures, and Zig's configure cache does not go by the environment, so later builds go on with the value this one saw until something else changes the build
// :26:16: error: reads `"CHROMIUM"` from the environment while the build configures, and Zig's configure cache does not go by the environment, so later builds go on with the value this one saw until something else changes the build
