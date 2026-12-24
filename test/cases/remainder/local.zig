// The dividend as a local that is a copy or a sum of what the function is
// handed, which comes as near the minimum as that does (#520). `zoned` is
// the issue's: the time of day in a zone, thirteen lines below the same for
// UTC, which was reported and fixed first.
const std = @import("std");

pub const Parts = struct { sec: i64, offset: i32 };

pub fn zoned(parts: Parts) i64 {
    const local = parts.sec + parts.offset;
    const days = @divFloor(local, 86400);
    return local - days * 86400;
}

pub fn copied(parts: Parts) i64 {
    const sec = parts.sec;
    const days = @divFloor(sec, 86400);
    return sec - days * 86400;
}

// Not reported, since none comes near enough to the minimum: a day count
// moved to another epoch, Howard Hinnant's `z`; a year widened from an i32;
// an instant the function has tested; and a divisor that divides the
// minimum, where no multiple is below it.
pub fn dayOfEra(days: i64) i64 {
    const z = days + 719468;
    const era = @divFloor(z, 146097);
    return z - era * 146097;
}
pub fn yearOfEra(year: i32) i64 {
    const y: i64 = year;
    return y - @divFloor(y, 400) * 400;
}
pub fn sinceEpoch(sec: i64) ?i64 {
    if (sec < 0) return null;
    return sec - @divFloor(sec, 86400) * 86400;
}
pub fn inBlock(at: i64) i64 {
    return at - @divFloor(at, 512) * 512;
}

test "those not reported are what @mod is, from the minimum up" {
    const min = std.math.minInt(i64);
    for ([_]i64{ min, min + 1, min + 86400, -1, 0, 86401 }) |t| {
        try std.testing.expectEqual(@mod(t + 719468, 146097), dayOfEra(t));
        try std.testing.expectEqual(if (t < 0) null else @mod(t, 86400), sinceEpoch(t));
        try std.testing.expectEqual(@mod(t, 512), inBlock(t));
    }
    for ([_]i32{ std.math.minInt(i32), -1, 0, 2026 }) |year| {
        try std.testing.expectEqual(@mod(@as(i64, year), 400), yearOfEra(year));
    }
}

test "the others are too, short of it" {
    for ([_]i64{ -86401, -1, 0, 86401 }) |sec| {
        const parts: Parts = .{ .sec = sec, .offset = -3600 };
        try std.testing.expectEqual(@mod(sec - 3600, 86400), zoned(parts));
        try std.testing.expectEqual(@mod(sec, 86400), copied(parts));
    }
}

// error
//
// :12:12: error: `local - days * 86400` is `@mod(local, 86400)` by hand, and its product overflows for `local` near its type's minimum, where `@mod` gives the answer: a panic in Debug and ReleaseSafe, undefined behavior in ReleaseFast
// :18:12: error: `sec - days * 86400` is `@mod(sec, 86400)` by hand, and its product overflows for `sec` near its type's minimum, where `@mod` gives the answer: a panic in Debug and ReleaseSafe, undefined behavior in ReleaseFast
