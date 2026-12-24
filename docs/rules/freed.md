---
title: freed
parent: Rules
---

# freed

A function returns what its own `defer` frees, or resets an arena inside a
loop over memory allocated from it.

```zig
var list: std.ArrayList(u8) = .empty;
defer list.deinit(gpa);
try list.appendSlice(gpa, a);
return list.items; // freed before the caller gets it
```

The `defer` runs after the return value is made and before the caller
gets it, so the caller always gets freed memory. It compiles clean in
every build mode. The debugging allocator writes over what it frees, so a
test that reads the result finds `UUUU` where it wrote `abcd`; a function
no test reads hands freed memory on, and a release build reads whatever
the allocator put there next.

The fix is to hand the memory over: `return list.toOwnedSlice(gpa);`,
which empties the list so the `defer` frees nothing, or an `errdefer` in
place of the `defer`.

## A value parsed out of it

```zig
const json = try gpa.dupe(u8, text);
defer gpa.free(json);
return std.json.parseFromSlice(Config, gpa, json, .{}); // strings point into json
```

`std.json.parseFromSlice` and `parseFromSliceLeaky` default to
`.allocate = .alloc_if_needed`: a string with no escape in it is a slice
of the input, not a copy. So the value's strings point into `json`, which
the `defer` frees as the function returns. It compiles clean in every build
mode, `Parsed.deinit` frees its arena without complaint, and the value
reads right until something reuses the freed bytes. A string that holds an
escape (`\"`, `é`) is copied, so the same code works on some inputs
and not others.

The fix is `.{ .allocate = .alloc_always }`, which copies every string into
the value's own memory, or keeping the input alive as long as the value.

## A method's result

```zig
const Call = struct {
    arena: std.heap.ArenaAllocator,

    /// How the call ended. The text is in the call's arena: gone at
    /// `deinit`.
    fn finish(c: *Call) ![]const u8 {
        return c.arena.allocator().dupe(u8, "the server went away");
    }

    fn deinit(c: *Call) void {
        c.arena.deinit();
    }
};

fn ending(gpa: std.mem.Allocator) ![]const u8 {
    var call: Call = .{ .arena = .init(gpa) };
    defer call.deinit();
    return call.finish(); // in the arena the defer frees
}
```

The same fault one call further away: what `finish` returns lives in the
call's arena, and the `defer` frees the arena before the caller reads it.
The program prints from freed memory, and dies there in Debug
([#266](https://github.com/kmoneil/zigvet/issues/266)). It was met with
the result put in a struct first, `out.status = try call.finish();
return out;`, which counts too.

Copy it with the caller's allocator before the `defer` runs
(`return gpa.dupe(u8, try call.finish());`), or make the `defer` an
`errdefer` and hand the call over.

## An arena reset in a loop over its memory

```zig
var arena: std.heap.ArenaAllocator = .init(gpa);
defer arena.deinit();
const a = arena.allocator();
for (try words(a)) |w| {
    std.debug.print("{s}\n", .{w});
    _ = arena.reset(.retain_capacity); // frees what the loop walks
}
```

The slice `words` returns is the arena's, and so is each string in it. The
reset frees them all, and the loop goes on: every turn after the first
reads freed memory, `0xaa` bytes in Debug and, in a release build,
whatever the arena hands the block out for next
([#356](https://github.com/kmoneil/zigvet/issues/356)). It was met in a
test that built its inputs with one arena and reset it each turn to keep
memory flat.

The fix is a second arena: one that lives as long as the loop for what the
loop walks, and one reset each turn for what a turn makes.

## What freed reports

`defer x.deinit(...)`, `defer a.free(x)`, `defer a.destroy(x)`,
`defer a.rawFree(x, ...)` or a type's own `defer x.free(gpa)`, handed the
allocator ([#521](https://github.com/kmoneil/zigvet/issues/521)), where
`x` is a name or a field of one
(`self.list`), then a `return` later in the same block, before anything
assigns to `x` or to what holds it, whose value is a view of `x`: `x`
itself, `x.items`, `.ptr` of a view, a slice or `&` of an element of one,
`x.written()`, `x.keys()`, `x.values()` or `x.slice()`, a `std.mem` or
`std.fmt` call that returns part of its argument
(`std.mem.trim(u8, x.items, " ")`), a cast of one, an initializer with one
as a field, a branch of an `if` or `switch` that gives one, either side of
a `catch` or `orelse`, what a `try` gives, or a `const` declared after the
`defer` with one as its value (`const items = x.items; return items;`).

A value `std.json.parseFromSlice` or `parseFromSliceLeaky` parses out of a
view of `x` is one too, unless its options set `.allocate` to anything but
`.alloc_if_needed`. The options are read where the call writes them out,
or from a `const` the function declares with an initializer; options from
anywhere else (a parameter, a call) are not known, and not reported. Nor is
a value of a number or `bool` type, which holds no string.

So is the result of a method of the file's own called on `x` (`x.m()`)
that `x` holds: one whose doc comment says so, as a promise `grow` reads
(`valid until deinit`, `for the life of`), or `gone at`, `owned by`,
`freed by`; or one that returns memory from an arena that is a field of its
receiver (`c.arena.allocator().dupe(...)`), when the type's `deinit` frees
that field. A local returned whole counts with what is stored into a field
of it before the `return` (`out.status = ...; return out;`).

Not reported: a call that takes `x` and returns something else
(`return parse(x.items)`, `return gpa.dupe(u8, x.items)`) or hands it over
(`toOwnedSlice`); a length or an element read out of it; an `errdefer`, or
a `defer` behind an `if`, which may not free on this path; a `return`
after an assignment to `x`, not to an element of it (`x[0] = 'a'`), which
leaves it the same memory; a method whose doc comment says nothing of
where its result lives and that allocates from nothing `deinit` frees; and
one whose result can hold no pointer, as the file shows its type: a
number, a `bool`, `void`, an enum, or a struct of these
([#489](https://github.com/kmoneil/zigvet/issues/489)).

A reset is `x.reset(mode)`, with the one argument an arena's takes, in the
body of a `for` or a `while` (or in a `defer` there), reported when the
loop walks memory of `x`. That is a `for` input, or a local a `while`'s
condition reads through (`it.next()`, `all.len`, `all[i]`), which is: a
call handed `x`'s allocator, `x.allocator()` or a local declared with it
(`try words(a)`, `a.alloc(u8, n)`); a local made by such a call, or one a
method called on it before the loop was handed the allocator
(`try list.append(a, w)`); or a slice, a field or a view method of one
(`all[1..]`, `list.items`, `map.keys()`). With loops inside loops, it is
the innermost one that walks the arena's memory.

Not reported, for a reset: one of another arena; a loop over memory no
call here ties to the arena (a parameter, another allocator's); one
followed in its block, or a block around it, by a `return` or a `break`
out of the loop, which never takes the next turn; one in the loop's
`else` or after it; one under an `errdefer`; and a `reset` of no argument
or several (a `FixedBufferAllocator`'s, a parser's).

## Found in real code

Over Zig 0.17.0's standard library and compiler sources, the application
repos and fourteen well-known public Zig projects, freed reports nothing:
the first test that reads the result fails, so the bug is fixed before it
lands, and the rule's worth is in reporting it at the edit.

The `std.json` case turned up in a test harness that read a fixture's
JSON, parsed it, freed the text with `defer` and returned the `Parsed`: the
delimiter it held no longer matched, so the parser under test split no
field. In the public projects, the two functions that return a value
parsed out of what their `defer` frees, in ZLS and Roc, both pass
`.allocate = .alloc_always`.

A method's result is reported nowhere in the corpus either: Zig 0.17.1's
standard library and compiler, the eleven application repos and the
fourteen public projects give nothing new.

A reset in a loop over the arena's memory is reported nowhere in the
corpus: Zig 0.17.1's standard library and compiler, the eleven application
repos and the fourteen public projects give nothing new.

[All rules](index.md)
