---
title: shallow
parent: Rules
---

# shallow

An `errdefer` that destroys a box made with `create`, while what a fill
put in the box with the same allocator is still left to a later failure.

```zig
fn make(gpa: std.mem.Allocator) !*Tree {
    const t = try gpa.create(Tree);
    errdefer gpa.destroy(t);
    t.* = try Tree.build(gpa);
    try check(gpa); // fails: the errdefer frees the box, not t's arena
    return t;
}
```

`gpa.destroy(t)` frees the memory `create` made for the `Tree`, and only
that. What `Tree.build` allocated and put in it (an arena, a list, a
copied name) is reached only through the box. When `check` fails, the
errdefer runs, the box is freed, and everything the value owns leaks. It
compiles clean in every build mode and goes wrong only when the step
after the fill fails, the path tests seldom take: the debugging allocator
says "leaked" only in a test that makes that step fail
([#396](https://github.com/kmoneil/zigvet/issues/396)).

The fix is an `errdefer` that releases what the value holds, right after
the fill. Errdefers run in reverse, so it runs before the destroy:

```zig
const t = try gpa.create(Tree);
errdefer gpa.destroy(t);
t.* = try Tree.build(gpa);
errdefer t.deinit();
try check(gpa);
```

## What shallow reports

In a block, after `errdefer A.destroy(p)` or `errdefer A.free(p)` with
`p` a name, and after a statement there that fills the box or a field of
it, `p.* = try f(...)` or `p.x = try f(...)`, where the call is given the
same allocator `A` as an argument (`Tree.build(gpa)`) or is called on it
(`gpa.dupe(u8, name)`): the first point after the fill, in that block,
that makes the function fail, a `try` or a `return error.X`. A fill given the allocator nearly
always owns memory from it. The report is on what fails.

When a `defer` or `errdefer` that names `p` is written after that point,
the hint says to move it up to right after the fill.

Not reported:

- a `defer` or `errdefer` between the box's and the failure that names
  `p` (`errdefer t.deinit();`, `errdefer gpa.free(t.name)`), which
  releases what it holds;
- a release of what it holds on the way to the failure
  (`if (bad) { t.deinit(); return error.Bad; }`,
  [#491](https://github.com/kmoneil/zigvet/issues/491));
- a fill not given the allocator, or not under `try`;
- an allocator with `arena` in its name, which frees all it made at once;
- code in a `test` block, where a failure ends the test.

## The report

```
path:line:col: shallow: `gpa.destroy(t)` frees the box `t` points to, not what `Tree.build` put in `t.*`: when check fails here, that leaks
    hint: release what `t` holds in an `errdefer` right after the fill (`errdefer t.deinit();`), which runs before `gpa.destroy(t)`
```

The release in the hint is the one the file shows: `deinit` with the
arguments the type of the file's own declares, `gpa.free(t.name)` for a
slice, `gpa.destroy(t.node)` for a pointer. Where the type is another
file's, the hint gives none
([#471](https://github.com/kmoneil/zigvet/issues/471)).

## Found in real code

Over Zig 0.17.1's standard library and compiler sources, eleven
application repos and fourteen well-known public Zig projects, it reports
three places. Roc's `inspected.zig` fills a checker made with `create` by
`Check.init(allocator, ...)` and writes `errdefer checker.deinit();` only
after a loop of `try checker.addExecutableRootDef(...)`, so a failure in
the loop leaks what `Check.init` made. And a test helper in one of the
application repos fills a chart with `Chart.init(testing.allocator, ...)`
and then calls `try c.setOption(...)` with only the box's `destroy`
armed. Ghostty's theme preview sets `self.vx = try vaxis.init(...,
allocator, ...)` on a box made with `create`, and when
`try self.updateFiltered()` then fails, only the box is freed.

[All rules](index.md)
