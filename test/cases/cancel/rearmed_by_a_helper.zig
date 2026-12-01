// A handler that arms the cancel again through a helper of the file's own,
// one every handler in the file shares, as it would with `io.recancel()`
// written in place (#313): whoever canceled the task meets the cancel at
// its next wait. Reported still: the same handler with a helper that only
// logs.
const std = @import("std");
const Io = std.Io;

pub const FetchError = error{ OutOfMemory, FetchFailed };

pub const Fetcher = struct {
    client: *std.http.Client,

    pub fn httpGet(f: *Fetcher, u: []const u8) FetchError!void {
        _ = f.client.fetch(.{ .location = .{ .url = u } }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                keepCancel(f.client.io, err);
                return error.FetchFailed;
            },
        };
    }

    pub fn httpHead(f: *Fetcher, u: []const u8) FetchError!void {
        _ = f.client.fetch(.{ .location = .{ .url = u }, .method = .HEAD }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => {
                note(err);
                return error.FetchFailed;
            },
        };
    }

    /// A cancel that landed in the call is armed again on the Io that
    /// reported it, so the task meets it at its next wait.
    fn keepCancel(io: Io, err: anyerror) void {
        if (err == error.Canceled) io.recancel();
    }

    fn note(err: anyerror) void {
        std.log.warn("fetch: {t}", .{err});
    }
};

/// In a function a task's loop calls, the same helper.
const Janitor = struct {
    io: Io,
    dir: Io.Dir,

    fn loop(j: *Janitor) Io.Cancelable!void {
        while (true) {
            try j.io.sleep(.fromMilliseconds(500), .awake);
            j.flush();
        }
    }

    fn flush(j: *Janitor) void {
        _ = j.dir.statFile(j.io, "acks", .{}) catch |err| {
            if (err == error.Canceled) {
                j.rearm();
                return;
            }
        };
    }

    fn rearm(j: *Janitor) void {
        j.io.recancel();
    }
};

fn start(j: *Janitor) !void {
    var task = try j.io.concurrent(Janitor.loop, .{j});
    defer task.cancel(j.io) catch {};
}

comptime {
    _ = &Fetcher.httpGet;
    _ = &Fetcher.httpHead;
    _ = &start;
}

// error
//
// :25:77: error: whatever f.client.fetch returns comes back as error.FetchFailed, error.Canceled included, so whoever canceled the task is told something else happened, and a caller that stops on error.Canceled carries on
