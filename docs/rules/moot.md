---
title: moot
parent: Rules
---

# moot

A saturating `-|` or `+|` after an assert that rules out the case it
saturates in.

```zig
/// An index plus one, or 0 for none: the index, or 0 when there is none.
noinline fn indexOf(found: u16) u8 {
    std.debug.assert(found != 0);
    return @intCast(found -| 1);
}
```

`found -| 1` is written so that 0 stays 0, and the assert on the line
before says 0 never comes. The two contradict each other, and the
saturation loses in every build mode. In Debug and ReleaseSafe the assert
panics, so the saturating case is never reached. In ReleaseFast and
ReleaseSmall the assert is `unreachable`, a promise to the optimizer,
which keeps it by dropping the saturation: `indexOf(0)` gives 255 there,
an index where none was meant. Whoever wrote `-|` to be safe in a build
without safety gets the wrapped value in just that build.

The fix is to decide which is meant. If 0 never comes, keep the assert
and write the plain operator, which says the same in a build with
safety:

```zig
std.debug.assert(found != 0);
return @intCast(found - 1);
```

If it can come, drop the assert and keep `-|`, or handle 0 with an `if`,
so that a build without safety computes what the operator says.

## What moot reports

A saturating operation on a name or a place reached from one
(`count`, `self.count`, `n.*`), with a test before it, in a block around
it in the same function, that rules its saturating case out
([#390](https://github.com/kmoneil/zigvet/issues/390)):

- `x -| k` or `x -|= k` after a test that `x` is at least `k`: `x >= k`,
  `x > m` for a number `m` no less than `k - 1`, or, for `k` of 1,
  `x != 0`;
- `x +| 1` or `x +|= 1` after a test that `x` is below its type's
  maximum: `x != maxInt(T)` or `x < maxInt(T)`, `maxInt` through any
  namespace; and `x +| k` after `x <= maxInt(T) - k`.

The test is the argument of a call of `assert` through any namespace
(`std.debug.assert(x != 0)`, `assert(0 < x)` with
`const assert = std.debug.assert;`, `comptime assert(...)`), or one term
of an `and` in it; or the condition of `if (...) unreachable;` with no
`else`, or one term of an `or` in it, the other way round
(`if (x == 0) unreachable;` says `x != 0`). `x` on either side of the
comparison is compared with the operand by its tokens.

Not reported:

- anything assigned to `x`, or its address taken, between the test and
  the operation, or anywhere in a loop around the operation and not
  around the test, whose next turn may change it; and any call between
  them, or in that loop, that could change it through a pointer
  (`self.count`). A name of the function's own and a slice's `.len` are out
  of a call's reach;
- `x != 0` before `x -| 1` where `x` is shown signed (`i32`): `-| 1`
  stops at the type's minimum, not at 0, which the test leaves open; and
  a signed `x` before `x -| k` or `x +| k` with `k` not a number, which
  may be below 0;
- a test that leaves the case open: `x != 0` before `x -| 2`,
  `x >= 1` before `x -| 2`, `x != 0` before `x +| 1`, `x == 0`, `x <= 5`;
  a term of an `or` in an assert, or of an `and` in an `if`; and
  `if (x != 0) unreachable;`, which says `x` is 0;
- an `assert` the file declares itself, which may check in every build
  mode, and a call of any other name (`std.testing.expect`), or of
  `assert` with other than one argument;
- an `if` with an `else`, or whose `then` is not `unreachable`;
- a test after the operation, or in a block the operation is not in;
- an operation on anything but a name or a place (`n + m -| 1`);
- `-%`, `+%` and the plain operators;
- an operation in a test block.

## The report

```
path:line:col: moot: `<x -| k>` stops at 0, a case the assert on line <n> rules out (`<test>`): in ReleaseFast and ReleaseSmall an assert is a promise the optimizer keeps by dropping the saturation, so where `-|` was written to stop, it wraps, and in Debug and ReleaseSafe the assert panics first
    hint: keep the assert and write `-`, which says the same in a build with safety, or drop the assert and keep `-|` (or handle the case with an `if`), so that a build without safety computes what `-|` says
```

A `+|` stops at its type's maximum. After `if (...) unreachable;` the
report names the `if`, as written, and the `unreachable`.

## Found in real code

moot came from [#390](https://github.com/kmoneil/zigvet/issues/390),
whose program is the one above: built in ReleaseFast or ReleaseSmall it
prints 255 for `indexOf(0)`, and in ReleaseSafe it panics at the assert.

Over Zig 0.17.1's standard library and compiler sources, eleven
application repos and fourteen well-known public Zig projects, moot
reports nothing. The saturating operations there that follow an assert
test another operand: `std.Io` asserts `copy_len > 0` before
`needed -|= copy_len`, which rules out nothing `-|=` stops at.

[All rules](index.md)
