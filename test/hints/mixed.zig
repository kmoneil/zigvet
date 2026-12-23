fn flags(a: u32, b: u32, c: u32) u32 {
    return a | b & c;
}

// hint
//
// -    return a | b & c;
// +    return a | (b & c);
