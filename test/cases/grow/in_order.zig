// A part of a statement that points into a list, and a later part of it that
// grows the list (#540). Zig works out what a call is called on and then its
// arguments, the values of an initializer, and the place an assignment stores
// to before the value, in the order they are written. Over an arena with
// another allocation after the list's, the list has to move, and what the old
// memory is given is lost.
const std = @import("std");
const Allocator = std.mem.Allocator;

const Out = struct {
    arena: Allocator,
    marks: std.ArrayList(Mark) = .empty,

    const Mark = struct {
        at: usize = 0,

        fn set(mark: *Mark, at: usize) void {
            mark.at = at;
        }
    };

    /// Adds a mark, and gives where it is.
    fn add(out: *Out) !usize {
        try out.marks.append(out.arena, .{});
        return out.marks.items.len - 1;
    }

    fn addPair(out: *Out) !usize {
        const first = try out.add();
        _ = try out.add();
        return first;
    }

    fn target(out: *Out) !void {
        out.marks.items[0].at = try out.add();
    }

    fn receiver(out: *Out) !void {
        out.marks.items[0].set(try out.addPair());
    }

    fn value(out: *Out) !usize {
        const both = .{ out.marks.items, try out.add() };
        return both[0][0].at + both[1];
    }

    // Not reported: the call first, a copy, room made for what it adds.
    fn callFirst(out: *Out) !void {
        const at = try out.add();
        out.marks.items[0].at = at;
        out.marks.items[try out.add()].at = at;
    }

    fn copied(out: *Out) !usize {
        const both = .{ out.marks.items[0].at, try out.add() };
        return both[0] + both[1];
    }

    fn reserved(out: *Out) !void {
        try out.marks.ensureUnusedCapacity(out.arena, 1);
        out.marks.items[0].at = try out.add();
    }
};

/// Appends `blob`, and gives where it starts.
fn append(arena: Allocator, out: *std.ArrayList(u8), blob: []const u8) !u8 {
    const at: u8 = @intCast(out.items.len);
    try out.appendSlice(arena, blob);
    return at;
}

fn put(bytes: []u8, at: usize, v: u8) void {
    bytes[at] = v;
}

fn argument(arena: Allocator, out: *std.ArrayList(u8), blob: []const u8) !void {
    put(out.items, 1, try append(arena, out, blob));
}

/// The same, by a function that is not in this file: that it is handed the
/// list to change says enough where the fix is to call it a line above.
fn handed(arena: Allocator, encode: *const fn (Allocator, *std.ArrayList(u8)) anyerror!u8) !u8 {
    var out: std.ArrayList(u8) = .empty;
    try out.appendNTimes(arena, 0, 2);
    out.items[1] = try encode(arena, &out);
    return out.items[1];
}

comptime {
    _ = &Out.target;
    _ = &Out.receiver;
    _ = &Out.value;
    _ = &Out.callFirst;
    _ = &Out.copied;
    _ = &Out.reserved;
    _ = &argument;
    _ = &handed;
}

// error
//
// :35:37: error: `out.add` calls `out.marks.append`, which can move `out.marks.items`, and `out.marks.items[0].at`, which the value is stored to, is worked out first: it is stored in the old memory
// :39:36: error: `out.addPair` leads to `out.marks.append` in 'add', which can move `out.marks.items`, and `out.marks.items[0]`, which `set` is called on, is worked out first: it changes the old memory
// :43:46: error: `out.add` calls `out.marks.append`, which can move `out.marks.items`, and `out.marks.items`, a value before it here, is read first: it still points at the old memory
// :77:27: error: `append` calls `out.appendSlice`, which can move `out.items`, and `out.items`, an argument before it, is read first: `put` is handed the old memory
// :85:24: error: `encode` is handed `&out` and can move `out.items`, and `out.items[1]`, which the value is stored to, is worked out first: it is stored in the old memory
