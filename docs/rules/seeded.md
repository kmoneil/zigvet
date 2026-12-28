---
title: seeded
parent: Rules
---

# seeded

A function that makes its data from a seed, by draws of a `usize`, which
are other draws where a `usize` is 32 bits.

```zig
/// Ten numbers under 1000 from a seed.
fn drawn(seed: u64, out: *[10]usize) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    for (out) |*n| n.* = random.uintLessThan(usize, 1000);
}
```

`drawn(1, &numbers)` gives 811, 747, 100 on x86_64 and aarch64, and 433,
586, 342 on wasm32. `Random.int(T)` reads as many bytes from the generator
as a `T` has, and the draws within bounds are made of it, so with `usize`
both the number and where the generator is after it go by the target's word.
std's documentation says so of `enumValue` and `shuffle`, which draw an
index as a `usize`.

Where a seed is the name of some data, that name then means two things. A
digest of the data, or a file written from it, differs between targets, and
"seed 1234 fails" cannot be run again on the other.

The fix is to draw by a fixed width. A `u64` gives on every target what a
`usize` gives on a 64-bit one, so nothing that is written down changes:

```zig
for (out) |*n| n.* = @intCast(random.uintLessThan(u64, 1000));
```

`random.int(usize)` becomes `@truncate(random.int(u64))`: a number past
2^32 does not fit a `usize` of 32 bits, and `@intCast` would panic there.
For an enum and a shuffle there are `enumValueWithIndex(E, u64)` and
`shuffleWithIndex(T, items, u64)`.

## What seeded reports

A function that

- makes one of std's generators (`DefaultPrng`, `Xoshiro256`,
  `Xoroshiro128`, `Pcg`, `Sfc64`, `RomuTrio`, `Isaac64`, `SplitMix64`) from
  a parameter, by itself or in an expression (`.init(hash(topic) ^ offset)`),
  or through a local that is;
- draws from it with `int`, `uintLessThan`, `uintAtMost`,
  `intRangeLessThan`, `intRangeAtMost` or one of their `Biased` forms, given
  `usize` or `isize`, or with `enumValue` or `shuffle`. The draws may be in a
  function of the same file that is handed the generator;
- and returns something, or stores a draw through a parameter.

It is reported once, at the first such draw, with how many more there are.

Not reported:

- any other draw of a `usize`. Nearly all of them pick an index or a length
  in a randomized test, where another sequence is as good;
- a function that checks as it goes, or hands the generator to one that
  does: it calls something named `expect...`, `check...` or `verify...`, or
  returns an error it names, other than `error.OutOfMemory`. What it
  returns is a count of what it checked;
- a function that returns nothing, or a `bool`, and stores no draw through a
  parameter, and `main`, which returns how the program ended;
- a seed that differs from run to run: one made with a parameter that is an
  `Io`, or drawn from a `std.Random` the function is given;
- a generator seeded with a number, and `DefaultCsprng`, whose seed is a
  secret rather than a name;
- draws made by a method of what holds the generator, or in another file.

Code that is only ever built for one word size loses nothing by the fix.

## The report

```
path:line:col: seeded: `<function>` returns data made from a seed, and `random.uintLessThan(usize, <n>)` draws a `usize`: 8 bytes from the generator on a 64-bit target and 4 on a 32-bit one, such as wasm32, where the same seed then gives other data
    hint: draw by a fixed width, which gives on every target what this gives on a 64-bit one: `@as(usize, @intCast(random.uintLessThan(u64, <n>)))`
```

A function that stores what it draws "writes" the data. After the draw comes
", as N more here do" where there are more, and for `enumValue` and
`shuffle` it "draws its index as a `usize`". The line and column are the
draw's.

## Found in real code

seeded was written for a decoder's test streams
([#506](https://github.com/kmoneil/zigvet/issues/506)), written from seeds,
whose digests differed on wasm32.

It reports nothing in Zig 0.17.1's standard library and compiler, and one
function in the public projects zigvet is tried on, which writes a program
to compile from a seed. It reported one in zigvet: the fuzzer makes an input
from its number, so that a number that ends a run can be tried again.

In 1,703 public files found by searching for such draws, which hold some
7,500 of them, it reports 280 functions. Of 24 of these that were read, 23
make data that the seed names, such as a document, a graph or a shuffled
list of names; the comment on one says "Same seed, same bytes". The other
was a `main`, which is no longer reported.

[All rules](index.md)
