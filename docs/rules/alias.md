---
title: alias
parent: Rules
---

# alias

An anonymous initializer assigned to a place that it reads after storing
to it: an element reading what an earlier one stored, or, for a union or
an optional, any element reading the place at all.

```zig
if (ext[1] < ext[0]) ext = .{ ext[1], ext[0] };
```

Zig 0.17.0 writes an anonymous initializer straight into the place it is
assigned to, an element at a time in the order written. So this stores
`ext[1]` into `ext[0]`, then reads `ext[0]` back for the second element,
which is now `ext[1]` too: the swap gives `{ ext[1], ext[1] }`, in every
build mode, with no diagnostic. The same goes for a shift
(`d.rate = .{ new, d.rate[0] }`), a rotate, and a struct swap
(`p = .{ .x = p.y, .y = p.x }`). A typed initializer, `P{...}` or
`[_]T{...}`, is built aside and then copied, so it is safe and not
reported.

The fix is to copy the old value first and read the copy, or to assign the
fields one at a time, each read before it is overwritten.

## A destructuring assignment

A destructuring assignment of an anonymous initializer is written the same
way: Zig takes the targets' addresses, then evaluates each element and
stores it into its target before the next one.

```zig
lo, hi = .{ n - 1 - hi, n - 1 - lo };
```

This stores into `lo` first, so the second element reads the new `lo`:
mirroring columns 0..1 of 4 gives `{ 2, 1 }`, not `{ 2, 3 }`. A swap,
`a, b = .{ b, a }`, leaves both holding `b`. Measured on 0.17.1, in
every build mode
([#405](https://github.com/kmoneil/zigvet/issues/405)). A typed
initializer (`[2]u8{ b, a }`), a vector and a call are built aside first,
so they are safe and not reported.

## A union's tag, and an optional's or error union's mark

A union is given its tag, an optional is marked not null, and an error
union is marked not an error, before any element of the initializer is
evaluated. So even the only element can read what was stored:

```zig
left = .{ .pair = try alloc(arena, .{ .left = left, .right = right }) };
```

This stores `.pair` into `left`, then copies `left` into the new node as
its left side: tagged `.pair`, its payload the old `f64`'s bytes. The node
is corrupt from the start, and a later `switch` on it panics or follows a
float as a pointer. It is the natural way to build a left-associative
binary node in a recursive-descent parser's loop, and was written eight
times into one project's two parsers (#152). The optional case is the same:
`span = .{ if (span) |s| s[0] else t, t }` with `span` null takes the
`s[0]` branch, as `span` is already marked not null. Measured on 0.17.0, in
every build mode.

The fix is to build the value in a local first, then assign it:

```zig
const combined = try alloc(arena, .{ .left = left, .right = right });
left = .{ .pair = combined };
```

## What holds the place

The place may be a field, and what its initializer reads the whole value
that holds it ([#573](https://github.com/kmoneil/zigvet/issues/573)):

```zig
const Size = union(enum) { auto, px: f64 };
const Axis = struct { size: Size = .auto, edge: f64 = 1 };

fn height(a: Axis) f64 {
    return switch (a.size) {
        .auto => 6 + a.edge,
        .px => |h| h,
    };
}

fn fix(v: *Axis) void {
    v.size = .{ .px = height(v.*) };
}
```

`.px` is stored as the tag of `v.size` before `height` is called, so the
copy of `v.*` it is given says `.px` where the field was `.auto`, and
`height` returns a payload nobody has written. In Debug that is a filler
that as an `f64` is about -4e-103, so it acts as a 0 and tests can pass;
a release build uses whatever the memory held. An optional or error union
field is marked first in the same way. A struct field's first element
reads what was there, and only a later one what was stored. Measured on
0.17.1, in Debug and ReleaseSafe.

The fix is the same: `const h = height(v.*);`, then
`v.size = .{ .px = h };`.

A method of the file that takes its receiver by value reads all of it too,
so `v.size = .{ .px = v.height() }` is the same bug, called on a pointer
or not ([#582](https://github.com/kmoneil/zigvet/issues/582)). It is as
easily written of the place itself:

```zig
pace = .{ .speed = speed, .ours = pace.at(now), .real = now };
```

With `fn at(pace: Pace, now: u64) u64`, `at` is given a `pace` with the new
speed and the old `ours`, and the clock this came from jumped back.
Measured on 0.17.1, in every build mode.

## What alias reports

An element of an anonymous initializer assigned with `=`, in parentheses or
not (`p.* = (.{ .x = p.y, .y = p.x })` is written in place too,
[#407](https://github.com/kmoneil/zigvet/issues/407)), that reads, by the
same path, a field or literal index an earlier element stored (by field name,
in the order written, or by position), or reads the whole place, or a part
of it holding a stored slot (`f(p.*)`), after an element has stored into it.
Nested anonymous initializers are followed field by field. In a
destructuring assignment each target is a place of its own, and an element
is checked against what every earlier element stored, by the same rules; a
target's index read anew counts too (`j, a[j] = .{ 2, a[j] }` stores into
the old `a[j]` and reads the new one). A target declared there
(`const t, x = ...`) is not in scope in the initializer, so nothing reads
it.

For a union, an optional or an error union, any element reading the whole
place, or a part of it holding the place (`h` for `h.e = ...`), is
reported, and for a union a read of a field other than the one being given
a value. That holds when the file declares the place a tagged union
(`union(enum)` or `union(T)`), an optional or an error union, and for an
initializer of one field into a place whose type the file does not show,
such as a type from another file or a local set from a call, which is
taken for a union. Then only a read of the whole place is reported. A
struct given one field could be reported there too, but of the 3,050 such
initializers in Zig 0.17.0's sources and twenty-six projects, none was. A
local copied from a name or a field whose type the file shows has that type
(`var reply = last;` with `last: anyerror!Reply`,
[#327](https://github.com/kmoneil/zigvet/issues/327)).

What holds the place counts as read where all of it is handed on, as an
argument of a call or an element of an initializer: `v.*` for a place
reached through `v`, or `v` itself where the file shows that it is a
struct, a union or an array and no pointer to one. So does a wider one
(`f(b.*)` for `b.axis.size = ...`), as far as the file shows no pointer
between it and the place.

A test of whether the place is null, made in its own initializer
(`label == null`, `label != null`, `label orelse d`, `if (label) |l|`,
`while (label) |l|`), is reported whatever the file declares, as only an
optional can be tested so (an error union's `if` needs `else |e|`), and
the test always finds a value:

```zig
var label = first;
if (label == null) label = .{ .text = other, .wrap = if (label) |l| l.wrap else null };
```

Here `label` is null, so the `if` should give `null`; it takes the other
branch and reads a `wrap` nothing has written. The parser this came from
passed its tests in Debug and failed them in ReleaseSafe (#322). Measured
on 0.17.1, in every build mode.

So is a test of whether the place holds an error (`if (reply) |r| ...
else |e| ...`, its `while`, `reply catch ...`, `try reply`), as only an
error union can be tested so. It never finds one:
`reply = .{ .code = 200, .retried = if (reply) |_| true else |_| false }`
gives `.retried = true` when `reply` held an error, in every build mode
(#324).

Not reported: an element reading the slot it is about to store, which is
fine and common (`lo = .{ .x = @min(lo.x, q.x), .y = @min(lo.y, q.y) }`);
an index that is not a literal, which could be either; and reads of no
memory of the place: its address (`&p.step`), the pointer it is reached
through (`.owner = b` in `b.* = .{...}`), anything shorter than it that may
be such a pointer, a `return`, and compile-time builtins such as
`@sizeOf`. Nor, for a union, its own field (`t = .{ .leaf = t.leaf + 1 }`
reads the payload before it is written), nor for an optional its payload
(`o.?`), nor a struct the file declares given one field: its omitted
fields are given their defaults after the fields named, so
`c = .{ .a = sum(c) }` reads `c` as it was. Two names for the same memory
are out of reach.

Nor is the place, or what holds it, handed to a function of the file that
uses only fields of its parameter that nothing has been stored in yet:
with `fn half(pace: Pace) u64 { return pace.ours / 2; }`,
`pace = .{ .speed = speed, .ours = pace.half() }` reads the old `ours`.

Nor, for what holds the place: a pointer to it (`height(v)` with
`v: *Axis`), or a method called on it that takes one or that the file does
not show, which may read the place, but only the callee shows; a part of it
(`if (b.maybe) |m| m.edge else 0`), or a slice of an array, which copies
nothing; and an initializer of one field into a place whose type the file
does not show, which may be a struct.

Nor are two shapes that read what was stored on purpose: a slot stored with
what it holds already (`.superblock = self.superblock`), which reads the
same afterwards; and a whole struct given its fields by name, none of them
read from what it held, which is being made afresh, so that
`self.* = .{ .arena = .init(gpa), .allocator = self.arena.allocator() }`
reads back the field it has just set because that is the one it means. A
swap or shift reads what the place held, by position, by name, or into
part of a struct, and is still reported. So is a whole struct handed to a
function of the file that reads a field not stored yet, and a value read
back from a variable, local or global, that is declared with one:
`pace = .{ .speed = speed, .ours = pace.speed }` gives `.ours` the new
speed, where the one `pace` held is what it means. One declared
`undefined` held nothing, and what a pointer points to may be memory just
allocated, as it was in all 33 such places found in public code, so
`p.* = .{ .speed = speed, .ours = p.speed }` is not reported, a bug or not.

## Found in real code

Over Zig 0.17.0's standard library and compiler sources and seven
application repos, alias found one real defect and no false positive.

[All rules](index.md)
