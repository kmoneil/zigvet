const V = @Vector(4, i16);

pub fn load(src: []const u8) V {
    return @as(*align(1) const V, @ptrCast(src[0..8])).*;
}

// hint
//
// -    return @as(*align(1) const V, @ptrCast(src[0..8])).*;
// +    return @as(*align(1) const [4]i16, @ptrCast(src[0..8])).*;
