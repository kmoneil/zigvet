// A method's result its receiver holds, returned past the defer that frees
// the receiver (#266): the text is in the call's arena, which `deinit`
// frees on the way out.
const std = @import("std");

const Call = struct {
    arena: std.heap.ArenaAllocator,

    /// How the call ended. The text is in the call's arena: gone at
    /// `deinit`.
    fn finish(c: *Call) ![]const u8 {
        return c.arena.allocator().dupe(u8, "the server went away");
    }

    fn message(c: *Call) ![]const u8 {
        return c.arena.allocator().dupe(u8, "closed");
    }

    fn deinit(c: *Call) void {
        c.arena.deinit();
    }
};

const Status = struct { text: []const u8, code: u32 };

fn ending(gpa: std.mem.Allocator) ![]const u8 {
    var call: Call = .{ .arena = .init(gpa) };
    defer call.deinit();
    return call.finish();
}

// As it was met: put in a struct first.
fn status(gpa: std.mem.Allocator) !Status {
    var call: Call = .{ .arena = .init(gpa) };
    defer call.deinit();
    var out: Status = .{ .text = "", .code = 0 };
    out.text = try call.message();
    return out;
}

// Not reported: copied with the caller's allocator first.
fn endingCopied(gpa: std.mem.Allocator) ![]const u8 {
    var call: Call = .{ .arena = .init(gpa) };
    defer call.deinit();
    return gpa.dupe(u8, try call.finish());
}

// Not reported: freed only if the function fails, so the caller owns it.
fn endingHandedOver(gpa: std.mem.Allocator) ![]const u8 {
    var call: Call = .{ .arena = .init(gpa) };
    errdefer call.deinit();
    return call.finish();
}

comptime {
    _ = &ending;
    _ = &status;
    _ = &endingCopied;
    _ = &endingHandedOver;
}

// error
//
// :29:12: error: returns `call.finish()`, which `finish`'s doc comment ties to `call`, and `defer call.deinit()` above frees it before the caller gets it
// :37:20: error: returns `call.message()` as `out`, which `message` allocates from `call.arena`, and `defer call.deinit()` above frees it before the caller gets it
