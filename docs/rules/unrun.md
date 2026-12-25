---
title: unrun
parent: Rules
---

# unrun

A file whose tests never run, because nothing the test build analyses
refers to it. And the other way round: [a test step with nothing to
run](#a-test-step-with-nothing-to-run).

```zig
// storage.zig, whose own tests run: the module's root has `test { _ = storage; }`
pub const s3 = @import("storage/s3.zig");
pub const S3 = s3.S3;

test "storage: a key that could leave the store is refused" { ... }
```

Zig analyses a declaration only when something it analyses refers to it,
and runs a file's tests only when it analyses the file. None of
storage.zig's tests names `s3` or `S3`, or anything that leads to them, so
s3.zig is never analysed: `zig build test` passes, and not one of s3.zig's
tests is built or run. They read as coverage in review and have never run
once. It compiles clean in every build mode.

The fix is a line in a test block of storage.zig, `_ = s3;`, which the
hint names. `std.testing.refAllDecls(@This())` does it for every pub
declaration of the file, but not for one that is not pub, nor for the
files those import in turn, which `refAllDeclsRecursive` does. A module
the test build imports by name, `@import("vaxis")`, never runs its tests
in it, however much of the module the build uses.

## What unrun reports

It is the one rule that reads more than one file: it asks which of the
files checked the tests reach, so name the project's directory, its
`build.zig` with it.

It starts from the roots, the files whose tests a build runs with nothing
referring to them: a `.zig` path a build script names
(`b.path("src/root.zig")`, in `build.zig` or a file with a `*std.Build`
parameter), each file under a directory one opens, and, where nothing
names one, an import cycle that nothing outside it imports, a file
nothing imports among them: the files of it whose tests name another
file, as a test root's do (`test { _ = forum; }`,
`refAllDecls(@This())`), or each file of it when none does. That last is
how a root the build hides is found, such as an app's `app.zig` that a
framework's build script names and the app's files import back. A
root's tests reach what they name,
and a declaration reached reaches everything in it: a function's body, a
type's members and their tests. `alias.Name`, with `alias` a constant
`@import("x.zig")`, reaches `Name` in x.zig, and `_ = alias;` reaches
x.zig alone, which runs its tests. An import used as a value, as an
argument (`refAllDecls(alias)`, `@typeInfo(alias)`), a type or a local
constant, reaches every pub declaration of x.zig, as reflection over it
may. In the standard library, `@import("std")` is its `std.zig`.

Reported, at the file's first test: a file with tests that a file checked
imports by path and nothing reached refers to. Every guess errs toward
reached, so the rule misses rather than reports: a name is taken to mean
the file's declaration of it wherever it is used, and code a comptime
condition rules out counts. Not seen: a root only the build's own logic
names (`b.path(b.fmt(...))`), unless it is found as above, a file outside
those checked, tests run another way, such as `zig test` in a script, and
a module that names
itself, `@import("mylib")` inside mylib, which only the build maps to a
file; an allow comment above the reported `test` covers one of those.

A file that cannot be parsed may import anything its text names, so with
a syntax error in the test root, every file whose path the root writes in
quotes is taken as reached, with what that file lets others name. A
`build.zig` that does not parse hides every file below its directory, and
a file that cannot be read at all, any file: no test is reported unrun
that either might run ([#467](https://github.com/kmoneil/zigvet/issues/467)).

An app's files import its root back, and give away a root the build hides,
until a part of the app is a module of its own as well, for a fuzz target
or a tool. That module's root then imports the cycle, or is a root in it.
The cycle is still taken to hold the app's root
([#535](https://github.com/kmoneil/zigvet/issues/535)) where the build may
name one of its files without writing its path out:

- its script hands its `b` to another package's function, as an app's does
  to its framework's: `framework.addApp(b, .{ ... })`;
- its script works out a path the file fits, `b.path(b.fmt("src/{s}.zig",
  .{name}))` or `b.path("src/" ++ name ++ ".zig")`;
- its script is not among the files checked, as in `zigvet src`.

Not where a root is known whose tests name other files, in the cycle or
importing it, however far up: what those tests forgot is reported. Nor for
a file on its own, or a cycle no test of which names another file.

If an app's tests are reported all the same, name its root anywhere in
`build.zig`: `_ = b.path("src/app.zig");`. It is then a root like any
other, and a file of the app whose tests never run is still reported.

A directory given is read as all there is, so its test root is taken to
be in it. A file named by itself is not read that way: `zigvet $(git diff
--name-only)` gives the files a change touched, and not the root that runs
their tests, nor what else refers to them. So a file named by itself, and
not also found under a directory given, is taken as reached, every
declaration of it, and neither it nor a file it imports is reported
([#215](https://github.com/kmoneil/zigvet/issues/215)). A build script
named so, as in `zigvet build.zig src`, is still read as a build script,
since no file imports one. A run over files alone therefore reports no
`unrun` at all: for that, name the directory.

## A test step with nothing to run

In a build script, a step that tests a file with no test in it
([#432](https://github.com/kmoneil/zigvet/issues/432)).

```zig
const tool = b.addExecutable(.{
    .name = "tool",
    .root_module = b.createModule(.{ .root_source_file = b.path("tool.zig"), .target = b.graph.host }),
});
b.installArtifact(tool);
test_step.dependOn(&b.addRunArtifact(b.addTest(.{ .root_module = tool.root_module })).step);
```

It reads as "the tool is tested". A test binary's root is the test
runner, not the file's `main`, so with no test in tool.zig nothing of the
file is analysed: the step prints "All 0 tests passed", and a type error
in `main` passes `zig build test` (Zig 0.17.1).

What the step was for decides the fix. For the build to type-check the
tool, have the step depend on the tool's own compile step,
`test_step.dependOn(&tool.step)`. To test it, give the file a test, and
have one name what it is to analyse: `test { _ = &main; }`.

Reported, at the `addTest`: one whose `root_module` the script writes
out, a module made by `b.createModule` or `b.addModule` with a
`root_source_file` of `b.path("...")`, given there, through a local of
the same function, or as `tool.root_module` of a local made with one;
and whose file is one of those checked, with no `test` in it and nothing
else a test binary analyses unasked (a `comptime` block, a field, an
exported declaration). Not seen: a path the script works out, a module
handed in as a parameter or taken from a dependency, a path inside a
dependency (`dep.path(...)`), and a script's test steps past its first
sixty-four.

## Found in real code

Over Zig 0.17.0's standard library and compiler sources and the
application repos, unrun reports 16 files of tests that never run, all
real: 13 in the compiler's copy of its resource compiler, which no root of
Zig's build reaches; one in its AST generator, whose one test the standard
library's tests never reach; and an application repo's benchmark helper,
with the copy another keeps. Over that repo as it was before a fix found
by hand, it reports the two files the fix names. Over fourteen well-known
public Zig projects, four, all real, in a terminal UI library: 20 tests of
its widgets, which neither its tests nor its C API's run.

With a cycle the build hides the root of rooted at the files whose tests
name another file ([#141](https://github.com/kmoneil/zigvet/issues/141)),
the standard library, one import cycle whose root no build script in the
lib directory names, shows one more without being told `std.zig` is its
root: `std/os/linux/bpf/btf.zig`, whose one test never runs, since
bpf.zig declares `btf` and nothing the tests reach names it. Over the
application repos and the fourteen public projects, that change reports
nothing new.

In a copy of an application on a framework, whose build script never names
the app's root, one import in the root of a module made of a part of it had
all 40 of the app's files with tests reported, and has none
([#535](https://github.com/kmoneil/zigvet/issues/535)). A file added there
that another of them imports and no test names is reported all the same.
Over everything above, that change reports what was reported before.

A test step with nothing to run is at five places over Zig 0.17.1's lib
directory, the application repos and the fourteen public projects, all
real: an application framework's dev server, the 770-line tool the check
was written for, which no gate compiled; and four build scripts in
Ghostty, three of them examples whose `src/main.zig` has a `main` and no
test under the test step `zig init` writes, and one a package whose root
file is a single `pub const` of a C import.

[All rules](index.md)
