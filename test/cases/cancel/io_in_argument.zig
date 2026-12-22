// An Io call whose Io rides inside an argument (#426): a struct literal's
// field, or what a helper that builds the options returns. And a call to
// a function of the file's own whose error set, as written, names
// error.Canceled, which can return it whatever its arguments are. Each
// under a handler that renames every error, in a function whose set is
// written out without Canceled.
const std = @import("std");
const Io = std.Io;

const Client = struct {
    const Options = struct { io: Io, host: []const u8 };
    const InitError = error{ TlsAlert, EndOfStream } || Io.Cancelable;

    fn init(o: Options) InitError!Client {
        try o.io.checkCancel();
        return .{};
    }
};

fn options(io: Io, host: []const u8) Client.Options {
    return .{ .io = io, .host = host };
}

/// The Io rides in a struct literal.
pub fn inLiteral(io: Io, host: []const u8) error{TlsFailed}!Client {
    return Client.init(.{ .io = io, .host = host }) catch return error.TlsFailed;
}

/// The Io rides in what a helper returns.
pub fn inHelper(io: Io, host: []const u8) error{TlsFailed}!Client {
    return Client.init(options(io, host)) catch |err| {
        std.log.warn("TLS with {s} failed: {t}", .{ host, err });
        return error.TlsFailed;
    };
}

/// No Io in sight: the options were built elsewhere.
pub fn held(o: *const Client.Options) error{TlsFailed}!Client {
    return Client.init(o.*) catch return error.TlsFailed;
}

// Not reported: a function of the file's own whose set, written out, has
// no error.Canceled, whatever rides in its argument.
fn check(o: Client.Options) error{BadHost}!void {
    if (o.host.len == 0) return error.BadHost;
}

pub fn checked(io: Io, host: []const u8) error{TlsFailed}!void {
    check(.{ .io = io, .host = host }) catch return error.TlsFailed;
}

// error
//
// :26:53: error: whatever Client.init returns comes back as error.TlsFailed, error.Canceled included, so whoever canceled the task is told something else happened, and a caller that stops on error.Canceled carries on
// :31:43: error: whatever Client.init returns comes back as error.TlsFailed, error.Canceled included, so whoever canceled the task is told something else happened, and a caller that stops on error.Canceled carries on
// :39:29: error: whatever Client.init returns comes back as error.TlsFailed, error.Canceled included, so whoever canceled the task is told something else happened, and a caller that stops on error.Canceled carries on
