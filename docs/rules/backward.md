---
title: backward
parent: Rules
---

# backward

A `for` over a range from a number above 0 to a slice's length, where the
slice may be shorter than that number.

```zig
/// How many times s changes from one item to the next.
pub fn changes(s: []const u8) usize {
    var n: usize = 0;
    for (1..s.len) |i| {
        if (s[i] != s[i - 1]) n += 1;
    }
    return n;
}
```

It reads as if an empty `s` were no turns, the way `for (s)` is, and a
test with one item passes, since `1..1` is empty. With no items the range
is `1..0`. Zig takes the number of turns from the end less the start,
`0 - 1`: a panic in Debug and ReleaseSafe. In ReleaseFast and ReleaseSmall
it is some 2^64 turns, which read, and often write, past the end of the
slice until something faults.

The fix is to say what an empty slice comes to: leave before the loop
(`if (s.len == 0) return 0;`), or end the range at `@max(1, s.len)`, which
makes it `1..1`. Where the slice is never empty, say that, with
`std.debug.assert(s.len > 0)`: it documents the function, and backward
reads it.

## What backward reports

`k..s.len` among a `for`'s inputs, with `k` a number above 0 and `s` a
slice that comes from outside the function: a parameter, a field of one
(`self.items`, `list.items`), or a `const` or an `if`'s or a `while`'s
capture that is one of these, a copy of one, or allocated as long as one.
`k..n` with `const n = s.len;` is the same.

backward supposes that `s` is empty, then that it holds `k - 1`, and reads
what the function does with it before the loop. It reports the loop when
nothing there keeps a slice that short from getting to it.

A function that the file itself calls, outside its tests, is judged by
those calls: it is reported when one of them may give it a slice that
short, and the message says which. One that the file does not call is
reported when other files can call it, so when it is `pub`, and each type
it is in too.

Not reported:

- a test of the length that leaves (`if (s.len < 2) return;`), an assert
  of it, or the loop in an `if`, a `while` or a `for` that such a slice
  does not get into. The length may be tested as a `const` set to it, as
  that of another name for the slice, or as that of a slice an assert or
  an `if` holds to the same length;
- an index, a slice, `s.len - 1`, a division by the length, `std.mem.max`
  or another such range before the loop, any of which stops the program
  first;
- what may be a test of the length: a call given the slice whose result or
  error decides whether the function goes on (`if (isBlank(s)) return;`,
  `try check(s);`), a `switch` on the length, a comparison with a number
  that is not shown (`if (s.len < n) return;`), a count made from the
  slice, a call given what holds the slice (`self.fill()`);
- `1..args.len` and `1..argv.len`: the first of a command's arguments is
  its own name. `2..args.len` is reported, for a command given none;
- an array, whose length is known, a `comptime` parameter, an `anytype`
  one, and a loop that runs at comptime;
- an item of a list, as in `for (rows) |row| for (1..row.len) |i|`: what
  holds for each is mostly said where the list is made;
- `1..s.len + 1`, which is empty for an empty slice, and a range that ends
  at a parameter (`1..n`);
- a slice the function made itself, other than as long as one from
  outside;
- a loop with more before it than backward reads: 4,096 nodes for what is
  done with the slice, or 32 names made from it. Nor the loops of one
  function past the first 64, or one in a function the file calls more
  than 64 times. These keep a file made to be slow from being so.

## The report

```
path:line:col: backward: `1..<s>.len` is `1..0` when `<s>` is empty, and nothing before the loop rules that out: a panic in Debug and ReleaseSafe, and some 2^64 turns in ReleaseFast, past the end of `<s>`
    hint: leave before the loop when `<s>.len == 0`, end the range at `@max(1, <s>.len)`, or, where it is never that short, say so: `std.debug.assert(<s>.len > 0)`
```

For `2..s.len` with a slice of one it says "is `2..1` when `s` holds 1".
Where a call in the file gives the slice, it adds ", nor before the call on
line N". The line and column are the range's.

## Found in real code

backward was written for a font shaping library
([#537](https://github.com/kmoneil/zigvet/issues/537)): a font's own table
could take every glyph out of a run of text, and the next pass went
`for (1..glyphs.len)`. Every release had it from the day that pass was
written, a segmentation fault in ReleaseFast from an untrusted file.
backward reports it in each of them, and nothing once it was fixed.

It reports none of the hundred or so such loops in Zig 0.17.1's standard
library and compiler and in the projects zigvet is tried on. In 2,049
public files found by searching for such a range, it reports eight. Seven
of them fail for a slice that their callers can pass, such as a sandbox's
list of no mounts, the empty input a compressor makes its table from, a
chart's line with no points, or an index with no entries that is asked
whether it is in order. The eighth takes a power of two, as its comment
says and its code does not.

[All rules](index.md)
