---
title: lost
parent: Rules
---

# lost

What a call was to add to a list or a map that its caller keeps, dropped
with the call's failure where a caller could have been told.

```zig
const Renderer = struct {
    arena: Allocator,
    attachments: std.ArrayList(u32) = .empty,

    fn link(r: *Renderer, url: []const u8) Allocator.Error!void {
        r.noteAttachment(url);
    }

    fn noteAttachment(r: *Renderer, url: []const u8) void {
        const id = parseId(url) orelse return;
        r.attachments.append(r.arena, id) catch {};
    }
};
```

When memory runs out the item is not added, and nothing says so. The render
goes on, returns success, and hands back a list that looks complete.
Whoever then deletes the attachments that no post uses deletes one that is
used. No test takes the path unless it makes an allocation fail:
`std.testing.checkAllAllocationFailures` does, and returns
`error.SwallowedOutOfMemoryError` for it.

It is easily written when a helper returns `void` and the `append` is the
only thing in it that can fail. The fix is to let the error out: `try` the
call, give the helper an error set (`Allocator.Error!void`), and `try` it
where it is called.

## What lost reports

`catch {}` or `catch return;` on a call that adds to a container with an
allocator: `append`, `appendSlice`, `insert`, `put`, `getOrPut` and the like
with an allocator as the first argument. The container is one that is there
after the function returns: reached from a parameter (`self.items`,
`r.refs.attachments`), or a container-level `var`.

By that alone most reports would be of code that is meant, so lost asks
whether the error had a way out, and reports the call only where it had:

- the function around it can return `error.OutOfMemory` itself: its error
  set is inferred (`!void`), is `anyerror`, or names it, as
  `Allocator.Error` does; or
- the function cannot, but everything that calls it can hand the error on.
  It is neither `pub` nor `export`, has no calling convention of its own,
  and is used for nothing but calls. Each of these, outside the tests, is in
  a function that can return the error, or whose own callers all can.

Not reported:

- a `catch` that does anything: sets a flag, logs, returns a value;
- a function that other files may call, or that is handed on by name, as a
  callback is: its signature is not its own to change;
- a call in a `defer` or an `errdefer`, where a `try` cannot be, or in what
  a `catch` or an `else |err|` runs, where another error is on its way. A
  helper called from there is not reported either;
- a container of the function's own;
- room made ahead under `catch {}` (`ensureTotalCapacity`,
  `ensureUnusedCapacity`, `setCapacity`), which loses nothing. Under
  `catch return;` what was to be added is not, and it is reported;
- a cache or a list of what was used last, by its name: `cache`, `memo`,
  `lru`, `mru` or `recent` anywhere in what the call is made on, or in the
  type of the parameter it is reached from (`self: *RouteCache`). Nor one
  by any name where the function returns what it adds (`return texture;`
  after `by_name.put(gpa, name, texture) catch {}`), so the caller has it;
- a call with a comment that says what comes of it, right above it or at
  the end of its line: one that speaks of memory, room or growing, of best
  effort, or of failing, dropping, losing, missing or ignoring;
- a call whose first argument is not seen to be an allocator, as a
  database's `tx.insert(User, row)` and a queue's `put(io, item)` are not;
- a container reached through a local (`const list = &self.items;`) or a
  call's result, and an error set from another file;
- code in a test, and a function that only tests call.

## The report

```
path:line:col: lost: `<list>.append` can run out of memory, and `catch {}` drops that: `<list>` goes without what this was to add, and nothing says so, though `<caller>`, which calls `<function>` on line N, can return the error
    hint: let the caller know: `try <the call>`, `Allocator.Error!void` for what `<function>` returns, and a `try` where it is called, as in `<caller>` on line N
```

Where the function around the call can return the error itself, the report
ends "though `<function>` can return the error", and the hint is the `try`
alone. The line and column are the call's.

Where the loss is meant, a comment at the call that says so is enough, and
is worth more to the next reader than an allow comment.

## Found in real code

lost was written for a Markdown engine
([#140](https://github.com/kmoneil/zigvet/issues/140)), whose render
returned the attachments a post uses and could leave one out. A review found
it, not a failure. It was fixed as the hint says: the helper returns the
error, and its three callers `try` it.

A first version asked only whether the container outlives the function. It
reported 143 calls in the projects zigvet is tried on, most of them caches,
logs and callbacks. This one reports none in Zig 0.17.1's standard library
and compiler, and 13 in three of the public projects, such as an editor's
list of places to go back to, which one way keeps with a `try` and the other
drops.

In 2,064 public files found by searching for such calls, with some 11,000
`catch {}` among them, it reports 148 in 63 files. Of 28 of these that were
read, each in a file of its own, 26 lose something that a caller could have
been told of: an account whose balance changed and is then not saved, a
character a parser put back, the place of a message in an index. Two are
meant: a free list, and a table a check keeps for itself.

[All rules](index.md)
