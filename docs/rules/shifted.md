---
title: shifted
parent: Rules
---

# shifted

A difference shifted whole, with no parentheses to say so.

```zig
/// Milliseconds there and back, less the time at the server, which comes
/// in units of 1/1024 ms.
fn trip(total: u64, server: u64) u64 {
    return total -| server >> 10;
}
```

A shift binds looser than `+` and `-` in Zig, so this is
`(total -| server) >> 10`. Whoever writes `>> 10` for a division by 1024
reads it with the precedence of a division, where `total - server / 1024`
divides only `server`. C, C++, Java, JavaScript, Rust and Python group it
as Zig does, and Clang warns of it in C by default
(`-Wshift-op-parentheses`). Go and Swift bind a shift tighter than `-`, and
read `total - (server >> 10)`.

The compiler says nothing, and `zig fmt` neither adds parentheses nor
spaces the operators by how they group. What comes out is a number that
can be believed: with 560 and a server time of 512 ms, `trip` gives 0,
where 48 is meant.

The fix is to write the parentheses, `total -| (server >> 10)`, or
`(total -| server) >> 10` where that is what is meant.

## What shifted reports

A `-`, `-%` or `-|` that is the left operand of a `<<`, `<<|` or `>>`, with
no parentheses around it: `a - b >> n`, `a + b - c << n`, `limit - 1 << n`.
It is reported once, at the shift, and the shifts that go on from it are
part of both groupings: for `a - b >> n >> m` those are
`(a - b) >> n >> m` and `a - (b >> n >> m)`.

Not reported:

- a difference in parentheses, whichever way they group it;
- a sum, `a + b >> n`. Code that means the whole sum does write that:
  fixed-point arithmetic (`(a * f) + (b * g) >> 14`) is the common case;
- a sum or a difference on the right of a shift, `1 << n - 1`, which is how
  that is written;
- a literal taken away before a `>>`, `n - 1 >> 3`: `1 >> 3` is 0, so it
  can only mean `(n - 1) >> 3`.

## The report

```
path:line:col: shifted: Zig groups this as `<(a - b) >> n>`: a shift binds looser than `<->`, so it takes the whole difference, where a division, or a shift in Go or Swift, takes only what is beside it
    hint: write the parentheses for the one meant, `<a - (b >> n)>` or `<(a - b) >> n>`
```

The line and column are the shift's. An operand longer than 60 bytes, or on
more than one line, is shown as `...`.

## Found in real code

shifted came from [#583](https://github.com/kmoneil/zigvet/issues/583), the
round trip of a time client,
`when.until(now) -| ((went -| came) >> 12) * 1000 >> 20`. It was always 0,
which is a believable round trip, and only a test with a known answer found
it.

Over Zig 0.17.1's standard library and compiler sources, eleven application
repos, fourteen well-known public Zig projects and several thousand more
public files, shifted reports nothing. Of the 37,000 shifts there, 486 are
of a difference in parentheses. Six are of a sum without, four of them
right, which is why a sum is not reported.

[All rules](index.md)
