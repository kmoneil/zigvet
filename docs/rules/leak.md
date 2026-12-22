---
title: leak
parent: Rules
---

# leak

A local released by hand later in its block, or by a `defer` or
`errdefer` written there, with something between that can fail and no
`defer` before it to release it.

```zig
var stmt = try r.conn.prepare(sql);
for (rows) |row| try bindRow(&stmt, row); // fails: the function returns without finalizing stmt
stmt.finalize();
```

When a `bindRow` fails, the error leaves the function before the
`finalize`, and the prepared statement is never released. It compiles
clean in every build mode and goes wrong only when the step between
fails, the path tests seldom take; the debugging allocator says "leaked"
only in a test that makes it fail. It is [unlock](unlock.md)'s shape, with a resource
for the lock. A web framework's batched insert has this exact code.

The fix is `defer stmt.finalize();` straight after the `prepare`, in
place of the one by hand, or an `errdefer` where the function returns
or stores the local on some path, which a `defer` would free.

## What leak reports

A local made by a call that can fail, under `try` or `catch`
(`try prepare(gpa)`, `try gpa.alloc(u8, n)`), or made empty (`.empty`,
`.{}`, an `init` that cannot fail), then released later in the same
block by a statement: a call on it whose name is a release word
(`stmt.finalize()`, `file.close(io)`, `list.deinit(gpa)`), or one handed
it, as its only argument or one after the first, whose name is or has
one: an allocator's (`gpa.free(buf)`), a namespace's (`posix.close(fd)`,
`c.sqlite3_finalize(stmt)`) or a function's. The release words are
`deinit`, `finalize`, `close`, `destroy`, `free`, `release` and `unmap`,
as a word of the name (`sqlite3_finalize`, not `closest`). What an
allocator's `create(T)` made is released by `destroy`, and what its
`alloc` or `dupe` made by `free`, not by a `deinit` of what an `init`
made in it. The release may be in each branch of a statement there, an
`if` with an `else` or a `switch`, when every branch releases it
(`if (keep) file.close(io) else { file.close(io); try remove(); }`).
Or, when the function returns or stores the local on some path (an
assignment of it whole, `outer = simple;` or `out.* = .{ .buf = buf };`,
not one that only reads it), it may be released on any path of a
statement there
([#292](https://github.com/kmoneil/zigvet/issues/292)):

```zig
var tree = try Ast.parse(gpa, text, .{});
_ = try other(); // fails: tree is neither released nor returned
if (tree.errors.len > 0) {
    tree.deinit(gpa);
    return error.Bad;
}
return tree;
```

What is not released is handed out, so it is the function's own until
then; the fix is `errdefer tree.deinit(gpa);` straight after the parse.

The release may also be a `defer` or an `errdefer` written after the step
that can fail
([#339](https://github.com/kmoneil/zigvet/issues/339)):

```zig
const env = try gpa.create(ModuleEnv);
env.* = try ModuleEnv.init(gpa, source); // fails: the defer below has not run
defer {
    env.deinit();
    gpa.destroy(env);
}
```

A `defer` runs only once the function has passed it, so when the step
before it returns the error, the local is never released. The fix is to
move the release up to straight after the local is made, and to release
what the step makes in a `defer` of its own after it:

```zig
const env = try gpa.create(ModuleEnv);
defer gpa.destroy(env);
env.* = try ModuleEnv.init(gpa, source);
defer env.deinit();
```
When the release is in a branch, what comes before it on the way there
is reported too: the condition that picks the branch, which runs before
any (`if (try other()) |_| { tree.deinit(gpa); ... }`), and a statement
before the release in the branch
(`if (bad) { try log(); tree.deinit(gpa); return error.Bad; }`,
[#294](https://github.com/kmoneil/zigvet/issues/294)).
Reported at the first statement between that fails with an
error, a `try`, a `return error.X`, or a `return` of what a `catch` or
an `else |err|` caught, on a path that does not release it first; for
an empty value, after the first statement that uses it, since one that
fails while filling it leaves nothing to release. A statement that only
sets a field of it to a value with no call in it
(`gen.layouts = module.layouts;`) is not a use: it still holds nothing
of its own. A first use that hands its address to a call under `try` is
the exception
([#437](https://github.com/kmoneil/zigvet/issues/437)):

```zig
var list: std.ArrayList([]u8) = .empty;
try addAll(gpa, &list, names); // fails on the second name: the first stays
defer freeAll(gpa, &list);
```

The call fills it through the pointer, and when it fails part way, what
it had put in is the caller's to release. A method called on it
(`try list.append(gpa, x)`) is not one: when that fails, nothing went in.

Not reported: a local a `defer` or `errdefer` names before the failure,
whether it releases it or hands it back
(`errdefer self.defs.restore(&snapshot);`), in its own block or in a
block around the failure (`{ errdefer close(fd); try write(fd); }`,
which runs when the error leaves that block); one released on a path
before the failure that goes on to it, with no `return`, `break` or
`continue` (`if (!work.begun) work.destroy(); return error.Stopped;`, a
path its author settled); a failure in an `if` taken only when the local
is empty (`if (versions.len == 0) return error.NotFound;`), which holds
nothing to release; one assigned to between, or
stored on the failing path (`self.stmt = stmt;`); a failure in a `return`
that hands the local on (`return try wrap(face);`); one made from
something else, a name, a field, a call that cannot fail
(`self.allocatedSlice()`) or one under `orelse` (`map.get(key) orelse`),
which is a view more often than something new; one made with an arena or
released into one (`cells.deinit(p.arena)`), which frees it with the
rest; a release under `try`, a step that can fail rather than a release
(a builder's `try scope.finalize()`); a value's method with a release
word in a longer name, which releases what the value keeps
(`self.codegen.freeGeneral(reg)` hands a register back to a pool); a
failed `expect`, and code in a `test` block, where a failure ends the
test.

## Found in real code

Over Zig 0.17.0's standard library and compiler sources, leak reports
nothing. Over the application repos, 16, all real: the two prepared
statements of the batched insert above, a file a tool leaves open when
its write fails, and allocations check programs and scratch copies leave
behind when a step fails. Over fourteen well-known public Zig projects,
ten, all real: seven in a compiler, an allocation or a canonicalizer left
behind when the next step runs out of memory; two in a database's tools;
and a directory an editor leaves open when it cannot change into it.

Reading a release on any path when the function returns or stores the
local (#292) adds one over the same code, real: a chart library's label
formatter that frees its default label on one path and returns it on the
other, with a call that can run out of memory in the condition that picks
between them. Nothing in the standard library or the public projects.
Reading a failure anywhere in the statement that releases it, on a path
that has not released or stored it first (#294), adds three more, all
real: a geometry library's ring simplified and stored on one path, freed
on another, and lost when the append on a third path runs out of memory;
an integration test's poll that gives up without releasing what it last
read; and, in a terminal's configuration loader, a path that is freed or
returned on every path but the one where making the other path fails.

Reading a `defer` or `errdefer` written after the step that can fail as a
release (#339) adds nothing over the standard library or the application
repos, and fourteen over the public projects, all real: two shaders a
terminal's OpenGL code leaves behind when compiling one fails; eight in a
compiler, among them two module environments a test helper creates and
leaves when initializing them fails (the issue's own shape), two body
contexts, a type checker, and the builtin source its build tool reads; an
editor's rank buffer and a graphics library's vertex bindings when the
next allocation fails; and a terminal UI library's `/dev/tty` handle when
making it raw fails, and a list in one of its examples. Three shapes are
kept out, each false where it was found: a failure taken only when a slice
is empty (`if (versions.len == 0)`, in the standard library's Windows SDK
finder), a path that releases the local itself when it still owns it
(`if (!work.begun) work.destroy();`), and a code generator made by an
`init` that cannot fail, with only its fields set before the failure.

A fill through a pointer that fails (#437) adds two, both in Roc and both
real: a list of binder ids whose `defer` comes after the call that
appends to it, and an HTML writer's scratch buffer, released by hand
after the call that prints through it.

[All rules](index.md)
