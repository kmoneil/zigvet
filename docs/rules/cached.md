---
title: cached
parent: Rules
---

# cached

A build script that lists a directory, asks whether a path is there, runs
a program, or reads the environment, to decide what to build, and never
tells Zig's configure cache.

```zig
var dir = try b.root.openDir(b.graph.io, "test", .{ .iterate = true });
defer dir.close(b.graph.io);
var it = dir.iterate();
while (try it.next(b.graph.io)) |entry| { ... } // one addTest per file
```

Zig 0.17 caches the configure phase: when nothing it tracks has changed,
`zig build` reuses the last build graph without running `build()`. A file
added to `test/` changes nothing it tracks, so its test is never built,
and `zig build test` passes without running it, until something else
invalidates the cache: an edit to `build.zig`, a new option. It compiles
clean in every build mode, and works on every run that configures anew,
such as the first one after a clone.

The fix is `b.dependOnDirectoryContents(b.path("test"));` next to the
`openDir`, which makes the directory's entries something the cache tracks,
or `b.graph.poisonCache()`, which turns the cache off for the build.
`dependOnDirectoryContents` is not recursive: a `walk` needs one for each
directory it enters as well.

The same staleness comes from only asking whether a path is there:

```zig
if (b.root.access(b.graph.io, "locales", .{})) |_| {
    _ = b.step("locales", "Compile the locales");
} else |_| {}
```

A `locales/` made after the first run changes nothing the cache tracks, so
the step is missing until `build.zig`'s text changes; touching the file is
not enough. The fix here is a dependency on the directory the path would
be in, one that is always there:
`b.dependOnDirectoryContents(b.path("."));`, or `b.graph.poisonCache()`.
A dependency on the path itself does not do it. In Zig 0.17.1 one on a
path that is not there fails the configure
(`error: configuration failed: FileSystemFailure`), and one made only when
the path is there never sees it appear.

And from running a program while the build configures:

```zig
const commit = b.run(&.{ "git", "rev-parse", "--short", "HEAD" });
options.addOption([]const u8, "commit", commit);
```

`run`, `runFallible` and `runAllowFail` neither turn the cache off nor
tell it what the program read; `findProgram` turns it off. After the next
commit, `zig build` reuses the graph with the old commit in it, and the
binary says the old one until something else changes the build. A program
run for what it does, not what it prints, is not run again at all. The
fix is to run it when the build runs, as a step:
`b.addSystemCommand(...)` with `has_side_effects = true`, and its
`captureStdOut()` added as an import that the code reads with
`@embedFile`, which asks git on every build and recompiles only when the
answer changes. Or `b.graph.poisonCache()` beside it, which configures
anew on every build. For a commit, a dependency on what git writes at
each one, `b.dependOnFileMetadata(b.path(".git/logs/HEAD"))`, works as
well, though not for what `git diff` reports.

And from reading the environment while the build configures
([#433](https://github.com/kmoneil/zigvet/issues/433)):

```zig
const run = b.addSystemCommand(&.{"node"});
run.addFileArg(b.path("browser_test.mjs"));
run.addArg(b.graph.environ_map.get("CHROMIUM") orelse "chromium");
```

The configure cache does not go by the environment, and nothing a script
can depend on tells it of a variable. A build after `CHROMIUM` changes
reuses the graph with the old browser in it:

```
$ STEP_NAME=first zig build -l    # a step named by the variable
  first
$ STEP_NAME=second zig build -l
  first
```

The fix is to read the variable where it is used. A program a step runs
has the environment of the build that runs it, so the test script can
read `CHROMIUM` itself. Or take it as an option, `b.option(...)`, which
the cache does go by (`zig build -Dchromium=...`). Or
`b.graph.poisonCache()` beside it, which configures anew on every build.
Handing the value on with `run.setEnvironmentVariable` does not do it:
the value is still the one read while configuring, and in Zig 0.17.1 a
step given a variable of its own runs with the whole environment of the
build that configured, not the one that runs it.

## A run step's own cache

A run step has a cache of its own, and a path it is given as a plain
string is not in it
([#434](https://github.com/kmoneil/zigvet/issues/434)):

```zig
const broken = b.addRunArtifact(tool);
broken.addArg("fixtures/broken");
broken.setCwd(b.path("."));
broken.expectExitCode(1);
b.step("test", "Run the tests").dependOn(&broken.step);
```

A run that is checked (`expectExitCode`, `expectStdErrMatch`) or whose
output is kept (`captureStdOut`, `addOutputFileArg`) has no side effects
as Zig sees it, so Zig caches it by the inputs it was told of: the
program, the arguments as text, the files given with `addFileArg` or
`addFileInput`. `"fixtures/broken"` is text. When a file under it
changes, the step is `cached` in the build's summary, and the check
passes on what the last run saw (Zig 0.17.1). A generator fed its schema
this way goes on handing the build the old output.

`addDirectoryArg(b.path("fixtures/broken"))` does not fix it: a
directory is cached by its path, not by what is in it, and the step is
still `cached` after a file there changes. What does:

- a file the program is given: `broken.addFileArg(b.path("fixtures/broken/bad.txt"))`;
- a file it reads besides: `broken.addFileInput(b.path(...))`, one for
  each;
- a directory: a copy of it in the build, which is made again when a
  file in it changes, `b.addWriteFiles().addCopyDirectory(b.path("fixtures"), "fixtures", .{})`,
  given to the run as an argument or as its working directory;
- or `broken.has_side_effects = true`, which runs it every time.

## What cached reports

A call to `openDir` with `.iterate = true` in its options and `b.root` in
it, in a function with a `*std.Build` parameter `b`: `b.root.openDir(...)`,
`b.root.root_dir.handle.openDir(...)`, or
`cwd().openDir(io, try b.root.joinString(...), ...)`. It is reported when
the function calls none of `dependOnDirectoryContents`,
`dependOnDirectoryMetadata` and `poisonCache`; or, when it also calls
`walk` or `walkSelectively`, which go into subdirectories, when no
`dependOnDirectory...` call of it is in a loop, as one for each directory
the walk enters is.

And a call that asks after a path of the build root: `access`, `statFile`,
`openFile`, or `openDir` with no `.iterate = true`, with `b.root` in it,
the `owner.root` of a source path (a `LazyPath`'s `src_path`), or made on a
local declared from one. It is reported when its failure is taken as an
answer: the call is the condition of an `if`, or under a `catch` whose
handler goes on (`catch null`, `catch return false`). A helper such as
`fn dirExists(b: *std.Build, path: []const u8) bool` is reported at its
probe, once for all its callers.

Not reported: `b.build_root`, the field of a Zig before 0.17, whose
configure phase always runs; a directory opened by another path
(`cwd().openDir(io, "test", ...)`, `openDirAbsolute`), which the syntax
cannot place in the build root or a Zig version; and a dependency the
caller declares, which only the caller shows. Of the paths asked after:
one under `try`, or whose handler, or the `if`'s `else`, stops the configure
(`@panic`, `unreachable`, a call to `fatal`, `exit` or `abort`, a `return`
of an error), since a configure that fails is not cached; and one in a function
that calls `poisonCache`, or a `dependOn...` that names the path or a
directory above it (`"db"` or `"."` for `"db/seeds.zig"`). A path held in
a `const` of the function or of the file is read as the string it is made
from, through `++` as far as its parts are strings: `const set_dir =
"patches/" ++ @import("builtin").zig_version_string;` is in `patches`, so
a dependency on `"patches"` or `"."` tells of it (#374). `"patch" ++ v`
could be any name in the root, and only `"."` tells of it; a `var` may be
given another value, and is not read.

The directory to depend on may have to be found first, so the dependency
is often made in a function of its own. A call by name to a function of
the file counts as the calls that function makes itself: a helper that
makes the nearest directory above the path that is there a dependency,
`dependOnPresence(b, b.path("db/seeds.zig"))`, tells of the path it is
handed, and of a local declared from what it is handed (`sub` of
`const root, const sub = switch (dir) { ... }` by `dependOnPresence(b,
dir)`). One that calls `poisonCache` turns the cache off for the caller.
It is followed one level, and not by a name two functions of the file
have.

And a call to `run`, `runFallible` or `runAllowFail` on `b`, in a
function with a `*std.Build` parameter `b`, when the function makes no
`dependOn...` call and does not turn the cache off with `poisonCache`, or
with `findProgram`, which calls it (either one, in the function or in a
function of the file it calls). Any dependency counts, since the call
does not say what the program reads. A call to `findProgram` keeps a
listing or a path asked after in the same function from being reported,
too. Not reported: a file that reads a `build_root` field anywhere. Zig
0.16 has `run` and `runAllowFail` as well, and no configure cache, and
`b.build_root` is its field, which 0.17's `std.Build` does not have. A
step's make function, which runs on every build, has no `*std.Build`
parameter, and is not read; a function with one that is called only from
a make function is reported all the same.

And a call to `get`, `getPtr` or `contains` with one argument, on
`b.graph.environ_map` or on a local declared from it (`const env =
&b.graph.environ_map;`), when the function does not turn the cache off
with `poisonCache` or `findProgram`, in the function or in a function of
the file it calls. A dependency does not count: none tells the cache of
the environment. For this, a function with no `*std.Build` parameter is
read too where a statement of its own names the build it was handed
inside something else, `const b = app.b;` or `const b = dep.builder;`,
unless it takes a step's `MakeOptions`. The rest of the rule is not asked
of such a function: `b.graph.environ_map` says what `b` is, where a field
named `b` may be anything, and a `run` on it another type's. Not
reported: a file that reads a `build_root` field, as above; the
environment of another build (`dep.builder.graph.environ_map`) or of a
step (`run.environ_map`); and the map handed whole to a call.

And, of a run step's own cache: a local declared from `addRunArtifact`,
`addSystemCommand` or `Run.create`, in a function with a `*std.Build`
parameter, read to the end of its block. It is one Zig caches when a
call on it checks it (`expectExitCode`, `expectStd...`, `addCheck`) or
keeps what it writes (`captureStdOut`, `captureStdErr`, `addOutput...`).
Reported, at the string: each string argument of `addArg`, `addArgs`, or
`addSystemCommand` itself, that reads as a path under the build root,
which is to say relative, with a `/` in it, and made of what file names
are made of (`scripts/check.sh` as the program too); and the directory
in `addDirectoryArg(b.path("..."))`. Not reported: a run set to run every
time (`has_side_effects`, `stdio`); one with an input named
(`addFileInput`) or a dep file, since its author has said what it reads;
one used on its own, handed to a function or returned, where more may be
said of it; a string when the run's working directory is one the build
makes (`setCwd(inputs.getDirectory())`), since the path is then inside
it; a flag (`--prefix=dist/web`), a path from the root of the disk, a
URL, a name with no directory in it; a path the script works out
(`b.fmt`, `b.pathFromRoot`); and a directory given behind a prefix
(`addPrefixedDirectoryArg("-C", ...)`), which is as often a place to
start from or to look in as what is read.

## Found in real code

Over Zig 0.17.0's standard library and compiler sources and the
application repos, cached reports no directory listed. Over fourteen
well-known public Zig projects, seven, all real, in a terminal emulator,
an event loop library and a static site generator, whose build scripts
list a directory of tests, examples or sources to decide what to build and
never tell Zig 0.17's configure cache.

Of paths asked after, it reports two in an application framework's build
script, both real: whether an app has a file of seed data, and, through a
helper, whether a directory is there. An app that gains either after its
first build does not get the step or the module until `build.zig` changes.
And two in the terminal emulator's, which asks whether a file its source
tarballs carry is in the tree: stale the same way, though a checkout
seldom gains one. Others there that ask after a path tell the cache
already, by poisoning it where the path is missing or with a dependency on
the nearest directory that exists, and are not reported. So is the
framework's fix, a helper that makes the nearest directory above each
path that is there a dependency, called before each probe.

Of programs run while configuring, it reports none in the standard library
or the application repos, and twenty in three of the public projects, all
stale: the terminal emulator's version, asked of git in four calls, and
two runs of `pkg-config`; a text editor's version text, with its branch
and its uncommitted diff, in twelve calls; and the static site generator's
`rm -rf` of each snapshot directory, which a cached configure does not
run. Four others there run git while configuring and tell the cache
already, and are not reported: a language server with a dependency on
`.git/logs/HEAD`, a browser with `poisonCache()` beside the call, and two
that find git with `findProgram` first, which turns the cache off. Three
projects that run programs while configuring are for Zig 0.16, and read
`b.build_root`, and are left out.

Of variables read while configuring
([#433](https://github.com/kmoneil/zigvet/issues/433)), it reports none
in Zig 0.17.1's standard library, three in two application repos, and
nine in three of the public projects, each a value kept from the first
build: a browser's path given to a test run in two places, the one the
issue was written for, and a test database's URL made a build option; an
Android NDK's and SDK's directories, `PKG_CONFIG`, and the `PATH` copied
into the environment of two `xcodebuild` steps; `SDKROOT` and a test
filter; and a switch for linking OpenSSL. One project that reads
`JAVA_HOME` and `CI` so is for Zig 0.16 and is left out.

Of run steps that Zig caches
([#434](https://github.com/kmoneil/zigvet/issues/434)), it reports two
over Zig 0.17.1's lib directory, the application repos and the fourteen
public projects, both real: an application framework's test step that
feeds a deliberately broken template directory to a compiler and expects
exit 1, the one the issue was written for; and Ghostty's frame data
generator, which is given `src/build/framegen/frames` with
`addDirectoryArg` and writes one compressed file, so a frame changed
there is not in the next build. A directory given behind a prefix was
reported at first, and of three such sites one was false, a coverage
tool's `--include-path=` over `src`, whose real input is the test
binary: those are left alone.

[All rules](index.md)
