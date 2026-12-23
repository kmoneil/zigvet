/// What is captured from something comptime-known is too (#478).
fn shape(comptime T: type) []const usize {
    return switch (@typeInfo(T)) {
        .array => |a| &.{a.len},
        else => &.{},
    };
}

fn size(comptime T: type) []const usize {
    const bits = switch (@typeInfo(T)) {
        .int => |i| i.bits,
        else => 0,
    };
    const last = if (@typeInfo(T) == .int) bits else 1;
    return &.{ bits, last };
}

const Node = struct { child: u32 };
const Ref = *Node;
fn child(n: Ref) *u32 {
    return &n.child;
}

const Id = [4]u8;
fn text(id: Id) []const u8 {
    return id[0..];
}

/// A container-level `var` is static, and what it holds is not known
/// (#479).
var counter: u32 = 7;
fn now() []const u32 {
    return &.{ counter, counter + 1 };
}
fn address() []const *u32 {
    return &.{&counter};
}
const State = struct {
    var ticks: u32 = 0;
    const most: u32 = 9;
};
fn ticks() []const u32 {
    return &.{ State.ticks, State.most };
}
fn most() []const u32 {
    return &.{State.most};
}

/// The tag of an `inline` prong is known; a union's payload is not.
const U = union(enum) { a: u32, b: u32 };
fn value(u: U) []const u32 {
    return switch (u) {
        inline else => |v| &.{v},
    };
}
fn tagged(u: U) []const u32 {
    return switch (u) {
        inline else => |_, tag| &.{@backingInt(tag)},
    };
}
const E = enum { x, y };
fn named(e: E) []const E {
    return switch (e) {
        inline else => |tag| &.{tag},
    };
}

test {
    var node: Node = .{ .child = 3 };
    _ = child(&node);
    _ = shape([4]u8);
    _ = size(u8);
    _ = .{ &text, &now, &address, &ticks, &most, &value, &tagged, &named };
}

// error
//
// :26:12: error: slice of parameter 'id' made here leaves text through return
// :33:12: error: anonymous array made here leaves now through return
// :43:12: error: anonymous array made here leaves ticks through return
// :53:28: error: anonymous array made here leaves value through return
