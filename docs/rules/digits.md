---
title: digits
parent: Rules
---

# digits

A number read out of text a digit at a time, with nothing that bounds how
many digits there are.

```zig
/// The width a format asks for: 12 in "12d".
pub fn width(text: []const u8) usize {
    var n: usize = 0;
    var i: usize = 0;
    while (i < text.len and std.ascii.isDigit(text[i])) : (i += 1) n = n * 10 + (text[i] - '0');
    return @min(n, 64);
}
```

The loop runs for as long as there are digits, and twenty of them can be
more than a `usize` holds: a panic in Debug and ReleaseSafe, a wrong
number in ReleaseFast. Whoever writes the text picks how many there are,
so where it is a format, a request or a file, one line of it stops the
process. The `@min` is the bound that was meant, and it comes too late.
`std.fmt.parseInt` returns `error.Overflow` for the same text, and a loop
written by hand loses that.

The fix is to say in the loop what happens past the most the number may
be: saturate (`n = n *| 10 +| (text[i] - '0')`), or stop
(`if (n > 64) return 64;`). Or find where the digits end and give them to
`std.fmt.parseInt`.

## What digits reports

`n = n * 10 + digit` in a loop, with `n` a local of an integer type
declared before the loop. A digit is a character less `'0'` (or 48), such
a one through `@as` or `@intCast`, `std.fmt.charToDigit`'s, or a local
set to one of these; `n * 10 + c - '0'` is read too.

Only where the loop ends with the text or with the digits:

- a `for` over the text, or a `while` whose condition asks only whether an
  index is within the text's `.len` and what the character is
  (`isDigit(c)`, `c >= '0'`);
- and the text comes from outside the function: a parameter, a field of
  one (`self.bytes`), what is left of either from some place on
  (`text[start..]`), or characters that a method of a parameter gives
  (`self.peek()`).

Not reported, where something bounds the digits or may:

- any other comparison in the loop: of the number
  (`if (n > max) return error.TooBig;`), of a count of digits, of an index
  (`i < start + 10`). A comparison made only on the loop's last turn, in a
  block that then returns, bounds nothing;
- the number used in the loop for more than the step and what is returned
  (`n = @min(n, max)`, `if (tooBig(n))`);
- the text's `.len` held before the loop to what the type has room for
  (`if (text.len > 9) return null;` for a `u32`), or compared with a limit
  whose value the file does not show;
- the same without the zeros the text starts with, when the number is 0 at
  the loop: they add nothing to it
  (`if (std.mem.trimStart(u8, text, "0").len > 38) return error.TooLong;`
  for an `i128`). A trim of the end, or of other characters, holds no
  digits back;
- a function that is not `pub`, when every call the file has of it gives
  it a text of a fixed width (`digits(text[0..4])`, a year), or one held
  so, there or in the function of the file that returned it
  (`const parts = split(text) orelse return null; digits(parts[0])`, where
  `split` returns only after `if (parts[0].len > 2) return null;`). Calls
  in tests are not counted;
- a slice with an end (`text[a..b]`), an array, a local buffer the program
  printed the number to itself, and a `comptime` parameter;
- `*|`, `+|`, `*%`, `+%`, `std.math.mul`, which say what happens, and a
  float, which does not overflow so;
- another base, and `n *= 10;` with the digit added after;
- numbers past the first eight of one loop, a text in a function that
  compares lengths more than 64 times before the loop, and one that a
  function with more than sixteen `return`s gives, which keep a file made
  to be slow from being so.

## The report

```
path:line:col: digits: `<step>` reads as many digits as `<text>` holds, with nothing in the loop to bound them, and `<n>`, a `<type>`, can overflow from <count> of them: a panic in Debug and ReleaseSafe, a wrong number in ReleaseFast, for whoever writes the text
    hint: saturate, `<n> = <n> *| 10 +| <digit>`, stop inside the loop once `<n>` is past the most it may be, or use `std.fmt.parseInt`, which returns `error.Overflow`
```

The count is the fewest digits that can be past the type: 3 for a `u8`,
10 for a `u32`, 20 for a `u64` and for a `usize`. For characters a method
gives, the message says "reads digits for as long as they come". The line
and column are the step's.

## Found in real code

digits was written for a date formatter that read a directive's width so
([#515](https://github.com/kmoneil/zigvet/issues/515)): the width was held
to 64 right after the loop.

About forty-five loops in Zig 0.17.1's standard library and compiler sources,
eleven application repos and fourteen well-known public Zig projects read
a number so, and most of them bound it. digits reports six, five of them
bugs:

- a terminal's reader of escape sequence parameters, in libvaxis and in a
  copy of it in flow, reads some of them as a `u8`: a program that prints
  `999` for one panics the terminal it runs in;
- lightpanda reads the two numbers of `:nth-child(2n+1)` into an `i32`,
  from a page's own selectors;
- it reads the fraction of an RFC 3339 time's seconds into a `usize`, and
  checks for more than nine digits once the loop is done. Nothing there
  asks for that format yet.

The sixth reads a count that the project's own compiler printed, in a test
runner. The date parsers there, whose helpers read any text and are given
two characters or four, are what the rule on calls leaves out.

[All rules](index.md)
