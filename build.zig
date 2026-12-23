const std = @import("std");
const zon = @import("build.zig.zon");

// No dependencies, by design: std.zig.Ast, the compiler's own parser, is the
// only parser. Held here so that adding one is a decision made in this file
// rather than a line that slips into build.zig.zon.
comptime {
    if (@typeInfo(@TypeOf(zon.dependencies)).@"struct".field_names.len != 0) {
        @compileError("zigvet has no dependencies, by design: build.zig.zon's .dependencies must stay empty");
    }
}

/// What a GitHub release carries: one binary per platform the tests run on,
/// named as kmoneil's other tools name theirs.
const release_targets = [_]struct { query: std.Target.Query, name: []const u8 }{
    .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .linux }, .name = "zigvet-linux-amd64" },
    .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .linux }, .name = "zigvet-linux-arm64" },
    .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .macos }, .name = "zigvet-darwin-amd64" },
    .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .macos }, .name = "zigvet-darwin-arm64" },
    .{ .query = .{ .cpu_arch = .x86_64, .os_tag = .windows }, .name = "zigvet-windows-amd64.exe" },
    .{ .query = .{ .cpu_arch = .aarch64, .os_tag = .windows }, .name = "zigvet-windows-arm64.exe" },
};

pub fn build(b: *std.Build) void {
    const target = b.standardTargetOptions(.{});
    const optimize = b.standardOptimizeOption(.{});

    // `zigvet --version` prints build.zig.zon's version; the release
    // workflow refuses a tag that does not match it.
    const options = b.addOptions();
    options.addOption([]const u8, "version", zon.version);

    const exe = b.addExecutable(.{ .name = "zigvet", .root_module = zigvetModule(b, target, optimize, options) });
    b.installArtifact(exe);

    // `zigvet.clobberStack()`, for a consuming repo's own tests. No target or
    // optimize mode: it takes the importing module's.
    _ = b.addModule("zigvet", .{ .root_source_file = b.path("src/clobber.zig") });

    // `zig build run -- <path>...`
    const run = b.addRunArtifact(exe);
    run.addPassthruArgs();
    b.step("run", "Run zigvet on the given paths").dependOn(&run.step);

    // zigvet over its own source: the same step the README tells a
    // consuming repo to add. `zig build test` runs it too, every time.
    const lint = b.addRunArtifact(exe);
    lint.setCwd(b.path("."));
    lint.addArgs(&.{"src"});
    lint.has_side_effects = true;
    b.step("lint", "Run zigvet over src/").dependOn(&lint.step);

    // gnarl (github.com/kmoneil/gnarl), a program on the PATH: a function
    // newly over a critical complexity limit, or worse than
    // complexity.baseline, fails the build. complexity.zon gives the
    // classes, and the gnarl release the code is judged by: a gnarl that
    // counts otherwise, or is newer, fails the step and names both releases
    // (#154). Both files are found in the repository root. A pass prints
    // nothing, and a failure lists what fails. It runs every time: what
    // gnarl reads is not among the step's inputs, so a cached step would
    // pass a regression without running it. `zig build test` runs it too.
    const complexity = b.addSystemCommand(&.{ "gnarl", "--check", "." });
    complexity.setCwd(b.path("."));
    complexity.has_side_effects = true;
    b.step("complexity", "Fail a function newly over its complexity limit (gnarl, from the PATH)").dependOn(&complexity.step);

    // zigdep (github.com/kmoneil/zigdep), a program on the PATH: a use of a
    // name the Zig building this has deprecated or removed fails the build.
    // `--zig-exe` reads the standard library of the zig running the build,
    // the one that compiles the code. Not test/: each case is written as
    // the code it stands for is, deprecated names and all, and the case
    // runner compiles it, so a name a new Zig removes fails there. It runs
    // every time, as gnarl does: what zigdep reads is not among the step's
    // inputs. `zig build test` runs it too, except on Windows, which has no
    // zigdep release yet.
    const zigdep = b.addSystemCommand(&.{ "zigdep", "build.zig", "src", "--zig-exe", b.graph.zig_exe });
    zigdep.setCwd(b.path("."));
    zigdep.has_side_effects = true;
    b.step("zigdep", "Fail on a use of a name Zig has deprecated (zigdep, from the PATH)").dependOn(&zigdep.step);

    // `zig fmt --check` over what CI's format job checks, this list being
    // the one it reads. `zig build test` runs it too, so a file zig fmt
    // would change fails here rather than first in CI. Not in a consuming
    // repo's build, which gets no `test/`.
    const fmt = b.addFmt(.{
        .paths = &.{ b.path("build.zig"), b.path("build.zig.zon"), b.path("src"), b.path("test") },
        .check = true,
    });
    b.step("fmt", "Fail if zig fmt would change a file").dependOn(&fmt.step);

    // The tests include the case corpus under test/cases/, which runs the
    // compiler over each case and reads the cases at run time: it needs the
    // compiler's path, the repository root as its working directory, and to
    // run every time rather than be cached on the test binary alone. One
    // test runs zigvet itself, to see where its output lands.
    const test_options = b.addOptions();
    test_options.addOption([]const u8, "zig_exe", b.graph.zig_exe);
    test_options.addOptionPath("zigvet_exe", exe.getEmittedBin());
    // `zig build test -Dupdate`: a rule test or case whose findings moved
    // has its expectation rewritten to them (src/expect.zig).
    test_options.addOption(bool, "update", b.option(bool, "update", "Rewrite the expected findings that moved to what the rules report") orelse false);
    const test_module = zigvetModule(b, target, optimize, options);
    test_module.addOptions("test_options", test_options);
    const run_tests = b.addRunArtifact(b.addTest(.{ .root_module = test_module }));
    run_tests.setCwd(b.path("."));
    run_tests.has_side_effects = true;
    const test_step = b.step("test", "Run unit tests, the case corpus, zigvet over src/, gnarl's and zigdep's checks and zig fmt --check");
    test_step.dependOn(&run_tests.step);
    test_step.dependOn(&lint.step);
    test_step.dependOn(&complexity.step);
    test_step.dependOn(&fmt.step);
    if (b.graph.host.result.os.tag != .windows) test_step.dependOn(&zigdep.step);

    // scripts/cache_trim.sh against a scratch repo: above all that it
    // refuses while a build runs. A shell script, so not on Windows.
    if (b.graph.host.result.os.tag != .windows) {
        const trim = b.addSystemCommand(&.{ "sh", "scripts/cache_trim_test.sh" });
        trim.setCwd(b.path("."));
        trim.has_side_effects = true;
        test_step.dependOn(&trim.step);
    }

    // src/fuzz.zig: runs zigvet's own code over the cases with their tokens
    // edited, and over long functions made from them (#504). `zig build
    // test` runs a fixed number, the same each time; `zig build fuzz --
    // [SECONDS]` runs new ones for that long, with a build as fast as a
    // release's.
    const fuzzes = b.option(bool, "fuzz", "Whether `zig build test` runs the fuzzer's fixed inputs (default: true)") orelse true;
    if (fuzzes) {
        const fixed = b.addRunArtifact(fuzzer(b, target, optimize, options));
        fixed.addArg("test");
        fixed.setCwd(b.path("."));
        fixed.has_side_effects = true;
        test_step.dependOn(&fixed.step);
    }
    const fuzz = b.addRunArtifact(fuzzer(b, target, .safe, options));
    fuzz.addPassthruArgs();
    fuzz.setCwd(b.path("."));
    b.step("fuzz", "Run zigvet over edited cases for a minute, or for `-- SECONDS`").dependOn(&fuzz.step);

    // `zig build release`: every release binary, ReleaseSafe so the checks
    // that make a crash a report rather than a wrong answer stay in, into
    // zig-out/release/. CI builds it on every change, so a release never
    // finds a target that does not build.
    const release = b.step("release", "Build the release binaries into zig-out/release/");
    for (release_targets) |release_target| {
        const release_exe = b.addExecutable(.{
            .name = "zigvet",
            .root_module = zigvetModule(b, b.resolveTargetQuery(release_target.query), .safe, options),
        });
        // Stripped, so the same tag gives the same bytes on any machine:
        // the debug info holds the absolute paths of the checkout and the
        // caches, and LLD's PE timestamp and PDB id are hashed from it.
        release_exe.root_module.strip = true;
        const install = b.addInstallArtifact(release_exe, .{
            .dest_dir = .{ .override = .{ .custom = "release" } },
            .dest_sub_path = release_target.name,
            .pdb_dir = .disabled,
        });
        release.dependOn(&install.step);
    }
}

fn fuzzer(b: *std.Build, target: std.Build.ResolvedTarget, optimize: std.lang.Optimize, options: *std.Build.Step.Options) *std.Build.Step.Compile {
    const module = zigvetModule(b, target, optimize, options);
    module.root_source_file = b.path("src/fuzz.zig");
    return b.addExecutable(.{ .name = "fuzz", .root_module = module });
}

fn zigvetModule(
    b: *std.Build,
    target: std.Build.ResolvedTarget,
    optimize: std.lang.Optimize,
    options: *std.Build.Step.Options,
) *std.Build.Module {
    const module = b.createModule(.{
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
    });
    module.addOptions("build_options", options);
    return module;
}
