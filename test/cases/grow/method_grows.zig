// A pointer into a list field's items, kept across a call to a method of
// the same struct that grows the list (#273). The append is one call away,
// the common form in a type that owns a list: the pointer is taken, `add`
// appends, and the store through the pointer lands in freed memory. Over
// an arena with another allocation after the list's, the list has to move,
// and the store is lost.
const std = @import("std");

const Store = struct {
    arena: std.mem.Allocator,
    items: std.ArrayList(Item) = .empty,

    const Item = struct { name: []const u8, next: ?usize };

    fn add(s: *Store, name: []const u8) !usize {
        try s.items.append(s.arena, .{ .name = try s.arena.dupe(u8, name), .next = null });
        return s.items.items.len - 1;
    }

    fn link(s: *Store, at: usize) !void {
        const item = &s.items.items[at];
        const next = try s.add("next");
        item.next = next;
    }

    fn itemAt(s: *Store, at: usize) *Item {
        return &s.items.items[at];
    }

    /// The same, the pointer from a helper of the same struct.
    fn linkThroughHelper(s: *Store, at: usize) !void {
        const item = s.itemAt(at);
        const next = try s.add("next");
        item.next = next;
    }

    // Not reported: the element taken again after the call.
    fn linkByIndex(s: *Store, at: usize) !void {
        const next = try s.add("next");
        s.items.items[at].next = next;
    }
};

comptime {
    _ = &Store.link;
    _ = &Store.linkThroughHelper;
    _ = &Store.linkByIndex;
}

// error
//
// :22:26: error: `s.add` calls `s.items.append`, which can move `s.items.items`, and 'item', taken before it, still points at the old memory where it is used after
// :33:26: error: `s.add` calls `s.items.append`, which can move `s.items.items`, and 'item', taken before it, still points at the old memory where it is used after
