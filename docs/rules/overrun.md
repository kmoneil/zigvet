---
title: overrun
parent: Rules
---

# overrun

A pointer to a few bytes cast to a pointer to a vector of as many, for
which one of the compiler's backends moves more. And the other way round,
[vectors taken for their numbers](#vectors-taken-for-their-numbers), which
have padding between them.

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

## Vectors taken for their numbers

What a vector is as long as is also how far apart two of them lie, and what
is past its numbers is padding
([#572](https://github.com/kmoneil/zigvet/issues/572)):

```zig
fn sum(points: []const @Vector(2, f32)) f32 {
    const numbers: []const f32 = @ptrCast(points);
    var total: f32 = 0;
    for (numbers) |n| total += n;
    return total;
}
```

Three points are six numbers to LLVM, and twelve to Zig's own x86_64
backend, six of them padding. Nothing faults and no safety check sees it:
the sum is wrong, in a Debug build on x86_64 Linux. LLVM pads too, to the
next power of two, so a vector of three is wrong in every build:

| | its numbers hold | apart under LLVM | apart to Zig's own x86_64 backend |
|---|---|---|---|
| `@Vector(4, u8)` | 4 | 4 | 16 |
| `@Vector(2, f32)` | 8 | 8 | 16 |
| `@Vector(3, f32)` | 12 | 16 | 16 |
| `@Vector(4, f32)`, `@Vector(2, f64)` | 16 | 16 | 16 |
| `@Vector(3, f64)` | 24 | 32 | 32 |
| `@Vector(5, f64)` | 40 | 64 | 48 |
| `@Vector(6, f64)` | 48 | 64 | 48 |

The bytes have the padding as well. `std.mem.sliceAsBytes(points)` of the
three is 48 bytes long, so a file written with them is not the one a release
build reads, and a hash or a comparison takes in bytes that nobody has set,
so two equal vectors may differ.

The fix is to keep the numbers as arrays, `[]const [2]f32`, which lie as far
apart as they are long everywhere. Or go through the vectors:

```zig
var total: @Vector(2, f32) = @splat(0);
for (points) |p| total += p;
return @reduce(.Add, total);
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

For vectors taken for their numbers, a `@ptrCast` of a `[]V`, a `[*]V` or a
`*[n]V` to a pointer to numbers, or to arrays of them, where the vector has
padding under one backend at the least. Of bytes, as `std.mem.sliceAsBytes`,
`std.mem.asBytes` or `@ptrCast` gives them, those given straight to what
goes by how many there are: `write`, `writeAll`, `writeStreamingAll`, `read`,
`readSliceAll`, `update`, `hash`, `eql`, `send` and the like, and
`std.mem.bytesAsSlice` for numbers. There one vector's own are enough
(`hasher.update(std.mem.asBytes(&v))`).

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
- one vector's pointer cast to its own numbers (`*const [2]f32`, or a `[*]`
  of them), which come first, and the address of an element (`&points[i]`),
  which may be meant as one;
- vectors of three cast to arrays of four (`[]const [4]f32`), whose last is
  the padding, and the same for others that are as long under each backend.
  Nor a pointer to an array as long as the vectors are with LLVM's padding
  (`*const [8]u8` of two `@Vector(3, u8)`), which has counted it;
- a `@memset` of the numbers, which sets the padding too, and bytes given to
  anything else, such as a `@memcpy` into more of the same vectors;
- code for another CPU: after the name of one in its function
  (`builtin.cpu.arch == .aarch64`), or in a file with an `addrspace` or a
  `@workItemId`, which is a GPU's.

Reported though the build may be right:

- a cast to numbers that are each treated alike, as a loop that fills or
  scales them all: the padding is then only filled too;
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

For vectors taken for their numbers:

```
path:line:col: overrun: `@ptrCast(points)` takes vectors, `@Vector(2, f32)`, for their numbers alone, and to Zig's own x86_64 backend, the Debug default on x86_64 Linux, the 8 bytes of each have 8 of padding after them, which is among the numbers there, while LLVM, in every release mode and on aarch64, adds none
    hint: keep them as arrays, which lie 8 bytes apart under every backend: `[2]f32` for `@Vector(2, f32)`; a vector is stored to one as it is, and one is loaded as a vector where that type is given
```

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

Vectors taken for their numbers are rare: 2 of 5,328 public files do it. A
renderer finds the vertices it already has by a hash map, whose hash and
`eql` take the bytes of a `@Vector(3, f32)`, so the same vertex may be added
again, in every build. The other fills a `[]@Vector(2, f32)` with random
numbers through a `[]f32`, which fills the padding too.

[All rules](index.md)
