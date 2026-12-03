// An optional is marked not null before any element of its initializer is
// evaluated, so a test of whether it is null, made in its own initializer,
// always finds a value. That holds when the file does not declare the place
// an optional, since only an optional can be tested so (#322).
const std = @import("std");

const Label = struct {
    text: []const u8,
    wrap: ?bool = null,
};
const Holder = struct { label: ?Label, n: u32 };

// `label` is null before the assignment, so the `if` should take the else
// branch; it takes the other, and reads a `wrap` nothing has written.
fn pick(first: ?Label, other: []const u8) ?Label {
    var label = first;
    if (label == null) label = .{ .text = other, .wrap = if (label) |l| l.wrap else null };
    return label;
}
fn seen(h: *Holder, text: []const u8) void {
    h.label = .{ .text = text, .wrap = h.label != null };
}
fn kept(h: *Holder, text: []const u8, d: Label) void {
    h.* = .{ .n = 1, .label = .{ .text = text, .wrap = (h.label orelse d).wrap } };
}

// Not reported: the test is made before the assignment.
fn copied(first: ?Label, other: []const u8) ?Label {
    var label = first;
    const wrap = if (label) |l| l.wrap else null;
    label = .{ .text = other, .wrap = wrap };
    return label;
}

comptime {
    _ = &pick;
    _ = &seen;
    _ = &kept;
    _ = &copied;
}

// error
//
// :17:62: error: label read here, but the initializer is written straight into label and has already stored label as not null
// :21:40: error: h.label read here, but the initializer is written straight into h.label and has already stored h.label as not null
// :24:57: error: h.label read here, but the initializer is written straight into h.* and has already stored h.label as not null
