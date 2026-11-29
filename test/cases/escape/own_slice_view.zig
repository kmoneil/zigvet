// A local buffer returned through the file's own function that returns part
// of its argument, or a struct holding part of it, or through a writer's
// `buffered()` (#257). Every field of the view points into the caller's dead
// frame.
const std = @import("std");

fn part(bytes: []const u8) []const u8 {
    return bytes[1..];
}

fn make(first: u8) []const u8 {
    var buf: [8]u8 = @splat(first);
    return part(&buf);
}

const View = struct { bytes: []const u8 };

fn viewOf(bytes: []const u8) View {
    return .{ .bytes = bytes[1..] };
}

fn makeView(first: u8) View {
    var buf: [8]u8 = @splat(first);
    return viewOf(&buf);
}

fn written(first: u8) []const u8 {
    var buf: [8]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.writeByte(first) catch {};
    return w.buffered();
}

// The case as found: both together.
fn frame(first: u8) View {
    var buf: [8]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    w.writeByte(first) catch {};
    return viewOf(w.buffered());
}

// Not reported: the view's field copied out before it leaves.
const Head = struct { headers: []const u8, n: usize };

fn parse(bytes: []const u8, headers_buf: []u8) Head {
    var head: Head = .{ .headers = &.{}, .n = bytes.len };
    head.headers = headers_buf[0..@min(bytes.len, headers_buf.len)];
    return head;
}

fn parseKept(bytes: []const u8) Head {
    var buf: [8]u8 = undefined;
    const h = parse(bytes, &buf);
    const S = struct {
        threadlocal var kept: [8]u8 = undefined;
    };
    @memcpy(S.kept[0..h.headers.len], h.headers);
    var out = h;
    out.headers = S.kept[0..h.headers.len];
    return out;
}

// Not reported: the caller's memory, or only a length leaves.
fn ofCallers(out: []u8) []const u8 {
    return part(out);
}

fn length(first: u8) usize {
    var buf: [8]u8 = @splat(first);
    return part(&buf).len;
}

comptime {
    _ = &make;
    _ = &makeView;
    _ = &written;
    _ = &frame;
    _ = &parseKept;
    _ = &ofCallers;
    _ = &length;
}

// error
//
// :13:17: error: address of local 'buf' made here leaves make through return
// :24:19: error: address of local 'buf' made here leaves makeView through return
// :29:35: error: address of local 'buf' made here leaves written through return
// :37:35: error: address of local 'buf' made here leaves frame through return
