pub fn bytesCopied(in: []const u64) usize {
    var buf: [256]u64 = undefined;
    const n = @min(in.len, buf.len);
    @memcpy(buf[0..n], in[0..n]);
    const bytes = n * 8;
    return bytes;
}

// hint
//
// -    const n = @min(in.len, buf.len);
// +    const n: usize = @min(in.len, buf.len);
