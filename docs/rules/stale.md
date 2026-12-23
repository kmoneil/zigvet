---
title: stale
parent: Rules
---

# stale

An `ArenaAllocator` or `FixedBufferAllocator` copied by value, then
allocated from through the original.

```zig
fn build(gpa: std.mem.Allocator) error{OutOfMemory}!Records {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    return .{ .arena = arena, .keys = try keysOf(a) };
}
```

A literal's fields run in order, so `.arena = arena` copies the arena
before `keysOf` runs, and `a` points at the local, not at the copy. Both
allocators keep their state in their own struct, and the copy never learns
what the original does after it. An arena's buffer added then is on the
original's list alone, so `deinit` through the copy leaks it, and
`std.testing.allocator` reports it as leaked. A fixed buffer allocator's
copy keeps the `end_index` it had, so its next allocation hands out the
bytes the original just did, and the two write over each other. It compiles clean in every build mode
([#338](https://github.com/kmoneil/zigvet/issues/338)).

The fix is to allocate first and copy last:

```zig
const keys = try keysOf(a);
return .{ .arena = arena, .keys = keys };
```

or, once the copy is made, to allocate through its own `allocator()`
(`r.arena.allocator()`).

## What stale reports

A local whose type is written `ArenaAllocator` or `FixedBufferAllocator`,
`std.heap.` or not, in its annotation or as the receiver of the `init`
that makes it (`std.heap.ArenaAllocator.init(gpa)`), copied by value: the
local read whole as the value of a field of a struct literal
(`.arena = arena`), of an assignment (`records.arena = arena;`), or of a
local's initializer (`var copy = arena;`). It is reported at the copy when
the original is used after it, through an allocator taken from it
(`const a = arena.allocator();`, declared before or after the copy) or a
call of `arena.allocator()`:

- in a later field of the same literal
  (`.{ .arena = arena, .keys = try keysOf(a) }`);
- or, when the statement makes the copy on every path (an assignment or a
  local's initializer, the copy its value or a field of a literal that
  is), in a later statement of its block, at any depth
  (`r.arena = arena; r.keys = try a.alloc(u64, n);`).

Not reported:

- the copy as the last use of the original, the usual hand-off, with
  allocation through the copy after it;
- a use before the copy, in an earlier field of the literal
  (`.{ .keys = try keysOf(a), .arena = arena }`) or an earlier statement;
- a use in a `defer` or `errdefer`, or after a statement that gives the
  local a new value whole (`arena = .init(gpa);`);
- a use of an allocator's name after it is given the copy's
  (`a = r.arena.allocator();`), and a fixed buffer allocator's copy that
  is put back (`const saved = fba; ...; fba = saved;`), which rewinds it
  ([#472](https://github.com/kmoneil/zigvet/issues/472));
- a copy in a branch with the use after the branch, which may be on
  another path (`if (keep) return .{ .arena = arena };`);
- the local assigned to `_`, passed by value to a call, or returned on its
  own;
- `arena.state` read out, which is how std means an arena's state to be
  kept and promoted again, and a method of the original other than
  `allocator()`;
- any other allocator.

## Found in real code

Over Zig 0.17.1's standard library and compiler sources, stale reports
nothing. Over the application repos, two, both real and both the issue's
shape, in the chart library it was found in: a JSON payload parser and a
GeoJSON loader that each return `.{ .arena = arena, ... }` with the last
field built through the arena's allocator (`try fromValue(a, v)`,
`try regions.toOwnedSlice(a)`). Over fourteen well-known public Zig
projects, one, real and the same shape: a terminal's font configuration
key, whose literal copies its arena and then calls
`descriptors.toOwnedSlice(alloc)`.

[All rules](index.md)
