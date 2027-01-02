---
title: capped
parent: Rules
---

# capped

Arithmetic straight on `@min(x, N)`, computed in the narrow type `@min`
gives its result, past what that type holds; and a constant taken from
`@max(x, N)` of a signed `x`, computed unsigned, past zero.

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

The local has to write its type. One that does not takes the narrow type
from the call, and arithmetic on it overflows the same, one line later:

```zig
pub fn walk(data: []const u8) usize {
    var rest = data;
    var steps: usize = 0;
    while (rest.len >= 32) {
        const chunks = @min(rest.len / 32, 173);
        rest = rest[chunks * 32 ..];
        steps += 1;
    }
    return steps;
}
```

`chunks` is a `u8`, the narrowest type that holds 173, so `chunks * 32`
overflows from 8 chunks: a panic in Debug, and in ReleaseFast a slice
start of `chunks * 32` modulo 256, which for 8 chunks is 0, and the loop
never ends. `const chunks: usize = @min(rest.len / 32, 173);` is the fix.

A `var` keeps the type it was declared with, whatever is stored in it
later, and a loop's counter is declared so:

```zig
/// Adds up `items` past the first four, four at a time.
pub fn sum(items: []const u32) u32 {
    var total: u32 = 0;
    var i = @min(4, items.len);
    while (i + 4 <= items.len) : (i += 4) {
        for (items[i..][0..4]) |item| total += item;
    }
    return total;
}
```

`i` is a `u3`, so `i + 4` overflows as soon as `i` is 4, and in
ReleaseFast the loop never ends. `var i: usize = @min(4, items.len);` is
the fix.

### The same of `@max`

`@max` has the mirror of this
([#574](https://github.com/kmoneil/zigvet/issues/574)):

```zig
/// Meant to be negative for a short text.
pub fn room(len: i64) i64 {
    return @max(len, 1) - 16;
}
```

`@max` of a signed integer and a comptime-known bound of 0 or more is
never negative, and Zig types it unsigned: `@max(len, 1)` is a `u63`. The
constant takes that type, so `5 - 16` overflows in it before the `i64` of
the return type is asked, though every type written here is signed: a
panic in Debug and ReleaseSafe, and 9223372036854775797 in ReleaseFast.

The fix is the signed type, written before the arithmetic:
`@as(i64, @max(len, 1)) - 16`, or `const least: i64 = @max(len, 1);` and
then `least - 16`. As with `@min`, a local with no type written takes the
call's. A counter set to one never ends its loop, as `i >= 0` is true of
every unsigned number, and `i -= 1` overflows at 0:

```zig
var i = @max(last, 0);
while (i >= 0) : (i -= 1) total += items[@intCast(i)];
```

## What capped reports

A `@min` call with one argument a bound, a number literal, a `const` the
file sets to one, or the `.len` of an array whose type the file writes
(`buf.len` of `var buf: [256]u64`, of a parameter `buf: *const [256]u8`,
or of a field `buf: [N]u8`), which Zig knows at comptime
([#364](https://github.com/kmoneil/zigvet/issues/364)), or `+`, `-`,
`*`, `/`, `<<` or `>>` on these, which Zig works out at comptime too
(`max_threads - 1` is 15, a `u4`;
[#381](https://github.com/kmoneil/zigvet/issues/381)), and one that is
not and that the file shows unsigned
(by the type it is declared with, as a `.len`, or as a capture of a slice
or array whose type the function writes, by value or by pointer: `h.*`
of `|*h|`), under `+`, `*` or `<<` by a number literal, a `const` the
file sets to one without a type, or `@sizeOf(T)` or `@bitSizeOf(T)`, a
`comptime_int` as a literal is
([#365](https://github.com/kmoneil/zigvet/issues/365)), or arithmetic on
these (`+ (max_threads - 15)`), through parentheses and more such
arithmetic, where the most it can reach is past the narrow type's largest
value. That type is the narrowest unsigned
integer that holds the least of the bounds and of the largest values of
the arguments the file declares unsigned (`u4` for 11, `u2` for 3). Times
2 or more, or shifted by 1 or more, any such call passes it, since the
type is the narrowest that holds its largest value; a sum passes it when
the constant is more than the room left (`@min(x, 11) + 4` reaches 15 and
fits, `+ 5` does not).

`@sizeOf(T)` is sized as the file shows `T`. Exactly, for an integer of a
fixed width (the bytes that hold it, rounded up to a power of two: `u24`
is 4), a float, `bool`, and an array of them (`[3]u16` is 6, a sentinel
counted). At its least, for a type whose size the target decides
(`usize` and a pointer at least 2, a slice 4, `c_int` 2, `c_long` 4) and
for a struct the file declares, through a name set to it: its fields'
sizes added, as fields do not overlap, with padding left out
(`extern struct { id: u32, flags: u16 }` is at least 6, and is 8). A
least is enough to say that a product passes the type, and the report
then says the call may overflow from less than the value it gives.
`@bitSizeOf(T)` is sized for an integer, `bool` and a float.

The same arithmetic on a use of a `const` whose whole initializer is such
a call, with no type written
([#350](https://github.com/kmoneil/zigvet/issues/350)): the local has the
call's type. Each use is judged alone. Only the local set straight to the
call is followed, not a second local set to the first.

And on a use of a `var` set so
([#516](https://github.com/kmoneil/zigvet/issues/516)), `+=`, `*=` and
`<<=` on it among them. What the call returned is what it can hold there:
as much after a `+=`, less by `k` after a `-= k` (`i -= 1; f(i * 4)` in a
loop that counts down from `@min(n, 4)` reaches 12 in a `u3`). A counter
that passes its type only after some turns, `while (i < s.len) : (i += 1)`
from `@min(s.len, 4)`, is [counter](counter.md)'s to report.

`<<` does not panic: the bits shifted out are dropped in every build mode,
so `@min(n, 100) << 2` is 400 truncated to 7 bits, 16, for `n` of 100.

Of `@max`, a constant taken from it with `-` or `-=`, a number literal or
a `const` the file sets to one without a type, that leaves less than zero
when the call returns its bound, through parentheses and `+`, `-` and `*`
by more such constants (`2 * @max(n, 1) - 15`). Every argument that is not
a constant has to be shown a signed integer: by the type it is declared
with, or by arithmetic, `@min`, `@mod`, `@rem`, `@divTrunc` or `@divFloor`
on one that is (`@max(width - used, 0) - 2`). The same on a use of a local
set to the call with no type written.

Not reported:

- an argument the file shows signed or a float: `@min` keeps an `i32`
  (`@min(d, 100)` of `d: i32` is an `i32`) and a float. A local shows a
  float by its type, or by an initializer that can only make one:
  `const root = @sqrt(x)`, or `@floor`, `@round`, the other math builtins,
  `@floatFromInt` and `@floatCast`;
- an argument whose type the file does not show, which may be a float
  just as well ([#359](https://github.com/kmoneil/zigvet/issues/359)): a
  field of a struct from another file (`@min(one.ratio, 21) * 10` with
  `one: other.Low` and `ratio: f64` there), a call's result, an
  `anytype`. zigvet reads one file at a time, so an integer field of
  another file's struct is left out too;
- a constant the narrow type cannot hold (`@min(n, 1) * 255`), which Zig
  rejects for an integer, so the code is never compiled;
- a local set to the call with its type written
  (`const capped: u32 = @min(h, 11);`), which widens the result, and a use
  of an untyped one that is widened first (`@as(u32, capped) * 2`);
- a use of a local where a comparison holds it low enough: in the branch
  or the loop it picks (`while (i < 3) : (i += 1)` of an `i` set to
  `@min(n, 3)`), after one that leaves (`if (i == 3) return;`), after an
  assert, or on the right of an `and`. A comparison of what the call was
  given counts too (`if (xs.len < 3) i += 1`). One with a slice's `.len`,
  or with a name or a field declared a wider unsigned type, holds nothing
  low; one with anything else the file does not show to have room, a
  call's result or another `@min`, is taken to;
- a use of a `var` after another value is stored to it (`i = 0;`,
  `i /= 2`, `i -= n`), its address is taken, or a loop has counted it
  down;
- an operand that is not a constant, or a constant with a type written
  (`const scale: u32 = 2;`), or arithmetic on one (`scale + 1`), whose
  type the arithmetic takes when it is wider. An array's `.len` is one:
  known at comptime but a `usize`, it narrows `@min` as a bound and
  widens the arithmetic as an operand (`n * buf.len`);
- arithmetic on constants that comes to less than zero, which Zig
  rejects; with a side known only when the code runs
  (`max_threads - k`), which is no constant; or with a size known only at
  its least on the right of `-`, `/` or `>>` (`8 - @sizeOf(usize)`),
  which a larger size makes smaller;
- a slice's `.len` as a bound, known only when the code runs;
- `@sizeOf` of a type the file does not size: one from another file
  (`other.Info`), a packed struct, a union, an enum, an opaque, a
  `comptime` type parameter; `@alignOf`, whose value is the target's; and
  a size known only at its least as a bound (`@min(n, @sizeOf(usize))`),
  which cannot give the narrow type;
- `+%`, `*%`, `+|`, `*|` and `<<|`, which wrap or saturate on purpose;
- arithmetic Zig does at comptime, where an overflow is a compile error:
  under `comptime`, in a type `@Int`, `@Type` or `@Vector` makes, an
  array type's length, a container-level declaration, or with an
  argument that is a `comptime` parameter or a `comptime_int`; and
  arithmetic in `@TypeOf`, which is never run;
- `+`, `*` or `<<` on `@max`, which never gives a type more than a bit
  narrower than its widest argument;
- of `@max`, what cannot go below zero (`@max(page, 1) - 1`), a negative
  bound or none, which leaves the result signed, and a constant with a
  type written (`const margin: i64 = 16;`), which makes the arithmetic
  signed;
- an argument of `@max` that is unsigned, where the type written says as
  much, a float, or one the file does not show;
- a use of `@max` where a comparison holds its result, or what it was
  given, high enough (`if (len < 16) return 0;`), or may: one with
  something that is no constant (`if (len > n)`), or of a part of what it
  was given (`if (end > start)`, for `@max(end - start, 0) - 1`). After 64
  comparisons in the function, any use is taken to be held;
- a use of a `var` set to `@max` after anything is stored to it, or its
  address is taken.

## The report

```
path:line:col: capped: `<expression>` is computed in u<bits>, the narrowest type that holds the <largest> `<call>` can return, and overflows when the call returns <from> or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
    hint: widen it before the arithmetic, `@as(<type>, <call>)`, or give it a local declared `<type>`
```

`<type>` is the operand's own where the file shows it and it holds the
result, and otherwise the narrowest of `u8`, `u16`, `u32` and `u64` that
does: `u16` for `@min(small, 200) * 4` of a `u8`.

For a shift, "drops the bits it shifts out when the call returns <from>
or more, in every build mode". The line and column are the arithmetic's.
When a size was taken at its least, `<from>` is the most the overflow can
wait for, and the report adds "(from less, where padding or the target
makes `@sizeOf(Info)` more than 6)".

For arithmetic on a local, the report names it and the hint is its
declaration with the type written, `var` for a `var`:

```
path:line:col: capped: `<expression>` is computed in u<bits>, the type `<local>` takes from `<call>` with none written, the narrowest that holds the <largest> the call can return, and overflows when the call returns <from> or more: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
    hint: write the local's type, which widens the call's result before the arithmetic: `const <local>: <type> = <call>;`
```

For `@max`, the report says what makes the type unsigned, and the hint
writes the signed one, `T` where the file does not show it:

```
path:line:col: capped: `<expression>` is computed unsigned, the type `<call>` has as it never returns less than zero, and overflows when the call returns less than <n>: a panic in Debug and ReleaseSafe, a wrong value in ReleaseFast
    hint: keep it signed before the arithmetic, `@as(<type>, <call>)`, or give it a local declared so
```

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

The bound written as an array's `.len` and the product with `@sizeOf(T)`
came from one function
([#364](https://github.com/kmoneil/zigvet/issues/364),
[#365](https://github.com/kmoneil/zigvet/issues/365)), which read a list
into a stack buffer of 256 entries as
`@min(list.len, buf.len)` and passed a C call `n * @sizeOf(Info)` bytes:
every call asked for a whole buffer, and every call panicked. Over the
corpus above they add no report.

The `var` came from a loop that summed four lanes at a time
([#516](https://github.com/kmoneil/zigvet/issues/516)), found when its
ReleaseFast build never ended. It adds no report over the corpus either:
most of the `var`s there set to a `@min` count down.

Nor does `@max` ([#574](https://github.com/kmoneil/zigvet/issues/574)):
nearly every constant taken from one there is the 1 of
`@max(page, 1) - 1`, which is right.

[All rules](index.md)
