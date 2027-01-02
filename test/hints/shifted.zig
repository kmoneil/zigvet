fn trip(total: u64, server: u64) u64 {
    return total -| server >> 10;
}

// hint
//
// -    return total -| server >> 10;
// +    return total -| (server >> 10);
