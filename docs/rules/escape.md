---
title: escape
parent: Rules
---

# escape

A pointer or slice into stack memory that leaves the function that made it.

```zig
fn scopesFor(scope: Scope, asked: []const []const u8) []const []const u8 {
    return if (scope == .monitoring) &.{Scope.monitoring.url()} else asked;
}
```

`Scope.monitoring.url()` is a call, so the anonymous array is built at run
time, in this function's own frame. `&` takes its address, the slice is
returned, and once the function returns that memory belongs to whatever is
called next. Zig 0.17.0 compiles this without a diagnostic in every mode: the
compiler's one error in this family ("returning address of expired local
variable") anchors on `var` locals and cannot see this shape. This exact code
shipped, passed its tests for two days, and failed only when an unrelated
`std.debug.print` happened to overwrite the stack slot.

The fix is one of:

```zig
return &.{comptime Scope.monitoring.url()};
```

or a container-level constant, which is evaluated at compile time and static:

```zig
const monitoring_read = [_][]const u8{Scope.monitoring.url()};
```

## What escape reports

Made on the stack, and not comptime-known:

- the address of an array or struct initializer, `&.{...}`, `&[_]T{...}`,
  `&T{...}`, or a slice of one;
- the address of a call's result, `&f()`;
- the address of a local, parameter or capture, a slice of a local array,
  the address of one field or element of a local held by value, or a slice
  of an array field of a local, parameter or capture held by value
  (`id.bytes[0..id.len]` with `id: Id`) when the file declares the struct,
  through as many fields held by value as its types show
  (`t.name.bytes[0..]` with `t: Topic` and `name: Name`). A `for` loop's
  capture held by value has the type of an element of its input when the
  function writes the input's type (`topics: []const Topic`), and an `if`
  or `while` capture held by value the payload of its condition's type:
  the optional or error union a binding or field is declared with
  (`said: ?Said`), or that a function of the file's own returns, called in
  the condition or in the initializer of a local written without a type
  (`const said = lastSaid(flag);`).

Leaving the function:

- returned, directly or through `if`, `switch`, `orelse`, `catch`, `try`, a
  labeled block, a cast, a struct returned by value, a local that holds it,
  a local returned whole with it stored into a field or element of the
  local after its declaration (`s.w = .fixed(&s.buf); return s;`), an
  element or field read out of a local made with an initializer that
  holds it (`whole[i]` of `const whole = [_][]const T{ &.{}, &.{f()} };`),
  a `std` call that returns part of its argument
  (`std.fmt.bufPrint(&buf, ...)`, `std.mem.trim(u8, &buf, " ")`), with that
  argument behind any of these too
  (`std.mem.trim(u8, std.fmt.bufPrint(&buf, ...) catch "", " ")`,
  [#553](https://github.com/kmoneil/zigvet/issues/553)), a `std`
  reader or writer made over it (`file.writer(io, &buf)`), or what its
  `buffered()` returns (`var w: std.Io.Writer = .fixed(&buf); ...
  return w.buffered();`), memory from an
  allocator made over it (below), or one of the file's own that does, such as `return id.slice();` with `id` held by
  value and `fn slice(self: *const Id) []const u8 { return self.bytes[0..self.len]; }`,
  or `return part(&buf);` with `fn part(bytes: []const u8) []const u8 {
  return bytes[1..]; }`,
  or one of the file's own whose result holds a copy of the argument, such
  as `return ctx.render(.{ .errors = &errs });` with a `render` that copies
  its `params` into memory its result points at, or `return buffer.reader();`
  with a `reader` that returns `.{ .buffer = self }`;
- stored through a parameter (`self.items = ...`, `out.* = ...`), through a
  pointer capture of what one points at (`for (into) |*out| out.* = ...`),
  or to a container-level variable. Stores report temporaries and the
  captures of loops and `if`s only (below): a named local stored outward is usually
  deliberate (a context pointer for the length of a call, a thread's
  `current`), and a store a `defer` undoes is not reported at all;
- kept by a list or a map of std's reached through a parameter, given to
  its `append`, `put` and the like (`try out.append(gpa, &.{ y, y + 1 })`),
  for the same temporaries and captures as a store through a parameter
  ([#411](https://github.com/kmoneil/zigvet/issues/411)). A named local
  kept so is usually pushed for the length of a call and popped by a
  `defer` (`try stack.append(gpa, &frame); defer _ = stack.pop();`). The
  list or the map is std's by its written type, as below.

A `std.heap.FixedBufferAllocator` or `BufferFirstAllocator` keeps the
buffer it is given, so what it hands out over the function's own memory is
a slice of that memory:

```zig
fn greeting(name: []const u8) ![]u8 {
    var buf: [64]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&buf);
    return std.fmt.allocPrint(fba.allocator(), "hello {s}", .{name});
}
```

Reported at `&buf`, returned or stored through a parameter
(`h.items = try fba.allocator().alloc(u32, 8);`), as a temporary is, since
memory allocated is meant to outlive the call: what one of
`std.mem.Allocator`'s methods hands out (`alloc`, `create`, `dupe`,
`print`, `realloc` and their variants) called on the local's
`allocator()`, on a local holding it (`const a = fba.allocator();`), or on
an `ArenaAllocator` made over it, whose first nodes come from the buffer;
and what `std.fmt.allocPrint`, `std.mem.join`, `concat` and
`replaceOwned`, `std.fs.path.join` and a list's `toOwnedSlice(a)` allocate
with one. The allocator is known by its type's name: in the local's
annotation (`var fba: std.heap.FixedBufferAllocator = .init(&buf);`) or
the `init` called through it (`FixedBufferAllocator.init(&buf)`). Not
reported: memory from it used and dropped inside the function, the point of
the pattern, and an allocator over a buffer the caller passed in
([#196](https://github.com/kmoneil/zigvet/issues/196)).

A capture held by value in a loop, `for (topics) |topic|`, is a copy made
for one turn, which the next turn writes over. What points into it is
reported stored anywhere that outlives the turn: through a parameter or to
a container-level variable, as a temporary is, and also to a local declared
outside the loop, or through a pointer capture of one:

```zig
var last: []const u8 = "";
for (topics) |topic| last = topic.name.slice();
```

Capturing by pointer, `|*topic|`, points into what the loop walks instead.
A `while` on an optional makes the same copy for each turn.

A capture held by value in an `if` on an optional or error union is the
if's own copy of the payload, gone with the `if`
([#270](https://github.com/kmoneil/zigvet/issues/270)). What points into
it is reported where a loop's capture is, and also kept in a local that
outlives the `if`: one declared before it, or one the `if` initializes:

```zig
const said = lastSaid(flag);
const text = if (said) |g| g.buf[0..g.len] else "";
```

`text` points into `g`, not into `said`: the two have different addresses,
in Debug and in ReleaseFast, and the code reads a dead copy that works
only while nothing reuses its stack slot. Capturing by pointer,
`if (said) |*g|`, points into `said` instead, when `said` outlives the use;
an `if` on a call's result has nothing that outlives it, so copy what it
points at.

A local declared in a block is gone at the block's `}` the same way
([#278](https://github.com/kmoneil/zigvet/issues/278)). What points into
its own memory is reported kept in a local of a block around it, through
a labeled block's `break` or a store, when that local is named after the
statement that holds the block:

```zig
const s = blk: {
    var buf: [16]u8 = undefined;
    break :blk std.fmt.bufPrint(&buf, "{d}", .{n}) catch "";
};
```

`s` points into `buf`, whose scope ended with the block. It works today
because Zig gives every local its own stack slot, and the standard
library writes it too (`Thread.setName`), but the language promises
nothing past the `}`. Declare the buffer in the block of what points into
it, or copy what it points at. Not reported: the outer local named only
inside the block, or only in another branch of the `if` or `switch` the
block is one of; and the next turn of a loop around the block that reads
it, which is not followed.

A temporary, an initializer of runtime values or a call's result taken by
address (`&.{ y, y + 1 }`, `&f()`), is gone with the block it is made in
the same way, and in a loop with the turn, its body written in braces or
not ([#410](https://github.com/kmoneil/zigvet/issues/410)). One kept in a
local of a block around it is reported as a block's own local is, when
that local is named after the statement that holds the block or the loop:

```zig
var kept: [2][]const f32 = undefined;
for (ys, 0..) |y, i| {
    kept[i] = &.{ y, y + 1 };
}
```

Every turn's temporary has the same stack slot, so `kept[0]` and
`kept[1]` both read the last turn's values, in Debug and in ReleaseFast.
Outside a loop it works while the temporary has a slot of its own, as a
block's local does. Declare the array in the block of what points into it
(`var rows: [2][2]f32`, one for each turn), or copy what it points at. Not
reported: an array whose elements are all comptime-known, which is static;
one kept in a local of its own block, where the branch of an `if` or the
prong of a `switch` written without braces is not a block; one used only
inside its block or turn; and the value a labeled block breaks with
(`const s = blk: { ...; break :blk &.{ a, b }; };`), which is what the
block gives, not a temporary of it or of a loop's turn the break leaves.
Over fourteen public projects that form was fourteen of fifteen reports,
in code that works, and the language reference says nothing of how long a
temporary lives; one made in a loop's turn and given by a block in that
turn is still the turn's.

An entry a directory walker or iterator hands out is lent for one turn of
its loop ([#386](https://github.com/kmoneil/zigvet/issues/386)), though
its memory is not on the stack: `std.Io.Dir.Walker`'s `next()` gives each
entry's `path` and `basename` in the walker's own buffer, which its next
call writes over and its `deinit()` frees, and `Dir.Iterator`'s gives its
`name` the same way. One kept by a list or a map declared outside the
loop is reported:

```zig
var walker = try dir.walk(gpa);
defer walker.deinit();
while (try walker.next(io)) |entry| try list.append(gpa, entry.path);
```

Every item of `list` reads freed memory once the function returns: in a
test, each is all `0x55` bytes, and the test passes. Keep a copy,
`const copy = try gpa.dupe(u8, entry.path);`, freed with what holds it.
What keeps it is `append`, `appendAssumeCapacity`, `appendBounded`,
`insert`, `insertAssumeCapacity`, `insertBounded`, `put`,
`putAssumeCapacity`, `putNoClobber`, `putAssumeCapacityNoClobber`,
`fetchPut` or `fetchPutAssumeCapacity` given the name, a field holding it
(`.{ .path = entry.path }`), a local holding it, or a view of it
(`std.mem.trimEnd(u8, entry.path, "/")`). The walker is the `while`'s
condition's receiver of `next()`: a local made by `walk(gpa)` or
`walkSelectively(gpa)`, called on a directory or through `Dir`
(`std.Io.Dir.walk(dir, gpa)`), or a binding declared a `Walker` or
`SelectiveWalker`; an iterator, a local made by `iterate()` or
`iterateAssumeFirstIteration()`, or a binding declared a `Dir.Iterator`.
Not reported: a type or a function of the file's own by those names; a
list or a map declared in the loop's body, gone with the turn; a
`std.BufMap`, a `std.BufSet` or a `std.process.Environ.Map`, which keeps a
copy, by its written type or its initializer; a method of the file's own;
and the name passed to any
other call, such as a function of the file's own that stores it, which is
wrong or right by what the callee keeps.

Stack memory made in a turn of a loop is kept past it the same way by a
list or a map that outlives the turn
([#410](https://github.com/kmoneil/zigvet/issues/410)): a temporary made in
the turn, a local declared in it, or what points into a capture held by
value of the loop or of an `if` in it, given to the same calls:

```zig
for (ys) |y| try lines.append(gpa, .{ .points = &.{ .{ 0, y }, .{ 8, y } } });
```

Every line points at the last turn's points. Copy what it points at into
memory that outlives the loop, freed with what keeps it. The list or the
map is std's by the type the file writes for it, an `ArrayList`, a
`MultiArrayList`, a `HashMap` or an `ArrayHashMap` of any kind, or one
named through its namespace (`std.array_hash_map.Auto`): the type of the
binding it is called through, the initializer of that local
(`std.StringHashMap(u32).init(gpa)`), or, for a capture, its input's
(`lists: []std.ArrayList(T)`). Another type's
`insert` or `put` may keep nothing, as a database's writes a row. A local
list or map is reported when it is declared outside the loop and named
after the statement that holds it, as for a block's local, so one emptied
each turn and read only within it is not; one reached through a
parameter, a capture or a container-level variable outlives the function.
Not reported: stack memory kept past a block that is not a loop's body,
which is not followed. Outside any loop, a list or a map reached through a
parameter reports a temporary it keeps as leaving the function (above).

Not reported: what points into a capture passed to any other call than
those of a std list or map (above), such as a function of the file's own,
which is wrong or right by what the callee keeps, or to a `std.BufMap`'s
`put`, which copies it; what points into a capture used only inside its
branch or turn; and a capture whose type is declared in another file or
made by a type function (`name: Small(249)`), whose fields the file
cannot show.

What a local holds is what it was last given: a store to the whole local
that every way to its use passes, in the same block or one around it, takes
the place of what came before, and a store written after the use counts
only in a loop with it
([#477](https://github.com/kmoneil/zigvet/issues/477)). So
`s = try gpa.dupe(u8, s); return s;` is not reported for the buffer `s` was
first built in, and `if (n > 9) s = try gpa.dupe(u8, s); return s;` is.

Comptime-known memory is static and never reported: literals, `comptime`
expressions, container-level constants, the address of a container-level
`var` (not its value, `&.{counter}`), `comptime` parameters, what an `if`
or a `switch` captures from something comptime-known (`@typeInfo(T)`),
calls to an `inline fn` with comptime-known arguments, and any call to a
function returning a type only comptime has (below), such as the function
that `fn arm(comptime k: u64) fn (u64) u64` makes for each `k`: `&arm(3)`
points into the program's code
([#561](https://github.com/kmoneil/zigvet/issues/561)). The check reads
the syntax alone, so
it knows a callee only by name: the file's own functions,
`std.fmt.comptimePrint`, `std.math.maxInt` and `minInt`, and as returning
part of an argument, `std.fmt`'s `bufPrint` and `bufPrintSentinel` and
`std.mem`'s `print`, `printSentinel`, `sliceTo`, `span`, `trim`,
`trimStart`, `trimEnd`, `cutPrefix`, `cutSuffix`, `asBytes`,
`sliceAsBytes`, `bytesAsSlice` and `bytesAsValue` (`print` and
`printSentinel` only through their namespace, `mem.print`), and as holding
the buffer they are given, their last argument, `std.Io`'s readers and
writers: `fixed`, `init` and `initStreaming` through a `Writer` or a
`Reader` (`std.Io.Writer.fixed(&buf)`, `File.Reader.init(file, io, &buf)`),
`.fixed(&buf)` in a file that declares no `fixed` of its own, and the
`writer`, `reader`, `writerStreaming` and `readerStreaming` methods of a
file or a stream (`file.writer(io, &buf)`), when the file declares no
method of that name for the receiver's type; and as returning part of that
buffer, `buffered()` called on a local made with one of these, on its
`interface` (`fw.interface.buffered()`), or on a local pointing at either
(`const w = &fw.interface;`). A store into a field of a
local counts only for a local held by value, through as many fields as
the file's types show held by value, and into an element only for a local
array: a store through a local pointer is a store outward, as one through
a parameter is. A local written without a type that copies a name or a
field of one has the type the file writes for that, so `var o = base;`
with `base: Option` is a struct of its own, held by value, and
`const p = base;` with `base: *Option` a pointer
([#337](https://github.com/kmoneil/zigvet/issues/337)). One made by a
call to a function of the file's own has the type that function is
declared to return, so `var c = try run.connect();` with `run: *Server`
and `fn connect(_: *Server) !Client` is a `Client` held by value, as
`var c: Client` is
([#430](https://github.com/kmoneil/zigvet/issues/430)): under a `try` or
a `catch` for a function that can fail, and plainly for one that cannot.
Not through a parameter that is `anytype`, whose methods no file shows.
A call to a method of the file's own that keeps an argument in its
receiver is a store into the local it is called on
([#431](https://github.com/kmoneil/zigvet/issues/431)):
`try res.headers.put("X-Count", s);`, with a `put` that appends its
`value` to `h.list`, puts `s` in `res` as `res.body = s;` does, and
`return res;` takes it out of the function. A method keeps a parameter
that it stores to a field or an element reached from its receiver, or
gives to an `append`, a `put` or the like of a std list or map reached
from it, by its name or as a slice of it. Not one it copies first
(`try h.arena.dupe(u8, value)`), nor what its own calls keep.
One of the file's own functions returns part of an argument when it
returns, directly, a slice of an array that a pointer parameter points at
or the address of one of its fields, or a slice or a many-item pointer
parameter, sliced or whole (`return bytes[1..];`)
([#257](https://github.com/kmoneil/zigvet/issues/257)). Its result holds a
copy of an argument when it holds the parameter, or a slice of one that
points where the argument does (`.{ .bytes = bytes[1..] }`), in a field or
element of what it returns (`return .{ .config = config };`), or in a
local it returns or holds so, at the local's declaration, in a field of
it, or through it (`p.* = params;`). A method's receiver is such an
argument too: taken by pointer, it stands for the address of a binding
held by value, or where a pointer binding points; taken by value, for what
the receiver holds. When one field of the result holds the argument
(`head.headers = headers_buf[0..n]; return head;`), a local the caller
keeps the result in, and stores that field of after, no longer holds it:
`var out = h; out.headers = kept[0..n]; return out;` is not reported. Not
followed: a pointer to one value returned whole, maybe through a cast,
whose argument may be a function's address (so not a `self` returned for
chaining); and a function declared in another file. A type is known only when the file
declares it, by name or as `@This()`, and a method only through its
receiver's written type: `const p = &id; return p.slice();` is not
followed, `const p: *const Id = &id;` is. A function whose
return type only comptime has (`type`, `comptime_int`, `comptime_float`, a
function's own type, `fn (u64) u64`, or a pointer, slice, array, optional
or error union of one, such as `[]const type`) runs only at compile time,
and is not checked. A pointer to a function, `*const fn (u64) u64`, is an
address that run time has, and does not count. Nor is one
the file shows runs only then: one with a `var` only comptime allows
(`var count = 0;`), or one the file uses at least once and only ever calls
at compile time, under `comptime`, in container-level code
(`pub const entries = entriesArray();`) or from another such function.
Over fourteen public Zig projects these were 16 of escape's 20 reports.

The one accepted false positive is any other function only ever run at
compile time, such as a `pub` one called from another file, where the
address is comptime memory and legal. Say so with a
`comptime` block in the function, as upstream asks for its own check, or
with an allow comment. A function with a `comptime` parameter, which such a
function always has, gets that fix in its hint too.

## The report

```
path:line:col: escape: <what> made here leaves <function> through <return | field | global | out param>
    hint: <one line on how to fix it>
```

or, for a loop's capture, or a temporary made in a loop's body written
without braces, stored to a local declared outside the loop,
`<what> made here leaves its turn of the loop through local '<name>'`, and
for an `if`'s capture kept in a local that outlives the `if`,
`<what> made here leaves its branch of the if through local '<name>'`, and
for a block's own local or temporary kept in a local of a block around it,
`<what> made here leaves its block through local '<name>'`. Stack memory
of a loop's turn kept by a list or a map is reported as
``<what> made here is kept by `<call>` past its turn of the loop``, and a
temporary kept by a list or a map reached through a parameter as
`` <what> made here leaves <function> through `<call>` ``. An entry's name
kept by a list or a map is reported as:

```
path:line:col: escape: `entry.path` is kept by `list.append` past its turn of the loop, but `walker` writes over it on its next call to `next()` and frees it on `deinit()`: what is kept reads another path, or freed memory
    hint: keep a copy: `const copy = try gpa.dupe(u8, entry.path);`, freed with what holds it
```

For an iterator's, what follows `next()` is `: what is kept reads another
name`.

## Found in real code

Over Zig 0.17.0's standard library and compiler sources (650,000 lines)
and four application repos, escape found two real defects, and three of
the one false positive it accepts, which it now tells apart from the rest
(above).

Zig 0.17.1's standard library adds one false report it cannot tell apart:
`Ip6Address.Unresolved.parse` points `text` at a buffer on its own stack
only when the input has no `%`, and returns only the part of `text` after
a `%`, so nothing in the buffer leaves. Telling so takes the buffer's
bytes, which the syntax does not show
([#163](https://github.com/kmoneil/zigvet/issues/163)).

[All rules](index.md)
