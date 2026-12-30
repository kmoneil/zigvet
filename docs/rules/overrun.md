---
title: overrun
parent: Rules
---

# overrun

A pointer to a few bytes cast to a pointer to a vector of as many, for
which one of the compiler's backends moves more.

```zig
fn store(dst: []u8, v: @Vector(8, u8)) void {
    const to: *align(1) @Vector(8, u8) = @ptrCast(dst[0..8]);
    to.* = v; // on x86_64 Linux, in Debug, this writes dst[0..16]
}
```

LLVM moves the bytes the vector's lanes hold. To Zig's own x86_64 backend,
the Debug default on x86_64 Linux, a vector is as long as the registers that
hold it, and that is what it moves, whatever the pointer's alignment:

| | its lanes hold | LLVM moves | Zig's own x86_64 backend moves |
|---|---|---|---|
| `@Vector(4, u8)`, `@Vector(2, f16)` | 4 | 4 | 16 |
| `@Vector(8, u8)`, `@Vector(4, i16)`, `@Vector(2, f32)` | 8 | 8 | 16 |
| `@Vector(3, f32)` | 12 | 12 | 16 |
| `@Vector(16, u8)`, `@Vector(4, f32)` | 16 | 16 | 16 |
| `@Vector(3, u64)`, `@Vector(24, u8)` | 24 | 24 | 32 |

So a store overwrites what comes after its memory, and a load reads that,
and faults where a mapping ends. `@ptrCast` takes the pointer, no safety
check sees what is moved, and the tests pass on a Mac and in every release
mode. What breaks is a Debug build on x86_64 Linux, and most often
something else in it: the next allocation's header, or a row already
written.

The fix is to point at an array, which is as long as it says under every
backend. A vector is stored to one as it is, and one is loaded as a vector
where that type is given:

```zig
fn store(dst: []u8, v: @Vector(8, u8)) void {
    const to: *align(1) [8]u8 = @ptrCast(dst[0..8]);
    to.* = v;
}

fn load(src: [*]const u8) @Vector(8, u8) {
    return @as(*align(1) const [8]u8, @ptrCast(src)).*;
}
```

Where the memory is of the vector's own numbers there is nothing to cast:
`dst[0..8].* = v;`. For others, `@bitCast` does it:
`dst[0..8].* = @bitCast(v);` with `v: @Vector(4, i16)`.

Where the array costs something that was measured, keep the pointer for the
backends to which the vector is no longer than its lanes:

```zig
if (@sizeOf(@Vector(8, u8)) == 8) {
    @as(*align(1) @Vector(8, u8), @ptrCast(dst)).* = v;
} else {
    dst[0..8].* = v;
}
```

## What overrun reports

A `@ptrCast` whose result is a pointer to a vector, by the type it is given
in an `@as`, a declaration, the function's return type, or a parameter of a
function in the same file. The file shows the vector's length and its
numbers, by themselves or through names (`const V8 = @Vector(lanes, u8);`),
and they hold fewer than 16 bytes, or 17 to 31. What is cast points at
numbers, or arrays of them: `x[i..][0..8]`, `&x[i]`, `p + i`, `x.ptr`, or a
name for one of these or of such a type.

`std.mem.bytesAsValue(V, bytes)` and `std.mem.bytesToValue(V, bytes)` make
the same cast, and are reported alike.

A cast to `[*]V` or `[]V` is reported where the vectors lie further apart
than LLVM has them, 16 bytes where that is 8 or fewer: `v[1]` is then read
from, or stored to, the wrong place.

Not reported:

- a load from memory that is shown to be as long as what is moved, such as
  a `*const [16]u8`. A store there is, since it overwrites the rest of it;
- memory that may be a vector's own: a pointer to one, or to an element of a
  `[]V`, a field or a capture is right under each backend, which lays them
  out as it moves them. Nor an `*anyopaque`, or memory whose type is in
  another file, unless it is sliced to the vector's own length
  (`img.data[0..8]`);
- a vector whose length or number a parameter picks;
- a vector of `bool`, or of numbers of less than a byte;
- a cast after a test, in its function, of `builtin.zig_backend` or of the
  `@sizeOf` of a vector, by itself or through a declaration of the file, or a
  function of it that returns a `bool`; in a file that refuses a backend at
  the top of a container, in a `comptime` block that calls `@compileError` or
  `assert`; or in a function that is not `pub` and is named only in branches
  on such a test;
- code for another CPU: after the name of one in its function
  (`builtin.cpu.arch == .aarch64`), or in a file with an `addrspace` or a
  `@workItemId`, which is a GPU's.

Reported though the build may be right:

- a file that is only ever built for another CPU, such as wasm32, where only
  `build.zig` or a comment says so;
- a build that asks for LLVM for every artifact, with `.use_llvm = true`. A
  library's consumers do not inherit it.

## The report

```
path:line:col: overrun: `@ptrCast(<bytes>)` points at a vector of 8 bytes, `@Vector(8, u8)`, and Zig's own x86_64 backend, the Debug default on x86_64 Linux, moves 16 for it: a store overwrites the 8 after them, and a load faults where a mapping ends, while LLVM's, in every release mode and on aarch64, is right
    hint: point at the array, which is 8 bytes under every backend: `*align(1) [8]u8` for `*align(1) @Vector(8, u8)`; a vector is stored to it as it is, and what is loaded is a vector where that type is given
```

For a pointer that is only read through, "the 8 after them are read too,
which faults where a mapping ends". The line and column are the cast's.

## Found in real code

overrun was written for an image decoder
([#569](https://github.com/kmoneil/zigvet/issues/569)), whose planes were
each overrun by 8 bytes. The first sign was the allocator's "free of invalid
memory" some calls later, in a program that used the library. In the release
that had it, overrun reports both of the casts whose length is not a
parameter's.

It reports nothing in Zig 0.17.1's standard library and compiler, nor in the
public projects zigvet is tried on, which cast to vectors of 16 bytes and
more.

In 985 public files found by searching for pointers to vectors, it reports
44 casts in 19. Each is of 4 or 8 bytes: a video decoder that stores a
frame's blocks, the last of them past its end, a JSON writer's copy of a
short string, a search that ends with the last 8 bytes of a slice. Two of
the 19 are built for wasm32 alone, where the cast is right. Five files of
kernels for a GPU, which have such casts too, are not reported.

[All rules](index.md)
