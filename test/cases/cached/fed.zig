const std = @import("std");

// A run step that is checked, given its fixture as a plain string (#434):
// Zig caches the run by the inputs it was told of, and a string is none,
// so a change under fixtures/broken does not run it again and the check
// passes on what the last run saw.
fn broken(b: *std.Build, tool: *std.Build.Step.Compile) *std.Build.Step {
    const run = b.addRunArtifact(tool);
    run.addArg("fixtures/broken");
    run.setCwd(b.path("."));
    run.expectExitCode(1);
    return &run.step;
}

// A generator whose output is kept: the script and the schema it reads
// are strings, so the build goes on with the old output.
fn generated(b: *std.Build) std.Build.LazyPath {
    const gen = b.addSystemCommand(&.{ "python3", "tools/gen.py" });
    gen.addArgs(&.{ "--schema", "data/schema.json" });
    return gen.captureStdOut(.{});
}

// A directory of the build root given as one is cached by its path, not
// by what is in it.
fn frames(b: *std.Build, tool: *std.Build.Step.Compile) std.Build.LazyPath {
    const run = b.addRunArtifact(tool);
    run.addDirectoryArg(b.path("src/frames"));
    return run.addOutputFileArg("frames.bin");
}

// Not reported: the file named as an input; the directory copied into the
// build, which is made again when a file in it changes; a run set to run
// every time; and one that is neither checked nor kept, which always runs.
fn told(b: *std.Build, tool: *std.Build.Step.Compile) *std.Build.Step {
    const run = b.addRunArtifact(tool);
    run.addArg("fixtures/broken");
    run.addFileInput(b.path("fixtures/broken/bad.txt"));
    run.expectExitCode(1);
    return &run.step;
}

fn copied(b: *std.Build, tool: *std.Build.Step.Compile) *std.Build.Step {
    const inputs = b.addWriteFiles();
    _ = inputs.addCopyDirectory(b.path("fixtures"), "fixtures", .{});
    const run = b.addRunArtifact(tool);
    run.setCwd(inputs.getDirectory());
    run.addArg("fixtures/broken");
    run.expectExitCode(1);
    return &run.step;
}

fn always(b: *std.Build, tool: *std.Build.Step.Compile) *std.Build.Step {
    const run = b.addRunArtifact(tool);
    run.addArg("fixtures/broken");
    run.has_side_effects = true;
    run.expectExitCode(1);
    return &run.step;
}

fn plain(b: *std.Build, tool: *std.Build.Step.Compile) *std.Build.Step {
    const run = b.addRunArtifact(tool);
    run.addArg("fixtures/broken");
    run.addDirectoryArg(b.path("fixtures"));
    return &run.step;
}

comptime {
    _ = &broken;
    _ = &generated;
    _ = &frames;
    _ = &told;
    _ = &copied;
    _ = &always;
    _ = &plain;
}

// error
//
// :9:16: error: this run is given `"fixtures/broken"` as a plain string, and it is checked, so Zig caches it by the inputs it was told of: a change to what is at the path does not run it again, and the check passes on what the last run saw
// :18:51: error: this run is given `"tools/gen.py"` as a plain string, and its output is kept, so Zig caches it by the inputs it was told of: a change to what is at the path does not run it again, and the build goes on with the old output
// :19:33: error: this run is given `"data/schema.json"` as a plain string, and its output is kept, so Zig caches it by the inputs it was told of: a change to what is at the path does not run it again, and the build goes on with the old output
// :27:32: error: this run is given the directory `"src/frames"`, and its output is kept, so Zig caches it, by the directory's path and not by what is in it: a change to a file there does not run it again, and the build goes on with the old output
