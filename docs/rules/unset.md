---
title: unset
parent: Rules
---

# unset

A struct made by `create` and filled one field at a time, where a field
with a default is never set.

```zig
const Thing = struct {
    gpa: std.mem.Allocator,
    count: u32,
    extra: ?Extra = null,

    fn deinit(t: *Thing) void {
        if (t.extra) |e| t.gpa.free(e.buf);
        t.gpa.destroy(t);
    }
};

fn make(gpa: std.mem.Allocator, count: u32) !*Thing {
    const t = try gpa.create(Thing);
    t.gpa = gpa;
    t.count = count;
    return t; // `extra` is never set: its `= null` does not apply here
}
```

`create` returns memory that holds nothing yet. A field's `= default` is
applied only by a struct literal, so a field the function never assigns
holds whatever bytes were there, and is read that way later. Filling a
struct field by field is the natural way to build it in place, where it
holds something that must not be copied (an `ArenaAllocator`, a mutex),
and a field added to the struct later, with a default, is missed without
a word.

Tests do not catch it. Debug and ReleaseSafe fill new memory with `0xaa`,
and an optional's flag is read from a bit that is 0 in `0xaa`, so `extra`
reads as `null` and every test passes. ReleaseFast writes nothing, and the
allocator's reused bytes decide: in the program this rule comes from
(#376), two `?T = null` fields added to a struct built this way made a
ReleaseFast binary segfault in `deinit` on about 300 inputs, through a
garbage allocator inside the optional, while Debug and ReleaseSafe builds
of the same commit passed everything.

Fill it with a literal, in place:

```zig
fn make(gpa: std.mem.Allocator, count: u32) !*Thing {
    const t = try gpa.create(Thing);
    t.* = .{ .gpa = gpa, .count = count };
    return t;
}
```

The literal applies every default, and a field without one that is left
out is a compile error, so a field added later cannot be missed either. A
literal assigned through the pointer is written in place; a field that
must be set after (a pointer to another field) can be `undefined` in the
literal and assigned on the next line.

## What unset reports

A local declared from a call of `create(T)` or `alignedCreate(T, ...)`,
under `try` or `catch` or neither, where `T` is a struct the file
declares (by name, an alias, `Self` or `@This()`). It is reported at its
name when the statements after it in its block:

- assign its fields through it (`t.count = n;`, or `t.*.count = n;`),
  every field of `T` without a default among them: the fill is meant to
  be whole;
- hand it on: return it, store it (`self.head = n;`, a field of a
  literal), or pass it to a call of a function the file does not declare
  (`try list.append(gpa, n);`);
- and never assign through it some field of `T` that has a default, other
  than `undefined`, and is not `comptime`.

A function of the file the local is handed to (`note(t)`,
`Thing.note(t)`, `t.note()`) is followed into: what it does with the
parameter counts as done to the local, so a field it assigns is set, and
one it only reads is not. Each function is followed once.

A compound assignment (`t.hits += 1;`) reads the field, so it does not set
it. `t.* = undefined;` before the fields does not count as filling it.

## Not reported

- The whole struct assigned, `t.* = .{ ... }` or any value but
  `undefined`, which applies the defaults, here or in a function of the
  file it is handed to.
- A fill that leaves a field without a default unset: it is not meant to
  be whole, and whoever finishes it may use a literal (a pool's `take`
  that sets one field and leaves the rest to its caller).
- A field assigned anywhere after the declaration, on any branch; a part
  of it assigned (`t.list.items = ...`); its address taken
  (`init(&t.list)`); or a method called on it (`t.map.clear()`): any of
  these may set it.
- The local passed to a builtin (`@field(t, ...)`), a byte view of it
  (`std.mem.asBytes(t)`), a method the struct does not declare called on
  it, or the local copied into another name or given to a labeled block's
  result (`break :blk t`): something there may fill it some other way.
- A struct the file does not declare, whose fields the syntax does not
  show, and a file that is itself the struct (`const Node = @This();` at
  its top).
- A local that is never handed on, used and destroyed in the function.
- Uses in a `defer` or `errdefer`.

`std.heap.MemoryPool`'s `create()`, which takes no type, is not followed.
