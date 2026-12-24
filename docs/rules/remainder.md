---
title: remainder
parent: Rules
---

# remainder

A remainder taken by hand from a floor division of a signed integer the
function is handed.

```zig
/// Seconds into the day.
fn secondsOfDay(t: i64) i64 {
    return t - @divFloor(t, 86400) * 86400;
}
```

For a `t` near its type's minimum that is no multiple of the divisor,
`@divFloor(t, 86400) * 86400` is below the minimum, and the `*`
overflows: a panic in Debug and ReleaseSafe, undefined behavior in
ReleaseFast and ReleaseSmall. `secondsOfDay(std.math.minInt(i64))` is
enough. Calendar code writes this to split a timestamp into days and a
time of day, and a timestamp is often parsed from input (a date a user
typed, a header, a file), so the minimum is one request away.

It is usually two statements, and reads the same:

```zig
const days = @divFloor(us, std.time.us_per_day);
const rest: u64 = @intCast(us - days * std.time.us_per_day);
```

The fix is `@mod(t, 86400)`, the same value wherever the hand-written one
does not overflow, and one that cannot overflow.

## What remainder reports

`a - q * d` or `a - d * q`, with plain `-` and `*`, where `q` is
`@divFloor(a, d)`, written in place or as a local's initializer, and `a`
and `d` are the same tokens in both. `a` has to be a signed integer the
function is handed, by what the file shows of its type:

- a parameter, or a place reached from one (`s.at`, `at.*`);
- a `const` local that is a copy of one, or a sum or difference of them
  and of numbers written out (`const local = parts.sec + parts.offset;`),
  which comes as near the minimum as what it is made of.

Nothing may be assigned to it, or to the quotient's local, between the
division and the subtraction.

What the function is handed, it cannot bound: its caller picks it. What it
computed any other way has the computation's range, which the syntax does
not show.

Not reported:

- a dividend the function computed: a quotient, a call's result, a cast, an
  `@max`, an `if`, or a local declared wider than what it is given
  (`const y: i64 = year;` of a `year: i32`);
- one with enough added to it that no multiple of the divisor is below the
  minimum, whatever it is made from, such as the `z` of Howard Hinnant's
  date algorithms (`const z = days + 719468;`, then
  `z - @divFloor(z, 146097) * 146097`);
- one the function holds up from the minimum before the subtraction, by
  comparing it, or what it is a sum of, with a number or a name that is not
  its own (`if (t < 0) return null;`, `assert(t > limits.first)`). One held
  only from above is reported. After sixty-four comparisons, every dividend
  is taken to be held;
- a divisor that is a power of two, which divides the minimum;
- a product made in a wider type than the dividend's, where it fits: the
  quotient's local is declared one (`const days: i64 = @divFloor(secs,
  86400);` of a `secs: i32`), or the divisor is;
- a dividend a call in between could change (`s.at`, with `s.next()` between
  the division and the subtraction);
- `@divTrunc`: `a - @divTrunc(a, d) * d` is `@rem(a, d)` by hand, and its
  product is never further from zero than `a`, so it cannot overflow;
- an unsigned `a`, a float, or one whose type the file does not show;
- `-%` and `*%`, which say what happens;
- a container-level initializer, which is evaluated at compile time.

## The report

```
path:line:col: remainder: `<a> - <q> * <d>` is `@mod(<a>, <d>)` by hand, and its product overflows for `<a>` near its type's minimum, where `@mod` gives the answer: a panic in Debug and ReleaseSafe, undefined behavior in ReleaseFast
    hint: write `@mod(<a>, <d>)`, the same value wherever this one does not overflow
```

The line and column are the subtraction's.

## Found in real code

remainder was written for the date formatting of an application framework
([#239](https://github.com/kmoneil/zigvet/issues/239)), the two
statements above, on a timestamp an app may take from a request. Over
eleven application repos it reported that one and one other, both real: a
charting library's conversion of milliseconds since the epoch to a date
and a time of day. Another date formatter had the same twice, for UTC and,
thirteen lines below, for a zone, on a local that is the sum of the instant
and the zone's offset. The second was found by eye, after the report of
the first, and is why such a local counts
([#520](https://github.com/kmoneil/zigvet/issues/520)).

All of those are fixed. Over Zig 0.17.1's standard library and compiler
sources, the same repos and fourteen well-known public Zig projects,
seventeen remainders by hand are left, and it reports none: thirteen are
the `z` and `y` of Hinnant's algorithms, one is a reading of the wall
clock, and three are pixel offsets in a terminal editor. Four of the `z`
are made from a day count that is a parameter. They would be reported if
what is added to it did not count, and none of them can overflow.

[All rules](index.md)
