---
title: mixed
parent: Rules
---

# mixed

`&`, `^` and `|` mixed without parentheses, in an order Zig groups one
way and C the other.

```zig
/// The last byte of a character's UTF-8 form.
fn continuation(c: u21) u8 {
    return @intCast(0x80 | c & 0x3f);
}
```

Zig gives `&`, `^` and `|` one precedence and groups them left to right,
so this is `(0x80 | c) & 0x3f`: the mask takes the 0x80 off again, and the
byte is not a continuation byte. C, C++, Java, JavaScript, Rust and Python
bind `&` tighter than `^` and `^` tighter than `|`, and read
`0x80 | (c & 0x3f)`, as does anyone who learned bit operations from one of
them. (Go and Swift bind `&` tighter too, but give `^` and `|` one
precedence, as Zig does.)

The compiler says nothing, and `zig fmt` neither adds parentheses nor
spaces the operators by how they group. `a | b & c` gives the same value
either way unless a bit is set in `a` and not in `c`, so a test can pass
over it.

The fix is to write the parentheses, `0x80 | (c & 0x3f)`, or
`(0x80 | c) & 0x3f` where that is what is meant.

## What mixed reports

A chain of `&`, `^` and `|` with no parentheses between them, in which one
binds tighter in C than the one before it:

- an `&` after a `|` or a `^`: `a | b & c`, `a ^ b & c`;
- a `^` after a `|`: `a | b ^ c`.

That is exactly where the two groupings differ. A chain is reported once,
at the first such operator, however many follow it, and the report groups
the whole chain both ways: for `a | b & c & d` those are
`(a | b) & c & d` and `a | (b & c & d)`. Parentheses around `b & c` alone
would leave `(a | (b & c)) & d`, which is neither.

Not reported:

- a chain both group the same way: `a & b | c`, `a & b ^ c`, `a ^ b | c`;
- one operator throughout, `a | b | c`;
- a mix with parentheses, whichever way they group it;
- `<<`, `>>`, `+` and the other operators beside them, which bind tighter
  than all three in Zig and in C;
- `==` and the other comparisons, which bind looser than all three in Zig:
  `flags & mask == 0` is `(flags & mask) == 0`, the reading that is meant;
- `orelse` and `catch`, which share the precedence of the three:
  `x orelse 0 | y` is `(x orelse 0) | y`.

## The report

```
path:line:col: mixed: Zig groups this as `<(a | b) & c>`: `&`, `^` and `|` share one precedence, left to right, where C, Rust and Python bind `&` tighter than `^` and `^` tighter than `|`, and read `<a | (b & c)>`
    hint: write the parentheses for the one meant, `<a | (b & c)>` or `<(a | b) & c>`
```

The line and column are the operator's, the first that binds tighter in C
than the one before it. An operand longer than 60 bytes, or on more than
one line, is shown as `...`.

## Found in real code

mixed came from [#415](https://github.com/kmoneil/zigvet/issues/415), a
bitmask over rows of bits, `w.* = once | opposite & up_left;`, meant as
`once | (opposite & up_left)`. It masked every bit with `up_left`, and
only a randomized test found it.

Over Zig 0.17.1's standard library and compiler sources, eleven
application repos and fourteen well-known public Zig projects, mixed
reports nothing. More than 400 mixes there are written with parentheses,
and the six without them are ones Zig and C group the same way.

[All rules](index.md)
