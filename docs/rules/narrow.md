---
title: narrow
parent: Rules
---

# narrow

A narrow unsigned integer plus or times a constant, as a slice's bound,
an index or a call's argument, or stored where a wider type is written,
computed in its own narrow type.

```zig
/// The u32 at offset in sub, when the u16 at offset + 4 is 0x8000.
pub fn tagged(sub: []const u8, offset: u16) ?u32 {
    if (offset == 0 or @as(usize, offset) + 6 > sub.len) return null;
    if (std.mem.readInt(u16, sub[offset + 4 ..][0..2], .big) != 0x8000) return null;
    return std.mem.readInt(u32, sub[offset..][0..4], .big);
}
```

Zig computes `x + 4` in `x`'s own type and widens only the result to the
`usize` a slice takes. The bounds check is widened and passes for
`offset` 0xFFFC to 0xFFFF in a slice of 64 KB or more; the index on the
next line is not: `offset + 4` overflows `u16`, a panic in Debug and
ReleaseSafe and the wrong bytes in ReleaseFast and ReleaseSmall. A
fuzzer seldom builds a slice that long with an offset that high.

The fix is to widen before the arithmetic, `@as(usize, offset) + 4`, or
to take the offset as a `usize`, so that no sum of it is computed narrow.

A sum passed to a call is the same: the parameter's `usize` widens only
the result. Zig 0.17.1's TLS client reads a ServerHello so:

```zig
const legacy_session_id_echo_len = hsd.decode(u8);
try hsd.ensure(legacy_session_id_echo_len + 2 + 1);
const legacy_session_id_echo = hsd.slice(legacy_session_id_echo_len);
```

`Decoder.ensure` takes `amt: usize`, but the sum is a `u8`, and a session
ID length of 253 to 255 overflows it: a panic in Debug and ReleaseSafe,
and in ReleaseFast a check of 0 to 2 bytes that passes, after which
`slice` reads past the message. The ServerHello comes before anything is
authenticated, so any server, or anyone in its path, can send it
([#368](https://github.com/kmoneil/zigvet/issues/368)).

And so is a sum stored where a wider type is written
([#418](https://github.com/kmoneil/zigvet/issues/418)):

```zig
const Base = struct { num: u32, den: u32 };

/// The numerator is one more than a 16-bit number from a file: 1 to 65536.
pub fn baseOf(bytes: *const [6]u8) Base {
    return .{
        .num = 1 + std.mem.readInt(u16, bytes[0..2], .little),
        .den = 1 + std.mem.readInt(u32, bytes[2..6], .little) % 100_000,
    };
}
```

The field is a `u32` so that it can hold 65536, but the sum is made in
`u16` and overflows at 0xFFFF, the one value the wider field was written
for: a panic in Debug and ReleaseSafe, and a numerator of 0 in
ReleaseFast. `const sum: u32 = a + 1;` with `a: u16` is the same.

And one passed as the value of a call that names a wider type
([#442](https://github.com/kmoneil/zigvet/issues/442)):

```zig
/// A sound's byte rate, in the 32 bits its header has for it.
pub fn put(out: *[4]u8, block_align: u16) void {
    std.mem.writeInt(u32, out, 48000 * block_align, .little);
}
```

48000 fits a `u16`, so the product is made in `u16` and overflows from a
block of 2 bytes. The `u32` on the same line reads as if it covered the
product, and covers only its result.

## What narrow reports

`x + k`, `k + x`, `x * k` or `k * x`, with `k` a number literal and `x`
an unsigned integer narrower than 32 bits (`u8`, `u16`, `u24`). Declared
so: a parameter, a local's annotation, a local made with `@as(u16, ...)`
or `std.mem.readInt(u16, ...)`, a capture of a slice whose type the
function writes (`for (ends) |end|` with `ends: []const u16`), or a field
of a struct the file declares. Or a local with no type written, made by a
read off the wire: `decode(u8)`, `takeInt(u16, .big)`, `peekInt`,
`readInt`, `takeVarInt` and `readVarInt` give the type they are given,
and `takeByte()`, `peekByte()` and `readByte()` a `u8`, through a `try`.
Constants added or multiplied onto the sum after it are part of it:
`len + 2 + 1` overflows from 253, and is reported whole.

Anywhere in a slice's start or end or an index (`sub[x + 4 ..]`,
`points[start .. end + 1]`, `table[w + i * 2]`), or in a call's argument
(`hsd.ensure(len + 3)`), through the arithmetic around it, but not into a
call or a cast, whose result has a type of its own.

Or stored where a wider unsigned type (or `usize`) is written:

- a declaration with its type written: `const sum: u32 = a + 1;`;
- an assignment to a name or a field declared so:
  `rate.per_second = per_tick * 50;` with `per_second: u32`;
- a field of a struct initializer, `.num = 1 + n` with `num: u32`. The
  struct is the one the initializer names (`Base{ ... }`), or for
  `.{ ... }` the one the place it is written in is declared with: what
  the function returns (through `?T` and `!T`), a declaration's
  annotation, the place it is assigned to, or a field of an initializer
  around it. A struct is read where it is declared, like a function: in
  the file, or at the top of another file checked in the same run.

Or passed as the value of a call that names a wider unsigned type for it:

- a `writeInt`, `std.mem.writeInt(u32, out, 48000 * x, .little)` or a
  writer's `w.writeInt(u32, x * 4, .little)`: its value is the argument
  before the byte order;
- a function whose parameter is declared with the type an earlier
  parameter is given, `fn int(f: *File, comptime T: type, value: T)`,
  called as `f.int(u32, 48000 * x)`. It is read where it is declared: in
  the file, or in another file checked in the same run.

In each of these the wider type is the evidence, and nothing else is
asked of the function.

A slice's bound, an index and a call's argument are reported only in a
function that also treats `x` itself, the same tokens, as an offset into
a slice that can be longer than its type counts:

- it widens `x`: `@as(usize, x)` or any wider unsigned type, or a local
  declared wider with `x` as its initializer (`const end: usize = x;`);
- or it compares `x` with a `.len`, or subtracts it from one
  (`if (off > sub.len or sub.len - off < 4) return null;`), but not that of
  an array whose length `x`'s type holds.

For a call's argument, also where the function takes `x` alone for a
length: as a slice's start or end (`buf[0..len]`), or as an argument of a
call that is not declared narrow (`hsd.slice(len)`), but not a test's
`expect...`, which only compares it. And only where the call may widen
the sum: a function whose parameter is declared wider than `x`
(`fn ensure(amt: usize)`), or a call nothing shows (`hsd.ensure`, of a
type from the standard library). A function is read where it is
declared: in the file, or in another file checked in the same run,
reached through the constants that import it (`table.parse(...)`) or as
a method of a type the receiver is declared with (`d: *Decoder`).

Not reported:

- a function that compares `x` with a constant, which bounds it: a number
  (`if (level > 6) return null;`), a character, `std.math.maxInt(u8) - 2`,
  a name the file gives one (`if (n > max_run) return null;`), or the
  `.len` of an array whose type the file writes, when `x`'s type holds it
  (`if (n > out.len - 2) unreachable;` with `out: *[128]u8`); or that
  `switch`es on it with a range among the prongs (`0...20 =>`);
- an `x` that what makes it holds under where the sum overflows:
  `words * 4` with `const words: u8 = pkt[0] & 0x0f;`, at most 15. A mask,
  a `%`, a `>>` or a `@min` by a constant is read, in `x` itself or in the
  `const` it names, through a cast. `n * 4` with `n` made by `& 0x7f` is
  still reported, since 64 passes a `u8`'s top;
- a narrow sum written where nothing in the function says `x` is an
  offset. Over Zig's standard library, the application repos and
  fourteen public projects there are 29 of those as an index, and none is
  a bug: a loop counter bounded by its loop (`k` of `while (k < 16)`), a
  table index bounded by the table's size. Passed to a parameter
  declared `usize` there are five, none reachable: a cursor's row bounded
  by the screen's height, and scrypt's `2 * r`, whose caller overflows
  first. So `try ensure(len + 2 + 1);` alone in its function is not
  reported, while the same call beside `buf[0..len]` is;
- a parameter declared no wider than `x`, or `anytype`, where the sum is
  narrow by design, in this file or another checked with it
  (`table.parse(data, held + 2)` with `count: u16`;
  [#395](https://github.com/kmoneil/zigvet/issues/395));
- a function of a file imported by path that is not among those checked,
  whose parameter cannot be read: the rule misses rather than reports;
- a call given `x`'s type as an argument, generic over it
  (`r.intRangeLessThan(u8, index + 1, count)`,
  `std.mem.writeInt(u16, out, tracks + 1, .little)`), but for an
  allocation (`gpa.alloc(u8, len + 1)`), whose type is what it allocates;
- a call that names a wider type which the files do not show to be its
  value's, one of the standard library other than `writeInt`
  (`r.intRangeLessThan(u32, index + 1, count)`) or of a file that is not
  checked, unless the function takes `x` for a length, as for any other
  call;
- a sum the function also passes to a parameter declared no wider, where
  it must fit the narrow type anyway (`indent + 4` to `appendNTimes` and
  to the function's own `indent: u8`);
- a sum stored in a place declared no wider (`const next: u16 = a + 1;`),
  or one with no type written, which takes the sum's own; and one stored
  in a signed or a float place;
- a stored sum, or one a call names a wider type for, whose operand is
  itself a cast, `@as(u8, bits) + 3`: the author chose the type the sum
  is made in. The standard library's inflate adds 3 to a `u3` so,
  widened to a `u8` first;
- a sum returned from a function declared wider (`return a + 1;` as a
  `u32`), or inside a cast (`@as(u32, a + 1)`): three places over the
  same code, none a bug;
- a field of a struct whose declaration cannot be read: one of a file
  that is not checked, or an initializer whose type nothing written
  shows, as a call's argument (`take(.{ .num = a + 1 })`);
- an operand the syntax shows is known at compile time: a `comptime`
  parameter, a constant of a container (`const max_depth: u8 = 12;`) or
  a field of one, or a local `const` set to a number. Zig makes the sum
  at compile time then, and one that overflows does not compile;
- `x +% k`, which wraps on purpose, and `x - k`, which underflows at the
  same value however wide it is;
- `usize`, `u32` and wider operands, and signed ones.

## The report

```
path:line:col: narrow: `<sum>` is computed in <type>, `<x>`'s type, and overflows from `<x>` = <n>, before it is widened to the `usize` the index takes
    hint: widen it before the arithmetic, `@as(usize, <x>) + <k>`, or declare `<x>` a `usize`
```

For a call's argument the message ends with where it goes and why `x`
is taken for a length, and the hint widens to the parameter's type:

```
... before it is widened to the `usize` that `ensure`'s `amt` takes; the function takes `len` for a length or an offset in `buf[1..][0..len]`
... before it is passed to `hsd.ensure`; the function takes `len` for a length or an offset in `hsd.slice(len)`
```

For a stored sum it ends with the place and the type it is declared
with. The hint's second half is left out where the operand is a read or
a cast, which has no declaration to widen:

```
... before it is widened to the `u32` `sum` is declared with
... before it is widened to the `u32` the field `num` is declared with
```

And for the value of a call that names its type, with the call:

```
... before it is widened to the `u32` the call to `std.mem.writeInt` names
```

## Found in real code

narrow was written for bugs in one font parser (OpenType and WOFF2),
reachable from a hostile font
([#197](https://github.com/kmoneil/zigvet/issues/197)). Over its
released copies it reports both still there: a device-table offset16
checked wide and then indexed narrow (the first example), and a kern
class table at an offset16 near 0xFFFF in a subtable past 64 KB, read as
`sub[off + 2 ..]` after a check in subtraction form. A third, a glyph's
last contour end of 0xFFFF in `points[start .. end + 1]`, had been fixed
before either copy. Its one other report there is in a test helper that
builds a cmap table, `16 + 2 * n` with `n: u16`, which overflows from
`n` = 32768 but cannot get there: the table's length is cast to a `u16`
first, and that panics from `n` = 8190.

Over Zig 0.17.1's standard library and compiler sources, eleven
application repos and fourteen well-known public Zig projects, it reports
three places, all in the standard library and all as a call's argument:
the TLS client's ServerHello above, and two in scrypt's `kdf`, which
allocates `64 * params.r` and `params.p * 128 * params.r` with `r` and
`p` declared `u30`. Its parameter checks pass `p` = 1 << 23 with `r` = 1,
and `params.p * 128` then overflows: a panic in Debug and ReleaseSafe
(checked on Zig 0.17.1), undefined behavior in ReleaseFast.

The stored form came from a program that makes test values from random
bytes ([#418](https://github.com/kmoneil/zigvet/issues/418)): a time
base's numerator, `1 + readInt(u16, ...)` as a `u32` field, which ran for
a while before the bytes were 0xFFFF. Over the same code as above, about
4,100 sums with a constant are stored in a typed declaration or a
struct's field; the syntax shows a narrow operand in 47 of them, and one
goes to a wider place: a COFF reader in Roc's tests,
`var section_offset: usize = 20 + optional_header_size;` with the size a
`u16` read from the header, which overflows from 65516. Only its own
tests call it, on object files the writer beside it made, so nothing
reaches it today.

The value of a call that names a wider type
([#442](https://github.com/kmoneil/zigvet/issues/442)) came from test
helpers that write a sound file's header field by field: the byte rate as
`48000 * block_align`, and again in another file as
`48000 * channels * (depth / 8)`, each handed to a writer of 32 bits, and
each a panic on the first header with more than one byte to a block.
Both were fixed before the rule read them, and over the same code as
above it reports nothing more.

[All rules](index.md)
