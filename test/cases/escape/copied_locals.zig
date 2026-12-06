// A local with no type written that copies a name or a field of one
// (`var o = base;`) has that name's type, and is a copy of its own: what
// is stored into its fields leaves with it when it is returned, as for a
// local whose type is written (#337).
const Option = struct { series: []const u32 = &.{} };
const Holder = struct { opts: Option = .{} };

fn copiedParam(base: Option, x: u32) Option {
    var o = base;
    o.series = &.{x};
    return o;
}
fn copiedLocal(x: u32) Option {
    var first: Option = .{};
    first.series = &.{};
    var o = first;
    o.series = &.{x};
    return o;
}
fn copiedField(h: *const Holder, x: u32) Option {
    var o = h.opts;
    o.series = &.{ x, x };
    return o;
}
fn sliceOfCopy(a: [4]u8) []const u8 {
    var b = a;
    b[0] = 0;
    return b[1..];
}

// Not reported: a copy of a pointer, through which a store goes to what
// it points at, as one through the parameter does; and an array whose
// elements are all comptime-known.
fn copiedPointer(base: *Option, x: u32) u32 {
    const o = base;
    o.series = &.{x};
    defer o.series = &.{};
    return total(o);
}
fn comptimeElements(base: Option, comptime x: u32) Option {
    var o = base;
    o.series = &.{x};
    return o;
}

fn total(o: *const Option) u32 {
    var sum: u32 = 0;
    for (o.series) |v| sum += v;
    return sum;
}

comptime {
    _ = &copiedParam;
    _ = &copiedLocal;
    _ = &copiedField;
    _ = &sliceOfCopy;
    _ = &copiedPointer;
    _ = &comptimeElements;
}

// error
//
// :10:16: error: anonymous array made here leaves copiedParam through return
// :17:16: error: anonymous array made here leaves copiedLocal through return
// :22:16: error: anonymous array made here leaves copiedField through return
// :28:12: error: slice of local 'b' made here leaves sliceOfCopy through return
