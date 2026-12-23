---
title: lenient
parent: Rules
---

# lenient

A Content-Length, a chunk size, a percent-escape, an XML character
reference or a field of a date or a time read with `parseInt`, which
takes more than the digits its standard allows.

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

A chunk size of a chunked body is the same in base 16: RFC 9112 has it as
`1*HEXDIG`, and `parseInt(usize, line, 16)` takes `+5`, `0_5` and `-0` as
5, 5 and 0, so a reader that refuses them ends the body somewhere else.
Its fix checks for hex digits:

```zig
for (size_line) |c| if (!std.ascii.isHex(c)) return error.InvalidChunkSize;
```

A percent-escape and a character reference are the same outside HTTP.
RFC 3986 has a percent-escape as `"%" HEXDIG HEXDIG`, and
`parseInt(u8, s[i + 1 .. i + 3], 16)` after `s[i] == '%'` takes `%+5` as
byte 5 and `%-0` as a NUL, where a URL reader that refuses them reads the
name, password or path otherwise. XML 1.0 has a character reference as
`&#` and digits, or `&#x` and hex digits, and `parseInt` takes `&#+65;`,
`&#0_65;` and `&#x4_1;` as `A`, where a conforming parser refuses them.
Their fix decodes each digit with `std.fmt.charToDigit`, which takes a
digit alone:

```zig
const hi = std.fmt.charToDigit(s[i + 1], 16) catch return error.InvalidEscape;
const lo = std.fmt.charToDigit(s[i + 2], 16) catch return error.InvalidEscape;
```

A field of a date or a time is the same. RFC 3339 has each as digits
alone (`date-fullyear = 4DIGIT`, `date-month = 2DIGIT`,
`time-hour = 2DIGIT`), and `parseInt(i64, text[5..7], 10)` after
`text[4] != '-'` takes `2026-+1-05` as January 5 and `T-0:00` as
midnight, and in a four-digit year `2_26` as 226, where a reader that
refuses them, as RFC 3339 has it, finds no time in the same text. Its fix
checks every byte of the timestamp but its separators before reading the
fields:

```zig
for (text[0..19], 0..) |c, i| switch (i) {
    4, 7 => if (c != '-') return null,
    10 => if (c != 'T') return null,
    13, 16 => if (c != ':') return null,
    else => if (!std.ascii.isDigit(c)) return null,
};
```

A time split on `':'` and read field by field is the same, and its
fields have no fixed width to leave a `_` out:
`parseInt(u8, fields.next().?, 10)` over `std.mem.splitScalar(u8, text, ':')`
takes `+9:0_5:-0` as 9:05:00. Its fix checks each field, or the whole
text, before reading it:

```zig
for (text) |c| if (c != ':' and !std.ascii.isDigit(c)) return error.InvalidTime;
```

## What lenient reports

A call named `parseInt` or `parseUnsigned`, through any namespace, with
three arguments, that reads a Content-Length, known by name since nothing
else in the syntax says what text is:

- its text holds a string literal `"content-length"`, in any case
  (`res.header("Content-Length").?`), or as a head writes it, after a
  line break and before a colon and spaces (`"\r\nContent-Length: "`); or
  a name of a local made from one: `v` of
  `const v = res.header("Content-Length").?`, or `cl` of
  `head[at + cl.len .. end]`, a value sliced where its name was found
  ([#332](https://github.com/kmoneil/zigvet/issues/332));
- it is in the `then` branch of an `if` whose condition holds one
  (`eqlIgnoreCase(name, "content-length")`,
  `startsWithIgnoreCase(line, "content-length:")`), or in a `switch`
  prong that names it;
- its result is stored in a name that says it, in any case and with `_`
  left out (`content_length = ...`, `.contentLength = ...`,
  `const content_length = ...`), or the function it is in is named so
  (`fn parseContentLength(v: []const u8)`).

The same call with base `16` reads a chunk size when it is in the `then`
branch of an `if` whose condition holds `"transfer-encoding"`
(`if (res.header("transfer-encoding")) |te| { ... }`), when its result is
stored in a name that says so (`chunk_size`, `chunk_length`,
`chunkedLength`), or when the function it is in is named so
(`fn chunkSize(line: []const u8)`) (#332).

An escape is known by the bytes tested on the way to the call, in an
`if` around it with `==` (`if (s[i] == '%')`, or a local such a test made)
or one with `!=` whose `else` holds it, or an `if` before it with `!=`
(`if (name[0] != '#') return null;`) ([#333](https://github.com/kmoneil/zigvet/issues/333)).
A `switch` on the byte is the same test, in the prong for the character
(`switch (s[i]) { '+' => ' ', '%' => ..., else => s[i] }`, as a form's
decoder writes it; a prong for several characters counts for each, and
`else` and a range for none;
[#419](https://github.com/kmoneil/zigvet/issues/419)):

- base 16, a slice of a text whose byte just before the slice starts is
  tested against `'%'`: a percent-escape (`s[i + 1 .. i + 3]`,
  `s[i + 1 ..][0..2]`, `m[1..]` after `m[0] == '%'`); or two bytes of a
  text the function searched for `'%'` before the call
  (`s[p + 1 ..][0..2]` after `std.mem.findScalarPos(u8, s, i, '%')`);
- base 16, a slice whose two bytes before it are tested against `'#'` and
  `'x'` or `'X'`: a character reference in hex (`name[2..]`);
- base 10, a slice whose byte before it is tested against `'#'`, where
  the function also tests the slice's first byte for `'x'` or `'X'`, as a
  reader of both forms does: a character reference (`name[1..]`).

A field of a date or a time is known the same way, by the separators
tested around it on the way to the call
([#362](https://github.com/kmoneil/zigvet/issues/362)). In base 10, a
slice of two bytes at a fixed place (`text[5..7]`, `s[i + 5 ..][0..2]`)
whose byte just before or just after is tested against `'-'`, `':'`,
`'T'` or `'t'` is a month, a day, an hour, a minute or a second; one of
four bytes beside a `'-'` is a year (`text[0..4]` after
`text[4] != '-'`).

A field of a time split on `':'` is known by the split and a name
([#389](https://github.com/kmoneil/zigvet/issues/389)). In base 10, a
field an iterator made by `splitScalar` or `tokenizeScalar` on `':'`
(or `splitSequence`, `splitAny`, `tokenizeSequence` or `tokenizeAny` on
`":"`) gives, through `.?` or `orelse` (`fields.next().?`), its
`first()`, or a local or a capture made from one
(`if (fields.next()) |s|`), is reported where a name says time: the
function's (`fn clock`, `fn parseTime`), the iterator's (`hms`), the
split text's (`time_text`), or, for any field of the same split, its
local's (`const hours = ...`) or the name it is stored in
(`t.hour = ...`). Then every field of that split is reported, `t.second`
with `t.hour`. The words are `time`, `timestamp`, `datetime`, `date`,
`clock`, `hms`, `hour`, `hours`, `minute`, `minutes`, `seconds`, `secs`
and `duration`, each a whole word of the name, split at `_` and where a
capital follows a small letter (`timeOfDay`, `parseHMS`). A field of a
split has no width to leave a `_` out, so one read with `parseUnsigned`
is reported too, naming `0_5`.

Not reported:

- text the function checks is digits before the call, the same tokens:
  a loop over it, or over its indexes up to its length
  (`for (0..v.len) |i|`, `while (i < v.len) : (i += 1)`), whose body calls
  `isDigit` or `isHex`, or compares with `'0'` or `'9'`, or a call with it
  as an argument whose name says digits
  or hex (`allDigits(v)`, `allHex(v)`) or that is also passed a set of
  digits, every decimal digit and hex digits alone
  (`std.mem.findNone(u8, v, "0123456789")`, `"0123456789abcdefABCDEF"`);
- a chunk size's name on a call in another base: base 10 is not a chunk
  size's;
- a percent-escape read with `parseUnsigned`: with no sign, two bytes
  leave no room for a `_` between digits, so it takes hex digits alone;
- an escape or a field of a date whose bytes the function checks one by
  one before the call, on the same text (`std.ascii.isHex(s[i + 1])`);
- a field of a date whose whole text the function checks, before the
  call or after it, since the reader refuses the same text either way: a
  `for` over the text the field is a slice of, or over a slice of it that
  spans the field (`text[0..19]`, `text[0..n]`), whose body calls
  `isDigit`
  (`for (text, 0..) |c, i| if (i != 4 and i != 7 and !std.ascii.isDigit(c)) return false;`);
- two bytes of a date read with `parseUnsigned`: with no sign, two bytes
  leave no room for a `_`;
- a field of another width, or beside other separators: a file name's
  13-digit time and 5-digit count between `'-'`s, a bcrypt cost between
  `'$'`s, four bytes before a `':'`; and a separator tested after the
  call;
- a field of a split on `':'` where no name says time: a position
  (`file:line:col`), an id (`uid:seq:delivery`), LLVM's data layout spec
  or a resolver's option (`ndots:5`), the most of such splits; `second`
  alone, which as often counts (`first`, `second`), and `min`, as often a
  least value; and a word that holds a time word (`timeout`, `runtime`,
  `validate`);
- a field of a time split on `':'` whose text the function checks is
  digits, before the call or after it: a `for` over the text split whose
  body calls `isDigit` (`if (c != ':' and !std.ascii.isDigit(c))`), or a
  call passed it whose name says digits; and a field read from an
  iterator the function did not make (a parameter), or with `rest()`;
- a slice up to an end that a function of the file, passed the same text,
  finds by scanning digits: `reference[2..]` of
  `const reference = text[amp + 1 .. end]`, with `end` from
  `referenceEnd(text, amp)`, a function that calls `isHex` or `isDigit`;
- a `'#'` and decimal digits with no test for `'x'`: a compiler's
  `list#26` or a `#123` issue number is an id, not a reference;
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
the hint says to take it into a local first. A chunk size's report says
"a chunk size" and "hex digits" (RFC 9112), and its hint checks with
`std.ascii.isHex` and returns `error.InvalidChunkSize`. With
`parseUnsigned`, which takes no sign, the report names `0_5` alone.

A percent-escape's and a character reference's:

```
path:line:col: lenient: `<callee>` reads `<text>`, a percent-escape, and takes `+5` and `-0` as well as two hex digits, where it is two hex digits alone (RFC 3986): `%+5` reads as byte 5 and `%-0` as a NUL, where a URL reader that refuses them reads the name, password or path otherwise
    hint: decode the two digits one at a time with `std.fmt.charToDigit(c, 16)`, which takes a hex digit alone, or check both with `std.ascii.isHex` first
path:line:col: lenient: `<callee>` reads `<text>`, a character reference, and takes `+65`, `0_65` and `-0` as well as digits, where it is digits alone (XML 1.0): `&#+65;` reads as `A` and `&#-0;` as a NUL, where a parser that refuses them, as XML has it, reads the document otherwise
    hint: take it into a local, `v`, and check that it is digits alone first: `for (v) |c| if (!std.ascii.isDigit(c)) return error.InvalidCharacterReference;`, with an empty one refused too
```

A field of a date's or a time's:

```
path:line:col: lenient: `<callee>` reads `<text>`, two digits of a date or a time, and takes `+1` and `-0` as well as digits, where it is two digits alone (RFC 3339): `2026-+1-05` reads as January 5 and `T-0:00` as midnight, where a reader that refuses them, as RFC 3339 has it, finds no time in the same text
    hint: check that it is digits alone first: `for (<text>) |c| if (!std.ascii.isDigit(c)) return error.InvalidTimestamp;`, or every byte of the timestamp but its separators at once
path:line:col: lenient: `<callee>` reads `<text>`, a year, and takes `+226` and `2_26` as well as digits, where it is four digits alone (RFC 3339): `+226-01-01` and `2_26-01-01` read as the year 226, where a reader that refuses them, as RFC 3339 has it, finds no time in the same text
```

A year read with `parseUnsigned` names `2_26` alone.

A field of a time split on `':'`:

```
path:line:col: lenient: `<callee>` reads `<text>`, a field of a time split on `:`, and takes `+9`, `0_5` and `-0` as well as digits, where it is digits alone (RFC 3339): `+9:0_5` reads as 9:05 and `-0:00` as midnight, where a reader that refuses them, as RFC 3339 has it, finds no time in the same text
    hint: take it into a local, `v`, and check that it is digits alone first: `for (v) |c| if (!std.ascii.isDigit(c)) return error.InvalidTime;`, with an empty one refused too
```

When the text is a name (a capture, `s`), the hint checks it in place.
With `parseUnsigned` the report names `0_5` alone, and `9:0_5` as 9:05.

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

The chunk size and the value sliced where its name was found came from
fixing those: [#332](https://github.com/kmoneil/zigvet/issues/332) found
four more of the kind in the same application's tests and benchmark,
three chunk sizes and one Content-Length read after `cl.len`, all since
fixed. Over the public projects they add two, both in test code: a
language server's dummy LSP peer that reads `Content-Length` after
`"content-length:"`, and an HTTP server library's test helper that
decodes its own chunked responses. Nothing in Zig's standard library.

The percent-escape and the character reference came from the same
fixing: [#333](https://github.com/kmoneil/zigvet/issues/333) found a
database URL's percent-decoder and an object store's XML reader in that
application, both since fixed. Over Zig 0.17.1's standard library they
report both of `std.Uri`'s percent-decoders: `Component.formatRaw`, behind
`toRaw` and so behind `HostName.fromUri` and the package fetcher's paths,
and `percentDecodeBackwards`, behind `percentDecodeInPlace`. Both take
`%+5` as byte 5. Over the application repos they report thirteen more in
three repos: a JSON pointer's unescape, an option loader's and a golden
image runner's XML readers, a cloud client's reader of its storage
service's XML, and that client's fake servers and a test's form decoder.
Over the public projects, none: two terminal programs decode a
percent-escape with `parseUnsigned`, which takes hex digits alone in two
bytes, and a compiler's debug printer reads `list#26` as an id, not a
reference.

The field of a date or a time came from
[#362](https://github.com/kmoneil/zigvet/issues/362), which found two
hand-written RFC 3339 readers, a log store's and a metrics client's,
each reading six fields with `parseInt`. Over the application repos it
reports the six of a desktop client's reader of its monitoring service's
timestamps. A fake object store's date check, which reads its fields with
`parseUnsigned` and then checks the whole text, a password hash's cost
between `'$'`s and a log's file names of a 13-digit time and a 5-digit
count are not reported. Over Zig 0.17.1's standard library and the public
projects, none.

The field of a time split on `':'` came from
[#389](https://github.com/kmoneil/zigvet/issues/389), an application's
date reader whose ISO date was reported and whose clock, split on `':'`,
took `+9:00` as nine o'clock. Over the application repos it reports one
more: a tool that reads `zdump`'s `h:m:s` through an iterator named
`hms`. A split on `':'` with no name of a time is left alone, and is
most of them: without the name the rule would report twenty-three fields
more (forty, with two other copies of Zig's LLVM builder), none a time:
LLVM's data layout spec and a resolver's `ndots:5` option in Zig's
standard library, an ack id's `uid:seq:delivery`, an editor's script
arguments, and the `file:line:col` positions of a test runner, a
language server and an editor. Over the public projects, none.

[All rules](index.md)
