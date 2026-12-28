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

`@hasDecl(T, "name")`, the name a string literal, or `std.meta.hasFn` or
`std.meta.hasMethod`, which ask it, where `T` is a type the file declares:
`@This()`, a name that a container or a block around the call declares as a
struct, union, enum or opaque, or as another such name
(`const Self = @This();`), or the `@TypeOf` a value of one; and that type
declares `name`, a constant, a variable or a function, without `pub`. The
report is on the `@hasDecl`.

Where the function around it is given the type, or an `anytype` value of
it, what is reported is a call of that function in the file, naming the
`@hasDecl` it makes always false: `Sized(Shape)` above, and here
`left(Kerning{})`, where `Kerning` declares `halves` without `pub`
([#545](https://github.com/kmoneil/zigvet/issues/545)).

```zig
fn left(src: anytype) i32 {
    return if (@hasDecl(@TypeOf(src), "halves")) src.halves()[0] else src.value();
}
```

The value may be a literal, or a name, a field, a capture or a function's
result whose type the file writes. It may be a pointer to one where it is
`@TypeOf(src.*)` that is asked about, or `std.meta.hasMethod` that asks.

`T` may be a `const` that is any of these (`const T = @TypeOf(src);`). A
caller that gives on a parameter of its own, `left(src)` or
`splits(@TypeOf(src))`, is followed to the calls of it. A type is reported
once for each name asked of it, at the first call that gives it: one `pub`
is missing, however many calls there are.

### What std.json asks for

`std.json` asks a type for its hooks the same way, with `std.meta.hasFn`:
`jsonStringify` when it writes a value, `jsonParse` and `jsonParseFromValue`
when it reads one. It goes on as if there were none when it sees none, so a
hook declared without `pub` is never called
([#550](https://github.com/kmoneil/zigvet/issues/550)):

```zig
const Secret = struct {
    text: []const u8,

    fn jsonStringify(_: Secret, jws: anytype) !void {
        try jws.write("***");
    }
};
```

A `Secret` is written `{"text":"hunter2"}`, in full. The report is on the
hook's name. It has to be made for `std.json`: declared in the type it is
for, `jsonStringify` with two parameters, the type or a pointer to it and
an `anytype` or a `*std.json.Stringify`, returning nothing but an error;
the other two with three parameters, returning the type.

Not reported: a helper that shares the name (`fn jsonStringify(gpa:
Allocator, s: []const u8) ![]const u8`); a hook whose name the file writes
anywhere else, for this type or another, which may call it or hand it on
(`pub const jsonParse = Lenient(@This()).jsonParse;`); and one of an
untagged union or an `opaque`, which `std.json` does not compile without
it. Nor is a `format` without `pub`, since `{f}` is then a compile error.

### What it leaves alone

Not reported:

- a type that does not declare the name at all, which is what
  `@hasDecl` is for;
- a type of another file, and a value whose type the file does not write:
  what an `if` or a `switch` chooses, an element of an array, what a
  generic function makes of its parameter;
- a `@hasDecl` that is an argument of an `assert` or an `expect...`, with
  or without a `!`, which may be checking that the declaration is kept
  private, and a call that leads to one there (`expect(!splits(Shape))`);
- a `@hasDecl` whose `if` has a `@compileError` in a branch: where the
  answer is false (`if (!@hasDecl(T, "wd")) @compileError(...)`) the
  compiler reports it itself, and where it is true the name is refused.

## The report

```
path:line:col: unseen: `@hasDecl(Shape, "neoSize")` is always false: `neoSize` on line 4 is not `pub`, and `@hasDecl` sees only `pub` declarations, in its own file too, so what it guards never runs
    hint: declare it `pub`: `@hasDecl` sees only `pub` declarations, in its own file too
```

For a call of the function that asks:

```
path:line:col: unseen: `Sized(Shape)` makes `@hasDecl(S, "neoSize")` on line 22 always false: `neoSize` on line 4 is not `pub`, and `@hasDecl` sees only `pub` declarations, in its own file too, so what it guards never runs
```

For a hook of `std.json`:

```
path:line:col: unseen: std.json never calls this `jsonStringify`: it is not `pub`, so `@hasDecl`, which std.json asks for it with, does not see it, and the value is written as if it had none, with nothing said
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

In 1,001 public files found by searching for a `@hasDecl` of a value's
type, it reports 34 types and names, in 20 files. Most are tests: a fake
handed to generic code, whose callbacks the code asks for and never calls.
One is a behavior test of Zig's own, which passes a command to be
serialized and, on 0.17.1, serializes nothing.

A hook of `std.json` without `pub` is rare: in 1,088 public files that
declare one, it reports none. Whoever makes the slip most likely sees it in
the output, unless what the hook hides is the point, as above.

[All rules](index.md)
