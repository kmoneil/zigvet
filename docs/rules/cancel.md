---
title: cancel
parent: Rules
---

# cancel

In a task's loop, an `Io` call whose error is dropped with `catch {}` or
`catch continue`. And anywhere, a wait whose error is returned as another,
or any `Io` call's, in a function whose error set is written out; and a
wait whose handler returns a value in its place.

```zig
fn worker(io: Io) void {
    while (true) {
        io.sleep(.fromMilliseconds(1), .awake) catch {};
    }
}
```

`std.Io` delivers a cancelation request once: the next cancelation point
returns `error.Canceled`, and later ones succeed. `catch {}` takes that one
error and drops it, so the loop runs on, and whoever called `cancel` on the
task waits for good. It compiles clean in every build mode, and nothing at
run time says why the cancel never returns.

The fix, if the call's error set holds `error.Canceled`, is to return it:

```zig
line.writeStreamingAll(io, bytes) catch |err| switch (err) {
    error.Canceled => |e| return e,
    else => {},
};
```

or to call `io.recancel()` after handling it.

A cancel can also be handed on under another name:

```zig
fn pause(io: Io) error{Timeout}!void {
    io.sleep(.fromSeconds(5), .awake) catch return error.Timeout;
}
```

`error.Canceled` is the one error `sleep` has, so the handler runs for
nothing else: a canceled task says it timed out, `cancel` on it returns
`error.Timeout`, and a caller that would stop on `error.Canceled` carries
on, or retries. The fix is to let it through, `try io.sleep(...)`, or for
a wait with a timeout of its own,
`catch |err| switch (err) { error.Canceled => |e| return e, else => return error.Timeout }`,
which adds `error.Canceled` to the function's error set, as it should be.

Or answered with a value:

```zig
fn isHeld(l: *Lease, io: Io) bool {
    l.mutex.lock(io) catch return false;
    defer l.mutex.unlock(io);
    return l.held;
}
```

A cancel during the lock comes back as `false`, "not held", for a lock
that is, and it is spent. A task that calls `isHeld` in its loop runs on
past its cancel, and whoever called `cancel` waits for the loop to end by
itself. When the result has no room for an error, call `io.recancel()` in
the handler, so the task's next wait returns `error.Canceled`:

```zig
l.mutex.lock(io) catch {
    io.recancel();
    return false;
};
```

or let `error.Canceled` through, `try l.mutex.lock(io)`, with it in the
function's error set.

## What cancel reports

The same `catch {}` in code nothing cancels is harmless, and most of it is
in search, cleanup and test loops. What the syntax can see is where a task
starts, so cancel looks only in a function handed to `async` or
`concurrent` (`io.concurrent(worker, ...)`, `group.async(io, handle, ...)`),
or one such a function calls directly, in the same file, and only in its
loops. The function is the one its path leads to (`Server.run`); where two
have its name and nothing tells which, neither is looked in
([#482](https://github.com/kmoneil/zigvet/issues/482)). Nor is a drop
reported that the function returns after, with no loop and no other `Io`
call on the way: its task ends there, cancel or no cancel.
Reported there: `catch {}`, `catch |_| {}` or `catch continue` on a
call passed `io` or a field named `io`, or called on one, or on a method of
`std.http.Client` that uses the `io` the client holds (below).

And in a function a task calls inside one of its loops, a handler that
names `error.Canceled` and leaves without it:
`catch |err| { if (err == error.Canceled) return; ... }`, or a
`switch (err)` prong `error.Canceled => return` or `=> {}`. Leaving that
function returns to the task's loop, which goes on with the cancel spent,
and naming the error shows the call can return it, whatever its name.
Reported there too, outside a `defer`: an `Io` call's `catch {}`
([#305](https://github.com/kmoneil/zigvet/issues/305)), the same drop as
in the task's own loop, one call away.

```zig
fn tick(io: Io) void {
    io.sleep(.fromMilliseconds(1), .awake) catch {};
}

fn worker(io: Io) void {
    var n: u32 = 0;
    while (n < 300) : (n += 1) tick(io);
}
```

`tick` takes the task's one `error.Canceled` and returns as though the
wait had finished, so the loop runs on. A `catch {}` in a loop of `tick`'s
own is reported once, as a task's loop's is.

A wait dropped in a loop is reported in any function that is given its
`Io`, a parameter named `io`, task or not
([#427](https://github.com/kmoneil/zigvet/issues/427)). Such a function
waits in its caller's task, which another file may start, and its loop
goes round again with the cancel spent whoever runs it:

```zig
pub fn retry(io: Io, conn: *Conn) !void {
    var tries: u32 = 0;
    while (tries < 5) : (tries += 1) {
        if (conn.send()) return;
        io.sleep(.fromMilliseconds(10 * tries), .awake) catch {};
    }
    return error.Unreachable;
}
```

A task canceled in the sleep tries four more times before whoever
canceled it hears back. `try` the sleep when the function can return
`error.Canceled`, or call `io.recancel()` in the handler and leave the
loop. The same goes for the program's own `sleep(io, ms)`, and for a wait
on a condition (`cond.waitTimeout(io, &mutex, ...) catch {}`) in a loop
that only a deadline ends.

And in any function, task or not, a wait whose handler returns another
error for whatever it caught: `catch return error.X`, by itself, as the
last statement of the handler's block, or as the `else` of a `switch` on
the error caught. A wait is a call passed `io`, or made on one, named
`sleep`, `wait`, `waitTimeout`, `lock`, `lockShared`, `checkCancel`,
`futexWait` or `futexWaitTimeout`: `std.Io` declares each to return
`error.Canceled` alone, or it and a timeout, so the cancel is what the
handler renames. When the catch is itself returned, `error.X` alone is the
handler returning it:
`return f(io) catch |err| switch (err) { ..., else => error.X };`.

Any other `Io` call is reported the same way in a function whose error
set is written out
([#271](https://github.com/kmoneil/zigvet/issues/271)). Without
`error.Canceled` in it, the signature promises the caller no cancel, so
one the function meets comes back as something else:

```zig
fn load(io: Io, gpa: Allocator) error{ OutOfMemory, Bad }![]u8 {
    return Io.Dir.cwd().readFileAlloc(io, "roots.pem", gpa, .unlimited) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => error.Bad,
    };
}
```

A set is written out when it is an `error{...}`, a name the file declares
as one, by itself or in a type (`Extractor.Error`,
[#566](https://github.com/kmoneil/zigvet/issues/566)), or a merge of sets
known whole ([#425](https://github.com/kmoneil/zigvet/issues/425)), which
is how most functions that allocate are declared:

```zig
pub const SpoolError = error{SpoolFailed} || Allocator.Error;

fn append(file: Io.File, io: Io, bytes: []const u8, at: u64) SpoolError!void {
    file.writePositionalAll(io, bytes, at) catch return error.SpoolFailed;
}
```

`Allocator.Error` is the standard library's, `OutOfMemory` alone. Any
other part from outside the file leaves the whole set unknown.

A canceled task that loads the roots is told the file was bad. The set is
`error{...}` as written, or a name the file declares as one
(`const Error = error{ NoRootCertificates };`, then `Error!void`). Let the
cancel through with `error.Canceled => |e| return e` and add `Canceled` to
the set.

With `error.Canceled` in it
([#524](https://github.com/kmoneil/zigvet/issues/524)), the signature
promises the caller a cancel, and the one this call meets is not it:

```zig
pub const SpoolError = error{SpoolFailed} || Io.Cancelable;

pub fn append(file: Io.File, io: Io, bytes: []const u8) SpoolError!void {
    const at = file.length(io) catch |err| switch (err) {
        error.Canceled => |e| return e,
        else => return error.SpoolFailed,
    };
    file.writePositionalAll(io, bytes, at) catch return error.SpoolFailed;
}
```

Most functions that name it let it through at one call, as here, and miss
it at another. A set names it in an `error{...}`, as `std.Io.Cancelable`,
or by a name the file declares, in any part of a merge.

`std.http.Client` holds its `Io` in a field, so its calls are passed none.
They are known by the receiver's type instead
([#304](https://github.com/kmoneil/zigvet/issues/304)): `fetch`,
`request`, `connect`, `connectTcp`, `connectTcpOptions`, `connectUnix`,
`connectProxied` or `initDefaultProxies`, each of whose error sets holds
`error.Canceled`, called on a value the file declares as a
`std.http.Client` or a pointer to one. That is a parameter, a field of a
struct the file declares, a local with the type written
(`var client: std.http.Client = .{ ... }`), or a local copied from one of
these (`const client = app.client;`), by the name `std.http.Client`
or one the file gives it (`const Client = std.http.Client;`,
`const http = std.http;`).

```zig
fn get(client: *std.http.Client, body: *Io.Writer, url: []const u8) FetchError!std.http.Status {
    const res = client.fetch(.{ .location = .{ .url = url }, .response_writer = body }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.FetchFailed,
    };
    return res.status;
}
```

With `const FetchError = error{ OutOfMemory, FetchFailed };`, a task
canceled in the fetch is told the fetch failed. A client whose type the
file does not write (`var client = makeClient();`), or declares in another
file, is beyond the syntax.

An `Io` also reaches a call inside an argument
([#426](https://github.com/kmoneil/zigvet/issues/426)): as a field of a
struct literal (`.{ .io = io, .host = host }`), or in what a helper given
one returns (`options(io, host)`), one call deep. A TLS client's `init`
takes its options so:

```zig
pub fn connect(io: Io, host: []const u8) error{TlsFailed}!Client {
    return Client.init(options(io, host)) catch |err| {
        log.warn("TLS with {s} failed: {t}", .{ host, err });
        return error.TlsFailed;
    };
}
```

And a call to a function the same file declares is an `Io` call, whatever
its arguments, when the function's error set as written names
`error.Canceled`: in an `error{...}`, as `std.Io.Cancelable`, or through a
name the file declares
(`const InitError = error{ TlsAlert, EndOfStream } || Io.Cancelable;`).
Not `cancel` or `await`, and not a function whose set is inferred, which
shows nothing.

And in any function, a wait whose handler returns a value in its place
([#284](https://github.com/kmoneil/zigvet/issues/284)), in the same
shapes: `catch return false`, a block's last statement, or the `else` of
a `switch` on the error caught. The value is one written out: `true`,
`false`, `null`, a number, a character, a string or an enum tag
(`catch return .stale`).

An `Io` call that is no wait, answered with a value, is reported in a
function whose error set is written out, with `error.Canceled` or without
([#428](https://github.com/kmoneil/zigvet/issues/428)), as one returned
as another error is:

```zig
pub const KeyError = error{InvalidKey};

pub fn exists(io: Io, dir: Io.Dir, key: []const u8) KeyError!bool {
    if (key.len == 0) return error.InvalidKey;
    dir.access(io, key, .{}) catch return false;
    return true;
}
```

`access` is a cancelation point, and a task canceled there is told "no
such key", with its cancel spent. Add `Canceled` to the set and let it
through, or call `io.recancel()` before the `return`. A function with no
error set, or an inferred one, is left alone: a `bool` that says "no" on
any failure is how most code asks whether a file is there, in build
scripts and tools that nothing cancels, and nothing written tells those
from a task's.

The `else` of an `if` on the call is read as a `catch` is, for a value
and for another error: `if (dir.access(io, key, .{})) { ... } else |_|
return false`, and `else |err| switch (err) { error.FileNotFound => {},
else => return error.FileSystem }`.

A `null` is left alone when every call of the function ends a task on it
([#287](https://github.com/kmoneil/zigvet/issues/287)), as with a queue's
`next` whose null means the task was canceled:

```zig
fn worker(q: *Queue) void {
    while (q.next()) |item| {
        handle(item);
    }
}
```

The null is how the cancel reaches the task, and the task returns on it,
so nothing waits with the cancel spent. A call counts in a function passed
by name to a call (a task), as the condition of a `while` loop with no
`else` that is the task's last statement or is followed by a `return`
alone, or as `q.next() orelse return`, or `orelse break` out of such a
loop. The function is neither `pub` nor `export`, so its calls are all in
the file, and the file uses it for nothing but them. Reported still
when a caller goes on after the null: the loop inside another,
`orelse continue`, or a wait after the loop, in its `return` or in a
`defer`.

Not reported: `cancel` and `await`, which drop the task's own result, not a
cancelation sent to it; anything in a `defer` or `errdefer`; handlers that
use the error or leave (`catch return`, `catch null`); and a task started
from another file, which the syntax of this one cannot see. Where nothing
shows whether the call's error set holds `error.Canceled`, the hint says
how to tell. Of the handlers that name it: one that calls
`io.recancel()`, returns a value the loop may read (`while (tick())`), or
hands the error on (`error.Canceled => |e| return e`), and the same
handler in the task's own function, where returning ends the task. Of the
waits: `catch return error.Canceled`; a handler that names
`error.Canceled` or calls `recancel`; one that returns nothing
(`catch return`); one that returns a value computed
(`catch return s.fail(...)`, most often an error under another name, or a
struct built for the caller); and one that returns a value written out in
a function passed by name to a call (`io.concurrent(poll, ...)`,
`fx.spawn(poll, ...)`), whose result is how a task answers its cancel, or
a callback's caller's to read. It is the function that is passed, and not
another thing of its name, such as a field (`grow(stat.size)`) or a test's
helper ([#534](https://github.com/kmoneil/zigvet/issues/534)): only a path
the file does not show the function of, `Queue(u8).run`, counts for every
function so named. Of other `Io` calls (a read, an open, a connect), one in a
function whose error set is inferred (`!T`), declared in another file, or
a merge with such a part (`error{Bad} || Io.File.OpenError`) and none that
names `error.Canceled`, any of which may hold it; one in a test; and
`concurrent`, which fails only for want of a thread. Those calls have many
errors of their own, and the handler is written for them in code nothing
cancels, the standard library's included.

Nor is any call, a wait or another, dropped, renamed or answered, to a
function declared with its error set written out without `error.Canceled`
([#295](https://github.com/kmoneil/zigvet/issues/295)),
`fn connect(io: Io, port: u16) ConnectError!u32` with
`const ConnectError = error{ ConnectionRefused, ConnectionTimedOut };`:
no cancel comes back through it, and the hint would not compile. The
function, and the set it names, may each be in the same file or in another
one checked in the same run
([#563](https://github.com/kmoneil/zigvet/issues/563)): `paths.read(io)`
with `const paths = @import("paths.zig");`, or a method of a type another
file declares (`store: *Store`). What a file imported by path declares
cannot be read when that file is not among those checked, and the call is
left alone: `zigvet main.zig` may miss what `zigvet .` reports.

Which errors a call can return is otherwise beyond the syntax: an `Io` call
is known by being passed `io` (or, for `std.http.Client`, by its receiver's
type), so one to such a function in a module (`@import("framework")`) is
reported. Unless its handler shows that there is no cancel, by a `switch` on
the error with no `else` and no `error.Canceled`, which compiles only where
the prongs name every error of the set:

```zig
const text = framework.read(arena, io, path) catch |err| {
    switch (err) {
        error.NoHome, error.Unreadable => {},
        error.OutOfMemory => return error.OutOfMemory,
    }
    return "";
};
```

A handler calls `recancel` when it calls it itself or calls a function
the same file declares whose body does
([#313](https://github.com/kmoneil/zigvet/issues/313)), one call deep:

```zig
_ = f.client.fetch(.{ .location = .{ .url = u } }) catch |err| switch (err) {
    error.OutOfMemory => return error.OutOfMemory,
    else => {
        keepCancel(f.client.io, err);
        return error.FetchFailed;
    },
};

fn keepCancel(io: std.Io, err: anyerror) void {
    if (err == error.Canceled) io.recancel();
}
```

is not reported, as the handler with the helper's line written in place
is not: the cancel is armed again, and the task meets it at its next
wait.

Nor is a handler that lets the cancel through before it returns the value
or the error the others get, by handing what it caught, under `try`, to a
function the same file declares that returns a cancel
([#536](https://github.com/kmoneil/zigvet/issues/536)):

```zig
const st = dir.statFile(io, name, .{}) catch |err| {
    try skipOrFail(err);
    return null;
};

/// Cancelation goes up; any other error means the entry is skipped.
fn skipOrFail(err: anyerror) Io.Cancelable!void {
    return switch (err) {
        error.Canceled => error.Canceled,
        else => {},
    };
}
```

The function is read for what it does with a cancel, one call deep: the
prong it takes, the `else` one where none names it, or the branch of an
`if` that compares the error (`if (err == error.Canceled) return err;`).
Where that does not tell, one path that returns the error is enough.
Reported still: the function called without `try`, or only under a
condition; one that drops the cancel, or returns another error for it; and
one declared in another file.

## Found in real code

Over Zig 0.17.0's standard library and compiler sources and seven
application repos, cancel found one real defect and one harmless case, a
test's task that nothing cancels.

Of waits whose error is returned as another, it reports two, both real, in
an application framework: a lookup's wait for its answer, which turns a
cancel into a timeout, and a retry's backoff sleep, which turns it into an
error of its own. Nothing in the standard library or in fourteen
well-known public Zig projects. Read as any `Io` call under
`catch return error.X`, the same code gives 196 more, 45 of them in the
standard library (an `openFile`, a `length`, a `std.process.run`), which
is why the rule stops at waits, unless the function's error set is
written out.

Read that way (#271), it adds 24 over the Zig 0.17.1 lib directory, eleven
application repos and the fourteen public projects. Three are the issue's
kind, in an application framework: a private CA file read and the system
roots' rescan, which say the certificates were unreadable or missing, and
a resolver's configuration read, which says the nameservers were
unreachable. One was a false report there, a connect of the framework's
own that is passed `io` and cannot return `error.Canceled`, which #295
leaves out. Three more of those, whose callees are in other files, each
had a comment to excuse it until #563. Seventeen are in
the standard library's toolchain discovery (`LibCInstallation`,
`WindowsSdk`) and the build runner's web server, and three in command-line
tools: code nothing cancels, where the set is meant as written.

With a merge of known sets read as written out (#425), it adds sixteen
more over the same code, every one a function declared
`error{...} || Allocator.Error`. Eight are in an application framework,
the issue's three among them: a spool file created, written and read
back, each failure renamed to the module's own error, a cancel with
them. Five are in Roc's command line and file watcher, and three in
Flow's configuration and terminal profile writers.

With a set named through its type read so (#566), it adds six more over
the same code, all in Roc's reader of bundles, whose functions rename
whatever a file's opening, its size and its path fail with.

A call that is no wait, answered with a value under a set written out,
and an `else` read as a `catch` (#428), add ten. Five are in the Zig
0.17.1 lib directory: a debug-info loader's two `null`s, and by `else`,
the search for a cache directory and two for libc's headers. Two are in
application repos: the issue's `exists`, and a checker's "not run". Two
are in Ghostty and one in Flow. Read in any function, a call answered
with a value by a `catch` alone gives 186 over the same code, 110 of them
from a function with no error set.

A set that names `error.Canceled`, read as one that does not (#524), adds
seventeen, sixteen of them errors renamed. Ten are in the Zig 0.17.1 lib
directory, in the package fetcher, the fuzzer's coverage server and
`std.zig`'s subprocess, and six in zls's reader of a build's
configuration. Each is in a function that lets the cancel of its other
calls through by name. The value is an application repo's, a process that
"did not start", in a function whose comment says that a canceled request
is `error.Canceled`.

Of waits answered with a value (#284), it reports nothing over the Zig
0.17.1 lib directory and the eleven application repos, and two over the
fourteen public projects, both of the issue's kind in code nothing cancels:
a terminal's blocking queue, whose timed push says nothing was pushed, and
a test helper's wait for a child process. Read as any value, task or not,
the same code gives 17 more: an error built by a call
(`catch return s.fail(...)`) in the build runner and a C compiler's
driver, a struct a framework's task returns as its answer to a cancel, and
probes whose task returns `.canceled`, which is the point of them.

A wait dropped in a loop of a function given its `Io` (#427) adds
fourteen over the same code. Twelve are in application repos: the
issue's four in a framework (a gate that waits on a condition for a turn,
two retries that back off with a sleep, a teardown that polls a counter),
five in its benchmark and a test's echo server, and three in another's
test harness. Two are in Roc: a file write retried while a virus scanner
holds it, and a test runner's wait for a child it killed. Read in any
function, with or without an `Io` of its caller's, the same code gives 42
more: test helpers that poll on `std.testing.io`, and loops of threads
with an `Io` of their own, none of which anything is seen to cancel.

Leaving alone a `null` every caller ends its task on (#287) changes no
report over the same code, since none of it has such a helper; the
issue's came from a connection's writer task, which is not reported now.

[All rules](index.md)
