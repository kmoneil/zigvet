pub fn indent(columns: i32) i32 {
    const wide = @max(columns, 1);
    return wide - 4;
}

// hint
//
// -    const wide = @max(columns, 1);
// +    const wide: i32 = @max(columns, 1);
