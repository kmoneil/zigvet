---
title: Rules
nav_order: 2
has_children: true
has_toc: false
---

# The rules

Each rule is one word for what it catches. Its page shows the bug, why it
goes wrong, exactly what the rule reports and leaves alone, and what it
found in real code.

## Dangling pointers

| Rule | Catches | What goes wrong |
|---|---|---|
| [escape](escape.md) | A pointer or slice into stack memory that leaves the function that made it | The caller reads memory the next call writes over |
| [freed](freed.md) | A function that returns what its own `defer` frees, a `std.json` value parsed out of it, or a method's result that what it frees holds (`return call.finish();` under `defer call.deinit();`); an arena reset inside a loop over memory allocated from it | The caller, or the loop's next turn, reads freed memory |
| [grow](grow.md) | A pointer into a list's items or a reader's buffer, kept across a call that can move them | The pointer reads freed memory once the list grows, or other bytes once the reader refills |
| [copy](copy.md) | A `std.Io.Writer` or `Reader` interface copied out of the struct it belongs to | The first flush reads whatever sits next to the copy as its parent, and crashes |
| [gone](gone.md) | A value read through after a statement earlier in its block released it (`s.destroy();`, then `s.id`; `list.deinit(gpa);`, then `list.append`) | It reads freed memory: Debug faults or reads what the allocator wrote over it, and a release build often reads the right value by luck |

## Error paths: double frees, leaks, held locks

These go wrong when something fails part way, the path tests seldom take.
Three need no failure: twice, for a release written out under a plain
`defer`; unclosed, for a file never closed at all; and stale, for an
allocator copied while the original goes on allocating.

| Rule | Catches | What goes wrong |
|---|---|---|
| [refill](refill.md) | A place freed, then given new memory by something that can fail first | The place still holds the freed memory, and `deinit` or the function's own `defer` frees it again |
| [owner](owner.md) | One allocation freed by two errdefers: the caller's, and the one in the function it hands it to | Freed twice |
| [kept](kept.md) | An `errdefer` that frees what the function has already stored where its caller keeps it | The caller's `deinit` frees it again |
| [handed](handed.md) | An `errdefer` that frees a local, still armed after a call hands the local to a value whose own errdefer'd release frees it | Both run when a later step fails: freed twice |
| [torn](torn.md) | An optional or union built in place by an initializer that can fail | It is left set over what was never made, and `deinit` frees that |
| [twice](twice.md) | A deferred release also written out by hand: an errdefer's on a path that then fails, a defer's wherever its block is then left | Freed or closed twice |
| [sweep](sweep.md) | A loop that frees what a list holds, can fail part way, and empties the list only after it | The list still holds what was freed |
| [unlock](unlock.md) | A lock taken, then something that can fail before the unlock, with no `defer` | The lock stays held, and the next `lock` waits for good |
| [leak](leak.md) | A local released later in its block, by hand or by a `defer` or `errdefer` written there, with something that can fail between | The release never runs |
| [shallow](shallow.md) | `errdefer gpa.destroy(p)`, then `p.* = try f(gpa, ...)` (or `p.x = ...`), a fill given the same allocator, then a step that can fail before any `errdefer` that releases what `p` holds | The errdefer frees the box `create` made, not what the fill put in it: when the later step fails, everything the value owns leaks |
| [unclosed](unclosed.md) | A file or directory opened into a local and never closed, returned, stored or handed to a call (`const file = try dir.openFile(io, name, .{});` in a loop) | Each call leaks a descriptor, and once enough are open an open somewhere else fails with `error.ProcessFdQuotaExceeded` |
| [stale](stale.md) | An `ArenaAllocator` or `FixedBufferAllocator` copied by value, then allocated from through the original (`.{ .arena = arena, .keys = try keysOf(a) }` with `a` from `arena.allocator()`) | The copy never learns of it: freeing the copy leaks an arena's new buffer, and a fixed buffer allocator's copy hands out the same bytes again |
| [orphan](orphan.md) | An allocation made in the arguments of a call that can fail (`try list.append(gpa, try gpa.dupe(u8, s))`), or in an initializer with a failure after it (`.{ .a = try gpa.dupe(u8, x), .b = try gpa.dupe(u8, y) }`) | When what follows fails nothing has a name for it, and an `errdefer` after the initializer never runs: the copy leaks, and a thread spawned that way is left neither joined nor detached |

## Errors swallowed

| Rule | Catches | What goes wrong |
|---|---|---|
| [cancel](cancel.md) | In a task's loop, an `Io` call whose error is dropped with `catch {}` or `catch continue`; anywhere, a wait whose error is returned as another (`io.sleep(...) catch return error.Timeout`), or any `Io` call's in a function whose error set is written out | `error.Canceled` comes once, so the loop runs on and the cancel waits for good; renamed, a canceled task says it timed out and its caller retries |
| [lost](lost.md) | `catch {}` or `catch return` on a call that adds to a list or a map the caller keeps (`r.refs.append(gpa, id) catch {}`), in a function that can return the error itself, or in one of the file's own whose callers all can | When memory runs out the item is not added, nothing says so, and what the caller goes on with looks complete |
| [fit](fit.md) | A number printed into a buffer too small for it, under `catch unreachable` | A panic in Debug and ReleaseSafe, undefined behavior in ReleaseFast |

## Silently wrong results

| Rule | Catches | What goes wrong |
|---|---|---|
| [alias](alias.md) | An anonymous initializer assigned to a place that it reads after storing to it | `ext = .{ ext[1], ext[0] }` gives `{ ext[1], ext[1] }`, and `e = .{ .pair = f(e) }` hands `f` an `e` already tagged `.pair`, as `v.size = .{ .px = f(v.*) }` does a `v` |
| [flush](flush.md) | A buffered file or stream writer, written to and never flushed | What is left in the buffer never arrives |
| [positional](positional.md) | A writer on stdout or stderr, or a reader on stdin, made positional (`writer`, `File.Writer.init`, `reader`) | Redirected to a file it writes from byte 0, over what else is written there: `prog > log 2>&1` comes out garbled; a reader reads again what was read before it |
| [wipe](wipe.md) | A local wiped with `@memset` as the last thing done with it | Release builds drop the store, and the secret stays in memory |
| [buckets](buckets.md) | A std `HashMap`'s `capacity()` compared with a count of items, to decide whether an insert that assumes capacity has room | `capacity()` counts buckets, of which the map fills 80%: the test passes with no room, and `putAssumeCapacity` panics in Debug, undefined behavior in ReleaseFast |
| [hollow](hollow.md) | An optional given `@as(T, undefined)` of a pointer, a slice or an error set, then unwrapped in place (`dst.* = @as([]const u8, undefined);`, then `&dst.*.?`); or any optional given a bare `undefined`, then unwrapped | Its null is in the payload's bits, which this leaves undefined: Debug passes, and ReleaseSafe reads it as null and loses what was written through it. A bare `undefined` leaves any optional's null undefined: Debug reads a `?u32` as null, and `.?` panics |
| [unset](unset.md) | A struct made by `create` and filled field by field, a field with a default never set (`const t = try gpa.create(Thing); t.count = n; return t;` with `extra: ?Extra = null` in `Thing`); an array made `undefined`, read in the `catch` of the call that was to fill it | Only a struct literal applies a default, so the field holds whatever bytes the allocator gave: Debug's 0xaa fill reads as `null` and tests pass, while ReleaseFast reads the old bytes; the slots a failed fill did not reach are undefined, and `{t}` of one is unchecked in every mode |
| [nameless](nameless.md) | `@tagName`, or a `{t}` that prints with it, on a value of an enum left open with `_` (`@tagName(code)` with `Code = enum(u8) { ok = 0, cancel = 8, _ }`) | A value the enum has no name for, which the `_` is there to hold, panics with `invalid enum value`; in ReleaseFast `{t}` prints another tag's name |
| [lenient](lenient.md) | A Content-Length, a chunk size, a percent-escape, an XML character reference or a field of a date or a time read with `parseInt` and no check that it is digits (`parseInt(u64, header_value, 10)` after `eqlIgnoreCase(name, "content-length")`, `parseInt(u8, s[i + 1 .. i + 3], 16)` after `s[i] == '%'`, `parseInt(i64, text[5..7], 10)` after `text[4] != '-'`) | It takes `+5`, `0_5` and `-0` where the standard allows digits alone, so a reader beside it that refuses them or reads them otherwise sees another message, URL, document or time: request smuggling, for HTTP |
| [unseen](unseen.md) | `@hasDecl(T, "name")` where `T`, a type of the file (`@This()`, `Shape`), or one that a function of the file is given or is given a value of (`Sized(Shape)`, `draw(Shape{})`), declares `name` without `pub`; a `jsonStringify`, `jsonParse` or `jsonParseFromValue` a type declares without `pub`, which `std.json` asks for the same way | Since Zig 0.17 `@hasDecl` sees only `pub` declarations, in its own file and inside the type too: the test is always false and what it guards never runs, with nothing said, and a value whose `jsonStringify` was to mask it is written in full |

## Data races

| Rule | Catches | What goes wrong |
|---|---|---|
| [race](race.md) | A container-level optional tested by value (`g == null`, `if (g) \|v\|`) when what it holds has a lock or atomics in it | Debug copies all of it to read the tag, a plain read racing other threads' atomic writes, and ThreadSanitizer reports it |

## Arithmetic

| Rule | Catches | What goes wrong |
|---|---|---|
| [wrap](wrap.md) | A test for unsigned wraparound after a plain `+` (`end < start` after `end = start + n`) | `+` panics rather than wraps, so the test is never true: on wasm32 the input it was written for panics |
| [narrow](narrow.md) | A `u8` or `u16` offset plus a constant as an index (`sub[offset + 4 ..]`) or a call's `usize` argument (`hsd.ensure(len + 3)`), where the function widens, bounds-checks or slices with the offset elsewhere; or stored where a wider type is written (`const sum: u32 = a + 1;`, a field declared `u32`), or given to a call that names one (`writeInt(u32, out, 48000 * x, .little)`) | Computed in the narrow type, it overflows at 0xFFFC though the widened check passed, or at the one value the wider place was written to hold: a panic, or the wrong bytes in ReleaseFast |
| [counter](counter.md) | A `u8` or `u16` counter, or one set to `@min(x, N)` with no type written, stepped while it is less than the `.len` of the slice it walks (`while (level < line.len and line[level] == '#') level += 1`) | The test still holds at 255, so the step overflows on a longer slice: a panic, or in ReleaseFast a loop that may never end |
| [remainder](remainder.md) | A remainder taken by hand from a floor division of a signed parameter (`t - @divFloor(t, 86400) * 86400`) | The product overflows for a `t` near the type's minimum, where `@mod` gives the answer: a panic, or undefined behavior in ReleaseFast, one odd timestamp away |
| [parsed](parsed.md) | An `i64`, `isize` or `i128` from `parseInt` in a plain `-` or `+` with nothing bounding it first (`now_s - at`, `at` parsed from a header) | One of the type's two ends overflows whatever the other operand is, and the text's writer picks it: a remote panic, or a wrapped result in ReleaseFast |
| [digits](digits.md) | `n = n * 10 + (c - '0')` in a loop over a text from outside the function, with nothing that bounds how many digits there are | Whoever writes the text picks how many there are, and enough of them (20 for a `u64`) overflow: a panic, or a wrong number in ReleaseFast. `parseInt` returns `error.Overflow` for the same text |
| [backward](backward.md) | `for (1..s.len)`, or from any number above 0, over a slice from outside the function that may be shorter, with nothing before the loop that rules it out | It reads as if an empty slice were no turns, and a test with one item passes. The range is `1..0`, whose turns come to `0 - 1`: a panic, or some 2^64 turns past the end of the slice in ReleaseFast |
| [capped](capped.md) | `+`, `*` or `<<` by a constant or `@sizeOf(T)` straight on `@min(x, N)` (`2 * @min(h, 11)`, with N a number or an array's `.len`), or on a local set to it with no type written; a constant taken from `@max(x, N)` of a signed `x` past zero (`@max(len, 1) - 16`) | `@min` types it as the narrowest unsigned integer that holds N, a `u4` for 11, so `2 *` it overflows from 8: a panic, or a wrong value in ReleaseFast; a shift drops bits in every mode. `@max` with an N of 0 or more is unsigned, a `u63` of an `i64`, so what was to be negative overflows |
| [moot](moot.md) | A saturating `-\|` or `+\|` after an assert that rules out the case it saturates in (`x -\| 1` after `std.debug.assert(x != 0)`, or after `if (x == 0) unreachable;`) | The assert panics first in Debug and ReleaseSafe, and in ReleaseFast it is a promise the optimizer keeps by dropping the saturation: the case wraps, where the operator says 0 |
| [mixed](mixed.md) | `&`, `^` and `\|` mixed without parentheses, an `&` after a `\|` or a `^`, or a `^` after a `\|` (`0x80 \| x & 0x3f`) | Zig gives the three one precedence, left to right, so it is `(0x80 \| x) & 0x3f`, which loses the 0x80; C, Rust and Python bind `&` tightest and `\|` loosest, and read `0x80 \| (x & 0x3f)`. The compiler and `zig fmt` say nothing |
| [shifted](shifted.md) | A difference that is the left operand of a shift, with no parentheses (`total -\| server >> 10`) | A shift binds looser than `-`, so it is `(total -\| server) >> 10`, where a division by 1024 would take `server` alone. The compiler and `zig fmt` say nothing, and the number that comes out can be believed |

## Portability

| Rule | Catches | What goes wrong |
|---|---|---|
| [opath](opath.md) | A directory opened without `.iterate = true`, then listed, synced through its handle, or given new permissions or a new owner | Linux opens it with `O_PATH`, where each of those is `EBADF`: a panic in Debug and `error.Unexpected` otherwise, while the same code passes on macOS |
| [tail](tail.md) | `@call(.always_tail, ...)` with nothing before it that tests `builtin.zig_backend` | Zig's own x86_64 backend, the Debug default on x86_64 Linux, makes no tail calls: every Debug build there fails to compile, a library's consumers' too, while macOS and every release build pass |
| [overrun](overrun.md) | A pointer to a few bytes or numbers cast to a pointer to a vector of as many (`@as(*align(1) @Vector(8, u8), @ptrCast(dst[0..8]))`), or given to `std.mem.bytesAsValue` or `bytesToValue` for one, with nothing before it that tests `builtin.zig_backend` or the vector's `@sizeOf`; and the other way round, a slice of vectors cast to one of their numbers | Zig's own x86_64 backend, the Debug default on x86_64 Linux, moves 16 bytes for a vector of fewer: a store overwrites what comes after its memory, and a load faults where a mapping ends, while macOS and every release build pass. The vectors of a slice lie 16 apart there, and the padding is among the numbers |
| [seeded](seeded.md) | A function that makes a generator from a seed it is given and returns, or stores through a parameter, what it draws as a `usize` (`random.uintLessThan(usize, n)`), or by `enumValue` or `shuffle`, which draw an index as one | A `usize` takes 8 bytes from the generator on a 64-bit target and 4 on wasm32: the same seed gives other data there, so a digest of it differs and a seed that fails cannot be run again |

## Builds and tests

| Rule | Catches | What goes wrong |
|---|---|---|
| [cached](cached.md) | A build script that lists a directory, asks whether a path is there, runs a program, or reads the environment (`b.graph.environ_map.get("CC")`), to decide what to build, and never tells Zig's configure cache; a run step Zig caches, given a path as a plain string | A file added there, the path once it is made, what the program would print now, or the variable's new value is not built until something else changes the build; a checked run passes on what its last run saw |
| [unrun](unrun.md) | A file whose tests never run, because nothing the test build analyses refers to it; a test step on a file with no test | `zig build test` passes without them, or with "All 0 tests passed" |
| [hoard](hoard.md) | A fuzz target that keeps memory past one input, from an allocator the test runner does not check | It grows with every input until the run runs out of memory, and the leak check passes |
| [skipped](skipped.md) | A `return error.SkipZigTest` with an `errdefer` in scope that prints or logs (`errdefer std.debug.print(...)`, then `if (...) return error.SkipZigTest;`); or a test that skips by a bare `return` (`if (dialect != .postgres) return;`) | A skip is an error return, so the `errdefer` runs: a run that passes prints a `failed command:` block, and through `std.log.err` the run fails; a test that returns is counted passed, so nothing says it did not run |
| [untested](untested.md) | In a test, an `expect` that is the whole body of `if (x) \|v\|` with no `else`, where `x` is a `const` the test made and has said nothing of | When `x` is null nothing is expected, and the test passes: it goes on passing when what it tests is deleted |
| [unequal](unequal.md) | `expectEqual` or `expectEqualDeep` of an error and of something that is not one: an optional (`failure: ?Error`), an integer, a struct | The two are taken as an error union's error and its payload, so the test fails even when both hold the same error, saying `expected error.Invalid, found error.Invalid` |

## What a rule has to be

The code compiles clean in every build mode and is still wrong. If the
compiler, `zig fmt` or an existing linter already catches it, it is not a
zigvet rule, and nor is code that is right but larger or slower than it
could be. Each rule is measured on real code before it lands: Zig's
standard library and compiler, application repos, and fourteen well-known
public Zig projects. Each rule's page says what it found there.
