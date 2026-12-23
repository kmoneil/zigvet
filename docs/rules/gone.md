---
title: gone
parent: Rules
---

# gone

A value read through after a statement earlier in its block released it.

```zig
const Stream = struct {
    gpa: std.mem.Allocator,
    id: u32,

    fn destroy(s: *Stream) void {
        s.gpa.destroy(s);
    }
};

fn close(gpa: std.mem.Allocator) !u32 {
    const s = try Stream.create(gpa, 3);
    s.destroy();
    return s.id; // reads freed memory
}
```

The compiler accepts it, and a release build often reads the right value,
since nothing has reused the memory yet. Debug's allocator writes over
what it frees, or unmaps it: a test that compared a destroyed stream's
`id` with what a peer had received failed with `expected 1431655765,
found 3` (0x55555555), and the program above stops with a segmentation
fault in Debug and ReleaseSafe
([#263](https://github.com/kmoneil/zigvet/issues/263)).

A std container's `deinit` sets it `undefined`, so a call on it after is
the same bug, though nothing was destroyed by name:

```zig
var list: std.ArrayList(u8) = .empty;
try list.append(gpa, first);
list.deinit(gpa);
try list.append(gpa, first); // list is undefined
```

Read what is needed first, or release it after the last read; a `defer`
right after the value is made keeps the release there. To empty a list and
keep using it, `clearRetainingCapacity`, or give it `.empty` after the
`deinit`.

## What gone reports

A release that is a statement of the block, alone, under `try` or as
`_ = ...`, of a place that is a name or a field of one (`s`, `self.list`):

- a call to one of the file's own functions that destroys a parameter
  itself, whenever it returns with no error: it frees it
  (`s.gpa.destroy(s)`, maybe under `defer`), or sets it `undefined` as its
  last statement (`self.* = undefined;`);
- `a.free(x)`, `a.destroy(x)` or `a.rawFree(x, ...)`, where `a` names an
  allocator (`gpa`, `arena`, `a`, a name with `alloc` or `factory` in it,
  `fba.allocator()`) and `x` does not;
- `x.deinit(...)`, where the file writes `x`'s type as one of std's
  containers whose `deinit` sets it `undefined` (`std.ArrayList(T)`, the
  hash maps and array hash maps, `MultiArrayList`, `BufSet`), by the names
  they had before Zig 0.17 and the ones it gives them in their namespace
  (`std.array_hash_map.Auto(K, V)`, `std.array_list.Aligned(T, null)`,
  [#300](https://github.com/kmoneil/zigvet/issues/300)), or as one of its
  own whose `deinit` destroys it. Not `std.array_list.Managed`, whose
  `deinit` takes it by value and leaves it as it was.

It is reported at the first read through the place in a later statement
of the block, a field of it (`s.id`, `list.items`, a method called on it),
`s.*` or an element of it, before anything gives the place something new.
What a store gives it is read first, so `gpa.destroy(p); p = p.next;` is
reported. The report names the release and its line.

Not reported:

- `x.len` or `x.ptr`, which a slice keeps in the local; a slice of it,
  which makes a pointer and reads nothing; and `x` itself passed on or
  compared, which reads only the address (`_ = set.remove(node)`);
- a read after the place is given something new (`list = .empty`,
  `l.* = .empty`, `s = try Stream.create(...)`) or its address is taken
  (`init(&list)`);
- a read in a `defer`, a nested function or a type;
- a second release, the double free other rules report;
- a function an earlier `return` can leave with nothing destroyed, as one
  that gives up a reference does (`if (s.refs != 0) return;`,
  [#487](https://github.com/kmoneil/zigvet/issues/487));
- a release on a branch of its own (`if (bad) { s.destroy(); return; }`),
  which the read after it is not on;
- a `deinit` of a type the file does not show, or of its own that frees
  only what the value holds, which leaves the value itself to read: the
  usual `event.deinit(); const alloc = event.alloc; alloc.destroy(event);`;
- a `free` or `destroy` on what names no allocator, which may free what it
  holds in what it is handed (`link.free(page)`), or take a handle by value
  (`pool.destroy(handle)`, then `handle.index`).

## Found in real code

Over Zig 0.17.1's standard library and compiler and the eleven application
repos it reports nothing. Over the fourteen well-known public Zig projects
it reports four, all real:

- a terminal UI library clears a `std.ArrayList` with `deinit` and appends
  to it on the next line, in two widgets: the `deinit` sets the list
  `undefined`, so the append runs on undefined fields;
- a web browser's storage code hands an object back to its factory, whose
  `destroy` frees it, and the next lines read the object's `request`: it
  works while the factory's recycling allocator has not reused the slot.

A first draft that took any `deinit`, any `free` or `destroy`, and a slice
as a read, reported twenty-six more over the whole corpus, every one
false: values whose `deinit` frees only what they hold, then read for a
field (`event.alloc`, `frame.id`), a window destroyed with an allocator
then used (`window.destroy(gpa)`), a handle pool whose `destroy` takes a
handle by value, an `initHeader` that starts by setting
`self.* = undefined`, and std's `old_memory[0..0]` after a free.

The names Zig 0.17 gives the array containers
([#300](https://github.com/kmoneil/zigvet/issues/300)) add nothing over
the same code, though the application repos write them more than a
hundred times.

[All rules](index.md)
