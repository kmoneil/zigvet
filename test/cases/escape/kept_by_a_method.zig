// A slice of a local buffer that a method of the file's own keeps in its
// receiver is in the local the method was called on (#431): `put` appends
// its `value` to the response's own list, the response is returned by
// value, and `buf` is gone when it gets there.
const std = @import("std");

const Response = struct {
    body: []const u8 = "",
    headers: Headers,

    const Headers = struct {
        list: std.ArrayList([2][]const u8) = .empty,
        arena: std.mem.Allocator,

        fn put(h: *Headers, name: []const u8, value: []const u8) !void {
            try h.list.append(h.arena, .{ name, value });
        }
    };
};

const Ctx = struct {
    arena: std.mem.Allocator,

    fn text(ctx: *const Ctx, body: []const u8) Response {
        return .{ .body = body, .headers = .{ .arena = ctx.arena } };
    }
};

/// The body is a slice of `buf`, which is gone when this returns.
fn bodyOnStack(ctx: *Ctx, n: u32) !Response {
    var buf: [32]u8 = undefined;
    const s = try std.mem.print(&buf, "{d}", .{n});
    return ctx.text(s);
}

/// A header's value is a slice of `buf`, kept by the response's own list.
fn headerOnStack(ctx: *Ctx, n: u32) !Response {
    var buf: [32]u8 = undefined;
    var res = ctx.text("ok");
    try res.headers.put("X-Count", try std.mem.print(&buf, "{d}", .{n}));
    return res;
}

test "compiles" {
    var arena: std.heap.ArenaAllocator = .init(std.testing.allocator);
    defer arena.deinit();
    var ctx: Ctx = .{ .arena = arena.allocator() };
    _ = try bodyOnStack(&ctx, 1);
    _ = try headerOnStack(&ctx, 2);
}

// error
//
// :32:33: error: address of local 'buf' made here leaves bodyOnStack through return
// :40:54: error: address of local 'buf' made here leaves headerOnStack through return
