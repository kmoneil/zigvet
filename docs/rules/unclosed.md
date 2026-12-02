---
title: unclosed
parent: Rules
---

# unclosed

A file or directory opened into a local and never closed.

```zig
pub fn totalSize(io: std.Io, dir: std.Io.Dir, names: []const []const u8) !u64 {
    var total: u64 = 0;
    for (names) |name| {
        const file = try dir.openFile(io, name, .{});
        total += try file.length(io);
    }
    return total;
}
```

Each turn of the loop opens a file and drops it, still open. It compiles
clean in every build mode, and a test with a few files passes. A long
enough list fails with `error.ProcessFdQuotaExceeded`, at some later open
far from the one that leaked, and in a long-running process every call
leaks one more. Zig 0.17.1's own fuzzer loads each on-disk corpus input
this way ([#319](https://github.com/kmoneil/zigvet/issues/319)): on macOS,
where the build runner can raise the limit only to 10,240, a fuzz binary
whose corpora add up to about ten thousand inputs panics part way through
loading them.

The fix is `defer file.close(io);` straight after the open.

## What unclosed reports

A local whose initializer, under `try`, `catch` or neither, calls a method
named `openFile`, `createFile`, `openDir`, `createDirPathOpen`,
`openFileAbsolute`, `createFileAbsolute` or `openDirAbsolute`, with a path
and options at least, as std's take, reported at its name when nothing
after it in its block closes it, in a `defer` or not, on any path, or
hands it on.

What uses the handle and lets it go: a method called on it
(`file.length(io)`), a field of it (`file.flags`), a comparison, and
`_ = file;`. A value made from it that holds it is followed the same way:
a reader or writer (`file.reader(io, &buf)`), a directory's iterator or
walker, a memory map, and a local the handle is copied into, with their
fields that hold the handle (`r.file`, `it.reader.dir`). A walker's
`deinit` closes the directories it opened, not the one it walks.

Not reported:

- a handle closed on some path, which [leak](leak.md) and
  [twice](twice.md) judge;
- one handed on, which only the code it went to can judge: passed to a
  call as itself, its address or its `.handle`; returned; stored or
  assigned anywhere; or put in a struct or array literal;
- a file locked, by a `lock` or `tryLock` on it or a `.lock` its opener is
  given, as the lock lasts as long as the file is open;
- one made by anything else, `if (sub) |s| try dir.openDir(io, s, .{}) else dir`
  among them, which may not be the function's to close, and one made by a
  method of the same name with fewer arguments, another API's: an archive
  writer's `createFile("a.txt")`, whose file another call finishes.

A test's is reported: the test binary runs on with it open, and on Windows
the temporary directory it is in cannot be deleted.

Sockets are left out. Measured with `connect`, `accept` and `listen` as
openers, the rule reported seven more, and none was a socket left open: a
system call's return code, an event loop's completion, and a server's
listener kept for the life of the process.

## Found in real code

Over Zig 0.17.1's standard library and compiler sources and the
application repos, unclosed reports one, real: the fuzzer's corpus loading
above. The first version also reported the fuzzer's coverage file, which
it keeps open for the shared lock on it; a locked file is now left out.

Over fourteen well-known public Zig projects, six, all real: a static
site generator's `init` command, which creates each starter file in a
loop and never closes it, and its build script, which opens three test
directories and never closes them; a language compiler's build-time
compiler, which opens `/` on every call to read a file by its absolute
path, and one of its tests, which leaves a directory open. The first
version also reported seven in that compiler's tests of its archive
writer, whose `createFile("a.txt")` is its own; std's openers take a path
and options at least, and one with fewer arguments is now left out.

[All rules](index.md)
