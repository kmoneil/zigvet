const std = @import("std");

const Step = fn (u64) u64;

/// A function of its own for each k, made at compile time: its address is
/// in the program's code, and outlives whoever takes it.
fn arm(comptime k: u64) Step {
    return struct {
        fn f(x: u64) u64 {
            return x +% k;
        }
    }.f;
}

fn double(k: u64) u64 {
    return k * 2;
}

var arms: [8]*const Step = undefined;

fn set() void {
    inline for (0..8) |k| arms[k] = &arm(k);
    arms[0] = &arm(double(3));
}

fn addressOf(f: fn (u64) u64) *const fn (u64) u64 {
    return &f;
}

/// What this returns is an address, a value like any other.
fn pick(k: u64) *const Step {
    return arms[k % arms.len];
}

var held: *const *const Step = undefined;

fn hold(k: u64) void {
    held = &pick(k);
}

pub fn main() void {
    set();
    hold(3);
    std.debug.print("{d} {d}\n", .{ arms[3](1), addressOf(arm(5))(1) });
}

// error
//
// :38:12: error: result of a call made here leaves hold through global
