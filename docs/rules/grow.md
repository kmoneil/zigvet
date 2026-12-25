---
title: grow
parent: Rules
---

# grow

A pointer into a list's items, kept across a call that can move them.

```zig
const first = &list.items[0];
try list.append(gpa, x);
first.* = 7; // append moved the items when the list was full
```

`append` reallocates when the list has no room, and `first` is left
pointing at freed memory. The same holds for `getPtr`, or `getOrPut`'s
`value_ptr`, kept across a `put` on the same map, and for a `for` over
`list.items` whose body appends to `list`: the loop took the slice once
and walks on through the old memory. It compiles clean in every build
mode, and it works whenever the list happened to have room, which is most
test runs: 100 appends leave the pointer valid, 10,000 do not.

The fix is to keep the index and take the pointer again after the growth,
or to reserve with `ensureUnusedCapacity` first and grow with
`appendAssumeCapacity`, which cannot move anything.

## In one statement

The same bug fits in one statement, with no variable to see
([#540](https://github.com/kmoneil/zigvet/issues/540)):

```zig
put(out.items, 1, try append(gpa, &out, blob)); // put gets the old slice
out.items[1] = try append(gpa, &out, blob); // stored in the old memory
```

Zig works out the parts of a statement in the order they are written: what
a call is called on and then its arguments, the values of an initializer,
and the place an assignment stores to before the value. `out.items` is
taken before `append` grows the list, and by the time it is written
through, the list may be somewhere else. It is a natural way to write
"append this and note where it went", and right as long as the list has
room. With an arena nothing fails at run time either: what was stored is
just not there.

The fix is to make the call first, in a statement of its own:

```zig
const at = try append(gpa, &out, blob);
out.items[1] = at;
```

## A reader's buffer

A `std.Io.Reader`'s buffer moves the same way
([#188](https://github.com/kmoneil/zigvet/issues/188)):

```zig
const head = in.buffered();
try in.fill(4); // may move the bytes head points at
use(head[0]);
```

When what the reader has not handed out yet does not fit after it, `fill`
moves it to the start of the buffer and reads new bytes in after, so
`head` shows other bytes. std says so for `peek` and `take`: what they
return is invalidated by the next call that reads. It works whenever the
reader is at the start of its buffer or the fill needs no room. The fix is
to take the slice again after the call, or to copy the bytes out before it
when they must outlive it.

## A slice a doc says stays valid

The same bug spread over the methods of one type
([#189](https://github.com/kmoneil/zigvet/issues/189)):

```zig
/// The string `id` names. Valid until `deinit`.
pub fn get(t: *const Table, id: usize) []const u8 {
    return t.spanOf(t.spans.items[id]); // a slice of t.bytes.items
}
pub fn intern(t: *Table, s: []const u8) !usize {
    try t.bytes.appendSlice(t.gpa, s); // moves every slice get() returned
```

The doc's promise and the storage disagree: the first append that
reallocates `bytes` frees what every earlier `get` returned. Each method is
right alone, and tests pass until enough strings are interned to grow the
list. The fix is to keep what is handed out where growing cannot move it
(an arena, or each string allocated on its own), or to say in the doc that
it is valid until the next `intern`.

## What grow reports

A pointer local made with `&x.items[...]` or `&x.items[...].field`
(where the file shows the element, or a field on the way, is no pointer),
`x.items` or a slice of it,
`x.addOne(...)` and its kind when the file shows `x` is an `ArrayList`, or
`x.getPtr(...)`, `x.getOrPut(...)`, `x.getEntry(...)` and their kind when
it shows `x` is a hash map (`std.array_hash_map.Auto(K, V)` and its kind
too, as Zig 0.17 names them); a method of the file's own called on `s`
whose every return points into one list field of its receiver, as
`fn itemAt(s: *Store, at: usize) *Item { return &s.items.items[at]; }`
makes `s.itemAt(at)` point into `s.items`; what an `if` captures from such
a `getPtr`; a
`for` over `x.items` or a slice of it; or a local made with
`x.buffered()`, `x.peek(...)`, `x.take(...)` and their kind
(`peekGreedy`, `takeArray`, `takeDelimiterExclusive`, ...), or a slice of
one, when the file shows `x` is a reader: a type named `Reader` the file
does not declare itself, or the `interface` of one
(`&file_reader.interface`). Then a call on the same `x` that can
reallocate (`append`, `appendSlice`, `insert`, `addOne`, `resize`,
`ensureTotalCapacity` and the rest for a list; `put`, `getOrPut`,
`fetchPut`, `ensureTotalCapacity` and the rest for a map; for a reader,
any call that can read more: `fill`, `fillMore`, `rebase`, and those
named `peek`, `take`, `discard`, `read`, `stream`, `append` or `alloc`
and more), or, for a list, a function of the file's own that is handed the
list or what holds it, as an argument or as what it is called on
(`append(gpa, &out)`, `s.add(...)` for `s.items`), and calls one of those on
it, or hands it on to one that does
([#273](https://github.com/kmoneil/zigvet/issues/273),
[#540](https://github.com/kmoneil/zigvet/issues/540)); and on a path
after it a use of the pointer, or the `for`'s next turn: later in the same
statement or block, after the loop or block a `break` leaves, or on the
next turn of a loop around the call that the pointer was declared outside
of.

In one statement, any of these pointers, or a place in what they point at,
before a call that moves it: an argument, a value of a struct, tuple or
array written out, the target of an assignment (`x.items[i].field`,
`s.itemAt(i).field`), or the place a method is called on, when that takes a
pointer to it (`x.items[i].list.append(gpa, try s.add())`). Here a list
handed to a function the file does not declare counts too, as `&out` of a
`var` or as a pointer that is not to `const`, when the file shows it is an
`ArrayList`: the fix costs nothing if that one never grows it.

Not reported: the `AssumeCapacity` calls; a pointer into what an element
points at, which stays where it is when the list moves
(`&workers.items[0].state` of an `ArrayList(*Worker)`,
[#488](https://github.com/kmoneil/zigvet/issues/488)); a use in another
branch of the `if` or another prong of the `switch` the call is in, or after a
`continue` to a loop the pointer is declared in, which takes it again; a
call a `return` holds (`return try list.append(gpa, x);`), after which
nothing runs; a use in the condition of a loop a `break` after the call
leaves, which does not run again
([#279](https://github.com/kmoneil/zigvet/issues/279)); a
call that comes, on every path from the pointer, after the list or map, or
what holds it, is stored again (`s.list = saved;`, `list.* = .empty;`),
which grows what was stored; a pointer taken again before the use; a
length, `found_existing` or `index` read out of it, which are copies; a
`getOrPut` that makes a new entry only on a path that leaves at once, when
a `getOrPut` made the pointer and so left a free slot; a reader made with
`fixed`, which reads the bytes it was given in place; `toss`, which reads
nothing; a list handed to a function with room made in it before the
pointer is taken (`try list.ensureUnusedCapacity(gpa, 1);` in a block
around it), as whoever wrote that knows what the function adds, though not
a `try list.append(...)` beside it, for which the room is a first guess at
the size; a `for` that captures no item (`|_|`),
which reads how many there are once; a type's own `append` or `insert` that
moves nothing, such as a menu's that fills a buffer it was given; a map or
reader handed to a call, which only the callee can judge; a function that
grows another list of what it is handed; but in one statement, a list
handed to a function the file does not declare; a method of another file
called on what holds the list (`eb.extra.items[at] = try eb.addMessage(m);`),
which may add to another of its lists, or have made room in this one
before; for the next turn of a `for`, a list handed on more than once
before it grows, as what runs on each item may grow the list only for
those of another kind; a method that returns other memory on some
path, which may be what the caller gets; and a type the file does not
show, such as
`std.SegmentedList`, whose elements never move.

Across methods, a method of a struct whose doc comment says what it
returns stays valid (until `deinit`, or the value is freed; for the life
of the value; as long as it; or that it never moves), whose return value
is a slice of `self.F.items` or a pointer into them, directly, through the
branches of an `if` or `switch`, or through one helper of the same type
that returns one (`self.spanOf(span)`), where `F` is an `ArrayList` field
and another method calls a growing method on `self.F`. Not reported: a doc
that also says what ends it (the next call, a change, growing, or the
growing method by name); and a growing method that is not `pub`, unless a
function outside the type calls both it and the method that hands out the
slice. A method only the type itself calls grows the list when the type
decides, in a phase it runs once (a checker recording what it found, a
table filled before it is handed on), and the doc's promise may rest on
that phase being over, which the syntax does not show.

## Found in real code

A pointer kept in a local, by calls on the list itself: over Zig 0.17.0's
standard library and compiler sources, the application
repos and fourteen well-known public Zig projects, grow reports nothing.
The shape is common in correct code (a depth-first walk that appends and
then `continue`s), and the one place in Zig's own LLVM IR builder that
keeps a `getOrPut` pointer across another `getOrPut` is correct because
the second only inserts on a path that returns.

Through the file's own functions, over Zig 0.17.1's lib directory, the
application repos and the fourteen public projects, grow reports six more.
The C parser that Zig carries keeps the slots of an old-style function's
parameters while it parses their declarations, which add to the same list
where one takes a function. A shader parser keeps the values of a `switch`
case while it parses the case's body, which goes through the same scratch
list. Three are in a compiler's planner, which walks a slice of a list that
planning an item can add to, and one is an application's `for` over the
profiles that a method called in it may add to.

In one statement: this was written for a builder of binary test data, where
the first form stood 20 times in one file, and some of the offsets it noted
were 0. Over the same code grow reports three. One is in Zig's standard
library: `std.zig.ErrorBundle` copies the notes of an error from one bundle
to another with
`wip.extra.items[note] = @backingInt(try wip.addOtherMessage(other, other_note));`,
and the call adds to `extra`. The note copied when the list moves is lost,
and its place in the new bundle is never set, as an error with 64 notes on
one source location shows. The other two are in the same planner, whose
call can add to the list five functions further on.

Readers: over Zig 0.17.1's standard library and compiler sources, which
make about 130 locals from a reader's `take`, `peek` or `buffered`, grow
reports one, and it is a bug. The resource compiler's `.ani` reader keeps
a chunk id from `takeArray(4)` across the `takeInt` after it, through a
file reader with a 2048-byte buffer: an animated icon whose `anih` id is
the last 4 bytes buffered has it read over by the refill, and is not
seen as animated.

Docs: the same code bases have about 300 doc comment lines that promise a
lifetime this way, and grow reports none of them. It was written for an
XML reader whose namespace table did this: `namespaceUri` ("Valid until
`deinit`") returned a slice of the table's bytes and a `pub` method
appended to them whenever a document declared a new URI, so a binding
that held the root's URI across its children read freed memory after 64
declarations. Before the growing method had to be `pub` or called beside
the getter, a compiler's checker reported once, falsely: its private
method fills the list during the check, and the getter is read after.

[All rules](index.md)
