pub fn secondsOfDay(t: i64) i64 {
    return t - @divFloor(t, 86400) * 86400;
}

// hint
//
// -    return t - @divFloor(t, 86400) * 86400;
// +    return @mod(t, 86400);
