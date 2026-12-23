//! Rule thirty-seven, lenient: a Content-Length, a chunk size or an
//! escape's digits read with `parseInt`, which takes more than the digits
//! the format allows.
//!
//!     } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
//!         head.content_length = std.fmt.parseInt(u64, value, 10) catch
//!             return error.InvalidContentLength;
//!
//! `std.fmt.parseInt` with base 10 takes a leading `+`, `-` before zero
//! (`-0` is 0, even into an unsigned type) and `_` between digits, so
//! `+5`, `0_5` and `5` are all 5. RFC 9110 has Content-Length as
//! `1*DIGIT`, and RFC 9112 makes a recipient refuse any other as framing
//! it cannot trust. A proxy in front that refuses `+5`, or reads `0_5` as
//! 0, and a server behind it that reads 5, frame the same bytes as
//! different messages: request smuggling.
//!
//! A chunk size of a chunked body is hex digits alone (RFC 9112 7.1), and
//! `parseInt` with base 16 takes the same `+`, `-0` and `_`, with the same
//! disagreement over where the body ends.
//!
//! Each is known by name, since nothing else in the syntax says what text
//! is: `parseInt` or `parseUnsigned`, called through any namespace, whose
//! text holds a string literal `"content-length"` in any case
//! (`res.header("Content-Length").?`), as a head writes it
//! (`"Content-Length: "`), or a name of a local made from one
//! (`head[at + cl.len .. end]`); or inside an `if` whose condition holds
//! one (`eqlIgnoreCase(name, "content-length")`); or whose result is stored
//! in a name that says it (`content_length`, `.contentLength`), or in a
//! function so named (`fn parseContentLength(v: []const u8)`). A chunk
//! size, read in base 16, the same way: inside an `if` whose condition
//! holds `"transfer-encoding"`, stored in `chunk_size`, or in
//! `fn chunkSize`.
//!
//! An escape's digits are known by the character compared just before
//! where the text starts: a percent-escape (RFC 3986 2.1) in base 16 after
//! `'%'` (`s[i + 1 .. i + 3]` after `s[i] == '%'`), an XML character
//! reference (XML 1.0 [66]) in base 10 after `'#'` (`name[1..]` after
//! `name[0] == '#'`), or in base 16 after `'#'` and `'x'` (`name[2..]`).
//! A prong of a `switch` on the byte is the same test
//! (`switch (s[i]) { '%' => ... }`, #419), as a decoder that also maps
//! `'+'` to a space writes it.
//! A check of each digit counts there too (`std.ascii.isHex(s[i + 1])`).
//!
//! A field of a date or a time (RFC 3339 5.6) is known the same way, by
//! the separators around it: in base 10, two or four bytes at a fixed
//! place (`text[5..7]`) whose byte just before or just after is tested
//! against `'-'`, `':'` or `'T'` (`text[4] != '-'`). Two bytes take a
//! sign (`+1`, `-0`); four, a year, take `2_26` as 226 too. A check of
//! the whole text, or of a slice of it that spans the field, counts there,
//! before the call or after it
//! (`for (text, 0..) |c, i| if (i != 4 and !std.ascii.isDigit(c))`).
//!
//! A field of a time split on `':'` has no fixed width, and is known by
//! the split and a name: in base 10, a field an iterator made by
//! `splitScalar` or `tokenizeScalar` on `':'` gives (`fields.next().?`,
//! `fields.first()`, or a local or a capture made from one), where a
//! name says time: the function's (`fn clock`), the iterator's (`hms`),
//! the split text's, or, for any field of the same split, its local's or
//! the name it is stored in (`t.hour = ...`), each a whole word, since a
//! split on `':'` is as often a position (`file:line:col`). It takes a
//! `_` read unsigned too (`0_5`). A check of the whole text split, before
//! the call or after it, counts there.
//!
//! Not reported: text the function checks is digits before the call, the
//! same tokens: a loop over it, or over its indexes up to its length, whose
//! body calls `isDigit` or `isHex`, or compares with `'0'` or `'9'`, or a call with it as an argument whose
//! name says digits or hex (`allDigits(v)`) or that is also passed a set of
//! digits (`std.mem.findNone(u8, v, "0123456789")`); and a call in a test.

const std = @import("std");
const Ast = std.zig.Ast;
const Node = Ast.Node;
const Allocator = std.mem.Allocator;

const children = @import("children.zig");
const expect = @import("expect.zig");
const ints = @import("ints.zig");
const report = @import("report.zig");
const Finding = report.Finding;
const Field = Finding.Lenient.Field;

/// A field known by a name: a header's, a function's or a stored one's.
const Named = enum { content_length, chunk_size };
const syntax = @import("syntax.zig");
const types = @import("types.zig");
const Types = types.Types;

/// Appends a finding for every Content-Length or chunk size read with
/// `parseInt` and no check that it is digits first. Everything is
/// allocated with `arena`.
pub fn check(arena: Allocator, t: Types, findings: *std.ArrayList(Finding)) Allocator.Error!void {
    const tree = t.tree;
    var tests: std.AutoHashMapUnmanaged(Node.Index, Tests) = .empty;
    for (0..tree.nodes.len) |i| {
        const node: Node.Index = @fromBackingInt(@intCast(i));
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        if (parsedText(tree, node) == null) continue;
        const text = call.ast.params[1];
        const function = t.enclosingFn(node) orelse continue;
        const signed = std.mem.eql(u8, syntax.lastName(tree, call.ast.fn_expr).?, "parseInt");
        const of = try tests.getOrPut(arena, function);
        if (!of.found_existing) of.value_ptr.* = try .in(arena, t, function);
        const field = try fieldOf(arena, t, node, text, call.ast.params[2], of.value_ptr, signed) orelse continue;
        if (shownDigits(t, text, field, of.value_ptr, tree.firstToken(node))) continue;
        try findings.append(arena, .{
            .offset = tree.tokenStart(tree.firstToken(node)),
            .hint = try hint(arena, tree, text, field),
            .detail = .{ .lenient = .{
                .callee = tree.getNodeSource(call.ast.fn_expr),
                .text = tree.getNodeSource(text),
                .field = field,
                .signed = signed,
            } },
        });
    }
}

/// Whether `tests`, those of the function around it, show that `text`, read
/// as `field` by the call that starts at the token `call`, is digits: a
/// check of the same tokens before the call (`checked`), an escape's or a
/// date's bytes checked one by one (`bytesChecked`), a date's whole text
/// checked (`wholeChecked`), the text a time's fields are split from
/// checked (`splitChecked`), or a slice up to an end found by scanning
/// digits (`endScanned`).
fn shownDigits(t: Types, text: Node.Index, field: Field, tests: *const Tests, call: Ast.TokenIndex) bool {
    const tree = t.tree;
    if (checked(tree, tree.getNodeSource(text), tests, call)) return true;
    if (byBytes(field) and bytesChecked(tree, text, tests, call)) return true;
    if (dated(field) and wholeChecked(tree, text, tests)) return true;
    if (field == .split_time) return splitChecked(t, splitOnColon(t, text).?, tests);
    return endScanned(t, text);
}

/// What a function tests text with, read once for every number read in it:
/// read again for each, a function that reads a few hundred took as long
/// as a file of a megabyte (#504).
const Tests = struct {
    function: Node.Index,
    /// The loops whose body tests for a digit, and the calls that say
    /// digits (`saysDigits`), in source order.
    checks: []const Node.Index,
    /// The calls passed a character, as a search for one is.
    searches: []const Node.Index,
    /// The comparisons of a byte with a character, sorted.
    bytes: []const Byte,
    /// The calls that split a text on `':'`, for those a field of which is
    /// read into a name that says time.
    timed: std.AutoHashMapUnmanaged(Node.Index, void),

    /// `s[i + 1] == '%'`, from the token `first` on.
    const Byte = struct {
        sliced: []const u8,
        place: Place,
        char: []const u8,
        first: Ast.TokenIndex,

        fn order(a: Byte, b: Byte) std.math.Order {
            const by_text = orderNoSpace(a.sliced, b.sliced).differ() orelse orderNoSpace(a.place.base, b.place.base);
            return by_text.differ() orelse std.math.order(a.place.offset, b.place.offset).differ() orelse std.mem.order(u8, a.char, b.char);
        }

        fn lessThan(_: void, a: Byte, b: Byte) bool {
            return (a.order(b).differ() orelse std.math.order(a.first, b.first)) == .lt;
        }
    };

    fn in(arena: Allocator, t: Types, function: Node.Index) Allocator.Error!Tests {
        const tree = t.tree;
        const body = tree.nodeData(function).node_and_node[1];
        var checks: std.ArrayList(Node.Index) = .empty;
        var searches: std.ArrayList(Node.Index) = .empty;
        var bytes: std.ArrayList(Byte) = .empty;
        var timed: std.AutoHashMapUnmanaged(Node.Index, void) = .empty;
        var nodes = t.within(body, .everything);
        while (nodes.next()) |node| {
            if (byteCompared(tree, node)) |byte| try bytes.append(arena, byte);
            if (loopBody(tree, node)) |looped| if (testsDigits(tree, looped)) try checks.append(arena, node);
            var buffer: [1]Node.Index = undefined;
            const call = tree.fullCall(&buffer, node) orelse continue;
            if (saysDigits(tree, call)) try checks.append(arena, node);
            for (call.ast.params) |param| if (tree.nodeTag(param) == .char_literal) break try searches.append(arena, node);
            if (splitOnColon(t, parsedText(tree, node) orelse continue)) |split| {
                if (timeNamed(t, node, function)) try timed.put(arena, split.made, {});
            }
        }
        std.mem.sortUnstable(Byte, bytes.items, {}, Byte.lessThan);
        return .{ .function = function, .checks = checks.items, .searches = searches.items, .bytes = bytes.items, .timed = timed };
    }

    /// Where the byte of `sliced` at `place` is first compared with one of
    /// `chars`.
    fn byteAt(tests: *const Tests, sliced: []const u8, place: Place, chars: []const []const u8) ?Ast.TokenIndex {
        var first: ?Ast.TokenIndex = null;
        for (chars) |char| {
            const wanted: Byte = .{ .sliced = sliced, .place = place, .char = char, .first = 0 };
            const at = std.sort.lowerBound(Byte, tests.bytes, wanted, Byte.order);
            if (at == tests.bytes.len or wanted.order(tests.bytes[at]) != .eq) continue;
            first = @min(first orelse tests.bytes[at].first, tests.bytes[at].first);
        }
        return first;
    }
};

/// The body of `node` when it is a loop.
fn loopBody(tree: *const Ast, node: Node.Index) ?Node.Index {
    if (tree.fullFor(node)) |loop| return loop.ast.then_expr;
    return if (tree.fullWhile(node)) |loop| loop.ast.then_expr else null;
}

/// The fix, written out: a digits check of the text, or of a local made
/// from it when it is not a name.
fn hint(arena: Allocator, tree: *const Ast, text: Node.Index, field: Field) Allocator.Error![]const u8 {
    const digits, const check_digits = switch (field) {
        .content_length => .{ "digits", "if (!std.ascii.isDigit(c)) return error.InvalidContentLength;" },
        .chunk_size => .{ "hex digits", "if (!std.ascii.isHex(c)) return error.InvalidChunkSize;" },
        .percent_escape => return "decode the two digits one at a time with `std.fmt.charToDigit(c, 16)`, which takes a hex digit alone, or check both with `std.ascii.isHex` first",
        .char_ref => .{ "digits", "if (!std.ascii.isDigit(c)) return error.InvalidCharacterReference;" },
        .hex_char_ref => .{ "hex digits", "if (!std.ascii.isHex(c)) return error.InvalidCharacterReference;" },
        .split_time => .{ "digits", "if (!std.ascii.isDigit(c)) return error.InvalidTime;" },
        .date_time, .year => return arena.print("check that it is digits alone first: `for ({s}) |c| if (!std.ascii.isDigit(c)) return error.InvalidTimestamp;`, or every byte of the timestamp but its separators at once", .{tree.getNodeSource(text)}),
    };
    if (tree.nodeTag(ints.unparen(tree, text)) == .identifier) {
        return arena.print("check that it is {s} alone first: `for ({s}) |c| {s}`, with an empty one refused too", .{ digits, tree.getNodeSource(text), check_digits });
    }
    return arena.print("take it into a local, `v`, and check that it is {s} alone first: `for (v) |c| {s}`, with an empty one refused too", .{ digits, check_digits });
}

/// What the call `call`, in the function of `tests`, reads `text` as: by a name that
/// says so, a Content-Length, or a chunk size when `base` is 16; by the
/// bytes tested before it, an escape's digits. Null for any other text.
/// `signed` is whether the call takes a sign, as `parseInt` does and
/// `parseUnsigned` does not.
fn fieldOf(arena: Allocator, t: Types, call: Node.Index, text: Node.Index, base: Node.Index, tests: *const Tests, signed: bool) Allocator.Error!?Field {
    if (try reads(arena, t, call, text, tests.function, .content_length)) return .content_length;
    if (base16(t.tree, base) and try reads(arena, t, call, text, tests.function, .chunk_size)) return .chunk_size;
    return escaped(arena, t, call, text, base, tests, signed);
}

/// Whether `field` is known by the bytes tested around it rather than by
/// a name: an escape's digits, or a field of a date or a time.
fn byBytes(field: Field) bool {
    return switch (field) {
        .content_length, .chunk_size => false,
        .percent_escape, .char_ref, .hex_char_ref, .date_time, .year, .split_time => true,
    };
}

/// Whether `field` is a field of a date or a time.
fn dated(field: Field) bool {
    return field == .date_time or field == .year;
}

/// What `text` is when it is a slice of an escape's digits, or a field of
/// a date or a time, by the bytes tested on the way to the call `call`
/// (`onTheWay`) around where it starts. In base 16, `hexEscaped`. In base
/// 10, `dateTime`, or a character reference after `'#'` (`name[1..]`)
/// where the function also tests its first byte for `'x'`, as a reader of
/// both forms does, since a `'#'` and digits alone are as often an id
/// (`list#26`).
fn escaped(arena: Allocator, t: Types, call: Node.Index, text: Node.Index, base: Node.Index, tests: *const Tests, signed: bool) Allocator.Error!?Field {
    const tree = t.tree;
    const bare = ints.unparen(tree, base);
    if (tree.nodeTag(bare) != .number_literal) return null;
    const radix = tree.tokenSlice(tree.nodeMainToken(bare));
    if (std.mem.eql(u8, radix, "16")) return hexEscaped(arena, t, call, text, tests, signed);
    if (!std.mem.eql(u8, radix, "10")) return null;
    if (splitOnColon(t, text)) |split| if (namedTime(t, split, tests)) return .split_time;
    if (try dateTime(arena, t, call, text, tests, signed)) |field| return field;
    const start = sliceStart(tree, text) orelse return null;
    const s = start.sliced;
    const mark = start.place.before() orelse return null;
    const x = tests.byteAt(s, start.place, &.{ "'x'", "'X'" }) orelse return null;
    if (x >= tree.firstToken(call)) return null;
    if (try onTheWay(arena, t, call, tests, s, mark, &.{"'#'"})) return .char_ref;
    return null;
}

/// What `text`, read in base 16, is when it is a slice of an escape's
/// digits: a percent-escape, read with a sign, since two bytes leave no
/// room for a `_` between digits, after `'%'` (`s[i + 1 .. i + 3]` after
/// `s[i] == '%'`), or two bytes of a text searched for `'%'` before
/// (`s[p + 1 ..][0..2]` after `std.mem.findScalarPos(u8, s, i, '%')`); or
/// a character reference after `'#'` and `'x'` (`name[2..]`).
fn hexEscaped(arena: Allocator, t: Types, call: Node.Index, text: Node.Index, tests: *const Tests, signed: bool) Allocator.Error!?Field {
    const tree = t.tree;
    const start = sliceStart(tree, text) orelse return null;
    const s = start.sliced;
    if (signed and width(tree, text) == 2 and found(tree, tests, tree.firstToken(call), s, "'%'")) return .percent_escape;
    const mark = start.place.before() orelse return null;
    if (signed and try onTheWay(arena, t, call, tests, s, mark, &.{"'%'"})) return .percent_escape;
    const hash = mark.before() orelse return null;
    if (try onTheWay(arena, t, call, tests, s, mark, &.{ "'x'", "'X'" }) and
        try onTheWay(arena, t, call, tests, s, hash, &.{"'#'"})) return .hex_char_ref;
    return null;
}

/// What `text`, read in base 10, is when it is a field of a date or a
/// time at a fixed place: two or four bytes (`text[5..7]`,
/// `s[i + 5 ..][0..2]`) whose byte just before or just after is tested
/// against a separator on the way to the call `call`
/// (`if (text[4] != '-' or text[7] != '-') return null;`). Two bytes
/// beside `'-'`, `':'` or `'T'` are a month, a day, an hour, a minute or
/// a second, read with a sign, since two bytes leave no room for a `_`
/// between digits; four beside `'-'`, a year. Any other width is not a
/// field of RFC 3339's (a file name's 13-digit time and 5-digit count
/// between `'-'`s).
fn dateTime(arena: Allocator, t: Types, call: Node.Index, text: Node.Index, tests: *const Tests, signed: bool) Allocator.Error!?Field {
    const tree = t.tree;
    const bytes = width(tree, text) orelse return null;
    const field: Field, const separators: []const []const u8 = switch (bytes) {
        2 => if (signed) .{ .date_time, &.{ "'-'", "':'", "'T'", "'t'" } } else return null,
        4 => .{ .year, &.{"'-'"} },
        else => return null,
    };
    const start = sliceStart(tree, text) orelse return null;
    const after = start.place.plus(bytes);
    if (try onTheWay(arena, t, call, tests, start.sliced, after, separators)) return field;
    const before = start.place.before() orelse return null;
    if (try onTheWay(arena, t, call, tests, start.sliced, before, separators)) return field;
    return null;
}

/// A split on `':'`: the call that makes the iterator, and the iterator's
/// name.
const Split = struct { made: Node.Index, iterator: []const u8 };

/// The split `text` is a field of, when it is one of a split on `':'`:
/// an iterator's `next()` through `.?` or `orelse` (`fields.next().?`),
/// its `first()`, or a local or a capture made from one
/// (`if (fields.next()) |s|`),
/// where the iterator is a local made by `splitScalar` or
/// `tokenizeScalar` on `':'`, or by `splitSequence`, `splitAny`,
/// `tokenizeSequence` or `tokenizeAny` on `":"`.
fn splitOnColon(t: Types, text: Node.Index) ?Split {
    const tree = t.tree;
    const iterator = iteratorRead(t, text) orelse return null;
    const made = ints.unparen(tree, t.localInit(iterator) orelse return null);
    if (!colonSplit(tree, made)) return null;
    return .{ .made = made, .iterator = tree.tokenSlice(tree.nodeMainToken(iterator)) };
}

/// The iterator `text` is a field read from, a name: `fields` of
/// `fields.next().?`, `fields.next() orelse ...` and `fields.first()`, or
/// of a local or a capture made from one.
fn iteratorRead(t: Types, text: Node.Index) ?Node.Index {
    const tree = t.tree;
    var node = ints.unparen(tree, text);
    if (tree.nodeTag(node) == .identifier) node = ints.unparen(tree, t.localInit(node) orelse captured(t, node) orelse return null);
    node = switch (tree.nodeTag(node)) {
        .unwrap_optional => tree.nodeData(node).node_and_token[0],
        .@"orelse" => tree.nodeData(node).node_and_node[0],
        else => node,
    };
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, ints.unparen(tree, node)) orelse return null;
    if (call.ast.params.len != 0 or tree.nodeTag(call.ast.fn_expr) != .field_access) return null;
    const iterator, const method = tree.nodeData(call.ast.fn_expr).node_and_token;
    const read = tree.tokenSlice(method);
    if (!std.mem.eql(u8, read, "next") and !std.mem.eql(u8, read, "first")) return null;
    return if (tree.nodeTag(iterator) == .identifier) iterator else null;
}

/// Whether `node` is a call that splits on `':'`: `splitScalar` or
/// `tokenizeScalar` on `':'`, or `splitSequence`, `splitAny`,
/// `tokenizeSequence` or `tokenizeAny` on `":"`, through any namespace.
fn colonSplit(tree: *const Ast, node: Node.Index) bool {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return false;
    if (call.ast.params.len != 3) return false;
    const name = syntax.lastName(tree, call.ast.fn_expr) orelse return false;
    const on = ints.unparen(tree, call.ast.params[2]);
    const splits: []const []const u8, const colon = switch (tree.nodeTag(on)) {
        .char_literal => .{ &.{ "splitScalar", "tokenizeScalar" }, "':'" },
        .string_literal => .{ &.{ "splitSequence", "splitAny", "tokenizeSequence", "tokenizeAny" }, "\":\"" },
        else => return false,
    };
    if (!std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(on)), colon)) return false;
    for (splits) |split| if (std.mem.eql(u8, name, split)) return true;
    return false;
}

/// Whether a name says `split` is of a time, since a split on `':'` is as
/// often a position (`file:line:col`), an id or a spec: the function's
/// (`fn clock`), the iterator's (`hms`), the split text's, or a field's
/// (`timeNamed`): then every field of the split is one of a time,
/// `t.second` with `t.hour`.
fn namedTime(t: Types, split: Split, tests: *const Tests) bool {
    const tree = t.tree;
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(tests.function).node_and_node[0]).?;
    if (proto.name_token) |token| if (saysTime(tree.tokenSlice(token))) return true;
    if (saysTime(split.iterator)) return true;
    var made_buffer: [1]Node.Index = undefined;
    const made = tree.fullCall(&made_buffer, split.made).?;
    if (syntax.lastName(tree, ints.unparen(tree, made.ast.params[1]))) |name| if (saysTime(name)) return true;
    return tests.timed.contains(split.made);
}

/// Whether the call `call`, in `function`, of `parseInt` or
/// `parseUnsigned`, reads a local whose name says time, or its result is
/// stored in one (`const hours = it.next().?`, `t.hour = ...`).
fn timeNamed(t: Types, call: Node.Index, function: Node.Index) bool {
    const tree = t.tree;
    const field = parsedText(tree, call) orelse return false;
    if (tree.nodeTag(field) == .identifier and saysTime(tree.tokenSlice(tree.nodeMainToken(field)))) return true;
    return storedAsTime(t, call, function);
}

/// The text `node` reads, unparenthesized, when it is a call of
/// `parseInt` or `parseUnsigned` with three arguments.
fn parsedText(tree: *const Ast, node: Node.Index) ?Node.Index {
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return null;
    if (call.ast.params.len != 3) return null;
    const name = syntax.lastName(tree, call.ast.fn_expr) orelse return null;
    if (!std.mem.eql(u8, name, "parseInt") and !std.mem.eql(u8, name, "parseUnsigned")) return null;
    return ints.unparen(tree, call.ast.params[1]);
}

/// Whether the result of `call`, in `function`, is stored in a name that
/// says time (`t.hour = ...`, `const minutes = ...`).
fn storedAsTime(t: Types, call: Node.Index, function: Node.Index) bool {
    var child = call;
    var up = t.parents[@backingInt(call)].unwrap();
    while (up) |parent| : ({
        child = parent;
        up = t.parents[@backingInt(parent)].unwrap();
    }) {
        if (parent == function) return false;
        if (storedIn(t.tree, parent, child)) |name| if (saysTime(name)) return true;
    }
    return false;
}

/// Whether a word of `name`, split at `_` and where a capital follows a
/// small letter, says time: `hour` of `t.hour`, `time` of `timeOfDay`,
/// `hms`, `clock`. Not `second` alone, which as often counts (`first`,
/// `second`), nor `min`, which is as often a least value; not a word
/// that holds one (`timeout`, `validate`).
fn saysTime(name: []const u8) bool {
    const words = [_][]const u8{ "time", "timestamp", "datetime", "date", "clock", "hms", "hour", "hours", "minute", "minutes", "seconds", "secs", "duration" };
    var start: usize = 0;
    for (0..name.len + 1) |i| {
        const underscore = i < name.len and name[i] == '_';
        const capital = i < name.len and i > start and std.ascii.isUpper(name[i]) and std.ascii.isLower(name[i - 1]);
        if (i < name.len and !underscore and !capital) continue;
        for (words) |word| if (std.ascii.eqlIgnoreCase(name[start..i], word)) return true;
        start = if (underscore) i + 1 else i;
    }
    return false;
}

/// Whether the function of `tests`, anywhere, checks that the text split in `split` is
/// digits: a `for` over it whose body calls `isDigit` (`if (c != ':' and
/// !std.ascii.isDigit(c))`), or a call passed it whose name says digits.
/// A field of it is then digits too.
fn splitChecked(t: Types, split: Split, tests: *const Tests) bool {
    const tree = t.tree;
    var buffer: [1]Node.Index = undefined;
    const text = tree.getNodeSource(tree.fullCall(&buffer, split.made).?.ast.params[1]);
    for (tests.checks) |check_node| if (checksDigits(tree, check_node, text)) return true;
    return false;
}

/// What `use`, an identifier, captures when it is the payload of an `if`
/// or a `while` around it: the condition (`fields.next()` of
/// `if (fields.next()) |s|`).
fn captured(t: Types, use: Node.Index) ?Node.Index {
    const tree = t.tree;
    const name = tree.tokenSlice(tree.nodeMainToken(use));
    var child = use;
    var up = t.parents[@backingInt(use)].unwrap();
    while (up) |parent| : ({
        child = parent;
        up = t.parents[@backingInt(parent)].unwrap();
    }) {
        const then, const cond, const capture = if (tree.fullIf(parent)) |full|
            .{ full.ast.then_expr, full.ast.cond_expr, full.payload_token }
        else if (tree.fullWhile(parent)) |full|
            .{ full.ast.then_expr, full.ast.cond_expr, full.payload_token }
        else switch (tree.nodeTag(parent)) {
            .fn_decl, .test_decl => return null,
            else => continue,
        };
        if (child != then) continue;
        if (types.captureIndex(tree, capture orelse continue, name) == 0) return cond;
    }
    return null;
}

/// Whether the function of `tests`, anywhere, checks that the text `text` is a slice
/// of is digits: a `for` over the whole of it that leaves the separators
/// out (`for (text, 0..) |c, i| if (i != 4 and !std.ascii.isDigit(c))`),
/// or over a slice of it that spans `text` (`for (text[0..19], 0..)`), or
/// a call passed it whose name says digits. A reader of a date checks it
/// whole as often after reading its fields as before, and either refuses
/// the same text.
fn wholeChecked(tree: *const Ast, text: Node.Index, tests: *const Tests) bool {
    const start = sliceStart(tree, text) orelse return false;
    const end = start.place.plus(width(tree, text) orelse return false);
    for (tests.checks) |node| {
        if (checksDigits(tree, node, start.sliced)) return true;
        const loop = tree.fullFor(node) orelse continue;
        for (loop.ast.inputs) |input| if (spans(tree, input, start.sliced, start.place, end)) return true;
    }
    return false;
}

/// Whether `input`, a `for`'s, is a slice of `sliced` from `from` or
/// before it to `to` or after it: `text[0..19]` spans `text[5..7]`. An
/// end of another base (`text[0..n]`), or none, is taken as the text's
/// end.
fn spans(tree: *const Ast, input: Node.Index, sliced: []const u8, from: Place, to: Place) bool {
    const slice = tree.fullSlice(ints.unparen(tree, input)) orelse return false;
    if (!eqlNoSpace(tree.getNodeSource(slice.ast.sliced), sliced)) return false;
    const start = placeOf(tree, slice.ast.start);
    if (!eqlNoSpace(start.base, from.base) or start.offset > from.offset) return false;
    const end = placeOf(tree, slice.ast.end.unwrap() orelse return true);
    return !eqlNoSpace(end.base, to.base) or end.offset >= to.offset;
}

/// Whether the byte of `sliced` at `place` is tested against one of
/// `chars` on the way to the call `call` in the function of `tests`: with
/// `==` in the condition of an `if` whose `then` holds the call
/// (`if (s[i] == '%')`), or in a local that condition is
/// (`const hex = name[1] == 'x';`); with `!=` in the condition of an `if` whose `else` holds it, or of an `if`
/// statement before it in a block around it
/// (`if (name[0] != '#') return null;`); or by a `switch` on the byte, in
/// whose prong for the character the call is
/// (`switch (s[i]) { '%' => ... }`).
fn onTheWay(arena: Allocator, t: Types, call: Node.Index, tests: *const Tests, sliced: []const u8, place: Place, chars: []const []const u8) Allocator.Error!bool {
    const compared = tests.byteAt(sliced, place, chars) != null;
    var child = call;
    var up = t.parents[@backingInt(call)].unwrap();
    while (up) |parent| : ({
        child = parent;
        up = t.parents[@backingInt(parent)].unwrap();
    }) {
        if (parent == tests.function) return false;
        if (t.tree.fullSwitchCase(parent)) |case| {
            if (prongFor(t, parent, case, sliced, place, chars)) return true;
        } else if (compared and try testedAround(arena, t, parent, child, sliced, place, chars)) return true;
    }
    return false;
}

/// Whether `parent`, around `child` on the way to a call, tests the byte
/// of `sliced` at `place` against one of `chars`: an `if` with `child` its
/// `then` and `==` in its condition, or its `else` and `!=`; or a block
/// with an `if` statement before `child` and `!=` in its condition.
fn testedAround(arena: Allocator, t: Types, parent: Node.Index, child: Node.Index, sliced: []const u8, place: Place, chars: []const []const u8) Allocator.Error!bool {
    const tree = t.tree;
    if (tree.fullIf(parent)) |full| {
        if (child == full.ast.then_expr) return testedIn(arena, t, full.ast.cond_expr, .equal_equal, sliced, place, chars);
        const otherwise = full.ast.else_expr.unwrap() orelse return false;
        return child == otherwise and try testedIn(arena, t, full.ast.cond_expr, .bang_equal, sliced, place, chars);
    }
    var buffer: [2]Node.Index = undefined;
    const statements = tree.blockStatements(&buffer, parent) orelse return false;
    for (statements) |statement| {
        if (statement == child) return false;
        const full = tree.fullIf(statement) orelse continue;
        if (try testedIn(arena, t, full.ast.cond_expr, .bang_equal, sliced, place, chars)) return true;
    }
    return false;
}

/// Whether `case`, the prong `prong` of a `switch`, is for one of `chars`,
/// and the `switch` is on the byte of `sliced` at `place`: `'%' =>` of
/// `switch (s[i])`, which tests what `s[i] == '%'` does (#419). A prong
/// for several characters counts for each (`'%', '=' =>`), as an `or` of
/// tests does in an `if`; `else` and a range name none.
fn prongFor(t: Types, prong: Node.Index, case: Ast.full.SwitchCase, sliced: []const u8, place: Place, chars: []const []const u8) bool {
    const tree = t.tree;
    const full = tree.fullSwitch(t.parents[@backingInt(prong)].unwrap() orelse return false) orelse return false;
    const byte = ints.unparen(tree, full.ast.condition);
    if (tree.nodeTag(byte) != .array_access) return false;
    const of, const index = tree.nodeData(byte).node_and_node;
    if (!eqlNoSpace(tree.getNodeSource(of), sliced)) return false;
    if (!placeOf(tree, index).eql(place)) return false;
    for (case.ast.values) |value| {
        // A range's main token is its `...`, which is no character.
        const written = tree.tokenSlice(tree.nodeMainToken(value));
        for (chars) |char| if (std.mem.eql(u8, written, char)) return true;
    }
    return false;
}

/// Whether the condition `cond` holds a test, `op`, of the byte of
/// `sliced` at `place` against one of `chars`, or is a local whose
/// initializer does.
fn testedIn(arena: Allocator, t: Types, cond: Node.Index, op: Node.Tag, sliced: []const u8, place: Place, chars: []const []const u8) Allocator.Error!bool {
    if (try holds(arena, t.tree, cond, op, sliced, place, chars)) return true;
    const bare = ints.unparen(t.tree, cond);
    if (t.tree.nodeTag(bare) != .identifier) return false;
    return holds(arena, t.tree, t.localInit(bare) orelse return false, op, sliced, place, chars);
}

/// Whether `node` holds a test, `op`, of the byte of `sliced` at `place`
/// against one of `chars`.
fn holds(arena: Allocator, tree: *const Ast, node: Node.Index, op: Node.Tag, sliced: []const u8, place: Place, chars: []const []const u8) Allocator.Error!bool {
    var stack: std.ArrayList(Node.Index) = .empty;
    try stack.append(arena, node);
    while (stack.pop()) |n| {
        if (tree.nodeTag(n) == op and compares(tree, n, sliced, place, chars)) return true;
        try children.append(arena, tree, n, &stack);
    }
    return false;
}

/// Whether `node`, a `==` or a `!=`, compares the byte of `sliced` at
/// `place` with one of `chars` (`s[i] == '%'`, `name[0] != '#'`).
fn compares(tree: *const Ast, node: Node.Index, sliced: []const u8, place: Place, chars: []const []const u8) bool {
    const byte = byteCompared(tree, node) orelse return false;
    if (!eqlNoSpace(byte.sliced, sliced) or !byte.place.eql(place)) return false;
    for (chars) |char| if (std.mem.eql(u8, byte.char, char)) return true;
    return false;
}

/// The byte `node`, a `==` or a `!=`, compares with a character, on either
/// side.
fn byteCompared(tree: *const Ast, node: Node.Index) ?Tests.Byte {
    if (tree.nodeTag(node) != .equal_equal and tree.nodeTag(node) != .bang_equal) return null;
    const lhs, const rhs = tree.nodeData(node).node_and_node;
    const byte, const char = if (tree.nodeTag(rhs) == .char_literal) .{ lhs, rhs } else .{ rhs, lhs };
    if (tree.nodeTag(char) != .char_literal or tree.nodeTag(byte) != .array_access) return null;
    const of, const index = tree.nodeData(byte).node_and_node;
    return .{
        .sliced = tree.getNodeSource(of),
        .place = placeOf(tree, index),
        .char = tree.tokenSlice(tree.nodeMainToken(char)),
        .first = tree.firstToken(node),
    };
}

/// A place in a text, as written: `base + offset`, `base` empty for a
/// number alone.
const Place = struct {
    base: []const u8,
    offset: u64,

    /// The place one before this one, if there is one.
    fn before(p: Place) ?Place {
        if (p.offset == 0) return null;
        return .{ .base = p.base, .offset = p.offset - 1 };
    }

    /// The place `n` after this one. No text reaches 2^64, so one past
    /// that is held there.
    fn plus(p: Place, n: u64) Place {
        return .{ .base = p.base, .offset = p.offset +| n };
    }

    fn eql(a: Place, b: Place) bool {
        return a.offset == b.offset and eqlNoSpace(a.base, b.base);
    }
};

/// The place `node` writes: `2`, `i`, `i + 1`.
fn placeOf(tree: *const Ast, node: Node.Index) Place {
    const bare = ints.unparen(tree, node);
    switch (tree.nodeTag(bare)) {
        .number_literal => if (number(tree, bare)) |n| return .{ .base = "", .offset = n },
        .add => {
            const lhs, const rhs = tree.nodeData(bare).node_and_node;
            if (number(tree, ints.unparen(tree, rhs))) |n| return .{ .base = tree.getNodeSource(lhs), .offset = n };
        },
        else => {},
    }
    return .{ .base = tree.getNodeSource(bare), .offset = 0 };
}

/// The value of `node` when it is a number literal in base 10.
fn number(tree: *const Ast, node: Node.Index) ?u64 {
    if (tree.nodeTag(node) != .number_literal) return null;
    const digits = tree.tokenSlice(tree.nodeMainToken(node));
    for (digits) |c| if (!std.ascii.isDigit(c)) return null;
    return std.fmt.parseInt(u64, digits, 10) catch null;
}

/// The text `text` is a slice of, and where in it the slice starts:
/// `s` and `i + 1` of `s[i + 1 .. i + 3]`, and of `s[i + 1 ..][0..2]`.
fn sliceStart(tree: *const Ast, text: Node.Index) ?struct { sliced: []const u8, place: Place } {
    var node = ints.unparen(tree, text);
    while (true) {
        const slice = tree.fullSlice(node) orelse return null;
        const place = placeOf(tree, slice.ast.start);
        const inner = ints.unparen(tree, slice.ast.sliced);
        // `s[i + 1 ..][0..2]`: two bytes from where the inner slice starts.
        if (place.base.len == 0 and place.offset == 0 and tree.fullSlice(inner) != null) {
            node = inner;
            continue;
        }
        return .{ .sliced = tree.getNodeSource(inner), .place = place };
    }
}

/// How many bytes `text` is when it is a slice between two places of the
/// same base: 2 for `s[i..][0..2]` and `s[i + 1 .. i + 3]`, 4 for
/// `text[0..4]`.
fn width(tree: *const Ast, text: Node.Index) ?u64 {
    const slice = tree.fullSlice(ints.unparen(tree, text)) orelse return null;
    const from = placeOf(tree, slice.ast.start);
    const to = placeOf(tree, slice.ast.end.unwrap() orelse return null);
    if (to.offset <= from.offset or !eqlNoSpace(from.base, to.base)) return null;
    return to.offset - from.offset;
}

/// Whether the function of `tests`, before the token `before`, passes
/// `sliced` and the character `char` to one call: a search for it
/// (`std.mem.findScalarPos(u8, s, i, '%')`).
fn found(tree: *const Ast, tests: *const Tests, before: Ast.TokenIndex, sliced: []const u8, char: []const u8) bool {
    for (tests.searches) |node| {
        if (tree.firstToken(node) >= before) return false;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node).?;
        var text = false;
        var searched = false;
        for (call.ast.params) |param| {
            if (eqlNoSpace(tree.getNodeSource(param), sliced)) text = true;
            if (tree.nodeTag(param) == .char_literal and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(param)), char)) searched = true;
        }
        if (text and searched) return true;
    }
    return false;
}

/// Whether `a` and `b` are the same leaving out spaces: `i+1` and `i + 1`.
fn eqlNoSpace(a: []const u8, b: []const u8) bool {
    return orderNoSpace(a, b) == .eq;
}

/// How `a` sorts against `b`, both without their spaces.
fn orderNoSpace(a: []const u8, b: []const u8) std.math.Order {
    var i: usize = 0;
    var j: usize = 0;
    while (true) {
        while (i < a.len and std.ascii.isWhitespace(a[i])) i += 1;
        while (j < b.len and std.ascii.isWhitespace(b[j])) j += 1;
        if (i == a.len or j == b.len) return std.math.order(@intFromBool(i < a.len), @intFromBool(j < b.len));
        if (a[i] != b[j]) return std.math.order(a[i], b[j]);
        i += 1;
        j += 1;
    }
}

/// Whether the function of `tests`, before the token `before`, checks a byte of the
/// text `text` is a slice of with `isHex` or `isDigit`
/// (`std.ascii.isHex(s[i + 1])`): an escape's digits checked one by one.
fn bytesChecked(tree: *const Ast, text: Node.Index, tests: *const Tests, before: Ast.TokenIndex) bool {
    const start = sliceStart(tree, text) orelse return false;
    for (tests.checks) |node| {
        if (tree.firstToken(node) >= before) return false;
        var buffer: [1]Node.Index = undefined;
        const call = tree.fullCall(&buffer, node) orelse continue;
        const name = syntax.lastName(tree, call.ast.fn_expr) orelse continue;
        if (!std.mem.eql(u8, name, "isHex") and !std.mem.eql(u8, name, "isDigit")) continue;
        for (call.ast.params) |param| {
            if (tree.nodeTag(param) != .array_access) continue;
            if (eqlNoSpace(tree.getNodeSource(tree.nodeData(param).node_and_node[0]), start.sliced)) return true;
        }
    }
    return false;
}

/// Whether `text` is a slice up to an end a function of the file found by
/// scanning digits, or a slice of a local that is one: `reference[2..]`
/// of `const reference = text[amp + 1 .. end];`, with `end` from
/// `referenceEnd(text, amp)`, a function that calls `isHex` or `isDigit`.
/// The digits are checked where the end is found.
fn endScanned(t: Types, text: Node.Index) bool {
    const tree = t.tree;
    const slice = tree.fullSlice(ints.unparen(tree, text)) orelse return false;
    if (scannedTo(t, slice)) return true;
    const inner = ints.unparen(tree, slice.ast.sliced);
    if (tree.nodeTag(inner) != .identifier) return false;
    const made = t.localInit(inner) orelse return false;
    return scannedTo(t, tree.fullSlice(ints.unparen(tree, made)) orelse return false);
}

/// Whether `slice` ends where a function of the file, passed the text it
/// slices, says, through a local, `try`, `catch` or `orelse`, and that
/// function calls `isDigit` or `isHex`, or compares with `'0'` or `'9'`.
fn scannedTo(t: Types, slice: Ast.full.Slice) bool {
    const tree = t.tree;
    var end = ints.unparen(tree, slice.ast.end.unwrap() orelse return false);
    if (tree.nodeTag(end) == .identifier) end = ints.unparen(tree, t.localInit(end) orelse return false);
    while (true) switch (tree.nodeTag(end)) {
        .@"try" => end = tree.nodeData(end).node,
        .@"catch", .@"orelse" => end = tree.nodeData(end).node_and_node[0],
        else => break,
    };
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, end) orelse return false;
    const fn_decl = (t.callee(call.ast.fn_expr) orelse return false)[0];
    const sliced = tree.getNodeSource(slice.ast.sliced);
    for (call.ast.params) |param| {
        if (eqlNoSpace(tree.getNodeSource(param), sliced)) return testsDigits(tree, tree.nodeData(fn_decl).node_and_node[1]);
    }
    return false;
}

/// Whether `base` is written `16`.
fn base16(tree: *const Ast, base: Node.Index) bool {
    const bare = ints.unparen(tree, base);
    return tree.nodeTag(bare) == .number_literal and std.mem.eql(u8, tree.tokenSlice(tree.nodeMainToken(bare)), "16");
}

/// Whether the call `call`, in `function`, reads `text` as `field`: for a
/// Content-Length, its text names the header, or holds a local made from
/// text that does; an `if` around it tests for the header; or the result
/// is stored in a name that says it, or the function is so named. A chunk
/// size has no header of its own, its text being a line of the body, so
/// the header its `if` tests for is Transfer-Encoding.
fn reads(arena: Allocator, t: Types, call: Node.Index, text: Node.Index, function: Node.Index, field: Named) Allocator.Error!bool {
    const tree = t.tree;
    if (field == .content_length and try namedThrough(arena, t, text, header(field))) return true;
    var buffer: [1]Node.Index = undefined;
    const proto = tree.fullFnProto(&buffer, tree.nodeData(function).node_and_node[0]).?;
    if (proto.name_token) |token| if (says(field, tree.tokenSlice(token))) return true;
    var child = call;
    var up = t.parents[@backingInt(call)].unwrap();
    while (up) |parent| : ({
        child = parent;
        up = t.parents[@backingInt(parent)].unwrap();
    }) {
        if (parent == function) return false;
        if (saidAround(tree, parent, child, field)) return true;
    }
    return false;
}

/// Whether `node` holds a string literal naming `name`, a header, or a
/// name of a local made from text that does: `v` of
/// `const v = r.header("Content-Length").?;`, or `cl` of
/// `head[at + cl.len .. end]` with `const cl = "Content-Length: ";`.
fn namedThrough(arena: Allocator, t: Types, node: Node.Index, name: []const u8) Allocator.Error!bool {
    const tree = t.tree;
    if (namesHeader(tree, node, name)) return true;
    var stack: std.ArrayList(Node.Index) = .empty;
    try stack.append(arena, node);
    while (stack.pop()) |n| {
        if (tree.nodeTag(n) == .identifier) {
            if (t.localInit(n)) |init| if (namesHeader(tree, init, name)) return true;
            continue;
        }
        try children.append(arena, tree, n, &stack);
    }
    return false;
}

/// The header whose name, in an `if` around a call, says what it reads.
fn header(field: Named) []const u8 {
    return switch (field) {
        .content_length => "content-length",
        .chunk_size => "transfer-encoding",
    };
}

/// Whether `parent`, around `child`, says `child` is `field`: an `if`
/// whose condition names its header, with `child` its `then` branch; a
/// `switch` prong that names it; or a name `child` is stored in.
fn saidAround(tree: *const Ast, parent: Node.Index, child: Node.Index, field: Named) bool {
    if (tree.fullIf(parent)) |full| {
        return child == full.ast.then_expr and namesHeader(tree, full.ast.cond_expr, header(field));
    }
    if (tree.fullSwitchCase(parent)) |case| {
        if (child != case.ast.target_expr) return false;
        for (case.ast.values) |value| {
            if (namesHeader(tree, value, header(field)) or says(field, tree.getNodeSource(value))) return true;
        }
        return false;
    }
    return says(field, storedIn(tree, parent, child) orelse return false);
}

/// The name a statement or field `parent` stores `child` in: `x` of
/// `x = child` or `a.x = child`, of `const x = child;`, or of `.x = child`
/// in a struct literal.
fn storedIn(tree: *const Ast, parent: Node.Index, child: Node.Index) ?[]const u8 {
    switch (tree.nodeTag(parent)) {
        .assign => {
            const lhs, const rhs = tree.nodeData(parent).node_and_node;
            if (rhs != child) return null;
            return syntax.lastName(tree, lhs);
        },
        .simple_var_decl, .local_var_decl, .aligned_var_decl, .global_var_decl => {
            const decl = tree.fullVarDecl(parent).?;
            if (decl.ast.init_node.unwrap() != child) return null;
            return tree.tokenSlice(decl.ast.mut_token + 1);
        },
        else => {},
    }
    // `.content_length = child` in a struct literal: the field's name is
    // two tokens before its value.
    const first = tree.firstToken(child);
    if (first >= 3 and tree.tokenTag(first - 1) == .equal and tree.tokenTag(first - 2) == .identifier and tree.tokenTag(first - 3) == .period) {
        return tree.tokenSlice(first - 2);
    }
    return null;
}

/// Whether `name`, in any case and with `_` left out, says `field`:
/// `content_length` and `contentLength` a Content-Length; `chunk_size`,
/// `chunkLen` and `chunkedLength` a chunk size.
fn says(field: Named, name: []const u8) bool {
    var squeezed: [64]u8 = undefined;
    var len: usize = 0;
    for (name) |c| {
        if (c == '_') continue;
        if (len == squeezed.len) return false;
        squeezed[len] = std.ascii.toLower(c);
        len += 1;
    }
    const words: []const []const u8 = switch (field) {
        .content_length => &.{"contentlength"},
        .chunk_size => &.{ "chunksize", "chunklen", "chunkedsize", "chunkedlen" },
    };
    for (words) |word| if (std.mem.find(u8, squeezed[0..len], word) != null) return true;
    return false;
}

/// Whether `node` holds a string literal naming the header `name`, in any
/// case, alone or as a head writes it: `"content-length"`,
/// `"Content-Length: "`, `"\r\nContent-Length:"`.
fn namesHeader(tree: *const Ast, node: Node.Index, name: []const u8) bool {
    for (tree.firstToken(node)..tree.lastToken(node) + 1) |token| {
        if (tree.tokenTag(@intCast(token)) != .string_literal) continue;
        if (headerLiteral(tree.tokenSlice(@intCast(token)), name)) return true;
    }
    return false;
}

/// Whether `literal`, a string literal's source, is the header `name` in
/// any case, after a line break (`\r\n` or `\n`) or nothing, and before a
/// colon and spaces, a colon, or nothing.
fn headerLiteral(literal: []const u8, name: []const u8) bool {
    if (literal.len < 2) return false;
    var inner = literal[1 .. literal.len - 1];
    for ([_][]const u8{ "\\r\\n", "\\n" }) |line_break| {
        if (std.mem.startsWith(u8, inner, line_break)) {
            inner = inner[line_break.len..];
            break;
        }
    }
    if (inner.len < name.len or !std.ascii.eqlIgnoreCase(inner[0..name.len], name)) return false;
    const rest = inner[name.len..];
    if (rest.len == 0) return true;
    return rest[0] == ':' and std.mem.trimEnd(u8, rest[1..], " ").len == 0;
}

/// Whether the function of `tests`, before the token `before`, checks that `text` (its
/// source) is digits: a `for` over it whose body calls `isDigit` or
/// `isHex`, or compares with `'0'` or `'9'`, or a call with it as an
/// argument whose name says digits or hex or that is also passed a set of
/// digits.
fn checked(tree: *const Ast, text: []const u8, tests: *const Tests, before: Ast.TokenIndex) bool {
    for (tests.checks) |node| {
        if (tree.firstToken(node) >= before) return false;
        if (checksDigits(tree, node, text)) return true;
    }
    return false;
}

/// Whether `node`, one of `Tests.checks`, checks that `text` (its source)
/// is digits: a loop over it, or over its indexes, or a call with it as an
/// argument.
fn checksDigits(tree: *const Ast, node: Node.Index, text: []const u8) bool {
    if (tree.fullFor(node)) |loop| {
        for (loop.ast.inputs) |input| if (walks(tree, input, loop.ast.then_expr, text)) return true;
        return false;
    }
    if (tree.fullWhile(node)) |loop| return walks(tree, loop.ast.cond_expr, loop.ast.then_expr, text);
    var buffer: [1]Node.Index = undefined;
    const call = tree.fullCall(&buffer, node) orelse return false;
    for (call.ast.params) |param| if (std.mem.eql(u8, tree.getNodeSource(param), text)) return true;
    return false;
}

/// Whether the name of what `call` calls says digits or hex (`isDigit`,
/// `allDigits`), or it is passed a set of digits (`"0123456789"`,
/// `"0123456789abcdefABCDEF"`).
fn saysDigits(tree: *const Ast, call: Ast.full.Call) bool {
    if (syntax.lastName(tree, call.ast.fn_expr)) |name| if (saysDigit(name)) return true;
    for (call.ast.params) |param| {
        if (tree.nodeTag(param) == .string_literal and digitSet(tree.getNodeSource(param))) return true;
    }
    return false;
}

/// Whether a loop over `input`, or while it holds, reads each byte of
/// `text` in `body`, which tests for a digit: `input` is `text` itself, or goes up to
/// its length, and `body` reads `text` by index (#472).
fn walks(tree: *const Ast, input: Node.Index, body: Node.Index, text: []const u8) bool {
    if (std.mem.eql(u8, tree.getNodeSource(input), text)) return true;
    return endsAt(tree, input, text) and indexes(tree, body, text);
}

/// Whether `node`, the range or the condition of a loop, goes up to the
/// length of `text`: `0..v.len`, `i < v.len`.
fn endsAt(tree: *const Ast, node: Node.Index, text: []const u8) bool {
    const end = switch (tree.nodeTag(node)) {
        .for_range => tree.nodeData(node).node_and_opt_node[1].unwrap() orelse return false,
        .less_than, .bang_equal => tree.nodeData(node).node_and_node[1],
        else => return false,
    };
    if (tree.nodeTag(end) != .field_access) return false;
    const of, const field = tree.nodeData(end).node_and_token;
    return std.mem.eql(u8, tree.tokenSlice(field), "len") and std.mem.eql(u8, tree.getNodeSource(of), text);
}

/// Whether `node` reads a byte of `text`: `v[i]`.
fn indexes(tree: *const Ast, node: Node.Index, text: []const u8) bool {
    const source = tree.getNodeSource(node);
    var at: usize = 0;
    while (std.mem.findPos(u8, source, at, text)) |found_at| : (at = found_at + 1) {
        const other = found_at > 0 and (std.ascii.isAlphanumeric(source[found_at - 1]) or source[found_at - 1] == '_' or source[found_at - 1] == '.');
        if (!other and std.mem.startsWith(u8, source[found_at + text.len ..], "[")) return true;
    }
    return false;
}

/// Whether `node` calls `isDigit` or `isHex`, or compares with `'0'` or
/// `'9'`.
fn testsDigits(tree: *const Ast, node: Node.Index) bool {
    for (tree.firstToken(node)..tree.lastToken(node) + 1) |token| {
        const s = tree.tokenSlice(@intCast(token));
        for ([_][]const u8{ "isDigit", "isHex", "'0'", "'9'" }) |word| if (std.mem.eql(u8, s, word)) return true;
    }
    return false;
}

/// Whether `name`, in any case, says digits or hex: `allDigits`, `isHex`.
fn saysDigit(name: []const u8) bool {
    var lower: [64]u8 = undefined;
    if (name.len > lower.len) return false;
    const low = std.ascii.lowerString(&lower, name);
    return std.mem.find(u8, low, "digit") != null or std.mem.find(u8, low, "hex") != null;
}

/// Whether `literal`, a string literal's source, is a set of digits: every
/// decimal digit, and nothing but hex digits (`"0123456789"`,
/// `"0123456789abcdefABCDEF"`).
fn digitSet(literal: []const u8) bool {
    if (literal.len < 2) return false;
    var seen: u10 = 0;
    for (literal[1 .. literal.len - 1]) |c| {
        if (!std.ascii.isHex(c)) return false;
        if (std.ascii.isDigit(c)) seen |= @as(u10, 1) << @intCast(c - '0');
    }
    return seen == std.math.maxInt(u10);
}

/// Runs the rule over `source` and compares one line per finding,
/// `line:col callee(text)`, in source order.
fn expectLenient(source: [:0]const u8, expected: []const u8) !void {
    const gpa = std.testing.allocator;
    var tree = try Ast.parse(gpa, source, .{});
    defer tree.deinit(gpa);
    try std.testing.expectEqual(0, tree.errors.len);
    var arena_state: std.heap.ArenaAllocator = .init(gpa);
    defer arena_state.deinit();
    var findings: std.ArrayList(Finding) = .empty;
    try check(arena_state.allocator(), try .init(arena_state.allocator(), &tree), &findings);
    var out: std.Io.Writer.Allocating = .init(gpa);
    defer out.deinit();
    for (findings.items) |finding| {
        const loc = report.location(source, finding.offset);
        const l = finding.detail.lenient;
        try out.writer.print("{d}:{d} {s}({s})\n", .{ loc.line + 1, loc.column + 1, l.callee, l.text });
    }
    try expect.findings(@src(), expected, out.written());
}

test "a Content-Length read with parseInt and no digits check (#312)" {
    try expectLenient(
        \\pub fn contentLength(value: []const u8) ?u64 { return std.fmt.parseInt(u64, value, 10) catch null; }
        \\fn header(h: *Head, name: []const u8, value: []const u8) !void {
        \\    if (std.ascii.eqlIgnoreCase(name, "content-type")) {
        \\        h.content_type = value;
        \\    } else if (std.ascii.eqlIgnoreCase(name, "content-length")) {
        \\        h.length = std.fmt.parseInt(u64, value, 10) catch return error.Invalid;
        \\    }
        \\}
        \\fn asked(r: Response) !usize { return std.fmt.parseUnsigned(usize, r.header("Content-Length") orelse return 0, 10); }
        \\fn local(r: Response) !usize { const v = r.header("CONTENT-LENGTH").?; return parseInt(usize, v, 10); }
        \\fn stored(t: []const u8) !Head { return .{ .content_length = try std.fmt.parseInt(u64, t, 10) }; }
        \\fn assigned(h: *Head, t: []const u8) !void { h.contentLength = try std.fmt.parseInt(u64, t, 10); }
        \\fn declared(t: []const u8) !u64 { const content_length = try std.fmt.parseInt(u64, t, 10); return content_length; }
        \\fn prong(f: Field, t: []const u8) !u64 { return switch (f) { .content_length => try std.fmt.parseInt(u64, t, 10), else => 0 }; }
    ,
        \\1:55 std.fmt.parseInt(value)
        \\6:20 std.fmt.parseInt(value)
        \\9:39 std.fmt.parseUnsigned(r.header("Content-Length") orelse return 0)
        \\10:79 parseInt(v)
        \\11:66 std.fmt.parseInt(t)
        \\12:68 std.fmt.parseInt(t)
        \\13:62 std.fmt.parseInt(t)
        \\14:85 std.fmt.parseInt(t)
        \\
    );
}

test "not a lenient Content-Length: digits checked first, another header, the else branch, a test" {
    try expectLenient(
        \\fn loop(v: []const u8) !u64 { for (v) |c| if (!std.ascii.isDigit(c)) return error.Invalid; return std.fmt.parseInt(u64, v, 10); }
        \\fn range(v: []const u8) !u64 { for (v) |c| if (c < '0' or c > '9') return error.Invalid; return contentLength(v); }
        \\fn indexed(v: []const u8) !u64 { for (0..v.len) |i| if (!std.ascii.isDigit(v[i])) return error.Invalid; return std.fmt.parseInt(u64, v, 10); }
        \\fn counted(v: []const u8) !u64 { var i: usize = 0; while (i < v.len) : (i += 1) if (!std.ascii.isDigit(v[i])) return error.Invalid; return std.fmt.parseInt(u64, v, 10); }
        \\fn contentLength(v: []const u8) !u64 { if (std.mem.findNone(u8, v, "0123456789") != null) return error.Invalid; return std.fmt.parseInt(u64, v, 10); }
        \\fn parseContentLength(v: []const u8) !u64 { if (!allDigits(v)) return error.Invalid; return std.fmt.parseInt(u64, v, 10); }
        \\fn other(r: Response) !u32 { return std.fmt.parseInt(u32, r.header("Max-Forwards") orelse "0", 10); }
        \\fn elsewise(name: []const u8, v: []const u8) !u64 { if (std.ascii.eqlIgnoreCase(name, "content-length")) return 0 else return std.fmt.parseInt(u64, v, 10); }
        \\fn after(v: []const u8) !u64 { const content_length = try std.fmt.parseInt(u64, v, 10); for (v) |c| if (!std.ascii.isDigit(c)) return error.Invalid; return content_length; }
        \\fn otherText(name: []const u8, v: []const u8, w: []const u8) !u64 { if (std.ascii.eqlIgnoreCase(name, "content-length")) { for (w) |c| _ = c; return std.fmt.parseInt(u64, v, 10); } return 0; }
        \\fn otherLoop(v: []const u8, w: []const u8) !u64 { for (w) |c| if (!std.ascii.isDigit(c)) return error.Invalid; const content_length = try std.fmt.parseInt(u64, v, 10); return content_length; }
        \\fn otherHelper(v: []const u8, w: []const u8) !u64 { if (!allDigits(w)) return error.Invalid; const content_length = try std.fmt.parseInt(u64, v, 10); return content_length; }
        \\test "a test's" { _ = try std.fmt.parseInt(u64, r.header("content-length").?, 10); }
    ,
        \\9:59 std.fmt.parseInt(v)
        \\10:150 std.fmt.parseInt(v)
        \\11:139 std.fmt.parseInt(v)
        \\12:121 std.fmt.parseInt(v)
        \\
    );
}

test "a chunk size read in base 16, and a Content-Length sliced where its name was found (#332)" {
    try expectLenient(
        \\pub fn chunkSize(body: []const u8) !usize { const end = std.mem.findScalar(u8, body, '\r') orelse return error.Incomplete; return std.fmt.parseInt(usize, body[0..end], 16); }
        \\fn chunkedLength(line: []const u8) !usize { return std.fmt.parseInt(usize, line, 16); }
        \\fn te(res: Response, line: []const u8) !usize { if (res.header("transfer-encoding")) |_| { return std.fmt.parseInt(usize, line, 16); } return 0; }
        \\fn stored(line: []const u8) !usize { const chunk_size = try std.fmt.parseInt(usize, line, 16); return chunk_size; }
        \\pub fn bodyLength(head: []const u8) !?usize { const cl = "Content-Length: "; const at = std.mem.find(u8, head, cl) orelse return null; return try std.fmt.parseInt(usize, head[at + cl.len ..], 10); }
        \\fn prefixed(line: []const u8) !u64 { if (std.ascii.startsWithIgnoreCase(line, "content-length:")) return std.fmt.parseInt(u64, std.mem.trim(u8, line[15..], " "), 10); return 0; }
        \\fn crlf(head: []const u8) !u64 { const at = std.mem.find(u8, head, "\r\nContent-Length: ").?; return std.fmt.parseInt(u64, head[at + "\r\nContent-Length: ".len ..], 10); }
        \\fn nested(v: []const u8) !u64 { const value = std.mem.trim(u8, header("Content-Length").?, " "); return std.fmt.parseInt(u64, std.mem.trim(u8, value, "\t"), 10); }
    ,
        \\1:131 std.fmt.parseInt(body[0..end])
        \\2:52 std.fmt.parseInt(line)
        \\3:99 std.fmt.parseInt(line)
        \\4:61 std.fmt.parseInt(line)
        \\5:147 std.fmt.parseInt(head[at + cl.len ..])
        \\6:106 std.fmt.parseInt(std.mem.trim(u8, line[15..], " "))
        \\7:102 std.fmt.parseInt(head[at + "\r\nContent-Length: ".len ..])
        \\8:105 std.fmt.parseInt(std.mem.trim(u8, value, "\t"))
        \\
    );
}

test "not a lenient chunk size: base 10, the else branch, hex checked first, another header" {
    try expectLenient(
        \\fn decimal(line: []const u8) !usize { const chunk_size = try std.fmt.parseInt(usize, line, 10); return chunk_size; }
        \\fn elsewise(res: Response, line: []const u8) !usize { if (res.header("transfer-encoding")) |_| return 0 else return std.fmt.parseInt(usize, line, 16); }
        \\fn chunkSize(line: []const u8) !usize { for (line) |c| if (!std.ascii.isHex(c)) return error.Invalid; return std.fmt.parseInt(usize, line, 16); }
        \\fn chunkLen(line: []const u8) !usize { if (std.mem.findNone(u8, line, "0123456789abcdefABCDEF") != null) return error.Invalid; return std.fmt.parseInt(usize, line, 16); }
        \\fn chunkedSize(line: []const u8) !usize { if (!allHex(line)) return error.Invalid; return std.fmt.parseInt(usize, line, 16); }
        \\fn notASet(line: []const u8) !u64 { if (std.mem.findNone(u8, line, "0123456789+") != null) return error.Invalid; const content_length = try std.fmt.parseInt(u64, line, 10); return content_length; }
        \\fn otherHeader(head: []const u8) !u64 { const h = "Content-Type: "; const at = std.mem.find(u8, head, h).?; return std.fmt.parseInt(u64, head[at + h.len ..], 10); }
        \\fn longerName(line: []const u8) !u64 { if (std.mem.startsWith(u8, line, "content-length-range:")) return std.fmt.parseInt(u64, line[21..], 10); return 0; }
        \\fn written(w: *Writer, n: u64) !u64 { const line = "Content-Length: {d}\r\n"; try w.print(line, .{n}); return std.fmt.parseInt(u64, w.buffered(), 10); }
        \\fn partSet(line: []const u8) !u64 { if (std.mem.findNone(u8, line, "0123") != null) return error.Invalid; const content_length = try std.fmt.parseInt(u64, line, 10); return content_length; }
    ,
        \\6:141 std.fmt.parseInt(line)
        \\10:134 std.fmt.parseInt(line)
        \\
    );
}

test "a percent-escape or a character reference read with parseInt (#333)" {
    try expectLenient(
        \\fn decode(s: []const u8, out: *List) !void { var i: usize = 0; while (i < s.len) : (i += 1) { if (s[i] != '%') continue; try out.append(try std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16)); i += 2; } }
        \\fn form(text: []const u8, out: []u8, i: usize) !void { if (text[i] == '%') out[0] = try std.fmt.parseInt(u8, text[i + 1 ..][0..2], 16); }
        \\fn backwards(m: []const u8) u8 { if (m[0] == '%') return std.fmt.parseInt(u8, m[1..], 16) catch 0; return m[0]; }
        \\fn spaced(raw: []const u8, at: usize) ?u8 { if (raw[at] == '%') return std.fmt.parseInt(u8, raw[at+1..at+3], 16) catch null; return null; }
        \\fn charRef(name: []const u8) ?u8 { if (name[0] != '#' or name[1] == 'x') return null; return std.fmt.parseInt(u8, name[1..], 10) catch null; }
        \\fn upper(name: []const u8) ?u21 { if (name[0] == '#' and name[1] == 'X') return std.fmt.parseInt(u21, name[2..], 16) catch null; return null; }
        \\fn viaLocal(name: []const u8) ?u21 { if (name.len < 2 or name[0] != '#') return null; const hex = name[1] == 'x'; return (if (hex) std.fmt.parseInt(u21, name[2..], 16) else std.fmt.parseInt(u21, name[1..], 10)) catch null; }
        \\fn elseBranch(s: []const u8, i: usize) u8 { return if (s[i] != '%') s[i] else std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch 0; }
        \\fn endFound(text: []const u8, amp: usize) ?u21 { const end = std.mem.findScalarPos(u8, text, amp, ';') orelse return null; const name = text[amp + 1 .. end]; if (name[0] != '#' or name[1] == 'x') return null; return std.fmt.parseInt(u21, name[1..], 10) catch null; }
        \\fn notScanned(text: []const u8, amp: usize) ?u21 { const end = semicolon(text, amp) orelse return null; const name = text[amp + 1 .. end]; if (name[0] != '#' or name[1] == 'x') return null; return std.fmt.parseInt(u21, name[1..], 10) catch null; }
        \\fn semicolon(text: []const u8, amp: usize) ?usize { return std.mem.findScalarPos(u8, text, amp, ';'); }
        \\fn otherText(text: []const u8, other: []const u8, amp: usize) ?u21 { const end = referenceEnd(other, amp) orelse return null; const name = text[amp + 1 .. end]; if (name[0] != '#' or name[1] == 'x') return null; return std.fmt.parseInt(u21, name[1..], 10) catch null; }
        \\fn referenceEnd(text: []const u8, amp: usize) ?usize { var at = amp + 2; while (at < text.len and std.ascii.isDigit(text[at])) at += 1; return at; }
        \\fn searched(s: []const u8, w: *Writer) !void { var index: usize = 0; while (std.mem.findScalarPos(u8, s, index, '%')) |p| { index = p + 1; const c = std.fmt.parseInt(u8, s[index..][0..2], 16) catch continue; try w.writeByte(c); } }
        \\fn searchedEnd(s: []const u8, at: usize) !u8 { const p = std.mem.findScalarPos(u8, s, at, '%') orelse return 0; return std.fmt.parseInt(u8, s[p + 1 .. p + 3], 16); }
    ,
        \\1:141 std.fmt.parseInt(s[i + 1 .. i + 3])
        \\2:89 std.fmt.parseInt(text[i + 1 ..][0..2])
        \\3:58 std.fmt.parseInt(m[1..])
        \\4:72 std.fmt.parseInt(raw[at+1..at+3])
        \\5:94 std.fmt.parseInt(name[1..])
        \\6:81 std.fmt.parseInt(name[2..])
        \\7:132 std.fmt.parseInt(name[2..])
        \\7:174 std.fmt.parseInt(name[1..])
        \\8:79 std.fmt.parseInt(s[i + 1 .. i + 3])
        \\9:217 std.fmt.parseInt(name[1..])
        \\10:198 std.fmt.parseInt(name[1..])
        \\12:220 std.fmt.parseInt(name[1..])
        \\14:150 std.fmt.parseInt(s[index..][0..2])
        \\15:120 std.fmt.parseInt(s[p + 1 .. p + 3])
        \\
    );
}

test "not a lenient escape: checked digits, another marker or place, a number's prefix, a color" {
    try expectLenient(
        \\fn checked(s: []const u8, i: usize) ?u8 { if (s[i] == '%' and std.ascii.isHex(s[i + 1]) and std.ascii.isHex(s[i + 2])) return std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch unreachable; return null; }
        \\fn amp(s: []const u8, i: usize) ?u8 { if (s[i] == '&') return std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch null; return null; }
        \\fn farther(s: []const u8, i: usize) ?u8 { if (s[i] == '%') return std.fmt.parseInt(u8, s[i + 2 .. i + 4], 16) catch null; return null; }
        \\fn prefix(s: []const u8) ?u32 { if (s[1] == 'x') return std.fmt.parseInt(u32, s[2..], 16) catch null; return null; }
        \\fn color(s: []const u8) ?u24 { if (s[0] == '#') return std.fmt.parseInt(u24, s[1..], 16) catch null; return null; }
        \\fn decimal(s: []const u8, i: usize) ?u8 { if (s[i] == '%') return std.fmt.parseInt(u8, s[i + 1 .. i + 3], 10) catch null; return null; }
        \\fn after(s: []const u8, i: usize) ?u8 { const b = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch return null; if (s[i] != '%') return null; return b; }
        \\fn otherText(s: []const u8, t: []const u8, i: usize) ?u8 { if (t[i] == '%') return std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch null; return null; }
        \\fn hexChecked(name: []const u8) ?u21 { if (name[0] != '#' or name[1] != 'x') return null; for (name[2..]) |c| if (!std.ascii.isHex(c)) return null; return std.fmt.parseInt(u21, name[2..], 16) catch null; }
        \\fn otherChecked(s: []const u8, t: []const u8, i: usize) ?u8 { if (s[i] == '%' and std.ascii.isHex(t[i + 1])) return std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch null; return null; }
        \\fn decimalAlone(name: []const u8) ?u8 { if (name[0] != '#') return null; return std.fmt.parseInt(u8, name[1..], 10) catch null; }
        \\fn id(s: []const u8, w: usize, end: usize) ?u64 { if (s[w] == '#') return std.fmt.parseInt(u64, s[w + 1 .. end], 10) catch null; return null; }
        \\fn sibling(s: []const u8, w: usize, end: usize) ?u64 { if (s[w] == '%') return null; return std.fmt.parseInt(u8, s[w + 1 .. end], 16) catch null; }
        \\fn unsigned(s: []const u8, i: usize) ?u8 { if (s[i] == '%') return std.fmt.parseUnsigned(u8, s[i + 1 .. i + 3], 16) catch null; return null; }
        \\fn thenNotEqual(s: []const u8, i: usize) ?u8 { if (s[i] != '%') return std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch null; return null; }
        \\fn elseEqual(s: []const u8, i: usize) u8 { return if (s[i] == '%') 0 else std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch 0; }
        \\fn scanned(text: []const u8, amp: usize) ?u21 { const end = referenceEnd(text, amp) orelse return null; const name = text[amp + 1 .. end]; if (name[0] != '#' or name[1] == 'x') return null; return std.fmt.parseInt(u21, name[1..], 10) catch null; }
        \\fn scannedInline(s: []const u8, w: usize) !u64 { if (s[w] != '#' or s[w + 1] == 'x') return 0; return std.fmt.parseInt(u64, s[w + 1 .. try digitsEnd(s, w + 1)], 10); }
        \\fn referenceEnd(text: []const u8, amp: usize) ?usize { var at = amp + 2; while (at < text.len and std.ascii.isDigit(text[at])) at += 1; return at; }
        \\fn digitsEnd(s: []const u8, from: usize) !usize { var at = from; while (at < s.len and s[at] >= '0' and s[at] <= '9') at += 1; return at; }
        \\fn searchedLonger(s: []const u8, at: usize) !u16 { const p = std.mem.findScalarPos(u8, s, at, '%') orelse return 0; return std.fmt.parseInt(u16, s[p + 1 .. p + 5], 16); }
        \\fn searchedOther(s: []const u8, t: []const u8, at: usize) !u8 { const p = std.mem.findScalarPos(u8, t, at, '%') orelse return 0; return std.fmt.parseInt(u8, s[p + 1 .. p + 3], 16); }
        \\fn searchedAmp(s: []const u8, at: usize) !u8 { const p = std.mem.findScalarPos(u8, s, at, '&') orelse return 0; return std.fmt.parseInt(u8, s[p + 1 .. p + 3], 16); }
        \\fn otherWay(s: []const u8, i: usize) u8 { if (s[i] == '+') return std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch 0; return if (s[i] == '%') 1 else 2; }
        \\fn otherTextWay(s: []const u8, t: []const u8, i: usize) u8 { if (t[i] == '%') return std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch 0; return if (s[i] == '%') 1 else 2; }
        \\fn otherPlaceWay(s: []const u8, i: usize) u8 { if (s[i + 1] == '%') return std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch 0; return if (s[i] == '%') 1 else 2; }
        \\fn xAfter(s: []const u8) u8 { if (s[0] != '#') return 0; const n = std.fmt.parseInt(u8, s[1..], 10) catch 0; return if (s[1] == 'x') 0 else n; }
        \\fn searchedUnsigned(s: []const u8, at: usize) !u8 { const p = std.mem.findScalarPos(u8, s, at, '%') orelse return 0; return std.fmt.parseUnsigned(u8, s[p + 1 .. p + 3], 16); }
    ,
        \\10:117 std.fmt.parseInt(s[i + 1 .. i + 3])
        \\
    );
}

test "a field of a date or a time read with parseInt (#362)" {
    try expectLenient(
        \\fn stamp(text: []const u8) ?i64 { if (text.len < 19 or text[4] != '-' or text[7] != '-' or text[10] != 'T' or text[13] != ':' or text[16] != ':') return null; const year = std.fmt.parseInt(i64, text[0..4], 10) catch return null; const second = std.fmt.parseInt(i64, text[17..19], 10) catch return null; return year + second; }
        \\fn hours(s: []const u8) ?u8 { if (s[2] == ':') return std.fmt.parseInt(u8, s[0..2], 10) catch null; return null; }
        \\fn minutes(s: []const u8) ?u8 { if (s[2] == ':') return std.fmt.parseInt(u8, s[3..5], 10) catch null; return null; }
        \\fn lower(s: []const u8) ?u8 { if (s[10] != 't') return null; return std.fmt.parseInt(u8, s[11..13], 10) catch null; }
        \\fn offset(s: []const u8, i: usize) ?u8 { if (s[i] != '-') return null; return std.fmt.parseInt(u8, s[i + 1 .. i + 3], 10) catch null; }
        \\fn sub(s: []const u8) ?u8 { if (s[7] != '-') return null; return std.fmt.parseInt(u8, s[8..][0..2], 10) catch null; }
        \\fn unsignedYear(s: []const u8) ?u16 { if (s[4] != '-') return null; return std.fmt.parseUnsigned(u16, s[0..4], 10) catch null; }
        \\fn yearLast(s: []const u8) ?u16 { if (s[5] != '-') return null; return std.fmt.parseInt(u16, s[6..10], 10) catch null; }
        \\fn otherWhole(s: []const u8, t: []const u8) ?u8 { if (s[4] != '-') return null; const m = std.fmt.parseInt(u8, s[5..7], 10) catch return null; for (t) |c| if (!std.ascii.isDigit(c)) return null; return m; }
        \\fn elsewhere(text: []const u8) ?u8 { if (text[4] != '-') return null; return std.fmt.parseInt(u8, text[5..7], 10) catch null; }
        \\fn digitsOnly(text: []const u8) bool { for (text) |c| if (!std.ascii.isDigit(c)) return false; return true; }
        \\fn yearOnly(text: []const u8) ?u8 { if (text[4] != '-') return null; for (text[0..4]) |c| if (!std.ascii.isDigit(c)) return null; return std.fmt.parseInt(u8, text[5..7], 10) catch null; }
        \\fn dayOnly(text: []const u8) ?u8 { if (text[4] != '-') return null; for (text[8..10]) |c| if (!std.ascii.isDigit(c)) return null; return std.fmt.parseInt(u8, text[5..7], 10) catch null; }
        \\fn otherSlice(s: []const u8, t: []const u8) ?u8 { if (s[4] != '-') return null; for (t[0..10]) |c| if (!std.ascii.isDigit(c)) return null; return std.fmt.parseInt(u8, s[5..7], 10) catch null; }
        \\fn loopOnly(text: []const u8) ?u8 { if (text[4] != '-') return null; var sum: u32 = 0; for (text[0..10]) |c| sum += c; _ = sum; return std.fmt.parseInt(u8, text[5..7], 10) catch null; }
        \\fn backwards(s: []const u8) ?u8 { if (s[10] != 'T' or s[7] != '-' or s[4] != '-') return null; return std.fmt.parseInt(u8, s[5..7], 10) catch null; }
    ,
        \\1:173 std.fmt.parseInt(text[0..4])
        \\1:245 std.fmt.parseInt(text[17..19])
        \\2:55 std.fmt.parseInt(s[0..2])
        \\3:57 std.fmt.parseInt(s[3..5])
        \\4:69 std.fmt.parseInt(s[11..13])
        \\5:79 std.fmt.parseInt(s[i + 1 .. i + 3])
        \\6:66 std.fmt.parseInt(s[8..][0..2])
        \\7:76 std.fmt.parseUnsigned(s[0..4])
        \\8:72 std.fmt.parseInt(s[6..10])
        \\9:91 std.fmt.parseInt(s[5..7])
        \\10:78 std.fmt.parseInt(text[5..7])
        \\12:138 std.fmt.parseInt(text[5..7])
        \\13:138 std.fmt.parseInt(text[5..7])
        \\14:147 std.fmt.parseInt(s[5..7])
        \\15:136 std.fmt.parseInt(text[5..7])
        \\16:103 std.fmt.parseInt(s[5..7])
        \\
    );
}

test "a slice from a place near 2^64, which only hostile code writes (#460)" {
    try expectLenient(
        \\fn two(s: []const u8) !u8 { return std.fmt.parseInt(u8, s[18446744073709551615..][0..2], 10); }
        \\fn four(s: []const u8) !u16 { return std.fmt.parseInt(u16, s[18446744073709551614..][0..4], 10); }
        \\fn tested(s: []const u8) !u16 { if (s[18446744073709551613] != '-') return error.Bad; return std.fmt.parseInt(u16, s[18446744073709551614..][0..4], 10); }
    , "3:94 std.fmt.parseInt(s[18446744073709551614..][0..4])\n");
}

test "not a lenient date or time: checked, another width, separator or base, tested after, two bytes unsigned" {
    try expectLenient(
        \\fn whole(text: []const u8) bool { if (text.len != 10 or text[4] != '-' or text[7] != '-') return false; const year = std.fmt.parseUnsigned(u16, text[0..4], 10) catch return false; for (text, 0..) |c, i| if (i != 4 and i != 7 and !std.ascii.isDigit(c)) return false; return year > 0; }
        \\fn field(text: []const u8) ?i64 { if (text[4] != '-') return null; for (text[0..4]) |c| if (!std.ascii.isDigit(c)) return null; return std.fmt.parseInt(i64, text[0..4], 10) catch null; }
        \\fn sliceWhole(text: []const u8) ?u8 { if (text[4] != '-') return null; for (text[0..10], 0..) |c, i| if (i != 4 and i != 7 and !std.ascii.isDigit(c)) return null; return std.fmt.parseInt(u8, text[5..7], 10) catch null; }
        \\fn toLen(text: []const u8, n: usize) ?u8 { if (text[4] != '-') return null; const m = std.fmt.parseInt(u8, text[5..7], 10) catch return null; for (text[0..n], 0..) |c, i| if (i != 4 and !std.ascii.isDigit(c)) return null; return m; }
        \\fn bytes(text: []const u8) ?i64 { if (text[4] != '-' or !std.ascii.isDigit(text[5]) or !std.ascii.isDigit(text[6])) return null; return std.fmt.parseInt(i64, text[5..7], 10) catch null; }
        \\fn runName(name: []const u8) ?i64 { if (name[13] != '-') return null; return std.fmt.parseInt(i64, name[0..13], 10) catch null; }
        \\fn count(name: []const u8) ?u16 { if (name[13] != '-') return null; return std.fmt.parseInt(u16, name[14..19], 10) catch null; }
        \\fn bcrypt(hash: []const u8) ?u8 { if (hash[3] != '$') return null; return std.fmt.parseInt(u8, hash[4..6], 10) catch null; }
        \\fn colon(s: []const u8) ?u16 { if (s[4] != ':') return null; return std.fmt.parseInt(u16, s[0..4], 10) catch null; }
        \\fn mac(s: []const u8) ?u8 { if (s[2] != ':') return null; return std.fmt.parseInt(u8, s[0..2], 16) catch null; }
        \\fn month(s: []const u8) ?u8 { if (s[4] != '-') return null; return std.fmt.parseUnsigned(u8, s[5..7], 10) catch null; }
        \\fn after(s: []const u8) ?i64 { const y = std.fmt.parseInt(i64, s[0..4], 10) catch return null; if (s[4] != '-') return null; return y; }
        \\fn farther(s: []const u8) ?u8 { if (s[3] != '-') return null; return std.fmt.parseInt(u8, s[5..7], 10) catch null; }
        \\fn otherText(s: []const u8, t: []const u8) ?u8 { if (t[4] != '-') return null; return std.fmt.parseInt(u8, s[5..7], 10) catch null; }
        \\fn bounds(s: []const u8, a: usize, b: usize) ?u8 { if (s[a + 4] != '-') return null; return std.fmt.parseInt(u8, s[a + 5 .. b + 7], 10) catch null; }
        \\test "a test's" { if (s[4] != '-') return; _ = try std.fmt.parseInt(u8, s[5..7], 10); }
    ,
        \\
    );
}

test "a field of a time split on ':' read with parseInt (#389)" {
    try expectLenient(
        \\fn clock(t: *Time, text: []const u8) bool { var fields = std.mem.splitScalar(u8, text, ':'); t.hour = std.fmt.parseInt(u8, fields.next().?, 10) catch return false; t.minute = std.fmt.parseInt(u8, fields.next() orelse return false, 10) catch return false; if (fields.next()) |s| t.second = std.fmt.parseInt(u8, s, 10) catch return false; return true; }
        \\fn read(t: *Time, text: []const u8) !void { var it = std.mem.splitScalar(u8, text, ':'); t.hour = try std.fmt.parseInt(u8, it.first(), 10); t.second = try std.fmt.parseInt(u8, it.next().?, 10); }
        \\fn point(s: []const u8) !i64 { var hms = std.mem.tokenizeScalar(u8, s, ':'); var total: i64 = 0; for ([_]i64{ 3600, 60, 1 }) |unit| total += unit * try std.fmt.parseInt(i64, hms.next() orelse return error.Bad, 10); return total; }
        \\fn split(time_text: []const u8) !u8 { var it = std.mem.splitSequence(u8, time_text, ":"); return std.fmt.parseInt(u8, it.next().?, 10); }
        \\fn local(s: []const u8) !u8 { var it = std.mem.splitAny(u8, s, ":"); const hours = it.next().?; return std.fmt.parseInt(u8, hours, 10); }
        \\fn timeOfDay(s: []const u8, out: []u8) !void { var it = std.mem.tokenizeAny(u8, s, ":"); var i: usize = 0; while (it.next()) |part| : (i += 1) out[i] = try std.fmt.parseInt(u8, part, 10); }
        \\fn parseHMS(s: []const u8) !u32 { var it = std.mem.tokenizeSequence(u8, s, ":"); return try std.fmt.parseUnsigned(u32, it.next().?, 10) * 60; }
        \\fn stamp(s: []const u8) !Stamp { var it = std.mem.splitScalar(u8, s, ':'); return .{ .minutes = try std.fmt.parseInt(u8, (it.next().?), 10) }; }
    ,
        \\1:103 std.fmt.parseInt(fields.next().?)
        \\1:176 std.fmt.parseInt(fields.next() orelse return false)
        \\1:290 std.fmt.parseInt(s)
        \\2:103 std.fmt.parseInt(it.first())
        \\2:156 std.fmt.parseInt(it.next().?)
        \\3:153 std.fmt.parseInt(hms.next() orelse return error.Bad)
        \\4:98 std.fmt.parseInt(it.next().?)
        \\5:104 std.fmt.parseInt(hours)
        \\6:157 std.fmt.parseInt(part)
        \\7:93 std.fmt.parseUnsigned(it.next().?)
        \\8:101 std.fmt.parseInt((it.next().?))
        \\
    );
}

test "not a lenient time split on ':': no name says time, checked, another separator, base or split" {
    try expectLenient(
        \\fn position(loc: []const u8, d: *Diag) !void { var parts = std.mem.splitScalar(u8, loc, ':'); d.file = parts.next().?; d.line = try std.fmt.parseInt(u32, parts.next().?, 10); d.col = try std.fmt.parseInt(u32, parts.next().?, 10); }
        \\fn clock(s: []const u8) !u8 { var it = std.mem.splitScalar(u8, s, '.'); return std.fmt.parseInt(u8, it.next().?, 10); }
        \\fn clockSequence(s: []const u8) !u8 { var it = std.mem.splitSequence(u8, s, "::"); return std.fmt.parseInt(u8, it.next().?, 10); }
        \\fn clockChecked(s: []const u8) !u8 { var it = std.mem.splitScalar(u8, s, ':'); const h = it.next().?; for (h) |c| if (!std.ascii.isDigit(c)) return error.Bad; return std.fmt.parseInt(u8, h, 10); }
        \\fn clockWhole(s: []const u8) !u8 { var it = std.mem.splitScalar(u8, s, ':'); const h = try std.fmt.parseInt(u8, it.next().?, 10); for (s) |c| if (c != ':' and !std.ascii.isDigit(c)) return error.Bad; return h; }
        \\fn clockHex(s: []const u8) !u8 { var it = std.mem.splitScalar(u8, s, ':'); return std.fmt.parseInt(u8, it.next().?, 16); }
        \\fn timeout(s: []const u8) !u8 { var it = std.mem.splitScalar(u8, s, ':'); return std.fmt.parseInt(u8, it.next().?, 10); }
        \\fn validate(s: []const u8) !u8 { var it = std.mem.splitScalar(u8, s, ':'); return std.fmt.parseInt(u8, it.next().?, 10); }
        \\fn pair(s: []const u8) !u8 { var it = std.mem.splitScalar(u8, s, ':'); _ = it.next(); const second = try std.fmt.parseInt(u8, it.next().?, 10); return second; }
        \\fn twoSplits(s: []const u8, t: *Time) !void { var a = std.mem.splitScalar(u8, s, ':'); var b = std.mem.splitScalar(u8, s, ':'); t.hour = try std.fmt.parseInt(u8, a.next().?, 10); t.id = try std.fmt.parseInt(u8, b.next().?, 10); }
        \\fn clockParam(it: *std.mem.SplitIterator(u8, .scalar)) !u8 { return std.fmt.parseInt(u8, it.next().?, 10); }
        \\fn clockRest(s: []const u8) !u8 { var it = std.mem.splitScalar(u8, s, ':'); return std.fmt.parseInt(u8, it.rest(), 10); }
        \\fn clockOwn(s: []const u8) !u8 { var it = Fields.init(u8, s, ':'); return std.fmt.parseInt(u8, it.next().?, 10); }
        \\fn clockOther(s: []const u8, other: []const u8) !u8 { const it = other; var fields = std.mem.splitScalar(u8, s, ':'); _ = fields.next(); return std.fmt.parseInt(u8, it, 10); }
        \\test "a test's" { var it = std.mem.splitScalar(u8, "9:00", ':'); const hour = try std.fmt.parseInt(u8, it.next().?, 10); _ = hour; }
    ,
        \\10:142 std.fmt.parseInt(a.next().?)
        \\
    );
}

test "an escape whose marker is a prong of a switch on its byte (#419)" {
    try expectLenient(
        \\fn byteAt(s: []const u8, i: usize) !u8 { return switch (s[i]) { '%' => try std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16), else => s[i] }; }
        \\fn form(s: []const u8, out: []u8) !void { var n: usize = 0; var i: usize = 0; while (i < s.len) : (i += 1) { out[n] = switch (s[i]) { '+' => ' ', '%' => blk: { if (i + 2 >= s.len) return error.BadForm; const b = std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch return error.BadForm; i += 2; break :blk b; }, else => s[i] }; n += 1; } }
        \\fn shared(s: []const u8, i: usize) ?u8 { switch (s[i]) { '=', '%' => return std.fmt.parseInt(u8, s[i + 1 ..][0..2], 16) catch null, else => return null } }
        \\fn charRef(name: []const u8) ?u21 { switch (name[0]) { '#' => { if (name[1] == 'x') return std.fmt.parseInt(u21, name[2..], 16) catch null; return std.fmt.parseInt(u21, name[1..], 10) catch null; }, else => return null } }
        \\fn grouped(s: []const u8, i: usize) u8 { return switch ((s[i])) { '%' => std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch 0, else => 1 }; }
    ,
        \\1:76 std.fmt.parseInt(s[i + 1 .. i + 3])
        \\2:213 std.fmt.parseInt(s[i + 1 .. i + 3])
        \\3:77 std.fmt.parseInt(s[i + 1 ..][0..2])
        \\4:92 std.fmt.parseInt(name[2..])
        \\4:148 std.fmt.parseInt(name[1..])
        \\5:74 std.fmt.parseInt(s[i + 1 .. i + 3])
        \\
    );
}

test "not an escape by a prong: another prong, byte, text or character, a range, digits checked" {
    try expectLenient(
        \\fn elseProng(s: []const u8, i: usize) u8 { return switch (s[i]) { '%' => 0, else => std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch 0 }; }
        \\fn otherProng(s: []const u8, i: usize) u8 { return switch (s[i]) { '%' => 0, '&' => std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch 0, else => 1 }; }
        \\fn otherByte(s: []const u8, i: usize) u8 { return switch (s[i + 1]) { '%' => std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch 0, else => 1 }; }
        \\fn otherText(s: []const u8, t: []const u8, i: usize) u8 { return switch (t[i]) { '%' => std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch 0, else => 1 }; }
        \\fn range(s: []const u8, i: usize) u8 { return switch (s[i]) { '!'...'/' => std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch 0, else => 1 }; }
        \\fn notByte(s: []const u8, c: u8, i: usize) u8 { return switch (c) { '%' => std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch 0, else => 1 }; }
        \\fn checkedFirst(s: []const u8, i: usize) u8 { return switch (s[i]) { '%' => if (std.ascii.isHex(s[i + 1]) and std.ascii.isHex(s[i + 2])) std.fmt.parseInt(u8, s[i + 1 .. i + 3], 16) catch 0 else 0, else => 1 }; }
        \\fn unsigned(s: []const u8, i: usize) u8 { return switch (s[i]) { '%' => std.fmt.parseUnsigned(u8, s[i + 1 .. i + 3], 16) catch 0, else => 1 }; }
    , "");
}

test "a loop by index that is not over the whole text, or reads another (#472)" {
    try expectLenient(
        \\fn some(v: []const u8) !u64 { for (0..3) |i| if (!std.ascii.isDigit(v[i])) return error.Invalid; const content_length = try std.fmt.parseInt(u64, v, 10); return content_length; }
        \\fn otherLen(v: []const u8, w: []const u8) !u64 { for (0..w.len) |i| if (!std.ascii.isDigit(v[i])) return error.Invalid; const content_length = try std.fmt.parseInt(u64, v, 10); return content_length; }
        \\fn otherByte(v: []const u8, rev: []const u8) !u64 { for (0..v.len) |i| if (!std.ascii.isDigit(rev[i])) return error.Invalid; const content_length = try std.fmt.parseInt(u64, v, 10); return content_length; }
        \\fn upTo(v: []const u8, n: usize) !u64 { var i: usize = 0; while (i < n) : (i += 1) if (!std.ascii.isDigit(v[i])) return error.Invalid; const content_length = try std.fmt.parseInt(u64, v, 10); return content_length; }
    ,
        \\1:125 std.fmt.parseInt(v)
        \\2:148 std.fmt.parseInt(v)
        \\3:153 std.fmt.parseInt(v)
        \\4:163 std.fmt.parseInt(v)
        \\
    );
}
