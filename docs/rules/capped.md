---
title: capped
parent: Rules
---

# capped

Arithmetic straight on `@min(x, N)`, computed in the narrow type `@min`
gives its result, past what that type holds.

```zig
pub fn weigh(histogram: *[256]u32) u64 {
    var total: u64 = 0;
    for (histogram) |*h| {
        const adjust = 2 * @min(h.*, 11);
        h.* += adjust;
        total += adjust;
    }
    return total;
}
```

`@min` with a comptime-known bound types its result as the narrowest
unsigned integer that holds the most it can return: `@min(h, 11)`, with
`h` a `u32`, is a `u4`. The constant in arithmetic with it takes that type
too, so `2 * @min(h.*, 11)` is computed in `u4`, whose largest value is
15, and overflows for every `h` of 8 or more: a panic in Debug and
ReleaseSafe, a wrong value in ReleaseFast. Writing the type the result is
stored in does not help: `const adjust: u32 = 2 * @min(h.*, 11);`
overflows the same. The same line in C, `2 * MIN(h, 11)`, is computed in
`h`'s type, so code ported from C meets it first.

The fix is to widen the result before the arithmetic,
`2 * @as(u32, @min(h.*, 11))`, or to give it a local declared wide first:

```zig
const capped: u32 = @min(h.*, 11);
const adjust = 2 * capped;
```

## What capped reports

A `@min` call with one argument a bound, a number literal or a `const` the
file sets to one, and one that is not, under `+`, `*` or `<<` by a number
literal or a `const` the file sets to one without a type, through
parentheses and more such arithmetic, where the most it can reach is past
the narrow type's largest value. That type is the narrowest unsigned
integer that holds the least of the bounds and of the largest values of
the arguments the file declares unsigned (`u4` for 11, `u2` for 3). Times
2 or more, or shifted by 1 or more, any such call passes it, since the
type is the narrowest that holds its largest value; a sum passes it when
the constant is more than the room left (`@min(x, 11) + 4` reaches 15 and
fits, `+ 5` does not).

`<<` does not panic: the bits shifted out are dropped in every build mode,
so `@min(n, 100) << 2` is 400 truncated to 7 bits, 16, for `n` of 100.

Not reported:

- an argument the file shows signed or a float: `@min` keeps an `i32`
  (`@min(d, 100)` of `d: i32` is an `i32`) and a float. A local shows a
  float by its type, or by an initializer that can only make one:
  `const root = @sqrt(x)`, or `@floor`, `@round`, the other math builtins,
  `@floatFromInt` and `@floatCast`;
- a constant the narrow type cannot hold (`@min(cov, 1) * 255`), which
  Zig rejects for an integer, so the arguments are floats;
- an operand that is not a constant, or a constant with a type written
  (`const scale: u32 = 2;`), whose type the arithmetic takes when it is
  wider;
- `+%`, `*%`, `+|`, `*|` and `<<|`, which wrap or saturate on purpose;
- arithmetic Zig does at comptime, where an overflow is a compile error:
  under `comptime`, in a type `@Int`, `@Type` or `@Vector` makes, an
  array type's length, a container-level declaration, or with an
  argument that is a `comptime` parameter or a `comptime_int`; and
  arithmetic in `@TypeOf`, which is never run;
- `@max`, which never gives a type narrower than its widest argument. It
  makes a signed argument unsigned (`@max(d, 0)` of `d: i32` is a `u31`),
  so `@max(d, 0) - 5` panics for `d` under 5; written as
  `@max(x, 1) - 1`, as it is everywhere in the corpus, it cannot.

## The report

```
path:line:col: capped: `<expression>` is computed in u<bits>, the narrowest type that holds the <largest> `<call>` can return, and overflows when the call returns <from> or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
    hint: widen it before the arithmetic, `@as(<type>, <call>)`, or give it a local declared `<type>`
```

For a shift, "drops the bits it shifts out when the call returns <from>
or more, in every build mode". The line and column are the arithmetic's.

An argument whose type the file does not show (a pointer capture's
`h.*`, a field of a type from another file) is taken as unsigned: a
signed or float one rarely meets an integer bound and a constant the
narrow type holds, and none does in the corpus below.

## Found in real code

capped was written for a histogram weighting ported from C
([#314](https://github.com/kmoneil/zigvet/issues/314)), the example above,
where `2 * MIN(h, 11)` is computed in `uint32_t`.

Over Zig 0.17.1's standard library and compiler sources, eleven
application repos and fourteen well-known public Zig projects it reports
one more, a real one: an application's demo data slices
`other[0 .. @min(labels.len, 3) + 1]` out of a four-element buffer sized
for three labels and one more, and `@min(labels.len, 3)` is a `u2`, so
the first template given three labels panics. Before the comptime cases
were left out it also reported the standard library's DEFLATE
compressor, which sizes a type with `@Int(.unsigned, @min(..., 256) * 8)`
at comptime, where the compiler would have refused an overflow.

[All rules](index.md)
