# zigvet

[![ci](https://github.com/kmoneil/zigvet/actions/workflows/ci.yml/badge.svg)](https://github.com/kmoneil/zigvet/actions/workflows/ci.yml)
[![release](https://img.shields.io/github/v/release/kmoneil/zigvet)](https://github.com/kmoneil/zigvet/releases/latest)
[![zig](https://img.shields.io/badge/zig-0.17.1-f7a41d)](https://ziglang.org/download/)
[![docs](https://img.shields.io/badge/docs-kmoneil.github.io%2Fzigvet-blue)](https://kmoneil.github.io/zigvet/)
[![license](https://img.shields.io/github/license/kmoneil/zigvet)](LICENSE)

**Things Zig compiles that are wrong.**

zigvet reads your `.zig` files with `std.zig.Ast`, the compiler's own
parser, and reports code the compiler accepts in every build mode that is
almost certainly a bug: a slice of a dead stack frame handed back to the
caller, a double free on an error path, a lock still held after a failure,
a buffered writer never flushed, tests that never run. `go vet` is the
closest analog: not style, which `zig fmt` and the existing linters cover,
but silent wrongness.

- **Fifty-two rules.** Thirty-six have found real bugs: in Zig's own standard
  library and compiler, in well-known open-source Zig projects, and in
  application code.
- **Syntax only.** No build, no configuration. It reads Zig's standard
  library and compiler, 650,000 lines, in under a second.
- **Quiet when there is nothing to say,** as `zig fmt --check` is, and
  fails the build when there is.

## A quick look

```zig
pub fn scopesFor(scope: Scope, asked: []const []const u8) []const []const u8 {
    return if (scope == .monitoring) &.{Scope.monitoring.url()} else asked;
}
```

```console
$ zigvet src
src/auth.zig:14:38: escape: anonymous array made here leaves scopesFor through return
    hint: make it comptime-known (`comptime` on the runtime elements) or a container-level const
```

`Scope.monitoring.url()` is a call, so the array is built at run time, in
`scopesFor`'s own frame, and the slice it returns points into memory the
next call writes over. Zig 0.17.0 compiles this without a diagnostic in
every mode. This exact code shipped, passed its tests for two days, and
failed only when an unrelated `std.debug.print` happened to overwrite the
stack slot. The fix is one word: `&.{comptime Scope.monitoring.url()}`.

## Install

| Where | How |
|---|---|
| macOS, Linux | `brew install kmoneil/tap/zigvet` |
| Windows | `scoop bucket add kmoneil https://github.com/kmoneil/scoop-bucket` then `scoop install kmoneil/zigvet` |
| Anywhere | a binary from the [latest release](https://github.com/kmoneil/zigvet/releases/latest) |
| From source | `zig build -Doptimize=safe` with Zig 0.17.1, which leaves it in `zig-out/bin/` |

Homebrew and Scoop move to each release by themselves, after checking every
file's build provenance. Each release carries a binary for Linux, macOS and
Windows on x86-64 and arm64, named
`zigvet-<linux|darwin|windows>-<amd64|arm64>` (`.exe` on Windows), with
`SHA256SUMS` and a build-provenance attestation for every file.

<details>
<summary>Verify a download, or rebuild a release yourself</summary>

On an Apple-silicon Mac, for example:

```sh
curl -fLO https://github.com/kmoneil/zigvet/releases/latest/download/zigvet-darwin-arm64
curl -fLO https://github.com/kmoneil/zigvet/releases/latest/download/SHA256SUMS
shasum -a 256 --check --ignore-missing SHA256SUMS
gh attestation verify zigvet-darwin-arm64 --repo kmoneil/zigvet
chmod +x zigvet-darwin-arm64 && mv zigvet-darwin-arm64 /usr/local/bin/zigvet
```

A binary downloaded with a browser on macOS is quarantined; clear it with
`xattr -d com.apple.quarantine zigvet`. `curl` does not set the flag.

From v0.2.1 on, releases are also reproducible: a tag built with the Zig
its `build.zig.zon` names as `minimum_zig_version`, from ziglang.org, gives
the same bytes wherever it is built, so a release can be checked without
trusting the workflow that made it. That is the Zig its CI and release ran
(0.17.0 up to v0.24.0, 0.17.1 after); another Zig gives other bytes, and so
can the same version built elsewhere. Homebrew's Zig, built against its own
LLVM, writes `Linker: Homebrew LLD` into the two Linux binaries where the
release has `Linker: LLD`, so those two say FAILED while the macOS and
Windows ones match (`strings -a zigvet-linux-arm64 | grep Linker:` shows
which). CI builds every change on two hosts and compares them: x86-64 Linux
and arm64 Linux for now, macOS being left out while GitHub is short of
runners for it. To check one yourself:

```sh
git clone --depth 1 --branch <tag> https://github.com/kmoneil/zigvet && cd zigvet
grep minimum_zig_version build.zig.zon   # the Zig to build it with
zig build release && cd zig-out/release
curl -fLO https://github.com/kmoneil/zigvet/releases/download/<tag>/SHA256SUMS
shasum -a 256 --check SHA256SUMS
```

The release binaries carry no debug info, since it holds the paths of the
machine that built them, so a panic prints its message but not a symbolized
stack trace.

</details>

## Usage

```sh
zigvet .                          # every .zig file under here
zigvet src build.zig              # some directories and files
zigvet --summary src              # and say what was checked
zigvet --format github src        # annotate a pull request in CI
```

```
zigvet [--exclude <path>]... [--format <text|github|json>] [--summary] <path>...
zigvet skill [<rule>... | --all | --install <dir>]
zigvet --version | --help
```

A file is checked whatever its extension. A directory is walked for `.zig`
files, skipping hidden files and directories, `zig-out` and `zig-pkg`.
Paths print cleaned (`./src/a.zig` as `src/a.zig`), and a file reached
more than one way is checked once. A file that does not parse is reported
with the error `zig ast-check` gives for it.

| Option | Does |
|---|---|
| `--exclude <path>` | Skips a file or directory; may be given more than once. It is matched against paths as zigvet prints them, so name it relative to the current directory: `zigvet . --exclude _tmp` leaves out a scratch directory, or a second worktree checked out inside it. |
| `--format text` | The default: `path:line:col: rule: message`, then the hint on its own line. |
| `--format github` | GitHub Actions workflow commands, so each report lands on the pull request's diff. |
| `--format json` | One JSON array, an object per report, for other tools. |
| `--summary` | Ends the run with one line on stderr, in every format, saying how many files were checked and what each rule reported. |

`--summary` is off by default, so a clean run prints nothing and a lint
step stays quiet. Turn it on where a zero has to be trusted, such as CI
after an upgrade: it tells a run over 354 files from a run over 3.

```
zigvet: checked 354 files, no findings
zigvet: checked 41 files, 3 findings (escape 1, refill 2)
```

**Exit status:** 0 if nothing was reported, 1 if a finding or parse error
was, 2 on a usage error or a path that could not be read or holds no
`.zig` file to check. So a lint step aimed at a directory whose Zig has
moved fails rather than passing with nothing checked. A file nested
thousands of levels deep, which only a generated or a hostile one is,
would overflow the stack of the parser: it is named on stderr and not
checked, and the run goes on to the rest and exits 2.

<details>
<summary>What the github and json formats look like</summary>

```
::error file=src/kms/fake_kms.zig,line=1297,col=54,title=zigvet escape::result of a call made here leaves rawOf through return. hint: return the value itself, have the caller pass in the memory, or allocate it
```

```json
[
{"path":"src/a.zig","line":2,"column":12,"rule":"escape","message":"anonymous array made here leaves f through return","hint":"make it comptime-known (`comptime` on the runtime elements) or a container-level const"}
]
```

`rule` is the rule's name, `allow` for an allow comment that suppresses
nothing, or `error` for a parse error, which has no hint (`null`). The
reports, their order and the exit status are the same in every format.
Findings go to stdout, in path order and then source order; a message
about the run itself, such as a path that could not be read, goes to
stderr as text.

</details>

## The rules

Each rule is one word for what it catches. Its page shows the bug, why it
goes wrong, exactly what the rule reports and leaves alone, and what it
found in real code.

### Dangling pointers

| Rule | Catches | What goes wrong |
|---|---|---|
| [escape](docs/rules/escape.md) | A pointer or slice into stack memory that leaves the function that made it | The caller reads memory the next call writes over |
| [freed](docs/rules/freed.md) | A function that returns what its own `defer` frees, a `std.json` value parsed out of it, or a method's result that what it frees holds (`return call.finish();` under `defer call.deinit();`); an arena reset inside a loop over memory allocated from it | The caller, or the loop's next turn, reads freed memory |
| [grow](docs/rules/grow.md) | A pointer into a list's items or a reader's buffer, kept across a call that can move them | The pointer reads freed memory once the list grows, or other bytes once the reader refills |
| [copy](docs/rules/copy.md) | A `std.Io.Writer` or `Reader` interface copied out of the struct it belongs to | The first flush reads whatever sits next to the copy as its parent, and crashes |
| [gone](docs/rules/gone.md) | A value read through after a statement earlier in its block released it (`s.destroy();`, then `s.id`; `list.deinit(gpa);`, then `list.append`) | It reads freed memory: Debug faults or reads what the allocator wrote over it, and a release build often reads the right value by luck |

### Error paths: double frees, leaks, held locks

These go wrong when something fails part way, the path tests seldom take.
Three need no failure: twice, for a release written out under a plain
`defer`; unclosed, for a file never closed at all; and stale, for an
allocator copied while the original goes on allocating.

| Rule | Catches | What goes wrong |
|---|---|---|
| [refill](docs/rules/refill.md) | A place freed, then given new memory by something that can fail first | The place still holds the freed memory, and `deinit` or the function's own `defer` frees it again |
| [owner](docs/rules/owner.md) | One allocation freed by two errdefers: the caller's, and the one in the function it hands it to | Freed twice |
| [kept](docs/rules/kept.md) | An `errdefer` that frees what the function has already stored where its caller keeps it | The caller's `deinit` frees it again |
| [handed](docs/rules/handed.md) | An `errdefer` that frees a local, still armed after a call hands the local to a value whose own errdefer'd release frees it | Both run when a later step fails: freed twice |
| [torn](docs/rules/torn.md) | An optional or union built in place by an initializer that can fail | It is left set over what was never made, and `deinit` frees that |
| [twice](docs/rules/twice.md) | A deferred release also written out by hand: an errdefer's on a path that then fails, a defer's wherever its block is then left | Freed or closed twice |
| [sweep](docs/rules/sweep.md) | A loop that frees what a list holds, can fail part way, and empties the list only after it | The list still holds what was freed |
| [unlock](docs/rules/unlock.md) | A lock taken, then something that can fail before the unlock, with no `defer` | The lock stays held, and the next `lock` waits for good |
| [leak](docs/rules/leak.md) | A local released later in its block, by hand or by a `defer` or `errdefer` written there, with something that can fail between | The release never runs |
| [shallow](docs/rules/shallow.md) | `errdefer gpa.destroy(p)`, then `p.* = try f(gpa, ...)` (or `p.x = ...`), a fill given the same allocator, then a step that can fail before any `errdefer` that releases what `p` holds | The errdefer frees the box `create` made, not what the fill put in it: when the later step fails, everything the value owns leaks |
| [unclosed](docs/rules/unclosed.md) | A file or directory opened into a local and never closed, returned, stored or handed to a call (`const file = try dir.openFile(io, name, .{});` in a loop) | Each call leaks a descriptor, and once enough are open an open somewhere else fails with `error.ProcessFdQuotaExceeded` |
| [stale](docs/rules/stale.md) | An `ArenaAllocator` or `FixedBufferAllocator` copied by value, then allocated from through the original (`.{ .arena = arena, .keys = try keysOf(a) }` with `a` from `arena.allocator()`) | The copy never learns of it: freeing the copy leaks an arena's new buffer, and a fixed buffer allocator's copy hands out the same bytes again |
| [orphan](docs/rules/orphan.md) | An allocation made in the arguments of a call that can fail (`try list.append(gpa, try gpa.dupe(u8, s))`), or in an initializer with a failure after it (`.{ .a = try gpa.dupe(u8, x), .b = try gpa.dupe(u8, y) }`) | When what follows fails nothing has a name for it, and an `errdefer` after the initializer never runs: the copy leaks, and a thread spawned that way is left neither joined nor detached |

### Errors swallowed

| Rule | Catches | What goes wrong |
|---|---|---|
| [cancel](docs/rules/cancel.md) | In a task's loop, an `Io` call whose error is dropped with `catch {}` or `catch continue`; anywhere, a wait whose error is returned as another (`io.sleep(...) catch return error.Timeout`), or any `Io` call's in a function whose error set is written out; a wait answered with a value (`lock(io) catch return false`) | `error.Canceled` comes once, so the loop runs on and the cancel waits for good; renamed, a canceled task says it timed out and its caller retries; answered, the caller is told the wait finished and its loop runs on past the cancel |
| [lost](docs/rules/lost.md) | `catch {}` or `catch return` on a call that adds to a list or a map the caller keeps (`r.refs.append(gpa, id) catch {}`), in a function that can return the error itself, or in one of the file's own whose callers all can | When memory runs out the item is not added, nothing says so, and what the caller goes on with looks complete |
| [fit](docs/rules/fit.md) | A number printed into a buffer too small for it, under `catch unreachable` | A panic in Debug and ReleaseSafe, undefined behavior in ReleaseFast |

### Silently wrong results

| Rule | Catches | What goes wrong |
|---|---|---|
| [alias](docs/rules/alias.md) | An anonymous initializer assigned to a place that it reads after storing to it | `ext = .{ ext[1], ext[0] }` gives `{ ext[1], ext[1] }`, and `e = .{ .pair = f(e) }` hands `f` an `e` already tagged `.pair`, as `v.size = .{ .px = f(v.*) }` does a `v` |
| [flush](docs/rules/flush.md) | A buffered file or stream writer, written to and never flushed | What is left in the buffer never arrives |
| [positional](docs/rules/positional.md) | A writer on stdout or stderr, or a reader on stdin, made positional (`writer`, `File.Writer.init`, `reader`) | Redirected to a file it writes from byte 0, over what else is written there: `prog > log 2>&1` comes out garbled; a reader reads again what was read before it |
| [wipe](docs/rules/wipe.md) | A local wiped with `@memset` as the last thing done with it | Release builds drop the store, and the secret stays in memory |
| [buckets](docs/rules/buckets.md) | A std `HashMap`'s `capacity()` compared with a count of items, to decide whether an insert that assumes capacity has room | `capacity()` counts buckets, of which the map fills 80%: the test passes with no room, and `putAssumeCapacity` panics in Debug, undefined behavior in ReleaseFast |
| [hollow](docs/rules/hollow.md) | An optional given `@as(T, undefined)` of a pointer, a slice or an error set, then unwrapped in place (`dst.* = @as([]const u8, undefined);`, then `&dst.*.?`); or any optional given a bare `undefined`, then unwrapped | Its null is in the payload's bits, which this leaves undefined: Debug passes, and ReleaseSafe reads it as null and loses what was written through it. A bare `undefined` leaves any optional's null undefined: Debug reads a `?u32` as null, and `.?` panics |
| [unset](docs/rules/unset.md) | A struct made by `create` and filled field by field, a field with a default never set (`const t = try gpa.create(Thing); t.count = n; return t;` with `extra: ?Extra = null` in `Thing`); an array made `undefined`, read in the `catch` of the call that was to fill it | Only a struct literal applies a default, so the field holds whatever bytes the allocator gave: Debug's 0xaa fill reads as `null` and tests pass, while ReleaseFast reads the old bytes; the slots a failed fill did not reach are undefined, and `{t}` of one is unchecked in every mode |
| [nameless](docs/rules/nameless.md) | `@tagName`, or a `{t}` that prints with it, on a value of an enum left open with `_` (`@tagName(code)` with `Code = enum(u8) { ok = 0, cancel = 8, _ }`) | A value the enum has no name for, which the `_` is there to hold, panics with `invalid enum value`; in ReleaseFast `{t}` prints another tag's name |
| [lenient](docs/rules/lenient.md) | A Content-Length, a chunk size, a percent-escape, an XML character reference or a field of a date or a time read with `parseInt` and no check that it is digits (`parseInt(u64, header_value, 10)` after `eqlIgnoreCase(name, "content-length")`, `parseInt(u8, s[i + 1 .. i + 3], 16)` after `s[i] == '%'`, `parseInt(i64, text[5..7], 10)` after `text[4] != '-'`) | It takes `+5`, `0_5` and `-0` where the standard allows digits alone, so a reader beside it that refuses them or reads them otherwise sees another message, URL, document or time: request smuggling, for HTTP |
| [unseen](docs/rules/unseen.md) | `@hasDecl(T, "name")` where `T`, a type of the file (`@This()`, `Shape`), or one that a function of the file is given or is given a value of (`Sized(Shape)`, `draw(Shape{})`), declares `name` without `pub`; a `jsonStringify`, `jsonParse` or `jsonParseFromValue` a type declares without `pub`, which `std.json` asks for the same way | Since Zig 0.17 `@hasDecl` sees only `pub` declarations, in its own file and inside the type too: the test is always false and what it guards never runs, with nothing said, and a value whose `jsonStringify` was to mask it is written in full |

### Data races

| Rule | Catches | What goes wrong |
|---|---|---|
| [race](docs/rules/race.md) | A container-level optional tested by value (`g == null`, `if (g) \|v\|`) when what it holds has a lock or atomics in it | Debug copies all of it to read the tag, a plain read racing other threads' atomic writes, and ThreadSanitizer reports it |

### Arithmetic

| Rule | Catches | What goes wrong |
|---|---|---|
| [wrap](docs/rules/wrap.md) | A test for unsigned wraparound after a plain `+` (`end < start` after `end = start + n`) | `+` panics rather than wraps, so the test is never true: on wasm32 the input it was written for panics |
| [narrow](docs/rules/narrow.md) | A `u8` or `u16` offset plus a constant as an index (`sub[offset + 4 ..]`) or a call's `usize` argument (`hsd.ensure(len + 3)`), where the function widens, bounds-checks or slices with the offset elsewhere; or stored where a wider type is written (`const sum: u32 = a + 1;`, a field declared `u32`), or given to a call that names one (`writeInt(u32, out, 48000 * x, .little)`) | Computed in the narrow type, it overflows at 0xFFFC though the widened check passed, or at the one value the wider place was written to hold: a panic, or the wrong bytes in ReleaseFast |
| [counter](docs/rules/counter.md) | A `u8` or `u16` counter, or one set to `@min(x, N)` with no type written, stepped while it is less than the `.len` of the slice it walks (`while (level < line.len and line[level] == '#') level += 1`) | The test still holds at 255, so the step overflows on a longer slice: a panic, or in ReleaseFast a loop that may never end |
| [remainder](docs/rules/remainder.md) | A remainder taken by hand from a floor division of a signed parameter (`t - @divFloor(t, 86400) * 86400`) | The product overflows for a `t` near the type's minimum, where `@mod` gives the answer: a panic, or undefined behavior in ReleaseFast, one odd timestamp away |
| [parsed](docs/rules/parsed.md) | An `i64`, `isize` or `i128` from `parseInt` in a plain `-` or `+` with nothing bounding it first (`now_s - at`, `at` parsed from a header) | One of the type's two ends overflows whatever the other operand is, and the text's writer picks it: a remote panic, or a wrapped result in ReleaseFast |
| [digits](docs/rules/digits.md) | `n = n * 10 + (c - '0')` in a loop over a text from outside the function, with nothing that bounds how many digits there are | Whoever writes the text picks how many there are, and enough of them (20 for a `u64`) overflow: a panic, or a wrong number in ReleaseFast. `parseInt` returns `error.Overflow` for the same text |
| [backward](docs/rules/backward.md) | `for (1..s.len)`, or from any number above 0, over a slice from outside the function that may be shorter, with nothing before the loop that rules it out | It reads as if an empty slice were no turns, and a test with one item passes. The range is `1..0`, whose turns come to `0 - 1`: a panic, or some 2^64 turns past the end of the slice in ReleaseFast |
| [capped](docs/rules/capped.md) | `+`, `*` or `<<` by a constant or `@sizeOf(T)` straight on `@min(x, N)` (`2 * @min(h, 11)`, with N a number or an array's `.len`), or on a local set to it with no type written; a constant taken from `@max(x, N)` of a signed `x` past zero (`@max(len, 1) - 16`) | `@min` types it as the narrowest unsigned integer that holds N, a `u4` for 11, so `2 *` it overflows from 8: a panic, or a wrong value in ReleaseFast; a shift drops bits in every mode. `@max` with an N of 0 or more is unsigned, a `u63` of an `i64`, so what was to be negative overflows |
| [moot](docs/rules/moot.md) | A saturating `-\|` or `+\|` after an assert that rules out the case it saturates in (`x -\| 1` after `std.debug.assert(x != 0)`, or after `if (x == 0) unreachable;`) | The assert panics first in Debug and ReleaseSafe, and in ReleaseFast it is a promise the optimizer keeps by dropping the saturation: the case wraps, where the operator says 0 |
| [mixed](docs/rules/mixed.md) | `&`, `^` and `\|` mixed without parentheses, an `&` after a `\|` or a `^`, or a `^` after a `\|` (`0x80 \| x & 0x3f`) | Zig gives the three one precedence, left to right, so it is `(0x80 \| x) & 0x3f`, which loses the 0x80; C, Rust and Python bind `&` tightest and `\|` loosest, and read `0x80 \| (x & 0x3f)`. The compiler and `zig fmt` say nothing |
| [shifted](docs/rules/shifted.md) | A difference that is the left operand of a shift, with no parentheses (`total -\| server >> 10`) | A shift binds looser than `-`, so it is `(total -\| server) >> 10`, where a division by 1024 would take `server` alone. The compiler and `zig fmt` say nothing, and the number that comes out can be believed |

### Portability

| Rule | Catches | What goes wrong |
|---|---|---|
| [opath](docs/rules/opath.md) | A directory opened without `.iterate = true`, then listed, synced through its handle, or given new permissions or a new owner | Linux opens it with `O_PATH`, where each of those is `EBADF`: a panic in Debug and `error.Unexpected` otherwise, while the same code passes on macOS |
| [tail](docs/rules/tail.md) | `@call(.always_tail, ...)` with nothing before it that tests `builtin.zig_backend` | Zig's own x86_64 backend, the Debug default on x86_64 Linux, makes no tail calls: every Debug build there fails to compile, a library's consumers' too, while macOS and every release build pass |
| [overrun](docs/rules/overrun.md) | A pointer to a few bytes or numbers cast to a pointer to a vector of as many (`@as(*align(1) @Vector(8, u8), @ptrCast(dst[0..8]))`), or given to `std.mem.bytesAsValue` or `bytesToValue` for one, with nothing before it that tests `builtin.zig_backend` or the vector's `@sizeOf`; and the other way round, a slice of vectors cast to one of their numbers | Zig's own x86_64 backend, the Debug default on x86_64 Linux, moves 16 bytes for a vector of fewer: a store overwrites what comes after its memory, and a load faults where a mapping ends, while macOS and every release build pass. The vectors of a slice lie 16 apart there, and the padding is among the numbers |
| [seeded](docs/rules/seeded.md) | A function that makes a generator from a seed it is given and returns, or stores through a parameter, what it draws as a `usize` (`random.uintLessThan(usize, n)`), or by `enumValue` or `shuffle`, which draw an index as one | A `usize` takes 8 bytes from the generator on a 64-bit target and 4 on wasm32: the same seed gives other data there, so a digest of it differs and a seed that fails cannot be run again |

### Builds and tests

| Rule | Catches | What goes wrong |
|---|---|---|
| [cached](docs/rules/cached.md) | A build script that lists a directory, asks whether a path is there, runs a program, or reads the environment (`b.graph.environ_map.get("CC")`), to decide what to build, and never tells Zig's configure cache; a run step Zig caches, given a path as a plain string | A file added there, the path once it is made, what the program would print now, or the variable's new value is not built until something else changes the build; a checked run passes on what its last run saw |
| [unrun](docs/rules/unrun.md) | A file whose tests never run, because nothing the test build analyses refers to it; a test step on a file with no test | `zig build test` passes without them, or with "All 0 tests passed" |
| [hoard](docs/rules/hoard.md) | A fuzz target that keeps memory past one input, from an allocator the test runner does not check | It grows with every input until the run runs out of memory, and the leak check passes |
| [skipped](docs/rules/skipped.md) | A `return error.SkipZigTest` with an `errdefer` in scope that prints or logs (`errdefer std.debug.print(...)`, then `if (...) return error.SkipZigTest;`); or a test that skips by a bare `return` (`if (dialect != .postgres) return;`) | A skip is an error return, so the `errdefer` runs: a run that passes prints a `failed command:` block, and through `std.log.err` the run fails; a test that returns is counted passed, so nothing says it did not run |
| [untested](docs/rules/untested.md) | In a test, an `expect` that is the whole body of `if (x) \|v\|` with no `else`, where `x` is a `const` the test made and has said nothing of | When `x` is null nothing is expected, and the test passes: it goes on passing when what it tests is deleted |
| [unequal](docs/rules/unequal.md) | `expectEqual` or `expectEqualDeep` of an error and of something that is not one: an optional (`failure: ?Error`), an integer, a struct | The two are taken as an error union's error and its payload, so the test fails even when both hold the same error, saying `expected error.Invalid, found error.Invalid` |

## Allowing a report

For a report zigvet gets wrong, say so in the comment lines directly above
the reported line, naming the rule and giving a reason:

```zig
// zigvet: allow escape only called at comptime, from the build script
return &.{Scope.monitoring.url()};
```

The reason is required; an allow comment without one suppresses nothing.

Every allow comment has to suppress something. One that does not is
reported itself, with why: nothing on the line below breaks its rule any
more, it names no rule zigvet has, it gives no reason, or it sits at the end
of the line it means instead of above it. It counts toward the exit status
like a finding, so an allow cannot outlive the code it excused and then
excuse whatever is written there next.

## Use it in a build

Add zigvet to `build.zig.zon`, pinned to a release tag, with `zig fetch
--save git+https://github.com/kmoneil/zigvet#v0.76.0`, then give `build.zig`
a lint step, the way `zig fmt --check` is used:

```zig
const zigvet = b.dependency("zigvet", .{
    .target = b.graph.host,
    .optimize = .safe,
});
const vet = b.addRunArtifact(zigvet.artifact("zigvet"));
vet.setCwd(b.path("."));
vet.addArgs(&.{"src"});
b.step("lint", "Report code that compiles but is wrong").dependOn(&vet.step);
```

`zig build lint` then fails when zigvet reports anything. zigvet's own
`zig build lint` is the same step run over its `src/`.

## Clobber the stack in tests

A function that returns a slice of its own frame passes a test that reads
the slice straight away, because nothing has written over that memory yet.
That is how the bug at the top passed its test for two days.
`clobberStack()` writes over the stack the returned frame used, so the same
test fails at once:

```zig
const zigvet = @import("zigvet");

test "scopesFor asks for read-only Monitoring" {
    const got = Auth.scopesFor(.monitoring, &asked);
    zigvet.clobberStack();
    try std.testing.expectEqualStrings(monitoring_read_url, got[0]);
}
```

Give the test module the import in `build.zig`, from the same dependency as
the lint step:

```zig
tests.root_module.addImport("zigvet", zigvet.module("zigvet"));
```

Since v0.2.0. It finds the bug only in a function a test calls, and is
dependable only in a Debug build (the default for `zig build test`): an
optimized build may turn a read of a dead frame into anything. The escape
rule finds the shapes it knows in any function, so the two are worth
having together.

## For AI agents

`zigvet skill` prints what an AI agent needs to work with zigvet: the
loop, each rule in a line, how to add it to a build, and what to do with
a finding that looks wrong. `zigvet skill <rule>` prints a rule's part:
what it catches, the smallest code that trips it, and the fix. A finding
names its rule, so an agent reads the parts it needs and not every one. It
is built into the binary, and zigvet's tests run every example in it.

```sh
zigvet skill                       # the short guide
zigvet skill escape twice          # those rules' parts
zigvet skill --all                 # the whole guide
zigvet skill --install ~/.skills   # write ~/.skills/zigvet/SKILL.md
```

What `--install` writes has the agent run `zigvet skill`, so it is never
older than the zigvet installed.

To check a directory named `skill`, name it `./skill`.

## What a rule has to be

The code compiles clean in every build mode and is still wrong. If the
compiler, `zig fmt` or an existing linter already catches it, it is not a
zigvet rule, and nor is code that is right but larger or slower than it
could be. [CONTRIBUTING.md](CONTRIBUTING.md) has the rest: the tests, the
case corpus, and how a rule is measured on real code before it lands.

## License

Apache-2.0; see [LICENSE](LICENSE).
