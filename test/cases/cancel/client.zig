// A method of std.http.Client that uses the io the client holds, whose
// every error is returned as another, in a function whose error set is
// written out without error.Canceled (#304). The call is passed no io, so
// it is known by its receiver's type: std.http.Client written out, or by a
// name the file gives it. A canceled task is told the fetch failed, and a
// caller that stops on error.Canceled goes on.
const std = @import("std");
const http = std.http;
const Client = std.http.Client;

pub const FetchError = error{ OutOfMemory, FetchFailed };

/// Canceled is one of fetch's errors (its ConnectTcpError has
/// Io.Cancelable), and the else turns it into FetchFailed.
fn get(client: *std.http.Client, body: *std.Io.Writer, url: []const u8) FetchError!http.Status {
    const res = client.fetch(.{ .location = .{ .url = url }, .response_writer = body }) catch |err| switch (err) {
        error.OutOfMemory => return error.OutOfMemory,
        else => return error.FetchFailed,
    };
    return res.status;
}

fn open(client: *http.Client, host: std.Io.net.HostName) error{Unreachable}!*Client.Connection {
    return client.connectTcp(host, 443, .tls) catch error.Unreachable;
}

const Fetcher = struct {
    client: Client,

    fn proxies(f: *Fetcher, arena: std.mem.Allocator, env: *const std.process.Environ.Map) error{NoProxies}!void {
        f.client.initDefaultProxies(arena, env) catch return error.NoProxies;
    }
};

fn once(gpa: std.mem.Allocator, io: std.Io, body: *std.Io.Writer) error{FetchFailed}!void {
    var client: @import("std").http.Client = .{ .allocator = gpa, .io = io };
    defer client.deinit();
    _ = client.fetch(.{ .location = .{ .url = "http://example.invalid/" }, .response_writer = body }) catch return error.FetchFailed;
}

// In a task's loop, a fetch whose error is dropped drops the cancel too.
fn start(io: std.Io, client: *Client, body: *std.Io.Writer) !void {
    _ = try io.concurrent(poll, .{ client, body });
}
fn poll(client: *Client, body: *std.Io.Writer) void {
    while (true) {
        _ = client.fetch(.{ .location = .{ .url = "http://example.invalid/" }, .response_writer = body }) catch continue;
    }
}

// Not reported: a Client that is not std's, though its name ends as std's
// does.
const mock = struct {
    pub const http = struct {
        pub const Client = struct {
            down: bool,
            pub fn fetch(c: *@This()) !void {
                if (c.down) return error.Down;
            }
        };
    };
};
fn mocked(c: *mock.http.Client) error{Failed}!void {
    c.fetch() catch return error.Failed;
}

comptime {
    _ = &get;
    _ = &open;
    _ = &Fetcher.proxies;
    _ = &once;
    _ = &start;
    _ = &mocked;
    // Canceled is one of each method's errors (connectUnix does not
    // compile on 0.17.1, though its set is written with Io.Cancelable).
    for ([_][]const u8{ "fetch", "request", "connect", "connectTcp", "connectTcpOptions", "connectProxied", "initDefaultProxies" }) |name| {
        const E = @typeInfo(@typeInfo(@TypeOf(@field(Client, name))).@"fn".return_type.?).error_union.error_set;
        const e: E = error.Canceled;
        _ = @errorName(e);
    }
}

// error
//
// :16:89: error: whatever client.fetch returns comes back as error.FetchFailed, error.Canceled included, so whoever canceled the task is told something else happened, and a caller that stops on error.Canceled carries on
// :24:47: error: whatever client.connectTcp returns comes back as error.Unreachable, error.Canceled included, so whoever canceled the task is told something else happened, and a caller that stops on error.Canceled carries on
// :31:49: error: whatever f.client.initDefaultProxies returns comes back as error.NoProxies, error.Canceled included, so whoever canceled the task is told something else happened, and a caller that stops on error.Canceled carries on
// :38:103: error: whatever client.fetch returns comes back as error.FetchFailed, error.Canceled included, so whoever canceled the task is told something else happened, and a caller that stops on error.Canceled carries on
// :47:107: error: `catch continue` drops what client.fetch returns, error.Canceled included, which is delivered once
