---
title: skipped
parent: Rules
---

# skipped

A test that skips with `return error.SkipZigTest` while an `errdefer` that
prints or logs is in scope, or that skips without saying so, by a bare
`return`.

```zig
test "the probe reports the limit" {
    const out = try probe(std.testing.allocator);
    defer std.testing.allocator.free(out);
    errdefer std.debug.print("probe printed:\n{s}\n", .{out});
    if (std.mem.startsWith(u8, out, "skipped")) return error.SkipZigTest;
    try std.testing.expectEqualStrings("limit: 64\n", out);
}
```

A skip is an error return, so every `errdefer` in scope runs on it. The
`errdefer` above is there to show what the probe printed when the
assertion fails, and it shows it for a test that only skipped too. The
test runner counts the test skipped, but what it printed is the test's
stderr, and `zig build test` shows that with a `failed command:` line
under a run that passes. A project that wants a passing run to print
nothing fails its own check on any machine where the skip is taken.

Through `std.log.err` it is worse: the test runner counts an error logged
as a failure, so a test that only skipped fails the run:

```
error: 'skip_test.test.logs' logged 1 errors:
       [default] (err): state 1
failed command: ./.zig-cache/o/.../test --cache-dir=./.zig-cache --seed=0x517d3eb8 --listen=-

Build Summary: 1/3 steps succeeded (1 failed); 0/2 tests passed (2 skipped)
```

Test for the skip and return it before the `errdefer` is set. An
`errdefer` cannot tell a skip from a failure: Zig 0.17 gives it no
capture of the error (`errdefer |err|` does not parse).

```zig
if (std.mem.startsWith(u8, out, "skipped")) return error.SkipZigTest;
errdefer std.debug.print("probe printed:\n{s}\n", .{out});
```

The other way round is a skip nobody is told of
([#439](https://github.com/kmoneil/zigvet/issues/439)):

```zig
test "postgres: a login waits for the row's lock" {
    if (dialect != .postgres) return;
    ...
}
```

On SQLite the test runs nothing, and the runner counts it passed:

```
1/2 locks.test.postgres: a login waits for the row's lock...OK
2/2 locks.test.postgres: the same, said as a skip...SKIP
1 passed; 1 skipped; 0 failed.
```

"All tests passed" then covers a test that did not run, and nothing a run
prints says which. `return error.SkipZigTest;` has it counted apart.

## What skipped reports

A `return error.SkipZigTest`, in a test or in a function, with an
`errdefer` before it in a block around it, in the same function, whose
expression calls `std.debug.print`, `std.log.err` or `std.log.warn`. The
call may be written straight or through names the file declares:
`const log = std.log.scoped(.db);` and `log.err(...)`, `const print =
std.debug.print;`, `@import("std").debug.print`, `std.log.default.warn`.
A skip from a `catch` (`probe() catch return error.SkipZigTest`) is one,
and so is one in a loop or an `if` inside the block. The report is on the
return, and names the `errdefer` nearest it that logs an error, or else
the nearest that prints.

And a `return` with no value that a `test` leaves by before it has tested
anything: the branch of an `if` with no `else` and no capture, alone or
at the end of a block that tests nothing first (`{
std.debug.print("no database\n", .{}); return; }`), among the test's own
statements, before the first of them that holds a `try` or a call of a
function named `expect...`, and with such a statement after it. A `try`
in the `if`'s own condition is a probe, not the test
(`if (!try reachable()) return;`).

Not reported:

- a `return` after the test has tested something, which ends it early
  with what came before still checked;
- a test that tests nothing after it either, by `try` or `expect...`: a
  `test { ... }` that only names what to analyse, or checks at compile
  time, has nothing to skip;
- a bare `return` in a function, a loop or a nested block, or in an `if`
  with an `else` or a capture;
- an `errdefer` that frees, closes, or does anything but print, which a
  skip should run just as a failure does;
- `std.log.info` and `std.log.debug`, which print nothing at the test
  runner's default log level, `.warn`;
- a `defer` that prints, which prints on a pass too, so it is meant to;
- an `errdefer` after the skip, or in a block that ended before it, or in
  a function around the one the skip returns from;
- a skip that comes from a call (`try requireNetwork();`), whose errors
  zigvet does not follow;
- a function the file declares under another name that prints, such as
  `errdefer dump(state)`.

## The report

```
path:line:col: skipped: `return error.SkipZigTest` runs the `errdefer` on line <n>, which calls `<call>`: a skip is an error return, so a test that only skips prints what was meant for a failure, and `zig build test` shows it with a `failed command:` line on a run that passes
    hint: test for the skip and return it before the `errdefer` is set: an `errdefer` cannot tell a skip from a failure
```

For `std.log.err`: "a skip is an error return, and the test runner fails
a run that logs an error, so a test that only skips fails it".

For a bare `return`:

```
path:line:col: skipped: this `return` leaves the test when `<condition>`, before it has tested anything, and the test runner counts it passed, not skipped: nothing a run prints says the test did not run
    hint: say it is skipped, `return error.SkipZigTest;`, which the runner counts apart from the tests that passed
```

## Found in real code

skipped was written for an application's test
([#382](https://github.com/kmoneil/zigvet/issues/382)) of a sandboxed
probe, which skips on a system whose descriptor limit is too low for
what it tests. Its `errdefer` printed the probe's output for a failed
assertion, and printed it on every machine where the test skipped, so
the project's check that a passing run prints nothing failed there.

Over Zig 0.17.1's standard library and compiler sources, eleven
application repos and fourteen well-known public Zig projects it reports
that one alone. The test beside it in the same file skips before its
`errdefer` is set, and is not reported.

The bare `return` came from two tests of lock ordering in a database
driver ([#439](https://github.com/kmoneil/zigvet/issues/439)), which
left on the first line under the default database, where the lock they
test does not exist. Thirteen other files in that tree said it as a skip,
and the two were the only tests of the ordering. Over the same code as
above it reports 40: eight in Zig 0.17.1's standard library (a test for
Windows alone, or not for a single-threaded build), four in two
application repos, and 28 in four of the public projects, 23 of them in a
compiler whose tests of its debug-only counters leave so in a release
build. Read without asking that the test go on to test something, it
gave seven more, each a `test` that only names what to analyse.

[All rules](index.md)
