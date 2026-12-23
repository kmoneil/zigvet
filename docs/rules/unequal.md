---
title: unequal
parent: Rules
---

# unequal

`expectEqual` or `expectEqualDeep` of an error and of something that is
not one, which fails whatever the two hold.

```zig
const Parser = struct { failure: ?Error = null };

test "the parser keeps the error" {
    const p: Parser = .{ .failure = error.Invalid };
    try std.testing.expectEqual(error.Invalid, p.failure);
}
```

The two hold the same error, and the test fails:

```
expected error.Invalid, found error.Invalid
```

`expectEqual` takes both of its arguments as one type, the one Zig finds
for the two. For an error and an optional that is an error union,
`error{Invalid}!?Error`: the error becomes the union's error and the
optional its payload, and an error is never equal to a payload. The
message shows two values that read the same, and sends the reader looking
for a difference that is not there.

Write the error as the optional's type:

```zig
try std.testing.expectEqual(@as(?Error, error.Invalid), p.failure);
```

or unwrap the optional, `p.failure.?`, where a null would be a mistake of
its own.

## What unequal reports

`try` or `return` of a call to std's `expectEqual` or `expectEqualDeep`,
by that name or one a `const` gives it, where one argument is an error
and the other, on either side, is not:

- An error is one written out (`error.Invalid`, `Error.Invalid`), a name
  given one, one a `catch |err|` or an `else |err|` captures, or a value
  whose type is an error set the file declares, or `anyerror`.
- The other is a value whose type the file writes and no error is a value
  of: an optional, an integer, a `bool`, a pointer or a slice, an array,
  or a struct, enum or union the file declares. Its type is found through
  the locals, fields and functions the file declares, one unwrapped
  (`x.?`), indexed or tried (`try p.last()`) included.

Not reported:

- an error and an error union, which holds an error as its error: a call
  that may fail (`expectEqual(error.Invalid, parse(""))`);
- an error and a value whose type the file does not show, another file's
  (`other.last()`) or a type parameter's;
- a call that is not tried or returned, which may be meant to fail
  (`expectError(error.TestExpectedEqual, expectEqual(want, got))`);
- an `expectEqual` that is not std's.

## The report

```
path:line:col: unequal: `<error>` is an error and `<other>` a `<type>`, which `expectEqual` never finds equal: it takes the two as one type, an error union, with the error as its error and the other as its payload, and fails even when both hold the same error
    hint: write the error as the optional's type, `@as(<type>, <error>)`, or unwrap the optional, `<other>.?`, where a null is a mistake of its own
```

Where the test has no name for the optional's type, the hint is
`@as(@TypeOf(<other>), <error>)`. Of a value that holds no error, an
integer or an optional of one, the report ends "and fails whatever they
hold", and the hint is to compare it with a value of its own type.

## Found in real code

unequal was written for a test that compared an error with a
`failure: ?Error` field
([#508](https://github.com/kmoneil/zigvet/issues/508)).

Such a test fails the first time it runs, so there is none in code that
is committed: over Zig 0.17.1's standard library and compiler sources,
eleven application repos and fourteen well-known public Zig projects it
reports nothing. Those compare an error with an unwrapped optional
(`expectEqual(error.Stopped, held.ended.?)`) at 21 places through std's
`expectEqual`. With the `.?` taken away, it reports 19 of them; the type
of the other two is in another file.

[All rules](index.md)
