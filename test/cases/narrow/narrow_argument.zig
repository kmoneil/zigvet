// A narrow length plus a constant passed to a call that takes a usize,
// computed in the narrow type (#368). `serverHello` is Zig 0.17.1's TLS
// client reading a ServerHello: a session ID length of 253 to 255 overflows
// the u8 sum. `record` passes the sum to a parameter the file declares.
// `scratch` is scrypt's kdf, whose p passes its checks at 1 << 23 and
// overflows `p * 128` in u30. Each panics with `integer overflow`.
const std = @import("std");
const tls = std.crypto.tls;

pub fn serverHello(hsd: *tls.Decoder) []u8 {
    const legacy_session_id_echo_len = hsd.decode(u8);
    hsd.ensure(legacy_session_id_echo_len + 2 + 1) catch return &.{};
    return hsd.slice(legacy_session_id_echo_len);
}

fn ensure(buf: []const u8, amt: usize) error{Short}!void {
    if (amt > buf.len) return error.Short;
}

pub fn record(buf: []const u8, len: u8) error{Short}![]const u8 {
    try ensure(buf, len + 1);
    return buf[1..][0..len];
}

pub const Params = struct { r: u30, p: u30 };

pub fn scratch(gpa: std.mem.Allocator, params: Params) ![]u8 {
    if (@as(u64, params.r) * @as(u64, params.p) >= 1 << 30) return error.WeakParameters;
    return gpa.alloc(u8, params.p * 128 * params.r);
}

// Not reported: the fixed form; a sum where nothing in the function says
// the length can be any u8, as in the issue's minimal repro; one passed to
// a parameter declared u8; and one a call generic over u8 takes.
pub fn recordFixed(buf: []const u8, len: u8) error{Short}![]const u8 {
    try ensure(buf, @as(usize, len) + 1);
    return buf[1..][0..len];
}

pub fn bare(buf: []const u8, len: u8) error{Short}!void {
    try ensure(buf, len + 2 + 1);
}

fn put(buf: []u8, byte: u8) void {
    buf[0] = byte;
}

pub fn next(buf: []u8, len: u8) void {
    put(buf[0..len], len + 1);
}

pub fn later(r: std.Random, buf: []const u8, index: u8, count: u8) u8 {
    _ = buf[0..index];
    return r.intRangeLessThan(u8, index + 1, count);
}

comptime {
    _ = &serverHello;
    _ = &record;
    _ = &scratch;
    _ = &recordFixed;
    _ = &bare;
    _ = &next;
    _ = &later;
}

// error
//
// :12:16: error: `legacy_session_id_echo_len + 2 + 1` is computed in u8, `legacy_session_id_echo_len`'s type, and overflows from `legacy_session_id_echo_len` = 253, before it is passed to `hsd.ensure`; the function takes `legacy_session_id_echo_len` for a length or an offset in `hsd.slice(legacy_session_id_echo_len)`
// :21:21: error: `len + 1` is computed in u8, `len`'s type, and overflows from `len` = 255, before it is widened to the `usize` that `ensure`'s `amt` takes; the function takes `len` for a length or an offset in `buf[1..][0..len]`
// :29:26: error: `params.p * 128` is computed in u30, `params.p`'s type, and overflows from `params.p` = 8388608, before it is passed to `gpa.alloc`; the function takes `params.p` for a length or an offset in `@as(u64, params.p)`
