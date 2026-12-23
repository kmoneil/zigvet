# Contributing

zigvet builds with Zig 0.17.1 and has no dependencies. CI and the release
install the Zig `build.zig.zon` names as `minimum_zig_version`, the one
place it is pinned. `zig build` leaves
the binary in `zig-out/bin/`, `zig build test` runs every test,
`zig build lint` runs zigvet over its own `src/`,
`zig build complexity` runs [gnarl](https://github.com/kmoneil/gnarl)'s
complexity check, `zig build zigdep` runs
[zigdep](https://github.com/kmoneil/zigdep) over `build.zig` and `src/`,
and `zig build fmt` fails if `zig fmt` would change a file. `zig build test`
runs the last four as well, so it needs `gnarl` and `zigdep` on the PATH.
gnarl: the release `complexity.zon`'s `.gnarl` names, or a later one that
counts the same, from gnarl's releases or `brew install kmoneil/tap/gnarl`.
Any other refuses to check and names both releases. zigdep: any release,
from its releases or `brew install kmoneil/tap/zigdep`; a newer one only
finds more. It has no Windows release yet, so `zig build test` leaves it
out on Windows.

A project that depends on zigvet gets only what `build.zig.zon`'s `.paths`
lists, so a file `build.zig` reads has to be listed there too.
`scripts/dependency-build.sh`, which CI runs, packs the tree that way and
builds it as a dependency of an empty project
([#174](https://github.com/kmoneil/zigvet/issues/174)).

Zig keeps every build in `.zig-cache` and lets none go, so a few days of
test runs can leave tens of GB there. `scripts/cache_trim.sh` empties it
when it is over 8 GB (an argument or `ZIG_CACHE_CAP_GB` sets another cap,
`0` empties it now), at the cost of one full build. It refuses, exit 2
and the cache kept, while a build of yours runs in the repo, since
emptying the cache under a build breaks it. `guardcheck.sh` and
`corpus-diff.sh`, which build here many times, run it first and go on
after a refusal; run it by hand now and then.

## What a rule has to be

The admission test: the code compiles clean in every build mode and is still
wrong. If the compiler, `zig fmt` or an existing linter already catches it, it
is not a zigvet rule. Code that is right but larger or slower than it could
be is out of scope as well: what it costs depends on the build mode and on
how many times it is instantiated, which the syntax does not show and a
profiler of the built program does
([#30](https://github.com/kmoneil/zigvet/issues/30)). Each rule is one
lowercase word for what it catches.

A rule lives in three places: its code and unit tests in `src/<rule>.zig`,
its cases in `test/cases/<rule>/`, and its page in `docs/rules/<rule>.md`,
with `title` and `parent: Rules` front matter at its top. Its hint is tried
in `test/hints/` (below). A new rule also
gets a row in the tables in the README and in `docs/rules/index.md`, and a
link in the list on the site's home page, `docs/index.md`.

## The site

GitHub Pages builds <https://kmoneil.github.io/zigvet/> from `docs/` on
`main`, with the just-the-docs theme (`docs/_config.yml`); there is no
workflow for it in this repository. The rule pages are the same files the
repository shows, so a rule's page is written once. The site's own pages,
`docs/index.md` and `docs/usage.md`, repeat parts of the README, and a
change to one is a change to the other.

## Tests

`zig build test` runs the unit tests and the case corpus in `test/cases/`.
The cases use the form of the Zig compiler's own `test/cases/`: source,
then `// error` and the expected `// :line:col: error: ...` lines, or
`// compile` for code that must not be reported. The run also compiles
every case with the Zig compiler and fails if it rejects one, so each case
is checked to be code Zig accepts. If a later Zig release starts catching a
shape, its case fails and the rule should drop it. Each case is compiled
for the host and for each system CI tests on that the host is not
(x86_64 Linux, aarch64 macOS, x86_64 Windows), so a case only Windows
rejects fails on a Mac too, not first in CI
([#210](https://github.com/kmoneil/zigvet/issues/210)). The compiles run
at once, as many as there are CPUs.

### The hints

Each rule's hint is tried, in `test/hints/<rule>.zig` or
`<rule>_<what>.zig`: a sample the rule reports, and under `// hint` the
edit that does what its hint says, whole lines with `-` for what is there
and `+` for what replaces it. `src/hints.zig` checks that the sample is
reported by that rule alone, that the lines added hold code the hint
quotes, that nothing is reported after the edit, and that the Zig compiler
takes both ([#471](https://github.com/kmoneil/zigvet/issues/471),
[#472](https://github.com/kmoneil/zigvet/issues/472)). An edit that does
what the hint says in code of its own is headed `// hint, in other words`.
A new rule needs a file there, and so does a hint that takes a new form.

### Odd code, and long code

zigvet reads code it did not write, and a crash on one file loses what was
found in every other. `src/fuzz.zig`, which `zig build test` runs too, takes
the cases apart: it deletes and repeats tokens, and swaps some for another
case's, and checks what is left as a run would. Most of it still parses, or
almost, which random bytes never do. It also writes the longest function of
each case out over and over, and fails when four times the statements take
more than twelve times as long: a rule that reads the function again for
each statement does not end on a long file.

What it runs in the tests is the same each time. `zig build fuzz` runs new
inputs for a minute, and every function of the cases; after a change to a
rule, `zig build fuzz -- 600` is ten minutes of it. An input that ends a run
is named by its number, and `zig build fuzz -- input N` prints it and runs
it again. Fix what it found with a test of its own in the rule's file: the
inputs change when a case does. `-Dfuzz=false` leaves it out of `zig build
test`, as `scripts/guardcheck.sh` does.

To look up a name or what changes a place, ask `Types` in `src/types.zig`
(`mentioning`, `naming`, `localConst`, `changes`), which reads the file for
it once, not once for each statement asked about.

### When findings move

When a change moves where findings point, or rewords them,
`zig build test -Dupdate` rewrites each expectation that no longer
matches, in the rule tests and in the cases, to what the rules report, and
prints each one it rewrote with its file and line. Read the diff before it
is committed: an expectation is only as right as its reading. A test that
expected nothing and now finds something, or the other way round, still
fails, as that is a rule gaining or losing a finding, not one moving.

### Complexity

`gnarl --check .`, run by `zig build test`, fails a function over a
critical complexity limit unless `complexity.baseline` holds it at that
number or above: the debt already there is held, not let grow.
`complexity.zon` says which files are held to the tightest limits (what
every file checked goes through) and which to the loosest (the build and
the test machinery). Run `gnarl --diff HEAD` before a commit to see what it
changed. A new function over a critical limit is split rather than added to
the baseline (`gnarl --explain path:line` lists ranges worth lifting out);
a commit that improves, renames or moves a baselined function runs
`gnarl --update-baseline .` too. `complexity.zon`'s `.gnarl` names the gnarl
release the code is judged by, and a `gnarl` that counts otherwise, or is
newer, refuses `--check` and names both releases: two releases can count the
same function differently, so a commit could pass on one and fail on the
other ([#154](https://github.com/kmoneil/zigvet/issues/154)). CI installs the
release `scripts/install-gnarl.sh` pins. Moving to a new gnarl is one change:
`.gnarl`, the version and checksums in that script, and
`gnarl --update-baseline .` run with the new release.

### Deprecated names

`zigdep build.zig src`, run by `zig build test`, fails on a use of a name
the Zig building zigvet has deprecated or removed, and says what to write
instead; `zigdep --fix build.zig src` rewrites the ones that keep their
meaning. It reads what is deprecated from that Zig's own standard
library. `test/` is left out: a case is written as the code it stands for
is, deprecated names and all, since a rule has to know both while code
moves from one to the other, and the run compiles each case, so a name a
new Zig removes fails there. CI installs the release
`scripts/install-zigdep.sh` pins.

### Measuring a rule on real code

`scripts/corpus-diff.sh` runs two builds of zigvet over the same
directories, by default the latest tag and the working tree, and prints
only the reports that differ, with each build's time. Run it before a rule
change lands: over code that holds no new bug, the change should add
nothing but the reports it was written for. List the directories in
`corpus.txt` at the repository root (gitignored, one per line) or give them
as arguments; `--base` and `--head` each take a git ref or a zigvet binary.

`scripts/wild-corpus.sh` keeps shallow clones of fourteen well-known public
Zig projects (Ghostty, TigerBeetle, ZLS, Roc and others) in `.wild/`, which
git ignores and the walk skips, and prints their directories, so a rule is
also measured on code nobody here wrote:
`scripts/corpus-diff.sh --base main $(scripts/wild-corpus.sh)`. A clone
already there is used as it is; `--update` fetches each project's latest
commit.

### Checking a rule's guards

`scripts/guardcheck.sh test/guards/leak.txt` takes away each of a rule's
guards in turn, what keeps a report out, and runs `zig build test`, so a
rule change shows that a test holds to every guard it has: with the guard
gone, a test must fail. It prints the tests that fail and the findings
that change, and exits 1 for a guard no test notices, an edit that does
not apply, or one that does not build. A guards file in `test/guards/`
lists a rule's guards, each a label and the edit that removes it as exact
lines, `-` for what is there and `+` for what replaces it, so when a guard
is rewritten its edit fails to apply rather than passing unchecked.
`zig build test` checks the cheap half of that for every rule at once: a
guard whose `-` lines are not in the file it names exactly once fails a
test (`src/guards.zig`), so a change that rewords a guarded line says so
where it is made, and not at the next run of the script on that rule. It
also fails for a rule with no guards file.
