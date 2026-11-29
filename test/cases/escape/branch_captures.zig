// A capture held by value in an `if` on an optional is the if's own copy
// of the payload, gone with the if: a slice of its array field kept in a
// local that outlives the if dangles (#270). A `while` on one makes a copy
// for each turn, as a `for` loop does (#34). The payload's type is the one
// the file's own function returns.
const Said = struct {
    buf: [128]u8 = undefined,
    len: u8 = 0,
};

fn lastSaid(flag: bool) ?Said {
    if (!flag) return null;
    var s: Said = .{ .len = 5 };
    @memcpy(s.buf[0..5], "hello");
    return s;
}

fn describe(flag: bool) usize {
    const said = lastSaid(flag);
    const text = if (said) |g| g.buf[0..g.len] else "";
    var n: usize = 0;
    for (text) |c| n += c;
    return n;
}
fn drain(flag: bool) usize {
    var said = lastSaid(flag);
    var text: []const u8 = "";
    while (said) |g| : (said = null) text = g.buf[0..g.len];
    return text.len;
}

// Not reported: captured by pointer, the slice points into `said`, which
// outlives it; used inside the if, it goes with the branch.
fn borrowed(flag: bool) usize {
    const said = lastSaid(flag);
    const text = if (said) |*g| g.buf[0..g.len] else "";
    return text.len;
}
fn inside(flag: bool) usize {
    var n: usize = 0;
    if (lastSaid(flag)) |g| {
        const text = g.buf[0..g.len];
        n += text.len;
    }
    return n;
}

comptime {
    _ = &describe;
    _ = &drain;
    _ = &borrowed;
    _ = &inside;
}

// error
//
// :20:32: error: slice of a field of capture 'g' made here leaves its branch of the if through local 'text'
// :28:45: error: slice of a field of capture 'g' made here leaves its turn of the loop through local 'text'
