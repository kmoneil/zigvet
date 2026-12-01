---
title: lenient
parent: Rules
---

# lenient

A Content-Length read with `parseInt`, which takes more than the digits
HTTP allows.

```zig
} else if (std.ascii.eqlIgnoreCase(header_name, "content-length")) {
    if (head.content_length != null) return error.HttpHeadersInvalid;
    head.content_length = std.fmt.parseInt(u64, header_value, 10) catch
        return error.InvalidContentLength;
}
```

`std.fmt.parseInt` with base 10 takes a leading `+`, a `-` before zero
(`-0` is 0, even into an unsigned type), and `_` between digits: `+5`,
`0_5` and `5` are all 5. RFC 9110 has Content-Length as `1*DIGIT`, and
RFC 9112 says a recipient of any other MUST treat the message's framing
as an unrecoverable error. When a proxy in front refuses `+5`, or passes
it on while reading the body another way, the proxy and the server frame
the same bytes as different messages: request smuggling. The code above
is Zig 0.17.1's own `std.http.Server`, which takes
`Content-Length: +5` as 5.

The fix is to check that the text is digits alone before the call:

```zig
for (header_value) |c| if (!std.ascii.isDigit(c)) return error.InvalidContentLength;
```

or `std.mem.findNone(u8, header_value, "0123456789") != null`, with an
empty value refused too.

## What lenient reports

A call named `parseInt` or `parseUnsigned`, through any namespace, with
three arguments, that reads a Content-Length, known by name since nothing
else in the syntax says what text is:

- its text holds a string literal `"content-length"`, in any case
  (`res.header("Content-Length").?`), or is a local made from one;
- it is in the `then` branch of an `if` whose condition holds one
  (`eqlIgnoreCase(name, "content-length")`), or in a `switch` prong that
  names it;
- its result is stored in a name that says it, in any case and with `_`
  left out (`content_length = ...`, `.contentLength = ...`,
  `const content_length = ...`), or the function it is in is named so
  (`fn parseContentLength(v: []const u8)`).

Not reported:

- text the function checks is digits before the call, the same tokens:
  a `for` over it whose body calls `isDigit` or compares with `'0'` or
  `'9'`, or a call with it as an argument whose name says digits
  (`allDigits(v)`) or that is also passed `"0123456789"`
  (`std.mem.findNone(u8, v, "0123456789")`);
- a call in a test block;
- any other text. A base-10 `parseInt` of an unsigned type is in 700
  places over the corpus below, and most read a command-line flag, a
  config value, a version or a test's fixture, where a `+` or `_` taken
  is harmless; the syntax cannot tell those from text off the wire. A
  port or an IPv4 address split on `.` has the same problem, but appears
  a handful of times and with no name to know it by.

## The report

```
path:line:col: lenient: `<callee>` reads `<text>`, a Content-Length, and takes `+5`, `0_5` and `-0` as well as digits, where it is digits alone (RFC 9110): a reader that refuses them or reads them otherwise, a proxy in front of an HTTP server, frames the same bytes as another message
    hint: check that it is digits alone first: `for (<text>) |c| if (!std.ascii.isDigit(c)) return error.InvalidContentLength;`, with an empty one refused too
```

When the text is not a name (`r.header("Content-Length") orelse "0"`),
the hint says to take it into a local first.

## Found in real code

lenient came from
[#312](https://github.com/kmoneil/zigvet/issues/312), which asked about
any `parseInt` of text from the wire after a TLS certificate check's
dotted-quad reader took `+10.1.2.3` and `1_0.1.2.3` as 10.1.2.3. That
general form is too broad for the syntax (above); a Content-Length, which
has a name to know it by, is not.

Over Zig 0.17.1's standard library it reports both of `std.http`'s
readers: `std.http.Server`'s request parser, so every server built on it
takes `Content-Length: +5` as 5, and the client's response parser. Over
fourteen well-known public Zig projects it reports five: a headless
browser's HTTP server and the two places its HTTP client reads the
header, and two language servers' readers of LSP's `Content-Length`
header, where no proxy stands between editor and server and a sign taken
is harmless. Over eleven application repos it reports nine in two of them:
an S3 client's `HEAD` size and a cloud storage download's total, and
test proxies, a fake server and a benchmark that read the header the
same way. The application code's own HTTP server and client already check
for digits first.

[All rules](index.md)
