// A writer interface copied out of what an `inline` prong captures (#551):
// the prong is for one field of the union, so the capture has that field's
// type, as a prong without `inline` has.
const std = @import("std");

const Sink = union(enum) { file: std.Io.File.Writer, none };

fn write(sink: Sink) !void {
    switch (sink) {
        inline .file => |f| {
            var w = f.interface;
            try w.writeAll("hello");
            try w.flush();
        },
        .none => {},
    }
}

// Not reported: the interface where it is, through a pointer.
fn writeInPlace(sink: *Sink) !void {
    switch (sink.*) {
        inline .file => |*f| {
            const w = &f.interface;
            try w.writeAll("hello");
            try w.flush();
        },
        .none => {},
    }
}

comptime {
    _ = &write;
    _ = &writeInPlace;
}

// error
//
// :11:21: error: copies `f.interface`, whose methods find `f` from its address: the copy's first flush or refill reads what sits next to it as `f`
