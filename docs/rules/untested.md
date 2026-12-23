---
title: untested
parent: Rules
---

# untested

In a test, an `expect` that is the whole body of `if (optional) |v|`
with no `else`, on an optional the test made itself.

```zig
test "logging in gives the session a new cookie" {
    const before = cookie(false);
    const after = cookie(true).?;
    if (before) |v| try std.testing.expect(!std.mem.eql(u8, v, after));
}
```

When `before` is null nothing is expected, and the test passes:

```
1/1 session.test.logging in gives the session a new cookie...OK
All 1 tests passed.
```

That is the opposite of what a reader takes from it. The comparison the
name promises never ran, and it goes on not running when the code it was
written to hold is deleted.

Say what is expected of a null. Fail on it:

```zig
const before = cookie(false) orelse return error.TestExpectedValue;
const after = cookie(true).?;
try std.testing.expect(!std.mem.eql(u8, before, after));
```

or expect the optional not to be null first
(`try std.testing.expect(before != null);`), or write `before.?` where a
null would be the test's own mistake.

## What untested reports

An `if (x) |v|` with no `else` that is a statement of a `test` itself,
where:

- `x` is a name, and a `const` the test declares in a statement of its
  own above the `if`;
- the body is nothing but `try` of calls to functions named `expect...`
  (`try std.testing.expectEqual(...)`, `try expect(...)`), one or a
  block of them;
- no other statement after the `const`, above the `if` or below it, says
  anything of `x`: passes it to an `expect...`
  (`try std.testing.expect(x != null);`,
  `try std.testing.expectEqualDeep(want, x);`), tests it against `null`
  (`if (x == null) return error.SkipZigTest;`), or unwraps it (`x.?`,
  `x orelse return error.Missing`);
- the `const` is not given a `null` written out
  (`const x: ?u8 = if (linux) 1 else null;`), a case the author knows of.

Not reported:

- the same `if` on anything else, which is how a test says "when there
  is one, it is this": a case's field in a table of cases
  (`if (case.token) |want|`), a `var` that holds the turn before
  (`if (previous) |p|`), a loop's capture, a global, or what a call
  returns (`if (p.end(0x07)) |c|`);
- one inside a loop or a block of the test, not a statement of its own;
- an `if` with an `else`, or whose body does anything but expect;
- a function, even one only tests call;
- in a test with more than sixteen such `if`s, the ones after the
  sixteenth.

## The report

```
path:line:col: untested: nothing is expected when `<x>` is null: the `if` has no `else` and its body only expects, so the test passes with none of it run
    hint: say what is expected of a null: `const v = <x> orelse return error.TestExpectedValue;`, or `try std.testing.expect(<x> != null);` first, or `<x>.?` where a null is the test's own mistake
```

## Found in real code

untested was written for a security test in an application framework
([#438](https://github.com/kmoneil/zigvet/issues/438)). It compared a
visitor's session cookie with the one after login, inside
`if (visitor) |v|`, under a comment naming the weakness it covered,
session fixation. The visitor had no cookie at that point, so the
comparison never ran, and deleting the defence left the suite passing.

Over Zig 0.17.1's standard library and compiler sources, eleven
application repos and fourteen well-known public Zig projects, there are
107 `if`s on an optional with no `else` whose body only expects, in
tests. It reports that one. The other 106 are a table's optional column
(`if (case.token) |want|`), a `var` holding the turn before, a loop's
capture or a call's result, each a test that means "when there is one":
none is on a `const` the test made a statement above.

[All rules](index.md)
