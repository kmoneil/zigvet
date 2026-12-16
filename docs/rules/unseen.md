---
title: unseen
parent: Rules
---

# unseen

`@hasDecl` naming a declaration of the type that is not `pub`, which it
never sees.

```zig
const Shape = struct {
    fn neoSize() u32 {
        return 2;
    }
    pub fn size() u32 {
        return 1;
    }
};

fn Sized(comptime S: type) type {
    return struct {
        const value = if (@hasDecl(S, "neoSize")) S.neoSize() else S.size();
    };
}
```

In Zig 0.17, `@hasDecl` sees only `pub` declarations: in the same file,
and inside the type itself (`@hasDecl(@This(), "neoSize")`), as much as
from anywhere else. `Shape` declares `neoSize` without `pub`, so
`Sized(Shape).value` is `Shape.size()`, and nothing says so: the branch
that asks for `neoSize` never runs, and the code compiles in every build
mode. It is most often met in generic code that asks a type argument for
an optional declaration, where one type of many leaves out the `pub`
([#394](https://github.com/kmoneil/zigvet/issues/394)).

Zig 0.16 saw a type's declarations from its own file, `pub` or not, so
code written for 0.16 changes meaning on 0.17 without a word.

The fix is to declare it `pub`:

```zig
pub fn neoSize() u32 {
    return 2;
}
```

## What unseen reports

`@hasDecl(T, "name")`, the name a string literal, where `T` is a type the
file declares: `@This()`, or a name a container around the call declares
as a struct, union, enum or opaque, or as another such name
(`const Self = @This();`); and that type declares `name`, a constant, a
variable or a function, without `pub`. The report is on the `@hasDecl`.

Where `T` is a parameter of a function around the call
(`fn Sized(comptime S: type) type`, or an `anytype` given a type), what
is reported is each call of that
function in the file whose argument for it is such a type (`Sized(Shape)`),
naming the `@hasDecl` it makes always false.

Not reported:

- a type that does not declare the name at all, which is what
  `@hasDecl` is for;
- a type of another file, or the type of an `anytype` value
  (`@hasDecl(@TypeOf(shape), "neoSize")`);
- a `@hasDecl` that is an argument of an `assert` or an `expect...`, with
  or without a `!`, which may be checking that the declaration is kept
  private;
- a `@hasDecl` whose `if` answers false with a `@compileError`
  (`if (!@hasDecl(T, "wd")) @compileError(...)`), which the compiler
  reports itself.

## The report

```
path:line:col: unseen: `@hasDecl(Shape, "neoSize")` is always false: `neoSize` on line 4 is not `pub`, and `@hasDecl` sees only `pub` declarations, in its own file too, so what it guards never runs
    hint: declare it `pub`: `@hasDecl` sees only `pub` declarations, in its own file too
```

For a generic's call:

```
path:line:col: unseen: `Sized(Shape)` makes `@hasDecl(S, "neoSize")` on line 22 always false: `neoSize` on line 4 is not `pub`, and `@hasDecl` sees only `pub` declarations, in its own file too, so what it guards never runs
```

## Found in real code

Over Zig 0.17.1's standard library and compiler sources, eleven
application repos and fourteen well-known public Zig projects, it reports
one shape, ten times, in libxev: each watcher declares `const S =
stream.Stream(...)` without `pub`, and the tests that check it re-exports
the stream's declarations begin `if (!@hasDecl(Impl, "S")) return;`. On
0.17 they return at once and check nothing. libxev's minimum is Zig
0.16, where they work. A copy of dvui written for 0.16 has 48 more of the
`@compileError` form, which 0.17 refuses to compile.

[All rules](index.md)
