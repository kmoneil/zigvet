// A local with no type written has the type the call that makes it is
// declared to return (#430), as most locals are declared: a slice of
// `c`'s own buffer, returned through `c`'s own method, leaves with the
// function as it does from a local declared `var c: Client`.
const std = @import("std");

const Response = struct { head: []const u8, body: []const u8 };

const Client = struct {
    store: [64]u8 = undefined,

    fn response(c: *Client) !Response {
        return .{ .head = c.store[0..4], .body = c.store[4..8] };
    }
};

const Server = struct {
    fn connect(_: *Server) !Client {
        return .{};
    }
};

var held: Client = undefined;

fn sendTyped(run: *Server) !Response {
    var c: Client = try run.connect();
    const res = try c.response();
    held = c;
    return res;
}

// The copy into `held` does not help: the slices in `res` point at `c`.
fn sendInferred(run: *Server) !Response {
    var c = try run.connect();
    const res = try c.response();
    held = c;
    return res;
}

// Not reported: `run` is `anytype`, and no file shows what its `connect`
// returns.
fn sendAnytype(run: anytype) !Response {
    var c = try run.connect();
    const res = try c.response();
    held = c;
    return res;
}

test "compiles" {
    var s: Server = .{};
    _ = try sendTyped(&s);
    _ = try sendInferred(&s);
    _ = try sendAnytype(&s);
}

// error
//
// :27:21: error: address of local 'c' made here leaves sendTyped through return
// :35:21: error: address of local 'c' made here leaves sendInferred through return
