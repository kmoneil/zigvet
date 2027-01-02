---
name: zigvet
description: Finds Zig code that compiles clean in every build mode and is still wrong (stack memory handed back to the caller, double frees, leaks and held locks on error paths, writers never flushed, tests that never run) and says how to fix each. Use after writing or changing Zig code and before calling it done, when a zigvet finding needs reading, fixing, allowing or reporting, and when adding a lint step to a build.zig.
---

# zigvet: Zig that compiles and is wrong

zigvet reads Zig source with the compiler's own parser, with no build or
configuration, and reports code the compiler accepts in every build
mode that is almost certainly a bug. It takes a second or less, so run it
after every change.

Nearly every rule is a bug that passes tests: it goes wrong on an error path
tests seldom take, in memory nothing has written over yet, or in a
release build only. A passing test is no sign a finding is wrong.

## The loop

Run it from the project's root, over everything that holds Zig:
`zigvet .`, or `zigvet build.zig src`. Silence and exit 0 mean it found
nothing. Each finding says where, which rule, and what is wrong, and on the next
line how to fix it:

```console
$ zigvet src
src/auth.zig:2:28: escape: anonymous array made here leaves scopes through return
    hint: make it comptime-known (`comptime` on the runtime elements) or a container-level const
```

Read the rule's part (`zigvet skill escape` prints this one's, with an
example and the fix), change the code, and run zigvet again
until it is silent. Fix the bug it names, not the shape the rule
saw: code moved about until the report goes away still has the bug.

`--summary` ends the run with a line on stderr: how many files it
checked, and each rule's count.

## The rules

Each rule is one lowercase word, the name a report and an allow comment
use. `zigvet skill escape kept` prints two rules' parts. Every example is
tested: the first trips its rule, and the fix reports nothing.

- escape: a pointer or slice into stack memory leaves its function.
- freed: a function returns what its own `defer` frees, or resets an
  arena in a loop over its memory.
- grow: a pointer into a list's items or a map's values, taken before a
  call that can move them and used after it.
- copy: a `std.Io.Writer` or `Reader` interface copied out of its
  struct.
- gone: a value read through after a statement before it in its block
  released it (`s.destroy();`, then `s.id`).
- refill: a place freed, then given new memory by something that can
  fail first.
- owner: one allocation freed by two errdefers, the caller's and the
  callee's.
- kept: an `errdefer` frees what the function has already stored where
  its caller keeps it.
- handed: an `errdefer` frees a local that a call has since handed to a
  value whose own errdefer frees it.
- torn: an optional or union field built in place by an initializer
  that can fail.
- twice: a deferred release also written out by hand, on a path that
  runs both.
- sweep: a loop frees what a list holds, can fail part way, and empties
  the list only after it.
- unlock: a lock taken, then something that can fail before the unlock,
  with no `defer`.
- leak: a local released by hand, after something that can fail.
- shallow: an errdefer that frees a box, not what a fill put in it.
- unclosed: a file or directory opened, never closed.
- stale: an `ArenaAllocator` or `FixedBufferAllocator` copied by value,
  then allocated from through the original.
- orphan: an allocation in the arguments of a call that can fail, or in
  an initializer before another, with no name to free it by.
- cancel: an `Io` call's `error.Canceled` dropped in a task's loop, which
  then never ends, returned as another error, left out of an error set, or
  answered with a value.
- lost: an item not added to a list its caller keeps, `append`'s error
  dropped (`catch {}`) where a caller could have it.
- fit: a number printed into a buffer too small for it, under
  `catch unreachable`.
- alias: an anonymous initializer assigned to a place its own later
  elements read.
- flush: a buffered file or stream writer, written to and never flushed.
- positional: a stdout or stderr writer or stdin reader made positional.
- wipe: a local's last use is a `@memset` that wipes it, which release
  builds drop.
- buckets: a std `HashMap`'s `capacity()`, its buckets, tested as room
  for items before an insert that assumes capacity.
- hollow: an optional given `undefined`, bare or as a pointer, slice or
  error set (`@as(T, undefined)`), then unwrapped.
- unset: a struct from `create` filled field by field, a field with a
  default never set; an undefined array read after a failed fill.
- nameless: `@tagName`, or a `{t}`, of an enum left open with `_`, which
  panics for a value with no name.
- race: a container-level optional holding atomics or a lock, asked
  whether it is null by value.
- wrap: a test for wraparound after a plain `+`, which panics instead.
- narrow: a `u8` or `u16` plus a constant, computed narrow, then widened
  to an index, an argument or a wider place.
- counter: a `u8` or `u16` counter stepped while under a slice's `.len`.
- remainder: a remainder by hand, `x - @divFloor(x, d) * d`, whose
  product overflows near the type's minimum.
- parsed: an `i64` from `parseInt` in a plain `-` or `+`, not bounded
  first.
- digits: `n = n * 10 + (c - '0')` over text of any length.
- backward: `for (1..s.len)` where `s` may be empty: `1..0` panics.
- capped: `@min(x, 11) * 2` overflows the `u4` it gives, and
  `@max(signed, 0) - 1` an unsigned type.
- moot: `x -| 1` after `assert(x != 0)`, which wraps in ReleaseFast.
- mixed: `a | b & c` is `(a | b) & c`.
- shifted: `a - b >> n` is `(a - b) >> n`.
- lenient: a Content-Length read with `parseInt`, which takes `+5`.
- unseen: `@hasDecl`, or `std.json`, asks for what is not `pub`.
- opath: a directory opened without `.iterate = true`, then listed,
  synced or given new permissions, which Linux refuses.
- tail: `@call(.always_tail, ...)` with no test of the backend, which no
  Debug build on x86_64 Linux compiles.
- overrun: 8 bytes cast to a `*@Vector(8, u8)`, for which that build
  moves 16.
- seeded: data made from a seed by draws of a `usize`, which differ on a
  32-bit target.
- cached: a build script lists a directory, probes a path, runs a
  program or reads the environment, the configure cache not told; a
  cached run step given a path as a string.
- unrun: tests that never run, as nothing analysed names their
  file; a test step on a file with no test.
- hoard: a fuzz target keeps memory past one input, from an allocator
  the test runner does not check.
- skipped: an `errdefer` that prints, run by a test's skip; a
  skip said as `return;`.
- untested: in a test, an `expect` alone under `if (optional) |v|`.
- unequal: `expectEqual` of an error and an optional, which never
  passes.

### escape

A pointer or slice into stack memory leaves the function that made it:
returned, stored through a parameter or to a global, or kept by a std
list or map the caller passed in. The caller reads memory the next call
writes over.

```zig
fn scopes(monitoring: bool, asked: []const []const u8) []const []const u8 {
    return if (monitoring) &.{monitoringUrl()} else asked;
}
```

When every element can be known at compile time, `comptime` makes the
array static, as here, or make it a container-level const. Otherwise
return the value itself, have the caller pass in the memory, or allocate
it.

```zig
fn scopes(monitoring: bool, asked: []const []const u8) []const []const u8 {
    return if (monitoring) &.{comptime monitoringUrl()} else asked;
}
```

A directory walker's entry is lent for one turn the same way: the next
`next()` writes over `entry.path` and `entry.basename` and `deinit()`
frees them, as the next `next()` of `dir.iterate()` writes over
`entry.name`. One kept by a list or a map declared outside the loop
(`try list.append(gpa, entry.path)`) is reported; keep a copy,
`const copy = try gpa.dupe(u8, entry.path);`, freed with what holds it.

A block's own stack memory is gone at its `}`, and a loop's at the end of
each turn, temporaries included: `&.{ y, y + 1 }` made in a loop and kept
in a local declared before it reads the last turn's values. So is stack
memory of a turn kept by a std `ArrayList` or `HashMap` declared outside
the loop (`try lines.append(gpa, .{ .points = &.{ .{ 0, y }, .{ 8, y } } })`).
Copy what it points at, or use it only within the block or the turn.

### freed

A function returns what its own `defer` frees, so the caller gets freed
memory.

```zig
fn joined(gpa: Allocator, a: []const u8, b: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.appendSlice(gpa, a);
    try list.appendSlice(gpa, b);
    return list.items;
}
```

Hand the memory over with `toOwnedSlice`, which empties the list so the
`defer` frees nothing, or make the `defer` an `errdefer`. A value
`std.json.parseFromSlice` parsed out of what the `defer` frees is reported
too: its strings point into the input unless the options say
`.allocate = .alloc_always`.

```zig
fn joined(gpa: Allocator, a: []const u8, b: []const u8) ![]u8 {
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);
    try list.appendSlice(gpa, a);
    try list.appendSlice(gpa, b);
    return list.toOwnedSlice(gpa);
}
```

An arena reset inside a loop over memory allocated from it
(`for (try words(a)) |w| { ...; _ = arena.reset(.retain_capacity); }`) is
reported too: the reset frees what the loop walks, and its next turn
reads it. Give what the loop walks an arena that lives as long as the
loop, and reset another each turn.

### grow

A pointer into a list's items, or a map's value, kept across a call that
can move them (`append`, `put`). It works while the list has room, which
is most test runs, and reads freed memory once it grows. In one statement
too: the place a value is stored to, and each argument, is worked out
before the calls after it. A slice of a `std.Io.Reader`'s buffer (`take`,
`peek`) kept across a call that reads more (`fill`, `takeInt`) is the
same. So is a method whose doc says its slice lives until `deinit` while
another grows the list.

```zig
fn bump(gpa: Allocator, list: *std.ArrayList(u32), x: u32) !void {
    const first = &list.items[0];
    try list.append(gpa, x);
    first.* += 1;
}

fn note(gpa: Allocator, list: *std.ArrayList(u32), x: u32) !void {
    list.items[0] = try code.append(gpa, list, x);
}

fn isAnih(in: *std.Io.Reader) !bool {
    const id = try in.takeArray(4);
    _ = try in.takeInt(u32, .little);
    return std.mem.eql(u8, id, "anih");
}

const Names = struct {
    bytes: std.ArrayList(u8) = .empty,
    pub fn add(n: *Names, gpa: Allocator, s: []const u8) !void {
        try n.bytes.appendSlice(gpa, s);
    }
    /// All the names. Valid until `deinit`.
    pub fn all(n: *const Names) []const u8 {
        return n.bytes.items;
    }
};
```

Keep the index and take the pointer again after the growth, or reserve
first with `ensureUnusedCapacity` and grow with an `AssumeCapacity` call.
In one statement, make the call first. Copy a reader's bytes out before
reading on. Make a doc say what ends the slice.

```zig
fn bump(gpa: Allocator, list: *std.ArrayList(u32), x: u32) !void {
    try list.append(gpa, x);
    list.items[0] += 1;
}

fn note(gpa: Allocator, list: *std.ArrayList(u32), x: u32) !void {
    const at = try code.append(gpa, list, x);
    list.items[0] = at;
}

fn isAnih(in: *std.Io.Reader) !bool {
    const id = (try in.takeArray(4)).*;
    _ = try in.takeInt(u32, .little);
    return std.mem.eql(u8, &id, "anih");
}
```

### copy

A `std.Io.Writer` or `Reader` interface copied out of the struct it
belongs to. Its methods find their parent from the interface's address,
so the copy's first flush reads whatever sits next to it, and crashes.

```zig
fn greet(gpa: Allocator) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    var w = aw.writer;
    try w.writeAll("hello");
    return aw.toOwnedSlice();
}
```

Take a pointer: `&aw.writer`, `&file_writer.interface`.

```zig
fn greet(gpa: Allocator) ![]u8 {
    var aw: std.Io.Writer.Allocating = .init(gpa);
    defer aw.deinit();
    const w = &aw.writer;
    try w.writeAll("hello");
    return aw.toOwnedSlice();
}
```

### gone

A value read through after a statement earlier in its block released
it: `gpa.destroy(x)`, `gpa.free(x)`, `x.deinit(...)`, or a function of the
file's own that destroys what it is handed. The memory is freed, so Debug
reads what its allocator wrote over it, or faults, and a release build
reads whatever was put there since, often the right value by luck.

```zig
const Stream = struct {
    gpa: std.mem.Allocator,
    id: u32,

    fn destroy(s: *Stream) void {
        s.gpa.destroy(s);
    }
};

fn close(s: *Stream) u32 {
    s.destroy();
    return s.id;
}
```

Read what is needed first, or release it after the last read.

```zig
const Stream = struct {
    gpa: std.mem.Allocator,
    id: u32,

    fn destroy(s: *Stream) void {
        s.gpa.destroy(s);
    }
};

fn close(s: *Stream) u32 {
    const id = s.id;
    s.destroy();
    return id;
}
```

### refill

A place freed, then given new memory by something that can fail first.
When it fails, the place still holds the freed memory, and `deinit` frees
it again, or, for a local, the function's own `defer` does.

```zig
fn resize(self: *Rows, n: usize) !void {
    self.gpa.free(self.items);
    self.items = try self.gpa.alloc(u32, n);
}
```

Make the new value first, then free the old one and store the new, so a
failure leaves the old value in place.

```zig
fn resize(self: *Rows, n: usize) !void {
    const items = try self.gpa.alloc(u32, n);
    self.gpa.free(self.items);
    self.items = items;
}
```

### owner

One allocation freed by two errdefers: the caller's, and the one in the
function it hands the allocation to. When the callee fails, both run.

```zig
const Store = struct {
    gpa: Allocator,
    kept: std.ArrayList([]u8),

    /// Takes `bytes`, even when it fails.
    fn keep(self: *Store, bytes: []u8) !void {
        errdefer self.gpa.free(bytes);
        try self.kept.append(self.gpa, bytes);
    }

    fn save(self: *Store, text: []const u8) !void {
        const bytes = try self.gpa.dupe(u8, text);
        errdefer self.gpa.free(bytes);
        try self.keep(bytes);
    }
};
```

Free it in one place: drop the caller's errdefer, as here, or have the
callee leave the allocation to its caller when it fails.

```zig
const Store = struct {
    gpa: Allocator,
    kept: std.ArrayList([]u8),

    /// Takes `bytes`, even when it fails.
    fn keep(self: *Store, bytes: []u8) !void {
        errdefer self.gpa.free(bytes);
        try self.kept.append(self.gpa, bytes);
    }

    fn save(self: *Store, text: []const u8) !void {
        const bytes = try self.gpa.dupe(u8, text);
        try self.keep(bytes);
    }
};
```

### kept

An `errdefer` frees what the function has already stored where its
caller keeps it, and then something fails. The caller's `deinit` frees it
again.

```zig
fn put(self: *Store, name: []const u8) !void {
    const owned = try self.gpa.dupe(u8, name);
    errdefer self.gpa.free(owned);
    try self.names.append(self.gpa, owned);
    try self.sizes.append(self.gpa, name.len);
}
```

Undo the store in an `errdefer` after it, as here, or make the store the
last step that can fail: reserve with `ensureUnusedCapacity`, then
`appendAssumeCapacity`.

```zig
fn put(self: *Store, name: []const u8) !void {
    const owned = try self.gpa.dupe(u8, name);
    errdefer self.gpa.free(owned);
    try self.names.append(self.gpa, owned);
    errdefer _ = self.names.pop();
    try self.sizes.append(self.gpa, name.len);
}
```

### handed

An `errdefer` frees a local, and is still armed after a call has handed
the local to a value that a later `errdefer` releases, freeing it with
it. When anything after fails, both run, and the local is freed twice.

```zig
const Pending = struct {
    gpa: std.mem.Allocator,
    url: []u8,

    fn make(gpa: std.mem.Allocator, url: []u8) !*Pending {
        const p = try gpa.create(Pending);
        p.* = .{ .gpa = gpa, .url = url };
        return p;
    }

    fn destroy(p: *Pending) void {
        p.gpa.free(p.url);
        p.gpa.destroy(p);
    }
};

fn prepare(gpa: std.mem.Allocator, href: []const u8) !*Pending {
    const url = try gpa.dupe(u8, href);
    errdefer gpa.free(url);
    const p = try Pending.make(gpa, url);
    errdefer p.destroy();
    try check(p);
    return p;
}
```

Scope the first errdefer to the hand-over, so it covers only the call
failing.

```zig
const Pending = struct {
    gpa: std.mem.Allocator,
    url: []u8,

    fn make(gpa: std.mem.Allocator, url: []u8) !*Pending {
        const p = try gpa.create(Pending);
        p.* = .{ .gpa = gpa, .url = url };
        return p;
    }

    fn destroy(p: *Pending) void {
        p.gpa.free(p.url);
        p.gpa.destroy(p);
    }
};

fn prepare(gpa: std.mem.Allocator, href: []const u8) !*Pending {
    const url = try gpa.dupe(u8, href);
    const p = blk: {
        errdefer gpa.free(url);
        break :blk try Pending.make(gpa, url);
    };
    errdefer p.destroy();
    try check(p);
    return p;
}
```

### torn

An optional or union field built in place by an initializer that can
fail, which `deinit` frees. Zig writes an initializer into its place a
field at a time, and the optional reads as set before any field is made,
so a failure leaves it set over what was never made.

```zig
const Editor = struct {
    gpa: Allocator,
    text: []const u8,
    pending: ?struct { start: usize, saved: []u8 } = null,

    fn deinit(self: *Editor) void {
        if (self.pending) |p| self.gpa.free(p.saved);
    }

    fn begin(self: *Editor, start: usize) !void {
        self.pending = .{ .start = start, .saved = try self.gpa.dupe(u8, self.text) };
    }
};
```

Make what can fail first, then assign.

```zig
const Editor = struct {
    gpa: Allocator,
    text: []const u8,
    pending: ?struct { start: usize, saved: []u8 } = null,

    fn deinit(self: *Editor) void {
        if (self.pending) |p| self.gpa.free(p.saved);
    }

    fn begin(self: *Editor, start: usize) !void {
        const saved = try self.gpa.dupe(u8, self.text);
        self.pending = .{ .start = start, .saved = saved };
    }
};
```

### twice

A deferred release also written out by hand, where both run: an
errdefer's on a path that then returns an error, a defer's wherever its
block is then left. It is released twice. No allocation has to fail: any
input that takes the path does it, and under a defer every run.

```zig
fn open(gpa: Allocator, fd: i32) !*Conn {
    const conn = try gpa.create(Conn);
    errdefer gpa.destroy(conn);
    if (fd < 0) {
        gpa.destroy(conn);
        return error.BadConfig;
    }
    conn.* = .{ .fd = fd };
    return conn;
}

fn replace(io: Io, dir: Io.Dir, name: []const u8, data: []const u8) !void {
    const file = try dir.createFile(io, "new", .{});
    defer file.close(io);
    try file.writeStreamingAll(io, data);
    file.close(io);
    try dir.rename("new", dir, name, io);
}
```

Drop the hand-written one and let the errdefer or defer do it. Where the
release has to come early, as this close before the rename, make the
defer conditional and turn it off there.

```zig
fn open(gpa: Allocator, fd: i32) !*Conn {
    const conn = try gpa.create(Conn);
    errdefer gpa.destroy(conn);
    if (fd < 0) return error.BadConfig;
    conn.* = .{ .fd = fd };
    return conn;
}

fn replace(io: Io, dir: Io.Dir, name: []const u8, data: []const u8) !void {
    const file = try dir.createFile(io, "new", .{});
    var open_file = true;
    defer if (open_file) file.close(io);
    try file.writeStreamingAll(io, data);
    file.close(io);
    open_file = false;
    try dir.rename("new", dir, name, io);
}
```

### sweep

A loop frees what a list holds, can fail part way, and empties the list
only after the loop. When it fails, the list still holds what earlier
turns freed.

```zig
fn flush(self: *Outbox) !void {
    for (self.queue.items) |m| {
        try self.send(m);
        self.gpa.free(m);
    }
    self.queue.clearRetainingCapacity();
}
```

Take each out of the list as it is freed, or empty the list before the
loop and free what it held.

```zig
fn flush(self: *Outbox) !void {
    while (self.queue.pop()) |m| {
        defer self.gpa.free(m);
        try self.send(m);
    }
}
```

### unlock

A lock taken, then something that can fail before the unlock, with no
`defer`. The lock stays held, and the next `lock` waits for good.

```zig
fn take(self: *Pool, io: std.Io) !*Conn {
    try self.mutex.lock(io);
    const conn = try self.pool.create(self.gpa);
    self.mutex.unlock(io);
    return conn;
}
```

`defer` the unlock straight after the lock.

```zig
fn take(self: *Pool, io: std.Io) !*Conn {
    try self.mutex.lock(io);
    defer self.mutex.unlock(io);
    return self.pool.create(self.gpa);
}
```

### leak

A local released by hand later in its block, with something that can
fail in between and no `defer`. When it fails, the local is never
released.

```zig
fn insert(conn: *Conn, rows: []const Row) !void {
    var stmt = try conn.prepare("insert into t values (?)");
    for (rows) |row| try stmt.bind(row);
    stmt.finalize();
}
```

The same when it is released on one path and returned or stored on
another (`if (bad) { tree.deinit(gpa); return error.Bad; } return tree;`),
with something that can fail before both, or in the condition that picks
between them; and when the release is a `defer` or `errdefer` written
after the step that can fail (`p.* = try T.init(); defer gpa.destroy(p);`),
which has not run when that step returns the error.

`defer` the release straight after the local is made, in place of the one
by hand or the one written too late; an `errdefer` if the function returns
or stores the local.

```zig
fn insert(conn: *Conn, rows: []const Row) !void {
    var stmt = try conn.prepare("insert into t values (?)");
    defer stmt.finalize();
    for (rows) |row| try stmt.bind(row);
}
```

### shallow

`errdefer gpa.destroy(p)` (or `free`), then `p.* = try f(gpa, ...)` (or
`p.x = ...`), a fill given the same allocator, then a step that can fail. The errdefer
frees the box `create` made, not what the fill put in it, so on that
failure everything the value owns leaks.

```zig
fn make(gpa: Allocator, name: []const u8) !*Tree {
    const t = try gpa.create(Tree);
    errdefer gpa.destroy(t);
    t.* = try Tree.build(gpa);
    try t.rename(name);
    return t;
}
```

Release what it holds in an `errdefer` right after the fill. Errdefers
run in reverse, so it runs before the destroy. If one is written already
but after the step that can fail, move it up.

```zig
fn make(gpa: Allocator, name: []const u8) !*Tree {
    const t = try gpa.create(Tree);
    errdefer gpa.destroy(t);
    t.* = try Tree.build(gpa);
    errdefer t.deinit();
    try t.rename(name);
    return t;
}
```

### unclosed

A file or directory opened into a local (`openFile`, `createFile`,
`openDir`, `createDirPathOpen`, or an `...Absolute` one) and never
closed, returned, stored or handed to a call. Each call, or each turn of
a loop, leaks a descriptor; once enough are open, an open somewhere else
fails with `error.ProcessFdQuotaExceeded`. A reader, writer, iterator or
walker made from it is followed too: a walker's `deinit` leaves the
directory open. A file locked with `lock`, `tryLock` or a `.lock` option
is left out, as its lock lasts while it is open.

```zig
fn totalSize(io: std.Io, dir: std.Io.Dir, names: []const []const u8) !u64 {
    var total: u64 = 0;
    for (names) |name| {
        const file = try dir.openFile(io, name, .{});
        total += try file.length(io);
    }
    return total;
}
```

`defer` the close straight after the open.

```zig
fn totalSize(io: std.Io, dir: std.Io.Dir, names: []const []const u8) !u64 {
    var total: u64 = 0;
    for (names) |name| {
        const file = try dir.openFile(io, name, .{});
        defer file.close(io);
        total += try file.length(io);
    }
    return total;
}
```

### stale

An `ArenaAllocator` or `FixedBufferAllocator` local copied by value (a
field of a literal, an assignment, a local's initializer), then
allocated from through an allocator taken from the original
(`const a = arena.allocator();`) or `arena.allocator()`. The copy never
learns of it: an arena's new buffer is on the original's list alone, so
freeing the copy leaks it, and a fixed buffer allocator's copy hands out
the same bytes again. A literal's fields run in order, so
`.{ .arena = arena, .keys = try keysOf(a) }` copies first.

```zig
const Records = struct { arena: std.heap.ArenaAllocator, keys: []u64 };

fn build(gpa: std.mem.Allocator) !Records {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    return .{ .arena = arena, .keys = try a.alloc(u64, 64) };
}
```

Allocate first and copy last.

```zig
const Records = struct { arena: std.heap.ArenaAllocator, keys: []u64 };

fn build(gpa: std.mem.Allocator) !Records {
    var arena: std.heap.ArenaAllocator = .init(gpa);
    errdefer arena.deinit();
    const a = arena.allocator();
    const keys = try a.alloc(u64, 64);
    return .{ .arena = arena, .keys = keys };
}
```

### orphan

An allocation made in the arguments of a call that can fail. The argument
is made first; when the call then fails, nothing has a name for it, so no
errdefer can free it and it leaks. The same goes for a thread
(`try std.Thread.spawn(...)`) or an open file passed that way, and for an
initializer with a `try` after the allocation
(`.{ .a = try gpa.dupe(u8, x), .b = try gpa.dupe(u8, y) }`): an errdefer
after it does not run for a failure inside it. Memory is reported only
from an allocator named `gpa`: an arena frees it anyway. Not reported: a
call to a function that takes the argument whatever happens, freeing it
in an `errdefer` or a flag-guarded `defer`, or storing it before
anything in it can fail; an errdefer at the caller would free it twice.
A function of another file is read there when that file is checked in
the same run, and one in a file left out of the run is not reported.

```zig
fn keep(gpa: std.mem.Allocator, list: *std.ArrayList([]u8), s: []const u8) !void {
    try list.append(gpa, try gpa.dupe(u8, s));
}
```

Give it a name and arm its release before the call, as here; or make the
call unable to fail first (`ensureUnusedCapacity`, then
`appendAssumeCapacity`).

```zig
fn keep(gpa: std.mem.Allocator, list: *std.ArrayList([]u8), s: []const u8) !void {
    const copy = try gpa.dupe(u8, s);
    errdefer gpa.free(copy);
    try list.append(gpa, copy);
}
```

### cancel

In a task's loop, an `Io` call whose error is dropped with `catch {}` or
`catch continue`, or one under `catch {}` in a function the loop calls,
which returns to the loop. A task is a function handed to `async` or
`concurrent`, or one it calls. `error.Canceled` comes once, so the task runs on, and
whoever cancels it waits for good. And in any function, a wait (`sleep`,
`wait`, `waitTimeout`, `lock`) under `catch return error.X`, which hands
the cancel on under another name, and any `Io` call so handled in a
function whose error set is written out without `error.Canceled`. A
wait dropped with `catch {}` in a loop is reported in any function that
takes an `io` parameter, task or not. A
`std.http.Client` method that uses the client's own `io` (`fetch`,
`request`, `connect...`) counts as an `Io` call when the file writes the
receiver's type. And a
wait under `catch return false` (`null`, `0`, an enum tag), which answers
as though the wait had finished and spends the cancel: call
`io.recancel()` in the handler when the result has no room for an error.
A call whose declared set has no `Canceled` is fine. A `null` every caller ends its task on (`while (q.next()) |item|` as the
task's last statement, `q.next() orelse return`) is the cancel arriving,
and is not reported.

```zig
fn start(io: std.Io) !std.Io.Future(void) {
    return io.concurrent(worker, .{io});
}

fn worker(io: std.Io) void {
    while (true) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
}
```

Return `error.Canceled`: with `try`, as here, or with
`catch |err| switch (err) { error.Canceled => |e| return e, else => {} }`.
Or call `io.recancel()` after handling it, in the handler or in a helper
of the same file that the handler calls.

```zig
fn start(io: std.Io) !std.Io.Future(std.Io.Cancelable!void) {
    return io.concurrent(worker, .{io});
}

fn worker(io: std.Io) std.Io.Cancelable!void {
    while (true) {
        try io.sleep(.fromMilliseconds(1), .awake);
    }
}
```

### lost

`catch {}` or `catch return;` on a call that adds to a list or a map the
caller keeps. With no memory left the item is not added, nothing says so,
and what the caller goes on with looks complete. Reported where the error
had a way out: the function can return it, or is the file's own and
everything that calls it can. Not a cache, by its name.

```zig
const Renderer = struct {
    arena: std.mem.Allocator,
    used: std.ArrayList(u32) = .empty,

    pub fn link(r: *Renderer, id: u32) !void {
        r.note(id);
    }

    fn note(r: *Renderer, id: u32) void {
        r.used.append(r.arena, id) catch {};
    }
};
```

Let the error out, by an error set for the helper and a `try` at each call.

```zig
const Renderer = struct {
    arena: std.mem.Allocator,
    used: std.ArrayList(u32) = .empty,

    pub fn link(r: *Renderer, id: u32) !void {
        try r.note(id);
    }

    fn note(r: *Renderer, id: u32) std.mem.Allocator.Error!void {
        try r.used.append(r.arena, id);
    }
};
```

Where the loss is meant, say what comes of it in a comment at the call
(`// No room is a node freed later.`), which lost reads.

### fit

A number printed into a buffer too small for it, with `catch unreachable`
saying it cannot fail. `{d}` of an f64 can need 327 bytes, and a u128 39:
a panic in Debug and ReleaseSafe, undefined behavior in ReleaseFast.

```zig
fn show(w: *std.Io.Writer, v: f64) !void {
    var buf: [48]u8 = undefined;
    try w.writeAll(std.fmt.bufPrint(&buf, "{d}", .{v}) catch unreachable);
}
```

Print a float with `{e}`, which needs at most 24 bytes for an f64, as
here; size the buffer for the whole line's worst case, the format's own
text and every number in it (`"user-{d}"` of a u64 needs 25); or handle
`error.NoSpaceLeft`.

```zig
fn show(w: *std.Io.Writer, v: f64) !void {
    var buf: [48]u8 = undefined;
    try w.writeAll(std.fmt.bufPrint(&buf, "{e}", .{v}) catch unreachable);
}
```

### alias

An anonymous initializer assigned to a place one of its own later
elements reads. Zig writes it into the place an element at a time, so
`ext = .{ ext[1], ext[0] }` gives `{ ext[1], ext[1] }`.

```zig
fn sorted(a: u32, b: u32) [2]u32 {
    var ext: [2]u32 = .{ a, b };
    if (ext[1] < ext[0]) ext = .{ ext[1], ext[0] };
    return ext;
}
```

Copy the old value first and read the copy, swap with `std.mem.swap`, as
here, or assign the fields one at a time, each read before it is
overwritten. A typed initializer, `[2]u32{...}`, is built aside and safe.

A union is given its tag, an optional is marked not null, and an error
union not an error, before any element is evaluated, so even the only
element can read what was stored:
`left = .{ .pair = try alloc(arena, .{ .left = left, .right = right }) }`
copies `left` into the new node already tagged `.pair`, its payload not
yet written. So does a copy of what holds the place, handed to a call:
`v.size = .{ .px = height(v.*) }` gives `height` a `v` whose size is
`.px`, as `v.height()` does when it takes `v` by value. A test of
whether the place is null, made in its own initializer, always finds a
value: `label = .{ .text = t, .wrap = if (label) |l| l.wrap else null }`
takes the branch with `label` null, and reads a `wrap` nothing has
written, and a test of whether it holds an error (`if (r) |v| ... else
|e| ...`, `r catch ...`, `try r`) never finds one. Build the value in a
local first, then assign it.

```zig
fn sorted(a: u32, b: u32) [2]u32 {
    var ext: [2]u32 = .{ a, b };
    if (ext[1] < ext[0]) std.mem.swap(u32, &ext[0], &ext[1]);
    return ext;
}
```

### flush

A buffered file or stream writer, written to and never flushed. What is
left in its buffer never arrives.

```zig
fn greet(io: std.Io) !void {
    var buf: [256]u8 = undefined;
    var fw = std.Io.File.stdout().writerStreaming(io, &buf);
    try fw.interface.print("hello\n", .{});
}
```

Flush it after the last write, or `end()` it for a file.

```zig
fn greet(io: std.Io) !void {
    var buf: [256]u8 = undefined;
    var fw = std.Io.File.stdout().writerStreaming(io, &buf);
    try fw.interface.print("hello\n", .{});
    try fw.interface.flush();
}
```

### positional

A writer on stdout or stderr, or a reader on stdin, made positional.
Redirected to a file, a writer writes from byte 0 at a position of its
own, over what else is written there: under `prog > log 2>&1`, anything
printed to stderr and the output overwrite each other.

```zig
fn report(io: std.Io, rows: usize) !void {
    var buf: [256]u8 = undefined;
    var out = std.Io.File.stdout().writer(io, &buf);
    try out.interface.print("{d} rows\n", .{rows});
    try out.interface.flush();
}
```

Make it streaming, which writes at the file's offset: `writerStreaming`,
or `File.Writer.initStreaming` in place of `.init`.

```zig
fn report(io: std.Io, rows: usize) !void {
    var buf: [256]u8 = undefined;
    var out = std.Io.File.stdout().writerStreaming(io, &buf);
    try out.interface.print("{d} rows\n", .{rows});
    try out.interface.flush();
}
```

A reader on stdin made positional is the same bug from the reading side:
redirected from a file, it reads from byte 0, so under
`{ read -r header; prog; } < input` it reads the header again. Make it
`readerStreaming`, or `File.Reader.initStreaming` in place of `.init`.

### wipe

A local wiped with `@memset` as the last thing done with it. Release
builds drop the dead store, and the secret stays in memory; Debug keeps
it, so a test of the wipe passes.

```zig
fn login(io: std.Io) !void {
    var secret: [64]u8 = undefined;
    defer @memset(&secret, 0);
    try readSecret(io, &secret);
}
```

Wipe it with `std.crypto.secureZero`, which release builds keep.

```zig
fn login(io: std.Io) !void {
    var secret: [64]u8 = undefined;
    defer std.crypto.secureZero(u8, &secret);
    try readSecret(io, &secret);
}
```

### buckets

A std `HashMap`'s or `HashMapUnmanaged`'s `capacity()` tested as room for
items before an insert that assumes capacity. It counts buckets, and the
map fills only 80% of them before an insert must grow, so the test passes
with no room, and `putAssumeCapacity` panics in Debug.

```zig
fn add(map: *std.AutoHashMapUnmanaged(u32, void), gpa: std.mem.Allocator, key: u32) !void {
    if (map.capacity() <= map.count()) try map.ensureTotalCapacity(gpa, map.count() * 2 + 8);
    map.putAssumeCapacity(key, {});
}
```

Ask for room counted in items: `ensureUnusedCapacity` returns at once
when there is room.

```zig
fn add(map: *std.AutoHashMapUnmanaged(u32, void), gpa: std.mem.Allocator, key: u32) !void {
    try map.ensureUnusedCapacity(gpa, 1);
    map.putAssumeCapacity(key, {});
}
```

### hollow

An optional given a payload of `undefined`, then unwrapped in place. An
optional of a pointer, a slice or an error set keeps its null in the
payload's own bits, so `@as(T, undefined)` leaves it neither null nor set,
and the `.?` after it branches on undefined: Debug's 0xaa fill reads as
set, while ReleaseSafe can read it as null and lose what was written
through it. A bare `undefined` (`slot.* = undefined;`) does the same to
any optional, whatever its payload: Debug reads a `?u32` as null, and the
`.?` panics.

```zig
fn copyName(gpa: std.mem.Allocator, src: []const u8, dst: *?[]const u8) !void {
    dst.* = @as([]const u8, undefined);
    try dupeInto(gpa, src, &dst.*.?);
}

fn dupeInto(gpa: std.mem.Allocator, src: []const u8, out: *[]const u8) !void {
    out.* = try gpa.dupe(u8, src);
}
```

Build the payload in a local and assign the optional once; or, where its
address matters, store a defined value first (a copy of the source) and
write the payload through `.?`. Generic code can ask
`@typeInfo(T) == .pointer` and read a pointer aside.

```zig
fn copyName(gpa: std.mem.Allocator, src: []const u8, dst: *?[]const u8) !void {
    var name: []const u8 = undefined;
    try dupeInto(gpa, src, &name);
    dst.* = name;
}

fn dupeInto(gpa: std.mem.Allocator, src: []const u8, out: *[]const u8) !void {
    out.* = try gpa.dupe(u8, src);
}
```

### unset

A struct made by `create` (or `alignedCreate`) and filled one field at a
time, where a field with a default is never set. `create` returns
undefined memory, and only a struct literal applies `= default`, so the
field holds whatever bytes were there. Debug and ReleaseSafe fill new
memory with 0xaa, which reads as `null` in an optional, so tests pass;
ReleaseFast reads the allocator's old bytes.

```zig
const Thing = struct { count: u32, extra: ?[]u8 = null };

fn make(gpa: std.mem.Allocator, count: u32) !*Thing {
    const t = try gpa.create(Thing);
    t.count = count;
    return t;
}
```

Reported too: an array declared `= undefined`, handed to a function that
fills it in a loop an error can leave (`for (errs) |*e|` with a `try` or
a `return error.X`), and read in that call's `catch`. The slots it did
not reach are undefined. Have it write every slot before it fails, or
return how many it wrote.

Fill it with a literal in place, which applies every default.

```zig
const Thing = struct { count: u32, extra: ?[]u8 = null };

fn make(gpa: std.mem.Allocator, count: u32) !*Thing {
    const t = try gpa.create(Thing);
    t.* = .{ .count = count };
    return t;
}
```

### nameless

`@tagName`, or the `{t}` format specifier, which is `@tagName`, on a value
of an enum the file declares with a `_` field. The `_` is there so the
enum can hold a value it has no name for, a code from a peer or a field
from a file, and `@tagName` of that value panics with `invalid enum value`
in Debug and ReleaseSafe and is undefined behavior in ReleaseFast. Tests
that use only named values pass.

```zig
const std = @import("std");

const Code = enum(u8) { ok = 0, cancel = 8, _ };

pub fn describe(buf: []u8, code: Code) []const u8 {
    return std.fmt.bufPrint(buf, "code {t}", .{code}) catch "";
}
```

Name it with `std.enums.tagName`, null for a value with no name; print it
with `{any}`, which writes one as `@fromBackingInt(n)`; or switch on `_`
first, and name it only in the other prongs.

```zig
const std = @import("std");

const Code = enum(u8) { ok = 0, cancel = 8, _ };

pub fn describe(buf: []u8, code: Code) []const u8 {
    const name = std.enums.tagName(Code, code) orelse "unknown";
    return std.fmt.bufPrint(buf, "code {s}", .{name}) catch "";
}
```

### race

A container-level optional asked whether it is null by value, when what
it holds has atomics or a lock in it. Debug copies the whole global to
read the tag, a plain read racing the atomic writes of every thread that
locks it: a data race, which ThreadSanitizer reports.

```zig
const Registry = struct {
    mutex: std.Io.Mutex = .init,
    hits: usize = 0,
};

var registry: ?Registry = null;

fn state() *Registry {
    if (registry == null) registry = .{};
    return &registry.?;
}
```

Ask through a pointer, which reads only the tag: `if (registry) |*r|`, and
`|*r|` in place of a by-value capture.

```zig
const Registry = struct {
    mutex: std.Io.Mutex = .init,
    hits: usize = 0,
};

var registry: ?Registry = null;

fn state() *Registry {
    if (registry) |*r| return r;
    registry = .{};
    return &registry.?;
}
```

### wrap

A test for unsigned wraparound, `end < start`, after a plain `+`. Zig's
`+` does not wrap: an overflow panics in Debug and ReleaseSafe and is
undefined in ReleaseFast, so the test is never true, and on a 32-bit
target (wasm32) the input it was written for panics instead.

```zig
fn take(src: []const u8, off: *usize, n: u32) ?[]const u8 {
    const end = off.* + n;
    if (end < off.* or end > src.len) return null;
    const s = src[off.*..end];
    off.* = end;
    return s;
}
```

Test before adding: `std.math.add` and `@addWithOverflow` say when the
sum overflows. Or sum in a wider type and compare that.

```zig
const std = @import("std");

fn take(src: []const u8, off: *usize, n: u32) ?[]const u8 {
    const end = std.math.add(usize, off.*, n) catch return null;
    if (end > src.len) return null;
    const s = src[off.*..end];
    off.* = end;
    return s;
}
```

### narrow

An offset declared `u8` or `u16` plus a constant, as a slice's bound or
an index. Zig computes `offset + 4` in `u16` and widens only the result,
so it overflows at 0xFFFC, a panic in Debug and ReleaseSafe and the wrong
bytes in ReleaseFast, though the bounds check above, widened, passes.

```zig
const std = @import("std");

pub fn tagged(sub: []const u8, offset: u16) ?u32 {
    if (offset == 0 or @as(usize, offset) + 6 > sub.len) return null;
    if (std.mem.readInt(u16, sub[offset + 4 ..][0..2], .big) != 0x8000) return null;
    return std.mem.readInt(u32, sub[offset..][0..4], .big);
}
```

The same holds for a sum passed to a call that takes a `usize`, such as
`hsd.ensure(len + 2 + 1)` with `len` a `u8` read off the wire, which
overflows from 253, where the function also takes `len` for a length.
And for one stored where a wider type is written: `const sum: u32 = a +
1;` with `a: u16`, an assignment to a field declared `u32`, or
`.num = 1 + std.mem.readInt(u16, ...)` in a struct initializer with
`num: u32`. It overflows at 0xFFFF, the one value the wider place was
written to hold. And for the value of a call that names a wider type:
`std.mem.writeInt(u32, out, 48000 * x, .little)` with `x: u16`.

Widen before the arithmetic, `@as(usize, offset) + 4`, or take the offset
as a `usize`, so no sum of it is computed narrow.

```zig
const std = @import("std");

pub fn tagged(sub: []const u8, offset: usize) ?u32 {
    if (offset == 0 or offset + 6 > sub.len) return null;
    if (std.mem.readInt(u16, sub[offset + 4 ..][0..2], .big) != 0x8000) return null;
    return std.mem.readInt(u32, sub[offset..][0..4], .big);
}
```

### counter

A counter declared `u8` or `u16`, stepped in a `while` loop that walks a
slice and stops at its `.len`. The comparison widens the counter, so on a
slice longer than the type counts it holds at 255 (or 65535), and the
step overflows: a panic in Debug and ReleaseSafe, and in ReleaseFast a
counter that wraps to 0 and a loop that may never end. A counter set to
`@min(s.len, 4)` with no type written is a `u3`: write `usize`.

```zig
pub fn headingLevel(line: []const u8) ?u8 {
    var level: u8 = 0;
    while (level < line.len and line[level] == '#') level += 1;
    if (level == 0 or level > 6) return null;
    return level;
}
```

Count in a `usize` and narrow the result once it is checked, or bound the
counter by its type as well as by the `.len`.

```zig
pub fn headingLevel(line: []const u8) ?u8 {
    var level: usize = 0;
    while (level < line.len and line[level] == '#') level += 1;
    if (level == 0 or level > 6) return null;
    return @intCast(level);
}
```

### remainder

A remainder taken by hand from a floor division of a signed integer,
`x - @divFloor(x, d) * d`, in one expression or with the division in a
local. For an `x` near its type's minimum the product is below the
minimum: a panic in Debug and ReleaseSafe, undefined behavior in
ReleaseFast. A timestamp parsed from input can be that `x`.

```zig
fn secondsOfDay(t: i64) i64 {
    return t - @divFloor(t, 86400) * 86400;
}
```

`@mod` is the same value and cannot overflow. `x - @divTrunc(x, d) * d`
cannot either, and is not reported.

```zig
fn secondsOfDay(t: i64) i64 {
    return @mod(t, 86400);
}
```

### parsed

A `parseInt` result of `i64`, `isize` or `i128` as an operand of a plain
`-` or `+`, with nothing bounding it first. The text's writer picks the
value: one at either end of the type overflows, a panic in Debug and
ReleaseSafe and a wrapped result in ReleaseFast. On a header, a query
parameter or a file, that is a remote panic.

```zig
pub fn fresh(timestamp: []const u8, now_s: i64) bool {
    const at = std.fmt.parseInt(i64, timestamp, 10) catch return false;
    return @abs(now_s - at) <= 300;
}
```

Compare it against bounds first, as here; or parse a narrower type and
widen it; or say what happens with `-|`, `-%` or `std.math.sub`.

```zig
pub fn fresh(timestamp: []const u8, now_s: i64) bool {
    const at = std.fmt.parseInt(i64, timestamp, 10) catch return false;
    if (at < now_s -| 300 or at > now_s +| 300) return false;
    return true;
}
```

### digits

A number read out of text a digit at a time, `n = n * 10 + (c - '0')`, in
a loop that ends only where the text or its digits do. Whoever writes the
text picks how many there are, and twenty can be past a `u64`: a panic in
Debug and ReleaseSafe, a wrong number in ReleaseFast. A check after the
loop comes too late. Reported where the text is a parameter, a field of
one, or characters one of its methods gives.

```zig
pub fn width(text: []const u8) usize {
    var n: usize = 0;
    for (text) |c| {
        if (c < '0' or c > '9') break;
        n = n * 10 + (c - '0');
    }
    return @min(n, 64);
}
```

Saturate, as here, stop in the loop once the number is past the most it
may be, or use `std.fmt.parseInt`, which returns `error.Overflow`.

```zig
pub fn width(text: []const u8) usize {
    var n: usize = 0;
    for (text) |c| {
        if (c < '0' or c > '9') break;
        n = n *| 10 +| (c - '0');
    }
    return @min(n, 64);
}
```

### backward

`for (1..s.len)` where `s` may be empty. It reads as if that were no
turns, as `for (s)` is, and a test with one item passes, since `1..1` is
empty. But a range has as many turns as its end less its start, and `1..0`
is `0 - 1`: a panic in Debug and ReleaseSafe, and in ReleaseFast some 2^64
turns, past the end of `s`. `2..s.len` does the same for one item.
Reported where `s` comes from outside the function (a parameter, a field
of one) and nothing before the loop rules out one that short. A function
the file calls is judged by those calls.

```zig
pub fn changes(s: []const u8) usize {
    var n: usize = 0;
    for (1..s.len) |i| {
        if (s[i] != s[i - 1]) n += 1;
    }
    return n;
}
```

Leave before the loop, as here, or end the range at `@max(1, s.len)`.
Where `s` is never empty, say so: `std.debug.assert(s.len > 0);`.

```zig
pub fn changes(s: []const u8) usize {
    if (s.len == 0) return 0;
    var n: usize = 0;
    for (1..s.len) |i| {
        if (s[i] != s[i - 1]) n += 1;
    }
    return n;
}
```

### capped

`+`, `*` or `<<` by a constant straight on `@min(x, N)`, past what its
type holds. `@min` with a comptime-known bound types its result as the
narrowest unsigned integer that holds the most it returns: `@min(h, 11)`
of a `u32` is a `u4`, so `2 * @min(h, 11)` overflows from 8, a panic in
Debug and ReleaseSafe and a wrong value in ReleaseFast. A shift drops
bits in every build mode. The type the result is stored in does not
widen it. Only an argument the file shows unsigned is reported: `@min`
keeps a float's type, and a field of another file's struct, a call's
result or an `anytype` may be one. An array's `.len` is a bound too:
`@min(in.len, buf.len)` with `buf: [256]u64` is a `u9`. And
`@sizeOf(T)` is a constant as a literal is: `n * @sizeOf(u64)` on that
`u9` overflows from 64. So is arithmetic on constants:
`@min(t, max_threads - 1)` with `max_threads = 16` is a `u4`.
A local set to the call with no type written has that type too, a `var`
for good: `var i = @min(4, xs.len);` is a `u3`, and `i += 4` overflows.
`@max` of a signed integer and a bound of 0 or more is unsigned in the
same way: `@max(len, 1) - 16` of an `i64` is computed in a `u63` and
overflows for every `len` under 16; write `@as(i64, @max(len, 1)) - 16`.

```zig
pub fn weigh(histogram: *[256]u32) void {
    for (histogram) |*h| h.* += 2 * @min(h.*, 11);
}
```

Widen it before the arithmetic, or give it a local declared wide first.

```zig
pub fn weigh(histogram: *[256]u32) void {
    for (histogram) |*h| h.* += 2 * @as(u32, @min(h.*, 11));
}
```

### moot

A saturating `x -| 1` after `std.debug.assert(x != 0)` (or `x > 0`, or
`if (x == 0) unreachable;`), or `x +| 1` after an assert that `x` is
below its type's maximum. The saturation is written for the case the
assert says never comes, and loses in every build mode: in Debug and
ReleaseSafe the assert panics first, and in ReleaseFast and ReleaseSmall
it is a promise the optimizer keeps by dropping the saturation, so the
case wraps (`0 -| 1` of a `u16` gives 65535).

```zig
const std = @import("std");

/// An index plus one as an index.
pub fn indexOf(found: u16) u8 {
    std.debug.assert(found != 0);
    return @intCast(found -| 1);
}
```

Decide which is meant. If 0 never comes, keep the assert and write the
plain operator, which panics on the same case in a build with safety; if
it can, drop the assert and keep `-|`, or handle 0 with an `if`.

```zig
const std = @import("std");

/// An index plus one as an index.
pub fn indexOf(found: u16) u8 {
    std.debug.assert(found != 0);
    return @intCast(found - 1);
}
```

### mixed

`&`, `^` and `|` mixed without parentheses, an `&` after a `|` or a `^`,
or a `^` after a `|`. Zig gives the three one precedence, left to right,
where C, Rust and Python bind `&` tightest and `|` loosest. So
`0x80 | x & 0x3f` is `(0x80 | x) & 0x3f`, which loses the 0x80, and
neither the compiler nor `zig fmt` says so.

```zig
/// The last byte of a character's UTF-8 form.
fn continuation(c: u21) u8 {
    return @intCast(0x80 | c & 0x3f);
}
```

Write the parentheses. Work out which grouping the code needs before
picking one: the one C reads is most often meant, but the other is what
the code has done so far. `a & b | c` is the same in both, and is not
reported.

```zig
/// The last byte of a character's UTF-8 form.
fn continuation(c: u21) u8 {
    return @intCast(0x80 | (c & 0x3f));
}
```

### shifted

A difference that is the left operand of a shift, with no parentheses. A
shift binds looser than `-`, so `a - b >> 10` is `(a - b) >> 10`, where
`a - b / 1024` is `a - (b / 1024)`. Neither the compiler nor `zig fmt`
says so, and the number that comes out can be believed.

```zig
/// Milliseconds there and back, less the time at the server, which comes
/// in units of 1/1024 ms.
fn trip(total: u64, server: u64) u64 {
    return total -| server >> 10;
}
```

Write the parentheses. Work out which grouping the code needs before
picking one: the shift of the one operand is most often meant, but the
other is what the code has done so far. A sum is not reported, nor
`n - 1 >> 3`, which can only mean the whole.

```zig
/// Milliseconds there and back, less the time at the server, which comes
/// in units of 1/1024 ms.
fn trip(total: u64, server: u64) u64 {
    return total -| (server >> 10);
}
```

### lenient

A Content-Length read with `parseInt` or `parseUnsigned` and no check
that it is digits first. Base-10 `parseInt` takes `+5`, `0_5` and `-0`;
RFC 9110 has Content-Length as digits alone, and RFC 9112 has a
recipient refuse anything else. A proxy in front that reads the same
bytes otherwise frames another message: request smuggling. Known by
name: a `"content-length"` literal (or `"Content-Length: "`) in the text,
in a local the text uses (`head[at + cl.len ..]`), or in an `if` around
it, or a result stored in a name, or a function so named, that says it.
A chunk size read in base 16 the same way (`fn chunkSize`, `chunk_size`,
an `if` on `"transfer-encoding"`), checked with `std.ascii.isHex`. And a
percent-escape (`s[i + 1 .. i + 3]`, base 16, after `s[i] == '%'` or a
search for `'%'`) or an XML character reference (`name[1..]` after `'#'`,
`name[2..]` after `'#'` and `'x'`): decode each digit with
`std.fmt.charToDigit`, which takes a digit alone. And a field of a date
or a time (RFC 3339): two bytes at a fixed place in base 10
(`text[5..7]`) beside a `'-'`, `':'` or `'T'` the function tests, or
four beside a `'-'`, a year: check every byte of the timestamp but its
separators first.

```zig
pub fn contentLength(value: []const u8) ?u64 {
    return std.fmt.parseInt(u64, value, 10) catch null;
}
```

Check that it is digits alone first, an empty one refused too.

```zig
pub fn contentLength(value: []const u8) ?u64 {
    if (value.len == 0) return null;
    for (value) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u64, value, 10) catch null;
}
```

### unseen

`@hasDecl(T, "name")`, or `std.meta.hasFn` or `hasMethod`, where `T`, a
type of the file, declares `name` without `pub`. In Zig 0.17 `@hasDecl`
sees only `pub` declarations, in its own file and inside the type too (0.16
saw its own file's), so the test is always false and what it guards
never runs. Where `T` is a function's parameter, or the `@TypeOf` an
`anytype` one, the report is on the first call that gives such a type
(`Sized(Shape)`) or a value of one (`draw(Shape{})`).

`std.json` asks a type for `jsonStringify`, `jsonParse` and
`jsonParseFromValue` the same way, so one declared without `pub` is never
called, and the value is written or read as if it had none: what it was to
mask is written in full. That report is on the hook's name.

```zig
const Shape = struct {
    fn neoSize() u32 {
        return 2;
    }
    pub fn size() u32 {
        return 1;
    }
};

pub fn pick() u32 {
    return if (@hasDecl(Shape, "neoSize")) Shape.neoSize() else Shape.size();
}
```

Declare it `pub`.

```zig
const Shape = struct {
    pub fn neoSize() u32 {
        return 2;
    }
    pub fn size() u32 {
        return 1;
    }
};

pub fn pick() u32 {
    return if (@hasDecl(Shape, "neoSize")) Shape.neoSize() else Shape.size();
}
```

### opath

A directory opened without `.iterate = true`, then listed (`iterate`,
`walk`), synced through its handle, or given new permissions or a new
owner. Linux opens such a directory with `O_PATH`, a descriptor that names
it and cannot read or change it, so each of those is `EBADF` there: a
panic in Debug, `error.Unexpected` otherwise. macOS has no `O_PATH`, so
the code works there and its tests pass. The report is on the call that
opens it, also when the use is in a function of the same file it is
handed to.

```zig
pub fn syncDir(io: Io, dir: Io.Dir, sub: []const u8) !void {
    const d = try dir.openDir(io, sub, .{});
    defer d.close(io);
    const as_file: Io.File = .{ .handle = d.handle, .flags = .{ .nonblocking = false } };
    try as_file.sync(io);
}
```

Open it for iterating, which Linux does without `O_PATH`:
`.{ .iterate = true }`, or `.{ .open_options = .{ .iterate = true } }`
for `createDirPathOpen`.

```zig
pub fn syncDir(io: Io, dir: Io.Dir, sub: []const u8) !void {
    const d = try dir.openDir(io, sub, .{ .iterate = true });
    defer d.close(io);
    const as_file: Io.File = .{ .handle = d.handle, .flags = .{ .nonblocking = false } };
    try as_file.sync(io);
}
```

### tail

`@call(.always_tail, ...)` asks for a tail call or a compile error. LLVM
makes one; Zig's own x86_64 backend, the Debug default on x86_64 Linux,
makes none. So the code compiles on macOS and in every release build, and
every Debug build on x86_64 Linux fails, a library's consumers' builds
among them. The report is on the `@call`, when nothing before it in its
function tests `builtin.zig_backend`.

```zig
pub fn scan(xs: []const u8, i: usize) usize {
    if (i >= xs.len or xs[i] == 0) return i;
    return @call(.always_tail, scan, .{ xs, i + 1 });
}
```

Ask for the tail call only where the backend makes one, and for a plain
call elsewhere: a modifier held in a constant that tests the backend.

```zig
const builtin = @import("builtin");
const std = @import("std");

const tail: std.lang.CallModifier = if (builtin.zig_backend == .stage2_llvm) .always_tail else .auto;

pub fn scan(xs: []const u8, i: usize) usize {
    if (i >= xs.len or xs[i] == 0) return i;
    return @call(tail, scan, .{ xs, i + 1 });
}
```

### overrun

A pointer to a few bytes is cast to a pointer to a vector of as many, or
given to `std.mem.bytesAsValue` or `bytesToValue` for one. LLVM moves what
the vector's lanes hold. Zig's own x86_64 backend, the Debug default on
x86_64 Linux, moves 16 bytes for a vector of fewer, and 32 for one of 24:
a store overwrites what comes after its memory, a load faults where a
mapping ends, and the vectors of a `[]V` lie 16 apart. No safety check sees
it, and tests on a Mac and in every release mode pass. Not reported after a
test in its function of `builtin.zig_backend` or of the vector's `@sizeOf`.

```zig
pub fn store(dst: []u8, v: @Vector(8, u8)) void {
    @as(*align(1) @Vector(8, u8), @ptrCast(dst[0..8])).* = v;
}
```

Go through an array, which is as long as it says everywhere. A vector is
stored to one as it is, and one is loaded as a vector where that type is
given. Where the array is a slice's own there is nothing to cast
(`dst[0..8].* = v;`); for other numbers `@bitCast` the vector or the array.

The other way round, `@as([]const f32, @ptrCast(points))` of a
`[]const @Vector(2, f32)` has 8 bytes of padding after each pair there, and
of a `[]const @Vector(3, f32)` 4 in every build. So have the bytes of
`std.mem.sliceAsBytes(points)`, where they are written, read, hashed,
compared or sent. Keep them as arrays, `[]const [2]f32`, or go through the vectors.

```zig
pub fn store(dst: []u8, v: @Vector(8, u8)) void {
    @as(*align(1) [8]u8, @ptrCast(dst[0..8])).* = v;
}
```

### seeded

A function makes a generator from a seed it is given, and returns, or
stores through a parameter, what it draws as a `usize`. A `usize` takes 8
bytes from the generator on a 64-bit target and 4 on a 32-bit one, such as
wasm32, so the same seed gives other data there: a digest of it differs,
and a seed that fails cannot be run again. `enumValue` and `shuffle` draw
an index as a `usize`. Reported once a function, at the first such draw.

```zig
pub fn drawn(seed: u64, out: *[10]usize) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    for (out) |*n| n.* = random.uintLessThan(usize, 1000);
}
```

Draw a `u64` and cast it, which gives on every target what a `usize` gives
on a 64-bit one; `@truncate` for `int`. For the other two there are
`enumValueWithIndex(E, u64)` and `shuffleWithIndex(T, items, u64)`.

```zig
pub fn drawn(seed: u64, out: *[10]usize) void {
    var prng: std.Random.DefaultPrng = .init(seed);
    const random = prng.random();
    for (out) |*n| n.* = @intCast(random.uintLessThan(u64, 1000));
}
```

### cached

A build script lists a directory to decide what to build, and never tells
Zig's configure cache. A file added there is not built until something
else changes the build, so `zig build test` passes without it. The same
goes for asking whether a path is there (`b.root.access(io, "locales",
.{})` in an `if`, or under a `catch` that goes on), and for reading the
environment (`b.graph.environ_map.get("CC")`): later builds keep the
first value. Read it where it is used, or take a `b.option`.

A run step Zig caches, one that is checked (`expectExitCode`) or whose
output is kept (`captureStdOut`), given a path as a plain string
(`run.addArg("fixtures/broken")`) or a directory of the build root
(`run.addDirectoryArg(b.path("fixtures"))`): a change there does not run
it again. Use `addFileArg(b.path(...))`, `addFileInput`, or
`has_side_effects = true`.

```zig
pub fn build(b: *std.Build) !void {
    const io = b.graph.io;
    var dir = try b.root.openDir(io, "test", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| addCase(b, entry.name);
}
```

`b.dependOnDirectoryContents` next to the `openDir`, as here (one for
each directory a `walk` enters: it is not recursive), or
`b.graph.poisonCache()`. For a path asked after, depend on the directory
it would be in, one that is always there (`b.path(".")`): a dependency on
a path that is not there fails the configure. A function of the build
script that makes the dependency (say, on the nearest directory above the
path that is there) counts, called with the path.

```zig
pub fn build(b: *std.Build) !void {
    const io = b.graph.io;
    b.dependOnDirectoryContents(b.path("test"));
    var dir = try b.root.openDir(io, "test", .{ .iterate = true });
    defer dir.close(io);
    var it = dir.iterate();
    while (try it.next(io)) |entry| addCase(b, entry.name);
}
```

### unrun

A file whose tests never run, because nothing the test build analyses
refers to it: Zig runs a file's tests only when something it analyses
names the file. `zig build test` passes without them. The rule reads
every file checked, so this example is two files.

```zig
// root.zig
pub const s3 = @import("s3.zig");

test "root" {}

// s3.zig
test "s3: a key that leaves the bucket is refused" {}
```

Name the file in a test block of the file that imports it, as the hint
says. `std.testing.refAllDecls(@This())` names every pub declaration,
but not what those files import in turn.

Reported too, in a build script: `b.addTest` of a module whose root file
holds no test. The step says "All 0 tests passed" and analyses nothing
of the file, its `main` least of all. Depend on the tool's compile step
(`test_step.dependOn(&tool.step)`), or give the file a test that names
what to analyse (`test { _ = &main; }`).

```zig
// root.zig
pub const s3 = @import("s3.zig");

test {
    _ = s3;
}

// s3.zig
test "s3: a key that leaves the bucket is refused" {}
```

### hoard

A fuzz target keeps memory past one input, from an allocator the test
runner does not check. It grows with every input until the run runs out
of memory, and the leak check passes. A function handed to a wrapper
around `std.testing.fuzz` (`fuzzing.run({}, fuzzRender, 400)`) is read as a
target too, when the wrapper's file is checked in the same run.

```zig
var seen: std.ArrayList([]const u8) = .empty;

fn one(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [256]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    try seen.append(std.heap.page_allocator, try std.heap.page_allocator.dupe(u8, input));
    try std.testing.expect(parse(input) != null);
}

test "fuzz: parse" {
    try std.testing.fuzz({}, one, .{});
}
```

Take the memory from `std.testing.allocator`, which the runner checks
after each input, and give it back before the input ends.

```zig
fn one(_: void, smith: *std.testing.Smith) anyerror!void {
    var buf: [256]u8 = undefined;
    const input = buf[0..smith.slice(&buf)];
    const copy = try std.testing.allocator.dupe(u8, input);
    defer std.testing.allocator.free(copy);
    try std.testing.expect(parse(copy) != null);
}

test "fuzz: parse" {
    try std.testing.fuzz({}, one, .{});
}
```

### skipped

A skip is an error return, so an `errdefer` in scope runs on it. One that
prints what a failure saw prints it for a test that only skipped, and
`zig build test` shows that with a `failed command:` line on a run that
passes; through `std.log.err`, the runner counts an error logged, and the
run fails. Followed through names the file declares (`const log =
std.log.scoped(.db);`). And a test that leaves by a bare `return` before
it tests anything (`if (dialect != .postgres) return;`) is counted
passed: say `return error.SkipZigTest;`.

```zig
const std = @import("std");

test "the probe reports the limit" {
    const out = try probe(std.testing.allocator);
    defer std.testing.allocator.free(out);
    errdefer std.debug.print("probe printed:\n{s}\n", .{out});
    if (std.mem.startsWith(u8, out, "skipped")) return error.SkipZigTest;
    try std.testing.expectEqualStrings("limit: 64\n", out);
}
```

Test for the skip and return it before the `errdefer` is set: an
`errdefer` has no capture of the error in Zig 0.17, so it cannot tell a
skip from a failure.

```zig
const std = @import("std");

test "the probe reports the limit" {
    const out = try probe(std.testing.allocator);
    defer std.testing.allocator.free(out);
    if (std.mem.startsWith(u8, out, "skipped")) return error.SkipZigTest;
    errdefer std.debug.print("probe printed:\n{s}\n", .{out});
    try std.testing.expectEqualStrings("limit: 64\n", out);
}
```

### untested

In a test, an `expect` that is the whole body of `if (optional) |v|`
with no `else`. When the optional is null nothing is expected, and the
test passes: here `before` is null, so the comparison its name promises
never runs, and deleting what it tests leaves it passing.

```zig
const std = @import("std");

test "logging in gives the session a new cookie" {
    const before = cookie(false);
    const after = cookie(true).?;
    if (before) |v| try std.testing.expect(!std.mem.eql(u8, v, after));
}
```

Say what is expected of a null: fail on it, as here, or expect the
optional not to be null first, or write `before.?` where a null is the
test's own mistake. Reported for a `const` the test declares itself and
has said nothing of; `if (case.want) |w|` in a table of cases is left.

```zig
const std = @import("std");

test "logging in gives the session a new cookie" {
    const before = cookie(false) orelse return error.TestExpectedValue;
    const after = cookie(true).?;
    try std.testing.expect(!std.mem.eql(u8, before, after));
}
```

### unequal

`expectEqual` of an error and of something that is not one. It takes both
as one type, and for an error and an optional that is an error union: the
error is its error, the optional its payload, and the two are never
equal. Here the test fails with "expected error.Invalid, found
error.Invalid".

```zig
const std = @import("std");

const Parser = struct { failure: ?anyerror = null };

test "the error is kept" {
    const p: Parser = .{ .failure = error.Invalid };
    try std.testing.expectEqual(error.Invalid, p.failure);
}
```

Write the error as the optional's type, as here, or unwrap the optional
(`p.failure.?`) where a null is a mistake of its own. A call that can fail
gives an error union, and is compared with an error as it stands.

```zig
const std = @import("std");

const Parser = struct { failure: ?anyerror = null };

test "the error is kept" {
    const p: Parser = .{ .failure = error.Invalid };
    try std.testing.expectEqual(@as(?anyerror, error.Invalid), p.failure);
}
```

## When a finding looks wrong

Take it as a bug until shown otherwise, and show it with a test that
takes the path:

- refill, owner, kept, torn, sweep, leak and lost go wrong when something fails
  part way. `std.testing.checkAllAllocationFailures` runs a function once
  for each allocation in it, failing that one, and `std.testing.allocator`
  then reports the double free or the leak. For lost it returns
  `error.SwallowedOutOfMemoryError`. After unlock's, the next `lock`
  waits for good.
- twice needs no failure made: a test with the input that takes the
  path, and `std.testing.allocator` reports the double free. A
  descriptor closed twice shows only when another thread was given its
  number in between.
- race: a Debug test built with ThreadSanitizer
  (`.sanitize_thread = true` on its module) on x86_64 Linux, with other
  threads locking or storing while one asks. macOS's does not see
  this copy.
- escape: `zigvet.clobberStack()`, called after the function returns and
  before its result is read, writes over the stack the function used, so
  a Debug test fails at once. It comes from zigvet's package
  (`tests.root_module.addImport("zigvet", zigvet.module("zigvet"))`, with
  the dependency below).

If the code is right and zigvet cannot see why, say so in the comment
lines directly above the reported line, with the rule's name and a
reason:

```zig
// zigvet: allow escape only called at comptime, from the build script
return &.{Scope.monitoring.url()};
```

An allow comment that suppresses nothing is reported itself, as rule
`allow`, and fails the run as a finding does: one with no reason, one
that names no rule zigvet has, one at the end of the line rather than
above it, and one left over after the code changed.

Then report it, so the rule gets better: an issue on
https://github.com/kmoneil/zigvet/issues with `zigvet --version`, the
finding as printed, and the smallest code that shows it. Search the open
and closed issues first. File the same way:

- a missed case: a bug of a rule's kind zigvet did not report, with the
  smallest code that has it;
- a rule idea: a mistake the compiler accepts in every build mode that is
  still wrong. Not a rule: anything the compiler, `zig fmt` or an
  existing linter catches; style; and code that is right but slower or
  larger than it could be.

## Add it to a build

With zigvet on the PATH (`brew install kmoneil/tap/zigvet`, or a release
binary), a step `zig build test` runs too:

```zig
const lint = b.addSystemCommand(&.{ "zigvet", "build.zig", "src" });
lint.setCwd(b.path("."));
b.step("lint", "Report code that compiles but is wrong (zigvet)").dependOn(&lint.step);
test_step.dependOn(&lint.step);
```

`setCwd` makes paths print from the project's root, as an editor and CI
want them. With no output files, it runs every time.

With nothing installed, as a package pinned to a release tag:
`zig fetch --save git+https://github.com/kmoneil/zigvet#v<version>`, then

```zig
const zigvet = b.dependency("zigvet", .{ .target = b.graph.host, .optimize = .safe });
const lint = b.addRunArtifact(zigvet.artifact("zigvet"));
lint.setCwd(b.path("."));
lint.addArgs(&.{ "build.zig", "src" });
```

In CI, `zigvet --format github src` puts findings on the pull
request's diff.

## Reading the output

`--format` takes `text` (the default), `github` (GitHub Actions
annotations) or `json`. Text is `path:line:col: rule: message`, then,
indented on the next line, `hint:` and the fix. json is one array with an
object per report: `path`, `line`, `column` (both from 1), `rule`,
`message` and `hint`. `rule` is a rule's name, `allow` for an allow
comment that suppresses nothing, or `error` for a file that does not
parse, which has no hint (`null`) and gives the error `zig ast-check`
would.

Reports go to stdout in path order, then source order, and are the same
in every format. What is said about the run itself, such as a path that
cannot be read, goes to stderr as text.

## Exit status

0 when nothing was reported; 1 when a finding, an allow comment that
suppresses nothing, or a parse error was; 2 on a usage error, or a path
that cannot be read or holds no .zig file to check. zigvet still reports
what it could read.

## What catches agents out

- Name the whole project, build.zig with it: `zigvet .`. unrun asks which
  files the tests reach from the build's roots. A file named by itself
  is taken as reached, so a run over only the files a change touched
  reports no unrun; a directory is read as all there is, so one without
  its test root can report a file the root reaches.
- Hidden files and directories, `zig-out` and `zig-pkg` are skipped.
  `--exclude <path>` skips more, named as zigvet prints paths: relative
  to the current directory. A file named outright is checked whatever its
  extension.
- A finding points at one place (the free, the lock, the call that can
  move a list) and its message names the others (what fails, what frees
  it again): read the message, not just the line, before editing.
- The rules read syntax alone: names, `defer` and `errdefer`, and the
  types the file declares, not what the compiler infers. A shape spread
  across files or behind a helper may not be seen, so no finding is not
  proof of no bug.
- `zigvet --help` prints every flag, `zigvet skill` this guide,
  `zigvet skill --all` the rules' parts as well, and
  `zigvet skill --install <dir>` writes `<dir>/zigvet/SKILL.md`, which
  has an agent run `zigvet skill`. To check a directory named `skill`,
  name it `./skill`.
