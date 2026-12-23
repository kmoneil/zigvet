---
title: flush
parent: Rules
---

# flush

A buffered file or stream writer, written to and never flushed.

```zig
var buf: [256]u8 = undefined;
var fw = std.Io.File.stdout().writerStreaming(io, &buf);
try fw.interface.print("hello from greet\n", .{});
```

The writer collects what it is given in `buf`, and only `flush` (or
`end`, for a file) sends it on. Here the function returns, `fw` goes with
it, and the line is never written. It compiles clean in every build mode,
prints nothing and reports nothing. A command that prints why it failed to
a buffered stderr and then returns 1 exits with the right status and no
message; one that prints more than the buffer holds loses only the last
part. Code in the shape of the old API, where `std.io.getStdOut().writer()`
wrote straight through, reads the same.

The fix is `try fw.interface.flush();` after the last write, or
`try fw.end();` for a file.

## What flush reports

A `var` local made by a call to a method named `writer` or
`writerStreaming`, or by `File.Writer.init` or `.initStreaming`, whose last
argument, the buffer, is not `&.{}`, and written through its `interface`
later: a call on `fw.interface`, or on a local made with `&fw.interface`,
other than `flush`. It is reported at the declaration when nothing after
it in its block flushes it (`fw.interface.flush()`, `w.flush()` through
such a local, or the writer's own `fw.flush()` or `fw.end()`, in a `defer`
or not) or hands it on: `fw` itself, `&fw`, `&fw.interface` or such a
local passed to a call, stored, or returned (`return .{ .fw = fw };`,
[#484](https://github.com/kmoneil/zigvet/issues/484)).

A writer the function does flush, on one way out and not on another, is
reported at the `return` that leaves without it
([#424](https://github.com/kmoneil/zigvet/issues/424)):

```zig
try w.print("ok    checked\n", .{});
if (bad()) {
    try w.print("FAIL  this line is never written\n", .{});
    return 1;
}
try w.flush();
return 0;
```

The FAIL line, and the line before it, are still in the buffer when the
function returns 1. Flush before that `return` too, or once for every way
out in a `defer` right after the writer is made
(`defer w.flush() catch {};`).

That is a `return` of anything but an error, reached with something
written and nothing after it that flushes the writer or hands it on, in a
function that flushes it by hand somewhere and in no `defer`. What is on
the way to a `return` is what comes before it in its block and in the
blocks around it, whichever of their branches it is in, so a flush in any
of them counts and a path that may have flushed is left alone. A `return`
in a `catch` or an `else |err|` counts when it returns a value
(`parse() catch { try w.print("FAIL\n", .{}); return 1; }`), and not when
it hands on the error it caught (`catch |err| return fail(err)`), or when
what failed was the writer itself (`w.print(...) catch return;`).

A block's writers are read together, in one pass over the block however
many it declares ([#443](https://github.com/kmoneil/zigvet/issues/443)),
and a name is the writer it was last made to point at: `const w =
&a.interface;` in one inner block and `const w = &b.interface;` in the
next are two names, and a flush through the second is not one of `a`; nor
is a write through a `w` that points at some other writer there. In
a block with more than sixteen writers flushed by hand, the first sixteen
are the ones followed to each `return`.

Not reported: an unbuffered writer (`&.{}`), which writes straight
through; `Allocating` and `fixed` writers, whose buffer is the result; a
reader; a writer handed to a call, which only the callee can judge; and a
`return` of an error, after which what was written is seldom wanted.

## Found in real code

Over Zig 0.17.0's standard library and compiler sources and the
application repos, flush reports one, real, in the compiler's build
runner, which saves a fuzz crash input through a buffered writer it never
flushes. Zig 0.17.1 fixes it, flushing that writer, and flush reports
nothing in its sources. Over fourteen well-known public Zig projects, four
in a terminal emulator: three real (two commands whose error message is
lost before they exit 1, and one whose plain output loses what is left in
its 4 KB buffer at the end) and one a test that writes a file it only
deletes.

A `return` that leaves a writer unflushed which another way out flushes
(#424) adds one, the issue's: an application framework's `doctor` command
that printed nothing for one mistake. Read without the two exceptions for
an error's way out, it gave 46 more over the same code: 25 in one
repo's examples, each a `catch |err| return fail(err, &diag)`, and ten in
a C compiler's `w.print(...) catch return;`.

Reading a block once for all its writers (#443) changes none of these
reports. A generated file of 8,000 writers in one block, each written to
and flushed, took 17 s, a block read 8,000 times, and takes 0.05 s.

[All rules](index.md)
