---
title: nameless
parent: Rules
---

# nameless

`@tagName`, or a `{t}` that prints with it, on a value of an enum left
open with `_`.

```zig
const Code = enum(u8) { ok = 0, cancel = 8, _ };

pub fn describe(buf: []u8, code: Code) []const u8 {
    return std.fmt.bufPrint(buf, "code {t}", .{code}) catch ""; // panics for 200
}

pub fn name(code: Code) []const u8 {
    return @tagName(code); // panics for 200
}
```

A non-exhaustive enum exists so that it can hold a value it has no name
for: a code from a peer, a field from a file. `@tagName` on such a value has
no name to return. The `{t}` format specifier is `@tagName`, and nothing at
the call says so. The code compiles and passes every test that uses only
named values, and fails the first time the outside world sends a number the
enum does not list, which is the case the `_` was written for.

Measured on Zig 0.17.1, aarch64-macos, with `@enumFromInt(200)`:

| mode | `{t}` | `@tagName` | `{any}`, `{}` | `std.enums.tagName` |
|---|---|---|---|---|
| Debug | `panic: invalid enum value` | `panic: invalid enum value` | `@fromBackingInt(200)` | `null` |
| ReleaseSafe | `panic: invalid enum value` | `panic: invalid enum value` | `@fromBackingInt(200)` | `null` |
| ReleaseFast | `cancel`, another tag's name | stops with SIGTRAP | `@fromBackingInt(200)` | `null` |
| ReleaseSmall | `cancel`, another tag's name | stops with SIGTRAP | `@fromBackingInt(200)` | `null` |

Name it with `std.enums.tagName`, which is null for a value with no name;
print it with `{any}`, which writes one as `@fromBackingInt(n)`; or switch
on `_` first, and name it only in the other prongs:

```zig
pub fn describe(buf: []u8, code: Code) []const u8 {
    const tag = std.enums.tagName(Code, code) orelse "unknown";
    return std.fmt.bufPrint(buf, "code {s}", .{tag}) catch "";
}

pub fn name(code: Code) []const u8 {
    return switch (code) {
        _ => "unknown",
        else => @tagName(code),
    };
}
```

## What nameless reports

`@tagName(x)`, and a `{t}` in a format string whose argument is `x`, where
the type of `x` is an enum the file declares with a `_` field. A format
string is a string literal followed by a tuple among a call's arguments,
the shape of every std format call (`bufPrint`, `print`, `std.log.info`,
`w.print`), and `{t}` counts with any options (`{t:>8}`) and by position or
name (`{1t}`, `{[code]t}`). The file writes the type of `x` as:

- a parameter's type (`code: Code`), a local's annotation
  (`const c: Code = @enumFromInt(n);`), a field of a struct the file
  declares (`f.code` of `f: Frame`), or a local copied from one of these
  (`const c = f.code;`);
- `T` of `@as(T, ...)`;
- `@This()` or the enum's own name, inside its methods
  (`fn label(self: Code) []const u8 { return @tagName(self); }`).

The report is on `@tagName`, or on the argument `{t}` prints.

Not reported:

- a use inside a prong of a `switch` on the same value that holds only
  named values: one that lists tags (`.ok, .cancel => @tagName(code)`), or
  the `else` of a switch that has a `_` prong;
- a use that only a named value reaches
  ([#472](https://github.com/kmoneil/zigvet/issues/472)): after a
  statement that leaves with any other
  (`switch (code) { _ => return error.Unknown, else => {} }`,
  `if (std.enums.tagName(Code, code) == null) return "unknown";`), or
  under a test that lets none by (`if (code == .ok)`), with nothing
  assigned to the value in between;
- an enum declared without `_`, which names every value it can hold, or one
  declared in another file;
- a value whose type the file does not write (an untyped local, a switch
  prong's capture, a call's result);
- what is named at compile time, where a value with no name fails the
  build: a `comptime` parameter, a use under `comptime`, and
  `std.fmt.comptimePrint`.

## Found in real code

The shape is the issue's: a code enum left open for values a peer may send,
named with `@tagName` and printed with `{t}`
([#259](https://github.com/kmoneil/zigvet/issues/259)).

Over Zig 0.17.1's standard library and compiler, the eleven application
repos and the fourteen well-known public projects zigvet is measured on,
nameless reports nothing. The one candidate, std's UEFI
`convertPointer(comptime disposition: DebugDisposition, ...)`, names a
`comptime` parameter in its signature, where an unnamed value is a compile
error.

[All rules](index.md)
