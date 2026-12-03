// A local with no type written, copied from a name whose type the file
// writes, has that type, so a read of the whole place in its own initializer
// is found as it is when the type is written (#327).
const Reply = struct {
    code: u16,
    retried: bool,
};
const Slot = struct { reply: anyerror!Reply };

fn failed(r: anyerror!Reply) bool {
    return if (r) |_| false else |_| true;
}

// Copied from a parameter.
fn next(last: anyerror!Reply) anyerror!Reply {
    var reply = last;
    reply = .{ .code = 200, .retried = failed(reply) };
    return reply;
}
// Copied from a field.
fn fromField(s: *const Slot) anyerror!Reply {
    var reply = s.reply;
    reply = .{ .code = 200, .retried = failed(reply) };
    return reply;
}
// Copied from a local that is itself a copy.
fn twice(last: anyerror!Reply) anyerror!Reply {
    const first = last;
    var reply = first;
    reply = .{ .code = 200, .retried = failed(reply) };
    return reply;
}

// Not reported: the read is made before the assignment.
fn before(last: anyerror!Reply) anyerror!Reply {
    var reply = last;
    const retried = failed(reply);
    reply = .{ .code = 200, .retried = retried };
    return reply;
}

comptime {
    _ = &next;
    _ = &fromField;
    _ = &twice;
    _ = &before;
}

// error
//
// :17:47: error: reply read here, but the initializer is written straight into reply and has already stored reply.code
// :23:47: error: reply read here, but the initializer is written straight into reply and has already stored reply.code
// :30:47: error: reply read here, but the initializer is written straight into reply and has already stored reply.code
